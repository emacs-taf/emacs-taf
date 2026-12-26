;;; etaf-ncm-state.el --- Session state, artwork cache, viewport and slots -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Core reactive primitives, backend RPC helper, cover-art dimension cache,
;; formatting helpers, and viewport/slot management for `etaf-ncm'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'image)
(require 'etaf)
(require 'etaf-ncm-cache)
(require 'etaf-ncm-service)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-layout)

(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function etaf-ncm-meter-live-p "etaf-ncm-meter" ())
(declare-function etaf-ncm-meter-levels "etaf-ncm-meter" (columns))

(defconst etaf-ncm-sections
  '((推荐
     (:daily "每日推荐" star)
     (:fm "私人 FM" radio)
     (:liked "我喜欢的音乐" heart))
    (我的音乐
     (:playlists "我的歌单" list)
     (:albums "收藏专辑" disc)
     (:artists "收藏歌手" account))
    (发现
     (:charts "排行榜" chart)
     (:podcasts "播客" mic)
     (:recent "最近播放" clock)))
  "Sidebar groups shown by the player.
Each group is (GROUP-NAME (SECTION LABEL ICON) ...); SECTION keys are accepted
by `etaf-ncm-locate', and ICON names an entry of the shared SVG icon set.")

(defconst etaf-ncm--section-subtitles
  '((:daily . "根据你的口味生成，每天更新")
    (:fm . "没听过的歌，一直放下去")
    (:liked . "你点过红心的歌")
    (:playlists . "收藏和自己建的歌单")
    (:albums . "收藏过的专辑")
    (:artists . "关注的歌手")
    (:charts . "飙升榜、新歌榜和各类榜单")
    (:podcasts . "订阅的播客节目")
    (:recent . "最近一周听过什么"))
  "One-line explanation shown under each library title.")

(defcustom etaf-ncm-page-size 24
  "Library rows shown at once.
`etaf-ncm-open' replaces this with the number that fits the window, so the
player fills the frame it is given; the default only applies to a headless
model created by `etaf-ncm-create'."
  :type 'integer
  :group 'etaf-ncm)

(defcustom etaf-ncm-render-limit 1000
  "Rows the library list keeps in its scrolling canvas.
The list scrolls natively, so every rendered row is laid out once: a few
hundred rows mount in a fraction of a second and scrolling stays flat, while
the cap keeps a pathological library from building an unbounded canvas."
  :type 'integer
  :group 'etaf-ncm)

(defcustom etaf-ncm-wheel-rows 3
  "Library and queue rows one wheel tick scrolls.
The canvas scrolls `ebox-scroll-step' lines per tick, so a player that moved
one row would feel stuck beside every other ETAF surface; three rows also keep
a small card page from needing one notch per song."
  :type 'integer
  :group 'etaf-ncm)

(defcustom etaf-ncm-fetch-limit 100
  "Lower bound on rows requested from the backend for one library load.
The request also respects `etaf-ncm-list-limit' and three visible pages."
  :type 'integer
  :group 'etaf-ncm)

(defcustom etaf-ncm-list-limit 1000
  "Rows requested from the backend for a library load.
The request uses at least `etaf-ncm-fetch-limit' and three visible pages.
When the backend reports more rows than it returns, the footer shows both the
loaded count and the total; navigation covers the loaded rows."
  :type 'integer
  :group 'etaf-ncm)

(defcustom etaf-ncm-status-interval 1.0
  "Seconds between playback ticks while a song is playing.
Each tick advances the local clock for a smooth progress bar and asks the
backend for playback truth; requests never overlap."
  :type 'number
  :group 'etaf-ncm)

(defcustom etaf-ncm-idle-poll-interval 15
  "Seconds between playback checks while nothing is playing."
  :type 'number
  :group 'etaf-ncm)

(defcustom etaf-ncm-library-refresh-interval 300
  "Seconds after which a cached library list is refreshed in the background.
A cached list is shown immediately when a library is opened, then refreshed;
the cache is a display shortcut, never the source of truth."
  :type 'number
  :group 'etaf-ncm)

(defcustom etaf-ncm-prefetch-libraries t
  "Whether a mounted player warms the library cache in the background.
One not-yet-cached sidebar list is loaded at a time while the player is idle,
so opening a library rarely waits for the network."
  :type 'boolean
  :group 'etaf-ncm)


;;; ---------------------------------------------------------------------------
;;; Reactive access and RPC
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--ref (model key)
  "Return MODEL's reactive source named KEY."
  (plist-get model key))

(defun etaf-ncm--read (model key)
  "Return MODEL's current value for KEY, tracked while rendering."
  (etaf-value (etaf-ncm--ref model key)))

(defun etaf-ncm--write (model key value)
  "Publish VALUE as MODEL's new value for KEY; return VALUE.
A write that would not change the reading is skipped: the player re-renders on
every write, and a status tick that repeats the previous reading (an idle
poll, a reply that matches the local clock) would otherwise repaint the whole
view for nothing."
  (let ((ref (etaf-ncm--ref model key)))
    (unless (equal (etaf-value ref) value)
      (etaf-set-value ref value))
    value))

(defconst etaf-ncm--flag-slots
  '((:state . :state-ref) (:liked . :liked-ref)
    (:shuffle . :shuffle-ref) (:repeat . :repeat-ref) (:volume . :volume-ref))
  "Status fields displayed through their own retained reactive sources.")

(defun etaf-ncm--flag-value (app key)
  "Return APP's displayed flag KEY from its retained source.
Every status reply syncs the source, so it is the current reading, including
an optimistic change the backend has not confirmed yet."
  (etaf-value (etaf-ncm--ref app (cdr (assq key etaf-ncm--flag-slots)))))

(defun etaf-ncm--sync-flags (app status &optional protected)
  "Publish STATUS's display flags to APP's retained reactive sources.
PROTECTED names status fields whose optimistic display must survive a reply
that left the backend before the user's last command."
  (dolist (pair etaf-ncm--flag-slots)
    (when (and (plist-member status (car pair))
               (not (memq (car pair) protected)))
      (etaf-ncm--write app (cdr pair) (plist-get status (car pair))))))

(defun etaf-ncm--clock (app)
  "Return APP's displayed playback position in seconds."
  (or (plist-get app :clock) 0))


(defun etaf-ncm--sync-activity (app)
  "Publish APP's current playback state to the ETAF Live Activity protocol."
  (let* ((status (etaf-ncm--read app :status))
         (state (etaf-ncm--flag-value app :state))
         (title (string-trim (or (plist-get status :title) "")))
         (artist (string-trim (or (plist-get status :artist) "")))
         (elapsed (max 0 (floor (or (etaf-ncm--clock app) 0))))
         (duration (max 0 (floor (or (plist-get status :duration) 0))))
         (liked (and (etaf-ncm--flag-value app :liked) t)))
    (if (or (null status)
            (string-empty-p title)
            (memq state '(nil idle stopped)))
        (when (etaf-activity-get 'etaf-ncm)
          (etaf-activity-remove 'etaf-ncm))
      (let* ((playing-p (eq state 'playing))
             (lyric-lines (plist-get (etaf-ncm--read app :lyric) :lines))
             (lyric-line (when lyric-lines
                           (let ((raw (cdr (nth (etaf-ncm--lyric-index lyric-lines elapsed)
                                                lyric-lines))))
                             (and (stringp raw) (string-trim raw)))))
             (sub-parts (delq nil
                              (list (unless (string-empty-p artist) artist)
                                    (unless (or (null lyric-line) (string-empty-p lyric-line))
                                      lyric-line))))
             (subtitle (mapconcat #'identity sub-parts " · "))
             (meter-fn (when (and playing-p (fboundp 'etaf-ncm-meter-levels))
                         (lambda (bars)
                           (when (and (fboundp 'etaf-ncm-meter-live-p)
                                      (etaf-ncm-meter-live-p))
                             (append (etaf-ncm-meter-levels bars) nil)))))
             (actions-fn (plist-get app :activity-actions))
             (open-fn (plist-get app :activity-open)))
        (etaf-activity-publish
         'etaf-ncm
         (list
          :app 'etaf-ncm
          :kind 'media
          :priority 85
          :state (if playing-p 'active 'paused)
          :icon (if playing-p "♪" "⏸")
          :title title
          :subtitle (unless (string-empty-p subtitle) subtitle)
          :compact title
          :progress (when (> duration 0)
                      (list :value elapsed :max duration :unit 'seconds))
          :meter meter-fn
          :open open-fn
          :actions (when actions-fn (funcall actions-fn playing-p liked))))))))

(defun etaf-ncm--set-clock (app seconds)
  "Store SECONDS and publish the retained position source, not the whole status."
  (let ((prev-sec (floor (or (plist-get app :clock) 0)))
        (next-sec (floor (or seconds 0))))
    (setf (plist-get app :clock) seconds)
    (etaf-ncm--write app :position-ref seconds)
    (when (and (/= prev-sec next-sec)
               (etaf-ncm--read app :status))
      (etaf-ncm--sync-activity app))))

(defconst etaf-ncm--reply-volatile-keys '(:elapsed :as-of :state :liked :shuffle :repeat :volume)
  "Status fields that move with every backend reply, not with the track.
Flag fields are displayed through their own retained host sources, so a reply
that only moves them updates those hosts instead of republishing the view.")

(defun etaf-ncm--status-steady (status)
  "Return STATUS without the fields that move with every backend reply."
  (let ((copy (copy-sequence status)))
    (dolist (key etaf-ncm--reply-volatile-keys)
      (setq copy (plist-put copy key nil)))
    copy))

(defun etaf-ncm--status-steady-p (previous status)
  "Return non-nil when STATUS only moves PREVIOUS's volatile fields.
A steady reply reports a new position and measurement time for the same track,
so the player bar updates in place instead of republishing the whole view."
  (and previous
       (equal (etaf-ncm--status-steady previous)
              (etaf-ncm--status-steady status))))

(defun etaf-ncm--client (model)
  "Return MODEL's backend client."
  (plist-get model :client))

(cl-defun etaf-ncm--call (model request &key on-ok on-error quiet)
  "Send REQUEST for MODEL, routing a failure into the visible status line.
ON-OK receives the reply data; ON-ERROR the failure message, its hint and the
backend's error code. QUIET leaves visible error/message state untouched.
A client that signals while turning a request into a command is treated like any
backend failure, so nothing reaches the caller of a player action."
  (let ((delivered nil)
        (fail (lambda (message hint code)
                (if (equal code "auth")
                    ;; The player can sign in itself; the backend's CLI hint is
                    ;; not what an in-player reader can act on.
                    (let ((text "登录已过期：按 L 用短信验证码重新登录"))
                      (unless quiet
                        (etaf-ncm--write model :error text)
                        (etaf-ncm--write model :message text))
                      (when on-error (funcall on-error text nil code)))
                  (unless quiet
                    (let ((clean-hint (and (stringp hint)
                                           (replace-regexp-in-string
                                            "[ \t\r\n]+" " "
                                            (string-trim hint)))))
                      (etaf-ncm--write model :error message)
                      (etaf-ncm--write model :message
                                       (if (and clean-hint (not (string-empty-p clean-hint)))
                                           (format "%s（%s）" message clean-hint)
                                         message))))
                  (when on-error (funcall on-error message hint code))))))
    (condition-case error
        (etaf-ncm-client-call
         (etaf-ncm--client model) request
         (lambda (result)
           (setq delivered t)
           (if (eq (car result) :ok)
               (progn
                 (when on-ok (funcall on-ok (cadr result))))
             (funcall fail (or (cadr result) "请求失败")
                      (plist-get (cddr result) :hint)
                      (plist-get (cddr result) :code)))))
      (error (if delivered
                 (signal (car error) (cdr error))
               (funcall fail (error-message-string error) nil nil))))))

(defun etaf-ncm--note (model text)
  "Show TEXT as the player's status line message.
A routine note replaces whatever came before, so it also takes the failure
banner down: `:error' means “the message now shown is a failure”, and only a
newer message can supersede it.  Routine polls do not write messages, so a
failure the reader still has to act on survives them."
  (etaf-batch
    (etaf-ncm--write model :error nil)
    (etaf-ncm--write model :message text)))

;;; ---------------------------------------------------------------------------
;;; Formatting helpers
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--format-duration (milliseconds)
  "Return MILLISECONDS as \"M:SS\" or an empty string."
  (let ((seconds (and (numberp milliseconds) (/ (round milliseconds) 1000))))
    (if (and seconds (> seconds 0))
        (format "%d:%02d" (/ seconds 60) (% seconds 60))
      "")))

(defun etaf-ncm--format-seconds (seconds)
  "Return SECONDS as \"MM:SS\" or \"00:00\"."
  (let ((seconds (if (numberp seconds) (max 0 (round seconds)) 0)))
    (format "%02d:%02d" (/ seconds 60) (% seconds 60))))

(defun etaf-ncm--truthy-string-p (value)
  "Return non-nil when VALUE is the backend's \"true\"."
  (and (stringp value) (string= (downcase (string-trim value)) "true")))

(defun etaf-ncm--parse-number (value)
  "Return VALUE as a number, or nil when it is empty or not numeric."
  (cond ((numberp value) value)
        ((eq value :false) nil)
        ((not (stringp value)) nil)
        (t (let ((text (string-trim value)))
             (and (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" text)
                  (string-to-number text))))))


;;; ---------------------------------------------------------------------------
;;; Cover artwork dimension cache (outside views)
;;; ---------------------------------------------------------------------------

(defconst etaf-ncm--cover-size-cache-limit 256
  "Maximum entries retained in `etaf-ncm--cover-size-cache'.")

(defvar etaf-ncm--cover-size-cache (make-hash-table :test #'equal)
  "Cached pixel `(WIDTH . HEIGHT)' or `:unreadable' keyed by cover file path.")

(defvar etaf-ncm--cover-size-cache-keys nil
  "Most-recently-used file keys in `etaf-ncm--cover-size-cache'.")

(defun etaf-ncm--cover-size-cache-put (file value)
  "Store VALUE for FILE in bounded `etaf-ncm--cover-size-cache'."
  (let ((keys (cons file (delete file etaf-ncm--cover-size-cache-keys))))
    (puthash file value etaf-ncm--cover-size-cache)
    (while (> (length keys) etaf-ncm--cover-size-cache-limit)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (remhash victim etaf-ncm--cover-size-cache)))
    (setq etaf-ncm--cover-size-cache-keys keys)
    value))

(defun etaf-ncm--probe-cover-size (file)
  "Probe and cache FILE's `(WIDTH . HEIGHT)' pixels outside view render."
  (when (and (stringp file) (not (string-empty-p file)))
    (let ((cached (gethash file etaf-ncm--cover-size-cache)))
      (cond
       ((consp cached)
        (setq etaf-ncm--cover-size-cache-keys
              (cons file (delete file etaf-ncm--cover-size-cache-keys)))
        cached)
       ((eq cached :unreadable) nil)
       ((file-readable-p file)
        (let* ((head (condition-case nil
                         (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert-file-contents-literally file nil 0 16)
                           (buffer-string))
                       (file-error nil)))
               (type (and (stringp head) (> (length head) 0)
                          (image-type-from-data head)))
               (size (when (and (plist-get (etaf-display-capabilities) :graphic)
                                type (image-type-available-p type))
                       (condition-case nil
                           (let ((image (create-image file type nil)))
                             (and image (image-size image t)))
                         ((file-error error) nil)))))
          (etaf-ncm--cover-size-cache-put file (or size :unreadable))
          size))
       (t
        (etaf-ncm--cover-size-cache-put file :unreadable)
        nil)))))

(defun etaf-ncm--cached-cover-size (file)
  "Return cached `(WIDTH . HEIGHT)' pixels for FILE from memory, or nil.
Performs no filesystem I/O or image creation so view rendering stays pure."
  (when (and (stringp file) (not (string-empty-p file)))
    (let ((cached (gethash file etaf-ncm--cover-size-cache)))
      (and (consp cached) cached))))

(defun etaf-ncm--publish-cover (app file)
  "Preload cover pixel metadata for FILE and publish `:cover-file' on APP."
  (if (and (stringp file) (not (string-empty-p file)))
      (progn
        (remhash file etaf-ncm--cover-size-cache)
        (setq etaf-ncm--cover-size-cache-keys
              (delete file etaf-ncm--cover-size-cache-keys))
        (etaf-ncm--probe-cover-size file)
        (etaf-ncm--write app :cover-file file))
    (etaf-ncm--write app :cover-file nil)))

(defun etaf-ncm--playable-origin (app)
  "Return APP's origin when the backend can play it as a whole list."
  (let ((origin (etaf-ncm--read app :origin)))
    (and (assq (plist-get origin :kind) etaf-ncm--play-commands) origin)))

(defun etaf-ncm--decorate-row (app row)
  "Return a copy of ROW with APP's local-download facts folded in.
A registered and still-present file adds `:downloaded' (non-nil) and
`:download-level' (the file's quality); other rows are returned as copies
without those keys, so a headless caller can read the marker straight from
`etaf-ncm-state' items and still never touches the session's own plists."
  (when row
    (let ((copy (copy-sequence row)))
      (when (eq (plist-get copy :kind) :song)
        (let* ((id (plist-get copy :id))
               (entry (and id (gethash id (plist-get app :downloads)))))
          (plist-put copy :downloaded (and entry t))
          (plist-put copy :download-level (and entry (plist-get entry :level)))))
      copy)))


;;; ---------------------------------------------------------------------------
;;; Keyboard navigation and panels
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--display-metrics (&optional buffer)
  "Return the cell Ebox paints with in BUFFER, as a metrics plist.
BUFFER defaults to the current one.  One source for every budget, cover grid
and backdrop build: `etaf-display-metrics' measures the box the renderer
actually draws into, while the frame's own face is a different cell whenever
the canvas font, a text scale or the selected frame differs from it.  `ch' and
`lh' lengths resolve against the canvas, so a budget turned from pixels with
the frame's face draws a page narrower than the region it measured and leaves
the right side empty."
  (let* ((buffer (or buffer (current-buffer)))
         (runtime (and (buffer-live-p buffer)
                       (etaf-runtime-for-buffer buffer)))
         (metrics (and runtime (etaf-runtime-mounted-p runtime)
                       (etaf-display-metrics runtime))))
    (or metrics
        (list :char-width (frame-char-width) :line-height (frame-char-height)))))

(defun etaf-ncm--viewport-columns (pixels &optional app)
  "Return the library column budget for a region PIXELS wide on APP's canvas.
The canvas's own cell width turns the region's pixel width into text columns,
so the budget and the boxes drawn from it agree.  APP supplies that canvas;
without it the selected frame's face stands in."
  (let ((char-width (or (plist-get (etaf-ncm--display-metrics
                                    (and app (plist-get app :buffer)))
                                   :char-width)
                        (frame-char-width))))
    (max 1 (floor pixels (max 1 char-width)))))

(defun etaf-ncm--layout-for (columns &optional window-rows)
  "Return the layout COLUMNS by WINDOW-ROWS of text can hold.
The result is `wide', `medium', `narrow', `card' or `tile'; the breakpoints
live in `etaf-ncm-layout'."
  (etaf-ncm-layout-for columns window-rows))

(defun etaf-ncm--sync-viewport (app viewport)
  "Match APP's layout and row budgets to VIEWPORT.
VIEWPORT is the `(PIXELS . ROWS)' region the player is mounted into (see
`etaf-viewport'): the buffer window when it stands alone, or the host window,
pane or tab that embeds it.  One region drives every budget, so an embedded
and a standalone player lay out by the same rule."
  (let* ((columns (etaf-ncm--viewport-columns (car viewport) app))
         ;; The panels own their one clear line at the top and the player bar
         ;; owns the one under it, so the region's rows are the row budget.
         (height (max 1 (cdr viewport)))
         (layout (etaf-ncm--layout-for columns height))
         (widget (etaf-ncm-layout-widget-p layout))
         ;; A card opens on what it is read for.  Entering the card family
         ;; from a larger layout brings the lyric pane to the front; moving
         ;; between card sizes leaves the chosen pane alone.
         (entering (and widget
                        (not (etaf-ncm-layout-widget-p (etaf-ncm--read app :layout)))))
         ;; A card shows one pane in its content area and nothing else, so the
         ;; library page and the lyric pool share one row budget.
         (size (etaf-ncm-layout-content-rows layout height)))
    (etaf-batch
      ;; Leave `cursor-type' to the framework's three-state modality (`nil' in
      ;; navigation, visible in `caret' and `editing'), dismissing `caret' when
      ;; collapsing into a compact widget card.
      (when-let* ((buffer (plist-get app :buffer))
                  ((buffer-live-p buffer)))
        (with-current-buffer buffer
          (when (and widget (etaf-runtime-for-buffer buffer) (etaf-caret-active-p))
            (etaf-caret-exit))
          (unless (or (and (etaf-runtime-for-buffer buffer) (etaf-caret-active-p))
                      (etaf-input-active-p))
            (setq-local cursor-type nil))))
      (when (eq layout 'wide)
        (etaf-ncm--write app :pane 'list))
      (when entering
        (etaf-ncm--write app :pane 'aside))
      (etaf-ncm--write app :columns columns)
      (etaf-ncm--write app :window-rows height)
      (etaf-ncm--write app :layout layout)
      (etaf-ncm--write app :page-size size)
      (etaf-ncm--ensure-row-slots app (etaf-ncm--slot-pool-size app))
      (etaf-ncm--write app :window-start
                       (etaf-ncm--clamp-window-start
                        app (etaf-ncm--read app :window-start)))
      (etaf-ncm--refresh-slots app)
      (etaf-ncm--write app :queue-rows
                       (if widget size
                         (etaf-ncm-layout-queue-rows layout height)))
      ;; The lyric cover, spacer and footer take seven more lines than the
      ;; queue heading.  Translations share this budget with lyric lines.
      (etaf-ncm--write app :lyric-rows
                       (if widget size
                         (etaf-ncm-layout-lyric-rows layout height))))
    layout))

(defun etaf-ncm--compact-layout-p (app)
  "Return non-nil when APP shows one pane at a time."
  (not (eq (etaf-ncm--read app :layout) 'wide)))

(defun etaf-ncm--list-shown-p (app)
  "Return non-nil when APP's library list fits in the frame."
  (or (not (etaf-ncm--compact-layout-p app))
      (eq (etaf-ncm--read app :pane) 'list)))

(defun etaf-ncm--aside-shown-p (app)
  "Return non-nil when APP's lyrics and queue panel fits in the frame."
  (or (not (etaf-ncm--compact-layout-p app))
      (eq (etaf-ncm--read app :pane) 'aside)))

(defconst etaf-ncm--slot-overscan 28
  "Extra row slots retained above and below the visible list viewport.
Must comfortably exceed `etaf-ncm-wheel-rows' so consecutive wheel ticks glide
inside the pre-rendered window with zero relayout.")

(defconst etaf-ncm--min-slot-pool 24
  "Minimum fixed row-slot pool size retained across library switches.")

(defconst etaf-ncm--max-slot-pool 96
  "Upper cap on fixed row-slot pool size so host count stays strictly O(viewport).")

(defun etaf-ncm--render-rows (app)
  "Return how many of APP's loaded rows its scrolling canvas holds."
  (min (length (etaf-ncm--read app :rows))
       (max 1 etaf-ncm-render-limit)))

(defun etaf-ncm--slot-pool-size (app)
  "Return APP's fixed row-slot pool size for the current viewport height.
Depends only on `:page-size' (never on loaded row count) so switching between
short and 1,000-row libraries mounts and unmounts zero row components."
  (let ((page (max 1 (or (etaf-ncm--read app :page-size) etaf-ncm-page-size))))
    (min (max (+ page (* 2 etaf-ncm-wheel-rows)) etaf-ncm--max-slot-pool)
         (max etaf-ncm--min-slot-pool (+ page (* 2 etaf-ncm--slot-overscan))))))

(defun etaf-ncm--clamp-window-start (app start)
  "Clamp 0-based scroll offset START inside APP's rendered rows."
  (let ((render-total (etaf-ncm--render-rows app))
        (page (max 1 (or (etaf-ncm--read app :page-size) etaf-ncm-page-size))))
    (max 0 (min (or start 0) (max 0 (- render-total page))))))

(defun etaf-ncm--slot-start-for (app window-start &optional direction)
  "Return clamped 0-based `:slot-start' around WINDOW-START.
When DIRECTION is positive (scrolling down) or negative (scrolling up), bias
most spare slots ahead of the scroll direction so subsequent wheel ticks run
pure native Ebox viewport slicing without sliding slots."
  (let* ((render-total (etaf-ncm--render-rows app))
         (page (max 1 (or (etaf-ncm--read app :page-size) etaf-ncm-page-size)))
         (pool (etaf-ncm--slot-pool-size app))
         (spare (max 0 (- pool page)))
         (trail (cond ((and direction (> direction 0))
                       (min 12 (/ spare 2)))
                      ((and direction (< direction 0))
                       (- spare (min 12 (/ spare 2))))
                      (t (/ spare 2)))))
    (max 0 (min (max 0 (- render-total pool))
                (- (or window-start 0) trail)))))

(defun etaf-ncm--request-list-scroll (app offset)
  "Schedule a scroll sync of APP's list scroller to 0-based line OFFSET."
  (let ((seq (1+ (or (car-safe (etaf-ncm--read app :scroll-request)) 0))))
    (etaf-ncm--write app :scroll-request (cons seq (max 0 offset)))))

(defun etaf-ncm--page-rows (app)
  "Return the rendered rows of APP as (ROWS 0 TOTAL)."
  (let* ((rows (etaf-ncm--read app :rows))
         (total (length rows))
         (size (etaf-ncm--render-rows app)))
    (list (seq-take rows size) 0 total)))

(defun etaf-ncm--ensure-row-slots (app size)
  "Grow APP's retained row slots so at least SIZE rows have one."
  (let ((slots (plist-get app :row-slots)))
    (when (> size (length slots))
      (let* ((playing-id (plist-get app :playing-id))
             (extra (cl-loop for index from (length slots) below size
                             collect (etaf-ref nil :name
                                               (intern (format "etaf-ncm-row-%d" index))))))
        (setq slots (vconcat slots extra))
        (plist-put app :row-slots slots)
        (plist-put app :row-playing
                   (vconcat (plist-get app :row-playing)
                            (cl-loop for slot across (vconcat extra)
                                     ;; Each computed must watch its own slot:
                                     ;; `cl-loop' rebinds one variable, so a
                                     ;; closure over SLOT directly would make
                                     ;; every row read the last one.
                                     collect (let ((watched slot))
                                               (etaf-computed
                                                (lambda ()
                                                  (let ((row (etaf-value watched))
                                                        (played (etaf-value playing-id)))
                                                    (and row played
                                                         (equal (plist-get row :id) played)))))))))))))

(defun etaf-ncm--sync-playing (app)
  "Publish APP's playing song id to the row markers.
The list's `:row-playing' sources compare their row against this id, so a song
change must reach it even when no list reply follows."
  (let ((song-id (plist-get (etaf-ncm--read app :status) :song-id)))
    (unless (equal (etaf-value (plist-get app :playing-id)) song-id)
      (etaf-set-value (plist-get app :playing-id) song-id))))

(defun etaf-ncm--refresh-slots (app)
  "Publish APP's active viewport window through its fixed retained slot pool.
Only active visible/overscan slots (`O(viewport)') are updated from
`:slot-start'; trailing slots beyond `:canvas-rows' are clipped by the
`:overflow hidden' canvas container and stay mounted untouched, so switching
between short and 1,000-row libraries mounts and unmounts zero components."
  (let* ((rows (etaf-ncm--read app :rows))
         (loaded (length rows))
         (render-total (min loaded (max 1 etaf-ncm-render-limit)))
         (pool-size (etaf-ncm--slot-pool-size app))
         (max-slot-start (max 0 (- render-total pool-size)))
         (raw-slot-start (or (etaf-ncm--read app :slot-start) 0))
         (slot-start (max 0 (min max-slot-start raw-slot-start)))
         (active-count (max 0 (min pool-size (- render-total slot-start)))))
    (etaf-ncm--ensure-row-slots app pool-size)
    (etaf-ncm--write app :canvas-rows (max 1 render-total))
    (etaf-ncm--write app :slot-start slot-start)
    (let ((slots (plist-get app :row-slots))
          (cursor (and (> active-count 0) (nthcdr slot-start rows))))
      (dotimes (offset active-count)
        (let* ((song-index (+ slot-start offset))
               (raw-row (prog1 (car cursor) (setq cursor (cdr cursor))))
               (value (etaf-ncm--decorate-row app raw-row)))
          (when value
            (setq value (plist-put value :display-index (1+ song-index))))
          (unless (equal (etaf-value (aref slots offset)) value)
            (etaf-set-value (aref slots offset) value)))))
    (etaf-ncm--sync-playing app)
    (let* ((total (etaf-ncm--read app :list-total))
           (page-label (format "共 %s 首" total))
           (loaded-label (format "已加载 %s / 共 %s 首" loaded total))
           (empty-note (if (etaf-ncm--read app :loading)
                           "正在加载…"
                         "这里还没有内容：g 刷新，s 搜索"))
           (visible-count render-total)
           (footer-visible (and (or rows (> total 0)) t))
           (more-visible (< loaded total))
           (selected-album (or (plist-get (etaf-ncm--selected-row app) :meta) "")))
      (dolist (pair (list (cons :page-label page-label)
                          (cons :loaded-label loaded-label)
                          (cons :empty-note empty-note)
                          (cons :visible-count visible-count)
                          (cons :footer-visible footer-visible)
                          (cons :playable (and (etaf-ncm--playable-origin app) t))
                          (cons :more-visible more-visible)
                          (cons :selected-album selected-album)))
        (let ((ref (plist-get app (car pair))))
          (unless (equal (etaf-value ref) (cdr pair))
            (etaf-set-value ref (cdr pair))))))))

(defun etaf-ncm--on-list-scroll (app new-offset)
  "Update APP's `:window-start' on native scroll and slide slots past overscan."
  (let* ((offset (max 0 (or new-offset 0)))
         (prev-offset (or (etaf-ncm--read app :window-start) 0))
         (direction (- offset prev-offset))
         (render-total (etaf-ncm--render-rows app))
         (page (max 1 (or (etaf-ncm--read app :page-size) etaf-ncm-page-size)))
         (pool (etaf-ncm--slot-pool-size app))
         (max-start (max 0 (- render-total pool)))
         (slot-start (or (etaf-ncm--read app :slot-start) 0))
         (view-end (min render-total (+ offset page)))
         (guard (max 2 etaf-ncm-wheel-rows))
         (top-breach (and (> slot-start 0) (< offset (+ slot-start guard))))
         (bot-breach (and (< slot-start max-start)
                          (> view-end (- (+ slot-start pool) guard)))))
    (etaf-batch
      (etaf-ncm--write app :window-start offset)
      (when (or top-breach bot-breach)
        (etaf-ncm--write app :slot-start
                         (etaf-ncm--slot-start-for app offset direction))
        (etaf-ncm--refresh-slots app)))))

(defun etaf-ncm--ensure-selection-in-window (app selection)
  "Keep 0-based SELECTION inside APP's `:window-start' and active slot pool."
  (let* ((render-total (etaf-ncm--render-rows app))
         (clamped (min (max 0 (1- (max 1 render-total))) (max 0 selection)))
         (page (max 1 (or (etaf-ncm--read app :page-size) etaf-ncm-page-size)))
         (pool (etaf-ncm--slot-pool-size app))
         (win-start (etaf-ncm--clamp-window-start
                     app (etaf-ncm--read app :window-start)))
         (next-win (cond ((< clamped win-start) clamped)
                         ((>= clamped (+ win-start page))
                          (max 0 (- (1+ clamped) page)))
                         (t win-start)))
         (slot-start (or (etaf-ncm--read app :slot-start) 0))
         (view-end (min render-total (+ next-win page))))
    (etaf-ncm--write app :window-start next-win)
    (etaf-ncm--write app :selected-album
                     (or (plist-get (etaf-ncm--selected-row app) :meta) ""))
    (when (or (< next-win slot-start)
              (> view-end (+ slot-start pool))
              (< clamped slot-start)
              (>= clamped (+ slot-start pool)))
      (etaf-ncm--write app :slot-start (etaf-ncm--slot-start-for app next-win))
      (etaf-ncm--refresh-slots app))))

(defun etaf-ncm--queue-window-start (app)
  "Return the clamped start of APP's loaded queue window, counting from zero.
A nil scroll position centres the window on the playing entry."
  (let* ((queue (etaf-ncm--read app :queue))
         (size (etaf-ncm--read app :queue-rows))
         (total (length (plist-get queue :songs)))
         (start (or (etaf-ncm--read app :queue-start)
                    (- (max 0 (1- (or (plist-get queue :pos) 0))) (/ size 2)))))
    (max 0 (min start (max 0 (- total size))))))

(defun etaf-ncm--scroll-queue (app delta)
  "Move APP's loaded queue window by DELTA rows without changing playback."
  (let* ((total (length (plist-get (etaf-ncm--read app :queue) :songs)))
         (size (etaf-ncm--read app :queue-rows)))
    (etaf-ncm--write app :queue-start
                     (max 0 (min (+ (etaf-ncm--queue-window-start app) delta)
                                 (max 0 (- total size)))))))

(defun etaf-ncm-move-selection (app delta)
  "Move APP's list selection by DELTA rows and keep it inside the list."
  (let* ((rows (etaf-ncm--read app :rows))
         (total (length rows)))
    (when (> total 0)
      (let ((next (max 0 (min (1- total)
                              (+ (etaf-ncm--read app :selection) delta)))))
        (etaf-batch
          (etaf-ncm--write app :selection next)
          (etaf-ncm--ensure-selection-in-window app next))))))

(defun etaf-ncm--selected-row (app)
  "Return the row APP's selection points at, or nil."
  (nth (etaf-ncm--read app :selection) (etaf-ncm--read app :rows)))


(defun etaf-ncm-toggle-aside (app)
  "Switch APP's side panel between lyrics and the queue and show it.
In a compact layout, where only one pane fits, this also brings the panel to
the front; `etaf-ncm-show-pane' returns to the library list."
  (etaf-ncm--write app :aside (if (eq (etaf-ncm--read app :aside) 'lyrics) 'queue 'lyrics))
  (unless (eq (etaf-ncm--read app :layout) 'wide)
    (etaf-ncm--write app :pane 'aside)))

(defun etaf-ncm-show-pane (app pane)
  "Show PANE in APP.
PANE is `list' for the library list or `aside' for the lyric and queue panel.
A wide layout shows every column at once, so there PANE is remembered but does
not remove anything from the frame."
  (unless (memq pane '(list aside))
    (signal 'etaf-ncm-error (list (format "Unknown pane: %S" pane))))
  (etaf-ncm--write app :pane pane)
  pane)

(defun etaf-ncm--lyric-index (lines elapsed)
  "Return the index in LINES that ELAPSED seconds falls into."
  (let ((index 0)
        (position 0))
    (while (and (< position (length lines))
                (<= (car (nth position lines)) elapsed))
      (setq index position
            position (1+ position)))
    index))


(provide 'etaf-ncm-state)
;;; etaf-ncm-state.el ends here
