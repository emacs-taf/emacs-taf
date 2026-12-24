;;; etaf-rss-theme.el --- Unified dual-theme adapter for etaf-rss -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-rss-error "RSS reader error")
(defgroup etaf-rss nil
  "RSS reader built with ETAF and Ebox."
  :group 'applications)

(defconst etaf-rss--surface-modes
  '((light . "亮") (dark . "暗"))
  "Host switch modes.")

(defvar etaf-rss--theme-mode nil
  "Live appearance of the reader.")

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
          :quote (etaf-color-legible
                  (etaf-color-mix info ink (if dark-p 0.28 0.18))
                  bg 4.5)
          :time (plist-get p :ink-3))))

(etaf-define-app-theme etaf-rss
  :default 'amber
  :group 'etaf-rss
  :title "RSS 阅读"
  :generate-helpers t
  :error-symbol 'etaf-rss-error
  :mode-var 'etaf-rss--theme-mode
  :derive #'etaf-rss--derive)

(unless etaf-rss--theme-mode
  (setq etaf-rss--theme-mode
        (etaf-ref (if (plist-get (etaf-rss-palette) :dark-p) 'dark 'light))))

(provide 'etaf-rss-theme)
;;; etaf-rss-theme.el ends here
