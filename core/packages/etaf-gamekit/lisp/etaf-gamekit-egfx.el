;;; etaf-gamekit-egfx.el --- Pure-Elisp 60 FPS GPU canvas for GameKit -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Exposes a pure-Elisp 60 FPS GPU game canvas (`etaf-gamekit-canvas') with
;; physical key and pointer capture for real-time arcade and interactive games
;; inside GameKit views, built on `etaf-canvas' and `egfx'.  Degrades cleanly
;; to `:fallback-text' when hardware GPU acceleration is unavailable.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(declare-function egfx-available-p "egfx" (&optional backend frame))

(defun etaf-gamekit-canvas-available-p ()
  "Return non-nil when `egfx' GPU game canvas rendering is ready."
  (and (not noninteractive)
       (display-graphic-p)
       (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (egfx-available-p 'gpu)
       t))

(etaf-define-component etaf-gamekit-canvas
    (&key columns rows fps key-mode background draw on-frame on-key on-click
          on-hover on-drag on-ready fallback-text backend id ref class)
  "Present a pure-Elisp 60 FPS GPU game canvas with input capture for GameKit."
  :bindings
  ((eff-cols (or columns 80))
   (eff-rows (or rows 24))
   (eff-fps (or fps 60))
   (eff-key-mode (or key-mode 'raw))
   (eff-backend (or backend 'auto))
   (eff-bg (or background "#05070B")))
  :validate
  (progn
    (etaf-check-prop :columns columns
                     (or (null columns) (and (integerp columns) (> columns 0)))
                     "nil or a positive integer" 'etaf-gamekit-canvas)
    (etaf-check-prop :rows rows
                     (or (null rows) (and (integerp rows) (> rows 0)))
                     "nil or a positive integer" 'etaf-gamekit-canvas)
    (etaf-check-prop :fps fps
                     (or (null fps) (and (numberp fps) (> fps 0)))
                     "nil or a positive number" 'etaf-gamekit-canvas)
    (etaf-check-prop :key-mode key-mode
                     (or (null key-mode) (memq key-mode '(emacs raw)))
                     "nil or one of emacs or raw" 'etaf-gamekit-canvas))
  :view
  (etaf-canvas
   :id id :ref ref :class (or class "etaf-gamekit-canvas")
   :columns eff-cols :rows eff-rows
   :backend eff-backend
   :fps eff-fps
   :key-mode eff-key-mode
   :background eff-bg
   :corner-radius 8
   :draw draw
   :on-frame on-frame
   :on-key on-key
   :on-click on-click
   :on-hover on-hover
   :on-drag on-drag
   :on-ready on-ready
   :fallback-text (or fallback-text "[GameKit GPU Canvas]")))

(provide 'etaf-gamekit-egfx)
;;; etaf-gamekit-egfx.el ends here
