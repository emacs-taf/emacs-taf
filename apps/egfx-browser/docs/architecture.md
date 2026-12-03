# egfx-browser Architecture

`egfx-browser` is a thin Emacs application layered cleanly on top of `egfx`'s GPU-less native child-view container host (`native-container` / `EGFX_GPU_NONE`).

## Layering

1. **`egfx` L0 Pure Native Container Host (`libs/egfx`)**
   - When a provider registers with `vtable->render == NULL`, `egfx` skips GPU device, swapchain, and render-thread creation (`gpu->api == EGFX_GPU_NONE`).
   - Synchronizes window geometry (`window-inside-pixel-edges`, excluding `header-line` and `mode-line`), partial clipping, buffer switches, split-window moves, floating child-frame occlusion holes, and safe focus restoration to Emacs when hidden or destroyed.
   - Exposes the OS child container handle (`NSView` on macOS, `GtkBox` inside `EmacsFixed` on Linux, child `HWND` on Windows) through `host->get_raw_handle` and delivers provider events to Elisp in `<1ms` via `make-pipe-process` + `open_channel`.

2. **Cross-Platform Native WebView Provider (`apps/egfx-browser/native/`)**
   - `egfx_webview_module.c`: Registers the `"egfx-webview"` provider via `egfx-register-native-module` (zero cross-library linking), translates `egfx-native-call` RPCs to the platform C interface (`egfx_webview_internal.h`), and forwards native callbacks as custom events (`nav-changed`, `title-changed`, `new-window`, `focus-changed`, `js-result`, `find-result`).
   - `egfx_webview_macos.m`: `WKWebView` subclass inside `EgfxClipView` with KVO on `title`/`URL`/`loading`/`estimatedProgress`/`canGoBack`/`canGoForward` and `NSWindow.firstResponder`, persistent `WKWebsiteDataStore`, native `WKFindConfiguration`, and `Cmd+C/V/X/A/Z` plus IME-aware `ESC`/`C-g` focus return.
   - `egfx_webview_linux.c`: Runtime `dlopen` of `libwebkit2gtk-4.1.so.0` (fallback `4.0`) + GTK3 + GLib/GObject packed inside `egfx`'s `GtkBox`, shared persistent `WebKitWebContext` + SQLite cookies, `WebKitFindController`, modern/legacy JS evaluation, and `ESC`/`Ctrl+g` focus return.
   - `egfx_webview_win32.c`: Pure C COM Edge `WebView2` loaded via `WebView2Loader.dll` or Windows Registry discovery of `EmbeddedBrowserWebView.dll`, async controller initialization with early-command replay, and `AcceleratorKeyPressed` `ESC`/`Ctrl+g` focus return.

3. **Elisp Application Layer (`apps/egfx-browser/lisp/`, `egfx-browser.el`)**
   - `egfx-browser-backend.el`: Dynamic module discovery/loading, `egfx` registration, and `egfx-canvas` mounting (`:backend 'native-container`, or `'mock` during headless tests).
   - `egfx-browser-app.el`: `egfx-browser-mode`, URL/search normalization, theme-native `header-line-format`, dual-mode focus tracking, navigation/zoom/find/scroll commands, async JS callback table, and graceful non-GUI fallback.

## Invariants

- Zero GPU pipelines, swapchains, or offscreen pixel copies are allocated for browser views.
- Emacs retains OS keyboard focus by default across all backends (`allow_web_focus` starts `false`): programmatic `<input autofocus>` and JavaScript `element.focus()` cannot hijack focus away from Emacs until the user physically clicks the web view or runs `egfx-browser-focus-web`, and entering the Emacs minibuffer always restores OS focus to Emacs.
- Native WebView destruction always detaches observers/handlers and restores keyboard focus to Emacs before freeing memory.
- Upper-layer Elisp code consumes only `egfx`'s public API (`egfx-available-p`, `egfx-register-native-module`, `egfx-canvas`, `egfx-canvas-info`, `egfx-live-p`, `egfx-close`, `egfx-native-call`).
