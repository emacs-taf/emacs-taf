;;; etaf-video-player-app.el --- Shell, bindings and entry points -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Application shell, root key bindings, palette integration, drag-and-drop,
;; and public entry points (`etaf-video-player-open', `open-file', `open-url',
;; `demo', `close') for `etaf-video-player'.

;;; Code:

(require 'cl-lib)
(require 'dnd)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-history)
(require 'etaf-video-player-views)
(require 'etaf-video-player-views-media)
(require 'etaf-video-player-views-studio)
(require 'etaf-video-player-model)
(require 'etaf-video-player-layout)
(require 'etaf-video-player-controls)
(require 'etaf-video-player-commands)
(require 'etaf-video-player-pip)

(defconst etaf-video-player--bindings
  '(("SPC" etaf-video-player-toggle-playback "播放／暂停")
    ("j" etaf-video-player--backward-command "后退 5 秒")
    ("l" etaf-video-player--forward-command "快进 5 秒")
    ("C-b" etaf-video-player--backward-long-command "后退 30 秒")
    ("C-f" etaf-video-player--forward-long-command "快进 30 秒")
    ("0" etaf-video-player--restart-command "从头播放")
    ("," etaf-video-player-step-back "逐帧后退")
    ("." etaf-video-player-step "逐帧前进")
    ("n" etaf-video-player-step "逐帧前进")
    ("+" etaf-video-player--speed-up-command "提高播放速度")
    ("=" etaf-video-player--speed-up-command "提高播放速度")
    ("-" etaf-video-player--speed-down-command "降低播放速度")
    ("DEL" etaf-video-player--speed-reset-command "恢复原速 1x")
    ("[" etaf-video-player--volume-down-command "降低音量")
    ("]" etaf-video-player--volume-up-command "提高音量")
    ("m" etaf-video-player--toggle-audio-command "静音开关")
    ("a" etaf-video-player--toggle-audio-command "静音开关")
    ("f" etaf-video-player-toggle-fullscreen "网页全屏（纯净影院）")
    ("F" etaf-video-player-toggle-frame-fullscreen "系统真全屏（整屏独占）")
    ("W" etaf-video-player-toggle-theater "切换剧场模式")
    ("v" etaf-video-player-toggle-pip "悬浮画中画 (PiP)")
    ("p" etaf-video-player-toggle-media-panel "开关左侧媒体栏")
    ("i" etaf-video-player-toggle-inspector "开关右侧控制/轨道/画面栏")
    (">" etaf-video-player-next "下一个视频")
    ("<" etaf-video-player-previous "上一个视频")
    ("K" etaf-video-player-move-up "队列中上移当前项")
    ("J" etaf-video-player-move-down "队列中下移当前项")
    ("c" etaf-video-player--subtitle-toggle-command "开关 / 加载字幕")
    ("z" etaf-video-player--subtitle-earlier-command "字幕提前 0.5 秒")
    ("x" etaf-video-player--subtitle-later-command "字幕延迟 0.5 秒")
    ("o" etaf-video-player-open-file "打开视频 / 目录 / .m3u")
    ("u" etaf-video-player-open-url "打开视频网址")
    ("C" etaf-video-player-cycle-render-mode "切换渲染方式")
    ("d" etaf-video-player-demo "播放测试画面")
    (:theme etaf-video-player--toggle-theme "切换深浅主题")
    (:close etaf-video-player-close "关闭播放器"))
  "Root keys of the player, as (KEY COMMAND LABEL).")

(defun etaf-video-player--palette-provider (runtime)
  "Contribute secondary player actions to `etaf-palette' for RUNTIME."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (etaf-video-player--buffer-player)))
        (list
         (list "跳转到指定时间 / 百分比" "video" #'etaf-video-player-goto-time)
         (list "切换音频轨道" "video" #'etaf-video-player-cycle-audio-track)
         (list "切换字幕轨道" "video" #'etaf-video-player-cycle-subtitle-track)
         (list "旋转画面 90°" "video" #'etaf-video-player-rotate)
         (list "复制当前时间戳" "video" #'etaf-video-player-copy-timestamp)
         (list "设置 A-B 循环起点" "video" #'etaf-video-player-set-ab-start)
         (list "设置或清除 A-B 终点" "video" #'etaf-video-player-set-ab-end)
         (list "添加当前时间书签" "video" #'etaf-video-player-add-bookmark)
         (list "下一章节" "video" #'etaf-video-player-next-chapter)
         (list "上一章节" "video" #'etaf-video-player-previous-chapter)
         (list "切换循环方式" "video" #'etaf-video-player-toggle-loop)
         (list "切换随机播放" "video" #'etaf-video-player-toggle-shuffle)
         (list "从队列移除当前项" "video" #'etaf-video-player--remove-current-command)
         (list "画面适配窗口" "video" #'etaf-video-player-fit)
         (list "保存当前画面截图" "video" #'etaf-video-player-save-screenshot))))))

(add-to-list 'etaf-palette-providers #'etaf-video-player--palette-provider)

(defun etaf-video-player--dnd-handle-uri (uri _action)
  "Handle dropped file URI (video, directory, .m3u or subtitle) in player."
  (let* ((path (dnd-get-local-file-name uri t))
         (ext (and path (file-name-extension path) (downcase (file-name-extension path))))
         (player (etaf-video-player--buffer-player)))
    (when (and path (file-exists-p path))
      (cond
       ((and ext (member ext etaf-video-player--sub-drop-extensions)
             player (not (etaf-video-player--player-welcome player)))
        (etaf-video-player-subtitle-load path))
       ((or (file-directory-p path) (file-readable-p path))
        (etaf-video-player-open (list :file path))))))
  'private)

(defun etaf-video-player--install-dnd (buffer)
  "Install buffer-local Finder/OS drag-and-drop handler on BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq-local dnd-protocol-alist
                  (cons '("^file:" . etaf-video-player--dnd-handle-uri)
                        dnd-protocol-alist)))))

(etaf-define-component etaf-video-player--shell (&key player)
  "Render the Welcome launcher or Cinema/Studio player shell for PLAYER."
  :bindings ((theme (etaf-video-player--player-theme-ref player)))
  :setup
  (etaf-theme-provide theme)
  :render
  (let* ((_palette (etaf-value theme))
         (layout (or (etaf-value (etaf-video-player--player-layout-ref player))
                     (ignore-errors (etaf-viewport))))
         (viewport-width (or (car-safe layout) 960))
         (viewport-rows (or (cdr-safe layout) 28)))
    (if (etaf-video-player--player-welcome player)
        (etaf-view
         (box :position 'relative :aria-label "视频播放器"
              :help "按 o 打开本地视频、目录或 .m3u 列表，按 u 打开网络流，或直接拖放文件到窗口。"
              :width (list 'px viewport-width)
              :height (list 'lh viewport-rows)
              :background-color (etaf-video-player-color :bg)
              :color (etaf-video-player-color :ink)
              :overflow 'hidden
           (etaf-video-player--view-welcome
            :mpv-available (etaf-video-mpv-available-p)
            :history-ref (etaf-video-player--player-history-ref player)
            :viewport-width viewport-width :viewport-rows viewport-rows
            :on-open-file (lambda () (call-interactively #'etaf-video-player-open-file))
            :on-open-url (lambda () (call-interactively #'etaf-video-player-open-url))
            :on-demo (lambda () (etaf-video-player-demo))
            :on-open-history (lambda (path)
                               (if (file-readable-p path)
                                   (etaf-video-player-open (list :file path))
                                 (message "文件不存在：%s" path)))
            :on-delete-history (lambda (path)
                                 (etaf-video-player-history-delete path)
                                 (etaf-set-value (etaf-video-player--player-history-ref player)
                                                 (etaf-video-player-history-recent 40)))
            :on-clear-history (lambda ()
                                (etaf-video-player-history-clear)
                                (etaf-set-value (etaf-video-player--player-history-ref player) nil))
            :on-toggle-theme (lambda () (etaf-video-player--toggle-theme))
            :on-help (lambda () (call-interactively #'etaf-help)))))
      (let* ((spec (etaf-value (etaf-video-player--player-spec-ref player)))
             (queue (etaf-value (etaf-video-player--player-queue-ref player)))
             (index (etaf-value (etaf-video-player--player-index-ref player)))
             (mode (etaf-value (etaf-video-player--player-mode-ref player)))
             (subtitle-on (etaf-value (etaf-video-player--player-subtitle-on-ref player)))
             (left-open (etaf-value (etaf-video-player--player-left-open-ref player)))
             (right-open (etaf-value (etaf-video-player--player-right-open-ref player)))
             (aspect-ov (etaf-value (etaf-video-player--player-aspect-ref player)))
             (pip-active (and (etaf-value (etaf-video-player--player-pip-active-ref player)) t))
             (fs-mode (etaf-value (etaf-video-player--player-fullscreen-ref player)))
             (fullscreen (and fs-mode t))
             (raw-columns (etaf-value (etaf-video-player--player-columns-ref player)))
             (raw-rows (etaf-value (etaf-video-player--player-rows-ref player)))
             (handle (etaf-video-player--player-handle player))
             (runtime (ignore-errors (etaf-current-runtime)))
             (cell (etaf-video-player--cell runtime))
             (budget (etaf-video-player--stage-budget
                      viewport-width viewport-rows cell left-open right-open fullscreen))
             (sidebar (plist-get budget :sidebar))
             (details (plist-get budget :details))
             (can-sidebar (plist-get budget :can-sidebar))
             (can-aside (plist-get budget :can-aside))
             (tier (plist-get budget :tier))
             (body-rows (plist-get budget :body-rows))
             (trans-rows (plist-get budget :trans-rows))
             (vp-cols (plist-get budget :cols))
             (stage-left-ch (plist-get budget :stage-left-ch))
             (stage-right-ch (plist-get budget :stage-right-ch))
             (caption-row (and subtitle-on
                               (not (eq (etaf-video-player--engine player) 'mpv))))
             (auto-grid (if (and (> viewport-width 0) (> viewport-rows 0))
                            (etaf-video-player--fit-grid
                             spec mode (plist-get budget :stage-width-px)
                             body-rows cell caption-row aspect-ov)
                          (cons etaf-video-player--initial-columns
                                etaf-video-player--initial-rows)))
             (columns (or raw-columns (car auto-grid)))
             (canvas-rows (or raw-rows (cdr auto-grid)))
             (auto-origin (if (and (> viewport-width 0) (> viewport-rows 0))
                              (etaf-video-player--center-in-stage
                               (cons columns canvas-rows)
                               (plist-get budget :stage-left-px)
                               etaf-video-player--stage-top-fallback
                               (plist-get budget :stage-width-px)
                               body-rows (car cell) caption-row)
                            (cons 0 etaf-video-player--stage-top-fallback)))
             (stage-origin (or (etaf-value (etaf-video-player--player-stage-ref player))
                               auto-origin))
             (stage-left-px (car stage-origin))
             (stage-top-rows (cdr stage-origin))
             (speed (etaf-video-player--player-speed-ref player))
             (loop (etaf-video-player--player-loop-ref player))
             (shuffle (etaf-video-player--player-shuffle-ref player))
             (volume (etaf-video-player--player-volume-ref player))
             (audio (etaf-video-player--player-audio-ref player))
             (ab (etaf-video-player--player-ab-ref player))
             (media (etaf-video-player--player-media-ref player))
             (duration (plist-get spec :duration))
             (stage-left (list 'ch stage-left-ch))
             (stage-width (list 'calc (list '- (list 'px viewport-width)
                                            (list 'ch (+ stage-left-ch stage-right-ch)))))
             (details-left (list 'calc (list '- (list 'px viewport-width)
                                             (list 'ch (+ etaf-video-player--aside-cols
                                                          etaf-video-player--gutter-cols)))))
             (transport-top (+ 1 body-rows))
             (footer-top (+ transport-top etaf-video-player--bar-rows))
             (subtitle-top (min (+ stage-top-rows canvas-rows) body-rows))
             (clk (or (etaf-video-player--player-clock-text player) "00:00"))
             (dur-str (or (etaf-video-player--player-duration-text player)
                          (etaf-video-player--clock duration)))
             (cinema-time (cond ((>= vp-cols 52) (format "%s / %s" clk dur-str))
                                ((>= vp-cols 30) clk)
                                (t ""))))
        (etaf-view
         (box :position 'relative
              :on-direction #'etaf-video-player--direction
              :on-dismiss (when fullscreen
                            (lambda () (etaf-video-player--exit-fullscreen player)))
              :aria-label "视频播放器"
              :help "单视频默认剧场全宽；按 p 开关媒体栏，按 i 开关控制/轨道/画面栏，按 W 切换剧场模式，按 f/F 切换全屏，按 v 切换画中画，按 : 打开命令面板调整音轨、字幕、A-B 循环与画面旋转。"
              :width (list 'px viewport-width)
              :height (list 'lh viewport-rows)
              :background-color (etaf-video-player-color :bg)
              :color (etaf-video-player-color :ink)
              :overflow 'hidden
           (etaf-video-player--view-header
            :if (not fullscreen)
            :position 'absolute :left '(px 0) :top '(lh 0)
            :width (list 'px viewport-width) :height '(lh 1)
            :title (etaf-video-player--title spec)
            :spec spec :media-ref media
            :status-kind-ref (etaf-video-player--player-status-kind-ref player)
            :status-ref etaf-video-player--hud-ref
            :status (etaf-video-player--player-hud-text player)
            :left-open sidebar :right-open details
            :can-sidebar can-sidebar :can-aside can-aside :tier tier
            :pip-active pip-active
            :on-toggle-left (lambda () (etaf-video-player-toggle-media-panel))
            :on-toggle-right (lambda () (etaf-video-player-toggle-inspector))
            :on-toggle-theater (lambda () (etaf-video-player-toggle-theater))
            :on-toggle-fullscreen (lambda () (etaf-video-player-toggle-fullscreen))
            :on-toggle-pip (lambda () (etaf-video-player-toggle-pip))
            :on-open-file (lambda () (call-interactively #'etaf-video-player-open-file))
            :on-toggle-theme (lambda () (etaf-video-player--toggle-theme))
            :on-help (lambda () (call-interactively #'etaf-help)))
           (etaf-video-player--view-cinema-topbar
            :if fullscreen
            :position 'absolute :left '(px 0) :top '(lh 0)
            :width (list 'px viewport-width) :height '(lh 1)
            :title (etaf-video-player--title spec)
            :index index :count (length queue)
            :cols vp-cols :fs-mode fs-mode
            :on-toggle-frame (lambda () (etaf-video-player-toggle-frame-fullscreen))
            :on-toggle-pip (lambda () (etaf-video-player-toggle-pip))
            :on-exit (lambda () (etaf-video-player--exit-fullscreen player)))
           (etaf-video-player--view-left-drawer
            :if sidebar :position 'absolute :left '(ch 0) :top '(lh 1)
            :width (list 'ch etaf-video-player--sidebar-cols)
            :height (list 'lh body-rows)
            :left-tab-ref (etaf-video-player--player-left-tab-ref player)
            :count (length queue)
            :entries (etaf-video-player--playlist-entries queue)
            :active index
            :total-label (etaf-video-player--queue-summary queue index)
            :filter-ref (etaf-video-player--player-queue-filter-ref player)
            :media-ref media
            :chapters-ref (etaf-video-player--player-chapters-ref player)
            :active-chapter-ref (etaf-video-player--player-active-chapter-ref player)
            :bookmarks-ref (etaf-video-player--player-bookmarks-ref player)
            :history-ref (etaf-video-player--player-history-ref player)
            :on-select-tab (lambda (tab)
                             (etaf-set-value (etaf-video-player--player-left-tab-ref player) tab)
                             (when (eq tab 'history)
                               (etaf-set-value (etaf-video-player--player-history-ref player)
                                               (etaf-video-player-history-recent 40))))
            :on-play (lambda (pos) (etaf-video-player-play-index pos))
            :on-enqueue (lambda () (call-interactively #'etaf-video-player-enqueue))
            :on-remove (lambda () (etaf-video-player--remove-current-command))
            :on-move-up (lambda () (etaf-video-player-move-up))
            :on-move-down (lambda () (etaf-video-player-move-down))
            :on-enqueue-siblings (lambda () (etaf-video-player-enqueue-siblings))
            :on-sort-queue (lambda () (etaf-video-player-sort-queue))
            :on-seek (lambda (sec) (etaf-video-player-seek sec))
            :on-bookmark-add (lambda () (call-interactively #'etaf-video-player-add-bookmark))
            :on-bookmark-remove (lambda (id)
                                  (etaf-video-player-bookmark-remove id)
                                  (let ((target (etaf-video-player--spec-target spec)))
                                    (etaf-set-value (etaf-video-player--player-bookmarks-ref player)
                                                    (and target (etaf-video-player-bookmarks target))))
                                  (etaf-video-player--flash player "已删除书签"))
            :on-history-open (lambda (path)
                               (if (file-readable-p path)
                                   (etaf-video-player-open (list :file path))
                                 (etaf-video-player--flash player "文件不存在：%s"
                                                           (file-name-nondirectory path))))
            :on-history-delete (lambda (path)
                                 (etaf-video-player-history-delete path)
                                 (etaf-set-value (etaf-video-player--player-history-ref player)
                                                 (etaf-video-player-history-recent 40)))
            :on-history-clear (lambda ()
                                (etaf-video-player-history-clear)
                                (etaf-set-value (etaf-video-player--player-history-ref player) nil)
                                (etaf-video-player--flash player "已清空观看历史")))
           (box :position 'absolute :left stage-left :top '(lh 1)
                :width stage-width :height (list 'lh body-rows)
                :overflow 'hidden :background-color (etaf-video-player-color :stage)
                :ref etaf-video-player--stage-ref
                :id (symbol-name etaf-video-player--stage-ref))
           (etaf-video-player--view-right-drawer
            :if details :position 'absolute :left details-left :top '(lh 1)
            :width (list 'ch etaf-video-player--aside-cols)
            :height (list 'lh body-rows)
            :right-tab-ref (etaf-video-player--player-right-tab-ref player)
            :title (etaf-video-player--title spec)
            :source (etaf-video-player--source-label spec)
            :spec spec :index index :count (length queue)
            :media-ref media
            :engine-ref (etaf-video-player--player-engine-ref player)
            :hwdec-ref (etaf-video-player--player-hwdec-ref player)
            :canvas (etaf-video-player--details-canvas
                     columns canvas-rows (etaf-video-player--frame player) mode
                     (etaf-value (etaf-video-player--player-backend-ref player)))
            :columns columns :rows canvas-rows :mode mode
            :speed-ref speed :ab-ref ab
            :stop-after-ref (etaf-video-player--player-stop-after-ref player)
            :tracks-ref (etaf-video-player--player-tracks-ref player)
            :audio-delay-ref (etaf-video-player--player-audio-delay-ref player)
            :subtitle-on-ref (etaf-video-player--player-subtitle-on-ref player)
            :subtitle-file-ref (etaf-video-player--player-subtitle-file-ref player)
            :subtitle-tracks-ref (etaf-video-player--player-subtitle-tracks-ref player)
            :subtitle-offset-ref (etaf-video-player--player-subtitle-offset-ref player)
            :subtitle-scale-ref (etaf-video-player--player-subtitle-scale-ref player)
            :secondary-sid-ref (etaf-video-player--player-secondary-sid-ref player)
            :aspect-ref (etaf-video-player--player-aspect-ref player)
            :rotate-ref (etaf-video-player--player-rotate-ref player)
            :mirror-ref (etaf-video-player--player-mirror-ref player)
            :deint-ref (etaf-video-player--player-deint-ref player)
            :brightness-ref (etaf-video-player--player-brightness-ref player)
            :contrast-ref (etaf-video-player--player-contrast-ref player)
            :saturation-ref (etaf-video-player--player-saturation-ref player)
            :on-select-tab (lambda (tab)
                             (etaf-set-value (etaf-video-player--player-right-tab-ref player) tab))
            :on-set-speed (lambda (sp) (etaf-video-player-set-speed sp))
            :on-set-a (lambda () (etaf-video-player-set-ab-start))
            :on-set-b (lambda () (etaf-video-player-set-ab-end))
            :on-clear-ab (lambda () (etaf-video-player-clear-ab))
            :on-toggle-stop-after (lambda () (etaf-video-player-toggle-stop-after-current))
            :on-step-back (lambda () (etaf-video-player-step-back))
            :on-step-fwd (lambda () (etaf-video-player-step))
            :on-screenshot (lambda () (etaf-video-player-save-screenshot))
            :on-copy-time (lambda () (etaf-video-player-copy-timestamp))
            :on-select-audio (lambda (id) (etaf-video-player-set-audio-track id))
            :on-shift-audio-delay (lambda (d) (etaf-video-player--shift-audio-delay player d))
            :on-reset-audio-delay (lambda ()
                                    (etaf-set-value (etaf-video-player--player-audio-delay-ref player) 0.0)
                                    (when (etaf-video-player--mpv-p player)
                                      (etaf-video-set-property (etaf-video-player--active-handle player) "audio-delay" 0.0))
                                    (etaf-video-player--flash player "音频延迟已重置"))
            :on-toggle-sub (lambda () (etaf-video-player--subtitle-toggle-command))
            :on-select-sub (lambda (id) (etaf-video-player-set-subtitle-track id))
            :on-select-secondary-sub (lambda (id) (etaf-video-player-set-secondary-subtitle id))
            :on-load-sub (lambda () (call-interactively #'etaf-video-player-subtitle-load))
            :on-shift-sub (lambda (delta) (etaf-video-player--subtitle-shift delta))
            :on-reset-sub (lambda ()
                            (etaf-set-value (etaf-video-player--player-subtitle-offset-ref player) 0.0)
                            (when (etaf-video-player--mpv-p player)
                              (etaf-video-set-property (etaf-video-player--active-handle player) "sub-delay" 0.0))
                            (etaf-video-player--flash player "字幕偏移已重置"))
            :on-scale-sub (lambda (d) (etaf-video-player--scale-subtitle player d))
            :on-set-aspect (lambda (a) (etaf-video-player--set-aspect player a))
            :on-set-rotate (lambda (deg) (etaf-video-player--set-rotate player deg))
            :on-toggle-mirror (lambda () (etaf-video-player--toggle-mirror player))
            :on-toggle-deint (lambda () (etaf-video-player--toggle-deinterlace player))
            :on-adjust-eq (lambda (prop d) (etaf-video-player--adjust-eq player prop d))
            :on-reset-video (lambda () (etaf-video-player--reset-video player))
            :on-set-mode (lambda (m) (etaf-video-player-set-render-mode m))
            :on-fit (lambda () (etaf-video-player-fit)))
           (flex :if pip-active :position 'absolute
                 :left stage-left :top '(lh 1)
                 :width stage-width :height (list 'lh body-rows)
                 :align-items 'center :justify-content 'center
                 :background-color (etaf-video-player-color :stage)
             (column :width (list 'ch (min 52 (max 24 (- (floor (plist-get budget :stage-width-px) (car cell)) 4))))
                     :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
                     :background-color (etaf-video-player-color :panel2)
                     :border (etaf-video-player--border (etaf-video-player-color :accent))
               (text :color (etaf-video-player-color :accent) :font-weight 'bold
                 "📺 正在悬浮画中画中播放")
               (text :color (etaf-video-player-color :ink)
                 (expr (etaf-video-player--title spec)))
               (text :color (etaf-video-player-color :muted)
                 "拖拽画中画边框可自由缩放；按 P 回到主窗口")
               (flex :gap '((lh 0) (ch 2))
                 (etaf-ui-button :label "回到主窗口 (P)" :variant 'primary
                              :on-press (lambda () (etaf-video-player--pip-return player)))
                 (etaf-ui-button :label "关闭画中画" :variant 'secondary
                              :on-press (lambda () (etaf-video-player--pip-close player t))))))
           (etaf-video :if (not pip-active)
                       :position 'absolute :ref 'video-canvas
                       :left (list 'px stage-left-px) :top (list 'lh stage-top-rows)
                       :src spec :mode mode :columns columns :rows canvas-rows
                       :speed speed :audio audio :volume volume
                       :device-pixel-ratio etaf-video-player-device-pixel-ratio
                       :display-fps etaf-video-player-display-fps
                       :autoplay t :handle handle
                       :on-press (lambda () (etaf-video-player-toggle-playback)))
           (box :if caption-row
                :position 'absolute :z-index 2
                :left stage-left :top (list 'lh subtitle-top)
                :width stage-width :height '(lh 1)
                :overflow 'hidden :text-align 'center
                :color (etaf-video-player-color :ink)
                :background-color (etaf-video-player-color :stage)
             (text :ref etaf-video-player--subtitle-ref
                   :id (symbol-name etaf-video-player--subtitle-ref)
               (expr (let ((line (etaf-video-player--player-subtitle-text player)))
                       (if (and (stringp line) (not (string-empty-p line))) line " ")))))
           (etaf-video-player--view-cinema-deck
            :if fullscreen
            :position 'absolute :left '(px 0) :top (list 'lh transport-top)
            :width (list 'px viewport-width) :height (list 'lh trans-rows)
            :px-w viewport-width :cols vp-cols :rows viewport-rows :cw (car cell)
            :gap-mid t
            :playing-ref (etaf-video-player--player-playing-ref player)
            :audio-ref audio :volume-ref volume :speed-ref speed
            :subtitle-on-ref (etaf-video-player--player-subtitle-on-ref player)
            :progress-ref (etaf-video-player--player-progress-ref player)
            :progress-fill-ref etaf-video-player--progress-fill-ref
            :progress-id 'etaf-video-player-progress
            :time-ref etaf-video-player--cinema-time-ref
            :time-text cinema-time
            :on-seek (lambda (pct) (etaf-video-player--player-seek-percent player pct))
            :on-toggle (lambda () (etaf-video-player-toggle-playback))
            :on-prev (lambda () (etaf-video-player-previous))
            :on-next (lambda () (etaf-video-player-next))
            :on-toggle-audio (lambda ()
                               (etaf-video-player-set-audio
                                (not (etaf-video-player--audio player))))
            :on-vol-delta (lambda (d)
                            (etaf-video-player-set-volume
                             (max 0 (min 100 (+ (etaf-video-player--volume player) d)))))
            :on-cycle-speed (lambda () (etaf-video-player-cycle-speed))
            :on-toggle-sub (lambda () (etaf-video-player--subtitle-toggle-command)))
           (etaf-video-player--view-transport
            :if (not fullscreen)
            :position 'absolute :left '(px 0) :top (list 'lh transport-top)
            :width (list 'px viewport-width) :height (list 'lh etaf-video-player--bar-rows)
            :progress (etaf-video-player--player-progress-ref player)
            :playing-ref (etaf-video-player--player-playing-ref player)
            :time (etaf-video-player--player-clock-text player)
            :duration (or (etaf-video-player--player-duration-text player)
                          (etaf-video-player--clock duration))
            :time-ref etaf-video-player--time-ref
            :duration-ref etaf-video-player--duration-ref
            :volume-ref etaf-video-player--volume-ref
            :volume-text (etaf-video-player--player-volume-text player)
            :audio-ref audio
            :progress-fill-ref etaf-video-player--progress-fill-ref
            :speed speed :loop loop :shuffle shuffle :volume volume
            :ab-ref ab :subtitle-on-ref (etaf-video-player--player-subtitle-on-ref player)
            :on-toggle (lambda () (etaf-video-player-toggle-playback))
            :on-previous (lambda () (etaf-video-player-previous))
            :on-next (lambda () (etaf-video-player-next))
            :on-forward (lambda () (etaf-video-player--player-seek-relative player 5))
            :on-backward (lambda () (etaf-video-player--player-seek-relative player -5))
            :on-step (lambda () (etaf-video-player-step))
            :on-toggle-remaining (lambda ()
                                   (setf (etaf-video-player--player-show-remaining player)
                                         (not (etaf-video-player--player-show-remaining player)))
                                   (etaf-video-player--player-render player))
            :on-bookmark (lambda () (call-interactively #'etaf-video-player-add-bookmark))
            :on-ab-cycle (lambda () (etaf-video-player--ab-cycle-button player))
            :on-toggle-sub (lambda () (etaf-video-player--subtitle-toggle-command))
            :on-screenshot (lambda () (etaf-video-player-save-screenshot))
            :on-cycle-speed (lambda () (etaf-video-player-cycle-speed))
            :on-toggle-loop (lambda () (etaf-video-player-toggle-loop))
            :on-toggle-shuffle (lambda () (etaf-video-player-toggle-shuffle))
            :on-toggle-audio (lambda ()
                               (etaf-video-player-set-audio
                                (not (etaf-video-player--audio player))))
            :on-volume-preview (lambda (percent)
                                 (etaf-video-player--preview-volume player percent))
            :on-volume (lambda (percent) (etaf-video-player-set-volume percent))
            :on-seek-preview (lambda (percent)
                               (etaf-video-player--preview-seek player percent))
            :on-seek (lambda (percent) (etaf-video-player--player-seek-percent player percent))
            :tier tier)
           (etaf-video-player--view-footer
            :if (not fullscreen)
            :position 'absolute :left '(px 0) :top (list 'lh footer-top)
            :width (list 'px viewport-width) :height '(lh 1)
            :context-ref etaf-video-player--context-ref
            :context (or (etaf-video-player--player-context-text player) " ")
            :hints (pcase tier
                     ('compact etaf-video-player--hint-line-compact)
                     ('medium etaf-video-player--hint-line-medium)
                     (_ etaf-video-player--hint-line)))))))))

(defun etaf-video-player--view (player)
  "Return the mountable View of PLAYER."
  (etaf-view (etaf-video-player--shell :player player
                                       :keys etaf-video-player--bindings)))

(defun etaf-video-player--open-welcome ()
  "Open the player buffer on the empty Welcome / Continue Watching home screen."
  (let* ((player (etaf-video-player--player-create nil :welcome t))
         (buffer
          (etaf-app-open
           etaf-video-player--buffer-name (etaf-video-player--view player)
           :app 'etaf-video-player :state player :mode-line t
           :background (lambda ()
                         (plist-get (etaf-value
                                     (etaf-video-player--player-theme-ref player))
                                    :ui-shell-bg))
           :cursor nil
           :on-fit (lambda (_window) (etaf-video-player--fit player))
           :on-close (lambda () (etaf-video-player--player-close player)))))
    (setf (etaf-video-player--player-buffer player) buffer)
    (etaf-video-player--install-dnd buffer)
    (etaf-video-player--sync-layout player)
    buffer))

;;;###autoload
(defun etaf-video-player-open (&optional source)
  "Open the video player and return its buffer.
When SOURCE is nil (or called interactively), opens the Welcome and Continue
Watching launcher without starting a decoder.  SOURCE may also be a file name,
a directory of videos, a `.m3u'/`.m3u8' playlist, an HTTP(S) URL, or a plist."
  (interactive)
  (if (null source)
      (etaf-video-player--open-welcome)
    (let* ((hints (and (consp source) source))
           (speed (or (plist-get hints :speed) 1))
           (audio (if (plist-member hints :audio)
                      (plist-get hints :audio)
                    etaf-video-player-audio))
           (volume (or (plist-get hints :volume) etaf-video-player-volume))
           (mode (or (plist-get hints :mode) etaf-video-player-render-style))
           (loop (or (plist-get hints :loop) 'none))
           (shuffle (and (plist-get hints :shuffle) t))
           (layout-hint (plist-get hints :layout))
           (req-cols (plist-get hints :columns))
           (req-rows (plist-get hints :rows))
           (raw-sources (if (plist-member hints :playlist)
                            (plist-get hints :playlist)
                          (list source)))
           (sources (etaf-video-player--expand-sources raw-sources))
           (index (or (plist-get hints :index) 0))
           (queue (mapcar #'etaf-video-player--prepare-source sources)))
      (unless queue
        (user-error "A video player needs at least one item in its playlist"))
      (unless (and (integerp index) (<= 0 index) (< index (length queue)))
        (user-error "Playlist index is outside the queue: %S" index))
      (unless (memq mode '(image ascii color))
        (user-error "Render mode must be `image', `ascii' or `color': %S" mode))
      (unless (memq loop '(none all one))
        (user-error "Loop mode must be `none', `all' or `one': %S" loop))
      (unless (and (numberp speed) (> speed 0))
        (user-error "Playback speed must be a positive number: %S" speed))
      (unless (and (numberp volume) (<= 0 volume 100))
        (user-error "Audio volume must be between 0 and 100: %S" volume))
      (when (and (plist-member hints :columns)
                 (not (and (integerp req-cols) (> req-cols 0))))
        (user-error "Canvas columns must be a positive integer: %S" req-cols))
      (when (and (plist-member hints :rows)
                 (not (and (integerp req-rows) (> req-rows 0))))
        (user-error "Canvas rows must be a positive integer: %S" req-rows))
      (let* ((active-spec (etaf-video-player--probe-entry (nth index queue)))
             (queue (let ((copy (copy-sequence queue)))
                      (setf (nth index copy) active-spec)
                      copy))
             (resume-pos (etaf-video-player--resume-position active-spec))
             (initial-spec (if resume-pos
                               (append active-spec (list :start resume-pos))
                             active-spec))
             (explicit (or req-cols req-rows))
             (aspect (etaf-video-player--aspect active-spec))
             (init-cols (cond (req-cols req-cols)
                              (req-rows (etaf-video-player--columns-for-rows aspect req-rows))
                              (t nil)))
             (init-rows (cond (req-rows req-rows)
                              (req-cols (etaf-video-player--rows-for-columns aspect req-cols))
                              (t nil)))
             (drawers (etaf-video-player--initial-drawers layout-hint (length queue)))
             (player (etaf-video-player--player-create
                      queue :initial-spec initial-spec
                      :speed speed :audio audio :volume volume :mode mode
                      :columns init-cols :rows init-rows
                      :index index :loop loop :shuffle shuffle
                      :left-open (car drawers) :right-open (cdr drawers)
                      :pip-view-fn (lambda (p _w)
                                     (etaf-view (etaf-video-player--pip-view :player p)))
                      :pip-title-fn (lambda (p)
                                      (etaf-video-player--title (etaf-video-player--spec p)))
                      :pip-theme-fn #'etaf-video-player--pip-theme-colors
                      :on-pip-close #'etaf-video-player--pip-on-close
                      :on-pip-return #'etaf-video-player--pip-on-return)))
        (setf (etaf-video-player--player-explicit-grid player) (and explicit t))
        (etaf-video-player--player-adopt-subtitle player active-spec)
        (let ((buffer
               (etaf-app-open
                etaf-video-player--buffer-name (etaf-video-player--view player)
                :app 'etaf-video-player :state player :mode-line t
                :background (lambda ()
                              (plist-get (etaf-value
                                          (etaf-video-player--player-theme-ref player))
                                         :ui-shell-bg))
                :cursor nil
                :on-fit (lambda (_window) (etaf-video-player--fit player))
                :on-close (lambda () (etaf-video-player--player-close player)))))
          (setf (etaf-video-player--player-buffer player) buffer)
          (etaf-video-player--install-dnd buffer)
          (condition-case problem
              (progn
                (etaf-video-player--sync-layout player)
                (etaf-video-player--load-track-extras player active-spec)
                (when resume-pos
                  (message "从 %s 继续播放" (etaf-video-player--clock resume-pos)))
                (etaf-video-player--start-timer player)
                buffer)
            ((error)
             (etaf-app-close buffer)
             (signal (car problem) (cdr problem)))))))))

;;;###autoload
(defun etaf-video-player-open-file (file)
  "Play local video FILE, directory of videos, or .m3u/.m3u8 playlist."
  (interactive
   (list (read-file-name "Video file, directory or .m3u: " nil default-directory
                         (confirm-nonexistent-file-or-buffer))))
  (etaf-video-player-open (list :file file)))

;;;###autoload
(defun etaf-video-player-open-url (url)
  "Play HTTP(S) stream or yt-dlp supported video URL with sound."
  (interactive "sVideo URL: ")
  (etaf-video-player-open (list :url url)))

;;;###autoload
(defun etaf-video-player-demo ()
  "Play the built-in generated 30 second test pattern."
  (interactive)
  (etaf-video-player-open '(:demo)))

(defun etaf-video-player-close ()
  "Close the video player in the current buffer."
  (interactive)
  (etaf-video-player--current t)
  (etaf-app-close))

(setq etaf-media-open-video-function #'etaf-video-player-open)

(provide 'etaf-video-player-app)
;;; etaf-video-player-app.el ends here
