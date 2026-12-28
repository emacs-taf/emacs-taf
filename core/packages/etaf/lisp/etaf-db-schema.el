;;; etaf-db-schema.el --- Multi-table schemas, migrations & FTS5 for ETAF DB -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Declarative multi-table SQLite schemas, composite primary keys, secondary
;; indexes, FTS5 virtual tables with automatic sync triggers, and ordered
;; transactional `PRAGMA user_version' migrations for `etaf-db'.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'sqlite)
(require 'etaf-db-conn)

(defconst etaf-db--types
  '(integer real text blob any)
  "Supported SQLite declaration types.")

(defvar etaf-db--schemas (make-hash-table :test #'eq)
  "Registry mapping schema symbol name to `etaf-db--schema' descriptor.")

;;;; Schema descriptor structs

(cl-defstruct (etaf-db--column
               (:constructor etaf-db--column-create))
  id sql-name type nullable primary default-set default-val unique references)

(cl-defstruct (etaf-db--index-spec
               (:constructor etaf-db--index-spec-create))
  name columns unique)

(cl-defstruct (etaf-db--fts-spec
               (:constructor etaf-db--fts-spec-create))
  name columns tokenize)

(cl-defstruct (etaf-db--table-spec
               (:constructor etaf-db--table-spec-create))
  name sql-name columns primary-key col-index indexes fts)

(cl-defstruct (etaf-db--schema
               (:constructor etaf-db--schema-create))
  name version tables table-index migrations)

;;;; Column and identifier parsing helpers

(defun etaf-db--semantic-key (col-id)
  "Normalize column identifier COL-ID to a keyword semantic key."
  (cond
   ((keywordp col-id) col-id)
   ((and (symbolp col-id) col-id)
    (intern (concat ":" (symbol-name col-id))))
   ((and (stringp col-id) (not (string-empty-p col-id)))
    (intern (concat ":" col-id)))
   (t
    (signal 'etaf-db-schema-error
            (list (format "Invalid column ID: %S" col-id))))))

(defun etaf-db--sql-type (type)
  "Return SQLite DDL type string for TYPE symbol."
  (pcase type
    ('integer "INTEGER")
    ('real "REAL")
    ('text "TEXT")
    ('blob "BLOB")
    ('any "BLOB")
    (_ (signal 'etaf-db-schema-error
               (list (format "Unsupported SQLite column type: %S" type))))))

(defun etaf-db--format-default (value)
  "Format scalar default VALUE safely as SQL literal."
  (cond
   ((null value) "NULL")
   ((integerp value) (number-to-string value))
   ((floatp value) (number-to-string value))
   ((stringp value)
    (format "'%s'" (replace-regexp-in-string "'" "''" value t t)))
   (t
    (signal 'etaf-db-schema-error
            (list (format "Unsupported SQLite DEFAULT value: %S" value))))))

(defun etaf-db--parse-column-spec (spec)
  "Parse declarative column SPEC into an `etaf-db--column' struct."
  (if (etaf-db--column-p spec)
      spec
    (unless (and (consp spec) (>= (length spec) 2))
      (signal 'etaf-db-schema-error
              (list (format "Invalid column spec: %S" spec))))
    (let* ((raw-id (nth 0 spec))
           (type (nth 1 spec))
           (opts (nthcdr 2 spec))
           (sem-id (etaf-db--semantic-key raw-id))
           (sql-name (or (plist-get opts :sql-name)
                         (etaf-db--raw-name raw-id "column")))
           (nullable (cond
                      ((plist-member opts :nullable)
                       (and (plist-get opts :nullable) t))
                      ((plist-member opts :not-null)
                       (not (plist-get opts :not-null)))
                      (t nil)))
           (primary (and (plist-get opts :primary) t))
           (has-default (and (plist-member opts :default) t))
           (default-val (plist-get opts :default))
           (unique (and (plist-get opts :unique) t))
           (refs (plist-get opts :references)))
      (unless (etaf-db--identifier-p sql-name)
        (signal 'etaf-db-schema-error
                (list (format "Invalid SQLite column name: %S" sql-name))))
      (unless (memq type etaf-db--types)
        (signal 'etaf-db-schema-error
                (list (format "Unsupported SQLite column type: %S" type))))
      (when refs
        (unless (and (consp refs) (= (length refs) 2))
          (signal 'etaf-db-schema-error
                  (list (format "Invalid :references spec: %S" refs))))
        (etaf-db--raw-name (nth 0 refs) "referenced table")
        (etaf-db--raw-name (nth 1 refs) "referenced column"))
      (etaf-db--column-create
       :id sem-id :sql-name sql-name :type type
       :nullable (and nullable (not primary))
       :primary primary
       :default-set has-default :default-val default-val
       :unique unique :references refs))))

(defun etaf-db--build-col-lookup (columns)
  "Return hash table indexing COLUMNS by semantic key, symbol, and SQL name."
  (unless (and (proper-list-p columns) columns)
    (signal 'etaf-db-schema-error
            (list "SQLite table requires at least one column")))
  (let ((lookup (make-hash-table :test #'equal))
        (seen-ids (make-hash-table :test #'equal))
        (seen-sql (make-hash-table :test #'equal)))
    (dolist (col columns lookup)
      (let* ((cid (etaf-db--column-id col))
             (sql (etaf-db--column-sql-name col))
             (sql-down (downcase sql)))
        (when (gethash cid seen-ids)
          (signal 'etaf-db-schema-error
                  (list (format "Duplicate column ID: %S" cid))))
        (when (gethash sql-down seen-sql)
          (signal 'etaf-db-schema-error
                  (list (format "Duplicate SQL column name: %s" sql))))
        (puthash cid t seen-ids)
        (puthash sql-down t seen-sql)
        (puthash cid col lookup)
        (when (keywordp cid)
          (puthash (intern (substring (symbol-name cid) 1)) col lookup))
        (puthash sql col lookup)
        (puthash (intern sql) col lookup)
        (puthash (intern (concat ":" sql)) col lookup)))))

(defun etaf-db--resolve-table-col (table-spec col-ref)
  "Resolve COL-REF against TABLE-SPEC's declared columns or signal error."
  (or (gethash col-ref (etaf-db--table-spec-col-index table-spec))
      (signal 'etaf-db-schema-error
              (list (format "Unknown column %S in table %S"
                            col-ref (etaf-db--table-spec-name table-spec))))))

(defun etaf-db--parse-primary-key (raw-pk columns col-index)
  "Resolve primary-key column list from RAW-PK and COLUMNS using COL-INDEX."
  (let* ((refs (cond
                ((null raw-pk)
                 (mapcar #'etaf-db--column-id
                         (cl-remove-if-not #'etaf-db--column-primary columns)))
                ((listp raw-pk) raw-pk)
                (t (list raw-pk))))
         (pk-cols nil))
    (dolist (ref refs)
      (let ((col (gethash ref col-index)))
        (unless col
          (signal 'etaf-db-schema-error
                  (list (format "Unknown primary-key column: %S" ref))))
        (setf (etaf-db--column-primary col) t
              (etaf-db--column-nullable col) nil)
        (cl-pushnew col pk-cols :test #'eq)))
    (nreverse pk-cols)))

(defun etaf-db--parse-index-entry (entry table-spec)
  "Parse index ENTRY for TABLE-SPEC into an `etaf-db--index-spec'."
  (let* ((plist-p (and (consp entry) (keywordp (car entry))))
         (name-raw (if plist-p (plist-get entry :name) (car entry)))
         (col-entries (if plist-p (plist-get entry :columns) (cdr entry)))
         (unique (and plist-p (plist-get entry :unique) t))
         (idx-name (etaf-db--raw-name name-raw "index")))
    (unless (and (proper-list-p col-entries) col-entries)
      (signal 'etaf-db-schema-error
              (list (format "Index %s requires at least one column" idx-name))))
    (let ((parsed-cols
           (mapcar
            (lambda (item)
              (let* ((col-ref (if (consp item) (car item) item))
                     (dir (if (consp item) (cdr item) 'asc))
                     (col (etaf-db--resolve-table-col table-spec col-ref)))
                (unless (memq dir '(asc desc :asc :desc))
                  (signal 'etaf-db-schema-error
                          (list (format "Invalid index sort direction: %S" dir))))
                (cons col (if (memq dir '(desc :desc)) 'desc 'asc))))
            col-entries)))
      (etaf-db--index-spec-create
       :name idx-name :columns parsed-cols :unique unique))))

(defun etaf-db--validate-tokenize (tokenize)
  "Validate FTS5 TOKENIZE string against safe tokenizer characters."
  (let ((tok (or tokenize "unicode61")))
    (unless (and (stringp tok)
                 (string-match-p "\\`[A-Za-z][A-Za-z0-9_ -]*\\'" tok))
      (signal 'etaf-db-schema-error
              (list (format "Unsafe FTS5 tokenizer: %S" tok))))
    tok))

(defun etaf-db--parse-fts-spec (fts table-spec)
  "Parse `:fts' plist FTS for TABLE-SPEC into an `etaf-db--fts-spec'."
  (when fts
    (unless (and (proper-list-p fts) (keywordp (car fts)))
      (signal 'etaf-db-schema-error
              (list (format "Invalid :fts specification: %S" fts))))
    (let* ((fts-name (etaf-db--raw-name (plist-get fts :name) "FTS table"))
           (raw-cols (plist-get fts :columns))
           (tokenize (etaf-db--validate-tokenize (plist-get fts :tokenize))))
      (unless (and (proper-list-p raw-cols) raw-cols)
        (signal 'etaf-db-schema-error
                (list (format "FTS table %s requires at least one column"
                              fts-name))))
      (etaf-db--fts-spec-create
       :name fts-name
       :columns (mapcar (lambda (c) (etaf-db--resolve-table-col table-spec c))
                        raw-cols)
       :tokenize tokenize))))

(defun etaf-db--parse-table-spec (spec)
  "Parse table plist SPEC into an `etaf-db--table-spec' struct."
  (unless (and (proper-list-p spec) (keywordp (car spec)))
    (signal 'etaf-db-schema-error
            (list (format "Table spec must be a plist: %S" spec))))
  (let* ((raw-name (plist-get spec :name))
         (sql-name (etaf-db--raw-name raw-name "table"))
         (sym-name (if (symbolp raw-name) raw-name (intern sql-name)))
         (columns (mapcar #'etaf-db--parse-column-spec
                          (plist-get spec :columns)))
         (col-index (etaf-db--build-col-lookup columns))
         (pk-cols (etaf-db--parse-primary-key
                   (plist-get spec :primary-key) columns col-index))
         (tbl (etaf-db--table-spec-create
               :name sym-name :sql-name sql-name
               :columns columns :primary-key pk-cols
               :col-index col-index)))
    (setf (etaf-db--table-spec-indexes tbl)
          (mapcar (lambda (idx) (etaf-db--parse-index-entry idx tbl))
                  (plist-get spec :indexes))
          (etaf-db--table-spec-fts tbl)
          (etaf-db--parse-fts-spec (plist-get spec :fts) tbl))
    tbl))

(defun etaf-db--parse-migrations (migrations max-version)
  "Validate and sort MIGRATIONS alist by ascending target version."
  (let ((parsed nil)
        (seen (make-hash-table :test #'eql)))
    (dolist (entry migrations)
      (unless (and (consp entry)
                   (integerp (car entry))
                   (> (car entry) 0)
                   (<= (car entry) max-version))
        (signal 'etaf-db-schema-error
                (list (format "Invalid migration version entry: %S" entry))))
      (when (gethash (car entry) seen)
        (signal 'etaf-db-schema-error
                (list (format "Duplicate migration for version %d" (car entry)))))
      (let ((action (cdr entry)))
        (unless (or (functionp action)
                    (stringp action)
                    (and (proper-list-p action)
                         (cl-every #'stringp action)))
          (signal 'etaf-db-schema-error
                  (list (format "Migration action must be function or SQL: %S"
                                action)))))
      (puthash (car entry) t seen)
      (push entry parsed))
    (sort parsed (lambda (a b) (< (car a) (car b))))))

;;;###autoload
(cl-defun etaf-db-define-schema (name &key (version 1) tables migrations)
  "Define and register a multi-table SQLite schema named NAME.
VERSION is a positive integer persisted in `PRAGMA user_version'.
TABLES is a list of table plists (`:name', `:columns', `:primary-key',
`:indexes', `:fts').  MIGRATIONS is an alist of `(TARGET-VERSION . ACTION)'
run inside a transaction when upgrading existing databases."
  (unless (and (symbolp name) name)
    (signal 'etaf-db-schema-error
            (list (format "Schema name must be a non-nil symbol: %S" name))))
  (unless (and (integerp version) (> version 0))
    (signal 'etaf-db-schema-error
            (list (format "Schema version must be a positive integer: %S"
                          version))))
  (unless (and (proper-list-p tables) tables)
    (signal 'etaf-db-schema-error
            (list "Schema requires at least one table specification")))
  (let* ((table-specs (mapcar #'etaf-db--parse-table-spec tables))
         (table-index (make-hash-table :test #'equal))
         (sorted-migs (etaf-db--parse-migrations migrations version)))
    (dolist (tbl table-specs)
      (let* ((sname (etaf-db--table-spec-name tbl))
             (sql (etaf-db--table-spec-sql-name tbl)))
        (when (gethash (downcase sql) table-index)
          (signal 'etaf-db-schema-error
                  (list (format "Duplicate table name in schema: %s" sql))))
        (puthash (downcase sql) tbl table-index)
        (puthash sname tbl table-index)
        (puthash sql tbl table-index)))
    (let ((schema (etaf-db--schema-create
                   :name name :version version
                   :tables table-specs :table-index table-index
                   :migrations sorted-migs)))
      (puthash name schema etaf-db--schemas)
      schema)))

(defun etaf-db--resolve-schema (schema)
  "Resolve SCHEMA (nil, symbol, or `etaf-db--schema') into a schema struct."
  (cond
   ((null schema) nil)
   ((etaf-db--schema-p schema) schema)
   ((symbolp schema)
    (or (gethash schema etaf-db--schemas)
        (signal 'etaf-db-schema-error
                (list (format "Unknown etaf-db schema: %S" schema)))))
   (t
    (signal 'etaf-db-schema-error
            (list (format "Invalid etaf-db schema: %S" schema))))))

(defun etaf-db--lookup-table (db table)
  "Return `etaf-db--table-spec' for TABLE in DB's schema, or nil if schemaless."
  (when-let* ((schema (and (etaf-db--handle-p db)
                           (etaf-db--handle-schema db))))
    (or (gethash table (etaf-db--schema-table-index schema))
        (and (stringp table)
             (gethash (downcase table) (etaf-db--schema-table-index schema)))
        (signal 'etaf-db-schema-error
                (list (format "Unknown table %S in schema %S"
                              table (etaf-db--schema-name schema)))))))

;;;; DDL generation and execution

(defun etaf-db--table-column-ddl (col inline-pk-p)
  "Return SQLite column DDL fragment for COL; INLINE-PK-P adds PRIMARY KEY."
  (concat (etaf-db--identifier (etaf-db--column-sql-name col) "column")
          " " (etaf-db--sql-type (etaf-db--column-type col))
          (when inline-pk-p " PRIMARY KEY")
          (when (and (not inline-pk-p)
                     (not (etaf-db--column-nullable col)))
            " NOT NULL")
          (when (and (etaf-db--column-unique col) (not inline-pk-p))
            " UNIQUE")
          (when (etaf-db--column-default-set col)
            (concat " DEFAULT "
                    (etaf-db--format-default (etaf-db--column-default-val col))))
          (when-let* ((refs (etaf-db--column-references col)))
            (format " REFERENCES %s(%s)"
                    (etaf-db--physical-name (nth 0 refs) "referenced table")
                    (etaf-db--physical-name (nth 1 refs) "referenced column")))))

(defun etaf-db--create-table-ddl (tbl)
  "Return CREATE TABLE IF NOT EXISTS statement for table spec TBL."
  (let* ((pk (etaf-db--table-spec-primary-key tbl))
         (single-pk (and (= (length pk) 1) (car pk)))
         (parts (mapcar (lambda (col)
                          (etaf-db--table-column-ddl col (eq col single-pk)))
                        (etaf-db--table-spec-columns tbl))))
    (when (> (length pk) 1)
      (setq parts
            (append parts
                    (list (format "PRIMARY KEY (%s)"
                                  (mapconcat
                                   (lambda (c)
                                     (etaf-db--identifier
                                      (etaf-db--column-sql-name c) "column"))
                                   pk ", "))))))
    (format "CREATE TABLE IF NOT EXISTS %s (%s)"
            (etaf-db--identifier (etaf-db--table-spec-sql-name tbl) "table")
            (string-join parts ", "))))

(defun etaf-db--create-index-ddl (tbl idx)
  "Return CREATE INDEX IF NOT EXISTS statement for IDX on TBL."
  (format "CREATE %sINDEX IF NOT EXISTS %s ON %s (%s)"
          (if (etaf-db--index-spec-unique idx) "UNIQUE " "")
          (etaf-db--identifier (etaf-db--index-spec-name idx) "index")
          (etaf-db--identifier (etaf-db--table-spec-sql-name tbl) "table")
          (mapconcat
           (lambda (pair)
             (format "%s %s"
                     (etaf-db--identifier
                      (etaf-db--column-sql-name (car pair)) "column")
                     (if (eq (cdr pair) 'desc) "DESC" "ASC")))
           (etaf-db--index-spec-columns idx) ", ")))

(defun etaf-db--table-exists-p (conn sql-name)
  "Return non-nil when table or virtual table SQL-NAME exists on CONN."
  (and (sqlite-select
        conn
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?"
        (list sql-name))
       t))

(defun etaf-db--user-table-count (conn)
  "Return count of non-internal SQLite tables currently in CONN."
  (caar (sqlite-select
         conn
         "SELECT COUNT(*) FROM sqlite_master
           WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")))

(defun etaf-db--ensure-fts (conn tbl)
  "Create FTS5 virtual table and sync triggers for TBL on CONN if declared."
  (when-let* ((fts (etaf-db--table-spec-fts tbl)))
    (let* ((fts-raw (etaf-db--fts-spec-name fts))
           (fts-id (etaf-db--identifier fts-raw "FTS table"))
           (tbl-raw (etaf-db--table-spec-sql-name tbl))
           (tbl-id (etaf-db--identifier tbl-raw "table"))
           (existed (etaf-db--table-exists-p conn fts-raw))
           (col-ids (mapcar (lambda (c)
                              (etaf-db--identifier
                               (etaf-db--column-sql-name c) "column"))
                            (etaf-db--fts-spec-columns fts)))
           (cols-csv (string-join col-ids ", "))
           (new-csv (mapconcat (lambda (c) (concat "new." c)) col-ids ", "))
           (old-csv (mapconcat (lambda (c) (concat "old." c)) col-ids ", "))
           (ai-tr (etaf-db--identifier (concat fts-raw "_ai") "trigger"))
           (ad-tr (etaf-db--identifier (concat fts-raw "_ad") "trigger"))
           (au-tr (etaf-db--identifier (concat fts-raw "_au") "trigger")))
      (sqlite-execute
       conn
       (format "CREATE VIRTUAL TABLE IF NOT EXISTS %s USING fts5(%s, content='%s', content_rowid='rowid', tokenize='%s')"
               fts-id cols-csv tbl-raw (etaf-db--fts-spec-tokenize fts)))
      (sqlite-execute
       conn
       (format "CREATE TRIGGER IF NOT EXISTS %s AFTER INSERT ON %s BEGIN INSERT INTO %s(rowid, %s) VALUES (new.rowid, %s); END"
               ai-tr tbl-id fts-id cols-csv new-csv))
      (sqlite-execute
       conn
       (format "CREATE TRIGGER IF NOT EXISTS %s AFTER DELETE ON %s BEGIN INSERT INTO %s(%s, rowid, %s) VALUES ('delete', old.rowid, %s); END"
               ad-tr tbl-id fts-id fts-id cols-csv old-csv))
      (sqlite-execute
       conn
       (format "CREATE TRIGGER IF NOT EXISTS %s AFTER UPDATE ON %s BEGIN INSERT INTO %s(%s, rowid, %s) VALUES ('delete', old.rowid, %s); INSERT INTO %s(rowid, %s) VALUES (new.rowid, %s); END"
               au-tr tbl-id fts-id fts-id cols-csv old-csv fts-id cols-csv new-csv))
      (when (and (not existed)
                 (> (caar (sqlite-select conn (format "SELECT COUNT(*) FROM %s" tbl-id))) 0))
        (sqlite-execute
         conn (format "INSERT INTO %s(%s) VALUES('rebuild')" fts-id fts-id))))))

(defun etaf-db--reconcile-table-columns (conn tbl)
  "Add missing compatible columns of TBL on CONN or signal schema error."
  (let* ((tbl-id (etaf-db--identifier (etaf-db--table-spec-sql-name tbl) "table"))
         (existing (make-hash-table :test #'equal)))
    (dolist (row (sqlite-select conn (format "PRAGMA table_info(%s)" tbl-id)))
      (puthash (downcase (nth 1 row)) t existing))
    (dolist (col (etaf-db--table-spec-columns tbl))
      (let ((sql (etaf-db--column-sql-name col)))
        (unless (gethash (downcase sql) existing)
          (cond
           ((etaf-db--column-primary col)
            (signal 'etaf-db-schema-error
                    (list (format "Existing table %s lacks primary column %s"
                                  tbl-id sql))))
           ((etaf-db--column-unique col)
            (signal 'etaf-db-schema-error
                    (list (format "Existing table %s lacks UNIQUE column %s"
                                  tbl-id sql))))
           ((or (etaf-db--column-nullable col)
                (and (etaf-db--column-default-set col)
                     (not (null (etaf-db--column-default-val col)))))
            (sqlite-execute
             conn
             (format "ALTER TABLE %s ADD COLUMN %s"
                     tbl-id (etaf-db--table-column-ddl col nil))))
           (t
            (signal 'etaf-db-schema-error
                    (list (format "Existing table %s lacks non-nullable column %s"
                                  tbl-id sql))))))))))

(defun etaf-db--run-migration-action (db conn action)
  "Execute migration ACTION (function, SQL string, or SQL list) on DB/CONN."
  (cond
   ((functionp action) (funcall action db))
   ((stringp action) (sqlite-execute conn action))
   ((listp action)
    (dolist (sql action)
      (sqlite-execute conn sql)))))

(defun etaf-db--run-in-schema-tx (entry fn)
  "Execute FN inside a transaction on pool ENTRY for schema initialization."
  (let ((conn (etaf-db--pool-entry-sqlite entry))
        (finished nil))
    (condition-case err
        (sqlite-execute conn "BEGIN IMMEDIATE")
      (sqlite-error (signal 'etaf-db-error (cdr err))))
    (cl-incf (etaf-db--pool-entry-tx-depth entry))
    (unwind-protect
        (let ((value
               (condition-case body-err
                   (funcall fn conn)
                 ((error quit)
                  (let ((rb-err
                         (condition-case rb-cond
                             (progn (sqlite-execute conn "ROLLBACK") nil)
                           ((error quit) rb-cond))))
                    (setq finished t)
                    (if rb-err
                        (progn
                          (etaf-db--invalidate-entry entry)
                          (signal 'etaf-db-commit-unknown
                                  (list :failure-phase 'rollback
                                        :error body-err
                                        :rollback-error rb-err)))
                      (if (eq (car body-err) 'sqlite-error)
                          (signal 'etaf-db-error (cdr body-err))
                        (signal (car body-err) (cdr body-err)))))))))
          (condition-case commit-err
              (progn
                (sqlite-execute conn "COMMIT")
                (setq finished t)
                value)
            ((error quit)
             (setq finished t)
             (etaf-db--invalidate-entry entry)
             (signal 'etaf-db-commit-unknown
                     (list :failure-phase 'commit :error commit-err)))))
      (setf (etaf-db--pool-entry-tx-depth entry)
            (max 0 (1- (etaf-db--pool-entry-tx-depth entry))))
      (unless finished
        (let ((rb-err
               (condition-case rb-cond
                   (progn (sqlite-execute conn "ROLLBACK") nil)
                 ((error quit) rb-cond))))
          (when rb-err
            (etaf-db--invalidate-entry entry)))))))

(defun etaf-db--schema-current-p (conn schema)
  "Return non-nil when CONN already matches SCHEMA without needing writes."
  (let ((cur-ver (or (caar (sqlite-select conn "PRAGMA user_version")) 0))
        (target (etaf-db--schema-version schema)))
    (when (> cur-ver target)
      (signal 'etaf-db-schema-error
              (list (format "Database user_version %d exceeds schema version %d"
                            cur-ver target))))
    (and (= cur-ver target)
         (cl-every
          (lambda (tbl)
            (let* ((sql-name (etaf-db--table-spec-sql-name tbl))
                   (tbl-id (etaf-db--identifier sql-name "table"))
                   (fts (etaf-db--table-spec-fts tbl)))
              (and (etaf-db--table-exists-p conn sql-name)
                   (let ((existing (make-hash-table :test #'equal)))
                     (dolist (row (sqlite-select
                                   conn (format "PRAGMA table_info(%s)" tbl-id)))
                       (puthash (downcase (nth 1 row)) t existing))
                     (cl-every
                      (lambda (col)
                        (gethash (downcase (etaf-db--column-sql-name col))
                                 existing))
                      (etaf-db--table-spec-columns tbl)))
                   (cl-every
                    (lambda (idx)
                      (and (sqlite-select
                            conn
                            "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?"
                            (list (etaf-db--index-spec-name idx)))
                           t))
                    (etaf-db--table-spec-indexes tbl))
                   (or (null fts)
                       (etaf-db--table-exists-p conn (etaf-db--fts-spec-name fts))))))
          (etaf-db--schema-tables schema)))))

(defun etaf-db--apply-schema (db schema)
  "Create tables, run ordered migrations, indexes, and FTS5 for SCHEMA on DB."
  (let* ((entry (etaf-db--ensure-entry db))
         (conn (etaf-db--pool-entry-sqlite entry))
         (target (etaf-db--schema-version schema))
         (current-p (condition-case err
                        (etaf-db--schema-current-p conn schema)
                      (sqlite-error (signal 'etaf-db-error (cdr err))))))
    (unless current-p
      (etaf-db--run-in-schema-tx
       entry
       (lambda (tx-conn)
         (let* ((cur-ver (or (caar (sqlite-select tx-conn "PRAGMA user_version")) 0))
                (fresh-p (and (zerop cur-ver)
                              (zerop (etaf-db--user-table-count tx-conn)))))
           (when (> cur-ver target)
             (signal 'etaf-db-schema-error
                     (list (format "Database user_version %d exceeds schema version %d"
                                   cur-ver target))))
           (dolist (tbl (etaf-db--schema-tables schema))
             (sqlite-execute tx-conn (etaf-db--create-table-ddl tbl)))
           (when (and (not fresh-p) (< cur-ver target))
             (dolist (mig (etaf-db--schema-migrations schema))
               (when (and (> (car mig) cur-ver) (<= (car mig) target))
                 (etaf-db--run-migration-action db tx-conn (cdr mig)))))
           (dolist (tbl (etaf-db--schema-tables schema))
             (etaf-db--reconcile-table-columns tx-conn tbl)
             (dolist (idx (etaf-db--table-spec-indexes tbl))
               (sqlite-execute tx-conn (etaf-db--create-index-ddl tbl idx)))
             (etaf-db--ensure-fts tx-conn tbl))
           (when (< cur-ver target)
             (sqlite-execute tx-conn (format "PRAGMA user_version = %d" target)))))))))

;;;; Public schema open and inspection APIs

;;;###autoload
(defun etaf-db-open (file &optional schema)
  "Open or reuse a pooled WAL SQLite connection for FILE and optional SCHEMA.
FILE is a file path string or `:memory:'.  SCHEMA may be a registered schema
symbol, an `etaf-db-define-schema' descriptor, or nil."
  (let* ((resolved (etaf-db--resolve-schema schema))
         (handle (etaf-db--make-handle file resolved))
         (had-open (etaf-db-open-p handle)))
    (condition-case err
        (progn
          (etaf-db--ensure-entry handle)
          (when resolved
            (etaf-db--apply-schema handle resolved))
          handle)
      ((error quit)
       (unless had-open
         (etaf-db-close handle))
       (signal (car err) (cdr err))))))

;;;###autoload
(defun etaf-db-schema-version (db)
  "Return the integer `PRAGMA user_version' currently stored in DB."
  (etaf-db--with-conn
   db
   (lambda (conn)
     (or (caar (sqlite-select conn "PRAGMA user_version")) 0))))

;;;###autoload
(defun etaf-db-table-columns (db table)
  "Return existing physical column names of TABLE in DB, or nil if absent."
  (let ((tbl-id (etaf-db--physical-name table "table")))
    (etaf-db--with-conn
     db
     (lambda (conn)
       (mapcar (lambda (row) (nth 1 row))
               (sqlite-select conn (format "PRAGMA table_info(%s)" tbl-id)))))))

(provide 'etaf-db-schema)
;;; etaf-db-schema.el ends here
