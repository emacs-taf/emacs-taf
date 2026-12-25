;;; -*- lexical-binding: t; -*-
;;; etaf-ui-theme-tokens-tests.el --- Control theme geometry acceptance

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(etaf-define-component etaf-ui-control-theme-test--form (&key theme value press)
  "A form that derives its control geometry from THEME."
  :setup (etaf-theme-provide theme)
  :view
  (column :width '(ch 50)
    (etaf-ui-button :ref 'action :label "Apply" :on-press press)
    (etaf-ui-button :ref 'override :label "Compact"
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
    (let ((action-size-before (etaf-host-ref-size runtime 'action)))
      (let ((field (etaf-runtime-host-props-for runtime 'field)))
        (should (equal (plist-get field :background-color) "#182334"))
        (should (equal (plist-get field :border) '((px 1) solid "#67788e")))
        (should (= (cdr action-size-before) 1)))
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
            (action-size (etaf-host-ref-size runtime 'action))
            (override-size (etaf-host-ref-size runtime 'override)))
        (should (= (cdr action-size) 3))
        (should (= (cdr override-size) 1))
        (should (> (car action-size) (car action-size-before)))
        (should-not (plist-get action :padding))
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
        (should-not (plist-get plain :background-color))))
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

(etaf-define-component etaf-ui-control-theme-test--styles-probe (&key theme size)
  "Probe declarative `:styles' theme resolution and `:focus' cascade rank."
  :setup (etaf-theme-provide theme)
  :view
  (column :width '(ch 50)
    (etaf-ui-label :ref 'muted-lbl :text "MutedCaption" :variant 'muted)
    (etaf-ui-edge-panel :ref 'edge-pnl :title "EdgeTitle" :status "Ready"
      (etaf-ui-label :text "Body"))
    (row :height '(lh 1)
      (box :width (list 'px (etaf-value size)) "Pane")
      (etaf-ui-pane-resizer :ref 'resizer :size size
                            :on-change (lambda (w) (etaf-set-value size w))))))

(defun etaf-ui-control-theme-test--face-val (pos attr)
  "Extract ATTR (`:foreground' or `:background') from `face' at buffer POS."
  (let ((face (get-text-property pos 'face)))
    (cl-labels ((pick (f)
                  (cond ((null f) nil)
                        ((and (consp f) (keywordp (car f))) (plist-get f attr))
                        ((listp f) (cl-some #'pick f))
                        (t nil))))
      (pick face))))

(ert-deftest etaf-ui-declarative-styles-resolve-theme-and-focus-rank ()
  "Migrated `:styles' components react to Theme changes without inline overrides crushing `:focus'."
  (let ((buffer (generate-new-buffer " *declarative-styles-test*"))
        (theme (etaf-ref '(:ui-muted-fg "#617283"
                           :ui-panel-bg "#121a24"
                           :ui-panel-fg "#e4ebf3"
                           :ui-panel-border "#334455"
                           :ui-divider-bg "#2a3542"
                           :ui-accent "#4488ee"
                           :ui-accent-soft-bg "#1d3557")))
        (size (etaf-ref 20)))
    (unwind-protect
        (progn
          (etaf-mount buffer
                      (etaf-view
                       (etaf-ui-control-theme-test--styles-probe
                        :theme theme :size size))
                      '(:viewport-width 600 :viewport-height 16))
          (let ((rt (etaf-runtime-for-buffer buffer)))
            ;; No inline `:color' or `:background-color' on migrated roots.
            (should-not (plist-get (etaf-runtime-host-props-for rt 'muted-lbl)
                                   :color))
            (should-not (plist-get (etaf-runtime-host-props-for rt 'edge-pnl)
                                   :background-color))
            (should-not (plist-get (etaf-runtime-host-props-for rt 'resizer)
                                   :background-color))
            (with-current-buffer buffer
              (let ((pos (save-excursion
                           (goto-char (point-min))
                           (search-forward "MutedCaption")
                           (match-beginning 0))))
                (should (equal "#617283"
                               (etaf-ui-control-theme-test--face-val
                                pos :foreground))))
              ;; Unfocused `etaf-ui-pane-resizer' paints `:ui-divider-bg' via `:styles'.
              (let ((rpos (etaf-host-ref-position rt 'resizer)))
                (should rpos)
                (should (equal "#2a3542"
                               (etaf-ui-control-theme-test--face-val
                                rpos :foreground))))
              ;; Focusing `etaf-ui-pane-resizer' activates `&:focus' in `:styles'.
              (etaf-focus rt 'resizer)
              (etaf-runtime-flush rt)
              (let ((rpos (etaf-host-ref-position rt 'resizer)))
                (should rpos)
                (should (equal "#4488ee"
                               (etaf-ui-control-theme-test--face-val
                                rpos :foreground))))
              ;; Updating Theme ref restyles `:styles' rules and `&:focus' live.
              (setf (etaf-value theme)
                    (plist-put (plist-put (copy-sequence (etaf-value theme))
                                          :ui-muted-fg "#995522")
                               :ui-accent "#ee7733"))
              (etaf-runtime-flush rt)
              (let ((pos (save-excursion
                           (goto-char (point-min))
                           (search-forward "MutedCaption")
                           (match-beginning 0)))
                    (rpos (etaf-host-ref-position rt 'resizer)))
                (should (equal "#995522"
                               (etaf-ui-control-theme-test--face-val
                                pos :foreground)))
                (should (equal "#ee7733"
                               (etaf-ui-control-theme-test--face-val
                                rpos :foreground)))))))
      (when-let* ((rt (etaf-runtime-for-buffer buffer)))
        (etaf-unmount rt))
      (kill-buffer buffer))))

(provide 'etaf-ui-theme-tokens-tests)
;;; etaf-ui-theme-tokens-tests.el ends here
