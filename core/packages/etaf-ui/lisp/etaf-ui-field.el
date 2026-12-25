;;; etaf-ui-field.el --- Styled search field over ETAF text input -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Styled pill search field (`etaf-ui-search-field') composed strictly from ETAF's
;; headless `etaf-text-input' primitive and `etaf-ui-icon'.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-icon)

(etaf-define-component etaf-ui-search-field
    (&key (value etaf-ui--unsupplied) bind (on-change etaf-ui--unsupplied)
          (placeholder "Search") (width 'stretch) icon on-focus on-submit
          on-cancel on-clear keys ref)
  "Render a rounded search field editing a controlled query.
VALUE/ON-CHANGE or a writable BIND supplies the query, edited live through
`etaf-text-input' so ON-CHANGE sees every keystroke.  The field is a pill
three rows tall whose painted surface leaves half a row above and below the
text.  PLACEHOLDER shows while the query is empty; ICON non-nil adds a
magnifier before it.  A clear button follows a nonempty query: it empties
the query, calls ON-CLEAR and keeps editing.  A press anywhere on the pill
begins editing.
ON-FOCUS, ON-SUBMIT, ON-CANCEL and KEYS follow `etaf-text-input'; REF
names the input for `etaf-text-input-begin'."
  :bindings ((runtime (etaf-current-runtime))
             (field-ref (etaf-local-ref 'search)))
  :validate
  (progn
    (etaf-check-prop :placeholder placeholder (stringp placeholder) "a string"
                     'etaf-ui-search-field)
    (etaf-check-prop :on-clear on-clear (or (null on-clear) (functionp on-clear))
                     "a function or nil" 'etaf-ui-search-field))
  :render
  (let* ((input (etaf-ui--controlled-input 'etaf-ui-search-field :value
                                           bind value on-change))
         (text (or (etaf-ui--reactive-value (car input)) ""))
         (change (cdr input))
         (target (or ref field-ref)))
    (etaf-node
     'flex
     (list :class "etaf-search-field" :role 'search :tab-index -1
           :width width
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
       (etaf-node
        'box '(:class "etaf-search-field-input")
        (list (etaf-node
               'etaf-text-input
               (list :value text :on-change change :label placeholder
                     :hide-label t :placeholder placeholder :variant 'plain
                     :width 'stretch :on-focus on-focus :on-submit on-submit
                     :on-cancel on-cancel :keys keys :ref target)
               nil)))
       (and (not (string-empty-p text))
            (etaf-node 'box '(:class "etaf-search-field-clear" :pointer hand)
                       (list (etaf-ui-icon
                              'close :min-width 1 :help-echo "Clear"
                              :on-press (lambda ()
                                          (when (etaf-text-input-active-p runtime)
                                            (etaf-text-input-end 'blur))
                                          (funcall change "")
                                          (when on-clear (funcall on-clear))
                                          (etaf-text-input-begin runtime target))))))))))
  :styles
  (("&" :flex-direction row :align-items center
        :min-width (ch 0) :flex-shrink 1
        :column-gap (ch 1) :padding-inline (ch 2) :padding-block (lh 0.5)
        :border-radius (px 16)
        :background-color (etaf-theme-token :ui-search-bg "#EEF2F6")
        :color (etaf-theme-token :ui-search-fg "#16202C"))
   (".etaf-search-field-icon, .etaf-search-field-clear"
    :flex-shrink 0
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-search-field-input"
    :flex-grow 1 :flex-shrink 1 :flex-basis (ch 0) :min-width (ch 0))))

(provide 'etaf-ui-field)
;;; etaf-ui-field.el ends here
