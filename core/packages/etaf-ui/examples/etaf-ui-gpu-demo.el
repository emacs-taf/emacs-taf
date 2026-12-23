;;; etaf-ui-gpu-demo.el --- Pure-Elisp GPU canvas, chart & posframe hole demo -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Demonstrates pure-Elisp `etaf-canvas', all four `etaf-ui-chart' types (line,
;; area, bar, candlestick) with Retina CoreText Chinese labels & hover
;; crosshairs, a 60 FPS pure-Elisp comet-trail / 32-band spectrum switcher
;; (ZERO GLSL, ZERO C), and optional `etaf-posframe' real-time hole-punching.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(declare-function etaf-posframe-show "etaf" (view &rest options))
(declare-function etaf-posframe-hide "etaf" (&optional panel))
(declare-function egfx-canvas-size "egfx" (canvas))
(declare-function egfx-draw "egfx" (canvas items))

(defconst etaf-ui-gpu-demo--ohlc
  '((102 108 100 106)
    (106 111 104 105)
    (105 114 103 113)
    (113 118 111 116)
    (116 117 109 110)
    (110 115 108 114)
    (114 123 113 121)
    (121 126 118 124)
    (124 125 117 119)
    (119 129 118 128))
  "Sample OHLC candlestick tuples.")

(defconst etaf-ui-gpu-demo--series
  '((:name "吞吐量" :values (42 58 51 74 68 92 85 104 98 118))
    (:name "基线" :values (30 35 38 44 48 52 55 61 64 70)))
  "Sample multi-series numeric data.")

(defconst etaf-ui-gpu-demo--labels
  '("01" "02" "03" "04" "05" "06" "07" "08" "09" "10")
  "Sample X-axis labels.")

(defun etaf-ui-gpu-demo--draw-comets (cv elapsed _dt)
  "Render 60 FPS pure-Elisp orbiting glowing comet trails into CV."
  (let* ((sz (or (egfx-canvas-size cv) '(400.0 . 260.0)))
         (w (car sz)) (h (cdr sz))
         (cx (* 0.5 w)) (cy (* 0.52 h))
         (rx (* 0.32 w)) (ry (* 0.30 h))
         (cmds (list '(:clear "#090f1d"))))
    ;; Faint orbit rings
    (push (list :circle :at (list cx cy) :radius (* 0.28 (min w h))
                :stroke "#1e293b" :line-width 1.0)
          cmds)
    ;; Two Lissajous comets with 16-step fading luminous trails
    (dotimes (k 16)
      (let* ((age (/ (float k) 15.0))
             (fade (- 1.0 age))
             (t1 (- (* elapsed 1.7) (* k 0.055)))
             (t2 (- (* elapsed 1.3) (* k 0.06)))
             (x1 (+ cx (* rx (cos t1))))
             (y1 (+ cy (* ry (sin (* t1 1.4)))))
             (x2 (+ cx (* (* rx 0.9) (cos (+ (- t2) 1.8)))))
             (y2 (+ cy (* (* ry 0.9) (sin (* t2 0.85)))))
             (r1 (+ 3.0 (* 14.0 fade)))
             (r2 (+ 3.0 (* 14.0 fade))))
        (push (list :circle :at (list x1 y1) :radius (* r1 2.2)
                    :fill "#38bdf844" :opacity (* fade 0.75)
                    :gradient (list :radial (list x1 y1 (* r1 2.2)) :to "#38bdf800"))
              cmds)
        (push (list :circle :at (list x1 y1) :radius (* r1 0.45)
                    :fill "#7dd3fc" :opacity fade)
              cmds)
        (push (list :circle :at (list x2 y2) :radius (* r2 2.2)
                    :fill "#f472b644" :opacity (* fade 0.75)
                    :gradient (list :radial (list x2 y2 (* r2 2.2)) :to "#f472b600"))
              cmds)
        (push (list :circle :at (list x2 y2) :radius (* r2 0.45)
                    :fill "#fbcfe8" :opacity fade)
              cmds)))
    (push '(:text :at (14 12) :text "纯 Elisp 60 FPS 光轨动画（无 GLSL）"
                  :color "#e2e8f0" :size 11.5)
          cmds)
    (egfx-draw cv (nreverse cmds))))

(defun etaf-ui-gpu-demo--draw-spectrum (cv elapsed _dt)
  "Render 60 FPS pure-Elisp 32-band gradient audio spectrum into CV."
  (let* ((sz (or (egfx-canvas-size cv) '(400.0 . 260.0)))
         (w (car sz)) (h (cdr sz))
         (bands 32)
         (pad-x 14.0)
         (pad-b 16.0)
         (pad-t 36.0)
         (usable-w (max 64.0 (- w (* 2.0 pad-x))))
         (usable-h (max 32.0 (- h pad-t pad-b)))
         (slot (/ usable-w (float bands)))
         (bw (max 3.0 (* slot 0.70)))
         (t-phase (* elapsed 2.8))
         (cmds (list '(:clear "#0b1120"))))
    (dotimes (i bands)
      (let* ((fi (float i))
             (lvl (+ 0.14 (* 0.78 (abs (sin (+ (* fi 0.42) t-phase)))
                             (+ 0.62 (* 0.38 (cos (- (* fi 0.19) (* t-phase 0.7))))))))
             (bh (* usable-h (min 0.96 lvl)))
             (bx (+ pad-x (* fi slot) (* 0.15 slot)))
             (by (- h pad-b bh))
             (peak-y (max pad-t (- by 6.0))))
        (push (list :box :at (list bx by) :size (list bw bh) :radius 2.5
                    :fill "#f43f5e"
                    :gradient (list :linear (list bx pad-t bx (- h pad-b))
                                    :to "#22d3ee"))
              cmds)
        (push (list :box :at (list bx peak-y) :size (list bw 2.5) :radius 1.0
                    :fill "#f8fafc")
              cmds)))
    (push '(:text :at (14 12) :text "纯 Elisp 60 FPS 32 段音频频谱（无 GLSL）"
                  :color "#e2e8f0" :size 11.5)
          cmds)
    (egfx-draw cv (nreverse cmds))))

(etaf-define-component etaf-ui-gpu-demo-view ()
  "Interactive ETAF UI showcase for `etaf-canvas', `etaf-ui-chart' and posframes."
  :bindings
  ((chart-type (etaf-ref 'candlestick))
   (anim-mode (etaf-ref 'comets))
   (selected-point (etaf-ref "点击图表任意柱/点查看回传结果"))
   (posframe-panel (etaf-ref nil)))
  :setup
  (progn
    (etaf-theme-provide (etaf-host-theme-ref))
    (etaf-on-unmounted
     (lambda ()
       (when-let* ((panel (etaf-value posframe-panel)))
         (when (fboundp 'etaf-posframe-hide)
           (etaf-posframe-hide panel))
         (etaf-set-value posframe-panel nil)))))
  :view
  (let* ((ct (etaf-value chart-type))
         (am (etaf-value anim-mode))
         (pf (etaf-value posframe-panel))
         (data (if (eq ct 'candlestick)
                   etaf-ui-gpu-demo--ohlc
                 etaf-ui-gpu-demo--series))
         (frame-cb (if (eq am 'comets)
                       #'etaf-ui-gpu-demo--draw-comets
                     #'etaf-ui-gpu-demo--draw-spectrum)))
    (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
            :background-color (etaf-theme-token :ui-bg)
            :color (etaf-theme-token :ui-fg)
      (etaf-ui-label :text "ETAF UI 纯 Elisp GPU 画布实测台（etaf-chart + etaf-canvas + Posframe 挖洞）"
                  :variant 'heading)
      (row :item-gap '(ch 2)
        (etaf-ui-segmented
         :value chart-type
         :options '((candlestick . "K 线") (area . "面积图") (line . "折线图") (bar . "柱状图"))
         :on-change (lambda (v) (etaf-set-value chart-type v)))
        (etaf-ui-segmented
         :value anim-mode
         :options '((comets . "60 FPS 光轨") (spectrum . "32 段频谱"))
         :on-change (lambda (v) (etaf-set-value anim-mode v)))
        (etaf-ui-button
         :label (if pf "关闭 Posframe 浮窗" "弹出 Posframe 浮窗（测挖洞）")
         :variant (if pf 'secondary 'primary)
         :on-press
         (lambda ()
           (if (not (and (require 'etaf nil t) (require 'posframe nil t)))
               (message "etaf-posframe 未加载，无法演示子 frame 挖洞")
             (if pf
                 (progn
                   (etaf-posframe-hide pf)
                   (etaf-set-value posframe-panel nil))
               (let ((panel
                      (etaf-posframe-show
                       (etaf-view
                        (column :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
                          (etaf-ui-label :text "Posframe 实时挖洞测试" :variant 'heading)
                          (text "本浮窗直接压在 60 FPS GPU 画布上方。")
                          (text "拖拽标题栏观察四周 GPU 动画与洞口实时同步。")
                          (etaf-ui-button :label "关闭浮窗"
                                       :on-press
                                       (lambda ()
                                         (when-let* ((p (etaf-value posframe-panel)))
                                           (etaf-posframe-hide p)
                                           (etaf-set-value posframe-panel nil))))))
                       :key 'etaf-ui-gpu-demo-float
                       :title "Posframe 实时挖洞"
                       :width 44 :height 8
                       :at '(pixels 240 . 190)
                       :draggable t
                       :focusable t
                       :on-close (lambda (_p) (etaf-set-value posframe-panel nil)))))
                 (etaf-set-value posframe-panel panel)))))))
      (row :item-gap '(ch 2)
        (column :item-gap '(lh 0)
          (etaf-ui-label :text (format "GPU 矢量图表（%s · 悬停十字线 · 点击回传 Elisp）" ct)
                      :variant 'muted)
          (etaf-ui-chart
           :type ct
           :title (pcase ct
                    ('candlestick "GPU 矢量 K 线图（CoreText 中文渲染）")
                    ('area "GPU 矢量面积图（CoreText 中文渲染）")
                    ('line "GPU 矢量折线图（CoreText 中文渲染）")
                    (_ "GPU 矢量柱状图（CoreText 中文渲染）"))
           :series data
           :labels etaf-ui-gpu-demo--labels
           :on-select (lambda (info)
                        (etaf-set-value
                         selected-point
                         (format "已点击第 %s 项 (%s): %S"
                                 (1+ (or (plist-get info :index) 0))
                                 (or (plist-get info :label) "-")
                                 (plist-get info :datum))))
           :columns 54 :rows 16)
          (etaf-ui-label :text (etaf-value selected-point) :variant 'muted))
        (column :item-gap '(lh 0)
          (etaf-ui-label :text (if (eq am 'comets)
                                "纯 Elisp 60 FPS 光轨动画"
                              "纯 Elisp 60 FPS 32 段音频频谱")
                      :variant 'muted)
          (etaf-canvas
           :columns 50 :rows 16
           :corner-radius 8
           :on-frame frame-cb
           :fps 60
           :fallback-text "[GPU 画布不可用：请确认 egfx 原生模块已加载]"))))) )

;;;###autoload
(defun etaf-ui-gpu-demo-open ()
  "Open the interactive pure-Elisp ETAF UI GPU chart, canvas & posframe demo."
  (interactive)
  (let ((buffer (get-buffer-create "*ETAF UI GPU Demo*")))
    (etaf-mount buffer (etaf-view (etaf-ui-gpu-demo-view)))
    (pop-to-buffer buffer)))

(provide 'etaf-ui-gpu-demo)
;;; etaf-ui-gpu-demo.el ends here
