# GPU Canvases and Charts

Pure-Elisp hardware-accelerated canvases and vector charts bridge ETAF layouts to the standalone `egfx` graphics engine (`(require 'egfx)`). Unlike static text or raster image cells, an `egfx` canvas attaches a native hardware-accelerated compositing layer onto a graphical Emacs frame, tracks its layout geometry across scrolling and window splits, punches real-time holes for floating child-frame panels (`etaf-posframe-*`), and degrades cleanly to terminal graphics or text fallbacks when GPU acceleration is unavailable. `etaf-canvas` lives in `etaf` and `etaf-ui-chart` lives in `etaf-ui`; both discover `egfx` softly at runtime, so applications stay runnable even without the optional native module. [Native Video](native-video.md) covers `etaf-media`'s hardware `gpu` video backend hosted on `egfx`, and [Floating Panels](posframe-panels.md) describes the child-frame panels that coordinate occlusion holes with live GPU canvases.

## The GPU canvas component

<!-- index: etaf-canvas; egfx; GPU canvas; pure-Elisp animation; occlusion hole-punching -->

`etaf-canvas` reserves a fixed `COLUMNS` by `ROWS` cell region in an ETAF layout and mounts a live pure-Elisp `egfx-canvas` anchored to that region. Applications draw with declarative pure-Elisp vector, image, and native platform text commands (`:draw`), animate at 60 FPS with `:on-frame` (dropping automatically to 0% idle CPU when nil), or build retained interactive scenes with `egfx-add` / `egfx-connect` / `egfx-animate` inside `:on-ready`. Reactive sources passed to `:draw`, `:on-frame`, or `:background` push incremental updates without rebuilding the surrounding ETAF View.

When a floating child-frame panel (`etaf-posframe-*`) intersects a mounted GPU canvas, the panel triggers `egfx-refresh` so the native layer punches exact hardware occlusion holes around the child frame while keeping the surrounding GPU canvas animating. In-buffer modals and scroll clipping automatically snapshot or crop the canvas, and unmounting the Component closes the canvas cleanly.

#### Component: etaf-canvas (&key columns rows background corner-radius opacity transparent z-index pan zoom key-mode draw on-frame fps on-ready on-click on-hover on-drag on-wheel on-key fallback-text backend id ref class)

Embed a pure-Elisp hardware-accelerated `egfx-canvas` inside an ETAF layout with partial-scroll clipping, modal occlusion snapshots, floating-panel hole-punching, and graceful text fallback.

**Arguments.** COLUMNS and ROWS are optional positive integers sizing the reserved canvas in character cells (defaulting to 60 and 18). BACKGROUND is a color string or reactive source (defaulting to the active Theme's `:ui-panel-bg`); CORNER-RADIUS rounds the canvas corners in logical pixels (default 0); OPACITY is a float in 0.0..1.0 (default 1.0); TRANSPARENT enables per-pixel alpha compositing (default nil); Z-INDEX sets stacking order among sibling GPU canvases (default 0). PAN and ZOOM enable built-in drag-to-pan and cursor-anchored wheel/pinch zoom (default nil). KEY-MODE defaults to `emacs` so Emacs keybindings always stay active; pass `raw` for real-time arcade games. DRAW accepts a declarative `egfx-draw` item list, a reactive source, or a `(width height)` builder function. ON-FRAME accepts a `(canvas elapsed dt)` callback (or reactive source) ticking at FPS (default 60) while visible and stopping automatically at 0% idle CPU when nil. ON-READY receives the mounted `egfx-canvas` handle once created. ON-CLICK, ON-HOVER, ON-DRAG, ON-WHEEL, and ON-KEY receive clean 1-argument event plists, and pointer capture is enabled automatically whenever any pointer callback or `:pan`/`:zoom` is active. FALLBACK-TEXT supplies optional placeholder text (string or reactive source) shown when `egfx` is absent or inactive. BACKEND optionally selects a presentation backend (`auto`, `gpu`, `mock`, or fallback; default `auto`). ID, REF, and CLASS attach standard Host identity and classes.

**Semantics.** On mount, the Component reserves a fixed-height canvas box whose pixel dimensions derive from `etaf-display-metrics` and attaches a live `egfx-canvas` when `egfx` is loaded and available. Reactive changes to DRAW, ON-FRAME, or BACKGROUND update the live canvas in place through `etaf-watch-effect` without recreating the native layer. When `egfx` is unavailable (for example in headless batch runs or text terminals without graphics support), the reserved box renders FALLBACK-TEXT cleanly while preserving layout geometry. Unmounting cancels reactive effects and closes the underlying `egfx-canvas`.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when COLUMNS or ROWS is not a positive integer, OPACITY is outside 0.0..1.0, CORNER-RADIUS is negative, Z-INDEX is not an integer, KEY-MODE is not `emacs` or `raw`, FPS is not a positive number, or any event/ready callback is neither nil nor a function.

**Example.** A pure-Elisp 60 FPS animated canvas embedded in an ETAF column.

```elisp
(etaf-canvas
 :columns 48 :rows 14
 :corner-radius 8
 :on-frame (lambda (cv elapsed _dt)
             (let* ((sz (or (egfx-canvas-size cv) '(380.0 . 220.0)))
                    (cx (* 0.5 (car sz)))
                    (cy (* 0.5 (cdr sz)))
                    (r (+ 24.0 (* 12.0 (sin (* elapsed 3.0))))))
               (egfx-draw cv `((:clear "#0f172a")
                               (:circle :at (,cx ,cy) :radius ,r :fill "#38bdf8")))))
 :fallback-text "[GPU canvas]")
```

**See also.** `etaf-ui-chart`, `etaf-video`, `etaf-display-metrics`.

## GPU-accelerated vector charts

<!-- index: etaf-ui-chart; vector chart; candlestick; area chart; hover crosshair; sparkline fallback -->

`etaf-ui-chart` builds theme-adaptive data visualizations directly on top of `etaf-canvas` using `egfx`'s hardware-accelerated 2D vector engine (`:box`, `:line`, `:polyline`, `:polygon`, `:circle`, linear/radial gradients, and native UTF-8/CJK text labels). Colors are resolved from the active ETAF Theme tokens unless overridden by `:palette`, so switching between light and dark themes updates charts automatically.

Four chart types are supported out of the box: `line`, `area` (filled gradient polygon with crisp stroke), `bar` (grouped rounded bars), and `candlestick` (OHLC bodies with wicks colored by positive/negative movement). When `:interactive` is enabled, hovering over the chart displays a GPU crosshair, highlights the nearest data point, and renders a value tooltip without re-rendering the Emacs buffer. When `egfx` is not loaded or running in a plain text terminal, `etaf-ui-chart` degrades automatically to a clean multi-series Unicode block sparkline summary.

#### Component: etaf-ui-chart (&key type series labels columns rows title show-grid show-axes interactive on-select background palette corner-radius id ref class)

Render a theme-adaptive GPU-accelerated vector chart (`line`, `area`, `bar`, or `candlestick`) with optional hover crosshair, click selection callback, and sparkline fallback.

**Arguments.** TYPE selects the chart kind: `line` (default), `area`, `bar`, or `candlestick`. SERIES is a numeric list, a list of series plists (`:name`, `:values`, optional `:color`), a list of OHLC plists/tuples for `candlestick` (`:open`, `:high`, `:low`, `:close` or 4-element numeric lists/vectors), or a reactive ref/computed yielding any of those forms. LABELS is an optional list (or reactive source) of X-axis category label strings. COLUMNS and ROWS size the chart canvas in character cells (default 60 and 16). TITLE is an optional heading string or reactive source. SHOW-GRID controls horizontal reference gridlines (enabled by default; pass `none` to hide); SHOW-AXES controls Y/X tick labels (enabled by default; pass `none` to hide); INTERACTIVE enables pointer hover crosshairs and tooltips (enabled by default; pass `none` to disable); ON-SELECT is an optional callback receiving `(:index :label :datum)` when a chart column is clicked. BACKGROUND overrides the chart canvas background (defaulting to Theme `:ui-panel-bg`); PALETTE supplies a list of `#RRGGBB` series color strings (defaulting to Theme-derived accent and status colors); CORNER-RADIUS rounds the chart canvas in logical pixels (default 6). ID, REF, and CLASS attach standard Host identity and classes.

**Semantics.** When `egfx` is available on a graphical frame, `etaf-ui-chart` mounts an `etaf-canvas` and translates the resolved SERIES, LABELS, and hover pointer coordinates into crisp antialiased GPU vector draw commands with native platform text labels. Pointer motion tracks the hovered column while keeping Emacs scrolling and keyboard navigation intact. When GPU presentation is unavailable, the fallback text displays the title, value bounds, and a compact Unicode sparkline for every series so dashboards remain legible in terminal Emacs and headless tests.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when TYPE is not `line`, `area`, `bar`, or `candlestick`, COLUMNS or ROWS is not a positive integer, CORNER-RADIUS is negative, or ON-SELECT is neither nil nor a function.

**Example.**

```elisp
(etaf-ui-chart :type 'area
            :title "Latency (ms)"
            :labels '("Mon" "Tue" "Wed" "Thu" "Fri")
            :series '((:name "p50" :values (12 15 11 14 10))
                      (:name "p99" :values (42 51 39 48 35)))
            :columns 52 :rows 12)
```

**See also.** `etaf-canvas`, `etaf-theme-token`.

## Exclusive GPU renderer and paint-target bridge

<!-- index: etaf-gpu-available-p; etaf-gpu-info; etaf-gpu-host-pixel-bounds; ebox-paint-node-info; ebox-node-at-pixel; paint-target -->

Any ETAF application can render its entire view tree directly onto an `egfx` hardware compositor surface by passing `:renderer 'gpu` (or `:renderer 'auto`) to `etaf-app-open` or `etaf-mount`; `etaf` registers the `gpu` and `gpu-mock` drivers through `etaf-register-renderer`. Ebox owns CSS cascade, flex/grid layout, scrolling, focus, and input editing, while skipping text buffer painting (`buffer-size` stays 0), measuring text with Emacs's active Latin and CJK font stack via the platform text engine (CoreText on macOS, runtime `dlopen` Pango/Cairo on Linux, DirectWrite/Direct2D on Windows), preserving the live GPU surface across modal and overlay root swaps, and pushing minimal scene deltas to `egfx`.

#### Function: etaf-gpu-available-p (&optional buffer-or-name)

Return non-nil when hardware GPU rendering via `egfx` is available for BUFFER-OR-NAME's frame.

#### Function: etaf-gpu-info (&optional buffer-or-name)

Return a diagnostic plist (`:active`, `:backend`, `:flush-count`, `:last-ops`, `:last-mode` as `'full`, `'incremental`, or `'reconcile`, `:surface-reuses`, `:scroll-y`, `:doc-height`, `:line-height`, `:font-size`, `:font-family`, `:stats`) for BUFFER-OR-NAME's active GPU renderer, or nil when rendering in text mode.

#### Function: etaf-gpu-host-pixel-bounds (runtime host-ref &optional pixel-width pixel-height)

Return frame-relative pixel bounds plist for HOST-REF in GPU RUNTIME, or nil.

**Arguments.** RUNTIME is a mounted Runtime. HOST-REF is a committed Host reference. Optional PIXEL-WIDTH and PIXEL-HEIGHT override the measured Host pixel dimensions.

**Semantics.** Returns a plist with `:frame`, `:window`, `:buffer`, `:x`, `:y`, `:w`, `:h`, `:clip` (`(LEFT TOP WIDTH HEIGHT)` of the displaying window's inside edges), and `:visible` (non-nil when the Host intersects the window clip) computed from `etaf-host-ref-geometry` and the active GPU renderer's scroll offset and line height. Returns nil when RUNTIME is unmounted, not actively using the exclusive GPU renderer, or has no visible live window.

**Returns.** A frame-relative pixel bounds plist, or nil.

**See also.** `etaf-gpu-info`, `etaf-host-ref-geometry`.

#### Function: ebox-paint-node-info (node &optional buffer-or-name)

Return a read-only paint snapshot plist of retained Ebox NODE (geometry, computed colors, borders, radius, opacity, effects, `:backdrop-filter`, focus/hover state, `:image-source`, child items/paragraphs with `:input-state`, and overlays) for external paint targets.

#### Function: ebox-node-at-pixel (buffer-or-name x y)

Return the deepest visible interactive or content Ebox node at pixel coordinates `(X . Y)` in BUFFER-OR-NAME without reading buffer text properties.

#### Function: ebox-pointer-set-hover (buffer-or-name node)

Update hover state, `:hover-style` restyling, `:hover-content`, and `:hover` callbacks for NODE in BUFFER-OR-NAME, returning the effective `:pointer` cursor symbol.

#### Function: ebox-pointer-activate (buffer-or-name x y &optional key)

Activate the interactive Ebox node at pixel coordinates `(X . Y)` in BUFFER-OR-NAME (optional KEY defaults to left click).

#### Function: ebox-pointer-wheel (buffer-or-name x y delta-lines)

Dispatch a vertical wheel scroll of DELTA-LINES at pixel coordinates `(X . Y)` to the innermost scrollable Ebox container in BUFFER-OR-NAME, returning the lines consumed.

#### Property: :on-flush

Paint-target callback `(lambda (buffer root report) ...)` invoked after each committed Ebox layout flush when a custom paint target is attached.

#### Property: :on-unmount

Paint-target teardown callback `(lambda (buffer) ...)` invoked when the Ebox mount unmounts or its buffer is killed.

#### Property: :on-click

Pointer click handler on `etaf-canvas` receiving an event plist with `:x`, `:y`, and `:button`.

#### Property: :on-wheel

Pointer wheel handler on `etaf-canvas` receiving an event plist with `:x`, `:y`, `:dx`, and `:dy`.

#### Property: :on-key

Keyboard event handler on `etaf-canvas` receiving an event plist when `:key-mode` is `raw`.

#### Property: :on-ready

Lifecycle callback on `etaf-canvas` invoked once with the mounted `egfx-canvas` handle after creation.

## Errors and recovery

- `error→ etaf-component-call-error` validates every prop of `etaf-canvas` and `etaf-ui-chart` before mounting, naming the rejected property and expected contract.
- Missing `egfx` or missing platform GPU acceleration never prevents an ETAF view from mounting: `etaf-canvas` renders `:fallback-text` and `etaf-ui-chart` renders a Unicode sparkline summary while preserving the exact cell box height.
- Unmounting a view or killing its buffer immediately closes the underlying `egfx-canvas`, cancels any active animations or frame callbacks, and leaves no orphan OS layers behind.

**See also.** [UI Overview](ui-overview.md#errors-and-recovery), [Native Video](native-video.md#errors-and-recovery).

```elisp :run
(etaf-view
 (column :item-gap '(lh 1)
   (etaf-ui-chart :type 'line
               :title "Throughput"
               :series '(12 24 19 35 42 38)
               :columns 40 :rows 8)))
```
