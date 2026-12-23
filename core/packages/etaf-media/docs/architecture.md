# etaf-media Architecture

`etaf-media` owns native video/audio playback, multimedia probing, hardware GPU video hosting (`libmpv` + `egfx`), floating Picture-in-Picture (`etaf-pip-*`), two-tier fullscreen (`etaf-fullscreen-*`), the floating media viewer/browser (`etaf-media-viewer`, `etaf-media-open`), and inline media cards (`etaf-media-card`), keeping `etaf` free of media engines and subprocess logic while remaining decoupled from higher-level UI catalogs.

## Module Layers

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/etaf-media-source.el` | Source normalization, `ffprobe` metadata probing, and frame scaling filters | — |
| `lisp/etaf-media-probe.el` | Unified media probing (`image`/`animation`/`video`/`audio`), pure-Elisp header inspection, async cached audio ID3/cover and video poster extraction, and aspect-preserving grid fitting | `etaf-media-source` |
| `lisp/etaf-media-audio.el` | `ffplay` video audio sidecar and unified standalone pure-audio playback controller (`libmpv` + `ffplay` fallback with single-active-audio mutex) | `etaf-media-source` |
| `lisp/etaf-media-mpv.el` | Dynamic module loader (`native/etaf-video-mpv.*`), `egfx` `"etaf-mpv"` C Provider bridge, and cross-platform `libmpv` session controller | `etaf-media-source` (soft-optional `egfx`) |
| `lisp/etaf-media-session.el` | `ffmpeg`/`ffplay` subprocess playback state machine coordinating frame producers, audio sidecar and display timers | `etaf-media-source`, `etaf-media-audio` |
| `lisp/etaf-media-animation.el` | `etaf-animated-image` Component for GIF/WebP playback with shared clock, viewport/occlusion gating, `egfx` GPU hosting and handle controls | `etaf`, `ebox`, `etaf-media-probe`, `etaf-media-mpv` |
| `lisp/etaf-media-video.el` | `etaf-video` Component, handle registry, Kitty/GPU/image/ASCII presentation, and overlay sync hook registration | `etaf`, `ebox`, `etaf-media-session`, `etaf-media-mpv`, `etaf-media-audio`, `etaf-media-source`, `etaf-media-probe`, `etaf-media-animation` |
| `lisp/etaf-media-pip.el` | Floating Picture-in-Picture host (`etaf-pip-*`) delegating graphical child frames to the `pip-frame` Portal host | `etaf`, `ebox` |
| `lisp/etaf-media-fullscreen.el` | Two-tier reactive buffer/frame fullscreen lifecycle (`etaf-fullscreen-*`) with mode-line and window-configuration restore | `etaf`, `ebox` |
| `lisp/etaf-media-controls.el` | Self-contained headless interactive scrub slider (`etaf-media--scrubber`) and Unicode icon helpers (`etaf-media--icon`, `etaf-media--toggle-icon`) with optional `:controls` renderer hooks | `etaf` |
| `lisp/etaf-media-viewer.el` | Floating media viewer Component (`etaf-media-viewer`) and standalone folder/file browser (`etaf-media-open`) delegating child frames to the `child-frame` Portal host | `etaf`, `etaf-media-controls`, `etaf-media-probe`, `etaf-media-audio`, `etaf-media-animation`, `etaf-media-video` |
| `lisp/etaf-media-card.el` | Inline media player and gallery card Component (`etaf-media-card`) for images, GIF/WebP, inline video and audio | `etaf`, `etaf-media-controls`, `etaf-media-probe`, `etaf-media-audio`, `etaf-media-animation`, `etaf-media-video`, `etaf-media-viewer` |

## Integration Boundaries

- **Hardware GPU hosting via `egfx`**: `etaf-media` keeps `egfx` 100% free of OpenGL while delivering zero-copy hardware video playback through `egfx`'s C Provider ABI (`"etaf-mpv"`).  On macOS (`EGFX_GPU_METAL`), `native/etaf-video-mpv-macos.m` bridges `libmpv`'s `VideoToolbox` hardware decode through a double-buffered ping-pong `IOSurfaceRef` pair directly onto a child `CALayer.contents` inside `egfx`'s host layer (single GPU pass, direct WindowServer scanout, zero second Metal blit pass, zero CPU pixel work, zero link-time `OpenGL.framework` or `Metal.framework` dependency).  On Windows (`EGFX_GPU_D3D11`), `native/etaf-video-mpv.c` uses `libmpv`'s official `MPV_RENDER_API_TYPE_D3D11` (`d3d11va`) directly on `egfx`'s `ID3D11Device` and DXGI swapchain.  On Linux (or older `libmpv`), it falls back to `hwdec=auto-copy` with logical-resolution integer `libswscale` (`sws-allow-zimg=no`) upscaled on `egfx`'s Vulkan/Metal/D3D11 GPU blitter.  When `egfx` is absent, `etaf-media` degrades cleanly to its software `libmpv` TIFF/PPM and `ffmpeg` pipelines.
- **Unified Portal hosts**: `etaf-media-viewer.el` queries `(etaf-portal-host 'child-frame)` for centered graphical lightboxes and `etaf-media-pip.el` queries `(etaf-portal-host 'pip-frame)` for pooled PiP child frames.  Optional host providers such as `etaf-posframe` register on `etaf-portal-register-host`; when absent, `etaf-media` degrades cleanly to in-buffer overlays or standard Emacs frames.
- **Overlay sync and player handoff**: `etaf-media-video.el` registers `etaf-video--sync-all-gpu-instances` on `etaf-overlay-sync-functions` so fullscreen and PiP viewport transitions resynchronize hardware GPU layers without `etaf` knowing about video internals.  External player handoff uses `etaf-media-open-video-function`, registered by player applications such as `etaf-video-player`, eliminating upward dependencies from `etaf-media` or document apps onto application packages.
- **Native artifacts**: `native/manifest.json` declares checksummed prebuilt `etaf-video-mpv` dynamic modules (and Windows `libmpv-2.dll`) consumed by `etaf-install`.
