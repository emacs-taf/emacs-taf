# egfx

面向 GNU Emacs 29.1+ 的纯 Elisp 硬件加速画布与图形引擎。

`egfx` 把所有底层 C、现代原生 GPU 管线与跨平台系统合成托管（macOS Cocoa/Metal `CAMetalLayer`、Windows Direct3D 11 + DXGI Flip Model + DirectComposition、Linux Vulkan 1.0+ WSI 兼支持 X11/Wayland 与 GTK4/GTK3）、平台原生中英文字体光栅化与图片解码（macOS CoreText/ImageIO、Windows DirectWrite/Direct2D/WIC、Linux Pango/Cairo/GdkPixbuf）、子 frame 挖洞遮挡和低延迟事件通道完全封装在包内。上层应用与用户只需写纯 Emacs Lisp，就能在 Emacs 窗口或正文中构建可交互的 2D 矢量图、代码关系画布、图表、音频频谱、圆角图片卡片与 60 FPS 动画。

## 核心能力

- **统一画布接口 (`egfx-canvas`)**：支持在光标处内嵌、铺满 window、附着 overlay/frame，或通过自定义布局函数挂载。
- **保留式交互图元**：`egfx-add` 支持 `:box`、`:circle`、`:line`、`:polyline`、`:curve`、`:triangle`、`:polygon`、`:arc`、`:pie`、`:text`、`:image`，内置 `:draggable`、`:hover-style`、`:focus-style` 与单参事件回调。
- **自动避让连线 (`egfx-connect`)**：在两个命名图元之间绘制平滑贝塞尔曲线或直线箭头，拖动、更新或动画移动节点时自动重算端点，悬停或聚焦时自动高亮。
- **Emacs 优先交互**：内置 `:pan` 拖动画布与 `:zoom` 光标中心缩放；按需自动启用鼠标捕获；键盘默认留在 Emacs（配合 `egfx-focus-next` 走标准按键绑定），仅在游戏等场景传 `:key-mode 'raw`。
- **静息零开销到 60 FPS 动画**：`egfx-animate` 平滑补间位置、尺寸、透明度与十六进制颜色；`egfx-on-frame` 驱动 60 FPS 实时动画与小游戏，停止后自动回收定时器回归 0% CPU。
- **全环境优雅降级**：硬件 GPU 不可用时自动退回 Emacs 32 `:type canvas`、内存图像、Kitty 终端协议、半块字符或 ASCII。

## 最小示例

```elisp
(require 'egfx)

(let ((cv (egfx-canvas :in (selected-window)
                       :background "#0f172a"
                       :pan t :zoom t)))
  (egfx-batch cv
    (egfx-add cv 'parse :box :at '(60 80) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#38bdf8" :line-width 2
              :text "语法解析" :subtext "parser.el"
              :draggable t
              :hover-style '(:fill "#263449" :stroke "#7dd3fc")
              :focus-style '(:stroke "#f59e0b" :line-width 3)
              :on-click (lambda (ev) (message "点击了 %s" (plist-get ev :id))))
    (egfx-add cv 'render :box :at '(340 120) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#22c55e" :line-width 2
              :text "GPU 渲染" :subtext "egfx-canvas"
              :draggable t
              :hover-style '(:fill "#263449"))
    (egfx-connect cv 'e1 'parse 'render :curve t :arrow t)))
```

## 文档

- [使用手册](docs/manual.md)
- [架构说明](docs/architecture.md)
- [English README](README.md)
