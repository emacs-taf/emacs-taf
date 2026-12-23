# etaf-term

Fast, minimalist, native-feel terminal emulator for Emacs built on
`libghostty-vt` and the ETAF ecosystem.

## Capabilities

- **Pure terminal surface**: Single tab / single pane fills 100% of the window
  with zero sidebars, zero toolbars, and zero visual clutter — indistinguishable
  from an external terminal while inheriting your Emacs theme and mode-line.
- **Native `libghostty-vt` VT engine**: Runs PTY I/O and VT parsing on a
  dedicated background worker thread, wakes Emacs over a local Unix socket,
  and patches only dirty terminal rows at up to 60 Hz through retained per-row
  `etaf-ref` hosts (TrueColor 24-bit, CJK wide glyphs, Alt-Screen TUI apps,
  Kitty Keyboard Protocol, DEC 2026 synchronized output, 20,000-line scrollback).
- **Native terminal keyboard & mouse**: Direct typing (including uppercase,
  UTF-8/CJK IME, `RET`, `TAB`, `Backspace`, `M-Backspace`, arrows, `Home`/`End`,
  `C-a`..`C-z`, `M-b`/`M-f`, bracketed paste, and mouse-wheel scroll / TUI SGR
  wheel forwarding).
- **Silent ETAF ecosystem integration**:
  - Multi-host embedding: standalone buffer (`etaf-term-open`), project root
    (`etaf-term-project`), bottom drop-down (`etaf-term-popup`), `etaf-desktop`
    windows, `etaf-posframe` panels, and the reusable `<etaf-term-surface>`
    component.
  - Zero-patch `etaf-ext` compatibility (`C-c C-e` for `etaf-translate`,
    `etaf-highlight`, `etaf-export`).
  - Live `etaf-island` progress & status alerts (OSC 9;4, OSC 7501, OSC 9/777).
  - Persistent SQLite command history via `etaf-db` (`C-c C-r`, automatic
    secret filtering) and on-demand multi-line IME Composer (`C-c C-i`).

## Prerequisites

- Emacs 29.1 or newer compiled with dynamic module support (`module-load`).
- Core ETAF packages on `load-path`: `etaf`, `etaf-ui`, `etaf-db`, `ebox`,
  `ecss`.
- Compiled `etaf-term-vt` dynamic module (`make -C apps/etaf-term native`).

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:etaf-term -->
> `etaf-term` is currently incubating in the monorepo. Install from a source checkout of [`emacs-taf/emacs-taf`](https://github.com/emacs-taf/emacs-taf) (or [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) + this package):

```elisp
(dolist (pkg '("ecss" "etaf-text-metrics" "ebox" "etaf" "etaf-anim" "etaf-data" "etaf-db" "etaf-ui" "etaf-shell"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-term")
(require 'etaf-term)
```
<!-- END:GENERATED:pkg-install-en:etaf-term -->

## Quick Start

```elisp
(require 'etaf-term)
(etaf-term-doctor)   ; Verify libghostty-vt, shell hooks and SQLite
(etaf-term-open)     ; Open a clean full-window terminal
```

Other entry commands:

- `M-x etaf-term-project` — open a terminal rooted at the current project.
- `M-x etaf-term-popup` — toggle a compact bottom side-window terminal.

### Keyboard Shortcuts

In default `semi-char` mode, typing, `RET`, `TAB`, arrows, `C-u`, `C-w`, `C-r`,
`C-a`, `C-e`, `C-d`, `C-l` go straight to the shell. Emacs keeps `C-x`, `M-x`,
`C-h`, `C-g`, `M-:`, `M-o`, and `C-c C-e` (`etaf-ext`).

| Context | Key | Action |
| --- | --- | --- |
| Terminal (`semi-char`) | `C-c C-c` | Send `SIGINT` (`^C`) to the active PTY |
| Terminal (`semi-char`) | `C-c C-t` | Enter Copy / Navigation mode (`[COPY]`) |
| Terminal (`semi-char`) | `C-c C-k` | Enter raw `CHAR` mode (`C-q` returns) |
| Terminal (`semi-char`) | `C-c C-i` | Toggle bottom native IME multi-line Composer |
| Terminal (`semi-char`) | `C-c C-f` / `C-c C-r` | Screen search / SQLite command history |
| Terminal (`semi-char`) | `C-c C-p` / `C-c C-n` | Jump to previous / next shell prompt (OSC 133) |
| Terminal (`semi-char`) | `C-c t` / `C-c \|` / `C-c -` / `C-c o` / `C-c z` / `C-c x` | New tab / split H / split V / other pane / zoom / close |
| Terminal (`semi-char`) | `C-y` / `s-v` | Bracketed paste from kill-ring |
| Raw TUI (`char`) | `C-q` | Return to `semi-char` (press twice to send `^Q`) |
| Copy mode (`nav`) | `i` / `RET` / `q` / `C-c C-t` | Return to terminal input |
| Copy mode (`nav`) | `M-v` / `C-v` / `G` / `p` / `n` | Scroll up / down / bottom / prev & next prompt |
| Copy mode (`nav`) | `y` / `E` / `/` / `r` | Copy screen / export to buffer / search / history |

Customize copy/navigation bindings via `etaf-term-keys`:

```elisp
(setopt etaf-term-keys
        (append '((new-tab . "C-t")
                  (split-horizontal . "v")
                  (split-vertical . "h"))
                etaf-term-keys))
```

## Documentation & Checks

- Offline manual: [docs/manual.md](docs/manual.md)
- Authoritative Public API list: [etaf-term.el](etaf-term.el)

```sh
PATH=/opt/homebrew/bin:$PATH make -C apps/etaf-term native
PATH=/opt/homebrew/bin:$PATH make -C apps/etaf-term check
```
