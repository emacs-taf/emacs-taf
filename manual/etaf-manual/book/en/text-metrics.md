# Text Metrics

`etaf-text-metrics` is the shared low-level text measurement and Unicode metrics layer used by `ekp`, `ebox` and downstream layout engines. It requires only Emacs 29.1 and carries no other package dependencies. This chapter documents its fourteen public functions across five areas: buffer-context pixel measurement, CJK and kinsoku character classification, Unicode grapheme clustering and zero-width attachment, usable window width calculation, and debounced display-change watching. For how Ebox wraps and caches text nodes on top of these primitives, see [Text](text.md).

## Model

<!-- index: text metrics; display locals; kinsoku; grapheme cluster; display watcher -->

Layout engines share four recurring low-level problems that depend on Emacs display state or Unicode tables rather than on box models or paragraphs: measuring a string's pixel advance under a specific buffer's local faces and display settings, classifying CJK characters and kinsoku line-breaking boundaries, keeping multi-codepoint grapheme clusters intact, and knowing when a window's usable pixel width or active font and theme environment has changed. Centralizing these primitives in `etaf-text-metrics` ensures that `ekp` and `ebox` agree on pixel widths, kinsoku sets, cluster boundaries and display-change invalidation.

All character classification and grapheme-cluster functions are pure predicates or index scanners over characters and strings. Pixel measurement honors the target buffer's canonical display-metric buffer-local variables (returned by `etaf-text-metrics-buffer-locals`) using Emacs 31's two-argument `string-pixel-width` fast path when safe, and otherwise synchronizes those locals into a single reusable hidden measurement buffer. Display watching maintains a central keyed registry that installs Emacs hooks lazily when the first watcher registers and removes all hooks, timers and Emacs 29 theme fallback advices once the last watcher leaves.

## Pixel measurement

<!-- index: pixel width; pixel size; buffer-local display metrics -->

These functions measure rendered text dimensions in pixels under a specific buffer's face remappings, text scale, display table, tab width and line settings, and expose the canonical list of variables that can invalidate cached measurements.

#### Function: etaf-text-metrics-string-pixel-width (string &optional buffer)

Return the pixel width of STRING rendered with BUFFER's display locals.

**Arguments.** STRING is the string to measure. BUFFER is an optional live buffer, buffer name string, or nil (defaulting to the current buffer).

**Semantics.** Validates STRING and resolves BUFFER first. An empty string returns 0 immediately. When running on Emacs 31 or newer with two-argument `string-pixel-width` support, and when BUFFER has no local `buffer-display-table`, no local `tab-width` affecting a tab in STRING, and no dynamic `face-remapping-alist` divergence from BUFFER's local binding, the call delegates directly to two-argument `string-pixel-width`. Otherwise it copies BUFFER's active overrides for `etaf-text-metrics-buffer-locals` into a reusable hidden measurement buffer (with `display-line-numbers`, `line-prefix` and `wrap-prefix` cleared and `truncate-lines` enabled) and measures with `buffer-text-pixel-size`.

**Returns.** A non-negative integer pixel width.

**Errors.** `error→ wrong-type-argument` naming `stringp` when STRING is not a string, or `bufferp` when BUFFER is neither nil, a buffer, nor a string. `error→ error` when BUFFER names a non-existent buffer or refers to a killed buffer.

**Example.**

```elisp
(etaf-text-metrics-string-pixel-width "")
;; ⇒ 0
```

**See also.** `etaf-text-metrics-string-pixel-size`, `etaf-text-metrics-buffer-locals`, `etaf-string-pixel-width`.

#### Function: etaf-text-metrics-string-pixel-size (string &optional buffer)

Return `(WIDTH . HEIGHT)` in pixels of STRING rendered in BUFFER.

**Arguments.** STRING is the string to measure. BUFFER is an optional live buffer, buffer name string, or nil (defaulting to the current buffer).

**Semantics.** Validates STRING and resolves BUFFER, then synchronizes BUFFER's active display-metric overrides from `etaf-text-metrics-buffer-locals` into the reusable hidden measurement buffer and measures with `buffer-text-pixel-size`.

**Returns.** A cons cell `(WIDTH . HEIGHT)` of non-negative integers in pixels.

**Errors.** `error→ wrong-type-argument` naming `stringp` when STRING is not a string, or `bufferp` when BUFFER is neither nil, a buffer, nor a string. `error→ error` when BUFFER names a non-existent buffer or refers to a killed buffer.

**Example.**

```elisp
(car (etaf-text-metrics-string-pixel-size ""))
;; ⇒ 0
```

**See also.** `etaf-text-metrics-string-pixel-width`, `etaf-text-metrics-buffer-locals`.

#### Function: etaf-text-metrics-buffer-locals ()

Return a fresh list of canonical display-metric buffer-local variable symbols affecting rendered glyph and line dimensions.

**Semantics.** Returns a freshly copied list containing `face-remapping-alist`, `text-scale-mode-amount`, `buffer-face-mode-face`, `buffer-display-table`, `overline-margin`, `line-spacing`, `tab-width`, `default-text-properties`, `char-property-alias-alist` and `bidi-paragraph-direction`. Consumers use this list to build cache keys that stay synchronized with the variables `etaf-text-metrics-string-pixel-width` and `etaf-text-metrics-string-pixel-size` honor. Mutating the returned list does not affect internal state.

**Returns.** A fresh list of symbols.

**Example.**

```elisp
(and (memq 'tab-width (etaf-text-metrics-buffer-locals)) t)
;; ⇒ t
```

**See also.** `etaf-text-metrics-string-pixel-width`, `etaf-text-metrics-string-pixel-size`.

## CJK and kinsoku classification

<!-- index: CJK range; fullwidth punctuation; kinsoku rules -->

These predicates classify characters for CJK line breaking and Japanese/Chinese kinsoku (prohibited line-start and line-end) rules. All four are side-effect free and return nil for non-matching or non-character inputs.

#### Function: etaf-text-metrics-cjk-char-p (char)

Return non-nil when CHAR falls in canonical CJK ideograph, kana, Hangul, CJK punctuation/symbol or fullwidth ranges.

**Arguments.** CHAR is a character codepoint (integer).

**Semantics.** Matches Hangul Jamo (`U+1100..U+11FF`, `U+A960..U+A97F`), CJK radicals, symbols, punctuation, kana, bopomofo and compatibility blocks (`U+2E80..U+33FF`, `U+F900..U+FAFF`, `U+FE10..U+FE1F`, `U+FE30..U+FE6F`), CJK unified ideographs across BMP and SIP/TIP extensions (`U+3400..U+4DBF`, `U+4E00..U+9FFF`, `U+20000..U+3FFFF`), Hangul syllables (`U+AC00..U+D7FF`), and halfwidth/fullwidth forms (`U+FF00..U+FFEF`). Non-integer values return nil.

**Returns.** Non-nil when CHAR is in the canonical CJK or fullwidth ranges, nil otherwise.

**Example.**

```elisp
(list (and (etaf-text-metrics-cjk-char-p ?汉) t)
      (and (etaf-text-metrics-cjk-char-p ?a) t))
;; ⇒ (t nil)
```

**See also.** `etaf-text-metrics-cjk-fullwidth-punct-p`, `etaf-text-metrics-kinsoku-no-start-p`.

#### Function: etaf-text-metrics-cjk-fullwidth-punct-p (char)

Return non-nil when CHAR is a full-width CJK punctuation character, excluding full-width alphanumerics and `U+3000` ideographic space.

**Arguments.** CHAR is a character codepoint (integer).

**Semantics.** Matches `U+3001..U+303F`, `U+FE10..U+FE1F`, `U+FE30..U+FE6F` and `U+FF01..U+FF60`, explicitly excluding full-width Latin letters and digits (`U+FF10..U+FF19`, `U+FF21..U+FF3A`, `U+FF41..U+FF5A`) and `U+3000` ideographic space. Non-integer values return nil.

**Returns.** Non-nil when CHAR is full-width CJK punctuation, nil otherwise.

**Example.**

```elisp
(list (and (etaf-text-metrics-cjk-fullwidth-punct-p ?。) t)
      (and (etaf-text-metrics-cjk-fullwidth-punct-p ?Ａ) t))
;; ⇒ (t nil)
```

**See also.** `etaf-text-metrics-cjk-char-p`, `etaf-text-metrics-kinsoku-no-start-p`.

#### Function: etaf-text-metrics-kinsoku-no-start-p (char)

Return non-nil when CHAR must not begin a wrapped line under kinsoku rules.

**Arguments.** CHAR is a character codepoint.

**Semantics.** Performs an O(1) lookup in a prebuilt character table covering closing brackets, sentence and pause marks, iteration marks, prolonged sound marks, Latin closing/sentence punctuation (`!%),.:;?]}»›·` and related marks), and full-width CJK punctuation whose Unicode general category is `Pe`, `Pf`, `Po` or `Pd`. Non-character values return nil.

**Returns.** Non-nil when CHAR is prohibited at line start, nil otherwise.

**Example.**

```elisp
(list (and (etaf-text-metrics-kinsoku-no-start-p ?。) t)
      (and (etaf-text-metrics-kinsoku-no-start-p ?「) t))
;; ⇒ (t nil)
```

**See also.** `etaf-text-metrics-kinsoku-no-end-p`, `etaf-text-metrics-cjk-fullwidth-punct-p`.

#### Function: etaf-text-metrics-kinsoku-no-end-p (char)

Return non-nil when CHAR must not end a wrapped line under kinsoku rules.

**Arguments.** CHAR is a character codepoint.

**Semantics.** Returns non-nil when CHAR has Unicode general category `Ps` (opening punctuation) or `Pi` (initial quote punctuation), or is a currency prefix symbol (`$`, `£`, `¥`, `U+FF04`, `U+FFE1`, `U+FFE5`). Non-character values return nil.

**Returns.** Non-nil when CHAR is prohibited at line end, nil otherwise.

**Example.**

```elisp
(list (and (etaf-text-metrics-kinsoku-no-end-p ?「) t)
      (and (etaf-text-metrics-kinsoku-no-end-p ?。) t))
;; ⇒ (t nil)
```

**See also.** `etaf-text-metrics-kinsoku-no-start-p`.

## Grapheme clusters and zero-width characters

<!-- index: extension character; regional indicator; zero-width attaching -->

These functions identify cluster-extending codepoints, regional indicator flag pairs, grapheme cluster boundaries and zero-width attaching glyphs so text measurement, line breaking and slicing never split inside a user-perceived character.

#### Function: etaf-text-metrics-extension-char-p (char)

Return non-nil when CHAR extends the preceding grapheme cluster (combining marks, variation selectors, skin tone modifiers or ZWJ).

**Arguments.** CHAR is a character codepoint (integer).

**Semantics.** Matches combining diacritical and symbol mark blocks (`U+0300..U+036F`, `U+1AB0..U+1AFF`, `U+1DC0..U+1DFF`, `U+20D0..U+20FF`, `U+FE20..U+FE2F`), variation selectors (`U+FE00..U+FE0F`, `U+E0100..U+E01EF`), Fitzpatrick emoji skin-tone modifiers (`U+1F3FB..U+1F3FF`) and Zero Width Joiner (`U+200D`). Non-integer values return nil.

**Returns.** Non-nil when CHAR extends a preceding cluster, nil otherwise.

**See also.** `etaf-text-metrics-cluster-end`, `etaf-text-metrics-zero-width-attaching-p`.

#### Function: etaf-text-metrics-regional-indicator-p (char)

Return non-nil when CHAR is a Unicode regional indicator (`U+1F1E6..U+1F1FF`).

**Arguments.** CHAR is a character codepoint (integer).

**Semantics.** Returns non-nil when CHAR is an integer in `U+1F1E6..U+1F1FF` inclusive, and nil otherwise.

**Returns.** Non-nil for regional indicator codepoints, nil otherwise.

**See also.** `etaf-text-metrics-cluster-end`.

#### Function: etaf-text-metrics-cluster-end (string start end)

Return the exclusive end index of the grapheme cluster starting at START in STRING before END.

**Arguments.** STRING is the text to scan. START is the inclusive starting character index. END is the exclusive upper bound index.

**Semantics.** If START is greater than or equal to END, returns END immediately. Takes a fast path when both the character at START and the following character (if any before END) are ASCII (`< 128`), returning `(1+ START)`. Otherwise pairs two adjacent regional indicator symbols into one flag cluster, then advances past all trailing `etaf-text-metrics-extension-char-p` characters and any character immediately following a Zero Width Joiner (`U+200D`), stopping at END.

**Returns.** An integer index in `[START, END]`.

**Example.**

```elisp
(let ((s (concat "e" (string #x0301) "x")))
  (list (etaf-text-metrics-cluster-end s 0 (length s))
        (etaf-text-metrics-cluster-end s 2 (length s))))
;; ⇒ (2 3)
```

**See also.** `etaf-text-metrics-extension-char-p`, `etaf-text-metrics-regional-indicator-p`.

#### Function: etaf-text-metrics-zero-width-attaching-p (char)

Return non-nil when zero-width CHAR attaches to the preceding glyph (`Mn`/`Mc`/`Me` combining marks, ZWJ/ZWNJ, CGJ, WJ, BOM, variation selectors).

**Arguments.** CHAR is a character codepoint.

**Semantics.** Returns non-nil when CHAR has Unicode general category `Mn`, `Mc` or `Me`, is one of ZWNJ (`U+200C`), ZWJ (`U+200D`), Combining Grapheme Joiner (`U+034F`), Word Joiner (`U+2060`) or BOM/ZWNBSP (`U+FEFF`), or is a variation selector (`U+FE00..U+FE0F`, `U+E0100..U+E01EF`). Zero-width space (`U+200B`) is a break opportunity rather than an attaching glyph and returns nil. Non-character values return nil.

**Returns.** Non-nil when CHAR attaches to the preceding glyph, nil otherwise.

**Example.**

```elisp
(list (and (etaf-text-metrics-zero-width-attaching-p #x200D) t)
      (and (etaf-text-metrics-zero-width-attaching-p #x200B) t))
;; ⇒ (t nil)
```

**See also.** `etaf-text-metrics-extension-char-p`.

## Usable window width

<!-- index: usable window width; truncation column -->

Layout engines need the exact horizontal pixel budget available for text inside a window without triggering unwanted Emacs line wrapping or truncation glyph overflow.

#### Function: etaf-text-metrics-window-usable-width (&optional window)

Return the usable inner pixel width of WINDOW (default selected window), reserving the truncation/continuation column when no right fringe exists.

**Arguments.** WINDOW is an optional Emacs window, defaulting to `(selected-window)`.

**Semantics.** Returns nil when WINDOW is not live. Otherwise compares `(window-body-width WINDOW t)` against the outer window pixel width minus left/right fringes, scroll bar width and left/right margins (preferring the body width when within two character widths of the expected decoration-adjusted width). When the window has no right fringe (right fringe width is zero), subtracts one frame character width — plus 1 pixel on graphical frames — so a continuation or truncation glyph column does not wrap rendered lines. The result is clamped below at 0.

**Returns.** A non-negative integer pixel width, or nil when WINDOW is not live.

**Example.**

```elisp
(integerp (etaf-text-metrics-window-usable-width))
;; ⇒ t
```

**See also.** `etaf-text-metrics-watch-display`, `etaf-text-metrics-string-pixel-width`.

## Display-change watcher

<!-- index: display watcher; debounce -->

Cached pixel metrics and laid-out lines depend on window dimensions, buffer text scale, active themes and frame fonts. Rather than each engine installing overlapping hooks and timers, `etaf-text-metrics` provides one keyed debounced watcher registry.

#### Function: etaf-text-metrics-watch-display (key callback &optional debounce)

Register KEY to call `(CALLBACK REASONS)` debounced by DEBOUNCE seconds (default 0.05) on window size, text-scale, theme and font changes.

**Arguments.** KEY is any value compared with `equal` that identifies this registration. CALLBACK is a function of one argument receiving REASONS. DEBOUNCE is an optional non-negative number of seconds; nil defaults to `0.05`.

**Semantics.** Validates CALLBACK and DEBOUNCE before mutating the registry. Re-registering an existing KEY cancels its pending timer and replaces its callback and debounce delay. Global hooks are installed once when the first watcher registers: `window-size-change-functions` and `window-configuration-change-hook` record `window-size`, `text-scale-mode-hook` records `text-scale`, `after-setting-font-hook` records `font`, and `enable-theme-functions` / `disable-theme-functions` (or `:after` advice on `enable-theme` and `disable-theme` on Emacs 29 builds lacking those hooks) record `theme`. Each incoming event appends its unique reason symbol to every active watcher and restarts that watcher's trailing timer. When the timer fires, REASONS (a non-empty list in order of first arrival) is cleared from the watcher before `(CALLBACK REASONS)` runs.

**Returns.** KEY.

**Errors.** `error→ wrong-type-argument` naming `functionp` when CALLBACK is not a function, or naming `natnump` when DEBOUNCE is non-nil and not a non-negative number.

**Example.**

```elisp
(unwind-protect
    (list (etaf-text-metrics-watch-display 'demo-watcher #'ignore 0.05)
          (etaf-text-metrics-unwatch-display 'demo-watcher)
          (etaf-text-metrics-unwatch-display 'demo-watcher))
  (etaf-text-metrics-unwatch-display 'demo-watcher))
;; ⇒ (demo-watcher t nil)
```

**See also.** `etaf-text-metrics-unwatch-display`, `etaf-text-metrics-window-usable-width`.

#### Function: etaf-text-metrics-unwatch-display (key)

Unregister display watcher KEY, cancel its timer, and remove global hooks and fallback advices when no watchers remain.

**Arguments.** KEY is the registration key previously passed to `etaf-text-metrics-watch-display` (matched with `equal`).

**Semantics.** If KEY is registered, cancels any pending debounce timer for KEY and removes KEY from the registry. When removing KEY leaves zero active watchers, uninstalls all global display hooks and any Emacs 29 theme fallback advices. Calling this function for an unknown KEY is a safe no-op.

**Returns.** `t` if KEY was registered, nil otherwise.

**See also.** `etaf-text-metrics-watch-display`.

## Errors and recovery

<!-- index: measurement errors; watcher errors -->

No failed call leaves stale hooks, timers or partial registry entries behind. Recovery is to fix the invalid argument and retry, or ensure the target buffer is live before measuring.

| Situation | Signal or result |
| --- | --- |
| Non-string STRING in `etaf-text-metrics-string-pixel-width` or `etaf-text-metrics-string-pixel-size` | `error→ wrong-type-argument` naming `stringp` |
| Invalid BUFFER type in pixel measurement | `error→ wrong-type-argument` naming `bufferp` |
| Non-existent buffer name or killed buffer in pixel measurement | `error→ error` describing the missing or killed buffer |
| Non-live WINDOW in `etaf-text-metrics-window-usable-width` | returns nil without signaling |
| Non-function CALLBACK in `etaf-text-metrics-watch-display` | `error→ wrong-type-argument` naming `functionp` |
| Negative or non-numeric DEBOUNCE in `etaf-text-metrics-watch-display` | `error→ wrong-type-argument` naming `natnump` |
| Unknown KEY in `etaf-text-metrics-unwatch-display` | returns nil without signaling |
