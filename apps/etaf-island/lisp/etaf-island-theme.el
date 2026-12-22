;;; etaf-island-theme.el --- Unified dual-theme tokens for ETAF Island -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-island-error "Invalid ETAF Island operation")

(etaf-ui-define-app-theme etaf-island
  :default 'inherit
  :group 'etaf-island
  :title "灵动岛")

(defvar etaf-island--theme-epoch
  (etaf-ui-dual-theme-ref :app 'etaf-island :name 'island-theme-epoch)
  "Reactive dual-theme ref invalidated on theme or appearance switches.")

(defun etaf-island--tokens (mode)
  "Return the ETAF Theme token plist for MODE (`auto', `dark' or `light')."
  (let* ((p (etaf-ui-dual-theme-palette
             :app 'etaf-island
             :appearance (and (memq mode '(dark light)) mode)))
         (dark-p (plist-get p :dark-p))
         (canvas (plist-get p :surface-0))
         (surface (plist-get p :surface-1))
         (accent (plist-get p :accent))
         (afill (if dark-p (etaf-ui-color-mix accent canvas 0.54) accent)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-mode (plist-get p :mode)
                      :island-bg canvas
                      :island-surface surface
                      :island-card (plist-get p :surface-2)
                      :island-card-selected (plist-get p :select)
                      :island-ctrl (plist-get p :surface-3)
                      :island-border (plist-get p :border)
                      :island-border-soft (plist-get p :border-subtle)
                      :island-fg (plist-get p :ink-1)
                      :island-muted (plist-get p :ink-2)
                      :island-dim (plist-get p :ink-3)
                      :island-accent accent
                      :island-accent-fill afill
                      :island-accent-fg
                      (if (>= (etaf-ui-color-contrast "#F8FAFC" afill) 4.5)
                          "#F8FAFC"
                        "#0F172A")
                      :island-accent-soft (plist-get p :accent-soft)
                      :island-spectrum
                      (etaf-ui-color-legible (plist-get p :info) surface 3.8)
                      :island-focus (plist-get p :ok)
                      :island-focus-soft (plist-get p :ok-soft)
                      :island-warn (plist-get p :warn)
                      :island-warn-soft (plist-get p :warn-soft)
                      :island-danger (plist-get p :danger)
                      :island-danger-soft (plist-get p :danger-soft)
                      :island-track (plist-get p :track)
                      :island-hover (plist-get p :hover)))))

(defun etaf-island--variant-colors (tokens variant)
  "Return (FG BG LABEL) for notification VARIANT in TOKENS."
  (pcase variant
    ('success (list (plist-get tokens :island-focus)
                    (plist-get tokens :island-focus-soft) "完成"))
    ('warning (list (plist-get tokens :island-warn)
                    (plist-get tokens :island-warn-soft) "提醒"))
    ('danger  (list (plist-get tokens :island-danger)
                    (plist-get tokens :island-danger-soft) "告警"))
    (_        (list (plist-get tokens :island-accent)
                    (plist-get tokens :island-accent-soft) "通知"))))

(provide 'etaf-island-theme)
;;; etaf-island-theme.el ends here
