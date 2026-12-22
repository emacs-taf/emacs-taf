# Tabella User Manual

`Tabella` organizes local Markdown pages and structured multi-view databases inside one Git-friendly directory, indexed by an `etaf-db` SQLite cache.

## Workspace Layout

```text
<workspace>/
├── .tabella/
│   ├── workspace.json       # Workspace name, home page, and favorites (Git-tracked)
│   └── index.sqlite3        # Rebuildable etaf-db SQLite index (git-ignored)
├── pages/                   # Standalone Markdown pages
├── bases/<slug>/
│   ├── base.json            # Property schema, named views, calculations, visibility
│   ├── rows.jsonl           # Unmaterialized lightweight records (one JSON per line)
│   └── items/*.md           # Materialized record pages with flat YAML frontmatter
└── assets/                  # Local images and attachments
```

Markdown frontmatter places structural Tabella metadata under the `tabella.*` namespace (`tabella.id`, `tabella.parent`, `tabella.base`, `tabella.order`, `tabella.pinned`, `tabella.archived`, `tabella.icon`, `tabella.created`, `tabella.updated`), keeping `title` and all user properties flat at top level alongside any unknown external YAML keys.

## Configuration Variables (`defcustom`)

| Variable | Default | Purpose |
| --- | --- | --- |
| `tabella-default-workspace` | `~/Tabella` | Default workspace directory opened by `M-x tabella` / `M-x tabella-open`. |
| `tabella-buffer-name` | `"*Tabella*"` | Name of the mounted ETAF application buffer. |
| `tabella-sidebar-width` | `25` | Default column width of the collapsible left Sidebar on wide viewports (≥ 126 columns). |
| `tabella-peek-style` | `side-peek` | Default opening mode for database records: `side-peek`, `center-peek`, or `full-page`. |
| `tabella-peek-width-ratio` | `0.44` | Fraction of main canvas width allocated to the Side Peek drawer. |
| `tabella-split-preview-side` | `left` | Window side (`left` or `right`) used when opening native Markdown source via `v`. |
| `tabella-confirm-archive` | `nil` | When non-nil, prompt before archiving a page or record (`u` always restores the last archive). |
| `tabella-seed-demo-on-empty` | `t` | When non-nil, populate a starter workspace when opening an empty directory. |
| `tabella-keys` | *(see README)* | Customizable `(KEY COMMAND LABEL)` binding list; set to `nil` to unbind single keys. |

## Headless API

Consumers and automation scripts require only `(require 'tabella)`:

- `tabella-create` / `tabella-view` / `tabella-state` / `tabella-destroy`
- `tabella-create-page` / `tabella-create-base` / `tabella-create-record`
- `tabella-update-record` / `tabella-materialize-record`
- `tabella-query-base` / `tabella-calculate-column`
- `tabella-sync` / `tabella-doctor`
