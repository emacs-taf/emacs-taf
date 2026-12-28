;;; etaf-ui-field.el --- Styled search field over ETAF text input -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Styled three-row sunken search field (`etaf-ui-search-field') composed
;; strictly from ETAF's headless `etaf-text-input' primitive and `etaf-ui-icon'.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-icon)

(eval-and-compile
  (defun etaf-ui--search-sunken-bg (panel-bg)
    "Derive a recessed search surface color from PANEL-BG."
    (if (< (or (etaf-color-luminance panel-bg) 1.0) 0.5)
        (etaf-color-mix panel-bg "#000000" 0.34)
      (etaf-color-mix panel-bg "#1B1F24" 0.045)))

  (defun etaf-ui--search-kbd-bg (panel-bg)
    "Derive a subtle keycap fill from PANEL-BG."
    (if (< (or (etaf-color-luminance panel-bg) 1.0) 0.5)
        (etaf-color-mix panel-bg "#FFFFFF" 0.06)
      (etaf-color-mix panel-bg "#1B1F24" 0.06)))

  (defun etaf-ui--search-kbd-border (panel-bg)
    "Derive a subtle keycap border color from PANEL-BG."
    (if (< (or (etaf-color-luminance panel-bg) 1.0) 0.5)
        (etaf-color-mix panel-bg "#FFFFFF" 0.18)
      (etaf-color-mix panel-bg "#1B1F24" 0.16))))

(defun etaf-ui--search-trailing (text shortcut runtime target change on-clear)
  "Return trailing clear button or SHORTCUT badge for search TEXT."
  (cond
   ((not (string-empty-p text))
    (etaf-node 'box '(:class "etaf-search-field-clear" :pointer hand)
               (list (etaf-ui-icon
                      'close :min-width 1 :help-echo "Clear"
                      :on-press (lambda ()
                                  (when (etaf-text-input-active-p runtime)
                                    (etaf-text-input-end 'blur))
                                  (when change (funcall change ""))
                                  (when on-clear (funcall on-clear))
                                  (etaf-text-input-begin runtime target))))))
   ((and (stringp shortcut) (not (string-empty-p shortcut)))
    (etaf-node 'box '(:class "etaf-search-field-kbd")
               (list (etaf-node 'text nil (list shortcut)))))))

(defun etaf-ui--search-inner-input
    (text change placeholder target focused keys
          on-focus on-blur on-submit on-cancel)
  "Return plain `etaf-text-input' node syncing outer FOCUSED ref."
  (etaf-node
   'box '(:class "etaf-search-field-input")
   (list (etaf-node
          'etaf-text-input
          (list :value text :on-change change :label placeholder
                :hide-label t :placeholder placeholder :variant 'plain
                :width 'stretch :keys keys :ref target
                :on-focus (lambda ()
                            (etaf-set-value focused t)
                            (when on-focus (funcall on-focus)))
                :on-blur (lambda (val)
                           (etaf-set-value focused nil)
                           (when on-blur (funcall on-blur val)))
                :on-submit (lambda (val)
                             (etaf-set-value focused nil)
                             (when on-submit (funcall on-submit val)))
                :on-cancel (lambda (val)
                             (etaf-set-value focused nil)
                             (when on-cancel (funcall on-cancel val))))
          nil))))

(etaf-define-component etaf-ui-search-field
    (&key (value etaf-ui--unsupplied) bind (on-change etaf-ui--unsupplied)
          (placeholder "Search") (width 'stretch) icon shortcut
          on-focus on-blur on-submit on-cancel on-clear keys ref)
  "Render a three-row sunken search field editing a controlled query.
VALUE/ON-CHANGE or a writable BIND supplies the query, edited live through
`etaf-text-input' so ON-CHANGE sees every keystroke.  The field reserves one
full standard row of vertical padding above and below the input line inside a
one-pixel rounded frame whose border switches to `:ui-accent' while editing,
without changing box geometry.  PLACEHOLDER shows while the query is empty;
ICON non-nil adds a magnifier before it; SHORTCUT shows a trailing keycap hint
while empty.  A clear button follows a nonempty query: it empties the query,
calls ON-CLEAR and keeps editing.  A press anywhere on the field begins
editing.  ON-FOCUS, ON-BLUR, ON-SUBMIT, ON-CANCEL and KEYS follow
`etaf-text-input'; REF names the input for `etaf-text-input-begin'."
  :bindings ((runtime (etaf-current-runtime))
             (field-ref (etaf-local-ref 'search))
             (focused (etaf-ref nil)))
  :validate
  (progn
    (etaf-check-prop :placeholder placeholder (stringp placeholder) "a string"
                     'etaf-ui-search-field)
    (etaf-check-prop :shortcut shortcut (or (null shortcut) (stringp shortcut))
                     "a string or nil" 'etaf-ui-search-field)
    (etaf-check-prop :on-focus on-focus (or (null on-focus) (functionp on-focus))
                     "a function or nil" 'etaf-ui-search-field)
    (etaf-check-prop :on-blur on-blur (or (null on-blur) (functionp on-blur))
                     "a function or nil" 'etaf-ui-search-field)
    (etaf-check-prop :on-submit on-submit
                     (or (null on-submit) (functionp on-submit))
                     "a function or nil" 'etaf-ui-search-field)
    (etaf-check-prop :on-cancel on-cancel
                     (or (null on-cancel) (functionp on-cancel))
                     "a function or nil" 'etaf-ui-search-field)
    (etaf-check-prop :on-clear on-clear (or (null on-clear) (functionp on-clear))
                     "a function or nil" 'etaf-ui-search-field))
  :render
  (let* ((input (etaf-ui--controlled-input 'etaf-ui-search-field :value
                                           bind value on-change))
         (raw-text (etaf-ui--reactive-value (car input)))
         (_ (etaf-check-prop :value raw-text
                             (or (null raw-text) (stringp raw-text))
                             "a string or nil" 'etaf-ui-search-field))
         (text (or raw-text ""))
         (change (cdr input))
         (target (or ref field-ref))
         (cls (if (etaf-value focused)
                  "etaf-search-field is-focused"
                "etaf-search-field")))
    (etaf-node
     'flex
     (list :class cls :role 'search :tab-index -1 :width width
           :flex-grow (if (eq width 'stretch) 1 0)
           :flex-basis (when (eq width 'stretch) '(ch 0))
           :pointer 'text
           :on-press (lambda () (etaf-text-input-begin runtime target)))
     (delq
      nil
      (list
       (and icon
            (etaf-node 'box '(:class "etaf-search-field-icon")
                       (list (etaf-ui-icon 'search :min-width 1))))
       (etaf-ui--search-inner-input
        text change placeholder target focused keys
        on-focus on-blur on-submit on-cancel)
       (etaf-ui--search-trailing
        text shortcut runtime target change on-clear)))))
  :styles
  (("&" :flex-direction row :align-items center
        :min-width (ch 0) :flex-shrink 1
        :column-gap (ch 1) :padding-inline (ch 2) :padding-block (lh 1)
        :border-radius (px 6)
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token
                       :ui-input-border
                       (etaf-theme-token :ui-panel-border "#D5DBE3"))
        :background-color (etaf-theme-token
                           :ui-search-bg
                           (etaf-theme-token :ui-panel-bg "#FFFFFF"
                                             etaf-ui--search-sunken-bg))
        :color (etaf-theme-token
                :ui-search-fg
                (etaf-theme-token :ui-panel-fg "#16202C")))
   ("&.is-focused"
    :border-color (etaf-theme-token :ui-accent "#2F6FE4"))
   (".etaf-search-field-icon, .etaf-search-field-clear"
    :flex-shrink 0
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-search-field-kbd"
    :flex-shrink 0 :padding ((lh 0) (ch 1)) :border-radius (px 4)
    :border-width (px 1) :border-style solid
    :background-color (etaf-theme-token :ui-panel-bg "#FFFFFF"
                                        etaf-ui--search-kbd-bg)
    :border-color (etaf-theme-token :ui-panel-bg "#FFFFFF"
                                    etaf-ui--search-kbd-border)
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-search-field-input"
    :flex-grow 1 :flex-shrink 1 :flex-basis (ch 0) :min-width (ch 0))))

(provide 'etaf-ui-field)
;;; etaf-ui-field.el ends here
