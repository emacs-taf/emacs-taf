# Changelog

All notable changes to `egfx-browser` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed
- Windows Edge WebView2: fixed swapped `ICoreWebView2Vtbl` `DocumentTitle` / `DocumentTitleChanged` slots, rejected multi-method COM infrastructure IIDs (`IMarshal`, `IInspectable`, `IDispatch`, `IAgileObject`, etc.) in `QueryInterface`, and bridged Emacs Windows GUI/Lisp threads with `AttachThreadInput` during focus transfers.

### Added
- Native cross-platform WebView browser inside Emacs built on `egfx` pure native containers (`EGFX_GPU_NONE`): macOS `WKWebView`, Linux `WebKitGTK` (runtime `dlopen`), and Windows Edge `WebView2` (pure C COM + runtime discovery).
- Single-buffer-per-page workflow with a compact `header-line-format` leaving Emacs `mode-line` intact, dual-mode Emacs/Web keyboard focus (`i`/`RET` to focus WebView, `ESC`/`C-g` to return to Emacs), native OS IME and clipboard support, URL/search navigation, zoom, in-page find, async JavaScript evaluation, persistent cookies, and `target="_blank"` new-buffer handling.
