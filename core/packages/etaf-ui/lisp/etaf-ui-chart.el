;;; etaf-ui-chart.el --- Theme-adaptive GPU vector chart Component -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Declarative vector chart Component (`etaf-ui-chart') supporting `line',
;; `area', `bar' and `candlestick' series over `etaf-canvas', with hover
;; crosshair, click `:on-select' and deterministic Unicode sparkline fallback.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui-primitives)

(defconst etaf-ui--chart-spark-blocks "▁▂▃▄▅▆▇█"
  "Eight-level Unicode sparkline blocks used by `etaf-ui-chart' text fallback.")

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

(defun etaf-ui--chart-theme-color (key fallback)
  "Resolve Theme token KEY to a `#RRGGBB' string, or FALLBACK."
  (let* ((raw (etaf-ui--reactive-value (etaf-inject 'theme)))
         (palette (and (proper-list-p raw) (zerop (% (length raw) 2)) raw))
         (val (or (and palette (plist-member palette key) (plist-get palette key))
                  (plist-get etaf-ui--style-palette key))))
    (or (etaf-color-hex val) fallback)))

(defun etaf-ui--chart-resolve-colors (background palette)
  "Resolve theme-derived chart colors plist from BACKGROUND and PALETTE."
  (let* ((bg (or (etaf-color-hex (etaf-ui--reactive-value background))
                 (etaf-ui--chart-theme-color :ui-panel-bg "#0f172a")))
         (fg (etaf-ui--chart-theme-color :ui-fg "#e2e8f0"))
         (muted (etaf-ui--chart-theme-color :ui-muted-fg "#94a3b8"))
         (grid (etaf-ui--chart-hex-alpha
                (etaf-ui--chart-theme-color :ui-border "#475569") 0.35))
         (accent (etaf-ui--chart-theme-color :ui-accent "#38bdf8"))
         (ok (etaf-ui--chart-theme-color :ui-success-fg "#22c55e"))
         (danger (etaf-ui--chart-theme-color :ui-danger-fg "#ef4444"))
         (warn (etaf-ui--chart-theme-color :ui-warning-fg "#f59e0b"))
         (info (etaf-ui--chart-theme-color :ui-info-fg "#a855f7"))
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
              (setq lo (min lo (float (nth 2 c)))
                    hi (max hi (float (nth 1 c)))))))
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

(defun etaf-ui--chart-y-px (value layout)
  "Map data VALUE onto logical Y pixel coordinate using LAYOUT."
  (let ((min-y (plist-get layout :min-y))
        (span-y (plist-get layout :span-y))
        (pad-t (plist-get layout :pad-t))
        (ph (plist-get layout :ph)))
    (+ pad-t (* ph (- 1.0 (/ (- (float value) min-y) span-y))))))

(defun etaf-ui--chart-x-px (index count layout)
  "Map series INDEX of COUNT points onto logical X pixel coordinate."
  (let ((pad-l (plist-get layout :pad-l))
        (pw (plist-get layout :pw)))
    (if (<= count 1)
        (+ pad-l (* 0.5 pw))
      (+ pad-l (* pw (/ (float index) (1- count)))))))

(defun etaf-ui--chart-axis-commands
    (type labels layout colors title show-grid show-axes)
  "Build title, gridline and axis label draw commands for LAYOUT."
  (let ((min-y (plist-get layout :min-y))
        (span-y (plist-get layout :span-y))
        (pad-l (plist-get layout :pad-l))
        (pad-t (plist-get layout :pad-t))
        (pw (plist-get layout :pw))
        (ph (plist-get layout :ph))
        (fg (plist-get colors :fg))
        (muted (plist-get colors :muted))
        (grid (plist-get colors :grid))
        (cmds nil))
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
                        (etaf-ui--chart-x-px i nl layout))))
              (push (list :text :at (list xp (+ pad-t ph 7.0))
                          :text (format "%s" (nth i labels))
                          :color muted :size 9.5 :align 'center)
                    cmds))))))
    (nreverse cmds)))

(defun etaf-ui--chart-candlestick-commands (candles cnt layout colors)
  "Build candlestick wick and body commands for CANDLES over LAYOUT."
  (let* ((pad-l (plist-get layout :pad-l))
         (pw (plist-get layout :pw))
         (slot (/ pw (float cnt)))
         (bw (max 3.0 (* slot 0.62)))
         (ok (plist-get colors :ok))
         (dn (plist-get colors :danger))
         (cmds nil)
         (i 0))
    (dolist (c candles)
      (when (>= (length c) 4)
        (let* ((op (float (nth 0 c)))
               (hi (float (nth 1 c)))
               (lo (float (nth 2 c)))
               (cl (float (nth 3 c)))
               (col (if (>= cl op) ok dn))
               (cx (+ pad-l (* slot (+ i 0.5))))
               (yh (etaf-ui--chart-y-px hi layout))
               (yl (etaf-ui--chart-y-px lo layout))
               (yo (etaf-ui--chart-y-px op layout))
               (yc (etaf-ui--chart-y-px cl layout))
               (bt (min yo yc))
               (bh (max 1.5 (abs (- yc yo)))))
          (push (list :line :from (list cx yh) :to (list cx yl)
                      :stroke col :line-width 1.4)
                cmds)
          (push (list :box :at (list (- cx (* 0.5 bw)) bt) :size (list bw bh)
                      :fill col)
                cmds)))
      (cl-incf i))
    (nreverse cmds)))

(defun etaf-ui--chart-bar-commands (norm-series cnt layout colors)
  "Build grouped bar commands for NORM-SERIES over LAYOUT."
  (let* ((pad-l (plist-get layout :pad-l))
         (pw (plist-get layout :pw))
         (min-y (plist-get layout :min-y))
         (scols (plist-get colors :series))
         (ns (max 1 (length norm-series)))
         (group-w (/ pw (float cnt)))
         (bar-w (max 2.0 (/ (* group-w 0.72) ns)))
         (base-y (etaf-ui--chart-y-px (max min-y 0.0) layout))
         (cmds nil)
         (si 0))
    (dolist (s norm-series)
      (let ((col (or (plist-get s :color)
                     (nth (mod si (length scols)) scols)))
            (i 0))
        (dolist (v (plist-get s :data))
          (when (numberp v)
            (let* ((bx (+ pad-l (* i group-w) (* group-w 0.14) (* si bar-w)))
                   (yv (etaf-ui--chart-y-px v layout))
                   (top (min yv base-y))
                   (bh (max 1.0 (abs (- base-y yv)))))
              (push (list :box :at (list bx top)
                          :size (list (max 1.5 (- bar-w 1.5)) bh)
                          :radius 2.5 :fill col
                          :gradient (list :linear (list bx top bx (+ top bh))
                                          :to (etaf-ui--chart-hex-alpha col 0.55)))
                    cmds)))
          (cl-incf i)))
      (cl-incf si))
    (nreverse cmds)))

(defun etaf-ui--chart-line-commands (type norm-series layout colors)
  "Build line or area series commands for TYPE and NORM-SERIES."
  (let* ((pad-l (plist-get layout :pad-l))
         (pad-t (plist-get layout :pad-t))
         (ph (plist-get layout :ph))
         (bg (plist-get colors :bg))
         (scols (plist-get colors :series))
         (cmds nil)
         (si 0))
    (dolist (s norm-series)
      (let* ((col (or (plist-get s :color)
                      (nth (mod si (length scols)) scols)))
             (vals (plist-get s :data))
             (n (length vals))
             (pts nil)
             (i 0))
        (dolist (v vals)
          (when (numberp v)
            (push (list (etaf-ui--chart-x-px i n layout)
                        (etaf-ui--chart-y-px v layout))
                  pts))
          (cl-incf i))
        (setq pts (nreverse pts))
        (when (>= (length pts) 2)
          (when (eq type 'area)
            (let ((poly (append (list (list (caar pts) (+ pad-t ph)))
                                pts
                                (list (list (caar (last pts)) (+ pad-t ph))))))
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
      (cl-incf si))
    (nreverse cmds)))

(defun etaf-ui--chart-index-at-x (type px pad-l pw cnt)
  "Map logical X pixel PX in [PAD-L, PAD-L+PW] to data index for chart TYPE."
  (if (memq type '(bar candlestick))
      (min (1- cnt)
           (max 0 (floor (* (/ (- px pad-l) (float pw)) cnt))))
    (min (1- cnt)
         (max 0 (round (* (/ (- px pad-l) (float pw)) (max 1 (1- cnt))))))))

(defun etaf-ui--chart-hover-commands (type norm-series labels cnt hover-x layout colors)
  "Build hover crosshair, focus dot and tooltip commands at HOVER-X."
  (let ((pad-l (plist-get layout :pad-l))
        (pad-t (plist-get layout :pad-t))
        (pw (plist-get layout :pw))
        (ph (plist-get layout :ph)))
    (when (and (numberp hover-x) (> cnt 0)
               (>= hover-x pad-l) (<= hover-x (+ pad-l pw)))
      (let* ((bg (plist-get colors :bg))
             (fg (plist-get colors :fg))
             (accent (plist-get colors :accent))
             (idx (etaf-ui--chart-index-at-x type hover-x pad-l pw cnt))
             (hx (if (memq type '(bar candlestick))
                     (+ pad-l (* (/ pw (float cnt)) (+ idx 0.5)))
                   (etaf-ui--chart-x-px idx cnt layout)))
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
             (tip (concat (or lbl "") val-str))
             (cmds nil))
        (push (list :line :from (list hx pad-t) :to (list hx (+ pad-t ph))
                    :stroke (etaf-ui--chart-hex-alpha fg 0.55) :line-width 1.0)
              cmds)
        (when (numberp datum)
          (push (list :circle :at (list hx (etaf-ui--chart-y-px datum layout))
                      :radius 4.2 :fill accent :stroke fg :line-width 1.5)
                cmds))
        (unless (string-empty-p tip)
          (let* ((tw (+ (* (length tip) 7.5) 14.0))
                 (tx (min (- (+ pad-l pw) tw 2.0) (max pad-l (- hx (* 0.5 tw)))))
                 (ty (+ pad-t 4.0)))
            (push (list :box :at (list tx ty) :size (list tw 20.0) :radius 4.0
                        :fill (etaf-ui--chart-hex-alpha bg 0.92)
                        :stroke accent :line-width 1.0)
                  cmds)
            (push (list :text :at (list (+ tx 7.0) (+ ty 5.0))
                        :text tip :color fg :size 10.0 :align 'left)
                  cmds)))
        (nreverse cmds)))))

(defun etaf-ui--chart-build-commands
    (type norm-series labels w h colors hover-x title show-grid show-axes)
  "Compile `egfx-draw' 2D vector commands for chart TYPE over W x H logical px."
  (let* ((bounds (etaf-ui--chart-data-bounds type norm-series))
         (min-y (nth 0 bounds))
         (max-y (nth 1 bounds))
         (cnt (nth 2 bounds))
         (pad-l (if show-axes 50.0 12.0))
         (pad-t (if title 30.0 12.0))
         (pw (max 16.0 (- w pad-l 14.0)))
         (ph (max 16.0 (- h pad-t (if show-axes 24.0 12.0))))
         (layout (list :min-y min-y
                       :span-y (max (- max-y min-y) 1e-6)
                       :pad-l pad-l :pad-t pad-t :pw pw :ph ph))
         (series-cmds
          (when (> cnt 0)
            (pcase type
              ('candlestick
               (etaf-ui--chart-candlestick-commands
                (plist-get (car norm-series) :data) cnt layout colors))
              ('bar
               (etaf-ui--chart-bar-commands norm-series cnt layout colors))
              ((or 'line 'area)
               (etaf-ui--chart-line-commands type norm-series layout colors))))))
    (append
     (list (list :clear (plist-get colors :bg)))
     (etaf-ui--chart-axis-commands
      type labels layout colors title show-grid show-axes)
     (list (list :clip :at (list pad-l pad-t) :size (list pw ph)))
     series-cmds
     (list '(:clip nil))
     (etaf-ui--chart-hover-commands
      type norm-series labels cnt hover-x layout colors))))

(defun etaf-ui--chart-fallback-text (type norm-series title columns)
  "Render deterministic Unicode sparkline text for non-GPU/batch frames."
  (let* ((raw-data (plist-get (car norm-series) :data))
         (vals (if (eq type 'candlestick)
                   (mapcar (lambda (c)
                             (if (and (listp c) (>= (length c) 4)) (nth 3 c) 0.0))
                           raw-data)
                 raw-data))
         (nums (cl-remove-if-not #'numberp vals)))
    (if (null nums)
        (format "%s (no data)" (or title (format "%s chart" type)))
      (let* ((lo (apply #'min nums))
             (hi (apply #'max nums))
             (span (max (- hi lo) 1e-6))
             (nblk (1- (length etaf-ui--chart-spark-blocks)))
             (shown (cl-subseq nums 0 (min (length nums) (max 4 (- columns 2)))))
             (spark (apply #'string
                           (mapcar (lambda (v)
                                     (let ((idx (round (* (/ (- v lo) span) nblk))))
                                       (aref etaf-ui--chart-spark-blocks
                                             (min nblk (max 0 idx)))))
                                   shown)))
             (hdr (if title (format "%s\n" title) "")))
        (format "%s%s\nmin %s  max %s  (%d pts)"
                hdr spark (etaf-ui--chart-fmt-num lo) (etaf-ui--chart-fmt-num hi)
                (length nums))))))

(defun etaf-ui--chart-click-handler (click-ctx last-w)
  "Build a stable `:on-click' callback reading live state from CLICK-CTX."
  (lambda (ev)
    (let* ((ctx (car click-ctx))
           (on-select (plist-get ctx :on-select)))
      (when (functionp on-select)
        (let* ((px (float (or (plist-get ev :x) 0.0)))
               (w (max 16.0 (car last-w)))
               (pad-l (if (plist-get ctx :axes) 50.0 12.0))
               (pw (max 16.0 (- w pad-l 14.0)))
               (first-d (plist-get (car (plist-get ctx :norm)) :data))
               (cnt (length first-d)))
          (when (and (> cnt 0) (>= px pad-l) (<= px (+ pad-l pw)))
            (let ((idx (etaf-ui--chart-index-at-x
                        (plist-get ctx :type) px pad-l pw cnt))
                  (lbls (plist-get ctx :lbls)))
              (funcall on-select
                       (list :index idx
                             :label (and lbls (< idx (length lbls)) (nth idx lbls))
                             :datum (nth idx first-d))))))))))

(etaf-define-component etaf-ui-chart
    (&key type series labels columns rows title (show-grid t) (show-axes t)
          (interactive t) on-select background palette corner-radius id ref class)
  "Render a theme-adaptive GPU vector chart (`line', `area', `bar', `candlestick')."
  :bindings
  ((hover-x (etaf-ref nil))
   (last-w (list (* (or columns 60) 8.0)))
   (click-ctx (list nil))
   (click-fn (etaf-ui--chart-click-handler click-ctx last-w)))
  :validate
  (progn
    (etaf-check-prop :type type
                     (or (null type) (memq type '(line area bar candlestick)))
                     "nil or one of line, area, bar or candlestick" 'etaf-ui-chart)
    (etaf-check-prop :columns columns
                     (or (null columns) (and (integerp columns) (> columns 0)))
                     "nil or a positive integer" 'etaf-ui-chart)
    (etaf-check-prop :rows rows
                     (or (null rows) (and (integerp rows) (> rows 0)))
                     "nil or a positive integer" 'etaf-ui-chart)
    (etaf-check-prop :corner-radius corner-radius
                     (or (null corner-radius)
                         (and (numberp corner-radius) (>= corner-radius 0)))
                     "nil or a non-negative number" 'etaf-ui-chart)
    (etaf-check-prop :on-select on-select
                     (or (null on-select) (functionp on-select))
                     "nil or a function" 'etaf-ui-chart))
  :render
  (let* ((eff-type (or type 'line))
         (eff-cols (or columns 60))
         (eff-rows (or rows 16))
         (eff-grid (and show-grid (not (eq show-grid 'none))))
         (eff-axes (and show-axes (not (eq show-axes 'none))))
         (eff-inter (and interactive (not (eq interactive 'none))))
         (eff-corner (or corner-radius 6))
         (norm (etaf-ui--chart-normalize-series eff-type series))
         (lbls (etaf-ui--reactive-value labels))
         (ttl (etaf-ui--reactive-value title))
         (colors (etaf-ui--chart-resolve-colors background palette))
         (hx (etaf-value hover-x))
         (fb (etaf-ui--chart-fallback-text eff-type norm ttl eff-cols)))
    (setcar click-ctx (list :type eff-type :on-select on-select
                            :norm norm :lbls lbls :axes eff-axes
                            :interactive eff-inter))
    (etaf-view
     (etaf-canvas
      :id id :ref ref :class (or class "etaf-chart")
      :columns eff-cols :rows eff-rows
      :corner-radius eff-corner
      :background (plist-get colors :bg)
      :fallback-text fb
      :on-hover (when eff-inter
                  (lambda (ev)
                    (when (plist-get (car click-ctx) :interactive)
                      (pcase (plist-get ev :type)
                        ((or 'hover-enter 'hover-move)
                         (etaf-set-value hover-x (plist-get ev :x)))
                        ('hover-leave
                         (etaf-set-value hover-x nil))))))
      :on-click (when on-select click-fn)
      :draw (lambda (w h)
              (setcar last-w (max 16.0 (float w)))
              (etaf-ui--chart-build-commands
               eff-type norm lbls w h colors hx ttl eff-grid eff-axes))))))

(provide 'etaf-ui-chart)
;;; etaf-ui-chart.el ends here
