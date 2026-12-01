;;; etaf-media-mpv.el --- Cross-platform libmpv playback backend -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Optional libmpv playback backend for `etaf-video'.  Loads the thin native
;; module `native/etaf-video-mpv.{dylib,so,dll}' on demand; when libmpv or the
;; compiled module is unavailable, `etaf-video-mpv-available-p' returns nil and
;; `etaf-video' falls back cleanly to the ffmpeg backend.  All media decoding,
;; A/V synchronization, seamless volume/speed/seek, multi-track audio and
;; subtitles (including libass ASS/SSA, PGS and dual secondary subtitles),
;; hardware decode and video filters live inside libmpv.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-media-source)
(require 'egfx nil t)

(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-register-native-module "egfx" (init-fn))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-canvas-info "egfx" (canvas))
(declare-function egfx-configure "egfx" (canvas &rest options))
(declare-function egfx-refresh "egfx" (&optional target))
(declare-function egfx-snapshot "egfx" (canvas &rest args))
(declare-function egfx-close "egfx" (canvas))

(declare-function etaf-video-mpv--native-available-p "etaf-video-mpv" (&optional library))
(declare-function etaf-video-mpv--native-version "etaf-video-mpv" ())
(declare-function etaf-video-mpv--native-create "etaf-video-mpv" (&optional options))
(declare-function etaf-video-mpv--native-register-egfx "etaf-video-mpv" (abi-handle))
(declare-function etaf-video-mpv--native-create-egfx "etaf-video-mpv" (&optional options))
(declare-function etaf-video-mpv--native-destroy "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-command "etaf-video-mpv" (handle args))
(declare-function etaf-video-mpv--native-set-property "etaf-video-mpv" (handle name value))
(declare-function etaf-video-mpv--native-get-property "etaf-video-mpv" (handle name &optional type))
(declare-function etaf-video-mpv--native-poll-events "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-frame-ready-p "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-render-ppm "etaf-video-mpv" (handle width height))
(declare-function etaf-video-mpv--native-render-tiff "etaf-video-mpv" (handle width height))
(declare-function etaf-video-mpv--native-render-tiff-file "etaf-video-mpv" (handle path width height))
(declare-function etaf-video-mpv--native-async-start "etaf-video-mpv" (handle prefix width height &optional max-fps))
(declare-function etaf-video-mpv--native-async-resize "etaf-video-mpv" (handle width height))
(declare-function etaf-video-mpv--native-async-take "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-render-canvas "etaf-video-mpv" (handle canvas width height))
(declare-function etaf-video-mpv--native-render-raw "etaf-video-mpv" (handle width height mode))
(defvar etaf-video-display-fps)

(defvar etaf-video-engine 'auto
  "Playback engine used by `etaf-video' Components: `auto', `mpv' or `ffmpeg'.
`auto' selects `mpv' on graphical frames in `image' mode when the optional
libmpv native module and shared library are available, and falls back to
`ffmpeg' otherwise.  `mpv' requires libmpv; `ffmpeg' forces the subprocess
pipeline.")

(defvar etaf-video-mpv-library nil
  "Optional explicit path to the libmpv shared library (`dylib', `so' or `dll').
When nil, the native module searches standard system library paths.")

(defconst etaf-video-mpv--native-version "2"
  "Native dynamic module ABI/content version expected by this Elisp layer.")

(defvar etaf-video-mpv--module-file nil
  "Loaded path of the `etaf-video-mpv' dynamic module, or nil.")

(defvar etaf-video-mpv--module-failed nil
  "Cons of (FILE . MTIME) when loading that `etaf-video-mpv' binary failed.")

(defun etaf-video-mpv--module-extension ()
  "Return the native dynamic module extension for the current platform."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun etaf-video-mpv--native-cache-path ()
  "Return the unified user-cache path for the prebuilt `etaf-video-mpv' module."
  (let ((cache-root
         (or (and (boundp 'etaf-install-native-directory)
                  etaf-install-native-directory)
             (expand-file-name
              "emacs-taf/native"
              (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                    (and xdg (not (string-empty-p xdg)) xdg))
                  (expand-file-name "~/.cache"))))))
    (expand-file-name
     (format "etaf-video-mpv.%s" (etaf-video-mpv--module-extension))
     (expand-file-name (concat "etaf-media/" etaf-video-mpv--native-version)
                       cache-root))))

(defun etaf-video-mpv--legacy-native-cache-path ()
  "Return the legacy `etaf/' user-cache path for already-downloaded binaries."
  (let ((cache-root
         (or (and (boundp 'etaf-install-native-directory)
                  etaf-install-native-directory)
             (expand-file-name
              "emacs-taf/native"
              (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                    (and xdg (not (string-empty-p xdg)) xdg))
                  (expand-file-name "~/.cache"))))))
    (expand-file-name
     (format "etaf-video-mpv.%s" (etaf-video-mpv--module-extension))
     (expand-file-name (concat "etaf/" etaf-video-mpv--native-version)
                       cache-root))))

(defun etaf-video-mpv--module-path ()
  "Return the `etaf-video-mpv' dynamic module path if present in checkout or cache."
  (let* ((root (or (let ((lib (ignore-errors (locate-library "etaf-media"))))
                     (and lib (not (string-suffix-p ".eln" lib))
                          (file-name-directory lib)))
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        (expand-file-name ".." (file-name-directory load-file-name)))))
         (ext (etaf-video-mpv--module-extension))
         (candidates (delq nil
                           (list (and root
                                      (expand-file-name
                                       (format "native/etaf-video-mpv.%s" ext) root))
                                 (etaf-video-mpv--native-cache-path)
                                 (etaf-video-mpv--legacy-native-cache-path)))))
    (cl-find-if #'file-exists-p candidates)))

(defun etaf-video-mpv--load-module ()
  "Load the optional `etaf-video-mpv' dynamic module once, or return nil."
  (cond
   (etaf-video-mpv--module-file etaf-video-mpv--module-file)
   ((fboundp 'etaf-video-mpv--native-available-p)
    (setq etaf-video-mpv--module-file (or (etaf-video-mpv--module-path) t)))
   (t
    (when-let* ((file (etaf-video-mpv--module-path))
                (mtime (file-attribute-modification-time (file-attributes file)))
                ((fboundp 'module-load))
                ((not (and (consp etaf-video-mpv--module-failed)
                           (equal (car etaf-video-mpv--module-failed) file)
                           (equal (cdr etaf-video-mpv--module-failed) mtime)))))
      (if (condition-case nil
              (progn (module-load file) t)
            (error nil))
          (progn
            (setq etaf-video-mpv--module-failed nil
                  etaf-video-mpv--module-file file)
            file)
        (setq etaf-video-mpv--module-failed (cons file mtime))
        nil)))))

;;;###autoload
(defun etaf-video-mpv-available-p ()
  "Return non-nil when the cross-platform libmpv native backend is ready."
  (and (etaf-video-mpv--load-module)
       (fboundp 'etaf-video-mpv--native-available-p)
       (etaf-video-mpv--native-available-p etaf-video-mpv-library)
       t))

(defvar etaf-video-mpv--egfx-registered nil
  "Non-nil once the `etaf-mpv' native C Provider has registered with `egfx'.")

(defun etaf-video-mpv--ensure-egfx-provider ()
  "Register the `etaf-mpv' native video renderer with `egfx' once."
  (or etaf-video-mpv--egfx-registered
      (and (or (featurep 'egfx) (require 'egfx nil t))
           (fboundp 'egfx-register-native-module)
           (fboundp 'etaf-video-mpv--native-register-egfx)
           (let ((real-handle nil))
             (when (egfx-register-native-module
                    (lambda (abi)
                      (setq real-handle (user-ptrp abi))
                      (etaf-video-mpv--native-register-egfx abi)))
               (if real-handle
                   (setq etaf-video-mpv--egfx-registered t)
                 t))))))

(defun etaf-video-mpv--gpu-available-p ()
  "Return non-nil when the `egfx'-backed native GPU video layer is ready."
  (and (not noninteractive)
       (etaf-video-mpv-available-p)
       (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (fboundp 'etaf-video-mpv--native-create-egfx)
       (egfx-available-p 'native-gpu)
       (etaf-video-mpv--ensure-egfx-provider)
       t))

(defun etaf-video-mpv--gpu-clipping-available-p ()
  "Return non-nil when the native GPU layer supports viewport clipping."
  (etaf-video-mpv--gpu-available-p))

(defconst etaf-video-mpv--ring-slots 12
  "Number of rotating file-backed frame slots used by `tiff-file' mode.")

(defvar etaf-video-mpv--ring-counter 0
  "Monotonic session counter for unique temporary frame-ring prefixes.")

(cl-defstruct (etaf-video-mpv--gpu (:constructor etaf-video-mpv--gpu--make))
  "An `egfx' native GPU surface paired with a `libmpv' playback handle."
  ctx surface rect-cell)

(cl-defstruct (etaf-video-mpv--session (:constructor etaf-video-mpv--session--make))
  "A live libmpv playback session."
  ctx gpu spec format width height display-fps speed audio volume loop
  timer playing ended buffering error received presented dropped
  on-frame on-state canvas-spec-fn visible-p last-pos last-dur file-loaded
  async-p sync-ring-prefix sync-ring-slot sync-ring-seq last-prop-check
  next-tick gpu-p gpu-sync-fn gpu-snapshot-seq)

(defun etaf-video-mpv--direct-media-url-p (spec)
  "Return non-nil when SPEC points to an already-resolved direct media stream.
Direct media streams (split `:audio-url', explicit HTTP `:headers', or known
CDN/media file paths) skip libmpv's `ytdl_hook' so transient network errors
reconnect through lavf instead of invoking `yt-dlp'."
  (let ((url (or (plist-get spec :url) (plist-get spec :target)))
        (audio-url (plist-get spec :audio-url)))
    (or (and (stringp audio-url) (> (length audio-url) 0))
        (and (plist-get spec :headers) t)
        (and (stringp url)
             (string-match-p
              (concat "\\(?:/videoplayback\\(?:[/?]\\|\\'\\)"
                      "\\|\\.\\(?:mp4\\|m4s\\|m4a\\|webm\\|mkv\\|mov\\|m3u8\\|mpd\\|ts\\|flv\\)\\(?:[?#]\\|\\'\\)\\)")
              (downcase url))))))

(defun etaf-video-mpv--session-options (spec speed audio volume start playing &optional gpu-p loop)
  "Build pre-initialization libmpv scalar option alist for SPEC.
When GPU-P is non-nil, omit software-scaler options so the native GPU shader
pipeline runs with zero CPU scaling overhead."
  (let ((opts (append
               (list (cons "pause" (if playing "no" "yes"))
                     (cons "mute" (if audio "no" "yes"))
                     (cons "volume" (format "%g" (max 0 (min 150 (or volume 100)))))
                     (cons "speed" (format "%g" (or speed 1)))
                     (cons "loop-file" (if loop "inf" "no"))
                     (cons "sub-ass" "yes"))
               (unless gpu-p
                 (list (cons "sws-allow-zimg" "yes")
                       (cons "zimg-scaler" "bicubic")
                       (cons "zimg-scaler-chroma" "bilinear")
                       (cons "zimg-dither" "no")
                       (cons "zimg-fast" "yes")
                       (cons "sws-scaler" "fast-bilinear")
                       (cons "sws-fast" "yes"))))))
    (when (and (numberp start) (> start 0))
      (push (cons "start" (format "%.3f" start)) opts))
    (when (or (eq (plist-get spec :kind) 'url)
              (and (stringp (plist-get spec :audio-url))
                   (> (length (plist-get spec :audio-url)) 0)))
      (push (cons "cache" "yes") opts)
      (push (cons "demuxer-readahead-secs" "20") opts)
      (push (cons "demuxer-max-bytes" "64MiB") opts)
      (push (cons "demuxer-max-back-bytes" "16MiB") opts)
      (push (cons "network-timeout" "15") opts)
      (push (cons "stream-lavf-o"
                  "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
            opts)
      (when (etaf-video-mpv--direct-media-url-p spec)
        (push (cons "ytdl" "no") opts))
      (when-let* ((proxy (plist-get spec :proxy)))
        (when (and (stringp proxy) (> (length proxy) 0))
          (push (cons "http-proxy" proxy) opts)))
      (when-let* ((headers (plist-get spec :headers)))
        (dolist (pair (etaf-video--header-pairs headers))
          (when (string= (downcase (car pair)) "user-agent")
            (push (cons "user-agent" (cdr pair)) opts)))))
    (nreverse opts)))

(defun etaf-video-mpv--apply-list-options (ctx spec)
  "Apply list-valued HTTP headers and external audio URL to CTX for SPEC.
Uses `change-list' instead of `mpv_set_option_string' so URLs containing `:'
and headers containing `,' are never split."
  (when (or (eq (plist-get spec :kind) 'url)
            (and (stringp (plist-get spec :audio-url))
                 (> (length (plist-get spec :audio-url)) 0)))
    (when-let* ((headers (plist-get spec :headers)))
      (dolist (pair (etaf-video--header-pairs headers))
        (unless (string= (downcase (car pair)) "user-agent")
          (etaf-video-mpv--native-command
           ctx (list "change-list" "http-header-fields" "append"
                     (format "%s: %s" (car pair) (cdr pair))))))))
  (when-let* ((audio-url (plist-get spec :audio-url)))
    (when (and (stringp audio-url) (> (length audio-url) 0))
      (etaf-video-mpv--native-command
       ctx (list "change-list" "audio-files" "append" audio-url)))))

(defun etaf-video-mpv--notify (session)
  "Call SESSION's `:on-state' callback when present."
  (when-let* ((cb (etaf-video-mpv--session-on-state session)))
    (funcall cb session)))

(defun etaf-video-mpv--deliver-frame (session frame)
  "Account for rendered FRAME and deliver it to SESSION's `:on-frame'."
  (when frame
    (cl-incf (etaf-video-mpv--session-received session))
    (cl-incf (etaf-video-mpv--session-presented session))
    (setf (etaf-video-mpv--session-buffering session) nil)
    (when-let* ((cb (etaf-video-mpv--session-on-frame session)))
      (funcall cb frame session))))

(defun etaf-video-mpv--render-frame (session)
  "Render one frame from SESSION synchronously and deliver it to `:on-frame'."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (unless (etaf-video-mpv--session-async-p session)
      (let* ((fmt (etaf-video-mpv--session-format session))
             (w (max 1 (etaf-video-mpv--session-width session)))
             (h (max 1 (etaf-video-mpv--session-height session)))
             (frame
              (pcase fmt
                ('canvas
                 (when-let* ((fn (etaf-video-mpv--session-canvas-spec-fn session))
                             (canvas (funcall fn)))
                   (and (etaf-video-mpv--native-render-canvas ctx canvas w h)
                        canvas)))
                ('tiff-file
                 (when-let* ((prefix (etaf-video-mpv--session-sync-ring-prefix session)))
                   (let* ((slot (or (etaf-video-mpv--session-sync-ring-slot session) 0))
                          (seq (1+ (or (etaf-video-mpv--session-sync-ring-seq session) 0)))
                          (path (format "%s-%d.tif" prefix slot)))
                     (when (etaf-video-mpv--native-render-tiff-file ctx path w h)
                       (setf (etaf-video-mpv--session-sync-ring-slot session)
                             (% (1+ slot) etaf-video-mpv--ring-slots)
                             (etaf-video-mpv--session-sync-ring-seq session) seq)
                       (list slot path seq)))))
                ('tiff (etaf-video-mpv--native-render-tiff ctx w h))
                ('ppm (etaf-video-mpv--native-render-ppm ctx w h))
                ('rgb24 (etaf-video-mpv--native-render-raw ctx w h 'rgb24))
                (_ (etaf-video-mpv--native-render-raw ctx w h 'gray)))))
        (etaf-video-mpv--deliver-frame session frame)))))

(defun etaf-video-mpv--drain-events (session &optional force-props)
  "Process pending libmpv events and EOF/buffering transitions on SESSION.
When FORCE-PROPS is nil, throttle synchronous `eof-reached' and
`paused-for-cache' property queries to 4 Hz so normal frame ticks avoid
repeated cross-thread libmpv lock acquisitions."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (let ((changed nil)
          (had-event nil))
      (dolist (ev (etaf-video-mpv--native-poll-events ctx))
        (setq had-event t)
        (pcase (plist-get ev :event)
          ('file-loaded
           (setf (etaf-video-mpv--session-file-loaded session) t
                 (etaf-video-mpv--session-ended session) nil
                 (etaf-video-mpv--session-error session) nil)
           (when-let* ((dur (etaf-video-mpv--native-get-property ctx "duration" 'float)))
             (setf (etaf-video-mpv--session-last-dur session) dur))
           (setq changed t))
          ('end-file
           (pcase (plist-get ev :reason)
             ('error
              (setf (etaf-video-mpv--session-error session)
                    (or (plist-get ev :error) "libmpv playback error")
                    (etaf-video-mpv--session-ended session) t
                    (etaf-video-mpv--session-playing session) nil
                    (etaf-video-mpv--session-buffering session) nil)
              (setq changed t))
             ('eof
              (setf (etaf-video-mpv--session-ended session) t
                    (etaf-video-mpv--session-playing session) nil
                    (etaf-video-mpv--session-buffering session) nil)
              (setq changed t))))
          ('playback-restart
           (when (> (etaf-video-mpv--session-presented session) 0)
             (setf (etaf-video-mpv--session-buffering session) nil))
           (setq changed t))))
      (let ((now (float-time))
            (last (or (etaf-video-mpv--session-last-prop-check session) 0.0)))
        (when (or force-props had-event (>= (- now last) 0.25))
          (setf (etaf-video-mpv--session-last-prop-check session) now)
          (let* ((loaded (etaf-video-mpv--session-file-loaded session))
                 (eof (and loaded
                           (etaf-video-mpv--native-get-property ctx "eof-reached" 'bool)))
                 (pfc (etaf-video-mpv--native-get-property ctx "paused-for-cache" 'bool))
                 (seeking (etaf-video-mpv--native-get-property ctx "seeking" 'bool)))
            (when (and eof (not (etaf-video-mpv--session-ended session)))
              (setf (etaf-video-mpv--session-ended session) t
                    (etaf-video-mpv--session-playing session) nil
                    (etaf-video-mpv--session-buffering session) nil)
              (setq changed t))
            (let* ((ended (etaf-video-mpv--session-ended session))
                   (err (etaf-video-mpv--session-error session))
                   (playing (etaf-video-mpv--session-playing session))
                   (awaiting-first
                    (and (not ended) (not err)
                         (or (not loaded)
                             (zerop (etaf-video-mpv--session-presented session)))))
                   (effective-buf
                    (and (not ended) (not err)
                         (or awaiting-first
                             (and playing (or pfc seeking))))))
              (unless (eq (and effective-buf t)
                          (and (etaf-video-mpv--session-buffering session) t))
                (setf (etaf-video-mpv--session-buffering session)
                      (and effective-buf t))
                (setq changed t))))))
      (when changed
        (etaf-video-mpv--notify session)))))

(defun etaf-video-mpv--schedule-tick (session delay)
  "Schedule SESSION's next one-shot display tick after DELAY seconds."
  (when-let* ((old (etaf-video-mpv--session-timer session)))
    (cancel-timer old)
    (setf (etaf-video-mpv--session-timer session) nil))
  (when (etaf-video-mpv--session-ctx session)
    (setf (etaf-video-mpv--session-timer session)
          (run-at-time (max 0.004 delay) nil #'etaf-video-mpv--tick session))))

(defun etaf-video-mpv--gpu-create (options &optional background)
  "Create an `egfx'-hosted GPU handle bound to a new `libmpv' context.
OPTIONS is the pre-init `(KEY . VALUE)' alist passed to `libmpv'.
BACKGROUND is an optional hex color string (default \"#050607\")."
  (when (etaf-video-mpv--gpu-available-p)
    (when-let* ((pair (etaf-video-mpv--native-create-egfx options))
                (ctx (car pair))
                (token (cdr pair)))
      (let* ((cell (list nil))
             (canvas (ignore-errors
                       (egfx-canvas
                        :in (list :rect-fn (lambda () (car cell)))
                        :backend 'native-gpu
                        :native-renderer 'etaf-mpv
                        :native-args token
                        :background (or background "#050607")
                        :occlusion 'hide
                        :fallback '(native-gpu)))))
        (if (and canvas (egfx-live-p canvas)
                 (eq (plist-get (egfx-canvas-info canvas) :backend) 'native-gpu))
            (etaf-video-mpv--gpu--make :ctx ctx :surface canvas :rect-cell cell)
          (when canvas (ignore-errors (egfx-close canvas)))
          (ignore-errors (etaf-video-mpv--native-destroy ctx))
          nil)))))

(defun etaf-video-mpv--gpu-configure (gpu frame x y w h visible &optional clip-rect)
  "Update `egfx'-hosted GPU handle geometry, clip box and visibility."
  (when (and gpu (etaf-video-mpv--gpu-p gpu))
    (let ((surf (etaf-video-mpv--gpu-surface gpu))
          (cell (etaf-video-mpv--gpu-rect-cell gpu)))
      (when (and surf (egfx-live-p surf))
        (setcar cell
                (when (and visible frame)
                  (list :frame frame
                        :x (float x) :y (float y)
                        :w (float w) :h (float h)
                        :clip (if clip-rect
                                  (list (float (nth 0 clip-rect))
                                        (float (nth 1 clip-rect))
                                        (float (nth 2 clip-rect))
                                        (float (nth 3 clip-rect)))
                                (list (float x) (float y)
                                      (float w) (float h)))
                        :visible t)))
        (egfx-refresh surf)))))

(defun etaf-video-mpv--gpu-hide (gpu)
  "Hide `egfx'-hosted GPU handle without destroying it."
  (etaf-video-mpv--gpu-configure gpu nil 0 0 0 0 nil))

(defun etaf-video-mpv--gpu-redraw (gpu)
  "Request an immediate GPU repaint on `egfx'-hosted GPU handle."
  (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                         (etaf-video-mpv--gpu-surface gpu)))
              ((egfx-live-p surf)))
    (egfx-refresh surf)))

(defun etaf-video-mpv--gpu-set-background (gpu hex)
  "Update the backdrop color of `egfx'-hosted GPU handle to HEX."
  (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                         (etaf-video-mpv--gpu-surface gpu)))
              ((egfx-live-p surf)))
    (ignore-errors (egfx-configure surf :background hex))))

(defun etaf-video-mpv--gpu-frame-count (gpu)
  "Return total presented frames reported by `egfx'-hosted GPU handle."
  (or (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                             (etaf-video-mpv--gpu-surface gpu)))
                  ((egfx-live-p surf)))
        (plist-get (egfx-canvas-info surf) :frames))
      0))

(defun etaf-video-mpv--gpu-snapshot-tiff (gpu width height)
  "Capture an in-memory uncompressed RGB24 TIFF snapshot from GPU without disk I/O."
  (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                         (etaf-video-mpv--gpu-surface gpu)))
              ((egfx-live-p surf)))
    (egfx-snapshot surf :width (max 1 width) :height (max 1 height) :format 'tiff)))

(defun etaf-video-mpv--gpu-destroy (gpu)
  "Close GPU's `egfx' canvas before releasing its `libmpv' context."
  (when (and gpu (etaf-video-mpv--gpu-p gpu))
    (when-let* ((cell (etaf-video-mpv--gpu-rect-cell gpu)))
      (setcar cell nil))
    (when-let* ((surf (etaf-video-mpv--gpu-surface gpu)))
      (setf (etaf-video-mpv--gpu-surface gpu) nil)
      (ignore-errors (egfx-close surf)))
    (when-let* ((ctx (etaf-video-mpv--gpu-ctx gpu)))
      (setf (etaf-video-mpv--gpu-ctx gpu) nil)
      (ignore-errors (etaf-video-mpv--native-destroy ctx)))))

(defun etaf-video-mpv--gpu-schedule-redraw (session &optional delay)
  "Request an immediate (and optional delayed) GPU repaint on SESSION."
  (when (and (etaf-video-mpv--session-gpu-p session)
             (etaf-video-mpv--session-gpu session))
    (etaf-video-mpv--gpu-redraw (etaf-video-mpv--session-gpu session))
    (when (and (numberp delay) (> delay 0))
      (run-at-time delay nil
                   (lambda (sess)
                     (when-let* ((g (etaf-video-mpv--session-gpu sess)))
                       (when (etaf-video-mpv--session-gpu-p sess)
                         (etaf-video-mpv--gpu-redraw g))))
                   session))))

(defun etaf-video-mpv--gpu-window-rect
    (window buffer spans disp-w disp-h cell-h &optional top-inset bottom-inset)
  "Compute clipped GPU overlay rect for SPANS in WINDOW displaying BUFFER.
Returns `(FX FY FW FH CLIP-X CLIP-Y CLIP-W CLIP-H FIRST-VIS-BEG)' or nil
when no part of the canvas intersects WINDOW's inside pixel edges.
Supports partial top and bottom scrolling by anchoring on the first visible
span row and projecting row 0's true origin above the window edge."
  (when (and window spans (> disp-w 0) (> disp-h 0))
    (let* ((first-beg (cadr (car spans)))
           (last-end (cddr (car (last spans))))
           (same-buf (eq (window-buffer window) buffer))
           (wstart (and same-buf (window-start window)))
           (wend (and same-buf (window-end window)))
           (in-range (or (not same-buf)
                         (and (integerp first-beg) (integerp last-end)
                              (< first-beg wend)
                              (> last-end wstart))))
           (anchor nil)
           (anchor-row 0)
           (anchor-beg nil))
      (when in-range
        (if (not same-buf)
            (let* ((posn (and first-beg (posn-at-point first-beg window)))
                   (xy (and posn (posn-x-y posn))))
              (when xy
                (setq anchor xy anchor-row 0 anchor-beg first-beg)))
          (let ((idx 0)
                (rest spans))
            (while (and rest (null anchor))
              (let* ((entry (car rest))
                     (beg (cadr entry))
                     (end (cddr entry)))
                (when (and (integerp beg) (integerp end)
                           (< beg wend) (> end wstart))
                  (let* ((posn (posn-at-point (max beg wstart) window))
                         (xy (and posn (posn-x-y posn))))
                    (when xy
                      (setq anchor xy anchor-row idx anchor-beg beg)))))
              (setq idx (1+ idx)
                    rest (cdr rest))))))
      (when anchor
        (let* ((edges (window-inside-pixel-edges window))
               (wl (nth 0 edges))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (wb (nth 3 edges))
               (ti (max 0 (or top-inset 0)))
               (bi (max 0 (or bottom-inset 0)))
               (row0-y (- (cdr anchor) (* anchor-row cell-h)))
               (fx (+ wl (car anchor)))
               (fy (+ wt row0-y ti))
               (fw disp-w)
               (fh (max 1 (- disp-h ti bi)))
               (clip-x wl)
               (clip-y wt)
               (clip-w (max 0 (- wr wl)))
               (clip-h (max 0 (- wb wt)))
               (vx1 (max fx clip-x))
               (vy1 (max fy clip-y))
               (vx2 (min (+ fx fw) (+ clip-x clip-w)))
               (vy2 (min (+ fy fh) (+ clip-y clip-h))))
          (when (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))
            (list fx fy fw fh clip-x clip-y clip-w clip-h anchor-beg)))))))

(defun etaf-video-mpv--session-gpu-configure
    (session frame x y w h visible &optional clip-rect)
  "Update SESSION's `egfx'-hosted GPU overlay geometry and visibility."
  (when (and (etaf-video-mpv--session-gpu-p session)
             (etaf-video-mpv--session-gpu session))
    (etaf-video-mpv--gpu-configure
     (etaf-video-mpv--session-gpu session) frame x y w h visible clip-rect)))

(defun etaf-video-mpv--session-gpu-snapshot (session width height)
  "Capture one in-memory RGB24 TIFF snapshot from GPU SESSION as `(BYTES . SEQ)'."
  (when (and (etaf-video-mpv--session-gpu-p session)
             (etaf-video-mpv--session-gpu session))
    (when-let* ((tiff (etaf-video-mpv--gpu-snapshot-tiff
                       (etaf-video-mpv--session-gpu session) width height)))
      (let ((seq (1+ (or (etaf-video-mpv--session-gpu-snapshot-seq session) 0))))
        (setf (etaf-video-mpv--session-gpu-snapshot-seq session) seq)
        (cons tiff seq)))))

(defun etaf-video-mpv--tick (session)
  "Adaptive one-shot display timer tick for libmpv SESSION."
  (setf (etaf-video-mpv--session-timer session) nil)
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (if (etaf-video-mpv--session-gpu-p session)
        (let* ((vis-fn (etaf-video-mpv--session-visible-p session))
               (visible (or (null vis-fn) (funcall vis-fn))))
          (etaf-video-mpv--drain-events session)
          (when-let* ((live-gpu (etaf-video-mpv--session-gpu session)))
            (when (etaf-video-mpv--session-file-loaded session)
              (let ((frames (etaf-video-mpv--gpu-frame-count live-gpu)))
                (when (> frames (etaf-video-mpv--session-presented session))
                  (let ((was-buf (etaf-video-mpv--session-buffering session)))
                    (setf (etaf-video-mpv--session-received session) frames
                          (etaf-video-mpv--session-presented session) frames
                          (etaf-video-mpv--session-buffering session) nil)
                    (when was-buf
                      (etaf-video-mpv--notify session))))))
            (when-let* ((sync-fn (etaf-video-mpv--session-gpu-sync-fn session)))
              (ignore-errors (funcall sync-fn)))
            (let ((delay
                   (cond
                    ((not visible) 0.25)
                    ((and (not (etaf-video-mpv--session-playing session))
                          (etaf-video-mpv--session-file-loaded session))
                     0.25)
                    ((zerop (etaf-video-mpv--session-presented session))
                     0.05)
                    (t 0.15))))
              (etaf-video-mpv--schedule-tick session delay))))
      (let* ((t0 (float-time))
             (vis-fn (etaf-video-mpv--session-visible-p session))
             (visible (or (null vis-fn) (funcall vis-fn)))
             (presented nil))
        (etaf-video-mpv--drain-events session)
        (when (and visible (etaf-video-mpv--session-ctx session))
          (if (etaf-video-mpv--session-async-p session)
              (when-let* ((frame (etaf-video-mpv--native-async-take ctx)))
                (setq presented t)
                (etaf-video-mpv--deliver-frame session frame))
            (when (etaf-video-mpv--native-frame-ready-p ctx)
              (setq presented t)
              (etaf-video-mpv--render-frame session))))
        (when (etaf-video-mpv--session-ctx session)
          (let* ((now (float-time))
                 (rate (max 1 (or (etaf-video-mpv--session-display-fps session) 24)))
                 (delay
                  (cond
                   ((not visible)
                    (setf (etaf-video-mpv--session-next-tick session) nil)
                    0.20)
                   ((and (not (etaf-video-mpv--session-playing session))
                         (etaf-video-mpv--session-file-loaded session))
                    (setf (etaf-video-mpv--session-next-tick session) nil)
                    0.10)
                   (presented
                    (let* ((interval (/ 1.0 rate))
                           (base (or (etaf-video-mpv--session-next-tick session) t0))
                           (target (+ base interval))
                           (floor (+ now 0.010)))
                      (when (< target floor)
                        (setq target floor))
                      (setf (etaf-video-mpv--session-next-tick session) target)
                      (- target now)))
                   (t
                    (setf (etaf-video-mpv--session-next-tick session) nil)
                    (max 0.012 (/ 0.5 rate))))))
            (etaf-video-mpv--schedule-tick session delay)))))))

(cl-defun etaf-video-mpv--session-create
    (spec &key (format 'ppm) width height (speed 1) fps (start 0)
          (audio nil) (volume 100) (loop nil) (playing t) on-frame on-state
          canvas-spec-fn visible-p gpu-sync-fn)
  "Create and start a libmpv playback session for normalized SPEC."
  (unless (etaf-video-mpv-available-p)
    (user-error "libmpv is not available; run M-x etaf-install-native (select etaf) and install libmpv"))
  (let* ((target (or (plist-get spec :target)
                     (plist-get spec :file)
                     (plist-get spec :url)))
         (want-gpu (and (eq format 'gpu) (etaf-video-mpv--gpu-available-p)))
         (gpu-p nil)
         (gpu (when want-gpu
                (etaf-video-mpv--gpu-create
                 (etaf-video-mpv--session-options
                  spec speed audio volume start playing t loop))))
         (ctx (and gpu (etaf-video-mpv--gpu-ctx gpu)))
         (eff-format format))
    (if (and gpu ctx)
        (setq gpu-p t
              eff-format 'gpu)
      (when gpu (etaf-video-mpv--gpu-destroy gpu) (setq gpu nil))
      (when want-gpu
        (setq eff-format (if (image-type-available-p 'tiff) 'tiff-file 'ppm)))
      (setq ctx (etaf-video-mpv--native-create
                 (etaf-video-mpv--session-options
                  spec speed audio volume start playing nil loop))))
    (unless target
      (if gpu
          (etaf-video-mpv--gpu-destroy gpu)
        (when ctx (etaf-video-mpv--native-destroy ctx)))
      (user-error "libmpv backend requires a local file or HTTP(S) URL source"))
    (unless ctx
      (user-error "Failed to initialize libmpv playback context"))
    (let* ((w (max 1 (or width 640)))
           (h (max 1 (or height 360)))
           (default-fps (or (and (boundp 'etaf-video-display-fps)
                                 (numberp etaf-video-display-fps)
                                 etaf-video-display-fps)
                            24))
           (rate (max 1 (round (or fps default-fps))))
           (async-p nil)
           (sync-prefix nil))
      (when (and (not gpu-p) (eq eff-format 'tiff-file))
        (let ((prefix (expand-file-name
                       (format "etaf-mpv-%d-%d"
                               (emacs-pid)
                               (cl-incf etaf-video-mpv--ring-counter))
                       temporary-file-directory)))
          (cond
           ((and (fboundp 'etaf-video-mpv--native-async-start)
                 (etaf-video-mpv--native-async-start
                  ctx prefix w h (max 1 (+ rate 1))))
            (setq async-p t))
           ((fboundp 'etaf-video-mpv--native-render-tiff-file)
            (setq sync-prefix prefix))
           (t
            (setq eff-format 'tiff)))))
      (let ((session (etaf-video-mpv--session--make
                      :ctx ctx :gpu gpu :spec spec :format eff-format
                      :width w :height h
                      :display-fps rate
                      :speed speed :audio (and audio t) :volume volume
                      :loop (and loop t)
                      :playing (and playing t)
                      :buffering (and playing t)
                      :received 0 :presented 0 :dropped 0
                      :on-frame on-frame :on-state on-state
                      :canvas-spec-fn canvas-spec-fn
                      :visible-p visible-p
                      :gpu-p gpu-p
                      :gpu-sync-fn gpu-sync-fn
                      :async-p async-p
                      :sync-ring-prefix sync-prefix
                      :sync-ring-slot 0 :sync-ring-seq 0
                      :last-prop-check 0.0
                      :last-pos (float (or start 0))
                      :last-dur (plist-get spec :duration))))
        (etaf-video-mpv--apply-list-options ctx spec)
        (etaf-video-mpv--native-command ctx (list "loadfile" target))
        (etaf-video-mpv--schedule-tick session (if gpu-p 0.030 0.010))
        session))))

(defun etaf-video-mpv--session-destroy (session)
  "Stop SESSION's timer and destroy its `egfx' GPU surface and `libmpv' context."
  (when-let* ((timer (etaf-video-mpv--session-timer session)))
    (cancel-timer timer)
    (setf (etaf-video-mpv--session-timer session) nil))
  (if-let* ((gpu (etaf-video-mpv--session-gpu session)))
      (progn
        (setf (etaf-video-mpv--session-gpu session) nil
              (etaf-video-mpv--session-ctx session) nil)
        (etaf-video-mpv--gpu-destroy gpu))
    (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
      (setf (etaf-video-mpv--session-ctx session) nil)
      (etaf-video-mpv--native-destroy ctx)))
  (when-let* ((prefix (etaf-video-mpv--session-sync-ring-prefix session)))
    (dotimes (i etaf-video-mpv--ring-slots)
      (ignore-errors (delete-file (format "%s-%d.tif" prefix i))))
    (setf (etaf-video-mpv--session-sync-ring-prefix session) nil))
  t)

(defun etaf-video-mpv--session-resize (session width height)
  "Resize SESSION's render output to WIDTH by HEIGHT in place without restarting."
  (let ((w (max 1 width))
        (h (max 1 height)))
    (setf (etaf-video-mpv--session-width session) w
          (etaf-video-mpv--session-height session) h)
    (cond
     ((etaf-video-mpv--session-gpu-p session)
      (when-let* ((sync-fn (etaf-video-mpv--session-gpu-sync-fn session)))
        (ignore-errors (funcall sync-fn)))
      (etaf-video-mpv--gpu-schedule-redraw session 0.016))
     ((etaf-video-mpv--session-async-p session)
      (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
        (etaf-video-mpv--native-async-resize ctx w h)
        (etaf-video-mpv--schedule-tick session 0.012)))
     (t
      (when (etaf-video-mpv--session-file-loaded session)
        (etaf-video-mpv--render-frame session)))))
  t)

(defun etaf-video-mpv--session-play (session)
  "Start or resume libmpv SESSION."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (when (etaf-video-mpv--session-ended session)
      (etaf-video-mpv--native-command ctx '("seek" "0" "absolute"))
      (setf (etaf-video-mpv--session-ended session) nil
            (etaf-video-mpv--session-last-pos session) 0.0))
    (etaf-video-mpv--native-set-property ctx "pause" nil)
    (setf (etaf-video-mpv--session-playing session) t)
    (etaf-video-mpv--schedule-tick session 0.008)
    (etaf-video-mpv--notify session))
  t)

(defun etaf-video-mpv--session-pause (session)
  "Pause libmpv SESSION."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (etaf-video-mpv--native-set-property ctx "pause" t)
    (setf (etaf-video-mpv--session-playing session) nil
          (etaf-video-mpv--session-buffering session) nil)
    (etaf-video-mpv--notify session))
  t)

(defun etaf-video-mpv--session-toggle (session)
  "Toggle libmpv SESSION between play and pause."
  (if (etaf-video-mpv--session-playing session)
      (etaf-video-mpv--session-pause session)
    (etaf-video-mpv--session-play session)))

(defun etaf-video-mpv--session-step (session)
  "Pause libmpv SESSION and step forward one frame."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (setf (etaf-video-mpv--session-playing session) nil)
    (etaf-video-mpv--native-command ctx '("frame-step"))
    (etaf-video-mpv--gpu-schedule-redraw session 0.025)
    (etaf-video-mpv--schedule-tick session 0.012)
    (etaf-video-mpv--notify session))
  t)

(defun etaf-video-mpv--session-step-back (session)
  "Pause libmpv SESSION and step backward one frame."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (setf (etaf-video-mpv--session-playing session) nil
          (etaf-video-mpv--session-ended session) nil)
    (etaf-video-mpv--native-command ctx '("frame-back-step"))
    (etaf-video-mpv--gpu-schedule-redraw session 0.025)
    (etaf-video-mpv--schedule-tick session 0.012)
    (etaf-video-mpv--notify session))
  t)

(defun etaf-video-mpv--session-seek (session seconds)
  "Seek libmpv SESSION to SECONDS."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (let* ((dur (or (etaf-video-mpv--native-get-property ctx "duration" 'float)
                    (etaf-video-mpv--session-last-dur session)))
           (target (max 0.0 (if (and (numberp dur) (> dur 0))
                                (min (float seconds) dur)
                              (float seconds)))))
      (if (etaf-video-mpv--session-file-loaded session)
          (etaf-video-mpv--native-command ctx (list "seek" (format "%.3f" target) "absolute"))
        (etaf-video-mpv--native-set-property ctx "start" (format "%.3f" target)))
      (setf (etaf-video-mpv--session-last-pos session) target
            (etaf-video-mpv--session-ended session) nil)
      (when (and (eq (plist-get (etaf-video-mpv--session-spec session) :kind) 'url)
                 (etaf-video-mpv--session-playing session))
        (setf (etaf-video-mpv--session-buffering session) t))
      (etaf-video-mpv--gpu-schedule-redraw session 0.030)
      (etaf-video-mpv--schedule-tick session 0.012)
      (etaf-video-mpv--notify session)))
  t)

(defun etaf-video-mpv--session-set-speed (session speed)
  "Set libmpv SESSION playback rate to SPEED seamlessly."
  (unless (and (numberp speed) (> speed 0))
    (user-error "Playback speed must be a positive number: %S" speed))
  (setf (etaf-video-mpv--session-speed session) speed)
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (etaf-video-mpv--native-set-property ctx "speed" (float speed)))
  (etaf-video-mpv--notify session)
  t)

(defun etaf-video-mpv--session-set-volume (session volume)
  "Set libmpv SESSION audio volume to VOLUME seamlessly."
  (unless (and (numberp volume) (<= 0 volume 100))
    (user-error "Audio volume must be between 0 and 100: %S" volume))
  (setf (etaf-video-mpv--session-volume session) volume)
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (etaf-video-mpv--native-set-property ctx "volume" (float volume)))
  (etaf-video-mpv--notify session)
  t)

(defun etaf-video-mpv--session-set-audio (session audio)
  "Enable or mute libmpv SESSION audio seamlessly."
  (setf (etaf-video-mpv--session-audio session) (and audio t))
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (etaf-video-mpv--native-set-property ctx "mute" (not audio)))
  (etaf-video-mpv--notify session)
  t)

(defun etaf-video-mpv--session-set-property (session name value)
  "Set libmpv property NAME to VALUE on SESSION."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (let ((res (etaf-video-mpv--native-set-property ctx name value)))
      (when (and (eq res t) (etaf-video-mpv--session-file-loaded session)
                 (not (etaf-video-mpv--session-playing session)))
        ;; Repaint paused frame immediately when visual/subtitle properties change.
        (cond
         ((etaf-video-mpv--session-gpu-p session)
          (etaf-video-mpv--gpu-schedule-redraw session 0.030))
         ((etaf-video-mpv--session-async-p session)
          (etaf-video-mpv--native-async-resize
           ctx
           (max 1 (etaf-video-mpv--session-width session))
           (max 1 (etaf-video-mpv--session-height session)))
          (etaf-video-mpv--schedule-tick session 0.012))
         ((etaf-video-mpv--native-frame-ready-p ctx)
          (etaf-video-mpv--render-frame session))))
      res)))

(defun etaf-video-mpv--session-get-property (session name &optional type)
  "Read libmpv property NAME from SESSION using optional TYPE."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (etaf-video-mpv--native-get-property ctx name (or type 'node))))

(defun etaf-video-mpv--session-command (session args)
  "Run libmpv command list ARGS on SESSION."
  (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
    (let* ((str-args (mapcar (lambda (a) (format "%s" a)) args))
           (res (etaf-video-mpv--native-command ctx str-args)))
      (when (and (eql res 0)
                 (etaf-video-mpv--session-file-loaded session)
                 (not (etaf-video-mpv--session-playing session))
                 (member (car str-args) '("sub-add" "sub-remove" "sub-reload")))
        (cond
         ((etaf-video-mpv--session-gpu-p session)
          (etaf-video-mpv--gpu-schedule-redraw session 0.035))
         ((etaf-video-mpv--session-async-p session)
          (etaf-video-mpv--native-async-resize
           ctx
           (max 1 (etaf-video-mpv--session-width session))
           (max 1 (etaf-video-mpv--session-height session)))
          (etaf-video-mpv--schedule-tick session 0.012))
         ((etaf-video-mpv--native-frame-ready-p ctx)
          (etaf-video-mpv--render-frame session))))
      res)))

(defun etaf-video-mpv--session-set-loop (session loop)
  "Enable or disable file looping on libmpv SESSION."
  (let ((flag (and loop t)))
    (setf (etaf-video-mpv--session-loop session) flag)
    (when-let* ((ctx (etaf-video-mpv--session-ctx session)))
      (etaf-video-mpv--native-set-property ctx "loop-file" (if flag "inf" "no")))
    (etaf-video-mpv--notify session))
  t)

(defun etaf-video-mpv--session-state (session)
  "Return libmpv SESSION's detached state plist."
  (etaf-video-mpv--drain-events session t)
  (let* ((ctx (etaf-video-mpv--session-ctx session))
         (spec (etaf-video-mpv--session-spec session)))
    (when (and (etaf-video-mpv--session-gpu-p session)
               (etaf-video-mpv--session-gpu session)
               (etaf-video-mpv--session-file-loaded session))
      (let ((frames (etaf-video-mpv--gpu-frame-count
                     (etaf-video-mpv--session-gpu session))))
        (when (> frames (etaf-video-mpv--session-presented session))
          (setf (etaf-video-mpv--session-received session) frames
                (etaf-video-mpv--session-presented session) frames
                (etaf-video-mpv--session-buffering session) nil))))
    (let* ((pos (or (and ctx (etaf-video-mpv--native-get-property ctx "time-pos" 'float))
                    (etaf-video-mpv--session-last-pos session)
                    0.0))
           (dur (or (and ctx (etaf-video-mpv--native-get-property ctx "duration" 'float))
                    (etaf-video-mpv--session-last-dur session)
                    (plist-get spec :duration)))
           (spd (or (and ctx (etaf-video-mpv--native-get-property ctx "speed" 'float))
                    (etaf-video-mpv--session-speed session)))
           (paused (if ctx
                       (etaf-video-mpv--native-get-property ctx "pause" 'bool)
                     (not (etaf-video-mpv--session-playing session))))
           (ended (and (etaf-video-mpv--session-ended session) t))
           (playing (and (not paused) (not ended) t))
           (sfps (or (and ctx (etaf-video-mpv--native-get-property ctx "container-fps" 'float))
                     (plist-get spec :fps))))
      (setf (etaf-video-mpv--session-last-pos session) pos
            (etaf-video-mpv--session-playing session) playing)
      (when dur (setf (etaf-video-mpv--session-last-dur session) dur))
      (list :engine 'mpv
            :source (or (plist-get spec :file) (plist-get spec :url) 'demo)
            :playing playing
            :position pos
            :duration dur
            :speed spd
            :format (etaf-video-mpv--session-format session)
            :width (etaf-video-mpv--session-width session)
            :height (etaf-video-mpv--session-height session)
            :display-fps (etaf-video-mpv--session-display-fps session)
            :source-fps sfps
            :received (etaf-video-mpv--session-received session)
            :presented (etaf-video-mpv--session-presented session)
            :dropped (etaf-video-mpv--session-dropped session)
            :audio (etaf-video-mpv--session-audio session)
            :loop (and (etaf-video-mpv--session-loop session) t)
            :buffering (and (etaf-video-mpv--session-buffering session) t)
            :error (etaf-video-mpv--session-error session)
            :ended ended))))

(provide 'etaf-media-mpv)
;;; etaf-media-mpv.el ends here
