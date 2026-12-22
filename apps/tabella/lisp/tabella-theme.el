;;; tabella-theme.el --- Unified dual-theme palette and tokens for Tabella -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Connects Tabella's calm structural chrome and 7 semantic database option
;; tones to `etaf-ui's unified Light/Dark dual-theme architecture
;; (`etaf-ui-define-app-theme', `etaf-ui-dual-theme-palette').

;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'tabella-error "Tabella error")

(defun tabella--derive (p)
  "Derive Tabella structural chrome tokens from dual-theme palette P."
  (let* ((dark-p (plist-get p :dark-p))
         (s0 (plist-get p :surface-0))
         (s1 (plist-get p :surface-1))
         (s2 (plist-get p :surface-2))
         (ink (plist-get p :ink-1)))
    (list :sidebar-bg (or (plist-get p :sidebar) s1)
          :canvas-bg s0
          :header-bg (if dark-p s1 (etaf-ui-color-mix s0 ink 0.03))
          :lane-bg (if dark-p s1 (etaf-ui-color-mix s0 ink 0.03))
          :card-bg (if dark-p s2 s0)
          :row-hover (etaf-ui-color-mix s0 ink (if dark-p 0.06 0.03))
          :line (plist-get p :border)
          :line-soft (plist-get p :border-subtle)
          :line-strong (plist-get p :border-strong))))

(etaf-ui-define-app-theme tabella
  :default 'inherit
  :group 'tabella
  :title "Tabella"
  :derive #'tabella--derive)

(defun tabella-palette (&optional mode)
  "Return the resolved semantic palette for `tabella' and optional MODE."
  (etaf-ui-dual-theme-palette
   :app 'tabella
   :appearance (and (memq mode '(dark light auto)) mode)))

(defun tabella-color (role &optional mode)
  "Return the colour string for semantic ROLE (keyword or symbol) under MODE."
  (let ((key (if (keywordp role) role (intern (concat ":" (symbol-name role))))))
    (or (plist-get (tabella-palette mode) key)
        (signal 'tabella-error
                (list (format "Unknown Tabella colour role: %S" role))))))

(defun tabella-tone-colors (tone &optional mode)
  "Return plist (:fg :bg :border) for semantic option TONE under MODE."
  (let ((p (tabella-palette mode)))
    (pcase (if (symbolp tone) (symbol-name tone) (or tone "muted"))
      ("info"
       (list :fg (plist-get p :info)
             :bg (plist-get p :info-soft)
             :border (plist-get p :info-border)))
      ("accent"
       (list :fg (plist-get p :accent)
             :bg (plist-get p :accent-soft)
             :border (plist-get p :accent-border)))
      ("ok"
       (list :fg (plist-get p :ok)
             :bg (plist-get p :ok-soft)
             :border (plist-get p :ok-border)))
      ("warn"
       (list :fg (plist-get p :warn)
             :bg (plist-get p :warn-soft)
             :border (plist-get p :warn-border)))
      ("danger"
       (list :fg (plist-get p :danger)
             :bg (plist-get p :danger-soft)
             :border (plist-get p :danger-border)))
      ("important"
       (list :fg (plist-get p :important)
             :bg (plist-get p :important-soft)
             :border (plist-get p :important-border)))
      (_
       (list :fg (plist-get p :ink-2)
             :bg (plist-get p :surface-2)
             :border (plist-get p :border))))))

(defun tabella-doc-palette (&optional mode)
  "Return the semantic colour alist required by `etaf-doc-markdown-view-blocks'."
  (let ((p (tabella-palette mode)))
    (list (cons :ink (plist-get p :ink-1))
          (cons :muted (plist-get p :ink-2))
          (cons :faint (plist-get p :ink-3))
          (cons :heading (plist-get p :ink-1))
          (cons :accent (plist-get p :accent))
          (cons :accent-soft (plist-get p :accent-soft))
          (cons :panel (plist-get p :surface-1))
          (cons :code-bg (plist-get p :surface-1))
          (cons :border (plist-get p :border))
          (cons :quote-bg (plist-get p :surface-1))
          (cons :quote-bar (plist-get p :accent))
          (cons :table-header (plist-get p :surface-1))
          (cons :table-stripe (plist-get p :surface-0))
          (cons :heading-rule (plist-get p :border-subtle))
          (cons :ok (plist-get p :ok))
          (cons :ok-soft (plist-get p :ok-soft))
          (cons :warn (plist-get p :warn))
          (cons :warn-soft (plist-get p :warn-soft))
          (cons :danger (plist-get p :danger))
          (cons :danger-soft (plist-get p :danger-soft))
          (cons :important (plist-get p :important))
          (cons :important-soft (plist-get p :important-soft)))))

(defun tabella-theme-defaults (&optional mode)
  "Return the complete `etaf-ui' theme token plist for MODE."
  (let ((p (tabella-palette mode)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-button-padding '((lh 0) (ch 2))
                      :ui-button-radius '(px 0)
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

(defun tabella-theme (&optional mode-ref)
  "Return a reactive computed holding `etaf-ui' theme tokens for MODE-REF."
  (etaf-ui-dual-theme-ref
   :app 'tabella
   :name 'tabella-theme-tokens
   :appearance-ref mode-ref
   :transform (lambda (_p _t)
                (tabella-theme-defaults (and mode-ref (etaf-value mode-ref))))))

(provide 'tabella-theme)
;;; tabella-theme.el ends here
