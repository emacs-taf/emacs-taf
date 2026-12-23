;;; etaf-youtube-views.el --- Navigation chrome and root shell views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Root application shell (`etaf-youtube-app', `etaf-youtube-view'), top bar,
;; account menu/dialog, 8-destination sidebar and compact icon rail, persistent
;; audio-only mini-player footer, and auto-dismissing toast notification.
;; Delegates feed cards to `etaf-youtube-cards' and Watch routes to
;; `etaf-youtube-watch'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-store)
(require 'etaf-youtube-state)
(require 'etaf-youtube-player)
(require 'etaf-youtube-model)
(require 'etaf-youtube-login)
(require 'etaf-youtube-watch)
(require 'etaf-youtube-cards)

(etaf-ui-icon-set-register
 'etaf-youtube-brand
 '(:kind svg :viewbox (0 0 24 24) :inset 0
   :paths ((youtube . "<rect x='1' y='4' width='22' height='16' rx='5' fill='currentColor' stroke='none'/><path d='M10 8L17 12L10 16Z' fill='white' stroke='none'/>")
           (home . "<path d='M3 11L12 3L21 11M5 9V21H10V14H14V21H19V9' fill='none' stroke='currentColor' stroke-width='1.7' stroke-linejoin='round'/>")
           (shorts . "<path d='M15 2L6 7A4 4 0 0 0 6 14L8 15L5 17A3 3 0 0 0 8 22L18 16A4 4 0 0 0 18 9L16 8L18 7A3 3 0 0 0 15 2Z' fill='none' stroke='currentColor' stroke-width='1.5'/><path d='M10 9L15 12L10 15Z' fill='currentColor' stroke='none'/>")
           (subscriptions . "<path d='M7 3H17M5 6H19' stroke='currentColor' stroke-width='1.6'/><rect x='3' y='9' width='18' height='12' rx='2' fill='none' stroke='currentColor' stroke-width='1.6'/><path d='M10 12L15 15L10 18Z' fill='currentColor' stroke='none'/>")
           (history . "<path d='M4 8A9 9 0 1 1 3 14M3 3V9H9M12 7V12L16 15' fill='none' stroke='currentColor' stroke-width='1.7' stroke-linecap='round' stroke-linejoin='round'/>")
           (playlists . "<path d='M3 5H21M3 10H21M3 15H12M3 20H12' stroke='currentColor' stroke-width='1.7'/><path d='M16 14L22 18L16 22Z' fill='currentColor' stroke='none'/>")
           (watch-later . "<circle cx='12' cy='12' r='9' fill='none' stroke='currentColor' stroke-width='1.7'/><path d='M12 6V12L17 15' fill='none' stroke='currentColor' stroke-width='1.7'/>")
           (liked . "<path d='M7 10L12 3C15 3 14 7 13 9H19C21 9 21 11 20 14L18 21H7ZM3 10H7V21H3Z' fill='none' stroke='currentColor' stroke-width='1.5' stroke-linejoin='round'/>")
           (live . "<circle cx='12' cy='12' r='2' fill='currentColor' stroke='none'/><path d='M7 7A7 7 0 0 0 7 17M17 7A7 7 0 0 1 17 17M4 4A11 11 0 0 0 4 20M20 4A11 11 0 0 1 20 20' fill='none' stroke='currentColor' stroke-width='1.5'/>"))
   :fallback ((youtube . ">") (home . "H") (shorts . "S")
              (subscriptions . "=") (history . "C") (playlists . "L")
              (watch-later . "W") (liked . "+") (live . "O"))))

(defconst etaf-youtube--primary-nav
  '(("首页" home)
    ("Shorts" shorts)
    ("订阅内容" subscriptions)
    ("直播" live))
  "Primary navigation entries with label and view symbol.")

(defconst etaf-youtube--personal-nav
  '(("观看历史" history)
    ("播放列表" playlists)
    ("稍后观看" watch-later)
    ("喜欢的视频" liked))
  "Personal library navigation entries with label and view symbol.")

;;; ---------------------------------------------------------------------------
;;; Keymaps & Command Palette
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--shell-keys (view)
  "Return the root `:keys' table appropriate for VIEW."
  (if (eq view 'watch)
      (list
       (list "SPC" 'etaf-youtube-toggle-playback-command "播放 / 暂停")
       (list "k" 'etaf-youtube-toggle-playback-command "播放 / 暂停")
       (list "j" 'etaf-youtube-seek-back-10-command "快退 10 秒")
       (list "l" 'etaf-youtube-seek-forward-10-command "快进 10 秒")
       (list "0" 'etaf-youtube-seek-percent-0-command "跳转到 0%")
       (list "1" 'etaf-youtube-seek-percent-1-command "跳转到 10%")
       (list "2" 'etaf-youtube-seek-percent-2-command "跳转到 20%")
       (list "3" 'etaf-youtube-seek-percent-3-command "跳转到 30%")
       (list "4" 'etaf-youtube-seek-percent-4-command "跳转到 40%")
       (list "5" 'etaf-youtube-seek-percent-5-command "跳转到 50%")
       (list "6" 'etaf-youtube-seek-percent-6-command "跳转到 60%")
       (list "7" 'etaf-youtube-seek-percent-7-command "跳转到 70%")
       (list "8" 'etaf-youtube-seek-percent-8-command "跳转到 80%")
       (list "9" 'etaf-youtube-seek-percent-9-command "跳转到 90%")
       (list "," 'etaf-youtube-step-back-command "上一帧")
       (list "." 'etaf-youtube-step-forward-command "下一帧")
       (list "+" 'etaf-youtube-speed-up-command "加快倍速")
       (list "=" 'etaf-youtube-speed-up-command "加快倍速")
       (list "-" 'etaf-youtube-speed-down-command "减慢倍速")
       (list "]" 'etaf-youtube-volume-up-command "音量 +5")
       (list "[" 'etaf-youtube-volume-down-command "音量 -5")
       (list "m" 'etaf-youtube-mute-command "静音")
       (list "Q" 'etaf-youtube-quality-dialog-command "画质与线路选择")
       (list "c" 'etaf-youtube-cycle-captions-command "开关 / 切换字幕")
       (list "W" 'etaf-youtube-theater-command "切换宽屏剧场")
       (list "f" 'etaf-youtube-fullscreen-command "网页全屏（纯净影院）")
       (list "F" 'etaf-youtube-frame-fullscreen-command "系统真全屏（整屏独占）")
       (list "i" 'etaf-youtube-toggle-drawer-command "展开 / 收起工作台抽屉")
       (list "A" 'etaf-youtube-toggle-audio-only-command "纯音频后台模式")
       (list "v" 'etaf-youtube-toggle-pip-command "悬浮画中画 PiP")
       (list "N" 'etaf-youtube-next-video-command "队列下一条")
       (list "P" 'etaf-youtube-prev-video-command "队列上一条")
       (list "L" 'etaf-youtube-toggle-auto-next-command "自动连播开关")
       (list "M-n" 'etaf-youtube-next-chapter-command "下一章节")
       (list "M-p" 'etaf-youtube-prev-chapter-command "上一章节")
       (list "o" 'etaf-youtube-open-external "外部 mpv 播放")
       (list "O" 'etaf-youtube-open-in-browser "浏览器打开")
       (list "y" 'etaf-youtube-copy-org-link "复制带时间戳 Org 链接")
       (list "u" 'etaf-youtube-open-author-channel-command "进入作者频道")
       (list "b" 'etaf-youtube-back-command "返回列表")
       (list :theme 'etaf-youtube-theme-command "切换深浅外观")
       (list :refresh 'etaf-youtube-refresh-command "重新加载视频")
       (list "s" 'etaf-youtube-sidebar-command "折叠 / 展开侧栏")
       (list "RET" 'etaf-youtube-activate-command "激活聚焦控件"))
    (list
     (list "n" 'etaf-youtube-select-next-command "下一项")
     (list "p" 'etaf-youtube-select-prev-command "上一项")
     (list "SPC" 'etaf-youtube-toggle-playback-command "播放 / 暂停后台音频")
     (list "f" 'etaf-youtube-seek-forward-command "快进 5 秒")
     (list "b" 'etaf-youtube-seek-backward-command "快退 5 秒")
     (list "]" 'etaf-youtube-volume-up-command "音量 +5")
     (list "[" 'etaf-youtube-volume-down-command "音量 -5")
     (list "m" 'etaf-youtube-mute-command "静音")
     (list "s" 'etaf-youtube-sidebar-command "折叠 / 展开侧栏")
     (list "W" 'etaf-youtube-return-to-watch-command "回到当前观影页")
     (list :theme 'etaf-youtube-theme-command "切换深浅外观")
     (list :refresh 'etaf-youtube-refresh-command "刷新")
     (list "u" 'etaf-youtube-back-command "返回")
     (list "RET" 'etaf-youtube-activate-command "激活聚焦控件或打开选中项")
     (list :search 'etaf-youtube-focus-search "搜索或粘贴链接"))))

(defun etaf-youtube--palette-provider (runtime)
  "Contribute secondary YouTube actions to `etaf-palette'."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (let ((st (etaf-app-state)))
                     (and (listp st) (plist-get st :route)))))
        (list
         (list "画质与线路选择" "youtube" 'etaf-youtube-quality-dialog-command)
         (list "外部 mpv 播放" "youtube" 'etaf-youtube-open-external)
         (list "浏览器打开" "youtube" 'etaf-youtube-open-in-browser)
         (list "复制带时间戳 Org 链接" "youtube" 'etaf-youtube-copy-org-link)
         (list "进入作者频道" "youtube" 'etaf-youtube-open-author-channel-command)
         (list "纯音频后台模式" "youtube" 'etaf-youtube-toggle-audio-only-command)
         (list "自动连播开关" "youtube" 'etaf-youtube-toggle-auto-next-command))))))

(add-to-list 'etaf-palette-providers #'etaf-youtube--palette-provider)

;;; ---------------------------------------------------------------------------
;;; Root Application Shell
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube-app (&key model)
  "Render the YouTube application for MODEL and own its lifecycle."
  :bindings ((mode (plist-get model :theme-mode))
             (palette (plist-get model :palette))
             (viewport (etaf-computed (lambda () (etaf-viewport))))
             (metrics (etaf-computed (lambda () (etaf-display-metrics))))
             (route (plist-get model :route))
             (sidebar (plist-get model :sidebar))
             (message (plist-get model :message))
             (audio-only (plist-get model :audio-only))
             (account-menu (plist-get model :account-menu))
             (colors (etaf-computed
                      (lambda () (etaf-youtube-colors (etaf-value mode))))))
  :setup
  (progn
    (etaf-theme-provide palette)
    (etaf-watch mode
                (lambda (m _old)
                  (etaf-youtube--write model :palette
                                       (etaf-youtube-theme-defaults m)))
                :immediate t :name 'etaf-youtube-palette)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme palette :mode mode
                            :modes etaf-youtube--surface-modes))
    (etaf-on-mounted
     (lambda ()
       (when-let* ((rt (etaf-current-runtime))
                   (buf (etaf-runtime-buffer rt)))
         (unless (plist-get model :buffer)
           (etaf-youtube--set model :buffer buf)))
       (etaf-youtube--bind-pip-hooks model)
       (etaf-youtube--configure-watch model)
       (let ((view (plist-get (etaf-youtube--read model :route) :view)))
         (when (and (not (eq view 'watch))
                    (eq 'idle (plist-get (etaf-youtube--read model :feed-status) :state)))
           (etaf-youtube-refresh model)))))
    (etaf-on-unmounted
     (lambda () (etaf-youtube-destroy model))))
  :render
  (let* ((vp (etaf-value viewport))
         (met (etaf-value metrics))
         (cell (etaf-youtube--display-cell met))
         (columns (etaf-youtube--columns vp met))
         (rows (max 12 (or (cdr-safe vp) 40)))
         (watch-vp (list (or (car-safe vp) (* columns (car cell)))
                         rows (car cell) (cdr cell)))
         (cur-mode (etaf-value mode))
         (c (etaf-value colors))
         (view (plist-get (etaf-value route) :view))
         (narrow (<= columns 88))
         (sidebar-visible (and (etaf-value sidebar) (> columns 88)))
         (rail-visible (and narrow (etaf-value sidebar)))
         (content-columns (- columns (cond (sidebar-visible 24)
                                           (rail-visible 6)
                                           (t 0))))
         (show-audio-bar (and (not (eq view 'watch)) (etaf-value audio-only))))
    (etaf-view
     (flex :flex-direction 'column :width '(vw 100) :height '(vh 100)
           :position 'relative :background-color (plist-get c :bg)
           :color (plist-get c :ink) :overflow 'hidden
           :region (list :id etaf-youtube-region-shell :label "应用" :key ?z)
           :keys (etaf-youtube--shell-keys view)
           :on-dismiss (when (eq view 'watch)
                         (lambda () (etaf-youtube--escape model)))
       (etaf-youtube--watch-view
        :if (eq view 'watch)
        :model model :mode cur-mode :viewport watch-vp)
       (etaf-youtube-topbar
        :if (not (eq view 'watch))
        :model model :colors c :columns columns)
       (flex :if (not (eq view 'watch))
             :flex-direction 'row :flex-grow 1 :flex-basis '(lh 0)
             :min-height '(lh 0) :overflow 'hidden
             :background-color (plist-get c :bg)
         (etaf-youtube-sidebar :model model :colors c :columns columns
                               :active sidebar-visible)
         (etaf-youtube-sidebar-rail :model model :colors c :active rail-visible)
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(px 0)
              :height 'stretch :min-height '(lh 0) :overflow 'scroll
              :background-color (plist-get c :bg)
              :ref 'etaf-youtube-content
              :region (list :id etaf-youtube-region-content :label "内容" :key ?t
                            :direct t :number-mode 'activate
                            :neighbors (list :left etaf-youtube-region-sidebar))
           (etaf-youtube-list :model model :colors c
                              :columns content-columns :metrics met)))
       (etaf-youtube-audio-bar
        :if show-audio-bar :model model :colors c :columns columns)
       (etaf-youtube-account-dialog
        :open (etaf-value account-menu) :model model :colors c)
       (etaf-youtube-toast
        :if (etaf-value message) :model model :message (etaf-value message)
        :colors c :columns columns :watch-p (eq view 'watch)
        :has-side (and (eq view 'watch) (>= columns 120)
                       (not (etaf-value (plist-get model :theater)))
                       (not (etaf-value (plist-get model :fullscreen)))))))))

;;; ---------------------------------------------------------------------------
;;; Topbar & Account Menu
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube-topbar (&key model colors columns)
  "Render the elevated 3-row feed topbar with anchored brand, search and account."
  :bindings ((query (plist-get model :query))
             (account (plist-get model :account))
             (mode (plist-get model :theme-mode)))
  :render
  (let* ((small (<= columns 72))
         (tiny (<= columns 48))
         (left-width (cond (tiny '(ch 6)) (small '(ch 12)) (t '(ch 22))))
         (right-width (cond (tiny '(ch 12)) (small '(ch 18)) (t '(ch 28)))))
    (etaf-view
     (flex :ref 'etaf-youtube-topbar :role 'banner :aria-label "YouTube 顶栏"
           :flex-direction 'row :height '(lh 3) :flex-shrink 0
           :box-sizing 'border-box :align-items 'center
           :column-gap (list 'ch (if small 1 2))
           :padding (list '(lh 0) (list 'ch (if small 1 2)))
           :background-color (plist-get colors :panel2)
           :border-bottom (etaf-youtube--border (plist-get colors :line))
       (flex :flex-direction 'row :align-items 'center :column-gap '(ch 1)
             :width left-width :flex-shrink 0
         (box :height '(lh 1) :padding '((lh 0) (ch 1)) :flex-shrink 0
              :role 'button :tab-index 0 :aria-label "切换侧栏"
              :help-echo "展开或收起侧栏 (s)" :pointer 'hand
              :color (plist-get colors :muted)
              :hover-style (list :color (plist-get colors :ink)
                                 :background-color (plist-get colors :hover))
              :on-press (lambda () (etaf-youtube-toggle-sidebar model))
           (etaf-ui-icon :name 'menu :set 'svg :color (plist-get colors :ink)))
         (box :height '(lh 1) :role 'button :tab-index 0 :aria-label "YouTube 首页"
              :help-echo "回到首页 (1)" :pointer 'hand
              :on-press (lambda () (etaf-youtube-locate model 'home))
           (flex :flex-direction 'row :align-items 'center :column-gap '(ch 1)
             (etaf-ui-icon :name 'youtube :set 'etaf-youtube-brand
                           :color (plist-get colors :accent) :min-width 3)
             (text :if (not small) :color (plist-get colors :ink)
                   :font-weight 'bold "YouTube"))))
       (flex :flex-direction 'row :justify-content 'center
             :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
         (etaf-ui-search-field
          :bind query :ref etaf-youtube-search-ref
          :placeholder (if (<= columns 104) "搜索 (/)" "搜索视频、频道或粘贴链接 / ID (/)")
          :icon t :width 'stretch :max-width '(ch 64)
          :on-submit (lambda (text)
                       (etaf-youtube--write model :query (or text ""))
                       (etaf-youtube--submit-search-or-url model (or text "")))))
       (flex :flex-direction 'row :align-items 'center
             :justify-content 'flex-end :column-gap '(ch 1)
             :width right-width :flex-shrink 0
         (box :if (not small) :height '(lh 1) :padding '((lh 0) (ch 1))
              :flex-shrink 0 :role 'button :tab-index 0 :aria-label "刷新"
              :help-echo "刷新当前页面 (r)" :pointer 'hand
              :color (plist-get colors :muted)
              :hover-style (list :color (plist-get colors :ink)
                                 :background-color (plist-get colors :hover))
              :on-press (lambda () (etaf-youtube-refresh model))
           (text "刷新"))
         (box :if (not tiny) :height '(lh 1) :padding '((lh 0) (ch 1))
              :flex-shrink 0 :role 'button :tab-index 0 :aria-label "切换外观"
              :help-echo (if (eq (etaf-value mode) 'dark)
                             "切换到浅色外观 (d)" "切换到深色外观 (d)")
              :pointer 'hand :color (plist-get colors :muted)
              :hover-style (list :color (plist-get colors :ink)
                                 :background-color (plist-get colors :hover))
              :on-press (lambda () (etaf-youtube-cycle-theme model))
           (text "明暗"))
         (etaf-youtube--account-avatar :model model
                                       :account (etaf-value account)
                                       :colors colors :compact small))))))

(etaf-define-component etaf-youtube--account-avatar (&key model account colors compact)
  "Render a 1-row account status pill opening the account menu, or sign-in link."
  :render
  (if (and account (plist-get account :signed_in))
      (let* ((full-name (or (plist-get account :name) "账号"))
             (first-word (car (split-string (string-trim full-name) " " t)))
             (display-base (if (and first-word (> (string-width full-name) 8))
                               first-word full-name))
             (shown (etaf-youtube--clip display-base (if compact 6 8))))
        (etaf-view
         (flex :height '(lh 1) :flex-shrink 0 :align-items 'center
               :column-gap '(ch 1) :padding '((lh 0) (ch 1))
               :role 'button :tab-index 0 :aria-label full-name
               :help-echo (format "已登录：%s（点击管理账号）" full-name)
               :background-color (plist-get colors :panel3)
               :color (plist-get colors :ink) :pointer 'hand
               :on-press (lambda () (etaf-youtube--write model :account-menu t))
           (text :color (plist-get colors :ok) "●")
           (box :height '(lh 1) :color (plist-get colors :ink)
                :hover-style (list :color (plist-get colors :accent))
             (text (expr (if compact shown (format "%s ▾" shown))))))))
    (etaf-view
     (box :height '(lh 1) :flex-shrink 0 :role 'button :tab-index 0
          :aria-label "登录" :padding '((lh 0) (ch 1))
          :background-color (plist-get colors :panel3)
          :color (plist-get colors :link) :pointer 'hand
          :hover-style (list :color (plist-get colors :ink)
                             :background-color (plist-get colors :hover))
          :help-echo "登录 YouTube（日常零浏览器，支持一次性登录窗或导入 Cookie）"
          :on-press (lambda () (etaf-youtube-login model))
       (text "登录")))))

(etaf-define-component etaf-youtube-account-dialog (&key open model colors)
  "Render the account management dialog for switching, importing or logging out."
  :bindings ((account (plist-get model :account)))
  :render
  (let* ((acc (etaf-value account))
         (signed (and acc (plist-get acc :signed_in)))
         (name (or (and signed (plist-get acc :name)) "游客模式（未登录）"))
         (handle (and signed (etaf-youtube--nonempty-string (plist-get acc :handle)))))
    (etaf-view
     (etaf-ui-dialog :open open :title "YouTube 账号与会话" :width '(ch 54)
                  :close-label nil
                  :on-close (lambda () (etaf-youtube--write model :account-menu nil))
       (column :width 'stretch :item-gap '(lh 1)
         (flex :align-items 'center :column-gap '(ch 1)
           (text :color (plist-get colors (if signed :ok :dim))
             (expr (if signed "●" "○")))
           (text :color (plist-get colors :ink) :font-weight 'bold
             (expr (if handle (format "%s (%s)" name handle) name))))
         (text :color (plist-get colors :muted)
           "日常纯 HTTP 直连 YouTube InnerTube 接口，零常驻浏览器。登录态仅以 0600 权限保存在后端数据目录。")
         (text :color (plist-get colors :dim)
           (expr (format "播放引擎：%s"
                         (if (and (fboundp 'etaf-video-mpv-available-p)
                                  (etaf-video-mpv-available-p))
                             "libmpv 硬件加速已就绪"
                           "ffmpeg / ffplay 兼容管线")))))
       (slot :name 'footer
         (flex :width 'stretch :justify-content 'space-between :column-gap '(ch 1)
           (etaf-ui-button :label "检测" :variant 'secondary
                        :on-press (lambda ()
                                    (etaf-youtube--write model :account-menu nil)
                                    (etaf-youtube-check model)))
           (etaf-ui-button :label (if signed "切换账号" "登录") :variant 'primary
                        :on-press (lambda ()
                                    (etaf-youtube--write model :account-menu nil)
                                    (if signed
                                        (etaf-youtube--login-switch model)
                                      (etaf-youtube-login model))))
           (etaf-ui-button :label "导入 Cookie" :variant 'secondary
                        :on-press (lambda ()
                                    (etaf-youtube--write model :account-menu nil)
                                    (etaf-youtube--login-import model)))
           (etaf-ui-button :if signed :label "退出" :variant 'ghost
                        :on-press (lambda ()
                                    (etaf-youtube--write model :account-menu nil)
                                    (etaf-youtube-logout model)))
           (etaf-ui-button :label "关闭" :variant 'ghost
                        :on-press (lambda ()
                                    (etaf-youtube--write model :account-menu nil)))))))))

;;; ---------------------------------------------------------------------------
;;; Sidebar & Compact 8-Icon Rail
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube-sidebar (&key model colors columns active)
  "Render the expanded 8-destination navigation sidebar when ACTIVE."
  :bindings ((route (plist-get model :route)))
  :render
  (let* ((_ columns)
         (current (plist-get (etaf-value route) :view))
         (mpv-ok (and (fboundp 'etaf-video-mpv-available-p)
                      (etaf-video-mpv-available-p))))
    (etaf-view
     (flex :flex-direction 'column :width '(ch 24)
           :box-sizing 'border-box :flex-shrink 0 :height 'stretch
           :overflow 'scroll :padding '((lh 1) (ch 1))
           :background-color (plist-get colors :panel)
           :border-right (etaf-youtube--border (plist-get colors :line))
           :row-gap '(lh 0)
           :region (list :id etaf-youtube-region-sidebar :label "侧栏" :key ?w
                         :direct t :number-mode 'activate
                         :neighbors (list :right etaf-youtube-region-content))
           :if active
       (flex :flex-direction 'row :align-items 'center :justify-content 'space-between
             :flex-shrink 0 :padding '((lh 0) (ch 1))
         (text :color (plist-get colors :dim) :font-weight 'bold "导航"))
       (etaf-youtube-sidebar-items :model model :colors colors
                                   :current current :entries etaf-youtube--primary-nav)
       (box :height '(lh 1) :flex-shrink 0)
       (etaf-ui-divider :flex-shrink 0)
       (box :flex-shrink 0 :padding '((lh 1) (ch 2))
         (text :color (plist-get colors :dim) :font-weight 'bold "我的内容"))
       (etaf-youtube-sidebar-items :model model :colors colors
                                   :current current :entries etaf-youtube--personal-nav)
       (box :flex-grow 1 :min-height '(lh 1))
       (flex :flex-direction 'column :flex-shrink 0 :padding '((lh 0) (ch 2))
             :row-gap '(lh 0)
         (text :color (plist-get colors (if mpv-ok :ok :dim))
           (expr (if mpv-ok "● libmpv 就绪" "● ffmpeg 模式"))))))))

(etaf-define-component etaf-youtube-sidebar-rail (&key model colors active)
  "Render the compact 8-icon rail used below the sidebar breakpoint."
  :view
  (flex :flex-direction 'column :width '(ch 6) :align-items 'center
        :box-sizing 'border-box :flex-shrink 0 :height 'stretch
        :overflow 'scroll :padding '((lh 1) (ch 0))
        :background-color (plist-get colors :panel)
        :border-right (etaf-youtube--border (plist-get colors :line))
        :row-gap '(lh 0)
        :region (list :id etaf-youtube-region-sidebar :label "侧栏" :key ?w
                      :direct t :number-mode 'activate
                      :neighbors (list :right etaf-youtube-region-content))
        :if active
    (etaf-youtube-rail-button
     :for (entry (append etaf-youtube--primary-nav etaf-youtube--personal-nav))
     :key (nth 1 entry)
     :label (nth 0 entry)
     :view (nth 1 entry)
     :model model :colors colors)))

(etaf-define-component etaf-youtube-rail-button (&key label view model colors)
  "Render one accessible, selected-state-aware compact rail button."
  :bindings ((route (plist-get model :route)))
  :render
  (let* ((active (eq view (plist-get (etaf-value route) :view)))
         (rail-ref (intern (format "yt-rail-%s" view)))
         (fg (plist-get colors (if active :accent :muted))))
    (etaf-view
     (box :role 'button :tab-index 0 :aria-label label :aria-selected active
          :ref rail-ref :help-echo (format "%s" label)
          :width '(ch 5) :padding '((lh 0.5) (ch 1)) :flex-shrink 0
          :background-color (when active (plist-get colors :accent-soft))
          :border-left (etaf-youtube--border
                        (plist-get colors (if active :accent :panel)) 2)
          :color fg :pointer (unless active 'hand)
          :hover-style (unless active
                         (list :background-color (plist-get colors :hover)
                               :color (plist-get colors :ink)))
          :on-press (lambda () (unless active (etaf-youtube-locate model view)))
       (flex :align-items 'center :justify-content 'center
         (etaf-ui-icon :name view :set 'etaf-youtube-brand
                       :color fg :min-width 3))))))

(etaf-define-component etaf-youtube-sidebar-items (&key model colors current entries)
  "Render ENTRIES as stacked sidebar navigation buttons."
  :view
  (flex :flex-direction 'column :row-gap '(lh 0) :flex-shrink 0
    (etaf-youtube-sidebar-item
     :for (entry entries)
     :key (nth 1 entry)
     :label (nth 0 entry)
     :view (nth 1 entry)
     :current current :model model :colors colors)))

(etaf-define-component etaf-youtube-sidebar-item
    (&key label view current model colors)
  "Render one navigation entry with invariant border geometry and no active hover."
  :render
  (let* ((active (eq view current))
         (nav-ref (intern (format "yt-nav-%s" view)))
         (fg (plist-get colors (if active :accent :muted))))
    (etaf-view
     (box :role 'button :tab-index 0 :aria-label label :aria-selected active
          :ref nav-ref :width 'stretch :flex-shrink 0
          :padding '((lh 0.5) (ch 1))
          :background-color (when active (plist-get colors :accent-soft))
          :border-left (etaf-youtube--border
                        (plist-get colors (if active :accent :panel)) 2)
          :color fg :pointer (unless active 'hand)
          :hover-style (unless active
                         (list :background-color (plist-get colors :hover)
                               :color (plist-get colors :ink)))
          :on-press (lambda () (unless active (etaf-youtube-locate model view)))
       (flex :flex-direction 'row :align-items 'center :justify-content 'space-between
             :column-gap '(ch 1)
         (flex :flex-direction 'row :align-items 'center :column-gap '(ch 1)
           (etaf-ui-icon :name view :set 'etaf-youtube-brand
                         :color fg :min-width 2)
           (text (expr label))))))))

;;; ---------------------------------------------------------------------------
;;; Persistent Audio-Only Footer & Auto-Dismissing Toast
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube-audio-bar (&key model colors columns)
  "Render the persistent mini-player bar while audio-only background mode runs."
  :bindings ((video (plist-get model :video))
             (media (plist-get model :media))
             (playing (plist-get model :playing)))
  :render
  (let* ((vid (etaf-value video))
         (med (etaf-value media))
         (is-play (etaf-value playing))
         (title (or (plist-get vid :title) (plist-get med :title) "后台音频播放中"))
         (pos (or (plist-get model :live-position) 0))
         (dur (or (plist-get model :live-duration) 0))
         (clock (format "%s / %s" (etaf-youtube--clock pos) (etaf-youtube--clock dur)))
         (max-t (max 14 (- columns 44))))
    (etaf-view
     (flex :flex-direction 'row :height '(lh 3) :flex-shrink 0
           :align-items 'center :column-gap '(ch 2)
           :padding '((lh 0) (ch 2))
           :background-color (plist-get colors :panel)
           :border-top (etaf-youtube--border (plist-get colors :accent))
       (text :color (plist-get colors :accent) :font-weight 'bold "♫ 正在听")
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden :wrap-mode 'none
         (text :color (plist-get colors :ink)
           (expr (format "%s  %s" (etaf-youtube--clip title max-t) clock))))
       (box :width '(ch 3) :height '(lh 1) :flex-shrink 0
            :role 'button :tab-index 0 :pointer 'hand
            :background-color (plist-get colors :accent) :color "#FFFFFF"
            :help-echo "播放 / 暂停 (SPC)"
            :on-press (lambda () (etaf-youtube-toggle-playback model))
         (etaf-ui-icon :name (if is-play 'pause 'play) :set 'svg
                       :size 0.85 :min-width 3 :color "#FFFFFF"))
       (box :height '(lh 1) :padding '((lh 0) (ch 1)) :flex-shrink 0
            :role 'button :tab-index 0 :pointer 'hand
            :background-color (plist-get colors :panel3)
            :color (plist-get colors :ink)
            :hover-style (list :background-color (plist-get colors :hover))
            :help-echo "回到观影页 (w)"
            :on-press (lambda () (etaf-youtube--return-to-watch model))
         (text "回剧场 (w)"))
       (box :height '(lh 1) :padding '((lh 0) (ch 1)) :flex-shrink 0
            :role 'button :tab-index 0 :pointer 'hand
            :color (plist-get colors :muted)
            :hover-style (list :color (plist-get colors :danger))
            :help-echo "停止后台音频"
            :on-press (lambda () (etaf-youtube--toggle-audio-only model))
         (text "停止"))))))

(etaf-define-component etaf-youtube-toast
    (&key model message colors columns watch-p has-side)
  "Render MESSAGE as an auto-dismissing notification with close button."
  :render
  (let* ((variant (plist-get message :variant))
         (bg (pcase variant
               ('danger (plist-get colors :danger-bg))
               ('warning (etaf-youtube-color :warn-bg (etaf-youtube--read model :theme-mode)))
               ('success (plist-get colors :ok))
               (_ (plist-get colors :panel3))))
         (fg (cond ((eq variant 'success) "#FFFFFF")
                   ((eq variant 'danger) (plist-get colors :danger))
                   ((eq variant 'warning) (plist-get colors :warn))
                   (t (plist-get colors :ink))))
         (bd (pcase variant
               ('danger (plist-get colors :danger))
               ('warning (plist-get colors :warn))
               ('success (plist-get colors :ok))
               (_ (plist-get colors :line))))
         (max-text (if watch-p (min 36 (max 10 (- columns 12)))
                     (max 10 (- columns 12))))
         (clipped (etaf-youtube--clip (or (plist-get message :text) "") max-text))
         (est-w (+ 8 (string-width clipped)))
         (left-ch (if watch-p (max 2 (- columns est-w 2)) 2))
         (top-expr (if (and watch-p (not has-side))
                       '(calc (- (vh 100) (lh 2)))
                     '(calc (- (vh 100) (lh 3))))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center :column-gap '(ch 2)
           :padding '((lh 0) (ch 2))
           :background-color bg :color fg
           :border (etaf-youtube--border bd)
           :position 'absolute :left (list 'ch left-ch)
           :top top-expr :z-index 20
       (text (expr clipped))
       (box :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
            :aria-label "关闭提示" :color fg
            :on-press (lambda () (etaf-youtube--dismiss-note model))
         (text "×"))))))

(defun etaf-youtube-view (model)
  "Return the application View for MODEL."
  (etaf-view (etaf-youtube-app :model model)))

(provide 'etaf-youtube-views)
;;; etaf-youtube-views.el ends here
