;;; etaf-agenda-store.el --- SQLite storage of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Multi-table `etaf-db' v2 persistence for `etaf-agenda'.  One WAL SQLite
;; file holds five tables (`entries', `instances', `logs', `containers',
;; `meta') behind a persistent pooled connection with secondary indexes on
;; dates, status, buckets, entries, and log timestamps.  Loading a month
;; window fetches adjacent YYYYMM instance buckets in one indexed IN query.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)

(defcustom etaf-agenda-database-file
  (locate-user-emacs-file "etaf-agenda/agenda.sqlite3")
  "SQLite file holding the agenda."
  :type 'file
  :group 'etaf-agenda)

;;; ---------------------------------------------------------------------------
;;; Multi-table declarative schema with secondary indexes
;;; ---------------------------------------------------------------------------

(defconst etaf-agenda--store-schema
  (etaf-db-define-schema 'etaf-agenda
    :version 1
    :tables
    '((:name entries
       :columns ((:id text :primary t)
                 (:kind text)
                 (:status text)
                 (:title text :nullable t)
                 (:body text :nullable t)
                 (:priority integer :nullable t)
                 (:scheduled integer :nullable t)
                 (:at integer :nullable t)
                 (:end_at integer :nullable t)
                 (:deadline integer :nullable t)
                 (:estimate integer :nullable t)
                 (:recurrence text :nullable t)
                 (:area text :nullable t)
                 (:project text :nullable t)
                 (:stage text :nullable t)
                 (:milestone integer :nullable t)
                 (:deleted integer :nullable t)
                 (:habit_target integer :nullable t)
                 (:habit_period text :nullable t)
                 (:habit_measure text :nullable t)
                 (:ref text :nullable t)
                 (:container text :nullable t)
                 (:tags text :nullable t)
                 (:created integer :nullable t)
                 (:updated integer :nullable t))
       :primary-key (:id)
       :indexes ((idx_entries_status_deleted :status :deleted)
                 (idx_entries_scheduled :scheduled)
                 (idx_entries_deadline :deadline)
                 (idx_entries_kind_deleted :kind :deleted)
                 (idx_entries_project :project))
       :fts (:name entries_fts
             :columns (:title :body :tags)
             :tokenize "unicode61"))
      (:name instances
       :columns ((:id text :primary t)
                 (:entry text)
                 (:day integer)
                 (:bucket integer)
                 (:state text)
                 (:value integer :nullable t)
                 (:at integer :nullable t))
       :primary-key (:id)
       :indexes ((idx_instances_bucket :bucket)
                 (idx_instances_entry_day :entry :day)
                 (idx_instances_day :day)))
      (:name logs
       :columns ((:id text :primary t)
                 (:entry text)
                 (:day integer :nullable t)
                 (:at integer :nullable t)
                 (:event text)
                 (:note text :nullable t))
       :primary-key (:id)
       :indexes ((idx_logs_entry_at :entry (:at . desc))))
      (:name containers
       :columns ((:id text :primary t)
                 (:name text)
                 (:kind text :nullable t)
                 (:parent text :nullable t)
                 (:goal text :nullable t)
                 (:start integer :nullable t)
                 (:due integer :nullable t)
                 (:status text :nullable t)
                 (:deleted integer :nullable t)
                 (:sort integer :nullable t))
       :primary-key (:id)
       :indexes ((idx_containers_deleted_sort :deleted :sort)))
      (:name meta
       :columns ((:key text :primary t)
                 (:value text :nullable t))
       :primary-key (:key))))
  "Declarative multi-table `etaf-db' v2 schema for `etaf-agenda'.")

(defun etaf-agenda--store-db (store)
  "Return the pooled `etaf-db' v2 handle owned by STORE."
  (or (plist-get store :db)
      (error "Agenda store has no active database handle")))

;;; ---------------------------------------------------------------------------
;;; Schema version and migration
;;; ---------------------------------------------------------------------------

(defconst etaf-agenda-schema-version 2
  "Logical agenda data schema version stored in `meta'.")

(defun etaf-agenda--store-meta-get (store key)
  "Return string value for KEY in STORE's `meta' table, or nil."
  (plist-get (etaf-db-select-one (etaf-agenda--store-db store) 'meta
                                 :columns '(:value)
                                 :where (list '= :key key))
             :value))

(defun etaf-agenda--store-meta-set (store key value)
  "Persist KEY -> VALUE (string) in STORE's `meta' table."
  (etaf-db-upsert (etaf-agenda--store-db store) 'meta
                  (list :key key :value value)))

(defun etaf-agenda--store-schema (store)
  "Return STORE's recorded schema version as an integer, or nil."
  (when-let* ((value (etaf-agenda--store-meta-get store "schema")))
    (string-to-number value)))

(defun etaf-agenda--store-set-schema (store version)
  "Record VERSION as STORE's schema version."
  (etaf-agenda--store-meta-set store "schema" (number-to-string version)))

(defun etaf-agenda--store-containers-by-id (store)
  "Return STORE's containers indexed by id."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (row (etaf-db-select (etaf-agenda--store-db store) 'containers) table)
      (puthash (plist-get row :id) row table))))

(defun etaf-agenda--migrate-1-to-2 (store)
  "Move STORE's single `container' column into area, project and stage."
  (let* ((db (etaf-agenda--store-db store))
         (containers (etaf-agenda--store-containers-by-id store))
         (rows (etaf-db-select db 'entries :where '(not-null :container))))
    (when rows
      (etaf-db-with-transaction db
        (dolist (entry rows)
          (let* ((container (plist-get entry :container))
                 (row (gethash container containers))
                 (kind (plist-get row :kind))
                 (parent (plist-get row :parent))
                 (project-parent (gethash parent containers))
                 (updated (plist-put (copy-sequence entry) :container nil))
                 (updated (plist-put updated :stage
                                     (and (equal kind "stage") container)))
                 (updated (plist-put updated :project
                                     (pcase kind
                                       ("project" container)
                                       ("stage" parent)
                                       (_ (plist-get entry :project)))))
                 (updated (plist-put updated :area
                                     (pcase kind
                                       ("area" container)
                                       ("project" parent)
                                       ("stage" (plist-get project-parent :parent))
                                       (_ (plist-get entry :area))))))
            (etaf-db-update db 'entries updated)))))))

(defconst etaf-agenda--migrations
  '((1 . etaf-agenda--migrate-1-to-2))
  "Migration from version KEY to the next one.")

(defun etaf-agenda--store-migrate (store)
  "Bring STORE to `etaf-agenda-schema-version'."
  (condition-case err
      (let ((version (or (etaf-agenda--store-schema store) 1)))
        (cond
         ((> version etaf-agenda-schema-version) 'read-only)
         ((= version etaf-agenda-schema-version) 'ok)
         (t
          (etaf-db-with-transaction (etaf-agenda--store-db store)
            (while (< version etaf-agenda-schema-version)
              (let ((step (cdr (assq version etaf-agenda--migrations))))
                (unless step
                  (error "No migration from schema %d" version))
                (funcall step store)
                (setq version (1+ version))
                (etaf-agenda--store-set-schema store version))))
          'ok)))
    (error err)))

;;; ---------------------------------------------------------------------------
;;; Lifecycle
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--store-open (&optional file)
  "Open the pooled `etaf-db' v2 agenda store at FILE and return it."
  (let* ((file (expand-file-name (or file etaf-agenda-database-file)))
         (db (etaf-db-open file etaf-agenda--store-schema))
         (store (list :file file :db db))
         (status (etaf-agenda--store-migrate store)))
    (plist-put store :schema status)))

(defun etaf-agenda--store-close (store)
  "Close STORE's pooled database connection."
  (when-let* ((db (and store (plist-get store :db))))
    (etaf-db-close db))
  nil)

;;; ---------------------------------------------------------------------------
;;; Indexed Reads
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--query-to-where (query)
  "Convert equality plist/alist QUERY into a structured `:where' AST."
  (cond
   ((null query) nil)
   ((and (proper-list-p query) (keywordp (car query)))
    (cons 'and (cl-loop for (k v) on query by #'cddr collect (list '= k v))))
   ((listp query)
    (cons 'and (cl-loop for (k . v) in query collect (list '= k v))))
   (t (error "Invalid agenda query: %S" query))))

(defun etaf-agenda--store-page (store table &optional query)
  "Return rows of TABLE matching optional equality QUERY as a page plist."
  (let* ((db (etaf-agenda--store-db store))
         (items (etaf-db-select db table
                                :where (etaf-agenda--query-to-where query))))
    (list :items items :total (length items) :page 1 :page-size 20000)))

(defun etaf-agenda--store-count-active-entries (store)
  "Return count of non-deleted entries in STORE using indexed `COUNT(*)'."
  (etaf-db-count (etaf-agenda--store-db store) 'entries
                 :where '(or (is-null :deleted) (= :deleted 0))))

(defun etaf-agenda--store-entries-by-status (store status &optional include-deleted)
  "Return entries in STORE matching STATUS via `idx_entries_status_deleted'.
STATUS may be a single status string or a list of status strings."
  (let ((status-clause (if (listp status)
                           (list 'in :status status)
                         (list '= :status status))))
    (etaf-db-select
     (etaf-agenda--store-db store) 'entries
     :where (if include-deleted
                status-clause
              (list 'and
                    status-clause
                    '(or (is-null :deleted) (= :deleted 0))))
     :order-by '((:scheduled . asc) (:id . asc)))))

(defun etaf-agenda--store-entries-in-range (store from-ymd to-ymd)
  "Return active entries scheduled or due between FROM-YMD and TO-YMD."
  (etaf-db-select
   (etaf-agenda--store-db store) 'entries
   :where (list 'and
                '(or (is-null :deleted) (= :deleted 0))
                (list 'or
                      (list 'between :scheduled from-ymd to-ymd)
                      (list 'between :deadline from-ymd to-ymd)))
   :order-by '((:scheduled . asc) (:deadline . asc) (:id . asc))))

(defun etaf-agenda--store-entries-by-ids (store ids)
  "Return entries in STORE whose `:id' is in IDS."
  (when ids
    (etaf-db-select (etaf-agenda--store-db store) 'entries
                    :where (list 'in :id ids)
                    :order-by '((:id . asc)))))

(defun etaf-agenda--search-text-terms (query)
  "Extract searchable plain-text and `#tag' terms from QUERY."
  (let ((terms nil))
    (dolist (tok (split-string (string-trim (or query "")) "[ \t]+" t))
      (let ((low (downcase tok)))
        (cond
         ((and (> (length low) 1) (string-prefix-p "@" low)) nil)
         ((and (> (length low) 1) (string-prefix-p "+" low)) nil)
         ((string-match-p "\\`[!p][123]\\'" low) nil)
         ((and (> (length tok) 1) (string-prefix-p "#" tok))
          (push (substring tok 1) terms))
         (t (push tok terms)))))
    (nreverse terms)))

(defun etaf-agenda--store-like-search (db terms limit)
  "Run parameterized SQLite LIKE fallback on `entries' for TERMS on DB."
  (let ((clauses
         (mapcar (lambda (term)
                   (let ((pat (concat "%" term "%")))
                     (list 'or
                           (list 'like :title pat)
                           (list 'like :body pat)
                           (list 'like :tags pat))))
                 terms)))
    (etaf-db-select
     db 'entries
     :where (list 'and
                  '(or (is-null :deleted) (= :deleted 0))
                  (cons 'and clauses))
     :order-by '((:scheduled . asc) (:id . asc))
     :limit limit)))

(defun etaf-agenda--store-search (store query &optional limit)
  "Search active entries in STORE via FTS5 `entries_fts' for QUERY.
Return `:skip' when QUERY has only structured filters (`@'/`+'/`P1'), or a
list of matching entry rows."
  (let ((terms (etaf-agenda--search-text-terms query)))
    (if (null terms)
        :skip
      (let* ((db (etaf-agenda--store-db store))
             (cap (or limit 200))
             (fts-query (string-join terms " "))
             (fts-hits
              (condition-case _err
                  (etaf-db-fts-search
                   db 'entries fts-query
                   :where '(or (is-null :deleted) (= :deleted 0))
                   :literal t
                   :limit cap)
                (etaf-db-error nil)))
             (needs-substring
              (or (null fts-hits)
                  (cl-some (lambda (t1) (string-match-p "[^[:ascii:]]" t1))
                           terms))))
        (if (not needs-substring)
            fts-hits
          (let ((seen (make-hash-table :test #'equal))
                (merged nil))
            (dolist (row fts-hits)
              (puthash (plist-get row :id) t seen)
              (push row merged))
            (dolist (row (etaf-agenda--store-like-search db terms cap))
              (unless (gethash (plist-get row :id) seen)
                (puthash (plist-get row :id) t seen)
                (push row merged)))
            (nreverse merged)))))))

(defun etaf-agenda--ymd-bucket (ymd)
  "Return the YYYYMM bucket of YMD, an integer YYYYMMDD."
  (/ ymd 100))

(defun etaf-agenda--shift-bucket (bucket delta)
  "Return YYYYMM BUCKET shifted by DELTA months."
  (let* ((year (/ bucket 100))
         (month (% bucket 100))
         (total (+ (* year 12) (1- month) delta)))
    (+ (* (/ total 12) 100) (1+ (mod total 12)))))

(defun etaf-agenda--store-load (store month-ymd &optional full-year today-ymd)
  "Return the indexed window bounds, instances, and containers around MONTH-YMD.
Fetches adjacent YYYYMM buckets in one indexed IN query."
  (let* ((db (etaf-agenda--store-db store))
         (bucket (etaf-agenda--ymd-bucket month-ymd))
         (year (/ month-ymd 10000))
         (t-bucket (when today-ymd (etaf-agenda--ymd-bucket today-ymd)))
         (buckets (delete-dups
                   (delq nil
                         (append
                          (list (etaf-agenda--shift-bucket bucket -1)
                                bucket
                                (etaf-agenda--shift-bucket bucket 1))
                          (when t-bucket
                            (list (etaf-agenda--shift-bucket t-bucket -1)
                                  t-bucket))
                          (when full-year
                            (cl-loop for m from 1 to 12
                                     collect (+ (* year 100) m)))))))
         (from-ymd (+ (* (apply #'min buckets) 100) 1))
         (to-ymd (+ (* (apply #'max buckets) 100) 31))
         (instances (etaf-db-select db 'instances
                                    :where (list 'in :bucket buckets)
                                    :order-by '((:day . asc) (:id . asc))))
         (containers (etaf-db-select db 'containers
                                     :where '(or (is-null :deleted) (= :deleted 0))
                                     :order-by '((:sort . asc) (:id . asc)))))
    (list :from-ymd from-ymd
          :to-ymd to-ymd
          :instances instances
          :containers containers)))

(defun etaf-agenda--store-instances-for-entry (store entry-id)
  "Return all instance rows belonging to ENTRY-ID in STORE."
  (etaf-db-select (etaf-agenda--store-db store) 'instances
                  :where (list '= :entry entry-id)
                  :order-by '((:day . asc))))

(defun etaf-agenda--store-logs-for-entry (store entry-id &optional limit)
  "Return recent log rows for ENTRY-ID in STORE, newest first."
  (etaf-db-select (etaf-agenda--store-db store) 'logs
                  :where (list '= :entry entry-id)
                  :order-by '((:at . desc))
                  :limit limit))

;;; ---------------------------------------------------------------------------
;;; Transactional Writes
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--apply-one (db table op payload)
  "Apply single mutation OP with PAYLOAD to TABLE on DB."
  (let ((pk (if (eq table 'meta) :key :id)))
    (pcase op
      ('insert (etaf-db-insert db table payload))
      ('upsert (etaf-db-upsert db table payload))
      ((or 'update 'replace)
       (let ((changes (etaf-db-update db table payload)))
         (when (zerop changes)
           (signal 'etaf-db-error
                   (list (format "Missing %S row for key %S"
                                 table (plist-get payload pk)))))
         changes))
      ('delete
       (let ((key (if (listp payload) (plist-get payload pk) payload)))
         (etaf-db-delete db table :where (list '= pk key))))
      (_ (signal 'etaf-db-error
                 (list (format "Unsupported agenda mutation: %S" op)))))))

(defun etaf-agenda--store-apply (store table operations)
  "Apply OPERATIONS, a list of `(OPERATION PAYLOAD)', to TABLE atomically."
  (when operations
    (let ((db (etaf-agenda--store-db store)))
      (etaf-db-with-transaction db
        (mapcar (lambda (entry)
                  (etaf-agenda--apply-one db table (car entry) (cadr entry)))
                operations)))))

(provide 'etaf-agenda-store)
;;; etaf-agenda-store.el ends here
