;;; tabella-keys.el --- Conflict-free root Host keymap and help notes for Tabella -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Declares customizable `tabella-keys' and conflict-free root Host `:keys'
;; using ETAF standard action slots (`:refresh', `:theme', `:search', `:close').
;; Framework-reserved keys (`w', `t', `r', `b', `Escape', `Tab', `S-Tab', `?',
;; `M-g', `M-f', `C-c v', `C-g' and arrows) are never shadowed.

;;; Code:

(require 'cl-lib)

(defcustom tabella-keys
  '(("C-k" tabella-command-palette "全局命令面板")
    ("\\"  tabella-toggle-sidebar  "折叠 / 展开左侧栏")
    ("["   tabella-go-back         "返回上一页")
    ("]"   tabella-go-forward      "前进下一页")
    ("{"   tabella-narrower-page   "收窄阅读栏宽")
    ("}"   tabella-wider-page      "加宽阅读栏宽")
    ("M-1" tabella-view-1          "切换第 1 个数据库视图")
    ("M-2" tabella-view-2          "切换第 2 个数据库视图")
    ("M-3" tabella-view-3          "切换第 3 个数据库视图")
    ("j"   tabella-next-item       "下一行 / 卡片")
    ("k"   tabella-prev-item       "上一行 / 卡片")
    ("h"   tabella-prev-col        "左移列 / 看板左列")
    ("l"   tabella-next-col        "右移列 / 看板右列")
    ("H"   tabella-board-move-left  "看板卡片左移状态")
    ("L"   tabella-board-move-right "看板卡片右移状态")
    ("RET" tabella-activate        "激活 / 原地编辑 / Peek")
    ("o"   tabella-open-peek       "打开记录（按默认 Peek）")
    ("O"   tabella-cycle-peek      "切换 Side / Center / Full")
    ("e"   tabella-edit-source     "原生源码编辑 / 原地编辑")
    ("v"   tabella-toggle-split    "切换左右分屏实时预览")
    ("a"   tabella-add             "上下文新建 / Page 插块")
    ("A"   tabella-add-base-or-col "新建数据表 / 新增属性列")
    ("c"   tabella-capture         "全局快捷捕捉")
    ("x"   tabella-toggle-or-step  "勾选切换 / 推进状态")
    ("m"   tabella-materialize     "物化轻量行为独立页面")
    ("f"   tabella-filter          "设置视图筛选")
    ("s"   tabella-sort            "设置视图排序")
    ("G"   tabella-toggle-hidden   "展开 / 收起隐藏看板组")
    ("C"   tabella-cycle-calc      "切换当前列 Calculate 统计")
    ("P"   tabella-toggle-pin      "收藏 / 取消收藏")
    ("d"   tabella-archive         "归档（软删除）")
    ("u"   tabella-undo            "撤销上次操作"))
  "Customizable keybinding table for Tabella.
Each entry is a (KEY COMMAND LABEL) triple.  Set to nil to disable default
single-key bindings (useful for Evil or Meow).  Standard actions (`:refresh',
`:theme', `:search', `:close') additionally honour `etaf-key-app-overrides'."
  :type '(repeat (list (string :tag "Key")
                       (symbol :tag "Command")
                       (string :tag "Label")))
  :group 'tabella)

(defconst tabella-help-notes
  (list
   "区域直达：按 w（左侧导航树）、t（中央主画布）、r（右侧 Side Peek 抽屉）直接切区，当前区可用 1~9 快捷直达；按 \\ 折叠左侧栏。"
   "Notion 核心操作：Table 中 h/j/k/l 移格、RET 编辑、o 滑出 Side Peek、C 切表底 Calculate 统计；Board 中 H/L 跨列移状态、G 展开隐藏组；Page 中 a 呼出插块面板、e 跳原生源码、v 左右分屏实时预览。"
   "分层退出：Esc 按序关闭浮层菜单 → 退出原位编辑 → 清空筛选 → 关闭 Side/Center Peek。改键请定制 `tabella-keys'（支持 `etaf-key-app-overrides'）。")
  "Usage notes displayed in ETAF's native `?' help modal.")

(defun tabella-build-keys (handlers)
  "Build the root Host `:keys' list combining standard slots and `tabella-keys'.
HANDLERS is a plist mapping standard slot keywords and command symbols to
interactive callbacks."
  (let ((standard
         (list (list :refresh (plist-get handlers :refresh))
               (list :theme   (plist-get handlers :theme))
               (list :search  (plist-get handlers :search))
               (list :close   (plist-get handlers :close))))
        (custom nil))
    (dolist (entry tabella-keys)
      (let* ((key (nth 0 entry))
             (cmd (nth 1 entry))
             (lbl (nth 2 entry))
             (fn (or (plist-get handlers cmd) cmd)))
        (when (and (stringp key) fn)
          (push (list key fn (or lbl (symbol-name cmd))) custom))))
    (append standard (nreverse custom))))

(provide 'tabella-keys)
;;; tabella-keys.el ends here
