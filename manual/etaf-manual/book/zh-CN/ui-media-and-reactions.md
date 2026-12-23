# 媒体与互动

三个组件覆盖媒体与轻量互动：文档与信息流共用的行内媒体卡片、查看图片/动图/视频/音频的模态查看器，以及带可选 emoji 选择器的反应 chip 行。媒体查看器（`etaf-media-viewer`、`etaf-media-open`）与行内媒体卡片（`etaf-media-card`）位于直接构建在 `etaf` 之上的 `etaf-media` 包中（内置无样式控制原语并支持 `:controls` 自定义覆盖），而 `etaf-ui-reactions` 位于 `etaf-ui`。三者均受控（打开标志、媒体来源或反应条目归调用方所有），也都组合前面章节已定义的表面。[原生视频](native-video.md)定义媒体探测、动图与视频播放会话，[浮层](ui-overlays.md)定义模态表面与关闭规则，[UI 组件库总论](ui-overview.md)定义共同契约。

## 媒体查看器

<!-- index: etaf-media-use-posframe; etaf-media-viewer-theme; etaf-media-open-video-function; etaf-media-viewer; posframe 查看器; 图片缩放; transport bar; keyboard playback -->

#### Variable: etaf-media-use-posframe

非 nil（默认 `t`）且处于图形显示、同时已通过 `etaf-portal-register-host` 注册 `child-frame` Portal 宿主（例如由 `etaf` 浮动面板子系统自动安装）时，`etaf-media-viewer` 与 `etaf-media-open` 会在居中的子 frame 传送门中展示放大媒体。终端与无界面会话始终自动退回 buffer 内覆盖层或独立 buffer。

#### Variable: etaf-media-viewer-theme

`etaf-media-viewer` 与 `etaf-media-open` 的配色模式（默认 `auto`）。`auto` 跟随当前激活的 ETAF Theme（独立打开时跟随 Emacs 默认 face），自动派生浅色或深色画布、边框与控件色；`dark` 始终使用深色暗房色板；`light` 始终使用浅色画廊色板。在查看器内按 `t` 或点击顶栏切换按钮可临时切换浅底 / 暗底。

#### Variable: etaf-media-open-video-function

可选函数 `(SOURCE)`，用于在外部 ETAF 视频播放器中打开视频，默认 nil。

**语义。** SOURCE 可以是本地路径、URL 或带可选 `:start` 秒数的源 plist。视频播放器应用将入口函数注册到此处，使 `etaf-media-viewer`、`etaf-media-open` 与文档阅读器在顶栏提供一键转交播放按钮，而无需反向依赖具体应用包。

**参见。** `etaf-media-viewer`、`etaf-media-open`。

#### Component: etaf-media-viewer (&key open kind src source-size title subtitle caption duration on-close on-previous on-next on-ended on-open-player autoplay loop audio volume start-position controls)

在应用之上的受控悬浮查看器里显示图片、动图、视频或音频文件。

**参数。** OPEN 是值、ref 或 computed。KIND 是 `image`（默认）、`animation`、`video` 或 `audio`。SRC 对 `image` 是 image Host 来源（文件或图像描述符，含图标辅助构建的 SVG 描述符）；对 `animation` 是本地 GIF/WebP 文件；对 `video` 是 `etaf-video` 来源（本地文件或 HTTP(S) URL）；对 `audio` 是经 ffplay 播放的音频文件。SOURCE-SIZE 是媒体的像素 `(WIDTH . HEIGHT)`；缺省时自动读取图片或探测本地视频一次（不对远程 HTTP(S) 视频做同步探测）。TITLE、SUBTITLE 与 CAPTION 是可选字符串：顶栏显示前两者，底部显示说明。DURATION（秒）提供音频总时长；START-POSITION（可选非负秒数）在打开时从对应时间点无缝续播视频或音频。AUTOPLAY 默认 t；LOOP 控制 `animation`（默认 t）与 `video`（默认 nil）的循环播放；AUDIO 默认 `:default`，VOLUME 默认 nil（0..100）。CONTROLS 为可选自定义控件渲染钩子 plist（`:icon`、`:toggle-icon`、`:scrubber`），用于覆盖 `etaf-media` 内置的无样式控件。ON-CLOSE 必需；ON-PREVIOUS、ON-NEXT、ON-ENDED 与 ON-OPEN-PLAYER `(src pos)` 为可选回调。

**语义。** 图形界面下开启 `etaf-media-use-posframe` 且已通过 `etaf-portal-register-host` 注册 `child-frame` Portal 宿主（例如由 `etaf` 浮动面板子系统安装）时，查看器以居中子 frame 浮于应用之上，配色遵循 `etaf-media-viewer-theme`（默认 `auto` 随宿主主题并派生清晰 1px 边框），不打断原文档滚动位置；否则退回同配色的 buffer 内全视口覆盖层。按 `t` 或顶栏按钮可在本次会话内随时切换浅底与暗房背景。图片支持缩放（`+`/`=` 放大、`-` 缩小、`0` 适配、`1` 100% 原尺寸）与顶栏缩放按钮；动图提供播放/暂停（`SPC`）、逐帧步进（`,` / `.`）、倍速（`s`）、单行帧进度条与帧序号；视频与音频在 AUTOPLAY 时自动播并附可拖拽进度条、前后十秒（`j`/`l`）、倍速（`.`）、音量（`[`/`]`）、静音（`m`）与可选的专业播放器转交按钮（`ON-OPEN-PLAYER`）。提供 ON-PREVIOUS 或 ON-NEXT 时显示左右切换箭头，支持 `p`/`n` 与双指滑动浏览画廊。只有按 Escape、`q` 或点击右上角关闭按钮才会请求 ON-CLOSE，点击预览画面、面板区域或子 frame 外部都不会将其关闭。

**返回。** 一个 View。

**错误。** KIND 非法、DURATION 或 START-POSITION 非法、VOLUME 不在 0..100、ON-CLOSE 非函数、ON-PREVIOUS/ON-NEXT/ON-ENDED/ON-OPEN-PLAYER 非函数且非 nil、SOURCE-SIZE 非正像素对或标题/说明非字符串时，报 `error→ etaf-component-call-error`。

**示例。**

```elisp
(etaf-media-viewer :open viewer :kind 'image :src "photo.png"
                   :title "photo.png" :source-size '(640 . 480)
                   :on-close (lambda () (setf viewer nil)))
```

**参见。** `etaf-media-open`、`etaf-media-card`、`etaf-video`、`etaf-animated-image`、`etaf-ui-popover`。

#### Property: :on-previous

`etaf-media-viewer` 切换到上一项的画廊回调。

**参数。** nil 或零参函数；可选。

**语义。** 提供该回调时，`etaf-media-viewer` 显示向左切换箭头，并将 `p`、`←`（图片与动图模式）及右滑手势路由到此函数，由调用方切换到上一项媒体。

**参见。** `etaf-media-viewer`、`:on-next`。

#### Property: :on-next

`etaf-media-viewer` 切换到下一项的画廊回调。

**参数。** nil 或零参函数；可选。

**语义。** 提供该回调时，`etaf-media-viewer` 显示向右切换箭头，并将 `n`、`→`（图片与动图模式）及左滑手势路由到此函数，由调用方切换到下一项媒体。

**参见。** `etaf-media-viewer`、`:on-previous`。

#### Property: :on-open-player

`etaf-media-viewer` 的外部视频播放器转交回调。

**参数。** nil 或双参函数 `(SRC POSITION)`；可选。

**语义。** 浏览视频条目且提供该回调时，`etaf-media-viewer` 在顶栏显示转交图标按钮，点击后传入当前视频源与当前播放秒数，交由外部 ETAF 播放器（例如通过 `etaf-media-open-video-function` 注册的播放器）无缝接力播放。

**参见。** `etaf-media-viewer`、`etaf-media-open-video-function`。

#### Function: etaf-media-open (path &optional gallery)

在 Emacs 任意位置或 Dired 中直接以通用悬浮媒体浏览器打开本地文件或目录 PATH。

**参数。** PATH 是本地媒体文件或目录路径；可选 GALLERY 为显式路径或媒体描述符列表，用于覆盖同目录自动发现。

**语义。** 打开单个文件时自动收录同目录下所有支持的图片、GIF、视频与音频组成画廊（`←` / `→` 切换）；打开目录时按文件名顺序从第一项开始浏览。图形显示下开启 `etaf-media-use-posframe` 且通过 `etaf-portal-register-host` 注册了 `child-frame` 宿主（例如由 `etaf` 浮动面板子系统自动安装）时以居中子 frame 弹出，否则打开独立 `*ETAF Media*` buffer；设置了 `etaf-media-open-video-function` 时，视频顶栏自动带一键转交图标按钮。

**返回。** 悬浮传送门句柄，或 `*ETAF Media*` buffer。

**参见。** `etaf-media-viewer`、`etaf-media-use-posframe`、`etaf-media-open-video-function`。

## 行内媒体卡片

<!-- index: etaf-media-card-frame-padding; etaf-media-card-audio-padding; etaf-media-card; 行内媒体; 悬停播放器; GIF 卡片; 视频卡片 -->

#### Variable: etaf-media-card-frame-padding

`etaf-media-card` 中 1px 原生细框与视觉媒体画面之间的默认四边对称像素间隙（默认 `2`）。间隙不超过 `font-descent - 1`（16px 行高下为 0..2px）时采用零 `raise` 图像 `:inset`，不占额外上下行以保持标准单空行节奏；更大的像素值自动走 Ebox 原生 `(px N)` 四边 padding。实例级 `:frame-padding` 可按卡片覆盖该默认值。

#### Variable: etaf-media-card-audio-padding

`etaf-media-card` 渲染行内音频卡片的默认 Ebox `:padding` 规格（默认 `'((px 8) (ch 2))`）。音频卡内部有效列宽会自动按其水平 padding 派生。

#### Component: etaf-media-card (&key src kind alt caption poster max-columns max-rows width height source-size duration exists playable autoplay loop muted playing handle compact bordered frame-padding on-press on-toggle-play on-open-viewer on-open-viewer-at on-open-external controls)

以现代播放器与 hover 显隐控制条的形式，渲染静图、GIF/WebP 动图、本地或远程视频、页内音频条或缺失占位卡。

**参数。** SRC 是本地路径、`file://` URI、HTTP(S) URL 或图像描述符。KIND 是 `auto`（默认，经 `etaf-media-probe` 懒分类）、`image`、`animation`、`video` 或 `audio`。ALT 与 CAPTION 提供说明文字；POSTER 提供视频封面路径（图形界面下省略时自动经 `ffmpeg` 提取缓存首帧 JPEG）。MAX-COLUMNS（默认 88）与 MAX-ROWS（默认 34）限定画布上限；WIDTH 与 HEIGHT 传入声明像素边界；SOURCE-SIZE 与 DURATION 传入已探测元数据。EXISTS 与 PLAYABLE 覆盖探测结果（默认 `:auto`）。AUTOPLAY、LOOP 与 MUTED 配置播放；PLAYING 可选受控播放状态，HANDLE 绑定播放句柄。COMPACT 省略小图冗余说明；BORDERED（默认 `t`）在图形帧绘 1px 细边；FRAME-PADDING 为 nil 或非负整数像素值，用于覆盖 `etaf-media-card-frame-padding`。ON-OPEN-VIEWER 与 ON-OPEN-VIEWER-AT `(seconds)` 打开悬浮大窗并透传当前播放进度；ON-TOGGLE-PLAY 切换受控页内播放；ON-OPEN-EXTERNAL 用于无解码器时的外部打开。CONTROLS 为可选自定义控件渲染钩子 plist（`:icon`、`:toggle-icon`、`:scrubber`），用于覆盖 `etaf-media` 内置的无样式控件。

**语义。** 鼠标移入或键盘聚焦卡片时，在固定 1 行控制坞中浮现简洁 SVG 图标按钮，高度恒定零抖动且不遮挡硬件 GPU 视频层。静图与动图点击画面或按 `RET` 弹出悬浮大窗浏览（动图按 `SPC` 或点暂停图标切换页内播停）；视频封面叠加居中半透明播放徽标与时长胶囊，点击画面或按 `SPC` 就地页内播停并呈现完整播放控制条（移出鼠标后收敛为底部细进度线），点放大图标或按 `RET`/`f` 弹出悬浮大窗并接力当前时间点续播；音频以现代胶囊条提供实时 `libmpv` 或 `ffplay` 播停、进度拖拽与静音。`etaf-media-card` 位于直接构建在 `etaf` 之上的 `etaf-media` 包中，不依赖 `etaf-ui`，可直接驱动 `etaf-video`、`etaf-animated-image` 与 `etaf-media-probe`，同时让 `etaf-ui` 保持零媒体引擎依赖。

**返回。** 一个 View。

**错误。** KIND 不合法、MAX-COLUMNS/MAX-ROWS 非正整数、WIDTH/HEIGHT/DURATION/FRAME-PADDING 非法、SOURCE-SIZE 不是 nil 或正像素对、HANDLE 不是 nil 或符号、或任意回调既非 nil 又非函数时报 `error→ etaf-component-call-error`。

**参见。** `etaf-media-viewer`、`etaf-media-open`、`etaf-media-probe`、`etaf-animated-image`、`etaf-video`。

#### Property: :on-toggle-play

`etaf-media-card` 受控页内播停切换回调。

**参数。** nil 或零参函数；可选。

**语义。** 当 `etaf-media-card` 处于受控 `:playing` 模式，用户点击视频或动图画面或按 `SPC` 时触发，便于调用方在整篇文档中协调同一时刻只播放一个视频。

**参见。** `etaf-media-card`、`:on-open-viewer-at`。

#### Property: :on-open-viewer

`etaf-media-card` 打开悬浮查看器的回调。

**参数。** nil 或零参函数；可选。

**语义。** 用户请求在悬浮大窗中查看静图、动图、视频或音频卡片时触发（静图与动图点击画面或按 `RET`，视频在未提供 `:on-open-viewer-at` 时点击放大图标或按 `RET`/`f`）。

**参见。** `etaf-media-card`、`etaf-media-viewer`、`:on-open-viewer-at`。

#### Property: :on-open-viewer-at

`etaf-media-card` 携带播放进度的悬浮查看器接力回调。

**参数。** nil 或单参函数 `(SECONDS)`；可选。

**语义。** 将正在播放或暂停的行内视频、音频卡片展开至悬浮大窗时触发，传入当前播放位置秒数，使 `etaf-media-viewer` 通过 `:start-position` 从同一时间点无缝续播。

**参见。** `etaf-media-card`、`etaf-media-viewer`、`:on-open-viewer`。

#### Property: :on-open-external

`etaf-media-card` 的外部打开回退回调。

**参数。** nil 或零参函数；可选。

**语义。** 当行内解码不可用或调用方提供外部直接打开入口时，点击外部打开操作按钮触发此回调。

**参见。** `etaf-media-card`、`etaf-media-open-video-function`。

## 互动条

<!-- index: etaf-ui-reactions; reaction chip; emoji picker; chosen state -->

#### Component: etaf-ui-reactions (&key items on-toggle choices add-label)

渲染一行受控的反应 chip，例如聊天消息下方的表情回应。

**参数。** ITEMS——值或 ref——是带唯一非 nil 标量 `:key`（符号、整数或字符串，即 ETAF View 键接受的标识）、非空字符串 `:label`（通常是 emoji）、可选自然数 `:count`（显示在标签后）与布尔 `:chosen` 的 plist。ON-TOGGLE 接收被按 chip 的键。CHOICES 是 `(KEY . LABEL)` 的 alist，添加尾部名为 ADD-LABEL（默认 `"Add reaction"`）的笑脸 chip，打开选择浮层。

**语义。** 选中的 chip 用 accent 前景画在 accent 浅色上，带 `chosen` 类与可访问的 `(chosen)` 后缀；选中与未选中的 chip 共享内边距与字重，所以切换永不移动邻居，只有 count 增位时 chip 变宽。选择浮层把选项每行六个、每格四列排布，行与行之间留一个空行，因此再宽的 emoji 也居中落在均匀网格里；选中一个会关闭浮层并以该键调用 ON-TOGGLE。整行不换行，所以请让 ITEMS 短到容器放得下。

**返回。** 一个 View。

**错误。** ITEMS 不是由唯一标量键、非空标签与自然数 count 构成的反应 plist 列表、CHOICES 不是由唯一键与非空字符串标签构成的 alist、ON-TOGGLE 不是函数、或 ADD-LABEL 不是非空字符串时报 `error→ etaf-component-call-error`。

**示例。**

```elisp
(etaf-ui-reactions :items '((:key heart :label "❤" :count 3 :chosen t)
                         (:key laugh :label "😂"))
                :choices '((heart . "❤") (laugh . "😂") (party . "🎉"))
                :on-toggle #'toggle-reaction)
```

**参见。** `etaf-ui-popover`、`etaf-ui-icon`。

## 错误与恢复

- `error→ etaf-component-call-error` 经 `etaf-check-prop` 报告每一条被拒绝的 prop，消息点名组件、属性、收到的值与期望，其中包括非法的媒体 kind、负数 duration 与形式非法的反应或选项列表。
- 查看器不拥有媒体状态：它从不决定何时关闭，只有显式关闭操作（Escape、`q` 与右上角关闭按钮）才请求 ON-CLOSE，误点预览画面或外部不会关闭。缺失解码器或音频程序时降级为 image host 的占位或静音，而不是让挂载失败。
- 互动条是调用方 item 的纯呈现：按压只报告一个键，只有调用方的 ITEMS 变化时整行才重渲染，因此被忽略的切换让 chip 保持原样。
- 被拒绝的发布不会让两个组件保留焦点或播放状态：此前已提交的媒体帧或 chip 行保持可见。

**参见。** [UI 组件库总论](ui-overview.md#错误与恢复)、[浮层](ui-overlays.md)。

```elisp :run
(etaf-view
 (column :item-gap '(lh 1)
   (etaf-ui-reactions :items '((:key heart :label "❤" :count 3 :chosen t)
                            (:key laugh :label "😂"))
                   :on-toggle #'ignore)))
```
