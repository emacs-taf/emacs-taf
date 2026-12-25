;;; etaf-ncm-app.el --- Application shell of the NetEase Cloud Music player -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The application layer binds one player model to the Views.  `etaf-ncm-app'
;; owns the reactive boundary and session lifecycle, while `etaf-ncm-open'
;; creates the standalone player buffer and window-fringe fitting.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-service)
(require 'etaf-ncm-model)
(require 'etaf-ncm-hero)
(require 'etaf-ncm-meter)
(require 'etaf-ncm-views)
(require 'etaf-ncm-views-player)
(require 'etaf-ncm-views-now)
(require 'etaf-ncm-commands)

(declare-function etaf-gpu-info "etaf" (&optional buffer-or-name))

;;; Per-instance reactive sources, actions & setup helpers

(defun etaf-ncm--app-sources (session)
  "Construct per-instance reactive sources plist for SESSION."
  (let* ((now-geometry
          (etaf-computed
           (lambda ()
             (let ((metrics (etaf-display-metrics)))
               (etaf-ncm-now-geometry
                (or (etaf-value (etaf-ncm--ref session :columns)) 0)
                (or (etaf-value (etaf-ncm--ref session :window-rows)) 0)
                (plist-get metrics :char-width)
                (plist-get metrics :line-height)
                (etaf-value (etaf-ncm--ref session :now-mode))
                (etaf-value (etaf-ncm--ref session :spectrum))
                (length (etaf-value (etaf-ncm--ref session :lyric))))))
           :test #'equal))
         (now-sections
          (etaf-computed
           (lambda () (plist-get (etaf-value now-geometry) :sections))
           :test #'equal))
         (now-lyric
          (etaf-computed
           (lambda ()
             (etaf-ncm--lyric-panel
              session (plist-get (etaf-value now-sections) :lyrics)))
           :test #'equal)))
    (list
     :palette (etaf-ncm--ref session :theme)
     :cover-file (etaf-ncm--ref session :cover-file)
     :track-title (etaf-ncm--status-source session :title)
     :track-artist (etaf-ncm--status-source session :artist)
     :track-vip (etaf-ncm--status-source session :vip)
     :track-quality (etaf-ncm--status-source session :quality)
     :track-duration (etaf-ncm--status-source session :duration)
     :queue-count (etaf-ncm--status-source session :queue-count)
     :position (etaf-ncm--ref session :position-ref)
     :selected-album (etaf-ncm--ref session :selected-album)
     :hero (etaf-ncm--ref session :hero)
     :hero-accent (etaf-ncm--ref session :hero-accent)
     :now-geometry now-geometry :now-sections now-sections :now-lyric now-lyric
     :lyric-panel (etaf-computed (lambda () (etaf-ncm--lyric-panel session)) :test #'equal)
     :queue-panel (etaf-computed (lambda () (etaf-ncm--queue-panel session)) :test #'equal)
     :playing (etaf-computed (lambda () (eq (etaf-value (etaf-ncm--ref session :state-ref)) 'playing)))
     :lyrics-visible (etaf-computed
                      (lambda () (and (eq (etaf-value (etaf-ncm--ref session :aside)) 'lyrics)
                                      (etaf-ncm--aside-shown-p session))))
     :queue-visible (etaf-computed
                     (lambda () (and (eq (etaf-value (etaf-ncm--ref session :aside)) 'queue)
                                     (etaf-ncm--aside-shown-p session))))
     :pane-list (etaf-computed (lambda () (eq (etaf-value (etaf-ncm--ref session :pane)) 'list)))
     :list-visible (etaf-computed (lambda () (etaf-ncm--list-shown-p session)))
     :now-visible (etaf-computed (lambda () (eq (etaf-value (etaf-ncm--ref session :screen)) 'now))))))

(defun etaf-ncm--app-actions (session)
  "Construct stable per-instance action callbacks plist for SESSION."
  (list
   :on-locate (lambda (section) (etaf-ncm-locate session section))
   :on-search (lambda (text) (etaf-ncm--search-text session text))
   :on-play-library (lambda () (etaf-ncm-play session))
   :on-refresh (lambda () (etaf-ncm-refresh session))
   :on-press-row (lambda (index) (etaf-ncm-press-row session index))
   :on-row-action (lambda (index key) (etaf-ncm-row-action session index key))
   :on-switch-aside
   (lambda (panel)
     (etaf-ncm--write session :aside panel)
     (etaf-next-tick
      (lambda ()
        (when-let* ((buf (plist-get session :buffer))
                    ((buffer-live-p buf))
                    (runtime (etaf-runtime-for-buffer buf)))
          (etaf-ncm--try-focus
           runtime (intern (format "ncm-aside-%s" panel)) t)))))
   :list-keys (etaf-ncm--list-keys session)
   :queue-keys (etaf-ncm--queue-keys session)
   :list-direction (lambda (direction)
                     (let ((etaf-ncm--model session))
                       (pcase direction
                         ('down (etaf-ncm--next-item) 'handled)
                         ('up (etaf-ncm--previous-item) 'handled)
                         (_ 'release))))
   :queue-direction (lambda (direction)
                      (pcase direction
                        ('down (etaf-ncm--queue-step session 1) 'handled)
                        ('up (etaf-ncm--queue-step session -1) 'handled)
                        (_ 'release)))
   :on-list-focus (lambda () (etaf-ncm--reveal-selection session))
   :on-jump-queue (lambda (index) (etaf-ncm-jump-queue session index))
   :on-show-pane (lambda (target) (etaf-ncm-show-pane session target))
   :on-open-library (lambda (section)
                      (etaf-ncm-locate session section)
                      (etaf-ncm-show-pane session 'list))
   :on-show-aside (lambda (target)
                    (etaf-ncm--write session :aside target)
                    (etaf-ncm-show-pane session 'aside))
   :on-toggle (lambda () (etaf-ncm-toggle-playback session))
   :on-next (lambda () (etaf-ncm-next-track session))
   :on-previous (lambda () (etaf-ncm-previous-track session))
   :on-stop (lambda () (etaf-ncm-stop session))
   :on-like (lambda ()
              (etaf-ncm-like session
                             (and (etaf-ncm--flag-value session :liked) t)))
   :on-add (lambda ()
             (when-let* ((row (etaf-ncm--selected-row session)))
               (etaf-ncm-add-to-queue session row)))
   :on-lyrics (lambda ()
                (etaf-batch
                  (etaf-ncm--write session :aside 'lyrics)
                  (etaf-ncm-show-pane session 'aside)))
   :on-queue (lambda ()
               (etaf-batch
                 (etaf-ncm--write session :aside 'queue)
                 (etaf-ncm-show-pane session 'aside)))
   :on-volume (lambda (percent) (etaf-ncm-set-volume session percent))
   :on-seek (lambda (seconds) (etaf-ncm-seek-to session seconds))
   :on-shuffle (lambda ()
                 (etaf-ncm-set-shuffle
                  session (not (etaf-ncm--flag-value session :shuffle))))
   :on-repeat (lambda ()
                (etaf-ncm-set-repeat
                 session (not (etaf-ncm--flag-value session :repeat))))
   :on-cover (lambda () (etaf-ncm--write session :screen 'now))
   :on-back (lambda () (etaf-ncm--write session :screen 'library))
   :on-login (lambda ()
               (unless (etaf-ncm--read session :account)
                 (etaf-ncm-login session)))))

(defun etaf-ncm--setup-surface-and-viewport (session palette)
  "Provide PALETTE, declare host surface theme switch, and watch viewport."
  (setf (plist-get session :buffer) (current-buffer))
  (etaf-theme-provide palette)
  (etaf-watch (lambda () (etaf-ncm-theme-defaults))
              (lambda (theme _old) (etaf-ncm--write session :theme theme))
              :immediate t :test #'equal :name 'etaf-ncm-theme)
  (when-let* ((surface (etaf-surface-host)))
    (etaf-surface-declare surface :theme palette
                          :mode etaf-ncm--theme-mode
                          :modes etaf-ncm--theme-modes))
  (etaf-watch #'etaf-viewport
              (lambda (viewport _old)
                (when viewport
                  (etaf-ncm--sync-viewport session viewport))
                nil)
              :immediate t))

(defun etaf-ncm--setup-now-screen (session)
  "Install reactive watchers for the full-page now-playing screen and backdrop."
  (etaf-watch (lambda ()
                (list (etaf-value (etaf-ncm--ref session :screen))
                      (etaf-value (etaf-ncm--ref session :columns))
                      (etaf-value (etaf-ncm--ref session :window-rows))
                      (etaf-value (etaf-ncm--ref session :now-mode))
                      (etaf-value (etaf-ncm--ref session :cover-file))))
              (lambda (_value _old)
                (when (eq (etaf-ncm--read session :screen) 'now)
                  (etaf-ncm--safe-ensure-now-art session))
                nil))
  (etaf-watch (lambda () (etaf-value (etaf-ncm--ref session :screen)))
              (lambda (value _old)
                (if (eq value 'now)
                    (progn
                      (etaf-ncm--start-visual session)
                      (etaf-next-tick
                       (lambda ()
                         (when-let* ((buf (plist-get session :buffer))
                                     ((buffer-live-p buf))
                                     (runtime (etaf-runtime-for-buffer buf)))
                           (etaf-ncm--try-focus runtime 'ncm-now-back t)))))
                  (etaf-ncm--stop-visual session))
                nil)
              :name 'ncm-screen-focus)
  (etaf-watch-effect
   (lambda ()
     (when (eq (etaf-value (etaf-ncm--ref session :screen)) 'now)
       (let ((cover (etaf-value (etaf-ncm--ref session :cover-file)))
             (columns (etaf-value (etaf-ncm--ref session :columns)))
             (rows (etaf-value (etaf-ncm--ref session :window-rows)))
             (panel (plist-get (etaf-value (etaf-ncm--ref session :theme)) :ui-bg))
             (mode (etaf-value (etaf-ncm--ref session :now-mode)))
             (metrics (etaf-ncm--display-metrics (plist-get session :buffer))))
         (etaf-next-tick
          (lambda ()
            (etaf-ncm--sync-now-art session cover columns rows panel metrics
                                    mode)))))
     nil)
   :name 'ncm-now-art))

(defun etaf-ncm--setup-highlights-and-mount (session src)
  "Install highlight bar transitions, focus watchers, and mount/unmount hooks."
  (let* ((lines (etaf-ncm--list-highlights session))
         (selection-target (etaf-ref (car lines) :name 'ncm-selection-target))
         (playing-target (etaf-ref (cdr lines) :name 'ncm-playing-target))
         (selection-bar (etaf-transition selection-target
                                         :duration 0.15 :easing 'ease-out
                                         :name 'ncm-selection-bar))
         (playing-bar (etaf-transition playing-target
                                       :duration 0.15 :easing 'ease-out
                                       :name 'ncm-playing-bar)))
    (setf (plist-get session :highlight-targets)
          (cons selection-target playing-target))
    (etaf-watch selection-bar
                (lambda (line _old)
                  (etaf-ncm--apply-highlight-geometry
                   session 'ncm-list-selection line)
                  (etaf-next-tick (lambda () (etaf-ncm--reveal-selection session))))
                :name 'ncm-selection-bar-move)
    (etaf-watch playing-bar
                (lambda (line _old)
                  (etaf-ncm--apply-highlight-geometry
                   session 'ncm-list-playing line))
                :name 'ncm-playing-bar-move))
  (etaf-watch-effect
   (lambda ()
     (etaf-ncm--schedule-list-highlights session
                                         (etaf-ncm--list-highlights session))))
  (etaf-watch (etaf-ncm--ref session :scroll-request)
              (lambda (req _old)
                (when (consp req)
                  (when-let* ((buf (plist-get session :buffer))
                              ((buffer-live-p buf))
                              (rt (etaf-runtime-for-buffer buf))
                              ((etaf-runtime-mounted-p rt))
                              ((etaf-runtime-host-node rt 'ncm-list-scroll)))
                    (etaf-scroll-to rt 'ncm-list-scroll (cdr req)))))
              :flush 'post :test #'equal :name 'ncm-scroll-sync)
  (etaf-watch (etaf-ncm--ref session :selection)
              (lambda (_sel _old)
                (etaf-ncm--reveal-selection session))
              :flush 'post :name 'ncm-selection-reveal)
  (etaf-watch (lambda ()
                (list (etaf-value (plist-get src :pane-list))
                      (etaf-value (plist-get src :list-visible))
                      (etaf-value (plist-get src :lyrics-visible))
                      (etaf-value (plist-get src :queue-visible))))
              (lambda (&rest _)
                (etaf-next-tick (lambda () (etaf-ncm--settle-focus session))))
              :flush 'post :test #'equal)
  (etaf-on-mounted
   (lambda ()
     (etaf-ncm--start session)
     (etaf-ncm-refresh session)
     (etaf-next-tick (lambda () (etaf-ncm--settle-focus session)))))
  (etaf-on-unmounted
   (lambda ()
     (etaf-ncm--stop-visual session)
     (etaf-ncm--dispose session))))

;;; Sub-Components of `etaf-ncm-app'

(etaf-define-component etaf-ncm--app-list-column (&key session src act)
  "Render the library column panel (header, chips, error notice, and song list)."
  :view
  (etaf-ncm--view-list-panel
   :layout (etaf-ncm--read session :layout)
   :columns (etaf-ncm--read session :columns)
   :window-rows (etaf-ncm--read session :window-rows)
   :visible (plist-get src :list-visible)
   (etaf-ncm--view-header
    :model session
    :layout (etaf-ncm--read session :layout)
    :columns (etaf-ncm--read session :columns)
    :short (etaf-ncm-layout-short-p (etaf-ncm--read session :window-rows))
    :on-search (plist-get act :on-search)
    :on-play-library (plist-get act :on-play-library)
    :on-refresh (plist-get act :on-refresh))
   (etaf-ncm--view-chips
    :if (eq (etaf-ncm--read session :layout) 'narrow)
    :model session
    :columns (etaf-ncm--read session :columns)
    :groups etaf-ncm-sections
    :on-locate (plist-get act :on-locate))
   (flex :position 'absolute :z-index 0
         :left (list 'ch (if (etaf-ncm--compact-layout-p session) 1 2))
         :top (list 'lh (1- (etaf-ncm-layout-list-top
                             (etaf-ncm--read session :layout))))
         :visibility (if (etaf-ncm--read session :error) 'visible 'hidden)
         :width (list 'ch (etaf-ncm-layout-list-columns
                           (etaf-ncm--read session :layout)
                           (etaf-ncm--read session :columns)))
         :height (list 'lh (etaf-ncm--notice-lines
                            (etaf-ncm--read session :message)
                            (etaf-ncm--read session :layout)
                            (etaf-ncm--read session :columns)))
         :align-items 'start :padding '((lh 0) (ch 1))
         :background-color (etaf-ncm-color :danger-bg)
         :color (etaf-ncm-color :danger)
     (box :height 'stretch :overflow 'hidden :wrap-mode 'word
       (text (expr (or (etaf-ncm--reactive-text
                        (etaf-ncm--ref session :message))
                       "")))))
   (etaf-ncm--view-list
    :model session
    :compact (etaf-ncm--compact-layout-p session)
    :selection (etaf-ncm--ref session :selection)
    :keys (plist-get act :list-keys)
    :on-direction (plist-get act :list-direction)
    :on-focus (plist-get act :on-list-focus)
    :on-press (plist-get act :on-press-row)
    :on-action (plist-get act :on-row-action))))

(etaf-define-component etaf-ncm--app-player-dock (&key session src act)
  "Render the 5-row bottom transport bar dock."
  :view
  (box :position 'relative :z-index 0 :width 'stretch
       :height (list 'lh etaf-ncm-layout-bar-rows) :flex-shrink 0
    (etaf-ncm--view-player
     :compact (etaf-ncm--compact-layout-p session)
     :title (plist-get src :track-title) :artist (plist-get src :track-artist)
     :vip (plist-get src :track-vip) :quality (plist-get src :track-quality)
     :cover (plist-get src :cover-file) :playing (plist-get src :playing)
     :elapsed (plist-get src :position) :duration (plist-get src :track-duration)
     :volume (etaf-ncm--ref session :volume-ref)
     :shuffle (etaf-ncm--ref session :shuffle-ref)
     :liked (etaf-ncm--ref session :liked-ref)
     :repeat (etaf-ncm--ref session :repeat-ref)
     :message (etaf-ncm--ref session :message)
     :lyrics (plist-get src :lyrics-visible) :queue-count (plist-get src :queue-count)
     :on-toggle (plist-get act :on-toggle) :on-next (plist-get act :on-next)
     :on-previous (plist-get act :on-previous) :on-stop (plist-get act :on-stop)
     :on-like (plist-get act :on-like) :on-add (plist-get act :on-add)
     :on-lyrics (plist-get act :on-lyrics) :on-queue (plist-get act :on-queue)
     :on-cover (plist-get act :on-cover) :on-volume (plist-get act :on-volume)
     :on-seek (plist-get act :on-seek) :on-shuffle (plist-get act :on-shuffle)
     :on-repeat (plist-get act :on-repeat))))

(etaf-define-component etaf-ncm--app-now-overlay (&key session src act)
  "Render the full-window now-playing overlay layer."
  :view
  (box :position 'absolute :left '(px 0) :top '(lh 0)
       :width '(% 100) :height '(% 100) :z-index 5
    (etaf-ncm--view-now
     :title (plist-get src :track-title) :artist (plist-get src :track-artist)
     :album (plist-get src :selected-album)
     :cover (etaf-value (plist-get src :cover-file))
     :hero (etaf-value (plist-get src :hero))
     :spectrum (etaf-ncm--ref session :spectrum)
     :accent (or (etaf-value (plist-get src :hero-accent)) (etaf-ncm-color :accent))
     :panel (etaf-ncm-color :bg) :playing (plist-get src :playing)
     :liked (etaf-ncm--ref session :liked-ref)
     :elapsed (plist-get src :position) :duration (plist-get src :track-duration)
     :projection (plist-get src :now-lyric)
     :geometry (etaf-value (plist-get src :now-geometry))
     :sections (etaf-value (plist-get src :now-sections))
     :on-back (plist-get act :on-back) :on-toggle (plist-get act :on-toggle)
     :on-next (plist-get act :on-next) :on-previous (plist-get act :on-previous)
     :on-like (plist-get act :on-like) :on-seek (plist-get act :on-seek))))

(etaf-define-component etaf-ncm--app-widget-card (&key session src act)
  "Render the compact card/tile widget shell for SESSION."
  :view
  (etaf-ncm--view-card
   :model session :tile (eq (etaf-ncm--read session :layout) 'tile)
   :title (plist-get src :track-title) :artist (plist-get src :track-artist)
   :album (plist-get src :selected-album) :cover (plist-get src :cover-file)
   :liked (etaf-ncm--ref session :liked-ref)
   :projection (plist-get src :lyric-panel) :rows (etaf-ncm--read session :lyric-rows)
   :queue-projection (plist-get src :queue-panel) :pane-list (plist-get src :pane-list)
   :lyrics (plist-get src :lyrics-visible) :queue (plist-get src :queue-visible)
   :playing (plist-get src :playing) :elapsed (plist-get src :position)
   :duration (plist-get src :track-duration) :selection (etaf-ncm--ref session :selection)
   :list-keys (plist-get act :list-keys) :list-direction (plist-get act :list-direction)
   :on-list-focus (plist-get act :on-list-focus) :on-press (plist-get act :on-press-row)
   :on-action (plist-get act :on-row-action) :queue-keys (plist-get act :queue-keys)
   :queue-direction (plist-get act :queue-direction) :on-jump (plist-get act :on-jump-queue)
   :on-toggle (plist-get act :on-toggle) :on-next (plist-get act :on-next)
   :on-previous (plist-get act :on-previous) :on-like (plist-get act :on-like)
   :on-seek (plist-get act :on-seek) :section (etaf-ncm--ref session :section)
   :on-library (plist-get act :on-open-library) :on-aside (plist-get act :on-show-aside)
   :on-cover (plist-get act :on-cover) :error (etaf-ncm--read session :error)
   :message (etaf-ncm--ref session :message)))

;;; Application Component and entry points

(etaf-define-component etaf-ncm-app (&key model)
  "Render the player for MODEL and own its session lifecycle.
MODEL must come from `etaf-ncm-create'.  Mounting provides the palette for the
subtree, starts playback polling and loads the current library; unmounting
releases the polling timer and the session's pending backend requests."
  :bindings ((session (or model
                          (signal 'etaf-ncm-error
                                  '("etaf-ncm-app needs the :model from `etaf-ncm-create'"))))
             (src (etaf-ncm--app-sources session))
             (act (etaf-ncm--app-actions session))
             (keys (etaf-ncm--keys session)))
  :setup
  (progn
    (etaf-ncm--setup-surface-and-viewport session (plist-get src :palette))
    (etaf-ncm--setup-now-screen session)
    (etaf-ncm--setup-highlights-and-mount session src))
  :view
  (flex :position 'relative :flex-direction 'column :width 'stretch :height 'stretch
        :color (etaf-ncm-color :ink) :bgcolor (etaf-ncm-color :panel)
        :keys keys :aria-label "网易云音乐"
        :help '("音乐由独立的 mpv 后端播放；查看帮助不会暂停播放或改变队列。"
                "关闭窗口后音乐继续，退出客户端才会停止播放。登录过期时可重新登录并刷新曲库。")
    (etaf-ncm--app-widget-card
     :if (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout))
     :session session :src src :act act)
    (box :width 'stretch :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0))
    (etaf-ncm--view-sidebar
     :if (memq (etaf-ncm--read session :layout) '(wide medium))
     :compact (eq (etaf-ncm--read session :layout) 'medium)
     :model session
     :height (if-let* ((rows (etaf-ncm--read session :window-rows)))
                 (list 'lh (etaf-ncm-layout-aside-rows
                            (etaf-ncm--read session :layout) rows))
               '(% 100))
     :groups etaf-ncm-sections
     :on-locate (plist-get act :on-locate) :on-login (plist-get act :on-login))
    (etaf-ncm--app-list-column
     :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
     :session session :src src :act act)
    (etaf-ncm--view-aside
     :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
     :kind 'lyrics :visible (plist-get src :lyrics-visible)
     :layout (etaf-ncm--read session :layout) :columns (etaf-ncm--read session :columns)
     :window-rows (etaf-ncm--read session :window-rows)
     :title (plist-get src :track-title) :artist (plist-get src :track-artist)
     :album (plist-get src :selected-album) :cover (plist-get src :cover-file)
     :projection (plist-get src :lyric-panel) :rows (etaf-ncm--read session :lyric-rows)
     :on-switch (plist-get act :on-switch-aside))
    (etaf-ncm--view-aside
     :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
     :kind 'queue :visible (plist-get src :queue-visible)
     :layout (etaf-ncm--read session :layout) :columns (etaf-ncm--read session :columns)
     :window-rows (etaf-ncm--read session :window-rows)
     :projection (plist-get src :queue-panel) :rows (etaf-ncm--read session :queue-rows)
     :queue-keys (plist-get act :queue-keys) :queue-direction (plist-get act :queue-direction)
     :on-switch (plist-get act :on-switch-aside) :on-jump (plist-get act :on-jump-queue))
    (etaf-ncm--view-pane-tabs
     :if (and (etaf-ncm--compact-layout-p session)
              (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout))))
     :pane-list (plist-get src :pane-list)
     :lyrics (plist-get src :lyrics-visible) :queue (plist-get src :queue-visible)
     :on-pane (plist-get act :on-show-pane) :on-aside (plist-get act :on-show-aside))
    (etaf-ncm--app-player-dock
     :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
     :session session :src src :act act)
    (etaf-ncm--app-now-overlay
     :if (etaf-ncm--active-value (plist-get src :now-visible))
     :session session :src src :act act)))

(defun etaf-ncm-view (&optional model)
  "Return the player View for MODEL.
MODEL defaults to a new session, exactly as `etaf-ncm-open' creates one; pass a
session from `etaf-ncm-create' to embed the player in your own mount."
  (etaf-view (etaf-ncm-app :model (or model (etaf-ncm-create)))))

(defun etaf-ncm--list-highlights (app)
  "Return APP's (SELECTION-LINE . PLAYING-LINE) across the rendered canvas."
  (let* ((rows (etaf-ncm--read app :rows))
         (size (min (length rows) (max 1 etaf-ncm-render-limit)))
         (selection (etaf-ncm--read app :selection))
         (played (or (etaf-value (plist-get app :playing-id))
                     (plist-get (etaf-ncm--read app :status) :song-id)))
         (playing -1)
         (index 0)
         (cursor rows))
    (when played
      (while (and cursor (< index size))
        (when (equal (plist-get (car cursor) :id) played)
          (setq playing index))
        (setq cursor (cdr cursor)
              index (1+ index))))
    (cons (if (and (> size 0) (>= selection 0) (< selection size)) selection -1)
          playing)))

(defun etaf-ncm--apply-highlight-geometry (app host line)
  "Move APP's HOST bar to LINE through the retained geometry boundary."
  (when-let* ((buffer (plist-get app :buffer))
              ((buffer-live-p buffer))
              (runtime (etaf-runtime-for-buffer buffer))
              ((etaf-runtime-mounted-p runtime))
              ((etaf-runtime-host-node runtime host))
              ((numberp line)))
    (etaf-runtime-update-host-geometry runtime host :top (list 'lh line))))

(defun etaf-ncm--apply-list-highlights (app &optional lines)
  "Move APP's highlight bars to LINES, defaulting to the current page."
  (let ((lines (or lines (plist-get app :highlight-lines))))
    (when lines
      (etaf-ncm--apply-highlight-geometry app 'ncm-list-selection (car lines))
      (etaf-ncm--apply-highlight-geometry app 'ncm-list-playing (cdr lines))
      (etaf-ncm--reveal-selection app))))

(defun etaf-ncm--schedule-list-highlights (app lines)
  "Move APP's highlight bars to LINES when changed."
  (unless (equal lines (plist-get app :highlight-lines))
    (setf (plist-get app :highlight-lines) lines)
    (let ((targets (plist-get app :highlight-targets)))
      (if targets
          (etaf-batch
            (etaf-set-value (car targets) (car lines))
            (etaf-set-value (cdr targets) (cdr lines)))
        (etaf-ncm--apply-list-highlights app lines)))))

(defun etaf-ncm--fit-fringe (window)
  "Give WINDOW the right fringe its character cells do not cover."
  (when (and window (window-live-p window)
             (plist-get (etaf-display-capabilities (window-frame window)) :graphic))
    (let* ((buffer (window-buffer window))
           (left (car (window-fringes window)))
           (cell (or (and (etaf-runtime-for-buffer buffer)
                          (plist-get (etaf-ncm--display-metrics buffer) :char-width))
                     (frame-char-width (window-frame window))))
           (width (- (window-pixel-width window) left))
           (rest (and (> cell 0) (mod width cell))))
      (when (and (integerp left) (integerp rest) (>= rest 0))
        (set-window-fringes window left rest nil t))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (face-remap-set-base 'fringe :background (etaf-ncm-color :bg)))))))

(defcustom etaf-ncm-renderer 'text
  "ETAF rendering backend for `etaf-ncm' (`text', `auto' or `gpu').
`gpu' mounts the entire player on the exclusive EGFX native GPU paint
target with zero buffer text writes; `auto' uses GPU when available."
  :type '(choice (const :tag "Emacs text buffer" text)
                 (const :tag "Auto (GPU when available)" auto)
                 (const :tag "EGFX GPU renderer" gpu))
  :group 'etaf-ncm)

(defun etaf-ncm-open (&optional model)
  "Open the NetEase Cloud Music player and return its buffer."
  (interactive)
  (when (and (called-interactively-p 'interactive)
             (null model)
             (fboundp 'etaf-ncm-doctor))
    (let ((missing (cl-remove-if #'cadr (plist-get (etaf-ncm-doctor) :required))))
      (when missing
        (user-error "etaf-ncm requires %s: %s (run M-x etaf-install-doctor for install commands)"
                    (mapconcat #'car missing ", ")
                    (nth 2 (car missing))))))
  (let* ((model (or model (etaf-ncm-create)))
         (buffer (etaf-app-open
                  etaf-ncm-buffer-name (etaf-ncm-view model)
                  :app 'etaf-ncm
                  :state model
                  :renderer etaf-ncm-renderer
                  :mode-line t
                  :background (lambda () (plist-get (etaf-ncm--read model :theme) :ui-bg))
                  :on-fit (lambda (window)
                            (plist-put model :buffer (current-buffer))
                            (unless (and (fboundp 'etaf-gpu-info)
                                         (plist-get (etaf-gpu-info (current-buffer)) :active))
                              (etaf-ncm--fit-fringe window))))))
    (etaf-runtime-flush (etaf-runtime-for-buffer buffer))
    (etaf-ncm--apply-list-highlights model (etaf-ncm--list-highlights model))
    buffer))

(defun etaf-ncm-open-gpu (&optional model)
  "Open `etaf-ncm' with the exclusive EGFX GPU renderer (`:renderer gpu')."
  (interactive)
  (let ((etaf-ncm-renderer 'gpu))
    (etaf-ncm-open model)))

(provide 'etaf-ncm-app)
;;; etaf-ncm-app.el ends here
