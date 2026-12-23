# etaf-data

Reactive data controllers, path-level stores, asynchronous loader lifecycles, run-to-completion subprocesses, and stale-while-revalidate list caches for ETAF.

## Usage

```elisp
(require 'etaf)
(require 'etaf-data)

(let* ((source (etaf-data-memory-source '((:id 1 :name "Ada")) :id-key :id))
       (ctrl (etaf-data-controller source :auto-load t)))
  (etaf-value (etaf-data-items ctrl)))
```

See [docs/architecture.md](docs/architecture.md) for module responsibilities and `etaf-data.el` for the full public API inventory.

## Verification

```sh
make -C core/packages/etaf-data check
```
