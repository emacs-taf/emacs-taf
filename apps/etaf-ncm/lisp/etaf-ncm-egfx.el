;;; etaf-ncm-egfx.el --- Optional pure-Elisp 60 FPS GPU audio spectrum for etaf-ncm -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Provides a silky-smooth 60 FPS pure-Elisp hardware-accelerated audio
;; spectrum visualizer for the `etaf-ncm' now-playing page via `etaf-canvas'
;; and `egfx'.  Interpolates 12 Hz Goertzel meter readings into 60 FPS
;; ballistic capsule bars with floating gravity peak-hold caps and
;; light/dark surface-adaptive colors, falling back cleanly to Unicode
;; eighth-block bars when GPU layers are unavailable.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-canvas-size "egfx" (canvas))
(declare-function egfx-draw "egfx" (canvas items))

(defcustom etaf-ncm-visualizer-backend 'auto
  "Rendering backend for the now-playing audio spectrum in `etaf-ncm'.
`auto' (default) uses hardware-accelerated `egfx' vector spectrum bars when
available in a graphical frame, falling back seamlessly to Unicode text bars
otherwise.  `gpu' prefers the GPU canvas with automatic fallback, and `text'
forces Unicode eighth-block bars."
  :type '(choice (const :tag "Auto (GPU when available)" auto)
                 (const :tag "GPU canvas" gpu)
                 (const :tag "Unicode text bars" text))
  :group 'etaf-ncm)

(defconst etaf-ncm--visualizer-bands 32
  "Number of GPU spectrum bars drawn across the now-playing visualizer.")

(defun etaf-ncm--visualizer-gpu-p ()
  "Return non-nil when the `etaf-ncm' now-playing spectrum should use GPU."
  (and (memq etaf-ncm-visualizer-backend '(auto gpu))
       (not noninteractive)
       (display-graphic-p)
       (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (egfx-available-p 'gpu)
       t))

(defun etaf-ncm--visualizer-read (source)
  "Read current value from reactive SOURCE (`etaf-ref', computed, fn, or val)."
  (cond
   ((or (etaf-ref-p source) (etaf-computed-p source)) (etaf-value source))
   ((functionp source) (funcall source))
   (t source)))

(defun etaf-ncm--visualizer-hex (color fallback)
  "Return #RRGGBB string from COLOR or FALLBACK."
  (if (and (stringp color) (string-match "\\`#[0-9a-fA-F]\\{6\\}" color))
      (substring color 0 7)
    fallback))

(defun etaf-ncm--visualizer-hex-rgb (hex)
  "Decode #RRGGBB HEX string into float list `(R G B)' in 0..1."
  (let ((n (string-to-number (substring (etaf-ncm--visualizer-hex hex "#ec4141") 1 7) 16)))
    (list (/ (float (ash (logand n #xff0000) -16)) 255.0)
          (/ (float (ash (logand n #x00ff00) -8)) 255.0)
          (/ (float (logand n #x0000ff)) 255.0))))

(defun etaf-ncm--visualizer-rgb-hex (r g b)
  "Encode float R G B in 0..1 into `#RRGGBB'."
  (format "#%02x%02x%02x"
          (round (* 255.0 (max 0.0 (min 1.0 r))))
          (round (* 255.0 (max 0.0 (min 1.0 g))))
          (round (* 255.0 (max 0.0 (min 1.0 b))))))

(defun etaf-ncm--visualizer-blend (hex-a hex-b t-val)
  "Linearly blend HEX-A toward HEX-B by T-VAL in 0..1."
  (let* ((a (etaf-ncm--visualizer-hex-rgb hex-a))
         (b (etaf-ncm--visualizer-hex-rgb hex-b))
         (u (max 0.0 (min 1.0 (float t-val)))))
    (etaf-ncm--visualizer-rgb-hex
     (+ (nth 0 a) (* (- (nth 0 b) (nth 0 a)) u))
     (+ (nth 1 a) (* (- (nth 1 b) (nth 1 a)) u))
     (+ (nth 2 a) (* (- (nth 2 b) (nth 2 a)) u)))))

(defun etaf-ncm--visualizer-luminance (hex)
  "Return perceptual luminance of HEX in 0..1."
  (let ((rgb (etaf-ncm--visualizer-hex-rgb hex)))
    (+ (* 0.2126 (nth 0 rgb))
       (* 0.7152 (nth 1 rgb))
       (* 0.0722 (nth 2 rgb)))))

(defun etaf-ncm--visualizer-saturation (hex)
  "Return HSV saturation of HEX in 0..1."
  (let* ((rgb (etaf-ncm--visualizer-hex-rgb hex))
         (hi (max (nth 0 rgb) (nth 1 rgb) (nth 2 rgb)))
         (lo (min (nth 0 rgb) (nth 1 rgb) (nth 2 rgb))))
    (if (<= hi 1e-5) 0.0 (/ (- hi lo) hi))))

(defun etaf-ncm--visualizer-palette (accent surface-color)
  "Derive a vivid, surface-adaptive palette plist from ACCENT and SURFACE-COLOR."
  (let* ((bg (etaf-ncm--visualizer-hex surface-color "#14171c"))
         (light-p (> (etaf-ncm--visualizer-luminance bg) 0.55))
         (brand (if light-p "#d8232a" "#ec4141"))
         (raw-ac (etaf-ncm--visualizer-hex accent brand))
         (sat (etaf-ncm--visualizer-saturation raw-ac))
         (lum (etaf-ncm--visualizer-luminance raw-ac))
         ;; Low-saturation or muddy cover tones blend cleanly toward brand accent
         ;; so bars stay crisp and match the active lyric & progress bar.
         (vivid (cond
                 ((< sat 0.24) brand)
                 ((and light-p (< lum 0.16)) (etaf-ncm--visualizer-blend raw-ac brand 0.65))
                 ((and light-p (> lum 0.72)) (etaf-ncm--visualizer-blend raw-ac brand 0.55))
                 ((and (not light-p) (< lum 0.22)) (etaf-ncm--visualizer-blend raw-ac "#ff7b72" 0.35))
                 (t raw-ac))))
    (if light-p
        (list :light-p t
              :bg bg
              :bar-top (etaf-ncm--visualizer-blend vivid "#ff7a6b" 0.28)
              :bar-bot vivid
              :cap (etaf-ncm--visualizer-blend vivid "#7f1d1d" 0.18)
              :cap-alpha 0.92
              :tick "#94a3b8"
              :tick-alpha 0.35
              :glow vivid
              :glow-alpha 0.14)
      (list :light-p nil
            :bg bg
            :bar-top (etaf-ncm--visualizer-blend vivid "#fff0eb" 0.42)
            :bar-bot vivid
            :cap "#fff5f0"
            :cap-alpha 0.92
            :tick "#ffffff"
            :tick-alpha 0.16
            :glow vivid
            :glow-alpha 0.26))))

(defun etaf-ncm--visualizer-resample (levels bands)
  "Resample LEVELS list/vector into BANDS perceptually balanced floats in 0..1.
Applies gentle pink-noise treble compensation and 3-tap spatial smoothing so
vocals and upper harmonics animate the full width alongside bass hits."
  (let* ((raw (make-vector bands 0.0))
         (out (make-vector bands 0.0))
         (src (cond ((vectorp levels) levels)
                    ((listp levels) (vconcat levels))
                    (t [])))
         (n (length src)))
    (when (> n 0)
      (dotimes (i bands)
        (let* ((u (/ (float i) (max 1 (1- bands))))
               (pos (* u (1- n)))
               (lo (floor pos))
               (hi (min (1- n) (1+ lo)))
               (frac (- pos lo))
               (v0 (float (or (aref src lo) 0.0)))
               (v1 (float (or (aref src hi) 0.0)))
               (interp (+ v0 (* (- v1 v0) frac)))
               ;; Perceptual 1/f tilt: boost higher bands gently without clipping bass.
               (tilt (+ 1.0 (* 0.85 (expt u 1.15))))
               (val (min 1.0 (max 0.0 (* interp tilt)))))
          (aset raw i val)))
      ;; Light 3-tap spatial smoothing for cohesive musical wave contours.
      (dotimes (i bands)
        (let* ((l (aref raw (max 0 (1- i))))
               (c (aref raw i))
               (r (aref raw (min (1- bands) (1+ i)))))
          (aset out i (min 1.0 (+ (* 0.18 l) (* 0.64 c) (* 0.18 r)))))))
    out))

(defun etaf-ncm--visualizer-render-bars (cur peaks w h pal)
  "Build GPU draw command list for smoothed CUR and PEAKS vectors in W x H."
  (let* ((bands (length cur))
         (bg (plist-get pal :bg))
         (bar-top (plist-get pal :bar-top))
         (bar-bot (plist-get pal :bar-bot))
         (cap-col (plist-get pal :cap))
         (cap-alpha (plist-get pal :cap-alpha))
         (tick-col (plist-get pal :tick))
         (tick-alpha (plist-get pal :tick-alpha))
         (glow-col (plist-get pal :glow))
         (glow-alpha (plist-get pal :glow-alpha))
         (w (max 64.0 (float w)))
         (h (max 24.0 (float h)))
         (pad-x 4.0)
         (pad-top 5.0)
         (pad-bot 4.0)
         (usable-w (max 32.0 (- w (* 2.0 pad-x))))
         (usable-h (max 12.0 (- h pad-top pad-bot)))
         (base-y (- h pad-bot))
         (slot (/ usable-w (float bands)))
         (bw (max 2.6 (* slot 0.62)))
         (rad (min 2.4 (* 0.45 bw)))
         (avg (/ (cl-loop for i below bands sum (aref cur i)) (float (max 1 bands))))
         (cmds (list (list :clear bg))))
    ;; Soft ambient energy aura behind active bars
    (when (> avg 0.05)
      (let ((rad-g (* w 0.36)))
        (push (list :circle :at (list (* 0.5 w) (* 0.85 h)) :radius rad-g
                    :fill glow-col :opacity (min glow-alpha (* avg glow-alpha 2.2))
                    :gradient (list :radial (list (* 0.5 w) (* 0.85 h) rad-g)
                                    :to (concat glow-col "00")))
              cmds)))
    ;; 32 rounded capsule bars + subtle resting ticks + floating gravity peak caps
    (dotimes (i bands)
      (let* ((lvl (min 0.98 (max 0.0 (aref cur i))))
             (pk (min 1.0 (max lvl (aref peaks i))))
             (bx (+ pad-x (* i slot) (* 0.19 slot)))
             (bh (max 2.6 (* usable-h lvl)))
             (by (- base-y bh))
             (cap-h 2.2)
             (cap-y (max pad-top (- base-y (* usable-h pk) cap-h 2.0))))
        ;; Subtle resting baseline tick under each bar
        (push (list :box :at (list bx (- base-y 2.0)) :size (list bw 2.0) :radius 1.0
                    :fill tick-col :opacity tick-alpha)
              cmds)
        ;; Active bar capsule with vertical gradient
        (when (> lvl 0.015)
          (push (list :box :at (list bx by) :size (list bw bh) :radius rad
                      :fill bar-top
                      :gradient (list :linear (list bx by bx base-y) :to bar-bot))
                cmds))
        ;; Floating peak-hold cap whenever bar has lifted above resting baseline
        (when (> pk 0.08)
          (push (list :box :at (list bx cap-y) :size (list bw cap-h) :radius 1.1
                      :fill cap-col :opacity (* cap-alpha (min 1.0 (* pk 3.2))))
                cmds))))
    (nreverse cmds)))

(defun etaf-ncm--visualizer-draw-commands (levels accent panel-color w h)
  "Build pure-Elisp 32-band GPU spectrum draw commands for W x H."
  (let* ((vals (etaf-ncm--visualizer-resample levels etaf-ncm--visualizer-bands))
         (pal (etaf-ncm--visualizer-palette accent panel-color)))
    (etaf-ncm--visualizer-render-bars vals vals w h pal)))

(defun etaf-ncm--visualizer-make-on-frame (spectrum-source playing-source accent surface-color)
  "Return a 60 FPS `:on-frame' callback driving ballistic spectrum bars.
Reads SPECTRUM-SOURCE and PLAYING-SOURCE on each frame with zero ETAF layout
re-renders, smooths 12 Hz audio meter readings to 60 FPS with fast attack and
exponential release, and animates floating gravity peak-hold caps."
  (let* ((bands etaf-ncm--visualizer-bands)
         (cur (make-vector bands 0.0))
         (peaks (make-vector bands 0.0))
         (holds (make-vector bands 0.0))
         (vels (make-vector bands 0.0))
         (pal (etaf-ncm--visualizer-palette accent surface-color))
         (settled nil)
         (last-size nil))
    (lambda (cv elapsed dt)
      (let* ((sz (or (egfx-canvas-size cv) '(400.0 . 64.0)))
             (w (car sz))
             (h (cdr sz))
             (dt (max 0.004 (min 0.06 (float (or dt 0.016)))))
             (playing (etaf-ncm--visualizer-read playing-source))
             (levels (and playing (etaf-ncm--visualizer-read spectrum-source)))
             (targets (if levels
                          (etaf-ncm--visualizer-resample levels bands)
                        (make-vector bands 0.0)))
             (peak-signal 0.0)
             (rise (- 1.0 (exp (* -28.0 dt))))
             (fall (- 1.0 (exp (* -8.5 dt))))
             (moving nil))
        (dotimes (i bands)
          (let ((v (aref targets i)))
            (when (> v peak-signal) (setq peak-signal v))))
        ;; While playing during decoder startup/seek silence, emit a calm
        ;; musical ripple so the band feels alive instead of stuck.
        (when (and playing (< peak-signal 0.015))
          (dotimes (i bands)
            (let* ((u (/ (float i) (float (max 1 (1- bands)))))
                   (env (sin (* u float-pi)))
                   (wave (+ 0.5 (* 0.5 (sin (+ (* elapsed 3.4) (* i 0.48))))
                            (* 0.28 (cos (- (* elapsed 2.1) (* i 0.27)))))))
              (aset targets i (* env (+ 0.05 (* 0.14 wave)))))))
        (dotimes (i bands)
          (let* ((tgt (aref targets i))
                 (c (aref cur i))
                 (nc (if (> tgt c)
                         (+ c (* (- tgt c) rise))
                       (+ c (* (- tgt c) fall))))
                 (nc (if (< nc 0.004) 0.0 nc))
                 (p (aref peaks i))
                 (hd (aref holds i))
                 (vl (aref vels i)))
            (if (>= nc p)
                (setq p nc hd 0.20 vl 0.0)
              (if (> hd 0.0)
                  (setq hd (max 0.0 (- hd dt)))
                (setq vl (+ vl (* 2.6 dt))
                      p (max nc (- p (* vl dt))))))
            (when (< p 0.004) (setq p 0.0 vl 0.0))
            (when (or (> nc 0.004) (> p 0.004) (> (abs (- nc c)) 0.001))
              (setq moving t))
            (aset cur i nc)
            (aset peaks i p)
            (aset holds i hd)
            (aset vels i vl)))
        (when (or playing moving (not settled) (not (equal sz last-size)))
          (setq last-size sz
                settled (and (not playing) (not moving)))
          (egfx-draw cv (etaf-ncm--visualizer-render-bars cur peaks w h pal)))))))

(provide 'etaf-ncm-egfx)
;;; etaf-ncm-egfx.el ends here
