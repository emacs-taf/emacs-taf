;;; etaf-keys-cues.el --- Progressive 1-9 reuse, Layer 3 actions and dynamic key cues -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal submodule of `etaf-keys' owning viewport-relative `1..9' target
;; collection, Layer 3 inline `:item-actions' sessions, and the reactive
;; dynamic visual key-cue snapshot/flash lifecycle (`etaf-key-cues-snapshot',
;; `etaf-key-cues-ref', `etaf-key-cues-flash', `etaf-item-actions-*').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-regions)
(require 'etaf-keys)

(defvar etaf-key-cue-mode)
(defvar etaf-key-cue-flash-duration)
(defvar etaf-key-cue-flash-hold)
(defvar etaf-key-cue-hold-initial)
(defvar etaf-key-cue-hold-repeat)
(defvar etaf-key-region-direct)
(defvar etaf-key-number-reuse)
(defvar etaf--render-phase-p)
(defvar etaf--draining)
(defvar etaf--keys-in-scroll-hook)
(defvar etaf--keys-updating-overlay nil
  "Non-nil while `etaf--keys-sync-cue-overlay' updates the floating overlay.")
(defconst etaf--keys-svg-cache-limit 256
  "Maximum cached SVG keycap strings retained per Emacs session.")
(defvar etaf--keys-svg-cache (make-hash-table :test #'equal)
  "Cached propertized SVG keycap strings keyed by drawing parameters.")
(declare-function etaf--keys-control-label "etaf-keys-palette" (runtime ref node))
(declare-function image-size "image" (spec &optional pixels frame))

;;;; Layer 3 item actions & viewport-relative 1-9 reuse

(defun etaf--keys-normalize-item-actions (runtime ref)
  "Return normalized Layer 3 actions for REF in RUNTIME, up to 9 entries.
Each entry is `(:digit N :label LABEL :command FN :key KEY-STR :danger BOOL)'."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (when-let* ((props (etaf--keys-props runtime ref))
                (raw (and (not (plist-get props :disabled))
                          (plist-get props :item-actions))))
      (let ((specs (if (functionp raw) (funcall raw) raw))
            (idx 0)
            out)
        (dolist (spec specs)
          (when (and (< idx 9) (proper-list-p spec) (>= (length spec) 2))
            (let* ((label (car spec))
                   (cmd (nth 1 spec))
                   (rest (nthcdr 2 spec))
                   (key (plist-get rest :key))
                   (danger (and (plist-get rest :danger) t)))
              (when (and (stringp label) (functionp cmd))
                (cl-incf idx)
                (push (list :digit idx
                            :label label
                            :command cmd
                            :key (and (stringp key) (not (string-empty-p key)) key)
                            :danger danger)
                      out)))))
        (nreverse out)))))

(defun etaf--keys-active-layer3-target (runtime)
  "Return RUNTIME's active Layer 3 target ref if still live and in scope."
  (let ((target (and runtime (etaf-runtime-item-action-target runtime))))
    (when target
      (let* ((scope (etaf--keys-scope-root runtime))
             (node (etaf-runtime-host-node runtime target))
             (actions (and node (etaf--keys-normalize-item-actions runtime target)))
             (in-scope (and node (or (null scope)
                                     (eq node scope)
                                     (ebox-node-ancestor-p scope node)))))
        (if (and actions in-scope)
            target
          (setf (etaf-runtime-item-action-target runtime) nil
                (etaf-runtime-item-action-return runtime) nil)
          nil)))))

(defun etaf--keys-node-visible-in-viewport-p (runtime ref node)
  "Return NODE's geometry plist when REF/NODE is visible in its viewport(s)."
  (let ((props (etaf--keys-props runtime ref)))
    (unless (plist-get props :disabled)
      (when-let* ((spans (ebox-node-row-spans node))
                  (geo (ebox-node-geometry node)))
        (let* ((first-beg (cadr (car spans)))
               (nh (plist-get geo :height))
               (nw (plist-get geo :width))
               (ok (and (> nh 0) (> nw 0) (integerp first-beg))))
          (when ok
            (let* ((buf (etaf-runtime-buffer runtime))
                   (win (and (buffer-live-p buf) (get-buffer-window buf t))))
              (when (and (window-live-p win)
                         (< (window-start win) (window-end win)))
                (unless (and (>= first-beg (window-start win))
                             (< first-beg (window-end win)))
                  (setq ok nil)))))
          (when ok geo))))))

(defun etaf--keys-collect-number-targets (runtime chain boundary-p)
  "Collect up to 9 viewport-visible numbered targets for RUNTIME's active scope.
Each element is `(:digit N :ref REF :label STR :mode MODE :geo GEO)'."
  (when (and etaf-key-number-reuse
             (> (hash-table-count (etaf-runtime-number-hosts runtime)) 0)
             (eq (etaf-runtime-key-state runtime) 'navigation)
             (null (etaf--keys-active-layer3-target runtime)))
    (let* ((regions (etaf--regions-in-scope runtime))
           (current-reg (etaf--regions-current runtime regions))
           (reg-mode (and current-reg (plist-get current-reg :number-mode)))
           (scope-ref (cond
                       ((and current-reg reg-mode)
                        (plist-get current-reg :ref))
                       (boundary-p
                        (car (last chain)))))
           (mode (cond
                  ((and current-reg reg-mode) reg-mode)
                  (boundary-p 'activate)))
           (items nil)
           (doc-idx 0))
      (when (and scope-ref mode)
        (dolist (entry (etaf-runtime-host-props-entries runtime))
          (cl-incf doc-idx)
          (let* ((href (car entry))
                 (hprops (cdr entry))
                 (nspec (plist-get hprops :number-item)))
            (when (and nspec
                       (not (plist-get hprops :disabled))
                       (etaf--regions-contains-p runtime scope-ref href)
                       (or (not boundary-p)
                           (equal (etaf--regions-ancestor-boundary runtime href)
                                  (car (last chain))))
                       (or (null current-reg)
                           (eq (etaf--regions-containing runtime regions href)
                               current-reg)))
              (when-let* ((node (etaf-runtime-host-node runtime href))
                          (geo (etaf--keys-node-visible-in-viewport-p runtime href node)))
                (let ((label (or (and (listp nspec) (plist-get nspec :label))
                                 (plist-get hprops :aria-label)
                                 (etaf--keys-control-label runtime href node)
                                 (format "%s" href))))
                  (push (list :ref href
                              :label label
                              :mode mode
                              :geo geo
                              :doc doc-idx)
                        items))))))
        (setq items
              (sort items
                    (lambda (a b)
                      (let* ((ga (plist-get a :geo))
                             (gb (plist-get b :geo))
                             (ya (plist-get ga :y))
                             (yb (plist-get gb :y))
                             (xa (plist-get ga :x))
                             (xb (plist-get gb :x)))
                        (cond
                         ((/= ya yb) (< ya yb))
                         ((/= xa xb) (< xa xb))
                         (t (< (plist-get a :doc) (plist-get b :doc))))))))
        (let ((n 0)
              (numbered nil))
          (dolist (it items)
            (when (< n 9)
              (cl-incf n)
              (push (list :digit n
                          :ref (plist-get it :ref)
                          :label (plist-get it :label)
                          :mode (plist-get it :mode)
                          :geo (plist-get it :geo))
                    numbered)))
          (nreverse numbered))))))

(defun etaf--keys-run-region-direct (runtime region-id)
  "Jump directly to REGION-ID in RUNTIME's active scope.
In `hold' cue mode, holding the region key keeps floating Layer 2 cues visible
across OS key-repeat and clears them automatically on release while preserving
region focus and all active `1..9' shortcuts."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (if (and (eq etaf-key-cue-mode 'hold)
             (eq (etaf-runtime-cue-peek-region runtime) region-id)
             (etaf--keys-cues-flashing-p runtime))
        (progn
          (cl-incf (etaf-runtime-cue-peek-seq runtime))
          (etaf--keys-trigger-cue-peek runtime region-id t))
      (let* ((regions (etaf--regions-in-scope runtime))
             (current (etaf--regions-current runtime regions))
             (target (cl-find region-id regions
                              :key (lambda (r) (plist-get r :id)))))
        (cond
         ((and current (eq (plist-get current :id) region-id))
          (etaf-item-actions-close runtime nil)
          (if (eq etaf-key-cue-mode 'hold)
              (etaf--keys-trigger-cue-peek runtime region-id nil)
            (etaf--keys-trigger-cue-flash runtime 'region-pulse)))
         (target
          (unless (etaf--regions-focus runtime target)
            (signal 'etaf-event-error
                    (list (format "ETAF region %S has no focusable entry" region-id))))
          (when (and (eq etaf-key-cue-mode 'hold)
                     (etaf-runtime-mounted-p runtime)
                     (eq (etaf-runtime-key-state runtime) 'navigation))
            (etaf--keys-sync runtime)
            (etaf--keys-trigger-cue-peek runtime region-id nil)))
         (t
          (etaf-region-focus region-id runtime)
          (when (and (eq etaf-key-cue-mode 'hold)
                     (etaf-runtime-mounted-p runtime)
                     (eq (etaf-runtime-key-state runtime) 'navigation))
            (etaf--keys-sync runtime)
            (etaf--keys-trigger-cue-peek runtime region-id nil))))))))

(defun etaf--keys-run-number-item (runtime ref mode)
  "Execute viewport-relative number selection on REF in RUNTIME using MODE."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (let* ((props (etaf--keys-props runtime ref))
           (nspec (plist-get props :number-item))
           (custom-action (and (listp nspec) (plist-get nspec :action))))
      (unless (plist-get props :disabled)
        (when (etaf-host-ref-position runtime ref)
          (condition-case nil
              (etaf-focus runtime ref)
            (error nil)))
        (pcase mode
          ('focus nil)
          ('select-actions
           (if (etaf--keys-normalize-item-actions runtime ref)
               (etaf-item-actions-open ref runtime)
             (cond
              ((functionp custom-action) (etaf--keys-run runtime ref custom-action))
              ((functionp (plist-get props :on-press))
               (etaf-dispatch-event runtime ref 'press))
              (t (etaf-activate runtime)))))
          (_
           (cond
            ((functionp custom-action) (etaf--keys-run runtime ref custom-action))
            ((functionp (plist-get props :on-press))
             (etaf-dispatch-event runtime ref 'press))
            (t (etaf-activate runtime)))))))))

(defun etaf--keys-run-layer3-action (runtime ref digit)
  "Run Layer 3 action DIGIT declared on REF in RUNTIME and close Layer 3."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (when-let* ((actions (etaf--keys-normalize-item-actions runtime ref))
                (action (cl-find digit actions
                                 :key (lambda (a) (plist-get a :digit))
                                 :test #'eql))
                (cmd (plist-get action :command)))
      (etaf-item-actions-close runtime nil)
      (etaf--keys-run runtime ref cmd))))

;;;; Dynamic cue snapshot & flash lifecycle

(defun etaf--keys-cancel-flash-timer (runtime)
  "Cancel any pending cue-flash timer owned by RUNTIME."
  (when-let* ((timer (and runtime (etaf-runtime-cue-flash-timer runtime))))
    (when (timerp timer)
      (cancel-timer timer))
    (setf (etaf-runtime-cue-flash-timer runtime) nil)))

(defun etaf--keys-cues-flashing-p (runtime)
  "Return non-nil while RUNTIME's transition cue flash is active."
  (let ((until (and runtime (etaf-runtime-cue-flash-until runtime))))
    (and (numberp until) (< (float-time) until))))

(defun etaf--keys-build-cues-snapshot (runtime table)
  "Build read-only dynamic visual key-cue snapshot for RUNTIME from TABLE."
  (let* ((state (etaf-runtime-key-state runtime))
         (nav-p (eq state 'navigation))
         (flashing-p (and nav-p (etaf--keys-cues-flashing-p runtime)))
         (peeking-p (and nav-p flashing-p
                         (etaf-runtime-cue-peek-region runtime) t))
         (selecting-p (and nav-p (etaf-runtime-cue-selecting-region-p runtime) t))
         (boundary-p (and table (plist-get table :boundary-p)))
         (overlay-p (and nav-p (eq etaf-key-cue-mode 'hold)))
         (regions-visible-p
          (and nav-p
               (pcase etaf-key-cue-mode
                 ('off nil)
                 ('flash (or flashing-p selecting-p))
                 (_ t))))
         (visible-p
          (and nav-p
               (pcase etaf-key-cue-mode
                 ('off nil)
                 ('hold (or peeking-p flashing-p selecting-p boundary-p))
                 ('flash (or flashing-p selecting-p boundary-p))
                 (_ t))))
         (regions (and nav-p (etaf--regions-in-scope runtime)))
         (current (and regions (etaf--regions-current runtime regions)))
         (active-reg-id (and current (plist-get current :id)))
         (layer3-ref (and nav-p (etaf--keys-active-layer3-target runtime)))
         (layer3-actions (and layer3-ref
                              (mapcar (lambda (a)
                                        (list :digit (plist-get a :digit)
                                              :label (plist-get a :label)
                                              :key (plist-get a :key)
                                              :danger (plist-get a :danger)))
                                      (etaf--keys-normalize-item-actions runtime layer3-ref))))
         (region-cues
          (mapcar (lambda (reg)
                    (let ((ch (etaf--regions-key-char (plist-get reg :key))))
                      (list :id (plist-get reg :id)
                            :ref (plist-get reg :ref)
                            :key (and ch (char-to-string ch))
                            :label (etaf--regions-label reg)
                            :active-p (eq (plist-get reg :id) active-reg-id)
                            :direct-p (and etaf-key-region-direct
                                           (plist-get reg :direct) t))))
                  regions))
         (number-cues
          (mapcar (lambda (item)
                    (list :digit (plist-get item :digit)
                          :ref (plist-get item :ref)
                          :label (plist-get item :label)
                          :mode (plist-get item :mode)))
                  (plist-get table :number-entries)))
         (control-cues nil))
    (when (and nav-p table)
      (dolist (entry (plist-get table :app-entries))
        (when (and (not (plist-get entry :shadowed-by))
                   (plist-get entry :target))
          (push (list :key (plist-get entry :key)
                      :ref (plist-get entry :target)
                      :label (plist-get entry :label))
                control-cues)))
      (when (> (hash-table-count (etaf-runtime-cue-hosts runtime)) 0)
        (let ((active-ref (and current (plist-get current :ref))))
          (etaf--walk-hosts
           runtime
           (lambda (seg)
             (let* ((host (etaf--seg-data seg))
                    (href (etaf--host-ref host))
                    (hprops (etaf--host-props host))
                    (cue (plist-get hprops :key-cue)))
               (when (and (stringp cue) (not (string-empty-p cue))
                          (not (plist-get hprops :disabled))
                          (or (null active-ref)
                              (etaf--regions-contains-p runtime active-ref href))
                          (not (cl-find href control-cues
                                        :key (lambda (c) (plist-get c :ref))
                                        :test #'equal)))
                 (push (list :key cue :ref href
                             :label (plist-get hprops :aria-label))
                       control-cues))))))))
    (list :mode etaf-key-cue-mode
          :visible-p visible-p
          :regions-visible-p regions-visible-p
          :peeking-p peeking-p
          :overlay-p overlay-p
          :flashing-p flashing-p
          :selecting-region-p selecting-p
          :key-state state
          :active-region active-reg-id
          :modal-p (and boundary-p t)
          :layer3-target layer3-ref
          :layer3-actions layer3-actions
          :regions region-cues
          :numbers number-cues
          :controls (nreverse control-cues))))

(defun etaf--keys-delete-cue-overlays (runtime)
  "Delete all floating Emacs key-cue overlays owned by RUNTIME."
  (when runtime
    (when-let* ((entry (etaf-runtime-cue-overlay-spec runtime)))
      (dolist (ov (cdr entry))
        (when (overlayp ov)
          (delete-overlay ov)))
      (setf (etaf-runtime-cue-overlay-spec runtime) nil))))

(defun etaf--keys-xml-escape (string)
  "Escape STRING for safe inclusion in SVG XML attributes and text."
  (replace-regexp-in-string
   "[&<>\"']"
   (lambda (m)
     (pcase m
       ("&" "&amp;")
       ("<" "&lt;")
       (">" "&gt;")
       ("\"" "&quot;")
       ("'" "&#39;")
       (_ m)))
   (or string "") t t))

(defun etaf--keys-valid-color-p (color)
  "Return non-nil when COLOR is a concrete non-unspecified color string."
  (and (stringp color)
       (not (string-empty-p color))
       (not (member color '("unspecified" "unspecified-bg" "unspecified-fg")))))

(defun etaf--keys-svg-color (color frame fallback)
  "Convert Emacs COLOR on FRAME to `#RRGGBB', or return FALLBACK."
  (cond
   ((and (stringp color) (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" color))
    color)
   ((etaf--keys-valid-color-p color)
    (if-let* ((rgb (color-values color frame)))
        (format "#%02X%02X%02X"
                (/ (nth 0 rgb) 256)
                (/ (nth 1 rgb) 256)
                (/ (nth 2 rgb) 256))
      fallback))
   (t fallback)))

(defun etaf--keys-color-luminance (color frame)
  "Return relative luminance (0.0..1.0) of COLOR on FRAME."
  (if-let* ((valid (etaf--keys-valid-color-p color))
            (rgb (color-values color frame)))
      (/ (+ (* 0.2126 (nth 0 rgb))
            (* 0.7152 (nth 1 rgb))
            (* 0.0722 (nth 2 rgb)))
         65535.0)
    (if (eq (frame-parameter frame 'background-mode) 'light) 0.9 0.1)))

(defun etaf--keys-resolve-face-bg (face frame)
  "Extract the concrete `:background' color string from Emacs FACE on FRAME."
  (cond
   ((null face) nil)
   ((symbolp face)
    (let ((bg (and (facep face) (face-background face frame t))))
      (and (etaf--keys-valid-color-p bg) bg)))
   ((and (consp face) (keywordp (car face)))
    (let ((bg (plist-get face :background)))
      (and (etaf--keys-valid-color-p bg) bg)))
   ((consp face)
    (cl-some (lambda (item) (etaf--keys-resolve-face-bg item frame)) face))
   (t nil)))

(defun etaf--keys-runtime-theme (runtime &optional ref)
  "Return the active Theme plist for REF (or first host) in RUNTIME."
  (or (when-let* ((seg (and ref (etaf--runtime-host-seg runtime ref)))
                  (host (etaf--seg-data seg)))
        (etaf--host-theme host))
      (cl-loop for entry in (etaf-runtime-host-props-entries runtime)
               for seg = (etaf--runtime-host-seg runtime (car entry))
               for theme = (and seg (etaf--host-theme (etaf--seg-data seg)))
               when theme return theme)))

(defun etaf--keys-live-font-family (frame)
  "Return XML-escaped active monospace font family from FRAME."
  (let ((fam (and frame (face-attribute 'default :family frame t))))
    (if (and (stringp fam) (not (string-empty-p fam)))
        (etaf--keys-xml-escape fam)
      "monospace")))

(defun etaf--keys-keycap-palette (theme cell-bg kind frame)
  "Return `(:outside :fill :border :lip :fg)' SVG palette for KIND on CELL-BG."
  (let* ((bg-probe (or (and (etaf--keys-valid-color-p cell-bg) cell-bg)
                       (plist-get theme :ui-bg)
                       (face-background 'default frame t)))
         (light-p (> (etaf--keys-color-luminance bg-probe frame) 0.52))
         (outside (etaf--keys-svg-color bg-probe frame
                                        (if light-p "#FFFFFF" "#181A1F"))))
    (if (eq kind 'region)
        (if light-p
            (list :outside outside
                  :fill (etaf--keys-svg-color (plist-get theme :ui-accent-soft-bg)
                                              frame "#EFF6FF")
                  :border (etaf--keys-svg-color (plist-get theme :ui-accent)
                                                frame "#3B82F6")
                  :lip "#BFDBFE"
                  :fg (etaf--keys-svg-color (plist-get theme :ui-accent)
                                            frame "#1D4ED8"))
          (list :outside outside
                :fill (etaf--keys-svg-color (plist-get theme :ui-accent-soft-bg)
                                            frame "#22344D")
                :border (etaf--keys-svg-color (plist-get theme :ui-accent)
                                              frame "#60A5FA")
                :lip "#142033"
                :fg (etaf--keys-svg-color (plist-get theme :ui-accent)
                                          frame "#93C5FD")))
      (if light-p
          (list :outside outside
                :fill "#FFFFFF"
                :border "#94A3B8"
                :lip "#CBD5E1"
                :fg "#0F172A")
        (list :outside outside
              :fill "#2A313D"
              :border "#64748B"
              :lip "#111419"
              :fg "#F8FAFC")))))

(defun etaf--keys-cap-width (text gui-p cw lh)
  "Return ideal layout width (pixels in GUI, columns in TTY) for keycap TEXT."
  (let ((cols (max 1 (string-width text))))
    (if gui-p
        (if (<= cols 1)
            (max (+ (* 2 cw) 2) (min (+ lh 2) (round (* lh 1.05))))
          (+ (* cols cw) 8))
      cols)))

(defun etaf--keys-render-keycap-svg (text cap-w lh ascent palette font-family)
  "Return a cached tactile rounded SVG keycap string of size CAP-W x LH."
  (let ((key (list text cap-w lh ascent palette font-family)))
    (or (gethash key etaf--keys-svg-cache)
        (progn
          (when (>= (hash-table-count etaf--keys-svg-cache)
                    etaf--keys-svg-cache-limit)
            (clrhash etaf--keys-svg-cache))
          (let* ((outside (plist-get palette :outside))
                 (fill (plist-get palette :fill))
                 (border (plist-get palette :border))
                 (lip (plist-get palette :lip))
                 (fg (plist-get palette :fg))
                 (xpad (if (>= cap-w 18) 1.0 0.5))
                 (kw (max 10.0 (- cap-w (* 2.0 xpad))))
                 (max-kh (max 12.0 (- lh 2.2)))
                 (kh (min max-kh (max 13.0 (+ kw 2.0))))
                 (vpad (max 0.5 (/ (- lh kh 1.2) 2.0)))
                 (rx (min 4.5 (max 2.5 (* 0.24 (min kw kh)))))
                 (fsize (max 10
                             (min (round (* kh 0.74))
                                  (round (* (/ kw (max 1.1 (* 0.70 (length text))))
                                            0.86)))))
                 (cx (/ (float cap-w) 2.0))
                 (cy (+ vpad (/ kh 2.0)))
                 (svg (format
                       (concat
                        "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'>"
                        "<rect width='%d' height='%d' fill='%s'/>"
                        "<rect x='%.1f' y='%.1f' width='%.1f' height='%.1f' rx='%.1f' fill='%s'/>"
                        "<rect x='%.1f' y='%.1f' width='%.1f' height='%.1f' rx='%.1f' "
                        "fill='%s' stroke='%s' stroke-width='1'/>"
                        "<text x='%.1f' y='%.1f' text-anchor='middle' dy='0.35em' "
                        "font-family='%s, monospace' font-size='%d' font-weight='700' "
                        "fill='%s'>%s</text></svg>")
                       cap-w lh cap-w lh outside
                       xpad (+ vpad 1.2) kw kh rx lip
                       xpad vpad kw kh rx fill border
                       cx cy font-family fsize fg (etaf--keys-xml-escape text)))
                 (image (create-image svg 'svg t :ascent ascent :scale 1 :margin 0))
                 (rendered (propertize text 'display
                                       (list (list 'slice 0 0 cap-w lh) image))))
            (puthash key rendered etaf--keys-svg-cache))))))

(defun etaf--keys-make-space (width gui-p face)
  "Return an exact-WIDTH blank spacer string preserving FACE."
  (if (<= width 0)
      ""
    (if gui-p
        (propertize " " 'display (list 'space :width (list width)) 'face face)
      (propertize (make-string width ?\s) 'face face))))

(defun etaf--keys-spacer-width-at (pos cw)
  "Return layout width if POS is a pure blank spacer, else nil.
Handles Ebox `(space :width (W))', integer `(space :width N)', and runs of
two or more plain ASCII spaces (avoiding single word spaces inside labels)."
  (let ((disp (get-text-property pos 'display)))
    (cond
     ((and (consp disp) (eq (car disp) 'space))
      (let ((w (plist-get (cdr disp) :width)))
        (cond
         ((and (consp w) (numberp (car w)) (> (car w) 0))
          (round (car w)))
         ((and (numberp w) (> w 0))
          (round (* w cw)))
         (t nil))))
     ((and (null disp) (eq (char-after pos) ?\s))
      (let ((prev-sp (and (> pos (point-min))
                          (null (get-text-property (1- pos) 'display))
                          (eq (char-after (1- pos)) ?\s)))
            (next-sp (and (< (1+ pos) (point-max))
                          (null (get-text-property (1+ pos) 'display))
                          (eq (char-after (1+ pos)) ?\s))))
        (when (or prev-sp next-sp)
          cw)))
     (t nil))))

(defun etaf--keys-border-rule-char-p (ch)
  "Return non-nil when CH is a vertical box-drawing rule character."
  (memq ch '(?│ ?▎ ?▏ ?┃ ?║)))

(defun etaf--keys-range-width (start stop gui-p cw win)
  "Return layout width of buffer range [START, STOP) on a single line."
  (if (>= start stop)
      0
    (if (and gui-p (window-live-p win))
        (max 0 (car (window-text-pixel-size win start stop t)))
      (let ((pos start)
            (total 0))
        (while (< pos stop)
          (let ((disp (get-text-property pos 'display)))
            (cond
             ((and (consp disp) (eq (car disp) 'space))
              (let ((w (etaf--keys-spacer-width-at pos cw)))
                (setq total (+ total (or w cw))
                      pos (1+ pos))))
             ((and (consp disp) (consp (car disp)) (eq (caar disp) 'slice))
              (let* ((next (min stop (or (next-single-property-change pos 'display nil stop)
                                         stop)))
                     (sw (nth 3 (car disp))))
                (setq total (+ total (if (numberp sw) (round sw) cw))
                      pos next)))
             ((and (consp disp) (eq (car disp) 'image))
              (let* ((next (min stop (or (next-single-property-change pos 'display nil stop)
                                         stop)))
                     (iw (if gui-p
                             (condition-case nil (car (image-size disp t))
                               (error cw))
                           cw)))
                (setq total (+ total (max cw (round iw)))
                      pos next)))
             (disp
              (let ((next (min stop (or (next-single-property-change pos 'display nil stop)
                                        stop))))
                (setq total (+ total (if (stringp disp)
                                         (if gui-p (string-pixel-width disp)
                                           (string-width disp))
                                       cw))
                      pos next)))
             (t
              (let ((next (min stop (or (next-single-property-change pos 'display nil stop)
                                        stop))))
                (setq total (+ total
                               (if gui-p
                                   (string-pixel-width (buffer-substring pos next))
                                 (string-width (buffer-substring-no-properties pos next))))
                      pos next))))))
        total))))

(defun etaf--keys-scan-row-blanks (beg end base-x gui-p cw win frame)
  "Scan [BEG, END) for merged same-background blank spacer segments.
Returns a list of plists:
`(:start P0 :stop P1 :x X0 :width W :bg BG :face FACE
  :before-content-p BOOL :after-content-p BOOL)'."
  (let ((pos beg)
        (limit (min end (point-max)))
        (x base-x)
        (seen-content nil)
        (raw nil))
    (while (< pos limit)
      (let ((sw (etaf--keys-spacer-width-at pos cw)))
        (if sw
            (let* ((face (get-text-property pos 'face))
                   (bg (etaf--keys-resolve-face-bg face frame))
                   (p0 pos)
                   (x0 x)
                   (w sw))
              (setq pos (1+ pos)
                    x (+ x sw))
              (while (and (< pos limit)
                          (let ((nw (etaf--keys-spacer-width-at pos cw)))
                            (when nw
                              (let* ((nf (get-text-property pos 'face))
                                     (nbg (etaf--keys-resolve-face-bg nf frame)))
                                (when (equal nbg bg)
                                  (setq w (+ w nw)
                                        pos (1+ pos)
                                        x (+ x nw))
                                  t))))))
              (push (list :start p0 :stop pos :x x0 :width w
                          :bg bg :face face
                          :before-content-p seen-content
                          :after-content-p nil)
                    raw))
          (let ((r0 pos)
                (has-real nil))
            (while (and (< pos limit)
                        (null (etaf--keys-spacer-width-at pos cw)))
              (let ((ch (char-after pos))
                    (disp (get-text-property pos 'display)))
                (unless (or (and (null disp) (eq ch ?\s))
                            (and (null disp) (etaf--keys-border-rule-char-p ch)))
                  (setq has-real t)))
              (setq pos (1+ pos)))
            (setq x (+ x (etaf--keys-range-width r0 pos gui-p cw win)))
            (when has-real
              (dolist (seg raw)
                (plist-put seg :after-content-p t))
              (setq seen-content t))))))
    (nreverse raw)))

(defun etaf--keys-overlay-span (beg end min-cols)
  "Find a display-property-free subspan (START END COLS) in [BEG, END).
Covers at least MIN-COLS display columns without splitting multi-column CJK
characters or replacing image/space `display' properties, so the row width
stays strictly invariant.  Falls back to the first display-free run if no run
reaches MIN-COLS."
  (let ((pos beg)
        (limit (min end (point-max)))
        (best nil)
        (fallback nil))
    (while (and (< pos limit) (null best))
      (while (and (< pos limit)
                  (or (get-text-property pos 'display)
                      (eq (char-after pos) ?\n)))
        (setq pos (1+ pos)))
      (let ((start pos)
            (cols 0))
        (while (and (< pos limit)
                    (< cols min-cols)
                    (not (get-text-property pos 'display))
                    (not (eq (char-after pos) ?\n)))
          (let ((cw (max 1 (char-width (char-after pos)))))
            (setq cols (+ cols cw)
                  pos (1+ pos))))
        (when (> pos start)
          (let ((cand (list start pos cols)))
            (if (>= cols min-cols)
                (setq best cand)
              (unless fallback
                (setq fallback cand)))))))
    (or best fallback)))

(defun etaf--keys-node-overlay-span (spans min-cols)
  "Find the first suitable overlay subspan across Ebox row SPANS.
Prefers the earliest row with at least MIN-COLS display-free columns (skipping
top padding or avatar-only rows) and falls back to the first display-free run."
  (let ((best nil)
        (fallback nil))
    (dolist (span spans)
      (unless best
        (let ((sbeg (cadr span))
              (send (cddr span)))
          (when (and (integerp sbeg) (integerp send) (< sbeg send))
            (when-let* ((cand (etaf--keys-overlay-span sbeg send min-cols)))
              (if (>= (nth 2 cand) min-cols)
                  (setq best cand)
                (unless fallback
                  (setq fallback cand))))))))
    (or best fallback)))

(defun etaf--keys-primary-content-row (spans)
  "Return the earliest row span (ROW BEG . END) holding non-space text.
Skips top padding and image-only rows; falls back to the first live span."
  (or (cl-find-if
       (lambda (span)
         (let ((pos (cadr span))
               (end (min (cddr span) (point-max)))
               (found nil))
           (while (and (< pos end) (not found))
             (when (and (null (get-text-property pos 'display))
                        (not (memq (char-after pos) '(?\s ?\n)))
                        (not (etaf--keys-border-rule-char-p (char-after pos))))
               (setq found t))
             (setq pos (1+ pos)))
           found))
       spans)
      (car spans)))

(defun etaf--keys-pad-overlay-badge (text cols)
  "Pad TEXT to exact column width COLS for an invariant-width overlay badge."
  (let ((w (string-width text)))
    (cond
     ((>= w cols) (truncate-string-to-width text cols))
     ((= (- cols w) 1) (concat text " "))
     (t (let* ((left (/ (- cols w) 2))
               (right (- cols w left)))
          (concat (make-string left ?\s) text (make-string right ?\s)))))))

(defun etaf--keys-plan-adjacent-row (targets gui-p cw lh win frame)
  "Try Tier 1 placement: single-row horizontal bar onto an adjacent blank row.
Returns composed spacer specs when every target fits cleanly, else nil."
  (when (and targets
             (cl-every (lambda (tgt)
                         (let ((geo (plist-get tgt :geo)))
                           (and geo (= (plist-get geo :height) 1))))
                       targets))
    (let* ((bar-y (plist-get (plist-get (car targets) :geo) :y))
           (same-y (cl-every (lambda (tgt)
                               (= (plist-get (plist-get tgt :geo) :y) bar-y))
                             targets)))
      (when same-y
        (let* ((total-lines (count-lines (point-min) (point-max)))
               (candidates (if (<= bar-y 2)
                               (list (1+ bar-y) (1- bar-y))
                             (list (1- bar-y) (1+ bar-y))))
               (sorted (sort (copy-sequence targets)
                             (lambda (a b)
                               (< (plist-get (plist-get a :geo) :x)
                                  (plist-get (plist-get b :geo) :x)))))
               (result nil))
          (dolist (adj-y candidates)
            (when (and (null result) (>= adj-y 0) (< adj-y total-lines))
              (save-excursion
                (goto-char (point-min))
                (forward-line adj-y)
                (let* ((bol (line-beginning-position))
                       (eol (line-end-position))
                       (blanks (etaf--keys-scan-row-blanks
                                bol eol 0 gui-p cw win frame))
                       (by-seg (make-hash-table :test #'equal))
                       (prev-right -100000)
                       (min-sep (if gui-p 3 1))
                       (all-fit t))
                  (dolist (tgt sorted)
                    (when all-fit
                      (let* ((txt (plist-get tgt :text))
                             (kind (plist-get tgt :kind))
                             (geo (plist-get tgt :geo))
                             (cap-w (etaf--keys-cap-width txt gui-p cw lh))
                             (cx (+ (plist-get geo :x)
                                    (/ (plist-get geo :width) 2)))
                             (desired-x (- cx (/ cap-w 2)))
                             (seg (cl-find-if
                                   (lambda (s)
                                     (let* ((sx (plist-get s :x))
                                            (sw (plist-get s :width))
                                            (sx1 (+ sx sw))
                                            (clean-p (or (not (plist-get s :before-content-p))
                                                         (not (plist-get s :after-content-p))
                                                         (>= sw (+ cap-w (if gui-p 16 4))))))
                                       (and clean-p
                                            (>= sw cap-w)
                                            (<= sx cx)
                                            (<= cx sx1))))
                                   blanks)))
                        (if (null seg)
                            (setq all-fit nil)
                          (let* ((sx (plist-get seg :x))
                                 (sw (plist-get seg :width))
                                 (min-x (max sx (+ prev-right min-sep)))
                                 (max-x (- (+ sx sw) cap-w))
                                 (x0 (min max-x (max min-x desired-x))))
                            (if (> min-x max-x)
                                (setq all-fit nil)
                              (setq prev-right (+ x0 cap-w))
                              (let ((skey (cons (plist-get seg :start)
                                                (plist-get seg :stop))))
                                (puthash skey
                                         (cons (list (- x0 sx) cap-w txt kind)
                                               (gethash skey by-seg))
                                         by-seg))))))))
                  (when (and all-fit (> (hash-table-count by-seg) 0))
                    (let (specs)
                      (dolist (seg blanks)
                        (let* ((skey (cons (plist-get seg :start)
                                           (plist-get seg :stop)))
                               (pl (gethash skey by-seg)))
                          (when pl
                            (push (list :type 'spacer
                                        :start (plist-get seg :start)
                                        :stop (plist-get seg :stop)
                                        :total-w (plist-get seg :width)
                                        :face (plist-get seg :face)
                                        :bg (plist-get seg :bg)
                                        :placements
                                        (sort pl (lambda (a b) (< (car a) (car b)))))
                                  specs))))
                      (setq result (nreverse specs))))))))
          result)))))

(defun etaf--keys-plan-overlay-specs (targets selecting-p gui-p cw lh win frame)
  "Plan zero-occlusion overlay specs for TARGETS using the 3-tier anchor model.
Tier 1 places horizontal single-row bar cues on an adjacent pure-blank row.
Tier 2A places cues in an existing left blank margin (>= 2ch).
Tier 2B aligns cues in a vertical rail inside in-row elastic flex whitespace.
Tier 2C falls back to a tactile rounded keycap over a display-free subspan."
  (or (and (not selecting-p)
           (etaf--keys-plan-adjacent-row targets gui-p cw lh win frame))
      (let* ((min-left-w (if gui-p (max 14 (* 2 cw)) 2))
             (gap-pad-internal (if gui-p 6 2))
             (gap-pad-trailing (if gui-p 8 2))
             (analyzed nil))
        ;; Step 1: Analyze each target's primary text row for left-margin & gap slots.
        (dolist (tgt targets)
          (let* ((txt (plist-get tgt :text))
                 (spans (plist-get tgt :spans))
                 (geo (plist-get tgt :geo))
                 (cap-w (etaf--keys-cap-width txt gui-p cw lh))
                 (row-span (etaf--keys-primary-content-row spans))
                 (blanks (when (and row-span (integerp (cadr row-span))
                                    (integerp (cddr row-span))
                                    (< (cadr row-span) (cddr row-span)))
                           (etaf--keys-scan-row-blanks
                            (cadr row-span) (cddr row-span)
                            (plist-get geo :x) gui-p cw win frame)))
                 (left-seg (cl-find-if
                            (lambda (s)
                              (and (not (plist-get s :before-content-p))
                                   (plist-get s :after-content-p)
                                   (>= (plist-get s :width) min-left-w)))
                            blanks))
                 (internal-gaps
                  (cl-remove-if-not
                   (lambda (s)
                     (and (plist-get s :before-content-p)
                          (plist-get s :after-content-p)
                          (>= (plist-get s :width) (+ cap-w gap-pad-internal))))
                   blanks))
                 (trailing-gaps
                  (cl-remove-if-not
                   (lambda (s)
                     (and (plist-get s :before-content-p)
                          (not (plist-get s :after-content-p))
                          (>= (plist-get s :width) (+ cap-w gap-pad-trailing))))
                   blanks))
                 (gap-seg (or (car (sort (copy-sequence internal-gaps)
                                         (lambda (a b)
                                           (> (plist-get a :width)
                                              (plist-get b :width)))))
                              (car (sort (copy-sequence trailing-gaps)
                                         (lambda (a b)
                                           (> (plist-get a :width)
                                              (plist-get b :width))))))))
            (push (list :tgt tgt :cap-w cap-w
                        :left-seg left-seg
                        :internal-gap-p (and internal-gaps t)
                        :gap-seg gap-seg)
                  analyzed)))
        (setq analyzed (nreverse analyzed))
        ;; Step 2: Region-wide column consistency.
        ;; Use Case 2A (left blank margin) when every item owns a >= 2ch leading
        ;; margin and no item has an internal flex gap (e.g. message rows);
        ;; otherwise prefer Case 2B (aligned right-gap rail) across the list.
        (let* ((use-left-all
                (and analyzed
                     (cl-every (lambda (a) (plist-get a :left-seg)) analyzed)
                     (not (cl-some (lambda (a) (plist-get a :internal-gap-p))
                                   analyzed))))
               (gap-buckets nil)
               (left-buckets nil)
               (tol (* 4 (max 1 cw)))
               (specs nil))
          ;; Step 3: Bucket items by horizontal column for straight rail X.
          (if use-left-all
              (dolist (a analyzed)
                (when-let* ((lseg (plist-get a :left-seg)))
                  (let* ((sx (plist-get lseg :x))
                         (sw (plist-get lseg :width))
                         (bucket (cl-find-if
                                  (lambda (b) (<= (abs (- (car b) sx)) tol))
                                  left-buckets)))
                    (if bucket
                        (setcdr bucket (min (cdr bucket) sw))
                      (push (cons sx sw) left-buckets)))))
            (dolist (a analyzed)
              (when-let* ((gseg (plist-get a :gap-seg)))
                (let* ((gx (plist-get (plist-get (plist-get a :tgt) :geo) :x))
                       (sx (plist-get gseg :x))
                       (sw (plist-get gseg :width))
                       (cw-i (plist-get a :cap-w))
                       (pad-r (if (plist-get gseg :after-content-p)
                                  (if gui-p (max 6 cw) 1)
                                (if gui-p 6 1)))
                       (pref-x (- (+ sx sw) cw-i pad-r))
                       (bucket (cl-find-if
                                (lambda (b) (<= (abs (- (car b) gx)) tol))
                                gap-buckets)))
                  (if bucket
                      (setcdr bucket (min (cdr bucket) pref-x))
                    (push (cons gx pref-x) gap-buckets))))))
          ;; Step 4: Emit exact specs per item.
          (dolist (a analyzed)
            (let* ((tgt (plist-get a :tgt))
                   (txt (plist-get tgt :text))
                   (kind (plist-get tgt :kind))
                   (spans (plist-get tgt :spans))
                   (geo (plist-get tgt :geo))
                   (cap-w (plist-get a :cap-w))
                   (lseg (plist-get a :left-seg))
                   (gseg (plist-get a :gap-seg)))
              (cond
               ((and use-left-all lseg)
                (let* ((sx (plist-get lseg :x))
                       (sw (plist-get lseg :width))
                       (bucket (cl-find-if
                                (lambda (b) (<= (abs (- (car b) sx)) tol))
                                left-buckets))
                       (rail-sw (if bucket (cdr bucket) sw))
                       (eff-w (if gui-p
                                  (min cap-w (if (>= rail-sw (+ cap-w 2))
                                                 cap-w
                                               (max 14 (- rail-sw 1))))
                                (min cap-w rail-sw)))
                       (rel-x (max 0 (/ (- rail-sw eff-w) 2))))
                  (push (list :type 'spacer
                              :start (plist-get lseg :start)
                              :stop (plist-get lseg :stop)
                              :total-w sw
                              :face (plist-get lseg :face)
                              :bg (plist-get lseg :bg)
                              :placements (list (list rel-x eff-w txt kind)))
                        specs)))
               (gseg
                (let* ((gx (plist-get geo :x))
                       (sx (plist-get gseg :x))
                       (sw (plist-get gseg :width))
                       (pad-l (if gui-p 4 1))
                       (pad-r (if (plist-get gseg :after-content-p)
                                  (if gui-p 4 1)
                                (if gui-p 4 0)))
                       (bucket (cl-find-if
                                (lambda (b) (<= (abs (- (car b) gx)) tol))
                                gap-buckets))
                       (rail-x (if bucket (cdr bucket)
                                 (- (+ sx sw) cap-w pad-r)))
                       (min-x (+ sx pad-l))
                       (max-x (- (+ sx sw) cap-w pad-r))
                       (x0 (if (> min-x max-x)
                               (+ sx (max 0 (/ (- sw cap-w) 2)))
                             (min max-x (max min-x rail-x)))))
                  (push (list :type 'spacer
                              :start (plist-get gseg :start)
                              :stop (plist-get gseg :stop)
                              :total-w sw
                              :face (plist-get gseg :face)
                              :bg (plist-get gseg :bg)
                              :placements (list (list (- x0 sx) cap-w txt kind)))
                        specs)))
               (lseg
                (let* ((sw (plist-get lseg :width))
                       (eff-w (if gui-p
                                  (min cap-w (if (>= sw (+ cap-w 2))
                                                 cap-w
                                               (max 14 (- sw 1))))
                                (min cap-w sw)))
                       (rel-x (max 0 (/ (- sw eff-w) 2))))
                  (push (list :type 'spacer
                              :start (plist-get lseg :start)
                              :stop (plist-get lseg :stop)
                              :total-w sw
                              :face (plist-get lseg :face)
                              :bg (plist-get lseg :bg)
                              :placements (list (list rel-x eff-w txt kind)))
                        specs)))
               (t
                (let* ((min-cols (max 2 (string-width txt)))
                       (span (etaf--keys-node-overlay-span spans min-cols)))
                  (when span
                    (let* ((st (nth 0 span))
                           (sp (nth 1 span))
                           (cols (nth 2 span))
                           (face (get-text-property st 'face))
                           (bg (etaf--keys-resolve-face-bg face frame))
                           (px-w (if gui-p
                                     (max 14 (etaf--keys-range-width st sp t cw win))
                                   cols)))
                      (push (list :type 'fallback
                                  :start st :stop sp :cols cols :px-w px-w
                                  :text txt :kind kind :face face :bg bg)
                            specs))))))))
          (nreverse specs)))))

(defun etaf--keys-collect-overlay-items (runtime snapshot)
  "Return planned floating overlay specs for RUNTIME from SNAPSHOT."
  (let ((buf (and runtime (etaf-runtime-buffer runtime))))
    (when (and runtime (etaf-runtime-mounted-p runtime)
               (buffer-live-p buf)
               (eq (plist-get snapshot :mode) 'hold)
               (eq (plist-get snapshot :key-state) 'navigation)
               (not (plist-get snapshot :modal-p))
               (null (plist-get snapshot :layer3-target))
               (null (etaf-runtime-quick-jump-state runtime))
               (or (plist-get snapshot :peeking-p)
                   (plist-get snapshot :flashing-p)
                   (plist-get snapshot :selecting-region-p)))
      (with-current-buffer buf
        (let* ((metrics (ebox-display-metrics buf))
               (cw (max 1 (or (plist-get metrics :char-width) 1)))
               (lh (max 1 (or (plist-get metrics :line-height) 1)))
               (win (get-buffer-window buf t))
               (frame (if (window-live-p win) (window-frame win) (selected-frame)))
               (gui-p (and (not noninteractive)
                           (display-graphic-p frame)
                           (> cw 1) (> lh 1)
                           (image-type-available-p 'svg)))
               (selecting-p (and (plist-get snapshot :selecting-region-p) t))
               (seen-refs (make-hash-table :test #'equal))
               (targets nil))
          (cl-labels
              ((add-target (txt ref kind)
                 (when (and txt ref (not (gethash ref seen-refs)))
                   (when-let* ((node (etaf-runtime-host-node runtime ref))
                               (spans (ebox-node-row-spans node))
                               (geo (ebox-node-geometry node)))
                     (puthash ref t seen-refs)
                     (push (list :text txt :ref ref :kind kind
                                 :node node :spans spans :geo geo)
                           targets)))))
            (if selecting-p
                (dolist (reg (plist-get snapshot :regions))
                  (add-target (plist-get reg :key) (plist-get reg :ref) 'region))
              (dolist (num (plist-get snapshot :numbers))
                (when-let* ((d (plist-get num :digit)))
                  (add-target (number-to-string d) (plist-get num :ref) 'number)))
              (dolist (ctl (plist-get snapshot :controls))
                (add-target (plist-get ctl :key) (plist-get ctl :ref) 'control))))
          (setq targets (nreverse targets))
          (when targets
            (etaf--keys-plan-overlay-specs
             targets selecting-p gui-p cw lh win frame)))))))

(defun etaf--keys-compose-spacer-display (spec theme gui-p lh ascent font-family frame)
  "Build the exact-width propertized display string for spacer SPEC."
  (let* ((total-w (plist-get spec :total-w))
         (face (plist-get spec :face))
         (bg (plist-get spec :bg))
         (placements (plist-get spec :placements))
         (cursor 0)
         (parts nil))
    (dolist (pl placements)
      (let* ((rel-x (nth 0 pl))
             (cap-w (nth 1 pl))
             (txt (nth 2 pl))
             (kind (nth 3 pl))
             (palette (etaf--keys-keycap-palette theme bg kind frame)))
        (when (> rel-x cursor)
          (push (etaf--keys-make-space (- rel-x cursor) gui-p face) parts))
        (push (if gui-p
                  (etaf--keys-render-keycap-svg
                   txt cap-w lh ascent palette font-family)
                (propertize (etaf--keys-pad-overlay-badge txt cap-w)
                            'face (list :background (plist-get palette :fill)
                                        :foreground (plist-get palette :fg)
                                        :weight 'bold :extend nil)))
              parts)
        (setq cursor (+ rel-x cap-w))))
    (when (< cursor total-w)
      (push (etaf--keys-make-space (- total-w cursor) gui-p face) parts))
    (apply #'concat (nreverse parts))))

(defun etaf--keys-sync-cue-overlay (runtime)
  "Synchronize RUNTIME's zero-intrusion Emacs buffer key-cue overlays.
Never touches the Ebox tree or triggers `ebox-mount', keeping focus, scroll
positions, focus-group memory and live GPU surfaces completely untouched."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (not etaf--keys-updating-overlay))
    (let* ((buf (etaf-runtime-buffer runtime))
           (table (etaf-runtime-key-table runtime))
           (snapshot (etaf--keys-build-cues-snapshot runtime table))
           (items (and (buffer-live-p buf)
                       (etaf--keys-collect-overlay-items runtime snapshot)))
           (theme (and items (etaf--keys-runtime-theme runtime)))
           (spec-key (and items
                          (list items
                                (plist-get theme :ui-bg)
                                (plist-get theme :ui-accent))))
           (prev-entry (etaf-runtime-cue-overlay-spec runtime))
           (prev (car prev-entry))
           (prev-ovs (cdr prev-entry))
           (live-p (and (or (null items) prev-ovs)
                        (cl-every (lambda (ov)
                                    (and (overlayp ov)
                                         (eq (overlay-buffer ov) buf)))
                                  prev-ovs))))
      (unless (and (equal spec-key prev) live-p)
        (let ((etaf--keys-updating-overlay t))
          (etaf--keys-delete-cue-overlays runtime)
          (when (and items (buffer-live-p buf))
            (with-current-buffer buf
              (let* ((metrics (ebox-display-metrics buf))
                     (cw (max 1 (or (plist-get metrics :char-width) 1)))
                     (lh (max 1 (or (plist-get metrics :line-height) 1)))
                     (ascent (or (plist-get metrics :ascent) 100))
                     (win (get-buffer-window buf t))
                     (frame (if (window-live-p win) (window-frame win) (selected-frame)))
                     (gui-p (and (not noninteractive)
                                 (display-graphic-p frame)
                                 (> cw 1) (> lh 1)
                                 (image-type-available-p 'svg)))
                     (font-family (and gui-p (etaf--keys-live-font-family frame)))
                     (overlays nil))
                (dolist (spec items)
                  (let* ((start (plist-get spec :start))
                         (stop (plist-get spec :stop))
                         (display
                          (if (eq (plist-get spec :type) 'spacer)
                              (etaf--keys-compose-spacer-display
                               spec theme gui-p lh ascent font-family frame)
                            (let* ((txt (plist-get spec :text))
                                   (kind (plist-get spec :kind))
                                   (bg (plist-get spec :bg))
                                   (palette (etaf--keys-keycap-palette
                                             theme bg kind frame)))
                              (if gui-p
                                  (etaf--keys-render-keycap-svg
                                   txt (plist-get spec :px-w) lh ascent
                                   palette font-family)
                                (propertize
                                 (etaf--keys-pad-overlay-badge
                                  txt (plist-get spec :cols))
                                 'face (list :background (plist-get palette :fill)
                                             :foreground (plist-get palette :fg)
                                             :weight 'bold :extend nil))))))
                         (labels (if (eq (plist-get spec :type) 'spacer)
                                     (mapcar (lambda (pl) (nth 2 pl))
                                             (plist-get spec :placements))
                                   (list (plist-get spec :text))))
                         (ov (make-overlay start stop buf t nil)))
                    (overlay-put ov 'etaf-cue-overlay t)
                    (overlay-put ov 'etaf-cue-labels labels)
                    (overlay-put ov 'priority 200)
                    (overlay-put ov 'evaporate t)
                    (if gui-p
                        (progn
                          ;; Emacs ignores nested `display' text properties
                          ;; inside an overlay `display' string, whereas
                          ;; `before-string' evaluates every space/image slice.
                          (overlay-put ov 'display "")
                          (overlay-put ov 'before-string display))
                      (overlay-put ov 'display display))
                    (push ov overlays)))
                (when overlays
                  (setf (etaf-runtime-cue-overlay-spec runtime)
                        (cons spec-key (nreverse overlays))))))))))))

(defun etaf--keys-publish-cues (runtime)
  "Publish RUNTIME's latest dynamic key-cue snapshot into its reactive ref.
Synchronizes the floating overlay when in `hold' mode and avoids reactive
writes when no component has subscribed via `etaf-key-cues-ref'."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (etaf--keys-sync-cue-overlay runtime)
    (when (etaf-runtime-cue-ref-watched runtime)
      (when-let* ((ref (etaf-runtime-cue-ref runtime)))
        (let* ((table (etaf-runtime-key-table runtime))
               (snapshot (etaf--keys-build-cues-snapshot runtime table)))
          (unless (equal snapshot (etaf-ref-value ref))
            (if (or etaf--render-phase-p etaf--draining)
                (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
                  (puthash 'rt runtime box)
                  (run-at-time 0 nil
                               (lambda ()
                                 (when-let* ((rt (gethash 'rt box)))
                                   (when (etaf-runtime-mounted-p rt)
                                     (etaf--keys-publish-cues rt))))))
              (setf (etaf-value ref) snapshot))))))))

(defun etaf--keys-clear-cue-peek (runtime)
  "End any active `hold' region-peek session on RUNTIME and clear its overlay."
  (when runtime
    (etaf--keys-cancel-flash-timer runtime)
    (let ((had (or (etaf-runtime-cue-peek-region runtime)
                   (etaf-runtime-cue-flash-until runtime)
                   (etaf-runtime-cue-overlay-spec runtime))))
      (setf (etaf-runtime-cue-peek-region runtime) nil
            (etaf-runtime-cue-peek-seq runtime) 0
            (etaf-runtime-cue-flash-until runtime) nil)
      (when had
        (cl-incf (etaf-runtime-cue-rev runtime))
        (when (etaf-runtime-mounted-p runtime)
          (etaf--keys-publish-cues runtime))))))

(defun etaf--keys-clear-cue-flash (runtime)
  "Cancel any active visual cue highlight pulse or peek on RUNTIME and republish."
  (when runtime
    (etaf--keys-cancel-flash-timer runtime)
    (when (or (etaf-runtime-cue-flash-until runtime)
              (etaf-runtime-cue-selecting-region-p runtime)
              (etaf-runtime-cue-peek-region runtime)
              (etaf-runtime-cue-overlay-spec runtime))
      (setf (etaf-runtime-cue-flash-until runtime) nil
            (etaf-runtime-cue-selecting-region-p runtime) nil
            (etaf-runtime-cue-peek-region runtime) nil
            (etaf-runtime-cue-peek-seq runtime) 0)
      (cl-incf (etaf-runtime-cue-rev runtime))
      (when (etaf-runtime-mounted-p runtime)
        (etaf--keys-publish-cues runtime)))))

(defun etaf--keys-trigger-cue-peek (runtime region-id repeat-p)
  "Start or renew a `hold' region-peek session on RUNTIME for REGION-ID.
REPEAT-P is non-nil when called from an OS key-repeat event."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (not (eq etaf-key-cue-mode 'off)))
    (let* ((duration (max 0.05
                          (float (if repeat-p
                                     etaf-key-cue-hold-repeat
                                   etaf-key-cue-hold-initial)))))
      (etaf--keys-cancel-flash-timer runtime)
      (setf (etaf-runtime-cue-peek-region runtime) (or region-id t)
            (etaf-runtime-cue-peek-seq runtime) (if repeat-p
                                                    (max 2 (etaf-runtime-cue-peek-seq runtime))
                                                  1)
            (etaf-runtime-cue-flash-until runtime) (+ (float-time) duration)
            (etaf-runtime-cue-selecting-region-p runtime) nil)
      (cl-incf (etaf-runtime-cue-rev runtime))
      (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
        (puthash 'rt runtime box)
        (setf (etaf-runtime-cue-flash-timer runtime)
              (run-at-time
               duration nil
               (lambda ()
                 (when-let* ((rt (gethash 'rt box)))
                   (setf (etaf-runtime-cue-flash-timer rt) nil
                         (etaf-runtime-cue-flash-until rt) nil
                         (etaf-runtime-cue-peek-region rt) nil
                         (etaf-runtime-cue-peek-seq rt) 0
                         (etaf-runtime-cue-selecting-region-p rt) nil)
                   (when (etaf-runtime-mounted-p rt)
                     (cl-incf (etaf-runtime-cue-rev rt))
                     (etaf--keys-publish-cues rt)))))))
      (etaf--keys-publish-cues runtime))))

(defun etaf--keys-trigger-cue-flash (runtime &optional reason)
  "Start or renew the transition highlight pulse on RUNTIME."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (not (eq etaf-key-cue-mode 'off)))
    (let* ((hold-select (eq reason 'region-select))
           (duration (if hold-select
                         30.0
                       (max 0.05
                            (float (pcase etaf-key-cue-mode
                                     ('flash etaf-key-cue-flash-hold)
                                     ('hold etaf-key-cue-hold-initial)
                                     (_ etaf-key-cue-flash-duration)))))))
      (etaf--keys-cancel-flash-timer runtime)
      (setf (etaf-runtime-cue-flash-until runtime) (+ (float-time) duration)
            (etaf-runtime-cue-selecting-region-p runtime) (and hold-select t)
            (etaf-runtime-cue-peek-region runtime)
            (when (and (eq etaf-key-cue-mode 'hold) (not hold-select))
              (or (etaf-runtime-cue-active-region runtime) t)))
      (cl-incf (etaf-runtime-cue-rev runtime))
      (when (and (not hold-select)
                 (or (etaf-runtime-cue-ref-watched runtime)
                     (eq etaf-key-cue-mode 'hold)))
        (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
          (puthash 'rt runtime box)
          (setf (etaf-runtime-cue-flash-timer runtime)
                (run-at-time
                 duration nil
                 (lambda ()
                   (when-let* ((rt (gethash 'rt box)))
                     (setf (etaf-runtime-cue-flash-timer rt) nil
                           (etaf-runtime-cue-flash-until rt) nil
                           (etaf-runtime-cue-peek-region rt) nil
                           (etaf-runtime-cue-peek-seq rt) 0
                           (etaf-runtime-cue-selecting-region-p rt) nil)
                     (when (etaf-runtime-mounted-p rt)
                       (cl-incf (etaf-runtime-cue-rev rt))
                       (etaf--keys-publish-cues rt))))))))
      (etaf--keys-publish-cues runtime))))

;;;; Public dynamic cue & Layer 3 APIs

;;;###autoload
(defun etaf-key-cues-snapshot (&optional runtime)
  "Return the read-only dynamic visual key-cue snapshot for mounted RUNTIME.
Contains `:mode', `:visible-p', `:flashing-p', `:key-state', `:active-region',
`:modal-p', `:layer3-target', `:layer3-actions', `:regions', `:numbers', and
`:controls'."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-sync runtime)
  (etaf--keys-build-cues-snapshot runtime (etaf-runtime-key-table runtime)))

;;;###autoload
(defun etaf-key-cues-ref (&optional runtime)
  "Return the reactive `etaf-ref' holding RUNTIME's live key-cue snapshot.
Components read `(etaf-value (etaf-key-cues-ref))' to re-render key-cue slots
only when region focus, viewport 1-9 bindings, Layer 3 or flash state change."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let ((ref (etaf-runtime-cue-ref runtime)))
    (unless (etaf-runtime-cue-ref-watched runtime)
      (setf (etaf-runtime-cue-ref-watched runtime) t)
      (when (and ref (null (etaf-ref-value ref)))
        (let ((snap (etaf--keys-build-cues-snapshot
                     runtime (etaf-runtime-key-table runtime))))
          (setf (etaf-ref-value ref) snap)))
      (when (and (eq etaf-key-cue-mode 'flash) (not noninteractive))
        (let ((box (make-hash-table :test 'eq :weakness 'value :size 1)))
          (puthash 'rt runtime box)
          (run-at-time 0 nil
                       (lambda ()
                         (when-let* ((rt (gethash 'rt box)))
                           (when (and (etaf-runtime-mounted-p rt)
                                      (eq etaf-key-cue-mode 'flash))
                             (etaf--keys-trigger-cue-flash rt 'initial-mount))))))))
    ref))

;;;###autoload
(defun etaf-key-cues-flash (&optional runtime)
  "Briefly highlight dynamic key cues on mounted RUNTIME.
In `flash' cue mode this reveals hidden cues for `etaf-key-cue-flash-hold'
seconds; in `contextual' mode it pulses active cues for
`etaf-key-cue-flash-duration' seconds."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-trigger-cue-flash runtime 'manual)
  nil)

;;;###autoload
(defun etaf-item-actions-open (host-ref &optional runtime)
  "Open Layer 3 item actions declared via `:item-actions' on HOST-REF in RUNTIME.
Rebinds `1'..`9' (and optional action keys) to HOST-REF's actions until an
action runs, focus leaves HOST-REF, or Escape dismisses the strip."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (etaf--keys-normalize-item-actions runtime host-ref)
    (signal 'etaf-event-error
            (list (format "Host %S declares no usable :item-actions" host-ref))))
  (setf (etaf-runtime-item-action-return runtime) (etaf-focused-host-ref runtime)
        (etaf-runtime-item-action-target runtime) host-ref
        (etaf-runtime-key-cache-sig runtime) nil)
  (cl-incf (etaf-runtime-cue-rev runtime))
  (etaf--keys-clear-cue-peek runtime)
  (etaf--keys-sync runtime t)
  (unless (eq etaf-key-cue-mode 'hold)
    (etaf--keys-trigger-cue-flash runtime 'layer3-open))
  host-ref)

;;;###autoload
(defun etaf-item-actions-open-current (&optional runtime)
  "Open Layer 3 `:item-actions' on the nearest focused Host in RUNTIME.
Walks the active keyboard scope chain from focus (or point) outward until a
Host declaring `:item-actions' is found.  Return that Host ref, or nil."
  (interactive)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let* ((chain (etaf--keys-chain runtime))
         (target (cl-find-if (lambda (ref)
                               (etaf--keys-normalize-item-actions runtime ref))
                             chain)))
    (if target
        (etaf-item-actions-open target runtime)
      (unless noninteractive
        (let ((message-log-max nil))
          (message "当前位置没有可展开的条目动作")))
      nil)))

;;;###autoload
(defun etaf-item-actions-close (&optional runtime restore-focus)
  "Close any active Layer 3 item-actions strip on mounted RUNTIME.
When RESTORE-FOCUS is non-nil, restore focus to the target or previous stop."
  (when (or runtime (etaf-current-runtime)
            (etaf-runtime-for-buffer (current-buffer)))
    (setq runtime (etaf-runtime-require-mounted runtime))
    (let ((target (etaf-runtime-item-action-target runtime))
          (ret (etaf-runtime-item-action-return runtime)))
      (when target
        (setf (etaf-runtime-item-action-target runtime) nil
              (etaf-runtime-item-action-return runtime) nil
              (etaf-runtime-key-cache-sig runtime) nil)
        (cl-incf (etaf-runtime-cue-rev runtime))
        (when restore-focus
          (let ((dest (or (and (etaf--regions-usable-p runtime target nil) target)
                          (and (etaf--regions-usable-p runtime ret nil) ret))))
            (when dest
              (condition-case nil (etaf-focus runtime dest) (error nil)))))
        (etaf--keys-sync runtime t)
        t))))

;;;###autoload
(defun etaf-item-actions-active-target (&optional runtime)
  "Return the Host ref owning the open Layer 3 action strip in RUNTIME, or nil."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (etaf--keys-active-layer3-target runtime))

;;;###autoload
(defun etaf-item-actions-trigger (digit &optional runtime)
  "Execute action DIGIT (1..9) of RUNTIME's open Layer 3 action strip."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when-let* ((target (etaf--keys-active-layer3-target runtime)))
    (etaf--keys-run-layer3-action runtime target digit)
    t))

(provide 'etaf-keys-cues)
;;; etaf-keys-cues.el ends here
