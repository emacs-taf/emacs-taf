# egfx Manual

This manual covers daily workflows for building interactive graphics, diagrams, charts, and 60 FPS animations in Emacs using `egfx`'s pure-Elisp API.

## Checking Capabilities and Configuration

Run `M-x egfx-doctor` to inspect hardware GPU availability (`metal` on macOS, `d3d11` on Windows, `vulkan` on Linux), display scale factor, `<1ms` pipe event wakeup, and active canvases. Programmatically, inspect `(egfx-available-p 'gpu)`, `(egfx-available-p 'metal)` / `'d3d11` / `'vulkan`, or `(egfx-capabilities)`.

Two customizable options govern global defaults:
- `egfx-default-backend` (default `auto`): preferred rendering backend (`auto`, `native-gpu`, `emacs-canvas`, `image`, `kitty`, `halfblock`, `ascii`, or `mock`).
- `egfx-occlusion-strategy` (default `auto`): how canvases react when floating child frames overlap them (`auto`, `mask`, `snapshot`, or `hide`).

## Creating and Mounting Canvases

`egfx-canvas` creates, mounts, and returns a live canvas in one call:

- **Inline at point (default)**: `(egfx-canvas :columns 64 :rows 18 :background "#0f172a")`
- **Fill an Emacs window**: `(egfx-canvas :in (selected-window) :margins '(8 8 8 8) :pan t :zoom t)`
- **Pin to an overlay or frame**: `(egfx-canvas :in my-overlay)` or `(egfx-canvas :in my-frame :x 0 :y 0 :width 400 :height 300)`
- **Custom layout callback**: `(egfx-canvas :in (list :rect-fn #'my-rect-fn :buffer (current-buffer)))`
- **Scoped cleanup**: `(egfx-with-canvas (cv :in 'detached :backend 'mock) ...)`

Closing the canvas with `(egfx-close cv)` or killing its owner buffer automatically cancels active animations and releases all native resources.

## Retained Items and Auto-Routing Connectors

Add named items with `egfx-add` inside `egfx-batch` to coalesce updates into a single GPU commit:

```elisp
(egfx-batch cv
  (egfx-add cv 'n1 :box :at '(40 60) :size '(170 64) :radius 10
            :fill "#1e293b" :stroke "#38bdf8" :line-width 2
            :text "Input" :subtext "stdin.el"
            :draggable t
            :hover-style '(:fill "#263449")
            :focus-style '(:stroke "#f59e0b" :line-width 3)
            :on-click (lambda (ev) (message "Clicked %s" (plist-get ev :id))))
  (egfx-add cv 'n2 :box :at '(300 120) :size '(170 64) :radius 10
            :fill "#1e293b" :stroke "#22c55e" :line-width 2
            :text "Output" :draggable t)
  (egfx-connect cv 'e1 'n1 'n2 :curve t :arrow t))
```

Supported item types: `:box`, `:circle`, `:line`, `:polyline`, `:curve`, `:triangle`, `:polygon`, `:arc`, `:pie`, `:text`, and `:image` (`:file "/path/to/img.png"` or `:rgba bytes :img-size '(w h)` with optional `:radius` and `:opacity`).

## Camera, Emacs Focus, and Interaction

- Enable `:pan t` and `:zoom t` on `egfx-canvas` for drag-to-pan and cursor-anchored wheel/pinch zoom.
- Query or move the camera programmatically with `(egfx-camera cv)`, `(egfx-camera cv :x 0 :y 0 :zoom 1.0)`, or `(egfx-camera cv :center-on 'n1)`.
- Keyboard focus stays in Emacs by default (`:key-mode 'emacs`). Bind `TAB` and `S-TAB` in your buffer mode map to `(egfx-focus-next cv)` and `(egfx-focus-next cv t)` so Emacs keyboard navigation drives canvas focus seamlessly.
- Pass `:key-mode 'raw` with `:on-key` only for real-time arcade/game canvases that need physical key-down and key-up events.

## Pure-Elisp Animations and 60 FPS Loops

- **Property tweens**: `(egfx-animate cv 'n1 :at '(120 180) :fill "#22c55e" :opacity 0.9 :duration 0.3 :easing 'spring :on-done ...)` animates smoothly at 60 FPS and stops its timer automatically once finished.
- **Custom 60 FPS rendering**: `(egfx-on-frame cv (lambda (c elapsed dt) (egfx-draw c ...)) 60)` drives dynamic visualizers, particle effects, and games in pure Elisp; call `(egfx-on-frame cv nil)` to stop immediately and return to 0% idle CPU.

## Direct Pixels and Snapshots

- Present raw pixel buffers (`rgba8`, `bgra8`, `rgb24`, `gray8`) from memory or directly from a raw frame file (`:file`) with zero Elisp heap allocation via `egfx-present-pixels`.
- Capture the rendered canvas in memory without disk I/O via `(egfx-snapshot cv :format 'image)` (or `'rgba8` / `'tiff`).
