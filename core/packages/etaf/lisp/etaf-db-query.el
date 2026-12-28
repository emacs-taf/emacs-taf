;;; etaf-db-query.el --- Transactions & structured query engine for ETAF DB -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Transactional `etaf-db-with-transaction' (with nested SAVEPOINT support),
;; structured parameterized `:where' AST compiler, CRUD operations, FTS5
;; full-text search, and parameterized raw escape hatches for `etaf-db'.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'sqlite)
(require 'etaf-db-conn)
(require 'etaf-db-schema)

;;;; Transactions with nested SAVEPOINT support

(defun etaf-db--call-in-transaction (db fn)
  "Run zero-arg FN inside a transaction or nested SAVEPOINT on DB."
  (let* ((entry (etaf-db--ensure-entry db))
         (conn (etaf-db--pool-entry-sqlite entry))
         (depth (etaf-db--pool-entry-tx-depth entry)))
    (if (zerop depth)
        (etaf-db--run-outer-tx entry conn fn)
      (etaf-db--run-savepoint entry conn fn))))

(defun etaf-db--run-outer-tx (entry conn fn)
  "Execute FN inside an outermost IMMEDIATE transaction on ENTRY/CONN."
  (condition-case err
      (sqlite-execute conn "BEGIN IMMEDIATE")
    (sqlite-error (signal 'etaf-db-error (cdr err))))
  (cl-incf (etaf-db--pool-entry-tx-depth entry))
  (let ((finished nil))
    (unwind-protect
        (let ((value
               (condition-case body-err
                   (funcall fn)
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

(defun etaf-db--run-savepoint (entry conn fn)
  "Execute FN inside a nested SQLite SAVEPOINT on ENTRY/CONN."
  (let ((sp (format "etaf_db_sp_%d"
                    (cl-incf (etaf-db--pool-entry-savepoint-seq entry))))
        (finished nil))
    (condition-case err
        (sqlite-execute conn (format "SAVEPOINT %s" sp))
      (sqlite-error (signal 'etaf-db-error (cdr err))))
    (cl-incf (etaf-db--pool-entry-tx-depth entry))
    (unwind-protect
        (let ((value
               (condition-case body-err
                   (funcall fn)
                 ((error quit)
                  (let ((rb-err
                         (condition-case rb-cond
                             (progn
                               (sqlite-execute
                                conn (format "ROLLBACK TO SAVEPOINT %s" sp))
                               (sqlite-execute
                                conn (format "RELEASE SAVEPOINT %s" sp))
                               nil)
                           ((error quit) rb-cond))))
                    (setq finished t)
                    (if rb-err
                        (signal 'etaf-db-error
                                (list "Savepoint rollback failed" body-err rb-err))
                      (if (eq (car body-err) 'sqlite-error)
                          (signal 'etaf-db-error (cdr body-err))
                        (signal (car body-err) (cdr body-err)))))))))
          (condition-case rel-err
              (progn
                (sqlite-execute conn (format "RELEASE SAVEPOINT %s" sp))
                (setq finished t)
                value)
            (sqlite-error
             (setq finished t)
             (signal 'etaf-db-error (cdr rel-err)))))
      (setf (etaf-db--pool-entry-tx-depth entry)
            (max 0 (1- (etaf-db--pool-entry-tx-depth entry))))
      (unless finished
        (condition-case rb-cond
            (progn
              (sqlite-execute conn (format "ROLLBACK TO SAVEPOINT %s" sp))
              (sqlite-execute conn (format "RELEASE SAVEPOINT %s" sp)))
          ((error quit)
           (etaf--warn-error 'db-savepoint-rollback rb-cond)))))))

;;;###autoload
(defmacro etaf-db-with-transaction (db &rest body)
  "Execute BODY in a SQLite transaction on DB with nested SAVEPOINT support.
Commits on normal exit; rolls back automatically on error, quit, or throw."
  (declare (indent 1) (debug (form body)))
  `(etaf-db--call-in-transaction ,db (lambda () ,@body)))

;;;; Column and record helpers

(defun etaf-db--col-sql (table-spec col-ref &optional alias)
  "Return validated SQL column reference for COL-REF on TABLE-SPEC.
When ALIAS is non-nil, qualify with ALIAS."
  (let ((quoted (if table-spec
                    (etaf-db--identifier
                     (etaf-db--column-sql-name
                      (etaf-db--resolve-table-col table-spec col-ref))
                     "column")
                  (etaf-db--physical-name col-ref "column"))))
    (if alias (format "%s.%s" alias quoted) quoted)))

(defun etaf-db--record-lookup (record key)
  "Return (PRESENT . VALUE) for KEY in plist, alist, or hash RECORD."
  (cond
   ((hash-table-p record)
    (let ((val (gethash key record etaf-db--missing-key)))
      (if (eq val etaf-db--missing-key) nil (cons t val))))
   ((null record) nil)
   ((and (proper-list-p record) (cl-every #'consp record))
    (when-let* ((pair (assoc key record)))
      (cons t (cdr pair))))
   ((and (proper-list-p record) (cl-evenp (length record))
         (not (consp (car record))))
    (let ((tail record) (found nil))
      (while (and (consp tail) (not found))
        (if (equal (car tail) key)
            (setq found (cons t (cadr tail)))
          (setq tail (cddr tail))))
      found))
   (t nil)))

(defun etaf-db--col-from-record (record col)
  "Find (PRESENT . VALUE) for COL in RECORD by semantic key or SQL name."
  (or (etaf-db--record-lookup record (etaf-db--column-id col))
      (let ((sql (etaf-db--column-sql-name col)))
        (or (etaf-db--record-lookup record (intern (concat ":" sql)))
            (etaf-db--record-lookup record (intern sql))
            (etaf-db--record-lookup record sql)))))

(defun etaf-db--extract-row-pairs (table-spec row)
  "Return list of (COLUMN-SQL . VALUE) pairs from ROW using TABLE-SPEC."
  (if table-spec
      (let (pairs)
        (dolist (col (etaf-db--table-spec-columns table-spec) (nreverse pairs))
          (when-let* ((found (etaf-db--col-from-record row col)))
            (push (cons col (cdr found)) pairs))))
    (cond
     ((hash-table-p row)
      (let (pairs)
        (maphash (lambda (k v)
                   (push (cons (etaf-db--raw-name k "column") v) pairs))
                 row)
        (nreverse pairs)))
     ((and (proper-list-p row) (keywordp (car row)))
      (cl-loop for (k v) on row by #'cddr
               collect (cons (etaf-db--raw-name k "column") v)))
     ((listp row)
      (cl-loop for (k . v) in row
               collect (cons (etaf-db--raw-name k "column") v)))
     (t
      (signal 'etaf-db-error (list "Row must be a plist, alist, or hash table"))))))

(defun etaf-db--pair-sql-name (pair)
  "Return quoted SQL column identifier for PAIR from `etaf-db--extract-row-pairs'."
  (let ((key (car pair)))
    (etaf-db--identifier
     (if (etaf-db--column-p key) (etaf-db--column-sql-name key) key)
     "column")))

;;;; Structured :where AST compiler

(defun etaf-db--compile-cmp (op table-spec alias args)
  "Compile binary comparison OP with ARGS against TABLE-SPEC and ALIAS."
  (unless (= (length args) 2)
    (signal 'etaf-db-error
            (list (format "Operator %S expects 2 arguments: %S" op args))))
  (let ((col (etaf-db--col-sql table-spec (nth 0 args) alias))
        (val (nth 1 args)))
    (cond
     ((and (eq op '=) (null val)) (cons (format "(%s IS NULL)" col) nil))
     ((and (eq op '!=) (null val)) (cons (format "(%s IS NOT NULL)" col) nil))
     (t (cons (format "(%s %s ?)" col (symbol-name op)) (list val))))))

(defun etaf-db--compile-in (table-spec alias args)
  "Compile `(in COL LIST)' AST clause."
  (unless (and (= (length args) 2) (proper-list-p (nth 1 args)))
    (signal 'etaf-db-error
            (list (format "Operator `in' expects (in COL LIST): %S" args))))
  (let ((col (etaf-db--col-sql table-spec (nth 0 args) alias))
        (vals (nth 1 args)))
    (if (null vals)
        (cons "(0 = 1)" nil)
      (cons (format "(%s IN (%s))" col
                    (string-join (make-list (length vals) "?") ", "))
            (copy-sequence vals)))))

(defun etaf-db--compile-between (table-spec alias args)
  "Compile `(between COL LO HI)' AST clause."
  (unless (= (length args) 3)
    (signal 'etaf-db-error
            (list (format "Operator `between' expects 3 args: %S" args))))
  (let ((col (etaf-db--col-sql table-spec (nth 0 args) alias)))
    (cons (format "(%s BETWEEN ? AND ?)" col)
          (list (nth 1 args) (nth 2 args)))))

(defun etaf-db--compile-like (table-spec alias args)
  "Compile `(like COL PATTERN [ESCAPE])' AST clause."
  (unless (memq (length args) '(2 3))
    (signal 'etaf-db-error
            (list (format "Operator `like' expects 2 or 3 args: %S" args))))
  (let ((col (etaf-db--col-sql table-spec (nth 0 args) alias)))
    (if (= (length args) 3)
        (cons (format "(%s LIKE ? ESCAPE ?)" col)
              (list (nth 1 args) (nth 2 args)))
      (cons (format "(%s LIKE ?)" col) (list (nth 1 args))))))

(defun etaf-db--compile-logic (op table-spec alias args)
  "Compile `and' / `or' logical AST combinator OP over ARGS."
  (let ((clauses (delq nil args)))
    (cond
     ((null clauses)
      (cons (if (eq op 'and) "(1 = 1)" "(0 = 1)") nil))
     ((= (length clauses) 1)
      (etaf-db--compile-where-node table-spec alias (car clauses)))
     (t
      (let (sqls params)
        (dolist (sub clauses)
          (let ((compiled (etaf-db--compile-where-node table-spec alias sub)))
            (push (car compiled) sqls)
            (setq params (nconc params (copy-sequence (cdr compiled))))))
        (cons (format "(%s)"
                      (string-join (nreverse sqls)
                                   (if (eq op 'and) " AND " " OR ")))
              params))))))

(defun etaf-db--compile-where-node (table-spec alias expr)
  "Compile structured WHERE AST node EXPR into (SQL . PARAMS)."
  (unless (consp expr)
    (signal 'etaf-db-error
            (list (format "WHERE clause must be a structured AST list: %S"
                          expr))))
  (let ((op (car expr))
        (args (cdr expr)))
    (pcase op
      ((or '= '!= '< '<= '> '>=)
       (etaf-db--compile-cmp op table-spec alias args))
      ('in (etaf-db--compile-in table-spec alias args))
      ('between (etaf-db--compile-between table-spec alias args))
      ('like (etaf-db--compile-like table-spec alias args))
      ('is-null
       (unless (= (length args) 1)
         (signal 'etaf-db-error (list "Operator `is-null' expects 1 arg")))
       (cons (format "(%s IS NULL)"
                     (etaf-db--col-sql table-spec (car args) alias))
             nil))
      ('not-null
       (unless (= (length args) 1)
         (signal 'etaf-db-error (list "Operator `not-null' expects 1 arg")))
       (cons (format "(%s IS NOT NULL)"
                     (etaf-db--col-sql table-spec (car args) alias))
             nil))
      ((or 'and 'or) (etaf-db--compile-logic op table-spec alias args))
      ('not
       (unless (= (length args) 1)
         (signal 'etaf-db-error (list "Operator `not' expects 1 arg")))
       (let ((inner (etaf-db--compile-where-node table-spec alias (car args))))
         (cons (format "(NOT %s)" (car inner)) (cdr inner))))
      (_
       (signal 'etaf-db-error
               (list (format "Unsupported WHERE operator: %S" op)))))))

(defun etaf-db--compile-where (table-spec where &optional alias)
  "Compile optional WHERE AST into (SQL-CLAUSE . PARAMS)."
  (if (null where)
      (cons "" nil)
    (let ((compiled (etaf-db--compile-where-node table-spec alias where)))
      (cons (concat " WHERE " (car compiled)) (cdr compiled)))))

;;;; Clause builders for SELECT

(defun etaf-db--compile-order-by (table-spec order-by &optional alias)
  "Compile ORDER-BY list `((COL . asc|desc) ...)' into SQL fragment."
  (if (null order-by)
      ""
    (unless (proper-list-p order-by)
      (signal 'etaf-db-error (list "Invalid :order-by clause" order-by)))
    (concat
     " ORDER BY "
     (mapconcat
      (lambda (spec)
        (let* ((col-ref (if (consp spec) (car spec) spec))
               (dir (if (consp spec) (cdr spec) 'asc)))
          (unless (memq dir '(asc desc :asc :desc))
            (signal 'etaf-db-error
                    (list (format "Invalid :order-by direction: %S" dir))))
          (format "%s %s"
                  (etaf-db--col-sql table-spec col-ref alias)
                  (if (memq dir '(desc :desc)) "DESC" "ASC"))))
      order-by ", "))))

(defun etaf-db--compile-group-by (table-spec group-by &optional alias)
  "Compile GROUP-BY column or list of columns into SQL fragment."
  (if (null group-by)
      ""
    (let ((cols (if (listp group-by) group-by (list group-by))))
      (concat " GROUP BY "
              (mapconcat (lambda (c) (etaf-db--col-sql table-spec c alias))
                         cols ", ")))))

(defun etaf-db--compile-limit-offset (limit offset)
  "Compile integer LIMIT and OFFSET into (SQL-FRAGMENT . PARAMS)."
  (when (and limit (not (and (integerp limit) (>= limit 0))))
    (signal 'etaf-db-error (list (format "Invalid :limit: %S" limit))))
  (when (and offset (not (and (integerp offset) (>= offset 0))))
    (signal 'etaf-db-error (list (format "Invalid :offset: %S" offset))))
  (cond
   ((and limit offset) (cons " LIMIT ? OFFSET ?" (list limit offset)))
   (limit (cons " LIMIT ?" (list limit)))
   (offset (cons " LIMIT -1 OFFSET ?" (list offset)))
   (t (cons "" nil))))

(defun etaf-db--zip-row (keys row)
  "Build a plist zipping semantic KEYS with positional values in ROW."
  (let (out)
    (cl-loop for k in keys
             for v in row
             do (push k out) (push v out))
    (nreverse out)))

(defun etaf-db--select-columns (table-spec columns &optional alias)
  "Return (SQL-LIST . SEMANTIC-KEYS) for SELECT projection."
  (cond
   (columns
    (unless (and (proper-list-p columns) columns)
      (signal 'etaf-db-error (list "Invalid :columns list" columns)))
    (let (sqls keys)
      (dolist (c columns)
        (if table-spec
            (let ((col (etaf-db--resolve-table-col table-spec c)))
              (push (etaf-db--col-sql table-spec c alias) sqls)
              (push (etaf-db--column-id col) keys))
          (push (etaf-db--col-sql nil c alias) sqls)
          (push (etaf-db--semantic-key c) keys)))
      (cons (string-join (nreverse sqls) ", ") (nreverse keys))))
   (table-spec
    (let ((cols (etaf-db--table-spec-columns table-spec)))
      (cons (mapconcat
             (lambda (col)
               (let ((q (etaf-db--identifier
                         (etaf-db--column-sql-name col) "column")))
                 (if alias (format "%s.%s" alias q) q)))
             cols ", ")
            (mapcar #'etaf-db--column-id cols))))
   (t
    (cons (if alias (format "%s.*" alias) "*") nil))))

;;;; Public CRUD and query APIs

;;;###autoload
(defun etaf-db-insert (db table row)
  "Insert ROW (plist, alist, or hash table) into TABLE on DB.
Return the affected row count."
  (let* ((tspec (etaf-db--lookup-table db table))
         (tbl-id (etaf-db--physical-name
                  (if tspec (etaf-db--table-spec-sql-name tspec) table)
                  "table"))
         (pairs (etaf-db--extract-row-pairs tspec row)))
    (unless pairs
      (signal 'etaf-db-error (list "Insert row has no declared columns")))
    (let ((sql (format "INSERT INTO %s (%s) VALUES (%s)"
                       tbl-id
                       (mapconcat #'etaf-db--pair-sql-name pairs ", ")
                       (string-join (make-list (length pairs) "?") ", ")))
          (vals (mapcar #'cdr pairs)))
      (etaf-db--with-conn db (lambda (conn) (sqlite-execute conn sql vals))))))

;;;###autoload
(cl-defun etaf-db-upsert (db table row &key conflict-columns)
  "Insert ROW into TABLE on DB or update existing row on primary-key conflict.
Supports both single and composite primary keys.  Optional CONFLICT-COLUMNS
overrides the conflict target.  Return the affected row count."
  (let* ((tspec (etaf-db--lookup-table db table))
         (tbl-id (etaf-db--physical-name
                  (if tspec (etaf-db--table-spec-sql-name tspec) table)
                  "table"))
         (pairs (etaf-db--extract-row-pairs tspec row))
         (conflict-cols
          (cond
           (conflict-columns
            (mapcar (lambda (c) (etaf-db--col-sql tspec c)) conflict-columns))
           ((and tspec (etaf-db--table-spec-primary-key tspec))
            (mapcar (lambda (c)
                      (etaf-db--identifier (etaf-db--column-sql-name c) "column"))
                    (etaf-db--table-spec-primary-key tspec)))
           (t
            (signal 'etaf-db-schema-error
                    (list "Upsert requires a primary key or :conflict-columns"))))))
    (unless pairs
      (signal 'etaf-db-error (list "Upsert row has no declared columns")))
    (let* ((update-pairs
            (cl-remove-if
             (lambda (p) (member (etaf-db--pair-sql-name p) conflict-cols))
             pairs))
           (conflict-action
            (if update-pairs
                (concat "DO UPDATE SET "
                        (mapconcat
                         (lambda (p)
                           (let ((col (etaf-db--pair-sql-name p)))
                             (format "%s = excluded.%s" col col)))
                         update-pairs ", "))
              "DO NOTHING"))
           (sql (format "INSERT INTO %s (%s) VALUES (%s) ON CONFLICT (%s) %s"
                        tbl-id
                        (mapconcat #'etaf-db--pair-sql-name pairs ", ")
                        (string-join (make-list (length pairs) "?") ", ")
                        (string-join conflict-cols ", ")
                        conflict-action))
           (vals (mapcar #'cdr pairs)))
      (etaf-db--with-conn db (lambda (conn) (sqlite-execute conn sql vals))))))

;;;###autoload
(cl-defun etaf-db-update (db table row &key where)
  "Update declared columns from ROW in TABLE on DB matching WHERE.
When WHERE is nil, builds a primary-key predicate from ROW.
Return the affected row count."
  (let* ((tspec (etaf-db--lookup-table db table))
         (tbl-id (etaf-db--physical-name
                  (if tspec (etaf-db--table-spec-sql-name tspec) table)
                  "table"))
         (pairs (etaf-db--extract-row-pairs tspec row))
         (pk-cols (and tspec (etaf-db--table-spec-primary-key tspec)))
         (effective-where where)
         (set-pairs pairs))
    (unless effective-where
      (unless pk-cols
        (signal 'etaf-db-error
                (list "Update requires :where or a table primary key")))
      (let (clauses pk-sqls)
        (dolist (pk pk-cols)
          (let ((found (etaf-db--col-from-record row pk)))
            (unless (and found (cdr found))
              (signal 'etaf-db-error
                      (list (format "Update row lacks primary key %S"
                                    (etaf-db--column-id pk)))))
            (push (list '= (etaf-db--column-id pk) (cdr found)) clauses)
            (push (etaf-db--identifier (etaf-db--column-sql-name pk) "column")
                  pk-sqls)))
        (setq effective-where (cons 'and (nreverse clauses))
              set-pairs (cl-remove-if
                         (lambda (p) (member (etaf-db--pair-sql-name p) pk-sqls))
                         pairs))))
    (unless set-pairs
      (signal 'etaf-db-error (list "Update row has no writable columns")))
    (let* ((compiled (etaf-db--compile-where tspec effective-where))
           (sql (format "UPDATE %s SET %s%s"
                        tbl-id
                        (mapconcat (lambda (p)
                                     (format "%s = ?" (etaf-db--pair-sql-name p)))
                                   set-pairs ", ")
                        (car compiled)))
           (vals (append (mapcar #'cdr set-pairs) (cdr compiled))))
      (etaf-db--with-conn db (lambda (conn) (sqlite-execute conn sql vals))))))

;;;###autoload
(cl-defun etaf-db-delete (db table &key where)
  "Delete rows from TABLE on DB matching optional WHERE AST.
Return the affected row count."
  (let* ((tspec (etaf-db--lookup-table db table))
         (tbl-id (etaf-db--physical-name
                  (if tspec (etaf-db--table-spec-sql-name tspec) table)
                  "table"))
         (compiled (etaf-db--compile-where tspec where))
         (sql (format "DELETE FROM %s%s" tbl-id (car compiled))))
    (etaf-db--with-conn
     db (lambda (conn) (sqlite-execute conn sql (cdr compiled))))))

;;;###autoload
(cl-defun etaf-db-select
    (db table &key where columns order-by limit offset group-by distinct)
  "Select rows from TABLE on DB as a list of semantic plists.
Supports structured `:where' AST, `:columns', `:order-by', `:limit',
`:offset', `:group-by', and `:distinct'."
  (let* ((tspec (etaf-db--lookup-table db table))
         (tbl-id (etaf-db--physical-name
                  (if tspec (etaf-db--table-spec-sql-name tspec) table)
                  "table"))
         (proj (etaf-db--select-columns tspec columns))
         (w (etaf-db--compile-where tspec where))
         (gb (etaf-db--compile-group-by tspec group-by))
         (ob (etaf-db--compile-order-by tspec order-by))
         (lo (etaf-db--compile-limit-offset limit offset))
         (sql (format "SELECT %s%s FROM %s%s%s%s%s"
                      (if distinct "DISTINCT " "")
                      (car proj) tbl-id (car w) gb ob (car lo)))
         (params (append (cdr w) (cdr lo))))
    (etaf-db--with-conn
     db
     (lambda (conn)
       (if (cdr proj)
           (mapcar (lambda (row) (etaf-db--zip-row (cdr proj) row))
                   (sqlite-select conn sql params))
         (let* ((full (sqlite-select conn sql params 'full))
                (keys (mapcar #'etaf-db--semantic-key (car full))))
           (mapcar (lambda (row) (etaf-db--zip-row keys row))
                   (cdr full))))))))

;;;###autoload
(cl-defun etaf-db-select-one (db table &key where columns order-by)
  "Select the first row from TABLE on DB matching WHERE as a plist, or nil."
  (car (etaf-db-select db table :where where :columns columns
                       :order-by order-by :limit 1)))

;;;###autoload
(cl-defun etaf-db-count (db table &key where)
  "Return the integer count of rows in TABLE on DB matching optional WHERE."
  (let* ((tspec (etaf-db--lookup-table db table))
         (tbl-id (etaf-db--physical-name
                  (if tspec (etaf-db--table-spec-sql-name tspec) table)
                  "table"))
         (w (etaf-db--compile-where tspec where))
         (sql (format "SELECT COUNT(*) FROM %s%s" tbl-id (car w))))
    (etaf-db--with-conn
     db
     (lambda (conn)
       (or (caar (sqlite-select conn sql (cdr w))) 0)))))

;;;; FTS5 full-text search

(defun etaf-db--fts-quote-literal (text)
  "Convert plain TEXT into a safe FTS5 quoted-token MATCH query string."
  (let* ((tokens (split-string (string-trim (or text "")) "[ \t\r\n]+" t)))
    (mapconcat
     (lambda (tok)
       (format "\"%s\"" (replace-regexp-in-string "\"" "\"\"" tok t t)))
     tokens " ")))

(defun etaf-db--require-fts (db table)
  "Return (TABLE-SPEC . FTS-SPEC) for TABLE on DB or signal schema error."
  (let* ((tspec (etaf-db--lookup-table db table))
         (fts (and tspec (etaf-db--table-spec-fts tspec))))
    (unless fts
      (signal 'etaf-db-schema-error
              (list (format "Table %S has no declared :fts index" table))))
    (cons tspec fts)))

;;;###autoload
(cl-defun etaf-db-fts-search
    (db table query &key where columns limit offset literal snippet-column)
  "Run an FTS5 search on TABLE's `:fts' index for QUERY, ranked by `bm25'.
Return row plists including `:_rank' and, when SNIPPET-COLUMN is given,
`:_snippet'.  With LITERAL non-nil, quote tokens to avoid FTS5 syntax errors."
  (let* ((pair (etaf-db--require-fts db table))
         (tspec (car pair))
         (fts (cdr pair))
         (trimmed (string-trim (or query ""))))
    (when (not (string-empty-p trimmed))
      (let* ((match-str (if literal
                            (etaf-db--fts-quote-literal trimmed)
                          trimmed))
             (fts-id (etaf-db--identifier (etaf-db--fts-spec-name fts) "FTS"))
             (tbl-id (etaf-db--identifier
                      (etaf-db--table-spec-sql-name tspec) "table"))
             (proj (etaf-db--select-columns tspec columns "t"))
             (snip-idx (when snippet-column
                         (let* ((scol (etaf-db--resolve-table-col
                                       tspec snippet-column))
                                (pos (cl-position
                                      scol (etaf-db--fts-spec-columns fts)
                                      :test #'eq)))
                           (unless pos
                             (signal 'etaf-db-schema-error
                                     (list (format "Column %S is not in FTS %s"
                                                   snippet-column
                                                   (etaf-db--fts-spec-name fts)))))
                           pos)))
             (w-node (when where (etaf-db--compile-where-node tspec "t" where)))
             (lo (etaf-db--compile-limit-offset limit offset))
             (extra-sel (concat (format ", bm25(%s)" fts-id)
                                (when snip-idx
                                  (format ", snippet(%s, %d, '[', ']', '...', 16)"
                                          fts-id snip-idx))))
             (keys (append (cdr proj)
                           (list :_rank)
                           (when snip-idx (list :_snippet))))
             (sql (format "SELECT %s%s FROM %s JOIN %s AS t ON t.rowid = %s.rowid WHERE %s MATCH ?%s ORDER BY bm25(%s) ASC%s"
                          (car proj) extra-sel fts-id tbl-id fts-id fts-id
                          (if w-node (concat " AND " (car w-node)) "")
                          fts-id (car lo)))
             (params (append (list match-str) (cdr w-node) (cdr lo))))
        (etaf-db--with-conn
         db
         (lambda (conn)
           (mapcar (lambda (row) (etaf-db--zip-row keys row))
                   (sqlite-select conn sql params))))))))

;;;###autoload
(defun etaf-db-fts-rebuild (db table)
  "Rebuild TABLE's declared FTS5 virtual table index from current table rows."
  (let* ((pair (etaf-db--require-fts db table))
         (fts-id (etaf-db--identifier
                  (etaf-db--fts-spec-name (cdr pair)) "FTS")))
    (etaf-db--with-conn
     db
     (lambda (conn)
       (sqlite-execute conn
                       (format "INSERT INTO %s(%s) VALUES('rebuild')"
                               fts-id fts-id))))
    t))

;;;; Raw parameterized escape hatches

;;;###autoload
(defun etaf-db-exec (db sql &optional params)
  "Execute parameterized SQL statement with optional PARAMS on DB.
Return the affected row count."
  (unless (stringp sql)
    (signal 'etaf-db-error (list "SQL statement must be a string")))
  (etaf-db--with-conn
   db (lambda (conn) (sqlite-execute conn sql params))))

;;;###autoload
(defun etaf-db-query-raw (db sql &optional params)
  "Execute parameterized SQL query with optional PARAMS on DB.
Return raw result rows as a list of lists."
  (unless (stringp sql)
    (signal 'etaf-db-error (list "SQL query must be a string")))
  (etaf-db--with-conn
   db (lambda (conn) (sqlite-select conn sql params))))

(provide 'etaf-db-query)
;;; etaf-db-query.el ends here
