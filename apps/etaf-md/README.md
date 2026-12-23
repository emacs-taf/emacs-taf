# ETAF Markdown Preview

[中文](README.zh-CN.md)

ETAF Markdown Preview renders a local Markdown document as a modern reading view inside Emacs. Built on [ETAF](https://github.com/emacs-taf/etaf) components and the [Ebox](https://github.com/emacs-taf/etaf/tree/main/packages/ebox) renderer, it combines a centered reading measure, typographic heading scale, syntax-highlighted code blocks with line markers and copy actions, full-grid pipe tables, GitHub alerts, footnotes, local image/video playback, native zero-browser Mermaid diagrams and MathJax display formulas, documentation containers, and Emacs living-document widgets — all inside one ordinary Emacs buffer so native scrolling, isearch and window splitting keep working.

Wide single-window reading view (`M-x etaf-md-open`) with headings, callouts, full-grid tables, highlighted code blocks, and crisp native Mermaid & MathJax SVGs:

![Wide reading view](https://etaf.top/media/etaf-md/etaf-md-preview-wide.webp)

Side-by-side live editing (`M-x etaf-md-preview` or `v`) with O(Δ) block-level repainting, proportional scroll-follow and jump-to-source:

![Side-by-side live preview](https://etaf.top/media/etaf-md/etaf-md-live-split.webp)

Documentation containers (`:::name {attrs}`) and Emacs-native living-document widgets (`stats`, `timeline`, `tabs`, `diff`, `code-ref`, `symbol`, `git-log`):

![Containers and living-document widgets](https://etaf.top/media/etaf-md/etaf-md-widgets.webp)

Light, dark, sepia and face-derived `auto` palettes (`t` to cycle), keeping every table, container, Mermaid diagram and formula crisp across themes:

![Light theme reading view](https://etaf.top/media/etaf-md/etaf-md-light.webp)

## Capabilities

- **Full Markdown + GFM + ETAF extensions**: CommonMark blocks and inlines, pipe tables with full grid borders and alignment, interactive task checkboxes (`- [x]` writing back to source), numbered footnotes with jump & `↩` back-link, YAML front matter, GitHub / Obsidian collapsible alerts (`> [!NOTE]`), `==highlights==`, `!!spoilers!!`, `[+annotations]`, `*[ABBR]:` cards, `[[wiki-links]]`, `:kbd[...]`, `:badge[...]`, `:color[...]`, `:sym[...]` and selectable dialects (`etaf`, `gfm`, `commonmark`, or feature plists).
- **Rich fenced code blocks**: `title=`, `:line-numbers[=N]`, `:collapsed-lines[=N]`, `{1,4-7}`, `/word/` and `[!code highlight|focus|++|--|warning|error|word:...]` markers, `:whitespace`, `:indent-guides` and one-click copy.
- **Native zero-browser Mermaid & MathJax**: with the optional prebuilt QuickJS dynamic module (`M-x etaf-install-native`, architecture inspired by [LuciusChen/pele.el](https://github.com/LuciusChen/pele.el)), `mermaid` fences render via vendored [Obsidian Pele](https://github.com/obsidianmd/pele) with native CoreText / Pango label measurement and `$$` display formulas render via vendored [MathJax](https://github.com/mathjax/MathJax-src) TeX-to-SVG inside a sandboxed background thread — zero Chromium, zero Node.js, zero local compiler required, crisp standalone SVGs cached on disk, and stale-while-revalidate during live edits.
- **Extensible `:::` documentation containers & living docs**: over 35 built-in containers (`card`, `columns`, `box`, `steps`, `timeline`, `stats`, `field`, `file-tree`, `chat`, `tabs`, `code-tabs`, `accordion`, `details`, `table`, `window`, `panel`, `tab-panel`, `form`, `chart`, `progress`, `keymap`, `breadcrumb`, `diff`, `pros-cons`, `demo`, `qrcode`, `code-tree`, `npm-to`, `image-card`, `link-card`) plus sandboxed workspace living-document widgets (`include`, `code-ref`, `symbol`, `project-tree`, `git-log`, `git-diff`) and trust-gated Runbook `run` blocks. Add custom node types with `etaf-md-define-node`; see [the extension syntax](docs/extensions.md).
- **Incremental live editing & minimal command surface**: global `M-x` exposes strictly two commands — `M-x etaf-md-open` (full-width single-window reader, `q` restores the source buffer) and `M-x etaf-md-preview` (non-destructive right-split live preview with proportional scroll-follow). Edits coalesce onto a 16 ms frame tick and splice-repaint only the changed block slice while preserving every other block's interactive state.
- **Modern media player, terminal image rendering, floating viewer & navigation**: local images and async-cached remote HTTP(S) images (`etaf-md-remote-images`), native pixel image display in 24-bit terminals via the Kitty Graphics Protocol (Kitty 0.28+, Ghostty, Ghostel, iTerm2 3.6+, with automatic fallback to truecolor half-blocks), hover-revealed SVG icon controls, centered dark-theater `etaf-posframe` floating media viewer (supporting `+`/`-`/`0`/`1` image zoom, mixed-media galleries, inline GIF/WebP/video/audio playback with live timestamp handoff to the popup viewer, and `etaf-media-autoplay-animations` to control default GIF playback), independent configurable TOC side window (`T`, `*ETAF Outline*`, configurable via `etaf-md-toc-side` defaulting to `left` and `etaf-md-toc-width`), outline jumps (`n`/`p`, `j`), reverse jump to source (`e`/`o`), floating link/symbol peek dialog (`K`), spoiler toggle (`S`), theme cycle (`t`), measure bounds (`[`/`]`) and in-buffer searchable help (`?`). Every preview action is also a preview-scoped `M-x` command; see [Usage](#usage) for customizing keys.

## Prerequisites

| Requirement | Why | Check |
| --- | --- | --- |
| Emacs 29.1 or newer | the ETAF runtime and Ebox | `emacs --version` |
| ETAF (`>= 0.3.21`), ETAF Media (`>= 0.1.2`), ETAF UI (`>= 0.3.18`), ETAF Doc (`>= 0.1.1`), Ebox and ECSS | rendering, media cards, document typeset and the component catalog | installed automatically via `etaf-install` |
| Prebuilt native module (optional, recommended) | fast zero-browser Mermaid and math SVGs without a local compiler (downloaded & SHA-256 verified into `~/.cache/emacs-taf/native/` via `M-x etaf-install-native`) | `M-x etaf-install-doctor` |
| ffmpeg (optional) | inline video playback and terminal raster image conversion (JPEG/WebP/GIF → PNG or half-block fallback) | `ffmpeg -version` |
| rsvg-convert / ImageMagick (optional) | rasterizes SVG images, Mermaid diagrams and MathJax formulas to PNG in Kitty-compatible terminals | `rsvg-convert --version` |
| chafa (optional) | truecolor half-block fallback on terminals without Kitty graphics support | `chafa --version` |
| qrencode (optional) | renders `qrcode` blocks | `qrencode -V` |
| git (optional) | powers `git-log` and `git-diff` living-doc blocks | `git --version` |

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:etaf-md -->
### From the ETAF package archive (recommended)

```elisp
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(etaf-install-ensure '(etaf-md))
```

Or run `M-x etaf-install` and select `etaf-md` interactively.

### From a source checkout

All core framework packages live in [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf):

```sh
git clone https://github.com/emacs-taf/etaf.git
git clone https://github.com/emacs-taf/etaf-md.git
```

```elisp
(dolist (pkg '("ecss" "etaf-text-metrics" "ebox" "etaf" "etaf-anim" "etaf-data" "etaf-ui" "etaf-shell" "etaf-media" "etaf-doc"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-md")
(require 'etaf-md)
```
<!-- END:GENERATED:pkg-install-en:etaf-md -->

Installing `etaf-md` via `etaf-install` also downloads the checksum-verified prebuilt QuickJS Mermaid & MathJax native module for your platform into `~/.cache/emacs-taf/native/` (preserved across package upgrades, with no C compiler, Node.js or `make` required), and activates it immediately before opening `etaf-md`.

If you installed offline or directly via `package-install`, run `M-x etaf-install-native` and select `etaf-doc` (or press `n` on `etaf-doc` in `M-x etaf-install-manage`) anytime to fetch or refresh the prebuilt binary. Run `M-x etaf-install-doctor` (or evaluate `(etaf-md-doctor)`) to inspect whether `typeset-native`, `ffmpeg`, `qrencode` and `git` are active. From a monorepo source checkout, optionally run `make -C core/packages/etaf-doc native-build` to compile the shared QuickJS module locally.

## Usage

Inside any Markdown buffer, run `M-x etaf-md-open` to read it full-width in the current window without prompting or splitting (`C-u M-x etaf-md-open` or running from another buffer prompts for a file; `q` restores the originating buffer in place). While authoring, run `M-x etaf-md-preview` in the source buffer to toggle a side-by-side right split with scroll-follow, or press `v` inside a preview to toggle the split on the fly.

```
M-x etaf-md-open         # read current .md file (or pick a file) in current window
M-x etaf-md-preview      # toggle side-by-side live preview beside source buffer
```

Open any local `.md` file and run `M-x etaf-md-open` or `M-x etaf-md-preview` right away (in a source checkout, `examples/all-syntax.markdown`, `examples/widgets-showcase.markdown` and `examples/sample.markdown` provide full feature and benchmark pages; ELPA packages intentionally omit `Makefile` and `examples/` to stay compact).

| Key | Command | Action |
| --- | --- | --- |
| `n` / `p` | `etaf-md-next-heading` / `etaf-md-previous-heading` | next / previous heading (pushes mark) |
| `j` | `etaf-md-goto-heading` | jump to heading with completion |
| `c` | `etaf-md-toggle-toc` | toggle the independent TOC side window (`etaf-md-toc-side`, default `left`) |
| `e` / `o` | `etaf-md-goto-source` | jump back to the matching line in the source buffer |
| `v` | `etaf-md-toggle-split` | toggle side-by-side source + live preview split |
| `f` | `etaf-md-follow-scroll` | toggle proportional scroll-follow with the source window |
| `RET` or mouse-1 | *(in-buffer host action)* | activate link, toggle checkbox, open image/diagram in floating viewer, or click video for inline playback (`RET`/`f` expands) |
| `g` | `etaf-md-reload` | re-read and repaint the document |
| `T` | `etaf-md-cycle-theme` | cycle theme (`dark` / `light` / `sepia` / `auto`) |
| `[` / `]` | `etaf-md-narrower` / `etaf-md-wider` | narrow / widen the reading measure |
| `K` / `S` | `etaf-md-preview-link` / `etaf-md-toggle-spoilers` | preview link or symbol at point / reveal or hide all spoilers |
| `?` | *(ETAF help)* | searchable in-buffer help modal |
| `q` | `etaf-md-close` | close the preview (restore previous buffer, or close live split) |
| `C-s`, `C-v`, `M-v`, wheel | *(native Emacs)* | native isearch and scrolling |

### Terminal image display

In terminal Emacs (`emacs -nw`), `etaf-md` automatically probes 24-bit terminals once and renders pixel-accurate images inline using **Kitty Graphics Protocol Unicode placeholders** (`U+10EEEE`, controlled by `ebox-image-kitty-protocol`, default `auto`):

- **Supported terminals**: Kitty 0.28+, Ghostty, Ghostel, and iTerm2 3.6+ (including inside `tmux` via DCS passthrough). Because placeholders live inside regular Emacs buffer cells, native scrolling, clipping, tables, containers and modal overlays keep working without cursor hacks.
- **Supported formats**:
  - **Local PNG**: zero-copy file transfer (`t=f`) on local terminals (chunked transfer over SSH).
  - **SVG (including Mermaid diagrams & MathJax formulas)**: rasterized to PNG via `rsvg-convert` (preferred) or ImageMagick (`magick` / `convert`).
  - **JPEG, WebP, GIF (first frame), TIFF, BMP**: converted to PNG via `ffmpeg` (preferred), ImageMagick (`magick` / `convert`), or macOS `sips`.
- **Fallback**: terminals without Kitty Unicode placeholder support (or when `(setq ebox-image-kitty-protocol nil)`) automatically fall back to `chafa` or `ffmpeg` truecolor half-block (`▀`) rendering, or a clean placeholder box when no converter is installed.

### Customizing keys

Preview bindings are defined in the customizable variable `etaf-md-keys` rather than a traditional major-mode keymap (defaults use single keys only so user prefix maps such as `C-c` / `C-t` / `C-x` are never shadowed, and every command above is also callable via `M-x` / `M-X` inside a preview buffer). Each entry has the form `(KEY COMMAND LABEL)`.

Run `M-x customize-variable RET etaf-md-keys`, or edit `etaf-md-keys` in your init file (changes apply to newly opened previews):

```elisp
(with-eval-after-load 'etaf-md
  ;; Rebind `e' to `C-c e' and unbind `o':
  (setq etaf-md-keys
        (cons '("C-c e" etaf-md-goto-source "Jump to source")
              (assoc-delete-all "o"
                                (assoc-delete-all "e" (copy-sequence etaf-md-keys))))))

;; Or disable all single-key bindings (useful for Evil / Meow users):
;; (setq etaf-md-keys nil)
```

## Development & Performance Testing

In any installed Emacs session, you can inspect live performance directly:

- `M-x etaf-performance-mode` inside a preview buffer records ETAF render/flush timings; run `M-x etaf-performance-show` to view the breakdown (`c` copies the report, `w` exports `.eld`).
- `M-x profiler-start RET cpu RET` → scroll or interact → `M-x profiler-report` profiles Emacs CPU hotspots (including GIF playback and scrolling).
- `M-x etaf-install-doctor` verifies whether native GPU (`egfx` / `libmpv`) and `typeset-native` modules are active; set `(setq etaf-media-autoplay-animations nil)` to mount GIFs paused by default.

From a source checkout:

```sh
make check                                      # structure, compilation, API bindings, acceptance tests
make benchmark                                  # batch render baseline for a generated large document
python3 ../../scripts/performance.py run --mode batch \
  --scenario-file benchmarks/performance-scenarios.el --diagnose
make -C ../../core/packages/etaf-doc native-build # compile the shared QuickJS native module in etaf-doc
```

## Acknowledgements

The embedded QuickJS + Pele + CoreText/Pango background-thread SVG renderer in `etaf-doc` (`native/`) is directly inspired by [LuciusChen/pele.el](https://github.com/LuciusChen/pele.el), building on unmodified vendored [Obsidian Pele](https://github.com/obsidianmd/pele), Fabrice Bellard's [QuickJS](https://github.com/bellard/quickjs) and [MathJax](https://github.com/mathjax/MathJax-src). See [`etaf-doc/native/vendor/README.md`](https://github.com/emacs-taf/etaf/blob/main/packages/etaf-doc/native/vendor/README.md) for exact upstream versions, SHA-256 digests and retained licenses.

## Documentation

- User manual: [docs/manual.md](docs/manual.md) · [中文手册](docs/manual.zh-CN.md)
- Extension syntax & container catalogue: [docs/extensions.md](docs/extensions.md) · [扩展语法（中文）](docs/extensions.zh-CN.md)
- Architecture & performance envelope: [docs/architecture.md](docs/architecture.md)
- Public API inventory: Commentary of [etaf-md.el](etaf-md.el)
- Version history: [CHANGELOG.md](CHANGELOG.md)
