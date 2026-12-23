# Media and Reactions

Three components cover media and lightweight interaction: an inline media card for documents and feeds, a modal viewer for images, animated GIF/WebP, videos or audio files, and a row of reaction chips with an optional emoji picker. The media viewer (`etaf-media-viewer`, `etaf-media-open`) and inline media card (`etaf-media-card`) live in `etaf-media` (layered directly above `etaf` with self-contained headless controls and optional `:controls` overrides), while `etaf-ui-reactions` lives in `etaf-ui`. All three are controlled — the caller owns open flags, sources or reaction items — and compose surfaces the earlier chapters already define. [Native Video](native-video.md) defines the media probing, animation and video sessions the card and viewer drive, [Overlays](ui-overlays.md) the modal surface and dismissal rules, and [UI Overview](ui-overview.md) the shared contract.

## The media viewer

<!-- index: etaf-media-use-posframe; etaf-media-viewer-theme; etaf-media-open-video-function; etaf-media-viewer; posframe viewer; image zoom; transport bar; keyboard playback -->

#### Variable: etaf-media-use-posframe

When non-nil (default `t`), `etaf-media-viewer` and `etaf-media-open` present media inside a centered child-frame portal on graphical displays whenever a `child-frame` Portal host is registered via `etaf-portal-register-host` (such as by `etaf`'s floating-panel subsystem). Text terminals and headless sessions always fall back automatically to an in-buffer overlay or dedicated buffer.

#### Variable: etaf-media-viewer-theme

Color mode for `etaf-media-viewer` and `etaf-media-open` (default `auto`). `auto` follows the host application's active ETAF Theme (or the Emacs default face when opened standalone), deriving matching light or dark surfaces, borders and controls; `dark` always uses the dark theater palette; `light` always uses the light gallery palette. Pressing `t` or clicking the header toggle switches between light and darkroom contrast for the current session.

#### Variable: etaf-media-open-video-function

Optional function `(SOURCE)` opening a video in an external ETAF player, default nil.

**Semantics.** SOURCE is a local path, URL, or source plist (carrying optional `:start` seconds). Video player applications register their entry point here so `etaf-media-viewer`, `etaf-media-open` and document viewers can hand off playback through a header button without depending upward on an application package.

**See also.** `etaf-media-viewer`, `etaf-media-open`.

#### Component: etaf-media-viewer (&key open kind src source-size title subtitle caption duration on-close on-previous on-next on-ended on-open-player autoplay loop audio volume start-position controls)

Show one image, animation, video or audio file in a controlled floating viewer over the application.

**Arguments.** OPEN is a value, ref or computed. KIND is `image` (default), `animation`, `video` or `audio`. SRC is an `image` Host source — a file or image descriptor, including the SVG descriptors the icon helpers build — a GIF/WebP file for `animation`, an `etaf-video` source (local file or HTTP(S) URL) for `video`, or an audio file played through ffplay for `audio`. SOURCE-SIZE is the media's pixel `(WIDTH . HEIGHT)`; without it the viewer reads the image or probes local videos once (never blocking on remote HTTP(S) URLs). TITLE, SUBTITLE and CAPTION are optional strings: the header shows the first two, and the image, animation and audio stages show the caption. DURATION (seconds) gives an audio file its total time. START-POSITION (optional non-negative seconds) resumes video or audio playback seamlessly at that offset when opened. AUTOPLAY defaults to t. LOOP controls seamless looping for `animation` (default t) and `video` (default nil). AUDIO defaults to `:default` (following `etaf-video-audio`), and VOLUME defaults to nil (`etaf-video-audio-volume`, 0 to 100). CONTROLS is an optional plist of custom renderer hooks (`:icon`, `:toggle-icon`, `:scrubber`) overriding `etaf-media`'s self-contained headless controls. ON-CLOSE is required; ON-PREVIOUS, ON-NEXT, ON-ENDED and ON-OPEN-PLAYER `(src pos)` are optional callbacks.

**Semantics.** When `etaf-media-use-posframe` is non-nil on a graphical display and a `child-frame` Portal host is registered via `etaf-portal-register-host` (for example by `etaf`'s floating-panel subsystem), the viewer projects into a centered child frame styled from `etaf-media-viewer-theme` (default `auto`, matching the active ETAF Theme with a crisp theme-derived border) so parent scrolling and reading state stay intact; otherwise it renders a full-viewport in-buffer overlay with the same resolved palette. Pressing `t` (or the header theme toggle) flips between light and darkroom backgrounds without changing the global option. Images support interactive zoom (`+` / `=` zoom in, `-` zoom out, `0` fit to stage, `1` 100% natural size) with header zoom buttons; animations provide play/pause (`SPC`), frame stepping (`,` / `.`), playback speed (`s`), a single-row frame progress track and frame counter; videos and audio start when AUTOPLAY and provide a scrubbable transport bar, volume (`[`/`]`), mute (`m`), speed (`.`) and an optional header handoff icon (`ON-OPEN-PLAYER`) to open the full studio player. With ON-PREVIOUS or ON-NEXT the viewer adds side arrows, `p`/`n` and two-finger swipes for gallery browsing; arrows browse images and animations or seek ten seconds on videos. Only Escape, `q`, or the close button requests ON-CLOSE (clicking the preview media, panel canvas, or outside the child frame does not close the viewer).

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when KIND is not one of the four, DURATION or START-POSITION is invalid, VOLUME is neither nil nor in 0..100, ON-CLOSE is not a function, ON-PREVIOUS, ON-NEXT, ON-ENDED or ON-OPEN-PLAYER is neither a function nor nil, SOURCE-SIZE is neither nil nor a positive pixel pair, or TITLE, SUBTITLE or CAPTION is neither a string nor nil.

**Example.**

```elisp
(etaf-media-viewer :open viewer :kind 'image :src "photo.png"
                   :title "photo.png" :source-size '(640 . 480)
                   :on-close (lambda () (setf viewer nil)))
```

**See also.** `etaf-media-open`, `etaf-media-card`, `etaf-video`, `etaf-animated-image`, `etaf-ui-popover`.

#### Property: :on-previous

Gallery step-back callback of `etaf-media-viewer`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** When supplied, `etaf-media-viewer` shows a previous-item navigation arrow and routes `p`, `←` (on images and animations) and right swipes to it so the caller can switch to the preceding media item.

**See also.** `etaf-media-viewer`, `:on-next`.

#### Property: :on-next

Gallery step-forward callback of `etaf-media-viewer`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** When supplied, `etaf-media-viewer` shows a next-item navigation arrow and routes `n`, `→` (on images and animations) and left swipes to it so the caller can advance to the following media item.

**See also.** `etaf-media-viewer`, `:on-previous`.

#### Property: :on-open-player

External video player handoff callback of `etaf-media-viewer`.

**Arguments.** Nil or a function of two arguments `(SRC POSITION)`; optional.

**Semantics.** When supplied on a video item, `etaf-media-viewer` adds a header handoff icon button that invokes the callback with the current video source and playback timestamp in seconds so an external ETAF player (such as one registered in `etaf-media-open-video-function`) can resume playback seamlessly.

**See also.** `etaf-media-viewer`, `etaf-media-open-video-function`.

#### Function: etaf-media-open (path &optional gallery)

Open local media PATH (a file or directory) directly in the universal floating media browser from any Emacs buffer or Dired.

**Arguments.** PATH is a local media file or directory path. Optional GALLERY overrides sibling discovery with an explicit list of file paths or media descriptor plists.

**Semantics.** Opening a single file discovers sibling images, GIFs, videos and audio in the same directory so `←` / `→` browse the folder immediately; opening a directory starts at its first supported media file. Uses a centered child-frame portal on graphical frames when `etaf-media-use-posframe` is non-nil and a `child-frame` Portal host is registered via `etaf-portal-register-host` (such as by `etaf`'s floating-panel subsystem), or a dedicated `*ETAF Media*` buffer otherwise. When `etaf-media-open-video-function` is set, videos include a one-click header button to hand off playback to the registered external player.

**Returns.** The floating portal handle, or the `*ETAF Media*` buffer.

**See also.** `etaf-media-viewer`, `etaf-media-use-posframe`, `etaf-media-open-video-function`.

## Inline media cards

<!-- index: etaf-media-card-frame-padding; etaf-media-card-audio-padding; etaf-media-card; inline media; hover player; GIF card; video card -->

#### Variable: etaf-media-card-frame-padding

Default symmetrical pixel gap (default `2`) between the 1px native frame border and framed visual media inside `etaf-media-card`. Gaps up to `font-descent - 1` (0..2px on a 16px line) use zero-raise image `:inset` with zero extra vertical rows so block spacing stays strictly one line; larger gaps automatically use Ebox native `(px N)` four-side padding. Per-instance `:frame-padding` overrides this default.

#### Variable: etaf-media-card-audio-padding

Default Ebox `:padding` spec (default `'((px 8) (ch 2))`) for inline audio cards rendered by `etaf-media-card`. Inner card column width derives from its horizontal padding automatically.

#### Component: etaf-media-card (&key src kind alt caption poster max-columns max-rows width height source-size duration exists playable autoplay loop muted playing handle compact bordered frame-padding on-press on-toggle-play on-open-viewer on-open-viewer-at on-open-external controls)

Render a modern inline media player or frame for a static image, animated GIF/WebP, local or remote video, inline audio clip or missing placeholder with hover-revealed icon controls.

**Arguments.** SRC is a local path, `file://` URI, HTTP(S) URL or image descriptor. KIND is `auto` (default, classified lazily via `etaf-media-probe`), `image`, `animation`, `video` or `audio`. ALT and CAPTION provide descriptive text; POSTER supplies an optional local poster image path for videos (when omitted for local videos on graphical frames, a cached first-frame JPEG is extracted via `ffmpeg`). MAX-COLUMNS (default 88) and MAX-ROWS (default 34) bound the canvas; WIDTH and HEIGHT pass optional declared CSS pixel bounds; SOURCE-SIZE and DURATION supply pre-probed metadata. EXISTS and PLAYABLE override probing when already known (default `:auto`). AUTOPLAY, LOOP and MUTED configure animation/video playback. PLAYING optionally controls active playback state (value or ref, enabling single-active-video coordination across a document), and HANDLE binds an explicit player handle symbol. COMPACT omits redundant captions on small inline icons; BORDERED (default `t`) draws a constant 1px hairline on graphical frames; FRAME-PADDING overrides `etaf-media-card-frame-padding` (nil or a non-negative integer pixel gap). ON-OPEN-VIEWER and ON-OPEN-VIEWER-AT `(seconds)` open the floating viewer (carrying live playback position when expanding a playing video or audio clip); ON-TOGGLE-PLAY toggles controlled inline playback; ON-OPEN-EXTERNAL runs when inline decoding is unavailable. CONTROLS is an optional plist of custom renderer hooks (`:icon`, `:toggle-icon`, `:scrubber`) overriding `etaf-media`'s self-contained headless controls.

**Semantics.** Hovering or focusing any card reveals clean SVG icon controls inside a constant 1-row dock without layout jitter or occluding hardware GPU video layers. Static images and animations open the floating viewer on click or `RET` (`SPC` or the hover pause icon toggles animations); videos display a centered frosted play badge and duration pill on their poster, play or pause inline on click or `SPC` with a scrubbable transport bar (collapsing to a hairline progress track while playing unhovered), and pop out to the floating viewer via the expand icon, `RET` or `f`. Audio clips render a compact inline pill player with live `libmpv` or `ffplay` playback, scrubbable timeline, clock and mute toggle. Because `etaf-media-card` lives in `etaf-media` directly atop `etaf` without depending on `etaf-ui`, it drives `etaf-video`, `etaf-animated-image` and `etaf-media-probe` directly while keeping `etaf-ui` free of media engines.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when KIND is not `auto`, `image`, `animation`, `video` or `audio`, MAX-COLUMNS or MAX-ROWS is not a positive integer, WIDTH, HEIGHT, DURATION or FRAME-PADDING is invalid, SOURCE-SIZE is not nil or a positive pixel pair, HANDLE is not nil or a symbol, or any callback is neither nil nor a function.

**See also.** `etaf-media-viewer`, `etaf-media-open`, `etaf-media-probe`, `etaf-animated-image`, `etaf-video`.

#### Property: :on-toggle-play

Controlled inline playback toggle callback of `etaf-media-card`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** Invoked when the user clicks a video or animation poster or presses `SPC` while `etaf-media-card` is driven in controlled `:playing` mode, allowing the caller to coordinate single-active-video playback across a document.

**See also.** `etaf-media-card`, `:on-open-viewer-at`.

#### Property: :on-open-viewer

Floating viewer expansion callback of `etaf-media-card`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** Invoked when the user opens an image, animation, video or audio card in the floating viewer (click or `RET` on images and animations, or expand icon, `RET` or `f` on videos when `:on-open-viewer-at` is absent).

**See also.** `etaf-media-card`, `etaf-media-viewer`, `:on-open-viewer-at`.

#### Property: :on-open-viewer-at

Timestamp-preserving floating viewer handoff callback of `etaf-media-card`.

**Arguments.** Nil or a function of one argument `(SECONDS)`; optional.

**Semantics.** Invoked when expanding an inline video or audio card into the floating viewer, passing the live playback offset in seconds so `etaf-media-viewer` resumes from the same position via `:start-position`.

**See also.** `etaf-media-card`, `etaf-media-viewer`, `:on-open-viewer`.

#### Property: :on-open-external

External fallback open callback of `etaf-media-card`.

**Arguments.** Nil or a zero-argument function; optional.

**Semantics.** Invoked from the fallback action button when inline decoding is unavailable or the caller offers direct external opening of the media source.

**See also.** `etaf-media-card`, `etaf-media-open-video-function`.

## Reactions

<!-- index: etaf-ui-reactions; reaction chip; emoji picker; chosen state -->

#### Component: etaf-ui-reactions (&key items on-toggle choices add-label)

Render one row of controlled reaction chips, for example under a chat message.

**Arguments.** ITEMS — a value or ref — are plists with a unique non-nil scalar `:key` (a symbol, integer or string, the identities ETAF View keys accept), a nonempty string `:label` (usually an emoji), an optional natural `:count` shown after the label, and a boolean `:chosen`. ON-TOGGLE receives the key of the pressed chip. CHOICES, an alist of `(KEY . LABEL)`, adds a trailing smile chip named ADD-LABEL (default `"Add reaction"`) that opens a popover of the choices.

**Semantics.** A chosen chip paints the accent foreground on the accent-soft tint and carries a `chosen` class and an accessible `(chosen)` suffix; chosen and unchosen chips share padding and weight, so toggling never moves a neighbour, and only a count gaining a digit widens its chip. The picker lays the choices out six per row in four-column cells with a blank row between rows, so even wide emoji sit centered in an even grid; picking one closes the popover and calls ON-TOGGLE with that key. The row does not wrap, so keep ITEMS short enough for its container.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is not a list of reaction plists with unique scalar keys, nonempty labels and natural counts; CHOICES is not an alist of unique keys and nonempty string labels; ON-TOGGLE is not a function; or ADD-LABEL is not a nonempty string.

**Example.**

```elisp
(etaf-ui-reactions :items '((:key heart :label "❤" :count 3 :chosen t)
                         (:key laugh :label "😂"))
                :choices '((heart . "❤") (laugh . "😂") (party . "🎉"))
                :on-toggle #'toggle-reaction)
```

**See also.** `etaf-ui-popover`, `etaf-ui-icon`.

## Errors and recovery

- `error→ etaf-component-call-error` reports every rejected prop through `etaf-check-prop`, naming the component, property, received value and expectation, including a bad media kind, a negative duration and a malformed reaction or choice list.
- The viewer owns no media state: it never decides when to close, and explicit dismissal paths — Escape, `q`, and the close control — request ON-CLOSE while stray clicks on the preview or outside leave it open. A missing decoder or audio program degrades to the image host's placeholder or silence rather than failing the mount.
- Reactions are pure presentation of the caller's items: a press reports a key, and the row re-renders only when the caller's ITEMS change, so an ignored toggle leaves the chips as they were.
- Neither component keeps focus or playback state across a rejected publication: the previous committed media frame or chip row stays visible.

**See also.** [UI Overview](ui-overview.md#errors-and-recovery), [Overlays](ui-overlays.md).

```elisp :run
(etaf-view
 (column :item-gap '(lh 1)
   (etaf-ui-reactions :items '((:key heart :label "❤" :count 3 :chosen t)
                            (:key laugh :label "😂"))
                   :on-toggle #'ignore)))
```
