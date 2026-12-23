;;; etaf-youtube-model.el --- Navigation, queue, comments, and writes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Lists, routing, search, queue management, Watch page initialization,
;; comment sorting/pagination/replies, explicit account writes, and external
;; handoff helpers for `etaf-youtube'.  Built atop `etaf-youtube-state' and
;; `etaf-youtube-player'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'browse-url)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-images)
(require 'etaf-youtube-service)
(require 'etaf-youtube-store)
(require 'etaf-youtube-state)
(require 'etaf-youtube-player)

;;; ---------------------------------------------------------------------------
;;; Lists & navigation
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--route-args (app)
  "Return the backend command for APP's current route."
  (let* ((route (etaf-youtube--read app :route))
         (view (plist-get route :view))
         (args (plist-get route :args)))
    (pcase view
      ((pred (lambda (v) (memq v etaf-youtube--feed-views)))
       (list "feed" (symbol-name view)))
      ('search
       (append (list "search" (etaf-youtube--read app :query))
               (unless (equal (etaf-youtube--read app :filter) "all")
                 (list "--filter" (etaf-youtube--read app :filter)))))
      ('channel
       (append (list "browse" (plist-get args :id))
               (when-let* ((params (etaf-youtube--nonempty-string (plist-get args :params))))
                 (list "--params" params))))
      ('playlist (list "browse" (plist-get args :id)))
      (_ nil))))

(defun etaf-youtube--items (app)
  "Return APP's current list items."
  (plist-get (etaf-youtube--read app :feed) :items))

(defun etaf-youtube--prefetch-thumbnails (app items)
  "Request the thumbnails of ITEMS for APP."
  (let ((images (plist-get app :images)))
    (dolist (item items)
      (dolist (url (list (plist-get item :thumbnail) (plist-get item :avatar)))
        (etaf-youtube-images-clear-error images url)
        (etaf-youtube-images-request images url)))))

(defun etaf-youtube--apply-feed (app payload &optional append)
  "Record PAYLOAD as APP's list, appending to the current items when APPEND."
  (let* ((old (and append (etaf-youtube--read app :feed)))
         (items (append (and old (plist-get old :items))
                        (plist-get payload :items)))
         (feed (plist-put (copy-sequence payload) :items items)))
    (etaf-youtube--prefetch-thumbnails app items)
    (etaf-youtube--write app :feed feed)
    (etaf-youtube--write app :feed-status (list :state 'ready))
    (etaf-youtube--write app :feed-more nil)
    items))

(defun etaf-youtube--feed-failed (app result)
  "Record RESULT as APP's list failure."
  (etaf-youtube--write app :feed-status
                       (list :state 'error
                             :message (plist-get result :message)
                             :hint (plist-get result :hint)))
  (etaf-youtube--write app :feed-more nil)
  (etaf-youtube--note app (or (plist-get result :message) "Could not load the list")
                      'danger))

(defun etaf-youtube--load-feed (app &optional append)
  "Load APP's route list, or the next page when APPEND is non-nil."
  (let* ((feed (etaf-youtube--read app :feed))
         (cursor (and append (plist-get feed :next))))
    (cond
     ((and append (null cursor))
      (etaf-youtube--note app "已经到底，没有更多内容了" 'info))
     ((and append (plist-get (etaf-youtube--read app :feed-more) :loading))
      nil)
     (append
      (etaf-youtube--write app :feed-more (list :loading t))
      (etaf-youtube--request
       app :feed (list "more" cursor)
       (lambda (result)
         (if (eq (plist-get result :status) 'ok)
             (etaf-youtube--apply-feed app (plist-get result :value) t)
           (etaf-youtube--feed-failed app result)))))
     (t
      (etaf-youtube--write app :feed-status (list :state 'loading))
      (etaf-youtube--request
       app :feed (etaf-youtube--route-args app)
       (lambda (result)
         (if (eq (plist-get result :status) 'ok)
             (progn
               (etaf-youtube--write app :selected nil)
               (etaf-youtube--apply-feed app (plist-get result :value)))
           (etaf-youtube--feed-failed app result))))))))

(defun etaf-youtube-locate (app view &optional args)
  "Navigate APP to VIEW with ARGS and return APP.
If audio-only background listening is active when leaving Watch, keep the
background audio running so the user can browse while listening."
  (if (eq view 'watch)
      (etaf-youtube-open-video app (plist-get args :id))
    (let ((current (etaf-youtube--read app :route)))
      (when (eq (plist-get current :view) 'watch)
        (etaf-youtube-exit-fullscreen app)
        (etaf-youtube--record-resume app t)
        (etaf-youtube--write app :watch-drawer nil)
        (etaf-youtube--write app :quality-menu nil))
      (unless (equal current (list :view view :args args))
        (etaf-youtube--write app :history
                             (cons current (seq-take (etaf-youtube--read app :history)
                                                     30))))
      (etaf-youtube--write app :route (list :view view :args args))
      (etaf-youtube--write app :feed nil)
      (etaf-youtube--write app :feed-more nil)
      (etaf-youtube--write app :selected nil)
      (if (null (etaf-youtube--route-args app))
          (etaf-youtube--write app :feed-status
                               (list :state 'error :message "Unknown view"))
        (etaf-youtube--write app :feed-status (list :state 'loading))
        (etaf-youtube--load-feed app))))
  app)

(defun etaf-youtube-refresh (app)
  "Reload APP's current route."
  (interactive)
  (pcase (plist-get (etaf-youtube--read app :route) :view)
    ('watch
     (let ((id (plist-get (plist-get (etaf-youtube--read app :route) :args) :id)))
       (remhash id (plist-get app :media-cache))
       (etaf-youtube-open-video app id)))
    (_ (etaf-youtube--write app :feed nil)
       (etaf-youtube--load-feed app)))
  app)

(defun etaf-youtube-load-more (app)
  "Append the next page of APP's list."
  (interactive)
  (etaf-youtube--load-feed app t)
  app)

(defun etaf-youtube-back (app)
  "Return APP to the previous route."
  (interactive)
  (let ((history (etaf-youtube--read app :history)))
    (if (null history)
        (etaf-youtube-locate app 'home)
      (let ((previous (car history)))
        (when (and (eq (plist-get (etaf-youtube--read app :route) :view) 'watch)
                   (not (eq (plist-get previous :view) 'watch)))
          (etaf-youtube-exit-fullscreen app)
          (etaf-youtube--record-resume app t)
          (etaf-youtube--write app :watch-drawer nil)
          (etaf-youtube--write app :quality-menu nil))
        (etaf-youtube--write app :history (cdr history))
        (etaf-youtube--write app :route previous)
        (etaf-youtube--write app :feed nil)
        (etaf-youtube--write app :selected nil)
        (if (eq (plist-get previous :view) 'watch)
            (etaf-youtube-open-video app (plist-get (plist-get previous :args) :id))
          (etaf-youtube--load-feed app))))))

(defun etaf-youtube-search (app query &optional filter)
  "Search APP for QUERY with optional FILTER and show the results."
  (interactive)
  (etaf-youtube--write app :query (or query ""))
  (etaf-youtube--write app :filter (or filter "all"))
  (etaf-youtube-locate app 'search (list :query query :filter filter)))

(defun etaf-youtube--submit-search-or-url (app input)
  "Submit INPUT from the header search bar: open URL/ID directly or search."
  (let* ((trimmed (string-trim (or input "")))
         (target (etaf-youtube--parse-target trimmed)))
    (cond
     ((string-empty-p trimmed) nil)
     ((eq (plist-get target :kind) 'video)
      (etaf-youtube--open-video-at app (plist-get target :id) (plist-get target :start)))
     ((eq (plist-get target :kind) 'channel)
      (etaf-youtube-locate app 'channel (list :id (plist-get target :id))))
     ((eq (plist-get target :kind) 'playlist)
      (etaf-youtube-locate app 'playlist (list :id (plist-get target :id))))
     (t
      (etaf-youtube-search app trimmed (etaf-youtube--read app :filter))))))

(defun etaf-youtube-set-filter (app filter)
  "Switch APP's search result filter to FILTER."
  (etaf-youtube--write app :filter filter)
  (etaf-youtube--write app :feed nil)
  (etaf-youtube--write app :selected nil)
  (when (eq (plist-get (etaf-youtube--read app :route) :view) 'search)
    (etaf-youtube--load-feed app))
  app)

(defun etaf-youtube-apply-chip (app chip)
  "Follow CHIP, a selected filter or tab entry from the current payload."
  (let* ((cursor (plist-get chip :cursor))
         (params (plist-get chip :params)))
    (cond
     ((and (stringp params) (> (length params) 0))
      (etaf-youtube-locate
       app 'channel
       (list :id (plist-get (plist-get (etaf-youtube--read app :route) :args) :id)
             :params params)))
     ((stringp cursor)
      (etaf-youtube--write app :feed-status (list :state 'loading))
      (etaf-youtube--request
       app :feed (list "more" cursor)
       (lambda (result)
         (if (eq (plist-get result :status) 'ok)
             (progn
               (etaf-youtube--write app :selected nil)
               (etaf-youtube--apply-feed app (plist-get result :value)))
           (etaf-youtube--feed-failed app result)))))
     (t (etaf-youtube--note app "该筛选条件暂不可用" 'info)))
    app))

;;; ---------------------------------------------------------------------------
;;; Selection, queue & Watch page loading
;;; ---------------------------------------------------------------------------

(defun etaf-youtube-select (app delta)
  "Move APP's selection by DELTA within the current list."
  (interactive)
  (let* ((items (etaf-youtube--items app))
         (count (length items))
         (current (etaf-youtube--read app :selected)))
    (when (> count 0)
      (etaf-youtube--write app :selected
                           (if (null current)
                               (if (< delta 0) (1- count) 0)
                             (max 0 (min (1- count) (+ current delta)))))))
  app)

(defun etaf-youtube-press-item (app index)
  "Activate APP's item at zero-based INDEX."
  (let ((items (etaf-youtube--items app)))
    (when (and (integerp index) (>= index 0) (< index (length items)))
      (etaf-youtube--write app :selected index)
      (etaf-youtube--activate-item app (nth index items))))
  app)

(defun etaf-youtube-activate (app)
  "Activate APP's currently selected item, or do nothing without a selection."
  (interactive)
  (when-let* ((index (etaf-youtube--read app :selected))
              (item (nth index (etaf-youtube--items app))))
    (etaf-youtube--activate-item app item))
  app)

(defun etaf-youtube--seed-queue-from-items (app active-id)
  "Build APP's playback queue from playable feed items around ACTIVE-ID."
  (let* ((items (etaf-youtube--items app))
         (playable (seq-filter (lambda (it)
                                 (let ((k (plist-get it :kind)))
                                   (or (equal k "video") (equal k "short")
                                       (memq k '(video short)))))
                               items))
         (idx (cl-position active-id playable
                           :key (lambda (it) (plist-get it :id))
                           :test #'equal)))
    (when (and playable idx)
      (etaf-youtube--write app :queue playable)
      (etaf-youtube--write app :queue-index idx))))

(defun etaf-youtube--activate-item (app item)
  "Open ITEM from APP according to its kind."
  (let* ((raw-kind (plist-get item :kind))
         (kind (if (stringp raw-kind) (intern raw-kind) raw-kind)))
    (pcase kind
      ((or 'video 'short)
       (etaf-youtube--seed-queue-from-items app (plist-get item :id))
       (etaf-youtube-open-video app (plist-get item :id)))
      ('channel (etaf-youtube-locate app 'channel (list :id (plist-get item :id))))
      ('playlist (etaf-youtube-locate app 'playlist (list :id (plist-get item :id))))
      ('comment nil)
      (_ (when-let* ((id (plist-get item :id)))
           (etaf-youtube--seed-queue-from-items app id)
           (etaf-youtube-open-video app id))))))

(defun etaf-youtube--step-queue (app delta &optional from-end)
  "Advance or rewind APP's Watch playback by DELTA in queue or related list."
  (let* ((queue (etaf-youtube--read app :queue))
         (idx (etaf-youtube--read app :queue-index))
         (next-idx (and (integerp idx) (+ idx delta))))
    (cond
     ((and queue next-idx (>= next-idx 0) (< next-idx (length queue)))
      (let ((item (nth next-idx queue)))
        (etaf-youtube--write app :queue-index next-idx)
        (etaf-youtube-open-video app (plist-get item :id))))
     ((and from-end (> delta 0))
      (let* ((video (etaf-youtube--read app :video))
             (rel (seq-find (lambda (it)
                              (let ((k (plist-get it :kind)))
                                (or (equal k "video") (eq k 'video))))
                            (plist-get video :related))))
        (if rel
            (etaf-youtube-open-video app (plist-get rel :id))
          (etaf-youtube--note app "播放队列已结束" 'info))))
     (t
      (etaf-youtube--note
       app (if (> delta 0) "已经是队列最后一个视频" "已经是队列第一个视频")
       'info)))))

(defun etaf-youtube--on-watch-ended (app)
  "Handle natural video EOF delivered by `etaf-media-watch' for APP."
  (etaf-youtube--write app :playing nil)
  (etaf-youtube--record-resume app t 0)
  (when (etaf-youtube--read app :auto-next)
    (etaf-youtube--step-queue app 1 t)))

(defun etaf-youtube--configure-watch (app)
  "Bind APP's live buffer and playback callbacks onto its `etaf-media-watch'."
  (when-let* ((watch (plist-get app :watch)))
    (etaf-media-watch-configure
     watch
     :buffer (plist-get app :buffer)
     :on-save-progress
     (lambda (_w pos _dur)
       (etaf-youtube--record-resume app nil pos))
     :on-ended (lambda (_w) (etaf-youtube--on-watch-ended app))
     :on-tick
     (lambda (_w state)
       (etaf-youtube--sync-player
        app state
        (lambda () (etaf-youtube--step-queue app 1))
        (lambda () (etaf-youtube--on-watch-ended app)))))))

(defun etaf-youtube--reset-watch-state (app id saved start-pos seed-thumb)
  "Reset APP's Watch refs and live HUD slots for loading video ID."
  (clrhash (plist-get app :replies-collapsed))
  (etaf-youtube--set app :caption-vec nil)
  (etaf-youtube--set app :resume-recorded saved)
  (etaf-youtube--set app :live-position (float start-pos))
  (etaf-youtube--set app :live-duration 0.0)
  (etaf-youtube--set app :live-time-text (etaf-youtube--clock start-pos))
  (etaf-youtube--set app :live-duration-text "00:00")
  (etaf-youtube--set app :live-subtitle-text "")
  (etaf-youtube--set app :spinner-index 0)
  (etaf-youtube--set app :loading-reason 'resolving)
  (etaf-youtube--set app :live-spinner-text "⠋ 正在解析高清视频流…")
  (etaf-youtube--set app :live-status-text
                     (if (and saved (> saved 5))
                         (format "⠋ 解析中 · 续播 %s" (etaf-youtube--clock saved))
                       "⠋ 解析视频流…"))
  (etaf-youtube--set app :use-alt-proto nil)
  (etaf-batch
    (unless (and (etaf-pip-active-p etaf-youtube--pip-id)
                 (not (eq (plist-get (etaf-youtube--read app :route) :view) 'watch)))
      (etaf-youtube--write app :route (list :view 'watch :args (list :id id))))
    (etaf-youtube--write app :video nil)
    (etaf-youtube--write app :media nil)
    (etaf-youtube--write app :media-status (list :state 'loading))
    (etaf-youtube--write app :comments nil)
    (etaf-youtube--write app :comments-status (list :state 'loading))
    (etaf-youtube--write app :comments-more nil)
    (etaf-youtube--write app :related-more nil)
    (etaf-youtube--write app :comments-sort nil)
    (etaf-youtube--write app :replies (make-hash-table :test #'equal))
    (etaf-youtube--write app :replies-version
                         (1+ (or (etaf-youtube--read app :replies-version) 0)))
    (etaf-youtube--write app :captions nil)
    (etaf-youtube--write app :captions-on nil)
    (etaf-youtube--write app :caption-language nil)
    (etaf-youtube--write app :caption-filter "")
    (etaf-youtube--write app :chapters nil)
    (etaf-youtube--write app :desc-expanded nil)
    (etaf-youtube--write app :audio-only nil)
    (etaf-youtube--write app :buffering t)
    (etaf-youtube--write app :has-frame nil)
    (etaf-youtube--write app :poster-url seed-thumb)
    (etaf-youtube--write app :play-error nil)
    (etaf-youtube--write app :quality-menu nil)
    (etaf-youtube--write app :watch-drawer nil)
    (etaf-youtube--write app :position start-pos)
    (etaf-youtube--write app :progress-ref 0.0)
    (etaf-youtube--write app :resume saved)
    (etaf-youtube--write app :pending-seek nil)
    (etaf-youtube--write app :duration 0)
    (etaf-youtube--write app :playing nil)))

(defun etaf-youtube--fetch-watch-companions (app id saved)
  "Fetch video metadata and comments asynchronously for ID in APP."
  (etaf-youtube--request
   app :video (list "video" id)
   (lambda (result)
     (when (eq (plist-get result :status) 'ok)
       (let* ((video (plist-get result :value))
              (duration (or (plist-get video :duration) 0)))
         (etaf-youtube--write app :video video)
         (when (etaf-pip-active-p etaf-youtube--pip-id)
           (etaf-pip-refresh-chrome etaf-youtube--pip-id))
         (when (> duration 0)
           (etaf-youtube--write app :duration duration)
           (etaf-youtube--set app :live-duration (float duration))
           (etaf-youtube--set app :live-duration-text (etaf-youtube--clock duration)))
         (etaf-youtube--merge-chapters app)
         (etaf-youtube--prefetch-thumbnails
          app (append (plist-get video :related) nil))
         (etaf-youtube-images-request (plist-get app :images)
                                      (plist-get video :thumbnail))
         (when-let* ((thumb (etaf-youtube--nonempty-string (plist-get video :thumbnail))))
           (unless (etaf-youtube--read app :poster-url)
             (etaf-youtube--write app :poster-url thumb)))
         (when (and saved (> duration 0)
                    (>= saved (- duration etaf-youtube--resume-end-margin)))
           (etaf-youtube--write app :resume nil)
           (etaf-youtube--set app :resume-recorded nil)
           (etaf-youtube--set app :live-position 0.0)
           (etaf-youtube--write app :position 0))))))
  (etaf-youtube--request
   app :comments (list "comments" id)
   (lambda (result)
     (if (eq (plist-get result :status) 'ok)
         (progn
           (etaf-youtube--write app :comments (plist-get result :value))
           (etaf-youtube--write app :comments-status (list :state 'ready)))
       (etaf-youtube--write app :comments-status
                            (list :state 'error
                                  :message (plist-get result :message)))))))

(defun etaf-youtube--open-video-at (app id &optional explicit-start)
  "Open video ID in APP, starting at EXPLICIT-START seconds if non-nil."
  (when (or (null id) (string-empty-p id))
    (user-error "A video id is required"))
  (etaf-youtube--record-resume app t)
  (etaf-youtube--bg-audio-stop app)
  (let ((current (etaf-youtube--read app :route)))
    (unless (and (eq (plist-get current :view) 'watch)
                 (equal (plist-get (plist-get current :args) :id) id))
      (etaf-youtube--write app :history
                           (cons current (seq-take (etaf-youtube--read app :history) 30)))))
  (let* ((saved (if (numberp explicit-start)
                    (and (> explicit-start 0) explicit-start)
                  (let ((r (etaf-youtube--store-get-resume (plist-get app :store) id)))
                    (and (numberp r) (> r 5) r))))
         (start-pos (or saved 0))
         (seed-item (or (cl-find id (etaf-youtube--read app :queue)
                                 :key (lambda (x) (plist-get x :id)) :test #'equal)
                        (cl-find id (etaf-youtube--items app)
                                 :key (lambda (x) (plist-get x :id)) :test #'equal)))
         (seed-thumb (and seed-item (etaf-youtube--nonempty-string
                                     (plist-get seed-item :thumbnail)))))
    (when seed-thumb
      (etaf-youtube-images-request (plist-get app :images) seed-thumb))
    (etaf-youtube--reset-watch-state app id saved start-pos seed-thumb)
    (etaf-youtube--configure-watch app)
    (when-let* ((q (etaf-youtube--read app :queue))
                (qi (cl-position id q :key (lambda (x) (plist-get x :id)) :test #'equal)))
      (etaf-youtube--write app :queue-index qi))
    (etaf-youtube--fetch-watch-companions app id saved)
    (etaf-youtube--resolve-media app id nil start-pos))
  app)

(defun etaf-youtube-open-video (app id)
  "Open video ID in APP: details, comments and a resolved media source."
  (interactive)
  (etaf-youtube--open-video-at app id nil))

;;; ---------------------------------------------------------------------------
;;; Comments, pagination & reactive replies
;;; ---------------------------------------------------------------------------

(defun etaf-youtube-sort-comments (app cursor)
  "Read APP's comments in the order CURSOR names."
  (when cursor
    (etaf-youtube--write app :comments-status (list :state 'loading))
    (etaf-youtube--write app :comments-sort cursor)
    (etaf-youtube--request
     app :comments (list "more" cursor)
     (lambda (result)
       (if (eq (plist-get result :status) 'ok)
           (progn
             (etaf-youtube--write app :comments (plist-get result :value))
             (etaf-youtube--write app :comments-status (list :state 'ready)))
         (etaf-youtube--write app :comments-status
                              (list :state 'error
                                    :message (plist-get result :message)))))))
  app)

(defun etaf-youtube--load-more-comments (app)
  "Append the next page of comments for APP."
  (let* ((comments (etaf-youtube--read app :comments))
         (cursor (plist-get comments :next)))
    (when (and cursor (not (etaf-youtube--read app :comments-more)))
      (etaf-youtube--write app :comments-more t)
      (etaf-youtube--request
       app :comments-more (list "more" cursor)
       (lambda (result)
         (etaf-youtube--write app :comments-more nil)
         (if (eq (plist-get result :status) 'ok)
             (let* ((payload (plist-get result :value))
                    (old (etaf-youtube--read app :comments))
                    (merged (append (plist-get old :items) (plist-get payload :items)))
                    (updated (plist-put (copy-sequence old) :items merged)))
               (setq updated (plist-put updated :next (plist-get payload :next)))
               (etaf-youtube--write app :comments updated))
           (etaf-youtube--note
            app (or (plist-get result :message) "无法加载更多评论") 'danger)))))))

(defun etaf-youtube--load-more-related (app)
  "Append the next page of related videos on APP's Watch page."
  (let* ((video (etaf-youtube--read app :video))
         (cursor (plist-get video :related_next)))
    (when (and cursor (not (etaf-youtube--read app :related-more)))
      (etaf-youtube--write app :related-more t)
      (etaf-youtube--request
       app :related-more (list "more" cursor)
       (lambda (result)
         (etaf-youtube--write app :related-more nil)
         (if (eq (plist-get result :status) 'ok)
             (let* ((payload (plist-get result :value))
                    (old (etaf-youtube--read app :video))
                    (new-items (plist-get payload :items))
                    (merged (append (plist-get old :related) new-items))
                    (updated (plist-put (copy-sequence old) :related merged)))
               (setq updated (plist-put updated :related_next (plist-get payload :next)))
               (etaf-youtube--prefetch-thumbnails app new-items)
               (etaf-youtube--write app :video updated))
           (etaf-youtube--note
            app (or (plist-get result :message) "无法加载更多推荐") 'danger)))))))

(defun etaf-youtube--comment-item (app comment-id)
  "Return APP's comment row for COMMENT-ID, or nil."
  (seq-find (lambda (item) (equal comment-id (plist-get item :id)))
            (plist-get (etaf-youtube--read app :comments) :items)))

(defun etaf-youtube--toggle-replies-collapsed (app comment-id)
  "Toggle collapsed visibility of loaded replies for COMMENT-ID."
  (let ((table (plist-get app :replies-collapsed)))
    (puthash comment-id (not (gethash comment-id table)) table)
    (etaf-youtube--write app :replies-version
                         (1+ (or (etaf-youtube--read app :replies-version) 0)))))

(defun etaf-youtube-load-replies (app comment-id &optional cursor)
  "Load CURSOR's replies to COMMENT-ID in APP, or its first page."
  (let* ((entry (gethash comment-id (etaf-youtube--read app :replies)))
         (exhausted (plist-get entry :exhausted))
         (cursor (or cursor
                     (and (not exhausted) (etaf-youtube-replies-cursor app comment-id))
                     (and (null entry)
                          (plist-get (etaf-youtube--comment-item app comment-id) :replies)))))
    (when cursor
      (remhash comment-id (plist-get app :replies-collapsed))
      (let ((key (intern (format "replies:%s" comment-id))))
        (etaf-youtube--request-token
         app key (list "more" cursor)
         (lambda (result token)
           (when (etaf-youtube--current-p app key token)
             (let ((replies (copy-hash-table (etaf-youtube--read app :replies))))
               (if (eq (plist-get result :status) 'ok)
                   (let* ((payload (plist-get result :value))
                          (old (gethash comment-id replies))
                          (items (append (plist-get old :items)
                                         (plist-get payload :items)))
                          (next (plist-get payload :next))
                          (stored (plist-put (copy-sequence payload) :items items)))
                     (setq stored (plist-put stored :exhausted (null next)))
                     (puthash comment-id stored replies)
                     (etaf-batch
                       (etaf-youtube--write app :replies replies)
                       (etaf-youtube--write
                        app :replies-version
                        (1+ (or (etaf-youtube--read app :replies-version) 0)))))
                 (etaf-youtube--note
                  app (or (plist-get result :message) "无法加载回复") 'danger)))))))))
  app)

(defun etaf-youtube-replies-cursor (app comment-id)
  "Return APP's stored replies cursor for COMMENT-ID, or nil."
  (plist-get (gethash comment-id (etaf-youtube--read app :replies)) :next))

(defun etaf-youtube-replies (app comment-id)
  "Return APP's loaded replies for COMMENT-ID."
  (plist-get (gethash comment-id (etaf-youtube--read app :replies)) :items))

;;; ---------------------------------------------------------------------------
;;; Explicit writes & external handoff helpers
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--patch-video (app key value)
  "Copy APP's video and set KEY to VALUE so the watch page repaints."
  (when-let* ((video (etaf-youtube--read app :video)))
    (etaf-youtube--write app :video (plist-put (copy-sequence video) key value))))

(defun etaf-youtube--apply-write (app result operation)
  "Record write RESULT for OPERATION in APP and report its certainty."
  (if (not (eq (plist-get result :status) 'ok))
      (etaf-youtube--note app (or (plist-get result :message) "操作失败") 'danger)
    (let* ((payload (plist-get result :value))
           (status (plist-get payload :status))
           (verified (plist-get payload :verified)))
      (when (member status '("confirmed" "unchanged"))
        (pcase operation
          ('like (etaf-youtube--patch-video app :like_status "LIKE"))
          ('dislike (etaf-youtube--patch-video app :like_status "DISLIKE"))
          ('unrate (etaf-youtube--patch-video app :like_status "INDIFFERENT"))
          ('subscribe (etaf-youtube--patch-video app :subscribed t))
          ('unsubscribe (etaf-youtube--patch-video app :subscribed nil))))
      (cond
       ((member status '("confirmed" "unchanged"))
        (etaf-youtube--note app
                            (pcase operation
                              ('like "已点赞")
                              ('dislike "已点踩")
                              ('unrate "已取消评分")
                              ('subscribe "已订阅该频道")
                              ('unsubscribe "已取消订阅")
                              ('save "已保存到播放列表")
                              ('comment "评论已发布")
                              (_ "操作完成"))
                            'success))
       ((equal status "preview")
        (etaf-youtube--note
         app (format "预览操作：%s（需要显式确认才会提交）" operation) 'info))
       ((equal status "submitted")
        (etaf-youtube--note
         app (format "%s：已提交但未能回读确认，请稍后在网页核对（不会自动重发）"
                     (pcase operation
                       ('comment "评论") ('subscribe "订阅")
                       ('unsubscribe "退订") ('save "保存") (_ "操作")))
         'warning t))
       ((equal status "blocked")
        (etaf-youtube--note app (or (plist-get payload :message)
                                    "当前账号没有权限执行该操作")
                            'danger))
       (t
        (etaf-youtube--note app (format "操作结果：%s" (or status "未知"))
                            (if verified 'success 'warning))))))
  app)

(defun etaf-youtube--write-action (app operation &optional yes extra target-override)
  "Submit OPERATION for APP's current video (or TARGET-OVERRIDE)."
  (let* ((video (etaf-youtube--read app :video))
         (target (or target-override (and video (plist-get video :id)))))
    (cond
     ((null video)
      (etaf-youtube--note app "请先打开一个视频" 'info))
     ((or (null target) (string-empty-p target))
      (etaf-youtube--note app "缺少操作目标 ID，无法执行该操作" 'danger))
     (t
      (etaf-youtube--request
       app :action
       (append (list "action" operation target) extra (when yes (list "--yes")))
       (lambda (result)
         (etaf-youtube--apply-write app result (intern operation)))))))
  app)

(defun etaf-youtube-like (app &optional yes)
  "Like APP's video; YES submits the write instead of its offline preview."
  (interactive)
  (etaf-youtube--write-action app "like" yes))

(defun etaf-youtube-dislike (app &optional yes)
  "Dislike APP's video; YES submits the write."
  (interactive)
  (etaf-youtube--write-action app "dislike" yes))

(defun etaf-youtube-unrate (app &optional yes)
  "Remove APP's rating; YES submits the write."
  (interactive)
  (etaf-youtube--write-action app "unrate" yes))

(defun etaf-youtube-subscribe (app subscribe-p &optional yes)
  "Subscribe to APP's video author channel when SUBSCRIBE-P, else unsubscribe."
  (interactive)
  (let* ((video (etaf-youtube--read app :video))
         (channel-id (and video (etaf-youtube--nonempty-string
                                 (plist-get video :channel_id)))))
    (etaf-youtube--write-action app (if subscribe-p "subscribe" "unsubscribe")
                                yes nil channel-id)))

(defun etaf-youtube-save (app &optional playlist yes)
  "Save APP's video to PLAYLIST; without it the account's default list."
  (interactive)
  (etaf-youtube--write-action app "save" yes
                              (when playlist (list "--playlist" playlist))))

(defun etaf-youtube-comment (app text &optional yes)
  "Post TEXT as a comment on APP's video; YES submits the write."
  (interactive)
  (unless (and (stringp text) (not (string-empty-p (string-trim text))))
    (user-error "A comment needs text"))
  (etaf-youtube--write-action app "comment" yes (list "--text" text)))

(defun etaf-youtube--return-to-watch (model)
  "Return MODEL to its active watch video, if one is loaded."
  (let* ((video (etaf-youtube--read model :video))
         (media (etaf-youtube--read model :media))
         (id (or (plist-get video :id) (plist-get media :id))))
    (if id
        (progn
          (when (etaf-youtube--read model :audio-only)
            (etaf-youtube--toggle-audio-only model))
          (etaf-youtube--write model :route (list :view 'watch :args (list :id id)))
          (etaf-youtube--configure-watch model))
      (etaf-youtube--note model "当前还没有正在观看的视频" 'info))))

(defun etaf-youtube--escape (model)
  "Dismiss topmost Watch overlay or exit fullscreen first, otherwise go back."
  (cond
   ((etaf-youtube--read model :quality-menu)
    (etaf-youtube--write model :quality-menu nil))
   ((etaf-youtube--read model :watch-drawer)
    (etaf-youtube--write model :watch-drawer nil))
   ((etaf-youtube--read model :fullscreen)
    (etaf-youtube-exit-fullscreen model))
   (t (etaf-youtube-back model))))

(defun etaf-youtube--open-external (model)
  "Launch external `mpv' for MODEL at the current second."
  (let ((src (etaf-youtube-media-src model))
        (mpv (executable-find "mpv")))
    (cond
     ((null mpv)
      (etaf-youtube--note model "未找到外部 mpv 命令，请先安装 mpv" 'danger))
     ((null src)
      (etaf-youtube--note model "视频流尚未解析完成" 'info))
     (t
      (let* ((url (plist-get src :url))
             (audio (plist-get src :audio-url))
             (proxy (plist-get src :proxy))
             (ua (cdr (assoc "User-Agent" (plist-get src :headers))))
             (pos (float (max 0 (or (plist-get model :live-position) 0))))
             (args (append
                    (list mpv "--no-terminal" "--ytdl=no"
                          (format "--start=%.2f" pos)
                          "--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
                    (when audio (list (format "--audio-file=%s" audio)))
                    (when proxy (list (format "--http-proxy=%s" proxy)))
                    (when ua (list (format "--user-agent=%s" ua)))
                    (list url))))
        (etaf-youtube-exit-fullscreen model)
        (when (etaf-youtube--read model :playing)
          (etaf-youtube-toggle-playback model))
        (make-process :name "etaf-youtube-external-mpv"
                      :command args
                      :connection-type 'pipe
                      :noquery t)
        (etaf-youtube--note model
                            (format "已在外部 mpv 打开（从 %s 续播）"
                                    (etaf-youtube--clock pos))
                            'info))))))

(defun etaf-youtube--open-in-browser (model)
  "Open MODEL's current YouTube video in the default system web browser."
  (let* ((video (etaf-youtube--read model :video))
         (id (or (plist-get video :id)
                 (plist-get (plist-get (etaf-youtube--read model :route) :args) :id)))
         (pos (round (or (plist-get model :live-position) 0))))
    (if (not id)
        (etaf-youtube--note model "当前页面没有可打开的视频链接" 'info)
      (browse-url (if (> pos 5)
                      (format "https://www.youtube.com/watch?v=%s&t=%ds" id pos)
                    (format "https://www.youtube.com/watch?v=%s" id)))
      (etaf-youtube--note model "已在默认浏览器中打开视频" 'info))))

(defun etaf-youtube--copy-org-link (model)
  "Copy a clickable Org timestamp link for MODEL's current video."
  (let* ((video (etaf-youtube--read model :video))
         (id (or (plist-get video :id)
                 (plist-get (plist-get (etaf-youtube--read model :route) :args) :id)))
         (title (replace-regexp-in-string
                 "[][]" "" (or (plist-get video :title) id "YouTube")))
         (sec (round (or (plist-get model :live-position) 0)))
         (link (format "[[elisp:(etaf-youtube--open-video-link %S %d)][%s (%s)]]"
                       id sec title (etaf-youtube--clock sec))))
    (if (not id)
        (etaf-youtube--note model "请先打开一个视频" 'info)
      (kill-new link)
      (etaf-youtube--note
       model (format "已复制 Org 链接：%s" (etaf-youtube--clock sec)) 'success))))

(provide 'etaf-youtube-model)
;;; etaf-youtube-model.el ends here
