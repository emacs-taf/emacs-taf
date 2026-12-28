# etaf-doc Architecture

`etaf-doc` is the shared document engine layer for ETAF document applications (`etaf-md`, `etaf-org`, `etaf-web`, `etaf-manual`, `etaf-translate`), depending only on `etaf` and eliminating duplicated infrastructure between Markdown and Org readers.  Optional UI libraries can plug styled renderers into interactive document directives through the MDX-style `etaf-doc-widget-components` registry while built-in headless `etaf` fallbacks work out of the box.

## Module Layers

| Module | Responsibility |
| --- | --- |
| `lisp/etaf-doc-markdown-parse.el` | CommonMark / GFM / ETAF Markdown block and inline parser |
| `lisp/etaf-doc-highlight.el` | Syntax highlighting across major modes and built-in lexers |
| `lisp/etaf-doc-markdown.el` | Markdown AST to ETAF View block/inline renderer |
| `lisp/etaf-doc-svg.el` | Pure XML/DOM SVG sanitizer and safe cache-key validator |
| `lisp/etaf-doc-cache.el` | Bounded LRU disk pruning and async HTTP(S) remote image cache |
| `lisp/etaf-doc-qrcode.el` | Asynchronous `qrencode` PNG generator and cache attachment |
| `lisp/etaf-doc-typeset.el` | Shared QuickJS (`etaf-doc-typeset-native`) worker for Mermaid and MathJax SVGs |
| `lisp/etaf-doc-assets.el` | Workspace confinement, language inference, bounded source slicing, Emacs symbol introspection, directory tree walking, async Git/Jujutsu log and diff |
| `lisp/etaf-doc-protocol.el` | Unified document node schema declarations, attribute type conversion/validation, `:extends`/`:replace`/`:shipped` registration, sorted directory loading |
| `lisp/etaf-doc-registry.el` | Parameterized document node registry, CSS/Lisp selector cascade (`tag`, `.class`, `#id`, `[attr=val]`), validation and introspection |
| `lisp/etaf-doc-catalog.el` | Standard shared container and living-document widget catalog installer (`etaf-doc-install-standard-catalog`) |
| `lisp/etaf-doc-components.el` | MDX-style `:components` widget block registry (`etaf-doc-widget-components`, `etaf-doc-register-widget-component`), icon glyph table and shared headless fallbacks |
| `lisp/etaf-doc-widgets.el` | Shared editorial widgets (`leaf-button`, `pill`, `status-badge`, `notice`, `progress-bars`, `line-chart`, `source-card`) |
