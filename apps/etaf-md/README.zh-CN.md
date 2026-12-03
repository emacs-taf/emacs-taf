# ETAF Markdown 预览器（etaf-md）

[English](README.md)

ETAF Markdown Preview 把本地 Markdown 文档渲染为 Emacs 原生的现代阅读视图。它基于 [ETAF](https://github.com/emacs-taf/etaf) 组件体系与 [Ebox](https://github.com/emacs-taf/etaf/tree/main/packages/ebox) 排版引擎，在普通 Emacs buffer 中提供居中阅读版心、标题层级缩放、带行高亮与复制按钮的代码块、完整网格线的管道表格、GitHub 提示块、脚注、本地图片与视频就地播放、零浏览器原生 Mermaid 图表与 MathJax 数学公式、文档容器以及 Emacs 活文档组件——同时完整保留 Emacs 原生滚动、`isearch` 与自由分窗体验。

单窗全宽阅读视图（`M-x etaf-md-open`），呈现标题层级、提示块、完整网格表格、高亮代码块以及原生渲染的 Mermaid 图表与 MathJax 公式：

![单窗全宽阅读视图](https://etaf.top/media/etaf-md/etaf-md-preview-wide.webp)

双栏实时对照编辑（`M-x etaf-md-preview` 或预览内按 `v`），支持 O(Δ) 块级增量重绘、按比例同步滚动跟随与源码反向定位：

![双栏实时对照预览](https://etaf.top/media/etaf-md/etaf-md-live-split.webp)

丰富的 `:::name {attrs}` 文档容器与 Emacs 原生活文档组件（`stats`、`timeline`、`tabs`、`diff`、`code-ref`、`symbol`、`git-log` 等）：

![容器与活文档组件](https://etaf.top/media/etaf-md/etaf-md-widgets.webp)

支持 `dark`、`light`、`sepia` 三套独立配色及跟随 Emacs 主题的 `auto` 模式（按 `t` 轮换），表格、容器、图表与公式在各套配色下均清晰可读：

![亮色主题阅读视图](https://etaf.top/media/etaf-md/etaf-md-light.webp)

## 核心能力

- **完整 Markdown + GFM + ETAF 扩展语法**：覆盖 CommonMark 块与行内语法、带完整行列网格线与对齐的管道表格、可交互回写源文件的任务复选框（`- [x]`）、带跳转与 `↩` 回跳的编号脚注、YAML front matter、GitHub / Obsidian 可折叠提示块（`> [!NOTE]`）、`==高亮==`、`!!遮罩!!`、`[+批注]`、`*[ABBR]:` 术语卡片、`[[双向链接]]`、`:kbd[...]`、`:badge[...]`、`:color[...]`、`:sym[...]`，并支持通过 `:flavor` 选择 `etaf`、`gfm`、`commonmark` 或细粒度特性列表。
- **增强代码块**：支持 `title=`、`:line-numbers[=N]`、`:collapsed-lines[=N]`、`{1,4-7}`、`/word/` 与 `[!code highlight|focus|++|--|warning|error|word:...]` 行标记、`:whitespace`、`:indent-guides` 以及一键复制。
- **零浏览器原生 Mermaid 与 MathJax 渲染**：通过 `M-x etaf-install-native` 一键下载校验预编译 QuickJS 原生动态模块（架构借鉴 [LuciusChen/pele.el](https://github.com/LuciusChen/pele.el)，全程无需本机编译器）后，`mermaid` 代码块经由内嵌 [Obsidian Pele](https://github.com/obsidianmd/pele) + CoreText / Pango 原生文本测量直接渲染为清晰矢量 SVG，`$$` 块级公式经由内嵌 [MathJax](https://github.com/mathjax/MathJax-src) TeX-to-SVG 在独立后台线程中渲染——无需 Chromium、无需 Node.js、零子进程开销，结果落盘缓存；实时编辑期间保留上一帧有效图片不闪烁。
- **可扩展 `:::` 文档容器与活文档工作台**：内置 35+ 种文档构件（`card`、`columns`、`box`、`steps`、`timeline`、`stats`、`field`、`file-tree`、`chat`、`tabs`、`code-tabs`、`accordion`、`details`、`table`、`window`、`panel`、`tab-panel`、`form`、`chart`、`progress`、`keymap`、`breadcrumb`、`diff`、`pros-cons`、`demo`、`qrcode`、`code-tree`、`npm-to`、`image-card`、`link-card`），以及受工作区沙箱保护的 Emacs 活文档组件（`include`、`code-ref`、`symbol`、`project-tree`、`git-log`、`git-diff`）和受信任门禁控制的 `run` 运行块。支持用 `etaf-md-define-node` 自定义节点类型，详见[扩展语法](docs/extensions.zh-CN.md)。
- **增量实时编辑与极简全局命令面**：全局 `M-x` 仅暴露两个入口命令——`M-x etaf-md-open`（单窗全宽阅读，按 `q` 原地切回源码）与 `M-x etaf-md-preview`（源码右侧非破坏性实时对照分屏，自带滚动跟随）。编辑改动按 16 ms 帧节拍合并，仅对受影响的块切片增量解析与重绘，其余块的组件实例与交互状态完好保留。
- **现代媒体播放器、悬浮大窗与大纲导航**：本地图片与异步缓存的远程 HTTP(S) 图片（`etaf-md-remote-images`）、悬停显隐 SVG 图标控制条、点击或按 `RET` 在居中深色 `etaf-posframe` 悬浮查看器放大看图与播视频（支持图片缩放 `+`/`-`/`0`/`1`、GIF/WebP 动图与本地/远程视频页内就地播放及进度接力、`<audio>` 音频条）、独立目录侧窗（`T`，`*ETAF Outline*`，默认位于左侧，可通过 `etaf-md-toc-side` 与 `etaf-md-toc-width` 配置，独立行高滚动零抖动）、标题跳转（`n`/`p`、`j`）、跳回源码（`e`/`o`）、居中浮层链接与符号速览（`K`）、全局遮罩显隐（`S`）、配色轮换（`t`）、版心宽度调节（`[`/`]`）与页内可搜索帮助面板（`?`）；每个预览操作同时是限定在预览缓冲区生效的 `M-x` 交互命令，自定义改键见[使用方式](#使用方式)。

## 运行环境

| 依赖 | 用途 | 检查方式 |
| --- | --- | --- |
| Emacs 29.1 或更新版本 | 运行 ETAF 与 Ebox | `emacs --version` |
| ETAF（`>= 0.3.21`）、ETAF Media（`>= 0.1.2`）、ETAF UI（`>= 0.3.18`）、ETAF Doc（`>= 0.1.1`）、Ebox 与 ECSS | 渲染、媒体卡片、文档排版与共享组件目录 | 通过 `etaf-install` 自动安装 |
| 预编译原生模块（可选，推荐） | 无需本地编译器，通过 `M-x etaf-install-native` 一键下载并校验至 `~/.cache/emacs-taf/native/`，启用零浏览器高速 Mermaid 与公式渲染 | `M-x etaf-install-doctor` |
| ffmpeg（可选） | 视频就地播放与终端图片转换 | `ffmpeg -version` |
| qrencode（可选） | 渲染 `qrcode` 二维码块 | `qrencode -V` |
| git（可选） | 驱动 `git-log` 与 `git-diff` 活文档组件 | `git --version` |

## 安装

<!-- BEGIN:GENERATED:pkg-install-zh:etaf-md -->
### 通过 ETAF 包归档安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(etaf-install-ensure '(etaf-md))
```

或运行 `M-x etaf-install` 并在菜单中选择 `etaf-md`。

### 从源码检出安装

全部核心框架包位于 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf)：

```sh
git clone https://github.com/emacs-taf/etaf.git
git clone https://github.com/emacs-taf/etaf-md.git
```

```elisp
(dolist (pkg '("ecss" "ebox" "etaf" "etaf-media" "etaf-ui" "etaf-doc"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-md")
(require 'etaf-md)
```
<!-- END:GENERATED:pkg-install-zh:etaf-md -->

通过 `etaf-install` 安装时会自动下载对应平台的预编译 QuickJS Mermaid 与 MathJax 原生渲染模块、校验 SHA-256 后缓存至 `~/.cache/emacs-taf/native/`（升级 `etaf-md` 不丢失，无需本机 C 编译器、Node.js 或 `make`）并立即热加载生效。

如果此前在离线环境或通过 `package-install` 直接安装了 `etaf-md`，随时可运行 `M-x etaf-install-native`（或在 `M-x etaf-install-manage` 选中 `etaf-doc` 按 `n`）补装或刷新预编译二进制；运行 `M-x etaf-install-doctor`（或求值 `(etaf-md-doctor)`）可查看 `typeset-native`、`ffmpeg`、`qrencode` 与 `git` 的就绪状态。源码检出时如需本地编译共享 QuickJS 模块，在仓库根目录执行 `make -C core/packages/etaf-doc native-build`。

## 使用方式

在任意 Markdown 缓冲区内运行 `M-x etaf-md-open`，直接在当前窗口全宽打开阅读视图（免弹窗、不分屏；加 `C-u` 或在其他缓冲区运行则提示选择文件；按 `q` 原地切回原缓冲区）。边写边看时，在源码缓冲区运行 `M-x etaf-md-preview` 即可在右侧非破坏性地开启双栏实时对照预览（自带按比例滚动跟随），在预览内按 `v` 也可随时切换单窗与双栏。

```
M-x etaf-md-open         # 在当前窗口全宽阅读当前 .md 文件（或选择文件）
M-x etaf-md-preview      # 在源码右侧开关双栏实时对照预览
```

安装完成后直接对任意本地 `.md` 文件运行 `M-x etaf-md-open` 或 `M-x etaf-md-preview` 即可体验（ELPA 归档包刻意省略了开发用的 `Makefile` 与 `examples/` 以保持精简；源码检出仓库中保留了 `examples/all-syntax.markdown`、`examples/widgets-showcase.markdown` 与 `examples/sample.markdown` 供开发与性能回归使用）。

| 按键 | 命令 | 作用 |
| --- | --- | --- |
| `n` / `p` | `etaf-md-next-heading` / `etaf-md-previous-heading` | 跳到下一个 / 上一个标题（跳转前压栈 mark） |
| `j` | `etaf-md-goto-heading` | 补全选择标题跳转 |
| `T` | `etaf-md-toggle-toc` | 开关独立目录侧窗（`*ETAF Outline*`，默认在左侧，由 `etaf-md-toc-side` 配置） |
| `e` / `o` | `etaf-md-goto-source` | 从预览当前位置反向跳回源文档对应行 |
| `v` | `etaf-md-toggle-split` | 在单窗全宽阅读与「左源码 + 右预览」双栏对照间切换 |
| `f` | `etaf-md-follow-scroll` | 开关与源窗口按比例同步的滚动跟随 |
| `RET` 或鼠标左键 | *（页内控件激活）* | 打开链接、切换任务复选框、静图/动图悬浮大窗查看；视频点击页内播停、`RET`/`f` 弹窗放大播放 |
| `g` / `r` | `etaf-md-reload` | 重新读取文件并重绘 |
| `t` | `etaf-md-cycle-theme` | 轮换配色（`dark` / `light` / `sepia` / `auto`） |
| `[` / `]` | `etaf-md-narrower` / `etaf-md-wider` | 收窄 / 加宽最大阅读宽度 |
| `K` / `S` | `etaf-md-preview-link` / `etaf-md-toggle-spoilers` | 就地预览光标处链接或 Emacs 符号 / 全局显隐遮罩 |
| `?` | *（ETAF 帮助）* | 在页内打开可搜索的帮助面板 |
| `q` | `etaf-md-close` | 关闭预览（单窗切回原缓冲区；分屏仅回收预览窗格） |
| `C-s`、`C-v`、`M-v`、滚轮 | *（Emacs 原生）* | Emacs 原生增量搜索与平滑滚动 |

### 自定义按键

预览缓冲区的按键由可定制变量 `etaf-md-keys` 统一管理（不使用传统的 major-mode keymap，默认全部采用单键以免覆盖用户的 `C-c` / `C-t` / `C-x` 前缀，且上表每个命令在预览缓冲区内都可直接通过 `M-x` / `M-X` 调用）。每条记录格式为 `(KEY COMMAND LABEL)`。

可直接运行 `M-x customize-variable RET etaf-md-keys`，或在配置里修改（对之后新打开的预览生效）：

```elisp
(with-eval-after-load 'etaf-md
  ;; 把 `e' 改绑到 `C-c e'，并取消 `o' 的默认绑定：
  (setq etaf-md-keys
        (cons '("C-c e" etaf-md-goto-source "跳回源文档行")
              (assoc-delete-all "o"
                                (assoc-delete-all "e" (copy-sequence etaf-md-keys))))))

;; 或清空全部单键默认绑定（适合 Evil / Meow 用户改走自己的键位或 M-x）：
;; (setq etaf-md-keys nil)
```

## 开发与校验

```sh
make check                                        # 结构校验、字节编译、公开 API 校验与全量验收测试
make benchmark                                    # 大文档解析与渲染基线
make -C ../../core/packages/etaf-doc native-build # 在 etaf-doc 中本地编译共享 QuickJS 原生动态模块
```

## 致谢

由 `etaf-doc` 提供的内置 QuickJS + Pele + CoreText/Pango 后台线程 SVG 渲染架构直接借鉴了 [LuciusChen/pele.el](https://github.com/LuciusChen/pele.el)，并基于未经修改的内嵌上游项目 [Obsidian Pele](https://github.com/obsidianmd/pele)、Fabrice Bellard 的 [QuickJS](https://github.com/bellard/quickjs) 与 [MathJax](https://github.com/mathjax/MathJax-src) 构建。精确的上游版本号、SHA-256 校验值与完整许可证详见 [`etaf-doc/native/vendor/README.md`](https://github.com/emacs-taf/etaf/blob/main/packages/etaf-doc/native/vendor/README.md)。

## 文档导航

- 用户手册：[中文手册](docs/manual.zh-CN.md) · [English Manual](docs/manual.md)
- 扩展语法与容器目录：[扩展语法（中文）](docs/extensions.zh-CN.md) · [Extension Syntax](docs/extensions.md)
- 架构与性能说明：[docs/architecture.md](docs/architecture.md)
- 公开 API 清单：[etaf-md.el](etaf-md.el) 头部 Commentary
- 更新日志：[CHANGELOG.md](CHANGELOG.md)
