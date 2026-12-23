# ETAF — Emacs Text Application Framework (Core)

[中文说明](README.zh-CN.md) · [Documentation](https://etaf.top) · [Monorepo](https://github.com/emacs-taf/emacs-taf) · [Package Archive](https://etaf.top/packages/) · [Sponsor](https://etaf.top/sponsor/)

<!-- BEGIN:GENERATED:core-overview-en -->
> **Read-only core projection.** This repository aggregates all 19 published ETAF core framework packages, universal extensions, the official installer and the bilingual reference manual from [`core/`](https://github.com/emacs-taf/emacs-taf/tree/main/core) in the **[Emacs TAF Monorepo](https://github.com/emacs-taf/emacs-taf)**.
>
> Please submit all pull requests to **[emacs-taf/emacs-taf](https://github.com/emacs-taf/emacs-taf/pulls)**.
<!-- END:GENERATED:core-overview-en -->

## Install (Recommended)

Install any ETAF framework package, extension, application or game from the official `package.el` archive (Emacs 29.1+):

```elisp
;;; -*- lexical-binding: t; -*-
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(call-interactively #'etaf-install)
```

Or add the subdirectories under `packages/` of this checkout directly to `load-path`:

```elisp
(dolist (dir '("ecss" "ekp" "ebox" "etaf" "etaf-ui" "etaf-ext"))
  (add-to-list 'load-path (expand-file-name (concat "packages/" dir) "/path/to/etaf")))
(require 'etaf)
```

## Packages in this Repository

<!-- BEGIN:GENERATED:core-packages-en -->
### Core Framework

| Package | Role |
| --- | --- |
| [`ecss`](packages/ecss) | CSS cascade engine: selectors, specificity, custom properties and computed styles |
| [`etaf-text-metrics`](packages/etaf-text-metrics) | Shared Ring 0 text metrics: pixel width measurement, CJK/kinsoku predicates, grapheme clusters, usable window width and display-change watchers |
| [`ekp`](packages/ekp) | Knuth–Plass paragraph line breaking, with optional prebuilt C module |
| [`ebox`](packages/ebox) | Box/Flex/Grid layout, rendering and incremental buffer publication |
| [`etaf`](packages/etaf) | Declarative components, reactive state, hosts and application lifecycle |
| [`etaf-anim`](packages/etaf-anim) | Reactive transitions, springs, timelines and OKLab color mixing |
| [`etaf-data`](packages/etaf-data) | Reactive data controllers, async adapters, stores, process and list caches |
| [`etaf-db`](packages/etaf-db) | Data storage backends for ETAF applications (SQLite) |
| [`etaf-ui`](packages/etaf-ui) | Reusable UI components: buttons, forms, panels, tables, navigation and window shells |
| [`etaf-shell`](packages/etaf-shell) | Application shell, pane navigation, palette, quick-jump, help and live activities |
| [`etaf-posframe`](packages/etaf-posframe) | Floating child-frame panels for any ETAF View |
| [`etaf-media`](packages/etaf-media) | Native video playback engine (`etaf-video`, libmpv GPU overlay, ffmpeg, audio sidecar) |
| [`etaf-doc`](packages/etaf-doc) | Shared document infrastructure (Markdown, QuickJS Mermaid/MathJax, LRU/QR cache, workspace assets, node protocol, editorial widgets) |
| [`etaf-gpu`](packages/etaf-gpu) | GPU vector renderer backend and shared inline `egfx` host helpers |
| [`etaf-ext`](packages/etaf-ext) | Universal extension engine, lifecycle manager and host hooks |
| [`etaf-gamekit`](packages/etaf-gamekit) | Game definitions, independent instances and Godot / OpenSpiel bridges |
| [`etaf-install`](packages/etaf-install) | Official `package.el` installer, capability doctor, native module manager and package manager |

### Universal Extensions

| Extension | Description |
| --- | --- |
| [`etaf-highlight`](packages/etaf-highlight) | Persistent text highlighting and anchored notes across ETAF views |
| [`etaf-export`](packages/etaf-export) | Zero-browser vector SVG and PDF export for rendered ETAF pages |
<!-- END:GENERATED:core-packages-en -->

## Contributing

All development, tests and CI run in the **[Emacs TAF Monorepo](https://github.com/emacs-taf/emacs-taf)**. See the organization [CONTRIBUTING.md](https://github.com/emacs-taf/.github/blob/main/CONTRIBUTING.md) before opening pull requests.

## License

GNU General Public License v3.0 or later ([LICENSE](LICENSE)).
