;;; etaf-video-player-history.el --- SQLite playback history and bookmarks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Persistent playback position history and timestamp bookmarks backed by
;; `etaf-media-history-*' (SQLite via `etaf-db' with automatic in-memory
;; fallback when SQLite is unavailable).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-video-player-theme)

(defcustom etaf-video-player-history-file nil
  "Database file holding saved playback positions and timestamp bookmarks.
Nil uses `etaf-video-player/history.sqlite3' under `user-emacs-directory'."
  :type '(choice (const :tag "Default under user-emacs-directory" nil) file)
  :group 'etaf-video-player)

(defvar etaf-video-player--history-handle nil
  "Cached `(FILE . ETAF-MEDIA-HISTORY)' pair, or `(FILE . :failed)'.")

(defvar etaf-video-player--bookmark-seq 0
  "Monotonic tie-breaker ensuring unique bookmark ids.")

(defun etaf-video-player--history-key (target)
  "Return the normalized persistence key for file path or URL TARGET."
  (when (and (stringp target) (> (length target) 0))
    (if (string-match-p "\\`https?://" target)
        target
      (expand-file-name target))))

(defun etaf-video-player--history-path ()
  "Return the expanded SQLite database file path."
  (expand-file-name
   (or etaf-video-player-history-file
       (expand-file-name "etaf-video-player/history.sqlite3"
                         user-emacs-directory))))

(defun etaf-video-player--history-store ()
  "Return the active `etaf-media-history' handle, or nil on open failure."
  (let ((file (etaf-video-player--history-path)))
    (cond
     ((and (equal file (car-safe etaf-video-player--history-handle))
           (eq (cdr etaf-video-player--history-handle) :failed))
      nil)
     ((and (equal file (car-safe etaf-video-player--history-handle))
           (cdr etaf-video-player--history-handle))
      (cdr etaf-video-player--history-handle))
     (t
      (when (and (cdr-safe etaf-video-player--history-handle)
                 (not (eq (cdr etaf-video-player--history-handle) :failed)))
        (condition-case nil
            (etaf-media-history-close (cdr etaf-video-player--history-handle))
          ((etaf-db-error sqlite-error file-error) nil)))
      (condition-case nil
          (let ((store (etaf-media-history-open
                        file :namespace "video-player" :max-entries 1000)))
            (setq etaf-video-player--history-handle (cons file store))
            store)
        ((etaf-db-error sqlite-error file-error user-error)
         (setq etaf-video-player--history-handle (cons file :failed))
         nil))))))

(defun etaf-video-player-history-record (path position &optional duration)
  "Save playback POSITION (and optional DURATION) in seconds for local PATH."
  (when-let* ((key (etaf-video-player--history-key path))
              ((numberp position))
              ((>= position 0))
              (store (etaf-video-player--history-store)))
    (condition-case nil
        (let ((dur (and (numberp duration) (> duration 0) (float duration))))
          (etaf-media-history-save-position store key (float position) dur)
          (float position))
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-video-player-history-position (path)
  "Return saved `(POSITION . DURATION)' for PATH, or nil when absent."
  (when-let* ((key (etaf-video-player--history-key path))
              (store (etaf-video-player--history-store))
              (rec (condition-case nil
                       (etaf-media-history-get-position store key)
                     ((etaf-db-error sqlite-error file-error) nil))))
    (cons (plist-get rec :position) (plist-get rec :duration))))

(defun etaf-video-player-history-recent (&optional limit)
  "Return up to LIMIT (default 40) recent history records, newest first."
  (when-let* ((store (etaf-video-player--history-store)))
    (let ((rows (condition-case nil
                    (etaf-media-history-recent store (max 1 (or limit 40)))
                  ((etaf-db-error sqlite-error file-error) nil))))
      (mapcar (lambda (row)
                (list :path (plist-get row :item-id)
                      :position (plist-get row :position)
                      :duration (plist-get row :duration)
                      :updated-at (plist-get row :updated-at)))
              rows))))

(defun etaf-video-player-history-delete (path)
  "Delete the saved playback history row for PATH."
  (when-let* ((key (etaf-video-player--history-key path))
              (store (etaf-video-player--history-store)))
    (condition-case nil
        (and (etaf-media-history-remove store key) t)
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-video-player-history-clear ()
  "Remove all saved playback history entries from the database."
  (interactive)
  (when-let* ((store (etaf-video-player--history-store)))
    (condition-case nil
        (progn
          (dolist (row (etaf-media-history-recent store 1000))
            (etaf-media-history-remove store (plist-get row :item-id)))
          t)
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-video-player--raw-bookmarks (store)
  "Read raw bookmark tuple list `((ID PATH POS NOTE CREATED) ...)' from STORE."
  (condition-case nil
      (let ((raw (etaf-media-history-get-pref store "bookmarks" nil)))
        (cond ((vectorp raw) (append raw nil))
              ((listp raw) raw)
              (t nil)))
    ((etaf-db-error sqlite-error file-error) nil)))

(defun etaf-video-player--save-raw-bookmarks (store tuples)
  "Persist bookmark TUPLES as a JSON-safe vector array in STORE."
  (condition-case nil
      (progn
        (etaf-media-history-put-pref
         store "bookmarks"
         (vconcat (mapcar (lambda (tup)
                            (if (vectorp tup) tup (vconcat tup)))
                          tuples)))
        t)
    ((etaf-db-error sqlite-error file-error) nil)))

(defun etaf-video-player--tuple-to-bookmark (tup)
  "Convert 5-element sequence TUP into a public bookmark plist."
  (let ((lst (if (vectorp tup) (append tup nil) tup)))
    (list :id (nth 0 lst)
          :path (nth 1 lst)
          :position (nth 2 lst)
          :note (nth 3 lst)
          :created-at (nth 4 lst))))

(defun etaf-video-player-bookmarks (path)
  "Return saved timestamp bookmarks for PATH ordered by position."
  (when-let* ((key (etaf-video-player--history-key path))
              (store (etaf-video-player--history-store)))
    (let* ((matching
            (cl-loop for tup in (etaf-video-player--raw-bookmarks store)
                     for bm = (etaf-video-player--tuple-to-bookmark tup)
                     when (equal (plist-get bm :path) key)
                     collect bm)))
      (sort matching
            (lambda (a b)
              (let ((pa (or (plist-get a :position) 0))
                    (pb (or (plist-get b :position) 0)))
                (if (= pa pb)
                    (< (or (plist-get a :created-at) 0)
                       (or (plist-get b :created-at) 0))
                  (< pa pb))))))))

(defun etaf-video-player-bookmark-add (path position &optional note)
  "Store a timestamp bookmark at POSITION seconds for PATH with optional NOTE."
  (when-let* ((key (etaf-video-player--history-key path))
              ((numberp position))
              ((>= position 0))
              (store (etaf-video-player--history-store)))
    (let* ((now (float-time))
           (seq (cl-incf etaf-video-player--bookmark-seq))
           (id (format "bm-%d-%d" (round (* 1000000 now)) seq))
           (clean-note (if (stringp note) (string-trim note) ""))
           (entry (vector id key (float position) clean-note now))
           (all (append (etaf-video-player--raw-bookmarks store) (list entry))))
      (when (etaf-video-player--save-raw-bookmarks store all)
        (list :id id :path key :position (float position)
              :note clean-note :created-at now)))))

(defun etaf-video-player-bookmark-remove (id)
  "Delete bookmark row ID from the database."
  (when-let* (((stringp id))
              (store (etaf-video-player--history-store)))
    (let* ((prev (etaf-video-player--raw-bookmarks store))
           (kept (cl-remove-if
                  (lambda (tup)
                    (equal (if (vectorp tup) (aref tup 0) (car tup)) id))
                  prev)))
      (and (< (length kept) (length prev))
           (etaf-video-player--save-raw-bookmarks store kept)))))

(provide 'etaf-video-player-history)
;;; etaf-video-player-history.el ends here
