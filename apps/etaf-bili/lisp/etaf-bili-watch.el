;;; etaf-bili-watch.el --- Dedicated Watch View and theater controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Implements the approved Watch View design:
;; - Wide viewport (>= 120 cols): Left 16:9 Theater + Right 38-col tabbed panel
;;   (Parts/Chapters, Searchable Subtitle Transcript, Live Danmaku, Comments
;;   with clickable MM:SS timestamps, Related videos).
;; - Narrow viewport (< 120 cols) or Theater mode (`W'): Video canvas takes
;;   maximum width; side panel opens on demand in a Drawer (`i`).
;; - Zero-reflow Retained Host leaf updates for clock, duration, progress bar
;;   and live subtitle strip, plus native libass danmaku overlay.
;; - Quality/codec switcher dialog (`Q`), inline buffering & failover recovery,
;;   and audio-only background mode (`A`).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-bili-theme)
(require 'etaf-bili-views)
(require 'etaf-bili-model)
(require 'etaf-bili-watch-side)

(defconst etaf-bili--watch-time-ref 'bili-watch-time)
(defconst etaf-bili--watch-duration-ref 'bili-watch-duration)
(defconst etaf-bili--watch-cinema-time-ref 'bili-watch-cinema-time)
(defconst etaf-bili--watch-progress-fill-ref 'bili-watch-progress-fill)
(defconst etaf-bili--watch-subtitle-ref 'bili-watch-subtitle)
(defconst etaf-bili--watch-status-ref 'bili-watch-status-line)

(defun etaf-bili--watch-canvas-fit (source stage-cols stage-rows cw lh)
  "Compute `(COLUMNS . ROWS)' fitting SOURCE's native aspect tightly in STAGE."
  (etaf-media-watch-fit-canvas source stage-cols stage-rows cw lh))

(defun etaf-bili--watch-palette ()
  "Return semantic color plist for shared `etaf-media-watch-*' Components."
  (list :panel (etaf-bili-color :panel2)
        :chip (etaf-bili-color :panel3)
        :line (etaf-bili-color :line)
        :hover (etaf-bili-color :hover)
        :ink (etaf-bili-color :ink)
        :muted (etaf-bili-color :muted)
        :accent (etaf-bili-color :accent)
        :accent-soft (etaf-bili-color :accent-soft)
        :accent-text (etaf-bili-color :accent)))

(etaf-define-component etaf-bili--cinema-topbar
    (&key source cols fs-mode on-drawer on-toggle-frame on-toggle-pip on-exit)
  "Ultra-slim 1-row Pure Fullscreen top bar backed by `etaf-media-watch-topbar'."
  :render
  (let* ((title (or (plist-get source :title) "正在加载视频…"))
         (pages (plist-get source :pages))
         (part-idx (or (plist-get source :part-index) 1))
         (part-badge (when (> (length pages) 1)
                       (format "P%d / %d" part-idx (length pages))))
         (author (or (plist-get source :author) ""))
         (q-label (plist-get source :quality-label))
         (meta (when (or (not (string-empty-p author)) q-label)
                 (string-join
                  (delq nil (list (unless (string-empty-p author)
                                    (format "UP %s" author))
                                  q-label))
                  " · "))))
    (etaf-node
     'etaf-media-watch-topbar
     (list :title title :badge part-badge :meta meta
           :cols cols :fs-mode fs-mode
           :palette (etaf-bili--watch-palette)
           :on-drawer on-drawer :on-toggle-frame on-toggle-frame
           :on-toggle-pip on-toggle-pip :on-exit on-exit
           :frame-key "F" :pip-key "v"
           :exit-help "退出全屏返回观影页 (f / Esc)"
           :ref-prefix "bili-cinema")
     nil)))

(etaf-define-component etaf-bili--cinema-deck
    (&key px-w cols rows cw gap-mid playing buffering audio-on vol spd cc-on dm-on
          quality-label progress-ref progress-fill-ref progress-id
          time-ref time-text on-seek on-toggle on-prev on-next
          on-toggle-audio on-vol-delta on-cycle-speed on-open-quality
          on-toggle-cc on-toggle-dm)
  "Shared 4-tier transport deck backed by `etaf-media-watch-hud'."
  :render
  (let ((extra
         (delq
          nil
          (list
           (when (and (>= cols 88) quality-label on-open-quality)
             (etaf-node 'etaf-bili--watch-chip
                        (list :ref 'bili-cinema-quality :id "bili-cinema-quality"
                              :label quality-label
                              :accent-color (etaf-bili-color :accent)
                              :help "切换画质与线路 (Q)"
                              :on-press on-open-quality)
                        nil))
           (when (and (>= cols 56) on-toggle-dm)
             (etaf-node 'etaf-bili--watch-chip
                        (list :ref 'bili-cinema-dm :id "bili-cinema-dm"
                              :label "弹" :active dm-on
                              :help "开关原生画面弹幕 (d)"
                              :on-press on-toggle-dm)
                        nil))))))
    (etaf-node
     'etaf-media-watch-hud
     (list :px-w px-w :cols cols :rows rows :cw cw :gap-mid gap-mid
           :palette (etaf-bili--watch-palette)
           :playing playing :buffering buffering
           :audio-on audio-on :volume vol :speed spd :cc-on cc-on
           :progress-ref progress-ref :progress-fill-ref progress-fill-ref
           :progress-id progress-id :time-ref time-ref :time-text time-text
           :on-seek on-seek :on-toggle on-toggle
           :on-prev on-prev :on-next on-next
           :on-toggle-audio on-toggle-audio :on-vol-delta on-vol-delta
           :on-cycle-speed on-cycle-speed :on-toggle-cc on-toggle-cc
           :extra-right extra :ref-prefix "bili-cinema")
     nil)))

(etaf-define-component etaf-bili--watch-header
    (&key source compact height on-back on-drawer on-theme)
  "Serene top Watch bar: Back, full-width title, part badge, drawer and theme."
  :render
  (let* ((title (or (plist-get source :title) "正在加载视频…"))
         (pages (plist-get source :pages))
         (part-idx (or (plist-get source :part-index) 1))
         (part-badge (when (> (length pages) 1)
                       (format "P%d / %d" part-idx (length pages)))))
    (etaf-view
     (flex :width 'stretch :height (list 'lh (or height 3)) :align-items 'center
           :gap '((lh 0) (ch 2)) :padding '((lh 0) (ch 2))
           :background-color (etaf-bili-color :panel2)
           :border-bottom (etaf-bili--border (etaf-bili-color :line))
       (etaf-bili--watch-chip :ref 'bili-watch-back :label "← 返回" :soft t
                              :accent-color (etaf-bili-color :ink)
                              :help "返回视频列表 (b / Esc)" :on-press on-back)
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden :wrap-mode 'none
         (text :color (etaf-bili-color :ink) :font-weight 'bold
           (expr title)))
       (box :if part-badge :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
            :background-color (etaf-bili-color :accent-soft)
            :color (etaf-bili-color :accent)
         (text :font-weight 'bold (expr part-badge)))
       (etaf-bili--watch-chip :if compact :ref 'bili-watch-drawer-btn
                              :label "侧栏 (i)" :soft t
                              :accent-color (etaf-bili-color :ink)
                              :help "打开选集 / 字幕 / 评论抽屉 (i)"
                              :on-press on-drawer)
       (etaf-bili--watch-chip :ref 'bili-theme :label "明暗"
                              :help "切换明暗主题 (T)" :on-press on-theme)
       (etaf-bili--watch-chip :label "?" :help "查看完整快捷键列表 (?)"
                              :on-press #'etaf-help)))))

(etaf-define-component etaf-bili--watch-creator-strip
    (&key session source height show-engage buffering on-author
          on-like on-coin on-fav on-toview)
  "Creator metadata and borderless engagement row above the video stage."
  :render
  (let* ((author (or (plist-get source :author) ""))
         (mid (plist-get source :mid))
         (likes (plist-get source :likes))
         (date-str (or (plist-get source :date) ""))
         (short-date (if (>= (length date-str) 10) (substring date-str 5 10) date-str))
         (meta-rest (format "·  %s 播放  ·  %s 弹幕%s"
                            (etaf-bili--count (plist-get source :views))
                            (etaf-bili--count (plist-get source :danmaku))
                            (if (string-empty-p short-date) ""
                              (format "  ·  %s" short-date))))
         (is-liked (etaf-value (etaf-bili--session-watch-liked-ref session)))
         (is-coined (etaf-value (etaf-bili--session-watch-coined-ref session)))
         (is-faved (etaf-value (etaf-bili--session-watch-faved-ref session)))
         (is-toview (etaf-value (etaf-bili--session-watch-toviewed-ref session))))
    (etaf-view
     (flex :width 'stretch :height (list 'lh (max 1 height)) :align-items 'center
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
           :background-color (etaf-bili-color :surface)
           :border-bottom (etaf-bili--border (etaf-bili-color :line))
       (box :flex-shrink 0 :height '(lh 1) :role 'button :tab-index 0
            :color (etaf-bili-color :accent) :font-weight 'bold
            :pointer (when (and mid (> mid 0)) 'hand)
            :hover-style (when (and mid (> mid 0))
                           (list :color (etaf-bili-color :ink)))
            :help-echo "进入 UP 主投稿空间 (u)"
            :on-press (lambda () (when (and mid (> mid 0))
                                   (funcall on-author mid author)))
         (text (expr (format "UP %s" author))))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden :wrap-mode 'none
            :color (etaf-bili-color :dim)
         (text (expr meta-rest)))
       (box :flex-shrink 0 :height '(lh 1) :color (etaf-bili-color :accent)
         (text :ref etaf-bili--watch-status-ref
               :id (symbol-name etaf-bili--watch-status-ref)
           (expr (or (and buffering "··· 缓冲中")
                     (etaf-bili--session-watch-status-text session)
                     ""))))
       (etaf-bili--watch-chip :if show-engage
                              :label (format "♥ %s" (etaf-bili--count likes))
                              :active is-liked :help "点赞视频" :on-press on-like)
       (etaf-bili--watch-chip :if show-engage
                              :label (if is-coined "◉ 已投币" "◉ 投币")
                              :active is-coined
                              :accent-color (when is-coined (etaf-bili-color :gold))
                              :help "投币支持" :on-press on-coin)
       (etaf-bili--watch-chip :if show-engage
                              :label (if is-faved "★ 已收藏" "☆ 收藏")
                              :active is-faved :help "加入默认收藏夹" :on-press on-fav)
       (etaf-bili--watch-chip :if show-engage
                              :label (if is-toview "✓ 稍后" "+ 稍后")
                              :active is-toview :help "加入稍后再看" :on-press on-toview)))))

(etaf-define-component etaf-bili--watch-stage
    (&key session source left-cols stage-rows canvas-size play-err audio-only
          pip-active on-toggle on-retry-play on-failover-cdn on-open-mpv
          on-pip-return on-toggle-pip)
  "Video playback stage with stable reactive slot for `etaf-video'."
  :render
  (etaf-view
   (flex :ref 'bili-watch-stage :tab-index -1 :width 'stretch
         :height (list 'lh stage-rows)
         :align-items 'center :justify-content 'center
         :background-color "#050607" :overflow 'hidden
         :on-press (unless pip-active on-toggle)
     (column :if play-err :width (list 'ch (min 56 (max 16 (- left-cols 4))))
             :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
             :background-color (etaf-bili-color :danger-bg)
             :border (etaf-bili--border (etaf-bili-color :danger))
       (text :color (etaf-bili-color :danger) :font-weight 'bold
         (expr (format "播放异常：%s" play-err)))
       (flex :gap '((lh 0) (ch 2))
         (etaf-ui-button :label "重试" :variant 'primary :on-press on-retry-play)
         (etaf-ui-button :label "切换备用线路" :variant 'secondary :on-press on-failover-cdn)
         (etaf-ui-button :label "用 mpv 打开" :variant 'ghost :on-press on-open-mpv)))
     (column :if (and (not play-err) audio-only)
             :width (list 'ch (min 54 (max 16 (- left-cols 4))))
             :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
             :background-color (etaf-bili-color :panel2)
             :border (etaf-bili--border (etaf-bili-color :accent))
       (text :color (etaf-bili-color :accent) :font-weight 'bold
         "♫ 纯音频后台模式（零视频解码 CPU）")
       (text :color (etaf-bili-color :ink)
         (expr (etaf-bili--truncate (or (plist-get source :title) "") 46)))
       (text :color (etaf-bili-color :muted)
         "按 b 返回列表或切去其他 Buffer 写代码，声音将继续播放；按 A 恢复画面"))
     (column :if (and (not play-err) (not audio-only) pip-active)
             :width (list 'ch (min 56 (max 16 (- left-cols 4))))
             :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
             :background-color (etaf-bili-color :surface)
             :border (etaf-bili--border (etaf-bili-color :accent))
       (text :color (etaf-bili-color :accent) :font-weight 'bold
         "▣ 画中画悬浮播放中")
       (text :color (etaf-bili-color :muted)
         "可切去其他 Buffer 写代码 · 拖标题栏移动 · 点 ⊞ 换角")
       (flex :gap '((lh 0) (ch 2))
         (etaf-ui-button :label "↩ 收回主界面继续" :variant 'primary
                      :on-press (or on-pip-return on-toggle-pip))
         (etaf-ui-button :label "× 关闭画中画" :variant 'secondary
                      :on-press on-toggle-pip)))
     (etaf-video :if (and (not play-err) (not audio-only) (not pip-active)
                          (plist-get source :url))
                 :src source
                 :columns (car canvas-size)
                 :rows (cdr canvas-size)
                 :handle (etaf-bili--session-watch-handle session)
                 :audio (etaf-bili--session-watch-audio-ref session)
                 :volume (etaf-bili--session-watch-volume-ref session)
                 :speed (etaf-bili--session-watch-speed-ref session)
                 :autoplay t))))

(etaf-define-component etaf-bili--watch-studio-deck
    (&key session trans-rows pad-top gap-mid pad-bottom clock-w range-w
          total-cols compact playing audio-on vol spd sub-idx danmaku-on
          audio-only theater pip-active q-badge
          on-seek on-toggle on-prev on-next on-vol-delta on-toggle-audio
          on-open-quality on-cycle-speed on-toggle-sub on-toggle-danmaku
          on-toggle-audio-only on-toggle-theater on-toggle-fullscreen
          on-toggle-pip on-open-mpv)
  "Spacious, de-boxed studio transport deck for Standard & Theater Watch."
  :render
  (etaf-view
   (column :width 'stretch :height (list 'lh trans-rows) :item-gap '(lh 0)
           :padding '((lh 0) (ch 2))
           :background-color (etaf-bili-color :panel2)
           :border-top (etaf-bili--border (etaf-bili-color :line))
     (box :if pad-top :width 'stretch :height '(lh 1))
     (flex :width 'stretch :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 2))
       (box :width (list 'ch clock-w) :height '(lh 1) :flex-shrink 0
            :color (etaf-bili-color :ink)
         (text :ref etaf-bili--watch-time-ref
               :id (symbol-name etaf-bili--watch-time-ref)
               :font-weight 'bold
           (expr (etaf-bili--session-watch-time-text session))))
       (box :width (list 'ch range-w) :height '(lh 1)
         (etaf-ui-range :min 0 :max 100 :bar-height 22
                     :value (etaf-bili--session-watch-progress-ref session)
                     :fill-ref etaf-bili--watch-progress-fill-ref
                     :ref 'bili-watch-progress
                     :color (etaf-bili-color :accent)
                     :track-color (etaf-bili-color :panel3)
                     :label "拖动或点击进度条跳转"
                     :on-commit (lambda (pct)
                                  (let ((dur (etaf-bili--session-watch-duration session)))
                                    (when (> dur 0)
                                      (funcall on-seek (* dur (/ pct 100.0))))))))
       (box :width (list 'ch clock-w) :height '(lh 1) :flex-shrink 0
            :text-align 'right :color (etaf-bili-color :dim)
         (text :ref etaf-bili--watch-duration-ref
               :id (symbol-name etaf-bili--watch-duration-ref)
           (expr (etaf-bili--session-watch-duration-text session)))))
     (box :if gap-mid :width 'stretch :height '(lh 1))
     (flex :width 'stretch :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 1))
       (box :ref 'bili-watch-play :width '(ch 3) :height '(lh 1)
            :flex-shrink 0 :role 'button :tab-index 0 :pointer 'hand
            :background-color (etaf-bili-color :accent) :color "#FFFFFF"
            :font-weight 'bold :help-echo "播放 / 暂停 (SPC)"
            :on-press on-toggle
         (etaf-ui-icon :name (if playing 'pause 'play) :set 'svg :size 0.85
                       :min-width 3 :color "#FFFFFF"))
       (etaf-bili--watch-chip :icon 'previous :help "上一集 / 上一视频 (P)" :on-press on-prev)
       (etaf-bili--watch-chip :icon 'next :help "下一集 / 下一视频 (N)" :on-press on-next)
       (flex :height '(lh 1) :align-items 'center :flex-shrink 0
             :background-color (etaf-bili-color :panel3)
         (etaf-bili--watch-chip :if (not compact) :label "−"
                                :help "降低音量 ([ / ↓)"
                                :on-press (lambda () (funcall on-vol-delta -10)))
         (etaf-bili--watch-chip :label (if audio-on (format "♪ %3d%%" vol) "× 静音")
                                :active (not audio-on)
                                :accent-color (when audio-on (etaf-bili-color :ink))
                                :help "静音 (m) · 100% 即原声 0 dB 输出"
                                :on-press on-toggle-audio)
         (etaf-bili--watch-chip :if (not compact) :label "+"
                                :help "提高音量 (] / ↑)"
                                :on-press (lambda () (funcall on-vol-delta 10))))
       (box :flex-grow 1 :flex-basis '(ch 0))
       (etaf-bili--watch-chip :ref 'bili-watch-quality :label q-badge
                              :accent-color (etaf-bili-color :accent)
                              :help "切换画质与线路 (Q)" :on-press on-open-quality)
       (etaf-bili--watch-chip :label (format "%gx" spd) :active (/= spd 1)
                              :help "切换倍速 (+ / - / .)" :on-press on-cycle-speed)
       (etaf-bili--watch-chip :label "CC" :active (not (null sub-idx))
                              :help "开关 / 切换字幕 (c)" :on-press on-toggle-sub)
       (etaf-bili--watch-chip :if (not compact) :label "弹" :active danmaku-on
                              :help "开关原生画面弹幕 (d)" :on-press on-toggle-danmaku)
       (box :if (not compact) :width '(ch 1) :height '(lh 1) :color (etaf-bili-color :line)
         (text "│"))
       (etaf-bili--watch-chip :if (not compact) :label "听" :active audio-only
                              :help "纯音频后台模式 (A)" :on-press on-toggle-audio-only)
       (etaf-bili--watch-chip :if (>= total-cols 120) :label (if theater "侧栏" "宽屏")
                              :active theater :help "宽屏纯净剧场 (W)"
                              :on-press on-toggle-theater)
       (etaf-bili--watch-chip :ref 'bili-watch-fullscreen :label "全屏"
                              :help "纯净全屏 (f 网页全屏 / F 系统真全屏)"
                              :on-press on-toggle-fullscreen)
       (etaf-bili--watch-chip :if (not compact) :label "PiP" :active pip-active
                              :help "悬浮画中画 (v)" :on-press on-toggle-pip)
       (etaf-bili--watch-chip :label "mpv" :help "用外部 mpv 播放当前进度 (o)"
                              :on-press on-open-mpv))
     (box :if pad-bottom :width 'stretch :height '(lh 1)))))

(defun etaf-bili--quality-move-cursor (session source delta)
  "Move the quality picker cursor in SESSION by DELTA and update focus."
  (let* ((streams (plist-get source :streams))
         (cnt (length streams))
         (cref (etaf-bili--session-watch-quality-cursor-ref session))
         (cur (or (etaf-value cref) 0)))
    (when (> cnt 0)
      (let ((next (mod (+ cur delta) cnt)))
        (etaf-set-value cref next)
        (etaf-bili--watch-focus-ref
         (etaf-current-runtime)
         (intern (format "bili-quality-row-%d" next)))
        t))))

(etaf-define-component etaf-bili--watch-quality-dialog
    (&key session source open on-select-quality on-failover-cdn on-open-browser)
  "Quality & CDN Failover picker dialog with full keyboard navigation."
  :render
  (let ((close-fn
         (lambda ()
           (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil)))
        (confirm-fn
         (lambda ()
           (let* ((streams (plist-get source :streams))
                  (cur (or (etaf-value
                            (etaf-bili--session-watch-quality-cursor-ref session))
                           0))
                  (st (nth cur streams)))
             (when st (funcall on-select-quality st))))))
    (etaf-view
     (etaf-ui-dialog
      :open open :title "选择画质与线路" :width '(ch 50)
      :close-label nil :on-close close-fn
      :on-direction
      (lambda (dir)
        (if (and (memq dir '(up down))
                 (etaf-bili--quality-move-cursor
                  session source (if (eq dir 'down) 1 -1)))
            'handled
          'release))
      :keys
      (list (list "j" (lambda () (etaf-bili--quality-move-cursor session source 1)) "下一画质")
            (list "n" (lambda () (etaf-bili--quality-move-cursor session source 1)) "下一画质")
            (list "k" (lambda () (etaf-bili--quality-move-cursor session source -1)) "上一画质")
            (list "p" (lambda () (etaf-bili--quality-move-cursor session source -1)) "上一画质")
            (list "SPC" confirm-fn "确认切换选中画质")
            (list "f" on-failover-cdn "切换备用 CDN")
            (list "O" on-open-browser "在浏览器打开"))
      (etaf-bili--quality-list
       :session session :source source :on-select-quality on-select-quality)
      (slot :name 'footer
        (flex :width 'stretch :justify-content 'space-between :gap '((lh 0) (ch 1))
          (etaf-ui-button :label "切换备用 CDN" :variant 'secondary :on-press on-failover-cdn)
          (etaf-ui-button :label "浏览器 (O)" :variant 'ghost :on-press on-open-browser)
          (etaf-ui-button :label "关闭" :variant 'ghost :on-press close-fn)))))))

(defun etaf-bili--watch-geometry (session source layout fs-mode theater sub-idx buffering)
  "Compute Watch View metrics plist for SESSION, SOURCE, LAYOUT and modes."
  (let* ((fullscreen (and fs-mode t))
         (width-px (plist-get layout :width))
         (total-rows (max (if fullscreen 10 20)
                          (min (plist-get layout :rows)
                               (or (plist-get layout :raw-rows)
                                   (plist-get layout :rows)))))
         (cw (plist-get layout :cell-width))
         (lh (plist-get layout :cell-height))
         (total-cols (max (if fullscreen 24 64) (floor width-px cw)))
         (show-side (and (>= total-cols 120) (not theater) (not fullscreen)))
         (compact (< total-cols 96))
         (side-cols (cond ((not show-side) 0) ((>= total-cols 136) 42) (t 38)))
         (left-cols (- total-cols side-cols))
         (header-rows (cond (fullscreen 1) ((>= total-rows 30) 3) (t 1)))
         (top-strip-rows (cond (fullscreen 0) ((>= total-rows 34) 3) (t 1)))
         (body-rows (max 8 (- total-rows header-rows)))
         (sub-rows (if fullscreen
                       (if (and (not (null sub-idx)) (>= total-rows 9)) 1 0)
                     1))
         (pad-top (and (not fullscreen) (>= total-rows 36)))
         (gap-mid (and (not fullscreen) (>= total-rows 24)))
         (pad-bottom (and (not fullscreen) (>= total-rows 30)))
         (trans-rows (if fullscreen
                         (+ 2 (if (>= total-rows 14) 1 0) (if (>= total-rows 8) 1 0))
                       (+ 2 (if pad-top 1 0) (if gap-mid 1 0) (if pad-bottom 1 0))))
         (dur-sec (or (plist-get source :duration)
                      (etaf-bili--session-watch-duration session) 0))
         (clock-w (if (>= dur-sec 3600) 7 5))
         (stage-rows (max 4 (- body-rows top-strip-rows sub-rows trans-rows)))
         (stage-cols (if fullscreen left-cols (max 20 (- left-cols 2))))
         (q-label (or (plist-get source :quality-label) "自动"))
         (audio-label (plist-get source :audio-label)))
    (list :fullscreen fullscreen :width-px width-px :total-rows total-rows
          :cw cw :lh lh :total-cols total-cols :show-side show-side
          :compact compact :side-cols side-cols :left-cols left-cols
          :header-rows header-rows :top-strip-rows top-strip-rows
          :body-rows body-rows :sub-rows sub-rows :trans-rows trans-rows
          :pad-top pad-top :gap-mid gap-mid :pad-bottom pad-bottom
          :clock-w clock-w :range-w (max 8 (- left-cols (+ 8 (* 2 clock-w))))
          :stage-rows stage-rows
          :canvas-size (etaf-bili--watch-canvas-fit source stage-cols stage-rows cw lh)
          :q-badge (if (and audio-label (not compact) (>= left-cols 102))
                       (format "%s · %s" q-label audio-label)
                     q-label)
          :show-engage (>= left-cols 88)
          :cinema-time (cond
                        (buffering (if (< total-cols 44) "···" "··· 缓冲中"))
                        ((>= total-cols 52)
                         (format "%s / %s"
                                 (etaf-bili--session-watch-time-text session)
                                 (etaf-bili--session-watch-duration-text session)))
                        ((>= total-cols 30)
                         (etaf-bili--session-watch-time-text session))
                        (t "")))))

(etaf-define-component etaf-bili--watch-view
    (&key session layout on-back on-toggle on-seek on-seek-by on-prev on-next
          on-toggle-audio on-vol-delta on-cycle-speed on-open-quality
          on-select-quality on-failover-cdn on-retry-play
          on-toggle-sub on-select-sub on-sub-filter on-toggle-danmaku
          on-dm-setting on-toggle-audio-only on-toggle-theater
          on-toggle-fullscreen on-toggle-frame-fullscreen on-exit-fullscreen
          on-toggle-pip on-pip-return on-open-mpv on-open-browser
          on-toggle-auto-next on-select-part on-play-related on-author
          on-like on-coin on-fav on-toview on-theme)
  "Spacious, cinema-grade responsive Watch View with zero-restart Fullscreen."
  :render
  (let* ((_ on-seek-by)
         (source (etaf-value (etaf-bili--session-watch-source-ref session)))
         (fs-mode (etaf-value (etaf-bili--session-watch-fullscreen-ref session)))
         (theater (etaf-value (etaf-bili--session-watch-theater-ref session)))
         (sub-idx (etaf-value (etaf-bili--session-watch-subtitle-index-ref session)))
         (buffering (etaf-value (etaf-bili--session-watch-buffering-ref session)))
         (g (etaf-bili--watch-geometry
             session source layout fs-mode theater sub-idx buffering))
         (fullscreen (plist-get g :fullscreen))
         (show-side (plist-get g :show-side))
         (drawer-open (etaf-bili--session-watch-drawer-ref session))
         (danmaku-on (etaf-value (etaf-bili--session-watch-danmaku-enabled-ref session)))
         (audio-only (etaf-value (etaf-bili--session-watch-audio-only-ref session)))
         (pip-active (etaf-value (etaf-bili--session-pip-active-ref session)))
         (playing (etaf-value (etaf-bili--session-watch-playing-ref session)))
         (play-err (etaf-value (etaf-bili--session-watch-play-error-ref session)))
         (audio-on (etaf-value (etaf-bili--session-watch-audio-ref session)))
         (vol (etaf-value (etaf-bili--session-watch-volume-ref session)))
         (spd (etaf-value (etaf-bili--session-watch-speed-ref session)))
         (q-open (etaf-value (etaf-bili--session-watch-quality-menu-ref session))))
    (etaf-view
     (column :ref 'bili-watch-shell :position 'relative
             :width (list 'px (plist-get g :width-px))
             :height (list 'lh (plist-get g :total-rows))
             :item-gap '(lh 0) :overflow 'hidden
             :background-color (etaf-bili-color :panel2) :color (etaf-bili-color :ink)
       (etaf-bili--watch-header
        :if (not fullscreen)
        :source source :compact (not show-side) :height (plist-get g :header-rows)
        :on-back on-back
        :on-drawer (lambda () (etaf-set-value drawer-open t))
        :on-theme on-theme)
       (etaf-bili--cinema-topbar
        :if fullscreen
        :source source :cols (plist-get g :total-cols) :fs-mode fs-mode
        :on-drawer (lambda () (etaf-set-value drawer-open t))
        :on-toggle-frame on-toggle-frame-fullscreen
        :on-toggle-pip on-toggle-pip
        :on-exit (or on-exit-fullscreen on-toggle-fullscreen))
       (flex :width 'stretch :height (list 'lh (plist-get g :body-rows))
             :align-items 'stretch
         (column :width (if show-side (list 'ch (plist-get g :left-cols)) 'stretch)
                 :height (list 'lh (plist-get g :body-rows))
                 :item-gap '(lh 0) :overflow 'hidden
           (etaf-bili--watch-creator-strip
            :if (not fullscreen)
            :session session :source source :height (plist-get g :top-strip-rows)
            :show-engage (plist-get g :show-engage) :buffering buffering
            :on-author on-author :on-like on-like :on-coin on-coin
            :on-fav on-fav :on-toview on-toview)
           (etaf-bili--watch-stage
            :session session :source source :left-cols (plist-get g :left-cols)
            :stage-rows (plist-get g :stage-rows)
            :canvas-size (plist-get g :canvas-size)
            :play-err play-err :audio-only audio-only :pip-active pip-active
            :on-toggle on-toggle :on-retry-play on-retry-play
            :on-failover-cdn on-failover-cdn :on-open-mpv on-open-mpv
            :on-pip-return on-pip-return :on-toggle-pip on-toggle-pip)
           (box :if (> (plist-get g :sub-rows) 0) :width 'stretch :height '(lh 1)
                :padding '((lh 0) (ch 2)) :text-align 'center
                :overflow 'hidden :wrap-mode 'none
                :background-color "#080A0F" :color "#F4F6FA"
             (text :ref etaf-bili--watch-subtitle-ref
                   :id (symbol-name etaf-bili--watch-subtitle-ref)
               (expr (etaf-bili--session-watch-subtitle-text session))))
           (etaf-bili--cinema-deck
            :if fullscreen
            :px-w (plist-get g :width-px) :cols (plist-get g :total-cols)
            :rows (plist-get g :total-rows) :cw (plist-get g :cw) :gap-mid t
            :playing playing :buffering buffering :audio-on audio-on :vol vol :spd spd
            :cc-on (not (null sub-idx)) :dm-on danmaku-on
            :quality-label (plist-get g :q-badge)
            :progress-ref (etaf-bili--session-watch-progress-ref session)
            :progress-fill-ref etaf-bili--watch-progress-fill-ref
            :progress-id 'bili-watch-progress
            :time-ref etaf-bili--watch-cinema-time-ref
            :time-text (plist-get g :cinema-time)
            :on-seek (lambda (pct)
                       (let ((dur (etaf-bili--session-watch-duration session)))
                         (when (> dur 0)
                           (funcall on-seek (* dur (/ pct 100.0))))))
            :on-toggle on-toggle :on-prev on-prev :on-next on-next
            :on-toggle-audio on-toggle-audio :on-vol-delta on-vol-delta
            :on-cycle-speed on-cycle-speed :on-open-quality on-open-quality
            :on-toggle-cc on-toggle-sub :on-toggle-dm on-toggle-danmaku)
           (etaf-bili--watch-studio-deck
            :if (not fullscreen)
            :session session :trans-rows (plist-get g :trans-rows)
            :pad-top (plist-get g :pad-top) :gap-mid (plist-get g :gap-mid)
            :pad-bottom (plist-get g :pad-bottom) :clock-w (plist-get g :clock-w)
            :range-w (plist-get g :range-w) :total-cols (plist-get g :total-cols)
            :compact (plist-get g :compact) :playing playing :audio-on audio-on
            :vol vol :spd spd :sub-idx sub-idx :danmaku-on danmaku-on
            :audio-only audio-only :theater theater :pip-active pip-active
            :q-badge (plist-get g :q-badge) :on-seek on-seek :on-toggle on-toggle
            :on-prev on-prev :on-next on-next :on-vol-delta on-vol-delta
            :on-toggle-audio on-toggle-audio :on-open-quality on-open-quality
            :on-cycle-speed on-cycle-speed :on-toggle-sub on-toggle-sub
            :on-toggle-danmaku on-toggle-danmaku
            :on-toggle-audio-only on-toggle-audio-only
            :on-toggle-theater on-toggle-theater
            :on-toggle-fullscreen on-toggle-fullscreen
            :on-toggle-pip on-toggle-pip :on-open-mpv on-open-mpv))
         (box :if show-side :width (list 'ch (plist-get g :side-cols))
              :height (list 'lh (plist-get g :body-rows))
              :border-left (etaf-bili--border (etaf-bili-color :line))
           (etaf-bili--watch-side-content
            :session session :source source
            :tab-ref (etaf-bili--session-watch-tab-ref session)
            :height (plist-get g :body-rows) :width (1- (plist-get g :side-cols))
            :tab-height (plist-get g :top-strip-rows)
            :on-select-part on-select-part :on-seek on-seek
            :on-select-sub on-select-sub :on-sub-filter on-sub-filter
            :on-play-related on-play-related
            :on-toggle-auto-next on-toggle-auto-next
            :on-toggle-danmaku on-toggle-danmaku :on-dm-setting on-dm-setting)))
       (etaf-ui-drawer :open drawer-open :title "视频信息与互动" :width '(ch 44)
                    :on-close (lambda () (etaf-set-value drawer-open nil))
         (etaf-bili--watch-side-content
          :session session :source source
          :tab-ref (etaf-bili--session-watch-tab-ref session)
          :height (max 16 (- (plist-get g :total-rows) 6)) :width 40 :tab-height 1
          :on-select-part (lambda (bvid cid)
                            (etaf-set-value drawer-open nil)
                            (funcall on-select-part bvid cid))
          :on-seek on-seek :on-select-sub on-select-sub :on-sub-filter on-sub-filter
          :on-play-related (lambda (bvid)
                             (etaf-set-value drawer-open nil)
                             (funcall on-play-related bvid))
          :on-toggle-auto-next on-toggle-auto-next
          :on-toggle-danmaku on-toggle-danmaku :on-dm-setting on-dm-setting))
       (etaf-bili--watch-quality-dialog
        :session session :source source :open q-open
        :on-select-quality on-select-quality
        :on-failover-cdn on-failover-cdn
        :on-open-browser on-open-browser)))))

(provide 'etaf-bili-watch)
;;; etaf-bili-watch.el ends here
