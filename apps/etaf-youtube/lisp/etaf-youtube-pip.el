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
(require 'etaf-shell)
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
  "Save final PiP progress and clear MODEL's active PiP state."
  (when-let* ((st (etaf-youtube--video-state (plist-get model :pip-handle)))
              (pos (plist-get st :position)))
    (when (and (numberp pos) (> pos 0.0))
      (etaf-youtube--set model :live-position (float pos))
      (etaf-youtube--record-resume model t pos)))
  (etaf-youtube--write model :pip-active nil))

(defun etaf-youtube--pip-close (model &optional restore-focus)
  "Close YouTube's floating Picture-in-Picture window cleanly."
  (if (etaf-pip-active-p etaf-youtube--pip-id)
      (etaf-pip-close etaf-youtube--pip-id restore-focus)
    (when (etaf-youtube--read model :pip-active)
      (etaf-youtube--pip-on-close model))))

(defun etaf-youtube--pip-return (model)
  "Close YouTube PiP and seamlessly resume playback inside `*YouTube*' Watch."
  (let* ((fr (etaf-pip-frame etaf-youtube--pip-id))
         (parent (and fr (frame-live-p fr) (frame-parent fr)))
         (st (etaf-youtube--video-state (plist-get model :pip-handle)))
         (pos (float (or (and st (plist-get st :position))
                         (plist-get model :live-position)
                         0.0)))
         (buf (plist-get model :buffer)))
    (etaf-youtube--pip-close model t)
    (when-let* ((media (etaf-youtube--read model :media)))
      (etaf-youtube--set model :live-position pos)
      (etaf-youtube--set model :loading-reason 'first-frame)
      (etaf-batch
        (etaf-youtube--write model :has-frame nil)
        (etaf-youtube--write model :buffering t)
        (etaf-youtube--write model :media
                             (plist-put (copy-sequence media) :start-offset pos))
        (etaf-youtube--write model :pip-active nil))
      (let* ((video (etaf-youtube--read model :video))
             (vid (or (plist-get video :id) (plist-get media :id))))
        (when (and vid (not (eq (plist-get (etaf-youtube--read model :route) :view) 'watch)))
          (etaf-youtube--write model :route (list :view 'watch :args (list :id vid)))))
      (etaf-youtube--start-player-timer model))
    (when (and parent (frame-live-p parent)
               (plist-get (etaf-display-capabilities) :graphic))
      (select-frame-set-input-focus parent))
    (when (and buf (buffer-live-p buf))
      (switch-to-buffer buf))))

(defun etaf-youtube--pip-canvas-fit (media cols rows cw lh)
  "Fit MEDIA aspect inside COLS by ROWS via `etaf-media-watch-fit-canvas'."
  (etaf-media-watch-fit-canvas media cols rows cw lh))

(defun etaf-youtube--pip-keys (model vol on-toggle on-prev on-next)
  "Build PiP key binding table for MODEL."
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
           (list "j" (lambda () (etaf-youtube-seek-by model -10)) "快退 10 秒")
           (list "l" (lambda () (etaf-youtube-seek-by model 10)) "快进 10 秒")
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

(etaf-define-component etaf-youtube--pip-stage
    (&key model media-src cols vrows canvas err-text mode on-toggle)
  "Adaptive PiP video stage preserving stable `etaf-video' mount path."
  :render
  (let* ((vpad-top (max 0 (/ (- vrows (cdr canvas)) 2)))
         (vpad-bot (max 0 (- vrows (cdr canvas) vpad-top))))
    (etaf-view
     (column :width 'stretch :height (list 'lh vrows) :item-gap '(lh 0)
             :tab-index -1 :background-color (etaf-youtube-color :scrim mode)
             :overflow 'hidden
             :border-top (etaf-youtube--watch-border (etaf-youtube-color :line mode))
             :on-press on-toggle
       (box :if (and (not err-text) media-src (> vpad-top 0))
            :width 'stretch :height (list 'lh vpad-top)
            :background-color (etaf-youtube-color :scrim mode))
       (flex :width 'stretch
             :height (list 'lh (if (and (not err-text) media-src) (cdr canvas) vrows))
             :align-items 'center :justify-content 'center
             :background-color (if err-text
                                   (etaf-youtube-color :panel2 mode)
                                 (etaf-youtube-color :scrim mode))
             :overflow 'hidden
         (column :if err-text
                 :width (list 'ch (max 16 (- cols 6)))
                 :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
                 :background-color (etaf-youtube-color :danger-bg mode)
                 :border (etaf-youtube--watch-border (etaf-youtube-color :danger mode))
           (text :color (etaf-youtube-color :danger mode) :font-weight 'bold
             (expr (etaf-youtube--watch-truncate
                    (format "播放异常：%s" err-text) (max 10 (- cols 10)))))
           (etaf-button :label "刷新重试" :variant 'primary
                        :on-press (lambda () (etaf-youtube--failover-stream model))))
         (box :if (and (not err-text) (null media-src))
              :padding '((lh 0) (ch 1)) :color (etaf-youtube-color :muted mode)
           (text "··· 正在解析视频流…"))
         (etaf-video :if (and (not err-text) media-src)
                     :src media-src :columns (car canvas) :rows (cdr canvas)
                     :handle (plist-get model :pip-handle)
                     :audio (plist-get model :audio-on)
                     :volume (plist-get model :volume)
                     :speed (plist-get model :speed)
                     :autoplay t))
       (box :if (and (not err-text) media-src (> vpad-bot 0))
            :width 'stretch :height (list 'lh vpad-bot)
            :background-color (etaf-youtube-color :scrim mode))))))

(etaf-define-component etaf-youtube--pip-view (&key model)
  "Adaptive floating Picture-in-Picture player for YouTube."
  :render
  (let* ((mode (or (etaf-value (plist-get model :theme-mode)) etaf-youtube-theme))
         (bounds (or (etaf-pip-bounds etaf-youtube--pip-id)
                     '(:width-px 464 :height-px 288 :cols 58 :rows 18 :cell-w 8 :cell-h 16)))
         (px-w (plist-get bounds :width-px))
         (cols (plist-get bounds :cols))
         (rows (plist-get bounds :rows))
         (cw (plist-get bounds :cell-w))
         (lh (plist-get bounds :cell-h))
         (hpad-cols (if (< cols 52) 1 2))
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
         (canvas (etaf-youtube--pip-canvas-fit media cols vrows cw lh))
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
       (etaf-youtube--pip-stage
        :model model :media-src media-src :cols cols :vrows vrows
        :canvas canvas :err-text err-text :mode mode :on-toggle on-toggle)
       (box :if show-cc :width 'stretch :height '(lh 1)
            :padding (list '(lh 0) (list 'ch hpad-cols)) :text-align 'center
            :overflow 'hidden :wrap-mode 'none
            :background-color "#080A0F" :color "#F4F6FA"
         (text :ref etaf-youtube--pip-subtitle-ref
               :id (symbol-name etaf-youtube--pip-subtitle-ref)
           (expr (if (string-empty-p sub-str) "" (concat "CC  " sub-str)))))
       (etaf-youtube--cinema-deck
        :px-w px-w :cols cols :rows rows :cw cw :mode mode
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
  "Toggle an adaptive floating Picture-in-Picture window for MODEL."
  (if (etaf-pip-active-p etaf-youtube--pip-id)
      (progn
        (etaf-youtube--pip-close model t)
        (etaf-youtube--note model "已关闭画中画窗口" 'info))
    (cond
     ((not (plist-get (etaf-display-capabilities) :child-frame))
      (etaf-youtube--note model "终端模式不支持悬浮画中画窗口" 'info))
     ((not (or (etaf-youtube-media-src model) (etaf-youtube--read model :video)))
      (etaf-youtube--note model "请先打开一个视频再开启画中画" 'info))
     (t
      (let* ((pos (float (or (plist-get model :live-position)
                             (etaf-youtube--read model :position) 0.0)))
             (media (etaf-youtube--read model :media))
             (buf (plist-get model :buffer)))
        (etaf-youtube-exit-fullscreen model)
        (etaf-youtube--bg-audio-stop model)
        (etaf-youtube--set model :loading-reason 'first-frame)
        (etaf-batch
          (etaf-youtube--write model :audio-only nil)
          (etaf-youtube--write model :has-frame nil)
          (etaf-youtube--write model :buffering t)
          (etaf-youtube--write model :pip-cc (and (etaf-youtube--read model :captions-on) t))
          (when media
            (etaf-youtube--write model :media
                                 (plist-put (copy-sequence media) :start-offset pos)))
          (etaf-youtube--write model :pip-active t))
        (when-let* ((rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
          (etaf-youtube--runtime-flush rt))
        (etaf-pip-open
         etaf-youtube--pip-id
         (etaf-view (etaf-youtube--pip-view :model model))
         :title (lambda ()
                  (or (plist-get (etaf-youtube--read model :video) :title)
                      (plist-get (etaf-youtube--read model :media) :title)
                      "YouTube 画中画"))
         :size (or (plist-get model :pip-size) 'medium)
         :corner (or (plist-get model :pip-corner) 'bottom-right)
         :theme (lambda () (etaf-youtube--pip-theme-colors model))
         :on-return (lambda () (etaf-youtube--pip-return model))
         :on-close (lambda () (etaf-youtube--pip-on-close model))
         :on-size-change (lambda (sz) (etaf-youtube--set model :pip-size sz))
         :on-corner-change (lambda (cr) (etaf-youtube--set model :pip-corner cr)))
        (etaf-youtube--start-player-timer model)
        (etaf-youtube--note
         model "画中画已开启（拖标题栏移动 · 拖边框自由缩放 · ↩ 主）" 'info))))))

(provide 'etaf-youtube-pip)
;;; etaf-youtube-pip.el ends here
