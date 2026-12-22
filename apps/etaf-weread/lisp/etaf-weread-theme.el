;;; etaf-weread-theme.el --- Unified dual-theme adapter for etaf-weread -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-weread-error "WeChat Reading reader error")
(defgroup etaf-weread nil
  "WeChat Reading client built with ETAF and Ebox."
  :group 'applications)

(defun etaf-weread--derive (p)
  "Derive WeRead domain roles (`:gold', `:selected', `:meter', `:cover', `:quote')."
  (let ((acc (plist-get p :accent))
        (bg (plist-get p :surface-0))
        (ink (plist-get p :ink-1))
        (dark-p (plist-get p :dark-p)))
    (list :gold (plist-get p :warn)
          :selected (plist-get p :surface-2)
          :meter acc
          :cover (plist-get p :surface-3)
          :quote (etaf-ui-color-legible
                  (etaf-ui-color-mix acc ink (if dark-p 0.30 0.20))
                  bg 4.5))))

(etaf-ui-define-app-theme etaf-weread
  :default 'bookshop
  :group 'etaf-weread
  :title "微信读书"
  :derive #'etaf-weread--derive)

(defvar etaf-weread--theme-mode (etaf-ref 'auto)
  "Live appearance of the reader.")

(defconst etaf-weread--surface-modes
  '((light . "亮") (auto . "随") (dark . "暗"))
  "Host switch modes.")

(defun etaf-weread--palette (&optional mode)
  "Return resolved dual-theme palette plist for MODE or live reader state."
  (let* ((m (or mode (etaf-value etaf-weread--theme-mode) etaf-weread-theme))
         (m (if (eq m 'auto) (etaf-appearance) m)))
    (cond
     ((eq m 'sepia)
      (etaf-ui-dual-theme-palette
       :family 'paper :appearance 'light :derive #'etaf-weread--derive))
     ((memq m '(dark light))
      (etaf-ui-dual-theme-palette :app 'etaf-weread :appearance m))
     (t
      (etaf-ui-dual-theme-palette :app 'etaf-weread)))))

(defun etaf-weread-color (key &optional mode)
  "Return palette color named KEY, signaling `etaf-weread-error' if unknown."
  (or (and (keywordp key) (plist-get (etaf-weread--palette mode) key))
      (signal 'etaf-weread-error (list (format "Unknown color: %S" key)))))

(defun etaf-weread-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (etaf-ui-host-theme-tokens :palette (etaf-weread--palette mode)))

(provide 'etaf-weread-theme)
;;; etaf-weread-theme.el ends here
