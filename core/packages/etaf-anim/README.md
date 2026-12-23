# etaf-anim

Time-driven reactive animations for ETAF (`etaf-transition`, `etaf-spring`, `etaf-animation-frames`, `etaf-animation-tick`, and `etaf-animation-timeline`).

## Usage

```elisp
(require 'etaf)
(require 'etaf-anim)

(let* ((target (etaf-ref 0))
       (shown (etaf-transition target :duration 0.25 :easing 'ease-out)))
  (etaf-set-value target 100)
  (etaf-value shown))
```

See [docs/architecture.md](docs/architecture.md) for the shared clock and interpolation design, and `etaf-anim.el` for the full public API inventory.

## Verification

```sh
make -C core/packages/etaf-anim check
```
