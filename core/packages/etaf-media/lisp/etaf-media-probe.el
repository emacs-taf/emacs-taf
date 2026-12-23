;;; etaf-media-probe.el --- Unified media classification, probing and sizing -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Single source of truth for media classification (`image', `animation',
;; `video', `audio'), pure-Elisp binary header inspection (PNG/APNG,
;; GIF87a/GIF89a frame count and per-frame delays, WebP VP8/VP8L/VP8X ANIM,
;; JPEG SOF, SVG width/height/viewBox), bounded stat-validated probe caching,
;; and pixel-to-character-cell grid fitting.
;;
;; All image and animation probing runs without starting subprocesses or
;; requiring a graphical display, so headless tests, terminals and graphical
;; frames classify and size media identically.  Remote HTTP(S) URLs never
;; perform network I/O during probing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-source)

(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function clear-image-cache "image.c" (&optional filter))
(declare-function etaf-video-mpv-available-p "etaf-media-mpv" ())
(defvar etaf-video-ffmpeg-program)
(defvar etaf-video-ffplay-program)

(defconst etaf-media-image-extensions
  '("png" "jpg" "jpeg" "gif" "webp" "bmp" "svg" "tif" "tiff" "avif" "ico")
  "File extensions recognized as static or animated images.")

(defconst etaf-media-video-extensions
  '("mp4" "mov" "m4v" "webm" "avi" "mkv" "ogv" "mpg" "mpeg" "wmv" "flv" "3gp")
  "File extensions recognized as video media.")

(defconst etaf-media-audio-extensions
  '("mp3" "wav" "ogg" "opus" "flac" "m4a" "aac")
  "File extensions recognized as audio media.")

(defconst etaf-media-probe--cache-limit 256
  "Maximum cached local media probe entries retained per Emacs process.")

(defconst etaf-media-probe--gif-full-scan-bytes (* 4 1024 1024)
  "Maximum GIF size scanned completely for per-frame delays during probing.
Larger GIFs still scan until the second frame to classify as `animation'.")

(defconst etaf-media-probe--gif-min-delay 0.02
  "Minimum GIF frame delay in seconds before clamping to browser default.")

(defconst etaf-media-probe--gif-default-delay 0.1
  "Default GIF frame delay in seconds when delay is omitted or below minimum.")

(defvar etaf-media-probe--cache (make-hash-table :test #'equal)
  "Media probe cache keyed by `(TRUENAME SIZE MTIME KIND-HINT)'.")

(defun etaf-media--remote-url-p (source)
  "Return non-nil when SOURCE is a remote URL (not local path or `file://')."
  (and (stringp source)
       (not (string-match-p "\\`file://" (downcase source)))
       (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]+:" source)))

(defun etaf-media--local-path (source)
  "Return local filesystem path for SOURCE, or nil when SOURCE is remote."
  (when (and (stringp source)
             (not (string-empty-p source))
             (not (etaf-media--remote-url-p source)))
    (expand-file-name
     (if (string-match-p "\\`file://" (downcase source))
         (substring source 7)
       source))))

(defun etaf-media--source-extension (source)
  "Return lowercase extension of path or URL SOURCE, stripping query/fragment."
  (when (stringp source)
    (let* ((clean (car (split-string (string-trim source) "[?#]")))
           (ext (file-name-extension clean)))
      (if ext (downcase ext) ""))))

(defun etaf-media--svg-header (path)
  "Return SVG pixel size `(WIDTH . HEIGHT)' from PATH's header, or nil."
  (when (and (stringp path) (file-readable-p path))
    (condition-case nil
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally path nil 0 4096)
          (goto-char (point-min))
          (let ((case-fold-search t))
            (when (re-search-forward "<svg\\b[^>]*>" nil t)
              (let* ((tag (match-string-no-properties 0))
                     (width (and (string-match
                                  "\\bwidth=[\"']\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:px\\)?[\"']"
                                  tag)
                                 (string-to-number (match-string 1 tag))))
                     (height (and (string-match
                                   "\\bheight=[\"']\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:px\\)?[\"']"
                                   tag)
                                  (string-to-number (match-string 1 tag))))
                     (vb (when (string-match
                                "\\bviewbox=[\"'][ \t]*[-+0-9.eE]+[ \t,]+[-+0-9.eE]+[ \t,]+\\([0-9.eE]+\\)[ \t,]+\\([0-9.eE]+\\)[ \t]*[\"']"
                                tag)
                           (cons (string-to-number (match-string 1 tag))
                                 (string-to-number (match-string 2 tag)))))
                     (vb-w (and vb (> (car vb) 0) (car vb)))
                     (vb-h (and vb (> (cdr vb) 0) (cdr vb))))
                (cond
                 ((and width height (> width 0) (> height 0))
                  (cons (round width) (round height)))
                 ((and width (> width 0) vb-w vb-h)
                  (cons (round width) (round (* vb-h (/ (float width) vb-w)))))
                 ((and height (> height 0) vb-w vb-h)
                  (cons (round (* vb-w (/ (float height) vb-h))) (round height)))
                 ((and vb-w vb-h)
                  (cons (round vb-w) (round vb-h))))))))
      (file-error nil))))

(defun etaf-media--scan-gif-buffer (size stop-after-two)
  "Parse GIF dimensions, frame count, delays and alpha in current unibyte buffer.
SIZE is the buffer size in bytes.  When STOP-AFTER-TWO is non-nil, stop
scanning as soon as two image frames are observed."
  (when (and (>= size 13)
             (member (buffer-substring-no-properties 1 7) '("GIF87a" "GIF89a")))
    (let* ((w (+ (char-after 7) (ash (char-after 8) 8)))
           (h (+ (char-after 9) (ash (char-after 10) 8)))
           (packed (char-after 11))
           (pos 14)
           (frames 0)
           (delays nil)
           (pending-delay nil)
           (pending-gce nil)
           (prev-disposal 0)
           (has-alpha nil)
           (done nil))
      ;; Skip Global Color Table when present.
      (when (not (zerop (logand packed #x80)))
        (setq pos (+ pos (* 3 (ash 1 (1+ (logand packed #x07)))))))
      (while (and (not done) (<= pos size))
        (let ((marker (char-after pos)))
          (cond
           ;; Trailer
           ((= marker #x3b)
            (setq done t))
           ;; Image Descriptor
           ((= marker #x2c)
            (if (> (+ pos 10) size)
                (setq done t)
              (let* ((ipacked (char-after (+ pos 9)))
                     (next (+ pos 10))
                     (trans (and pending-gce (not (zerop (logand pending-gce 1)))))
                     (disp (if pending-gce (logand (ash pending-gce -2) 7) 0)))
                (when (and trans (or (zerop frames) (= prev-disposal 2)))
                  (setq has-alpha t))
                (when (not (zerop (logand ipacked #x80)))
                  (setq next (+ next (* 3 (ash 1 (1+ (logand ipacked #x07)))))))
                ;; Skip LZW minimum code size byte and image data sub-blocks.
                (setq next (1+ next))
                (while (and (<= next size) (> (char-after next) 0))
                  (setq next (+ next 1 (char-after next))))
                (setq pos (1+ next))
                (cl-incf frames)
                (let ((delay (if (and (numberp pending-delay)
                                      (>= pending-delay etaf-media-probe--gif-min-delay))
                                 pending-delay
                               etaf-media-probe--gif-default-delay)))
                  (push delay delays))
                (setq prev-disposal disp
                      pending-delay nil
                      pending-gce nil)
                (when (and stop-after-two (>= frames 2))
                  (setq done t)))))
           ;; Extension Introducer
           ((= marker #x21)
            (if (> (+ pos 2) size)
                (setq done t)
              (let ((label (char-after (1+ pos)))
                    (next (+ pos 2)))
                ;; Graphic Control Extension (0xF9): block size 4,
                ;; packed byte at +1 (bit 0 = transparent, bits 2..4 = disposal),
                ;; delay LE16 at +2..+3.
                (when (and (= label #xf9)
                           (<= (+ next 4) size)
                           (= (char-after next) 4))
                  (setq pending-gce (char-after (1+ next)))
                  (let ((cs (+ (char-after (+ next 2))
                               (ash (char-after (+ next 3)) 8))))
                    (setq pending-delay (/ (float cs) 100.0))))
                ;; Skip extension sub-blocks.
                (while (and (<= next size) (> (char-after next) 0))
                  (setq next (+ next 1 (char-after next))))
                (setq pos (1+ next)))))
           ;; Unknown or padding byte: advance safely.
           (t
            (setq pos (1+ pos))))))
      (let* ((animated (> frames 1))
             (delay-vec (and animated (not stop-after-two)
                             (vconcat (nreverse delays))))
             (duration (when delay-vec
                         (cl-loop for d across delay-vec sum d))))
        (list :width (and (> w 0) w)
              :height (and (> h 0) h)
              :animated animated
              :has-alpha (and has-alpha t)
              :frame-count (unless stop-after-two (max 1 frames))
              :delays delay-vec
              :duration duration)))))

(defun etaf-media--scan-gif-file (path)
  "Scan local GIF file PATH completely for exact frame count, delays and alpha."
  (when (and (stringp path) (file-readable-p path) (not (file-directory-p path)))
    (condition-case nil
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally path)
          (etaf-media--scan-gif-buffer (buffer-size) nil))
      (file-error nil))))

(defun etaf-media--scan-png-buffer (size)
  "Parse PNG width, height and optional APNG `acTL' chunk in current buffer.
SIZE is the unibyte buffer size in bytes."
  (when (and (>= size 24)
             (equal (buffer-substring-no-properties 1 9) "\x89PNG\r\n\x1a\n"))
    (let ((w (+ (ash (char-after 17) 24) (ash (char-after 18) 16)
                (ash (char-after 19) 8) (char-after 20)))
          (h (+ (ash (char-after 21) 24) (ash (char-after 22) 16)
                (ash (char-after 23) 8) (char-after 24)))
          (animated nil)
          (frame-count nil)
          (pos 34))
      ;; Walk chunks before IDAT looking for APNG acTL.
      (while (and (not animated) (<= (+ pos 12) size))
        (let* ((len (+ (ash (char-after pos) 24)
                       (ash (char-after (+ pos 1)) 16)
                       (ash (char-after (+ pos 2)) 8)
                       (char-after (+ pos 3))))
               (ctype (buffer-substring-no-properties (+ pos 4) (+ pos 8))))
          (cond
           ((equal ctype "IDAT")
            (setq pos (1+ size)))
           ((and (equal ctype "acTL") (>= len 8) (<= (+ pos 16) size))
            (let ((n (+ (ash (char-after (+ pos 8)) 24)
                        (ash (char-after (+ pos 9)) 16)
                        (ash (char-after (+ pos 10)) 8)
                        (char-after (+ pos 11)))))
              (when (> n 1)
                (setq animated t frame-count n)))
            (setq pos (1+ size)))
           (t
            (setq pos (+ pos 12 (max 0 len)))))))
      (list :width (and (> w 0) w)
            :height (and (> h 0) h)
            :animated animated
            :frame-count frame-count))))

(defun etaf-media--scan-webp-buffer (size)
  "Parse WebP width, height and VP8X ANIM flag in current unibyte buffer."
  (when (and (>= size 30)
             (equal (buffer-substring-no-properties 1 5) "RIFF")
             (equal (buffer-substring-no-properties 9 13) "WEBP"))
    (let ((chunk (buffer-substring-no-properties 13 17)))
      (cond
       ((equal chunk "VP8X")
        (let ((flags (char-after 21))
              (w (1+ (+ (char-after 25) (ash (char-after 26) 8)
                        (ash (char-after 27) 16))))
              (h (1+ (+ (char-after 28) (ash (char-after 29) 8)
                        (ash (char-after 30) 16)))))
          (list :width (and (> w 0) w)
                :height (and (> h 0) h)
                :animated (not (zerop (logand flags #x02)))
                :has-alpha (not (zerop (logand flags #x10))))))
       ((and (equal chunk "VP8L") (= (char-after 21) #x2f))
        (let* ((bits (+ (char-after 22) (ash (char-after 23) 8)
                        (ash (char-after 24) 16) (ash (char-after 25) 24)))
               (w (1+ (logand bits #x3fff)))
               (h (1+ (logand (ash bits -14) #x3fff))))
          (list :width (and (> w 0) w)
                :height (and (> h 0) h)
                :animated nil)))
       ((equal chunk "VP8 ")
        (let ((w (logand (+ (char-after 27) (ash (char-after 28) 8)) #x3fff))
              (h (logand (+ (char-after 29) (ash (char-after 30) 8)) #x3fff)))
          (list :width (and (> w 0) w)
                :height (and (> h 0) h)
                :animated nil)))))))

(defun etaf-media--scan-jpeg-buffer (size)
  "Parse JPEG width and height from SOF0..SOF15 in current unibyte buffer."
  (when (and (>= size 4)
             (= (char-after 1) #xff)
             (= (char-after 2) #xd8))
    (let ((pos 3)
          (found nil))
      (while (and (not found) (< (1+ pos) size))
        (while (and (< pos size) (/= (char-after pos) #xff))
          (setq pos (1+ pos)))
        (while (and (< pos size) (= (char-after pos) #xff))
          (setq pos (1+ pos)))
        (when (< pos size)
          (let ((marker (char-after pos)))
            (setq pos (1+ pos))
            (cond
             ((or (= marker #x01) (and (>= marker #xd0) (<= marker #xd9)))
              nil)
             ((and (memq marker '(#xc0 #xc1 #xc2 #xc3 #xc5 #xc6 #xc7
                                       #xc9 #xca #xcb #xcd #xce #xcf))
                   (<= (+ pos 6) size))
              (let ((h (+ (ash (char-after (+ pos 3)) 8) (char-after (+ pos 4))))
                    (w (+ (ash (char-after (+ pos 5)) 8) (char-after (+ pos 6)))))
                (when (and (> w 0) (> h 0))
                  (setq found (list :width w :height h :animated nil)))))
             ((<= (1+ pos) size)
              (let ((len (+ (ash (char-after pos) 8) (char-after (1+ pos)))))
                (if (< len 2)
                    (setq pos size)
                  (setq pos (+ pos len)))))
             (t (setq pos size))))))
      found)))

(defun etaf-media--probe-image-file (path)
  "Inspect local image PATH and return header metadata plist, or nil."
  (when (and (stringp path) (file-readable-p path))
    (let ((ext (etaf-media--source-extension path)))
      (cond
       ((equal ext "svg")
        (when-let* ((sz (etaf-media--svg-header path)))
          (list :width (car sz) :height (cdr sz) :animated nil)))
       (t
        (let* ((attrs (file-attributes path))
               (fsize (or (and attrs (file-attribute-size attrs)) 0))
               (is-gif (equal ext "gif"))
               (read-limit
                (cond
                 ((and is-gif (<= fsize etaf-media-probe--gif-full-scan-bytes)) nil)
                 (is-gif (* 512 1024))
                 (t 65536)))
               (parsed
                (condition-case nil
                    (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally path nil 0 read-limit)
                      (let ((size (buffer-size)))
                        (or (etaf-media--scan-gif-buffer
                             size (and is-gif (> fsize etaf-media-probe--gif-full-scan-bytes)))
                            (etaf-media--scan-png-buffer size)
                            (etaf-media--scan-webp-buffer size)
                            (etaf-media--scan-jpeg-buffer size))))
                  (file-error nil))))
          (or parsed
              (when (and (display-graphic-p)
                         (fboundp 'clear-image-cache)
                         (fboundp 'image-size))
                (condition-case nil
                    (progn
                      (clear-image-cache path)
                      (when-let* ((img (create-image path nil nil))
                                  (sz (image-size img t)))
                        (list :width (car sz) :height (cdr sz) :animated nil)))
                  (file-error nil))))))))))

(defun etaf-media--video-playable-p ()
  "Return non-nil when `etaf-video' can decode video on this host."
  (and (or (and (fboundp 'etaf-video-mpv-available-p)
                (etaf-video-mpv-available-p))
           (executable-find (or (and (boundp 'etaf-video-ffmpeg-program)
                                     etaf-video-ffmpeg-program)
                                "ffmpeg")))
       t))

(defun etaf-media--audio-playable-p ()
  "Return non-nil when audio playback is available on this host."
  (and (or (and (not noninteractive)
                (fboundp 'etaf-video-mpv-available-p)
                (etaf-video-mpv-available-p))
           (executable-find (or (and (boundp 'etaf-video-ffplay-program)
                                     etaf-video-ffplay-program)
                                "ffplay")))
       t))

(defun etaf-media--probe-uncached (source kind-hint)
  "Compute fresh media probe plist for SOURCE with optional KIND-HINT."
  (let* ((remote (etaf-media--remote-url-p source))
         (local (unless remote (etaf-media--local-path source)))
         (exists (and local (file-readable-p local) (not (file-directory-p local))))
         (ext (etaf-media--source-extension (or local source)))
         (base-kind
          (cond
           ((memq kind-hint '(video audio animation)) kind-hint)
           ((member ext etaf-media-video-extensions) 'video)
           ((member ext etaf-media-audio-extensions) 'audio)
           (t 'image))))
    (cond
     ;; Remote URLs never perform network I/O during probe.
     (remote
      (list :kind base-kind
            :source source
            :remote t
            :exists nil
            :width nil
            :height nil
            :animated (eq base-kind 'animation)
            :frame-count nil
            :delays nil
            :duration nil
            :fps nil
            :audio (memq base-kind '(video audio))
            :playable (pcase base-kind
                        ('video (etaf-media--video-playable-p))
                        ('audio (etaf-media--audio-playable-p))
                        (_ nil))))
     ;; Missing local file.
     ((not exists)
      (list :kind base-kind
            :source (or local source)
            :remote nil
            :exists nil
            :width nil
            :height nil
            :animated (eq base-kind 'animation)
            :frame-count nil
            :delays nil
            :duration nil
            :fps nil
            :audio nil
            :playable nil))
     ;; Local video.
     ((eq base-kind 'video)
      (let* ((playable (etaf-media--video-playable-p))
             (info (when playable
                     (condition-case nil
                         (etaf-video-source-info local)
                       (user-error nil)))))
        (list :kind 'video
              :source local
              :remote nil
              :exists t
              :width (plist-get info :width)
              :height (plist-get info :height)
              :animated nil
              :frame-count nil
              :delays nil
              :duration (plist-get info :duration)
              :fps (plist-get info :fps)
              :audio (and (plist-get info :audio) t)
              :playable (and playable t))))
     ;; Local audio.
     ((eq base-kind 'audio)
      (let ((info (etaf-video--probe local)))
        (list :kind 'audio
              :source local
              :remote nil
              :exists t
              :width nil
              :height nil
              :animated nil
              :frame-count nil
              :delays nil
              :duration (plist-get info :duration)
              :fps nil
              :audio t
              :playable (etaf-media--audio-playable-p))))
     ;; Local image or animation.
     (t
      (let* ((hdr (etaf-media--probe-image-file local))
             (animated (or (eq kind-hint 'animation)
                           (and (plist-get hdr :animated) t)))
             (final-kind (if animated 'animation 'image)))
        (list :kind final-kind
              :source local
              :remote nil
              :exists t
              :width (plist-get hdr :width)
              :height (plist-get hdr :height)
              :animated animated
              :has-alpha (and (plist-get hdr :has-alpha) t)
              :frame-count (plist-get hdr :frame-count)
              :delays (plist-get hdr :delays)
              :duration (plist-get hdr :duration)
              :fps nil
              :audio nil
              :playable animated))))))

(defvar etaf-media-probe--pending (make-hash-table :test #'equal)
  "In-flight async ffprobe callback lists keyed by probe cache key.")

(defun etaf-media--probe-cache-key (local kind)
  "Return stat-validated cache key for LOCAL file and KIND, or nil."
  (when-let* ((attrs (file-attributes local)))
    (list (condition-case nil (file-truename local) (file-error local))
          (file-attribute-size attrs)
          (file-attribute-modification-time attrs)
          kind
          (etaf-media--video-playable-p))))

(defun etaf-media--probe-store (key value)
  "Store probe VALUE under KEY in `etaf-media-probe--cache'."
  (when (>= (hash-table-count etaf-media-probe--cache)
            etaf-media-probe--cache-limit)
    (clrhash etaf-media-probe--cache))
  (puthash key value etaf-media-probe--cache))

(defun etaf-media--probe-async (source &optional kind on-ready)
  "Non-blocking probe for SOURCE with optional KIND and ON-READY callback.
Images, animations, remote URLs, missing files and cached local probes
return synchronously with zero subprocess overhead.  On a cold local video
or audio file during interactive sessions, returns an instant provisional
plist (with `:pending t') and launches one deduplicated async `ffprobe'
process that populates `etaf-media-probe--cache' and invokes ON-READY."
  (if (or noninteractive
          (not (and (stringp source) (not (string-empty-p source)))))
      (etaf-media-probe source :kind kind)
    (let* ((local (etaf-media--local-path source))
           (ext (and local (etaf-media--source-extension local)))
           (base-kind (cond
                       ((memq kind '(video audio animation image)) kind)
                       ((and ext (member ext etaf-media-video-extensions)) 'video)
                       ((and ext (member ext etaf-media-audio-extensions)) 'audio)
                       (t 'image))))
      (if (not (and local (memq base-kind '(video audio))
                    (file-readable-p local) (not (file-directory-p local))))
          (etaf-media-probe source :kind kind)
        (let* ((key (etaf-media--probe-cache-key local kind))
               (missing (make-symbol "etaf-media-probe-miss"))
               (hit (and key (gethash key etaf-media-probe--cache missing))))
          (if (and key (not (eq hit missing)))
              (copy-sequence hit)
            (let* ((playable (if (eq base-kind 'video)
                                 (etaf-media--video-playable-p)
                               (etaf-media--audio-playable-p)))
                   (provisional
                    (list :kind base-kind
                          :source local
                          :remote nil
                          :exists t
                          :width nil
                          :height nil
                          :animated nil
                          :frame-count nil
                          :delays nil
                          :duration nil
                          :fps nil
                          :audio (eq base-kind 'audio)
                          :playable (and playable t)
                          :pending t))
                   (program (executable-find etaf-video-ffprobe-program)))
              (when (and key program (or (eq base-kind 'audio) playable))
                (let ((existing (gethash key etaf-media-probe--pending)))
                  (if existing
                      (when (functionp on-ready)
                        (puthash key (cons on-ready existing)
                                 etaf-media-probe--pending))
                    (puthash key (if (functionp on-ready) (list on-ready) (list #'ignore))
                             etaf-media-probe--pending)
                    (let ((buf (generate-new-buffer " *etaf-media-probe*")))
                      (condition-case nil
                          (make-process
                           :name "etaf-media-probe"
                           :command (list program "-v" "error"
                                          "-show_entries"
                                          "stream=codec_type,width,height,r_frame_rate:format=duration"
                                          "-of" "default=nw=1"
                                          local)
                           :buffer buf
                           :connection-type 'pipe
                           :noquery t
                           :sentinel
                           (lambda (proc _ev)
                             (when (memq (process-status proc) '(exit signal))
                               (let ((cbs (gethash key etaf-media-probe--pending))
                                     (info nil))
                                 (remhash key etaf-media-probe--pending)
                                 (when (buffer-live-p buf)
                                   (when (and (eq (process-status proc) 'exit)
                                              (zerop (process-exit-status proc)))
                                     (with-current-buffer buf
                                       (setq info
                                             (etaf-video--parse-probe-lines
                                              (split-string (buffer-string) "\n" t)))))
                                   (kill-buffer buf))
                                 (let ((full
                                        (if (eq base-kind 'video)
                                            (list :kind 'video
                                                  :source local
                                                  :remote nil
                                                  :exists t
                                                  :width (plist-get info :width)
                                                  :height (plist-get info :height)
                                                  :animated nil
                                                  :frame-count nil
                                                  :delays nil
                                                  :duration (plist-get info :duration)
                                                  :fps (plist-get info :fps)
                                                  :audio (and (plist-get info :audio) t)
                                                  :playable (and playable t))
                                          (list :kind 'audio
                                                :source local
                                                :remote nil
                                                :exists t
                                                :width nil
                                                :height nil
                                                :animated nil
                                                :frame-count nil
                                                :delays nil
                                                :duration (plist-get info :duration)
                                                :fps nil
                                                :audio t
                                                :playable (etaf-media--audio-playable-p)))))
                                   (etaf-media--probe-store key full)
                                   (dolist (cb cbs)
                                     (when (functionp cb)
                                       (funcall cb (copy-sequence full)))))))))
                        (error
                         (remhash key etaf-media-probe--pending)
                         (when (buffer-live-p buf) (kill-buffer buf))))))))
              provisional)))))))

;;;###autoload
(cl-defun etaf-media-probe (source &key kind)
  "Probe media SOURCE and return a detached metadata plist.
SOURCE is a local file name, a `file://' URI, or an HTTP(S) URL.
Optional KIND (`image', `animation', `video' or `audio') overrides
extension-based classification (for example an HTML `<video>' element).

Returned plist keys: `:kind', `:source', `:remote', `:exists', `:width',
`:height', `:animated', `:frame-count', `:delays', `:duration', `:fps',
`:audio' and `:playable'.  Local probes are cached by file identity
`(truename, size, mtime, kind)' and automatically invalidate on edits.
Remote URLs never perform network I/O."
  (if (not (and (stringp source) (not (string-empty-p source))))
      (list :kind (or kind 'image) :source source :remote nil :exists nil
            :width nil :height nil :animated nil :frame-count nil :delays nil
            :duration nil :fps nil :audio nil :playable nil)
    (let ((local (etaf-media--local-path source)))
      (if (null local)
          (etaf-media--probe-uncached source kind)
        (let* ((key (etaf-media--probe-cache-key local kind))
               (missing (make-symbol "etaf-media-probe-miss")))
          (if (null key)
              (etaf-media--probe-uncached source kind)
            (let ((hit (gethash key etaf-media-probe--cache missing)))
              (if (not (eq hit missing))
                  (copy-sequence hit)
                (let ((fresh (etaf-media--probe-uncached source kind)))
                  (etaf-media--probe-store key fresh)
                  (copy-sequence fresh))))))))))

;;;###autoload
(defun etaf-media-kind (source &optional declared-kind)
  "Return the resolved media kind symbol for SOURCE.
Returns one of `image', `animation', `video' or `audio'.  DECLARED-KIND,
when non-nil, overrides extension-based classification (for instance
`video' for an HTML `<video>' tag)."
  (plist-get (etaf-media-probe source :kind declared-kind) :kind))

(defun etaf-media--target-pixels (natural declared-width declared-height)
  "Combine NATURAL `(W . H)' with optional DECLARED-WIDTH/DECLARED-HEIGHT."
  (let ((nat-w (and (consp natural) (numberp (car natural)) (> (car natural) 0)
                    (float (car natural))))
        (nat-h (and (consp natural) (numberp (cdr natural)) (> (cdr natural) 0)
                    (float (cdr natural))))
        (dw (and (numberp declared-width) (> declared-width 0)
                 (float declared-width)))
        (dh (and (numberp declared-height) (> declared-height 0)
                 (float declared-height))))
    (cond
     ((and dw dh) (cons dw dh))
     ((and dw nat-w nat-h) (cons dw (* nat-h (/ dw nat-w))))
     ((and dh nat-w nat-h) (cons (* nat-w (/ dh nat-h)) dh))
     (dw (cons dw (* dw 0.5625)))
     (dh (cons (* dh 1.7778) dh))
     ((and nat-w nat-h) (cons nat-w nat-h))
     (t nil))))

(defun etaf-media--cell-metrics (cell-width cell-height)
  "Return `(CELL-WIDTH . CELL-HEIGHT)' pixels from arguments or capabilities."
  (if (and (numberp cell-width) (> cell-width 0)
           (numberp cell-height) (> cell-height 0))
      (cons (float cell-width) (float cell-height))
    (let* ((caps (etaf-display-capabilities))
           (cw (or (and (numberp cell-width) (> cell-width 0) cell-width)
                   (plist-get caps :cell-width)
                   8))
           (ch (or (and (numberp cell-height) (> cell-height 0) cell-height)
                   (plist-get caps :cell-height)
                   16)))
      (cons (float cw) (float ch)))))

;;;###autoload
(cl-defun etaf-media-fit-grid (pixels max-columns max-rows
                                      &key declared-width declared-height
                                      cell-width cell-height upscale
                                      (default-columns 48) (default-rows 14))
  "Return `(COLUMNS . ROWS)' fitting PIXELS into MAX-COLUMNS by MAX-ROWS.
PIXELS is `(WIDTH . HEIGHT)' in positive pixels, or nil to fall back to
DEFAULT-COLUMNS by DEFAULT-ROWS clamped to bounds.  Optional DECLARED-WIDTH
and DECLARED-HEIGHT override the intrinsic pixel dimensions while preserving
aspect ratio when only one axis is supplied.  UPSCALE non-nil allows growing
beyond natural size to fill the box; nil (default) caps scale at 1.0."
  (let* ((max-c (max 1 (round (or max-columns 48))))
         (max-r (max 1 (round (or max-rows 20))))
         (effective (etaf-media--target-pixels pixels declared-width declared-height)))
    (if (null effective)
        (cons (max 1 (min max-c (or default-columns 48)))
              (max 1 (min max-r (or default-rows 14))))
      (let* ((cell (etaf-media--cell-metrics cell-width cell-height))
             (cw (car cell))
             (ch (cdr cell))
             (nw (car effective))
             (nh (cdr effective))
             (raw-scale (min (/ (* max-c cw) nw)
                             (/ (* max-r ch) nh)))
             (scale (if upscale raw-scale (min 1.0 raw-scale)))
             (cols (max 1 (min max-c (round (/ (* nw scale) cw)))))
             (fitted-h (* nh (/ (* cols cw) nw)))
             (rows (max 1 (min max-r (round (/ fitted-h ch))))))
        (cons cols rows)))))

;;;; Shared formatting, audio metadata/cover and video poster extraction

(defun etaf-media--clock (seconds)
  "Return SECONDS as M:SS, or H:MM:SS from one hour."
  (let ((total (max 0 (floor (or seconds 0)))))
    (if (>= total 3600)
        (format "%d:%02d:%02d" (/ total 3600) (/ (% total 3600) 60) (% total 60))
      (format "%d:%02d" (/ total 60) (% total 60)))))

(defun etaf-media--human-size (bytes)
  "Format BYTES as a concise human-readable file size."
  (when (and (numberp bytes) (>= bytes 0))
    (cond
     ((>= bytes (* 1024 1024)) (format "%.1f MB" (/ (float bytes) (* 1024 1024))))
     ((>= bytes 1024) (format "%d KB" (round (/ (float bytes) 1024))))
     (t (format "%d B" bytes)))))

(defun etaf-media--supported-file-p (path)
  "Return non-nil when PATH is a regular readable file with a media extension."
  (and (stringp path)
       (file-readable-p path)
       (not (file-directory-p path))
       (let ((ext (etaf-media--source-extension path)))
         (and (not (string-empty-p ext))
              (or (member ext etaf-media-image-extensions)
                  (member ext etaf-media-video-extensions)
                  (member ext etaf-media-audio-extensions))))))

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

(defun etaf-media-probe--cover-path (cache-id)
  "Return cached JPEG cover path for CACHE-ID."
  (expand-file-name
   (format "%s.jpg" cache-id)
   (expand-file-name "etaf-media-covers" temporary-file-directory)))

(defun etaf-media-probe--file-ready-p (path)
  "Return non-nil when cached extracted image PATH exists and is non-empty."
  (and (file-readable-p path)
       (> (or (file-attribute-size (file-attributes path)) 0) 0)))

(defun etaf-media-probe--store-audio-meta (key result)
  "Cache audio metadata RESULT under KEY."
  (when (>= (hash-table-count etaf-media-probe--audio-meta-cache) 128)
    (clrhash etaf-media-probe--audio-meta-cache))
  (puthash key result etaf-media-probe--audio-meta-cache))

(defun etaf-media-probe--extract-cover-async (file cache-id key base-result cbs)
  "Extract embedded album artwork from FILE asynchronously and notify CBS."
  (let* ((out (etaf-media-probe--cover-path cache-id))
         (dir (file-name-directory out))
         (ffmpeg (executable-find
                  (or (and (boundp 'etaf-video-ffmpeg-program)
                           etaf-video-ffmpeg-program)
                      "ffmpeg"))))
    (cond
     ((etaf-media-probe--file-ready-p out)
      (let ((full (plist-put (copy-sequence base-result) :cover out)))
        (etaf-media-probe--store-audio-meta key full)
        (dolist (cb cbs) (when (functionp cb) (funcall cb)))))
     ((and ffmpeg
           (plist-get (etaf-display-capabilities) :pixels)
           (not noninteractive))
      (unless (file-directory-p dir)
        (condition-case nil (make-directory dir t) (file-error nil)))
      (let ((tmp (concat out ".part.jpg")))
        (condition-case nil
            (make-process
             :name "etaf-media-cover"
             :command (list ffmpeg "-v" "error" "-y" "-i" file
                            "-an" "-map" "0:v:0" "-frames:v" "1"
                            "-q:v" "2" tmp)
             :buffer nil
             :connection-type 'pipe
             :noquery t
             :sentinel
             (lambda (proc _ev)
               (when (memq (process-status proc) '(exit signal))
                 (when (and (eq (process-status proc) 'exit)
                            (zerop (process-exit-status proc))
                            (etaf-media-probe--file-ready-p tmp))
                   (condition-case nil (rename-file tmp out t) (file-error nil))
                   (when (etaf-media-probe--file-ready-p out)
                     (let ((full (plist-put (copy-sequence base-result) :cover out)))
                       (etaf-media-probe--store-audio-meta key full)
                       (dolist (cb cbs)
                         (when (functionp cb) (funcall cb))))))
                 (when (file-exists-p tmp)
                   (condition-case nil (delete-file tmp) (file-error nil))))))
          (error nil)))))))

(defun etaf-media-probe--audio-metadata (src &optional on-ready)
  "Return metadata plist for local audio SRC without blocking the UI thread.
Returns cached tags/cover immediately on cache hit.  On a cold file during
interactive sessions, returns an instant file-stat fallback and probes ID3
tags plus embedded album cover asynchronously via `ffprobe'/`ffmpeg',
invoking ON-READY when richer metadata becomes available."
  (when (and (stringp src)
             (not (etaf-media--remote-url-p src))
             (file-readable-p src)
             (not (file-directory-p src)))
    (let* ((true (condition-case nil (file-truename src)
                   (file-error (expand-file-name src))))
           (attrs (condition-case nil (file-attributes true)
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
              (progn
                (etaf-media-probe--store-audio-meta key fallback)
                fallback)
            (let ((existing (gethash key etaf-media-probe--audio-meta-pending)))
              (if existing
                  (when (functionp on-ready)
                    (puthash key (cons on-ready existing)
                             etaf-media-probe--audio-meta-pending))
                (puthash key (if (functionp on-ready) (list on-ready) (list #'ignore))
                         etaf-media-probe--audio-meta-pending)
                (let ((buf (generate-new-buffer " *etaf-media audio-meta*")))
                  (condition-case nil
                      (make-process
                       :name "etaf-media-audio-meta"
                       :command (list ffprobe "-v" "quiet"
                                      "-print_format" "json"
                                      "-show_format" "-show_streams"
                                      true)
                       :buffer buf
                       :connection-type 'pipe
                       :noquery t
                       :sentinel
                       (lambda (proc _ev)
                         (when (memq (process-status proc) '(exit signal))
                           (let ((cbs (gethash key etaf-media-probe--audio-meta-pending))
                                 (title nil) (artist nil) (album nil)
                                 (res-codec codec) (bitrate nil)
                                 (sample-rate nil) (channels nil)
                                 (has-cover nil))
                             (remhash key etaf-media-probe--audio-meta-pending)
                             (when (buffer-live-p buf)
                               (when (and (eq (process-status proc) 'exit)
                                          (zerop (process-exit-status proc)))
                                 (let* ((json-str (with-current-buffer buf (buffer-string)))
                                        (data (condition-case nil
                                                  (json-parse-string json-str
                                                                     :object-type 'alist
                                                                     :array-type 'list)
                                                (json-parse-error nil))))
                                   (when (consp data)
                                     (let* ((fmt (alist-get 'format data))
                                            (streams (alist-get 'streams data))
                                            (audio-stream
                                             (cl-find-if (lambda (s)
                                                           (equal (alist-get 'codec_type s) "audio"))
                                                         streams))
                                            (cover-stream
                                             (cl-find-if
                                              (lambda (s)
                                                (and (equal (alist-get 'codec_type s) "video")
                                                     (eql (alist-get 'attached_pic
                                                                     (alist-get 'disposition s))
                                                          1)))
                                              streams))
                                            (tags (append (alist-get 'tags fmt)
                                                          (alist-get 'tags audio-stream))))
                                       (setq title (etaf-media-probe--audio-tag tags "title")
                                             artist (etaf-media-probe--audio-tag
                                                     tags "artist" "album_artist" "composer")
                                             album (etaf-media-probe--audio-tag tags "album")
                                             has-cover (and cover-stream t))
                                       (when-let* ((cn (alist-get 'codec_name audio-stream))
                                                   ((stringp cn)) ((not (string-empty-p cn))))
                                         (setq res-codec (if (string-prefix-p "pcm_" (downcase cn))
                                                             "PCM"
                                                           (upcase cn))))
                                       (setq bitrate
                                             (etaf-media-probe--format-kbps
                                              (or (alist-get 'bit_rate audio-stream)
                                                  (alist-get 'bit_rate fmt)))
                                             sample-rate
                                             (etaf-media-probe--format-khz
                                              (alist-get 'sample_rate audio-stream)))
                                       (when-let* ((ch (alist-get 'channels audio-stream))
                                                   ((integerp ch)) ((> ch 0)))
                                         (setq channels
                                               (pcase ch
                                                 (1 "Mono")
                                                 (2 "Stereo")
                                                 (_ (format "%dch" ch)))))))))
                               (kill-buffer buf))
                             (let* ((cache-id (when (and has-cover graphic-p)
                                                (secure-hash 'sha1
                                                             (format "%s:%S:%S" true fsize mtime))))
                                    (ready-cover (and cache-id
                                                      (let ((p (etaf-media-probe--cover-path cache-id)))
                                                        (when (etaf-media-probe--file-ready-p p) p))))
                                    (result
                                     (list :title title :artist artist :album album
                                           :codec res-codec :bitrate bitrate
                                           :sample-rate sample-rate :channels channels
                                           :size size-str
                                           :folder (unless (string-empty-p parent) parent)
                                           :cover ready-cover)))
                               (etaf-media-probe--store-audio-meta key result)
                               (dolist (cb cbs)
                                 (when (functionp cb) (funcall cb)))
                               (when (and cache-id (not ready-cover))
                                 (etaf-media-probe--extract-cover-async
                                  true cache-id key result cbs)))))))
                    (error
                     (remhash key etaf-media-probe--audio-meta-pending)
                     (when (buffer-live-p buf) (kill-buffer buf)))))))
            fallback))))))

(defun etaf-media-probe--poster-dir ()
  "Return canonical cache directory for extracted video poster thumbnails."
  (expand-file-name "etaf-media-posters"
                    (file-truename temporary-file-directory)))

(defun etaf-media-probe--video-poster (video-path &optional on-ready)
  "Return cached first-frame JPEG poster path for local VIDEO-PATH, or nil.
Never blocks the UI thread: when no cached thumbnail exists on disk yet and
ON-READY is non-nil on a graphical display, launches one deduplicated async
`ffmpeg' extraction (downscaled to 640px wide) and invokes ON-READY on exit."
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
                              (executable-find
                               (or (and (boundp 'etaf-video-ffmpeg-program)
                                        etaf-video-ffmpeg-program)
                                   "ffmpeg")))))
            (if (file-readable-p out)
                (progn
                  (when (>= (hash-table-count etaf-media-probe--poster-cache) 64)
                    (clrhash etaf-media-probe--poster-cache))
                  (puthash key out etaf-media-probe--poster-cache))
              (when (and (functionp on-ready) ffmpeg)
                (let ((existing (gethash key etaf-media-probe--poster-pending)))
                  (if existing
                      (puthash key (cons on-ready existing)
                               etaf-media-probe--poster-pending)
                    (unless (file-directory-p dir)
                      (condition-case nil (make-directory dir t) (file-error nil)))
                    (when (file-directory-p dir)
                      (puthash key (list on-ready)
                               etaf-media-probe--poster-pending)
                      (let ((tmp (concat out ".part.jpg")))
                        (condition-case nil
                            (make-process
                             :name "etaf-media-poster"
                             :command (list ffmpeg "-y" "-hide_banner"
                                            "-loglevel" "error"
                                            "-ss" "0.1" "-i" video-path
                                            "-frames:v" "1"
                                            "-vf" "scale='min(640,iw)':-2"
                                            "-q:v" "5" tmp)
                             :buffer nil
                             :connection-type 'pipe
                             :noquery t
                             :sentinel
                             (lambda (proc _ev)
                               (when (memq (process-status proc) '(exit signal))
                                 (let ((cbs (gethash key etaf-media-probe--poster-pending)))
                                   (remhash key etaf-media-probe--poster-pending)
                                   (when (and (eq (process-status proc) 'exit)
                                              (zerop (process-exit-status proc))
                                              (file-readable-p tmp))
                                     (condition-case nil (rename-file tmp out t) (file-error nil))
                                     (when (file-readable-p out)
                                       (when (>= (hash-table-count etaf-media-probe--poster-cache) 64)
                                         (clrhash etaf-media-probe--poster-cache))
                                       (puthash key out etaf-media-probe--poster-cache)
                                       (dolist (cb cbs)
                                         (when (functionp cb) (funcall cb out)))))
                                   (when (file-exists-p tmp)
                                     (condition-case nil (delete-file tmp) (file-error nil)))))))
                          (error
                           (remhash key etaf-media-probe--poster-pending))))))))
              nil)))))))

(provide 'etaf-media-probe)
;;; etaf-media-probe.el ends here
