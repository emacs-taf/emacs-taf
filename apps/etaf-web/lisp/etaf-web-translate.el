;;; etaf-web-translate.el --- Optional etaf-translate site resolver for etaf-web -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Decoupled `etaf-translate' site/domain resolver owned by `etaf-web'.
;; Registers lazily when `etaf-translate' is loaded so `etaf-web' keeps zero
;; hard dependency on `etaf-translate'.

;;; Code:

(require 'subr-x)

(declare-function etaf-web-state "etaf-web-app" (&optional buffer))
(declare-function etaf-translate-register-site-resolver "etaf-translate" (fn))
(declare-function etaf-translate-extract-host-from-url "etaf-translate" (url))

(defun etaf-web--translate-resolve-site (_runtime buffer)
  "Resolve hostname from an `etaf-web' BUFFER via public `etaf-web-state'."
  (when (and (buffer-live-p buffer)
             (fboundp 'etaf-web-state)
             (fboundp 'etaf-translate-extract-host-from-url))
    (when-let* ((st (condition-case _err
                        (etaf-web-state buffer)
                      (etaf-web-error nil)))
                (url (and (listp st) (plist-get st :url))))
      (etaf-translate-extract-host-from-url url))))

(with-eval-after-load 'etaf-translate
  (when (fboundp 'etaf-translate-register-site-resolver)
    (etaf-translate-register-site-resolver #'etaf-web--translate-resolve-site)))

(provide 'etaf-web-translate)
;;; etaf-web-translate.el ends here
