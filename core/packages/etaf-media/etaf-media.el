;;; etaf-media.el --- Native video playback and media engine for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.4
;; Package-Requires: ((emacs "29.1") (etaf "0.3.22") (ebox "3.1.17"))
;; Keywords: multimedia, ui, tools
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Native video playback, libmpv/ffmpeg session engine, hardware GPU overlay
;; layer and the `etaf-video' Component for ETAF applications.
;;
;; Public API
;;
;; Load this package with (require 'etaf-media) after adding the repository
;; root to `load-path'.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.  The ETAF Reference Manual contains workflows.
;;
;; Component: etaf-video (&key src (columns 100) (rows 30) (mode 'image) (ramp etaf-video-density-ramp) (audio etaf-video-audio) (volume etaf-video-audio-volume) (speed 1) (loop nil) (autoplay t) handle device-pixel-ratio display-fps position left top z-index)
;; Render a live video source in a fixed COLUMNS by ROWS canvas.
;;
;; SRC is nil for the built-in demo, a local file name, an HTTP(S) URL, or a
;; plist accepted by the video source normalizer.  A plist may name separate
;; video and audio streams with `:audio-url' and carry `:headers' and
;; `:proxy' for authenticated playback; `etaf-video-source-info' documents
;; the normalized keys.  MODE is `image' (one scaled
;; JPEG per frame, graphical frames only, falling back to `ascii' elsewhere),
;; `ascii' (one density-ramp character per pixel) or `color' (two full-color
;; pixels per `▀' half-block cell).  RAMP defaults to
;; `etaf-video-density-ramp', AUDIO/VOLUME/SPEED configure playback, and
;; AUTOPLAY starts it at mount; without AUTOPLAY the first frame is shown
;; paused.  DEVICE-PIXEL-RATIO overrides the display's device pixel ratio for
;; `image' frames so Retina screens stay sharp.  DISPLAY-FPS is nil (use
;; `etaf-video-display-fps') or a positive integer presentation-rate cap.
;; `etaf-video-render-backend' selects how a graphical frame reaches the
;; screen: `auto' (the default) prefers the native hardware `gpu' video layer
;; (macOS Metal, Windows Direct3D 11 + DirectComposition, Linux Vulkan WSI) when
;; `libmpv' and the platform GPU surface are available in a live graphical
;; frame (giving browser-grade low-CPU playback without recompiling Emacs),
;; then `canvas' if the `canvas' image type and `native/etaf-video-canvas' are
;; built, and falls back to `image'.  `gpu', `canvas' and `image' select a
;; specific backend; missing capabilities silently keep the `image' path, so an
;; application runs unchanged on released Emacs versions.  `ascii' and `color'
;; modes ignore this setting.
;; Image frames share one image across row-height slices so adjacent content
;; and controls below the canvas retain their normal line heights.  POSITION,
;; LEFT, TOP and Z-INDEX place the canvas; they are declared on the canvas node
;; itself so the retained content route can prove an inline placement winner
;; even when the canvas sits deep in an application layout.
;; AUDIO, VOLUME, SPEED and LOOP also accept refs/computed sources; the Component
;; reads them in its playback effect, not its View. Live volume must stay
;; within 0..100 and speed must remain positive. LOOP non-nil repeats playback
;; from the beginning on natural end-of-file. Their identity can stay fixed
;; while a shared UI control updates the value without rebuilding the shell.
;;
;; HANDLE is a symbol registered while mounted for the `etaf-video-play'
;; family of control functions; a video without a handle still plays itself.
;;
;; Function: etaf-video-play (handle)
;;;###autoload (autoload 'etaf-video-play "etaf-media" nil nil)
;; Start or resume the mounted video identified by HANDLE.
;;
;; Function: etaf-video-pause (handle)
;;;###autoload (autoload 'etaf-video-pause "etaf-media" nil nil)
;; Pause the mounted video identified by HANDLE, keeping the last picture.
;;
;; Function: etaf-video-toggle-playback (handle)
;;;###autoload (autoload 'etaf-video-toggle-playback "etaf-media" nil nil)
;; Toggle the mounted video identified by HANDLE between play and pause.
;;
;; Function: etaf-video-step (handle)
;;;###autoload (autoload 'etaf-video-step "etaf-media" nil nil)
;; Pause the mounted video identified by HANDLE and present one more frame.
;;
;; Function: etaf-video-step-back (handle)
;;;###autoload (autoload 'etaf-video-step-back "etaf-media" nil nil)
;; Pause the mounted video identified by HANDLE and step backward one frame.
;; On libmpv this steps backward frame-accurately; on ffmpeg it seeks back 1s.
;;
;; Function: etaf-video-seek (handle seconds)
;;;###autoload (autoload 'etaf-video-seek "etaf-media" nil nil)
;; Move the mounted video identified by HANDLE to SECONDS.  A playing video
;; continues from there; a paused video presents that frame and stays paused.
;;
;; Function: etaf-video-set-speed (handle speed)
;;;###autoload (autoload 'etaf-video-set-speed "etaf-media" nil nil)
;; Set the playback rate of the mounted video identified by HANDLE.
;;
;; Function: etaf-video-set-volume (handle volume)
;;;###autoload (autoload 'etaf-video-set-volume "etaf-media" nil nil)
;; Set the audio volume of the mounted video identified by HANDLE, 0 to 100.
;;
;; Function: etaf-video-set-audio (handle audio)
;;;###autoload (autoload 'etaf-video-set-audio "etaf-media" nil nil)
;; Turn the audio sidecar of the mounted video identified by HANDLE on or off.
;;
;; Function: etaf-video-set-loop (handle loop)
;;;###autoload (autoload 'etaf-video-set-loop "etaf-media" nil nil)
;; Enable or disable looping playback on the mounted video identified by HANDLE.
;;
;; Function: etaf-video-set-property (handle name value)
;;;###autoload (autoload 'etaf-video-set-property "etaf-media" nil nil)
;; Set playback engine property NAME to VALUE on mounted video HANDLE.
;; Supported on the libmpv engine; returns nil on engines without properties.
;;
;; Function: etaf-video-get-property (handle name &optional type)
;;;###autoload (autoload 'etaf-video-get-property "etaf-media" nil nil)
;; Read playback engine property NAME from mounted video HANDLE.
;; TYPE is `node' (default), `string', `bool', `int' or `float'.
;;
;; Function: etaf-video-command (handle &rest args)
;;;###autoload (autoload 'etaf-video-command "etaf-media" nil nil)
;; Send engine command ARGS to mounted video HANDLE (libmpv engine).
;;
;; Function: etaf-video-mpv-available-p ()
;;;###autoload (autoload 'etaf-video-mpv-available-p "etaf-media" nil nil)
;; Return non-nil when the cross-platform libmpv native backend is available.
;;
;; Function: etaf-video-gpu-available-p ()
;;;###autoload (autoload 'etaf-video-gpu-available-p "etaf-media" nil nil)
;; Return non-nil when the native hardware GPU video layer is available.
;;
;; Function: etaf-video-source-info (source)
;;;###autoload (autoload 'etaf-video-source-info "etaf-media" nil nil)
;; Return SOURCE's normalized playback metadata as a plist.
;;
;; SOURCE is nil for the built-in demo, a local file name, an HTTP(S) URL, or
;; a plist accepted by the `etaf-video' Component.  A local file name may
;; start with `~' or be relative to `default-directory'; it is expanded to an
;; absolute `:file' and `:target' before the decoders run.  The result holds
;; `:kind', `:file', `:url', `:target', `:audio-url', `:audio-target',
;; `:headers', `:proxy', `:width', `:height', `:duration', `:fps' and
;; `:audio'.  A source
;; whose video and audio are separate HTTP(S) streams describes them with
;; `:audio-url'; `:headers' (an alist, a hash table or one `Name: value'
;; string) and `:proxy' apply to every request both decoders make.  A present
;; `:audio-url' implies `:audio'.  Values come from ffprobe when it runs; a
;; missing ffprobe keeps documented defaults.  The result is authoritative
;; metadata and can be passed back as the Component's `:src' without another
;; probe, so an application that resizes or restarts a video keeps them.
;; Unsupported sources, unreadable files and malformed network options signal
;; `user-error'.
;;
;; Function: etaf-video-state (handle)
;;;###autoload (autoload 'etaf-video-state "etaf-media" nil nil)
;; Return the mounted video identified by HANDLE as a detached plist.
;; Keys are `:handle', `:engine', `:render-backend', `:mode', `:source',
;; `:playing', `:position', `:duration', `:speed', `:format', `:width',
;; `:height', `:display-fps', `:source-fps', `:received', `:presented',
;; `:dropped', `:audio', `:buffering', `:error' and `:ended'.  A handle with
;; no mounted video signals `user-error'.
;;
;; Variable: etaf-video-audio
;; Whether new videos play their source's audio track by default.
;; A `etaf-video' Component's `:audio' property overrides it per instance.
;;
;; Variable: etaf-video-audio-volume
;; Default audio volume for new videos, from 0 to 100.
;;
;; Variable: etaf-video-density-ramp
;; Characters used for one video pixel in the `ascii' render mode,
;; from darkest to lightest; must be nonempty and single-line.
;;
;; Variable: etaf-video-display-fps
;; Display timer rate in frames per second for new video playback.
;; It caps the presented frame rate; values below 1 are raised to 1.
;;
;; Variable: etaf-video-render-backend
;; Rendering backend for `etaf-video' playback: `auto' (default), `gpu',
;; `canvas', `kitty' or `image'.
;; `auto' prefers the native hardware `gpu' video layer when `libmpv' and the
;; platform GPU surface are ready on a live graphical frame (macOS
;; Metal, Windows Direct3D 11 + DirectComposition, Linux Vulkan WSI), then `canvas'
;; when Emacs supports canvas images and `native/etaf-video-canvas' is built,
;; and falls back to `image'; on compliant 24-bit text terminals `auto' uses
;; `kitty' Unicode placeholder streaming in `image' mode.  `gpu' requests the
;; native GPU overlay and falls back to `image' when unavailable.  `canvas'
;; reads BGRA frames into one Emacs canvas image in place.  `kitty' requests
;; Kitty terminal graphics on text frames.  `image' forces the pure-Emacs
;; image frame pipeline (file-backed TIFF ring under `libmpv', JPEG under
;; `ffmpeg').  Missing capabilities fall back cleanly.  `ascii' and `color'
;; modes ignore this setting.
;;
;; Variable: etaf-video-engine
;; Playback engine for `etaf-video': `auto' (default), `mpv' or `ffmpeg'.
;; `auto' uses the optional cross-platform libmpv native module on graphical
;; frames in `image' mode and falls back to `ffmpeg' otherwise.
;;
;; Variable: etaf-video-mpv-library
;; Optional explicit path to the libmpv shared library (`dylib', `so' or `dll').
;;
;; Variable: etaf-video-ffmpeg-program
;; Name or absolute path of the ffmpeg executable used to decode video.
;;
;; Variable: etaf-video-ffplay-program
;; Name or absolute path of the ffplay executable used for audio.
;;
;; Variable: etaf-video-ffprobe-program
;; Name or absolute path of the ffprobe executable used for metadata.
;;
;; Variable: etaf-media-image-extensions
;; File extensions recognized as static or animated images.
;;
;; Variable: etaf-media-video-extensions
;; File extensions recognized as video media.
;;
;; Variable: etaf-media-audio-extensions
;; File extensions recognized as audio media.
;;
;; Variable: etaf-media-autoplay-animations
;; Whether `etaf-animated-image' starts playing automatically when mounted
;; with `:autoplay :default'.
;;
;; Function: etaf-media-probe (source &key kind)
;;;###autoload (autoload 'etaf-media-probe "etaf-media" nil nil)
;; Probe media SOURCE (local path, `file://' URI or HTTP(S) URL) and return
;; a detached metadata plist with `:kind', `:source', `:remote', `:exists',
;; `:width', `:height', `:animated', `:frame-count', `:delays', `:duration',
;; `:fps', `:audio' and `:playable'.  Optional KIND overrides extension
;; classification.  Local probes are cached by file identity; remote URLs
;; perform no network I/O.
;;
;; Function: etaf-media-kind (source &optional declared-kind)
;;;###autoload (autoload 'etaf-media-kind "etaf-media" nil nil)
;; Return the resolved media kind symbol for SOURCE: `image', `animation',
;; `video' or `audio'.  DECLARED-KIND overrides extension classification.
;;
;; Function: etaf-media-fit-grid (pixels max-columns max-rows &key declared-width declared-height cell-width cell-height upscale (default-columns 48) (default-rows 14))
;;;###autoload (autoload 'etaf-media-fit-grid "etaf-media" nil nil)
;; Return `(COLUMNS . ROWS)' fitting PIXELS into MAX-COLUMNS by MAX-ROWS
;; while preserving source aspect ratio.  Optional DECLARED-WIDTH and
;; DECLARED-HEIGHT override intrinsic pixels; UPSCALE allows enlarging past
;; natural size; DEFAULT-COLUMNS and DEFAULT-ROWS supply fallback bounds.
;;
;; Component: etaf-animated-image (&key src (columns 48) (rows 14) (autoplay :default) (loop t) (speed 1) handle background inset on-ended)
;; Render a lightweight multi-frame GIF or animated WebP in a COLUMNS by ROWS
;; canvas driven by ETAF's shared animation clock and retained Host updates.
;; Optional INSET is nil (default) or `(TOP . BOTTOM)' non-negative pixels left
;; open on the first and last rows (matching the Ebox `image' Host) so native
;; box borders stay crisp.  Pauses automatically when scrolled off screen or
;; covered by an overlay, and falls back to static frame 0 on non-graphical
;; frames.
;;
;; Function: etaf-animated-image-play (handle)
;;;###autoload (autoload 'etaf-animated-image-play "etaf-media" nil nil)
;; Start or resume the mounted `etaf-animated-image' identified by HANDLE.
;;
;; Function: etaf-animated-image-pause (handle)
;;;###autoload (autoload 'etaf-animated-image-pause "etaf-media" nil nil)
;; Pause the mounted `etaf-animated-image' identified by HANDLE.
;;
;; Function: etaf-animated-image-toggle (handle)
;;;###autoload (autoload 'etaf-animated-image-toggle "etaf-media" nil nil)
;; Toggle playback of the mounted `etaf-animated-image' identified by HANDLE.
;;
;; Function: etaf-animated-image-step (handle)
;;;###autoload (autoload 'etaf-animated-image-step "etaf-media" nil nil)
;; Pause the mounted `etaf-animated-image' HANDLE and advance one frame.
;;
;; Function: etaf-animated-image-step-back (handle)
;;;###autoload (autoload 'etaf-animated-image-step-back "etaf-media" nil nil)
;; Pause the mounted `etaf-animated-image' HANDLE and step back one frame.
;;
;; Function: etaf-animated-image-state (handle)
;;;###autoload (autoload 'etaf-animated-image-state "etaf-media" nil nil)
;; Return the mounted `etaf-animated-image' HANDLE state as a detached plist
;; with `:handle', `:playing', `:frame', `:frame-count', `:loop', `:speed',
;; `:width', `:height' and `:ended'.
;;
;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-media")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-media.el" dir))
                                (file-exists-p (expand-file-name "etaf-media.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf)
(require 'ebox)
(require 'etaf-media-source)
(require 'etaf-media-probe)
(require 'etaf-media-audio)
(require 'etaf-media-mpv)
(require 'etaf-media-session)
(require 'etaf-media-animation)
(require 'etaf-media-video)

(provide 'etaf-media)
;;; etaf-media.el ends here
