;;; etaf-ext-export-preview.el --- Live vector export preview workspace -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared export preference persistence and the live vector Export Preview
;; workspace (`etaf-ext-export'), built on `etaf-app-open' (preserving the
;; user's mode-line) with a centered live SVG paper preview alongside reactive
;; pagination, color, margin and page-number controls.

;;; Code:

(require 'cl-lib)
(require 'image)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ext-core)
(require 'etaf-ext-runtime)
(require 'etaf-ext-export-color)
(require 'etaf-ext-export-snapshot)
(require 'etaf-ext-export-svg)
(require 'etaf-ext-export-pdf)

(defconst etaf-ext-export--preview-buffer-name "*ETAF Export Preview*"
  "Buffer name for the interactive vector export preview workspace.")

(defconst etaf-ext-export--pref-storage-key "prefs"
  "Isolated `etaf-ext' storage key for persisted export preferences.")

(defconst etaf-ext-export--margin-presets '(16 28 40)
  "Standard margin presets in PDF points: compact, standard, relaxed.")

(defconst etaf-ext-export--page-mode-ring '(a4 letter single)
  "Cycle order for interactive page-mode switching.")

(defun etaf-ext-export--nearest-margin-preset (val)
  "Map numeric margin VAL to the closest preset margin."
  (let ((n (if (numberp val) (float val) 28.0)))
    (cond
     ((<= n 22.0) 16)
     ((>= n 34.0) 40)
     (t 28))))

(defun etaf-ext-export--default-prefs ()
  "Return fresh export preferences plist derived from `defcustom' defaults."
  (list :page-mode (if (memq etaf-ext-export-default-page-layout
                             etaf-ext-export--page-mode-ring)
                       etaf-ext-export-default-page-layout
                     'a4)
        :theme (if (memq etaf-ext-export-default-theme '(current light))
                   etaf-ext-export-default-theme
                 'current)
        :margin (etaf-ext-export--nearest-margin-preset etaf-ext-export-margin)
        :page-numbers (and etaf-ext-export-page-numbers t)))

(defun etaf-ext-export--live-ctx-p (ctx)
  "Return non-nil when CTX is an active `etaf-ext-export' context."
  (and ctx (etaf-ext-context-p ctx)
       (eq ctx (etaf-ext-context 'etaf-ext-export (etaf-ext-ctx-runtime ctx)))))

(defun etaf-ext-export--load-prefs (&optional ctx)
  "Load saved export preferences from CTX storage, falling back to defaults.
Must be called outside render (in commands or event handlers)."
  (let* ((base (etaf-ext-export--default-prefs))
         (saved (when (etaf-ext-export--live-ctx-p ctx)
                  (etaf-ext-storage-get ctx etaf-ext-export--pref-storage-key
                                        nil))))
    (if (and (listp saved) (keywordp (car saved)))
        (list :page-mode (let ((pm (plist-get saved :page-mode)))
                           (if (memq pm etaf-ext-export--page-mode-ring)
                               pm
                             (plist-get base :page-mode)))
              :theme (let ((th (plist-get saved :theme)))
                       (if (memq th '(current light))
                           th
                         (plist-get base :theme)))
              :margin (etaf-ext-export--nearest-margin-preset
                       (or (plist-get saved :margin) (plist-get base :margin)))
              :page-numbers (if (plist-member saved :page-numbers)
                                (and (plist-get saved :page-numbers) t)
                              (plist-get base :page-numbers)))
      base)))

(defun etaf-ext-export--save-prefs (ctx prefs)
  "Persist PREFS to CTX storage when CTX is attached and live."
  (when (etaf-ext-export--live-ctx-p ctx)
    (etaf-ext-storage-set
     ctx etaf-ext-export--pref-storage-key
     (list :page-mode (plist-get prefs :page-mode)
           :theme (plist-get prefs :theme)
           :margin (plist-get prefs :margin)
           :page-numbers (and (plist-get prefs :page-numbers) t)))))

(defun etaf-ext-export--cycle-ring (cur ring)
  "Return the element after CUR in RING, wrapping to the head."
  (let ((tail (cdr (memq cur ring))))
    (or (car tail) (car ring))))

(defun etaf-ext-export--page-mode-label (mode)
  "Return concise Chinese display label for pagination MODE."
  (pcase mode
    ('a4 "A4")
    ('letter "Letter")
    ('single "单页长图")
    (_ "A4")))

(defun etaf-ext-export--theme-label (theme)
  "Return concise Chinese display label for export THEME."
  (pcase theme
    ('light "亮色打印")
    (_ "跟随主题")))

;;;; Shared Themed Root Component

(etaf-define-component etaf-ext-export--themed-root (&key theme render)
  "Root wrapper providing reactive THEME tokens to export UI subtrees."
  :setup (progn (etaf-theme-provide theme) nil)
  :render (etaf-view (expr (if (functionp render) (funcall render) render))))

;;;; Session State & Operations

(defun etaf-ext-export--preview-ensure-snapshot (session theme &optional force)
  "Return cached rendered snapshot for SESSION and THEME.
When FORCE is non-nil or no snapshot is cached, recaptures the source buffer."
  (let* ((rt (plist-get session :source-rt))
         (cache (plist-get session :snapshots))
         (hit (and (not force) (assq theme cache))))
    (unless (and rt (etaf-runtime-mounted-p rt))
      (signal 'etaf-ext-export-error
              (list "源 ETAF 页面已卸载，无法继续预览")))
    (if hit
        (cdr hit)
      (let ((snap (etaf-ext-export--snapshot-runtime
                   rt :theme theme :font-family etaf-ext-export-font-family)))
        (plist-put session :snapshots
                   (cons (cons theme snap)
                         (assq-delete-all theme (copy-alist cache))))
        snap))))

(defun etaf-ext-export--preview-recompute (session &optional force-snap)
  "Recompute pagination and SVG pages for SESSION into `:state-ref'.
When FORCE-SNAP is non-nil, recaptures the live source buffer first."
  (let* ((state-ref (plist-get session :state-ref))
         (cur (etaf-value state-ref))
         (page-mode (plist-get cur :page-mode))
         (theme (plist-get cur :theme))
         (margin (plist-get cur :margin))
         (page-numbers (plist-get cur :page-numbers))
         (zoom (plist-get cur :zoom))
         (snap (etaf-ext-export--preview-ensure-snapshot
                session theme force-snap))
         (rendered (etaf-ext-export--render-svg-pages
                    snap :page-mode page-mode :margin margin
                    :page-numbers page-numbers))
         (layout (plist-get rendered :layout))
         (svg-pages (plist-get rendered :svg-pages))
         (total (max 1 (length svg-pages)))
         (idx (max 1 (min total (or (plist-get cur :page-index) 1))))
         (doctor (etaf-ext-export--doctor-report))
         (next (list :title (plist-get snap :title)
                     :page-mode page-mode :theme theme
                     :margin margin :page-numbers page-numbers
                     :zoom zoom :page-index idx :total-pages total
                     :layout layout :svg-pages svg-pages
                     :lines (plist-get snap :line-count)
                     :images (length (plist-get snap :images))
                     :snap-lines (plist-get snap :lines)
                     :rsvg-ok (and (plist-get doctor :ready) t))))
    (clrhash (plist-get session :desc-cache))
    (etaf-set-value state-ref next)
    next))

(defun etaf-ext-export--preview-update (session key value)
  "Update preview option KEY to VALUE on SESSION, persisting and refreshing."
  (let* ((state-ref (plist-get session :state-ref))
         (cur (copy-sequence (etaf-value state-ref))))
    (setq cur (plist-put cur key value))
    (when (memq key '(:page-mode :margin))
      (setq cur (plist-put cur :page-index 1)))
    (etaf-set-value state-ref cur)
    (when (memq key '(:page-mode :theme :margin :page-numbers))
      (etaf-ext-export--save-prefs (plist-get session :ctx) cur))
    (if (memq key '(:page-index :zoom))
        cur
      (etaf-ext-export--preview-recompute session nil))))

(defun etaf-ext-export--preview-step-page (session delta)
  "Move preview page index on SESSION by DELTA within bounds."
  (let* ((cur (etaf-value (plist-get session :state-ref)))
         (idx (or (plist-get cur :page-index) 1))
         (total (max 1 (or (plist-get cur :total-pages) 1)))
         (next (max 1 (min total (+ idx delta)))))
    (when (/= next idx)
      (etaf-ext-export--preview-update session :page-index next))))

(defun etaf-ext-export--preview-export (session format)
  "Prompt for destination path and export SESSION's current settings in FORMAT."
  (let* ((rt (plist-get session :source-rt))
         (ctx (plist-get session :ctx))
         (st (etaf-value (plist-get session :state-ref)))
         (ext (if (eq format 'svg) "svg" "pdf")))
    (unless (and rt (etaf-runtime-mounted-p rt))
      (user-error "源 ETAF 页面已关闭，无法导出"))
    (when (and (eq format 'pdf) (not (plist-get st :rsvg-ok)))
      (user-error "未检测到 rsvg-convert，请先安装：%s"
                  (etaf-ext-export--rsvg-install-hint)))
    (let* ((dest (etaf-ext-export--prompt-output-path rt ext))
           (res (if (eq format 'svg)
                    (etaf-ext-export-svg dest
                                         :runtime rt
                                         :page-mode (plist-get st :page-mode)
                                         :theme (plist-get st :theme)
                                         :page-numbers (plist-get st :page-numbers)
                                         :margin (plist-get st :margin))
                  (etaf-ext-export-pdf dest
                                       :runtime rt
                                       :page-mode (plist-get st :page-mode)
                                       :theme (plist-get st :theme)
                                       :page-numbers (plist-get st :page-numbers)
                                       :margin (plist-get st :margin)))))
      (etaf-ext-export--notify-exported ctx res)
      res)))

(defun etaf-ext-export--preview-close (session)
  "Close the export preview workspace for SESSION and return to source buffer."
  (let ((src-buf (plist-get session :source-buf))
        (pbuf (get-buffer etaf-ext-export--preview-buffer-name)))
    (when (and pbuf (etaf-app-buffer etaf-ext-export--preview-buffer-name))
      (etaf-app-close pbuf))
    (when (and (buffer-live-p src-buf) (not noninteractive))
      (let ((win (get-buffer-window src-buf t)))
        (if win (select-window win) (switch-to-buffer src-buf))))))

;;;; Stage & Controls Sub-views

(defun etaf-ext-export--preview-text-lines (snap-lines start-row end-row
                                                       max-lines max-cols)
  "Extract up to MAX-LINES strings from SNAP-LINES [START-ROW, END-ROW).
Each line is truncated to MAX-COLS for text-terminal preview."
  (let ((vec (vconcat snap-lines))
        (out nil)
        (n (length snap-lines)))
    (cl-loop for i from (max 0 start-row) below (min n end-row)
             while (< (length out) max-lines)
             for ln = (aref vec i)
             for text = (mapconcat
                         (lambda (r)
                           (pcase (plist-get r :kind)
                             ('text (or (plist-get r :text) ""))
                             ('image "[矢量图/图像]")
                             ('space " ")
                             (_ "")))
                         (plist-get ln :runs) "")
             for trimmed = (string-trim-right text)
             when (not (string-empty-p (string-trim trimmed)))
             do (push (truncate-string-to-width trimmed max-cols nil nil "…")
                      out))
    (or (nreverse out) '("（本页无可见文本行）"))))

(defun etaf-ext-export--preview-stage-image (session st vp page-svg page-w
                                                     page-h stage-cols
                                                     stage-rows theme)
  "Build graphical SVG `<image>' node for the preview stage."
  (let* ((desk-bg (plist-get theme :ext-surface2))
         (border (plist-get theme :ext-border))
         (dark (eq (plist-get theme :ext-mode) 'dark))
         (shadow (if dark "#000000" "#0f172a"))
         (cw (max 1 (or (plist-get vp :cw) 8)))
         (lh (max 1 (or (plist-get vp :lh) 18)))
         (idx (or (plist-get st :page-index) 1))
         (zoom (or (plist-get st :zoom) 'fit-page))
         (img-rows (if (eq zoom 'fit-width)
                       (let* ((sw (* stage-cols cw))
                              (pad-x (min 14.0 (* sw 0.04)))
                              (avail-w (max 24.0 (- sw (* 2.0 pad-x))))
                              (need-h (+ (* avail-w (/ page-h page-w)) 24.0)))
                         (max stage-rows
                              (min 240 (ceiling (/ need-h (float lh))))))
                     stage-rows))
         (stage-w (* stage-cols cw))
         (stage-h (* img-rows lh))
         (cache-key (list idx (plist-get st :page-mode) (plist-get st :theme)
                          (plist-get st :margin) (plist-get st :page-numbers)
                          stage-w stage-h desk-bg border))
         (desc-cache (plist-get session :desc-cache))
         (desc (or (gethash cache-key desc-cache)
                   (progn
                     (when (>= (hash-table-count desc-cache) 16)
                       (clrhash desc-cache))
                     (puthash cache-key
                              (etaf-ext-export--preview-svg-descriptor
                               page-svg page-w page-h stage-w stage-h
                               desk-bg border shadow)
                              desc-cache)))))
    (etaf-node 'image (list :src desc :columns stage-cols :rows img-rows) nil)))

(defun etaf-ext-export--preview-stage-tty (st page-meta page-w page-h
                                              stage-cols stage-rows theme)
  "Build text-terminal structured paper wireframe fallback for preview stage."
  (let* ((panel-bg (plist-get theme :ext-panel))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (border (plist-get theme :ext-border))
         (idx (or (plist-get st :page-index) 1))
         (total (max 1 (or (plist-get st :total-pages) 1)))
         (sr (or (and page-meta (plist-get page-meta :start-row)) 0))
         (er (or (and page-meta (plist-get page-meta :end-row)) 0))
         (card-w (max 28 (min 64 (- stage-cols 2))))
         (preview-lines (etaf-ext-export--preview-text-lines
                         (plist-get st :snap-lines)
                         sr er (max 4 (- stage-rows 6)) (- card-w 6))))
    (etaf-node
     'column
     (list :width (list 'ch card-w)
           :background-color panel-bg
           :border (list '(px 1) 'solid border)
           :padding '((lh 1) (ch 2))
           :item-gap '(lh 0))
     (append
      (list
       (etaf-node 'text (list :color fg :font-weight 'bold)
                  (list (format "纸张预览（第 %d / %d 页）" idx total)))
       (etaf-node 'text (list :color muted)
                  (list (format "%s · %d × %d pt · 边距 %d pt · 行 %d–%d"
                                (etaf-ext-export--page-mode-label
                                 (plist-get st :page-mode))
                                (round page-w) (round page-h)
                                (or (plist-get st :margin) 28)
                                (1+ sr) (max (1+ sr) er))))
       (etaf-view (etaf-ui-divider :orientation 'horizontal)))
      (mapcar (lambda (line-str)
                (etaf-node 'text (list :color fg) (list line-str)))
              preview-lines)))))

(defun etaf-ext-export--preview-stage-view (session st vp theme wide-p short-p)
  "Build the left/main vector paper preview stage View for SESSION."
  (let* ((desk-bg (plist-get theme :ext-surface2))
         (muted (plist-get theme :ext-muted))
         (cols (or (plist-get vp :cols) 110))
         (rows (or (plist-get vp :rows) 36))
         (idx (or (plist-get st :page-index) 1))
         (total (max 1 (or (plist-get st :total-pages) 1)))
         (layout (plist-get st :layout))
         (page-meta (nth (1- idx) (plist-get layout :pages)))
         (page-svg (nth (1- idx) (plist-get st :svg-pages)))
         (page-w (float (or (plist-get layout :page-w) 595.28)))
         (page-h (float (or (and page-meta (plist-get page-meta :page-h))
                            (plist-get layout :page-h) 841.89)))
         (stage-cols (max 24 (if wide-p (- cols 36 4) (- cols 4))))
         (chrome-rows (+ (if wide-p 4 10) (if short-p 1 3)))
         (stage-rows (max 10 (- rows chrome-rows)))
         (graphic-svg (and (display-graphic-p)
                           (fboundp 'image-type-available-p)
                           (image-type-available-p 'svg)
                           (stringp page-svg)))
         (caption (format "第 %d / %d 页 · %s（%d × %d pt）· %s"
                          idx total
                          (etaf-ext-export--page-mode-label
                           (plist-get st :page-mode))
                          (round page-w) (round page-h)
                          (etaf-ext-export--theme-label (plist-get st :theme))))
         (sheet (if graphic-svg
                    (etaf-ext-export--preview-stage-image
                     session st vp page-svg page-w page-h
                     stage-cols stage-rows theme)
                  (etaf-ext-export--preview-stage-tty
                   st page-meta page-w page-h stage-cols stage-rows theme))))
    (etaf-node
     'column
     (list :flex-basis (if wide-p '(ch 0) 'auto)
           :flex-grow (if wide-p 1 0)
           :width (if wide-p 'auto 'stretch)
           :background-color desk-bg
           :padding '((lh 1) (ch 2))
           :item-gap '(lh 0)
           :cross-align 'center)
     (delq nil
           (list sheet
                 (unless short-p
                   (etaf-node 'box '(:padding-top (lh 1))
                              (list (etaf-node 'text (list :color muted)
                                               (list caption))))))))))

(defun etaf-ext-export--preview-ctrl-row (label short-label seg-view muted
                                                short-p)
  "Wrap SEG-VIEW with LABEL (or SHORT-LABEL when SHORT-P) in MUTED color."
  (if short-p
      (etaf-node 'flex '(:width stretch :align-items center :gap ((lh 0) (ch 1)))
                 (list (etaf-node 'text (list :color muted) (list short-label))
                       seg-view))
    (etaf-node 'column '(:width stretch :item-gap (lh 0))
               (list (etaf-node 'text (list :color muted) (list label))
                     seg-view))))

(defun etaf-ext-export--preview-wide-actions (session rsvg-ok short-p)
  "Build action button cluster for the wide inspector sidebar."
  (let ((pdf-btn (etaf-view
                  (etaf-ui-button
                   :label (if short-p "导出 PDF" "导出 PDF (e)")
                   :variant 'primary :disabled (not rsvg-ok)
                   :pointer (when rsvg-ok 'hand)
                   :on-press (lambda ()
                               (etaf-ext-export--preview-export session 'pdf)))))
        (svg-btn (etaf-view
                  (etaf-ui-button
                   :label (if short-p "导出 SVG" "导出 SVG (s)")
                   :variant 'secondary :pointer 'hand
                   :on-press (lambda ()
                               (etaf-ext-export--preview-export session 'svg)))))
        (ref-btn (etaf-view
                  (etaf-ui-button
                   :label (if short-p "重采" "重新采集页面 (g)")
                   :variant 'ghost :pointer 'hand
                   :on-press (lambda ()
                               (etaf-ext-export--preview-recompute session t))))))
    (if short-p
        (etaf-node 'flex '(:width stretch :align-items center
                           :gap ((lh 0) (ch 1)) :padding-top (lh 1))
                   (list pdf-btn svg-btn ref-btn))
      (etaf-node 'column '(:width stretch :item-gap (lh 1))
                 (list pdf-btn svg-btn ref-btn)))))

(defun etaf-ext-export--preview-wide-controls (session st theme short-p)
  "Build the fixed-width right inspector sidebar View for wide windows."
  (let* ((panel-bg (plist-get theme :ext-panel))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (border (plist-get theme :ext-border))
         (danger (plist-get theme :ext-danger))
         (danger-bg (plist-get theme :ext-danger-soft))
         (page-mode (plist-get st :page-mode))
         (total (max 1 (or (plist-get st :total-pages) 1)))
         (layout (plist-get st :layout))
         (rsvg-ok (plist-get st :rsvg-ok))
         (single-p (eq page-mode 'single))
         (row (lambda (lbl slbl seg)
                (etaf-ext-export--preview-ctrl-row lbl slbl seg muted short-p))))
    (etaf-node
     'column
     (list :width '(ch 36) :flex-shrink 0 :background-color panel-bg
           :border-left (list '(px 1) 'solid border)
           :padding '((lh 1) (ch 2))
           :item-gap (if short-p '(lh 0) '(lh 1)))
     (delq
      nil
      (list
       (etaf-node
        'column '(:width stretch :item-gap (lh 0))
        (delq nil
              (list
               (etaf-node
                'flex '(:width stretch :justify-content space-between
                        :align-items center)
                (list
                 (etaf-node 'text (list :color fg :font-weight 'bold)
                            '("导出设置"))
                 (etaf-view
                  (etaf-ui-badge
                   :text (if rsvg-ok (format "共 %d 页" total) "缺 rsvg-convert")
                   :variant (if rsvg-ok 'info 'danger)))))
               (unless short-p
                 (etaf-node
                  'text (list :color muted)
                  (list (format "%d 行 · %d 图 · %d×%d pt"
                                (or (plist-get st :lines) 0)
                                (or (plist-get st :images) 0)
                                (round (or (plist-get layout :page-w) 595.28))
                                (round (or (plist-get layout :page-h) 841.89)))))))))
       (etaf-view (etaf-ui-divider :orientation 'horizontal))
       (funcall row "分页模式 (m)" "分页"
                (etaf-view
                 (etaf-ui-segmented
                  :value page-mode
                  :options '((a4 . "A4") (letter . "Letter") (single . "单页"))
                  :on-change (lambda (v)
                               (etaf-ext-export--preview-update
                                session :page-mode v)))))
       (funcall row "导出配色 (t)" "配色"
                (etaf-view
                 (etaf-ui-segmented
                  :value (plist-get st :theme)
                  :options '((current . "跟随主题") (light . "亮色打印"))
                  :on-change (lambda (v)
                               (etaf-ext-export--preview-update
                                session :theme v)))))
       (funcall row "页边距 (b)" "边距"
                (etaf-view
                 (etaf-ui-segmented
                  :value (plist-get st :margin)
                  :options '((16 . "紧凑") (28 . "标准") (40 . "宽松"))
                  :on-change (lambda (v)
                               (etaf-ext-export--preview-update
                                session :margin v)))))
       (funcall row (if single-p "页脚页码（单页无页码）" "页脚页码 (#)") "页码"
                (etaf-view
                 (etaf-ui-segmented
                  :value (plist-get st :page-numbers)
                  :disabled single-p
                  :options '((t . "显示") (nil . "隐藏"))
                  :on-change (lambda (v)
                               (etaf-ext-export--preview-update
                                session :page-numbers v)))))
       (unless rsvg-ok
         (etaf-node
          'box (list :width 'stretch :background-color danger-bg
                     :padding '((lh 0) (ch 1)))
          (list (etaf-node
                 'text (list :color danger)
                 (list (format "缺 rsvg-convert，PDF 需安装：%s"
                               (etaf-ext-export--rsvg-install-hint)))))))
       (etaf-view (etaf-ui-divider :orientation 'horizontal))
       (etaf-ext-export--preview-wide-actions session rsvg-ok short-p))))))

(defun etaf-ext-export--preview-narrow-controls (session st theme)
  "Build the compact top controls strip View for narrow windows."
  (let ((panel-bg (plist-get theme :ext-panel))
        (muted (plist-get theme :ext-muted))
        (border (plist-get theme :ext-border))
        (rsvg-ok (plist-get st :rsvg-ok)))
    (etaf-node
     'column
     (list :width 'stretch :background-color panel-bg
           :border-bottom (list '(px 1) 'solid border)
           :padding '((lh 1) (ch 2)) :item-gap '(lh 0))
     (list
      (etaf-node
       'flex '(:width stretch :align-items center :gap ((lh 0) (ch 2))
               :flex-wrap wrap)
       (list
        (etaf-node
         'flex '(:align-items center :gap ((lh 0) (ch 1)))
         (list (etaf-node 'text (list :color muted) '("分页"))
               (etaf-view
                (etaf-ui-segmented
                 :value (plist-get st :page-mode)
                 :options '((a4 . "A4") (letter . "Letter") (single . "单页"))
                 :on-change (lambda (v)
                              (etaf-ext-export--preview-update
                               session :page-mode v))))))
        (etaf-node
         'flex '(:align-items center :gap ((lh 0) (ch 1)))
         (list (etaf-node 'text (list :color muted) '("配色"))
               (etaf-view
                (etaf-ui-segmented
                 :value (plist-get st :theme)
                 :options '((current . "跟随主题") (light . "亮色打印"))
                 :on-change (lambda (v)
                              (etaf-ext-export--preview-update
                               session :theme v))))))))
      (etaf-node
       'flex '(:width stretch :justify-content space-between :align-items center
               :gap ((lh 0) (ch 1)) :padding-top (lh 1))
       (list
        (etaf-node
         'flex '(:align-items center :gap ((lh 0) (ch 1)))
         (list (etaf-node 'text (list :color muted) '("边距"))
               (etaf-view
                (etaf-ui-segmented
                 :value (plist-get st :margin)
                 :options '((16 . "紧凑") (28 . "标准") (40 . "宽松"))
                 :on-change (lambda (v)
                              (etaf-ext-export--preview-update
                               session :margin v))))))
        (etaf-node
         'flex '(:align-items center :gap ((lh 0) (ch 1)))
         (list
          (etaf-view
           (etaf-ui-button
            :label "导出 SVG" :variant 'secondary :pointer 'hand
            :on-press (lambda ()
                        (etaf-ext-export--preview-export session 'svg))))
          (etaf-view
           (etaf-ui-button
            :label "导出 PDF" :variant 'primary :disabled (not rsvg-ok)
            :pointer (when rsvg-ok 'hand)
            :on-press (lambda ()
                        (etaf-ext-export--preview-export session 'pdf))))))))))))

(defun etaf-ext-export--preview-header-bar (st cols theme do-prev do-next
                                               do-zoom do-close)
  "Build top header bar View for the live export preview workspace."
  (let* ((panel-bg (plist-get theme :ext-panel))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (border (plist-get theme :ext-border))
         (idx (or (plist-get st :page-index) 1))
         (total (max 1 (or (plist-get st :total-pages) 1)))
         (zoom (or (plist-get st :zoom) 'fit-page))
         (title (truncate-string-to-width
                 (or (plist-get st :title) "未命名页面")
                 (max 12 (- cols 46)) nil nil "…"))
         (can-prev (> idx 1))
         (can-next (< idx total)))
    (etaf-node
     'flex
     (list :width 'stretch :justify-content 'space-between :align-items 'center
           :background-color panel-bg
           :border-bottom (list '(px 1) 'solid border)
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 2)))
     (list
      (etaf-node
       'flex '(:flex-basis (ch 0) :flex-grow 1 :align-items center
               :gap ((lh 0) (ch 2)))
       (list (etaf-node 'text (list :color fg :font-weight 'bold) '("导出预览"))
             (etaf-node 'text (list :color muted) (list title))))
      (etaf-node
       'flex '(:flex-shrink 0 :align-items center :gap ((lh 0) (ch 1)))
       (list
        (etaf-view
         (etaf-ui-button :label "‹ 上页" :variant 'ghost
                      :disabled (not can-prev) :pointer (when can-prev 'hand)
                      :on-press do-prev))
        (etaf-node 'text (list :color fg :font-weight 'bold)
                   (list (format "%d / %d" idx total)))
        (etaf-view
         (etaf-ui-button :label "下页 ›" :variant 'ghost
                      :disabled (not can-next) :pointer (when can-next 'hand)
                      :on-press do-next))
        (etaf-view
         (etaf-ui-button :label (if (eq zoom 'fit-page) "整页 z" "适宽 z")
                      :variant 'secondary :pointer 'hand :on-press do-zoom))
        (etaf-view
         (etaf-ui-button :label "[×]" :variant 'ghost :pointer 'hand
                      :color muted :padding '((lh 0) (ch 0))
                      :on-press do-close))))))))

(defun etaf-ext-export--preview-keys (session st do-prev do-next do-zoom
                                              do-close)
  "Build keybinding alist for the live export preview root container."
  (let ((do-cycle-mode
         (lambda ()
           (etaf-ext-export--preview-update
            session :page-mode
            (etaf-ext-export--cycle-ring
             (plist-get st :page-mode) etaf-ext-export--page-mode-ring))))
        (do-toggle-theme
         (lambda ()
           (etaf-ext-export--preview-update
            session :theme
            (if (eq (plist-get st :theme) 'current) 'light 'current))))
        (do-cycle-margin
         (lambda ()
           (etaf-ext-export--preview-update
            session :margin
            (etaf-ext-export--cycle-ring
             (plist-get st :margin) etaf-ext-export--margin-presets))))
        (do-toggle-nums
         (lambda ()
           (unless (eq (plist-get st :page-mode) 'single)
             (etaf-ext-export--preview-update
              session :page-numbers (not (plist-get st :page-numbers)))))))
    (list (list "n" do-next "下一页")
          (list "]" do-next "下一页")
          (list "p" do-prev "上一页")
          (list "[" do-prev "上一页")
          (list "z" do-zoom "切换整页/适宽")
          (list "m" do-cycle-mode "切换分页模式")
          (list "t" do-toggle-theme "切换导出配色")
          (list "b" do-cycle-margin "切换页边距")
          (list "#" do-toggle-nums "开关页脚页码")
          (list "e" (lambda () (etaf-ext-export--preview-export session 'pdf))
                "导出 PDF")
          (list "s" (lambda () (etaf-ext-export--preview-export session 'svg))
                "导出 SVG")
          (list "g" (lambda () (etaf-ext-export--preview-recompute session t))
                "重新采集页面")
          (list "q" do-close "关闭预览"))))

(etaf-define-component etaf-ext-export--preview-component (&key session)
  "Reactive root component for the live vector Export Preview workspace."
  :render
  (let* ((st (etaf-value (plist-get session :state-ref)))
         (vp (etaf-value (plist-get session :viewport-ref)))
         (theme (etaf-value (plist-get session :theme-ref)))
         (cols (or (plist-get vp :cols) 110))
         (rows (or (plist-get vp :rows) 36))
         (wide-p (>= cols 92))
         (short-p (< rows 26))
         (panel-bg (plist-get theme :ext-panel))
         (bg (plist-get theme :ext-canvas))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (border (plist-get theme :ext-border))
         (zoom (or (plist-get st :zoom) 'fit-page))
         (do-close (lambda () (etaf-ext-export--preview-close session)))
         (do-prev (lambda () (etaf-ext-export--preview-step-page session -1)))
         (do-next (lambda () (etaf-ext-export--preview-step-page session 1)))
         (do-zoom (lambda ()
                    (etaf-ext-export--preview-update
                     session :zoom
                     (if (eq zoom 'fit-page) 'fit-width 'fit-page))))
         (header (etaf-ext-export--preview-header-bar
                  st cols theme do-prev do-next do-zoom do-close))
         (body
          (if wide-p
              (etaf-node
               'flex '(:width stretch :align-items stretch :gap ((lh 0) (ch 0)))
               (list (etaf-ext-export--preview-stage-view
                      session st vp theme t short-p)
                     (etaf-ext-export--preview-wide-controls
                      session st theme short-p)))
            (etaf-node
             'column '(:width stretch :item-gap (lh 0))
             (list (etaf-ext-export--preview-narrow-controls session st theme)
                   (etaf-ext-export--preview-stage-view
                    session st vp theme nil short-p)))))
         (footer
          (unless short-p
            (etaf-node
             'box (list :width 'stretch :background-color panel-bg
                        :border-top (list '(px 1) 'solid border)
                        :padding '((lh 0) (ch 2)))
             (list
              (etaf-node
               'text (list :color muted)
               (list (if wide-p
                         "n/p 翻页 · z 缩放 · m 分页 · t 配色 · b 边距 · e 导 PDF · s 导 SVG · q 返回"
                       "n/p 翻页 · m 分页 · t 配色 · e PDF · s SVG · q 返回"))))))))
    (etaf-node
     'column
     (list :width 'stretch :background-color bg :color fg :item-gap '(lh 0)
           :on-dismiss do-close
           :keys (etaf-ext-export--preview-keys
                  session st do-prev do-next do-zoom do-close))
     (delq nil (list header body footer)))))

(defun etaf-ext-export--read-viewport (window &optional runtime)
  "Return viewport metrics plist (:cols :rows :cw :lh) for WINDOW and RUNTIME."
  (let* ((dm (and runtime (etaf-runtime-mounted-p runtime)
                  (etaf-display-metrics runtime)))
         (dm-cw (and dm (plist-get dm :char-width)))
         (dm-lh (and dm (plist-get dm :line-height)))
         (pixel-ok (and (numberp dm-cw) (> dm-cw 2)
                        (numberp dm-lh) (> dm-lh 4)))
         (cw (if pixel-ok dm-cw 8))
         (lh (if pixel-ok dm-lh 18))
         (cols (if (window-live-p window) (max 40 (window-body-width window)) 110))
         (rows (if (window-live-p window) (max 14 (window-body-height window)) 36)))
    (list :cols cols :rows rows :cw cw :lh lh)))

(defun etaf-ext-export--open-preview (runtime &optional ctx)
  "Open the live vector Export Preview workspace for mounted RUNTIME.
Optional CTX links persisted preferences and notifications."
  (unless (and runtime (etaf-runtime-mounted-p runtime))
    (signal 'etaf-ext-export-error
            (list "Current buffer is not a mounted ETAF page")))
  (let* ((src-buf (etaf-runtime-buffer runtime))
         (prefs (etaf-ext-export--load-prefs ctx))
         (state-ref (etaf-ref (append (copy-sequence prefs)
                                      (list :zoom 'fit-page :page-index 1))))
         (vp-ref (etaf-ref (etaf-ext-export--read-viewport
                            (selected-window) runtime)))
         (theme-ref (etaf-ref (etaf-ext-theme)))
         (session (list :source-rt runtime :source-buf src-buf :ctx ctx
                        :snapshots nil :desc-cache (make-hash-table :test #'equal)
                        :state-ref state-ref :viewport-ref vp-ref
                        :theme-ref theme-ref))
         (theme-hook
          (lambda (&rest _)
            (when (and (etaf-app-buffer etaf-ext-export--preview-buffer-name)
                       (etaf-ref-p theme-ref))
              (etaf-set-value theme-ref (etaf-ext-theme)))))
         (root-view
          (etaf-node
           'etaf-ext-export--themed-root
           (list :theme theme-ref
                 :render (lambda ()
                           (etaf-node 'etaf-ext-export--preview-component
                                      (list :session session) nil)))
           nil)))
    (etaf-ext-export--preview-recompute session nil)
    (let ((buf (etaf-app-open
                etaf-ext-export--preview-buffer-name
                root-view
                :state session :cursor nil :mode-line t
                :background (lambda ()
                              (plist-get (etaf-value theme-ref) :ext-canvas))
                :foreground (lambda ()
                              (plist-get (etaf-value theme-ref) :ext-fg))
                :meta '(:app etaf-ext-export-preview :kind tool :title "导出预览")
                :display (not noninteractive)
                :on-fit (lambda (win)
                          (let ((prt (etaf-runtime-for-buffer (current-buffer))))
                            (etaf-set-value
                             vp-ref (etaf-ext-export--read-viewport
                                     win (or prt runtime)))))
                :on-close (lambda ()
                            (when (boundp 'enable-theme-functions)
                              (remove-hook 'enable-theme-functions theme-hook))
                            (when (boundp 'disable-theme-functions)
                              (remove-hook 'disable-theme-functions
                                           theme-hook))))))
      (when (boundp 'enable-theme-functions)
        (add-hook 'enable-theme-functions theme-hook))
      (when (boundp 'disable-theme-functions)
        (add-hook 'disable-theme-functions theme-hook))
      buf)))

(defun etaf-ext-export (&optional runtime)
  "Open the live vector Export Preview workspace for mounted RUNTIME."
  (interactive)
  (let* ((rt (etaf-ext-export--resolve-runtime runtime))
         (ctx (or (etaf-ext-context 'etaf-ext-export rt)
                  (and (etaf-ext-info 'etaf-ext-export)
                       (etaf-ext-enabled-p 'etaf-ext-export)
                       (not (etaf-ext-suspended-p 'etaf-ext-export))
                       (etaf-ext-attach 'etaf-ext-export rt)))))
    (etaf-ext-export--open-preview rt ctx)))

(provide 'etaf-ext-export-preview)
;;; etaf-ext-export-preview.el ends here
