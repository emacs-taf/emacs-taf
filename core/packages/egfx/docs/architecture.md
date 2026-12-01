# egfx Architecture

`egfx` is packaged as a single Emacs Lisp package with strict internal layering. Upper-layer callers see only the pure-Elisp `egfx-canvas` public API declared in `egfx.el`; native C/GPU/compositor details never leak across the package boundary.

## Internal Layers

1. **L0 Native Host Microkernel (`native/core/`, `lisp/egfx-{core,anchor,fallback,occlusion,input,sync,surface}.el`)**
   - Manages OS compositor child views (macOS Cocoa/CAOpenGLLayer, Linux X11/Wayland EGL, Windows Win32/WGL), viewport clipping on partial scrolling, transparent alpha, Z-order stacking, native pointer cursors, and real-time floating child-frame occlusion hole-punching.
   - Delivers native pointer, scroll, pinch, and optional raw key events into Emacs with `<1ms` latency via `make-pipe-process` + `env->open_channel` (zero polling timers).
   - Provides non-GPU fallback backends (`emacs-canvas`, `image`, `kitty`, `halfblock`, `ascii`, `mock`).
2. **L1 Built-In GPU Rendering Engine (`native/providers/`, `lisp/egfx-2d.el`)**
   - Compiles strictly against `native/include/egfx_abi.h` (never `core/` headers or `emacs-module.h`).
   - Renders three hardware-accelerated passes per frame:
     1. Single instanced SDF anti-aliased 2D vector draw call (boxes, rounded boxes, circles, lines, polylines, cubic Beziers, triangles, triangulated polygons, arcs/pies, linear and radial gradients, per-item scissor clips).
     2. GPU-textured rounded image quads with an LRU texture cache backed by cross-platform native file decoding (`ImageIO` on macOS, runtime `dlopen` `GdkPixbuf` on Linux, `WIC` on Windows) plus raw RGBA8 upload.
     3. Platform-native HiDPI UTF-8/CJK text rasterization and measurement pass (`CoreText` on macOS, runtime `dlopen` `Pango`/`Cairo` on Linux, `DirectWrite`/`Direct2D` on Windows, sharing `egfx_platform_common.c` and falling back to an embedded bitmap font when OS text services are absent) with an LRU glyph texture cache.
   - Also provides a direct pixel blit engine (`pixels`) activated transparently when `egfx-present-pixels` is called.
3. **Pure-Elisp High-Level Canvas Layer (`lisp/egfx-canvas.el`)**
   - Unifies lifecycle mounting (`:in`), retained item scene graph (`egfx-add`), live auto-routing connectors (`egfx-connect`), declarative `:draggable` / `:hover-style` / `:focus-style`, built-in `:pan` and `:zoom`, Emacs logical focus (`egfx-focus-next`), stateless `egfx-draw`, and demand-driven 0%-idle to 60 FPS animation (`egfx-animate`, `egfx-on-frame`).
   - Automatically selects and upgrades the internal pointer routing policy (`pass-through` -> `hover` -> `capture`) based on declared canvas/item interactivity while keeping keyboard focus in Emacs by default.

## Sibling Native Video Integration

Sibling packages that host an external GPU decoder (such as `etaf-media` with `libmpv`) register once through `egfx-register-native-module` and mount via `(egfx-canvas :in ... :native-renderer 'etaf-mpv :native-args ...)`. No raw C ABI pointers are returned to upper-layer code.

## Invariants

- Static canvases hold zero Emacs timers and zero background CPU.
- Killing the owner buffer or closing the canvas stops all active tweens and `egfx-on-frame` callbacks immediately and frees all OS resources.
- No upper-layer package or example embeds GLSL shaders, C providers, or shared-memory scripts.
