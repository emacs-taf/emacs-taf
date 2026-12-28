;;; etaf-video-player-theme.el --- Unified dual-theme adapter for video player -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)

(defgroup etaf-video-player nil
  "Native video player built with ETAF and Ebox."
  :group 'multimedia)

(defcustom etaf-video-player-seek-step 5
  "Default number of seconds moved by `etaf-video-player-forward' and `backward'."
  :type 'number
  :group 'etaf-video-player)

(defcustom etaf-video-player-seek-fine-step 1
  "Default number of seconds moved by fine seek commands (`M-j' and `M-l')."
  :type 'number
  :group 'etaf-video-player)

(defcustom etaf-video-player-seek-long-step 30
  "Default number of seconds moved by long seek commands (`C-b' and `C-f')."
  :type 'number
  :group 'etaf-video-player)

(defun etaf-video-player--derive (p)
  "Derive video-player stage roles (`:stage', `:accent-text') from palette P."
  (let ((bg (plist-get p :surface-0))
        (acc (plist-get p :accent))
        (dark-p (plist-get p :dark-p)))
    (list :stage (if dark-p
                     (etaf-color-mix bg "#000000" 0.48)
                   (plist-get p :sidebar))
          :accent-text (etaf-color-legible
                        (if dark-p "#8BB4FF" acc) bg 4.5))))

(defun etaf-video-player--token-overrides (p)
  "Derive ETAF UI theme token overrides from video-player palette P."
  (list :ui-shell-bg (plist-get p :bg)
        :ui-window-title-bg (plist-get p :panel2)
        :ui-disabled-bg (plist-get p :panel3)))

(etaf-define-app-theme etaf-video-player
  :default '(:family cinema :appearance dark)
  :group 'etaf-video-player
  :title "视频播放器"
  :derive #'etaf-video-player--derive
  :generate-helpers t
  :token-overrides #'etaf-video-player--token-overrides)

(provide 'etaf-video-player-theme)
;;; etaf-video-player-theme.el ends here
