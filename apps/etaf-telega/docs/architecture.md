# etaf-telega 架构说明

## 模块分层

`etaf-telega` 采用单向数据流架构，内部实现分为 8 个模块（均在 `lisp/` 下），对外 API 统一由根文件 `etaf-telega.el` Commentary 声明：

1. `lisp/etaf-telega-model.el`：纯响应式数据模型（`etaf-ref`），不触碰 buffer 或网络。持有会话列表、文件夹、排序、打字状态、当前对话、历史消息、置顶列表、论坛话题、评论串、定时消息、多选标记、剧透显隐、行内译文、跳转栈、机器人命令、详情栏标签与草稿。
2. `lisp/etaf-telega-backend.el` 与 `lisp/etaf-telega-backend-ext.el`：能力契约（`cl-defgeneric`）与双实现。
   - `etaf-telega-backend-telega`：复用已运行的 Telega `telega-server` 与 TDLib 缓存，将聊天、消息、富文本 UTF-16 实体、投票、内联键盘、话题、评论串、定时消息、文件夹与已读回执投影为纯 plist。
   - `etaf-telega-backend-fake`：完全离线的内存适配器，实现全部能力契约与事件触发原语，供单元测试与 GUI 验收使用。
3. `lisp/etaf-telega-actions.el`：一等公民 Telegram 交互命令，全部走后端能力契约，在真实 Telega 与假后端上行为一致。
4. `lisp/etaf-telega-app.el`：应用生命周期（`etaf-app-open` / `etaf-telega-create` / `etaf-telega-view` / `etaf-telega-session` / `etaf-telega-close-session`）、标准动作槽与按键覆盖合并、方向键路由、点位同步和后端回调分发。
5. `lisp/etaf-telega-theme.el`：三套调色板（`dark` / `light` / `native`）与 `etaf-surface-declare` 宿主外观协议。切换主题仅刷新响应式单元格，不卸载 Runtime 也不中断后端。
6. `lisp/etaf-telega-rich.el`：富文本实体分段渲染、转发来源、交互式投票卡片、内联/回复键盘、特殊消息卡片、行内译文、评论入口与系统服务消息。
7. `lisp/etaf-telega-views.el`：响应式三栏/单栏自适应布局、虚拟滚动列表、置顶条、论坛话题条、媒体筛选条、多选工具栏、详情栏分标签视图与底部 `etaf-key-hint-bar`。
8. `lisp/etaf-telega-account.el`：账号登录/登出桥接，直接复用 Telega 自身授权流程。

## 关键约束

- 同一 TDLib 数据目录只允许单一 `telega-server` 实例连接。
- 所有交互节点遵循 ETAF 键盘无障碍规范（可点击节点声明 `:tab-index 0`，列表与消息区支持 `:on-direction`、四区直达与渐进提示）。
- 消费方与测试只调用 `etaf-telega.el` 导出的公开符号，不依赖 `lisp/` 内部细节。
