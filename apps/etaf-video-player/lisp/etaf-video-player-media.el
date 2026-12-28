;;; etaf-video-player-media.el --- Async media metadata, chapters and subtitle discovery -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Non-blocking media inspection for the video player.  Once playback starts,
;; `etaf-video-player-media-probe-async' invokes `ffprobe -of json' once in the
;; background via `etaf-process-run' to collect codec, bitrate, pixel format,
;; audio stream layout, file size and embedded chapters, caching results by
;; target so re-selecting a track stays instant.  This module also discovers
;; all matching external subtitle tracks beside a local video file.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-video-player-subtitle)

(defcustom etaf-video-player-media-extensions
  (delete-dups
   (copy-sequence
    (append etaf-media-video-extensions '("ts") etaf-media-audio-extensions)))
  "File extensions recognized when opening directories or discovering siblings."
  :type '(repeat string)
  :group 'etaf-video-player)

(defconst etaf-video-player--media-cache-limit 256
  "Maximum probed media metadata entries retained in memory.")

(defvar etaf-video-player--media-cache (make-hash-table :test #'equal)
  "Bounded (max 256) cache of detailed media metadata plists keyed by target.")

(defvar etaf-video-player--media-lc (etaf-list-cache-create :interval 300)
  "LRU `etaf-list-cache' backing `etaf-video-player--media-cache'.")

(defvar etaf-video-player--media-lru-keys nil
  "Most-recently-used target order for `etaf-video-player--media-cache'.")

(defun etaf-video-player-media--cache-get (target)
  "Return cached media metadata for TARGET and promote its LRU order."
  (when (stringp target)
    (when-let* ((info (or (gethash target etaf-video-player--media-cache)
                          (car-safe (etaf-list-cache-rows
                                     etaf-video-player--media-lc target)))))
      (setq etaf-video-player--media-lru-keys
            (cons target (delete target etaf-video-player--media-lru-keys)))
      (etaf-list-cache-touch etaf-video-player--media-lc target)
      info)))

(defun etaf-video-player-media--cache-put (target info)
  "Store INFO under TARGET in bounded `etaf-video-player--media-cache'."
  (let ((keys (cons target (delete target etaf-video-player--media-lru-keys))))
    (puthash target info etaf-video-player--media-cache)
    (etaf-list-cache-put etaf-video-player--media-lc target (list info) 1)
    (while (> (length keys) etaf-video-player--media-cache-limit)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (remhash victim etaf-video-player--media-cache)
        (etaf-list-cache-put etaf-video-player--media-lc victim nil 0)))
    (setq etaf-video-player--media-lru-keys keys)
    info))

(defun etaf-video-player-media-format-bytes (bytes)
  "Format integer BYTES as a concise human-readable size string."
  (cond ((not (and (numberp bytes) (> bytes 0))) "—")
        ((>= bytes (* 1024 1024 1024))
         (format "%.2f GB" (/ (float bytes) (* 1024 1024 1024))))
        ((>= bytes (* 1024 1024))
         (format "%.1f MB" (/ (float bytes) (* 1024 1024))))
        ((>= bytes 1024)
         (format "%.0f KB" (/ (float bytes) 1024)))
        (t (format "%d B" (round bytes)))))

(defun etaf-video-player-media-format-bitrate (bps)
  "Format bitrate BPS (bits per second) as Mbps or kbps."
  (cond ((not (and (numberp bps) (> bps 0))) "—")
        ((>= bps 1000000) (format "%.2f Mbps" (/ (float bps) 1000000.0)))
        (t (format "%d kbps" (round (/ (float bps) 1000.0))))))

(defun etaf-video-player-media--number (value)
  "Coerce JSON string or number VALUE to a positive number, or nil."
  (let ((n (cond ((numberp value) value)
                 ((and (stringp value) (string-match-p "\\`[0-9.]+\\'" value))
                  (string-to-number value)))))
    (and (numberp n) (> n 0) n)))

(defun etaf-video-player-media--rate (rate)
  "Parse an ffprobe rational frame rate string like \"60000/1001\"."
  (when (and (stringp rate)
             (string-match "\\`\\([0-9.]+\\)/\\([0-9.]+\\)\\'" rate))
    (let ((num (string-to-number (match-string 1 rate)))
          (den (string-to-number (match-string 2 rate))))
      (when (> den 0) (/ num den)))))

(defun etaf-video-player-media--aspect-label (width height)
  "Return a concise aspect-ratio label for WIDTH × HEIGHT."
  (when (and (numberp width) (numberp height) (> width 0) (> height 0))
    (let ((ratio (/ (float width) height)))
      (cond ((< (abs (- ratio (/ 16.0 9))) 0.04) "16:9")
            ((< (abs (- ratio (/ 4.0 3))) 0.04) "4:3")
            ((< (abs (- ratio (/ 21.0 9))) 0.06) "21:9")
            ((< (abs (- ratio 2.39)) 0.06) "2.39:1")
            ((< (abs (- ratio 1.85)) 0.05) "1.85:1")
            ((< (abs (- ratio (/ 9.0 16))) 0.04) "9:16")
            (t (format "%.2f:1" ratio))))))

(defun etaf-video-player-media--pretty-codec (name)
  "Return a clean display name for ffprobe codec NAME."
  (when (stringp name)
    (pcase (downcase name)
      ("h264" "H.264")
      ((or "hevc" "h265") "H.265")
      ("vp9" "VP9")
      ("av1" "AV1")
      (_ (upcase name)))))

(defun etaf-video-player-media--pretty-format (format-name target)
  "Return a clean container format label from FORMAT-NAME and TARGET."
  (when (stringp format-name)
    (let* ((parts (split-string (downcase format-name) "," t))
           (ext (and (stringp target)
                     (not (string-match-p "\\`https?://" target))
                     (file-name-extension target)))
           (low-ext (and ext (downcase ext))))
      (cond ((and low-ext (member low-ext parts)) (upcase low-ext))
            ((and (equal low-ext "mkv") (member "matroska" parts)) "MKV")
            ((member "mp4" parts) "MP4")
            (t (upcase (car parts)))))))

(defun etaf-video-player-media--tag (tags &rest names)
  "Look up the first non-empty tag matching NAMES (case-insensitively) in TAGS."
  (when (listp tags)
    (catch 'hit
      (dolist (want names)
        (let ((low (downcase want)))
          (dolist (pair tags)
            (when (and (consp pair)
                       (string= (downcase (format "%s" (car pair))) low)
                       (stringp (cdr pair)))
              (let ((trimmed (string-trim (cdr pair))))
                (unless (string-empty-p trimmed)
                  (throw 'hit trimmed)))))))
      nil)))

(defun etaf-video-player-media--attached-pic-p (stream)
  "Return non-nil when ffprobe video STREAM is a static attached picture."
  (eql (alist-get 'attached_pic (alist-get 'disposition stream)) 1))

(defun etaf-video-player-media--parse-json (raw &optional target)
  "Parse ffprobe JSON output RAW into a normalized media metadata plist."
  (let* ((json-object-type 'alist)
         (json-array-type 'list)
         (json-key-type 'symbol)
         (data (condition-case nil
                   (json-read-from-string raw)
                 ((json-error end-of-file) nil))))
    (when (listp data)
      (let* ((fmt (alist-get 'format data))
             (streams (alist-get 'streams data))
             (vstream (cl-find-if (lambda (s)
                                    (and (equal (alist-get 'codec_type s) "video")
                                         (not (etaf-video-player-media--attached-pic-p s))))
                                  streams))
             (picstream (cl-find-if (lambda (s)
                                      (and (equal (alist-get 'codec_type s) "video")
                                           (etaf-video-player-media--attached-pic-p s)))
                                    streams))
             (astream (cl-find-if (lambda (s) (equal (alist-get 'codec_type s) "audio")) streams))
             (audio-only (and astream (null vstream) t))
             (all-tags (append (alist-get 'tags fmt) (alist-get 'tags astream)))
             (tag-title (etaf-video-player-media--tag all-tags "title"))
             (artist (etaf-video-player-media--tag all-tags "artist" "album_artist" "author"))
             (album (etaf-video-player-media--tag all-tags "album"))
             (vcodec (alist-get 'codec_name vstream))
             (vprofile (alist-get 'profile vstream))
             (width (etaf-video-player-media--number (alist-get 'width vstream)))
             (height (etaf-video-player-media--number (alist-get 'height vstream)))
             (fps (or (etaf-video-player-media--rate (alist-get 'avg_frame_rate vstream))
                      (etaf-video-player-media--rate (alist-get 'r_frame_rate vstream))))
             (pix (alist-get 'pix_fmt vstream))
             (cspace (alist-get 'color_space vstream))
             (bitrate (or (etaf-video-player-media--number (alist-get 'bit_rate fmt))
                          (etaf-video-player-media--number (alist-get 'bit_rate vstream))))
             (size (etaf-video-player-media--number (alist-get 'size fmt)))
             (format-name (alist-get 'format_name fmt))
             (acodec (alist-get 'codec_name astream))
             (achannels (etaf-video-player-media--number (alist-get 'channels astream)))
             (alayout (alist-get 'channel_layout astream))
             (arate (etaf-video-player-media--number (alist-get 'sample_rate astream)))
             (abitrate (etaf-video-player-media--number (alist-get 'bit_rate astream)))
             (raw-chapters (alist-get 'chapters data))
             (chapters
              (cl-loop for idx from 0
                       for ch in raw-chapters
                       for start = (or (etaf-video-player-media--number (alist-get 'start_time ch)) 0.0)
                       for end = (or (etaf-video-player-media--number (alist-get 'end_time ch)) start)
                       for tags = (alist-get 'tags ch)
                       for title = (or (alist-get 'title tags)
                                       (format "第 %d 章" (1+ idx)))
                       collect (list :index idx :title (string-trim title)
                                     :start (float start) :end (float end)))))
        (list :audio-only audio-only
              :has-cover-stream (and picstream t)
              :tag-title tag-title
              :artist artist
              :album album
              :video-codec (etaf-video-player-media--pretty-codec vcodec)
              :video-profile (and (stringp vprofile) vprofile)
              :width width :height height
              :aspect-label (etaf-video-player-media--aspect-label width height)
              :fps fps
              :pix-fmt (and (stringp pix) pix)
              :color-space (and (stringp cspace) (not (equal cspace "unknown")) cspace)
              :bitrate bitrate
              :size size
              :format-name (etaf-video-player-media--pretty-format format-name target)
              :audio-codec (etaf-video-player-media--pretty-codec acodec)
              :audio-channels achannels
              :audio-channel-layout (and (stringp alayout) alayout)
              :audio-sample-rate arate
              :audio-bitrate abitrate
              :chapters (sort chapters (lambda (a b)
                                         (< (plist-get a :start) (plist-get b :start)))))))))

(defun etaf-video-player-media-cached (target)
  "Return cached detailed media info for TARGET, or nil."
  (etaf-video-player-media--cache-get target))

(defun etaf-video-player-media--sibling-cover (target)
  "Return readable sibling album-art image file beside local audio TARGET, or nil."
  (when (and (stringp target)
             (not (string-match-p "\\`https?://" target))
             (file-readable-p target))
    (let* ((dir (file-name-directory target))
           (stem (file-name-base target))
           (names (list (concat stem ".jpg") (concat stem ".jpeg") (concat stem ".png")
                        "cover.jpg" "cover.jpeg" "cover.png"
                        "folder.jpg" "front.jpg")))
      (when (and dir (file-directory-p dir))
        (cl-some (lambda (name)
                   (let ((cand (expand-file-name name dir)))
                     (and (file-regular-p cand) (file-readable-p cand) cand)))
                 names)))))

(defun etaf-video-player-media--extract-cover-async (target info callback)
  "Resolve or asynchronously extract album cover art for audio TARGET into INFO."
  (let* ((sibling (etaf-video-player-media--sibling-cover target))
         (attrs (and (null sibling)
                     (plist-get info :has-cover-stream)
                     (stringp target)
                     (not (string-match-p "\\`https?://" target))
                     (file-attributes target)))
         (cache-jpg
          (and attrs
               (expand-file-name
                (format "etaf-vp-cover-%s.jpg"
                        (sha1 (format "%s:%S" target
                                      (file-attribute-modification-time attrs))))
                temporary-file-directory)))
         (existing (or sibling
                       (and cache-jpg
                            (file-readable-p cache-jpg)
                            (> (or (file-attribute-size (file-attributes cache-jpg)) 0) 0)
                            cache-jpg))))
    (cond
     (existing
      (let ((enriched (plist-put (copy-sequence info) :cover existing)))
        (etaf-video-player-media--cache-put target enriched)
        (funcall callback target enriched)))
     ((and cache-jpg (executable-find etaf-video-ffmpeg-program))
      (funcall callback target info)
      (etaf-process-run
       (list (executable-find etaf-video-ffmpeg-program)
             "-hide_banner" "-loglevel" "error" "-y"
             "-i" target "-an" "-c:v" "mjpeg" "-frames:v" "1" cache-jpg)
       :name "etaf-video-player-cover"
       :callback
       (lambda (res)
         (when (and (eq (plist-get res :status) 'exit)
                    (eql (plist-get res :exit) 0)
                    (file-readable-p cache-jpg)
                    (> (or (file-attribute-size (file-attributes cache-jpg)) 0) 0))
           (let ((enriched (plist-put (copy-sequence info) :cover cache-jpg)))
             (etaf-video-player-media--cache-put target enriched)
             (funcall callback target enriched))))))
     (t
      (funcall callback target info)))))

(defun etaf-video-player-media-probe-async (spec http-args callback)
  "Asynchronously probe detailed metadata and chapters for SPEC.
HTTP-ARGS is an optional list of ffmpeg/ffprobe HTTP arguments for URL sources.
CALLBACK is called with (TARGET INFO) once metadata is available (immediately
when cached).  Demo sources and missing `ffprobe' call CALLBACK with nil."
  (let* ((kind (plist-get spec :kind))
         (target (pcase kind
                   ('file (plist-get spec :file))
                   ('url (plist-get spec :url))))
         (cached (etaf-video-player-media--cache-get target))
         (program (and target (not cached)
                       (executable-find etaf-video-ffprobe-program))))
    (cond
     ((null target) (funcall callback nil nil))
     (cached (funcall callback target cached))
     ((null program) (funcall callback target nil))
     (t
      (etaf-process-run
       (append (list program "-v" "error" "-of" "json"
                     "-show_format" "-show_streams" "-show_chapters")
               (when (eq kind 'url) http-args)
               (list target))
       :name "etaf-video-player-probe"
       :callback
       (lambda (result)
         (let ((info (when (and (eq (plist-get result :status) 'exit)
                                (eql (plist-get result :exit) 0)
                                (stringp (plist-get result :output)))
                       (etaf-video-player-media--parse-json (plist-get result :output) target))))
           (if (null info)
               (funcall callback target nil)
             (etaf-video-player-media--cache-put target info)
             (if (plist-get info :audio-only)
                 (etaf-video-player-media--extract-cover-async target info callback)
               (funcall callback target info))))))))))

(defun etaf-video-player-media-chapter-at (chapters position)
  "Return the chapter plist covering POSITION seconds in CHAPTERS, or nil."
  (when (and chapters (numberp position))
    (cl-find-if (lambda (ch)
                  (and (>= position (plist-get ch :start))
                       (< position (plist-get ch :end))))
                chapters)))

(defun etaf-video-player-media-subtitles-for (video-file)
  "Return sorted external subtitle files matching VIDEO-FILE in its directory.
Matches exact stem (`clip.srt') and language-tagged variants (`clip.zh.vtt')."
  (when (and (stringp video-file) (file-readable-p video-file))
    (let* ((expanded (expand-file-name video-file))
           (dir (file-name-directory expanded))
           (stem (file-name-base expanded))
           (stem-prefix (concat stem "."))
           (exts (mapcar #'downcase etaf-video-player-subtitle-extensions)))
      (when (and dir (file-directory-p dir))
        (let ((found
               (cl-loop for path in (directory-files dir t "\\`[^.]")
                        for name = (file-name-nondirectory path)
                        for ext = (file-name-extension path)
                        when (and (file-regular-p path)
                                  (file-readable-p path)
                                  ext
                                  (member (downcase ext) exts)
                                  (or (string= (file-name-base path) stem)
                                      (string-prefix-p stem-prefix name)))
                        collect path)))
          (sort found (lambda (a b)
                        (let ((a-exact (string= (file-name-base a) stem))
                              (b-exact (string= (file-name-base b) stem)))
                          (if (eq a-exact b-exact)
                              (string-lessp a b)
                            a-exact)))))))))

(provide 'etaf-video-player-media)
;;; etaf-video-player-media.el ends here
