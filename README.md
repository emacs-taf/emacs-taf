# Emacs TAF Monorepo

[中文](README.zh-CN.md)

<!-- BEGIN:GENERATED:root-badges-en -->
[![Repository structure](https://github.com/emacs-taf/emacs-taf/actions/workflows/structure.yml/badge.svg)](https://github.com/emacs-taf/emacs-taf/actions/workflows/structure.yml)
[![Package installation](https://github.com/emacs-taf/emacs-taf/actions/workflows/installation.yml/badge.svg)](https://github.com/emacs-taf/emacs-taf/actions/workflows/installation.yml)
[![Affected package tests](https://github.com/emacs-taf/emacs-taf/actions/workflows/affected-tests.yml/badge.svg)](https://github.com/emacs-taf/emacs-taf/actions/workflows/affected-tests.yml)
<!-- END:GENERATED:root-badges-en -->

[Website & Manual](https://etaf.top) · [Package Archive](https://etaf.top/packages/) · [Native Modules](https://etaf.top/native/) · [Media Library](https://etaf.top/media/) · [Sponsor](https://etaf.top/sponsor/) · [License](LICENSE)

**Emacs TAF (ETAF)** is a declarative text application framework for Emacs with CSS-style selectors and cascade, box/flex/grid layout, reactive components and incremental buffer rendering.

<!-- BEGIN:GENERATED:root-overview-en -->
This repository (`https://github.com/emacs-taf/emacs-taf`) is the **official Emacs TAF monorepo** and canonical home for development, pull requests and CI across all 45 packages in the ecosystem. Packages are organized into five layers: `core/packages/` (19 core framework, extension and installer packages, projected together to [emacs-taf/etaf](https://github.com/emacs-taf/etaf)), `incubating/` (1 monorepo-only incubating), `manual/` (1 standalone reference-manual package), `apps/` (18 applications plus 3 incubating) and `games/` (2 games plus 1 incubating), where published standalone packages project individually to `https://github.com/emacs-taf/<package>`.
<!-- END:GENERATED:root-overview-en -->

![ETAF applications in Emacs](https://etaf.top/media/site/shots/etaf-ncm.webp)

*ETAF applications running inside native Emacs buffers — see more captures on [etaf.top](https://etaf.top) and the [media library](https://etaf.top/media/).*

## Install in an existing Emacs

Requires **Emacs 29.1 or newer**. No Git, Python, C compiler or replacement Emacs configuration is needed. Evaluate once, then choose a target (the `etaf-ui` component gallery is the default):

```elisp
;;; -*- lexical-binding: t; -*-
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(call-interactively #'etaf-install)
```

Key entry points and guarantees:

- **`M-x etaf-install`**: Install any supported framework package, extension, application or game from `https://etaf.top/packages/`; already-installed targets reopen offline.
- **Declarative `use-package` & `etaf-install-ensure`**: Add `("etaf" . "https://etaf.top/packages/")` to `package-archives`, call `(etaf-install-ensure '(etaf-md etaf-org ...))` for offline-fast automatic installation plus prebuilt native modules, and configure packages lazily with `(use-package etaf-md :ensure t :pin etaf ...)`. See [etaf-install](core/packages/etaf-install).
- **`M-x etaf-install-manage`**: Native tabulated-list manager for installed/available versions, runtime readiness, manual `System CLI` prerequisites and Lisp dependencies (`i` install, `n` native modules, `u` update, `U` update all, `d` remove, `RET` open, `?` doctor, `g` refresh, `l` list-packages, `q` quit).
- **Automatic prebuilt native modules**: Installing or updating a target automatically downloads, SHA-256 verifies and activates declared prebuilt dynamic modules (such as `etaf-doc`'s QuickJS Mermaid/MathJax renderer, `etaf-media`'s `libmpv` bridge and `ekp`'s C line-breaking engine) into `~/.cache/emacs-taf/native/`. Set `etaf-install-auto-native` to `nil` to opt out, or use `M-x etaf-install-native` (`n` in the manager).
- **Capability diagnostics (`M-x etaf-install-doctor`)**: Reports required and optional capabilities offline without writing config. Missing required external OS CLIs open `*ETAF Installation*` with one combined copyable command for your package manager (`c` copy, `r` re-check, `o` open). External service accounts and OS binaries are detected, never auto-installed (for `etaf-telega`, install TDLib and run `M-x telega-server-build` so `telega-server` is on `exec-path`).
- **Standard `package.el` lifecycle**: `package.el` owns dependency resolution, local byte compilation, upgrades and removal (`M-x list-packages` remains available). Removal preserves application data, logins and caches; failed installs roll back only newly added packages; restart Emacs after upgrading loaded Lisp, and do not mix source checkouts with installed packages of the same dependency.

See the full [installation reference](https://etaf.top/introduction/#installation) for details.

## Packages in this Monorepo

Every package below lives under `core/packages/`, `libs/`, `apps/` or `games/` and is registered in [workspace.json](workspace.json).

<!-- BEGIN:GENERATED:root-packages-en -->
### Core Framework (`core/packages/` → [emacs-taf/etaf](https://github.com/emacs-taf/etaf))

| Package | Responsibility | Monorepo dependencies |
| --- | --- | --- |
| [ecss](core/packages/ecss) | Selector and cascade semantics | None |
| [etaf-text-metrics](core/packages/etaf-text-metrics) | Shared text pixel measurement, CJK/kinsoku rules, grapheme clustering and display invalidation | None |
| [ekp](core/packages/ekp) | Knuth–Plass paragraph layout | etaf-text-metrics |
| [ebox](core/packages/ebox) | Box layout, rendering and incremental publication | ecss, etaf-text-metrics |
| [etaf](core/packages/etaf) | Components, state and application runtime | ebox, ecss |
| [etaf-anim](core/packages/etaf-anim) | Reactive animation transitions, springs, timelines, frame loops and OKLab color mixing | etaf |
| [etaf-data](core/packages/etaf-data) | Reactive data controllers, async adapters, path-isolated stores, process helpers and list caches | etaf |
| [etaf-db](core/packages/etaf-db) | Database backends for ETAF; currently SQLite | etaf, etaf-data |
| [etaf-ui](core/packages/etaf-ui) | Reusable UI components and theme tokens | etaf, etaf-anim, etaf-data |
| [etaf-shell](core/packages/etaf-shell) | Application lifecycle shell, pane navigation, command palette, quick-jump, help overlay and live activities | ebox, etaf, etaf-ui |
| [etaf-posframe](core/packages/etaf-posframe) | Floating child-frame panels for any ETAF View | etaf, etaf-ui, etaf-shell |
| [etaf-media](core/packages/etaf-media) | Native video playback engine (libmpv/GPU overlay, ffmpeg, Kitty/image/ASCII) and `etaf-video` Component | etaf, etaf-anim, ebox, etaf-ui |
| [etaf-doc](core/packages/etaf-doc) | Shared document engine: Markdown parsing/highlighting/rendering, LRU image & QR caches, QuickJS Mermaid/MathJax worker, workspace assets, node protocol and editorial widgets | etaf, etaf-data, etaf-ui |
| [etaf-gpu](core/packages/etaf-gpu) | GPU vector renderer backend and shared inline `egfx` host geometry helpers | etaf, ebox |
| [etaf-ext](core/packages/etaf-ext) | Universal extension engine, lifecycle manager and host hooks for ETAF apps | etaf, etaf-ui, etaf-shell, etaf-posframe, etaf-db |
| [etaf-gamekit](core/packages/etaf-gamekit) | Game definitions, independent instances, actions and backend adapters | etaf, etaf-ui, etaf-shell |
| [etaf-install](core/packages/etaf-install) | Official `package.el` installer, capability doctor, native module downloader and package manager | None |

### Extensions (`core/packages/` → [emacs-taf/etaf](https://github.com/emacs-taf/etaf))

Built on [etaf-ext](core/packages/etaf-ext) to attach cross-cutting capabilities to any ETAF buffer or application:

| Extension | Responsibility | Framework dependencies |
| --- | --- | --- |
| [etaf-highlight](core/packages/etaf-highlight) | Text highlighting and anchored notes across ETAF views | etaf, etaf-ui, etaf-ext |
| [etaf-export](core/packages/etaf-export) | Vector SVG and PDF export for ETAF rendered pages | etaf, etaf-ui, etaf-shell, etaf-ext |

### Reference Manual & Site (`manual/`)

| Package | Responsibility | Framework dependencies |
| --- | --- | --- |
| [etaf-manual](https://github.com/emacs-taf/etaf-manual) | Bilingual ETAF Reference Manual for the core packages, checked against public interfaces and published at <https://etaf.top> | etaf, etaf-ui, etaf-doc; gate also reads ecss, ekp, ebox, etaf-media, etaf-db, etaf-posframe |

### Incubating (`incubating/`, monorepo-only)

| Package | Responsibility | Framework dependencies |
| --- | --- | --- |
| [etaf-devtools](incubating/etaf-devtools) | Live DOM/box-tree inspector, hover picker and diagnostic overlay for ETAF buffers (incubating) | etaf, etaf-ui, etaf-shell, etaf-posframe |

### Applications (`apps/`)

| Application | Responsibility | Framework dependencies |
| --- | --- | --- |
| [etaf-desktop](https://github.com/emacs-taf/etaf-desktop) | Desktop window-management application built from ETAF and ETAF UI | etaf, etaf-ui, etaf-shell |
| [etaf-ncm](https://github.com/emacs-taf/etaf-ncm) | NetEase Cloud Music player: library browsing, playback control, lyrics and queue | etaf, etaf-anim, etaf-data, etaf-shell, etaf-ui, etaf-db |
| [etaf-weread](https://github.com/emacs-taf/etaf-weread) | WeChat Reading client: shelf, notebook, highlights, store search and statistics | etaf, etaf-data, etaf-shell, etaf-ui, etaf-db |
| [etaf-md](https://github.com/emacs-taf/etaf-md) | Native Markdown renderer and live previewer: centered measure, full-grid tables, 35+ `:::` containers, zero-browser QuickJS Mermaid/MathJax SVGs and lockstep split preview | etaf, etaf-data, etaf-media, etaf-ui, etaf-shell, etaf-doc |
| [etaf-org](https://github.com/emacs-taf/etaf-org) | Org reading view and living documents: native Org syntax, extensible node engine, live widgets, Mermaid/KaTeX diagrams, outline side window and O(Δ) live split preview | etaf, etaf-data, etaf-media, etaf-ui, etaf-shell, etaf-doc |
| [zettel](https://github.com/emacs-taf/zettel) | Spatial card-note wall and linked-note workspace: two-zone card grid, `#multi/level` tag rail, 5-way borderless paper sheet, `[[wiki-links]]` and SQLite backlink index | etaf, etaf-shell, etaf-ui, etaf-db, etaf-doc |
| [etaf-rss](https://github.com/emacs-taf/etaf-rss) | RSS reader: subscriptions, folders, unread/starred scopes, reading pane, search and OPML (local JSON or Miniflux) | etaf, etaf-ui, etaf-shell |
| [maillist](https://github.com/emacs-taf/maillist) | Mailing-list client: public-inbox thread list, unread/star marks, fixed-header reader and smtpmail replies | etaf, etaf-shell, etaf-ui, etaf-db |
| [etaf-reader](https://github.com/emacs-taf/etaf-reader) | Local ebook reader: EPUB/TXT/Markdown/HTML/FB2/PDF import, paged reading, annotations and progress | etaf, etaf-data, etaf-shell, etaf-ui, etaf-db |
| [etaf-pomodoro](https://github.com/emacs-taf/etaf-pomodoro) | Focus timer as an application or floating panel: reactive countdown, three styles and host-following palette | etaf, etaf-ui, etaf-shell |
| [etaf-telega](https://github.com/emacs-taf/etaf-telega) | Telegram client on Telega's TDLib backend: chats, live message stream, composer and message actions | etaf, etaf-media, etaf-ui, etaf-shell |
| [etaf-video-player](https://github.com/emacs-taf/etaf-video-player) | Local video and streams as image frames, density characters or true-color half blocks, with sound | etaf, etaf-data, etaf-shell, etaf-media, etaf-ui, etaf-db |
| [etaf-bili](https://github.com/emacs-taf/etaf-bili) | Bilibili client: popular feed, ranking and search with in-buffer playback | etaf, etaf-anim, etaf-data, etaf-shell, etaf-media, etaf-ui, etaf-db |
| [etaf-youtube](https://github.com/emacs-taf/etaf-youtube) | YouTube client: account feeds, search, channels, playlists and in-canvas video playback | etaf, etaf-data, etaf-shell, etaf-media, etaf-ui, etaf-db |
| [etaf-screensaver](https://github.com/emacs-taf/etaf-screensaver) | Idle screensavers: canvas-only animation, input dismissal, grouped playback and recorded animations | etaf, etaf-shell |
| [etaf-web](apps/etaf-web) | Web article reader: compiles HTML to `etaf-md` intermediate language with local caching | etaf, etaf-data, etaf-ui, etaf-shell, etaf-doc, etaf-md |
| [etaf-agenda](https://github.com/emacs-taf/etaf-agenda) | Personal agenda: daily log, year/month/week calendar, tasks, projects, habits and monthly review on SQLite | etaf, etaf-data, etaf-shell, etaf-ui, etaf-db |
| [etaf-translate](https://github.com/emacs-taf/etaf-translate) | Immersive inline and side-by-side translation for ETAF views | etaf, etaf-data, etaf-ui, etaf-posframe, etaf-ext |
| [etaf-island](apps/etaf-island) | Pure-protocol Dynamic Island system shell consuming live activities and notifications (incubating) | etaf, etaf-anim, etaf-ui, etaf-shell |
| [etaf-term](apps/etaf-term) | Native-feel minimalist terminal emulator on libghostty-vt with ETAF ecosystem integration (incubating) | etaf, etaf-data, etaf-shell, etaf-ui, etaf-db |
| [tabella](apps/tabella) | Local-first pages and structured relational bases workspace with SQLite FTS5 indexing (incubating) | etaf, etaf-shell, etaf-ui, etaf-db, etaf-doc |

> **Archive status:** `etaf-island`, `etaf-reader`, `etaf-rss`, `etaf-screensaver`, `etaf-term`, `etaf-web` and `tabella` live in this monorepo and are not published to the ELPA archive yet (`M-x etaf-install` does not list them).

### Games (`games/`)

Games build on [etaf-gamekit](core/packages/etaf-gamekit) or pure ETAF UI and keep their rules, presentation and assets in their own package directories:

| Game | Description | Backend |
| --- | --- | --- |
| [etaf-tanks](https://github.com/emacs-taf/etaf-tanks) | Iron Tide: real-time tank battle with a native arena | Godot |
| [etaf-xiangqi](https://github.com/emacs-taf/etaf-xiangqi) | Chu He: xiangqi (Chinese chess) against the computer or hot-seat | OpenSpiel |
| [etaf-balatro](games/etaf-balatro) | Balatro-inspired text deck-building and scoring roguelike (incubating) | Pure Elisp |

> Not yet in the ELPA archive: `etaf-balatro`. Incubating (monorepo-only, excluded from standalone projections and releases): `etaf-balatro`, `etaf-devtools`, `etaf-island`, `etaf-term`, `tabella`.
<!-- END:GENERATED:root-packages-en -->

For gamekit development tests, install the required engine backend or run `make -C core/packages/etaf-gamekit engine-all GAMEKIT_PYTHON=python3.11` before `make -C core/packages/etaf-gamekit check`.

## Outside this Monorepo

These companion repositories build on the ETAF framework through published packages and maintain their own independent histories.

| Repository | Responsibility |
| --- | --- |
| [etaf-pi](https://github.com/emacs-taf/etaf-pi) | Native Pi agent client: streamed conversations, tool output, session recovery and multiline input |
| [etaf-video-studio](https://github.com/emacs-taf/etaf-video-studio) | Record, edit and publish software tutorials with non-destructive timelines and background export |
| [etaf-algo-lab](https://github.com/emacs-taf/etaf-algo-lab) | Learn algorithms by watching, steering and comparing them inside Emacs |
| [etaf-slides](https://github.com/emacs-taf/etaf-slides) | Present a Markdown deck as aspect-preserving 16:9 slides with speaker notes, overview and timer |
| [etaf-solitaire](https://github.com/emacs-taf/etaf-solitaire) | Verdant: K+ Klondike solitaire with undo and redo |
| [etaf-salvage](https://github.com/emacs-taf/etaf-salvage) | Salvage Station: real-time exploration and extraction |
| [etaf-mario](https://github.com/emacs-taf/etaf-mario) | Super Mario: four-stage text platformer built from character sprites, with items and enemies |

## Monorepo Layout & Read-Only Projections

<!-- BEGIN:GENERATED:root-layout-en -->
```text
emacs-taf/
├── core/                     # Core projection (→ emacs-taf/etaf): README + packages/<19 core/ext/installer pkgs>
├── incubating/               # 1 monorepo-only incubating package(s) (excluded from core projection)
├── manual/                   # 1 standalone reference manual & site package (→ emacs-taf/etaf-manual)
├── apps/                     # 21 end-user applications (published apps project individually → emacs-taf/<app>)
├── games/                    # 3 games (published games project individually → emacs-taf/<game>)
├── scripts/                  # Shared build, structure/API/doc checks, refscope, release and media publishing tools
├── tests/tools/              # Unit and regression tests for shared monorepo tooling and installer flows
├── workspace.json            # Package registry, paths, roles, status and projection targets (schema 3)
├── release-dependencies.json # Official ELPA archive package selection and runtime resources
├── doc-coupling.json         # Architectural code-to-doc impact coupling rules
└── Makefile                  # Dependency-ordered monorepo orchestration targets
```
<!-- END:GENERATED:root-layout-en -->

- **Single source of truth for PRs**: Changes spanning a framework provider and its consuming applications land together in one atomic commit and PR in `emacs-taf/emacs-taf`.
- **Layered read-only projections**:
  - `core/` projects automatically to **[emacs-taf/etaf](https://github.com/emacs-taf/etaf)** as a unified core framework repository (framework, extensions, installer and reference manual).
  - Each published standalone library, application or game under `libs/`, `apps/` and `games/` projects automatically to its own standalone repository (`https://github.com/emacs-taf/<package>`) for independent discovery and browsing; PRs are disabled on projection mirrors.
- **Source-manager installs (`straight.el` / `elpaca`)**: Prefer the official ELPA archive (`https://etaf.top/packages/`), or install directly from this monorepo using `:files ("core/packages/<pkg>/*")` / `:files ("apps/<app>/*")`.

## Development & Contributing

External contributors need only standard **Git**, **Python 3.10+** and **Emacs 29.1+**:

```sh
git clone https://github.com/emacs-taf/emacs-taf.git
cd emacs-taf
make setup-hooks              # configure local Git pre-commit / commit-msg hooks
```

Common commands:

| Command | Purpose |
| --- | --- |
| `make structure-check` | Validate repository layout, `workspace.json` alignment, media policy and cross-package public API boundaries |
| `make -C core/packages/<pkg> check` | Run structure check, byte compilation, public acceptance tests and API check for a core package |
| `make -C apps/<app> check` | Run checks for an application (or `make -C games/<game> check` for a game) |
| `make plan-affected` | Preview which packages are affected by the current change (via `scripts/refscope.py`) |
| `make check-affected JOBS=4` | Compile and test only affected units in dependency order |
| `make order` | Print parallelizable dependency layers across all packages |
| `make check` | Full monorepo validation in dependency order (used before releases) |
| `make perf-list` / `make perf-check` | List or run registered performance scenarios (`python3 scripts/performance.py --help`) |
| `python3 scripts/media-publish.py publish --item <pkg>:/path/shot.png` | Compress and upload showcase screenshots/videos to `https://etaf.top/media/` (never commit showcase media to Git) |

Contribution conventions:

- Keep each package's root entry (`<pkg>.el`) Commentary as the authoritative public API list; consumers never require another package's internal `lisp/` modules.
- Format commits using [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/) (title ≤ 72 chars plus a `Validation:` line) and verify with `python3 scripts/check-commit-message.py <msg-file>`.
- Do not commit showcase images or videos to Git (only compact ≤ 100 KB offline test inputs belong in `tests/fixtures/`); host showcase assets on `https://etaf.top/media/`.
- Maintainer tooling (`scripts/project-repos.py`, `scripts/package-release.py`, `scripts/performance.py`, `scripts/install-gui-verify.py`) documents its flags directly via `--help`.

## Documentation

- **ETAF Reference Manual**: <https://etaf.top> ([English](https://etaf.top/introduction/) · [简体中文](https://etaf.top/zh-cn/introduction/))
- **Workspace Instructions**: [AGENTS.md](AGENTS.md)
- **Changelog**: [CHANGELOG.md](CHANGELOG.md)

## Sponsor

ETAF and all packages in this monorepo are free software under GPL-3.0-or-later. If ETAF helps your workflow, you can support hosting and ongoing maintenance on [etaf.top/sponsor](https://etaf.top/sponsor/) or directly via [Afdian](https://afdian.com/a/emacs-taf).

## License

Licensed under the GNU General Public License v3.0 or later. See [LICENSE](LICENSE) for details.
