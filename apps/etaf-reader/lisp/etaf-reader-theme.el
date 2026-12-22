;;; etaf-reader-theme.el --- Unified dual-theme adapter for etaf-reader -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-reader-error "ETAF reader error")
(defgroup etaf-reader nil
  "Local ebook reader built with ETAF and Ebox."
  :group 'applications)

(defconst etaf-reader--surface-modes
  '((light . "亮") (dark . "暗") (sepia . "纸"))
  "Host switch modes.")

(defconst etaf-reader--annotation-colors
  '(red orange yellow green blue purple)
  "Toolbar annotation keys.")

(defun etaf-reader-annotation-color-keys ()
  "Return toolbar annotation color keys."
  (copy-sequence etaf-reader--annotation-colors))

(defun etaf-reader--derive (p)
  "Derive ebook shelf, plank and 6 annotation colors from palette P."
  (let* ((bg (plist-get p :surface-0))
         (s1 (plist-get p :surface-1))
         (s2 (plist-get p :surface-2))
         (s3 (plist-get p :surface-3))
         (ink (plist-get p :ink-1))
         (acc (plist-get p :accent))
         (asoft (plist-get p :accent-soft))
         (ok (plist-get p :ok))
         (ok-soft (plist-get p :ok-soft))
         (warn (plist-get p :warn))
         (warn-soft (plist-get p :warn-soft))
         (danger (plist-get p :danger))
         (danger-soft (plist-get p :danger-soft))
         (vio (plist-get p :violet))
         (vio-soft (plist-get p :violet-soft))
         (dark-p (plist-get p :dark-p))
         (orange (etaf-ui-color-legible
                  (etaf-ui-color-mix warn danger 0.36) bg 4.5))
         (orange-soft (etaf-ui-color-mix bg orange (if dark-p 0.22 0.13))))
    (list :subtle s2
          :raised s1
          :pressed (plist-get p :border-subtle)
          :line (plist-get p :border-subtle)
          :faint (plist-get p :border-strong)
          :cover s2
          :sel (or (plist-get p :select) asoft)
          :accent-text acc
          :quote acc
          :plank-face (if dark-p s2 s3)
          :plank-top (if dark-p s3 s1)
          :plank-edge (if dark-p (plist-get p :sidebar)
                        (etaf-ui-color-mix s3 ink 0.14))
          :gold warn
          :red danger
          :red-soft danger-soft
          :orange orange
          :orange-soft orange-soft
          :yellow warn
          :yellow-soft warn-soft
          :green ok
          :green-soft ok-soft
          :blue acc
          :blue-soft asoft
          :purple vio
          :purple-soft vio-soft)))

(etaf-ui-define-app-theme etaf-reader
  :default 'bookshop
  :group 'etaf-reader
  :title "电子书阅读器"
  :derive #'etaf-reader--derive)

(defun etaf-reader-initial-mode ()
  "Return initial surface mode (`light', `dark' or `sepia') for `etaf-reader'."
  (let ((ap (cdr (etaf-ui-app-theme-spec 'etaf-reader))))
    (cond ((eq etaf-reader-theme 'sepia) 'sepia)
          ((memq ap '(light dark sepia)) ap)
          ((plist-get (etaf-ui-dual-theme-palette :app 'etaf-reader) :dark-p)
           'dark)
          (t 'light))))

(defconst etaf-reader--sepia-palette
  (let ((p (etaf-ui-host-theme-palette
            :mode 'light :curated t :aliases t
            :bg "#f6efdf" :fg "#3b3225" :surface-1 "#fbf6ea"
            :surface-2 "#f0e7d3" :surface-3 "#e8dcc3" :track "#f0e7d3"
            :accent "#8a6a2f" :accent-fg "#FFFFFF" :accent-soft "#ece0c6"
            :select "#e2d2ae" :ok "#2E7D5B" :ok-soft "#dfe8d4"
            :warn "#8a6a2f" :warn-soft "#e9db9f"
            :danger "#b0453a" :danger-soft "#f0dcd4" :danger-border "#b0453a")))
    (let ((enriched (append (list :violet "#6e5590" :violet-soft "#e7dff0"
                                  :sidebar "#f0e7d3")
                            p)))
      (append (list :cover "#efe4cd" :quote "#7a6440"
                    :plank-face "#e8dcc3" :plank-top "#fbf6ea"
                    :plank-edge "#d6c6a4")
              (etaf-reader--derive enriched)
              enriched)))
  "Warm bookshop sepia sub-palette for `etaf-reader'.")

(defun etaf-reader--palette (&optional mode)
  "Return resolved palette plist for MODE and `etaf-reader-theme'."
  (let ((req (or mode etaf-reader-theme)))
    (cond
     ((eq req 'sepia)
      (if (memq (car (etaf-ui-app-theme-spec 'etaf-reader)) '(bookshop))
          etaf-reader--sepia-palette
        (etaf-ui-dual-theme-palette
         :family 'paper :appearance 'light :derive #'etaf-reader--derive)))
     ((memq req '(dark light auto))
      (etaf-ui-dual-theme-palette :app 'etaf-reader :appearance req))
     (t
      (etaf-ui-dual-theme-palette :app 'etaf-reader)))))

(defun etaf-reader-color (key &optional mode)
  "Return palette color named KEY, signaling `etaf-reader-error' if unknown."
  (or (and (keywordp key) (plist-get (etaf-reader--palette mode) key))
      (signal 'etaf-reader-error (list (format "Unknown color: %S" key)))))

(defun etaf-reader-format-colors (format &optional mode)
  "Return `(INK . FILL)' for ebook FORMAT under MODE."
  (let ((p (etaf-reader--palette mode))
        (fmt (intern (downcase (or format "")))))
    (pcase fmt
      ('epub (cons (plist-get p :green) (plist-get p :green-soft)))
      ('pdf  (cons (plist-get p :red) (plist-get p :red-soft)))
      ('mobi (cons (plist-get p :orange) (plist-get p :orange-soft)))
      ('azw3 (cons (plist-get p :purple) (plist-get p :purple-soft)))
      (_     (cons (plist-get p :muted) (plist-get p :subtle))))))

(defun etaf-reader-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (let ((p (etaf-reader--palette mode)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-disabled-bg (plist-get p :panel2)
                      :ui-search-bg (plist-get p :subtle)
                      :ui-search-fg (plist-get p :ink)))))

(provide 'etaf-reader-theme)
;;; etaf-reader-theme.el ends here
