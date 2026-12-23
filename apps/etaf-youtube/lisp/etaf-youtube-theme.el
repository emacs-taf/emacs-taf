;;; etaf-youtube-theme.el --- Unified dual-theme adapter for etaf-youtube -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(define-error 'etaf-youtube-error "YouTube application error")
(defgroup etaf-youtube nil
  "Native YouTube client built with ETAF and Ebox."
  :group 'applications)

(unless (assq 'youtube etaf-ui-custom-themes)
  (etaf-ui-register-theme
   'youtube
   :label "YouTube Cinema (Studio / Theater)"
   :light-label "Studio"
   :dark-label "Theater"
   :light '(:bg "#F2F3F7" :fg "#11141B"
            :sidebar "#E8EBF1" :surface-1 "#FFFFFF" :surface-2 "#F7F8FB" :surface-3 "#E8EBF1"
            :sunken "#E8EBF1" :track "#E8EBF1"
            :ink-2 "#49505E" :ink-3 "#5F6777"
            :border "#D8DCE5" :border-subtle "#E3E6EE" :border-strong "#BFC6D4"
            :select "#FDEAEB" :hover "#E9ECF2"
            :accent "#C81B16" :accent-fg "#FFFFFF" :accent-soft "#FDEAEB"
            :ok "#1D7548" :ok-soft "#DFF2E7"
            :warn "#945D06" :warn-soft "#FAF0DA"
            :danger "#C22026" :danger-soft "#FCE7E8"
            :info "#0969DA" :info-soft "#DDF4FF"
            :violet "#6B3EC4" :violet-soft "#EDE5FC")
   :dark  '(:bg "#0B0C0F" :fg "#ECEFF4"
            :sidebar "#08090B" :surface-1 "#12141A" :surface-2 "#181B23" :surface-3 "#222632"
            :sunken "#08090B" :track "#222632"
            :ink-2 "#A3ABB8" :ink-3 "#828B9A"
            :border "#232834" :border-subtle "#1A1E27" :border-strong "#363D4E"
            :select "#2D181C" :hover "#161922"
            :accent "#FF5C5C" :accent-fg "#180606" :accent-soft "#31161A"
            :ok "#4CC38A" :ok-soft "#162F24"
            :warn "#F0A43C" :warn-soft "#332718"
            :danger "#FF6B72" :danger-soft "#381B1E"
            :info "#58A6FF" :info-soft "#162A42"
            :violet "#B494F8" :violet-soft "#27203C")))

(defun etaf-youtube--derive (p)
  "Derive YouTube domain roles (`:accent-strong', `:link', `:badge', `:scrim')."
  (let* ((acc (plist-get p :accent))
         (bg (plist-get p :surface-0))
         (ink (plist-get p :ink-1))
         (dark-p (plist-get p :dark-p)))
    (list :accent-strong (etaf-ui-color-mix acc (if dark-p "#000000" ink) 0.16)
          :link (plist-get p :info)
          :avatar-bg (if dark-p (plist-get p :surface-3) (plist-get p :ink-3))
          :badge (if dark-p (etaf-ui-color-mix bg "#000000" 0.25) ink)
          :badge-ink (if dark-p "#F4F6FA" "#FFFFFF")
          :scrim "#050608")))

(etaf-ui-define-app-theme etaf-youtube
  :default '(:family youtube :appearance dark)
  :group 'etaf-youtube
  :title "YouTube"
  :derive #'etaf-youtube--derive)

(defconst etaf-youtube--surface-modes
  '((light . "亮") (dark . "暗"))
  "Host switch modes.")

(defun etaf-youtube-colors (mode)
  "Return MODE's resolved dual-theme palette as a detached plist."
  (copy-sequence
   (etaf-ui-dual-theme-palette
    :app 'etaf-youtube
    :appearance (and (memq mode '(dark light auto)) mode))))

(defun etaf-youtube-color (key &optional mode)
  "Return palette color named KEY, signaling `etaf-youtube-error' if unknown."
  (or (and (keywordp key) (plist-get (etaf-youtube-colors mode) key))
      (signal 'etaf-youtube-error (list (format "Unknown color: %S" key)))))

(defun etaf-youtube-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (let* ((p (etaf-youtube-colors mode))
         (p2 (plist-get p :panel2))
         (ink (plist-get p :ink))
         (hover (plist-get p :hover)))
    (etaf-ui-host-theme-tokens
     :palette (plist-put (copy-sequence p) :surface-1 p2)
     :overrides (list :ink ink
                      :paper (plist-get p :bg)
                      :panel p2
                      :line (plist-get p :line)
                      :muted (plist-get p :muted)
                      :accent (plist-get p :accent)
                      :accent-soft (plist-get p :accent-soft)
                      :ui-button-secondary-fg ink
                      :ui-button-secondary-bg p2
                      :ui-button-secondary-hover-bg hover
                      :ui-button-ghost-fg ink
                      :ui-button-ghost-hover-bg hover
                      :ui-search-bg p2
                      :ui-search-fg ink))))

(provide 'etaf-youtube-theme)
;;; etaf-youtube-theme.el ends here
