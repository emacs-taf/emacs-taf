# 标准钩子

钩子是框架在确定时刻运行的观察点。这些钩子都是 abnormal hook：值是一列函数；设置了缓冲区局部值时，该值在这个缓冲区里替代全局列表。每行链接到记录参数、时机与错误处理的条目。

<!-- index: 钩子; abnormal hook; 观察点 -->

| 钩子 | 运行时机 | 调用参数 | 错误 |
| --- | --- | --- | --- |
| [`ebox-unmount-functions`](ebox-mount-lifecycle.md#hook-ebox-unmount-functions) | `ebox-unmount-buffer` 释放挂载时，在挂载被摘下、显示设置被恢复之前，所以缓冲区此时仍能回答 `ebox-buffer-mount`。 | 缓冲区 | 出错会从 `ebox-unmount-buffer` 向外抛出、中止释放，挂载保持存活。 |
| [`ebox-focus-change-functions`](focus.md#hook-ebox-focus-change-functions) | `ebox-focus` 移动了挂载的焦点；焦点未变时不运行，且在焦点操作内部运行，因此挂载已经报告新焦点。 | 之前的焦点节点（或 nil）与新的焦点节点（或 nil） | 错误从运行该钩子的焦点操作向外传播。 |
| [`ebox-after-flush-functions`](incremental-updates-and-publication.md#hook-ebox-after-flush-functions) | 一次 flush 真正发布之后，在观察者与后台同步之后；缓冲区已显示新输出，几何已确定。 | 缓冲区 | 一个函数出错不影响其余函数运行。 |
| [`ebox-viewport-prepare-functions`](viewport.md#hook-ebox-viewport-prepare-functions) | `ebox-refit` 更新视口尺寸之后、重排 flush 之前，供响应式层在同一轮 flush 中提交视口驱动更新。 | 缓冲区 | 一个函数出错不阻止其余函数。 |
| [`ebox-viewport-change-functions`](viewport.md#hook-ebox-viewport-change-functions) | 视口尺寸变化后——窗口缩放或 `ebox-mount-set-viewport`——新尺寸的重排完成时。 | 缓冲区 | 一个函数出错不阻止其余函数。 |
| [`ebox-display-change-functions`](viewport.md#hook-ebox-display-change-functions) | 缓冲区文本缩放稳定且保留树完成重新测量后，固定尺寸视口也会收到通知。 | 缓冲区 | 回调错误由视口任务报告；中断后未开始的工作留在队列里。 |
| [`ebox-display-window-change-functions`](viewport.md#hook-ebox-display-window-change-functions) | 窗口变化稳定且挂载已 refit，窗口刚成为缓冲区的显示窗口或其正文像素尺寸变了；固定视口也会收到，借走的行不算。 | 缓冲区和它的显示窗口 | 出错会中止该 frame 这一批的剩余工作，由视口任务报告。 |
| [`etaf-runtime-mount-functions`](runtime.md#hook-etaf-runtime-mount-functions) | `etaf-mount` 完成首次发布并登记 Runtime 之后。 | Runtime | 单个函数的错误被隔离，不影响挂载与其余观察者。 |
| [`etaf-runtime-after-commit-functions`](runtime.md#hook-etaf-runtime-after-commit-functions) | 已挂载 Runtime 提交了一次应用变更之后（不含首次挂载与纯呈现层 flush）。 | Runtime | 单个函数的错误被隔离。 |
| [`etaf-runtime-after-flush-functions`](runtime.md#hook-etaf-runtime-after-flush-functions) | RUNTIME 缓冲区完成一次非呈现层 Ebox flush 之后（含 `:overflow scroll` 滚动、refit 与应用提交）。 | Runtime | 单个函数的错误被隔离。 |
| [`etaf-runtime-unmount-functions`](runtime.md#hook-etaf-runtime-unmount-functions) | 已挂载 Runtime 开始卸载时，在保留段与缓冲区绑定释放之前。 | Runtime | 单个函数的错误被隔离。 |
| [`etaf-runtime-meta-change-functions`](runtime.md#hook-etaf-runtime-meta-change-functions) | 已挂载 Runtime 的解析后元数据快照经由 `etaf-runtime-set-meta` 或响应式元数据来源发生变化时。 | Runtime 与独立的元数据 plist | 单个函数的错误被隔离。 |
| [`etaf-runtime-focus-change-functions`](runtime.md#hook-etaf-runtime-focus-change-functions) | 已挂载 Runtime 内的逻辑 Host 焦点发生变化时。 | Runtime、前一个 Host ID（或 nil）与新 Host ID（或 nil） | 单个函数的错误被隔离。 |
| [`etaf-activity-change-functions`](applications.md#hook-etaf-activity-change-functions) | 跨应用实时活动被发布、更新或移除时。 | EVENT（`publish` 或 `remove`）、活动 ID 与独立活动 plist（或 nil） | 单个函数的错误被隔离。 |
| [`etaf-app-register-functions`](applications.md#hook-etaf-app-register-functions) | `etaf-app-register` 注册或更新应用清单时。 | 应用 ID 符号与独立清单 plist | 单个函数的错误被隔离。 |
| [`etaf-notify-functions`](applications.md#hook-etaf-notify-functions) | `etaf-notify` 记录一条新通知或分组聚合通知时。 | 独立通知 plist | 单个函数的错误被隔离。 |
| [`etaf-overlay-sync-functions`](applications.md#hook-etaf-overlay-sync-functions) | 全屏或悬浮画中画视口几何变化完成后。 | 无参数 | 单个函数的错误被隔离。 |
| [`etaf-key-navigation-enter-hook`](keyboard.md#hook-etaf-key-navigation-enter-hook) | 键盘状态切换回 `navigation` 时（例如退出文本输入或原始按键直通）。 | Runtime | 单个函数的错误被隔离。 |
| [`etaf-keys-base-binding-functions`](keyboard.md#hook-etaf-keys-base-binding-functions) | 重建 `etaf-base-map` 时。 | 目标 keymap 与 `MODAL-P` | 向重建调用方传播。 |
| [`etaf-keys-pane-focus-hook`](keyboard.md#hook-etaf-keys-pane-focus-hook) | 键盘焦点移至已提交 Host 引用时。 | Runtime 与聚焦的 Host 引用 | 单个函数的错误被隔离。 |
| [`etaf-keys-modal-guard-functions`](keyboard.md#hook-etaf-keys-modal-guard-functions) | 导航态键表在活动作用域键表之下合成守卫键表时。 | Runtime 与 `BOUNDARY-P` | 单个函数的错误被隔离。 |
| [`etaf-keys-dismiss-functions`](keyboard.md#hook-etaf-keys-dismiss-functions) | 按 Escape 查询或关闭活动扩展层时。 | Runtime 与可选 `QUERY-ONLY` | 单个函数的错误被隔离。 |
| [`etaf-keys-reserved-event-functions`](keyboard.md#hook-etaf-keys-reserved-event-functions) | `etaf-keys-reserved-events` 收集额外保留事件向量时。 | 无参数 | 单个函数的错误被隔离。 |
| [`etaf-inspect-value-preview-functions`](runtime.md#hook-etaf-inspect-value-preview-functions) | Runtime 内省生成值的预览字符串时。 | 待格式化值 | 首个非 nil 字符串胜出；错误不中断内省。 |
| [`etaf-inspect-binding-format-functions`](runtime.md#hook-etaf-inspect-binding-format-functions) | `etaf-runtime-inspect-component` 格式化命名绑定条目时。 | 绑定名与值 | 首个非 nil plist 胜出；错误不中断内省。 |

## 说明

- `ebox-unmount-functions` 是显式释放的钩子。kill 缓冲区时，挂载经缓冲区的 kill 钩子释放，不会运行它。
- 钩子在挂载的缓冲区里运行。只属于某个应用缓冲区的函数用缓冲区局部注册，`(add-hook 'HOOK FUNCTION nil t)`；属于整个进程的用全局列表。
- `:on-focus-enter` 建立在 `ebox-focus-change-functions` 上：ETAF 计算前后两个节点之间的 Host，从最近的开始逐个派发回调。
