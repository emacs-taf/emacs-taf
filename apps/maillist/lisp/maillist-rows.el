;;; maillist-rows.el --- Rows, options and source registry for maillist -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Lower model layer for maillist: customization variables, custom archive
;; source persistence, session state helpers, store error wrapper, row
;; merging/sorting/filtering, date grouping, summary formatting and mark
;; persistence.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'maillist-service)
(require 'maillist-store)

(defvar maillist--live-sessions 0
  "Number of currently open maillist sessions.")

(defcustom maillist-default-list "emacs-devel"
  "Archive a new client opens."
  :type 'string
  :group 'maillist)

(defcustom maillist-fast-open-threshold 40
  "Thread size from which the newest mail is shown before the whole thread.
A public-inbox thread document carries every message, so a thousand-message
conversation is megabytes; one search feed answers with the newest mail in a
few kilobytes.  Below this size the whole thread arrives just as fast."
  :type 'integer
  :group 'maillist)

(defcustom maillist-message-window 20
  "How many of the newest messages a thread shows at first.
Long archive threads reach a thousand messages; a window keeps the canvas
small, and `maillist-load-earlier' grows it on demand."
  :type 'integer
  :group 'maillist)

(defcustom maillist-thread-freshness 60
  "Seconds a freshly fetched thread stays fresh without re-fetching `t.atom'.
Reopening a thread within this window serves its cached messages immediately
unless a sync reported newer replies.  Set to 0 to always refresh."
  :type 'integer
  :group 'maillist)

(defcustom maillist-prefetch-parallel 1
  "How many HTTP sender requests the client keeps in flight.
Kept conservative (`1' by default) so HTTP-only archives behind anti-bot
proxies are not rate-limited; NNTP-backed sources receive senders directly
from `XOVER' and need no `/raw' prefetch."
  :type 'integer
  :group 'maillist)

(defcustom maillist-prefetch-bodies 10
  "Number of uncached unread/recent threads to pre-cache quietly in background.
Prefetching runs one thread at a time at low priority after a sync and pauses
immediately while a user-initiated thread open is in flight, so stepping down
the list hits the local SQLite cache in 0 ms.  Set to 0 to disable."
  :type 'integer
  :group 'maillist)

(defcustom maillist-prefetch-threads 500
  "How many missing senders to fetch after each sync.
A public-inbox index names no senders at all, so the client reads one raw
message per thread whose sender it does not know yet.  A raw message is a few
kilobytes, so a whole page fills in seconds; senders are stored and never
fetched again.  Set it to 0 to fetch only opened threads."
  :type 'integer
  :group 'maillist)

(defcustom maillist-auto-refresh 300
  "Seconds between automatic syncs of an open client.
Nil syncs only on demand.  A quiet sync never announces itself; a thread the
archive added since the previous sync shows in the summary and in its own
colour."
  :type '(choice (const :tag "Only on demand" nil) integer)
  :group 'maillist)

(defcustom maillist-older-batch 50
  "How many older messages one `maillist-load-older' adds.
When paging through the archive's date search, rows are grouped by subject
and capped at this count."
  :type 'integer
  :group 'maillist)

(defcustom maillist-local-search-limit 50
  "How many cached threads a search reports when the archive cannot answer."
  :type 'integer
  :group 'maillist)

(defcustom maillist-narrow-width 104
  "Viewport width below which the client shows one column."
  :type 'integer
  :group 'maillist)

;;; ---------------------------------------------------------------------------
;;; Store boundary helper
;;; ---------------------------------------------------------------------------

(defun maillist--store-try (label fn &rest args)
  "Call FN with ARGS against the local store, returning nil on failure.
LABEL names the store operation for diagnostics."
  (condition-case err
      (apply fn args)
    ((etaf-db-error sqlite-error file-error)
     (display-warning 'maillist
                      (format "Store %s failed: %s"
                              label (error-message-string err))
                      :warning)
     nil)))

;;; ---------------------------------------------------------------------------
;;; Custom archive sources
;;; ---------------------------------------------------------------------------

(defun maillist--load-custom-sources (store)
  "Return custom source plists saved in STORE's settings, or nil."
  (when store
    (when-let* ((raw (maillist--store-try
                      "load custom sources"
                      #'maillist-store-setting "custom-sources" store)))
      (let ((parsed (condition-case nil
                        (read raw)
                      ((end-of-file invalid-read-syntax) nil))))
        (and (listp parsed) parsed)))))

(defun maillist--save-custom-sources (sources &optional store)
  "Persist custom SOURCES plists into STORE's settings."
  (maillist--store-try
   "save custom sources"
   #'maillist-store-save-setting
   "custom-sources" (prin1-to-string sources) store))

(defun maillist--merge-custom-sources (store)
  "Register custom sources stored in STORE into `maillist-sources'."
  (dolist (src (maillist--load-custom-sources store))
    (let ((name (plist-get src :name)))
      (when (and (stringp name)
                 (not (cl-find name maillist-sources
                               :key (lambda (s) (plist-get s :name))
                               :test #'equal)))
        (setq maillist-sources (append maillist-sources (list src)))))))

(defun maillist-add-source (name base address &optional reply-style)
  "Add or update public-inbox archive NAME at BASE with list ADDRESS.
Optional REPLY-STYLE may be `debbugs' for GNU bug lists.  The source is added
to `maillist-sources' and saved in the store so later sessions keep it."
  (interactive
   (let* ((name (string-trim (read-string "列表名称（如 orgmode）: ")))
          (base (string-trim
                 (read-string "档案根地址（如 https://yhetil.org/orgmode/）: ")))
          (address (string-trim
                    (read-string "发信地址（如 emacs-orgmode@gnu.org）: "))))
     (list name base address)))
  (when (or (string-empty-p name)
            (string-empty-p base)
            (string-empty-p address))
    (user-error "名称、档案地址与发信地址均不能为空"))
  (let* ((norm-base (if (string-suffix-p "/" base) base (concat base "/")))
         (entry (append (list :name name :base norm-base :address address)
                        (when reply-style (list :reply-style reply-style))))
         (others (cl-remove name maillist-sources
                            :key (lambda (s) (plist-get s :name))
                            :test #'equal))
         (store (maillist--store-try "open store" #'maillist-store-open)))
    (setq maillist-sources (append others (list entry)))
    (when store
      (unwind-protect
          (let* ((custom (cl-remove name (maillist--load-custom-sources store)
                                    :key (lambda (s) (plist-get s :name))
                                    :test #'equal)))
            (maillist--save-custom-sources (append custom (list entry)) store))
        (maillist-store-close store)))
    entry))

(defun maillist-remove-source (name)
  "Remove archive NAME from `maillist-sources' and from saved custom sources."
  (interactive
   (list (completing-read
          "移除邮件列表："
          (mapcar (lambda (s) (plist-get s :name)) maillist-sources)
          nil t)))
  (setq maillist-sources
        (cl-remove name maillist-sources
                   :key (lambda (s) (plist-get s :name))
                   :test #'equal))
  (when-let* ((store (maillist--store-try "open store" #'maillist-store-open)))
    (unwind-protect
        (let ((custom (cl-remove name (maillist--load-custom-sources store)
                                 :key (lambda (s) (plist-get s :name))
                                 :test #'equal)))
          (maillist--save-custom-sources custom store))
      (maillist-store-close store)))
  name)

;;; ---------------------------------------------------------------------------
;;; Helpers
;;; ---------------------------------------------------------------------------

(defun maillist--ref (value name)
  "Return a reactive cell named NAME holding VALUE."
  (etaf-ref value :name name))

(defun maillist--alive-p (session)
  "Return non-nil while SESSION may still be updated."
  (and (plist-get session :alive) t))

(defun maillist--current-p (session token)
  "Return non-nil when TOKEN is the current thread generation of SESSION."
  (and (maillist--alive-p session)
       (equal token (plist-get session :token))))

(defun maillist--current-sync-p (session token)
  "Return non-nil when TOKEN is the current sync generation of SESSION.
A sync generation outlives thread selection: opening a row while the list is
still warming must not cancel the author prefetch."
  (and (maillist--alive-p session)
       (equal token (plist-get session :sync-token))))

(defun maillist--clear-toast (session)
  "Remove SESSION's floating notice."
  (when-let* ((timer (plist-get session :toast-timer)))
    (when (timerp timer) (cancel-timer timer))
    (plist-put session :toast-timer nil))
  (when (etaf-value (plist-get session :toast))
    (etaf-set-value (plist-get session :toast) nil)))

(defun maillist-thread-url (session id)
  "Return the archive's own page for thread ID of SESSION.
It is the address a reader shares with someone who does not use this client."
  (concat (plist-get (plist-get session :source) :base)
          (maillist--encode-path-id id) "/"))

(defun maillist-thread-mbox-url (session id)
  "Return the downloadable gzipped mbox URL for thread ID of SESSION.
Public-inbox serves `<id>/t.mbox.gz' for applying patch series with `git am'."
  (concat (plist-get (plist-get session :source) :base)
          (maillist--encode-path-id id) "/t.mbox.gz"))

(defun maillist--remember-query (session query)
  "Put QUERY at the head of SESSION's search history.
An empty query is the archive's own list, not a search, and a query already in
the history keeps its place: recalling it must not reorder the walk."
  (when (and (stringp query) (not (string-empty-p query)))
    (let ((history (plist-get session :query-history)))
      (unless (member query history)
        (plist-put session :query-history
                   (seq-take (cons query history) 20))))))

(defun maillist--toast (session kind text &optional seconds)
  "Show TEXT as SESSION's floating notice of KIND.
SECONDS nil keeps it until the next notice, which is what a running sync
uses; a finished notice leaves on its own."
  (when-let* ((timer (plist-get session :toast-timer)))
    (when (timerp timer) (cancel-timer timer))
    (plist-put session :toast-timer nil))
  (etaf-set-value (plist-get session :toast) (list :kind kind :text text))
  (when seconds
    (plist-put
     session :toast-timer
     (run-at-time seconds nil
                  (lambda ()
                    (when (maillist--alive-p session)
                      (plist-put session :toast-timer nil)
                      (etaf-set-value (plist-get session :toast) nil)))))))

(defun maillist--status (session kind text)
  "Set SESSION's sync state to KIND with TEXT and show TEXT as a notice."
  (etaf-set-value (plist-get session :status) (list :kind kind :text text))
  (pcase kind
    ('loading (maillist--toast session 'info text))
    ('error (maillist--toast session 'error text 9))
    ('idle (maillist--clear-toast session))))

(defun maillist--list-name (session)
  "Return the name of the archive SESSION reads."
  (plist-get (plist-get session :source) :name))

(defun maillist--archive-list-p (session)
  "Return non-nil when SESSION shows the archive's list, not search results.
Only that list may write the thread table: search results carry another
source's view of a row and must not become the stored fact."
  (string-empty-p (etaf-value (plist-get session :query))))

(defun maillist--clear-open (session)
  "Close SESSION's open thread and drop its selection.
A new query shows a different set of rows, so the reader starts empty rather
than showing a thread the list no longer contains."
  (etaf-set-value (plist-get session :open) nil)
  (etaf-set-value (plist-get session :reading) nil)
  (etaf-set-value (plist-get session :selected) nil)
  (etaf-set-value (plist-get session :focused-message) nil)
  (plist-put session :open-messages nil)
  (plist-put session :open-messages-id nil))

;;; ---------------------------------------------------------------------------
;;; Rows & new-reply detection
;;; ---------------------------------------------------------------------------

(defun maillist--remembered-list (store)
  "Return the archive name STORE last opened, or nil."
  (when store
    (maillist--store-try
     "read last list" #'maillist-store-setting "last-list" store)))

(defun maillist--has-new-replies-p (old-date old-count new-date new-count)
  "Return non-nil when NEW-DATE or NEW-COUNT exceeds OLD-DATE / OLD-COUNT."
  (or (and (stringp new-date) (stringp old-date)
           (not (string-empty-p new-date))
           (not (string-empty-p old-date))
           (string> new-date old-date))
      (and (integerp new-count) (integerp old-count)
           (> new-count old-count))))

(defun maillist--row-from-record (record mark)
  "Return the visible row described by the stored RECORD and MARK.
MARK is the reader's own state of the thread, or nil for a thread never
opened or starred.  If the archive record is newer than the mark's last-read
snapshot, the thread surfaces as unread with `:new-since' set."
  (let* ((was-read (and mark (plist-get mark :read)))
         (read-date (and mark (plist-get mark :read-date)))
         (read-count (and mark (plist-get mark :read-count)))
         (rec-date (plist-get record :date))
         (rec-count (plist-get record :count))
         (new-replies (and was-read
                           (maillist--has-new-replies-p
                            read-date read-count rec-date rec-count))))
    (list :id (plist-get record :id)
          :subject (or (plist-get record :subject) "")
          :date rec-date
          :count rec-count
          :depth (or (plist-get record :depth) 0)
          :author (or (plist-get record :author) "")
          :participants (plist-get record :participants)
          :unread (or (not was-read) new-replies)
          :starred (and (plist-get mark :starred) t)
          :read-date read-date
          :read-count read-count
          :new-since (when new-replies read-date))))

(defun maillist--known-table (rows)
  "Build an id -> row hash table from ROWS."
  (let ((known (make-hash-table :test #'equal)))
    (dolist (row rows known)
      (puthash (plist-get row :id) row known))))

(defun maillist--merge-rows (fetched session &optional base-rows)
  "Return FETCHED rows carrying read, starred and author state from BASE-ROWS.
BASE-ROWS defaults to SESSION's `:archive-threads' (falling back to `:threads').
A previously read thread that gained newer replies re-surfaces as unread and
new; an already-known thread whose date and count did not advance keeps its
mark."
  (let* ((source-rows (or base-rows
                          (plist-get session :archive-threads)
                          (etaf-value (plist-get session :threads))))
         (known (maillist--known-table source-rows))
         (synced (plist-get session :last-sync)))
    (mapcar
     (lambda (row)
       (let* ((id (plist-get row :id))
              (old (gethash id known))
              (new-date (or (plist-get row :date) (plist-get old :date)))
              (new-count (or (plist-get row :count) (plist-get old :count)))
              (was-read (and old (not (plist-get old :unread))))
              (ref-date (and old (or (plist-get old :read-date)
                                     (plist-get old :date))))
              (ref-count (and old (or (plist-get old :read-count)
                                      (plist-get old :count))))
              (got-replies (and was-read
                                (maillist--has-new-replies-p
                                 ref-date ref-count new-date new-count)))
              (unread (cond ((null old) t)
                            (got-replies t)
                            (t (plist-get old :unread))))
              (is-new (and synced
                           (or (null old) got-replies)
                           t)))
         (when got-replies
           ;; Invalidate freshness so opening fetches the newly arrived mail.
           (remhash id (plist-get session :thread-fetched-at)))
         (list :id id
               :subject (or (plist-get row :subject) "")
               :date new-date
               :count new-count
               :depth (or (plist-get row :depth) 0)
               :author (or (and (not (string-empty-p
                                      (or (plist-get row :author) "")))
                                (plist-get row :author))
                           (plist-get old :author)
                           "")
               :participants (plist-get old :participants)
               :unread unread
               :starred (and old (plist-get old :starred))
               :read-date (and old (plist-get old :read-date))
               :read-count (and old (plist-get old :read-count))
               :new-since (cond (got-replies ref-date)
                                (old (plist-get old :new-since)))
               :new is-new)))
     fetched)))

(defun maillist--by-date (rows)
  "Return ROWS newest first, keeping their given order where dates are equal.
A buried reply keeps the archive's depth, and a reply sorts after the message
it answers when both carry one date, so the list keeps the thread's shape."
  (let* ((indexed (cl-loop for row in rows
                           for index from 0
                           collect (cons index row)))
         (sorted (sort indexed
                       (lambda (first second)
                         (let ((left (or (plist-get (cdr first) :date) ""))
                               (right (or (plist-get (cdr second) :date) ""))
                               (left-depth (or (plist-get (cdr first) :depth) 0))
                               (right-depth (or (plist-get (cdr second) :depth) 0)))
                           (cond
                            ((not (equal left right)) (string> left right))
                            ((/= left-depth right-depth)
                             (< left-depth right-depth))
                            (t (< (car first) (car second)))))))))
    (mapcar #'cdr sorted)))

(defun maillist--window-rows (fetched session)
  "Return FETCHED rows merged with SESSION's `:archive-threads', newest first.
An index page lists recent threads only; cached threads it no longer names
stay in `:archive-threads' so a refresh never shortens the reader's list.
Rows not newly added on this refresh drop any stale `:new' flag once older."
  (let* ((existing (plist-get session :archive-threads))
         (seen (make-hash-table :test #'equal))
         (all nil))
    (dolist (row (maillist--merge-rows fetched session existing))
      (puthash (plist-get row :id) t seen)
      (push row all))
    (dolist (row existing)
      (unless (gethash (plist-get row :id) seen)
        (puthash (plist-get row :id) t seen)
        (push (if (and (plist-get row :new) (not (plist-get row :unread)))
                  (maillist--plist-merge row (list :new nil))
                row)
              all)))
    (maillist--by-date (nreverse all))))

(defun maillist--plist-merge (plist fields)
  "Return PLIST with FIELDS applied, keeping one entry per key.
FIELDS wins; every other PLIST entry keeps its order after them."
  (let ((result (copy-sequence fields)))
    (cl-loop for (key value) on plist by #'cddr
             unless (plist-member fields key)
             do (setq result (append result (list key value))))
    result))

(defun maillist--replace-in-list (rows id fields)
  "Return ROWS with FIELDS applied to the row whose `:id' equals ID."
  (mapcar (lambda (row)
            (if (equal id (plist-get row :id))
                (maillist--plist-merge row fields)
              row))
          rows))

(defun maillist--replace-row (session id fields &optional archive-too)
  "Update row ID in SESSION's visible `:threads' with FIELDS.
When ARCHIVE-TOO is non-nil (or when showing the archive list), also update
`:archive-threads'."
  (let* ((archive-view (maillist--archive-list-p session))
         (updated (maillist--replace-in-list
                   (etaf-value (plist-get session :threads)) id fields)))
    (etaf-set-value (plist-get session :threads) updated)
    (cond
     (archive-view
      (plist-put session :archive-threads updated))
     (archive-too
      (plist-put session :archive-threads
                 (maillist--replace-in-list
                  (plist-get session :archive-threads) id fields))))
    updated))

(defun maillist--row-matches-filter-p (row filter)
  "Return non-nil when ROW satisfies local query FILTER."
  (pcase filter
    ('unread (plist-get row :unread))
    ('read (not (plist-get row :unread)))
    ('starred (plist-get row :starred))
    ('unstarred (not (plist-get row :starred)))
    (_ t)))

(defun maillist-rows (session)
  "Return the visible rows of SESSION in list order.
A local filter from the current query (`is:unread', `is:read', `is:starred'
and their `-is:' negations) hides rows that do not match it.  Under a scope
or local filter, `:sticky-row' keeps a row that was opened or toggled *within*
that view visible until the user moves on or switches scope, without dragging
unrelated rows across scope changes."
  (let* ((rows (etaf-value (plist-get session :threads)))
         (filters (etaf-value (plist-get session :filters)))
         (scope (etaf-value (plist-get session :scope)))
         (sticky (plist-get session :sticky-row)))
    (when filters
      (setq rows
            (seq-filter (lambda (row)
                          (or (equal (plist-get row :id) sticky)
                              (cl-every
                               (lambda (filter)
                                 (maillist--row-matches-filter-p row filter))
                               filters)))
                        rows)))
    (if (eq scope 'all)
        rows
      (seq-filter (lambda (row)
                    (or (equal (plist-get row :id) sticky)
                        (if (eq scope 'unread)
                            (plist-get row :unread)
                          (plist-get row :starred))))
                  rows))))

(defun maillist-row (session id)
  "Return the row of SESSION whose id is ID."
  (seq-find (lambda (row) (equal (plist-get row :id) id))
            (etaf-value (plist-get session :threads))))

(defun maillist-selected-row (session)
  "Return the row SESSION currently shows, or nil."
  (when-let* ((id (etaf-value (plist-get session :selected))))
    (maillist-row session id)))

(defun maillist--grouped (rows)
  "Return ROWS grouped by their date label, newest group first."
  (let* ((today (format-time-string "%Y-%m-%d"))
         (yesterday (format-time-string "%Y-%m-%d" (time-subtract nil 86400)))
         (week-ago (format-time-string
                    "%Y-%m-%d" (time-subtract nil (* 7 86400))))
         (groups nil))
    (dolist (row rows)
      (let* ((stamp (plist-get row :date))
             (label (if (and (stringp stamp) (>= (length stamp) 10)
                             (not (string-suffix-p "Z" stamp)))
                        (let ((day (substring stamp 0 10)))
                          (cond ((equal day today) "今天")
                                ((equal day yesterday) "昨天")
                                ((string> day week-ago) "本周")
                                (t "更早")))
                      (maillist-day-label stamp)))
             (cell (assoc label groups)))
        (if cell
            (setcdr cell (cons row (cdr cell)))
          (push (list label row) groups))))
    (mapcar (lambda (cell) (cons (car cell) (nreverse (cdr cell))))
            (nreverse groups))))

(defun maillist--unread-count (rows)
  "Return how many of ROWS are unread."
  (seq-count (lambda (row) (plist-get row :unread)) rows))

(defun maillist--summary (session)
  "Return the status line text of SESSION."
  (let* ((query (etaf-value (plist-get session :query)))
         (filters (etaf-value (plist-get session :filters)))
         (rows (etaf-value (plist-get session :threads)))
         (sync (plist-get session :last-sync)))
    (if (not (string-empty-p query))
        (format "搜索结果 %d 个线程%s"
                (length (maillist-rows session))
                (if filters "（本地筛选）" ""))
      (concat (format "%d 个线程 · %d 未读"
                      (length rows) (maillist--unread-count rows))
              (let ((news (seq-count (lambda (row) (plist-get row :new)) rows)))
                (if (> news 0) (format " · %d 新" news) ""))
              (if sync (format " · %s 同步" (format-time-string "%H:%M" sync))
                "")))))

(defun maillist--narrow-session-p (session)
  "Return non-nil when SESSION viewport is narrower than `maillist-narrow-width'."
  (< (or (etaf-value (plist-get session :viewport)) 160) maillist-narrow-width))

(defun maillist--persist-mark (session id)
  "Persist the current read, starred and read-snapshot state of thread ID."
  (when-let* ((store (plist-get session :store))
              (row (or (maillist-row session id)
                       (seq-find (lambda (r) (equal (plist-get r :id) id))
                                 (plist-get session :archive-threads)))))
    (let ((read (not (plist-get row :unread))))
      (condition-case err
          (maillist-store-save-mark store id
                                    read
                                    (and (plist-get row :starred) t)
                                    (when read (plist-get row :read-date))
                                    (when read (plist-get row :read-count)))
        (error (message "maillist: 无法保存线程标记：%s"
                        (error-message-string err)))))))

(defun maillist--persist-marks (session marks)
  "Persist MARKS for SESSION."
  (when-let* ((store (plist-get session :store)))
    (condition-case err
        (maillist-store-save-marks store marks)
      (error (message "maillist: 无法保存线程标记：%s"
                      (error-message-string err))))))

(provide 'maillist-rows)
;;; maillist-rows.el ends here
