;;; etaf-ui-status.el --- Status, progress and loading ETAF Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Status and feedback Components: Alert, Progress, Spinner, Skeleton and
;; Empty state.  All values remain caller-owned; animated variants ride the
;; shared `etaf-anim' clock.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)

(defun etaf-ui--progress-percent (value max)
  "Validate reactive VALUE and MAX and return percentage in [0.0, 100.0]."
  (let ((current (etaf-ui--reactive-value value))
        (limit (etaf-ui--reactive-value max)))
    (etaf-check-prop :max limit (and (numberp limit) (> limit 0))
                     "a positive number" 'etaf-ui-progress)
    (etaf-check-prop :value current (and (numberp current) (<= 0 current limit))
                     "a number from zero through :max" 'etaf-ui-progress)
    (/ (* 100.0 current) limit)))

(etaf-define-component etaf-ui--animated-progress (&key value max label variant)
  "Render a progress bar whose fill follows VALUE smoothly on the shared clock."
  :bindings
  ((value-prop (etaf-prop :value))
   (max-prop (etaf-prop :max))
   (shown (etaf-transition
           (lambda ()
             (etaf-ui--progress-percent (etaf-value value-prop)
                                        (etaf-value max-prop)))
           :duration 0.22 :easing 'ease-out
           :name 'etaf-ui-progress)))
  :render
  (let* ((percent (max 0.0 (min 100.0 (etaf-animation-quantize
                                       (etaf-value shown) 0.5))))
         (rounded (round percent))
         (fill-cls (concat "etaf-progress-fill "
                           (symbol-name (or variant 'success)))))
    (ignore value max)
    (etaf-view
     (column :class "etaf-progress"
       (row :item-gap '(ch 1)
         (etaf-ui-label :text label :variant 'strong)
         (etaf-ui-label :text (format "%d%%" rounded) :variant 'muted))
       (box :class "etaf-progress-track"
         (box :class fill-cls :width (list '% percent))))))
  :styles
  (("&" :width stretch)
   (".etaf-progress-track"
    :width stretch :height (lh 1)
    :background-color (etaf-theme-token :ui-progress-track "#E2E8F0"))
   (".etaf-progress-fill"
    :height (lh 1)
    :background-color (etaf-theme-token :ui-fg "#252A2E"))
   (".etaf-progress-fill.success"
    :background-color (etaf-theme-token :ui-success-fg "#2F6B43"))
   (".etaf-progress-fill.warning"
    :background-color (etaf-theme-token :ui-warning-fg "#8A4B08"))
   (".etaf-progress-fill.danger"
    :background-color (etaf-theme-token :ui-danger-fg "#FF6B6B"))
   (".etaf-progress-fill.info"
    :background-color (etaf-theme-token :ui-info-fg "#155E75"))))

(etaf-define-component etaf-ui-progress
    (&key value (max 100) label (variant 'success) animated)
  "Render VALUE out of positive MAX; both accept numbers or reactive values."
  :render
  (if animated
      (progn
        (etaf-ui--progress-percent value max)
        (etaf-view
         (etaf-ui--animated-progress
          :value value :max max :label label :variant variant)))
    (let ((percent (round (etaf-ui--progress-percent value max)))
          (fill-cls (concat "etaf-progress-fill "
                            (symbol-name (or variant 'success)))))
      (etaf-view
       (column :class "etaf-progress"
         (row :item-gap '(ch 1)
           (etaf-ui-label :text label :variant 'strong)
           (etaf-ui-label :text (format "%d%%" percent) :variant 'muted))
         (box :class "etaf-progress-track"
           (box :class fill-cls :width (list '% percent)))))))
  :styles
  (("&" :width stretch)
   (".etaf-progress-track"
    :width stretch :height (lh 1)
    :background-color (etaf-theme-token :ui-progress-track "#E2E8F0"))
   (".etaf-progress-fill"
    :height (lh 1)
    :background-color (etaf-theme-token :ui-fg "#252A2E"))
   (".etaf-progress-fill.success"
    :background-color (etaf-theme-token :ui-success-fg "#2F6B43"))
   (".etaf-progress-fill.warning"
    :background-color (etaf-theme-token :ui-warning-fg "#8A4B08"))
   (".etaf-progress-fill.danger"
    :background-color (etaf-theme-token :ui-danger-fg "#FF6B6B"))
   (".etaf-progress-fill.info"
    :background-color (etaf-theme-token :ui-info-fg "#155E75"))))

(etaf-define-component etaf-ui-alert
    (&key title message (variant 'info) dismissible on-dismiss)
  "Render status text; DISMISSIBLE invokes caller-owned ON-DISMISS."
  :validate
  (progn
    (etaf-check-prop :title title (or (null title) (stringp title))
                     "a string or nil" 'etaf-ui-alert)
    (etaf-check-prop :on-dismiss on-dismiss
                     (or (not dismissible) (functionp on-dismiss))
                     "a function when dismissible" 'etaf-ui-alert))
  :render
  (etaf-view
   (flex :class (concat "etaf-alert " (symbol-name (or variant 'info)))
         :role 'alert
     (column :flex-grow 1 :min-width '(px 0)
       (box :class "etaf-alert-title" (expr (etaf-ui--text-value title)))
       (box :class "etaf-alert-message" :wrap-mode 'word
            (expr (etaf-ui--text-value message))))
     (expr
      (when dismissible
        (etaf-view
         (etaf-ui-button :label "×" :variant 'ghost :aria-label "Dismiss"
                         :on-press on-dismiss))))))
  :styles
  (("&" :width stretch :padding ((lh 1) (ch 2)) :column-gap (ch 1)
        :color (etaf-theme-token :ui-fg "#252A2E")
        :background-color (etaf-theme-token :ui-bg "#FFFDF8"))
   ("&.info"
    :color (etaf-theme-token :ui-info-fg "#155E75")
    :background-color (etaf-theme-token :ui-info-bg "#E0F2FE"))
   ("&.success"
    :color (etaf-theme-token :ui-success-fg "#2F6B43")
    :background-color (etaf-theme-token :ui-success-bg "#DCEBDD"))
   ("&.warning"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08")
    :background-color (etaf-theme-token :ui-warning-bg "#FFF3D6"))
   ("&.danger"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B")
    :background-color (etaf-theme-token :ui-danger-bg "#FFF0F0"))
   (".etaf-alert-title" :font-weight bold)))

(etaf-define-component etaf-ui-empty
    (&key (title "Nothing here") description action-label on-action)
  "Render an empty state with optional description and action."
  :validate
  (etaf-check-prop :on-action on-action
                   (or (null action-label) (functionp on-action))
                   "a function when :action-label is supplied" 'etaf-ui-empty)
  :view
  (column :class "etaf-empty" :cross-align 'center
    (etaf-ui-label :text title :variant 'strong)
    (etaf-ui-label :text description :variant 'muted)
    (expr (when action-label
            (etaf-view (etaf-ui-button :label action-label :on-press on-action)))))
  :styles
  (("&" :width stretch :padding ((lh 1) (ch 2)) :item-gap (lh 1))))

(etaf-define-component etaf-ui--animated-skeleton (&key width height)
  "Render a subtly pulsing loading placeholder on the shared clock."
  :bindings
  ((pulse (etaf-animation-frames '(0.0 0.35 0.7 1.0 0.7 0.35)
                                 :interval 0.18 :name 'etaf-ui-skeleton)))
  :render
  (let ((alpha (etaf-value pulse)))
    (etaf-node
     'box
     (append
      (list :class "etaf-skeleton is-animated" :width width :height height)
      (when (> alpha 0.0)
        (list :background-color
              (etaf-theme-token
               :ui-progress-track "#E2E8F0"
               (lambda (base)
                 (let ((peak (etaf-ui--state-hover-shift base)))
                   (if (and (stringp base) (stringp peak))
                       (etaf-color-mix base peak alpha)
                     base)))))))
     nil))
  :styles
  (("&.etaf-skeleton"
    :background-color (etaf-theme-token :ui-progress-track "#E2E8F0"))))

(etaf-define-component etaf-ui-skeleton (&key (width 'stretch) (height '(lh 1)) animated)
  "Render a loading placeholder with WIDTH and HEIGHT."
  :render
  (if animated
      (etaf-view (etaf-ui--animated-skeleton :width width :height height))
    (etaf-view
     (box :class "etaf-skeleton" :width width :height height)))
  :styles
  (("&.etaf-skeleton"
    :background-color (etaf-theme-token :ui-progress-track "#E2E8F0"))))

(defconst etaf-ui--spinner-styles
  '((braille . (2 ("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")))
    (dots    . (3 ("·  " "·· " "···" "·· ")))
    (line    . (1 ("|" "/" "-" "\\")))
    (meter   . (1 ("▁" "▂" "▃" "▄" "▅" "▆" "▇" "█" "▇" "▆" "▅" "▄" "▃" "▂"))))
  "Spinner styles as (NAME . (CELL-WIDTH FRAME-LIST)).")

(etaf-define-component etaf-ui-spinner
    (&key (style 'braille) label (variant 'info) (interval 0.09))
  "Render a shared-clock loading indicator with fixed width and optional LABEL."
  :validate
  (progn
    (etaf-check-prop :style style (and (symbolp style)
                                       (assq style etaf-ui--spinner-styles))
                     "braille, dots, line or meter" 'etaf-ui-spinner)
    (etaf-check-prop :label label (or (null label) (stringp label))
                     "a string or nil" 'etaf-ui-spinner)
    (etaf-check-prop :interval interval (and (numberp interval) (> interval 0))
                     "a positive number" 'etaf-ui-spinner))
  :bindings
  ((style-prop (etaf-prop :style))
   (interval-prop (etaf-prop :interval))
   (active-frame (etaf-ref nil :name 'etaf-ui-spinner-source)))
  :setup
  (etaf-watch
   (lambda ()
     (cons (etaf-value style-prop) (etaf-value interval-prop)))
   (lambda (pair _old)
     (let* ((spec (or (cdr (assq (car pair) etaf-ui--spinner-styles))
                      (cdr (assq 'braille etaf-ui--spinner-styles))))
            (iv (if (and (numberp (cdr pair)) (> (cdr pair) 0))
                    (cdr pair) 0.09))
            (anim (etaf-animation-frames
                   (cadr spec) :interval iv :name 'etaf-ui-spinner)))
       (etaf-set-value active-frame anim)
       (lambda () (etaf-animation-stop anim))))
   :immediate t :test #'equal)
  :render
  (let* ((spec (or (cdr (assq style etaf-ui--spinner-styles))
                   (cdr (assq 'braille etaf-ui--spinner-styles))))
         (glyph-width (car spec))
         (glyph-cls (concat "etaf-spinner-glyph "
                            (symbol-name (or variant 'info))))
         (frame-source (etaf-value active-frame)))
    (etaf-view
     (row :class (format "etaf-spinner %s" style) :role 'status
          :item-gap '(ch 1) :cross-align 'center
       (box :class glyph-cls :width (list 'ch glyph-width)
            (expr (if frame-source (etaf-value frame-source) (caadr spec))))
       (expr (when label
               (etaf-view (etaf-ui-label :text label :variant 'muted)))))))
  :styles
  ((".etaf-spinner-glyph"
    :height (lh 1) :flex-shrink 0
    :color (etaf-theme-token :ui-fg "#252A2E"))
   (".etaf-spinner-glyph.info"
    :color (etaf-theme-token :ui-info-fg "#155E75"))
   (".etaf-spinner-glyph.success"
    :color (etaf-theme-token :ui-success-fg "#2F6B43"))
   (".etaf-spinner-glyph.warning"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08"))
   (".etaf-spinner-glyph.danger"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B"))))

(provide 'etaf-ui-status)
;;; etaf-ui-status.el ends here
