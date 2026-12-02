# egfx

Pure-Elisp hardware-accelerated canvas and graphics engine for GNU Emacs 29.1+.

`egfx` lets Emacs packages and users build interactive 2D vector diagrams, code canvases, charts, audio visualizers, image cards, and 60 FPS animations entirely in Emacs Lisp. All native GPU rendering and OS compositor hosting (macOS Cocoa/Metal `CAMetalLayer`, Windows Direct3D 11 + DXGI Flip Model + DirectComposition, Linux Vulkan 1.0+ WSI on X11/Wayland with GTK4/GTK3 support), platform-native UTF-8/CJK text rasterization and image decoding (CoreText/ImageIO, DirectWrite/Direct2D/WIC, Pango/Cairo/GdkPixbuf), floating-panel occlusion hole-punching, and zero-polling `<1ms` event delivery stay encapsulated inside `egfx`.

## Capabilities

- **One pure-Elisp abstraction (`egfx-canvas`)**: mount inline at point, inside a window, on an overlay, on a frame, or via a custom layout callback.
- **Retained interactive graphics**: `egfx-add` shapes (`:box`, `:circle`, `:line`, `:polyline`, `:curve`, `:triangle`, `:polygon`, `:arc`, `:pie`, `:text`, `:image`) with built-in `:draggable`, `:hover-style`, `:focus-style`, and 1-argument event callbacks.
- **Auto-routing connectors**: `egfx-connect` draws curved Bezier or straight connectors with arrowheads between named items and updates endpoints automatically during drag, update, or animation.
- **Emacs-first interaction**: built-in `:pan` and `:zoom`, automatic pointer capture on demand, and keyboard focus kept in Emacs (`egfx-focus-next`) unless `:key-mode 'raw` is explicitly requested.
- **0% idle to 60 FPS animations**: `egfx-animate` tweens positions, sizes, opacity, and hex colors with easing curves; `egfx-on-frame` drives custom 60 FPS visualizers and games, returning automatically to 0% idle CPU when inactive.
- **Graceful fallback everywhere**: falls back transparently to Emacs 32 `:type canvas`, in-memory images, Kitty Graphics Protocol, 24-bit half-block text, or ASCII when hardware GPU acceleration is unavailable.

## Quick Example

```elisp
(require 'egfx)

(let ((cv (egfx-canvas :in (selected-window)
                       :background "#0f172a"
                       :pan t :zoom t)))
  (egfx-batch cv
    (egfx-add cv 'parse :box :at '(60 80) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#38bdf8" :line-width 2
              :text "语法解析" :subtext "parser.el"
              :draggable t
              :hover-style '(:fill "#263449" :stroke "#7dd3fc")
              :focus-style '(:stroke "#f59e0b" :line-width 3)
              :on-click (lambda (ev) (message "Clicked %s" (plist-get ev :id))))
    (egfx-add cv 'render :box :at '(340 120) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#22c55e" :line-width 2
              :text "GPU 渲染" :subtext "egfx-canvas"
              :draggable t
              :hover-style '(:fill "#263449"))
    (egfx-connect cv 'e1 'parse 'render :curve t :arrow t)))
```

## Documentation

- [Manual](docs/manual.md) — full pure-Elisp workflows, animation/interaction recipes, and diagnostics (`M-x egfx-doctor`)
- [Architecture](docs/architecture.md) — internal L0/L1/Canvas layering and invariants
- [中文说明](README.zh-CN.md)
