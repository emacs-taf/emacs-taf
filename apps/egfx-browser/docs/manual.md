# egfx-browser Manual

## Opening Pages

- `M-x egfx-browser-open` prompts in the minibuffer for a URL, local file path, bare domain (`example.com`, `localhost:3000`), or plain search query and opens a new `*Browser: ...*` buffer.
- `(egfx-browser-open-html HTML :title TITLE :base-url BASE-URL)` renders an in-memory HTML document directly in a new browser buffer.
- Clicking a `target="_blank"` link opens the target URL in a new `egfx-browser` buffer automatically.

## Focus Modes

- **`[EMACS]` mode (default)**: Keyboard focus resides in Emacs. All `egfx-browser-mode` single-key commands and normal Emacs chords (`C-x o`, `C-x b`, `M-x`) work directly.
- **`[WEB]` mode**: Click anywhere inside the web page or press `i` / `RET`. Native OS keyboard input, IME composition, web shortcuts, and clipboard (`Cmd+C/V/X/A/Z` on macOS) go straight to the WebView.
- **Returning to `[EMACS]`**: Press `ESC` (when OS IME is not actively composing marked text), press `C-g`, click another Emacs window, or switch buffers.

## Keybindings (`egfx-browser-mode`)

| Key | Command | Description |
| --- | --- | --- |
| `i`, `RET` | `egfx-browser-focus-web` | Focus the native WebView for typing and IME |
| `ESC` | `egfx-browser-focus-emacs` | Return keyboard focus to Emacs |
| `o` | `egfx-browser-goto` | Navigate current buffer to a URL or search query |
| `O` | `egfx-browser-edit-url` | Edit current URL in the minibuffer |
| `t` | `egfx-browser-open` | Open a new browser buffer |
| `l`, `M-<left>` | `egfx-browser-back` | Go back in history |
| `r`, `M-<right>` | `egfx-browser-forward` | Go forward in history |
| `g` | `egfx-browser-reload` | Reload page |
| `S` | `egfx-browser-stop` | Stop loading |
| `n`, `j` / `p`, `k` | `egfx-browser-scroll-down` / `up` | Scroll down / up by `egfx-browser-scroll-step` |
| `SPC` / `DEL`, `S-SPC` | `egfx-browser-scroll-page-down` / `up` | Scroll by one viewport page |
| `<` / `>` | `egfx-browser-scroll-top` / `bottom` | Jump to top / bottom of page |
| `+`, `=` / `-` / `0` | `egfx-browser-zoom-in` / `out` / `reset` | Adjust or reset zoom level |
| `/`, `C-s` / `?`, `C-r` | `egfx-browser-find` / `find-backward` | Search text forward / backward in page |
| `N` / `P` | `egfx-browser-find-next` / `previous` | Jump to next / previous match |
| `C-g` | `egfx-browser-find-clear` | Clear search highlight and return focus to Emacs |
| `w` / `W` | `egfx-browser-copy-url` / `copy-selection` | Copy URL or selected page text to kill ring |
| `&` | `egfx-browser-open-external` | Open current URL in external system browser |
| `q` / `Q` | `egfx-browser-close` / `close-all` | Close current / all browser buffers |

## Configuration

- `egfx-browser-home-url`: Default URL when opening with no target.
- `egfx-browser-search-url-format`: Search template containing `%s`.
- `egfx-browser-profile-directory`: Persistent cookie and storage directory.
- `egfx-browser-zoom-step`: Zoom step per keypress (default `0.1`).
- `egfx-browser-scroll-step`: Scroll step in CSS pixels (default `80`).
- `egfx-browser-external-browser-function`: Custom URL opener for `&` (defaults to `browse-url`).

## Troubleshooting

Run `M-x egfx-browser-doctor` to inspect:

- Whether `egfx` reports `:native-container` ready in the current GUI frame.
- Whether `egfx-browser-webview.{dylib,so,dll}` is built and loaded.
- Which OS WebView engine (`wkwebview`, `webkitgtk`, `webview2`) is active.

In terminal (TTY) frames or when the native module is absent, `egfx-browser-open` displays a diagnostic buffer with build instructions and still supports `&` (open externally) and `q` (close).
