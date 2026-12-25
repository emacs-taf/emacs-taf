;;; etaf-ui-button.el --- Button and segmented action Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Action buttons and segmented selectors share the catalog's tonal-pill
;; presentation, derived hover fills and focus geometry invariants.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)

(defconst etaf-ui--button-primary-hover-style
  (list :background-color
        (etaf-theme-token :ui-button-primary-hover-bg
                          (etaf-theme-token :ui-button-primary-bg "#2F6FE4"
                                            #'etaf-state-hover-deepen)))
  "Cached `:hover-style' plist for enabled unselected primary buttons.")

(defconst etaf-ui--button-secondary-hover-style
  (list :background-color
        (etaf-theme-token :ui-button-secondary-hover-bg
                          (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"
                                            #'etaf-state-hover-shift)))
  "Cached `:hover-style' plist for enabled unselected secondary buttons.")

(defconst etaf-ui--button-ghost-hover-style
  (list :background-color
        (etaf-theme-token :ui-button-ghost-hover-bg
                          (etaf-theme-token :ui-bg "#FFFDF8"
                                            #'etaf-state-hover-shift)))
  "Cached `:hover-style' plist for enabled unselected ghost buttons.")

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

(defun etaf-ui--button-hover-style (variant surface disabled selected)
  "Return `:hover-style' for VARIANT, SURFACE, DISABLED and SELECTED, or nil."
  (unless (or disabled selected)
    (if (and (stringp surface)
             (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" surface))
        (list :background-color
              (if (eq variant 'primary)
                  (etaf-state-hover-deepen surface)
                (etaf-state-hover-shift surface)))
      (pcase variant
        ('secondary etaf-ui--button-secondary-hover-style)
        ('ghost etaf-ui--button-ghost-hover-style)
        (_ etaf-ui--button-primary-hover-style)))))

(defun etaf-ui--button-class (variant disabled selected class)
  "Build class string for Button VARIANT, DISABLED, SELECTED and CLASS."
  (let ((base
         (cond
          ((and (not disabled) (not selected))
           (pcase variant
             ('secondary "etaf-button enabled secondary tonal filled")
             ('ghost "etaf-button enabled ghost")
             (_ "etaf-button enabled primary filled")))
          ((and disabled (not selected))
           (pcase variant
             ('secondary "etaf-button disabled secondary tonal filled")
             ('ghost "etaf-button disabled ghost")
             (_ "etaf-button disabled primary filled")))
          (t
           (let ((tonal-p (or (eq variant 'secondary) (eq variant 'ghost))))
             (concat "etaf-button "
                     (if disabled "disabled " "enabled ")
                     (symbol-name variant)
                     " selected"
                     (if tonal-p " tonal" "")
                     " filled"))))))
    (cond
     ((null class) base)
     ((stringp class)
      (if (string-empty-p class) base (concat base " " class)))
     ((listp class)
      (let ((extra (etaf-ui--class-value nil nil class)))
        (if (string-empty-p extra) base (concat base " " extra))))
     (t (format "%s %s" base class)))))

(defun etaf-ui--button-theme-border ()
  "Return `:ui-button-border' from the injected Theme when explicitly set."
  (when-let* ((raw (etaf-inject 'theme))
              (palette (etaf-ui--reactive-value raw)))
    (and (proper-list-p palette)
         (zerop (% (length palette) 2))
         (plist-get palette :ui-button-border))))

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
  (let* ((variant (or variant 'primary))
         (selected-p (and aria-selected t))
         (label-str (etaf-ui--text-value label))
         (surface (and bgcolor (etaf-ui--reactive-value bgcolor)))
         (hover-style (etaf-ui--button-hover-style
                       variant surface disabled selected-p))
         (eff-border (or border (etaf-ui--button-theme-border)))
         (slot-children (etaf-current-slot 'default))
         (props (list :class (etaf-ui--button-class
                              variant disabled selected-p class)
                      :role 'button
                      :aria-label (or aria-label label-str)
                      :help-echo help-echo
                      :pointer (or pointer (and (not disabled) 'arrow))
                      :hover-style hover-style)))
    (when ref (setq props (cons :ref (cons ref props))))
    (when id (setq props (cons :id (cons id props))))
    (if disabled
        (setq props (cons :disabled (cons disabled props)))
      (setq props (cons :tab-index (cons (or tab-index 0) props)))
      (when on-press
        (setq props (cons :on-press (cons on-press props)))))
    (when selected-p
      (setq props (cons :aria-selected (cons t props))))
    (when color
      (setq props (cons :color (cons color props))))
    (when bgcolor
      (setq props (cons :background-color (cons bgcolor props))))
    (when eff-border
      (setq props (cons :border (cons eff-border props))))
    (when padding
      (setq props (cons :padding (cons padding props))))
    (when font-size
      (setq props (cons :font-size (cons font-size props))))
    (when font-weight
      (setq props (cons :font-weight (cons font-weight props))))
    (when use
      (setq props (cons :use (cons use props))))
    (when hover-content
      (setq props (cons :hover-content (cons hover-content props))))
    (when hover-group
      (setq props (cons :hover-group (cons hover-group props))))
    (etaf-node 'box props (or slot-children (list label-str))))
  :styles
  (("&" :width max-content :flex-shrink 0 :font-weight bold
        :padding (etaf-theme-token :ui-button-padding ((lh 0) (ch 1)))
        :border-radius (etaf-theme-token :ui-button-radius (px 0)))
   ("&.ghost"
    :color (etaf-theme-token :ui-button-ghost-fg "#252A2E")
    :font-weight normal)
   ("&.primary"
    :color (etaf-theme-token :ui-button-primary-fg "#FFFFFF")
    :background-color (etaf-theme-token :ui-button-primary-bg "#2F6FE4"))
   ("&.tonal"
    :color (etaf-theme-token :ui-button-secondary-fg "#1F4FB0")
    :background-color (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"))
   ("&.disabled"
    :color (etaf-theme-token :ui-disabled-fg "#687386")
    :font-weight normal)
   ("&.filled.disabled"
    :background-color (etaf-theme-token :ui-disabled-bg "#E5E7EB"))
   ;; Keyboard focus stays visible without moving geometry: each variant paints
   ;; its own focus fill token and leaves label weight and decoration alone.
   ("&:focus"
    :background-color (etaf-theme-token :ui-button-ghost-hover-bg
                                        (etaf-theme-token :ui-bg "#FFFDF8"
                                                          etaf-state-hover-shift)))
   ("&.primary:focus"
    :background-color (etaf-theme-token :ui-button-primary-hover-bg
                                        (etaf-theme-token :ui-button-primary-bg "#2F6FE4"
                                                          etaf-state-hover-deepen)))
   ("&.tonal:focus"
    :background-color (etaf-theme-token :ui-button-secondary-hover-bg
                                        (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"
                                                          etaf-state-hover-shift)))))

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
     (row :class "etaf-segmented" :role 'tablist :focus-group 'horizontal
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
         options)))))
  :styles
  (("&" :item-gap (ch 2))))

(provide 'etaf-ui-button)
;;; etaf-ui-button.el ends here
