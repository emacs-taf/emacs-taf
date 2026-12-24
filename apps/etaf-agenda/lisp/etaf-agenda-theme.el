;;; etaf-agenda-theme.el --- Thin dual-theme adapter for etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects `etaf-agenda' to ETAF's unified Light/Dark dual-theme engine
;; (`etaf-define-app-theme').

;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-agenda-error "ETAF Agenda error")

(etaf-define-app-theme etaf-agenda
  :default 'inherit
  :group 'etaf-agenda
  :title "Agenda"
  :generate-helpers t
  :error-symbol 'etaf-agenda-error
  :token-overrides
  (lambda (p)
    (list :ui-button-padding '((lh 0) (ch 2))
          :ui-input-padding '((lh 0) (ch 1))
          :ui-input-bg (plist-get p :surface-0)
          :ui-input-fg (plist-get p :ink-1)
          :ui-input-border (plist-get p :border)
          :ui-input-placeholder (plist-get p :ink-3)
          :ui-input-radius '(px 0)
          :ui-hover-bg (plist-get p :hover)
          :ui-selected-bg (plist-get p :select)
          :ui-selected-fg (plist-get p :ink-1)
          :ui-accent-soft (plist-get p :accent-soft)
          :ui-success (plist-get p :ok)
          :ui-success-soft (plist-get p :ok-soft)
          :ui-warning (plist-get p :warn)
          :ui-warning-soft (plist-get p :warn-soft)
          :ui-danger (plist-get p :danger)
          :ui-danger-soft (plist-get p :danger-soft))))

(defun etaf-agenda-resolved-theme-pair ()
  "Return `(FAMILY . APPEARANCE)' resolved for `etaf-agenda'."
  (etaf-app-theme-spec 'etaf-agenda))

(defun etaf-agenda-area-color (index)
  "Return a harmonious jewel colour for sidebar area or project INDEX."
  (etaf-agenda-color
   (nth (mod (max 0 index) 5) '(:accent :ok :violet :warning :info))))

(provide 'etaf-agenda-theme)
;;; etaf-agenda-theme.el ends here
