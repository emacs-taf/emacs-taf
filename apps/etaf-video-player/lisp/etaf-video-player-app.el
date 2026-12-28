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

(defvar etaf-video-player-map (make-sparse-keymap)
  "Root static keymap for `etaf-video-player' buffers.")

(etaf-define-keymap etaf-video-player-map
  "Root static keymap for `etaf-video-player' buffers."
  :group "视频播放器"
  ("SPC" #'etaf-video-player-toggle-playback "播放／暂停")
  ("k" #'etaf-video-player-toggle-playback "播放／暂停")
  ("j" #'etaf-video-player-backward "快退")
  ("l" #'etaf-video-player-forward "快进")
  ("M-j" #'etaf-video-player-backward-fine "精细快退")
  ("M-l" #'etaf-video-player-forward-fine "精细快进")
  ("C-b" #'etaf-video-player-backward-long "大幅快退")
  ("C-f" #'etaf-video-player-forward-long "大幅快进")
  ("0" #'etaf-video-player-restart "从头播放")
  ("," #'etaf-video-player-step-back "逐帧后退")
  ("." #'etaf-video-player-step "逐帧前进")
  ("n" #'etaf-video-player-step "逐帧前进")
  ("M-," #'etaf-video-player-previous-subtitle "上一句字幕／歌词")
  ("M-k" #'etaf-video-player-replay-subtitle "复读当前句字幕／歌词")
  ("M-." #'etaf-video-player-next-subtitle "下一句字幕／歌词")
  ("+" #'etaf-video-player-speed-up "提高播放速度")
  ("=" #'etaf-video-player-speed-up "提高播放速度")
  ("-" #'etaf-video-player-speed-down "降低播放速度")
  ("DEL" #'etaf-video-player-speed-reset "恢复原速 1x")
  ("[" #'etaf-video-player-volume-down "降低音量")
  ("]" #'etaf-video-player-volume-up "提高音量")
  ("m" #'etaf-video-player-toggle-mute "静音开关")
  ("a" #'etaf-video-player-toggle-mute "静音开关")
  ("f" #'etaf-video-player-toggle-fullscreen "网页全屏（纯净影院）")
  ("F" #'etaf-video-player-toggle-frame-fullscreen "系统真全屏（整屏独占）")
  ("W" #'etaf-video-player-toggle-theater "切换剧场模式")
  ("v" #'etaf-video-player-toggle-pip "悬浮画中画 (PiP)")
  ("p" #'etaf-video-player-toggle-media-panel "开关左侧媒体栏")
  ("i" #'etaf-video-player-toggle-inspector "开关右侧控制/轨道/画面栏")
  (">" #'etaf-video-player-next "下一条媒体")
  ("<" #'etaf-video-player-previous "上一条媒体")
  ("K" #'etaf-video-player-move-up "队列中上移当前项")
  ("J" #'etaf-video-player-move-down "队列中下移当前项")
  ("c" #'etaf-video-player-toggle-subtitle "开关 / 加载字幕或歌词")
  ("z" #'etaf-video-player-subtitle-earlier "字幕提前 0.5 秒")
  ("x" #'etaf-video-player-subtitle-later "字幕延迟 0.5 秒")
  ("o" #'etaf-video-player-open-file "打开媒体 / 目录 / .m3u")
  ("u" #'etaf-video-player-open-url "打开媒体网址")
  ("C" #'etaf-video-player-cycle-render-mode "切换渲染方式")
  ("d" #'etaf-video-player-demo "播放测试画面")
  (:theme #'etaf-video-player-toggle-theme "切换深浅主题")
  (:close #'etaf-video-player-close "关闭播放器"))

(defun etaf-video-player--palette-provider (runtime)
  "Contribute secondary player actions to `etaf-palette' for RUNTIME."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (etaf-video-player--buffer-player)))
        (list
         (list "跳转到指定时间 / 百分比" "video" #'etaf-video-player-goto-time)
         (list "复读当前句字幕 / 歌词" "video" #'etaf-video-player-replay-subtitle)
         (list "上一句字幕 / 歌词" "video" #'etaf-video-player-previous-subtitle)
         (list "下一句字幕 / 歌词" "video" #'etaf-video-player-next-subtitle)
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

;;; Modular Shell Sub-Components & Geometry Helpers

(defun etaf-video-player--safe-viewport ()
  "Read `(etaf-viewport)' when inside an active runtime, else nil."
  (when (etaf-current-runtime)
    (condition-case nil
        (etaf-viewport)
      (etaf-runtime-error nil))))

(etaf-define-component etaf-video-player--shell-welcome
    (&key player viewport-width viewport-rows)
  "Render the empty Welcome / Continue Watching shell stage."
  :render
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
      :on-toggle-theme #'etaf-video-player-toggle-theme
      :on-help (lambda () (call-interactively #'etaf-help))))))

(defun etaf-video-player--shell-geometry (player viewport-width viewport-rows)
  "Compute layout geometry plist for PLAYER at VIEWPORT-WIDTH x VIEWPORT-ROWS."
  (let* ((spec (etaf-value (etaf-video-player--player-spec-ref player)))
         (mode (etaf-value (etaf-video-player--player-mode-ref player)))
         (subtitle-on (etaf-value (etaf-video-player--player-subtitle-on-ref player)))
         (left-open (etaf-value (etaf-video-player--player-left-open-ref player)))
         (right-open (etaf-value (etaf-video-player--player-right-open-ref player)))
         (aspect-ov (etaf-value (etaf-video-player--player-aspect-ref player)))
         (fs-mode (etaf-value (etaf-video-player--player-fullscreen-ref player)))
         (fullscreen (and fs-mode t))
         (raw-columns (etaf-value (etaf-video-player--player-columns-ref player)))
         (raw-rows (etaf-value (etaf-video-player--player-rows-ref player)))
         (cell (etaf-video-player--cell (etaf-current-runtime)))
         (budget (etaf-video-player--stage-budget
                  viewport-width viewport-rows cell left-open right-open fullscreen))
         (body-rows (plist-get budget :body-rows))
         (vp-cols (plist-get budget :cols))
         (stage-left-ch (plist-get budget :stage-left-ch))
         (stage-right-ch (plist-get budget :stage-right-ch))
         (audio-p (etaf-video-player--spec-audio-p spec))
         (caption-row (and subtitle-on
                           (or audio-p
                               (not (eq (etaf-video-player--engine player) 'mpv)))))
         (stage-cols (max 1 (/ (plist-get budget :stage-width-px) (car cell))))
         (usable-body-rows (if (and caption-row
                                    (>= body-rows (if audio-p 2 3)))
                               (1- body-rows)
                             body-rows))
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
         (transport-top (+ 1 body-rows))
         (clk (or (etaf-video-player--player-clock-text player) "00:00"))
         (dur-str (or (etaf-video-player--player-duration-text player)
                      (etaf-video-player--clock (plist-get spec :duration)))))
    (list :spec spec :mode mode :fs-mode fs-mode :fullscreen fullscreen
          :cell cell :budget budget :body-rows body-rows
          :trans-rows (plist-get budget :trans-rows) :vp-cols vp-cols
          :sidebar (plist-get budget :sidebar) :details (plist-get budget :details)
          :can-sidebar (plist-get budget :can-sidebar) :can-aside (plist-get budget :can-aside)
          :tier (plist-get budget :tier) :caption-row caption-row
          :audio-p audio-p :stage-cols stage-cols :usable-body-rows usable-body-rows
          :columns columns :canvas-rows canvas-rows
          :stage-left-px (car stage-origin) :stage-top-rows (cdr stage-origin)
          :stage-left (list 'ch stage-left-ch)
          :stage-width (list 'calc (list '- (list 'px viewport-width)
                                         (list 'ch (+ stage-left-ch stage-right-ch))))
          :details-left (list 'calc (list '- (list 'px viewport-width)
                                          (list 'ch (+ etaf-video-player--aside-cols
                                                       etaf-video-player--gutter-cols))))
          :transport-top transport-top :dur-str dur-str
          :footer-top (+ transport-top etaf-video-player--bar-rows)
          :subtitle-top (if audio-p
                            (min (+ 1 usable-body-rows) body-rows)
                          (min (+ (cdr stage-origin) canvas-rows) body-rows))
          :cinema-time (cond ((>= vp-cols 52) (format "%s / %s" clk dur-str))
                             ((>= vp-cols 30) clk) (t "")))))

(etaf-define-component etaf-video-player--shell-left-drawer
    (&key player spec queue index body-rows)
  "Render the positioned left Media Drawer slot for PLAYER."
  :render
  (etaf-node
   'etaf-video-player--view-left-drawer
   (list :position 'absolute :left '(ch 0) :top '(lh 1)
         :width (list 'ch etaf-video-player--sidebar-cols) :height (list 'lh body-rows)
         :left-tab-ref (etaf-video-player--player-left-tab-ref player)
         :count (length queue) :entries (etaf-video-player--playlist-entries queue)
         :active index :total-label (etaf-video-player--queue-summary queue index)
         :filter-ref (etaf-video-player--player-queue-filter-ref player)
         :media-ref (etaf-video-player--player-media-ref player)
         :chapters-ref (etaf-video-player--player-chapters-ref player)
         :active-chapter-ref (etaf-video-player--player-active-chapter-ref player)
         :bookmarks-ref (etaf-video-player--player-bookmarks-ref player)
         :history-ref (etaf-video-player--player-history-ref player)
         :on-select-tab (lambda (tab)
                          (etaf-set-value (etaf-video-player--player-left-tab-ref player) tab)
                          (when (eq tab 'history)
                            (etaf-set-value (etaf-video-player--player-history-ref player)
                                            (etaf-video-player-history-recent 40))))
         :on-play #'etaf-video-player-play-index
         :on-enqueue (lambda () (call-interactively #'etaf-video-player-enqueue))
         :on-remove #'etaf-video-player--remove-current-command
         :on-move-up #'etaf-video-player-move-up
         :on-move-down #'etaf-video-player-move-down
         :on-enqueue-siblings #'etaf-video-player-enqueue-siblings
         :on-sort-queue #'etaf-video-player-sort-queue
         :on-seek #'etaf-video-player-seek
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
   nil))

(etaf-define-component etaf-video-player--shell-right-drawer
    (&key player spec queue index g)
  "Render the positioned right Studio Drawer slot for PLAYER."
  :render
  (let ((columns (plist-get g :columns))
        (canvas-rows (plist-get g :canvas-rows))
        (mode (plist-get g :mode)))
    (etaf-node
     'etaf-video-player--view-right-drawer
     (list :position 'absolute :left (plist-get g :details-left) :top '(lh 1)
           :width (list 'ch etaf-video-player--aside-cols)
           :height (list 'lh (plist-get g :body-rows))
           :right-tab-ref (etaf-video-player--player-right-tab-ref player)
           :title (etaf-video-player--title spec) :source (etaf-video-player--source-label spec)
           :spec spec :index index :count (length queue)
           :media-ref (etaf-video-player--player-media-ref player)
           :engine-ref (etaf-video-player--player-engine-ref player)
           :hwdec-ref (etaf-video-player--player-hwdec-ref player)
           :canvas (etaf-video-player--details-canvas
                    columns canvas-rows (etaf-video-player--frame player) mode
                    (etaf-value (etaf-video-player--player-backend-ref player)))
           :columns columns :rows canvas-rows :mode mode
           :speed-ref (etaf-video-player--player-speed-ref player)
           :ab-ref (etaf-video-player--player-ab-ref player)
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
           :on-select-tab (lambda (tab) (etaf-set-value (etaf-video-player--player-right-tab-ref player) tab))
           :on-set-speed #'etaf-video-player-set-speed
           :on-set-a #'etaf-video-player-set-ab-start
           :on-set-b #'etaf-video-player-set-ab-end
           :on-clear-ab #'etaf-video-player-clear-ab
           :on-toggle-stop-after #'etaf-video-player-toggle-stop-after-current
           :on-step-back #'etaf-video-player-step-back
           :on-step-fwd #'etaf-video-player-step
           :on-screenshot #'etaf-video-player-save-screenshot
           :on-copy-time #'etaf-video-player-copy-timestamp
           :on-select-audio #'etaf-video-player-set-audio-track
           :on-shift-audio-delay (lambda (d) (etaf-video-player--shift-audio-delay player d))
           :on-reset-audio-delay (lambda ()
                                   (etaf-set-value (etaf-video-player--player-audio-delay-ref player) 0.0)
                                   (when (etaf-video-player--mpv-p player)
                                     (etaf-video-set-property (etaf-video-player--active-handle player) "audio-delay" 0.0))
                                   (etaf-video-player--flash player "音频延迟已重置"))
           :on-toggle-sub #'etaf-video-player-toggle-subtitle
           :on-select-sub #'etaf-video-player-set-subtitle-track
           :on-select-secondary-sub #'etaf-video-player-set-secondary-subtitle
           :on-load-sub (lambda () (call-interactively #'etaf-video-player-subtitle-load))
           :on-shift-sub #'etaf-video-player--subtitle-shift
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
           :on-set-mode #'etaf-video-player-set-render-mode
           :on-fit #'etaf-video-player-fit)
     nil)))

(etaf-define-component etaf-video-player--shell-transport-dock
    (&key player viewport-width viewport-rows g)
  "Render either the fullscreen cinema HUD or the standard 3-zone transport."
  :render
  (let ((transport-top (plist-get g :transport-top))
        (audio (etaf-video-player--player-audio-ref player))
        (volume (etaf-video-player--player-volume-ref player))
        (speed (etaf-video-player--player-speed-ref player))
        (sub-ref (etaf-video-player--player-subtitle-on-ref player))
        (on-mute (lambda () (etaf-video-player-set-audio (not (etaf-video-player--audio player))))))
    (if (plist-get g :fullscreen)
        (etaf-node
         'etaf-video-player--view-cinema-deck
         (list :position 'absolute :left '(px 0) :top (list 'lh transport-top)
               :width (list 'px viewport-width) :height (list 'lh (plist-get g :trans-rows))
               :px-w viewport-width :cols (plist-get g :vp-cols)
               :rows viewport-rows :cw (car (plist-get g :cell)) :gap-mid t
               :playing-ref (etaf-video-player--player-playing-ref player)
               :audio-ref audio :volume-ref volume :speed-ref speed :subtitle-on-ref sub-ref
               :progress-ref (etaf-video-player--player-progress-ref player)
               :progress-fill-ref etaf-video-player--progress-fill-ref
               :progress-id 'etaf-video-player-progress
               :time-ref etaf-video-player--cinema-time-ref :time-text (plist-get g :cinema-time)
               :on-seek (lambda (pct) (etaf-video-player--player-seek-percent player pct))
               :on-toggle #'etaf-video-player-toggle-playback
               :on-prev #'etaf-video-player-previous :on-next #'etaf-video-player-next
               :on-toggle-audio on-mute
               :on-vol-delta (lambda (d)
                               (etaf-video-player-set-volume
                                (max 0 (min 100 (+ (etaf-video-player--volume player) d)))))
               :on-cycle-speed #'etaf-video-player-cycle-speed
               :on-toggle-sub #'etaf-video-player-toggle-subtitle)
         nil)
      (etaf-node
       'etaf-video-player--view-transport
       (list :position 'absolute :left '(px 0) :top (list 'lh transport-top)
             :width (list 'px viewport-width) :height (list 'lh etaf-video-player--bar-rows)
             :progress (etaf-video-player--player-progress-ref player)
             :playing-ref (etaf-video-player--player-playing-ref player)
             :time (etaf-video-player--player-clock-text player) :duration (plist-get g :dur-str)
             :time-ref etaf-video-player--time-ref :duration-ref etaf-video-player--duration-ref
             :volume-ref etaf-video-player--volume-ref :audio-ref audio
             :volume-text (etaf-video-player--player-volume-text player)
             :progress-fill-ref etaf-video-player--progress-fill-ref
             :speed speed :volume volume :subtitle-on-ref sub-ref
             :loop (etaf-video-player--player-loop-ref player)
             :shuffle (etaf-video-player--player-shuffle-ref player)
             :ab-ref (etaf-video-player--player-ab-ref player)
             :on-toggle #'etaf-video-player-toggle-playback
             :on-previous #'etaf-video-player-previous :on-next #'etaf-video-player-next
             :on-forward #'etaf-video-player-forward
             :on-backward #'etaf-video-player-backward
             :on-step #'etaf-video-player-step
             :on-toggle-remaining (lambda ()
                                    (setf (etaf-video-player--player-show-remaining player)
                                          (not (etaf-video-player--player-show-remaining player)))
                                    (etaf-video-player--player-render player))
             :on-bookmark (lambda () (call-interactively #'etaf-video-player-add-bookmark))
             :on-ab-cycle (lambda () (etaf-video-player--ab-cycle-button player))
             :on-toggle-sub #'etaf-video-player-toggle-subtitle
             :on-screenshot #'etaf-video-player-save-screenshot
             :on-cycle-speed #'etaf-video-player-cycle-speed
             :on-toggle-loop #'etaf-video-player-toggle-loop
             :on-toggle-shuffle #'etaf-video-player-toggle-shuffle
             :on-toggle-audio on-mute
             :on-volume-preview (lambda (pct) (etaf-video-player--preview-volume player pct))
             :on-volume #'etaf-video-player-set-volume
             :on-seek-preview (lambda (pct) (etaf-video-player--preview-seek player pct))
             :on-seek (lambda (pct) (etaf-video-player--player-seek-percent player pct))
             :tier (plist-get g :tier))
       nil))))

(etaf-define-component etaf-video-player--shell-pip-card (&key player spec g)
  "Render the in-stage Picture-in-Picture status card via `etaf-media-pip-shell'."
  :render
  (let* ((budget (plist-get g :budget))
         (cell (plist-get g :cell))
         (card-cols (min 54 (max 26 (- (floor (plist-get budget :stage-width-px) (car cell)) 4)))))
    (etaf-view
     (flex :position 'absolute :left (plist-get g :stage-left) :top '(lh 1)
           :width (plist-get g :stage-width) :height (list 'lh (plist-get g :body-rows))
           :align-items 'center :justify-content 'center
           :background-color (etaf-video-player-color :stage)
       (box :width (list 'ch card-cols)
         (etaf-media-pip-shell
          :title (etaf-video-player--title spec)
          :subtitle "拖拽画中画边框可自由缩放 · 按 P 回到主窗口"
          :status "悬浮画中画播放中"
          :playing (etaf-video-player--player-playing-ref player)
          :duration (plist-get spec :duration)
          :on-toggle #'etaf-video-player-toggle-playback
          :on-restore (lambda () (etaf-video-player--pip-return player))
          :on-close (lambda () (etaf-video-player--pip-close player t))
          :palette (etaf-video-player--pip-theme-colors)))))))

(etaf-define-component etaf-video-player--shell-topbar
    (&key player spec g viewport-width index count pip-active)
  "Render either the fullscreen cinema topbar or the standard player header."
  :render
  (if (plist-get g :fullscreen)
      (etaf-node
       'etaf-video-player--view-cinema-topbar
       (list :position 'absolute :left '(px 0) :top '(lh 0)
             :width (list 'px viewport-width) :height '(lh 1)
             :title (etaf-video-player--title spec) :index index :count count
             :cols (plist-get g :vp-cols) :fs-mode (plist-get g :fs-mode)
             :on-toggle-frame #'etaf-video-player-toggle-frame-fullscreen
             :on-toggle-pip #'etaf-video-player-toggle-pip
             :on-exit (lambda () (etaf-video-player--exit-fullscreen player)))
       nil)
    (etaf-node
     'etaf-video-player--view-header
     (list :position 'absolute :left '(px 0) :top '(lh 0)
           :width (list 'px viewport-width) :height '(lh 1)
           :title (etaf-video-player--title spec) :spec spec
           :media-ref (etaf-video-player--player-media-ref player)
           :status-kind-ref (etaf-video-player--player-status-kind-ref player)
           :status-ref etaf-video-player--hud-ref
           :status (etaf-video-player--player-hud-text player)
           :left-open (plist-get g :sidebar) :right-open (plist-get g :details)
           :can-sidebar (plist-get g :can-sidebar) :can-aside (plist-get g :can-aside)
           :tier (plist-get g :tier) :pip-active pip-active
           :on-toggle-left #'etaf-video-player-toggle-media-panel
           :on-toggle-right #'etaf-video-player-toggle-inspector
           :on-toggle-theater #'etaf-video-player-toggle-theater
           :on-toggle-fullscreen #'etaf-video-player-toggle-fullscreen
           :on-toggle-pip #'etaf-video-player-toggle-pip
           :on-open-file (lambda () (call-interactively #'etaf-video-player-open-file))
           :on-toggle-theme #'etaf-video-player-toggle-theme
           :on-help (lambda () (call-interactively #'etaf-help)))
     nil)))

(etaf-define-component etaf-video-player--shell (&key player)
  "Render the Welcome launcher or Cinema/Studio player shell for PLAYER."
  :bindings ((theme (etaf-video-player--player-theme-ref player)))
  :setup (etaf-theme-provide theme)
  :render
  (let* ((_palette (etaf-value theme))
         (layout (or (etaf-value (etaf-video-player--player-layout-ref player))
                     (etaf-video-player--safe-viewport)))
         (viewport-width (or (car-safe layout) 960))
         (viewport-rows (or (cdr-safe layout) 28)))
    (if (etaf-video-player--player-welcome player)
        (etaf-node 'etaf-video-player--shell-welcome
                   (list :player player :viewport-width viewport-width
                         :viewport-rows viewport-rows)
                   nil)
      (let* ((g (etaf-video-player--shell-geometry player viewport-width viewport-rows))
             (spec (plist-get g :spec))
             (queue (etaf-value (etaf-video-player--player-queue-ref player)))
             (index (etaf-value (etaf-video-player--player-index-ref player)))
             (pip-active (and (etaf-value (etaf-video-player--player-pip-active-ref player)) t))
             (fullscreen (plist-get g :fullscreen))
             (tier (plist-get g :tier)))
        (etaf-view
         (box :position 'relative :on-direction #'etaf-video-player--direction
              :on-dismiss (when fullscreen (lambda () (etaf-video-player--exit-fullscreen player)))
              :aria-label "视频播放器"
              :help "单视频默认剧场全宽；按 p 开关媒体栏，按 i 开关控制/轨道/画面栏，按 W 切换剧场模式，按 f/F 切换全屏，按 v 切换画中画，按 : 打开命令面板调整音轨、字幕、A-B 循环与画面旋转。"
              :width (list 'px viewport-width) :height (list 'lh viewport-rows)
              :background-color (etaf-video-player-color :bg)
              :color (etaf-video-player-color :ink) :overflow 'hidden
           (etaf-video-player--shell-topbar
            :player player :spec spec :g g :viewport-width viewport-width
            :index index :count (length queue) :pip-active pip-active)
           (etaf-video-player--shell-left-drawer
            :if (plist-get g :sidebar) :player player :spec spec
            :queue queue :index index :body-rows (plist-get g :body-rows))
           (box :position 'absolute :left (plist-get g :stage-left) :top '(lh 1)
                :width (plist-get g :stage-width) :height (list 'lh (plist-get g :body-rows))
                :overflow 'hidden :background-color (etaf-video-player-color :stage)
                :ref etaf-video-player--stage-ref :id (symbol-name etaf-video-player--stage-ref))
           (etaf-video-player--shell-right-drawer
            :if (plist-get g :details) :player player :spec spec :queue queue :index index :g g)
           (etaf-video-player--shell-pip-card :if pip-active :player player :spec spec :g g)
           (etaf-video :if (not pip-active) :position 'absolute :ref 'video-canvas
                       :left (list 'px (plist-get g :stage-left-px))
                       :top (list 'lh (plist-get g :stage-top-rows))
                       :src (if (plist-get g :audio-p)
                                (plist-put (copy-sequence spec) :audio-only t)
                              spec)
                       :mode (plist-get g :mode)
                       :columns (if (plist-get g :audio-p) 1 (plist-get g :columns))
                       :rows (if (plist-get g :audio-p) 1 (plist-get g :canvas-rows))
                       :speed (etaf-video-player--player-speed-ref player)
                       :audio (etaf-video-player--player-audio-ref player)
                       :volume (etaf-video-player--player-volume-ref player)
                       :device-pixel-ratio etaf-video-player-device-pixel-ratio
                       :display-fps etaf-video-player-display-fps :autoplay t
                       :handle (etaf-video-player--player-handle player)
                       :on-press #'etaf-video-player-toggle-playback)
           (etaf-video-player--view-audio-stage
            :if (and (not pip-active) (plist-get g :audio-p))
            :position 'absolute :left (plist-get g :stage-left) :top '(lh 1)
            :width (plist-get g :stage-width)
            :height (list 'lh (plist-get g :usable-body-rows))
            :title (etaf-video-player--title spec)
            :source (etaf-video-player--source-label spec)
            :media-ref (etaf-video-player--player-media-ref player)
            :stage-cols (plist-get g :stage-cols)
            :stage-rows (plist-get g :usable-body-rows)
            :on-toggle #'etaf-video-player-toggle-playback)
           (box :if (plist-get g :caption-row) :position 'absolute :z-index 2
                :left (plist-get g :stage-left) :top (list 'lh (plist-get g :subtitle-top))
                :width (plist-get g :stage-width) :height '(lh 1)
                :overflow 'hidden :text-align 'center
                :color (etaf-video-player-color :ink)
                :background-color (etaf-video-player-color :stage)
             (text :ref etaf-video-player--subtitle-ref
                   :id (symbol-name etaf-video-player--subtitle-ref)
               (expr (let ((line (etaf-video-player--player-subtitle-text player)))
                       (if (and (stringp line) (not (string-empty-p line))) line " ")))))
           (etaf-video-player--shell-transport-dock
            :player player :viewport-width viewport-width :viewport-rows viewport-rows :g g)
           (etaf-video-player--view-footer
            :if (not fullscreen) :position 'absolute :left '(px 0)
            :top (list 'lh (plist-get g :footer-top))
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
                                       :keymap 'etaf-video-player-map)))

(defun etaf-video-player--mount-buffer (player)
  "Mount PLAYER into `etaf-video-player--buffer-name' with DnD and hooks."
  (let ((buffer
         (etaf-app-open
          etaf-video-player--buffer-name (etaf-video-player--view player)
          :app 'etaf-video-player :state player :mode-line t :cursor nil
          :background (lambda ()
                        (plist-get (etaf-value (etaf-video-player--player-theme-ref player))
                                   :ui-shell-bg))
          :on-fit (lambda (_window) (etaf-video-player--fit player))
          :on-close (lambda () (etaf-video-player--player-close player)))))
    (setf (etaf-video-player--player-buffer player) buffer)
    (etaf-video-player--install-dnd buffer)
    buffer))

(defun etaf-video-player--open-welcome ()
  "Open the player buffer on the empty Welcome / Continue Watching home screen."
  (let* ((player (etaf-video-player--player-create nil :welcome t))
         (buffer (etaf-video-player--mount-buffer player)))
    (etaf-video-player--sync-layout player)
    buffer))

(defun etaf-video-player--parse-open-options (source)
  "Normalize and validate SOURCE and playback hints for `etaf-video-player-open'."
  (let* ((hints (and (consp source) source))
         (speed (or (plist-get hints :speed) 1))
         (audio (if (plist-member hints :audio) (plist-get hints :audio) etaf-video-player-audio))
         (volume (or (plist-get hints :volume) etaf-video-player-volume))
         (mode (or (plist-get hints :mode) etaf-video-player-render-style))
         (loop (or (plist-get hints :loop) 'none))
         (shuffle (and (plist-get hints :shuffle) t))
         (req-cols (plist-get hints :columns)) (req-rows (plist-get hints :rows))
         (raw-sources (if (plist-member hints :playlist) (plist-get hints :playlist) (list source)))
         (index (or (plist-get hints :index) 0))
         (queue (mapcar #'etaf-video-player--prepare-source
                        (etaf-video-player--expand-sources raw-sources))))
    (unless queue (user-error "A video player needs at least one item in its playlist"))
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
    (when (and (plist-member hints :columns) (not (and (integerp req-cols) (> req-cols 0))))
      (user-error "Canvas columns must be a positive integer: %S" req-cols))
    (when (and (plist-member hints :rows) (not (and (integerp req-rows) (> req-rows 0))))
      (user-error "Canvas rows must be a positive integer: %S" req-rows))
    (list :queue queue :index index :speed speed :audio audio :volume volume
          :mode mode :loop loop :shuffle shuffle :layout-hint (plist-get hints :layout)
          :req-cols req-cols :req-rows req-rows)))

;;;###autoload
(defun etaf-video-player-open (&optional source)
  "Open the video player and return its buffer.
When SOURCE is nil (or called interactively), opens the Welcome and Continue
Watching launcher without starting a decoder.  SOURCE may also be a file name,
a directory of videos, a `.m3u'/`.m3u8' playlist, an HTTP(S) URL, or a plist."
  (interactive)
  (if (null source)
      (etaf-video-player--open-welcome)
    (let* ((opts (etaf-video-player--parse-open-options source))
           (raw-queue (plist-get opts :queue)) (index (plist-get opts :index))
           (req-cols (plist-get opts :req-cols)) (req-rows (plist-get opts :req-rows))
           (active-spec (etaf-video-player--probe-entry (nth index raw-queue)))
           (queue (let ((copy (copy-sequence raw-queue))) (setf (nth index copy) active-spec) copy))
           (resume-pos (etaf-video-player--resume-position active-spec))
           (initial-spec (if resume-pos (append active-spec (list :start resume-pos)) active-spec))
           (aspect (etaf-video-player--aspect active-spec))
           (init-cols (cond (req-cols req-cols)
                            (req-rows (etaf-video-player--columns-for-rows aspect req-rows))))
           (init-rows (cond (req-rows req-rows)
                            (req-cols (etaf-video-player--rows-for-columns aspect req-cols))))
           (drawers (etaf-video-player--initial-drawers (plist-get opts :layout-hint) (length queue)))
           (player (etaf-video-player--player-create
                    queue :initial-spec initial-spec
                    :speed (plist-get opts :speed) :audio (plist-get opts :audio)
                    :volume (plist-get opts :volume) :mode (plist-get opts :mode)
                    :columns init-cols :rows init-rows :index index
                    :loop (plist-get opts :loop) :shuffle (plist-get opts :shuffle)
                    :left-open (car drawers) :right-open (cdr drawers)
                    :pip-view-fn (lambda (p _w) (etaf-view (etaf-video-player--pip-view :player p)))
                    :pip-title-fn (lambda (p) (etaf-video-player--title (etaf-video-player--spec p)))
                    :pip-theme-fn #'etaf-video-player--pip-theme-colors
                    :on-pip-close #'etaf-video-player--pip-on-close
                    :on-pip-return #'etaf-video-player--pip-on-return)))
      (setf (etaf-video-player--player-explicit-grid player) (and (or req-cols req-rows) t))
      (etaf-video-player--player-adopt-subtitle player active-spec)
      (let ((buffer (etaf-video-player--mount-buffer player)))
        (condition-case problem
            (progn
              (etaf-video-player--sync-layout player)
              (etaf-video-player--load-track-extras player active-spec)
              (when resume-pos (message "从 %s 继续播放" (etaf-video-player--clock resume-pos)))
              (etaf-video-player--start-timer player)
              buffer)
          ((error)
           (etaf-app-close buffer)
           (signal (car problem) (cdr problem))))))))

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
