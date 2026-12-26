<h1 align="center"><img src="design/etaf-logo.svg" alt="ETAF — Emacs 文本应用框架" width="480"></h1>

ETAF 在独立的 [Ebox](https://github.com/emacs-taf/etaf/tree/main/packages/ebox) 布局与渲染引擎上，使用可复用的 Component 构建文本应用。

## 安装

在 Emacs 29.1 或更新版本中执行以下代码一次，选择框架或组件画廊。package.el 自动安装依赖，不需要 Git、Python 或系统编译器，也不替换现有配置。

```elisp
;;; -*- lexical-binding: t; -*-
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(call-interactively #'etaf-install)
```

以后用 `M-x etaf-install` 离线重开已安装的目标，用 `M-x etaf-install-doctor` 检查能力。通过 `M-x list-packages` 更新或卸载包；更新或安装失败后先重启。同一依赖不要混用包安装与源码加载路径。详见[安装与恢复](https://etaf.top/zh-cn/introduction/#安装)。

## 第一个 View

从 `etaf-view` 和 `etaf-mount` 开始。`(name :property value ... child ...)` 中属性在前、子节点在后，属性值是普通 Elisp。求值下面完整例子，切换到 `*etaf-hello*`，即可激活 “Say hello”：

<!-- etaf-example: hello -->
```elisp
;;; -*- lexical-binding: t; -*-
(require 'etaf)

(etaf-mount
 "*etaf-hello*"
 (etaf-view
  (column
    (text :font-weight 'bold "Hello")
    (box :ref 'hello :role 'button :tab-index 0
         :on-press (lambda () (message "Hello ETAF"))
      "Say hello"))))
```

Component 通过声明的 props 接收业务输入，通过 slot 接收内容。调用时使用 `etaf-define-component` 中的准确名称，注册表不会自动生成 alias。`(expr FORM)` 执行一个子节点表达式：结构位置可以返回 nil、字符串、typed Host 或 Component View，或这些值组成的 proper sequence；`text` 内的表达式必须返回字符串。

<!-- etaf-example: card -->
```elisp
;;; -*- lexical-binding: t; -*-
(require 'etaf)

(etaf-define-component demo-card (&key title)
  :view
  (column
    (text :font-weight 'bold (expr title))
    (slot)
    (slot :name 'footer)))

(etaf-mount
 "*etaf-card*"
 (etaf-view
  (demo-card :title "Account"
    (text "Connected")
    (slot :name 'footer (text "Footer")))))
```

用 `:bindings` 为每个保留实例初始化一次命名状态，视图与回调直接使用这些句柄。需要生命周期工作时再增加 `:setup`；程序构造视图仍可使用 `:render` 与 `etaf-node`。

<!-- etaf-example: counter -->
```elisp
;;; -*- lexical-binding: t; -*-
(require 'etaf)

(etaf-define-component demo-counter ()
  :bindings ((count (etaf-ref 0)))
  :view
  (column
    (text (expr (format "Count: %d" (etaf-value count))))
    (box :role 'button :tab-index 0
         :on-press (lambda () (cl-incf (etaf-value count)))
      "Increment")))

(etaf-mount "*etaf-counter*" (etaf-view (demo-counter)))
```

把 `etaf-value` 放在需要更新的属性或 `expr` 内，保留局部更新边界。事件回调直接捕获命名句柄和该次渲染的词法 props。可复用应用代码放进启用 lexical-binding 的 `.el` 文件。程序化构造 View 时也可使用 `etaf-node`。Context、Data 和 Behavior 按需使用。

加载 `(require 'etaf-ui)` 后，使用 `etaf-button` 等准确目录名称。Core 不加载 `.etaf` 文件；Playground 将它们作为 inert 结构，由其显式的 companion 注册入口管理可执行 Elisp。

## 性能记录面板

ETAF 提供一个独立、按需加载、与具体应用无关的性能记录器。它消费 Runtime 公共 observer 报告，不使用 advice 或私有跨包探针。Event、mount、flush 和 unmount 等 Runtime operation 会自动记录；同一 operation 内的 Ebox layout 与 buffer 发布、Data 和 SQLite 等 provider 阶段按 sequence 关联到同一条记录。

```elisp
(require 'etaf)
;; 在已挂载 ETAF Runtime 的 buffer 中：
(etaf-performance-mode 1)
;; 正常操作任意已挂载的 ETAF 应用。
(etaf-performance-show)
```

交互采集时先执行 `M-x etaf-performance-clear`，复现一组操作后，在面板按 `c`（或执行 `M-x etaf-performance-copy-report`）即可把完整报告复制到剪贴板；按 `w`（或执行 `M-x etaf-performance-export`）可保存为 `.eld` 文件。报告包含 Emacs/显示环境、电源来源、低功耗模式、native JIT 状态、系统负载、分组 p50/p95/max、每次 operation、GC 增量和有序 provider 阶段；面板 header 也显示同一环境信息，避免把整机降频误判成某个包的热点。

`*ETAF Performance*` 面板会显示 operation ID、revision 变化、总耗时、GC 增量，以及 flat provider 阶段的顺序和各自耗时。provider 阶段可能重叠，因此不会伪装成 exclusive/self 时间。记录数量由 `etaf-performance-max-records` 限制；关闭 mode 只会解除当前 Runtime 的 observer，不修改任何函数。`etaf-performance-summary` 会按需计算 operation 的 p50/p95/max，`etaf-performance-operation-stage-summary` 则按 provider category 汇总单次 operation 的 flat 阶段。`etaf-performance-records` 返回 operation/stage 的防御性副本，调用方修改返回值不会改写已保留的历史。向 `etaf-performance-records` 传入 observer 报告中的数字 runtime ID，可以隔离同名 buffer 重建前后的记录。summary/report 函数省略参数时读取全部历史，显式传入 `nil` 时保持空结果。导出的环境是生成报告时的状态，不是每次历史操作的状态；同步 operation 耗时也不等于物理输入到画面呈现的延迟。逐次 GUI 条件检查使用[工作区手册](https://github.com/emacs-taf/emacs-taf/blob/main/docs/manual.md)中的 GUI 验证与性能测量入口。

没有内置公共边界的任意操作，可以使用 `etaf-performance-call-operation` 或 `etaf-performance-with-operation` 包裹；它们直接委托同一个 Runtime operation 边界，不建立第二套计时器。

## 可执行示例

[`examples/`](examples/) 目录包含五个只依赖 core 的可执行应用：保留式状态、Data Controller 所有权、时间驱动的动画、受控保留布局缩放，与纯 ETAF GPU 渲染。`make check` 会编译它们。

```elisp
(add-to-list 'load-path "/path/to/etaf/packages/etaf/examples")
(require 'etaf)
(etaf-counter-example-open)
```

## 文档

- [包手册](docs/manual.zh-CN.md) · [English Manual](docs/manual.md)
- [中文架构](docs/architecture.zh-CN.md) · [English Architecture](docs/architecture.md)
- [中文参考手册](https://etaf.top/zh-cn/introduction/) · [English Reference Manual](https://etaf.top/introduction/)
- [可执行示例](examples/)

## 同仓核心包

全部核心框架包统一维护在 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) 的 `packages/` 目录下：

| 包 | 职责 |
| --- | --- |
| [`ecss`](https://github.com/emacs-taf/etaf/tree/main/packages/ecss) | CSS 级联样式引擎：选择器、优先级、自定义属性与计算样式。 |
| [`ekp`](https://github.com/emacs-taf/etaf/tree/main/packages/ekp) | Knuth–Plass 段落断行引擎，支持可选预编译 C 动态模块。 |
| [`ebox`](https://github.com/emacs-taf/etaf/tree/main/packages/ebox) | Box / Flex / Grid 布局、渲染与增量 buffer 发布引擎。 |
| [`etaf-ui`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-ui) | 官方 UI 组件库（`etaf-ui-*`）：按钮、表单、面板、表格、导航与窗口壳。 |
| [`etaf-media`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-media) | 原生视频播放、GPU 硬件层、音频伴随与媒体卡片组件。 |
| [`etaf-doc`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-doc) | 共享 Markdown、QuickJS Mermaid/MathJax、工作区资产与书刊组件。 |
| [`etaf-ext`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-ext) | 通用扩展引擎、内置划线批注与矢量导出、扩展管理中心。 |
| [`etaf-gamekit`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-gamekit) | 游戏定义、多实例与 Godot / OpenSpiel 桥接。 |
| [`etaf-install`](https://github.com/emacs-taf/etaf/tree/main/packages/etaf-install) | 官方 `package.el` 安装器、能力诊断与原生模块管理。 |

数据控制器、SQLite 持久化（`etaf-db-*`）、动画与浮动子 frame 面板宿主（`etaf-posframe-*`）均已内置于 `etaf` 并按需懒加载，无需单独安装 `etaf-data`、`etaf-db` 或 `etaf-posframe`。

## 源码开发

源码开发时克隆 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf)，把 `packages/` 下的 `ecss`、`ebox` 与 `etaf` 加入 `load-path`。ETAF 直接声明 ECSS 依赖，以便主题解析保留延迟层叠值。ETAF 使用 Ebox 作为保留节点、布局、焦点、输入和 buffer 引擎；应用只使用 ETAF 公共 API。

```elisp
(dolist (pkg '("ecss" "ebox" "etaf"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(require 'etaf)
```

为了交互速度，每次更新后在 `ebox` 和 `etaf` 包目录中运行 `make native`。它会字节编译对应的包，并把原生代码存入你的 `eln-cache`；即使关闭了 JIT 原生编译，Emacs 也会自动用它代替字节码，无需额外配置。之后修改过的源文件在下次 `make native` 前以字节码运行。

运行完整本地门禁：

```sh
make check EMACS=/Applications/Emacs.app/Contents/MacOS/Emacs
```

核心门禁会编译实现、运行 core 与 Data 测试，并检查文档和 API 边界。还可在同级 `etaf-ui` 等包目录分别运行 `make check`；它们都不会被 core facade 自动加载。



## 开发

提交变更前运行 `make check`；`make structure-check` 用于快速检查目录、命名和引用。

[参考手册](https://etaf.top/zh-cn/introduction/) · [docs/architecture.zh-CN.md](docs/architecture.zh-CN.md) · [CHANGELOG.zh-CN.md](CHANGELOG.zh-CN.md)

`make check` 运行规范检查、编译，并依据 [tests/acceptance.json](tests/acceptance.json) 中的 `load_path` 与 `support` 配置自动发现并运行 `tests/` 下的全部 `ert-deftest` 公共验收场景。`make test` 运行同一套公共 API 测试。GUI 与性能验收使用独立入口。
