# etaf-text-metrics Manual

`etaf-text-metrics` is a Ring 0 package with zero external Emacs package dependencies (`Emacs 29.1+`). It provides shared low-level primitives for pixel text measurement, CJK and kinsoku character classification, Unicode grapheme clustering, usable window width calculation, and debounced display-change watching.

## Pixel Measurement

- `etaf-text-metrics-string-pixel-width (string &optional buffer)` measures the rendered pixel width of `STRING` under `BUFFER`'s local display metrics. On Emacs 31+, it delegates directly to the native two-argument `string-pixel-width`; on Emacs 29 and 30, it synchronizes canonical display buffer-locals into a single reusable hidden buffer `" *etaf-text-metrics*"` and calls `buffer-text-pixel-size`.
- `etaf-text-metrics-string-pixel-size (string &optional buffer)` returns `(WIDTH . HEIGHT)` in pixels using the same hidden measurement buffer with `BUFFER`'s display settings.
- `etaf-text-metrics-buffer-locals ()` returns a fresh copy of the canonical list of display-metric buffer-local variable symbols so layout caches can construct accurate metric keys.

## CJK, Kinsoku, and Grapheme Clustering

- `etaf-text-metrics-cjk-char-p (char)` matches canonical CJK ideograph, kana, Hangul, CJK punctuation/symbol, and fullwidth codepoint ranges.
- `etaf-text-metrics-cjk-fullwidth-punct-p (char)` matches full-width CJK punctuation while excluding full-width alphanumerics (`U+FF10..FF19`, `U+FF21..FF3A`, `U+FF41..FF5A`) and ideographic space (`U+3000`).
- `etaf-text-metrics-kinsoku-no-start-p (char)` returns non-nil for closing and prohibited line-start punctuation across both CJK and Latin typography.
- `etaf-text-metrics-kinsoku-no-end-p (char)` returns non-nil for opening brackets/quotes (`Ps`/`Pi`) and currency prefix characters that must not end a wrapped line.
- `etaf-text-metrics-extension-char-p (char)` matches combining marks, variation selectors, skin-tone modifiers, and ZWJ (`U+200D`).
- `etaf-text-metrics-regional-indicator-p (char)` matches regional indicator symbols (`U+1F1E6..U+1F1FF`).
- `etaf-text-metrics-cluster-end (string start end)` returns the exclusive end index of the grapheme cluster beginning at `START` before `END`.
- `etaf-text-metrics-zero-width-attaching-p (char)` matches zero-width characters that attach to the preceding glyph (`Mn`/`Mc`/`Me`, ZWJ/ZWNJ, CGJ, WJ, BOM/ZWNBSP, and variation selectors).

## Window Width

- `etaf-text-metrics-window-usable-width (&optional window)` returns the usable inner pixel width of `WINDOW` (defaulting to the selected window), accounting for fringes, margins, scroll bars, and the reserved continuation/truncation glyph column when no right fringe is present.

## Display-Change Watcher

- `etaf-text-metrics-watch-display (key callback &optional debounce)` registers `KEY` so `CALLBACK` is called with `(REASONS)` after `DEBOUNCE` seconds (default `0.05`) whenever window geometry, text scaling, active themes, or frame fonts change. `REASONS` is a non-empty list of trigger symbols from `(window-size text-scale theme font)`.
- `etaf-text-metrics-unwatch-display (key)` unregisters `KEY`, cancels any pending timer for it, and uninstalls global hooks and fallback advices once no watchers remain.
