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
         (s1 (plist-get p :surface-1))
         (s3 (plist-get p :surface-3))
         (dark-p (plist-get p :dark-p)))
    (list :code-bg (if dark-p "#2b2e33" s3)
          :quote-bar (plist-get p :border-strong)
          :quote-bg (etaf-ui-color-mix bg ink 0.03)
          :table-header s1
          :table-stripe (etaf-ui-color-mix bg ink 0.02)
          :heading ink
          :heading-rule (plist-get p :border)
          :sidebar-current (if dark-p "#14243a" (plist-get p :select)))))

(etaf-ui-define-app-theme etaf-manual
  :default 'document
  :group 'etaf-manual
  :title "ETAF 手册"
  :derive #'etaf-manual-reader--derive)

(defun etaf-manual-reader--resolved (theme)
  "Resolve `auto' or nil THEME to the active host or frame appearance."
  (let ((theme (or theme 'auto)))
    (if (eq theme 'auto) (etaf-appearance) theme)))

(defun etaf-manual-reader-palette (theme)
  "Return THEME's palette alist, backed by `etaf-ui-dual-theme-palette'."
  (let* ((req (or theme 'auto))
         (p (cond
             ((eq req 'auto)
              (etaf-ui-dual-theme-palette
               :app 'etaf-manual :appearance (etaf-appearance)))
             ((memq req '(dark light))
              (etaf-ui-dual-theme-palette
               :app 'etaf-manual :appearance req))
             ((eq req 'sepia)
              (etaf-ui-dual-theme-palette
               :family 'paper :appearance 'light
               :derive #'etaf-manual-reader--derive))
             ((eq req 'inherit)
              (etaf-ui-dual-theme-palette
               :family 'inherit :derive #'etaf-manual-reader--derive))
             ((assq req (etaf-ui-theme-families))
              (etaf-ui-dual-theme-palette
               :family req :derive #'etaf-manual-reader--derive))
             (t
              (signal 'etaf-manual-error
                      (list (format "Unknown manual reader theme: %S" theme)))))))
    (cl-loop for (k v) on p by #'cddr collect (cons k v))))

(defun etaf-manual-reader-theme-tokens (theme)
  "Return the ETAF UI token plist for THEME."
  (let* ((pal (etaf-manual-reader-palette theme))
         (g (lambda (k) (cdr (assq k pal)))))
    (etaf-ui-host-theme-tokens
     :palette pal
     :overrides (list :ink (funcall g :ink)
                      :paper (funcall g :bg)
                      :panel (funcall g :panel)
                      :line (funcall g :border)
                      :muted (funcall g :muted)
                      :accent (funcall g :accent)
                      :accent-soft (funcall g :accent-soft)
                      :ui-disabled-fg (funcall g :muted)
                      :ui-button-ghost-hover-bg (funcall g :panel2)
                      :ui-progress-value (funcall g :accent)))))

(provide 'etaf-manual-reader-theme)
;;; etaf-manual-reader-theme.el ends here
