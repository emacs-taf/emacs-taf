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
(require 'etaf-anim)
(require 'etaf-shell)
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

(declare-function etaf-gpu-info "etaf-gpu" (&optional buffer-or-name))

;;; Application Component and entry points
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-ncm-app (&key model)
  "Render the player for MODEL and own its session lifecycle.
MODEL must come from `etaf-ncm-create'.  Mounting provides the palette for the
subtree, starts playback polling and loads the current library; unmounting
releases the polling timer and the session's pending backend requests."
  :bindings ((session (or model
                          (signal 'etaf-ncm-error
                                  '("etaf-ncm-app needs the :model from `etaf-ncm-create'"))))
             (palette (etaf-ncm--ref session :theme))
             (cover-file (etaf-ncm--ref session :cover-file))
             (track-title (etaf-ncm--status-source session :title))
             (track-artist (etaf-ncm--status-source session :artist))
             (track-vip (etaf-ncm--status-source session :vip))
             (track-quality (etaf-ncm--status-source session :quality))
             (track-duration (etaf-ncm--status-source session :duration))
             (queue-count (etaf-ncm--status-source session :queue-count))
             (position (etaf-ncm--ref session :position-ref))
             (lyric-panel (etaf-computed (lambda () (etaf-ncm--lyric-panel session)) :test #'equal))
             (queue-panel (etaf-computed (lambda () (etaf-ncm--queue-panel session)) :test #'equal))
             ;; The transport glyph reads the retained state source directly;
             ;; the view never reads the state itself, so a toggle publishes a
             ;; prepared text update instead of re-rendering the app.
             (playing (etaf-computed
                       (lambda ()
                         (eq (etaf-value (etaf-ncm--ref session :state-ref)) 'playing))))
             ;; Callbacks are instance values, not per-render closures: a
             ;; re-render that passes a new function object to a keyed child
             ;; would make that child render again for nothing.
             (on-locate (lambda (section) (etaf-ncm-locate session section)))
             (on-search (lambda (text) (etaf-ncm--search-text session text)))
             (on-play-library (lambda () (etaf-ncm-play session)))
             (on-refresh (lambda () (etaf-ncm-refresh session)))
             (on-press-row (lambda (index) (etaf-ncm-press-row session index)))
             (on-row-action (lambda (index key)
                              (etaf-ncm-row-action session index key)))
             (on-switch-aside (lambda (panel)
                                (etaf-ncm--write session :aside panel)
                                ;; The tab row belongs to the aside variant
                                ;; that just hid; continue on the shown one.
                                (etaf-next-tick
                                 (lambda ()
                                   (when-let* ((buf (plist-get session :buffer))
                                               ((buffer-live-p buf))
                                               (runtime (etaf-runtime-for-buffer buf)))
                                     (etaf-ncm--try-focus
                                      runtime (intern (format "ncm-aside-%s" panel)) t))))))
             (keys (etaf-ncm--keys session))
             (list-keys (etaf-ncm--list-keys session))
             (queue-keys (etaf-ncm--queue-keys session))
             (list-direction
              (lambda (direction)
                (let ((etaf-ncm--model session))
                  (pcase direction
                    ('down (etaf-ncm--next-item) 'handled)
                    ('up (etaf-ncm--previous-item) 'handled)
                    (_ 'release)))))
             (queue-direction
              (lambda (direction)
                (pcase direction
                  ('down (etaf-ncm--queue-step session 1) 'handled)
                  ('up (etaf-ncm--queue-step session -1) 'handled)
                  (_ 'release))))
             (on-list-focus (lambda () (etaf-ncm--reveal-selection session)))
             (on-jump-queue (lambda (index) (etaf-ncm-jump-queue session index)))
             (on-show-pane (lambda (target) (etaf-ncm-show-pane session target)))
             ;; A card names two libraries instead of a generic list tab, so a
             ;; press both loads that library and brings the list into front.
             (on-open-library (lambda (section)
                                (etaf-ncm-locate session section)
                                (etaf-ncm-show-pane session 'list)))
             (on-show-aside (lambda (target)
                              (etaf-ncm--write session :aside target)
                              (etaf-ncm-show-pane session 'aside)))
             (on-toggle (lambda () (etaf-ncm-toggle-playback session)))
             (on-next (lambda () (etaf-ncm-next-track session)))
             (on-previous (lambda () (etaf-ncm-previous-track session)))
             (on-stop (lambda () (etaf-ncm-stop session)))
             (on-like (lambda ()
                        ;; The heart is a toggle: a press on a liked song
                        ;; removes the like.  The retained like source, not the
                        ;; last repainted status, is the current reading.
                        (etaf-ncm-like session
                                       (and (etaf-ncm--flag-value session :liked) t))))
             (on-add (lambda ()
                       (when-let* ((row (etaf-ncm--selected-row session)))
                         (etaf-ncm-add-to-queue session row))))
             (on-lyrics (lambda ()
                          (etaf-batch
                            (etaf-ncm--write session :aside 'lyrics)
                            (etaf-ncm-show-pane session 'aside))))
             (on-queue (lambda ()
                         (etaf-batch
                           (etaf-ncm--write session :aside 'queue)
                           (etaf-ncm-show-pane session 'aside))))             (on-volume (lambda (percent) (etaf-ncm-set-volume session percent)))
             (on-seek (lambda (seconds) (etaf-ncm-seek-to session seconds)))
             (on-shuffle (lambda ()
                           (etaf-ncm-set-shuffle
                            session
                            (not (etaf-ncm--flag-value session :shuffle)))))
             (on-repeat (lambda ()
                          (etaf-ncm-set-repeat
                           session
                           (not (etaf-ncm--flag-value session :repeat)))))
             ;; Aside and pane sources are read inside Host bindings, so a panel
             ;; switch publishes retained visibility and paint instead of
             ;; re-rendering the app.
             (lyrics-visible (etaf-computed
                              (lambda ()
                                (and (eq (etaf-value (etaf-ncm--ref session :aside)) 'lyrics)
                                     (etaf-ncm--aside-shown-p session)))))
             (queue-visible (etaf-computed
                             (lambda ()
                               (and (eq (etaf-value (etaf-ncm--ref session :aside)) 'queue)
                                    (etaf-ncm--aside-shown-p session)))))
             (pane-list (etaf-computed
                         (lambda ()
                           (eq (etaf-value (etaf-ncm--ref session :pane)) 'list))))
             (list-visible (etaf-computed
                            (lambda () (etaf-ncm--list-shown-p session))))
             ;; The lyric panel's album line follows the selection through a
             ;; retained source the model writes, so a row move repaints only
             ;; that text instead of re-rendering the aside.
             (selected-album (etaf-ncm--ref session :selected-album))
             ;; The full-page view: a press on the playing cover opens it and
             ;; its own controls close it.  The page reads the same retained
             ;; sources as the bar, so playback keeps painting behind it.
             (screen (etaf-ncm--ref session :screen))
             (hero (etaf-ncm--ref session :hero))
             (hero-accent (etaf-ncm--ref session :hero-accent))
             (now-visible (etaf-computed
                           (lambda ()
                             (eq (etaf-value (etaf-ncm--ref session :screen)) 'now))))
             ;; The page sizes itself from the region it covers: the same
             ;; geometry drives the picture builder and the layout.
             (now-geometry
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
             ;; The geometry already decided which parts fit, so the page draws
             ;; that list instead of asking again with a different row count.
             (now-sections (etaf-computed
                            (lambda () (plist-get (etaf-value now-geometry) :sections))
                            :test #'equal))
             ;; The page asks for a lyric window as tall as its own slot, so
             ;; the block is centred in the panel instead of clipped at the top.
             (now-lyric (etaf-computed
                         (lambda ()
                           (etaf-ncm--lyric-panel
                            session
                            (plist-get (etaf-value now-sections) :lyrics)))
                         :test #'equal))
             (on-cover (lambda () (etaf-ncm--write session :screen 'now)))
             (on-back (lambda () (etaf-ncm--write session :screen 'library)))
             (on-login (lambda ()
                         (unless (etaf-ncm--read session :account)
                           (etaf-ncm-login session)))))
  :setup
  (progn
    ;; Record the mounted buffer here so embedded hosts (such as posframes) and
    ;; standalone windows both expose the session buffer to backdrop, focus and
    ;; highlight helpers.
    (setf (plist-get session :buffer) (current-buffer))
    (etaf-theme-provide palette)
    ;; One appearance state: the palette follows the player's mode cell and
    ;; the appearance its host provides, and the host paints from the same
    ;; cell, so `T' and a panel's title-bar switch repaint both.
    (etaf-watch (lambda () (etaf-ncm-theme-defaults))
                (lambda (theme _old) (etaf-ncm--write session :theme theme))
                :immediate t :test #'equal :name 'etaf-ncm-theme)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme palette
                            :mode etaf-ncm--theme-mode
                            :modes etaf-ncm--theme-modes))
    ;; The mounted player lays out for the region it is given: its own
    ;; buffer window when it stands alone, or the host window, pane or tab
    ;; that embeds it (see `etaf-viewport').
    ;; A watcher, not an effect: the sync reads the values it writes, and
    ;; an effect would rerun on its own writes and undo a pane chosen in a
    ;; wide layout.
    ;; `etaf-viewport' is the region the Runtime is mounted in, and inside a
    ;; posframe that is the posframe's own box.  Trust it: reading the window
    ;; instead picked up whichever window happened to show the buffer (the main
    ;; frame, a pop-up, the one behind the posframe) and laid the page out for
    ;; that, so the artwork was built for a size it was never drawn at — one
    ;; picture in a corner, a block of panel colour beside it.
    (etaf-watch #'etaf-viewport
                (lambda (viewport _old)
                  (when viewport
                    (etaf-ncm--sync-viewport session viewport))
                  nil)
                :immediate t)
    ;; The page's backdrop is a file, not a live picture: build it when the
    ;; page opens, when the playing song changes and when the window resizes.
    ;; The Builder reads only its inputs, so the refs it publishes cannot wake
    ;; it again; a cover that cannot be turned into a picture leaves the page
    ;; on the plain cover.
    ;; Escape is framework-owned: it dismisses the innermost Host with an
    ;; `:on-dismiss' handler, so the page must own the focus when it opens; the
    ;; same switch starts and stops the frames and the decoder behind them.
    ;; The backdrop follows the page's own inputs: opening it, resizing the
    ;; window, changing the design or the playing cover rebuilds it once.
    ;; Nothing on the frame clock touches it.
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
               ;; One place decides the cell, so a build started from here and
               ;; one started from a resize cannot disagree about the picture.
               (metrics (etaf-ncm--display-metrics (plist-get session :buffer))))
           (etaf-next-tick
            (lambda ()
              (etaf-ncm--sync-now-art session cover columns rows panel metrics
                                      mode)))))
       nil)
     :name 'ncm-now-art)
    ;; The two overlay bars follow line targets through `etaf-transition':
    ;; a selection or playback move slides each bar on the shared clock, so
    ;; only the damaged rows repaint.  The Scope owns both runs and stops
    ;; them on unmount.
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
    (etaf-watch (lambda () (list (etaf-value pane-list) (etaf-value list-visible)
                                 (etaf-value lyrics-visible) (etaf-value queue-visible)))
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
  :view
  (flex :position 'relative :flex-direction 'column :width 'stretch :height 'stretch
        ;; The shell paints no margin of its own: one clear line at the top is
        ;; the panels' own top padding and one under the player belongs to the
        ;; player bar, so the surface stays one background at every size.
        ;; The root's own colour is what Ebox paints the window's partial last
        ;; row with (`ebox--sync-canvas'), and that strip sits under the
        ;; transport.  Every region above it paints its own background, so only
        ;; the strip shows this colour, and it is the bar's surface.
        :color (etaf-ncm-color :ink) :bgcolor (etaf-ncm-color :panel)
        :keys keys :aria-label "网易云音乐"
        :help '("音乐由独立的 mpv 后端播放；查看帮助不会暂停播放或改变队列。"
                "关闭窗口后音乐继续，退出客户端才会停止播放。登录过期时可重新登录并刷新曲库。")
    (etaf-ncm--view-card
     :if (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout))
     :model session
     :tile (eq (etaf-ncm--read session :layout) 'tile)
     :title track-title :artist track-artist :album selected-album :cover cover-file
     :liked (etaf-ncm--ref session :liked-ref)
     :projection lyric-panel :rows (etaf-ncm--read session :lyric-rows)
     :queue-projection queue-panel
     :pane-list pane-list :lyrics lyrics-visible :queue queue-visible
     :playing playing :elapsed position :duration track-duration
     :selection (etaf-ncm--ref session :selection)
     :list-keys list-keys :list-direction list-direction :on-list-focus on-list-focus
     :on-press on-press-row :on-action on-row-action
     :queue-keys queue-keys :queue-direction queue-direction :on-jump on-jump-queue
     :on-toggle on-toggle :on-next on-next :on-previous on-previous
     :on-like on-like :on-seek on-seek
     :section (etaf-ncm--ref session :section)
     :on-library on-open-library :on-aside on-show-aside :on-cover on-cover
     :error (etaf-ncm--read session :error)
     :message (etaf-ncm--ref session :message))
    (box :width 'stretch :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0))
      (etaf-ncm--view-sidebar
       :if (eq (etaf-ncm--read session :layout) 'wide)
       :model session
       :height (if-let* ((rows (etaf-ncm--read session :window-rows)))
                   (list 'lh (etaf-ncm-layout-aside-rows
                              (etaf-ncm--read session :layout) rows))
                 '(% 100))
       :groups etaf-ncm-sections
       :on-locate on-locate
       :on-login on-login)
      (etaf-ncm--view-sidebar
       :if (eq (etaf-ncm--read session :layout) 'medium)
       :compact t
       :model session
       :height (if-let* ((rows (etaf-ncm--read session :window-rows)))
                   (list 'lh (etaf-ncm-layout-aside-rows
                              (etaf-ncm--read session :layout) rows))
                 '(% 100))
       :groups etaf-ncm-sections
       :on-locate on-locate
       :on-login on-login)
      (etaf-ncm--view-list-panel
       :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
       :layout (etaf-ncm--read session :layout)
       :columns (etaf-ncm--read session :columns)
       :window-rows (etaf-ncm--read session :window-rows)
       :visible list-visible
        (etaf-ncm--view-header
         :model session
         :layout (etaf-ncm--read session :layout)
         :columns (etaf-ncm--read session :columns)
         :short (etaf-ncm-layout-short-p (etaf-ncm--read session :window-rows))
         :on-search on-search
         :on-play-library on-play-library
         :on-refresh on-refresh)
        (etaf-ncm--view-chips
         :if (eq (etaf-ncm--read session :layout) 'narrow)
         :model session
         :columns (etaf-ncm--read session :columns)
         :groups etaf-ncm-sections
         :on-locate on-locate)
        (flex :position 'absolute :z-index 0
              ;; The banner starts where the page starts: under the header in
              ;; every tier, and under the chip strip in the narrow one.
              :left (list 'ch (if (etaf-ncm--compact-layout-p session) 1 2))
              :top (list 'lh (1- (etaf-ncm-layout-list-top
                                  (etaf-ncm--read session :layout))))
              :visibility (if (etaf-ncm--read session :error) 'visible 'hidden)
              :width (list 'ch (etaf-ncm-layout-list-columns
                                (etaf-ncm--read session :layout)
                                (etaf-ncm--read session :columns)))
              ;; Wrap long error messages across the full library width.
              :height (list 'lh (etaf-ncm--notice-lines
                                (etaf-ncm--read session :message)
                                (etaf-ncm--read session :layout)
                                (etaf-ncm--read session :columns)))
              :align-items 'start :padding '((lh 0) (ch 1))
              :background-color (etaf-ncm-color :danger-bg)
              :color (etaf-ncm-color :danger)
          (box :height 'stretch :overflow 'hidden :wrap-mode 'word
            (text (expr (or (etaf-ncm--reactive-text (etaf-ncm--ref session :message)) "")))))
        (etaf-ncm--view-list
         :model session
         :compact (etaf-ncm--compact-layout-p session)
         :selection (etaf-ncm--ref session :selection)
         :keys list-keys :on-direction list-direction :on-focus on-list-focus
         :on-press on-press-row
         :on-action on-row-action))
      (etaf-ncm--view-aside
       :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
       :kind 'lyrics :visible lyrics-visible
       :layout (etaf-ncm--read session :layout)
       :columns (etaf-ncm--read session :columns)
       :window-rows (etaf-ncm--read session :window-rows)
       :title track-title :artist track-artist :album selected-album :cover cover-file
       :projection lyric-panel :rows (etaf-ncm--read session :lyric-rows)
       :on-switch on-switch-aside)
      (etaf-ncm--view-aside
       :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
       :kind 'queue :visible queue-visible
       :layout (etaf-ncm--read session :layout)
       :columns (etaf-ncm--read session :columns)
       :window-rows (etaf-ncm--read session :window-rows)
       :projection queue-panel :rows (etaf-ncm--read session :queue-rows)
       :queue-keys queue-keys
       :queue-direction queue-direction
       :on-switch on-switch-aside
       :on-jump on-jump-queue)
    (etaf-ncm--view-pane-tabs
     :if (and (etaf-ncm--compact-layout-p session)
              (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout))))
     :pane-list pane-list
     :lyrics lyrics-visible
     :queue queue-visible
     :on-pane on-show-pane
     :on-aside on-show-aside)
    ;; The bar reserves five lines; the positioned host in flow and the
    ;; absolute panel inside is the retained publication address, so a control
    ;; toggle updates its Hosts without a view rebuild.
    (box :if (not (etaf-ncm-layout-widget-p (etaf-ncm--read session :layout)))
         :position 'relative :z-index 0 :width 'stretch
         :height (list 'lh etaf-ncm-layout-bar-rows)
         :flex-shrink 0
      (etaf-ncm--view-player
       :compact (etaf-ncm--compact-layout-p session)
       :title track-title :artist track-artist :vip track-vip :quality track-quality
       :cover cover-file
       :playing playing
       :elapsed position :duration track-duration
       :volume (etaf-ncm--ref session :volume-ref)
       :shuffle (etaf-ncm--ref session :shuffle-ref)
       :liked (etaf-ncm--ref session :liked-ref)
       :repeat (etaf-ncm--ref session :repeat-ref)
       :message (etaf-ncm--ref session :message)
       :lyrics lyrics-visible
       :queue-count queue-count
       :on-toggle on-toggle
       :on-next on-next
       :on-previous on-previous
       :on-stop on-stop
       :on-like on-like
       :on-add on-add
       :on-lyrics on-lyrics
       :on-queue on-queue
       :on-cover on-cover
       :on-volume on-volume
       :on-seek on-seek
       :on-shuffle on-shuffle
       :on-repeat on-repeat))
    ;; The full-page view of the playing song: one picture and one panel over
    ;; the whole window.  It paints every cell itself, so the player beneath
    ;; stays mounted and closing the page damages nothing but this layer.
    (box :if (etaf-ncm--active-value now-visible)
         :position 'absolute :left '(px 0) :top '(lh 0)
         :width '(% 100) :height '(% 100) :z-index 5
      (etaf-ncm--view-now
       :title track-title :artist track-artist :album selected-album
       :cover (etaf-value cover-file) :hero (etaf-value hero)
       :spectrum (etaf-ncm--ref session :spectrum)
       :accent (or (etaf-value hero-accent) (etaf-ncm-color :accent))
       :panel (etaf-ncm-color :bg)
       :playing playing
       :liked (etaf-ncm--ref session :liked-ref)
       :elapsed position :duration track-duration
       :projection now-lyric
       :geometry (etaf-value now-geometry)
       :sections (etaf-value now-sections)
       :on-back on-back :on-toggle on-toggle
       :on-next on-next :on-previous on-previous
       :on-like on-like :on-seek on-seek))))

(defun etaf-ncm-view (&optional model)
  "Return the player View for MODEL.
MODEL defaults to a new session, exactly as `etaf-ncm-open' creates one; pass a
session from `etaf-ncm-create' to embed the player in your own mount."
  (etaf-view (etaf-ncm-app :model (or model (etaf-ncm-create)))))

(defun etaf-ncm--list-highlights (app)
  "Return APP's (SELECTION-LINE . PLAYING-LINE) inside the visible page.
Lines count from zero; -1 keeps that bar clipped off the page."
  (let* ((slots (plist-get app :row-slots))
         (size (min (max 1 (etaf-ncm--render-rows app)) (length slots)))
         (selection (etaf-ncm--read app :selection))
         (played (plist-get (etaf-ncm--read app :status) :song-id))
         (playing -1))
    (dotimes (index size)
      (let ((value (etaf-value (aref slots index))))
        (when (and value played (equal (plist-get value :id) played))
          (setq playing index))))
    (cons (if (and (>= selection 0) (< selection size)) selection -1)
          playing)))

(defun etaf-ncm--apply-highlight-geometry (app host line)
  "Move APP's HOST bar to LINE through the retained geometry boundary.
One `:top' translation repaints only the damaged rows of the list plane."
  (when-let* ((buffer (plist-get app :buffer))
              ((buffer-live-p buffer))
              (runtime (etaf-runtime-for-buffer buffer))
              ((etaf-runtime-mounted-p runtime))
              ((etaf-runtime-host-node runtime host))
              ((numberp line)))
    (etaf-runtime-update-host-geometry runtime host :top (list 'lh line))))

(defun etaf-ncm--apply-list-highlights (app &optional lines)
  "Move APP's highlight bars to LINES, defaulting to the current page.
Each bar is one retained host geometry update: a `:top' translation that
never republishes the list plane."
  (let ((lines (or lines (plist-get app :highlight-lines))))
    (when lines
      (etaf-ncm--apply-highlight-geometry app 'ncm-list-selection (car lines))
      (etaf-ncm--apply-highlight-geometry app 'ncm-list-playing (cdr lines))
      (etaf-ncm--reveal-selection app))))

(defun etaf-ncm--schedule-list-highlights (app lines)
  "Move APP's highlight bars to LINES.
Line changes are the only reason to schedule: a slot write that leaves both
bars where they are must not publish geometry.  With animation targets, the
shared clock slides each bar from where it is, and the move stays outside the
reactive batch that reported the change; a model without targets (for example
a session driven headlessly) applies the geometry at once."
  (unless (equal lines (plist-get app :highlight-lines))
    (setf (plist-get app :highlight-lines) lines)
    (let ((targets (plist-get app :highlight-targets)))
      (if targets
          (etaf-batch
            (etaf-set-value (car targets) (car lines))
            (etaf-set-value (cdr targets) (cdr lines)))
        (etaf-ncm--apply-list-highlights app lines)))))

(defun etaf-ncm--fit-fringe (window)
  "Give WINDOW the right fringe its character cells do not cover.
The canvas paints whole cells, so a window whose width is not a multiple of the
cell leaves a strip no row reaches.  Ebox reads that strip as fringe: with a
right fringe it lays the tree out across the whole window, and without one it
keeps a cell back for the truncation glyph.  A fringe as wide as the remainder
therefore both covers the strip and lets the tree use the rest.

Measured from the window, not from the body: the body already leaves the current
fringe out, so using it feeds each result into the next and widens the fringe
until it eats a row of cells."
  (when (and window (window-live-p window)
             (plist-get (etaf-display-capabilities (window-frame window)) :graphic))
    (let* ((buffer (window-buffer window))
           (left (car (window-fringes window)))
           ;; The remainder is measured in the cells the canvas draws with, so
           ;; the fringe absorbs exactly the strip the text cannot fill.
           (cell (or (and (etaf-runtime-for-buffer buffer)
                          (plist-get (etaf-ncm--display-metrics buffer) :char-width))
                     (frame-char-width (window-frame window))))
           (width (- (window-pixel-width window) left))
           (rest (and (> cell 0) (mod width cell))))
      (when (and (integerp left) (integerp rest) (>= rest 0))
        (set-window-fringes window left rest nil t))
      ;; The fringe is page, not decoration: it continues the row beside it,
      ;; so it takes the page's own background instead of the theme's.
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
  "Open the NetEase Cloud Music player and return its buffer.
MODEL defaults to a session from `etaf-ncm-create', so the player opens on the
daily recommendation with the signed-in account, queue and playback status of
the backend.  A caller-provided MODEL keeps its library, queue and selection."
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
         ;; Ebox paints whole character cells, so a window body that is not
         ;; a whole number of cells keeps a sub-cell remainder at its edge;
         ;; the canvas background shows the palette there.  ETAF chooses the
         ;; display-safe viewport from the visible window, so the player
         ;; passes no geometry of its own.
         (buffer (etaf-app-open
                  etaf-ncm-buffer-name (etaf-ncm-view model)
                  :app 'etaf-ncm
                  :state model
                  :renderer etaf-ncm-renderer
                  ;; The mode line stays: it is where a reader looks for the
                  ;; buffer's name, and hiding it made the player feel like a
                  ;; separate application rather than a buffer in this session.
                  :mode-line t
                  :background (lambda () (plist-get (etaf-ncm--read model :theme) :ui-bg))
                  ;; Mount-time focus and highlight work reads the buffer.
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
