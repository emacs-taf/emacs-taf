# Workspace development instructions

Five-layer colocated Git + `jj` monorepo (`core/packages/`, `devtools/`, `manual/`, `apps/`, `games/`; registered in `workspace.json`, with GitHub Actions `project.yml` projecting packages to standalone repos). Automated gates (`make structure-check`, `make -C <layer>/<pkg> check`) enforce directory layout, public API Commentary boundaries, interactive command exports, lexical-binding cookies, Emacs 29 portability, keyboard a11y (`:tab-index`), and Elisp AST rules.

## Workflow and commands

- Look up and run Lisp with `python3 scripts/elisp.py def|refs|run` instead of guessing line ranges or writing `-L` chains.
- Edit directly in `default@` aligned with `main`; never commit, push, or publish unless explicitly requested, and never touch unrelated unfinished files.
- Validate edited packages with `make -C <layer>/<pkg> check` and `make structure-check` (plus `make check-affected JOBS=4` when editing shared providers like `ebox`, `etaf`, `etaf-ui`, `etaf-doc`; `make structure-check` and `make check-affected` automatically run impacted `tests/tools/` tests when `scripts/` or workspace manifests change, and `make tool-check` runs the full `tests/tools/` suite).
- Consumers and tests require only root `<pkg>.el` public APIs—never internal `lisp/` libraries or private `--` helpers. Write public-behavior-only ERT tests.
- Reserve the `etaf-*` prefix for framework modules and direct clients or wrappers of external services/modes (`etaf-bili`, `etaf-telega`, `etaf-weread`, `etaf-org`); give original standalone product applications an independent product name without the `etaf-` prefix (such as `tabella`, `zettel`, `maillist`).
- Fix warnings, lint errors, and test failures at the source; never silence them with `ignore-errors`, wider `condition-case`, or weakened checks.
- Keep package `docs/` and `<pkg>.el` Commentaries present-tense and aligned with implemented behavior (no process narration or stage codenames).

## Real GUI verification

- Run all graphical tests, render probes, and visual acceptance under the user's real full Emacs configuration (`pi-skill eac` or `pi-skill eac instance open --name <name>`, closed on exit; never steal focus with `raise-frame`, `select-frame-set-input-focus`, or `open -a`). Never launch `emacs -Q` or `-q` for GUI verification (`-Q` is strictly for headless `--batch` checks and clean `etaf-install` gates).
- Batch checks never certify GUI layout or input latency; verify interactive states across wide, medium, narrow, and short windows in both light and dark themes.

## UI, hover, and geometry judgment calls

- New interfaces or visual redesigns require an approved rendered SVG mockup before ETAF implementation, followed by live GUI capture comparison.
- Express typography hierarchy with color, weight, spacing, and position (never `:font-size` in app/game views except explicit document headings). Never hardcode font families in GPU/custom paint targets; resolve active Latin/CJK stacks from the live frame.
- Build icons, borders, dividers, progress bars, and badges with faces and `etaf-ui` components rather than inline SVG or `create-image` controls.
- **Earned hover**: apply hover only to unselected single-line independent buttons, tabs, links, or homogeneous list items. Never apply hover (or `:pointer 'hand` on already-active controls) to active/selected/editing/no-op states, spatial preview grids, compound rows hosting nested controls/matrices, data-viz micro-tiles, wrapped multi-line prose, tinted semantic CTAs, text inputs, or read-only chrome. Never put container `mouse-face` over mixed-color children; scope hover to the homogeneous label node and derive all state colors from Theme tokens.
- **Invariant box geometry**: never toggle border presence, padding, margins, or label widths on state change. Keep stateful toggle labels equal-width, and anchor controls so variable-width dynamic text never shifts clickable targets horizontally.
