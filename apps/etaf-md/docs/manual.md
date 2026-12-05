# ETAF Markdown Preview manual

This manual covers the workflows a reader performs. The root entry's Commentary owns the supported API inventory; this document links to it instead of repeating signatures.

## Keys

Run `M-x etaf-md-open` from any Markdown buffer to read it full-width in the current window (with `C-u`, or from another buffer, it prompts for a file). Run `M-x etaf-md-preview` in a Markdown source buffer to toggle a side-by-side live preview on the right. Only these two entry commands are globally autoloaded in `M-x`; all actions below are interactive commands scoped to preview buffers via `completion-predicate` and bound directly to keys inside the preview buffer.

| Key | Command | Action |
| --- | --- | --- |
| `n` / `p` | `etaf-md-next-heading` / `etaf-md-previous-heading` | Move to the next / previous heading of the document (pushes mark) |
| `j` | `etaf-md-goto-heading` | Choose a heading from a completion list (pushes mark) |
| `T` | `etaf-md-toggle-toc` | Toggle the independent `*ETAF Outline*` side window (`etaf-md-toc-side`, default `left`, width `etaf-md-toc-width`) |
| `e` / `o` | `etaf-md-goto-source` | Jump from preview point back to the matching line in the source buffer |
| `v` | `etaf-md-toggle-split` | Toggle side-by-side source + live preview split from the preview |
| `f` | `etaf-md-follow-scroll` | Toggle proportional scroll-follow with the source window |
| `RET`, mouse-1 | *(in-buffer host action)* | Activate link; open image/animation in the floating viewer; click video to toggle inline playback or press `RET`/`f` to expand in the floating viewer |
| `SPC` *(on media card)* | *(card-scoped action)* | Toggle inline playback on an animated GIF/WebP, video or audio card (`SPC` elsewhere keeps scrolling) |
| `g` / `r` | `etaf-md-reload` | Re-read the file and repaint |
| `t` | `etaf-md-cycle-theme` | Cycle the palette (dark, light, sepia, auto) |
| `[` / `]` | `etaf-md-narrower` / `etaf-md-wider` | Narrow / widen the maximum reading measure by four columns |
| `K` / `S` | `etaf-md-preview-link` / `etaf-md-toggle-spoilers` | Preview link or symbol at point / reveal or hide all spoilers |
| `?` | *(ETAF help)* | Search the current key bindings in an in-buffer help modal |
| `q` | `etaf-md-close` | Close the preview (restores originating buffer, or closes live split) |
| `↑` / `↓` | *(viewport scroll)* | Scroll the reading viewport line by line (1 line per keypress) |
| `C-s`, `C-v`, `M-v`, wheel | *(native Emacs)* | Native isearch and scrolling |

Defaults use single keys only so user prefix bindings (`C-c`, `C-t`, `C-x`, etc.) are never shadowed. Preview keys live in `etaf-md-keys` (each entry is `(KEY COMMAND LABEL)`), rather than a major-mode keymap; customize it with `M-x customize-variable RET etaf-md-keys` or in Elisp (takes effect on newly opened previews), or invoke any command above via `M-x` / `M-X` inside the preview buffer:

```elisp
(with-eval-after-load 'etaf-md
  ;; Rebind `e' to `C-c e' and remove `o':
  (setq etaf-md-keys
        (cons '("C-c e" etaf-md-goto-source "Jump to source")
              (assoc-delete-all "o"
                                (assoc-delete-all "e" (copy-sequence etaf-md-keys))))))

;; Set to nil to disable all default single-key bindings:
;; (setq etaf-md-keys nil)
```

The buffer is an ordinary Emacs buffer, so isearch, `occur`, window splitting, `C-x C-s`-style buffer handling and `imenu` all keep working. `M-x imenu` lists the document outline. Help stays in the preview window and follows its theme. `/` searches; Escape first leaves search editing, then closes help. Clicking outside the panel also closes it and restores the reading focus.

## Supported Markdown

The parser covers CommonMark blocks and inlines plus the GitHub extensions a preview needs:

- Headings: ATX (`#` … `######`) and Setext (`===`, `---`), with stable anchors used by tables of contents and `#fragment` links.
- Paragraphs with emphasis, strong emphasis, strikethrough, inline code, links (inline, reference and shortcut), autolinks and raw inline HTML (rendered literally).
- Fenced code blocks with an info string (shown as a language tag) and indented code blocks; long lines wrap so no code is hidden.
- Blockquotes, nested ordered and unordered lists, and task list items (`- [x]`, `- [ ]`).
- Pipe tables with left, center and right alignment, drawn as a full grid with an outer frame, row and column separators and a header rule.
- GitHub alerts (`> [!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, `[!CAUTION]`) rendered as titled callout blocks.
- Thematic breaks, character references, backslash escapes and hard line breaks.
- Footnotes: `[^label]` references render numbered and definitions collect at the end of the document; activating a reference jumps to its definition (pushing mark), and activating the definition's `↩` back-link returns to the reference.
- YAML front matter is removed from the body; its `title` becomes the document title and its author, date, version, license and status keys render in a title area at the top of the document.

Emoji short codes such as `:smile:` are drawn as their character.

Beside markdown, a document may write containers: `:::name {attrs}` around a block of markdown, and `@tab` markers inside a container that owns them.  A container is a documentation shape — a callout, a card, a set of tabs, a timeline, a file tree, a table with highlighted rows — and the vocabulary, its attributes and how to add your own are in [the extension syntax](extensions.md).

`etaf-md-create` selects the dialect with its `:flavor` argument: `etaf` (the default) enables GFM plus ETAF extensions and front matter, `gfm` enables GitHub extensions and front matter, `commonmark` parses the core specification only, and a feature plist such as `(:tables t :task-lists nil)` toggles individual extensions.

Image syntax (`![](...)`) and HTML `<img>` / `<video>` / `<audio>` tags (including nested `<source src="...">` plus `poster`, `width`, `height`, `loop`, `muted`, `controls`) render through `etaf-media-card` with hover-revealed SVG icon controls inside a constant 1-row dock. Relative paths resolve against the document's directory (`file://` URIs also resolve as local files):

- **Images and GIF / animated WebP**: clicking the surface or pressing `RET` opens the centered dark-theater `etaf-posframe` floating viewer (`etaf-media-viewer`, with `+`/`-`/`0`/`1` image zoom and mixed-media `←`/`→` gallery navigation; falls back to an in-buffer overlay on TTY or the OS opener when `etaf-md-media-lightbox` is disabled). Animations autoplay inline on graphical frames when visible (pausing when scrolled away or covered; configurable via `etaf-media-autoplay-animations`), toggle inline playback via `SPC` or the hover pause icon, and offer `,` / `.` frame stepping and `s` speed cycling in the viewer.
- **Local and remote HTTP(S) videos**: idle posters display a centered frosted Play badge and duration pill (automatically extracting a cached first-frame JPEG for local videos when `:poster` is omitted). Clicking the video surface or pressing `SPC` toggles inline playback with a live scrubbable transport bar (collapsing to a hairline progress track while unhovered); clicking the expand icon or pressing `RET`/`f` opens the floating `etaf-posframe` viewer carrying the current playback timestamp seamlessly. Only one inline video decodes at a time.
- **Audio (`<audio>` or `.mp3`/`.wav`/`.ogg`/`.flac`/`.m4a`)**: renders a compact inline pill player with live `ffplay` playback, scrubbable timeline, live clock and mute toggle, and expands in the floating viewer via `RET` or the expand icon.
- **Terminal image display (`emacs -nw`)**: on 24-bit terminals implementing Kitty Graphics Protocol Unicode placeholders (Kitty 0.28+, Ghostty, Ghostel, iTerm2 3.6+, including inside `tmux`), local PNGs transfer directly, SVGs (including Mermaid diagrams and MathJax formulas) rasterize via `rsvg-convert` or ImageMagick, and other raster images (JPEG/WebP/GIF frame 0) convert via `ffmpeg`, ImageMagick, or macOS `sips` (controlled by `ebox-image-kitty-protocol`, default `auto`). Other terminals fall back to `chafa` or `ffmpeg` truecolor half-block (`▀`) grids.
- **Remote media**: HTTP(S) images and animations (and `<video poster="https://...">`) fetch asynchronously into the bounded disk cache (`etaf-md-remote-images`, `etaf-md-cache-max-bytes`; 5 MiB cap for static images, 16 MiB cap for GIF/WebP). Remote HTTP(S) videos stream directly via `etaf-media` without filling the image cache. Without ffmpeg on `exec-path`, video cards keep their poster/link fallback and `RET` opens them externally. A missing or unreadable file renders a placeholder card, never an error.

## Theming and layout

`etaf-md-theme` chooses the document's colors. The default `auto` derives them from the active frame's own faces: the page keeps the Emacs theme's background, muted text follows `shadow`, headings `outline-1`, links `link`, callouts `success`/`warning`/`error`, and panel surfaces (code blocks, table headers and stripes, rules) are small blends of the frame's background toward its foreground. The preview therefore matches whatever Emacs theme is active without painting a page background of its own. The fixed `dark`, `light` and `sepia` palettes remain available when a self-contained page is wanted: selecting one paints its page background. `t` cycles `dark`, `light`, `sepia` and `auto`, `etaf-md-set-theme` pins one, and the resulting colors are published as `:ui-*` theme tokens, so shared ETAF UI components used inside the preview follow them.

The reading measure is capped and centered in the window. The session stores a maximum; the column stretches to the window and never exceeds it, so a narrow window fills the available columns. The column keeps a two-cell gutter on each side outside the measure, so the text never starts or ends on the window edge and a table's border stays off the column where the renderer extends the last cell's paint across the window's sub-cell remainder. `[` and `]` adjust the maximum manually in both directions, and the result is clamped between `etaf-md-width-min` and `etaf-md-width-max`. A window resize reflows through the renderer's viewport update rather than rebuilding the document, and because the preview publishes into one buffer, resizing never restarts the session.

The narrowest useful window is the minimum measure plus the two gutters, about 44 columns. Below that a block that cannot shrink to the measure, such as a table whose columns must keep their words whole, is clipped at the measure instead of painting over the gutter; text still wraps and the page keeps its layout.

## Following the source

An opened preview follows its source buffer (matching canonical paths and symlinks alike): edits coalesce onto a 16 ms frame tick and yield while keyboard input is pending (up to 60 ms), so fast typing bursts never stall Emacs. Each top-level block owns a stable slot and per-block reactive cell, blank lines fold into `:margin-bottom`, and incremental splice-parsing repaints only the edited slice — even when editing block 0, inserting blank lines, splitting paragraphs or typing a newly opened unclosed code fence (which settles to exact CommonMark when closed or saved). Unchanged blocks keep their Component instance, interactive container state (`:::tabs`, `:::details`), video handles and reading position.

`M-x etaf-md-open` renders the current Markdown file in the current window without splitting so wide tables, columns and diffs use the full measure; `q` restores the previous buffer in place. When editing side by side, run `M-x etaf-md-preview` in the source buffer (or press `v` inside a preview) to toggle a non-destructive right split with proportional scroll-follow aligned to the current source line while keeping point in the source; running `M-x etaf-md-preview` again or pressing `q` removes only the split window it created. `f` toggles scroll-follow (covering both keyboard motion and mouse/trackpad wheel scrolling), and `e` / `o` (`etaf-md-goto-source`) jumps from preview point back to the matching source line.

## Customization

Seventeen options cover keybindings, personalization, media heights, side-window TOC placement, workspace trust gates and caching; every other appearance decision follows the document and the frame.

| Option | Default | Effect |
| --- | --- | --- |
| `etaf-md-keys` | single-key alist | Preview buffer key bindings as `(KEY COMMAND LABEL)` entries; set to `nil` to disable default single-key bindings. |
| `etaf-md-theme` | `auto` | Initial palette; `auto` derives the colors from the Emacs theme's faces and paints no page background. |
| `etaf-md-flavor` | `nil` (`etaf`) | Default Markdown dialect when `etaf-md-create` gets no `:flavor` (`etaf`, `gfm`, `commonmark` or a feature plist). |
| `etaf-md-width-min` | `40` | Narrowest reading measure, in character cells. |
| `etaf-md-width-max` | `96` | Widest reading measure; a wider window keeps it and centers the column. |
| `etaf-md-toc-side` | `left` | Side of the frame where the independent `*ETAF Outline*` side window opens (`left` or `right`). |
| `etaf-md-toc-width` | `28` | Width of the independent `*ETAF Outline*` side window in character cells (clamped `18..52`). |
| `etaf-md-typeset` | `t` | Draw `mermaid` diagrams and `$$` display formulas as SVGs via the prebuilt QuickJS native module (`M-x etaf-install-native`, inspired by [LuciusChen/pele.el](https://github.com/LuciusChen/pele.el)). |
| `etaf-md-node-directory` | `~/.emacs.d/etaf-md/nodes` | Directory whose `.el` files define custom `:::` node types. |
| `etaf-md-allow-local-read` | `t` | Allow read-only workspace living-doc widgets (`include`, `code-ref`, `project-tree`, `git-log`, `git-diff`) to read inside the workspace root. |
| `etaf-md-allow-actions` | `ask` | Control executable `run` Runbook blocks: `ask` prompts before running, `t` runs directly, `nil` disables execution. |
| `etaf-md-interactive-checkbox` | `t` | Clicking or pressing `RET` on a GFM task checkbox writes `[ ]` / `[x]` back to the source file. |
| `etaf-md-media-lightbox` | `auto` | Open images, animations, videos and audio in the floating `etaf-media-viewer` (`auto` on graphical frames, `t` always, `nil` external opener). |
| `etaf-md-media-max-rows` | `34` | Maximum character-row height for standalone media cards. |
| `etaf-md-table-image-max-rows` | `16` | Maximum character-row height for images inside Markdown table cells. |
| `etaf-md-remote-images` | `t` | When non-nil, download and cache remote HTTP(S) images asynchronously in mounted previews; never runs during headless creation. |
| `etaf-md-cache-max-bytes` | 100 MiB | Soft disk size ceiling for cached diagrams, QR codes and remote images (evicted lazily in LRU order). |

## Scripting and headless use

`etaf-md-create` builds a session from a file or from text without any buffer; `etaf-md-view` returns the mountable view; `etaf-md-state` reports a detached snapshot. A session created from text is a complete headless preview, which is what the acceptance tests use:

```elisp
(let* ((session (etaf-md-create :text "# Notes\n\n**bold** body.\n"))
       (buffer (etaf-md-open session)))
  (etaf-md-locate session 0)
  (etaf-md-set-theme session 'sepia)
  (etaf-md-refresh session)
  (with-current-buffer buffer (etaf-md-close)))
```

`etaf-md-open` accepts a file path or a session, so callers can render a document they built themselves. `etaf-md-locate` moves point to an outline index; `etaf-md-outline` returns the outline itself.

### Intercepting links and media

Applications embedding a markdown view can supply `:on-link` and `:on-media` to `etaf-md-create` to take over link or media activation. Both callbacks follow the same convention: returning a non-nil value marks the activation handled, while returning `nil` falls back to the built-in behavior (in-document anchor jump, floating viewer, inline playback, or external opening). `:on-link` receives `(URL)`; `:on-media` receives `(KIND PATH)`, where `KIND` is the symbol `image`, `animation`, `video` or `audio` and `PATH` is the resolved local file path or remote URL:

```elisp
(let* ((session
        (etaf-md-create
         :text "Read [guide](https://example.com/guide) or ![shot](shot.png).\n"
         :on-link (lambda (url)
                    (when (string-prefix-p "https://example.com/" url)
                      (message "Handled in app: %s" url)
                      t))
         :on-media (lambda (kind path)
                     (when (eq kind 'image)
                       (message "Open image viewer for %s" path)
                       t))))
       (buffer (etaf-md-open session)))
  (with-current-buffer buffer (etaf-md-close)))
```

`scripts/etaf-md-gui-probe.el` drives a live frame for GUI verification: it opens a document at a given frame size, reports one-line state, sends real keys and checks layout invariants (no over-wide line, an interactive link, an outline).

## Performance testing and diagnostics

- **Live ETAF operation timings**: enable `M-x etaf-performance-mode` inside a preview buffer, perform the actions you want to measure (scroll, edit, refit, theme switch), then run `M-x etaf-performance-show` (`c` copies the structured report, `w` exports `.eld`).
- **Emacs CPU profiling (scrolling & GIFs)**: run `M-x profiler-start RET cpu RET`, scroll across the document for a few seconds, then run `M-x profiler-report` and `M-x profiler-stop`.
- **Inspecting media & GPU backends**: run `M-x etaf-install-doctor` to check whether `egfx` / `libmpv` native GPU playback is active; `(etaf-animated-image-state HANDLE)` reports the active `:backend` (`gpu`, `stream`, `disk-cache`, `image`, or `tty`). To mount animated GIF/WebP cards paused by default (playing on demand via `SPC`), set `(setq etaf-media-autoplay-animations nil)`.
- **Reproducible source-checkout benchmarks**: run `make benchmark` for the large-document baseline, or `python3 scripts/performance.py run --mode batch|gui --scenario-file apps/etaf-md/benchmarks/performance-scenarios.el --diagnose` to run all registered scenarios (including `md-preview.scroll.animated-gif`).

## Troubleshooting

- **A heading jump lands on the wrong occurrence.** Heading navigation finds the rendered heading text at the start of a buffer line, in outline order. Two headings with identical text are matched in order; an unusual document whose paragraph starts with the same text at line start may be matched first.
- **An image shows dots or a colored block grid in terminal Emacs.** Either the terminal does not support 24-bit Kitty Unicode placeholders (supported in Kitty 0.28+, Ghostty, Ghostel and iTerm2 3.6+), `ebox-image-kitty-protocol` is `nil`, or a converter (`ffmpeg` for JPEG/WebP/GIF, `rsvg-convert` or ImageMagick for SVG/Mermaid/MathJax) is missing from `exec-path`, so Ebox fell back to its half-block converters (`chafa` / `ffmpeg`).
- **A video opens in the system player instead of playing inline.** ffmpeg is not available on `exec-path`, so the card keeps its poster fallback.
- **`SPC` on a finished video restarts it from the beginning.** A completed video has no paused state left to resume, so the next `SPC` replays it; pass `loop` on `<video>` to loop continuously.
- **Theme changes do not repaint shared components.** The preview publishes its palette for its own subtree only; a surrounding application keeps its own theme context.
- **Mermaid diagrams or display formulas stay as source text.** Run `M-x etaf-install-doctor` (or evaluate `(etaf-md-doctor)`) to check whether `typeset-native` is available. Run `M-x etaf-install-native` (select `etaf-doc`, or press `n` in `M-x etaf-install-manage`) to download the checksum-verified prebuilt QuickJS renderer into `~/.cache/emacs-taf/native/` with no local compiler, browser, or Node.js required (inspired by [LuciusChen/pele.el](https://github.com/LuciusChen/pele.el)). From a monorepo source checkout, `make -C core/packages/etaf-doc native-build` builds it locally.
