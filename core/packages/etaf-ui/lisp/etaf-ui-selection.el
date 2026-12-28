;;; etaf-ui-selection.el --- Selection and value controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Selection controls are controlled Components.  They compose Button and
;; preserve the same VALUE/ON-CHANGE or writable REF contract as Checkbox.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)

(etaf-define-component etaf-ui-radio
    (&key (value etaf-ui--unsupplied) options (label "Choice")
          (on-change etaf-ui--unsupplied) disabled bind)
  "Render a controlled single-choice RADIO group.
OPTIONS is an alist of unique scalar values and labels.  VALUE/ON-CHANGE or
the writable BIND ref owns the selected value; the Component owns no state."
  :render
  (let* ((input (etaf-ui--controlled-input 'etaf-ui-radio :value bind value on-change))
         (current (etaf-ui--reactive-value (car input)))
         (callback (cdr input)))
    (etaf-ui--selection-options options 'etaf-ui-radio)
    (etaf-check-prop :label label (stringp label) "a string" 'etaf-ui-radio)
    (etaf-check-prop :value current
                     (or (null current) (assoc current options))
                     "nil or a value in :options" 'etaf-ui-radio)
    (etaf-view
     (column :class "etaf-radio-group" :role 'radiogroup
       (etaf-ui-label :text label :variant 'strong)
       (row :class "etaf-radio-options" :focus-group 'horizontal
         (expr
          (mapcar
           (lambda (option)
             (let* ((key (car option))
                    (caption (cdr option))
                    (selected (equal key current)))
               (etaf-node
                'etaf-ui-button
                (append
                 (list :label (concat (if selected "(o) " "( ) ") caption)
                       :aria-label caption :aria-checked selected
                       :class (if selected "etaf-radio-option selected"
                                "etaf-radio-option")
                       :variant 'ghost :disabled disabled
                       :on-press (and (not disabled) callback
                                      (lambda () (funcall callback key))))
                 (when selected (list :hover-style nil)))
                nil)))
           options))))))
  :styles
  (("&" :width stretch)
   (".etaf-radio-options" :item-gap (ch 1))))

(defun etaf-ui--toggle-control
    (component style checked label on-change disabled bind)
  "Render a controlled binary toggle for COMPONENT in STYLE.
STYLE is `checkbox' or `switch'.  CHECKED/ON-CHANGE or writable ref BIND is
resolved through `etaf-ui--controlled-input'.  Each style preserves its own
visual treatment and ARIA role (`checkbox' vs `switch')."
  (let* ((input (etaf-ui--controlled-input component :checked bind checked on-change))
         (source (car input))
         (callback (cdr input))
         (toggle (and (not disabled) callback
                      (lambda ()
                        (funcall callback
                                 (not (etaf-ui--reactive-value source)))))))
    (if (eq style 'switch)
        (let* ((current (etaf-ui--reactive-value source))
               (hover-style
                (unless disabled
                  (if current
                      etaf-ui--button-secondary-hover-style
                    etaf-ui--button-ghost-hover-style)))
               (theme-border (etaf-ui--button-theme-border)))
          (etaf-check-prop :checked current (booleanp current)
                           "a boolean" component)
          (etaf-check-prop :label label (stringp label) "a string" component)
          (etaf-node
           'row
           (append
            (list :class (concat "etaf-switch "
                                 (if disabled "disabled" "enabled")
                                 (if current " checked" ""))
                  :role 'switch :disabled disabled
                  :aria-label label :aria-checked (and current t)
                  :tab-index (unless disabled 0)
                  :pointer (and (not disabled) 'arrow)
                  :hover-style hover-style
                  :on-press toggle)
            (when theme-border (list :border theme-border)))
           (list (format "%s %s" (if current "[x]" "[ ]") label))))
      (etaf-view
       (row
        :class (if disabled "etaf-checkbox disabled" "etaf-checkbox enabled")
        :role 'checkbox :disabled disabled
        :aria-label (etaf-ui--text-value label)
        :aria-checked (and (etaf-ui--reactive-value source) t)
        :tab-index (unless disabled 0)
        :on-press toggle
        (box :class "etaf-checkbox-mark"
             (expr (if (etaf-ui--reactive-value source) "[x]" "[ ]")))
        (expr
         (let ((value (etaf-ui--text-value label)))
           (if (string-empty-p value) "" (concat " " value)))))))))

(etaf-define-component etaf-ui-checkbox
    (&key (checked etaf-ui--unsupplied) label
          (on-change etaf-ui--unsupplied) disabled bind)
  "Render a controlled Checkbox using CHECKED/ON-CHANGE or writable ref BIND.
Non-nil BIND cannot be combined with explicit CHECKED or ON-CHANGE, even nil."
  :render
  (etaf-ui--toggle-control
   'etaf-ui-checkbox 'checkbox checked label on-change disabled bind)
  :styles
  (("&" :width max-content :padding ((lh 0) (ch 0)))
   ("&.enabled" :color (etaf-theme-token :ui-checkbox-enabled-fg "#252A2E"))
   ("&.disabled" :color (etaf-theme-token :ui-checkbox-disabled-fg "#6B7280"))
   (".etaf-checkbox-mark"
    :font-weight bold :width (ch 3)
    :color (etaf-theme-token :ui-button-secondary-fg "#1F4FB0"))
   ("&.disabled .etaf-checkbox-mark"
    :color (etaf-theme-token :ui-disabled-fg "#687386"))))

(etaf-define-component etaf-ui-switch
    (&key (checked etaf-ui--unsupplied) (label "Switch")
          (on-change etaf-ui--unsupplied) disabled bind)
  "Render a controlled binary SWITCH using CHECKED/ON-CHANGE or BIND."
  :render
  (etaf-ui--toggle-control
   'etaf-ui-switch 'switch checked label on-change disabled bind)
  :styles
  (("&" :width max-content :flex-shrink 0
        :padding (etaf-theme-token :ui-button-padding ((lh 0) (ch 1)))
        :border-radius (etaf-theme-token :ui-button-radius (px 0)))
   ("&.enabled" :color (etaf-theme-token :ui-fg "#252A2E"))
   ("&.enabled.checked"
    :color (etaf-theme-token :ui-button-secondary-fg "#1F4FB0")
    :background-color (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"))
   ("&.disabled"
    :color (etaf-theme-token :ui-disabled-fg "#687386")
    :background-color (etaf-theme-token :ui-disabled-bg "#E5E7EB"))
   ("&:focus"
    :background-color (etaf-theme-token
                       :ui-button-ghost-hover-bg
                       (etaf-theme-token :ui-bg "#FFFDF8"
                                         etaf-state-hover-shift)))
   ("&.checked:focus"
    :background-color (etaf-theme-token
                       :ui-button-secondary-hover-bg
                       (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"
                                         etaf-state-hover-shift)))))

(etaf-define-component etaf-ui-slider
    (&key (value etaf-ui--unsupplied) (min 0) (max 100) (step 1)
          (label "Value") (on-change etaf-ui--unsupplied) disabled bind)
  "Render a controlled numeric SLIDER using the native number prompt.
VALUE must be an integer in MIN..MAX; STEP is a positive integer.  The
native prompt keeps editing accessible while the Component remains reusable;
Left and Right change the focused slider by STEP, stopping at MIN and the
largest STEP-aligned value not greater than MAX.  MAX need not be aligned."
  :validate
  (progn
    (etaf-check-prop :min min (integerp min) "an integer" 'etaf-ui-slider)
    (etaf-check-prop :max max (and (integerp max) (<= min max))
                     "an integer greater than or equal to :min" 'etaf-ui-slider)
    (etaf-check-prop :step step (and (integerp step) (> step 0))
                     "a positive integer" 'etaf-ui-slider)
    (etaf-check-prop :label label (stringp label) "a string" 'etaf-ui-slider))
  :render
  (let* ((input (etaf-ui--controlled-input 'etaf-ui-slider :value bind value on-change))
         (current (etaf-ui--reactive-value (car input)))
         (callback (cdr input))
         (last-value (- max (% (- max min) step))))
    (etaf-check-prop :value current
                     (and (integerp current) (<= min current max)
                          (zerop (% (- current min) step)))
                     "an integer aligned to :step within :min..:max" 'etaf-ui-slider)
    (etaf-view
     (column :class "etaf-slider"
       (row :class "etaf-slider-header"
         (etaf-ui-label :text label :variant 'strong)
         (etaf-ui-label :text (format "%d" current) :variant 'muted))
       (etaf-ui-button :label (format "◀  %d  ▶" current) :variant 'secondary
                    :disabled disabled :aria-label label
                    :on-direction
                    (and (not disabled) callback
                         (lambda (direction)
                           (pcase direction
                             ('left (funcall callback (max min (- current step))) 'handled)
                             ('right (funcall callback (min last-value (+ current step))) 'handled)
                             (_ 'release))))
                    :on-press
                    (and (not disabled) callback
                         (lambda ()
                           (let ((next (etaf-call-with-input
                                        (lambda ()
                                          (read-number (format "%s (%d-%d): " label min max)
                                                       current)))))
                             (unless (and (integerp next) (<= min next max)
                                          (zerop (% (- next min) step)))
                               (user-error "%s must be aligned to %d from %d to %d"
                                           label step min max))
                             (funcall callback next))))))))
  :styles
  (("&" :width stretch)
   (".etaf-slider-header" :item-gap (ch 1))))

;;; ---------------------------------------------------------------------------
;;; Range
;;; ---------------------------------------------------------------------------

(defun etaf-ui--range-ratio-at-gesture (gesture track)
  "Return the pointer's fraction along GESTURE's TRACK Host, or nil.
TRACK names the measured Host; GESTURE's own :host-ref is used when TRACK is
nil."
  (let* ((window (plist-get gesture :window))
         (buffer (or (plist-get gesture :buffer)
                     (and (window-live-p window) (window-buffer window))))
         (host (or track (plist-get gesture :host-ref)))
         (xy (plist-get gesture :position))
         (runtime (and buffer (etaf-runtime-for-buffer buffer)))
         (geo (and runtime host (etaf-host-ref-geometry runtime host))))
    (when (and (consp xy) (numberp (car xy)))
      (cond
       ((and geo (> (plist-get geo :width) 0))
        (max 0.0 (min 1.0 (/ (- (float (car xy)) (float (plist-get geo :x)))
                             (float (plist-get geo :width))))))
       (t
        (let ((bounds (and runtime host (etaf-host-ref-bounds runtime host))))
          (when bounds
            (with-current-buffer buffer
              (let* ((start (car bounds))
                     (end (cdr bounds))
                     (origin (save-excursion (goto-char start) (line-beginning-position)))
                     (left (etaf-string-pixel-width (buffer-substring origin start)))
                     (width (etaf-string-pixel-width (buffer-substring start end))))
                (when (> width 0)
                  (max 0.0 (min 1.0 (/ (- (float (car xy)) left) width)))))))))))))

(defun etaf-ui--range-bound-p (value)
  "Return non-nil when VALUE is a static number or a reactive range bound."
  (or (numberp value) (etaf-ref-p value) (etaf-computed-p value)))

(defun etaf-ui--range-live-bounds (min max)
  "Read and validate MIN and MAX at their retained consumer boundary."
  (let ((low (etaf-ui--reactive-value min))
        (high (etaf-ui--reactive-value max)))
    ;; A source may be pending (nil) until backend metadata arrives; the
    ;; Fill already paints an empty span for that state.
    (etaf-check-prop :min low (or (null low) (numberp low))
                     "a number or pending nil" 'etaf-ui-range)
    (etaf-check-prop :max high (or (null high) (numberp high))
                     "a number or pending nil" 'etaf-ui-range)
    (when (and (numberp low) (numberp high))
      (etaf-check-prop :max high (>= high low)
                       "greater than or equal to :min" 'etaf-ui-range))
    (cons low high)))

(defun etaf-ui--range-value-at-ratio (ratio min max step)
  "Return RATIO of the MIN..MAX span clamped to the bounds and snapped to STEP."
  (let ((clamped (max min (min max (+ min (* ratio (- max min)))))))
    (if (null step)
        clamped
      (let ((snapped (+ min (* step (fround (/ (- clamped min) (float step)))))))
        (max min (min max (if (and (integerp min) (integerp max) (integerp step))
                              (round snapped)
                            snapped)))))))

(defvar etaf-ui--range-rule-cache (make-hash-table :test #'equal)
  "Cached single-row SVG rule strings keyed by `(WIDTH HEIGHT BAR-HEIGHT)'.")

(defconst etaf-ui--range-rule-cache-limit 256
  "Maximum cached SVG rule descriptors before clearing.")

(defun etaf-ui--range-rule (bar-height)
  "Build the single-row SVG or Unicode rule string for BAR-HEIGHT percent."
  (if (plist-get (etaf-display-capabilities) :svg)
      (let* ((width (max 1 (ceiling (or (car (etaf-viewport))
                                        (frame-pixel-width)))))
             (height (cdr (etaf-ui--canvas-cell)))
             (key (list width height bar-height)))
        (or (gethash key etaf-ui--range-rule-cache)
            (let* ((ink (max 1 (round (* height (/ bar-height 100.0)))))
                   (image
                    (create-image
                     (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'><rect y='%d' width='%d' height='%d' fill='currentColor'/></svg>"
                             width height (/ (- height ink) 2) width ink)
                     'svg t :ascent 'center :scale 1))
                   (rule (propertize " " 'display
                                     (list (list 'slice 0 0 width height) image))))
              (when (>= (hash-table-count etaf-ui--range-rule-cache)
                        etaf-ui--range-rule-cache-limit)
                (clrhash etaf-ui--range-rule-cache))
              (puthash key rule etaf-ui--range-rule-cache))))
    (make-string 512 ?─)))

(defun etaf-ui--range-handle-gesture
    (gesture mode track-target value min max step drag on-change on-commit)
  "Apply pointer GESTURE in MODE (`drag', `end', or `click') to a range."
  (when-let* ((ratio (etaf-ui--range-ratio-at-gesture gesture track-target)))
    (let* ((raw (etaf-ui--reactive-value value))
           (bounds (etaf-ui--range-live-bounds min max))
           (low (car bounds))
           (high (cdr bounds))
           (next (and (numberp low) (numberp high)
                      (etaf-ui--range-value-at-ratio ratio low high step))))
      (pcase mode
        ('drag
         (let ((live (cons ratio raw)))
           (unless (equal (etaf-value drag) live)
             (etaf-set-value drag live)))
         (when (and next on-change) (funcall on-change next)))
        ('end
         (when (etaf-value drag) (etaf-set-value drag nil))
         (when (and next on-commit) (funcall on-commit next)))
        ('click
         (when (etaf-value drag) (etaf-set-value drag nil))
         (when (and next on-change) (funcall on-change next))
         (when (and next on-commit) (funcall on-commit next)))))))

(defun etaf-ui--range-key-step (move value min max step key-step on-change on-commit)
  "Report keyboard MOVE (`min', `max', `-1', or `1') on a range."
  (let* ((bounds (etaf-ui--range-live-bounds min max))
         (low (car bounds))
         (high (cdr bounds))
         (raw (etaf-ui--reactive-value value)))
    (when (and (numberp low) (numberp high))
      (let* ((int-p (and (integerp low) (integerp high)
                         (not (floatp step)) (not (floatp key-step))))
             (raw-step (/ (- high low) 20.0))
             (amount (or key-step step
                         (if (and int-p (> (- high low) 0))
                             (max 1 (round raw-step))
                           raw-step)))
             (current (if (numberp raw) raw low))
             (next (pcase move
                     ('min low)
                     ('max high)
                     (_ (max low (min high (+ current (* move amount))))))))
        (when int-p (setq next (round next)))
        (when on-change (funcall on-change next))
        (when on-commit (funcall on-commit next))))))

(etaf-define-component etaf-ui-range
    (&key value (min 0) (max 100) step key-step on-change on-commit disabled
          color track-color (bar-height 40)
          label ref fill-ref)
  "Render an interactive horizontal RANGE: progress, seek or volume bar.

VALUE is a number or reactive source within MIN..MAX, and is snapped to STEP
when STEP is non-nil.  The range is controlled: it never stores the value.
A pointer click reports the pointed value through ON-CHANGE and ON-COMMIT;
dragging reports intermediate values through ON-CHANGE and the released value
through ON-COMMIT.  Both callbacks receive one number.

The bar is a track with an accent Fill overlay: the fill is an absolutely
positioned Host painted above the track, so the split is visible in every
context, and the track gives the row its measurable width.  FILL-REF names that
Fill Host (its `:id` mirrors the name); a caller may move it with
`etaf-runtime-update-host-geometries' and a `:width' percentage without
republishing the View, which is how a playing position advances in place.  A
press or drag re-proportions the two parts through retained Host geometry
before the caller's value arrives, so the gesture still follows the pointer
while a backend reply is pending.  BAR-HEIGHT is the painted thickness as a
percentage of the standard row (default 40), centered and rounded to at
least one pixel.  Graphical frames with SVG support paint this thickness;
text-only frames keep a thin rule.  The hit target stays one full row.

Left and Right on the focused range report the value moved by KEY-STEP
through ON-CHANGE and ON-COMMIT; Home and End report MIN and MAX.  KEY-STEP
defaults to STEP, else a twentieth of the span."
  :validate
  (progn
    (etaf-check-prop :min min (etaf-ui--range-bound-p min) "a number or reactive source" 'etaf-ui-range)
    (etaf-check-prop :max max (etaf-ui--range-bound-p max)
                     "a number or reactive source" 'etaf-ui-range)
    ;; Reactive bounds belong to the retained Fill getter.  Reading them in
    ;; input validation subscribes the Component input even though its props
    ;; retain the same source identities, re-running the Component's input on
    ;; every bound change.
    (when (and (numberp min) (numberp max))
      (etaf-check-prop :max max (>= max min)
                       "greater than or equal to :min" 'etaf-ui-range))
    (etaf-check-prop :step step (or (null step) (and (numberp step) (> step 0)))
                     "a positive number or nil" 'etaf-ui-range)
    (etaf-check-prop :key-step key-step
                     (or (null key-step) (and (numberp key-step) (> key-step 0)))
                     "a positive number or nil" 'etaf-ui-range)
    (etaf-check-prop :bar-height bar-height (and (integerp bar-height) (> bar-height 0)
                                                  (<= bar-height 100))
                     "an integer percentage from 1 through 100" 'etaf-ui-range)
    (etaf-check-prop :on-change on-change (or (null on-change) (functionp on-change))
                     "a function or nil" 'etaf-ui-range)
    (etaf-check-prop :on-commit on-commit (or (null on-commit) (functionp on-commit))
                     "a function or nil" 'etaf-ui-range)
    (etaf-check-prop :disabled disabled (booleanp disabled) "a boolean" 'etaf-ui-range))
  :bindings ((drag (etaf-ref nil))
             (fill-target (or fill-ref (gensym "etaf-range-fill-")))
             ;; The track is measured for hit-testing, so it always has a ref.
             (track-target (or ref (gensym "etaf-range-track-"))))
  :render
  (let* ((rule (etaf-ui--range-rule bar-height))
         ;; Read controlled/drag sources inside the Host getter, not the
         ;; Component render. A pointer move then changes only Fill geometry.
         (filled (lambda ()
                   (let* ((raw (etaf-ui--reactive-value value))
                          (bounds (etaf-ui--range-live-bounds min max))
                          (low (car bounds))
                          (high (cdr bounds))
                          (span (and (numberp low) (numberp high) (- high low)))
                          (base (if (and (numberp raw) span (> span 0))
                                    (max 0.0 (min 1.0 (/ (float (- raw low)) span)))
                                  0.0))
                          (live (etaf-value drag)))
                     (list '% (* 100.0 (if (and live (equal (cdr live) raw)) (car live) base))))))
         (report (lambda (gesture mode)
                   (etaf-ui--range-handle-gesture
                    gesture mode track-target value min max step drag
                    on-change on-commit)))
         (key-report
          (lambda (move)
            (lambda ()
              (etaf-ui--range-key-step
               move value min max step key-step on-change on-commit))))
         (keys (unless disabled
                 (list (list "<home>" (funcall key-report 'min) "Minimum")
                       (list "<end>" (funcall key-report 'max) "Maximum"))))
         (direction (unless disabled
                      (lambda (direction)
                        (pcase direction
                          ('left (funcall (funcall key-report -1)) 'handled)
                          ('right (funcall (funcall key-report 1)) 'handled)
                          (_ 'release))))))
    (etaf-view
     (flex :class "etaf-range"
           :role 'slider :tab-index (unless disabled 0)
           :aria-orientation 'horizontal :keys keys :on-direction direction
           :aria-label (or label "Range")
           :disabled disabled
           :pointer 'hand
           :on-press (and (not disabled)
                          (lambda (&optional gesture)
                            (when gesture
                              (funcall report gesture 'click))))
           :on-drag (and (not disabled)
                         (lambda (gesture)
                           (unless (plist-get gesture :keyboard)
                             (pcase (plist-get gesture :phase)
                               ('cancel
                                (when (etaf-value drag)
                                  (etaf-set-value drag nil)))
                               ('end (funcall report gesture 'end))
                               (_ (funcall report gesture 'drag))))))
           :ref track-target :id (symbol-name track-target)
       (box :class "etaf-range-track" :color track-color
         (text (expr rule)))
       (box :class "etaf-range-fill"
            :width (funcall filled)
            :color color
            :ref fill-target :id (symbol-name fill-target)
         (text (expr rule))))))
  :styles
  (("&" :flex-direction row :width stretch :height (lh 1)
        :position relative :z-index 0 :overflow hidden)
   (".etaf-range-track"
    :height (lh 1) :wrap-mode none :flex-grow 1
    :flex-basis (px 0) :min-width (px 0)
    :color (etaf-theme-token :ui-range-track "#C9CED6"))
   (".etaf-range-fill"
    :position absolute :z-index 0 :left (px 0) :top (lh 0)
    :height (lh 1) :wrap-mode none
    :color (etaf-theme-token :ui-range-fill "#D8232A"))))

(cl-defun etaf-ui-toggle-strip (&key options value on-change theme label surface)
  "Return OPTIONS as a one-row toggle, a propertized string.
OPTIONS is a nonempty alist of at least two unique scalar values and nonempty
labels.  VALUE is the selected value; ON-CHANGE, when non-nil, is called with
the value of the clicked segment.  THEME is a token plist that supplies
`:ui-panel-fg', `:ui-panel-border', `:ui-accent' and `:ui-accent-fg'.

The result is a control for a text row, such as a header line or a mode line,
where a Component cannot mount.  The segments sit in one rectangle: the whole
strip carries a single one-pixel outline, the selected segment paints the
accent behind its label, and the remaining segments keep the row's surface, so
a two-way and a three-way choice read alike.  Every segment is the same number
of columns wide, which keeps the outline and the labels aligned whatever the
caption lengths are.  LABEL, when non-nil, is painted before the strip in the
muted colour.  SURFACE is the row's own background behind an unselected
segment; nil keeps the Theme's panel surface."
  (etaf-ui--selection-options options 'etaf-ui-toggle-strip)
  (etaf-check-prop :theme theme
                   (and (listp theme) (plist-get theme :ui-panel-border))
                   "a token plist with :ui-panel-border" 'etaf-ui-toggle-strip)
  (etaf-check-prop :value value
                   (or (null value) (assoc value options))
                   "nil or a value in :options" 'etaf-ui-toggle-strip)
  (when on-change
    (etaf-check-prop :on-change on-change (functionp on-change)
                     "a function" 'etaf-ui-toggle-strip))
  (let* ((cells (max 3 (apply #'max
                              (mapcar (lambda (option)
                                        (+ 2 (string-width (cdr option))))
                                      options))))
         (border (plist-get theme :ui-panel-border))
         (fg (plist-get theme :ui-panel-fg))
         (accent (plist-get theme :ui-accent))
         (accent-fg (plist-get theme :ui-accent-fg))
         (outline (list :box (list :line-width 1 :color border)))
         pieces)
    (dolist (option options)
      (let* ((key (car option))
             (caption (cdr option))
             (selected (equal key value))
             (padding (- cells (string-width caption)))
             (left (/ padding 2))
             (right (- padding left))
             (map (make-sparse-keymap))
             (text (concat (make-string left ?\s) caption
                           (make-string right ?\s)))
             (press (lambda ()
                      (interactive)
                      (when on-change (funcall on-change key)))))
        (define-key map [header-line mouse-1] press)
        (define-key map [mode-line mouse-1] press)
        (define-key map [mouse-1] press)
        ;; Each segment owns its outline: three boxes side by side read as
        ;; three buttons, and the shared edge is what separates them.
        (push (append
               (list text
                     'face (append (list :background (if selected accent
                                                       (or surface
                                                           (plist-get theme :ui-panel-bg)))
                                         :foreground (if selected accent-fg fg)
                                         :weight (if selected 'bold 'normal)
                                         ;; A theme may invert its header line;
                                         ;; the segment keeps its own paint.
                                         :inverse-video nil)
                                   outline))
               ;; States do not stack: the selected segment already paints the
               ;; accent, so pointer hover belongs to the other segments only.
               (unless selected
                 (list 'mouse-face
                       (list :background (or (plist-get theme :ui-accent-soft-bg)
                                             (plist-get theme :ui-panel-bg)))))
               (list 'keymap map
                     'help-echo (format "%s" caption)))
              pieces)))
    (concat (when label
              (concat (propertize label
                                  'face (list :foreground
                                              (plist-get theme :ui-muted-fg)))
                      "  "))
            (apply #'concat
                   (mapcar (lambda (piece)
                             (apply #'propertize piece))
                           (nreverse pieces))))))

(provide 'etaf-ui-selection)
;;; etaf-ui-selection.el ends here
