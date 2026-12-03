;;; etaf-ui-media.el --- Floating media viewer and global media browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Universal floating media viewer (`etaf-media-viewer') and standalone command
;; (`etaf-media-open') for images, animated GIF/WebP, videos and audio.
;;
;; On graphical displays with `etaf-posframe' available, the viewer projects
;; into a centered dark-theater child frame over a softly dimmed parent canvas
;; so reading buffers keep their scroll position undisturbed.  On text
;; terminals or without `etaf-posframe', it degrades cleanly to an in-buffer
;; full-viewport overlay.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf-ui-surface)
(require 'etaf-ui-icon)
(require 'etaf-ui-selection)

;; Source dimensions are probed only when native images are available.
(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function dired-get-filename "dired" (&optional localp no-error-if-not-filep))
(declare-function etaf-video-player-open "etaf-video-player" (&optional source))

(defvar etaf-ui-media-use-posframe t
  "When non-nil, present `etaf-media-viewer' in a centered `etaf-posframe' window.
Applies on graphical displays when `etaf-posframe' is installed; text terminals
and headless sessions fall back automatically to an in-buffer overlay.")

(defcustom etaf-ui-media-viewer-theme 'auto
  "Color mode for `etaf-media-viewer' and `etaf-media-open'.
`auto' follows the host application's active ETAF Theme (or Emacs default face
when opened standalone).  `dark' always uses the dark theater palette; `light'
always uses the light gallery palette.  Pressing `t' inside an open viewer
toggles between light and darkroom contrast for the current session."
  :type '(choice (const :tag "Follow active theme" auto)
                 (const :tag "Dark theater" dark)
                 (const :tag "Light gallery" light))
  :group 'etaf)

(defvar etaf-ui--media-portal-counter 0
  "Counter generating unique keys for `etaf-media-viewer' posframe portals.")

(defun etaf-ui--media-video-driver (&optional ensure)
  "Return the registered `etaf-video-driver' plist, loading `etaf-media' if ENSURE."
  (when (and ensure (null etaf-video-driver) (locate-library "etaf-media"))
    (load "etaf-media" t t))
  etaf-video-driver)

(defun etaf-ui--media-display-metrics ()
  "Return active runtime display metrics plist, or nil when not mounted."
  (when-let* ((rt (or (etaf-current-runtime)
                      (etaf-runtime-for-buffer (current-buffer))))
              ((etaf-runtime-mounted-p rt)))
    (etaf-display-metrics rt)))

(defun etaf-ui--media-driver-call (fn &rest args)
  "Invoke driver control FN with ARGS, returning nil on `user-error'."
  (when (functionp fn)
    (condition-case nil
        (apply fn args)
      (user-error nil))))

(defun etaf-ui--media-posframe-host ()
  "Return the child-frame modal host function for media viewing, or nil.
Lazily loads `etaf-posframe' if available on `load-path' so it registers
its child-frame portal host without creating a circular package dependency."
  (when (and etaf-ui-media-use-posframe
             (not noninteractive)
             (plist-get (etaf-display-capabilities) :child-frame))
    (or (and (functionp etaf-ui-modal-host-function)
             etaf-ui-modal-host-function)
        (and (fboundp 'etaf-portal-host)
             (etaf-portal-host 'child-frame))
        (when (locate-library "etaf-posframe")
          (load "etaf-posframe" t t)
          (or (and (functionp etaf-ui-modal-host-function)
                   etaf-ui-modal-host-function)
              (and (fboundp 'etaf-portal-host)
                   (etaf-portal-host 'child-frame)))))))

(defun etaf-ui--media-restore-window-state (buffer win saved-point saved-win-start)
  "Restore SAVED-POINT and SAVED-WIN-START in BUFFER and WIN safely."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((lo (point-min))
             (hi (point-max))
             (pt (and (integer-or-marker-p saved-point)
                      (max lo (min hi (if (markerp saved-point)
                                          (marker-position saved-point)
                                        saved-point)))))
             (ws (and (integer-or-marker-p saved-win-start)
                      (max lo (min hi (if (markerp saved-win-start)
                                          (marker-position saved-win-start)
                                        saved-win-start)))))
             (target-win (or (and (window-live-p win)
                                  (eq (window-buffer win) buffer)
                                  win)
                             (get-buffer-window buffer t))))
        (when pt (goto-char pt))
        (when (window-live-p target-win)
          (when ws (set-window-start target-win ws t))
          (when pt (set-window-point target-win pt)))))))

(defun etaf-ui--media-ffplay-program ()
  "Return the configured ffplay executable name."
  (let ((fn (plist-get (etaf-ui--media-video-driver) :ffplay-program)))
    (or (and (functionp fn) (funcall fn))
        "ffplay")))

(defun etaf-ui--media-audio-mpv-p ()
  "Return non-nil when pure-audio `libmpv' playback is available."
  (when-let* ((drv (etaf-ui--media-video-driver t))
              (fn (plist-get drv :audio-mpv-available-p)))
    (and (functionp fn) (funcall fn) t)))

(defun etaf-ui--media-audio-playable-p ()
  "Return non-nil when either `libmpv' pure-audio or `ffplay' is available."
  (or (etaf-ui--media-audio-mpv-p)
      (and (executable-find (etaf-ui--media-ffplay-program)) t)))

(defun etaf-ui--media-audio-default ()
  "Return whether media playback defaults to audio enabled."
  (let ((fn (plist-get (etaf-ui--media-video-driver) :audio-default)))
    (if (functionp fn) (and (funcall fn) t) t)))

(defun etaf-ui--media-volume-default ()
  "Return the default media playback volume (0..100)."
  (let ((fn (plist-get (etaf-ui--media-video-driver) :volume-default)))
    (or (and (functionp fn) (funcall fn))
        100)))

(defconst etaf-ui--media-dark-colors
  '(:scrim "#0E1116" :card "#161B22" :fg "#E8ECF1" :muted "#8E99A8" :control "#C9D1DB"
    :track "#2A313B" :border "#2A3242" :hover "#1D2430" :appearance dark)
  "Dark theater palette for `etaf-media-viewer' darkroom mode.")

(defconst etaf-ui--media-light-colors
  '(:scrim "#F6F7F9" :card "#FFFFFF" :fg "#1C2128" :muted "#57606A" :control "#32383F"
    :track "#E4E8EE" :border "#C8D1DC" :hover "#E7ECF2" :appearance light)
  "Light gallery palette for `etaf-media-viewer' light mode.")

(defconst etaf-ui--media-speeds '(1 1.25 1.5 2 0.5)
  "Playback rates cycled by the speed control.")

(defconst etaf-ui--media-zoom-steps '(0.5 0.75 1.0 1.25 1.5 2.0 3.0)
  "Image zoom levels stepped by `-' and `+'.")

(defconst etaf-ui--media-gutter 6
  "Columns reserved on each side of the stage for navigation arrows.")

(defconst etaf-ui--media-browser-extensions
  '("png" "jpg" "jpeg" "gif" "webp" "svg" "bmp" "tiff" "tif" "avif" "ico"
    "mp4" "mov" "m4v" "webm" "avi" "mkv" "ogv" "mpg" "mpeg" "wmv" "flv" "3gp"
    "mp3" "wav" "ogg" "opus" "flac" "m4a" "aac")
  "File extensions recognized by `etaf-media-open' folder browsing.")

(defun etaf-ui--media-resolve-token-hex (theme key)
  "Resolve semantic token KEY against THEME plist to #RRGGBB, or nil."
  (when (and theme (plist-member theme key))
    (etaf-ui--color-hex
     (etaf-ui--resolve-theme-token theme (etaf-ui--style-token key)))))

(defun etaf-ui--media-resolve-palette (&optional host-theme override)
  "Resolve viewer color palette from HOST-THEME and optional OVERRIDE mode.
OVERRIDE (`dark' or `light') takes precedence over `etaf-ui-media-viewer-theme'.
In `auto' mode, derives surface, ink, control, track, border and hover colors
from HOST-THEME (or the active ETAF Theme / Emacs default face)."
  (let ((mode (or override etaf-ui-media-viewer-theme 'auto)))
    (pcase mode
      ('dark etaf-ui--media-dark-colors)
      ('light etaf-ui--media-light-colors)
      (_
       (let* ((th (or host-theme (etaf-ui--current-theme-plist)))
              (bg (or (etaf-ui--media-resolve-token-hex th :ui-bg)
                      (etaf-ui--media-resolve-token-hex th :ui-panel-bg)
                      (etaf-ui--color-hex (face-background 'default nil t))))
              (fg (or (etaf-ui--media-resolve-token-hex th :ui-fg)
                      (etaf-ui--media-resolve-token-hex th :ui-panel-fg)
                      (etaf-ui--color-hex (face-foreground 'default nil t)))))
         (if (and bg fg)
             (let* ((lum (or (etaf-ui--color-luminance bg) 0.0))
                    (dark-p (< lum 0.5))
                    (panel-bg (or (etaf-ui--media-resolve-token-hex th :ui-panel-bg) bg))
                    (scrim (if dark-p
                               (etaf-ui-color-mix bg "#000000" 0.14)
                             (if (equal panel-bg bg)
                                 (etaf-ui-color-mix bg fg 0.025)
                               panel-bg)))
                    (card (if dark-p
                              (etaf-ui-color-mix scrim fg 0.055)
                            (etaf-ui-color-mix scrim "#FFFFFF" 0.72)))
                    (muted (or (etaf-ui--media-resolve-token-hex th :ui-muted-fg)
                               (etaf-ui-color-mix fg scrim 0.38)))
                    (control (etaf-ui-color-mix fg scrim 0.14))
                    (track (etaf-ui-color-mix scrim fg (if dark-p 0.12 0.09)))
                    (border (or (etaf-ui--media-resolve-token-hex th :ui-border)
                                (etaf-ui--media-resolve-token-hex th :ui-panel-border)
                                (etaf-ui-color-mix scrim fg 0.22)))
                    (hover (etaf-ui-color-mix scrim fg (if dark-p 0.10 0.07))))
               (list :scrim scrim :card card :fg fg :muted muted :control control
                     :track track :border border :hover hover
                     :appearance (if dark-p 'dark 'light)))
           (if (eq (frame-parameter nil 'background-mode) 'light)
               etaf-ui--media-light-colors
             etaf-ui--media-dark-colors)))))))

(defun etaf-ui--media-theme-plist (palette &optional accent)
  "Build an ETAF UI theme plist from viewer PALETTE and ACCENT."
  (let ((scrim (plist-get palette :scrim))
        (fg (plist-get palette :fg))
        (muted (plist-get palette :muted))
        (border (plist-get palette :border)))
    (list :ui-bg scrim
          :ui-panel-bg scrim
          :ui-panel-fg fg
          :ui-fg fg
          :ui-muted-fg muted
          :ui-panel-border border
          :ui-border border
          :ui-accent (or accent "#3B82F6"))))

(defvar etaf-ui--media-audio-meta-cache (make-hash-table :test #'equal)
  "Cached audio metadata and extracted cover paths keyed by file identity.")

(defvar etaf-ui--media-audio-meta-pending (make-hash-table :test #'equal)
  "In-flight async audio metadata/cover callback lists keyed by file identity.")

(defun etaf-ui--media-audio-tag (tags &rest keys)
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

(defun etaf-ui--media-audio-format-khz (rate)
  "Format sample RATE in Hz as a concise kHz string, or nil."
  (let ((n (cond ((numberp rate) (float rate))
                 ((stringp rate) (string-to-number rate))
                 (t 0.0))))
    (when (> n 0)
      (let ((khz (/ n 1000.0)))
        (if (= khz (floor khz))
            (format "%d kHz" (floor khz))
          (format "%.1f kHz" khz))))))

(defun etaf-ui--media-audio-format-kbps (rate)
  "Format bit RATE in bits/sec as a concise kbps string, or nil."
  (let ((n (cond ((numberp rate) (float rate))
                 ((stringp rate) (string-to-number rate))
                 (t 0.0))))
    (when (>= n 1000)
      (format "%d kbps" (round (/ n 1000.0))))))

(defun etaf-ui--media-audio-cover-path (cache-id)
  "Return cached JPEG cover path for CACHE-ID."
  (expand-file-name
   (format "%s.jpg" cache-id)
   (expand-file-name "etaf-media-covers" temporary-file-directory)))

(defun etaf-ui--media-audio-cover-ready-p (path)
  "Return non-nil when extracted cover PATH exists and is non-empty."
  (and (file-readable-p path)
       (> (or (file-attribute-size (file-attributes path)) 0) 0)))

(defun etaf-ui--media-audio-store-meta (key result)
  "Cache audio metadata RESULT under KEY."
  (when (>= (hash-table-count etaf-ui--media-audio-meta-cache) 128)
    (clrhash etaf-ui--media-audio-meta-cache))
  (puthash key result etaf-ui--media-audio-meta-cache))

(defun etaf-ui--media-audio-extract-cover-async (file cache-id key base-result cbs)
  "Extract embedded album artwork from FILE asynchronously and notify CBS."
  (let* ((out (etaf-ui--media-audio-cover-path cache-id))
         (dir (file-name-directory out))
         (ffmpeg (executable-find "ffmpeg")))
    (cond
     ((etaf-ui--media-audio-cover-ready-p out)
      (let ((full (plist-put (copy-sequence base-result) :cover out)))
        (etaf-ui--media-audio-store-meta key full)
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
                            (etaf-ui--media-audio-cover-ready-p tmp))
                   (condition-case nil (rename-file tmp out t) (file-error nil))
                   (when (etaf-ui--media-audio-cover-ready-p out)
                     (let ((full (plist-put (copy-sequence base-result) :cover out)))
                       (etaf-ui--media-audio-store-meta key full)
                       (dolist (cb cbs)
                         (when (functionp cb) (funcall cb))))))
                 (when (file-exists-p tmp)
                   (condition-case nil (delete-file tmp) (file-error nil))))))
          (error nil)))))))

(defun etaf-ui--media-audio-metadata (src &optional on-ready)
  "Return metadata plist for local audio SRC without blocking the UI thread.
Returns cached tags/cover immediately on cache hit.  On a cold file during
interactive sessions, returns an instant file-stat fallback and probes ID3
tags plus embedded album cover asynchronously via `ffprobe'/`ffmpeg',
invoking ON-READY when richer metadata becomes available."
  (when (and (stringp src)
             (not (string-match-p "\\`https?://" src))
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
           (cached (gethash key etaf-ui--media-audio-meta-cache missing)))
      (if (not (eq cached missing))
          cached
        (let* ((ext (upcase (or (file-name-extension true) "")))
               (parent (file-name-nondirectory
                        (directory-file-name (file-name-directory true))))
               (size-str (and fsize (etaf-ui--media-human-size fsize)))
               (codec (unless (string-empty-p ext) ext))
               (fallback (list :title nil :artist nil :album nil
                               :codec codec :bitrate nil
                               :sample-rate nil :channels nil
                               :size size-str
                               :folder (unless (string-empty-p parent) parent)
                               :cover nil))
               (ffprobe (and (not noninteractive) (executable-find "ffprobe"))))
          (if (not ffprobe)
              (progn
                (etaf-ui--media-audio-store-meta key fallback)
                fallback)
            (let ((existing (gethash key etaf-ui--media-audio-meta-pending)))
              (if existing
                  (when (functionp on-ready)
                    (puthash key (cons on-ready existing)
                             etaf-ui--media-audio-meta-pending))
                (puthash key (if (functionp on-ready) (list on-ready) (list #'ignore))
                         etaf-ui--media-audio-meta-pending)
                (let ((buf (generate-new-buffer " *etaf-ui audio-meta*")))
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
                           (let ((cbs (gethash key etaf-ui--media-audio-meta-pending))
                                 (title nil) (artist nil) (album nil)
                                 (res-codec codec) (bitrate nil)
                                 (sample-rate nil) (channels nil)
                                 (has-cover nil) (cover nil))
                             (remhash key etaf-ui--media-audio-meta-pending)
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
                                       (setq title (etaf-ui--media-audio-tag tags "title")
                                             artist (etaf-ui--media-audio-tag
                                                     tags "artist" "album_artist" "composer")
                                             album (etaf-ui--media-audio-tag tags "album")
                                             has-cover (and cover-stream t))
                                       (when-let* ((cn (alist-get 'codec_name audio-stream))
                                                   ((stringp cn)) ((not (string-empty-p cn))))
                                         (setq res-codec (if (string-prefix-p "pcm_" (downcase cn))
                                                             "PCM"
                                                           (upcase cn))))
                                       (setq bitrate
                                             (etaf-ui--media-audio-format-kbps
                                              (or (alist-get 'bit_rate audio-stream)
                                                  (alist-get 'bit_rate fmt)))
                                             sample-rate
                                             (etaf-ui--media-audio-format-khz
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
                                                      (let ((p (etaf-ui--media-audio-cover-path cache-id)))
                                                        (when (etaf-ui--media-audio-cover-ready-p p) p))))
                                    (result
                                     (list :title title :artist artist :album album
                                           :codec res-codec :bitrate bitrate
                                           :sample-rate sample-rate :channels channels
                                           :size size-str
                                           :folder (unless (string-empty-p parent) parent)
                                           :cover (or ready-cover cover))))
                               (etaf-ui--media-audio-store-meta key result)
                               (dolist (cb cbs)
                                 (when (functionp cb) (funcall cb)))
                               (when (and cache-id (not ready-cover))
                                 (etaf-ui--media-audio-extract-cover-async
                                  true cache-id key result cbs)))))))
                    (error
                     (remhash key etaf-ui--media-audio-meta-pending)
                     (when (buffer-live-p buf) (kill-buffer buf)))))))
            fallback))))))

(defun etaf-ui--media-audio-stage
    (stage-ref src title caption palette accent playing-p stage-px stage-rows cw lh toggle
               &optional on-meta-ready)
  "Render a balanced, padded editorial Now Playing card for audio SRC."
  (let* ((meta (etaf-ui--media-audio-metadata src on-meta-ready))
         (stage-cols (max 24 (floor (/ (float stage-px) (max 1 cw)))))
         (wide-p (and (>= stage-cols 64) (>= stage-rows 12)))
         (dark-p (eq (plist-get palette :appearance) 'dark))
         (card-bg (or (plist-get palette :card) (plist-get palette :track)))
         (border-col (plist-get palette :border))
         (fg (plist-get palette :fg))
         (ctrl (plist-get palette :control))
         (muted (plist-get palette :muted))
         (art-bg (etaf-ui-color-mix card-bg accent (if dark-p 0.14 0.08)))
         (raw-title (or (plist-get meta :title)
                        (and (stringp title) (not (string-empty-p title))
                             (file-name-sans-extension title))
                        (and (stringp src) (not (string-empty-p src))
                             (file-name-sans-extension (file-name-nondirectory src)))
                        "音频"))
         (artist (plist-get meta :artist))
         (album (plist-get meta :album))
         (codec (plist-get meta :codec))
         (specs (mapconcat #'identity
                           (delq nil (list codec
                                           (plist-get meta :bitrate)
                                           (plist-get meta :sample-rate)
                                           (plist-get meta :channels)))
                           " · "))
         (specs-str (unless (string-empty-p specs) specs))
         (file-meta (mapconcat #'identity
                               (delq nil (list (plist-get meta :size)
                                               (plist-get meta :folder)))
                               "  ·  "))
         (footer-str (cond
                      ((and (stringp caption) (not (string-empty-p caption)))
                       caption)
                      ((not (string-empty-p file-meta)) file-meta)
                      (t nil)))
         (cover (and (plist-get (etaf-display-capabilities) :pixels)
                     (plist-get meta :cover)))
         (descent (or (plist-get (etaf-ui--media-display-metrics) :descent) 3))
         (cover-inset-p (>= descent 3)))
    (cl-flet ((make-art (art-cols art-rows)
                (if cover
                    (etaf-node 'box
                               (list :width 'max-content :flex-shrink 0
                                     :background-color card-bg
                                     :border (list '(px 1) 'solid border-col)
                                     :padding (if cover-inset-p
                                                  '((lh 0) (px 2))
                                                '((px 2) (px 2))))
                               (list (etaf-node 'image
                                                (append (list :src cover
                                                              :columns art-cols
                                                              :rows art-rows)
                                                        (when cover-inset-p
                                                          (list :inset '(3 . 3))))
                                                nil)))
                  (etaf-node 'flex
                             (list :flex-direction 'column :justify-content 'center
                                   :align-items 'center :row-gap '(lh 1)
                                   :width (list 'ch (+ art-cols 2))
                                   :height (list 'lh art-rows)
                                   :flex-shrink 0
                                   :background-color art-bg
                                   :border (list '(px 1) 'solid border-col))
                             (delq nil
                                   (list (etaf-node 'etaf-ui-icon
                                                    (list :name 'music :set 'svg
                                                          :size (if (>= art-rows 8) 2.2 1.6)
                                                          :lines (if (>= art-rows 8) 2 1)
                                                          :min-width 6
                                                          :color accent)
                                                    nil)
                                         (when codec
                                           (etaf-node 'text (list :color muted
                                                                  :font-weight 'bold)
                                                      (list codec))))))))
              (status-node ()
                (etaf-node 'text
                           (list :color (if playing-p accent muted)
                                 :font-weight 'bold)
                           (list (if playing-p "● 正在播放" "○ 已暂停")))))
      (if wide-p
          (let* ((card-cols (min 104 (max 62 (min (- stage-cols 6)
                                                  (round (* stage-cols 0.70))))))
                 (inner-cols (max 44 (- card-cols 10)))
                 (base-rows (min 13 (max 8 (- stage-rows 8))))
                 (raw-cols (round (/ (* base-rows (float lh)) (max 1.0 (float cw)))))
                 (max-cols (max 16 (- inner-cols 44)))
                 (art-cols (max 16 (min 32 raw-cols max-cols)))
                 (art-rows (max 7 (min base-rows
                                       (round (/ (* art-cols (float cw))
                                                 (max 1.0 (float lh)))))))
                 (info-cols (max 28 (- inner-cols art-cols 6))))
            (etaf-node
             'box
             (list :ref stage-ref
                   :tab-index -1
                   :width (list 'ch card-cols)
                   :background-color card-bg
                   :border (list '(px 1) 'solid border-col)
                   :padding '((lh 2) (ch 4))
                   :on-press toggle
                   :pointer 'hand
                   :help-echo "播放/暂停 (Space)")
             (list
              (etaf-node
               'flex
               (list :width 'stretch :align-items 'center :column-gap '(ch 4))
               (list
                (make-art art-cols art-rows)
                (etaf-node
                 'flex
                 (list :flex-direction 'column :justify-content 'center
                       :row-gap '(lh 1)
                       :width (list 'ch info-cols) :min-width '(ch 0))
                 (delq nil
                       (list
                        (etaf-node 'flex
                                   (list :width 'stretch :align-items 'center
                                         :column-gap '(ch 2) :flex-wrap 'wrap)
                                   (delq nil
                                         (list (status-node)
                                               (when specs-str
                                                 (etaf-node 'text (list :color muted)
                                                            (list specs-str))))))
                        (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                   (list (etaf-node 'text
                                                    (list :color fg :font-weight 'bold)
                                                    (list raw-title))))
                        (when (or artist album)
                          (etaf-node
                           'box (list :width 'stretch :wrap-mode 'word)
                           (delq nil
                                 (list (when artist
                                         (etaf-node 'text (list :color ctrl)
                                                    (list artist)))
                                       (when (and artist album)
                                         (etaf-node 'text (list :color muted)
                                                    (list "  ·  ")))
                                       (when album
                                         (etaf-node 'text (list :color muted)
                                                    (list album)))))))
                        (when footer-str
                          (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                     (list (etaf-node 'text (list :color muted)
                                                      (list footer-str)))))))))))))
        ;; Compact / narrow stage: centered vertical card with generous padding.
        (let* ((card-cols (max 28 (min 56 (- stage-cols 4))))
               (show-art (and (>= stage-rows 14) (>= card-cols 36)))
               (art-rows 6)
               (art-cols (max 10 (min 16 (round (/ (* art-rows (float lh))
                                                   (max 1.0 (float cw))))))))
          (etaf-node
           'box
           (list :ref stage-ref
                 :tab-index -1
                 :width (list 'ch card-cols)
                 :background-color card-bg
                 :border (list '(px 1) 'solid border-col)
                 :padding '((lh 1) (ch 3))
                 :on-press toggle
                 :pointer 'hand
                 :help-echo "播放/暂停 (Space)")
           (list
            (etaf-node
             'flex
             (list :flex-direction 'column :justify-content 'center
                   :align-items 'center :width 'stretch :row-gap '(lh 1))
             (delq nil
                   (list
                    (if show-art
                        (make-art art-cols art-rows)
                      (etaf-node 'etaf-ui-icon
                                 (list :name 'music :set 'svg :size 1.6
                                       :min-width 4 :color accent)
                                 nil))
                    (etaf-node 'box (list :width 'stretch :text-align 'center
                                          :wrap-mode 'word)
                               (list (etaf-node 'text (list :color fg :font-weight 'bold)
                                                (list raw-title))))
                    (when (or artist album)
                      (etaf-node 'box (list :width 'stretch :text-align 'center
                                            :wrap-mode 'word)
                                 (list (etaf-node 'text (list :color ctrl)
                                                  (list (mapconcat #'identity
                                                                   (delq nil (list artist album))
                                                                   "  ·  "))))))
                    (etaf-node 'flex
                               (list :justify-content 'center :align-items 'center
                                     :column-gap '(ch 2) :flex-wrap 'wrap)
                               (delq nil
                                     (list (status-node)
                                           (when specs-str
                                             (etaf-node 'text (list :color muted)
                                                        (list specs-str))))))
                    (when footer-str
                      (etaf-node 'box (list :width 'stretch :text-align 'center
                                            :wrap-mode 'word)
                                 (list (etaf-node 'text (list :color muted)
                                                  (list footer-str)))))))))))))))

(defun etaf-ui--media-clock (seconds)
  "Return SECONDS as M:SS, or H:MM:SS from one hour."
  (let ((total (max 0 (floor (or seconds 0)))))
    (if (>= total 3600)
        (format "%d:%02d:%02d" (/ total 3600) (/ (% total 3600) 60) (% total 60))
      (format "%d:%02d" (/ total 60) (% total 60)))))

(defvar etaf-ui--media-active-audio-stop nil
  "Zero-argument callback stopping whichever inline or viewer audio plays now.")

(defun etaf-ui--media-stop-active-audio (&optional except)
  "Stop any currently playing audio unless its stopper is `eq' to EXCEPT."
  (let ((fn etaf-ui--media-active-audio-stop))
    (when (and (functionp fn) (not (eq fn except)))
      (setq etaf-ui--media-active-audio-stop nil)
      (funcall fn))))

(defun etaf-ui--media-audio-start (src position speed volume on-exit)
  "Start an ffplay process for audio SRC at POSITION, SPEED and VOLUME.
ON-EXIT receives the process when it stops.  Return the process, or nil
when ffplay is unavailable or the process cannot start."
  (when-let* ((program (executable-find (etaf-ui--media-ffplay-program))))
    (let ((buffer (generate-new-buffer " *etaf-ui audio*")))
      (condition-case nil
          (make-process
           :name "etaf-ui-audio"
           :command (append (list program "-nodisp" "-autoexit" "-hide_banner"
                                  "-loglevel" "error"
                                  "-ss" (format "%.3f" (max 0 position))
                                  "-volume" (number-to-string (round volume)))
                            (when (and (numberp speed) (/= speed 1))
                              (list "-af" (format "atempo=%s" speed)))
                            (list src))
           :buffer buffer
           :coding '(no-conversion . no-conversion)
           :connection-type 'pipe
           :noquery t
           :sentinel (lambda (process _event)
                       (when (memq (process-status process) '(exit signal))
                         (when (buffer-live-p (process-buffer process))
                           (kill-buffer (process-buffer process)))
                         (funcall on-exit process))))
        (error (when (buffer-live-p buffer) (kill-buffer buffer)) nil)))))

(defun etaf-ui--media-remote-url-p (src)
  "Return non-nil when SRC names an HTTP(S) URL (string or plist `:url')."
  (let ((target (cond ((stringp src) src)
                      ((consp src) (plist-get src :url)))))
    (and (stringp target)
         (string-match-p "\\`https?://" (downcase target)))))

(defun etaf-ui--media-with-start (src start-position)
  "Attach positive START-POSITION seconds to video source SRC."
  (if (and (numberp start-position) (> start-position 0.25))
      (cond
       ((consp src)
        (plist-put (copy-sequence src) :start (float start-position)))
       ((etaf-ui--media-remote-url-p src)
        (list :url src :start (float start-position)))
       ((stringp src)
        (list :file src :start (float start-position)))
       (t src))
    src))

(defun etaf-ui--media-natural-size (kind src size)
  "Return the pixel (WIDTH . HEIGHT) of SRC of KIND, preferring SIZE.
Remote HTTP(S) videos never block `:render' with a synchronous ffprobe."
  (or (and (consp size) (numberp (car size)) (numberp (cdr size))
           (> (car size) 0) (> (cdr size) 0)
           size)
      (pcase kind
        ((or 'image 'animation)
         (or (when-let* ((drv (etaf-ui--media-video-driver t))
                         (probe-fn (plist-get drv :probe))
                         ((stringp src))
                         (info (and (functionp probe-fn)
                                    (funcall probe-fn src :kind kind)))
                         ((numberp (plist-get info :width)))
                         ((numberp (plist-get info :height))))
               (cons (plist-get info :width) (plist-get info :height)))
             (when (and (display-images-p)
                        (fboundp 'image-size)
                        (or (not (stringp src)) (file-readable-p src)))
               (condition-case nil
                   (when-let* ((spec (if (stringp src) (create-image src) src)))
                     (image-size spec t))
                 (file-error nil)))))
        ('video
         (unless (etaf-ui--media-remote-url-p src)
           (when-let* ((drv (etaf-ui--media-video-driver t))
                       (fn (plist-get drv :source-info))
                       (info (etaf-ui--media-driver-call fn src)))
             (when (and (numberp (plist-get info :width))
                        (numberp (plist-get info :height)))
               (cons (plist-get info :width) (plist-get info :height)))))))
      '(16 . 9)))

(defun etaf-ui--media-grid (natural width-px rows upscale &optional zoom)
  "Fit NATURAL pixel size into WIDTH-PX by ROWS lines as (COLUMNS . ROWS).
Keep the aspect ratio; enlarge beyond the natural size when UPSCALE or when
numeric ZOOM specifies a scale multiplier (e.g. 1.0 for 100%, 1.5 for 150%)."
  (let* ((cell (etaf-ui--canvas-cell))
         (cw (max 1 (car cell)))
         (lh (max 1 (cdr cell)))
         (width (float (max 1 (car natural))))
         (height (float (max 1 (cdr natural)))))
    (if (and (numberp zoom) (> zoom 0))
        (cons (max 2 (round (/ (* width zoom) cw)))
              (max 1 (round (/ (* height zoom) lh))))
      (let* ((scale (min (/ width-px width) (/ (* rows lh) height)))
             (scale (if upscale scale (min scale 1.0))))
        (cons (max 2 (min (max 2 (floor width-px cw)) (round (/ (* width scale) cw))))
              (max 1 (min rows (round (/ (* height scale) lh)))))))))

(defun etaf-ui--media-step-zoom (current delta natural stage-px stage-rows)
  "Step CURRENT zoom (`fit' or float) by DELTA (+1 or -1) for NATURAL size."
  (let* ((cell (etaf-ui--canvas-cell))
         (lh (max 1 (cdr cell)))
         (fit-scale (min 1.0
                         (/ (float stage-px) (float (max 1 (car natural))))
                         (/ (float (* stage-rows lh)) (float (max 1 (cdr natural))))))
         (base (if (numberp current) (float current) fit-scale)))
    (if (> delta 0)
        (or (cl-find-if (lambda (s) (> s (+ base 0.05))) etaf-ui--media-zoom-steps)
            (car (last etaf-ui--media-zoom-steps)))
      (or (cl-find-if (lambda (s) (< s (- base 0.05)))
                      (reverse etaf-ui--media-zoom-steps))
          (car etaf-ui--media-zoom-steps)))))

(etaf-define-component etaf-ui--media-control
    (&key icon label help on-press (width 4) ref palette)
  "Render one fixed-width transport control: an icon or a short LABEL."
  :render
  (let* ((pal (or palette (etaf-ui--media-resolve-palette)))
         (ctrl (plist-get pal :control))
         (fg (plist-get pal :fg))
         (hover (plist-get pal :hover)))
    (etaf-node
     'box
     (list :width (list 'ch width) :height '(lh 1) :text-align 'center
           :flex-shrink 0
           :color ctrl :role 'button
           :aria-label help :help-echo help :tab-index -1 :ref ref
           :hover-style (list :color fg :background-color hover)
           :on-press on-press)
     (list (if icon
               (etaf-node 'etaf-ui-icon
                          (list :name icon :set 'svg :size 0.9 :min-width width
                                :color ctrl)
                          nil)
             (etaf-node 'text nil (list label)))))))

(etaf-define-component etaf-ui--media-viewer-open
    (&key kind src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player autoplay (loop :default)
          audio volume start-position in-portal host-theme)
  "Render the open media viewer and own its keys, zoom and playback polling."
  :bindings
  ((panel (etaf-local-ref 'panel))
   (header (etaf-local-ref 'header))
   (stage (etaf-local-ref 'stage))
   (footer (etaf-local-ref 'footer))
   (buffer (if-let* ((runtime (etaf-current-runtime)))
               (etaf-runtime-buffer runtime)
             (current-buffer)))
   (handle (make-symbol "etaf-media-viewer"))
   (kind-input (etaf-prop 'kind))
   (src-input (etaf-prop 'src))
   (duration-input (etaf-prop 'duration))
   (autoplay-input (etaf-prop 'autoplay))
   (start-position-input (etaf-prop 'start-position))
   (close-input (etaf-prop 'on-close))
   (previous-input (etaf-prop 'on-previous))
   (next-input (etaf-prop 'on-next))
   (ended-input (etaf-prop 'on-ended))
   (player-input (etaf-prop 'on-open-player))
   (theme-override (etaf-ref nil :name "media-theme-override"))
   (theme-state-box (list 'dark 'dark))
   (audio-meta-rev (etaf-ref 0 :name "media-audio-meta-rev"))
   (playing (etaf-ref nil :name "media-playing"))
   (position (etaf-ref (float (or start-position 0)) :name "media-position"))
   (total-time (etaf-ref 0 :name "media-duration"))
   (anim-frame (etaf-ref 0 :name "media-anim-frame"))
   (anim-count (etaf-ref 1 :name "media-anim-count"))
   (zoom-ref (etaf-ref 'fit :name "media-zoom"))
   (zoom-src-box (list src))
   (stage-metrics-box (list '(16 . 9) 800 20))
   (speed (etaf-ref 1 :name "media-speed"))
   (audio-ref (etaf-ref (if (eq audio :default) (etaf-ui--media-audio-default) (and audio t))
                        :name "media-audio"))
   (volume-ref (etaf-ref (max 0 (min 100 (round (or volume (etaf-ui--media-volume-default)))))
                         :name "media-volume"))
   (ended-seen nil)
   (ended-src nil)
   (duration-value
    (lambda ()
      (if (eq (etaf-value kind-input) 'audio)
          (let ((d (etaf-value duration-input))
                (t0 (etaf-value total-time)))
            (if (and (numberp d) (> d 0)) d (or t0 0)))
        (etaf-value total-time))))
   (clock (etaf-computed
           (lambda ()
             (format "%s / %s"
                     (etaf-ui--media-clock (etaf-value position))
                     (etaf-ui--media-clock (funcall duration-value))))))
   (anim-counter (etaf-computed
                  (lambda ()
                    (format "%d / %d"
                            (1+ (etaf-value anim-frame))
                            (max 1 (etaf-value anim-count))))))
   (anim-progress (etaf-computed
                   (lambda ()
                     (let ((total (max 1 (etaf-value anim-count))))
                       (if (> total 1)
                           (min 100 (* 100.0 (/ (float (1+ (etaf-value anim-frame))) total)))
                         100)))))
   (progress (etaf-computed
              (lambda ()
                (let ((total (funcall duration-value)))
                  (if (> total 0)
                      (min 100 (* 100.0 (/ (etaf-value position) total)))
                    0)))))
   (natural-cache (make-hash-table :test #'equal))
   (return-focus
    (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
      (delq nil (list (etaf-focused-host-ref runtime)))))
   (saved-win (unless in-portal
                (and (buffer-live-p buffer)
                     (or (and (eq (window-buffer (selected-window)) buffer)
                              (selected-window))
                         (get-buffer-window buffer t)))))
   (saved-point (unless in-portal
                  (when (buffer-live-p buffer)
                    (with-current-buffer buffer (point)))))
   (saved-win-start (when (window-live-p saved-win)
                      (window-start saved-win)))
   (timer nil)
   (mounted-p nil)
   (active-media-key nil)
   (cursor-restore nil)
   (cleanup nil)
   (audio-process nil)
   (audio-player nil)
   (audio-stop-box (list nil))
   (poll-sync-box (list nil))
   (audio-base (float (or start-position 0)))
   (audio-stamp 0)
   (image-p (lambda () (eq (etaf-value kind-input) 'image)))
   (video-p (lambda () (eq (etaf-value kind-input) 'video)))
   (anim-p (lambda () (eq (etaf-value kind-input) 'animation)))
   (audio-p (lambda () (eq (etaf-value kind-input) 'audio)))
   (control (lambda (function &rest args)
              (when (or (funcall video-p) (funcall anim-p))
                (condition-case nil (apply function handle args)
                  (user-error nil)))))
   (audio-position
    (lambda ()
      (cond
       (audio-player (float (or (etaf-value position) audio-base 0.0)))
       ((and audio-process (etaf-value playing))
        (let ((total (funcall duration-value))
              (rate (max 0.1 (float (or (etaf-value speed) 1)))))
          (min (if (> total 0) total most-positive-fixnum)
               (+ audio-base (* (- (float-time) audio-stamp) rate)))))
       (t audio-base))))
   (audio-stop
    (lambda ()
      (let ((proc audio-process)
            (plr audio-player))
        (setq audio-process nil
              audio-player nil)
        (when (eq etaf-ui--media-active-audio-stop (car audio-stop-box))
          (setq etaf-ui--media-active-audio-stop nil))
        (when plr
          (when-let* ((fn (plist-get (etaf-ui--media-video-driver) :audio-destroy))
                      ((functionp fn)))
            (funcall fn plr)))
        (when (and proc (process-live-p proc))
          (delete-process proc)))))
   (audio-start
    (lambda (at &optional keep-player)
      (etaf-ui--media-stop-active-audio (car audio-stop-box))
      (let ((drv (etaf-ui--media-video-driver t))
            (cur-src (etaf-value src-input))
            (cur-speed (etaf-value speed))
            (cur-vol (etaf-value volume-ref))
            (cur-muted (not (etaf-value audio-ref)))
            (on-audio-ended
             (lambda (ended-obj)
               (when (and mounted-p
                          (or (eq ended-obj audio-process)
                              (eq ended-obj audio-player)))
                 (when (eq ended-obj audio-process)
                   (setq audio-process nil)
                   (when (eq etaf-ui--media-active-audio-stop (car audio-stop-box))
                     (setq etaf-ui--media-active-audio-stop nil)))
                 (etaf-set-value playing nil)
                 (let ((tot (funcall duration-value)))
                   (when (> tot 0) (etaf-set-value position tot)))
                 (when (functionp (car poll-sync-box))
                   (funcall (car poll-sync-box)))
                 (let ((cb (etaf-value ended-input)))
                   (when (functionp cb) (funcall cb)))))))
        (if (etaf-ui--media-audio-mpv-p)
            (progn
              (when (and audio-process (process-live-p audio-process))
                (delete-process audio-process)
                (setq audio-process nil))
              (unless keep-player
                (when audio-player
                  (when-let* ((dfn (plist-get drv :audio-destroy))
                              ((functionp dfn)))
                    (funcall dfn audio-player))
                  (setq audio-player nil)))
              (let ((ok nil))
                (if audio-player
                    (when-let* ((lfn (plist-get drv :audio-load))
                                ((functionp lfn)))
                      (setq ok (funcall lfn audio-player cur-src
                                        :start at :playing t
                                        :on-ended on-audio-ended))
                      (when-let* ((vfn (plist-get drv :audio-set-volume))
                                  ((functionp vfn)))
                        (funcall vfn audio-player cur-vol))
                      (when-let* ((mfn (plist-get drv :audio-set-mute))
                                  ((functionp mfn)))
                        (funcall mfn audio-player cur-muted))
                      (when-let* ((sfn (plist-get drv :audio-set-speed))
                                  ((functionp sfn)))
                        (funcall sfn audio-player cur-speed)))
                  (when-let* ((cfn (plist-get drv :audio-create))
                              ((functionp cfn)))
                    (setq audio-player
                          (funcall cfn cur-src
                                   :start at :speed cur-speed
                                   :volume cur-vol :muted cur-muted
                                   :playing t :on-ended on-audio-ended)
                          ok (and audio-player t))))
                (when ok
                  (setq audio-base at
                        audio-stamp (float-time)
                        etaf-ui--media-active-audio-stop (car audio-stop-box))
                  (etaf-set-value playing t)
                  (etaf-set-value position at))))
          (funcall audio-stop)
          (let ((process (etaf-ui--media-audio-start
                          cur-src at cur-speed
                          (if (etaf-value audio-ref) cur-vol 0)
                          on-audio-ended)))
            (when (and process (process-live-p process))
              (setq audio-process process
                    audio-base at
                    audio-stamp (float-time)
                    etaf-ui--media-active-audio-stop (car audio-stop-box))
              (etaf-set-value playing t)
              (etaf-set-value position at)))))))
   (poll (lambda ()
           (cond
            ((funcall audio-p)
             (cond
              (audio-player
               (when-let* ((pfn (plist-get (etaf-ui--media-video-driver) :audio-poll))
                           ((functionp pfn))
                           (st (funcall pfn audio-player)))
                 (let ((pos (or (plist-get st :position) 0.0))
                       (dur (or (plist-get st :duration) 0.0))
                       (pl (and (plist-get st :playing) t)))
                   (setq audio-base pos)
                   (unless (equal pos (etaf-value position))
                     (etaf-set-value position pos))
                   (when (and (> dur 0) (not (equal dur (etaf-value total-time))))
                     (etaf-set-value total-time dur))
                   (unless (eq pl (and (etaf-value playing) t))
                     (etaf-set-value playing pl)))))
              ((and audio-process (etaf-value playing))
               (etaf-set-value position (funcall audio-position)))))
            ((funcall anim-p)
             (let ((cur-src (etaf-value src-input)))
               (unless (equal cur-src ended-src)
                 (setq ended-src cur-src ended-seen nil)))
             (when-let* ((state-fn (plist-get (etaf-ui--media-video-driver) :animation-state))
                         (state (etaf-ui--media-driver-call state-fn handle)))
               (etaf-set-value playing (and (plist-get state :playing) t))
               (etaf-set-value anim-frame (or (plist-get state :frame) 0))
               (etaf-set-value anim-count (max 1 (or (plist-get state :frame-count) 1)))
               (if (plist-get state :ended)
                   (unless ended-seen
                     (setq ended-seen t)
                     (let ((cb (etaf-value ended-input)))
                       (when (functionp cb) (funcall cb))))
                 (setq ended-seen nil))))
            ((funcall video-p)
             (let ((cur-src (etaf-value src-input)))
               (unless (equal cur-src ended-src)
                 (setq ended-src cur-src ended-seen nil)))
             (when-let* ((state-fn (plist-get (etaf-ui--media-video-driver) :state))
                         (state (etaf-ui--media-driver-call state-fn handle)))
               (etaf-set-value playing (and (plist-get state :playing) t))
               (etaf-set-value position (or (plist-get state :position) 0))
               (etaf-set-value total-time (or (plist-get state :duration) 0))
               (if (plist-get state :ended)
                   (unless ended-seen
                     (setq ended-seen t)
                     (let ((cb (etaf-value ended-input)))
                       (when (functionp cb) (funcall cb))))
                 (setq ended-seen nil)))))
           (when (functionp (car poll-sync-box))
             (funcall (car poll-sync-box)))))
   (sync-poll-timer
    (lambda ()
      (let* ((cur-kind (etaf-value kind-input))
             (need (and mounted-p
                        (buffer-live-p buffer)
                        (cond
                         ((eq cur-kind 'video) t)
                         ((memq cur-kind '(audio animation))
                          (and (etaf-value playing) t))
                         (t nil)))))
        (cond
         ((and need (not (timerp timer)))
          (setq timer (run-at-time 0.25 0.25
                                   (lambda ()
                                     (if (and mounted-p (buffer-live-p buffer))
                                         (funcall poll)
                                       (when (timerp timer) (cancel-timer timer))
                                       (setq timer nil))))))
         ((and (not need) (timerp timer))
          (cancel-timer timer)
          (setq timer nil))))))
   (sync-media-source
    (lambda (initial-p)
      (let* ((cur-kind (etaf-value kind-input))
             (cur-src (etaf-value src-input))
             (next-key (cons cur-kind cur-src)))
        (when (or initial-p (not (equal next-key active-media-key)))
          (let ((was-audio (eq (car-safe active-media-key) 'audio))
                (was-playing (and (not initial-p)
                                  (eq (car-safe active-media-key) 'audio)
                                  (or audio-process audio-player (etaf-value playing))))
                (start-at (float (or (etaf-value start-position-input) 0)))
                (should-auto (etaf-value autoplay-input)))
            (setq active-media-key next-key
                  ended-src cur-src
                  ended-seen nil)
            (let ((reuse-mpv (and was-audio (eq cur-kind 'audio) audio-player
                                  (or should-auto was-playing))))
              (unless reuse-mpv
                (funcall audio-stop))
              (setq audio-base start-at
                    audio-stamp (float-time))
              (etaf-set-value position start-at)
              (etaf-set-value playing nil)
              (unless (eq cur-kind 'video)
                (etaf-set-value total-time 0))
              (unless initial-p
                (etaf-set-value zoom-ref 'fit))
              (when (memq cur-kind '(audio video))
                (etaf-ui--media-stop-active-audio (car audio-stop-box)))
              (when (and (eq cur-kind 'audio)
                         (or should-auto was-playing))
                (funcall audio-start start-at reuse-mpv))
              (funcall poll)))))))
   (toggle (lambda ()
             (cond
              ((funcall audio-p)
               (cond
                (audio-player
                 (let* ((next (not (etaf-value playing)))
                        (fn (plist-get (etaf-ui--media-video-driver) :audio-set-playing)))
                   (when (functionp fn) (funcall fn audio-player next))
                   (etaf-set-value playing next)))
                ((and audio-process (etaf-value playing))
                 (setq audio-base (funcall audio-position))
                 (funcall audio-stop)
                 (etaf-set-value position audio-base)
                 (etaf-set-value playing nil))
                (t
                 (let ((start-at (let ((cur (or (etaf-value position) audio-base 0.0))
                                       (tot (funcall duration-value)))
                                   (if (and (> tot 0) (>= cur (- tot 0.25))) 0.0 cur))))
                   (funcall audio-start start-at)))))
              ((funcall anim-p)
               (when-let* ((fn (plist-get (etaf-ui--media-video-driver t) :animation-toggle)))
                 (funcall control fn)))
              (t (when-let* ((fn (plist-get (etaf-ui--media-video-driver t) :toggle)))
                   (funcall control fn))))
             (funcall poll)))
   (step-anim (lambda (delta)
                (when (funcall anim-p)
                  (let* ((drv (etaf-ui--media-video-driver t))
                         (fn (plist-get drv (if (< delta 0)
                                                :animation-step-back
                                              :animation-step))))
                    (when fn (funcall control fn)))
                  (funcall poll))))
   (zoom-step (lambda (delta)
                (when (funcall image-p)
                  (let ((next (etaf-ui--media-step-zoom
                               (etaf-value zoom-ref) delta
                               (nth 0 stage-metrics-box)
                               (nth 1 stage-metrics-box)
                               (nth 2 stage-metrics-box))))
                    (etaf-set-value zoom-ref next)))))
   (zoom-reset (lambda ()
                 (when (funcall image-p)
                   (etaf-set-value zoom-ref 'fit))))
   (zoom-actual (lambda ()
                  (when (funcall image-p)
                    (etaf-set-value zoom-ref 1.0))))
   (seek-to-seconds (lambda (seconds)
                      (let ((target (max 0 (if (> (funcall duration-value) 0)
                                               (min seconds (funcall duration-value))
                                             seconds))))
                        (if (funcall audio-p)
                            (if audio-player
                                (progn
                                  (when-let* ((fn (plist-get (etaf-ui--media-video-driver) :audio-seek))
                                              ((functionp fn)))
                                    (funcall fn audio-player target))
                                  (setq audio-base target)
                                  (etaf-set-value position target))
                              (let ((was-playing (etaf-value playing)))
                                (funcall audio-stop)
                                (setq audio-base target)
                                (etaf-set-value position target)
                                (if was-playing (funcall audio-start target)
                                  (etaf-set-value playing nil))))
                          (when-let* ((fn (plist-get (etaf-ui--media-video-driver t) :seek)))
                            (funcall control fn target))
                          (etaf-set-value position target)))))
   (seek-by (lambda (delta)
              (funcall seek-to-seconds (+ (etaf-value position) delta))))
   (seek-to (lambda (percent)
              (when (> (funcall duration-value) 0)
                (funcall seek-to-seconds
                         (* (funcall duration-value) (/ percent 100.0))))))
   (cycle-speed (lambda ()
                  (let ((next (or (cadr (member (etaf-value speed) etaf-ui--media-speeds))
                                  (car etaf-ui--media-speeds))))
                    (etaf-set-value speed next)
                    (when (funcall audio-p)
                      (cond
                       (audio-player
                        (when-let* ((fn (plist-get (etaf-ui--media-video-driver) :audio-set-speed))
                                    ((functionp fn)))
                          (funcall fn audio-player next)))
                       ((and audio-process (etaf-value playing))
                        (funcall audio-start (funcall audio-position))))))))
   (toggle-audio (lambda ()
                   (let ((next (not (etaf-value audio-ref))))
                     (etaf-set-value audio-ref next)
                     (when (funcall audio-p)
                       (cond
                        (audio-player
                         (when-let* ((fn (plist-get (etaf-ui--media-video-driver) :audio-set-mute))
                                     ((functionp fn)))
                           (funcall fn audio-player (not next))))
                        ((and audio-process (etaf-value playing))
                         (funcall audio-start (funcall audio-position))))))))
   (change-volume (lambda (delta)
                    (let ((next (max 0 (min 100 (+ (etaf-value volume-ref) delta)))))
                      (etaf-set-value volume-ref next)
                      (when (and (> next 0) (not (etaf-value audio-ref)))
                        (etaf-set-value audio-ref t))
                      (when (funcall audio-p)
                        (cond
                         (audio-player
                          (let ((drv (etaf-ui--media-video-driver)))
                            (when-let* ((vfn (plist-get drv :audio-set-volume))
                                        ((functionp vfn)))
                              (funcall vfn audio-player next))
                            (when-let* ((mfn (plist-get drv :audio-set-mute))
                                        ((functionp mfn)))
                              (funcall mfn audio-player (not (etaf-value audio-ref))))))
                         ((and audio-process (etaf-value playing))
                          (funcall audio-start (funcall audio-position))))))))
   (navigate (lambda (direction)
               (etaf-set-value zoom-ref 'fit)
               (let ((callback (etaf-value (if (eq direction 'next)
                                               next-input
                                             previous-input))))
                 (when (functionp callback) (funcall callback)))))
   (open-full-player (lambda ()
                       (when-let* ((cb (etaf-value player-input))
                                   ((functionp cb)))
                         (let ((cur (etaf-value src-input))
                               (pos (etaf-value position)))
                           (funcall cb cur pos)))))
   (close (lambda ()
            (funcall audio-stop)
            (let ((callback (etaf-value close-input)))
              (when (functionp callback) (funcall callback)))))
   (panel-press (lambda ()
                  (unless (etaf-event-pointer-p)
                    (funcall toggle))))
   (swipe (lambda (direction)
            (funcall navigate (if (eq direction 'left) 'next 'previous))))
   (toggle-theme
    (lambda ()
      (let* ((base-app (car theme-state-box))
             (cur-app (cadr theme-state-box))
             (target (if (eq cur-app 'dark) 'light 'dark)))
        (etaf-set-value theme-override
                        (if (eq target base-app) nil target)))))
   (keys
    (list (list "q" close "关闭")
          (list "t" toggle-theme "切换浅底 / 暗底")
          (list "SPC" toggle "播放/暂停")
          (list "+" (lambda () (funcall zoom-step 1)) "放大图片")
          (list "=" (lambda () (funcall zoom-step 1)) "放大图片")
          (list "-" (lambda () (funcall zoom-step -1)) "缩小图片")
          (list "0" zoom-reset "适配窗口")
          (list "1" zoom-actual "原始尺寸 100%")
          (list "j" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall seek-by -10))) "后退 10 秒")
          (list "l" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall seek-by 10))) "前进 10 秒")
          (list "[" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall change-volume -10))) "降低音量")
          (list "]" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall change-volume 10))) "提高音量")
          (list "p" (lambda () (funcall navigate 'previous)) "上一项")
          (list "n" (lambda () (funcall navigate 'next)) "下一项")
          (list "," (lambda () (funcall step-anim -1)) "上一帧")
          (list "m" toggle-audio "静音/声音")
          (list "s" (lambda () (when (funcall anim-p) (funcall cycle-speed))) "切换倍速")
          (list "." (lambda ()
                      (if (funcall anim-p)
                          (funcall step-anim 1)
                        (funcall cycle-speed)))
                "下一帧 / 倍速")))
   (direction
    (lambda (direction)
      (pcase direction
        ('left (if (funcall video-p) (funcall seek-by -10) (funcall navigate 'previous))
               'handled)
        ('right (if (funcall video-p) (funcall seek-by 10) (funcall navigate 'next))
                'handled)
        (_ 'release)))))
  :setup
  (progn
    (setcar audio-stop-box audio-stop)
    (setcar poll-sync-box sync-poll-timer)
    (etaf-on-mounted
     (lambda ()
       (setq mounted-p t)
       (setq cleanup (etaf-ui--surface-return buffer return-focus))
       (when-let* ((runtime (or (etaf-current-runtime)
                                (etaf-runtime-for-buffer buffer)))
                   ((etaf-runtime-mounted-p runtime)))
         (condition-case nil (etaf-focus runtime panel)
           (etaf-event-error nil)))
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq cursor-restore (list (local-variable-p 'cursor-type) cursor-type))
           (setq-local cursor-type nil)))
       (funcall sync-media-source t)))
    (etaf-on-updated
     (lambda ()
       (when mounted-p
         (funcall sync-media-source nil))))
    (etaf-on-unmounted
     (lambda ()
       (setq mounted-p nil
             active-media-key nil)
       (funcall audio-stop)
       (when timer (cancel-timer timer) (setq timer nil))
       (when cleanup (funcall cleanup))
       (when (and cursor-restore (buffer-live-p buffer))
         (with-current-buffer buffer
           (if (car cursor-restore)
               (setq-local cursor-type (cadr cursor-restore))
             (kill-local-variable 'cursor-type)))
         (setq cursor-restore nil))
       (when-let* ((runtime (etaf-runtime-for-buffer buffer))
                   ((etaf-runtime-mounted-p runtime)))
         (dolist (target return-focus)
           (when (etaf-host-ref-position runtime target)
             (condition-case nil (etaf-focus runtime target)
               (etaf-event-error nil)))))
       (unless in-portal
         (etaf-ui--media-restore-window-state buffer saved-win saved-point saved-win-start)
         (etaf-next-tick
          (lambda ()
            (etaf-ui--media-restore-window-state
             buffer saved-win saved-point saved-win-start)))))))
  :render
  (let* ((viewport (or (etaf-viewport) (etaf-runtime-viewport)))
         (lines (max 8 (or (cdr viewport) 24)))
         (visible-top (if in-portal 0 (etaf-ui--window-visible-top-line buffer)))
         (cell (etaf-ui--canvas-cell))
         (cw (max 1 (car cell)))
         (lh (max 1 (cdr cell)))
         (video (eq kind 'video))
         (anim (eq kind 'animation))
         (img-p (eq kind 'image))
         (eff-loop (if (eq loop :default) anim (and loop t)))
         (playable (memq kind '(video audio)))
         (stage-playable (memq kind '(video audio animation)))
         (stage-rows (max 3 (- lines 6)))
         (stage-px (max (* 4 cw)
                        (- (car viewport) (* 2 etaf-ui--media-gutter cw))))
         (natural (or (gethash (cons kind src) natural-cache)
                      (puthash (cons kind src)
                               (or (etaf-ui--media-natural-size kind src source-size)
                                   (and (eq kind 'audio) (cons 640 360)))
                               natural-cache)))
         (_ (progn
              (unless (equal src (car zoom-src-box))
                (setcar zoom-src-box src))
              (setcar stage-metrics-box natural)
              (setcar (nthcdr 1 stage-metrics-box) stage-px)
              (setcar (nthcdr 2 stage-metrics-box) stage-rows)))
         (cur-zoom (if img-p (etaf-value zoom-ref) 'fit))
         (zoomed-p (and img-p (numberp cur-zoom)))
         (zoom-label (if zoomed-p (format "%d%%" (round (* 100 cur-zoom))) "适配"))
         (grid (etaf-ui--media-grid natural stage-px stage-rows playable
                                    (when zoomed-p cur-zoom)))
         (video-src (if video (etaf-ui--media-with-start src start-position) src))
         (base-palette (etaf-ui--media-resolve-palette host-theme nil))
         (palette (if-let* ((ov (etaf-value theme-override)))
                      (etaf-ui--media-resolve-palette host-theme ov)
                    base-palette))
         (_ (progn
              (setcar theme-state-box (plist-get base-palette :appearance))
              (setcar (cdr theme-state-box) (plist-get palette :appearance))))
         (dark-mode-p (eq (plist-get palette :appearance) 'dark))
         (fg (plist-get palette :fg))
         (muted (plist-get palette :muted))
         (ctrl (plist-get palette :control))
         (track (plist-get palette :track))
         (scrim-bg (plist-get palette :scrim))
         (accent (plist-get (etaf-ui--style-tokens :ui-accent) :ui-accent)))
    (cl-flet ((arrow (icon callback help)
                (etaf-node 'flex
                           (list :width (list 'ch etaf-ui--media-gutter)
                                 :height (list 'lh stage-rows)
                                 :justify-content 'center :align-items 'center)
                           (when callback
                             (list (etaf-node 'etaf-ui--media-control
                                              (list :icon icon :help help
                                                    :palette palette
                                                    :on-press callback)
                                              nil)))))
              (air () (etaf-node 'box (list :height '(lh 1)) nil)))
      (let* ((panel-attrs
              (append
               (list :ref panel :role 'dialog :aria-label (or title "媒体预览")
                     :tab-index -1 :on-dismiss close
                     :keys keys :on-direction direction
                     :width '(% 100) :height (list 'lh lines)
                     :background-color scrim-bg :color fg
                     :pointer 'arrow :on-press panel-press :on-swipe swipe)
               (if in-portal
                   (list :focus-scope 'local)
                 (list :focus-scope 'modal
                       :position 'absolute :layer 'root :z-index 1002
                       :left '(px 0) :top (list 'lh visible-top)))))
             (viewer-panel
              (etaf-node
               'column
               panel-attrs
               (list
                (air)
                ;; Header: title & counter on the left, zoom/theme/player/close on the right.
                (etaf-node
                 'flex
                 (list :ref header :width 'stretch :height '(lh 1)
                       :justify-content 'space-between :align-items 'center
                       :padding '((lh 0) (ch 2)))
                 (list
                  (etaf-node 'box (list :flex-grow 1 :min-width '(ch 0) :height '(lh 1)
                                        :overflow 'hidden :wrap-mode 'none)
                             (list (etaf-node 'text (list :font-weight 'bold)
                                              (list (or title "")))
                                   (etaf-node 'text (list :color muted)
                                              (list (if subtitle (concat "  " subtitle) "")))))
                  (etaf-node
                   'flex
                   (list :height '(lh 1) :align-items 'center :column-gap '(ch 1))
                   (delq nil
                         (append
                          (when img-p
                            (list
                             (etaf-node 'etaf-ui--media-control
                                        (list :icon 'zoom-out :width 3
                                              :help "缩小 (-)"
                                              :palette palette
                                              :on-press (lambda () (funcall zoom-step -1)))
                                        nil)
                             (etaf-node 'etaf-ui--media-control
                                        (list :label zoom-label :width 6
                                              :help "适配窗口 (0) / 100% (1)"
                                              :palette palette
                                              :on-press (if zoomed-p zoom-reset zoom-actual))
                                        nil)
                             (etaf-node 'etaf-ui--media-control
                                        (list :icon 'zoom-in :width 3
                                              :help "放大 (+)"
                                              :palette palette
                                              :on-press (lambda () (funcall zoom-step 1)))
                                        nil)))
                          (list
                           (etaf-node 'etaf-ui--media-control
                                      (list :label (if dark-mode-p "浅底" "暗底")
                                            :width 6
                                            :help (if dark-mode-p
                                                      "切换浅色背景 (t)"
                                                    "切换暗房背景 (t)")
                                            :palette palette
                                            :on-press toggle-theme)
                                      nil))
                          (when (and video (functionp on-open-player))
                            (list
                             (etaf-node 'etaf-ui--media-control
                                        (list :icon 'external-link :width 4
                                              :help "在视频播放器打开"
                                              :palette palette
                                              :on-press open-full-player)
                                        nil)))
                          (etaf-current-slot 'default)
                          (list (etaf-node 'etaf-ui--media-control
                                           (list :icon 'close :help "Close (Esc)"
                                                 :palette palette
                                                 :on-press close)
                                           nil)))))))
                (air)
                ;; Stage: the media centered between optional navigation arrows.
                (etaf-node
                 'flex
                 (list :width 'stretch :height (list 'lh stage-rows) :align-items 'center)
                 (list
                  (arrow 'chevron-left on-previous "上一项 (p / ←)")
                  (etaf-node
                   'flex
                   (append
                    (list :flex-grow 1 :min-width '(ch 0) :height (list 'lh stage-rows)
                          :justify-content 'center :align-items 'center)
                    (when zoomed-p (list :overflow 'scroll)))
                   (list
                    (if (eq kind 'audio)
                        (progn
                          (etaf-value audio-meta-rev)
                          (etaf-ui--media-audio-stage
                           stage src title caption palette accent
                           (and (etaf-value playing) t)
                           stage-px stage-rows cw lh toggle
                           (lambda ()
                             (when (and mounted-p (buffer-live-p buffer))
                               (etaf-update-value audio-meta-rev #'1+)))))
                      (etaf-node
                       'box
                       (list :ref stage
                             :tab-index -1
                             :width (list 'ch (car grid))
                             :height (list 'lh (cdr grid))
                             :overflow 'hidden
                             :on-press (when stage-playable toggle)
                             :help-echo (when stage-playable "播放/暂停 (Space)"))
                       (list
                        (cond
                         (video
                          (let ((comp (plist-get (etaf-ui--media-video-driver t) :component)))
                            (if comp
                                (etaf-node comp
                                           (list :src video-src :columns (car grid) :rows (cdr grid)
                                                 :handle handle :autoplay autoplay
                                                 :loop eff-loop
                                                 :audio audio-ref :volume volume-ref :speed speed)
                                           nil)
                              (etaf-node 'flex
                                         (list :justify-content 'center :align-items 'center
                                               :width 'stretch :height (list 'lh stage-rows)
                                               :background-color track)
                                         (list (etaf-node 'text (list :color muted)
                                                          (list "视频播放需要 `etaf-media'。")))))))
                         (anim
                          (let ((comp (plist-get (etaf-ui--media-video-driver t)
                                                 :animation-component)))
                            (if comp
                                (etaf-node comp
                                           (list :src src :columns (car grid) :rows (cdr grid)
                                                 :handle handle :autoplay autoplay
                                                 :loop eff-loop :speed speed
                                                 :background scrim-bg)
                                           nil)
                              (etaf-node 'image (list :src src :columns (car grid)
                                                      :rows (cdr grid))
                                         nil))))
                         (t
                          (etaf-node 'image (list :src src :columns (car grid)
                                                  :rows (cdr grid))
                                     nil))))))))
                  (arrow 'chevron-right on-next "下一项 (n / →)")))
                (air)
                ;; Footer: transport bar for video/audio, frame bar for animation, caption for images.
                (cond
                 (playable
                  (etaf-node
                   'flex
                   (list :ref footer :width 'stretch :height '(lh 1) :align-items 'center
                         :padding (list '(lh 0) (list 'ch etaf-ui--media-gutter))
                         :column-gap '(ch 1))
                   (list
                    (etaf-node 'etaf-ui-toggle-icon
                               (list :value playing :off 'play :on 'pause :set 'svg
                                     :size 0.9 :min-width 4
                                     :color ctrl
                                     :help-echo "播放/暂停 (Space)"
                                     :on-press toggle)
                               nil)
                    (etaf-node 'etaf-ui--media-control
                               (list :label "−10" :help "后退 10 秒 (j)"
                                     :palette palette
                                     :on-press (lambda () (funcall seek-by -10)))
                               nil)
                    (etaf-node 'etaf-ui--media-control
                               (list :label "+10" :help "前进 10 秒 (l)"
                                     :palette palette
                                     :on-press (lambda () (funcall seek-by 10)))
                               nil)
                    (etaf-node 'box (list :width '(ch 17) :height '(lh 1) :text-align 'center
                                          :flex-shrink 0 :color muted)
                               (list (etaf-view (text (expr (etaf-value clock))))))
                    (etaf-node 'flex (list :flex-grow 1 :flex-basis '(ch 0)
                                           :min-width '(ch 4) :height '(lh 1))
                               (list (etaf-node 'etaf-range
                                                (list :min 0 :max 100 :bar-height 35
                                                      :value progress
                                                      :color accent
                                                      :track-color track
                                                      :label "定位"
                                                      :on-commit seek-to)
                                                nil)))
                    (etaf-node 'etaf-ui--media-control
                               (list :label (format "%gx" (etaf-value speed)) :width 6
                                     :help "倍速 (.)"
                                     :palette palette
                                     :on-press cycle-speed)
                               nil)
                    (etaf-node 'etaf-ui-toggle-icon
                               (list :value audio-ref :off 'volume-mute :on 'volume :set 'svg
                                     :size 0.9 :min-width 4
                                     :color ctrl
                                     :help-echo "静音 (m)，音量 ([ / ])"
                                     :on-press toggle-audio)
                               nil))))
                 (anim
                  (etaf-node
                   'flex
                   (list :ref footer :width 'stretch :height '(lh 1) :align-items 'center
                         :padding (list '(lh 0) (list 'ch etaf-ui--media-gutter))
                         :column-gap '(ch 1))
                   (delq nil
                         (list
                          (etaf-node 'etaf-ui-toggle-icon
                                     (list :value playing :off 'play :on 'pause :set 'svg
                                           :size 0.9 :min-width 4
                                           :color ctrl
                                           :help-echo "播放/暂停 (Space)"
                                           :on-press toggle)
                                     nil)
                          (etaf-node 'etaf-ui--media-control
                                     (list :icon 'step-back :width 3 :help "上一帧 (,)"
                                           :palette palette
                                           :on-press (lambda () (funcall step-anim -1)))
                                     nil)
                          (etaf-node 'etaf-ui--media-control
                                     (list :icon 'step-forward :width 3 :help "下一帧 (.)"
                                           :palette palette
                                           :on-press (lambda () (funcall step-anim 1)))
                                     nil)
                          (etaf-node 'box (list :width '(ch 11) :height '(lh 1) :text-align 'center
                                                :flex-shrink 0 :color muted)
                                     (list (etaf-view (text (expr (etaf-value anim-counter))))))
                          (etaf-node 'flex (list :flex-grow 1 :flex-basis '(ch 0)
                                                 :min-width '(ch 4) :height '(lh 1))
                                     (list (etaf-node 'etaf-range
                                                      (list :min 0 :max 100 :bar-height 35
                                                            :value anim-progress
                                                            :color accent
                                                            :track-color track
                                                            :disabled t
                                                            :label "动图帧进度")
                                                      nil)))
                          (etaf-node 'etaf-ui--media-control
                                     (list :label (format "%gx" (etaf-value speed)) :width 6
                                           :help "切换倍速 (s)"
                                           :palette palette
                                           :on-press cycle-speed)
                                     nil)
                          (when (and (stringp caption) (not (string-empty-p caption)))
                            (etaf-node 'box (list :max-width '(ch 24) :height '(lh 1)
                                                  :overflow 'hidden :wrap-mode 'none
                                                  :color muted)
                                       (list (etaf-node 'text nil (list caption)))))))))
                 (t
                  (etaf-node 'box (list :ref footer :width 'stretch :height '(lh 1)
                                        :overflow 'hidden :wrap-mode 'none
                                        :text-align 'center :color muted)
                             (list (or caption "")))))
                (air)))))
        (if in-portal
            viewer-panel
          (let ((scrim
                 (etaf-node
                  'box
                  (list :position 'absolute :layer 'root :z-index 1001
                        :left '(px 0) :top '(lh 0) :width '(% 100) :height '(% 100)
                        :background-color scrim-bg
                        :role 'presentation :tab-index -1
                        :pointer 'arrow)
                  nil)))
            (etaf-node 'fragment nil (list scrim viewer-panel))))))))

(etaf-define-component etaf-ui--media-portal-root (&key state theme-ref appearance-ref)
  "Root Component mounted inside a floating `etaf-posframe' media viewer."
  :setup
  (progn
    (etaf-theme-provide theme-ref)
    (when appearance-ref
      (etaf-appearance-provide appearance-ref)))
  :render
  (let ((spec (etaf-value state)))
    (when spec
      (etaf-node
       'etaf-ui--media-viewer-open
       (list :kind (plist-get spec :kind)
             :src (plist-get spec :src)
             :source-size (plist-get spec :source-size)
             :title (plist-get spec :title)
             :subtitle (plist-get spec :subtitle)
             :caption (plist-get spec :caption)
             :duration (plist-get spec :duration)
             :on-close (plist-get spec :on-close)
             :on-previous (plist-get spec :on-previous)
             :on-next (plist-get spec :on-next)
             :on-ended (plist-get spec :on-ended)
             :on-open-player (plist-get spec :on-open-player)
             :autoplay (plist-get spec :autoplay)
             :loop (plist-get spec :loop)
             :audio (plist-get spec :audio)
             :volume (plist-get spec :volume)
             :start-position (plist-get spec :start-position)
             :host-theme (plist-get spec :host-theme)
             :in-portal t)
       (plist-get spec :slots)))))

(defun etaf-ui--media-portal-view (state theme-ref appearance-ref)
  "Return a zero-argument View builder for a floating `etaf-posframe' media viewer."
  (lambda ()
    (etaf-node 'etaf-ui--media-portal-root
               (list :state state
                     :theme-ref theme-ref
                     :appearance-ref appearance-ref)
               nil)))

(defun etaf-ui--media-open-in-host
    (host-fn key parent-buf win theme-ref appearance-ref view-fn on-close)
  "Open a centered floating media viewer via child-frame portal HOST-FN."
  (let* ((edges (window-inside-pixel-edges win))
         (ow (max 320 (- (nth 2 edges) (nth 0 edges))))
         (oh-rows (max 14 (window-body-height win)))
         (req-w (max 480 (floor (* ow 0.88))))
         (req-h (max 14 (floor (* oh-rows 0.86)))))
    (funcall host-fn
             (list :key key
                   :parent-buffer parent-buf
                   :parent-window win
                   :panel 'panel
                   :title nil
                   :width-px req-w
                   :height-rows req-h
                   :max-height-rows req-h
                   :theme theme-ref
                   :appearance appearance-ref
                   :view view-fn
                   :on-close on-close))))

(etaf-define-component etaf-ui--media-viewer-portal
    (&key kind src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player autoplay (loop :default)
          audio volume start-position)
  "Project `etaf-media-viewer' into a centered child-frame portal.
Leaves the parent buffer untouched (zero full-document `:backdrop-filter'
re-rasterization and zero cursor or scroll position displacement)."
  :bindings
  ((portal-key (intern (format "etaf-media-viewer-%d"
                               (cl-incf etaf-ui--media-portal-counter))))
   (buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (saved-win (and (buffer-live-p buffer)
                   (or (and (eq (window-buffer (selected-window)) buffer)
                            (selected-window))
                       (get-buffer-window buffer t))))
   (saved-point (when (buffer-live-p buffer)
                  (with-current-buffer buffer (point))))
   (saved-win-start (when (window-live-p saved-win)
                      (window-start saved-win)))
   (portal-state (etaf-ref nil :name 'etaf-media-portal-state))
   (portal-theme (etaf-ref nil :name 'etaf-media-portal-theme))
   (portal-appearance (etaf-ref 'dark :name 'etaf-media-portal-appearance))
   (spec-box (list nil)))
  :setup
  (let ((mounted-p nil)
        (portal-handle nil)
        (portal-opening nil)
        (portal-dirty nil)
        (portal-closing nil))
    (letrec
        ((sync-portal
          (lambda ()
            (let ((spec (car spec-box)))
              (when (and mounted-p spec (not portal-closing))
                (if portal-opening
                    (setq portal-dirty t)
                  (let ((theme-plist (plist-get spec :theme))
                        (appearance (or (plist-get spec :appearance) 'dark))
                        (theme-changed nil))
                    (unless (equal theme-plist (etaf-value portal-theme))
                      (setf (etaf-value portal-theme) theme-plist)
                      (setq theme-changed t))
                    (unless (eq appearance (etaf-value portal-appearance))
                      (setf (etaf-value portal-appearance) appearance)
                      (setq theme-changed t))
                    (setf (etaf-value portal-state) spec)
                    (cond
                     ;; Modal-host handle already live: update frame palette if theme changed.
                     ((and portal-handle
                           (let ((rt-fn (plist-get portal-handle :runtime-fn)))
                             (or (not (functionp rt-fn)) (funcall rt-fn))))
                      (when theme-changed
                        (when-let* ((upd (plist-get portal-handle :update))
                                    ((functionp upd)))
                          (funcall upd nil))))
                     ;; Fresh open via registered child-frame modal host (0ms parent paint).
                     (t
                      (setq portal-handle nil)
                      (when-let* ((host-fn (etaf-ui--media-posframe-host))
                                  (win (or (and (window-live-p saved-win)
                                                (eq (window-buffer saved-win) buffer)
                                                saved-win)
                                           (get-buffer-window buffer t))))
                        (setq portal-opening t)
                        (unwind-protect
                            (let ((handle
                                   (etaf-ui--media-open-in-host
                                    host-fn portal-key buffer win
                                    portal-theme portal-appearance
                                    (etaf-ui--media-portal-view
                                     portal-state portal-theme
                                     portal-appearance)
                                    (plist-get spec :on-close))))
                              (when handle
                                (if (and mounted-p (not portal-closing))
                                    (setq portal-handle handle)
                                  (when-let* ((close-fn (plist-get handle :close))
                                              ((functionp close-fn)))
                                    (funcall close-fn)))))
                          (setq portal-opening nil))
                        (when portal-dirty
                          (setq portal-dirty nil)
                          (etaf-next-tick sync-portal))))))))))))
      (etaf-on-mounted
       (lambda ()
         (setq mounted-p t)
         (funcall sync-portal)))
      (etaf-on-updated
       (lambda ()
         (funcall sync-portal)))
      (etaf-on-unmounted
       (lambda ()
         (setq mounted-p nil
               portal-closing t)
         (when portal-handle
           (let ((close-fn (plist-get portal-handle :close)))
             (setq portal-handle nil)
             (when (functionp close-fn)
               (funcall close-fn))))
         (etaf-ui--media-restore-window-state
          buffer saved-win saved-point saved-win-start)
         (etaf-next-tick
          (lambda ()
            (etaf-ui--media-restore-window-state
             buffer saved-win saved-point saved-win-start)))))))
  :render
  (let* ((inherited (etaf-ui--current-theme-plist))
         (accent (or (etaf-ui--resolve-theme-token
                      inherited (etaf-ui--style-token :ui-accent))
                     "#3B82F6"))
         (palette (etaf-ui--media-resolve-palette inherited))
         (viewer-theme (etaf-ui--media-theme-plist palette accent)))
    (setcar spec-box
            (list :kind kind :src src :source-size source-size
                  :title title :subtitle subtitle :caption caption
                  :duration duration :on-close on-close
                  :on-previous on-previous :on-next on-next
                  :on-ended on-ended :on-open-player on-open-player
                  :autoplay autoplay :loop loop :audio audio
                  :volume volume :start-position start-position
                  :slots (etaf-current-slot 'default)
                  :host-theme inherited
                  :theme viewer-theme
                  :appearance (or (plist-get palette :appearance) 'dark)))
    nil))

(etaf-define-component etaf-media-viewer
    (&key open (kind 'image) src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player (autoplay t) (loop :default)
          (audio :default) volume start-position)
  "Show SRC of KIND in a controlled floating viewer over the application.
Uses a centered `etaf-posframe' child frame on graphical displays when
`etaf-ui-media-use-posframe' is non-nil and `etaf-posframe' is available;
otherwise renders as a full-viewport in-buffer overlay."
  :validate
  (progn
    (etaf-check-prop :kind kind (memq kind '(image animation video audio))
                     "image, animation, video or audio")
    (etaf-check-prop :duration duration
                     (or (null duration)
                         (and (numberp duration) (>= duration 0)))
                     "nil or non-negative seconds")
    (etaf-check-prop :start-position start-position
                     (or (null start-position)
                         (and (numberp start-position) (>= start-position 0)))
                     "nil or non-negative seconds")
    (etaf-check-prop :on-close on-close (functionp on-close) "a function")
    (etaf-check-prop :on-previous on-previous
                     (or (null on-previous) (functionp on-previous))
                     "a function or nil")
    (etaf-check-prop :on-next on-next (or (null on-next) (functionp on-next))
                     "a function or nil")
    (etaf-check-prop :on-ended on-ended (or (null on-ended) (functionp on-ended))
                     "a function or nil")
    (etaf-check-prop :on-open-player on-open-player
                     (or (null on-open-player) (functionp on-open-player))
                     "a function or nil")
    (etaf-check-prop :volume volume
                     (or (null volume)
                         (and (numberp volume) (<= 0 volume 100)))
                     "nil or a number between 0 and 100")
    (etaf-check-prop :source-size source-size
                     (or (null source-size)
                         (and (consp source-size)
                              (natnump (car source-size)) (natnump (cdr source-size))
                              (> (car source-size) 0) (> (cdr source-size) 0)))
                     "nil or (WIDTH . HEIGHT) in pixels")
    (etaf-check-prop :title title (or (null title) (stringp title)) "a string or nil")
    (etaf-check-prop :subtitle subtitle (or (null subtitle) (stringp subtitle))
                     "a string or nil")
    (etaf-check-prop :caption caption (or (null caption) (stringp caption))
                     "a string or nil"))
  :render
  (when (etaf-ui--reactive-value open)
    (let ((use-portal (and (etaf-ui--media-posframe-host) t)))
      (etaf-node (if use-portal
                     'etaf-ui--media-viewer-portal
                   'etaf-ui--media-viewer-open)
                 (list :kind kind :src src :source-size source-size :title title
                       :subtitle subtitle :caption caption :duration duration
                       :on-close on-close
                       :on-previous on-previous :on-next on-next :on-ended on-ended
                       :on-open-player on-open-player
                       :autoplay autoplay :loop loop :audio audio :volume volume
                       :start-position start-position)
                 (etaf-current-slot 'default)))))

;;;; Standalone global media browser (`M-x etaf-media-open')

(defun etaf-ui--media-file-supported-p (path)
  "Return non-nil when PATH is a regular readable file with a media extension."
  (and (stringp path)
       (file-readable-p path)
       (not (file-directory-p path))
       (let ((ext (file-name-extension path)))
         (and ext (member (downcase ext) etaf-ui--media-browser-extensions)))))

(defun etaf-ui--media-browser-discover (target &optional gallery)
  "Return (ITEMS . INDEX) for TARGET file/directory and optional GALLERY."
  (let* ((expanded (expand-file-name target))
         (files
          (cond
           ((and (listp gallery) gallery)
            (mapcar (lambda (x) (if (stringp x) (expand-file-name x) x)) gallery))
           ((file-directory-p expanded)
            (cl-remove-if-not
             #'etaf-ui--media-file-supported-p
             (sort (directory-files expanded t "\\`[^.]") #'string<)))
           (t
            (let* ((dir (file-name-directory expanded))
                   (siblings (and dir (file-directory-p dir)
                                  (cl-remove-if-not
                                   #'etaf-ui--media-file-supported-p
                                   (sort (directory-files dir t "\\`[^.]") #'string<)))))
              (if (member expanded siblings)
                  siblings
                (list expanded))))))
         (idx (or (and (not (file-directory-p expanded))
                       (cl-position expanded files :test #'equal))
                  0)))
    (cons files idx)))

(defun etaf-ui--media-human-size (bytes)
  "Format BYTES as a concise human-readable file size."
  (when (and (numberp bytes) (>= bytes 0))
    (cond
     ((>= bytes (* 1024 1024)) (format "%.1f MB" (/ (float bytes) (* 1024 1024))))
     ((>= bytes 1024) (format "%d KB" (round (/ (float bytes) 1024))))
     (t (format "%d B" bytes)))))

(defun etaf-ui--media-browser-probe-item (item &optional on-ready)
  "Return viewer spec plist for gallery ITEM (file path or descriptor plist).
Uses non-blocking async probing for cold local audio/video files when
available, invoking ON-READY once metadata arrives."
  (if (and (consp item) (keywordp (car item)))
      item
    (let* ((drv (etaf-ui--media-video-driver t))
           (async-fn (plist-get drv :probe-async))
           (probe-fn (plist-get drv :probe))
           (info (cond
                  ((functionp async-fn)
                   (funcall async-fn item nil on-ready))
                  ((functionp probe-fn)
                   (funcall probe-fn item))
                  (t nil)))
           (ext (downcase (or (file-name-extension item) "")))
           (kind (or (and info (plist-get info :kind))
                     (cond
                      ((member ext '("mp4" "mov" "m4v" "webm" "avi" "mkv" "ogv" "flv")) 'video)
                      ((member ext '("mp3" "wav" "ogg" "opus" "flac" "m4a" "aac")) 'audio)
                      (t 'image))))
           (w (and info (plist-get info :width)))
           (h (and info (plist-get info :height)))
           (dur (and info (plist-get info :duration)))
           (attrs (condition-case nil (file-attributes item) (file-error nil)))
           (fsize (and attrs (etaf-ui--media-human-size (file-attribute-size attrs))))
           (folder (file-name-nondirectory
                    (directory-file-name (file-name-directory item))))
           (meta (if (eq kind 'audio)
                     (delq nil (list fsize (unless (string-empty-p folder) folder)))
                   (delq nil
                         (list (when (and (numberp w) (numberp h) (> w 0) (> h 0))
                                 (format "%d×%d" w h))
                               fsize
                               (abbreviate-file-name item))))))
      (list :src item
            :kind kind
            :title (file-name-nondirectory item)
            :caption (mapconcat #'identity meta "  ·  ")
            :source-size (when (and (numberp w) (numberp h) (> w 0) (> h 0))
                           (cons w h))
            :duration dur))))

(defun etaf-ui--media-browser-prefetch (raw)
  "Warm async probe and audio metadata/cover caches for upcoming gallery RAW."
  (when (and (not noninteractive) (stringp raw) (file-readable-p raw))
    (let* ((ext (downcase (or (file-name-extension raw) "")))
           (drv (etaf-ui--media-video-driver)))
      (when-let* ((async-fn (plist-get drv :probe-async))
                  ((functionp async-fn)))
        (funcall async-fn raw nil #'ignore))
      (when (member ext '("mp3" "wav" "ogg" "opus" "flac" "m4a" "aac"))
        (etaf-ui--media-audio-metadata raw #'ignore)))))

(defun etaf-ui--media-open-full-player (src &optional pos)
  "Hand off video SRC at optional POS to `etaf-video-player' when installed."
  (when (locate-library "etaf-video-player")
    (let ((frame (selected-frame)))
      (while (and (frame-live-p frame) (frame-parent frame))
        (setq frame (frame-parent frame)))
      (when (and (frame-live-p frame) (not (eq frame (selected-frame))))
        (if (plist-get (etaf-display-capabilities frame) :graphic)
            (select-frame-set-input-focus frame)
          (select-frame frame))))
    (require 'etaf-video-player nil t)
    (when (fboundp 'etaf-video-player-open)
      (etaf-video-player-open (etaf-ui--media-with-start src pos)))))

(etaf-define-component etaf-ui--media-browser-app (&key items-ref index-ref on-close)
  "Standalone gallery shell wrapping `etaf-ui--media-viewer-open'."
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (mounted-box (list t))
   (probe-rev (etaf-ref 0 :name 'etaf-media-browser-probe-rev))
   (host-pal (let ((bg (etaf-ui--color-hex (face-background 'default nil t)))
                   (fg (etaf-ui--color-hex (face-foreground 'default nil t))))
               (when (and bg fg) (list :ui-bg bg :ui-fg fg))))
   (init-palette (etaf-ui--media-resolve-palette host-pal))
   (viewer-theme
    (etaf-ref (etaf-ui--media-theme-plist init-palette "#3B82F6")))
   (viewer-appearance
    (etaf-ref (or (plist-get init-palette :appearance) 'dark))))
  :setup
  (progn
    (etaf-theme-provide viewer-theme)
    (etaf-appearance-provide viewer-appearance)
    (etaf-on-unmounted
     (lambda () (setcar mounted-box nil))))
  :render
  (let* ((_ (etaf-value probe-rev))
         (items (etaf-value items-ref))
         (total (length items))
         (idx (max 0 (min (max 0 (1- total)) (or (etaf-value index-ref) 0))))
         (raw (nth idx items))
         (item (and raw
                    (etaf-ui--media-browser-probe-item
                     raw
                     (lambda (_full)
                       (when (and (car mounted-box) (buffer-live-p buffer))
                         (etaf-update-value probe-rev #'1+))))))
         (can-player (and (locate-library "etaf-video-player") t)))
    (when (> total 1)
      (etaf-ui--media-browser-prefetch (nth (mod (1+ idx) total) items)))
    (when item
      (etaf-node
       'etaf-ui--media-viewer-open
       (list :kind (or (plist-get item :kind) 'image)
             :src (plist-get item :src)
             :source-size (plist-get item :source-size)
             :title (plist-get item :title)
             :subtitle (when (> total 1) (format "%d / %d" (1+ idx) total))
             :caption (plist-get item :caption)
             :duration (plist-get item :duration)
             :autoplay t
             :audio (and (plist-get (etaf-display-capabilities) :pixel-stream)
                         (not noninteractive))
             :host-theme host-pal
             :in-portal t
             :on-close on-close
             :on-previous (when (> total 1)
                            (lambda ()
                              (etaf-set-value index-ref (mod (1- idx) total))))
             :on-next (when (> total 1)
                        (lambda ()
                          (etaf-set-value index-ref (mod (1+ idx) total))))
             :on-open-player (when can-player
                               (lambda (s pos)
                                 (funcall on-close)
                                 (etaf-ui--media-open-full-player s pos))))
       nil))))

;;;###autoload
(defun etaf-media-open (path &optional gallery)
  "Open local media PATH (file or directory) in the universal media browser.
When PATH is a single file, sibling media files in the same directory form a
browsable gallery (`←' / `→').  When PATH is a directory, browse all supported
images, GIFs, videos and audio inside it.  Optional GALLERY overrides sibling
discovery with an explicit list of file paths or media plist items.

Uses a centered `etaf-posframe' window on graphical displays when installed,
falling back to a dedicated buffer `*ETAF Media*' otherwise."
  (interactive
   (list
    (let ((default (when (and (derived-mode-p 'dired-mode)
                              (fboundp 'dired-get-filename))
                     (dired-get-filename nil t))))
      (if (and default (or (file-directory-p default)
                           (etaf-ui--media-file-supported-p default)))
          default
        (read-file-name "打开媒体文件或目录: " nil default t)))))
  (let* ((discovered (etaf-ui--media-browser-discover path gallery))
         (files (car discovered))
         (start-idx (cdr discovered)))
    (unless files
      (user-error "未找到支持的媒体文件：%s" path))
    (let* ((caller-buf (current-buffer))
           (caller-win (selected-window))
           (caller-pt (point))
           (caller-ws (window-start caller-win))
           (items-ref (etaf-ref files :name 'etaf-media-browser-items))
           (index-ref (etaf-ref start-idx :name 'etaf-media-browser-index))
           (panel-box (list nil))
           (buf-box (list nil))
           (close-fn
            (lambda ()
              (when-let* ((h (car panel-box)))
                (setcar panel-box nil)
                (when-let* ((cf (plist-get h :close))
                            ((functionp cf)))
                  (funcall cf))
                (etaf-ui--media-restore-window-state
                 caller-buf caller-win caller-pt caller-ws))
              (when-let* ((b (car buf-box)))
                (setcar buf-box nil)
                (when (buffer-live-p b)
                  (when-let* ((rt (etaf-runtime-for-buffer b))
                              ((etaf-runtime-mounted-p rt)))
                    (etaf-unmount rt))
                  (kill-buffer b)))))
           (view-fn
            (lambda ()
              (etaf-node 'etaf-ui--media-browser-app
                         (list :items-ref items-ref
                               :index-ref index-ref
                               :on-close close-fn)
                         nil)))
           (host-fn (etaf-ui--media-posframe-host)))
      (if host-fn
          (let* ((palette (etaf-ui--media-resolve-palette))
                 (theme-ref (etaf-ref (etaf-ui--media-theme-plist palette "#3B82F6")
                                      :name 'etaf-media-browser-theme))
                 (appearance-ref (etaf-ref (or (plist-get palette :appearance) 'dark)
                                           :name 'etaf-media-browser-appearance))
                 (handle (etaf-ui--media-open-in-host
                          host-fn 'etaf-media-browser caller-buf caller-win
                          theme-ref appearance-ref view-fn close-fn)))
            (setcar panel-box handle)
            handle)
        (let ((buf (get-buffer-create "*ETAF Media*")))
          (setcar buf-box buf)
          (etaf-mount buf view-fn)
          (pop-to-buffer-same-window buf)
          buf)))))

(provide 'etaf-ui-media)
;;; etaf-ui-media.el ends here
