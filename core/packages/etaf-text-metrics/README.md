# etaf-text-metrics

Shared Ring 0 text measurement, Unicode/CJK kinsoku classification, grapheme clustering, window usable width, and debounced display-change watching for ETAF packages (`ekp`, `ebox`, and downstream engines).

## Usage

```elisp
(require 'etaf-text-metrics)

;; Buffer-context pixel width and size
(etaf-text-metrics-string-pixel-width "Hello 世界")
(etaf-text-metrics-string-pixel-size "Hello 世界" (current-buffer))

;; CJK, kinsoku, and grapheme clustering
(etaf-text-metrics-cjk-char-p ?汉)
(etaf-text-metrics-kinsoku-no-start-p ?。)
(etaf-text-metrics-cluster-end "e\u0301x" 0 3)

;; Window usable inner pixel width
(etaf-text-metrics-window-usable-width (selected-window))

;; Debounced display-change watcher
(etaf-text-metrics-watch-display
 'my-engine
 (lambda (reasons) (message "Display changed: %S" reasons))
 0.05)
(etaf-text-metrics-unwatch-display 'my-engine)
```

See [docs/manual.md](docs/manual.md) for the reference manual and `etaf-text-metrics.el` for the authoritative public API list.

## Verification

```sh
make -C core/packages/etaf-text-metrics check
```
