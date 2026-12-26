<h1 align="center"><img src="design/etaf-logo.svg" alt="ETAF — Emacs Text Application Framework" width="480"></h1>

ETAF builds text applications from reusable Components above the independent [Ebox](https://github.com/emacs-taf/etaf/tree/main/packages/ebox) layout and rendering engine.

## Installation

In Emacs 29.1 or newer, evaluate this once and choose the framework or the component gallery. Package.el installs dependencies without Git, Python or a system compiler, and your existing configuration is preserved.

```elisp
;;; -*- lexical-binding: t; -*-
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(call-interactively #'etaf-install)
```

Then use `M-x etaf-install` to reopen installed targets offline and `M-x etaf-install-doctor` for capability checks. Update or remove packages with `M-x list-packages`; restart after an update or a failed installation. Do not mix package installations with source load paths for the same dependencies. See [installation and recovery](https://etaf.top/introduction/#installation).

## First View

Start with `etaf-view` and `etaf-mount`. Properties precede children in `(name :property value ... child ...)`; property values are ordinary Elisp. Evaluate the complete example, switch to `*etaf-hello*`, and activate “Say hello”:

<!-- etaf-example: hello -->
```elisp
;;; -*- lexical-binding: t; -*-
(require 'etaf)

(etaf-mount
 "*etaf-hello*"
 (etaf-view
  (column
    (text :font-weight 'bold "Hello")
    (box :ref 'hello :role 'button :tab-index 0
         :on-press (lambda () (message "Hello ETAF"))
      "Say hello"))))
```

A Component receives declared props and optional content through slots. Use the exact name passed to `etaf-define-component`; the registry creates no aliases. `(expr FORM)` evaluates one child expression. In a structural child position it may return nil, text, a typed Host or Component View, or a proper sequence of those values. Inside `text`, an expression must return a string.

<!-- etaf-example: card -->
```elisp
;;; -*- lexical-binding: t; -*-
(require 'etaf)

(etaf-define-component demo-card (&key title)
  :view
  (column
    (text :font-weight 'bold (expr title))
    (slot)
    (slot :name 'footer)))

(etaf-mount
 "*etaf-card*"
 (etaf-view
  (demo-card :title "Account"
    (text "Connected")
    (slot :name 'footer (text "Footer")))))
```

Use `:bindings` to initialize named state once per retained instance. The View and its callbacks use these handles directly. Add `:setup` for lifecycle work; `:render` and `etaf-node` remain available for programmatic View construction.

<!-- etaf-example: counter -->
```elisp
;;; -*- lexical-binding: t; -*-
(require 'etaf)

(etaf-define-component demo-counter ()
  :bindings ((count (etaf-ref 0)))
  :view
  (column
    (text (expr (format "Count: %d" (etaf-value count))))
    (box :role 'button :tab-index 0
         :on-press (lambda () (cl-incf (etaf-value count)))
      "Increment")))

(etaf-mount "*etaf-counter*" (etaf-view (demo-counter)))
```

Keep `etaf-value` reads inside the property or `expr` that should update. Event callbacks capture the named handles and the current render's lexical props. Use a lexical-binding `.el` file for reusable application code. `etaf-node` is available for programmatic View builders. Context, Data, and Behavior are optional capabilities.

Use exact catalog names such as `etaf-button` after `(require 'etaf-ui)`. Core does not load `.etaf` files: Playground treats them as inert structure, with its explicit companion registration handling executable Elisp.

## Performance records

ETAF provides an independent, opt-in, application-neutral timing recorder.  It consumes public Runtime observer reports without advice or private cross-package probes.  Runtime operations such as Event, mount, and refit are recorded automatically; Ebox flushes, Data, and SQLite stages inside the same operation are correlated by sequence.

```elisp
(require 'etaf)
;; In a buffer with a mounted ETAF Runtime:
(etaf-performance-mode 1)
;; Use any mounted ETAF application normally.
(etaf-performance-show)
```

For an interactive capture, run `M-x etaf-performance-clear` first.  After reproducing the operations, press `c` in the panel (or run `M-x etaf-performance-copy-report`) to copy a complete report.  Press `w` (or run `M-x etaf-performance-export`) to save the same report as an `.eld` file. The portable report includes the Emacs/display environment, power source, low-power mode, native-JIT state, system load, grouped p50/p95/max, individual operations, GC deltas, and ordered provider stages.  The panel header exposes the same environment context so a machine-wide slowdown is not mistaken for one package hotspot.

The `*ETAF Performance*` panel shows operation IDs, revision changes, total latency, GC deltas, and each flat provider stage in sequence.  Provider stages may overlap, so they are not presented as exclusive/self time.  Records are bounded by `etaf-performance-max-records`; disabling the mode only detaches the Runtime observer and never rewrites functions.  `etaf-performance-summary` computes operation p50/p95/max statistics on demand, while `etaf-performance-operation-stage-summary` groups one operation's flat stages by provider category.  `etaf-performance-records` returns defensive operation and stage copies; caller mutation cannot rewrite retained history. Pass a numeric observer runtime ID to `etaf-performance-records` to select one mount's history even when a buffer name is reused. Summary and report functions use all retained records when called without an argument; an explicit `nil` means an empty selection. The exported environment describes report creation, not each historical operation. These synchronous operation durations do not measure physical input-to-presentation latency; use the GUI verification and performance measurement workflows in the [workspace manual](https://github.com/emacs-taf/emacs-taf/blob/main/docs/manual.md) for per-action condition checks.

Use `etaf-performance-call-operation` or `etaf-performance-with-operation` to trace an arbitrary operation that has no built-in public boundary.  Both delegate to the same Runtime operation boundary; they do not create a second timer.

## Executable examples

The [`examples/`](examples/) directory contains five core-only runnable applications: retained state, Data Controller ownership, time-driven animation, controlled retained-layout resizing, and pure-ETAF GPU rendering. They are byte-compiled by `make check`.

```elisp
(add-to-list 'load-path "/path/to/etaf/packages/etaf/examples")
(require 'etaf)
(etaf-counter-example-open)
```

## Documentation

- [Package manual](docs/manual.md) · [中文手册](docs/manual.zh-CN.md)
- [Architecture](docs/architecture.md) · [中文架构](docs/architecture.zh-CN.md)
- [Reference manual](https://etaf.top/introduction/) · [参考手册（中文）](https://etaf.top/zh-cn/introduction/)
- [Runnable examples](examples/)

## Companion core packages

All core framework packages live together under `packages/` in [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf):

| Package | Role |
| --- | --- |
| [`ecss`](https://github.com/emacs-taf/etaf/tree/main/packages/ecss) | CSS cascade engine: selectors, specificity, custom properties and computed styles. |
| [`ekp`](https://github.com/emacs-taf/etaf/tree/main/packages/ekp) | Knuth–Plass paragraph line breaking, with optional prebuilt C module. |
| [`ebox`](https://github.com/emacs-taf/etaf/tree/main/packages/ebox) | Box, Flex and Grid layout, rendering and incremental buffer publication. |
| [`etaf-ui`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-ui) | Official UI Component catalog (`etaf-ui-*`): buttons, forms, panels, tables, navigation and window shells. |
| [`etaf-media`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-media) | Native video playback, GPU overlay, audio sidecar and media cards. |
| [`etaf-doc`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-doc) | Shared Markdown, QuickJS Mermaid/MathJax, asset caches and editorial widgets. |
| [`etaf-ext`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-ext) | Universal extension engine, built-in highlighter/exporter and Extension Manager. |
| [`etaf-gamekit`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-gamekit) | Game definitions, independent instances and Godot / OpenSpiel bridges. |
| [`etaf-install`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-install) | Official `package.el` installer, capability doctor and native module manager. |

Data controllers, SQLite persistence (`etaf-db-*`), animations and floating child-frame panels (`etaf-posframe-*`) are built directly into `etaf` and autoloaded on demand; there are no separate `etaf-data`, `etaf-db` or `etaf-posframe` installs.

## Source development

For checkout-based development, clone [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) and add `ecss`, `ebox` and `etaf` from `packages/` to `load-path`. ETAF declares ECSS directly to preserve deferred cascade values when resolving Theme tokens. ETAF uses Ebox as its retained node, layout, focus, input and buffer engine; applications stay on ETAF public APIs.

```elisp
(dolist (pkg '("ecss" "ebox" "etaf"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(require 'etaf)
```

For interactive speed, run `make native` in the `ebox` and `etaf` package directories after each update. Each target byte-compiles its package and stores native code in your `eln-cache`, which Emacs loads in place of the bytecode without further configuration, even when JIT native compilation is disabled. A source file edited later runs as bytecode until the next `make native`.

Run the complete local gate:

```sh
make check EMACS=/Applications/Emacs.app/Contents/MacOS/Emacs
```

The core gate byte-compiles the implementation, runs the core and Data tests, and checks documentation/API boundaries. Run `make check` in sibling package directories such as `etaf-ui` for their independent gates; none is loaded by the core facade.



## Development

Before submitting a change, run `make check`; `make structure-check` is the fast organization gate.

[Reference manual](https://etaf.top/introduction/) · [docs/architecture.md](docs/architecture.md) · [CHANGELOG.md](CHANGELOG.md)

`make check` runs structure checks, compilation and every auto-discovered `ert-deftest` scenario under `tests/` using the `load_path` and `support` configuration in [tests/acceptance.json](tests/acceptance.json). `make test` runs the same public API suite. GUI and performance checks use separate targets.

## Source layout

Add the repository root to `load-path` and require `etaf`. The root entry loads the implementation in `lisp/` and documents the supported public APIs in its Commentary. Package archives include both the root entry and `lisp/`.
