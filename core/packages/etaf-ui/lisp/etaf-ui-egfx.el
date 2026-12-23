;;; etaf-ui-egfx.el --- Pure-Elisp declarative GPU canvas and chart Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Bridges `egfx''s pure-Elisp hardware-accelerated canvas into ETAF layouts
;; through two declarative Components:
;;
;; - `etaf-canvas': embeds a live `egfx-canvas' inside any ETAF box with
;;   partial-scroll clipping, automatic modal occlusion snapshots, floating
;;   panel hole-punching, reactive `:draw' updates, 60 FPS `:on-frame' loops,
;;   and clean degradation when `egfx' or a GUI frame is unavailable.
;; - `etaf-chart': theme-adaptive GPU-accelerated vector chart (`line', `area',
;;   `bar', `candlestick') built on `etaf-canvas' with Retina CoreText labels,
;;   hover crosshair, click `:on-select', and Unicode sparkline fallback.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui-basic)
(require 'etaf-ui-surface)

(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-refresh "egfx" (&optional target))
(declare-function egfx-configure "egfx" (canvas &rest options))
(declare-function egfx-close "egfx" (canvas))
(declare-function egfx-draw "egfx" (canvas items))
(declare-function egfx-on-frame "egfx" (canvas fn &optional fps))

(defvar etaf-ui--egfx-instances nil
  "List of live mounted `etaf-canvas' instance plists.")

(defvar etaf-ui--egfx-flush-hook-installed nil
  "Non-nil while `etaf-runtime-after-flush-functions' tracks mounted canvases.")

(defun etaf-ui--egfx-available-p (&optional backend)
  "Return non-nil when `egfx' is loadable and BACKEND can mount."
  (and (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (cond
        ((eq backend 'mock) (egfx-available-p 'mock))
        ((memq backend '(nil gpu))
         (and (not noninteractive)
              (plist-get (etaf-display-capabilities) :gpu)
              t))
        ((and (not noninteractive)
              (plist-get (etaf-display-capabilities) :graphic))
         (egfx-available-p backend))
        (t nil))))

(defun etaf-ui--egfx-after-flush (runtime)
  "Refresh mounted `etaf-canvas' instances belonging to flushed RUNTIME."
  (when (fboundp 'egfx-refresh)
    (dolist (inst (copy-sequence etaf-ui--egfx-instances))
      (when (or (null runtime) (eq (plist-get inst :runtime) runtime))
        (when-let* ((cv (plist-get inst :canvas)))
          (when (and (fboundp 'egfx-live-p) (egfx-live-p cv))
            (ignore-errors (egfx-refresh cv))))))))

(defun etaf-ui--egfx-register-instance (inst)
  "Track live `etaf-canvas' INST for after-flush geometry updates."
  (unless (memq inst etaf-ui--egfx-instances)
    (push inst etaf-ui--egfx-instances))
  (unless etaf-ui--egfx-flush-hook-installed
    (setq etaf-ui--egfx-flush-hook-installed t)
    (add-hook 'etaf-runtime-after-flush-functions #'etaf-ui--egfx-after-flush)))

(defun etaf-ui--egfx-unregister-instance (inst)
  "Remove unmounted `etaf-canvas' INST from tracking."
  (setq etaf-ui--egfx-instances (delq inst etaf-ui--egfx-instances))
  (when (and (null etaf-ui--egfx-instances) etaf-ui--egfx-flush-hook-installed)
    (setq etaf-ui--egfx-flush-hook-installed nil)
    (remove-hook 'etaf-runtime-after-flush-functions #'etaf-ui--egfx-after-flush)))

(defun etaf-ui--egfx-blank-grid (columns rows)
  "Return a blank COLUMNS x ROWS space grid reserving layout area."
  (mapconcat #'identity
             (make-list (max 1 rows) (make-string (max 1 columns) ?\s))
             "\n"))

(defun etaf-ui--egfx-span-rect (runtime canvas-ref columns rows)
  "Resolve frame-relative pixel rect and clip box for CANVAS-REF in RUNTIME."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((buf (etaf-runtime-buffer runtime))
           (win (and buf (buffer-live-p buf) (get-buffer-window buf t)))
           (frame (and win (window-live-p win) (window-frame win))))
      (when (and win frame (frame-live-p frame) (eq (frame-visible-p frame) t))
        (let* ((edges (window-inside-pixel-edges win))
               (wl (nth 0 edges))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (wb (nth 3 edges))
               (clip-w (max 0 (- wr wl)))
               (clip-h (max 0 (- wb wt)))
               (gpu-info (and (fboundp 'etaf-gpu-info) (etaf-gpu-info buf))))
          (if (and gpu-info (plist-get gpu-info :active))
              ;; Exclusive GPU buffer has 0 bytes of buffer text; read exact
              ;; pixel geometry directly from the retained ETAF Host node.
              (when-let* ((geo (etaf-host-ref-geometry runtime canvas-ref)))
                (let* ((lh (float (max 1 (or (plist-get gpu-info :line-height) 16))))
                       (sy (float (or (plist-get gpu-info :scroll-y) 0.0)))
                       (fx (+ wl (round (plist-get geo :x))))
                       (fy (+ wt (round (- (* (float (plist-get geo :y)) lh) sy))))
                       (fw (max 1 (round (plist-get geo :width))))
                       (fh (max 1 (round (* (float (plist-get geo :height)) lh))))
                       (vx1 (max fx wl))
                       (vy1 (max fy wt))
                       (vx2 (min (+ fx fw) (+ wl clip-w)))
                       (vy2 (min (+ fy fh) (+ wt clip-h)))
                       (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                  (list :frame frame
                        :window win
                        :buffer buf
                        :x fx :y fy :w fw :h fh
                        :clip (list wl wt clip-w clip-h)
                        :visible (and in-view t))))
            (let* ((spans (ignore-errors (etaf-host-ref-row-spans runtime canvas-ref)))
                   (dm (ignore-errors (etaf-display-metrics runtime)))
                   (cw (max 1 (or (plist-get dm :char-width) 8)))
                   (ch (max 1 (or (plist-get dm :line-height) 16)))
                   (wstart (window-start win))
                   (wend (window-end win t))
                   (anchor-span nil)
                   (anchor-row 0))
              (when spans
                (let ((idx 0))
                  (dolist (sp spans)
                    (when (and (null anchor-span)
                               (>= (cadr sp) wstart)
                               (< (cadr sp) wend))
                      (setq anchor-span sp
                            anchor-row idx))
                    (cl-incf idx))))
              (when anchor-span
                (let* ((posn (with-current-buffer buf
                               (posn-at-point (cadr anchor-span) win)))
                       (xy (and posn (posn-x-y posn))))
                  (when xy
                    (let* ((fx (+ wl (car xy)))
                           (fy (+ wt (- (cdr xy) (* anchor-row ch))))
                           (fw (max 1 (* columns cw)))
                           (fh (max 1 (* rows ch)))
                           (vx1 (max fx wl))
                           (vy1 (max fy wt))
                           (vx2 (min (+ fx fw) (+ wl clip-w)))
                           (vy2 (min (+ fy fh) (+ wt clip-h)))
                           (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                      (list :frame frame
                            :window win
                            :buffer buf
                            :x fx :y fy :w fw :h fh
                            :clip (list wl wt clip-w clip-h)
                            :visible (and in-view t)))))))))))))

(defun etaf-ui--egfx-apply-content (inst w h)
  "Push latest `:background', `:draw' or `:on-frame' on INST for size W x H."
  (when-let* ((cv (plist-get inst :canvas)))
    (when (and (fboundp 'egfx-live-p) (egfx-live-p cv))
      (let ((bg (plist-get inst :bg))
            (frame-fn (plist-get inst :on-frame))
            (fps (or (plist-get inst :fps) 60))
            (draw-spec (plist-get inst :draw)))
        (when (and (stringp bg) (not (equal bg (plist-get inst :applied-bg))))
          (plist-put inst :applied-bg bg)
          (when (fboundp 'egfx-configure)
            (ignore-errors (egfx-configure cv :background bg))))
        (unless (and (eq frame-fn (plist-get inst :applied-on-frame))
                     (eql fps (plist-get inst :applied-fps)))
          (plist-put inst :applied-on-frame frame-fn)
          (plist-put inst :applied-fps fps)
          (when (fboundp 'egfx-on-frame)
            (ignore-errors (egfx-on-frame cv frame-fn fps)))
          (when (and (functionp frame-fn) (null draw-spec))
            (ignore-errors (funcall frame-fn cv 0.0 (/ 1.0 (float (max 1 fps)))))))
        (when (and draw-spec (fboundp 'egfx-draw))
          (let ((cmds (if (functionp draw-spec)
                          (funcall draw-spec (max 1.0 (float w)) (max 1.0 (float h)))
                        draw-spec)))
            (when (listp cmds)
              (ignore-errors (egfx-draw cv cmds)))))))))

(defun etaf-ui--egfx-placeholder-update (inst img)
  "Paint or clear occlusion snapshot IMG on INST's retained host cell."
  (let* ((rt (plist-get inst :runtime))
         (ref (plist-get inst :canvas-ref))
         (cols (plist-get inst :columns))
         (rows (plist-get inst :rows)))
    (when (and rt (etaf-runtime-mounted-p rt) ref
               (not (and (fboundp 'etaf-gpu-info)
                         (plist-get (etaf-gpu-info (etaf-runtime-buffer rt)) :active))))
      (let ((content
             (if img
                 (propertize (make-string (max 1 cols) ?\s) 'display img)
               (etaf-ui--egfx-blank-grid cols rows))))
        (ignore-errors (etaf-runtime-update-host-content rt ref content))))))

(etaf-define-component etaf-canvas
    (&key columns rows background corner-radius opacity transparent z-index
          pan zoom key-mode draw on-frame fps on-ready on-click on-hover
          on-drag on-wheel on-key fallback-text backend id ref class)
  "Embed a pure-Elisp hardware-accelerated `egfx-canvas' inside an ETAF layout."
  :bindings
  ((cols (or columns 60))
   (row-count (or rows 18))
   (eff-backend (or backend 'auto))
   (eff-opacity (if (null opacity) 1.0 opacity))
   (eff-corner (or corner-radius 0))
   (eff-z (or z-index 0))
   (eff-key-mode (or key-mode 'emacs))
   (eff-fps (or fps 60))
   (canvas-ref (make-symbol "etaf-canvas-host"))
   (prop-tick (etaf-ref 0 :name 'etaf-canvas-props))
   (state (list :canvas nil :runtime nil :canvas-ref canvas-ref
                :columns cols :rows row-count
                :raw-draw draw :raw-on-frame on-frame
                :draw nil :on-frame nil :applied-on-frame :unset
                :fps eff-fps :applied-fps nil
                :bg nil :applied-bg nil
                :width (* cols 8.0) :height (* row-count 16.0))))
  :validate
  (progn
    (etaf-check-prop :columns columns
                     (or (null columns) (and (integerp columns) (> columns 0)))
                     "nil or a positive integer" 'etaf-canvas)
    (etaf-check-prop :rows rows
                     (or (null rows) (and (integerp rows) (> rows 0)))
                     "nil or a positive integer" 'etaf-canvas)
    (etaf-check-prop :opacity opacity
                     (or (null opacity) (and (numberp opacity) (<= 0.0 opacity 1.0)))
                     "nil or a number between 0.0 and 1.0" 'etaf-canvas)
    (etaf-check-prop :corner-radius corner-radius
                     (or (null corner-radius)
                         (and (numberp corner-radius) (>= corner-radius 0)))
                     "nil or a non-negative number" 'etaf-canvas)
    (etaf-check-prop :z-index z-index
                     (or (null z-index) (integerp z-index))
                     "nil or an integer" 'etaf-canvas)
    (etaf-check-prop :key-mode key-mode
                     (or (null key-mode) (memq key-mode '(emacs raw)))
                     "nil or one of emacs or raw" 'etaf-canvas)
    (etaf-check-prop :fps fps
                     (or (null fps) (and (numberp fps) (> fps 0)))
                     "nil or a positive number" 'etaf-canvas)
    (etaf-check-prop :on-ready on-ready
                     (or (null on-ready) (functionp on-ready))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-click on-click
                     (or (null on-click) (functionp on-click))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-hover on-hover
                     (or (null on-hover) (functionp on-hover))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-drag on-drag
                     (or (null on-drag) (functionp on-drag))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-wheel on-wheel
                     (or (null on-wheel) (functionp on-wheel))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-key on-key
                     (or (null on-key) (functionp on-key))
                     "nil or a function" 'etaf-canvas))
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (let* ((rt (or (etaf-current-runtime)
                      (etaf-runtime-for-buffer (current-buffer))))
              (bg (or (plist-get state :bg)
                      (etaf-ui--color-hex (etaf-ui--reactive-value background))
                      (etaf-ui--egfx-theme-color :ui-panel-bg "#0d1117"))))
         (plist-put state :runtime rt)
         (when (etaf-ui--egfx-available-p eff-backend)
           (let ((cv (egfx-canvas
                      :in (list :buffer (and rt (etaf-runtime-buffer rt))
                                :rect-fn (lambda ()
                                           (if (eq eff-backend 'mock)
                                               (list :frame (selected-frame)
                                                     :x 0 :y 0
                                                     :w (* cols 8) :h (* row-count 16)
                                                     :clip (list 0 0 (* cols 8) (* row-count 16))
                                                     :visible t)
                                             (etaf-ui--egfx-span-rect rt canvas-ref cols row-count)))
                                :occluded-fn (lambda ()
                                               (and rt (etaf-runtime-mounted-p rt)
                                                    (etaf-runtime-overlay-active-p rt)
                                                    t))
                                :placeholder-fn (lambda (img)
                                                  (etaf-ui--egfx-placeholder-update state img)))
                      :backend eff-backend
                      :width (plist-get state :width)
                      :height (plist-get state :height)
                      :transparent transparent
                      :opacity eff-opacity
                      :corner-radius eff-corner
                      :background bg
                      :z-index (if (and rt (fboundp 'etaf-gpu-info)
                                        (plist-get (etaf-gpu-info (etaf-runtime-buffer rt)) :active))
                                   (+ 10 eff-z)
                                 eff-z)
                      :pan pan
                      :zoom zoom
                      :key-mode eff-key-mode
                      :on-click on-click
                      :on-hover on-hover
                      :on-drag on-drag
                      :on-wheel on-wheel
                      :on-key on-key
                      :on-resize (lambda (_c w h)
                                   (plist-put state :width w)
                                   (plist-put state :height h)
                                   (etaf-ui--egfx-apply-content state w h)))))
             (plist-put state :canvas cv)
             (plist-put state :applied-bg bg)
             (etaf-ui--egfx-register-instance state)
             (setf (etaf-value prop-tick) (1+ (etaf-value prop-tick)))
             (when (functionp on-ready)
               (ignore-errors (funcall on-ready cv))))))))
    (etaf-on-updated
     (lambda ()
       (setf (etaf-value prop-tick) (1+ (etaf-value prop-tick)))))
    (etaf-on-unmounted
     (lambda ()
       (etaf-ui--egfx-unregister-instance state)
       (when-let* ((cv (plist-get state :canvas)))
         (when (and (fboundp 'egfx-close) (fboundp 'egfx-live-p) (egfx-live-p cv))
           (ignore-errors (egfx-close cv)))
         (plist-put state :canvas nil))))
    (etaf-watch-effect
     (lambda ()
       (ignore (etaf-value prop-tick))
       (let* ((raw-draw (plist-get state :raw-draw))
              (raw-frame (plist-get state :raw-on-frame))
              (dc (if (functionp raw-draw) raw-draw (etaf-ui--reactive-value raw-draw)))
              (ff (if (functionp raw-frame) raw-frame (etaf-ui--reactive-value raw-frame))))
         (plist-put state :draw dc)
         (plist-put state :on-frame ff)
         (etaf-ui--egfx-apply-content
          state (plist-get state :width) (plist-get state :height)))
       nil)
     :flush 'post
     :name 'etaf-canvas-sync))
  :view
  (let* ((cur-cols (or columns 60))
         (cur-rows (or rows 18))
         (bg (or (etaf-ui--reactive-value background)
                 (etaf-ui--style-token :ui-panel-bg)))
         (resolved-bg (or (etaf-ui--color-hex (etaf-ui--reactive-value background))
                          (etaf-ui--egfx-theme-color :ui-panel-bg "#0d1117")))
         (_ (progn
              (plist-put state :raw-draw draw)
              (plist-put state :raw-on-frame on-frame)
              (plist-put state :fps (or fps 60))
              (plist-put state :columns cur-cols)
              (plist-put state :rows cur-rows)
              (plist-put state :bg resolved-bg)))
         (fb (etaf-ui--reactive-value fallback-text))
         (gpu-live (etaf-ui--egfx-available-p eff-backend))
         (body (if (and (not gpu-live) (stringp fb) (not (string-empty-p fb)))
                   fb
                 (etaf-ui--egfx-blank-grid cur-cols cur-rows))))
    (box :id id :ref ref :class (or class "etaf-canvas")
         :width (list 'ch cur-cols)
         :height (list 'lh cur-rows)
         :background-color bg
         :wrap-mode 'none
         :overflow 'hidden
      (text :ref canvas-ref body))))

;;; GPU-Accelerated Vector Chart Component (`etaf-chart')

(defconst etaf-ui--chart-spark-blocks "▁▂▃▄▅▆▇█"
  "Eight-level Unicode sparkline blocks used by `etaf-chart' text fallback.")

(defun etaf-ui--egfx-theme-color (key fallback)
  "Resolve Theme token KEY to a `#RRGGBB' string, or FALLBACK."
  (let* ((raw (condition-case nil
                  (etaf-ui--reactive-value (etaf-inject 'theme))
                (error nil)))
         (palette (and (proper-list-p raw) (zerop (% (length raw) 2)) raw))
         (val (or (and palette (plist-member palette key) (plist-get palette key))
                  (plist-get etaf-ui--style-palette key))))
    (or (etaf-ui--color-hex val) fallback)))

(defun etaf-ui--chart-normalize-candle (item)
  "Normalize candlestick ITEM (plist, vector, or 4-list) into `(O H L C)'."
  (cond
   ((and (consp item) (keywordp (car item)))
    (list (float (or (plist-get item :open) 0))
          (float (or (plist-get item :high) 0))
          (float (or (plist-get item :low) 0))
          (float (or (plist-get item :close) 0))))
   ((and (vectorp item) (>= (length item) 4))
    (list (float (aref item 0)) (float (aref item 1))
          (float (aref item 2)) (float (aref item 3))))
   ((and (listp item) (>= (length item) 4))
    (list (float (nth 0 item)) (float (nth 1 item))
          (float (nth 2 item)) (float (nth 3 item))))
   (t nil)))

(defun etaf-ui--chart-normalize-series (type raw)
  "Normalize RAW chart series into a list of `(:name :data :color)' plists."
  (let ((data (etaf-ui--reactive-value raw)))
    (cond
     ((null data) nil)
     ((eq type 'candlestick)
      (list (list :name "OHLC"
                  :data (delq nil (mapcar #'etaf-ui--chart-normalize-candle data)))))
     ((and (consp data) (numberp (car data)))
      (list (list :name "Series" :data data)))
     ((and (consp data) (listp (car data)) (keywordp (caar data)))
      (mapcar (lambda (s)
                (list :name (or (plist-get s :name) "Series")
                      :data (or (plist-get s :data) (plist-get s :values))
                      :color (plist-get s :color)))
              data))
     (t nil))))

(defun etaf-ui--chart-fmt-num (v)
  "Format numeric axis value V concisely."
  (cond
   ((>= (abs v) 10000.0) (format "%.0fk" (/ v 1000.0)))
   ((>= (abs v) 100.0) (format "%.0f" v))
   ((>= (abs v) 10.0) (format "%.1f" v))
   (t (format "%.2f" v))))

(defun etaf-ui--chart-hex-alpha (hex alpha)
  "Attach two-digit hex ALPHA (0..1) to #RRGGBB HEX."
  (let ((h (or (etaf-ui--color-hex hex) "#38bdf8"))
        (a (max 0 (min 255 (round (* alpha 255.0))))))
    (format "%s%02x" h a)))

(defun etaf-ui--chart-resolve-colors (background palette)
  "Resolve theme-derived chart colors plist."
  (let* ((bg (or (etaf-ui--color-hex (etaf-ui--reactive-value background))
                 (etaf-ui--egfx-theme-color :ui-panel-bg "#0f172a")))
         (fg (etaf-ui--egfx-theme-color :ui-fg "#e2e8f0"))
         (muted (etaf-ui--egfx-theme-color :ui-muted-fg "#94a3b8"))
         (grid (etaf-ui--chart-hex-alpha
                (etaf-ui--egfx-theme-color :ui-border "#475569") 0.35))
         (accent (etaf-ui--egfx-theme-color :ui-accent "#38bdf8"))
         (ok (etaf-ui--egfx-theme-color :ui-success-fg "#22c55e"))
         (danger (etaf-ui--egfx-theme-color :ui-danger-fg "#ef4444"))
         (warn (etaf-ui--egfx-theme-color :ui-warning-fg "#f59e0b"))
         (info (etaf-ui--egfx-theme-color :ui-info-fg "#a855f7"))
         (colors (or palette (list accent ok warn info danger))))
    (list :bg bg :fg fg :muted muted :grid grid
          :accent accent :ok ok :danger danger :series colors)))

(defun etaf-ui--chart-data-bounds (type norm-series)
  "Compute `(MIN-Y MAX-Y COUNT)' across NORM-SERIES for chart TYPE."
  (let ((lo most-positive-fixnum)
        (hi most-negative-fixnum)
        (cnt 0))
    (if (eq type 'candlestick)
        (let ((candles (plist-get (car norm-series) :data)))
          (setq cnt (length candles))
          (dolist (c candles)
            (when (>= (length c) 4)
              (let ((h (float (nth 1 c)))
                    (l (float (nth 2 c))))
                (setq lo (min lo l)
                      hi (max hi h))))))
      (dolist (s norm-series)
        (let ((vals (plist-get s :data)))
          (setq cnt (max cnt (length vals)))
          (dolist (v vals)
            (when (numberp v)
              (let ((fv (float v)))
                (setq lo (min lo fv)
                      hi (max hi fv))))))))
    (when (eq type 'bar)
      (setq lo (min 0.0 lo)))
    (when (or (= cnt 0) (>= lo hi))
      (setq lo (if (< lo most-positive-fixnum) (- lo 1.0) 0.0)
            hi (+ lo 2.0)))
    (let ((pad (* 0.08 (- hi lo))))
      (list (- lo (if (and (eq type 'bar) (>= lo 0.0)) 0.0 pad))
            (+ hi pad)
            cnt))))

(defun etaf-ui--chart-build-commands
    (type norm-series labels w h colors hover-x title show-grid show-axes)
  "Compile `egfx-draw' 2D vector commands for chart TYPE over W x H logical px."
  (let* ((bg (plist-get colors :bg))
         (fg (plist-get colors :fg))
         (muted (plist-get colors :muted))
         (grid (plist-get colors :grid))
         (scols (plist-get colors :series))
         (bounds (etaf-ui--chart-data-bounds type norm-series))
         (min-y (nth 0 bounds))
         (max-y (nth 1 bounds))
         (cnt (nth 2 bounds))
         (span-y (max (- max-y min-y) 1e-6))
         (pad-l (if show-axes 50.0 12.0))
         (pad-r 14.0)
         (pad-t (if title 30.0 12.0))
         (pad-b (if show-axes 24.0 12.0))
         (pw (max 16.0 (- w pad-l pad-r)))
         (ph (max 16.0 (- h pad-t pad-b)))
         (cmds (list (list :clear bg))))
    (cl-flet ((y-px (v)
                (+ pad-t (* ph (- 1.0 (/ (- (float v) min-y) span-y)))))
              (x-px (i n)
                (if (<= n 1)
                    (+ pad-l (* 0.5 pw))
                  (+ pad-l (* pw (/ (float i) (1- n)))))))
      (when title
        (push (list :text :at (list pad-l 8.0) :text (format "%s" title)
                    :color fg :size 12.0 :align 'left)
              cmds))
      (when (or show-grid show-axes)
        (dotimes (g 5)
          (let* ((frac (/ (float g) 4.0))
                 (yv (+ min-y (* span-y (- 1.0 frac))))
                 (yp (+ pad-t (* ph frac))))
            (when show-grid
              (push (list :line :from (list pad-l yp) :to (list (+ pad-l pw) yp)
                          :stroke grid :line-width 1.0)
                    cmds))
            (when show-axes
              (push (list :text :at (list (- pad-l 6.0) (- yp 5.0))
                          :text (etaf-ui--chart-fmt-num yv)
                          :color muted :size 9.5 :align 'right)
                    cmds)))))
      (when (and show-axes labels (> (length labels) 0))
        (let* ((nl (length labels))
               (step (max 1 (ceiling (/ (float nl) (max 2 (floor (/ pw 56.0))))))))
          (dotimes (i nl)
            (when (or (= (mod i step) 0) (= i (1- nl)))
              (let ((xp (if (memq type '(bar candlestick))
                            (+ pad-l (* pw (/ (+ i 0.5) (max 1 nl))))
                          (x-px i nl))))
                (push (list :text :at (list xp (+ pad-t ph 7.0))
                            :text (format "%s" (nth i labels))
                            :color muted :size 9.5 :align 'center)
                      cmds))))))
      (push (list :clip :at (list pad-l pad-t) :size (list pw ph)) cmds)
      (when (> cnt 0)
        (pcase type
          ('candlestick
           (let* ((candles (plist-get (car norm-series) :data))
                  (slot (/ pw (float cnt)))
                  (bw (max 3.0 (* slot 0.62)))
                  (ok (plist-get colors :ok))
                  (dn (plist-get colors :danger))
                  (i 0))
             (dolist (c candles)
               (when (>= (length c) 4)
                 (let* ((op (float (nth 0 c)))
                        (hi (float (nth 1 c)))
                        (lo (float (nth 2 c)))
                        (cl (float (nth 3 c)))
                        (up (>= cl op))
                        (col (if up ok dn))
                        (cx (+ pad-l (* slot (+ i 0.5))))
                        (yh (y-px hi))
                        (yl (y-px lo))
                        (yo (y-px op))
                        (yc (y-px cl))
                        (bt (min yo yc))
                        (bh (max 1.5 (abs (- yc yo)))))
                   (push (list :line :from (list cx yh) :to (list cx yl)
                               :stroke col :line-width 1.4)
                         cmds)
                   (push (list :box :at (list (- cx (* 0.5 bw)) bt) :size (list bw bh)
                               :fill col)
                         cmds)))
               (cl-incf i))))
          ('bar
           (let* ((ns (max 1 (length norm-series)))
                  (group-w (/ pw (float cnt)))
                  (bar-w (max 2.0 (/ (* group-w 0.72) ns)))
                  (base-y (y-px (max min-y 0.0)))
                  (si 0))
             (dolist (s norm-series)
               (let ((col (or (plist-get s :color)
                              (nth (mod si (length scols)) scols)))
                     (i 0))
                 (dolist (v (plist-get s :data))
                   (when (numberp v)
                     (let* ((bx (+ pad-l (* i group-w) (* group-w 0.14) (* si bar-w)))
                            (yv (y-px v))
                            (top (min yv base-y))
                            (bh (max 1.0 (abs (- base-y yv)))))
                       (push (list :box :at (list bx top)
                                   :size (list (max 1.5 (- bar-w 1.5)) bh)
                                   :radius 2.5 :fill col
                                   :gradient (list :linear (list bx top bx (+ top bh))
                                                   :to (etaf-ui--chart-hex-alpha col 0.55)))
                             cmds)))
                   (cl-incf i)))
               (cl-incf si))))
          ((or 'line 'area)
           (let ((si 0))
             (dolist (s norm-series)
               (let* ((col (or (plist-get s :color)
                               (nth (mod si (length scols)) scols)))
                      (vals (plist-get s :data))
                      (n (length vals))
                      (pts nil)
                      (i 0))
                 (dolist (v vals)
                   (when (numberp v)
                     (push (list (x-px i n) (y-px v)) pts))
                   (cl-incf i))
                 (setq pts (nreverse pts))
                 (when (>= (length pts) 2)
                   (when (eq type 'area)
                     (let ((poly (append (list (list (caar pts) (+ pad-t ph)))
                                         pts
                                         (list (list (car (car (last pts))) (+ pad-t ph))))))
                       (push (list :polygon :points poly
                                   :fill (etaf-ui--chart-hex-alpha col 0.42)
                                   :gradient (list :linear (list pad-l pad-t pad-l (+ pad-t ph))
                                                   :to (etaf-ui--chart-hex-alpha col 0.03)))
                             cmds)))
                   (push (list :polyline :points pts :stroke col :line-width 2.0) cmds))
                 (when (<= n 36)
                   (dolist (p pts)
                     (push (list :circle :at (list (nth 0 p) (nth 1 p)) :radius 2.6
                                 :fill bg :stroke col :line-width 1.6)
                           cmds))))
               (cl-incf si))))))
      (push '(:clip nil) cmds)
      (when (and (numberp hover-x) (> cnt 0)
                 (>= hover-x pad-l) (<= hover-x (+ pad-l pw)))
        (let* ((idx (min (1- cnt)
                         (max 0 (round (* (/ (- hover-x pad-l) pw) (max 1 (1- cnt)))))))
               (hx (if (memq type '(bar candlestick))
                       (+ pad-l (* (/ pw (float cnt)) (+ idx 0.5)))
                     (x-px idx cnt)))
               (first-d (plist-get (car norm-series) :data))
               (datum (and (< idx (length first-d)) (nth idx first-d)))
               (val-str (cond
                         ((and (eq type 'candlestick) (listp datum) (>= (length datum) 4))
                          (format "O:%s C:%s"
                                  (etaf-ui--chart-fmt-num (nth 0 datum))
                                  (etaf-ui--chart-fmt-num (nth 3 datum))))
                         ((numberp datum) (etaf-ui--chart-fmt-num datum))
                         (t "")))
               (lbl (and labels (< idx (length labels)) (format "%s " (nth idx labels))))
               (tip (concat (or lbl "") val-str)))
          (push (list :line :from (list hx pad-t) :to (list hx (+ pad-t ph))
                      :stroke (etaf-ui--chart-hex-alpha fg 0.55) :line-width 1.0)
                cmds)
          (when (numberp datum)
            (push (list :circle :at (list hx (y-px datum)) :radius 4.2
                        :fill (plist-get colors :accent) :stroke fg :line-width 1.5)
                  cmds))
          (unless (string-empty-p tip)
            (let* ((tw (+ (* (length tip) 7.5) 14.0))
                   (tx (min (- (+ pad-l pw) tw 2.0) (max pad-l (- hx (* 0.5 tw)))))
                   (ty (+ pad-t 4.0)))
              (push (list :box :at (list tx ty) :size (list tw 20.0) :radius 4.0
                          :fill (etaf-ui--chart-hex-alpha bg 0.92)
                          :stroke (plist-get colors :accent) :line-width 1.0)
                    cmds)
              (push (list :text :at (list (+ tx 7.0) (+ ty 5.0))
                          :text tip :color fg :size 10.0 :align 'left)
                    cmds))))))
    (nreverse cmds)))

(defun etaf-ui--chart-fallback-text (type norm-series title columns)
  "Render deterministic Unicode sparkline text for non-GPU/batch frames."
  (let* ((vals
          (if (eq type 'candlestick)
              (mapcar (lambda (c) (if (and (listp c) (>= (length c) 4)) (nth 3 c) 0.0))
                      (plist-get (car norm-series) :data))
            (plist-get (car norm-series) :data)))
         (nums (cl-remove-if-not #'numberp vals)))
    (if (null nums)
        (format "%s (no data)" (or title (format "%s chart" type)))
      (let* ((lo (apply #'min nums))
             (hi (apply #'max nums))
             (span (max (- hi lo) 1e-6))
             (nblk (1- (length etaf-ui--chart-spark-blocks)))
             (spark (apply #'string
                           (mapcar (lambda (v)
                                     (aref etaf-ui--chart-spark-blocks
                                           (min nblk (max 0 (round (* (/ (- v lo) span) nblk))))))
                                   (cl-subseq nums 0 (min (length nums) (max 4 (- columns 2)))))))
             (hdr (if title (format "%s\n" title) "")))
        (format "%s%s\nmin %s  max %s  (%d pts)"
                hdr spark (etaf-ui--chart-fmt-num lo) (etaf-ui--chart-fmt-num hi)
                (length nums))))))

(etaf-define-component etaf-chart
    (&key type series labels columns rows title (show-grid t) (show-axes t)
          (interactive t) on-select background palette corner-radius id ref class)
  "Render a theme-adaptive GPU vector chart (`line', `area', `bar', `candlestick')."
  :bindings
  ((eff-type (or type 'line))
   (eff-cols (or columns 60))
   (eff-rows (or rows 16))
   (eff-grid (and show-grid (not (eq show-grid 'none))))
   (eff-axes (and show-axes (not (eq show-axes 'none))))
   (eff-inter (and interactive (not (eq interactive 'none))))
   (eff-corner (or corner-radius 6))
   (hover-x (etaf-ref nil))
   (last-w (list (* (or columns 60) 8.0))))
  :validate
  (progn
    (etaf-check-prop :type type
                     (or (null type) (memq type '(line area bar candlestick)))
                     "nil or one of line, area, bar or candlestick" 'etaf-chart)
    (etaf-check-prop :columns columns
                     (or (null columns) (and (integerp columns) (> columns 0)))
                     "nil or a positive integer" 'etaf-chart)
    (etaf-check-prop :rows rows
                     (or (null rows) (and (integerp rows) (> rows 0)))
                     "nil or a positive integer" 'etaf-chart)
    (etaf-check-prop :corner-radius corner-radius
                     (or (null corner-radius)
                         (and (numberp corner-radius) (>= corner-radius 0)))
                     "nil or a non-negative number" 'etaf-chart)
    (etaf-check-prop :on-select on-select
                     (or (null on-select) (functionp on-select))
                     "nil or a function" 'etaf-chart))
  :view
  (let* ((norm (etaf-ui--chart-normalize-series eff-type series))
         (lbls (etaf-ui--reactive-value labels))
         (ttl (etaf-ui--reactive-value title))
         (colors (etaf-ui--chart-resolve-colors background palette))
         (hx (etaf-value hover-x))
         (fb (etaf-ui--chart-fallback-text eff-type norm ttl eff-cols)))
    (etaf-canvas
     :id id :ref ref :class (or class "etaf-chart")
     :columns eff-cols :rows eff-rows
     :corner-radius eff-corner
     :background (plist-get colors :bg)
     :fallback-text fb
     :on-hover (when eff-inter
                 (lambda (ev)
                   (pcase (plist-get ev :type)
                     ((or 'hover-enter 'hover-move)
                      (etaf-set-value hover-x (plist-get ev :x)))
                     ('hover-leave
                      (etaf-set-value hover-x nil)))))
     :on-click (when (functionp on-select)
                 (lambda (ev)
                   (let* ((px (float (or (plist-get ev :x) 0.0)))
                          (w (max 16.0 (car last-w)))
                          (pad-l (if eff-axes 50.0 12.0))
                          (pw (max 16.0 (- w pad-l 14.0)))
                          (first-d (plist-get (car norm) :data))
                          (cnt (length first-d)))
                     (when (and (> cnt 0) (>= px pad-l) (<= px (+ pad-l pw)))
                       (let ((idx (min (1- cnt)
                                       (max 0 (round (* (/ (- px pad-l) pw)
                                                        (max 1 (1- cnt))))))))
                         (funcall on-select
                                  (list :index idx
                                        :label (and lbls (< idx (length lbls)) (nth idx lbls))
                                        :datum (nth idx first-d))))))))
     :draw (lambda (w h)
             (setcar last-w (max 16.0 (float w)))
             (etaf-ui--chart-build-commands
              eff-type norm lbls w h colors hx ttl eff-grid eff-axes)))))

(provide 'etaf-ui-egfx)
;;; etaf-ui-egfx.el ends here
