# 原生视频

原生视频播放位于独立的 `etaf-media` 包中（`(require 'etaf-media)`）。视频就是一个普通的 Component，它的画布显示实时帧，而不是由应用重新渲染的文本。画布有固定的字符格尺寸，它背后的播放会话拥有帧生产者和可选的音频旁路，每个呈现的帧只经 retained 内容路由更新画布 Host——所以奔跑中的视频从不支付一次完整的应用渲染。帧来自本地文件、HTTP 或 HTTPS 流、内置测试图或一次探测好的元数据 plist；音频默认关闭，除非明确要求；解码器、元数据探测器和音频播放器都是外部程序，可以按变量替换。本章定义画布 Component、源元数据、播放 handle、会话上报的回调、渲染模式及其呈现规则、音频旁路，以及外部程序缺失时会发生什么。[Runtime](runtime.md) 定义每帧使用的 retained Host 内容更新；[安装与加载](installation-and-loading.md) 列出可选程序与各自缺失时的降级。

## 视频画布

<!-- index: etaf-video; 视频画布; 渲染模式; autoplay; handle; 设备像素比 -->

`etaf-video` Component 把一个视频源渲染进固定 `COLUMNS` × `ROWS` 格画布。挂载的 Component 会启动一个播放会话：会话把源解码成帧，只保留最新的完整帧给显示定时器，并把每个呈现的帧交给画布。画布是周围布局里的普通 box；放置属性直接声明在画布节点上，未发布的空间被隐藏而非重排，所以视频在普通兄弟节点旁边保持自己的固有字符格尺寸。

`mode` 决定一帧如何变成画布文本。`image` 每帧显示一张缩放后的 JPEG 图片，要求缓冲区显示在图形帧里；其他环境退回 `ascii`，所以为一种环境写好的布局在另一种环境仍能渲染。`ascii` 把每个像素映射成一个密度阶梯字符，`color` 每个 `▀` 半块字符显示两个全彩像素。各模式下画布文本的行数相同，应用界面才能放在视频下方。

#### Component: etaf-video (&key src (columns 100) (rows 30) (mode 'image) (ramp etaf-video-density-ramp) (audio etaf-video-audio) (volume etaf-video-audio-volume) (speed 1) (loop nil) (autoplay t) handle device-pixel-ratio display-fps position left top z-index)

在固定 COLUMNS × ROWS 画布里渲染一个实时视频源。

**参数。** SRC 为 nil 时用内置 demo，也可以是本地文件名、HTTP 或 HTTPS URL 或源 plist（见 `etaf-video-source-info`）。COLUMNS 与 ROWS 是画布的字符格尺寸，默认 100 与 30。MODE 是 `image`、`ascii` 或 `color`。RAMP 是 `ascii` 的密度阶梯，默认取 `etaf-video-density-ramp`。AUDIO、VOLUME 与 SPEED 配置播放，默认分别取 `etaf-video-audio`、`etaf-video-audio-volume` 与 1。LOOP 非 nil 时到尾自动循环播放（默认 nil），支持传入 ref 或计算值。AUTOPLAY 在 Component 挂载时开始播放；为 nil 时先显示第一帧并暂停。DISPLAY-FPS 是 nil 或正整数，默认取 `etaf-video-display-fps`。DEVICE-PIXEL-RATIO 是 nil 或正数，默认取显示器的缩放因子。HANDLE 是一个符号，把已挂载的视频注册给 `etaf-video-play` 一族函数。POSITION、LEFT、TOP 与 Z-INDEX 放置画布。

**语义。** 挂载创建播放会话、注册 HANDLE，并开始播放或呈现第一帧。SRC、COLUMNS、ROWS、MODE、RAMP、DEVICE-PIXEL-RATIO 或 DISPLAY-FPS 变化会重建会话：新 SRC 从头开始，其余在当前位置重建，暂停的会话保持暂停。已经结束且处于暂停显示的视频会从结束前一帧重建，所以改变尺寸能按新尺寸重画最后一幅画面。AUDIO、VOLUME 与 SPEED 都可以是 ref 或计算值；改它们会在运行中的会话里就地调整而不重建画布，身份可以保持不变，同时由共享控件更新值。每个呈现的帧直接更新画布 Host 的内容；新帧提交后旧帧图片被释放。卸载会停止生产者与音频旁路、释放帧缓存并注销 HANDLE。

**返回。** 一个 View。

**错误。** 属性超出约定时报 `etaf-component-call-error`，点名该属性与期望值；受检的九个属性是 COLUMNS、ROWS、MODE、RAMP、VOLUME、SPEED、HANDLE、DISPLAY-FPS 与 DEVICE-PIXEL-RATIO。HANDLE 已被另一个视频挂载时报 `user-error`，消息 `"An etaf-video is already mounted for handle %s"`。SRC 不可用时报 `etaf-video-source-info` 所述的 `user-error`，且在任何解码器启动之前。解码器缺失时报 `user-error`，消息 `"ffmpeg is not available: %s"`。播放中画布更新失败时会话被销毁、失败写进 `*Messages*`；最后一幅画面留在画布上。

**示例。** 一个暂停的、适合终端的画布。

```elisp
(etaf-video :src nil :mode 'ascii :columns 40 :rows 12
            :handle 'player :autoplay nil)
```

**参见。** `etaf-video-source-info`、`etaf-video-play`、`etaf-video-state`。

## 源与元数据

<!-- index: etaf-video-source-info; 源类型; 探测默认值; 规范化元数据 -->

源描述一次后即按值使用：探测返回的 plist 可直接交给 Component，所以挂载前读取尺寸或时长的应用不会探测两次。视频与音频可以是两个独立的 HTTP(S) 流，请求头与代理也由同一份源描述携带。

#### Function: etaf-video-source-info (source)

返回 SOURCE 规范化后的播放元数据 plist。

**参数。** SOURCE 为 nil 时是内置 demo，也可以是本地文件名、HTTP 或 HTTPS URL 字符串，或带 `:file`、`:url` 或 `:demo` 的 plist。本地文件名可以以 `~` 开头或相对 `default-directory`，探测前会先经 `expand-file-name` 展开。`:url` 源可以再用 `:audio-url` 指定独立音频流，并用 `:headers`（alist、hash table 或一条 `Name: value` 字符串）与 `:proxy` 携带网络选项。已经带 `:kind` 的 plist 被当作权威元数据，也就是本函数返回的那种结果。

**语义。** 结果的键有 `:kind`（`file`、`url` 或 `demo`）、`:file`、`:url`、`:target`（ffmpeg 打开的视频流）、`:audio-url`、`:audio-target`（音频旁路打开的流，缺省回退到 `:target`）、`:headers`、`:proxy`、`:width`、`:height`、`:duration`、`:fps`（源帧率）与 `:audio`（源是否报告有音轨；存在 `:audio-url` 即视为有音频）。只探测视频流，音频 URL 不探测，探测同样带上 `:headers` 与 `:proxy`。探测程序缺失时保留文档默认值——640 × 360、每秒 25 帧、无时长、无音频。demo 不需要任何程序，报告 640 × 360、每秒 30 帧、30 秒。权威 plist 原样复制，所以它缺失的键保持 nil，而不会被默认值补上，但 `:audio-target` 与由 `:audio-url` 推出的 `:audio` 除外。每次调用都会探测；结果可以之后再传回来，而不再探测。

**返回。** 元数据 plist。

**错误。** `:kind` 不是三个合法值时 `error→ user-error`，消息 `"Unsupported etaf-video source kind: %S"`；值不是字符串、源 plist 或 nil 时 `error→ user-error`，消息 `"Unsupported etaf-video source: %S"`；文件缺失或不可读时 `error→ user-error`，消息 `"Video file is not readable: %S"`；`:url` 条目不是 HTTP 或 HTTPS URL 时 `error→ user-error`，消息 `"Video URL must be http or https: %S"`；`:audio-url` 不是时消息 `"Video audio URL must be http or https: %S"`；`:proxy` 不是时消息 `"Video proxy must be an http or https URL: %S"`；头条目格式非法时报 `"Video header line is malformed: %S"`、`"Video headers must be name and value strings: %S"` 或 `"Video header names and values must not contain control characters: %S"`。既不是 HTTP 或 HTTPS URL 也不是可读文件的裸字符串按文件名处理，报文件错误。

**示例。**

```elisp
(etaf-video-source-info nil)
;; ⇒ (:kind demo :file nil :url nil :target nil :audio-url nil
;;    :audio-target nil :headers nil :proxy nil :width 640 :height 360
;;    :duration 30 :fps 30 :audio nil)
```

视频与音频分离、需要请求头与代理的源：

```elisp
(etaf-video-source-info
 '(:url "https://media.example/video.m4s"
   :audio-url "https://media.example/audio.m4s"
   :headers '(("User-Agent" . "MyApp/1.0"))
   :proxy "http://127.0.0.1:7890"))
```

**参见。** `etaf-video`、`etaf-video-state`、`etaf-video-seek`。

## 播放控制

<!-- index: etaf-video-play; etaf-video-pause; etaf-video-toggle-playback; etaf-video-step; etaf-video-seek; etaf-video-set-speed; etaf-video-state; :on-state -->

控制函数通过 Component 注册的 HANDLE 寻址已挂载的视频。视频是一个带小状态机的播放会话：生产者可能在运行或已释放，可能有待处理的手动步进，源可能已经结束。每个控制都立刻动作；除了帧呈现本身，什么都不等下一次显示拍；新状态都通过 `etaf-video-state` 读取，状态变化则由 `:on-state` 回调上报。

#### Function: etaf-video-play (handle)

开始或恢复 HANDLE 标识的已挂载视频。

**参数。** HANDLE 是某个已挂载 `etaf-video` 注册的符号。

**语义。** 播放会启动生产者和音频旁路（如果会话配置为播放音频）。恢复会把生产者重启在最后呈现的位置，所以绝不会为了追墙钟而快进。待处理的手动步进被取消，因为播放优先。

**返回。** 该 handle。

**错误。** 非符号时 `error→ user-error`，消息 `"Video handle must be a symbol: %S"`；没有已挂载视频拥有 HANDLE 时 `error→ user-error`，消息 `"No mounted etaf-video for handle %S"`。

**参见。** `etaf-video-pause`、`etaf-video-toggle-playback`、`etaf-video-state`。

#### Function: etaf-video-pause (handle)

暂停 HANDLE 标识的已挂载视频。

**参数。** HANDLE 是注册的符号。

**语义。** 生产者与音频旁路被释放；最后一幅画面留在画布上，`etaf-video-state` 继续报告它到达的位置。暂停的视频在下一次步进、定位或恢复播放之前不呈现任何东西。

**返回。** 该 handle。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-play`、`etaf-video-step`、`etaf-video-seek`。

#### Function: etaf-video-toggle-playback (handle)

在播放与暂停之间切换 HANDLE 标识的已挂载视频。

**参数。** HANDLE 是注册的符号。

**语义。** 播放中的视频暂停，暂停的视频播放。已经结束的视频从头重启，所以这个函数是单个播放按钮的常用绑定。

**返回。** 该 handle。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-play`、`etaf-video-state`。

#### Function: etaf-video-step (handle)

暂停 HANDLE 标识的已挂载视频，再呈现一帧。

**参数。** HANDLE 是注册的符号。

**语义。** 播放中的视频先被暂停。会话随后为恰好一帧启动生产者，呈现它，再释放生产者。故意关闭生产者不算视频结束：`etaf-video-state` 仍报告 `:ended` 为 nil。

**返回。** 该 handle。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-step-back`、`etaf-video-pause`、`etaf-video-seek`、`etaf-video-state`。

#### Function: etaf-video-step-back (handle)

暂停 HANDLE 标识的已挂载视频并单帧后退。

**参数。** HANDLE 是注册的符号。

**语义。** 在 `mpv` 引擎上执行真单帧回退（`frame-back-step`）；在 `ffmpeg` 后端上暂停并回退 1 秒。

**返回。** `t`。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-step`、`etaf-video-seek`、`etaf-video-engine`。

#### Function: etaf-video-seek (handle seconds)

把 HANDLE 标识的已挂载视频移到 SECONDS。

**参数。** HANDLE 是注册的符号；SECONDS 是秒数位置，已知源时长时会被截断到该时长之内。

**语义。** 播放中的视频在新位置重启生产者并从那里继续；暂停的视频呈现新位置的那一帧并保持暂停。进度条或拖动定位就是靠它移动视频。

**返回。** 该 handle。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-step`、`etaf-video-state`、`etaf-video-source-info`。

#### Function: etaf-video-set-speed (handle speed)

设置 HANDLE 标识的已挂载视频的播放速率。

**参数。** HANDLE 是注册的符号；SPEED 是正数，1 表示源速率。

**语义。** 播放中的视频在同一位置以新的读取速率重启生产者，所以改速率不丢位置；暂停的视频为该值留到下次播放使用。这个值同时也是 Component 的 SPEED 输入。

**返回。** 该 handle。

**错误。** SPEED 非正数或非数字时 `error→ user-error`，消息 `"Playback speed must be a positive number: %S"`；另有与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-state`、`etaf-video`。

#### Function: etaf-video-set-loop (handle loop)

开启或关闭 HANDLE 标识的已挂载视频的无缝循环播放。

**参数。** HANDLE 是注册的符号；LOOP 非 nil 时持续循环，nil 在播到末尾时停止。

**语义。** 在 `mpv` 引擎上就地更新原生 `loop-file` 属性而不重启解码；在 `ffmpeg` 引擎上，正常呈现至少一帧且无解码错误地到达 EOF 时自动从 0 秒重播。

**返回。** `t`。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video`、`etaf-video-state`。

#### Function: etaf-video-state (handle)

把 HANDLE 标识的已挂载视频作为 detached plist 返回。

**参数。** HANDLE 是注册的符号。

**语义。** plist 描述调用时的会话：`:handle`、`:engine`（`mpv` 或 `ffmpeg`）、`:render-backend`（`gpu`、`kitty` 或 `image`）、`:mode`（`image` 退回后的有效渲染模式）、`:source`（文件名、URL 字符串或符号 `demo`）、`:playing`、`:position`（秒；seek 基准加帧流推进的耗时，截断到时长）、`:duration`、`:speed`、`:format`（生产者的帧格式：`gpu`、`tiff-file`、`tiff`、`ppm`、`gray`、`rgb24` 或 `mjpeg`）、`:width` 与 `:height`（生产者像素）、`:display-fps`、`:source-fps`、`:received`、`:presented`、`:dropped`、`:audio`、`:buffering`、`:error` 与 `:ended`。返回后结果不再指向会话，可以安全保存与比较。`:audio` 报告会话的音频设置；没有音轨的源即使它为真也保持静音。等待首帧或网络流卡顿时 `:buffering` 为真；生产者非零退出时 `:error` 保存解码器诊断信息。

**返回。** detached 状态 plist。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-play`、`etaf-video-seek`、`etaf-video-toggle-playback`。

#### Property: :on-state

视频播放会话的状态回调。

**参数。** 一个单参函数，参数是会话；可选。

**语义。** 会话在每次状态变化之后调用它：播放开始、暂停、步进、定位或改变速率、音量、音频，以及源结束时。它跑在状态更新之后，所以回调读到的是新状态。原生 Component 用它让呈现与音频保持一致；需要同样通知的应用按自己的节奏读 `etaf-video-state`。

**参见。** `etaf-video-state`、`etaf-video-play`、`:on-frame`。

## 音频

<!-- index: etaf-video-audio; etaf-video-audio-volume; etaf-video-set-volume; etaf-video-set-audio; 音频旁路 -->

音频经独立的播放器进程——*旁路*——播放，所以画面解码与声音播放互不牵制。源用 `:audio-url` 描述独立音频流时，旁路打开该流；否则打开视频源本身。旁路使用与视频解码器相同的 `:headers` 与 `:proxy`，因此鉴权源的画面与声音共用同一份权限描述。一个会话至多拥有一个旁路；它随播放启动，随暂停、定位、变速或卸载释放。没有音轨的源、内置 demo 和缺失的播放器都保持静音，且不报错。

#### Variable: etaf-video-audio

新视频是否默认播放来源的音轨。

**语义。** 变量默认 nil，即视频保持静音，除非明确要求声音；`etaf-video` Component 的 AUDIO 输入逐实例覆盖它，可以是 ref 或计算值。这个设置是请求而非保证：没有音轨的源保持静音。

**参见。** `etaf-video-audio-volume`、`etaf-video-set-audio`、`etaf-video`。

#### Variable: etaf-video-audio-volume

新视频的默认音量，0 到 100。

**语义。** 变量默认 100，是 Component VOLUME 输入的默认值，后者逐实例覆盖它。音量变化作用于运行中的旁路，不重启画面。

**参见。** `etaf-video-audio`、`etaf-video-set-volume`。

#### Function: etaf-video-set-volume (handle volume)

设置 HANDLE 标识的已挂载视频的音频音量。

**参数。** HANDLE 是注册的符号；VOLUME 从 0 到 100。

**语义。** 播放中的视频在同一位置以新音量重启音频旁路；暂停的视频为该值留到下次播放使用。没有音轨的源不受影响。

**返回。** 该 handle。

**错误。** 值超出范围时 `error→ user-error`，消息 `"Audio volume must be between 0 and 100: %S"`；另有与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-set-audio`、`etaf-video-audio-volume`、`etaf-video-state`。

#### Function: etaf-video-set-audio (handle audio)

打开或关闭 HANDLE 标识的已挂载视频的音频旁路。

**参数。** HANDLE 是注册的符号；AUDIO 非 nil 打开声音，nil 关闭。

**语义。** 打开会在视频播放时启动旁路；关闭会停止它。没有音轨的源无论标志如何都保持静音，`etaf-video-state` 仍报告请求的设置。

**返回。** 该 handle。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-set-volume`、`etaf-video-audio`、`etaf-video-state`。

#### Property: :on-stopped

独立音频播放会话被抢占停止时的回调。

**参数。** 单参函数，参数为音频播放会话；可选。

**语义。** 当 `etaf-media-card` 或 `etaf-media-viewer` 经 `libmpv` 或 `ffplay` 驱动的独立音频会话因另一段音频开始播放而被中止时触发，供被抢占的界面同步重置播放状态指示。

**参见。** `etaf-media-card`、`etaf-media-viewer`、`:on-ended`。

## 呈现

<!-- index: :on-frame; etaf-video-density-ramp; etaf-video-display-fps; 丢帧; 密度阶梯 -->

生产者、显示定时器与画布构成一条流水线：生产者按解码器交付的速度填帧，会话只保留最新的完整帧，显示定时器每个周期呈现一帧。帧到得比显示速率快时，多余的帧被丢弃并计数，绝不排队；画布每次拍显示当时可得的最新画面。呈现失败不会悄悄中断会话的生产者：会话被销毁，失败写进 `*Messages*`，最后一幅画面留在原地。

#### Property: :on-frame

视频播放会话的帧回调。

**参数。** 一个双参函数，参数是帧与会话；可选。

**语义。** 会话在显示拍领取到帧后，为每个呈现的帧调用它一次。帧是生产者的字节：`gray` 格式每像素一个灰度字节，`rgb24` 每像素三个 RGB 字节，`mjpeg` 则是一张完整 JPEG 图片。原生 Component 安装把帧映射进画布的回调；这个回调定义了解码与显示之间的交接，到达它的帧就是生产者当时最新的完整帧。

**参见。** `etaf-video-display-fps`、`etaf-video-density-ramp`、`:on-state`。

#### Variable: etaf-video-density-ramp

`ascii` 渲染模式下每个视频像素所用的字符。

**语义。** 字符串从左到右把暗度映射到密度，必须非空且单行，默认 `" .:-=+*#%@"`。每个灰度字节选择最接近其暗度的字符，所以两个字符的阶梯产生硬阈值，十个字符产生十个层次。变量是之后挂载视频的默认值；已挂载的画布保留挂载时捕获的阶梯，除非 Component 调用带新值重新求值，而逐实例 RAMP 输入覆盖变量。

**错误。** 值为空或含换行时 `error→ user-error`，消息 `"Video density ramp must be a nonempty single-line string: %S"`。

**参见。** `etaf-video`、`etaf-video-display-fps`。

#### Variable: etaf-video-display-fps

新视频播放的显示定时器频率，单位是每秒帧数。

**语义。** 值默认 30，封顶呈现帧率，小于 1 时被提到 1。它不节流生产者：解码器按播放速率的要求运行，显示拍之间到达的帧被覆盖。较低的值以流畅度换取更少的发布与更轻的主线程每拍工作。Component 的 DISPLAY-FPS 输入逐实例覆盖变量，且必须是正整数。

**参见。** `etaf-video`、`:on-frame`、`etaf-video-set-speed`。

#### Variable: etaf-video-render-backend

视频帧到达屏幕所用的渲染后端。

**语义。** 值默认 `auto`：在实时图形 frame 中，当 `libmpv` 与 `egfx` 平台原生 GPU 渲染层就绪时优先使用 `gpu` 硬件视频层（macOS 上基于 Metal `CAMetalLayer`、Windows 上基于透明透传子 `HWND` + Direct3D 11 / DirectComposition、Linux 上基于 X11 `XShape` 或 Wayland `wl_subsurface` + Vulkan 1.0+ WSI，均无需重新编译 Emacs），否则回退到 `image`；在支持 Kitty 图形的 24-bit 文本终端上，`auto` 于 `image` 模式下自动选择 `kitty` Unicode placeholder 流式渲染。`gpu` 请求原生硬件 GPU 层（鼠标与键盘事件全部透传给 Emacs；遇到同 Buffer 弹窗或遮罩覆盖画布时自动抓取单帧铺底并暂时让位）。`kitty` 请求在文本 frame 上通过 Kitty 协议原地推送原始 RGB24 帧，无需重绘 buffer。`image` 强制走纯 Emacs 图像管线（`libmpv` 下使用异步 TIFF 文件环，`ffmpeg` 下使用缩放 JPEG），任何能显示图像的 Emacs 都能工作。能力不满足时静默回退。`ascii` 与 `color` 模式不受影响。

**参见。** `etaf-video`、`etaf-video-display-fps`。

## 外部程序

<!-- index: etaf-video-ffmpeg-program; etaf-video-ffplay-program; etaf-video-ffprobe-program; 可选依赖 -->

三个变量命名视频播放使用的外部程序。每个都接受在搜索路径上解析的可执行名或绝对路径，所以项目可以钉住版本或指向包装脚本。[安装与加载](installation-and-loading.md) 列出每个程序缺失时造成的降级。

#### Variable: etaf-video-engine

`etaf-video` 使用的播放引擎：`auto`（默认）、`mpv` 或 `ffmpeg`。

**语义。** `auto` 在图形帧的 `image` 模式下优先启用跨平台 `libmpv` 动态模块（`native/etaf-video-mpv`），提供真音画同步、无缝调节音量/倍速/缩放、多音轨、原生 `libass` / 双语字幕、硬件解码与画面滤镜；否则自动回退到 `ffmpeg` 子进程管线。`mpv` 强制使用 `libmpv`；`ffmpeg` 强制使用子进程管线。通过 `M-x etaf-install` 安装时会自动免编译器下载并校验预编译模块至用户缓存目录（也可通过 `M-x etaf-install-native` 按需补装或刷新）；从源码检出时也可在包根目录执行 `sh native/build-video-mpv-module.sh` 本地构建，编译期仅依赖 `emacs-module.h`，运行期动态加载 `libmpv`。

**参见。** `etaf-video-mpv-available-p`、`etaf-video-mpv-library`、`etaf-video-set-property`。

#### Variable: etaf-video-mpv-library

可选的 `libmpv` 共享库显式路径（`dylib`、`so` 或 `dll`）。

**语义。** 默认为 nil，自动按平台搜索标准共享库路径（macOS `libmpv.2.dylib`、Linux `libmpv.so.2`、Windows `libmpv-2.dll`）及环境变量 `ETAF_VIDEO_MPV_LIBRARY`。

**参见。** `etaf-video-mpv-available-p`、`etaf-video-engine`。

#### Function: etaf-video-mpv-available-p ()

当跨平台 `libmpv` 原生后端就绪时返回非 nil。

**语义。** 按需加载一次 `native/etaf-video-mpv` 并确认可动态打开 `libmpv`；任一缺失时静默返回 nil。

**返回。** 就绪时为 `t`，否则为 nil。

**参见。** `etaf-video-gpu-available-p`、`etaf-video-engine`、`etaf-video-mpv-library`。

#### Function: etaf-video-gpu-available-p ()

当平台原生硬件 GPU 视频层就绪时返回非 nil。

**语义。** 检查 `etaf-video-mpv-available-p` 已就绪且当前图形 Emacs 会话支持平台原生 GPU 视频层（macOS Metal `CAMetalLayer`、Windows Direct3D 11 + DirectComposition、Linux X11/Wayland Vulkan 1.0+ WSI）。在终端、批处理或尚未提供原生 GPU 层的平台上静默返回 nil。

**返回。** 就绪时为 `t`，否则为 nil。

**参见。** `etaf-video-mpv-available-p`、`etaf-video-render-backend`、`etaf-video-state`、[GPU 表面与图表](gpu-surfaces.md)。

#### Function: etaf-video-set-property (handle name value)

设置已挂载视频 HANDLE 的播放引擎属性 NAME 为 VALUE。

**参数。** HANDLE 是注册的符号，NAME 是引擎属性名字符串（如 `"aid"`、`"sid"`、`"secondary-sid"`、`"video-rotate"`、`"brightness"`、`"audio-delay"`、`"ab-loop-a"`），VALUE 为布尔值、整数、浮点数或字符串。

**语义。** 在 `mpv` 引擎上就地更新运行中的属性而不重启解码；在不支持属性的引擎上返回 nil。

**返回。** 成功返回 `t`，被拒绝返回 `(ERROR-CODE . MESSAGE)`，不支持时返回 nil。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-get-property`、`etaf-video-command`、`etaf-video-engine`。

#### Function: etaf-video-get-property (handle name &optional type)

读取已挂载视频 HANDLE 的播放引擎属性 NAME。

**参数。** HANDLE 是注册的符号，NAME 是属性名字符串，可选 TYPE 为 `node`（默认，直接返回原生 Lisp 值，包括 `"track-list"` 与 `"chapter-list"` 的列表/alist）、`string`、`bool`、`int` 或 `float`。

**语义。** 在 `mpv` 引擎上返回当前属性值，不可用或不支持时返回 nil。

**返回。** 属性值或 nil。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-set-property`、`etaf-video-command`。

#### Function: etaf-video-command (handle &rest args)

向已挂载视频 HANDLE 的播放引擎发送命令 ARGS。

**参数。** HANDLE 是注册的符号，ARGS 为转为字符串下发的命令参数（如 `"sub-add"`、`"screenshot-to-file"`、`"frame-back-step"`）。

**语义。** 在 `mpv` 引擎上执行命令，成功返回 `0`，失败返回 `(ERROR-CODE . MESSAGE)`；在不支持命令的引擎上返回 nil。

**返回。** `0`、错误 cons 或 nil。

**错误。** 与 `etaf-video-play` 相同的 handle 错误。

**参见。** `etaf-video-set-property`、`etaf-video-get-property`。

#### Variable: etaf-video-ffmpeg-program

用于解码视频的 ffmpeg 可执行文件的名字或绝对路径。

**语义。** 变量默认 `"ffmpeg"`。包装脚本可以追加解码参数；框架在程序名之后追加输入、缩放滤镜与输出格式。没有可用程序时，开始播放会在任何进程存在之前报 `user-error`。

**错误。** 找不到或无法启动该程序时 `error→ user-error`，消息 `"ffmpeg is not available: %s"`。

**参见。** `etaf-video-ffprobe-program`、`etaf-video-ffplay-program`、`etaf-video-play`。

#### Variable: etaf-video-ffplay-program

用于音频的 ffplay 可执行文件的名字或绝对路径。

**语义。** 变量默认 `"ffplay"`，是 ffmpeg 安装的一部分。没有可用程序时视频无声播放，且不报错，因为音频只是旁路，从不阻塞画面。

**参见。** `etaf-video-audio`、`etaf-video-ffmpeg-program`。

#### Variable: etaf-video-ffprobe-program

用于元数据的 ffprobe 可执行文件的名字或绝对路径。

**语义。** 变量默认 `"ffprobe"`。没有可用程序时 `etaf-video-source-info` 保留文档默认值而不是失败，所以视频仍会挂载，并以画布自身的尺寸为准。

**参见。** `etaf-video-source-info`、`etaf-video-ffmpeg-program`。

## 媒体探测与网格适配

<!-- index: etaf-media-probe; etaf-media-kind; etaf-media-fit-grid; etaf-media-image-extensions; etaf-media-video-extensions; etaf-media-audio-extensions -->

统一探测层把本地文件、`file://` URI 或 HTTP(S) URL 识别为 `image`、`animation`、`video` 或 `audio`，用纯 Elisp 解析光栅图与 SVG 文件头，让所有文档查看器共享一份带缓存的元数据真源，渲染期不栅格化图片也不发网络请求。

#### Variable: etaf-media-image-extensions

`etaf-media` 识别的标准小写图片扩展名列表（包含 `png`、`jpg`、`jpeg`、`gif`、`webp`、`bmp`、`svg`、`ico`、`avif`、`tiff` 与 `tif`）。

**参见。** `etaf-media-video-extensions`、`etaf-media-probe`。

#### Variable: etaf-media-video-extensions

`etaf-media` 识别的标准小写视频扩展名列表（`mp4`、`mov`、`m4v`、`webm`、`avi`、`mkv`、`ogv`、`mpg`、`mpeg`、`wmv`、`flv`、`3gp`）。

**参见。** `etaf-media-image-extensions`、`etaf-media-probe`。

#### Variable: etaf-media-audio-extensions

`etaf-media` 识别的标准小写音频扩展名列表（`mp3`、`wav`、`ogg`、`opus`、`flac`、`m4a`、`aac`）。

**参见。** `etaf-media-video-extensions`、`etaf-media-probe`。

#### Function: etaf-media-probe (source &key kind)

返回本地文件、`file://` URI 或 HTTP(S) URL SOURCE 的统一媒体元数据 plist。

**参数。** SOURCE 是本地路径、`file://` URI 或 HTTP(S) URL 字符串。可选 KIND（`image`、`animation`、`video` 或 `audio`）覆盖扩展名判断（例如 HTML `<video>` 标签未带视频后缀时）。

**语义。** 纯 Elisp 解析 PNG（含 APNG `acTL`）、GIF87a/89a（尺寸、帧数与逐帧 GCE 延迟）、WebP（`VP8`、`VP8L`、`VP8X` `ANIM`）、JPEG SOF 与 SVG `width`/`height`/`viewBox`，不启外部子进程；本地视频的宽高与时长委托给 `etaf-video-source-info`。多帧 GIF、动图 WebP 与 APNG 报告 `:kind animation` 与 `:animated t`。远程 HTTP(S) URL 不做网络 I/O，报告 `:remote t` 与 `:exists nil`。本地结果按规范路径、大小、修改时间、KIND 与解码器状态缓存在 256 条上限的哈希表中。

**返回。** 含 `:kind`、`:source`、`:remote`、`:exists`、`:width`、`:height`、`:animated`、`:frame-count`、`:delays`、`:duration`、`:fps`、`:audio` 与 `:playable` 的 plist。

**参见。** `etaf-media-kind`、`etaf-media-fit-grid`、`etaf-video-source-info`。

#### Function: etaf-media-kind (source &optional declared-kind)

返回 SOURCE 归一化后的媒体类型符号（`image`、`animation`、`video` 或 `audio`）。

**参数。** SOURCE 是路径或 URL 字符串；可选 DECLARED-KIND 覆盖扩展名分类。

**语义。** 委托给 `etaf-media-probe` 并返回 `:kind`，本地文件自动复用探测缓存。

**返回。** `image`、`animation`、`video` 或 `audio` 之一。

**参见。** `etaf-media-probe`、`etaf-media-fit-grid`。

#### Function: etaf-media-fit-grid (pixels max-columns max-rows &key declared-width declared-height cell-width cell-height upscale (default-columns 48) (default-rows 14))

在保持纵横比的前提下，计算把像素尺寸 PIXELS 放入 MAX-COLUMNS × MAX-ROWS 字符格的 `(COLUMNS . ROWS)`。

**参数。** PIXELS 为正像素对 `(WIDTH . HEIGHT)` 或 nil。MAX-COLUMNS 与 MAX-ROWS 限定字符格上限。可选 DECLARED-WIDTH 与 DECLARED-HEIGHT 覆盖原始像素尺寸（只给单轴时按原比例缩放另一轴）。CELL-WIDTH 与 CELL-HEIGHT 显式指定单元像素度量，缺省在图形帧走 `etaf-display-metrics`，在文本终端采用 `8` × `16`。UPSCALE 非 nil 允许放大超过原始尺寸，nil 封顶 1.0。DEFAULT-COLUMNS 与 DEFAULT-ROWS 用于缺少像素尺寸时的默认格数。

**返回。** 正整数对 `(COLUMNS . ROWS)`。

**参见。** `etaf-media-probe`、`etaf-media-card`。

## 动图播放

<!-- index: etaf-animated-image; etaf-media-autoplay-animations; etaf-animated-image-play; etaf-animated-image-pause; etaf-animated-image-toggle; etaf-animated-image-step; etaf-animated-image-step-back; etaf-animated-image-state -->

`etaf-animated-image` 组件在 ETAF 共享动画时钟上播放多帧 GIF 与动图 WebP，逐帧通过 retained Host 内容路由就地刷新画面，从不触发整页布局重排。

#### Variable: etaf-media-autoplay-animations

`etaf-animated-image` 挂载且可见时是否默认自动播放（默认 `t`）。

**参见。** `etaf-animated-image`、`etaf-media-card`。

#### Component: etaf-animated-image (&key src (columns 48) (rows 14) (autoplay :default) (loop t) (speed 1) handle background inset on-ended)

在固定 COLUMNS × ROWS 画布中以 retained 逐帧刷新渲染多帧 GIF 或动图 WebP。

**参数。** SRC 为可读本地文件路径。COLUMNS 与 ROWS 为画布字符格尺寸（默认 48 与 14）。AUTOPLAY 控制初始播放状态（`:default` 跟随 `etaf-media-autoplay-animations`，`t` 自动播放，`nil` 停在首帧）。LOOP 非 nil 时持续循环（默认 `t`）。SPEED 为正数倍速（默认 `1`），支持 ref 或计算值。HANDLE 为可选符号，用于注册给 `etaf-animated-image-*` 控制函数。BACKGROUND 为可选背景色字符串；INSET 为 nil（默认）或非负像素对 `(TOP . BOTTOM)`，用于首末行留空（与 Ebox `image` Host 对齐）以保持外框清晰；ON-ENDED 为可选无参回调，在非循环动图到达末帧时触发。

**语义。** 在支持多帧图像的图形帧上，帧按共享 `etaf-animation-tick` 时钟推进，尊重逐帧延迟（下限 20 ms）并经 `etaf-runtime-update-host-content` 交换图像。滚出所有活动窗口或被模态浮层遮挡时自动暂停推进，恢复可见后继续。不超过 60 帧的动图复用本地帧缓存，超长动图用 `image-flush` 滚动回收旧帧。在非图形帧或单帧文件上自动降级为静态 `image` Host。

**返回。** 一个 View。

**错误。** COLUMNS、ROWS、SPEED、HANDLE、INSET 或 ON-ENDED 违反约定时报 `error→ etaf-component-call-error`。

**参见。** `etaf-media-autoplay-animations`、`etaf-animated-image-toggle`、`etaf-media-card`。

#### Function: etaf-animated-image-play (handle)

开始或恢复 HANDLE 注册的已挂载 `etaf-animated-image` 播放。

**参数。** HANDLE 是注册的符号。

**语义。** 从当前帧恢复推进；若已播至末尾则从第 0 帧重新开始。

**返回。** `t`。

**错误。** HANDLE 不是符号或未挂载对应 `etaf-animated-image` 时报 `error→ user-error`。

**参见。** `etaf-animated-image-pause`、`etaf-animated-image-toggle`、`etaf-animated-image-state`。

#### Function: etaf-animated-image-pause (handle)

暂停 HANDLE 注册的已挂载 `etaf-animated-image`，保留当前画面。

**参数。** HANDLE 是注册的符号。

**返回。** `t`。

**错误。** 与 `etaf-animated-image-play` 相同的 handle 错误。

**参见。** `etaf-animated-image-play`、`etaf-animated-image-step`。

#### Function: etaf-animated-image-toggle (handle)

切换 HANDLE 注册的已挂载 `etaf-animated-image` 的播放与暂停状态。

**参数。** HANDLE 是注册的符号。

**返回。** `t`。

**错误。** 与 `etaf-animated-image-play` 相同的 handle 错误。

**参见。** `etaf-animated-image-play`、`etaf-animated-image-pause`。

#### Function: etaf-animated-image-step (handle)

暂停 HANDLE 注册的已挂载 `etaf-animated-image` 并单帧前进一帧。

**参数。** HANDLE 是注册的符号。

**返回。** 新的从 0 起算帧索引。

**错误。** 与 `etaf-animated-image-play` 相同的 handle 错误。

**参见。** `etaf-animated-image-step-back`、`etaf-animated-image-state`。

#### Function: etaf-animated-image-step-back (handle)

暂停 HANDLE 注册的已挂载 `etaf-animated-image` 并单帧后退一帧。

**参数。** HANDLE 是注册的符号。

**返回。** 新的从 0 起算帧索引。

**错误。** 与 `etaf-animated-image-play` 相同的 handle 错误。

**参见。** `etaf-animated-image-step`、`etaf-animated-image-state`。

#### Function: etaf-animated-image-state (handle)

返回 HANDLE 注册的已挂载 `etaf-animated-image` 的 detached 状态 plist。

**参数。** HANDLE 是注册的符号。

**语义。** 报告 `:handle`、`:src`、`:playing`、`:frame`（从 0 起算帧序号）、`:frame-count`、`:loop`、`:speed` 与 `:ended`。

**返回。** detached 状态 plist。

**错误。** 与 `etaf-animated-image-play` 相同的 handle 错误。

**参见。** `etaf-animated-image`、`etaf-animated-image-toggle`。

#### Property: :on-ended

非循环动图或媒体查看器播完时的完成回调。

**参数。** 无参函数；可选。

**语义。** 非循环 `etaf-animated-image` 到达末帧时，或 `etaf-media-viewer` 自然播完视频、动图、音频条目时触发一次。

**参见。** `etaf-animated-image`、`etaf-media-viewer`。

## 可复用的视频观看工作台

<!-- index: etaf-media-watch-create; etaf-media-watch-hud; etaf-media-watch-topbar; etaf-media-watch-stage; 观看控制器 -->

完整的视频播放应用共用一套观看工作台：响应式播放状态 ref、4 Hz 零重排 Retained-Host HUD 轮询器、播控动作、全屏与画中画编排、周期进度保存、标准播控键位，以及响应式影院视图组件（`etaf-media-watch-hud`、`etaf-media-watch-topbar`、`etaf-media-watch-stage`）。`etaf-media-watch-*` 族在 `etaf-media` 中提供这些可复用能力。

#### Function: etaf-media-watch-p (object)

当 OBJECT 是由 `etaf-media-watch-create` 创建的观看控制器时返回非 nil。

**返回。** 是观看控制器时返回 `t`，否则返回 nil。

#### Function: etaf-media-watch-create (&key handle pip-handle pip-id buffer (speeds etaf-media-watch--default-speeds) (speed 1) (volume etaf-video-audio-volume) (audio t) (interval etaf-media-watch--default-interval) (save-interval etaf-media-watch--default-save-interval) on-save-progress on-ended on-close on-tick on-fullscreen-change on-pip-open on-pip-close on-pip-return subtitle-fn status-fn pip-view-fn pip-title-fn pip-theme-fn (pip-size 'medium) (pip-corner 'bottom-right) (time-ref 'etaf-watch-time) (duration-ref 'etaf-watch-duration) (cinema-time-ref 'etaf-watch-cinema-time) (pip-time-ref 'etaf-watch-pip-time) (subtitle-ref 'etaf-watch-subtitle) (pip-subtitle-ref 'etaf-watch-pip-subtitle) (status-ref 'etaf-watch-status))

创建一个可复用的 4 Hz Retained-Host 视频观看控制器。

**参数。** HANDLE 与 PIP-HANDLE 指定主舞台与画中画窗口挂载的 `etaf-video` 句柄；PIP-ID 是传给 `etaf-pip-open` 的符号；BUFFER 是宿主应用缓冲区。SPEEDS 指定倍速阶梯（默认 `'(0.5 0.75 1 1.25 1.5 2)`），SPEED、VOLUME 与 AUDIO 初始化播放状态，INTERVAL 设定 HUD 轮询周期（默认 0.25 秒），SAVE-INTERVAL 设定播放中周期保存进度的间隔（默认 5.0 秒）。ON-SAVE-PROGRESS、ON-ENDED、ON-CLOSE、ON-TICK、ON-FULLSCREEN-CHANGE、ON-PIP-OPEN、ON-PIP-CLOSE 与 ON-PIP-RETURN 挂接生命周期与遥测事件。SUBTITLE-FN 与 STATUS-FN 生成文本，通过 Retained-Host 就地推送到 TIME-REF、DURATION-REF、CINEMA-TIME-REF、PIP-TIME-REF、SUBTITLE-REF、PIP-SUBTITLE-REF 与 STATUS-REF。PIP-VIEW-FN、PIP-TITLE-FN、PIP-THEME-FN、PIP-SIZE 与 PIP-CORNER 配置悬浮画中画窗口。

**语义。** 启动周期遥测定时器，通过 `etaf-runtime-update-host-content` 就地刷新 HUD 文本而不触发整页 View 重渲染，仅在离散播放状态变化时更新响应式 ref。在活动 ETAF effect scope 内创建时，自动向 `etaf-on-scope-dispose` 注册 `etaf-media-watch-dispose`。

**返回。** 观看控制器对象。

**参见。** `etaf-media-watch-configure`、`etaf-media-watch-ref`、`etaf-media-watch-dispose`。

#### Function: etaf-media-watch-configure (watch &key (buffer :keep) (handle :keep) (pip-handle :keep) (on-fullscreen-change :keep) (on-save-progress :keep) (on-ended :keep) (on-close :keep) (on-tick :keep))

在不重建响应式 ref 的前提下更新 WATCH 的可变运行时绑定。

**语义。** 省略的参数（默认 `:keep`）保持原值，使长驻控制器在视图切换期间可以原地重绑宿主缓冲区、视频句柄或回调。

**返回。** WATCH。

#### Function: etaf-media-watch-ref (watch key)

返回 WATCH 上 KEY 对应的响应式 ETAF ref。

**参数。** KEY 可取 `:playing`、`:position`、`:duration`、`:progress`、`:speed`、`:volume`、`:audio`、`:muted`、`:buffering`、`:ended`、`:error`、`:fullscreen` 或 `:pip-active`。

**返回。** 可经 `etaf-value` 读取的 ETAF ref。

#### Function: etaf-media-watch-state (watch)

返回 WATCH 当前播放状态的 detached plist 快照。

**返回。** 包含当前播放、音量、倍速、缓冲、全屏与画中画状态的 plist。

#### Function: etaf-media-watch-tick (watch)

在 WATCH 上执行一次 4 Hz 遥测轮询、Retained-Host HUD 推送与钩子分发。

**语义。** 读取活动视频句柄的 `etaf-video-state`，更新发生变化的 ref，就地推送时钟、字幕与状态文本，按周期触发 `:on-save-progress`，在自然播完时触发一次 `:on-ended`，并调用 `:on-tick`。释放后调用为空操作。

**返回。** WATCH。

#### Function: etaf-media-watch-play-pause (watch)

切换 WATCH 的播放与暂停状态并返回更新后的播放布尔值。

**语义。** 在活动句柄上调用 `etaf-video-toggle-playback`，同步 `:playing`，并在暂停时立即触发 `:on-save-progress`。

**返回。** 播放中返回非 nil，暂停返回 nil。

#### Function: etaf-media-watch-seek (watch seconds &optional relative)

将 WATCH 跳转到 SECONDS；RELATIVE 非 nil 时按相对增量 SECONDS 跳转。

**语义。** 已知总时长时把目标位置钳制在 `[0, duration]` 内，对活动句柄调用 `etaf-video-seek`，并立即刷新进度条与 HUD 时钟。

**返回。** 目标播放位置（浮点秒数）。

#### Function: etaf-media-watch-set-speed (watch speed)

将 WATCH 的播放速率设为数值 SPEED，或执行符号动作 `cycle`、`up`、`down`、`reset`。

**语义。** 按 WATCH 的倍速阶梯解析符号动作，同步 `:speed` 并调用 `etaf-video-set-speed`。

**返回。** 新的播放速率。

#### Function: etaf-media-watch-set-volume (watch volume &optional relative)

将 WATCH 音量设为 `0..100`；RELATIVE 非 nil 时按增量 VOLUME 调整。

**语义。** 将结果钳制到 `0..100`，音量升至大于 0 时自动解除静音，同步 `:volume` 并调用 `etaf-video-set-volume`。

**返回。** 钳制后的整数音量。

#### Function: etaf-media-watch-toggle-mute (watch)

切换 WATCH 的静音状态。

**语义。** 翻转 `:muted` 与 `:audio` ref，并调用 `etaf-video-set-audio`。

**返回。** 静音时返回非 nil，否则返回 nil。

#### Function: etaf-media-watch-toggle-fullscreen (watch &optional mode)

切换 WATCH 的全屏模式 MODE（`window`、`frame` 或 `exit`）。

**语义。** 在 WATCH 的宿主缓冲区上委托 `etaf-fullscreen-toggle` 或 `etaf-fullscreen-exit`，同步 `:fullscreen` 并触发 `:on-fullscreen-change`。

**返回。** 切换后的全屏模式（`window`、`frame` 或 nil）。

#### Function: etaf-media-watch-toggle-pip (watch &optional action)

切换 WATCH 的悬浮画中画，或执行显式 ACTION（`open`、`close` 或 `return`）。

**语义。** 打开画中画前先退出全屏，再用 `:pip-id` 与 `:pip-view-fn` 调用 `etaf-pip-open`，同步 `:pip-active`，关闭时保存进度并分发 `:on-pip-open`、`:on-pip-close` 与 `:on-pip-return`。

**返回。** 打开画中画返回 `t`，关闭或返回主窗返回 nil。

#### Function: etaf-media-watch-dispose (watch)

幂等释放 WATCH。

**语义。** 停止轮询定时器、保存一次进度、退出活动的全屏与画中画窗口并调用 `:on-close`。可安全重复调用或注册到 `etaf-on-scope-dispose`。

**返回。** nil。

#### Function: etaf-media-watch-keys (watch &key extra (seek-step 10) (volume-step 10) on-prev on-next on-cc on-close)

返回驱动 WATCH 播控的标准 ETAF `:keys` 绑定列表，并与可选 EXTRA 覆盖项合并。

**参数。** SEEK-STEP（默认 10 秒）设定 `j`/`l` 快退快进步长；VOLUME-STEP（默认 10）设定 `[`/`]` 音量步长；ON-PREV、ON-NEXT、ON-CC 与 ON-CLOSE 分别绑定 `P`/`<`、`N`/`>`、`c` 与 `q`；EXTRA 为 `(KEY FN DESC)` 列表，覆盖同键默认绑定。

**返回。** `:keys` 键位绑定列表。

#### Function: etaf-media-watch-fit-canvas (aspect-or-size stage-cols stage-rows cell-w cell-h)

按单元像素尺寸 CELL-W × CELL-H，计算在 STAGE-COLS × STAGE-ROWS 舞台内紧贴容纳 ASPECT-OR-SIZE 的 `(COLUMNS . ROWS)`。

**参数。** ASPECT-OR-SIZE 可为正宽高比数值、`(WIDTH . HEIGHT)` cons 或含 `:width`/`:height` 的 plist（缺省按 16:9 计算）。

**返回。** 正整数对 `(COLUMNS . ROWS)`。

#### Component: etaf-media-watch-hud (&key watch px-w cols rows cw gap-mid palette playing buffering audio-on volume speed cc-on volume-step progress-ref progress-fill-ref progress-id time-ref time-text on-seek on-toggle on-prev on-next on-toggle-audio on-vol-delta on-cycle-speed on-toggle-cc extra-right ref-prefix position left top width height controls)

渲染面向全屏与画中画视频视图的 4 档响应式 Retained-HUD 播控栏。

**参数。** WATCH 可选提供默认播放状态 ref、时钟与回调；显式传入的状态与回调 prop 优先覆盖 WATCH。PX-W、COLS、ROWS 与 CW 控制响应式分档（在窄画中画窗口自动隐藏次要控件）；GAP-MID 在较高舞台中插入一行留白；PALETTE 提供语义色板（`:panel`、`:chip`、`:line`、`:hover`、`:ink`、`:muted`、`:accent`、`:accent-soft`、`:accent-text`）并自动回退到 ETAF Theme。EXTRA-RIGHT 追加右侧扩展芯片；REF-PREFIX 为稳定 host ref 加前缀；POSITION、LEFT、TOP、WIDTH 与 HEIGHT 放置播控栏；CONTROLS 可选提供自定义控件渲染钩子 plist（`:icon`、`:toggle-icon`、`:scrubber`）以覆盖 `etaf-media` 内置的无样式控件。

**返回。** 一个 View。

#### Component: etaf-media-watch-topbar (&key title badge meta cols fs-mode palette on-drawer on-toggle-frame on-toggle-pip on-exit frame-key pip-key exit-help ref-prefix position left top width height)

渲染对齐控件的超薄 1 行纯影院全屏顶栏。

**参数。** TITLE、BADGE 与 META 按 COLS 宽度展示标题、画质或状态徽标与元信息。FS-MODE 表示当前全屏档位（`window` 或 `frame`）。PALETTE 提供语义色板。ON-DRAWER、ON-TOGGLE-FRAME、ON-TOGGLE-PIP 与 ON-EXIT 绑定顶栏按钮；FRAME-KEY、PIP-KEY 与 EXIT-HELP 自定义提示与键标；REF-PREFIX 为 ref 加前缀；POSITION、LEFT、TOP、WIDTH 与 HEIGHT 放置顶栏。

**返回。** 一个 View。

#### Component: etaf-media-watch-stage (&key watch src handle aspect stage-cols stage-rows cw lh mode autoplay loop audio volume speed display-fps device-pixel-ratio scrim-bg subtitle-ref subtitle-text show-subtitle on-toggle overlay ref)

渲染居中暗色影院视频舞台及可选的 Retained-Host 字幕条。

**参数。** WATCH 可选提供句柄、音频、音量、倍速、播停切换与字幕 ref 默认值。SRC 是 `etaf-video` 源；ASPECT、STAGE-COLS、STAGE-ROWS、CW 与 LH 经 `etaf-media-watch-fit-canvas` 计算画布格数；MODE、AUTOPLAY、LOOP、AUDIO、VOLUME、SPEED、DISPLAY-FPS 与 DEVICE-PIXEL-RATIO 透传给 `etaf-video`。SCRIM-BG 设定影院幕布背景色；SHOW-SUBTITLE 附加由 SUBTITLE-REF 寻址、初始文本为 SUBTITLE-TEXT 的 1 行字幕条；OVERLAY 用自定义浮层 View 替代视频节点；ON-TOGGLE 响应点击舞台；REF 附加宿主 ref。

**返回。** 一个 View。

#### Property: :on-save-progress

`etaf-media-watch-create` 与 `etaf-media-watch-configure` 的播放进度持久化回调。

**参数。** nil 或三参函数 `(WATCH POSITION DURATION)`；可选。

**语义。** 播放期间按 `:save-interval` 周期调用，并在暂停、自然播完、画中画关闭与控制器释放时触发，供应用保存观看断点而无需单独轮询。

**参见。** `etaf-media-watch-create`、`etaf-media-watch-dispose`。

#### Property: :on-tick

`etaf-media-watch-create` 与 `etaf-media-watch-configure` 的遥测节拍回调。

**参数。** nil 或双参函数 `(WATCH STATE)`；可选。

**语义。** 每次 `etaf-media-watch-tick` 完成 4 Hz 遥测轮询后触发，传入观看控制器与最新的 detached `etaf-video-state` plist（无挂载视频时为 nil）。

**参见。** `etaf-media-watch-tick`、`etaf-media-watch-create`。

#### Property: :on-fullscreen-change

`etaf-media-watch-create` 与 `etaf-media-watch-configure` 的全屏状态变更回调。

**参数。** nil 或单参函数 `(MODE)`；可选。

**语义。** 每当 `etaf-media-watch-toggle-fullscreen` 进入、切换或退出全屏时触发，传入 `window`、`frame` 或 nil。

**参见。** `etaf-media-watch-toggle-fullscreen`、`etaf-fullscreen-toggle`。

#### Property: :on-pip-open

`etaf-media-watch-create` 的画中画打开回调。

**参数。** nil 或单参函数 `(WATCH)`；可选。

**语义。** `etaf-media-watch-toggle-pip` 打开悬浮画中画窗口后触发。

**参见。** `etaf-media-watch-toggle-pip`、`:on-pip-close`、`:on-pip-return`。

#### Property: :on-pip-close

`etaf-media-watch-create` 的画中画关闭回调。

**参数。** nil 或单参函数 `(WATCH)`；可选。

**语义。** 观看控制器的悬浮画中画窗口关闭（含释放期间关闭）并保存进度后触发。

**参见。** `etaf-media-watch-toggle-pip`、`:on-pip-open`、`:on-pip-return`。

#### Property: :on-pip-return

`etaf-media-watch-create` 的画中画返回主舞台回调。

**参数。** nil 或单参函数 `(WATCH)`；可选。

**语义。** 用户经 `etaf-media-watch-toggle-pip` 从悬浮画中画切回主播放窗口后触发。

**参见。** `etaf-media-watch-toggle-pip`、`:on-pip-open`、`:on-pip-close`。

#### Property: :on-seek

`etaf-media-watch-hud` 的进度条拖拽提交回调。

**参数。** nil 或单参函数 `(PERCENT)`；可选。

**语义。** 用户点击或拖拽提交 HUD 进度条时触发，传入 `0..100` 的目标百分比；省略且传入 `:watch` 时默认按实时时长比例调用 `etaf-media-watch-seek`。

**参见。** `etaf-media-watch-hud`、`etaf-media-watch-seek`。

#### Property: :on-toggle

`etaf-media-watch-hud`、`etaf-media-watch-stage` 与 `etaf-ui-reactions` 的切换回调。

**参数。** nil 或函数；观看视图上可选（零参），`etaf-ui-reactions` 上必需（单参，接收反应键）。

**语义。** 点击 HUD 播放按钮或视频舞台时切换播放与暂停（传入 `:watch` 时默认调用 `etaf-media-watch-play-pause`），或在 `etaf-ui-reactions` 中报告被切换的反应 chip 键。

**参见。** `etaf-media-watch-hud`、`etaf-media-watch-stage`、`etaf-ui-reactions`。

#### Property: :on-toggle-audio

`etaf-media-watch-hud` 的音频静音切换回调。

**参数。** nil 或零参函数；可选。

**语义。** 用户激活 HUD 静音按钮时触发；传入 `:watch` 时默认调用 `etaf-media-watch-toggle-mute`。

**参见。** `etaf-media-watch-hud`、`etaf-media-watch-toggle-mute`、`:on-vol-delta`。

#### Property: :on-vol-delta

`etaf-media-watch-hud` 的相对音量调整回调。

**参数。** nil 或单参函数 `(DELTA)`；可选。

**语义。** 用户点击 HUD 音量减号或加号按钮时触发，传入 `-VOLUME-STEP` 或 `+VOLUME-STEP`；传入 `:watch` 时默认按增量调用 `etaf-media-watch-set-volume`。

**参见。** `etaf-media-watch-hud`、`etaf-media-watch-set-volume`、`:on-toggle-audio`。

#### Property: :on-cycle-speed

`etaf-media-watch-hud` 的倍速循环切换回调。

**参数。** nil 或零参函数；可选。

**语义。** 用户点击 HUD 倍速胶囊时触发；传入 `:watch` 时默认通过 `etaf-media-watch-set-speed` 按阶梯循环倍速。

**参见。** `etaf-media-watch-hud`、`etaf-media-watch-set-speed`。

#### Property: :on-prev

`etaf-media-watch-hud`、`etaf-media-watch-keys` 与 `etaf-media-pip-standard-keys` 的上一项切换回调。

**参数。** nil 或零参函数；可选。

**语义。** 用户通过观看 HUD、`etaf-media-watch-keys` 中的 `P`/`<` 或 `etaf-media-pip-standard-keys` 中的 `[` 切换到播放列表上一项时触发。

**参见。** `etaf-media-watch-hud`、`etaf-media-watch-keys`、`etaf-media-pip-standard-keys`、`:on-next`。

## 媒体图片缓存

<!-- index: etaf-media-image-cache-create; etaf-media-image-cache-get; 缩略图缓存 -->

媒体流与视频浏览界面需要异步加载远程封面与缩略图，同时严格限制内存与磁盘占用。`etaf-media-image-cache-*` 接口把 SHA-1 本地文件命名、合并请求的独立 `curl` 异步下载、60 秒失败冷却窗口、按修改时间淘汰磁盘旧文件与基于 `etaf-list-cache-create` 的内存 LRU Emacs 图像描述符缓存组合为统一句柄。

#### Function: etaf-media-image-cache-create (&rest options)

根据关键字参数 OPTIONS 创建有界异步 HTTP 与内存/磁盘 LRU 图片缓存。

**参数。** OPTIONS 必填非空目录字符串 `:cache-dir`，可选 `:max-memory-entries`（正整数，默认 256）、`:max-disk-files`（正整数，默认 512）、`:headers-fn`（零参或单参 HTTP 请求头回调）、`:proxy-fn`（零参或单参代理地址回调）、`:config-ttl`（缓存零参请求头与代理回调的非负秒数，默认 30.0）、`:curl-program`（默认 `"curl"`）、`:timeout`（单次下载超时正秒数，默认 15）与 `:default-ext`（回退扩展名，默认 `"jpg"`）。

**返回。** 图片缓存句柄。

**错误。** `:cache-dir` 缺失或为空，或数值配额越界时触发 `user-error`。

#### Function: etaf-media-image-cache-get (cache url &optional on-ready)

若 URL 已在 CACHE 磁盘上则立即返回本地文件路径，否则调度异步下载。

**参数。** CACHE 为图片缓存句柄；URL 为远程图片地址；可选 ON-READY 为单参回调 `(PATH)`，在下载落盘后调用。

**语义。** 磁盘命中时刷新文件修改时间与内存 LRU 顺序并立即返回路径；未命中且不在 60 秒失败冷却期内时，将同一 URL 的并发请求合并到单个独立 `curl` 子进程，下载完成后原子改名落盘、淘汰超额旧文件并依次触发排队的 ON-READY 回调。

**返回。** 立即命中时返回本地文件路径字符串，下载中或冷却期内返回 nil。

#### Function: etaf-media-image-cache-file (cache url)

在不执行磁盘或网络 I/O 的前提下返回 URL 在 CACHE 下对应的确定性 SHA-1 本地文件路径。

**返回。** 展开后的文件路径字符串；URL 为空时返回 nil。

#### Function: etaf-media-image-cache-image (cache url &rest image-props)

为已落盘的 URL 返回按 IMAGE-PROPS 构造并受 LRU 管理的 Emacs 图像描述符；文件尚未就绪时返回 nil。

**语义。** 将 IMAGE-PROPS（如 `:max-width` 与 `:max-height`）透传给 `create-image`，并以 `(URL IMAGE-PROPS)` 为键缓存描述符。

**返回。** Emacs 图像描述符或 nil。

#### Function: etaf-media-image-cache-prune (cache)

按修改时间清理 CACHE 磁盘上超出 `:max-disk-files` 上限的最旧缓存文件，同时驱逐内存中指向该文件的描述符。

**返回。** 删除的文件数量。

#### Function: etaf-media-image-cache-clear (cache &optional delete-disk)

清空 CACHE 的内存描述符、失败冷却记录与请求头/代理缓存；DELETE-DISK 非 nil 时同步删除磁盘缓存文件。

**返回。** `t`。

## 播放历史与偏好存储

<!-- index: etaf-media-history-open; etaf-media-history-save-position; 播放历史 -->

各媒体应用通过 `etaf-media-history-*` 统一管理单曲或剧集断点续播进度、最近观看列表与 JSON 编码偏好项。原生 SQLite 可用时经 `etaf-db-open` 落盘，DB-PATH 为 nil、`:memory` 或环境无原生 SQLite 时透明退化为内存哈希表。

#### Function: etaf-media-history-open (db-path &rest options)

在 DB-PATH 打开播放进度与偏好存储。

**参数。** DB-PATH 为 SQLite 文件路径、`":memory:"`、`:memory` 或 nil；OPTIONS 接受 `:namespace`（在同一库内隔离数据的字符串或符号，默认 `"default"`）与 `:max-entries`（单命名空间最大进度条数，正整数，默认 1000）。

**返回。** 媒体历史存储句柄。

#### Function: etaf-media-history-close (store)

幂等关闭媒体历史存储 STORE；当没有其他活动存储共享同一数据库路径时关闭底层 SQLite 连接。

**返回。** 首次关闭返回 `t`，已关闭返回 nil。

#### Function: etaf-media-history-save-position (store item-id position &optional duration metadata)

在 STORE 中写入或更新 ITEM-ID 的播放位置 POSITION（秒）、可选总时长 DURATION 与可 JSON 序列化的 METADATA，并自动清理超出 `:max-entries` 的最旧记录。

**返回。** 已保存的进度 plist `(:item-id :position :duration :updated-at :metadata)`。

#### Function: etaf-media-history-get-position (store item-id)

读取 STORE 中 ITEM-ID 已保存的进度 plist `(:item-id :position :duration :updated-at :metadata)`，无记录时返回 nil。

**返回。** 进度 plist 或 nil。

#### Function: etaf-media-history-recent (store &optional limit)

按最近更新时间倒序返回 STORE 中的进度 plist 列表，最多返回非负整数 LIMIT 条（默认 `:max-entries`）。

**返回。** 进度 plist 列表。

#### Function: etaf-media-history-remove (store item-id)

从 STORE 的播放进度表中删除 ITEM-ID。

**返回。** 实际移除已有条目时返回非 nil，否则返回 nil。

#### Function: etaf-media-history-put-pref (store key value)

将偏好值 VALUE 以 JSON 编码存入 STORE 当前命名空间下的字符串或符号键 KEY，并返回 VALUE。

**返回。** VALUE。

#### Function: etaf-media-history-get-pref (store key &optional default)

读取 STORE 当前命名空间下的偏好键 KEY，未设置时返回 DEFAULT。

**返回。** 解码后的 Lisp 值或 DEFAULT。

## 后台无头音频

<!-- index: etaf-media-bg-audio-start; etaf-media-bg-audio-stop; 后台音频 -->

纯音频播放器与后台听音模式通过 `etaf-media-bg-audio-*` 启动不占用视频画布的独立音频子进程，优先使用 `mpv --no-video`，不可用时回退到 `ffplay -nodisp -autoexit`。

#### Function: etaf-media-bg-audio-start (&rest spec)

根据关键字参数 SPEC 启动独立无头纯音频子进程并返回句柄。

**参数。** SPEC 必传 `:audio-url`、`:file` 或 `:url` 之一，可选 `:headers`、`:proxy`、`:start-seconds`、`:volume`、`:speed` 与 `:on-exit`（自然播完退出时按零参或单参结果 plist 调用）。

**返回。** 后台音频句柄。

**错误。** 未提供音频源，或系统未安装 `mpv` 与 `ffplay` 时触发 `user-error`。

#### Function: etaf-media-bg-audio-stop (handle)

幂等停止后台音频子进程 HANDLE，且不触发 `:on-exit`。

**返回。** 取消了运行中进程时返回非 nil，否则返回 nil。

#### Function: etaf-media-bg-audio-live-p (handle)

当后台音频子进程 HANDLE 正在运行时返回非 nil。

**返回。** 运行中返回 `t`，否则返回 nil。

## 错误与恢复

<!-- index: 视频失败; 可选依赖降级 -->

视频播放可能在四处失败：读取源、校验 Component 调用、寻址 handle，以及运行外部程序。它们都不是独立定义的条件；框架把它们报成 `user-error` 或 `etaf-component-call-error`，解码器失败则写在消息缓冲区里，而不是抛出。

| 失败 | 会发生什么 |
| --- | --- |
| Component 属性超出约定 | 调用时报 `etaf-component-call-error`，点名属性与期望值；什么都不挂载 |
| SRC 不支持、不可读，协议不是 HTTP(S)，或 `:audio-url`、`:proxy`、`:headers` 非法 | 在任何解码器启动之前报 `user-error` |
| handle 没有对应已挂载视频或不是符号 | 每个控制函数都报 `user-error` |
| 同一个 handle 被挂载两次 | `user-error`；第二个视频不挂载 |
| ffmpeg 缺失或无法启动 | 在任何进程存在之前报 `user-error`；什么都不播放 |
| ffprobe 缺失 | `etaf-video-source-info` 返回文档默认元数据 |
| ffplay 缺失 | 视频无声播放；不报错 |
| 上一帧未被领取时新帧到达 | 上一帧被丢弃并计入 `:dropped` |
| 播放中画布更新失败 | 会话被销毁，失败写进 `*Messages*`，最后一幅画面留下 |
| 播放中卸载视频 | 生产者、音频旁路、handle 注册与帧缓存全部释放 |
