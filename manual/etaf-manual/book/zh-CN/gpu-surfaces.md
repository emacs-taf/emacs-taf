# GPU 画布与图表

纯 Elisp 硬件加速画布与矢量图表将 ETAF 布局桥接到独立的 `egfx` 图形引擎（`(require 'egfx)`）。不同于静态文本或光栅图像单元格，`egfx` 画布直接在图形 Emacs frame 上挂载硬件加速合成层，在滚动与分屏时自动追踪布局几何，为悬浮子框面板（`etaf-posframe-*`）实时挖空遮挡洞，并在缺少硬件加速时平滑降级到终端图形或文本回退。`etaf-canvas` 位于 `etaf`，`etaf-ui-chart` 位于 `etaf-ui`，两者都在运行时软探测 `egfx`，因此即使未安装可选原生模块，应用依然可以正常运行。[原生视频](native-video.md) 介绍挂载在 `egfx` 之上的 `etaf-media` 硬件 `gpu` 视频后端，[浮动面板](posframe-panels.md) 介绍与实时 GPU 画布联动挖空遮挡洞的子 frame 面板。

## GPU 画布组件

<!-- index: etaf-canvas; egfx; GPU 画布; 纯 Elisp 动画; 遮挡挖洞 -->

`etaf-canvas` 在 ETAF 布局中预留固定的 `COLUMNS` × `ROWS` 字符格区域，并挂载锚定到该区域的纯 Elisp `egfx-canvas`。上层应用只需写纯 Emacs Lisp：通过 `:draw` 声明式绘制矢量、圆角图片与原生平台字体文字，通过 `:on-frame` 驱动 60 FPS 动画（传入 nil 时自动归零 CPU），或在 `:on-ready` 中用 `egfx-add`、`egfx-connect`、`egfx-animate` 构建保留式交互场景。传给 `:draw`、`:on-frame` 或 `:background` 的响应式数据源会原地推送增量更新，不会重建周围的 ETAF View。

当浮动子框面板（`etaf-posframe-*`）与已挂载的 GPU 画布相交时，面板会触发 `egfx-refresh`，由原生层在子 frame 位置精准挖空硬件遮挡洞，同时保持周围 GPU 区域持续渲染。Buffer 内模态遮罩与局部滚动会自动截帧铺底或裁剪，组件卸载时则会干净关闭底层画布并停掉动画定时器。

#### Component: etaf-canvas (&key columns rows background corner-radius opacity transparent z-index pan zoom key-mode draw on-frame fps on-ready on-click on-hover on-drag on-wheel on-key fallback-text backend id ref class)

在 ETAF 布局中嵌入纯 Elisp 硬件加速 `egfx-canvas`，支持局部滚动裁剪、模态遮挡截帧、浮动面板实时挖洞与优雅文本回退。

**参数。** COLUMNS 与 ROWS 为可选正整数，指定预留画布的字符格尺寸（默认 60 与 18）。BACKGROUND 为颜色字符串或响应式源（默认取当前主题 `:ui-panel-bg`）；CORNER-RADIUS 以逻辑像素设置圆角半径（默认 0）；OPACITY 为 0.0..1.0 的浮点数（默认 1.0）；TRANSPARENT 开启逐像素透明合成（默认 nil）；Z-INDEX 指定同级 GPU 画布堆叠顺序（默认 0）。PAN 与 ZOOM 开启内置拖动画布与光标中心缩放（默认 nil）。KEY-MODE 默认为 `emacs`，确保 Emacs 按键映射始终生效；实时游戏场景可传 `raw`。DRAW 接受声明式 `egfx-draw` 列表、响应式源或 `(width height)` 构建函数。ON-FRAME 接受 `(canvas elapsed dt)` 回调（或响应式源），按 FPS（默认 60）驱动动画，设为 nil 时自动回收定时器。ON-READY 在画布挂载完成后收到 `egfx-canvas` 句柄。ON-CLICK、ON-HOVER、ON-DRAG、ON-WHEEL 与 ON-KEY 接收单参事件 plist，鼠标捕获会根据回调与 `:pan`/`:zoom` 自动按需开启。FALLBACK-TEXT 为 GPU 不可用时显示的占位文本（字符串或响应式源）。BACKEND 可选指定后端（`auto`、`gpu`、`mock` 等，默认 `auto`）。ID、REF 与 CLASS 附加标准 Host 标识与类名。

**语义。** 挂载时，组件根据 `etaf-display-metrics` 预留固定高度的画布盒，并在 `egfx` 可用时将实时 `egfx-canvas` 绑定到该区域。DRAW、ON-FRAME 或 BACKGROUND 的响应式变更通过 `etaf-watch-effect` 原地更新，无需重建底层原生层。当 `egfx` 不可用（例如批处理测试或纯文本终端）时，预留区域显示 FALLBACK-TEXT 并严格保持布局高度。卸载时自动取消响应式监听并关闭画布。

**返回值。** 一个 View。

**错误。** 当 COLUMNS 或 ROWS 非正整数、OPACITY 超出 0.0..1.0、CORNER-RADIUS 为负、Z-INDEX 非整数、KEY-MODE 非 `emacs`/`raw`、FPS 非正数，或事件/就绪回调既非 nil 又非函数时，抛出 `error→ etaf-component-call-error`。

**示例。** 在 ETAF 列布局中嵌入纯 Elisp 60 FPS 动画画布。

```elisp
(etaf-canvas
 :columns 48 :rows 14
 :corner-radius 8
 :on-frame (lambda (cv elapsed _dt)
             (let* ((sz (or (egfx-canvas-size cv) '(380.0 . 220.0)))
                    (cx (* 0.5 (car sz)))
                    (cy (* 0.5 (cdr sz)))
                    (r (+ 24.0 (* 12.0 (sin (* elapsed 3.0))))))
               (egfx-draw cv `((:clear "#0f172a")
                               (:circle :at (,cx ,cy) :radius ,r :fill "#38bdf8")))))
 :fallback-text "[GPU 画布]")
```

**参见。** `etaf-ui-chart`、`etaf-video`、`etaf-display-metrics`。

## GPU 加速矢量图表

<!-- index: etaf-ui-chart; 矢量图表; K 线图; 面积图; 悬停十字线; sparkline 回退 -->

`etaf-ui-chart` 直接构建在 `etaf-canvas` 之上，使用 `egfx` 硬件加速 2D 矢量引擎（`:box`、`:line`、`:polyline`、`:polygon`、`:circle`、线性/径向渐变与原生平台中英文字体）绘制自适应主题的数据图表。除非通过 `:palette` 显式覆盖，配色均从当前 ETAF 主题 token 派生，切换深浅主题时图表自动同步。

组件内置四种图表类型：`line`（折线图）、`area`（带渐变填充多边形与清晰描边的面积图）、`bar`（分组圆角柱状图）与 `candlestick`（按涨跌着色的 OHLC K 线与上下影线）。开启 `:interactive` 时，鼠标悬停会实时显示 GPU 十字准星、高亮最近数据点并绘制数值提示浮层，整个过程不重绘 Emacs buffer。当 `egfx` 未加载或运行于纯文本终端时，`etaf-ui-chart` 自动降级为简洁的多序列 Unicode sparkline 摘要。

#### Component: etaf-ui-chart (&key type series labels columns rows title show-grid show-axes interactive on-select background palette corner-radius id ref class)

渲染自适应主题的 GPU 加速矢量图表（`line`、`area`、`bar` 或 `candlestick`），支持悬停十字准星、点击选择回调与 sparkline 文本回退。

**参数。** TYPE 选择图表类型：`line`（默认）、`area`、`bar` 或 `candlestick`。SERIES 为数值列表、序列 plist 列表（`:name`、`:values`、可选 `:color`）、`candlestick` 的 OHLC plist/四元组列表（`:open`/`:high`/`:low`/`:close`），或返回这些形式的响应式源。LABELS 为可选 X 轴类目字符串列表或响应式源。COLUMNS 与 ROWS 以字符格设置图表尺寸（默认 60 与 16）。TITLE 为可选标题字符串或响应式源。SHOW-GRID 控制水平参考网格线（默认开启，传 `none` 关闭）；SHOW-AXES 控制坐标轴刻度标签（默认开启，传 `none` 关闭）；INTERACTIVE 控制鼠标悬停准星与提示框（默认开启，传 `none` 关闭）；ON-SELECT 为可选点击回调，点击柱/数据点时收到 `(:index :label :datum)`。BACKGROUND 覆盖图表背景色（默认取主题 `:ui-panel-bg`）；PALETTE 指定 `#RRGGBB` 序列色板（默认从主题派生）；CORNER-RADIUS 以逻辑像素设置圆角（默认 6）。ID、REF 与 CLASS 附加标准 Host 标识与类名。

**语义。** 图形帧上 `egfx` 可用时，`etaf-ui-chart` 挂载 `etaf-canvas`，将解析后的 SERIES、LABELS 与悬停指针坐标翻译为抗锯齿 GPU 矢量指令与原生平台文字标签。鼠标移动追踪悬停列的同时完整保留 Emacs 原生滚动与键盘导航。GPU 不可用时，回退文本渲染标题、极值范围与每条序列的紧凑 Unicode sparkline，确保终端 Emacs 与批处理测试同样可读。

**返回值。** 一个 View。

**错误。** 当 TYPE 非 `line`/`area`/`bar`/`candlestick`、COLUMNS 或 ROWS 非正整数、CORNER-RADIUS 为负，或 ON-SELECT 既非 nil 又非函数时，抛出 `error→ etaf-component-call-error`。

**示例。**

```elisp
(etaf-ui-chart :type 'area
            :title "延迟 (ms)"
            :labels '("周一" "周二" "周三" "周四" "周五")
            :series '((:name "p50" :values (12 15 11 14 10))
                      (:name "p99" :values (42 51 39 48 35)))
            :columns 52 :rows 12)
```

**参见。** `etaf-canvas`、`etaf-theme-token`。

## 独占 GPU 渲染器与绘制目标桥接

<!-- index: etaf-gpu-available-p; etaf-gpu-info; etaf-gpu-host-pixel-bounds; ebox-paint-node-info; ebox-node-at-pixel; paint-target -->

任何 ETAF 应用只需向 `etaf-app-open` 或 `etaf-mount` 传入 `:renderer 'gpu`（或 `:renderer 'auto`），即可借助 `etaf` 通过 `etaf-register-renderer` 注册的 `gpu` 与 `gpu-mock` 渲染驱动，将整棵视图树直接渲染到 `egfx` 硬件合成表面。Ebox 负责 CSS 级联、flex/grid 布局、滚动、焦点与输入会话，跳过文本缓冲区写入（`buffer-size` 保持为 0），按当前 Emacs 中英文字体栈经平台原生文字引擎（macOS CoreText、Linux 运行期 `dlopen` Pango/Cairo、Windows DirectWrite/Direct2D）测量宽度，在模态弹窗与浮层切换时复用同一块活跃 GPU 表面并仅同步场景增量 delta 至 `egfx`。

#### Function: etaf-gpu-available-p (&optional buffer-or-name)

当 BUFFER-OR-NAME 所在 frame 具备可用的 `egfx` 硬件 GPU 渲染能力时返回非 nil。

#### Function: etaf-gpu-info (&optional buffer-or-name)

返回 BUFFER-OR-NAME 当前 GPU 渲染器的诊断 plist（含 `:active`、`:backend`、`:flush-count`、`:last-ops`、`:last-mode` 取 `'full`/`'incremental`/`'reconcile`、`:surface-reuses`、`:scroll-y`、`:doc-height`、`:line-height`、`:font-size`、`:font-family`、`:stats`）；处于文本模式时返回 nil。

#### Function: etaf-gpu-host-pixel-bounds (runtime host-ref &optional pixel-width pixel-height)

返回 GPU RUNTIME 中 HOST-REF 相对 frame 的像素边界 plist，不可用时返回 nil。

**参数。** RUNTIME 为已挂载的 Runtime；HOST-REF 为已提交的 Host 引用；可选 PIXEL-WIDTH 与 PIXEL-HEIGHT 覆盖测得的 Host 像素宽高。

**语义。** 结合 `etaf-host-ref-geometry` 与当前 GPU 渲染器的滚动偏移和行高，返回包含 `:frame`、`:window`、`:buffer`、`:x`、`:y`、`:w`、`:h`、`:clip`（显示窗口内边界 `(LEFT TOP WIDTH HEIGHT)`）与 `:visible`（Host 与窗口裁剪区相交时非 nil）的 plist。RUNTIME 未挂载、未启用独占 GPU 渲染器或没有可见活窗口时返回 nil。

**返回。** 相对 frame 的像素边界 plist，或 nil。

**参见。** `etaf-gpu-info`、`etaf-host-ref-geometry`。

#### Function: ebox-paint-node-info (node &optional buffer-or-name)

返回保留式 Ebox 节点 NODE 的只读绘制快照 plist（含几何、计算配色、边框、圆角、不透明度、视觉效果、`:backdrop-filter`、焦点/悬停态、`:image-source`、带 `:input-state` 的子项/段落及浮层），供外部绘制目标消费。

#### Function: ebox-node-at-pixel (buffer-or-name x y)

按像素坐标 `(X . Y)` 命中并返回 BUFFER-OR-NAME 中最深层的可见 Ebox 节点，不依赖缓冲区文本属性。

#### Function: ebox-pointer-set-hover (buffer-or-name node)

更新 BUFFER-OR-NAME 中 NODE 的悬停态、`:hover-style` 样式重算、`:hover-content` 与 `:hover` 回调，并返回生效的 `:pointer` 光标符号。

#### Function: ebox-pointer-activate (buffer-or-name x y &optional key)

激活 BUFFER-OR-NAME 中像素坐标 `(X . Y)` 处的交互 Ebox 节点（可选 KEY 默认为左键点击）。

#### Function: ebox-pointer-wheel (buffer-or-name x y delta-lines)

在 BUFFER-OR-NAME 的像素坐标 `(X . Y)` 处向最内层可滚动 Ebox 容器分发 DELTA-LINES 行垂直滚轮事件，返回实际消费的行数。

#### Property: :on-flush

自定义绘制目标的刷新回调 `(lambda (buffer root report) ...)`，在每次 Ebox 布局提交后调用。

#### Property: :on-unmount

自定义绘制目标的卸载回调 `(lambda (buffer) ...)`，在 Ebox 卸载或所在缓冲区关闭时调用。

#### Property: :on-click

`etaf-canvas` 的指针点击回调，接收含 `:x`、`:y` 与 `:button` 的事件 plist。

#### Property: :on-wheel

`etaf-canvas` 的滚轮回调，接收含 `:x`、`:y`、`:dx` 与 `:dy` 的事件 plist。

#### Property: :on-key

`etaf-canvas` 在 `:key-mode` 为 `raw` 时的按键回调，接收事件 plist。

#### Property: :on-ready

`etaf-canvas` 的生命周期回调，在画布创建完成后以已挂载的 `egfx-canvas` 句柄调用一次。

## 错误与恢复

- `error→ etaf-component-call-error` 在挂载前校验 `etaf-canvas` 与 `etaf-ui-chart` 的全部属性，明确指出非法属性与期望契约。
- 缺少 `egfx` 或缺少平台 GPU 加速绝不会阻断 ETAF 视图挂载：`etaf-canvas` 显示 `:fallback-text`，`etaf-ui-chart` 显示 Unicode sparkline 摘要，同时保持字符格盒高度严格不变。
- 卸载视图或关闭所在 buffer 会立即关闭底层 `egfx-canvas`、停止活动动画与帧回调，不留下任何孤儿原生层。

**参见。** [UI 概览](ui-overview.md#错误与恢复)、[原生视频](native-video.md#错误与恢复)。

```elisp :run
(etaf-view
 (column :item-gap '(lh 1)
   (etaf-ui-chart :type 'line
               :title "Throughput"
               :series '(12 24 19 35 42 38)
               :columns 40 :rows 8)))
```
