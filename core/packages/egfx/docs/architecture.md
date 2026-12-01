# egfx Architecture

`egfx` is packaged as a single Emacs Lisp package with strict internal layering. Upper-layer callers see only the pure-Elisp `egfx-canvas` public API declared in `egfx.el`; native C/GPU/compositor details never leak across the package boundary.

## Internal Layers

1. **L0 Native Host Microkernel (`native/core/`, `lisp/egfx-{core,anchor,fallback,occlusion,input,sync,surface}.el`)**
   - Manages OS compositor child views (macOS Cocoa/CAOpenGLLayer, Linux X11/Wayland EGL, Windows Win32/WGL), viewport clipping on partial scrolling, transparent alpha, Z-order stacking, native pointer cursors, and real-time floating child-frame occlusion hole-punching.
   - Caches module-global Lisp symbol references (`g_syms`) once during `emacs_module_init` for zero-intern FFI vector conversion, copies unibyte byte strings in bulk via `copy_string_contents`, and caches normalized RGBA floats and packed RGBA8 `u32` colors in Elisp.
   - Delivers native pointer, scroll, pinch, and optional raw key events into Emacs with `<1ms` latency via `make-pipe-process` + `env->open_channel` (zero polling timers).
   - Provides non-GPU fallback backends (`emacs-canvas`, `image`, `kitty`, `halfblock`, `ascii`, `mock`).
2. **L1 Built-In GPU Rendering Engine (`native/providers/`, `lisp/egfx-2d.el`, `lisp/egfx-scene.el`)**
   - Compiles strictly against `native/include/egfx_abi.h` (never `core/` headers or `emacs-module.h`).
   - Supports two submission paths on a shared GPU pipeline:
     - **Retained native scene (`scene-apply`)**: packs incremental deltas in a single Elisp `cl-case` pass using compact RGBA8-`u32` binary opcodes (`:box`, `:shadow`, `:text`) plus general shape/group/image opcodes, maintains O(1) ID-addressed group and item hash tables in C, and separates three dirty tiers:
       - **Transform-only (`xform_gen`)**: resolves hierarchical group transforms, opacity, and intersected clips in O(groups) and updates the GPU `u_groups` (`2 × G` `RGBA32F`) texture via `glTexSubImage2D` with zero item traversal or `qsort`.
       - **In-place item patch (`patch_gen`)**: when an existing item keeps its `(group_id, z, order, kind)`, patches only its single `u_cmds` row (`9 × 1` `glTexSubImage2D`) or `gl_labels`/`gl_images` slot in O(patches) with zero full rebuild.
       - **Structural rebuild (`structure_gen`)**: sorts visible items into contiguous Z-layer slices, uploads `u_cmds` (`9 × N` `RGBA32F`) with power-of-two capacity reuse, and records each item's GL slot (`gl_idx`) for subsequent O(1) patches.
     - **Immediate draw list (`submit-frame`)**: packs shapes, labels, and file-based images into one FFI call per frame and caches cloned images/labels on the GL side across identical-generation repaints (falling back to staged `add-image` for raw RGBA byte uploads).
   - Renders three hardware-accelerated passes per Z-layer slice with cached uniform locations and viewport/clip frustum culling:
     1. Instanced SDF anti-aliased 2D vector draw call (`u_cmds` + `u_groups`, supporting boxes, rounded boxes, analytical drop shadows, circles, lines, polylines, cubic Beziers, triangles, triangulated polygons, arcs/pies, linear and radial gradients, and per-item/group scissor clips).
     2. GPU-textured rounded image quads with an LRU texture cache backed by cross-platform native file decoding (`ImageIO` on macOS, runtime `dlopen` `GdkPixbuf` on Linux, `WIC` on Windows) plus raw RGBA8 upload.
     3. Instanced HiDPI UTF-8/CJK text pass (`u_lcmds` `4 × M` `RGBA32F`, `glDrawArraysInstanced`) backed by a `2048 × 2048` shelf-packed RGBA8 glyph atlas with `atlas_epoch` reset recovery, pre-atlas conservative culling, and platform-native rasterization/measurement (`CoreText` on macOS, runtime `dlopen` `Pango`/`Cairo` on Linux, `DirectWrite`/`Direct2D` on Windows, sharing `egfx_platform_common.c` and falling back to an embedded bitmap font when OS text services are absent).
   - Also provides a direct pixel blit engine (`pixels`) activated transparently when `egfx-present-pixels` is called, using double-buffered staging pointer swap and `glTexSubImage2D` texture reuse when dimensions match.
3. **Pure-Elisp High-Level Canvas Layer (`lisp/egfx-canvas.el`)**
   - Unifies lifecycle mounting (`:in`), retained item scene graph (`egfx-add`), live auto-routing connectors (`egfx-connect`), declarative `:draggable` / `:hover-style` / `:focus-style`, built-in `:pan` and `:zoom`, Emacs logical focus (`egfx-focus-next`), stateless `egfx-draw`, and demand-driven 0%-idle to 60 FPS animation (`egfx-animate`, `egfx-on-frame`).
   - Automatically selects and upgrades the internal pointer routing policy (`pass-through` -> `hover` -> `capture`) based on declared canvas/item interactivity while keeping keyboard focus in Emacs by default.

## Sibling Native Video Integration

Sibling packages that host an external GPU decoder (such as `etaf-media` with `libmpv`) register once through `egfx-register-native-module` and mount via `(egfx-canvas :in ... :native-renderer 'etaf-mpv :native-args ...)`. No raw C ABI pointers are returned to upper-layer code.

## Invariants

- Static canvases hold zero Emacs timers and zero background CPU.
- Killing the owner buffer or closing the canvas stops all active tweens and `egfx-on-frame` callbacks immediately and frees all OS resources.
- No upper-layer package or example embeds GLSL shaders, C providers, or shared-memory scripts.
