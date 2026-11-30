;;; egfx-draw-chart.el --- Pure-Elisp 2D GPU vector & CoreText showcase -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Demonstrates on-demand (0% idle GPU) anti-aliased 2D vector + Retina
;; CoreText Chinese/English rendering inside a normal Emacs buffer with
;; smooth hover crosshair feedback using only `egfx-canvas' and `egfx-draw'.

;;; Code:

(require 'cl-lib)
(require 'egfx)

(defun egfx-draw-chart--commands (w h &optional hover-x)
  "Build responsive 2D vector showcase commands for logical W x H and HOVER-X."
  (let* ((w (max 240.0 (float w)))
         (h (max 160.0 (float h)))
         (pad 12.0)
         (split-x (* w 0.64))
         (x0 (+ pad 24.0))
         (x1 (- split-x 14.0))
         (y-top (+ pad 38.0))
         (y-bot (- h pad 22.0))
         (vals '(0.16 0.38 0.29 0.64 0.56 0.86 0.78 0.94))
         (n (length vals))
         (dx (lambda (i) (+ x0 (* (/ (float i) (max 1 (1- n))) (- x1 x0)))))
         (dy (lambda (v) (+ y-bot (* v (- y-top y-bot)))))
         (pts (cl-loop for v in vals for i from 0
                       collect (list (funcall dx i) (funcall dy v))))
         (area-pts (append (list (list x0 y-bot)) pts (list (list x1 y-bot))))
         (pie-cx (+ split-x (* 0.5 (- w split-x pad))))
         (pie-cy (+ y-top (* 0.38 (- y-bot y-top))))
         (pie-r (max 22.0 (min (* 0.34 (- w split-x pad))
                               (* 0.32 (- y-bot y-top)))))
         (cmds
          (list
           '(:clear "#0b1120")
           (list :box :at (list pad pad) :size (list (- w (* 2.0 pad)) (- h (* 2.0 pad)))
                 :radius 10.0 :fill "#111827" :stroke "#1f2937" :line-width 1.5)
           (list :box :at (list pad pad) :size (list (- w (* 2.0 pad)) 28.0)
                 :radius 10.0 :fill "#1d4ed8"
                 :gradient (list :linear (list pad pad (- w pad) (+ pad 28.0))
                                 :to "#0f766e"))
           (list :text :at (list (+ pad 12.0) (+ pad 7.0))
                 :text "EGFX 纯 Elisp 2D 矢量与中文字体演示 (渐变 · 裁剪 · 饼图 · 悬浮准星)"
                 :color "#f8fafc" :size 11.5 :align 'left)
           (list :line :from (list x0 (funcall dy 0.0)) :to (list x1 (funcall dy 0.0))
                 :stroke "#334155" :line-width 1.0)
           (list :line :from (list x0 (funcall dy 0.5)) :to (list x1 (funcall dy 0.5))
                 :stroke "#1e293b" :line-width 1.0)
           (list :line :from (list x0 (funcall dy 1.0)) :to (list x1 (funcall dy 1.0))
                 :stroke "#1e293b" :line-width 1.0)
           '(:save)
           (list :clip :at (list x0 y-top) :size (list (- x1 x0) (- y-bot y-top)))
           (list :polygon :points area-pts
                 :fill "#38bdf866"
                 :gradient (list :linear (list x0 y-top x0 y-bot) :to "#38bdf808"))
           (list :polyline :points pts :stroke "#38bdf8" :line-width 2.4)
           (list :curve
                 :from (list x0 (funcall dy 0.12))
                 :c1 (list (+ x0 (* 0.35 (- x1 x0))) (funcall dy 0.18))
                 :c2 (list (+ x0 (* 0.65 (- x1 x0))) (funcall dy 0.68))
                 :to (list x1 (funcall dy 0.88))
                 :stroke "#c084fc" :line-width 1.8)
           '(:restore)
           (list :circle :at (list (funcall dx 3) (funcall dy 0.64)) :radius 4.5
                 :fill "#38bdf8" :stroke "#0b1120" :line-width 1.5)
           (list :triangle
                 :p0 (list (funcall dx 7) (- (funcall dy 0.94) 11.0))
                 :p1 (list (- (funcall dx 7) 6.5) (- (funcall dy 0.94) 1.0))
                 :p2 (list (+ (funcall dx 7) 6.5) (- (funcall dy 0.94) 1.0))
                 :fill "#22c55e")
           (list :pie :at (list pie-cx pie-cy) :radius pie-r
                 :start -90 :sweep 145 :fill "#38bdf8")
           (list :pie :at (list pie-cx pie-cy) :radius pie-r
                 :start 55 :sweep 125 :fill "#a855f7")
           (list :pie :at (list pie-cx pie-cy) :radius pie-r
                 :start 180 :sweep 90 :fill "#22c55e")
           (list :circle :at (list pie-cx pie-cy) :radius (* pie-r 0.48)
                 :fill "#1e293b"
                 :gradient (list :radial (list pie-cx pie-cy (* pie-r 0.48))
                                 :to "#0b1120"))
           (list :arc :at (list (+ pie-cx 18.0) (+ pie-cy pie-r 28.0))
                 :radius 17.0 :inner-radius 12.5 :start -140 :sweep 210 :fill "#f59e0b")
           '(:save)
           (list :translate :x (- pie-cx 34.0) :y (+ pie-cy pie-r 28.0))
           '(:rotate :deg 45)
           '(:box :at (-10.0 -10.0) :size (20.0 20.0)
                  :fill "#f43f5e" :stroke "#fda4af" :line-width 1.5)
           '(:restore)
           (list :text :at (list pie-cx (- y-bot 4.0))
                 :text "饼图 · 弧形仪表 · 旋转变换"
                 :color "#94a3b8" :size 10.5 :align 'center))))
    (when (and (numberp hover-x) (>= hover-x x0) (<= hover-x x1))
      (let* ((idx (min (1- n) (max 0 (round (* (/ (- hover-x x0) (max 1.0 (- x1 x0))) (1- n))))))
             (vx (funcall dx idx))
             (vy (funcall dy (nth idx vals)))
             (tip (format "数据点 %d: %.0f%%" (1+ idx) (* 100.0 (nth idx vals)))))
        (setq cmds
              (append cmds
                      (list
                       (list :line :from (list vx y-top) :to (list vx y-bot)
                             :stroke "#f8fafc88" :line-width 1.0)
                       (list :circle :at (list vx vy) :radius 5.5
                             :fill "#f59e0b" :stroke "#ffffff" :line-width 1.5)
                       (list :box :at (list (max x0 (- vx 52.0)) (+ y-top 4.0))
                             :size '(108.0 22.0) :radius 5.0 :fill "#0f172ae8"
                             :stroke "#38bdf8" :line-width 1.0)
                       (list :text :at (list (max (+ x0 6.0) (- vx 44.0)) (+ y-top 8.0))
                             :text tip :color "#f8fafc" :size 10.5 :align 'left))))))
    cmds))

;;;###autoload
(defun egfx-draw-chart-open ()
  "Open a buffer showcasing pure-Elisp 2D GPU vectors and hover crosshair."
  (interactive)
  (let ((buf (get-buffer-create "*egfx-draw-showcase*")))
    (with-current-buffer buf
      (erase-buffer)
      (insert "egfx 纯 Elisp 2D 矢量展示 (静态 0% CPU；悬停左侧曲线显示准星)\n")
      (insert "按 q 关闭此 buffer。\n\n")
      (let* ((cv-ref (list nil))
             (dim-ref (list 560 300))
             (redraw (lambda (hx)
                       (when-let* ((c (car cv-ref)))
                         (when (egfx-live-p c)
                           (egfx-draw c (egfx-draw-chart--commands
                                         (nth 0 dim-ref) (nth 1 dim-ref) hx))))))
             (cv (egfx-canvas
                  :in 'point :columns 80 :rows 20
                  :corner-radius 10
                  :on-resize (lambda (c w h)
                               (setcar dim-ref w)
                               (setcar (cdr dim-ref) h)
                               (egfx-draw c (egfx-draw-chart--commands w h)))
                  :on-hover (lambda (ev)
                              (pcase (plist-get ev :type)
                                ((or 'hover-enter 'hover-move)
                                 (funcall redraw (plist-get ev :x)))
                                ('hover-leave
                                 (funcall redraw nil)))))))
        (setcar cv-ref cv)
        (when-let* ((sz (egfx-canvas-size cv)))
          (setcar dim-ref (car sz))
          (setcar (cdr dim-ref) (cdr sz)))
        (funcall redraw nil)
        (insert "\n")
        (local-set-key (kbd "q") #'kill-current-buffer)
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(provide 'egfx-draw-chart)
;;; egfx-draw-chart.el ends here
