;;; etaf-video-player-theme.el --- Unified dual-theme adapter for video player -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)

(defgroup etaf-video-player nil
  "Native video player built with ETAF and Ebox."
  :group 'multimedia)

(defun etaf-video-player--derive (p)
  "Derive video-player stage roles (`:stage', `:accent-text') from palette P."
  (let ((bg (plist-get p :surface-0))
        (acc (plist-get p :accent))
        (dark-p (plist-get p :dark-p)))
    (list :stage (if dark-p
                     (etaf-ui-color-mix bg "#000000" 0.48)
                   (plist-get p :sidebar))
          :accent-text (etaf-ui-color-legible
                        (if dark-p "#8BB4FF" acc) bg 4.5))))

(etaf-ui-define-app-theme etaf-video-player
  :default '(:family cinema :appearance dark)
  :group 'etaf-video-player
  :title "视频播放器"
  :derive #'etaf-video-player--derive)

(defun etaf-video-player--palette (&optional mode)
  "Return resolved dual-theme palette plist for MODE or `etaf-video-player-theme'."
  (etaf-ui-dual-theme-palette
   :app 'etaf-video-player
   :appearance (and (memq mode '(dark light auto)) mode)))

(defun etaf-video-player-color (key &optional mode)
  "Return the palette color named KEY for MODE."
  (unless mode (ignore-errors (etaf-theme-defaults)))
  (or (and (keywordp key) (plist-get (etaf-video-player--palette mode) key))
      (error "Unknown etaf-video-player color: %S" key)))

(defun etaf-video-player-theme-defaults (&optional mode)
  "Return the ETAF UI token plist for MODE."
  (let ((p (etaf-video-player--palette mode)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-shell-bg (plist-get p :bg)
                      :ui-window-title-bg (plist-get p :panel2)
                      :ui-disabled-bg (plist-get p :panel3)))))

(provide 'etaf-video-player-theme)
;;; etaf-video-player-theme.el ends here
