;;; etaf-db.el --- Database backends for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.1.6
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27") (etaf-data "0.1.0"))
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; ETAF DB provides the SQLite persistence layer for ETAF applications and
;; frameworks.  It combines a persistent WAL connection pool, declarative
;; multi-table schemas with composite primary keys, secondary indexes, ordered
;; transactional `PRAGMA user_version' migrations, FTS5 full-text search with
;; automatic sync triggers, nested savepoint transactions, a parameterized
;; structured query engine, and the `etaf-data-source' adapter contract.
;;
;; Public API
;;
;; Load this package with (require 'etaf-db) after adding the repository
;; root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen. Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions. The ETAF Reference Manual contains workflows.
;;
;; Function: etaf-db-available-p ()
;;;###autoload (autoload 'etaf-db-available-p "etaf-db" nil nil)
;; Return non-nil when this Emacs build provides native SQLite support.
;;
;; Function: etaf-db-close (db-or-path)
;;;###autoload (autoload 'etaf-db-close "etaf-db" nil nil)
;; Close any pooled SQLite connection associated with DB-OR-PATH (a v2 handle,
;; a v1 database descriptor, or a file path string) and return non-nil if closed.
;;
;; Function: etaf-db-close-all ()
;;;###autoload (autoload 'etaf-db-close-all "etaf-db" nil nil)
;; Close every pooled SQLite connection (file-backed and `:memory:') and clear
;; the pool.  Return the number of connections closed.
;;
;; Function: etaf-db-column (id sql-name &key (type 'any) nullable primary)
;;;###autoload (autoload 'etaf-db-column "etaf-db" nil nil)
;; Declare a SQLite column with semantic ID and physical SQL-NAME.
;;
;; TYPE is one of `integer', `real', `text', `blob', or `any'.  NULLABLE allows
;; SQL NULL values.  PRIMARY marks the column as the table's identity; pass its
;; semantic ID as the table's PRIMARY-KEY so the source knows it.  SQL-NAME is
;; validated once and never comes from a runtime query.
;;
;; Error: etaf-db-commit-unknown
;; SQLite commit outcome is unknown
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-count (db table &key where)
;;;###autoload (autoload 'etaf-db-count "etaf-db" nil nil)
;; Return the integer count of rows in TABLE on DB matching optional WHERE AST.
;;
;; Function: etaf-db-database (file table)
;;;###autoload (autoload 'etaf-db-database "etaf-db" nil nil)
;; Describe SQLite FILE using typed TABLE metadata.
;;
;; Function: etaf-db-define-schema (name &key (version 1) tables migrations)
;;;###autoload (autoload 'etaf-db-define-schema "etaf-db" nil nil)
;; Define and register a multi-table SQLite schema named NAME with integer
;; VERSION (`PRAGMA user_version'), declarative TABLES (columns, composite
;; primary keys, secondary indexes, and `:fts' FTS5 specs), and ordered
;; MIGRATIONS run inside a transaction when upgrading existing databases.
;;
;; Function: etaf-db-delete (db table &key where)
;;;###autoload (autoload 'etaf-db-delete "etaf-db" nil nil)
;; Delete rows from TABLE on DB matching optional WHERE AST and return the
;; affected row count.
;;
;; Error: etaf-db-error
;; Invalid ETAF DB operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-exec (db sql &optional params)
;;;###autoload (autoload 'etaf-db-exec "etaf-db" nil nil)
;; Execute a parameterized SQL statement with optional PARAMS list on DB's
;; pooled connection and return the affected row count.
;;
;; Function: etaf-db-fts-rebuild (db table)
;;;###autoload (autoload 'etaf-db-fts-rebuild "etaf-db" nil nil)
;; Rebuild TABLE's declared FTS5 virtual table index from current table rows.
;;
;; Function: etaf-db-fts-search (db table query &key where columns limit offset literal snippet-column)
;;;###autoload (autoload 'etaf-db-fts-search "etaf-db" nil nil)
;; Run an FTS5 full-text search on TABLE's declared `:fts' index for QUERY,
;; ranked by `bm25'.  Returns row plists including `:_rank' and optional
;; `:_snippet' when SNIPPET-COLUMN is given.  Pass `:literal t' to quote tokens.
;;
;; Function: etaf-db-handle-file (db)
;;;###autoload (autoload 'etaf-db-handle-file "etaf-db" nil nil)
;; Return the canonical file path string or `:memory:' for v2 handle DB.
;;
;; Function: etaf-db-handle-p (object)
;;;###autoload (autoload 'etaf-db-handle-p "etaf-db" nil nil)
;; Return non-nil when OBJECT is an `etaf-db' v2 database handle.
;;
;; Function: etaf-db-initialize (database)
;;;###autoload (autoload 'etaf-db-initialize "etaf-db" nil nil)
;; Create DATABASE's table if it does not exist and return DATABASE.
;; When the table already exists, columns the descriptor has gained are added
;; in place as long as they are nullable; a missing primary or declared
;; non-nullable column signals `etaf-db-schema-error'.
;;
;; Function: etaf-db-insert (db table row)
;;;###autoload (autoload 'etaf-db-insert "etaf-db" nil nil)
;; Insert ROW (plist, alist, or hash table) into TABLE on DB and return the
;; affected row count.
;;
;; Function: etaf-db-open (file &optional schema)
;;;###autoload (autoload 'etaf-db-open "etaf-db" nil nil)
;; Open or reuse a pooled WAL SQLite connection for FILE (file path or
;; `:memory:'), configure safe PRAGMAs (`busy_timeout=5000', `journal_mode=WAL',
;; `synchronous=NORMAL', `foreign_keys=ON'), initialize/migrate optional SCHEMA,
;; and return an `etaf-db' v2 handle.
;;
;; Function: etaf-db-open-p (db-or-path)
;;;###autoload (autoload 'etaf-db-open-p "etaf-db" nil nil)
;; Return non-nil when DB-OR-PATH currently has an open pooled connection.
;;
;; Function: etaf-db-pool-size ()
;;;###autoload (autoload 'etaf-db-pool-size "etaf-db" nil nil)
;; Return the number of open SQLite connections currently held in the pool.
;;
;; Function: etaf-db-query-raw (db sql &optional params)
;;;###autoload (autoload 'etaf-db-query-raw "etaf-db" nil nil)
;; Execute a parameterized SQL query with optional PARAMS list on DB's pooled
;; connection and return raw result rows as a list of lists.
;;
;; Error: etaf-db-schema-error
;; Invalid ETAF DB schema
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-schema-version (db)
;;;###autoload (autoload 'etaf-db-schema-version "etaf-db" nil nil)
;; Return the integer `PRAGMA user_version' currently stored in DB.
;;
;; Function: etaf-db-select (db table &key where columns order-by limit offset group-by distinct)
;;;###autoload (autoload 'etaf-db-select "etaf-db" nil nil)
;; Select rows from TABLE on DB as a list of semantic plists.  Supports
;; structured `:where' AST (`=', `!=', `<', `<=', `>', `>=', `in', `between',
;; `like', `is-null', `not-null', `and', `or', `not'), `:columns', `:order-by',
;; `:limit', `:offset', `:group-by', and `:distinct'.
;;
;; Function: etaf-db-select-one (db table &key where columns order-by)
;;;###autoload (autoload 'etaf-db-select-one "etaf-db" nil nil)
;; Select the first row from TABLE on DB matching WHERE as a plist, or nil.
;;
;; Function: etaf-db-source (database)
;;;###autoload (autoload 'etaf-db-source "etaf-db" nil nil)
;; Return an `etaf-data-source' backed by v1 single-table DATABASE.
;;
;; The source accepts equality plist/alist queries and supports `insert',
;; `replace', `update', `upsert', and `delete' mutations.  `upsert' inserts a
;; row or updates the existing row with the same primary key; `replace' and
;; `update' fail when the identity is missing.  The source exposes its
;; primary key as the Data Controller `:item-key' capability.  Single
;; mutations (`:mutate') return commit-certainty outcome envelopes carrying
;; `:certainty' (`committed', `rolled-back', or `external-unknown'), the
;; mutation result (operation, affected row count, and identity when
;; applicable), `:error' on failure, and an opaque reconciliation token.
;; The source also exposes an atomic `:mutate-batch' capability: it receives a
;; list of (OPERATION PAYLOAD) pairs, applies them in one transaction, and
;; returns one result per operation; a signaled operation rolls the whole batch
;; back.  Every operation uses a short connection; controllers remain the owner
;; of reactive state and lifecycle.
;;
;; Function: etaf-db-table (id columns &optional primary-key)
;;;###autoload (autoload 'etaf-db-table "etaf-db" nil nil)
;; Declare table ID from COLUMNS and optional PRIMARY-KEY semantic ID; without
;; it the table has no identity, and the mutations that need one are rejected.
;;
;; Function: etaf-db-table-columns (db table)
;;;###autoload (autoload 'etaf-db-table-columns "etaf-db" nil nil)
;; Return the list of existing physical column names of TABLE in DB, or nil.
;;
;; Function: etaf-db-table-source (db table)
;;;###autoload (autoload 'etaf-db-table-source "etaf-db" nil nil)
;; Return an `etaf-data-source' over TABLE in v2 pooled handle DB.
;;
;; Error: etaf-db-unavailable
;; SQLite is unavailable
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-update (db table row &key where)
;;;###autoload (autoload 'etaf-db-update "etaf-db" nil nil)
;; Update declared columns from ROW in TABLE on DB matching WHERE (or ROW's
;; primary key when WHERE is nil) and return the affected row count.
;;
;; Function: etaf-db-upsert (db table row &key conflict-columns)
;;;###autoload (autoload 'etaf-db-upsert "etaf-db" nil nil)
;; Insert ROW into TABLE on DB or update existing row on primary-key conflict
;; (single or composite) or CONFLICT-COLUMNS, returning the affected row count.
;;
;; Macro: etaf-db-with-transaction (db &rest body)
;;;###autoload (autoload 'etaf-db-with-transaction "etaf-db" nil nil 'macro)
;; Execute BODY inside a SQLite transaction on DB with nested `SAVEPOINT'
;; support, committing/releasing on normal exit and rolling back on error/quit.
;;

;;; Code:

;;;###autoload
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-db")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-db.el" dir))
                                (file-exists-p (expand-file-name "etaf-db.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf-db-conn)
(require 'etaf-db-schema)
(require 'etaf-db-query)
(require 'etaf-db-store)

(provide 'etaf-db)
;;; etaf-db.el ends here
