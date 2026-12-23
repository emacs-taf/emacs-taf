# etaf-telega

Emacs 里的 Telegram 客户端：界面用 [ETAF](https://github.com/emacs-taf/etaf) 渲染，
账号、会话与 TDLib 数据库仍由 [Telega](https://github.com/zevlg/telega.el) 持有。
不是 Telega 前端的补丁，也不是终端 Telegram 的包装。

## 能力

- **完整 ETAF 应用规范**：独立 buffer 保留 `mode-line`（`:mode-line t`），注册 Runtime `:meta`（支持 `etaf-key-app-overrides` 与 `etaf-ext`），支持 `buffer`、`desktop`、`panel` 三种宿主；切换主题原地响应式重绘，不中断后端连接。
- **四区键盘导航与渐进提示**：`w` 会话列表、`t` 消息区、`r` 对话信息（未开时自动打开并聚焦）、`b` 输入框（可发言对话自动进入编辑）；底部常驻 `etaf-key-hint-bar`；`1`..`9` 直达会话/信息操作或展开消息 Layer 3 行内动作条；方向键与 `n`/`p` 全窗格平滑移动；标准动作槽（`:refresh`/`:theme`/`:search`/`:close`）全应用生效；`C-c C-e` 完整保留给 `etaf-ext`。
- **会话管理与搜索**：内置分组（全部 / 重要 / 在线 / 未读 / 私聊 / 群组 / 频道 / 归档）自动叠加同步的 Telegram 文件夹；支持排序（`\`）、加载更多会话（`M->`）、收藏夹直达（`C-c g s`）、未读/重要/提及/回应快速跳转、实时「正在输入」状态与草稿预览；搜索支持本地、服务端、公开群组频道及全局消息搜索。
- **完整消息阅读与交互**：富文本实体渲染（粗体、斜体、下划线、删除线、行内代码、代码块、引用块、点击或按 `S` 展开剧透、可点击链接与 `#标签`）；转发来源与 `via @bot`；未读分隔线与精确已读回执（`⏳` / `✓` / `✓✓`）；顶部置顶消息横幅与循环跳转；交互式投票（投票、撤票、结束、发起投票）；内联键盘与回复键盘；特殊消息卡片（圆形视频消息、位置、联系人、通话、骰子、系统服务消息）；评论串（`C`）、论坛话题（`C-c T`）、定时消息列表（`C-c S`）与按媒体类型筛选（`C-c /`）。
- **一等公民消息与会话操作**：复制正文（`c`）、复制链接（`l`）、转发（`f`）、删除（`d`）、置顶（`^`）、保存媒体（`s`）、行内翻译切换（`M-t`）、多选标记批量操作（`m` / `U`）、跳转返回栈（`C-c g x`）、会话置顶/静音/归档/已读切换（`P` / `M` / `A` / `M-r`），同时保留 Telega 原生菜单与高级命令（`o` / `i` / `I` / `a` / `L` / `B` / `R` / `=` / `*`）。
- **原地编辑与富媒体输入**：底部固定 `etaf-text-input` 输入框，支持 `@成员` / `#标签` / `/机器人命令` / `:表情简码` 自动补全、表情（`C-c e` / `M-e`）、贴纸（`C-c C-p`）、已保存动图（`C-c C-f`）、文件附件（`C-c C-a`）、剪贴板图片直贴（`C-c C-v`）、静默/去预览/Markdown/定时发送选项以及缓冲内图片/视频/音频查看器。
- **分标签对话信息栏**：概览（资料、简介、快捷操作）、共享媒体、共享文件、共享链接、成员列表 5 个标签，`[` / `]` 切换，`1`..`9` 直接触发。

完整配置项与使用细节见 [docs/manual.md](docs/manual.md) 与 [docs/architecture.md](docs/architecture.md)。

## 要求

- Emacs 29.1 或更新版本。
- 核心框架包：`etaf`、`etaf-media`、`etaf-ui`、`ebox`、`ecss`（通过 `M-x etaf-install` 自动安装，或克隆 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) 使用其 `packages/` 目录）。
- 真实使用时还需要 `telega` 包与服务端（`telega-server` + TDLib）。安装器会安装
  `telega` 包，但不会编译原生 `telega-server`：先安装 TDLib，再运行
  `M-x telega-server-build`（或按 Telega README 手工构建），把 `telega-server`
  放进 `exec-path`。`M-x etaf-install-doctor` 与 `M-x etaf-install-manage` 的
  `?` 会显示同样的提示。测试与离线演示不需要 Telega：
  `etaf-telega-backend-create-function` 换成假后端即可。

## 安装与运行

<!-- BEGIN:GENERATED:pkg-install-zh:etaf-telega -->
### 通过 ETAF 包归档安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(etaf-install-ensure '(etaf-telega))
```

或运行 `M-x etaf-install` 并在菜单中选择 `etaf-telega`。

### 从源码检出安装

全部核心框架包位于 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf)：

```sh
git clone https://github.com/emacs-taf/etaf.git
git clone https://github.com/emacs-taf/etaf-telega.git
```

```elisp
(dolist (pkg '("ecss" "etaf-text-metrics" "ebox" "etaf" "etaf-anim" "etaf-data" "etaf-ui" "etaf-shell" "etaf-media"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-telega")
(require 'etaf-telega)
```
<!-- END:GENERATED:pkg-install-zh:etaf-telega -->

使用源码检出时还需将 `telega` 加入 `load-path`，然后运行 `M-x etaf-telega-open`。

`etaf-telega-open` 不会显示 Telega 自己的 buffer，也不会重新登录；它复用
Telega 的 server 与账号数据。首次触达真实账号前先看
[Telega 的环境说明](#真实账号的边界)。

## 嵌入面板或桌面

`etaf-telega-open` 只是其中一种宿主。已经有自己窗口的调用方直接挂同一个 View：

```elisp
(require 'etaf-telega)
(let ((buffer (get-buffer-create "*Telegram*")))
  (etaf-mount buffer (etaf-telega-view (etaf-telega-create)))
  buffer)
```

View 按它所在的区域排版：窗口够宽时是会话列表加对话页，窄窗口自动变成 Telega
式的单栏；桌面窗口和浮动面板各自按自己的宽度重排。挂载时客户端接管这个 buffer，
`etaf-telega-info`、各条命令与按键都作用于这次挂载的会话；窗口关闭或面板收起时
后端停止观察，模型保留会话状态，再次挂载接着用。调色板切换只让这个 View 重画，
不会重新挂载宿主的 buffer。

挂进 `etaf-posframe` 的浮动面板时，客户端把调色板、模式格和 `亮` / `随` / `暗`
三档标签声明给面板：面板标题栏的切换和 `T` 写同一个状态，点 `亮` 后连消息区一起
重画，不会只换掉面板边框和标题栏。

## 快捷键

按键作用于当前聚焦窗格，底部常驻 `etaf-key-hint-bar` 显示实时可用快捷键。`w` / `t` / `r` / `b` 直达四区，`1`..`9` 直达条目或展开消息 Layer 3 动作条，`?` 打开当前窗格只读帮助，`M-x etaf-palette` 打开命令面板，`C-c C-e` 保留给 `etaf-ext`。

会话列表（`w`）：

| 按键 | 命令 | 作用 |
|---|---|---|
| `n` / `p` / `↓` / `↑` | `etaf-telega-next-chat` / `previous-chat` | 上下移动会话 |
| `RET` / `1`..`9` | `etaf-telega-open-chat` | 打开会话 |
| `j` / `C-c g s` | `etaf-telega-chat-with` / `open-saved-messages` | 按名字跳会话 / 打开收藏夹 |
| `C-c g u` / `i` / `m` / `@` / `!` | `etaf-telega-next-unread-chat` 等 | 跳到未读 / 重要 / 提及 / 未读回应会话 |
| `[` / `]` / `F` | `etaf-telega-previous-filter` / `next-filter` / `select-folder` | 切换内置分组与 Telegram 文件夹 |
| `\` / `M->` / `g` | `etaf-telega-sort` / `load-more-chats` / `refresh` | 排序 / 加载更多 / 刷新 |
| `/` 或 `s` | `etaf-telega-search` | 搜索本地、公开群组频道及全局消息 |
| `M-r` / `P` / `^` / `M` / `A` | `etaf-telega-chat-toggle-*` | 切换已读 / 置顶 / 静音 / 归档 |
| `.` / `C-c C-o` | `etaf-telega-chat-actions` | 展开会话行 Layer 3 快捷操作 |
| `i` `a` `o` `d` `L` `DEL` / `J` `N` | `etaf-telega-native` / `telega-chat-*` | Telega 原生会话命令与建群/加群 |
| `T` / `q` / `Q` | `etaf-telega-toggle-theme` / `bury-buffer` / `etaf-telega-close` | 切换主题 / 隐藏 / 关闭客户端 |

消息区（`t`）、输入框（`b`）与信息栏（`r`）：

| 按键 | 命令 | 作用 |
|---|---|---|
| `n` / `p` / `↓` / `↑` | `etaf-telega-next-message` / `previous-message` | 上下移动消息；越过最新条进入输入框 |
| `RET` | `etaf-telega-activate` | 预览媒体 / 投票 / 展开剧透 / 打开链接或开始输入 |
| `1`..`9` / `.` / `C-c C-o` | `etaf-telega-chat-actions` | 展开消息 Layer 3 动作条（回复、表情、复制、转发、编辑、翻译、置顶、评论/标记、删除） |
| `M-r` / `e` / `+` / `!` | `etaf-telega-reply` / `edit` / `react` | 回复 / 编辑 / 表情回应 |
| `c` / `l` / `f` / `d` / `^` / `s` / `M-t` | `etaf-telega-copy-message` 等 | 复制 / 链接 / 转发 / 删除 / 置顶 / 保存媒体 / 行内翻译 |
| `m` / `U` / `S` / `C` | `etaf-telega-toggle-mark` / `clear-marks` / `toggle-spoiler` / `open-thread` | 多选标记 / 清除 / 剧透切换 / 评论串 |
| `C-c T` / `C-c S` / `C-c /` | `etaf-telega-select-topic` / `toggle-scheduled` / `chat-filter` | 论坛话题 / 定时消息 / 按媒体筛选 |
| `C-c g q` / `p` / `d` / `x` / `u` / `m` / `o` | `etaf-telega-jump-*` / `next-*` | 引用 / 置顶 / 日期 / 返回跳前位置 / 未读 / 提及 / 己发 |
| `>` / `M-<` / `/` / `g` | `etaf-telega-jump-newest` / `load-more` / `chat-search` / `reload-chat` | 跳到最新 / 加载更早 / 搜索 / 重载 |
| `i` / `b` / `C-c C-a` / `C-c C-v` | `etaf-telega-compose` / `attach` / `attach-clipboard` | 输入 / 发附件 / 粘贴剪贴板图片 |
| `C-c e` / `M-e` / `C-c C-p` / `C-c C-f` | `etaf-telega-open-emoji` / `stickers` / `animations` | 表情 / 贴纸 / 已保存动图；输入框还支持 `@` `#` `/` `:` 补全 |
| `C-c C-s` / `C-c C-l` / `C-c C-m` / `C-c C-t` / `C-c C-d` / `C-c C-k` | `etaf-telega-toggle-*` / `schedule-send` / `clear-draft` / `cancel-compose` | 静默 / 去预览 / Markdown / 定时 / 清草稿 / 取消 |
| `r` / `C-c i` / 信息栏 `[` `]` / `q` | `etaf-telega-open-details` / `toggle-details` / `*-details-tab` | 打开或聚焦信息栏、切标签、关闭信息栏 |
| `T` / `q` / `Q` | `etaf-telega-toggle-theme` / `etaf-telega-back` / `etaf-telega-close` | 切换主题 / 退回上一级或会话列表 / 关闭客户端 |

### 自定义按键

可通过 `etaf-telega-keys`（支持按键字符串或标准动作槽 `:refresh` / `:theme` / `:search` / `:close`，值设为 `nil` 可解绑）、`etaf-telega-root-native-keys`（列表区委托给 Telega 原生命令的按键表）、`etaf-telega-chat-native-keys`（消息区委托给 Telega 原生命令的按键表）或全局 `etaf-key-app-overrides` 定制按键：

```elisp
(setq etaf-telega-keys
      '(("x" . etaf-telega-open-saved-messages)))

(add-to-list 'etaf-key-app-overrides
             '(etaf-telega . ((:refresh . "R")
                              (:theme . "M-T"))))
```

## 开发

```sh
make check     # 结构 + 字节编译 + 验收场景
make test      # 只跑验收场景
make clean
```

验收场景全部走假后端，不连网络、不需要 Telega。真实账号验证必须显式指定
隔离的数据目录，并先停掉其他占用该目录的 TDLib 实例。

界面改动必须真实 GUI 验收（使用完整 Emacs 配置验证宽/中/窄/矮窗口与亮暗双主题）。

## 真实账号的边界

- TDLib 同一数据目录只允许一个实例拥有。客户端关闭不等于注销。
- 升级或迁移前停服并备份完整目录（含 WAL），不要拿唯一的生产登录库做实验。
- 本仓库不复制消息数据库；界面所需的状态只在内存里投影。
- 独立 GUI 实例共享同一数据目录时，收尾要先关上一个实例，再开下一个（两个 TDLib 同时在线有损坏风险）。

真机验收时踩过的 Telega/TDLib 事实（不要再当作 bug 重查）：

- **发附件**：`sendMessage` 的回调返回的是本地消息（id 与最终消息不同），而 Telega 只在**确认后**
  才触发 `telega-chat-post-message-hook`。回调里上报 `:sent` 会让每条附件显示两遍；正确做法是回调只记录
  上传（供取消用），确认从钩子里按文件名匹配后上报。
- **语音**：`inputMessageVoiceNote` 的 `:voice_note` 必须是 `inputVoiceNote{voice_note,duration,waveform}`
  对象，不能直接放 `inputFileLocal`——后者让 TDLib 回 `400 InputFile is not specified`，界面上表现为
  永远停在「正在上传」；`duration` 要为正（本仓库用 ffprobe 取，取不到就回退 1 秒）。
- **置顶**：TDLib 只发 `updateMessageIsPinned`，本版 Telega 不更新会话缓存里的 `pinned_message_id`，
  所以会话内新置顶后要经 `searchMessagesFilterPinned` 现查，不能信缓存。
- **已读**：打开会话会把加载的那一页标为已读（`telega--viewMessages`），手动标为未读的会话
  （`unread_count>0` 但读边界已在最新）用 `C-c g u` 会正确地报「没有未读」。
- **清理测试数据**：媒体消息没有文本，服务端搜索按文本找会漏；按「日期 = 今天且 outgoing」的媒体
  消息删除（或按模型里的 `:file :name` 匹配）才能清干净。
