;;; etaf-doc-widgets-viz.el --- Shared data-viz & editorial UI widgets -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared editorial visualization and lightweight structural widgets used by
;; both `etaf-md' and `etaf-org': `chart' (`line', `bar', `stacked', `heatmap'),
;; `progress', `keymap' and `breadcrumb'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-ctx)
(require 'etaf-doc-widgets)

;;; ---------------------------------------------------------------------------
;;; Chart (line, bar, stacked, heatmap)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-widget-chart-parse-values (text)
  "Parse numeric tokens from space/comma-separated TEXT."
  (let (values)
    (dolist (token (split-string (or text "") "[ \t,]+" t))
      (when (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" token)
        (push (string-to-number token) values)))
    (nreverse values)))

(defun etaf-doc-widget-chart-parse-series (values-str &optional labels-str)
  "Parse `((LABEL . NUMBER) ...)' series from VALUES-STR and optional LABELS-STR."
  (when (stringp values-str)
    (let* ((sep (if (string-match-p "[:,;\n]" values-str) "[,;\n]+" "[ \t]+"))
           (tokens (mapcar #'string-trim (split-string values-str sep t)))
           (labels (when (and (stringp labels-str) (not (string-blank-p labels-str)))
                     (mapcar #'string-trim (split-string labels-str "," t))))
           (pairs nil)
           (idx 0))
      (dolist (tok tokens (nreverse pairs))
        (cond
         ((string-match "\\`\\([^:]+\\):[ \t]*\\(-?[0-9]+\\(?:\\.[0-9]+\\)?\\)\\'" tok)
          (let ((raw-k (match-string 1 tok)) (raw-v (match-string 2 tok)))
            (push (cons (string-trim raw-k) (string-to-number raw-v)) pairs))
          (setq idx (1+ idx)))
         ((string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" tok)
          (push (cons (or (nth idx labels) (format "#%d" (1+ idx)))
                      (string-to-number tok))
                pairs)
          (setq idx (1+ idx))))))))

(defun etaf-doc-widgets--chart-bar (ctx pairs label unit accent-color req-w)
  "Render horizontal bar chart for PAIRS in CTX."
  (let* ((mx (max 0.001 (float (apply #'max 0.001 (mapcar (lambda (p) (abs (cdr p))) pairs)))))
         (lw (min 18 (max 4 (apply #'max 4 (mapcar (lambda (p) (string-width (car p))) pairs)))))
         (avail (etaf-doc-ctx-available-width ctx))
         (bar-cap (max 8 (- (min avail (or req-w 44)) lw 12)))
         (muted (etaf-doc-ctx-muted ctx))
         (faint (etaf-doc-ctx-faint ctx))
         (suffix (or unit "")))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (append
      (when label
        (list (etaf-node 'text (list :font-weight 'bold) (list label))
              (etaf-node 'text nil (list " "))))
      (mapcar
       (lambda (pair)
         (let* ((name (car pair))
                (val (cdr pair))
                (filled (max 1 (min bar-cap (round (* bar-cap (/ (abs (float val)) mx))))))
                (empty (max 0 (- bar-cap filled)))
                (unit-sep (if (and (not (string-empty-p suffix))
                                   (not (equal suffix "%"))
                                   (not (string-prefix-p " " suffix)))
                              " " ""))
                (val-str (format "%g%s%s" val unit-sep suffix)))
           (etaf-node
            'flex (list :width 'stretch :column-gap '(ch 1))
            (list
             (etaf-node 'box (list :width (list 'ch lw) :flex-shrink 0 :text-align 'right)
                        (list (etaf-node 'text (list :color muted)
                                         (list (truncate-string-to-width name lw)))))
             (etaf-node 'flex (list :column-gap '(ch 0))
                        (delq nil
                              (list
                               (etaf-node 'text (list :color accent-color)
                                          (list (make-string filled ?━)))
                               (when (> empty 0)
                                 (etaf-node 'text (list :color faint)
                                            (list (make-string empty ?─)))))))
             (etaf-node 'text (list :font-weight 'bold) (list val-str))))))
       pairs)))))

(defun etaf-doc-widgets--chart-stacked (ctx pairs label unit req-w)
  "Render proportional stacked bar chart for PAIRS in CTX."
  (let* ((total (max 0.001 (apply #'+ (mapcar (lambda (p) (max 0.0 (float (cdr p)))) pairs))))
         (avail (etaf-doc-ctx-available-width ctx))
         (bar-w (min (max 16 (- avail 6)) (max 16 (or req-w 44))))
         (muted (etaf-doc-ctx-muted ctx))
         (accents (list (etaf-doc-ctx-accent ctx 'primary)
                        (etaf-doc-ctx-accent ctx 'success)
                        (etaf-doc-ctx-accent ctx 'warning)
                        (etaf-doc-ctx-accent ctx 'important)
                        (etaf-doc-ctx-accent ctx 'danger)
                        muted))
         (suffix (or unit ""))
         (segs nil) (legends nil) (used 0) (count (length pairs)))
    (cl-loop for pair in pairs for i from 0
             for color = (nth (mod i (length accents)) accents)
             for val = (max 0.0 (float (cdr pair)))
             for pct = (round (* 100.0 (/ val total)))
             for seg-w = (if (= i (1- count))
                             (max 1 (- bar-w used))
                           (max 1 (min (- bar-w used (max 0 (- count i 1)))
                                       (round (* bar-w (/ val total))))))
             do (setq used (+ used seg-w))
                (push (etaf-node 'text (list :color color) (list (make-string seg-w ?━))) segs)
                (push (etaf-node
                       'flex (list :column-gap '(ch 1))
                       (list (etaf-node 'text (list :color color) (list "■"))
                             (etaf-node 'text nil
                                        (list (cond
                                               ((and (equal suffix "%")
                                                     (<= (abs (- val pct)) 1.0))
                                                (format "%s %g%%" (car pair) (cdr pair)))
                                               ((equal suffix "%")
                                                (format "%s %g%%（占 %d%%）"
                                                        (car pair) (cdr pair) pct))
                                               (t (format "%s %g%s (%d%%)"
                                                          (car pair) (cdr pair) suffix pct)))))))
                      legends))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (delq nil
           (list
            (when label (etaf-node 'text (list :font-weight 'bold) (list label)))
            (etaf-node 'flex (list :width 'stretch :column-gap '(ch 0)) (nreverse segs))
            (etaf-node 'flex (list :width 'stretch :flex-wrap 'wrap :gap '((lh 0) (ch 2)))
                       (nreverse legends)))))))

(defun etaf-doc-widgets--chart-heatmap (ctx values label accent-color &optional shaded)
  "Render 7-column intensity heatmap grid for VALUES in CTX."
  (let* ((lo (apply #'min values))
         (hi (apply #'max values))
         (span (float (- hi lo)))
         (muted (etaf-doc-ctx-muted ctx))
         (faint (etaf-doc-ctx-faint ctx))
         (bg (or (etaf-doc-ctx-color ctx :bg) "#ffffff"))
         (shades (if shaded
                     (vector faint
                             (etaf-color-mix bg accent-color 0.40)
                             (etaf-color-mix bg accent-color 0.72)
                             accent-color)
                   (vector faint accent-color accent-color accent-color)))
         (glyphs (if shaded ["▫" "▪" "▪" "■"] ["░" "▒" "▓" "█"]))
         (rows (seq-partition values 7)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (append
      (when label
        (list (etaf-node 'text (list :font-weight 'bold) (list label))))
      (mapcar
       (lambda (row)
         (etaf-node
          'flex (list :column-gap '(ch 1))
          (mapcar
           (lambda (v)
             (let* ((norm (if (<= span 0.0) 0.5 (/ (- v lo) span)))
                    (idx (min 3 (max 0 (floor (* norm 3.99))))))
               (etaf-node 'text (list :color (aref shades idx))
                          (list (concat (aref glyphs idx) (aref glyphs idx))))))
           row)))
       rows)
      (list
       (etaf-node
        'flex (list :column-gap '(ch 1))
        (if shaded
            (list (etaf-node 'text (list :color muted) '("少"))
                  (etaf-node 'text (list :color (aref shades 0)) '("▫▫"))
                  (etaf-node 'text (list :color (aref shades 1)) '("▪▪"))
                  (etaf-node 'text (list :color (aref shades 2)) '("▪▪"))
                  (etaf-node 'text (list :color (aref shades 3)) '("■■"))
                  (etaf-node 'text (list :color muted) '("多")))
          (list (etaf-node 'text (list :color muted) '("少"))
                (etaf-node 'text (list :color faint) '("░░"))
                (etaf-node 'text (list :color accent-color) '("▒▒ ▓▓ ██"))
                (etaf-node 'text (list :color muted) '("多"))))))))))

(defconst etaf-doc-widgets--braille-bits
  [[#x01 #x02 #x04 #x40]
   [#x08 #x10 #x20 #x80]]
  "Unicode Braille dot bitmasks indexed by `[DX][DY]'.")

(defun etaf-doc-widgets--braille-rows (values width height)
  "Rasterize numeric VALUES into HEIGHT braille strings of WIDTH cells."
  (let* ((w (max 2 width))
         (h (max 1 height))
         (pw (* 2 w))
         (ph (* 4 h))
         (n (length values))
         (lo (float (apply #'min values)))
         (hi (float (apply #'max values)))
         (span (if (= hi lo) 1.0 (- hi lo)))
         (cells (make-hash-table :test #'equal))
         (pts (cl-loop for v in values for i from 0
                       collect
                       (cons (if (<= n 1) 0
                               (round (* (1- pw) (/ (float i) (1- n)))))
                             (round (* (1- ph) (- 1.0 (/ (- (float v) lo) span))))))))
    (cl-flet ((plot (x y)
                (let* ((cx (min (1- w) (max 0 (/ x 2))))
                       (cy (min (1- h) (max 0 (/ y 4))))
                       (bit (aref (aref etaf-doc-widgets--braille-bits (mod x 2))
                                  (mod y 4)))
                       (cell (cons cx cy)))
                  (puthash cell (logior (gethash cell cells 0) bit) cells))))
      (if (= (length pts) 1)
          (plot (caar pts) (cdar pts))
        (cl-loop for (p0 . rest) on pts while rest do
                 (let* ((p1 (car rest))
                        (x0 (car p0)) (y0 (cdr p0))
                        (x1 (car p1)) (y1 (cdr p1))
                        (steps (max 1 (abs (- x1 x0)) (abs (- y1 y0)))))
                   (dotimes (s (1+ steps))
                     (let ((frac (/ (float s) steps)))
                       (plot (round (+ x0 (* (- x1 x0) frac)))
                             (round (+ y0 (* (- y1 y0) frac))))))))))
    (cl-loop for row below h
             collect
             (apply #'string
                    (cl-loop for col below w
                             collect (+ #x2800 (gethash (cons col row) cells 0)))))))

(defun etaf-doc-widgets--braille-chart-fallback (ctx props accent-col)
  "Render headless `braille-chart' View in CTX from PROPS and ACCENT-COL."
  (let* ((vals (plist-get props :values))
         (w (max 2 (or (plist-get props :width) 40)))
         (h (max 1 (or (plist-get props :height) 6)))
         (label (plist-get props :label))
         (mono (or (etaf-doc-ctx-mono ctx) "monospace"))
         (rows (and vals (etaf-doc-widgets--braille-rows vals w h))))
    (etaf-node
     'column (list :width (list 'ch w) :item-gap '(lh 0))
     (append
      (when label
        (list (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                         (list label))))
      (mapcar (lambda (row)
                (etaf-node 'text (list :font-family mono :color accent-col)
                           (list row)))
              rows)))))

(defun etaf-doc-widget-chart-view (ctx kind series &optional opts)
  "Render chart of KIND (`line', `bar', `stacked', `heatmap') for SERIES in CTX.
SERIES is `((LABEL . NUMBER) ...)'.  OPTS accepts `:label', `:unit', `:accent',
`:width', `:height', `:line-style' (`braille' or `box'), `:shaded-heatmap'."
  (let* ((label (or (plist-get opts :label) (etaf-doc-ctx-attr ctx :label)))
         (unit (or (plist-get opts :unit) (etaf-doc-ctx-attr ctx :unit) ""))
         (accent-col (or (plist-get opts :accent)
                         (etaf-doc-ctx-accent ctx (or (etaf-doc-ctx-attr ctx :accent) 'primary))))
         (req-w (or (plist-get opts :width) (etaf-doc-ctx-attr ctx :width) 44))
         (req-h (or (plist-get opts :height) (etaf-doc-ctx-attr ctx :height) 6)))
    (pcase kind
      ('bar (etaf-doc-widgets--chart-bar ctx series label unit accent-col req-w))
      ('stacked (etaf-doc-widgets--chart-stacked ctx series label unit req-w))
      ('heatmap (etaf-doc-widgets--chart-heatmap
                 ctx (mapcar #'cdr series) label accent-col
                 (plist-get opts :shaded-heatmap)))
      (_
       (if (eq (plist-get opts :line-style) 'braille)
           (let ((props (list :values (mapcar #'cdr series)
                              :width req-w :height req-h :label label)))
             (or (etaf-doc-ctx-component ctx 'braille-chart props)
                 (etaf-doc-widgets--braille-chart-fallback ctx props accent-col)))
         (etaf-doc-widget-line-chart
          (etaf-doc-ctx-palette ctx) series (etaf-doc-ctx-available-width ctx)
          (list :label label :unit unit :accent accent-col
                :width req-w :height (max 3 req-h)
                :mono-family (etaf-doc-ctx-mono ctx))))))))

;;; ---------------------------------------------------------------------------
;;; Progress, Keymap & Breadcrumb
;;; ---------------------------------------------------------------------------

(defun etaf-doc-widget-progress-parse-row (line &optional allow-bare-number)
  "Parse LINE as `(LABEL VALUE MAX PERCENT DISPLAY)' for `progress', or nil."
  (let ((s (string-trim (or line ""))))
    (cond
     ((string-match "\\`\\(.+?\\)[ \t]*[:：][ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)[ \t]*/[ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\'" s)
      (let* ((raw-lbl (match-string 1 s))
             (raw-val (match-string 2 s))
             (raw-mx (match-string 3 s))
             (lbl (string-trim raw-lbl))
             (val (string-to-number raw-val))
             (mx (max 0.001 (float (string-to-number raw-mx))))
             (pct (min 100 (max 0 (round (* 100.0 (/ (float val) mx)))))))
        (list lbl val mx pct (format "%d%%  (%s/%s)" pct raw-val raw-mx))))
     ((string-match (if allow-bare-number
                        "\\`\\(.+?\\)[ \t]*[:：][ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)%?\\'"
                      "\\`\\(.+?\\)[ \t]*[:：][ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)%\\'")
                    s)
      (let* ((raw-lbl (match-string 1 s))
             (raw-val (match-string 2 s))
             (lbl (string-trim raw-lbl))
             (val (min 100 (max 0 (string-to-number raw-val))))
             (pct (round val)))
        (list lbl val 100 pct (format "%d%%" pct))))
     (t nil))))

(defun etaf-doc-widget-progress-view (ctx rows &optional opts)
  "Render progress bar group for ROWS in CTX."
  (if (null rows)
      (etaf-doc-widget-notice
       (etaf-doc-ctx-palette ctx)
       (or (plist-get opts :empty-error) "progress 需要 value 属性或「标签 : 数值%」列表")
       'danger)
    (etaf-doc-widget-progress-bars
     (etaf-doc-ctx-palette ctx) rows (etaf-doc-ctx-available-width ctx)
     (list :title (plist-get opts :title)
           :accent (or (plist-get opts :accent)
                       (etaf-doc-ctx-accent ctx 'primary))))))

(defun etaf-doc-widgets--keymap-chord-nodes (ctx chord)
  "Render key CHORD into filled keycap pills keeping `/' plain."
  (let* ((mono (etaf-doc-ctx-mono ctx))
         (ink (etaf-doc-ctx-ink ctx))
         (faint (etaf-doc-ctx-faint ctx))
         (cap-bg (or (etaf-doc-ctx-color ctx :panel2)
                     (etaf-doc-ctx-surface ctx 'raised)))
         (trimmed (string-trim chord))
         (alts (if (string-match-p "[^ \t][ \t]+/[ \t]+[^ \t]" trimmed)
                   (split-string trimmed "[ \t]+/[ \t]+" t)
                 (list trimmed)))
         (nodes nil))
    (cl-loop for alt in alts for alt-idx from 0 do
             (when (> alt-idx 0)
               (push (etaf-node 'text (list :color faint) (list " / ")) nodes))
             (let ((tokens (split-string (string-trim alt) "[ \t]+" t)))
               (cl-loop for tok in tokens for tok-idx from 0 do
                        (when (> tok-idx 0)
                          (push (etaf-node 'text nil (list " ")) nodes))
                        (push (etaf-node 'text
                                         (list :font-family mono :color ink
                                               :background-color cap-bg :font-weight 'bold)
                                         (list (format " %s " tok)))
                              nodes))))
    (etaf-node 'flex (list :align-items 'center) (nreverse nodes))))

(defun etaf-doc-widgets--keymap-chord-width (chord)
  "Return rendered cell width of key CHORD including keycap padding."
  (let* ((trimmed (string-trim (or chord "")))
         (alts (if (string-match-p "[^ \t][ \t]+/[ \t]+[^ \t]" trimmed)
                   (split-string trimmed "[ \t]+/[ \t]+" t)
                 (list trimmed)))
         (w (* 3 (max 0 (1- (length alts))))))
    (dolist (alt alts w)
      (let ((tokens (split-string (string-trim alt) "[ \t]+" t)))
        (setq w (+ w (max 0 (1- (length tokens)))))
        (dolist (tok tokens)
          (setq w (+ w 2 (string-width tok))))))))

(defun etaf-doc-widget-keymap-view (ctx pairs &optional opts)
  "Render borderless editorial keymap table for PAIRS `((CHORD . DESC) ...)'."
  (let* ((title (or (plist-get opts :title) (etaf-doc-ctx-attr ctx :title)))
         (req-cols (or (etaf-doc-ctx-attr ctx :columns) 2))
         (avail (etaf-doc-ctx-available-width ctx))
         (cols (if (< avail 60) 1 (min req-cols 2)))
         (col-gap (if (< avail 80) '(ch 2) '(ch 3)))
         (key-w (min 18 (max 8 (if pairs
                                   (apply #'max 8
                                          (mapcar (lambda (p)
                                                    (etaf-doc-widgets--keymap-chord-width (car p)))
                                                  pairs))
                                 8))))
         (muted (etaf-doc-ctx-muted ctx))
         (line (etaf-doc-ctx-hairline ctx)))
    (if (null pairs)
        (etaf-doc-widget-notice
         (etaf-doc-ctx-palette ctx)
         (or (plist-get opts :empty-error) "keymap 需要「快捷键 : 说明」列表")
         'danger)
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (append
        (when title
          (list (etaf-node 'text (list :font-weight 'bold) (list title))
                (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil)))
        (cl-loop for row in (seq-partition pairs cols)
                 for row-idx from 0
                 collect
                 (etaf-node
                  'flex (list :width 'stretch :column-gap col-gap :align-items 'start
                              :border-top (when (= row-idx 0) line)
                              :border-bottom line)
                  (cl-loop for pair in row
                           collect
                           (etaf-node
                            'flex (list :flex-basis '(ch 0) :flex-grow 1 :width 'stretch
                                        :align-items 'start :column-gap '(ch 1))
                            (list
                             (etaf-node 'box (list :width (list 'ch key-w) :flex-shrink 0
                                                   :translate 'no)
                                        (list (etaf-doc-widgets--keymap-chord-nodes
                                               ctx (car pair))))
                             (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                                        (list (etaf-node 'text (list :color muted)
                                                         (list (cdr pair)))))))))))))))

(defun etaf-doc-widget-breadcrumb-view (ctx items &optional opts)
  "Render inline breadcrumb trail for ITEMS `((LABEL . URL-OR-NIL) ...)'."
  (let* ((sep (or (plist-get opts :separator) (etaf-doc-ctx-attr ctx :separator) "›"))
         (last-idx (1- (length items)))
         (faint (etaf-doc-ctx-faint ctx))
         (muted (etaf-doc-ctx-muted ctx))
         (ink (etaf-doc-ctx-ink ctx))
         (nodes nil))
    (cl-loop for item in items for idx from 0 do
             (when (> idx 0)
               (push (etaf-node 'text (list :color faint) (list (format " %s " sep))) nodes))
             (let ((lbl (car item))
                   (url (cdr item))
                   (is-last (= idx last-idx)))
               (push
                (cond
                 ((and url (not is-last))
                  (etaf-doc-ctx-leaf-button
                   ctx lbl (lambda () (etaf-doc-ctx-follow-link ctx url))
                   :role 'link :help url))
                 (is-last
                  (etaf-node 'text (list :color ink :font-weight 'bold) (list lbl)))
                 (t
                  (etaf-node 'text (list :color muted) (list lbl))))
                nodes)))
    (etaf-node 'flex (list :width 'stretch :flex-wrap 'wrap :align-items 'center)
               (nreverse nodes))))

(provide 'etaf-doc-widgets-viz)
;;; etaf-doc-widgets-viz.el ends here
