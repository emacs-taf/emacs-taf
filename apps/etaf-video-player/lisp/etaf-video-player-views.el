;;; etaf-video-player-views.el --- Welcome, Cinema and Transport views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure presentation Components for the video player shell:
;; - Welcome / Continue Watching home stage when opened empty.
;; - Elevated header with media spec badges and live semantic status pill.
;; - Pure Fullscreen cinema top bar & 4-tier transport deck delegated to
;;   `etaf-media-watch-topbar' and `etaf-media-watch-hud'.
;; - Three-zone Transport Dock with tactile timeline and context footer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-media)

(defconst etaf-video-player--sidebar-cols 32
  "Width of the left media drawer in character cells.")
(defconst etaf-video-player--aside-cols 30
  "Width of the right studio drawer in character cells.")
(defconst etaf-video-player--gutter-cols 1
  "Gutter separating the stage from side drawers or window edges, in cells.")
(defconst etaf-video-player--sidebar-min-cols 96
  "Minimum viewport width in columns to display the left media drawer.")
(defconst etaf-video-player--aside-min-cols 128
  "Minimum viewport width in columns to display the right studio drawer.")
(defconst etaf-video-player--aside-min-body-rows 22
  "Minimum body rows required to display the right drawer cleanly.")
(defconst etaf-video-player--bar-rows 5
  "Rows reserved for the transport dock (padding, timeline, gap, controls).")
(defconst etaf-video-player--chrome-rows 7
  "Non-stage rows: header (1), transport dock (5) and context footer (1).")
(defconst etaf-video-player--stage-ref 'etaf-video-player-stage
  "Host reference of the video stage.")

(defun etaf-video-player--view-value (value)
  "Read display VALUE or reactive source inside its consuming Component."
  (if (or (etaf-ref-p value) (etaf-computed-p value)) (etaf-value value) value))

(defun etaf-video-player--border (color)
  "Return a 1px solid border in COLOR."
  (list '(px 1) 'solid color))

(defun etaf-video-player--fmt-clock (seconds)
  "Format SECONDS as `MM:SS' or `H:MM:SS', or `--:--' when nil."
  (if (numberp seconds)
      (let* ((whole (max 0 (floor seconds)))
             (hours (/ whole 3600))
             (minutes (/ (% whole 3600) 60))
             (rest (% whole 60)))
        (if (> hours 0)
            (format "%d:%02d:%02d" hours minutes rest)
          (format "%02d:%02d" minutes rest)))
    "--:--"))

(defun etaf-video-player--watch-palette ()
  "Return semantic color plist for shared `etaf-media-watch-*' HUD Components."
  (list :panel (etaf-video-player-color :panel2)
        :chip (etaf-video-player-color :panel3)
        :line (etaf-video-player-color :line)
        :hover (etaf-video-player-color :track)
        :ink (etaf-video-player-color :ink)
        :muted (etaf-video-player-color :muted)
        :accent (etaf-video-player-color :accent)
        :accent-soft (etaf-video-player-color :accent-soft)
        :accent-text (etaf-video-player-color :accent-text)))

(etaf-define-component etaf-video-player--pill
    (&key label active selected tone ref help on-press width)
  "Render a crisp single-row interactive pill with hover discipline.
ACTIVE marks a no-op/already-selected option (suppresses hover and hand
pointer); SELECTED marks an active toggle that can still be clicked off.
TONE is `accent', `solid', `ok', `warn', `surface' or `ghost'."
  :render
  (let* ((eff-tone (or tone (if (or active selected) 'accent 'ghost)))
         (tinted (memq eff-tone '(solid accent ok warn)))
         (fg (pcase eff-tone
               ('solid (etaf-video-player-color :accent-fg))
               ('accent (etaf-video-player-color :accent-text))
               ('ok (etaf-video-player-color :ok))
               ('warn (etaf-video-player-color :warn))
               ('surface (etaf-video-player-color :ink))
               (_ (etaf-video-player-color :muted))))
         (bg (pcase eff-tone
               ('solid (etaf-video-player-color :accent))
               ('accent (etaf-video-player-color :accent-soft))
               ('ok (etaf-video-player-color :ok-bg))
               ('warn (etaf-video-player-color :warn-bg))
               ('surface (etaf-video-player-color :panel3))
               (_ nil)))
         (hover-bg (unless (or active tinted)
                     (etaf-video-player-color :panel3)))
         (hover-fg (unless (or active tinted)
                     (etaf-video-player-color :ink))))
    (etaf-view
     (box :ref ref :role 'button :tab-index 0
          :aria-selected (and (or active selected) t)
          :height '(lh 1) :width (or width 'max-content) :flex-shrink 0
          :padding '((lh 0) (ch 1)) :text-align 'center
          :font-weight (if (or active selected (memq eff-tone '(solid accent))) 'bold 'normal)
          :color fg :background-color bg
          :pointer (unless active 'hand)
          :hover-style (when (and (not active) (or hover-bg hover-fg))
                         (append (when hover-bg (list :background-color hover-bg))
                                 (when hover-fg (list :color hover-fg))))
          :help-echo help :on-press on-press
       (text (expr label))))))

(etaf-define-component etaf-video-player--tab-item
    (&key label active ref help on-press)
  "Render one drawer tab item with calm active presentation."
  :view
  (box :ref ref :role 'tab :tab-index 0 :aria-selected (and active t)
       :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
       :height '(lh 1) :text-align 'center :overflow 'hidden
       :font-weight (if active 'bold 'normal)
       :color (etaf-video-player-color (if active :accent-text :muted))
       :background-color (when active (etaf-video-player-color :accent-soft))
       :pointer (unless active 'hand)
       :hover-style (unless active (list :color (etaf-video-player-color :ink)))
       :help-echo help :on-press on-press
    (text (expr label))))

;;; ---------------------------------------------------------------------------
;;; Welcome / Continue Watching Home Stage (when opened with no source)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-video-player--view-welcome-tips ()
  "Render the quick-start shortcut tips block on the Welcome card."
  :view
  (flex :flex-direction 'column :flex-shrink 0
    (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
      (text "快捷上手"))
    (box :height '(lh 1) :overflow 'hidden :color (etaf-video-player-color :dim)
      (text "• 拖放：支持直接把视频、音频、文件夹、.m3u 列表或 .srt/.lrc 字幕拖入此窗口"))
    (box :height '(lh 1) :overflow 'hidden :color (etaf-video-player-color :dim)
      (text (expr (format "• 播放：SPC/k 暂停 · j/l ±%gs · M-j/M-l ±%gs · M-,/M-k/M-. 按句复读"
                          etaf-video-player-seek-step
                          etaf-video-player-seek-fine-step))))
    (box :height '(lh 1) :overflow 'hidden :color (etaf-video-player-color :dim)
      (text "• 视图：p 媒体栏 · i 控制栏 · W 剧场 · f/F 全屏 · v 画中画 · : 命令面板"))))

(etaf-define-component etaf-video-player--view-welcome
    (&key mpv-available history-ref viewport-width viewport-rows
          on-open-file on-open-url on-demo on-open-history
          on-delete-history on-clear-history on-toggle-theme on-help)
  "Render the product-grade Welcome and Continue Watching launcher screen."
  :render
  (let* ((items (seq-take (or (etaf-video-player--view-value history-ref) nil) 6))
         (body-rows (max 1 (- viewport-rows 2)))
         (wide (>= viewport-width 900))
         (card-width (if wide '(ch 78) 'stretch))
         (engine-label (if mpv-available "● libmpv 就绪" "ffmpeg 引擎"))
         (engine-sub (if mpv-available
                         "libmpv 内核 · 硬件解码 · 多音轨 · 内嵌 / ASS / 双语字幕 · 支持 B 站 / YouTube 与文件拖放"
                       "ffmpeg 引擎 · 本地视频 / 目录 / HTTP(S) 流 / 外挂字幕 · 编译 libmpv 模块可解锁多轨与画面滤镜")))
    (etaf-view
     (flex :flex-direction 'column :width (list 'px viewport-width)
           :height (list 'lh viewport-rows) :overflow 'hidden
           :background-color (etaf-video-player-color :bg)
           :color (etaf-video-player-color :ink)
       (flex :height '(lh 1) :flex-shrink 0 :align-items 'center
             :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 2))
             :region '(:id header :label "顶栏" :key "t" :direct t
                           :number-mode activate :enter video-welcome-open)
             :background-color (etaf-video-player-color :panel2)
             :border-bottom (etaf-video-player--border (etaf-video-player-color :line))
         (etaf-ui-icon :name 'video :set 'svg :size 0.9 :min-width 2
                       :color (etaf-video-player-color :accent))
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
              :height '(lh 1) :overflow 'hidden :font-weight 'bold
           (text "视频播放器"))
         (box :height '(lh 1) :flex-shrink 0 :padding '((lh 0) (ch 1))
              :font-weight (if mpv-available 'bold 'normal)
              :background-color (etaf-video-player-color (if mpv-available :ok-bg :panel3))
              :color (etaf-video-player-color (if mpv-available :ok :muted))
           (text (expr engine-label)))
         (etaf-video-player--pill :ref 'video-open :label "+ 打开" :tone 'surface
                                  :help "打开视频文件、目录或 .m3u 列表 (o)"
                                  :on-press on-open-file)
         (etaf-video-player--pill :if wide :ref 'video-open-url :label "网络流" :tone 'surface
                                  :help "打开 HTTP(S) / B 站 / YouTube 网址 (u)"
                                  :on-press on-open-url)
         (etaf-video-player--pill :ref 'video-theme :label "明暗" :tone 'ghost
                                  :help "切换深浅主题 (T)" :on-press on-toggle-theme)
         (etaf-video-player--pill :ref 'video-help :label "?" :tone 'ghost
                                  :help "列出全部键位 (?)" :on-press on-help))
       (box :width 'stretch :height (list 'lh body-rows) :overflow 'scroll
            :padding (if wide '((lh 2) (ch 4)) '((lh 1) (ch 2)))
         (flex :width 'stretch :justify-content 'center
           (flex :flex-direction 'column :width card-width
                 :padding '((lh 2) (ch 3)) :gap '((lh 1) (ch 0))
                 :background-color (etaf-video-player-color :surface)
                 :border (etaf-video-player--border (etaf-video-player-color :line))
             (flex :flex-direction 'column :flex-shrink 0
               (box :height '(lh 1) :font-weight 'bold
                    :color (etaf-video-player-color :ink)
                 (text "ETAF 视频播放器"))
               (box :height '(lh 1) :overflow 'hidden
                    :color (etaf-video-player-color :muted)
                 (text (expr engine-sub))))
             (flex :height '(lh 1) :flex-shrink 0 :align-items 'center :gap '((lh 0) (ch 2))
               (etaf-video-player--pill :ref 'video-welcome-open
                                        :label "+ 打开视频或目录 (o)" :tone 'solid
                                        :help "选择本地视频文件、目录或 .m3u 播放列表 (o)"
                                        :on-press on-open-file)
               (etaf-video-player--pill :ref 'video-welcome-url
                                        :label "打开网络流 URL (u)" :tone 'surface
                                        :help "输入 HTTP(S) 视频流或网页视频链接 (u)"
                                        :on-press on-open-url)
               (etaf-video-player--pill :ref 'video-welcome-demo
                                        :label "测试画面 (d)" :tone 'ghost
                                        :help "播放内建测试信号 (d)"
                                        :on-press on-demo))
             (etaf-ui-divider)
             (flex :flex-direction 'column :flex-shrink 0 :gap '((lh 1) (ch 0))
               (flex :height '(lh 1) :flex-shrink 0 :align-items 'center
                     :justify-content 'space-between
                 (box :height '(lh 1) :font-weight 'bold
                      :color (etaf-video-player-color :muted)
                   (text "继续观看"))
                 (flex :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 2))
                   (box :if items :height '(lh 1) :color (etaf-video-player-color :dim)
                     (text "点击条目直接打开并断点续播"))
                   (etaf-video-player--pill :if items :ref 'video-welcome-clear
                                            :label "清空历史" :tone 'ghost
                                            :help "清空全部观看历史"
                                            :on-press on-clear-history)))
               (flex :if items :flex-direction 'column :gap '((lh 1) (ch 0))
                 (flex :for (rec items) :key (plist-get rec :path)
                       :width 'stretch :height '(lh 2) :align-items 'center
                       :gap '((lh 0) (ch 2)) :padding '((lh 0) (ch 2))
                       :background-color (etaf-video-player-color :panel2)
                       :border-left (list '(px 2) 'solid
                                          (etaf-video-player-color
                                           (if (equal rec (car items)) :accent :line)))
                   (flex :flex-direction 'column :height '(lh 2) :flex-grow 1 :min-width '(ch 0)
                         :role 'button :tab-index 0 :pointer 'hand
                         :help-echo (format "继续播放：%s" (plist-get rec :path))
                         :on-press (lambda () (funcall on-open-history (plist-get rec :path)))
                     (box :height '(lh 1) :overflow 'hidden
                          :font-weight (if (equal rec (car items)) 'bold 'normal)
                          :color (etaf-video-player-color :ink)
                          :hover-style (list :color (etaf-video-player-color :accent-text))
                       (text (expr (file-name-nondirectory (plist-get rec :path)))))
                     (box :height '(lh 1) :overflow 'hidden
                          :color (etaf-video-player-color :dim)
                       (text (expr (let* ((dir (file-name-directory (plist-get rec :path)))
                                          (short-dir (if dir
                                                         (abbreviate-file-name
                                                          (directory-file-name dir))
                                                       "本地"))
                                          (pos (plist-get rec :position))
                                          (dur (plist-get rec :duration)))
                                     (if (and (numberp dur) (> dur 0))
                                         (format "%s · 上次看到 %s / %s"
                                                 short-dir
                                                 (etaf-video-player--fmt-clock pos)
                                                 (etaf-video-player--fmt-clock dur))
                                       (format "%s · 上次看到 %s"
                                               short-dir
                                               (etaf-video-player--fmt-clock pos))))))))
                   (etaf-video-player--pill
                    :label (let* ((pos (plist-get rec :position))
                                  (dur (plist-get rec :duration))
                                  (pct (when (and (numberp dur) (> dur 0))
                                         (min 100 (round (* 100.0 (/ (float pos) dur)))))))
                             (if pct (format "%d%% ▶" pct) "续播 ▶"))
                    :tone (if (equal rec (car items)) 'accent 'surface)
                    :help "打开并从上次位置继续播放"
                    :on-press (lambda () (funcall on-open-history (plist-get rec :path))))
                   (etaf-video-player--pill :label "×" :tone 'ghost :help "移除此条记录"
                                            :on-press (lambda ()
                                                        (funcall on-delete-history
                                                                 (plist-get rec :path))))))
               (box :if (null items) :height '(lh 2) :padding '((lh 0) (ch 2))
                    :background-color (etaf-video-player-color :panel2)
                    :color (etaf-video-player-color :dim)
                 (text "暂无观看记录 · 直接拖放 Finder 中的视频/文件夹到此窗口，或按 o 打开")))
             (etaf-ui-divider)
             (etaf-video-player--view-welcome-tips))))
       (flex :height '(lh 1) :flex-shrink 0 :align-items 'center
             :justify-content 'space-between :gap '((lh 0) (ch 2)) :padding '((lh 0) (ch 2))
             :background-color (etaf-video-player-color :bg)
             :border-top (etaf-video-player--border (etaf-video-player-color :line))
         (box :height '(lh 1) :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
              :overflow 'hidden :color (etaf-video-player-color :muted)
           (text "就绪 · 拖放视频文件或按 o 打开本地视频 / 目录"))
         (box :height '(lh 1) :flex-shrink 0 :overflow 'hidden
              :color (etaf-video-player-color :dim)
           (text "o 打开 · u 网址 · d 演示 · T 主题 · : 命令 · ? 帮助 · q 关闭")))))))

;;; ---------------------------------------------------------------------------
;;; Header & Shared Watch Cinema Chrome
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-video-player--view-header-spec
    (&key media-ref spec)
  "Render concise media spec labels (resolution/fps or audio format)."
  :render
  (let* ((info (etaf-video-player--view-value media-ref))
         (audio-p (or (plist-get info :audio-only)
                      (plist-get spec :audio-only)
                      (plist-get spec :attached-pic)))
         (height (and (not audio-p)
                      (or (plist-get info :height) (plist-get spec :height))))
         (fps (and (not audio-p)
                   (or (plist-get info :fps) (plist-get spec :fps))))
         (codec (if audio-p
                    (plist-get info :audio-codec)
                  (plist-get info :video-codec)))
         (arate (and audio-p (plist-get info :audio-sample-rate)))
         (res-tag (cond ((and (numberp height) (>= height 2000)) "4K")
                        ((and (numberp height) (>= height 1400)) "2K")
                        ((and (numberp height) (>= height 1000)) "1080p")
                        ((and (numberp height) (>= height 700)) "720p")
                        ((and (numberp height) (> height 0)) (format "%dp" (round height)))))
         (spec-text (cond (audio-p
                           (if (and (numberp arate) (> arate 0))
                               (format "%.1f kHz" (/ (float arate) 1000.0))
                             "音频"))
                          ((and res-tag (numberp fps) (> fps 0))
                           (format "%s · %d fps" res-tag (round fps)))
                          (res-tag res-tag))))
    (etaf-view
     (flex :if (or spec-text codec) :height '(lh 1) :flex-shrink 0
           :align-items 'center :gap '((lh 0) (ch 1))
       (box :if spec-text :height '(lh 1) :flex-shrink 0
            :padding '((lh 0) (ch 1))
            :color (etaf-video-player-color :muted)
         (text (expr spec-text)))
       (box :if codec :height '(lh 1) :flex-shrink 0
            :padding '((lh 0) (ch 1))
            :color (etaf-video-player-color :muted)
         (text (expr codec)))))))

(etaf-define-component etaf-video-player--view-audio-stage
    (&key title source media-ref stage-cols stage-rows
          position left top width height on-toggle)
  "Render the responsive Now Playing stage card for audio-only tracks."
  :render
  (let* ((info (etaf-video-player--view-value media-ref))
         (display-title (or (plist-get info :tag-title) title "音频曲目"))
         (artist (plist-get info :artist))
         (album (plist-get info :album))
         (sub-line (cond ((and artist album) (format "%s · %s" artist album))
                         (artist artist)
                         (album album)
                         (t (or source "本地音频"))))
         (acodec (or (plist-get info :audio-codec)
                     (plist-get info :format-name)))
         (arate (plist-get info :audio-sample-rate))
         (abr (or (plist-get info :audio-bitrate) (plist-get info :bitrate)))
         (spec-parts
          (delq nil
                (list acodec
                      (and (numberp arate) (> arate 0)
                           (format "%.1f kHz" (/ (float arate) 1000.0)))
                      (and (numberp abr) (> abr 0)
                           (etaf-video-player-media-format-bitrate abr)))))
         (spec-line (if spec-parts
                        (mapconcat #'identity spec-parts " · ")
                      "本地音频流"))
         (cover (plist-get info :cover))
         (caps (etaf-display-capabilities))
         (pixels (plist-get caps :pixels))
         (cell-w (max 1 (or (plist-get caps :cell-width) 8)))
         (cell-h (max 1 (or (plist-get caps :cell-height) 16)))
         (show-cover (and pixels
                          (or (and (stringp cover) (file-readable-p cover))
                              (and (consp cover) (eq (car cover) 'image)))
                          (>= stage-rows 10) (>= stage-cols 44)))
         (art-rows (min 8 (max 5 (- stage-rows 4))))
         (art-cols (max 6 (round (/ (* (float art-rows) cell-h) cell-w))))
         (card-cols (min 66 (max 24 (- stage-cols 4))))
         (short (< stage-rows 6)))
    (etaf-view
     (flex :position (or position 'absolute)
           :left (or left '(ch 0)) :top (or top '(lh 1))
           :width (or width 'stretch) :height (or height (list 'lh stage-rows))
           :z-index 1 :overflow 'hidden
           :align-items 'center :justify-content 'center
           :background-color (etaf-video-player-color :stage)
           :on-press on-toggle
       (flex :if short :flex-direction 'column :width (list 'ch card-cols)
             :align-items 'center :overflow 'hidden
         (box :height '(lh 1) :width 'stretch :text-align 'center
              :overflow 'hidden :font-weight 'bold
              :color (etaf-video-player-color :ink)
           (text (expr display-title)))
         (box :if (>= stage-rows 3) :height '(lh 1) :width 'stretch
              :text-align 'center :overflow 'hidden
              :color (etaf-video-player-color :muted)
           (text (expr sub-line))))
       (flex :if (not short) :width (list 'ch card-cols)
             :align-items 'center :gap '((lh 0) (ch 3))
             :padding '((lh 1) (ch 3))
             :background-color (etaf-video-player-color :surface)
             :border (etaf-video-player--border (etaf-video-player-color :line))
         (box :if show-cover :width (list 'ch art-cols)
              :height (list 'lh art-rows) :flex-shrink 0 :overflow 'hidden
           (image :src cover :columns art-cols :rows art-rows))
         (flex :flex-direction 'column :flex-grow 1 :min-width '(ch 0)
               :gap '((lh 0) (ch 0)) :overflow 'hidden
           (flex :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 1))
             (etaf-ui-icon :if (not show-cover) :name 'music :set 'svg
                           :size 0.9 :min-width 2
                           :color (etaf-video-player-color :accent))
             (box :height '(lh 1) :flex-grow 1 :min-width '(ch 0)
                  :overflow 'hidden :font-weight 'bold
                  :color (etaf-video-player-color :ink)
               (text (expr display-title))))
           (box :height '(lh 1) :overflow 'hidden
                :color (etaf-video-player-color :muted)
             (text (expr sub-line)))
           (box :height '(lh 1) :overflow 'hidden
                :color (etaf-video-player-color :dim)
             (text (expr spec-line)))))))))

(etaf-define-component etaf-video-player--view-status-pill
    (&key status-kind-ref status-ref status)
  "Render the live semantic playback status pill in its own leaf scope."
  :render
  (let* ((kind (etaf-video-player--view-value status-kind-ref))
         (fg (pcase kind
               ('playing (etaf-video-player-color :ok))
               ('buffering (etaf-video-player-color :warn))
               ('error (etaf-video-player-color :danger))
               (_ (etaf-video-player-color :muted))))
         (bg (pcase kind
               ('playing (etaf-video-player-color :ok-bg))
               ('buffering (etaf-video-player-color :warn-bg))
               ('error (etaf-video-player-color :danger-bg))
               (_ (etaf-video-player-color :panel3)))))
    (etaf-view
     (box :height '(lh 1) :flex-shrink 0 :padding '((lh 0) (ch 1))
          :font-weight (if (memq kind '(playing error)) 'bold 'normal)
          :color fg :background-color bg
       (text :ref status-ref :id (symbol-name status-ref)
         (expr (etaf-video-player--view-value status)))))))

(etaf-define-component etaf-video-player--view-header
    (&key title spec media-ref status-kind-ref status-ref status
          left-open right-open can-sidebar can-aside tier pip-active
          on-toggle-left on-toggle-right on-toggle-theater
          on-toggle-fullscreen on-toggle-pip
          on-open-file on-toggle-theme on-help
          position left top width height)
  "Render the single-row elevated cinema header."
  :render
  (let ((wide (eq tier 'wide))
        (compact (eq tier 'compact))
        (theater (and (not left-open) (not right-open))))
    (etaf-view
     (flex :position (or position 'static) :left (or left '(px 0)) :top (or top '(lh 0))
           :width (or width 'stretch) :height (or height '(lh 1)) :align-items 'center
           :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 2))
           :region '(:id header :label "顶栏" :key "t" :direct t
                         :number-mode activate :enter video-theme)
           :background-color (etaf-video-player-color :panel2)
           :border-bottom (etaf-video-player--border (etaf-video-player-color :line))
       (etaf-ui-icon :name 'video :set 'svg :size 0.9 :min-width 2
                     :color (etaf-video-player-color :accent))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden :font-weight 'bold
         (text :color (etaf-video-player-color :ink)
           (expr (or title "未选择来源"))))
       (etaf-video-player--view-header-spec :if wide :media-ref media-ref :spec spec)
       (etaf-video-player--view-status-pill
        :status-kind-ref status-kind-ref :status-ref status-ref :status status)
       (etaf-video-player--pill
        :if (and (not compact) can-sidebar) :ref 'video-media-toggle
        :label "媒体" :selected left-open :tone (if left-open 'accent 'ghost)
        :help "开关左侧媒体栏 (p)" :on-press on-toggle-left)
       (etaf-video-player--pill
        :if (and (not compact) can-aside) :ref 'video-inspector-toggle
        :label "控制" :selected right-open :tone (if right-open 'accent 'ghost)
        :help "开关右侧控制、轨道与画面栏 (i)" :on-press on-toggle-right)
       (etaf-video-player--pill
        :if (and (not compact) (or can-sidebar can-aside)) :ref 'video-theater-toggle
        :label "剧场" :selected theater :tone (if theater 'accent 'ghost)
        :help "切换剧场模式 (W)" :on-press on-toggle-theater)
       (etaf-video-player--pill
        :if on-toggle-fullscreen :ref 'video-fullscreen-toggle
        :label "全屏" :tone 'ghost
        :help "纯净全屏 (f 网页全屏 / F 系统真全屏)" :on-press on-toggle-fullscreen)
       (etaf-video-player--pill
        :if (and (not compact) on-toggle-pip) :ref 'video-pip-toggle
        :label "PiP" :selected pip-active :tone (if pip-active 'accent 'ghost)
        :help "悬浮画中画 (v)" :on-press on-toggle-pip)
       (etaf-video-player--pill
        :if wide :ref 'video-open :label "+ 打开" :tone 'surface
        :help "打开视频文件、目录或 .m3u 列表 (o)" :on-press on-open-file)
       (etaf-video-player--pill
        :ref 'video-theme :label "明暗" :tone 'ghost
        :help "切换明暗主题 (T)" :on-press on-toggle-theme)
       (etaf-video-player--pill
        :ref 'video-help :label "?" :tone 'ghost
        :help "列出全部键位 (?)" :on-press on-help)))))

(etaf-define-component etaf-video-player--view-cinema-topbar
    (&key title index count cols fs-mode
          on-toggle-frame on-toggle-pip on-exit
          position left top width height)
  "Ultra-slim 1-row Pure Fullscreen top bar backed by `etaf-media-watch-topbar'."
  :render
  (let ((qbadge (when (> (or count 0) 1)
                  (format "%d / %d" (1+ (or index 0)) count))))
    (etaf-node
     'etaf-media-watch-topbar
     (list :title (or title "视频播放器") :badge qbadge
           :cols cols :fs-mode fs-mode
           :palette (etaf-video-player--watch-palette)
           :on-toggle-frame on-toggle-frame
           :on-toggle-pip on-toggle-pip :on-exit on-exit
           :frame-key "Z" :pip-key "P"
           :exit-help "退出全屏返回主界面 (W / Esc)"
           :ref-prefix "video-cinema"
           :position position :left left :top top :width width :height height)
     nil)))

(etaf-define-component etaf-video-player--view-cinema-deck
    (&key watch px-w cols rows cw playing-ref audio-ref volume-ref speed-ref
          subtitle-on-ref progress-ref progress-fill-ref progress-id
          time-ref time-text on-seek on-toggle on-prev on-next
          on-toggle-audio on-vol-delta on-cycle-speed on-toggle-sub
          gap-mid position left top width height)
  "Shared 4-tier transport deck backed by `etaf-media-watch-hud'."
  :render
  (etaf-node
   'etaf-media-watch-hud
   (list :watch watch :px-w px-w :cols cols :rows rows :cw cw :gap-mid gap-mid
         :palette (etaf-video-player--watch-palette)
         :playing (or playing-ref :auto) :buffering nil
         :audio-on (or audio-ref :auto) :volume (or volume-ref :auto)
         :speed (or speed-ref :auto) :cc-on subtitle-on-ref
         :progress-ref progress-ref :progress-fill-ref progress-fill-ref
         :progress-id progress-id :time-ref time-ref :time-text time-text
         :on-seek on-seek :on-toggle on-toggle
         :on-prev on-prev :on-next on-next
         :on-toggle-audio on-toggle-audio :on-vol-delta on-vol-delta
         :on-cycle-speed on-cycle-speed :on-toggle-cc on-toggle-sub
         :ref-prefix "video-cinema"
         :position position :left left :top top :width width :height height)
   nil))

;;; ---------------------------------------------------------------------------
;;; Modern 3-Zone Transport Dock and Context Footer
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-video-player--view-control
    (&key icon help on-press value ref)
  "Render a shared SVG icon button at standard line height."
  :view
  (etaf-ui-toggle-icon :value (or value nil) :off icon :on icon :set 'svg :size 0.9
                       :min-width 3 :color (etaf-video-player-color :muted)
                       :on-color (etaf-video-player-color :accent)
                       :ref ref :help-echo help :on-press on-press))

(etaf-define-component etaf-video-player--view-speed-button
    (&key speed on-cycle-speed)
  "Render the speed pill in its own leaf scope."
  :render
  (let ((val (etaf-video-player--view-value speed)))
    (etaf-view
     (etaf-video-player--pill
      :ref 'video-speed :label (format "%gx" val)
      :tone (if (= val 1) 'surface 'accent)
      :help "播放速度 (+ / - / Backspace)" :on-press on-cycle-speed))))

(etaf-define-component etaf-video-player--view-loop-button
    (&key loop on-toggle-loop)
  "Render the loop toggle icon in its own leaf scope."
  :render
  (let ((mode (etaf-video-player--view-value loop)))
    (etaf-view
     (etaf-ui-toggle-icon :value (not (eq mode 'none))
                          :off 'repeat
                          :on (if (eq mode 'one) 'repeat-one 'repeat)
                          :set 'svg :size 0.9 :min-width 3 :ref 'video-loop
                          :color (etaf-video-player-color :dim)
                          :on-color (etaf-video-player-color :accent)
                          :help-echo "循环方式 (L)" :on-press on-toggle-loop))))

(etaf-define-component etaf-video-player--view-ab-pill
    (&key ab-ref on-press)
  "Render the transport A-B loop indicator pill in its own leaf scope."
  :render
  (let* ((ab (etaf-video-player--view-value ab-ref))
         (a (car ab))
         (b (cdr ab)))
    (etaf-view
     (etaf-video-player--pill
      :ref 'video-ab :label (cond ((and a b) "A-B") (a "A→") (t "A-B"))
      :tone (if (or a b) 'warn 'surface)
      :help "A-B 区间循环 (A 设起点 / B 设终点 / 再按清除)"
      :on-press on-press))))

(etaf-define-component etaf-video-player--view-cc-pill
    (&key subtitle-on-ref on-press)
  "Render the transport CC subtitle toggle pill in its own leaf scope."
  :render
  (let ((on (etaf-video-player--view-value subtitle-on-ref)))
    (etaf-view
     (etaf-video-player--pill
      :ref 'video-cc :label "CC"
      :tone (if on 'accent 'surface)
      :help "开关字幕 (c) · 切换字幕轨 (V)" :on-press on-press))))

(etaf-define-component etaf-video-player--view-progress
    (&key time-ref duration-ref time duration progress progress-fill-ref
          on-seek-preview on-seek on-toggle-remaining)
  "Render a tactile controlled timeline with clickable remaining-time clock."
  :view
  (flex :position 'relative :width 'stretch :height '(lh 1)
        :gap '((lh 0) (ch 2)) :align-items 'center
    (box :width '(ch 7) :height '(lh 1) :flex-shrink 0 :text-align 'right
         :color (etaf-video-player-color :ink)
      (text :ref time-ref :id (symbol-name time-ref)
        (expr (etaf-video-player--view-value time))))
    (flex :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :height '(lh 1)
      (etaf-ui-range :min 0 :max 100 :value progress :bar-height 24
                  :fill-ref progress-fill-ref :ref 'etaf-video-player-progress
                  :label "播放进度，点击或拖动跳转"
                  :color (etaf-video-player-color :accent)
                  :track-color (etaf-video-player-color :track)
                  :on-change on-seek-preview :on-commit on-seek))
    (box :width '(ch 8) :height '(lh 1) :flex-shrink 0 :text-align 'right
         :role 'button :tab-index 0 :pointer 'hand
         :color (etaf-video-player-color :muted)
         :hover-style (list :color (etaf-video-player-color :ink))
         :help-echo "点击切换总时长 / 剩余时长"
         :on-press on-toggle-remaining
      (text :ref duration-ref :id (symbol-name duration-ref)
        (expr (etaf-video-player--view-value duration))))))

(etaf-define-component etaf-video-player--view-transport-buttons
    (&key playing on-toggle on-previous on-next on-forward on-backward on-step tier)
  "Keep primary transport targets centered and crisp across viewport tiers."
  :render
  (let ((wide (eq tier 'wide)))
    (etaf-view
     (flex :height '(lh 1) :width 'max-content :flex-shrink 0 :align-items 'center
           :justify-content 'center :gap '((lh 0) (ch 1))
       (etaf-video-player--view-control :icon 'previous :ref 'video-previous
         :help "上一条 (<)" :on-press on-previous)
       (etaf-video-player--view-control :icon 'chevron-left :ref 'video-backward
         :help (format "后退 %g 秒 (j)" etaf-video-player-seek-step)
         :on-press on-backward)
       (flex :width '(ch 3) :height '(lh 1) :align-items 'center :justify-content 'center
             :background-color (etaf-video-player-color :accent)
         (etaf-ui-toggle-icon :value playing :off 'play :on 'pause :set 'svg :size 0.9
                              :min-width 3
                              :color (etaf-video-player-color :accent-fg)
                              :on-color (etaf-video-player-color :accent-fg)
                              :ref 'video-play
                              :help-echo "播放 / 暂停 (SPC / k)" :on-press on-toggle))
       (etaf-video-player--view-control :icon 'chevron-right :ref 'video-forward
         :help (format "前进 %g 秒 (l)" etaf-video-player-seek-step)
         :on-press on-forward)
       (etaf-video-player--view-control :icon 'next :ref 'video-next
         :help "下一条 (>)" :on-press on-next)
       (etaf-video-player--pill :if wide :ref 'video-step :label "逐帧" :tone 'surface
                                :help "逐帧前进 (n / .)" :on-press on-step)))))

(etaf-define-component etaf-video-player--view-volume
    (&key audio volume volume-text volume-ref on-toggle-audio
          on-volume-preview on-volume tier)
  "Compose mute, tactile volume slider and retained percentage."
  :render
  (let ((slider-w (pcase tier ('wide '(ch 10)) ('medium '(ch 9)) (_ '(ch 8)))))
    (etaf-view
     (flex :position 'relative :height '(lh 1) :flex-shrink 0 :align-items 'center
           :justify-content 'end :gap '((lh 0) (ch 1))
       (etaf-ui-toggle-icon :value audio :off 'volume-mute :on 'volume
                            :set 'svg :size 0.9 :min-width 3 :ref 'video-audio
                            :color (etaf-video-player-color :dim)
                            :on-color (etaf-video-player-color :muted)
                            :help-echo "声音开关 (a / M)" :on-press on-toggle-audio)
       (flex :width slider-w :height '(lh 1) :flex-shrink 0
         (etaf-ui-range :min 0 :max 100 :value volume :step 1 :bar-height 22
                     :ref 'etaf-video-player-volume :fill-ref 'video-volume-fill
                     :label "音量，点击或拖动调节"
                     :color (etaf-video-player-color :accent)
                     :track-color (etaf-video-player-color :track)
                     :on-change on-volume-preview :on-commit on-volume))
       (box :width '(ch 4) :height '(lh 1) :flex-shrink 0 :text-align 'right
            :color (etaf-video-player-color :muted)
         (text :ref volume-ref :id (symbol-name volume-ref)
           (expr volume-text)))))))

(etaf-define-component etaf-video-player--view-transport
    (&key playing-ref time duration time-ref duration-ref volume-ref volume-text audio-ref
          progress progress-fill-ref speed loop shuffle volume ab-ref subtitle-on-ref
          on-toggle on-previous on-next on-forward on-backward on-step
          on-seek-preview on-seek on-toggle-remaining
          on-bookmark on-ab-cycle on-toggle-sub on-screenshot
          on-cycle-speed on-toggle-loop on-toggle-shuffle on-toggle-audio
          on-volume-preview on-volume tier
          position left top width height)
  "Render the 3-zone modern transport dock."
  :render
  (let ((compact (eq tier 'compact))
        (wide (eq tier 'wide)))
    (etaf-view
     (box :position (or position 'relative) :left (or left '(px 0)) :top (or top '(lh 0))
          :width (or width 'stretch) :height (or height (list 'lh etaf-video-player--bar-rows))
          :padding '((lh 1) (ch 2)) :background-color (etaf-video-player-color :panel2)
          :border-top (etaf-video-player--border (etaf-video-player-color :line))
          :region '(:id transport :label "播放控制" :key "b" :direct t
                        :number-mode activate :enter video-play)
       (flex :flex-direction 'column :height '(lh 3) :width 'stretch :gap '((lh 1) (ch 0))
         (etaf-video-player--view-progress :time time :time-ref time-ref
           :duration duration :duration-ref duration-ref
           :progress progress :progress-fill-ref progress-fill-ref
           :on-seek-preview on-seek-preview :on-seek on-seek
           :on-toggle-remaining on-toggle-remaining)
         (flex :height '(lh 1) :width 'stretch :align-items 'center
               :justify-content (if compact 'space-between 'start)
           (flex :if (not compact) :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :align-items 'center :gap '((lh 0) (ch 1))
             (etaf-video-player--pill :ref 'video-bookmark :label "书签" :tone 'surface
                                      :help "添加当前时间书签 (m)" :on-press on-bookmark)
             (etaf-video-player--view-ab-pill :ab-ref ab-ref :on-press on-ab-cycle)
             (etaf-video-player--view-cc-pill :subtitle-on-ref subtitle-on-ref
                                              :on-press on-toggle-sub)
             (etaf-video-player--pill :if wide :ref 'video-shot :label "截图" :tone 'surface
                                      :help "保存当前画面 PNG (S)" :on-press on-screenshot))
           (etaf-video-player--view-transport-buttons
            :playing playing-ref :tier tier
            :on-toggle on-toggle :on-previous on-previous :on-next on-next
            :on-forward on-forward :on-backward on-backward :on-step on-step)
           (flex :flex-grow (if compact 0 1) :flex-basis (if compact 'auto '(ch 0))
                 :min-width '(ch 0) :justify-content 'end :align-items 'center
                 :gap '((lh 0) (ch 1))
             (etaf-video-player--view-speed-button :speed speed
               :on-cycle-speed on-cycle-speed)
             (etaf-video-player--view-loop-button :if (not compact) :loop loop
               :on-toggle-loop on-toggle-loop)
             (etaf-video-player--view-control :if (not compact) :icon 'shuffle
               :value shuffle :ref 'video-shuffle
               :help "随机播放 (s)" :on-press on-toggle-shuffle)
             (etaf-video-player--view-volume :audio audio-ref :volume volume
               :volume-ref volume-ref :volume-text volume-text
               :on-toggle-audio on-toggle-audio
               :on-volume-preview on-volume-preview :on-volume on-volume
               :tier tier))))))))

(etaf-define-component etaf-video-player--view-footer
    (&key context-ref context hints position left top width height)
  "Render the low-noise bottom context and shortcut strip."
  :view
  (flex :position (or position 'static) :left (or left '(px 0)) :top (or top '(lh 0))
        :width (or width 'stretch) :height (or height '(lh 1))
        :align-items 'center :justify-content 'space-between
        :gap '((lh 0) (ch 2)) :padding '((lh 0) (ch 2))
        :background-color (etaf-video-player-color :bg)
        :border-top (etaf-video-player--border (etaf-video-player-color :line))
    (box :height '(lh 1) :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
         :overflow 'hidden :color (etaf-video-player-color :muted)
      (text :ref context-ref :id (symbol-name context-ref)
        (expr (etaf-video-player--view-value context))))
    (box :height '(lh 1) :flex-shrink 0 :overflow 'hidden
         :color (etaf-video-player-color :dim)
      (text (expr hints)))))

(provide 'etaf-video-player-views)
;;; etaf-video-player-views.el ends here
