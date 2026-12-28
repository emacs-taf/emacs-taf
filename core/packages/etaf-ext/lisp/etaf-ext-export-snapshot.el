;;; etaf-ext-export-snapshot.el --- Rendered ETAF buffer capture for export -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Captures a mounted ETAF buffer's rendered rows, resolved faces, pixel-aligned
;; horizontal geometry, inline decorations and sliced image/SVG descriptors
;; using standard Emacs buffer/face APIs and ETAF's public runtime interface.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ext-export-color)

;; Native graphics/font primitives (declared for Emacs 29 & emacs-nox builds).
(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function font-info "font.c" (name &optional frame))
(declare-function internal-char-font "font.c" (position &optional ch))
(declare-function font-get "font.c" (font-object prop))

(defconst etaf-ext-export--default-font-stack
  "Menlo, SF Mono, Monaco, LXGW WenKai Mono, PingFang SC, Hiragino Sans GB, Noto Sans Mono CJK SC, monospace"
  "Default fallback font stack for monospace Latin, box drawing and CJK.")

;;;; Canvas Colors & Font Metrics

(defun etaf-ext-export--canvas-colors (buffer)
  "Return (BG FG) hex strings for BUFFER's effective default canvas."
  (with-current-buffer buffer
    (let* ((win (get-buffer-window buffer t))
           (frame (and win (window-frame win)))
           (remap (alist-get 'default face-remapping-alist))
           (remap-bg nil)
           (remap-fg nil))
      (when remap
        (dolist (spec (if (and (listp remap) (keywordp (car remap)))
                          (list remap)
                        remap))
          (when (and (listp spec) (keywordp (car spec)))
            (unless remap-bg
              (setq remap-bg
                    (etaf-ext-export--color-hex (plist-get spec :background))))
            (unless remap-fg
              (setq remap-fg
                    (etaf-ext-export--color-hex (plist-get spec :foreground)))))))
      (let* ((def-bg (or remap-bg
                         (etaf-ext-export--color-hex
                          (face-attribute 'default :background frame t))
                         "#ffffff"))
             (def-fg (or remap-fg
                         (etaf-ext-export--color-hex
                          (face-attribute 'default :foreground frame t))
                         (if (etaf-ext-export--dark-p def-bg)
                             "#e6edf3"
                           "#1f2328"))))
        (list def-bg def-fg)))))

(defun etaf-ext-export--frame-cjk-family (frame)
  "Return the active CJK font family on graphic FRAME, or nil."
  (when (and frame (frame-live-p frame) (display-graphic-p frame)
             (fboundp 'internal-char-font)
             (fboundp 'font-get))
    (let* ((font (with-selected-frame frame
                   (car-safe (internal-char-font nil ?汉))))
           (fam (and (fontp font) (font-get font :family))))
      (cond
       ((and (stringp fam) (not (string-empty-p fam))) fam)
       ((symbolp fam) (symbol-name fam))
       (t nil)))))

(defun etaf-ext-export--font-metrics (runtime buffer &optional font-override)
  "Return cell and font metrics plist for RUNTIME and BUFFER.
Optional FONT-OVERRIDE replaces the inherited font stack."
  (with-current-buffer buffer
    (let* ((win (get-buffer-window buffer t))
           (frame (or (and win (window-frame win))
                      (and (display-graphic-p (selected-frame))
                           (selected-frame))))
           (graphic (and frame (frame-live-p frame) (display-graphic-p frame)))
           (dm (and runtime (etaf-runtime-mounted-p runtime)
                    (etaf-display-metrics runtime)))
           (dm-cw (and dm (plist-get dm :char-width)))
           (dm-lh (and dm (plist-get dm :line-height)))
           (dm-asc (and dm (plist-get dm :ascent)))
           (pixel-metrics (and (numberp dm-cw) (> dm-cw 2)
                               (numberp dm-lh) (> dm-lh 4)))
           (cw (if pixel-metrics (float dm-cw) 8.0))
           (lh (if pixel-metrics (float dm-lh) 18.0))
           (px-scale (if pixel-metrics 1.0 (/ cw (float (max 1 (or dm-cw 1))))))
           (base-h (let ((h (face-attribute 'default :height frame t)))
                     (if (and (integerp h) (> h 0)) h 120)))
           (native-px (when (and graphic (fboundp 'font-info))
                        (when-let* ((fnt (face-font 'default frame))
                                    ((stringp fnt))
                                    (info (font-info fnt frame))
                                    (px (and (vectorp info) (> (length info) 2)
                                             (aref info 2))))
                          (when (and (numberp px) (> px 4)) (float px)))))
           (font-size (if pixel-metrics
                          (min (* lh 0.92)
                               (max (* lh 0.55)
                                    (or native-px
                                        (if (>= base-h 60)
                                            (/ (float base-h) 10.0)
                                          (* lh 0.80)))))
                        14.0))
           (ascent (if (and pixel-metrics (numberp dm-asc) (> dm-asc 0))
                       (* lh (/ (float (min 95 (max 60 dm-asc))) 100.0))
                     (* lh 0.76)))
           (frame-fam (and graphic (face-attribute 'default :family frame t)))
           (cjk-fam (etaf-ext-export--frame-cjk-family frame))
           (lead-fams (delq nil
                            (list (and (stringp frame-fam)
                                       (not (string-empty-p frame-fam))
                                       (not (string= frame-fam "default"))
                                       frame-fam)
                                  (and (stringp cjk-fam)
                                       (not (string-empty-p cjk-fam))
                                       (not (equal cjk-fam frame-fam))
                                       cjk-fam))))
           (family (cond
                    ((and (stringp font-override)
                          (not (string-empty-p font-override)))
                     font-override)
                    (lead-fams
                     (concat (mapconcat #'identity lead-fams ", ")
                             ", " etaf-ext-export--default-font-stack))
                    (t etaf-ext-export--default-font-stack))))
      (list :cw cw :lh lh :px-scale px-scale :pixel-metrics pixel-metrics
            :frame frame :font-size font-size :ascent ascent
            :base-height base-h :font-family family))))

;;;; Image Size Resolution & Text Run Scanning

(defun etaf-ext-export--native-image-size (desc frame pixel-metrics)
  "Query Emacs `image-size' for valid descriptor DESC on graphic FRAME."
  (when (and pixel-metrics frame (frame-live-p frame) (display-graphic-p frame)
             (fboundp 'image-size) (consp desc) (eq (car desc) 'image))
    (let* ((props (cdr desc))
           (tpe (plist-get props :type))
           (data (plist-get props :data))
           (file (plist-get props :file))
           (type-ok (or (null tpe)
                        (and (fboundp 'image-type-available-p)
                             (image-type-available-p tpe))))
           (src-ok (or (stringp data)
                       (and (stringp file) (file-readable-p file)))))
      (when (and type-ok src-ok)
        (image-size desc t frame)))))

(defun etaf-ext-export--resolve-image-geometry (disp cw lh frame pixel-metrics)
  "Resolve rendered size and pixel slice geometry plist for image DISP.
CW and LH are cell dimensions; FRAME and PIXEL-METRICS select native lookup."
  (let* ((desc (plist-get disp :descriptor))
         (slice (plist-get disp :slice))
         (prop-w (plist-get disp :img-w))
         (prop-h (plist-get disp :img-h))
         (scale (plist-get disp :scale))
         (native (etaf-ext-export--native-image-size desc frame pixel-metrics))
         (full-w (and (consp native) (numberp (car native)) (> (car native) 0)
                      (float (car native))))
         (full-h (and (consp native) (numberp (cdr native)) (> (cdr native) 0)
                      (float (cdr native)))))
    (unless (and full-w full-h)
      (let* ((pair (etaf-ext-export--image-bytes disp))
             (intr (and pair (etaf-ext-export--intrinsic-image-size
                              (car pair) (cdr pair))))
             (iw (and intr (car intr)))
             (ih (and intr (cdr intr)))
             (sc (if (and (numberp scale) (> scale 0)) (float scale) 1.0)))
        (cond
         ((and (numberp prop-w) (numberp prop-h))
          (setq full-w (float prop-w) full-h (float prop-h)))
         ((and (numberp prop-w) iw ih (> iw 0))
          (setq full-w (float prop-w) full-h (* (float prop-w) (/ ih iw))))
         ((and (numberp prop-h) iw ih (> ih 0))
          (setq full-h (float prop-h) full-w (* (float prop-h) (/ iw ih))))
         ((and iw ih)
          (setq full-w (* iw sc) full-h (* ih sc)))
         (t
          (when (numberp prop-w) (setq full-w (float prop-w)))
          (when (numberp prop-h) (setq full-h (float prop-h)))))))
    (if slice
        (let* ((sx-raw (nth 0 slice))
               (sy-raw (nth 1 slice))
               (sw-raw (nth 2 slice))
               (sh-raw (nth 3 slice))
               (frac-x (and (floatp sw-raw) (<= 0.0 sw-raw 1.0) full-w))
               (frac-y (and (floatp sh-raw) (<= 0.0 sh-raw 1.0) full-h))
               (sw (cond (frac-x (* sw-raw full-w))
                         ((and (numberp sw-raw) (> sw-raw 0)) (float sw-raw))
                         (full-w full-w)
                         (t cw)))
               (sh (cond (frac-y (* sh-raw full-h))
                         ((and (numberp sh-raw) (> sh-raw 0)) (float sh-raw))
                         (full-h full-h)
                         (t lh)))
               (sx (cond ((and (floatp sx-raw) (<= 0.0 sx-raw 1.0) full-w
                               (or frac-x (> sx-raw 0.0)))
                          (* sx-raw full-w))
                         ((numberp sx-raw) (float sx-raw))
                         (t 0.0)))
               (sy (cond ((and (floatp sy-raw) (<= 0.0 sy-raw 1.0) full-h
                               (or frac-y (> sy-raw 0.0)))
                          (* sy-raw full-h))
                         ((numberp sy-raw) (float sy-raw))
                         (t 0.0))))
          (list :w sw :h sh
                :full-w (or full-w sw) :full-h (or full-h sh)
                :slice-px (list sx sy sw sh (or full-w sw) (or full-h sh))))
      (list :w (or full-w cw) :h (or full-h lh)
            :full-w (or full-w cw) :full-h (or full-h lh)
            :slice-px nil))))

(defun etaf-ext-export--expand-tabs (text start-col tw)
  "Expand literal tab characters in TEXT using tab width TW from START-COL."
  (if (not (string-search "\t" text))
      text
    (let ((tw (max 1 (or tw 8)))
          (col (max 0 start-col))
          (out nil))
      (cl-loop for ch across text
               do (if (= ch ?\t)
                      (let ((n (- tw (% col tw))))
                        (push (make-string n ?\s) out)
                        (setq col (+ col n)))
                    (push (char-to-string ch) out)
                    (setq col (+ col (max 0 (char-width ch))))))
      (apply #'concat (nreverse out)))))

(defun etaf-ext-export--next-run-end (pos end _disp-prop)
  "Return end offset of the visual run starting at POS within END."
  (let ((n-disp (or (next-single-property-change pos 'display nil end) end))
        (n-face (or (next-single-property-change pos 'face nil end) end))
        (n-inv  (or (next-single-property-change pos 'invisible nil end) end)))
    (min end n-disp n-face n-inv)))

;;;; Snapshot Construction & Multi-Row Image Stitching

(defun etaf-ext-export--style-has-ink-p (style)
  "Return non-nil when STYLE carries visible non-canvas ink or decorations."
  (or (plist-get style :explicit-bg)
      (plist-get style :overline)
      (plist-get style :underline)
      (plist-get style :strike)
      (plist-get style :box)))

(defun etaf-ext-export--capture-run (pos next x row-idx disp style ctx)
  "Capture one visual run [POS, NEXT) at X on ROW-IDX using DISP, STYLE and CTX.
Return plist `(:run RUN-OR-NIL :w W :ink BOOL :scale SC :img-h H)'."
  (let ((cw (plist-get ctx :cw))
        (lh (plist-get ctx :lh))
        (px-scale (plist-get ctx :px-scale))
        (pixel-metrics (plist-get ctx :pixel-metrics))
        (frame (plist-get ctx :frame))
        (tw (plist-get ctx :tw)))
    (pcase (plist-get disp :kind)
      ('space
       (let ((w (cond
                 ((plist-get disp :px) (* (plist-get disp :px) px-scale))
                 (pixel-metrics
                  (float (etaf-string-pixel-width (buffer-substring pos next))))
                 (t (* (or (plist-get disp :cols) 1.0) cw)))))
         (list :run (when (> w 0.0) (list :kind 'space :x x :w w :style style))
               :w (max 0.0 w)
               :ink (and (> w 0.0) (etaf-ext-export--style-has-ink-p style))
               :scale 1.0 :img-h 0.0)))
      ('align-to
       (let* ((spec (plist-get disp :spec))
              (target (cond
                       ((and (consp spec) (numberp (car spec)))
                        (* (float (car spec)) px-scale))
                       ((numberp spec) (* (float spec) cw))
                       (t x)))
              (w (max 0.0 (- target x))))
         (list :run (when (> w 0.0) (list :kind 'space :x x :w w :style style))
               :w w :ink nil :scale 1.0 :img-h 0.0)))
      ('image
       (let* ((geom (etaf-ext-export--resolve-image-geometry
                     disp cw lh frame pixel-metrics))
              (sw (plist-get geom :w))
              (sh (plist-get geom :h)))
         (list :run (list :kind 'image :x x :w sw :h sh
                          :full-w (plist-get geom :full-w)
                          :full-h (plist-get geom :full-h)
                          :slice-px (plist-get geom :slice-px)
                          :row row-idx :style style :display disp)
               :w sw :ink t :scale 1.0 :img-h sh)))
      (_
       (let* ((raw-text (if (eq (plist-get disp :kind) 'string)
                            (plist-get disp :text)
                          (buffer-substring-no-properties pos next)))
              (text (etaf-ext-export--expand-tabs
                     raw-text (round (/ x (max 1.0 cw))) tw))
              (raise (pcase (plist-get disp :kind)
                       ('raise (or (plist-get disp :factor) 0.0))
                       ('text-mod (or (plist-get disp :raise) 0.0))
                       (_ 0.0)))
              (disp-h (pcase (plist-get disp :kind)
                        ('height (plist-get disp :factor))
                        ('text-mod (plist-get disp :height))
                        (_ nil)))
              (eff-style (if (and (numberp disp-h) (> disp-h 0))
                             (plist-put (copy-sequence style) :scale
                                        (max 0.5 (min 4.0 (float disp-h))))
                           style))
              (sc (plist-get eff-style :scale))
              (w (if pixel-metrics
                     (float (etaf-string-pixel-width
                             (buffer-substring pos next)))
                   (* (float (string-width text)) cw sc))))
         (list :run (list :kind 'text :x x :w w :text text
                          :raise raise :style eff-style)
               :w w
               :ink (or (string-match-p "[^ \t]" text)
                        (etaf-ext-export--style-has-ink-p eff-style))
               :scale sc :img-h 0.0))))))

(defun etaf-ext-export--capture-line (beg end row-idx ctx)
  "Capture one rendered buffer line [BEG, END) at ROW-IDX using CTX."
  (let ((pos beg)
        (x 0.0)
        (runs nil)
        (max-scale 1.0)
        (max-img-h 0.0)
        (max-strut-h 0.0)
        (has-ink nil)
        (line-extend nil)
        (lh (plist-get ctx :lh))
        (px-scale (plist-get ctx :px-scale))
        (base-h (plist-get ctx :base-height))
        (orig-bg (plist-get ctx :orig-bg))
        (orig-fg (plist-get ctx :orig-fg))
        (frame (plist-get ctx :frame))
        (theme (plist-get ctx :theme)))
    (while (< pos end)
      (let* ((disp-prop (get-text-property pos 'display))
             (next (etaf-ext-export--next-run-end pos end disp-prop))
             (inv-prop (get-text-property pos 'invisible)))
        (unless (and inv-prop (invisible-p inv-prop))
          (let* ((face-prop (get-text-property pos 'face))
                 (disp (etaf-ext-export--parse-display disp-prop))
                 (rule-p (and (null disp)
                              (etaf-ext-export--box-rule-text-p
                               (buffer-substring-no-properties pos next))))
                 (raw-style (etaf-ext-export--resolve-face
                             face-prop orig-bg orig-fg base-h frame))
                 (style (etaf-ext-export--apply-theme-to-style
                         raw-style theme orig-bg rule-p))
                 (step (etaf-ext-export--capture-run
                        pos next x row-idx disp style ctx)))
            (when (plist-get style :extend) (setq line-extend style))
            (when-let* ((h-px (plist-get disp :height-px)))
              (setq max-strut-h (max max-strut-h (* h-px px-scale))))
            (when (plist-get step :ink) (setq has-ink t))
            (setq max-scale (max max-scale (plist-get step :scale))
                  max-img-h (max max-img-h (plist-get step :img-h))
                  x (+ x (plist-get step :w)))
            (when-let* ((r (plist-get step :run)))
              (push r runs))))
        (setq pos next)))
    (when (< end (point-max))
      (let* ((nl-face (get-text-property end 'face))
             (raw (and nl-face (etaf-ext-export--resolve-face
                                nl-face orig-bg orig-fg base-h frame))))
        (when (and raw (plist-get raw :extend))
          (setq line-extend (etaf-ext-export--apply-theme-to-style
                             raw theme orig-bg)))))
    (let ((row-h (max lh max-img-h max-strut-h
                      (if (> max-scale 1.05)
                          (float (ceiling (* lh (min max-scale 2.8) 0.90)))
                        lh))))
      (list :index row-idx :y 0.0 :height row-h :width x
            :max-scale max-scale :has-ink has-ink
            :extend line-extend :runs (nreverse runs)))))

(defun etaf-ext-export--image-identity-key (disp)
  "Return a stable identity key for image display plist DISP.
Matches descriptors sharing `:data' or `:file' and dimensions even when
`ebox-image--slice-with-ascent' copies the outer cons for `:ascent'."
  (let ((data (plist-get disp :data))
        (file (plist-get disp :file))
        (type (plist-get disp :type))
        (w (plist-get disp :img-w))
        (h (plist-get disp :img-h))
        (sc (plist-get disp :scale)))
    (cond
     ((stringp data) (list 'data type data w h sc))
     ((stringp file) (list 'file type file w h sc))
     (t (list 'desc (plist-get disp :descriptor))))))

(defun etaf-ext-export--find-stitch-match (active id-key row-idx x sx sw sy)
  "Find matching open stitch entry in ACTIVE for ID-KEY at (ROW-IDX X SX SW SY)."
  (cl-find-if
   (lambda (entry)
     (let ((rec (cdr entry)))
       (and (equal (car entry) id-key)
            (= (plist-get rec :last-row) (1- row-idx))
            (<= (abs (- (plist-get rec :x) x)) 1.5)
            (<= (abs (- (plist-get rec :sx) sx)) 1.5)
            (<= (abs (- (plist-get rec :w) sw)) 1.5)
            (<= (abs (- (plist-get rec :sy-end) sy)) 2.5))))
   active))

(defun etaf-ext-export--finalize-stitched-blocks (finished)
  "Promote multi-row records in FINISHED into stitched image block plists."
  (let ((blocks nil))
    (dolist (rec (nreverse finished))
      (when (> (plist-get rec :last-row) (plist-get rec :start-row))
        (dolist (r (plist-get rec :runs))
          (plist-put r :stitched t))
        (when-let* ((bytes-pair (etaf-ext-export--image-bytes
                                 (plist-get rec :display))))
          (let ((y0 (plist-get rec :y))
                (y1 (plist-get rec :y-end)))
            (push (list :id (plist-get rec :id)
                        :x (plist-get rec :x)
                        :y y0
                        :w (plist-get rec :w)
                        :h (max 1.0 (- y1 y0))
                        :start-row (plist-get rec :start-row)
                        :end-row (plist-get rec :last-row)
                        :type (car bytes-pair)
                        :bytes (cdr bytes-pair))
                  blocks)))))
    (nreverse blocks)))

(defun etaf-ext-export--stitch-images (lines)
  "Stitch consecutive vertical slices sharing one image source across LINES.
Marks stitched slice runs with `:stitched t' and returns unified image blocks."
  (let ((active nil)
        (finished nil)
        (next-id 0))
    (dolist (line lines)
      (let ((row-idx (plist-get line :index))
            (row-y (plist-get line :y))
            (row-h (plist-get line :height))
            (seen-this-row nil))
        (dolist (run (plist-get line :runs))
          (when (eq (plist-get run :kind) 'image)
            (let* ((disp (plist-get run :display))
                   (id-key (etaf-ext-export--image-identity-key disp))
                   (slice-px (plist-get run :slice-px))
                   (sx (float (or (nth 0 slice-px) 0.0)))
                   (sy (float (or (nth 1 slice-px) 0.0)))
                   (sw (plist-get run :w))
                   (sh (plist-get run :h))
                   (x (plist-get run :x))
                   (match (and slice-px
                               (etaf-ext-export--find-stitch-match
                                active id-key row-idx x sx sw sy))))
              (if match
                  (let ((rec (cdr match)))
                    (plist-put rec :last-row row-idx)
                    (plist-put rec :sy-end (+ sy sh))
                    (plist-put rec :y-end (+ row-y (min sh row-h)))
                    (plist-put rec :runs (cons run (plist-get rec :runs)))
                    (push match seen-this-row))
                (let* ((img-h (float (or (plist-get run :full-h) sh)))
                       (inset-y (if (and slice-px (= sy 0.0) (< sh row-h))
                                    (- row-h sh)
                                  0.0))
                       (rec (list :id (cl-incf next-id)
                                  :display disp
                                  :x x :y (+ row-y inset-y)
                                  :y-end (+ row-y inset-y sh)
                                  :w sw :img-h img-h :sx sx
                                  :sy-start sy :sy-end (+ sy sh)
                                  :start-row row-idx :last-row row-idx
                                  :runs (list run)))
                       (entry (cons id-key rec)))
                  (push entry active)
                  (push entry seen-this-row))))))
        (let ((still nil))
          (dolist (entry active)
            (if (memq entry seen-this-row)
                (push entry still)
              (push (cdr entry) finished)))
          (setq active still))))
    (dolist (entry active) (push (cdr entry) finished))
    (etaf-ext-export--finalize-stitched-blocks finished)))

(defun etaf-ext-export--run-meaningful-p (run canvas-bg)
  "Return non-nil when RUN contributes visible content over CANVAS-BG."
  (let ((kind (plist-get run :kind))
        (style (plist-get run :style)))
    (pcase kind
      ('image t)
      ('text
       (or (string-match-p "[^ \t]" (plist-get run :text))
           (and (plist-get style :bg)
                (not (equal (plist-get style :bg) canvas-bg)))
           (plist-get style :overline)
           (plist-get style :underline)
           (plist-get style :strike)
           (plist-get style :box)))
      ('space
       (or (and (plist-get style :bg)
                (not (equal (plist-get style :bg) canvas-bg)))
           (plist-get style :overline)
           (plist-get style :underline)
           (plist-get style :box)))
      (_ nil))))

(defun etaf-ext-export--content-x-bounds (lines canvas-bg)
  "Compute tight horizontal (MIN-X . MAX-X) content bounds across LINES.
Ignores empty centering gutters filled only with CANVAS-BG."
  (let ((text-min nil) (text-max nil) (all-min nil) (all-max nil))
    (dolist (line lines)
      (dolist (run (plist-get line :runs))
        (let ((x (plist-get run :x))
              (w (plist-get run :w)))
          (when (and (> w 0.0) (etaf-ext-export--run-meaningful-p run canvas-bg))
            (setq all-min (if all-min (min all-min x) x)
                  all-max (if all-max (max all-max (+ x w)) (+ x w)))
            (unless (and (eq (plist-get run :kind) 'image)
                         (plist-get run :stitched))
              (setq text-min (if text-min (min text-min x) x)
                    text-max (if text-max (max text-max (+ x w)) (+ x w))))))))
    (let ((min-x (or text-min all-min))
          (max-x (or text-max all-max)))
      (if (and min-x max-x (> max-x min-x))
          (cons (max 0.0 (- min-x 4.0)) (+ max-x 4.0))
        (cons 0.0
              (max 320.0
                   (cl-loop for l in lines
                            maximize (plist-get l :width) into m
                            finally return (or m 320.0))))))))

(cl-defun etaf-ext-export--snapshot-runtime (runtime &key (theme 'current)
                                                     font-family)
  "Capture rendered snapshot plist from mounted RUNTIME.
THEME is `current' or `light'; FONT-FAMILY overrides the inherited font stack."
  (let* ((buf (etaf-runtime-buffer runtime))
         (meta (etaf-runtime-meta runtime)))
    (unless (buffer-live-p buf)
      (signal 'etaf-ext-export-error
              (list "ETAF runtime buffer is no longer live")))
    (pcase-let* ((`(,orig-bg ,orig-fg) (etaf-ext-export--canvas-colors buf))
                 (eff-bg (if (eq theme 'light)
                             (etaf-ext-export--remap-bg-light orig-bg orig-bg)
                           orig-bg))
                 (eff-fg (if (eq theme 'light)
                             (etaf-ext-export--remap-fg-light
                              orig-fg eff-bg orig-bg)
                           orig-fg))
                 (metrics (etaf-ext-export--font-metrics
                           runtime buf font-family))
                 (lh (plist-get metrics :lh))
                 (lines nil)
                 (row-idx 0))
      (with-current-buffer buf
        (let ((ctx (list :cw (plist-get metrics :cw)
                         :lh lh
                         :px-scale (plist-get metrics :px-scale)
                         :pixel-metrics (plist-get metrics :pixel-metrics)
                         :frame (plist-get metrics :frame)
                         :base-height (plist-get metrics :base-height)
                         :orig-bg orig-bg :orig-fg orig-fg
                         :theme theme :tw (or tab-width 8))))
          (save-excursion
            (goto-char (point-min))
            (while (not (eobp))
              (push (etaf-ext-export--capture-line
                     (line-beginning-position) (line-end-position) row-idx ctx)
                    lines)
              (setq row-idx (1+ row-idx))
              (unless (= (forward-line 1) 0)
                (goto-char (point-max)))))))
      (setq lines (nreverse lines))
      (while (and lines (not (plist-get (car (last lines)) :has-ink)))
        (setq lines (butlast lines)))
      (let ((y 0.0))
        (dolist (line lines)
          (plist-put line :y y)
          (setq y (+ y (plist-get line :height))))
        (let* ((images (etaf-ext-export--stitch-images lines))
               (bounds (etaf-ext-export--content-x-bounds lines eff-bg)))
          (list :title (or (plist-get meta :title) (buffer-name buf))
                :app (plist-get meta :app)
                :uri (plist-get meta :uri)
                :buffer-name (buffer-name buf)
                :theme theme
                :orig-bg orig-bg :bg eff-bg :fg eff-fg
                :dark-source (etaf-ext-export--dark-p orig-bg)
                :metrics metrics
                :min-x (car bounds) :max-x (cdr bounds)
                :content-width (max 1.0 (- (cdr bounds) (car bounds)))
                :content-height (max lh y)
                :line-count (length lines)
                :lines lines :images images))))))

(provide 'etaf-ext-export-snapshot)
;;; etaf-ext-export-snapshot.el ends here
