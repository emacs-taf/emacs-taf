;;; etaf-pomodoro-theme.el --- Unified dual-theme palettes of Pomodoro surfaces -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Compact light and dark timer palettes backed by `etaf-ui-dual-theme-palette'.

;;; Code:

(require 'etaf-ui)

(defgroup etaf-pomodoro nil
  "Pomodoro timer surfaces built with ETAF."
  :group 'applications)

(etaf-ui-define-app-theme etaf-pomodoro
  :default 'inherit
  :group 'etaf-pomodoro
  :title "≡ 番茄钟")

(defun etaf-pomodoro--tokens (mode)
  "Return the token plist of the timer surfaces for MODE."
  (let* ((eff (if (eq mode 'dark) 'dark 'light))
         (p (etaf-ui-dual-theme-palette :app 'etaf-pomodoro :appearance eff)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-mode eff
                      :ui-disabled-bg (plist-get p :surface-3)
                      :ui-button-ghost-fg (plist-get p :ink-1)))))

(provide 'etaf-pomodoro-theme)
;;; etaf-pomodoro-theme.el ends here
