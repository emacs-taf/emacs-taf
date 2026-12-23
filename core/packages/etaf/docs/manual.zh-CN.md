# ETAF 手册

[English](manual.md)

本手册说明 ETAF 的包级用法，重点覆盖可选的 GPU 渲染后端。通用应用教程见 [ETAF 参考手册](https://etaf.top/zh-cn/introduction/)，维护者架构契约见[中文架构](architecture.zh-CN.md)，权威公共 API 清单见 [`../etaf.el`](../etaf.el)。

## GPU 渲染后端（`:renderer`）

ETAF 可通过可选的 `etaf-gpu` 后端，把任意普通 View 直接渲染到原生硬件加速表面，应用代码无需调用任何 `egfx` 接口。在 `etaf-mount` 或 `etaf-app-open` 中通过 `:renderer` 选项切换渲染后端：

| 取值 | 行为 |
| --- | --- |
| `'text`（或 `nil`，默认） | 标准 Emacs buffer 文本渲染器。 |
| `'auto` | 目标图形 frame 上 `egfx` 与硬件 GPU 可用时启用独占 GPU 绘制目标；否则平滑降级回 `'text`。 |
| `'gpu` | 通过软加载 `egfx` 请求独占 GPU 绘制目标（原生 SDF 图形、跨 macOS/Linux/Windows 的平台原生中英文字形图集与图片解码）；若 `egfx` 或图形 frame 不可用则平滑降级回 `'text`。 |
| `'gpu-mock` | 当 `egfx` 位于 `load-path` 时挂载到 `egfx` 的无窗口 `'mock` 后端（用于无头测试与增量 delta 校验）；缺少 `egfx` 时降级回 `'text`。 |

传入其他 `:renderer` 值会抛出 `etaf-runtime-error`。在 `etaf-app-open` 中，`:renderer` 可直接作为顶层关键字参数传入（也可放在 `:mount-options` 内，`:mount-options` 中显式指定的 `:renderer` 优先）。

```elisp
(etaf-app-open
 "*etaf-gpu-demo*"
 (etaf-view
  (column :padding '((lh 1) (px 16))
    (box :padding '((lh 1) (px 14))
         :border-radius '(px 10)
         :background-color "#131c31"
         :background-gradient '(:angle 135 :from "#0ea5e9" :to "#1e3a8a")
         :box-shadow '(:x 0 :y 8 :blur 22 :color "#00000066")
      (text :color "#ffffff" :font-weight 'bold "Hello GPU"))))
 :renderer 'auto
 :mode-line t)
```

在独占 GPU 模式下，Ebox 跳过 buffer 文本写入（`(buffer-size)` 保持为 `0`），布局阶段按当前 Emacs 中英文字体栈经平台原生文字引擎测量文本宽度，在模态弹窗与浮层切换时保留活跃 GPU 表面并原地对账变更分组与图元，状态变更只推送增量子树 delta，容器与文档滚动通过 O(1) Transform Group 更新完成。键盘焦点与按键分发仍由 Ebox 与 `etaf-keys` 负责。

## 场景专属绘制属性

以下四个可选 Host 属性在 GPU 挂载时增强视觉表现，在 `'text` 模式下安全忽略，同一份 View 定义可直接跨两种渲染器复用：

- `:opacity`：范围 `0.0..1.0` 的浮点数（默认 `1.0`），作用于节点对应的 GPU Transform Group 与整棵子树。
- `:box-shadow`：解析式柔和投影，支持 plist `(:x DX :y DY :blur RADIUS [:spread SPREAD] :color COLOR)`、位置列表 `(DX DY BLUR [SPREAD] COLOR)` 或 `'none`。
- `:transform`：GPU Transform Group 的平移与缩放 plist `(:tx PX :ty PX :scale FACTOR)`（也接受 `:translate (TX TY)`）。
- `:background-gradient`：线性或径向渐变填充 plist，例如 `(:angle DEG :from COLOR :to COLOR)`（也接受 `:start` / `:end`、显式 `:linear (X1 Y1 X2 Y2)`，或 `:type 'radial` 搭配可选 `:radius`）。

上述属性同样可用于 `:hover-style`（例如 `:transform '(:ty -1)` 或加深 `:box-shadow`），在文本 buffer 中渲染不会产生副作用。

## 诊断工具

两个公开辅助函数用于检查 GPU 可用性与运行期遥测状态：

- `(etaf-gpu-available-p &optional buffer-or-name)`：目标 frame 具备硬件 GPU 渲染能力时返回非 nil（检查 `display-graphic-p`、软加载 `egfx` 并查询 GPU 可用性）。
- `(etaf-gpu-info &optional buffer-or-name)`：返回 `BUFFER-OR-NAME`（默认当前 buffer）中活跃 GPU 挂载的诊断 plist；若处于文本渲染器则返回 `nil`。包含字段 `:active`、`:backend`、`:flush-count`、`:last-ops`、`:last-mode`（`'full`、`'incremental` 或 `'reconcile`）、`:surface-reuses`、`:scroll-y`、`:doc-height`、`:line-height`、`:font-size`、`:font-family` 与 `:stats`。

```elisp
(when (etaf-gpu-available-p)
  (etaf-mount "*etaf-probe*" (etaf-view (box (text "GPU ready"))) '(:renderer gpu))
  (etaf-gpu-info "*etaf-probe*"))
```

## 纯 ETAF GPU 示例

ETAF 自带零 `egfx` 调用的纯 ETAF 示例（`examples/etaf-gpu-mvp-example.el`），涵盖渐变、投影、透明度、变换、GPU 图像、裁剪滚动列表、悬停反馈与实时遥测。加载 `examples/etaf-gpu-mvp-example.el` 后可执行：

- `M-x etaf-gpu-mvp-open`（`(etaf-gpu-mvp-open &optional renderer)`）：默认以 `:renderer 'gpu`（或指定 `RENDERER`）打开纯 ETAF GPU 示例缓冲区。
- `M-x etaf-gpu-mvp-open-text`：用 `:renderer 'text` 打开完全相同的 View，方便对照比较。

## 故障与恢复

- 向 `:renderer` 传入无效值会在挂载前抛出 `etaf-runtime-error`。
- `load-path` 缺少 `egfx`、终端 frame（`emacs -nw`）或无头 `--batch` 运行都不会阻断挂载：`'auto` 与 `'gpu` 会透明降级回标准 buffer 文本渲染器，`(etaf-gpu-info)` 返回 `nil`。
- 卸载 Runtime 或关闭 buffer 时自动关闭底层 `egfx` canvas 并释放原生 GPU 图层。
