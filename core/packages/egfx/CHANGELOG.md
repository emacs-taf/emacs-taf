# Changelog

All notable changes to `egfx` are documented in this file.

## [Unreleased]

### Added

- Standalone zero-ETAF-dependency `egfx` package targeting GNU Emacs 29.1+.
- Cross-platform `egfx-core` dynamic module with macOS Cocoa/CoreAnimation, Linux X11/Wayland EGL, Windows Win32/WGL, and non-desktop stub hosts.
- Versioned C Provider ABI (`native/include/egfx_abi.h`) exposed via `egfx-abi-handle` without cross-library linking.
- Built-in `pixels`, `shader` (GLSL 330 core / Shadertoy-compatible with hot reload), `draw` (GPU SDF 2D vector pipeline plus software fallback), and `shm` (triple-buffered shared memory frame ring) channels.
- Unified anchor system (`overlay`, `region`, `window`, `frame`, `custom`), occlusion hole-punching and zero-disk memory snapshot fallback, three-level input routing, Emacs 32 `:type 'canvas` bridge, and deterministic `mock` backend for batch tests.

### Changed

- Modernized OS compositor and GPU backends across all three desktop platforms:
  - **macOS**: Migrated built-in `egfx-2d` and `pixels` providers and `egfx_host_macos.m` to native Metal (`CAMetalLayer` + MSL + triple-buffered shared `MTLBuffer`/texture rings + synchronous `RGBA8Unorm` offscreen readback), removing hard-linked `OpenGL.framework` and `-Wno-deprecated-declarations`; added a zero-link runtime `dlopen` OpenGL compatibility fallback for external OpenGL-only providers (such as `etaf-mpv`), modernized AppKit cursor tracking (`NSTrackingCursorUpdate` / `cursorUpdate:`), switched CoreGraphics bitmaps to `kCGColorSpaceSRGB`, and enabled `(egfx-available-p 'metal)`.
  - **Linux**: Added runtime `dlopen` GTK4 (`libgtk-4.so.1`, `GListModel`, `GdkSurface`) support alongside GTK3, switched Wayland protocol marshaling to prefer `wl_proxy_marshal_flags` with legacy fallback, preferred GLVND `libOpenGL.so.0` before `libGL.so.1`, and requested EGL OpenGL 3.3 Core with 3.2 Core fallback.
  - **Windows**: Added process-once WGL ARB bootstrap (`wglChoosePixelFormatARB`, `wglCreateContextAttribsARB` 3.3/3.2 Core, `wglSwapIntervalEXT`) and runtime `GetDpiForWindow` Per-Monitor DPI scaling snap.
- Retained GPU scene and immediate 2D pipeline (`egfx-2d` / `egfx-scene` / `egfx-core` / `pixels`): GPU `u_groups` transform texture, compact RGBA8-`u32` delta opcodes with single-pass `cl-case` scene packing, O(1) in-place GL item patching, instanced GPU text batching (`u_lcmds` + `atlas_epoch` guard) with viewport/clip frustum culling, single-call `submit-frame` with GL-side immediate label/image caching, module-level cached FFI symbol refs, and double-buffered `pixels` staging with `glTexSubImage2D` reuse.

### Fixed

- **Windows**: Resolved `_write`/`_close` for `env->open_channel` pipe descriptors dynamically from `emacs.exe`'s own PE-imported CRT (`msvcrt.dll` or `ucrtbase.dll`), preventing `0xc0000409` fast-fail crashes when module and host Emacs use different CRTs.
- **Linux**: Synchronized Cairo font options, 96 DPI resolution, and `round_glyph_positions = 0` onto the Pango rasterization context (plus negative `ink.x` left padding), eliminating right-edge clipping on long mixed CJK/ASCII strings.
- **OpenGL 2D text atlas**: Zero-initialized the 2048x2048 RGBA8 glyph atlas texture on create/reset and widened shelf gutters to 2 px, preventing 1 px uninitialized VRAM bleed under `GL_LINEAR` filtering.
