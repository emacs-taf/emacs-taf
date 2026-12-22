;;; etaf-bili-theme.el --- Unified dual-theme adapter for etaf-bili -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-bili nil
  "Bilibili client built with ETAF and Ebox."
  :group 'applications)

(defun etaf-bili--derive (p)
  "Derive Bilibili domain tokens (`:gold') from palette P."
  (list :gold (plist-get p :warn)))

(etaf-ui-define-app-theme etaf-bili
  :default 'bili
  :group 'etaf-bili
  :title "哔哩哔哩"
  :derive #'etaf-bili--derive)

(defconst etaf-bili--theme-modes
  '((dark . "暗") (light . "亮"))
  "Host switch modes.")

(defun etaf-bili--initial-mode ()
  "Return initial `light' or `dark' surface mode for `etaf-bili'."
  (if (plist-get (etaf-ui-dual-theme-palette :app 'etaf-bili) :dark-p)
      'dark
    'light))

(defvar etaf-bili--theme-mode-ref (etaf-ref (etaf-bili--initial-mode))
  "Live appearance ref.")

(defun etaf-bili--palette (&optional mode)
  "Return the resolved dual-theme palette plist for MODE or live mode."
  (let* ((cell (etaf-value etaf-bili--theme-mode-ref))
         (req (or mode
                  (and (memq cell '(dark light)) cell)
                  (and (memq etaf-bili-theme '(dark light)) etaf-bili-theme))))
    (etaf-ui-dual-theme-palette
     :app 'etaf-bili
     :appearance (and (memq req '(dark light auto)) req))))

(defun etaf-bili-color (key &optional mode)
  "Return the palette color named KEY for MODE."
  (or (and (keywordp key) (plist-get (etaf-bili--palette mode) key))
      (error "Unknown etaf-bili color: %S" key)))

(defun etaf-bili-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (let* ((p (etaf-bili--palette mode))
         (p2 (plist-get p :panel2))
         (p3 (plist-get p :panel3))
         (ink (plist-get p :ink)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ink ink
                      :paper (plist-get p :bg)
                      :panel (plist-get p :surface)
                      :line (plist-get p :line)
                      :muted (plist-get p :muted)
                      :accent (plist-get p :accent)
                      :accent-soft (plist-get p :accent-soft)
                      :ui-disabled-bg p3
                      :ui-search-bg p2
                      :ui-search-fg ink
                      :ui-shell-bg p2
                      :ui-window-title-bg p2))))

(provide 'etaf-bili-theme)
;;; etaf-bili-theme.el ends here
