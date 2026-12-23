# etaf-ext Architecture

## Purpose and Layering

`etaf-ext` sits above `etaf`, `etaf-ui`, `etaf-shell`, `etaf-db`, and `etaf-posframe` and consumes only their declared public APIs. It never calls `ebox-` primitives or internal `etaf--` / `etaf-ui--` symbols. Within `etaf-ext`, built-in universal extensions (`etaf-ext-highlight` and `etaf-ext-export`) sit strictly above the engine core (`etaf-ext-core` / `etaf-ext-runtime`) with zero upward dependencies, while external extension packages (such as `etaf-translate` and user scripts) depend unidirectionally on `etaf-ext` and standalone developer tools such as `etaf-devtools` remain completely independent.

```
ecss -> ebox -> etaf -> etaf-ui / etaf-shell / etaf-db / etaf-posframe -> etaf-ext
                                                                              ^
                                                          +-------------------+------------+
                                                          |                                |
                                                   etaf-translate                     user scripts
```

## Module Responsibilities (Strictly Acyclic DAG)

- `etaf-ext.el`: Root feature entry, authoritative Public API Commentary, autoload declarations, and ordered module loading.
- `lisp/etaf-ext-core.el`: Error conditions (`etaf-ext-error`, `etaf-ext-permission-error`), customization options, manifest validation (`etaf-ext-register`, `etaf-ext-define`), `on-match` / `on-command` / conditional activation, priority-sorted registry, and Runtime matching (`etaf-ext-match-p`).
- `lisp/etaf-ext-store.el`: Native SQLite WAL storage with in-memory hash fallback, namespaced KV primitives, and persisted global enablement, per-app `allow`/`deny` policies, and user keybinding overrides.
- `lisp/etaf-ext-runtime.el`: Per-Runtime attachment lifecycle, strict permission-checked Context API (`etaf-ext-present`, `etaf-ext-ctx-trigger`, `etaf-ext-refresh-badge`, `etaf-ext-sync`), public theme token helper (`etaf-ext-theme`) and context lookup (`etaf-ext-context`), shared commit-revision Host tree cache, shared scroll observers, per-extension debouncing, circuit-breaker error isolation, pure mode, theme-change dispatch, compact mode-line indicator, and callback hooks inverted for `etaf-ext-keys` / `etaf-ext-ui`.
- `lisp/etaf-ext-keys.el`: Command-first two-pass keybinding resolver, conflict firewall (`etaf-ext-check-key-conflict`, `etaf-ext-command-bindings`), persisted user override API (`etaf-ext-set-key`, `etaf-ext-reset-key`), collision-free prefix allocator, unified two-step dispatcher (`etaf-ext-dispatch`), and `etaf-palette-providers` integration for ETAF's unified command palette (`etaf-palette`).
- `lisp/etaf-ext-ui.el`: Responsive Chrome-style Extension Manager (`etaf-ext-manage`, `etaf-ext-manage-popup`) built with `etaf-app-open` (`:mode-line t`), live conflict visibility and interactive key rebinding, reactive theme derivation, and 4-tier hover discipline.
- `lisp/etaf-ext-highlight.el`: Built-in universal span highlighter and companion note card extension (`etaf-ext-highlight-*`), depending strictly downward on `etaf-ext-core` and `etaf-ext-runtime`.
- `lisp/etaf-ext-export-color.el`: Export error (`etaf-ext-export-error`), customization options, color normalization, perceptual dark-to-light paper remapping, Emacs face resolution, display property parsing, and intrinsic media header probing.
- `lisp/etaf-ext-export-snapshot.el`: Rendered ETAF buffer capture, font metrics, pixel-aligned line runs, multi-row sliced image stitching, and tight content-column bounds.
- `lisp/etaf-ext-export-svg.el`: Smart page breaking (A4 / Letter / continuous single-page), XML/SVG escaping, namespace-scoped inline SVG vector embedding, raster base64 embedding, standalone SVG page emission, and paper preview sheet composition.
- `lisp/etaf-ext-export-pdf.el`: `rsvg-convert` discovery and doctor report (`etaf-ext-export-doctor`), SVG/PDF file writers, option validation, export completion notifications, and public `etaf-ext-export-svg` / `etaf-ext-export-pdf` commands.
- `lisp/etaf-ext-export-preview.el`: Persisted export preference helpers and live zero-browser vector Export Preview workspace (`etaf-ext-export`).
- `lisp/etaf-ext-export-ui.el`: Compact floating export popup (`etaf-ext-export--popup-view`), theme/detach hooks, and declarative `etaf-ext-export-register`.

## Data Flow and Key Invariants

1. **Zero intra-package cycles**: All `lisp/*.el` modules form a strict downward DAG verified by Tarjan SCC (`0` cyclic modules). `etaf-ext-runtime` invokes key synchronization and manager entrypoints through registered callback variables rather than upward `declare-function` edges.
2. **Single authoritative Host tree**: Applications remain the sole owners of DOM/Host truth. Extensions read detached snapshots via `etaf-ext-tree` (cached per Runtime and `etaf-runtime-revision`, invalidated on `etaf-runtime-after-commit-functions`) and mutate only their own presentation owner slot (`etaf-ext-decorate`, `etaf-ext-companion`, `etaf-ext-override`, `etaf-ext-present`) or named root overlay (`etaf-ext-set-overlay`).
3. **No feedback loops**: Setting presentations or overlays does not fire `etaf-runtime-after-commit-functions`, preventing infinite commit cascades when multiple extensions update simultaneously.
4. **Coexistence and clean teardown**: Each extension uses its extension ID symbol as owner key across Host presentation buckets, named root overlays, and Runtime extension key layers. Detaching an extension, disabling it, tripping its circuit breaker, or toggling Pure Mode clears every presentation, overlay, popup, timer, and key layer owned by that ID without touching any other extension or application state.
5. **Conflict-free key resolution**: `etaf-ext-keys` reconciles all extension key layers together per Runtime in two passes (user explicit overrides before suggested keys). Extension layers register via `etaf-runtime-set-key-layer`, strictly below Host `:keys` and framework defaults (`Tab`, `ESC`, `?`, `M-g`), and suggested keys colliding with `global-map`, active minor modes, app keys, printing keys, or higher-priority extensions are skipped and surfaced in `etaf-ext-command-bindings` and `etaf-ext-manage`.
6. **Fault isolation**: Every extension lifecycle callback and command runs inside `etaf-ext--safe-call`. Consecutive failures increment a per-extension streak; reaching `etaf-ext-circuit-breaker-threshold` automatically suspends the extension, detaches it from every live Runtime, and records the error trace for inspection in `etaf-ext-manage`.
7. **Weak Runtime tables**: Attachment maps, tree caches, scroll observers, and pure-mode flags use weak-key hash tables keyed by `etaf-runtime`, paired with explicit cleanup on `etaf-runtime-unmount-functions`, preventing buffer or Runtime memory leaks.
