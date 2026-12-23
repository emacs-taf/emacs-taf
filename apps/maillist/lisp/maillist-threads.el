;;; maillist-threads.el --- Thread bodies, selection and marks for maillist -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Middle model layer for maillist: view synchronization, thread selection,
;; message focus/folding, read/star marks, and two-stage thread body loading
;; (cache, NNTP pipelining, HTTP thread/subject/newest fallbacks).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'maillist-service)
(require 'maillist-nntp)
(require 'maillist-store)
(require 'maillist-rows)

;;; ---------------------------------------------------------------------------
;;; Thread bodies
;;; ---------------------------------------------------------------------------

(defun maillist--thread-placeholder (row text)
  "Return the open-thread value for ROW while TEXT describes its state."
  (list :id (plist-get row :id)
        :subject (or (plist-get row :subject) "")
        :meta text
        :starred (and (plist-get row :starred) t)
        :total nil
        :hidden 0
        :loading t
        :refreshing nil
        :messages nil))

(defun maillist--parent-author (message messages)
  "Return the author that MESSAGE replies to among MESSAGES, or nil.
The reader names the person a reply answers, which is the relationship a
thread is actually about."
  (when-let* ((parent (plist-get message :parent))
              (found (cl-find parent messages
                              :key (lambda (item) (plist-get item :id))
                              :test #'equal)))
    (plist-get found :author)))

(defun maillist--unique-participants (messages)
  "Return the count of unique non-empty authors across MESSAGES."
  (let ((names (make-hash-table :test #'equal)))
    (dolist (message messages)
      (let ((author (string-trim (or (plist-get message :author) ""))))
        (unless (string-empty-p author)
          (puthash author t names))))
    (max (hash-table-count names) (if messages 1 0))))

(defun maillist--first-new-message-id (messages watermark)
  "Return the id of the first message in MESSAGES newer than WATERMARK, or nil."
  (when (and (stringp watermark) (not (string-empty-p watermark)))
    (when-let* ((found (cl-find-if
                        (lambda (m)
                          (let ((d (plist-get m :date)))
                            (and (stringp d) (string> d watermark))))
                        messages)))
      (plist-get found :id))))

(defun maillist--thread-value
    (row messages &optional loading collapsed window refreshing)
  "Return the open-thread value of ROW built from MESSAGES.
LOADING marks a thread still awaiting its first full body; REFRESHING marks
a cached body being checked in the background without showing a skeleton;
WINDOW limits the shown messages to the newest ones and a message whose id is
in COLLAPSED shows only its header."
  (let* ((total (length messages))
         (size (max 1 (min total (or window maillist-message-window))))
         (shown (last messages size))
         (participants (maillist--unique-participants messages))
         (last-message (car (last messages)))
         (data (or (plist-get last-message :date) (plist-get row :date)))
         (first-new (maillist--first-new-message-id
                     shown (plist-get row :new-since))))
    (list :id (plist-get row :id)
          :subject (or (plist-get row :subject) "")
          :meta (concat (format "%d 封 · %d 人参与 · 最后回复 %s"
                                total participants
                                (maillist-long-label data))
                        (if refreshing " · 正在更新…" ""))
          :starred (and (plist-get row :starred) t)
          :total total
          :hidden (- total size)
          :loading loading
          :refreshing refreshing
          :first-new-id first-new
          :messages
          (cl-loop for message in shown
                   collect (append message
                                   (list :collapsed
                                         (and collapsed
                                              (member (plist-get message :id)
                                                      collapsed))
                                         :reply-to (maillist--parent-author
                                                    message messages)
                                         :links (maillist-message-links
                                                 (or (plist-get message :text) ""))
                                         :lines (maillist-classify-lines
                                                 (or (plist-get message :text) "")
                                                 (plist-get message :id))))))))

(defun maillist--mark-read (session id)
  "Mark thread ID of SESSION read, clear `:new', record snapshot and persist.
Called once its body is on screen, so a fetch that never answered leaves the
row unread."
  (when-let* ((row (maillist-row session id)))
    (when (or (plist-get row :unread) (plist-get row :new))
      (let ((read-date (plist-get row :date))
            (read-count (plist-get row :count)))
        (maillist--replace-row
         session id
         (list :unread nil :new nil
               :read-date read-date :read-count read-count)
         t)
        (maillist--persist-mark session id)
        (maillist--apply-view session)))))

(defun maillist--publish-thread
    (session row messages &optional loading refreshing)
  "Publish MESSAGES as the open thread of SESSION for ROW.
The message list is tagged with the row it belongs to, so an older list can
never be replayed under another thread's header.  Showing the body is what
marks the thread read."
  (let* ((value (maillist--thread-value
                 row messages loading
                 (gethash (plist-get row :id) (plist-get session :collapsed))
                 (plist-get session :message-window)
                 refreshing))
         (shown (plist-get value :messages))
         (current-focus (etaf-value (plist-get session :focused-message)))
         (focus-valid (and current-focus
                           (cl-find current-focus shown
                                    :key (lambda (m) (plist-get m :id))
                                    :test #'equal)))
         (default-focus (or (plist-get value :first-new-id)
                            (plist-get (car (last shown)) :id))))
    (plist-put session :open-messages messages)
    (plist-put session :open-messages-id (plist-get row :id))
    (etaf-set-value (plist-get session :open) value)
    (unless focus-valid
      (etaf-set-value (plist-get session :focused-message) default-focus))
    (when (and (plist-get session :mark-on-render) messages)
      (maillist--mark-read session (plist-get row :id)))))

(defun maillist-load-earlier (session)
  "Show another window of older messages in SESSION's open thread."
  (when-let* ((open (etaf-value (plist-get session :open)))
              (row (maillist-row session (plist-get open :id)))
              (messages (plist-get session :open-messages))
              ;; A placeholder, a partial render or a stale fallback must not
              ;; rebuild the reader from another thread's list.
              ((equal (plist-get session :open-messages-id)
                      (plist-get open :id)))
              ((consp messages)))
    (plist-put session :message-window
               (+ (or (plist-get session :message-window) 0)
                  maillist-message-window))
    (maillist--publish-thread session row messages)
    (plist-get session :message-window)))

(defun maillist--update-row-from-thread (session id thread)
  "Copy the author, count and participant facts of THREAD onto row ID."
  (let* ((messages (plist-get thread :messages))
         (first (car messages))
         (old (maillist-row session id))
         (existing-author (and old (plist-get old :author)))
         (author (if (and existing-author
                          (not (string-empty-p existing-author)))
                     existing-author
                   (or (and first (plist-get first :author)) "")))
         (count (max (or (and old (plist-get old :count)) 0)
                     (length messages)))
         (fields (list :author author
                       :count count
                       :participants
                       (or (plist-get thread :participants)
                           (maillist--unique-participants messages)))))
    (maillist--replace-row session id fields nil)
    (etaf-set-value (plist-get session :groups)
                    (maillist--grouped (maillist-rows session)))
    (when-let* ((store (plist-get session :store)))
      (when (maillist--archive-list-p session)
        (maillist--store-try
         "save thread row"
         #'maillist-store-save-threads
         store (maillist--list-name session)
         (seq-filter (lambda (row) (equal id (plist-get row :id)))
                     (plist-get session :archive-threads)))))))

(defun maillist--stamp-at-least-p (have want)
  "Return non-nil when ISO timestamp HAVE is at least as recent as WANT."
  (cond
   ((or (null want) (string-empty-p want)) t)
   ((or (null have) (string-empty-p have)) nil)
   (t (not (string< have want)))))

(defun maillist--thread-fresh-p (session row)
  "Return non-nil when ROW's cached body is within `maillist-thread-freshness'."
  (when (and (> maillist-thread-freshness 0)
             (not (plist-get row :new)))
    (when-let* ((stamp (gethash (plist-get row :id)
                                (plist-get session :thread-fetched-at))))
      (< (- (float-time) stamp) maillist-thread-freshness))))

(defun maillist--cache-up-to-date-p (session row cached)
  "Return non-nil when CACHED messages satisfy ROW without a network call.
When `maillist-thread-freshness' is 0, always returns nil so callers can force
a refresh.  Otherwise a cached thread whose count and newest message timestamp
cover ROW (and is not flagged `:new') opens in 0 ms across restarts."
  (when (and cached (> maillist-thread-freshness 0)
             (not (plist-get row :new)))
    (or (maillist--thread-fresh-p session row)
        (let* ((expected (max 1 (or (plist-get row :count) 1)))
               (row-date (plist-get row :date))
               (cached-date
                (car (sort (delq nil
                                 (mapcar (lambda (m) (plist-get m :date))
                                         cached))
                           #'string>))))
          (and (>= (length cached) expected)
               (maillist--stamp-at-least-p cached-date row-date))))))

(defun maillist--open-thread (session row)
  "Show ROW of SESSION, from cache when possible and from the archive after."
  (let* ((token (cl-incf (plist-get session :token)))
         (id (plist-get row :id))
         (cached (and (plist-get session :store)
                      (maillist--store-try
                       "read thread messages"
                       #'maillist-store-thread-messages
                       (plist-get session :store) id)))
         (valid-cache (and cached
                           (maillist--thread-matches-subject-p
                            cached (plist-get row :subject) id)))
         (fresh (and valid-cache
                     (maillist--cache-up-to-date-p session row cached))))
    (plist-put session :message-window maillist-message-window)
    (etaf-set-value (plist-get session :focused-message) nil)
    (cond
     (fresh
      (plist-put session :user-loading nil)
      (maillist--publish-thread session row cached nil nil))
     (valid-cache
      ;; Show cached messages immediately without a jumping skeleton; refresh
      ;; quietly in the background and keep cached text if the network fails.
      (maillist--publish-thread session row cached nil t)
      (maillist--load-thread session row token cached))
     ;; A huge thread is megabytes over HTTP; show its newest mail from the
     ;; small search feed first when not backed by NNTP.
     ((and (not (maillist-nntp-available-p (plist-get session :source)))
           (integerp (plist-get row :count))
           (>= (plist-get row :count) maillist-fast-open-threshold))
      (etaf-set-value (plist-get session :open)
                      (maillist--thread-placeholder row "正在加载最新一封…"))
      (plist-put session :open-messages nil)
      (plist-put session :open-messages-id nil)
      (maillist--load-newest session row token)
      (maillist--load-thread session row token nil))
     (t
      (etaf-set-value (plist-get session :open)
                      (maillist--thread-placeholder row "正在加载线程…"))
      (plist-put session :open-messages nil)
      (plist-put session :open-messages-id nil)
      (maillist--load-thread session row token nil)))))

(defun maillist--merge-messages (cached fetched)
  "Merge CACHED and FETCHED message lists by `:id' in chronological order."
  (let ((by-id (make-hash-table :test #'equal))
        (merged nil))
    (dolist (m cached)
      (when-let* ((mid (plist-get m :id)))
        (puthash mid m by-id)))
    (dolist (m fetched)
      (when-let* ((mid (plist-get m :id)))
        (puthash mid m by-id)))
    (maphash (lambda (_k v) (push v merged)) by-id)
    (maillist--chronological merged)))

(defun maillist--load-thread-http (session row token &optional on-done)
  "Fetch the body of ROW over HTTP for SESSION generation TOKEN.
When ON-DONE is non-nil, runs silently as a background prefetch and calls
ON-DONE with non-nil on success without touching the open reader."
  (let ((id (plist-get row :id))
        (subject (plist-get row :subject)))
    (unless on-done
      (plist-put session :user-loading t))
    (maillist-fetch-thread
     (plist-get session :source) id
     (lambda (result)
       (unless on-done
         (when (maillist--current-p session token)
           (plist-put session :user-loading nil)))
       (cond
        (on-done
         (let* ((thread (and (maillist--alive-p session)
                             (plist-get result :ok)))
                (messages (plist-get thread :messages)))
           (if (and messages
                    (maillist--thread-matches-subject-p messages subject id))
               (progn
                 (puthash id (float-time)
                          (plist-get session :thread-fetched-at))
                 (maillist--cache-thread session id messages)
                 (maillist--update-row-from-thread session id thread)
                 (funcall on-done t))
             (funcall on-done nil))))
        ((maillist--current-p session token)
         (if-let* ((error (plist-get result :error)))
             (maillist--load-newest-fallback session row token error)
           (let* ((thread (plist-get result :ok))
                  (messages (plist-get thread :messages)))
             (if (and (cl-find id messages
                               :key (lambda (message) (plist-get message :id))
                               :test #'equal)
                      (maillist--thread-matches-subject-p messages subject id))
                 (progn
                   (puthash id (float-time)
                            (plist-get session :thread-fetched-at))
                   (maillist--cache-thread session id messages)
                   (maillist--update-row-from-thread session id thread)
                   (maillist--publish-thread session row messages nil nil)
                   (maillist--apply-view session))
               ;; The archive can merge a thread into an older discussion;
               ;; its document then stops at the entry cap and misses the mail
               ;; the index named.  The subject feed still has them.
               (maillist--load-by-subject session row token)))))))
     subject)))

(defun maillist--load-thread-nntp
    (session row token cached &optional priority on-done)
  "Fetch missing messages of ROW via NNTP pipelining for SESSION.
CACHED holds messages already in SQLite so only new/missing articles are
transferred.  Falls back to HTTP when NNTP has no overview for ROW or fails."
  (let* ((source (plist-get session :source))
         (store (plist-get session :store))
         (list-name (maillist--list-name session))
         (id (plist-get row :id))
         (mids (and store
                    (maillist--store-try
                     "read NNTP thread ids"
                     #'maillist-store--nntp-thread-mids store list-name id))))
    (if (null mids)
        (if on-done
            (funcall on-done nil)
          (maillist--load-thread-http session row token))
      (let* ((have (make-hash-table :test #'equal))
             (_ (dolist (m cached) (puthash (plist-get m :id) t have)))
             (missing (seq-filter (lambda (m) (not (gethash m have))) mids))
             ;; For very long threads, fetch newest messages first so reading
             ;; starts immediately without downloading hundreds of old replies.
             (cap (max maillist-message-window 30))
             (target (if (> (length missing) cap)
                         (last missing cap)
                       missing)))
        (if (null target)
            (progn
              (puthash id (float-time) (plist-get session :thread-fetched-at))
              (if on-done
                  (funcall on-done t)
                (when (maillist--current-p session token)
                  (plist-put session :user-loading nil)
                  (maillist--publish-thread session row cached nil nil)
                  (maillist--apply-view session))))
          (unless on-done
            (plist-put session :user-loading t))
          (maillist-nntp-fetch-articles
           source target
           (lambda (res)
             (unless on-done
               (when (maillist--current-p session token)
                 (plist-put session :user-loading nil)))
             (cond
              (on-done
               (let* ((fetched (and (maillist--alive-p session)
                                    (plist-get res :ok)))
                      (merged (and fetched
                                   (maillist--merge-messages cached fetched))))
                 (if merged
                     (progn
                       (puthash id (float-time)
                                (plist-get session :thread-fetched-at))
                       (maillist--cache-thread session id merged)
                       (maillist--update-row-from-thread
                        session id
                        (list :messages merged
                              :participants
                              (maillist--unique-participants merged)))
                       (funcall on-done t))
                   (funcall on-done nil))))
              ((maillist--current-p session token)
               (let ((fetched (plist-get res :ok)))
                 (if (and (null (plist-get res :error)) fetched)
                     (let ((merged (maillist--merge-messages cached fetched)))
                       (puthash id (float-time)
                                (plist-get session :thread-fetched-at))
                       (maillist--cache-thread session id merged)
                       (maillist--update-row-from-thread
                        session id
                        (list :messages merged
                              :participants
                              (maillist--unique-participants merged)))
                       (maillist--publish-thread session row merged nil nil)
                       (maillist--apply-view session))
                   ;; Fall back seamlessly to HTTP when NNTP fails.
                   (if (eq maillist-transport 'auto)
                       (maillist--load-thread-http session row token)
                     (maillist--load-newest-fallback
                      session row token (plist-get res :error))))))))
           (or priority 'high)))))))

(defun maillist--load-thread (session row token &optional cached)
  "Fetch the body of ROW for SESSION generation TOKEN."
  (if (maillist-nntp-available-p (plist-get session :source))
      (maillist--load-thread-nntp session row token cached 'high nil)
    (maillist--load-thread-http session row token nil)))

(defun maillist--fetch-raw (session id callback)
  "Fetch raw RFC 5322 text of message ID for SESSION, preferring NNTP."
  (let ((source (plist-get session :source)))
    (if (maillist-nntp-available-p source)
        (maillist-nntp-fetch-raw
         source id
         (lambda (res)
           (if (and (plist-get res :error) (eq maillist-transport 'auto))
               (maillist-fetch-raw source id callback)
             (funcall callback res)))
         'high)
      (maillist-fetch-raw source id callback))))

(defun maillist--cache-thread (session id messages)
  "Cache MESSAGES as thread ID of SESSION, replacing any older copy.
An archive merge or a truncated feed must never keep a body that does not
belong to the row the list shows."
  (when-let* ((store (plist-get session :store)))
    (condition-case err
        (maillist-store-save-thread-messages store id messages)
      (error (message "maillist: 无法缓存线程正文：%s"
                      (error-message-string err))))))

(defun maillist--thread-matches-subject-p (messages subject &optional target-id)
  "Return non-nil when MESSAGES belong to the discussion named SUBJECT.
A public-inbox thread can be merged into a massive unrelated discussion by a
reply with broken References; reject mega-threads where fewer than half the
messages share SUBJECT, while tolerating normal mid-thread subject renames in
smaller threads when TARGET-ID itself matches."
  (let* ((wanted (maillist-thread-subject subject))
         (total (length messages))
         (matching (seq-count
                    (lambda (message)
                      (equal wanted
                             (maillist-thread-subject
                              (plist-get message :subject))))
                    messages))
         (target (and target-id
                      (cl-find target-id messages
                               :key (lambda (m) (plist-get m :id))
                               :test #'equal))))
    (or (zerop total)
        (>= (* matching 2) total)
        (and (<= total 100)
             target
             (equal wanted
                    (maillist-thread-subject (plist-get target :subject)))))))

(defun maillist--chronological (messages)
  "Return MESSAGES oldest first with their reply depth recomputed.
The search feed answers newest first, while the thread view needs the archive's
reading order."
  (let ((sorted (sort (copy-sequence messages)
                      (lambda (first second)
                        (string< (or (plist-get first :date) "")
                                 (or (plist-get second :date) ""))))))
    (maillist--compute-depths sorted)))

(defun maillist--load-by-subject (session row token)
  "Show ROW's messages by subject for SESSION generation TOKEN.
Used when the thread document lost the message the index announced."
  (maillist-fetch-subject
   (plist-get session :source) (plist-get row :subject)
   (lambda (result)
     (when (maillist--current-p session token)
       (let ((messages (maillist--chronological
                        (plist-get (plist-get result :ok) :messages))))
         (if (and messages
                  (cl-find (plist-get row :id) messages
                           :key (lambda (message) (plist-get message :id))
                           :test #'equal))
             (progn
               (puthash (plist-get row :id) (float-time)
                        (plist-get session :thread-fetched-at))
               (maillist--cache-thread session (plist-get row :id) messages)
               (maillist--update-row-from-thread
                session (plist-get row :id)
                (list :messages messages
                      :participants (maillist--unique-participants messages)))
               (maillist--publish-thread session row messages nil nil)
               (etaf-set-value
                (plist-get session :open)
                (plist-put (copy-sequence
                            (etaf-value (plist-get session :open)))
                           :meta
                           (format "%d 封 · 档案把该线程并进了旧讨论，按标题显示"
                                   (length messages))))
               (maillist--apply-view session))
           (maillist--load-newest-fallback session row token)))))))

(defun maillist--load-newest-fallback (session row token &optional reason)
  "Show only the newest mail of ROW when no thread document has it.
If cached messages for ROW are already on screen, keep them intact and only
note the offline/refresh failure instead of wiping the reader."
  (let* ((id (plist-get row :id))
         (current-open (etaf-value (plist-get session :open)))
         (has-cached (and current-open
                          (equal (plist-get current-open :id) id)
                          (consp (plist-get current-open :messages)))))
    (if has-cached
        ;; Never discard a cached body just because a background refresh failed.
        (let* ((meta (replace-regexp-in-string
                      " · 正在更新…\\'" "" (or (plist-get current-open :meta) "")))
               (updated (maillist--plist-merge
                         current-open
                         (list :loading nil
                               :refreshing nil
                               :meta (concat meta " · 离线缓存")))))
          (etaf-set-value (plist-get session :open) updated)
          (when reason
            (maillist--toast session 'info
                             (format "刷新失败（%s），当前显示本地缓存" reason) 6)))
      (maillist-fetch-message
       (plist-get session :source) id
       (lambda (result)
         (when (maillist--current-p session token)
           (if-let* ((messages (plist-get (plist-get result :ok) :messages)))
               (progn
                 (maillist--publish-thread session row messages nil nil)
                 (etaf-set-value
                  (plist-get session :open)
                  (plist-put (copy-sequence
                              (etaf-value (plist-get session :open)))
                             :meta
                             "档案的线程数据不完整，只找到这一封（按 g 重试）")))
             (let ((open (etaf-value (plist-get session :open))))
               (when (and open (equal (plist-get open :id) id)
                          (null (plist-get open :messages)))
                 (etaf-set-value
                  (plist-get session :open)
                  (maillist--plist-merge
                   (maillist--thread-placeholder
                    row (or reason "档案没有返回这个线程的邮件，按 g 重试"))
                   (list :loading nil :error t)))
                 (plist-put session :open-messages nil)
                 (plist-put session :open-messages-id nil))))))))))

(defun maillist--load-newest (session row token)
  "Show the newest mail of ROW for SESSION TOKEN while the thread loads."
  (maillist-fetch-message
   (plist-get session :source) (plist-get row :id)
   (lambda (result)
     (when (maillist--current-p session token)
       (when-let* ((messages (plist-get (plist-get result :ok) :messages)))
         (let ((open (etaf-value (plist-get session :open))))
           ;; Only fill the gap: a finished thread is authoritative.
           (when (and (plist-get open :loading)
                      (equal (plist-get open :id) (plist-get row :id)))
             (maillist--publish-thread session row messages t nil)
             (etaf-set-value
              (plist-get session :open)
              (plist-put (copy-sequence (etaf-value (plist-get session :open)))
                         :meta "正在加载完整线程…（先显示最新一封）")))))))))

;;; ---------------------------------------------------------------------------
;;; Selection, navigation and marks
;;; ---------------------------------------------------------------------------

(defun maillist--apply-view (session &optional open-p)
  "Publish the groups, summary and selection SESSION's rows imply.
OPEN-P opens the first row when the previous selection is gone AND the reader
is visible (wide layout or narrow reading state); in a narrow list-only window
it moves selection without fetching or marking unread threads read off-screen."
  (etaf-batch
    (let ((rows (maillist-rows session)))
      (etaf-set-value (plist-get session :groups) (maillist--grouped rows))
      (etaf-set-value (plist-get session :summary) (maillist--summary session))
      (when (and (maillist--alive-p session)
                 rows
                 (not (maillist-selected-row session)))
        (let ((reader-visible (or (not (maillist--narrow-session-p session))
                                  (etaf-value (plist-get session :reading)))))
          (if (and open-p reader-visible)
              (maillist-select session (plist-get (car rows) :id))
            (etaf-set-value (plist-get session :selected)
                            (plist-get (car rows) :id))))))))

(defun maillist-select (session id &optional no-mark)
  "Open the row ID of SESSION.
NO-MARK leaves the read state alone; otherwise the thread is marked read once
its body has been shown, not when the row was selected."
  (when-let* ((row (maillist-row session id)))
    (etaf-batch
      (etaf-set-value (plist-get session :selected) id)
      (plist-put session :sticky-row
                 (when (or (not (eq (etaf-value (plist-get session :scope))
                                    'all))
                           (etaf-value (plist-get session :filters)))
                   id))
      (plist-put session :mark-on-render (not no-mark))
      (maillist--open-thread session row)
      (when (or (not (eq (etaf-value (plist-get session :scope)) 'all))
                (etaf-value (plist-get session :filters)))
        (maillist--apply-view session)))
    (etaf-value (plist-get session :open))))

(defun maillist-move (session delta &optional no-open)
  "Move the selection of SESSION by DELTA rows and open the new row.
When NO-OPEN is non-nil, move the selection highlight without fetching or
marking the row read (used in narrow list-only mode)."
  (let* ((rows (maillist-rows session))
         (current (etaf-value (plist-get session :selected)))
         (found (cl-position current rows
                             :key (lambda (row) (plist-get row :id))
                             :test #'equal))
         ;; A filtered list can lack the old selection; the first move then
         ;; starts at the first row in that direction.
         (index (or found (if (< delta 0) (length rows) -1)))
         (next (and rows
                    (nth (max 0 (min (1- (length rows)) (+ index delta)))
                         rows))))
    (when next
      (let ((id (plist-get next :id)))
        (if no-open
            (progn
              (etaf-set-value (plist-get session :selected) id)
              id)
          (maillist-select session id))))))

(defun maillist-next-unread (session)
  "Open the first unread row after SESSION's selection and return its id.
The walk starts at the row after the selected one, so pressing `n' repeatedly
visits each unread thread once; past the last row it returns nil and leaves
the selection where it was."
  (let* ((rows (maillist-rows session))
         (current (etaf-value (plist-get session :selected)))
         (at (cl-position current rows :key (lambda (row) (plist-get row :id))
                          :test #'equal))
         (rest (nthcdr (if at (1+ at) 0) rows))
         (unread (cl-find-if (lambda (row) (plist-get row :unread)) rest)))
    (when unread
      (maillist-select session (plist-get unread :id))
      (plist-get unread :id))))

(defun maillist-prev-unread (session)
  "Open the nearest unread row before SESSION's selection and return its id.
Returns nil without changing selection when no earlier row is unread."
  (let* ((rows (maillist-rows session))
         (current (etaf-value (plist-get session :selected)))
         (at (cl-position current rows :key (lambda (row) (plist-get row :id))
                          :test #'equal))
         (before (if at (seq-take rows at) rows))
         (unread (cl-find-if (lambda (row) (plist-get row :unread))
                             (reverse before))))
    (when unread
      (maillist-select session (plist-get unread :id))
      (plist-get unread :id))))

(defun maillist-select-edge (session edge &optional no-open)
  "Select the EDGE row of SESSION: `first' or `last'.
When NO-OPEN is non-nil, move selection without opening the reader."
  (let* ((rows (maillist-rows session))
         (row (pcase edge ('last (car (last rows))) (_ (car rows)))))
    (when row
      (let ((id (plist-get row :id)))
        (if no-open
            (etaf-set-value (plist-get session :selected) id)
          (maillist-select session id))
        id))))

(defun maillist-select-message (session id)
  "Focus message ID inside SESSION's open thread and return ID, or nil."
  (let* ((open (etaf-value (plist-get session :open)))
         (found (cl-find id (plist-get open :messages)
                         :key (lambda (m) (plist-get m :id))
                         :test #'equal)))
    (when found
      (etaf-set-value (plist-get session :focused-message) id)
      id)))

(defun maillist-move-message (session delta)
  "Move the focused message in SESSION's open thread by DELTA and return id."
  (let* ((open (etaf-value (plist-get session :open)))
         (messages (plist-get open :messages)))
    (when messages
      (let* ((current (etaf-value (plist-get session :focused-message)))
             (at (cl-position current messages
                              :key (lambda (m) (plist-get m :id))
                              :test #'equal))
             (index (or at (if (< delta 0) (length messages) -1)))
             (next (nth (max 0 (min (1- (length messages)) (+ index delta)))
                        messages))
             (id (plist-get next :id)))
        (etaf-set-value (plist-get session :focused-message) id)
        id))))

(defun maillist-toggle-message (session id)
  "Fold or unfold message ID in the open thread of SESSION.
Also focuses message ID so a subsequent reply targets it.  The fold state
survives a body reload because the session remembers it."
  (let* ((open (etaf-value (plist-get session :open)))
         (message (cl-find id (plist-get open :messages)
                           :key (lambda (item) (plist-get item :id))
                           :test #'equal)))
    (when message
      (let* ((collapsed (not (plist-get message :collapsed)))
             (thread-id (plist-get open :id))
             (known (copy-sequence
                     (gethash thread-id (plist-get session :collapsed))))
             (updated (if collapsed
                          (cl-adjoin id known :test #'equal)
                        (delete id known))))
        (puthash thread-id updated (plist-get session :collapsed))
        (etaf-set-value (plist-get session :focused-message) id)
        (etaf-set-value
         (plist-get session :open)
         (plist-put (copy-sequence open) :messages
                    (mapcar (lambda (item)
                              (if (equal id (plist-get item :id))
                                  (plist-put (copy-sequence item)
                                             :collapsed collapsed)
                                item))
                            (plist-get open :messages))))
        collapsed))))

(defun maillist-toggle-all-messages (session)
  "Collapse every visible message in SESSION's open thread, or expand all.
If any visible message is currently expanded, collapse all of them; otherwise
expand all.  Return non-nil when messages are now collapsed."
  (when-let* ((open (etaf-value (plist-get session :open)))
              (messages (plist-get open :messages)))
    (let* ((collapse-p (cl-some (lambda (m) (not (plist-get m :collapsed)))
                                messages))
           (thread-id (plist-get open :id))
           (ids (if collapse-p
                    (mapcar (lambda (m) (plist-get m :id)) messages)
                  nil)))
      (puthash thread-id ids (plist-get session :collapsed))
      (etaf-set-value
       (plist-get session :open)
       (plist-put (copy-sequence open) :messages
                  (mapcar (lambda (m)
                            (plist-put (copy-sequence m) :collapsed collapse-p))
                          messages)))
      collapse-p)))

(defun maillist-toggle-quotes (session)
  "Toggle collapsing long quoted blocks inside SESSION's reader.
Return the new boolean state (non-nil means quotes are collapsed)."
  (let ((next (not (etaf-value (plist-get session :hide-quotes)))))
    (etaf-set-value (plist-get session :hide-quotes) next)
    next))

(defun maillist-toggle-star (session)
  "Toggle the star of SESSION's selected row and persist it."
  (when-let* ((row (maillist-selected-row session)))
    (let ((starred (not (plist-get row :starred)))
          (id (plist-get row :id)))
      (when (eq (etaf-value (plist-get session :scope)) 'starred)
        (plist-put session :sticky-row id))
      (maillist--replace-row session id (list :starred starred) t)
      (when-let* ((open (etaf-value (plist-get session :open))))
        (when (equal (plist-get open :id) id)
          (etaf-set-value (plist-get session :open)
                          (plist-put (copy-sequence open) :starred starred))))
      (maillist--persist-mark session id)
      (maillist--apply-view session)
      starred)))

(defun maillist-set-read (session id read)
  "Set thread ID of SESSION read or unread, persist the mark and return it.
Marking a thread unread puts it back in the queue, and a sync does not undo
it; marking read clears `:new' and records the current snapshot."
  (when-let* ((row (maillist-row session id)))
    (let ((unread (not (and read t))))
      (unless (eq (and (plist-get row :unread) t) unread)
        (maillist--replace-row
         session id
         (if unread
             (list :unread t :read-date nil :read-count nil :new-since nil)
           (list :unread nil :new nil
                 :read-date (plist-get row :date)
                 :read-count (plist-get row :count)))
         t)
        (maillist--persist-mark session id)
        (maillist--apply-view session))
      (not unread))))

(defun maillist-mark-all-read (session)
  "Mark every row SESSION shows read and return how many changed.
One scope or search result is what the reader sees, so that is what the
command covers; the marks go to the store in one transaction."
  (let* ((rows (maillist-rows session))
         (unread (seq-filter (lambda (row) (plist-get row :unread)) rows)))
    (when unread
      (let ((by-id (maillist--known-table unread)))
        (etaf-set-value
         (plist-get session :threads)
         (mapcar (lambda (row)
                   (if (gethash (plist-get row :id) by-id)
                       (maillist--plist-merge
                        row (list :unread nil :new nil
                                  :read-date (plist-get row :date)
                                  :read-count (plist-get row :count)))
                     row))
                 (etaf-value (plist-get session :threads))))
        (plist-put session :archive-threads
                   (mapcar (lambda (row)
                             (if (gethash (plist-get row :id) by-id)
                                 (maillist--plist-merge
                                  row (list :unread nil :new nil
                                            :read-date (plist-get row :date)
                                            :read-count (plist-get row :count)))
                               row))
                           (plist-get session :archive-threads)))
        (maillist--persist-marks
         session
         (mapcar (lambda (row)
                   (list (plist-get row :id) t (and (plist-get row :starred) t)
                         (plist-get row :date) (plist-get row :count)))
                 unread))
        (maillist--apply-view session)))
    (length unread)))

(provide 'maillist-threads)
;;; maillist-threads.el ends here
