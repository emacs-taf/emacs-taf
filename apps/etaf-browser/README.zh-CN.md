# etaf-browser

面向 GNU Emacs 29.1+ 的极简跨平台原生 GUI 浏览器。

`etaf-browser` 复用 `egfx` 的纯原生容器托管模式（`native-container` / `EGFX_GPU_NONE`），直接将操作系统内置的多进程浏览器引擎挂载进 Emacs 窗口，不打包 CEF、不修改 Emacs 二进制，也不做离屏像素拷贝：

- **macOS**：`WKWebView`（系统 `WebKit.framework`）
- **Linux**：`WebKitGTK`（运行时 `dlopen` 加载 `libwebkit2gtk-4.1.so.0`，无需 `-dev` 头文件，原生适配 PGTK Wayland / X11 与 X11-GTK3）
- **Windows**：Edge `WebView2`（纯 C COM + 运行时加载器或注册表自动发现，无需 SDK 头文件）

## 核心特性

- **一页一 buffer**：沿用 Emacs 原生 `C-x b`、分屏、切窗与 `q` 关闭，零自定义标签栏负担。
- **Emacs 优先双模焦点**：默认键盘停留在 Emacs（`[EMACS]`），支持滚动、跳转、查找与切窗；点击网页或按 `i` / `RET` 进入原生 `[WEB]` 模式，直接享有系统输入法、原生平滑滚动、硬件视频解码与剪贴板；按 `ESC`（输入法未组字时）或 `C-g` 立即退回 Emacs。
- **极简顶栏**：仅用一行紧凑 `header-line` 显示焦点模式、前进后退状态、加载进度、标题、URL、缩放与页内查找，保留用户原本的 `mode-line`。
- **登录态持久化**：Cookie 与站点存储持久化在 `etaf-browser-profile-directory`。
- **新窗口拦截**：网页内 `target="_blank"` 链接自动在新 Emacs 浏览器 buffer 中打开。

## 安装

<!-- BEGIN:GENERATED:pkg-install-zh:etaf-browser -->
> `etaf-browser` 当前为 Monorepo 孵化包，请从 [`emacs-taf/emacs-taf`](https://github.com/emacs-taf/emacs-taf) 源码检出加载：

```elisp
(dolist (pkg '("egfx"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-browser")
(require 'etaf-browser)
```
<!-- END:GENERATED:pkg-install-zh:etaf-browser -->

## 构建与使用

```sh
make -C core/packages/egfx/native
make -C apps/etaf-browser/native
```

```elisp
(require 'etaf-browser)
(etaf-browser-open "https://example.com")
```

运行 `M-x etaf-browser-doctor` 可查看当前平台的原生引擎与模块加载状态。详细快捷键与配置见 [docs/manual.md](docs/manual.md)，架构说明见 [docs/architecture.md](docs/architecture.md)。
