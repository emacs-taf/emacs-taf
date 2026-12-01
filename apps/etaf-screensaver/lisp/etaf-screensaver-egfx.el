;;; etaf-screensaver-egfx.el --- Optional pure-Elisp 60 FPS GPU screensavers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Adds hardware-accelerated 60 FPS pure-Elisp GPU screensaver scenes
;; (`aurora-gpu', `starfield-gpu', `plasma-gpu') powered by `egfx-canvas' and
;; `egfx-on-frame' with ZERO GLSL and ZERO C code.  Each scene also defines a
;; pure-Elisp character field fallback so it renders seamlessly in terminals,
;; batch tests, or whenever `egfx' GPU acceleration is unavailable.  Canvases
;; keep pointer pass-through and Emacs keyboard focus so any key or click
;; wakes Emacs immediately.

;;; Code:

(require 'cl-lib)
(require 'etaf-screensaver-canvas)
(require 'etaf-screensaver-scene)

(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-canvas-size "egfx" (canvas))
(declare-function egfx-draw "egfx" (canvas items))
(declare-function egfx-on-frame "egfx" (canvas fn &optional fps))
(declare-function egfx-close "egfx" (canvas))

(defcustom etaf-screensaver-gpu-enabled t
  "When non-nil, render `*-gpu' screensaver scenes via `egfx' GPU canvases.
Falls back automatically to each scene's pure-Elisp character canvas when
`egfx' or a graphical frame is unavailable."
  :type 'boolean
  :group 'etaf-screensaver)

;; ---------------------------------------------------------------------------
;; Pure-Elisp 60 FPS GPU Renderers (Zero GLSL)
;; ---------------------------------------------------------------------------

(defconst etaf-screensaver--star-seeds
  (cl-loop for i below 68
           collect (list (* (cos (* i 2.39996)) (+ 0.12 (mod (* i 0.371) 0.88)))
                         (* (sin (* i 2.39996)) (+ 0.12 (mod (* i 0.517) 0.88)))
                         (mod (* i 0.193) 1.0)
                         (nth (mod i 3) '("#e0f2fe" "#fef3c7" "#c4b5fd"))))
  "Deterministic 3D star seeds `(NX NY PHASE COLOR)' for `starfield-gpu'.")

(defun etaf-screensaver--render-aurora (cv elapsed _dt)
  "Render 60 FPS pure-Elisp northern lights night sky into CV."
  (let* ((sz (or (egfx-canvas-size cv) '(960.0 . 600.0)))
         (w (car sz)) (h (cdr sz))
         (cmds (list '(:clear "#050914"))))
    ;; Night sky vertical gradient backdrop
    (push (list :box :at '(0 0) :size (list w h)
                :fill "#050914"
                :gradient (list :linear (list 0 0 0 h) :to "#0d1b36"))
          cmds)
    ;; Twinkling stars scattered across upper sky (R2 low-discrepancy sequence)
    (dotimes (i 42)
      (let* ((sx (* w (mod (+ 0.13 (* (1+ i) 0.754877666)) 1.0)))
             (sy (* h 0.56 (mod (+ 0.07 (* (1+ i) 0.569840291)) 1.0)))
             (tw (+ 0.35 (* 0.65 (+ 0.5 (* 0.5 (sin (+ (* elapsed 2.2) (* i 1.7)))))))))
        (push (list :circle :at (list sx sy) :radius (+ 0.9 (* 0.6 (mod i 3)))
                    :fill "#e0f2fe" :opacity tw)
              cmds)))
    ;; 4 flowing luminous aurora curtains (radial glow puffs + smooth Bezier ribbons)
    (let ((colors '("#10b981" "#2dd4bf" "#38bdf8" "#8b5cf6")))
      (dotimes (band 4)
        (let* ((fb (float band))
               (col (nth band colors))
               (base-y (* h (+ 0.28 (* fb 0.09))))
               (pts nil))
          (dotimes (s 13)
            (let* ((u (/ (float s) 12.0))
                   (x (* u w))
                   (wave (+ (* h 0.08 (sin (+ (* u 4.2) (* elapsed (+ 0.42 (* fb 0.1))) fb)))
                            (* h 0.04 (cos (- (* u 7.0) (* elapsed 0.35) fb)))))
                   (y (+ base-y wave)))
              (push (list x y) pts)
              (when (= (mod s 2) 0)
                (let ((r (* h (+ 0.14 (* 0.03 (sin (+ elapsed s fb)))))))
                  (push (list :circle :at (list x y) :radius r
                              :fill (concat col "44")
                              :gradient (list :radial (list x y r) :to (concat col "00")))
                        cmds)))))
          (setq pts (nreverse pts))
          (let ((poly (append pts (list (list w (+ base-y (* h 0.24)))
                                        (list 0 (+ base-y (* h 0.24)))))))
            (push (list :polygon :points poly
                        :fill (concat col "38")
                        :gradient (list :linear (list 0 (- base-y (* h 0.08))
                                                      0 (+ base-y (* h 0.24)))
                                        :to (concat col "00")))
                  cmds)
            (push (list :polyline :points pts :stroke (concat col "aa") :line-width 2.0)
                  cmds)))))
    ;; Mountain silhouette along bottom edge
    (let ((ridge nil))
      (dotimes (i 17)
        (let* ((u (/ (float i) 16.0))
               (x (* u w))
               (y (* h (+ 0.84
                          (* 0.05 (sin (+ (* u 6.0) 0.4)))
                          (* 0.025 (cos (* u 14.0)))))))
          (push (list x y) ridge)))
      (setq ridge (append (nreverse ridge) (list (list w h) (list 0 h))))
      (push (list :polygon :points ridge :fill "#03060d") cmds))
    (egfx-draw cv (nreverse cmds))))

(defun etaf-screensaver--render-starfield (cv elapsed _dt)
  "Render 60 FPS pure-Elisp 3D warp-speed starfield into CV."
  (let* ((sz (or (egfx-canvas-size cv) '(960.0 . 600.0)))
         (w (car sz)) (h (cdr sz))
         (cx (* 0.5 w)) (cy (* 0.5 h))
         (span (max w h))
         (cmds (list '(:clear "#03060f"))))
    ;; Subtle drifting cosmic nebula halos
    (let ((nx (+ cx (* w 0.12 (cos (* elapsed 0.18)))))
          (ny (+ cy (* h 0.10 (sin (* elapsed 0.14)))))
          (nr (* span 0.36)))
      (push (list :circle :at (list nx ny) :radius nr
                  :fill "#1d4ed833"
                  :gradient (list :radial (list nx ny nr) :to "#1d4ed800"))
            cmds)
      (push (list :circle :at (list (- w nx) (- h ny)) :radius (* nr 0.85)
                  :fill "#7c3aed2a"
                  :gradient (list :radial (list (- w nx) (- h ny) (* nr 0.85)) :to "#7c3aed00"))
            cmds))
    ;; Perspective stars flying outward with motion streaks
    (dolist (seed etaf-screensaver--star-seeds)
      (let* ((nx (nth 0 seed))
             (ny (nth 1 seed))
             (phase (nth 2 seed))
             (col (nth 3 seed))
             (depth (mod (+ phase (* elapsed 0.24)) 1.0))
             (prev-d (max 0.01 (- depth 0.045)))
             (scale (* span 0.65 depth depth))
             (pscale (* span 0.65 prev-d prev-d))
             (x (+ cx (* nx scale)))
             (y (+ cy (* ny scale)))
             (px (+ cx (* nx pscale)))
             (py (+ cy (* ny pscale)))
             (alpha (min 1.0 (* depth 1.4 (- 1.0 (* 0.3 (max 0.0 (- depth 0.82)))))))
             (r (+ 0.8 (* 2.6 depth))))
        (push (list :line :from (list px py) :to (list x y)
                    :stroke col :line-width (max 1.0 (* 1.6 depth))
                    :opacity (* alpha 0.65))
              cmds)
        (push (list :circle :at (list x y) :radius r
                    :fill col :opacity alpha)
              cmds)))
    (egfx-draw cv (nreverse cmds))))

(defun etaf-screensaver--render-plasma (cv elapsed _dt)
  "Render 60 FPS pure-Elisp luminous plasma orbs and interference waves into CV."
  (let* ((sz (or (egfx-canvas-size cv) '(960.0 . 600.0)))
         (w (car sz)) (h (cdr sz))
         (base-r (* (min w h) 0.42))
         (orbs '((0.35 0.45 0.55 0.72 "#0ea5e9")
                 (0.65 0.55 -0.48 0.61 "#a855f7")
                 (0.50 0.40 0.70 -0.52 "#ec4899")
                 (0.42 0.62 -0.62 -0.44 "#14b8a6")
                 (0.60 0.35 0.40 0.80 "#6366f1")
                 (0.50 0.52 -0.35 0.50 "#f59e0b")))
         (cmds (list '(:clear "#090818"))))
    (let ((idx 0))
      (dolist (o orbs)
        (let* ((bx (* w (nth 0 o)))
               (by (* h (nth 1 o)))
               (fx (nth 2 o))
               (fy (nth 3 o))
               (col (nth 4 o))
               (ox (+ bx (* w 0.24 (sin (+ (* elapsed fx) idx)))))
               (oy (+ by (* h 0.24 (cos (+ (* elapsed fy) (* idx 1.3))))))
               (rad (* base-r (+ 0.82 (* 0.22 (sin (+ (* elapsed 0.9) idx)))))))
          (push (list :circle :at (list ox oy) :radius rad
                      :fill (concat col "78")
                      :gradient (list :radial (list ox oy rad) :to (concat col "00")))
                cmds))
        (cl-incf idx)))
    ;; Subtle shimmering interference ribbons
    (dotimes (k 3)
      (let ((pts nil)
            (col (nth k '("#38bdf866" "#f472b666" "#a78bfa66"))))
        (dotimes (s 15)
          (let* ((u (/ (float s) 14.0))
                 (x (* u w))
                 (y (+ (* h (+ 0.30 (* k 0.20)))
                       (* h 0.11 (sin (+ (* u 6.0) (* elapsed (+ 0.9 (* k 0.35))) k))))))
            (push (list x y) pts)))
        (push (list :polyline :points (nreverse pts) :stroke col :line-width 2.2) cmds)))
    (egfx-draw cv (nreverse cmds))))

(defconst etaf-screensaver--gpu-renderers
  '((aurora-gpu    . etaf-screensaver--render-aurora)
    (starfield-gpu . etaf-screensaver--render-starfield)
    (plasma-gpu    . etaf-screensaver--render-plasma))
  "Alist mapping GPU screensaver scene IDs to pure-Elisp frame renderers.")

(defun etaf-screensaver--gpu-renderer-for (scene-id)
  "Return the pure-Elisp GPU renderer registered for SCENE-ID, or nil."
  (cdr (assq scene-id etaf-screensaver--gpu-renderers)))

(defun etaf-screensaver--gpu-available-p ()
  "Return non-nil when `egfx' GPU canvas presentation is active and usable."
  (and etaf-screensaver-gpu-enabled
       (not noninteractive)
       (display-graphic-p)
       (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (egfx-available-p 'gpu)
       t))

(defun etaf-screensaver--gpu-stop-surface (cv)
  "Close GPU screensaver canvas CV safely if live."
  (when (and cv (fboundp 'egfx-live-p) (egfx-live-p cv) (fboundp 'egfx-close))
    (ignore-errors (egfx-close cv))))

(defun etaf-screensaver--gpu-sync-surface (current-cv scene-id window)
  "Ensure CURRENT-CV matches SCENE-ID on WINDOW, returning active canvas or nil."
  (let ((renderer (and (etaf-screensaver--gpu-available-p)
                       (window-live-p window)
                       (etaf-screensaver--gpu-renderer-for scene-id))))
    (if (not renderer)
        (progn
          (etaf-screensaver--gpu-stop-surface current-cv)
          nil)
      (let ((cv (if (and current-cv (fboundp 'egfx-live-p) (egfx-live-p current-cv))
                    current-cv
                  (egfx-canvas :in window :background "#05070B"))))
        (when (and cv (fboundp 'egfx-live-p) (egfx-live-p cv))
          (egfx-on-frame cv renderer 60)
          cv)))))

;;; Built-in GPU scenes with deterministic ASCII field fallbacks.

(etaf-screensaver-define-field-scene aurora-gpu
  :title "极光画布"
  :summary "纯 Elisp GPU 60 FPS 流光极光夜空（无 GPU 时自动回退为字符极光场）"
  :frame-rate 24
  :background "#040712"
  :range '(-1.2 1.2)
  :ramp " .:-=+*#%@"
  :palette '("#071526" "#0E524E" "#1BD996" "#64D2FF" "#8B5CF6")
  :value (lambda (x y ctx)
           (let ((t0 (* 0.6 (plist-get ctx :elapsed))))
             (+ (* 0.65 (sin (+ (* x 0.14) t0)))
                (* 0.45 (cos (- (* y 0.22) (* t0 0.7))))))))

(etaf-screensaver-define-field-scene starfield-gpu
  :title "星海跃迁"
  :summary "纯 Elisp GPU 60 FPS 深空星海跃迁（无 GPU 时自动回退为字符星空场）"
  :frame-rate 24
  :background "#03050C"
  :range '(-1.0 1.0)
  :ramp "  ..:+=*#@"
  :palette '("#080D1F" "#1D3557" "#60A5FA" "#E2E8F0" "#FEF3C7")
  :value (lambda (x y ctx)
           (let* ((t0 (plist-get ctx :elapsed))
                  (dx (- x (* 0.5 (plist-get ctx :columns))))
                  (dy (- y (* 0.5 (plist-get ctx :rows))))
                  (r (sqrt (+ (* dx dx) (* dy dy 3.0)))))
             (sin (- (* r 0.35) (* t0 2.4))))))

(etaf-screensaver-define-field-scene plasma-gpu
  :title "流光等离子"
  :summary "纯 Elisp GPU 60 FPS 流光等离子光波（无 GPU 时自动回退为字符波纹场）"
  :frame-rate 24
  :background "#070612"
  :range '(-1.5 1.5)
  :ramp " .:-=+*#%@"
  :palette '("#1E1B4B" "#4338CA" "#0EA5E9" "#22D3EE" "#F472B6")
  :value (lambda (x y ctx)
           (let ((t0 (* 0.8 (plist-get ctx :elapsed))))
             (+ (sin (+ (* x 0.18) t0))
                (* 0.6 (cos (+ (* y 0.24) (* t0 0.9))))))))

(provide 'etaf-screensaver-egfx)
;;; etaf-screensaver-egfx.el ends here
