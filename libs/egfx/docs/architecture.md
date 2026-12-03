# egfx Architecture

`egfx` is packaged as a single Emacs Lisp package with strict internal layering. Upper-layer callers see only the pure-Elisp `egfx-canvas` public API declared in `egfx.el`; native C/GPU/compositor details never leak across the package boundary.

## Internal Layers

1. **L0 Native Host Microkernel (`native/core/`, `lisp/egfx-{core,anchor,fallback,occlusion,input,sync,surface}.el`)**
   - Manages OS compositor child views with modern native GPU APIs across all three desktop platforms (zero OpenGL / WGL / EGL):
     - **macOS**: Cocoa `CAMetalLayer` backed by Metal (`egfx_host_macos.m`), modern `NSTrackingCursorUpdate` / `cursorUpdate:` cursor tracking, burst-coalesced presentation, and `CAShapeLayer` even-odd occlusion hole masking.
     - **Windows**: Win32 child `HWND` backed by a shared Direct3D 11 device (with automatic WARP fallback), DXGI Flip-Model swapchains composited through DirectComposition (`egfx_host_win32.c`, dynamically loading `dcomp.dll` with HWND swapchain fallback), `GetDpiForWindow` Per-Monitor DPI ratio snapping, and `SetWindowRgn` clipping/holes.
     - **Linux**: X11/Wayland Vulkan 1.0+ WSI (`egfx_host_linux.c`, zero-`-dev`-header runtime `dlopen("libvulkan.so.1")` via `native/include/egfx_vk_mini.h`), 32-bit ARGB TrueColor X11 visual + `XShape` clipping/holes, Wayland desynchronized `wl_subsurface` via `wl_proxy_marshal_flags`, and both GTK4 (`GListModel`/`GdkSurface`) and GTK3 (`GdkWindow`) window discovery.
   - Handles viewport clipping on partial scrolling, premultiplied transparent alpha, Z-order stacking, native pointer cursors, and real-time floating child-frame occlusion hole-punching.
   - Caches module-global Lisp symbol references (`g_syms`) once during `emacs_module_init` for zero-intern FFI vector conversion, copies unibyte byte strings in bulk via `copy_string_contents`, and caches normalized RGBA floats and packed RGBA8 `u32` colors in Elisp.
   - Delivers native pointer, scroll, pinch, and optional raw key events into Emacs with `<1ms` latency via `make-pipe-process` + `env->open_channel` (zero polling timers).
   - Provides non-GPU fallback backends (`emacs-canvas`, `image`, `kitty`, `halfblock`, `ascii`, `mock`).
2. **L1 Built-In GPU Rendering Engine (`native/providers/`, `lisp/egfx-2d.el`, `lisp/egfx-scene.el`)**
   - Compiles strictly against `native/include/egfx_abi.h` (never `core/` headers or `emacs-module.h`).
   - Built-in `egfx-2d` and `pixels` providers are 100% platform-neutral C and target a single internal `egfx_gpu_*` contract implemented natively per OS:
     - **macOS (`egfx_metal_macos.m`)**: Metal (MSL), process-wide cached `MTLLibrary` and pipeline states, triple-buffered shared `MTLBuffer` rings with O(1) patch replay, and synchronous `RGBA8Unorm` offscreen snapshots.
     - **Windows (`egfx_d3d11_win32.c`)**: Direct3D 11 (HLSL SM 5.0 compiled once via runtime `d3dcompiler_47.dll`), dynamic `StructuredBuffer<float4>` uploads, automatic DXGI `ResizeBuffers` / `Present`, and synchronous `D3D11_USAGE_STAGING` RGBA8 readback.
     - **Linux (`egfx_vulkan_linux.c`)**: Vulkan 1.0+ with offline-compiled SPIR-V (`native/shaders/*.{vert,frag}` -> `providers/egfx_vk_spv.h`), double-buffered persistently-mapped SSBOs, optimal-tiling staged texture uploads, automatic swapchain recreation, and synchronous `vkCmdCopyImageToBuffer` RGBA8 readback.
   - Supports two submission paths on a shared GPU pipeline:
     - **Retained native scene (`scene-apply`)**: packs incremental deltas in a single Elisp `cl-case` pass using compact RGBA8-`u32` binary opcodes (`:box`, `:shadow`, `:text`) plus general shape/group/image opcodes, maintains O(1) ID-addressed group and item hash tables in C, and separates three dirty tiers:
       - **Transform-only (`xform_gen`)**: resolves hierarchical group transforms, opacity, and intersected clips in O(groups) and updates the GPU group transform buffer (`2 × G` `vec4`) with zero item traversal or `qsort`.
       - **In-place item patch (`patch_gen`)**: when an existing item keeps its `(group_id, z, order, kind)`, patches only its single shape row (`9 × vec4`) or label/image slot in O(patches) with zero full rebuild.
       - **Structural rebuild (`structure_gen`)**: sorts visible items into contiguous Z-layer slices, uploads shape rows with power-of-two capacity reuse, and records each item's GPU slot (`gl_idx`) for subsequent O(1) patches.
     - **Immediate draw list (`submit-frame`)**: packs shapes, labels, and file-based images into one FFI call per frame and caches cloned images/labels on the GPU side across identical-generation repaints (falling back to staged `add-image` for raw RGBA byte uploads).
   - Renders three hardware-accelerated passes per Z-layer slice with viewport/clip frustum culling:
     1. Instanced SDF anti-aliased 2D vector draw call (supporting boxes, rounded boxes, analytical drop shadows, circles, lines, polylines, cubic Beziers, triangles, triangulated polygons, arcs/pies, linear and radial gradients, and per-item/group scissor clips).
     2. GPU-textured rounded image quads with an LRU texture cache backed by cross-platform native file decoding (`ImageIO` with sRGB color space on macOS, runtime `dlopen` `GdkPixbuf` on Linux, `WIC` on Windows) plus raw RGBA8 upload.
     3. Instanced HiDPI UTF-8/CJK text pass backed by a `2048 × 2048` shelf-packed RGBA8 glyph atlas with `atlas_epoch` reset recovery, pre-atlas conservative culling, and platform-native rasterization/measurement (`CoreText` with sRGB color space on macOS, runtime `dlopen` `Pango`/`Cairo` on Linux, `DirectWrite`/`Direct2D` on Windows, sharing `egfx_platform_common.c` and falling back to an embedded bitmap font when OS text services are absent).
   - Also provides a direct pixel blit engine (`pixels`) and an L0 staged pixel blitter (for external providers such as `etaf-mpv`), both backed by the same native Metal / Direct3D 11 / Vulkan `egfx_gpu_px_*` pipeline with zero-malloc pointer-swapped staging.
3. **Pure-Elisp High-Level Canvas Layer (`lisp/egfx-canvas.el`)**
   - Unifies lifecycle mounting (`:in`), retained item scene graph (`egfx-add`), live auto-routing connectors (`egfx-connect`), declarative `:draggable` / `:hover-style` / `:focus-style`, built-in `:pan` and `:zoom`, Emacs logical focus (`egfx-focus-next`), stateless `egfx-draw`, and demand-driven 0%-idle to 60 FPS animation (`egfx-animate`, `egfx-on-frame`).
   - Automatically selects and upgrades the internal pointer routing policy (`pass-through` -> `hover` -> `capture`) based on declared canvas/item interactivity while keeping keyboard focus in Emacs by default.

## Sibling Native Integration

Sibling packages that host an external native renderer or OS child view register once through `egfx-register-native-module` and mount via `(egfx-canvas :in ... :native-renderer '<provider> :native-args ... :on-native-event ...)`:

- **GPU-backed providers** (such as `etaf-media` with `libmpv`): supply `vtable->render` and run inside the GPU host (`native-gpu`).
- **Pure native child-view containers** (such as `etaf-browser` hosting macOS `WKWebView`, Linux `WebKitGTK`, or Windows `WebView2`): set `vtable->render = NULL`, mount on the `'native-container` backend (`EGFX_GPU_NONE`), allocate zero GPU/swapchain/render-thread resources, obtain the OS container view handle (`NSView`, `GtkBox`, or `HWND`) via `host->get_raw_handle`, communicate synchronously through `egfx-native-call`, and emit `<1ms` pipe events to `:on-native-event`.

No raw C ABI pointers are returned to upper-layer code.

## Invariants

- Static canvases hold zero Emacs timers and zero background CPU.
- Killing the owner buffer or closing the canvas stops all active tweens and `egfx-on-frame` callbacks immediately and frees all OS resources.
- No upper-layer package or example embeds shader source, C providers, or shared-memory scripts.
