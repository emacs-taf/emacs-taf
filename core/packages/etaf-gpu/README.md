# etaf-gpu

Exclusive GPU paint-target backend bridging ETAF and Ebox layout trees to EGFX.

## Usage

```elisp
(require 'etaf)
(require 'etaf-gpu)

(etaf-mount (get-buffer-create "*demo*")
            (etaf-view (box (text "Hello GPU")))
            '(:renderer auto))
```

Loading `etaf-gpu` automatically registers the `gpu` and `gpu-mock` renderers via `etaf-register-renderer`. See [docs/architecture.md](docs/architecture.md) for pipeline details.

## Verification

```sh
make -C core/packages/etaf-gpu check
```
