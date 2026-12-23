# Module Map

This part explains how the documented packages are implemented and how to extend them, using concepts and public interfaces. This chapter is its map: which source modules each package has, what each one is responsible for, and which direction its dependencies point. It defines no interfaces of its own — it names the files that implement the interfaces defined in the earlier parts.

## How a package is organized

<!-- index: entry file; module; load path; internal feature -->

Every package has one entry file in its repository root, named after the package: `ecss.el`, `etaf-text-metrics.el`, `ekp.el`, `ebox.el`, `etaf.el`, `etaf-anim.el`, `etaf-data.el`, `etaf-db.el`, `etaf-ui.el`, `etaf-shell.el`, `etaf-media.el`, `etaf-doc.el`, `etaf-gpu.el` and `etaf-posframe.el`. The entry adds the package's `lisp/` directory to `load-path`, loads the implementation modules in a fixed order, and owns the authoritative Commentary. A program adds the repository root to `load-path` and requires the entry; it never requires a file under `lisp/`. [Ecosystem and Layers](ecosystem-and-layers.md#public-interfaces) states the rule and its consequence: a feature and a symbol that the entry Commentary does not list are internal, even without a double hyphen.

The modules below `lisp/` are private implementation files. This chapter describes what they are responsible for, not what they contain: their symbols, data structures and internal functions are outside the manual, and the tables give no way to call them. A module name can change in any release, so nothing outside the package should depend on the division.

The tables read as follows. *Module* is the file path in the repository. *Responsibility* is the kind of work the module owns. *Depends on* lists the modules the file loads directly, limited to the documented packages; Emacs's own libraries and modules that are loaded indirectly are not repeated. Dependencies point downward: a module may load a lower layer or a module in its own layer that is closer to the bottom, never a higher one. Each package's `docs/architecture.md` explains the rationale of its division in more detail.

## The ECSS modules

<!-- index: ecss-selector-parse.el; ecss-selector.el; ecss-schema.el; ecss-stylesheet.el; ecss-computed.el; ecss-cascade.el; ecss-file.el -->

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/ecss-selector-parse.el` | CSS selector parser and validator | — |
| `lisp/ecss-selector.el` | Generic selector matcher, specificity, built-in subjects and host adapters | `lisp/ecss-selector-parse.el` |
| `lisp/ecss-schema.el` | Immutable property schema packages, composed schema sets and declaration expansion/merging | `lisp/ecss-selector-parse.el` |
| `lisp/ecss-stylesheet.el` | Mutable stylesheets, origin layers, mounted scopes and rule indexing | `lisp/ecss-selector.el`, `lisp/ecss-schema.el` |
| `lisp/ecss-computed.el` | Computed style storage, cascade winner ranking, provenance and public queries | `lisp/ecss-selector.el`, `lisp/ecss-schema.el` |
| `lisp/ecss-cascade.el` | Pure CSS cascade computation, custom properties, `var()` and value resolution | `lisp/ecss-selector.el`, `lisp/ecss-schema.el`, `lisp/ecss-stylesheet.el`, `lisp/ecss-computed.el` |
| `lisp/ecss-file.el` | Reading and validating inert `.ecss` rule files | `lisp/ecss-cascade.el` |

The selector parser is the bottom of the package and knows nothing about styles or rules. Selector matching and property schemas sit directly above it; stylesheets and computed-style storage sit above both; the cascade ties them together to compute styles; and the file reader turns static rule text into validated rules on top.

## The `etaf-text-metrics` modules

<!-- index: etaf-text-metrics-measure.el; etaf-text-metrics-unicode.el; etaf-text-metrics-watch.el -->

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/etaf-text-metrics-measure.el` | Buffer-context pixel width/size measurement, canonical display locals and usable window width | — |
| `lisp/etaf-text-metrics-unicode.el` | CJK ranges, fullwidth punctuation, kinsoku rules, grapheme clustering and zero-width attaching predicates | — |
| `lisp/etaf-text-metrics-watch.el` | Keyed debounced display-change watcher registry for window size, text scale, theme and font changes | — |

The three modules of `etaf-text-metrics` are independent of one another and carry no external package dependencies, providing the shared text-measurement and display-watching foundation below `ekp` and `ebox`.

## The Ebox modules

<!-- index: ebox-size.el; ebox-style-schema.el; ebox-style.el; ebox-measure.el; ebox-emoji.el; ebox-kitty.el; ebox-image.el; ebox-node.el; ebox-node-style.el; ebox-inline.el; ebox-damage.el; ebox-layout.el; ebox-relayout.el; ebox-flex.el; ebox-grid.el; ebox-paint-backdrop.el; ebox-paint.el; ebox-writer.el; ebox-buffer.el; ebox-query.el; ebox-viewport.el; ebox-scroll.el; ebox-focus.el; ebox-drag.el; ebox-pointer.el; ebox-input.el; ebox-mode.el; ebox-file.el -->

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/ebox-size.el` | Pure validation and resolution of `(unit number)` lengths and size functions | — |
| `lisp/ebox-style-schema.el` | Style property definitions, aliases, shorthand expanders and normalizer tables | `lisp/ebox-size.el` |
| `lisp/ebox-style.el` | Value validators, ECSS schema registration, shared scopes and style compilation | `lisp/ebox-size.el`, `lisp/ebox-style-schema.el`, ECSS |
| `lisp/ebox-measure.el` | Pass context, pixel measurement backed by `etaf-text-metrics`, glyph width caches, display spaces/twins and row struts | `etaf-text-metrics` |
| `lisp/ebox-emoji.el` | Tall fallback glyph scaling, fallback family pinning and non-blocking macOS emoji helper compilation | `etaf-text-metrics`, `lisp/ebox-measure.el` |
| `lisp/ebox-kitty.el` | Kitty terminal graphics protocol probing, Unicode placeholder grids and live TTY frame streaming | — |
| `lisp/ebox-image.el` | Image preparation, converter protocol, immutable raster cache and brightness compositing | `lisp/ebox-measure.el`, `lisp/ebox-kitty.el` |
| `lisp/ebox-node.el` | Retained node records, chunked child sequences, O(1) ECSS structural/sibling adapter, dirty invalidation, batching and tree mutations | `lisp/ebox-size.el`, `lisp/ebox-style-schema.el`, `lisp/ebox-style.el`, `lisp/ebox-measure.el`, ECSS |
| `lisp/ebox-node-style.el` | Hash-consed computed-style cascade, face interning, author builder (`ebox-build`) and style inspection | `lisp/ebox-node.el`, ECSS |
| `lisp/ebox-inline.el` | Inline piece construction, kinsoku line breaking via `etaf-text-metrics` and pixel-exact text slicing | `etaf-text-metrics`, `lisp/ebox-measure.el`, `lisp/ebox-emoji.el`, `lisp/ebox-node.el`, `lisp/ebox-node-style.el` |
| `lisp/ebox-damage.el` | Overlay host registration, anchoring/placement, line cache invalidation and root-line edit planning | `lisp/ebox-node.el`, `lisp/ebox-node-style.el`, `lisp/ebox-inline.el` |
| `lisp/ebox-layout.el` | Intrinsic sizing, layout caching, block/flow/column/row/image layout and container dispatch hooks | `lisp/ebox-image.el`, `lisp/ebox-node.el`, `lisp/ebox-node-style.el`, `lisp/ebox-inline.el`, `lisp/ebox-damage.el` |
| `lisp/ebox-relayout.el` | Partial relayout, incremental stacked insert/remove operations and stationary overlay damage preservation | `lisp/ebox-layout.el` |
| `lisp/ebox-flex.el` | Flex container layout and shared flow-child ordering, distribution and alignment helpers | `lisp/ebox-size.el`, `lisp/ebox-layout.el` |
| `lisp/ebox-grid.el` | CSS Grid track expansion, auto-placement, track sizing and grid container layout | `lisp/ebox-flex.el` |
| `lisp/ebox-paint-backdrop.el` | Part splicing, terminal/graphical border rules, rounded/sub-line SVG shapes and `:backdrop-filter` dimming | `lisp/ebox-image.el`, `lisp/ebox-node.el`, `lisp/ebox-node-style.el`, `lisp/ebox-inline.el` |
| `lisp/ebox-paint.el` | Line composition, image background compositing, z-ordered overlay splicing and leading row struts | `lisp/ebox-layout.el`, `lisp/ebox-paint-backdrop.el` |
| `lisp/ebox-writer.el` | Mount records, sparse line anchors, position tracking and part-level incremental buffer diff writing | `lisp/ebox-paint.el` |
| `lisp/ebox-buffer.el` | Mount lifecycle, display-local ownership, canvas/fringe background sync, flush orchestration, viewport sizing and refit | `etaf-text-metrics`, `lisp/ebox-relayout.el`, `lisp/ebox-grid.el`, `lisp/ebox-writer.el` |
| `lisp/ebox-query.el` | Geometry, box metrics, row spans, bounds, paint snapshots, overlay occlusion cache, hit testing and ECSS selector queries | `lisp/ebox-buffer.el`, ECSS |
| `lisp/ebox-viewport.el` | `etaf-text-metrics-watch-display` bridge for window-size, text-scale, theme and font refits tied to live mounts | `etaf-text-metrics`, `lisp/ebox-buffer.el` |
| `lisp/ebox-scroll.el` | Derived interaction selector states, node liveness, container scrolling, wheel dispatch and two-finger swipes | `lisp/ebox-query.el` |
| `lisp/ebox-focus.el` | Focus groups, native `:focus-scope` (`local` and `modal`), tab order, directional focus and `ebox-call-with-input` | `lisp/ebox-scroll.el` |
| `lisp/ebox-drag.el` | Primary-button press/drag tracking, edge-band intent reporting and TTY mouse decoding | `lisp/ebox-focus.el` |
| `lisp/ebox-pointer.el` | Interactive text-property decoration, keymap/help builders, `:hover-content`, hover guards, activation and pixel-pointer queries | `lisp/ebox-paint-backdrop.el`, `lisp/ebox-drag.el` |
| `lisp/ebox-input.el` | Native shadow-buffer text input sessions, preedit special events, caret/region sync and cleanup on unmount | `lisp/ebox-drag.el` |
| `lisp/ebox-mode.el` | Mounted buffer mode, pointer-only vs full keymap installation for `:keyboard-owner`, wide-graphic cursor suppression and raw key passthrough | `lisp/ebox-pointer.el`, `lisp/ebox-input.el` |
| `lisp/ebox-file.el` | `.ebox` source reading, companion loading, preview mode and `ebox-byte-compile` | `lisp/ebox-node.el`, `lisp/ebox-buffer.el` |

Ebox modules form a strict acyclic dependency DAG from pure primitives (`lisp/ebox-size.el`, `lisp/ebox-style-schema.el`, `lisp/ebox-measure.el`) through retained nodes, inline formatting, layout and painting (`lisp/ebox-node.el`, `lisp/ebox-inline.el`, `lisp/ebox-layout.el`, `lisp/ebox-flex.el`, `lisp/ebox-grid.el`, `lisp/ebox-paint.el`), mounted buffer writing and queries (`lisp/ebox-writer.el`, `lisp/ebox-buffer.el`, `lisp/ebox-query.el`, `lisp/ebox-viewport.el`), up to interaction, buffer mode and file tooling (`lisp/ebox-scroll.el`, `lisp/ebox-focus.el`, `lisp/ebox-drag.el`, `lisp/ebox-pointer.el`, `lisp/ebox-input.el`, `lisp/ebox-mode.el`, `lisp/ebox-file.el`). Upper layers register callbacks into lower-layer hook slots rather than creating mutual requires.

## The ETAF modules

<!-- index: etaf-view.el; etaf-runtime.el; etaf-reactive.el; etaf-component.el -->

ETAF is the core application microkernel. Its core is the authoring model and reactive graph; the Runtime is the hub that ties the model to Ebox; the remaining modules layer Portals, error boundaries, events, scoped keymaps, nested viewports, observation, introspection and extension ports cleanly above the Runtime.

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/etaf-view.el` | The structural View language shared by Hosts and Components | Ebox |
| `lisp/etaf-measure.el` | Text pixel and glyph measurement adapter for applications | Ebox |
| `lisp/etaf-compiler.el` | Compiling supported topology into embedded blueprints | `lisp/etaf-view.el` |
| `lisp/etaf-reactive.el` | The reactive graph: refs, computeds, effects, deferred transitions, Scopes and reactive phase ports | — |
| `lisp/etaf-component.el` | Component definitions, instances, bindings and setup | `lisp/etaf-view.el`, `lisp/etaf-compiler.el`, `lisp/etaf-reactive.el`, ECSS |
| `lisp/etaf-context.el` | The inherited provide/inject environment and Theme resolution | `lisp/etaf-reactive.el` |
| `lisp/etaf-behavior.el` | Reusable Behavior bundles of semantic attributes and setup | `lisp/etaf-reactive.el` |
| `lisp/etaf-controlled-behavior.el` | Controlled Behavior variants for application-owned geometry | `lisp/etaf-behavior.el` |
| `lisp/etaf-observer.el` | The observation port scoped to one dynamic operation | — |
| `lisp/etaf-txn.el` | Retained Runtime records, extension slots, dynamic evaluation state and rollback transactions | `lisp/etaf-view.el`, `lisp/etaf-component.el`, `lisp/etaf-reactive.el`, `lisp/etaf-context.el`, `lisp/etaf-observer.el`, `lisp/etaf-behavior.el`, Ebox |
| `lisp/etaf-host-bridge.el` | Host property resolution, Theme/style application, Ebox node bridge and Host queries | `lisp/etaf-txn.el`, Ebox |
| `lisp/etaf-reconcile.el` | Segment tree building, branch and keyed-list patching, slots, Components and disposal | `lisp/etaf-txn.el`, `lisp/etaf-host-bridge.el` |
| `lisp/etaf-presentation.el` | Host presentations, tree inspection, Runtime metadata and named root overlays | `lisp/etaf-txn.el`, `lisp/etaf-host-bridge.el`, `lisp/etaf-reconcile.el` |
| `lisp/etaf-runtime.el` | Root mounting, commit lifecycle, renderer registry, header-line arbitration, sticky Hosts, observation and viewport refit | `lisp/etaf-txn.el`, `lisp/etaf-host-bridge.el`, `lisp/etaf-reconcile.el`, `lisp/etaf-presentation.el` |
| `lisp/etaf-error-boundary.el` | Declarative `etaf-error-boundary` isolation, error capture and reset recovery | `lisp/etaf-view.el`, `lisp/etaf-component.el`, `lisp/etaf-reactive.el`, `lisp/etaf-runtime.el` |
| `lisp/etaf-portal.el` | Unified declarative `etaf-portal` (`in-buffer`, `child-frame`, `header-line`) and pluggable host registry (`child-frame`, `pip-frame`) | `lisp/etaf-reactive.el`, `lisp/etaf-view.el`, `lisp/etaf-component.el`, `lisp/etaf-context.el`, `lisp/etaf-runtime.el`, `lisp/etaf-presentation.el`, `lisp/etaf-measure.el` |
| `lisp/etaf-events.el` | Runtime event entry points, focus and activation into Host callbacks | `lisp/etaf-runtime.el`, `lisp/etaf-error-boundary.el`, `lisp/etaf-reactive.el`, Ebox |
| `lisp/etaf-keys.el` | Scoped compiled keymap stack, transient maps, dismiss arbitration and key layer extension ports | `lisp/etaf-runtime.el`, `lisp/etaf-error-boundary.el`, `lisp/etaf-events.el`, `lisp/etaf-reactive.el`, Ebox |
| `lisp/etaf-viewport.el` | Nested viewport regions and overlay sync hook | `lisp/etaf-runtime.el`, `lisp/etaf-component.el`, `lisp/etaf-events.el` |
| `lisp/etaf-performance.el` | The optional performance recorder | `lisp/etaf-runtime.el` |
| `lisp/etaf-inspect.el` | On-demand Runtime introspection, live binding inspection and custom preview/binding hooks | `lisp/etaf-view.el`, `lisp/etaf-component.el`, `lisp/etaf-reactive.el`, `lisp/etaf-context.el`, `lisp/etaf-runtime.el`, `lisp/etaf-events.el`, `lisp/etaf-keys.el`, Ebox |

The Runtime is split into five focused modules (`lisp/etaf-txn.el`, `lisp/etaf-host-bridge.el`, `lisp/etaf-reconcile.el`, `lisp/etaf-presentation.el`, `lisp/etaf-runtime.el`) and required by every capability module while requiring none of them, keeping keys, viewport regions, introspection and the performance recorder cleanly layered above the core.

## The `etaf-anim`, `etaf-data`, `etaf-shell` and `etaf-gpu` modules

<!-- index: etaf-anim; etaf-data; etaf-shell; etaf-gpu -->

Four focused core packages build directly on the `etaf` microkernel through its public extension ports: time-driven animation (`etaf-anim`), asynchronous data and path-level stores (`etaf-data`), the application buffer shell and keyboard navigation surfaces (`etaf-shell`), and the exclusive GPU paint-target renderer (`etaf-gpu`).

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `etaf-anim/lisp/etaf-animation.el` | Shared animation clock, easing curves, spring physics, color interpolation and time-driven refs | ETAF |
| `etaf-data/lisp/etaf-store.el` | Path-level fine-grained reactive store | ETAF |
| `etaf-data/lisp/etaf-async.el` | Asynchronous operation lifecycle used by Data Controllers | ETAF |
| `etaf-data/lisp/etaf-process.el` | Run-to-completion subprocesses for command-line backends | ETAF |
| `etaf-data/lisp/etaf-data-controller.el` | Reactive Data Controller, Data Sources and commit reconciliation | ETAF, `etaf-data/lisp/etaf-async.el` |
| `etaf-data/lisp/etaf-list-cache.el` | Stale-while-revalidate list cache | — |
| `etaf-shell/lisp/etaf-app.el` | Application buffers: canvas, theme face, fitting, declarative registry and single close | Ebox, ETAF |
| `etaf-shell/lisp/etaf-activity.el` | Cross-application live activities and notifications | ETAF |
| `etaf-shell/lisp/etaf-pane.el` | Named workspace panes, active pane memory and Tab cycling | Ebox, ETAF |
| `etaf-shell/lisp/etaf-keys-palette.el` | Keymap introspection, unified command palette and conflict checks | Ebox, ETAF, `etaf-shell/lisp/etaf-pane.el` |
| `etaf-shell/lisp/etaf-jump.el` | Scoped quick-jump hint badges and keyboard caret text selection | Ebox, ETAF, `etaf-shell/lisp/etaf-pane.el` |
| `etaf-shell/lisp/etaf-help.el` | In-buffer modal keyboard help snapshot and presentation contract | Ebox, ETAF, `etaf-shell/lisp/etaf-pane.el`, `etaf-shell/lisp/etaf-keys-palette.el` |
| `etaf-shell/lisp/etaf-shell-key-help.el` | Searchable modal keyboard reference (`etaf-key-help`) | ETAF, ETAF UI, `etaf-shell/lisp/etaf-help.el`, `etaf-shell/lisp/etaf-keys-palette.el` |
| `etaf-gpu/lisp/etaf-gpu-backend.el` | Exclusive GPU paint-target backend bridging Ebox layout to `egfx`, registering `gpu` and `gpu-mock` via `etaf-register-renderer` | Ebox, ETAF |

## The `etaf-media` and `etaf-posframe` modules

<!-- index: etaf-media; etaf-posframe; etaf-media-video.el; etaf-posframe-pool.el -->

Native video and audio playback, media probing, floating Picture-in-Picture, two-tier fullscreen and the media UI components (`etaf-media-viewer`, `etaf-media-open`, `etaf-media-card`) live in `etaf-media` (layered above `etaf` and `etaf-ui`), keeping `etaf` and `etaf-ui` free of multimedia engines and native C/Objective-C modules. Floating panels, the shared child-frame reuse pool and the `child-frame` / `pip-frame` Portal hosts live in `etaf-posframe`.

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `etaf-media/lisp/etaf-media-source.el` | Video source normalization, probing and frame filtering | — |
| `etaf-media/lisp/etaf-media-probe.el` | Unified media probing (`image`/`animation`/`video`/`audio`), header dimension inspection, cached poster/cover extraction and aspect-preserving grid fitting | `etaf-media-source.el` |
| `etaf-media/lisp/etaf-media-audio.el` | Audio sidecar for video playback and standalone pure-audio controller (`libmpv` and `ffplay` fallback) | `etaf-media-source.el` |
| `etaf-media/lisp/etaf-media-mpv.el` | Optional cross-platform `libmpv` playback backend and native module loader | `etaf-media-source.el` |
| `etaf-media/lisp/etaf-media-session.el` | The playback session: frame producer, sidecar and timer | `etaf-media-source.el`, `etaf-media-audio.el`, `etaf-media-mpv.el` |
| `etaf-media/lisp/etaf-media-animation.el` | The `etaf-animated-image` Component for GIF/WebP playback with viewport/occlusion gating and handle controls | `etaf-media-probe.el`, `etaf-media-mpv.el`, ETAF, Ebox |
| `etaf-media/lisp/etaf-media-video.el` | The `etaf-video` Component, handle registry and `etaf-overlay-sync-functions` registration | `etaf-media-source.el`, `etaf-media-probe.el`, `etaf-media-session.el`, `etaf-media-animation.el`, `etaf-media-audio.el`, `etaf-media-mpv.el`, ETAF, Ebox |
| `etaf-media/lisp/etaf-media-pip.el` | Floating Picture-in-Picture host (`etaf-pip-*`) delegating graphical child frames to the `pip-frame` Portal host | ETAF, Ebox |
| `etaf-media/lisp/etaf-media-fullscreen.el` | Two-tier reactive window and OS frame fullscreen lifecycle (`etaf-fullscreen-*`) | ETAF, Ebox |
| `etaf-media/lisp/etaf-media-viewer.el` | Floating media viewer (`etaf-media-viewer`) and media browser (`etaf-media-open`) delegating child frames to the `child-frame` Portal host | ETAF, ETAF UI, `etaf-media-probe.el`, `etaf-media-audio.el`, `etaf-media-animation.el`, `etaf-media-video.el` |
| `etaf-media/lisp/etaf-media-card.el` | Unified inline media card (`etaf-media-card`) for images, GIF/WebP, inline video and audio | ETAF, ETAF UI, `etaf-media-probe.el`, `etaf-media-audio.el`, `etaf-media-animation.el`, `etaf-media-video.el`, `etaf-media-viewer.el` |
| `etaf-posframe/lisp/etaf-posframe-pool.el` | Shared graphical child-frame reuse pool (registering the `pip-frame` Portal host via `etaf-portal-register-host`), Theme derivation and options | ETAF, ETAF UI, Posframe |
| `etaf-posframe/lisp/etaf-posframe-panel.el` | Panel rendering, borders, hover/focus tracking and lifecycle | `etaf-posframe-pool.el` |
| `etaf-posframe/lisp/etaf-posframe-layout.el` | Live resize, anchor/offset placement, stacking and dragging | `etaf-posframe-pool.el`, `etaf-posframe-panel.el` |
| `etaf-posframe/lisp/etaf-posframe-app.el` | Key forwarding, focus cycling and floating application registry | `etaf-posframe-layout.el` |
| `etaf-posframe/lisp/etaf-posframe-modal.el` | Centered child-frame modal host registered under `child-frame` via `etaf-portal-register-host` | `etaf-posframe-app.el` |

## The EKP modules

<!-- index: ekp-params.el; ekp-hyphen.el; ekp-utils.el; ekp-policy.el; ekp-para.el; ekp-dp.el; ekp-layout.el; ekp-project.el; ekp-live.el; ekp-buffer.el -->

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/ekp-params.el` | Parameters, caches and shared display-metric helpers | `etaf-text-metrics` |
| `lisp/ekp-hyphen.el` | Liang hyphenation patterns and dictionaries | — |
| `lisp/ekp-utils.el` | Font handling, measurement helpers and native module build and load | `etaf-text-metrics`, `lisp/ekp-hyphen.el`, `lisp/ekp-params.el` |
| `lisp/ekp-policy.el` | Break policies, token classifiers and kinsoku rules | `etaf-text-metrics`, `lisp/ekp-params.el` |
| `lisp/ekp-para.el` | Paragraph preprocessing, tokenization, caching and prefix-sum line metrics | `etaf-text-metrics`, `lisp/ekp-hyphen.el`, `lisp/ekp-params.el`, `lisp/ekp-utils.el`, `lisp/ekp-policy.el` |
| `lisp/ekp-dp.el` | Knuth–Plass dynamic programming and C dynamic module bridge | `lisp/ekp-params.el`, `lisp/ekp-utils.el`, `lisp/ekp-para.el` |
| `lisp/ekp-layout.el` | Semantic layout plans and string justification | `lisp/ekp-params.el`, `lisp/ekp-policy.el`, `lisp/ekp-para.el`, `lisp/ekp-dp.el` |
| `lisp/ekp-project.el` | Buffer policy, window geometry and text-property projection | `etaf-text-metrics`, `lisp/ekp-params.el`, `lisp/ekp-policy.el`, `lisp/ekp-para.el`, `lisp/ekp-layout.el` |
| `lisp/ekp-live.el` | Incremental live-edit transactions and projection | `lisp/ekp-params.el`, `lisp/ekp-utils.el`, `lisp/ekp-policy.el`, `lisp/ekp-dp.el`, `lisp/ekp-layout.el`, `lisp/ekp-project.el` |
| `lisp/ekp-buffer.el` | Non-mutating interactive region/buffer commands and automatic justification mode | `etaf-text-metrics`, `lisp/ekp-params.el`, `lisp/ekp-para.el`, `lisp/ekp-layout.el`, `lisp/ekp-project.el`, `lisp/ekp-live.el` |

EKP depends only on `etaf-text-metrics` and is independent of ECSS, Ebox and ETAF: its lower modules own parameters, hyphenation, fonts, break policies, paragraph preprocessing and the Knuth–Plass dynamic program; `lisp/ekp-layout.el` produces semantic plans and justified strings; and `lisp/ekp-project.el`, `lisp/ekp-live.el` and `lisp/ekp-buffer.el` layer non-mutating buffer projection, live-edit islands and interactive commands above it. [Implementation](ekp-implementation.md) describes the pipeline these modules implement.

## The catalog and storage packages

<!-- index: etaf-ui; etaf-db; component family -->

The component catalog is divided by component family. Most families load the primitives module, which owns the atomic labels, badges, tags, dividers, keycaps and shared helpers; the button, container, status, data-display, icon, input, selection, surface, table and navigation families build on it, and the date, tree, QR, chart and reactions modules compose those. The storage package is one module that adapts SQLite to `etaf-data`.

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/etaf-ui-style.el` | Shared style helpers and the theme token defaults | ETAF |
| `lisp/etaf-ui-host-theme.el` | Host-adaptive semantic palette, Theme tokens, ECSS variables and reactive theme ref | `lisp/etaf-ui-style.el`, ETAF |
| `lisp/etaf-ui-dual-theme.el` | Paired Light/Dark dual-theme families and per-application theme resolution | `lisp/etaf-ui-style.el`, `lisp/etaf-ui-host-theme.el`, ETAF |
| `lisp/etaf-ui-svg.el` | SVG parsing helpers used by the icon and stage families | — |
| `lisp/etaf-ui-primitives.el` | Atomic catalog helpers and `etaf-label`, `etaf-badge`, `etaf-tag`, `etaf-divider`, `etaf-kbd`, `etaf-check-mark`, `etaf-keycap` | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-button.el` | `etaf-button` and `etaf-segmented` action controls | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-containers.el` | Titled surface containers (`etaf-panel`, `etaf-card`) | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-status.el` | Status, progress and loading feedback (`etaf-progress`, `etaf-alert`, `etaf-empty`, `etaf-skeleton`, `etaf-spinner`) | `etaf-anim`, `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-data-display.el` | Metric, avatar and timeline presentation (`etaf-statistic`, `etaf-avatar`, `etaf-timeline`) | `etaf-anim`, `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-drop.el` | Drag-and-drop landing preview target (`etaf-drop-zone`) | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-edge.el` | Rule-labeled edge panel, tabs and underline field (`etaf-edge-panel`, `etaf-edge-tabs`, `etaf-underline-field`) | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-workspace-bars.el` | Single-row workspace bars: log list and status bar (`etaf-log`, `etaf-status-bar`) | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-icon.el` | `etaf-ui-icon` and the icon set | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-selection.el` | Checkbox, radio, switch, slider and range controls | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-input.el` | Menu, select and number input | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-field.el` | Text input and search field | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-input.el`, `lisp/etaf-ui-icon.el` |
| `lisp/etaf-ui-editor.el` | Embedded native editor helpers | — |
| `lisp/etaf-ui-surface.el` | Popover, dialog, tooltip, toast, dropdown menu, context menu and drawer | `etaf-anim`, `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el`, `lisp/etaf-ui-input.el`, `lisp/etaf-ui-icon.el` |
| `lisp/etaf-ui-navigation.el` | Tabs, accordion, breadcrumb, steps and key hint bar | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-virtual-list.el` | Windowed virtual scrolling list (`etaf-virtual-list`) | `lisp/etaf-ui-primitives.el`, ETAF |
| `lisp/etaf-ui-table.el` | Table and list | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-data.el` | Data grid and pagination | `etaf-data`, `lisp/etaf-ui-table.el` |
| `lisp/etaf-ui-date.el` | Date picker and calendar (`etaf-date-picker`, `etaf-calendar`) | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el`, `lisp/etaf-ui-input.el`, `lisp/etaf-ui-field.el` |
| `lisp/etaf-ui-tree.el` | Tree and command palette (`etaf-tree`, `etaf-command-palette`) | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el`, `lisp/etaf-ui-surface.el`, `lisp/etaf-ui-table.el` |
| `lisp/etaf-ui-qr.el` | QR code painting and sign-in overlay (`etaf-ui-qr-login`) | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-surface.el`, `lisp/etaf-ui-svg.el` |
| `lisp/etaf-ui-reactions.el` | Reactions | `lisp/etaf-ui-surface.el`, `lisp/etaf-ui-icon.el` |
| `lisp/etaf-ui-window.el` | Window chrome, window controls, resizable panel and pane resizer | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-tile-grid.el` | Tile grid | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-svg-stage.el` | Dirty-tile SVG sprite stage over tile grids (`etaf-svg-stage`) | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-svg.el`, `lisp/etaf-ui-tile-grid.el` |
| `lisp/etaf-ui-text-grid.el` | Text grid | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-cell-line.el` | Single-Host cell line painter with Ebox-style borders (`etaf-cell-line`) | — |
| `lisp/etaf-ui-sheet.el` | Scrollable cell grid with selection and in-place editing (`etaf-sheet`) | `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-cell-line.el`, `lisp/etaf-ui-field.el` |
| `lisp/etaf-ui-egfx.el` | GPU canvas bridge (`etaf-canvas`) with soft `egfx` loading | ETAF, `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-surface.el` |
| `lisp/etaf-ui-chart.el` | Theme-adaptive GPU vector chart (`etaf-chart`) with sparkline fallback | ETAF, `lisp/etaf-ui-primitives.el`, `lisp/etaf-ui-egfx.el` |
| `etaf-doc/lisp/etaf-doc-markdown-parse.el` | Pure-Elisp Markdown parser, dialects and block/inline extensions | — |
| `etaf-doc/lisp/etaf-doc-highlight.el` | Cached Emacs major-mode font-lock code highlighting | — |
| `etaf-doc/lisp/etaf-doc-theme.el` | Curated reading palettes (`dark`, `light`, `sepia`) and editorial styling | ETAF, ETAF UI |
| `etaf-doc/lisp/etaf-doc-markdown.el` | Markdown block/inline View rendering and TeX math text fallback | `etaf-doc-markdown-parse.el`, `etaf-doc-highlight.el`, ETAF, ETAF UI |
| `etaf-doc/lisp/etaf-doc-cache.el` | Bounded LRU disk pruning and async remote HTTP(S) image cache | — |
| `etaf-doc/lisp/etaf-doc-qrcode.el` | Async `qrencode` PNG generator and cache | `etaf-doc-cache.el` |
| `etaf-doc/lisp/etaf-doc-typeset.el` | Shared QuickJS + Pele + MathJax native worker (`native/etaf-doc-typeset-native`) and pixel-to-grid sizing | `etaf-doc-cache.el` |
| `etaf-doc/lisp/etaf-doc-assets.el` | Sandboxed workspace files, symbol introspection, project trees and async VCS logs/diffs | — |
| `etaf-doc/lisp/etaf-doc-protocol.el` | Document attribute validation, node registration and extension directory loader | — |
| `etaf-doc/lisp/etaf-doc-widgets.el` | Shared editorial widgets (buttons, pills, badges, notices, bars, charts, source cards) | ETAF |
| `etaf-db/lisp/etaf-db-store.el` | The SQLite Data source | `etaf-data`, Emacs's `sqlite` support |

The catalog's three helpers that need a fact the engine measures — the viewport size used to size a surface or a field, the input commands a field must forward, and the pixel width a selection helper compares — read that fact from Ebox's public viewport and measurement interfaces rather than copying the measurement. Every other catalog dependency goes to ETAF.

## Keeping the map accurate

<!-- index: module map; architecture document -->

This map is descriptive. The supported interfaces remain those in each entry file's Commentary, and [Public interfaces](ecosystem-and-layers.md#public-interfaces) defines what that means for consumers. When a package adds, splits, merges or moves a module, the change updates this chapter and the package's `docs/architecture.md` in the same delivery, because both describe the same division from different readers' points of view: this chapter the whole ecosystem at a glance, the package document the rationale of one package.
