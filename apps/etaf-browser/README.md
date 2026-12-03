# etaf-browser

Minimalist cross-platform native GUI web browser inside GNU Emacs 29.1+.

`etaf-browser` mounts each operating system's built-in multi-process browser engine directly inside an Emacs window through `egfx`'s GPU-less native container host (`native-container` / `EGFX_GPU_NONE`) — zero CEF bundling, zero Emacs binary patching, and zero pixel-copy overhead:

- **macOS**: `WKWebView` (`WebKit.framework`)
- **Linux**: `WebKitGTK` (`libwebkit2gtk-4.1.so.0` loaded at runtime via `dlopen`, zero `-dev` headers; works on PGTK Wayland, PGTK X11, and X11-GTK3)
- **Windows**: Microsoft Edge `WebView2` (pure C COM with runtime loader / Registry discovery; zero SDK headers)

## Features

- **One Emacs buffer per page**: standard `C-x b`, `C-x 2`, `C-x 3`, `C-x o`, and `q` workflows manage tabs and split views naturally.
- **Emacs-first dual-mode focus**: keyboard focus stays in Emacs by default (`[EMACS]`) for scrolling, navigation, search, and window switching. Click into the page or press `i` / `RET` to enter native `[WEB]` mode with native OS IME, smooth scrolling, hardware video, and clipboard (`Cmd+C/V/X/A/Z` on macOS). Press `ESC` (outside IME composition) or `C-g` to return focus to Emacs immediately.
- **Minimal chrome**: a single compact `header-line` displays focus state, history arrows, loading progress, title, URL, zoom, and find status while leaving Emacs's `mode-line` intact.
- **Persistent sessions**: cookies and site storage persist in `etaf-browser-profile-directory`.
- **Automatic `target="_blank"` handling**: popup links open cleanly in a new `etaf-browser` buffer.

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:etaf-browser -->
> `etaf-browser` is currently incubating in the monorepo. Install from a source checkout of [`emacs-taf/emacs-taf`](https://github.com/emacs-taf/emacs-taf) (or [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) + this package):

```elisp
(dolist (pkg '("egfx"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-browser")
(require 'etaf-browser)
```
<!-- END:GENERATED:pkg-install-en:etaf-browser -->

## Prerequisites & Build

1. Build `egfx`'s native module:
   ```sh
   make -C core/packages/egfx/native
   ```
2. Build `etaf-browser`'s native WebView module:
   ```sh
   make -C apps/etaf-browser/native
   ```
   - macOS: Xcode Command Line Tools (`WebKit.framework` is built into macOS).
   - Linux: runtime `libwebkit2gtk-4.1-0` (or `libwebkit2gtk-4.0-37`) and GTK3 Emacs; no `-dev` headers required.
   - Windows: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).

## Quick Start

```elisp
(require 'etaf-browser)
(etaf-browser-open "https://example.com")
```

Run `M-x etaf-browser-doctor` to inspect native module and engine readiness.

## Documentation

- [User Manual](docs/manual.md) — keybindings, configuration, workflows, and troubleshooting.
- [Architecture](docs/architecture.md) — layering, `egfx` native container protocol, and platform backends.
- [中文说明](README.zh-CN.md)
