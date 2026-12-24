# Native Video

Native video playback lives in the `etaf-media` package (`(require 'etaf-media)`). A video is an ordinary Component whose canvas shows live frames instead of text the application re-renders. The canvas has a fixed cell size, a playback session behind it owns the frame producer and the optional audio sidecar, and each presented frame updates only the canvas Host through the retained content route — so a running video never pays for a full application render. Frames come from a local file, an HTTP(S) stream, the built-in test pattern or a metadata plist that was probed once; audio is off unless it is asked for; and the decoder, metadata prober and audio player are external programs that can be replaced per variable. This chapter defines the canvas Component, the source metadata, the playback handle, the callbacks a session reports, the render modes and their presentation rules, the audio sidecar, and what happens when an external program is missing. [Runtime](runtime.md) defines the retained Host content update each frame uses; [Installation and Loading](installation-and-loading.md) lists the optional programs and the degradation each one causes.

## The video canvas

<!-- index: etaf-video; video canvas; render mode; autoplay; handle; device pixel ratio -->

The `etaf-video` Component renders one video source into a fixed `COLUMNS` by `ROWS` cell canvas. A mounted Component starts a playback session: the session decodes the source into frames, keeps only the newest complete frame for the display timer, and hands each presented frame to the canvas. The canvas is a normal box in the surrounding layout; the placement properties are declared on the canvas node itself, and unpublished space is hidden rather than reflowed, so a video keeps its intrinsic cell size next to ordinary siblings.

`mode` chooses how one frame becomes canvas text. `image` shows one scaled JPEG per frame as an image cell and needs the buffer to be displayed in a graphical frame; anywhere else it falls back to `ascii`, so a layout written for one environment still renders in the other. `ascii` maps each pixel to one density-ramp character, and `color` shows two full-color pixels per `▀` half-block cell. The canvas text is the same number of lines in every mode, which is what lets application chrome sit below the video.

#### Component: etaf-video (&key src (columns 100) (rows 30) (mode 'image) (ramp etaf-video-density-ramp) (audio etaf-video-audio) (volume etaf-video-audio-volume) (speed 1) (loop nil) (autoplay t) handle device-pixel-ratio display-fps position left top z-index)

Render a live video source in a fixed COLUMNS by ROWS canvas.

**Arguments.** SRC is nil for the built-in demo, a local file name, an HTTP(S) URL, or a source plist (see `etaf-video-source-info`). COLUMNS and ROWS are the canvas size in character cells and default to 100 and 30. MODE is `image`, `ascii` or `color`. RAMP is the density ramp for `ascii` and defaults to `etaf-video-density-ramp`. AUDIO, VOLUME and SPEED configure playback and default to `etaf-video-audio`, `etaf-video-audio-volume` and 1. LOOP repeats playback continuously when non-nil (default nil) and may be a ref or computed value. AUTOPLAY starts playback when the Component mounts; with nil the first frame is shown paused. DISPLAY-FPS is nil or a positive integer and defaults to `etaf-video-display-fps`. DEVICE-PIXEL-RATIO is nil or a positive number and defaults to the display's scale factor. HANDLE is a symbol that registers the mounted video for the `etaf-video-play` family. POSITION, LEFT, TOP and Z-INDEX place the canvas.

**Semantics.** Mounting creates the playback session, registers HANDLE, and either plays or presents the first frame. A change to SRC, COLUMNS, ROWS, MODE, RAMP, DEVICE-PIXEL-RATIO or DISPLAY-FPS rebuilds the session: at the current position, or from the beginning for a new SRC, and a paused session stays paused. A source that had ended and is shown paused is rebuilt one frame before its end so a size change redraws the last picture at the new size. AUDIO, VOLUME and SPEED may each be a ref or computed value; changing them updates the running session in place without rebuilding the canvas, and their identity can stay fixed while a shared control updates the value. Each presented frame updates the canvas Host's content directly; the old frame image is released after the new one is committed. Unmounting stops the producer and the audio sidecar, releases the frame cache and unregisters HANDLE.

**Returns.** A View.

**Errors.** A prop outside its contract signals `etaf-component-call-error` naming the property and the expected value; the nine checked properties are COLUMNS, ROWS, MODE, RAMP, VOLUME, SPEED, HANDLE, DISPLAY-FPS and DEVICE-PIXEL-RATIO. A handle already mounted by another video signals `user-error` with `"An etaf-video is already mounted for handle %s"`. An unusable SRC signals `user-error` as `etaf-video-source-info` describes, before any decoder starts. A missing decoder signals `user-error` with `"ffmpeg is not available: %s"`. When a canvas update fails while playing, the session is destroyed and the failure is written to `*Messages*`; the last picture stays on the canvas.

**Example.** A paused terminal-friendly canvas.

```elisp
(etaf-video :src nil :mode 'ascii :columns 40 :rows 12
            :handle 'player :autoplay nil)
```

**See also.** `etaf-video-source-info`, `etaf-video-play`, `etaf-video-state`.

## Sources and metadata

<!-- index: etaf-video-source-info; source kinds; probe defaults; normalized metadata -->

A source is described once and then used by value: probing returns a plist that the Component accepts directly, so an application that reads dimensions or duration before mounting does not probe twice. A video source may split its video and audio into two HTTP(S) streams, and carries request headers and a proxy for authenticated playback.

#### Function: etaf-video-source-info (source)

Return SOURCE's normalized playback metadata as a plist.

**Arguments.** SOURCE is nil for the built-in demo, a local file name, an HTTP(S) URL string, or a plist with `:file`, `:url` or `:demo`. A local file name may start with `~` or be relative to `default-directory`; it is expanded with `expand-file-name` before probing. A `:url` source may also name a separate audio stream with `:audio-url` and carry `:headers` (an alist, a hash table or one `Name: value' string) and `:proxy' for network access. A plist that already carries `:kind` is treated as authoritative metadata, which is what this function returns.

**Semantics.** The result holds `:kind` (`file`, `url` or `demo`), `:file`, `:url`, `:target` (the video stream ffmpeg opens), `:audio-url`, `:audio-target` (the stream the audio sidecar opens, falling back to `:target`), `:headers`, `:proxy`, `:width`, `:height`, `:duration`, `:fps` (the source frame rate) and `:audio` (whether the source reports an audio stream; a present `:audio-url` implies one). Only the video stream is probed, never the audio URL, and the probe carries the same `:headers` and `:proxy`. A missing prober keeps the documented defaults of 640 by 360 at 25 frames per second with no duration and no audio. The demo needs no program and reports 640 by 360, 30 frames per second and 30 seconds. An authoritative plist is copied as given, so its missing keys stay nil rather than being filled with defaults, except `:audio-target` and the `:audio` a present `:audio-url` implies. Each call probes; the result can be passed back later without another probe.

**Returns.** The metadata plist.

**Errors.** `error→ user-error` with `"Unsupported etaf-video source kind: %S"` for a `:kind` other than the three, `"Unsupported etaf-video source: %S"` for a value that is not a string, a source plist or nil, `"Video file is not readable: %S"` when a file is missing or unreadable, `"Video URL must be http or https: %S"` when a `:url` entry is not an HTTP(S) URL, `"Video audio URL must be http or https: %S"` when `:audio-url` is not, `"Video proxy must be an http or https URL: %S"` when `:proxy` is not, and `"Video header line is malformed: %S"`, `"Video headers must be name and value strings: %S"` or `"Video header names and values must not contain control characters: %S"` for a malformed header entry. A bare string that is neither an HTTP(S) URL nor a readable file is treated as a file name and reports the file error.

**Example.**

```elisp
(etaf-video-source-info nil)
;; ⇒ (:kind demo :file nil :url nil :target nil :audio-url nil
;;    :audio-target nil :headers nil :proxy nil :width 640 :height 360
;;    :duration 30 :fps 30 :audio nil)
```

A source with separate streams that needs headers and a proxy:

```elisp
(etaf-video-source-info
 '(:url "https://media.example/video.m4s"
   :audio-url "https://media.example/audio.m4s"
   :headers '(("User-Agent" . "MyApp/1.0"))
   :proxy "http://127.0.0.1:7890"))
```

**See also.** `etaf-video`, `etaf-video-state`, `etaf-video-seek`.

## Playback control

<!-- index: etaf-video-play; etaf-video-pause; etaf-video-toggle-playback; etaf-video-step; etaf-video-seek; etaf-video-set-speed; etaf-video-state; :on-state -->

The control functions address a mounted video by the HANDLE its Component registered. The video is a playback session with a small state machine: a producer may be running or released, a step may be pending, and the source may have ended. Every control returns the handle's new state through `etaf-video-state`, and a session reports state changes through the `:on-state` callback. Controls act immediately; nothing waits for the next display tick except the frame presentation itself.

#### Function: etaf-video-play (handle)

Start or resume the mounted video identified by HANDLE.

**Arguments.** HANDLE is the symbol registered by a mounted `etaf-video`.

**Semantics.** Playback starts a producer and the audio sidecar if the session is configured to play audio. A resume restarts the producer at the last presented position, so it never fast-forwards to catch up with wall-clock time. A pending manual step is cancelled, because playing supersedes it.

**Returns.** The handle.

**Errors.** `error→ user-error` with `"Video handle must be a symbol: %S"` for a non-symbol, and with `"No mounted etaf-video for handle %S"` when no mounted video owns HANDLE.

**See also.** `etaf-video-pause`, `etaf-video-toggle-playback`, `etaf-video-state`.

#### Function: etaf-video-pause (handle)

Pause the mounted video identified by HANDLE.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** The producer and the audio sidecar are released; the last picture stays on the canvas and `etaf-video-state` keeps reporting the position it reached. A paused video presents nothing until a step, a seek or playback resumes.

**Returns.** The handle.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-play`, `etaf-video-step`, `etaf-video-seek`.

#### Function: etaf-video-toggle-playback (handle)

Toggle the mounted video identified by HANDLE between play and pause.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** A playing video pauses; a paused video plays. A video that has ended restarts from its beginning, which makes the function the usual binding for a single play button.

**Returns.** The handle.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-play`, `etaf-video-state`.

#### Function: etaf-video-step (handle)

Pause the mounted video identified by HANDLE and present one more frame.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** A playing video is paused first. The session then starts a producer for exactly one frame, presents it and releases the producer again. Closing the producer deliberately does not count as the video ending: `etaf-video-state` still reports `:ended` nil.

**Returns.** The handle.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-step-back`, `etaf-video-pause`, `etaf-video-seek`, `etaf-video-state`.

#### Function: etaf-video-step-back (handle)

Pause the mounted video identified by HANDLE and step backward one frame.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** On the `mpv` engine this issues a frame-accurate backward step (`frame-back-step`); on the `ffmpeg` backend it pauses and seeks one second earlier.

**Returns.** `t`.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-step`, `etaf-video-seek`, `etaf-video-engine`.

#### Function: etaf-video-seek (handle seconds)

Move the mounted video identified by HANDLE to SECONDS.

**Arguments.** HANDLE is the registered symbol; SECONDS is a position in seconds, clamped to the source duration when one is known.

**Semantics.** A playing video restarts its producer at the new position and continues from there; a paused video presents the frame at the new position and stays paused. Seeking is how a progress bar or a scrub gesture moves a video.

**Returns.** The handle.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-step`, `etaf-video-state`, `etaf-video-source-info`.

#### Function: etaf-video-set-speed (handle speed)

Set the playback rate of the mounted video identified by HANDLE.

**Arguments.** HANDLE is the registered symbol; SPEED is a positive number, where 1 is the source rate.

**Semantics.** A playing video restarts its producer at the same position with the new read rate, so the change applies without losing the position; a paused video keeps the value for its next playback. The same value is the Component's SPEED input.

**Returns.** The handle.

**Errors.** `error→ user-error` with `"Playback speed must be a positive number: %S"` for a non-positive or non-numeric SPEED, plus the handle errors of `etaf-video-play`.

**See also.** `etaf-video-state`, `etaf-video`.

#### Function: etaf-video-set-loop (handle loop)

Enable or disable seamless EOF looping on the mounted video identified by HANDLE.

**Arguments.** HANDLE is the registered symbol; LOOP non-nil loops continuously and nil stops at end-of-file.

**Semantics.** On the `mpv` engine this toggles the native `loop-file` property in place without restarting decoding. On the `ffmpeg` engine, reaching end-of-file after presenting at least one frame with no decoder error immediately restarts playback from zero.

**Returns.** `t`.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video`, `etaf-video-state`.

#### Function: etaf-video-state (handle)

Return the mounted video identified by HANDLE as a detached plist.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** The plist describes the session at the call: `:handle`, `:engine` (`mpv` or `ffmpeg`), `:render-backend` (`gpu`, `kitty` or `image`), `:mode` (the effective render mode after the `image` fallback), `:source` (the file name, the URL string, or the symbol `demo`), `:playing`, `:position` (seconds; the seek base plus elapsed time while frames arrive, clamped to the duration), `:duration`, `:speed`, `:format` (the producer's frame format: `gpu`, `tiff-file`, `tiff`, `ppm`, `gray`, `rgb24` or `mjpeg`), `:width` and `:height` (producer pixels), `:display-fps`, `:source-fps`, `:received`, `:presented`, `:dropped`, `:audio`, `:buffering`, `:error` and `:ended`. The result does not address the session after it returns, so it is safe to store and compare. `:audio` reports the session's audio setting; a source without an audio stream stays silent even when it is true. `:buffering` is non-nil while waiting for the first frame or when a live stream stalls; `:error` holds the decoder diagnostic when the producer exits non-zero.

**Returns.** The detached state plist.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-play`, `etaf-video-seek`, `etaf-video-toggle-playback`.

#### Property: :on-state

The state callback of a video playback session.

**Arguments.** A function of one argument, the session; optional.

**Semantics.** The session calls it after every state change: when playback starts, pauses, steps, seeks or changes speed, volume or audio, and when the source ends. It runs after the state is updated, so the callback reads the new state. The native Component uses it to keep presentation and audio in step; an application that needs the same notification reads `etaf-video-state` on its own schedule.

**See also.** `etaf-video-state`, `etaf-video-play`, `:on-frame`.

## Audio

<!-- index: etaf-video-audio; etaf-video-audio-volume; etaf-video-set-volume; etaf-video-set-audio; audio sidecar -->

Audio plays through a separate player process, the *sidecar*, so decoding the picture and playing the sound stay independent. A source that names a separate `:audio-url` plays that stream; otherwise the sidecar opens the video source itself. The sidecar receives the same `:headers` and `:proxy` as the video decoder, so an authenticated source takes its picture and sound from one access description. A session owns at most one sidecar; it starts with playback and is released by pause, seek, speed change or unmount. A source that reports no audio stream, the built-in demo and a missing player all stay silent without an error.

#### Variable: etaf-video-audio

Whether new videos play their source's audio track by default.

**Semantics.** The variable defaults to nil, so a video is silent unless it is asked for sound; the `etaf-video` Component's AUDIO input overrides it per instance and may be a ref or computed value. The setting is a request, not a guarantee: a source without an audio stream stays silent.

**See also.** `etaf-video-audio-volume`, `etaf-video-set-audio`, `etaf-video`.

#### Variable: etaf-video-audio-volume

Default audio volume for new videos, from 0 to 100.

**Semantics.** The variable defaults to 100 and is the default for the Component's VOLUME input, which overrides it per instance. A volume change applies to the running sidecar without restarting the picture.

**See also.** `etaf-video-audio`, `etaf-video-set-volume`.

#### Function: etaf-video-set-volume (handle volume)

Set the audio volume of the mounted video identified by HANDLE.

**Arguments.** HANDLE is the registered symbol; VOLUME is from 0 to 100.

**Semantics.** A playing video restarts its audio sidecar at the same position with the new level; a paused video keeps the value for its next playback. A source with no audio stream is unaffected.

**Returns.** The handle.

**Errors.** `error→ user-error` with `"Audio volume must be between 0 and 100: %S"` for a value outside the range, plus the handle errors of `etaf-video-play`.

**See also.** `etaf-video-set-audio`, `etaf-video-audio-volume`, `etaf-video-state`.

#### Function: etaf-video-set-audio (handle audio)

Turn the audio sidecar of the mounted video identified by HANDLE on or off.

**Arguments.** HANDLE is the registered symbol; AUDIO non-nil enables sound, nil disables it.

**Semantics.** Enabling starts the sidecar when the video is playing; disabling stops it. A source without an audio stream stays silent whichever way the flag is set, and `etaf-video-state` still reports the requested setting.

**Returns.** The handle.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-set-volume`, `etaf-video-audio`, `etaf-video-state`.

#### Property: :on-stopped

Preemption callback of a standalone audio playback session.

**Arguments.** A function of one argument, the audio player session; optional.

**Semantics.** Invoked when a standalone audio session (driven by `etaf-media-card` or `etaf-media-viewer` via `libmpv` or `ffplay`) is stopped because another standalone audio source started playback, allowing the preempted UI to reset its playing indicator.

**See also.** `etaf-media-card`, `etaf-media-viewer`, `:on-ended`.

## Presentation

<!-- index: :on-frame; etaf-video-density-ramp; etaf-video-display-fps; frame dropping; density ramp -->

The producer, the display timer and the canvas form a pipeline: the producer fills frames as fast as the decoder delivers them, the session keeps only the newest complete frame, and the display timer presents one frame per period. When frames arrive faster than the display rate, the extra frames are dropped and counted, never queued; the canvas shows the newest picture available at each tick. A presentation failure does not kill the session's producer silently: the session is destroyed and the failure is written to `*Messages*`, leaving the last picture in place.

#### Property: :on-frame

The frame callback of a video playback session.

**Arguments.** A function of two arguments, the frame and the session; optional.

**Semantics.** The session calls it once for each frame it presents, after the frame is claimed at the display tick. The frame is the producer's bytes: one grayscale byte per pixel in the `gray` format, three RGB bytes per pixel in `rgb24`, or one complete JPEG image in `mjpeg`. The native Component installs the callback that maps the frame into its canvas; the callback defines the handoff between decoding and display, and a frame that reaches it is the newest complete frame the producer had at that moment.

**See also.** `etaf-video-display-fps`, `etaf-video-density-ramp`, `:on-state`.

#### Variable: etaf-video-density-ramp

Characters used for one video pixel in the `ascii` render mode.

**Semantics.** The string maps darkness to density from left to right and must be nonempty and single-line; it defaults to `" .:-=+*#%@"`. Each grayscale byte selects the character nearest to its darkness, so a two-character ramp produces a hard threshold and a ten-character ramp ten levels. The variable supplies the default for videos that mount after the change; a mounted canvas keeps the ramp captured when it mounted unless the Component call is evaluated again with a new value, and a per-instance RAMP input overrides the variable.

**Errors.** `error→ user-error` with `"Video density ramp must be a nonempty single-line string: %S"` when the value is empty or contains a newline.

**See also.** `etaf-video`, `etaf-video-display-fps`.

#### Variable: etaf-video-display-fps

Display timer rate in frames per second for new video playback.

**Semantics.** The value defaults to 30, caps the presented frame rate, and is raised to 1 when it is below 1. It does not throttle the producer: the decoder runs at the rate playback speed asks for, and frames that arrive between display ticks are overwritten. A lower value trades smoothness for fewer publications and less per-tick work in the Emacs main thread. The Component's DISPLAY-FPS input overrides the variable per instance and must be a positive integer.

**See also.** `etaf-video`, `:on-frame`, `etaf-video-set-speed`.

#### Variable: etaf-video-render-backend

Rendering backend that puts a graphical video frame on screen.

**Semantics.** The value defaults to `auto`: on a live graphical frame it prefers the native hardware `gpu` video overlay when `libmpv` and `egfx` are ready (a Metal `CAMetalLayer` on macOS, a pass-through child `HWND` + Direct3D 11 / DirectComposition surface on Windows, or an X11 `XShape` / Wayland `wl_subsurface` + Vulkan 1.0+ WSI surface on Linux, requiring no Emacs recompilation), and falls back to `image`; on compliant 24-bit text terminals `auto` selects `kitty` Unicode placeholder streaming in `image` mode. `gpu` requests the native GPU overlay (transparently passing mouse and keyboard input through to Emacs and yielding to a single-frame snapshot whenever an in-buffer modal or overlay covers the canvas). `kitty` requests Kitty terminal graphics on text frames, streaming raw RGB24 frames in place without rewriting buffers. `image` forces the pure-Emacs image pipeline (an asynchronous file-backed TIFF ring under `libmpv`, or scaled JPEGs under `ffmpeg`), working on any Emacs that can display images. Missing capabilities fall back cleanly. `ascii` and `color` modes ignore the setting.

**See also.** `etaf-video`, `etaf-video-display-fps`.

## External programs

<!-- index: etaf-video-ffmpeg-program; etaf-video-ffplay-program; etaf-video-ffprobe-program; optional dependency -->

Three variables name the external programs video playback uses. Each accepts an executable name resolved on the search path or an absolute file name, so a project can pin a version or point at a wrapper script. [Installation and Loading](installation-and-loading.md) lists the degradation each missing program causes.

#### Variable: etaf-video-engine

Playback engine used by `etaf-video`: `auto` (default), `mpv` or `ffmpeg`.

**Semantics.** `auto` uses the optional cross-platform `libmpv` dynamic module (`native/etaf-video-mpv`) on graphical frames in `image` mode when available, giving frame-accurate A/V sync, seamless live volume/speed/resize, multi-track audio, native `libass` / dual subtitles, hardware decoding and video filters; otherwise it falls back to the `ffmpeg` subprocess pipeline. `mpv` requires `libmpv`; `ffmpeg` forces the subprocess pipeline. Installing via `M-x etaf-install` automatically downloads and verifies the prebuilt module into the ETAF user cache without a compiler (and `M-x etaf-install-native` fetches or refreshes it on demand); from a source checkout, `sh native/build-video-mpv-module.sh` builds it locally using only `emacs-module.h` and resolves `libmpv` dynamically at runtime.

**See also.** `etaf-video-mpv-available-p`, `etaf-video-mpv-library`, `etaf-video-set-property`.

#### Variable: etaf-video-mpv-library

Optional explicit path to the `libmpv` shared library (`dylib`, `so` or `dll`).

**Semantics.** Defaults to nil, searching the platform's standard library locations (`libmpv.2.dylib` on macOS, `libmpv.so.2` on Linux, `libmpv-2.dll` on Windows) and `ETAF_VIDEO_MPV_LIBRARY`.

**See also.** `etaf-video-mpv-available-p`, `etaf-video-engine`.

#### Function: etaf-video-mpv-available-p ()

Return non-nil when the cross-platform `libmpv` native backend is available.

**Semantics.** Loads `native/etaf-video-mpv` once and verifies that `libmpv` can be dynamically opened. Returns nil without signaling when either is absent.

**Returns.** `t` when ready, nil otherwise.

**See also.** `etaf-video-gpu-available-p`, `etaf-video-engine`, `etaf-video-mpv-library`.

#### Function: etaf-video-gpu-available-p ()

Return non-nil when the native hardware GPU video layer is available.

**Semantics.** Verifies that `etaf-video-mpv-available-p` is ready and that the current graphical Emacs session supports the platform native GPU video surface (macOS Metal `CAMetalLayer`, Windows Direct3D 11 + DirectComposition, or Linux X11/Wayland Vulkan 1.0+ WSI). Returns nil without signaling in terminal/batch sessions or on platforms without a native GPU surface.

**Returns.** `t` when ready, nil otherwise.

**See also.** `etaf-video-mpv-available-p`, `etaf-video-render-backend`, `etaf-video-state`, [GPU Surfaces and Charts](gpu-surfaces.md).

#### Function: etaf-video-set-property (handle name value)

Set playback engine property NAME to VALUE on mounted video HANDLE.

**Arguments.** HANDLE is the registered symbol, NAME is an engine property name string such as `"aid"`, `"sid"`, `"secondary-sid"`, `"video-rotate"`, `"brightness"`, `"audio-delay"` or `"ab-loop-a"`, and VALUE is a boolean, integer, float or string.

**Semantics.** On the `mpv` engine this updates the running playback property in place without restarting decoding. On engines that do not expose properties it returns nil.

**Returns.** `t` on success, an `(ERROR-CODE . MESSAGE)` cons on rejection, or nil when unsupported.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-get-property`, `etaf-video-command`, `etaf-video-engine`.

#### Function: etaf-video-get-property (handle name &optional type)

Read playback engine property NAME from mounted video HANDLE.

**Arguments.** HANDLE is the registered symbol, NAME is an engine property name string, and optional TYPE is `node` (default, returning native Lisp values including lists and alists for structured properties like `"track-list"` and `"chapter-list"`), `string`, `bool`, `int` or `float`.

**Semantics.** Returns the current property value on the `mpv` engine, or nil when unavailable or unsupported.

**Returns.** The property value or nil.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-set-property`, `etaf-video-command`.

#### Function: etaf-video-command (handle &rest args)

Send engine command ARGS to mounted video HANDLE.

**Arguments.** HANDLE is the registered symbol; ARGS are command arguments coerced to strings (such as `"sub-add"`, `"screenshot-to-file"`, `"frame-back-step"`).

**Semantics.** Dispatches the command on the `mpv` engine and returns `0` on success or `(ERROR-CODE . MESSAGE)` on failure; returns nil on engines without commands.

**Returns.** `0`, an error cons, or nil.

**Errors.** The handle errors of `etaf-video-play`.

**See also.** `etaf-video-set-property`, `etaf-video-get-property`.

#### Variable: etaf-video-ffmpeg-program

Name or absolute path of the ffmpeg executable used to decode video.

**Semantics.** The variable defaults to `"ffmpeg"`. A wrapper script can add decoder options; the framework appends the input, the scale filter and the output format after the program name. Without a usable program, starting playback signals `user-error` before any process exists.

**Errors.** `error→ user-error` with `"ffmpeg is not available: %s"` when the program cannot be found or started.

**See also.** `etaf-video-ffprobe-program`, `etaf-video-ffplay-program`, `etaf-video-play`.

#### Variable: etaf-video-ffplay-program

Name or absolute path of the ffplay executable used for audio.

**Semantics.** The variable defaults to `"ffplay"` and is part of the ffmpeg installation. Without a usable program, videos play without sound and no error is signaled, because audio is a sidecar and never gates the picture.

**See also.** `etaf-video-audio`, `etaf-video-ffmpeg-program`.

#### Variable: etaf-video-ffprobe-program

Name or absolute path of the ffprobe executable used for metadata.

**Semantics.** The variable defaults to `"ffprobe"`. Without a usable program, `etaf-video-source-info` keeps the documented defaults instead of failing, so a video still mounts with its own size chosen from the canvas.

**See also.** `etaf-video-source-info`, `etaf-video-ffmpeg-program`.

## Media probing and grid fitting

<!-- index: etaf-media-probe; etaf-media-kind; etaf-media-fit-grid; etaf-media-image-extensions; etaf-media-video-extensions; etaf-media-audio-extensions -->

Unified probing classifies any local file, `file://` URI or HTTP(S) URL into `image`, `animation`, `video` or `audio`, reading raster and SVG headers in pure Elisp so document viewers share one cached source of truth without rasterizing files or issuing network requests during render.

#### Variable: etaf-media-image-extensions

Canonical list of lowercase image file extensions recognized by `etaf-media` (including `png`, `jpg`, `jpeg`, `gif`, `webp`, `bmp`, `svg`, `ico`, `avif`, `tiff` and `tif`).

**See also.** `etaf-media-video-extensions`, `etaf-media-probe`.

#### Variable: etaf-media-video-extensions

Canonical list of lowercase video file extensions recognized by `etaf-media` (`mp4`, `mov`, `m4v`, `webm`, `avi`, `mkv`, `ogv`, `mpg`, `mpeg`, `wmv`, `flv`, `3gp`).

**See also.** `etaf-media-image-extensions`, `etaf-media-probe`.

#### Variable: etaf-media-audio-extensions

Canonical list of lowercase audio file extensions recognized by `etaf-media` (`mp3`, `wav`, `ogg`, `opus`, `flac`, `m4a`, `aac`).

**See also.** `etaf-media-video-extensions`, `etaf-media-probe`.

#### Function: etaf-media-probe (source &key kind)

Return a unified media metadata plist for local file, `file://` URI or HTTP(S) URL SOURCE.

**Arguments.** SOURCE is a local path, `file://` URI or HTTP(S) URL string. Optional KIND (`image`, `animation`, `video` or `audio`) overrides extension-based classification (for example when an HTML `<video>` tag omits a video extension).

**Semantics.** Parses PNG (including APNG `acTL`), GIF87a/89a (dimensions, frame count and per-frame GCE delays), WebP (`VP8`, `VP8L`, `VP8X` `ANIM`), JPEG SOF and SVG `width`/`height`/`viewBox` headers in pure Elisp without spawning subprocesses, and delegates local video dimensions and duration to `etaf-video-source-info`. Multi-frame GIF, animated WebP and APNG files report `:kind animation` and `:animated t`. Remote HTTP(S) URLs never perform network I/O and report `:remote t` and `:exists nil`. Local results are cached in a bounded 256-entry table keyed by canonical path, file size, modification time, KIND and decoder availability.

**Returns.** A plist with `:kind`, `:source`, `:remote`, `:exists`, `:width`, `:height`, `:animated`, `:frame-count`, `:delays`, `:duration`, `:fps`, `:audio` and `:playable`.

**See also.** `etaf-media-kind`, `etaf-media-fit-grid`, `etaf-video-source-info`.

#### Function: etaf-media-kind (source &optional declared-kind)

Return the resolved media kind symbol (`image`, `animation`, `video` or `audio`) for SOURCE.

**Arguments.** SOURCE is a path or URL string; optional DECLARED-KIND overrides extension-based classification.

**Semantics.** Delegates to `etaf-media-probe` and returns its `:kind` entry, reusing the bounded probe cache for local files.

**Returns.** One of `image`, `animation`, `video` or `audio`.

**See also.** `etaf-media-probe`, `etaf-media-fit-grid`.

#### Function: etaf-media-fit-grid (pixels max-columns max-rows &key declared-width declared-height cell-width cell-height upscale (default-columns 48) (default-rows 14))

Return `(COLUMNS . ROWS)` fitting PIXELS inside MAX-COLUMNS by MAX-ROWS while preserving aspect ratio.

**Arguments.** PIXELS is `(WIDTH . HEIGHT)` in positive pixels or nil. MAX-COLUMNS and MAX-ROWS cap the grid in character cells. Optional DECLARED-WIDTH and DECLARED-HEIGHT override intrinsic pixel bounds (scaling the omitted axis proportionally when only one is supplied). CELL-WIDTH and CELL-HEIGHT supply explicit cell metrics in pixels, defaulting to `etaf-display-metrics` on graphical frames and `8` by `16` on text terminals. UPSCALE non-nil permits scaling above natural size; nil caps scale at 1.0. DEFAULT-COLUMNS and DEFAULT-ROWS supply fallback cells when no pixel size is known.

**Returns.** A `(COLUMNS . ROWS)` cons of positive integers.

**See also.** `etaf-media-probe`, `etaf-media-card`.

## Animated images

<!-- index: etaf-animated-image; etaf-media-autoplay-animations; etaf-animated-image-play; etaf-animated-image-pause; etaf-animated-image-toggle; etaf-animated-image-step; etaf-animated-image-step-back; etaf-animated-image-state -->

The `etaf-animated-image` Component plays multi-frame GIF and animated WebP images on ETAF's shared animation clock, advancing frames in place through retained Host content updates so animated media never triggers full layout renders.

#### Variable: etaf-media-autoplay-animations

Whether `etaf-animated-image` instances start playing automatically on mount when visible (default `t`).

**See also.** `etaf-animated-image`, `etaf-media-card`.

#### Component: etaf-animated-image (&key src (columns 48) (rows 14) (autoplay :default) (loop t) (speed 1) handle background inset on-ended)

Render an animated GIF or WebP image into a fixed COLUMNS by ROWS canvas with retained per-frame updates.

**Arguments.** SRC is a readable local file path. COLUMNS and ROWS are the canvas size in character cells (default 48 and 14). AUTOPLAY controls initial playback (`:default` follows `etaf-media-autoplay-animations`, `t` plays, `nil` pauses on frame 0). LOOP repeats continuously when non-nil (default `t`). SPEED is a positive playback multiplier (default `1`) and may be a ref or computed value. HANDLE is an optional symbol registering the mounted instance for the `etaf-animated-image-*` control functions. BACKGROUND is an optional background color string; INSET is nil (default) or a `(TOP . BOTTOM)` cons of non-negative pixel insets left open on the first and last rows (matching the Ebox `image` Host) so surrounding native box borders stay crisp; ON-ENDED is an optional zero-argument callback invoked when a non-looping animation reaches its last frame.

**Semantics.** On graphical frames with multi-frame image support, frames advance on the shared `etaf-animation-tick` clock honoring per-frame delays clamped to at least 20 ms and swapping images through `etaf-runtime-update-host-content`. Animations pause automatically when scrolled out of every live window or occluded by a modal overlay, and resume when visible again. Animations with at most 60 frames keep a local frame cache; longer animations flush superseded frames with `image-flush`. On non-graphical frames or single-frame files, renders cleanly as a static `image` Host.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when COLUMNS, ROWS, SPEED, HANDLE, INSET or ON-ENDED violates its contract.

**See also.** `etaf-media-autoplay-animations`, `etaf-animated-image-toggle`, `etaf-media-card`.

#### Function: etaf-animated-image-play (handle)

Start or resume playback of the mounted `etaf-animated-image` registered under HANDLE.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** Resumes frame advancement from the current frame, or restarts from frame 0 when the animation had ended.

**Returns.** `t`.

**Errors.** `error→ user-error` when HANDLE is not a symbol or names no mounted `etaf-animated-image`.

**See also.** `etaf-animated-image-pause`, `etaf-animated-image-toggle`, `etaf-animated-image-state`.

#### Function: etaf-animated-image-pause (handle)

Pause the mounted `etaf-animated-image` registered under HANDLE, holding the current frame visible.

**Arguments.** HANDLE is the registered symbol.

**Returns.** `t`.

**Errors.** The handle errors of `etaf-animated-image-play`.

**See also.** `etaf-animated-image-play`, `etaf-animated-image-step`.

#### Function: etaf-animated-image-toggle (handle)

Toggle the mounted `etaf-animated-image` registered under HANDLE between playing and paused.

**Arguments.** HANDLE is the registered symbol.

**Returns.** `t`.

**Errors.** The handle errors of `etaf-animated-image-play`.

**See also.** `etaf-animated-image-play`, `etaf-animated-image-pause`.

#### Function: etaf-animated-image-step (handle)

Pause the mounted `etaf-animated-image` registered under HANDLE and advance by one frame.

**Arguments.** HANDLE is the registered symbol.

**Returns.** The new zero-based frame index.

**Errors.** The handle errors of `etaf-animated-image-play`.

**See also.** `etaf-animated-image-step-back`, `etaf-animated-image-state`.

#### Function: etaf-animated-image-step-back (handle)

Pause the mounted `etaf-animated-image` registered under HANDLE and move back by one frame.

**Arguments.** HANDLE is the registered symbol.

**Returns.** The new zero-based frame index.

**Errors.** The handle errors of `etaf-animated-image-play`.

**See also.** `etaf-animated-image-step`, `etaf-animated-image-state`.

#### Function: etaf-animated-image-state (handle)

Return a detached state plist for the mounted `etaf-animated-image` registered under HANDLE.

**Arguments.** HANDLE is the registered symbol.

**Semantics.** Reports `:handle`, `:src`, `:playing`, `:frame` (zero-based index), `:frame-count`, `:loop`, `:speed` and `:ended`.

**Returns.** The detached state plist.

**Errors.** The handle errors of `etaf-animated-image-play`.

**See also.** `etaf-animated-image`, `etaf-animated-image-toggle`.

#### Property: :on-ended

Completion callback for a non-looping animated image or media viewer item.

**Arguments.** A zero-argument function; optional.

**Semantics.** Invoked once when a non-looping `etaf-animated-image` reaches its last frame, or when `etaf-media-viewer` finishes playing a video, animation or audio item naturally.

**See also.** `etaf-animated-image`, `etaf-media-viewer`.

## Reusable video watch workbench

<!-- index: etaf-media-watch-create; etaf-media-watch-hud; etaf-media-watch-topbar; etaf-media-watch-stage; watch controller -->

Full-featured video player applications share a common watch workbench: reactive playback refs, a 4 Hz zero-reflow Retained-Host HUD poller, transport actions, fullscreen and Picture-in-Picture orchestration, periodic progress persistence, canonical keyboard bindings, and responsive cinema views (`etaf-media-watch-hud`, `etaf-media-watch-topbar`, `etaf-media-watch-stage`). The `etaf-media-watch-*` family packages these pieces in `etaf-media`.

#### Function: etaf-media-watch-p (object)

Return non-nil when OBJECT is a watch controller created by `etaf-media-watch-create`.

**Returns.** `t` when OBJECT is a watch controller, nil otherwise.

#### Function: etaf-media-watch-create (&key handle pip-handle pip-id buffer (speeds etaf-media-watch--default-speeds) (speed 1) (volume etaf-video-audio-volume) (audio t) (interval etaf-media-watch--default-interval) (save-interval etaf-media-watch--default-save-interval) on-save-progress on-ended on-close on-tick on-fullscreen-change on-pip-open on-pip-close on-pip-return subtitle-fn status-fn pip-view-fn pip-title-fn pip-theme-fn (pip-size 'medium) (pip-corner 'bottom-right) (time-ref 'etaf-watch-time) (duration-ref 'etaf-watch-duration) (cinema-time-ref 'etaf-watch-cinema-time) (pip-time-ref 'etaf-watch-pip-time) (subtitle-ref 'etaf-watch-subtitle) (pip-subtitle-ref 'etaf-watch-pip-subtitle) (status-ref 'etaf-watch-status))

Create a reusable 4 Hz retained-HUD video watch controller.

**Arguments.** HANDLE and PIP-HANDLE name the mounted `etaf-video` handles for the main stage and PiP window; PIP-ID is the symbol passed to `etaf-pip-open`; BUFFER is the host application buffer. SPEEDS sets the playback rate ladder (default `'(0.5 0.75 1 1.25 1.5 2)`), SPEED, VOLUME and AUDIO initialize playback state, INTERVAL sets HUD polling period in seconds (default 0.25), and SAVE-INTERVAL sets periodic progress saving in seconds (default 5.0). ON-SAVE-PROGRESS, ON-ENDED, ON-CLOSE, ON-TICK, ON-FULLSCREEN-CHANGE, ON-PIP-OPEN, ON-PIP-CLOSE and ON-PIP-RETURN hook lifecycle and telemetry events. SUBTITLE-FN and STATUS-FN format text pushed through Retained-Host updates to TIME-REF, DURATION-REF, CINEMA-TIME-REF, PIP-TIME-REF, SUBTITLE-REF, PIP-SUBTITLE-REF and STATUS-REF. PIP-VIEW-FN, PIP-TITLE-FN, PIP-THEME-FN, PIP-SIZE and PIP-CORNER configure floating PiP presentation.

**Semantics.** Starts a repeating telemetry timer that pushes HUD text through `etaf-runtime-update-host-content` without triggering full View renders, updating reactive refs only when discrete playback states change. When created inside an active ETAF effect scope, automatically registers `etaf-media-watch-dispose` with `etaf-on-scope-dispose`.

**Returns.** A watch controller.

**See also.** `etaf-media-watch-configure`, `etaf-media-watch-ref`, `etaf-media-watch-dispose`.

#### Function: etaf-media-watch-configure (watch &key (buffer :keep) (handle :keep) (pip-handle :keep) (on-fullscreen-change :keep) (on-save-progress :keep) (on-ended :keep) (on-close :keep) (on-tick :keep))

Update mutable runtime bindings on WATCH without recreating its reactive refs.

**Semantics.** Any omitted keyword (default `:keep`) preserves its existing binding. Allows a long-lived controller to rebind host buffers, handles or callbacks across view transitions.

**Returns.** WATCH.

#### Function: etaf-media-watch-ref (watch key)

Return the reactive ETAF ref for KEY on WATCH.

**Arguments.** KEY is one of `:playing`, `:position`, `:duration`, `:progress`, `:speed`, `:volume`, `:audio`, `:muted`, `:buffering`, `:ended`, `:error`, `:fullscreen` or `:pip-active`.

**Returns.** An ETAF ref readable with `etaf-value`.

#### Function: etaf-media-watch-state (watch)

Return a detached plist snapshot of WATCH's current playback state.

**Returns.** A plist carrying current playback, volume, speed, buffering, fullscreen and PiP state.

#### Function: etaf-media-watch-tick (watch)

Run one 4 Hz telemetry poll, Retained-Host HUD push, and hook dispatch on WATCH.

**Semantics.** Reads the active video handle's `etaf-video-state`, updates changed refs, pushes formatted clock, subtitle and status strings in place, invokes `:on-save-progress` when due, fires `:on-ended` once on natural EOF, and runs `:on-tick`. No-op after disposal.

**Returns.** WATCH.

#### Function: etaf-media-watch-play-pause (watch)

Toggle playback on WATCH and return the updated playing boolean.

**Semantics.** Drives `etaf-video-toggle-playback` on the active handle, updates `:playing`, and flushes `:on-save-progress` when pausing.

**Returns.** Non-nil when playing, nil when paused.

#### Function: etaf-media-watch-seek (watch seconds &optional relative)

Seek WATCH to SECONDS, or by delta SECONDS when RELATIVE is non-nil.

**Semantics.** Clamps the target to `[0, duration]` when duration is known, calls `etaf-video-seek` on the active handle, and refreshes progress and HUD clocks immediately.

**Returns.** Target position in floating-point seconds.

#### Function: etaf-media-watch-set-speed (watch speed)

Set WATCH playback rate to numeric SPEED or symbolic action `cycle`, `up`, `down` or `reset`.

**Semantics.** Resolves symbolic actions against WATCH's speed ladder, updates `:speed` and calls `etaf-video-set-speed`.

**Returns.** The new playback rate.

#### Function: etaf-media-watch-set-volume (watch volume &optional relative)

Set WATCH audio volume in `0..100`, or adjust by delta VOLUME when RELATIVE is non-nil.

**Semantics.** Clamps the result to `0..100`, unmutes automatically when raising volume above 0, updates `:volume` and calls `etaf-video-set-volume`.

**Returns.** The clamped integer volume.

#### Function: etaf-media-watch-toggle-mute (watch)

Toggle WATCH audio mute state.

**Semantics.** Flips `:muted` and `:audio` refs and drives `etaf-video-set-audio`.

**Returns.** Non-nil when muted, nil when unmuted.

#### Function: etaf-media-watch-toggle-fullscreen (watch &optional mode)

Toggle fullscreen MODE (`window`, `frame` or `exit`) for WATCH.

**Semantics.** Delegates to `etaf-fullscreen-toggle` or `etaf-fullscreen-exit` on WATCH's host buffer, updates `:fullscreen` and invokes `:on-fullscreen-change`.

**Returns.** The resulting fullscreen mode (`window`, `frame` or nil).

#### Function: etaf-media-watch-toggle-pip (watch &optional action)

Toggle floating Picture-in-Picture on WATCH, or perform explicit ACTION (`open`, `close` or `return`).

**Semantics.** Exits fullscreen before opening PiP via `etaf-pip-open` using `:pip-id` and `:pip-view-fn`, updates `:pip-active`, saves progress on close, and dispatches `:on-pip-open`, `:on-pip-close` and `:on-pip-return`.

**Returns.** `t` when PiP opens, nil when closed or returned.

#### Function: etaf-media-watch-dispose (watch)

Dispose WATCH idempotently.

**Semantics.** Cancels the polling timer, saves progress once, exits active fullscreen and PiP windows, and invokes `:on-close`. Safe to call repeatedly or from `etaf-on-scope-dispose`.

**Returns.** nil.

#### Function: etaf-media-watch-keys (watch &key extra (seek-step 10) (volume-step 10) on-prev on-next on-cc on-close)

Return canonical ETAF `:keys` bindings driving WATCH transport controls merged with optional EXTRA overrides.

**Arguments.** SEEK-STEP (default 10 seconds) configures `j`/`l` seek deltas; VOLUME-STEP (default 10) configures `[`/`]` volume steps; ON-PREV, ON-NEXT, ON-CC and ON-CLOSE bind `P`/`<`, `N`/`>`, `c` and `q`; EXTRA is a list of `(KEY FN DESC)` specs replacing defaults for matching keys.

**Returns.** A `:keys` binding list.

#### Function: etaf-media-watch-fit-canvas (aspect-or-size stage-cols stage-rows cell-w cell-h)

Compute `(COLUMNS . ROWS)` tightly fitting ASPECT-OR-SIZE inside STAGE-COLS by STAGE-ROWS for CELL-W by CELL-H pixel cells.

**Arguments.** ASPECT-OR-SIZE is a positive aspect ratio number, a `(WIDTH . HEIGHT)` cons, or a plist with `:width` and `:height` (defaulting to 16:9).

**Returns.** A `(COLUMNS . ROWS)` cons of positive integers.

#### Component: etaf-media-watch-hud (&key watch px-w cols rows cw gap-mid palette playing buffering audio-on volume speed cc-on volume-step progress-ref progress-fill-ref progress-id time-ref time-text on-seek on-toggle on-prev on-next on-toggle-audio on-vol-delta on-cycle-speed on-toggle-cc extra-right ref-prefix position left top width height controls)

Render a 4-tier responsive retained-HUD transport deck for fullscreen and Picture-in-Picture video views.

**Arguments.** WATCH optionally supplies default playback refs, clocks and callbacks; individual state and callback props override WATCH when provided. PX-W, COLS, ROWS and CW control responsive layout tiers (hiding secondary controls smoothly on narrow PiP windows); GAP-MID inserts a breathing row on taller stages; PALETTE supplies semantic colors (`:panel`, `:chip`, `:line`, `:hover`, `:ink`, `:muted`, `:accent`, `:accent-soft`, `:accent-text`) with ETAF Theme fallbacks. EXTRA-RIGHT appends extra action chips; REF-PREFIX namespaces stable host refs; POSITION, LEFT, TOP, WIDTH and HEIGHT position the deck; CONTROLS optionally overrides `etaf-media`'s self-contained headless control renderers (`:icon`, `:toggle-icon`, `:scrubber`).

**Returns.** A View.

#### Component: etaf-media-watch-topbar (&key title badge meta cols fs-mode palette on-drawer on-toggle-frame on-toggle-pip on-exit frame-key pip-key exit-help ref-prefix position left top width height)

Render an ultra-slim 1-row pure fullscreen cinema top bar with aligned controls.

**Arguments.** TITLE, BADGE and META display title, quality or status badge, and metadata clipped cleanly by COLS. FS-MODE reflects active fullscreen tier (`window` or `frame`). PALETTE supplies semantic colors. ON-DRAWER, ON-TOGGLE-FRAME, ON-TOGGLE-PIP and ON-EXIT bind header actions; FRAME-KEY, PIP-KEY and EXIT-HELP customize tooltips and labels; REF-PREFIX namespaces refs; POSITION, LEFT, TOP, WIDTH and HEIGHT place the bar.

**Returns.** A View.

#### Component: etaf-media-watch-stage (&key watch src handle aspect stage-cols stage-rows cw lh mode autoplay loop audio volume speed display-fps device-pixel-ratio scrim-bg subtitle-ref subtitle-text show-subtitle on-toggle overlay ref)

Render a centered dark cinema video stage with an optional Retained-Host subtitle strip.

**Arguments.** WATCH optionally supplies handle, audio, volume, speed, toggle action and subtitle ref defaults. SRC is the `etaf-video` source; ASPECT, STAGE-COLS, STAGE-ROWS, CW and LH compute canvas cells via `etaf-media-watch-fit-canvas`; MODE, AUTOPLAY, LOOP, AUDIO, VOLUME, SPEED, DISPLAY-FPS and DEVICE-PIXEL-RATIO forward to `etaf-video`. SCRIM-BG sets the cinema backdrop color; SHOW-SUBTITLE adds a 1-row subtitle strip addressed by SUBTITLE-REF with initial SUBTITLE-TEXT; OVERLAY replaces the video node with custom overlay Views; ON-TOGGLE handles stage press; REF attaches a host ref.

**Returns.** A View.

#### Property: :on-save-progress

Progress persistence callback of `etaf-media-watch-create` and `etaf-media-watch-configure`.

**Arguments.** Nil or a function of three arguments `(WATCH POSITION DURATION)`; optional.

**Semantics.** Invoked periodically while playing (at `:save-interval`), on pause, on natural end-of-file, on PiP close, and on disposal so applications persist playback checkpoints without polling separately.

**See also.** `etaf-media-watch-create`, `etaf-media-watch-dispose`.

#### Property: :on-tick

Telemetry tick callback of `etaf-media-watch-create` and `etaf-media-watch-configure`.

**Arguments.** Nil or a function of two arguments `(WATCH STATE)`; optional.

**Semantics.** Invoked after each 4 Hz telemetry poll in `etaf-media-watch-tick` with the watch controller and the latest detached `etaf-video-state` plist (or nil when no video is mounted).

**See also.** `etaf-media-watch-tick`, `etaf-media-watch-create`.

#### Property: :on-fullscreen-change

Fullscreen transition callback of `etaf-media-watch-create` and `etaf-media-watch-configure`.

**Arguments.** Nil or a function of one argument `(MODE)`; optional.

**Semantics.** Invoked whenever `etaf-media-watch-toggle-fullscreen` enters, switches or exits fullscreen, receiving `window`, `frame` or nil.

**See also.** `etaf-media-watch-toggle-fullscreen`, `etaf-fullscreen-toggle`.

#### Property: :on-pip-open

PiP open callback of `etaf-media-watch-create`.

**Arguments.** Nil or a function of one argument `(WATCH)`; optional.

**Semantics.** Invoked after `etaf-media-watch-toggle-pip` opens the floating Picture-in-Picture window.

**See also.** `etaf-media-watch-toggle-pip`, `:on-pip-close`, `:on-pip-return`.

#### Property: :on-pip-close

PiP close callback of `etaf-media-watch-create`.

**Arguments.** Nil or a function of one argument `(WATCH)`; optional.

**Semantics.** Invoked when the watch controller's floating Picture-in-Picture window closes (either directly or during disposal) after saving progress.

**See also.** `etaf-media-watch-toggle-pip`, `:on-pip-open`, `:on-pip-return`.

#### Property: :on-pip-return

PiP return-to-stage callback of `etaf-media-watch-create`.

**Arguments.** Nil or a function of one argument `(WATCH)`; optional.

**Semantics.** Invoked after the user returns from floating Picture-in-Picture back to the main player window via `etaf-media-watch-toggle-pip`.

**See also.** `etaf-media-watch-toggle-pip`, `:on-pip-open`, `:on-pip-close`.

#### Property: :on-seek

Scrub-commit callback of `etaf-media-watch-hud`.

**Arguments.** Nil or a function of one argument `(PERCENT)`; optional.

**Semantics.** Invoked when the user clicks or commits a drag on the HUD progress bar, receiving the target percentage in `0..100`. When omitted and `:watch` is given, defaults to seeking `:watch` proportionally to live duration.

**See also.** `etaf-media-watch-hud`, `etaf-media-watch-seek`.

#### Property: :on-toggle

Toggle callback of `etaf-media-watch-hud`, `etaf-media-watch-stage` and `etaf-ui-reactions`.

**Arguments.** Nil or a function; optional on watch views (zero arguments), required on `etaf-ui-reactions` (one argument, the reaction key).

**Semantics.** Toggles play/pause when clicking the HUD play button or video stage (defaulting to `etaf-media-watch-play-pause` when `:watch` is supplied), or reports a toggled reaction chip key in `etaf-ui-reactions`.

**See also.** `etaf-media-watch-hud`, `etaf-media-watch-stage`, `etaf-ui-reactions`.

#### Property: :on-toggle-audio

Audio mute toggle callback of `etaf-media-watch-hud`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** Invoked when the user activates the HUD mute chip. Defaults to `etaf-media-watch-toggle-mute` when `:watch` is supplied.

**See also.** `etaf-media-watch-hud`, `etaf-media-watch-toggle-mute`, `:on-vol-delta`.

#### Property: :on-vol-delta

Relative volume adjustment callback of `etaf-media-watch-hud`.

**Arguments.** Nil or a function of one argument `(DELTA)`; optional.

**Semantics.** Invoked when the user activates the HUD volume minus or plus buttons, receiving `-VOLUME-STEP` or `+VOLUME-STEP`. Defaults to relative `etaf-media-watch-set-volume` when `:watch` is supplied.

**See also.** `etaf-media-watch-hud`, `etaf-media-watch-set-volume`, `:on-toggle-audio`.

#### Property: :on-cycle-speed

Playback rate cycling callback of `etaf-media-watch-hud`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** Invoked when the user activates the HUD playback speed pill. Defaults to cycling WATCH's speed ladder via `etaf-media-watch-set-speed` when `:watch` is supplied.

**See also.** `etaf-media-watch-hud`, `etaf-media-watch-set-speed`.

#### Property: :on-prev

Previous-item transport callback of `etaf-media-watch-hud`, `etaf-media-watch-keys` and `etaf-media-pip-standard-keys`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** Invoked when switching to the previous playlist or queue item from the watch HUD, `P`/`<` in `etaf-media-watch-keys`, or `[` in `etaf-media-pip-standard-keys`.

**See also.** `etaf-media-watch-hud`, `etaf-media-watch-keys`, `etaf-media-pip-standard-keys`, `:on-next`.

## Media image cache

<!-- index: etaf-media-image-cache-create; etaf-media-image-cache-get; thumbnail cache -->

Media feeds and video browsers load remote cover art and thumbnails asynchronously while bounding memory and disk usage. The `etaf-media-image-cache-*` interface pairs SHA-1 disk files with coalesced detached `curl` downloads, a 60-second negative retry cooldown, modification-time disk pruning, and an LRU in-memory Emacs image descriptor cache backed by `etaf-list-cache-create`.

#### Function: etaf-media-image-cache-create (&rest options)

Create a bounded asynchronous HTTP and LRU memory/disk image cache from keyword OPTIONS.

**Arguments.** OPTIONS requires nonempty string `:cache-dir` and accepts `:max-memory-entries` (positive integer, default 256), `:max-disk-files` (positive integer, default 512), `:headers-fn` (zero- or one-argument callback returning HTTP headers), `:proxy-fn` (zero- or one-argument callback returning a proxy URL or nil), `:config-ttl` (nonnegative seconds memoizing zero-argument header/proxy callbacks, default 30.0), `:curl-program` (default `"curl"`), `:timeout` (positive seconds per download, default 15) and `:default-ext` (fallback extension, default `"jpg"`).

**Returns.** An image cache handle.

**Errors.** `user-error` when `:cache-dir` is missing or empty, or when numeric bounds are out of range.

#### Function: etaf-media-image-cache-get (cache url &optional on-ready)

Return the cached local file path for URL in CACHE immediately when present on disk, or start an asynchronous download.

**Arguments.** CACHE is an image cache handle; URL is a remote image URL string; optional ON-READY is a one-argument callback `(PATH)` invoked once the download completes.

**Semantics.** On a disk hit, updates the file modification time and LRU position and returns the path immediately. On a miss outside the 60-second negative failure window, coalesces concurrent requests for URL onto one detached `curl` process, renames the completed temporary file atomically, prunes excess disk files, and invokes queued ON-READY callbacks.

**Returns.** Local file path string on an immediate hit, or nil while downloading or suppressed.

#### Function: etaf-media-image-cache-file (cache url)

Return the deterministic SHA-1 local file path under CACHE for URL without performing disk or network I/O.

**Returns.** Expanded file path string, or nil when URL is empty.

#### Function: etaf-media-image-cache-image (cache url &rest image-props)

Return a bounded LRU-cached Emacs image descriptor for downloaded URL with IMAGE-PROPS, or nil when not yet on disk.

**Semantics.** Forwards IMAGE-PROPS (such as `:max-width` and `:max-height`) to `create-image` and caches the resulting descriptor under `(URL IMAGE-PROPS)`.

**Returns.** An Emacs image descriptor or nil.

#### Function: etaf-media-image-cache-prune (cache)

Delete the oldest cached files on disk in CACHE beyond `:max-disk-files` and evict matching descriptors from memory.

**Returns.** The number of deleted files.

#### Function: etaf-media-image-cache-clear (cache &optional delete-disk)

Clear CACHE's in-memory descriptors, negative failure entries and cached header/proxy values, also deleting cached disk files when DELETE-DISK is non-nil.

**Returns.** `t`.

## Playback history and preference store

<!-- index: etaf-media-history-open; etaf-media-history-save-position; playback history -->

Media applications share per-item resume positions, recent watch lists and JSON-encoded user preferences through `etaf-media-history-*`. Stores persist via `etaf-db-open` when native SQLite is available and degrade transparently to in-memory hash tables when DB-PATH is nil, `:memory` or SQLite is unavailable.

#### Function: etaf-media-history-open (db-path &rest options)

Open a playback progress and preference store at DB-PATH.

**Arguments.** DB-PATH is a SQLite file path, `":memory:"`, `:memory` or nil. OPTIONS accepts `:namespace` (string or symbol isolating records within a shared database, default `"default"`) and `:max-entries` (positive integer cap per namespace, default 1000).

**Returns.** A media history store handle.

#### Function: etaf-media-history-close (store)

Close media history STORE idempotently, closing the underlying SQLite connection once no other open store shares its path.

**Returns.** `t` on first close, nil when already closed.

#### Function: etaf-media-history-save-position (store item-id position &optional duration metadata)

Upsert playback POSITION (seconds), optional DURATION and JSON-serializable METADATA for ITEM-ID in STORE, pruning oldest entries beyond `:max-entries`.

**Returns.** The saved progress plist `(:item-id :position :duration :updated-at :metadata)`.

#### Function: etaf-media-history-get-position (store item-id)

Return the saved progress plist `(:item-id :position :duration :updated-at :metadata)` for ITEM-ID in STORE, or nil when absent.

**Returns.** Progress plist or nil.

#### Function: etaf-media-history-recent (store &optional limit)

Return recent item progress plists from STORE ordered from most recently updated to oldest, capped at optional nonnegative integer LIMIT (default `:max-entries`).

**Returns.** A list of progress plists.

#### Function: etaf-media-history-remove (store item-id)

Remove ITEM-ID from STORE's playback progress table.

**Returns.** Non-nil when an entry was removed, nil otherwise.

#### Function: etaf-media-history-put-pref (store key value)

Persist JSON-encoded preference VALUE under string or symbol KEY in STORE's namespace and return VALUE.

**Returns.** VALUE.

#### Function: etaf-media-history-get-pref (store key &optional default)

Read preference KEY from STORE's namespace, returning DEFAULT when unset.

**Returns.** Decoded Lisp value or DEFAULT.

## Background headless audio

<!-- index: etaf-media-bg-audio-start; etaf-media-bg-audio-stop; background audio -->

Audio players and background listening modes run detached headless audio streams without a video canvas via `etaf-media-bg-audio-*`, preferring `mpv --no-video` and falling back to `ffplay -nodisp -autoexit`.

#### Function: etaf-media-bg-audio-start (&rest spec)

Start a detached headless audio-only subprocess from keyword SPEC and return its handle.

**Arguments.** SPEC supplies `:audio-url`, `:file` or `:url` (required) and optional `:headers`, `:proxy`, `:start-seconds`, `:volume`, `:speed` and `:on-exit` (called with zero arguments or the process result plist on natural completion).

**Returns.** An opaque background audio handle.

**Errors.** `user-error` when no media source is supplied or neither `mpv` nor `ffplay` is installed.

#### Function: etaf-media-bg-audio-stop (handle)

Stop background audio subprocess HANDLE idempotently without running `:on-exit`.

**Returns.** Non-nil when a live job was cancelled, nil otherwise.

#### Function: etaf-media-bg-audio-live-p (handle)

Return non-nil while background audio subprocess HANDLE is actively running.

**Returns.** `t` while live, nil otherwise.

## Errors and recovery

<!-- index: video failures; optional dependency degradation -->

Video playback can fail in four places: reading the source, validating the Component call, addressing a handle, and running an external program. None of them is an error condition of its own; the framework reports them as `user-error` or `etaf-component-call-error`, and a decoder failure is reported in the message buffer rather than signaled.

| Failure | What happens |
| --- | --- |
| A Component prop is outside its contract | `etaf-component-call-error` at the call, naming the property and the expected value; nothing is mounted |
| SRC is unsupported, unreadable, its URL scheme is not HTTP(S), or `:audio-url`, `:proxy` or `:headers` is malformed | `user-error` before any decoder starts |
| A handle names no mounted video or is not a symbol | `user-error` from every control function |
| The same handle is mounted twice | `user-error`; the second video does not mount |
| ffmpeg is missing or cannot start | `user-error` before any process exists; nothing plays |
| ffprobe is missing | `etaf-video-source-info` returns the documented default metadata |
| ffplay is missing | The video plays silently; no error is signaled |
| A frame arrives while the previous one is unclaimed | The previous frame is dropped and counted in `:dropped` |
| A canvas update fails while playing | The session is destroyed, the failure is written to `*Messages*`, and the last picture stays |
| The video is unmounted while playing | Producer, audio sidecar, handle registration and the frame cache are released |
