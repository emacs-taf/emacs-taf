;;; etaf-bili-app.el --- Application shell, lifecycle and commands -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects `etaf-bili-model', `etaf-bili-views', `etaf-bili-watch',
;; `etaf-bili-gallery', `etaf-bili-pip', `etaf-bili-playback' and
;; `etaf-bili-account':
;; - Standalone entry via `etaf-app-open' with `:mode-line t' and live reuse
;; - Embeddable `etaf-bili-create' / `etaf-bili-view' honoring `(etaf-viewport)'
;; - Key declarations, shell screens, interactive commands, and `etaf-bili-doctor'

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-bili-theme)
(require 'etaf-bili-service)
(require 'etaf-bili-model)
(require 'etaf-bili-views)
(require 'etaf-bili-watch)
(require 'etaf-bili-account)
(require 'etaf-bili-gallery)
(require 'etaf-bili-pip)
(require 'etaf-bili-playback)

(defconst etaf-bili--buffer-name "*Bili*")
(defvar-local etaf-bili--session nil)

(defun etaf-bili--current ()
  "Return this buffer's live session."
  (or (etaf-bili--session)
      (user-error "当前缓冲区不是 B 站客户端")))

;;; Key declarations (single source of truth for bindings + `?` help)

(defun etaf-bili--gallery-keys ()
  "Return Gallery View shortcuts and help labels."
  (append
   (unless (eq etaf-direction-scheme 'vim)
     (list (list "j" #'etaf-bili-next "下一视频")
           (list "k" #'etaf-bili-previous "上一视频")))
   (list (list "n" #'etaf-bili-next "下一视频")
         (list "p" #'etaf-bili-previous "上一视频")
         (list "RET" #'etaf-bili--activate "播放／激活控件")
         (list :search #'etaf-bili-search-prompt "搜索或粘贴 BV 号")
         (list :refresh #'etaf-bili-refresh "刷新")
         (list :theme #'etaf-bili-toggle-theme "切换明暗主题")
         (list "i" #'etaf-bili-details "视频详情")
         (list "u" #'etaf-bili-open-author-space "查看 UP 主投稿")
         (list "W" #'etaf-bili-return-to-watch "回到观影页")
         (list :close #'etaf-bili-close "关闭客户端"))))

(defun etaf-bili--watch-keys ()
  "Return Watch View shortcuts and help labels."
  (list (list "SPC" #'etaf-bili-watch-toggle "播放／暂停")
        (list "j" #'etaf-bili-watch-back-10 "后退 10 秒")
        (list "l" #'etaf-bili-watch-forward-10 "前进 10 秒")
        (list "," #'etaf-bili-watch-step "逐帧前进")
        (list "." #'etaf-bili-watch-cycle-speed "切换播放倍速")
        (list "+" #'etaf-bili-watch-speed-up "提高倍速")
        (list "-" #'etaf-bili-watch-speed-down "降低倍速")
        (list "[" #'etaf-bili-watch-volume-down "降低音量")
        (list "]" #'etaf-bili-watch-volume-up "提高音量")
        (list "m" #'etaf-bili-watch-toggle-audio "静音／开启声音")
        (list "Q" #'etaf-bili-watch-quality-menu "选择画质与线路")
        (list "c" #'etaf-bili-watch-cycle-subtitle "开关／切换字幕")
        (list "d" #'etaf-bili-watch-toggle-danmaku "开关弹幕")
        (list "W" #'etaf-bili-watch-toggle-theater "宽屏纯净剧场")
        (list "f" #'etaf-bili-watch-toggle-fullscreen "网页全屏（纯净影院）")
        (list "F" #'etaf-bili-watch-toggle-frame-fullscreen "系统真全屏（整屏独占）")
        (list "i" #'etaf-bili-watch-toggle-drawer "打开／收起侧栏")
        (list "A" #'etaf-bili-watch-toggle-audio-only "纯音频后台模式")
        (list "v" #'etaf-bili-watch-toggle-pip "悬浮画中画 (PiP)")
        (list "L" #'etaf-bili-watch-toggle-auto-next "切换自动连播")
        (list "N" #'etaf-bili-watch-next "下一集／下一视频")
        (list "P" #'etaf-bili-watch-previous "上一集／上一视频")
        (list "n" #'etaf-bili-watch-next "下一集／下一视频")
        (list "p" #'etaf-bili-watch-previous "上一集／上一视频")
        (list "o" #'etaf-bili-open-external "用外部 mpv 播放")
        (list "O" #'etaf-bili-open-in-browser "在浏览器打开")
        (list "y" #'etaf-bili-copy-org-link "复制 Org 时间戳链接")
        (list "u" #'etaf-bili-open-author-space "查看 UP 主投稿")
        (list :theme #'etaf-bili-toggle-theme "切换明暗主题")
        (list "0" #'etaf-bili-watch-jump-digit "跳转到 0%")
        (list "1" #'etaf-bili-watch-jump-digit "跳转到 10%")
        (list "2" #'etaf-bili-watch-jump-digit "跳转到 20%")
        (list "3" #'etaf-bili-watch-jump-digit "跳转到 30%")
        (list "4" #'etaf-bili-watch-jump-digit "跳转到 40%")
        (list "5" #'etaf-bili-watch-jump-digit "跳转到 50%")
        (list "6" #'etaf-bili-watch-jump-digit "跳转到 60%")
        (list "7" #'etaf-bili-watch-jump-digit "跳转到 70%")
        (list "8" #'etaf-bili-watch-jump-digit "跳转到 80%")
        (list "9" #'etaf-bili-watch-jump-digit "跳转到 90%")
        (list "b" #'etaf-bili-watch-back "返回视频列表")
        (list :close #'etaf-bili-watch-back "返回视频列表")))

(defun etaf-bili--palette-provider (runtime)
  "Contribute secondary Bilibili client actions to `etaf-palette'."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buf (etaf-runtime-buffer runtime)))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (and (boundp 'etaf-bili--session) etaf-bili--session)))
        (list
         (list "画质与线路选择" "bili" #'etaf-bili-watch-quality-menu)
         (list "用外部 mpv 播放" "bili" #'etaf-bili-open-external)
         (list "在浏览器打开" "bili" #'etaf-bili-open-in-browser)
         (list "复制 Org 时间戳链接" "bili" #'etaf-bili-copy-org-link)
         (list "查看 UP 主投稿" "bili" #'etaf-bili-open-author-space)
         (list "纯音频后台模式" "bili" #'etaf-bili-watch-toggle-audio-only)
         (list "切换自动连播" "bili" #'etaf-bili-watch-toggle-auto-next))))))

(add-to-list 'etaf-palette-providers #'etaf-bili--palette-provider)

;;; Shell Sub-Views

(etaf-define-component etaf-bili--shell-watch-screen
    (&key session layout height login on-author close-sign-in)
  "Watch mode screen hosting `etaf-bili--watch-view', toast, and QR login."
  :render
  (let* ((fullscreen (and (etaf-value (etaf-bili--session-watch-fullscreen-ref session)) t))
         (watch-h (max (if fullscreen 10 20)
                       (min height (or (plist-get layout :raw-rows) height))))
         (cw (max 1 (or (plist-get layout :cell-width) 7)))
         (total-cols (max (if fullscreen 24 64) (floor (plist-get layout :width) cw)))
         (theater (etaf-value (etaf-bili--session-watch-theater-ref session)))
         (show-side (and (>= total-cols 120) (not theater) (not fullscreen)))
         (side-cols (cond ((not show-side) 0) ((>= total-cols 136) 42) (t 38)))
         (left-cols (- total-cols side-cols)))
    (etaf-view
     (column :ref 'bili-shell :position 'relative
             :width (list 'px (plist-get layout :width)) :height (list 'lh watch-h)
             :item-gap '(lh 0) :overflow 'hidden
             :background-color (etaf-bili-color :panel2) :color (etaf-bili-color :ink)
             :keys (etaf-bili--watch-keys)
             :on-dismiss (lambda () (etaf-bili-watch-escape))
             :on-direction (lambda (dir) (etaf-bili--watch-direction session dir))
       (etaf-bili--watch-view
        :session session :layout layout
        :on-back (lambda () (etaf-bili--watch-leave session))
        :on-toggle (lambda () (etaf-bili--watch-toggle session))
        :on-seek (lambda (sec) (etaf-bili--watch-seek session sec))
        :on-seek-by (lambda (delta) (etaf-bili--watch-seek-by session delta))
        :on-prev (lambda () (etaf-bili--watch-step-episode session -1))
        :on-next (lambda () (etaf-bili--watch-step-episode session 1))
        :on-toggle-audio (lambda () (etaf-bili--watch-toggle-audio session))
        :on-vol-delta (lambda (d) (etaf-bili--watch-volume-delta session d))
        :on-cycle-speed (lambda () (etaf-bili--watch-cycle-speed session))
        :on-open-quality (lambda () (etaf-bili--watch-toggle-quality-menu session))
        :on-select-quality (lambda (st) (etaf-bili--watch-switch-quality session st))
        :on-failover-cdn (lambda () (etaf-bili--watch-failover-cdn session))
        :on-retry-play (lambda () (etaf-bili--watch-retry session))
        :on-toggle-sub (lambda () (etaf-bili--watch-cycle-subtitle session))
        :on-select-sub (lambda (idx) (etaf-bili--watch-select-subtitle session idx))
        :on-sub-filter (lambda (q)
                         (etaf-set-value
                          (etaf-bili--session-watch-subtitle-filter-ref session) q))
        :on-toggle-danmaku (lambda () (etaf-bili--watch-toggle-danmaku session))
        :on-dm-setting (lambda (k v) (etaf-bili--watch-set-dm-setting session k v))
        :on-toggle-audio-only (lambda () (etaf-bili--watch-toggle-audio-only session))
        :on-toggle-theater (lambda () (etaf-bili--watch-toggle-theater session))
        :on-toggle-fullscreen (lambda () (etaf-bili--watch-toggle-fullscreen session 'window))
        :on-toggle-frame-fullscreen
        (lambda () (etaf-bili--watch-toggle-fullscreen session 'frame))
        :on-exit-fullscreen (lambda () (etaf-bili--watch-exit-fullscreen session))
        :on-toggle-pip (lambda () (etaf-bili--watch-toggle-pip session))
        :on-pip-return (lambda () (etaf-bili--pip-return session))
        :on-open-mpv (lambda () (etaf-bili--open-external session))
        :on-open-browser (lambda () (etaf-bili--open-browser session))
        :on-toggle-auto-next (lambda () (etaf-bili--watch-toggle-auto-next session))
        :on-select-part (lambda (bvid cid) (etaf-bili--watch-open-bvid session bvid cid))
        :on-play-related (lambda (bvid) (etaf-bili--watch-open-bvid session bvid nil))
        :on-author on-author
        :on-like (lambda () (etaf-bili--watch-action session :like))
        :on-coin (lambda () (etaf-bili--watch-action session :coin))
        :on-fav (lambda () (etaf-bili--watch-action session :fav))
        :on-toview (lambda () (etaf-bili--watch-action session :toview))
        :on-theme #'etaf-bili-toggle-theme)
       (etaf-bili--toast-banner
        :toast (etaf-bili--session-toast-ref session)
        :ui-store (etaf-bili--session-ui-store session)
        :width (if show-side total-cols left-cols)
        :height watch-h :center (not show-side)
        :bottom-offset (if show-side 2 1)
        :on-dismiss (lambda () (etaf-bili--toast-clear session)))
       (etaf-ui-qr-login :open (and (plist-get login :open) t)
                         :code (plist-get login :qr)
                         :status (plist-get login :status)
                         :on-close close-sign-in)))))

(etaf-define-component etaf-bili--shell-details-drawer (&key session details row)
  "Slide-over video metadata Drawer for the selected gallery card."
  :render
  (etaf-view
   (etaf-ui-drawer :open details :title "视频详情" :width '(ch 52)
                :on-close (lambda () (etaf-set-value details nil))
     (column :width 'stretch :item-gap '(lh 1)
       (text :font-weight 'bold :color (etaf-bili-color :ink)
         (expr (or (plist-get row :title) "未选择视频")))
       (text :color (etaf-bili-color :accent) :font-weight 'bold
         (expr (format "UP %s" (or (plist-get row :author) ""))))
       (etaf-ui-label :text (format "%s 播放  ·  %s  ·  %s"
                                 (etaf-bili--count (plist-get row :views))
                                 (or (plist-get row :date) "")
                                 (or (plist-get row :bvid) ""))
                   :variant 'muted)
       (flex :gap '((lh 0) (ch 2))
         (etaf-ui-badge :text (etaf-bili--clock (plist-get row :duration)))
         (etaf-ui-badge :if (let ((tn (plist-get row :tname)))
                           (and (stringp tn) (not (string-empty-p tn))))
                     :text (plist-get row :tname))
         (etaf-ui-badge :if (> (or (plist-get row :videos) 1) 1)
                     :text (format "%dP" (plist-get row :videos))))
       (etaf-ui-divider)
       (box :if (let ((d (or (plist-get row :description) (plist-get row :desc))))
                  (and (stringp d) (not (string-empty-p (string-trim d)))))
            :width 'stretch :color (etaf-bili-color :muted)
         (text (expr (etaf-bili--truncate
                      (or (plist-get row :description) (plist-get row :desc) "") 260))))
       (flex :gap '((lh 0) (ch 2))
         (etaf-ui-button :label "播放视频" :variant 'primary
                      :on-press (lambda ()
                                  (etaf-set-value details nil)
                                  (etaf-bili--play-selected-into-watch session)))
         (etaf-ui-button :if (and (plist-get row :mid) (> (plist-get row :mid) 0))
                      :label "UP 主空间" :variant 'secondary
                      :on-press (lambda ()
                                  (etaf-set-value details nil)
                                  (etaf-bili-load-space session
                                                        (plist-get row :mid)
                                                        (plist-get row :author))))
         (etaf-ui-button :label "浏览器打开" :variant 'ghost
                      :on-press (lambda ()
                                  (etaf-set-value details nil)
                                  (etaf-bili--open-browser session))))))))

(etaf-define-component etaf-bili--shell-account-dialog (&key session account account-menu)
  "Signed-in account quick actions dialog."
  :render
  (etaf-view
   (etaf-ui-dialog :open account-menu :title (format "账号 · %s" (or account ""))
                :width '(ch 42) :close-label "关闭"
                :on-close (lambda () (etaf-set-value account-menu nil))
     (column :width 'stretch :item-gap '(lh 1)
       (etaf-ui-label :text (format "UID：%s%s"
                                 (or (etaf-bili--session-account-mid session) "—")
                                 (if (etaf-bili--session-account-vip session)
                                     " · 大会员" ""))
                   :variant 'muted)
       (flex :gap '((lh 0) (ch 1))
         (etaf-ui-button :label "个性推荐" :variant 'secondary
                      :on-press (lambda ()
                                  (etaf-set-value account-menu nil)
                                  (etaf-bili-load-rcmd session)))
         (etaf-ui-button :label "稍后再看" :variant 'secondary
                      :on-press (lambda ()
                                  (etaf-set-value account-menu nil)
                                  (etaf-bili-load-toview session)))
         (etaf-ui-button :label "历史" :variant 'secondary
                      :on-press (lambda ()
                                  (etaf-set-value account-menu nil)
                                  (etaf-bili-load-history session))))
       (etaf-ui-divider)
       (flex :justify-content 'space-between
         (etaf-ui-button :label "重新扫码切换账号" :variant 'ghost
                      :on-press (lambda () (etaf-bili-login session)))
         (etaf-ui-button :label "退出登录" :variant 'ghost
                      :on-press (lambda () (etaf-bili-logout session))))))))

(etaf-define-component etaf-bili--shell-gallery-screen
    (&key session layout width height has-filter account login details row
          account-menu on-account submit mode-change on-play on-select
          on-author close-sign-in)
  "Gallery mode screen hosting header, nav, filter, virtual grid, and dialogs."
  :render
  (etaf-view
   (column :ref 'bili-shell :position 'relative
           :width (list 'px (plist-get layout :width)) :height (list 'lh height)
           :item-gap '(lh 0) :cross-align 'center
           :overflow 'hidden :background-color (etaf-bili-color :bg)
           :color (etaf-bili-color :ink)
           :keys (etaf-bili--gallery-keys)
     (box :width 'stretch :height '(lh 1) :background-color (etaf-bili-color :bg))
     (column :width 'stretch :height '(lh 3) :cross-align 'center
             :background-color (etaf-bili-color :bg)
       (etaf-bili--header :query (etaf-bili--session-query-ref session)
                          :width width :compact (< width 96)
                          :account account :on-account on-account
                          :on-submit submit :on-theme #'etaf-bili-toggle-theme))
     (column :width 'stretch :height '(lh 1) :cross-align 'center
             :background-color (etaf-bili-color :bg)
       (etaf-bili--navigation :mode (etaf-bili--session-mode-ref session)
                              :status (etaf-bili--session-status-ref session)
                              :loading (etaf-bili--session-loading-ref session)
                              :play-loading (etaf-bili--session-play-loading-ref session)
                              :account account :compact (< width 104)
                              :width width :on-mode mode-change
                              :on-refresh #'etaf-bili-refresh))
     (box :width 'stretch :height '(lh 1) :background-color (etaf-bili-color :bg))
     (column :if has-filter :width 'stretch :height '(lh 1) :cross-align 'center
             :background-color (etaf-bili-color :bg)
       (etaf-bili--filter-bar
        :mode (etaf-bili--session-mode-ref session)
        :ranking-rid (etaf-bili--session-ranking-rid-ref session)
        :search-order (etaf-bili--session-search-order-ref session)
        :fav-folders (etaf-bili--session-fav-folders-ref session)
        :fav-folder-id (etaf-bili--session-fav-folder-id-ref session)
        :space-name (etaf-bili--session-space-name session)
        :width width
        :on-rid (lambda (rid) (etaf-bili-load-ranking session rid))
        :on-order (lambda (ord)
                    (etaf-bili-search session (etaf-bili--session-keyword session) ord))
        :on-fav-folder (lambda (fid) (etaf-bili-load-favorites session fid))
        :on-leave-space (lambda () (etaf-bili-load-popular session))))
     (box :if has-filter :width 'stretch :height '(lh 1)
          :background-color (etaf-bili-color :bg))
     (column :width 'stretch :height (list 'lh (plist-get layout :body))
             :cross-align 'center :overflow 'hidden
             :background-color (etaf-bili-color :bg)
       (etaf-bili--gallery :session session :layout layout
                           :on-play on-play :on-select on-select :on-author on-author
                           :on-refresh #'etaf-bili-refresh
                           :on-search-prompt #'etaf-bili-search-prompt))
     (column :width 'stretch :height '(lh 3) :cross-align 'center
             :background-color (etaf-bili-color :bg)
       (etaf-bili--footer
        :session session :layout layout
        :on-return-watch (lambda () (etaf-bili--return-to-watch session))
        :on-toggle-bg-audio (lambda () (etaf-bili--bg-audio-toggle session))
        :on-stop-bg-audio (lambda () (etaf-bili--stop-all-playback session))
        :on-details #'etaf-bili-details))
     (etaf-bili--shell-details-drawer :session session :details details :row row)
     (etaf-bili--shell-account-dialog
      :session session :account account :account-menu account-menu)
     (etaf-bili--toast-banner
      :toast (etaf-bili--session-toast-ref session)
      :ui-store (etaf-bili--session-ui-store session)
      :width (plist-get layout :columns) :height height :center t :bottom-offset 5
      :on-dismiss (lambda () (etaf-bili--toast-clear session)))
     (etaf-ui-qr-login :open (and (plist-get login :open) t)
                       :code (plist-get login :qr)
                       :status (plist-get login :status)
                       :on-close close-sign-in))))

;;; Top-level Application Shell (Gallery View <-> Watch View)

(etaf-define-component etaf-bili--shell (&key session)
  "Compose Gallery View and Watch View over one reactive session."
  :bindings
  ((theme (etaf-bili--session-theme-ref session))
   (details (etaf-bili--session-details-ref session))
   (account-menu (etaf-bili--session-account-menu-ref session))
   (on-select (lambda (index) (etaf-bili--select session index)))
   (on-play (lambda (index)
              (etaf-bili--select session index)
              (etaf-bili--play-selected-into-watch session)))
   (on-author (lambda (mid name) (etaf-bili-load-space session mid name)))
   (submit (lambda (query) (etaf-bili--handle-search-submit session query)))
   (mode-change (lambda (mode) (etaf-bili--switch-channel session mode)))
   (on-account (lambda ()
                 (if (etaf-value (etaf-bili--session-account-ref session))
                     (etaf-update-value account-menu #'not)
                   (etaf-bili-login session))))
   (close-sign-in (lambda () (etaf-bili--login-cancel session))))
  :setup
  (progn
    (etaf-bili--revive-watch session)
    (etaf-bili--bind-watch session)
    (unless (eq (etaf-value etaf-bili--theme-mode-ref) etaf-bili-theme)
      (etaf-set-value etaf-bili--theme-mode-ref etaf-bili-theme))
    (etaf-theme-provide theme)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme theme
                            :mode etaf-bili--theme-mode-ref
                            :modes etaf-bili--theme-modes))
    (etaf-watch etaf-bili--theme-mode-ref
                (lambda (mode _old)
                  (etaf-set-app-theme 'etaf-bili mode)
                  (etaf-set-value (etaf-bili--session-theme-ref session)
                                  (etaf-bili-theme-defaults mode))
                  (etaf-bili--pip-apply-theme session))
                :name 'etaf-bili-theme)
    (etaf-watch #'etaf-viewport
                (lambda (vp _old) (etaf-bili--sync-viewport session vp) nil)
                :immediate t)
    (etaf-watch (etaf-bili--session-mode-ref session)
                (lambda (_new _old) (etaf-bili--sync-viewport session) nil))
    (etaf-on-mounted (lambda () (etaf-bili--mounted session)))
    (etaf-on-unmounted (lambda () (etaf-bili--unmounted session))))
  :render
  (let* ((_theme (etaf-value theme))
         (view-mode (etaf-value (etaf-bili--session-view-mode-ref session)))
         (has-filter (etaf-bili--has-filter-bar-p session))
         (layout (or (etaf-value (etaf-bili--session-layout-ref session))
                     (etaf-bili--layout nil has-filter)))
         (row (etaf-value details))
         (account (etaf-value (etaf-bili--session-account-ref session)))
         (login (etaf-value (etaf-bili--session-login-ref session)))
         (width (or (plist-get layout :grid-columns) (plist-get layout :columns)))
         (height (plist-get layout :rows)))
    (if (eq view-mode 'watch)
        (etaf-view
         (etaf-bili--shell-watch-screen
          :session session :layout layout :height height :login login
          :on-author on-author :close-sign-in close-sign-in))
      (etaf-view
       (etaf-bili--shell-gallery-screen
        :session session :layout layout :width width :height height
        :has-filter has-filter :account account :login login
        :details details :row row :account-menu account-menu
        :on-account on-account :submit submit :mode-change mode-change
        :on-play on-play :on-select on-select :on-author on-author
        :close-sign-in close-sign-in)))))

;;; Mount & Unmount Lifecycle

(defun etaf-bili--mounted (session)
  "Adopt the buffer that mounted SESSION's View and start the client there."
  (when-let* ((runtime (etaf-current-runtime))
              (buffer (and runtime (etaf-runtime-buffer runtime))))
    (when (buffer-live-p buffer)
      (setf (etaf-bili--session-disposed session) nil
            (etaf-bili--session-buffer session) buffer
            (etaf-bili--session-on-change session)
            (lambda (reset) (etaf-bili--library-changed session reset)))
      (with-current-buffer buffer
        (setq-local etaf-bili--session session)
        (add-hook 'kill-buffer-hook (lambda () (etaf-bili--unmounted session)) nil t))
      (etaf-bili--bind-watch session)
      (etaf-bili--sync-viewport session)
      (when (etaf-bili--session-loading session)
        (setf (etaf-bili--session-loading session) nil)
        (etaf-set-value (etaf-bili--session-loading-ref session) nil))
      (etaf-bili--account-query session t)
      (if (etaf-bili--session-items session)
          (unless (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch)
            (etaf-bili--prepare-covers session))
        (etaf-bili-load-popular session)))))

(defun etaf-bili--unmounted (session)
  "Release SESSION's host-buffer resources cleanly; a later mount revives it."
  (etaf-bili--save-progress session t)
  (setf (etaf-bili--session-disposed session) t
        (etaf-bili--session-on-change session) nil
        (etaf-bili--session-loading session) nil)
  (cl-incf (etaf-bili--session-request session))
  (cl-incf (etaf-bili--session-play-request session))
  (cl-incf (etaf-bili--session-watch-aux-request session))
  (etaf-bili--login-stop session)
  (etaf-bili--bg-audio-stop session)
  (when-let* ((watch (etaf-bili--session-watch session)))
    (etaf-media-watch-configure watch :buffer (etaf-bili--session-buffer session))
    (etaf-media-watch-dispose watch))
  (etaf-bili--watch-dm-cleanup session)
  (when-let* ((tm (etaf-bili--session-resize-timer session)))
    (cancel-timer tm)
    (setf (etaf-bili--session-resize-timer session) nil))
  (when-let* ((tm (etaf-bili--session-toast-timer session)))
    (cancel-timer tm)
    (setf (etaf-bili--session-toast-timer session) nil))
  (etaf-bili--cancel-covers session))

;;; Public Entry Points & Commands

;;;###autoload
(defun etaf-bili-create ()
  "Create a client session to mount through `etaf-bili-view'."
  (etaf-bili-session-create))

;;;###autoload
(defun etaf-bili-view (session)
  "Return SESSION's View for mounting in a host of your own."
  (etaf-view (etaf-bili--shell :session session)))

;;;###autoload
(defun etaf-bili-open (&optional fresh)
  "Open or focus the responsive Bilibili client buffer.
Preserves the user's Emacs mode-line (`:mode-line t').  When `*Bili*' is
already open, switch to it without interrupting playback unless FRESH."
  (interactive "P")
  (let ((existing (get-buffer etaf-bili--buffer-name)))
    (if (and existing (not fresh)
             (buffer-live-p existing)
             (etaf-runtime-for-buffer existing))
        (progn (switch-to-buffer existing) existing)
      (when existing (etaf-bili-close))
      (let* ((session (etaf-bili-create))
             (bg (etaf-computed
                  (lambda ()
                    (let ((mode (etaf-value etaf-bili--theme-mode-ref))
                          (view (etaf-value (etaf-bili--session-view-mode-ref session))))
                      (etaf-bili-color (if (eq view 'watch) :panel2 :bg) mode)))))
             (fg (etaf-computed
                  (lambda ()
                    (etaf-bili-color :ink (etaf-value etaf-bili--theme-mode-ref)))))
             (buffer
              (etaf-app-open
               etaf-bili--buffer-name
               (etaf-bili-view session)
               :app 'etaf-bili
               :state session
               :mode-line t
               :cursor nil
               :background bg
               :foreground fg
               :on-fit (lambda (_win) (etaf-bili--sync-viewport session))
               :on-close (lambda () (etaf-bili--unmounted session)))))
        buffer))))

;;;###autoload
(defun etaf-bili-login (&optional session)
  "Show the Bilibili sign-in code over the running client.
SESSION defaults to the current buffer's session, opening `*Bili*' if needed."
  (interactive)
  (when-let* ((target (or session
                          (etaf-bili--session)
                          (progn (etaf-bili-open) (etaf-bili--session)))))
    (etaf-bili--login-begin target)))

;;;###autoload
(defun etaf-bili-open-video (bvid-or-url &optional start-seconds cid)
  "Open BVID-OR-URL directly in Watch View at optional START-SECONDS and CID."
  (interactive "sBilibili BV 号或视频链接: ")
  (let* ((buffer (etaf-bili-open))
         (session (with-current-buffer buffer (etaf-bili--current)))
         (target (or (etaf-bili-parse-target bvid-or-url)
                     (list :bvid (string-trim bvid-or-url)))))
    (if (plist-get target :short-url)
        (etaf-bili--handle-search-submit session (plist-get target :short-url))
      (etaf-bili--watch-open-target session target
                                    (or start-seconds (plist-get target :start))
                                    cid))
    buffer))

;;;###autoload
(defun etaf-bili-close ()
  "Close only the Bilibili application buffer, releasing its resources."
  (interactive)
  (when-let* ((buffer (get-buffer etaf-bili--buffer-name)))
    (kill-buffer buffer))
  t)

(defun etaf-bili-next ()
  "Select and focus the next video."
  (interactive)
  (let ((session (etaf-bili--current)))
    (etaf-bili-move session 1)
    (etaf-bili--focus-selected session)))

(defun etaf-bili-previous ()
  "Select and focus the previous video."
  (interactive)
  (let ((session (etaf-bili--current)))
    (etaf-bili-move session -1)
    (etaf-bili--focus-selected session)))

(defun etaf-bili-popular () "Load the popular feed." (interactive)
  (etaf-bili-load-popular (etaf-bili--current)))
(defun etaf-bili-ranking () "Load the ranking." (interactive)
  (etaf-bili-load-ranking (etaf-bili--current)))
(defun etaf-bili-rcmd () "Load personalized recommendations." (interactive)
  (etaf-bili-load-rcmd (etaf-bili--current)))
(defun etaf-bili-dynamic () "Load followed creators' dynamic videos." (interactive)
  (etaf-bili-load-dynamic (etaf-bili--current)))
(defun etaf-bili-toview () "Load the Watch Later list." (interactive)
  (etaf-bili-load-toview (etaf-bili--current)))
(defun etaf-bili-history () "Load watch history." (interactive)
  (etaf-bili-load-history (etaf-bili--current)))
(defun etaf-bili-favorites () "Load favorites." (interactive)
  (etaf-bili-load-favorites (etaf-bili--current)))
(defun etaf-bili-refresh () "Reload the current feed." (interactive)
  (etaf-bili-reload (etaf-bili--current)))

(defun etaf-bili-search-prompt ()
  "Begin editing the catalog SearchField, without opening a minibuffer."
  (interactive)
  (etaf-bili--focus-search))

(defun etaf-bili--activate ()
  "Activate a focused catalog control, or play the selected card."
  (if (etaf-focused-host-ref) (etaf-activate) (etaf-bili-play)))

(defun etaf-bili-play ()
  "Play the selected video in Watch View."
  (interactive)
  (etaf-bili--play-selected-into-watch (etaf-bili--current)))

(defun etaf-bili-details ()
  "Open the selected video's details Drawer and fetch full metadata."
  (interactive)
  (let* ((session (etaf-bili--current))
         (row (etaf-bili-selected-row session)))
    (when row
      (etaf-set-value (etaf-bili--session-details-ref session) row)
      (when-let* ((bvid (plist-get row :bvid)))
        (etaf-bili-client-call
         (etaf-bili--session-client session) (list :op :video :bvid bvid)
         (lambda (reply)
           (when-let* (((not (etaf-bili--session-disposed session)))
                       (cur (etaf-value (etaf-bili--session-details-ref session)))
                       ((equal (plist-get cur :bvid) bvid))
                       (detail (plist-get reply :ok)))
             (etaf-set-value (etaf-bili--session-details-ref session) detail))))))))

(defun etaf-bili-open-author-space ()
  "Open the current or selected video creator's upload space."
  (interactive)
  (let* ((session (etaf-bili--current))
         (src (if (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch)
                  (etaf-value (etaf-bili--session-watch-source-ref session))
                (etaf-bili-selected-row session)))
         (mid (and src (plist-get src :mid)))
         (author (and src (plist-get src :author))))
    (if (and (numberp mid) (> mid 0))
        (etaf-bili-load-space session mid author)
      (etaf-bili--toast session "当前条目未包含 UP 主 UID" 'info))))

(defun etaf-bili-return-to-watch ()
  "Return to Watch View for the current active video."
  (interactive)
  (etaf-bili--return-to-watch (etaf-bili--current)))

(defun etaf-bili-toggle-theme ()
  "Switch the client palette without changing the frame or user theme."
  (interactive)
  (let* ((session (etaf-bili--current))
         (cur (cdr (etaf-app-theme-spec 'etaf-bili)))
         (next (if (eq cur 'light) 'dark 'light)))
    (etaf-set-value etaf-bili--theme-mode-ref next)
    (etaf-set-app-theme 'etaf-bili next)
    (etaf-set-value (etaf-bili--session-theme-ref session)
                    (etaf-bili-theme-defaults next))))

;;; Interactive Watch Commands

(defun etaf-bili-watch-toggle () "Toggle playback." (interactive)
  (etaf-bili--watch-toggle (etaf-bili--current)))
(defun etaf-bili-watch-back-10 () "Seek backward 10 seconds." (interactive)
  (etaf-bili--watch-seek-by (etaf-bili--current) -10))
(defun etaf-bili-watch-forward-10 () "Seek forward 10 seconds." (interactive)
  (etaf-bili--watch-seek-by (etaf-bili--current) 10))
(defun etaf-bili-watch-step () "Step one frame while paused." (interactive)
  (let ((session (etaf-bili--current)))
    (etaf-bili--video-call (etaf-bili--session-watch-handle session) #'etaf-video-step)))
(defun etaf-bili-watch-cycle-speed () "Cycle playback speed." (interactive)
  (etaf-bili--watch-cycle-speed (etaf-bili--current)))
(defun etaf-bili-watch-speed-up () "Increase playback speed." (interactive)
  (etaf-bili--watch-step-speed (etaf-bili--current) 1))
(defun etaf-bili-watch-speed-down () "Decrease playback speed." (interactive)
  (etaf-bili--watch-step-speed (etaf-bili--current) -1))
(defun etaf-bili-watch-volume-down () "Decrease volume by 10%." (interactive)
  (etaf-bili--watch-volume-delta (etaf-bili--current) -10))
(defun etaf-bili-watch-volume-up () "Increase volume by 10%." (interactive)
  (etaf-bili--watch-volume-delta (etaf-bili--current) 10))
(defun etaf-bili-watch-toggle-audio () "Mute or unmute sound." (interactive)
  (etaf-bili--watch-toggle-audio (etaf-bili--current)))
(defun etaf-bili-watch-quality-menu () "Open quality and CDN selector." (interactive)
  (etaf-bili--watch-toggle-quality-menu (etaf-bili--current)))
(defun etaf-bili-watch-cycle-subtitle () "Toggle or cycle CC/AI subtitles." (interactive)
  (etaf-bili--watch-cycle-subtitle (etaf-bili--current)))
(defun etaf-bili-watch-toggle-danmaku () "Toggle danmaku." (interactive)
  (etaf-bili--watch-toggle-danmaku (etaf-bili--current)))
(defun etaf-bili-watch-toggle-theater () "Toggle theater mode." (interactive)
  (etaf-bili--watch-toggle-theater (etaf-bili--current)))
(defun etaf-bili-watch-toggle-fullscreen ()
  "Toggle in-window pure cinema fullscreen."
  (interactive)
  (etaf-bili--watch-toggle-fullscreen (etaf-bili--current) 'window))
(defun etaf-bili-watch-toggle-frame-fullscreen ()
  "Toggle dedicated OS/frame fullscreen."
  (interactive)
  (etaf-bili--watch-toggle-fullscreen (etaf-bili--current) 'frame))
(defun etaf-bili-watch-toggle-drawer () "Toggle narrow-screen side drawer." (interactive)
  (let ((session (etaf-bili--current)))
    (etaf-update-value (etaf-bili--session-watch-drawer-ref session) #'not)))
(defun etaf-bili-watch-toggle-audio-only () "Toggle zero-CPU audio-only mode." (interactive)
  (etaf-bili--watch-toggle-audio-only (etaf-bili--current)))
(defun etaf-bili-watch-toggle-pip () "Toggle Picture-in-Picture floating window." (interactive)
  (etaf-bili--watch-toggle-pip (etaf-bili--current)))
(defun etaf-bili-watch-toggle-auto-next () "Toggle auto-advance." (interactive)
  (etaf-bili--watch-toggle-auto-next (etaf-bili--current)))
(defun etaf-bili-watch-next () "Play next part or next video." (interactive)
  (etaf-bili--watch-step-episode (etaf-bili--current) 1))
(defun etaf-bili-watch-previous () "Play previous part or previous video." (interactive)
  (etaf-bili--watch-step-episode (etaf-bili--current) -1))
(defun etaf-bili-watch-back () "Leave Watch View and return to Gallery." (interactive)
  (etaf-bili--watch-leave (etaf-bili--current)))

(defun etaf-bili-watch-escape ()
  "Close Watch overlay or exit fullscreen first, otherwise return to Gallery."
  (interactive)
  (let ((session (etaf-bili--current)))
    (cond
     ((etaf-value (etaf-bili--session-watch-quality-menu-ref session))
      (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil))
     ((etaf-value (etaf-bili--session-watch-drawer-ref session))
      (etaf-set-value (etaf-bili--session-watch-drawer-ref session) nil))
     ((etaf-value (etaf-bili--session-watch-fullscreen-ref session))
      (etaf-bili--watch-exit-fullscreen session))
     (t (etaf-bili--watch-leave session)))))

(defun etaf-bili-watch-jump-digit ()
  "Jump to 0%..90% of video duration based on the pressed digit key."
  (interactive)
  (let* ((session (etaf-bili--current))
         (ch (and (integerp last-command-event) (- last-command-event ?0)))
         (dur (etaf-bili--session-watch-duration session)))
    (when (and (integerp ch) (<= 0 ch 9) (> dur 0))
      (etaf-bili--watch-seek session (* dur (/ ch 10.0))))))

(defun etaf-bili-open-external ()
  "Open current video in external player (mpv)."
  (interactive)
  (etaf-bili--open-external (etaf-bili--current)))

(defun etaf-bili-open-in-browser () "Open current video in browser." (interactive)
  (etaf-bili--open-browser (etaf-bili--current)))

(defun etaf-bili-copy-org-link ()
  "Copy an Org timestamp link reopening this video at the current second."
  (interactive)
  (let* ((session (etaf-bili--current))
         (src (etaf-value (etaf-bili--session-watch-source-ref session))))
    (if (not src)
        (etaf-bili--toast session "当前没有正在观看的视频" 'info)
      (let* ((bvid (plist-get src :bvid))
             (cid (or (plist-get src :cid) 0))
             (sec (max 0 (round (or (etaf-bili--session-watch-position session) 0))))
             (title (or (plist-get src :title) bvid))
             (link (format "[[elisp:(etaf-bili-open-video %S %d %d)][%s (%s)]]"
                           bvid sec cid title (etaf-bili--clock sec))))
        (kill-new link)
        (etaf-bili--toast
         session (format "已复制 Org 链接：%s" (etaf-bili--clock sec)) 'ok)))))

;;;###autoload
(defun etaf-bili-doctor ()
  "Return capability facts for `etaf-bili' matching `etaf-install-doctor'.
Returns `(:required FACTS :optional FACTS)' where each fact is
`(LABEL AVAILABLE REMEDY)'.  Inspects the environment without modifying it."
  (let ((curl (executable-find etaf-bili-curl-program))
        (node (executable-find etaf-bili-node-program))
        (mpv-native (and (fboundp 'etaf-video-mpv-available-p)
                         (etaf-video-mpv-available-p)))
        (gpu-native (and (fboundp 'etaf-video-gpu-available-p)
                         (etaf-video-gpu-available-p)))
        (ffmpeg (and (executable-find etaf-video-ffmpeg-program)
                     (executable-find etaf-video-ffplay-program)))
        (mpv-cli (executable-find "mpv"))
        (sqlite (and (fboundp 'sqlite-available-p) (sqlite-available-p))))
    (list
     :required
     (list
      (list "curl" (and curl t)
            "Install curl so Bilibili API calls, WBI DASH stream resolution and cover downloads can run."))
     :optional
     (list
      (list "Node.js" (and node t)
            "Install Node.js 18+ so in-app QR sign-in (M-x etaf-bili-login) and account status checks can run.")
      (list "libmpv native video engine" (and mpv-native t)
            "Install libmpv (or run M-x etaf-install-native selecting etaf-media) for hardware-accelerated playback and live ASS danmaku.")
      (list "Native hardware GPU video layer" (and gpu-native t)
            "Run in GUI Emacs on macOS, Windows or Linux with libmpv, egfx-core and etaf-video-mpv (M-x etaf-install-native) for low-CPU GPU playback.")
      (list "ffmpeg / ffplay fallback" (and ffmpeg t)
            "Install ffmpeg as the software fallback playback pipeline and background audio-only mode.")
      (list "External mpv handoff" (and mpv-cli t)
            "Install mpv to support external window playback via `o'.")
      (list "SQLite persistence" (and sqlite t)
            "Use Emacs built with SQLite support to persist watch resume positions, preferences and search history.")))))

(provide 'etaf-bili-app)
;;; etaf-bili-app.el ends here
