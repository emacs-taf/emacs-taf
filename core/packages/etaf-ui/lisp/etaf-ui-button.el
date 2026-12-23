;;; etaf-ui-button.el --- Button and segmented action Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Action buttons and segmented selectors share the catalog's tonal-pill
;; presentation, derived hover fills and focus geometry invariants.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)

(defun etaf-ui--button-variant-values (variant disabled &optional selected)
  "Return themed defaults for Button VARIANT, DISABLED and SELECTED.
A selected ghost gains the secondary tint without changing its geometry.

Buttons are filled single-row pills: `primary' paints the accent, `secondary'
its soft tint and `ghost' inherits its surface.  Outlines
are omitted because a one-row control cannot pad above or below its text, so
a stroke around it always touches the glyphs.  A disabled button keeps its
variant's footprint so toggling availability never shifts its neighbours:
filled variants dim to the disabled surface, a ghost only dims its text.
A hover fill comes from the variant's hover token; a caller-provided surface
derives its own fill instead of repeating that token."
  (let* ((variant (or variant 'primary))
         (selected-ghost (and selected (eq variant 'ghost)))
         (fg (cond (disabled :ui-disabled-fg)
                   ((or (eq variant 'secondary) selected-ghost)
                    :ui-button-secondary-fg)
                   ((eq variant 'ghost) :ui-button-ghost-fg)
                   (t :ui-button-primary-fg)))
         (bg (cond ((and (eq variant 'ghost) (not selected-ghost)) nil)
                   (disabled :ui-disabled-bg)
                   ((or (eq variant 'secondary) selected-ghost)
                    :ui-button-secondary-bg)
                   (t :ui-button-primary-bg)))
         (hover (cond (disabled nil)
                      ((eq variant 'secondary) :ui-button-secondary-hover-bg)
                      ((eq variant 'ghost) :ui-button-ghost-hover-bg)
                      (t :ui-button-primary-hover-bg)))
         (theme (etaf-ui--style-tokens fg (or bg :ui-disabled-bg)
                                       (or hover :ui-disabled-bg))))
    (list :color (plist-get theme fg)
          :bgcolor (and bg (plist-get theme bg))
          :hover-bg (and hover (plist-get theme hover))
          :border nil
          :padding '((lh 0) (ch 1))
          :font-weight (if (or disabled (eq variant 'ghost)) 'normal 'bold))))

(defun etaf-ui--button-hover-bg (variant surface fallback disabled selected)
  "Return the hover fill for VARIANT over SURFACE, or FALLBACK.
A caller-provided #RRGGBB SURFACE derives its own fill: a filled variant
deepens it so light labels stay readable, a tonal or ghost variant shifts it
away from its own lightness.  DISABLED or SELECTED controls do not hover; a
surface in another color spelling falls back to the variant token."
  (cond
   ((or disabled selected) nil)
   ((and (stringp surface)
         (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" surface))
    (if (eq (or variant 'primary) 'primary)
        (etaf-state-hover-deepen surface)
      (etaf-state-hover-shift surface)))
   (t fallback)))

(etaf-define-component etaf-ui-button
    (&key label on-press disabled id ref class color bgcolor border padding
          font-size font-weight tab-index aria-label aria-selected help-echo
          hover-content pointer hover-group use variant)
  "Render a standard pressable Button with a committed callback.

DISABLED removes the callback and default focus tab index.  Presentation props
remain caller-overridable.  ID reaches the rendered Host so anchor-based
surfaces can reference the Button by identity.  Runtime publishes ON-PRESS with
the visible Button, so a failed render keeps the previous callback and its
captured values."
  :render
  (let* ((label (etaf-ui--text-value label))
         (variant-values (etaf-ui--button-variant-values variant disabled aria-selected))
         (surface (etaf-ui--reactive-value bgcolor))
         (hover-bg (etaf-ui--button-hover-bg
                    variant surface (plist-get variant-values :hover-bg)
                    disabled (and aria-selected t)))
         (slot-children (etaf-current-slot 'default)))
    (etaf-node
     'box
     (append
      (list
       :class (etaf-ui--class-value
               "etaf-button"
               (if disabled "disabled" "enabled")
               (cons (symbol-name (or variant 'primary))
                     (cond ((null class) nil)
                           ((listp class) class)
                           (t (list class)))))
       :ref ref :role 'button :disabled disabled
       :tab-index (unless disabled (or tab-index 0))
       :aria-label (or aria-label label)
       :aria-selected (and aria-selected t)
       :help-echo help-echo
       :pointer (or pointer (and (not disabled) 'arrow))
       :color (or color (plist-get variant-values :color))
       :background-color (or bgcolor (plist-get variant-values :bgcolor))
       :hover-style (when hover-bg (list :background-color hover-bg))
       :border (or border (etaf-theme-token :ui-button-border
                                            (plist-get variant-values :border)))
       :border-radius (etaf-theme-token :ui-button-radius '(px 0))
       :padding (or padding (etaf-theme-token :ui-button-padding
                                              (plist-get variant-values :padding)))
       :font-size font-size
       :font-weight (or font-weight (plist-get variant-values :font-weight))
       :use use
       :on-press (and (not disabled) on-press))
      (append
       (when id (list :id id))
       (when hover-content (list :hover-content hover-content))
       (when hover-group (list :hover-group hover-group))))
     (or slot-children
         (list (etaf-node 'text nil (list label))))))
  :styles
  (("&" :width max-content :flex-shrink 0)
   ("&.disabled" :font-weight normal)
   ;; Keyboard focus must stay visible without moving geometry, and it paints
   ;; the same kind of change as hover: a fill.  A rule may change only the
   ;; background; a label keeps its own ink, weight and decoration in every
   ;; state, so no state adds an underline.
   ("&:focus"
    :background-color (etaf-theme-token :ui-button-ghost-hover-bg
                                        (etaf-theme-token :ui-bg "#FFFDF8"
                                                          etaf-ui--state-hover-shift)))))

(etaf-define-component etaf-ui-segmented
    (&key (value etaf-ui--unsupplied) options (on-change etaf-ui--unsupplied)
          disabled bind)
  "Render a compact controlled SEGMENTED selector from OPTIONS."
  :render
  (let* ((input (etaf-ui--controlled-input 'etaf-ui-segmented :value bind value on-change))
         (current (etaf-ui--reactive-value (car input)))
         (callback (cdr input)))
    (etaf-ui--selection-options options 'etaf-ui-segmented)
    (etaf-check-prop :value current
                     (or (null current) (assoc current options))
                     "nil or a value in :options" 'etaf-ui-segmented)
    (etaf-view
     (row :class "etaf-segmented" :role 'tablist :item-gap '(ch 2)
          :focus-group 'horizontal
       (expr
        (mapcar
         (lambda (option)
           (let* ((key (car option))
                  (caption (cdr option))
                  (selected (equal key current)))
             (etaf-view
              ;; Selection changes the ghost's paint, not its padding or font.
              (etaf-ui-button :label caption
                           :aria-label caption :aria-selected selected
                           :variant 'ghost
                           :disabled disabled
                           :on-press (and (not disabled) callback
                                          (lambda () (funcall callback key)))))))
         options))))))

(provide 'etaf-ui-button)
;;; etaf-ui-button.el ends here
