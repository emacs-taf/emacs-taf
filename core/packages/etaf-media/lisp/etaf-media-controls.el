;;; etaf-media-controls.el --- Headless scrubber and icon helpers for etaf-media -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Self-contained headless controls for `etaf-media': interactive scrub slider
;; (`etaf-media--scrubber') built strictly from `etaf' `flex'/`box'/`text'
;; primitives and single-cell Unicode icon helpers (`etaf-media--icon',
;; `etaf-media--toggle-icon').
;;
;; Applications that prefer a custom UI library can supply overrides via the
;; `:controls' plist prop (`:icon', `:toggle-icon', `:scrubber'), the
;; `etaf-media-controls' Context key, or `etaf-media--controls-hooks'.

;;; Code:

(require 'cl-lib)
(require 'etaf)

(defvar etaf-media--controls-hooks nil
  "Optional global plist of custom media control renderers.
Supported keys are `:icon', `:toggle-icon', and `:scrubber'; each value is a
function receiving a normalized property plist and returning an ETAF node or
nil to fall back to the built-in headless control.")

(defconst etaf-media--icon-glyphs
  '((play . "▶")
    (pause . "⏸")
    (previous . "⏮")
    (next . "⏭")
    (step-back . "◁")
    (step-forward . "▷")
    (volume . "♪")
    (volume-mute . "×")
    (expand . "⤢")
    (compress . "⤡")
    (close . "✕")
    (chevron-left . "‹")
    (chevron-right . "›")
    (zoom-in . "+")
    (zoom-out . "−")
    (external-link . "↗")
    (music . "♫")
    (video . "▶")
    (image . "▣"))
  "Self-contained 1-cell Unicode glyphs for headless `etaf-media' controls.")

(defun etaf-media--ctrl-reactive-value (value)
  "Return VALUE, reading it when it is an ETAF ref or computed."
  (if (or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-value value)
    value))

(defun etaf-media--ctrl-hook (controls key)
  "Resolve optional renderer hook KEY from CONTROLS, Context, or globals."
  (or (and (listp controls) (plist-get controls key))
      (let ((ctx (etaf-inject 'etaf-media-controls nil)))
        (and (listp ctx) (plist-get ctx key)))
      (and (listp etaf-media--controls-hooks)
           (plist-get etaf-media--controls-hooks key))))

(defun etaf-media--icon-glyph (name)
  "Return the single-cell Unicode glyph string for icon NAME."
  (let ((sym (cond ((symbolp name) name)
                   ((and (stringp name) (> (length name) 0)) (intern name))
                   (t nil))))
    (or (cdr (assq sym etaf-media--icon-glyphs))
        (and sym (symbol-name sym))
        "?")))

(defun etaf-media--icon-label (aria-label help-echo fallback)
  "Return ARIA-LABEL, else string HELP-ECHO, else FALLBACK string."
  (cond ((stringp aria-label) aria-label)
        ((stringp help-echo) help-echo)
        ((symbolp fallback) (symbol-name fallback))
        ((stringp fallback) fallback)
        (t "icon")))

(etaf-define-component etaf-media--icon
    (&key name set size color face (lines 1) (min-width 2)
          help-echo on-press tab-index aria-label id class ref controls)
  "Render one headless Unicode icon, delegating to `:icon' hook if provided."
  :render
  (let* ((hook (etaf-media--ctrl-hook controls :icon))
         (custom (when (functionp hook)
                   (funcall hook
                            (list :name name :set set :size size :color color
                                  :face face :lines lines :min-width min-width
                                  :help-echo help-echo :on-press on-press
                                  :tab-index tab-index :aria-label aria-label
                                  :id id :class class :ref ref)))))
    (or custom
        (let* ((glyph (etaf-media--icon-glyph name))
               (fg (or color (and (consp face) (plist-get face :foreground))))
               (bg (and (consp face) (plist-get face :background)))
               (attrs
                (append
                 (list :role (if on-press 'button 'img)
                       :aria-label (etaf-media--icon-label aria-label help-echo name)
                       :on-press on-press
                       :tab-index (and on-press (or tab-index 0))
                       :width 'max-content
                       :min-width (list 'ch (max 1 (or min-width 2)))
                       :height (list 'lh (max 1 (or lines 1)))
                       :text-align 'center
                       :overflow 'hidden)
                 (when on-press (list :pointer 'hand))
                 (when fg (list :color fg))
                 (when bg (list :background-color bg))
                 (when id (list :id id))
                 (when ref (list :ref ref))
                 (when class (list :class class))
                 (when help-echo (list :help-echo help-echo)))))
          (etaf-node 'box attrs (list (etaf-node 'text nil (list glyph))))))))

(etaf-define-component etaf-media--toggle-icon
    (&key value off on set size color on-color face (lines 1) (min-width 2)
          help-echo on-press tab-index aria-label id class ref controls)
  "Render reactive OFF/ON Unicode icon with retained text updates."
  :render
  (let* ((hook (etaf-media--ctrl-hook controls :toggle-icon))
         (custom (when (functionp hook)
                   (funcall hook
                            (list :value value :off off :on on :set set
                                  :size size :color color :on-color on-color
                                  :face face :lines lines :min-width min-width
                                  :help-echo help-echo :on-press on-press
                                  :tab-index tab-index :aria-label aria-label
                                  :id id :class class :ref ref)))))
    (or custom
        (let* ((off-glyph (etaf-media--icon-glyph off))
               (on-glyph (etaf-media--icon-glyph on))
               (fg (or color (and (consp face) (plist-get face :foreground))))
               (active-fg (or on-color fg))
               (bg (and (consp face) (plist-get face :background)))
               (fallback-label
                (format "%s / %s"
                        (if (symbolp off) (symbol-name off) (format "%s" off))
                        (if (symbolp on) (symbol-name on) (format "%s" on))))
               (attrs
                (append
                 (list :role (if on-press 'button 'img)
                       :aria-label (etaf-media--icon-label
                                    aria-label help-echo fallback-label)
                       :on-press on-press
                       :tab-index (and on-press (or tab-index 0))
                       :width 'max-content
                       :min-width (list 'ch (max 1 (or min-width 2)))
                       :height (list 'lh (max 1 (or lines 1)))
                       :text-align 'center
                       :overflow 'hidden)
                 (when on-press (list :pointer 'hand))
                 (when bg (list :background-color bg))
                 (when id (list :id id))
                 (when ref (list :ref ref))
                 (when class (list :class class))
                 (when help-echo (list :help-echo help-echo)))))
          (etaf-node
           'box attrs
           (list
            (etaf-view
             (text :color (expr (if (etaf-media--ctrl-reactive-value value)
                                    active-fg
                                  fg))
                   (expr (if (etaf-media--ctrl-reactive-value value)
                             on-glyph
                           off-glyph))))))))))

(defun etaf-media--scrubber-ratio (gesture track)
  "Return pointer fraction along TRACK Host for GESTURE, or nil."
  (let* ((window (plist-get gesture :window))
         (buffer (or (plist-get gesture :buffer)
                     (and (window-live-p window) (window-buffer window))))
         (host (or track (plist-get gesture :host-ref)))
         (xy (plist-get gesture :position))
         (runtime (and buffer (etaf-runtime-for-buffer buffer)))
         (geo (and runtime host (etaf-host-ref-geometry runtime host))))
    (when (and (consp xy) (numberp (car xy)))
      (cond
       ((and geo (> (or (plist-get geo :width) 0) 0))
        (max 0.0 (min 1.0 (/ (- (float (car xy)) (float (plist-get geo :x)))
                             (float (plist-get geo :width))))))
       (t
        (when-let* ((bounds (and runtime host
                                 (etaf-host-ref-bounds runtime host))))
          (with-current-buffer buffer
            (let* ((start (car bounds))
                   (end (cdr bounds))
                   (origin (save-excursion
                             (goto-char start)
                             (line-beginning-position)))
                   (left (etaf-string-pixel-width
                          (buffer-substring origin start)))
                   (width (etaf-string-pixel-width
                           (buffer-substring start end))))
              (when (> width 0)
                (max 0.0 (min 1.0 (/ (- (float (car xy)) left) width))))))))))))

(defun etaf-media--scrubber-snap (ratio low high step)
  "Map RATIO in 0..1 into LOW..HIGH, snapped to STEP when non-nil."
  (let ((clamped (max low (min high (+ low (* ratio (- high low)))))))
    (if (null step)
        clamped
      (let ((snapped (+ low (* step (fround (/ (- clamped low) (float step)))))))
        (max low (min high
                      (if (and (integerp low) (integerp high) (integerp step))
                          (round snapped)
                        snapped)))))))

(defun etaf-media--scrubber-fill-width (value min max drag)
  "Compute retained percentage width spec for scrubber VALUE, MIN, MAX, DRAG."
  (let* ((raw (etaf-media--ctrl-reactive-value value))
         (low (etaf-media--ctrl-reactive-value min))
         (high (etaf-media--ctrl-reactive-value max))
         (span (and (numberp low) (numberp high) (- high low)))
         (base (if (and (numberp raw) span (> span 0))
                   (max 0.0 (min 1.0 (/ (float (- raw low)) span)))
                 0.0))
         (live (etaf-value drag)))
    (list '% (* 100.0 (if (and live (equal (cdr live) raw))
                          (car live)
                        base)))))

(defun etaf-media--scrubber-key-step (move value min max step key-step on-change on-commit)
  "Apply keyboard MOVE (`min', `max', -1 or 1) to scrubber and invoke callbacks."
  (let ((low (etaf-media--ctrl-reactive-value min))
        (high (etaf-media--ctrl-reactive-value max))
        (raw (etaf-media--ctrl-reactive-value value)))
    (when (and (numberp low) (numberp high))
      (let* ((amount (or key-step step (/ (- high low) 20.0)))
             (current (if (numberp raw) raw low))
             (next (pcase move
                     ('min low)
                     ('max high)
                     (_ (max low (min high (+ current (* move amount))))))))
        (when (and (integerp low) (integerp high)
                   (not (floatp step)) (not (floatp key-step)))
          (setq next (round next)))
        (when (functionp on-change) (funcall on-change next))
        (when (functionp on-commit) (funcall on-commit next))))))

(etaf-define-component etaf-media--scrubber
    (&key value (min 0) (max 100) step key-step on-change on-commit disabled
          color track-color (bar-height 40) label ref fill-ref controls)
  "Render a headless interactive horizontal scrubber using `flex'/`box'/`text'.
Supports pointer click/drag seeking, Left/Right/Home/End keyboard control,
retained `:fill-ref' geometry updates, and optional `:scrubber' hook overrides."
  :bindings ((drag (etaf-ref nil :name "etaf-media-scrubber-drag"))
             (fill-target (or fill-ref (gensym "etaf-media-scrubber-fill-")))
             (track-target (or ref (gensym "etaf-media-scrubber-track-"))))
  :render
  (let* ((hook (etaf-media--ctrl-hook controls :scrubber))
         (custom (when (functionp hook)
                   (funcall hook
                            (list :value value :min min :max max :step step
                                  :key-step key-step :on-change on-change
                                  :on-commit on-commit :disabled disabled
                                  :color color :track-color track-color
                                  :bar-height bar-height :label label
                                  :ref ref :fill-ref fill-ref)))))
    (or custom
        (let* ((track-rule (make-string 512 ?─))
               (fill-rule (make-string 512 (if (>= (or bar-height 40) 24) ?━ ?─)))
               (report
                (lambda (gesture commit)
                  (when-let* ((ratio (etaf-media--scrubber-ratio
                                      gesture track-target)))
                    (let* ((raw (etaf-media--ctrl-reactive-value value))
                           (low (etaf-media--ctrl-reactive-value min))
                           (high (etaf-media--ctrl-reactive-value max))
                           (next (and (numberp low) (numberp high)
                                      (etaf-media--scrubber-snap
                                       ratio low high step)))
                           (live (cons ratio raw)))
                      (unless (equal (etaf-value drag) live)
                        (etaf-set-value drag live))
                      (if commit
                          (when (and next (functionp on-commit))
                            (funcall on-commit next))
                        (when (and next (functionp on-change))
                          (funcall on-change next)))))))
               (keys
                (unless disabled
                  (list
                   (list "<home>"
                         (lambda ()
                           (etaf-media--scrubber-key-step
                            'min value min max step key-step on-change on-commit))
                         "Start")
                   (list "<end>"
                         (lambda ()
                           (etaf-media--scrubber-key-step
                            'max value min max step key-step on-change on-commit))
                         "End"))))
               (direction
                (unless disabled
                  (lambda (dir)
                    (pcase dir
                      ('left
                       (etaf-media--scrubber-key-step
                        -1 value min max step key-step on-change on-commit)
                       'handled)
                      ('right
                       (etaf-media--scrubber-key-step
                        1 value min max step key-step on-change on-commit)
                       'handled)
                      (_ 'release))))))
          (etaf-view
           (flex :flex-direction 'row :class "etaf-media-scrubber"
                 :width 'stretch :height '(lh 1)
                 :position 'relative :z-index 0 :overflow 'hidden
                 :role 'slider :tab-index (unless disabled 0)
                 :aria-orientation 'horizontal :keys keys
                 :on-direction direction
                 :aria-label (or label "Progress")
                 :disabled disabled
                 :pointer (unless disabled 'hand)
                 :on-press (and (not disabled)
                                (lambda (&optional gesture)
                                  (when gesture
                                    (funcall report gesture nil)
                                    (funcall report gesture t))))
                 :on-drag (and (not disabled)
                               (lambda (gesture)
                                 (unless (plist-get gesture :keyboard)
                                   (funcall report gesture
                                            (eq (plist-get gesture :phase) 'end)))))
                 :ref track-target :id (symbol-name track-target)
             (box :height '(lh 1) :wrap-mode 'none :flex-grow 1
                  :flex-basis '(px 0) :min-width '(px 0)
                  :color (or track-color (etaf-theme-token :ui-border "#C9CED6"))
               (text (expr track-rule)))
             (box :position 'absolute :z-index 0 :left '(px 0) :top '(lh 0)
                  :width (etaf-media--scrubber-fill-width value min max drag)
                  :height '(lh 1) :wrap-mode 'none
                  :color (or color (etaf-theme-token :ui-accent "#2F6FE4"))
                  :ref fill-target :id (symbol-name fill-target)
               (text (expr fill-rule)))))))))

(provide 'etaf-media-controls)
;;; etaf-media-controls.el ends here
