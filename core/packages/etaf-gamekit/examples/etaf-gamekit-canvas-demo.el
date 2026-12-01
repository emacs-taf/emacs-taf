;;; etaf-gamekit-canvas-demo.el --- Pure-Elisp 60 FPS GPU Neon Breakout demo -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Playable 60 FPS Neon Breakout arcade game written 100% in pure Emacs Lisp
;; over `etaf-gamekit-canvas' and `egfx' (zero Python, zero SHM, zero C).
;; Move the mouse across the canvas or press Left/Right/a/d to steer the neon
;; paddle, click to launch/reset, and watch glowing particles burst on hit.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-gamekit)

(declare-function egfx-canvas-size "egfx" (canvas))
(declare-function egfx-draw "egfx" (canvas items))

(defun etaf-gamekit-canvas-demo--make-bricks (w)
  "Create 4 rows x 9 columns of colored neon bricks spanning width W."
  (let* ((cols 9)
         (rows 4)
         (pad-x 24.0)
         (top-y 48.0)
         (gap 6.0)
         (bw (/ (- w (* 2.0 pad-x) (* (1- cols) gap)) (float cols)))
         (bh 18.0)
         (palette '("#f43f5e" "#f59e0b" "#22c55e" "#38bdf8"))
         (bricks nil))
    (dotimes (r rows)
      (dotimes (c cols)
        (push (list :x (+ pad-x (* c (+ bw gap)))
                    :y (+ top-y (* r (+ bh gap)))
                    :w bw :h bh
                    :color (nth r palette)
                    :alive t)
              bricks)))
    (nreverse bricks)))

(defun etaf-gamekit-canvas-demo--new-state (w h)
  "Initialize playable Neon Breakout game state for viewport W x H."
  (list :w w :h h
        :paddle-x (* 0.5 w)
        :paddle-w 108.0
        :ball-x (* 0.5 w)
        :ball-y (- h 58.0)
        :vx 215.0
        :vy -260.0
        :trail nil
        :sparks nil
        :bricks (etaf-gamekit-canvas-demo--make-bricks w)
        :score 0
        :lives 3
        :key-left nil
        :key-right nil))

(defun etaf-gamekit-canvas-demo--step (st cv _elapsed dt)
  "Advance game physics by DT seconds and draw frame into CV."
  (let* ((sz (or (egfx-canvas-size cv) (cons (plist-get st :w) (plist-get st :h))))
         (w (max 240.0 (float (car sz))))
         (h (max 180.0 (float (cdr sz)))))
    (when (> (abs (- w (plist-get st :w))) 2.0)
      (plist-put st :w w)
      (plist-put st :h h)
      (plist-put st :bricks (etaf-gamekit-canvas-demo--make-bricks w)))
    (let* ((pw (plist-get st :paddle-w))
           (px (plist-get st :paddle-x))
           (py (- h 28.0))
           (bx (plist-get st :ball-x))
           (by (plist-get st :ball-y))
           (vx (plist-get st :vx))
           (vy (plist-get st :vy))
           (rad 7.0))
      ;; Keyboard steering
      (when (plist-get st :key-left)
        (setq px (- px (* 420.0 dt))))
      (when (plist-get st :key-right)
        (setq px (+ px (* 420.0 dt))))
      (setq px (max (+ (* 0.5 pw) 8.0) (min (- w (* 0.5 pw) 8.0) px)))
      ;; Ball step & wall bounce
      (setq bx (+ bx (* vx dt))
            by (+ by (* vy dt)))
      (when (< (- bx rad) 8.0)
        (setq bx (+ 8.0 rad) vx (abs vx)))
      (when (> (+ bx rad) (- w 8.0))
        (setq bx (- w 8.0 rad) vx (- (abs vx))))
      (when (< (- by rad) 34.0)
        (setq by (+ 34.0 rad) vy (abs vy)))
      ;; Paddle collision
      (when (and (> vy 0.0)
                 (>= (+ by rad) py)
                 (<= (- by rad) (+ py 12.0))
                 (>= bx (- px (* 0.5 pw) rad))
                 (<= bx (+ px (* 0.5 pw) rad)))
        (let ((rel (/ (- bx px) (* 0.5 pw))))
          (setq by (- py rad)
                vx (* rel 320.0)
                vy (- (max 220.0 (abs vy))))))
      ;; Brick collisions
      (let ((alive-count 0))
        (dolist (b (plist-get st :bricks))
          (when (plist-get b :alive)
            (let ((rx (plist-get b :x)) (ry (plist-get b :y))
                  (rw (plist-get b :w)) (rh (plist-get b :h)))
              (if (and (>= (+ bx rad) rx) (<= (- bx rad) (+ rx rw))
                       (>= (+ by rad) ry) (<= (- by rad) (+ ry rh)))
                  (progn
                    (plist-put b :alive nil)
                    (setq vy (- vy))
                    (plist-put st :score (+ (plist-get st :score) 10))
                    (push (list (+ rx (* 0.5 rw)) (+ ry (* 0.5 rh))
                                8.0 1.0 (plist-get b :color))
                          (plist-get st :sparks)))
                (cl-incf alive-count)))))
        (when (= alive-count 0)
          (plist-put st :bricks (etaf-gamekit-canvas-demo--make-bricks w))))
      ;; Bottom miss -> respawn smoothly
      (when (> by (+ h 20.0))
        (setq bx px by (- py 18.0) vx 190.0 vy -250.0)
        (let ((lives (1- (plist-get st :lives))))
          (if (<= lives 0)
              (progn
                (plist-put st :lives 3)
                (plist-put st :score 0)
                (plist-put st :bricks (etaf-gamekit-canvas-demo--make-bricks w)))
            (plist-put st :lives lives))))
      ;; Update ball trail & hit sparks
      (let ((tr (cons (cons bx by) (plist-get st :trail))))
        (when (> (length tr) 10)
          (setcdr (nthcdr 9 tr) nil))
        (plist-put st :trail tr))
      (let ((next-sparks nil))
        (dolist (sp (plist-get st :sparks))
          (let ((nr (+ (nth 2 sp) (* 120.0 dt)))
                (na (- (nth 3 sp) (* 2.8 dt))))
            (when (> na 0.04)
              (push (list (nth 0 sp) (nth 1 sp) nr na (nth 4 sp)) next-sparks))))
        (plist-put st :sparks (nreverse next-sparks)))
      (plist-put st :paddle-x px)
      (plist-put st :ball-x bx)
      (plist-put st :ball-y by)
      (plist-put st :vx vx)
      (plist-put st :vy vy)
      ;; Build pure-Elisp GPU draw list
      (let ((cmds (list '(:clear "#070b14")
                        (list :box :at '(6 32) :size (list (- w 12.0) (- h 38.0))
                              :radius 8.0 :fill "#0b1120" :stroke "#1e293b" :line-width 1.5)
                        (list :text :at '(14 9)
                              :text (format "纯 Elisp 60 FPS 霓虹打砖块 · 得分 %d · 生命 %d  (移动鼠标或左右键控制挡板)"
                                            (plist-get st :score) (plist-get st :lives))
                              :color "#e2e8f0" :size 11.5))))
        ;; Bricks
        (dolist (b (plist-get st :bricks))
          (when (plist-get b :alive)
            (let ((rx (plist-get b :x)) (ry (plist-get b :y))
                  (rw (plist-get b :w)) (rh (plist-get b :h))
                  (col (plist-get b :color)))
              (push (list :box :at (list rx ry) :size (list rw rh) :radius 4.0
                          :fill col
                          :gradient (list :linear (list rx ry rx (+ ry rh))
                                          :to (concat col "88")))
                    cmds))))
        ;; Expanding hit ripple rings
        (dolist (sp (plist-get st :sparks))
          (push (list :circle :at (list (nth 0 sp) (nth 1 sp)) :radius (nth 2 sp)
                      :stroke (nth 4 sp) :line-width 2.0 :opacity (nth 3 sp))
                cmds))
        ;; Glowing ball trail
        (let ((idx 0))
          (dolist (pt (plist-get st :trail))
            (let ((fade (max 0.1 (- 1.0 (* idx 0.095)))))
              (push (list :circle :at (list (car pt) (cdr pt))
                          :radius (* rad (+ 0.4 (* 0.6 fade)))
                          :fill "#38bdf8" :opacity (* fade 0.55))
                    cmds))
            (cl-incf idx)))
        ;; Ball halo + core
        (push (list :circle :at (list bx by) :radius 22.0
                    :fill "#38bdf866"
                    :gradient (list :radial (list bx by 22.0) :to "#38bdf800"))
              cmds)
        (push (list :circle :at (list bx by) :radius rad
                    :fill "#f8fafc" :stroke "#38bdf8" :line-width 1.5)
              cmds)
        ;; Glowing neon paddle
        (push (list :box :at (list (- px (* 0.5 pw)) py) :size (list pw 11.0)
                    :radius 5.5 :fill "#38bdf8" :stroke "#e0f2fe" :line-width 1.2
                    :gradient (list :linear (list (- px (* 0.5 pw)) py
                                                  (+ px (* 0.5 pw)) py)
                                    :to "#818cf8"))
              cmds)
        (egfx-draw cv (nreverse cmds))))))

(etaf-define-component etaf-gamekit-canvas-demo-view ()
  "Playable pure-Elisp 60 FPS GPU Neon Breakout arcade demo."
  :bindings
  ((state (etaf-gamekit-canvas-demo--new-state 608.0 352.0)))
  :setup
  (etaf-theme-provide (etaf-ui-host-theme-ref))
  :view
  (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
          :background-color (etaf-theme-token :ui-bg)
          :color (etaf-theme-token :ui-fg)
    (etaf-label :text "ETAF GameKit 纯 Elisp 60 FPS GPU 街机演示（零 Python / 零 C）"
                :variant 'heading)
    (etaf-gamekit-canvas
     :columns 76 :rows 22
     :fps 60
     :key-mode 'raw
     :on-hover (lambda (ev)
                 (when-let* ((x (plist-get ev :x)))
                   (plist-put state :paddle-x (float x))))
     :on-click (lambda (_ev)
                 (plist-put state :score 0)
                 (plist-put state :lives 3)
                 (plist-put state :bricks
                            (etaf-gamekit-canvas-demo--make-bricks (plist-get state :w))))
     :on-key (lambda (ev)
               (let ((down (eq (plist-get ev :type) 'key-down))
                     (key (plist-get ev :key)))
                 (pcase key
                   ((or "a" "A" "Left") (plist-put state :key-left down))
                   ((or "d" "D" "Right") (plist-put state :key-right down)))))
     :on-frame (lambda (cv elapsed dt)
                 (etaf-gamekit-canvas-demo--step state cv elapsed dt))
     :fallback-text "[GPU 画布不可用：请确认在图形 Emacs 下已加载 egfx]")
    (etaf-label :text "提示：移动鼠标或按 A / D 控制挡板，点击画布重新开局。"
                :variant 'muted)))

;;;###autoload
(defun etaf-gamekit-canvas-demo-open ()
  "Open the playable pure-Elisp 60 FPS GPU Neon Breakout demo."
  (interactive)
  (etaf-app-open "*GameKit GPU Arcade Demo*"
                 (etaf-view (etaf-gamekit-canvas-demo-view))
                 :mode-line t))

(provide 'etaf-gamekit-canvas-demo)
;;; etaf-gamekit-canvas-demo.el ends here
