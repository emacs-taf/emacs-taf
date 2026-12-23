;;; etaf-ncm-model.el --- Player session construction, commands and state -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Session constructor (`etaf-ncm-create'), playback commands, optimistic
;; updates, login flow, Live Activity synchronization and detached state
;; snapshots (`etaf-ncm-state') for `etaf-ncm'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-shell)
(require 'etaf-ncm-cache)
(require 'etaf-ncm-service)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-layout)
(require 'etaf-ncm-state)
(require 'etaf-ncm-library)

(declare-function etaf-ncm-open "etaf-ncm" (&optional model))
(declare-function etaf-ncm-meter-live-p "etaf-ncm-meter" ())
(declare-function etaf-ncm-meter-levels "etaf-ncm-meter" (columns))

;;; ---------------------------------------------------------------------------
;;; Construction and reactive access
;;; ---------------------------------------------------------------------------

(cl-defun etaf-ncm-create (&key client cache-file)
  "Create a player session that talks to CLIENT.
CLIENT defaults to `etaf-ncm-client-factory' when that is bound, and otherwise
to `etaf-ncm-make-client'.  The session owns no buffer and no timer until it is
mounted by `etaf-ncm-app' or started by `etaf-ncm-refresh'; it is also a
complete headless player for tests and other Lisp callers.
CACHE-FILE optionally selects a local library snapshot. The default subprocess
client persists in its state directory; function clients default to memory."
  (let* ((client (or client
                     (if etaf-ncm-client-factory
                         (funcall etaf-ncm-client-factory)
                       (etaf-ncm-make-client))))
         ;; One retained source per visible row slot.  A list reply writes
         ;; these sources, and the row Hosts read them in place, so switching
         ;; libraries publishes prepared text and paint instead of rebuilding
         ;; the list view.
         (playing-id (etaf-ref nil :name 'etaf-ncm-playing-id))
         (row-slots (vconcat (cl-loop for index from 0 below etaf-ncm-page-size
                                      collect (etaf-ref nil :name
                                                        (intern (format "etaf-ncm-row-%d" index))))))
         (row-playing (vconcat (cl-loop for slot across row-slots
                                        collect (let ((watched slot))
                                                  (etaf-computed
                                                   (lambda ()
                                                     (let ((row (etaf-value watched))
                                                           (played (etaf-value playing-id)))
                                                       (and row played
                                                            (equal (plist-get row :id) played)))))))))
         (cache-file (or cache-file (etaf-ncm--client-cache-file client)))
         ;; Lyrics and cover files persist in a SQLite database beside the
         ;; library snapshot.  A function client without a snapshot path keeps
         ;; its media in memory, exactly like the list cache.
         (media-cache (and cache-file
                           (etaf-ncm-cache-open
                            (expand-file-name "media-cache.sqlite"
                                              (file-name-directory cache-file))))))
    (let ((app (list :client client
          :cache-file cache-file
          :cache-identity (etaf-ncm--client-cache-identity client)
          :cache-save-timer nil
          :list-in-flight (make-hash-table :test 'equal)
          :list-positions (make-hash-table :test 'equal)
          :playing-id playing-id
          :row-slots row-slots
          :row-playing row-playing
          :page-label (etaf-ref "" :name 'etaf-ncm-page-label)
          :loaded-label (etaf-ref "" :name 'etaf-ncm-loaded-label)
          :empty-note (etaf-ref "" :name 'etaf-ncm-empty-note)
          :visible-count (etaf-ref 0 :name 'etaf-ncm-visible-count)
          :footer-visible (etaf-ref nil :name 'etaf-ncm-footer-visible)
          :playable (etaf-ref nil :name 'etaf-ncm-playable)
          :more-visible (etaf-ref nil :name 'etaf-ncm-more-visible)
          :selected-album (etaf-ref "" :name 'etaf-ncm-selected-album)
          :buffer nil
          :page-size (etaf-ref etaf-ncm-page-size :name 'etaf-ncm-page-size)
          :queue-rows (etaf-ref etaf-ncm-page-size :name 'etaf-ncm-queue-rows)
          :lyric-rows (etaf-ref (max 0 (- etaf-ncm-page-size 7))
                               :name 'etaf-ncm-lyric-rows)
          :disposed nil
          :status-in-flight nil
          :polled-at 0
          ;; The fields the commands published optimistically; a status reply
          ;; that cannot show a still-unsettled command must not move them
          ;; back.  The count tracks how many commands await their reply.
          :optimistic-at nil
          :optimistic-keys nil
          :commands-pending 0
          :last-tick (float-time)
          :timer nil
          :last-press nil
          :list-cache (etaf-list-cache-create :grace 3)
          :list-key nil
          ;; Liked-song ids: the backend status carries no like field, so the
          ;; player compares the playing song against this table.
          :liked-ids (make-hash-table :test 'eql)
          :liked-ids-loaded nil
          :liked-ids-at 0
          ;; Local library: the backend's download registry keyed by song id.
          ;; A song with a live local file gets a list marker and the backend
          ;; queue plays it from disk instead of fetching a fresh URL.
          :downloads (make-hash-table :test 'eql)
          :downloads-loaded nil
          :downloads-at 0
          :cover-requested-id nil
          ;; Holds the page's frame clock once the page opens.  It is present
          ;; from the start because `plist-put' can only update a key that is
          ;; already in the list in place; a new key would be dropped with the
          ;; local binding.
          :visual-timer nil
          ;; Cell geometry the current page backdrop was built for, so a
          ;; resize rebuilds it once instead of on every frame.
          :now-art-key nil
          :media-cache media-cache
          :section (etaf-ref :daily :name 'etaf-ncm-section)
          :title (etaf-ref "每日推荐" :name 'etaf-ncm-title)
          :subtitle (etaf-ref "根据你的口味生成，每天更新" :name 'etaf-ncm-subtitle)
          :origin (etaf-ref '(:kind :daily) :name 'etaf-ncm-origin)
          :rows (etaf-ref nil :name 'etaf-ncm-rows)
          :list-total (etaf-ref 0 :name 'etaf-ncm-list-total)
          :selection (etaf-ref 0 :name 'etaf-ncm-selection)
          :status (etaf-ref nil :name 'etaf-ncm-status)
          ;; Per-interaction display state has its own retained reactive source.
          ;; The player bar's Hosts read these refs, so a toggle publishes a
          ;; retained Host update instead of re-rendering the whole view.
          :state-ref (etaf-ref nil :name 'etaf-ncm-state)
          :liked-ref (etaf-ref nil :name 'etaf-ncm-liked)
          :shuffle-ref (etaf-ref nil :name 'etaf-ncm-shuffle)
          :repeat-ref (etaf-ref nil :name 'etaf-ncm-repeat)
          :volume-ref (etaf-ref 0 :name 'etaf-ncm-volume)
          ;; The displayed position is not reactive: a playing second changes it
          ;; and is shown through the player bar's retained Hosts, so a write
          ;; here would republish the whole view once per second.
          :clock 0
          :position-ref (etaf-ref 0 :name 'etaf-ncm-position)
          ;; (wall-clock . target) of a seek the backend has not applied yet.
          :seek-guard (etaf-ref nil :name 'etaf-ncm-seek-guard)
          :queue (etaf-ref nil :name 'etaf-ncm-queue)
          ;; Nil follows playback; a wheel gesture pins a loaded window until
          ;; the playing entry or queue contents change.
          :queue-start (etaf-ref nil :name 'etaf-ncm-queue-start)
          :lyric (etaf-ref nil :name 'etaf-ncm-lyric)
          ;; Playing song's downloaded cover art path; nil is the placeholder.
          :cover-file (etaf-ref nil :name 'etaf-ncm-cover-file)
          :aside (etaf-ref 'lyrics :name 'etaf-ncm-aside)
          ;; Which screen the window shows: the library player, or the
          ;; full-page view of the playing song.
          :screen (etaf-ref 'library :name 'etaf-ncm-screen)
          ;; Which page design the full-page view uses: `immersive' paints one
          ;; picture across the window, `split' gives the picture one pane.
          :now-mode (etaf-ref 'auto :name 'etaf-ncm-now-mode)
          ;; The page's backdrop and spectrum colour, both derived from the
          ;; playing cover by `etaf-ncm-hero-file' and `etaf-ncm-hero-accent'.
          :hero (etaf-ref nil :name 'etaf-ncm-hero)
          :hero-accent (etaf-ref nil :name 'etaf-ncm-hero-accent)
          ;; The page's spectrum, written by the audio meter once per frame.
          :spectrum (etaf-ref " " :name 'etaf-ncm-spectrum)
          :theme (etaf-ref (etaf-ncm-theme-defaults) :name 'etaf-ncm-theme)
          :account (etaf-ref nil :name 'etaf-ncm-account)
          :query (etaf-ref "" :name 'etaf-ncm-query)
          :mode (etaf-ref 'browse :name 'etaf-ncm-mode)
          :layout (etaf-ref 'wide :name 'etaf-ncm-layout)
          :columns (etaf-ref nil :name 'etaf-ncm-columns)
          :window-rows (etaf-ref nil :name 'etaf-ncm-window-rows)
          :pane (etaf-ref 'list :name 'etaf-ncm-pane)
          :loading (etaf-ref nil :name 'etaf-ncm-loading)
          :error (etaf-ref nil :name 'etaf-ncm-error)
          :message (etaf-ref nil :name 'etaf-ncm-message))))
      (etaf-ncm--restore-cache app)
      app)))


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
                             (append (etaf-ncm-meter-levels bars) nil))))))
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
          :open (lambda ()
                  (when (fboundp 'etaf-ncm-open)
                    (etaf-ncm-open app)))
          :actions
          (list (list :id 'prev :label "⏮"
                      :fn (lambda () (etaf-ncm-previous-track app)))
                (list :id 'toggle :label (if playing-p "⏸" "▶")
                      :fn (lambda () (etaf-ncm-toggle-playback app)))
                (list :id 'next :label "⏭"
                      :fn (lambda () (etaf-ncm-next-track app)))
                (list :id 'like :label (if liked "♥" "♡")
                      :fn (lambda () (etaf-ncm-like app liked))))))))))


;;; ---------------------------------------------------------------------------
;;; Playback
;;; ---------------------------------------------------------------------------

(defun etaf-ncm-play (app &optional item)
  "Play ITEM in APP, or the current library when ITEM is nil.
ITEM is a library row, a song id, or a keyword string.  A song row in a
playable library queues the loaded song ids and starts on that song in one
backend command.  No list is fetched again (FM may return different songs),
and no first-entry playback precedes the selection.  Other targets play
directly.  ITEM nil replays the whole current library from its first entry."
  (let* ((target (etaf-ncm--target app item))
         (origin (etaf-ncm--playable-origin app))
         (rows (etaf-ncm--read app :rows))
         (item-id (and (listp item) (plist-get item :id)))
         ;; The list, tests and other callers may hand over a decorated copy
         ;; of a row (the download marker is folded in outside `:rows'), so
         ;; identity first, then kind and id.
         (index (and origin (listp item) (eq (plist-get item :kind) :song)
                     (or (cl-position item rows :test #'eq)
                         (and item-id
                              (cl-position-if
                               (lambda (row)
                                 (and (eq (plist-get row :kind) :song)
                                      (equal (plist-get row :id) item-id)))
                               rows)))))
         (message (format "正在播放：%s" (etaf-ncm--target-label app item))))
    (etaf-ncm--command
     app (append (list :op :play :target (if index origin target))
                 (when index
                   (list :ids (mapcar (lambda (row) (plist-get row :id)) rows)
                         :start (1+ index))))
     message)))

(defun etaf-ncm-add-to-queue (app item)
  "Append ITEM to APP's queue without interrupting the current song."
  (let ((id (etaf-ncm--item-id item)))
    (unless id
      (signal 'etaf-ncm-error '("只能把单曲加入队列")))
    (etaf-ncm--command app (list :op :add :id id)
                       (format "已加入队列：%s" (etaf-ncm--item-name item)))))

(defun etaf-ncm-download (app item)
  "Download the song ITEM into APP's local library.
The backend fetches the best quality the account can play, stores the file
under its configured download directory and registers it, so the next queue
for that song plays the local copy.  A song that is already downloaded is
refreshed in place.  A non-song ITEM signals `etaf-ncm-error'."
  (let* ((target (etaf-ncm--target app item))
         (id (plist-get target :id)))
    (unless (and (eq (plist-get target :kind) :song)
                 (numberp id) (> id 0))
      (signal 'etaf-ncm-error (list (format "只能下载单曲：%S" item))))
    (let* ((label (etaf-ncm--target-label app item))
           (already (gethash id (plist-get app :downloads))))
      (etaf-ncm--note app (if already
                              (format "重新下载：%s" label)
                            (format "开始下载：%s" label)))
      (etaf-ncm--call
       app (list :op :download :id id :force (and already t))
       :on-ok (lambda (data)
                (let ((entry (list :id id
                                   :name (or (etaf-ncm--string (plist-get data :name)) label)
                                   :artist (etaf-ncm--string (plist-get data :artist))
                                   :file (etaf-ncm--string (plist-get data :file))
                                   :level (etaf-ncm--string (plist-get data :level))
                                   :br (etaf-ncm--parse-number (plist-get data :br))
                                   :bytes (etaf-ncm--parse-number (plist-get data :bytes))
                                   :at (etaf-ncm--string (plist-get data :at)))))
                  (puthash id entry (plist-get app :downloads))
                  (setf (plist-get app :downloads-loaded) t
                        (plist-get app :downloads-at) (float-time))
                  (etaf-ncm--note app (format "已下载：%s（%s）"
                                              (plist-get entry :name)
                                              (plist-get entry :level)))
                  (etaf-ncm--refresh-slots app)))))))

(defun etaf-ncm-download-selection (app)
  "Download the library row APP's selection points at.
An empty library does nothing."
  (when-let* ((row (etaf-ncm--selected-row app)))
    (etaf-ncm-download app row)))

(defun etaf-ncm-row-action (app index key)
  "Run action KEY on library row INDEX (counting from 1) in APP.
KEY is `play', `queue' or `download'; the row is resolved when the action
is chosen, so a list reply that moved between opening and choosing cannot
act on a stale row.  An out-of-range INDEX or unknown KEY signals
`etaf-ncm-error'."
  (let ((row (nth (1- index) (etaf-ncm--read app :rows))))
    (unless row
      (signal 'etaf-ncm-error (list (format "没有第 %s 行" index))))
    (pcase key
      ('play (etaf-ncm-play app row))
      ('queue (etaf-ncm-add-to-queue app row))
      ('download (etaf-ncm-download app row))
      (_ (signal 'etaf-ncm-error (list (format "未知行菜单动作：%S" key)))))))

(defun etaf-ncm-jump-queue (app index)
  "Play queue entry INDEX (counting from 1) in APP."
  (etaf-ncm--command app (list :op :jump :index index)
                     (format "切到队列第 %s 首" index)))

(defun etaf-ncm-toggle-playback (app)
  "Pause or resume APP, or start APP's selected song when nothing is loaded.
The toggle reaches the backend as one command, and a queue the backend
reports as empty has nothing to toggle: the selection plays instead, which is
what a person expects after selecting a song and pressing SPC or the play
pill.  Before any status has arrived the toggle is sent unchanged, so an
app still reading a pending session never starts a library item instead."
  (let* ((status (etaf-ncm--read app :status))
         (loaded (or (null status)
                     (not (equal (or (plist-get status :title) "") ""))
                     (> (or (plist-get status :queue-count) 0) 0))))
    (if loaded
        (etaf-ncm--command app (list :op :toggle) "已切换播放状态")
      (if-let* ((row (etaf-ncm--selected-row app)))
          (etaf-ncm-play app row)
        (etaf-ncm--note app "先选中一首歌再播放")))))

(defun etaf-ncm-next-track (app)
  "Play the next song in APP's queue."
  (etaf-ncm--command app (list :op :next) "下一首"))

(defun etaf-ncm-previous-track (app)
  "Play the previous song in APP's queue."
  (etaf-ncm--command app (list :op :previous) "上一首"))

(defun etaf-ncm-stop (app)
  "Stop playback in APP and keep the queue."
  (when (etaf-activity-get 'etaf-ncm)
    (etaf-activity-remove 'etaf-ncm))
  (etaf-ncm--command app (list :op :stop) "已停止播放"))

(defun etaf-ncm-set-volume (app volume)
  "Set APP's volume to VOLUME, an integer between 0 and 100.
The bar's fill and the percentage label share this scale.  A value outside
that range signals `etaf-ncm-error'."
  (unless (and (numberp volume) (<= 0 volume 100))
    (signal 'etaf-ncm-error (list (format "音量要在 0-100 之间：%S" volume))))
  (etaf-ncm--command app (list :op :volume :value (round volume))
                     (format "音量 %d" (round volume))))

(defun etaf-ncm-seek (app seconds)
  "Move APP's playback position by SECONDS relative to the current one.
The target stays displayed for a short window: an asynchronous backend keeps
reporting the old position until mpv applies the seek, and without the guard
the progress bar jumps back and forth around the click."
  (unless (numberp seconds)
    (signal 'etaf-ncm-error (list (format "进度偏移必须是秒数：%S" seconds))))
  (etaf-ncm--write app :seek-guard
                   (cons (+ (float-time) 3.0)
                         (max 0 (+ (etaf-ncm--clock app) (round seconds)))))
  (etaf-ncm--command app (list :op :seek :seconds (round seconds))
                     (format "进度 %s%ss" (if (< seconds 0) "-" "+") (abs (round seconds)))))

(defun etaf-ncm-set-shuffle (app on)
  "Turn queue shuffling in APP ON or off."
  (etaf-ncm--command app (list :op :shuffle :on (and on t))
                     (if on "随机播放：开" "随机播放：关")))

(defun etaf-ncm-set-repeat (app on)
  "Turn list repeat (列表循环) in APP ON or off."
  (etaf-ncm--command app (list :op :repeat :on (and on t))
                     (if on "列表循环：开" "列表循环：关")))

(defun etaf-ncm--sync-liked-list (app song-id liked-p)
  "Reflect a just-confirmed like of SONG-ID in the cached liked list.
The row list and total are adjusted in place so switching to the liked
library shows the change immediately; a quiet reload then reconciles the
order and total with the backend."
  (let* ((key (list :browse :liked))
         (cache (plist-get app :list-cache))
         (entry (etaf-list-cache-entry cache key)))
    (when entry
      (let* ((rows (etaf-list-cache-rows cache key))
             (present (and song-id
                           (seq-some (lambda (row) (equal (plist-get row :id) song-id))
                                     rows)))
             (delta (if liked-p 1 -1))
             (total (max 0 (+ (or (etaf-list-cache-total cache key) 0) delta))))
        (cond
         ((and liked-p (not present))
          (let* ((queue (etaf-ncm--read app :queue))
                 (song (and (listp queue)
                            (seq-find (lambda (item) (equal (plist-get item :id) song-id))
                                      (plist-get queue :songs))))
                 (row (and song (car (etaf-ncm--song-rows (list song))))))
            (when row (setq rows (cons row rows)))))
         ((not liked-p)
          (setq rows (seq-remove (lambda (row) (equal (plist-get row :id) song-id)) rows))))
        (etaf-list-cache-put cache key rows total)
        (when (equal key (plist-get app :list-key))
          (etaf-ncm--write app :rows rows)
          (etaf-ncm--write app :list-total total)
          (etaf-ncm--refresh-slots app))
        ;; The backend list is the authority for order and exact totals.
        (etaf-ncm--load app key (etaf-ncm--browse-request app :liked) t
                        (equal key (plist-get app :list-key)))))))

(defun etaf-ncm-like (app &optional unlike)
  "Like the song playing in APP, or unlike it when UNLIKE is non-nil.
The heart flips before the backend answers; a failed request puts the
previous state back, and the reply reconciles it with measured facts."
  (let* ((status (etaf-ncm--read app :status))
         (song-id (plist-get status :song-id))
         (previous (etaf-ncm--flag-value app :liked)))
    (etaf-ncm--note app (if unlike "已取消喜欢" "已加入我喜欢的音乐"))
    (when (and song-id (plist-get app :liked-ids-loaded))
      (if unlike
          (remhash song-id (plist-get app :liked-ids))
        (puthash song-id t (plist-get app :liked-ids))))
    (etaf-ncm--optimistic-command-begin app '(:liked))
    (etaf-ncm--write app :liked-ref (not unlike))
    (etaf-ncm--sync-activity app)
    (etaf-ncm--call app (list :op (if unlike :unlike :like))
                    :on-ok (lambda (_data)
                             (etaf-ncm--optimistic-command-settle app)
                             (etaf-ncm--sync-liked-list app song-id (not unlike))
                             (etaf-ncm--request-status app))
                    :on-error (lambda (_message _hint _code)
                                (etaf-ncm--optimistic-command-settle app)
                                (when (and song-id (plist-get app :liked-ids-loaded))
                                  (if unlike
                                      (puthash song-id t (plist-get app :liked-ids))
                                    (remhash song-id (plist-get app :liked-ids))))
                                (etaf-ncm--write app :liked-ref previous)))))

(defconst etaf-ncm--queue-commands '(:play :next :previous :jump :stop :add)
  "Commands whose reply can move the queue, which is then reloaded.")

(defun etaf-ncm--optimistic-command-begin (app keys)
  "Record KEYS as the display a command is about to change in APP.
A status reply that left the backend before the command settled cannot show
its effect yet, so the fields stay protected until every in-flight command
answered.  Two overlapping commands union their fields, so the later one
cannot drop the earlier one's protection."
  (setf (plist-get app :optimistic-at) (float-time)
        (plist-get app :optimistic-keys)
        (if (> (or (plist-get app :commands-pending) 0) 0)
            (delete-dups (append keys (plist-get app :optimistic-keys)))
          (copy-sequence keys)))
  (setf (plist-get app :commands-pending)
        (1+ (or (plist-get app :commands-pending) 0))))

(defun etaf-ncm--optimistic-command-settle (app)
  "Mark one of APP's in-flight commands as answered.
The last command to settle releases the protected fields: every status
request sent from now on describes the state after all commands."
  (let ((pending (max 0 (1- (or (plist-get app :commands-pending) 0)))))
    (setf (plist-get app :commands-pending) pending)
    (when (zerop pending)
      (setf (plist-get app :optimistic-keys) nil))))

(defun etaf-ncm--optimistic-status (app update)
  "Publish UPDATE over APP's displayed playback status.
A transport command shows its local effect before the backend confirms it; the
reply then replaces that guess with measured facts."
  (etaf-ncm--write app :status
                   (funcall update
                            (copy-sequence (or (etaf-ncm--read app :status)
                                               (list))))))

(defun etaf-ncm--optimistic-command (app request)
  "Publish REQUEST's locally known effect in APP before its reply arrives."
  (pcase (plist-get request :op)
    (:toggle
     ;; The transport state is displayed through its retained source, so the
     ;; optimistic flip stays off the :status ref that repaints the view.
     (etaf-ncm--write app :state-ref
                      (if (eq (etaf-ncm--flag-value app :state) 'playing)
                          'paused
                        'playing)))
    (:stop
     (etaf-ncm--write app :state-ref 'stopped))
    (:play
     (let* ((ids (plist-get request :ids))
            (start (or (plist-get request :start) 1))
            (id (or (and ids (nth (1- start) ids))
                    (let ((target (plist-get request :target)))
                      (and (eq (plist-get target :kind) :song)
                           (plist-get target :id)))))
            ;; The picked row is already on screen: publish its name, artist
            ;; and length together with the marker, so the bar never shows
            ;; the previous track's text under the new song's marker.
            (row (and id
                      (seq-find (lambda (item)
                                  (and (eq (plist-get item :kind) :song)
                                       (equal (plist-get item :id) id)))
                                (etaf-ncm--read app :rows)))))
       (etaf-ncm--set-clock app 0)
       (etaf-ncm--write app :state-ref 'playing)
       (etaf-ncm--optimistic-status
        app (lambda (status)
              (setq status (plist-put status :state 'playing))
              (setq status (plist-put status :elapsed 0))
              (when id
                (setq status (plist-put status :song-id id))
                (when row
                  (setq status (plist-put status :title (plist-get row :name)))
                  (setq status (plist-put status :artist (plist-get row :subtitle)))
                  (when (plist-get row :ms)
                    (setq status (plist-put status :duration
                                            (round (/ (plist-get row :ms) 1000))))))
                (when ids
                  (setq status (plist-put status :queue-pos start))
                  (setq status (plist-put status :queue-count (length ids)))))
              status))
       (etaf-ncm--sync-playing app)))
    (:volume
     (etaf-ncm--write app :volume-ref (plist-get request :value)))
    (:shuffle
     (etaf-ncm--write app :shuffle-ref (plist-get request :on)))
    (:repeat
     (etaf-ncm--write app :repeat-ref (plist-get request :on)))
    (_ nil)))

(defun etaf-ncm--optimistic-status-keys (request)
  "Return the status fields REQUEST shows before its reply arrives."
  (pcase (plist-get request :op)
    ((or :toggle :stop) '(:state))
    (:play '(:state :song-id :elapsed :title :artist :duration :queue-pos :queue-count))
    (:volume '(:volume))
    (:shuffle '(:shuffle))
    (:repeat '(:repeat))
    (:seek '(:elapsed))
    (_ nil)))

(defvar etaf-ncm--player-owner nil
  "The client whose playback this Emacs started, or nil when none.
A play, skip or jump command hands the player to this Emacs; resuming
takes it back, and a stop releases it.  Exiting Emacs stops an owned
player synchronously, so mpv never outlives the Emacs that started it,
while playback started by another client (the CLI) is left alone.")

(defun etaf-ncm--own-player-for (app request)
  "Record whether REQUEST leaves APP's player owned by this Emacs.
See `etaf-ncm--player-owner' for the meaning of ownership."
  (pcase (plist-get request :op)
    ((or :play :next :previous :jump)
     (setq etaf-ncm--player-owner (etaf-ncm--client app)))
    (:toggle
     (when (etaf-ncm--playing-p app)
       (setq etaf-ncm--player-owner (etaf-ncm--client app))))
    (:stop
     (setq etaf-ncm--player-owner nil))))

(defun etaf-ncm--stop-owned-player ()
  "Stop the player this Emacs started and release it.
Runs synchronously because `kill-emacs' provides no event loop for an
asynchronous reply.  Return non-nil when an owned player was stopped."
  (when-let* ((owner etaf-ncm--player-owner))
    (setq etaf-ncm--player-owner nil)
    (etaf-ncm-cancel owner)
    (etaf-ncm--stop-synchronously owner)
    t))

(defun etaf-ncm--stop-player-on-exit ()
  "Stop an owned player when Emacs exits, so mpv is never left behind."
  (condition-case err
      (etaf-ncm--stop-owned-player)
    (error
     (display-warning 'etaf-ncm
                      (format "Stopping owned player on exit failed: %s"
                              (error-message-string err))
                      :debug))))

(defun etaf-ncm--command (app request message)
  "Send REQUEST for APP, showing MESSAGE and its local effect immediately.
The backend reply reconciles the optimistic state; only a command that can
move the queue reloads it."
  (etaf-ncm--optimistic-command-begin app
                                      (etaf-ncm--optimistic-status-keys request))
  (etaf-batch
    (etaf-ncm--note app message)
    (etaf-ncm--optimistic-command app request))
  (etaf-ncm--own-player-for app request)
  (etaf-ncm--call app request
                  :on-ok (lambda (_data)
                           (etaf-ncm--optimistic-command-settle app)
                           (etaf-batch
                             (etaf-ncm--request-status app)
                             (when (memq (plist-get request :op)
                                         etaf-ncm--queue-commands)
                               (etaf-ncm--request-queue app))))
                  :on-error (lambda (_message _hint _code)
                              (etaf-ncm--optimistic-command-settle app)
                              (etaf-ncm--request-status app))))

(defconst etaf-ncm--double-press-window 1.0
  "Seconds within which a second press on the same row counts as a double press.
The window is generous on purpose: publishing a selection can take a moment,
and the gesture must not depend on how long the previous press took.")

(defun etaf-ncm--press-row (app entry)
  "Select the row of ENTRY in APP, or play it when it was pressed twice.
ENTRY is a row plist with `:index' and `:row'.  A press on the
row that is already selected plays it: the gesture then does not depend on a
second press arriving inside a timing window, which a slow repaint can miss."
  (let* ((row (plist-get entry :row))
         (id (plist-get row :id))
         (now (float-time))
         (last (plist-get app :last-press))
         (selection (etaf-ncm--read app :selection))
         (index (max 0 (1- (or (plist-get entry :index) 1))))
         (delta (- index selection))
         (repeat-p (and last (equal (car last) id)
                        (< (- now (cdr last)) etaf-ncm--double-press-window))))
    (setf (plist-get app :last-press)
          (unless (or repeat-p (= index selection)) (cons id now)))
    (etaf-batch
      (if (or repeat-p (= index selection))
          (etaf-ncm-play app row)
        (progn
          (etaf-ncm-move-selection app delta)
          (etaf-ncm--note app (format "已选中：%s（再点一次播放）"
                                      (or (plist-get row :name) "这一行"))))))))

(defun etaf-ncm-press-row (app index)
  "Press library row INDEX (counting from 1) in APP.
Select the row, or play it when it is the selected row or was pressed twice in
quick succession; this is the gesture a click on a list row performs.  An
out-of-range INDEX signals `etaf-ncm-error'."
  (let ((row (nth (1- index) (etaf-ncm--read app :rows))))
    (unless row
      (signal 'etaf-ncm-error (list (format "没有第 %s 行" index))))
    (etaf-ncm--press-row app (list :row row :index index))))

(defun etaf-ncm-seek-to (app seconds)
  "Seek APP to the absolute position SECONDS.
The player bar's range component reports absolute positions, while the backend
seeks by offset: show the target immediately, then ask for the difference."
  (unless (numberp seconds)
    (signal 'etaf-ncm-error (list (format "进度目标必须是秒数：%S" seconds))))
  (let* ((current (etaf-ncm--clock app))
         (target (max 0 seconds))
         (last (plist-get app :seek-commit)))
    ;; A range press reports its commit once, but a duplicated pointer event
    ;; must not apply the same seek twice.
    (unless (and last (equal (car last) target)
                 (< (- (float-time) (cdr last)) 0.8))
      (plist-put app :seek-commit (cons target (float-time)))
      (etaf-ncm--set-clock app target)
      ;; Hold the exact pointed target: the relative command rounds to whole
      ;; seconds, which would leave the guard one second off it.
      (etaf-ncm--write app :seek-guard (cons (+ (float-time) 3.0) target))
      (etaf-ncm--command app (list :op :seek :seconds (round (- target current)))
                         (format "进度 %s%ss"
                                 (if (< target current) "-" "+")
                                 (abs (round (- target current))))))))

(defun etaf-ncm--target (app item)
  "Return the backend play target for ITEM inside APP."
  (cond
   ((null item) (or (etaf-ncm--read app :origin) '(:kind :daily)))
   ((listp item)
    (let ((kind (plist-get item :kind))
          (id (plist-get item :id)))
      (if (memq kind '(:song :playlist :album :artist :chart :podcast :episode))
          (list :kind kind :id id)
        (signal 'etaf-ncm-error (list (format "不能播放这一行：%S" item))))))
   ((numberp item) (list :kind :song :id item))
   ((and (stringp item) (not (string-empty-p (string-trim item))))
    (list :kind :query :id (string-trim item)))
   (t (signal 'etaf-ncm-error (list (format "不能播放：%S" item))))))

(defun etaf-ncm--target-label (app item)
  "Return a human label for ITEM in APP, used in the status line."
  (cond
   ((null item)
    (or (etaf-ncm--section-label (etaf-ncm--read app :section))
        (format "%s" (etaf-ncm--read app :origin))))
   ((listp item) (or (plist-get item :name) "选中项"))
   (t (format "%s" item))))

(defun etaf-ncm--item-id (item)
  "Return ITEM's song id when ITEM names a song."
  (when (and (listp item) (eq (plist-get item :kind) :song))
    (plist-get item :id)))

(defun etaf-ncm--item-name (item)
  "Return ITEM's display name."
  (cond ((listp item) (or (plist-get item :name) "这一项"))
        ((numberp item) (format "%s" item))
        (t (format "%s" item))))

;;; ---------------------------------------------------------------------------
;;; Login
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--normalize-phone-string (phone)
  "Strip optional `+86'/`0086' prefix, spaces and hyphens from PHONE."
  (let* ((trimmed (string-trim (format "%s" (or phone ""))))
         (stripped (if (string-match "\\`\\(?:\\+?86\\|0086\\)[ \t-]*\\([0-9][0-9 \t-]\\{4,\\}\\)\\'" trimmed)
                       (match-string 1 trimmed)
                     trimmed)))
    (replace-regexp-in-string "[ \t-]+" "" stripped)))

(defun etaf-ncm--login-phone (phone)
  "Return PHONE as a digits-only string, or signal `etaf-ncm-error'."
  (let ((text (etaf-ncm--normalize-phone-string phone)))
    (unless (string-match-p "\\`[0-9]\\{5,20\\}\\'" text)
      (signal 'etaf-ncm-error (list (format "手机号应是 5-20 位数字：%S" phone))))
    text))

(defun etaf-ncm--login-code (code)
  "Return CODE as a digits-only string, or signal `etaf-ncm-error'."
  (let ((text (string-trim (format "%s" (or code "")))))
    (unless (string-match-p "\\`[0-9]\\{3,8\\}\\'" text)
      (signal 'etaf-ncm-error (list (format "验证码应是 3-8 位数字：%S" code))))
    text))

(defun etaf-ncm--login-send (app phone done)
  "Ask the backend to text an SMS code to PHONE for APP.
DONE is called with (:ok) or (:error MESSAGE) after the visible state was
updated; the interactive flow uses it to ask for the code when it goes out."
  (let ((phone (etaf-ncm--login-phone phone)))
    (etaf-ncm--call
     app (list :op :login-sms :phone phone)
     :on-ok (lambda (_data)
              (etaf-ncm--note app (format "验证码已发到 %s：收到后输入验证码" phone))
              (when done (funcall done (list :ok))))
     :on-error (lambda (message _hint _code)
                 (when done (funcall done (list :error message)))))))

(defun etaf-ncm--login-finish (app phone code done)
  "Complete APP's sign-in with the SMS CODE sent to PHONE.
The backend stores the cookie and the account and libraries reload; DONE is
called with (:ok DATA) or (:error MESSAGE) at the end."
  (let ((phone (etaf-ncm--login-phone phone))
        (code (etaf-ncm--login-code code)))
    (etaf-ncm--note app "正在登录…（网易云要求安全验证时会弹出二维码，用手机 App 扫一下）")
    (etaf-ncm--call
     app (list :op :login-sms-code :phone phone :code code :timeout 240)
     :on-ok (lambda (data)
              (etaf-ncm--note app (format "登录成功：%s"
                                          (or (etaf-ncm--string (plist-get data :nick))
                                              phone)))
              (etaf-ncm-refresh app)
              (when done (funcall done (list :ok data))))
     :on-error (lambda (message _hint _code)
                 (when done (funcall done (list :error message)))))))


(defun etaf-ncm-activate-selection (app)
  "Play the row selected in APP."
  (when-let* ((row (etaf-ncm--selected-row app)))
    (etaf-ncm-play app row)))


;;; ---------------------------------------------------------------------------
;;; Detached state for callers and tests
;;; ---------------------------------------------------------------------------

(defun etaf-ncm-state (app)
  "Return APP's session state as a detached plist.
The snapshot is a copy: mutating it never changes the player.  Keys are
`:section', `:title', `:subtitle', `:mode', `:query', `:items' (the library
rows), `:visible' (the rows the scrolling canvas holds), `:selection',
`:page-size' (row budget, not a painted page), `:rows-total' (loaded count),
`:list-total' (backend total or the loaded count), `:queue-rows',
`:queue-start' (zero-based loaded window start),
`:lyric-rows' (display lines including translations), `:status', `:queue',
`:lyric', `:lyric-line', `:aside',
`:layout', `:pane', `:screen' (`library' or the full-page `now'),
`:now-mode' (`immersive' or `split'),
`:viewport-width' (the pixel canvas the player paints),
`:theme', `:account', `:downloads' (the local download registry; song rows in
`:items' and `:visible' carry `:downloaded'/`:download-level' when the file is
present), `:loading', `:error' and `:message'."
  (let* ((rows (etaf-ncm--read app :rows))
         (page (etaf-ncm--page-rows app))
         (status (let ((status (plist-put
                                (copy-sequence (or (etaf-ncm--read app :status) nil))
                                :elapsed (etaf-ncm--clock app))))
                   ;; Display flags live in their own retained sources; the
                   ;; snapshot reports the current reading, not the ref shape.
                   (dolist (pair etaf-ncm--flag-slots)
                     (setq status (plist-put status (car pair)
                                             (etaf-ncm--flag-value app (car pair)))))
                   status))
         (lyric (etaf-ncm--read app :lyric))
         (lines (plist-get lyric :lines))
         (index (and lines (etaf-ncm--lyric-index lines (etaf-ncm--clock app)))))
    (list :section (etaf-ncm--read app :section)
          :title (etaf-ncm--read app :title)
          :subtitle (etaf-ncm--read app :subtitle)
          :mode (etaf-ncm--read app :mode)
          :query (etaf-ncm--read app :query)
          :items (mapcar (lambda (row) (etaf-ncm--decorate-row app row)) rows)
          :visible (mapcar (lambda (row) (etaf-ncm--decorate-row app row)) (nth 0 page))
          :selection (etaf-ncm--read app :selection)
          :page-size (etaf-ncm--read app :page-size)
          :viewport-width
          (let ((runtime (and (buffer-live-p (plist-get app :buffer))
                              (etaf-runtime-for-buffer (plist-get app :buffer)))))
            (and runtime (etaf-runtime-mounted-p runtime)
                 (car (etaf-runtime-viewport runtime))))
          :rows-total (length rows)
          :list-total (etaf-ncm--read app :list-total)
          :queue-rows (etaf-ncm--read app :queue-rows)
          :queue-start (etaf-ncm--queue-window-start app)
          :lyric-rows (etaf-ncm--read app :lyric-rows)
          :status (and status (copy-sequence status))
          :queue (let ((queue (etaf-ncm--read app :queue)))
                   (when queue
                     (list :count (plist-get queue :count)
                           :pos (plist-get queue :pos)
                           :current (nth (max 0 (1- (or (plist-get queue :pos) 0)))
                                         (etaf-ncm--list (plist-get queue :songs)))
                           :songs (mapcar #'copy-sequence
                                          (etaf-ncm--list (plist-get queue :songs))))))
          :lyric (and lyric
                      (list :id (plist-get lyric :id)
                            :lines (length lines)
                            :index (and index (1+ index))
                            :line (and lines index (cdr (nth index lines)))
                            :loading (plist-get lyric :loading)))
          :lyric-line (and lines index (cdr (nth index lines)))
          :aside (etaf-ncm--read app :aside)
          :layout (etaf-ncm--read app :layout)
          :pane (etaf-ncm--read app :pane)
          :screen (etaf-ncm--read app :screen)
          :now-mode (etaf-ncm--read app :now-mode)
          :theme (etaf-ncm--read app :theme)
          :account (let ((account (etaf-ncm--read app :account)))
                     (and account (copy-sequence account)))
          :downloads (let (entries)
                       (maphash (lambda (_id entry)
                                  (push (copy-sequence entry) entries))
                                (plist-get app :downloads))
                       (nreverse entries))
          :loading (etaf-ncm--read app :loading)
          :error (etaf-ncm--read app :error)
          :message (etaf-ncm--read app :message))))


(setq etaf-ncm--sync-activity-fn 'etaf-ncm--sync-activity)

(provide 'etaf-ncm-model)
;;; etaf-ncm-model.el ends here
