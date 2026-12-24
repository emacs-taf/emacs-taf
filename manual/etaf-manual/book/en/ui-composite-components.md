# Composite Components

Three catalog components exist to compose existing contracts rather than introduce new ones. `etaf-ui-date-picker` is the catalog's native text field plus a date contract, `etaf-ui-command-palette` is a modal dialog around a selectable list, and `etaf-ui-qr-login` is a modal dialog around a painted code and a status line. All three are controlled and stateless: the caller owns the value, the command registry or the sign-in cycle, and the components only render and report. [Text Input Controls](ui-text-input-controls.md) defines the field they build on, [Overlays](ui-overlays.md) the dialog, [Navigation and Collections](ui-navigation-and-collections.md) the list, and [UI Overview](ui-overview.md) the shared contract. `etaf-ui-qr-paint` turns module rows into the text code the sign-in panel shows.

## The date picker

<!-- index: etaf-ui-date-picker; ISO date; draft value; submit validation -->

#### Component: etaf-ui-date-picker (&key value label placeholder on-change disabled bind)

Render a semantic date input on the catalog's native text field.

**Arguments.** VALUE is the controlled value: an ISO `YYYY-MM-DD` string or nil. LABEL defaults to `"Date"`. PLACEHOLDER (default `"YYYY-MM-DD"`) shows while the field is empty. ON-CHANGE receives the accepted value: a complete date string, or nil when the field is emptied. DISABLED removes editing, and BIND replaces VALUE and ON-CHANGE with a writable ref, following `etaf-text-input`.

**Semantics.** Editing is native and in place, exactly as the text field describes. A partial date is a draft: keystrokes that do not yet form a complete date are not reported, and the last accepted value stays. Submitting rejects an entry that is neither empty nor a complete date with a readable error naming the label, instead of writing it. The check is a shape check — four digits, two digits, two digits — so a well-formed but non-existent date such as `2026-13-01` is accepted as a value; enforcing calendar validity is the application's business rule.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when VALUE is neither nil nor an ISO `YYYY-MM-DD` string. Submitting an invalid draft signals `user-error` with the label and the expected form and leaves the value unchanged.

**Example.**

```elisp
(etaf-ui-date-picker :value "2026-01-15" :label "Due"
                  :on-change (lambda (date) (setq due date)))
```

**See also.** `etaf-text-input`, `etaf-ui-calendar`.

## The command palette

<!-- index: etaf-ui-command-palette; modal list; command registry -->

#### Component: etaf-ui-command-palette (&key open title items on-select on-close)

Compose a modal Dialog and List for caller-owned command selection.

**Arguments.** OPEN is a value, ref or computed. TITLE defaults to `"Command palette"`. ITEMS follows `etaf-ui-list`: item plists with a unique `:key`, a nonempty string `:title` and an optional `:description` — a command's name is its title, not a menu label. ON-SELECT receives the chosen key and ON-CLOSE is required.

**Semantics.** While open, the palette is a centered modal dialog of `(ch 56)` rows wide whose body is one selectable list and whose default footer offers a close button; Escape and the header `x` request ON-CLOSE like any dialog. The palette owns no command registry, filtering or execution: the application supplies the items, decides what a key means and closes the dialog.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ON-CLOSE is not a function; the list's own item contract applies to ITEMS.

**Example.**

```elisp
(etaf-ui-command-palette :open palette :on-close (lambda () (setf palette nil))
                      :items '((:key save :title "Save file")
                               (:key open :title "Open file"))
                      :on-select #'run-command)
```

**See also.** `etaf-ui-list`, `etaf-ui-dialog`.

## The scanned-code sign-in panel

<!-- index: etaf-ui-qr-paint; etaf-ui-qr-login; scannable code; sign-in panel -->

`etaf-ui-qr-paint` turns module rows into a text code, and `etaf-ui-qr-login` presents that code in a modal sign-in panel.  The application or its backend owns the rows, the request cycle and the account state; neither function reads the network or a file.

#### Function: etaf-ui-qr-paint (rows &optional quiet)

Paint module rows as a scannable code string.

**Arguments.** ROWS is a list of strings of `"0"` and `"1"`; a shorter row is blank past its end.  QUIET, when non-nil, is the number of blank modules drawn on every side; nil uses four.

**Semantics.** Two module rows share one text row through half blocks, so the code stays square in a text cell twice as tall as it is wide.  A pair of set modules becomes a full block, a set upper or lower module becomes that half block, and an empty pair becomes a space.  Every glyph keeps pure black on white in both palettes, because a scanner needs that contrast.  The caller or its backend supplies the rows; the function paints text and contacts nothing.

**Returns.** A string of newline-separated text rows, each glyph carrying the black-on-white face.

**Errors.** `error→ wrong-type-argument` with `(list-of-strings ROWS)` when ROWS is not a list of strings.

**Example.**

```elisp
(etaf-ui-qr-paint '("111" "101" "111"))
```

**See also.** `etaf-ui-qr-login`.

#### Component: etaf-ui-qr-login (&key open code status hint on-close)

Show a scanned-code sign-in panel over the calling application.

**Arguments.** OPEN is nil, t, a ref or a computed value; nil (the default) keeps the panel closed, and the caller owns visibility.  CODE is an optional painted-code string or ref, normally from `etaf-ui-qr-paint`; nil shows no code.  STATUS is an optional string or ref for the transport state or the site's own error.  HINT is an optional string explaining the confirmation step.  ON-CLOSE is a required zero-argument function, called while the panel is hidden as well.

**Semantics.** The panel composes `etaf-ui-dialog`, so the page underneath keeps its content, dims once and stays readable, and the panel centers in the application's root canvas.  Mount it as the last child of the application shell rather than in a separate buffer.  On graphical displays with SVG support, a half-block code from `etaf-ui-qr-paint` is converted into a crisp square vector SVG image sized to fit the live viewport, avoiding East Asian ambiguous block-glyph widths, horizontal font gaps and tall-code clipping; text terminals and builds without SVG keep half-block text rendering.  The code sizes the panel: the caller paints whatever rows the service returned, so a wider or taller code makes a taller panel.  The status line sits above the code, so a transport message stays visible when a tall code fills the available height.  When the code is taller than the window allows, the panel keeps the window's height and scrolls, so every control stays reachable.  Escape, the header close control and the footer cancel button request ON-CLOSE; covered controls stay blocked while it is open.  The panel's title, close label and default hint are fixed Chinese strings (`扫码登录`, `取消` and `请用手机客户端扫码，并在手机上确认登录。`); only HINT can be replaced.  The caller owns the request cycle (obtaining and polling the code, reloading after confirmation) and the account state; the component sends no request and asks for no credentials.

**Returns.** A View while open; nothing while closed.

**Errors.** `error→ etaf-component-call-error` when OPEN is not nil, t, a ref or a computed value; CODE or STATUS is not nil, a string or a ref; or HINT is not nil or a string.  The composed dialog signals the same condition when ON-CLOSE is missing or not a function.

**Example.**

```elisp
(etaf-ui-qr-login :open open
                  :code (etaf-ui-qr-paint rows)
                  :status status
                  :on-close (lambda () (setf open nil)))
```

**See also.** `etaf-ui-qr-paint`, `etaf-ui-dialog`, `etaf-ref`.

## Markdown document rendering

<!-- index: markdown; document tree; palette; render callback -->

Markdown document rendering turns Markdown text into ordinary ETAF Views for a previewer, a manual reader or any other document view.  It works in two steps: `etaf-doc-markdown-parse` parses the text into a block tree that carries no presentation facts, and the render functions turn that tree plus an environment plist into Views.  Both steps are pure functions without a buffer, runtime state or file, so one code path serves headless tests and a mounted Component alike.

#### Function: etaf-doc-markdown-parse (text &optional flavor)

Parse Markdown TEXT into a document plist.

**Arguments.** TEXT is the Markdown source.  FLAVOR selects the dialect: a name from `etaf-doc-markdown-flavors` (`gfm` is the default), a feature plist overriding individual extension flags, or nil for `etaf-doc-markdown-flavor`.

**Semantics.** Parsing covers CommonMark block and inline structure plus the GitHub extensions: pipe tables, task list items, strikethrough, bare autolinks, footnotes and alert blocks; YAML front matter is stripped into document metadata.  A block is a plist whose `:type` is `heading`, `paragraph`, `code-block`, `blockquote`, `list`, `table`, `thematic-break`, `html-block` or `footnote-def`; an inline's `:type` is `text`, `code`, `emph`, `strong`, `strike`, `link`, `image`, `autolink`, `footnote-ref`, `html` or `break`.  The tree carries no presentation facts: the render functions own every style and ETAF node choice.  Headings get stable unique anchors, and link reference definitions and footnote definitions are collected while blocks are read and resolved into inline nodes.  Parsing is pure Elisp and reads no buffer, file or network.

**Returns.** A document plist: `:meta` (front matter alist), `:title`, `:children` (top-level blocks with heading anchors; each top-level block also carries `:begin` and `:end`, its half-open character range in TEXT, so a caller maps an edit back to the block that holds it), `:outline` (document-order `(LEVEL TEXT ID)`), `:footnotes` (with `:label`, `:number` and `:children`) and `:features` (the resolved extension plist).

**Errors.** An unknown dialect name signals `error→ etaf-doc-markdown-error`.

**Example.**

```elisp
(etaf-doc-markdown-parse "# Title\n\nBody.\n")
```

**See also.** `etaf-doc-markdown-view-blocks`, `etaf-doc-markdown-flavors`.

#### Function: etaf-doc-markdown-view-block (block env)

Render one block as an ETAF View, or nil when it has no rendered content.  BLOCK is one top-level block of `etaf-doc-markdown-parse` and ENV is the environment plist described by `etaf-doc-markdown-view-blocks`.  A block that expands to several Views is wrapped in one column, so callers own one node per block for scrolling, selection or per-block references.

#### Function: etaf-doc-markdown-view-blocks (blocks env &optional tight)

Return the list of Views for BLOCKS in document order, or nil for empty input.  Consecutive blocks are separated by one blank line unless TIGHT is non-nil.  The list carries no container, so callers wrap it themselves; render the `:footnotes` Views and append them when the document's footnote definitions belong in the flow.  ENV's `:palette` is required: an alist of semantic color keys (`:ink`, `:muted`, `:faint`, `:heading`, `:accent`, `:accent-soft`, `:panel`, `:code-bg` (optional; inline code and code blocks use it when present and fall back to `:panel`), `:border`, `:quote-bg`, `:quote-bar`, `:table-header`, `:table-stripe`, `:heading-rule` (optional; the rule under a level-1 and level-2 heading falls back to `:border`), `:ok`, `:ok-soft`, `:warn`, `:warn-soft`, `:danger`, `:danger-soft`, `:important` and `:important-soft`); every color is read through it, so a palette change never leaks a half-updated set of colors, and an unknown key signals `error→ etaf-doc-markdown-error`.  The remaining entries are callbacks: `:open-link` receives a link URL, and every rendered link also carries the `:accent-soft` palette color as its pointer-hover face; `:footnote-jump` receives a footnote label; `:footnote-ref (label)` returns a host `:ref` symbol attached to the footnote definition box; `:footnote-back (label)` appends a clickable `↩` return control to each footnote definition; `:on-copy (kind text lines)` is notified after the code block copy action copies TEXT; `:render-media (kind node env)` returns the View for media, where KIND is `image`, `video`, `inline-image`, `table-image` or `html-media` (for `table-image`, ENV supplies `:table-cell` t, `:width` and `:table-cell-width` set to the cell's inner content columns, and `:table-cell-align`), and without it media falls back to its alt text or URL; `:render-code-block (block env)` may return a View for a code block and nil keeps the default fenced block; `:code-link (text)` is called with the text of every code span and may return a URL or a (URL . HELP) cons to make that span a link, which keeps the code style and calls `:open-link` with URL when activated, its help echo being HELP or URL; `:alert-labels` overrides the callout labels kind by kind; and `:features`, the document's resolved extension plist, gates whether alert blocks render as callouts; `:line-grid` non-nil keeps every line at the standard line height, for documents that scroll beside other content: headings and footnote references keep the body font size, a level-1 heading uses the accent color and a level-2 heading gains a left accent bar, so scrolling never changes the height of the lines it reveals.  Without `:line-grid` a level-1 and level-2 heading draws a rule from `:heading-rule` under its text, which sets the level apart even in a theme whose heading color is its body color; a fenced block with a language opens with a header strip that holds the language and closes with a rule, so the label frames the block instead of floating over its first line; a quote paints its plain text in `:muted` while links and code keep the colors they set for themselves.  A table is one grid: its tracks are resolved once, so every row shares the same column boundaries and a wide cell in one row cannot push that row off the column lines. Columns share the width in proportion to their widest cell and keep a floor: a run of narrow characters, such as a word or a code span, stays whole, while a run of wide characters counts at a fixed cap of 12 cells, because a line may break between them. Longer cells wrap at word boundaries, and a container too narrow for the floors lets the table overflow rather than squeezing columns below their words.  A table draws its outer border and one uniform hairline rule between columns and rows, with the header row distinguished by tint and bold weight (no stronger header rule and no body-row zebra striping).  HTML comments render as nothing.

#### Function: etaf-doc-markdown-render (source env &optional flavor tight)

Parse and render Markdown SOURCE in ENV as a single ETAF View, or nil when SOURCE produces no blocks. SOURCE may be a Markdown string (parsed with optional FLAVOR), a parsed document plist from `etaf-doc-markdown-parse`, or a list of block plists. ENV is either a rendering environment plist (`:palette` accepts both dual-theme palette plists and semantic alists) or a palette directly; TIGHT non-nil omits blank spacer lines between blocks.

#### Variable: etaf-doc-markdown-flavor

Default markdown dialect of `etaf-doc-markdown-parse`.

**Semantics.** An explicit FLAVOR argument wins over it.  `gfm` enables the GitHub extensions and front matter, `commonmark` parses the core specification only, and a feature plist toggles individual extensions.

**See also.** `etaf-doc-markdown-parse`, `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-flavors

Named dialects and the extension flags they enable.

**Semantics.** `commonmark` is the CommonMark core; `gfm` adds the GitHub extensions the renderer also treats as its default: tables, task lists, strikethrough, bare autolinks, footnotes and alert blocks, plus front matter, which is a document convention rather than a markdown extension.  `etaf` reads definition lists, sub- and superscript, abbreviations, `$` math, emoji shortcodes, `==highlighted==` runs, `::icon::`, `:kbd[keys]` and `:badge[text]` on top of `gfm`.

**See also.** `etaf-doc-markdown-parse`.

#### Function: etaf-doc-markdown-extension-p (name)

Return non-nil when the document being parsed enables extension NAME.

**Parameters.** NAME is a symbol from a dialect's `:extensions` list, such as `emoji` or `definition-list`.

**Returns.** t when the extension runs, nil otherwise.

**Semantics.** A parser extension calls it to decide whether its own syntax runs at all; disabled syntax stays literal text exactly as CommonMark reads it, which lets one parser carry every dialect instead of forking per dialect. It reads the state of the parse in progress, so calling it outside a parse has no meaning.

**See also.** `etaf-doc-markdown-block-extensions`, `etaf-doc-markdown-inline-extensions`, `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-block-extensions

Block syntax the parser adds, as an alist of (NAME RECOGNIZER).

**Semantics.** RECOGNIZER takes the remaining source lines and returns (BLOCK . REST) when it claims them; `etaf-doc-markdown-extension-p` decides whether it runs, so a block syntax a dialect does not enable never runs and its text stays literal, exactly as CommonMark reads it. Adding a block syntax means adding its recognizer here and its name to a dialect, which keeps one parser instead of forking it per dialect.

**See also.** `etaf-doc-markdown-inline-extensions`, `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-inline-extensions

Inline syntax the parser adds, as (NAME TRIGGER-CHAR RECOGNIZER).

**Semantics.** TRIGGER-CHAR opens the syntax, or is nil for a recognizer that starts at a word character such as an abbreviation. RECOGNIZER takes (TEXT POSITION END) and returns (NODE . NEXT) when it claims the text there. The same gating by `etaf-doc-markdown-extension-p` applies, so an inline extension a dialect does not enable never runs and its text stays as written.

**See also.** `etaf-doc-markdown-block-extensions`, `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-emoji

Emoji shortcodes this renderer paints, as an alist of (NAME . CHARACTER).

**Semantics.** A document writes `:tada:` and the page shows the character; a name outside this table keeps its colons, and a time such as `12:30:45` is never a shortcode. Add entries here to teach the renderer more of them.

**See also.** `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-subscript-table

Characters a `~subscript~` run can be written with, as (CHAR . SCRIPT).

**Semantics.** A character missing from the table keeps the source spelling, so the construct paints what Unicode can express and never invents glyphs.

**See also.** `etaf-doc-markdown-superscript-table`, `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-superscript-table

Characters a `^superscript^` run can be written with, as (CHAR . SCRIPT).

**Semantics.** A character missing from the table keeps the source spelling, so the construct paints what Unicode can express and never invents glyphs.

**See also.** `etaf-doc-markdown-subscript-table`, `etaf-doc-markdown-flavors`.

#### Variable: etaf-doc-markdown-code-renderers

Renderers for one fenced language, as an alist of (LANGUAGE . FUNCTION).

**Semantics.** FUNCTION receives the block and ENV and returns a View, or nil to keep the default. A language that needs a program — a diagram language, a typesetter — belongs here, so the parser stays pure and a missing program only means that block shows its source. ENV's `:render-code-block' is consulted first, which lets one caller override the table without changing it.

**Returns.** Not applicable; the variable holds the renderer table.

**See also.** `etaf-doc-highlight-languages`, `etaf-doc-markdown-view-blocks`.

#### Variable: etaf-doc-highlight-languages

Languages whose fenced code is colored with an Emacs mode, as (LANGUAGE . MODE).

**Semantics.** A language with a mode entry here is colored with that mode; a language outside the table paints as plain text and loads no mode. Adding a language means adding one mapping, and coloring still happens only while rendering.

**Returns.** Not applicable; the variable holds the language-to-mode mapping.

**See also.** `etaf-doc-markdown-code-renderers`, `etaf-doc-markdown-view-blocks`.

#### Variable: etaf-doc-markdown-gfm-features

The feature plist GitHub Flavored Markdown enables as a whole.

**Semantics.** It spells every flag out: front matter, tables, task lists, strikethrough, bare autolinks, footnotes and alert blocks. A dialect writes its own flags, so a later change to GFM never silently changes what an older dialect meant; a dialect of your own can start from it.

**Returns.** Not applicable; the variable holds the feature plist.

**See also.** `etaf-doc-markdown-flavors`, `etaf-doc-markdown-parse`.

#### Error: etaf-doc-markdown-error

The condition of a rejected markdown document operation.

**Semantics.** An unknown dialect name signals it during parsing; a missing `:palette` or a color key the palette does not define signals it during rendering, before any View is published.  The data is a list carrying a description string.

**Recovery.** A failure produces no half-rendered document: a failed parse has no block tree and a failed render publishes no View.  Fix the dialect or supply the palette keys and call again.

**See also.** `etaf-doc-markdown-parse`, `etaf-doc-markdown-view-blocks`.

#### Function: etaf-doc-highlight-code (language text)

Return runs colouring TEXT as LANGUAGE, or nil when it cannot be coloured.

**Parameters.** LANGUAGE is a fenced language name; TEXT is the block body.

**Returns.** A list of `(:text STRING :props PLIST)` covering TEXT in order, with PLIST an Ebox style plist; nil means paint the block in one colour.

**Semantics.** It runs the language's own major mode over the text in a scratch buffer and converts `font-lock` faces into text runs, so keywords, strings, comments and numbers come out as the source buffer shows them. Languages without an installed major mode fall back to the built-in lightweight lexical scanner before returning nil for unsupported languages or oversized blocks, and the function never signals. The answer is cached per (LANGUAGE . TEXT), so the next repaint costs one lookup.

**See also.** `etaf-doc-highlight-languages`, `etaf-doc-markdown-code-renderers`.

#### Function: etaf-doc-markdown-math-text (source)

Return SOURCE, a TeX formula, written as plain text.

**Parameters.** SOURCE is the formula's source text.

**Returns.** A string.

**Semantics.** This is a typographic approximation rather than a typesetter: command names become their symbols, `\frac{a}{b}` becomes `a/b`, `\sqrt{x}` becomes `√(x)`, and `^{}` and `_{}` become the Unicode letters of that position. Anything it does not know keeps its own characters, so a formula can never turn into a row of noise.

**See also.** `etaf-doc-markdown-flavors`, `etaf-doc-markdown-parse`.

## Shared document infrastructure (`etaf-doc`)

<!-- index: etaf-doc; document cache; qrcode; QuickJS typesetting; living document assets; document protocol; editorial widgets -->

The `etaf-doc` package collects the shared document infrastructure used across document viewers (`etaf-doc-markdown-*` plus reusable subsystems for YAML frontmatter, source-span provenance, bounded LRU remote-image caching, async QR code generation, native QuickJS Mermaid and MathJax typesetting, shared reading themes, sandboxed workspace living-document assets, a schema-checked custom node protocol, rendering context adapters, sortable highlighted tables, independent outline side windows, live-preview file watching and split synchronization, and shared container and editorial widgets).

### Document cache

#### Function: etaf-doc-cache-directory (&optional subdir)

Return the unified `~/.cache/etaf-doc/` cache root directory (honoring `XDG_CACHE_HOME` when set), or its SUBDIR (`images`, `qrcode`, `typeset` or `diagrams`, as a symbol or string) ending with a directory separator.

#### Function: etaf-doc-cache-schedule-refresh (session on-refresh &optional pending-key delay timer-key)

Coalesce asynchronous asset repaints for plist SESSION onto a single DELAY-second timer (default 0.12 s), invoking `(ON-REFRESH SESSION)` while SESSION's `:buffer` (when present) remains live. PENDING-KEY defaults to `:asset-refresh-pending`; optional TIMER-KEY records the active timer on SESSION.

#### Function: etaf-doc-cache-prune-directory (directory &optional max-bytes max-files)

Schedule lazy idle LRU pruning of DIRECTORY to keep total disk usage under MAX-BYTES and MAX-FILES. Repeated calls for the same DIRECTORY coalesce onto one idle timer so cache writes never stall rendering.

#### Function: etaf-doc-cache-http-url-p (url)

Return non-nil when URL is a string beginning with `http://` or `https://`.

#### Function: etaf-doc-cache-image-url-p (url)

Return non-nil when remote URL points to a supported image file extension.

#### Function: etaf-doc-cache-video-url-p (url)

Return non-nil when remote URL points to a supported video file extension so document caches stream remote videos directly instead of downloading them into the image cache.

#### Function: etaf-doc-cache-image-path (url)

Return the local cached image file path for remote URL from the in-memory table, or nil. Performs zero disk or network I/O so it is safe to call inside `:render`.

#### Function: etaf-doc-cache-warm-urls (urls &optional directory)

Populate the in-memory image cache from existing files on disk in DIRECTORY for remote URLS without network I/O, returning non-nil when at least one entry was newly warmed.

#### Function: etaf-doc-cache-request-urls (urls on-ready &optional options)

Queue asynchronous downloads for uncached remote image URLS and invoke ON-READY when images arrive. OPTIONS is a plist accepting `:directory`, `:max-bytes`, `:max-files`, `:max-per-page` and `:live-p`.

### QR code generation

#### Function: etaf-doc-qrcode-available-p ()

Return non-nil when the `qrencode` executable is available on `exec-path`.

#### Function: etaf-doc-qrcode-file (text &optional directory)

Return the deterministic cached PNG path for QR payload TEXT under DIRECTORY (or the default QR cache directory).

#### Function: etaf-doc-qrcode-request-texts (texts on-ready &optional directory)

Queue asynchronous `qrencode` subprocesses for uncached QR payloads in TEXTS under DIRECTORY, invoking ON-READY whenever a PNG finishes writing.

### Native QuickJS typesetting

#### Function: etaf-doc-typeset-available-p ()

Return non-nil when the embedded QuickJS + Pele + MathJax native dynamic module (`native/etaf-doc-typeset-native`) is loaded and ready.

#### Function: etaf-doc-typeset-info ()

Return engine metadata plist from the loaded QuickJS native module (`native/etaf-doc-typeset-native`), or nil when unavailable.

#### Function: etaf-doc-typeset-options-json (kind palette &optional options)

Return the JSON options payload string for KIND (`mermaid` or `math`) derived from semantic color PALETTE. OPTIONS accepts `:font-size`, `:pixels`, `:cell-height`, `:scale`, `:font-family` and `:mono-family`.

#### Function: etaf-doc-typeset-request (key kind source options-json cache-dir on-done &optional on-error live-p)

Queue SOURCE of KIND (`mermaid` or `math`) under KEY on the shared background QuickJS worker, writing `CACHE-DIR/KEY.svg` and invoking `(ON-DONE PATH)` on success or `(ON-ERROR MESSAGE FATAL-P)` on failure. Optional LIVE-P predicate cancels stale jobs before delivery.

#### Function: etaf-doc-typeset-cancel (target)

Cancel queued or in-flight native typeset jobs matching TARGET (an integer request id, string cache key, predicate function, or `all`).

#### Function: etaf-doc-typeset-image-pixels (path)

Return `(WIDTH . HEIGHT)` in pixels for image file PATH via fast header inspection, or nil when unreadable.

#### Function: etaf-doc-typeset-grid-for-pixels (pixels max-columns &optional max-rows cell-metrics)

Return `(COLUMNS . ROWS)` preserving the aspect ratio of PIXELS `(WIDTH . HEIGHT)` within MAX-COLUMNS and optional MAX-ROWS using CELL-METRICS `(CHAR-WIDTH . LINE-HEIGHT)`.

#### Function: etaf-doc-typeset-sanitize-svg (svg)

Return sanitized UTF-8 SVG text with active elements and unsafe links stripped.

#### Function: etaf-doc-typeset-tint-svg (svg ink &optional page-bg)

Adapt monochrome black/white fills and strokes in SVG for INK on PAGE-BG.

#### Function: etaf-doc-typeset-failed-p (key &optional ttl)

Return the recorded failure message string when typeset cache KEY failed within TTL seconds (default 120), or nil otherwise.

#### Function: etaf-doc-typeset-record-failure (key &optional message)

Record failure MESSAGE with the current timestamp for typeset cache KEY so repeated renders do not retry failing diagrams or formulas within the cooldown window.

#### Function: etaf-doc-typeset-clear-failed (&optional key)

Clear the recorded failure entry for typeset cache KEY, or clear all recorded typeset failures when KEY is nil.

#### Function: etaf-doc-typeset-page-colors (palette &optional background)

Extract the 12 `#rrggbb` page color roles (`:ink`, `:panel`, `:panel2`, `:border`, `:muted`, `:quote`, `:accent`, `:ok`, `:warn`, `:important`, `:danger` and `:page`) from PALETTE (a semantic alist, dual-theme palette plist, or rendering environment plist) with optional BACKGROUND override.

#### Function: etaf-doc-typeset-external-available-p (kind)

Return non-nil when external diagram executable KIND (`dot`, `graphviz` or `plantuml`) is available on `exec-path`.

#### Function: etaf-doc-typeset-request-external (key kind source palette &optional cache-dir on-done on-error options)

Run `dot`/`graphviz` or `plantuml` asynchronously to render SOURCE into `CACHE-DIR/KEY.svg` tinted for PALETTE, invoking `(ON-DONE PATH)` on success or recording a 120-second failure TTL and calling `(ON-ERROR MESSAGE)` on failure. OPTIONS accepts `:timeout` (default 20), `:live-p` and `:force`.

#### Function: etaf-doc-typeset-figure-view (kind path &optional options)

Render cached formula or diagram SVG file PATH of KIND (`math`, `mermaid`, `dot` or `plantuml`) as a sized ETAF View. OPTIONS accepts `:width`, `:viewport-width`, `:scale`, `:pixels`, `:max-rows`, `:cell-metrics`, `:palette`, `:eq-number`, `:caption`, `:on-activate` and `:help-echo`.

#### Function: etaf-doc-typeset-write-svg (cache-dir key svg)

Sanitize and atomically write SVG to `CACHE-DIR/KEY.svg`, returning its path.

### Shared document theme helpers

#### Variable: etaf-doc-theme-palettes

Curated reading palettes (`dark`, `light`, `sepia`) shared across document apps.

#### Function: etaf-doc-theme-color (palette key &optional fallback)

Return semantic color KEY from PALETTE (accepting either a dual-theme palette plist or a document semantic color alist), or FALLBACK when unset.

#### Function: etaf-doc-theme-palette (palette)

Normalize PALETTE (a dual-theme palette plist or semantic color alist) into a complete document semantic color alist.

#### Function: etaf-doc-theme-hex-color (color)

Return COLOR as `#rrggbb`, or COLOR unchanged when it does not resolve.

#### Function: etaf-doc-theme-mix-color (base overlay weight)

Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as `#rrggbb`.

#### Function: etaf-doc-theme-contrast-ratio (first second)

Return the WCAG contrast ratio between FIRST and SECOND, or nil.

#### Function: etaf-doc-theme-palette-from-faces (&optional frame)

Return a semantic palette alist derived from FRAME's Emacs faces.

#### Function: etaf-doc-theme-valid-p (theme)

Return non-nil when THEME names a valid document or `etaf-ui` theme family.

#### Function: etaf-doc-theme-resolve (theme &optional app frame error-symbol)

Return the semantic document palette alist for THEME, optional APP and FRAME.

#### Function: etaf-doc-theme-tokens (theme-or-palette &optional error-symbol)

Return the ETAF UI theme token plist for THEME-OR-PALETTE.

#### Function: etaf-doc-theme-cell-metrics ()

Return `(CELL-WIDTH . CELL-HEIGHT)` in pixels from active display metrics.

#### Function: etaf-doc-theme-pulse-line (&optional buffer)

Momentarily highlight the current line in BUFFER (safe on TTY and GUI).

### Workspace living-document assets

#### Function: etaf-doc-assets-workspace-root (dir)

Return the canonical workspace root directory containing DIR (stopping at `.git`, `.jj`, or DIR itself).

#### Function: etaf-doc-assets-safe-path (dir relpath)

Resolve RELPATH relative to DIR strictly inside its canonical workspace root, returning nil for path traversal or escapes outside the root.

#### Function: etaf-doc-assets-lang-for-path (path)

Infer a canonical syntax-highlighting language tag string from file PATH's extension or basename.

#### Function: etaf-doc-assets-read-slice (dir relpath &optional options)

Safely read a bounded source slice from RELPATH under DIR's workspace root. OPTIONS accepts `:lines`, `:region`, `:section`, `:symbol`, `:context`, `:lang`, `:default-lines`, `:max-bytes` and `:max-lines`.

#### Function: etaf-doc-assets-inspect-symbol (name &optional workspace-dir)

Return a live Emacs symbol introspection plist for NAME (kind, signature, docstring, value preview and source location relative to WORKSPACE-DIR).

#### Function: etaf-doc-assets-project-tree (dir relpath &optional options)

Compute a bounded workspace directory tree structure for RELPATH under DIR. OPTIONS accepts `:depth` and `:max-entries`.

#### Function: etaf-doc-assets-git-log-async (dir on-done &optional options)

Run Git or Jujutsu log asynchronously for DIR's workspace and invoke `(ON-DONE RESULT)` when finished. OPTIONS accepts `:limit` and `:path`.

#### Function: etaf-doc-assets-git-diff-async (dir on-done &optional options)

Run Git or Jujutsu diff asynchronously for DIR's workspace and invoke `(ON-DONE RESULT)` when finished. OPTIONS accepts `:rev` and `:path`.

#### Function: etaf-doc-assets-run-command (dir command on-state &optional options)

Confirm and execute Runbook shell COMMAND inside sandboxed workspace DIR, reporting `(:status :exit :duration :output :lines)` state plists to ON-STATE on start and completion. OPTIONS accepts `:cwd` (validated inside the workspace root), `:policy` (`ask` by default, `t` or nil), `:confirm-fn`, `:on-action`, `:timeout` (default 25), `:max-lines` (default 80) and `:name`.

### Document node protocol

#### Function: etaf-doc-protocol-convert (type value)

Convert VALUE to document attribute schema TYPE (`string`, `integer`, `number`, `boolean`, `keyword`, `symbol`, `list`, or `(enum ...)`), returning nil when incompatible.

#### Function: etaf-doc-protocol-validate-value (key decl value source &optional style)

Return a diagnostic message string when VALUE violates attribute declaration DECL for KEY from SOURCE, or nil when valid. STYLE selects message formatting.

#### Function: etaf-doc-protocol-check-declarations (type decls derived error-symbol &optional allow-nil-default)

Validate attribute declarations DECLS and DERIVED keys of node TYPE, signaling ERROR-SYMBOL on invalid declaration shapes unless ALLOW-NIL-DEFAULT permits nil defaults.

#### Function: etaf-doc-protocol-define-node (registry type args contract error-symbol &optional shipped-p allow-nil-default)

Register or update node TYPE in hash table REGISTRY using definition plist ARGS validated against CONTRACT, signaling ERROR-SYMBOL on violation. SHIPPED-P marks built-in definitions so undefining can restore them.

#### Function: etaf-doc-protocol-undefine-node (registry styles type)

Restore a shipped definition for TYPE or remove a user-defined TYPE from REGISTRY and STYLES hash tables.

#### Function: etaf-doc-protocol-load-directory (directory &optional label)

Load every `.el` extension file in DIRECTORY in sorted filename order, using LABEL in diagnostic messages.

#### Function: etaf-doc-registry-create (&rest options)

Create a parameterized document node schema and style-rule registry from keyword OPTIONS (`:name`, `:contract`, `:error-symbol`, `:diagnostic-style`, `:allow-nil-default`, `:strict-rules`, `:syntax-prefix`, `:describe-style` and optional node accessor functions `:node-type-fn`, `:node-attrs-fn`, `:node-derived-fn`, `:node-children-fn`, `:node-line-fn` and `:node-errors-fn`).

#### Function: etaf-doc-registry-define (registry type &rest args)

Register or update node TYPE in REGISTRY using keyword ARGS (`:shipped`, `:extends`, `:replace`, `:name`, `:summary`, `:attrs`, `:derived`, `:accepts`, `:child-syntax`, `:contract` and `:view`), incrementing REGISTRY's revision.

#### Function: etaf-doc-registry-undefine (registry type)

Restore the shipped definition of TYPE or remove a user-defined TYPE and its tag style rules from REGISTRY, incrementing REGISTRY's revision.

#### Function: etaf-doc-registry-get (registry type-or-name)

Return the definition plist for symbol or document-name string TYPE-OR-NAME in REGISTRY, or nil when unknown.

#### Function: etaf-doc-registry-find-by-name (registry name)

Return `(TYPE . DEFINITION)` in REGISTRY whose `:name` matches string NAME case-insensitively, or nil.

#### Function: etaf-doc-registry-list (registry)

Return the alphabetically sorted list of registered node type symbols in REGISTRY.

#### Function: etaf-doc-registry-revision (registry)

Return the monotonic integer revision counter of REGISTRY.

#### Function: etaf-doc-registry-styles (registry)

Return the ordered list of `(SELECTOR (KEY VAL) ...)` style rules installed in REGISTRY.

#### Function: etaf-doc-registry-derived-attributes (registry type)

Return TYPE's derived attribute names as non-keyword symbols in REGISTRY.

#### Function: etaf-doc-registry-set-attr (registry selector rules)

Install or replace style RULES for SELECTOR (a tag symbol, CSS selector string supporting `tag`, `.class`, `#id` and `[attr=val]`, or `(TYPE ...)` predicate list) in REGISTRY, or remove matching rules when RULES is nil.

#### Function: etaf-doc-registry-clear-attrs (registry &optional selector)

Clear all style rules in REGISTRY, or only rules matching optional SELECTOR, and return the remaining rules.

#### Function: etaf-doc-registry-set-view (registry type function &rest args)

Set paint FUNCTION (or restore the default/shipped view when FUNCTION is nil) on node TYPE in REGISTRY, supporting `:style-keys` and `:replace` in ARGS.

#### Function: etaf-doc-registry-resolve-attr (registry node key &optional parent-node)

Resolve the effective value of attribute KEY on NODE (with optional PARENT-NODE child-attribute declarations) through REGISTRY's cascade: derived attributes, matching style rules, explicit node attributes, and schema `:default`.

#### Function: etaf-doc-registry-resolve-attrs (registry node &optional parent-node)

Resolve all declared, derived and style-rule attributes on NODE (with optional PARENT-NODE) in REGISTRY as a fresh plist.

#### Function: etaf-doc-registry-validate (registry node &optional parent-node format)

Validate NODE against REGISTRY and optional PARENT-NODE, returning nil when valid or a list of diagnostics formatted as `strings` (default), `pairs` or `plists` according to FORMAT.

#### Function: etaf-doc-registry-describe (registry &optional type)

Format all node definitions in REGISTRY (or a single node TYPE) as human-readable inspection text showing document syntax, derived attributes, ordinary attributes, accepted child types and active style rules.

#### Variable: etaf-doc-standard-catalog-types

Ordered list of standard shared container, callout, collection, visualization and living-document widget schema symbols installed by `etaf-doc-install-standard-catalog`.

#### Function: etaf-doc-install-standard-catalog (registry &rest hooks)

Install all standard shared container and living-document widget schemas listed in `etaf-doc-standard-catalog-types` into REGISTRY, configured by format-adapter keyword HOOKS (`:dialect`, `:include-child-nodes`, `:ctx-fn`, `:render-children`, `:inline-text`, `:asset-data`, `:typeset-view` and widget-specific extractors), and return REGISTRY.

### Editorial widgets

#### Variable: etaf-doc-widget-components

Alist mapping symbolic widget component names (`tabs`, `edge-tabs`, `accordion`, `steps`, `timeline`, `card`, `edge-panel`, `underline-field`, `log`, `status-bar`, `window-chrome`, `braille-chart`, `divider`, `stat`, `icon`) to custom renderer functions `(PROPS CHILDREN CTX)` or ETAF component symbols. Per-context `:components` alists override this global table.

#### Function: etaf-doc-register-widget-component (name renderer)

Register RENDERER (a function `(PROPS CHILDREN CTX)`, an ETAF component symbol, or nil to unregister) for symbolic document widget component NAME in `etaf-doc-widget-components`.

#### Function: etaf-doc-widget-leaf-button (palette label on-press &rest opts)

Return a single-face interactive leaf control with LABEL and ON-PRESS styled from PALETTE. OPTS accepts `:color`, `:background`, `:hover-bg`, `:help`, `:active`, `:ref` and `:padding`.

#### Function: etaf-doc-widget-pill (palette label active-p on-press &optional help (hover-p t))

Return a compact toggle pill with LABEL styled from PALETTE, reflecting ACTIVE-P and invoking ON-PRESS with optional HELP tooltip and HOVER-P hover styling.

#### Function: etaf-doc-widget-status-badge (palette text variant)

Return a borderless soft-tinted status pill displaying TEXT in semantic VARIANT (`ok`, `warn`, `danger`, `important`, `accent` or `muted`) from PALETTE.

#### Function: etaf-doc-widget-notice (palette message &optional variant)

Return an inline notice or loading strip displaying MESSAGE styled from PALETTE in optional VARIANT.

#### Function: etaf-doc-widget-progress-bars (palette rows available-width &optional options)

Render ROWS as a borderless editorial progress bar group fitted to AVAILABLE-WIDTH using PALETTE and optional display OPTIONS.

#### Function: etaf-doc-widget-line-chart (palette series available-width &optional options)

Render SERIES as a zero-wrap box-drawing line chart fitted to AVAILABLE-WIDTH using PALETTE and optional axis OPTIONS.

#### Function: etaf-doc-widget-source-card (palette title meta code-view &optional options)

Render a single-frame living-document source card wrapping CODE-VIEW with TITLE, META badge text and optional action OPTIONS from PALETTE.

#### Function: etaf-doc-widget-diff-ops (old-lines new-lines)

Compute memoized, size-capped normalized LCS diff ops between OLD-LINES and NEW-LINES.

#### Function: etaf-doc-widget-diff-pair-rows (ops)

Group normalized diff OPS into paired `(LEFT . RIGHT)` rows for split view.

### YAML frontmatter

#### Function: etaf-doc-frontmatter-split (text)

Split YAML frontmatter from TEXT, returning plist `(:frontmatter :body :bounds :raw-header)` or nil when TEXT has no valid YAML frontmatter block.

#### Function: etaf-doc-frontmatter-parse (text)

Parse YAML frontmatter from TEXT into an ordered alist `((KEY . VAL) ...)`. Maps `true` to `t`, `false` to `:false`, `null`/`~`/empty to nil, integers and floats to numbers (keeping ISO dates as strings), inline and block sequences to lists, and scalar values to unquoted strings.

#### Function: etaf-doc-frontmatter-patch (text updates)

Return TEXT with YAML frontmatter updated by alist UPDATES while preserving existing key order, comments and formatting of untouched lines. Mapping a key to `:delete` removes that key.

#### Function: etaf-doc-frontmatter-serialize (alist)

Format ordered ALIST as a complete YAML frontmatter block string delimited by `---` lines.

### Source span provenance

#### Function: etaf-doc-span-propertize (text span)

Return a copy of TEXT stamped with source-span provenance from SPAN `(BEG . END)`, splitting at whitespace boundaries so individual words retain exact offsets across word wrap.

#### Function: etaf-doc-span-at (buffer pos &optional prefer-before)

Return the 0-based source character offset for POS in BUFFER in O(1), or nil when no source span is present. PREFER-BEFORE checks the character before POS first when sitting on a boundary.

#### Function: etaf-doc-span-shift-tree (nodes delta)

Return AST list NODES with every `:begin`, `:end` and `:source-span` offset shifted by integer DELTA.

### Rendering context

#### Function: etaf-doc-ctx-make (&rest args)

Construct a lightweight document rendering context adapter from keyword ARGS bridging document applications to shared `etaf-doc` container and widget renderers without coupling `etaf-doc` to application structs.

#### Function: etaf-doc-ctx-paint-node (ctx node)

Paint a single child NODE inside narrowed document rendering context CTX.

#### Function: etaf-doc-ctx-length-columns (length available)

Resolve horizontal LENGTH spec to whole character cells against AVAILABLE columns.

#### Function: etaf-doc-ctx-vertical-length (length)

Normalize LENGTH to a vertical spacing specification accepted by Ebox.

#### Function: etaf-doc-ctx-border-width (length &optional default-px)

Convert parsed LENGTH spec into a bounded `(px N)` border width, defaulting to DEFAULT-PX.

#### Function: etaf-doc-ctx-padding-spec (pad)

Normalize PAD into a two-axis `((lh V) (ch H))` padding specification.

#### Function: etaf-doc-ctx-chrome-inset (pad-h &optional border-cols)

Return horizontal cells consumed by `2 * PAD-H + BORDER-COLS` (with BORDER-COLS defaulting to 2).

### Sortable and highlighted tables

#### Function: etaf-doc-table-parse-int-list (text)

Parse positive integers from space- or comma-separated TEXT.

#### Function: etaf-doc-table-parse-cell-coords (text)

Parse `ROW:COL` pairs from TEXT as `(ROW . COL)` conses.

#### Function: etaf-doc-table-sort-rows (rows col-idx dir &optional key-fn)

Sort body ROWS by 0-based column COL-IDX in DIR (`asc` or `desc`), using optional KEY-FN to extract sort keys.

#### Function: etaf-doc-table-tsv (rows &optional cell-text-fn)

Format table ROWS as tab-separated text for clipboard copy, using optional CELL-TEXT-FN to stringify cells.

#### Function: etaf-doc-table-column-widths (raw-widths avail &optional opts)

Clamp or expand RAW-WIDTHS for AVAIL columns according to OPTS (supporting water-filling, proportional clamping, and wide breakout).

#### Function: etaf-doc-table-view (spec)

Render a unified sortable, copyable and row/column/cell-highlighted table View from plist SPEC.

### Independent outline side window

#### Function: etaf-doc-outline-clamp-width (width &optional min-w max-w default-w)

Clamp Table-of-Contents side-window WIDTH to `[MIN-W..MAX-W]`, defaulting to DEFAULT-W.

#### Function: etaf-doc-outline-row-ref (key &optional prefix)

Return a deterministic host `:ref` symbol for outline item KEY using optional PREFIX.

#### Function: etaf-doc-outline-sync-viewport (toc-buffer active-ref &optional keep-viewport still-active-fn)

Keep ACTIVE-REF visible inside TOC-BUFFER's window, honoring KEEP-VIEWPORT and optional liveness predicate STILL-ACTIVE-FN.

#### Function: etaf-doc-outline-close (config)

Close and clean up the independent Table-of-Contents side window described by CONFIG.

#### Function: etaf-doc-outline-open (config)

Open or focus the independent Table-of-Contents side window described by CONFIG.

#### Function: etaf-doc-outline-toggle (config &optional arg)

Toggle the independent Table-of-Contents side window described by CONFIG, with optional prefix ARG forcing open or close.

### Live preview watching, scrolling and split sync

#### Function: etaf-doc-live-canonical-file (file)

Return the canonical truename of FILE for watch-table keys, or nil when FILE is invalid.

#### Function: etaf-doc-live-create-hub (&rest opts)

Create a live-preview file-watching and frame-scheduling hub from keyword OPTS.

#### Function: etaf-doc-live-lookup (hub file)

Return the registered live-preview session in HUB for FILE, or nil.

#### Function: etaf-doc-live-hub-tables (hub)

Return a plist exposing HUB's internal watch, session and timer hash tables for diagnostics and testing.

#### Function: etaf-doc-live-dispatch-event (hub file token event)

Dispatch a `filenotify` EVENT for canonical FILE in HUB guarded by unique descriptor identity TOKEN.

#### Function: etaf-doc-live-watch-file (hub file)

Arm or re-arm FILE's `filenotify` watch in HUB with a unique identity token (handling atomic-save re-arming cleanly).

#### Function: etaf-doc-live-register-file (hub file session)

Register SESSION for canonical FILE in HUB, arming file watching and save hooks.

#### Function: etaf-doc-live-unregister-file (hub file &optional session)

Stop watching FILE in HUB; when SESSION is given, unregister only if SESSION is still the registered owner.

#### Function: etaf-doc-live-schedule (hub file &optional immediate delay)

Schedule a coalesced 16 ms / 60 ms frame-yielding repaint for FILE in HUB (or immediate/custom DELAY when specified).

#### Function: etaf-doc-live-same-line-p (buffer marker pos)

Return non-nil when MARKER and POS sit on the same line of BUFFER in O(1).

#### Function: etaf-doc-live-schedule-scroll (session timer-key pending-key sync-fn &optional win new-start)

Coalesce cross-window follow-scroll onto a 0-second timer stored under TIMER-KEY and PENDING-KEY on SESSION, invoking SYNC-FN with WIN and NEW-START.

#### Function: etaf-doc-live-cancel-scroll (session timer-key pending-key &optional marker-key)

Cancel a pending follow-scroll timer and optional marker stored under TIMER-KEY, PENDING-KEY and MARKER-KEY on SESSION.

#### Function: etaf-doc-live-close-window (window preview-param source-param source-win origin-buf)

Cleanly remove split WINDOW or restore ORIGIN-BUF without disturbing unrelated panes, clearing PREVIEW-PARAM and SOURCE-PARAM markers.

#### Function: etaf-doc-live-open-split (source-buf opts)

Open a non-destructive right-side live preview split beside SOURCE-BUF configured by plist OPTS.

#### Function: etaf-doc-live-close-split (source-buf preview-buf preview-param source-param close-fn)

Close PREVIEW-BUF's split via CLOSE-FN while keeping SOURCE-BUF's window intact and clearing window parameters PREVIEW-PARAM and SOURCE-PARAM.

#### Function: etaf-doc-live-toggle-split (opts)

Toggle between single-window full preview and side-by-side source split according to plist OPTS.

### Shared layout, collection and interactive container views

#### Function: etaf-doc-node-box-view (ctx &optional opts)

Render a framed box container View in rendering context CTX with optional OPTS.

#### Function: etaf-doc-node-card-view (ctx &optional opts)

Render a card container View in rendering context CTX with optional OPTS.

#### Function: etaf-doc-nodes-parse-column-tracks (columns)

Return track width specs parsed from column track string COLUMNS, or nil.

#### Function: etaf-doc-nodes-column-widths (available tracks gap divider padding)

Return per-column integer cell widths for TRACKS inside AVAILABLE cells accounting for GAP, DIVIDER and PADDING.

#### Function: etaf-doc-node-columns-view (ctx &optional opts)

Render a responsive multi-column layout View in CTX with optional OPTS.

#### Function: etaf-doc-node-callout-view (ctx &optional opts)

Render a semantic callout (`note` through `danger`) View in CTX with optional OPTS.

#### Function: etaf-doc-node-details-view (ctx &optional opts)

Render a single collapsible details View in CTX with optional OPTS.

#### Function: etaf-doc-node-align-view (ctx align &optional opts)

Render a block alignment View for ALIGN in CTX with optional OPTS.

#### Function: etaf-doc-node-window-view (ctx &optional opts)

Render a framed window chrome View in CTX with optional OPTS.

#### Function: etaf-doc-node-panel-view (ctx &optional opts)

Render an edge-panel View in CTX with optional OPTS.

#### Function: etaf-doc-node-form-view (ctx rows &optional opts)

Render underlined form ROWS in CTX with optional OPTS.

#### Function: etaf-doc-node-log-view (ctx rows &optional opts)

Render structured log ROWS in CTX with optional OPTS.

#### Function: etaf-doc-node-statusbar-view (ctx keys &optional opts)

Render a status-bar View for KEYS in CTX with optional OPTS.

#### Function: etaf-doc-node-sparkline (text)

Convert comma- or space-separated numbers in TEXT to a Unicode eighth-block sparkline string.

#### Function: etaf-doc-node-steps-view (ctx items &optional opts)

Render a vertical numbered steps View for ITEMS in CTX with optional OPTS.

#### Function: etaf-doc-node-timeline-view (ctx events &optional opts)

Render a vertical or horizontal timeline View for EVENTS in CTX with optional OPTS.

#### Function: etaf-doc-node-stat-card-view (ctx stat &optional opts)

Render one 4-quadrant metric card View for STAT in CTX with optional OPTS.

#### Function: etaf-doc-node-stats-view (ctx stat-nodes &optional opts)

Render a responsive multi-column stats grid View for STAT-NODES in CTX with optional OPTS.

#### Function: etaf-doc-node-field-card-view (ctx)

Render an API parameter card View in CTX.

#### Function: etaf-doc-node-field-list-view (ctx pairs)

Render a booktabs key-value field list View for PAIRS in CTX.

#### Function: etaf-doc-node-file-tree-entry-info (text &optional strong-p)

Parse `(NAME COMMENT DIFF FOCUS)` metadata from file-tree entry TEXT with optional STRONG-P emphasis flag.

#### Function: etaf-doc-node-file-tree-view (ctx nodes &optional opts)

Render a framed file-tree View for forest NODES in CTX with optional OPTS.

#### Function: etaf-doc-node-chat-view (ctx items &optional opts)

Render a chat conversation View for ITEMS in CTX with optional OPTS.

#### Function: etaf-doc-node-tabs-view (ctx tabs &optional opts)

Render a `tabs`, `code-tabs` or `tab-panel` View for TABS in CTX with optional OPTS.

#### Function: etaf-doc-node-accordion-view (ctx raw-items &optional opts)

Render a collapsible accordion View for RAW-ITEMS in CTX with optional OPTS.

#### Function: etaf-doc-node-swiper-view (ctx slides &optional opts)

Render a swiper carousel View for SLIDES in CTX with optional OPTS.

#### Function: etaf-doc-node-code-tree-view (ctx files &optional opts)

Render a split file-list plus code-pane `code-tree` View for FILES in CTX with optional OPTS.

#### Function: etaf-doc-node-home-box-view (ctx &optional opts)

Render a `home-box` hero showcase View in CTX with optional OPTS.

#### Function: etaf-doc-node-link-card-view (ctx &optional opts)

Render a clickable `link-card` View in CTX with optional OPTS.

#### Function: etaf-doc-node-image-card-view (ctx &optional opts)

Render an `image-card` showcase View with image preview, title, description and optional link or lightbox action in CTX with optional OPTS.

#### Function: etaf-doc-node-qrcode-view (ctx &optional opts)

Render a centered QR code View in CTX with optional OPTS.

### Visualization, comparison and living-document widgets

#### Function: etaf-doc-widget-chart-parse-values (text)

Parse numeric tokens from space- or comma-separated TEXT.

#### Function: etaf-doc-widget-chart-parse-series (values-str &optional labels-str)

Parse a `((LABEL . NUMBER) ...)` series alist from VALUES-STR and optional LABELS-STR.

#### Function: etaf-doc-widget-chart-view (ctx kind series &optional opts)

Render a chart View of KIND (`line`, `bar`, `stacked` or `heatmap`) for SERIES in CTX with optional OPTS.

#### Function: etaf-doc-widget-progress-parse-row (line &optional allow-bare-number)

Parse LINE as `(LABEL VALUE MAX PERCENT DISPLAY)` for progress rendering, or nil when malformed. ALLOW-BARE-NUMBER accepts unlabeled numeric lines.

#### Function: etaf-doc-widget-progress-view (ctx rows &optional opts)

Render a progress bar group View for ROWS in CTX with optional OPTS.

#### Function: etaf-doc-widget-keymap-view (ctx pairs &optional opts)

Render a borderless editorial keymap table View for PAIRS in CTX with optional OPTS.

#### Function: etaf-doc-widget-breadcrumb-view (ctx items &optional opts)

Render an inline breadcrumb trail View for ITEMS in CTX with optional OPTS.

#### Function: etaf-doc-widget-diff-view (ctx spec)

Render a paired split or unified LCS diff widget View in CTX from SPEC.

#### Function: etaf-doc-widget-pros-cons-view (ctx spec)

Render a borderless equal-height pros-cons comparison View in CTX from SPEC.

#### Function: etaf-doc-widget-demo-view (ctx spec)

Render a live preview demo canvas with a collapsible source footer View in CTX from SPEC.

#### Function: etaf-doc-widget-include-view (ctx data)

Render an `include` source snippet card View for workspace asset DATA in CTX.

#### Function: etaf-doc-widget-code-ref-view (ctx data)

Render a `code-ref` symbol or line-slice source card View for workspace asset DATA in CTX.

#### Function: etaf-doc-widget-symbol-view (ctx data)

Render a live Emacs symbol API card View for introspection DATA in CTX.

#### Function: etaf-doc-widget-project-tree-view (ctx data)

Render a live workspace `project-tree` card View for tree DATA in CTX.

#### Function: etaf-doc-widget-git-log-view (ctx data)

Render a borderless editorial `git-log` commit list View for VCS DATA in CTX.

#### Function: etaf-doc-widget-git-diff-view (ctx data &optional default-title)

Render a colorized `git-diff` card View for VCS DATA in CTX with optional DEFAULT-TITLE.

#### Function: etaf-doc-widget-run-view (ctx spec)

Render an explicit-gate Runbook `run` card View in CTX from SPEC.

## Errors and recovery

- The date picker separates a draft from an error: text that is not yet a complete date is simply not reported, and submitting it signals `user-error` without writing the value; cancelling the session restores the activation value.
- The palette composes the list's validation: a malformed item list fails the render with `etaf-component-call-error` before any surface appears, and a missing close callback fails the same way.
- The sign-in panel validates its props and composes the dialog's own close-callback check before any surface appears; backend failures belong in STATUS, because the panel sends no request and has no transport error of its own.
- All three components are stateless: a rejected input leaves the caller's value and the mounted instance as they were.

**See also.** [UI Overview](ui-overview.md#errors-and-recovery).

```elisp :run
(etaf-view
 (column :width '(ch 60) :height '(lh 18) :item-gap '(lh 1)
   (etaf-ui-date-picker :value "2026-01-15" :label "Due")
   (etaf-ui-command-palette :open t :on-close #'ignore :on-select #'ignore
                         :items '((:key save :title "Save file")))))
```
