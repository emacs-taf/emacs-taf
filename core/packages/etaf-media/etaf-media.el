;;; etaf-media.el --- Native video playback and media engine for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.10
;; Package-Requires: ((emacs "29.1") (etaf "0.3.32") (ebox "3.1.25"))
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
;; and falls back to `image'; on compliant 24-bit text terminals `auto' uses
;; `kitty' streaming.  `gpu', `kitty' and `image' select a specific backend;
;; missing capabilities silently keep the `image' path, so an application runs
;; unchanged on released Emacs versions.  `ascii' and `color' modes ignore
;; this setting.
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
;; `kitty' or `image'.
;; `auto' prefers the native hardware `gpu' video layer when `libmpv' and the
;; platform GPU surface are ready on a live graphical frame (macOS
;; Metal, Windows Direct3D 11 + DirectComposition, Linux Vulkan WSI), and
;; falls back to `image'; on compliant 24-bit text terminals `auto' uses
;; `kitty' Unicode placeholder streaming in `image' mode.  `gpu' requests the
;; native GPU overlay and falls back to `image' when unavailable.  `kitty'
;; requests Kitty terminal graphics on text frames.  `image' forces the
;; pure-Emacs image frame pipeline (file-backed TIFF ring under `libmpv', JPEG
;; under `ffmpeg').  Missing capabilities fall back cleanly.  `ascii' and
;; `color' modes ignore this setting.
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
;; with `:handle', `:backend', `:playing', `:frame', `:frame-count', `:loop',
;; `:speed', `:width', `:height' and `:ended'.
;;
;; Function: etaf-pip-open (id view &key title parent (size 'medium) (corner 'bottom-right) theme on-return on-close on-resize on-size-change on-corner-change)
;;;###autoload (autoload 'etaf-pip-open "etaf-media" nil nil)
;; Open a floating adaptive Picture-in-Picture window for symbol ID showing
;; VIEW.  Delegates child-frame creation and focus management to the
;; `pip-frame' Portal host registered via `etaf-portal-register-host' (installed
;; by `etaf-posframe').  Returns the PiP buffer.
;;
;; Function: etaf-pip-close (id &optional restore-focus)
;;;###autoload (autoload 'etaf-pip-close "etaf-media" nil nil)
;; Close the floating Picture-in-Picture window ID and return non-nil if open.
;; With RESTORE-FOCUS non-nil, return input focus to the parent frame.
;;
;; Function: etaf-pip-active-p (id)
;;;###autoload (autoload 'etaf-pip-active-p "etaf-media" nil nil)
;; Return non-nil when floating Picture-in-Picture window ID is active.
;;
;; Function: etaf-pip-bounds (id)
;;;###autoload (autoload 'etaf-pip-bounds "etaf-media" nil nil)
;; Return the reactive live inner bounds plist of Picture-in-Picture window ID
;; (`:width-px', `:height-px', `:cols', `:rows', `:cell-w', `:cell-h', `:size'
;; and `:corner').
;;
;; Function: etaf-pip-frame (id)
;;;###autoload (autoload 'etaf-pip-frame "etaf-media" nil nil)
;; Return the floating child frame of Picture-in-Picture window ID, or nil.
;;
;; Function: etaf-pip-buffer (id)
;;;###autoload (autoload 'etaf-pip-buffer "etaf-media" nil nil)
;; Return the mounted buffer of Picture-in-Picture window ID, or nil.
;;
;; Function: etaf-pip-cycle-size (id)
;;;###autoload (autoload 'etaf-pip-cycle-size "etaf-media" nil nil)
;; Cycle Picture-in-Picture window ID among `small', `medium' and `large'.
;;
;; Function: etaf-pip-cycle-corner (id)
;;;###autoload (autoload 'etaf-pip-cycle-corner "etaf-media" nil nil)
;; Dock Picture-in-Picture window ID clockwise across the parent frame corners
;; while preserving any manually dragged dimensions.
;;
;; Function: etaf-pip-refresh-chrome (id)
;;;###autoload (autoload 'etaf-pip-refresh-chrome "etaf-media" nil nil)
;; Repaint Picture-in-Picture window ID's background, border and header bar.
;;
;; Function: etaf-fullscreen-mode (&optional buffer)
;;;###autoload (autoload 'etaf-fullscreen-mode "etaf-media" nil nil)
;; Return BUFFER's reactive fullscreen mode: nil, `window' or `frame'.
;; BUFFER defaults to the current buffer.
;;
;; Function: etaf-fullscreen-active-p (&optional buffer)
;;;###autoload (autoload 'etaf-fullscreen-active-p "etaf-media" nil nil)
;; Return non-nil when BUFFER is currently in `window' or `frame' fullscreen.
;;
;; Function: etaf-fullscreen-enter (&optional mode buffer &key (hide-mode-line t) on-change)
;;;###autoload (autoload 'etaf-fullscreen-enter "etaf-media" nil nil)
;; Enter fullscreen MODE (`window' or `frame') for BUFFER.
;; `window' hides the buffer's mode-line in place without changing splits or OS
;; spaces; `frame' saves window splits and the frame's `fullscreen' parameter,
;; collapses to one window, enters OS fullscreen on graphical frames, and
;; restores everything on exit or buffer kill.
;;
;; Function: etaf-fullscreen-exit (&optional buffer)
;;;###autoload (autoload 'etaf-fullscreen-exit "etaf-media" nil nil)
;; Exit fullscreen for BUFFER, restoring mode-line, splits and frame state.
;;
;; Function: etaf-fullscreen-toggle (&optional mode buffer &key (hide-mode-line t) on-change)
;;;###autoload (autoload 'etaf-fullscreen-toggle "etaf-media" nil nil)
;; Toggle fullscreen MODE (`window' or `frame') for BUFFER, switching directly
;; between tiers or exiting when MODE is already active.
;;
;; Variable: etaf-media-use-posframe
;; When non-nil (default t), present `etaf-media-viewer' and `etaf-media-open'
;; inside a centered child-frame portal on graphical displays when a
;; `child-frame' Portal host is registered via `etaf-portal-register-host'
;; (such as by `etaf-posframe').  Text terminals and headless sessions always
;; fall back to an in-buffer overlay or dedicated buffer.
;;
;; Variable: etaf-media-viewer-theme
;; Color mode for `etaf-media-viewer' and `etaf-media-open' (default auto).
;; `auto' follows the host application's active ETAF Theme (or Emacs default
;; face when opened standalone); `dark' always uses the dark theater palette;
;; `light' always uses the light gallery palette.  Pressing `t' inside an open
;; viewer toggles light/darkroom contrast for the current session.
;;
;; Variable: etaf-media-open-video-function
;; Optional function `(SOURCE)' opening a video in an external ETAF player.
;; SOURCE is a local path, URL, or source plist (carrying optional `:start'
;; seconds).  Video player applications register their entry point here so
;; `etaf-media-viewer' and document viewers can hand off playback without
;; depending upward on an application package.
;;
;; Component: etaf-media-viewer (&key open kind src source-size title subtitle caption duration on-close on-previous on-next on-ended on-open-player autoplay loop audio volume start-position controls)
;; Parameters:
;; :open — Value/ref/computed; default nil (closed). Caller controls lifetime.
;; :kind — image/animation/video/audio; default image.
;; :src — Source required for visible media: image Host file/descriptor, animated GIF/WebP path, etaf-video source, or audio file path. Default nil supplies no media.
;; :source-size — Optional pair (width . height) of positive integer pixels; nil reads/probes image/animation/video dimensions once (skipping remote network probes).
;; :title, :subtitle, :caption — Optional strings; default nil. Header name, secondary name and media description.
;; :duration — Optional nonnegative number of seconds; default nil. Audio total duration.
;; :on-close — Required function (), even while closed. Caller closes the viewer.
;; :on-previous, :on-next — Optional functions (); default nil (no corresponding browse action). Caller switches media.
;; :on-ended — Optional function (); default nil. Invoked once when video, animation or audio finishes naturally.
;; :on-open-player — Optional function (src pos); default nil. Adds an external-player icon button in the header for videos.
;; :autoplay — Optional flag; default t. Start video/animation/audio playback on open; does not affect static images.
;; :loop — Optional flag or :default (t for animation, nil for video); default :default. Repeat playback at end.
;; :audio — Optional flag or :default (follows etaf-video-audio); default :default. Initial sound state.
;; :volume — Optional number in 0..100 or nil (follows etaf-video-audio-volume); default nil. Initial sound volume.
;; :start-position — Optional nonnegative seconds; default nil. Resumes video/audio playback at that offset when opened.
;;
;; Show one image, animated image, video or audio file in a controlled floating
;; viewer over the application.  When `etaf-media-use-posframe' is non-nil on a
;; graphical display and a `child-frame' Portal host is registered, the viewer
;; projects into a centered theme-aware child frame (`etaf-media-viewer-theme',
;; default `auto'; press `t' to toggle darkroom contrast) so parent reading
;; state stays intact; otherwise it falls back to a full-viewport in-buffer
;; overlay.  Images support zoom (`+', `-', `0' fit, `1' 100%) and gallery
;; browsing (`←'/'→' or `p'/'n'); animations provide play/pause (`SPC'), frame
;; stepping (`,' / `.') and speed (`s'); videos and audio provide a full
;; scrubbable transport bar, volume and seamless `:start-position' handoff.
;; Escape, `q' or the close icon requests ON-CLOSE.
;;
;; Function: etaf-media-open (path &optional gallery)
;;;###autoload (autoload 'etaf-media-open "etaf-media" nil t)
;; Open local media PATH (a file or directory) in the universal floating media
;; browser.  For a single file, sibling media files in its directory form a
;; browsable gallery (`←' / `→'); for a directory, all supported images, GIFs,
;; videos and audio inside it open in sorted order.  Optional GALLERY overrides
;; sibling discovery with an explicit list of paths or media plists.  Uses a
;; centered child-frame portal on graphical displays when a `child-frame'
;; Portal host is registered, or a dedicated `*ETAF Media*' buffer otherwise.
;;
;; Variable: etaf-media-card-frame-padding
;; Default symmetrical pixel gap (default 2) between a 1px media frame border
;; and visual media inside `etaf-media-card'.  Gaps up to `font-descent - 1'
;; use zero-raise image `:inset' with zero extra vertical rows; larger values
;; use Ebox native `(px N)' four-side padding.  Per-instance `:frame-padding'
;; overrides this default.
;;
;; Variable: etaf-media-card-audio-padding
;; Default Ebox `:padding' spec (default `'((px 8) (ch 2))') for inline audio
;; cards rendered by `etaf-media-card'.  Inner column width derives from its
;; horizontal padding automatically.
;;
;; Component: etaf-media-card (&key src kind alt caption poster max-columns max-rows width height source-size duration exists playable autoplay loop muted playing handle compact bordered frame-padding on-press on-toggle-play on-open-viewer on-open-viewer-at on-open-external controls)
;; Parameters:
;; :src — Local path, file:// URI, HTTP(S) URL or image descriptor.
;; :kind — auto (default), image, animation, video or audio.
;; :alt, :caption — Optional strings; default nil. Accessible label and footer caption.
;; :poster — Optional local poster image path for video cards; default nil.
;; :max-columns, :max-rows — Positive integer cell bounds; defaults 88 and 34.
;; :width, :height — Optional positive pixel bounds; default nil.
;; :source-size — Optional pixel pair (width . height); nil probes once when local.
;; :duration — Optional non-negative seconds for video/audio footer; default nil.
;; :exists, :playable — Optional booleans or :auto (default). Override local/decoder probing.
;; :autoplay, :loop — Optional booleans or :default. Controls animation/video playback.
;; :muted — Optional boolean; default nil. Mutes inline video audio when non-nil.
;; :playing — :uncontrolled (default) or boolean/ref/computed for controlled inline playback.
;; :handle — Optional symbol passed to etaf-video or etaf-animated-image; default nil.
;; :compact — Optional flag; default nil. Left-aligns small inline images.
;; :bordered — Optional flag; default t. Draws 1px hairline border on graphical frames.
;; :frame-padding — Optional non-negative integer pixel gap between 1px border and visual media; default nil (follows etaf-media-card-frame-padding).
;; :on-press, :on-toggle-play, :on-open-viewer, :on-open-viewer-at, :on-open-external — Optional callbacks.
;;
;; Render a modern inline media player or frame for static images, animated
;; GIF/WebP, local or remote HTTP(S) videos, inline audio and missing
;; placeholders.  Hovering or focusing the card reveals icon controls inside a
;; constant 1-row dock without layout shift or occluding GPU video overlays.
;; Static images and animations open the floating viewer on click/RET (`SPC'
;; toggles animations); videos play/pause inline on click/SPC with a live
;; transport bar and pop out to the floating viewer on expand/RET/f via
;; ON-OPEN-VIEWER-AT (carrying the live playback timestamp) or ON-OPEN-VIEWER.
;;
;; Function: etaf-media-watch-p (object)
;;;###autoload (autoload 'etaf-media-watch-p "etaf-media" nil nil)
;; Return non-nil when OBJECT is a watch controller created by
;; `etaf-media-watch-create'.
;;
;; Function: etaf-media-watch-create (&key handle pip-handle pip-id buffer (speeds etaf-media-watch--default-speeds) (speed 1) (volume etaf-video-audio-volume) (audio t) (interval etaf-media-watch--default-interval) (save-interval etaf-media-watch--default-save-interval) on-save-progress on-ended on-close on-tick on-fullscreen-change on-pip-open on-pip-close on-pip-return subtitle-fn status-fn pip-view-fn pip-title-fn pip-theme-fn (pip-size 'medium) (pip-corner 'bottom-right) (time-ref 'etaf-watch-time) (duration-ref 'etaf-watch-duration) (cinema-time-ref 'etaf-watch-cinema-time) (pip-time-ref 'etaf-watch-pip-time) (subtitle-ref 'etaf-watch-subtitle) (pip-subtitle-ref 'etaf-watch-pip-subtitle) (status-ref 'etaf-watch-status))
;;;###autoload (autoload 'etaf-media-watch-create "etaf-media" nil nil)
;; Create a reusable 4Hz retained-HUD video watch controller owning playback
;; refs, zero-reflow Retained-Host HUD polling, fullscreen/PiP orchestration,
;; and pluggable `:on-save-progress', `:on-ended', `:on-close', and `:on-tick'
;; hooks.  Automatically disposes when created inside an active effect scope.
;;
;; Function: etaf-media-watch-configure (watch &key (buffer :keep) (handle :keep) (pip-handle :keep) (on-fullscreen-change :keep) (on-save-progress :keep) (on-ended :keep) (on-close :keep) (on-tick :keep))
;;;###autoload (autoload 'etaf-media-watch-configure "etaf-media" nil nil)
;; Update mutable runtime bindings (host buffer, video handles, or callbacks)
;; on WATCH without recreating its reactive refs, returning WATCH.
;;
;; Function: etaf-media-watch-ref (watch key)
;;;###autoload (autoload 'etaf-media-watch-ref "etaf-media" nil nil)
;; Return the reactive ETAF ref for KEY on WATCH (`:playing', `:position',
;; `:duration', `:progress', `:speed', `:volume', `:audio', `:muted',
;; `:buffering', `:ended', `:error', `:fullscreen', or `:pip-active').
;;
;; Function: etaf-media-watch-state (watch)
;;;###autoload (autoload 'etaf-media-watch-state "etaf-media" nil nil)
;; Return a detached plist snapshot of WATCH's current playback state.
;;
;; Function: etaf-media-watch-tick (watch)
;;;###autoload (autoload 'etaf-media-watch-tick "etaf-media" nil nil)
;; Run one 4Hz telemetry poll, Retained-Host HUD push, and hook dispatch.
;;
;; Function: etaf-media-watch-play-pause (watch)
;;;###autoload (autoload 'etaf-media-watch-play-pause "etaf-media" nil nil)
;; Toggle playback on WATCH and return the updated playing boolean.
;;
;; Function: etaf-media-watch-seek (watch seconds &optional relative)
;;;###autoload (autoload 'etaf-media-watch-seek "etaf-media" nil nil)
;; Seek WATCH to SECONDS (or by delta SECONDS when RELATIVE is non-nil),
;; clamped to known duration, and return target seconds.
;;
;; Function: etaf-media-watch-set-speed (watch speed)
;;;###autoload (autoload 'etaf-media-watch-set-speed "etaf-media" nil nil)
;; Set WATCH playback rate to numeric SPEED or `cycle', `up', `down', `reset'.
;;
;; Function: etaf-media-watch-set-volume (watch volume &optional relative)
;;;###autoload (autoload 'etaf-media-watch-set-volume "etaf-media" nil nil)
;; Set WATCH volume (0..100, or relative delta when RELATIVE is non-nil).
;;
;; Function: etaf-media-watch-toggle-mute (watch)
;;;###autoload (autoload 'etaf-media-watch-toggle-mute "etaf-media" nil nil)
;; Toggle WATCH audio mute state and return non-nil when muted.
;;
;; Function: etaf-media-watch-toggle-fullscreen (watch &optional mode)
;;;###autoload (autoload 'etaf-media-watch-toggle-fullscreen "etaf-media" nil nil)
;; Toggle fullscreen MODE (`window', `frame', or `exit') for WATCH.
;;
;; Function: etaf-media-watch-toggle-pip (watch &optional action)
;;;###autoload (autoload 'etaf-media-watch-toggle-pip "etaf-media" nil nil)
;; Toggle floating Picture-in-Picture on WATCH (or perform `open', `close',
;; or `return').
;;
;; Function: etaf-media-watch-dispose (watch)
;;;###autoload (autoload 'etaf-media-watch-dispose "etaf-media" nil nil)
;; Dispose WATCH idempotently, cancelling its 4Hz timer, saving progress,
;; exiting fullscreen/PiP, and invoking `:on-close'.
;;
;; Function: etaf-media-watch-keys (watch &key extra (seek-step 10) (volume-step 10) on-prev on-next on-cc on-close)
;;;###autoload (autoload 'etaf-media-watch-keys "etaf-media" nil nil)
;; Return canonical ETAF `:keys' bindings for WATCH transport controls merged
;; with optional EXTRA overrides.
;;
;; Function: etaf-media-watch-fit-canvas (aspect-or-size stage-cols stage-rows cell-w cell-h)
;;;###autoload (autoload 'etaf-media-watch-fit-canvas "etaf-media" nil nil)
;; Compute `(COLUMNS . ROWS)' tightly fitting ASPECT-OR-SIZE inside
;; STAGE-COLS by STAGE-ROWS for CELL-W by CELL-H pixel cells.
;;
;; Component: etaf-media-watch-hud (&key watch px-w cols rows cw gap-mid palette playing buffering audio-on volume speed cc-on volume-step progress-ref progress-fill-ref progress-id time-ref time-text on-seek on-toggle on-prev on-next on-toggle-audio on-vol-delta on-cycle-speed on-toggle-cc extra-right ref-prefix position left top width height controls)
;; Render a 4-tier responsive retained-HUD transport deck for Fullscreen and
;; Picture-in-Picture video views.
;;
;; Component: etaf-media-watch-topbar (&key title badge meta cols fs-mode palette on-drawer on-toggle-frame on-toggle-pip on-exit frame-key pip-key exit-help ref-prefix position left top width height)
;; Render an ultra-slim 1-row pure fullscreen cinema top bar with aligned
;; controls.
;;
;; Component: etaf-media-watch-stage (&key watch src handle aspect stage-cols stage-rows cw lh mode autoplay loop audio volume speed display-fps device-pixel-ratio scrim-bg subtitle-ref subtitle-text show-subtitle on-toggle overlay ref)
;; Render a centered dark cinema video stage with optional Retained-Host
;; subtitle strip.
;;
;; Function: etaf-media-image-cache-create (&rest options)
;;;###autoload (autoload 'etaf-media-image-cache-create "etaf-media" nil nil)
;; Create a bounded async HTTP + LRU memory/disk image cache from OPTIONS
;; (`:cache-dir', `:max-memory-entries', `:max-disk-files', `:headers-fn',
;; `:proxy-fn', `:config-ttl', `:curl-program', `:timeout', `:default-ext').
;;
;; Function: etaf-media-image-cache-get (cache url &optional on-ready)
;;;###autoload (autoload 'etaf-media-image-cache-get "etaf-media" nil nil)
;; Return cached local file path for URL in CACHE immediately if on disk
;; (touching LRU order), or return nil and schedule a coalesced async `curl'
;; download with 60s negative TTL on failure and mtime disk eviction.
;;
;; Function: etaf-media-image-cache-file (cache url)
;;;###autoload (autoload 'etaf-media-image-cache-file "etaf-media" nil nil)
;; Return deterministic SHA1-named local file path under CACHE for URL without I/O.
;;
;; Function: etaf-media-image-cache-image (cache url &rest image-props)
;;;###autoload (autoload 'etaf-media-image-cache-image "etaf-media" nil nil)
;; Return bounded LRU-cached Emacs image descriptor (backed by `etaf-list-cache')
;; for downloaded URL with IMAGE-PROPS, or nil if not yet on disk.
;;
;; Function: etaf-media-image-cache-prune (cache)
;;;###autoload (autoload 'etaf-media-image-cache-prune "etaf-media" nil nil)
;; Prune oldest cached files in CACHE beyond `:max-disk-files', returning
;; the deleted file count.
;;
;; Function: etaf-media-image-cache-clear (cache &optional delete-disk)
;;;###autoload (autoload 'etaf-media-image-cache-clear "etaf-media" nil nil)
;; Clear CACHE's in-memory LRU cache (and disk files when DELETE-DISK is non-nil).
;;
;; Function: etaf-media-history-open (db-path &rest options)
;;;###autoload (autoload 'etaf-media-history-open "etaf-media" nil nil)
;; Open a unified `etaf-db'-backed playback progress and preference store at
;; DB-PATH with OPTIONS (`:namespace' default "default", `:max-entries' default 1000).
;;
;; Function: etaf-media-history-close (store)
;;;###autoload (autoload 'etaf-media-history-close "etaf-media" nil nil)
;; Close media history STORE idempotently.
;;
;; Function: etaf-media-history-save-position (store item-id position &optional duration metadata)
;;;###autoload (autoload 'etaf-media-history-save-position "etaf-media" nil nil)
;; Upsert ITEM-ID's playback POSITION, optional DURATION, and JSON-encoded
;; METADATA in STORE, pruning oldest items beyond `:max-entries'.
;;
;; Function: etaf-media-history-get-position (store item-id)
;;;###autoload (autoload 'etaf-media-history-get-position "etaf-media" nil nil)
;; Return saved progress plist `(:item-id :position :duration :updated-at :metadata)'
;; for ITEM-ID in STORE, or nil.
;;
;; Function: etaf-media-history-recent (store &optional limit)
;;;###autoload (autoload 'etaf-media-history-recent "etaf-media" nil nil)
;; Return recent item progress plists from STORE ordered by `updated_at DESC'.
;;
;; Function: etaf-media-history-remove (store item-id)
;;;###autoload (autoload 'etaf-media-history-remove "etaf-media" nil nil)
;; Remove ITEM-ID from STORE's playback progress table.
;;
;; Function: etaf-media-history-put-pref (store key value)
;;;###autoload (autoload 'etaf-media-history-put-pref "etaf-media" nil nil)
;; Store JSON-encoded preference VALUE under KEY in STORE and return VALUE.
;;
;; Function: etaf-media-history-get-pref (store key &optional default)
;;;###autoload (autoload 'etaf-media-history-get-pref "etaf-media" nil nil)
;; Return preference KEY from STORE, or DEFAULT when unset.
;;
;; Function: etaf-media-bg-audio-start (&rest spec)
;;;###autoload (autoload 'etaf-media-bg-audio-start "etaf-media" nil nil)
;; Start a detached headless audio-only `mpv --no-video' (or `ffplay -nodisp
;; -autoexit') process from SPEC (`:url', `:file', `:audio-url', `:headers',
;; `:proxy', `:start-seconds', `:volume', `:speed', `:on-exit') and return handle.
;;
;; Function: etaf-media-bg-audio-stop (handle)
;;;###autoload (autoload 'etaf-media-bg-audio-stop "etaf-media" nil nil)
;; Stop background audio process HANDLE idempotently.
;;
;; Function: etaf-media-bg-audio-live-p (handle)
;;;###autoload (autoload 'etaf-media-bg-audio-live-p "etaf-media" nil nil)
;; Return non-nil while background audio process HANDLE is live.
;;
;; Function: etaf-media-pip-dimensions (&optional preset)
;;;###autoload (autoload 'etaf-media-pip-dimensions "etaf-media" nil nil)
;; Return standard `(WIDTH . HEIGHT)' cell dimensions for PiP PRESET
;; (`compact', `default', or `large').
;;
;; Function: etaf-media-pip-standard-keys (&rest actions)
;;;###autoload (autoload 'etaf-media-pip-standard-keys "etaf-media" nil nil)
;; Return standard PiP `:keys' bindings from ACTIONS (`:on-toggle', `:on-close',
;; `:on-restore', `:on-seek-back', `:on-seek-forward', `:on-mute', `:on-prev',
;; `:on-next').
;;
;; Component: etaf-media-pip-shell (&key title subtitle status playing position duration video-view on-toggle on-close on-restore palette compact)
;; Render a pure-Host (`ebox'/`etaf') Picture-in-Picture card shell with title,
;; restore/close chrome, optional video/stage slot, and compact transport bar.
;;
;; Function: etaf-media-publish-activity (id &rest state)
;;;###autoload (autoload 'etaf-media-publish-activity "etaf-media" nil nil)
;; Publish or clear (`:clear t') a 2-second position-quantized live media
;; activity ID via `etaf-activity-publish' / `etaf-activity-remove'.
;;
;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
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
      (add-to-list 'load-path lisp-dir)
      (when (and (bound-and-true-p byte-compile-current-file)
                 (equal (file-name-nondirectory byte-compile-current-file)
                        "etaf-media.el"))
        (let ((pkg-dir (file-name-directory (directory-file-name lisp-dir)))
              (mods '("etaf-media-source" "etaf-media-mpv-gpu"
                      "etaf-media-probe" "etaf-media-artwork"
                      "etaf-media-audio" "etaf-media-mpv"
                      "etaf-media-session" "etaf-media-anim-decode"
                      "etaf-media-anim-backends" "etaf-media-animation"
                      "etaf-media-video-render" "etaf-media-video"
                      "etaf-media-pip" "etaf-media-fullscreen"
                      "etaf-media-controls" "etaf-media-viewer-theme"
                      "etaf-media-transport" "etaf-media-viewer"
                      "etaf-media-browser" "etaf-media-card-parts"
                      "etaf-media-card" "etaf-media-workbench"
                      "etaf-media-workbench-views" "etaf-media-image-cache"
                      "etaf-media-history" "etaf-media-pip-kit"))
              clean-lp stale)
          (dolist (p load-path)
            (unless (and (stringp p)
                         (not (equal (directory-file-name (expand-file-name p))
                                     (directory-file-name lisp-dir)))
                         (string-match-p "/etaf-media-[0-9][^/]*/lisp/?\\'" p))
              (push p clean-lp)))
          (setq load-path (nreverse clean-lp))
          (dolist (mod mods)
            (when (featurep (intern mod))
              (let ((hist load-history) src)
                (while (and hist (not src))
                  (when (member (cons 'provide (intern mod)) (cdar hist))
                    (setq src (caar hist)))
                  (setq hist (cdr hist)))
                (when (or (null src) (not (file-in-directory-p src pkg-dir)))
                  (setq stale t)))))
          (when stale
            (dolist (mod mods)
              (load (expand-file-name (concat mod ".el") lisp-dir) nil t t))))))))

(require 'etaf)
(require 'ebox)
(require 'etaf-media-source)
(require 'etaf-media-mpv-gpu)
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-audio)
(require 'etaf-media-mpv)
(require 'etaf-media-session)
(require 'etaf-media-anim-decode)
(require 'etaf-media-anim-backends)
(require 'etaf-media-animation)
(require 'etaf-media-video-render)
(require 'etaf-media-video)
(require 'etaf-media-pip)
(require 'etaf-media-fullscreen)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)
(require 'etaf-media-transport)
(require 'etaf-media-viewer)
(require 'etaf-media-browser)
(require 'etaf-media-card-parts)
(require 'etaf-media-card)
(require 'etaf-media-workbench)
(require 'etaf-media-workbench-views)
(require 'etaf-media-image-cache)
(require 'etaf-media-history)
(require 'etaf-media-pip-kit)

(provide 'etaf-media)
;;; etaf-media.el ends here
