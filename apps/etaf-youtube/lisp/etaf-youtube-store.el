;;; etaf-youtube-store.el --- Local persistence of etaf-youtube -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Local, account-independent persistence backed by `etaf-media-history-*':
;; playback preferences (volume, speed, quality, appearance, auto-next,
;; preferred subtitle language) and watched video resume positions, mirrored
;; in `:resume-cache' so Views read card resume badges with zero SQLite I/O.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)

(defcustom etaf-youtube-store-file
  (locate-user-emacs-file "etaf-youtube/store.sqlite3")
  "SQLite file holding local preferences and resume positions."
  :type 'file
  :group 'etaf-youtube)

(defun etaf-youtube-store-open ()
  "Open the local SQLite store via `etaf-media-history-open', or return nil."
  (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (condition-case nil
        (let ((history (etaf-media-history-open
                        etaf-youtube-store-file
                        :namespace "youtube"
                        :max-entries 1000))
              (cache (make-hash-table :test #'equal)))
          (dolist (row (etaf-media-history-recent history 200))
            (let ((vid (plist-get row :item-id))
                  (pos (plist-get row :position)))
              (when (and (stringp vid) (numberp pos) (> pos 0))
                (puthash vid (float pos) cache))))
          (list :history history :resume-cache cache))
      ((etaf-db-error sqlite-error file-error user-error) nil))))

(defun etaf-youtube-store-setting (store name)
  "Return STORE's setting NAME as a string, or nil."
  (when-let* ((history (plist-get store :history))
              (val (etaf-media-history-get-pref history name nil)))
    (if (stringp val) val (format "%s" val))))

(defun etaf-youtube-store-set-setting (store name value)
  "Write STORE's setting NAME to VALUE."
  (when-let* ((history (plist-get store :history)))
    (etaf-media-history-put-pref
     history name (if (stringp value) value (format "%s" value)))))

(defun etaf-youtube-store-resume (store video-id)
  "Return STORE's resume position for VIDEO-ID in seconds, or nil."
  (when (and store video-id)
    (let ((cache (plist-get store :resume-cache))
          (history (plist-get store :history)))
      (or (and (hash-table-p cache) (gethash video-id cache))
          (when-let* ((rec (and history
                                (etaf-media-history-get-position history video-id)))
                      (pos (plist-get rec :position)))
            (when (hash-table-p cache)
              (if (> pos 0)
                  (puthash video-id pos cache)
                (remhash video-id cache)))
            pos)))))

(defun etaf-youtube--store-cached-resume (store video-id)
  "Return VIDEO-ID's cached resume seconds from STORE without hitting SQLite.
Safe to call inside `:render'."
  (when (and store video-id)
    (let ((cache (plist-get store :resume-cache)))
      (and (hash-table-p cache) (gethash video-id cache)))))

(defun etaf-youtube-store-record-resume (store video-id position)
  "Record POSITION seconds as STORE's resume point for VIDEO-ID."
  (when (and store video-id (numberp position) (>= position 0))
    (when-let* ((cache (plist-get store :resume-cache)))
      (if (> position 0)
          (puthash video-id (float position) cache)
        (remhash video-id cache)))
    (when-let* ((history (plist-get store :history)))
      (if (> position 0)
          (etaf-media-history-save-position history video-id (float position))
        (etaf-media-history-remove history video-id)))))

(defun etaf-youtube-store-close (store)
  "Release STORE's `etaf-media-history' handle."
  (when-let* ((history (plist-get store :history)))
    (etaf-media-history-close history)))

(provide 'etaf-youtube-store)
;;; etaf-youtube-store.el ends here
