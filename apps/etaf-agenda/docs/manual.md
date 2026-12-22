# ETAF Agenda Manual

`etaf-agenda` is a local-first personal agenda for Emacs built on ETAF. Today, Calendar, List, Projects, Habits, and Review share one local SQLite database (`etaf-db`) and render inside a single `*Agenda*` buffer with borderless surface layering and full keyboard control.

## Core Workflow

1. **Daily Execution (`M-x etaf-agenda-open`, `M-1`..`M-6`)**:
   - **Today (`M-1`)**: Shows overdue items (with `M` to pull all overdue to today), scheduled events, tasks, notes/questions, migrated entries, and a quick-check habit strip.
   - **Calendar (`M-2`)**: Cycles Year, Month, and 7-day Week views (`W`, `[` / `]`, `T`) with an accompanying day agenda pane.
   - **List (`M-3`)**: Groups entries by Time, Area, Project, or Status (`g`), toggles completed items (`H`), and windows long groups for constant-time switching.
   - **Projects (`M-4`)**: Tracks real task completion progress per project and stage with inline edit, archive, delete, and stage creation (`A`, `P`).
   - **Habits (`M-5`)**: Displays a compact 21-day square-tile check-in matrix (`h`/`l` cursor day, `x` check in, `RET` habit drawer).
   - **Review (`M-6`)**: Summarizes monthly completion metrics, area/project breakdowns, clickable completion heatmap, migration alerts, and Trash (`R` restore, `d` purge).
2. **Keyboard-First Capture (`a` or `M-x etaf-agenda-capture`)**:
   - Press `a` for a borderless single-line capture bar (`Enter` creates, `C-RET` batch-creates the next entry).
   - Press `Tab` or `Down` to expand progressive 2D attribute rows (`Up`/`Down` moves rows, `Left`/`Right` picks directly, `Space` toggles tags or estimates).
   - Type `@`, `+`, or `#` anywhere (including directly after CJK characters) to trigger single-line inline completions (`Tab` accepts). Natural-language tokens (`tomorrow`, `15:00-16:00`, `P1`, `~45m`, `due:fri`, `repeat:weekly`, `daily`) work in both English and Chinese.
3. **Navigation, Actions, and Discovery**:
   - `Tab` / `S-Tab` switches between Sidebar, Main Workspace, and on-demand Detail Rail; `j`/`k`, `J`/`K`, and `C-d`/`C-u` move rows, groups, and half-pages.
   - `;` (active pane) and `F` / `M-f` (full canvas) show zero-occlusion quick-jump hints.
   - `.` opens the single-key inline item action bar (`x` Done, `o` Details, `e` Edit, `m` Move, `d` Delete), `:` opens the searchable command palette, `/` runs debounced search, `RET` opens the right-rail inspector, `u` undoes the last mutation, `V` switches visual theme, `L` switches UI language, and `?` opens live keyboard help.

## Storage Model

All entries, areas, projects, stages, habit check-ins, and migrations live in one local SQLite file at `etaf-agenda-database-file` (default `~/.emacs.d/etaf-agenda/agenda.sqlite3`). Directories and tables initialize automatically on first open, and older schemas migrate in order.

## Configuration Options

- `etaf-agenda-database-file` (default `~/.emacs.d/etaf-agenda/agenda.sqlite3`): SQLite database path opened by `etaf-agenda-open` and targeted by global `etaf-agenda-capture`.
- `etaf-agenda-buffer-name` (default `"*Agenda*"`): Name of the mounted agenda buffer.
- `etaf-agenda-language` (default `"en"`): UI display language; built-in locales are `"en"`, `"zh-CN"`, `"ja"`, `"es"`, `"fr"`, and `"de"` (can also be switched live with `L`).
- `etaf-agenda-theme` (default `'inherit`): Unified per-app theme provisioned via `etaf-app-register` (`'inherit` follows `etaf-ui-theme-family` and `etaf-ui-theme-appearance`, or set to any built-in/custom theme family symbol, `'native`, or `(:family FAMILY :appearance APPEARANCE)`).
- `etaf-agenda-section-limit` (default `16`): Initial visible rows mounted per section before progressive expansion.
- `etaf-agenda-key-bindings` (default `nil`): Optional alist of `(ACTION-KEY . KEY-STRING)` overrides for application actions (for example `((:add . "n") (:toggle . "SPC"))`).
