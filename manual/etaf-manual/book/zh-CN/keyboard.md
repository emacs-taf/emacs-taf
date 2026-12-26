# 键盘

每种交互都要有键盘路径，框架的规则是应用声明结构而不是按键处理器。Host 用 `:keys` 属性列出自己的按键；方向行为用 `:on-direction` 声明；焦点导航与关闭是框架键，Host 只需提供入口点。本章描述作用域键层：`:keys` 如何按焦点与 point 解析、框架保留键、两套方向方案与它们的处理器链、Escape 关闭、帮助与命令面板两个界面、Ebox buffer 模式与它的键表、原生 keymap 原语，以及这一层如何构成。[Host](hosts.md#property-keys)定义 `:keys` 属性，[事件](events.md#property-on-dismiss)定义 `:on-dismiss`；[焦点](focus.md)定义框架键执行的导航。

## Host 键

<!-- index: :keys; 键绑定; 带标签的键 -->

Host 用 `:keys` 声明键盘命令，它是 `(KEY COMMAND [LABEL])` 条目的列表。KEY 是 `kbd` 字符串或按键向量，COMMAND 不接受参数（是命令时按交互方式运行），可选的 LABEL 在帮助缓冲与命令面板里给命令命名。Host 及其祖先的条目组成它的键作用域：只要作用域的入口——焦点，或没有任何焦点时、以及 point 移出聚焦 Host 后的 point——位于该 Host 内部，键就可用。

命令的运行方式与 keymap 绑定完全相同，不在任何批里：每次写入各自发布，因此命令可以移动 point 到、聚焦或开始编辑一个它刚刚显示出来的 Host。多次写入应当一起发布时用 `etaf-batch` 包起来。正因为如此，键命令才能在一次按压里既显示新内容又作用于它。

多个 Host 可以在不同深度声明同一个键。最近者获胜；禁用的 Host 不贡献自己的条目，搜索继续向外，因此禁用内层控件会回退到容器的绑定而不是丢掉这个键。Component 根 `:keys` 把调用者的条目放在前面，见 [Host](hosts.md#property-keys)。

## 按键解析顺序

<!-- index: 键解析; 键链; 落回; 原生输入 -->

在 Runtime buffer 里按下键时，这一层按固定顺序解析。

1. 作用域链在 point 位于聚焦 Host 或其子树内时从聚焦 Host 开始；否则从 point 处的 Host 开始。指针事件（例如在 `:keys` 里绑定的滚轮或点击）改从指针下的 Host 开始。最内层可见模态作用域不包含该 Host 时，链改从模态 Host 开始。
2. 从最近到最远搜索该 Host 及其祖先的 `:keys` 条目，遇到第一个 `:focus-scope modal` Host 后停止，因此打开的对话框外面的键不可达。禁用的 Host 不贡献任何东西。第一个匹配的条目获胜，只有一个例外：带按下处理器的最近可用 Host 比找到 RET 条目的 Host 更近时，RET 激活这个 Host。这样根上的 RET 条目可以作用于应用自己的选中项，又不会从聚焦的按钮手里抢走 RET。
3. 没有 Host 条目时框架键生效：Tab 与 S-Tab 循环[切换工作区面板](region-navigation.md#切换面板)或移动焦点停靠点，Escape 关闭最近的 `:on-dismiss` Host，方向键运行 `etaf-direction`，`?` 打开 `etaf-help`，Home/End 到达组或作用域的首末。
4. 仍未绑定的键落回 buffer 的其他 keymap。原生输入会话编辑期间所有键都落回，让会话自己的编辑命令获胜。

因此 Host 键会遮蔽 buffer 对同一个键的绑定，打开的模态作用域还会吞掉未绑定的打印键，不让它们到达它背后的应用。序列前缀是共享的：Host 可以绑定 `C-c C-u`，同时 buffer 的模式表保留 `C-c C-k`；而同一个 Runtime 里一个键不能既运行命令又开启序列。

## 框架保留键

<!-- index: 保留键; keymap 校验 -->

框架拥有 Escape、`M-g`、`C-g`、`?`、Tab 与方向键。应用不能通过 `:keys` 绑定它们；方向行为改用 `:on-direction` 表达，`C-g` 保留 Emacs 原生的 keyboard quit 语义。保留集由键层固定，不是可变变量，因此组件可以在使用调用者提供的 keymap 之前先检查它。

#### Function: etaf-keymap-reserved-events (keymap)

返回 KEYMAP 顶层绑定的框架保留事件。

**参数。** KEYMAP 是 keymap 或 nil。

**语义。** KEYMAP 的每个顶层绑定都与保留集比较，冲突的事件向量按绑定顺序返回。组件作者在校验调用者提供的 `:keymap` 时调用它，保证组件不会遮蔽 Escape、区域选择入口（`M-g`）、原生 quit（`C-g`）、帮助键（`?`）、Tab 或方向键。绑定其他键的 keymap 无论多少都不算冲突。

**返回。** 事件向量列表；KEYMAP 为 nil、不是 keymap 或没有冲突时返回 nil。

**错误。** 无；参数不是 keymap 时就是 nil 结果。

**示例。** `(etaf-keymap-reserved-events (ebox-keymap-create :bindings '(("TAB" #'ignore))))` ⇒ `([tab])`

**参见。** `:keys`、`:on-direction`、[事件](events.md#property-on-dismiss)。

## 方向

<!-- index: 方向; :on-direction; 方向方案; 分隔条步进 -->

方向键属于框架，但「向下」在某个 Host 处的含义是应用策略。Host 用 `:on-direction` 声明该策略；这一层先运行最近的声明，再让聚焦的 separator 或 slider 走一步，然后移动焦点，最后在什么都动不了时滚动视口。

#### Property: :on-direction

决定方向键对 Host 意味着什么。

**参数。** 收一个参数的函数，参数是方向符号 `up`、`down`、`left` 或 `right`；或 nil。

**语义。** 作用域链上最近的、带处理器的 Host 为方向键作答。处理器返回三个符号之一：`handled` 与 `hold` 就此停住、焦点不动；`release` 把方向传给下面的分隔条步进、区域移动与空间移动。网格、滑块、轮播或编辑器用处理器消费方向键而不绑定它们。它在任何焦点移动之前运行，链与键层使用同一个焦点感知作用域，因此把方向泄漏给嵌套的编辑 Host 只需要在它那里放一个处理器。

**返回。** 返回值必须是 `handled`、`hold` 或 `release`；其他值除下面的错误外被忽略。

**错误。** 提交时值不是函数或 nil 报 `error→ etaf-renderer-error`；处理器返回其他值时报 `error→ etaf-event-error`，消息里给出返回值与期望的符号。

**示例。** `(box :on-direction (lambda (direction) (when (eq direction 'down) (next-line) 'handled)) ...)`

**参见。** `etaf-direction`、`etaf-direction-scheme`。

#### Function: etaf-direction (direction &optional runtime)

在已挂载 RUNTIME 中朝 DIRECTION 移动并返回聚焦的 Host 引用。

**参数。** DIRECTION 是 `up`、`down`、`left` 或 `right`。RUNTIME 默认为活动 Runtime。

**语义。** 顺序固定。先运行作用域内最近的 `:on-direction` 处理器；`handled` 与 `hold` 原样返回当前焦点，`release` 继续。然后，聚焦且 role 为 `separator` 或 `slider`、带 `:on-drag` 的 Host 沿它的 `:aria-orientation` 走一格，以键盘拖拽手势上报：`vertical` 元素（竖线）左右走，`horizontal` 元素上下走。接着焦点在周围区域内移动，有区域时在边缘进入相邻区域，见[区域导航](region-navigation.md#邻接)。没有周围区域时应用 Ebox 空间移动，它找不到停靠点时，下与上各滚动视口一步。没有焦点时由 point 处的 Host 作答，读者因此保留自己行的按键语义。方向键以及 `vim` 方案下的 `h`/`j`/`k`/`l` 运行的就是这个函数。

**返回。** 聚焦的 Host 引用；什么都没动时为 nil。

**错误。** 其他方向报 `error→ etaf-event-error`，消息 `"Unknown direction %S"`；`:on-direction` 返回值非法同样如此；渲染期调用报 `error→ etaf-render-side-effect-error`；Runtime 未挂载报 `error→ etaf-runtime-error`。

**示例。** `(etaf-direction 'down runtime)`

**参见。** `:on-direction`、`etaf-direction-scheme`、`etaf-drag-step`。

#### Variable: etaf-direction-scheme

键层的方向方案：`arrows`（默认）或 `vim`。

**语义。** `arrows` 下物理方向键运行 `etaf-direction`，`h`、`j`、`k`、`l` 仍是普通应用键。`vim` 下这四个字母在导航状态作为低于应用与面板显式绑定的方向回退键。修改该选项会立即刷新已挂载 Runtime。

**返回。** 不适用；变量保存当前方案符号。

**参见。** `etaf-direction`、`:on-direction`。

#### Macro: etaf-define-keymap (name &rest body)

定义带单一真源帮助元数据的静态原生 Emacs keymap NAME。

**参数。** 开头的 `:parent`、`:group` 与 `:doc` 关键字配置继承关系与 `etaf-help` 分组标题；其余 `(KEY COMMAND [LABEL])` 条目直接把具名交互命令绑定到 NAME 上。

**语义。** 生成标准原生 Emacs keymap，兼容 `C-h k` 与 `keymap-set`，同时记录编写顺序与可读标签供 `etaf-help` 与 `etaf-palette` 反射展示。

**返回。** NAME。

**参见。** `etaf-keymap-define-entries`、`etaf-base-map`、`:keymap`、`etaf-help`。

#### Function: etaf-keymap-define-entries (map name group parent entries)

就地用 ENTRIES 填充稀疏键表 MAP，并在 NAME 与 GROUP 下记录帮助元数据，可选继承 PARENT。

**参数。** MAP 是待就地填充的 keymap。NAME 是 MAP 对应的变量符号（或 nil）。GROUP 是用于帮助展示的分组标题字符串。PARENT 是可选的父键表。ENTRIES 是 `(KEY COMMAND [LABEL])` 规格列表，KEY 可以是按键字符串、向量或标准动作槽位关键字。

**语义。** 清空 MAP 的既有条目，把每条命令作为交互命令绑定进去，在 PARENT 为 keymap 时设置父键表，并按顺序记录条目元数据供 `etaf-help` 与 `etaf-palette` 反射展示。

**返回。** MAP。

**错误。** MAP 不是 keymap 时报 `error→ wrong-type-argument`。

**参见。** `etaf-define-keymap`、`etaf-base-map`、`etaf-help`。

#### Variable: etaf-base-map

ETAF 工作区 buffer 继承的最低优先级基础键表，不向应用或面板键表预占任何字母与数字。

**语义。** 在模态、面板与应用键表之下提供框架级基础导航默认绑定（`Tab` / `S-Tab` 切换面板、方向键、`RET`、`Esc`、`?`、`:`、`M-f`、`C-c v`），保证应用可自由绑定任意打印键。

**参见。** `etaf-define-keymap`、`:keymap`。

#### Variable: etaf-key-help-open

打开只读 buffer 内 `etaf-help` 的按键序列，nil 表示关闭（默认 `"?"`）。

**语义。** 修改该选项会同步调整框架保留的帮助入口键，并立即更新活动 Runtime 键表。

**参见。** `etaf-help`、`etaf-base-map`。

#### Variable: etaf-key-standard-actions

将标准语义动作槽位关键字（`:refresh`、`:theme`、`:search`、`:close`、`:palette`、`:actions`）映射到默认按键序列（或 nil 解绑）的关联表。

**语义。** 应用可在 Host `:keys` 中直接声明语义槽位（例如 `(:refresh my-refresh "刷新")`），而不必各自硬编码键位。默认将 `:refresh` 映射到 `"g"`、`:theme` 映射到 `"T"`、`:search` 映射到 `"/"`、`:close` 映射到 `"q"`、`:palette` 映射到 `":"`、`:actions` 映射到 `"."`，省略标签时自动补齐中文标签。修改此选项会立即更新已挂载 Runtime 键表；设为 nil 解绑后命令仍可通过 `etaf-palette` 调用。

**参见。** `etaf-key-app-overrides`、`etaf-palette`、`:keys`。

#### Variable: etaf-key-app-overrides

按应用或全局重映射 ETAF 快捷键的用户配置关联表 `(SCOPE . RULES)`（默认 nil）。

**语义。** SCOPE 为应用 `:meta` 中的 `:app` 符号或表示全部应用的 `t`（单应用规则优先于 `t`）。每条规则 `(MATCH . NEW-KEY)` 支持按标准槽位关键字（如 `:refresh`）、原按键序列字符串或命令符号匹配，并改绑为新的 `kbd` 字符串或向量；设为 nil 可解绑该快捷键同时保留 `etaf-palette` 执行入口。与框架保留键冲突的改键会被自动忽略。

**参见。** `etaf-key-standard-actions`、`etaf-palette`、`:keys`。

#### Variable: etaf-key-control-directions

应用未绑定 `C-n`、`C-p`、`C-b`、`C-f` 时是否统一走 `etaf-direction`（默认 `t`）。

**语义。** 让 Emacs 原生移动键在 `:focus-scope local` / `modal` 内外保持一致语义，同时仍允许 Host `:keys` 覆盖。

**参见。** `etaf-direction`、`:on-direction`。

#### Variable: etaf-key-edit-submit

提交当前 `etaf-text-input` 编辑会话的按键序列（默认 `"C-c C-c"`）。

**语义。** 打开输入框编辑会话时动态读取，与 `Ctrl+Return`（及单行下的 `RET`）并用。

**参见。** `etaf-key-edit-cancel`、`etaf-text-input`。

#### Variable: etaf-key-edit-cancel

取消当前 `etaf-text-input` 编辑会话并恢复激活前值的按键序列（默认 `"C-c C-k"`）。

**语义。** Escape 离开输入并保留草稿；该选项用于放弃修改并恢复原值。

**参见。** `etaf-key-edit-submit`、`etaf-text-input`。

#### Variable: etaf-palette-providers

向 `etaf-palette` 提供额外命令候选的提供者函数列表。

**语义。** 每个函数接收一个参数 RUNTIME，返回 `(LABEL ANNOTATION FUNCTION)` 三元组列表。在非 `:focus-scope local` / `modal` 边界内生效，供扩展包把命令汇入统一的 `etaf-palette`。

**参见。** `etaf-palette`。

#### Function: etaf-action-menu (title actions &optional runtime target-ref)

以标题 TITLE 与动作列表 ACTIONS（`(KEY LABEL COMMAND [:danger BOOL])` 条目）打开紧凑的单键助记动作条。

**参数。** TITLE 是标题字符串；ACTIONS 为 `(KEY LABEL COMMAND ...)` 列表，其中 KEY 为单字符助记键字符串、LABEL 为显示文本、COMMAND 为零参函数、可选 `:danger t` 标记危险操作。RUNTIME 默认为活动或当前 buffer 的 Runtime；TARGET-REF 可选记录持有该动作条的 Host 引用。

**语义。** 显示紧凑动作条并挂载瞬态键表，按对应助记键立即执行并关闭，按 Escape 干净收起且不打扰外层模态框。

**返回。** 打开成功返回非 nil，ACTIONS 为空返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**参见。** `etaf-action-menu-close`、`etaf-item-actions-open`。

#### Function: etaf-action-menu-close (&optional runtime)

关闭 RUNTIME 上当前活动的 `etaf-action-menu`。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**返回。** 关闭了活动动作条返回非 nil，否则返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**参见。** `etaf-action-menu`。

#### Function: etaf-item-actions-open (host-ref &optional runtime)

在已挂载 RUNTIME 中为已提交的 HOST-REF 展开第三层条目动作条。

**参数。** HOST-REF 是声明了 `:item-actions` 的已提交 Host 引用。RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 聚焦 HOST-REF 并记住先前的焦点，把数字键 `1` 到 `9` 独占分配给该条目的 `:item-actions`，令 Escape 优先于外层 `:on-dismiss` 收起动作条，并触发一次视觉提示脉冲。

**返回。** 展开成功返回非 nil，HOST-REF 未声明动作时返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

#### Function: etaf-item-actions-open-current (&optional runtime)

在已挂载 RUNTIME 中为当前焦点最近的 Host 展开第三层 `:item-actions` 动作条。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 从当前焦点（或光标）向外沿活动键盘作用域链查找首个声明 `:item-actions` 的 Host，并委托给 `etaf-item-actions-open`。作为交互命令默认绑定在 `:actions` 标准槽位（默认 `"."`）。

**返回。** 展开动作条的 Host 引用；无可用动作时返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-item-actions-open 'track-1 runtime)`

**参见。** `etaf-item-actions-close`、`etaf-item-actions-trigger`、`:item-actions`。

#### Function: etaf-item-actions-close (&optional runtime restore-focus)

关闭已挂载 RUNTIME 中当前打开的第三层条目动作条。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。RESTORE-FOCUS 非 nil 时把焦点恢复到打开前记住的 Host。

**语义。** 把数字键 `1..9` 归还给外层活动区域，刷新编译键表与视觉提示快照，不影响外层模态框或视图状态。

**返回。** 关闭了活动动作条返回非 nil，否则返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-item-actions-close runtime t)`

**参见。** `etaf-item-actions-open`、`etaf-item-actions-active-target`。

#### Function: etaf-item-actions-active-target (&optional runtime)

返回 RUNTIME 中当前持有第三层动作条的 Host 引用，未展开时返回 nil。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 未展开第三层时返回 nil。

**返回。** Host 引用或 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-item-actions-active-target runtime)`

**参见。** `etaf-item-actions-open`、`etaf-item-actions-close`。

#### Function: etaf-item-actions-trigger (key-or-digit &optional runtime)

在 RUNTIME 当前展开的动作条里触发 KEY-OR-DIGIT 对应的动作。

**参数。** KEY-OR-DIGIT 为单键助记字符（如 `"x"`）或从 1 开始的整数序号。RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 查找当前活动动作条的匹配条目，关闭动作条并在 batch 之外执行对应命令。

**返回。** 找到并执行了动作返回非 nil，否则返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-item-actions-trigger "x" runtime)`

**参见。** `etaf-action-menu`、`etaf-item-actions-open`、`etaf-item-actions-close`。

#### Variable: etaf-key-quick-jump

触发内建作用域快捷跳转标签的按键序列（默认 `"M-f"`，设为 nil 关闭）。

**语义。** 作为非保留兜底绑定，优先级低于 Host `:keys` 与扩展键层，应用或第三方跳转扩展可无冲突覆盖。

**参见。** `etaf-quick-jump`、`etaf-key-quick-jump-alphabet`。

#### Variable: etaf-key-quick-jump-alphabet

供 `etaf-quick-jump` 生成无前缀冲突标签的主键行字母表（默认 `"asdfghjklqwertyuiop"`）。

**参见。** `etaf-quick-jump`。

#### Variable: etaf-key-caret-toggle

开关只读文本光标（`caret`）状态的按键序列（默认 `"C-c v"`，设为 nil 关闭）。

**语义。** 作为非保留兜底绑定，应用按需可覆盖；鼠标点击非控件可选文本也会自动进入同一 `caret` 状态。

**参见。** `etaf-caret-enter`、`etaf-caret-exit`、`etaf-caret-toggle`、`etaf-caret-active-p`。

#### Variable: etaf-key-palette-open

打开统一命令面板 `etaf-palette` 的按键序列（默认 `":"`，设为 nil 关闭）。

**语义。** 作为非保留兜底绑定，优先级低于 Host `:keys` 与扩展键层。

#### Variable: etaf-key-focus-echo

非 nil（默认 `t`）时，键盘焦点移到带有字符串 `:help-echo` 的 Host 上会在回显区静默提示说明文字，不写入 `*Messages*`。

#### Variable: etaf-key-auto-ascii-on-navigation

非 nil（默认 `t`）时，从输入或直通状态切回 `navigation` 导航态会自动关闭活动 Emacs 输入法（macOS 下存在 `mac-select-input-source` 时同步切回 ASCII 键盘），保证单键快捷键立即可用。

**参见。** `etaf-key-navigation-enter-hook`。

#### Hook: etaf-key-navigation-enter-hook

键盘状态切换回 `navigation`（例如提交或取消原位输入、结束原始直通）时运行的 abnormal hook，传入唯一参数 RUNTIME。

**参见。** `etaf-key-auto-ascii-on-navigation`。

#### Function: etaf-quick-jump (&optional pane-only runtime)

在已挂载 RUNTIME 的当前模态作用域内，为所有可见可交互 Host 叠绘无前缀冲突的快捷跳转标签。

**参数。** PANE-ONLY（交互前缀参数 `C-u`）非 nil 且存在活动面板时仅标注当前面板内的元素。RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 生成无前缀冲突的主键行编码，用 `:ui-cue-flash-*` Theme token 绘制浮动角标并挂接瞬态键表，输入标签字母直达并激活目标，Backspace 退格，Escape 取消清理。

**返回。** 当前展示的 `(CODE . REF)` 关联列表，无可见目标时返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-quick-jump nil runtime)`

**参见。** `etaf-quick-jump-input`、`etaf-quick-jump-cancel`、`etaf-key-quick-jump`。

#### Function: etaf-quick-jump-input (keys &optional runtime)

向 RUNTIME 当前活动的快捷跳转会话输入标签字符序列 KEYS。

**参数。** KEYS 为标签字符串。RUNTIME 默认为活动或当前 buffer 的 Runtime。

**返回。** `:activated`、`:prefix` 或 `:cancelled`。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-quick-jump-input "a" runtime)`

**参见。** `etaf-quick-jump`、`etaf-quick-jump-cancel`。

#### Function: etaf-quick-jump-cancel (&optional runtime)

取消并清理已挂载 RUNTIME 上当前活动的快捷跳转叠层与瞬态键表。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**返回。** 非 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-quick-jump-cancel runtime)`

**参见。** `etaf-quick-jump`。

#### Function: etaf-caret-enter (&optional runtime pane position)

在已挂载 RUNTIME 上进入只读 Emacs 文本光标（`caret`）状态。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。可选 PANE 把光标移动与选区锁定在该分栏或滚动 Ebox 节点内；可选整数 POSITION 直接把 point 放在该缓冲区位置。

**语义。** 显示用户原生 Emacs 光标，把 `ebox-allow-text-selection` 设为 `t`，将 `ebox-cursor-locked-pane` 锁定到目标分栏，接管分栏内的 Emacs 光标移动、`set-mark-command`（`C-SPC`）、Shift 选区、`kill-ring-save`（`M-w`）、`isearch`（`C-s`/`C-r`）与 `Tab`/`S-Tab` 分栏切换，同时屏蔽未绑定的单字母应用快捷键。点击非控件可选文本时会自动触发该状态。

**返回。** `t`。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-caret-enter runtime)`

**参见。** `etaf-caret-exit`、`etaf-caret-toggle`、`etaf-caret-active-p`。

#### Function: etaf-caret-exit (&optional runtime)

在 RUNTIME 上退出只读文本光标（`caret`）状态并回到 `navigation` 状态。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 取消活动选区，清除 `ebox-cursor-locked-pane`，在不改变滚动偏移的前提下恢复进入前的 `cursor-type` 与 `ebox-allow-text-selection`，并把按键控制权交还 `navigation` 状态。点击空白与分割线等非文本区域、点击交互控件、开启输入会话，或按下 `Escape`、`q`、`etaf-key-caret-toggle` 及无活动选区时的 `C-g`（有选区时首次 `C-g` 仅取消选区并保留光标）均会自动退出。

**返回。** `nil`。

**错误。** 显式传入未挂载 RUNTIME 时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-caret-exit runtime)`

**参见。** `etaf-caret-enter`、`etaf-caret-toggle`、`etaf-caret-active-p`。

#### Function: etaf-caret-toggle (&optional runtime)

在已挂载 RUNTIME 上开关只读 Emacs 文本光标（`caret`）状态。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 当前处于 `caret` 状态时调用 `etaf-caret-exit`，否则调用 `etaf-caret-enter`。

**返回。** 进入 `caret` 状态返回非 nil，退出返回 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-caret-toggle runtime)`

**参见。** `etaf-caret-enter`、`etaf-caret-exit`、`etaf-caret-active-p`、`etaf-key-caret-toggle`。

#### Function: etaf-caret-active-p (&optional runtime)

当已挂载 RUNTIME 正处于只读文本光标（`caret`）状态时返回非 nil。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**返回。** 布尔值。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-caret-active-p runtime)`

**参见。** `etaf-caret-enter`、`etaf-caret-exit`、`etaf-caret-toggle`。

#### Function: etaf-keys-effective-bindings (&optional runtime)

返回已挂载 RUNTIME 的编译后有效按键表。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 读取同时驱动实时分发与 `etaf-help-data` 的单一真源表。每项为拷贝后的 plist，含 `:key`、`:label`、`:source`、`:kind`（`application`、`region`、`extension` 或 `framework`）及可选 `:events`、`:shadowed-by`、`:conflict-note`。

**返回。** 绑定 plist 列表。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-keys-effective-bindings runtime)`

**参见。** `etaf-keys-check-conflict`、`etaf-help-data`。

#### Function: etaf-keys-check-conflict (key &optional runtime)

检查 KEY 是否与框架保留键或 RUNTIME 当前有效绑定冲突。

**参数。** KEY 为 `kbd` 字符串或按键向量。RUNTIME 为可选的已挂载 Runtime。

**语义。** 先检框架保留首事件，再检与 RUNTIME 当前编译表中的完全匹配或前缀重叠，作为扩展与工具统一的冲突判定真源。

**返回。** 无冲突返回 nil，否则返回 `(:kind :key :owner :reason)`。

**错误。** KEY 不是合法按键描述或向量时抛错。

**示例。** `(etaf-keys-check-conflict "M-f" runtime)`

**参见。** `etaf-keys-effective-bindings`、`etaf-keymap-reserved-events`。

#### Function: etaf-transient-begin (bindings &key keep-pred on-exit on-cancel prompt)

安装遵守 ETAF 键盘不变量的临时键表。

**参数。** BINDINGS 为稀疏 keymap 或 `(KEY COMMAND)` 列表；KEEP-PRED 透传给 `set-transient-map`；ON-EXIT 在临时态结束时至多运行一次；BINDINGS 未绑定 `[escape]` 时按 Escape 会调用 ON-CANCEL；PROMPT 为字符串时以 `message` 提示。

**语义。** 拒绝任何绑定原生 `C-g` 的声明，保证 Escape 干净取消，并返回零参退出函数供显式关闭。

**返回。** 零参退出函数。

**错误。** BINDINGS 非法或试图绑定 `C-g` 时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-transient-begin '(("a" . my-action)) :prompt "请选择：")`

**参见。** `etaf-runtime-set-dismiss-handler`。

#### Function: etaf-runtime-set-dismiss-handler (runtime handler)

在已挂载 RUNTIME 上设置或清除兜底 Escape 关闭回调 HANDLER。

**参数。** RUNTIME 为已挂载 Runtime；HANDLER 为零参函数或 nil。

**语义。** 当活动作用域链上没有 Host 声明 `:on-dismiss`（且不在内层局部/模态边界内）时由 Escape 触发。供浮动面板宿主（`etaf-posframe-*`）把 Escape 收口进 ETAF 单槽位键表，避免叠装额外 emulation map。

**返回。** HANDLER。

**错误。** RUNTIME 未挂载或 HANDLER 既不是函数也不是 nil 时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-runtime-set-dismiss-handler runtime #'close-panel)`

**参见。** `:on-dismiss`、`etaf-transient-begin`。

## 用 Escape 关闭

<!-- index: Escape; 关闭 -->

Escape 是框架键，用来关闭最近的可以关闭的东西。这一层从焦点向外在作用域链里找最近的、启用的、带 `:on-dismiss` 的 Host，并派发该回调；键不需要 Host 上任何绑定就能工作，被禁用的内层控件也不会让它背后的对话框无法关闭。`C-g` 有意不绑到这个行为：它保留 Emacs 的 keyboard quit 语义。[事件](events.md#property-on-dismiss)定义该回调与包含搜索的模态作用域。

## 帮助与命令面板

<!-- index: 帮助; 命令面板; etaf-help; etaf-palette -->

两个界面呈现键盘状态。帮助用于阅读：它列出当前作用域能到达的东西，从不运行任何命令。命令面板用于运行：它按名字提供带标签的命令与可聚焦控件。两者都是普通 Lisp 入口，应用因此可以从自己的菜单打开它们，而不只是靠框架键。

#### Function: etaf-help (&optional runtime)

在已挂载 RUNTIME 的原有 buffer 内打开只读快捷键模态框。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 在事件或响应式批次中调用时，先等待其待处理工作发布。在模态框取得焦点前捕获有效作用域：带标签的 Host 键、实际生效的应用本地 keymap、框架导航、区域入口、作用域内的 `:help` 说明以及可读的控件名称。复用原有 buffer、Emacs window 和应用 Runtime，不创建帮助 buffer 或拆窗。重复调用复用打开时的快照。打开前结束原生编辑并保留已接受的输入，然后由最近启用的 `:on-help-open` 回调准备应用，再捕获快照；回调的错误或 quit 中止打开。核心呈现支持滚动；加载 etaf-ui 后使用可搜索的 `etaf-key-help` 呈现。查看说明不会执行对应命令。Escape 先退出正在进行的搜索编辑，再关闭帮助；点击遮罩也会关闭，且不会激活背景。帮助打开期间，原生窗口从画布顶部显示，保证根浮层模态框可见。关闭后恢复仍有效的入口与原窗口位置；呈现器被拒绝时也恢复原位置。应用后台更新继续进行，但不改变已捕获的作用域。

**返回。** 应用 buffer。

**错误。** Runtime 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-help runtime)`

**参见。** `etaf-help-close`、`etaf-help-data`、`etaf-help-view-function`、`etaf-palette`、`:keys`。

#### Function: etaf-help-close (&optional runtime)

关闭 buffer 内的帮助，恢复仍有效的焦点与窗口起始位置。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** 只释放帮助界面及其编辑会话，保留应用、业务状态和节点滚动位置。在事件或响应式批次内调用时，等模态框移除发布后再恢复焦点与原生窗口起始位置；该恢复不会覆盖新打开的帮助，也不干预同一批次内已经卸载的 Runtime。不重新聚焦已删除的入口。C-g 保持 Emacs 原生中断语义，不是关闭命令。卸载应用也会释放帮助及其快照。

**返回。** 帮助原本打开时返回非 nil，否则为 nil。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

#### Function: etaf-help-data (&optional runtime)

返回有效键盘作用域的防御性快照，其中不含可执行回调。

**参数。** RUNTIME 默认为活动或当前 buffer 的 Runtime。

**语义。** plist 包含字符串 `:title` 和 `:scope`，以及 `:groups`、`:notes` 和 `:controls`。每组包含 `:title`、`:source`、`:kind`（`application`、`framework` 或 `regions`）与 `:entries`；每个条目包含 `:key`、`:label`、`:source`，以及可选的按键向量 `:events`。说明取自作用域内 Host 的 `:help` 字符串；控件仅为可读名称，不含回调。近层 Host 键即使没有标签也会遮蔽外层绑定。本地实际生效的 keymap 补充其余条目，优先使用原生 menu-item 标签，否则取命令文档首行；无关的全局 minor mode 不属于应用帮助。帮助打开时返回打开时的快照。可变字符串、向量和列表均已复制，修改返回值不会影响应用或后续快照。

**返回。** 快照 plist。

**错误。** RUNTIME 未挂载时报 `error→ etaf-runtime-error`。

#### Variable: etaf-help-view-function

选择帮助呈现器，而不让核心反向依赖组件目录。

**语义。** nil（默认）使用核心的可滚动模态框；非 nil 时为接收 DATA 和 CLOSE、返回根浮层模态 View 的函数。DATA 遵循 `etaf-help-data`，CLOSE 是零参数关闭回调。View 继承打开位置 Host 的 Context 和挂载生命周期，不得创建 buffer 或 window，也不得执行列表中的业务命令。加载 etaf-ui 时仅在此值为 nil 时安装目录呈现器，保留既有自定义呈现器。呈现失败后应用保持可用，并可重试。

**参见。** `etaf-help`、`etaf-key-help`。

#### Function: etaf-palette (&optional runtime)

按名字选择并运行已挂载 RUNTIME 的命令或控件。

**参数。** RUNTIME 默认为活动 Runtime。

**语义。** 候选覆盖当前作用域内全部可达 `:keys`（省略标签时按标准槽位、文档首行、符号名或键名补齐，经 `etaf-key-app-overrides` 解绑的命令也保持可达）、作用域内可见区域跳转、内建的 `etaf-quick-jump` 与 `etaf-caret-toggle`、存在 `:on-dismiss` Host 时的 `Close` 条目、按 `:aria-label` 或绘制文本命名的可聚焦控件，以及局部/模态边界之外的 `etaf-palette-providers`。选按键执行命令，选区域移动焦点，选控件聚焦并派发 press；重名条目自动附加数字后缀。通过 `M-x etaf-palette` 或在 `etaf-help` 中按 `P` 打开（`etaf-ui` 中的 `etaf-ui-command-palette` 则是供应用渲染自定义命令列表的无状态 UI 目录组件）。

**返回。** 所选命令的结果，或 nil。

**错误。** 作用域没有候选时报 `error→ user-error`，消息 `"No ETAF command is reachable here"`；Runtime 未挂载时报 `error→ etaf-runtime-error`。

**示例。** `(etaf-palette runtime)`

**参见。** `etaf-help`、`:keys`、`:on-dismiss`。

## Ebox buffer 模式

<!-- index: ebox-buffer-mode; keymap; 画布输入 -->

已挂载的 buffer 是应用输出，不是可编辑文本。`ebox-mount` 因此开启 `ebox-buffer-mode`，这个 minor mode 的键表把常用的阅读键变成导航，并阻止未绑定的打印键把自己插入画布。

#### Function: ebox-buffer-mode (&optional arg)

已挂载 Ebox buffer 的 minor mode。

**参数。** ARG 与任何 minor mode 一样切换模式；nil 切换，正参数开启，负参数关闭。

**语义。** `ebox-mount` 开启该模式，`ebox-unmount-buffer` 关闭它，应用不直接管理。模式开启时，它的键表铺在 buffer 上，overline margin 归零以免上边框增加行高，paren 高亮关闭因为画出的文本不是代码。原生输入会话取走它编辑需要的键。模式还让画布免于选区：在画布上激活的 mark 会被拒绝。

**返回。** 切换后的模式变量。

**错误。** 无。

**示例。** `(ebox-buffer-mode 1)`

**参见。** `ebox-buffer-mode-map`、`ebox-mount`。

#### Variable: ebox-buffer-mode-map

已挂载 Ebox buffer 的键表：滚动、焦点导航与激活。

**语义。** 键表覆盖整个阅读与导航面：滚轮、fringe 与 margin 的滚动事件与水平滚轮 swipe；`n`/`p`、`C-v`/`M-v`、SPC/S-SPC、`<next>`/`<prior>` 以及 `scroll-up-command`/`scroll-down-command` 的重映射；`q` 关闭窗口；Tab 与 S-Tab 移动焦点；RET 与 return 激活；方向键与 `C-n`/`C-p`/`C-b`/`C-f` 运行 `ebox-focus-direction`，该方向没有焦点停靠点时滚动；Home/End 与 `M-<`/`M->` 到达组或作用域的首末停靠点；`mouse-movement` 更新悬停内容。未绑定的打印键被抑制，而不是留给自插入，因此挂载的画布不会意外变成可编辑的。应用在加载 Ebox 之后定制该键表以修改共享绑定；ETAF 把 Host 键与框架键叠在它上面。

**返回。** 不适用；变量保存键表。

**参见。** `ebox-buffer-mode`、`etaf-keymap-reserved-events`。

## Ebox keymap

<!-- index: 原生 keymap; 激活绑定; 手势绑定 -->

Ebox 让库作者创建原生 keymap，其交互形态与 ETAF 把 Host 回调降级进去的形态相同。键表可以在标准键上激活、把额外序列绑到零参回调，或者在主键拖拽手势上接收回调并带可选的锁定修饰键。

#### Function: ebox-keymap-create (&rest options)

从 OPTIONS 创建原生 keymap。

**参数。** OPTIONS 是一个 plist，键有：`:activate`，零参回调，绑定 RET、return、SPC 以及——没有同时声明拖拽手势时——主鼠标键；`:bindings`，按键描述或向量到零参回调的 alist；`:drag`，逐阶段接收手势的一参回调；`:drag-lock-modifier`，`shift`、`control`、`meta`、`super` 或 `hyper` 之一，让拖拽跨过按键释放继续存活；`:drag-edge`，任何非 nil 值，让拖拽停在或越过窗口边缘带时报告 `edge` 阶段。锁定修饰键需要 `:drag`；格式错误的选项或回调在创建键表时报错。

**语义。** 返回的 keymap 是普通 Emacs keymap，适用于 Ebox 画在节点上的 `:keymap` 文本属性。激活绑定占用主键序列，使按压既不开始区域选择也不到达全局命令，并且只在释放落在同一个拥有者上时激活；拖拽绑定占用整个主键序列，并通过手势回调转发移动，plist 带阶段、事件、节点、窗口、buffer、起始与当前像素位置、位移、指针越出文本区的距离以及取消原因。给出 `:drag-edge` 时，回调还会收到带 `:edges` 与 `:elapsed` 的 `edge` 阶段；引擎只报告意图，滚动归应用所有，见[拖拽与手势](dragging-and-gestures.md#边缘意图与滚动)。同时有纯按压与序列绑定的键表会拒绝一个序列成为另一个的前缀，与应用键层拒绝「一个键既运行又开启序列」完全一样。ETAF 就用这个原语构建 Host keymap，因此 `:on-press` Host 的行为像 `:activate` 绑定，`:on-drag` Host 像 `:drag` 绑定。

**返回。** 新的 keymap。

**错误。** 未知或重复的选项、支持的集合之外的锁定修饰键、没有 `:drag` 的锁定修饰键、不是函数的 `:drag`、不是 alist 的 `:bindings`、值不是函数的绑定、既不是字符串也不是向量的键、空键、不接受零参的回调、与已有键重叠的绑定，都报 `error→ error` 并给出违规值。

**示例。** `(ebox-keymap-create :activate (lambda () (save)) :bindings '(("C-r" #'reload)))`

**参见。** [事件](events.md#property-on-drag)、`:keys`、`ebox-mount`。

## 作用域键层

<!-- index: 模拟按键表; 编译键表; 作用域链 -->

这一层采用单槽位四态编译式 keymap（`navigation`、`editing`、`passthrough`、`transient`），在每个 Runtime buffer 的 buffer-local `emulation-mode-map-alists` 顶部独占唯一槽位，从而先于 buffer 自己的键表而不改写它们。因此应用把按键声明在 Host `:keys` 上，这些键自动出现在 `?` 帮助与 `:` 命令面板里，遵守模态作用域与禁用 Host，也不会破坏框架保留键。在 `navigation` 态，键层按轻量签名缓存把当前焦点作用域链编译成真正的原生 Emacs keymap 与结构化真源表，仅对指针/滚轮 `:keys`、非边界多窗格 point 动态分派与下层画布回退保留 `:filter`。由于编译链在 `:focus-scope`（`modal` 或 `local`）处停止并由边界守卫表隔离未绑定打印键，打开的对话框在构造上就是隔离的。

序列冲突是结构性的而非运行时的：注册一个扩展了别的绑定的序列，或反过来被别人扩展，都是 render error，因此表里永远不会出现歧义前缀。Vim 字母的方案检查是同一思路用在方向键上：冲突在方案改变之前就被报告。

## 键层扩展端口

<!-- index: 键层扩展; 基础键表钩子; 作用域内省; 回退绑定 -->

工作区外壳等高层子系统通过以下钩子、变量与查询辅助函数，把工作区窗格、命令面板、快捷跳转、缓冲区内帮助与关闭处理挂到 ETAF 单槽位键层上，无需调用内部函数。

#### Hook: etaf-keys-base-binding-functions

重建 `etaf-base-map` 时以 `(MAP MODAL-P)` 运行的 abnormal hook。

**语义。** 每个函数把最低优先级回退绑定（通常经 `etaf-keys-bind-fallback`）写入 MAP；构建模态基础键表时 MODAL-P 非 nil。

#### Variable: etaf-keys-pane-provider-function

可选函数 `(RUNTIME)`，返回 RUNTIME 的窗格作用域信息 plist，或 nil。

**语义。** 返回含 `:panes`（当前作用域内可见窗格）、`:all-panes`（RUNTIME 全部窗格）与 `:active-pane`（当前活动窗格 plist，含 `:id`、`:label`、`:ref` 与可选 `:keymap`）的 plist。由 ETAF 工作区窗格层自动安装。

#### Hook: etaf-keys-pane-focus-hook

键盘焦点移至 Host REF 时以 `(RUNTIME REF)` 运行的 abnormal hook。

**语义。** 供窗格管理器在焦点移动时记住每个窗格最近一次聚焦的控件。

#### Variable: etaf-keys-pane-cycle-function

可选函数 `(RUNTIME DELTA)`，在按 Tab 与 S-Tab 时循环切换工作区窗格。

**语义。** DELTA 为 `1`（向前）或 `-1`（向后）；已接管该步移动时返回非 nil，让核心 Tab 焦点遍历让位。

#### Hook: etaf-keys-modal-guard-functions

以 `(RUNTIME BOUNDARY-P)` 运行的 abnormal hook，返回位于活动作用域键表之下的守卫 keymap。

**语义。** 每个函数返回 nil、单个 keymap 或 keymap 列表，在导航态键表合成期间插在活动作用域自身键表之下。

#### Hook: etaf-keys-dismiss-functions

按 Escape 关闭扩展层时以 `(RUNTIME &optional QUERY-ONLY)` 运行的 abnormal hook。

**语义。** QUERY-ONLY 非 nil 时仅查询当前是否存在可关闭的扩展层；否则关闭该层并在已处理时返回非 nil。

#### Variable: etaf-keys-help-active-function

可选函数 `(RUNTIME)`，在 RUNTIME 的缓冲区内键盘帮助界面打开时返回非 nil。

#### Variable: etaf-keys-close-function

可选零参函数，当应用未绑定 `q` 时由回退 `q` 调用。

#### Hook: etaf-keys-reserved-event-functions

零参函数组成的 abnormal hook，返回禁止扩展键层绑定的额外保留事件向量列表。

#### Function: etaf-keys-rebuild-base-maps ()

重建 `etaf-base-map`（运行 `etaf-keys-base-binding-functions`）并刷新全部已挂载 Runtime 的合成键表栈。

#### Function: etaf-keys-sync (runtime &optional force)

同步已挂载 RUNTIME 的合成键表栈。

**参数。** RUNTIME 默认取活动或当前缓冲区的已挂载 Runtime；FORCE 非 nil 时绕过作用域签名缓存立即重新编译。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-bind-fallback (map key command)

仅在下层缓冲区键表未占用 KEY 时，把 MAP 中的 KEY 绑定到 COMMAND。

**参数。** MAP 为 keymap；KEY 为 `kbd` 字符串或按键向量；COMMAND 为交互命令或零参函数。

#### Function: etaf-keys-chain (runtime &optional from)

返回 RUNTIME 中从 FROM（或当前焦点/point）向外到最近作用域边界或根部的活动 Host 引用链。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-boundary-p (runtime ref)

当 Host REF 是 RUNTIME 中的 `:focus-scope`（`local` 或 `modal`）边界时返回非 nil。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-scope-root (runtime &optional from)

返回 RUNTIME 中自 FROM（或当前焦点/point）起活动键盘作用域对应的 Ebox 根节点。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-scope-stops (runtime)

返回 RUNTIME 活动键盘作用域内按引擎顺序排列的 Ebox 焦点停靠点节点列表。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-dismiss-ref (runtime chain)

返回 RUNTIME 中 CHAIN 上最近的启用且声明 `:on-dismiss` 的 Host 引用，没有则返回 nil。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-run (runtime ref command)

在已挂载 RUNTIME 的事件批次中为 Host REF 执行 COMMAND。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-scope-info (runtime)

返回 RUNTIME 当前活动合成键表的作用域信息 plist，必要时先同步键表栈。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-keys-keymap-metadata (map &optional sym)

返回为 keymap MAP 或 keymap 符号 SYM 记录的帮助元数据 plist `(:name :group :entries)`，未记录时返回 nil。

#### Function: etaf-keys-resolve-binding-key (runtime entry)

结合 `etaf-key-standard-actions` 与 `etaf-key-app-overrides`，解析 RUNTIME 中按键条目 ENTRY 实际生效的键串或向量，被解绑时返回 nil。

#### Function: etaf-keys-reserved-events ()

返回对扩展键层与输入键表保留的事件向量列表，合并核心保留事件与 `etaf-keys-reserved-event-functions` 的返回值。

#### Function: etaf-runtime-key-layers (runtime)

返回已挂载 RUNTIME 上登记的扩展键层 alist。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

#### Function: etaf-runtime-active-keymap (runtime)

返回 RUNTIME 当前合成的活动 keymap，没有则返回 nil。

**错误。** RUNTIME 未挂载时抛出 `error→ etaf-runtime-error`。

## 错误与恢复

<!-- index: 键盘错误; 键校验 -->

键盘问题按发现时机分开。格式错误或冲突的 `:keys` 值、绑定保留键、以打印键开头的序列都在 Host 提交时报 `error→ etaf-renderer-error`，消息点名条目。非函数的 `:on-direction` 在提交时失败；非法返回值在方向运行时失败，报 `error→ etaf-event-error`。`etaf-direction` 用 `etaf-event-error` 拒绝未知方向。`etaf-palette` 没有可达候选时是 `user-error`，而解析不到任何东西的键根本不是错误：它落回 buffer 的键表，挂载画布因此能与用户的编辑命令共存。
