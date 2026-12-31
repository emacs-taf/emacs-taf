;;; etaf-doc.el --- Document parsing, typesetting, caching and editorial widgets for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.10
;; Package-Requires: ((emacs "29.1") (etaf "0.3.33"))
;; Keywords: text, tools, ui
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Shared document infrastructure for ETAF document applications (`etaf-md',
;; `etaf-org', `etaf-web', `etaf-manual', `etaf-translate'): Markdown parsing,
;; syntax highlighting, block view rendering, bounded LRU asset caches, async
;; QR/Mermaid/MathJax typesetting, unified node protocol and editorial widgets.
;;
;; Public API
;;
;; Load this package with (require 'etaf-doc) after adding the repository
;; root to `load-path'.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.  The ETAF Reference Manual contains workflows.
;;
;; Function: etaf-doc-markdown-parse (text &optional flavor)
;; Parse markdown TEXT into a document plist, or signal `etaf-doc-markdown-error'.
;; FLAVOR is a dialect name from `etaf-doc-markdown-flavors' (`etaf' is the
;; default), a feature plist overriding individual flags and extensions, or
;; nil for `etaf-doc-markdown-flavor'.  Keys are `:meta' (front matter alist),
;; `:title', `:children' (top-level blocks with heading ids), `:outline'
;; (`(LEVEL TEXT ID)' in document order), `:footnotes' (definitions with
;; `:label', `:number' and `:children') and `:features' (the resolved
;; extension plist, `:extensions' naming the syntax this module adds).  A
;; block is a plist with `:type' one of `heading', `paragraph', `code-block',
;; `blockquote', `list', `table', `thematic-break', `html-block',
;; `footnote-def', `definition-list' (items with `:term', `:children' and
;; `:definitions') and `math' (`:text' as written, `:display' for a `$$'
;; block).  An inline is a plist with `:type' one of `text', `code', `emph',
;; `strong', `strike', `link', `image', `autolink', `footnote-ref', `html',
;; `break', `subscript' and `superscript' (both carry `:rendered', the script
;; characters to paint), `abbreviation' (`:text' and its `:title'), `emoji'
;; (`:text' as written and `:char' to paint) and `math'.  A top-level block also
;; carries `:begin' and `:end', its half-open character range in TEXT, so a
;; caller maps an edit back to the block that holds it; nested blocks carry no
;; range because their offsets belong to the snippet their container parsed.
;;
;; Variable: etaf-doc-markdown-code-renderers
;; Renderers for one fenced language, as an alist of (LANGUAGE . FUNCTION).
;; FUNCTION receives the block and the rendering environment and returns a
;; View, or nil to keep the default.  This is where a language that needs a
;; program belongs -- a diagram language, a typesetter -- so the parser stays
;; pure Elisp and a missing program only means that block shows its source.
;; The environment's `:render-code-block' is consulted first and overrides the
;; table for one caller.
;;
;; Function: etaf-doc-highlight-code (language text)
;; Return runs colouring TEXT as LANGUAGE, or nil to paint it in one colour.
;; Emacs already knows how to read the language: this runs its major mode over
;; the text in a scratch buffer and turns the faces `font-lock' produced into
;; runs of `(:text STRING :props PLIST)'.  Only what a text run can express is
;; kept (colour, weight, slant, underline, strike-through), so a page of code
;; shows the colours the source buffer shows.  The answer is a pure function of
;; (LANGUAGE . TEXT) and is cached, so a repaint costs one lookup; languages
;; without an installed major mode fall back to the built-in lightweight
;; lexical scanner before returning nil for unsupported languages or blocks
;; over `etaf-doc-highlight--max-lines' or `--max-chars'.  Never signals.
;;
;; Variable: etaf-doc-highlight-languages
;; Fence language names and the major mode that reads each one, as an alist of
;; (NAME . MODE).  A mode whose library cannot be loaded is skipped, so adding a
;; name never makes a document fail to render.
;;
;; Function: etaf-doc-markdown-math-text (source)
;; Return SOURCE, a TeX formula, written as plain text; never signals.
;; The page paints a formula as text rather than an image: command names get
;; their symbols, `\frac{a}{b}' becomes `a/b', `\sqrt{x}' becomes `√(x)',
;; and `^{}' and `_{}' become the Unicode letters of that position.  Anything
;; the mapping does not know keeps its own characters, so a formula never
;; turns into noise.  Callers that want real typesetting return a View from
;; `:render-math' instead, which leaves this function as the fallback.
;;
;; Function: etaf-doc-markdown-view-block (block env)
;; Return BLOCK rendered as one ETAF View, or nil when nothing renders.
;; BLOCK is one top-level block of `etaf-doc-markdown-parse' and ENV is the
;; rendering environment described below.  A block that expands to several
;; Views is wrapped in one column, so callers own one node per block.
;;
;; Function: etaf-doc-markdown-view-blocks (blocks env &optional tight)
;;;###autoload (autoload 'etaf-doc-markdown-view-blocks "etaf-doc" nil nil)
;; Return the list of Views for BLOCKS in document order, or nil for empty input.
;; Consecutive blocks are separated by one blank line unless TIGHT is non-nil.
;; The list carries no container, so callers wrap it for scrolling, selection
;; or per-block references; a renderer that also wants the document's
;; footnote definitions appends the Views of `:footnotes' itself.
;;
;; Function: etaf-doc-markdown-render (source env &optional flavor tight)
;;;###autoload (autoload 'etaf-doc-markdown-render "etaf-doc" nil nil)
;; Parse and render Markdown SOURCE in ENV as one ETAF View, or nil.
;; SOURCE may be a Markdown string, a parsed document plist from
;; `etaf-doc-markdown-parse', or a list of block plists.  ENV may be a
;; rendering environment plist (`:palette' accepts both
;; `etaf-dual-theme-palette' plists and legacy alists) or a palette directly.
;;
;; The rendering environment is a plist.  `:palette' is required: either an
;; `etaf-dual-theme-palette' plist (`:canvas'/`:surface-0', `:ink-1', `:ink-2',
;; `:surface-1', `:border'/`:border-1', `:accent', etc.) or a legacy alist of
;; semantic color keys (`:ink', `:muted', `:faint', `:heading', `:accent',
;; `:accent-soft', `:panel', `:code-bg' (optional; inline code and code
;; blocks use it when present and fall back to `:panel'), `:border',
;; `:quote-bg', `:quote-bar',
;; `:table-header', `:table-stripe', `:heading-rule' (optional; the rule
;; under a level-1 and level-2 heading falls back to `:border'), `:ok',
;; `:ok-soft', `:warn',
;; `:warn-soft', `:danger', `:danger-soft', `:important' and
;; `:important-soft'); every color is read through it, so a palette change
;; never leaks a half-updated set of colors, and an unknown key signals
;; `etaf-doc-markdown-error'.  `:open-link' is called with a link URL;
;; `:link-hover' controls whether rendered links carry an `:accent-soft' hover
;; background (default t when omitted; nil suppresses link hover highlights);
;; `:heading-underline' controls whether headings draw a bottom rule on levels
;; 1–2 and underline inline links inside headings (default t when omitted; nil
;; suppresses both while keeping heading links active and body links underlined);
;; `:footnote-jump' with a footnote label; `:footnote-ref (label)' returns a
;; host `:ref' symbol attached to the footnote definition box; `:footnote-back
;; (label)' appends a clickable `↩' return control on each footnote definition;
;; `:on-copy (kind text lines)' is called after the code block copy button
;; copies TEXT into the kill ring; `:render-media (kind node env)'
;; returns the View for media, where KIND is `image', `video', `inline-image',
;; `table-image' or `html-media' (without it media renders as its alt text or
;; URL); for `table-image', ENV supplies `:table-cell' t, `:width' and
;; `:table-cell-width' set to the cell's inner content columns, and
;; `:table-cell-align';
;; `:render-code-block (block env)' may return a View for a code block and
;; nil keeps the default fenced block, so a diagram language can be drawn by a
;; program without teaching the renderer about it; `:render-math (block env)'
;; does the same for a display formula, whose block carries `:display' and its
;; TeX source, and nil keeps the text rendering; `:code-link (text)' is called with
;; the text of every code span and may return a URL or a (URL . HELP) cons
;; to make that span a focusable link, which keeps the code style, gains an
;; underline and calls `:open-link' with URL on activation, its help echo
;; being HELP or URL; `:alert-labels' is an alist
;; overriding the callout labels kind by kind; `:features' is the document's
;; resolved extension plist, which gates the alert callouts.
;; `:line-grid' non-nil keeps every rendered line at the standard line
;; height, for documents shown in a scrolling pane beside other content:
;; headings and footnote references keep the body font size, a level-1
;; heading uses the accent color and a level-2 heading gains a left accent
;; bar, so scrolling never changes the height of the lines it reveals.
;; Without `:line-grid' the top two heading levels draw a rule from
;; `:heading-rule' under their text, a fenced block with a language opens
;; with a header strip holding that language, a table draws its outer border
;; and one uniform hairline rule between columns and rows with the header row
;; distinguished by tint and bold weight (no stronger header rule and no
;; body-row zebra striping), and a quote paints its text in `:muted' while
;; links and code keep their own colors.
;; Table columns share the width in proportion to their widest cell, keep a
;; short unbreakable run such as a CJK word whole, and wrap longer cells at
;; word boundaries.
;;
;; Variable: etaf-doc-markdown-flavor
;; Default markdown dialect of `etaf-doc-markdown-parse', `etaf' unless set.
;; A FLAVOR argument overrides it.  `etaf' is the widest preset and what a
;; reader gets by opening a document; `gfm' and `commonmark' name the narrower
;; ones to use when a document has to parse exactly as those specifications
;; say, and a feature plist toggles individual flags and extensions.
;;
;; Variable: etaf-doc-markdown-flavors
;; Named markdown dialects and the syntax each one enables.
;; `commonmark' is the CommonMark core; `gfm' adds GitHub's extensions there
;; as well: tables, task lists, strikethrough, bare autolinks, footnotes,
;; alert blocks and front matter; `etaf' adds definition lists, sub- and
;; superscript, abbreviations and `$' math on top of `gfm'.  A preset is only
;; a set of switches over one parser, so a document written for one of them
;; still parses under another, with the syntax it did not enable showing as
;; literal text.  None of the added syntax needs an external program.
;;
;; Variable: etaf-doc-markdown-gfm-features
;; The feature plist GitHub Flavored Markdown enables: front matter, tables,
;; task lists, strikethrough, autolinks, footnotes and alert blocks.
;; A preset spells its own flags out, so extending this list never changes what
;; an older preset meant; use it to start a plist of your own.
;;
;; Function: etaf-doc-markdown-extension-p (name)
;; Return non-nil when the document being parsed enables extension NAME.
;; NAME is one of the symbols in a preset's `:extensions' list, such as
;; `emoji' or `definition-list'.  A parser extension calls this to decide
;; whether its syntax runs at all; disabled syntax stays literal text.
;;
;; Variable: etaf-doc-markdown-block-extensions
;; Block syntax the parser adds, as an alist of (NAME RECOGNIZER).
;; RECOGNIZER takes the remaining source lines and returns (BLOCK . REST) when
;; it claims them; `etaf-doc-markdown-extension-p' decides whether it runs.
;; Adding a block syntax means adding its recognizer here and its name to a
;; preset, which keeps one parser instead of forking it per dialect.
;;
;; Variable: etaf-doc-markdown-inline-extensions
;; Inline syntax the parser adds, as (NAME TRIGGER-CHAR RECOGNIZER).
;; TRIGGER-CHAR opens the syntax, or is nil for a recognizer that starts at a
;; word character such as an abbreviation.  RECOGNIZER takes (TEXT POSITION
;; END) and returns (NODE . NEXT) when it claims the text there.  The same
;; gating by `etaf-doc-markdown-extension-p' applies, so an inline extension a
;; preset does not enable never runs and its text stays as written.
;;
;; Variable: etaf-doc-markdown-emoji
;; Emoji shortcodes this renderer paints, as an alist of (NAME . CHARACTER).
;; A document writes `:tada:' and the page shows the character; a name outside
;; this table keeps its colons, and a time such as `12:30:45' is never a
;; shortcode.  Add entries here to teach the renderer more of them.
;;
;; Variable: etaf-doc-markdown-subscript-table
;; Characters a `~subscript~' run can be written with, as (CHAR . SCRIPT).
;; A character missing from the table keeps the source spelling, so the
;; construct paints what Unicode can express and never invents glyphs.
;;
;; Variable: etaf-doc-markdown-superscript-table
;; Characters a `^superscript^' run can be written with, as (CHAR . SCRIPT).
;; A character missing from the table keeps the source spelling, so the
;; construct paints what Unicode can express and never invents glyphs.
;;
;; Error: etaf-doc-markdown-error
;; Markdown document error
;; Signaled for an unknown dialect, a missing palette and unknown palette
;; keys; catch this condition with condition-case.
;;
;; Function: etaf-doc-cache-directory (&optional subdir)
;;;###autoload (autoload 'etaf-doc-cache-directory "etaf-doc" nil nil)
;; Return the unified `~/.cache/etaf-doc/' root or SUBDIR directory path.
;; SUBDIR may be a symbol or string (`images', `qrcode', `typeset', `diagrams').
;;
;; Function: etaf-doc-cache-schedule-refresh (session on-refresh &optional pending-key delay timer-key)
;;;###autoload (autoload 'etaf-doc-cache-schedule-refresh "etaf-doc" nil nil)
;; Coalesce async asset repaint of plist SESSION onto a single 0.12s timer.
;;
;; Function: etaf-doc-cache-prune-directory (directory &optional max-bytes max-files)
;; Schedule lazy idle LRU pruning of DIRECTORY to stay under MAX-BYTES and MAX-FILES.
;; Coalesces repeated calls per DIRECTORY so cache writes never stall rendering.
;;
;; Function: etaf-doc-cache-http-url-p (url)
;; Return non-nil when URL is an http:// or https:// URL.
;;
;; Function: etaf-doc-cache-image-url-p (url)
;; Return non-nil when remote URL points to a supported image extension.
;;
;; Function: etaf-doc-cache-video-url-p (url)
;; Return non-nil when remote URL points to a supported video extension.
;;
;; Function: etaf-doc-cache-image-path (url)
;; Return the local cached image path for remote URL from memory, or nil.
;; Never touches the disk or network, so it is safe to call inside :render.
;;
;; Function: etaf-doc-cache-warm-urls (urls &optional directory)
;; Populate in-memory cache from disk for remote URLS in DIRECTORY without network I/O.
;; Return non-nil when at least one URL was newly warmed.
;;
;; Function: etaf-doc-cache-request-urls (urls on-ready &optional options)
;; Queue asynchronous downloads for uncached remote image URLS.
;; Invokes ON-READY when cached images arrive; OPTIONS accepts :directory,
;; :max-bytes, :max-files, :max-per-page and :live-p.
;;
;; Function: etaf-doc-qrcode-available-p ()
;; Return non-nil when qrencode is available on exec-path.
;;
;; Function: etaf-doc-qrcode-file (text &optional directory)
;; Return the deterministic cached PNG file path for QR payload TEXT.
;;
;; Function: etaf-doc-qrcode-request-texts (texts on-ready &optional directory)
;; Queue asynchronous qrencode jobs for uncached QR payloads in TEXTS.
;; Invokes ON-READY whenever a new PNG finishes writing.
;;
;; Function: etaf-doc-typeset-available-p ()
;; Return non-nil when the embedded QuickJS native typesetting module is ready.
;;
;; Function: etaf-doc-typeset-info ()
;; Return engine metadata plist when the native QuickJS module is loaded, else nil.
;;
;; Function: etaf-doc-typeset-options-json (kind palette &optional options)
;; Return the JSON options string for KIND (mermaid or math) from PALETTE.
;; OPTIONS accepts :font-size, :pixels, :cell-height, :scale, :font-family and :mono-family.
;;
;; Function: etaf-doc-typeset-request (key kind source options-json cache-dir on-done &optional on-error live-p)
;; Queue SOURCE of KIND (mermaid or math) for KEY on the shared QuickJS worker.
;; Writes CACHE-DIR/KEY.svg and invokes (ON-DONE PATH) or (ON-ERROR MESSAGE FATAL-P).
;; Optional LIVE-P predicate cancels stale jobs via `etaf-doc--native-cancel'.
;;
;; Function: etaf-doc-typeset-cancel (target)
;; Cancel queued or in-flight native typeset jobs matching TARGET (request id,
;; string cache key, predicate function, or `all').
;;
;; Function: etaf-doc-typeset-image-pixels (path)
;; Return (WIDTH . HEIGHT) in pixels for PATH via fast header inspection.
;;
;; Function: etaf-doc-typeset-grid-for-pixels (pixels max-columns &optional max-rows cell-metrics)
;; Return (COLUMNS . ROWS) fitting PIXELS inside MAX-COLUMNS and MAX-ROWS.
;;
;; Function: etaf-doc-typeset-sanitize-svg (svg)
;; Return sanitized UTF-8 SVG text with active elements and unsafe links stripped.
;;
;; Function: etaf-doc-typeset-tint-svg (svg ink &optional page-bg)
;; Adapt monochrome black/white fills and strokes in SVG for INK on PAGE-BG.
;;
;; Function: etaf-doc-typeset-failed-p (key &optional ttl)
;;;###autoload (autoload 'etaf-doc-typeset-failed-p "etaf-doc" nil nil)
;; Return failure message when KEY failed within TTL seconds (default 120), else nil.
;;
;; Function: etaf-doc-typeset-record-failure (key &optional message)
;;;###autoload (autoload 'etaf-doc-typeset-record-failure "etaf-doc" nil nil)
;; Record failure MESSAGE for typeset cache KEY with current timestamp.
;;
;; Function: etaf-doc-typeset-clear-failed (&optional key)
;;;###autoload (autoload 'etaf-doc-typeset-clear-failed "etaf-doc" nil nil)
;; Clear failed typeset entry KEY, or clear all failed entries when KEY is nil.
;;
;; Function: etaf-doc-typeset-page-colors (palette &optional background)
;;;###autoload (autoload 'etaf-doc-typeset-page-colors "etaf-doc" nil nil)
;; Extract the 12 `#rrggbb' page color roles (`:ink', `:panel', `:panel2',
;; `:border', `:muted', `:quote', `:accent', `:ok', `:warn', `:important',
;; `:danger', `:page') from PALETTE (alist, dual-theme plist, or ENV).
;;
;; Function: etaf-doc-typeset-external-available-p (kind)
;;;###autoload (autoload 'etaf-doc-typeset-external-available-p "etaf-doc" nil nil)
;; Return non-nil when external diagram engine KIND (`dot', `graphviz', `plantuml') is installed.
;;
;; Function: etaf-doc-typeset-request-external (key kind source palette &optional cache-dir on-done on-error options)
;;;###autoload (autoload 'etaf-doc-typeset-request-external "etaf-doc" nil nil)
;; Run `dot'/`graphviz' or `plantuml' asynchronously to SVG and write CACHE-DIR/KEY.svg.
;;
;; Function: etaf-doc-typeset-figure-view (kind path &optional options)
;;;###autoload (autoload 'etaf-doc-typeset-figure-view "etaf-doc" nil nil)
;; Render a cached formula or diagram SVG PATH of KIND as an ETAF View.
;;
;; Function: etaf-doc-typeset-write-svg (cache-dir key svg)
;; Sanitize and atomically write SVG to CACHE-DIR/KEY.svg, returning its path.
;;
;; Variable: etaf-doc-theme-palettes
;; Curated reading palettes (dark, light, sepia) shared across document apps.
;;
;; Function: etaf-doc-theme-color (palette key &optional fallback)
;;;###autoload (autoload 'etaf-doc-theme-color "etaf-doc" nil nil)
;; Return semantic color KEY from PALETTE (dual-theme plist or alist), or FALLBACK.
;;
;; Function: etaf-doc-theme-palette (palette)
;;;###autoload (autoload 'etaf-doc-theme-palette "etaf-doc" nil nil)
;; Normalize PALETTE (dual-theme plist or legacy alist) into a document alist.
;;
;; Function: etaf-doc-theme-hex-color (color)
;; Return COLOR as #rrggbb, or COLOR unchanged when it does not resolve.
;;
;; Function: etaf-doc-theme-mix-color (base overlay weight)
;; Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as #rrggbb.
;;
;; Function: etaf-doc-theme-contrast-ratio (first second)
;; Return the WCAG contrast ratio between FIRST and SECOND, or nil.
;;
;; Function: etaf-doc-theme-palette-from-faces (&optional frame)
;; Return a semantic palette alist derived from FRAME's Emacs faces.
;;
;; Function: etaf-doc-theme-valid-p (theme)
;; Return non-nil when THEME names a valid document or ETAF theme family.
;;
;; Function: etaf-doc-theme-resolve (theme &optional app frame error-symbol)
;; Return the semantic document palette alist for THEME, optional APP and FRAME.
;;
;; Function: etaf-doc-theme-tokens (theme-or-palette &optional error-symbol)
;; Return the ETAF UI theme token plist for THEME-OR-PALETTE.
;;
;; Function: etaf-doc-theme-cell-metrics ()
;; Return (CELL-WIDTH . CELL-HEIGHT) in pixels from active display metrics.
;;
;; Function: etaf-doc-theme-pulse-line (&optional buffer)
;; Momentarily highlight the current line in BUFFER (safe on TTY and GUI).
;;
;; Function: etaf-doc-assets-workspace-root (dir)
;; Return the canonical workspace root directory containing DIR.
;;
;; Function: etaf-doc-assets-safe-path (dir relpath)
;; Resolve RELPATH relative to DIR strictly inside its workspace root, or nil.
;;
;; Function: etaf-doc-assets-lang-for-path (path)
;; Infer a canonical syntax-highlight language tag from file PATH.
;;
;; Function: etaf-doc-assets-read-slice (dir relpath &optional options)
;; Safely read a bounded source slice from RELPATH under DIR's workspace root.
;; OPTIONS accepts :lines, :region, :section, :symbol, :context, :lang,
;; :default-lines, :max-bytes and :max-lines.
;;
;; Function: etaf-doc-assets-inspect-symbol (name &optional workspace-dir)
;; Return live Emacs symbol introspection plist for NAME.
;;
;; Function: etaf-doc-assets-project-tree (dir relpath &optional options)
;; Compute a bounded workspace directory tree for RELPATH under DIR.
;;
;; Function: etaf-doc-assets-git-log-async (dir on-done &optional options)
;; Run Git or Jujutsu log asynchronously for DIR's workspace and invoke ON-DONE.
;;
;; Function: etaf-doc-assets-git-diff-async (dir on-done &optional options)
;; Run Git or Jujutsu diff asynchronously for DIR's workspace and invoke ON-DONE.
;;
;; Function: etaf-doc-assets-run-command (dir command on-state &optional options)
;;;###autoload (autoload 'etaf-doc-assets-run-command "etaf-doc" nil nil)
;; Confirm and execute L2 Runbook shell COMMAND in sandboxed workspace DIR.
;;
;; Function: etaf-doc-protocol-convert (type value)
;; Convert VALUE to document attribute TYPE, or return nil when incompatible.
;;
;; Function: etaf-doc-protocol-validate-value (key decl value source &optional style)
;; Return a diagnostic message when VALUE violates DECL for KEY from SOURCE.
;;
;; Function: etaf-doc-protocol-check-declarations (type decls derived error-symbol &optional allow-nil-default)
;; Validate attribute declarations DECLS of TYPE; signal ERROR-SYMBOL on invalid shape.
;;
;; Function: etaf-doc-protocol-define-node (registry type args contract error-symbol &optional shipped-p allow-nil-default)
;; Register or update node TYPE in hash table REGISTRY using plist ARGS.
;;
;; Function: etaf-doc-protocol-undefine-node (registry styles type)
;; Restore shipped TYPE or remove user TYPE from REGISTRY and STYLES.
;;
;; Function: etaf-doc-protocol-load-directory (directory &optional label)
;; Load every .el file in DIRECTORY in sorted filename order.
;;
;; Function: etaf-doc-registry-create (&rest options)
;;;###autoload (autoload 'etaf-doc-registry-create "etaf-doc" nil nil)
;; Create a parameterized `etaf-doc-registry' from keyword OPTIONS.
;;
;; Function: etaf-doc-registry-define (registry type &rest args)
;;;###autoload (autoload 'etaf-doc-registry-define "etaf-doc" nil nil)
;; Register or update node TYPE in REGISTRY using keyword ARGS.
;;
;; Function: etaf-doc-registry-undefine (registry type)
;;;###autoload (autoload 'etaf-doc-registry-undefine "etaf-doc" nil nil)
;; Restore shipped TYPE or remove user TYPE and its style rules from REGISTRY.
;;
;; Function: etaf-doc-registry-get (registry type-or-name)
;;;###autoload (autoload 'etaf-doc-registry-get "etaf-doc" nil nil)
;; Return definition plist for symbol or string TYPE-OR-NAME in REGISTRY.
;;
;; Function: etaf-doc-registry-find-by-name (registry name)
;;;###autoload (autoload 'etaf-doc-registry-find-by-name "etaf-doc" nil nil)
;; Return (TYPE . DEFINITION) in REGISTRY matching document NAME, or nil.
;;
;; Function: etaf-doc-registry-list (registry)
;;;###autoload (autoload 'etaf-doc-registry-list "etaf-doc" nil nil)
;; Return sorted list of registered node type symbols in REGISTRY.
;;
;; Function: etaf-doc-registry-revision (registry)
;;;###autoload (autoload 'etaf-doc-registry-revision "etaf-doc" nil nil)
;; Return the monotonic integer revision counter of REGISTRY.
;;
;; Function: etaf-doc-registry-styles (registry)
;;;###autoload (autoload 'etaf-doc-registry-styles "etaf-doc" nil nil)
;; Return ordered (SELECTOR (KEY VAL) ...) style rules of REGISTRY.
;;
;; Function: etaf-doc-registry-derived-attributes (registry type)
;;;###autoload (autoload 'etaf-doc-registry-derived-attributes "etaf-doc" nil nil)
;; Return TYPE's derived attribute names (non-keyword symbols) in REGISTRY.
;;
;; Function: etaf-doc-registry-set-attr (registry selector rules)
;;;###autoload (autoload 'etaf-doc-registry-set-attr "etaf-doc" nil nil)
;; Install style RULES for SELECTOR (`tag', `.class', `#id', `[attr=val]', or list) in REGISTRY.
;;
;; Function: etaf-doc-registry-clear-attrs (registry &optional selector)
;;;###autoload (autoload 'etaf-doc-registry-clear-attrs "etaf-doc" nil nil)
;; Clear all style rules in REGISTRY, or only rules matching SELECTOR.
;;
;; Function: etaf-doc-registry-set-view (registry type function &rest args)
;;;###autoload (autoload 'etaf-doc-registry-set-view "etaf-doc" nil nil)
;; Set or restore paint FUNCTION on node TYPE in REGISTRY.
;;
;; Function: etaf-doc-registry-resolve-attr (registry node key &optional parent-node)
;;;###autoload (autoload 'etaf-doc-registry-resolve-attr "etaf-doc" nil nil)
;; Resolve final value of attribute KEY on NODE through REGISTRY's cascade.
;;
;; Function: etaf-doc-registry-resolve-attrs (registry node &optional parent-node)
;;;###autoload (autoload 'etaf-doc-registry-resolve-attrs "etaf-doc" nil nil)
;; Resolve all declared, derived, and rule attributes on NODE as a fresh plist.
;;
;; Function: etaf-doc-registry-validate (registry node &optional parent-node format)
;;;###autoload (autoload 'etaf-doc-registry-validate "etaf-doc" nil nil)
;; Validate NODE against REGISTRY and optional PARENT-NODE; return nil when valid.
;;
;; Function: etaf-doc-registry-describe (registry &optional type)
;;;###autoload (autoload 'etaf-doc-registry-describe "etaf-doc" nil nil)
;; Return REGISTRY (or single node TYPE) formatted as readable inspection text.
;;
;; Variable: etaf-doc-widget-components
;; Alist mapping symbolic widget component names (`tabs', `edge-tabs',
;; `accordion', `steps', `timeline', `card', `edge-panel', `underline-field',
;; `log', `status-bar', `window-chrome', `braille-chart', `divider', `stat',
;; `icon') to custom renderer functions `(PROPS CHILDREN CTX)' or ETAF component
;; symbols.  Per-context `:components' alists override this global table.
;;
;; Function: etaf-doc-register-widget-component (name renderer)
;; Register RENDERER (function, ETAF component symbol, or nil to unregister)
;; for symbolic document widget component NAME in `etaf-doc-widget-components'.
;;
;; Function: etaf-doc-widget-leaf-button (palette label on-press &rest opts)
;; Return a single-face interactive leaf control styled from PALETTE.
;;
;; Function: etaf-doc-widget-pill (palette label active-p on-press &optional help (hover-p t))
;; Return a compact toggle pill with LABEL styled from PALETTE.
;;
;; Function: etaf-doc-widget-status-badge (palette text variant)
;; Return a borderless soft-tinted status pill for TEXT in VARIANT.
;;
;; Function: etaf-doc-widget-notice (palette message &optional variant)
;; Return an inline notice or loading strip for MESSAGE styled from PALETTE.
;;
;; Function: etaf-doc-widget-progress-bars (palette rows available-width &optional options)
;; Render ROWS as a borderless editorial progress bar group from PALETTE.
;;
;; Function: etaf-doc-widget-line-chart (palette series available-width &optional options)
;; Render SERIES as a zero-wrap box-drawing line chart from PALETTE.
;;
;; Function: etaf-doc-widget-source-card (palette title meta code-view &optional options)
;; Render a single-frame living-doc code card around CODE-VIEW from PALETTE.
;;
;; Function: etaf-doc-widget-diff-ops (old-lines new-lines)
;; Compute memoized, size-capped normalized LCS diff ops between OLD-LINES and NEW-LINES.
;;
;; Function: etaf-doc-frontmatter-split (text)
;; Split YAML frontmatter from TEXT; return plist (:frontmatter :body :bounds
;; :raw-header) or nil when TEXT has no valid YAML frontmatter block.
;;
;; Function: etaf-doc-frontmatter-parse (text)
;; Parse YAML frontmatter from TEXT into an ordered alist ((KEY . VAL) ...).
;; Maps true to t, false to :false, null/~/empty to nil, numbers to numbers,
;; inline and block sequences to lists, and strings to unquoted strings.
;;
;; Function: etaf-doc-frontmatter-patch (text updates)
;; Return TEXT with YAML frontmatter updated by alist UPDATES while preserving
;; existing key order, comments and formatting of untouched lines.  A value of
;; :delete removes the key.
;;
;; Function: etaf-doc-frontmatter-serialize (alist)
;; Format ordered ALIST as a complete YAML frontmatter block string.
;;
;; Function: etaf-doc-span-propertize (text span)
;; Return copy of TEXT stamped with `etaf-doc-source-span' from SPAN (BEG . END).
;;
;; Function: etaf-doc-span-at (buffer pos &optional prefer-before)
;; Return 0-based source character offset for POS in BUFFER in O(1), or nil.
;;
;; Function: etaf-doc-span-shift-tree (nodes delta)
;; Return AST list NODES with all :begin, :end and :source-span shifted by DELTA.
;;
;; Function: etaf-doc-widget-diff-pair-rows (ops)
;; Group normalized diff OPS into paired (LEFT . RIGHT) rows for split view.
;;
;; Function: etaf-doc-ctx-make (&rest args)
;; Construct an `etaf-doc-ctx' adapter struct from keyword ARGS.
;;
;; Function: etaf-doc-ctx-paint-node (ctx node)
;; Paint a single child NODE inside narrowed `etaf-doc-ctx' CTX.
;;
;; Function: etaf-doc-ctx-length-columns (length available)
;; Resolve horizontal LENGTH spec to whole character cells against AVAILABLE.
;;
;; Function: etaf-doc-ctx-vertical-length (length)
;; Normalize LENGTH to vertical spacing accepted by Ebox.
;;
;; Function: etaf-doc-ctx-border-width (length &optional default-px)
;; Convert parsed LENGTH spec into a bounded (px N) border width.
;;
;; Function: etaf-doc-ctx-padding-spec (pad)
;; Normalize PAD into a 2-axis ((lh V) (ch H)) padding spec.
;;
;; Function: etaf-doc-ctx-chrome-inset (pad-h &optional border-cols)
;; Return horizontal cells consumed by 2 * PAD-H + BORDER-COLS (default 2).
;;
;; Function: etaf-doc-table-parse-int-list (text)
;; Parse positive integers from space/comma-separated TEXT.
;;
;; Function: etaf-doc-table-parse-cell-coords (text)
;; Parse ROW:COL pairs from TEXT as (ROW . COL) conses.
;;
;; Function: etaf-doc-table-sort-rows (rows col-idx dir &optional key-fn)
;; Sort body ROWS by 0-based COL-IDX in DIR (asc or desc).
;;
;; Function: etaf-doc-table-tsv (rows &optional cell-text-fn)
;; Format table ROWS as tab-separated text for clipboard copy.
;;
;; Function: etaf-doc-table-column-widths (raw-widths avail &optional opts)
;; Clamp or expand RAW-WIDTHS for AVAIL columns according to OPTS.
;;
;; Function: etaf-doc-table-view (spec)
;; Render a unified sortable and highlighted table View from plist SPEC.
;;
;; Function: etaf-doc-outline-clamp-width (width &optional min-w max-w default-w)
;; Clamp TOC side-window WIDTH to [MIN-W..MAX-W], defaulting to DEFAULT-W.
;;
;; Function: etaf-doc-outline-row-ref (key &optional prefix)
;; Return deterministic host :ref symbol for outline item KEY.
;;
;; Function: etaf-doc-outline-sync-viewport (toc-buffer active-ref &optional keep-viewport still-active-fn)
;; Keep ACTIVE-REF visible inside TOC-BUFFER's window.
;;
;; Function: etaf-doc-outline-close (config)
;; Close and clean up the independent TOC side window described by CONFIG.
;;
;; Function: etaf-doc-outline-open (config)
;; Open or focus the independent TOC side window described by CONFIG.
;;
;; Function: etaf-doc-outline-toggle (config &optional arg)
;; Toggle the independent TOC side window described by CONFIG.
;;
;; Function: etaf-doc-live-canonical-file (file)
;; Return canonical truename of FILE for watch-table keys, or nil.
;;
;; Function: etaf-doc-live-create-hub (&rest opts)
;; Create a live-preview file-watching and frame-scheduling hub.
;;
;; Function: etaf-doc-live-lookup (hub file)
;; Return the registered session in HUB for FILE, or nil.
;;
;; Function: etaf-doc-live-hub-tables (hub)
;; Return plist of internal watch/session/timer hash tables of HUB.
;;
;; Function: etaf-doc-live-dispatch-event (hub file token event)
;; Dispatch a filenotify EVENT for canonical FILE in HUB guarded by TOKEN.
;;
;; Function: etaf-doc-live-watch-file (hub file)
;; Arm or re-arm FILE's filenotify watch in HUB with a unique identity token.
;;
;; Function: etaf-doc-live-register-file (hub file session)
;; Register SESSION for canonical FILE in HUB, arming file watch and hooks.
;;
;; Function: etaf-doc-live-unregister-file (hub file &optional session)
;; Stop watching FILE in HUB; when SESSION is given, only if still owner.
;;
;; Function: etaf-doc-live-schedule (hub file &optional immediate delay)
;; Schedule coalesced 16ms/60ms repaint for FILE in HUB.
;;
;; Function: etaf-doc-live-same-line-p (buffer marker pos)
;; Return non-nil when MARKER and POS sit on the same line of BUFFER in O(1).
;;
;; Function: etaf-doc-live-schedule-scroll (session timer-key pending-key sync-fn &optional win new-start)
;; Coalesce cross-window follow-scroll onto a 0s timer stored on SESSION.
;;
;; Function: etaf-doc-live-cancel-scroll (session timer-key pending-key &optional marker-key)
;; Cancel pending follow-scroll timer and optional marker on SESSION.
;;
;; Function: etaf-doc-live-close-window (window preview-param source-param source-win origin-buf)
;; Cleanly remove split WINDOW or restore ORIGIN-BUF without touching other panes.
;;
;; Function: etaf-doc-live-open-split (source-buf opts)
;; Open a non-destructive right-side live preview split beside SOURCE-BUF.
;;
;; Function: etaf-doc-live-close-split (source-buf preview-buf preview-param source-param close-fn)
;; Close PREVIEW-BUF's split while keeping SOURCE-BUF's window alive.
;;
;; Function: etaf-doc-live-toggle-split (opts)
;; Toggle between single-window full preview and side-by-side source split.
;;
;; Function: etaf-doc-node-box-view (ctx &optional opts)
;; Render a framed box container View in CTX.
;;
;; Function: etaf-doc-node-card-view (ctx &optional opts)
;; Render a card container View in CTX.
;;
;; Function: etaf-doc-nodes-parse-column-tracks (columns)
;; Return track width specs parsed from track string COLUMNS, or nil.
;;
;; Function: etaf-doc-nodes-column-widths (available tracks gap divider padding)
;; Return per-column integer cell widths for TRACKS inside AVAILABLE cells.
;;
;; Function: etaf-doc-node-columns-view (ctx &optional opts)
;; Render responsive multi-column layout View in CTX.
;;
;; Function: etaf-doc-node-callout-view (ctx &optional opts)
;; Render a semantic callout (note..danger) View in CTX.
;;
;; Function: etaf-doc-node-details-view (ctx &optional opts)
;; Render a single collapsible details View in CTX.
;;
;; Function: etaf-doc-node-align-view (ctx align &optional opts)
;; Render block alignment View for ALIGN in CTX.
;;
;; Function: etaf-doc-node-window-view (ctx &optional opts)
;; Render a framed window chrome View in CTX.
;;
;; Function: etaf-doc-node-panel-view (ctx &optional opts)
;; Render an edge-panel View in CTX.
;;
;; Function: etaf-doc-node-form-view (ctx rows &optional opts)
;; Render underlined form ROWS in CTX.
;;
;; Function: etaf-doc-node-log-view (ctx rows &optional opts)
;; Render structured log ROWS in CTX.
;;
;; Function: etaf-doc-node-statusbar-view (ctx keys &optional opts)
;; Render status-bar View for KEYS in CTX.
;;
;; Function: etaf-doc-node-sparkline (text)
;; Convert comma/space-separated numbers in TEXT to an eighth-block sparkline.
;;
;; Function: etaf-doc-node-steps-view (ctx items &optional opts)
;; Render vertical steps View for ITEMS in CTX.
;;
;; Function: etaf-doc-node-timeline-view (ctx events &optional opts)
;; Render vertical or horizontal timeline View for EVENTS in CTX.
;;
;; Function: etaf-doc-node-stat-card-view (ctx stat &optional opts)
;; Render one 4-quadrant metric card for STAT in CTX.
;;
;; Function: etaf-doc-node-stats-view (ctx stat-nodes &optional opts)
;; Render responsive multi-column stats grid for STAT-NODES in CTX.
;;
;; Function: etaf-doc-node-field-card-view (ctx)
;; Render API parameter card View in CTX.
;;
;; Function: etaf-doc-node-field-list-view (ctx pairs)
;; Render booktabs key-value field list PAIRS in CTX.
;;
;; Function: etaf-doc-node-file-tree-entry-info (text &optional strong-p)
;; Parse (NAME COMMENT DIFF FOCUS) from file-tree entry TEXT.
;;
;; Function: etaf-doc-node-file-tree-view (ctx nodes &optional opts)
;; Render framed file-tree View for forest NODES in CTX.
;;
;; Function: etaf-doc-node-chat-view (ctx items &optional opts)
;; Render chat conversation View for ITEMS in CTX.
;;
;; Function: etaf-doc-node-tabs-view (ctx tabs &optional opts)
;; Render tabs, code-tabs or tab-panel View for TABS in CTX.
;;
;; Function: etaf-doc-node-accordion-view (ctx raw-items &optional opts)
;; Render accordion View for RAW-ITEMS in CTX.
;;
;; Function: etaf-doc-node-swiper-view (ctx slides &optional opts)
;; Render swiper carousel View for SLIDES in CTX.
;;
;; Function: etaf-doc-node-code-tree-view (ctx files &optional opts)
;; Render split file-list + code-pane code-tree View for FILES in CTX.
;;
;; Function: etaf-doc-node-home-box-view (ctx &optional opts)
;; Render home-box hero View in CTX.
;;
;; Function: etaf-doc-node-link-card-view (ctx &optional opts)
;; Render clickable link-card View in CTX.
;;
;; Function: etaf-doc-node-image-card-view (ctx &optional opts)
;;;###autoload (autoload 'etaf-doc-node-image-card-view "etaf-doc" nil nil)
;; Render image-card showcase View in CTX.
;;
;; Function: etaf-doc-node-qrcode-view (ctx &optional opts)
;; Render centered qrcode View in CTX.
;;
;; Function: etaf-doc-widget-chart-parse-values (text)
;; Parse numeric tokens from space/comma-separated TEXT.
;;
;; Function: etaf-doc-widget-chart-parse-series (values-str &optional labels-str)
;; Parse ((LABEL . NUMBER) ...) series from VALUES-STR and optional LABELS-STR.
;;
;; Function: etaf-doc-widget-chart-view (ctx kind series &optional opts)
;; Render chart of KIND (line, bar, stacked, heatmap) for SERIES in CTX.
;;
;; Function: etaf-doc-widget-progress-parse-row (line &optional allow-bare-number)
;; Parse LINE as (LABEL VALUE MAX PERCENT DISPLAY) for progress, or nil.
;;
;; Function: etaf-doc-widget-progress-view (ctx rows &optional opts)
;; Render progress bar group for ROWS in CTX.
;;
;; Function: etaf-doc-widget-keymap-view (ctx pairs &optional opts)
;; Render borderless editorial keymap table for PAIRS in CTX.
;;
;; Function: etaf-doc-widget-breadcrumb-view (ctx items &optional opts)
;; Render inline breadcrumb trail for ITEMS in CTX.
;;
;; Function: etaf-doc-widget-diff-view (ctx spec)
;; Render paired/unified LCS diff widget View in CTX from SPEC.
;;
;; Function: etaf-doc-widget-pros-cons-view (ctx spec)
;; Render borderless equal-height pros-cons comparison View from SPEC.
;;
;; Function: etaf-doc-widget-demo-view (ctx spec)
;; Render demo live preview canvas + collapsible source footer from SPEC.
;;
;; Function: etaf-doc-widget-include-view (ctx data)
;; Render include source snippet card for asset DATA in CTX.
;;
;; Function: etaf-doc-widget-code-ref-view (ctx data)
;; Render code-ref symbol/line source card for asset DATA in CTX.
;;
;; Function: etaf-doc-widget-symbol-view (ctx data)
;; Render live Emacs symbol API card for asset DATA in CTX.
;;
;; Function: etaf-doc-widget-project-tree-view (ctx data)
;; Render live workspace project-tree card for asset DATA in CTX.
;;
;; Function: etaf-doc-widget-git-log-view (ctx data)
;; Render borderless editorial git-log commit list for asset DATA in CTX.
;;
;; Function: etaf-doc-widget-git-diff-view (ctx data &optional default-title)
;; Render colorized git-diff card for asset DATA in CTX.
;;
;; Function: etaf-doc-widget-run-view (ctx spec)
;; Render explicit-gate Runbook run card in CTX from SPEC.
;;
;; Variable: etaf-doc-standard-catalog-types
;; Ordered list of standard shared container and living-doc widget schemas.
;;
;; Function: etaf-doc-install-standard-catalog (registry &rest hooks)
;;;###autoload (autoload 'etaf-doc-install-standard-catalog "etaf-doc" nil nil)
;; Install all standard shared container and living-doc schemas into REGISTRY.

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-doc")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-doc.el" dir))
                                (file-exists-p (expand-file-name "etaf-doc.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir)
      (when (and (bound-and-true-p byte-compile-current-file)
                 (equal (file-name-nondirectory byte-compile-current-file)
                        "etaf-doc.el"))
        (let ((pkg-dir (file-name-directory (directory-file-name lisp-dir)))
              (mods '("etaf-doc-frontmatter" "etaf-doc-span" "etaf-doc-theme"
                      "etaf-doc-components" "etaf-doc-markdown-syntax"
                      "etaf-doc-markdown-inline" "etaf-doc-markdown-parse"
                      "etaf-doc-highlight-lex" "etaf-doc-highlight"
                      "etaf-doc-markdown-inline-view" "etaf-doc-markdown-code"
                      "etaf-doc-markdown-table" "etaf-doc-markdown"
                      "etaf-doc-svg" "etaf-doc-cache" "etaf-doc-qrcode"
                      "etaf-doc-typeset" "etaf-doc-typeset-figure"
                      "etaf-doc-assets" "etaf-doc-protocol"
                      "etaf-doc-registry" "etaf-doc-widgets" "etaf-doc-ctx"
                      "etaf-doc-table" "etaf-doc-outline" "etaf-doc-live"
                      "etaf-doc-nodes-layout" "etaf-doc-nodes-collections"
                      "etaf-doc-nodes-interactive" "etaf-doc-widgets-viz"
                      "etaf-doc-widgets-live" "etaf-doc-catalog-base"
                      "etaf-doc-catalog-containers" "etaf-doc-catalog-widgets"
                      "etaf-doc-catalog"))
              clean-lp stale)
          (dolist (p load-path)
            (unless (and (stringp p)
                         (not (equal (directory-file-name (expand-file-name p))
                                     (directory-file-name lisp-dir)))
                         (string-match-p "/etaf-doc-[0-9][^/]*/lisp/?\\'" p))
              (push p clean-lp)))
          (setq load-path (nreverse clean-lp))
          (dolist (mod mods)
            (when (featurep (intern mod))
              (let ((hist load-history) src)
                (while (and hist (not src))
                  (when (member (cons 'provide (intern mod)) (cdar hist))
                    (setq src (caar hist)))
                  (setq hist (cdr hist)))
                (when (or (null src) (not (file-in-directory-p src pkg-dir)))
                  (setq stale t)))))
          (when stale
            (dolist (mod mods)
              (load (expand-file-name (concat mod ".el") lisp-dir) nil t t))))))))

(require 'etaf)
(require 'etaf-doc-frontmatter)
(require 'etaf-doc-span)
(require 'etaf-doc-theme)
(require 'etaf-doc-components)
(require 'etaf-doc-markdown-syntax)
(require 'etaf-doc-markdown-inline)
(require 'etaf-doc-markdown-parse)
(require 'etaf-doc-highlight-lex)
(require 'etaf-doc-highlight)
(require 'etaf-doc-markdown-inline-view)
(require 'etaf-doc-markdown-code)
(require 'etaf-doc-markdown-table)
(require 'etaf-doc-markdown)
(require 'etaf-doc-svg)
(require 'etaf-doc-cache)
(require 'etaf-doc-qrcode)
(require 'etaf-doc-typeset)
(require 'etaf-doc-typeset-figure)
(require 'etaf-doc-assets)
(require 'etaf-doc-protocol)
(require 'etaf-doc-registry)
(require 'etaf-doc-widgets)
(require 'etaf-doc-ctx)
(require 'etaf-doc-table)
(require 'etaf-doc-outline)
(require 'etaf-doc-live)
(require 'etaf-doc-nodes-layout)
(require 'etaf-doc-nodes-collections)
(require 'etaf-doc-nodes-interactive)
(require 'etaf-doc-widgets-viz)
(require 'etaf-doc-widgets-live)
(require 'etaf-doc-catalog-base)
(require 'etaf-doc-catalog-containers)
(require 'etaf-doc-catalog-widgets)
(require 'etaf-doc-catalog)

(provide 'etaf-doc)
;;; etaf-doc.el ends here
