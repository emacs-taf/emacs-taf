;;; etaf-org-widgets.el --- Cognitive, visualization & Org living-doc widgets -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Delegates all shared visualization, comparison and living-doc widgets
;; (`chart', `progress', `keymap', `breadcrumb', `diff', `pros-cons', `demo',
;; `include', `code-ref', `symbol', `project-tree', `git-log', `git-diff',
;; `run') onto `etaf-doc-widget-*', while keeping Org-exclusive superpower
;; widgets (`org-query', `kanban', `clock-summary', `transclude', `backlinks').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-theme)
(require 'etaf-org-assets)
(require 'etaf-org-model)
(require 'etaf-org-env)
(require 'etaf-org-views)
(require 'etaf-org-nodes)

;;; ---------------------------------------------------------------------------
;;; Shared Org helpers
;;; ---------------------------------------------------------------------------

(defun etaf-org-widgets--asset-error-view (env data &optional loading-msg)
  "Render standard error/loading view for L1 asset DATA, or nil if ready."
  (cond
   ((or (null data) (plist-get data :loading))
    (etaf-doc-widget-notice (etaf-org-env-palette env)
                            (or loading-msg "正在加载工作区数据…") 'loading))
   ((plist-get data :error)
    (etaf-doc-widget-notice (etaf-org-env-palette env)
                            (plist-get data :error) 'danger))
   (t nil)))

(defun etaf-org-widgets--first-src-block (env &optional node)
  "Return the first `src-block' plist inside NODE (or ENV), or nil."
  (let ((found (cl-find-if
                (lambda (c)
                  (let ((b (if (etaf-org-node-p c) (etaf-org-node-block c) c)))
                    (and (listp b) (eq (plist-get b :type) 'src-block))))
                (etaf-org-children env node))))
    (when found
      (if (etaf-org-node-p found) (etaf-org-node-block found) found))))

(defun etaf-org-widgets--status-pill (env text variant)
  "Return a subtle soft-tinted status pill (no outer border)."
  (etaf-doc-widget-status-badge (etaf-org-env-palette env) text variant))

;;; ---------------------------------------------------------------------------
;;; 1. Visualization & UI: chart, progress, keymap, breadcrumb (via `etaf-doc')
;;; ---------------------------------------------------------------------------

(defun etaf-org-widgets--parse-chart-series (env)
  "Extract `((LABEL . VALUE) ...)' from `:values' or `:from' Org table."
  (let ((from-name (etaf-org-attr env :from))
        (values-str (etaf-org-attr env :values))
        (labels-str (etaf-org-attr env :labels)))
    (cond
     (from-name
      (when-let* ((tbl (etaf-org-nodes--resolve-named-table env from-name)))
        (let* ((lcol (max 0 (1- (or (etaf-org-attr env :label-col) 1))))
               (vcol (max 0 (1- (or (etaf-org-attr env :value-col) 2))))
               (rows (nthcdr (or (plist-get tbl :header-count) 0)
                             (plist-get tbl :rows))))
          (cl-loop for row in rows
                   for cs = (plist-get row :cells)
                   for lbl = (or (plist-get (nth lcol cs) :raw) "")
                   for raw = (or (plist-get (nth vcol cs) :raw) "0")
                   for num = (if (string-match "-?[0-9]+\\(?:\\.[0-9]+\\)?" raw)
                                 (string-to-number (match-string 0 raw))
                               0)
                   collect (cons lbl num)))))
     ((stringp values-str)
      (etaf-doc-widget-chart-parse-series values-str labels-str))
     (t nil))))

(etaf-org--define-shipped 'chart
  :name "chart"
  :summary "书刊无框数据图表（line/bar/stacked/heatmap，支持 :from 直连 Org 表格）"
  :attrs '((type :type enum :one-of (line bar stacked heatmap) :default bar :doc "图表类型")
           (label :type string :doc "图表标题")
           (values :type string :doc "逗号或空格分隔数据如 A:10,B:20 或 1,3,5")
           (labels :type string :doc "逗号分隔标签（供纯数值序列使用）")
           (from :type string :doc "绑定具名 #+NAME: Org 表格")
           (label-col :type number :integer t :default 1 :min 1 :doc "表格标签列（1-based）")
           (value-col :type number :integer t :default 2 :min 1 :doc "表格数值列（1-based）")
           (unit :type string :default "" :doc "数值单位")
           (width :type number :integer t :default 44 :min 12 :doc "图表宽度（列）")
           (height :type number :integer t :default 6 :min 2 :doc "折线图高度（行）")
           (accent :type accent :default primary :doc "强调色"))
  :view (lambda (env)
           (etaf-doc-widget-chart-view
            (etaf-org--doc-ctx env)
            (or (etaf-org-attr env :type) 'bar)
            (etaf-org-widgets--parse-chart-series env)
            (list :label (etaf-org-attr env :label)
                  :unit (or (etaf-org-attr env :unit) "")
                  :accent (etaf-org-accent env (or (etaf-org-attr env :accent) 'primary))
                  :width (or (etaf-org-attr env :width) 44)
                  :height (max 3 (or (etaf-org-attr env :height) 6))
                  :shaded-heatmap t))))

(etaf-org--define-shipped 'progress
  :name "progress"
  :summary "简洁无外框进度条（单条或列表多条，对齐 etaf-md）"
  :attrs '((title :type string :doc "进度组标题")
           (label :type string :doc "单条标签或标题")
           (value :type number :doc "当前值")
           (max :type number :default 100 :doc "最大值")
           (variant :type accent :default primary :doc "强调色")
           (accent :type accent :doc "强调色别名"))
  :view (lambda (env)
          (let* ((title (or (etaf-org-attr env :title) (etaf-org-attr env :label)))
                 (val (etaf-org-attr env :value))
                 (mx (max 1 (or (etaf-org-attr env :max) 100)))
                 (items (etaf-org-nodes--list-items-of env))
                 (rows
                  (if items
                      (delq nil (mapcar (lambda (it)
                                          (etaf-doc-widget-progress-parse-row
                                           (etaf-org-nodes--item-plain-text it)))
                                        items))
                    (when (numberp val)
                      (let ((pct (min 100 (max 0 (round (* 100.0 (/ (float val) mx)))))))
                        (list (list (or title "进度") val mx pct (format "%d%%" pct))))))))
            (etaf-doc-widget-progress-view
             (etaf-org--doc-ctx env) rows
             (list :title (when (and title items) title)
                   :accent (etaf-org-accent env (or (etaf-org-attr env :accent)
                                                    (etaf-org-attr env :variant)
                                                    'primary)))))))

(etaf-org--define-shipped 'keymap
  :name "keymap"
  :summary "书刊无框定宽快捷键速查表（斜杠不画键帽，对齐 etaf-md）"
  :attrs '((title :type string :doc "标题")
           (columns :type number :integer t :default 2 :min 1 :max 3 :doc "栏数"))
  :view (lambda (env)
          (let ((pairs
                 (delq nil
                       (mapcar (lambda (it)
                                 (let ((s (string-trim (etaf-org-nodes--item-plain-text it))))
                                   (if (string-match "\\`\\(.+?\\)[ \t]*[:：][ \t]*\\(.+\\)\\'" s)
                                       (let ((k (match-string 1 s)) (v (match-string 2 s)))
                                         (cons (string-trim k) (string-trim v)))
                                     (unless (string-empty-p s) (cons s "")))))
                               (etaf-org-nodes--list-items-of env)))))
            (etaf-doc-widget-keymap-view (etaf-org--doc-ctx env) pairs))))

(etaf-org--define-shipped 'breadcrumb
  :name "breadcrumb"
  :summary "行内文档层级面包屑（无外框，对齐 etaf-md）"
  :attrs '((items :type string :required t :doc "以 > 分隔的路径项，支持 [[target][label]]")
           (separator :type string :default "›" :doc "分隔符"))
  :view (lambda (env)
          (let* ((raw (or (etaf-org-attr env :items) ""))
                 (parts (split-string raw "[ \t]*[>›][ \t]*" t))
                 (items
                  (mapcar (lambda (part)
                            (if (string-match "\\`\\[\\[\\([^]]+\\)\\]\\[\\([^]]+\\)\\]\\]\\'" part)
                                (list :label (match-string 2 part) :href (match-string 1 part))
                              (list :label part)))
                          parts)))
            (etaf-doc-widget-breadcrumb-view
             (etaf-org--doc-ctx env) items
             (list :separator (or (etaf-org-attr env :separator) "›"))))))

;;; ---------------------------------------------------------------------------
;;; 2. Comparison & Live Examples: diff, pros-cons, demo (via `etaf-doc')
;;; ---------------------------------------------------------------------------

(defun etaf-org-widgets--diff-extract-lines (env child)
  "Extract raw text lines from diff slot CHILD in ENV."
  (let ((src (etaf-org-widgets--first-src-block env child)))
    (if src
        (split-string (string-trim-right (or (plist-get src :text) "") "\n") "\n")
      (let ((lines nil))
        (dolist (k (etaf-org-children env child))
          (let ((b (if (etaf-org-node-p k) (etaf-org-node-block k) k)))
            (cond
             ((and (listp b) (eq (plist-get b :type) 'paragraph))
              (push (etaf-org-inline-plain-text (plist-get b :inlines)) lines))
             ((and (listp b) (eq (plist-get b :type) 'list))
              (dolist (it (plist-get b :items))
                (push (concat "- " (etaf-org-nodes--item-plain-text it)) lines)))
             ((and (listp b) (plist-get b :text))
              (push (plist-get b :text) lines))
             ((and (listp b) (plist-get b :raw-content))
              (push (plist-get b :raw-content) lines)))))
        (let ((joined (string-trim-right (string-join (nreverse lines) "\n") "\n")))
          (unless (string-empty-p joined) (split-string joined "\n")))))))

(etaf-org--define-shipped 'diff
  :name "diff"
  :summary "LCS 配对对齐代码 Diff（#+before:/#+after:，宽窗并排、窄窗自动统一）"
  :accepts '((before :attrs ((title :type string)))
             (after :attrs ((title :type string))))
  :child-syntax 'markers
  :attrs '((title :type string :doc "对比标题")
           (mode :type enum :one-of (side unified) :default side :doc "默认视图"))
  :view (lambda (env)
          (let* ((children (etaf-org-children env))
                 (before (cl-find 'before children :key #'etaf-org-node-type))
                 (after (cl-find 'after children :key #'etaf-org-node-type)))
            (if (not (and before after))
                (etaf-node 'text (list :color (etaf-org-accent env 'danger))
                           '("diff 需要 #+before: 与 #+after: 两个子块"))
              (let* ((old-src (etaf-org-widgets--first-src-block env before))
                     (new-src (etaf-org-widgets--first-src-block env after))
                     (old-lang (and old-src (plist-get old-src :lang)))
                     (new-lang (or (and new-src (plist-get new-src :lang)) old-lang)))
                (etaf-doc-widget-diff-view
                 (etaf-org--doc-ctx env)
                 (list :title (or (etaf-org-attr env :title) "代码变更")
                       :old-title (or (etaf-org-attr env :title before) "修改前")
                       :new-title (or (etaf-org-attr env :title after) "修改后")
                       :old-lines (etaf-org-widgets--diff-extract-lines env before)
                       :new-lines (etaf-org-widgets--diff-extract-lines env after)
                       :old-lang old-lang
                       :new-lang new-lang)))))))

(defun etaf-org-widgets--pros-cons-body (env nodes col-w accent)
  "Render one side of `pros-cons' for NODES at COL-W with ACCENT."
  (if (= (length nodes) 1)
      (etaf-org-content (etaf-org--env-for-node env (car nodes) col-w))
    (let ((fg (etaf-org-accent env accent)))
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 1))
       (mapcar (lambda (node)
                 (let ((ntitle (etaf-org-attr env :title node)))
                   (etaf-node
                    'column (list :width 'stretch :item-gap '(lh 0))
                    (delq nil
                          (list (when ntitle
                                  (etaf-node 'text (list :color fg :font-weight 'bold)
                                             (list ntitle)))
                                (etaf-org-content
                                 (etaf-org--env-for-node env node col-w)))))))
               nodes)))))

(etaf-org--define-shipped 'pros-cons
  :name "pros-cons"
  :summary "无外框等高优劣权衡对比（#+pro:/#+con:，对齐 etaf-md）"
  :accepts '((pro :attrs ((title :type string)))
             (con :attrs ((title :type string))))
  :child-syntax 'markers
  :attrs '((title :type string :doc "标题"))
  :view (lambda (env)
          (let* ((children (etaf-org-children env))
                 (pros (cl-remove-if-not (lambda (n) (eq (etaf-org-node-type n) 'pro)) children))
                 (cons-list (cl-remove-if-not (lambda (n) (eq (etaf-org-node-type n) 'con)) children)))
            (etaf-doc-widget-pros-cons-view
             (etaf-org--doc-ctx env)
             (list :title (etaf-org-attr env :title)
                   :has-pro (and pros t)
                   :has-con (and cons-list t)
                   :pro-title (if (= (length pros) 1)
                                  (or (etaf-org-attr env :title (car pros)) "优势")
                                "优势")
                   :con-title (if (= (length cons-list) 1)
                                  (or (etaf-org-attr env :title (car cons-list)) "局限")
                                "局限")
                   :pro-body-fn (lambda (w) (etaf-org-widgets--pros-cons-body env pros w 'success))
                   :con-body-fn (lambda (w) (etaf-org-widgets--pros-cons-body env cons-list w 'danger)))))))

(etaf-org--define-shipped 'demo
  :name "demo"
  :summary "清爽效果预览画布 + 底部轻条按需展开源码（对齐 etaf-md）"
  :attrs '((title :type string :default "效果预览" :doc "底栏说明")
           (open :type boolean :default nil :doc "默认展开源码"))
  :view (lambda (env)
          (etaf-doc-widget-demo-view
           (etaf-org--doc-ctx env)
           (list :title (or (etaf-org-attr env :title) "效果预览")
                 :raw-source (string-trim (or (plist-get (etaf-org-env-block env) :raw-content) ""))
                 :lang "org"
                 :toggle-help "展开或收起原始 Org 源码"
                 :copy-help "复制原始 Org 源码"))))

;;; ---------------------------------------------------------------------------
;;; 3. L1 Shared Workspace Widgets & L2 Run (delegated to `etaf-doc')
;;; ---------------------------------------------------------------------------

(etaf-org--define-shipped 'include
  :name "include"
  :summary "L1 沙箱内嵌工作区真实源码片段（单框可跳源码，对齐 etaf-md）"
  :attrs '((src :type string :required t :doc "相对路径")
           (lines :type string :doc "行号区间如 1-20、-10、10-")
           (region :type string :doc "标记区名（#region/#endregion）")
           (section :type string :doc "标题节名")
           (lang :type string :doc "覆盖高亮语言")
           (title :type string :doc "卡片标题"))
  :view (lambda (env)
          (etaf-doc-widget-include-view
           (etaf-org--doc-ctx env) (plist-get (etaf-org-env-block env) :asset-data))))

(etaf-org--define-shipped 'code-ref
  :name "code-ref"
  :summary "L1 按符号或行号实时抽取工作区源码（单框可跳源码，完整平衡 Elisp 表单，对齐 etaf-md）"
  :attrs '((src :type string :required t :doc "源码相对路径")
           (symbol :type string :doc "函数/变量符号名")
           (lines :type string :doc "行号区间")
           (context :type number :integer t :default 0 :doc "上下文行数")
           (lang :type string :doc "高亮语言")
           (title :type string :doc "标题"))
  :view (lambda (env)
          (etaf-doc-widget-code-ref-view
           (etaf-org--doc-ctx env) (plist-get (etaf-org-env-block env) :asset-data))))

(etaf-org--define-shipped 'symbol
  :name "symbol"
  :summary "Emacs 实时符号词条卡（API 词条风，完整首段文档，对齐 etaf-md）"
  :attrs '((name :type string :required t :doc "Emacs 符号名"))
  :view (lambda (env)
          (etaf-doc-widget-symbol-view
           (etaf-org--doc-ctx env) (plist-get (etaf-org-env-block env) :asset-data))))

(etaf-org--define-shipped 'project-tree
  :name "project-tree"
  :summary "L1 工作区实时目录树（点击目录折叠、点击文件直达，对齐 etaf-md）"
  :attrs '((path :type string :default "." :doc "相对目录")
           (depth :type number :integer t :default 2 :min 1 :max 5 :doc "扫描深度")
           (ignore :type string :doc "额外忽略目录/文件名（逗号分隔）")
           (title :type string :doc "标题")
           (clickable :type boolean :default t :doc "文件是否可点击打开"))
  :view (lambda (env)
          (etaf-doc-widget-project-tree-view
           (etaf-org--doc-ctx env) (plist-get (etaf-org-env-block env) :asset-data))))

(etaf-org--define-shipped 'git-log
  :name "git-log"
  :summary "书刊无框提交历史清单（兼容 Git 与 Jujutsu，L1 异步，对齐 etaf-md）"
  :attrs '((limit :type number :integer t :default 8 :min 1 :max 30 :doc "条数")
           (path :type string :doc "限定相对路径")
           (title :type string :doc "标题"))
  :view (lambda (env)
          (etaf-doc-widget-git-log-view
           (etaf-org--doc-ctx env) (plist-get (etaf-org-env-block env) :asset-data))))

(etaf-org--define-shipped 'git-diff
  :name "git-diff"
  :summary "L1 异步 Git/Jujutsu Diff 卡片（逐行增删着色，对齐 etaf-md）"
  :attrs '((rev :type string :doc "修订范围如 HEAD~1")
           (range :type string :doc "修订区间别名如 HEAD~1..HEAD")
           (file :type string :doc "限定文件路径")
           (path :type string :doc "限定文件路径别名")
           (title :type string :default "Git 变更" :doc "标题"))
  :view (lambda (env)
          (etaf-doc-widget-git-diff-view
           (etaf-org--doc-ctx env)
           (plist-get (etaf-org-env-block env) :asset-data)
           "Git 变更")))

(etaf-org--define-shipped 'run
  :name "run"
  :summary "L2 显式确认命令运行卡（绝不自动执行，对齐 etaf-md Runbook）"
  :attrs '((title :type string :default "运行命令" :doc "卡片标题")
           (cwd :type string :doc "相对工作目录"))
  :view (lambda (env)
          (let* ((first-src (etaf-org-widgets--first-src-block env))
                 (lang (or (and first-src (plist-get first-src :lang)) "sh"))
                 (cmd (string-trim (or (and first-src (plist-get first-src :text))
                                       (plist-get (etaf-org-env-block env) :raw-content) "")))
                 (status (etaf-org-block-state env :status))
                 (out (etaf-org-block-state env :output))
                 (res (when (or status out)
                        (list :status status
                              :exit (etaf-org-block-state env :exit)
                              :duration (etaf-org-block-state env :duration)
                              :lines (when (stringp out) (split-string out "\n"))))))
            (etaf-doc-widget-run-view
             (etaf-org--doc-ctx env)
             (list :title (or (etaf-org-attr env :title) "运行命令")
                   :cmd cmd :lang lang :cwd (etaf-org-attr env :cwd)
                   :result res
                   :disabled-p (null etaf-org-allow-actions)
                   :disabled-text "执行已禁用"
                   :empty-error "（空命令）")))))

(provide 'etaf-org-widgets)
;;; etaf-org-widgets.el ends here
