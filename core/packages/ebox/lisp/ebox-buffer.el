;;; ebox-buffer.el --- Mounting retained trees and flushing passes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Manages retained-tree mounts in Emacs buffers: display-local ownership,
;; canvas and fringe background synchronization, style/layout/paint flush
;; orchestration using `ebox--layout-ctx', observer reporting, one-shot
;; rendering, viewport measurement via `ebox-text-metrics', and refit.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'face-remap)
(require 'ebox-text-metrics)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-layout)
(require 'ebox-relayout)
(require 'ebox-flex)
(require 'ebox-grid)
(require 'ebox-paint-backdrop)
(require 'ebox-paint)
(require 'ebox-writer)

;;;; Queue state and upper-layer hooks

(defvar ebox--queue nil
  "Mounts with pending changes.")

(defvar ebox--flushing nil
  "Non-nil while a flush is writing a buffer.")

(defvar-local ebox--pointer-hover-node nil
  "Node currently hovered by the pointer in this buffer, or nil.")

(defvar ebox--buffer-mode-fn nil
  "Hook `(ARG) -> nil' toggling `ebox-buffer-mode', registered by `ebox-mode'.")

(defvar ebox--session-release-fn nil
  "Hook `(MOUNT) -> nil' releasing sessions, registered by `ebox-mode'.")

(defvar ebox--hover-release-fn nil
  "Hook `(MOUNT) -> nil' clearing pointer hover state before unmount.")

(defvar ebox--mount-added-fn nil
  "Hook `(BUFFER) -> nil' notifying `ebox-viewport' that BUFFER mounted.")

(defvar ebox--mount-removed-fn nil
  "Hook `(BUFFER) -> nil' notifying `ebox-viewport' that BUFFER unmounted.")

(defun ebox--enqueue-mount (mount)
  "Invalidate cached mount indices and queue MOUNT for the next flush."
  (when (ebox-mount-p mount)
    (setf (ebox-mount-scope-cache mount) nil
          (ebox-mount-occlusion-cache mount) nil)
    (unless (ebox-mount-queued mount)
      (setf (ebox-mount-queued mount) t)
      (push mount ebox--queue))))

(defun ebox--mark-explicit-inherit (mount)
  "Record that MOUNT contains a node with an explicit `inherit' declaration."
  (when (ebox-mount-p mount)
    (setf (ebox-mount-explicit-inherit mount) t)))

;;;; Display locals and canvas background sync

(defconst ebox--display-locals
  '((bidi-paragraph-direction . left-to-right)
    (truncate-lines . t)
    (auto-hscroll-mode . nil)
    (hscroll-margin . 0)
    (long-line-threshold . nil)
    (line-spacing . nil)
    (display-line-numbers . nil)
    (line-prefix . nil)
    (wrap-prefix . nil))
  "Display settings of a mounted buffer and the values Ebox gives them.")

(defun ebox--own-display ()
  "Apply `ebox--display-locals' to the current buffer; return the old state."
  (mapcar (lambda (entry)
            (let ((variable (car entry)))
              (prog1 (list variable (local-variable-p variable) (symbol-value variable))
                (set (make-local-variable variable) (cdr entry)))))
          ebox--display-locals))

(defun ebox--restore-display (saved)
  "Restore display settings SAVED by `ebox--own-display' in the current buffer."
  (pcase-dolist (`(,variable ,local ,value) saved)
    (if local
        (set (make-local-variable variable) value)
      (kill-local-variable variable))))

(defun ebox--sole-flow-child (node)
  "Return NODE's sole non-absolute flow child, or nil when zero or multiple."
  (let ((seq (ebox-node-kids node))
        (sole nil)
        (multi nil))
    (when seq
      (let ((runs (ebox-seq-runs seq))
            (nr (ebox-seq-nr seq))
            (r 0))
        (while (and (< r nr) (not multi))
          (let* ((run (aref runs r))
                 (vec (ebox-run-vec run))
                 (n (ebox-run-n run))
                 (i 0))
            (while (and (< i n) (not multi))
              (let ((kid (aref vec i)))
                (unless (ebox--abs-p kid)
                  (if sole
                      (setq multi t sole nil)
                    (setq sole kid))))
              (setq i (1+ i))))
          (setq r (1+ r)))))
    sole))

(defun ebox--root-surface-bg (root)
  "Return the effective surface background of ROOT."
  (let ((node root) (bg nil))
    (while (and node (not bg))
      (let ((candidate (and (ebox-node-cs node)
                            (ebox-cs-bg (ebox-node-cs node)))))
        (if (stringp candidate)
            (setq bg candidate)
          (let ((kid (ebox--sole-flow-child node)))
            (if (and kid
                     (eql (ebox-node-w kid) (ebox-node-w node))
                     (eql (ebox-node-h kid) (ebox-node-h node)))
                (setq node kid)
              (setq node nil))))))
    bg))

(defun ebox--root-backdrop-brightness (root)
  "Return the combined brightness factor of full-canvas overlays on ROOT."
  (let* ((geo (and root (ebox-node-layout root)))
         (bw (and geo (ebox-geo-bw geo)))
         (bh (and geo (ebox-geo-bh geo)))
         (rw (and root (ebox-node-w root)))
         (rh (and root (ebox-node-h root)))
         (node root)
         (factor 1.0))
    (when (and bw bh (> bw 0) (> bh 0))
      (while node
        (let* ((ngeo (ebox-node-layout node))
               (nbw (or (and ngeo (ebox-geo-bw ngeo)) bw))
               (nbh (or (and ngeo (ebox-geo-bh ngeo)) bh)))
          (dolist (ov (ebox--live-overlays node))
            (when (and (ebox-node-placed ov) (not (ebox--hidden-p ov))
                       (<= (ebox-node-x ov) 0) (<= (ebox-node-y ov) 0)
                       (>= (+ (ebox-node-x ov) (ebox-node-w ov)) nbw)
                       (>= (+ (ebox-node-y ov) (ebox-node-h ov)) nbh))
              (when-let* ((filter (and (ebox-node-cs ov)
                                       (ebox--cv (ebox-node-cs ov) 'ebox/backdrop-filter)))
                          (b (cadr filter))
                          ((and (numberp b) (/= b 1))))
                (setq factor (* factor b))))))
        (let ((kid (ebox--sole-flow-child node)))
          (if (and kid
                   (eql (ebox-node-w kid) rw)
                   (eql (ebox-node-h kid) rh))
              (setq node kid)
            (setq node nil)))))
    factor))

(defun ebox--last-line-dominant-bg ()
  "Return the widest `:background' color on the buffer's last line, or nil."
  (save-excursion
    (goto-char (point-max))
    (let ((bol (line-beginning-position))
          (eol (point-max))
          (totals nil))
      (when (> eol bol)
        (let ((pos bol))
          (while (< pos eol)
            (let* ((next (or (next-single-property-change pos 'face nil eol) eol))
                   (bg (ebox--face-attribute (get-text-property pos 'face) :background)))
              (when (stringp bg)
                (let* ((w (ebox--part-width (buffer-substring pos next)))
                       (cell (assoc bg totals)))
                  (if cell
                      (setcdr cell (+ (cdr cell) w))
                    (push (cons bg w) totals))))
              (setq pos next))))
        (let ((best nil) (best-w -1))
          (dolist (entry totals best)
            (when (> (cdr entry) best-w)
              (setq best (car entry) best-w (cdr entry)))))))))

(defun ebox--canvas-background (mount)
  "Return (BG . DIMMED) for MOUNT's buffer canvas background."
  (let* ((root (ebox-mount-root mount))
         (vh (ebox-mount-vh mount))
         (exact-p (and (integerp vh) (> vh 0) (= (ebox-node-h root) vh)))
         (factor (ebox--root-backdrop-brightness root))
         (dimmed (/= factor 1.0))
         (root-bg (ebox--root-surface-bg root))
         (dimmed-root (and root-bg
                           (if dimmed
                               (or (ebox--backdrop-filter-color root-bg factor) root-bg)
                             root-bg)))
         (dimmed-default
          (and dimmed
               (when-let* ((base (ebox--backdrop-filter-default :background)))
                 (ebox--backdrop-filter-color base factor))))
         (hovered ebox--pointer-hover-node)
         (last-hovered-p
          (and (ebox-node-p hovered)
               (eq (ebox-node-root hovered) root)
               (ebox-node-layout hovered)
               (ebox-node-cs hovered)
               (let ((rline (+ (ebox--item-top-in-root hovered)
                               (ebox-geo-mt (ebox-node-layout hovered)))))
                 (>= (+ rline (ebox-node-h hovered)) (ebox-node-h root)))))
         (bg (if (and exact-p (or root-bg dimmed) (not last-hovered-p))
                 (or (ebox--last-line-dominant-bg) dimmed-root dimmed-default)
               (or dimmed-root dimmed-default))))
    (cons (and (stringp bg) bg) dimmed)))

(defvar-local ebox--region-remap-cookie nil
  "Buffer-local `face-remap-add-relative' cookie aligning `region' polarity.")

(defun ebox--dark-color-p (color)
  "Return non-nil when COLOR is dark in perceived brightness."
  (when-let* ((rgb (or (ebox--backdrop-filter-components color)
                       (and (stringp color)
                            (cdr (assoc-string color color-name-rgb-alist t))))))
    (< (+ (* 299 (nth 0 rgb)) (* 587 (nth 1 rgb)) (* 114 (nth 2 rgb)))
       (* 1000 32768))))

(defun ebox--sync-region-polarity (bg)
  "Keep Emacs `region' face as-is, remapping only when BG flips light/dark."
  (when ebox--region-remap-cookie
    (face-remap-remove-relative ebox--region-remap-cookie)
    (setq ebox--region-remap-cookie nil))
  (when (stringp bg)
    (let* ((canvas-dark (ebox--dark-color-p bg))
           (base-bg (ebox--backdrop-filter-default :background))
           (frame-dark (if base-bg
                           (ebox--dark-color-p base-bg)
                         (eq (frame-parameter nil 'background-mode) 'dark))))
      (unless (eq canvas-dark frame-dark)
        (setq ebox--region-remap-cookie
              (face-remap-add-relative
               'region
               :background (if canvas-dark "#264F78" "#CFE8FF")
               :foreground 'unspecified))))))

(defun ebox--sync-canvas (mount)
  "Paint MOUNT's buffer and fringe background to match its composited canvas."
  (pcase-let* ((`(,bg . ,dimmed) (ebox--canvas-background mount))
               (default-changed (not (and (equal bg (ebox-mount-canvas mount))
                                          (eq dimmed (ebox-mount-canvas-dimmed mount))))))
    (when default-changed
      (when-let* ((cookie (ebox-mount-canvas-cookie mount)))
        (face-remap-remove-relative cookie))
      (let ((cookie (and bg (face-remap-add-relative 'default :background bg))))
        (setq ebox--canvas-remap-entry (and cookie (cdr cookie)))
        (setf (ebox-mount-canvas mount) bg
              (ebox-mount-canvas-dimmed mount) dimmed
              (ebox-mount-canvas-cookie mount) cookie))
      (ebox--sync-region-polarity bg))
    (let ((fringe-bg (and dimmed bg)))
      (unless (equal fringe-bg (ebox-mount-fringe-canvas mount))
        (when-let* ((fcookie (ebox-mount-fringe-cookie mount)))
          (face-remap-remove-relative fcookie))
        (setf (ebox-mount-fringe-canvas mount) fringe-bg
              (ebox-mount-fringe-cookie mount)
              (and fringe-bg (face-remap-add-relative 'fringe :background fringe-bg)))))
    (when default-changed
      (ebox--compute-metric-key))
    (when-let* ((buf (ebox-mount-buffer mount))
                ((buffer-live-p buf)))
      (dolist (win (get-buffer-window-list buf nil t))
        (when (> (window-hscroll win) 0)
          (set-window-hscroll win 0))))))

(defun ebox--release-canvas (mount)
  "Remove the background remappings and last-line extension of MOUNT's buffer."
  (when-let* ((cookie (ebox-mount-canvas-cookie mount)))
    (face-remap-remove-relative cookie))
  (when-let* ((fcookie (ebox-mount-fringe-cookie mount)))
    (face-remap-remove-relative fcookie))
  (when-let* ((ov (ebox-mount-last-line-overlay mount)))
    (when (overlayp ov) (delete-overlay ov)))
  (when ebox--region-remap-cookie
    (face-remap-remove-relative ebox--region-remap-cookie)
    (setq ebox--region-remap-cookie nil))
  (setq ebox--canvas-remap-entry nil)
  (setf (ebox-mount-canvas mount) nil
        (ebox-mount-canvas-dimmed mount) nil
        (ebox-mount-canvas-cookie mount) nil
        (ebox-mount-fringe-canvas mount) nil
        (ebox-mount-fringe-cookie mount) nil
        (ebox-mount-last-line-overlay mount) nil))

;;;; Style pass

(defun ebox--style-apply-diff (node old new)
  "Update dirty flags, viewport tracking, and overlay hosting after style change."
  (setf (ebox-node-cs node) new
        (ebox-node-inter-cache node) nil)
  (when old (ebox--mark-path node))
  (if (ebox-cs-vunits new)
      (puthash node (ebox-cs-vunits new) ebox--viewport-nodes)
    (when (and old (ebox-cs-vunits old)) (remhash node ebox--viewport-nodes)))
  (if (and old (or (eq (ebox-cs-lkey old) (ebox-cs-lkey new))
                   (ebox--weight-only-change-p old new)))
      (setf (ebox-node-dirty node) (logior (ebox-node-dirty node) ebox--d-paint))
    (setf (ebox-node-intr node) nil
          (ebox-node-dirty node) (logior (ebox-node-dirty node) ebox--d-layout))
    (let* ((parent (ebox-node-parent node))
           (pgeo (and old parent (ebox-node-layout parent))))
      (when (and pgeo (or (eq (ebox-geo-kind pgeo) 'pos)
                          (not (eq (ebox-cs-outer old) (ebox-cs-outer new)))
                          (not (eq (ebox-cs-abs old) (ebox-cs-abs new)))))
        (setf (ebox-node-intr parent) nil
              (ebox-node-dirty parent)
              (logior (ebox-node-dirty parent) ebox--d-layout)))))
  (when old
    (when (and (ebox-cs-abs old) (not (ebox-cs-abs new)))
      (ebox--unhost node))
    (unless (eq (ebox--host-cs-p old) (ebox--host-cs-p new))
      (ebox--rehost-below node)))
  (when (and (ebox-cs-abs new) (ebox-node-parent node))
    (ebox--rehost node)
    (when-let* ((mount (ebox--ctx-mount))
                ((ebox--anchored-p node)))
      (cl-pushnew node (ebox-mount-anchored mount)))))

(defun ebox--style-pass (node parent-cs force)
  "Restyle NODE's dirty path under PARENT-CS; FORCE recomputes NODE."
  (let* ((changed nil)
         (old-cs (ebox-node-cs node))
         (old-env (ebox-node-env node))
         (old-asig (let ((a (and old-cs (ebox-node-asig node))))
                     (and a (aref a 2))))
         (restyled nil))
    (when (or force (/= 0 (logand (ebox-node-dirty node) ebox--d-style))
              (null old-cs))
      (setq restyled t)
      (let ((old old-cs)
            (new (ebox--node-style node parent-cs)))
        (setf (ebox-node-dirty node) (logand (ebox-node-dirty node) (lognot ebox--d-style)))
        (unless (eq old new)
          (setq changed t)
          (ebox--style-apply-diff node old new))))
    (let* ((cs (ebox-node-cs node))
           (mount (ebox--ctx-mount))
           (asig-changed
            (and restyled old-cs
                 (ebox--env-has-descendant-rules-p (ebox-node-env node))
                 (not (eq old-asig
                          (let ((a (ebox-node-asig node)))
                            (and a (aref a 2))))))))
      (cond
       ((or asig-changed
            (and changed
                 (not (and old-cs
                           (not (and mount (ebox-mount-explicit-inherit mount)))
                           (eq (ebox-cs-ikey old-cs) (ebox-cs-ikey cs)))))
            (not (eq old-env (ebox-node-env node))))
        (ebox--do-kids (child node) (ebox--style-pass child cs t)))
       ((/= 0 (logand (ebox-node-dirty node) ebox--d-desc))
        (dolist (kid (ebox-node-dkids node))
          (when (eq (ebox-node-parent kid) node)
            (ebox--style-pass kid cs nil))))))))

;;;; Flush orchestration

(defvar ebox-after-flush-functions nil
  "Abnormal hook run with each mount's buffer after a flush wrote it.")

(defun ebox-flush ()
  "Bring every queued mount's buffer up to date."
  (unless ebox--flushing
    (when ebox--queue (ebox--settle-measuring-frame))
    (let ((ebox--flushing t))
      (while ebox--queue
        (let ((mount (pop ebox--queue)))
          (setf (ebox-mount-queued mount) nil)
          (when (buffer-live-p (ebox-mount-buffer mount))
            (with-current-buffer (ebox-mount-buffer mount)
              (ebox--flush-mount mount))))))))

(defun ebox--collect-dirty-nodes (root)
  "Collect nodes with non-zero dirty bits along dirty paths from ROOT."
  (let ((acc nil))
    (cl-labels ((walk (node)
                  (let ((d (ebox-node-dirty node)))
                    (when (/= 0 (logand d 15))
                      (when (/= 0 (logand d 7))
                        (push node acc))
                      (when (/= 0 (logand d 8))
                        (ebox--do-kids (kid node) (walk kid)))))))
      (walk root))
    (nreverse acc)))

(defun ebox--flush-report (last)
  "Return the report plist for LAST, a (FLUSH STRATEGY . RANGES) record."
  (let ((ranges (cddr last)))
    (list :provider 'ebox
          :strategy (cadr last)
          :edits (length ranges)
          :lines (let ((n 0)) (dolist (e ranges n) (setq n (+ n (nth 2 e)))))
          :ranges (copy-tree ranges)
          :flush (car last))))

(defun ebox--flush-exclusive (mount root on-flush fresh dirty-nodes observer start)
  "Complete an exclusive paint-target flush for MOUNT without writing buffer text."
  (setf (ebox-mount-lines mount) (ebox-node-h root))
  (cl-incf (ebox-mount-flushes mount))
  (when (functionp on-flush)
    (funcall on-flush (ebox-mount-buffer mount) root
             (list :fresh fresh
                   :dirty dirty-nodes
                   :metrics (ebox--ctx-active-metrics)
                   :viewport (cons (ebox--ctx-vw) (ebox--ctx-vh)))))
  (let ((last (list (ebox-mount-flushes mount) 'paint-target)))
    (if (not observer)
        (setf (ebox-mount-last-report mount) last)
      (let ((report (list :flushes (ebox-mount-flushes mount)
                          :strategy 'paint-target
                          :duration-ms (* 1000.0 (- (float-time) start)))))
        (setf (ebox-mount-last-report mount) report)
        (funcall observer (ebox-mount-buffer mount) (copy-tree report))))))

(defun ebox--flush-buffer (mount root on-flush fresh dirty-nodes observer start)
  "Write MOUNT's layout edits to its buffer and deliver observer reports."
  (let* ((old-lines (ebox-mount-lines mount))
         (edits (if fresh 'full
                  (ebox--root-edits root (ebox--ctx-damage) old-lines))))
    (cond
     ((eq edits 'full) (ebox--paint-all mount))
     (edits (ebox--apply-edits mount edits)))
    (cl-incf (ebox-mount-flushes mount))
    (when (functionp on-flush)
      (funcall on-flush (ebox-mount-buffer mount) root
               (list :fresh fresh
                     :dirty dirty-nodes
                     :metrics (ebox--ctx-active-metrics)
                     :viewport (cons (ebox--ctx-vw) (ebox--ctx-vh)))))
    (let ((last (if (eq edits 'full)
                    (cl-list* (ebox-mount-flushes mount) 'full
                              (list (list 0 old-lines (ebox-mount-lines mount))))
                  (cl-list* (ebox-mount-flushes mount) 'lines edits))))
      (if (not observer)
          (setf (ebox-mount-last-report mount) last)
        (let ((report (append (ebox--flush-report last)
                              (list :duration-ms (* 1000.0 (- (float-time) start))))))
          (setf (ebox-mount-last-report mount) report)
          (funcall observer (ebox-mount-buffer mount) (copy-tree report)))))
    (ebox--sync-canvas mount)))

(defun ebox--flush-mount (mount)
  "Restyle, relayout and repaint MOUNT's dirty subtree."
  (let* ((root (ebox-mount-root mount))
         (pt (ebox-mount-paint-target mount))
         (buf (ebox-mount-buffer mount))
         (ctx (ebox--layout-ctx-make
               :vw (ebox-mount-vw mount)
               :vh (ebox-mount-vh mount)
               :current-mount mount
               :measure-buffer buf
               :measure-override (and pt (plist-get pt :measure-fn))
               :measure-tag (and pt (plist-get pt :metric-tag))
               :damage (ebox-mount-report mount)
               :record t))
         (ebox--ctx ctx)
         (fresh (or (zerop (ebox-mount-flushes mount))
                    (null (ebox-node-layout root))))
         (observer (ebox-mount-observer mount))
         (start (and observer (float-time))))
    (setf (ebox--layout-ctx-active-metric-key ctx) (ebox--compute-metric-key)
          (ebox--layout-ctx-active-metrics ctx) (ebox--display-metrics buf)
          (ebox--layout-ctx-active-row-strut ctx) (ebox--row-strut)
          (ebox-mount-report mount) nil
          (ebox-mount-scope-cache mount) nil
          (ebox-mount-occlusion-cache mount) nil)
    (when (or (ebox--ctx-damage) (/= 0 (logand (ebox-node-dirty root) 15)))
      (let ((dirty-nodes (and pt (ebox--collect-dirty-nodes root))))
        (ebox--style-pass root nil nil)
        (ebox--layout root (ebox--ctx-vw)
                      (if (memq (ebox-node-tag root) '(text image)) 'shrink 'stretch)
                      (ebox--ctx-vh))
        (when (ebox-mount-anchored mount)
          (setf (ebox-mount-anchored mount)
                (ebox--place-anchored root (ebox-mount-anchored mount))))
        (ebox--ctx-set-damage (ebox--damage-prune (ebox--ctx-damage)))
        (dolist (damage (ebox--ctx-damage))
          (let ((owner (ebox--damage-owner (car damage))))
            (ebox--uncache owner)
            (when (and pt (ebox-node-p owner) (not (memq owner dirty-nodes)))
              (push owner dirty-nodes))))
        (setf (ebox-mount-occlusion-cache mount) nil)
        (let ((exclusive (and pt (eq (plist-get pt :mode) 'exclusive)))
              (on-flush (and pt (plist-get pt :on-flush))))
          (if exclusive
              (ebox--flush-exclusive mount root on-flush fresh dirty-nodes observer start)
            (ebox--flush-buffer mount root on-flush fresh dirty-nodes observer start))
          (run-hook-with-args 'ebox-after-flush-functions buf))))))

(defun ebox-buffer-set-observer (buffer-or-name observer)
  "Call OBSERVER with the buffer and a report plist after each flush.
The report contains :provider (always ebox), :strategy (lines or full),
:edits, :lines, :ranges, :flush and :duration-ms.  Nil OBSERVER removes
observation."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (unless mount (user-error "No mounted Ebox tree in %s" buffer-or-name))
    (setf (ebox-mount-observer mount) observer)))

(defun ebox-buffer-update-report (&optional buffer-or-name)
  "Return a copy of the report of BUFFER-OR-NAME's latest flush, or nil."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (unless mount (user-error "No mounted Ebox tree in %s" buffer-or-name))
    (let ((last (ebox-mount-last-report mount)))
      (if (keywordp (car-safe last))
          (copy-tree last)
        (and last (ebox--flush-report last))))))

;;;; Rendering, mounting, and viewport sizing

(defun ebox--input-root (input)
  "Return a root node for INPUT, a node or author form."
  (if (ebox-node-p input) input (ebox-build input)))

(defvar ebox--root-style-ctx (make-hash-table :test #'eq :weakness 'key)
  "Last style context key under which each standalone root was rendered.")

(defun ebox-render (input)
  "Render INPUT, a node or author form, and return its lines as a string.
The viewport is `ebox-viewport-width' by `ebox-viewport-height'.  Glyphs
are measured under the current buffer's faces, so its text scale applies."
  (let* ((root (ebox--input-root input))
         (buf (current-buffer))
         (ctx (ebox--layout-ctx-make
               :vw (ebox--default-viewport-width)
               :vh (ebox--default-viewport-height)
               :measure-buffer buf
               :record nil
               :damage nil))
         (ebox--ctx ctx))
    (when (ebox-node-parent root)
      (signal 'ebox-error (list "Cannot render a non-root node")))
    (setf (ebox--layout-ctx-active-metric-key ctx) (ebox--compute-metric-key)
          (ebox--layout-ctx-active-metrics ctx) (ebox--display-metrics buf))
    (ebox--settle-measuring-frame)
    (let* ((sctx (ebox--cs-context-tables))
           (stale (not (eq sctx (gethash root ebox--root-style-ctx)))))
      (when stale (puthash root sctx ebox--root-style-ctx))
      (ebox--style-pass root nil stale))
    (ebox--layout root (ebox--ctx-vw)
                  (if (memq (ebox-node-tag root) '(text image)) 'shrink 'stretch)
                  (ebox--ctx-vh))
    (ebox--place-anchored root (ebox--collect-anchored root))
    (ebox--carry-string-mouse-face
     (mapconcat (lambda (i) (apply #'concat (ebox--root-parts root i)))
                (number-sequence 0 (1- (ebox-node-h root))) "\n"))))

(defun ebox-viewport-window-width (window)
  "Return the pixel width WINDOW offers to a mounted tree, or nil when dead."
  (when (window-live-p window)
    (ebox--tm-window-usable-width window)))

(defun ebox--display-window (buffer)
  "Return the window whose size defines BUFFER's viewport."
  (or (and (eq (window-buffer (selected-window)) buffer) (selected-window))
      (get-buffer-window buffer (selected-frame))
      (get-buffer-window buffer t)))

(defun ebox-viewport-measure (buffer-or-name &optional width height)
  "Return the (WIDTH . HEIGHT) viewport BUFFER-OR-NAME's display offers.
Non-nil WIDTH or HEIGHT fixes that dimension, as for a fixed mount."
  (let ((window (ebox--display-window (get-buffer buffer-or-name))))
    (cons (or width
              ebox-viewport-width
              (and window (ebox-viewport-window-width window))
              (ebox--default-viewport-width))
          (or height
              ebox-viewport-height
              (and window
                   (floor (window-body-height window t)
                          (plist-get (ebox--display-metrics buffer-or-name) :line-height)))
              (ebox--default-viewport-height)))))

(defun ebox--measure-viewport (mount)
  "Return (WIDTH . HEIGHT) for MOUNT's current display."
  (ebox-viewport-measure (ebox-mount-buffer mount)
                         (ebox-mount-fixed-vw mount) (ebox-mount-fixed-vh mount)))

(defun ebox-mount (buffer-or-name input &rest options)
  "Mount INPUT, a root node or author form, in BUFFER-OR-NAME and return the root.
OPTIONS may contain :width and :height to fix the viewport, :observer for
flush reporting, :keyboard-owner (`ebox' or `host'), and :paint-target."
  (let ((observer (plist-get options :observer))
        (kb-owner (or (plist-get options :keyboard-owner) 'ebox))
        (paint-target (plist-get options :paint-target)))
    (unless (or (null observer) (functionp observer))
      (signal 'wrong-type-argument (list 'functionp observer)))
    (unless (memq kb-owner '(ebox host))
      (signal 'wrong-type-argument (list '(member ebox host) kb-owner)))
    (let* ((buffer (get-buffer-create buffer-or-name))
           (root (ebox--input-root input)))
      (when (ebox-node-parent root)
        (signal 'ebox-error (list "Cannot mount a non-root node")))
      (with-current-buffer buffer
        (when ebox--buffer-mount (ebox-unmount-buffer buffer))
        (let ((mount (ebox-mount--make :root root :buffer buffer
                                       :fixed-vw (plist-get options :width)
                                       :fixed-vh (plist-get options :height)
                                       :observer observer
                                       :keyboard-owner kb-owner
                                       :paint-target paint-target
                                       :display-saved (ebox--own-display))))
          (pcase-let ((`(,w . ,h) (ebox--measure-viewport mount)))
            (setf (ebox-mount-vw mount) w (ebox-mount-vh mount) h))
          (setf (ebox-node-mount root) mount
                (ebox-mount-anchored mount) (ebox--collect-anchored root))
          (setq ebox--buffer-mount mount)
          (add-hook 'kill-buffer-hook #'ebox--buffer-killed nil t)
          (when ebox--buffer-mode-fn (funcall ebox--buffer-mode-fn 1))
          (when ebox--mount-added-fn (funcall ebox--mount-added-fn buffer))
          (setf (ebox-node-dirty root) (logior (ebox-node-dirty root) 15))
          (let ((ebox--batch-depth 0))
            (setf (ebox-mount-queued mount) t)
            (push mount ebox--queue)
            (ebox-flush))))
      root)))

(defun ebox-render-to-buffer (buffer-or-name input &rest options)
  "Mount INPUT in BUFFER-OR-NAME with OPTIONS and return the buffer.
See `ebox-mount'."
  (apply #'ebox-mount buffer-or-name input options)
  (get-buffer buffer-or-name))

(defvar ebox-unmount-functions nil
  "Abnormal hook run with a buffer whose mount is being released.")

(defun ebox--release-mount (mount)
  "Detach MOUNT from its root, active sessions, and anchors."
  (when ebox--session-release-fn
    (funcall ebox--session-release-fn mount))
  (mapc (lambda (a) (set-marker (cdr a) nil)) (ebox-mount-anchors mount))
  (setf (ebox-mount-anchors mount) []
        (ebox-mount-scope-cache mount) nil
        (ebox-mount-occlusion-cache mount) nil)
  (setq ebox--queue (delq mount ebox--queue))
  (let ((root (ebox-mount-root mount)))
    (when (eq (ebox-node-mount root) mount)
      (setf (ebox-node-mount root) nil))))

(defun ebox--release-buffer-mount (buffer)
  "Run BUFFER's unmount hooks and release its mount state."
  (when ebox--buffer-mount
    (let ((mount ebox--buffer-mount))
      (run-hook-with-args 'ebox-unmount-functions buffer)
      (when-let* ((pt (ebox-mount-paint-target mount))
                  (on-unmount (plist-get pt :on-unmount)))
        (when (functionp on-unmount)
          (condition-case err
              (funcall on-unmount buffer)
            (error (message "ebox: paint-target unmount hook failed: %S" err)))))
      (when ebox--hover-release-fn
        (funcall ebox--hover-release-fn mount))
      (ebox--restore-display (ebox-mount-display-saved mount))
      (ebox--release-canvas mount)
      (ebox--release-mount mount)
      (setq ebox--buffer-mount nil)
      (remove-hook 'kill-buffer-hook #'ebox--buffer-killed t)
      (when ebox--mount-removed-fn (funcall ebox--mount-removed-fn buffer))
      t)))

(defun ebox--buffer-killed ()
  "Release the mount of the buffer being killed."
  (ebox--release-buffer-mount (current-buffer)))

(defun ebox-unmount-buffer (&optional buffer-or-name)
  "Release the mount of BUFFER-OR-NAME, keeping its text.  Return non-nil if any."
  (let ((buffer (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (ebox--release-buffer-mount buffer)
          (when ebox--buffer-mode-fn (funcall ebox--buffer-mode-fn -1))
          t)))))

;;;; Metric refresh and refit

(defvar ebox-display-change-functions nil
  "Abnormal hook run with a mounted buffer after its display metrics settle.")

(defvar ebox-viewport-prepare-functions nil
  "Abnormal hook run with a mounted buffer after its viewport size updated.")

(defvar ebox-viewport-change-functions nil
  "Abnormal hook run with a mounted buffer after its viewport size changed.")

(defun ebox--mark-metrics-stale (node)
  "Mark NODE and every descendant stale in style, layout and paint."
  (setf (ebox-node-intr node) nil
        (ebox-node-dirty node) (logior (ebox-node-dirty node) 15))
  (ebox--do-kids (kid node)
    (ebox--mark-metrics-stale kid)))

(defun ebox--refresh-metrics (&optional buffer-or-name)
  "Lay BUFFER-OR-NAME's mounted tree out again after a glyph metric change."
  (when-let* ((mount (ebox-buffer-mount buffer-or-name)))
    (with-current-buffer (ebox-mount-buffer mount)
      (let* ((root (ebox-mount-root mount))
             (before (cons (ebox-mount-vw mount) (ebox-mount-vh mount)))
             (viewport (ebox--measure-viewport mount)))
        (setf (ebox-mount-vw mount) (car viewport)
              (ebox-mount-vh mount) (cdr viewport))
        (ebox--mark-metrics-stale root)
        (ebox--enqueue root)
        (ebox--settle)
        (run-hook-with-args 'ebox-display-change-functions (current-buffer))
        (unless (equal before viewport)
          (run-hook-with-args 'ebox-viewport-change-functions (current-buffer)))))))

(defun ebox-mount-set-viewport (buffer-or-name width height)
  "Lay out BUFFER-OR-NAME's mount for a WIDTH by HEIGHT viewport.
Nil WIDTH or HEIGHT follows the display window."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (when mount
      (setf (ebox-mount-fixed-vw mount) width
            (ebox-mount-fixed-vh mount) height)
      (ebox-refit buffer-or-name))))

(defun ebox--fit-window-start (window)
  "Start WINDOW at its buffer start when the whole buffer fits its body."
  (when (> (window-start window) (point-min))
    (let* ((body (window-body-height window t))
           (limit (+ body
                     (window-header-line-height window)
                     (window-tab-line-height window)
                     1)))
      (when (<= (cdr (window-text-pixel-size window (point-min) (point-max)
                                             nil limit))
                body)
        (set-window-start window (point-min) t)))))

(defun ebox-refit (&optional buffer-or-name)
  "Relayout BUFFER-OR-NAME's mount when its viewport size changed.
A window showing the whole buffer starts at its top again.  Return non-nil
when the layout changed."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (when mount
      (with-current-buffer (ebox-mount-buffer mount)
        (prog1
            (pcase-let ((`(,w . ,h) (ebox--measure-viewport mount)))
              (unless (and (eql w (ebox-mount-vw mount)) (eql h (ebox-mount-vh mount)))
                (let ((root (ebox-mount-root mount))
                      (width (not (eql w (ebox-mount-vw mount))))
                      (height (not (eql h (ebox-mount-vh mount)))))
                  (setf (ebox-mount-vw mount) w (ebox-mount-vh mount) h)
                  (when (or width (null (ebox-node-cs root)) (ebox-cs-vcbh (ebox-node-cs root)))
                    (ebox--mark root ebox--d-layout))
                  (maphash (lambda (node units)
                             (when (and (eq (ebox-node-root node) root)
                                        (or (and width (memq 'vw units))
                                            (and height (memq 'vh units))))
                               (ebox--mark node (logior ebox--d-layout ebox--d-style))))
                           ebox--viewport-nodes)
                  (ebox-with-batch
                    (run-hook-with-args 'ebox-viewport-prepare-functions
                                        (ebox-mount-buffer mount)))
                  (ebox--settle))
                (run-hook-with-args 'ebox-viewport-change-functions
                                    (ebox-mount-buffer mount))
                t))
          (dolist (window (get-buffer-window-list nil nil t))
            (ebox--fit-window-start window)))))))

(defun ebox-mount-viewport (&optional buffer-or-name)
  "Return (WIDTH . HEIGHT) of BUFFER-OR-NAME's mounted viewport, or nil."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (and mount (cons (ebox-mount-vw mount) (ebox-mount-vh mount)))))

(defun ebox-mount-flush-count (&optional buffer-or-name)
  "Return the number of flushes that wrote BUFFER-OR-NAME's mount."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (if mount (ebox-mount-flushes mount) 0)))

(setq ebox--enqueue-mount-fn #'ebox--enqueue-mount
      ebox--flush-fn #'ebox-flush
      ebox--mark-explicit-inherit-fn #'ebox--mark-explicit-inherit)

(provide 'ebox-buffer)

;;; ebox-buffer.el ends here
