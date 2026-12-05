# Changelog

## 0.2.0

### Highlights
- **ETAF App Standard Compliance**:
  - Preserves Emacs `mode-line` (`:mode-line t`) and declares Runtime `:meta` (`:app 'etaf-telega :kind 'application :title "Telegram"`) for `etaf-key-app-overrides` and `etaf-ext`.
  - Adds `:description` and `:session :close` (`etaf-telega-close-session`) to `etaf-app-register`, plus `etaf-telega-session` and optional-arg `etaf-telega-view`.
  - Fixes `etaf-telega-toggle-theme` so cycling palettes updates reactively in place without unmounting the runtime or disconnecting the live Telega backend.
  - Fixes `etaf-telega-doctor` to detect `telega-server` in both `exec-path` and `~/.telega/telega-server`.
- **Keyboard & Navigation Redesign**:
  - Uses ETAF standard semantic action slots (`:refresh`, `:theme`, `:search`, `:close`), adds `defcustom etaf-telega-keys`, and upgrades native key alists to `defcustom`.
  - Frees `C-c C-e` for `etaf-ext` (moves emoji picker to `C-c e` / `M-e` plus `:shortcode` completion) and moves thread view to `C` so `T` toggles theme everywhere.
  - Adds reactive bottom `etaf-key-hint-bar`, `:on-direction` arrow navigation in list and history, numbered quick actions in details (`r` + `1..9`), Layer 3 inline actions on both chat and message rows, and compact-mode `w` / `t` / `r` pane jumps.
- **Full Telega Feature Parity**:
  - Telegram chat folders sync, list sorting (`default` / `unread` / `title` / `members`), Saved Messages (`C-c g s`), fast navigation (`C-c g i/m/@/!`), public chat & global message search, load more chats (`M->`).
  - First-class chat and message commands (`M-r`, `P`, `^`, `M`, `A`, `c`, `l`, `f`, `d`, `s`, `M-t` inline translation, `m`/`U` multi-select bulk actions, `S` spoiler reveal, `C-c g x` jump-back).
  - Rich entity rendering (bold, italic, underline, strike, code, pre, blockquote, spoiler, clickable links/hashtags), live typing indicators, accurate `⏳`/`✓`/`✓✓` read receipts, unread divider, pinned message banner with cycling, interactive polls (vote/stop/create), inline & reply keyboards, special message cards (`video-note`, `location`, `contact`, `call`, `dice`, `service`), comment threads (`C`), forum topics (`C-c T`), scheduled messages (`C-c S`), media-filtered search (`C-c /`), `/` bot commands, `:shortcode` emoji, saved animations (`C-c C-f`), clipboard image paste (`C-c C-v`), `t.me/` in-app links, and tabbed details pane (`概览 / 媒体 / 文件 / 链接 / 成员`).
