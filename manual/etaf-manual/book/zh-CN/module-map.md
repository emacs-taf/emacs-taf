# 模块地图

本部分讲已文档化的各包如何实现、如何扩展，用概念与公共接口说明。本章是它的地图：每个包有哪些源码模块、每个模块负责什么、依赖朝哪个方向指。本章不定义自己的接口——它点名实现前文所定义接口的文件。

## 包的组成

<!-- index: 入口文件; 模块; load-path; 内部 feature -->

每个包在仓库根有一个入口文件，以包名命名：`ecss.el`、`ekp.el`、`ebox.el`、`etaf.el`、`etaf-ui.el`、`etaf-media.el` 和 `etaf-doc.el`。入口把包的 `lisp/` 目录加进 `load-path`，按固定顺序加载实现模块，并持有权威的 Commentary。程序把仓库根加进 `load-path` 并 require 入口；它从不 require `lisp/` 下的文件。[生态与分层](ecosystem-and-layers.md#公共接口)一节给出这条规则及其推论：入口 Commentary 没有列出的 feature 与符号都是内部的，即使名字里没有双减号。

`lisp/` 下的模块是私有实现文件。本章描述它们负责什么，而不是它们里面有什么：它们的符号、数据结构与内部函数都在手册之外，表里也不给出任何调用方式。模块名可能在任何一次发布中变化，因此包以外的任何东西都不该依赖这种划分。

表这样读。*模块*是仓库里的文件路径。*职责*是该模块所拥有的那类工作。*依赖*列出该文件直接加载的模块，限于已文档化的各包；Emacs 自带库与被间接加载的模块不重复列出。依赖朝下指：模块可以加载更低的层，或本层内更靠底层的一个模块，绝不加载更高的层。每个包的 `docs/architecture.md` 从维护者视角更详细地解释各自划分的理由。

## ECSS 的模块

<!-- index: ecss-selector-parse.el; ecss-selector.el; ecss-schema.el; ecss-stylesheet.el; ecss-computed.el; ecss-cascade.el; ecss-file.el -->

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/ecss-selector-parse.el` | CSS 选择器解析器与校验器 | — |
| `lisp/ecss-selector.el` | 通用选择器匹配、特异性、内建主体与宿主适配器 | `lisp/ecss-selector-parse.el` |
| `lisp/ecss-schema.el` | 不可变属性 schema 包、组合 schema 集合与声明展开/合并 | `lisp/ecss-selector-parse.el` |
| `lisp/ecss-stylesheet.el` | 可变样式表、来源层、挂载 scope 与规则索引 | `lisp/ecss-selector.el`、`lisp/ecss-schema.el` |
| `lisp/ecss-computed.el` | 计算样式存储、层叠胜者排序、来源追溯与公共查询 | `lisp/ecss-selector.el`、`lisp/ecss-schema.el` |
| `lisp/ecss-cascade.el` | 纯 CSS 层叠计算、自定义属性、`var()` 与值解析 | `lisp/ecss-selector.el`、`lisp/ecss-schema.el`、`lisp/ecss-stylesheet.el`、`lisp/ecss-computed.el` |
| `lisp/ecss-file.el` | 读取并校验静态 `.ecss` 规则文件 | `lisp/ecss-cascade.el` |

选择器解析器位于最底层，对样式与规则一无所知。选择器匹配与属性 schema 直接建在它之上；样式表与计算样式存储位于两者之上；层叠模块汇合各层完成样式计算；文件模块在顶层把静态规则文本解析为已校验规则。


<!-- index: ebox-measure.el; ebox-unicode.el; ebox-watch.el -->

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/ebox-measure.el` | 带 buffer 上下文的像素宽/高测量、规范显示局部变量与可用窗口宽度 | — |
| `lisp/ebox-unicode.el` | CJK 区间、全角标点、避头尾规则、字符簇切分与零宽附着谓词 | — |
| `lisp/ebox-watch.el` | 按键防抖的显示变化监听注册表（窗口尺寸、文字缩放、主题与字体） | — |


## Ebox 的模块

<!-- index: ebox-size.el; ebox-style-schema.el; ebox-style.el; ebox-measure.el; ebox-emoji.el; ebox-kitty.el; ebox-image.el; ebox-node.el; ebox-node-style.el; ebox-inline.el; ebox-damage.el; ebox-layout.el; ebox-relayout.el; ebox-flex.el; ebox-grid.el; ebox-paint-backdrop.el; ebox-paint.el; ebox-writer.el; ebox-buffer.el; ebox-query.el; ebox-viewport.el; ebox-scroll.el; ebox-focus.el; ebox-drag.el; ebox-pointer.el; ebox-input.el; ebox-mode.el; ebox-file.el -->

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/ebox-size.el` | `(unit number)` 长度与尺寸函数的纯校验和解析 | — |
| `lisp/ebox-style-schema.el` | 样式属性定义、别名、简写展开器与归一化表 | `lisp/ebox-size.el` |
| `lisp/ebox-style.el` | 值校验器、ECSS schema 注册、共享 scope 与样式编译 | `lisp/ebox-size.el`、`lisp/ebox-style-schema.el`、ECSS |
| `lisp/ebox-kitty.el` | Kitty 终端图形协议探测、Unicode placeholder 栅格与终端实时帧流 | — |
| `lisp/ebox-image.el` | 图片准备、转换器协议、不可变光栅缓存与亮度合成 | `lisp/ebox-measure.el`、`lisp/ebox-kitty.el` |
| `lisp/ebox-node.el` | 保留节点记录、分块子序列、O(1) ECSS 结构与兄弟适配器、脏失效、批处理与树变更 | `lisp/ebox-size.el`、`lisp/ebox-style-schema.el`、`lisp/ebox-style.el`、`lisp/ebox-measure.el`、ECSS |
| `lisp/ebox-node-style.el` | 哈希共享的计算样式层叠、face 驻留、作者构建器（`ebox-build`）与样式检查 | `lisp/ebox-node.el`、ECSS |
| `lisp/ebox-damage.el` | 浮层宿主注册、锚定落位、行缓存失效与根行编辑规划 | `lisp/ebox-node.el`、`lisp/ebox-node-style.el`、`lisp/ebox-inline.el` |
| `lisp/ebox-layout.el` | 固有尺寸、布局缓存、block/flow/column/row/image 布局与容器分发钩子 | `lisp/ebox-image.el`、`lisp/ebox-node.el`、`lisp/ebox-node-style.el`、`lisp/ebox-inline.el`、`lisp/ebox-damage.el` |
| `lisp/ebox-relayout.el` | 局部重排、堆叠容器增量增删操作与静止浮层损坏保留 | `lisp/ebox-layout.el` |
| `lisp/ebox-flex.el` | Flex 容器布局及共享流子节点排序、分配与对齐辅助 | `lisp/ebox-size.el`、`lisp/ebox-layout.el` |
| `lisp/ebox-grid.el` | CSS Grid 轨道展开、自动落位、轨道定尺寸与网格容器布局 | `lisp/ebox-flex.el` |
| `lisp/ebox-paint-backdrop.el` | 片段拼接、终端与图形边框线、圆角/次像素 SVG 形状与 `:backdrop-filter` 压暗 | `lisp/ebox-image.el`、`lisp/ebox-node.el`、`lisp/ebox-node-style.el`、`lisp/ebox-inline.el` |
| `lisp/ebox-paint.el` | 行合成、图片背景合成、按 z 序拼接浮层与行首撑杆 | `lisp/ebox-layout.el`、`lisp/ebox-paint-backdrop.el` |
| `lisp/ebox-writer.el` | 挂载记录、稀疏行锚点、位置追踪与片段级增量 buffer 差异写入 | `lisp/ebox-paint.el` |
| `lisp/ebox-query.el` | 几何、盒度量、行跨度、边界、绘制快照、浮层遮挡缓存、命中测试与 ECSS 选择器查询 | `lisp/ebox-buffer.el`、ECSS |
| `lisp/ebox-scroll.el` | 派生交互选择器状态、节点存活判定、容器滚动、滚轮分发与双指滑动 | `lisp/ebox-query.el` |
| `lisp/ebox-focus.el` | 焦点组、原生 `:focus-scope`（`local` 与 `modal`）、Tab 顺序、方向焦点与 `ebox-call-with-input` | `lisp/ebox-scroll.el` |
| `lisp/ebox-drag.el` | 主键按下与拖拽追踪、边缘意图上报与终端鼠标解码 | `lisp/ebox-focus.el` |
| `lisp/ebox-pointer.el` | 交互文本属性装饰、keymap/help 构建、`:hover-content`、悬停护栏、激活与像素指针查询 | `lisp/ebox-paint-backdrop.el`、`lisp/ebox-drag.el` |
| `lisp/ebox-input.el` | 原生影子 buffer 文本输入会话、预编辑特殊事件、光标选区同步与卸载清理 | `lisp/ebox-drag.el` |
| `lisp/ebox-mode.el` | 挂载 buffer 模式、按 `:keyboard-owner` 安装纯指针或完整 keymap、宽图形光标抑制与原始按键透传 | `lisp/ebox-pointer.el`、`lisp/ebox-input.el` |
| `lisp/ebox-file.el` | `.ebox` 源码读取、companion 加载、预览模式与 `ebox-byte-compile` | `lisp/ebox-node.el`、`lisp/ebox-buffer.el` |

Ebox 各模块构成严格无环依赖 DAG：从纯原语（`lisp/ebox-size.el`、`lisp/ebox-style-schema.el`、`lisp/ebox-measure.el`）出发，经保留节点、行内排版、布局与绘制（`lisp/ebox-node.el`、`lisp/ebox-inline.el`、`lisp/ebox-layout.el`、`lisp/ebox-flex.el`、`lisp/ebox-grid.el`、`lisp/ebox-paint.el`），到挂载 buffer 写入与查询（`lisp/ebox-writer.el`、`lisp/ebox-buffer.el`、`lisp/ebox-query.el`、`lisp/ebox-viewport.el`），再到交互、buffer 模式与文件工具（`lisp/ebox-scroll.el`、`lisp/ebox-focus.el`、`lisp/ebox-drag.el`、`lisp/ebox-pointer.el`、`lisp/ebox-input.el`、`lisp/ebox-mode.el`、`lisp/ebox-file.el`）。上层模块向底层钩子槽注册回调，不形成循环 require。

## ETAF 的模块

<!-- index: etaf-view.el; etaf-runtime.el; etaf-reactive.el; etaf-component.el -->

ETAF 是核心应用微内核。其中心是作者模型与响应式图；Runtime 是把模型接到 Ebox 的枢纽；其余模块在 Runtime 之上清晰分层，提供 Portal、错误边界、事件、作用域键表、嵌套视口、观察、内省与扩展端口。

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/etaf-view.el` | Host 与 Component 共用的结构 View 语言 | Ebox |
| `lisp/etaf-measure.el` | 面向应用的文本像素与字形度量适配器 | Ebox |
| `lisp/etaf-compiler.el` | 把受支持的结构拓扑编译成内嵌蓝图 | `lisp/etaf-view.el` |
| `lisp/etaf-reactive.el` | 响应式图：ref、computed、effect、延迟过渡、Scope 与响应式阶段端口 | — |
| `lisp/etaf-component.el` | 组件定义、实例、bindings 与 setup | `lisp/etaf-view.el`、`lisp/etaf-compiler.el`、`lisp/etaf-reactive.el`、ECSS |
| `lisp/etaf-context.el` | 继承式的 provide/inject 环境与 Theme 解析 | `lisp/etaf-reactive.el` |
| `lisp/etaf-behavior.el` | 可复用的 Behavior 包：语义属性与 setup | `lisp/etaf-reactive.el` |
| `lisp/etaf-controlled-behavior.el` | 给应用所拥有的几何用的受控 Behavior 变体 | `lisp/etaf-behavior.el` |
| `lisp/etaf-observer.el` | 作用域限于一次动态操作的观察口 | — |
| `lisp/etaf-txn.el` | 保留 Runtime 记录、扩展槽、动态求值状态与回滚事务日志 | `lisp/etaf-view.el`、`lisp/etaf-component.el`、`lisp/etaf-reactive.el`、`lisp/etaf-context.el`、`lisp/etaf-observer.el`、`lisp/etaf-behavior.el`、Ebox |
| `lisp/etaf-host-bridge.el` | Host 属性解析、Theme 与样式应用、Ebox 节点桥接与 Host 查询 | `lisp/etaf-txn.el`、Ebox |
| `lisp/etaf-reconcile.el` | 段树构建、分支与键控列表修补、槽位、组件实例与释放 | `lisp/etaf-txn.el`、`lisp/etaf-host-bridge.el` |
| `lisp/etaf-presentation.el` | Host 呈现层、树内省、Runtime 元数据与命名根浮层 | `lisp/etaf-txn.el`、`lisp/etaf-host-bridge.el`、`lisp/etaf-reconcile.el` |
| `lisp/etaf-runtime.el` | 根挂载、提交生命周期、渲染器注册表、header-line 仲裁、粘性 Host、观察与视口适配 | `lisp/etaf-txn.el`、`lisp/etaf-host-bridge.el`、`lisp/etaf-reconcile.el`、`lisp/etaf-presentation.el` |
| `lisp/etaf-error-boundary.el` | 声明式 `etaf-error-boundary` 错误边界隔离、捕获与重置恢复 | `lisp/etaf-view.el`、`lisp/etaf-component.el`、`lisp/etaf-reactive.el`、`lisp/etaf-runtime.el` |
| `lisp/etaf-portal.el` | 统一声明式 `etaf-portal`（`in-buffer`、`child-frame`、`header-line`）与可插拔宿主注册表（`child-frame`、`pip-frame`） | `lisp/etaf-reactive.el`、`lisp/etaf-view.el`、`lisp/etaf-component.el`、`lisp/etaf-context.el`、`lisp/etaf-runtime.el`、`lisp/etaf-presentation.el`、`lisp/etaf-measure.el` |
| `lisp/etaf-events.el` | 进入 Host 回调的 Runtime 事件、焦点与激活入口 | `lisp/etaf-runtime.el`、`lisp/etaf-error-boundary.el`、`lisp/etaf-reactive.el`、Ebox |
| `lisp/etaf-keys.el` | 作用域编译键表栈、临时键表、关闭仲裁与键层扩展端口 | `lisp/etaf-runtime.el`、`lisp/etaf-error-boundary.el`、`lisp/etaf-events.el`、`lisp/etaf-reactive.el`、Ebox |
| `lisp/etaf-viewport.el` | 嵌套视口 region 与浮层同步钩子 | `lisp/etaf-runtime.el`、`lisp/etaf-component.el`、`lisp/etaf-events.el` |
| `lisp/etaf-performance.el` | 可选的性能记录器 | `lisp/etaf-runtime.el` |
| `lisp/etaf-inspect.el` | 按需 Runtime 内省、实时绑定调试与自定义预览/绑定格式化钩子 | `lisp/etaf-view.el`、`lisp/etaf-component.el`、`lisp/etaf-reactive.el`、`lisp/etaf-context.el`、`lisp/etaf-runtime.el`、`lisp/etaf-events.el`、`lisp/etaf-keys.el`、Ebox |

Runtime 按职责拆分为五个内聚模块（`lisp/etaf-txn.el`、`lisp/etaf-host-bridge.el`、`lisp/etaf-reconcile.el`、`lisp/etaf-presentation.el`、`lisp/etaf-runtime.el`）；每个能力模块都 require Runtime，而 Runtime 不 require 其中任何一个，使键位、视口 region、内省与性能记录器保持清晰分层。

## ETAF 中的动画、数据、外壳、GPU、主题与浮动面板模块

<!-- index: etaf-animation.el; etaf-store.el; etaf-db-conn.el; etaf-app.el; etaf-gpu-backend.el; etaf-posframe-pool.el -->

ETAF 在同一 `etaf` 包内把高层子系统直接构建在 Runtime 模块之上，涵盖时间驱动动画、异步数据与路径级状态仓库、SQLite 持久化、应用 buffer 外壳与键盘导航界面、双主题与无样式宿主原语、独占 GPU 绘制目标渲染器，以及浮动子框面板。

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/etaf-animation.el` | 共享动画时钟、缓动曲线、弹簧物理、色彩插值与时间驱动 ref | `lisp/etaf-reactive.el` |
| `lisp/etaf-async.el` | 供 Data Controller 使用的异步操作生命周期 | `lisp/etaf-reactive.el` |
| `lisp/etaf-data-source.el` | 基于能力的 Data Source（`etaf-data-source`、`etaf-data-memory-source`）与同步页面准备 | `lisp/etaf-async.el` |
| `lisp/etaf-data-controller.el` | 响应式 Data Controller、分页、选择与提交和解 | `lisp/etaf-async.el`、`lisp/etaf-data-source.el` |
| `lisp/etaf-store.el` | 路径级细粒度响应式 store | `lisp/etaf-reactive.el` |
| `lisp/etaf-process.el` | 为命令行后端运行到结束的子进程 | `lisp/etaf-reactive.el` |
| `lisp/etaf-cli-service.el` | 可复用的异步 JSON CLI 服务句柄，含包根目录查找、按键覆写取消与 scope 释放 | `lisp/etaf-process.el` |
| `lisp/etaf-list-cache.el` | stale-while-revalidate 列表缓存 | — |
| `lisp/etaf-db-conn.el` | 错误条件、SQL 标识符校验与持久 WAL SQLite 连接池 | Emacs 的 `sqlite` 支持 |
| `lisp/etaf-db-schema.el` | 多表 schema、复合主键、二级索引、FTS5 同步触发器与 `PRAGMA user_version` 迁移 | `lisp/etaf-db-conn.el`、Emacs 的 `sqlite` 支持 |
| `lisp/etaf-db-query.el` | 嵌套 `SAVEPOINT` 事务、结构化 `:where` AST 编译器、CRUD、FTS5 检索与参数化原生 SQL | `lisp/etaf-db-conn.el`、`lisp/etaf-db-schema.el`、Emacs 的 `sqlite` 支持 |
| `lisp/etaf-db-store.el` | 单表 SQLite Data Source 描述符（`etaf-db-source`）与池化表数据源适配器（`etaf-db-table-source`） | `lisp/etaf-data-source.el`、`lisp/etaf-db-conn.el`、`lisp/etaf-db-schema.el`、`lisp/etaf-db-query.el` |
| `lisp/etaf-color.el` | 色彩解析、WCAG 相对亮度与悬停态颜色派生 | — |
| `lisp/etaf-host-theme.el` | 宿主自适应语义调色板、Theme token、ECSS 变量与响应式主题 ref | `lisp/etaf-color.el`、`lisp/etaf-context.el` |
| `lisp/etaf-dual-theme.el` | 亮/暗成对双主题家族与按应用主题解析引擎 | `lisp/etaf-host-theme.el` |
| `lisp/etaf-svg.el` | 图标、媒体与精灵舞台共享的 SVG 解析辅助 | — |
| `lisp/etaf-drop.el` | 拖拽落点预览目标（`etaf-drop-zone`） | `lisp/etaf-runtime.el` |
| `lisp/etaf-field.el` | 无样式交互文本输入原语（`etaf-text-input`） | `lisp/etaf-runtime.el`、Ebox |
| `lisp/etaf-editor.el` | 内嵌原生编辑器辅助（`etaf-editor-mode`） | — |
| `lisp/etaf-tile-grid.el` | 瓦片网格宿主原语（`etaf-tile-grid`） | `lisp/etaf-runtime.el` |
| `lisp/etaf-svg-stage.el` | 瓦片网格之上的脏格 SVG 精灵舞台（`etaf-svg-stage`） | `lisp/etaf-svg.el`、`lisp/etaf-tile-grid.el` |
| `lisp/etaf-text-grid.el` | 字符格文本网格宿主原语（`etaf-text-grid`） | `lisp/etaf-runtime.el` |
| `lisp/etaf-canvas.el` | GPU 画布桥接（`etaf-canvas`），运行时软探测 `egfx` | `lisp/etaf-runtime.el` |
| `lisp/etaf-app.el` | 应用缓冲区：画布、主题 face、适配、声明式注册表与单次关闭 | Ebox、`lisp/etaf-runtime.el` |
| `lisp/etaf-activity.el` | 跨应用实时活动与通知协议 | `lisp/etaf-reactive.el` |
| `lisp/etaf-pane.el` | 命名工作区窗格、活动窗格记忆与 Tab 循环切换 | Ebox、`lisp/etaf-runtime.el` |
| `lisp/etaf-keys-palette.el` | 键表内省、统一命令面板与冲突检查 | Ebox、`lisp/etaf-keys.el`、`lisp/etaf-pane.el` |
| `lisp/etaf-jump.el` | 作用域内快捷跳转标签与键盘光标选区模式 | Ebox、`lisp/etaf-keys.el`、`lisp/etaf-pane.el` |
| `lisp/etaf-help.el` | 缓冲区内模态键位帮助快照与呈现契约 | Ebox、`lisp/etaf-pane.el`、`lisp/etaf-keys-palette.el` |
| `lisp/etaf-shell-key-help.el` | 可搜索的模态键位帮助界面（`etaf-key-help`） | `lisp/etaf-help.el`、`lisp/etaf-keys-palette.el` |
| `lisp/etaf-gpu-backend.el` | 把 Ebox 布局桥接到 `egfx` 的独占 GPU 绘制后端，经 `etaf-register-renderer` 注册 `gpu` 与 `gpu-mock` | Ebox、`lisp/etaf-runtime.el` |
| `lisp/etaf-posframe-options.el` | 浮动面板配置选项、默认值与几何辅助函数 | `lisp/etaf-runtime.el`、可选 Posframe |
| `lisp/etaf-posframe-pool.el` | 共享图形子 frame 复用池（经 `etaf-portal-register-host` 注册 `pip-frame` Portal 宿主）与主题派生 | `lisp/etaf-posframe-options.el` |
| `lisp/etaf-posframe-chrome.el` | 浮动面板外框、边框绘制与焦点/悬停样式 | `lisp/etaf-posframe-pool.el` |
| `lisp/etaf-posframe-layout.el` | 实时缩放、锚点与偏移落位、堆叠与拖拽 | `lisp/etaf-posframe-chrome.el` |
| `lisp/etaf-posframe-panel.el` | 浮动面板生命周期、挂载与刷新协调 | `lisp/etaf-posframe-layout.el` |
| `lisp/etaf-posframe-app.el` | 按键转发、焦点循环与浮动应用注册表 | `lisp/etaf-posframe-panel.el` |
| `lisp/etaf-posframe-modal.el` | 经 `etaf-portal-register-host` 注册到 `child-frame` 的居中模态子 frame 宿主 | `lisp/etaf-posframe-app.el` |

## `etaf-media` 的模块

<!-- index: etaf-media; etaf-media-video.el; etaf-media-controls.el -->

原生音视频播放、媒体探测、悬浮画中画、两档全屏、可复用视频观看工作台（`etaf-media-watch-*`）与媒体 UI 组件（`etaf-media-viewer`、`etaf-media-open`、`etaf-media-card`）集中在直接构建于 `etaf` 与 `ebox` 之上的 `etaf-media` 中，无需依赖 `etaf-ui`，将多媒体子进程与平台 C/Objective-C 动态模块隔离在 `etaf` 与 `etaf-ui` 之外。

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `etaf-media/lisp/etaf-media-source.el` | 视频源归一化、`ffprobe` 元数据探测与帧过滤 | — |
| `etaf-media/lisp/etaf-media-mpv-gpu.el` | 原生 `libmpv` 动态模块加载器与 `egfx` 硬件 GPU 视频表面桥接 | `etaf-media-source.el` |
| `etaf-media/lisp/etaf-media-probe.el` | 统一媒体探测（`image`/`animation`/`video`/`audio`）、纯 Elisp 文件头尺寸读取与等比网格适配 | ETAF、`etaf-media-source.el` |
| `etaf-media/lisp/etaf-media-artwork.el` | 异步音频标签与封面提取及本地视频首帧 JPEG 封面缓存 | ETAF、`etaf-media-source.el`、`etaf-media-probe.el` |
| `etaf-media/lisp/etaf-media-audio.el` | 视频播放音频侧车与独立纯音频控制器（`libmpv` 及 `ffplay` 回退） | `etaf-media-source.el` |
| `etaf-media/lisp/etaf-media-mpv.el` | 可选跨平台 `libmpv` 播放后端与会话控制器 | `etaf-media-source.el`、`etaf-media-mpv-gpu.el` |
| `etaf-media/lisp/etaf-media-session.el` | 无头 `ffmpeg`/`ffplay` 播放会话：帧生产者、音频侧车与显示定时器 | `etaf-media-source.el`、`etaf-media-audio.el` |
| `etaf-media/lisp/etaf-media-anim-decode.el` | 动图状态、行切片、图像缓存回收与就地帧呈现 | ETAF、`etaf-media-probe.el`、`etaf-media-mpv.el` |
| `etaf-media/lisp/etaf-media-anim-backends.el` | 供 `etaf-animated-image` 使用的 GPU、有界 LRU 磁盘 PNG 缓存与 `libmpv` TIFF 环解码后端 | ETAF、`etaf-media-mpv.el`、`etaf-media-anim-decode.el` |
| `etaf-media/lisp/etaf-media-animation.el` | `etaf-animated-image` 动图组件（GIF/WebP 播放、视口/遮挡门控与句柄控制） | ETAF、`etaf-media-probe.el`、`etaf-media-mpv.el`、`etaf-media-anim-decode.el`、`etaf-media-anim-backends.el` |
| `etaf-media/lisp/etaf-media-video-render.el` | 视频实例状态、尺寸换算、ASCII/半块/图像/Kitty 帧渲染与图像缓存回收 | Ebox、ETAF、`etaf-media-source.el`、`etaf-media-mpv.el`、`etaf-media-session.el` |
| `etaf-media/lisp/etaf-media-video.el` | `etaf-video` 组件、句柄表与 `etaf-overlay-sync-functions` 注册 | Ebox、ETAF、`etaf-media-source.el`、`etaf-media-probe.el`、`etaf-media-audio.el`、`etaf-media-mpv.el`、`etaf-media-session.el`、`etaf-media-animation.el`、`etaf-media-video-render.el` |
| `etaf-media/lisp/etaf-media-pip.el` | 悬浮画中画宿主（`etaf-pip-*`），将图形子 frame 委托给 `pip-frame` Portal 宿主 | Ebox、ETAF |
| `etaf-media/lisp/etaf-media-fullscreen.el` | 窗口级与系统帧级两档响应式全屏生命周期（`etaf-fullscreen-*`） | Ebox、ETAF |
| `etaf-media/lisp/etaf-media-controls.el` | 不依赖 `etaf-ui` 的轻量播控按钮、图标字形与进度条原语 | ETAF |
| `etaf-media/lisp/etaf-media-viewer-theme.el` | 查看器调色板解析、Theme token 辅助、缩放几何与正在播放音频舞台卡片 | ETAF、`etaf-media-controls.el`、`etaf-media-probe.el`、`etaf-media-artwork.el`、`etaf-media-video.el` |
| `etaf-media/lisp/etaf-media-viewer.el` | 打开态媒体查看器面板，管理快捷键、缩放、播放轮询与播控栏 | ETAF、`etaf-media-controls.el`、`etaf-media-probe.el`、`etaf-media-artwork.el`、`etaf-media-audio.el`、`etaf-media-animation.el`、`etaf-media-video.el`、`etaf-media-viewer-theme.el` |
| `etaf-media/lisp/etaf-media-browser.el` | 子 frame 传送门投影、`etaf-media-viewer` 组件与独立媒体浏览器（`etaf-media-open`） | ETAF、`etaf-media-probe.el`、`etaf-media-artwork.el`、`etaf-media-viewer-theme.el`、`etaf-media-viewer.el` |
| `etaf-media/lisp/etaf-media-card-parts.el` | `etaf-media-card` 的边框内边距度量、SVG 视频封面合成、控制坞按钮与音频/占位子组件 | ETAF、`etaf-media-controls.el`、`etaf-media-probe.el`、`etaf-media-artwork.el`、`etaf-media-viewer-theme.el` |
| `etaf-media/lisp/etaf-media-card.el` | 统一行内媒体卡片（`etaf-media-card`），覆盖静图、GIF/WebP、行内视频与音频 | ETAF、`etaf-media-controls.el`、`etaf-media-probe.el`、`etaf-media-artwork.el`、`etaf-media-audio.el`、`etaf-media-animation.el`、`etaf-media-video.el`、`etaf-media-viewer-theme.el`、`etaf-media-viewer.el`、`etaf-media-browser.el`、`etaf-media-card-parts.el` |
| `etaf-media/lisp/etaf-media-workbench.el` | 可复用 4 Hz Retained-HUD 视频观看控制器（`etaf-media-watch-*`）、播控动作、全屏/画中画编排与标准键位 | ETAF、`etaf-media-video.el`、`etaf-media-pip.el`、`etaf-media-fullscreen.el`、`etaf-media-viewer-theme.el` |
| `etaf-media/lisp/etaf-media-workbench-views.el` | 响应式观看播控栏（`etaf-media-watch-hud`）、全屏影院顶栏（`etaf-media-watch-topbar`）与视频舞台（`etaf-media-watch-stage`） | ETAF、`etaf-media-controls.el`、`etaf-media-video.el`、`etaf-media-viewer-theme.el`、`etaf-media-workbench.el` |

## EKP 的模块

<!-- index: ekp-params.el; ekp-hyphen.el; ekp-utils.el; ekp-policy.el; ekp-para.el; ekp-dp.el; ekp-layout.el; ekp-project.el; ekp-live.el; ekp-buffer.el -->

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/ekp-hyphen.el` | Liang 断字模式与字典 | — |
| `lisp/ekp-dp.el` | Knuth–Plass 动态规划与 C 动态模块桥 | `lisp/ekp-params.el`、`lisp/ekp-utils.el`、`lisp/ekp-para.el` |
| `lisp/ekp-layout.el` | 语义布局方案与字符串两端对齐渲染 | `lisp/ekp-params.el`、`lisp/ekp-policy.el`、`lisp/ekp-para.el`、`lisp/ekp-dp.el` |
| `lisp/ekp-live.el` | 实时编辑增量事务与局部投影 | `lisp/ekp-params.el`、`lisp/ekp-utils.el`、`lisp/ekp-policy.el`、`lisp/ekp-dp.el`、`lisp/ekp-layout.el`、`lisp/ekp-project.el` |


## 组件目录与文档包

<!-- index: etaf-ui; etaf-doc; 组件族 -->

组件目录（`etaf-ui`）是纯构建在 `etaf` 之上的零特权库，按组件族划分。多数族构建在 primitives 模块上，primitives 拥有标签、徽章、分隔线、键帽等原子控件与共享辅助；按钮、容器、状态、数据展示、图标、输入、选择、浮层、表格与导航各族架在它上面，日期、树、二维码、图表与 reactions 模块再组合这些族。共享文档包（`etaf-doc`）直接分层构建在 `etaf` 之上，无需依赖 `etaf-ui`，提供 frontmatter、源码跨度溯源、Markdown 解析与渲染、代码高亮、缓存、QuickJS 排版、活文档资产、共享容器视图与编辑类组件。

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| `lisp/etaf-ui-style.el` | 共享组件库样式辅助与组件主题 token 默认值 | ETAF |
| `lisp/etaf-ui-primitives.el` | 原子目录辅助与 `etaf-ui-label`、`etaf-ui-badge`、`etaf-ui-tag`、`etaf-ui-divider`、`etaf-ui-kbd`、`etaf-ui-check-mark`、`etaf-ui-keycap` | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-button.el` | `etaf-ui-button` 与 `etaf-ui-segmented` 操作控件 | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-containers.el` | 带标题表面容器（`etaf-ui-panel`、`etaf-ui-card`） | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-status.el` | 状态、进度与加载反馈（`etaf-ui-progress`、`etaf-ui-alert`、`etaf-ui-empty`、`etaf-ui-skeleton`、`etaf-ui-spinner`） | ETAF、`lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-data-display.el` | 统计指标、头像与时间轴展示（`etaf-ui-statistic`、`etaf-ui-avatar`、`etaf-ui-timeline`） | ETAF、`lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-edge.el` | 边框承载标签的面板、标签页与下划线输入域（`etaf-ui-edge-panel`、`etaf-ui-edge-tabs`、`etaf-ui-underline-field`） | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-workspace-bars.el` | 单行工作区栏部件：日志列表与状态栏（`etaf-ui-log`、`etaf-ui-status-bar`） | `lisp/etaf-ui-style.el` |
| `lisp/etaf-ui-icon.el` | `etaf-ui-icon` 与图标集 | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-selection.el` | 复选框、单选、开关、滑块与范围控件 | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-input.el` | 菜单、下拉选择与数字输入 | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-field.el` | 基于 `etaf-text-input` 的样式化搜索框（`etaf-ui-search-field`） | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-input.el`、`lisp/etaf-ui-icon.el` |
| `lisp/etaf-ui-surface.el` | popover、dialog、tooltip、toast、dropdown menu、context menu 与 drawer | ETAF、`lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el`、`lisp/etaf-ui-input.el`、`lisp/etaf-ui-icon.el` |
| `lisp/etaf-ui-navigation.el` | tabs、accordion、breadcrumb、steps 与键位提示栏 | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-virtual-list.el` | 窗口化虚拟滚动列表（`etaf-ui-virtual-list`） | `lisp/etaf-ui-primitives.el`、ETAF |
| `lisp/etaf-ui-table.el` | table 与 list | `lisp/etaf-ui-primitives.el` |
| `lisp/etaf-ui-data.el` | data grid 与 pagination | ETAF、`lisp/etaf-ui-table.el` |
| `lisp/etaf-ui-date.el` | 日期选择器与日历（`etaf-ui-date-picker`、`etaf-ui-calendar`） | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el`、`lisp/etaf-ui-input.el`、`lisp/etaf-ui-field.el` |
| `lisp/etaf-ui-tree.el` | 树与命令面板（`etaf-ui-tree`、`etaf-ui-command-palette`） | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el`、`lisp/etaf-ui-surface.el`、`lisp/etaf-ui-table.el` |
| `lisp/etaf-ui-qr.el` | 二维码绘制与扫码登录浮层（`etaf-ui-qr-login`） | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-surface.el`、ETAF |
| `lisp/etaf-ui-reactions.el` | reactions | `lisp/etaf-ui-surface.el`、`lisp/etaf-ui-icon.el` |
| `lisp/etaf-ui-window.el` | window chrome、window controls、resizable panel 与 pane resizer | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-button.el` |
| `lisp/etaf-ui-cell-line.el` | 带 Ebox 风格边框的单 Host 单元行绘制器（`etaf-ui-cell-line`） | — |
| `lisp/etaf-ui-sheet.el` | 带选区与原地编辑的可滚动单元格表（`etaf-ui-sheet`） | `lisp/etaf-ui-primitives.el`、`lisp/etaf-ui-cell-line.el`、`lisp/etaf-ui-field.el` |
| `lisp/etaf-ui-chart.el` | 自适应主题的 GPU 矢量图表（`etaf-ui-chart`）及 sparkline 回退 | ETAF、`lisp/etaf-ui-primitives.el` |
| `etaf-doc/lisp/etaf-doc-frontmatter.el` | 保序 YAML frontmatter 分离器、类型化解析器、补丁器与序列化器 | — |
| `etaf-doc/lisp/etaf-doc-span.el` | 源码字符跨度溯源标记、O(1) 查找与 AST 偏移量平移 | — |
| `etaf-doc/lisp/etaf-doc-markdown-syntax.el` | Markdown 方言、特性表、块识别器、表情/上下标表与纯文本 TeX 公式格式化 | — |
| `etaf-doc/lisp/etaf-doc-markdown-inline.el` | 行内 Markdown 解析器与扩展识别器（记录 `:source-span` 溯源） | `etaf-doc-markdown-syntax.el` |
| `etaf-doc/lisp/etaf-doc-markdown-parse.el` | 纯 Elisp Markdown 块级解析器与文档装配 | `etaf-doc-frontmatter.el`、`etaf-doc-markdown-syntax.el`、`etaf-doc-markdown-inline.el` |
| `etaf-doc/lisp/etaf-doc-highlight-lex.el` | 零依赖轻量词法高亮回退与 Shell 命令行增强器 | — |
| `etaf-doc/lisp/etaf-doc-highlight.el` | 带缓存的 Emacs major-mode font-lock 代码着色与词法回退 | `etaf-doc-highlight-lex.el` |
| `etaf-doc/lisp/etaf-doc-markdown-inline-view.el` | 行内 Markdown View 渲染、调色板辅助、HTML 媒体解析与跨度标记 | ETAF、`etaf-doc-markdown-parse.el`、`etaf-doc-span.el` |
| `etaf-doc/lisp/etaf-doc-markdown-code.el` | 围栏与缩进代码块渲染、行标注与可折叠代码块 | ETAF、`etaf-doc-highlight.el`、`etaf-doc-span.el`、`etaf-doc-markdown-inline-view.el` |
| `etaf-doc/lisp/etaf-doc-markdown-table.el` | GFM 管道表格布局、窄屏堆叠卡片与原始 HTML 块渲染 | ETAF、`etaf-doc-span.el`、`etaf-doc-markdown-inline-view.el` |
| `etaf-doc/lisp/etaf-doc-markdown.el` | 块级 Markdown View 渲染门面 | ETAF、`etaf-doc-markdown-parse.el`、`etaf-doc-highlight.el`、`etaf-doc-span.el`、`etaf-doc-markdown-inline-view.el`、`etaf-doc-markdown-code.el`、`etaf-doc-markdown-table.el` |
| `etaf-doc/lisp/etaf-doc-theme.el` | 精选阅读调色板（`dark`、`light`、`sepia`）、宿主 face 推导与书刊显示辅助 | ETAF |
| `etaf-doc/lisp/etaf-doc-cache.el` | 有界 LRU 磁盘缓存清理与异步远程 HTTP(S) 图片缓存 | ETAF |
| `etaf-doc/lisp/etaf-doc-qrcode.el` | 异步 `qrencode` 二维码 PNG 生成与缓存 | ETAF、`etaf-doc-cache.el` |
| `etaf-doc/lisp/etaf-doc-typeset.el` | 共享 QuickJS + Pele + MathJax 原生后台线程（`native/etaf-doc-typeset-native`）与像素网格换算 | ETAF、`etaf-doc-cache.el` |
| `etaf-doc/lisp/etaf-doc-assets.el` | 工作区沙箱文件切片、符号内省、目录树与异步 VCS 日志/差异 | ETAF |
| `etaf-doc/lisp/etaf-doc-protocol.el` | 文档属性类型转换与校验、节点注册表与扩展目录加载器 | — |
| `etaf-doc/lisp/etaf-doc-components.el` | 符号化部件组件注册表（`etaf-doc-widget-components`、`etaf-doc-register-widget-component`） | ETAF |
| `etaf-doc/lisp/etaf-doc-widgets.el` | 共享编辑类基础组件（按钮、胶囊、状态徽章、提示条、进度条、折线图、源码卡、LCS 差异） | ETAF |
| `etaf-doc/lisp/etaf-doc-ctx.el` | 文档渲染上下文适配器（`etaf-doc-ctx-make`）与 Ebox 间距/尺寸辅助 | ETAF、`etaf-doc-span.el`、`etaf-doc-widgets.el` |
| `etaf-doc/lisp/etaf-doc-table.el` | 统一的可排序、可复制与高亮表格渲染器（`etaf-doc-table-view`） | ETAF、`etaf-doc-widgets.el` |
| `etaf-doc/lisp/etaf-doc-outline.el` | 共享独立目录大纲侧窗组件与生命周期控制器 | ETAF |
| `etaf-doc/lisp/etaf-doc-live.el` | 实时预览 `filenotify` 中心、帧合并重绘调度器、跟随滚动与非破坏性分屏控制器 | — |
| `etaf-doc/lisp/etaf-doc-nodes-layout.el` | 共享布局与外观容器视图（box、card、columns、callout、details、align、window、panel、form、log、statusbar） | ETAF、`etaf-doc-ctx.el`、`etaf-doc-components.el` |
| `etaf-doc/lisp/etaf-doc-nodes-collections.el` | 共享集合与指标容器视图（sparkline、steps、timeline、stats、field 卡片/列表、file-tree、chat） | ETAF、`etaf-doc-ctx.el`、`etaf-doc-components.el` |
| `etaf-doc/lisp/etaf-doc-nodes-interactive.el` | 共享交互与展板容器视图（tabs、accordion、swiper、code-tree、home-box、link-card、qrcode） | ETAF、`etaf-doc-ctx.el`、`etaf-doc-components.el` |
| `etaf-doc/lisp/etaf-doc-widgets-viz.el` | 共享可视化与结构组件（图表、进度组、快捷键表、面包屑） | ETAF、`etaf-doc-ctx.el`、`etaf-doc-widgets.el`、`etaf-doc-components.el` |
| `etaf-doc/lisp/etaf-doc-widgets-live.el` | 共享对比与活文档组件（diff、pros-cons、demo、include、code-ref、symbol、project-tree、git-log、git-diff、run） | ETAF、`etaf-doc-ctx.el`、`etaf-doc-widgets.el`、`etaf-doc-components.el` |

目录里需要引擎度量事实的三处辅助——给 surface 或 field 定尺寸用的视口大小、field 必须转发的输入命令、selection 辅助比较用的像素宽——都从 Ebox 公共的视口与度量接口读该事实，而不是复制度量。其余所有目录依赖都指向 ETAF。

## 让这张图保持准确

<!-- index: 模块地图; 架构文档 -->

这张图是描述性的。受支持的接口仍然是各入口文件 Commentary 里的那些，[公共接口](ecosystem-and-layers.md#公共接口)一节定义了这对消费者意味着什么。当一个包新增、拆分、合并或移动模块时，同一次交付要更新本章与该包的 `docs/architecture.md`，因为两者从不同读者的角度描述同一份划分：本章是生态全局的一瞥，包文档是单个包的理由。
