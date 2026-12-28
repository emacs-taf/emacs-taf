;;; etaf-db-store.el --- SQLite Data source for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; SQLite Data Source backend for `etaf-db'.  Preserves the v1 single-table
;; `etaf-data-source' contract (`etaf-db-column', `etaf-db-table',
;; `etaf-db-database', `etaf-db-initialize', `etaf-db-source') and bridges v2
;; pooled multi-table handles to `etaf-data-source' via `etaf-db-table-source'.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'sqlite)
(require 'etaf-data-source)
(require 'etaf-db-conn)
(require 'etaf-db-schema)
(require 'etaf-db-query)

;; Opaque tokens let Data reconcile a committed external mutation without
;; coupling itself to SQLite connection or transaction objects.
(defvar etaf-db--reconciliation-sequence 0)
(defvar etaf-db--mutation-phase nil)

(defun etaf-db--reconciliation-token ()
  "Return a fresh opaque token for one SQLite mutation outcome."
  (list :etaf-db (cl-incf etaf-db--reconciliation-sequence)))

(cl-defstruct (etaf-db--table
               (:constructor etaf-db--table-create))
  id columns primary-key index)

;;;###autoload
(cl-defun etaf-db-column
    (id sql-name &key (type 'any) nullable primary)
  "Declare a SQLite column with semantic ID and physical SQL-NAME.

TYPE is one of `integer', `real', `text', `blob', or `any'.  NULLABLE allows
SQL NULL values.  PRIMARY marks the column as the table's identity; pass its
semantic ID as the table's PRIMARY-KEY so the source knows it.  SQL-NAME is
validated once and never comes from a runtime query."
  (unless (etaf-db--scalar-id-p id)
    (signal 'etaf-db-schema-error
            (list (format "Column ID must be a stable scalar: %S" id))))
  (unless (etaf-db--identifier-p sql-name)
    (signal 'etaf-db-schema-error
            (list (format "Invalid SQLite column name: %S" sql-name))))
  (unless (memq type etaf-db--types)
    (signal 'etaf-db-schema-error
            (list (format "Unsupported SQLite column type: %S" type))))
  (etaf-db--column-create
   :id id :sql-name sql-name :type type
   :nullable (and nullable t) :primary (and primary t)))

(defun etaf-db--column-index (columns)
  "Return an equal-tested index for COLUMNS."
  (unless (and (proper-list-p columns) columns)
    (signal 'etaf-db-schema-error
            (list "SQLite table requires at least one column")))
  (let ((index (make-hash-table :test #'equal))
        (names (make-hash-table :test #'equal)))
    (dolist (column columns index)
      (unless (etaf-db--column-p column)
        (signal 'etaf-db-schema-error (list "Invalid SQLite column")))
      (when (gethash (etaf-db--column-id column) index)
        (signal 'etaf-db-schema-error
                (list "Duplicate SQLite semantic column ID")))
      (let ((name (downcase (etaf-db--column-sql-name column))))
        (when (gethash name names)
          (signal 'etaf-db-schema-error
                  (list "Duplicate SQLite physical column name")))
        (puthash name t names))
      (puthash (etaf-db--column-id column) column index))))

;;;###autoload
(defun etaf-db-table (id columns &optional primary-key)
  "Declare table ID from COLUMNS and optional PRIMARY-KEY semantic ID.
Without it the table has no identity, and the mutations that need one are
rejected."
  (unless (or (symbolp id) (stringp id))
    (signal 'etaf-db-schema-error
            (list (format "Table ID must be a stable scalar: %S" id))))
  (let* ((columns (copy-sequence columns))
         (index (etaf-db--column-index columns))
         (primary (and primary-key (gethash primary-key index))))
    (when (and primary-key (not primary))
      (signal 'etaf-db-schema-error
              (list (format "Unknown primary column: %S" primary-key))))
    (when primary
      (setf (etaf-db--column-primary primary) t
            (etaf-db--column-nullable primary) nil))
    (etaf-db--table-create :id id :columns columns
                           :primary-key primary-key :index index)))

;;;###autoload
(defun etaf-db-database (file table)
  "Describe SQLite FILE using typed TABLE metadata."
  (unless (and (stringp file) (not (string-empty-p file)))
    (signal 'etaf-db-schema-error (list "SQLite file must be nonempty")))
  (unless (etaf-db--table-p table)
    (signal 'etaf-db-schema-error (list "SQLite database needs a table")))
  (etaf-db--database-create :file (expand-file-name file) :table table))

(defun etaf-db--call (database function)
  "Call FUNCTION with DATABASE's pooled WAL connection from `etaf-db-conn'.

Connections are opened on demand with WAL and busy-timeout pragmas and stay
pooled across queries and mutations until released via `etaf-db-close' or
`etaf-db-close-all'."
  (etaf-db--with-conn database function))

(defun etaf-db--transaction (database connection function)
  "Run FUNCTION in a transaction on pooled CONNECTION for DATABASE."
  (let ((entry (gethash (etaf-db--resolve-key database) etaf-db--pool)))
    (sqlite-transaction connection)
    (when entry
      (cl-incf (etaf-db--pool-entry-tx-depth entry)))
    (unwind-protect
        (let ((value
               (condition-case body-err
                   (funcall function connection)
                 ((error quit)
                  (setq etaf-db--mutation-phase 'rolling-back)
                  (let ((rollback-err
                         (condition-case rollback-condition
                             (progn (sqlite-rollback connection) nil)
                           ((error quit) rollback-condition))))
                    (if rollback-err
                        (progn
                          (setq etaf-db--mutation-phase 'unknown)
                          (etaf-db-close database)
                          (signal 'etaf-db-commit-unknown
                                  (list :failure-phase 'rollback
                                        :error body-err
                                        :rollback-error rollback-err)))
                      (setq etaf-db--mutation-phase 'rolled-back)
                      (signal (car body-err) (cdr body-err))))))))
          (condition-case commit-err
              (progn
                (setq etaf-db--mutation-phase 'committing)
                (sqlite-commit connection)
                (setq etaf-db--mutation-phase 'committed)
                value)
            ((error quit)
             (setq etaf-db--mutation-phase 'unknown)
             (etaf-db-close database)
             (signal 'etaf-db-commit-unknown
                     (list :failure-phase 'commit :error commit-err)))))
      (when entry
        (setf (etaf-db--pool-entry-tx-depth entry)
              (max 0 (1- (etaf-db--pool-entry-tx-depth entry))))))))

(defun etaf-db--column-ddl (column)
  "Return DDL for v1 COLUMN."
  (concat (etaf-db--identifier
           (etaf-db--column-sql-name column) "column")
          " " (etaf-db--sql-type
               (etaf-db--column-type column))
          (when (etaf-db--column-primary column) " PRIMARY KEY")
          (unless (or (etaf-db--column-nullable column)
                      (etaf-db--column-primary column))
            " NOT NULL")))

(defun etaf-db--existing-columns (connection table)
  "Return an equal-tested set of TABLE's existing physical column names."
  (let ((table-name (etaf-db--physical-name
                     (etaf-db--table-id table) "table"))
        (names (make-hash-table :test #'equal)))
    (dolist (row (sqlite-select connection
                                (format "PRAGMA table_info(%s)" table-name)))
      (puthash (downcase (nth 1 row)) t names))
    names))

(defun etaf-db--reconcile-columns (connection table)
  "Add TABLE's missing nullable columns to CONNECTION or signal schema error."
  (let ((existing (etaf-db--existing-columns connection table))
        (table-name (etaf-db--physical-name
                     (etaf-db--table-id table) "table")))
    (dolist (column (etaf-db--table-columns table))
      (let ((name (downcase (etaf-db--column-sql-name column))))
        (unless (gethash name existing)
          (cond
           ((etaf-db--column-primary column)
            (signal 'etaf-db-schema-error
                    (list (format "Existing table %s lacks its primary column %s"
                                  table-name
                                  (etaf-db--column-sql-name column)))))
           ((etaf-db--column-nullable column)
            (sqlite-execute
             connection
             (format "ALTER TABLE %s ADD COLUMN %s %s"
                     table-name
                     (etaf-db--identifier
                      (etaf-db--column-sql-name column) "column")
                     (etaf-db--sql-type
                      (etaf-db--column-type column)))))
           (t
            (signal
             'etaf-db-schema-error
             (list (format "Existing table %s lacks non-nullable column %s"
                           table-name
                           (etaf-db--column-sql-name column)))))))))))

;;;###autoload
(defun etaf-db-initialize (database)
  "Create DATABASE's table if it does not exist and return DATABASE.

When the table already exists, columns the descriptor has gained are added in
place as long as they are nullable; a missing primary or declared non-nullable
column signals `etaf-db-schema-error' instead of leaving a half-matching
table behind."
  (etaf-db--call
   database
   (lambda (connection)
     (let ((table (etaf-db--database-table database)))
       (sqlite-execute
        connection
        (format "CREATE TABLE IF NOT EXISTS %s (%s)"
                (etaf-db--physical-name
                 (etaf-db--table-id table) "table")
                (mapconcat #'etaf-db--column-ddl
                           (etaf-db--table-columns table) ", ")))
       (etaf-db--reconcile-columns connection table))))
  database)

(defun etaf-db--alist-p (value)
  "Return non-nil when VALUE is a non-empty proper alist of cons cells."
  (and (proper-list-p value) value (cl-every #'consp value)))

(defun etaf-db--plist-p (value)
  "Return non-nil when VALUE is an even-length plist with non-cons keys."
  (and (proper-list-p value)
       value
       (cl-evenp (length value))
       (not (consp (car value)))))

(defun etaf-db--record-value (record key)
  "Return KEY from plist, alist, or hash RECORD."
  (cond
   ((hash-table-p record) (gethash key record))
   ((etaf-db--alist-p record) (cdr (assoc key record)))
   ((etaf-db--plist-p record)
    (let ((tail record) (val nil) (found nil))
      (while (and (consp tail) (not found))
        (if (equal (car tail) key)
            (setq val (cadr tail) found t)
          (setq tail (cddr tail))))
      val))
   (t nil)))

(defun etaf-db--payload-has-key-p (payload key)
  "Return non-nil when PAYLOAD explicitly contains KEY."
  (cond
   ((hash-table-p payload)
    (not (eq (gethash key payload etaf-db--missing-key)
             etaf-db--missing-key)))
   ((null payload) nil)
   ((etaf-db--alist-p payload)
    (and (assoc key payload) t))
   ((etaf-db--plist-p payload)
    (let ((tail payload) (found nil))
      (while (and (consp tail) (not found))
        (if (equal (car tail) key)
            (setq found t)
          (setq tail (cddr tail))))
      found))
   (t nil)))

(defun etaf-db--query-pairs (table query)
  "Return allowlisted (COLUMN . VALUE) pairs from QUERY using TABLE."
  (cond
   ((null query) nil)
   ((and (proper-list-p query) (keywordp (car query)))
    (cl-loop for (key value) on query by #'cddr
             collect (cons (gethash key (etaf-db--table-index table)) value)))
   ((listp query)
    (cl-loop for (key . value) in query
             collect (cons (gethash key (etaf-db--table-index table)) value)))
   (t
    (signal 'etaf-db-error
            (list "SQLite query must be a plist or alist")))))

(defun etaf-db--where (table query)
  "Return (SQL . VALUES) for allowlisted equality QUERY using TABLE."
  (let (parts values)
    (dolist (pair (etaf-db--query-pairs table query))
      (unless (car pair)
        (signal 'etaf-db-error (list "Unknown SQLite query column")))
      (let ((col (etaf-db--identifier
                  (etaf-db--column-sql-name (car pair)) "column")))
        (if (null (cdr pair))
            (push (format "%s IS NULL" col) parts)
          (push (format "%s = ?" col) parts)
          (push (cdr pair) values))))
    (cons (if parts (concat " WHERE " (string-join (nreverse parts) " AND ")) "")
          (nreverse values))))

(defun etaf-db--row-plist (table row)
  "Convert positional SQLite ROW to a semantic plist using TABLE."
  (let (result)
    (cl-loop for column in (etaf-db--table-columns table)
             for value in row
             do (push (etaf-db--column-id column) result)
             do (push value result))
    (nreverse result)))

(defun etaf-db--select-items (database query page page-size)
  "Load PAGE of PAGE-SIZE items from DATABASE for QUERY."
  (let* ((table (etaf-db--database-table database))
         (where (etaf-db--where table query))
         (values (cdr where))
         (page (max 1 (or page 1)))
         (page-size (max 1 (or page-size 20)))
         (offset (* (1- page) page-size))
         (names (mapcar (lambda (column)
                          (etaf-db--identifier
                           (etaf-db--column-sql-name column) "column"))
                        (etaf-db--table-columns table)))
         (table-name (etaf-db--physical-name
                      (etaf-db--table-id table) "table"))
         (order (when-let* ((primary (etaf-db--table-primary-key table)))
                  (format " ORDER BY %s"
                          (etaf-db--identifier
                           (etaf-db--column-sql-name
                            (gethash primary (etaf-db--table-index table)))
                           "column")))))
    (etaf-db--call
     database
     (lambda (connection)
       (let ((total (sqlite-select
                     connection
                     (format "SELECT COUNT(*) FROM %s%s" table-name
                             (car where))
                     values))
             (rows (sqlite-select
                    connection
                    (format "SELECT %s FROM %s%s%s LIMIT ? OFFSET ?"
                            (string-join names ", ") table-name (car where)
                            (or order ""))
                    (append values (list page-size offset)))))
         (list :items (mapcar (lambda (row) (etaf-db--row-plist table row)) rows)
               :total (caar total)
               :page page :page-size page-size))))))

(defun etaf-db--payload-columns (table payload)
  "Return (COLUMN . VALUE) pairs from writable PAYLOAD fields using TABLE."
  (let (result)
    (dolist (column (etaf-db--table-columns table) (nreverse result))
      (let ((key (etaf-db--column-id column)))
        (when (and (not (etaf-db--column-primary column))
                   (etaf-db--payload-has-key-p payload key))
          (push (cons column (etaf-db--record-value payload key)) result))))))

(defun etaf-db--present-columns (table payload)
  "Return columns of TABLE present in PAYLOAD."
  (cl-remove-if-not
   (lambda (col) (etaf-db--payload-has-key-p payload (etaf-db--column-id col)))
   (etaf-db--table-columns table)))

(defun etaf-db--mutation-result (connection operation value &optional id)
  "Return a normalized mutation result for OPERATION and VALUE from CONNECTION."
  (list :operation operation
        :id (or id
                (when (eq operation 'insert)
                  (caar (sqlite-select connection "SELECT last_insert_rowid()"))))
        :changes (caar (sqlite-select connection "SELECT changes()"))
        :value value))

(defun etaf-db--require-primary (table)
  "Signal `etaf-db-schema-error' unless TABLE declares a primary key."
  (unless (etaf-db--table-primary-key table)
    (signal 'etaf-db-schema-error
            (list "Mutations require a primary key"))))

(defun etaf-db--apply-insert (conn table-name table payload)
  "Execute v1 INSERT on CONN for TABLE-NAME/TABLE with PAYLOAD."
  (let* ((columns (etaf-db--present-columns table payload))
         (names (mapcar (lambda (c)
                          (etaf-db--identifier (etaf-db--column-sql-name c) "column"))
                        columns))
         (marks (make-list (length columns) "?")))
    (unless columns
      (signal 'etaf-db-error (list "Insert payload is empty")))
    (sqlite-execute
     conn
     (format "INSERT INTO %s (%s) VALUES (%s)"
             table-name (string-join names ", ") (string-join marks ", "))
     (mapcar (lambda (c) (etaf-db--record-value payload (etaf-db--column-id c)))
             columns))))

(defun etaf-db--apply-update (conn table-name table primary payload)
  "Execute v1 UPDATE/REPLACE on CONN for TABLE-NAME/TABLE/PRIMARY with PAYLOAD."
  (let* ((id (etaf-db--record-value payload primary))
         (columns (etaf-db--payload-columns table payload))
         (pk-col (etaf-db--identifier
                  (etaf-db--column-sql-name
                   (gethash primary (etaf-db--table-index table)))
                  "column")))
    (unless id
      (signal 'etaf-db-error (list "Update payload lacks primary key")))
    (unless columns
      (signal 'etaf-db-error (list "Update payload has no fields")))
    (prog1
        (sqlite-execute
         conn
         (format "UPDATE %s SET %s WHERE %s = ?"
                 table-name
                 (mapconcat
                  (lambda (pair)
                    (format "%s = ?"
                            (etaf-db--identifier
                             (etaf-db--column-sql-name (car pair)) "column")))
                  columns ", ")
                 pk-col)
         (append (mapcar #'cdr columns) (list id)))
      (when (zerop (caar (sqlite-select conn "SELECT changes()")))
        (signal 'etaf-db-error
                (list (format "No SQLite row for primary key %S" id)))))))

(defun etaf-db--apply-upsert (conn table-name table primary payload)
  "Execute v1 UPSERT on CONN for TABLE-NAME/TABLE/PRIMARY with PAYLOAD."
  (let* ((columns (etaf-db--present-columns table payload))
         (names (mapcar (lambda (c)
                          (etaf-db--identifier (etaf-db--column-sql-name c) "column"))
                        columns))
         (marks (make-list (length columns) "?"))
         (id (etaf-db--record-value payload primary))
         (updates (cl-remove-if #'etaf-db--column-primary columns))
         (pk-col (etaf-db--identifier
                  (etaf-db--column-sql-name
                   (gethash primary (etaf-db--table-index table)))
                  "column")))
    (unless id
      (signal 'etaf-db-error (list "Upsert payload lacks primary key")))
    (unless columns
      (signal 'etaf-db-error (list "Upsert payload is empty")))
    (sqlite-execute
     conn
     (format "INSERT INTO %s (%s) VALUES (%s) ON CONFLICT (%s) %s"
             table-name (string-join names ", ") (string-join marks ", ")
             pk-col
             (if updates
                 (concat
                  "DO UPDATE SET "
                  (mapconcat
                   (lambda (col)
                     (let ((n (etaf-db--identifier
                               (etaf-db--column-sql-name col) "column")))
                       (format "%s = excluded.%s" n n)))
                   updates ", "))
               "DO NOTHING"))
     (mapcar (lambda (c) (etaf-db--record-value payload (etaf-db--column-id c)))
             columns))))

(defun etaf-db--apply-delete (conn table-name table primary payload)
  "Execute v1 DELETE on CONN for TABLE-NAME/TABLE/PRIMARY with PAYLOAD."
  (let ((id (if (and (or (listp payload) (hash-table-p payload))
                     (etaf-db--payload-has-key-p payload primary))
                (etaf-db--record-value payload primary)
              payload))
        (pk-col (etaf-db--identifier
                 (etaf-db--column-sql-name
                  (gethash primary (etaf-db--table-index table)))
                 "column")))
    (unless id
      (signal 'etaf-db-error (list "Delete payload lacks primary key")))
    (sqlite-execute conn (format "DELETE FROM %s WHERE %s = ?" table-name pk-col)
                    (list id))))

(defun etaf-db--apply-mutation (conn table operation payload)
  "Apply one OPERATION with PAYLOAD to TABLE on CONN and return its result."
  (let* ((table-name (etaf-db--physical-name (etaf-db--table-id table) "table"))
         (primary (etaf-db--table-primary-key table))
         (value
          (pcase operation
            ('insert (etaf-db--apply-insert conn table-name table payload))
            ((or 'replace 'update)
             (etaf-db--apply-update conn table-name table primary payload))
            ('upsert (etaf-db--apply-upsert conn table-name table primary payload))
            ('delete (etaf-db--apply-delete conn table-name table primary payload))
            (_ (signal 'etaf-db-error
                       (list (format "Unsupported SQLite mutation: %S"
                                     operation)))))))
    (etaf-db--mutation-result
     conn operation value
     (when (eq operation 'upsert)
       (etaf-db--record-value payload primary)))))

(defun etaf-db--mutate (database operation payload)
  "Apply one Data mutation OPERATION with PAYLOAD to DATABASE."
  (let ((table (etaf-db--database-table database)))
    (etaf-db--require-primary table)
    (let ((etaf-db--mutation-phase 'body))
      (etaf-db--call
       database
       (lambda (connection)
         (etaf-db--transaction
          database connection
          (lambda (tx-conn)
            (etaf-db--apply-mutation tx-conn table operation payload))))))))

(defun etaf-db--mutate-batch (database operations)
  "Apply OPERATIONS to DATABASE in one transaction and return their results."
  (let ((table (etaf-db--database-table database)))
    (etaf-db--require-primary table)
    (let ((etaf-db--mutation-phase 'body))
      (etaf-db--call
       database
       (lambda (connection)
         (etaf-db--transaction
          database connection
          (lambda (tx-conn)
            (mapcar (lambda (op)
                      (etaf-db--apply-mutation tx-conn table
                                               (car op) (cadr op)))
                    operations))))))))

(defun etaf-db--mutate-outcome (database operation payload)
  "Return a commit-certified outcome for DATABASE mutation OPERATION and PAYLOAD."
  (let ((token (etaf-db--reconciliation-token)))
    (condition-case err
        (let ((result (etaf-db--mutate database operation payload)))
          (list :certainty 'committed
                :operation operation
                :result result
                :reconciliation-token token))
      ((error quit)
       (list :certainty (if (memq (car err) '(etaf-db-commit-unknown quit))
                            'external-unknown
                          'rolled-back)
             :operation operation
             :error err
             :reconciliation-token token)))))

;;;###autoload
(defun etaf-db-source (database)
  "Return an `etaf-data-source' backed by v1 single-table DATABASE.
Supports equality queries and `insert', `replace', `update', `upsert', and
`delete' mutations with commit-certainty outcomes and atomic `:mutate-batch'."
  (unless (etaf-db--database-p database)
    (signal 'wrong-type-argument
            (list 'etaf-db--database-p database)))
  (let* ((table (etaf-db--database-table database))
         (primary (etaf-db--table-primary-key table)))
    (etaf-data-source
     :name 'etaf-db
     :provider 'sqlite
     :item-key (and primary
                    (lambda (record)
                      (etaf-db--record-value record primary)))
     :load (lambda (query page page-size)
             (etaf-db--select-items database query page page-size))
     :mutate (lambda (operation payload)
               (etaf-db--mutate-outcome database operation payload))
     :mutate-batch (lambda (operations)
                     (etaf-db--mutate-batch database operations)))))

;;;; v2 pooled handle Data Source adapter

(defun etaf-db--equality-where (query)
  "Convert equality plist or alist QUERY into a structured `:where' AST."
  (cond
   ((null query) nil)
   ((and (proper-list-p query) (keywordp (car query)))
    (cons 'and (cl-loop for (k v) on query by #'cddr collect (list '= k v))))
   ((listp query)
    (cons 'and (cl-loop for (k . v) in query collect (list '= k v))))
   (t (signal 'etaf-db-error (list "Query must be a plist or alist")))))

(defun etaf-db--v2-apply-op (db table pk-key operation payload)
  "Apply one Data mutation OPERATION on v2 handle DB for TABLE and PK-KEY."
  (let ((changes
         (pcase operation
           ('insert (etaf-db-insert db table payload))
           ('upsert (etaf-db-upsert db table payload))
           ((or 'update 'replace)
            (let ((n (etaf-db-update db table payload)))
              (when (zerop n)
                (signal 'etaf-db-error
                        (list (format "No SQLite row for key %S"
                                      (etaf-db--record-value payload pk-key)))))
              n))
           ('delete
            (let ((id (if (and (or (listp payload) (hash-table-p payload))
                               (etaf-db--payload-has-key-p payload pk-key))
                          (etaf-db--record-value payload pk-key)
                        payload)))
              (unless id
                (signal 'etaf-db-error (list "Delete payload lacks primary key")))
              (etaf-db-delete db table :where (list '= pk-key id))))
           (_ (signal 'etaf-db-error
                      (list (format "Unsupported mutation: %S" operation)))))))
    (list :operation operation
          :id (or (and pk-key
                       (if (or (listp payload) (hash-table-p payload))
                           (etaf-db--record-value payload pk-key)
                         payload))
                  (when (eq operation 'insert)
                    (caar (etaf-db-query-raw db "SELECT last_insert_rowid()"))))
          :changes (or changes 0))))

;;;###autoload
(defun etaf-db-table-source (db table)
  "Return an `etaf-data-source' over TABLE in v2 pooled handle DB."
  (unless (etaf-db--handle-p db)
    (signal 'wrong-type-argument (list 'etaf-db-handle-p db)))
  (let* ((tspec (etaf-db--lookup-table db table))
         (pk-cols (and tspec (etaf-db--table-spec-primary-key tspec)))
         (pk-key (and (= (length pk-cols) 1)
                      (etaf-db--column-id (car pk-cols)))))
    (etaf-data-source
     :name 'etaf-db
     :provider 'sqlite
     :item-key (and pk-key
                    (lambda (record) (etaf-db--record-value record pk-key)))
     :load (lambda (query page page-size)
             (let* ((page (max 1 (or page 1)))
                    (page-size (max 1 (or page-size 20)))
                    (where (etaf-db--equality-where query))
                    (total (etaf-db-count db table :where where))
                    (items (etaf-db-select
                            db table :where where
                            :order-by (when pk-key (list (cons pk-key 'asc)))
                            :limit page-size
                            :offset (* (1- page) page-size))))
               (list :items items :total total :page page :page-size page-size)))
     :mutate (lambda (operation payload)
               (let ((token (etaf-db--reconciliation-token)))
                 (condition-case err
                     (let ((res (etaf-db-with-transaction db
                                  (etaf-db--v2-apply-op
                                   db table pk-key operation payload))))
                       (list :certainty 'committed :operation operation
                             :result res :reconciliation-token token))
                   ((error quit)
                    (list :certainty (if (memq (car err)
                                               '(etaf-db-commit-unknown quit))
                                         'external-unknown
                                       'rolled-back)
                          :operation operation
                          :error err :reconciliation-token token)))))
     :mutate-batch (lambda (operations)
                     (etaf-db-with-transaction db
                       (mapcar (lambda (op)
                                 (etaf-db--v2-apply-op
                                  db table pk-key (car op) (cadr op)))
                               operations))))))

(provide 'etaf-db-store)
;;; etaf-db-store.el ends here
