# 组合组件

目录里有三个组件存在的意义是组合既有契约而不是引入新契约。`etaf-ui-date-picker` 是目录的原生文本字段加一条日期契约，`etaf-ui-command-palette` 是裹着可选择列表的模态对话框，`etaf-ui-qr-login` 是裹着画好的代码与状态行的模态对话框。三者都受控且无状态：值、命令表或登录周期归调用方所有，组件只负责渲染与报告。[文本输入控件](ui-text-input-controls.md)定义它们所基于的字段，[浮层](ui-overlays.md)定义对话框，[导航与集合](ui-navigation-and-collections.md)定义列表，[UI 组件库总论](ui-overview.md)定义共同契约。`etaf-ui-qr-paint` 把模块行变成登录面板显示的文字代码。

## 日期选择器

<!-- index: etaf-ui-date-picker; ISO date; draft value; submit validation -->

#### Component: etaf-ui-date-picker (&key value label placeholder on-change disabled bind)

在目录的原生文本字段上渲染语义日期输入。

**参数。** VALUE 是受控值：ISO `YYYY-MM-DD` 字符串或 nil。LABEL 默认 `"Date"`。PLACEHOLDER（默认 `"YYYY-MM-DD"`）在字段为空时显示。ON-CHANGE 接收被接受的值：完整日期字符串，或字段被清空时的 nil。DISABLED 移除编辑，BIND 用可写 ref 替代 VALUE 与 ON-CHANGE，遵循 `etaf-text-input`。

**语义。** 编辑是原生、就地的，与文本字段所述完全一致。部分日期是草稿：尚未构成完整日期的击键不会被报告，上一个被接受的值保持不动。提交时会拒绝既不为空也不是完整日期的输入，报出点名标签的可读错误，而不是把它写进去。检查是形状检查——四位、两位、两位——所以形状合法但不存在的日期如 `2026-13-01` 也会被接受为值；强制日历合法性属于应用的业务规则。

**返回。** 一个 View。

**错误。** VALUE 既不是 nil 也不是 ISO `YYYY-MM-DD` 字符串时报 `error→ etaf-component-call-error`。提交非法草稿时报 `user-error`，消息含标签与期望形状，且值保持不变。

**示例。**

```elisp
(etaf-ui-date-picker :value "2026-01-15" :label "Due"
                  :on-change (lambda (date) (setq due date)))
```

**参见。** `etaf-text-input`、`etaf-ui-calendar`。

## 命令面板

<!-- index: etaf-ui-command-palette; modal list; command registry -->

#### Component: etaf-ui-command-palette (&key open title items on-select on-close)

组合模态对话框与列表，用于调用方拥有的命令选择。

**参数。** OPEN 是值、ref 或 computed。TITLE 默认 `"Command palette"`。ITEMS 遵循 `etaf-ui-list`：带唯一 `:key`、非空字符串 `:title` 与可选 `:description` 的 item plist——命令的名字是它的 title，而不是菜单标签。ON-SELECT 接收选中的键，ON-CLOSE 必需。

**语义。** 打开时，面板是宽 `(ch 56)` 的居中模态对话框，正文是一个可选择列表，默认 footer 提供关闭按钮；Escape 与 header 的 `x` 与任何对话框一样请求 ON-CLOSE。面板不拥有命令表、过滤或执行：由应用提供条目、决定键的含义并关闭对话框。

**返回。** 一个 View。

**错误。** ON-CLOSE 不是函数时报 `error→ etaf-component-call-error`；ITEMS 遵循列表自己的 item 契约。

**示例。**

```elisp
(etaf-ui-command-palette :open palette :on-close (lambda () (setf palette nil))
                      :items '((:key save :title "Save file")
                               (:key open :title "Open file"))
                      :on-select #'run-command)
```

**参见。** `etaf-ui-list`、`etaf-ui-dialog`。

## 扫码登录面板

<!-- index: etaf-ui-qr-paint; etaf-ui-qr-login; 可扫描代码; 登录面板 -->

`etaf-ui-qr-paint` 把模块行画成文字代码，`etaf-ui-qr-login` 把代码放进模态登录面板。模块行、请求周期与账号状态都归应用或其后端所有；两者都不读网络或文件。

#### Function: etaf-ui-qr-paint (rows &optional quiet)

把模块行画成可扫描的代码字符串。

**参数。** ROWS 是 `"0"` 与 `"1"` 组成的字符串列表；较短的行在末尾之后视为空白。QUIET 非 nil 时是四周留出的空白模块数；nil 使用 4。

**语义。** 两行模块共用一行文字，用半块字符拼接，所以代码在高度为宽度两倍的文字单元里仍保持方形。一对都置位的模块变成全块，只置位上半或下半的模块变成对应的半块，一对空模块变成空格。两种配色下每个字形都保持纯黑底纯白，因为扫描器需要这个对比度。模块行由调用方或其后端提供；本函数只画文字，不访问任何东西。

**返回。** 由换行分隔的文字行组成的字符串，每个字形都带黑底白字的 face。

**错误。** ROWS 不是字符串列表时报 `error→ wrong-type-argument`，数据为 `(list-of-strings ROWS)`。

**示例。**

```elisp
(etaf-ui-qr-paint '("111" "101" "111"))
```

**参见。** `etaf-ui-qr-login`。

#### Component: etaf-ui-qr-login (&key open code status hint on-close)

在调用方应用之上显示扫码登录面板。

**参数。** OPEN 是 nil、t、ref 或 computed；nil（默认）保持面板关闭，可见性归调用方所有。CODE 是可选的画好的代码字符串或 ref，通常来自 `etaf-ui-qr-paint`；nil 不显示代码。STATUS 是可选的字符串或 ref，用于传输状态或站点自己的错误。HINT 是可选字符串，说明确认步骤。ON-CLOSE 是必需的无参函数，面板隐藏时也会被调用。

**语义。** 面板组合 `etaf-ui-dialog`，所以下面的页面保留内容、只调暗一次并保持可读，面板在应用根画布中居中。把它挂成应用外壳的最后一个子节点，不要挂进单独的 buffer。在支持 SVG 的图形显示下，来自 `etaf-ui-qr-paint` 的半块字符码会自动转为按当前视口适配尺寸的清晰正方形矢量 SVG 图像，避免东亚歧义宽度块字符变形、行间字体缝隙与高二维码被裁切；纯文本终端或无 SVG 构建保留半块字符文本渲染。面板由代码决定大小：调用方画出服务返回的模块行，代码越宽或越高，面板就越高。状态行在代码上方，所以代码很高、占满可用高度时传输状态仍然可见。代码比窗口允许的高度更高时，面板保持窗口高度并滚动，所以每个控件仍然可达。Escape、标题栏关闭控件与底部取消按钮都会请求 ON-CLOSE；面板打开时被覆盖的控件保持不可操作。组件的标题、关闭标签与默认提示是固定的中文字符串（`扫码登录`、`取消` 与 `请用手机客户端扫码，并在手机上确认登录。`）；只有 HINT 可以替换。调用方拥有请求周期（取得并轮询代码、确认后重新加载）与账号状态；组件不发请求，也不要凭据。

**返回。** 打开时是一个 View；关闭时什么都不渲染。

**错误。** OPEN 不是 nil、t、ref 或 computed，CODE 或 STATUS 不是 nil、字符串或 ref，或 HINT 不是 nil 或字符串时报 `error→ etaf-component-call-error`；ON-CLOSE 缺失或不是函数时，组合出的对话框报同一个条件。

**示例。**

```elisp
(etaf-ui-qr-login :open open
                  :code (etaf-ui-qr-paint rows)
                  :status status
                  :on-close (lambda () (setf open nil)))
```

**参见。** `etaf-ui-qr-paint`、`etaf-ui-dialog`、`etaf-ref`。

## Markdown 正文渲染

<!-- index: markdown; 文档树; 调色板; 渲染回调 -->

Markdown 正文渲染把 Markdown 文本转换成普通 ETAF View，供 Markdown 预览器、手册阅读器与其他文档视图共用。它分两步：`etaf-doc-markdown-parse` 把文本解析成不带呈现事实的块树，渲染函数再把块树与一份环境 plist 变成 View。两步都是纯函数，不拥有缓冲区、运行时状态或文件，所以同一代码路径既服务离屏测试，也服务已挂载的 Component。

#### Function: etaf-doc-markdown-parse (text &optional flavor)

把 Markdown 文本解析为文档 plist。

**参数。** TEXT 是 Markdown 源文本。FLAVOR 选择方言：`etaf-doc-markdown-flavors` 中的名字（默认 `gfm`）、覆盖个别扩展标志的特性 plist，或 nil 以使用 `etaf-doc-markdown-flavor`。

**语义。** 解析覆盖 CommonMark 的块与内联结构以及 GitHub 扩展：管道表格、任务列表项、删除线、裸自动链接、脚注与告警块；YAML front matter 被剥离为文档元数据。块是 plist，`:type` 为 `heading`、`paragraph`、`code-block`、`blockquote`、`list`、`table`、`thematic-break`、`html-block` 或 `footnote-def`；内联的 `:type` 为 `text`、`code`、`emph`、`strong`、`strike`、`link`、`image`、`autolink`、`footnote-ref`、`html` 或 `break`。块树不携带呈现事实：样式与 ETAF 节点的选择属于渲染函数。标题获得稳定且唯一的锚点；链接引用定义与脚注定义在块读取时收集，再解析进内联节点。解析是纯 Elisp，不读缓冲区、文件或网络。

**返回。** 文档 plist：`:meta`（front matter alist）、`:title`、`:children`（带标题锚点的顶层块；每个顶层块另带 `:begin` 与 `:end`，即它在 TEXT 中的半开字符区间，供调用方把一次编辑映射回它所在的块）、`:outline`（按文档顺序的 `(LEVEL TEXT ID)`）、`:footnotes`（含 `:label`、`:number` 与 `:children`）与 `:features`（解析出的扩展 plist）。

**错误。** 未知方言名报 `error→ etaf-doc-markdown-error`。

**示例。**

```elisp
(etaf-doc-markdown-parse "# 标题\n\n正文。\n")
```

**参见。** `etaf-doc-markdown-view-blocks`、`etaf-doc-markdown-flavors`。

#### Function: etaf-doc-markdown-view-block (block env)

把一个块渲染为一个 ETAF View，无可渲染内容时返回 nil。BLOCK 是 `etaf-doc-markdown-parse` 的一个顶层块，ENV 是 `etaf-doc-markdown-view-blocks` 描述的环境 plist。展开成多个 View 的块被包进一个 column，因此调用方每块拥有一个节点，可用于滚动、选中或逐块引用。

#### Function: etaf-doc-markdown-view-blocks (blocks env &optional tight)

按文档顺序返回 BLOCKS 的 View 列表，空输入返回 nil。相邻块之间隔一个空行，TIGHT 非 nil 时去掉。返回列表不带容器，调用方自行包裹；需要脚注定义时再渲染 `:footnotes` 的 View 并追加。环境 plist 的 `:palette` 必需，它是语义颜色键到颜色的 alist（`:ink`、`:muted`、`:faint`、`:heading`、`:accent`、`:accent-soft`、`:panel`、`:code-bg`（可选；行内代码与代码块有它时用它，否则回退 `:panel`）、`:border`、`:quote-bg`、`:quote-bar`、`:table-header`、`:table-stripe`、`:heading-rule`（可选；一级与二级标题下方的分隔线缺省时用 `:border`）、`:ok`、`:ok-soft`、`:warn`、`:warn-soft`、`:danger`、`:danger-soft`、`:important` 与 `:important-soft`）；每个颜色都经它读取，因此换调色板不会漏出半更新的颜色，未知键报 `error→ etaf-doc-markdown-error`。其余可选项都是回调：`:open-link` 收到链接 URL，每个渲染出的链接还以 `:accent-soft` 调色板颜色作为指针悬停底色；`:footnote-jump` 收到脚注标签；`:footnote-ref (label)` 返回挂到脚注定义盒上的宿主 `:ref` 符号；`:footnote-back (label)` 在每条脚注定义末尾追加可点击的 `↩` 返回控件；`:on-copy (kind text lines)` 在代码块复制按钮写入剪贴板后收到通知；`:render-media (kind node env)` 返回媒体的 View，KIND 为 `image`、`video`、`inline-image`、`table-image` 或 `html-media`（`table-image` 时 ENV 提供 `:table-cell` t、等于单元格内容宽度的 `:width` 与 `:table-cell-width` 以及 `:table-cell-align`），没有它时媒体退化为 alt 文本或 URL；`:render-code-block (block env)` 可为代码块返回 View，返回 nil 保留默认围栏块；`:code-link (text)` 以每个 code span 的文本调用，可返回 URL 或 (URL . HELP) cons 把该 span 变成链接，它保留代码样式，激活时用 URL 调 `:open-link`，帮助回显为 HELP 或 URL；`:alert-labels` 按种类覆盖告警标签；`:features` 是文档解析出的扩展 plist，控制告警块是否渲染为 callout；`:line-grid` 非 nil 时每一行都保持标准行高，供与其他内容并排滚动的文档使用：标题与脚注引用沿用正文字号，一级标题改用强调色，二级标题加左侧强调条，滚动时显露的行不会改变高度。没有 `:line-grid` 时，一级与二级标题在文字下方画一条 `:heading-rule` 的分隔线，标题色与正文同色的主题里也能分出层级；带语言的围栏块以一条包含语言名的标题条开始，标题条下压一条分隔线，标签因此框住整块而不是浮在第一行上；引用块的正文字用 `:muted` 上色，链接与代码保留各自设的颜色。表格整张是一个 grid：列轨道只解析一次，所有行共用同一组列边界，所以横竖都对齐，任何一行的长单元格都不会把该行挤出列线。各列按最宽单元格的内容分配宽度，并为每列保留一个不可再窄的下限：窄字符组成的一个词（单词、标识符、代码片段）整词保留，含宽字符的一段按固定上限（12 格）计入下限——中文可在字间断行，长句不必撑宽整列。较长的单元格在词边界换行。容器装不下各列下限时表格按底线上限溢出，而不是把列压到词以下。表格画外框，列与列之间、行与行之间统一画细线，表头行通过底色与加粗字重区分（不加粗表头底线，也不画正文行斑马纹）。HTML 注释渲染为空。

#### Function: etaf-doc-markdown-render (source env &optional flavor tight)

在渲染环境 ENV 中解析并渲染 Markdown SOURCE，返回单个 ETAF View（无有效块时返回 nil）。SOURCE 可为 Markdown 字符串（按可选 FLAVOR 解析）、`etaf-doc-markdown-parse` 返回的文档 plist 或块 plist 列表；ENV 可为渲染环境 plist（`:palette` 同时接受双主题调色板 plist 与语义颜色 alist）或直接传入调色板；TIGHT 非 nil 时省略块间空行。

#### Variable: etaf-doc-markdown-flavor

`etaf-doc-markdown-parse` 的默认方言。

**语义。** 显式的 FLAVOR 参数优先于它。`gfm` 启用 GitHub 扩展与 front matter，`commonmark` 只解析核心规范，特性 plist 可以逐项开关扩展。

**参见。** `etaf-doc-markdown-parse`、`etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-flavors

具名方言与它们启用的扩展标志。

**语义。** `commonmark` 是 CommonMark 核心；`gfm` 加上渲染器也视为默认的 GitHub 扩展：表格、任务列表、删除线、裸自动链接、脚注与告警块，外加 front matter（它是文档约定而非 Markdown 扩展）。`etaf` 在 `gfm` 之上再读定义列表、上下标、缩写、`$` 公式、表情短代码、`==高亮==`、`::图标::`、`:kbd[按键]` 与 `:badge[文字]`。

**参见。** `etaf-doc-markdown-parse`。

#### Function: etaf-doc-markdown-extension-p (name)

返回正在解析的文档是否启用了扩展 NAME。

**参数。** NAME 是方言 `:extensions` 列表里的一个符号，例如 `emoji` 或 `definition-list`。

**返回。** 启用时返回 t，否则返回 nil。

**语义。** 解析器扩展先用它判断自己的语法要不要运行；未启用的语法原样留作字面文本，与 CommonMark 读法一致，扩展因此能在同一份解析器里开关而不分叉。它读的是当前解析的状态，所以在解析之外调用它没有意义。

**参见。** `etaf-doc-markdown-block-extensions`、`etaf-doc-markdown-inline-extensions`、`etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-block-extensions

解析器新增的块级语法，按 （NAME RECOGNIZER） 列出。

**语义。** RECOGNIZER 接收剩余源行，认领时返回 （BLOCK . REST）；是否运行由 `etaf-doc-markdown-extension-p` 按方言的 `:extensions` 决定，未启用的语法原样留作字面文本，与 CommonMark 读法一致。新增一种块语法，就是在这里加一条识别器、再把名字加进方言，而不是为每种方言分叉一个解析器。

**参见。** `etaf-doc-markdown-inline-extensions`、`etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-inline-extensions

解析器新增的行内语法，按 （NAME TRIGGER-CHAR RECOGNIZER） 列出。

**语义。** TRIGGER-CHAR 是能开启该语法的字符，缩写这类从词字符开始的识别器为 nil。RECOGNIZER 接收 （TEXT POSITION END），认领时返回 （NODE . NEXT）。同样受 `etaf-doc-markdown-extension-p` 约束：方言没启用的行内语法永不运行，其文字保持原样。

**参见。** `etaf-doc-markdown-block-extensions`、`etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-emoji

渲染器绘制的表情短代码，按 （NAME . CHARACTER） 列出。

**语义。** 文档写 `:tada:`，页面显示对应字符；不在表里的名字保留冒号，`12:30:45` 这类时间永不当作短代码。要教渲染器更多表情就在这里加条目。

**参见。** `etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-subscript-table

`~subscript~` 片段可用的字符，按 （CHAR . SCRIPT） 列出。

**语义。** 表里没有的字符保留源拼写，所以这种写法只画出 Unicode 能表达的形态，不臆造字形。

**参见。** `etaf-doc-markdown-superscript-table`、`etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-superscript-table

`^superscript^` 片段可用的字符，按 （CHAR . SCRIPT） 列出。

**语义。** 表里没有的字符保留源拼写，所以这种写法只画出 Unicode 能表达的形态，不臆造字形。

**参见。** `etaf-doc-markdown-subscript-table`、`etaf-doc-markdown-flavors`。

#### Variable: etaf-doc-markdown-code-renderers

按围栏语言登记渲染器，形式是 （LANGUAGE . FUNCTION） 的 alist。

**语义。** FUNCTION 接收块与 ENV，返回一个 View，或返回 nil 以沿用默认渲染。需要外部程序的语言——图形语言、排版器——登记在这里，解析器因此保持纯粹；程序缺失只是意味着那个块显示源码。ENV 的 `:render-code-block` 优先于本表，调用方因此能覆盖一次而不改动这张表。

**返回。** 不适用；变量保存渲染器表。

**参见。** `etaf-doc-highlight-languages`、`etaf-doc-markdown-view-blocks`。

#### Variable: etaf-doc-highlight-languages

用 Emacs 模式为围栏代码着色的语言表，形式是 （LANGUAGE . MODE）。

**语义。** 一个语言在这里有模式条目，代码块就用该模式着色；不在表里的语言按纯文本绘制，不加载任何模式。新增语言就是加一条映射，着色仍然只在渲染时发生。

**返回。** 不适用；变量保存语言到模式的映射。

**参见。** `etaf-doc-markdown-code-renderers`、`etaf-doc-markdown-view-blocks`。

#### Variable: etaf-doc-markdown-gfm-features

GitHub Flavored Markdown 整体启用的特性 plist。

**语义。** 它是一份写全的标志清单：front matter、表格、任务列表、删除线、裸自动链接、脚注与告警块。方言各自写全自己的标志，所以日后 GFM 的变化不会悄悄改变老方言的含义；要自建方言可以从它起步。

**返回。** 不适用；变量保存特性 plist。

**参见。** `etaf-doc-markdown-flavors`、`etaf-doc-markdown-parse`。

#### Error: etaf-doc-markdown-error

Markdown 文档操作被拒绝时的条件。

**语义。** 未知方言名在解析时抛出；渲染时缺少 `:palette` 或点名调色板里没有的颜色键也在发布任何 View 之前抛出。数据是含描述字符串的列表。

**恢复。** 失败不产生半渲染的文档：解析失败没有块树，渲染失败没有 View 上屏。修正方言或补齐调色板键后重新调用。

**参见。** `etaf-doc-markdown-parse`、`etaf-doc-markdown-view-blocks`。

#### Function: etaf-doc-highlight-code (language text)

返回把 TEXT 当作 LANGUAGE 着色后的 run，无法着色时返回 nil。

**参数。** LANGUAGE 是围栏语言名，TEXT 是代码块正文。

**返回。** 覆盖 TEXT、按顺序排列的 `(:text STRING :props PLIST)` 列表，PLIST 是 Ebox 样式 plist；nil 表示整块用同一种颜色画。

**语义。** 它在临时缓冲区里用该语言自己的 major mode 处理文本，并把 `font-lock` 产出的 face 转为文本 run，让关键字、字符串、注释与数字的取色与源缓冲区一致。未安装对应 major mode 的语言会先回退到内置轻量词法扫描器，仅在语言不受支持或代码块超出大小上限时才返回 nil，且从不抛错。结果按 (LANGUAGE . TEXT) 缓存，下一次重绘只是一次查表。

**参见。** `etaf-doc-highlight-languages`、`etaf-doc-markdown-code-renderers`。

#### Function: etaf-doc-markdown-math-text (source)

把 TeX 公式 SOURCE 写成纯文本。

**参数。** SOURCE 是公式源码。

**返回。** 一个字符串。

**语义。** 这是排版近似而不是排版器：命令名换成它们的符号，`\frac{a}{b}` 变成 `a/b`，`\sqrt{x}` 变成 `√(x)`，`^{}` 与 `_{}` 变成该位置的 Unicode 字母。不认识的部分保留原字符，所以公式不会变成一行噪声。

**参见。** `etaf-doc-markdown-flavors`、`etaf-doc-markdown-parse`。

## 共享文档基础设施（`etaf-doc`）

<!-- index: etaf-doc; 文档缓存; 二维码; QuickJS 排版; 活文档资产; 文档协议; 编辑组件 -->

`etaf-doc` 包集中提供各文档应用共用的文档基础设施（包含 `etaf-doc-markdown-*`，以及 YAML Frontmatter、源码跨度溯源、有界 LRU 远程图片缓存、异步二维码生成、原生 QuickJS Mermaid 与 MathJax 排版、共享阅读主题、工作区沙箱活文档资产、带 schema 校验的自定义节点协议、渲染上下文适配器、可排序高亮表格、独立目录大纲侧窗、实时预览文件监听与分屏同步，以及共享容器与编辑类组件）。

### 文档缓存

#### Function: etaf-doc-cache-directory (&optional subdir)

返回统一的 `~/.cache/etaf-doc/` 缓存根目录（尊重非空的 `XDG_CACHE_HOME`），或返回其下以路径分隔符结尾的 SUBDIR 子目录（`images`、`qrcode`、`typeset` 或 `diagrams`，支持符号或字符串）。

#### Function: etaf-doc-cache-schedule-refresh (session on-refresh &optional pending-key delay timer-key)

将 plist 会话 SESSION 的异步资产重绘请求合并到单个 DELAY 秒（默认 0.12 秒）定时器上；触发时若 SESSION 的 `:buffer`（当存在该键时）仍存活则调用 `(ON-REFRESH SESSION)`。PENDING-KEY 默认为 `:asset-refresh-pending`；可选 TIMER-KEY 在 SESSION 上记录定时器句柄。

#### Function: etaf-doc-cache-prune-directory (directory &optional max-bytes max-files)

调度 DIRECTORY 的延迟空闲 LRU 清理，使磁盘总占用不超过 MAX-BYTES 且文件数不超过 MAX-FILES。同一目录的重复调用合并到同一个空闲定时器上，避免缓存写入阻塞渲染。

#### Function: etaf-doc-cache-http-url-p (url)

当 URL 是以 `http://` 或 `https://` 开头的字符串时返回非 nil。

#### Function: etaf-doc-cache-image-url-p (url)

当远程 URL 指向受支持的图片扩展名时返回非 nil。

#### Function: etaf-doc-cache-video-url-p (url)

当远程 URL 指向受支持的视频扩展名时返回非 nil，使文档缓存直接流式播放远程视频而不将其写入图片缓存。

#### Function: etaf-doc-cache-image-path (url)

从内存表返回远程 URL 对应的本地缓存图片路径，未命中返回 nil。完全不触碰磁盘或网络，可在 `:render` 中安全调用。

#### Function: etaf-doc-cache-warm-urls (urls &optional directory)

不走网络 I/O，从 DIRECTORY 的磁盘已有文件把远程 URLS 预热进内存缓存表；至少预热了一条记录时返回非 nil。

#### Function: etaf-doc-cache-request-urls (urls on-ready &optional options)

为未缓存的远程图片 URLS 排队异步下载，缓存就绪时调用 ON-READY。OPTIONS 为 plist，接受 `:directory`、`:max-bytes`、`:max-files`、`:max-per-page` 与 `:live-p`。

### 二维码生成

#### Function: etaf-doc-qrcode-available-p ()

当 `qrencode` 可执行文件在 `exec-path` 中可用时返回非 nil。

#### Function: etaf-doc-qrcode-file (text &optional directory)

返回二维码负载 TEXT 在 DIRECTORY（或默认二维码缓存目录）下对应的确定性 PNG 缓存路径。

#### Function: etaf-doc-qrcode-request-texts (texts on-ready &optional directory)

为 DIRECTORY 下尚未缓存的二维码负载 TEXTS 排队异步运行 `qrencode` 子进程，每张 PNG 写入完成时调用 ON-READY。

### 原生 QuickJS 排版

#### Function: etaf-doc-typeset-available-p ()

当内嵌的 QuickJS + Pele + MathJax 原生动态模块（`native/etaf-doc-typeset-native`）已加载且就绪时返回非 nil。

#### Function: etaf-doc-typeset-info ()

返回已加载 QuickJS 原生模块（`native/etaf-doc-typeset-native`）的引擎元数据 plist，不可用时返回 nil。

#### Function: etaf-doc-typeset-options-json (kind palette &optional options)

根据语义调色板 PALETTE 生成 KIND（`mermaid` 或 `math`）对应的 JSON 选项字符串。OPTIONS 接受 `:font-size`、`:pixels`、`:cell-height`、`:scale`、`:font-family` 与 `:mono-family`。

#### Function: etaf-doc-typeset-request (key kind source options-json cache-dir on-done &optional on-error live-p)

把 KEY 对应的 KIND（`mermaid` 或 `math`）源码 SOURCE 排队交给共享后台 QuickJS 工作线程，写出 `CACHE-DIR/KEY.svg`；成功调用 `(ON-DONE PATH)`，失败调用 `(ON-ERROR MESSAGE FATAL-P)`。可选谓词 LIVE-P 用于在交付前取消已过期任务。

#### Function: etaf-doc-typeset-cancel (target)

取消与 TARGET（整数请求 id、字符串缓存键、谓词函数或 `all`）匹配的排队或执行中原生排版任务。

#### Function: etaf-doc-typeset-image-pixels (path)

通过快速文件头检测返回图片文件 PATH 的像素尺寸 `(WIDTH . HEIGHT)`，不可读时返回 nil。

#### Function: etaf-doc-typeset-grid-for-pixels (pixels max-columns &optional max-rows cell-metrics)

在 MAX-COLUMNS 与可选 MAX-ROWS 范围内按 CELL-METRICS `(CHAR-WIDTH . LINE-HEIGHT)` 计算保持 PIXELS `(WIDTH . HEIGHT)` 纵横比的字符网格尺寸 `(COLUMNS . ROWS)`。

#### Function: etaf-doc-typeset-sanitize-svg (svg)

返回已剔除脚本元素与不安全链接的 UTF-8 SVG 文本。

#### Function: etaf-doc-typeset-tint-svg (svg ink &optional page-bg)

按 INK 与 PAGE-BG 调整 SVG 中的单色黑白填充与描边。

#### Function: etaf-doc-typeset-failed-p (key &optional ttl)

若排版缓存键 KEY 在最近 TTL 秒（默认 120 秒）内记录过失败，返回对应的失败原因字符串，否则返回 nil。

#### Function: etaf-doc-typeset-record-failure (key &optional message)

以当前时间戳记录排版缓存键 KEY 的失败消息 MESSAGE，防止坏公式或坏图表在冷却窗口内反复重试。

#### Function: etaf-doc-typeset-clear-failed (&optional key)

清除排版缓存键 KEY 的失败记录；KEY 为 nil 时清空全部排版失败记录。

#### Function: etaf-doc-typeset-page-colors (palette &optional background)

从 PALETTE（语义颜色 alist、双主题调色板 plist 或渲染环境 plist）与可选覆盖色 BACKGROUND 中提取 12 个 `#rrggbb` 页面颜色角色（`:ink`、`:panel`、`:panel2`、`:border`、`:muted`、`:quote`、`:accent`、`:ok`、`:warn`、`:important`、`:danger` 与 `:page`）。

#### Function: etaf-doc-typeset-external-available-p (kind)

当外部图表引擎可执行文件 KIND（`dot`、`graphviz` 或 `plantuml`）在 `exec-path` 中可用时返回非 nil。

#### Function: etaf-doc-typeset-request-external (key kind source palette &optional cache-dir on-done on-error options)

异步运行 `dot`/`graphviz` 或 `plantuml` 将 SOURCE 渲染并按 PALETTE 着色后写入 `CACHE-DIR/KEY.svg`，成功时调用 `(ON-DONE PATH)`，失败时记录 120 秒失败冷却并调用 `(ON-ERROR MESSAGE)`。OPTIONS 接受 `:timeout`（默认 20）、`:live-p` 与 `:force`。

#### Function: etaf-doc-typeset-figure-view (kind path &optional options)

将已缓存的 KIND（`math`、`mermaid`、`dot` 或 `plantuml`）公式或图表 SVG 文件 PATH 渲染为定尺 ETAF View。OPTIONS 接受 `:width`、`:viewport-width`、`:scale`、`:pixels`、`:max-rows`、`:cell-metrics`、`:palette`、`:eq-number`、`:caption`、`:on-activate` 与 `:help-echo`。

#### Function: etaf-doc-typeset-write-svg (cache-dir key svg)

清理并原子写出 SVG 至 `CACHE-DIR/KEY.svg`，返回写入路径。

### 共享文档主题工具

#### Variable: etaf-doc-theme-palettes

跨文档应用共享的精选阅读调色板（`dark`、`light`、`sepia`）。

#### Function: etaf-doc-theme-color (palette key &optional fallback)

从 PALETTE（双主题调色板 plist 或文档语义颜色 alist）读取语义颜色键 KEY，未定义时返回 FALLBACK。

#### Function: etaf-doc-theme-palette (palette)

将 PALETTE（双主题调色板 plist 或语义颜色 alist）归一化为完整的文档语义颜色 alist。

#### Function: etaf-doc-theme-hex-color (color)

把 COLOR 转为 `#rrggbb`，无法解析时原样返回 COLOR。

#### Function: etaf-doc-theme-mix-color (base overlay weight)

按权重 WEIGHT（0 到 1）把 BASE 向 OVERLAY 混合为 `#rrggbb`。

#### Function: etaf-doc-theme-contrast-ratio (first second)

返回 FIRST 与 SECOND 之间的 WCAG 对比度比值，无法解析时返回 nil。

#### Function: etaf-doc-theme-palette-from-faces (&optional frame)

返回从 FRAME 当前 Emacs face 推导的语义调色板 alist。

#### Function: etaf-doc-theme-valid-p (theme)

当 THEME 是合法文档主题或 `etaf-ui` 主题家族时返回非 nil。

#### Function: etaf-doc-theme-resolve (theme &optional app frame error-symbol)

按 THEME、可选 APP 与 FRAME 返回语义文档调色板 alist。

#### Function: etaf-doc-theme-tokens (theme-or-palette &optional error-symbol)

返回 THEME-OR-PALETTE 对应的 ETAF UI 主题 token plist。

#### Function: etaf-doc-theme-cell-metrics ()

从活动显示度量返回像素单位的 `(CELL-WIDTH . CELL-HEIGHT)`。

#### Function: etaf-doc-theme-pulse-line (&optional buffer)

短时高亮 BUFFER 的当前行（在 TTY 与 GUI 下均安全）。

### 工作区活文档资产

#### Function: etaf-doc-assets-workspace-root (dir)

返回包含 DIR 的规范工作区根目录（向上停在 `.git`、`.jj` 或 DIR 自身）。

#### Function: etaf-doc-assets-safe-path (dir relpath)

相对 DIR 解析 RELPATH 并严格限制在规范工作区根目录内，越界或路径穿越返回 nil。

#### Function: etaf-doc-assets-lang-for-path (path)

根据文件 PATH 的扩展名或文件名推断规范的语法高亮语言标签。

#### Function: etaf-doc-assets-read-slice (dir relpath &optional options)

从 DIR 所在工作区根目录下的 RELPATH 安全读取有界源码切片。OPTIONS 接受 `:lines`、`:region`、`:section`、`:symbol`、`:context`、`:lang`、`:default-lines`、`:max-bytes` 与 `:max-lines`。

#### Function: etaf-doc-assets-inspect-symbol (name &optional workspace-dir)

返回 Emacs 符号 NAME 的实时内省 plist（种类、签名、文档字符串、值预览与相对 WORKSPACE-DIR 的源码位置）。

#### Function: etaf-doc-assets-project-tree (dir relpath &optional options)

计算 DIR 工作区下 RELPATH 的有界目录树结构。OPTIONS 接受 `:depth` 与 `:max-entries`。

#### Function: etaf-doc-assets-git-log-async (dir on-done &optional options)

对 DIR 所在工作区异步执行 Git 或 Jujutsu 日志查询，完成后调用 `(ON-DONE RESULT)`。OPTIONS 接受 `:limit` 与 `:path`。

#### Function: etaf-doc-assets-git-diff-async (dir on-done &optional options)

对 DIR 所在工作区异步执行 Git 或 Jujutsu 差异查询，完成后调用 `(ON-DONE RESULT)`。OPTIONS 接受 `:rev` 与 `:path`。

#### Function: etaf-doc-assets-run-command (dir command on-state &optional options)

经确认后在沙箱工作区 DIR 内异步执行 Runbook 命令 COMMAND，在启动与结束时向 ON-STATE 推送 `(:status :exit :duration :output :lines)` 状态 plist。OPTIONS 接受 `:cwd`（限制在工作区根目录内）、`:policy`（默认 `ask`、或 `t` / nil）、`:confirm-fn`、`:on-action`、`:timeout`（默认 25）、`:max-lines`（默认 80）与 `:name`。

### 文档节点协议

#### Function: etaf-doc-protocol-convert (type value)

将 VALUE 转换为文档属性类型 TYPE（`string`、`integer`、`number`、`boolean`、`keyword`、`symbol`、`list` 或 `(enum ...)`），不兼容时返回 nil。

#### Function: etaf-doc-protocol-validate-value (key decl value source &optional style)

当来自 SOURCE 的 VALUE 违反 KEY 的属性声明 DECL 时返回诊断消息字符串，合法时返回 nil；STYLE 控制提示格式。

#### Function: etaf-doc-protocol-check-declarations (type decls derived error-symbol &optional allow-nil-default)

校验节点 TYPE 的属性声明 DECLS 与派生键 DERIVED，声明形态不合法时报 ERROR-SYMBOL；ALLOW-NIL-DEFAULT 非 nil 时允许 nil 默认值。

#### Function: etaf-doc-protocol-define-node (registry type args contract error-symbol &optional shipped-p allow-nil-default)

按 CONTRACT 校验定义参数 plist ARGS，在哈希表 REGISTRY 中注册或更新节点 TYPE，违反契约时报 ERROR-SYMBOL；SHIPPED-P 标记内置定义以便取消定义时恢复。

#### Function: etaf-doc-protocol-undefine-node (registry styles type)

从 REGISTRY 与 STYLES 哈希表中恢复内置节点 TYPE 或移除用户自定义节点 TYPE。

#### Function: etaf-doc-protocol-load-directory (directory &optional label)

按文件名排序加载 DIRECTORY 下的所有 `.el` 扩展文件，诊断信息中使用 LABEL 标识来源。

#### Function: etaf-doc-registry-create (&rest options)

根据关键字参数 OPTIONS（`:name`、`:contract`、`:error-symbol`、`:diagnostic-style`、`:allow-nil-default`、`:strict-rules`、`:syntax-prefix`、`:describe-style` 与自定义节点读取器 `:node-type-fn`、`:node-attrs-fn`、`:node-derived-fn`、`:node-children-fn`、`:node-line-fn`、`:node-errors-fn`）创建参数化文档节点 schema 与样式规则注册表。

#### Function: etaf-doc-registry-define (registry type &rest args)

使用关键字参数 ARGS（`:shipped`、`:extends`、`:replace`、`:name`、`:summary`、`:attrs`、`:derived`、`:accepts`、`:child-syntax`、`:contract` 与 `:view`）在 REGISTRY 中注册或更新节点类型 TYPE，并递增注册表修订号。

#### Function: etaf-doc-registry-undefine (registry type)

恢复内置节点类型 TYPE 的出厂定义，或从 REGISTRY 中移除用户自定义节点类型 TYPE 与对应的标签样式规则，同时递增修订号。

#### Function: etaf-doc-registry-get (registry type-or-name)

按符号或文档名字符串 TYPE-OR-NAME 查找并返回 REGISTRY 中的节点定义 plist，未知时返回 nil。

#### Function: etaf-doc-registry-find-by-name (registry name)

在 REGISTRY 中忽略大小写查找 `:name` 与字符串 NAME 匹配的节点，返回 `(TYPE . DEFINITION)` 或 nil。

#### Function: etaf-doc-registry-list (registry)

按字母顺序返回 REGISTRY 中已注册的全部节点类型符号列表。

#### Function: etaf-doc-registry-revision (registry)

返回 REGISTRY 的单调递增整数修订号。

#### Function: etaf-doc-registry-styles (registry)

按安装顺序返回 REGISTRY 中的 `(SELECTOR (KEY VAL) ...)` 样式规则列表。

#### Function: etaf-doc-registry-derived-attributes (registry type)

以非关键字符号列表返回节点类型 TYPE 在 REGISTRY 中声明的派生属性名。

#### Function: etaf-doc-registry-set-attr (registry selector rules)

在 REGISTRY 中为 SELECTOR（标签符号、支持 `tag`/`.class`/`#id`/`[attr=val]` 的 CSS 选择器字符串或 `(TYPE ...)` 列表）安装或替换样式规则 RULES；RULES 为 nil 时移除匹配规则。

#### Function: etaf-doc-registry-clear-attrs (registry &optional selector)

清空 REGISTRY 中的全部样式规则，或仅清除与可选 SELECTOR 匹配的规则，并返回剩余规则列表。

#### Function: etaf-doc-registry-set-view (registry type function &rest args)

在 REGISTRY 中为节点类型 TYPE 设置绘制函数 FUNCTION（传入 nil 时恢复默认或内置视图），ARGS 支持 `:style-keys` 与 `:replace`。

#### Function: etaf-doc-registry-resolve-attr (registry node key &optional parent-node)

按 REGISTRY 的层叠顺序（派生属性、匹配样式规则、节点显式属性、schema `:default`）解析 NODE（结合可选父节点 PARENT-NODE 的子属性声明）上属性 KEY 的最终生效值。

#### Function: etaf-doc-registry-resolve-attrs (registry node &optional parent-node)

将 NODE（结合可选 PARENT-NODE）在 REGISTRY 中的全部声明属性、派生属性与样式规则属性解析为全新 plist。

#### Function: etaf-doc-registry-validate (registry node &optional parent-node format)

对照 REGISTRY 与可选 PARENT-NODE 校验 NODE；合法返回 nil，有误时按 FORMAT（默认 `strings`，可选 `pairs` 或 `plists`）返回诊断列表。

#### Function: etaf-doc-registry-describe (registry &optional type)

将 REGISTRY 中的全部节点定义（或指定节点类型 TYPE）格式化为可读检视文本，列出文档写法、派生属性、常规属性、可接受子节点与活动样式规则。

#### Variable: etaf-doc-standard-catalog-types

由 `etaf-doc-install-standard-catalog` 安装的标准共享容器、提示块、集合、可视化与活文档部件 schema 符号有序列表。

#### Function: etaf-doc-install-standard-catalog (registry &rest hooks)

将 `etaf-doc-standard-catalog-types` 中的全部标准共享容器与活文档部件 schema 一次性安装进 REGISTRY，由格式适配关键字参数 HOOKS（`:dialect`、`:include-child-nodes`、`:ctx-fn`、`:render-children`、`:inline-text`、`:asset-data`、`:typeset-view` 与各部件数据提取钩子）配置格式差异，并返回 REGISTRY。

### 编辑类组件

#### Variable: etaf-doc-widget-components

将符号化文档部件名（`tabs`、`edge-tabs`、`accordion`、`steps`、`timeline`、`card`、`edge-panel`、`underline-field`、`log`、`status-bar`、`window-chrome`、`braille-chart`、`divider`、`stat`、`icon`）映射到自定义渲染函数 `(PROPS CHILDREN CTX)` 或 ETAF 组件符号的 alist。渲染上下文里的 `:components` 会覆盖该全局表。

#### Function: etaf-doc-register-widget-component (name renderer)

在 `etaf-doc-widget-components` 中为符号化文档部件 NAME 注册 RENDERER（`(PROPS CHILDREN CTX)` 函数、ETAF 组件符号，或传 nil 注销）。

#### Function: etaf-doc-widget-leaf-button (palette label on-press &rest opts)

按 PALETTE 返回带 LABEL 与 ON-PRESS 的单 face 可交互叶子控件。OPTS 接受 `:color`、`:background`、`:hover-bg`、`:help`、`:active`、`:ref` 与 `:padding`。

#### Function: etaf-doc-widget-pill (palette label active-p on-press &optional help (hover-p t))

按 PALETTE 返回带 LABEL 的紧凑切换胶囊，反映 ACTIVE-P 并在激活时调用 ON-PRESS，支持可选 HELP 提示与 HOVER-P 悬停样式。

#### Function: etaf-doc-widget-status-badge (palette text variant)

按 PALETTE 返回无边框柔色状态徽章，以语义 VARIANT（`ok`、`warn`、`danger`、`important`、`accent` 或 `muted`）展示 TEXT。

#### Function: etaf-doc-widget-notice (palette message &optional variant)

按 PALETTE 与可选 VARIANT 返回行内提示条或加载条，展示 MESSAGE。

#### Function: etaf-doc-widget-progress-bars (palette rows available-width &optional options)

按 PALETTE 与可选显示 OPTIONS，将 ROWS 渲染为适配 AVAILABLE-WIDTH 的无边框编辑风格进度条组。

#### Function: etaf-doc-widget-line-chart (palette series available-width &optional options)

按 PALETTE 与可选坐标轴 OPTIONS，将 SERIES 渲染为适配 AVAILABLE-WIDTH 的不折行框线折线图。

#### Function: etaf-doc-widget-source-card (palette title meta code-view &optional options)

按 PALETTE 渲染包裹 CODE-VIEW 的单框活文档源码卡片，展示 TITLE、META 元信息标签与可选动作 OPTIONS。

#### Function: etaf-doc-widget-diff-ops (old-lines new-lines)

计算 OLD-LINES 与 NEW-LINES 之间带缓存与规模上限的归一化 LCS 差异操作列表。

#### Function: etaf-doc-widget-diff-pair-rows (ops)

将归一化差异操作 OPS 分组为双栏视图的 `(LEFT . RIGHT)` 配对行。

### YAML Frontmatter

#### Function: etaf-doc-frontmatter-split (text)

从 TEXT 中分离 YAML frontmatter，返回 plist `(:frontmatter :body :bounds :raw-header)`；TEXT 不含合法 YAML frontmatter 块时返回 nil。

#### Function: etaf-doc-frontmatter-parse (text)

将 TEXT 中的 YAML frontmatter 解析为保序 alist `((KEY . VAL) ...)`。将 `true` 映射为 `t`、`false` 映射为 `:false`、`null`/`~`/空值映射为 nil、整数与浮点数映射为数值（ISO 日期保持字符串）、行内与块级序列映射为列表、标量映射为去引号字符串。

#### Function: etaf-doc-frontmatter-patch (text updates)

按 alist UPDATES 更新 TEXT 中的 YAML frontmatter，保留既有键顺序、注释及未改动行的格式；将键映射为 `:delete` 可删除该键。

#### Function: etaf-doc-frontmatter-serialize (alist)

将保序 ALIST 格式化为带 `---` 分隔线的完整 YAML frontmatter 块字符串。

### 源码跨度溯源

#### Function: etaf-doc-span-propertize (text span)

返回为 TEXT 副本打上 SPAN `(BEG . END)` 源码跨度文本属性后的字符串，并在空白边界切分使各个词在自动折行后仍保留精确源偏移。

#### Function: etaf-doc-span-at (buffer pos &optional prefer-before)

以 O(1) 返回 BUFFER 中 POS 对应的从 0 起算源码字符偏移，无源码跨度时返回 nil。PREFER-BEFORE 非 nil 时在边界优先检查 POS 前一字符。

#### Function: etaf-doc-span-shift-tree (nodes delta)

返回将 AST 列表 NODES 中全部 `:begin`、`:end` 与 `:source-span` 偏移量平移整数 DELTA 后的列表。

### 渲染上下文

#### Function: etaf-doc-ctx-make (&rest args)

从关键字参数 ARGS 构造轻量级文档渲染上下文适配器，将文档应用桥接到共享 `etaf-doc` 容器与组件渲染器，而不让 `etaf-doc` 耦合具体应用结构。

#### Function: etaf-doc-ctx-paint-node (ctx node)

在收窄后的文档渲染上下文 CTX 中绘制单个子节点 NODE。

#### Function: etaf-doc-ctx-length-columns (length available)

相对 AVAILABLE 列宽把水平 LENGTH 规格解析为整数字符格数。

#### Function: etaf-doc-ctx-vertical-length (length)

将 LENGTH 归一化为 Ebox 接受的垂直间距规格。

#### Function: etaf-doc-ctx-border-width (length &optional default-px)

将已解析的 LENGTH 规格转换为有界 `(px N)` 边框宽度，缺省取 DEFAULT-PX。

#### Function: etaf-doc-ctx-padding-spec (pad)

将 PAD 归一化为双轴 `((lh V) (ch H))` 内边距规格。

#### Function: etaf-doc-ctx-chrome-inset (pad-h &optional border-cols)

返回 `2 * PAD-H + BORDER-COLS` 占用的水平字符格数（BORDER-COLS 默认为 2）。

### 可排序与高亮表格

#### Function: etaf-doc-table-parse-int-list (text)

从空格或逗号分隔的 TEXT 中解析正整数列表。

#### Function: etaf-doc-table-parse-cell-coords (text)

将 TEXT 中的 `ROW:COL` 对解析为 `(ROW . COL)` cons 列表。

#### Function: etaf-doc-table-sort-rows (rows col-idx dir &optional key-fn)

按从 0 起算的第 COL-IDX 列和方向 DIR（`asc` 或 `desc`）对正文行 ROWS 排序，可选 KEY-FN 提取排序键。

#### Function: etaf-doc-table-tsv (rows &optional cell-text-fn)

将表格 ROWS 格式化为制表符分隔文本以便复制到剪贴板，可选 CELL-TEXT-FN 提取单元格文本。

#### Function: etaf-doc-table-column-widths (raw-widths avail &optional opts)

按 OPTS 在 AVAIL 列宽内收敛或扩展 RAW-WIDTHS（支持注水均衡、按比例压缩与宽表突破）。

#### Function: etaf-doc-table-view (spec)

根据 plist SPEC 渲染统一的可排序、可复制且支持行/列/单元格高亮的表格 View。

### 独立目录大纲侧窗

#### Function: etaf-doc-outline-clamp-width (width &optional min-w max-w default-w)

将目录大纲侧窗宽度 WIDTH 钳制在 `[MIN-W..MAX-W]` 区间内，缺省取 DEFAULT-W。

#### Function: etaf-doc-outline-row-ref (key &optional prefix)

使用可选 PREFIX 为大纲条目 KEY 生成确定性的宿主 `:ref` 符号。

#### Function: etaf-doc-outline-sync-viewport (toc-buffer active-ref &optional keep-viewport still-active-fn)

在 TOC-BUFFER 的窗口内保持 ACTIVE-REF 可见，遵守 KEEP-VIEWPORT 与可选存活谓词 STILL-ACTIVE-FN。

#### Function: etaf-doc-outline-close (config)

关闭并清理 CONFIG 描述的独立目录大纲侧窗。

#### Function: etaf-doc-outline-open (config)

打开或聚焦 CONFIG 描述的独立目录大纲侧窗。

#### Function: etaf-doc-outline-toggle (config &optional arg)

切换 CONFIG 描述的独立目录大纲侧窗，可选前缀参数 ARG 强制打开或关闭。

### 实时预览监听、跟随滚动与分屏同步

#### Function: etaf-doc-live-canonical-file (file)

返回 FILE 用于监听表键的规范真实路径，路径非法时返回 nil。

#### Function: etaf-doc-live-create-hub (&rest opts)

按关键字参数 OPTS 创建实时预览文件监听与帧调度中心。

#### Function: etaf-doc-live-lookup (hub file)

返回 HUB 中为 FILE 注册的实时预览会话，未注册时返回 nil。

#### Function: etaf-doc-live-hub-tables (hub)

返回暴露 HUB 内部监听、会话与定时器哈希表的 plist，用于诊断与测试。

#### Function: etaf-doc-live-dispatch-event (hub file token event)

在唯一描述符身份令牌 TOKEN 护卫下，为 HUB 中的规范文件 FILE 分发 `filenotify` 事件 EVENT。

#### Function: etaf-doc-live-watch-file (hub file)

在 HUB 中以唯一身份令牌挂载或重挂 FILE 的 `filenotify` 监听（安全处理原子保存重挂）。

#### Function: etaf-doc-live-register-file (hub file session)

在 HUB 中为规范文件 FILE 注册 SESSION，同时挂载文件监听与保存钩子。

#### Function: etaf-doc-live-unregister-file (hub file &optional session)

停止 HUB 中对 FILE 的监听；提供 SESSION 时仅在其仍为当前所有者时注销。

#### Function: etaf-doc-live-schedule (hub file &optional immediate delay)

为 HUB 中的 FILE 调度合并的 16 ms / 60 ms 帧让渡重绘（指定 IMMEDIATE 或 DELAY 时按对应延迟执行）。

#### Function: etaf-doc-live-same-line-p (buffer marker pos)

以 O(1) 判断 MARKER 与 POS 是否位于 BUFFER 的同一行。

#### Function: etaf-doc-live-schedule-scroll (session timer-key pending-key sync-fn &optional win new-start)

将跨窗口跟随滚动合并到存放在 SESSION 的 TIMER-KEY 与 PENDING-KEY 下的 0 秒定时器上，并以 WIN 与 NEW-START 调用 SYNC-FN。

#### Function: etaf-doc-live-cancel-scroll (session timer-key pending-key &optional marker-key)

取消存放在 SESSION 的 TIMER-KEY、PENDING-KEY 及可选 MARKER-KEY 下的待决跟随滚动定时器与标记。

#### Function: etaf-doc-live-close-window (window preview-param source-param source-win origin-buf)

在不干扰无关窗格的前提下干净关闭分屏 WINDOW 或恢复 ORIGIN-BUF，并清理 PREVIEW-PARAM 与 SOURCE-PARAM 窗口参数。

#### Function: etaf-doc-live-open-split (source-buf opts)

按 plist OPTS 在 SOURCE-BUF 右侧打开非破坏性实时预览分屏。

#### Function: etaf-doc-live-close-split (source-buf preview-buf preview-param source-param close-fn)

在保留 SOURCE-BUF 窗口的前提下经 CLOSE-FN 关闭 PREVIEW-BUF 分屏，并清理窗口参数 PREVIEW-PARAM 与 SOURCE-PARAM。

#### Function: etaf-doc-live-toggle-split (opts)

按 plist OPTS 在单窗全览与源码并排实时预览分屏之间切换。

### 共享布局、集合与交互容器视图

#### Function: etaf-doc-node-box-view (ctx &optional opts)

在渲染上下文 CTX 中按可选 OPTS 渲染带边框的 box 容器 View。

#### Function: etaf-doc-node-card-view (ctx &optional opts)

在渲染上下文 CTX 中按可选 OPTS 渲染 card 容器 View。

#### Function: etaf-doc-nodes-parse-column-tracks (columns)

解析列轨道字符串 COLUMNS 并返回轨道宽度规格列表，非法时返回 nil。

#### Function: etaf-doc-nodes-column-widths (available tracks gap divider padding)

在 AVAILABLE 列宽内计入 GAP、DIVIDER 与 PADDING，计算 TRACKS 各列的整数字符格宽列表。

#### Function: etaf-doc-node-columns-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染响应式多列布局 View。

#### Function: etaf-doc-node-callout-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染语义提示块（`note` 至 `danger`）View。

#### Function: etaf-doc-node-details-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染单个可折叠 details View。

#### Function: etaf-doc-node-align-view (ctx align &optional opts)

在 CTX 中按 ALIGN 与可选 OPTS 渲染块级对齐容器 View。

#### Function: etaf-doc-node-window-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染带标题栏外观的 window 容器 View。

#### Function: etaf-doc-node-panel-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染边栏面板 edge-panel View。

#### Function: etaf-doc-node-form-view (ctx rows &optional opts)

在 CTX 中按可选 OPTS 渲染下划线表单 ROWS 的 View。

#### Function: etaf-doc-node-log-view (ctx rows &optional opts)

在 CTX 中按可选 OPTS 渲染结构化日志 ROWS 的 View。

#### Function: etaf-doc-node-statusbar-view (ctx keys &optional opts)

在 CTX 中按可选 OPTS 为 KEYS 渲染状态栏 View。

#### Function: etaf-doc-node-sparkline (text)

将逗号或空格分隔的数字串 TEXT 转换为 Unicode 八分块迷你趋势图字符串。

#### Function: etaf-doc-node-steps-view (ctx items &optional opts)

在 CTX 中按可选 OPTS 为 ITEMS 渲染纵向步骤条 View。

#### Function: etaf-doc-node-timeline-view (ctx events &optional opts)

在 CTX 中按可选 OPTS 为 EVENTS 渲染纵向或横向时间轴 View。

#### Function: etaf-doc-node-stat-card-view (ctx stat &optional opts)

在 CTX 中按可选 OPTS 为 STAT 渲染单个四象限指标卡 View。

#### Function: etaf-doc-node-stats-view (ctx stat-nodes &optional opts)

在 CTX 中按可选 OPTS 为 STAT-NODES 渲染响应式多列指标网格 View。

#### Function: etaf-doc-node-field-card-view (ctx)

在 CTX 中渲染 API 参数卡片 View。

#### Function: etaf-doc-node-field-list-view (ctx pairs)

在 CTX 中为键值对 PAIRS 渲染三线表风格字段列表 View。

#### Function: etaf-doc-node-file-tree-entry-info (text &optional strong-p)

从文件树条目 TEXT 解析 `(NAME COMMENT DIFF FOCUS)` 元信息，可选 STRONG-P 指定强调标志。

#### Function: etaf-doc-node-file-tree-view (ctx nodes &optional opts)

在 CTX 中按可选 OPTS 为森林结构 NODES 渲染带框文件树 View。

#### Function: etaf-doc-node-chat-view (ctx items &optional opts)

在 CTX 中按可选 OPTS 为 ITEMS 渲染聊天对话流 View。

#### Function: etaf-doc-node-tabs-view (ctx tabs &optional opts)

在 CTX 中按可选 OPTS 为 TABS 渲染 `tabs`、`code-tabs` 或 `tab-panel` View。

#### Function: etaf-doc-node-accordion-view (ctx raw-items &optional opts)

在 CTX 中按可选 OPTS 为 RAW-ITEMS 渲染手风琴折叠组 View。

#### Function: etaf-doc-node-swiper-view (ctx slides &optional opts)

在 CTX 中按可选 OPTS 为 SLIDES 渲染轮播卡片 View。

#### Function: etaf-doc-node-code-tree-view (ctx files &optional opts)

在 CTX 中按可选 OPTS 为 FILES 渲染左侧文件树加右侧代码窗的 `code-tree` View。

#### Function: etaf-doc-node-home-box-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染 `home-box` 首页展板 View。

#### Function: etaf-doc-node-link-card-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染可点击的 `link-card` 链接卡 View。

#### Function: etaf-doc-node-image-card-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染带图片预览、标题、描述及可选跳转或灯箱查看动作的 `image-card` 图文卡片 View。

#### Function: etaf-doc-node-qrcode-view (ctx &optional opts)

在 CTX 中按可选 OPTS 渲染居中二维码 View。

### 可视化、对比与活文档组件

#### Function: etaf-doc-widget-chart-parse-values (text)

从空格或逗号分隔的 TEXT 中解析数值词元列表。

#### Function: etaf-doc-widget-chart-parse-series (values-str &optional labels-str)

从 VALUES-STR 与可选 LABELS-STR 解析 `((LABEL . NUMBER) ...)` 序列 alist。

#### Function: etaf-doc-widget-chart-view (ctx kind series &optional opts)

在 CTX 中按可选 OPTS 为 SERIES 渲染类型为 KIND（`line`、`bar`、`stacked` 或 `heatmap`）的图表 View。

#### Function: etaf-doc-widget-progress-parse-row (line &optional allow-bare-number)

将 LINE 解析为进度条数据 `(LABEL VALUE MAX PERCENT DISPLAY)`，格式非法时返回 nil；ALLOW-BARE-NUMBER 非 nil 时允许无标签裸数值行。

#### Function: etaf-doc-widget-progress-view (ctx rows &optional opts)

在 CTX 中按可选 OPTS 为 ROWS 渲染进度条组 View。

#### Function: etaf-doc-widget-keymap-view (ctx pairs &optional opts)

在 CTX 中按可选 OPTS 为 PAIRS 渲染无边框编辑风格快捷键表 View。

#### Function: etaf-doc-widget-breadcrumb-view (ctx items &optional opts)

在 CTX 中按可选 OPTS 为 ITEMS 渲染行内面包屑导航 View。

#### Function: etaf-doc-widget-diff-view (ctx spec)

在 CTX 中根据 SPEC 渲染双栏或单栏 LCS 差异对比组件 View。

#### Function: etaf-doc-widget-pros-cons-view (ctx spec)

在 CTX 中根据 SPEC 渲染无边框等高优缺点对比 View。

#### Function: etaf-doc-widget-demo-view (ctx spec)

在 CTX 中根据 SPEC 渲染带可折叠源码页脚的实时预览演示画布 View。

#### Function: etaf-doc-widget-include-view (ctx data)

在 CTX 中为工作区资产 DATA 渲染 `include` 源码片段卡片 View。

#### Function: etaf-doc-widget-code-ref-view (ctx data)

在 CTX 中为工作区资产 DATA 渲染 `code-ref` 符号或行切片源码卡片 View。

#### Function: etaf-doc-widget-symbol-view (ctx data)

在 CTX 中为内省数据 DATA 渲染实时 Emacs 符号 API 卡片 View。

#### Function: etaf-doc-widget-project-tree-view (ctx data)

在 CTX 中为目录树数据 DATA 渲染实时工作区 `project-tree` 卡片 View。

#### Function: etaf-doc-widget-git-log-view (ctx data)

在 CTX 中为版本库数据 DATA 渲染无边框编辑风格 `git-log` 提交列表 View。

#### Function: etaf-doc-widget-git-diff-view (ctx data &optional default-title)

在 CTX 中为版本库数据 DATA 及可选 DEFAULT-TITLE 渲染彩色 `git-diff` 卡片 View。

#### Function: etaf-doc-widget-run-view (ctx spec)

在 CTX 中根据 SPEC 渲染带显式确认门禁的 Runbook `run` 卡片 View。

## 错误与恢复

- 日期选择器区分草稿与错误：尚不完整的日期文本只是不被报告，提交它报 `user-error` 且不写入值；取消会话恢复激活时的值。
- 面板组合列表的校验：形式非法的 item 列表在任何表面出现之前就以 `etaf-component-call-error` 失败，缺少关闭回调同样失败。
- 扫码登录面板在表面出现前校验属性，对话框自带关闭回调校验；后端失败放进 STATUS，因为面板不发请求，也没有自己的传输错误。
- 三个组件都无状态：被拒绝的输入让调用方的值与已挂载实例保持原样。

**参见。** [UI 组件库总论](ui-overview.md#错误与恢复)。

```elisp :run
(etaf-view
 (column :width '(ch 60) :height '(lh 18) :item-gap '(lh 1)
   (etaf-ui-date-picker :value "2026-01-15" :label "Due")
   (etaf-ui-command-palette :open t :on-close #'ignore :on-select #'ignore
                         :items '((:key save :title "Save file")))))
```
