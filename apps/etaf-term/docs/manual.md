# etaf-term Manual

`etaf-term` is a fast, minimalist terminal emulator for Emacs built on
`libghostty-vt` and the ETAF ecosystem.

## Design Philosophy

- **Looks and behaves like an external terminal**: Single tab / single pane
  fills 100% of the Emacs window with no sidebar, no toolbar buttons, and no
  extra status strips. Multi-tab strip appears only when 2+ tabs exist; split
  panes use a 1px hairline divider.
- **Full ETAF ecosystem behind the scenes**: Integrates silently with
  `etaf-ext` (`etaf-translate`, `etaf-highlight`, `etaf-hints`, `etaf-export`),
  `etaf-island` (`etaf-activity` / `etaf-notify`), `etaf-db` (SQLite history),
  `etaf-desktop`, and `etaf-posframe`.

## Workflows

### Opening and Embedding

- `M-x etaf-term-open`: Open or focus `*ETAF Term*`.
- `M-x etaf-term-project`: Open a terminal rooted at `project-current`.
- `M-x etaf-term-popup`: Toggle a bottom side-window terminal without changing
  your editor splits.
- `etaf-desktop` / `etaf-posframe`: Registered automatically through
  `etaf-app-register` (`:hosts '(buffer desktop panel)`).
- Custom ETAF views: Mount `(etaf-term-view (etaf-term-create :embedded t))`
  and release with `(etaf-term-close-session session)` on unmount.

### Input Modes

- **`semi-char` (default)**: Typing, `RET`, `TAB`, `Backspace`, `M-Backspace`,
  arrows, `Home`/`End`/`PgUp`/`PgDn`, `S-PgUp`/`S-PgDn` (scrollback),
  `C-a`/`C-e`/`C-u`/`C-w`/`C-r`/`C-d`/`C-l`, `M-b`/`M-f`, direct UTF-8/CJK IME
  input, DEC 2004 mode-aware paste (`C-y`/`s-v`), mouse wheel, and SGR mouse
  clicks (when a TUI enables mouse tracking) go straight to the terminal. Emacs
  keeps `etaf-term-semi-char-exceptions` (`C-x`, `M-x`, `C-h`, `C-g`, `M-:`,
  `M-o`) and `C-c C-e` (`etaf-ext`).
- **`char` (`C-c C-k`)**: Raw passthrough for full-screen TUIs (`vim`, `btop`,
  `tmux`, nested Emacs). Press `etaf-term-char-escape-key` (`C-q`) to return
  to `semi-char`, or twice to send literal `^Q`. Shown as `[CHAR]` in Emacs's
  mode-line.
- **`nav` / Copy mode (`C-c C-t`)**: Shows a visible Emacs cursor at the live
  terminal cursor position. Move with `h`/`j`/`k`/`l`/`0`/`$` or standard Emacs
  motion, mark/copy with `v`/`w` (or `y` for full buffer), scroll
  (`M-v`/`C-v`/`G`), jump between shell prompts (`p`/`n`), search (`/`), export
  to a regular Emacs buffer (`E`), or open SQLite history (`r`). Press `i`,
  `RET`, `q`, or click inside the terminal to resume typing. Shown as `[COPY]`
  in mode-line.
- **`composer` (`C-c C-i`)**: Optional docked multi-line `etaf-text-input` for
  long Chinese IME or multi-line commands. `RET` sends via bracketed paste and
  closes; `S-RET` inserts a newline; `Esc` closes. Auto-closes in Alt-Screen.

### Supported Terminal Protocols

- **OSC 7**: Working directory tracking for Emacs `default-directory` (`C-x C-f`),
  new tabs/splits, history, and `etaf-ext` `:uri`.
- **OSC 133**: Prompt and command boundaries for prompt jumping (`C-c C-p` /
  `C-c C-n`), SQLite history recording, and long-command completion alerts.
  Bundled hooks for zsh, bash and fish live under `backends/shell-integration/`.
- **OSC 9;4** & **OSC 7501**: Live progress and program status published to
  `etaf-island` via `etaf-activity` and `etaf-notify`.
- **OSC 9 / OSC 777**: Notifications forwarded to `etaf-notify`.
- **OSC 51;E**: Whitelisted terminal-to-Emacs commands via `etaf-term-eval-cmds`.
- **DEC 2026**: Synchronized output frame batching.
- **Kitty Keyboard Protocol** & **DECCKM**: Automatic mode-aware key encoding.

## Configuration

| Variable | Default | Purpose |
| --- | --- | --- |
| `etaf-term-shell` | `$SHELL` or `/bin/zsh` | Default interactive shell |
| `etaf-term-scrollback-limit` | `20000` | Scrollback line cap per pane |
| `etaf-term-shell-integration` | `t` | Inject bundled OSC 7 / 133 hooks |
| `etaf-term-frame-interval` | `0.016` | Dirty-row poll coalescing interval (s) |
| `etaf-term-semi-char-exceptions` | `C-x`, `M-x`, `C-h`, `C-g`, `M-:`, `M-o` | Prefixes kept by Emacs in `semi-char` |
| `etaf-term-char-escape-key` | `"C-q"` | Key exiting `char` mode |
| `etaf-term-kill-buffer-on-exit` | `t` | Auto-close standalone buffer on shell exit (`t`, `zero-only`, or `nil`) |
| `etaf-term-ansi-palette-dark` | 16-color vector | ANSI palette in dark mode |
| `etaf-term-ansi-palette-light` | 16-color vector | ANSI palette in light mode |
| `etaf-term-db-file` | `~/.local/share/emacs-taf/etaf-term.db` | SQLite history database path (or nil) |
| `etaf-term-history-ignore-patterns` | Leading space & secret regexps | Commands excluded from history |
| `etaf-term-history-max-output-chars` | `65536` | Max stored output per command |
| `etaf-term-eval-cmds` | `find-file`, `dired`, `magit-status`, `message` | OSC 51;E command whitelist |
| `etaf-term-activity-min-duration-ms` | `3000` | Duration threshold for completion alerts |
| `etaf-term-keys` | Copy/navigation alist | Custom keybindings in copy/nav mode |

## Troubleshooting

Run `M-x etaf-term-doctor` to check `module-load`, `libghostty-vt` version,
shell integration hooks, and SQLite availability. To rebuild the native module:

```sh
./apps/etaf-term/native/build-term-vt-module.sh
```
