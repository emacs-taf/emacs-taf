# Zettel

`Zettel` is a local-first spatial card-note workspace for Emacs built on [ETAF](https://github.com/emacs-taf/etaf), modeled on Google Keep and Heptabase. Git-friendly plain-text Markdown files (`<id>.md` or `<group>/<id>.md` with flat YAML frontmatter, `tags:` / `#multi/level` tags, and `[[wiki-links]]`) remain the single source of truth on disk, paired with a rebuildable `etaf-db` SQLite index.

## Capabilities

- **Full Folder-Group & `#tag` lifecycle with collapsible Wall sections**: organize notes by disk folder groups (`GROUPS` in the collapsible left sidebar `\`; `+` creates, `m` moves 1..N cards, `Hide in All` excludes archived/reference groups from `All Notes` while keeping them accessible in `GROUPS`, and clicking `Rename` / `Delete` in a group banner or pressing `.` / `d` on a sidebar group renames, merges, or safely ungroups/deletes folders with single-step `u` undo) alongside multi-level `#tags` and YAML `tags:` (`#` edits card tags, global `#tag` rename/remove cascades across all notes). Keep the 3-column Card Wall flat or press `G` to partition by Folder / `#tag` and `s` to sort by `Updated`, `Created` (fixed spatial landmarks), `Title`, or `Links`.
- **Batch selection, checklists, synthesis & auto-refactored backlinks**: mark multiple cards with `SPC` (`*` all, `U` clear) to batch-move, batch-tag, batch-pin, merge (`M`), or compile (`W`) atomic cards into a Markdown manuscript draft; toggle `- [ ]` task checklists in place (`x`); duplicate cards (`D`); review unlinked `Orphans` (`5`) or jump to a random note (`z`); and rename any `# Title` safely with automatic `[[wiki-link]]` backlink refactoring across the vault.
- **Context-aware borderless paper `+ New  n` capture**: click `+ New  n` in the top-right bar (or press `n` / `a`) to write directly on a seamless borderless paper sheet (`# Optional Title` on line 1, `M-TAB` completion for `#tags` and `[[notes]]`, `C-c C-c` saves onto the Wall) that automatically inherits any active folder group or `#tag` filter, or summon `Zettel` as a floating `etaf-posframe` panel (`C-c e c`) over any buffer to auto-attach `file:line` source context.
- **Configurable 5-way Note Sheet & Heptabase backlinks**: click any card once (or press `RET`) to open the Note Sheet (`zettel-sheet-placement`: `right` default, `left`, `top`, `bottom`, or `center`; cycle live with `P`) over a subtly dimmed Wall (`zettel-backdrop-brightness` / `etaf-ui-modal-backdrop-brightness`). Follow clickable `[[wiki-links]]` or compact `LINKED NOTES` (`← Backlink`, `→ Mentions`, and `✦ Related`), click card text or press `e` to edit inline on borderless paper, and press `o` to open the underlying `.md` file in a native Emacs buffer with live save sync.

## Requirements

- Emacs 29.1 or newer with built-in SQLite support.
- Core ETAF packages: `etaf`, `etaf-ui`, `etaf-db`, `etaf-doc`, `etaf-media`, `ebox`, `ecss`, and `ekp`.

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:zettel -->
### From the ETAF package archive (recommended)

```elisp
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(etaf-install-ensure '(zettel))
```

Or run `M-x etaf-install` and select `zettel` interactively.

### From a source checkout

All core framework packages live in [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf):

```sh
git clone https://github.com/emacs-taf/etaf.git
git clone https://github.com/emacs-taf/zettel.git
```

```elisp
(dolist (pkg '("ecss" "ekp" "ebox" "etaf" "etaf-ui" "etaf-doc"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/zettel")
(require 'zettel)
```
<!-- END:GENERATED:pkg-install-en:zettel -->

## Quick start

```elisp
(require 'zettel)
(zettel-open) ;; opens `zettel-default-directory' (seeds starter cards when empty)
```

### Usage and keybindings

Inside `*Zettel*`, press `?` for the searchable in-buffer help modal or `:` (`M-x etaf-palette`) for the command palette. `Tab` / `S-Tab` switches focus between the Left Sidebar and the Card Wall, `M-f` shows spatial jump labels on demand, `C-c v` toggles caret selection, and `Esc` / `C-g` pops the active modal, sheet, search, or filter layer.

| Key | Command | Action |
| --- | --- | --- |
| Arrows / `C-n/p/f/b` / `h/j/k/l` | `zettel-prev-col` / `zettel-next-row` / `zettel-prev-row` / `zettel-next-col` | Move across the 2D Card Wall (or prev/next card in Note Sheet) |
| `Tab` / `S-Tab` | `etaf-pane-next` / `etaf-pane-previous` | Switch between Left `#tag` Sidebar and Card Wall |
| Click / `RET` | `zettel-activate` | Open card in Note Sheet (or restore in Trash) |
| `[` | `zettel-back` | Step back along the `[[link]]` trail or close Note Sheet |
| `n` / `a` | `zettel-new` | Open borderless paper `New Note` sheet (`C-c C-c` saves onto Wall) |
| `c` | `zettel-capture` | Quick one-line capture via minibuffer |
| `e` / `o` | `zettel-edit` / `zettel-edit-source` | Edit inline on borderless paper (auto-updates backlinks on title change) / open native `.md` buffer |
| `m` / `#` / `x` | `zettel-move-group` / `zettel-tag-card` / `zettel-toggle-checkbox` | Move note(s) to folder group / edit `#tags` / toggle `- [ ]` task checkbox |
| `SPC` / `*` / `U` | `zettel-toggle-mark` / `zettel-mark-all` / `zettel-unmark-all` | Mark or unmark card(s) for batch move, tag, pin, merge, compile, or trash |
| `D` / `M` / `W` / `z` | `zettel-duplicate` / `zettel-merge-cards` / `zettel-compile-notes` / `zettel-random` | Duplicate card / merge cards / compile manuscript draft / open random note |
| `G` / `s` | `zettel-cycle-group-by` / `zettel-cycle-sort` | Cycle Wall grouping (`Off`/`Folder`/`#tag`) / cycle sort (`Updated`/`Created`/`Title`/`Links`) |
| `w` | `zettel-copy-wiki-link` | Copy `[[Note Title]]` wiki-link of selected card |
| `.` | `zettel-actions` | Context-aware action menu for focused card, multi-selection, or sidebar group/`#tag` |
| `t` / `f` | `zettel-filter` | Open Filter Notes modal |
| `1`..`5` / `0` | `zettel-filter-all` / `pinned` / `untagged` / `trash` / `orphans` / `ungrouped` | Jump directly to All Notes, Pinned, Untagged, Trash, Orphans, or Ungrouped |
| `P` / `\` | `zettel-cycle-placement` / `zettel-toggle-sidebar` | Cycle sheet placement (`right`/`bottom`/`top`/`left`/`center`) / toggle sidebar |
| `p` / `L` | `zettel-toggle-pin` / `zettel-insert-link` | Pin or unpin card(s) / append `[[wiki-link]]` to another card |
| `d` / `R` / `E` / `u` | `zettel-archive` / `zettel-restore` / `zettel-empty-trash` / `zettel-undo` | Trash (or delete focused sidebar group/`#tag`) / restore / empty Trash / atomic undo |
| `r` / `g` / `T` / `/` / `q` | `zettel-sync` / `zettel-cycle-theme` / `zettel-search` / `zettel-quit` | Sync disk files / cycle theme / search / dismiss layer or close |

Keybindings live on native Emacs keymaps `zettel-wall-map` and `zettel-sheet-map` (inspected directly by `C-h k` and reflected automatically in `?` help and `:` command palette), and can be customized either with standard `keymap-set` or through `zettel-keys`:

```elisp
(with-eval-after-load 'zettel
  (keymap-set zettel-wall-map "C-c n" #'zettel-new)
  (keymap-unset zettel-wall-map "p" t))

;; Or clear default single-key bindings (for Evil / Meow users):
;; (setopt zettel-keys nil)
```

See [docs/manual.md](docs/manual.md) for full configuration and storage details.

## Development

```sh
make -C apps/zettel check
python3 scripts/check-keyboard-a11y.py apps/zettel
```
