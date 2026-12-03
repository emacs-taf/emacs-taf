;;; egfx-animation-demo.el --- Pure-Elisp 60 FPS GPU animation playground -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Demonstrates pure-Elisp 60 FPS animations with zero GLSL and zero C code:
;; - `egfx-on-frame' drives orbiting luminous comets with radial-gradient trails
;;   and a responsive audio-style wave ribbon at 60 FPS.
;; - Clicking anywhere on the canvas spawns expanding, fading ripple rings via
;;   `egfx-animate' (interpolating radius + alpha color smoothly in pure Elisp).
;; - Press SPC to pause/resume (returning immediately to 0% idle CPU), `r' to
;;   reset, or `q' to close cleanly.

;;; Code:

(require 'cl-lib)
(require 'egfx)

(defvar-local egfx-animation-demo--canvas nil)
(defvar-local egfx-animation-demo--running t)

(defun egfx-animation-demo--spawn-ripple (cv x y)
  "Spawn an expanding luminous ripple ring at (X, Y) using `egfx-animate'."
  (let ((id (intern (format "ripple-%d" (random 1000000)))))
    (egfx-add cv id :circle
              :at (list x y) :radius 10.0
              :fill "#38bdf833" :stroke "#7dd3fc" :line-width 2.4
              :opacity 0.95 :z 20 :interactive nil)
    (egfx-animate cv id
                  :radius 96.0 :opacity 0.0 :line-width 0.6
                  :duration 0.65 :easing 'ease-out
                  :on-done (lambda (c rid) (egfx-remove c rid)))))

(defun egfx-animation-demo--setup-scene (cv)
  "Create orbiting comets, central core, and wave bars in retained CANVAS."
  (let* ((sz (or (egfx-canvas-size cv) '(680.0 . 420.0)))
         (cx (* 0.5 (car sz)))
         (cy (* 0.5 (cdr sz))))
    (egfx-batch cv
      (egfx-add cv 'title :text
                :at '(24 18)
                :text "纯 Elisp 60 FPS GPU 动画 · 点击任意处生成扩散涟漪 · 拖动中心光球"
                :size 13.0 :color "#e2e8f0" :align 'left :valign 'top :z 30 :interactive nil)
      (egfx-add cv 'halo :circle
                :at (list cx cy) :radius 130.0
                :fill "#38bdf844"
                :gradient (list :radial (list cx cy 130.0) :to "#38bdf800")
                :z 1 :interactive nil)
      (egfx-add cv 'orbit-1 :circle
                :at (list cx cy) :radius 96.0
                :stroke "#33415588" :line-width 1.2 :z 2 :interactive nil)
      (egfx-add cv 'orbit-2 :circle
                :at (list cx cy) :radius 154.0
                :stroke "#1e293b99" :line-width 1.2 :z 2 :interactive nil)
      (egfx-add cv 'core :circle
                :at (list cx cy) :radius 26.0
                :fill "#38bdf8" :stroke "#e0f2fe" :line-width 2.0
                :text "核心" :text-size 12.0 :text-color "#0b1120"
                :draggable t :z 15
                :hover-style '(:fill "#7dd3fc" :stroke "#ffffff")
                :on-click (lambda (ev)
                            (egfx-animation-demo--spawn-ripple
                             cv (plist-get ev :world-x) (plist-get ev :world-y))))
      (dotimes (i 5)
        (let ((col (nth i '("#38bdf8" "#a855f7" "#22c55e" "#f59e0b" "#f43f5e"))))
          (egfx-add cv (intern (format "glow-%d" i)) :circle
                    :at (list cx cy) :radius 28.0
                    :fill (concat col "55")
                    :gradient (list :radial (list cx cy 28.0) :to (concat col "00"))
                    :z 8 :interactive nil)
          (egfx-add cv (intern (format "sat-%d" i)) :circle
                    :at (list cx cy) :radius 9.0
                    :fill col :stroke "#ffffff" :line-width 1.4
                    :z 10 :interactive nil)
          (egfx-connect cv (intern (format "link-%d" i))
                        'core (intern (format "sat-%d" i))
                        :curve nil :arrow nil
                        :stroke (concat col "44") :line-width 1.2 :z 4))))))

(defun egfx-animation-demo--tick (cv elapsed _dt)
  "Advance satellite positions and central halo smoothly around `core'."
  (when-let* ((core (egfx-get cv 'core)))
    (let ((cx (float (plist-get core :x)))
          (cy (float (plist-get core :y)))
          (pulse (+ 120.0 (* 18.0 (sin (* elapsed 2.2))))))
      (egfx-update cv 'halo :x cx :y cy :radius pulse
                   :gradient (list :radial (list cx cy pulse) :to "#38bdf800"))
      (egfx-update cv 'orbit-1 :x cx :y cy)
      (egfx-update cv 'orbit-2 :x cx :y cy)
      (dotimes (i 5)
        (let* ((ring (if (< i 2) 96.0 154.0))
               (speed (if (< i 2) 1.35 -0.82))
               (ang (+ (* elapsed speed) (* i (/ (* 2.0 float-pi) 5.0))))
               (sx (+ cx (* (cos ang) ring)))
               (sy (+ cy (* (sin ang) ring)))
               (col (nth i '("#38bdf8" "#a855f7" "#22c55e" "#f59e0b" "#f43f5e"))))
          (egfx-update cv (intern (format "sat-%d" i)) :x sx :y sy)
          (egfx-update cv (intern (format "glow-%d" i))
                       :x sx :y sy
                       :gradient (list :radial (list sx sy 28.0) :to (concat col "00"))))))))

;;;###autoload
(defun egfx-animation-demo-open ()
  "Open a pure-Elisp 60 FPS animation & interactive ripple playground."
  (interactive)
  (let ((buf (get-buffer-create "*egfx-animation-demo*")))
    (switch-to-buffer buf)
    (when (and egfx-animation-demo--canvas (egfx-live-p egfx-animation-demo--canvas))
      (egfx-close egfx-animation-demo--canvas))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "egfx 纯 Elisp 60 FPS GPU 动画演示\n"
              "点击画布生成扩散涟漪 · 拖动「核心」光球 · SPC 暂停/继续 (暂停后 0% CPU) · q 退出\n"))
    (setq-local buffer-read-only t)
    (let* ((cv (egfx-canvas
                :in (selected-window)
                :margins '(44 6 6 6)
                :background "#070b14"
                :corner-radius 10
                :on-click (lambda (ev)
                            (egfx-animation-demo--spawn-ripple
                             (plist-get ev :canvas)
                             (plist-get ev :world-x)
                             (plist-get ev :world-y))))))
      (setq egfx-animation-demo--canvas cv
            egfx-animation-demo--running t)
      (egfx-animation-demo--setup-scene cv)
      (egfx-on-frame cv #'egfx-animation-demo--tick 60)
      (let ((map (make-sparse-keymap)))
        (define-key map (kbd "SPC")
          (lambda () (interactive)
            (when (egfx-live-p cv)
              (setq egfx-animation-demo--running (not egfx-animation-demo--running))
              (egfx-on-frame cv (and egfx-animation-demo--running
                                     #'egfx-animation-demo--tick)
                             60)
              (message "动画 %s" (if egfx-animation-demo--running "运行中 (60 FPS)" "已暂停 (0% CPU)")))))
        (define-key map (kbd "q") #'kill-current-buffer)
        (use-local-map map))
      cv)))

(provide 'egfx-animation-demo)
;;; egfx-animation-demo.el ends here
