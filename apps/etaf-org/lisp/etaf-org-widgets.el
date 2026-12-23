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
(require 'etaf-org-env)
(require 'etaf-org-theme)
(require 'etaf-org-nodes)
(require 'etaf-org-assets)

(declare-function etaf-org--locate-id "etaf-org-model" (session id))
(declare-function etaf-org--open-target "etaf-org-model" (session target))
(declare-function etaf-org--block-views "etaf-org-views" (blocks env))
(declare-function etaf-org--keyword-kind "etaf-org-views" (todo todo-keywords))
(declare-function etaf-org--timestamp-text "etaf-org-views" (stamp))
(declare-function etaf-org--parse-timestamp "etaf-org-parse" (string start))
(declare-function etaf-org-inline-plain-text "etaf-org-parse" (inlines))
(declare-function etaf-org-section-title-plain "etaf-org-parse" (section))
(declare-function etaf-org-section-level "etaf-org-parse" (section))
(declare-function etaf-org-section-body "etaf-org-parse" (section))
(declare-function etaf-org-section-children "etaf-org-parse" (section))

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
                                       (cons (string-trim (match-string 1 s))
                                             (string-trim (match-string 2 s)))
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

;;; ---------------------------------------------------------------------------
;;; 4. Org-Exclusive L1 Superpowers: org-query, kanban, clock-summary,
;;;    transclude, backlinks
;;; ---------------------------------------------------------------------------

(defun etaf-org-widgets--jump-query-row (session row)
  "Jump to the heading represented by query ROW."
  (let ((file (plist-get row :file))
        (id (plist-get row :id))
        (self (and session (plist-get session :file))))
    (cond
     ((and session id (or (null file) (equal file self)))
      (etaf-org--locate-id session id))
     ((and file (file-readable-p file))
      (find-file-other-window file)
      (goto-char (point-min))
      (forward-line (1- (or (plist-get row :line-start) 1))))
     (t nil))))

(defun etaf-org-widgets--render-kanban-columns (env session rows col-names title)
  "Render ROWS grouped into responsive Kanban lanes (min 22ch per lane)."
  (let* ((avail (etaf-org-available-width env))
         (n (max 1 (length col-names)))
         (per-row (max 1 (min n (floor (/ (+ avail 2) 24)))))
         (buckets (mapcar (lambda (name)
                            (cons name
                                  (cl-remove-if-not
                                   (lambda (r) (equal (upcase (or (plist-get r :todo) "")) (upcase name)))
                                   rows)))
                          col-names))
         (lane-views
          (mapcar
           (lambda (bucket)
             (let* ((cname (car bucket))
                    (items (cdr bucket))
                    (accent (cond ((member (upcase cname) '("DONE" "CLOSED")) 'success)
                                  ((member (upcase cname) '("NEXT" "DOING" "STARTED")) 'primary)
                                  ((member (upcase cname) '("WAIT" "HOLD")) 'neutral)
                                  (t 'warning)))
                    (accent-col (etaf-org-accent env accent)))
               (etaf-node 'column
                          (append
                           (list :width 'stretch :item-gap '(lh 1)
                                 :background-color (etaf-org-surface env 'raised)
                                 :border-left (etaf-org--hairline env)
                                 :border-right (etaf-org--hairline env)
                                 :border-bottom (etaf-org--hairline env)
                                 :border-top (list '(px 1) 'solid accent-col)
                                 :padding '((lh 1) (ch 1)))
                           (when (> per-row 1)
                             '(:flex-basis (ch 0) :flex-grow 1 :min-width (ch 0))))
                          (cons
                           (etaf-node 'flex (list :width 'stretch :align-items 'center :justify-content 'space-between
                                                  :padding-bottom '(lh 0))
                                      (list (etaf-node 'text (list :color accent-col :font-weight 'bold)
                                                       (list cname))
                                            (etaf-node 'text (list :color (etaf-org--muted env))
                                                       (list (format "%d" (length items))))))
                           (if items
                               (mapcar
                                (lambda (r)
                                  (let ((row r)
                                        (pri (plist-get r :priority))
                                        (dl (plist-get r :deadline))
                                        (overdue (plist-get r :overdue)))
                                    (etaf-node 'column
                                               (list :width 'stretch :item-gap '(lh 0)
                                                     :background-color (etaf-org--env-color env :bg)
                                                     :border (etaf-org--hairline env)
                                                     :padding '((lh 0) (ch 1)))
                                               (delq nil
                                                     (list
                                                      (etaf-node 'box '(:width stretch :wrap-mode word)
                                                                 (list
                                                                  (etaf-org--leaf-button
                                                                   env (or (plist-get row :title) "")
                                                                   (lambda () (etaf-org-widgets--jump-query-row session row))
                                                                   :color (etaf-org--env-color env :ink) :bold t
                                                                   :help "跳到此任务")))
                                                      (when (or pri dl)
                                                        (etaf-node
                                                         'flex (list :width 'stretch :column-gap '(ch 1) :flex-wrap 'wrap)
                                                         (delq nil
                                                               (list
                                                                (when pri
                                                                  (etaf-org-widgets--status-pill
                                                                   env (format "#%s" pri)
                                                                   (cond ((equal pri "A") 'danger)
                                                                         ((equal pri "B") 'warning)
                                                                         (t 'neutral))))
                                                                (when dl
                                                                  (let ((short-dl
                                                                         (if (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" dl)
                                                                             (match-string 1 dl)
                                                                           dl)))
                                                                    (etaf-node 'text
                                                                               (list :color (if overdue
                                                                                                (etaf-org-accent env 'danger)
                                                                                              (etaf-org--muted env)))
                                                                               (list (if overdue
                                                                                         (concat "逾期 " short-dl)
                                                                                       short-dl))))))))))))))
                                items)
                             (list (etaf-node 'text (list :color (etaf-org--env-color env :faint)) '("（空）"))))))))
           buckets))
         (lane-rows (seq-partition lane-views per-row)))
    (etaf-node 'column (list :width 'stretch :item-gap '(lh 1))
               (delq nil
                     (cons
                      (when title (etaf-node 'text (list :font-weight 'bold) (list title)))
                      (mapcar (lambda (chunk)
                                (if (= (length chunk) 1)
                                    (car chunk)
                                  (etaf-node 'flex (list :width 'stretch :column-gap '(ch 2) :align-items 'stretch)
                                             chunk)))
                              lane-rows))))))

(defun etaf-org-widgets--format-date (raw)
  "Format Org timestamp string RAW into clean readable text."
  (when (and (stringp raw) (not (string-empty-p raw)))
    (let ((parsed (and (fboundp 'etaf-org--parse-timestamp)
                       (etaf-org--parse-timestamp raw 0))))
      (if parsed
          (etaf-org--timestamp-text (car parsed))
        (string-trim raw "[<[]" "[>]]")))))

(defun etaf-org-widgets--todo-variant (env row)
  "Return semantic pill variant for query ROW's TODO keyword in ENV."
  (let* ((todo (plist-get row :todo))
         (leg (etaf-org-env-legacy-env env))
         (kws (and leg (plist-get leg :todo-keywords)))
         (kind (and todo (etaf-org--keyword-kind todo kws))))
    (pcase kind
      ('done 'success)
      ('progress 'info)
      ('hold 'neutral)
      (_ (if (eq (plist-get row :todo-state) 'done) 'success 'warning)))))

(defun etaf-org-widgets--todo-pill (env session row)
  "Return interactive or static status pill for query ROW's TODO keyword."
  (when-let* ((todo (plist-get row :todo)))
    (let* ((variant (etaf-org-widgets--todo-variant env row))
           (lno (plist-get row :line-start))
           (file (plist-get row :file))
           (self (and session (plist-get session :file)))
           (can-cycle (and etaf-org-interactive-todo session lno
                           (or (null file) (equal file self)))))
      (if can-cycle
          (let ((fg (etaf-org-accent env variant))
                (bg (etaf-org-accent env variant t)))
            (etaf-org--leaf-button
             env (format " %s " todo)
             (lambda () (etaf-org-assets-cycle-todo session lno todo))
             :color fg :background bg :bold t
             :help "点击切换 TODO 状态"))
        (etaf-org-widgets--status-pill env todo variant)))))

(defun etaf-org-widgets--query-row-view (env session row idx mode)
  "Render one `org-query' ROW at IDX in MODE (`table', `list', or `timeline')."
  (let* ((muted (etaf-org--muted env))
         (faint (or (etaf-org--env-color env :faint) muted))
         (pri (plist-get row :priority))
         (dl (etaf-org-widgets--format-date (plist-get row :deadline)))
         (sc (etaf-org-widgets--format-date (plist-get row :scheduled)))
         (date-str (or dl sc))
         (overdue (plist-get row :overdue))
         (tags (plist-get row :own-tags))
         (title-btn (etaf-org--leaf-button
                     env (or (plist-get row :title) "")
                     (lambda () (etaf-org-widgets--jump-query-row session row))
                     :role 'link :color (etaf-org--env-color env :link)
                     :help "跳到该节")))
    (pcase mode
      ('list
       (etaf-node
        'flex (list :width 'stretch :column-gap '(ch 1) :align-items 'start)
        (delq nil
              (list
               (etaf-node 'text (list :color muted) '("•"))
               (etaf-org-widgets--todo-pill env session row)
               (when pri
                 (etaf-org-widgets--status-pill
                  env (format "#%s" pri)
                  (cond ((equal pri "A") 'danger) ((equal pri "B") 'warning) (t 'neutral))))
               (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1 :wrap-mode word) (list title-btn))
               (when date-str
                 (etaf-node 'text (list :color (if overdue (etaf-org-accent env 'danger) muted))
                            (list (if overdue (concat "逾期 " date-str) date-str))))))))
      ('timeline
       (let ((bar-col (if overdue (etaf-org-accent env 'danger) (etaf-org-accent env 'primary))))
         (etaf-node
          'column (list :width 'stretch :item-gap '(lh 0)
                        :border-left (list '(px 2) 'solid bar-col)
                        :padding-left '(ch 2) :margin-bottom '(lh 1))
          (delq nil
                (list
                 (etaf-node 'text (list :color bar-col :font-weight 'bold)
                            (list (or (and overdue date-str (concat "逾期 · " date-str))
                                      date-str "无排期")))
                 (etaf-node
                  'flex (list :width 'stretch :column-gap '(ch 1) :align-items 'center)
                  (delq nil
                        (list
                         (etaf-org-widgets--todo-pill env session row)
                         (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1 :wrap-mode word) (list title-btn))
                         (when tags
                           (etaf-node 'text (list :color faint)
                                      (list (concat ":" (string-join tags ":") ":"))))))))))))
      (_
       (etaf-node
        'flex (list :width 'stretch :column-gap '(ch 1) :align-items 'center
                    :border-top (when (= idx 0) (etaf-org--hairline env))
                    :border-bottom (etaf-org--hairline env))
        (delq nil
              (list
               (etaf-org-widgets--todo-pill env session row)
               (when pri
                 (etaf-org-widgets--status-pill
                  env (format "#%s" pri)
                  (cond ((equal pri "A") 'danger) ((equal pri "B") 'warning) (t 'neutral))))
               (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1 :wrap-mode word) (list title-btn))
               (when date-str
                 (etaf-node 'text (list :color (if overdue (etaf-org-accent env 'danger) muted))
                            (list (if overdue (concat "逾期 " date-str) date-str))))
               (when tags
                 (etaf-node 'text (list :color faint)
                            (list (concat ":" (string-join tags ":") ":")))))))))))

(etaf-org--define-shipped 'org-query
  :name "org-query"
  :summary "Org 原生活任务/笔记查询视图（书刊无框列表，支持 table/list/timeline/kanban）"
  :attrs '((scope :type enum :one-of (file subtree workspace) :default file :doc "查询范围")
           (todo :type string :doc "过滤 TODO 关键词（逗号分隔）")
           (tags :type string :doc "过滤标签（支持 -tag 排除）")
           (priority :type string :doc "过滤优先级如 A,B")
           (where :type string :doc "属性等值过滤如 OWNER=我")
           (sort :type enum :one-of (none deadline scheduled priority title) :default none :doc "排序字段")
           (view :type enum :one-of (table list timeline kanban) :default table :doc "呈现形态")
           (columns :type string :default "TODO,NEXT,WAIT,DONE" :doc "kanban 模式栏列表")
           (limit :type number :integer t :default 50 :min 1 :max 200 :doc "最大条数")
           (title :type string :doc "标题"))
  :view (lambda (env)
          (let* ((data (plist-get (etaf-org-env-block env) :asset-data))
                 (session (etaf-org-env-session env))
                 (title (or (etaf-org-attr env :title) "Org 查询结果"))
                 (mode (or (etaf-org-attr env :view) 'table))
                 (muted (etaf-org--muted env)))
            (or (etaf-org-widgets--asset-error-view env data "正在查询 Org 节点…")
                (let ((rows (plist-get data :rows)))
                  (cond
                   ((eq mode 'kanban)
                    (etaf-org-widgets--render-kanban-columns
                     env session rows
                     (split-string (or (etaf-org-attr env :columns) "TODO,NEXT,WAIT,DONE") "[, \t]+" t)
                     title))
                   ((null rows)
                    (etaf-node 'text (list :color muted) (list (format "%s：无匹配条目" title))))
                   (t
                    (let ((ordered (if (eq mode 'timeline)
                                       (sort (copy-sequence rows)
                                             (lambda (a b)
                                               (string< (or (plist-get a :deadline)
                                                            (plist-get a :scheduled) "9999")
                                                        (or (plist-get b :deadline)
                                                            (plist-get b :scheduled) "9999"))))
                                     rows)))
                      (etaf-node
                       'column (list :width 'stretch :item-gap '(lh 0))
                       (append
                        (list
                         (etaf-node 'flex (list :width 'stretch :align-items 'center :padding-bottom '(lh 1))
                                    (list (etaf-node 'text (list :font-weight 'bold) (list title))
                                          (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                                          (etaf-node 'text (list :color muted) (list (format "共 %d 条" (length ordered)))))))
                        (cl-loop for r in ordered for idx from 0
                                 collect (etaf-org-widgets--query-row-view env session r idx mode))))))))))))

(etaf-org--define-shipped 'kanban
  :name "kanban"
  :summary "Org 原生响应式多栏任务看板（从当前子树、#custom-id 或工作区生成）"
  :attrs '((source :type string :default "subtree" :doc "subtree / file / workspace / #custom-id")
           (columns :type string :default "TODO,NEXT,WAIT,DONE" :doc "看板列状态（逗号分隔）")
           (tags :type string :doc "过滤标签")
           (title :type string :doc "看板标题"))
  :view (lambda (env)
          (let* ((data (plist-get (etaf-org-env-block env) :asset-data))
                 (session (etaf-org-env-session env))
                 (cols (split-string (or (etaf-org-attr env :columns) "TODO,NEXT,WAIT,DONE") "[, \t]+" t))
                 (title (or (etaf-org-attr env :title) "任务看板")))
            (or (etaf-org-widgets--asset-error-view env data "正在构建任务看板…")
                (etaf-org-widgets--render-kanban-columns
                 env session (plist-get data :rows) cols title)))))

(etaf-org--define-shipped 'clock-summary
  :name "clock-summary"
  :summary "Org LOGBOOK 书刊无框工时统计与占比条形图"
  :attrs '((scope :type enum :one-of (file subtree) :default file :doc "统计范围")
           (group-by :type enum :one-of (section tag) :default section :doc "分组维度")
           (title :type string :default "工时统计" :doc "标题"))
  :view (lambda (env)
          (let* ((data (plist-get (etaf-org-env-block env) :asset-data))
                 (title (or (etaf-org-attr env :title) "工时统计"))
                 (total (or (plist-get data :total-minutes) 0))
                 (items (plist-get data :items))
                 (accent (etaf-org-accent env 'primary))
                 (muted (etaf-org--muted env))
                 (faint (or (etaf-org--env-color env :faint) muted))
                 (avail (etaf-org-available-width env)))
            (etaf-node
             'column (list :width 'stretch :item-gap '(lh 0))
             (append
              (list
               (etaf-node 'flex (list :width 'stretch :align-items 'center :padding-bottom '(lh 1))
                          (list (etaf-node 'text (list :font-weight 'bold) (list title))
                                (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                                (etaf-node 'text (list :color accent :font-weight 'bold)
                                           (list (format "总计 %d:%02d" (/ total 60) (% total 60)))))))
              (if (null items)
                  (list (etaf-node 'text (list :color muted) '("（暂无 CLOCK 工时记录）")))
                (let* ((mx (max 1 (apply #'max 1 (mapcar #'cdr items))))
                       (lw (min 22 (max 8 (apply #'max 8 (mapcar (lambda (p) (string-width (car p))) items)))))
                       (bar-cap (max 10 (min 30 (- avail lw 16)))))
                  (mapcar (lambda (pair)
                            (let* ((mins (cdr pair))
                                   (filled (max 1 (min bar-cap (round (* bar-cap (/ (float mins) mx))))))
                                   (empty (max 0 (- bar-cap filled)))
                                   (pct (if (> total 0) (round (* 100.0 (/ (float mins) total))) 0)))
                              (etaf-node
                               'flex (list :width 'stretch :column-gap '(ch 1) :align-items 'center)
                               (list
                                (etaf-node 'box (list :width (list 'ch lw) :flex-shrink 0 :text-align 'right)
                                           (list (etaf-node 'text (list :color muted)
                                                            (list (truncate-string-to-width (car pair) lw nil nil "…")))))
                                (etaf-node 'flex (list :column-gap '(ch 0))
                                           (delq nil
                                                 (list
                                                  (etaf-node 'text (list :color accent)
                                                             (list (make-string filled ?━)))
                                                  (when (> empty 0)
                                                    (etaf-node 'text (list :color faint)
                                                               (list (make-string empty ?─)))))))
                                (etaf-node 'text (list :font-weight 'bold)
                                           (list (format "%d:%02d (%d%%)" (/ mins 60) (% mins 60) pct)))))))
                          items))))))))

(defun etaf-org-widgets--transclude-sections (sections leg)
  "Render nested transcluded SECTIONS in LEG as compact heading + body views."
  (let ((out nil))
    (dolist (sec sections)
      (let* ((title (etaf-org-section-title-plain sec))
             (lvl (max 1 (etaf-org-section-level sec)))
             (body (etaf-org--block-views (etaf-org-section-body sec) leg))
             (kids (etaf-org-widgets--transclude-sections
                    (etaf-org-section-children sec) leg)))
        (push (etaf-node
               'column (list :width 'stretch :item-gap '(lh 1))
               (append
                (list (etaf-node 'text
                                 (list :color (etaf-org--env-color leg :heading)
                                       :font-weight 'bold)
                                 (list (concat (make-string (min 4 lvl) ?·) " " title))))
                body kids))
              out)))
    (nreverse out)))

(etaf-org--define-shipped 'transclude
  :name "transclude"
  :summary "L1 只读活嵌入另一篇 Org 文档的指定章节"
  :attrs '((target :type string :required t :doc "目标如 file:arch.org::#invariants")
           (only-contents :type boolean :default nil :doc "仅嵌入正文，不重复标题")
           (minlevel :type number :integer t :min 1 :max 6 :doc "最低层级")
           (lines :type string :doc "行号区间如 1-10")
           (title :type string :doc "覆盖标题"))
  :view (lambda (env)
          (let ((data (plist-get (etaf-org-env-block env) :asset-data))
                (session (etaf-org-env-session env)))
            (or (etaf-org-widgets--asset-error-view env data "正在嵌入源节…")
                (let* ((only-contents (etaf-org-attr env :only-contents))
                       (title (or (etaf-org-attr env :title) (plist-get data :title)))
                       (target (plist-get data :target))
                       (blocks (plist-get data :blocks))
                       (sections (plist-get data :sections))
                       (leg (etaf-org-env-legacy-env env))
                       (body-views (append (etaf-org--block-views blocks leg)
                                           (etaf-org-widgets--transclude-sections sections leg)))
                       (imp (etaf-org-accent env 'important)))
                  (etaf-node 'column
                             (list :width 'stretch :item-gap '(lh 1)
                                   :background-color (etaf-org--env-color env :quote-bg)
                                   :border-left (list '(px 3) 'solid imp)
                                   :padding '((lh 1) (ch 2)))
                             (delq nil
                                   (append
                                    (unless only-contents
                                      (list
                                       (etaf-node 'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2))
                                                  (list (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :min-width '(ch 12)
                                                                              :wrap-mode 'word)
                                                                   (list (etaf-node 'text (list :color imp :font-weight 'bold)
                                                                                    (list (format "⇄ %s" (or title target))))))
                                                        (etaf-node 'box (list :flex-shrink 0)
                                                                   (list (etaf-org--leaf-button
                                                                          env "跳转源节 ↗"
                                                                          (lambda () (when session (etaf-org--open-target session target)))
                                                                          :role 'link :color (etaf-org--muted env) :help target)))))))
                                    body-views))))))))

(etaf-org--define-shipped 'backlinks
  :name "backlinks"
  :summary "L1 异步工作区反向链接面板（书刊无框清单）"
  :attrs '((scope :type enum :one-of (workspace) :default workspace :doc "扫描范围")
           (limit :type number :integer t :default 20 :min 1 :max 100 :doc "最大条数")
           (title :type string :default "反向链接" :doc "标题"))
  :view (lambda (env)
          (let ((data (plist-get (etaf-org-env-block env) :asset-data))
                (title (or (etaf-org-attr env :title) "反向链接"))
                (muted (etaf-org--muted env)))
            (or (etaf-org-widgets--asset-error-view env data "正在扫描反向链接…")
                (let ((links (plist-get data :links)))
                  (etaf-node
                   'column (list :width 'stretch :item-gap '(lh 0))
                   (append
                    (list
                     (etaf-node 'flex (list :width 'stretch :align-items 'center :padding-bottom '(lh 1))
                                (list (etaf-node 'text (list :font-weight 'bold) (list title))
                                      (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                                      (etaf-node 'text (list :color muted)
                                                 (list (format "%d 处引用" (length links)))))))
                    (if (null links)
                        (list (etaf-node 'text (list :color muted) '("（工作区内未发现反向链接）")))
                      (cl-loop for hit in links for idx from 0
                               collect
                               (let ((file (plist-get hit :file))
                                     (line (plist-get hit :line)))
                                 (etaf-node
                                  'column (list :width 'stretch :item-gap '(lh 0)
                                                :border-top (when (= idx 0) (etaf-org--hairline env))
                                                :border-bottom (etaf-org--hairline env)
                                                :padding '((lh 0) (ch 0)))
                                  (list
                                   (etaf-org--leaf-button
                                    env (format "%s:%d ↗" (plist-get hit :rel) line)
                                    (lambda ()
                                      (find-file-other-window file)
                                      (goto-char (point-min))
                                      (forward-line (1- line)))
                                    :role 'link :color (etaf-org--env-color env :link) :bold t)
                                   (etaf-node 'box '(:width stretch :wrap-mode word :padding-left (ch 2))
                                              (list (etaf-node 'text (list :color muted)
                                                               (list (or (plist-get hit :context) "")))))))))))))))))

(provide 'etaf-org-widgets)
;;; etaf-org-widgets.el ends here
