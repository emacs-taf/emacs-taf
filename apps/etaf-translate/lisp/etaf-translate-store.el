;;; etaf-translate-store.el --- SQLite L2 cache and user state persistence -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Persistent storage layer for `etaf-translate':
;; 1. Pooled `etaf-db' v2 SQLite L2 translation cache with declarative schema,
;;    LRU and TTL indexes, and transactional pruning (returning nil when native
;;    SQLite support is unavailable).
;; 2. Plain Elisp data-file persistence for user-remembered site rules and
;;    glossary terms.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-translate-core)

;;;; Declarative pooled `etaf-db' v2 L2 cache backend

(defconst etaf-translate--cache-schema
  (etaf-db-define-schema 'etaf-translate-cache
    :version 1
    :tables
    '((:name translations
       :columns ((:cache_key text :primary t)
                 (:value text)
                 (:created_at integer)
                 (:last_used_at integer)
                 (:hits integer :default 0))
       :primary-key (:cache_key)
       :indexes ((idx_translations_lru :last_used_at)
                 (idx_translations_created :created_at)))))
  "Declarative `etaf-db' v2 schema for the L2 translation cache.")

(defun etaf-translate--l2-open (file)
  "Open a pooled `etaf-db' v2 handle for FILE, or return nil if unavailable."
  (when (and file (stringp file) (etaf-db-available-p))
    (condition-case err
        (etaf-db-open (expand-file-name file) etaf-translate--cache-schema)
      ((etaf-db-error file-error)
       (display-warning
        'etaf-translate
        (format "L2 translation cache open failed for %s: %s"
                file (error-message-string err))
        :warning)
       nil))))

(defun etaf-translate--l2-prune (db ttl limit)
  "Delete TTL-expired and excess LRU rows from DB; return deleted count."
  (let ((deleted 0)
        (now (truncate (float-time))))
    (etaf-db-with-transaction db
      (when (and (numberp ttl) (> ttl 0))
        (let ((cutoff (- now (truncate (* ttl 86400)))))
          (cl-incf deleted
                   (or (etaf-db-delete db 'translations
                                       :where (list '< :created_at cutoff))
                       0))))
      (let ((total (etaf-db-count db 'translations)))
        (when (> total limit)
          (let* ((excess (- total limit))
                 (victims (etaf-db-select db 'translations
                                          :columns '(:cache_key)
                                          :order-by '((:last_used_at . asc))
                                          :limit excess))
                 (keys (mapcar (lambda (row) (plist-get row :cache_key))
                               victims)))
            (when keys
              (cl-incf deleted
                       (or (etaf-db-delete db 'translations
                                           :where (list 'in :cache_key keys))
                           0)))))))
    deleted))

(defun etaf-translate--l2-get (db key ttl)
  "Fetch cached translation for KEY from DB honoring TTL days."
  (when-let* ((row (etaf-db-select-one
                    db 'translations
                    :columns '(:value :created_at :hits)
                    :where (list '= :cache_key key))))
    (let ((val (plist-get row :value))
          (created (plist-get row :created_at))
          (hits (or (plist-get row :hits) 0))
          (now (truncate (float-time))))
      (if (and (numberp ttl) (> ttl 0)
               (numberp created)
               (> (- now created) (truncate (* ttl 86400))))
          (progn
            (etaf-db-delete db 'translations :where (list '= :cache_key key))
            nil)
        (etaf-db-update db 'translations
                        (list :cache_key key
                              :last_used_at now
                              :hits (1+ hits)))
        val))))

(defun etaf-translate--l2-put (db key value)
  "Upsert KEY -> VALUE into DB while preserving existing hit counts."
  (let ((now (truncate (float-time))))
    (etaf-db-upsert db 'translations
                    (list :cache_key key
                          :value value
                          :created_at now
                          :last_used_at now))))

(defun etaf-translate--l2-stats (db path)
  "Return L2 SQLite statistics plist for DB at PATH."
  (let* ((row (car (etaf-db-query-raw
                    db
                    "SELECT COUNT(*), COALESCE(SUM(hits), 0) FROM translations")))
         (attrs (and (file-exists-p path) (file-attributes path))))
    (list :backend 'sqlite
          :file (expand-file-name path)
          :entries (or (nth 0 row) 0)
          :hits (or (nth 1 row) 0)
          :size-bytes (if attrs (file-attribute-size attrs) 0))))

(defun etaf-translate-sqlite-persistence (&optional file ttl-days max-entries)
  "Create an L2 SQLite persistence plist for `etaf-translate-cache-create'.
FILE defaults to `etaf-translate-cache-file'.  TTL-DAYS defaults to
`etaf-translate-cache-ttl-days' (0 disables expiration).  MAX-ENTRIES defaults
to `etaf-translate-cache-max-disk-entries'.  Return nil when native SQLite is
unavailable or FILE is nil."
  (let* ((path (or file etaf-translate-cache-file))
         (ttl (if (numberp ttl-days) ttl-days etaf-translate-cache-ttl-days))
         (limit (if (and (integerp max-entries) (> max-entries 0))
                    max-entries
                  (max 100 etaf-translate-cache-max-disk-entries)))
         (db (and path (etaf-translate--l2-open path)))
         (writes-since-prune 0))
    (when db
      (let* ((ensure-db
              (lambda ()
                (or db (setq db (etaf-translate--l2-open path)))))
             (prune-fn
              (lambda ()
                (if-let* ((conn (funcall ensure-db)))
                    (etaf-translate--l2-prune conn ttl limit)
                  0))))
        (list
         :get
         (lambda (key)
           (when-let* ((conn (funcall ensure-db)))
             (etaf-translate--l2-get conn key ttl)))
         :put
         (lambda (key value)
           (when-let* ((conn (funcall ensure-db)))
             (etaf-translate--l2-put conn key value)
             (cl-incf writes-since-prune)
             (when (>= writes-since-prune 100)
               (setq writes-since-prune 0)
               (funcall prune-fn))))
         :remove
         (lambda (key)
           (when-let* ((conn (funcall ensure-db)))
             (etaf-db-delete conn 'translations
                             :where (list '= :cache_key key))))
         :clear
         (lambda ()
           (when-let* ((conn (funcall ensure-db)))
             (etaf-db-delete conn 'translations)))
         :prune prune-fn
         :stats
         (lambda ()
           (if-let* ((conn (funcall ensure-db)))
               (etaf-translate--l2-stats conn path)
             (list :backend 'sqlite
                   :file (expand-file-name path)
                   :entries 0 :hits 0 :size-bytes 0)))
         :close
         (lambda ()
           (when db
             (etaf-db-close db)
             (setq db nil))))))))

;;;; Plain Elisp data-file persistence for user site rules and glossary

(defun etaf-translate-store-load-state (&optional file)
  "Load persisted user state from FILE (default `etaf-translate-state-file').
Return a plist `(:prefs PLIST :site-rules ALIST :glossary ALIST)' or nil."
  (let ((path (or file etaf-translate-state-file)))
    (when (and (stringp path) (file-readable-p path))
      (condition-case err
          (with-temp-buffer
            (insert-file-contents path)
            (goto-char (point-min))
            (let ((data (read (current-buffer))))
              (when (and (listp data) (plist-member data :version))
                data)))
        ((file-error invalid-read-syntax end-of-file)
         (display-warning
          'etaf-translate
          (format "Failed to read state file %s: %s"
                  path (error-message-string err))
          :warning)
         nil)))))

(defun etaf-translate-store-save-state (state &optional file)
  "Persist user STATE plist to FILE (default `etaf-translate-state-file').
Return non-nil when written."
  (let ((path (or file etaf-translate-state-file)))
    (when (stringp path)
      (let* ((expanded (expand-file-name path))
             (dir (file-name-directory expanded))
             (payload (list :version 1
                            :prefs (plist-get state :prefs)
                            :site-rules (plist-get state :site-rules)
                            :glossary (plist-get state :glossary)))
             (print-length nil)
             (print-level nil)
             (print-circle nil)
             (coding-system-for-write 'utf-8-unix))
        (when (and dir (not (file-directory-p dir)))
          (make-directory dir t))
        (with-temp-buffer
          (insert ";; -*- mode: lisp-data; coding: utf-8; -*-\n")
          (insert ";; Persisted panel preferences, site rules and glossary for etaf-translate.\n")
          (prin1 payload (current-buffer))
          (insert "\n")
          (write-region (point-min) (point-max) expanded nil 'silent))
        t))))

(provide 'etaf-translate-store)
;;; etaf-translate-store.el ends here
