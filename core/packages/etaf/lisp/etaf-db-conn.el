;;; etaf-db-conn.el --- Persistent SQLite connection pool for ETAF DB -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Error conditions, SQL identifier validation, and persistent WAL connection
;; pooling for `etaf-db'.  File-backed connections are pooled by canonical
;; expanded path; `:memory:' handles are isolated per open call and tracked
;; in the pool so `etaf-db-close-all' releases every handle cleanly.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'sqlite)
(require 'etaf-reactive)

(define-error 'etaf-db-error "Invalid ETAF DB operation")
(define-error 'etaf-db-schema-error "Invalid ETAF DB schema"
  'etaf-db-error)
(define-error 'etaf-db-unavailable "SQLite is unavailable"
  'etaf-db-error)
(define-error 'etaf-db-commit-unknown
  "SQLite commit outcome is unknown"
  'etaf-db-error)

(defconst etaf-db--default-busy-timeout 5000
  "Default SQLite busy timeout in milliseconds.")

(defconst etaf-db--missing-key (make-symbol "etaf-db--missing")
  "Unique sentinel distinguishing absent keys from nil values.")

;;;; Shared descriptor structs

(cl-defstruct (etaf-db--database
               (:constructor etaf-db--database-create))
  file table)

(cl-defstruct (etaf-db--pool-entry
               (:constructor etaf-db--pool-entry-create))
  key file sqlite open inode (tx-depth 0) (savepoint-seq 0))

(cl-defstruct (etaf-db--handle
               (:constructor etaf-db--handle-create))
  key file schema memory-p (opened nil))

;;;; Identifier validation

(defun etaf-db--identifier-p (value)
  "Return non-nil when VALUE is a safe unquoted SQL identifier."
  (and (stringp value)
       (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*\\'" value)))

(defun etaf-db--identifier (value kind)
  "Return quoted SQL identifier VALUE for KIND or signal an error."
  (unless (etaf-db--identifier-p value)
    (signal 'etaf-db-schema-error
            (list (format "Unsafe SQLite %s identifier: %S" kind value))))
  (format "\"%s\"" value))

(defun etaf-db--raw-name (value kind)
  "Convert string or symbol VALUE of KIND to an unquoted identifier string."
  (let ((name (cond
               ((stringp value) value)
               ((keywordp value) (substring (symbol-name value) 1))
               ((and (symbolp value) value) (symbol-name value))
               (t (signal 'etaf-db-schema-error
                          (list (format "SQLite %s must be a symbol or string: %S"
                                        kind value)))))))
    (unless (etaf-db--identifier-p name)
      (signal 'etaf-db-schema-error
              (list (format "Unsafe SQLite %s identifier: %S" kind value))))
    name))

(defun etaf-db--physical-name (value kind)
  "Return the quoted SQL identifier for VALUE of KIND."
  (format "\"%s\"" (etaf-db--raw-name value kind)))

(defun etaf-db--scalar-id-p (value)
  "Return non-nil when VALUE can identify a schema field."
  (and value (or (symbolp value) (stringp value) (integerp value))))

;;;; SQLite availability

;;;###autoload
(defun etaf-db-available-p ()
  "Return non-nil when this Emacs build provides native SQLite support."
  (and (fboundp 'sqlite-available-p)
       (sqlite-available-p)
       t))

(defun etaf-db--require-available ()
  "Signal `etaf-db-unavailable' when the running Emacs lacks SQLite."
  (unless (etaf-db-available-p)
    (signal 'etaf-db-unavailable nil)))

;;;; Connection pool state

(defvar etaf-db--pool (make-hash-table :test #'equal)
  "Pool mapping canonical file path or memory key to `etaf-db--pool-entry'.")

(defvar etaf-db--memory-seq 0
  "Monotonic counter generating isolated keys for `:memory:' databases.")

(defvar etaf-db--kill-hook-installed nil
  "Non-nil once `etaf-db-close-all' has been attached to `kill-emacs-hook'.")

(defun etaf-db--normalize-file (file)
  "Validate FILE and return `:memory:' or a canonical expanded file path."
  (cond
   ((or (eq file :memory:)
        (and (stringp file) (string= file ":memory:")))
    :memory:)
   ((and (stringp file) (not (string-empty-p file)))
    (expand-file-name file))
   (t
    (signal 'etaf-db-schema-error
            (list (format "SQLite file must be nonempty or :memory:: %S" file))))))

(defun etaf-db--file-inode (file)
  "Return (DEV . INO) for existing FILE, or nil."
  (when (and (stringp file) (file-exists-p file))
    (when-let* ((attrs (file-attributes file 'integer)))
      (cons (file-attribute-device-number attrs)
            (file-attribute-inode-number attrs)))))

(defun etaf-db--apply-pragmas (connection)
  "Apply safe WAL, synchronous, busy timeout, and FK pragmas on CONNECTION."
  (sqlite-execute connection
                  (format "PRAGMA busy_timeout = %d"
                          etaf-db--default-busy-timeout))
  (sqlite-select connection "PRAGMA journal_mode = WAL")
  (sqlite-execute connection "PRAGMA synchronous = NORMAL")
  (sqlite-execute connection "PRAGMA foreign_keys = ON"))

(defun etaf-db--open-raw (file)
  "Open a fresh SQLite connection for FILE and configure safe PRAGMAs."
  (etaf-db--require-available)
  (when (stringp file)
    (when-let* ((dir (file-name-directory file)))
      (unless (file-directory-p dir)
        (make-directory dir t))))
  (let ((conn (condition-case err
                  (if (eq file :memory:) (sqlite-open) (sqlite-open file))
                (sqlite-error (signal 'etaf-db-error (cdr err))))))
    (condition-case err
        (progn
          (etaf-db--apply-pragmas conn)
          conn)
      ((error quit)
       (condition-case _close-err
           (sqlite-close conn)
         (sqlite-error nil))
       (if (eq (car err) 'sqlite-error)
           (signal 'etaf-db-error (cdr err))
         (signal (car err) (cdr err)))))))

(defun etaf-db--close-entry (entry)
  "Close SQLite handle in pool ENTRY if open and reset its state."
  (let ((was-open (and entry (etaf-db--pool-entry-open entry))))
    (when was-open
      (let ((raw (etaf-db--pool-entry-sqlite entry)))
        (setf (etaf-db--pool-entry-open entry) nil
              (etaf-db--pool-entry-sqlite entry) nil
              (etaf-db--pool-entry-inode entry) nil
              (etaf-db--pool-entry-tx-depth entry) 0)
        (when (sqlitep raw)
          (condition-case _err
              (sqlite-close raw)
            (sqlite-error nil)))))
    (and was-open t)))

(defun etaf-db--invalidate-entry (entry)
  "Close SQLite handle in pool ENTRY and remove it from `etaf-db--pool'."
  (when entry
    (let ((key (etaf-db--pool-entry-key entry)))
      (etaf-db--close-entry entry)
      (when key
        (remhash key etaf-db--pool)))))

(defun etaf-db--resolve-key (db-or-path)
  "Resolve pool key for DB-OR-PATH (handle, v1 database, or file path)."
  (cond
   ((etaf-db--handle-p db-or-path)
    (etaf-db--handle-key db-or-path))
   ((etaf-db--database-p db-or-path)
    (etaf-db--database-file db-or-path))
   ((eq db-or-path :memory:)
    nil)
   ((and (stringp db-or-path) (not (string-empty-p db-or-path)))
    (if (string= db-or-path ":memory:")
        nil
      (expand-file-name db-or-path)))
   (t
    (signal 'wrong-type-argument
            (list 'etaf-db-handle-or-path-p db-or-path)))))

(defun etaf-db--resolve-file (db-or-path)
  "Resolve canonical file path or `:memory:' for DB-OR-PATH."
  (cond
   ((etaf-db--handle-p db-or-path)
    (etaf-db--handle-file db-or-path))
   ((etaf-db--database-p db-or-path)
    (etaf-db--database-file db-or-path))
   (t
    (etaf-db--normalize-file db-or-path))))

(defun etaf-db--entry-stale-p (entry)
  "Return non-nil when file-backed ENTRY points to a deleted or replaced file."
  (let ((file (etaf-db--pool-entry-file entry))
        (saved-inode (etaf-db--pool-entry-inode entry)))
    (and (stringp file)
         saved-inode
         (zerop (etaf-db--pool-entry-tx-depth entry))
         (not (equal saved-inode (etaf-db--file-inode file))))))

(defun etaf-db--ensure-entry (db)
  "Return an open `etaf-db--pool-entry' for DB, reopening if closed or stale."
  (let* ((key (etaf-db--resolve-key db))
         (file (etaf-db--resolve-file db))
         (entry (and key (gethash key etaf-db--pool))))
    (when (and entry (etaf-db--pool-entry-open entry)
               (etaf-db--entry-stale-p entry))
      (etaf-db--close-entry entry))
    (unless (and entry (etaf-db--pool-entry-open entry))
      (when (and (etaf-db--handle-p db)
                 (etaf-db--handle-memory-p db)
                 (etaf-db--handle-opened db))
        (signal 'etaf-db-error
                (list "Cannot use closed :memory: SQLite database handle")))
      (let* ((raw (etaf-db--open-raw file))
             (inode (etaf-db--file-inode file)))
        (unless etaf-db--kill-hook-installed
          (setq etaf-db--kill-hook-installed t)
          (add-hook 'kill-emacs-hook #'etaf-db-close-all))
        (if entry
            (setf (etaf-db--pool-entry-sqlite entry) raw
                  (etaf-db--pool-entry-open entry) t
                  (etaf-db--pool-entry-inode entry) inode
                  (etaf-db--pool-entry-tx-depth entry) 0)
          (setq entry (etaf-db--pool-entry-create
                       :key key
                       :file file
                       :sqlite raw
                       :open t
                       :inode inode))
          (when key
            (puthash key entry etaf-db--pool)))
        (when (etaf-db--handle-p db)
          (setf (etaf-db--handle-opened db) t))))
    (when (and (stringp file) (null (etaf-db--pool-entry-inode entry)))
      (setf (etaf-db--pool-entry-inode entry) (etaf-db--file-inode file)))
    entry))

(defun etaf-db--closed-error-p (err)
  "Return non-nil when SQLite error ERR indicates a closed connection."
  (and (eq (car-safe err) 'sqlite-error)
       (stringp (cadr err))
       (string-match-p "closed" (cadr err))))

(defun etaf-db--with-conn (db fn)
  "Call FN with DB's live SQLite connection, auto-reopening if externally closed."
  (let* ((entry (etaf-db--ensure-entry db))
         (conn (etaf-db--pool-entry-sqlite entry)))
    (condition-case err
        (funcall fn conn)
      (sqlite-error
       (if (and (etaf-db--closed-error-p err)
                (zerop (etaf-db--pool-entry-tx-depth entry)))
           (progn
             (setf (etaf-db--pool-entry-open entry) nil
                   (etaf-db--pool-entry-sqlite entry) nil)
             (let ((reopened (etaf-db--ensure-entry db)))
               (condition-case err2
                   (funcall fn (etaf-db--pool-entry-sqlite reopened))
                 (sqlite-error (signal 'etaf-db-error (cdr err2))))))
         (signal 'etaf-db-error (cdr err)))))))

;;;; Public handle inspection and pool lifecycle APIs

;;;###autoload
(defun etaf-db-handle-p (object)
  "Return non-nil when OBJECT is an `etaf-db' v2 database handle."
  (etaf-db--handle-p object))

;;;###autoload
(defun etaf-db-handle-file (db)
  "Return the canonical file path string or `:memory:' for v2 handle DB."
  (unless (etaf-db--handle-p db)
    (signal 'wrong-type-argument (list 'etaf-db-handle-p db)))
  (etaf-db--handle-file db))

;;;###autoload
(defun etaf-db-open-p (db-or-path)
  "Return non-nil when DB-OR-PATH currently has an open pooled connection."
  (let* ((key (etaf-db--resolve-key db-or-path))
         (entry (and key (gethash key etaf-db--pool))))
    (and entry (etaf-db--pool-entry-open entry) t)))

;;;###autoload
(defun etaf-db-pool-size ()
  "Return the number of open SQLite connections currently held in the pool."
  (let ((count 0))
    (maphash (lambda (_k entry)
               (when (etaf-db--pool-entry-open entry)
                 (cl-incf count)))
             etaf-db--pool)
    count))

;;;###autoload
(defun etaf-db-close (db-or-path)
  "Close any pooled SQLite connection associated with DB-OR-PATH.
DB-OR-PATH may be a v2 handle, a v1 database descriptor, or a file path.
Return non-nil if an open connection was closed."
  (when db-or-path
    (let* ((key (etaf-db--resolve-key db-or-path))
           (entry (and key (gethash key etaf-db--pool)))
           (closed (etaf-db--close-entry entry)))
      (when key
        (remhash key etaf-db--pool))
      closed)))

;;;###autoload
(defun etaf-db-close-all ()
  "Close every pooled SQLite connection and clear the pool.
Return the number of open connections that were closed."
  (let ((count 0)
        (entries nil))
    (maphash (lambda (_k entry) (push entry entries)) etaf-db--pool)
    (clrhash etaf-db--pool)
    (dolist (entry entries count)
      (when (etaf-db--close-entry entry)
        (cl-incf count)))))

(defun etaf-db--make-handle (file schema)
  "Construct a fresh `etaf-db--handle' for normalized FILE and optional SCHEMA.
When FILE is `:memory:' and an `etaf-effect-scope' is active, register automatic
`etaf-db-close' teardown on scope disposal."
  (let* ((norm (etaf-db--normalize-file file))
         (mem-p (eq norm :memory:))
         (key (if mem-p
                  (cons :memory (cl-incf etaf-db--memory-seq))
                norm))
         (handle (etaf-db--handle-create
                  :key key :file norm :schema schema :memory-p mem-p)))
    (when (and mem-p (etaf-current-effect-scope))
      (etaf-on-scope-dispose (lambda () (etaf-db-close handle))))
    handle))

(provide 'etaf-db-conn)
;;; etaf-db-conn.el ends here
