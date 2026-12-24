;;; etaf-pomodoro-theme.el --- Unified dual-theme palettes of Pomodoro surfaces -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-ui)

(defgroup etaf-pomodoro nil
  "Pomodoro timer surfaces built with ETAF."
  :group 'applications)

(etaf-define-app-theme etaf-pomodoro
  :default 'inherit
  :group 'etaf-pomodoro
  :title "≡ 番茄钟"
  :generate-helpers t
  :token-overrides
  (lambda (p)
    (list :ui-mode (if (plist-get p :dark-p) 'dark 'light)
          :ui-disabled-bg (plist-get p :surface-3)
          :ui-button-ghost-fg (plist-get p :ink-1))))

(defalias 'etaf-pomodoro--tokens #'etaf-pomodoro-theme-defaults)

(provide 'etaf-pomodoro-theme)
;;; etaf-pomodoro-theme.el ends here
