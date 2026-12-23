;;; etaf-ncm-theme.el --- Unified dual-theme adapter for etaf-ncm -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-ncm nil
  "NetEase Cloud Music player built with ETAF and Ebox."
  :group 'applications)

(unless (assq 'ncm etaf-ui-custom-themes)
  (etaf-ui-register-theme
   'ncm
   :label "NetEase Crimson (Day / Night)"
   :light-label "Crimson Day"
   :dark-label "Crimson Night"
   :light '(:bg "#FFFFFF" :fg "#1B1F24"
            :sidebar "#F3F4F7" :surface-1 "#F6F7F9" :surface-2 "#EFF1F4" :surface-3 "#E4E7EB"
            :sunken "#F3F4F7" :track "#E4E7EB"
            :ink-2 "#4E5560" :ink-3 "#666E7A"
            :border "#DCE0E6" :border-subtle "#E7EAEE" :border-strong "#C5CBD4"
            :select "#FBE9EA" :hover "#F1F3F6"
            :accent "#C81E24" :accent-fg "#FFFFFF" :accent-soft "#FBE9EA"
            :ok "#1F7848" :ok-soft "#E0F3E8"
            :warn "#9E6408" :warn-soft "#FBF0DA"
            :danger "#C0292B" :danger-soft "#FCE7E7"
            :info "#1B68A1" :info-soft "#E1EFFA"
            :violet "#7042C9" :violet-soft "#EEE6FC")
   :dark  '(:bg "#121315" :fg "#E9ECF1"
            :sidebar "#0D0E10" :surface-1 "#202225" :surface-2 "#25272B" :surface-3 "#2B2E33"
            :sunken "#0D0E10" :track "#2B2E33"
            :ink-2 "#A4ABB6" :ink-3 "#858C97"
            :border "#2F3238" :border-subtle "#24272C" :border-strong "#434850"
            :select "#2E1C1F" :hover "#1E2024"
            :accent "#EC4141" :accent-fg "#0F0607" :accent-soft "#2A1619"
            :ok "#4FB477" :ok-soft "#1A3325"
            :warn "#E8B45C" :warn-soft "#362C1B"
            :danger "#FF7A7A" :danger-soft "#3B2023"
            :info "#6FB4E8" :info-soft "#1C2E3D"
            :violet "#B594F6" :violet-soft "#2B233D")))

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
