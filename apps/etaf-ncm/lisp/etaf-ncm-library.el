;;; etaf-ncm-library.el --- Library loading, caching and playback sync -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Library browsing, search, snapshot caching, playback status polling, queue
;; and lyric fetching, and cover-art synchronization for `etaf-ncm'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ncm-cache)
(require 'etaf-ncm-service)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-layout)
(require 'etaf-ncm-state)

;;; ---------------------------------------------------------------------------
;;; Library loading
;;; ---------------------------------------------------------------------------

(defun etaf-ncm--section-label (section)
  "Return the sidebar label of SECTION, or nil."
  (seq-some (lambda (group)
              (when-let* ((entry (assq section (cdr group))))
                (nth 1 entry)))
            etaf-ncm-sections))

(defun etaf-ncm-locate (app section)
  "Show library SECTION in APP and load its rows.
SECTION is one of the keys in `etaf-ncm-sections'.  A cached list is shown at
once without I/O; the periodic scheduler refreshes it in the background.
Only a list absent from memory and the previous-run snapshot needs a backend
load. A late reply warms its own cache without replacing another library.
Unknown SECTION signals `etaf-ncm-error'."
  (unless (and (symbolp section) (or (eq section :search)
                                     (etaf-ncm--section-label section)))
    (signal 'etaf-ncm-error (list (format "Unknown library: %S" section))))
  (let* ((key (list :browse section))
         (same-p (equal key (plist-get app :list-key))))
    (when (plist-get app :list-key)
      (puthash (plist-get app :list-key) (etaf-ncm--list-position app)
               (plist-get app :list-positions)))
    (etaf-batch
      (etaf-ncm--write app :mode 'browse)
      (etaf-ncm--write app :pane 'list)
      (etaf-ncm--write app :section section)
      (etaf-ncm--write app :title (or (etaf-ncm--section-label section) "音乐库"))
      (etaf-ncm--write app :subtitle (or (cdr (assq section etaf-ncm--section-subtitles)) ""))
      (etaf-ncm--write app :origin (list :kind section))
      (setf (plist-get app :list-key) key)
      (etaf-ncm--show-cached-list app key same-p))
    ;; Cache hits do no process creation or disk I/O. The existing periodic
    ;; scheduler alone revalidates/warm-loads libraries after publication.
    (unless (etaf-ncm--list-entry app key)
      (etaf-ncm--load app key (etaf-ncm--browse-request app section) nil same-p))))

(defun etaf-ncm-search (app keyword &optional scope)
  "Search KEYWORD in APP and show the matches.
SCOPE is `song' (default) or `playlist'.  An empty KEYWORD signals
`etaf-ncm-error' instead of querying the backend."
  (let* ((keyword (string-trim (or keyword "")))
         (scope (or scope 'song)))
    (when (string-empty-p keyword)
      (signal 'etaf-ncm-error '("搜索关键词不能为空")))
    (let ((key (list :search keyword scope))
          (request (list :op :search :keyword keyword
                         :scope scope
                         ;; The same depth a library browse loads: a page
                         ;; sized to the window leaves nothing to scroll, so a
                         ;; search showing every match in the first frame has
                         ;; no way to reach the rest of them.  The search API
                         ;; answers nothing past a hundred, so that is the cap:
                         ;; asking for more returned an empty list.
                         :limit (min 100
                                     (max etaf-ncm-list-limit etaf-ncm-fetch-limit
                                          (* 3 (etaf-ncm--read app :page-size))))
                         :resource (if (eq scope 'playlist) :playlists :songs)))
          (same-p (equal (list :search keyword scope)
                         (plist-get app :list-key))))
      (etaf-batch
        (etaf-ncm--write app :mode 'search)
        (etaf-ncm--write app :section :search)
        (etaf-ncm--write app :query keyword)
        (etaf-ncm--write app :title "搜索结果")
        (etaf-ncm--write app :subtitle (format "关键词：%s" keyword))
        (etaf-ncm--write app :origin nil)
        (setf (plist-get app :list-key) key)
        (etaf-ncm--show-cached-list app key same-p))
      (etaf-ncm--load app key request (and (etaf-ncm--list-entry app key) t)
                      same-p))))

(defun etaf-ncm--browse-request (app section)
  "Return the backend browse REQUEST for APP's SECTION."
  (list :op :browse :resource section
        :limit (max etaf-ncm-list-limit etaf-ncm-fetch-limit
                    (* 3 (etaf-ncm--read app :page-size)))))

(defun etaf-ncm--list-entry (app key)
  "Return APP's cached library list for KEY, or nil."
  (etaf-list-cache-entry (plist-get app :list-cache) key))

(defun etaf-ncm--store-list (app key rows total)
  "Cache ROWS and TOTAL for KEY in APP, coalescing a later disk snapshot."
  (etaf-list-cache-put (plist-get app :list-cache) key rows total)
  (when (and (plist-get app :cache-file) (not (plist-get app :cache-save-timer)))
    (setf (plist-get app :cache-save-timer)
          (run-at-time 2 nil (lambda () (etaf-ncm--save-cache app))))))

(defun etaf-ncm--save-cache (app)
  "Persist APP's sidebar lists outside the navigation/publication path."
  (when-let* ((timer (plist-get app :cache-save-timer))) (cancel-timer timer))
  (setf (plist-get app :cache-save-timer) nil)
  (when-let* ((file (plist-get app :cache-file)))
    (let (entries)
      (dolist (section (apply #'append (mapcar #'cdr etaf-ncm-sections)))
        (let* ((key (list :browse (car section)))
               (entry (etaf-ncm--list-entry app key)))
          (when entry (push (append (list :key key) entry) entries))))
      (condition-case error
          (etaf-ncm--cache-write file (plist-get app :cache-identity) entries)
        (error (message "音乐库缓存未保存：%s" (error-message-string error)))))))

(defun etaf-ncm--restore-cache (app)
  "Hydrate APP before mounting; invalid snapshots never delay a cold load."
  (dolist (entry (etaf-ncm--cache-read (plist-get app :cache-file)
                                     (plist-get app :cache-identity)))
    (when (proper-list-p entry)
      (let ((key (plist-get entry :key)) (rows (plist-get entry :rows))
            (total (plist-get entry :total)) (at (plist-get entry :at)))
        (when (and (proper-list-p key) (= (length key) 2)
                   (eq (car key) :browse) (etaf-ncm--section-label (cadr key))
                   (proper-list-p rows) (<= (length rows) 10000)
                   (cl-every (lambda (row)
                               (and (proper-list-p row) (stringp (plist-get row :name))
                                    (memq (plist-get row :kind)
                                          '(:song :playlist :album :artist :chart :podcast :episode)))) rows)
                   (numberp total) (>= total 0) (numberp at) (>= at 0))
          (etaf-list-cache-put (plist-get app :list-cache) key rows total :at at)))))
  (when (etaf-ncm--list-entry app '(:browse :daily))
    (setf (plist-get app :list-key) '(:browse :daily))
    (etaf-ncm--show-cached-list app '(:browse :daily) nil)))

(defun etaf-ncm--list-position (app)
  "Capture APP's selection and viewport by song/resource identity."
  (let* ((rows (etaf-ncm--read app :rows))
         (selected (etaf-ncm--read app :selection)))
    (list :selection selected
          :window-start (etaf-ncm--read app :window-start)
          :selected (list (plist-get (nth selected rows) :kind)
                          (plist-get (nth selected rows) :id)))))

(defun etaf-ncm--restore-position (app position)
  "Restore POSITION in APP, following identities through inserted/reordered rows."
  (let* ((rows (etaf-ncm--read app :rows))
         (locate (lambda (key fallback)
                   (or (and (cadr key)
                            (cl-position-if
                             (lambda (row) (equal key (list (plist-get row :kind) (plist-get row :id)))) rows))
                       fallback 0)))
         (selection (max 0 (min (max 0 (1- (length rows)))
                                (funcall locate (plist-get position :selected)
                                         (plist-get position :selection)))))
         (page (max 1 (or (etaf-ncm--read app :page-size) etaf-ncm-page-size)))
         (raw-win (etaf-ncm--clamp-window-start
                   app (or (plist-get position :window-start) 0)))
         (win-start (cond ((< selection raw-win) selection)
                          ((>= selection (+ raw-win page))
                           (max 0 (- (1+ selection) page)))
                          (t raw-win))))
    (etaf-ncm--write app :selection selection)
    (etaf-ncm--write app :window-start win-start)
    (etaf-ncm--write app :slot-start (etaf-ncm--slot-start-for app win-start))
    (etaf-ncm--request-list-scroll app win-start)))

(defun etaf-ncm--show-cached-list (app key keep-position-p)
  "Show APP's cached rows for KEY when one exists, without a loading state.
KEEP-POSITION-P leaves the reader where they are, for a refresh of the list
they are already looking at."
  (let ((entry (etaf-ncm--list-entry app key)))
    (etaf-batch
      (etaf-ncm--write app :rows (plist-get entry :rows))
      (etaf-ncm--write app :list-total (or (plist-get entry :total) 0))
      (if keep-position-p
          (etaf-ncm--clamp-list-position app)
        (etaf-ncm--restore-position app (gethash key (plist-get app :list-positions))))
      (etaf-ncm--write app :loading nil)
      (etaf-ncm--refresh-slots app))))

(defun etaf-ncm--clamp-list-position (app)
  "Keep APP's selection and page inside its current rows."
  (let* ((total (length (etaf-ncm--read app :rows)))
         (prev-win (or (etaf-ncm--read app :window-start) 0))
         (win-start (etaf-ncm--clamp-window-start app prev-win)))
    (etaf-ncm--write app :selection
                     (max 0 (min (max 0 (1- total))
                                 (etaf-ncm--read app :selection))))
    (etaf-ncm--write app :window-start win-start)
    (etaf-ncm--write app :slot-start (etaf-ncm--slot-start-for app win-start))
    (unless (= win-start prev-win)
      (etaf-ncm--request-list-scroll app win-start))
    (etaf-ncm--refresh-slots app)))

(defun etaf-ncm--load (app key request &optional background keep-position-p)
  "Deduplicate REQUEST under KEY and publish only changed visible data.
BACKGROUND never blanks a cached list. KEEP-POSITION-P follows the selected
resource and viewport through inserts or reordering. Replies for other keys
only warm the cache; disposal invalidates all request tokens."
  (let* ((pending (plist-get app :list-in-flight))
         (cache (plist-get app :list-cache))
         (kind (or (plist-get request :resource) (plist-get request :op))))
    (unless (or background (etaf-ncm--list-entry app key))
      (etaf-ncm--write app :loading t)
      (etaf-ncm--write app :error nil))
    (unless (gethash key pending)
      (let* ((token (list key))
             (finish (lambda ()
                       (when (eq token (gethash key pending))
                         (remhash key pending)
                         (etaf-list-cache-set-busy cache (> (hash-table-count pending) 0))
                         (not (plist-get app :disposed))))))
        (puthash key token pending)
        (etaf-list-cache-set-busy cache t)
        (etaf-ncm--call
         app request :quiet t
         :on-ok
         (lambda (data)
           (when (funcall finish)
             (let* ((rows (etaf-ncm--library-rows kind data))
                    (total (or (etaf-ncm--parse-number (plist-get data :total)) (length rows)))
                    (changed (not (etaf-list-cache-unchanged-p cache key rows total))))
               (if changed (etaf-ncm--store-list app key rows total)
                 (etaf-list-cache-touch cache key))
               (etaf-list-cache-note-success cache)
               (when (equal key (plist-get app :list-key))
                 (etaf-batch
                   (when changed
                     (let ((position (and (or background keep-position-p)
                                          (etaf-ncm--list-position app))))
                       (etaf-ncm--write app :rows rows)
                       (etaf-ncm--write app :list-total total)
                       (etaf-ncm--restore-position app position)))
                   (etaf-ncm--write app :loading nil)
                   (when changed (etaf-ncm--refresh-slots app))
                   (unless background
                     (etaf-ncm--note app (format "%s · %d 项" (etaf-ncm--read app :title) (length rows)))))))))
         :on-error
         (lambda (message _hint code)
           (when (funcall finish)
             (etaf-list-cache-note-failure cache code)
             (when (equal key (plist-get app :list-key))
               (etaf-ncm--write app :loading nil)
               (unless background
                 ;; Not `etaf-ncm--note': the failure must raise the banner,
                 ;; not clear it.
                 (etaf-ncm--write app :error message)
                 (etaf-ncm--write app :message message))))))))))

(defun etaf-ncm--cache-visible-p (app)
  "Return non-nil when APP's buffer can be seen, or the session is headless.
A mounted player that no window shows pauses its background library refresh:
nobody is looking at it, so the network can wait until it is shown again."
  (let ((buffer (plist-get app :buffer)))
    (or (null buffer)
        (and (buffer-live-p buffer)
             (get-buffer-window buffer t)))))

(defun etaf-ncm--background-list (app now)
  "Return the (KEY . REQUEST) APP should refresh in the background, or nil.
The stalest cached list is refreshed first; when every sidebar list is still
fresh, one not-yet-cached list is warmed so opening it can use the cache.
`etaf-list-cache' owns that order, the freshness interval and the quiet period
after the session starts; this function only maps a section to its request."
  (when (and etaf-ncm-prefetch-libraries
             (etaf-ncm--cache-visible-p app)
             (not (etaf-ncm--read app :loading)))
    (let* ((sections (mapcar #'car (apply #'append (mapcar #'cdr etaf-ncm-sections))))
           (pairs (mapcar (lambda (section) (cons (list :browse section) section))
                          sections))
           (key (etaf-list-cache-next (plist-get app :list-cache)
                                      (mapcar #'car pairs)
                                      now etaf-ncm-library-refresh-interval)))
      (when key
        (let ((section (cdr (assq key pairs))))
          (cons key (list :request (etaf-ncm--browse-request app section))))))))

(defun etaf-ncm--refresh-background-list (app now)
  "Start one stale background library refresh for APP, when one is due."
  (when-let* ((next (etaf-ncm--background-list app now)))
    (etaf-list-cache-set-busy (plist-get app :list-cache) t)
    (etaf-ncm--load app (car next) (plist-get (cdr next) :request) t)))

(defun etaf-ncm--library-rows (kind data)
  "Map backend DATA of KIND into library rows."
  (pcase kind
    ((or :daily :liked :fm :recent :search :songs)
     (etaf-ncm--song-rows (plist-get data :songs)))
    (:playlists (etaf-ncm--playlist-rows (plist-get data :playlists)))
    (:charts (etaf-ncm--chart-rows (plist-get data :charts)))
    (:albums (etaf-ncm--album-rows (plist-get data :albums)))
    (:artists (etaf-ncm--artist-rows (plist-get data :artists)))
    (:podcasts (etaf-ncm--podcast-rows (plist-get data :podcasts)))
    (_ nil)))

(defun etaf-ncm--song-rows (songs)
  "Return SONG plists as playable rows."
  (cl-loop for song in (etaf-ncm--list songs)
           for id = (etaf-ncm--parse-number (plist-get song :id))
           when id
           collect (list :kind :song
                         :id id
                         :name (etaf-ncm--string (plist-get song :name))
                         :subtitle (etaf-ncm--string (plist-get song :artist))
                         :meta (etaf-ncm--string (plist-get song :album))
                         :badge (if (eq t (plist-get song :vip)) "VIP" nil)
                         :right (etaf-ncm--format-duration
                                 (etaf-ncm--parse-number (plist-get song :ms)))
                         :ms (etaf-ncm--parse-number (plist-get song :ms))
                         :plays (etaf-ncm--parse-number (plist-get song :plays)))))

(defun etaf-ncm--playlist-rows (playlists)
  "Return PLAYLIST plists as rows that play the whole list."
  (cl-loop for playlist in (etaf-ncm--list playlists)
           for id = (etaf-ncm--parse-number (plist-get playlist :id))
           when id
           collect (list :kind :playlist
                         :id id
                         :name (etaf-ncm--string (plist-get playlist :name))
                         :subtitle (etaf-ncm--string (plist-get playlist :creator))
                         :meta (format "%s 首"
                                       (or (etaf-ncm--parse-number
                                            (plist-get playlist :count)) 0))
                         :badge (cond ((eq t (plist-get playlist :sub)) "收藏")
                                      ((etaf-ncm--parse-number
                                        (plist-get playlist :special)) "喜欢")
                                      (t nil))
                         :right "")))

(defun etaf-ncm--chart-rows (charts)
  "Return CHART plists as rows that play the whole chart."
  (cl-loop for chart in (etaf-ncm--list charts)
           for id = (etaf-ncm--parse-number (plist-get chart :id))
           when id
           collect (list :kind :chart
                         :id id
                         :name (etaf-ncm--string (plist-get chart :name))
                         :subtitle (etaf-ncm--string (plist-get chart :freq))
                         :meta (format "%s 首"
                                       (or (etaf-ncm--parse-number
                                            (plist-get chart :count)) 0))
                         :badge nil :right "")))

(defun etaf-ncm--album-rows (albums)
  "Return ALBUM plists as rows that play the whole album."
  (cl-loop for album in (etaf-ncm--list albums)
           for id = (etaf-ncm--parse-number (plist-get album :id))
           when id
           collect (list :kind :album
                         :id id
                         :name (etaf-ncm--string (plist-get album :name))
                         :subtitle (etaf-ncm--string (plist-get album :artist))
                         :meta (format "%s 首"
                                       (or (etaf-ncm--parse-number
                                            (plist-get album :size)) 0))
                         :badge nil :right "")))

(defun etaf-ncm--artist-rows (artists)
  "Return ARTIST plists as rows that play the artist's popular songs."
  (cl-loop for artist in (etaf-ncm--list artists)
           for id = (etaf-ncm--parse-number (plist-get artist :id))
           when id
           collect (list :kind :artist
                         :id id
                         :name (etaf-ncm--string (plist-get artist :name))
                         :subtitle "歌手"
                         :meta (format "%s 张专辑"
                                       (or (etaf-ncm--parse-number
                                            (plist-get artist :albums)) 0))
                         :badge nil :right "")))

(defun etaf-ncm--podcast-rows (podcasts)
  "Return PODCAST plists as rows that play the latest episodes."
  (cl-loop for podcast in (etaf-ncm--list podcasts)
           for id = (etaf-ncm--parse-number (plist-get podcast :id))
           when id
           collect (list :kind :podcast
                         :id id
                         :name (etaf-ncm--string (plist-get podcast :name))
                         :subtitle (etaf-ncm--string (plist-get podcast :dj))
                         :meta (format "%s 期"
                                       (or (etaf-ncm--parse-number
                                            (plist-get podcast :episodes)) 0))
                         :badge nil :right "")))


;;; ---------------------------------------------------------------------------
;;; Playback status, queue and lyric
;;; ---------------------------------------------------------------------------

(defun etaf-ncm-refresh (app)
  "Reload APP's library, playback status, queue and account.
The library reload refreshes the list the view already shows, so the reader's
position is kept; a mounted player fits its layout and row budgets to its
viewport separately."
  (etaf-ncm--write app :error nil)
  (setf (plist-get app :polled-at) 0)
  (if (eq (etaf-ncm--read app :mode) 'search)
      (let* ((query (etaf-ncm--read app :query))
             (key (list :search query 'song)))
        (setf (plist-get app :list-key) key)
        (etaf-ncm--load app key
                        (list :op :search :keyword query :scope 'song
                              :resource :songs
                              :limit (max etaf-ncm-fetch-limit
                                          (* 3 (etaf-ncm--read app :page-size))))
                        (and (etaf-ncm--list-entry app key) t) t))
    (let* ((section (etaf-ncm--read app :section))
           (key (list :browse section)))
      (setf (plist-get app :list-key) key)
      (etaf-ncm--load app key (etaf-ncm--browse-request app section)
                      (and (etaf-ncm--list-entry app key) t) t)))
  (etaf-ncm--request-status app)
  (etaf-ncm--request-liked-ids app)
  (etaf-ncm--request-downloads app)
  (etaf-ncm--request-queue app)
  (etaf-ncm--request-account app))

(defun etaf-ncm--request-liked-ids (app)
  "Load APP's liked-song id table when it is missing or old.
The backend status carries no like field, so the table is what lets the
player show a filled heart for a song in the liked library."
  (when (or (not (plist-get app :liked-ids-loaded))
            (> (- (float-time) (or (plist-get app :liked-ids-at) 0))
               etaf-ncm-library-refresh-interval))
    (etaf-ncm--call
     app (list :op :liked-ids) :quiet t
     :on-ok (lambda (data)
              (let ((table (make-hash-table :test 'eql)))
                (dolist (id (etaf-ncm--list (plist-get data :ids)))
                  (let ((number (etaf-ncm--parse-number id)))
                    (when number (puthash number t table))))
                (setf (plist-get app :liked-ids) table
                      (plist-get app :liked-ids-loaded) t
                      (plist-get app :liked-ids-at) (float-time))
                (etaf-ncm--reflect-liked app))))))

(defun etaf-ncm--request-downloads (app)
  "Load APP's local download registry.
The backend owns the registry (a successful `download' registers its file), so
this asks for the current truth instead of reading the state directory; a file
deleted outside the player simply stops being listed."
  (etaf-ncm--call
   app (list :op :downloads) :quiet t
   :on-ok (lambda (data)
            (let ((table (make-hash-table :test 'eql)))
              (dolist (entry (etaf-ncm--list (plist-get data :downloads)))
                (let ((id (etaf-ncm--parse-number (plist-get entry :id))))
                  (when id (puthash id entry table))))
              (setf (plist-get app :downloads) table
                    (plist-get app :downloads-loaded) t
                    (plist-get app :downloads-at) (float-time))
              (etaf-ncm--refresh-slots app)))))


(defun etaf-ncm--reflect-liked (app)
  "Refresh APP's displayed like state from its liked-id table."
  (let* ((status (etaf-ncm--read app :status))
         (song-id (plist-get status :song-id)))
    (when (and status song-id)
      (let ((liked (and (gethash song-id (plist-get app :liked-ids)) t)))
        (unless (equal liked (etaf-ncm--flag-value app :liked))
          (etaf-ncm--write app :liked-ref liked))))))

(defun etaf-ncm--request-account (app)
  "Load APP's account display name."
  (etaf-ncm--call app (list :op :session)
                  :on-ok (lambda (data)
                           (etaf-ncm--write app :account
                                            (list :nick (etaf-ncm--string (plist-get data :nick))
                                                  :uid (etaf-ncm--parse-number (plist-get data :uid))
                                                  :vip (plist-get data :vip)
                                                  :logged-in (eq t (plist-get data :loggedIn)))))))

(defun etaf-ncm--request-status (app &optional quiet)
  "Ask the backend for APP's playback truth.
When QUIET is non-nil (periodic background polls and post-command
reconciliation), transient failures do not paint a sticky error banner.
The reply carries the position measured when the backend answered, so the
round trip is added back before publishing it: without that the lyric line and
the progress bar run one backend latency behind the song."
  (setf (plist-get app :status-in-flight) t
        (plist-get app :requested-at) (float-time))
  (let ((requested-at (plist-get app :requested-at))
        ;; A request sent while a command was unsettled cannot show that
        ;; command's effect yet: carry the fields it published so this reply
        ;; cannot move them back, even when it arrives after the command
        ;; settled.  A request sent before the command is covered by
        ;; `:optimistic-at' below.
        (protected (and (> (or (plist-get app :commands-pending) 0) 0)
                        (copy-sequence (plist-get app :optimistic-keys)))))
    (etaf-ncm--call
     app (list :op :status) :quiet quiet
     :on-ok (lambda (data)
              (let* ((now (float-time))
                     (trip (- now (or requested-at now)))
                     (status (etaf-ncm--normalize-status data))
                     (elapsed (or (plist-get status :elapsed) 0)))
                (setf (plist-get app :status-in-flight) nil
                      (plist-get app :polled-at) now
                      (plist-get app :last-tick) now)
                (etaf-ncm--apply-status
                 app (plist-put status :elapsed (+ elapsed trip))
                 requested-at protected)))
     :on-error (lambda (_message _hint _code)
                 (setf (plist-get app :status-in-flight) nil
                       (plist-get app :polled-at) (float-time))))))

(defun etaf-ncm--apply-status (app status &optional requested-at protected)
  "Publish STATUS and fetch the lyric when the song changed.
A reply that only moves the position is displayed through
`etaf-ncm--set-clock', so a playing second does not republish the view; a
reply that carries new playback facts publishes `:status'.  A reply that left
the backend before the user's last command keeps that command's display for
the fields it changed, so the bar does not jump back and forth.  REQUESTED-AT
is when the answered status request was sent, and PROTECTED the fields a
still-unsettled command published when that request was sent."
  (etaf-batch
  (let* ((previous (etaf-ncm--read app :status))
         (song-id (plist-get status :song-id))
         (lyric (etaf-ncm--read app :lyric))
         (stale-p (or protected
                      (and requested-at
                           (let ((optimistic-at (plist-get app :optimistic-at)))
                             (and optimistic-at (< requested-at optimistic-at))))))
         (protected (or protected (and stale-p (plist-get app :optimistic-keys))))
         (elapsed (or (plist-get status :elapsed) 0)))
    ;; A status reply older than the user's last command still describes the
    ;; old playback facts.  Keep the command's optimistic display for the
    ;; fields it changed until its own follow-up status confirms them.
    (when stale-p
      (dolist (key protected)
        (setq status (plist-put status key (plist-get previous key)))
        (when (eq key :elapsed)
          (setq elapsed (or (plist-get previous :elapsed) elapsed)))))
    ;; A seek that mpv has not applied yet must not drag the bar back: keep
    ;; showing the requested target until the backend reaches it or the guard
    ;; expires.
    (let ((guard (etaf-ncm--read app :seek-guard)))
      (when guard
        (let ((until (car guard)) (target (cdr guard)))
          (cond ((and (< (float-time) until)
                      (> (abs (- (or elapsed 0) target)) 0.6))
                 (setq elapsed target)
                 (setq status (plist-put status :elapsed target)))
                ((or (>= (float-time) until)
                     (<= (abs (- (or elapsed 0) target)) 0.6))
                 (etaf-ncm--write app :seek-guard nil))))))
    ;; The backend status carries no like state: the session's liked-id table
    ;; decides it once it arrived, and the same-song fallback covers the
    ;; window before that.
    (setq status (plist-put status :liked
                            (cond ((plist-get app :liked-ids-loaded)
                                   (and song-id
                                        (gethash song-id (plist-get app :liked-ids))
                                        t))
                                  (previous
                                   (and (equal song-id (plist-get previous :song-id))
                                        (plist-get previous :liked))))))
    (if (etaf-ncm--status-steady-p previous status)
        (progn
          ;; Only the volatile fields moved: update the retained flag Hosts and
          ;; the clock instead of republishing the whole view.
          (etaf-ncm--sync-flags app status protected)
          (etaf-ncm--set-clock app elapsed))
      (etaf-ncm--set-clock app elapsed)
      (etaf-ncm--sync-flags app status protected)
      (etaf-ncm--write app :status status))
    ;; A song change moves the list's play marker; the status stays the source
    ;; of truth, so publish the new id even when no list reply arrives.
    (etaf-ncm--sync-playing app)
    (etaf-ncm--sync-activity app)
    ;; Queue metadata often arrives before status, and its position can lag
    ;; playback.  Select the art again from playback truth without waiting for
    ;; another queue round trip (including the first status of a session).
    (when (and song-id (not (equal song-id (plist-get app :cover-requested-id))))
      (etaf-ncm--request-cover
       app (etaf-ncm--queue-current-song app (etaf-ncm--read app :queue))))
    (when (and song-id (not (equal song-id (plist-get lyric :id))))
      (etaf-ncm--request-lyric app song-id))
    (when (and previous
               (or (not (equal (plist-get status :queue-pos)
                               (plist-get previous :queue-pos)))
                   (and (plist-get previous :song-id) song-id
                        (not (equal song-id (plist-get previous :song-id))))))
      (etaf-ncm--request-queue app t)))))

(defun etaf-ncm--status-flag (value)
  "Read a boolean or numeric status flag VALUE supplied by the backend."
  (or (eq value t) (and (numberp value) (> value 0))
      (and (stringp value) (member (downcase value) '("true" "1" "yes")))))

(defun etaf-ncm--status-quality (data)
  "Return DATA's supplied quality label, or nil when no hint was reported."
  (let ((quality (string-trim (etaf-ncm--string (plist-get data :quality))))
        (bitrate (plist-get data :bitrate))
        (hint (string-trim (etaf-ncm--string (plist-get data :vip_hint)))))
    (cond ((or (etaf-ncm--status-flag (plist-get data :lossless))
               (member (downcase quality) '("lossless" "flac" "无损"))) "无损")
          ((not (string-empty-p quality)) quality)
          ((and bitrate (not (string-empty-p (etaf-ncm--string bitrate))))
           (let ((number (etaf-ncm--parse-number bitrate)))
             (if number
                 (format "%g kbps" (if (> number 1000) (/ number 1000.0) number))
               (etaf-ncm--string bitrate))))
          ((not (string-empty-p hint)) hint)
          ((etaf-ncm--status-flag (plist-get data :vip)) "VIP"))))

(defun etaf-ncm--normalize-status (data)
  "Return the backend playback DATA as the player's status plist."
  (let* ((position (etaf-ncm--string (plist-get data :queue_pos)))
         (parts (split-string position "/" t)))
    (list :title (etaf-ncm--string (plist-get data :title))
          :artist (etaf-ncm--string (plist-get data :artist))
          :song-id (etaf-ncm--parse-number (plist-get data :song_id))
          :state (intern (or (etaf-ncm--string (plist-get data :state)) "idle"))
          :elapsed (or (etaf-ncm--parse-number (plist-get data :elapsed)) 0)
          :duration (or (etaf-ncm--parse-number (plist-get data :duration)) 0)
          :volume (or (etaf-ncm--parse-number (plist-get data :volume)) 0)
          :vip (and (etaf-ncm--status-flag (plist-get data :vip)) t)
          :quality (etaf-ncm--status-quality data)
          :queue-pos (or (etaf-ncm--parse-number (car parts)) 0)
          :queue-count (or (etaf-ncm--parse-number (cadr parts)) 0)
          :shuffle (etaf-ncm--truthy-string-p (plist-get data :shuffle))
          :repeat (etaf-ncm--truthy-string-p (plist-get data :repeat))
          ;; The source mpv plays: the meter decodes the same file or stream
          ;; so the page's spectrum follows the audio, not a canned loop.
          :source (etaf-ncm--string (plist-get data :path))
          :as-of (etaf-ncm--string (plist-get data :as_of)))))

(defun etaf-ncm--cover-file (id)
  "Return the local cover-art cache path for song ID."
  (expand-file-name (format "covers/%s" id) etaf-ncm-state-directory))

(defun etaf-ncm--request-cover (app song)
  "Load SONG's cover art for APP when the playing song changed.
The previous art stays on screen until the new one is ready, so a cover-to-
cover switch never flashes a differently sized placeholder.  A song without a
cover URL clears it immediately, and a failed download clears it only when it
still belongs to the song that asked for it.  A file already in the media
cache (or at the song's deterministic path) is published without a request."
  (let ((id (plist-get song :id)))
    (when (and id (not (equal id (plist-get app :cover-requested-id))))
      (setf (plist-get app :cover-requested-id) id)
      (let* ((url (plist-get song :cover))
             (file (and id (etaf-ncm--cover-file id)))
             (cache (plist-get app :media-cache))
             (cached (and (stringp url) (not (string-empty-p url))
                          (or (etaf-ncm-cache-cover cache id url)
                              ;; Adopt art downloaded before the index existed;
                              ;; an indexed entry with another URL must reload.
                              (and (null (etaf-ncm-cache-cover-record cache id))
                                   (file-readable-p file)
                                   (progn (etaf-ncm-cache-put-cover cache id url file)
                                          file))))))
        (cond
         (cached (etaf-ncm--publish-cover app cached))
         ((and id (stringp url) (not (string-empty-p url)))
          (let ((dir (file-name-directory file)))
            (unless (file-directory-p dir)
              (condition-case err
                  (make-directory dir t)
                (file-error
                 (display-warning 'etaf-ncm
                                  (format "Cover directory creation failed: %s"
                                          (error-message-string err))
                                  :debug)))))
          (etaf-ncm--call
           app (list :op :cover :id id :file file) :quiet t
           :on-ok (lambda (data)
                    (let ((saved (plist-get data :file)))
                      (when (and (stringp saved) (file-readable-p saved))
                        (etaf-ncm-cache-put-cover cache id url saved)
                        (when (equal id (plist-get app :cover-requested-id))
                          (etaf-ncm--publish-cover app saved)))))
           :on-error (lambda (_message _hint _code)
                       (when (equal id (plist-get app :cover-requested-id))
                         (etaf-ncm--publish-cover app nil)))))
         (t (etaf-ncm--publish-cover app nil)))))))

(defun etaf-ncm--queue-current-song (app queue)
  "Return QUEUE's entry matching APP's playing song.
Use the queue position only before playback status identifies the song."
  (let* ((songs (plist-get queue :songs))
         (status-id (plist-get (etaf-ncm--read app :status) :song-id))
         (pos (plist-get queue :pos)))
    (or (and status-id
             (seq-find (lambda (entry) (equal (plist-get entry :id) status-id)) songs))
        (and (null status-id) (integerp pos) (> pos 0) (nth (1- pos) songs)))))

(defun etaf-ncm--request-queue (app &optional quiet)
  "Load APP's queue count, index and track list.
QUIET suppresses visible error banners for automatic background refreshes."
  (etaf-ncm--call
   app (list :op :queue :limit 200) :quiet quiet
   :on-ok (lambda (data)
            (let ((previous (etaf-ncm--read app :queue))
                  (queue (list :count (or (etaf-ncm--parse-number
                                          (plist-get data :count)) 0)
                               :pos (or (etaf-ncm--parse-number
                                         (plist-get data :pos)) 0)
                               :songs (etaf-ncm--list (plist-get data :songs)))))
              (etaf-batch
                (unless (and (equal (plist-get previous :pos) (plist-get queue :pos))
                             (equal (plist-get previous :songs) (plist-get queue :songs)))
                  (etaf-ncm--write app :queue-start nil))
                (etaf-ncm--write app :queue queue))
              (etaf-ncm--request-cover app (etaf-ncm--queue-current-song app queue))))))

(defun etaf-ncm--request-lyric (app song-id)
  "Fetch the lyric of SONG-ID for APP, serving a persisted copy when possible.
Lyrics are immutable, so a SQLite hit publishes the parsed lines without a
backend request; a miss fetches and stores the text for the next session."
  (let ((cached (etaf-ncm-cache-lyric (plist-get app :media-cache) song-id)))
    (if cached
        (etaf-ncm--write app :lyric
                         (list :id song-id
                               :lines (etaf-ncm-parse-lyric (plist-get cached :lyric))
                               :trans (etaf-ncm-parse-lyric (plist-get cached :trans) t)
                               :loading nil))
      (etaf-ncm--write app :lyric (list :id song-id :lines nil :trans nil :loading t))
      (etaf-ncm--call
       app (list :op :lyric :id song-id) :quiet t
       :on-ok (lambda (data)
                (let ((lyric (etaf-ncm--string (plist-get data :lyric)))
                      (trans (etaf-ncm--string (plist-get data :trans))))
                  ;; Cache the replied song even when the player moved on.
                  (etaf-ncm-cache-put-lyric (plist-get app :media-cache)
                                            song-id lyric trans)
                  (when (equal song-id (plist-get (etaf-ncm--read app :lyric) :id))
                    (etaf-ncm--write app :lyric
                                     (list :id song-id
                                           :lines (etaf-ncm-parse-lyric lyric)
                                           :trans (etaf-ncm-parse-lyric trans t)
                                           :loading nil)))))
       :on-error (lambda (_message _hint _code)
                   (when (equal song-id (plist-get (etaf-ncm--read app :lyric) :id))
                     (etaf-ncm--write app :lyric
                                      (list :id song-id :lines nil :trans nil :loading nil))))))))

(defun etaf-ncm--playing-p (app)
  "Return non-nil when APP currently plays audio.
The retained state source is the current reading, including an optimistic
toggle the backend has not confirmed yet."
  (eq (etaf-ncm--flag-value app :state) 'playing))

(defun etaf-ncm--tick (app)
  "Advance APP's local clock and poll the backend when due.
While a status request is on its way the clock is left alone: the reply is the
truth and writing a local guess first would repaint the whole view twice a
second for the same second."
  (unless (plist-get app :disposed)
    (let ((now (float-time))
          (last (or (plist-get app :last-tick) 0)))
      (setf (plist-get app :last-tick) now)
      (when (and (etaf-ncm--playing-p app)
                 (not (etaf-ncm--poll-due-p app now)))
        (let* ((elapsed (+ (etaf-ncm--clock app) (- now last)))
               (duration (or (plist-get (etaf-ncm--read app :status) :duration) 0)))
          (etaf-ncm--set-clock
           app (if (> duration 0) (min elapsed duration) elapsed))))
      (when (etaf-ncm--poll-due-p app now)
        (etaf-ncm--request-status app t))
      (etaf-ncm--refresh-background-list app now))))

(defun etaf-ncm--poll-due-p (app now)
  "Return non-nil when APP should ask the backend for status at NOW."
  (and (not (plist-get app :status-in-flight))
       (or (etaf-ncm--playing-p app)
           (> (- now (or (plist-get app :polled-at) 0))
              etaf-ncm-idle-poll-interval))))

(defun etaf-ncm--start (app)
  "Start APP's playback polling; remounting a disposed session revives it."
  (setf (plist-get app :disposed) nil
        (plist-get app :polled-at) 0
        (plist-get app :last-tick) (float-time))
  (etaf-list-cache-start (plist-get app :list-cache))
  (unless (plist-get app :timer)
    (setf (plist-get app :timer)
          (run-with-timer etaf-ncm-status-interval etaf-ncm-status-interval
                          (lambda () (etaf-ncm--tick app))))))

(defun etaf-ncm--dispose (app)
  "Release APP's timer and in-flight requests."
  (setf (plist-get app :disposed) t)
  (clrhash (plist-get app :list-in-flight))
  (when (plist-get app :cache-save-timer) (etaf-ncm--save-cache app))
  (etaf-list-cache-disarm (plist-get app :list-cache))
  (when-let* ((timer (plist-get app :timer)))
    (cancel-timer timer)
    (setf (plist-get app :timer) nil))
  (when (etaf-activity-get 'etaf-ncm)
    (etaf-activity-remove 'etaf-ncm))
  (etaf-ncm-cancel (etaf-ncm--client app)))


(provide 'etaf-ncm-library)
;;; etaf-ncm-library.el ends here
