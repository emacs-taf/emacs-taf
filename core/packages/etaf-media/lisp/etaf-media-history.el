;;; etaf-media-history.el --- Unified playback progress & media preference store -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reusable SQLite-backed (`etaf-db`) playback progress, recent watch history,
;; and JSON-encoded preference KV store (`etaf-media-history-*') shared across
;; media applications (`etaf-bili', `etaf-youtube', `etaf-video-player',
;; `etaf-ncm').  Degrades transparently to in-memory tables when native SQLite
;; is unavailable.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'etaf)

(defconst etaf-media-history--schema
  (etaf-db-define-schema 'etaf-media-history
    :version 1
    :tables
    '((:name media_progress
       :columns ((:namespace text :sql-name "namespace")
                 (:item-id text :sql-name "item_id")
                 (:position real :sql-name "position")
                 (:duration real :sql-name "duration" :nullable t)
                 (:updated-at real :sql-name "updated_at")
                 (:metadata text :sql-name "metadata" :nullable t))
       :primary-key (:namespace :item-id))
      (:name media_prefs
       :columns ((:namespace text :sql-name "namespace")
                 (:pref-key text :sql-name "pref_key")
                 (:pref-val text :sql-name "pref_val")
                 (:updated-at real :sql-name "updated_at"))
       :primary-key (:namespace :pref-key))))
  "Multi-namespace playback progress and media preference schema.")

(defvar etaf-media-history--open-stores nil
  "Active `etaf-media-history' instances sharing pooled `etaf-db' handles.")

(cl-defstruct (etaf-media-history
               (:constructor etaf-media-history--make))
  "Unified media playback progress and preference store handle."
  db db-path pool-key namespace max-entries closed last-stamp
  mem-progress mem-prefs)

(defun etaf-media-history--norm-key (value label)
  "Normalize string or symbol VALUE into a non-empty string for LABEL."
  (cond
   ((and (stringp value) (not (string-empty-p value)))
    (substring-no-properties value))
   ((and (symbolp value) value)
    (symbol-name value))
   (t
    (user-error "%s must be a non-empty string or symbol: %S" label value))))

(defun etaf-media-history--next-stamp (store)
  "Return a strictly increasing timestamp float for STORE."
  (let* ((now (float-time))
         (prev (or (etaf-media-history-last-stamp store) 0.0))
         (next (max now (+ prev 1e-5))))
    (setf (etaf-media-history-last-stamp store) next)
    next))

(defun etaf-media-history--encode-json (value)
  "Encode arbitrary Lisp VALUE inside a JSON envelope string."
  (json-encode (list :v value)))

(defun etaf-media-history--decode-json (raw &optional fallback)
  "Decode JSON envelope string RAW back to Lisp value, or FALLBACK."
  (if (not (and (stringp raw) (not (string-empty-p raw))))
      fallback
    (condition-case nil
        (let ((parsed (json-parse-string
                       raw :object-type 'plist :array-type 'list
                       :null-object nil :false-object nil)))
          (if (and (listp parsed) (plist-member parsed :v))
              (plist-get parsed :v)
            parsed))
      (json-parse-error fallback))))

(defun etaf-media-history--ensure-open (store)
  "Verify STORE is a live `etaf-media-history' handle."
  (unless (etaf-media-history-p store)
    (signal 'wrong-type-argument (list 'etaf-media-history-p store)))
  (when (etaf-media-history-closed store)
    (user-error "Media history store is closed: %S"
                (etaf-media-history-db-path store))))

(defun etaf-media-history-open (db-path &rest options)
  "Open unified playback progress and preference store at DB-PATH.
DB-PATH is a SQLite file path string, `:memory:', or nil (memory-only).
OPTIONS supports `:namespace' (default \"default\") and `:max-entries'
\(default 1000)."
  (let* ((ns (etaf-media-history--norm-key
              (or (plist-get options :namespace) "default") ":namespace"))
         (max-n (or (plist-get options :max-entries) 1000))
         (mem-only (or (null db-path) (eq db-path :memory)))
         (is-sqlite-mem (or (eq db-path :memory:) (equal db-path ":memory:")))
         (canon-path (cond
                      (mem-only nil)
                      (is-sqlite-mem ":memory:")
                      ((and (stringp db-path) (not (string-empty-p db-path)))
                       (expand-file-name db-path))
                      (t (user-error "Invalid db-path: %S" db-path))))
         (db nil))
    (unless (and (integerp max-n) (> max-n 0))
      (user-error ":max-entries must be a positive integer: %S" max-n))
    (when (and canon-path (not is-sqlite-mem))
      (make-directory (file-name-directory canon-path) t))
    (when (and canon-path (etaf-db-available-p))
      (setq db (etaf-db-open canon-path etaf-media-history--schema)))
    (let ((store (etaf-media-history--make
                  :db db
                  :db-path canon-path
                  :pool-key (if is-sqlite-mem db canon-path)
                  :namespace ns
                  :max-entries max-n
                  :closed nil
                  :last-stamp 0.0
                  :mem-progress (unless db (make-hash-table :test #'equal))
                  :mem-prefs (unless db (make-hash-table :test #'equal)))))
      (when db
        (push store etaf-media-history--open-stores))
      store)))

(defun etaf-media-history-close (store)
  "Close media history STORE idempotently, releasing unshared DB handles."
  (unless (etaf-media-history-p store)
    (signal 'wrong-type-argument (list 'etaf-media-history-p store)))
  (unless (etaf-media-history-closed store)
    (setf (etaf-media-history-closed store) t)
    (setq etaf-media-history--open-stores
          (delq store etaf-media-history--open-stores))
    (when-let* ((db (etaf-media-history-db store)))
      (let ((pkey (etaf-media-history-pool-key store)))
        (setf (etaf-media-history-db store) nil)
        (unless (and (stringp pkey)
                     (cl-some (lambda (other)
                                (and (not (etaf-media-history-closed other))
                                     (equal (etaf-media-history-pool-key other) pkey)))
                              etaf-media-history--open-stores))
          (etaf-db-close db))))
    t))

(defun etaf-media-history--row-to-plist (row)
  "Convert DB or memory ROW into public progress plist."
  (list :item-id (plist-get row :item-id)
        :position (float (or (plist-get row :position) 0.0))
        :duration (when (numberp (plist-get row :duration))
                    (float (plist-get row :duration)))
        :updated-at (float (or (plist-get row :updated-at) 0.0))
        :metadata (etaf-media-history--decode-json (plist-get row :metadata))))

(defun etaf-media-history--prune-excess (store)
  "Enforce `:max-entries' cap within STORE's namespace."
  (let ((db (etaf-media-history-db store))
        (ns (etaf-media-history-namespace store))
        (limit (etaf-media-history-max-entries store)))
    (if db
        (let ((total (etaf-db-count db 'media_progress
                                    :where (list '= :namespace ns))))
          (when (> total limit)
            (let ((victims (etaf-db-select
                            db 'media_progress
                            :columns '(:item-id)
                            :where (list '= :namespace ns)
                            :order-by '((:updated-at . asc))
                            :limit (- total limit))))
              (dolist (v victims)
                (etaf-db-delete
                 db 'media_progress
                 :where (list 'and
                              (list '= :namespace ns)
                              (list '= :item-id (plist-get v :item-id))))))))
      (let* ((tbl (etaf-media-history-mem-progress store))
             (all nil))
        (maphash (lambda (k v) (push (cons k v) all)) tbl)
        (when (> (length all) limit)
          (let ((sorted (sort all (lambda (a b)
                                    (< (plist-get (cdr a) :updated-at)
                                       (plist-get (cdr b) :updated-at))))))
            (dotimes (i (- (length sorted) limit))
              (remhash (car (nth i sorted)) tbl))))))))

(defun etaf-media-history--ensure-tx-loaded ()
  "Ensure `etaf-db-with-transaction' runtime support is autoloaded."
  (let ((def (symbol-function 'etaf-db-with-transaction)))
    (when (autoloadp def)
      (autoload-do-load def 'etaf-db-with-transaction))))

(defun etaf-media-history-save-position (store item-id position &optional duration metadata)
  "Upsert playback POSITION, optional DURATION and METADATA for ITEM-ID in STORE.
Automatically prunes oldest entries beyond STORE's `:max-entries' and returns
the saved progress plist."
  (etaf-media-history--ensure-open store)
  (unless (numberp position)
    (user-error "Position must be a number: %S" position))
  (when (and duration (not (numberp duration)))
    (user-error "Duration must be a number or nil: %S" duration))
  (let* ((id (etaf-media-history--norm-key item-id "item-id"))
         (ns (etaf-media-history-namespace store))
         (pos (max 0.0 (float position)))
         (dur (and (numberp duration) (>= duration 0) (float duration)))
         (stamp (etaf-media-history--next-stamp store))
         (meta-json (when metadata (etaf-media-history--encode-json metadata)))
         (row (list :namespace ns :item-id id :position pos
                    :duration dur :updated-at stamp :metadata meta-json))
         (db (etaf-media-history-db store)))
    (if db
        (progn
          (etaf-media-history--ensure-tx-loaded)
          (etaf-db-with-transaction db
            (etaf-db-upsert db 'media_progress row)
            (etaf-media-history--prune-excess store)))
      (puthash id row (etaf-media-history-mem-progress store))
      (etaf-media-history--prune-excess store))
    (list :item-id id :position pos :duration dur
          :updated-at stamp :metadata metadata)))

(defun etaf-media-history-get-position (store item-id)
  "Return saved progress plist for ITEM-ID in STORE, or nil when absent."
  (etaf-media-history--ensure-open store)
  (let* ((id (etaf-media-history--norm-key item-id "item-id"))
         (ns (etaf-media-history-namespace store))
         (db (etaf-media-history-db store))
         (row (if db
                  (etaf-db-select-one
                   db 'media_progress
                   :where (list 'and (list '= :namespace ns) (list '= :item-id id)))
                (gethash id (etaf-media-history-mem-progress store)))))
    (when row
      (etaf-media-history--row-to-plist row))))

(defun etaf-media-history-recent (store &optional limit)
  "Return recent item progress plists in STORE ordered by `updated_at DESC'."
  (etaf-media-history--ensure-open store)
  (let* ((cap (or limit (etaf-media-history-max-entries store)))
         (ns (etaf-media-history-namespace store))
         (db (etaf-media-history-db store)))
    (unless (and (integerp cap) (>= cap 0))
      (user-error "Limit must be a non-negative integer: %S" limit))
    (if (zerop cap)
        nil
      (if db
          (mapcar #'etaf-media-history--row-to-plist
                  (etaf-db-select db 'media_progress
                                  :where (list '= :namespace ns)
                                  :order-by '((:updated-at . desc))
                                  :limit cap))
        (let (rows)
          (maphash (lambda (_k v) (push v rows))
                   (etaf-media-history-mem-progress store))
          (setq rows (sort rows (lambda (a b)
                                  (> (plist-get a :updated-at)
                                     (plist-get b :updated-at)))))
          (mapcar #'etaf-media-history--row-to-plist
                  (cl-subseq rows 0 (min cap (length rows)))))))))

(defun etaf-media-history-remove (store item-id)
  "Delete ITEM-ID from STORE's progress history; return non-nil if removed."
  (etaf-media-history--ensure-open store)
  (let* ((id (etaf-media-history--norm-key item-id "item-id"))
         (ns (etaf-media-history-namespace store))
         (db (etaf-media-history-db store)))
    (if db
        (> (etaf-db-delete
            db 'media_progress
            :where (list 'and (list '= :namespace ns) (list '= :item-id id)))
           0)
      (let* ((tbl (etaf-media-history-mem-progress store))
             (had (gethash id tbl)))
        (remhash id tbl)
        (and had t)))))

(defun etaf-media-history-put-pref (store key value)
  "Persist JSON-encoded preference VALUE under KEY in STORE and return VALUE."
  (etaf-media-history--ensure-open store)
  (let* ((k (etaf-media-history--norm-key key "key"))
         (ns (etaf-media-history-namespace store))
         (encoded (etaf-media-history--encode-json value))
         (stamp (etaf-media-history--next-stamp store))
         (db (etaf-media-history-db store)))
    (if db
        (etaf-db-upsert db 'media_prefs
                        (list :namespace ns :pref-key k
                              :pref-val encoded :updated-at stamp))
      (puthash k encoded (etaf-media-history-mem-prefs store)))
    value))

(defun etaf-media-history-get-pref (store key &optional default)
  "Read preference KEY from STORE, returning DEFAULT when KEY is unset."
  (etaf-media-history--ensure-open store)
  (let* ((k (etaf-media-history--norm-key key "key"))
         (ns (etaf-media-history-namespace store))
         (db (etaf-media-history-db store)))
    (if db
        (let ((row (etaf-db-select-one
                    db 'media_prefs
                    :columns '(:pref-val)
                    :where (list 'and
                                 (list '= :namespace ns)
                                 (list '= :pref-key k)))))
          (if row
              (etaf-media-history--decode-json (plist-get row :pref-val) default)
            default))
      (let ((raw (gethash k (etaf-media-history-mem-prefs store) :missing)))
        (if (eq raw :missing)
            default
          (etaf-media-history--decode-json raw default))))))

(provide 'etaf-media-history)
;;; etaf-media-history.el ends here
