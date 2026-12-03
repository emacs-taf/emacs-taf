# etaf-browser Manual

## Opening Pages

- `M-x etaf-browser-open` prompts in the minibuffer for a URL, local file path, bare domain (`example.com`, `localhost:3000`), or plain search query and opens a new `*Browser: ...*` buffer.
- `(etaf-browser-open-html HTML :title TITLE :base-url BASE-URL)` renders an in-memory HTML document directly in a new browser buffer.
- Clicking a `target="_blank"` link opens the target URL in a new `etaf-browser` buffer automatically.

## Focus Modes

- **`[EMACS]` mode (default)**: Keyboard focus resides in Emacs. All `etaf-browser-mode` single-key commands and normal Emacs chords (`C-x o`, `C-x b`, `M-x`) work directly.
- **`[WEB]` mode**: Click anywhere inside the web page or press `i` / `RET`. Native OS keyboard input, IME composition, web shortcuts, and clipboard (`Cmd+C/V/X/A/Z` on macOS) go straight to the WebView.
- **Returning to `[EMACS]`**: Press `ESC` (when OS IME is not actively composing marked text), press `C-g`, click another Emacs window, or switch buffers.

## Keybindings (`etaf-browser-mode`)

| Key | Command | Description |
| --- | --- | --- |
| `i`, `RET` | `etaf-browser-focus-web` | Focus the native WebView for typing and IME |
| `ESC` | `etaf-browser-focus-emacs` | Return keyboard focus to Emacs |
| `o` | `etaf-browser-goto` | Navigate current buffer to a URL or search query |
| `O` | `etaf-browser-edit-url` | Edit current URL in the minibuffer |
| `t` | `etaf-browser-open` | Open a new browser buffer |
| `l`, `M-<left>` | `etaf-browser-back` | Go back in history |
| `r`, `M-<right>` | `etaf-browser-forward` | Go forward in history |
| `g` | `etaf-browser-reload` | Reload page |
| `S` | `etaf-browser-stop` | Stop loading |
| `n`, `j` / `p`, `k` | `etaf-browser-scroll-down` / `up` | Scroll down / up by `etaf-browser-scroll-step` |
| `SPC` / `DEL`, `S-SPC` | `etaf-browser-scroll-page-down` / `up` | Scroll by one viewport page |
| `<` / `>` | `etaf-browser-scroll-top` / `bottom` | Jump to top / bottom of page |
| `+`, `=` / `-` / `0` | `etaf-browser-zoom-in` / `out` / `reset` | Adjust or reset zoom level |
| `/`, `C-s` / `?`, `C-r` | `etaf-browser-find` / `find-backward` | Search text forward / backward in page |
| `N` / `P` | `etaf-browser-find-next` / `previous` | Jump to next / previous match |
| `C-g` | `etaf-browser-find-clear` | Clear search highlight and return focus to Emacs |
| `w` / `W` | `etaf-browser-copy-url` / `copy-selection` | Copy URL or selected page text to kill ring |
| `&` | `etaf-browser-open-external` | Open current URL in external system browser |
| `q` / `Q` | `etaf-browser-close` / `close-all` | Close current / all browser buffers |

## Configuration

- `etaf-browser-home-url`: Default URL when opening with no target.
- `etaf-browser-search-url-format`: Search template containing `%s`.
- `etaf-browser-profile-directory`: Persistent cookie and storage directory.
- `etaf-browser-zoom-step`: Zoom step per keypress (default `0.1`).
- `etaf-browser-scroll-step`: Scroll step in CSS pixels (default `80`).
- `etaf-browser-external-browser-function`: Custom URL opener for `&` (defaults to `browse-url`).

## Troubleshooting

Run `M-x etaf-browser-doctor` to inspect:

- Whether `egfx` reports `:native-container` ready in the current GUI frame.
- Whether `etaf-browser-webview.{dylib,so,dll}` is built and loaded.
- Which OS WebView engine (`wkwebview`, `webkitgtk`, `webview2`) is active.

In terminal (TTY) frames or when the native module is absent, `etaf-browser-open` displays a diagnostic buffer with build instructions and still supports `&` (open externally) and `q` (close).
