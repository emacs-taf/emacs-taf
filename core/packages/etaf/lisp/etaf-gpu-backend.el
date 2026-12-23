;;; etaf-gpu-backend.el --- GPU paint-target backend bridging Ebox layout to EGFX -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Exclusive GPU paint-target backend for ETAF.  Consumes only public `ebox-*'
;; APIs and optionally loaded public `egfx-*' APIs, so `etaf' remains fully
;; decoupled from `egfx' and degrades cleanly to the buffer text renderer
;; whenever GPU graphics or `egfx' are unavailable.
;;
;; Pipeline:
;;   ETAF View -> Ebox Retained Tree -> Ebox Layout (native text measure override)
;;   -> `etaf-gpu' Incremental Delta Sync / Reconcile -> `egfx-scene-apply'
;;   -> Cross-Platform Native GPU SDF + Native Text Atlas + Native Image Compositor.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'color)
(require 'ebox)
(require 'etaf-runtime)

(declare-function font-info "font.c" (name &optional frame))
(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-close "egfx" (canvas))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-canvas-size "egfx" (canvas))
(declare-function egfx-configure "egfx" (canvas &rest options))
(declare-function egfx-measure-text "egfx" (text &rest args))
(declare-function egfx-set-cursor "egfx" (canvas cursor))
(declare-function egfx-scene-apply "egfx" (canvas ops))
(declare-function egfx-scene-stats "egfx" (canvas))

(defconst etaf--gpu-root-group-id 1
  "Fixed native scene group ID for the root document scroll camera.")

(defconst etaf--gpu-para-id-base #x20000000
  "Disjoint high ID prefix for paragraph text span scene items.")

(cl-defstruct (etaf--gpu-state (:constructor etaf--gpu-state-make) (:copier nil))
  "Per-buffer GPU paint-target state bridging Ebox and EGFX."
  buffer
  canvas
  backend
  (scroll-y 0.0)
  (doc-height 0.0)
  (line-height 18.0)
  (base-font-size 14.0)
  (base-ascent 13.0)
  (base-font-family nil)
  (base-cjk-family nil)
  (base-fg "#e2e8f0")
  (base-bg "#0f172a")
  (caret-color nil)
  (region-color nil)
  (last-cursor 'default)
  (last-bg nil)
  (flush-count 0)
  (last-op-count 0)
  (last-mode 'full)
  (surface-reuses 0)
  (live-items (make-hash-table :test #'eql))
  (live-groups (make-hash-table :test #'eql))
  (node-items (make-hash-table :test #'eql))
  (node-groups (make-hash-table :test #'eql))
  (node-subs (make-hash-table :test #'eql))
  (node-ctx (make-hash-table :test #'eql))
  (para-items (make-hash-table :test #'eql))
  (para-cache (make-hash-table :test #'eql))
  (para-slot-ids (make-hash-table :test #'equal))
  (para-slot-seq 0)
  (item-cache (make-hash-table :test #'eql))
  (group-cache (make-hash-table :test #'eql))
  (temp-files (make-hash-table :test #'equal))
  visited-items
  visited-groups
  drag-ref
  (drag-start-x 0.0)
  (drag-start-y 0.0))

(defvar etaf-gpu--image-cache-dir
  (expand-file-name "etaf-gpu-images" temporary-file-directory)
  "Directory storing temporary rasterized PNG/image files for GPU decoding.")

(defvar etaf--gpu-states (make-hash-table :test #'eq :weakness 'key)
  "Weak map from mounted buffer to its active `etaf--gpu-state'.")

(defvar etaf--gpu-data-image-cache (make-hash-table :test #'equal)
  "Cache mapping `(SHA1 . TYPE)' of inline image bytes to temp file paths.")

(defvar etaf-gpu--temp-file-refs (make-hash-table :test #'equal)
  "Reference counts mapping temp image paths to live GPU states using them.")

(defvar etaf-gpu--temp-file-keys (make-hash-table :test #'equal)
  "Reverse map from temp image path to cache key in `etaf--gpu-data-image-cache'.")

(defvar etaf--gpu-font-probe-cache (make-hash-table :test #'equal)
  "Cache mapping `(FRAME DEFAULT-FONT FONTSET RESCALE)' to Emacs font metrics.")

;;;; Availability & Diagnostics

(defun etaf--gpu-display-window (buffer)
  "Return the primary live window displaying BUFFER, or nil."
  (when (buffer-live-p buffer)
    (or (and (eq (window-buffer (selected-window)) buffer) (selected-window))
        (get-buffer-window buffer (selected-frame))
        (get-buffer-window buffer t))))

(defun etaf--gpu-load-egfx ()
  "Soft-load `egfx' when present on `load-path'; return non-nil if loaded."
  (and (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-canvas)
       (fboundp 'egfx-scene-apply)))

(defun etaf-gpu-available-p (&optional buffer-or-name)
  "Return non-nil when hardware GPU rendering is available for BUFFER-OR-NAME."
  (let* ((buf (and buffer-or-name (get-buffer buffer-or-name)))
         (win (and buf (etaf--gpu-display-window buf)))
         (frame (if win (window-frame win) (selected-frame))))
    (and (display-graphic-p frame)
         (etaf--gpu-load-egfx)
         (fboundp 'egfx-available-p)
         (egfx-available-p 'gpu frame)
         t)))

(defun etaf-gpu-info (&optional buffer-or-name)
  "Return a diagnostic plist for BUFFER-OR-NAME's GPU renderer, or nil."
  (let* ((buf (if buffer-or-name (get-buffer buffer-or-name) (current-buffer)))
         (st (and buf (gethash buf etaf--gpu-states))))
    (when st
      (let ((cv (etaf--gpu-state-canvas st)))
        (list :active (and cv (fboundp 'egfx-live-p) (egfx-live-p cv) t)
              :backend (etaf--gpu-state-backend st)
              :flush-count (etaf--gpu-state-flush-count st)
              :last-ops (etaf--gpu-state-last-op-count st)
              :last-mode (etaf--gpu-state-last-mode st)
              :surface-reuses (etaf--gpu-state-surface-reuses st)
              :scroll-y (etaf--gpu-state-scroll-y st)
              :doc-height (etaf--gpu-state-doc-height st)
              :line-height (etaf--gpu-state-line-height st)
              :font-size (etaf--gpu-state-base-font-size st)
              :font-family (etaf--gpu-state-base-font-family st)
              :stats (and cv (fboundp 'egfx-live-p) (egfx-live-p cv)
                          (fboundp 'egfx-scene-stats)
                          (egfx-scene-stats cv)))))))

(defun etaf-gpu-host-pixel-bounds (runtime host-ref &optional pixel-width pixel-height)
  "Return frame-relative pixel bounds plist for HOST-REF in GPU RUNTIME, or nil.
Returns nil when RUNTIME is not actively using the exclusive GPU renderer or
has no visible window.  Optional PIXEL-WIDTH and PIXEL-HEIGHT override the
measured Host pixel dimensions."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((buf (etaf-runtime-buffer runtime))
           (gpu-info (and buf (etaf-gpu-info buf))))
      (when (and gpu-info (plist-get gpu-info :active))
        (let* ((win (etaf--gpu-display-window buf))
               (frame (and win (window-live-p win) (window-frame win))))
          (when (and win frame (frame-live-p frame) (eq (frame-visible-p frame) t))
            (when-let* ((geo (etaf-host-ref-geometry runtime host-ref)))
              (let* ((edges (window-inside-pixel-edges win))
                     (wl (nth 0 edges))
                     (wt (nth 1 edges))
                     (wr (nth 2 edges))
                     (wb (nth 3 edges))
                     (clip-w (max 0 (- wr wl)))
                     (clip-h (max 0 (- wb wt)))
                     (lh (float (max 1 (or (plist-get gpu-info :line-height) 16))))
                     (sy (float (or (plist-get gpu-info :scroll-y) 0.0)))
                     (fx (+ wl (round (plist-get geo :x))))
                     (fy (+ wt (round (- (* (float (plist-get geo :y)) lh) sy))))
                     (fw (max 1 (round (or pixel-width (plist-get geo :width) 1))))
                     (fh (max 1 (round (or pixel-height (* (float (plist-get geo :height)) lh) 1))))
                     (vx1 (max fx wl))
                     (vy1 (max fy wt))
                     (vx2 (min (+ fx fw) wr))
                     (vy2 (min (+ fy fh) wb))
                     (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                (list :frame frame
                      :window win
                      :buffer buf
                      :x fx :y fy :w fw :h fh
                      :clip (list wl wt clip-w clip-h)
                      :visible (and in-view t))))))))))

;;;; Font & Color Helpers

(defun etaf--gpu-color (color fallback)
  "Normalize Ebox/Emacs COLOR into a CSS color string, or FALLBACK."
  (cond
   ((stringp color)
    (if (member color '("unspecified" "unspecified-fg" "unspecified-bg"))
        fallback
      color))
   ((memq color '(nil default foreground-color unspecified)) fallback)
   ((symbolp color) (symbol-name color))
   (t fallback)))

(defun etaf--gpu-face-attr (face key)
  "Extract attribute KEY from FACE (plist, face symbol, or list of faces)."
  (cond
   ((null face) nil)
   ((keywordp (car-safe face)) (plist-get face key))
   ((listp face)
    (let ((val nil) (rest face))
      (while (and rest (null val))
        (setq val (etaf--gpu-face-attr (pop rest) key)))
      val))
   ((symbolp face)
    (let ((v (and (facep face) (face-attribute face key nil t))))
      (and (not (eq v 'unspecified)) v)))
   (t nil)))

(defun etaf--gpu-face-font-size (face base-size)
  "Resolve pixel font size from FACE height attribute against BASE-SIZE."
  (let ((h (etaf--gpu-face-attr face :height)))
    (cond
     ((integerp h) (max 8.0 (/ (float h) 10.0)))
     ((floatp h) (max 8.0 (* base-size h)))
     (t base-size))))

(defun etaf--gpu-color-alpha (color alpha-hex fallback)
  "Normalize COLOR to `#RRGGBB' with ALPHA-HEX appended, or FALLBACK."
  (let ((c (etaf--gpu-color color nil)))
    (cond
     ((null c) fallback)
     ((string-match "\\`#\\([0-9a-fA-F]\\{6\\}\\)" c)
      (concat "#" (match-string 1 c) alpha-hex))
     (t
      (let ((rgb (color-name-to-rgb c)))
        (if rgb
            (concat (apply #'color-rgb-to-hex (append rgb '(2))) alpha-hex)
          fallback))))))

(defun etaf--gpu-probe-frame-fonts (frame win)
  "Probe FRAME's actual Emacs Latin and CJK font families, pixel size, and ascent.
Results are cached per `(FRAME DEFAULT-FONT FONTSET RESCALE)' so the probe runs
once per Emacs font configuration and updates immediately whenever the user
changes their Emacs Latin/CJK font or rescale settings."
  (let* ((df (and frame (frame-live-p frame) (face-font 'default frame)))
         (fset (and frame (frame-live-p frame) (frame-parameter frame 'fontset)))
         (key (list frame df fset face-font-rescale-alist))
         (cached (and df (gethash key etaf--gpu-font-probe-cache))))
    (or cached
        (let* ((dfi (and df (fboundp 'font-info) (font-info df frame)))
               (fam (let ((f (and frame (frame-live-p frame)
                                  (face-attribute 'default :family frame t))))
                      (and (stringp f) (not (string-empty-p f)) f)))
               (h (and frame (frame-live-p frame)
                       (face-attribute 'default :height frame t)))
               (sz (cond
                    ((and dfi (numberp (aref dfi 2)) (> (aref dfi 2) 0))
                     (float (aref dfi 2)))
                    ((and (integerp h) (> h 0))
                     (max 10.0 (min 36.0 (/ (float h) 10.0))))
                    (t 14.0)))
               (asc (if (and dfi (numberp (aref dfi 8)) (> (aref dfi 8) 0))
                        (float (aref dfi 8))
                      (* sz 0.85)))
               (cjk-spec nil))
          (when (and (not noninteractive)
                     frame (frame-live-p frame) (display-graphic-p frame)
                     win (window-live-p win) (eq (window-frame win) frame))
            (let ((probe (generate-new-buffer " *etaf-gpu-font-probe*")))
              (unwind-protect
                  (with-current-buffer probe
                    (insert "A中")
                    (save-window-excursion
                      (set-window-buffer win probe)
                      (let* ((af (ignore-errors (font-at 1 win)))
                             (cf (ignore-errors (font-at 2 win)))
                             (afi (and af (fboundp 'font-info) (font-info af frame)))
                             (cfi (and cf (fboundp 'font-info) (font-info cf frame)))
                             (afam (and af (font-get af :family)))
                             (cfam (and cf (font-get cf :family)))
                             (afam-s (and afam (format "%s" afam)))
                             (cfam-s (and cfam (format "%s" cfam)))
                             (asz (and afi (numberp (aref afi 2)) (> (aref afi 2) 0)
                                       (float (aref afi 2))))
                             (csz (and cfi (numberp (aref cfi 2)) (> (aref cfi 2) 0)
                                       (float (aref cfi 2)))))
                        (when (and afam-s (not (string-empty-p afam-s)))
                          (setq fam afam-s))
                        (when asz (setq sz asz))
                        (when (and afi (numberp (aref afi 8)) (> (aref afi 8) 0))
                          (setq asc (float (aref afi 8))))
                        (when (and cfam-s (not (string-empty-p cfam-s))
                                   (not (equal cfam-s fam)))
                          (setq cjk-spec
                                (if (and csz (> sz 0.0)
                                         (> (abs (- (/ csz sz) 1.0)) 0.015))
                                    (format "%s@%.3f" cfam-s (/ csz sz))
                                  cfam-s))))))
                (when (buffer-live-p probe)
                  (kill-buffer probe)))))
          (let* ((stack (cond
                         ((and fam cjk-spec) (format "%s, %s" fam cjk-spec))
                         (fam fam)
                         (cjk-spec cjk-spec)
                         (t nil)))
                 (res (list :family stack :cjk cjk-spec :size sz :ascent asc)))
            (when df
              (when (> (hash-table-count etaf--gpu-font-probe-cache) 32)
                (clrhash etaf--gpu-font-probe-cache))
              (puthash key res etaf--gpu-font-probe-cache))
            res)))))

(defun etaf--gpu-resolve-font-family (state face)
  "Resolve native font stack for FACE in STATE, preserving Emacs CJK fallback."
  (let* ((f (etaf--gpu-face-attr face :family))
         (f-str (and (stringp f) (not (string-empty-p f)) f))
         (cjk (etaf--gpu-state-base-cjk-family state)))
    (cond
     ((null f-str) (etaf--gpu-state-base-font-family state))
     ((or (null cjk) (string-match-p "," f-str)) f-str)
     (t (format "%s, %s" f-str cjk)))))

(defun etaf--gpu-sync-base-metrics (state)
  "Refresh STATE's base font size, Latin/CJK font stack, and theme colors."
  (let* ((buf (etaf--gpu-state-buffer state))
         (win (etaf--gpu-display-window buf))
         (frame (if (and win (window-live-p win)) (window-frame win) (selected-frame))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let* ((metrics (ebox-display-metrics buf))
               (lh (float (max 1 (or (plist-get metrics :line-height) 16))))
               (finfo (etaf--gpu-probe-frame-fonts frame win))
               (fg (face-attribute 'default :foreground frame t))
               (bg (face-attribute 'default :background frame t))
               (cur-bg (face-attribute 'cursor :background frame t))
               (reg-bg (face-attribute 'region :background frame t))
               (base-fg (etaf--gpu-color fg "#e2e8f0"))
               (base-bg (etaf--gpu-color bg "#0f172a")))
          (setf (etaf--gpu-state-line-height state) lh
                (etaf--gpu-state-base-font-size state) (plist-get finfo :size)
                (etaf--gpu-state-base-ascent state) (plist-get finfo :ascent)
                (etaf--gpu-state-base-font-family state) (plist-get finfo :family)
                (etaf--gpu-state-base-cjk-family state) (plist-get finfo :cjk)
                (etaf--gpu-state-base-fg state) base-fg
                (etaf--gpu-state-base-bg state) base-bg
                (etaf--gpu-state-caret-color state) (etaf--gpu-color cur-bg base-fg)
                (etaf--gpu-state-region-color state)
                (etaf--gpu-color-alpha reg-bg "66" "#38bdf855")))))))

(defun etaf--gpu-measure-string (state str face)
  "Measure STR under FACE via `egfx-measure-text' in pixels."
  (if (or (null str) (string-empty-p str))
      0
    (let* ((base-sz (etaf--gpu-state-base-font-size state))
           (sz (etaf--gpu-face-font-size face base-sz))
           (fam (etaf--gpu-resolve-font-family state face))
           (wt (etaf--gpu-face-attr face :weight))
           (sl (etaf--gpu-face-attr face :slant))
           (italic (memq sl '(italic oblique)))
           (m (egfx-measure-text str :size sz :font fam :weight wt :italic italic)))
      ;; Round (not ceiling) so monospace 1-char probes (e.g. 7.24px PragmataPro)
      ;; match Emacs's integer frame-char-width (7px) instead of drifting +1px/ch.
      (max 0 (round (or (plist-get m :width) 0.0))))))

;;;; Scene Spec Normalization (Gradients, Shadows, Transforms, Images)

(defun etaf--gpu-gradient-spec (grad bw bh)
  "Convert ETAF `:background-gradient' spec GRAD for BW x BH into (FILL . GRAD)."
  (when (and (listp grad) grad)
    (let* ((type (or (plist-get grad :type)
                     (and (plist-get grad :radial) 'radial)
                     'linear))
           (from (etaf--gpu-color (or (plist-get grad :from) (plist-get grad :start))
                                  "#1e293b"))
           (to (etaf--gpu-color (or (plist-get grad :to) (plist-get grad :end))
                                "#0f172a")))
      (cond
       ((eq type 'radial)
        (let* ((cx (* bw 0.5))
               (cy (* bh 0.5))
               (r (max 1.0 (or (plist-get grad :radius) (* (max bw bh) 0.65)))))
          (cons from (list :radial (list cx cy r) :to to))))
       ((listp (plist-get grad :linear))
        (cons from (list :linear (plist-get grad :linear) :to to)))
       (t
        (let* ((angle (float (or (plist-get grad :angle) 180.0)))
               (rad (* (- angle 90.0) (/ float-pi 180.0)))
               (dx (cos rad))
               (dy (sin rad))
               (cx (* bw 0.5))
               (cy (* bh 0.5))
               (half (+ (* (abs dx) cx) (* (abs dy) cy))))
          (cons from (list :linear (list (- cx (* dx half)) (- cy (* dy half))
                                         (+ cx (* dx half)) (+ cy (* dy half)))
                           :to to))))))))

(defun etaf--gpu-backdrop-scrim (filter)
  "Convert Ebox `:backdrop-filter' FILTER (`(brightness F)') into an RGBA scrim."
  (when (and (consp filter) (numberp (cadr filter)))
    (let ((b (float (cadr filter))))
      (cond
       ((< b 0.999)
        (let ((a (max 0 (min 255 (round (* (- 1.0 (max 0.0 b)) 255.0))))))
          (format "#000000%02x" a)))
       ((> b 1.001)
        (let ((a (max 0 (min 180 (round (* (min 0.7 (- b 1.0)) 255.0))))))
          (format "#ffffff%02x" a)))
       (t nil)))))

(defun etaf--gpu-shadow-spec (shadow)
  "Normalize `:box-shadow' spec SHADOW into `(:x :y :blur :spread :color)'."
  (cond
   ((or (null shadow) (eq shadow 'none)) nil)
   ((keywordp (car-safe shadow))
    (list :x (float (or (plist-get shadow :x) (plist-get shadow :dx) 0.0))
          :y (float (or (plist-get shadow :y) (plist-get shadow :dy) 4.0))
          :blur (float (or (plist-get shadow :blur) 12.0))
          :spread (float (or (plist-get shadow :spread) 0.0))
          :color (etaf--gpu-color (plist-get shadow :color) "#00000066")))
   ((and (listp shadow) (>= (length shadow) 3) (numberp (nth 0 shadow)))
    (list :x (float (nth 0 shadow))
          :y (float (nth 1 shadow))
          :blur (float (nth 2 shadow))
          :spread (float (if (numberp (nth 3 shadow)) (nth 3 shadow) 0.0))
          :color (etaf--gpu-color (or (and (stringp (nth 3 shadow)) (nth 3 shadow))
                                      (nth 4 shadow))
                                  "#00000066")))
   (t nil)))

(defun etaf--gpu-transform-spec (tf)
  "Normalize `:transform' spec TF into `(TX TY SCALE)'."
  (if (not (and (listp tf) tf (keywordp (car-safe tf))))
      '(0.0 0.0 1.0)
    (let* ((tr (plist-get tf :translate))
           (tx (float (or (plist-get tf :tx) (and (consp tr) (nth 0 tr)) 0.0)))
           (ty (float (or (plist-get tf :ty) (and (consp tr) (nth 1 tr)) 0.0)))
           (sc (float (or (plist-get tf :scale) 1.0))))
      (list tx ty (max 0.05 sc)))))

(defun etaf--gpu-color-hex (color fallback)
  "Return COLOR normalized to `#RRGGBB' hex for SVG currentColor, or FALLBACK."
  (let ((c (etaf--gpu-color color fallback)))
    (cond
     ((null c) fallback)
     ((string-prefix-p "#" c) c)
     (t
      (let ((rgb (color-name-to-rgb c)))
        (if rgb
            (apply #'color-rgb-to-hex (append rgb '(2)))
          fallback))))))

(defun etaf--gpu-display-image-spec (disp)
  "Extract `(IMAGE-SPEC . SLICE-SPEC)' from Emacs `display' property DISP."
  (when (consp disp)
    (if (eq (car disp) 'image)
        (cons disp nil)
      (let (img sl)
        (dolist (item disp)
          (cond
           ((eq (car-safe item) 'image) (setq img item))
           ((eq (car-safe item) 'slice) (setq sl item))))
        (when img (cons img sl))))))

(defun etaf--gpu-svg-dims (svg-data)
  "Return `(WIDTH . HEIGHT)' parsed from root `<svg ...>' attributes, or nil."
  (when (and (stringp svg-data)
             (string-match "<svg[^>]*\\bwidth=['\"]\\([0-9.]+\\)['\"][^>]*\\bheight=['\"]\\([0-9.]+\\)['\"]"
                           svg-data))
    (cons (string-to-number (match-string 1 svg-data))
          (string-to-number (match-string 2 svg-data)))))

(defun etaf--gpu-svg-hairline-rect (svg-data)
  "Match single-rect SVG bar (e.g. `etaf-ui-range') and return `(Y H)', or nil."
  (when (and (stringp svg-data)
             (string-match
              "\\`<svg[^>]*><rect\\s-+y=['\"]\\([0-9.]+\\)['\"]\\s-+width=['\"][0-9.]+['\"]\\s-+height=['\"]\\([0-9.]+\\)['\"][^>]*/></svg>\\'"
              svg-data))
    (cons (string-to-number (match-string 1 svg-data))
          (string-to-number (match-string 2 svg-data)))))

(defvar etaf--gpu-rsvg-program nil
  "Cached path to `rsvg-convert', or `absent' when unavailable.")

(defun etaf--gpu-rsvg-program ()
  "Return executable path to `rsvg-convert', or nil."
  (when (null etaf--gpu-rsvg-program)
    (setq etaf--gpu-rsvg-program
          (or (executable-find "rsvg-convert")
              'absent)))
  (and (stringp etaf--gpu-rsvg-program) etaf--gpu-rsvg-program))

(defun etaf--gpu-track-temp-file (state key path)
  "Associate temporary image PATH (cache KEY) with GPU STATE for cleanup."
  (when (and state (stringp path))
    (let ((owned (etaf--gpu-state-temp-files state)))
      (unless (gethash path owned)
        (puthash path t owned)
        (puthash path (1+ (or (gethash path etaf-gpu--temp-file-refs) 0))
                 etaf-gpu--temp-file-refs)
        (when key
          (puthash path key etaf-gpu--temp-file-keys)))))
  path)

(defun etaf--gpu-release-temp-files (state)
  "Release STATE's temporary image files, unlinking any with zero live refs."
  (when state
    (let ((owned (etaf--gpu-state-temp-files state)))
      (maphash
       (lambda (path _v)
         (let ((rem (1- (or (gethash path etaf-gpu--temp-file-refs) 1))))
           (if (> rem 0)
               (puthash path rem etaf-gpu--temp-file-refs)
             (remhash path etaf-gpu--temp-file-refs)
             (when-let* ((key (gethash path etaf-gpu--temp-file-keys)))
               (remhash path etaf-gpu--temp-file-keys)
               (when (equal (gethash key etaf--gpu-data-image-cache) path)
                 (remhash key etaf--gpu-data-image-cache)))
             (when (file-exists-p path)
               (ignore-errors (delete-file path))))))
       owned)
      (clrhash owned))))

(defun etaf--gpu-svg-to-png (svg-data fg-color &optional state)
  "Rasterize SVG-DATA tinted with FG-COLOR to a cached 2x Retina PNG file."
  (when (and (stringp svg-data) (etaf--gpu-rsvg-program))
    (let* ((hex (etaf--gpu-color-hex fg-color "#e2e8f0"))
           (tinted (replace-regexp-in-string "currentColor" hex svg-data t t))
           (key (cons (secure-hash 'sha1 tinted) 'svg-2x))
           (cached (gethash key etaf--gpu-data-image-cache)))
      (if (and cached (file-readable-p cached))
          (etaf--gpu-track-temp-file state key cached)
        (let* ((dir etaf-gpu--image-cache-dir)
               (svg-path (expand-file-name (format "%s.svg" (car key)) dir))
               (png-path (expand-file-name (format "%s.png" (car key)) dir)))
          (make-directory dir t)
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region tinted nil svg-path nil 'silent))
          (let ((status (call-process (etaf--gpu-rsvg-program) nil nil nil
                                      "-z" "2" "-f" "png" "-o" png-path svg-path)))
            (ignore-errors (delete-file svg-path))
            (when (and (eql status 0) (file-readable-p png-path))
              (puthash key png-path etaf--gpu-data-image-cache)
              (etaf--gpu-track-temp-file state key png-path))))))))

(defun etaf--gpu-image-file (src &optional fg-color state)
  "Resolve Ebox `:image-source' SRC to a local file path for GPU decoding."
  (cond
   ((and (stringp src) (file-readable-p src))
    (expand-file-name src))
   ((and (consp src) (eq (car src) 'image))
    (let ((file (plist-get (cdr src) :file))
          (data (plist-get (cdr src) :data))
          (type (plist-get (cdr src) :type)))
      (cond
       ((and (eq type 'svg) (stringp data))
        (etaf--gpu-svg-to-png data fg-color state))
       ((and (eq type 'svg) (stringp file) (file-readable-p file))
        (with-temp-buffer
          (insert-file-contents file)
          (etaf--gpu-svg-to-png (buffer-string) fg-color state)))
       ((and (stringp file) (file-readable-p file))
        (expand-file-name file))
       ((stringp data)
        (let* ((key (cons (secure-hash 'sha1 data) type))
               (cached (gethash key etaf--gpu-data-image-cache)))
          (if (and cached (file-readable-p cached))
              (etaf--gpu-track-temp-file state key cached)
            (let* ((ext (if (symbolp type) (symbol-name type) "img"))
                   (dir etaf-gpu--image-cache-dir)
                   (path (expand-file-name (format "%s.%s" (car key) ext) dir)))
              (make-directory dir t)
              (let ((coding-system-for-write 'no-conversion))
                (write-region data nil path nil 'silent))
              (puthash key path etaf--gpu-data-image-cache)
              (etaf--gpu-track-temp-file state key path)))))
       (t nil))))
   (t nil)))

;;;; Scene ID Allocation & Emitter

(defsubst etaf--gpu-node-gid (id) (logior (ash id 4) 1))
(defsubst etaf--gpu-content-gid (id) (logior (ash id 4) 2))
(defsubst etaf--gpu-run-gid (nid idx)
  (logior #x40000000 (ash (logand nid #xfffff) 10) (logand idx #x3ff)))
(defsubst etaf--gpu-shadow-id (id) (logior (ash id 4) 4))
(defsubst etaf--gpu-bg-id (id) (logior (ash id 4) 5))
(defsubst etaf--gpu-border-id (id side) (logior (ash id 4) (+ 6 side)))
(defsubst etaf--gpu-img-id (id) (logior (ash id 4) 10))
(defsubst etaf--gpu-para-item-id (pid idx)
  (logior etaf--gpu-para-id-base (ash (logand pid #xfffff) 10) (logand idx #x3ff)))

(defun etaf--gpu-emit-group (state ops-cell gid parent z vis tx ty sc opac clip)
  "Emit `:group' op for GID into OPS-CELL only if its parameters changed."
  (let ((sig (list parent z (and vis t) (float tx) (float ty)
                   (float sc) (float opac) clip))
        (cache (etaf--gpu-state-group-cache state))
        (vg (etaf--gpu-state-visited-groups state)))
    (puthash gid t (etaf--gpu-state-live-groups state))
    (when vg (puthash gid t vg))
    (unless (equal sig (gethash gid cache))
      (puthash gid sig cache)
      (push (list :group gid
                  :parent parent :z z :visible vis
                  :tx (float tx) :ty (float ty)
                  :scale (float sc) :opacity (float opac)
                  :clip clip)
            (car ops-cell)))))

(defun etaf--gpu-emit-item (state ops-cell id op)
  "Emit scene item OP for ID into OPS-CELL only if its payload changed."
  (let ((cache (etaf--gpu-state-item-cache state))
        (vi (etaf--gpu-state-visited-items state)))
    (puthash id t (etaf--gpu-state-live-items state))
    (when vi (puthash id t vi))
    (unless (equal op (gethash id cache))
      (puthash id op cache)
      (push op (car ops-cell)))))

(defun etaf--gpu-remove-item (state ops-cell id)
  "Remove live scene item ID from STATE and emit `:remove' into OPS-CELL."
  (when (gethash id (etaf--gpu-state-live-items state))
    (remhash id (etaf--gpu-state-live-items state))
    (remhash id (etaf--gpu-state-item-cache state))
    (push (list :remove id) (car ops-cell))))

(defun etaf--gpu-remove-group (state ops-cell gid)
  "Remove live scene group GID from STATE and emit `:remove-group' into OPS-CELL."
  (when (gethash gid (etaf--gpu-state-live-groups state))
    (remhash gid (etaf--gpu-state-live-groups state))
    (remhash gid (etaf--gpu-state-group-cache state))
    (push (list :remove-group gid) (car ops-cell))))

(defun etaf--gpu-lines-equal-p (a b)
  "Return non-nil when line vectors A and B match text and text properties."
  (and (vectorp a) (vectorp b)
       (= (length a) (length b))
       (let ((ok t) (i 0) (n (length a)))
         (while (and ok (< i n))
           (unless (equal-including-properties (aref a i) (aref b i))
             (setq ok nil))
           (setq i (1+ i)))
         ok)))

(defun etaf--gpu-copy-lines (lines)
  "Return a defensive snapshot vector of LINES preserving text properties."
  (if (vectorp lines)
      (let* ((n (length lines))
             (out (make-vector n nil)))
        (dotimes (i n)
          (let ((s (aref lines i)))
            (aset out i (if (stringp s) (copy-sequence s) s))))
        out)
    []))

(defun etaf--gpu-retire-para (state ops-cell pid)
  "Remove all live scene items owned by paragraph PID."
  (dolist (iid (gethash pid (etaf--gpu-state-para-items state)))
    (etaf--gpu-remove-item state ops-cell iid))
  (remhash pid (etaf--gpu-state-para-items state))
  (remhash pid (etaf--gpu-state-para-cache state)))

(defun etaf--gpu-retire-subtree (state ops-cell nid)
  "Remove all live items, groups, and descendants owned by node NID."
  (dolist (sub (gethash nid (etaf--gpu-state-node-subs state)))
    (if (eq (car sub) 'para)
        (etaf--gpu-retire-para state ops-cell (cdr sub))
      (etaf--gpu-retire-subtree state ops-cell (cdr sub))))
  (remhash nid (etaf--gpu-state-node-subs state))
  (dolist (iid (gethash nid (etaf--gpu-state-node-items state)))
    (etaf--gpu-remove-item state ops-cell iid))
  (remhash nid (etaf--gpu-state-node-items state))
  (dolist (gid (gethash nid (etaf--gpu-state-node-groups state)))
    (etaf--gpu-remove-group state ops-cell gid))
  (remhash nid (etaf--gpu-state-node-groups state))
  (remhash nid (etaf--gpu-state-node-ctx state)))

(defun etaf--gpu-sweep-unvisited (state ops-cell visited-paras)
  "Retire all live items, groups, and metadata not visited in a reconcile pass."
  (let ((vi (etaf--gpu-state-visited-items state))
        (vg (etaf--gpu-state-visited-groups state))
        (dead-items nil)
        (dead-groups nil)
        (dead-nodes nil)
        (dead-paras nil))
    (maphash (lambda (id _v)
               (unless (gethash id vi) (push id dead-items)))
             (etaf--gpu-state-live-items state))
    (maphash (lambda (gid _v)
               (unless (gethash gid vg) (push gid dead-groups)))
             (etaf--gpu-state-live-groups state))
    (dolist (id dead-items)
      (etaf--gpu-remove-item state ops-cell id))
    (dolist (gid dead-groups)
      (etaf--gpu-remove-group state ops-cell gid))
    (maphash (lambda (nid _v)
               (unless (gethash (etaf--gpu-node-gid nid) vg)
                 (push nid dead-nodes)))
             (etaf--gpu-state-node-ctx state))
    (dolist (nid dead-nodes)
      (remhash nid (etaf--gpu-state-node-ctx state))
      (remhash nid (etaf--gpu-state-node-items state))
      (remhash nid (etaf--gpu-state-node-groups state))
      (remhash nid (etaf--gpu-state-node-subs state)))
    (let ((dead-slots nil))
      (maphash (lambda (k _v)
                 (unless (gethash (etaf--gpu-node-gid (car k)) vg)
                   (push k dead-slots)))
               (etaf--gpu-state-para-slot-ids state))
      (dolist (k dead-slots)
        (remhash k (etaf--gpu-state-para-slot-ids state))))
    (maphash (lambda (pid _v)
               (unless (gethash pid visited-paras)
                 (push pid dead-paras)))
             (etaf--gpu-state-para-items state))
    (dolist (pid dead-paras)
      (remhash pid (etaf--gpu-state-para-items state))
      (remhash pid (etaf--gpu-state-para-cache state)))))

(defun etaf--gpu-inline-image-dims (img slice lh)
  "Return `(WIDTH . HEIGHT)' logical pixels for inline display IMG and SLICE."
  (let* ((plist (cdr img))
         (svg-dims (and (eq (plist-get plist :type) 'svg)
                        (etaf--gpu-svg-dims (plist-get plist :data))))
         (iw (float (or (plist-get plist :width) (car svg-dims) lh)))
         (ih (float (or (plist-get plist :height) (cdr svg-dims) lh))))
    (if (and (consp slice) (>= (length slice) 5))
        (let* ((sw (float (nth 3 slice)))
               (sh (float (nth 4 slice)))
               (w (if (> sw 1.0) sw (* sw iw)))
               (h (if (> sh 1.0) sh (* sh ih))))
          (cons (max 1.0 w) (max 1.0 h)))
      (cons (max 1.0 iw) (max 1.0 ih)))))

(defun etaf--gpu-para-slot-id (state nid para-idx)
  "Return stable integer paragraph ID for owning node NID and slot PARA-IDX."
  (let* ((key (cons nid para-idx))
         (tbl (etaf--gpu-state-para-slot-ids state)))
    (or (gethash key tbl)
        (puthash key (cl-incf (etaf--gpu-state-para-slot-seq state)) tbl))))

(defun etaf--gpu-emit-para (state ops-cell para pid parent-gid lh default-fg container-bg
                                  &optional visited-paras)
  "Emit GPU `:text', inline SVG/images, and input caret/region ops for PARA."
  (let* ((px (float (or (plist-get para :x) 0)))
         (py (float (or (plist-get para :y) 0)))
         (para-w (float (or (plist-get para :w) 0)))
         (lines (plist-get para :lines))
         (nlines (if (vectorp lines) (length lines) 0))
         (in-st (plist-get para :input-state))
         (in-caret (and in-st (plist-get in-st :caret)))
         (in-region (and in-st (plist-get in-st :region)))
         (in-preedit (and in-st (plist-get in-st :preedit)))
         (base-sz (etaf--gpu-state-base-font-size state))
         (base-asc (etaf--gpu-state-base-ascent state))
         (caret-col (or (etaf--gpu-state-caret-color state) default-fg))
         (region-col (or (etaf--gpu-state-region-color state) "#38bdf855"))
         (para-sig (list parent-gid px py para-w lh default-fg container-bg
                         base-sz base-asc
                         (etaf--gpu-state-base-font-family state)
                         (etaf--gpu-state-base-cjk-family state)
                         caret-col region-col in-st))
         (cached (gethash pid (etaf--gpu-state-para-cache state)))
         (old-items (gethash pid (etaf--gpu-state-para-items state))))
    (when visited-paras (puthash pid t visited-paras))
    (if (and cached
             (equal para-sig (car cached))
             (etaf--gpu-lines-equal-p (or lines []) (cdr cached)))
        ;; O(1) cache hit: mark existing span items live and skip all measurement.
        (progn
          (when-let* ((vi (etaf--gpu-state-visited-items state)))
            (dolist (iid old-items) (puthash iid t vi)))
          pid)
      (let* ((caret-drawn nil)
             (char-off 0)
             (z-bg 3)
             (z-txt 4)
             (z-caret 9)
             (new-items nil)
             (span-idx 0))
        (cl-flet ((alloc-id ()
                    (let ((id (etaf--gpu-para-item-id pid span-idx)))
                      (cl-incf span-idx)
                      (push id new-items)
                      id)))
          (dotimes (li nlines)
            (let* ((str (aref lines li))
                   (len (if (stringp str) (length str) 0))
                   (pos 0)
                   (cx px)
                   (row-y (* (+ py li) lh)))
              (while (< pos len)
                (let* ((next (min (or (next-single-property-change pos 'face str len) len)
                                  (or (next-single-property-change pos 'display str len) len)))
                       (disp (get-text-property pos 'display str))
                       (face (get-text-property pos 'face str))
                       (img-pair (and disp (etaf--gpu-display-image-spec disp))))
                  (cond
                   ((and (consp disp) (eq (car disp) 'space))
                    (let* ((wspec (plist-get (cdr disp) :width))
                           (wpx (cond ((and (consp wspec) (numberp (car wspec)))
                                       (float (car wspec)))
                                      ((numberp wspec) (* (float wspec) base-sz 0.6))
                                      (t 0.0)))
                           (bg (etaf--gpu-color (etaf--gpu-face-attr face :background) nil)))
                      (when (and bg (not (equal bg container-bg)) (> wpx 0.5))
                        (let ((ord span-idx) (id (alloc-id)))
                          (etaf--gpu-emit-item
                           state ops-cell id
                           (list :box id :group parent-gid
                                 :z z-bg :order ord
                                 :x cx :y row-y :w wpx :h lh :fill bg :radius 0.0))))
                      (setq cx (+ cx wpx))))
                   (img-pair
                    (let* ((img (car img-pair))
                           (sl (cdr img-pair))
                           (fg (etaf--gpu-color (etaf--gpu-face-attr face :foreground) default-fg))
                           (dims (etaf--gpu-inline-image-dims img sl lh))
                           (dw (car dims))
                           (dh (cdr dims))
                           (rem-w (if (> para-w 0.0) (max 0.0 (- (+ px para-w) cx)) dw))
                           (draw-w (min dw rem-w))
                           (svg-data (and (eq (plist-get (cdr img) :type) 'svg)
                                          (plist-get (cdr img) :data)))
                           (hairline (and svg-data (etaf--gpu-svg-hairline-rect svg-data))))
                      (when (> draw-w 0.5)
                        (if hairline
                            (let ((ord span-idx) (id (alloc-id)))
                              (etaf--gpu-emit-item
                               state ops-cell id
                               (list :box id :group parent-gid
                                     :z z-txt :order ord
                                     :x cx
                                     :y (+ row-y (float (car hairline)))
                                     :w draw-w
                                     :h (max 1.0 (float (cdr hairline)))
                                     :fill fg
                                     :radius 1.0)))
                          (when-let* ((file (etaf--gpu-image-file img fg state)))
                            (let* ((draw-h (min dh lh))
                                   (vpad (max 0.0 (* 0.5 (- lh draw-h))))
                                   (ord span-idx)
                                   (id (alloc-id)))
                              (etaf--gpu-emit-item
                               state ops-cell id
                               (list :image id :group parent-gid
                                     :z z-txt :order ord
                                     :x cx :y (+ row-y vpad)
                                     :w draw-w :h draw-h
                                     :radius 0.0 :opacity 1.0 :file file))))))
                      (setq cx (+ cx dw))))
                   (t
                    (let* ((sub (substring-no-properties str pos next))
                           (slen (length sub)))
                      (when (> slen 0)
                        (let* ((fg (etaf--gpu-color (etaf--gpu-face-attr face :foreground)
                                                    default-fg))
                               (bg (etaf--gpu-color (etaf--gpu-face-attr face :background)
                                                    nil))
                               (sz (etaf--gpu-face-font-size face base-sz))
                               (fam (etaf--gpu-resolve-font-family state face))
                               (wt (etaf--gpu-face-attr face :weight))
                               (sl (etaf--gpu-face-attr face :slant))
                               (italic (and (memq sl '(italic oblique)) t))
                               (ul (let ((u (etaf--gpu-face-attr face :underline)))
                                     (and u (not (eq u 'unspecified))
                                          (not (and (consp u) (plist-get u :position)))
                                          t)))
                               (st (let ((s (etaf--gpu-face-attr face :strike-through)))
                                     (and s (not (eq s 'unspecified)) t)))
                               (m (egfx-measure-text sub :size sz :font fam
                                                     :weight wt :italic italic))
                               (tw (float (or (plist-get m :width) 0.0)))
                               (th (float (or (plist-get m :height) sz)))
                               (ct-asc (float (or (plist-get m :ascent) (* sz 0.85))))
                               ;; Match Emacs's baseline for base-size glyphs while
                               ;; compensating for the 2-physical-px rasterizer pad.
                               (vpad (if (< (abs (- sz base-sz)) 0.5)
                                         (- base-asc ct-asc 1.0)
                                       (- (* 0.5 (- lh th)) 1.0)))
                               (span-end (+ char-off slen)))
                          (when (and bg (not (equal bg container-bg)) (> tw 0.5))
                            (let ((ord span-idx) (id (alloc-id)))
                              (etaf--gpu-emit-item
                               state ops-cell id
                               (list :box id :group parent-gid
                                     :z z-bg :order ord
                                     :x cx :y row-y :w tw :h lh :fill bg :radius 2.0))))
                          ;; Translucent GPU selection box when input region overlaps span.
                          (when (and in-region
                                     (< (car in-region) span-end)
                                     (> (cdr in-region) char-off))
                            (let* ((a (max 0 (- (car in-region) char-off)))
                                   (b (min slen (- (cdr in-region) char-off)))
                                   (x0 (if (zerop a) cx
                                         (+ cx (float (or (plist-get
                                                           (egfx-measure-text
                                                            (substring sub 0 a)
                                                            :size sz :font fam
                                                            :weight wt :italic italic)
                                                           :width)
                                                          0.0)))))
                                   (x1 (+ cx (float (or (plist-get
                                                         (egfx-measure-text
                                                          (substring sub 0 b)
                                                          :size sz :font fam
                                                          :weight wt :italic italic)
                                                         :width)
                                                        tw)))))
                              (when (> (- x1 x0) 0.5)
                                (let ((ord span-idx) (id (alloc-id)))
                                  (etaf--gpu-emit-item
                                   state ops-cell id
                                   (list :box id :group parent-gid
                                         :z z-bg :order ord
                                         :x x0 :y row-y :w (- x1 x0) :h lh
                                         :fill region-col :radius 2.0))))))
                          ;; IME preedit underline highlight.
                          (when (and in-preedit
                                     (< (car in-preedit) span-end)
                                     (> (cdr in-preedit) char-off))
                            (let* ((a (max 0 (- (car in-preedit) char-off)))
                                   (b (min slen (- (cdr in-preedit) char-off)))
                                   (x0 (if (zerop a) cx
                                         (+ cx (float (or (plist-get
                                                           (egfx-measure-text
                                                            (substring sub 0 a)
                                                            :size sz :font fam
                                                            :weight wt :italic italic)
                                                           :width)
                                                          0.0)))))
                                   (x1 (+ cx (float (or (plist-get
                                                         (egfx-measure-text
                                                          (substring sub 0 b)
                                                          :size sz :font fam
                                                          :weight wt :italic italic)
                                                         :width)
                                                        tw)))))
                              (when (> (- x1 x0) 0.5)
                                (let ((ord span-idx) (id (alloc-id)))
                                  (etaf--gpu-emit-item
                                   state ops-cell id
                                   (list :box id :group parent-gid
                                         :z z-caret :order ord
                                         :x x0 :y (max 0.0 (- (+ row-y lh) 2.0))
                                         :w (- x1 x0) :h 1.5
                                         :fill "#fbbf24"))))))
                          (unless (string-blank-p sub)
                            (let ((ord span-idx) (id (alloc-id)))
                              (etaf--gpu-emit-item
                               state ops-cell id
                               (list :text id :group parent-gid
                                     :z z-txt :order ord
                                     :x (- cx 1.0) :y (+ row-y vpad)
                                     :text sub :size sz :font fam
                                     :weight wt :italic italic
                                     :underline ul :strike st
                                     :color fg))))
                          ;; Native 2px GPU input caret matching Emacs's cursor color.
                          (when (and in-caret (not caret-drawn)
                                     (>= in-caret char-off)
                                     (<= in-caret span-end))
                            (let* ((rel (- in-caret char-off))
                                   (caret-x (if (zerop rel) cx
                                              (+ cx (float (or (plist-get
                                                                (egfx-measure-text
                                                                 (substring sub 0 rel)
                                                                 :size sz :font fam
                                                                 :weight wt :italic italic)
                                                                :width)
                                                               tw)))))
                                   (ord span-idx)
                                   (id (alloc-id)))
                              (setq caret-drawn t)
                              (etaf--gpu-emit-item
                               state ops-cell id
                               (list :box id :group parent-gid
                                     :z z-caret :order ord
                                     :x caret-x :y (+ row-y 1.0)
                                     :w 2.0 :h (max 4.0 (- lh 2.0))
                                     :fill caret-col
                                     :radius 1.0))))
                          (setq cx (+ cx tw)
                                char-off span-end))))))
                  (setq pos next)))))
          ;; Empty input box caret fallback.
          (when (and in-caret (not caret-drawn))
            (let ((ord span-idx) (id (alloc-id)))
              (etaf--gpu-emit-item
               state ops-cell id
               (list :box id :group parent-gid
                     :z z-caret :order ord
                     :x px :y (+ (* py lh) 1.0)
                     :w 2.0 :h (max 4.0 (- lh 2.0))
                     :fill caret-col
                     :radius 1.0)))))
        ;; Retire any old spans from this paragraph that disappeared (incremental mode).
        (unless (etaf--gpu-state-visited-items state)
          (dolist (old-id old-items)
            (unless (memq old-id new-items)
              (etaf--gpu-remove-item state ops-cell old-id))))
        (puthash pid new-items (etaf--gpu-state-para-items state))
        (puthash pid (cons para-sig (etaf--gpu-copy-lines lines))
                 (etaf--gpu-state-para-cache state))
        pid))))

(defun etaf--gpu-emit-node (state ops-cell node parent-gid lh overlay-p
                                  &optional parent-radius sibling-idx visited-paras)
  "Emit native GPU groups and items for Ebox NODE and its subtree."
  (let ((info (ebox-paint-node-info node (etaf--gpu-state-buffer state))))
    (when info
      (let* ((nid (plist-get info :id))
             (ngid (etaf--gpu-node-gid nid))
             (sidx (or sibling-idx 0))
             (hidden (plist-get info :hidden))
             (x (float (or (plist-get info :x) 0)))
             (y (float (or (plist-get info :y) 0)))
             (ml (float (or (plist-get info :ml) 0)))
             (mt (float (or (plist-get info :mt) 0)))
             (bl (float (or (plist-get info :bl) 0)))
             (br (float (or (plist-get info :br) 0)))
             (btop (float (or (plist-get info :btop) 0)))
             (bbot (float (or (plist-get info :bbot) 0)))
             (pl (float (or (plist-get info :pl) 0)))
             (pt (float (or (plist-get info :pt) 0)))
             (bw (float (or (plist-get info :bw) 0)))
             (bh-lines (or (plist-get info :bh) 0))
             (bh (* (float bh-lines) lh))
             (cw (float (or (plist-get info :cw) 0)))
             (vh-lines (or (plist-get info :vh) 0))
             (ch-lines (or (plist-get info :ch) 0))
             (vh (* (float vh-lines) lh))
             (scroll-lines (or (plist-get info :scroll) 0))
             (scroll (* (float scroll-lines) lh))
             (overflow (plist-get info :overflow))
             (rad (float (or (plist-get info :border-radius) 0)))
             (opac (float (or (plist-get info :opacity) 1.0)))
             (z-idx (or (plist-get info :z-index) 0))
             (tf (etaf--gpu-transform-spec (plist-get info :transform)))
             (tx (+ x ml (nth 0 tf)))
             (ty (+ (* (+ y mt) lh) (nth 1 tf)))
             (sc (nth 2 tf))
             ;; Accumulate tree depth hierarchically in group z so items stay
             ;; depth-independent and cache cleanly across root wrap/unwrap.
             (z-off (if overlay-p
                        (+ (* z-idx 10000) 1000 (* sidx 20))
                      (+ (* z-idx 10000) 10)))
             (old-items (gethash nid (etaf--gpu-state-node-items state)))
             (old-groups (gethash nid (etaf--gpu-state-node-groups state)))
             (old-subs (gethash nid (etaf--gpu-state-node-subs state)))
             (new-items nil)
             (new-groups (list ngid))
             (new-subs nil)
             (own-bg (or (etaf--gpu-color (plist-get info :bg) nil)
                         (etaf--gpu-backdrop-scrim (plist-get info :backdrop-filter))))
             (grad (etaf--gpu-gradient-spec (plist-get info :background-gradient) bw bh))
             (shadow (etaf--gpu-shadow-spec (plist-get info :box-shadow)))
             (bc (plist-get info :border-colors))
             (btc (and (> btop 0) (etaf--gpu-color (plist-get bc :top)
                                                   (etaf--gpu-state-base-fg state))))
             (brc (and (> br 0) (etaf--gpu-color (plist-get bc :right)
                                                 (etaf--gpu-state-base-fg state))))
             (bbc (and (> bbot 0) (etaf--gpu-color (plist-get bc :bottom)
                                                   (etaf--gpu-state-base-fg state))))
             (blc (and (> bl 0) (etaf--gpu-color (plist-get bc :left)
                                                 (etaf--gpu-state-base-fg state))))
             (uniform-border
              (and btc brc bbc blc
                   (equal btc brc) (equal btc bbc) (equal btc blc)
                   (= bl br) (= bl btop) (= bl bbot)))
             (default-fg (etaf--gpu-color (plist-get info :color)
                                          (etaf--gpu-state-base-fg state)))
             (container-bg (or own-bg (etaf--gpu-color (plist-get info :inherited-bg) nil))))
        (puthash nid (list :parent-gid parent-gid
                           :overlay-p overlay-p :parent-radius parent-radius
                           :sibling-idx sidx
                           :scroll scroll-lines
                           :geo-sig (list x y bw bh-lines cw vh-lines ch-lines
                                          bl br btop bbot pl pt overflow
                                          own-bg grad shadow rad opac tf
                                          (plist-get info :focused)
                                          (plist-get info :hovered)
                                          (plist-get info :image-source)
                                          (length (plist-get info :items))))
                 (etaf--gpu-state-node-ctx state))
        ;; 1. Node transform/opacity/visibility group
        (etaf--gpu-emit-group state ops-cell ngid parent-gid z-off
                              (not hidden) tx ty sc opac nil)
        ;; 2. Box shadow
        (when (and shadow (> bw 0.5) (> bh 0.5) (not hidden))
          (let ((sid (etaf--gpu-shadow-id nid)))
            (push sid new-items)
            (etaf--gpu-emit-item
             state ops-cell sid
             (list :shadow sid :group ngid :z 0 :order 0
                   :x (plist-get shadow :x) :y (plist-get shadow :y)
                   :w bw :h bh :radius rad
                   :blur (plist-get shadow :blur)
                   :spread (plist-get shadow :spread)
                   :color (plist-get shadow :color)))))
        ;; 3. Background fill / gradient + uniform border
        (when (and (> bw 0.5) (> bh 0.5) (not hidden)
                   (or own-bg grad uniform-border))
          (let* ((bid (etaf--gpu-bg-id nid))
                 (fill (if grad (car grad) own-bg))
                 (op (list :box bid :group ngid :z 1 :order 1
                           :x 0.0 :y 0.0 :w bw :h bh :radius rad)))
            (when fill (setq op (append op (list :fill fill))))
            (when grad (setq op (append op (list :gradient (cdr grad)))))
            (when uniform-border
              (setq op (append op (list :stroke btc :line-width (max 1.0 bl)))))
            (push bid new-items)
            (etaf--gpu-emit-item state ops-cell bid op)))
        ;; 4. Non-uniform side borders (accent bars, dividers)
        (when (and (> bw 0.5) (> bh 0.5) (not hidden) (not uniform-border))
          (when btc
            (let ((id (etaf--gpu-border-id nid 0)))
              (push id new-items)
              (etaf--gpu-emit-item
               state ops-cell id
               (list :box id :group ngid :z 2 :order 0
                     :x 0.0 :y 0.0 :w bw :h btop :fill btc))))
          (when bbc
            (let ((id (etaf--gpu-border-id nid 1)))
              (push id new-items)
              (etaf--gpu-emit-item
               state ops-cell id
               (list :box id :group ngid :z 2 :order 1
                     :x 0.0 :y (max 0.0 (- bh bbot)) :w bw :h bbot :fill bbc))))
          (when blc
            (let ((id (etaf--gpu-border-id nid 2)))
              (push id new-items)
              (etaf--gpu-emit-item
               state ops-cell id
               (list :box id :group ngid :z 2 :order 2
                     :x 0.0 :y 0.0 :w bl :h bh :fill blc))))
          (when brc
            (let ((id (etaf--gpu-border-id nid 3)))
              (push id new-items)
              (etaf--gpu-emit-item
               state ops-cell id
               (list :box id :group ngid :z 2 :order 3
                     :x (max 0.0 (- bw br)) :y 0.0 :w br :h bh :fill brc)))))
        ;; 5. Native Retina image (bypasses Ebox 1-row SVG slice hack)
        (when (and (eq (plist-get info :tag) 'image) (not hidden))
          (when-let* ((file (etaf--gpu-image-file (plist-get info :image-source) nil state)))
            (let* ((iid (etaf--gpu-img-id nid))
                   (irad (if (> rad 0.0) rad (or parent-radius 0.0))))
              (push iid new-items)
              (etaf--gpu-emit-item
               state ops-cell iid
               (list :image iid :group ngid :z 2 :order 4
                     :x (+ bl pl) :y (* pt lh) :w cw :h vh
                     :radius irad :opacity 1.0 :file file)))))
        ;; 6. Content group, stacked ebox-run transform groups, items & paragraphs
        ;; Note: keyboard focus styling is owned by ECSS `&:focus' rules and
        ;; component borders (matching the buffer text renderer 1:1).
        (let ((items (plist-get info :items))
              (runs (plist-get info :runs))
              (overlays (plist-get info :overlays)))
          (when (or items runs)
            (let* ((cgid (etaf--gpu-content-gid nid))
                   ;; Ebox defaults `:overflow' to `scroll'; only clip when
                   ;; content actually overflows vertically, scrolls, or
                   ;; explicitly clips with `hidden'.
                   (clipping (and (memq overflow '(hidden scroll auto))
                                  (or (> ch-lines vh-lines)
                                      (> scroll-lines 0)
                                      (eq overflow 'hidden))))
                   (clip-rect (and clipping (> cw 0.0) (> vh 0.0)
                                   (list (+ bl pl) (* pt lh) cw vh))))
              (push cgid new-groups)
              (etaf--gpu-emit-group state ops-cell cgid ngid 0 t
                                    (+ bl pl) (- (* pt lh) scroll)
                                    1.0 1.0 clip-rect)
              ;; Emit O(sqrt N) stacked run groups with stable (nid, index) IDs
              (let ((run-map nil)
                    (ridx 0))
                (dolist (run runs)
                  (let ((rgid (etaf--gpu-run-gid nid ridx))
                        (rdy (* (float (cdr run)) lh)))
                    (push (cons (car run) rgid) run-map)
                    (push rgid new-groups)
                    (etaf--gpu-emit-group state ops-cell rgid cgid 0 t
                                          0.0 rdy 1.0 1.0 nil)
                    (setq ridx (1+ ridx))))
                ;; Emit children & paragraphs
                (let ((child-rad (and clipping (> rad 0.0) rad))
                      (para-idx 0))
                  (dolist (item items)
                    (cond
                     ((and (consp item) (eq (plist-get item :kind) 'para))
                      (let* ((prid (plist-get item :run-id))
                             (pgid (or (and prid (cdr (assq prid run-map))) cgid))
                             (slot-pid (etaf--gpu-para-slot-id state nid para-idx))
                             (pid (etaf--gpu-emit-para
                                   state ops-cell item slot-pid pgid lh
                                   default-fg container-bg visited-paras)))
                        (setq para-idx (1+ para-idx))
                        (push (cons 'para pid) new-subs)))
                     (t
                      (let* ((cinfo (ebox-paint-node-info
                                     item (etaf--gpu-state-buffer state)))
                             (crid (and cinfo (plist-get cinfo :run-id)))
                             (pgid (or (and crid (cdr (assq crid run-map))) cgid))
                             (cid (etaf--gpu-emit-node
                                   state ops-cell item pgid lh nil child-rad 0
                                   visited-paras)))
                        (when cid
                          (push (cons 'node cid) new-subs))))))))))
          ;; 8. Hosted overlays (z-sorted, parented directly to host border-box)
          (let ((ov-idx 0))
            (dolist (ov overlays)
              (let ((oid (etaf--gpu-emit-node
                          state ops-cell ov ngid lh t nil ov-idx visited-paras)))
                (when oid
                  (push (cons 'node oid) new-subs)))
              (setq ov-idx (1+ ov-idx)))))
        ;; 9. Local diff & prune in incremental mode (reconcile sweeps globally).
        (unless (etaf--gpu-state-visited-items state)
          (dolist (old-id old-items)
            (unless (memq old-id new-items)
              (etaf--gpu-remove-item state ops-cell old-id)))
          (dolist (old-gid old-groups)
            (unless (memq old-gid new-groups)
              (etaf--gpu-remove-group state ops-cell old-gid)))
          (dolist (old-sub old-subs)
            (unless (member old-sub new-subs)
              (if (eq (car old-sub) 'para)
                  (etaf--gpu-retire-para state ops-cell (cdr old-sub))
                (etaf--gpu-retire-subtree state ops-cell (cdr old-sub))))))
        (puthash nid new-items (etaf--gpu-state-node-items state))
        (puthash nid new-groups (etaf--gpu-state-node-groups state))
        (puthash nid new-subs (etaf--gpu-state-node-subs state))
        nid))))

;;;; Flush Synchronization

(defun etaf--gpu-resolve-root-bg (state rinfo)
  "Resolve stable canvas background color for root RINFO in STATE."
  (or (etaf--gpu-color (and rinfo (plist-get rinfo :bg)) nil)
      (etaf--gpu-color (and rinfo (plist-get rinfo :inherited-bg)) nil)
      (let ((first-child (car-safe (and rinfo (plist-get rinfo :items)))))
        (when (and first-child
                   (not (and (consp first-child)
                             (eq (plist-get first-child :kind) 'para))))
          (when-let* ((cinfo (ebox-paint-node-info
                              first-child
                              (etaf--gpu-state-buffer state))))
            (etaf--gpu-color (plist-get cinfo :bg) nil))))
      (etaf--gpu-state-base-bg state)))

(defun etaf--gpu-minimal-dirty-roots (dirty-nodes)
  "Filter DIRTY-NODES keeping only nodes with no ancestor in DIRTY-NODES."
  (let ((set (make-hash-table :test #'eq))
        (roots nil))
    (dolist (n dirty-nodes) (puthash n t set))
    (dolist (n dirty-nodes)
      (let ((anc (ebox-node-parent n))
            (covered nil))
        (while (and anc (not covered))
          (when (gethash anc set) (setq covered t))
          (setq anc (ebox-node-parent anc)))
        (unless covered (push n roots))))
    (nreverse roots)))

(defun etaf--gpu-clamp-scroll (state)
  "Clamp STATE's root document scroll-y to available overflow range."
  (let* ((cv (etaf--gpu-state-canvas state))
         (sz (and cv (egfx-live-p cv) (egfx-canvas-size cv)))
         (win-h (float (or (cdr sz) 0)))
         (max-scroll (max 0.0 (- (etaf--gpu-state-doc-height state) win-h)))
         (cur (etaf--gpu-state-scroll-y state))
         (clamped (max 0.0 (min cur max-scroll))))
    (setf (etaf--gpu-state-scroll-y state) clamped)
    clamped))

(defun etaf--gpu-on-flush (state _buffer root report)
  "Exclusive Ebox `:on-flush' callback pushing incremental deltas to EGFX."
  (let ((cv (etaf--gpu-state-canvas state)))
    (when (and cv (egfx-live-p cv))
      (etaf--gpu-sync-base-metrics state)
      (let* ((metrics (plist-get report :metrics))
             (lh (float (max 1 (or (plist-get metrics :line-height) 18))))
             (fresh (plist-get report :fresh))
             (dirty (plist-get report :dirty))
             (rinfo (ebox-paint-node-info root (etaf--gpu-state-buffer state)))
             (doc-h (* (float (or (plist-get rinfo :h) 0)) lh))
             (ops-cell (list nil)))
        (setf (etaf--gpu-state-line-height state) lh
              (etaf--gpu-state-doc-height state) doc-h)
        ;; Sync canvas background from root surface color (stable across wrapper swaps)
        (let ((bg (etaf--gpu-resolve-root-bg state rinfo)))
          (unless (equal bg (etaf--gpu-state-last-bg state))
            (setf (etaf--gpu-state-last-bg state) bg)
            (push (list :bg bg) (car ops-cell))
            (egfx-configure cv :background bg)))
        ;; Ensure root document camera group exists and stays clamped
        (let ((sy (etaf--gpu-clamp-scroll state)))
          (etaf--gpu-emit-group state ops-cell etaf--gpu-root-group-id 0 0 t
                                0.0 (- sy) 1.0 1.0 nil))
        ;; Choose incremental, live-scene reconcile, or initial full walk
        (let* ((has-live-scene (> (hash-table-count (etaf--gpu-state-live-groups state)) 1))
               (can-incr
                (and (not fresh)
                     dirty
                     (not (memq root dirty))
                     (> (hash-table-count (etaf--gpu-state-node-ctx state)) 0)))
               (dirty-roots (and can-incr (etaf--gpu-minimal-dirty-roots dirty)))
               (all-known
                (and dirty-roots
                     (cl-every
                      (lambda (n)
                        (let ((ni (ebox-paint-node-info n (etaf--gpu-state-buffer state))))
                          (and ni (gethash (plist-get ni :id)
                                           (etaf--gpu-state-node-ctx state)))))
                      dirty-roots))))
          (cond
           (all-known
            (setf (etaf--gpu-state-last-mode state) 'incremental)
            (dolist (dn dirty-roots)
              (let* ((ni (ebox-paint-node-info dn (etaf--gpu-state-buffer state)))
                     (nid (plist-get ni :id))
                     (ctx (gethash nid (etaf--gpu-state-node-ctx state)))
                     (new-scroll (or (plist-get ni :scroll) 0))
                     (scroll-only
                      (and (= (length dirty) 1)
                           (/= new-scroll (or (plist-get ctx :scroll) 0))
                           (let* ((cgid (etaf--gpu-content-gid nid))
                                  (old-g (gethash cgid (etaf--gpu-state-group-cache state))))
                             (and old-g
                                  (equal (plist-get ctx :geo-sig)
                                         (list (float (or (plist-get ni :x) 0))
                                               (float (or (plist-get ni :y) 0))
                                               (float (or (plist-get ni :bw) 0))
                                               (or (plist-get ni :bh) 0)
                                               (float (or (plist-get ni :cw) 0))
                                               (or (plist-get ni :vh) 0)
                                               (or (plist-get ni :ch) 0)
                                               (float (or (plist-get ni :bl) 0))
                                               (float (or (plist-get ni :br) 0))
                                               (float (or (plist-get ni :btop) 0))
                                               (float (or (plist-get ni :bbot) 0))
                                               (float (or (plist-get ni :pl) 0))
                                               (float (or (plist-get ni :pt) 0))
                                               (plist-get ni :overflow)
                                               (or (etaf--gpu-color (plist-get ni :bg) nil)
                                                   (etaf--gpu-backdrop-scrim
                                                    (plist-get ni :backdrop-filter)))
                                               (etaf--gpu-gradient-spec
                                                (plist-get ni :background-gradient)
                                                (float (or (plist-get ni :bw) 0))
                                                (* (float (or (plist-get ni :bh) 0)) lh))
                                               (etaf--gpu-shadow-spec (plist-get ni :box-shadow))
                                               (float (or (plist-get ni :border-radius) 0))
                                               (float (or (plist-get ni :opacity) 1.0))
                                               (etaf--gpu-transform-spec (plist-get ni :transform))
                                               (plist-get ni :focused)
                                               (plist-get ni :hovered)
                                               (plist-get ni :image-source)
                                               (length (plist-get ni :items)))))))))
                (if scroll-only
                    ;; O(1) 1-op GPU scroll: update only container content group's ty!
                    (let* ((cgid (etaf--gpu-content-gid nid))
                           (ngid (etaf--gpu-node-gid nid))
                           (bl (float (or (plist-get ni :bl) 0)))
                           (pl (float (or (plist-get ni :pl) 0)))
                           (pt (float (or (plist-get ni :pt) 0)))
                           (cw (float (or (plist-get ni :cw) 0)))
                           (vh (* (float (or (plist-get ni :vh) 0)) lh))
                           (clip-rect (and (> cw 0.0) (> vh 0.0)
                                           (list (+ bl pl) (* pt lh) cw vh))))
                      (plist-put ctx :scroll new-scroll)
                      (etaf--gpu-emit-group state ops-cell cgid ngid 0 t
                                            (+ bl pl) (- (* pt lh) (* (float new-scroll) lh))
                                            1.0 1.0 clip-rect))
                  (etaf--gpu-emit-node
                   state ops-cell dn
                   (plist-get ctx :parent-gid)
                   lh
                   (plist-get ctx :overlay-p)
                   (plist-get ctx :parent-radius)
                   (plist-get ctx :sibling-idx))))))
           (has-live-scene
            ;; Reconcile live GPU scene without `:clear': unchanged items and
            ;; paragraphs hit cache, emitting only deltas (e.g. modal open/close).
            (setf (etaf--gpu-state-last-mode state) 'reconcile)
            (let ((vi (make-hash-table :test #'eql))
                  (vg (make-hash-table :test #'eql))
                  (vp (make-hash-table :test #'eql)))
              (puthash etaf--gpu-root-group-id t vg)
              (setf (etaf--gpu-state-visited-items state) vi
                    (etaf--gpu-state-visited-groups state) vg)
              (unwind-protect
                  (progn
                    (etaf--gpu-emit-node
                     state ops-cell root etaf--gpu-root-group-id lh nil nil 0 vp)
                    (etaf--gpu-sweep-unvisited state ops-cell vp))
                (setf (etaf--gpu-state-visited-items state) nil
                      (etaf--gpu-state-visited-groups state) nil))))
           (t
            (setf (etaf--gpu-state-last-mode state) 'full)
            (clrhash (etaf--gpu-state-live-items state))
            (clrhash (etaf--gpu-state-live-groups state))
            (clrhash (etaf--gpu-state-node-items state))
            (clrhash (etaf--gpu-state-node-groups state))
            (clrhash (etaf--gpu-state-node-subs state))
            (clrhash (etaf--gpu-state-node-ctx state))
            (clrhash (etaf--gpu-state-para-items state))
            (clrhash (etaf--gpu-state-para-cache state))
            (clrhash (etaf--gpu-state-para-slot-ids state))
            (setf (etaf--gpu-state-para-slot-seq state) 0)
            (clrhash (etaf--gpu-state-item-cache state))
            (clrhash (etaf--gpu-state-group-cache state))
            (push (list :clear) (car ops-cell))
            (push (list :bg (etaf--gpu-state-last-bg state)) (car ops-cell))
            (etaf--gpu-emit-group state ops-cell etaf--gpu-root-group-id 0 0 t
                                  0.0 (- (etaf--gpu-state-scroll-y state))
                                  1.0 1.0 nil)
            (etaf--gpu-emit-node
             state ops-cell root etaf--gpu-root-group-id lh nil nil 0))))
        (let ((ops (nreverse (car ops-cell))))
          (cl-incf (etaf--gpu-state-flush-count state))
          (setf (etaf--gpu-state-last-op-count state) (length ops))
          (when ops
            (egfx-scene-apply cv ops)))))))

;;;; Pointer Event Routing (Click, Hover, Cursor, Wheel, Cross-Split Focus)

(defun etaf--gpu-find-drag-ref (runtime node)
  "Walk upward from NODE in RUNTIME for the nearest Host ref with a `:on-drag'."
  (let ((cur node) found)
    (while (and cur (not found))
      (let ((ref (etaf-runtime-node-host-ref runtime cur)))
        (if (and ref (cdr (assq 'drag (etaf-runtime-handler-for runtime ref))))
            (setq found ref)
          (setq cur (ebox-node-parent cur)))))
    found))

(defun etaf--gpu-handle-click (state ev)
  "Handle native EGFX click event EV on STATE's buffer."
  (let ((buf (etaf--gpu-state-buffer state)))
    (when (buffer-live-p buf)
      ;; Activate inactive split window so keyboard focus follows mouse click.
      (let ((win (etaf--gpu-display-window buf)))
        (when (and win (not (eq win (selected-window))))
          (select-window win))
        (let* ((x (float (or (plist-get ev :x) 0.0)))
               (y (+ (float (or (plist-get ev :y) 0.0))
                     (etaf--gpu-state-scroll-y state)))
               (rt (etaf-runtime-for-buffer buf))
               (hit (ebox-node-at-pixel buf x y))
               (drag-ref (and rt (etaf-runtime-mounted-p rt) hit
                              (etaf--gpu-find-drag-ref rt hit))))
          (if drag-ref
              (with-current-buffer buf
                (etaf-dispatch-event
                 rt drag-ref 'drag
                 (list :phase 'end :buffer buf :window win :host-ref drag-ref
                       :start (cons x y) :position (cons x y) :delta '(0.0 . 0.0))
                 t))
            (ebox-pointer-activate buf x y)))))))

(defun etaf--gpu-handle-drag (state ev)
  "Handle native EGFX drag event EV on STATE's buffer (sliders & ranges)."
  (let ((buf (etaf--gpu-state-buffer state)))
    (when (buffer-live-p buf)
      (let* ((win (etaf--gpu-display-window buf))
             (rt (etaf-runtime-for-buffer buf))
             (ty (plist-get ev :type))
             (x (float (or (plist-get ev :x) 0.0)))
             (y (+ (float (or (plist-get ev :y) 0.0))
                   (etaf--gpu-state-scroll-y state))))
        (when (and rt (etaf-runtime-mounted-p rt))
          (pcase ty
            ('drag-start
             (when (and win (not (eq win (selected-window))))
               (select-window win))
             (let* ((hit (ebox-node-at-pixel buf x y))
                    (ref (and hit (etaf--gpu-find-drag-ref rt hit))))
               (setf (etaf--gpu-state-drag-ref state) ref
                     (etaf--gpu-state-drag-start-x state) x
                     (etaf--gpu-state-drag-start-y state) y)
               (when ref
                 (with-current-buffer buf
                   (etaf-dispatch-event
                    rt ref 'drag
                    (list :phase 'start :buffer buf :window win :host-ref ref
                          :start (cons x y) :position (cons x y) :delta '(0.0 . 0.0))
                    t)))))
            ((or 'drag-move 'drag-end)
             (when-let* ((ref (etaf--gpu-state-drag-ref state)))
               (let ((sx (etaf--gpu-state-drag-start-x state))
                     (sy (etaf--gpu-state-drag-start-y state)))
                 (when (eq ty 'drag-end)
                   (setf (etaf--gpu-state-drag-ref state) nil))
                 (with-current-buffer buf
                   (etaf-dispatch-event
                    rt ref 'drag
                    (list :phase (if (eq ty 'drag-end) 'end 'move)
                          :buffer buf :window win :host-ref ref
                          :start (cons sx sy) :position (cons x y)
                          :delta (cons (- x sx) (- y sy)))
                    t)))))))))))

(defun etaf--gpu-handle-hover (state ev)
  "Handle native EGFX hover/leave event EV on STATE's buffer."
  (let ((buf (etaf--gpu-state-buffer state))
        (cv (etaf--gpu-state-canvas state)))
    (when (and (buffer-live-p buf) cv (egfx-live-p cv))
      (let* ((ty (plist-get ev :type))
             (ptr
              (if (eq ty 'hover-leave)
                  (progn (ebox-pointer-set-hover buf nil) nil)
                (let* ((x (float (or (plist-get ev :x) 0.0)))
                       (y (+ (float (or (plist-get ev :y) 0.0))
                             (etaf--gpu-state-scroll-y state)))
                       (hit (ebox-node-at-pixel buf x y)))
                  (ebox-pointer-set-hover buf hit))))
             (cursor (pcase ptr
                       ('hand 'hand)
                       ('text 'text)
                       ((or 'ew-resize 'hdrag) 'ew-resize)
                       ((or 'ns-resize 'vdrag) 'ns-resize)
                       (_ 'default))))
        (unless (eq cursor (etaf--gpu-state-last-cursor state))
          (setf (etaf--gpu-state-last-cursor state) cursor)
          (egfx-set-cursor cv cursor))))))

(defun etaf--gpu-handle-wheel (state ev)
  "Handle native EGFX wheel scroll event EV on STATE's buffer."
  (let ((buf (etaf--gpu-state-buffer state))
        (cv (etaf--gpu-state-canvas state)))
    (when (and (buffer-live-p buf) cv (egfx-live-p cv))
      (let* ((dy (float (or (plist-get ev :dy) 0.0)))
             (lh (max 1.0 (etaf--gpu-state-line-height state)))
             (x (float (or (plist-get ev :x) 0.0)))
             (y (+ (float (or (plist-get ev :y) 0.0))
                   (etaf--gpu-state-scroll-y state))))
        (when (> (abs dy) 0.01)
          (let* ((raw-lines (round (/ (- dy) (max 4.0 (* lh 0.35)))))
                 (lines (if (zerop raw-lines) (if (< dy 0) 1 -1) raw-lines))
                 (consumed (ebox-pointer-wheel buf x y lines)))
            (when (zerop consumed)
              ;; Smooth document-level vertical scroll via root camera group.
              (let* ((old (etaf--gpu-state-scroll-y state))
                     (step (if (< (abs dy) 4.0) (* (- dy) lh) (* (- dy) 2.5)))
                     (_ (setf (etaf--gpu-state-scroll-y state) (+ old step)))
                     (new (etaf--gpu-clamp-scroll state)))
                (when (> (abs (- new old)) 0.25)
                  (let ((ops-cell (list nil)))
                    (etaf--gpu-emit-group state ops-cell etaf--gpu-root-group-id
                                          0 0 t 0.0 (- new) 1.0 1.0 nil)
                    (when (car ops-cell)
                      (egfx-scene-apply cv (nreverse (car ops-cell))))))))))))))

;;;; Paint-Target Lifecycle

(defun etaf--gpu-anchor-rect (buffer)
  "Return EGFX custom anchor rect plist matching BUFFER's live display window."
  (when-let* ((win (etaf--gpu-display-window buffer)))
    (let* ((frame (window-frame win))
           (edges (window-inside-pixel-edges win))
           (x (nth 0 edges))
           (y (nth 1 edges))
           (w (max 0 (- (nth 2 edges) x)))
           (h (max 0 (- (nth 3 edges) y))))
      (list :frame frame
            :window win
            :buffer buffer
            :x x :y y :w w :h h
            :clip (list x y w h)
            :visible (and (> w 0) (> h 0) (eq (frame-visible-p frame) t) t)))))

(defun etaf--gpu-teardown (state &optional force)
  "Close STATE's EGFX canvas, clean temp files and remove from registry.
When the owning Runtime's `preserving-surface' extension flag is non-nil (during
an in-place Ebox root replacement such as opening or closing a modal overlay)
and FORCE is nil, keep the live native GPU surface and scene caches intact."
  (when state
    (let* ((buf (etaf--gpu-state-buffer state))
           (cv (etaf--gpu-state-canvas state))
           (rt (and buf (etaf-runtime-for-buffer buf)))
           (preserving (and (not force) rt (etaf-runtime-ext-get rt 'preserving-surface))))
      (unless preserving
        (when (and buf (eq (gethash buf etaf--gpu-states) state))
          (remhash buf etaf--gpu-states))
        (when rt
          (etaf-runtime-ext-rem rt 'gpu-state))
        (setf (etaf--gpu-state-canvas state) nil)
        (etaf--gpu-release-temp-files state)
        (when (and cv (fboundp 'egfx-live-p) (egfx-live-p cv))
          (egfx-close cv))))))

(defun etaf--gpu-paint-target-plist (state backend)
  "Build the Ebox `:paint-target' descriptor plist backed by GPU STATE."
  (list :mode 'exclusive
        :metric-tag (if (eq backend 'mock) 'egfx-mock 'egfx-native)
        :measure-fn (lambda (str face) (etaf--gpu-measure-string state str face))
        :on-flush (lambda (buf root report)
                    (etaf--gpu-on-flush state buf root report))
        :on-unmount (lambda (_buf) (etaf--gpu-teardown state))
        :state state))

(defun etaf--gpu-make-paint-target (buffer backend)
  "Create a fresh exclusive Ebox `:paint-target' plist for BUFFER using BACKEND."
  (let* ((state (etaf--gpu-state-make :buffer buffer :backend backend))
         (_ (etaf--gpu-sync-base-metrics state))
         (cv (egfx-canvas
              :in (if (eq backend 'mock)
                      'detached
                    (list :buffer buffer
                          :rect-fn (lambda () (etaf--gpu-anchor-rect buffer))))
              :width 800
              :height 600
              :backend backend
              :background (etaf--gpu-state-base-bg state)
              :key-mode 'emacs
              :occlusion t
              :on-click (lambda (ev) (etaf--gpu-handle-click state ev))
              :on-drag (lambda (ev) (etaf--gpu-handle-drag state ev))
              :on-hover (lambda (ev) (etaf--gpu-handle-hover state ev))
              :on-wheel (lambda (ev) (etaf--gpu-handle-wheel state ev)))))
    (setf (etaf--gpu-state-canvas state) cv)
    (puthash buffer state etaf--gpu-states)
    (etaf--gpu-paint-target-plist state backend)))

(defun etaf--gpu-acquire-paint-target (runtime buffer backend)
  "Return an exclusive GPU `:paint-target' for RUNTIME/BUFFER.
Reuses a live surface when one already exists for BUFFER and BACKEND."
  (let ((existing (gethash buffer etaf--gpu-states)))
    (if (and existing
             (eq (etaf--gpu-state-backend existing) backend)
             (let ((cv (etaf--gpu-state-canvas existing)))
               (and cv (fboundp 'egfx-live-p) (egfx-live-p cv))))
        (progn
          (cl-incf (etaf--gpu-state-surface-reuses existing))
          (when runtime (etaf-runtime-ext-put runtime 'gpu-state existing))
          (etaf--gpu-paint-target-plist existing backend))
      (when existing
        (etaf--gpu-teardown existing t))
      (let ((pt (etaf--gpu-make-paint-target buffer backend)))
        (when runtime
          (etaf-runtime-ext-put runtime 'gpu-state (plist-get pt :state)))
        pt))))

;;;; Renderer Registration

(etaf-register-renderer
 'gpu
 (list :auto-p t
       :available-p #'etaf-gpu-available-p
       :init (lambda (runtime buffer)
               (when (etaf-gpu-available-p buffer)
                 (etaf--gpu-acquire-paint-target runtime buffer 'gpu)))
       :unmount (lambda (_runtime buffer)
                  (when-let* ((st (gethash buffer etaf--gpu-states)))
                    (etaf--gpu-teardown st t)))))

(etaf-register-renderer
 'gpu-mock
 (list :available-p (lambda (_buffer) (and (etaf--gpu-load-egfx) t))
       :init (lambda (runtime buffer)
               (when (etaf--gpu-load-egfx)
                 (etaf--gpu-acquire-paint-target runtime buffer 'mock)))
       :unmount (lambda (_runtime buffer)
                  (when-let* ((st (gethash buffer etaf--gpu-states)))
                    (etaf--gpu-teardown st t)))))

(provide 'etaf-gpu-backend)
;;; etaf-gpu-backend.el ends here
