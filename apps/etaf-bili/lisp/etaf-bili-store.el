;;; etaf-bili-store.el --- SQLite persistence for playback progress and prefs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Fail-open persistence backed by `etaf-media-history-*':
;; - Playback progress per `(bvid, cid)' and per-video `bvid:0' summary
;; - Viewing defaults (audio, volume, speed, quality, subtitle, danmaku,
;;   auto-next, search history)
;; Degrades transparently to `etaf-media-history''s in-memory store when SQLite
;; is unavailable, and mirrors progress in `etaf-bili-store--mem-progress' so
;; gallery cards read resume badges in `:render' with zero database I/O.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-bili-parse)

(defcustom etaf-bili-store-file nil
  "SQLite database file for `etaf-bili' watch progress and preferences.
Nil places `state.sqlite3' under `etaf-bili-state-directory'."
  :type '(choice (const :tag "Under state directory" nil) file)
  :group 'etaf-bili)

(defconst etaf-bili-store--resume-min-seconds 5
  "Positions at or below this threshold restart from zero.")

(defconst etaf-bili-store--resume-end-margin 12
  "Positions within this margin of the end are treated as finished.")

(defvar etaf-bili-store--handle nil
  "Cached `(FILE . ETAF-MEDIA-HISTORY)' pair, or nil.")

(defvar etaf-bili-store--mem-progress (make-hash-table :test #'equal)
  "In-memory `(POSITION . DURATION)' mirror for zero-I/O gallery card rendering.")

(defun etaf-bili-store--file ()
  "Return the resolved SQLite database file path."
  (expand-file-name
   (or etaf-bili-store-file
       (expand-file-name "state.sqlite3" etaf-bili-state-directory))))

(defun etaf-bili-store--progress-key (bvid cid)
  "Build the primary key string for BVID and CID."
  (format "%s:%s" (or bvid "") (or cid 0)))

(defun etaf-bili-store--history ()
  "Return the active `etaf-media-history' handle for `etaf-bili-store--file'."
  (let ((file (etaf-bili-store--file)))
    (if (and etaf-bili-store--handle
             (equal file (car etaf-bili-store--handle)))
        (cdr etaf-bili-store--handle)
      (when (cdr-safe etaf-bili-store--handle)
        (condition-case nil
            (etaf-media-history-close (cdr etaf-bili-store--handle))
          ((etaf-db-error sqlite-error file-error) nil)))
      (clrhash etaf-bili-store--mem-progress)
      (let ((store (condition-case nil
                       (etaf-media-history-open
                        file :namespace "bili" :max-entries 1000)
                     ((etaf-db-error sqlite-error file-error user-error)
                      (etaf-media-history-open
                       nil :namespace "bili" :max-entries 1000)))))
        (dolist (row (condition-case nil
                         (etaf-media-history-recent store 400)
                       ((etaf-db-error sqlite-error file-error) nil)))
          (puthash (plist-get row :item-id)
                   (cons (or (plist-get row :position) 0.0)
                         (or (plist-get row :duration) 0.0))
                   etaf-bili-store--mem-progress))
        (setq etaf-bili-store--handle (cons file store))
        store))))

(defun etaf-bili-store-progress-put (bvid cid position duration &optional title)
  "Record playback POSITION and DURATION for BVID and CID."
  (when (and (stringp bvid) (not (string-empty-p bvid)) (numberp position))
    (let* ((cid-num (if (numberp cid) cid 0))
           (key (etaf-bili-store--progress-key bvid cid-num))
           (zero-key (etaf-bili-store--progress-key bvid 0))
           (pos (max 0.0 (float position)))
           (dur (max 0.0 (float (or duration 0))))
           (meta (when (and (stringp title) (not (string-empty-p title)))
                   (list :title title)))
           (store (etaf-bili-store--history)))
      (puthash key (cons pos dur) etaf-bili-store--mem-progress)
      (puthash zero-key (cons pos dur) etaf-bili-store--mem-progress)
      (condition-case nil
          (progn
            (etaf-media-history-save-position store key pos dur meta)
            (when (> cid-num 0)
              (etaf-media-history-save-position store zero-key pos dur meta)))
        ((etaf-db-error sqlite-error file-error) nil))
      pos)))

(defun etaf-bili-store-progress-get (bvid &optional cid)
  "Return saved `(POSITION . DURATION)' for BVID (and optional CID), or nil."
  (when (and (stringp bvid) (not (string-empty-p bvid)))
    (let* ((cid-num (if (numberp cid) cid 0))
           (key (etaf-bili-store--progress-key bvid cid-num))
           (store (etaf-bili-store--history)))
      (or (condition-case nil
              (when-let* ((rec (etaf-media-history-get-position store key)))
                (let ((pair (cons (or (plist-get rec :position) 0.0)
                                  (or (plist-get rec :duration) 0.0))))
                  (puthash key pair etaf-bili-store--mem-progress)
                  pair))
            ((etaf-db-error sqlite-error file-error) nil))
          (gethash key etaf-bili-store--mem-progress)))))

(defun etaf-bili-store-resume-seconds (bvid &optional cid cloud-seconds duration)
  "Return the effective resume second for BVID/CID, or 0 near start/end."
  (let* ((local (etaf-bili-store-progress-get bvid cid))
         (local-pos (or (car-safe local) 0.0))
         (dur (or (and (numberp duration) (> duration 0) (float duration))
                  (cdr-safe local) 0.0))
         (cloud (if (and (numberp cloud-seconds) (> cloud-seconds 0))
                    (float cloud-seconds) 0.0))
         (best (max local-pos cloud)))
    (if (and (> best etaf-bili-store--resume-min-seconds)
             (or (<= dur 0)
                 (< best (- dur etaf-bili-store--resume-end-margin))))
        best
      0.0)))

(defun etaf-bili-store-pref-put (key value)
  "Persist preference KEY with JSON-serializable VALUE."
  (let ((store (etaf-bili-store--history)))
    (condition-case nil
        (etaf-media-history-put-pref store (format "%s" key) value)
      ((etaf-db-error sqlite-error file-error) value))))

(defun etaf-bili-store-pref-get (key &optional default)
  "Return persisted preference for KEY, or DEFAULT when absent."
  (let ((store (etaf-bili-store--history)))
    (condition-case nil
        (etaf-media-history-get-pref store (format "%s" key) default)
      ((etaf-db-error sqlite-error file-error) default))))

(defun etaf-bili-store-search-history-add (keyword)
  "Record KEYWORD at the front of the recent search history (max 12)."
  (let ((clean (string-trim (or keyword ""))))
    (unless (string-empty-p clean)
      (let* ((prev (etaf-bili-store-pref-get "search-history" nil))
             (next (seq-take (cons clean (delete clean (copy-sequence prev))) 12)))
        (etaf-bili-store-pref-put "search-history" next)))))

(defun etaf-bili-store-search-history ()
  "Return the list of recent search keywords."
  (etaf-bili-store-pref-get "search-history" nil))

(provide 'etaf-bili-store)
;;; etaf-bili-store.el ends here
