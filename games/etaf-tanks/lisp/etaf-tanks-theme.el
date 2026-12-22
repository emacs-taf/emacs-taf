;;; -*- lexical-binding: t; -*-
;;; etaf-tanks-theme.el --- Unified dual-theme palettes around the battlefield
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'etaf)
(require 'etaf-ui)

(etaf-ui-define-app-theme etaf-tanks
  :default 'nord
  :group 'etaf-tanks
  :title "坦克大战")

(defun etaf-tanks--theme-tokens (mode)
  "Return reactive `etaf-ui' theme tokens for `etaf-tanks' under MODE."
  (let* ((eff (if (eq mode 'dark) 'dark 'light))
         (p (etaf-ui-dual-theme-palette :app 'etaf-tanks :appearance eff)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-disabled-bg (plist-get p :surface-2)
                      :ui-button-secondary-fg (plist-get p :ink-1)
                      :ui-button-ghost-fg (plist-get p :ink-2)))))

(defconst etaf-tanks--light-theme
  (etaf-tanks--theme-tokens 'light)
  "Fallback light interface palette around the battlefield.")

(defconst etaf-tanks--dark-theme
  (etaf-tanks--theme-tokens 'dark)
  "Fallback dark interface palette around the battlefield.")

(defun etaf-tanks--color (token)
  "Read reactive TOKEN from this instance's scoped theme."
  (etaf-theme-token token (plist-get etaf-tanks--light-theme token)))

(provide 'etaf-tanks-theme)
;;; etaf-tanks-theme.el ends here
