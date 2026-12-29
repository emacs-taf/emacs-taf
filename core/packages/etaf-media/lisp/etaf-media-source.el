;;; etaf-media-source.el --- Frame producers for native video -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Source normalization, ffprobe metadata, the ffmpeg argument contract, and
;; the process filter that keeps the newest complete frame.  A producer feeds
;; either fixed-size raw frames (gray or RGB24) or a stream of JPEG images
;; delimited by their SOI and EOI markers.  No buffer or Runtime state lives
;; here; `etaf-media-session' owns the playback state machine.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)

(defvar etaf-video-ffmpeg-program "ffmpeg"
  "Name or absolute path of the ffmpeg executable.
Point it at a wrapper script to add decoder options; ETAF appends the filter
and output arguments described in the manual.")

(defvar etaf-video-ffprobe-program "ffprobe"
  "Name or absolute path of the ffprobe executable.
Missing metadata degrades to documented defaults instead of failing.")

(defconst etaf-video--queue-high-water 18
  "Buffered frame count above which the decoder pauses via SIGSTOP.")

(defconst etaf-video--queue-low-water 8
  "Buffered frame count at or below which a paused decoder resumes.")

(defconst etaf-video--queue-max-frames 36
  "Hard cap on queued frames when POSIX flow control is unavailable.")

(defconst etaf-video--carry-max-bytes (* 16 1024 1024)
  "Maximum buffered incomplete frame bytes kept in `carry' to prevent OOM.")

(defvar etaf-video--active-sources nil
  "Active `etaf-video--source' structs cleaned up on `kill-emacs-hook'.")

(cl-defstruct (etaf-video--source (:constructor etaf-video--source--make))
  "A running frame producer."
  process pipe stderr frame-size carry received dropped
  ended error-text mjpeg-p
  start-pts frame-fps queue queue-tail queue-count flow-paused)

(defun etaf-video--run-lines (program arguments)
  "Run PROGRAM with ARGUMENTS and return stdout lines on exit 0, else nil."
  (when (and (stringp program) (not (string-empty-p program)))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (when (eq 0 (condition-case nil
                        (apply #'etaf-process-call
                               program nil (list t nil) nil arguments)
                      (file-error nil)))
          (split-string (buffer-string) "\r?\n" t))))))

(defun etaf-video--header-pairs (headers)
  "Return HEADERS as a list of (NAME . VALUE) string pairs.
HEADERS is nil, an alist, a hash table, or one string carrying `Name: value'
lines separated by CRLF.  Malformed headers signal `user-error' instead of
reaching a decoder."
  (let ((pairs
         (cond
          ((null headers) nil)
          ((stringp headers)
           (mapcar (lambda (line)
                     (unless (string-match
                              "\\`\\([^:\r\n]+\\):[ \t]*\\([^\r\n]*\\)\\'" line)
                       (user-error "Video header line is malformed: %S" line))
                     (cons (match-string 1 line) (match-string 2 line)))
                   (split-string headers "\r\n" t)))
          ((hash-table-p headers)
           (let (result)
             (maphash (lambda (name value)
                        (push (cons (format "%s" name) (format "%s" value))
                              result))
                      headers)
             (nreverse result)))
          ((listp headers)
           (mapcar (lambda (pair)
                     (unless (and (consp pair)
                                  (stringp (car pair)) (stringp (cdr pair)))
                       (user-error "Video headers must be name and value strings: %S"
                                   pair))
                     (cons (car pair) (cdr pair)))
                   headers))
          (t (user-error "Video headers must be an alist, a hash table or a string: %S"
                         headers)))))
    (dolist (pair pairs)
      (when (or (string-match-p "\\`[ \t]*\\'" (car pair))
                (string-match-p "[[:cntrl:]]" (car pair))
                (string-match-p "[\r\n]" (cdr pair)))
        (user-error "Video header names and values must not contain control characters: %S"
                    pair)))
    pairs))

(defun etaf-video--http-arguments (headers proxy)
  "Return decoder input options for HEADERS and PROXY.
A User-Agent header becomes `-user_agent', so a request carries one
User-Agent instead of ffmpeg's default plus a custom one; the remaining
headers become one `-headers' string.  PROXY is applied with `-http_proxy',
which ffmpeg also uses for HTTPS when no HTTPS-specific proxy is set."
  (let ((user-agent nil) (rest nil))
    (dolist (pair (etaf-video--header-pairs headers))
      (if (string= (downcase (car pair)) "user-agent")
          (setq user-agent (cdr pair))
        (push pair rest)))
    (append
     (when user-agent (list "-user_agent" user-agent))
     (when rest
       (list "-headers"
             (mapconcat (lambda (pair)
                          (format "%s: %s\r\n" (car pair) (cdr pair)))
                        (nreverse rest) "")))
     (when (and (stringp proxy) (> (length proxy) 0))
       (list "-http_proxy" proxy)))))

(defun etaf-video--parse-probe-lines (lines)
  "Parse `ffprobe -of default=nw=1' output LINES into a metadata plist."
  (let ((streams nil)
        (cur nil)
        (duration nil)
        (audio nil))
    (dolist (line lines)
      (when (string-match "\\`\\([^=]+\\)=\\(.+\\)\\'" line)
        (let ((k (match-string 1 line))
              (v (match-string 2 line)))
          (cond
           ((equal k "codec_type")
            (if (and cur (plist-get cur :type))
                (progn
                  (push cur streams)
                  (setq cur (list :type v)))
              (setq cur (plist-put (or cur nil) :type v)))
            (when (equal v "audio")
              (setq audio t)))
           ((equal k "index")
            (when (equal (plist-get cur :type) "audio")
              (setq audio t)))
           ((equal k "DISPOSITION:attached_pic")
            (when (equal v "1")
              (setq cur (plist-put (or cur nil) :attached-pic t))))
           ((equal k "duration")
            (when (and (null duration)
                       (string-match-p "\\`[0-9.]+\\'" v))
              (let ((n (string-to-number v)))
                (when (> n 0) (setq duration n)))))
           ((and (or (null (plist-get cur :type))
                     (equal (plist-get cur :type) "video"))
                 (equal k "width")
                 (null (plist-get cur :width)))
            (when (string-match-p "\\`[0-9.]+\\'" v)
              (let ((n (string-to-number v)))
                (when (> n 0)
                  (setq cur (plist-put (or cur nil) :width n))))))
           ((and (or (null (plist-get cur :type))
                     (equal (plist-get cur :type) "video"))
                 (equal k "height")
                 (null (plist-get cur :height)))
            (when (string-match-p "\\`[0-9.]+\\'" v)
              (let ((n (string-to-number v)))
                (when (> n 0)
                  (setq cur (plist-put (or cur nil) :height n))))))
           ((and (or (null (plist-get cur :type))
                     (equal (plist-get cur :type) "video"))
                 (equal k "r_frame_rate")
                 (null (plist-get cur :rate)))
            (when (string-match "\\`\\([0-9.]+\\)/\\([0-9.]+\\)\\'" v)
              (let ((frames (string-to-number (match-string 1 v)))
                    (seconds (string-to-number (match-string 2 v))))
                (when (and (> frames 0) (> seconds 0))
                  (setq cur (plist-put (or cur nil)
                                       :rate (/ frames seconds)))))))))))
    (when cur
      (unless (plist-get cur :type)
        (when (or (plist-get cur :width) (plist-get cur :height))
          (setq cur (plist-put cur :type "video"))))
      (push cur streams))
    (setq streams (nreverse streams))
    (let* ((dyn-video (cl-find-if (lambda (s)
                                    (and (equal (plist-get s :type) "video")
                                         (not (plist-get s :attached-pic))))
                                  streams))
           (pic-video (cl-find-if (lambda (s)
                                    (and (equal (plist-get s :type) "video")
                                         (plist-get s :attached-pic)))
                                  streams))
           (chosen (or dyn-video pic-video))
           (audio-only (and audio (null dyn-video) (null pic-video) t))
           (attached-pic (and (null dyn-video) pic-video t)))
      (append (list :width (plist-get chosen :width)
                    :height (plist-get chosen :height)
                    :duration duration
                    :fps (and dyn-video (plist-get dyn-video :rate))
                    :audio (and audio t))
              (when audio-only (list :audio-only t))
              (when attached-pic (list :attached-pic t))))))

(defun etaf-video--probe (target &optional headers proxy)
  "Return TARGET's metadata plist from a single ffprobe invocation, or nil.
TARGET is a local file name or an HTTP(S) URL.  HEADERS and PROXY are the
network options `etaf-video--http-arguments' builds; they apply when TARGET
is a URL.  The result holds `:width', `:height', `:fps', `:duration' and
`:audio' (plus `:audio-only' or `:attached-pic' for audio files), each nil
when the source does not report it."
  (when-let* ((program (executable-find etaf-video-ffprobe-program)))
    (let* ((input (append (if (etaf-video--url-p target)
                              (etaf-video--http-arguments headers proxy)
                            nil)
                          (list target)))
           (lines (etaf-video--run-lines
                   program
                   (append '("-v" "error"
                             "-show_entries"
                             "stream=codec_type,width,height,r_frame_rate:stream_disposition=attached_pic:format=duration"
                             "-of" "default=nw=1")
                           input))))
      (etaf-video--parse-probe-lines lines))))

(defun etaf-video--url-p (source)
  "Return non-nil when SOURCE is an HTTP or HTTPS URL string."
  (and (stringp source)
       (string-match-p "\\`https?://[^[:space:]]+\\'" source)))

(defun etaf-video--build-probed-spec
    (source kind file url audio-url headers proxy skip-remote-probe)
  "Probe (when needed) and assemble normalized spec plist for SOURCE."
  (let* ((probe (and (or (eq kind 'file)
                         (and (eq kind 'url) (not skip-remote-probe)))
                     (etaf-video--probe (or file url)
                                        (and (eq kind 'url) headers)
                                        (and (eq kind 'url) proxy))))
         (url-ext (and (eq kind 'url) (stringp url)
                       (file-name-extension (car (split-string url "[?#]")))))
         (audio-only
          (cond
           ((and (consp source) (plist-member source :audio-only))
            (and (plist-get source :audio-only) t))
           ((and probe (plist-get probe :audio-only)) t)
           ((and (eq kind 'url) skip-remote-probe url-ext
                 (not (and (consp source)
                           (or (plist-get source :width)
                               (plist-get source :height))))
                 (member (downcase url-ext)
                         '("mp3" "wav" "ogg" "opus" "flac" "m4a" "aac")))
            t)))
         (attached-pic
          (and (not audio-only)
               (if (and (consp source) (plist-member source :attached-pic))
                   (and (plist-get source :attached-pic) t)
                 (and probe (plist-get probe :attached-pic) t))))
         (width (or (and (memq kind '(file url)) (plist-get probe :width))
                    (and (consp source) (plist-get source :width))
                    (if (and (eq kind 'url) skip-remote-probe) 1280 640)))
         (height (or (and (memq kind '(file url)) (plist-get probe :height))
                     (and (consp source) (plist-get source :height))
                     (if (and (eq kind 'url) skip-remote-probe) 720 360)))
         (duration (or (and (memq kind '(file url)) (plist-get probe :duration))
                       (and (consp source) (plist-get source :duration))
                       (and (eq kind 'demo) 30)))
         (fps (or (and (memq kind '(file url)) (plist-get probe :fps))
                  (and (consp source) (plist-get source :fps))
                  (and (eq kind 'demo) 30)
                  (if (and (eq kind 'url) skip-remote-probe) 30 25)))
         (audio (if (eq kind 'demo)
                    nil
                  (or audio-url
                      audio-only
                      (and probe (plist-get probe :audio))
                      (and (consp source) (plist-get source :audio))
                      (and (eq kind 'url) skip-remote-probe)))))
    (append
     (list :kind kind
           :file file
           :url url
           :target (or file url)
           :audio-url audio-url
           :audio-target (or audio-url file url)
           :headers headers
           :proxy proxy
           :width width
           :height height
           :duration duration
           :fps fps
           :audio (and audio t))
     (when audio-only
       (list :audio-only t))
     (when attached-pic
       (list :attached-pic t))
     (when (and (consp source)
                (numberp (plist-get source :start))
                (>= (plist-get source :start) 0))
       (list :start (plist-get source :start))))))

(cl-defun etaf-video--normalize-source (source &optional skip-remote-probe)
  "Return SOURCE as a normalized plist, or signal `user-error'.
SOURCE is nil for the built-in demo, a file name or HTTP(S) URL string, or a
plist:

  (:file PATH)   a local video file; ffprobe supplies its metadata
  (:url URL)     an HTTP(S) video stream decoded directly by ffmpeg
  (:demo)        a generated 30 second test pattern, no file needed

A plist that already carries `:kind' is treated as authoritative metadata, as
returned by `etaf-video-source-info', so callers that probed once can mount
without another probe.

A local file name is expanded with `expand-file-name', so a name that starts
with `~' or is relative to `default-directory' reaches the decoders as an
absolute name; `:file' and `:target' hold that expanded name.

A source may split its video and audio into separate HTTP(S) streams with
`:audio-url'; the audio sidecar then opens that URL while ffmpeg decodes the
video URL.  `:headers' (an alist, a hash table or one `Name: value' string)
and `:proxy' (an HTTP(S) proxy URL) are applied to every request both
decoders make.

The result holds `:kind', `:file', `:url', `:target', `:audio-url',
`:audio-target' (the stream the audio sidecar opens), `:headers', `:proxy',
`:width', `:height', `:duration', `:fps' (source rate) and `:audio' (whether
the source reports an audio stream; a present `:audio-url' implies one)."
  (let (kind file url audio-url headers proxy)
    (cond ((and (consp source) (plist-member source :kind))
           (setq kind (plist-get source :kind)
                 file (plist-get source :file)
                 url (plist-get source :url)
                 audio-url (plist-get source :audio-url)
                 headers (plist-get source :headers)
                 proxy (plist-get source :proxy))
           (unless (memq kind '(file url demo))
             (user-error "Unsupported etaf-video source kind: %S" kind)))
          ((null source) (setq kind 'demo))
          ((etaf-video--url-p source) (setq kind 'url url source))
          ((stringp source) (setq kind 'file file source))
          ((and (consp source) (eq (car source) :demo)) (setq kind 'demo))
          ((and (consp source) (plist-get source :demo)) (setq kind 'demo))
          ((and (consp source) (plist-get source :url))
           (setq kind 'url url (plist-get source :url)
                 audio-url (plist-get source :audio-url)
                 headers (plist-get source :headers)
                 proxy (plist-get source :proxy)))
          ((and (consp source) (plist-get source :file))
           (setq kind 'file file (plist-get source :file)
                 audio-url (plist-get source :audio-url)
                 headers (plist-get source :headers)
                 proxy (plist-get source :proxy)))
          (t (user-error "Unsupported etaf-video source: %S" source)))
    (when (and (eq kind 'file) (stringp file))
      ;; `read-file-name' hands back names unexpanded, and the decoders are
      ;; external programs that never expand `~' or resolve relative names.
      ;; Resolve once here so every decoder gets the same absolute name.
      (setq file (expand-file-name file)))
    (when (eq kind 'file)
      (unless (and (stringp file) (file-readable-p file))
        (user-error "Video file is not readable: %S" file)))
    (when (eq kind 'url)
      (unless (etaf-video--url-p url)
        (user-error "Video URL must be http or https: %S" url)))
    (when (and audio-url (not (etaf-video--url-p audio-url)))
      (user-error "Video audio URL must be http or https: %S" audio-url))
    (when (and proxy (not (etaf-video--url-p proxy)))
      (user-error "Video proxy must be an http or https URL: %S" proxy))
    (when headers
      (etaf-video--header-pairs headers))
    (if (and (consp source) (plist-member source :kind))
        (append
         (list :kind kind
               :file file
               :url url
               :target (or file url)
               :audio-url audio-url
               :audio-target (or audio-url file url)
               :headers headers
               :proxy proxy
               :width (plist-get source :width)
               :height (plist-get source :height)
               :duration (plist-get source :duration)
               :fps (plist-get source :fps)
               :audio (and (or (plist-get source :audio) audio-url) t))
         (when (plist-get source :audio-only)
           (list :audio-only t))
         (when (and (not (plist-get source :audio-only))
                    (plist-get source :attached-pic))
           (list :attached-pic t))
         (when (and (numberp (plist-get source :start))
                    (>= (plist-get source :start) 0))
           (list :start (plist-get source :start))))
      (etaf-video--build-probed-spec
       source kind file url audio-url headers proxy skip-remote-probe))))

;;;###autoload
(defun etaf-video-source-info (source)
  "Return SOURCE's normalized playback metadata as a plist.

SOURCE is nil for the built-in demo, a local file name, an HTTP(S) URL, or a
plist accepted by the `etaf-video' Component (`:file', `:url' or `:demo',
optionally `:audio-url', `:headers' and `:proxy').  A local file name may
start with `~' or be relative to `default-directory'; it is expanded with
`expand-file-name', and `:file' and `:target' hold the absolute name.
The result holds `:kind', `:file', `:url', `:target', `:audio-url',
`:audio-target', `:headers', `:proxy', `:width', `:height', `:duration',
`:fps' (source rate) and `:audio' (whether the source reports an audio
stream; a present `:audio-url' implies one).  Values come from ffprobe when
it runs; a missing ffprobe keeps documented defaults.  Unsupported sources,
unreadable files and malformed network options signal `user-error'.  Each
call probes the source; the result is authoritative metadata that can be
passed back as the Component's `:src' without another probe, so an
application that resizes or restarts a video keeps them."
  (etaf-video--normalize-source source))

(defun etaf-video--ffmpeg-arguments (spec format width height speed start &optional fps)
  "Return ffmpeg arguments for SPEC producing FORMAT frames.
WIDTH and HEIGHT are the frame dimensions (pixels for raw and JPEG output).
SPEED is the `-readrate' factor, START the seek position in seconds and
optional FPS enforces constant-frame-rate output so frame N carries exact
presentation timestamp START + N / FPS."
  (append (list "-hide_banner" "-loglevel" "error")
          (when (and (numberp start) (> start 0))
            (list "-ss" (number-to-string start)))
          (list "-readrate" (number-to-string speed))
          (pcase (plist-get spec :kind)
            ('file (list "-i" (plist-get spec :file)))
            ('url (append (etaf-video--http-arguments (plist-get spec :headers)
                                                      (plist-get spec :proxy))
                          (list "-reconnect" "1" "-reconnect_streamed" "1"
                                "-reconnect_delay_max" "5"
                                "-i" (plist-get spec :url))))
            ('demo (list "-f" "lavfi" "-i" "testsrc2=size=640x360:rate=30" "-t" "30"))
            (_ (user-error "Cannot build ffmpeg arguments for %S" spec)))
          (when (and (numberp fps) (> fps 0))
            (list "-r" (format "%.6g" (float fps))))
          (pcase format
            ('mjpeg
             (list "-vf" (format "scale=%d:%d:flags=lanczos" width height)
                   "-q:v" "3"
                   "-f" "image2pipe" "-c:v" "mjpeg" "-"))
            ('rgb24
             (list "-vf" (format "scale=%d:%d:flags=area" width height)
                   "-f" "rawvideo" "-pix_fmt" "rgb24" "-"))
            (_
             (list "-vf" (format "scale=%d:%d:flags=area" width height)
                   "-f" "rawvideo" "-pix_fmt" "gray" "-")))))

(defun etaf-video--source-pause-flow (source)
  "Temporarily stop SOURCE's decoder process when the frame queue is full."
  (when (and (not (etaf-video--source-flow-paused source))
             (not (memq system-type '(windows-nt ms-dos))))
    (let ((proc (etaf-video--source-process source)))
      (when (process-live-p proc)
        (condition-case nil
            (signal-process proc 'SIGSTOP)
          (file-error nil))
        (setf (etaf-video--source-flow-paused source) t)))))

(defun etaf-video--source-resume-flow (source)
  "Resume SOURCE's decoder process after queue backpressure drains."
  (when (etaf-video--source-flow-paused source)
    (setf (etaf-video--source-flow-paused source) nil)
    (let ((proc (etaf-video--source-process source)))
      (when (process-live-p proc)
        (condition-case nil
            (signal-process proc 'SIGCONT)
          (file-error nil))))))

(defun etaf-video--source-enqueue (source frame)
  "Append FRAME with its exact media PTS to SOURCE's bounded presentation queue."
  (let* ((idx (etaf-video--source-received source))
         (fps (max 1.0 (float (or (etaf-video--source-frame-fps source) 30))))
         (pts (+ (float (or (etaf-video--source-start-pts source) 0.0))
                 (/ (float idx) fps)))
         (cell (list (cons pts frame))))
    (cl-incf (etaf-video--source-received source))
    (if (etaf-video--source-queue-tail source)
        (setcdr (etaf-video--source-queue-tail source) cell)
      (setf (etaf-video--source-queue source) cell))
    (setf (etaf-video--source-queue-tail source) cell)
    (cl-incf (etaf-video--source-queue-count source))
    (while (> (etaf-video--source-queue-count source) etaf-video--queue-max-frames)
      (setf (etaf-video--source-queue source) (cdr (etaf-video--source-queue source)))
      (cl-decf (etaf-video--source-queue-count source))
      (cl-incf (etaf-video--source-dropped source))
      (unless (etaf-video--source-queue source)
        (setf (etaf-video--source-queue-tail source) nil)))))

(defun etaf-video--mjpeg-scan-entropy (data pos len)
  "Scan entropy-coded JPEG data in DATA from POS up to LEN.
Returns the index of the next non-stuffed, non-RST marker byte after 0xFF,
or nil when the current chunk is incomplete."
  (let ((found nil)
        (done nil))
    (while (and (not done) (< pos len))
      (let ((ff (string-search "\xff" data pos)))
        (if (null ff)
            (setq done t)
          (setq pos (1+ ff))
          (while (and (< pos len) (= (aref data pos) #xff))
            (setq pos (1+ pos)))
          (if (>= pos len)
              (setq done t)
            (let ((m (aref data pos)))
              (if (or (= m #x00) (<= #xd0 m #xd7))
                  (setq pos (1+ pos))
                (setq found pos
                      done t)))))))
    found))

(defun etaf-video--mjpeg-find-frame-end (data soi)
  "Return exclusive end index of the JPEG frame starting at SOI in DATA.
Parses JPEG marker segments so EXIF/APP embedded thumbnails never truncate a
frame prematurely.  Returns nil when incomplete, or `malformed' when bytes
at SOI are not a valid JPEG marker sequence."
  (let ((len (length data))
        (pos (+ soi 2))
        (result nil)
        (done nil))
    (while (and (not done) (< pos len))
      (if (/= (aref data pos) #xff)
          (setq result 'malformed done t)
        (while (and (< pos len) (= (aref data pos) #xff))
          (setq pos (1+ pos)))
        (if (>= pos len)
            (setq done t)
          (let ((m (aref data pos)))
            (setq pos (1+ pos))
            (cond
             ((= m #xd9)
              (setq result pos done t))
             ((or (= m #x00) (= m #x01) (<= #xd0 m #xd8))
              nil)
             ((> (+ pos 2) len)
              (setq done t))
             (t
              (let ((seg-len (+ (ash (aref data pos) 8) (aref data (1+ pos)))))
                (cond
                 ((< seg-len 2)
                  (setq result 'malformed done t))
                 ((> (+ pos seg-len) len)
                  (setq done t))
                 (t
                  (setq pos (+ pos seg-len))
                  (when (= m #xda)
                    (let ((next-marker (etaf-video--mjpeg-scan-entropy data pos len)))
                      (if (null next-marker)
                          (setq done t)
                        ;; Position right at the 0xFF preceding the next marker.
                        (setq pos (1- next-marker))))))))))))))
    result))

(defun etaf-video--source-trim-carry (source data)
  "Cap incomplete buffered DATA in SOURCE to `etaf-video--carry-max-bytes'."
  (if (<= (length data) etaf-video--carry-max-bytes)
      data
    (cl-incf (etaf-video--source-dropped source))
    (if (etaf-video--source-mjpeg-p source)
        (let* ((start (- (length data) etaf-video--carry-max-bytes))
               (soi (string-search "\xff\xd8" data start)))
          (cond
           (soi (substring data soi))
           ((and (> (length data) 0) (= (aref data (1- (length data))) #xff))
            "\xff")
           (t "")))
      (let ((size (max 1 (etaf-video--source-frame-size source))))
        (if (>= size etaf-video--carry-max-bytes)
            ""
          (substring data (- (length data) (min (length data) (1- size)))))))))

(defun etaf-video--source-filter (process chunk)
  "Accumulate CHUNK into complete timestamped frames in SOURCE's queue.
Raw frames are cut at their fixed byte length; JPEG frames are complete images
parsed by JPEG marker segments (skipping EXIF/APP lengths safely).  Flow
control pauses the decoder once the lookahead queue reaches
`etaf-video--queue-high-water'."
  (let ((source (process-get process 'etaf-video-source)))
    (when source
      (let ((data (concat (etaf-video--source-carry source) chunk)))
        (if (etaf-video--source-mjpeg-p source)
            (let ((soi (string-search "\xff\xd8" data))
                  (keep-going t))
              (while (and keep-going soi)
                (when (> soi 0)
                  (setq data (substring data soi)
                        soi 0))
                (let ((end (etaf-video--mjpeg-find-frame-end data 0)))
                  (cond
                   ((integerp end)
                    (etaf-video--source-enqueue source (substring data 0 end))
                    (setq data (substring data end)
                          soi (string-search "\xff\xd8" data)))
                   ((eq end 'malformed)
                    (cl-incf (etaf-video--source-dropped source))
                    (setq data (substring data 2)
                          soi (string-search "\xff\xd8" data)))
                   (t
                    (setq keep-going nil)))))
              (when (and (null soi) (> (length data) 1))
                (setq data (if (= (aref data (1- (length data))) #xff) "\xff" ""))))
          (let ((size (etaf-video--source-frame-size source)))
            (while (>= (length data) size)
              (etaf-video--source-enqueue source (substring data 0 size))
              (setq data (substring data size)))))
        (setf (etaf-video--source-carry source)
              (etaf-video--source-trim-carry source data))
        (when (>= (etaf-video--source-queue-count source) etaf-video--queue-high-water)
          (etaf-video--source-pause-flow source))))))

(defun etaf-video--source-stderr-text (source)
  "Return trimmed stderr output recorded for SOURCE, or nil."
  (let* ((buf (etaf-video--source-stderr source))
         (text (if (and buf (buffer-live-p buf))
                   (with-current-buffer buf
                     (string-trim (buffer-substring-no-properties
                                   (point-min) (point-max))))
                 "")))
    (unless (string-empty-p text) text)))

(defun etaf-video--source-sentinel (process _event)
  "Mark PROCESS's source ended when the producer really terminated.
Stop and continue events leave the producer running and are ignored."
  (let ((source (process-get process 'etaf-video-source)))
    (when (and source (not (process-live-p process)))
      (setq etaf-video--active-sources (delq source etaf-video--active-sources))
      (setf (etaf-video--source-ended source) t)
      (let ((code (condition-case nil (process-exit-status process) (error nil))))
        (when (and (numberp code) (not (zerop code)))
          (setf (etaf-video--source-error-text source)
                (or (etaf-video--source-stderr-text source)
                    (format "Decoder exited with status %d" code))))))))

(cl-defun etaf-video--source-start (spec format width height &key speed start fps)
  "Start a producer for normalized SPEC, FORMAT, WIDTH and HEIGHT.
SPEED defaults to 1, START to 0 and FPS to the source's rate.  Return the new
source; a missing ffmpeg signals `user-error' before any process exists."
  (let* ((program (or (executable-find etaf-video-ffmpeg-program)
                      (user-error "ffmpeg is not available: %s"
                                  etaf-video-ffmpeg-program)))
         (out-fps (or fps (plist-get spec :fps) 30)))
    (etaf-video--source-start-pipe
     spec program format width height speed start out-fps)))

(cl-defun etaf-video--source-start-pipe (spec program format width height speed start &optional fps)
  "Start a producer whose stdout is read by the Emacs frame filter."
  (let* ((mjpeg (eq format 'mjpeg))
         (frame-size (pcase format
                       ('rgb24 (* width height 3))
                       ('mjpeg 0)
                       (_ (* width height))))
         (pipe (generate-new-buffer " *etaf-video pipe*"))
         (stderr (generate-new-buffer " *etaf-video stderr*"))
         (process (etaf-process-make
                   :name "etaf-video"
                   :command (cons program
                                  (etaf-video--ffmpeg-arguments
                                   spec format width height (or speed 1)
                                   (or start 0) fps))
                   :buffer pipe
                   :stderr stderr
                   :coding '(no-conversion . no-conversion)
                   :connection-type 'pipe
                   :noquery t
                   :filter #'etaf-video--source-filter
                   :sentinel #'etaf-video--source-sentinel)))
    (when-let* ((err-proc (get-buffer-process stderr)))
      (set-process-sentinel err-proc #'ignore)
      (set-process-query-on-exit-flag err-proc nil))
    (let ((source (etaf-video--source--make
                   :process process :pipe pipe :stderr stderr
                   :frame-size frame-size
                   :start-pts (float (or start 0))
                   :frame-fps (float (or fps 30))
                   :queue nil :queue-tail nil :queue-count 0 :flow-paused nil
                   :carry "" :received 0 :dropped 0
                   :mjpeg-p mjpeg)))
      (process-put process 'etaf-video-source source)
      (push source etaf-video--active-sources)
      source)))

(defun etaf-video--source-peek-pts (source)
  "Return the presentation timestamp of SOURCE's oldest queued frame, or nil."
  (when-let* ((head (car (etaf-video--source-queue source))))
    (car head)))

(defun etaf-video--source-has-frames-p (source)
  "Return non-nil when SOURCE holds at least one unpresented frame."
  (and source (consp (etaf-video--source-queue source))))

(defun etaf-video--source-pop (source)
  "Pop and return `(PTS . FRAME)' from SOURCE's queue, resuming flow if low."
  (when-let* ((cell (etaf-video--source-queue source)))
    (setf (etaf-video--source-queue source) (cdr cell))
    (cl-decf (etaf-video--source-queue-count source))
    (unless (etaf-video--source-queue source)
      (setf (etaf-video--source-queue-tail source) nil))
    (when (<= (etaf-video--source-queue-count source) etaf-video--queue-low-water)
      (etaf-video--source-resume-flow source))
    (car cell)))

(defun etaf-video--source-claim-for-clock (source clock)
  "Pop and return `(PTS . FRAME)' for the newest queued frame at or before CLOCK.
Earlier overdue frames are dropped so presentation catches up cleanly after
jitter; future frames stay queued until CLOCK reaches them."
  (let ((chosen nil))
    (while (and (etaf-video--source-queue source)
                (<= (caar (etaf-video--source-queue source)) clock))
      (when chosen
        (cl-incf (etaf-video--source-dropped source)))
      (setq chosen (etaf-video--source-pop source)))
    chosen))

(defun etaf-video--source-close (source)
  "Terminate SOURCE's producer and release its pipe and stderr buffers."
  (setq etaf-video--active-sources (delq source etaf-video--active-sources))
  (etaf-video--source-resume-flow source)
  (let ((process (etaf-video--source-process source)))
    (when (process-live-p process) (delete-process process)))
  (setf (etaf-video--source-queue source) nil
        (etaf-video--source-queue-tail source) nil
        (etaf-video--source-queue-count source) 0)
  (when (buffer-live-p (etaf-video--source-pipe source))
    (kill-buffer (etaf-video--source-pipe source)))
  (when-let* ((stderr (etaf-video--source-stderr source)))
    (when-let* ((err-proc (get-buffer-process stderr)))
      (when (process-live-p err-proc) (delete-process err-proc)))
    (when (buffer-live-p stderr)
      (kill-buffer stderr))))

(defun etaf-video--cleanup-sources-on-exit ()
  "Resume and terminate any active or SIGSTOPped ffmpeg decoders on Emacs exit."
  (dolist (source (copy-sequence etaf-video--active-sources))
    (etaf-video--source-close source))
  (setq etaf-video--active-sources nil))

(add-hook 'kill-emacs-hook #'etaf-video--cleanup-sources-on-exit)

(provide 'etaf-media-source)
;;; etaf-media-source.el ends here
