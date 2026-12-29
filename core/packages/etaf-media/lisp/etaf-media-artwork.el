;;; etaf-media-artwork.el --- Async audio metadata and video poster extraction -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Non-blocking extraction and disk caching for local audio ID3/stream tags,
;; embedded album covers, and first-frame JPEG posters for local videos.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-source)
(require 'etaf-media-probe)

(defvar etaf-video-ffmpeg-program)

(defvar etaf-media-probe--audio-meta-cache (make-hash-table :test #'equal)
  "Cached audio metadata and extracted cover paths keyed by file identity.")

(defvar etaf-media-probe--audio-meta-pending (make-hash-table :test #'equal)
  "In-flight async audio metadata/cover callback lists keyed by file identity.")

(defvar etaf-media-probe--poster-cache (make-hash-table :test #'equal)
  "Cache mapping (VIDEO-PATH . MTIME) to extracted JPEG poster file path.")

(defvar etaf-media-probe--poster-pending (make-hash-table :test #'equal)
  "In-flight async poster extraction callbacks keyed by (VIDEO-PATH . MTIME).")

(defun etaf-media-probe--audio-tag (tags &rest keys)
  "Look up first non-empty string in alist TAGS matching KEYS ignoring case."
  (when (listp tags)
    (let ((wanted (mapcar #'downcase keys))
          (found nil))
      (dolist (pair tags)
        (when (and (not found) (consp pair) (stringp (cdr pair)))
          (let ((k (downcase (if (symbolp (car pair))
                                 (symbol-name (car pair))
                               (format "%s" (car pair)))))
                (v (string-trim (cdr pair))))
            (when (and (member k wanted) (not (string-empty-p v)))
              (setq found v)))))
      found)))

(defun etaf-media-probe--format-khz (rate)
  "Format sample RATE in Hz as a concise kHz string, or nil."
  (let ((n (cond ((numberp rate) (float rate))
                 ((stringp rate) (string-to-number rate))
                 (t 0.0))))
    (when (> n 0)
      (let ((khz (/ n 1000.0)))
        (if (= khz (floor khz))
            (format "%d kHz" (floor khz))
          (format "%.1f kHz" khz))))))

(defun etaf-media-probe--format-kbps (rate)
  "Format bit RATE in bits/sec as a concise kbps string, or nil."
  (let ((n (cond ((numberp rate) (float rate))
                 ((stringp rate) (string-to-number rate))
                 (t 0.0))))
    (when (>= n 1000)
      (format "%d kbps" (round (/ n 1000.0))))))

(defconst etaf-media-probe--max-disk-covers 128
  "Maximum cached album cover JPEG files retained on disk.")

(defconst etaf-media-probe--max-disk-posters 128
  "Maximum cached video poster JPEG files retained on disk.")

(defun etaf-media-probe--cover-dir ()
  "Return canonical cache directory for extracted audio album covers."
  (expand-file-name "etaf-media-covers"
                    (file-truename temporary-file-directory)))

(defun etaf-media-probe--cover-path (cache-id)
  "Return cached JPEG cover path for CACHE-ID."
  (expand-file-name (format "%s.jpg" cache-id)
                    (etaf-media-probe--cover-dir)))

(defun etaf-media-probe--prune-dir (dir max-files)
  "Prune oldest non-hidden JPEG files in DIR beyond MAX-FILES."
  (when (and (file-directory-p dir) (integerp max-files) (> max-files 0))
    (let ((entries nil))
      (dolist (file (condition-case _err
                        (directory-files dir t "\\`[^.].*\\.jpg\\'")
                      (file-error nil)))
        (when (file-regular-p file)
          (when-let* ((attrs (file-attributes file)))
            (push (cons file (float-time (file-attribute-modification-time attrs)))
                  entries))))
      (let ((excess (- (length entries) max-files)))
        (when (> excess 0)
          (setq entries (sort entries (lambda (a b) (< (cdr a) (cdr b)))))
          (dotimes (i excess)
            (etaf-media-probe--safe-delete (car (nth i entries)))))))))

(defun etaf-media-probe--file-ready-p (path)
  "Return non-nil when cached extracted image PATH exists and is non-empty."
  (and (file-readable-p path)
       (> (or (file-attribute-size (file-attributes path)) 0) 0)))

(defun etaf-media-probe--store-audio-meta (key result)
  "Cache audio metadata RESULT under KEY."
  (when (>= (hash-table-count etaf-media-probe--audio-meta-cache) 128)
    (clrhash etaf-media-probe--audio-meta-cache))
  (puthash key result etaf-media-probe--audio-meta-cache))

(defun etaf-media-probe--ffmpeg-exec ()
  "Return resolved ffmpeg executable path, or nil."
  (executable-find
   (or (and (boundp 'etaf-video-ffmpeg-program) etaf-video-ffmpeg-program)
       "ffmpeg")))

(defun etaf-media-probe--safe-mkdir (dir)
  "Ensure DIR exists; return non-nil when directory is ready."
  (or (file-directory-p dir)
      (condition-case _err
          (progn (make-directory dir t) t)
        (file-error nil))))

(defun etaf-media-probe--safe-rename (src dst)
  "Rename SRC to DST, returning non-nil on success."
  (condition-case _err
      (progn (rename-file src dst t) t)
    (file-error nil)))

(defun etaf-media-probe--safe-delete (path)
  "Delete PATH if it exists."
  (when (file-exists-p path)
    (condition-case _err
        (delete-file path)
      (file-error nil))))

(defun etaf-media-probe--finish-cover (proc tmp out dir key base-result cbs)
  "Finalize async album cover extraction PROC from TMP to OUT."
  (when (and (eq (process-status proc) 'exit)
             (zerop (process-exit-status proc))
             (etaf-media-probe--file-ready-p tmp))
    (etaf-media-probe--safe-rename tmp out)
    (when (etaf-media-probe--file-ready-p out)
      (etaf-media-probe--prune-dir dir etaf-media-probe--max-disk-covers)
      (let ((full (plist-put (copy-sequence base-result) :cover out)))
        (etaf-media-probe--store-audio-meta key full)
        (dolist (cb cbs)
          (when (functionp cb) (funcall cb))))))
  (etaf-media-probe--safe-delete tmp))

(defun etaf-media-probe--extract-cover-async (file cache-id key base-result cbs)
  "Extract embedded album artwork from FILE asynchronously and notify CBS."
  (let* ((out (etaf-media-probe--cover-path cache-id))
         (dir (file-name-directory out))
         (ffmpeg (etaf-media-probe--ffmpeg-exec)))
    (cond
     ((etaf-media-probe--file-ready-p out)
      (let ((full (plist-put (copy-sequence base-result) :cover out)))
        (etaf-media-probe--store-audio-meta key full)
        (dolist (cb cbs) (when (functionp cb) (funcall cb)))))
     ((and ffmpeg
           (plist-get (etaf-display-capabilities) :pixels)
           (not noninteractive)
           (etaf-media-probe--safe-mkdir dir))
      (let ((tmp (condition-case _err
                     (make-temp-file (expand-file-name ".cover-" dir) nil ".jpg")
                   (file-error nil))))
        (when tmp
          (condition-case _err
              (etaf-process-make
               :name "etaf-media-cover"
               :command (list ffmpeg "-v" "error" "-y" "-i" file
                              "-an" "-map" "0:v:0" "-frames:v" "1"
                              "-q:v" "2" tmp)
               :buffer nil
               :coding 'no-conversion
               :connection-type 'pipe
               :noquery t
               :sentinel
               (lambda (proc _ev)
                 (when (memq (process-status proc) '(exit signal))
                   (etaf-media-probe--finish-cover
                    proc tmp out dir key base-result cbs))))
            (file-error
             (etaf-media-probe--safe-delete tmp)))))))))

(defun etaf-media-probe--parse-audio-json (json-str default-codec)
  "Parse ffprobe JSON-STR into an audio metadata plist using DEFAULT-CODEC."
  (let ((data (condition-case _err
                  (json-parse-string json-str :object-type 'alist :array-type 'list)
                (json-parse-error nil))))
    (when (consp data)
      (let* ((fmt (alist-get 'format data))
             (streams (alist-get 'streams data))
             (audio-stream
              (cl-find-if (lambda (s) (equal (alist-get 'codec_type s) "audio"))
                          streams))
             (cover-stream
              (cl-find-if
               (lambda (s)
                 (and (equal (alist-get 'codec_type s) "video")
                      (eql (alist-get 'attached_pic (alist-get 'disposition s)) 1)))
               streams))
             (tags (append (alist-get 'tags fmt) (alist-get 'tags audio-stream)))
             (cn (alist-get 'codec_name audio-stream))
             (res-codec (if (and (stringp cn) (not (string-empty-p cn)))
                            (if (string-prefix-p "pcm_" (downcase cn)) "PCM" (upcase cn))
                          default-codec))
             (ch (alist-get 'channels audio-stream))
             (channels (when (and (integerp ch) (> ch 0))
                         (pcase ch (1 "Mono") (2 "Stereo") (_ (format "%dch" ch))))))
        (list :title (etaf-media-probe--audio-tag tags "title")
              :artist (etaf-media-probe--audio-tag
                       tags "artist" "album_artist" "composer")
              :album (etaf-media-probe--audio-tag tags "album")
              :codec res-codec
              :bitrate (etaf-media-probe--format-kbps
                        (or (alist-get 'bit_rate audio-stream)
                            (alist-get 'bit_rate fmt)))
              :sample-rate (etaf-media-probe--format-khz
                            (alist-get 'sample_rate audio-stream))
              :channels channels
              :has-cover (and cover-stream t))))))

(defun etaf-media-probe--finish-audio-meta (proc buf meta-ctx)
  "Handle ffprobe PROC exit for audio metadata using BUF and META-CTX."
  (let* ((key (plist-get meta-ctx :key))
         (true (plist-get meta-ctx :true))
         (fsize (plist-get meta-ctx :fsize))
         (mtime (plist-get meta-ctx :mtime))
         (graphic-p (plist-get meta-ctx :graphic-p))
         (codec (plist-get meta-ctx :codec))
         (size-str (plist-get meta-ctx :size-str))
         (parent (plist-get meta-ctx :parent))
         (cbs (gethash key etaf-media-probe--audio-meta-pending))
         (parsed nil))
    (remhash key etaf-media-probe--audio-meta-pending)
    (when (buffer-live-p buf)
      (when (and (eq (process-status proc) 'exit)
                 (zerop (process-exit-status proc)))
        (setq parsed (etaf-media-probe--parse-audio-json
                      (with-current-buffer buf (buffer-string))
                      codec)))
      (kill-buffer buf))
    (let* ((has-cover (plist-get parsed :has-cover))
           (cache-id (when (and has-cover graphic-p)
                       (secure-hash 'sha1 (format "%s:%S:%S" true fsize mtime))))
           (ready-cover (and cache-id
                             (let ((p (etaf-media-probe--cover-path cache-id)))
                               (when (etaf-media-probe--file-ready-p p) p))))
           (result (list :title (plist-get parsed :title)
                         :artist (plist-get parsed :artist)
                         :album (plist-get parsed :album)
                         :codec (or (plist-get parsed :codec) codec)
                         :bitrate (plist-get parsed :bitrate)
                         :sample-rate (plist-get parsed :sample-rate)
                         :channels (plist-get parsed :channels)
                         :size size-str
                         :folder (unless (string-empty-p parent) parent)
                         :cover ready-cover)))
      (etaf-media-probe--store-audio-meta key result)
      (dolist (cb cbs) (when (functionp cb) (funcall cb)))
      (when (and cache-id (not ready-cover))
        (etaf-media-probe--extract-cover-async true cache-id key result cbs)))))

(defun etaf-media-probe--spawn-audio-meta (ffprobe meta-ctx on-ready)
  "Start or join an async ffprobe audio metadata job described by META-CTX."
  (let* ((key (plist-get meta-ctx :key))
         (true (plist-get meta-ctx :true))
         (existing (gethash key etaf-media-probe--audio-meta-pending)))
    (if existing
        (when (functionp on-ready)
          (puthash key (cons on-ready existing)
                   etaf-media-probe--audio-meta-pending))
      (puthash key (if (functionp on-ready) (list on-ready) (list #'ignore))
               etaf-media-probe--audio-meta-pending)
      (let ((buf (generate-new-buffer " *etaf-media audio-meta*")))
        (condition-case _err
            (etaf-process-make
             :name "etaf-media-audio-meta"
             :command (list ffprobe "-v" "quiet"
                            "-print_format" "json"
                            "-show_format" "-show_streams"
                            true)
             :buffer buf
             :coding 'utf-8-unix
             :connection-type 'pipe
             :noquery t
             :sentinel (lambda (proc _ev)
                         (when (memq (process-status proc) '(exit signal))
                           (etaf-media-probe--finish-audio-meta proc buf meta-ctx))))
          (error
           (remhash key etaf-media-probe--audio-meta-pending)
           (when (buffer-live-p buf) (kill-buffer buf))))))))

(defun etaf-media-probe--audio-metadata (src &optional on-ready)
  "Return metadata plist for local audio SRC without blocking the UI thread.
Returns cached tags/cover immediately on cache hit.  On a cold file during
interactive sessions, returns an instant file-stat fallback and probes ID3
tags plus embedded album cover asynchronously via `ffprobe'/`ffmpeg'."
  (when (and (stringp src)
             (not (etaf-media--remote-url-p src))
             (file-readable-p src)
             (not (file-directory-p src)))
    (let* ((true (condition-case _err (file-truename src)
                   (file-error (expand-file-name src))))
           (attrs (condition-case _err (file-attributes true)
                    (file-error nil)))
           (fsize (and attrs (file-attribute-size attrs)))
           (mtime (and attrs (file-attribute-modification-time attrs)))
           (graphic-p (and (plist-get (etaf-display-capabilities) :pixels)
                           (not noninteractive)))
           (key (list true fsize mtime graphic-p))
           (missing (make-symbol "miss"))
           (cached (gethash key etaf-media-probe--audio-meta-cache missing)))
      (if (not (eq cached missing))
          cached
        (let* ((ext (upcase (or (file-name-extension true) "")))
               (parent (file-name-nondirectory
                        (directory-file-name (file-name-directory true))))
               (size-str (and fsize (etaf-media--human-size fsize)))
               (codec (unless (string-empty-p ext) ext))
               (fallback (list :title nil :artist nil :album nil
                               :codec codec :bitrate nil
                               :sample-rate nil :channels nil
                               :size size-str
                               :folder (unless (string-empty-p parent) parent)
                               :cover nil))
               (ffprobe (and (not noninteractive)
                             (executable-find etaf-video-ffprobe-program))))
          (if (not ffprobe)
              (progn (etaf-media-probe--store-audio-meta key fallback) fallback)
            (etaf-media-probe--spawn-audio-meta
             ffprobe
             (list :key key :true true :fsize fsize :mtime mtime
                   :graphic-p graphic-p :codec codec
                   :size-str size-str :parent parent)
             on-ready)
            fallback))))))

(defun etaf-media-probe--poster-dir ()
  "Return canonical cache directory for extracted video poster thumbnails."
  (expand-file-name "etaf-media-posters"
                    (file-truename temporary-file-directory)))

(defun etaf-media-probe--store-poster (key path)
  "Store extracted poster PATH under KEY."
  (when (>= (hash-table-count etaf-media-probe--poster-cache) 64)
    (clrhash etaf-media-probe--poster-cache))
  (puthash key path etaf-media-probe--poster-cache))

(defun etaf-media-probe--finish-poster (proc tmp out dir key)
  "Finalize async video poster extraction PROC from TMP to OUT."
  (let ((cbs (gethash key etaf-media-probe--poster-pending)))
    (remhash key etaf-media-probe--poster-pending)
    (when (and (eq (process-status proc) 'exit)
               (zerop (process-exit-status proc))
               (file-readable-p tmp))
      (etaf-media-probe--safe-rename tmp out)
      (when (file-readable-p out)
        (etaf-media-probe--prune-dir dir etaf-media-probe--max-disk-posters)
        (etaf-media-probe--store-poster key out)
        (dolist (cb cbs)
          (when (functionp cb) (funcall cb out)))))
    (etaf-media-probe--safe-delete tmp)))

(defun etaf-media-probe--spawn-video-poster (ffmpeg video-path key dir out on-ready)
  "Start or join async ffmpeg poster extraction for VIDEO-PATH."
  (let ((existing (gethash key etaf-media-probe--poster-pending)))
    (if existing
        (puthash key (cons on-ready existing) etaf-media-probe--poster-pending)
      (when (etaf-media-probe--safe-mkdir dir)
        (puthash key (list on-ready) etaf-media-probe--poster-pending)
        (let ((tmp (condition-case _err
                       (make-temp-file (expand-file-name ".poster-" dir) nil ".jpg")
                     (file-error nil))))
          (if (not tmp)
              (remhash key etaf-media-probe--poster-pending)
            (condition-case _err
                (etaf-process-make
                 :name "etaf-media-poster"
                 :command (list ffmpeg "-y" "-hide_banner" "-loglevel" "error"
                                "-ss" "0.1" "-i" video-path
                                "-frames:v" "1" "-vf" "scale='min(640,iw)':-2"
                                "-q:v" "5" tmp)
                 :buffer nil
                 :coding 'no-conversion
                 :connection-type 'pipe
                 :noquery t
                 :sentinel
                 (lambda (proc _ev)
                   (when (memq (process-status proc) '(exit signal))
                     (etaf-media-probe--finish-poster proc tmp out dir key))))
              (file-error
               (remhash key etaf-media-probe--poster-pending)
               (etaf-media-probe--safe-delete tmp)))))))))

(defun etaf-media-probe--video-poster (video-path &optional on-ready)
  "Return cached first-frame JPEG poster path for local VIDEO-PATH, or nil.
Never blocks the UI thread: launches one deduplicated async `ffmpeg'
extraction when no cached thumbnail exists and invokes ON-READY on exit."
  (when (and (plist-get (etaf-display-capabilities) :pixels)
             (stringp video-path)
             (file-readable-p video-path)
             (not (file-directory-p video-path)))
    (when-let* ((attrs (file-attributes video-path))
                (mtime (file-attribute-modification-time attrs)))
      (let* ((key (cons (file-truename video-path) mtime))
             (cached (gethash key etaf-media-probe--poster-cache)))
        (if (and cached (file-readable-p cached))
            cached
          (let* ((dir (etaf-media-probe--poster-dir))
                 (out (expand-file-name
                       (format "%s.jpg" (sha1 (format "%s:%S" (car key) mtime)))
                       dir))
                 (ffmpeg (and (not noninteractive)
                              (etaf-media-probe--ffmpeg-exec))))
            (if (file-readable-p out)
                (etaf-media-probe--store-poster key out)
              (when (and (functionp on-ready) ffmpeg)
                (etaf-media-probe--spawn-video-poster
                 ffmpeg video-path key dir out on-ready))
              nil)))))))

(provide 'etaf-media-artwork)
;;; etaf-media-artwork.el ends here
