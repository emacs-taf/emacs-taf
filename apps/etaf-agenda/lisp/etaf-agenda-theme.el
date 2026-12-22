;;; etaf-agenda-theme.el --- Thin dual-theme adapter over etaf-ui for etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Thin adapter connecting `etaf-agenda' to `etaf-ui's unified Light/Dark
;; dual-theme engine (`etaf-ui-define-app-theme', `etaf-ui-dual-theme-palette',
;; `etaf-ui-theme-family', `etaf-ui-theme-appearance', and user-defined
;; `etaf-ui-custom-themes').

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-agenda-error "ETAF Agenda error")

(etaf-ui-define-app-theme etaf-agenda
  :default 'inherit
  :group 'etaf-agenda
  :title "Agenda")

(defun etaf-agenda-resolved-theme-pair ()
  "Return `(FAMILY . APPEARANCE)' resolved for `etaf-agenda'."
  (etaf-ui-app-theme-spec 'etaf-agenda))

(defun etaf-agenda-effective-theme ()
  "Return `(FAMILY . EFFECTIVE-MODE)' currently active in `etaf-agenda'."
  (let ((p (etaf-agenda-palette)))
    (cons (plist-get p :family) (plist-get p :effective-mode))))

(defun etaf-agenda-palette ()
  "Return the active semantic palette plist from `etaf-ui-dual-theme-palette'."
  (etaf-ui-dual-theme-palette :app 'etaf-agenda))

(defun etaf-agenda-color (role)
  "Return the colour string for semantic ROLE (keyword or symbol)."
  (let ((key (if (keywordp role) role (intern (concat ":" (symbol-name role))))))
    (or (plist-get (etaf-agenda-palette) key)
        (signal 'etaf-agenda-error
                (list (format "Unknown agenda colour role: %S" role))))))

(defun etaf-agenda-area-color (index)
  "Return a harmonious jewel colour for sidebar area or project INDEX."
  (etaf-agenda-color
   (nth (mod (max 0 index) 5) '(:accent :ok :violet :warning :info))))

(defun etaf-agenda-theme-defaults ()
  "Return the complete `etaf-ui' theme token plist for the active palette."
  (let ((p (etaf-agenda-palette)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-button-padding '((lh 0) (ch 2))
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
                      :ui-danger-soft (plist-get p :danger-soft)))))

(defun etaf-agenda-theme ()
  "Return a reactive computed holding `etaf-ui' theme tokens."
  (etaf-ui-dual-theme-ref
   :app 'etaf-agenda
   :name 'etaf-agenda-theme-tokens
   :transform (lambda (_p _t) (etaf-agenda-theme-defaults))))

(provide 'etaf-agenda-theme)
;;; etaf-agenda-theme.el ends here
