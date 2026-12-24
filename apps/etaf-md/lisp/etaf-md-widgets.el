;;; etaf-md-widgets.el --- Focused editorial & living-doc widgets for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the 13 editorial and Emacs living-document widgets for `etaf-md'
;; (`progress', `keymap', `breadcrumb', `diff', `pros-cons', `demo', `include',
;; `code-ref', `symbol', `project-tree', `git-log', `git-diff', `run').
;; All views delegate directly to `etaf-doc-widgets-viz' and
;; `etaf-doc-widgets-live'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-doc)
(require 'etaf-md-node)
(require 'etaf-md-env)
(require 'etaf-md-assets)

(defun etaf-md--widget-asset (env)
  "Return the pre-attached `:asset-data' plist on ENV's container node, or nil."
  (let* ((node (etaf-md-env-node env))
         (block (and node (etaf-md-node-block node))))
    (and (listp block) (plist-get block :asset-data))))

(defun etaf-md--widget-list-items (env)
  "Return plain text strings of all top-level list items inside ENV."
  (let ((items nil))
    (dolist (child (etaf-md-children env))
      (when (eq (etaf-md-node-type child) 'list)
        (dolist (li (etaf-md-children env child))
          (when (eq (etaf-md-node-type li) 'list-item)
            (push (or (etaf-md-attr env :text li) "") items)))))
    (nreverse items)))

(defun etaf-md--widget-first-code (env &optional node)
  "Return the first `code-block' plist inside NODE (or ENV), or nil."
  (let* ((kids (etaf-md-children env node))
         (code (seq-find (lambda (c) (eq (etaf-md-node-type c) 'code-block)) kids)))
    (and code (etaf-md-node-block code))))

;;; ---------------------------------------------------------------------------
;;; 1. Lightweight editorial structure: progress, keymap, breadcrumb
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'progress
  :name "progress"
  :summary "简洁进度条（单条或列表多条，无重外框）"
  :attrs '((title  :type string :doc "进度组标题")
           (value  :type number :doc "单条当前值")
           (max    :type number :default 100 :doc "单条最大值，默认 100")
           (label  :type string :doc "单条标签")
           (accent :type accent :default primary :doc "进度条主色"))
  :view
  (lambda (env)
    (let* ((title (etaf-md-attr env :title))
           (single-val (etaf-md-attr env :value))
           (single-max (max 1 (or (etaf-md-attr env :max) 100)))
           (single-label (or (etaf-md-attr env :label) title "进度"))
           (rows (if (numberp single-val)
                     (let ((pct (min 100 (max 0 (round (* 100.0 (/ (float single-val) single-max)))))))
                       (list (list single-label single-val single-max pct (format "%d%%" pct))))
                   (delq nil (mapcar #'etaf-doc-widget-progress-parse-row
                                     (etaf-md--widget-list-items env))))))
      (etaf-doc-widget-progress-view
       (etaf-md--doc-ctx env) rows
       (list :title (when (and title (null single-val)) title)
             :accent (etaf-md-accent env (or (etaf-md-attr env :accent) 'primary)))))))

(etaf-md--define-shipped 'keymap
  :name "keymap"
  :summary "书刊定宽快捷键速查表（斜杠不画键帽，无外框）"
  :attrs '((title   :type string :doc "快捷键组标题")
           (columns :type number :default 2 :min 1 :max 3 :integer t :doc "列数，默认 2"))
  :accepts '((list :attrs nil))
  :view
  (lambda (env)
    (let ((pairs (delq nil
                       (mapcar (lambda (line)
                                 (let ((s (string-trim line)))
                                   (if (string-match "\\`\\(.+?\\)[ \t]*[:：][ \t]*\\(.+\\)\\'" s)
                                       (let ((k (match-string 1 s)) (v (match-string 2 s)))
                                         (cons (string-trim k) (string-trim v)))
                                     (unless (string-empty-p s) (cons s "")))))
                               (etaf-md--widget-list-items env)))))
      (etaf-doc-widget-keymap-view (etaf-md--doc-ctx env) pairs))))

(defun etaf-md--breadcrumb-parse (line)
  "Parse breadcrumb item LINE -> `(LABEL . URL-OR-NIL)'."
  (let ((s (string-trim (or line ""))))
    (cond
     ((string-match "\\`\\[\\([^]]+\\)\\](\\([^)]+\\))\\'" s)
      (let ((k (match-string 1 s)) (v (match-string 2 s)))
        (cons (string-trim k) (string-trim v))))
     ((string-match "\\`\\(.+?\\)[ \t]*|[ \t]*\\(.+\\)\\'" s)
      (let ((k (match-string 1 s)) (v (match-string 2 s)))
        (cons (string-trim k) (string-trim v))))
     ((not (string-empty-p s)) (cons s nil)))))

(etaf-md--define-shipped 'breadcrumb
  :name "breadcrumb"
  :summary "行内文档层级面包屑（无外框）"
  :attrs '((items     :type string :doc "用 > 分隔的层级路径，支持 [标签](链接)")
           (separator :type string :default "›" :doc "分隔符，默认 ›"))
  :view
  (lambda (env)
    (let* ((items-str (etaf-md-attr env :items))
           (items (or (when (and (stringp items-str) (not (string-blank-p items-str)))
                        (delq nil (mapcar #'etaf-md--breadcrumb-parse
                                          (split-string items-str "[>›]" t "[ \t]+"))))
                      (delq nil (mapcar #'etaf-md--breadcrumb-parse
                                        (etaf-md--widget-list-items env))))))
      (etaf-doc-widget-breadcrumb-view (etaf-md--doc-ctx env) items))))

;;; ---------------------------------------------------------------------------
;;; 2. Comparison & live examples: diff, pros-cons, demo
;;; ---------------------------------------------------------------------------

(defun etaf-md--diff-extract-lines (env child)
  "Extract raw text lines from diff slot CHILD in ENV."
  (let ((code (etaf-md--widget-first-code env child)))
    (if code
        (split-string (string-trim-right (or (plist-get code :text) "") "\n") "\n")
      (let* ((block (etaf-md-node-block child))
             (kids (and (listp block) (plist-get block :children))))
        (split-string
         (string-trim-right
          (mapconcat (lambda (b) (or (plist-get b :text) "")) kids "\n") "\n")
         "\n")))))

(etaf-md--define-shipped 'diff
  :name "diff"
  :summary "配对对齐的代码 Diff（宽窗并排、窄窗自动统一）"
  :attrs '((title :type string :doc "标题")
           (mode  :type enum :one-of (side unified) :default side :doc "默认视图模式"))
  :accepts '((before :attrs ((title :type string :doc "旧版本标题")))
             (after  :attrs ((title :type string :doc "新版本标题"))))
  :child-syntax 'markers
  :view
  (lambda (env)
    (let* ((kids (etaf-md-children env))
           (old-node (seq-find (lambda (c) (eq (etaf-md-node-type c) 'before)) kids))
           (new-node (seq-find (lambda (c) (eq (etaf-md-node-type c) 'after)) kids)))
      (if (not (and old-node new-node))
          (etaf-doc-widget-notice (etaf-md-env-palette env)
                                  "diff 需要 @before 与 @after 两个子块" 'danger)
        (etaf-doc-widget-diff-view
         (etaf-md--doc-ctx env)
         (list :title (etaf-md-attr env :title)
               :old-title (or (etaf-md-attr env :title old-node) "旧实现")
               :new-title (or (etaf-md-attr env :title new-node) "新实现")
               :old-lines (etaf-md--diff-extract-lines env old-node)
               :new-lines (etaf-md--diff-extract-lines env new-node)))))))

(etaf-md--define-shipped 'pros-cons
  :name "pros-cons"
  :summary "无外框等高优劣权衡对比（窄窗自动堆叠）"
  :attrs '((title :type string :doc "可选整体标题"))
  :accepts '((pro :attrs ((title :type string :doc "优势栏标题")))
             (con :attrs ((title :type string :doc "局限栏标题"))))
  :child-syntax 'markers
  :view
  (lambda (env)
    (let* ((kids (etaf-md-children env))
           (pros (seq-find (lambda (c) (eq (etaf-md-node-type c) 'pro)) kids))
           (cons-n (seq-find (lambda (c) (eq (etaf-md-node-type c) 'con)) kids)))
      (etaf-doc-widget-pros-cons-view
       (etaf-md--doc-ctx env)
       (list :title (etaf-md-attr env :title)
             :has-pro t :has-con t
             :pro-title (or (and pros (etaf-md-attr env :title pros)) "优势")
             :con-title (or (and cons-n (etaf-md-attr env :title cons-n)) "局限")
             :pro-body-fn (lambda (w) (when pros (etaf-md--child-view (etaf-md--env-with-width env w) pros)))
             :con-body-fn (lambda (w) (when cons-n (etaf-md--child-view (etaf-md--env-with-width env w) cons-n))))))))

(etaf-md--define-shipped 'demo
  :name "demo"
  :summary "清爽效果预览画布 + 底部轻条按需展开源码"
  :attrs '((title :type string :default "效果预览" :doc "底栏说明")
           (open  :type boolean :default nil :doc "默认展开源码"))
  :view
  (lambda (env)
    (let* ((src (or (etaf-md-node-source (etaf-md-env-node env)) ""))
           (raw (string-trim (replace-regexp-in-string
                              "\\`[ \t]*:::[^\n]*\n\\|\n[ \t]*:::[ \t]*\\'" "" src))))
      (etaf-doc-widget-demo-view
       (etaf-md--doc-ctx env)
       (list :title (etaf-md-attr env :title)
             :raw-source raw :lang "markdown"
             :toggle-help "展开或收起原始 Markdown"
             :copy-help "复制原始 Markdown")))))

;;; ---------------------------------------------------------------------------
;;; 3. Emacs living-doc widgets: include, code-ref, symbol,
;;;    project-tree, git-log, git-diff, run
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'include
  :name "include"
  :summary "直接嵌入工作区真实源码片段（单层代码块，可跳源码）"
  :attrs '((src     :type string :required t :doc "工作区内相对路径")
           (lines   :type string :doc "行号范围，如 10-30")
           (region  :type string :doc "#region 名称")
           (section :type string :doc "Markdown 标题节名")
           (lang    :type string :doc "覆盖高亮语言")
           (title   :type string :doc "自定义标题"))
  :view (lambda (env)
          (etaf-doc-widget-include-view
           (etaf-md--doc-ctx env) (etaf-md--widget-asset env))))

(etaf-md--define-shipped 'code-ref
  :name "code-ref"
  :summary "按符号名自动抓取完整顶层定义并保持与源码同步"
  :attrs '((src     :type string :required t :doc "工作区内源码路径")
           (symbol  :type string :doc "函数/宏/变量/类定义名")
           (lines   :type string :doc "回退行号范围")
           (context :type number :default 0 :integer t :min 0 :doc "上下附加行数")
           (lang    :type string :doc "覆盖语言")
           (title   :type string :doc "自定义标题"))
  :view (lambda (env)
          (etaf-doc-widget-code-ref-view
           (etaf-md--doc-ctx env) (etaf-md--widget-asset env))))

(etaf-md--define-shipped 'symbol
  :name "symbol"
  :summary "Emacs 实时符号词条卡（API 词条风，完整首段文档）"
  :attrs '((name :type string :required t :doc "Emacs 函数/变量/命令名"))
  :view (lambda (env)
          (etaf-doc-widget-symbol-view
           (etaf-md--doc-ctx env) (etaf-md--widget-asset env))))

(etaf-md--define-shipped 'project-tree
  :name "project-tree"
  :summary "实时扫描工作区目录树（点击目录折叠、点击文件直达）"
  :attrs '((path      :type string :default "." :doc "相对路径")
           (depth     :type number :default 3 :min 1 :max 6 :integer t :doc "扫描深度")
           (title     :type string :doc "自定义标题")
           (ignore    :type string :doc "额外忽略目录，逗号分隔")
           (clickable :type boolean :default t :doc "文件是否可点击打开"))
  :view (lambda (env)
          (etaf-doc-widget-project-tree-view
           (etaf-md--doc-ctx env) (etaf-md--widget-asset env))))

(etaf-md--define-shipped 'git-log
  :name "git-log"
  :summary "书刊无框提交历史清单（兼容 Git 与 Jujutsu）"
  :attrs '((limit :type number :default 8 :min 1 :max 50 :integer t :doc "最多显示条数")
           (path  :type string :doc "限定子路径")
           (title :type string :doc "可选标题"))
  :view (lambda (env)
          (etaf-doc-widget-git-log-view
           (etaf-md--doc-ctx env) (etaf-md--widget-asset env))))

(etaf-md--define-shipped 'git-diff
  :name "git-diff"
  :summary "实时展示当前工作区或提交范围的 git diff"
  :attrs '((range :type string :doc "git diff 范围，如 HEAD~1..HEAD")
           (path  :type string :doc "限定子路径")
           (title :type string :doc "标题"))
  :view (lambda (env)
          (etaf-doc-widget-git-diff-view
           (etaf-md--doc-ctx env) (etaf-md--widget-asset env))))

(etaf-md--define-shipped 'run
  :name "run"
  :summary "可执行 Runbook 命令行块（仅显式触发，带安全门禁与沉底输出区）"
  :attrs '((title :type string :default "运行命令" :doc "标题")
           (cwd   :type string :doc "工作区内执行目录"))
  :view
  (lambda (env)
    (let ((code (etaf-md--widget-first-code env)))
      (etaf-doc-widget-run-view
       (etaf-md--doc-ctx env)
       (list :cmd (and code (plist-get code :text))
             :lang (or (and code (plist-get code :lang)) "sh")
             :result (etaf-md-block-state env :run-result nil))))))

(provide 'etaf-md-widgets)
;;; etaf-md-widgets.el ends here
