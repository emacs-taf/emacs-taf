;;; etaf-tanks-theme.el --- Unified dual-theme palettes around the battlefield -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'etaf)
(require 'etaf-ui)

(etaf-define-app-theme etaf-tanks
  :default 'nord
  :group 'etaf-tanks
  :title "坦克大战"
  :generate-helpers t
  :token-overrides
  (lambda (p)
    (list :ui-disabled-bg (plist-get p :surface-2)
          :ui-button-secondary-fg (plist-get p :ink-1)
          :ui-button-ghost-fg (plist-get p :ink-2))))

(defalias 'etaf-tanks--theme-tokens #'etaf-tanks-theme-defaults)

(defconst etaf-tanks--light-theme (etaf-tanks-theme-defaults 'light)
  "Fallback light interface palette around the battlefield.")

(defun etaf-tanks--color (token)
  "Read reactive TOKEN from this instance's scoped theme."
  (etaf-theme-token token (plist-get etaf-tanks--light-theme token)))

(provide 'etaf-tanks-theme)
;;; etaf-tanks-theme.el ends here
