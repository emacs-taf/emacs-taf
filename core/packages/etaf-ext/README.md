# etaf-ext

[中文说明](README.zh-CN.md)

`etaf-ext` is the universal Chrome/VS Code-style extension engine, Extension Manager (`M-x etaf-ext-manage`), and built-in universal extension suite for any mounted ETAF View. It includes the extension runtime, permission gating, isolated storage, circuit-breaker isolation, Pure Mode, universal span highlighting & companion notes (`etaf-ext-highlight`), and zero-browser live vector preview & PDF / SVG export (`etaf-ext-export`). Additional standalone extensions (such as `etaf-translate`) or user scripts register declaratively via `etaf-ext-define`.

## Capabilities

- Declarative manifests (`etaf-ext-define` / `etaf-ext-register`) with app, kind, URI, buffer, and predicate matching plus persisted per-app `allow` and `deny` policies.
- Strict capability permission gating (`read-tree`, `decorate`, `companion`, `override`, `overlay`, `interact`, `inspect`, `storage`, `keys`, `popup`, `notify`) raising `etaf-ext-permission-error` on undeclared calls.
- Multi-owner coexistence over ETAF's Host presentation buckets and named root overlays: text decorations, stacked companions, overlays, and key layers compose by priority and tear down cleanly without residue.
- Per-extension isolated SQLite WAL key-value storage with automatic in-memory fallback when SQLite is unavailable or `etaf-ext-storage-file` is nil.
- Shared commit-revision Host tree snapshot caching, per-extension debouncing, theme-change dispatch, public theme token derivation (`etaf-ext-theme`), error logging, automatic circuit-breaker suspension, and per-page Pure Mode (`etaf-ext-pure-mode-toggle`).
- Conflict-free command-first keybinding system: extensions declare `:prefix-hint` and `:subkey` (plus optional `:suggested-key`), unified under `etaf-ext-key-prefix` (`C-c C-e` / `etaf-ext-dispatch`) and ETAF's unified command palette (`etaf-palette` via `etaf-palette-providers`), protected by a global/minor-mode/app conflict firewall and SQLite-persisted user overrides (`etaf-ext-set-key`).
- Interactive responsive Extension Manager (`M-x etaf-ext-manage`) preserving the user's mode-line, surfacing keybinding conflicts live, supporting in-UI rebinding, and deriving all colors from the active Emacs theme.
- Built-in universal highlighter (`M-x etaf-ext-highlight-add`, `M-x etaf-ext-highlight-list`, `M-x etaf-ext-highlight-remove`): theme-adapted character span highlights, companion note cards, and URI-keyed persistence across remounts.
- Built-in zero-browser vector export (`M-x etaf-ext-export`, `M-x etaf-ext-export-pdf`, `M-x etaf-ext-export-svg`): live vector paper preview workspace, A4 / Letter pagination, continuous single-page export, and perceptual dark-to-light paper remapping via `rsvg-convert`.

## Ecosystem Extensions

- [etaf-translate](https://github.com/emacs-taf/etaf-translate): universal zero-invasion immersive page translation and quick popup built natively on `etaf-ext`.

## Prerequisites

- Emacs 29.1 or newer (native SQLite recommended for persistent storage).
- `ecss`, `etaf-text-metrics`, `ebox`, `etaf`, `etaf-ui`, `etaf-shell`, `etaf-db`, and `etaf-posframe` on `load-path`.
- Optional `rsvg-convert` (`librsvg`, e.g. `brew install librsvg` on macOS or `apt install librsvg2-bin` on Linux) for vector PDF compilation; live export preview and SVG export need no external tools. Run `(etaf-ext-export-doctor)` to verify.

## Quick Start

Enable the engine (which registers the built-in highlighter and exporter automatically):

```elisp
(require 'etaf-ext)
(etaf-ext-mode 1)
```

Open `M-x etaf-ext-manage` (full buffer) or `M-x etaf-ext-manage-popup` (centered floating `etaf-posframe`) from any mounted ETAF page to manage installed extensions, filter by keyword (`/`), inspect permissions and error logs, set per-app policies, or toggle Pure Mode (`P`). Invoke `M-x etaf-ext-highlight-add` to highlight the current region or paragraph, or `M-x etaf-ext-export` to preview and export any mounted ETAF page to vector PDF / SVG.

## Documentation

- Public API inventory and signatures: Commentary in [etaf-ext.el](etaf-ext.el).
- User and extension authoring workflows: [docs/manual.md](docs/manual.md).
- Maintainer architecture and invariants: [docs/architecture.md](docs/architecture.md).
- Release history: [CHANGELOG.md](CHANGELOG.md).

## Checks

```sh
make check
```
