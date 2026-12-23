# etaf-data Architecture

`etaf-data` is a Ring 2 core package layered directly over `etaf`.

## Modules

- `lisp/etaf-async.el`: lazy asynchronous loader descriptors (`etaf-async`) with timeout, cancellation and single-settlement guards.
- `lisp/etaf-data-source.el`: capability-based data sources (`etaf-data-source`, `etaf-data-memory-source`) and synchronous page preparation (`etaf-data-source-load-page`).
- `lisp/etaf-data-controller.el`: reactive pagination, mutation reconciliation, and selection controllers (`etaf-data-controller`). Registers Data Controller formatters into `etaf-inspect-value-preview-functions` and `etaf-inspect-binding-format-functions`.
- `lisp/etaf-store.el`: path-level fine-grained reactive state stores (`etaf-store-create`) allocating path cells lazily via `etaf-lazy-ref`.
- `lisp/etaf-process.el`: non-blocking run-to-completion subprocess wrapper (`etaf-process-run`) deferring delivery out of active render/tracking passes via `etaf-render-phase-p` and `etaf-reactive-tracking-p`.
- `lisp/etaf-cli-service.el`: reusable asynchronous JSON-CLI service handle (`etaf-cli-service-create`) with package-root lookup, per-key superseding cancellation, built-in timeouts, UTF-8 JSON decoding, effect-scope disposal, and synchronous execution (`etaf-cli-service-call-sync`).
- `lisp/etaf-list-cache.el`: stale-while-revalidate list cache with backoff and background revalidation scheduling.
