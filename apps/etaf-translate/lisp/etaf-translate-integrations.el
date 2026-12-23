;;; etaf-translate-integrations.el --- Generic ecosystem buffer rules -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Low-priority generic buffer-name and ARIA role exclusion rules for standard
;; ETAF application buffers.  Application-specific site resolvers and
;; virtualized-page content providers live in their owning application packages
;; and register via `etaf-translate-register-site-resolver' and
;; `etaf-translate-register-provider'.

;;; Code:

(require 'etaf-translate-rules)

(defun etaf-translate--register-builtin-rules ()
  "Register default non-intrusive buffer-regexp and role rules."
  (dolist (entry
           '((etaf-translate-builtin:etaf-web
              :priority 90
              :buffer-regexp "\\`\\*Web:"
              :exclude-roles (navigation toolbar statusbar))
             (etaf-translate-builtin:etaf-md
              :priority 90
              :buffer-regexp "\\`\\*ETAF Markdown")
             (etaf-translate-builtin:etaf-org
              :priority 90
              :buffer-regexp "\\`\\*ETAF Org"
              :exclude-roles (navigation toolbar statusbar))
             (etaf-translate-builtin:etaf-manual
              :priority 90
              :buffer-regexp "\\`\\*ETAF Manual"
              :exclude-roles (navigation toolbar))
             (etaf-translate-builtin:etaf-rss
              :priority 90
              :buffer-regexp "\\`\\*ETAF RSS"
              :exclude-roles (navigation toolbar statusbar))
             (etaf-translate-builtin:etaf-telega
              :priority 90
              :buffer-regexp "\\`\\*ETAF Telega"
              :exclude-roles (navigation toolbar statusbar))
             (etaf-translate-builtin:etaf-reader
              :priority 90
              :buffer-regexp "\\`\\*ETAF Reader")
             (etaf-translate-builtin:etaf-term
              :priority 90
              :buffer-regexp "\\`\\*ETAF Term"
              :exclude-roles (navigation toolbar statusbar))))
    (unless (assq (car entry) etaf-translate--rules)
      (apply #'etaf-translate-register-rule (car entry) (cdr entry)))))

(etaf-translate--register-builtin-rules)

(provide 'etaf-translate-integrations)
;;; etaf-translate-integrations.el ends here
