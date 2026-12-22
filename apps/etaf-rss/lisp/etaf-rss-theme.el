;;; etaf-rss-theme.el --- Unified dual-theme adapter for etaf-rss -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-rss-error "RSS reader error")
(defgroup etaf-rss nil
  "RSS reader built with ETAF and Ebox."
  :group 'applications)

(defun etaf-rss--derive (p)
  "Derive RSS domain tokens (`:gold', `:unread', `:read', `:feed', `:time')."
  (let* ((bg (plist-get p :surface-0))
         (ink (plist-get p :ink-1))
         (info (plist-get p :info))
         (dark-p (plist-get p :dark-p)))
    (list :gold (plist-get p :warn)
          :unread ink
          :read (plist-get p :ink-2)
          :feed info
          :quote (etaf-ui-color-legible
                  (etaf-ui-color-mix info ink (if dark-p 0.28 0.18))
                  bg 4.5)
          :time (plist-get p :ink-3))))

(etaf-ui-define-app-theme etaf-rss
  :default 'amber
  :group 'etaf-rss
  :title "RSS 阅读"
  :derive #'etaf-rss--derive)

(defconst etaf-rss--surface-modes
  '((light . "亮") (dark . "暗"))
  "Host switch modes.")

(defun etaf-rss--initial-mode ()
  "Return initial `light' or `dark' surface mode for `etaf-rss'."
  (if (plist-get (etaf-ui-dual-theme-palette :app 'etaf-rss) :dark-p)
      'dark
    'light))

(defvar etaf-rss--theme-mode (etaf-ref (etaf-rss--initial-mode))
  "Live appearance of the reader.")

(defun etaf-rss--palette (&optional mode)
  "Return the resolved dual-theme palette plist for MODE or live mode."
  (let* ((cell (etaf-value etaf-rss--theme-mode))
         (req (or mode
                  (and (memq cell '(dark light)) cell)
                  (and (memq etaf-rss-theme '(dark light)) etaf-rss-theme))))
    (etaf-ui-dual-theme-palette
     :app 'etaf-rss
     :appearance (and (memq req '(dark light auto)) req))))

(defun etaf-rss-color (key &optional mode)
  "Return palette color named KEY, signaling `etaf-rss-error' if unknown."
  (or (and (keywordp key) (plist-get (etaf-rss--palette mode) key))
      (signal 'etaf-rss-error (list (format "Unknown color: %S" key)))))

(defun etaf-rss-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (etaf-ui-host-theme-tokens :palette (etaf-rss--palette mode)))

(provide 'etaf-rss-theme)
;;; etaf-rss-theme.el ends here
