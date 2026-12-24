;;; tabella-theme.el --- Unified dual-theme palette and tokens for Tabella -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects Tabella's calm structural chrome and 7 semantic database option
;; tones to ETAF's unified Light/Dark dual-theme engine (`etaf-define-app-theme').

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
         (ink (plist-get p :ink-1))
         (subtle (if dark-p s1 (etaf-color-mix s0 ink 0.03))))
    (list :sidebar-bg (or (plist-get p :sidebar) s1)
          :canvas-bg s0
          :header-bg subtle
          :lane-bg subtle
          :card-bg (if dark-p s2 s0)
          :row-hover (etaf-color-mix s0 ink (if dark-p 0.06 0.03))
          :line (plist-get p :border)
          :line-soft (plist-get p :border-subtle)
          :line-strong (plist-get p :border-strong)
          :quote-bg s1
          :quote-bar (plist-get p :accent)
          :table-header s1
          :table-stripe s0)))

(etaf-define-app-theme tabella
  :default 'inherit
  :group 'tabella
  :title "Tabella"
  :generate-helpers t
  :error-symbol 'tabella-error
  :derive #'tabella--derive
  :token-overrides
  (lambda (p)
    (list :ui-button-padding '((lh 0) (ch 2))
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
          :ui-danger-soft (plist-get p :danger-soft))))

(defun tabella-tone-colors (tone &optional mode)
  "Return plist (:fg :bg :border) for semantic option TONE under MODE."
  (let ((p (tabella-palette mode)))
    (pcase (if (symbolp tone) (symbol-name tone) (or tone "muted"))
      ("info"      (list :fg (plist-get p :info) :bg (plist-get p :info-soft)
                         :border (plist-get p :info-border)))
      ("accent"    (list :fg (plist-get p :accent) :bg (plist-get p :accent-soft)
                         :border (plist-get p :accent-border)))
      ("ok"        (list :fg (plist-get p :ok) :bg (plist-get p :ok-soft)
                         :border (plist-get p :ok-border)))
      ("warn"      (list :fg (plist-get p :warn) :bg (plist-get p :warn-soft)
                         :border (plist-get p :warn-border)))
      ("danger"    (list :fg (plist-get p :danger) :bg (plist-get p :danger-soft)
                         :border (plist-get p :danger-border)))
      ("important" (list :fg (plist-get p :important)
                         :bg (plist-get p :important-soft)
                         :border (plist-get p :important-border)))
      (_           (list :fg (plist-get p :ink-2) :bg (plist-get p :surface-2)
                         :border (plist-get p :border))))))

(provide 'tabella-theme)
;;; tabella-theme.el ends here
