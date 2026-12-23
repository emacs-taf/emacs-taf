;;; maillist-store.el --- SQLite persistence of maillist -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Multi-table `etaf-db' v2 persistence for `maillist'.  Five tables live in
;; one WAL SQLite file:
;;   - `threads': archive cache keyed by `(list_name, id)' (`row_key')
;;   - `messages': cached bodies keyed by `(thread, id)' (`row_key') + FTS5
;;   - `marks': reader read/starred state and last-read snapshots
;;   - `settings': user preferences and custom sources
;;   - `nntp_articles': NNTP overview cache keyed by `(list_name, artnum)'
;;
;; Compatible legacy v0.3.0 tables migrate in place inside the schema
;; transaction so reader marks survive; broken or unreadable files are retired
;; to a timestamped backup and rebuilt cleanly.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-db)

(defgroup maillist nil
  "Mailing-list archive client."
  :group 'applications)

(defcustom maillist-store-file
  (locate-user-emacs-file "maillist/store.sqlite3")
  "SQLite file holding the client's threads and cached bodies."
  :type 'file
  :group 'maillist)

(defcustom maillist-thread-limit 2000
  "How many threads of one list the client keeps.
The thread list merges every sync into the stored rows, so without a limit it
would grow with every page the archive ever showed.  A prune keeps the newest
rows, every starred thread and all marks; the archive can serve an older
thread again."
  :type 'integer
  :group 'maillist)

(defcustom maillist-body-limit 400
  "How many threads per list keep a cached body.
Bodies are the bulk of the file.  The newest bodies of each list and every
starred thread's body stay, so a restart still shows active and saved
conversations without downloading them again."
  :type 'integer
  :group 'maillist)

(defconst maillist--key-sep "\x1f"
  "ASCII Unit Separator joining composite keys in `threads' and `messages'.")

(cl-defstruct (maillist-store (:constructor maillist--store-create))
  "Open storage handle for `maillist'.
FILE is the SQLite path, DB is the pooled `etaf-db' v2 handle, and REBUILT is
nil or the backup path of an unreadable cache retired on open."
  file db rebuilt)

(defun maillist--row-key (prefix id)
  "Return composite primary key joining PREFIX and ID."
  (concat (or prefix "") maillist--key-sep (or id "")))

(defun maillist--migrate-v3-tables (db)
  "Upgrade valid v0.3.0 `threads' and `messages' tables in place on DB.
Broken or incompatible schemas are left untouched so schema reconciliation
signals `etaf-db-schema-error' and triggers a clean backup and rebuild."
  (let ((tcols (etaf-db-table-columns db 'threads))
        (mcols (etaf-db-table-columns db 'messages)))
    (when (and tcols
               (not (member "row_key" tcols))
               (member "id" tcols)
               (member "list_name" tcols)
               (member "subject" tcols))
      (etaf-db-exec
       db
       "CREATE TABLE threads_v4 (
          row_key TEXT PRIMARY KEY,
          id TEXT,
          subject TEXT,
          date TEXT,
          thread_count INTEGER,
          author TEXT,
          depth INTEGER,
          list_name TEXT,
          participants INTEGER)")
      (etaf-db-exec
       db
       "INSERT OR REPLACE INTO threads_v4
          (row_key, id, subject, date, thread_count, author, depth, list_name, participants)
        SELECT coalesce(list_name, '') || char(31) || id,
               id, subject, date, thread_count, author, depth, list_name, participants
          FROM threads")
      (etaf-db-exec db "DROP TABLE threads")
      (etaf-db-exec db "ALTER TABLE threads_v4 RENAME TO threads"))
    (when (and mcols
               (not (member "row_key" mcols))
               (member "id" mcols)
               (member "thread" mcols)
               (member "body" mcols))
      (etaf-db-exec
       db
       "CREATE TABLE messages_v4 (
          row_key TEXT PRIMARY KEY,
          id TEXT,
          thread TEXT,
          author TEXT,
          email TEXT,
          date TEXT,
          parent TEXT,
          depth INTEGER,
          position INTEGER,
          body TEXT,
          subject TEXT)")
      (etaf-db-exec
       db
       "INSERT OR REPLACE INTO messages_v4
          (row_key, id, thread, author, email, date, parent, depth, position, body, subject)
        SELECT coalesce(thread, '') || char(31) || id,
               id, thread, author, email, date, NULL, depth, position, body, subject
          FROM messages")
      (etaf-db-exec db "DROP TABLE messages")
      (etaf-db-exec db "ALTER TABLE messages_v4 RENAME TO messages"))))

(defconst maillist--store-schema
  (etaf-db-define-schema 'maillist
    :version 1
    :tables
    '((:name threads
       :columns ((:row-key text :sql-name "row_key" :primary t)
                 (:id text :nullable t)
                 (:subject text :nullable t)
                 (:date text :nullable t)
                 (:count integer :sql-name "thread_count" :nullable t)
                 (:author text :nullable t)
                 (:depth integer :nullable t)
                 (:list text :sql-name "list_name" :nullable t)
                 (:participants integer :nullable t))
       :primary-key (:row-key)
       :indexes ((idx_threads_list_date :list (:date . desc) (:depth . asc))
                 (idx_threads_id :id)))
      (:name messages
       :columns ((:row-key text :sql-name "row_key" :primary t)
                 (:id text :nullable t)
                 (:thread text :nullable t)
                 (:author text :nullable t)
                 (:email text :nullable t)
                 (:date text :nullable t)
                 (:parent text :nullable t)
                 (:depth integer :nullable t)
                 (:position integer :nullable t)
                 (:text text :sql-name "body" :nullable t)
                 (:subject text :nullable t))
       :primary-key (:row-key)
       :indexes ((idx_messages_thread_pos :thread (:position . asc))
                 (idx_messages_date (:date . desc)))
       :fts (:name messages_fts
             :columns (:subject :text :author)
             :tokenize "unicode61"))
      (:name marks
       :columns ((:id text :primary t)
                 (:read integer :nullable t)
                 (:starred integer :nullable t)
                 (:read-date text :sql-name "read_date" :nullable t)
                 (:read-count integer :sql-name "read_count" :nullable t))
       :primary-key (:id))
      (:name settings
       :columns ((:key text :primary t)
                 (:value text :nullable t))
       :primary-key (:key))
      (:name nntp_articles
       :columns ((:list text :sql-name "list_name")
                 (:artnum integer)
                 (:id text)
                 (:root-id text :sql-name "root_id")
                 (:parent text :sql-name "parent_id" :nullable t)
                 (:subject text :nullable t)
                 (:author text :nullable t)
                 (:email text :nullable t)
                 (:date text :nullable t)
                 (:refs text :nullable t))
       :primary-key (:list :artnum)
       :indexes ((idx_nntp_list_root :list :root-id)
                 (idx_nntp_list_id :list :id)
                 (idx_nntp_list_date :list (:date . desc)))))
    :migrations (list (cons 1 #'maillist--migrate-v3-tables)))
  "Declarative multi-table `etaf-db' v2 schema for `maillist'.")

;;; ---------------------------------------------------------------------------
;;; Lifecycle & crash recovery
;;; ---------------------------------------------------------------------------

(defun maillist--retire-cache ()
  "Move the unreadable cache aside and return the backup file path."
  (etaf-db-close maillist-store-file)
  (let ((backup (format "%s.rebuild-%s"
                        maillist-store-file
                        (format-time-string "%Y%m%d-%H%M%S"))))
    (dolist (file (list maillist-store-file
                        (concat maillist-store-file "-wal")
                        (concat maillist-store-file "-shm")))
      (when (file-exists-p file)
        (rename-file file
                     (concat backup (substring file (length maillist-store-file)))
                     t)))
    backup))

(defun maillist--unreadable-file-p (error)
  "Return non-nil when ERROR says the store file cannot be read as a database."
  (let ((text (error-message-string error)))
    (string-match-p "not a database\\|malformed\\|corrupt\\|disk image" text)))

(defun maillist--open-handle (rebuilt)
  "Open `maillist-store-file' with `maillist--store-schema' and wrap in store."
  (let ((db (etaf-db-open maillist-store-file maillist--store-schema)))
    (maillist--store-create :file maillist-store-file :db db :rebuilt rebuilt)))

(defun maillist--reopen ()
  "Move the unreadable store aside and open a fresh database."
  (let ((backup (maillist--retire-cache)))
    (condition-case _err
        (maillist--open-handle backup)
      ((etaf-db-error file-error) nil))))

(defun maillist-store-open ()
  "Open the client's storage and return it, or nil when SQLite is missing.
Migrates compatible legacy tables in place; moves incompatible or unreadable
files aside to a `.rebuild-*' backup and rebuilds cleanly."
  (when (etaf-db-available-p)
    (condition-case err
        (maillist--open-handle nil)
      (etaf-db-schema-error (maillist--reopen))
      ((etaf-db-error error)
       (when (maillist--unreadable-file-p err)
         (maillist--reopen))))))

(defun maillist-store-close (store)
  "Close STORE's pooled database connection."
  (when (and store (maillist-store-db store))
    (etaf-db-close (maillist-store-db store)))
  nil)

(defun maillist--call-db (store fn)
  "Invoke FN with an open `etaf-db' handle for STORE or `maillist-store-file'."
  (when (etaf-db-available-p)
    (if (and store (maillist-store-db store))
        (funcall fn (maillist-store-db store))
      (let* ((file (or (and store (maillist-store-file store))
                       maillist-store-file))
             (was-open (etaf-db-open-p file))
             (db (etaf-db-open file maillist--store-schema)))
        (unwind-protect
            (funcall fn db)
          (unless was-open
            (etaf-db-close db)))))))

;;; ---------------------------------------------------------------------------
;;; Settings, marks & pruning
;;; ---------------------------------------------------------------------------

(defun maillist-store-setting (key &optional store)
  "Return the stored setting KEY from STORE (or `maillist-store-file'), or nil."
  (maillist--call-db
   store
   (lambda (db)
     (plist-get (etaf-db-select-one db 'settings
                                    :columns '(:value)
                                    :where (list '= :key key))
                :value))))

(defun maillist-store-save-setting (key value &optional store)
  "Store VALUE as setting KEY in STORE (or `maillist-store-file') and return VALUE."
  (maillist--call-db
   store
   (lambda (db)
     (etaf-db-upsert db 'settings (list :key key :value value))))
  value)

(defun maillist--upsert-mark (db mark)
  "Upsert single MARK entry `(ID READ STARRED [READ-DATE READ-COUNT])' on DB."
  (let* ((id (nth 0 mark))
         (read (if (nth 1 mark) 1 0))
         (starred (if (nth 2 mark) 1 0))
         (has-meta (> (length mark) 3))
         (read-date (and (= read 1) (nth 3 mark)))
         (read-count (and (= read 1) (nth 4 mark))))
    (if (or has-meta (= read 0))
        (etaf-db-upsert db 'marks
                        (list :id id :read read :starred starred
                              :read-date read-date
                              :read-count read-count))
      (etaf-db-upsert db 'marks
                      (list :id id :read read :starred starred)))))

(defun maillist-store-save-marks (store marks)
  "Store MARKS of STORE in one transaction; return how many rows it wrote.
Each entry in MARKS is `(ID READ STARRED)' or
`(ID READ STARRED READ-DATE READ-COUNT)'."
  (when (and store marks)
    (maillist--call-db
     store
     (lambda (db)
       (etaf-db-with-transaction db
         (dolist (mark marks)
           (maillist--upsert-mark db mark))
         (length marks))))))

(defun maillist-store-prune (store list)
  "Drop what LIST no longer needs from STORE and return removed row counts.
Rows beyond `maillist-thread-limit' and bodies beyond `maillist-body-limit'
for LIST go, newest kept; starred threads, other lists' bodies, and all marks
stay."
  (when store
    (maillist--call-db
     store
     (lambda (db)
       (let* ((threads
               (etaf-db-exec
                db
                "DELETE FROM threads
                  WHERE list_name = ?
                    AND id NOT IN (SELECT id FROM marks WHERE starred = 1)
                    AND id NOT IN
                        (SELECT id FROM threads WHERE list_name = ?
                          ORDER BY date DESC LIMIT ?)"
                (list list list maillist-thread-limit)))
              (bodies
               (etaf-db-exec
                db
                "DELETE FROM messages
                  WHERE thread NOT IN (SELECT id FROM marks WHERE starred = 1)
                    AND thread NOT IN (SELECT id FROM threads WHERE list_name != ?)
                    AND thread NOT IN
                        (SELECT id FROM threads WHERE list_name = ?
                          ORDER BY date DESC LIMIT ?)"
                (list list list maillist-body-limit))))
         (etaf-db-exec
          db
          "DELETE FROM nntp_articles
            WHERE list_name = ?
              AND artnum NOT IN
                  (SELECT artnum FROM nntp_articles WHERE list_name = ?
                    ORDER BY artnum DESC LIMIT ?)"
          (list list list (* maillist-thread-limit 4)))
         (when (> (+ threads bodies) 100)
           (condition-case _err
               (progn
                 (etaf-db-exec db "PRAGMA incremental_vacuum(200)")
                 (etaf-db-exec db "PRAGMA wal_checkpoint(PASSIVE)"))
             (etaf-db-error nil)))
         (list :threads threads :bodies bodies))))))

;;; ---------------------------------------------------------------------------
;;; Local search (FTS5 primary + parameterized LIKE fallback)
;;; ---------------------------------------------------------------------------

(defun maillist--like-escape (text)
  "Escape SQLite LIKE wildcards in TEXT for use with `ESCAPE \\'."
  (let* ((s (replace-regexp-in-string "\\\\" "\\\\\\\\" (downcase (or text "")) t t))
         (s (replace-regexp-in-string "%" "\\\\%" s t t)))
    (format "%%%s%%" (replace-regexp-in-string "_" "\\\\_" s t t))))

(defun maillist--clean-snippet (text)
  "Return TEXT collapsed to a single-line snippet suitable for a list row."
  (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " (or text ""))))

(defun maillist--extract-snippet (body needle)
  "Return a short single-line snippet of BODY around NEEDLE, or nil."
  (when (and (stringp body) (stringp needle) (not (string-empty-p needle)))
    (let* ((case-fold-search t)
           (pos (string-match (regexp-quote needle) body)))
      (when pos
        (let* ((start (max 0 (- pos 30)))
               (end (min (length body) (+ start 90))))
          (maillist--clean-snippet (substring body start end)))))))

(defun maillist--list-thread-set (db list ids)
  "Return hash set of thread IDs in IDS that belong to LIST on DB."
  (let ((allowed (make-hash-table :test #'equal)))
    (when ids
      (dolist (row (etaf-db-select db 'threads
                                   :columns '(:id)
                                   :where (list 'and
                                                (list '= :list list)
                                                (list 'in :id ids))))
        (puthash (plist-get row :id) t allowed)))
    allowed))

(defun maillist--fts-search-bodies (db trimmed cap list)
  "Search cached message bodies via FTS5 on DB for TRIMMED, up to CAP hits."
  (let* ((probe (max 64 (* cap 8)))
         (rows (condition-case _err
                   (etaf-db-fts-search
                    db 'messages trimmed
                    :literal t
                    :columns '(:thread :text :date)
                    :limit probe)
                 (etaf-db-error nil)))
         (sorted (sort (copy-sequence rows)
                       (lambda (a b)
                         (string> (or (plist-get a :date) "")
                                  (or (plist-get b :date) "")))))
         (allowed (when (and list sorted)
                    (maillist--list-thread-set
                     db list
                     (delete-dups
                      (mapcar (lambda (r) (plist-get r :thread)) sorted)))))
         (seen (make-hash-table :test #'equal))
         (hits nil))
    (dolist (row sorted)
      (let* ((tid (plist-get row :thread))
             (body (plist-get row :text))
             (snip (and (not (gethash tid seen))
                        (or (null allowed) (gethash tid allowed))
                        (maillist--extract-snippet body trimmed))))
        (when (and snip (< (length hits) cap))
          (puthash tid t seen)
          (push (cons tid snip) hits))))
    (nreverse hits)))

(defun maillist--like-search-bodies (db trimmed cap list)
  "Fallback case-insensitive LIKE scan over cached bodies on DB."
  (let* ((ascii-p (string-match-p "\\`[\x00-\x7f]*\\'" trimmed))
         (pattern (maillist--like-escape trimmed))
         (needle (downcase trimmed))
         (probe (* cap 4))
         (match-expr (if ascii-p "m.body LIKE ? ESCAPE '\\'"
                       "lower(m.body) LIKE ? ESCAPE '\\'"))
         (sql (if list
                  (format
                   "SELECT m.thread,
                           substr(m.body, max(1, instr(lower(m.body), ?) - 30), 90)
                      FROM messages m
                      JOIN threads t ON t.id = m.thread AND t.list_name = ?
                     WHERE %s
                     ORDER BY m.date DESC
                     LIMIT ?"
                   match-expr)
                (format
                 "SELECT m.thread,
                         substr(m.body, max(1, instr(lower(m.body), ?) - 30), 90)
                    FROM messages m
                   WHERE %s
                   ORDER BY m.date DESC
                   LIMIT ?"
                 match-expr)))
         (params (if list
                     (list needle list pattern probe)
                   (list needle pattern probe)))
         (raw (etaf-db-query-raw db sql params))
         (seen (make-hash-table :test #'equal))
         (dedup nil))
    (dolist (row raw)
      (when (and (< (length dedup) cap)
                 (not (gethash (nth 0 row) seen)))
        (puthash (nth 0 row) t seen)
        (push (cons (nth 0 row) (maillist--clean-snippet (nth 1 row))) dedup)))
    (nreverse dedup)))

(defun maillist-store-search-bodies (store text limit &optional list)
  "Return up to LIMIT (THREAD-ID . SNIPPET) pairs from STORE matching TEXT.
Uses FTS5 full-text search with exact substring snippet verification and
falls back to escaped LIKE scanning for substring or punctuation queries."
  (when (and store (not (string-empty-p (string-trim (or text "")))))
    (let ((trimmed (string-trim text))
          (cap (max 1 (or limit 50))))
      (maillist--call-db
       store
       (lambda (db)
         (or (maillist--fts-search-bodies db trimmed cap list)
             (maillist--like-search-bodies db trimmed cap list)))))))

(defun maillist-store--term-clause (term)
  "Return (SQL . PARAMS) evaluating search TERM against thread alias `t'."
  (let* ((field (plist-get term :field))
         (value (or (plist-get term :value) ""))
         (negate (plist-get term :negate))
         (pat (maillist--like-escape value))
         (pair
          (pcase field
            ('after (cons "substr(coalesce(t.date, ''), 1, 10) >= ?" (list value)))
            ('before (cons "substr(coalesce(t.date, ''), 1, 10) <= ?" (list value)))
            ('subject
             (cons "(lower(coalesce(t.subject, '')) LIKE ? ESCAPE '\\'
                     OR EXISTS (SELECT 1 FROM messages m
                                 WHERE m.thread = t.id
                                   AND lower(coalesce(m.subject, '')) LIKE ? ESCAPE '\\'))"
                   (list pat pat)))
            ('from
             (cons "(lower(coalesce(t.author, '')) LIKE ? ESCAPE '\\'
                     OR EXISTS (SELECT 1 FROM messages m
                                 WHERE m.thread = t.id
                                   AND (lower(coalesce(m.author, '')) LIKE ? ESCAPE '\\'
                                        OR lower(coalesce(m.email, '')) LIKE ? ESCAPE '\\')))"
                   (list pat pat pat)))
            ('body
             (cons "EXISTS (SELECT 1 FROM messages m
                             WHERE m.thread = t.id
                               AND lower(coalesce(m.body, '')) LIKE ? ESCAPE '\\')"
                   (list pat)))
            ('message
             (cons "(lower(coalesce(t.id, '')) LIKE ? ESCAPE '\\'
                     OR EXISTS (SELECT 1 FROM messages m
                                 WHERE m.thread = t.id
                                   AND lower(coalesce(m.id, '')) LIKE ? ESCAPE '\\'))"
                   (list pat pat)))
            (_
             (cons "(lower(coalesce(t.subject, '')) LIKE ? ESCAPE '\\'
                     OR lower(coalesce(t.author, '')) LIKE ? ESCAPE '\\'
                     OR EXISTS (SELECT 1 FROM messages m
                                 WHERE m.thread = t.id
                                   AND (lower(coalesce(m.body, '')) LIKE ? ESCAPE '\\'
                                        OR lower(coalesce(m.author, '')) LIKE ? ESCAPE '\\')))"
                   (list pat pat pat pat))))))
    (if negate
        (cons (format "NOT (%s)" (car pair)) (cdr pair))
      pair)))

(defun maillist--local-snippet-for-thread (db id snippet-terms)
  "Return body snippet for thread ID matching SNIPPET-TERMS on DB, or nil."
  (when snippet-terms
    (let* ((needle (car snippet-terms))
           (pat (maillist--like-escape needle))
           (row (car (etaf-db-query-raw
                      db
                      "SELECT body FROM messages
                        WHERE thread = ?
                          AND lower(body) LIKE ? ESCAPE '\\'
                        ORDER BY date DESC LIMIT 1"
                      (list id pat)))))
      (when row
        (maillist--extract-snippet (car row) needle)))))

(defun maillist-store--search-local (store list terms limit)
  "Evaluate structured TERMS against cached threads and bodies of LIST in STORE.
Return up to LIMIT (THREAD-ID . SNIPPET) pairs, newest first."
  (when (and store terms)
    (let* ((cap (max 1 (or limit 50)))
           (clauses (mapcar #'maillist-store--term-clause terms))
           (where (mapconcat #'car clauses " AND "))
           (params (append (list list)
                           (cl-loop for clause in clauses append (cdr clause))
                           (list cap)))
           (snippet-terms
            (delq nil
                  (mapcar (lambda (term)
                            (when (and (not (plist-get term :negate))
                                       (memq (plist-get term :field) '(body any)))
                              (plist-get term :value)))
                          terms))))
      (maillist--call-db
       store
       (lambda (db)
         (let ((ids (mapcar #'car
                            (etaf-db-query-raw
                             db
                             (format "SELECT t.id FROM threads t
                                       WHERE t.list_name = ? AND %s
                                       ORDER BY t.date DESC
                                       LIMIT ?"
                                     where)
                             params))))
           (mapcar
            (lambda (id)
              (cons id (maillist--local-snippet-for-thread db id snippet-terms)))
            ids)))))))

;;; ---------------------------------------------------------------------------
;;; Threads, marks and messages
;;; ---------------------------------------------------------------------------

(defun maillist-store-threads (store list)
  "Return every stored row of LIST in STORE as a plist, newest first."
  (when store
    (maillist--call-db
     store
     (lambda (db)
       (mapcar
        (lambda (row)
          (list :id (plist-get row :id)
                :subject (plist-get row :subject)
                :date (plist-get row :date)
                :count (plist-get row :count)
                :author (plist-get row :author)
                :depth (or (plist-get row :depth) 0)
                :list (plist-get row :list)
                :participants (plist-get row :participants)))
        (etaf-db-select db 'threads
                        :where (list '= :list list)
                        :order-by '((:date . desc) (:depth . asc))))))))

(defun maillist-store-adopt-threads (store list)
  "Tag the rows of STORE that carry no list name with LIST."
  (when store
    (maillist--call-db
     store
     (lambda (db)
       (etaf-db-with-transaction db
         (etaf-db-exec
          db
          "UPDATE OR IGNORE threads
              SET row_key = ? || char(31) || id,
                  list_name = ?
            WHERE list_name IS NULL OR list_name = ''"
          (list list list))
         (etaf-db-delete db 'threads
                         :where '(or (is-null :list) (= :list ""))))))))

(defun maillist-store-save-threads (store list rows)
  "Write ROWS of LIST to the thread table of STORE in one transaction."
  (when (and store (consp rows))
    (maillist--call-db
     store
     (lambda (db)
       (etaf-db-with-transaction db
         (dolist (row rows)
           (let ((id (plist-get row :id)))
             (etaf-db-upsert
              db 'threads
              (list :row-key (maillist--row-key list id)
                    :id id
                    :list list
                    :subject (or (plist-get row :subject) "")
                    :date (plist-get row :date)
                    :count (plist-get row :count)
                    :author (or (plist-get row :author) "")
                    :depth (or (plist-get row :depth) 0)
                    :participants (plist-get row :participants)))))
         (length rows))))))

(defun maillist-store-marks (store)
  "Return every stored mark of STORE as an alist of ID to a mark plist."
  (when store
    (maillist--call-db
     store
     (lambda (db)
       (mapcar (lambda (row)
                 (cons (plist-get row :id)
                       (list :read (eq 1 (plist-get row :read))
                             :starred (eq 1 (plist-get row :starred))
                             :read-date (plist-get row :read-date)
                             :read-count (plist-get row :read-count))))
               (etaf-db-select db 'marks))))))

(defun maillist-store-save-mark (store id read starred &optional read-date read-count)
  "Store the mark of thread ID in STORE: READ and STARRED as booleans.
Optional READ-DATE and READ-COUNT record the thread snapshot when marked read."
  (when store
    (maillist-store-save-marks
     store
     (list (if (or read-date read-count (not read))
               (list id read starred read-date read-count)
             (list id read starred))))))

(defun maillist-store-thread-messages (store id)
  "Return the messages of thread ID cached in STORE, oldest first."
  (when store
    (maillist--call-db
     store
     (lambda (db)
       (mapcar
        (lambda (row)
          (list :id (plist-get row :id)
                :thread (plist-get row :thread)
                :author (plist-get row :author)
                :email (plist-get row :email)
                :date (plist-get row :date)
                :parent (plist-get row :parent)
                :depth (or (plist-get row :depth) 0)
                :position (or (plist-get row :position) 0)
                :text (or (plist-get row :text) "")
                :subject (or (plist-get row :subject) "")))
        (etaf-db-select db 'messages
                        :where (list '= :thread id)
                        :order-by '((:position . asc))))))))

(defun maillist--upsert-thread-message (db id message position)
  "Upsert MESSAGE at POSITION for thread ID on DB."
  (let ((mid (plist-get message :id)))
    (etaf-db-upsert
     db 'messages
     (list :row-key (maillist--row-key id mid)
           :id mid
           :thread id
           :author (or (plist-get message :author) "")
           :email (or (plist-get message :email) "")
           :date (plist-get message :date)
           :parent (plist-get message :parent)
           :depth (or (plist-get message :depth) 0)
           :position position
           :text (or (plist-get message :text) "")
           :subject (or (plist-get message :subject) "")))))

(defun maillist-store-save-thread-messages (store id messages)
  "Cache MESSAGES as thread ID in STORE, replacing stale rows atomically.
An empty MESSAGES list writes nothing."
  (when (and store (consp messages))
    (maillist--call-db
     store
     (lambda (db)
       (etaf-db-with-transaction db
         (let* ((new-keys (mapcar (lambda (m) (maillist--row-key id (plist-get m :id)))
                                  messages))
                (existing-keys
                 (mapcar (lambda (r) (plist-get r :row-key))
                         (etaf-db-select db 'messages
                                         :columns '(:row-key)
                                         :where (list '= :thread id))))
                (stale (cl-set-difference existing-keys new-keys :test #'equal)))
           (when stale
             (etaf-db-delete db 'messages :where (list 'in :row-key stale)))
           (cl-loop for message in messages
                    for position from 0
                    do (maillist--upsert-thread-message db id message position))
           (length messages)))))))

;;; ---------------------------------------------------------------------------
;;; NNTP overview & cache inspection helpers
;;; ---------------------------------------------------------------------------

(defun maillist-store--save-nntp-articles (store list articles)
  "Persist NNTP overview ARTICLES of LIST in STORE in one transaction."
  (when (and store list articles)
    (maillist--call-db
     store
     (lambda (db)
       (etaf-db-with-transaction db
         (dolist (art articles)
           (let ((refs (plist-get art :references)))
             (etaf-db-upsert
              db 'nntp_articles
              (list :list list
                    :artnum (plist-get art :artnum)
                    :id (or (plist-get art :id) "")
                    :root-id (or (plist-get art :root-id) (plist-get art :id) "")
                    :parent (plist-get art :parent)
                    :subject (or (plist-get art :subject) "")
                    :author (or (plist-get art :author) "")
                    :email (or (plist-get art :email) "")
                    :date (or (plist-get art :date) "")
                    :refs (if (listp refs) (string-join refs " ") (or refs ""))))))
         (length articles))))))

(defun maillist-store--nntp-range (store list)
  "Return (MIN-ARTNUM . MAX-ARTNUM) stored for LIST in STORE, or nil."
  (when (and store list)
    (maillist--call-db
     store
     (lambda (db)
       (when-let* ((row (car (etaf-db-query-raw
                              db
                              "SELECT min(artnum), max(artnum)
                                 FROM nntp_articles
                                WHERE list_name = ?"
                              (list list))))
                   (lo (nth 0 row))
                   (hi (nth 1 row)))
         (cons lo hi))))))

(defun maillist-store--nntp-articles (store list &optional limit)
  "Return up to LIMIT newest NNTP overview articles of LIST from STORE."
  (when (and store list)
    (let ((cap (or limit 3000)))
      (maillist--call-db
       store
       (lambda (db)
         (mapcar
          (lambda (row)
            (let ((refs (plist-get row :refs)))
              (list :artnum (plist-get row :artnum)
                    :id (plist-get row :id)
                    :root-id (plist-get row :root-id)
                    :parent (plist-get row :parent)
                    :subject (or (plist-get row :subject) "")
                    :author (or (plist-get row :author) "")
                    :email (or (plist-get row :email) "")
                    :date (or (plist-get row :date) "")
                    :references (if (and (stringp refs) (not (string-empty-p refs)))
                                    (split-string refs " " t)
                                  nil))))
          (etaf-db-select db 'nntp_articles
                          :where (list '= :list list)
                          :order-by '((:artnum . desc))
                          :limit cap)))))))

(defun maillist-store--nntp-thread-mids (store list thread-id)
  "Return ordered canonical Message-IDs known for THREAD-ID of LIST in STORE."
  (when (and store list thread-id)
    (maillist--call-db
     store
     (lambda (db)
       (let* ((direct
               (etaf-db-select
                db 'nntp_articles
                :columns '(:id :refs :root-id)
                :where (list 'and
                             (list '= :list list)
                             (list 'or (list '= :root-id thread-id)
                                   (list '= :id thread-id)))
                :order-by '((:date . asc) (:artnum . asc))))
              (root (or (and direct (plist-get (car direct) :root-id)) thread-id))
              (rows
               (if (equal root thread-id)
                   direct
                 (etaf-db-select
                  db 'nntp_articles
                  :columns '(:id :refs :root-id)
                  :where (list 'and
                               (list '= :list list)
                               (list 'or (list '= :root-id root)
                                     (list '= :id root)))
                  :order-by '((:date . asc) (:artnum . asc)))))
              (seen (make-hash-table :test #'equal))
              (ordered nil))
         (dolist (row rows)
           (let ((id (plist-get row :id))
                 (refs (plist-get row :refs)))
             (when (and (stringp refs) (not (string-empty-p refs)))
               (dolist (r (split-string refs " " t))
                 (unless (gethash r seen)
                   (puthash r t seen)
                   (push r ordered))))
             (when (and (stringp id) (not (string-empty-p id))
                        (not (gethash id seen)))
               (puthash id t seen)
               (push id ordered))))
         (nreverse ordered))))))

(defun maillist-store--cached-thread-ids (store ids)
  "Return a hash-table of thread IDs in IDS that already have cached messages."
  (let ((table (make-hash-table :test #'equal)))
    (when (and store ids)
      (let ((sample (seq-take ids 200)))
        (maillist--call-db
         store
         (lambda (db)
           (dolist (row (etaf-db-select db 'messages
                                        :columns '(:thread)
                                        :distinct t
                                        :where (list 'in :thread sample)))
             (puthash (plist-get row :thread) t table))))))
    table))

(provide 'maillist-store)
;;; maillist-store.el ends here
