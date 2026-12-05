# etaf-telega 使用手册

`etaf-telega` 是基于 ETAF 的 Emacs Telegram 客户端，复用 `telega` 的 TDLib 账号与 `telega-server` 进程。

## 启动与宿主

- 独立应用：`M-x etaf-telega-open`，在独立 buffer 打开，保留 `mode-line`，注册 Runtime `:meta` (`:app 'etaf-telega`)。
- 桌面与浮动面板：已通过 `etaf-app-register` 注册 `buffer`、`desktop`、`panel` 三种宿主；调用方也可用 `(etaf-telega-view (etaf-telega-create))` 直接挂载。
- 环境检查：`M-x etaf-telega-doctor` 检查 `telega` 包和 `telega-server`（支持 `exec-path` 及 `~/.telega/telega-server`）。
- 关闭客户端：`Q` 或 `M-x etaf-telega-close` 只停止观察，不注销账号，也不终止 `telega-server`。

## 四区键盘导航与渐进提示

客户端遵循 ETAF 渐进式键盘导航体系，底部固定单行状态栏与 `etaf-key-hint-bar`：

- 区域直达键：`w` 会话列表、`t` 消息区、`r` 对话信息（未展开时自动打开并聚焦）、`b` 输入框（可发言对话自动进入编辑，只读频道仅聚焦）。窄窗单栏下 `w` / `t` / `r` 同样可切换窗格。
- 数字直达键 `1`..`9`：
  - 会话列表 (`w`)：直接打开第 1~9 个可见对话。
  - 消息区 (`t`)：为第 1~9 条可见消息展开 Layer 3 行内动作条，再按 `1`..`9` 触发对应动作（`1` 回复、`2` 表情、`3` 复制、`4` 转发、`5` 编辑/打开、`6` 翻译、`7` 置顶、`8` 评论/标记、`9` 删除），`ESC` 收起。
  - 对话信息 (`r`)：直接触发快捷操作或打开对应媒体/文件/链接/成员条目。
- 光标与方向键：`n` / `p` 及方向键上下移动选中会话或消息，左右在相邻区域与行内按钮间切换；`.` 或 `C-c C-o` 在当前会话或消息行原地展开 Layer 3 动作条。
- 标准语义动作槽：`:refresh` (`g`)、`:theme` (`T`，全窗格生效)、`:search` (`/`)、`:close` (`q`) 自动响应 `etaf-key-standard-actions` 与 `etaf-key-app-overrides`。
- `C-c C-e` 完整保留给 ETAF 扩展前缀 (`etaf-ext-key-prefix`)；表情选择器位于 `C-c e`（输入框内亦可按 `M-e` 或输入 `:简码`）。

## 快捷键与命令对照

### 全局（任意窗格）

| 按键 | 命令 | 说明 |
|---|---|---|
| `w` / `t` / `r` / `b` | 区域直达 | 跳到会话列表 / 消息区 / 对话信息 / 输入框 |
| `T` (`:theme`) | `etaf-telega-toggle-theme` | 循环切换暗色 / 亮色 / 跟随 Emacs 主题（不中断后端连接） |
| `j` | `etaf-telega-chat-with` | 按名字切换已知会话或联系人 |
| `C-c g s` | `etaf-telega-open-saved-messages` | 打开收藏夹 (Saved Messages) |
| `C-c C-u` | `etaf-telega-cancel-upload` | 取消当前文件上传 |
| `?` | `etaf-help` | 当前窗格只读快捷键帮助 |
| `Q` | `etaf-telega-close` | 关闭客户端 |

### 会话列表 (`w`)

| 按键 | 命令 | 说明 |
|---|---|---|
| `n` / `p` / `↓` / `↑` | `etaf-telega-next-chat` / `etaf-telega-previous-chat` | 移动选中会话 |
| `RET` / `1`..`9` | `etaf-telega-open-chat` | 打开会话 |
| `[` / `]` | `etaf-telega-previous-filter` / `etaf-telega-next-filter` | 切换内置分组与同步的 Telegram 文件夹 |
| `F` | `etaf-telega-select-folder` | 选择分组或 Telegram 文件夹 |
| `\` | `etaf-telega-sort` | 排序（默认 / 未读 / 名称 / 成员数；`C-u \` 倒序） |
| `M->` | `etaf-telega-load-more-chats` | 加载更多会话 |
| `/` (`:search`) / `s` | `etaf-telega-search` | 搜索会话、公开群组频道及全局消息 |
| `g` (`:refresh`) | `etaf-telega-refresh` | 刷新会话列表 |
| `C-c g u` / `i` / `m` / `@` / `!` | `etaf-telega-next-unread-chat` 等 | 跳到未读 / 重要未读 / 提及 / 未读回应会话 |
| `M-r` / `P` / `^` / `M` / `A` | `etaf-telega-chat-toggle-*` | 切换已读 / 置顶 / 静音 / 归档 |
| `.` / `C-c C-o` | `etaf-telega-chat-actions` | 展开会话行 Layer 3 快捷操作 |
| `i` `a` `o` `d` `L` `DEL` | `etaf-telega-native` | 运行 Telega 原生会话命令 |
| `J` / `N` / `+` | `telega-chat-join-by-link` / `telega-chat-create` | 通过链接加入 / 新建会话 |
| `q` (`:close`) | `bury-buffer` | 隐藏客户端 |

### 消息区 (`t`)

| 按键 | 命令 | 说明 |
|---|---|---|
| `n` / `p` / `↓` / `↑` | `etaf-telega-next-message` / `etaf-telega-previous-message` | 上下移动消息（越过最新条进入输入框） |
| `RET` | `etaf-telega-activate` | 预览媒体 / 投票 / 展开剧透 / 打开链接 / 开始输入 |
| `1`..`9` / `.` / `C-c C-o` | `etaf-telega-chat-actions` | 展开消息 Layer 3 快捷操作条 |
| `i` / `b` | `etaf-telega-compose` | 进入输入框 |
| `M-r` / `e` | `etaf-telega-reply` / `etaf-telega-edit` | 回复 / 编辑己方消息（支持媒体字幕） |
| `+` / `!` | `etaf-telega-react` | 添加或取消表情回应 |
| `c` / `l` | `etaf-telega-copy-message` / `etaf-telega-copy-link` | 复制消息正文（支持多选）/ 复制消息链接 |
| `f` / `d` / `DEL` | `etaf-telega-forward` / `etaf-telega-delete-message` | 转发 / 删除消息（支持多选批量操作） |
| `^` / `s` / `M-t` | `etaf-telega-pin-message` / `etaf-telega-save-media` / `etaf-telega-translate-message` | 置顶 / 保存媒体 / 行内翻译切换 |
| `m` / `U` / `S` | `etaf-telega-toggle-mark` / `etaf-telega-clear-marks` / `etaf-telega-toggle-spoiler` | 多选标记 / 清除标记 / 显隐剧透 |
| `C` | `etaf-telega-open-thread` | 打开频道评论串或讨论线程 |
| `C-c T` / `C-c S` / `C-c /` | `etaf-telega-select-topic` / `etaf-telega-toggle-scheduled` / `etaf-telega-chat-filter` | 切换论坛话题 / 查看定时消息 / 按媒体类型筛选 |
| `C-c g q` / `p` / `d` / `x` | `etaf-telega-jump-*` | 跳到引用 / 置顶（多条循环）/ 日期 / 返回跳转前位置 |
| `C-c g u` / `m` / `@` / `o` | `etaf-telega-next-*` | 跳到未读 / 提及 / 自己发送的消息 |
| `>` / `M->` / `M-<` | `etaf-telega-jump-newest` / `etaf-telega-load-more` | 跳到最新 / 加载更早历史 |
| `/` (`:search`) / `g` (`:refresh`) | `etaf-telega-chat-search` / `etaf-telega-reload-chat` | 搜索消息 / 重载最新历史 |
| `C-c i` / `r` | `etaf-telega-toggle-details` / `etaf-telega-open-details` | 开关或聚焦对话信息栏 |
| `q` (`:close`) | `etaf-telega-back` | 依次退出评论串、定时消息、消息搜索或返回会话列表 |

### 输入框 (`b`) 与对话信息 (`r`)

| 按键 | 命令 | 说明 |
|---|---|---|
| `RET` / `S-RET` | `etaf-telega-send` | 发送消息或确认补全候选 / 换行 |
| `M-p` / `M-n` | `etaf-telega-history-previous` / `etaf-telega-history-next` | 翻阅本会话已发文本历史 |
| `C-c C-s` / `C-c C-l` / `C-c C-m` | `etaf-telega-toggle-*` | 静默发送 / 关闭链接预览 / Markdown 解析 |
| `C-c C-t` / `C-c C-d` / `C-c C-k` | `etaf-telega-schedule-send` / `etaf-telega-clear-draft` / `etaf-telega-cancel-compose` | 定时发送 / 清空草稿 / 取消回复或编辑 |
| `C-c C-a` / `C-c C-v` | `etaf-telega-attach` / `etaf-telega-attach-clipboard` | 发送文件 / 粘贴剪贴板图片 |
| `C-c e` / `M-e` / `C-c C-p` / `C-c C-f` | `etaf-telega-open-emoji` / `stickers` / `animations` | 表情 / 贴纸 / 已保存动图选择器 |
| `@` / `#` / `/` / `:` | 自动补全弹层 | 补全成员 / 标签 / 机器人命令 / 表情简码（`C-n`/`C-p` 选，`RET` 确认） |
| 信息栏 `[` / `]` / `q` | `etaf-telega-previous-details-tab` / `next-details-tab` / `toggle-details` | 切换概览 / 媒体 / 文件 / 链接 / 成员标签；关闭信息栏 |

## 自定义配置与按键覆盖

所有配置项归属 `etaf-telega` 组：

- `etaf-telega-theme`：初始外观（`auto` / `dark` / `light` / `native`）。
- `etaf-telega-split-columns`：多栏布局最小列宽，默认 `120`。
- `etaf-telega-buffer-name`：应用 buffer 名称，默认 `"*ETAF Telegram*"`。
- `etaf-telega-translate-language`：行内翻译目标语言，默认 `"zh"`。
- `etaf-telega-send-chat-action`：输入时是否节流发送「正在输入」状态，默认 `t`。
- `etaf-telega-markdown-default`：是否默认开启 Markdown 解析，默认 `nil`。
- `etaf-telega-keys`：本应用按键覆盖表，支持按键字符串或标准动作槽；值设为 `nil` 可解绑。
- `etaf-telega-root-native-keys` / `etaf-telega-chat-native-keys`：委托给 Telega 原生命令的按键表。

示例：通过 `etaf-telega-keys` 或全局 `etaf-key-app-overrides` 定制按键：

```elisp
;; 方式一：应用内定制
(setq etaf-telega-keys
      '(("x" . etaf-telega-open-saved-messages)
        (:refresh . etaf-telega-reload-chat)))

;; 方式二：全局 ETAF 按应用覆盖（自动识别 :app 'etaf-telega）
(add-to-list 'etaf-key-app-overrides
             '(etaf-telega . ((:refresh . "R")
                              (:theme . "M-T"))))
```
