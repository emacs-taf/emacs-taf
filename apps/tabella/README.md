# Tabella

`Tabella` is a local-first structured knowledge and database workspace for Emacs built on [ETAF](https://github.com/emacs-taf/etaf). It pairs Git-friendly plain-text files (standard Markdown pages with flat `tabella.*` YAML frontmatter, `base.json` schemas/views, and `rows.jsonl` lightweight records) with a rebuildable `etaf-db` SQLite index.

## Capabilities

- **Calm two-pane canvas + on-demand Peek**: collapsible left Sidebar (`w`), wide Main Canvas (`t`) with ultra-thin breadcrumb topbar, and on-demand right **Side Peek** (`r`) or **Center Peek** modal that reuse the full Page view.
- **Dual-track storage (`Row = Page = File`)**: disk plain-text files remain the single source of truth; `.tabella/index.sqlite3` rebuilds losslessly from disk if removed. Lightweight records in `rows.jsonl` materialize atomically into standalone Markdown pages under `bases/<slug>/items/` on demand, and pre-existing plain `.md` directories open without modifying untouched files.
- **Notion-style Page view**: bold title, borderless two-column inline property table directly beneath the title, `etaf-doc` Markdown rendering (tables, syntax-highlighted code blocks, callouts, checklists, Mermaid/MathJax), `a` block-insert menu, `e` jump-to-source, and `v` side-by-side live editing.
- **Minimalist Table & Kanban Board views**: 9 dynamic property types (`title`, `text`, `number`, `select`, `multi_select`, `status`, `date`, `checkbox`, `url`), clean underline View Tabs, progressive Filter/Sort toolbar, Table `[OPEN]` triggers and 3-family `Calculate` summary footers, Board capsule column headers and collapsed `Hidden` group rail.
- **Host theme & keyboard accessibility**: colours derive dynamically from the active Emacs theme via `etaf-ui-host-theme-ref`, the native Emacs mode-line stays intact, and all interactive controls honour ETAF's keyboard navigation contract.

## Requirements

- Emacs 29.1 or newer with built-in SQLite support.
- Core ETAF packages: `etaf`, `etaf-ui`, `etaf-db`, `etaf-doc`, `etaf-media`, `ebox`, `ecss`, and `ekp`.

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:tabella -->
> `tabella` is currently incubating in the monorepo. Install from a source checkout of [`emacs-taf/emacs-taf`](https://github.com/emacs-taf/emacs-taf) (or [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) + this package):

```elisp
(dolist (pkg '("ecss" "etaf-text-metrics" "ebox" "etaf" "etaf-anim" "etaf-data" "etaf-db" "etaf-ui" "etaf-shell" "etaf-doc"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/tabella")
(require 'tabella)
```
<!-- END:GENERATED:pkg-install-en:tabella -->

## Quick start

```elisp
(require 'tabella)
(tabella-open) ;; opens `tabella-default-workspace' (seeds a starter workspace when empty)
```

### Usage and keybindings

Inside `*Tabella*`, press `?` for the searchable in-buffer help modal (`w`/`t`/`r` direct region focus, `1`..`9` in-region quick-reach, `Tab`/`S-Tab`, `M-g`, `M-f`, `C-c v`, and `Esc` layered dismiss).

| Key | Command | Action |
| --- | --- | --- |
| `C-k` | `tabella-command-palette` | Global quick switcher & workspace search |
| `\` | `tabella-toggle-sidebar` | Collapse or expand the left Sidebar |
| `[` / `]` | `tabella-go-back` / `tabella-go-forward` | Navigate back / forward in history |
| `{` / `}` | `tabella-narrower-page` / `tabella-wider-page` | Narrow / widen Page reading measure |
| `M-1`..`M-3` | `tabella-view-1`..`tabella-view-3` | Switch active Base view tab (Table / Board) |
| `h`/`j`/`k`/`l` | `tabella-prev-col` / `tabella-next-item` / `tabella-prev-item` / `tabella-next-col` | Move cell or card cursor |
| `H` / `L` | `tabella-board-move-left` / `tabella-board-move-right` | Move Board card across status columns |
| `RET` | `tabella-activate` | Activate focused control or open Peek |
| `o` / `O` | `tabella-open-peek` / `tabella-cycle-peek` | Open record in Peek / cycle Side, Center, Full Page |
| `e` / `v` | `tabella-edit-source` / `tabella-toggle-split` | Edit native Markdown source / toggle side-by-side live split |
| `a` / `A` | `tabella-add` / `tabella-add-base-or-col` | Context add (new row/card or Page block menu) / add Base or column |
| `c` | `tabella-capture` | Quick capture a new Page or Base record |
| `x` | `tabella-toggle-or-step` | Toggle checkbox or advance status |
| `m` | `tabella-materialize` | Materialize lightweight row into standalone `.md` page |
| `f` / `s` | `tabella-filter` / `tabella-sort` | Configure view filter / sort |
| `G` / `C` | `tabella-toggle-hidden` / `tabella-cycle-calc` | Toggle hidden Board groups / cycle Table column Calculate footer |
| `P` / `d` / `u` | `tabella-toggle-pin` / `tabella-archive` / `tabella-undo` | Star favorite / archive (soft delete) / undo |
| `g` / `T` / `/` / `q` | `:refresh` / `:theme` / `:search` / `:close` | Sync from disk / cycle theme / view search / close |

Keybindings are configured through `tabella-keys` (a list of `(KEY COMMAND LABEL)` triples) plus ETAF's standard action overrides (`etaf-key-app-overrides`). Run `M-x customize-variable RET tabella-keys`, or customize in your init file:

```elisp
(with-eval-after-load 'tabella
  ;; Rebind `o' to `C-c o' and unbind `P':
  (setq tabella-keys
        (cons '("C-c o" tabella-open-peek "Open Peek")
              (assoc-delete-all "P"
                                (assoc-delete-all "o" (copy-sequence tabella-keys))))))

;; Or disable all default single-key bindings (for Evil / Meow users):
;; (setq tabella-keys nil)
```

See [docs/manual.md](docs/manual.md) for full configuration and storage details.

## Development

```sh
make -C apps/tabella check
python3 scripts/check-keyboard-a11y.py apps/tabella
```
