# 文本度量

`etaf-text-metrics` 是供 `ekp`、`ebox` 及下游排版引擎共用的底层文本度量与 Unicode 指标层。它只依赖 Emacs 29.1，不依赖其他外部包。本章文档化其全部十四个公共函数，覆盖五个部分：带 buffer 上下文的像素测量、CJK 与避头尾字符分类、Unicode 字符簇与零宽附着判断、窗口可用宽度计算，以及带防抖的显示变化监听。关于 Ebox 如何在这些原语之上完成文本节点换行与缓存，见[文本](text.md)。

## 模型

<!-- index: 文本度量; 显示局部变量; 避头尾; 字符簇; 显示监听器 -->

排版引擎共用四类依赖 Emacs 显示状态或 Unicode 字符表、但独立于盒模型和段落结构的底层问题：按指定 buffer 的局部 face 与显示设置测量字符串像素宽、判定 CJK 字符与避头尾（kinsoku）断行边界、保持多码点字符簇完整，以及感知窗口可用像素宽或字体和主题何时发生变化。把这些原语集中在 `etaf-text-metrics` 里，可确保 `ekp` 与 `ebox` 对像素宽度、避头尾字符集、字符簇边界与显示变更失效保持一致。

所有字符分类与字符簇函数都是纯谓词或纯索引扫描器。像素测量在安全时走 Emacs 31 双参数 `string-pixel-width` 快路径，否则把目标 buffer 中由 `etaf-text-metrics-buffer-locals` 列出的规范显示局部变量同步到单个可复用的隐藏测量 buffer 中再测。显示变化监听维护一张按键索引的注册表，首个监听者加入时懒加载 Emacs 钩子，最后一个监听者注销时卸除全部钩子、定时器和 Emacs 29 主题回退 advice。

## 像素测量

<!-- index: 像素宽度; 像素尺寸; buffer 局部显示变量 -->

这组函数按指定 buffer 的 face 重映射、文字缩放、显示表、制表符宽度与行设置测量渲染后的像素尺寸，并暴露会影响度量缓存失效的规范局部变量清单。

#### Function: etaf-text-metrics-string-pixel-width (string &optional buffer)

按 BUFFER 的显示局部变量返回 STRING 渲染后的像素宽度。

**参数。** STRING 是待测字符串。BUFFER 是可选的存活 buffer、buffer 名称字符串或 nil（默认为当前 buffer）。

**语义。** 先校验 STRING 并解析 BUFFER。空字符串直接返回 0。在支持双参数 `string-pixel-width` 的 Emacs 31 及以上版本中，若 BUFFER 没有局部 `buffer-display-table`、没有影响 STRING 中制表符的局部 `tab-width`，且动态绑定的 `face-remapping-alist` 未偏离 BUFFER 的局部值，则直接委托双参数 `string-pixel-width`。否则把 BUFFER 中 `etaf-text-metrics-buffer-locals` 的有效覆盖项同步到可复用隐藏测量 buffer（关闭 `display-line-numbers`、`line-prefix` 与 `wrap-prefix` 并启用 `truncate-lines`），再调用 `buffer-text-pixel-size` 测量。

**返回。** 非负整数像素宽度。

**错误。** STRING 不是字符串时报 `error→ wrong-type-argument`（谓词 `stringp`）；BUFFER 既不是 nil 也不是 buffer 或字符串时报 `error→ wrong-type-argument`（谓词 `bufferp`）；BUFFER 名称不存在或对应 buffer 已关闭时报 `error→ error`。

**示例。**

```elisp
(etaf-text-metrics-string-pixel-width "")
;; ⇒ 0
```

**参见。** `etaf-text-metrics-string-pixel-size`、`etaf-text-metrics-buffer-locals`、`etaf-string-pixel-width`。

#### Function: etaf-text-metrics-string-pixel-size (string &optional buffer)

按 BUFFER 的显示设置返回 STRING 渲染后的像素尺寸 `(WIDTH . HEIGHT)`。

**参数。** STRING 是待测字符串。BUFFER 是可选的存活 buffer、buffer 名称字符串或 nil（默认为当前 buffer）。

**语义。** 校验 STRING 并解析 BUFFER，再把 BUFFER 在 `etaf-text-metrics-buffer-locals` 中的有效覆盖项同步到可复用隐藏测量 buffer，并用 `buffer-text-pixel-size` 计算像素宽和高。

**返回。** 非负整数点对 `(WIDTH . HEIGHT)`，单位为像素。

**错误。** STRING 不是字符串时报 `error→ wrong-type-argument`（谓词 `stringp`）；BUFFER 类型不合法时报 `error→ wrong-type-argument`（谓词 `bufferp`）；BUFFER 不存在或已关闭时报 `error→ error`。

**示例。**

```elisp
(car (etaf-text-metrics-string-pixel-size ""))
;; ⇒ 0
```

**参见。** `etaf-text-metrics-string-pixel-width`、`etaf-text-metrics-buffer-locals`。

#### Function: etaf-text-metrics-buffer-locals ()

返回一份新列表，列出影响字形与行渲染尺寸的规范显示 buffer 局部变量符号。

**语义。** 返回包含 `face-remapping-alist`、`text-scale-mode-amount`、`buffer-face-mode-face`、`buffer-display-table`、`overline-margin`、`line-spacing`、`tab-width`、`default-text-properties`、`char-property-alias-alist` 与 `bidi-paragraph-direction` 的新拷贝。调用方可据此构造缓存键，使其与 `etaf-text-metrics-string-pixel-width` 和 `etaf-text-metrics-string-pixel-size` 读取的变量集保持一致。修改返回列表不影响内部状态。

**返回。** 由变量符号组成的新列表。

**示例。**

```elisp
(and (memq 'tab-width (etaf-text-metrics-buffer-locals)) t)
;; ⇒ t
```

**参见。** `etaf-text-metrics-string-pixel-width`、`etaf-text-metrics-string-pixel-size`。

## CJK 与避头尾分类

<!-- index: CJK 码点区间; 全角标点; 避头尾规则 -->

这四个谓词用于 CJK 断行与中日文避头尾（kinsoku）行首行尾禁则判断。它们均无副作用，传入不匹配值或非字符值时返回 nil。

#### Function: etaf-text-metrics-cjk-char-p (char)

CHAR 落在规范 CJK 表意文字、假名、谚文、CJK 标点符号或全角区间内时返回非 nil。

**参数。** CHAR 是字符码点（整数）。

**语义。** 覆盖谚文字母（`U+1100..U+11FF`、`U+A960..U+A97F`）、CJK 部首、符号、标点、假名、注音与兼容区（`U+2E80..U+33FF`、`U+F900..U+FAFF`、`U+FE10..U+FE1F`、`U+FE30..U+FE6F`）、基本面与 SIP/TIP 扩展区统一表意文字（`U+3400..U+4DBF`、`U+4E00..U+9FFF`、`U+20000..U+3FFFF`）、谚文音节（`U+AC00..U+D7FF`）与半角全角形式（`U+FF00..U+FFEF`）。非整数返回 nil。

**返回。** CHAR 属于规范 CJK 或全角区间时返回非 nil，否则返回 nil。

**示例。**

```elisp
(list (and (etaf-text-metrics-cjk-char-p ?汉) t)
      (and (etaf-text-metrics-cjk-char-p ?a) t))
;; ⇒ (t nil)
```

**参见。** `etaf-text-metrics-cjk-fullwidth-punct-p`、`etaf-text-metrics-kinsoku-no-start-p`。

#### Function: etaf-text-metrics-cjk-fullwidth-punct-p (char)

CHAR 是全角 CJK 标点字符（不含全角字母数字与 `U+3000` 表意空格）时返回非 nil。

**参数。** CHAR 是字符码点（整数）。

**语义。** 匹配 `U+3001..U+303F`、`U+FE10..U+FE1F`、`U+FE30..U+FE6F` 与 `U+FF01..U+FF60`，排除全角拉丁字母与数字（`U+FF10..U+FF19`、`U+FF21..U+FF3A`、`U+FF41..U+FF5A`）和 `U+3000` 全角空格。非整数返回 nil。

**返回。** CHAR 为全角 CJK 标点时返回非 nil，否则返回 nil。

**示例。**

```elisp
(list (and (etaf-text-metrics-cjk-fullwidth-punct-p ?。) t)
      (and (etaf-text-metrics-cjk-fullwidth-punct-p ?Ａ) t))
;; ⇒ (t nil)
```

**参见。** `etaf-text-metrics-cjk-char-p`、`etaf-text-metrics-kinsoku-no-start-p`。

#### Function: etaf-text-metrics-kinsoku-no-start-p (char)

按避头尾规则 CHAR 不得位于换行后行首时返回非 nil。

**参数。** CHAR 是字符码点。

**语义。** 通过预构建字符表做 O(1) 查询，涵盖闭合括号、句读与顿号、叠字号、长音符、拉丁闭合与句末标点（`!%),.:;?]}»›·` 等），以及 Unicode 通用类别为 `Pe`、`Pf`、`Po` 或 `Pd` 的全角 CJK 标点。非字符值返回 nil。

**返回。** CHAR 禁止出现在行首时返回非 nil，否则返回 nil。

**示例。**

```elisp
(list (and (etaf-text-metrics-kinsoku-no-start-p ?。) t)
      (and (etaf-text-metrics-kinsoku-no-start-p ?「) t))
;; ⇒ (t nil)
```

**参见。** `etaf-text-metrics-kinsoku-no-end-p`、`etaf-text-metrics-cjk-fullwidth-punct-p`。

#### Function: etaf-text-metrics-kinsoku-no-end-p (char)

按避头尾规则 CHAR 不得位于换行前行尾时返回非 nil。

**参数。** CHAR 是字符码点。

**语义。** CHAR 的 Unicode 通用类别为 `Ps`（起始括号）或 `Pi`（前引号），或属于货币前缀符号（`$`、`£`、`¥`、`U+FF04`、`U+FFE1`、`U+FFE5`）时返回非 nil。非字符值返回 nil。

**返回。** CHAR 禁止出现在行尾时返回非 nil，否则返回 nil。

**示例。**

```elisp
(list (and (etaf-text-metrics-kinsoku-no-end-p ?「) t)
      (and (etaf-text-metrics-kinsoku-no-end-p ?。) t))
;; ⇒ (t nil)
```

**参见。** `etaf-text-metrics-kinsoku-no-start-p`。

## 字符簇与零宽字符

<!-- index: 扩展字符; 区域指示符; 零宽附着 -->

这组函数识别扩展字符簇的码点、区域指示符国旗对、字符簇边界与零宽附着字形，保证文本测量、断行与切片不会从用户感知的单个字符中间切开。

#### Function: etaf-text-metrics-extension-char-p (char)

CHAR 会扩展前一个字符簇（组合记号、变体选择符、肤色修饰符或 ZWJ）时返回非 nil。

**参数。** CHAR 是字符码点（整数）。

**语义。** 匹配组合变音与符号记号区间（`U+0300..U+036F`、`U+1AB0..U+1AFF`、`U+1DC0..U+1DFF`、`U+20D0..U+20FF`、`U+FE20..U+FE2F`）、变体选择符（`U+FE00..U+FE0F`、`U+E0100..U+E01EF`）、Fitzpatrick 肤色修饰符（`U+1F3FB..U+1F3FF`）与零宽连接符 ZWJ（`U+200D`）。非整数返回 nil。

**返回。** CHAR 扩展前一个字符簇时返回非 nil，否则返回 nil。

**参见。** `etaf-text-metrics-cluster-end`、`etaf-text-metrics-zero-width-attaching-p`。

#### Function: etaf-text-metrics-regional-indicator-p (char)

CHAR 是 Unicode 区域指示符（`U+1F1E6..U+1F1FF`）时返回非 nil。

**参数。** CHAR 是字符码点（整数）。

**语义。** CHAR 为闭区间 `U+1F1E6..U+1F1FF` 内的整数时返回非 nil，否则返回 nil。

**返回。** 属于区域指示符码点时返回非 nil，否则返回 nil。

**参见。** `etaf-text-metrics-cluster-end`。

#### Function: etaf-text-metrics-cluster-end (string start end)

返回 STRING 中从 START 开始、不超过 END 的字符簇结束下标（开区间）。

**参数。** STRING 是待扫描文本。START 是起始字符下标（含）。END 是上界下标（不含）。

**语义。** 当 START 大于或等于 END 时直接返回 END。若 START 处字符与后继字符（若未达 END）均为 ASCII（`< 128`），走快路径直接返回 `(1+ START)`。否则把相邻的一对区域指示符合并为一个旗帜簇，再向后吞并连续的 `etaf-text-metrics-extension-char-p` 字符与紧跟在零宽连接符（`U+200D`）之后的字符，直至达到 END。

**返回。** 区间 `[START, END]` 内的整数下标。

**示例。**

```elisp
(let ((s (concat "e" (string #x0301) "x")))
  (list (etaf-text-metrics-cluster-end s 0 (length s))
        (etaf-text-metrics-cluster-end s 2 (length s))))
;; ⇒ (2 3)
```

**参见。** `etaf-text-metrics-extension-char-p`、`etaf-text-metrics-regional-indicator-p`。

#### Function: etaf-text-metrics-zero-width-attaching-p (char)

零宽字符 CHAR 附着到前一个字形（`Mn`/`Mc`/`Me` 组合记号、ZWJ/ZWNJ、CGJ、WJ、BOM、变体选择符）时返回非 nil。

**参数。** CHAR 是字符码点。

**语义。** CHAR 的 Unicode 通用类别为 `Mn`、`Mc` 或 `Me`，或为 ZWNJ（`U+200C`）、ZWJ（`U+200D`）、组合字素连接符 CGJ（`U+034F`）、词连接符 WJ（`U+2060`）、BOM/ZWNBSP（`U+FEFF`），或为变体选择符（`U+FE00..U+FE0F`、`U+E0100..U+E01EF`）时返回非 nil。零宽空格（`U+200B`）属于断行机会而非附着字形，返回 nil。非字符值返回 nil。

**返回。** CHAR 附着于前一个字形时返回非 nil，否则返回 nil。

**示例。**

```elisp
(list (and (etaf-text-metrics-zero-width-attaching-p #x200D) t)
      (and (etaf-text-metrics-zero-width-attaching-p #x200B) t))
;; ⇒ (t nil)
```

**参见。** `etaf-text-metrics-extension-char-p`。

## 可用窗口宽度

<!-- index: 可用窗口宽度; 截断列 -->

排版引擎需要知道窗口内部可供文本使用的精确水平像素预算，避免触发意外的 Emacs 自动折行或截断符溢出。

#### Function: etaf-text-metrics-window-usable-width (&optional window)

返回 WINDOW（默认为当前选中窗口）的可用内部像素宽度，在没有右 fringe 时预留截断/续行符列宽。

**参数。** WINDOW 是可选的 Emacs window，默认为 `(selected-window)`。

**语义。** WINDOW 不存活时返回 nil。否则对比 `(window-body-width WINDOW t)` 与窗口总像素宽减去左右 fringe、滚动条宽度与左右 margin 后的期望值（两者之差在两个字符宽以内时优先采用 body 宽）。当窗口没有右 fringe（右 fringe 宽度为 0）时，减去一个 frame 字符宽（在图形 frame 上再减 1 像素），避免续行或截断符占列导致整行折行。结果下限截断为 0。

**返回。** 非负整数像素宽度，WINDOW 不存活时返回 nil。

**示例。**

```elisp
(integerp (etaf-text-metrics-window-usable-width))
;; ⇒ t
```

**参见。** `etaf-text-metrics-watch-display`、`etaf-text-metrics-string-pixel-width`。

## 显示变化监听

<!-- index: 显示变化监听; 防抖 -->

缓存的像素度量与排版结果依赖窗口尺寸、buffer 文字缩放、当前主题与 frame 字体。`etaf-text-metrics` 提供统一的按键防抖监听注册表，避免各引擎重复挂载同类钩子与定时器。

#### Function: etaf-text-metrics-watch-display (key callback &optional debounce)

注册 KEY，在窗口尺寸、文字缩放、主题或字体变化稳定 DEBOUNCE 秒（默认 0.05）后调用 `(CALLBACK REASONS)`。

**参数。** KEY 是按 `equal` 比较的注册标识。CALLBACK 是接收单个参数 REASONS 的函数。DEBOUNCE 是可选的非负秒数，nil 默认为 `0.05`。

**语义。** 修改注册表前先校验 CALLBACK 与 DEBOUNCE。用既有 KEY 重新注册会取消它的待触发定时器并替换回调与防抖时长。首个监听者注册时统一安装全局钩子：`window-size-change-functions` 与 `window-configuration-change-hook` 记录 `window-size`，`text-scale-mode-hook` 记录 `text-scale`，`after-setting-font-hook` 记录 `font`，`enable-theme-functions` / `disable-theme-functions`（在缺少这两个钩子的 Emacs 29 上则通过 `enable-theme` 与 `disable-theme` 的 `:after` advice 回退）记录 `theme`。每次事件到来时，向每个活跃监听者去重追加原因符号并重置该监听者的尾随定时器。定时器到期时先清空监听者的待发原因列表，再按首次到达顺序把非空 REASONS 传给 `(CALLBACK REASONS)`。

**返回。** KEY。

**错误。** CALLBACK 不是函数时报 `error→ wrong-type-argument`（谓词 `functionp`）；DEBOUNCE 非 nil 且不是非负数时报 `error→ wrong-type-argument`（谓词 `natnump`）。

**示例。**

```elisp
(unwind-protect
    (list (etaf-text-metrics-watch-display 'demo-watcher #'ignore 0.05)
          (etaf-text-metrics-unwatch-display 'demo-watcher)
          (etaf-text-metrics-unwatch-display 'demo-watcher))
  (etaf-text-metrics-unwatch-display 'demo-watcher))
;; ⇒ (demo-watcher t nil)
```

**参见。** `etaf-text-metrics-unwatch-display`、`etaf-text-metrics-window-usable-width`。

#### Function: etaf-text-metrics-unwatch-display (key)

注销显示监听者 KEY，取消其待触发定时器，并在没有剩余监听者时移除全部全局钩子与回退 advice。

**参数。** KEY 是先前传给 `etaf-text-metrics-watch-display` 的注册标识（按 `equal` 匹配）。

**语义。** 若 KEY 已注册，取消其未到期的防抖定时器并将其移出注册表。若移出后活跃监听者数为零，则卸载全部全局显示钩子与 Emacs 29 主题回退 advice。对未注册的 KEY 调用是安全的空操作。

**返回。** KEY 原先已注册时返回 `t`，否则返回 nil。

**参见。** `etaf-text-metrics-watch-display`。

## 错误与恢复

<!-- index: 度量错误; 监听器错误 -->

失败的调用不会残留孤立钩子、定时器或残缺注册项。修正非法参数后重试，或在测量前确认目标 buffer 仍存活即可恢复。

| 情形 | 信号或结果 |
| --- | --- |
| `etaf-text-metrics-string-pixel-width` 或 `etaf-text-metrics-string-pixel-size` 的 STRING 不是字符串 | `error→ wrong-type-argument`，谓词 `stringp` |
| 像素测量的 BUFFER 类型非法 | `error→ wrong-type-argument`，谓词 `bufferp` |
| 像素测量传入不存在的 buffer 名或已关闭的 buffer | `error→ error`，说明缺失或已关闭的 buffer |
| `etaf-text-metrics-window-usable-width` 传入未存活的 WINDOW | 返回 nil，不报错 |
| `etaf-text-metrics-watch-display` 的 CALLBACK 不是函数 | `error→ wrong-type-argument`，谓词 `functionp` |
| `etaf-text-metrics-watch-display` 的 DEBOUNCE 为负数或非数值 | `error→ wrong-type-argument`，谓词 `natnump` |
| `etaf-text-metrics-unwatch-display` 传入未知 KEY | 返回 nil，不报错 |
