;;; etaf-manual-reader-theme.el --- Palettes for the manual reader -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(defcustom etaf-manual-reader-language "zh-CN"
  "Initial manual language: `zh-CN' or `en'."
  :type '(choice (const :tag "Simplified Chinese" "zh-CN")
                 (const :tag "English" "en"))
  :group 'etaf-manual)

(defconst etaf-manual-reader--theme-modes
  '((light . "亮") (auto . "随") (dark . "暗"))
  "Host switch modes.")

(defun etaf-manual-reader--derive (p)
  "Derive manual-reader domain roles from dual-theme palette P."
  (let* ((bg (plist-get p :surface-0))
         (ink (plist-get p :ink-1))
         (dark-p (plist-get p :dark-p)))
    (list :code-bg (if dark-p "#2b2e33" (plist-get p :surface-3))
          :quote-bar (plist-get p :border-strong)
          :quote-bg (etaf-color-mix bg ink 0.03)
          :table-header (plist-get p :surface-1)
          :table-stripe (etaf-color-mix bg ink 0.02)
          :heading ink
          :heading-rule (plist-get p :border)
          :sidebar-current (if dark-p "#14243a" (plist-get p :select)))))

(etaf-define-app-theme etaf-manual
  :default 'document
  :group 'etaf-manual
  :title "ETAF 手册"
  :derive #'etaf-manual-reader--derive)

(defun etaf-manual-reader--resolved (theme)
  "Resolve `auto' or nil THEME to the active host or frame appearance."
  (let ((theme (or theme 'auto)))
    (if (eq theme 'auto) (etaf-appearance) theme)))

(defun etaf-manual-reader--plist (theme)
  "Return resolved dual-theme plist for THEME, or signal `etaf-manual-error'."
  (let ((req (or theme 'auto)))
    (cond
     ((memq req '(auto dark light))
      (etaf-dual-theme-palette
       :app 'etaf-manual
       :appearance (if (eq req 'auto) (etaf-appearance) req)))
     ((eq req 'sepia)
      (etaf-dual-theme-palette
       :family 'paper :appearance 'light :derive #'etaf-manual-reader--derive))
     ((or (eq req 'inherit) (assq req (etaf-theme-families)))
      (etaf-dual-theme-palette
       :family req :derive #'etaf-manual-reader--derive))
     (t
      (signal 'etaf-manual-error
              (list (format "Unknown manual reader theme: %S" theme)))))))

(defun etaf-manual-reader-palette (theme)
  "Return THEME's palette alist, backed by `etaf-dual-theme-palette'."
  (cl-loop for (k v) on (etaf-manual-reader--plist theme) by #'cddr
           collect (cons k v)))

(defun etaf-manual-reader-theme-tokens (theme)
  "Return the ETAF UI token plist for THEME."
  (let ((p (etaf-manual-reader--plist theme)))
    (etaf-host-theme-tokens
     :palette p
     :overrides (list :ink (plist-get p :ink) :paper (plist-get p :bg)
                      :panel (plist-get p :panel) :line (plist-get p :border)
                      :muted (plist-get p :muted) :accent (plist-get p :accent)
                      :accent-soft (plist-get p :accent-soft)
                      :ui-disabled-fg (plist-get p :muted)
                      :ui-button-ghost-hover-bg (plist-get p :panel2)
                      :ui-progress-value (plist-get p :accent)))))

(provide 'etaf-manual-reader-theme)
;;; etaf-manual-reader-theme.el ends here
