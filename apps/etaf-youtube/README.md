# ETAF YouTube

ETAF YouTube is a native YouTube client rendered inside Emacs as an ETAF text application. Its zero-dependency Node.js backend (`backends/youtube/`) speaks YouTube's InnerTube API directly over HTTPS with built-in HTTP/SOCKS5 proxy support and `yt-dlp` stream resolution, paired with ETAF's native `etaf-video` engine (`libmpv` hardware decoding with `ffmpeg`/`ffplay` fallback). Browsing, searching, reading chapters/transcripts/comments, and watching adaptive 4K/2K/1080p60 streams run with zero background browser processes—both in out-of-the-box guest mode and with an optional signed-in account.

## Capabilities

- Zero-browser runtime and guest mode: talks directly to YouTube InnerTube over HTTPS with no resident Chrome process. Guest mode works out of the box for discovery Home, Shorts, Live, search, channels (`@handle` and `UC...`), public playlists, video details, comments, chapters, subtitles, and 4K playback.
- Browsing: home, Shorts, subscriptions, live, watch history, playlists, watch later, and liked videos across an 8-destination sidebar and a compact 8-icon rail on narrow windows, with topic filter chips and channel tabs.
- Search and direct URLs: search with `all`, `videos`, `channels`, `playlists`, and `live` filter pills, or paste any YouTube watch/Shorts/live/`youtu.be` URL (with `&t=` timestamps), 11-character video ID, `UC...` channel ID, `@handle`, or `PL...` playlist ID directly into the search bar.
- Cinema Watch View: pure dark `#050608` 16:9 theater canvas with a 1-row cinema subtitle strip, de-boxed Studio transport deck, 200ms Retained Host HUD updates (zero full-view reflow during playback), and a 5-tab workbench (`简介` with full description & clickable chapters, `字幕` with multi-language tracks & searchable transcript jump, `评论` with sort pills, composer, clickable timestamps, reactive collapsible replies & pagination, `推荐` with auto-next & load more, and `队列`).
- Smooth high-resolution playback: single `yt-dlp -J` probe returns the full curated stream ladder (`2160p60 4K` through `144p`) with paired audio and alternate protocol failover, enabling instant in-place quality switching (`Q`) at the exact second without re-running `yt-dlp`. Hardware-accelerated `libmpv` playback keeps zero A/V sync drift and reconnects automatically over flaky networks.
- Background listening and workflows: zero-CPU audio-only mode (`A`) with a persistent mini-player bar, floating Picture-in-Picture (`v`), external `mpv` handoff (`o`) at the exact second, Org timestamp link copy (`y`), and live status publication to `etaf-activity-publish`.
- Explicit account writes: like, dislike, unrate, subscribe/unsubscribe, save, and comment require explicit confirmation (`--yes`); unverified submissions warn once and never auto-retry, and preview/blocked responses never mutate local UI state.
- Dual palettes and mode-line preservation: Obsidian Cinema (dark) and Editorial Daylight (light) palettes independent of the Emacs theme while preserving the user's original Emacs mode-line (`:mode-line t`).
- Local persistence: SQLite store via `etaf-db` for volume, speed, quality, theme, auto-next, and per-video resume positions with an O(1) in-memory cache for feed resume badges.

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:etaf-youtube -->
### From the ETAF package archive (recommended)

```elisp
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(etaf-install-ensure '(etaf-youtube))
```

Or run `M-x etaf-install` and select `etaf-youtube` interactively.

### From a source checkout

All core framework packages live in [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf):

```sh
git clone https://github.com/emacs-taf/etaf.git
git clone https://github.com/emacs-taf/etaf-youtube.git
```

```elisp
(dolist (pkg '("ecss" "etaf-text-metrics" "ebox" "etaf" "etaf-anim" "etaf-data" "etaf-db" "etaf-ui" "etaf-shell" "etaf-media"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-youtube")
(require 'etaf-youtube)
```
<!-- END:GENERATED:pkg-install-en:etaf-youtube -->

Installing `etaf-youtube` via `etaf-install` also downloads and verifies the prebuilt `etaf-video-mpv` native binary for `etaf-media` with no local compiler required.

Run `M-x etaf-install-doctor` (or inspect `(etaf-youtube-doctor)`) to check system tools:

- Required: `node` (Node.js 18+; Node.js 22+ for one-time browser login), `yt-dlp`, and `curl`.
- Optional: `libmpv` (`brew install mpv`) for hardware-accelerated playback and external `mpv` / audio-only mode; `ffmpeg`/`ffplay` as software fallback; Emacs built with SQLite for local persistence.
- Account session (optional): guest browsing works without signing in. For personalized Home, Subscriptions, History, Playlists, Watch Later, Liked, and account writes, run `M-x etaf-youtube-login` (opens a one-time isolated login window that closes automatically on completion, saving a `0600` session in `~/.local/share/etaf-youtube/auth.json` shared with the CLI), or `C-u M-x etaf-youtube-login` to import cookies directly from Firefox, Chrome, Edge, Brave, or a Netscape `cookies.txt` file with no browser window. Run `M-x etaf-youtube-account` to inspect the active account and `M-x etaf-youtube-logout` to clear the local session.

## Start

```elisp
(require 'etaf-youtube)
(etaf-youtube-open)
```

- Gallery keys: `w`/`t`/`r` jump between sidebar, feed, and workbench regions (`M-g` also lists regions), `n`/`p` select cards, `RET` activates the focused control or selected card, `/` focuses search (or pastes a URL/ID), `s` toggles the sidebar, `W` returns to the active Watch video, `T` switches dark/light appearance, `g` refreshes, `u` goes back, and `:` opens the command palette.
- Watch keys: `SPC`/`k` play/pause, `f`/`F` window/frame fullscreen, `j`/`l` ±10s, `0`–`9` jump to 0%–90%, `,`/`.` frame step, `+`/`-` speed, `[`/`]` volume, `m` mute, `Q` quality & engine dialog, `c` cycle subtitles, `W` theater mode, `i` toggle workbench drawer, `A` audio-only background mode, `v` floating PiP, `N`/`P` queue next/prev, `L` auto-next, `M-n`/`M-p` next/prev chapter, `o` external `mpv`, `O` browser, `y` copy Org timestamp link, `u` author channel, `b` back to feed, `:` command palette, `?` key help.

## Documentation

The authoritative public API inventory is the Commentary in [etaf-youtube.el](etaf-youtube.el). The ETAF Reference Manual documents the framework Components this application builds on.

## Development

```sh
make check   # structure, compile, public acceptance, API declarations
make test    # public acceptance suite only
```

The public acceptance suite runs headless and offline with injected transport, thumbnail fetcher, and store fixtures.
