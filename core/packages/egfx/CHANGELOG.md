# Changelog

All notable changes to `egfx` are documented in this file.

## [Unreleased]

### Added

- Standalone zero-ETAF-dependency `egfx` package targeting GNU Emacs 29.1+.
- Cross-platform `egfx-core` dynamic module with macOS Cocoa/CoreAnimation, Linux X11/Wayland EGL, Windows Win32/WGL, and non-desktop stub hosts.
- Versioned C Provider ABI (`native/include/egfx_abi.h`) exposed via `egfx-abi-handle` without cross-library linking.
- Built-in `pixels`, `shader` (GLSL 330 core / Shadertoy-compatible with hot reload), `draw` (GPU SDF 2D vector pipeline plus software fallback), and `shm` (triple-buffered shared memory frame ring) channels.
- Unified anchor system (`overlay`, `region`, `window`, `frame`, `custom`), occlusion hole-punching and zero-disk memory snapshot fallback, three-level input routing, Emacs 32 `:type 'canvas` bridge, and deterministic `mock` backend for batch tests.
