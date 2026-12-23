# etaf-agenda

一个基于 [ETAF](https://github.com/emacs-taf/etaf) 的个人日程与任务应用。今日、日历、清单、项目、习惯、回顾六页共用同一套数据模型：所有记录存放在本地 SQLite 数据库，接入 `etaf-ui` 通用双主题系统（内置 18 套亮/暗成对双主题家族与 `native` 原生跟随模式，支持 3 色种子自定义主题），默认继承全局主题并随 Emacs 深浅背景自动匹配对应亮/暗子色板，不修改字号、完整保留 Emacs 原生模式行。

## 要求

- Emacs 29.1 或更新版本。
- 核心框架包：`etaf`、`etaf-ui`、`ebox`、`ecss`、`ekp`、`etaf-db`（通过 `M-x etaf-install` 自动安装，或位于 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) 的 `packages/` 下）。

## 安装与运行

<!-- BEGIN:GENERATED:pkg-install-zh:etaf-agenda -->
### 通过 ETAF 包归档安装（推荐）

```elisp
(require 'package)
(add-to-list 'package-archives '("etaf" . "https://etaf.top/packages/"))
(package-initialize)
(package-refresh-contents)
(package-install 'etaf-install)
(etaf-install-ensure '(etaf-agenda))
```

或运行 `M-x etaf-install` 并在菜单中选择 `etaf-agenda`。

### 从源码检出安装

全部核心框架包位于 [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf)：

```sh
git clone https://github.com/emacs-taf/etaf.git
git clone https://github.com/emacs-taf/etaf-agenda.git
```

```elisp
(dolist (pkg '("ecss" "etaf-text-metrics" "ebox" "etaf" "etaf-anim" "etaf-data" "etaf-db" "etaf-ui" "etaf-shell"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-agenda")
(require 'etaf-agenda)
```
<!-- END:GENERATED:pkg-install-zh:etaf-agenda -->

数据库默认位于 `~/.emacs.d/etaf-agenda/agenda.sqlite3`，首次打开自动初始化并在旧版本 schema 上按序迁移；`etaf-agenda-open` 也可直接传入自定义数据库路径。界面默认使用英文（`etaf-agenda-language` 默认为 `"en"`），内置 `"en"`、`"zh-CN"`、`"ja"`、`"es"`、`"fr"`、`"de"` 六种主要语言，可在配置中设置或在应用内按 `L` 实时切换并原地重绘；同样支持在运行时直接 `load-theme` 切换深浅主题。

```elisp
;; 可选：切换界面显示语言（默认 "en"，内置 "en" / "zh-CN" / "ja" / "es" / "fr" / "de"）
(setq etaf-agenda-language "zh-CN")

;; 可选：全局选择双主题家族（全部 ETAF 应用共享；默认 paper，内置 18 套双主题家族与 native）与明暗策略
(setq etaf-ui-theme-family 'paper)
(setq etaf-ui-theme-appearance 'auto) ; 'auto | 'light | 'dark

;; 可选：仅为 Agenda 单独指定主题（默认 'inherit 跟随全局）
(setq etaf-agenda-theme 'inherit)

;; 可选：通过 3 个种子色自定义新双主题家族（自动按 OKLCH 与 WCAG AA 推导 35+ 语义角色）
(etaf-ui-register-theme
 'monokai-zen
 :label "Monokai Zen"
 :light '(:bg "#FAF9F5" :fg "#272822" :accent "#C25200")
 :dark  '(:bg "#22231E" :fg "#F8F8F2" :accent "#A6E22E"))
```

完整公开接口清单见入口文件 [etaf-agenda.el](etaf-agenda.el) 的 Commentary。

## 六页与回收站一览

| 页 | 内容 |
| --- | --- |
| 今日 | 逾期、日程、待办、记录与问题、已迁移及底部今日习惯一键打卡；顶置无框线单行新建栏（按 `Tab` / `↓` 按需展开无框二维属性行，输入 `@` / `+` / `#` 自动浮出单行内联候选），搜索无当日命中时展示跨日期命中提示 |
| 日历 | 年视图（无框微底色 12 月概览与热力图例）、月视图（7 列自适应网格）与 7 日周视图切换（`W`），四面零抖动高亮选框；宽/中屏右栏与窄屏网格下方内联抽屉同步列出选中日的日程与待办 |
| 清单 | 按时间、领域、项目或状态无框胶囊分组（`g`），长分组自动按视口窗口化挂载并随移动或展开按需加载，支持显示/隐藏已完成（`H`），过去日期的记录与事件独立归入「历史记录」不混入逾期 |
| 项目 | 真实任务完成进度条（不计入记录与问题）、标题行安静原位操作（`编辑`、`归档`、`删除`、`+ 新阶段`）与各阶段原位改名及快速添加 |
| 习惯 | 单行紧凑近 21 天（窄屏 14 天）1:1 正方格打卡矩阵，支持点击任意日期或 `h` / `l` 补卡，按 `RET` 滑出专属习惯详情抽屉（每周目标步进、近 30 天统计与 28 天周一至周日补卡网格） |
| 回顾 | 月度柔和表面 KPI、按领域/按项目条形分布、周一至周日等间距圆角热力方格（点击直达对应日期）、高频迁移警示与回收站入口 |
| 回收站 | 汇总已放弃与软删除条目，支持 `R` 一键恢复至原计划状态或 `d` 永久清除 |

## 响应式视口与最小尺寸

界面采用无框线柔和表面色阶与留白分层，默认极简两栏并按需滑出右侧抽屉：

- **宽屏（≥ 126 列）**：左侧浅底色导航栏（语义色点、底部回收站与可拖动分隔线）+ 宽敞中央阅读舞台两栏布局；按 `RET` 看详情或进入日历页时按需展开右栏，`Esc` 一键收起。
- **中屏（88–125 列）**：自动折叠左栏，顶栏出现视角切换入口；主舞台默认单栏，按 `RET` 或在日历页时展开右侧双栏。
- **窄屏（< 88 列）**：顶栏自动折为两行紧凑布局，主区单栏展示（日历页在网格下方自动展开当日日程与待办抽屉）；按 `RET` 时详情抽屉接管画布，`Esc` 返回。
- **矮屏（≤ 25 行）**：主区与侧栏保持内部独立滚动与紧凑行距。
- **最小可用视口**：72 × 20；更小尺寸下保持结构不崩溃并通过内部滚动访问全部内容。

## 键盘与鼠标交互

遵循 ETAF 统一键盘导航协议，保留 `Tab`、`Shift-Tab`、`M-g`、方向键、`Esc` 与 `?` 等框架通用键；所有应用级按键均可通过 `defcustom` 变量 `etaf-agenda-key-bindings` 按动作键覆盖：

| 键 | 作用 |
| --- | --- |
| `M-1` … `M-6` | 切换今日 / 日历 / 清单 / 项目 / 习惯 / 回顾页 |
| `Tab` / `S-Tab` | 在左侧栏、主工作区与右侧按需详情抽屉之间切换焦点 |
| `;` / `F` / `M-f` | 唤起零遮挡圆角键帽直达（`;` 当前激活面板、`F` / `M-f` 全屏所有可见控件），横向按钮落在相邻空白行、纵向列表对齐于右侧空白列，1~2 键覆盖全部控件 |
| `j` / `k`、`J` / `K`、`C-d` / `C-u` | 单条上下移动、跨分组（或 10 条）快速跳行、半屏翻页 |
| `.` / `:` | 展开当前选中条目的内联动作条 / 打开全局可搜索命令面板 |
| `h` / `l` / `T` | 前一天 / 后一天 / 回到今天（习惯页移动补卡光标日） |
| `[` / `]` | 上一年 / 下一年、上个月 / 下个月或上一周 / 下一周 |
| `W` | 在日历页循环切换年视图 / 月视图 / 周视图 |
| `a` / `c` | 原位无框线单行新建（`Enter` 直接创建，`C-RET` 连续创建下一条；按 `Tab` 或 `↓` 展开无框二维属性行，`↑` / `↓` 切属性行、`←` / `→` 直接选值、`Space` 勾选多标签；中文或空格后输入 `@` / `+` / `#` 自动浮出单行候选并按 `Tab` 上屏）/ minibuffer 快捷捕捉 |
| `e` | 原位编辑选中条目标题（聚焦左栏领域或项目时为原位改名/编辑项目） |
| `RET` | 按需滑出右侧无框线详情抽屉（四类型切换、状态与优先级直选胶囊、任务时间段设置、习惯专属面板）或在焦点控件上激活 |
| `x` | 完成 / 撤销完成（支持逾期、循环任务自动生下次、习惯打卡） |
| `m` / `M` | 智能迁移（逾期→今天 / 当日→明天 / 已迁移→迁回）/ 批量延逾期至今日 |
| `s` / `!` / `S` | 切换状态 / 切换优先级 / 调整计划日期 |
| `z` / `d` / `R` / `u` | 放弃 / 软删除（聚焦左栏领域或项目时安全删除并保留任务至收件箱；回收站内为永久清除）/ 在回收站恢复条目 / 无损撤销 |
| `/` / `f` | 防抖实时搜索（支持正文、`#标签`、`@领域`、`+项目`、`P1–P3`）/ 筛选视角或切换项目 |
| `g` / `H` | 切换清单分组 / 显示或隐藏已完成 |
| `A` / `P` | 新建领域（项目页为新建阶段）/ 新建项目 |
| `V` | 在 18 套内置亮/暗双主题家族、用户自定义主题、Emacs 原生配色及 `auto / light / dark` 明暗模式间实时切换 |
| `L` | 在内置主要语言（English / 简体中文 / 日本語 / Español / Français / Deutsch）间实时切换界面语言 |
| `Esc` | 分层退出（原位编辑 → 新建行 → 搜索 → 详情抽屉 → 取消选中） |
| `?` | 打开 ETAF 原生快捷键帮助面板 |

自然语言捕捉同时兼容英文与中文语法（不受当前界面显示语言限制）：
- 英文示例：`tomorrow 15:00-16:00 Design review P1 #UI @Work +Website ~45min due:fri repeat:weekly`，习惯如 `daily Morning run`、`weekdays Read 30m`、`3x/week Strength`
- 中文示例：`明天 15:00-16:00 评审设计 P1 #UI @工作 +网站改版 ~45m 截止:周五 重复:每周`，习惯如 `每天 晨跑`、`每周3次 力量训练`，另支持 `- 记录`、`? 问题` 及全角冒号 `15：00`

## 开发与验证

```sh
make check     # 结构检查 + 严格字节编译 + 全部验收场景 + 公开 API 边界检查
make test      # 运行全部公开行为验收场景
make clean
```
