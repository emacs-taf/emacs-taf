;;; zettel-theme.el --- Unified dual-theme borderless card-desk palette -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Connects `zettel' surface tokens (`:desk', `:sidebar', `:card', `:card-focus')
;; to `etaf-ui's unified Light/Dark dual-theme engine (`etaf-ui-define-app-theme',
;; `etaf-ui-dual-theme-palette').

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
         (desk (if dark-p
                   (etaf-ui-color-mix sunken s0 0.24)
                 (etaf-ui-color-mix sunken s2 0.55)))
         (sidebar (if dark-p
                      (etaf-ui-color-mix sunken s0 0.58)
                    (etaf-ui-color-mix sunken s1 0.35)))
         (topbar (if dark-p s0 s1))
         (card (if dark-p s1 s0))
         (card-focus (if dark-p (etaf-ui-color-mix s1 s2 0.55) s0))
         (card-sub (if dark-p (etaf-ui-color-mix sunken s0 0.52) s1))
         (chip-bg (if dark-p (etaf-ui-color-mix sunken s0 0.42) s1))
         (card-border (if dark-p
                          (plist-get host :border-subtle)
                        (plist-get host :border)))
         (accent-border (if dark-p
                            (plist-get host :accent-border)
                          (etaf-ui-color-mix accent s0 0.25))))
    (list :desk desk
          :sidebar sidebar
          :topbar topbar
          :card card
          :card-focus card-focus
          :card-sub card-sub
          :chip-bg chip-bg
          :pill s2
          :card-border card-border
          :accent-border accent-border
          :heat0 (etaf-ui-color-mix card ink1 (if dark-p 0.14 0.12))
          :heat1 (etaf-ui-color-mix card ok (if dark-p 0.36 0.30))
          :heat2 (etaf-ui-color-mix card ok (if dark-p 0.68 0.60))
          :heat3 ok)))

(etaf-ui-define-app-theme zettel
  :default 'everforest
  :group 'zettel
  :title "Zettel"
  :derive #'zettel--derive)

(defun zettel--normalize-mode (mode)
  "Normalize theme MODE symbol to `auto', `dark' or `light'."
  (if (memq mode '(dark light auto)) mode 'auto))

(defun zettel-palette (&optional mode frame)
  "Return resolved semantic palette for MODE (`auto', `dark', `light') on FRAME."
  (let ((norm (zettel--normalize-mode mode)))
    (etaf-ui-dual-theme-palette
     :app 'zettel
     :appearance (and (memq norm '(dark light)) norm)
     :frame (or frame (selected-frame)))))

(defun zettel-color (role &optional mode)
  "Return `#RRGGBB' color string for semantic ROLE under MODE."
  (let* ((key (if (keywordp role) role (intern (concat ":" (symbol-name role)))))
         (val (plist-get (zettel-palette mode) key)))
    (or val
        (signal 'zettel-error
                (list (format "Unknown zettel color role: %S" role))))))

(defun zettel-doc-palette (&optional mode)
  "Return the `etaf-doc' semantic palette alist for MODE."
  (let ((p (zettel-palette mode)))
    (list (cons :ink (plist-get p :ink-1))
          (cons :muted (plist-get p :ink-2))
          (cons :faint (plist-get p :ink-3))
          (cons :heading (plist-get p :ink-1))
          (cons :accent (plist-get p :accent))
          (cons :accent-soft (plist-get p :accent-soft))
          (cons :panel (plist-get p :card-sub))
          (cons :code-bg (plist-get p :card-sub))
          (cons :border (plist-get p :card-border))
          (cons :quote-bg (plist-get p :card-sub))
          (cons :quote-bar (plist-get p :border-strong))
          (cons :table-header (plist-get p :pill))
          (cons :table-stripe (plist-get p :card-sub))
          (cons :heading-rule (plist-get p :card-border))
          (cons :ok (plist-get p :ok))
          (cons :ok-soft (plist-get p :ok-soft))
          (cons :warn (plist-get p :warn))
          (cons :warn-soft (plist-get p :warn-soft))
          (cons :danger (plist-get p :danger))
          (cons :danger-soft (plist-get p :danger-soft))
          (cons :important (plist-get p :important))
          (cons :important-soft (plist-get p :important-soft)))))

(defun zettel-theme-defaults (&optional mode)
  "Return complete `etaf-ui' theme token plist for MODE."
  (let* ((norm (zettel--normalize-mode mode))
         (p (zettel-palette norm)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides
     (list :ui-bg (plist-get p :desk)
           :ui-fg (plist-get p :ink-1)
           :ui-panel-bg (plist-get p :card)
           :ui-panel-fg (plist-get p :ink-1)
           :ui-panel-border (plist-get p :card-border)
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
           :ui-accent (plist-get p :accent)
           :ui-accent-fg (plist-get p :accent-fg)
           :ui-accent-soft (plist-get p :accent-soft)
           :ui-success (plist-get p :ok)
           :ui-success-soft (plist-get p :ok-soft)
           :ui-warning (plist-get p :warn)
           :ui-warning-soft (plist-get p :warn-soft)
           :ui-danger (plist-get p :danger)
           :ui-danger-soft (plist-get p :danger-soft)))))

(defun zettel-theme (&optional mode-ref)
  "Return a reactive `etaf-computed' holding `etaf-ui' theme tokens for MODE-REF."
  (etaf-ui-dual-theme-ref
   :app 'zettel
   :appearance-ref mode-ref
   :name 'zettel-theme-tokens
   :transform (lambda (_palette _tokens)
                (zettel-theme-defaults (and mode-ref (etaf-value mode-ref))))))

(provide 'zettel-theme)
;;; zettel-theme.el ends here
