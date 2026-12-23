;;; etaf-youtube-pip.el --- Floating Picture-in-Picture player for etaf-youtube -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Adaptive floating Picture-in-Picture (PiP) player built on `etaf-pip' and
;; `etaf-youtube--cinema-deck', plus its open/close/return lifecycle helpers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-state)
(require 'etaf-youtube-player)
(require 'etaf-youtube-model)
(require 'etaf-youtube-watch-side)

(defun etaf-youtube--pip-theme-colors (model)
  "Return `etaf-pip' theme color plist derived from MODEL's active palette."
  (let ((mode (or (etaf-youtube--read model :theme-mode) etaf-youtube-theme)))
    (list :bg (etaf-youtube-color :bg mode)
          :panel (etaf-youtube-color :panel2 mode)
          :chip (etaf-youtube-color :panel3 mode)
          :hover (etaf-youtube-color :hover mode)
          :ink (etaf-youtube-color :ink mode)
          :muted (etaf-youtube-color :muted mode)
          :accent (etaf-youtube-color :accent mode)
          :accent-soft (etaf-youtube-color :accent-soft mode)
          :border-inactive (if (eq mode 'light) "#CBD3E0" "#2D364A"))))

(defun etaf-youtube--pip-on-close (model)
  "Capture final PiP progress when `etaf-media-watch' closes PiP."
  (when-let* ((st (etaf-youtube--video-state (plist-get model :pip-handle)))
              (pos (plist-get st :position)))
    (when (and (numberp pos) (> pos 0.0))
      (etaf-youtube--set model :pip-return-pos (float pos))
      (etaf-youtube--set model :live-position (float pos))
      (etaf-youtube--record-resume model t pos))))

(defun etaf-youtube--pip-on-return (model)
  "Resume playback inside `*YouTube*' Watch after `etaf-media-watch' closes PiP."
  (let* ((pos (float (or (plist-get model :pip-return-pos)
                         (plist-get model :live-position)
                         0.0)))
         (buf (plist-get model :buffer)))
    (etaf-youtube--set model :pip-return-pos nil)
    (when-let* ((media (etaf-youtube--read model :media)))
      (etaf-youtube--set model :live-position pos)
      (etaf-youtube--set model :loading-reason 'first-frame)
      (etaf-batch
        (etaf-youtube--write model :has-frame nil)
        (etaf-youtube--write model :buffering t)
        (etaf-youtube--write model :media
                             (plist-put (copy-sequence media) :start-offset pos)))
      (let* ((video (etaf-youtube--read model :video))
             (vid (or (plist-get video :id) (plist-get media :id))))
        (when (and vid (not (eq (plist-get (etaf-youtube--read model :route) :view) 'watch)))
          (etaf-youtube--write model :route (list :view 'watch :args (list :id vid)))))
      (etaf-youtube--configure-watch model))
    (when (and buf (buffer-live-p buf))
      (switch-to-buffer buf))))

(defun etaf-youtube--pip-close (model &optional _restore-focus)
  "Close YouTube's floating PiP via `etaf-media-watch-toggle-pip'."
  (etaf-media-watch-toggle-pip (plist-get model :watch) 'close))

(defun etaf-youtube--pip-return (model)
  "Return from YouTube PiP to Watch via `etaf-media-watch-toggle-pip'."
  (etaf-media-watch-toggle-pip (plist-get model :watch) 'return))

(defun etaf-youtube--bind-pip-hooks (model)
  "Install PiP view/theme/lifecycle callbacks on MODEL for `etaf-media-watch'."
  (etaf-youtube--set model :pip-view-fn
                     (lambda (m _w) (etaf-view (etaf-youtube--pip-view :model m))))
  (etaf-youtube--set model :pip-theme-fn #'etaf-youtube--pip-theme-colors)
  (etaf-youtube--set model :on-pip-close #'etaf-youtube--pip-on-close)
  (etaf-youtube--set model :on-pip-return #'etaf-youtube--pip-on-return)
  model)

(defun etaf-youtube--pip-keys (model vol on-toggle on-prev on-next)
  "Build PiP key binding table via `etaf-media-watch-keys'."
  (etaf-media-watch-keys
   (plist-get model :watch)
   :on-prev on-prev :on-next on-next
   :on-cc (lambda ()
            (etaf-youtube--cycle-captions model)
            (etaf-youtube--write model :pip-cc
                                 (and (etaf-youtube--read model :captions-on) t)))
   :on-close (lambda () (etaf-youtube--pip-close model t))
   :extra (list
           (list "SPC" on-toggle "播停")
           (list "k" on-toggle "播停")
           (list "[" (lambda () (etaf-youtube-set-volume model (- vol 10))) "降低音量")
           (list "]" (lambda () (etaf-youtube-set-volume model (+ vol 10))) "提高音量")
           (list "m" (lambda () (etaf-youtube-toggle-mute model)) "静音")
           (list "+" (lambda () (etaf-youtube--step-speed model 1)) "加速")
           (list "=" (lambda () (etaf-youtube--step-speed model 1)) "加速")
           (list "-" (lambda () (etaf-youtube--step-speed model -1)) "减速")
           (list "." (lambda () (etaf-youtube--cycle-speed model)) "切换倍速")
           (list "s" (lambda () (etaf-pip-cycle-size etaf-youtube--pip-id)) "切换窗口大小")
           (list "p" (lambda () (etaf-pip-cycle-corner etaf-youtube--pip-id)) "换角停靠")
           (list "r" (lambda () (etaf-youtube--pip-return model)) "回主界面")
           (list "b" (lambda () (etaf-youtube--pip-return model)) "回主界面")
           (list "v" (lambda () (etaf-youtube--pip-close model t)) "关闭画中画"))))

(defun etaf-youtube--pip-overlay (model cols mode err-text media-src)
  "Return PiP stage overlay node when ERR-TEXT or missing MEDIA-SRC applies."
  (cond
   (err-text
    (etaf-view
     (column :width (list 'ch (max 16 (- cols 6)))
             :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
             :background-color (etaf-youtube-color :danger-bg mode)
             :border (etaf-youtube--watch-border (etaf-youtube-color :danger mode))
       (text :color (etaf-youtube-color :danger mode) :font-weight 'bold
         (expr (etaf-youtube--watch-truncate
                (format "播放异常：%s" err-text) (max 10 (- cols 10)))))
       (etaf-ui-button :label "刷新重试" :variant 'primary
                       :on-press (lambda () (etaf-youtube--failover-stream model))))))
   ((null media-src)
    (etaf-view
     (box :padding '((lh 0) (ch 1)) :color (etaf-youtube-color :muted mode)
       (text "··· 正在解析视频流…"))))))

(etaf-define-component etaf-youtube--pip-view (&key model)
  "Adaptive floating Picture-in-Picture player backed by `etaf-media-watch-*'."
  :render
  (let* ((watch (plist-get model :watch))
         (mode (or (etaf-value (plist-get model :theme-mode)) etaf-youtube-theme))
         (bounds (or (etaf-pip-bounds etaf-youtube--pip-id)
                     '(:width-px 464 :height-px 288 :cols 58 :rows 18 :cell-w 8 :cell-h 16)))
         (px-w (plist-get bounds :width-px))
         (cols (plist-get bounds :cols))
         (rows (plist-get bounds :rows))
         (cw (plist-get bounds :cell-w))
         (lh (plist-get bounds :cell-h))
         (media (etaf-value (plist-get model :media)))
         (media-src (etaf-youtube-media-src model))
         (media-status (etaf-value (plist-get model :media-status)))
         (playing (etaf-value (plist-get model :playing)))
         (buffering (etaf-value (plist-get model :buffering)))
         (has-frame (etaf-value (plist-get model :has-frame)))
         (play-err (etaf-value (plist-get model :play-error)))
         (err-text (or play-err
                       (and (eq (plist-get media-status :state) 'error)
                            (or (plist-get media-status :message) "播放源解析失败"))))
         (loading-p (and (not err-text) (or (null media-src) (not has-frame) buffering)))
         (muted (etaf-value (plist-get model :muted)))
         (vol (or (etaf-value (plist-get model :volume)) 100))
         (spd (or (etaf-value (plist-get model :speed)) 1))
         (cap-on (and (etaf-value (plist-get model :captions-on)) t))
         (pip-cc (and (etaf-value (plist-get model :pip-cc)) t))
         (show-cc (and (or cap-on pip-cc) (>= rows 9)))
         (vrows (max 2 (- rows (if show-cc 1 0) (if (>= rows 8) 3 2))))
         (time-str (or (plist-get model :live-time-text) "00:00"))
         (dur-str (or (plist-get model :live-duration-text) "00:00"))
         (time-txt (cond (loading-p (if (< cols 44) "···" "··· 缓冲中"))
                         ((>= cols 52) (format "%s / %s" time-str dur-str))
                         ((>= cols 30) time-str)
                         (t "")))
         (sub-str (or (plist-get model :live-subtitle-text) ""))
         (on-toggle (lambda () (etaf-youtube-toggle-playback model)))
         (on-prev (lambda () (etaf-youtube--step-queue model -1)))
         (on-next (lambda () (etaf-youtube--step-queue model 1))))
    (etaf-view
     (column :width (list 'px px-w) :height (list 'lh rows)
             :item-gap '(lh 0) :overflow 'hidden
             :background-color (etaf-youtube-color :scrim mode)
             :color (etaf-youtube-color :ink mode)
             :keys (etaf-youtube--pip-keys model vol on-toggle on-prev on-next)
             :on-dismiss (lambda () (etaf-youtube--pip-close model t))
       (etaf-media-watch-stage
        :watch watch :src media-src
        :handle (plist-get model :pip-handle)
        :aspect (or media '(:width 16 :height 9))
        :stage-cols cols :stage-rows vrows :cw cw :lh lh
        :scrim-bg (etaf-youtube-color :scrim mode)
        :autoplay t :on-toggle on-toggle
        :overlay (etaf-youtube--pip-overlay model cols mode err-text media-src)
        :show-subtitle show-cc
        :subtitle-ref etaf-youtube--pip-subtitle-ref
        :subtitle-text (if (string-empty-p sub-str) "" (concat "CC  " sub-str)))
       (etaf-youtube--cinema-deck
        :watch watch :px-w px-w :cols cols :rows rows :cw cw :mode mode
        :playing playing :loading-p loading-p
        :muted muted :vol vol :spd spd :cc-on (or cap-on pip-cc)
        :progress-ref (plist-get model :progress-ref)
        :progress-fill-ref etaf-youtube--pip-progress-fill-ref
        :progress-id 'yt-pip-progress
        :time-ref etaf-youtube--pip-time-ref :time-text time-txt
        :on-seek (lambda (pct)
                   (let ((dur (max (or (plist-get model :live-duration) 0)
                                   (or (etaf-value (plist-get model :duration)) 0))))
                     (when (> dur 0)
                       (etaf-youtube-seek model (* dur (/ pct 100.0))))))
        :on-toggle on-toggle :on-prev on-prev :on-next on-next
        :on-toggle-mute (lambda () (etaf-youtube-toggle-mute model))
        :on-cycle-speed (lambda () (etaf-youtube--cycle-speed model))
        :on-toggle-cc (lambda ()
                        (etaf-youtube--cycle-captions model)
                        (etaf-youtube--write
                         model :pip-cc
                         (and (etaf-youtube--read model :captions-on) t))))))))

(defun etaf-youtube--toggle-pip (model)
  "Toggle floating Picture-in-Picture via `etaf-media-watch-toggle-pip'."
  (let ((watch (plist-get model :watch)))
    (if (etaf-pip-active-p etaf-youtube--pip-id)
        (progn
          (etaf-media-watch-toggle-pip watch 'close)
          (etaf-youtube--note model "已关闭画中画窗口" 'info))
      (cond
       ((not (plist-get (etaf-display-capabilities) :child-frame))
        (etaf-youtube--note model "终端模式不支持悬浮画中画窗口" 'info))
       ((not (or (etaf-youtube-media-src model) (etaf-youtube--read model :video)))
        (etaf-youtube--note model "请先打开一个视频再开启画中画" 'info))
       (t
        (let* ((pos (float (or (plist-get model :live-position)
                               (etaf-youtube--read model :position) 0.0)))
               (media (etaf-youtube--read model :media)))
          (etaf-youtube--bind-pip-hooks model)
          (etaf-youtube--configure-watch model)
          (etaf-youtube--bg-audio-stop model)
          (etaf-youtube--set model :loading-reason 'first-frame)
          (etaf-batch
            (etaf-youtube--write model :audio-only nil)
            (etaf-youtube--write model :has-frame nil)
            (etaf-youtube--write model :buffering t)
            (etaf-youtube--write model :pip-cc (and (etaf-youtube--read model :captions-on) t))
            (when media
              (etaf-youtube--write model :media
                                   (plist-put (copy-sequence media) :start-offset pos))))
          (etaf-media-watch-toggle-pip watch 'open)
          (etaf-youtube--note
           model "画中画已开启（拖标题栏移动 · 拖边框自由缩放 · ↩ 主）" 'info)))))))

(provide 'etaf-youtube-pip)
;;; etaf-youtube-pip.el ends here
