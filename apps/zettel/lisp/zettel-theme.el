;;; zettel-theme.el --- Unified dual-theme borderless card-desk palette -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects `zettel' surface tokens (`:desk', `:sidebar', `:card', `:card-focus')
;; to ETAF's unified Light/Dark dual-theme engine (`etaf-define-app-theme').

;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'zettel-error "Zettel error")

(defun zettel--derive (host)
  "Derive Zettel desk, sidebar and borderless card tokens from HOST palette."
  (let* ((dark-p (plist-get host :dark-p))
         (s0 (plist-get host :surface-0))
         (s1 (plist-get host :surface-1))
         (s2 (plist-get host :surface-2))
         (sunken (plist-get host :sunken))
         (ink1 (plist-get host :ink-1))
         (accent (plist-get host :accent))
         (ok (plist-get host :ok))
         (card (if dark-p s1 s0))
         (card-sub (if dark-p (etaf-color-mix sunken s0 0.52) s1))
         (card-border (if dark-p
                          (plist-get host :border-subtle)
                        (plist-get host :border))))
    (list :desk (if dark-p
                    (etaf-color-mix sunken s0 0.24)
                  (etaf-color-mix sunken s2 0.55))
          :sidebar (if dark-p
                       (etaf-color-mix sunken s0 0.58)
                     (etaf-color-mix sunken s1 0.35))
          :topbar (if dark-p s0 s1)
          :card card
          :card-focus (if dark-p (etaf-color-mix s1 s2 0.55) s0)
          :card-sub card-sub
          :chip-bg (if dark-p (etaf-color-mix sunken s0 0.42) s1)
          :pill s2
          :card-border card-border
          :accent-border (if dark-p
                             (plist-get host :accent-border)
                           (etaf-color-mix accent s0 0.25))
          :panel card-sub
          :border card-border
          :code-bg card-sub
          :quote-bg card-sub
          :quote-bar (plist-get host :border-strong)
          :table-header s2
          :table-stripe card-sub
          :heading-rule card-border
          :heat0 (etaf-color-mix card ink1 (if dark-p 0.14 0.12))
          :heat1 (etaf-color-mix card ok (if dark-p 0.36 0.30))
          :heat2 (etaf-color-mix card ok (if dark-p 0.68 0.60))
          :heat3 ok)))

(etaf-define-app-theme zettel
  :default 'everforest
  :group 'zettel
  :title "Zettel"
  :generate-helpers t
  :error-symbol 'zettel-error
  :derive #'zettel--derive
  :token-overrides
  (lambda (p)
    (list :ui-bg (plist-get p :desk)
          :ui-panel-bg (plist-get p :card)
          :ui-button-padding '((lh 0) (ch 1))
          :ui-input-padding '((lh 0) (ch 1))
          :ui-input-bg (plist-get p :card-sub)
          :ui-input-fg (plist-get p :ink-1)
          :ui-input-border (plist-get p :card-sub)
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

(provide 'zettel-theme)
;;; zettel-theme.el ends here
