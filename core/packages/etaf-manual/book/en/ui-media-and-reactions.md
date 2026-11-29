# Media and Reactions

Three components cover media and lightweight interaction: an inline media card for documents and feeds, a modal viewer for images, animated GIF/WebP, videos or audio files, and a row of reaction chips with an optional emoji picker. All three are controlled — the caller owns open flags, sources or reaction items — and compose surfaces the earlier chapters already define. [Native Video](native-video.md) defines the media probing, animation and video sessions the card and viewer drive, [Overlays](ui-overlays.md) the modal surface and dismissal rules, and [UI Overview](ui-overview.md) the shared contract.

## The media viewer

<!-- index: etaf-ui-media-use-posframe; etaf-ui-media-viewer-theme; etaf-media-viewer; posframe viewer; image zoom; transport bar; keyboard playback -->

#### Variable: etaf-ui-media-use-posframe

When non-nil (default `t`), `etaf-media-viewer` and `etaf-media-open` present media inside a centered `etaf-posframe` child frame on graphical displays whenever `etaf-posframe` is available. Text terminals and headless sessions always fall back automatically to an in-buffer overlay or dedicated buffer.

#### Variable: etaf-ui-media-viewer-theme

Color mode for `etaf-media-viewer` and `etaf-media-open` (default `auto`). `auto` follows the host application's active ETAF Theme (or the Emacs default face when opened standalone), deriving matching light or dark surfaces, borders and controls; `dark` always uses the dark theater palette; `light` always uses the light gallery palette. Pressing `t` or clicking the header toggle switches between light and darkroom contrast for the current session.

#### Component: etaf-media-viewer (&key open kind src source-size title subtitle caption duration on-close on-previous on-next on-ended on-open-player autoplay loop audio volume start-position)

Show one image, animation, video or audio file in a controlled floating viewer over the application.

**Arguments.** OPEN is a value, ref or computed. KIND is `image` (default), `animation`, `video` or `audio`. SRC is an `image` Host source — a file or image descriptor, including the SVG descriptors the icon helpers build — a GIF/WebP file for `animation`, an `etaf-video` source (local file or HTTP(S) URL) for `video`, or an audio file played through ffplay for `audio`. SOURCE-SIZE is the media's pixel `(WIDTH . HEIGHT)`; without it the viewer reads the image or probes local videos once (never blocking on remote HTTP(S) URLs). TITLE, SUBTITLE and CAPTION are optional strings: the header shows the first two, and the image, animation and audio stages show the caption. DURATION (seconds) gives an audio file its total time. START-POSITION (optional non-negative seconds) resumes video or audio playback seamlessly at that offset when opened. AUTOPLAY defaults to t. LOOP controls seamless looping for `animation` (default t) and `video` (default nil). AUDIO defaults to `:default` (following `etaf-video-audio`), and VOLUME defaults to nil (`etaf-video-audio-volume`, 0 to 100). ON-CLOSE is required; ON-PREVIOUS, ON-NEXT, ON-ENDED and ON-OPEN-PLAYER `(src pos)` are optional callbacks.

**Semantics.** When `etaf-ui-media-use-posframe` is non-nil on a graphical display and `etaf-posframe` is installed, the viewer projects into a centered child frame styled from `etaf-ui-media-viewer-theme` (default `auto`, matching the active ETAF Theme with a crisp theme-derived border) so parent scrolling and reading state stay intact; otherwise it renders a full-viewport in-buffer overlay with the same resolved palette. Pressing `t` (or the header theme toggle) flips between light and darkroom backgrounds without changing the global option. Images support interactive zoom (`+` / `=` zoom in, `-` zoom out, `0` fit to stage, `1` 100% natural size) with header zoom buttons; animations provide play/pause (`SPC`), frame stepping (`,` / `.`), playback speed (`s`), a single-row frame progress track and frame counter; videos and audio start when AUTOPLAY and provide a scrubbable transport bar, volume (`[`/`]`), mute (`m`), speed (`.`) and an optional header handoff icon (`ON-OPEN-PLAYER`) to open the full studio player. With ON-PREVIOUS or ON-NEXT the viewer adds side arrows, `p`/`n` and two-finger swipes for gallery browsing; arrows browse images and animations or seek ten seconds on videos. Only Escape, `q`, or the close button requests ON-CLOSE (clicking the preview media, panel canvas, or outside the child frame does not close the viewer).

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when KIND is not one of the four, DURATION or START-POSITION is invalid, VOLUME is neither nil nor in 0..100, ON-CLOSE is not a function, ON-PREVIOUS, ON-NEXT, ON-ENDED or ON-OPEN-PLAYER is neither a function nor nil, SOURCE-SIZE is neither nil nor a positive pixel pair, or TITLE, SUBTITLE or CAPTION is neither a string nor nil.

**Example.**

```elisp
(etaf-media-viewer :open viewer :kind 'image :src "photo.png"
                   :title "photo.png" :source-size '(640 . 480)
                   :on-close (lambda () (setf viewer nil)))
```

**See also.** `etaf-media-open`, `etaf-media-card`, `etaf-video`, `etaf-animated-image`, `etaf-popover`.

#### Function: etaf-media-open (path &optional gallery)

Open local media PATH (a file or directory) directly in the universal floating media browser from any Emacs buffer or Dired.

**Arguments.** PATH is a local media file or directory path. Optional GALLERY overrides sibling discovery with an explicit list of file paths or media descriptor plists.

**Semantics.** Opening a single file discovers sibling images, GIFs, videos and audio in the same directory so `←` / `→` browse the folder immediately; opening a directory starts at its first supported media file. Uses a centered `etaf-posframe` window on graphical frames when `etaf-ui-media-use-posframe` is non-nil and `etaf-posframe` is installed, or a dedicated `*ETAF Media*` buffer otherwise. When a standalone ETAF video player application is installed, videos include a one-click header button to hand off playback to it.

**Returns.** The floating posframe panel handle, or the `*ETAF Media*` buffer.

**See also.** `etaf-media-viewer`, `etaf-ui-media-use-posframe`.

## Inline media cards

<!-- index: etaf-ui-media-card-frame-padding; etaf-ui-media-card-audio-padding; etaf-media-card; inline media; hover player; GIF card; video card -->

#### Variable: etaf-ui-media-card-frame-padding

Default symmetrical pixel gap (default `2`) between the 1px native frame border and framed visual media inside `etaf-media-card`. Gaps up to `font-descent - 1` (0..2px on a 16px line) use zero-raise image `:inset` with zero extra vertical rows so block spacing stays strictly one line; larger gaps automatically use Ebox native `(px N)` four-side padding. Per-instance `:frame-padding` overrides this default.

#### Variable: etaf-ui-media-card-audio-padding

Default Ebox `:padding` spec (default `'((px 8) (ch 2))`) for inline audio cards rendered by `etaf-media-card`. Inner card column width derives from its horizontal padding automatically.

#### Component: etaf-media-card (&key src kind alt caption poster max-columns max-rows width height source-size duration exists playable autoplay loop muted playing handle compact bordered frame-padding on-press on-toggle-play on-open-viewer on-open-viewer-at on-open-external)

Render a modern inline media player or frame for a static image, animated GIF/WebP, local or remote video, inline audio clip or missing placeholder with hover-revealed icon controls.

**Arguments.** SRC is a local path, `file://` URI, HTTP(S) URL or image descriptor. KIND is `auto` (default, classified lazily via `etaf-media-probe`), `image`, `animation`, `video` or `audio`. ALT and CAPTION provide descriptive text; POSTER supplies an optional local poster image path for videos (when omitted for local videos on graphical frames, a cached first-frame JPEG is extracted via `ffmpeg`). MAX-COLUMNS (default 88) and MAX-ROWS (default 34) bound the canvas; WIDTH and HEIGHT pass optional declared CSS pixel bounds; SOURCE-SIZE and DURATION supply pre-probed metadata. EXISTS and PLAYABLE override probing when already known (default `:auto`). AUTOPLAY, LOOP and MUTED configure animation/video playback. PLAYING optionally controls active playback state (value or ref, enabling single-active-video coordination across a document), and HANDLE binds an explicit player handle symbol. COMPACT omits redundant captions on small inline icons; BORDERED (default `t`) draws a constant 1px hairline on graphical frames; FRAME-PADDING overrides `etaf-ui-media-card-frame-padding` (nil or a non-negative integer pixel gap). ON-OPEN-VIEWER and ON-OPEN-VIEWER-AT `(seconds)` open the floating viewer (carrying live playback position when expanding a playing video or audio clip); ON-TOGGLE-PLAY toggles controlled inline playback; ON-OPEN-EXTERNAL runs when inline decoding is unavailable.

**Semantics.** Hovering or focusing any card reveals clean SVG icon controls inside a constant 1-row dock without layout jitter or occluding hardware GPU video layers. Static images and animations open the floating viewer on click or `RET` (`SPC` or the hover pause icon toggles animations); videos display a centered frosted play badge and duration pill on their poster, play or pause inline on click or `SPC` with a scrubbable transport bar (collapsing to a hairline progress track while playing unhovered), and pop out to the floating `posframe` viewer via the expand icon, `RET` or `f`. Audio clips render a compact inline pill player with live `ffplay` playback, scrubbable timeline, clock and mute toggle. Discovers `etaf-media` lazily through `etaf-video-driver` so `etaf-ui` needs no hard dependency on `etaf-media`.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when KIND is not `auto`, `image`, `animation`, `video` or `audio`, MAX-COLUMNS or MAX-ROWS is not a positive integer, WIDTH, HEIGHT, DURATION or FRAME-PADDING is invalid, SOURCE-SIZE is not nil or a positive pixel pair, HANDLE is not nil or a symbol, or any callback is neither nil nor a function.

**See also.** `etaf-media-viewer`, `etaf-media-open`, `etaf-media-probe`, `etaf-animated-image`, `etaf-video`.

## Reactions

<!-- index: etaf-reactions; reaction chip; emoji picker; chosen state -->

#### Component: etaf-reactions (&key items on-toggle choices add-label)

Render one row of controlled reaction chips, for example under a chat message.

**Arguments.** ITEMS — a value or ref — are plists with a unique non-nil scalar `:key` (a symbol, integer or string, the identities ETAF View keys accept), a nonempty string `:label` (usually an emoji), an optional natural `:count` shown after the label, and a boolean `:chosen`. ON-TOGGLE receives the key of the pressed chip. CHOICES, an alist of `(KEY . LABEL)`, adds a trailing smile chip named ADD-LABEL (default `"Add reaction"`) that opens a popover of the choices.

**Semantics.** A chosen chip paints the accent foreground on the accent-soft tint and carries a `chosen` class and an accessible `(chosen)` suffix; chosen and unchosen chips share padding and weight, so toggling never moves a neighbour, and only a count gaining a digit widens its chip. The picker lays the choices out six per row in four-column cells with a blank row between rows, so even wide emoji sit centered in an even grid; picking one closes the popover and calls ON-TOGGLE with that key. The row does not wrap, so keep ITEMS short enough for its container.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is not a list of reaction plists with unique scalar keys, nonempty labels and natural counts; CHOICES is not an alist of unique keys and nonempty string labels; ON-TOGGLE is not a function; or ADD-LABEL is not a nonempty string.

**Example.**

```elisp
(etaf-reactions :items '((:key heart :label "❤" :count 3 :chosen t)
                         (:key laugh :label "😂"))
                :choices '((heart . "❤") (laugh . "😂") (party . "🎉"))
                :on-toggle #'toggle-reaction)
```

**See also.** `etaf-popover`, `etaf-ui-icon`.

## Errors and recovery

- `error→ etaf-component-call-error` reports every rejected prop through `etaf-check-prop`, naming the component, property, received value and expectation, including a bad media kind, a negative duration and a malformed reaction or choice list.
- The viewer owns no media state: it never decides when to close, and explicit dismissal paths — Escape, `q`, and the close control — request ON-CLOSE while stray clicks on the preview or outside leave it open. A missing decoder or audio program degrades to the image host's placeholder or silence rather than failing the mount.
- Reactions are pure presentation of the caller's items: a press reports a key, and the row re-renders only when the caller's ITEMS change, so an ignored toggle leaves the chips as they were.
- Neither component keeps focus or playback state across a rejected publication: the previous committed media frame or chip row stays visible.

**See also.** [UI Overview](ui-overview.md#errors-and-recovery), [Overlays](ui-overlays.md).

```elisp :run
(etaf-view
 (column :item-gap '(lh 1)
   (etaf-reactions :items '((:key heart :label "❤" :count 3 :chosen t)
                            (:key laugh :label "😂"))
                   :on-toggle #'ignore)))
```
