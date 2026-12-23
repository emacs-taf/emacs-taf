# etaf-gpu Architecture

`etaf-gpu` is a Ring 3 core package depending on `etaf` and `ebox`, with optional runtime loading of `egfx`.

## Renderer Registration

When loaded, `lisp/etaf-gpu-backend.el` registers two renderer drivers through ETAF's `etaf-register-renderer` port:

- `gpu` (`:auto-p t`): activates on graphical frames when `egfx` GPU rendering is available.
- `gpu-mock`: activates headless EGFX mock surfaces for testing.

## Surface Lifecycle and Resource Cleanup

- Root swaps caused by opening or closing named overlays preserve the active GPU surface when the Runtime's `preserving-surface` extension flag is set, enabling incremental scene reconciliation without surface teardown.
- Temporary SVG/image rasterization files created under `etaf-gpu--image-cache-dir` are reference-counted per GPU state and unlinked automatically on unmount.
- `rsvg-convert` is located exclusively via `(executable-find "rsvg-convert")`.
- `etaf-gpu-host-pixel-bounds` computes frame-relative pixel rectangles for embedded GPU hosts without reading buffer text.
