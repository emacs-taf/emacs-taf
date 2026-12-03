# etaf-media Architecture

`etaf-media` isolates native video playback, multimedia subprocesses, and the `libmpv` dynamic module (`native/etaf-video-mpv.*`) out of the core `etaf` runtime package so non-media applications stay pure Emacs Lisp.

## Module Layers

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `lisp/etaf-media-source.el` | Source normalization, `ffprobe` metadata probing, and frame scaling filters | — |
| `lisp/etaf-media-probe.el` | Unified media probing (`image`/`animation`/`video`/`audio`), pure-Elisp header inspection and aspect-preserving grid fitting | `etaf-media-source` |
| `lisp/etaf-media-audio.el` | Optional `ffplay` audio sidecar lifecycle and volume/seek sync | `etaf-media-source` |
| `lisp/etaf-media-mpv.el` | Dynamic module loader (`native/etaf-video-mpv.*`), `egfx` `"etaf-mpv"` C Provider bridge, and cross-platform `libmpv` session controller | `etaf-media-source` (soft-optional `egfx`) |
| `lisp/etaf-media-session.el` | Unified playback state machine coordinating `libmpv` or `ffmpeg` producers, audio sidecar and display timers | `etaf-media-source`, `etaf-media-audio`, `etaf-media-mpv` |
| `lisp/etaf-media-animation.el` | `etaf-animated-image` Component for GIF/WebP playback with shared clock, viewport/occlusion gating, `egfx` GPU hosting and handle controls | `etaf`, `ebox`, `etaf-media-probe`, `etaf-media-mpv` |
| `lisp/etaf-media-video.el` | `etaf-video` Component, handle registry, Kitty/GPU/canvas/image/ASCII presentation, and ETAF driver/hook registration | `etaf`, `ebox`, `etaf-media-session`, `etaf-media-mpv`, `etaf-media-audio`, `etaf-media-source`, `etaf-media-probe`, `etaf-media-animation` |

## Integration Boundaries

- **Hardware GPU hosting via `egfx`**: `etaf-media` keeps `egfx` 100% free of OpenGL while delivering zero-copy hardware video playback through `egfx`'s C Provider ABI (`"etaf-mpv"`).  On macOS (`EGFX_GPU_METAL`), `native/etaf-video-mpv-macos.m` bridges `libmpv`'s `VideoToolbox` hardware decode through a double-buffered ping-pong `IOSurfaceRef` pair directly onto a child `CALayer.contents` inside `egfx`'s host layer (single GPU pass, direct WindowServer scanout, zero second Metal blit pass, zero CPU pixel work, zero link-time `OpenGL.framework` or `Metal.framework` dependency).  On Windows (`EGFX_GPU_D3D11`), `native/etaf-video-mpv.c` uses `libmpv`'s official `MPV_RENDER_API_TYPE_D3D11` (`d3d11va`) directly on `egfx`'s `ID3D11Device` and DXGI swapchain.  On Linux (or older `libmpv`), it falls back to `hwdec=auto-copy` with logical-resolution integer `libswscale` (`sws-allow-zimg=no`) upscaled on `egfx`'s Vulkan/Metal/D3D11 GPU blitter.  When `egfx` is absent, `etaf-media` degrades cleanly to its software `libmpv` TIFF/PPM and `ffmpeg` pipelines.
- **Upward hooks into `etaf`**: `etaf-media-video.el` registers `etaf-video--sync-all-gpu-instances` on `etaf-overlay-sync-functions` so fullscreen and PiP viewport transitions resynchronize hardware GPU layers without `etaf` knowing about video internals.
- **Decoupled UI driver**: `etaf-media-video.el` publishes its video, animation and probe capabilities in `etaf-video-driver`, allowing `etaf-ui` (`etaf-media-viewer` and `etaf-media-card`) to probe media, animate GIF/WebP and play video whenever `etaf-media` is loaded while keeping `etaf-ui` free of any hard dependency on `etaf-media`.
- **Native artifacts**: `native/manifest.json` declares checksummed prebuilt `etaf-video-mpv` dynamic modules (and Windows `libmpv-2.dll`) consumed by `etaf-install`.
