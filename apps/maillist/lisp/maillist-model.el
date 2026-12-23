;;; maillist-model.el --- State of maillist -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The model owns every value a View reads: the thread rows, the groups they
;; are shown in, the open thread, the scope, the focused message, quote
;; folding, search input and sync status.  The archive's authoritative rows
;; live in `:archive-threads' separately from `:threads' (which may display
;; search results), so clearing a search restores the cached list instantly
;; and background syncs never contaminate SQLite with search rows.
;;
;; Reading is a two-stage load.  Cached rows appear immediately, the archive
;; index merges into them when it arrives, and thread bodies are fetched when
;; a row is opened.  Marks record the last-read snapshot (`:read-date' and
;; `:read-count') so new replies on a previously read discussion re-surface as
;; unread and new.  Cached bodies stay on screen when a background refresh
;; fails offline.
;;
;; Every asynchronous answer carries a generation number so a slow reply for a
;; previously selected row never overwrites the current one.
;;
;; Lower row/source primitives live in `maillist-rows' and thread loading,
;; selection and mark operations live in `maillist-threads'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'maillist-service)
(require 'maillist-nntp)
(require 'maillist-store)
(require 'maillist-rows)
(require 'maillist-threads)

;;; ---------------------------------------------------------------------------
;;; Sync & batched author prefetch
;;; ---------------------------------------------------------------------------

(defun maillist--store-rows (session &optional rows)
  "Persist SESSION's `:archive-threads' (or ROWS) when it has a store."
  (when-let* ((store (plist-get session :store))
              (target (or rows (plist-get session :archive-threads))))
    (condition-case err
        (maillist-store-save-threads store (maillist--list-name session) target)
      (error (message "maillist: 无法保存线程列表：%s"
                      (error-message-string err))))))

(defun maillist--merge-authors (rows hints)
  "Return ROWS with missing authors filled from HINTS alist (ID . AUTHOR)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (pair hints)
      (when (and (car pair) (cdr pair) (not (string-empty-p (cdr pair))))
        (puthash (car pair) (cdr pair) table)))
    (mapcar
     (lambda (row)
       (let ((author (plist-get row :author))
             (hint (gethash (plist-get row :id) table)))
         (if (or (and author (not (string-empty-p author))) (null hint))
             row
           (maillist--plist-merge row (list :author hint)))))
     rows)))

(defun maillist--apply-author-hints (session hints)
  "Apply HINTS (alist of ID . AUTHOR) to SESSION in one update and one save."
  (when hints
    (let* ((archive (maillist--merge-authors
                     (plist-get session :archive-threads) hints))
           (changed-ids (mapcar #'car hints)))
      (plist-put session :archive-threads archive)
      (if (maillist--archive-list-p session)
          (progn
            (etaf-set-value (plist-get session :threads) archive)
            (etaf-set-value (plist-get session :groups)
                            (maillist--grouped (maillist-rows session))))
        (etaf-set-value (plist-get session :threads)
                        (maillist--merge-authors
                         (etaf-value (plist-get session :threads)) hints))
        (etaf-set-value (plist-get session :groups)
                        (maillist--grouped (maillist-rows session))))
      (maillist--store-rows
       session
       (seq-filter (lambda (row) (member (plist-get row :id) changed-ids))
                   archive)))))

(defun maillist--cache-recent-singles (session messages)
  "Cache bodies of single-message threads received inside `new.atom' MESSAGES."
  (when (and messages (plist-get session :store))
    (let* ((store (plist-get session :store))
           (by-id (make-hash-table :test #'equal))
           (singles nil))
      (dolist (m messages)
        (when-let* ((mid (plist-get m :id)))
          (puthash mid m by-id)))
      (dolist (row (plist-get session :archive-threads))
        (let ((id (plist-get row :id))
              (cnt (plist-get row :count)))
          (when (and (or (null cnt) (= cnt 1))
                     (gethash id by-id))
            (push id singles))))
      (when singles
        (let ((cached (maillist-store--cached-thread-ids store singles)))
          (dolist (id singles)
            (unless (gethash id cached)
              (let ((msg (gethash id by-id)))
                (maillist--cache-thread session id (list msg))
                (puthash id (float-time)
                         (plist-get session :thread-fetched-at))))))))))

(defun maillist--fetch-authors (session token &optional then)
  "Fill missing authors and single-message bodies from `new.atom', then THEN."
  (maillist--fetch-recent-payload
   (plist-get session :source)
   (lambda (result)
     (when (maillist--current-sync-p session token)
       (when-let* ((payload (plist-get result :ok)))
         (when-let* ((hints (plist-get payload :hints)))
           (maillist--apply-author-hints session hints))
         (when-let* ((msgs (plist-get payload :messages)))
           (maillist--cache-recent-singles session msgs)))
       (when then (funcall then))))))

(defun maillist--prefetch-continue
    (session token rest failures batch-failures size)
  "Continue the sender prefetch of SESSION after one batch."
  (cond
   ((>= batch-failures size)
    (unless (plist-get session :prefetch-retried)
      (plist-put session :prefetch-retried t)
      (run-at-time 30 nil
                   (lambda ()
                     (when (maillist--current-sync-p session token)
                       (maillist--prefetch session token))))))
   (rest
    (run-at-time 0.4 nil
                 (lambda ()
                   (maillist--prefetch-batch
                    session token rest (+ failures batch-failures)))))))

(defun maillist--prefetch-batch (session token queue failures)
  "Fetch QUEUE in polite batches for SESSION generation TOKEN.
Yields automatically while a user-initiated thread load is in flight so
background `/raw' requests never contend with opening a thread."
  (when (and (maillist--current-sync-p session token) queue)
    (if (plist-get session :user-loading)
        (run-at-time 0.8 nil
                     (lambda ()
                       (maillist--prefetch-batch session token queue failures)))
      (let* ((size (max 1 maillist-prefetch-parallel))
             (batch (seq-take queue size))
             (rest (seq-drop queue size))
             (pending (length batch))
             (batch-failures 0)
             (resolved nil))
        (dolist (row batch)
          (let ((id (plist-get row :id)))
            (maillist-fetch-author
             (plist-get session :source) id
             (lambda (result)
               (when (maillist--current-sync-p session token)
                 (if (plist-get result :error)
                     (cl-incf batch-failures)
                   (when-let* ((name (plist-get result :ok)))
                     (unless (string-empty-p name)
                       (push (cons id name) resolved))))
                 (cl-decf pending)
                 (when (zerop pending)
                   (when resolved
                     (maillist--apply-author-hints session resolved))
                   (maillist--prefetch-continue
                    session token rest failures batch-failures size)))))))))))

(defun maillist--prefetch (session token)
  "Fill the senders of `:archive-threads' that still lack one."
  (when (> maillist-prefetch-threads 0)
    (plist-put session :prefetch-retried nil)
    (maillist--prefetch-batch
     session token
     (seq-take
      (seq-filter (lambda (row)
                    (string-empty-p (or (plist-get row :author) "")))
                  (plist-get session :archive-threads))
      maillist-prefetch-threads)
     0)))

(defun maillist--cancel-body-prefetch (session)
  "Cancel any scheduled background body prefetch timer on SESSION."
  (when-let* ((timer (plist-get session :body-prefetch-timer)))
    (when (timerp timer) (cancel-timer timer))
    (plist-put session :body-prefetch-timer nil)))

(defun maillist--prefetch-bodies-step (session token queue)
  "Quietly pre-cache thread bodies in QUEUE, one at a time, yielding to user."
  (when (and (maillist--current-sync-p session token) queue)
    (if (plist-get session :user-loading)
        (plist-put session :body-prefetch-timer
                   (run-at-time
                    1.0 nil
                    (lambda ()
                      (plist-put session :body-prefetch-timer nil)
                      (maillist--prefetch-bodies-step session token queue))))
      (let* ((row (car queue))
             (rest (cdr queue))
             (use-nntp (maillist-nntp-available-p (plist-get session :source)))
             (delay (if use-nntp 0.25 1.0))
             (next
              (lambda (_ok)
                (when (and (maillist--current-sync-p session token) rest)
                  (plist-put session :body-prefetch-timer
                             (run-at-time
                              delay nil
                              (lambda ()
                                (plist-put session :body-prefetch-timer nil)
                                (maillist--prefetch-bodies-step
                                 session token rest))))))))
        (if use-nntp
            (maillist--load-thread-nntp session row token nil 'low next)
          (maillist--load-thread-http session row token next))))))

(defun maillist--schedule-body-prefetch (session token)
  "Schedule background body prefetching for top uncached threads of SESSION."
  (maillist--cancel-body-prefetch session)
  (when (and (> maillist-prefetch-bodies 0)
             (plist-get session :store)
             (maillist--current-sync-p session token))
    (plist-put
     session :body-prefetch-timer
     (run-at-time
      0.8 nil
      (lambda ()
        (plist-put session :body-prefetch-timer nil)
        (when (maillist--current-sync-p session token)
          (let* ((store (plist-get session :store))
                 (use-nntp (maillist-nntp-available-p
                            (plist-get session :source)))
                 (limit (if use-nntp
                            maillist-prefetch-bodies
                          (min 4 maillist-prefetch-bodies)))
                 (rows (plist-get session :archive-threads))
                 (unread (seq-filter (lambda (r) (plist-get r :unread)) rows))
                 (ordered (append unread
                                  (seq-filter
                                   (lambda (r) (not (plist-get r :unread)))
                                   rows)))
                 (eligible
                  (if use-nntp
                      ordered
                    (seq-filter
                     (lambda (r)
                       (let ((c (plist-get r :count)))
                         (or (null c) (<= c 15))))
                     ordered)))
                 (sample (seq-take eligible (* limit 3)))
                 (cached (maillist-store--cached-thread-ids
                          store
                          (mapcar (lambda (r) (plist-get r :id)) sample)))
                 (queue (seq-take
                         (seq-filter
                          (lambda (r)
                            (not (gethash (plist-get r :id) cached)))
                          sample)
                         limit)))
            (when queue
              (maillist--prefetch-bodies-step session token queue)))))))))

(defun maillist--finish-sync (session token fetched next-cursor quiet used-nntp)
  "Apply FETCHED rows from a completed sync of SESSION generation TOKEN."
  (let* ((had-sync (plist-get session :last-sync))
         (rows (maillist--window-rows fetched session))
         (news (seq-count (lambda (row) (plist-get row :new)) rows)))
    (plist-put session :archive-threads rows)
    (when next-cursor
      (plist-put session :next-cursor next-cursor))
    (plist-put session :last-sync (current-time))
    (maillist--store-rows session rows)
    (maillist--prune session)
    (when (maillist--archive-list-p session)
      (etaf-set-value (plist-get session :threads) rows)
      (maillist--apply-view session t))
    (maillist--status session 'idle "")
    (cond
     ((and quiet (> news 0))
      (maillist--toast session 'info (format "%d 个新动态" news) 6))
     ((and (not quiet) had-sync)
      (maillist--toast session 'info
                       (if (> news 0)
                           (format "同步完成 · %d 个新动态" news)
                         "同步完成 · 已是最新")
                       3)))
    (if used-nntp
        ;; NNTP XOVER already carries every sender; go straight to body warmup.
        (maillist--schedule-body-prefetch session token)
      ;; Wait for `new.atom' before prefetching `/raw' so newest threads are
      ;; not fetched twice, then warm top uncached bodies gently.
      (maillist--fetch-authors
       session token
       (lambda ()
         (maillist--prefetch session token)
         (maillist--schedule-body-prefetch session token))))))

(defun maillist--refresh-http (session token quiet)
  "Sync SESSION generation TOKEN from its HTTP public-inbox index page."
  (maillist--fetch-index-page
   (plist-get session :source)
   (lambda (result)
     (when (maillist--current-sync-p session token)
       (if-let* ((error (plist-get result :error)))
           (maillist--status session 'error
                             (format "同步失败：%s · 按 g 重试" error))
         (let ((payload (plist-get result :ok)))
           (maillist--finish-sync
            session token
            (plist-get payload :rows)
            (plist-get payload :next)
            quiet nil)))))))

(defun maillist--merge-nntp-articles (existing fresh)
  "Return combined NNTP article list deduplicated by `:artnum'."
  (let ((by-num (make-hash-table :test #'eql))
        (out nil))
    (dolist (a existing)
      (puthash (plist-get a :artnum) a by-num))
    (dolist (a fresh)
      (puthash (plist-get a :artnum) a by-num))
    (maphash (lambda (_k v) (push v out)) by-num)
    out))

(defun maillist--refresh-nntp (session token quiet)
  "Sync SESSION generation TOKEN incrementally via NNTP, falling back to HTTP."
  (let* ((source (plist-get session :source))
         (store (plist-get session :store))
         (list-name (maillist--list-name session))
         (range (and store
                     (maillist--store-try
                      "read NNTP range"
                      #'maillist-store--nntp-range store list-name)))
         (stored-high (cdr range)))
    (maillist-nntp-fetch-overview
     source
     (lambda (result)
       (when (maillist--current-sync-p session token)
         (if-let* ((err (plist-get result :error)))
             (if (eq maillist-transport 'auto)
                 (maillist--refresh-http session token quiet)
               (maillist--status session 'error
                                 (format "同步失败：%s · 按 g 重试" err)))
           (let* ((payload (plist-get result :ok))
                  (fresh (plist-get payload :articles))
                  (existing (and store
                                 (maillist--store-try
                                  "read NNTP articles"
                                  #'maillist-store--nntp-articles
                                  store list-name)))
                  (combined (maillist--merge-nntp-articles existing fresh))
                  (rows (and combined (maillist-nntp-group-articles combined))))
             ;; Persist newly fetched articles with canonical :root-id.
             (when (and store fresh)
               (maillist--store-try
                "save NNTP articles"
                #'maillist-store--save-nntp-articles store list-name combined))
             (if rows
                 (maillist--finish-sync session token rows nil quiet t)
               ;; Empty NNTP group or overview: fall back to HTTP if allowed.
               (if (and (null (plist-get session :archive-threads))
                        (eq maillist-transport 'auto))
                   (maillist--refresh-http session token quiet)
                 (plist-put session :last-sync (current-time))
                 (maillist--status session 'idle "")
                 (maillist--schedule-body-prefetch session token)))))))
     stored-high nil 'high)))

(defun maillist-refresh (session &optional quiet)
  "Reload SESSION's thread list from its archive.
QUIET keeps a background sync out of the notice area; a failure still
reports, because a client that hides its errors cannot be trusted with mail.
If a search is currently active, the fetched archive rows update
`:archive-threads' and SQLite without overwriting the visible search view.
Uses persistent incremental NNTP when the source declares `:nntp', falling back
transparently to HTTP."
  (when (maillist--alive-p session)
    (let ((token (cl-incf (plist-get session :sync-token)))
          (source (plist-get session :source)))
      (maillist--cancel-body-prefetch session)
      (unless quiet
        (maillist-nntp-clear-cooldown source)
        (maillist--status session 'loading "正在同步邮件列表…"))
      (if (maillist-nntp-available-p source)
          (maillist--refresh-nntp session token quiet)
        (maillist--refresh-http session token quiet)))))

(defun maillist--prune (session)
  "Drop what SESSION's store no longer needs after a sync."
  (when-let* ((store (plist-get session :store)))
    (condition-case err
        (maillist-store-prune store (maillist--list-name session))
      (error (message "maillist: 无法清理缓存：%s"
                      (error-message-string err))))))

(defun maillist-set-scope (session scope)
  "Show only SCOPE (`all', `unread' or `starred') rows of SESSION."
  (plist-put session :sticky-row nil)
  (etaf-set-value (plist-get session :scope) scope)
  (maillist--apply-view session))

;;; ---------------------------------------------------------------------------
;;; Search
;;; ---------------------------------------------------------------------------

(defun maillist--restore-archive-list (session)
  "Restore SESSION's visible list from `:archive-threads' without network I/O."
  (let ((archive (plist-get session :archive-threads)))
    (plist-put session :sticky-row nil)
    (etaf-set-value (plist-get session :query) "")
    (etaf-set-value (plist-get session :search-input) "")
    (etaf-set-value (plist-get session :filters) nil)
    (if archive
        (progn
          (etaf-set-value (plist-get session :threads) archive)
          (maillist--apply-view session)
          (maillist--status session 'idle ""))
      (plist-put session :last-sync nil)
      (maillist-refresh session))))

(defun maillist-search (session text)
  "Search SESSION's archive for TEXT.
An empty TEXT returns immediately to `:archive-threads'.  TEXT may name
fields (`from:', `to:', `subject:', `body:', `message:', optionally negated
with `-'), a date range (`after:', `before:') and local marks (`is:unread',
`is:read', `is:starred' and `-is:...').  A query naming only local marks
filters `:archive-threads' without a request.  When the archive cannot answer,
cached threads and bodies answer locally using the structured query terms."
  (let* ((query (string-trim (or text "")))
         (compiled (maillist-compile-query query))
         (remote (plist-get compiled :query))
         (filters (plist-get compiled :filters))
         (terms (plist-get compiled :terms)))
    (plist-put session :sticky-row nil)
    (etaf-set-value (plist-get session :search-input) query)
    (etaf-set-value (plist-get session :query) query)
    (maillist--remember-query session query)
    (etaf-set-value (plist-get session :filters) filters)
    (etaf-set-value (plist-get session :scope) 'all)
    (cond
     ((string-empty-p query)
      (maillist--restore-archive-list session))
     ((string-empty-p remote)
      ;; Only local filters: always filter the authoritative archive list.
      (etaf-set-value (plist-get session :threads)
                      (plist-get session :archive-threads))
      (maillist--clear-open session)
      (maillist--apply-view session)
      (maillist--status session 'idle "")
      (when (null (maillist-rows session))
        (maillist--toast session 'info "当前列表没有符合条件的线程" 5)))
     (t
      (let ((token (cl-incf (plist-get session :sync-token))))
        (maillist--status session 'loading (format "正在搜索「%s」…" query))
        (maillist-fetch-search
         (plist-get session :source) remote
         (lambda (result)
           (when (maillist--current-sync-p session token)
             (if-let* ((error (plist-get result :error)))
                 (let ((local (maillist--local-search session terms remote)))
                   (if local
                       (progn
                         (maillist--clear-open session)
                         (maillist--apply-view session)
                         (maillist--status session 'idle "")
                         (maillist--toast
                          session 'info
                          (format "档案不可用，显示 %d 条本地缓存结果" local)
                          8))
                     (maillist--status session 'error
                                       (format "搜索失败：%s · 按 g 重试" error))))
               (let ((rows (maillist--merge-rows
                            (plist-get result :ok) session
                            (plist-get session :archive-threads))))
                 ;; The reader starts empty for a new result set; a failed
                 ;; request leaves the thread the reader already had.
                 (maillist--clear-open session)
                 (etaf-set-value (plist-get session :threads) rows)
                 (maillist--apply-view session)
                 (maillist--status session 'idle "")
                 (when (null (maillist-rows session))
                   (maillist--toast session 'info
                                    "没有匹配的线程，清空搜索框回到列表" 5))))))))))))

(defun maillist-recall-query (session &optional forward)
  "Search SESSION again with an older or newer query from its history.
History holds the queries this client ran, newest first.  Without FORWARD the
walk moves toward the oldest query and, past it, to the archive's own list;
FORWARD moves back toward the newest.  Return the query now shown, empty for
the list."
  (let* ((history (plist-get session :query-history))
         (current (or (etaf-value (plist-get session :query)) ""))
         (at (cl-position current history :test #'equal))
         (index (if forward (if at (1- at) 0) (if at (1+ at) 0)))
         (query (if (and (>= index 0) (< index (length history)))
                    (nth index history)
                  "")))
    (maillist-search session query)
    query))

(defun maillist--local-search (session terms raw-text)
  "Show cached threads of SESSION matching structured TERMS (or RAW-TEXT).
Return how many rows the list now holds, or nil when nothing matched.  Rows
are resolved from `:archive-threads' so consecutive offline searches always
cover the entire cached list."
  (let* ((store (plist-get session :store))
         (list-name (maillist--list-name session))
         (hits (and store
                    (if terms
                        (maillist-store--search-local
                         store list-name terms maillist-local-search-limit)
                      (maillist-store-search-bodies
                       store raw-text maillist-local-search-limit list-name))))
         (snippets (make-hash-table :test #'equal))
         (matched (make-hash-table :test #'equal))
         (rows nil))
    (dolist (hit hits)
      (puthash (car hit) t matched)
      (when (and (cdr hit) (not (gethash (car hit) snippets)))
        (puthash (car hit) (cdr hit) snippets)))
    (dolist (row (plist-get session :archive-threads))
      (let ((id (plist-get row :id)))
        (when (gethash id matched)
          (let ((snippet (gethash id snippets)))
            (push (if (and snippet (not (string-empty-p snippet)))
                      (maillist--plist-merge row (list :snippet snippet))
                    row)
                  rows)))))
    (when rows
      (etaf-set-value (plist-get session :threads) (maillist--by-date rows))
      (length rows))))

;;; ---------------------------------------------------------------------------
;;; Older mail pagination
;;; ---------------------------------------------------------------------------

(defun maillist--oldest-date (rows)
  "Return the oldest `:date' of ROWS, or nil."
  (let (dates)
    (dolist (row rows)
      (when-let* ((date (plist-get row :date)))
        (push date dates)))
    (car (sort dates #'string<))))

(defun maillist--older-rows (session older)
  "Return OLDER rows extending SESSION's `:archive-threads', newest first.
A search answers per message, so rows are grouped one per subject (newest of
each), deduplicated against known ids and subjects, and filtered strictly
before the oldest timestamp held so same-day earlier mail is not skipped."
  (let* ((rows (plist-get session :archive-threads))
         (oldest (maillist--oldest-date rows))
         (known (make-hash-table :test #'equal))
         (subjects (make-hash-table :test #'equal))
         kept)
    (dolist (row rows)
      (puthash (plist-get row :id) t known)
      (puthash (downcase (maillist-thread-subject
                          (or (plist-get row :subject) "")))
               t subjects))
    (dolist (row (sort (copy-sequence older)
                       (lambda (a b)
                         (string> (or (plist-get a :date) "")
                                  (or (plist-get b :date) "")))))
      (let ((subject (downcase (maillist-thread-subject
                                (or (plist-get row :subject) ""))))
            (date (plist-get row :date)))
        (when (and date
                   (not (gethash (plist-get row :id) known))
                   (not (gethash subject subjects))
                   (or (null oldest) (string< date oldest)))
          (puthash (plist-get row :id) t known)
          (puthash subject t subjects)
          (push (maillist--plist-merge row (list :unread t :new nil)) kept))))
    (seq-take (nreverse kept) maillist-older-batch)))

(defun maillist--apply-older-rows (session added)
  "Append ADDED older rows into SESSION's archive list, persist and notify."
  (let* ((count (length added))
         (combined (maillist--by-date
                    (append added (plist-get session :archive-threads)))))
    (plist-put session :archive-threads combined)
    (when (maillist--archive-list-p session)
      (etaf-set-value (plist-get session :threads) combined))
    (maillist--store-rows session combined)
    (maillist--apply-view session)
    (maillist--status session 'idle "")
    (maillist--toast session 'info
                     (if (> count 0)
                         (format "已取回 %d 封更早的邮件" count)
                       "没有更多更早的邮件了")
                     6)))

(defun maillist--load-older-via-search (session token query offset attempts)
  "Fetch older mail for SESSION generation TOKEN via search QUERY at OFFSET.
If a full page contains only already-seen messages from the cutoff day, step
OFFSET forward (up to ATTEMPTS) so busy 200+ msg/day dates never deadlock."
  (maillist-fetch-search
   (plist-get session :source) query
   (lambda (result)
     (when (maillist--current-sync-p session token)
       (if-let* ((error (plist-get result :error)))
           (maillist--status session 'error
                             (format "取更早的邮件失败：%s · 按 o 重试" error))
         (let* ((raw (plist-get result :ok))
                (rows (maillist--older-rows session raw)))
           (if (and (null rows) (>= (length raw) 100) (> attempts 0))
               (maillist--load-older-via-search
                session token query (+ offset (length raw)) (1- attempts))
             (maillist--apply-older-rows session rows))))))
   offset))

(defun maillist--load-older-http (session token)
  "Fetch older mail for SESSION TOKEN via HTTP cursor or date search."
  (let ((cursor (plist-get session :next-cursor)))
    (if cursor
        (maillist--fetch-index-page
         (plist-get session :source)
         (lambda (result)
           (when (maillist--current-sync-p session token)
             (if-let* ((error (plist-get result :error)))
                 (maillist--status session 'error
                                   (format "取更早的邮件失败：%s · 按 o 重试" error))
               (let* ((payload (plist-get result :ok))
                      (fetched (plist-get payload :rows))
                      (next (plist-get payload :next))
                      (known (maillist--known-table
                              (plist-get session :archive-threads)))
                      (fresh (seq-filter
                              (lambda (r)
                                (not (gethash (plist-get r :id) known)))
                              (maillist--merge-rows
                               fetched session
                               (plist-get session :archive-threads))))
                      (added (mapcar (lambda (r)
                                       (maillist--plist-merge r (list :new nil)))
                                     fresh)))
                 (plist-put session :next-cursor
                            (and next (not (equal next cursor)) next))
                 (maillist--apply-older-rows session added)
                 (maillist--prefetch session token)))))
         cursor)
      (let* ((oldest (maillist--oldest-date
                      (plist-get session :archive-threads)))
             (query (if oldest (format "d:..%s" (substring oldest 0 10)) "d:..")))
        (maillist--load-older-via-search session token query 0 3)))))

(defun maillist--load-older-nntp (session token stored-low)
  "Fetch older articles below STORED-LOW for SESSION generation TOKEN via NNTP."
  (let* ((source (plist-get session :source))
         (store (plist-get session :store))
         (list-name (maillist--list-name session))
         (end-art (1- stored-low))
         (start-art (max 1 (- stored-low maillist-nntp-older-batch))))
    (if (< end-art 1)
        (progn
          (maillist--status session 'idle "")
          (maillist--toast session 'info "没有更多更早的邮件了" 6))
      (maillist-nntp-fetch-overview
       source
       (lambda (result)
         (when (maillist--current-sync-p session token)
           (if-let* ((err (plist-get result :error)))
               (if (eq maillist-transport 'auto)
                   (maillist--load-older-http session token)
                 (maillist--status session 'error
                                   (format "取更早的邮件失败：%s · 按 o 重试" err)))
             (let* ((payload (plist-get result :ok))
                    (fresh (plist-get payload :articles))
                    (existing (and store
                                   (maillist--store-try
                                    "read NNTP articles"
                                    #'maillist-store--nntp-articles
                                    store list-name)))
                    (combined (maillist--merge-nntp-articles existing fresh))
                    (grouped (and combined
                                  (maillist-nntp-group-articles combined)))
                    (known (maillist--known-table
                            (plist-get session :archive-threads)))
                    (added (mapcar (lambda (r)
                                     (maillist--plist-merge
                                      r (list :unread t :new nil)))
                                   (seq-filter
                                    (lambda (r)
                                      (not (gethash (plist-get r :id) known)))
                                    grouped))))
               (when (and store fresh)
                 (maillist--store-try
                  "save NNTP articles"
                  #'maillist-store--save-nntp-articles
                  store list-name combined))
               (maillist--apply-older-rows session added)))))
       start-art end-art 'high))))

(defun maillist-load-older (session)
  "Add mail older than SESSION's list.
Uses NNTP `XOVER' paging when the source is backed by NNTP; otherwise pages
the archive's native `?t=...' index cursor or falls back to date search with
timestamp comparison and automatic offset stepping."
  (when (maillist--alive-p session)
    (if (not (maillist--archive-list-p session))
        (maillist--toast session 'info "搜索视图下无法加载更早档案，请先清空搜索框" 5)
      (let* ((token (cl-incf (plist-get session :sync-token)))
             (source (plist-get session :source))
             (store (plist-get session :store))
             (range (and store (maillist-nntp-available-p source)
                         (maillist--store-try
                          "read NNTP range"
                          #'maillist-store--nntp-range
                          store (maillist--list-name session)))))
        (maillist--status session 'loading "正在取更早的邮件…")
        (if (and range (car range))
            (maillist--load-older-nntp session token (car range))
          (maillist--load-older-http session token))))))

;;; ---------------------------------------------------------------------------
;;; Lifecycle
;;; ---------------------------------------------------------------------------

(defun maillist-dispose (session)
  "Release SESSION's store, cancel timers and ignore late archive answers."
  (when (plist-get session :alive)
    (plist-put session :alive nil)
    (setq maillist--live-sessions (max 0 (1- maillist--live-sessions)))
    (when (zerop maillist--live-sessions)
      (maillist-nntp-close-all)))
  (dolist (key '(:toast-timer :refresh-timer :search-timer
                              :body-prefetch-timer))
    (when-let* ((timer (plist-get session key)))
      (when (timerp timer) (cancel-timer timer))
      (plist-put session key nil)))
  (when-let* ((store (plist-get session :store)))
    (maillist--store-try "close store" #'maillist-store-close store)))

;;; ---------------------------------------------------------------------------
;;; Creation
;;; ---------------------------------------------------------------------------

(cl-defun maillist-create (&key list)
  "Create a client session over the archive LIST.
LIST defaults to the one this client opened last, then to
`maillist-default-list'; rows come from the local cache first and from the
archive after `maillist-refresh'.  The return value is the session plist
whose refs the Views read."
  (let* ((store (maillist-store-open))
         (_ (maillist--merge-custom-sources store))
         (name (or list (maillist--remembered-list store)
                   maillist-default-list))
         (source (or (cl-find name maillist-sources
                              :key (lambda (s) (plist-get s :name))
                              :test #'equal)
                     (cl-find maillist-default-list maillist-sources
                              :key (lambda (s) (plist-get s :name))
                              :test #'equal)
                     (car maillist-sources)))
         (marks (and store
                     (maillist--store-try
                      "read marks" #'maillist-store-marks store)))
         (cached (or (and store
                          (maillist--store-try
                           "load cached threads"
                           (lambda ()
                             (maillist-store-adopt-threads
                              store (plist-get source :name))
                             (maillist-store-threads
                              store (plist-get source :name)))))
                     '()))
         (rows (maillist--by-date
                (mapcar (lambda (record)
                          (maillist--row-from-record
                           record (cdr (assoc (plist-get record :id) marks))))
                        cached)))
         (saved-width (when store
                        (when-let* ((raw (maillist--store-try
                                          "read list width"
                                          #'maillist-store-setting
                                          "list-width" store)))
                          (let ((n (string-to-number raw)))
                            (and (> n 0) n)))))
         (session
          (list :source source
                :store store
                :alive t
                :token 0
                :sync-token 0
                :last-sync nil
                :next-cursor nil
                :refresh-timer nil
                :search-timer nil
                :toast-timer nil
                :body-prefetch-timer nil
                :user-loading nil
                :query-history nil
                :mark-on-render nil
                :sticky-row nil
                :archive-threads rows
                :thread-fetched-at (make-hash-table :test #'equal)
                :threads (maillist--ref rows 'maillist-threads)
                :groups (maillist--ref (maillist--grouped rows)
                                       'maillist-groups)
                :open (maillist--ref nil 'maillist-open)
                :selected (maillist--ref nil 'maillist-selected)
                :focused-message (maillist--ref nil 'maillist-focused-message)
                :hide-quotes (maillist--ref nil 'maillist-hide-quotes)
                :scope (maillist--ref 'all 'maillist-scope)
                :query (maillist--ref "" 'maillist-query)
                :search-input (maillist--ref "" 'maillist-search-input)
                :filters (maillist--ref nil 'maillist-filters)
                :summary (maillist--ref "" 'maillist-summary)
                :status (maillist--ref (list :kind 'idle :text "")
                                       'maillist-status)
                :toast (maillist--ref nil 'maillist-toast)
                :reading (maillist--ref nil 'maillist-reading)
                :collapsed (make-hash-table :test #'equal)
                :message-window maillist-message-window
                :open-messages nil
                :open-messages-id nil
                :viewport (maillist--ref 160 'maillist-viewport)
                :viewport-px (maillist--ref 0 'maillist-viewport-px)
                :viewport-rows (maillist--ref 24 'maillist-rows)
                :list-width (maillist--ref (or saved-width 0)
                                           'maillist-list-width))))
    (cl-incf maillist--live-sessions)
    (when store
      (maillist--store-try
       "save last list"
       #'maillist-store-save-setting "last-list" (plist-get source :name) store)
      (maillist--prune session))
    (etaf-set-value (plist-get session :summary) (maillist--summary session))
    (when-let* ((backup (and store (maillist-store-rebuilt store))))
      (maillist--toast session 'info
                       (format "缓存无法读取，列表已重建（旧文件 %s）"
                               (file-name-nondirectory backup))
                       12))
    session))

(provide 'maillist-model)
;;; maillist-model.el ends here
