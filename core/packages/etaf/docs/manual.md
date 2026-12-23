# ETAF Manual

[中文](manual.zh-CN.md)

This manual covers package-level ETAF workflows, including the optional GPU rendering backend.  General application recipes live in the [ETAF Reference Manual](https://etaf.top/introduction/), maintainer contracts live in [Architecture](architecture.md), and the authoritative public API list lives in [`../etaf.el`](../etaf.el).

## GPU rendering backend (`:renderer`)

ETAF can render any ordinary View directly onto a native hardware-accelerated surface through its optional `etaf-gpu` backend without requiring application code to call `egfx` APIs.  Select the backend with the `:renderer` option on `etaf-mount` or `etaf-app-open`:

| Value | Behavior |
| --- | --- |
| `'text` (or `nil`, default) | Standard Emacs buffer text renderer. |
| `'auto` | Uses the exclusive GPU paint target when `egfx` and hardware GPU rendering are available on the target graphical frame; otherwise degrades cleanly to `'text`. |
| `'gpu` | Requests the exclusive GPU paint target (native SDF shapes, cross-platform native UTF-8/CJK glyph atlas and image decoding across macOS, Linux, and Windows) via soft-loaded `egfx`, degrading cleanly to `'text` when `egfx` or a graphical frame is unavailable. |
| `'gpu-mock` | Mounts against `egfx`'s detached `'mock` backend when `egfx` is on `load-path` (useful for headless testing and incremental delta inspection), or degrades to `'text` when `egfx` is absent. |

Any other `:renderer` value signals `etaf-runtime-error`.  On `etaf-app-open`, `:renderer` is accepted directly as a keyword argument (and inside `:mount-options`, where an explicit `:mount-options` `:renderer` takes precedence).

```elisp
(etaf-app-open
 "*etaf-gpu-demo*"
 (etaf-view
  (column :padding '((lh 1) (px 16))
    (box :padding '((lh 1) (px 14))
         :border-radius '(px 10)
         :background-color "#131c31"
         :background-gradient '(:angle 135 :from "#0ea5e9" :to "#1e3a8a")
         :box-shadow '(:x 0 :y 8 :blur 22 :color "#00000066")
      (text :color "#ffffff" :font-weight 'bold "Hello GPU"))))
 :renderer 'auto
 :mode-line t)
```

In exclusive GPU mode, Ebox skips buffer text writing (`(buffer-size)` remains `0`), measures text against Emacs's active Latin and CJK font stack through the platform native text engine during layout, preserves the live GPU surface across modal and overlay root swaps while reconciling only changed scene groups and items, sends incremental subtree deltas on updates, and handles container and document scrolling via O(1) Transform Group updates.  Keyboard focus and keybindings remain handled by Ebox and `etaf-keys`.

## Scene-only paint properties

Four optional Host properties enhance GPU mounts while being safely ignored in `'text` mode, allowing the same View definition to mount under both renderers:

- `:opacity` — float in `0.0..1.0` (default `1.0`) applied to the node's GPU Transform Group and subtree.
- `:box-shadow` — soft analytical drop shadow given as a plist `(:x DX :y DY :blur RADIUS [:spread SPREAD] :color COLOR)`, a positional list `(DX DY BLUR [SPREAD] COLOR)`, or `'none`.
- `:transform` — GPU Transform Group translation and scale plist `(:tx PX :ty PX :scale FACTOR)` (also accepts `:translate (TX TY)`).
- `:background-gradient` — linear or radial gradient fill plist, such as `(:angle DEG :from COLOR :to COLOR)` (also accepts `:start` / `:end`, explicit `:linear (X1 Y1 X2 Y2)`, or `:type 'radial` with optional `:radius`).

These properties are also accepted inside `:hover-style` (for example `:transform '(:ty -1)` or an elevated `:box-shadow`), and have no adverse effect when rendered in a text buffer.

## Diagnostics

Two public helpers inspect GPU availability and live mount telemetry:

- `(etaf-gpu-available-p &optional buffer-or-name)` — returns non-nil when hardware GPU rendering is available for `BUFFER-OR-NAME`'s frame (checks `display-graphic-p`, soft-loads `egfx`, and queries GPU availability).
- `(etaf-gpu-info &optional buffer-or-name)` — returns a diagnostic plist for an active GPU mount in `BUFFER-OR-NAME` (default current buffer), or `nil` when using the text renderer.  Reported keys include `:active`, `:backend`, `:flush-count`, `:last-ops`, `:last-mode` (`'full`, `'incremental`, or `'reconcile`), `:surface-reuses`, `:scroll-y`, `:doc-height`, `:line-height`, `:font-size`, `:font-family`, and `:stats`.

```elisp
(when (etaf-gpu-available-p)
  (etaf-mount "*etaf-probe*" (etaf-view (box (text "GPU ready"))) '(:renderer gpu))
  (etaf-gpu-info "*etaf-probe*"))
```

## Pure-ETAF GPU example

ETAF ships a pure-ETAF example (`examples/etaf-gpu-mvp-example.el`) containing zero `egfx` calls that exercises gradients, shadows, opacity, transforms, GPU images, clipped scroll lists, hover feedback, and live telemetry.  After loading `examples/etaf-gpu-mvp-example.el`:

- `M-x etaf-gpu-mvp-open` (`(etaf-gpu-mvp-open &optional renderer)`) — opens the pure-ETAF GPU example buffer with `:renderer 'gpu` by default (or the supplied `RENDERER` symbol).
- `M-x etaf-gpu-mvp-open-text` — opens the exact same View with `:renderer 'text` for side-by-side comparison.

## Failures and recovery

- Passing an unsupported value to `:renderer` signals `etaf-runtime-error` before mounting.
- Missing `egfx` on `load-path`, terminal frames (`emacs -nw`), or headless `--batch` sessions never block mounting: `'auto` and `'gpu` degrade transparently to the standard buffer text renderer, and `(etaf-gpu-info)` returns `nil`.
- Unmounting the Runtime or killing the buffer automatically closes the underlying `egfx` canvas and releases native GPU layers.
