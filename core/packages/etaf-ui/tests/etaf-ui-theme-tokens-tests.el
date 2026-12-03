;;; -*- lexical-binding: t; -*-
;;; etaf-ui-theme-tokens-tests.el --- Application palette to catalog tokens

(require 'ert)
(require 'cl-lib)
(require 'etaf-ui)

(ert-deftest etaf-ui-theme-tokens-maps-palette-roles ()
  "Each supplied role becomes every catalog token that names it."
  (let ((tokens (etaf-ui-theme-tokens
                 '(:bg "#FAFAF7" :fg "#1D2B36" :panel "#FFFFFF" :track "#DCE4EA"
                   :border "#D5DEE6" :muted "#6C7E8C" :dim "#9AAAB6"
                   :accent "#0E7C7B" :accent-fg "#F0FFFF" :accent-soft "#DCEFEF"
                   :danger "#A93B4A" :info "#2C5F86"))))
    (dolist (expected '((:ui-bg . "#FAFAF7") (:ui-fg . "#1D2B36")
                        (:ui-window-bg . "#FAFAF7") (:ui-panel-fg . "#1D2B36")
                        (:ui-panel-bg . "#FFFFFF") (:ui-shell-bg . "#FFFFFF")
                        (:ui-disabled-bg . "#FFFFFF") (:ui-progress-track . "#DCE4EA")
                        (:ui-range-track . "#DCE4EA") (:ui-border . "#D5DEE6")
                        (:ui-divider-bg . "#D5DEE6") (:ui-table-border . "#D5DEE6")
                        (:ui-muted-fg . "#6C7E8C") (:ui-button-ghost-fg . "#6C7E8C")
                        (:ui-disabled-fg . "#9AAAB6")
                        (:ui-checkbox-disabled-fg . "#9AAAB6")
                        (:ui-accent . "#0E7C7B") (:ui-button-primary-bg . "#0E7C7B")
                        (:ui-table-selected-fg . "#0E7C7B")
                        (:ui-accent-fg . "#F0FFFF") (:ui-button-primary-fg . "#F0FFFF")
                        (:ui-accent-soft-bg . "#DCEFEF")
                        (:ui-table-selected-bg . "#DCEFEF")
                        (:ui-danger-fg . "#A93B4A") (:ui-data-grid-error-fg . "#A93B4A")
                        (:ui-info-fg . "#2C5F86")))
      (should (equal (cons (car expected) (plist-get tokens (car expected)))
                     expected)))))

(ert-deftest etaf-ui-theme-tokens-derives-omitted-roles ()
  "Omitted roles derive from the surface, the text and the background's lightness."
  (let ((light (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg "#000000")))
        (dark (etaf-ui-theme-tokens '(:bg "#000000" :fg "#FFFFFF" :accent "#FF0000"))))
    (should (equal (plist-get light :ui-panel-bg) "#FFFFFF"))
    (should (equal (plist-get light :ui-border) "#D1D1D1"))
    (should (equal (plist-get light :ui-muted-fg) "#595959"))
    (should (equal (plist-get light :ui-disabled-fg) "#595959"))
    (should (equal (plist-get light :ui-accent) "#000000"))
    (should (equal (plist-get light :ui-accent-fg) "#FFFFFF"))
    (should (equal (plist-get light :ui-success-fg) "#1A7F37"))
    (should (equal (plist-get light :ui-success-bg) "#E4F0E7"))
    (should (equal (plist-get dark :ui-success-fg) "#3FB950"))
    (should (equal (plist-get dark :ui-accent-soft-bg) "#290000"))
    (should (equal (plist-get dark :ui-info-fg) "#FF0000"))
    (should (equal (plist-get dark :ui-info-border) "#590000"))))

(ert-deftest etaf-ui-theme-tokens-rejects-invalid-palettes ()
  "A palette without both base colors, with an unknown role or a non-string fails."
  (should-error (etaf-ui-theme-tokens '(:fg "#000000")) :type 'wrong-type-argument)
  (should-error (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg "#000000" :surface "#EEEEEE"))
                :type 'wrong-type-argument)
  (should-error (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg 0)) :type 'wrong-type-argument)
  (should-error (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg)) :type 'wrong-type-argument))

(etaf-define-component etaf-ui-theme-tokens-test--form (&key theme)
  "A form whose catalog controls follow THEME."
  :setup (etaf-theme-provide theme)
  :view
  (column :width '(ch 40)
    (etaf-text-input :ref 'field :value "Draft" :hide-label t :width '(ch 24))))

(ert-deftest etaf-ui-theme-tokens-paint-catalog-components ()
  "Provided palette tokens paint catalog controls, and a key placed first wins."
  (let ((buffer (generate-new-buffer " *theme tokens test*"))
        (theme (etaf-ref (etaf-ui-theme-tokens
                          '(:bg "#101925" :fg "#E5EDF7" :panel "#182334"
                            :border "#67788E")))))
    (unwind-protect
        (let (runtime)
          (etaf-mount buffer
                      (etaf-view (etaf-ui-theme-tokens-test--form :theme theme))
                      '(:viewport-width 600 :viewport-height 20))
          (setq runtime (etaf-runtime-for-buffer buffer))
          (let ((field (etaf-runtime-host-props-for runtime 'field)))
            (should (equal (plist-get field :background-color) "#182334"))
            (should (equal (plist-get field :border) '((px 1) solid "#67788E"))))
          (etaf-set-value theme (append '(:ui-panel-bg "#203048") (etaf-value theme)))
          (let ((field (etaf-runtime-host-props-for runtime 'field)))
            (should (equal (plist-get field :background-color) "#203048"))))
      (when-let* ((mounted (etaf-runtime-for-buffer buffer)))
        (etaf-unmount mounted))
      (kill-buffer buffer))))

(provide 'etaf-ui-theme-tokens-tests)
;;; etaf-ui-theme-tokens-tests.el ends here

(ert-deftest etaf-ui-color-legible-keeps-a-syntax-colour-on-its-page ()
  "A colour that vanishes on its surface is made readable, keeping its hue.
The pale pink a dark theme gives strings has no contrast on a white page, so
it is mixed toward black until it reaches the WCAG AA ratio for body text; a
dark colour on a dark surface is lightened the same way, and a colour that
already passes comes back unchanged."
  (should (< (etaf-ui-color-contrast "#ffd7d5" "#ffffff") 4.5))
  (let ((readable (etaf-ui-color-legible "#ffd7d5" "#ffffff")))
    (should (>= (etaf-ui-color-contrast readable "#ffffff") 4.5))
    ;; The hue survives: red stays the largest channel.
    (should (> (string-to-number (substring readable 1 3) 16)
               (string-to-number (substring readable 5 7) 16))))
  (should (>= (etaf-ui-color-contrast
               (etaf-ui-color-legible "#0b2b45" "#0d1117") "#0d1117")
              4.5))
  (should (equal "#1f2328" (etaf-ui-color-legible "#1f2328" "#ffffff")))
  ;; A colour Emacs cannot resolve has no measurable contrast, and mixing it
  ;; would invent one: it comes back as it was.
  (should (equal "not-a-colour" (etaf-ui-color-legible "not-a-colour" "#ffffff"))))

(ert-deftest etaf-ui-color-contrast-measures-the-wcag-ratio ()
  "Contrast runs from 1 for one colour twice to 21 for black on white."
  (should (= 1 (etaf-ui-color-contrast "#777777" "#777777")))
  (should (< 20.5 (etaf-ui-color-contrast "#000000" "#ffffff") 21.1))
  (should (= 0 (etaf-ui-color-contrast "not-a-colour" "#ffffff")))
  ;; A name Emacs knows measures like the colour it stands for.
  (should (< 3.5 (etaf-ui-color-contrast "red" "#ffffff") 4.6)))

(etaf-define-component etaf-ui-control-theme-test--form (&key theme value press)
  "A form that derives its control geometry from THEME."
  :setup (etaf-theme-provide theme)
  :view
  (column :width '(ch 50)
    (etaf-button :ref 'action :label "Apply" :on-press press)
    (etaf-button :ref 'override :label "Compact"
                 :padding '((lh 0) (ch 1)) :border-radius '(px 2)
                 :border '((px 1) solid "#abcdef") :on-press press)
    (etaf-text-input :ref 'field :bind value :hide-label t :width '(ch 24))
    (etaf-text-input :ref 'plain :value "Plain" :variant 'plain :hide-label t)))

(defmacro etaf-ui-control-theme-test--with (&rest body)
  "Run BODY with a selected BUFFER, RUNTIME, THEME, VALUE and PRESSES."
  (declare (indent 0))
  `(let* ((buffer (generate-new-buffer " *control theme test*"))
          (theme (etaf-ref '(:ui-panel-bg "#182334" :ui-panel-fg "#eef2f7"
                             :ui-panel-border "#67788e" :ui-accent "#7da8f1")))
          (value (etaf-ref "60.183"))
          (presses 0)
          runtime)
     (unwind-protect
         (progn
           (etaf-mount buffer
                       (etaf-view
                        (etaf-ui-control-theme-test--form
                         :theme theme :value value :press (lambda () (cl-incf presses))))
                       '(:viewport-width 700 :viewport-height 30))
           (setq runtime (etaf-runtime-for-buffer buffer))
           (switch-to-buffer buffer)
           ,@body)
       (when-let* ((mounted (etaf-runtime-for-buffer buffer)))
         (etaf-unmount mounted))
       (kill-buffer buffer))))

(ert-deftest etaf-ui-control-theme-defaults-and-explicit-overrides ()
  "Absent tokens retain dark panel fallbacks; explicit props beat tokens."
  (etaf-ui-control-theme-test--with
    (let ((field (etaf-runtime-host-props-for runtime 'field))
          (action-size (etaf-host-ref-size runtime 'action)))
      (should (equal (plist-get field :background-color) "#182334"))
      (should (equal (plist-get field :border) '((px 1) solid "#67788e")))
      (should (= (cdr action-size) 1)))
    (setf (etaf-value theme)
          (append '(:ui-button-padding ((lh 1) (ch 2))
                    :ui-button-radius (px 7) :ui-button-border ((px 1) solid "#8798ae")
                    :ui-input-padding ((lh 1) (ch 2)) :ui-input-radius (px 7)
                    :ui-input-bg "#243449" :ui-input-border "#889cb5")
                  (etaf-value theme)))
    (let ((action (etaf-runtime-host-props-for runtime 'action))
          (override (etaf-runtime-host-props-for runtime 'override))
          (field (etaf-runtime-host-props-for runtime 'field))
          (plain (etaf-runtime-host-props-for runtime 'plain))
          (action-size (etaf-host-ref-size runtime 'action)))
      (should (= (cdr action-size) 3))
      (should (equal (plist-get action :padding) '((lh 1) (ch 2))))
      (should (equal (plist-get action :border-radius) '(px 7)))
      (should (equal (plist-get action :border) '((px 1) solid "#8798ae")))
      (should (equal (plist-get override :padding) '((lh 0) (ch 1))))
      (should (equal (plist-get override :border-radius) '(px 2)))
      (should (equal (plist-get override :border) '((px 1) solid "#abcdef")))
      (should (equal (plist-get field :padding) '((lh 1) (ch 2))))
      (should (equal (plist-get field :border-radius) '(px 7)))
      (should (equal (plist-get field :background-color) "#243449"))
      (should (equal (plist-get field :border) '((px 1) solid "#889cb5")))
      (should (equal (plist-get plain :padding) '((lh 0) (ch 0))))
      (should-not (plist-get plain :border))
      (should-not (plist-get plain :border-radius))
      (should-not (plist-get plain :background-color)))
    (etaf-focus runtime 'action)
    (execute-kbd-macro (kbd "RET"))
    (should (= presses 1))
    (should (equal (etaf-value value) "60.183"))))

(ert-deftest etaf-ui-control-theme-keeps-editing-and-focus-geometry ()
  "Palette changes keep an active native input and its reserved frame."
  (etaf-ui-control-theme-test--with
    (setf (etaf-value theme)
          (append '(:ui-input-padding ((lh 1) (ch 2)) :ui-input-radius (px 7)
                    :ui-input-bg "#243449" :ui-input-border "#889cb5")
                  (etaf-value theme)))
    (let ((size (etaf-host-ref-size runtime 'field)))
      (etaf-text-input-begin runtime 'field)
      (let ((focused (etaf-runtime-host-props-for runtime 'field))
            (focused-size (etaf-host-ref-size runtime 'field)))
        (should (equal (plist-get focused :border) '((px 1) solid "#7da8f1")))
        (should (equal focused-size size)))
      (execute-kbd-macro (kbd "C-a C-k"))
      (execute-kbd-macro "59.125")
      (should (equal (etaf-value value) "59.125"))
      (setf (etaf-value theme)
            '(:ui-input-padding ((lh 1) (ch 2)) :ui-input-radius (px 7)
              :ui-input-bg "#f8fafc" :ui-input-border "#b7c4d5"
              :ui-panel-fg "#263244" :ui-accent "#3b68b3"))
      (let ((active (and (etaf-text-input-active-p runtime) t))
            (focused-size (etaf-host-ref-size runtime 'field))
            (focused (etaf-runtime-host-props-for runtime 'field)))
        (should active)
        (should (equal focused-size size))
        (should (equal (plist-get focused :border) '((px 1) solid "#3b68b3")))
        (should (equal (plist-get focused :background-color) "#f8fafc")))
      (etaf-text-input-end)
      (let ((idle (etaf-runtime-host-props-for runtime 'field)))
        (should (equal (plist-get idle :border) '((px 1) solid "#b7c4d5"))))
      (should (equal (etaf-value value) "59.125")))
    (etaf-text-input-begin runtime 'field)
    (etaf-unmount runtime)
    (should-not (etaf-text-input-active-p))))

(provide 'etaf-ui-theme-tokens-tests)
;;; etaf-ui-theme-tokens-tests.el ends here
