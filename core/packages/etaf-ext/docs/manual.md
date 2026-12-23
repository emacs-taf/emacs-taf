# etaf-ext Manual

This manual covers configuring `etaf-ext`, using the built-in highlighter (`etaf-ext-highlight`) and vector exporter (`etaf-ext-export`), authoring custom ETAF extensions, managing permissions and policies, and handling errors and recovery. For exact symbol signatures, see the Public API Commentary in [../etaf-ext.el](../etaf-ext.el).

## Enabling and Managing Extensions

Enable `etaf-ext-mode` to activate the extension engine and its built-in highlighter and vector exporter:

```elisp
(require 'etaf-ext)
(etaf-ext-mode 1)
```

Open `M-x etaf-ext-manage` from any mounted ETAF buffer to manage installed extensions interactively (or `M-x etaf-ext-manage-popup` for a centered floating posframe when `etaf-ext-use-posframe` is non-nil). The manager targets the originating ETAF page so you can toggle per-page Pure Mode (`P`), enable or disable individual extensions (`SPC`), attach or detach an extension on the target page, open an extension's floating popup, set per-app `allow` or `deny` overrides, and inspect or reset circuit-breaker error logs (`R`).

To temporarily hide all extensions on the current ETAF page without changing global enablement, invoke `M-x etaf-ext-pure-mode-toggle` or middle-click the compact mode-line indicator (`拼`). Toggling Pure Mode off re-runs matching and restores all active extensions cleanly.

## Built-in Highlighter (`etaf-ext-highlight`)

`etaf-ext-highlight` registers as an `on-match` extension (priority `60`, skipping `etaf-ext-manager` and `etaf-ext-export-preview` tool buffers) with permissions `(read-tree decorate companion interact storage keys popup notify)`.

- `M-x etaf-ext-highlight-add`: highlights the active region inside a text Host, or the entire text Host at point when no region is active.
- `M-x etaf-ext-highlight-remove`: removes highlights attached to the text Host at point.
- `M-x etaf-ext-highlight-list`: opens the floating highlights overview popup listing every highlight on the current page.

Programmatic helpers:

```elisp
(etaf-ext-highlight-apply runtime host-id 0 24 :color 'green :note "Important passage")
(etaf-ext-highlight-entries runtime)
```

Highlights persist in `etaf-ext`'s isolated storage namespace keyed by Runtime `:uri` (or buffer name), automatically re-anchor saved snippets across remounts, and adapt colors when the Emacs theme switches.

## Built-in Vector PDF / SVG Export (`etaf-ext-export`)

`etaf-ext-export` registers as an `on-command` extension (priority `70`, permissions `(keys popup notify storage)`) with zero render or layout cost until invoked.

### Configuration

- `etaf-ext-export-default-page-layout`: default pagination mode (`a4`, `letter`, or `single`).
- `etaf-ext-export-default-theme`: default color strategy (`current` to preserve the live page palette, or `light` to remap dark pages onto white print paper).
- `etaf-ext-export-page-numbers`: when non-nil, renders centered `N / M` footers on multi-page exports.
- `etaf-ext-export-margin`: default page margin in PDF points (default `28`).
- `etaf-ext-export-font-family`: optional CSS font-family override string (nil inherits frame Latin/CJK fonts).
- `etaf-ext-export-rsvg-convert-program`: executable name or path for `rsvg-convert` used to compile PDFs.

### Workflows and Presets

- `M-x etaf-ext-export`: opens the live vector Export Preview workspace (`n`/`p` flip pages, `z` toggles zoom, `m`/`t`/`b`/`#` adjust layout/theme/margin/page-numbers, `e` exports PDF, `s` exports SVG, `g` recaptures the live page, `q` closes).
- `M-x etaf-ext-export-pdf`: prompts for a `.pdf` path and compiles a multi-page or continuous vector PDF via `rsvg-convert -f pdf`.
- `M-x etaf-ext-export-svg`: prompts for a `.svg` path and writes standalone vector SVG page(s).
- `(etaf-ext-export-doctor)`: verifies `rsvg-convert` availability (live preview and SVG export work without `rsvg-convert`).

```elisp
(etaf-ext-export-pdf "/tmp/report.pdf" :runtime rt :page-mode 'a4 :theme 'light)
(etaf-ext-export-svg "/tmp/report.svg" :runtime rt :page-mode 'single)
```

## Authoring an Extension

Register custom extensions with `etaf-ext-define` (or `etaf-ext-register`). Every extension declares its matching scope, activation mode, permissions, optional commands, and lifecycle callbacks:

```elisp
(etaf-ext-define my-code-badge
  :name "Code Block Tagger"
  :version "0.1.0"
  :description "Decorate paragraphs containing TODO markers."
  :prefix-hint "b"
  :activation 'on-match
  :matches '(:apps t :kinds (document))
  :priority 55
  :debounce 0.1
  :permissions '(read-tree decorate companion keys notify)
  :commands '((scan :subkey "s" :label "Scan TODO markers"
                    :fn my-code-badge--scan))
  :on-attach #'my-code-badge--scan
  :on-commit #'my-code-badge--scan)
```

### Manifest Keys

- `:name`, `:version`, `:description`: Human-readable strings displayed in `etaf-ext-manage`.
- `:icon`, `:tone`: Optional monogram glyph string (such as `"T"`) and semantic tone (`accent`, `info`, `success`, `warning`, `danger`, or `neutral`) used by `etaf-ext-manage`.
- `:prefix-hint`: Optional single-key string (such as `"b"`) suggested inside the unified two-step extension dispatcher (`etaf-ext-dispatch` under `etaf-ext-key-prefix`, default `C-c C-e`).
- `:matches`: Keyword plist controlling automatic eligibility: `:apps` (`t` or list of app symbols), `:kinds` (`document`, `reader`, `tool`), `:uri-regexp`, `:buffer-regexp`, and `:predicate` `(lambda (runtime meta buffer) ...)`.
- `:activation`: `on-match` (default), `on-command`, or a predicate function `(lambda (runtime) ...)`.
- `:permissions`: Required list of symbols from `etaf-ext-known-permissions`. Calling any context primitive whose capability is missing signals `etaf-ext-permission-error`.
- `:priority`: Integer ordering priority (default `50`; lower numbers run and render first).
- `:debounce`: Non-negative seconds used to coalesce `:on-commit` and `:on-scroll` callbacks on interactive frames.
- `:commands`: List of `(CMD-ID :label LABEL :fn FN [:subkey STR] [:suggested-key KEY])`.
- `:popup`: Optional `(ctx)` function returning an ETAF View shown via `etaf-ext-open-popup`.
- `:badge`: Optional `(ctx)` function returning `(:text STR :variant SYM)` for the compact mode-line indicator.
- `:on-attach`, `:on-commit`, `:on-scroll`, `:on-meta`, `:on-focus`, `:on-theme`, `:on-detach`: Optional lifecycle callbacks receiving `ctx`.

## Command Dispatch, Conflict Firewall, and Custom Keybindings

All extension commands are reachable without key collisions through three unified entry points:

- `etaf-ext-dispatch` (`etaf-ext-key-prefix`, default `C-c C-e`): opens a two-step key dispatcher for the active ETAF page (`/` for `etaf-palette`, `M` for `etaf-ext-manage-popup`, `P` for Pure Mode). Set `etaf-ext-key-prefix` to `nil` to disable automatic prefix installation.
- `etaf-palette` (`etaf-palette-providers`): unified command palette fuzzy-searching page actions and all enabled extension commands for the active ETAF page.
- `etaf-ext-manage` / `etaf-ext-manage-popup`: shows each command's resolved binding, flags skipped conflicts, and provides in-UI rebinding persisted to SQLite.

Direct `:suggested-key` bindings are filtered by `etaf-ext-keybinding-policy` (`safe`, `prefix-only`, or `manual`) and `etaf-ext-check-key-conflict`. Users retain full ownership via `(etaf-ext-set-key EXT CMD KEY)` and `(etaf-ext-reset-key EXT CMD)`.

## Context Primitives, Theme Helper, and Permissions

- `etaf-ext-theme`: derives WCAG-legible `:ext-*` and `:ui-*` palette tokens from the active Emacs frame.
- `etaf-ext-context`, `etaf-ext-ctx-trigger`, `etaf-ext-refresh-badge`, `etaf-ext-sync`: inspect an active context without triggering lazy attachment, distinguish `auto` / `manual` / `command` / `popup` triggers, refresh async mode-line badges, and reconcile conditional auto-activation rules.
- `read-tree`: `etaf-ext-tree`, `etaf-ext-geometries`, `etaf-ext-host-at-point`, `etaf-ext-host-text-at-point`.
- `inspect`: `etaf-ext-inspect-host`, `etaf-ext-commit-summary`.
- `decorate` / `companion` / `override`: `etaf-ext-decorate`, `etaf-ext-companion`, `etaf-ext-override`, and `etaf-ext-present`.
- `overlay`: `etaf-ext-set-overlay` manages one named `:layer 'root` overlay per extension.
- `interact`: `etaf-ext-press`, `etaf-ext-focus`, `etaf-ext-scroll-to`.
- `storage`: `etaf-ext-storage-get`, `etaf-ext-storage-set`, `etaf-ext-storage-delete`, `etaf-ext-storage-keys` inside an isolated SQLite WAL namespace per extension ID.
- `popup`: `etaf-ext-show-popup` displays a floating child frame via `etaf-posframe` (when `etaf-ext-use-posframe` is non-nil) or a themed ETAF side window; `etaf-ext-hide-popup` closes it.
- `notify`: `etaf-ext-notify` routes notifications through `etaf-ext-notify-function` or `etaf-notify`.

## Failures, Circuit Breaker, and Recovery

All lifecycle callbacks and commands run inside error isolation. Errors are appended to the extension's bounded log (`etaf-ext-errors`, capped by `etaf-ext-max-error-log`). When consecutive failures reach `etaf-ext-circuit-breaker-threshold` (default `3`), the engine suspends the extension (`etaf-ext-suspended-p`), detaches it from all Runtimes, and wipes its presentations, overlays, popups, and key layers. Inspect the recorded trace in `M-x etaf-ext-manage` or via `etaf-ext-errors`, and recover with `(etaf-ext-reset 'my-ext)` or `R` in the manager.

When `etaf-ext-storage-file` is set to `nil` or native SQLite is unavailable, `etaf-ext` transparently falls back to in-memory storage for the current Emacs session.
