;;; etaf-ncm-theme.el --- Unified dual-theme adapter for etaf-ncm -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-ncm nil
  "NetEase Cloud Music player built with ETAF and Ebox."
  :group 'applications)

(defun etaf-ncm--derive (p)
  "Derive NCM domain roles (`:gold', `:playing', `:selected', `:meter', `:cover')."
  (let ((acc (plist-get p :accent)))
    (list :gold (plist-get p :warn)
          :playing acc
          :selected (plist-get p :surface-2)
          :meter acc
          :cover (plist-get p :surface-3))))

(etaf-ui-define-app-theme etaf-ncm
  :default 'ncm
  :group 'etaf-ncm
  :title "网易云音乐"
  :derive #'etaf-ncm--derive)

(defvar etaf-ncm--theme-mode (etaf-ref 'auto)
  "Live appearance of the player.")

(defconst etaf-ncm--theme-modes
  '((light . "亮") (auto . "随") (dark . "暗"))
  "Host switch modes.")

(defun etaf-ncm--effective-mode (&optional mode)
  "Return `light' or `dark' for MODE, player's mode or host appearance."
  (let* ((m (or mode (etaf-value etaf-ncm--theme-mode)))
         (m (if (memq m '(dark light)) m (etaf-appearance))))
    (if (eq m 'light) 'light 'dark)))

(defun etaf-ncm--palette (&optional mode)
  "Return resolved dual-theme palette plist for MODE."
  (etaf-ui-dual-theme-palette
   :app 'etaf-ncm
   :appearance (etaf-ncm--effective-mode mode)))

(defun etaf-ncm-color (key &optional mode)
  "Return palette color named KEY, signaling `etaf-ncm-error' if unknown."
  (or (and (keywordp key) (plist-get (etaf-ncm--palette mode) key))
      (signal 'etaf-ncm-error (list (format "Unknown color: %S" key)))))

(defun etaf-ncm-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (etaf-ui-host-theme-tokens :palette (etaf-ncm--palette mode)))

(provide 'etaf-ncm-theme)
;;; etaf-ncm-theme.el ends here
