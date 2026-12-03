# Changelog

All notable user-visible changes to `etaf-term` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- Native `libghostty-vt` 1.0.2 C11 Emacs dynamic module (`etaf-term-vt`) with a
  dedicated background PTY reader thread, non-blocking Unix-socket wakeup,
  two-phase `RenderState` dirty-row polling, `GhosttyKeyEncoder` (xterm,
  DECCKM, Kitty Keyboard Protocol) and OSC 7 / 9;4 / 51 / 133 / 7501 events.
- Pure minimalist terminal view (`etaf-term-open`, `etaf-term-project`,
  `etaf-term-popup`, `<etaf-term-surface>`) filling 100% of the window with
  zero sidebar or toolbar clutter; multi-tab strip and 1px split dividers
  appear strictly when opened.
- Full native keyboard & mouse forwarding (`RET`, `<return>`, `TAB`,
  `Backspace`, `M-Backspace`, uppercase, UTF-8/CJK IME, arrows, `C-a`..`C-z`,
  bracketed paste, mouse wheel / SGR TUI wheel) via `etaf-passthrough-begin`.
- Silent ETAF ecosystem integration: `etaf-desktop` & `etaf-posframe` hosting,
  `etaf-ext` metadata & `C-c C-e` compatibility, `etaf-island` live progress
  and attention notifications, `etaf-db` SQLite history with secret filtering,
  and on-demand multi-line IME Composer (`C-c C-i`).
- Bundled shell integration hooks for zsh, bash and fish under
  `backends/shell-integration/`.
