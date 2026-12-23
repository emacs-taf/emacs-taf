;;; etaf-youtube-watch.el --- Cinema Watch View for etaf-youtube -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Implements the Cinema Watch View:
;; - 3-row Watch Header and 1-row Pure Fullscreen Cinema Top Bar
;; - Responsive Theater column + 5-Tab Workbench (or Drawer in narrow/theater)
;; - Stable reactive mount path for `<etaf-video>' across Standard, Theater,
;;   and Fullscreen transitions
;; - De-boxed Studio transport deck and Quality/Engine selection dialog

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-state)
(require 'etaf-youtube-player)
(require 'etaf-youtube-model)
(require 'etaf-youtube-watch-side)
(require 'etaf-youtube-pip)

;;; ---------------------------------------------------------------------------
;;; Watch Header & Creator Strip
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube--watch-header
    (&key model compact mode theater height on-drawer)
  "Clean Watch header: Back, full title, queue badge, drawer, theme, theater."
  :render
  (let* ((video (etaf-value (plist-get model :video)))
         (media (etaf-value (plist-get model :media)))
         (title (or (plist-get video :title) (plist-get media :title) "正在加载视频…"))
         (queue (etaf-value (plist-get model :queue)))
         (qidx (etaf-value (plist-get model :queue-index)))
         (qbadge (when (and (> (length queue) 1) (integerp qidx))
                   (format "列表 %d / %d" (1+ qidx) (length queue))))
         (h (or height 3)))
    (etaf-view
     (flex :role 'banner :width 'stretch :height (list 'lh h) :align-items 'center
           :gap '((lh 0) (ch 2)) :padding '((lh 0) (ch 2))
           :background-color (etaf-youtube-color :panel2 mode)
           :border-bottom (etaf-youtube--watch-border (etaf-youtube-color :line mode))
       (etaf-youtube--watch-chip
        :ref 'yt-watch-back :mode mode :label "← 返回" :soft t
        :accent-color (etaf-youtube-color :ink mode)
        :help "返回列表 (b / Esc)"
        :on-press (lambda () (etaf-youtube-back model)))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden :wrap-mode 'none
         (text :color (etaf-youtube-color :ink mode) :font-weight 'bold
           (expr title)))
       (box :if qbadge :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
            :background-color (etaf-youtube-color :accent-soft mode)
            :color (etaf-youtube-color :accent mode)
         (text :font-weight 'bold (expr qbadge)))
       (etaf-youtube--watch-chip
        :if compact :ref 'yt-watch-drawer-btn :mode mode
        :label "侧栏 (i)" :soft t
        :accent-color (etaf-youtube-color :ink mode)
        :help "打开工作台抽屉 (i)" :on-press on-drawer)
       (etaf-youtube--watch-chip
        :ref 'yt-watch-theme :mode mode :label "明暗"
        :help "切换明暗外观 (T)"
        :on-press (lambda () (etaf-youtube-cycle-theme model)))
       (etaf-youtube--watch-chip
        :if (not compact) :ref 'yt-watch-theater :mode mode
        :label (if theater "侧栏" "宽屏") :active theater
        :help "切换宽屏纯净剧场 (W)"
        :on-press (lambda () (etaf-youtube-toggle-theater model)))
       (etaf-youtube--watch-chip
        :mode mode :label "?" :help "查看快捷键 (?)"
        :on-press #'etaf-help)))))

(etaf-define-component etaf-youtube--watch-creator-strip
    (&key model video mode height show-engage loading-p init-status)
  "Creator identity, status indicator, and engagement actions above the stage."
  :render
  (let* ((like-status (or (plist-get video :like_status) "INDIFFERENT"))
         (is-liked (equal like-status "LIKE"))
         (is-disliked (equal like-status "DISLIKE"))
         (is-sub (eq t (plist-get video :subscribed)))
         (channel-id (etaf-youtube--nonempty-string (plist-get video :channel_id)))
         (author (or (plist-get video :author) ""))
         (author-init (let ((tr (string-trim author)))
                        (if (string-empty-p tr) "?"
                          (upcase (substring tr 0 (min 2 (length tr)))))))
         (subs-text (or (plist-get video :subscribers) "")))
    (etaf-view
     (flex :width 'stretch :height (list 'lh (max 1 height)) :align-items 'center
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
           :background-color (etaf-youtube-color :surface mode)
           :border-bottom (etaf-youtube--watch-border (etaf-youtube-color :line mode))
       (etaf-ui-avatar :if (not (string-empty-p author)) :name author
                    :initials author-init :size '(ch 3) :lines 1
                    :background (etaf-youtube-color :accent mode))
       (box :flex-shrink 0 :height '(lh 1) :role 'button :tab-index 0
            :color (etaf-youtube-color :ink mode) :font-weight 'bold
            :pointer (when channel-id 'hand)
            :hover-style (when channel-id (list :color (etaf-youtube-color :accent mode)))
            :help-echo (when channel-id (format "进入频道：%s (u)" author))
            :on-press (lambda ()
                        (when channel-id
                          (etaf-youtube-locate model 'channel (list :id channel-id))))
         (text (expr (if (string-empty-p author) "加载频道…" author))))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden :wrap-mode 'none
            :color (etaf-youtube-color :dim mode)
         (text (expr (if (string-empty-p subs-text) "" (format "· %s" subs-text)))))
       (box :flex-shrink 0 :height '(lh 1)
            :color (etaf-youtube-color (if loading-p :warn :ok) mode)
         (text :ref etaf-youtube--hud-status-ref
               :id (symbol-name etaf-youtube--hud-status-ref)
           (expr init-status)))
       (etaf-youtube--watch-chip
        :if show-engage :mode mode
        :label (format "♥ %s" (or (etaf-youtube--nonempty-string (plist-get video :likes)) "赞"))
        :active is-liked :help (if is-liked "取消点赞" "点赞视频")
        :on-press (lambda ()
                    (etaf-youtube--confirm-action
                     (if is-liked "确认取消点赞？" "确认点赞此视频？")
                     (lambda ()
                       (if is-liked (etaf-youtube-unrate model t)
                         (etaf-youtube-like model t))))))
       (etaf-youtube--watch-chip
        :if show-engage :mode mode :width '(ch 6)
        :label (if is-disliked "▼ 踩" "▽ 踩") :active is-disliked
        :help (if is-disliked "取消点踩" "点踩视频")
        :on-press (lambda ()
                    (etaf-youtube--confirm-action
                     (if is-disliked "确认取消点踩？" "确认点踩此视频？")
                     (lambda ()
                       (if is-disliked (etaf-youtube-unrate model t)
                         (etaf-youtube-dislike model t))))))
       (etaf-youtube--watch-chip
        :if (and show-engage channel-id) :mode mode :width '(ch 11)
        :label (if is-sub "✓ 已订阅" "+ 订阅")
        :active is-sub :soft (not is-sub)
        :accent-color (unless is-sub (etaf-youtube-color :accent mode))
        :help (if is-sub "取消订阅此频道" "订阅此频道")
        :on-press (lambda ()
                    (etaf-youtube--confirm-action
                     (if is-sub (format "确认取消订阅 %s？" author)
                       (format "确认订阅频道 %s？" author))
                     (lambda () (etaf-youtube-subscribe model (not is-sub) t)))))
       (etaf-youtube--watch-chip
        :if show-engage :mode mode :label "+ 稍后" :help "保存到稍后观看 (WL)"
        :on-press (lambda ()
                    (etaf-youtube--confirm-action
                     "确认保存到「稍后观看」？"
                     (lambda () (etaf-youtube-save model "WL" t)))))))))

;;; ---------------------------------------------------------------------------
;;; Video Stage & Studio Transport Deck
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube--watch-stage
    (&key model video media-src mode left-cols stage-rows canvas-size
          err-text audio-only pip-active awaiting-frame loading-p
          poster-img init-spinner)
  "Pure dark cinema stage preserving a fixed reactive slot for `etaf-video'."
  :render
  (let* ((pill-cols (min (max 24 (- left-cols 6)) 36))
         (pill-h (if (>= stage-rows 5) 3 1))
         (pill-left (max 1 (/ (- left-cols pill-cols) 2)))
         (pill-top (max 0 (/ (- stage-rows pill-h) 2))))
    (etaf-view
     (flex :ref 'yt-watch-stage :tab-index -1 :position 'relative
           :width 'stretch :height (list 'lh stage-rows)
           :align-items 'center :justify-content 'center
           :background-color (etaf-youtube-color :scrim mode)
           :overflow 'hidden
           :on-press (lambda () (etaf-youtube-toggle-playback model))
       (column :if err-text :width (list 'ch (min 62 (- left-cols 4)))
               :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
               :background-color (etaf-youtube-color :danger-bg mode)
               :border (etaf-youtube--watch-border (etaf-youtube-color :danger mode))
         (text :color (etaf-youtube-color :danger mode) :font-weight 'bold
           (expr (format "播放异常：%s" err-text)))
         (flex :gap '((lh 0) (ch 2))
           (etaf-ui-button :label "刷新重试" :variant 'primary
                        :on-press (lambda () (etaf-youtube--failover-stream model)))
           (etaf-ui-button :label "外部 mpv (o)" :variant 'secondary
                        :on-press (lambda () (etaf-youtube--open-external model)))
           (etaf-ui-button :label "浏览器 (O)" :variant 'ghost
                        :on-press (lambda () (etaf-youtube--open-in-browser model)))))
       (column :if (and (not err-text) audio-only)
               :width (list 'ch (min 56 (- left-cols 4)))
               :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
               :background-color (etaf-youtube-color :panel2 mode)
               :border (etaf-youtube--watch-border (etaf-youtube-color :accent mode))
         (text :color (etaf-youtube-color :accent mode) :font-weight 'bold
           "♫ 纯音频后台模式（零视频解码 CPU）")
         (text :color (etaf-youtube-color :ink mode)
           (expr (etaf-youtube--watch-truncate (or (plist-get video :title) "") 48)))
         (text :color (etaf-youtube-color :muted mode)
           "按 b 返回列表或切去写代码，声音继续播放；按 A 恢复画面"))
       (column :if (and (not err-text) (not audio-only) pip-active)
               :width (list 'ch (min 56 (- left-cols 4)))
               :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
               :background-color (etaf-youtube-color :panel2 mode)
               :border (etaf-youtube--watch-border (etaf-youtube-color :accent mode))
         (text :color (etaf-youtube-color :accent mode) :font-weight 'bold
           "📺 正在悬浮画中画中播放")
         (text :color (etaf-youtube-color :ink mode)
           (expr (etaf-youtube--watch-truncate (or (plist-get video :title) "") 48)))
         (text :color (etaf-youtube-color :muted mode)
           "按 b 可继续浏览主页或切去写代码；拖拽画中画边框可自由缩放")
         (flex :gap '((lh 0) (ch 2))
           (etaf-ui-button :label "回到主画面 (v)" :variant 'primary
                        :on-press (lambda () (etaf-youtube--pip-return model)))
           (etaf-ui-button :label "关闭画中画" :variant 'secondary
                        :on-press (lambda () (etaf-youtube--pip-close model t)))))
       (etaf-video :if (and (not err-text) (not audio-only) (not pip-active) media-src)
                   :src media-src :columns (car canvas-size) :rows (cdr canvas-size)
                   :handle (plist-get model :player-handle)
                   :audio (plist-get model :audio-on)
                   :volume (plist-get model :volume)
                   :speed (plist-get model :speed)
                   :autoplay t)
       (flex :if (and awaiting-frame poster-img)
             :position 'absolute :z-index 4 :left '(px 0) :top '(lh 0)
             :width 'stretch :height (list 'lh stage-rows)
             :align-items 'center :justify-content 'center
             :background-color (etaf-youtube-color :scrim mode)
         (image :src poster-img :columns (car canvas-size) :rows (cdr canvas-size)))
       (flex :if loading-p :ref 'yt-watch-loading-pill
             :position 'absolute :z-index 5
             :left (list 'ch pill-left) :top (list 'lh pill-top)
             :width (list 'ch pill-cols) :height (list 'lh pill-h)
             :align-items 'center :justify-content 'center
             :padding '((lh 0) (ch 2)) :background-color "#12151E"
             :border (etaf-youtube--watch-border "#2B3245") :color "#F1F3F8"
         (text :ref etaf-youtube--hud-spinner-ref
               :id (symbol-name etaf-youtube--hud-spinner-ref)
               :font-weight 'bold
           (expr init-spinner)))))))

(etaf-define-component etaf-youtube--watch-studio-deck
    (&key model mode trans-rows pad-top gap-mid pad-bottom clock-w range-w
          compact playing muted vol spd cap-on audio-only pip-active q-label)
  "De-boxed studio transport deck for Standard & Theater Watch modes."
  :render
  (etaf-view
   (column :width 'stretch :height (list 'lh trans-rows) :item-gap '(lh 0)
           :padding '((lh 0) (ch 2))
           :background-color (etaf-youtube-color :panel2 mode)
           :border-top (etaf-youtube--watch-border (etaf-youtube-color :line mode))
     (box :if pad-top :width 'stretch :height '(lh 1))
     (flex :width 'stretch :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 2))
       (box :width (list 'ch clock-w) :height '(lh 1) :flex-shrink 0
            :color (etaf-youtube-color :ink mode)
         (text :ref etaf-youtube--hud-time-ref
               :id (symbol-name etaf-youtube--hud-time-ref)
               :font-weight 'bold
           (expr (or (plist-get model :live-time-text) "00:00"))))
       (box :width (list 'ch range-w) :height '(lh 1) :overflow 'hidden
         (etaf-ui-range :min 0 :max 100 :bar-height 22
                     :value (plist-get model :progress-ref)
                     :fill-ref etaf-youtube--hud-progress-fill-ref
                     :ref 'yt-watch-progress
                     :color (etaf-youtube-color :accent mode)
                     :track-color (etaf-youtube-color :panel3 mode)
                     :label "拖动或点击进度条跳转"
                     :on-commit (lambda (pct)
                                  (let ((dur (max (or (plist-get model :live-duration) 0)
                                                  (or (etaf-value (plist-get model :duration)) 0))))
                                    (when (> dur 0)
                                      (etaf-youtube-seek model (* dur (/ pct 100.0))))))))
       (box :width (list 'ch clock-w) :height '(lh 1) :flex-shrink 0
            :text-align 'right :color (etaf-youtube-color :dim mode)
         (text :ref etaf-youtube--hud-duration-ref
               :id (symbol-name etaf-youtube--hud-duration-ref)
           (expr (or (plist-get model :live-duration-text) "00:00")))))
     (box :if gap-mid :width 'stretch :height '(lh 1))
     (flex :width 'stretch :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 1))
       (box :ref 'yt-watch-play :width '(ch 3) :height '(lh 1)
            :flex-shrink 0 :role 'button :tab-index 0 :pointer 'hand
            :background-color (etaf-youtube-color :accent mode) :color "#FFFFFF"
            :font-weight 'bold :help-echo "播放 / 暂停 (SPC / k)"
            :on-press (lambda () (etaf-youtube-toggle-playback model))
         (etaf-ui-icon :name (if playing 'pause 'play) :set 'svg :size 0.85
                       :min-width 3 :color "#FFFFFF"))
       (etaf-youtube--watch-chip
        :mode mode :icon 'previous :help "上一条 (P)"
        :on-press (lambda () (etaf-youtube--step-queue model -1)))
       (etaf-youtube--watch-chip
        :mode mode :icon 'next :help "下一条 (N)"
        :on-press (lambda () (etaf-youtube--step-queue model 1)))
       (etaf-youtube--watch-chip
        :mode mode :width '(ch 9)
        :label (if muted "× 静音" (format "♪ %3d%%" vol))
        :active muted :help "静音 (m) · 音量 [ / ] 或 ↑ / ↓"
        :on-press (lambda () (etaf-youtube-toggle-mute model)))
       (box :flex-grow 1 :flex-basis '(ch 0))
       (etaf-youtube--watch-chip
        :ref 'yt-watch-quality :mode mode :label q-label
        :accent-color (etaf-youtube-color :accent mode)
        :help "切换画质与线路 (Q)"
        :on-press (lambda () (etaf-youtube--write model :quality-menu t)))
       (etaf-youtube--watch-chip
        :mode mode :label (format "%gx" spd) :active (/= spd 1)
        :help "切换倍速 (+ / -)"
        :on-press (lambda () (etaf-youtube--cycle-speed model)))
       (etaf-youtube--watch-chip
        :mode mode :label "CC" :active cap-on
        :help "开关 / 切换字幕 (c)"
        :on-press (lambda () (etaf-youtube--cycle-captions model)))
       (box :if (not compact) :width '(ch 1) :height '(lh 1)
            :color (etaf-youtube-color :line mode)
         (text "│"))
       (etaf-youtube--watch-chip
        :if (not compact) :mode mode :label "听" :active audio-only
        :help "纯音频后台模式 (A)"
        :on-press (lambda () (etaf-youtube--toggle-audio-only model)))
       (etaf-youtube--watch-chip
        :ref 'yt-watch-fullscreen :mode mode :label "全屏"
        :help "纯净全屏 (f 网页全屏 / F 系统真全屏)"
        :on-press (lambda () (etaf-youtube-toggle-fullscreen model 'window)))
       (etaf-youtube--watch-chip
        :if (not compact) :mode mode :label "PiP" :active pip-active
        :help "悬浮画中画 (v)"
        :on-press (lambda () (etaf-youtube--toggle-pip model)))
       (etaf-youtube--watch-chip
        :mode mode :label "mpv" :help "外部 mpv 播放当前进度 (o)"
        :on-press (lambda () (etaf-youtube--open-external model))))
     (box :if pad-bottom :width 'stretch :height '(lh 1)))))

;;; ---------------------------------------------------------------------------
;;; Quality & Engine Dialog
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--quality-stream-row (model st cur-h mode)
  "Build one quality choice row for adaptive stream ST."
  (let* ((sh (plist-get st :height))
         (active (equal sh cur-h))
         (sw (plist-get st :width))
         (sfps (plist-get st :fps))
         (spec (string-join
                (delq nil
                      (list (when (and (numberp sw) (numberp sh))
                              (format "%dx%d" sw sh))
                            (when (and (numberp sfps) (>= sfps 45))
                              (format "%dfps" (round sfps)))
                            (plist-get st :codec_label)
                            (plist-get st :protocol)))
                " · ")))
    (etaf-node
     'flex
     (list :width 'stretch :height '(lh 1) :align-items 'center
           :justify-content 'space-between :padding '((lh 0) (ch 1))
           :role 'button :tab-index 0
           :background-color (when active (etaf-youtube-color :accent-soft mode))
           :border-left (etaf-youtube--watch-border
                         (etaf-youtube-color (if active :accent :panel2) mode))
           :pointer (unless active 'hand)
           :on-press (lambda () (etaf-youtube--select-stream model st)))
     (list
      (etaf-node
       'flex (list :height '(lh 1) :align-items 'center)
       (list
        (etaf-node 'box (list :width '(ch 3) :flex-shrink 0
                              :color (etaf-youtube-color (if active :accent :dim) mode))
                   (list (etaf-node 'text nil (list (if active "●" "○")))))
        (etaf-node 'box (list :height '(lh 1)
                              :color (etaf-youtube-color (if active :accent :ink) mode)
                              :hover-style (unless active
                                             (list :color (etaf-youtube-color :accent mode))))
                   (list (etaf-node 'text nil
                                    (list (or (plist-get st :label)
                                              (format "%dp" sh))))))))
      (etaf-node 'text (list :color (etaf-youtube-color (if active :accent :dim) mode))
                 (list spec))))))

(defun etaf-youtube--quality-fallback-row (model q cur-proto mode)
  "Build one fallback quality row for height Q."
  (let ((active (equal q (etaf-value (plist-get model :quality)))))
    (etaf-node
     'flex (list :width 'stretch :height '(lh 1) :align-items 'center
                 :padding '((lh 0) (ch 1)) :role 'button :tab-index 0
                 :background-color (when active (etaf-youtube-color :accent-soft mode))
                 :border-left (etaf-youtube--watch-border
                               (etaf-youtube-color (if active :accent :panel2) mode))
                 :color (etaf-youtube-color (if active :accent :ink) mode)
                 :pointer (unless active 'hand)
                 :on-press (lambda ()
                             (etaf-youtube--write model :quality-menu nil)
                             (etaf-youtube-set-quality model q)))
     (list
      (etaf-node 'box (list :width '(ch 3) :flex-shrink 0
                            :color (etaf-youtube-color (if active :accent :dim) mode))
                 (list (etaf-node 'text nil (list (if active "●" "○")))))
      (etaf-node 'text nil (list (format "%dp (%s)" q (or cur-proto ""))))))))

(etaf-define-component etaf-youtube--watch-quality-dialog (&key model media open mode)
  "Quality & decoding engine selection dialog (`Q')."
  :render
  (let* ((streams (plist-get media :streams))
         (cur-h (plist-get media :height))
         (cur-proto (plist-get media :protocol))
         (eng (or (plist-get model :live-engine)
                  (if (and (fboundp 'etaf-video-mpv-available-p)
                           (etaf-video-mpv-available-p))
                      'mpv 'ffmpeg)))
         (eng-desc (cond
                    ((and (eq eng 'mpv)
                          (fboundp 'etaf-video-gpu-available-p)
                          (etaf-video-gpu-available-p))
                     "libmpv 原生 GPU 零拷贝")
                    ((eq eng 'mpv) "libmpv 硬件加速")
                    (t "ffmpeg 兼容管线")))
         (rows (if streams
                   (mapcar (lambda (st)
                             (etaf-youtube--quality-stream-row model st cur-h mode))
                           streams)
                 (mapcar (lambda (q)
                           (etaf-youtube--quality-fallback-row model q cur-proto mode))
                         (etaf-youtube-quality-choices model)))))
    (etaf-view
     (etaf-ui-dialog :open open :title "画质与解码线路" :width '(ch 50)
                  :close-label nil
                  :on-close (lambda () (etaf-youtube--write model :quality-menu nil))
       (expr
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 1))
         (cons
          (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                     (list (format "当前解码引擎：%s · 切换画质将保持当前播放秒数续播"
                                   eng-desc)))
          rows)))
       (slot :name 'footer
         (flex :width 'stretch :justify-content 'space-between :gap '((lh 0) (ch 1))
           (etaf-ui-button :label "刷新 / 切换备用线路" :variant 'secondary
                        :on-press (lambda () (etaf-youtube--failover-stream model)))
           (etaf-ui-button :label "外部 mpv (o)" :variant 'ghost
                        :on-press (lambda () (etaf-youtube--open-external model)))
           (etaf-ui-button :label "关闭" :variant 'ghost
                        :on-press (lambda () (etaf-youtube--write model :quality-menu nil)))))))))

;;; ---------------------------------------------------------------------------
;;; Top-Level Watch View
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--watch-geometry (model video media viewport fs-mode theater cap-on loading-p)
  "Compute Watch View layout metrics plist for MODEL and VIEWPORT."
  (let* ((width-px (max 320 (or (nth 0 viewport) 1040)))
         (total-rows (max 10 (or (nth 1 viewport) 40)))
         (cw (max 1 (or (nth 2 viewport) 7)))
         (lh (max 1 (or (nth 3 viewport) 16)))
         (fullscreen (and fs-mode t))
         (total-cols (max (if fullscreen 24 48) (floor width-px cw)))
         (show-side (and (>= total-cols 116) (not theater) (not fullscreen)))
         (compact (< total-cols 96))
         (side-cols (cond ((not show-side) 0) ((>= total-cols 136) 42) (t 38)))
         (left-cols (- total-cols side-cols))
         (header-rows (if fullscreen 1 3))
         (top-strip-rows (cond (fullscreen 0) ((>= total-rows 32) 3) (t 1)))
         (body-rows (max 8 (- total-rows header-rows)))
         (sub-rows (if fullscreen (if (and cap-on (>= total-rows 9)) 1 0) 1))
         (pad-top (and (not fullscreen) (>= total-rows 36)))
         (gap-mid (and (not fullscreen) (>= total-rows 24)))
         (pad-bottom (and (not fullscreen) (>= total-rows 30)))
         (trans-rows (if fullscreen
                         (+ 2 (if (>= total-rows 14) 1 0) (if (>= total-rows 8) 1 0))
                       (+ 2 (if pad-top 1 0) (if gap-mid 1 0) (if pad-bottom 1 0))))
         (dur-sec (max (or (plist-get media :duration) 0)
                       (or (plist-get video :duration) 0)
                       (or (plist-get model :live-duration) 0)))
         (clock-w (if (>= dur-sec 3600) 7 5))
         (stage-rows (max 4 (- body-rows top-strip-rows sub-rows trans-rows)))
         (stage-cols (if fullscreen left-cols (max 20 (- left-cols 2))))
         (time-str (or (plist-get model :live-time-text) "00:00"))
         (dur-str (or (plist-get model :live-duration-text) "00:00")))
    (list :width-px width-px :total-rows total-rows :cw cw :lh lh
          :fullscreen fullscreen :total-cols total-cols :show-side show-side
          :compact compact :side-cols side-cols :left-cols left-cols
          :header-rows header-rows :top-strip-rows top-strip-rows
          :body-rows body-rows :sub-rows sub-rows :trans-rows trans-rows
          :pad-top pad-top :gap-mid gap-mid :pad-bottom pad-bottom
          :clock-w clock-w :range-w (max 8 (- left-cols (+ 8 (* 2 clock-w))))
          :stage-rows stage-rows :show-engage (>= left-cols 76)
          :canvas-size (etaf-youtube--watch-canvas-fit media stage-cols stage-rows cw lh)
          :cinema-time (cond (loading-p (if (< total-cols 44) "···" "··· 缓冲中"))
                             ((>= total-cols 52) (format "%s / %s" time-str dur-str))
                             ((>= total-cols 30) time-str)
                             (t "")))))

(etaf-define-component etaf-youtube--watch-view (&key model mode viewport)
  "Full-screen Watch View with Retained Host HUD and zero-restart Fullscreen."
  :render
  (let* ((fs-mode (etaf-value (plist-get model :fullscreen)))
         (theater (etaf-value (plist-get model :theater)))
         (video (etaf-value (plist-get model :video)))
         (media (etaf-value (plist-get model :media)))
         (media-status (etaf-value (plist-get model :media-status)))
         (media-src (etaf-youtube-media-src model))
         (playing (etaf-value (plist-get model :playing)))
         (buffering (etaf-value (plist-get model :buffering)))
         (has-frame (etaf-value (plist-get model :has-frame)))
         (play-err (etaf-value (plist-get model :play-error)))
         (audio-only (etaf-value (plist-get model :audio-only)))
         (pip-active (and (etaf-value (plist-get model :pip-active)) t))
         (muted (etaf-value (plist-get model :muted)))
         (vol (etaf-value (plist-get model :volume)))
         (spd (etaf-value (plist-get model :speed)))
         (cap-on (etaf-value (plist-get model :captions-on)))
         (q-open (etaf-value (plist-get model :quality-menu)))
         (drawer-open (plist-get model :watch-drawer))
         (err-text (or play-err
                       (and (eq (plist-get media-status :state) 'error)
                            (or (plist-get media-status :message) "播放源解析失败"))))
         (awaiting-frame (and (not err-text) (not audio-only) (not pip-active)
                              (or (null media-src) (not has-frame))))
         (loading-p (and (not err-text) (not audio-only) (not pip-active)
                         (or awaiting-frame buffering)))
         (g (etaf-youtube--watch-geometry
             model video media viewport fs-mode theater cap-on loading-p))
         (fullscreen (plist-get g :fullscreen))
         (show-side (plist-get g :show-side))
         (q-label (or (plist-get media :quality_label)
                      (when-let* ((h (or (plist-get media :height)
                                         (etaf-value (plist-get model :quality)))))
                        (format "%dp" h))
                      "720p"))
         (poster-img
          (when awaiting-frame
            (etaf-value (etaf-youtube-images-version (plist-get model :images)))
            (let ((url (or (etaf-value (plist-get model :poster-url))
                           (plist-get video :thumbnail))))
              (and url (etaf-youtube-images-descriptor
                        (plist-get model :images) url)))))
         (init-status (or (plist-get model :live-status-text)
                          (and loading-p "⠋ 缓冲中…") ""))
         (init-spinner (or (and (stringp (plist-get model :live-spinner-text))
                                (not (string-empty-p (plist-get model :live-spinner-text)))
                                (plist-get model :live-spinner-text))
                           "⠋ 正在缓冲…")))
    (etaf-view
     (column :ref 'yt-watch-shell :position 'relative
             :width 'stretch :height 'stretch :item-gap '(lh 0) :overflow 'hidden
             :background-color (etaf-youtube-color :panel2 mode)
             :color (etaf-youtube-color :ink mode)
       (etaf-youtube--watch-header
        :if (not fullscreen)
        :model model :compact (not show-side) :mode mode :theater theater
        :height (plist-get g :header-rows)
        :on-drawer (lambda () (etaf-youtube--write model :watch-drawer t)))
       (etaf-youtube--cinema-topbar
        :if fullscreen
        :model model :cols (plist-get g :total-cols) :mode mode :fs-mode fs-mode
        :on-drawer (lambda () (etaf-youtube--write model :watch-drawer t))
        :on-toggle-frame (lambda () (etaf-youtube-toggle-fullscreen model 'frame))
        :on-toggle-pip (lambda () (etaf-youtube--toggle-pip model))
        :on-exit (lambda () (etaf-youtube-exit-fullscreen model)))
       (flex :width 'stretch :height (list 'lh (plist-get g :body-rows)) :align-items 'stretch
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :height (list 'lh (plist-get g :body-rows))
                 :item-gap '(lh 0) :overflow 'hidden
                 :region (list :id etaf-youtube-region-content :label "视频剧场"
                               :key ?t :direct t)
           (etaf-youtube--watch-creator-strip
            :if (not fullscreen)
            :model model :video video :mode mode
            :height (plist-get g :top-strip-rows)
            :show-engage (plist-get g :show-engage)
            :loading-p loading-p :init-status init-status)
           (etaf-youtube--watch-stage
            :model model :video video :media-src media-src :mode mode
            :left-cols (plist-get g :left-cols) :stage-rows (plist-get g :stage-rows)
            :canvas-size (plist-get g :canvas-size)
            :err-text err-text :audio-only audio-only :pip-active pip-active
            :awaiting-frame awaiting-frame :loading-p loading-p
            :poster-img poster-img :init-spinner init-spinner)
           (box :if (> (plist-get g :sub-rows) 0) :width 'stretch :height '(lh 1)
                :padding '((lh 0) (ch 2)) :text-align 'center
                :overflow 'hidden :wrap-mode 'none
                :background-color "#080A0F" :color "#F4F6FA"
             (text :ref etaf-youtube--hud-subtitle-ref
                   :id (symbol-name etaf-youtube--hud-subtitle-ref)
               (expr (or (plist-get model :live-subtitle-text) ""))))
           (etaf-youtube--cinema-deck
            :if fullscreen
            :px-w (plist-get g :width-px) :cols (plist-get g :total-cols)
            :rows (plist-get g :total-rows) :cw (plist-get g :cw) :gap-mid t :mode mode
            :playing playing :loading-p loading-p :muted muted :vol vol :spd spd
            :cc-on cap-on :quality-label q-label
            :progress-ref (plist-get model :progress-ref)
            :progress-fill-ref etaf-youtube--hud-progress-fill-ref
            :progress-id 'yt-watch-progress
            :time-ref etaf-youtube--hud-cinema-time-ref
            :time-text (plist-get g :cinema-time)
            :on-seek (lambda (pct)
                       (let ((dur (max (or (plist-get model :live-duration) 0)
                                       (or (etaf-value (plist-get model :duration)) 0))))
                         (when (> dur 0)
                           (etaf-youtube-seek model (* dur (/ pct 100.0))))))
            :on-toggle (lambda () (etaf-youtube-toggle-playback model))
            :on-prev (lambda () (etaf-youtube--step-queue model -1))
            :on-next (lambda () (etaf-youtube--step-queue model 1))
            :on-toggle-mute (lambda () (etaf-youtube-toggle-mute model))
            :on-vol-delta (lambda (d) (etaf-youtube-set-volume model (+ vol d)))
            :on-cycle-speed (lambda () (etaf-youtube--cycle-speed model))
            :on-open-quality (lambda () (etaf-youtube--write model :quality-menu t))
            :on-toggle-cc (lambda () (etaf-youtube--cycle-captions model)))
           (etaf-youtube--watch-studio-deck
            :if (not fullscreen)
            :model model :mode mode :trans-rows (plist-get g :trans-rows)
            :pad-top (plist-get g :pad-top) :gap-mid (plist-get g :gap-mid)
            :pad-bottom (plist-get g :pad-bottom) :clock-w (plist-get g :clock-w)
            :range-w (plist-get g :range-w) :compact (plist-get g :compact)
            :playing playing :muted muted :vol vol :spd spd :cap-on cap-on
            :audio-only audio-only :pip-active pip-active :q-label q-label))
         (box :if show-side :width (list 'ch (plist-get g :side-cols)) :flex-shrink 0
              :height (list 'lh (plist-get g :body-rows))
              :border-left (etaf-youtube--watch-border (etaf-youtube-color :line mode))
           (etaf-youtube--watch-workbench
            :model model :width (1- (plist-get g :side-cols))
            :height (plist-get g :body-rows)
            :tab-height (plist-get g :top-strip-rows) :mode mode)))
       (etaf-ui-drawer :open drawer-open :title "视频工作台" :width '(ch 44)
                    :on-close (lambda () (etaf-youtube--write model :watch-drawer nil))
         (etaf-youtube--watch-workbench
          :model model :width 40 :height (max 16 (- (plist-get g :total-rows) 6))
          :tab-height 1 :mode mode
          :on-close-drawer (lambda () (etaf-youtube--write model :watch-drawer nil))))
       (etaf-youtube--watch-quality-dialog
        :model model :media media :open q-open :mode mode)))))

(provide 'etaf-youtube-watch)
;;; etaf-youtube-watch.el ends here
