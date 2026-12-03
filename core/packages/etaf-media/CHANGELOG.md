# Changelog

All notable changes to `etaf-media` are documented in this file.

## [Unreleased]

### Changed

- Removed legacy OpenGL / WGL / EGL code paths from `etaf-video-mpv` and routed hardware GPU video through `egfx` native surfaces.
- Replaced the double-pass Metal bridge on macOS with single-pass double-buffered `IOSurface` presentation directly on a child `CALayer`, cutting 4K 60fps GPU usage from ~48.5% to ~6.1% with zero-frame-work early-out while paused.
- Added official Windows Direct3D 11 (`MPV_RENDER_API_TYPE_D3D11`) hardware rendering and tuned software fallback and default GPU scaling filters (`bilinear`, `dither=no`, `rgba8`) for low CPU/GPU overhead.

## [0.1.0] - 2026-11-28

### Added

- Extracted native video playback (`etaf-video` Component, source probing, audio sidecar, `libmpv` / `ffmpeg` playback sessions, hardware GPU overlay layers and `native/manifest.json`) from `etaf` into the standalone `etaf-media` core package.
- Registered GPU overlay synchronization via `etaf-overlay-sync-functions` and UI viewer integration via `etaf-video-driver`.
