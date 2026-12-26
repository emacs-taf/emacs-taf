;;; ebox-cursor.el --- Column-scoped cursor motion and scroll anchoring -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Provides column-confined cursor motion and logical `(pane, content-line, x)'
;; scroll anchoring so multi-column `:overflow scroll' surfaces keep point and
;; mark stable across neighbor scrolls, content scrolls, and viewport clamping.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-paint)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)
(require 'ebox-scroll)

;;;; Buffer-local state

(defvar-local ebox-cursor-locked-pane nil
  "Enclosing pane `ebox-node' confining cursor motion and region selection.")

(defvar-local ebox-pointer-text-action-function nil
  "Optional callback `(EVENT KIND POS PANE)' for canvas text pointer events.
KIND is `text' when pressing selectable non-control text, `non-text' on blank
layout cells, borders or graphics, and `control' before an interactive control
press or drag executes.")

(defvar-local ebox--cursor-goal-x nil
  "Preserved local pixel X offset inside the active pane across line steps.")

(defvar-local ebox--cursor-scroll-goal-x nil
  "Preserved local pixel X offset inside the active pane across scrolls.")

(defvar-local ebox--cursor-mark-anchor nil
  "Logical mark anchor `(PANE CONTENT-LINE LOCAL-X)' for multi-screen regions.")

(defvar ebox--cursor-inhibit-scroll-sync nil
  "Non-nil while a cursor command scrolls its own pane and places point itself.")

;;;; Cell classification and pane resolution

(defun ebox--display-has-image-p (disp)
  "Return non-nil when display property DISP renders an image or slice."
  (when (consp disp)
    (or (eq (car disp) 'image)
        (cl-some (lambda (item) (memq (car-safe item) '(image slice))) disp))))

(defun ebox--real-cell-at-p (pos &optional object)
  "Return non-nil when POS in OBJECT (nil for current buffer) is authored text."
  (let ((ch (if object
                (and (>= pos 0) (< pos (length object)) (aref object pos))
              (char-after pos))))
    (and ch
         (not (memq ch '(?\n ?\u200b)))
         (not (get-text-property pos 'ebox-border object))
         (not (get-text-property pos 'ebox-kitty-image object))
         (let ((disp (get-text-property pos 'display object))
               (node (get-text-property pos 'ebox-node object)))
           (and (not (ebox--display-has-image-p disp))
                (ebox-node-p node)
                (ebox-node-text-p node)
                (or (not (ebox--fixed-space-width disp))
                    (not (ebox--hidden-p node))))))))

(defun ebox--visible-glyph-at-p (pos &optional object)
  "Return non-nil when POS in OBJECT is a non-whitespace authored text glyph."
  (and (ebox--real-cell-at-p pos object)
       (not (memq (if object (aref object pos) (char-after pos)) '(?\s ?\t)))))

(defun ebox--interactive-cell-p (pos)
  "Return non-nil when buffer POS carries an interactive pointer keymap."
  (let ((km (get-text-property pos 'keymap)))
    (and (keymapp km)
         (or (lookup-key km [mouse-1]) (lookup-key km [down-mouse-1]))
         t)))

(defun ebox-text-selectable-at-p (&optional position buffer-or-name allow-interactive)
  "Return non-nil when POSITION in BUFFER-OR-NAME sits on selectable text.
Interactive controls return nil unless ALLOW-INTERACTIVE is non-nil; leading
and trailing layout padding spaces inside text nodes also return nil."
  (let ((buf (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (when-let* (((buffer-live-p buf))
                (mount (ebox-buffer-mount buf)))
      (with-current-buffer buf
        (let ((pos (or position (point))))
          (and (integer-or-marker-p pos)
               (>= pos (point-min))
               (< pos (point-max))
               (ebox--real-cell-at-p pos)
               (or allow-interactive (not (ebox--interactive-cell-p pos)))
               (or (not (memq (char-after pos) '(?\s ?\t)))
                   (when-let* ((pane (ebox-cursor-pane-at pos buf))
                               (m (ebox--pane-metrics pane mount))
                               (info (ebox--pane-row-info
                                      m mount (ebox--line-of mount pos))))
                     (and (not (plist-get info :empty-p))
                          (>= pos (plist-get info :text-beg))
                          (< pos (plist-get info :text-end)))))
               t))))))

(defun ebox--node-effectively-hidden-p (node)
  "Return non-nil when NODE or any ancestor carries `:visibility hidden'."
  (let ((cur node) (hidden nil))
    (while (and cur (not hidden))
      (when (ebox--hidden-p cur) (setq hidden t))
      (setq cur (ebox-node-parent cur)))
    hidden))

(defun ebox--visual-parent (node)
  "Return NODE's visual containing box (overlay host for `:position absolute')."
  (if (and (ebox-node-cs node) (ebox--abs-p node))
      (ebox-node-host node)
    (ebox-node-parent node)))

(defun ebox--visual-children (parent)
  "Return visible laid-out child and positioned overlay boxes hosted by PARENT."
  (when (and (ebox-node-p parent) (ebox-node-layout parent))
    (let ((acc nil))
      (ebox--do-kids (c parent)
        (when (and (not (ebox-node-text-p c))
                   (not (and (ebox-node-cs c) (ebox--abs-p c)))
                   (ebox-node-layout c)
                   (not (ebox--hidden-p c))
                   (> (ebox-node-w c) 0)
                   (> (ebox-node-h c) 0))
          (push c acc)))
      (dolist (o (ebox--live-overlays parent))
        (when (and (ebox-node-p o)
                   (not (ebox-node-text-p o))
                   (ebox-node-placed o)
                   (ebox-node-layout o)
                   (not (ebox--hidden-p o))
                   (> (ebox-node-w o) 0)
                   (> (ebox-node-h o) 0))
          (cl-pushnew o acc :test #'eq)))
      (nreverse acc))))

(defun ebox--box-rect (node)
  "Return `(X0 Y0 X1 Y1)' root-relative bounds of laid-out box NODE."
  (let ((xy (ebox--root-xy node)))
    (list (car xy) (cdr xy)
          (+ (car xy) (ebox-node-w node))
          (+ (cdr xy) (ebox-node-h node)))))

(defun ebox--rects-side-by-side-p (ra rb min-w)
  "Return non-nil when rects RA and RB share rows in disjoint >= MIN-W columns."
  (and (>= (- (nth 2 ra) (nth 0 ra)) min-w)
       (>= (- (nth 2 rb) (nth 0 rb)) min-w)
       (< (max (nth 1 ra) (nth 1 rb)) (min (nth 3 ra) (nth 3 rb)))
       (or (<= (nth 2 rb) (+ (nth 0 ra) 2))
           (>= (nth 0 rb) (- (nth 2 ra) 2)))))

(defun ebox--parent-has-columns-p (parent min-w)
  "Return non-nil when PARENT hosts >= 2 side-by-side multi-row column boxes."
  (let ((tall (cl-remove-if-not (lambda (c) (>= (ebox-node-h c) 4))
                                (ebox--visual-children parent)))
        (found nil))
    (while (and tall (not found))
      (let* ((a (pop tall))
             (ra (ebox--box-rect a)))
        (dolist (b tall)
          (when (ebox--rects-side-by-side-p ra (ebox--box-rect b) min-w)
            (setq found t)))))
    found))

(defun ebox--box-pane-candidate-p (node &optional min-w)
  "Return non-nil when box NODE forms an independent cursor/selection region."
  (when (and (ebox-node-p node)
             (not (ebox-node-text-p node))
             (ebox-node-layout node)
             (not (ebox--node-effectively-hidden-p node)))
    (or (ebox--scrollable-p node)
        (when-let* ((parent (ebox--visual-parent node))
                    ((ebox-node-layout parent)))
          (let* ((mw (or min-w
                         (* 10 (max 1 (or (plist-get (ebox-display-metrics
                                                      (current-buffer))
                                                     :char-width)
                                          1)))))
                 (nw (ebox-node-w node))
                 (nh (ebox-node-h node))
                 (pw (ebox-node-w parent))
                 (ph (ebox-node-h parent))
                 (r (ebox--box-rect node))
                 (kids (ebox--visual-children parent)))
            (or
             ;; 1. Side-by-side layout column (`flex', `grid', `row', or `:position absolute').
             (and (>= nh 4) (>= nw mw)
                  (cl-some (lambda (s)
                             (and (not (eq s node))
                                  (>= (ebox-node-h s) 4)
                                  (ebox--rects-side-by-side-p
                                   r (ebox--box-rect s) mw)))
                           kids))
             ;; 2. Bounded floating `:position absolute' overlay (modal, drawer, poster panel).
             (and (ebox-node-cs node) (ebox--abs-p node)
                  (>= nh 2) (>= nw mw) (< nw (- pw 2)))
             ;; 3. Horizontal band (header, toolbar, player bar, footer) sibling to columns.
             (and (>= nh 1) (< nh ph)
                  (not (ebox--parent-has-columns-p node mw))
                  (or (ebox--parent-has-columns-p parent mw)
                      (cl-some (lambda (s)
                                 (and (not (eq s node))
                                      (ebox--parent-has-columns-p s mw)))
                               kids))
                  (cl-every (lambda (s)
                              (or (eq s node)
                                  (let ((sr (ebox--box-rect s)))
                                    (>= (max (nth 1 r) (nth 1 sr))
                                        (min (nth 3 r) (nth 3 sr))))))
                            kids))))))))

(defun ebox-cursor-pane-at (&optional position buffer-or-name)
  "Return the enclosing box pane or scroll container at POSITION in BUFFER-OR-NAME."
  (let ((buf (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (when-let* ((mount (ebox-buffer-mount buf))
                (root (ebox-mount-root mount)))
      (with-current-buffer buf
        (let* ((limit (max (point-min) (1- (point-max))))
               (pos (max (point-min) (min (or position (point)) limit)))
               (mw (* 10 (max 1 (or (plist-get (ebox-display-metrics buf)
                                               :char-width)
                                    1))))
               (cur (ebox-node-at pos buf))
               (bottom-up nil))
          (while cur
            (push cur bottom-up)
            (setq cur (ebox--visual-parent cur)))
          (setq bottom-up (nreverse bottom-up))
          (or (cl-find-if (lambda (n)
                            (and (ebox--scrollable-p n)
                                 (ebox--pane-metrics n mount)))
                          bottom-up)
              (cl-find-if (lambda (n)
                            (and (ebox--box-pane-candidate-p n mw)
                                 (ebox--pane-metrics n mount)))
                          bottom-up)
              root))))))

(defun ebox--active-pane (&optional mount)
  "Return the live active cursor pane for MOUNT (default current buffer mount)."
  (let ((m (or mount ebox--buffer-mount)))
    (when m
      (if (and (ebox-node-p ebox-cursor-locked-pane)
               (ebox--node-live-p ebox-cursor-locked-pane m))
          ebox-cursor-locked-pane
        (let ((resolved (ebox-cursor-pane-at (point) (ebox-mount-buffer m))))
          (when ebox-cursor-locked-pane
            (setq ebox-cursor-locked-pane resolved))
          resolved)))))

(defun ebox-cursor-panes (&optional buffer-or-name root)
  "Return visible column or scroll pane nodes in BUFFER-OR-NAME in `(X, Y)' order.
Optional ROOT restricts traversal to ROOT's subtree."
  (let ((buf (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (when-let* ((mount (ebox-buffer-mount buf))
                (top (or root (ebox-mount-root mount))))
      (with-current-buffer buf
        (let ((candidates nil)
              (mw (* 10 (max 1 (or (plist-get (ebox-display-metrics buf)
                                              :char-width)
                                   1)))))
          (ebox-node-walk
           top
           (lambda (node)
             (when (and (ebox--box-pane-candidate-p node mw)
                        (ebox--pane-metrics node mount))
               (push node candidates))))
          (let* ((leaf-panes
                  (cl-remove-if
                   (lambda (cand)
                     (cl-some (lambda (other)
                                (and (not (eq cand other))
                                     (ebox-node-ancestor-p cand other)))
                              candidates))
                   candidates))
                 (ordered
                  (sort leaf-panes
                        (lambda (a b)
                          (let ((ma (ebox--pane-metrics a mount))
                                (mb (ebox--pane-metrics b mount)))
                            (if (/= (plist-get ma :px0) (plist-get mb :px0))
                                (< (plist-get ma :px0) (plist-get mb :px0))
                              (< (plist-get ma :py0) (plist-get mb :py0))))))))
            (or ordered (and (ebox--pane-metrics top mount) (list top)))))))))

;;;; Pane metrics and per-row horizontal spans

(defun ebox--pane-metrics (pane mount)
  "Return layout and scroll metrics plist for PANE in MOUNT, or nil."
  (let ((geo (and pane (ebox-node-layout pane)))
        (cs (and pane (ebox-node-cs pane))))
    (when (and geo cs mount (> (ebox-mount-lines mount) 0)
               (not (ebox--node-effectively-hidden-p pane)))
      (let* ((xy (ebox--root-xy pane))
             (band (ebox--clip-vertical-band pane mount))
             (px0 (+ (car xy) (ebox-geo-ml geo) (ebox-geo-bl geo) (ebox-geo-pl geo)))
             (cw (max 0 (ebox-geo-cw geo)))
             (raw-py0 (+ (cdr xy) (ebox-geo-mt geo) (ebox-geo-pt geo)))
             (vh (max 0 (ebox-geo-vh geo)))
             (raw-ch (max 0 (ebox-geo-ch geo)))
             (scrollable (and (ebox--scrollable-p pane) t))
             (ch (if scrollable raw-ch (max vh raw-ch)))
             (scroll (if scrollable (ebox-node-scroll-offset pane) 0))
             (avail (if scrollable (max 0 (min vh (- ch scroll))) vh))
             (py0 (max (car band) raw-py0))
             (py1 (min (cdr band) (ebox-mount-lines mount) (+ raw-py0 avail))))
        (when (< py0 py1)
          (list :pane pane :px0 px0 :px1 (+ px0 cw) :cw cw
                :raw-py0 raw-py0 :py0 py0 :py1 py1 :vh vh :ch ch
                :scroll scroll :max-scroll (if scrollable (max 0 (- ch vh)) 0)
                :scrollable-p scrollable))))))

(defun ebox--skip-row-strut (pos limit)
  "Advance POS past a leading zero-width row strut before LIMIT."
  (if (and (< pos limit) (eq (char-after pos) ?\u200b)) (1+ pos) pos))

(defun ebox--empty-row-slot (col-beg col-end)
  "Return best cursor anchor inside empty spacer slice COL-BEG..COL-END."
  (let ((p col-beg) (best col-beg) (best-w -1))
    (while (< p col-end)
      (let ((w (or (ebox--fixed-space-width (get-text-property p 'display)) 0)))
        (when (> w best-w) (setq best p best-w w)))
      (setq p (1+ p)))
    best))

(defun ebox--pane-row-info (metrics mount row)
  "Return horizontal span plist for METRICS on root line ROW in MOUNT."
  (save-excursion
    (ebox--goto-line mount row)
    (let* ((bol (point))
           (eol (line-end-position))
           (px0 (plist-get metrics :px0))
           (px1 (plist-get metrics :px1))
           (raw-beg (if (<= px0 0) bol (ebox--pos-at-x bol px0)))
           (col-beg (ebox--skip-row-strut (min eol (max bol raw-beg)) eol))
           (col-end (min eol (max col-beg (ebox--pos-at-x bol px1))))
           (first-real nil)
           (last-real nil)
           (p col-beg))
      (while (< p col-end)
        (when (ebox--visible-glyph-at-p p)
          (unless first-real (setq first-real p))
          (setq last-real p))
        (setq p (1+ p)))
      (if first-real
          (list :row row :bol bol :eol eol :col-beg col-beg :col-end col-end
                :text-beg first-real :text-end (min eol (1+ last-real))
                :empty-p nil)
        (let ((slot (ebox--empty-row-slot col-beg col-end)))
          (list :row row :bol bol :eol eol :col-beg col-beg :col-end col-end
                :text-beg slot :text-end slot :empty-p t))))))

(defun ebox--pos-pixel-x (pos)
  "Return pixel X from line beginning to buffer POS."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position)))
      (if (<= pos bol) 0 (ebox--measure-raw (buffer-substring bol pos))))))

(defun ebox--place-on-row-at-dx (metrics mount row dx)
  "Return buffer position on ROW in METRICS closest to local pixel offset DX."
  (let* ((info (ebox--pane-row-info metrics mount row))
         (tbeg (plist-get info :text-beg))
         (tend (plist-get info :text-end)))
    (if (plist-get info :empty-p)
        tbeg
      (let* ((target-x (+ (plist-get metrics :px0) (max 0 dx)))
             (raw (ebox--pos-at-x (plist-get info :bol) target-x)))
        (max tbeg (min tend raw))))))

(defun ebox--sync-windows-point (pos)
  "Keep displaying windows' `window-point' synced to POS."
  (dolist (win (get-buffer-window-list (current-buffer) nil t))
    (set-window-point win pos)
    (when (ebox--tree-fits-window-p win)
      (set-window-start win (point-min) t))))

;;;; Mark anchor tracking and scroll stability

(defun ebox--point-logical-anchor (&optional pos)
  "Return `(PANE CONTENT-LINE LOCAL-X)' for POS (default point), or nil."
  (when-let* ((mount ebox--buffer-mount)
              (pt (or pos (point)))
              (pane (ebox--active-pane mount))
              (m (ebox--pane-metrics pane mount)))
    (let* ((line (ebox--line-of mount pt))
           (ci (+ (plist-get m :scroll) (- line (plist-get m :raw-py0))))
           (dx (max 0 (- (ebox--pos-pixel-x pt) (plist-get m :px0)))))
      (list pane ci dx))))

(defun ebox--record-mark-anchor ()
  "Record logical `(PANE CONTENT-LINE LOCAL-X)' when mark activates."
  (when (and ebox--buffer-mount (mark t))
    (setq ebox--cursor-mark-anchor (ebox--point-logical-anchor (mark t)))))

(defun ebox--clear-mark-anchor ()
  "Clear cached logical mark anchor when mark deactivates."
  (setq ebox--cursor-mark-anchor nil))

(defun ebox--clamp-point-to-locked-pane ()
  "Clamp point into `ebox-cursor-locked-pane' after a cross-column mouse drag."
  (when-let* ((mount ebox--buffer-mount)
              (pane (and (ebox-node-p ebox-cursor-locked-pane)
                         (ebox--node-live-p ebox-cursor-locked-pane mount)
                         ebox-cursor-locked-pane))
              (m (ebox--pane-metrics pane mount)))
    (let* ((row (max (plist-get m :py0)
                     (min (1- (plist-get m :py1)) (ebox--line-of mount (point)))))
           (info (ebox--pane-row-info m mount row))
           (clamped (max (plist-get info :text-beg)
                         (min (plist-get info :text-end) (point)))))
      (unless (= clamped (point))
        (goto-char clamped)
        (ebox--sync-windows-point clamped)))))

(defun ebox--sync-mark-anchor-post-command ()
  "Keep `ebox--cursor-mark-anchor' and locked pane aligned after commands."
  (when (and ebox-cursor-locked-pane ebox--buffer-mount)
    (cond
     ((eq this-command 'mouse-set-region)
      (ebox--clamp-point-to-locked-pane))
     ((memq this-command '(isearch-printing-char isearch-repeat-forward
                           isearch-repeat-backward isearch-exit))
      (setq ebox-cursor-locked-pane (ebox-cursor-pane-at (point))))))
  (cond
   ((not mark-active)
    (setq ebox--cursor-mark-anchor nil))
   ((and (mark t)
         (or (null ebox--cursor-mark-anchor)
             (memq this-command '(exchange-point-and-mark set-mark-command
                                  mouse-set-region))))
    (setq ebox--cursor-mark-anchor (ebox--point-logical-anchor (mark t))))))

(defun ebox--scroll-command-p (cmd)
  "Return non-nil when CMD is a scroll command preserving `scroll-goal-x'."
  (or (memq cmd '(ebox-scroll-down ebox-scroll-up
                  ebox-scroll-page-down ebox-scroll-page-up
                  ebox-wheel-scroll-down ebox-wheel-scroll-up
                  ebox-cursor-scroll-page-down ebox-cursor-scroll-page-up))
      (and (symbolp cmd) (string-search "scroll" (symbol-name cmd)))))

(defun ebox--restore-mark-after-scroll (mount scroller new-metrics)
  "Project `ebox--cursor-mark-anchor' onto MOUNT's buffer after SCROLLER moved."
  (when (and mark-active (mark-marker) (consp ebox--cursor-mark-anchor))
    (let ((mpane (nth 0 ebox--cursor-mark-anchor))
          (mci (nth 1 ebox--cursor-mark-anchor))
          (mdx (nth 2 ebox--cursor-mark-anchor)))
      (when (and (ebox-node-p mpane)
                 (or (eq mpane scroller) (ebox-node-ancestor-p scroller mpane)))
        (when-let* ((mm (if (eq mpane scroller)
                            new-metrics
                          (ebox--pane-metrics mpane mount))))
          (let* ((py0 (plist-get mm :py0))
                 (py1 (plist-get mm :py1))
                 (row (+ (plist-get mm :raw-py0) (- mci (plist-get mm :scroll))))
                 (mpos (cond
                        ((< row py0)
                         (plist-get (ebox--pane-row-info mm mount py0) :text-beg))
                        ((>= row py1)
                         (plist-get (ebox--pane-row-info mm mount (1- py1)) :text-end))
                        (t (ebox--place-on-row-at-dx mm mount row mdx)))))
            (set-marker (mark-marker) mpos (current-buffer))))))))

(defun ebox--restore-after-own-scroll (mount scroller pane ci cur-dx goal-dx)
  "Restore point and mark after enclosing SCROLLER of PANE scrolled in MOUNT."
  (when-let* ((post-sc (ebox--pane-metrics scroller mount))
              (post-pm (if (eq pane scroller)
                           post-sc
                         (ebox--pane-metrics pane mount))))
    (let* ((py0 (plist-get post-pm :py0))
           (py1 (plist-get post-pm :py1))
           (raw-row (+ (plist-get post-sc :raw-py0)
                       (- ci (plist-get post-sc :scroll))))
           (visible (and (>= raw-row py0) (< raw-row py1)))
           (row (max py0 (min (1- py1) raw-row)))
           (dx (if visible (or cur-dx 0) (or goal-dx cur-dx 0)))
           (npos (ebox--place-on-row-at-dx post-pm mount row dx)))
      (goto-char npos)
      (ebox--sync-windows-point npos)
      (ebox--restore-mark-after-scroll mount scroller post-sc))))

(defun ebox--around-scroll (scroller old-offset _new-offset apply-fn)
  "Preserve column-anchored point and mark across SCROLLER scroll mutations."
  (let ((mount (ebox--mount-of scroller)))
    (if (or (null mount)
            ebox--cursor-inhibit-scroll-sync
            (<= (ebox-mount-lines mount) 0))
        (funcall apply-fn)
      (with-current-buffer (ebox-mount-buffer mount)
        (let* ((pt (point))
               (pane (ebox--active-pane mount))
               (inside (and pane (or (eq pane scroller)
                                     (ebox-node-ancestor-p scroller pane))))
               (pre-line (ebox--line-of mount pt))
               (pre-px (ebox--pos-pixel-x pt))
               (pre-m (and inside (ebox--pane-metrics scroller mount)))
               (pane-m (and pane (ebox--pane-metrics pane mount)))
               (ci (and pre-m (+ old-offset (- pre-line (plist-get pre-m :raw-py0)))))
               (cur-dx (and pane-m (max 0 (- pre-px (plist-get pane-m :px0)))))
               (goal-dx (and pane-m
                             (if (and (ebox--scroll-command-p last-command)
                                      (numberp ebox--cursor-scroll-goal-x))
                                 ebox--cursor-scroll-goal-x
                               cur-dx))))
          (when (and inside (numberp goal-dx))
            (setq ebox--cursor-scroll-goal-x goal-dx))
          (when (and mark-active (mark t) (null ebox--cursor-mark-anchor))
            (setq ebox--cursor-mark-anchor (ebox--point-logical-anchor (mark t))))
          (prog1 (funcall apply-fn)
            (when (> (ebox-mount-lines mount) 0)
              (if inside
                  (ebox--restore-after-own-scroll
                   mount scroller pane ci cur-dx goal-dx)
                (let* ((row (min (1- (ebox-mount-lines mount)) (max 0 pre-line)))
                       (npos (save-excursion
                               (ebox--goto-line mount row)
                               (ebox--pos-at-x (point) pre-px))))
                  (goto-char npos)
                  (ebox--sync-windows-point npos))))))))))

(setq ebox--around-scroll-fn #'ebox--around-scroll)

;;;; Column-confined cursor movement commands

(defun ebox--vertical-cmd-p (cmd)
  "Return non-nil when CMD preserves vertical `ebox--cursor-goal-x'."
  (or (memq cmd '(ebox-cursor-next-line ebox-cursor-previous-line
                  next-line previous-line))
      (and (symbolp cmd) (string-search "direction" (symbol-name cmd)))))

(defun ebox-cursor-first-text-position (&optional pane buffer-or-name from-end)
  "Return first (or last when FROM-END) visible text position in PANE."
  (let ((buf (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (when-let* ((mount (ebox-buffer-mount buf))
                (target (or pane (with-current-buffer buf (ebox--active-pane mount))))
                (m (ebox--pane-metrics target mount)))
      (with-current-buffer buf
        (let* ((py0 (plist-get m :py0))
               (py1 (plist-get m :py1))
               (row (if from-end (1- py1) py0))
               (step (if from-end -1 1))
               (found nil))
          (while (and (not found) (>= row py0) (< row py1))
            (let ((info (ebox--pane-row-info m mount row)))
              (unless (plist-get info :empty-p)
                (setq found (plist-get info (if from-end :text-end :text-beg)))))
            (setq row (+ row step)))
          (or found
              (plist-get (ebox--pane-row-info m mount (if from-end (1- py1) py0))
                         :text-beg)))))))

(defun ebox--scroll-pane-by-one (mount pane m delta edge-prop)
  "Scroll PANE (metrics M) in MOUNT by DELTA (`1' or `-1') and jump to EDGE-PROP."
  (let ((ebox--cursor-inhibit-scroll-sync t))
    (ebox-node-set-scroll pane (+ (plist-get m :scroll) delta)))
  (when-let* ((nm (ebox--pane-metrics pane mount)))
    (let ((row (if (> delta 0) (1- (plist-get nm :py1)) (plist-get nm :py0))))
      (goto-char (plist-get (ebox--pane-row-info nm mount row) edge-prop)))))

(defun ebox--cursor-step-char-once (mount pane dir)
  "Step point by DIR (`1' or `-1') character inside PANE in MOUNT."
  (when-let* ((m (ebox--pane-metrics pane mount)))
    (let* ((py0 (plist-get m :py0))
           (py1 (plist-get m :py1))
           (row (max py0 (min (1- py1) (ebox--line-of mount (point)))))
           (info (ebox--pane-row-info m mount row))
           (tbeg (plist-get info :text-beg))
           (tend (plist-get info :text-end)))
      (if (> dir 0)
          (cond
           ((< (point) tbeg) (goto-char tbeg))
           ((< (point) tend) (goto-char (ebox--skip-row-strut (1+ (point)) tend)))
           ((< (1+ row) py1)
            (goto-char (plist-get (ebox--pane-row-info m mount (1+ row)) :text-beg)))
           ((and (plist-get m :scrollable-p)
                 (< (plist-get m :scroll) (plist-get m :max-scroll)))
            (ebox--scroll-pane-by-one mount pane m 1 :text-beg)))
        (cond
         ((> (point) tend) (goto-char tend))
         ((> (point) tbeg) (goto-char (1- (point))))
         ((> row py0)
          (goto-char (plist-get (ebox--pane-row-info m mount (1- row)) :text-end)))
         ((and (plist-get m :scrollable-p) (> (plist-get m :scroll) 0))
          (ebox--scroll-pane-by-one mount pane m -1 :text-end)))))))

(defun ebox-cursor-forward-char (&optional n)
  "Move point forward N characters within the active column pane."
  (interactive "p")
  (handle-shift-selection)
  (setq ebox--cursor-goal-x nil ebox--cursor-scroll-goal-x nil)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount)))
      (let* ((count (or n 1)) (dir (if (< count 0) -1 1)))
        (dotimes (_ (abs count)) (ebox--cursor-step-char-once mount pane dir))
        (ebox--sync-windows-point (point)))
    (forward-char (or n 1))))

(defun ebox-cursor-backward-char (&optional n)
  "Move point backward N characters within the active column pane."
  (interactive "p")
  (ebox-cursor-forward-char (- (or n 1))))

(defun ebox--cursor-step-line-once (mount pane step goal-dx)
  "Step point vertically by STEP (`1' or `-1') inside PANE at GOAL-DX."
  (when-let* ((m (ebox--pane-metrics pane mount)))
    (let* ((py0 (plist-get m :py0))
           (py1 (plist-get m :py1))
           (row (max py0 (min (1- py1) (ebox--line-of mount (point))))))
      (cond
       ((and (> step 0) (< (1+ row) py1))
        (goto-char (ebox--place-on-row-at-dx m mount (1+ row) goal-dx)))
       ((and (> step 0) (plist-get m :scrollable-p)
             (< (plist-get m :scroll) (plist-get m :max-scroll)))
        (let ((ebox--cursor-inhibit-scroll-sync t))
          (ebox-node-set-scroll pane (1+ (plist-get m :scroll))))
        (when-let* ((nm (ebox--pane-metrics pane mount)))
          (goto-char (ebox--place-on-row-at-dx
                      nm mount (1- (plist-get nm :py1)) goal-dx))))
       ((and (< step 0) (> row py0))
        (goto-char (ebox--place-on-row-at-dx m mount (1- row) goal-dx)))
       ((and (< step 0) (plist-get m :scrollable-p) (> (plist-get m :scroll) 0))
        (let ((ebox--cursor-inhibit-scroll-sync t))
          (ebox-node-set-scroll pane (1- (plist-get m :scroll))))
        (when-let* ((nm (ebox--pane-metrics pane mount)))
          (goto-char (ebox--place-on-row-at-dx
                      nm mount (plist-get nm :py0) goal-dx))))))))

(defun ebox-cursor-next-line (&optional n)
  "Move point down N lines within the active column pane, scrolling at edges."
  (interactive "p")
  (handle-shift-selection)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount)))
      (let* ((count (or n 1))
             (step (if (< count 0) -1 1))
             (dx (if (and (ebox--vertical-cmd-p last-command)
                          (numberp ebox--cursor-goal-x))
                     ebox--cursor-goal-x
                   (max 0 (- (ebox--pos-pixel-x (point)) (plist-get m :px0))))))
        (setq ebox--cursor-goal-x dx ebox--cursor-scroll-goal-x dx)
        (dotimes (_ (abs count))
          (ebox--cursor-step-line-once mount pane step dx))
        (ebox--sync-windows-point (point)))
    (forward-line (or n 1))))

(defun ebox-cursor-previous-line (&optional n)
  "Move point up N lines within the active column pane, scrolling at edges."
  (interactive "p")
  (ebox-cursor-next-line (- (or n 1))))

(defun ebox-cursor-beginning-of-line ()
  "Move point to the first content character of the active pane's current row."
  (interactive)
  (handle-shift-selection)
  (setq ebox--cursor-goal-x nil ebox--cursor-scroll-goal-x nil)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount)))
      (let* ((row (max (plist-get m :py0)
                       (min (1- (plist-get m :py1)) (ebox--line-of mount (point)))))
             (info (ebox--pane-row-info m mount row))
             (tbeg (plist-get info :text-beg))
             (tend (plist-get info :text-end))
             (nonws (save-excursion
                      (goto-char tbeg)
                      (skip-chars-forward " \t" tend)
                      (if (< (point) tend) (point) tbeg)))
             (target (if (= (point) nonws) tbeg nonws)))
        (goto-char target)
        (ebox--sync-windows-point target))
    (beginning-of-line)))

(defun ebox-cursor-end-of-line ()
  "Move point to the end of content on the active pane's current row."
  (interactive)
  (handle-shift-selection)
  (setq ebox--cursor-goal-x nil ebox--cursor-scroll-goal-x nil)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount))
            (m (ebox--pane-metrics pane mount)))
      (let* ((row (max (plist-get m :py0)
                       (min (1- (plist-get m :py1)) (ebox--line-of mount (point)))))
             (tend (plist-get (ebox--pane-row-info m mount row) :text-end)))
        (goto-char tend)
        (ebox--sync-windows-point tend))
    (end-of-line)))

(defun ebox--advance-word-row (mount pane m row dir)
  "Advance to the next or previous row of PANE (metrics M) in DIR; nil if stuck."
  (let ((py0 (plist-get m :py0)) (py1 (plist-get m :py1)))
    (cond
     ((and (> dir 0) (< (1+ row) py1))
      (goto-char (plist-get (ebox--pane-row-info m mount (1+ row)) :text-beg))
      t)
     ((and (> dir 0) (plist-get m :scrollable-p)
           (< (plist-get m :scroll) (plist-get m :max-scroll)))
      (ebox--scroll-pane-by-one mount pane m 1 :text-beg)
      t)
     ((and (< dir 0) (> row py0))
      (goto-char (plist-get (ebox--pane-row-info m mount (1- row)) :text-end))
      t)
     ((and (< dir 0) (plist-get m :scrollable-p) (> (plist-get m :scroll) 0))
      (ebox--scroll-pane-by-one mount pane m -1 :text-end)
      t))))

(defun ebox--cursor-step-word-once (mount pane dir)
  "Move one word in DIR (`1' or `-1') strictly inside PANE."
  (let ((done nil))
    (while (not done)
      (let ((m (ebox--pane-metrics pane mount)))
        (if (null m)
            (setq done t)
          (let* ((row (max (plist-get m :py0)
                           (min (1- (plist-get m :py1))
                                (ebox--line-of mount (point)))))
                 (info (ebox--pane-row-info m mount row))
                 (tbeg (plist-get info :text-beg))
                 (tend (plist-get info :text-end)))
            (goto-char (max tbeg (min tend (point))))
            (if (save-restriction
                  (narrow-to-region tbeg tend)
                  (forward-word-strictly (if (> dir 0) 1 -1)))
                (setq done t)
              (unless (ebox--advance-word-row mount pane m row dir)
                (setq done t)))))))))

(defun ebox-cursor-forward-word (&optional n)
  "Move point forward N words within the active column pane."
  (interactive "p")
  (handle-shift-selection)
  (setq ebox--cursor-goal-x nil ebox--cursor-scroll-goal-x nil)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount)))
      (let* ((count (or n 1)) (dir (if (< count 0) -1 1)))
        (dotimes (_ (abs count)) (ebox--cursor-step-word-once mount pane dir))
        (ebox--sync-windows-point (point)))
    (forward-word (or n 1))))

(defun ebox-cursor-backward-word (&optional n)
  "Move point backward N words within the active column pane."
  (interactive "p")
  (ebox-cursor-forward-word (- (or n 1))))

(defun ebox--pane-row-empty-p (mount pane)
  "Return non-nil when point's current row in PANE has no authored text."
  (when-let* ((m (ebox--pane-metrics pane mount)))
    (let ((row (max (plist-get m :py0)
                    (min (1- (plist-get m :py1)) (ebox--line-of mount (point))))))
      (plist-get (ebox--pane-row-info m mount row) :empty-p))))

(defun ebox--step-while-empty-state (mount pane dir want-empty)
  "Step lines in DIR inside PANE while empty-row state equals WANT-EMPTY."
  (let ((moved t))
    (while (and moved (eq (and (ebox--pane-row-empty-p mount pane) t) want-empty))
      (let ((prev (cons (point) (and (ebox--scrollable-p pane)
                                     (ebox-node-scroll-offset pane)))))
        (ebox--cursor-step-line-once mount pane dir 0)
        (setq moved (not (equal prev
                                (cons (point) (and (ebox--scrollable-p pane)
                                                   (ebox-node-scroll-offset pane))))))))))

(defun ebox-cursor-forward-paragraph (&optional n)
  "Move forward N paragraphs within the active column pane."
  (interactive "p")
  (handle-shift-selection)
  (setq ebox--cursor-goal-x nil ebox--cursor-scroll-goal-x nil)
  (if-let* ((mount ebox--buffer-mount)
            (pane (ebox--active-pane mount)))
      (let* ((count (or n 1)) (dir (if (< count 0) -1 1)))
        (dotimes (_ (abs count))
          (ebox--step-while-empty-state mount pane dir t)
          (ebox--step-while-empty-state mount pane dir nil))
        (ebox--sync-windows-point (point)))
    (forward-paragraph (or n 1))))

(defun ebox-cursor-backward-paragraph (&optional n)
  "Move backward N paragraphs within the active column pane."
  (interactive "p")
  (ebox-cursor-forward-paragraph (- (or n 1))))

(provide 'ebox-cursor)

;;; ebox-cursor.el ends here
