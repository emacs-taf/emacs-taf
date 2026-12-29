# Zettel Manual

`zettel` is a local-first spatial card-note workspace for Emacs built on ETAF, modeled on Google Keep and Heptabase. Every note lives on disk as a plain-text Markdown file (`<id>.md` at the root or `<group>/<id>.md` inside folder groups) while `.zettel/index.sqlite3` caches metadata, folder groups, hierarchical `#tags` (including YAML `tags:`), and `[[wiki-links]]` for instant browsing.

## Core Workflow

1. **Browse the Card Wall, Folder Groups & `#tag` Sidebar (`M-x zettel`)**:
   - Pinned cards sit at the top in `PINNED` above `OTHERS` on a content-fitted grid (3 columns on wide windows, 2 on medium, 1 on narrow), or press `G` (`zettel-cycle-group-by`) to partition the Card Wall live into collapsible folder-group or `#tag` sections.
   - Click any scope (`All Notes`, `Pinned`, `Ungrouped`, `Untagged`, `Trash`), folder group (`GROUPS`, `+` creates a new folder group), or `#tag` (`TAGS`) in the collapsible left sidebar (`\` toggles the sidebar; `Tab` / `S-Tab` switches between Sidebar and Card Wall; `t` opens the filter modal; `1`..`4` jumps to All Notes, Pinned, Untagged, or Trash).
   - Press `m` (`zettel-move-group`) on any card or inside the Note Sheet to move it into an existing or newly created folder group (or back to root `Ungrouped`, with lossless `u` undo; `[[wiki-links]]` never break across moves). Click any `#tag` chip or folder label on a card footer to filter, click `★/☆` (or press `p`) to pin or unpin, press `w` to copy `[[Note Title]]`, press `.` for the quick-action menu, and press `/` to search text, groups, tags, and links.
   - Move across cards with physical arrow keys, `C-n` / `C-p` / `C-f` / `C-b`, or `h` / `j` / `k` / `l` (or press `M-f` for on-demand jump hints).
2. **Write on Borderless Paper (`n` / `a` or `+ New  n`)**:
   - Click `+ New  n` in the top-right bar (or press `n`) to open a borderless paper `New Note` sheet without shifting or compressing the 3-column Card Wall. When browsing a folder group or `#tag` filter (or clicking `+ New` on a Wall section header), the new note automatically inherits that target folder group or `#tag` (`Clear` resets it to root). Start line 1 with `# Title` for an explicit heading, or write a quick untitled note directly; `M-TAB` completes existing `#tags` and `[[notes]]`, `C-c C-c` saves onto the Wall, and `Esc` / `C-g` cancels.
   - Opening `zettel` via `etaf-posframe` (`C-c e c`) summons a compact floating `New Note` panel over your active buffer and attaches its `file:line` source location automatically.
3. **Read, Edit, and Follow Links in the 5-Way Note Sheet (Single Click or `RET`)**:
   - Click any card once (or press `RET`) to open the Note Sheet (`right` drawer by default; press `P` or click the placement pill to cycle `right`, `bottom`, `top`, `left`, and `center`) over the gently dimmed Card Wall so your card widths, columns, and scroll position stay intact.
   - Click any `[[Card Title]]` wiki-link in the body or any row under `LINKED NOTES` (`← Backlink`, `→ Mentions`, and `✦ Related`) at the bottom of the sheet to jump across connected notes (`[` steps back along your breadcrumb trail).
   - Click the card's prose or press `e` to edit inline on borderless paper (`C-c C-c` saves, `C-c C-k` cancels), press `o` to open the underlying `.md` file in a native Emacs buffer with live `after-save-hook` sync, and click the dimmed backdrop or press `Esc` / `C-g` to return to the Wall.

## Storage Model

- **Markdown & subdirectories as single source of truth**: Each card is stored at `<zettel-default-directory>/<id>.md` (root `Ungrouped`) or `<zettel-default-directory>/<group>/<id>.md` (nested folder groups such as `emacs/etaf/20261229-a7c.md`), with a flat YAML frontmatter header (`id`, `title`, `source`, `pinned`, `archived`, `created`, `updated`; YAML `tags:` are indexed alongside inline `#tags`, and any extra user YAML keys are preserved on save). Creating or moving folders directly on disk is picked up automatically on startup and `r` / `g` (`zettel-sync`).
- **Rebuildable SQLite index**: `<zettel-default-directory>/.zettel/index.sqlite3` (`etaf-db`) compares file `(mtime, size)` on startup and `g` (`zettel-sync`) so unchanged files are skipped. If `.zettel/` is deleted or comes from an incompatible schema version, `zettel` backs up the old database to `.rebuild-<timestamp>` and rebuilds the index (including all folder groups) losslessly from disk `.md` files.

## Configuration Options

- `zettel-default-directory` (default `"~/Zettel"`): Directory path storing `.md` card files, group subdirectories, and `.zettel/index.sqlite3`.
- `zettel-seed-demo-on-empty` (default `t`): When non-nil, opening an empty directory seeds ten interconnected starter cards so the Card Wall and link graph can be explored immediately.
- `zettel-wall-group-by` (default `'none`): Default spatial grouping on the Card Wall (`'none` for flat `PINNED` / `OTHERS`, `'group` for collapsible folder-group sections, or `'tag` for collapsible `#tag` sections); cycled live inside `*Zettel*` with `G` (`zettel-cycle-group-by`).
- `zettel-sheet-placement` (default `'right`): Placement of the Note Sheet modal drawer (`'right`, `'left`, `'top`, `'bottom`, or `'center`); can also be cycled live inside `*Zettel*` with `P` (`zettel-cycle-placement`).
- `zettel-backdrop-brightness` (default `nil`): Optional `0.0..1.0` backdrop brightness factor for `zettel` modal sheets (`nil` inherits `etaf-ui-modal-backdrop-brightness`, default `0.86` subtle dimming; `1.0` disables dimming).
- `zettel-buffer-name` (default `"*Zettel*"`): Name of the mounted workspace buffer.
- `zettel-wall-map` / `zettel-sheet-map`: Static native Emacs keymaps active on the Card Wall and inside the open Note Sheet (`C-h k` and `keymap-set` compatible, reflected live into `?` help and `:` command palette).
- `zettel-keys`: Customizable list of `(KEY COMMAND LABEL)` triples compiled into `zettel-wall-map` (set to `nil` to clear default single-key bindings).
