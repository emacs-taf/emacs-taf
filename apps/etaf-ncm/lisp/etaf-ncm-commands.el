;;; etaf-ncm-commands.el --- Interactive commands, keys and focus for etaf-ncm -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Buffer-local model lookup, View projections, interactive playback/navigation
;; commands, wheel handling, key tables, now-playing art/visualizer sync, and
;; focus management for `etaf-ncm'.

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

(declare-function etaf-ncm-doctor "etaf-ncm" ())
(declare-function etaf-ncm-open "etaf-ncm" (&optional model))


;;; ---------------------------------------------------------------------------
;;; Buffer state and wheel bindings
;;; ---------------------------------------------------------------------------

(defcustom etaf-ncm-buffer-name "*ETAF 网易云音乐*"
  "Buffer opened by `etaf-ncm-open'."
  :type 'string
  :group 'etaf-ncm)

(defvar etaf-ncm--model nil
  "Player model a key command acts on.
Key commands bind it to their session, so an embedded player shares the
buffer-free commands; other commands use the opened player's state.")

(defun etaf-ncm--current-model ()
  "Return the model of the current player buffer."
  (or etaf-ncm--model
      (etaf-app-state)
      (user-error "Current buffer is not an etaf-ncm player")))

;;; ---------------------------------------------------------------------------
;;; Model to View projections
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--view-status (model)
  "Return MODEL's playback status, or an empty status plist."
  (let ((status (or (etaf-ncm--read model :status)
                    (list :state 'idle :duration 0 :volume 0
                          :queue-pos 0 :queue-count 0 :shuffle nil :repeat nil))))
    (plist-put (copy-sequence status) :elapsed (etaf-ncm--clock model))))

(defun etaf-ncm--status-source (model key)
  "Return a retained projection of MODEL's status field KEY."
  (etaf-computed (lambda () (plist-get (etaf-ncm--read model :status) key))
                 :test #'equal :name (intern (format "ncm-status-%s" key))))

(defun etaf-ncm--lyric-panel (model &optional budget)
  "Return MODEL's lyric window as props for the lyrics View.
BUDGET is how many rows to show; it defaults to the aside panel's lyric rows,
so the full-page view can ask for its own taller window.
Each visible line is (SECONDS TEXT ORDINAL); the ordinal is its position in
the parsed lyric, so the View keeps one stable key per line even when a real
LRC repeats a timestamp."
  (let* ((lyric (etaf-ncm--read model :lyric))
         (lines (plist-get lyric :lines))
         (budget (or budget (etaf-ncm--read model :lyric-rows)))
         (trans (and (> budget 1) (plist-get lyric :trans)))
         (size (if trans (/ budget 2) budget))
         (elapsed (etaf-ncm--read model :position-ref))
         (index (and lines (etaf-ncm--lyric-index lines elapsed)))
         (window (and lines
                      (etaf-ncm--lyric-window lines index size)))
         (start (car window))
         (visible (cl-loop for line in (cdr window)
                           for ordinal from start
                           collect (list (car line) (cdr line) ordinal)))
         (cells (if visible
                    (cl-loop for line in visible
                             append (append (list (list :text (etaf-ncm--fold-joiners
                                                                 (nth 1 line))
                                                        :current (equal (car line) (car (nth index lines)))))
                                            (when-let* ((translation (cl-assoc (car line) trans :test #'=)))
                                              (list (list :text (etaf-ncm--fold-joiners
                                                                 (cdr translation))
                                                          :translation t)))))
                  (list (list :text (if (plist-get lyric :loading) "正在取歌词..." "这首歌没有歌词")))))
         ;; Pad the window to its full budget so a short lyric sits as one
         ;; centred block: a card, a short page and a tall page all paint the
         ;; same retained number of cells and never see the block pinned to the
         ;; top of its slot.
         (pad (if (> budget (length cells))
                  (truncate (/ (- budget (length cells)) 2))
                0)))
    (list :lines visible
          :cells (append (make-list pad (list :text "")) cells)
          :current (and lines (car (nth index lines)))
          :position (and index (1+ index))
          :total (and lines (length lines))
          :trans (delq nil (mapcar (lambda (line)
                                    (cl-assoc (car line) trans :test #'=)) visible))
          :loading (plist-get lyric :loading))))

(defun etaf-ncm--queue-panel (model)
  "Return MODEL's queue entries.
Every entry is published, up to the canvas limit: the panel is one scrolling
canvas, the way the library list is, so a gesture runs through the whole queue
in one continuous movement."
  (let* ((queue (etaf-ncm--read model :queue))
         (songs (etaf-ncm--list (plist-get queue :songs)))
         (size (max 1 (min (length songs) etaf-ncm-render-limit)))
         (pos (or (plist-get queue :pos) 0))
         (start 0))
    (list :count (or (plist-get queue :count) 0)
          :pos pos
          :entries (cl-loop for song in (seq-take songs size)
                            for index from start
                            collect (list :index (1+ index)
                                          :name (or (plist-get song :name) "")
                                          :right (etaf-ncm--format-duration
                                                  (plist-get song :ms))
                                          :current (= (1+ index) pos))))))

(defun etaf-ncm--search-text (model text)
  "Search TEXT in MODEL, reporting an empty keyword in the player line."
  (etaf-ncm--write model :query (or text ""))
  (if (string-empty-p (string-trim (or text "")))
      (etaf-ncm--write model :message "输入关键词后开始搜索")
    (condition-case error
        (etaf-ncm-search model text)
      (etaf-ncm-error (etaf-ncm--write model :message (error-message-string error))))))

;;; ---------------------------------------------------------------------------
;;; Commands
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--next-item ()
  "Move the library selection down."
  (etaf-ncm-move-selection (etaf-ncm--current-model) 1))

(defun etaf-ncm--previous-item ()
  "Move the library selection up."
  (etaf-ncm-move-selection (etaf-ncm--current-model) -1))

(defun etaf-ncm--queue-hit-p (xy columns rows layout pane aside)
  "Return non-nil when text-cell position XY hits the visible queue panel.
COLUMNS and ROWS describe the event window; LAYOUT, PANE and ASIDE describe
the player.  This geometry is independent of point and the selected window."
  (and (eq aside 'queue)
       (or (eq layout 'wide) (eq pane 'aside))
       (consp xy) (numberp (car xy)) (numberp (cdr xy))
       (<= (pcase layout
             ('wide (max 0 (- columns etaf-ncm-layout-aside-columns)))
             ('medium etaf-ncm-layout-rail-columns)
             (_ 0))
           (car xy))
       (< (car xy) columns)
       (<= 0 (cdr xy))
       (< (cdr xy) (etaf-ncm-layout-aside-rows layout rows))))

(defun etaf-ncm--wheel (event delta)
  "Scroll the pane under EVENT by DELTA rows.
Both panes are scrolling canvases, so a gesture goes through the same ETAF
scroll the renderer uses and stays continuous instead of turning each tick into
a page move."
  (let* ((position (event-start event))
         (window (posn-window position)))
    (when (window-live-p window)
      (with-current-buffer (window-buffer window)
        (let* ((model (etaf-ncm--current-model))
               (pixels (posn-x-y position))
               (xy (and (consp pixels)
                        (cons (/ (float (car pixels)) (window-font-width window))
                              (/ (float (cdr pixels)) (window-font-height window)))))
               (queue-p (and (null (posn-area position))
                             (etaf-ncm--queue-hit-p
                              xy (window-body-width window) (window-body-height window)
                              (etaf-ncm--read model :layout) (etaf-ncm--read model :pane)
                              (etaf-ncm--read model :aside)))))
          (cond
           (queue-p
            ;; One canvas, so a gesture moves it continuously with its
            ;; momentum, exactly as the library list does.  Moving a window of
            ;; rows a step at a time is what felt stiff.
            (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                        ((etaf-runtime-mounted-p runtime))
                        ((etaf-runtime-host-node runtime 'ncm-queue-scroll)))
              (etaf-scroll-by runtime 'ncm-queue-scroll delta)))
           ((etaf-ncm--list-shown-p model)
            (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                        ((etaf-runtime-mounted-p runtime))
                        ((etaf-runtime-host-node runtime 'ncm-list-scroll)))
              (etaf-scroll-by runtime 'ncm-list-scroll delta)))))))))

(defun etaf-ncm--first-item ()
  "Select the first row of the library."
  (etaf-ncm-move-selection (etaf-ncm--current-model)
                           (- (plist-get (etaf-ncm-state (etaf-ncm--current-model)) :selection))))

(defun etaf-ncm--last-item ()
  "Select the last row of the library."
  (let* ((app (etaf-ncm--current-model))
         (state (etaf-ncm-state app)))
    (etaf-ncm-move-selection app (- (1- (or (plist-get state :rows-total) 1))
                                    (plist-get state :selection)))))

(defun etaf-ncm--next-page ()
  "Select one page further down the library."
  (let* ((app (etaf-ncm--current-model))
         (state (etaf-ncm-state app)))
    (etaf-ncm-move-selection app (or (plist-get state :page-size) 10))))

(defun etaf-ncm--previous-page ()
  "Select one page further up the library."
  (let* ((app (etaf-ncm--current-model))
         (state (etaf-ncm-state app)))
    (etaf-ncm-move-selection app (- (or (plist-get state :page-size) 10)))))

(defun etaf-ncm--activate ()
  "Play or open the selected library row."
  (etaf-ncm-activate-selection (etaf-ncm--current-model)))

(defun etaf-ncm--toggle-playback ()
  "Pause or resume the current song."
  (etaf-ncm-toggle-playback (etaf-ncm--current-model)))

(defun etaf-ncm--next-track ()
  "Play the next track in the queue."
  (etaf-ncm-next-track (etaf-ncm--current-model)))

(defun etaf-ncm--previous-track ()
  "Play the previous track in the queue."
  (etaf-ncm-previous-track (etaf-ncm--current-model)))

(defun etaf-ncm--add-to-queue ()
  "Append the selected song to the queue."
  (let ((model (etaf-ncm--current-model)))
    (condition-case error
        (etaf-ncm-add-to-queue model (etaf-ncm--selected-row model))
      (etaf-ncm-error (etaf-ncm--write model :message (error-message-string error))))))

(defun etaf-ncm--download ()
  "Download the selected library row into the local library."
  (etaf-ncm-download-selection (etaf-ncm--current-model)))

(defun etaf-ncm-open-cover ()
  "Open the current track's album art in the system image viewer.
A terminal cannot show the original pixels inside the buffer, so this opens
the cached artwork at full size."
  (let* ((model (etaf-ncm--current-model))
         (file (etaf-ncm--read model :cover-file)))
    (unless (and (stringp file) (file-readable-p file))
      (user-error "当前歌曲没有可读取的封面"))
    (call-process (if (eq system-type 'darwin) "open" "xdg-open") nil 0 nil file)))

(defun etaf-ncm--search ()
  "Ask for a keyword and search it."
  (etaf-ncm--search-text (etaf-ncm--current-model)
                         (read-string "搜索歌曲、歌手、歌单或专辑：")))

(defun etaf-ncm-login (&optional app)
  "Sign in to the backend with a phone number and an SMS verification code.
APP defaults to the mounted player or the one in the current buffer.  The
phone number is read in the minibuffer, with the number the backend remembers
as the default; once the backend reports the code went out, the minibuffer
asks for it.  On success the backend stores the cookie and the player reloads
its account and libraries."
  (interactive)
  (let* ((app (or app
                  etaf-ncm--model
                  (etaf-app-state etaf-ncm-buffer-name)
                  (user-error "没有打开的网易云音乐播放器")))
         (stored (etaf-ncm--stored-phone (etaf-ncm--client app)))
         (phone (string-trim
                 (read-string (if stored
                                  (format "手机号（回车用上次 %s）：" stored)
                                "手机号：")
                              nil nil stored))))
    (when (string-empty-p phone)
      (user-error "需要手机号"))
    (etaf-ncm--login-send
     app phone
     (lambda (result)
       (when (eq (car result) :ok)
         (condition-case nil
             (let ((code (string-trim (read-string "短信验证码（收到后输入）："))))
               (if (string-empty-p code)
                   (etaf-ncm--note app "没有输入验证码，登录未完成；再按 L 重来")
                 (etaf-ncm--login-finish app phone code nil)))
           (quit (etaf-ncm--note app "登录已取消（验证码没输入）"))))))))

(defun etaf-ncm--refresh ()
  "Reload the library, playback status, queue and account."
  (etaf-ncm-refresh (etaf-ncm--current-model)))

(defun etaf-ncm--sync-now-art (app cover columns rows panel metrics mode)
  "Publish APP's page backdrop and spectrum colour for COVER.
COLUMNS and ROWS size the page in cells and METRICS give the cell in pixels, so
the picture is built at the size the page will draw it.  PANEL is the colour it
fades into; a cover that cannot be turned into a picture leaves the page on the
plain cover.  The picture is built in the background and published when it
lands, so a resize never waits for ffmpeg."
  (let* ((char-width (or (plist-get metrics :char-width) (frame-char-width)))
         (line-height (or (plist-get metrics :line-height) (frame-char-height)))
         ;; The picture is sized from the same parts the page draws, so it has to
         ;; know whether the bars take rows; otherwise the bands disagree by the
         ;; height of the spectrum.
         ;; The picture is sized from the same parts the page draws, so it needs
         ;; the same two answers the page has: whether there are bars, and
         ;; whether the song has a lyric at all.
         (geometry (etaf-ncm-now-geometry columns rows char-width line-height mode
                                          (etaf-ncm--read app :spectrum)
                                          (length (etaf-ncm--read app :lyric))))
         (direction (plist-get geometry :fade))
         (window (and (plist-get app :buffer)
                      (get-buffer-window (plist-get app :buffer) t)))
         (frame (if window (window-frame window) (selected-frame)))
         (scale (max 1 (round (frame-scale-factor frame))))
         ;; A huge window is expensive to blur and the extra pixels are not
         ;; visible through the blur, so the picture stops growing there.
         (scale (if (> (* (or columns 0) char-width scale) 2400) 1 scale))
         ;; An empty rectangle means "centre the cover on the whole picture".
         ;; The poster on a small window asks for that: its text block floats
         ;; over the middle, so the artwork belongs behind it and not in a
         ;; corner, which is where a rectangle of zero cells put it.
         (area (let ((width (* (plist-get geometry :art-columns) char-width))
                     (height (* (plist-get geometry :art-rows) line-height)))
                 (and (> width 0) (> height 0)
                      (list (* (plist-get geometry :art-left) char-width)
                            (* (plist-get geometry :art-top) line-height)
                            width height))))
         (expected-key (plist-get app :now-art-key))
         (hero (and cover (> (or columns 0) 0) (> (or rows 0) 0)
                    (etaf-ncm-hero-file
                     cover
                     (* (plist-get geometry :hero-columns) char-width)
                     (* (plist-get geometry :hero-rows) line-height)
                     panel direction area scale
                     (lambda (rendered)
                       (when (and rendered
                                  (equal expected-key (plist-get app :now-art-key)))
                         (etaf-ncm--write app :hero rendered)))))))
    ;; Show cached backdrop or unblurred cover immediately while async blur runs.
    (when hero (etaf-ncm--write app :hero hero))
    (if (not cover)
        (etaf-ncm--write app :hero-accent nil)
      (let ((accent
             (etaf-ncm-hero-accent
              cover
              (lambda (hex)
                (when (equal cover (etaf-ncm--read app :cover-file))
                  (etaf-ncm--write app :hero-accent hex))))))
        (when accent
          (etaf-ncm--write app :hero-accent accent))))))

(defun etaf-ncm--ensure-now-art (app)
  "Build APP's page backdrop for the page's current cell geometry.
Rebuilds whenever geometry, layout mode, theme panel colour or cover changes."
  (let* ((columns (or (etaf-ncm--read app :columns) 0))
         (rows (or (etaf-ncm--read app :window-rows) 0))
         (mode (etaf-ncm--read app :now-mode))
         (cover (etaf-ncm--read app :cover-file))
         (panel (plist-get (etaf-ncm--read app :theme) :ui-bg))
         (metrics (etaf-ncm--display-metrics (plist-get app :buffer)))
         ;; The cell is part of the key: a window that keeps its column count but
         ;; changes its pixel size (a font change, a scroll bar appearing) would
         ;; otherwise keep a picture built for the old shape.  It is a whole
         ;; number of pixels per cell, so an unchanged window keeps it stable.
         (key (list columns rows
                    (plist-get metrics :char-width)
                    (plist-get metrics :line-height)
                    mode panel cover)))
    (unless (equal key (plist-get app :now-art-key))
      (setf (plist-get app :now-art-key) key)
      (etaf-ncm--sync-now-art app cover columns rows panel metrics mode))))

(defun etaf-ncm--visual-tick (app)
  "Advance APP's page spectrum from the audio the player is decoding.
The meter follows the source mpv reports, so the bars move with the music; a
paused player, a missing ffmpeg or an ended track leaves them at silence and
the page keeps rendering."
  (when (eq (etaf-ncm--read app :screen) 'now)
    (let* ((status (etaf-ncm--read app :status))
           (source (plist-get status :source))
           ;; The track, not its URL, is the cache key: the URL carries a fresh
           ;; signed query on every request, so the same song would never hit the
           ;; copy the meter already decoded for it.
           (key (let ((title (plist-get status :title))
                      (artist (plist-get status :artist)))
                  (and (stringp title) (not (string-empty-p title))
                       (format "%s\t%s\t%s"
                               title (or artist "")
                               (or (plist-get status :album) ""))))))
      (if (etaf-ncm--playing-p app)
          (progn
            (when key (etaf-ncm-meter--ensure-cache source key))
            (etaf-ncm-meter-start source (etaf-ncm--clock app) key))
        (etaf-ncm-meter-stop))
      ;; The levels travel to the page, not a string: the page decides how many
      ;; bars fit the band it has.
      (etaf-ncm--write app :spectrum
                       (append (etaf-ncm-meter-levels etaf-ncm-now-bars) nil)))))

(defun etaf-ncm--start-visual (app)
  "Start APP's page frames: twelve spectrum samples a second."
  (unless (plist-get app :visual-timer)
    (setf (plist-get app :visual-timer)
          (run-with-timer 0 (/ 1.0 12)
                          (lambda () (etaf-ncm--visual-tick app))))))

(defun etaf-ncm--stop-visual (app)
  "Stop APP's page frames and the decoder behind them."
  (when-let* ((timer (plist-get app :visual-timer)))
    (cancel-timer timer)
    (setf (plist-get app :visual-timer) nil))
  (etaf-ncm-meter-stop))

(defun etaf-ncm--toggle-now ()
  "Open the playing page, or leave it when it is already open.
The same key does both, so a small window that hides the back control still
has a way out."
  (let ((model (etaf-ncm--current-model)))
    (if (eq (etaf-ncm--read model :screen) 'now)
        (etaf-ncm--write model :screen 'library)
      (etaf-ncm--write model :screen 'now))))

(defun etaf-ncm--toggle-now-mode ()
  "Switch the full-page view between the one-picture and the split design."
  (let* ((model (etaf-ncm--current-model))
         (mode (etaf-ncm--read model :now-mode)))
    ;; From `auto', the first press shows the other design than the one on
    ;; screen, so one key always changes what the page looks like.
    (etaf-ncm--write model :now-mode
                     (cond ((eq mode 'split) 'immersive)
                           ((eq mode 'immersive) 'split)
                           (t (if (< (or (etaf-ncm--read model :columns) 0) 96)
                                  'split 'immersive))))))

(defun etaf-ncm--toggle-aside ()
  "Switch the side panel between the lyrics and the queue."
  (etaf-ncm-toggle-aside (etaf-ncm--current-model)))

(defun etaf-ncm--toggle-pane ()
  "Show the library list or the lyrics and queue panel.
In a wide layout, which shows both, this keeps the library list focused."
  (let* ((model (etaf-ncm--current-model))
         (showing (eq (etaf-ncm--read model :pane) 'aside)))
    (etaf-ncm-show-pane model (if showing 'list 'aside))))

(defun etaf-ncm--toggle-repeat ()
  "Turn list repeat (列表循环) on or off."
  (let* ((model (etaf-ncm--current-model))
         (on (not (plist-get (etaf-ncm--view-status model) :repeat))))
    (etaf-ncm-set-repeat model on)))

(defun etaf-ncm--toggle-shuffle ()
  "Turn shuffle mode on or off."
  (let* ((model (etaf-ncm--current-model))
         (on (not (plist-get (etaf-ncm--view-status model) :shuffle))))
    (etaf-ncm-set-shuffle model on)))

(defun etaf-ncm--like ()
  "Add the current song to the liked songs."
  (etaf-ncm-like (etaf-ncm--current-model)))

(defun etaf-ncm--unlike ()
  "Remove the current song from the liked songs."
  (etaf-ncm-like (etaf-ncm--current-model) t))

(defun etaf-ncm--volume-up ()
  "Raise the volume by ten."
  (let* ((model (etaf-ncm--current-model))
         (volume (or (etaf-ncm--flag-value model :volume) 0)))
    (etaf-ncm-set-volume model (min 100 (+ volume 10)))))

(defun etaf-ncm--volume-down ()
  "Lower the volume by ten."
  (let* ((model (etaf-ncm--current-model))
         (volume (or (etaf-ncm--flag-value model :volume) 0)))
    (etaf-ncm-set-volume model (max 0 (- volume 10)))))

(defun etaf-ncm--seek-back ()
  "Seek ten seconds backwards."
  (etaf-ncm-seek (etaf-ncm--current-model) -10))

(defun etaf-ncm--seek-forward ()
  "Seek ten seconds forwards."
  (etaf-ncm-seek (etaf-ncm--current-model) 10))

(defun etaf-ncm--toggle-theme ()
  "Switch the player between the dark and light palette.
The mode cell is the player's one appearance state: `T' writes the same cell
`etaf-ncm--theme-mode' that a panel's title bar writes, so whichever one
switches, the player and the panel around it repaint together."
  (let* ((model (etaf-ncm--current-model))
         (mode (if (eq (etaf-ncm--effective-mode) 'dark) 'light 'dark)))
    (etaf-set-app-theme 'etaf-ncm mode)
    (etaf-set-value etaf-ncm--theme-mode mode)
    (etaf-ncm--write model :theme (etaf-ncm-theme-defaults mode))
    (etaf-ncm--write model :message
                     (format "外观：%s" (if (eq mode 'dark)
                                           "深色"
                                         "浅色")))))

(defun etaf-ncm--key-command (session command)
  "Return COMMAND as a key command acting on SESSION.
Binding the session lets an embedded player share the buffer-free commands."
  (lambda ()
    (interactive)
    (let ((etaf-ncm--model session))
      (if (commandp command)
          (call-interactively command)
        (funcall command)))))

(defun etaf-ncm--keys (session)
  "Return the player-wide `:keys' of SESSION's root.
Arrows, RET and Tab stay with the focused region, so a focus group, a range
or the library list keeps them; `?' opens the read-only ETAF key help."
  (append
   (mapcar
    (lambda (entry)
      (list (car entry) (etaf-ncm--key-command session (nth 1 entry)) (nth 2 entry)))
    '(("SPC" etaf-ncm--toggle-playback "播放 / 暂停")
      ("n" etaf-ncm--next-track "下一首")
      ("p" etaf-ncm--previous-track "上一首")
      ("a" etaf-ncm--add-to-queue "选中歌曲加入队列")
      ("d" etaf-ncm--download "下载选中歌曲")
      ("s" etaf-ncm--search "搜索")
      (:search etaf-ncm--search "搜索")
      (:refresh etaf-ncm--refresh "刷新")
      ("i" etaf-ncm--toggle-aside "切换歌词 / 队列")
      ("o" etaf-ncm--toggle-now "播放页：进入 / 返回")
      ("v" etaf-ncm--toggle-pane "切换列表 / 面板")
      ("m" etaf-ncm--toggle-now-mode "播放页：沉浸 / 分栏")
      ("R" etaf-ncm--toggle-repeat "列表循环")
      ("z" etaf-ncm--toggle-shuffle "随机播放")
      ("c" etaf-ncm-open-cover "在系统查看器打开封面")
      ("f" etaf-ncm--like "喜欢")
      ("F" etaf-ncm--unlike "取消喜欢")
      ("+" etaf-ncm--volume-up "音量 +10")
      ("=" etaf-ncm--volume-up "音量 +10")
      ("-" etaf-ncm--volume-down "音量 -10")
      ("," etaf-ncm--seek-back "快退 10 秒")
      ("." etaf-ncm--seek-forward "快进 10 秒")
      ("L" etaf-ncm-login "短信登录")
      (:theme etaf-ncm--toggle-theme "切换深浅色")
      (:close etaf-ncm-close "关闭窗口（音乐继续）")
      ("Q" etaf-ncm-quit "退出客户端（停止音乐）")))
   ;; The wheel scrolls the pane under the pointer: the queue moves its
   ;; window, the library moves its scrolling canvas.
   ;; Digits 1-9 are dynamically reused per active region (`w' sidebar, `t'
   ;; track list with Layer 3 item actions, `r' queue/lyrics, `b' player bar).
   (mapcar (lambda (entry)
             (let ((direction (cdr entry)))
               (list (car entry)
                     (lambda (event)
                       (interactive "e")
                       (let ((etaf-ncm--model session))
                         (etaf-ncm--wheel event
                                          (* direction etaf-ncm-wheel-rows)))))))
           '(("<wheel-up>" . -1) ("<wheel-down>" . 1)))))

(defun etaf-ncm--palette-provider (runtime)
  "Contribute secondary NetEase Cloud Music actions to `etaf-palette'."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((buf (etaf-runtime-buffer runtime))
           (session (and (buffer-live-p buf)
                         (with-current-buffer buf
                           (or (etaf-app-state)
                               (and (boundp 'etaf-ncm--buffer-model)
                                    etaf-ncm--buffer-model))))))
      (when session
        (list
         (list "在系统查看器打开封面" "music" (etaf-ncm--key-command session #'etaf-ncm-open-cover))
         (list "列表循环切换" "music" (etaf-ncm--key-command session #'etaf-ncm--toggle-repeat))
         (list "随机播放切换" "music" (etaf-ncm--key-command session #'etaf-ncm--toggle-shuffle))
         (list "短信登录" "music" (etaf-ncm--key-command session #'etaf-ncm-login))
         (list "退出客户端（停止音乐）" "music" (etaf-ncm--key-command session #'etaf-ncm-quit)))))))

(add-to-list 'etaf-palette-providers #'etaf-ncm--palette-provider)

(defun etaf-ncm--list-keys (session)
  "Return the library list's `:keys' for SESSION.
The list is one focus stop whose directions move the selection through its
`:on-direction' handler, not the focus."
  (mapcar
   (lambda (entry)
     (list (car entry) (etaf-ncm--key-command session (nth 1 entry)) (nth 2 entry)))
   '(("C-n" etaf-ncm--next-item nil)
     ("C-p" etaf-ncm--previous-item nil)
     ("<home>" etaf-ncm--first-item "第一行")
     ("<end>" etaf-ncm--last-item "最后一行")
     ("<next>" etaf-ncm--next-page "下一页")
     ("<prior>" etaf-ncm--previous-page "上一页")
     ("RET" etaf-ncm--activate "播放选中行"))))

(defun etaf-ncm--queue-step (session delta)
  "Move queue focus by DELTA cells in SESSION, scrolling past the pool edge."
  (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
         (ref (etaf-focused-host-ref runtime))
         (name (and (symbolp ref) (symbol-name ref)))
         (index (and name (string-prefix-p "ncm-queue-cell-" name)
                     (string-to-number (substring name 15))))
         (visible (length (plist-get (etaf-ncm--queue-panel session) :entries)))
         (target (and index (+ index delta))))
    (cond ((null index) (etaf-focus-within runtime 'ncm-queue))
          ((and (>= target 0) (< target visible))
           (etaf-focus runtime (intern (format "ncm-queue-cell-%d" target))))
          (t (etaf-ncm--scroll-queue session delta)))))

(defun etaf-ncm--queue-keys (session)
  "Return the queue group's `:keys' for SESSION.
The queue is one focus group whose directions move the selection through its
`:on-direction' handler."
  (let ((page (lambda (sign)
                (lambda ()
                  (interactive)
                  (etaf-ncm--scroll-queue
                   session (* sign (max 1 (etaf-ncm--read session :queue-rows))))))))
    (list (list "C-n" (lambda () (interactive) (etaf-ncm--queue-step session 1)))
          (list "C-p" (lambda () (interactive) (etaf-ncm--queue-step session -1)))
          (list "<next>" (funcall page 1) "队列下一页")
          (list "<prior>" (funcall page -1) "队列上一页"))))

(defun etaf-ncm--nonempty-bounds (runtime host-ref)
  "Return HOST-REF's painted `(START . END)' bounds when non-empty."
  (when-let* ((bounds (and host-ref (etaf-host-ref-bounds runtime host-ref))))
    (and (< (car bounds) (cdr bounds)) bounds)))

(defun etaf-ncm--reveal-selection (session)
  "Put point on SESSION's selection bar and scroll its canvas to it.
The list is one focus stop, so the cursor follows the selection bar; the
scrolling canvas follows the active slot so arrow keys never go off-screen."
  (when-let* ((buffer (plist-get session :buffer)) ((buffer-live-p buffer))
              (runtime (etaf-runtime-for-buffer buffer))
              ((etaf-runtime-mounted-p runtime)))
    (let* ((selection (or (etaf-ncm--read session :selection) 0))
           (slot-start (or (etaf-ncm--read session :slot-start) 0))
           (slot-offset (- selection slot-start))
           (slots-len (length (plist-get session :row-slots)))
           (row-ref (and (>= slot-offset 0) (< slot-offset slots-len)
                         (intern (format "ncm-row-%d" slot-offset)))))
      (when (and row-ref (etaf-runtime-host-node runtime row-ref))
        (etaf-scroll-into-view runtime row-ref))
      (when-let* ((bounds (or (etaf-ncm--nonempty-bounds runtime 'ncm-list-selection)
                              (etaf-ncm--nonempty-bounds runtime row-ref)
                              (etaf-ncm--nonempty-bounds runtime 'ncm-list))))
        (when (eq (etaf-focused-host-ref runtime) 'ncm-list)
          (with-current-buffer buffer
            (goto-char (car bounds))
            (dolist (window (get-buffer-window-list buffer nil t))
              (set-window-point window (car bounds)))))))))

(defun etaf-ncm--try-focus (runtime host-ref &optional within)
  "Focus HOST-REF (or inside it when WITHIN) in mounted RUNTIME; return non-nil."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (etaf-runtime-host-node runtime host-ref))
    (condition-case nil
        (progn
          (if within
              (etaf-focus-within runtime host-ref)
            (etaf-focus runtime host-ref))
          t)
      ((etaf-event-error etaf-runtime-error user-error) nil))))

(defun etaf-ncm--settle-focus (session)
  "Keep keyboard focus inside a visible region of SESSION.
Hiding a pane clears the focus inside it; the shown pane then receives it:
inside a card the library list or the card's pane switch, otherwise the
library list, else the queue at its playing entry, else the lyric tabs."
  (when-let* ((buffer (plist-get session :buffer))
              ((buffer-live-p buffer))
              (runtime (etaf-runtime-for-buffer buffer))
              ((etaf-runtime-mounted-p runtime)))
    (with-current-buffer buffer
      (unless (etaf-focused-host-ref runtime)
        (cond ((etaf-ncm-layout-widget-p (etaf-ncm--read session :layout))
               (cond ((etaf-ncm--list-shown-p session)
                      (etaf-ncm--try-focus runtime 'ncm-list))
                     ;; A tile has no switch row; its play control is the
                     ;; nearest stop, and it keeps point off the buffer end
                     ;; where a stray cursor would paint under the transport.
                     ((etaf-ncm--try-focus runtime 'ncm-card-tabs t))
                     (t (etaf-ncm--try-focus runtime 'ncm-play))))
              ((and (etaf-ncm--aside-shown-p session)
                    (or (eq (etaf-ncm--read session :pane) 'aside)
                        (not (etaf-ncm--list-shown-p session))))
               (etaf-ncm--try-focus
                runtime (if (eq (etaf-ncm--read session :aside) 'queue)
                            'ncm-aside-queue
                          'ncm-aside-lyrics)
                t))
              ((etaf-ncm--list-shown-p session)
               (etaf-ncm--try-focus runtime 'ncm-list)))))))

;;; ---------------------------------------------------------------------------

(defun etaf-ncm--safe-ensure-now-art (session)
  "Sync now-playing artwork for SESSION, logging any external helper error."
  (condition-case err
      (etaf-ncm--ensure-now-art session)
    (error
     (display-warning 'etaf-ncm
                      (format "Now-playing artwork sync failed: %s"
                              (error-message-string err))
                      :debug))))

(defun etaf-ncm-close ()
  "Unmount the player and kill its buffer."
  (interactive)
  (when (etaf-app-state etaf-ncm-buffer-name)
    (etaf-app-close etaf-ncm-buffer-name)))

(defun etaf-ncm-quit ()
  "Quit the backend player and close the client.
Unlike `etaf-ncm-close', which only closes the window and lets the backend
keep playing, quitting ends playback and exits the backend `mpv' process
before the buffer is killed, so a later `etaf-ncm-open' starts cleanly.
Works even after `etaf-ncm-close' when this Emacs owns the player.
The backend keeps its queue files, so `back' can still bring the queue
back."
  (interactive)
  (let* ((model (or etaf-ncm--model (etaf-app-state etaf-ncm-buffer-name)))
         (client (or (and model (etaf-ncm--client model))
                     etaf-ncm--player-owner)))
    (setq etaf-ncm--player-owner nil)
    (when client
      (etaf-ncm-cancel client)
      (etaf-ncm--stop-synchronously client)))
  (etaf-ncm-close))

;; The backend player is an external mpv process: exiting Emacs must not
;; leave it playing.  The hook only stops a player this Emacs started (see
;; `etaf-ncm--player-owner'), so playback the CLI started keeps running.
(add-hook 'kill-emacs-hook #'etaf-ncm--stop-player-on-exit)

(provide 'etaf-ncm-commands)
;;; etaf-ncm-commands.el ends here
