;;; etaf-test-support.el --- Public-API helpers for etaf-shell tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Helpers shared by etaf-shell acceptance scenarios.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'ebox)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)

(defmacro etaf-test-with-mount (spec &rest body)
  "Mount a View and run BODY.
SPEC is (RUNTIME VIEW [OPTIONS]).  RUNTIME is bound to the mounted Runtime
and the buffer is current while BODY runs.  The buffer is killed afterwards."
  (declare (indent 1) (debug ((symbolp form &optional form) body)))
  (let ((buffer (make-symbol "buffer")))
    `(let* ((,buffer (generate-new-buffer " *etaf-shell-test*"))
            (,(car spec) nil))
       (unwind-protect
           (progn
             (etaf-mount ,buffer ,(nth 1 spec)
                         (or ,(nth 2 spec)
                             (list :viewport-width 800 :viewport-height 40)))
             (setq ,(car spec) (etaf-runtime-for-buffer ,buffer))
             (with-current-buffer ,buffer ,@body))
         (when (buffer-live-p ,buffer)
           (kill-buffer ,buffer))))))

(defun etaf-test-text (&optional buffer)
  "Return BUFFER's text without properties, trailing spaces removed per line."
  (with-current-buffer (or buffer (current-buffer))
    (mapconcat #'string-trim-right
               (split-string (buffer-substring-no-properties (point-min) (point-max))
                             "\n")
               "\n")))

(defun etaf-test-lines (&optional buffer)
  "Return BUFFER's non-blank trimmed lines."
  (delq nil (mapcar (lambda (line)
                      (let ((trimmed (string-trim line)))
                        (unless (string-empty-p trimmed) trimmed)))
                    (split-string (etaf-test-text buffer) "\n"))))

(provide 'etaf-test-support)
;;; etaf-test-support.el ends here
