;;; etaf-gpu-mvp-example.el --- Pure-ETAF GPU fusion MVP (zero egfx code) -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; End-to-end MVP proving that a 100% pure ETAF application (zero `egfx-*'
;; calls, zero C/shader knowledge) renders natively on the GPU via
;; `:renderer 'gpu' and falls back cleanly to `:renderer 'text' using the
;; exact same View definition.
;;
;; Run:
;;   M-x etaf-gpu-mvp-open       ;; GPU renderer (Native GPU SDF + Native Text + Native Image)
;;   M-x etaf-gpu-mvp-open-text  ;; Same View with classic Emacs text renderer

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-gpu)

(defconst etaf-gpu-mvp-buffer-name "*ETAF GPU Fusion MVP*"
  "Buffer name opened by `etaf-gpu-mvp-open'.")

(defconst etaf-gpu-mvp-text-buffer-name "*ETAF Fusion Text Compare*"
  "Buffer name opened by `etaf-gpu-mvp-open-text'.")

(defconst etaf-gpu-mvp--accents
  '((cyan    :label "Cyan 青蓝"    :primary "#38bdf8" :dark "#0c4a6e" :grad-a "#0ea5e9" :grad-b "#1e3a8a")
    (violet  :label "Violet 紫光"  :primary "#a78bfa" :dark "#3b0764" :grad-a "#8b5cf6" :grad-b "#312e81")
    (emerald :label "Emerald 翠绿" :primary "#34d399" :dark "#064e3b" :grad-a "#10b981" :grad-b "#115e59"))
  "Accent themes toggled reactively in the MVP.")

(defconst etaf-gpu-mvp--initial-tasks
  '(("⚡ 增量场景树 Delta RPC"       "O(1) 单节点属性更新，跳过 buffer 文本写入" "DONE")
    ("🔤 平台原生统一排版测量"       "中英文 + Bold + Italic + Color Emoji 像素对齐" "DONE")
    ("🖼️ 平台原生高清图像解码"       "绕过 1 行 SVG 切片，GPU 原生圆角采样" "DONE")
    ("🌗 SDF 柔和投影与渐变"         "解析高斯阴影 + 线性渐变零额外 Pass" "DONE")
    ("🖱️ 像素命中与系统手型光标"     "跨分屏点击自动激活窗口 + 原生光标切换" "DONE")
    ("📜 裁剪容器 O(1) 滚动"         "仅改 Group ty 偏移，不重排子项" "DONE")
    ("⌨️ Tab 焦点环与原生键盘"       "保留 Emacs 键位与 Ebox 焦点导航" "DONE")
    ("🧩 零 egfx 依赖纯 ETAF 视图"   "同一套 View 无缝切换 :renderer gpu / text" "DONE")
    ("🧪 5000 节点增量基准验证"      "单节点改色 / Group 位移 < 0.5 ms" "LIVE")
    ("🎯 弹窗 z-index 严格合成"      "Modal 覆盖背景形状与文字不穿透" "READY")
    ("🌈 动态透明度与位移变换"       "子树 :opacity + :transform 硬件合成" "READY")
    ("🔌 零残留生命周期清理"         "关 buffer 后 0 泄漏 Canvas / Surface" "READY"))
  "Scrollable feature checklist items displayed in the MVP.")

(defun etaf-gpu-mvp--sample-image ()
  "Locate a real PNG asset in the repository for the Retina image card, or nil."
  (let* ((base (or load-file-name buffer-file-name
                   (locate-library "etaf")))
         (dir (and base (file-name-directory base)))
         (candidates
          (when dir
            (list (expand-file-name "../../etaf-manual/site/public/og/landing.png" dir)
                  (expand-file-name "../etaf-manual/site/public/og/landing.png" dir)))))
    (cl-find-if (lambda (p) (and p (file-readable-p p))) candidates)))

(defun etaf-gpu-mvp--accent-spec (idx)
  "Return accent plist at modulo index IDX."
  (cdr (nth (mod idx (length etaf-gpu-mvp--accents)) etaf-gpu-mvp--accents)))

(etaf-define-component etaf-gpu-mvp-task-row
    (&key index title desc tag selected-ref done-ref accent-ref)
  "One interactive row inside the scrollable feature checklist."
  :view
  (flex
   :tab-index 0
   :pointer 'hand
   :flex-direction 'row
   :justify-content 'space-between
   :padding '((lh 0) (px 8))
   :border-radius '(px 6)
   :background-color (expr (if (= index (etaf-value selected-ref)) "#1e293b" "#0f172a"))
   :hover-style '(:background-color "#1e3a5f")
   :on-press
   (lambda ()
     (etaf-set-value selected-ref index)
     (etaf-update-value
      done-ref
      (lambda (cur)
        (if (memq index cur) (remq index cur) (cons index cur)))))
   (box :color (expr (if (memq index (etaf-value done-ref)) "#e2e8f0" "#64748b"))
        :text-decoration-line (expr (if (memq index (etaf-value done-ref)) 'none 'line-through))
        (text (expr (format "%s  %s · %s"
                            (if (memq index (etaf-value done-ref)) "☑" "☐")
                            title desc))))
   (box :font-weight 'bold
        :color (expr (if (memq index (etaf-value done-ref))
                         (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-ref)) :primary)
                       "#f59e0b"))
        (text (expr tag)))))

(etaf-define-component etaf-gpu-mvp-app (&key renderer-label)
  "Pure-ETAF GPU Fusion MVP workspace (zero `egfx-*' code)."
  :bindings
  ((count (etaf-ref 1 :name 'mvp-count))
   (accent-idx (etaf-ref 0 :name 'mvp-accent))
   (dimmed (etaf-ref nil :name 'mvp-dimmed))
   (lifted (etaf-ref nil :name 'mvp-lifted))
   (selected-row (etaf-ref 0 :name 'mvp-selected))
   (completed-rows (etaf-ref '(0 1 2 3 4 5 6 7) :name 'mvp-done))
   (telemetry-tick (etaf-ref 0 :name 'mvp-telemetry))
   (sample-img (etaf-gpu-mvp--sample-image)))
  :setup
  (let ((buf (current-buffer)))
    (etaf-on-mounted
     (lambda ()
       (run-at-time 0.05 nil
                    (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf
                          (etaf-update-value telemetry-tick #'1+))))))))
  :view
  (column
   :width 'stretch
   :background-color "#0b1120"
   :color "#e2e8f0"
   :padding '((lh 1) (px 20))
   :item-gap '(lh 1)
   ;; ── Hero Banner (Linear Gradient + SDF Shadow + CJK + Bold/Italic + Emoji) ──
   (flex
    :flex-direction 'row
    :justify-content 'space-between
    :align-items 'center
    :padding '((lh 1) (px 18))
    :border-radius '(px 12)
    :background-color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :dark))
    :background-gradient (expr
                          (let ((acc (etaf-gpu-mvp--accent-spec (etaf-value accent-idx))))
                            (list :angle 135
                                  :from (plist-get acc :grad-a)
                                  :to "#0f172a")))
    :box-shadow '(:x 0 :y 8 :blur 22 :color "#00000077")
    (column
     (box :font-weight 'bold :color "#ffffff"
          (text "🚀 ETAF × EGFX 深度融合 MVP"))
     (box :font-style 'italic :color "#cbd5e1"
          (text "Pure ETAF View · Native GPU SDF + Native Text Atlas · 零底层 egfx 代码")))
    (column
     :cross-align 'end
     (box :padding '((lh 0) (px 10))
          :border-radius '(px 10)
          :background-color "#0f172a"
          :border (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
          :color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
          :font-weight 'bold
          (text (expr (format "Renderer: %s" renderer-label))))
     (box :color "#cbd5e1"
          (text (expr (format "Clicks: %d · Checked: %d/%d · Buffer: %d B"
                              (etaf-value count)
                              (length (etaf-value completed-rows))
                              (length etaf-gpu-mvp--initial-tasks)
                              (buffer-size)))))))
   ;; ── Interactive Action Toolbar (Hover Style + Shadow + Lift + Tab Focus) ──
   (flex
    :flex-direction 'row
    :flex-wrap 'wrap
    :column-gap '(px 10)
    :row-gap '(lh 1)
    (box :ref 'btn-inc
         :tab-index 0 :pointer 'hand
         :padding '((px 4) (px 14)) :border-radius '(px 8)
         :background-color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
         :color "#0b1120" :font-weight 'bold
         :box-shadow '(:x 0 :y 4 :blur 12 :color "#00000055")
         :hover-style '(:background-color "#ffffff"
                        :transform (:ty -1)
                        :box-shadow (:x 0 :y 6 :blur 16 :color "#38bdf866"))
         :on-press (lambda () (etaf-update-value count #'1+))
         (text "+1 增量计数"))
    (box :ref 'btn-dec
         :tab-index 0 :pointer 'hand
         :padding '((px 4) (px 14)) :border-radius '(px 8)
         :background-color "#1e293b" :color "#e2e8f0"
         :border "#334155"
         :hover-style '(:background-color "#334155" :border-color "#64748b"
                        :transform (:ty -1))
         :on-press (lambda () (etaf-update-value count (lambda (v) (max 0 (1- v)))))
         (text "-1 减一"))
    (box :ref 'btn-accent
         :tab-index 0 :pointer 'hand
         :padding '((px 4) (px 14)) :border-radius '(px 8)
         :background-color "#1e293b"
         :color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
         :border (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
         :hover-style '(:background-color "#0f172a" :transform (:ty -1))
         :on-press (lambda () (etaf-update-value accent-idx #'1+))
         (text (expr (format "🎨 主题: %s"
                             (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :label)))))
    (box :ref 'btn-dim
         :tab-index 0 :pointer 'hand
         :padding '((px 4) (px 14)) :border-radius '(px 8)
         :background-color (expr (if (etaf-value dimmed) "#475569" "#1e293b"))
         :color "#e2e8f0" :border "#334155"
         :hover-style '(:background-color "#334155")
         :on-press (lambda () (etaf-update-value dimmed #'not))
         (text (expr (if (etaf-value dimmed) "🌗 恢复透明度" "🌗 半透明卡片"))))
    (box :ref 'btn-lift
         :tab-index 0 :pointer 'hand
         :padding '((px 4) (px 14)) :border-radius '(px 8)
         :background-color (expr (if (etaf-value lifted) "#475569" "#1e293b"))
         :color "#e2e8f0" :border "#334155"
         :hover-style '(:background-color "#334155")
         :on-press (lambda () (etaf-update-value lifted #'not))
         (text (expr (if (etaf-value lifted) "📐 复位缩放" "📐 GPU 缩放卡片"))))
    (box :ref 'btn-reset
         :tab-index 0 :pointer 'hand
         :padding '((px 4) (px 12)) :border-radius '(px 8)
         :background-color "#1e293b" :color "#94a3b8"
         :border "#334155"
         :hover-style '(:background-color "#7f1d1d" :color "#fecaca")
         :on-press (lambda ()
                     (etaf-set-value count 1)
                     (etaf-set-value accent-idx 0)
                     (etaf-set-value dimmed nil)
                     (etaf-set-value lifted nil))
         (text "🔄 Reset")))
   ;; ── 3-Column KPI Grid (Shadows + Left Accent Bar + Opacity/Transform + Native Image) ──
   (grid
    :grid-template-columns '((fr 1) (fr 1) (fr 1))
    :column-gap '(px 14)
    ;; Card 1: Single-Node Incremental Counter
    (column
     :padding '((lh 1) (px 14))
     :border-radius '(px 10)
     :background-color "#131c31"
     :border-left-width '(px 3)
     :border-left-style 'solid
     :border-left-color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
     :box-shadow '(:x 0 :y 6 :blur 16 :color "#00000055")
     (box :color "#94a3b8" (text "增量更新计数 (Single-Node Delta)"))
     (box :ref 'counter-readout
          :font-weight 'bold
          :color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
          (text (expr (let ((c (etaf-value count)))
                        (format "⚡ Count = %d  (Squared = %d)" c (* c c))))))
     (box :color "#64748b" (text "点击 +1 只重绘变更节点，零全树重传")))
    ;; Card 2: Opacity & Transform GPU Subtree Demo
    (column
     :ref 'fx-card
     :padding '((lh 1) (px 14))
     :border-radius '(px 10)
     :background-color "#131c31"
     :border "#1e293b"
     :opacity (expr (if (etaf-value dimmed) 0.45 1.0))
     :transform (expr (if (etaf-value lifted) '(:tx 4 :ty -3 :scale 1.02) '(:tx 0 :ty 0 :scale 1.0)))
     :box-shadow (expr (if (etaf-value lifted)
                           '(:x 0 :y 12 :blur 24 :color "#38bdf844")
                         '(:x 0 :y 6 :blur 16 :color "#00000055")))
     (box :font-weight 'bold :color "#f8fafc"
          (text "🎨 子树 Opacity & Transform"))
     (box :color "#94a3b8"
          (text (expr (format "opacity=%.2f  scale=%s"
                              (if (etaf-value dimmed) 0.45 1.0)
                              (if (etaf-value lifted) "1.02" "1.00")))))
     (box :color "#38bdf8" :text-decoration-line 'underline
          (text "粗体 / 斜体 / 下划线 / 🔥🧩✨")))
    ;; Card 3: Native High-DPI Image Decoding (No 1-row SVG Slicing)
    (column
     :padding '((lh 1) (px 14))
     :border-radius '(px 10)
     :overflow 'hidden
     :background-color "#131c31"
     :border "#1e293b"
     :box-shadow '(:x 0 :y 6 :blur 16 :color "#00000055")
     (box :font-weight 'bold :color "#f8fafc" (text "🖼️ Native High-DPI Image"))
     (when sample-img
       (box :border-radius '(px 6) :overflow 'hidden
            (image :src sample-img :columns 26 :rows 6)))))
   ;; ── Bottom Split: Scrollable Clipped Task List + Live Telemetry ──
   (flex
    :flex-direction 'row
    :column-gap '(px 14)
    (column
     :flex-grow 3 :flex-basis '(px 0)
     :padding '((lh 1) (px 14))
     :border-radius '(px 10)
     :background-color "#131c31"
     :border "#1e293b"
     :box-shadow '(:x 0 :y 6 :blur 16 :color "#00000055")
     (box :font-weight 'bold :color "#f8fafc"
          (text "📜 可滚动清单 (overflow: scroll · 滚轮裁剪 + 点击勾选)"))
     (column
      :ref 'task-scroller
      :height '(lh 7)
      :overflow 'scroll
      :background-color "#0f172a"
      :border-radius '(px 8)
      :padding '((lh 0) (px 8))
      (expr
       (cl-loop for item in etaf-gpu-mvp--initial-tasks
                for idx from 0
                collect
                (let ((i idx)
                      (title (nth 0 item))
                      (desc (nth 1 item))
                      (tag (nth 2 item)))
                  (etaf-view
                   (etaf-gpu-mvp-task-row
                    :key i
                    :index i
                    :title title
                    :desc desc
                    :tag tag
                    :selected-ref selected-row
                    :done-ref completed-rows
                    :accent-ref accent-idx)))))))
    (column
     :flex-grow 2 :flex-basis '(px 0)
     :padding '((lh 1) (px 14))
     :border-radius '(px 10)
     :background-color "#131c31"
     :border "#1e293b"
     :box-shadow '(:x 0 :y 6 :blur 16 :color "#00000055")
     (box :font-weight 'bold
          :color (expr (plist-get (etaf-gpu-mvp--accent-spec (etaf-value accent-idx)) :primary))
          (text "📊 运行时遥测 (Zero-Copy Exclusive)"))
     (box :color "#cbd5e1"
          (text (expr (let ((info (etaf-gpu-info))
                            (_ (etaf-value count))
                            (_t (etaf-value telemetry-tick)))
                        (format "Backend: %s  |  Mode: %s"
                                (if info (plist-get info :backend) 'text)
                                (if info (plist-get info :last-mode) 'buffer))))))
     (box :color "#cbd5e1"
          (text (expr (let ((info (etaf-gpu-info))
                            (_ (etaf-value count))
                            (_t (etaf-value telemetry-tick)))
                        (format "Flushes: %s  |  Last Delta Ops: %s"
                                (if info (plist-get info :flush-count) "-")
                                (if info (plist-get info :last-ops) "-"))))))
     (box :color "#cbd5e1"
          (text (expr (let ((info (etaf-gpu-info))
                            (_ (etaf-value count))
                            (_t (etaf-value telemetry-tick)))
                        (format "Scene Items: %s  |  Groups: %s"
                                (if info (plist-get (plist-get info :stats) :items) "-")
                                (if info (plist-get (plist-get info :stats) :groups) "-"))))))
     (box :color "#94a3b8" :font-style 'italic
          (text (expr (let ((_ (etaf-value count))
                            (_t (etaf-value telemetry-tick)))
                        (format "Buffer Size: %d bytes (Exclusive = 0)" (buffer-size))))))
     (box :color "#64748b"
          (text "快捷键: Tab 切焦点 · RET 激活 · q 退出"))))))

;;;###autoload
(defun etaf-gpu-mvp-open (&optional renderer)
  "Open the Pure-ETAF GPU Fusion MVP with RENDERER (default `gpu')."
  (interactive)
  (let* ((rend (or renderer 'gpu))
         (label (pcase rend ('gpu "GPU") ('auto "AUTO") ('gpu-mock "MOCK") (_ "TEXT")))
         (buf-name (if (eq rend 'text)
                       etaf-gpu-mvp-text-buffer-name
                     etaf-gpu-mvp-buffer-name)))
    (let ((buf (get-buffer-create buf-name)))
      (with-current-buffer buf
        (face-remap-set-base 'default '(:background "#0b1120" :foreground "#e2e8f0")))
      (pop-to-buffer buf)
      (etaf-mount buf
                  (etaf-view (etaf-gpu-mvp-app :renderer-label label))
                  (list :renderer rend))
      buf)))

;;;###autoload
(defun etaf-gpu-mvp-open-text ()
  "Open the exact same MVP View with the classic Emacs text renderer."
  (interactive)
  (etaf-gpu-mvp-open 'text))

(provide 'etaf-gpu-mvp-example)
;;; etaf-gpu-mvp-example.el ends here
