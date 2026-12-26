;;; etaf-ui-field-tests.el --- Search field acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise `etaf-ui-search-field' strictly through public ETAF UI APIs.

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(defun etaf-ui-field-test--type (keys)
  "Type KEYS, a `kbd' string or a vector, through the command loop."
  (execute-kbd-macro (if (stringp keys) (kbd keys) keys)))

(defun etaf-ui-field-test--text (buffer)
  "Return BUFFER's text without properties."
  (with-current-buffer buffer (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest etaf-ui-search-field-edits-clears-and-keeps-editing ()
  "A search field renders three rows, tracks focus, shows shortcut and clears."
  (let ((query (etaf-ref "")) cleared blurred
        (buffer (generate-new-buffer " *search test*")))
    (unwind-protect
        (progn
          (etaf-mount buffer
                      (lambda ()
                        (etaf-view
                         (etaf-ui-search-field :bind query :ref 'search
                                            :placeholder "搜索" :icon t
                                            :shortcut "/"
                                            :on-blur (lambda (_v) (setq blurred t))
                                            :on-clear (lambda () (setq cleared t)))))
                      '(:viewport-width 400 :viewport-height 6))
          (switch-to-buffer buffer)
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (should (= (count-lines (point-min) (point-max)) 3))
            (should (string-match-p "搜索" (etaf-ui-field-test--text buffer)))
            (should (string-match-p "/" (etaf-ui-field-test--text buffer)))
            (etaf-dispatch-event runtime 'search 'press)
            (etaf-ui-field-test--type [?e ?m ?a ?c ?s])
            (should (equal (etaf-value query) "emacs"))
            (etaf-runtime-flush runtime)
            (should-not (string-match-p "/" (etaf-ui-field-test--text buffer)))
            (let ((clear (car (cl-find-if
                               (lambda (entry)
                                 (equal "Clear" (plist-get (cdr entry) :help-echo)))
                               (etaf-runtime-host-props-entries runtime)))))
              (should clear)
              (etaf-dispatch-event runtime clear 'press))
            (should (equal (etaf-value query) ""))
            (should cleared)
            (should (etaf-text-input-active-p runtime))
            (etaf-text-input-end 'blur)
            (should blurred)))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (kill-buffer buffer))))

(provide 'etaf-ui-field-tests)
;;; etaf-ui-field-tests.el ends here
