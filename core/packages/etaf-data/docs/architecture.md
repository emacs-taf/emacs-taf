# etaf-data Architecture

`etaf-data` is a Ring 2 core package layered directly over `etaf`.

## Modules

- `lisp/etaf-async.el`: lazy asynchronous loader descriptors (`etaf-async`) with timeout, cancellation and single-settlement guards.
- `lisp/etaf-data-controller.el`: capability-based data sources (`etaf-data-source`, `etaf-data-memory-source`) and reactive pagination/mutation/selection controllers (`etaf-data-controller`). Registers Data Controller formatters into `etaf-inspect-value-preview-functions` and `etaf-inspect-binding-format-functions`.
- `lisp/etaf-store.el`: path-level fine-grained reactive state stores (`etaf-store-create`) allocating path cells lazily via `etaf-lazy-ref`.
- `lisp/etaf-process.el`: non-blocking run-to-completion subprocess wrapper (`etaf-process-run`) deferring delivery out of active render/tracking passes via `etaf-render-phase-p` and `etaf-reactive-tracking-p`.
- `lisp/etaf-list-cache.el`: stale-while-revalidate list cache with backoff and background revalidation scheduling.
