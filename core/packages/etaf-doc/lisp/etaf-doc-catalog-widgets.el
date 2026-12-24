;;; etaf-doc-catalog-widgets.el --- Standard shared visualization & living-doc widgets -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the 14 shared visualization, editorial, comparison and Emacs
;; living-document widget schemas (`chart', `progress', `keymap', `breadcrumb',
;; `diff', `pros-cons', `demo', `include', `code-ref', `symbol',
;; `project-tree', `git-log', `git-diff', `run') into an `etaf-doc-registry'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-ctx)
(require 'etaf-doc-registry)
(require 'etaf-doc-widgets)
(require 'etaf-doc-widgets-viz)
(require 'etaf-doc-widgets-live)
(require 'etaf-doc-catalog-base)

;;; ---------------------------------------------------------------------------
;;; Widget extraction & view helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-catalog--breadcrumb-item (part)
  "Parse single breadcrumb token PART (Markdown or Org link) into plist/cons."
  (let ((s (string-trim (or part ""))))
    (cond
     ((string-match "\\`\\[\\[\\([^]]+\\)\\]\\[\\([^]]+\\)\\]\\]\\'" s)
      (let ((href (match-string 1 s))
            (lbl (match-string 2 s)))
        (list :label (string-trim lbl) :href (string-trim href))))
     ((string-match "\\`\\[\\([^]]+\\)\\](\\([^)]+\\))\\'" s)
      (let ((lbl (match-string 1 s))
            (href (match-string 2 s)))
        (cons (string-trim lbl) (string-trim href))))
     ((string-match "\\`\\(.+?\\)[ \t]*|[ \t]*\\(.+\\)\\'" s)
      (let ((lbl (match-string 1 s))
            (href (match-string 2 s)))
        (cons (string-trim lbl) (string-trim href))))
     ((not (string-empty-p s)) (cons s nil)))))

(defun etaf-doc-catalog--first-code (hooks ctx &optional node)
  "Return `(TEXT . LANG)' from first code child inside NODE (or CTX)."
  (let* ((kids (etaf-doc-ctx-children ctx node))
         (hit (seq-find (lambda (c)
                          (memq (etaf-doc-catalog--child-type c)
                                '(code-block src-block src)))
                        kids)))
    (if hit
        (cons (or (plist-get hit :text)
                  (etaf-doc-catalog--node-text hooks hit))
              (or (plist-get hit :lang)
                  (etaf-doc-ctx-attr ctx :language hit)))
      (let ((txt (string-trim-right
                  (etaf-doc-catalog--node-text
                   hooks (or node (etaf-doc-ctx-node ctx)))
                  "\n")))
        (cons txt nil)))))

(defun etaf-doc-catalog--asset-data (hooks raw-env ctx kind)
  "Read pre-attached L1 `:asset-data' for KIND via HOOKS or node plist."
  (let ((fn (or (plist-get hooks :asset-data)
                (plist-get hooks :asset-data-fn))))
    (cond
     ((functionp fn)
      (if (= (car (func-arity fn)) 1)
          (funcall fn raw-env)
        (funcall fn raw-env ctx kind)))
     (t
      (let ((node (etaf-doc-ctx-node ctx)))
        (and (consp node) (keywordp (car node))
             (or (plist-get node :asset-data)
                 (let ((blk (plist-get node :block)))
                   (and (consp blk) (plist-get blk :asset-data))))))))))

(defun etaf-doc-catalog--view-chart (registry hooks org-p env)
  "Render `chart' widget View for ENV."
  (pcase-let ((`(,ctx . ,raw)
               (etaf-doc-catalog--ensure-ctx registry hooks env)))
    (let* ((kind (or (etaf-doc-ctx-attr ctx :type) (if org-p 'bar 'line)))
           (sfn (plist-get hooks :chart-series-fn))
           (series
            (if (functionp sfn)
                (funcall sfn raw ctx kind)
              (let ((vals (etaf-doc-ctx-attr ctx :values))
                    (lbls (etaf-doc-ctx-attr ctx :labels)))
                (if (memq kind '(bar stacked))
                    (etaf-doc-widget-chart-parse-series vals lbls)
                  (mapcar (lambda (v) (cons "" v))
                          (etaf-doc-widget-chart-parse-values vals)))))))
      (when (and (not org-p)
                 (or (null series)
                     (and (eq kind 'line) (< (length series) 2))))
        (signal (etaf-doc-registry-error-symbol registry)
                (list (if (eq kind 'line)
                          "chart: values needs at least two numbers"
                        (format "chart(%s): values needs numbers" kind)))))
      (etaf-doc-widget-chart-view
       ctx kind series
       (list :line-style (unless org-p 'braille) :shaded-heatmap org-p)))))

(defun etaf-doc-catalog--view-progress (registry hooks env)
  "Render `progress' widget View for ENV."
  (pcase-let ((`(,ctx . ,raw)
               (etaf-doc-catalog--ensure-ctx registry hooks env)))
    (let* ((title (etaf-doc-ctx-attr ctx :title))
           (val (etaf-doc-ctx-attr ctx :value))
           (mx (max 1 (or (etaf-doc-ctx-attr ctx :max) 100)))
           (lbl (or (etaf-doc-ctx-attr ctx :label) title "进度"))
           (items (etaf-doc-catalog--list-items hooks raw ctx))
           (rows
            (cond
             ((numberp val)
              (let ((pct (min 100 (max 0 (round (* 100.0 (/ (float val) mx)))))))
                (list (list lbl val mx pct (format "%d%%" pct)))))
             (items
              (delq nil (mapcar #'etaf-doc-widget-progress-parse-row items)))))
           (acc (or (etaf-doc-ctx-attr ctx :accent)
                    (etaf-doc-ctx-attr ctx :variant)
                    'primary)))
      (etaf-doc-widget-progress-view
       ctx rows
       (list :title (when (and title (not (numberp val))) title)
             :accent (etaf-doc-ctx-accent ctx acc))))))

(defun etaf-doc-catalog--diff-slot-pair (hooks raw ctx slot)
  "Extract `(LINES . LANG)' from `diff' SLOT node."
  (let ((dfn (plist-get hooks :diff-lines-fn)))
    (if (functionp dfn)
        (funcall dfn raw ctx slot)
      (let ((code (etaf-doc-catalog--first-code hooks ctx slot)))
        (cons (split-string (or (car code) "") "\n") (cdr code))))))

(defun etaf-doc-catalog--view-diff (registry hooks org-p env)
  "Render `diff' widget View for ENV."
  (pcase-let ((`(,ctx . ,raw)
               (etaf-doc-catalog--ensure-ctx registry hooks env)))
    (let* ((kids (etaf-doc-ctx-children ctx))
           (old-n (seq-find
                   (lambda (c) (eq (etaf-doc-catalog--child-type c) 'before))
                   kids))
           (new-n (seq-find
                   (lambda (c) (eq (etaf-doc-catalog--child-type c) 'after))
                   kids)))
      (if (not (and old-n new-n))
          (etaf-doc-widget-notice
           (etaf-doc-ctx-palette ctx)
           (if org-p
               "diff 需要 #+before: 与 #+after: 两个子块"
             "diff 需要 @before 与 @after 两个子块")
           'danger)
        (let ((old-p (etaf-doc-catalog--diff-slot-pair hooks raw ctx old-n))
              (new-p (etaf-doc-catalog--diff-slot-pair hooks raw ctx new-n)))
          (etaf-doc-widget-diff-view
           ctx (list :title (etaf-doc-ctx-attr ctx :title)
                     :old-title (or (etaf-doc-ctx-attr ctx :title old-n) "旧实现")
                     :new-title (or (etaf-doc-ctx-attr ctx :title new-n) "新实现")
                     :old-lines (car old-p)
                     :new-lines (car new-p)
                     :old-lang (cdr old-p)
                     :new-lang (or (cdr new-p) (cdr old-p)))))))))

(defun etaf-doc-catalog--view-pros-cons (registry hooks org-p env)
  "Render `pros-cons' widget View for ENV."
  (let* ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env)))
         (kids (etaf-doc-ctx-children ctx))
         (pro (seq-find
               (lambda (c) (eq (etaf-doc-catalog--child-type c) 'pro)) kids))
         (con (seq-find
               (lambda (c) (eq (etaf-doc-catalog--child-type c) 'con)) kids)))
    (etaf-doc-widget-pros-cons-view
     ctx
     (list :title (etaf-doc-ctx-attr ctx :title)
           :has-pro (or (not org-p) (and pro t))
           :has-con (or (not org-p) (and con t))
           :pro-title (or (and pro (etaf-doc-ctx-attr ctx :title pro)) "优势")
           :con-title (or (and con (etaf-doc-ctx-attr ctx :title con)) "局限")
           :pro-body-fn
           (lambda (w)
             (when pro (etaf-doc-ctx-child-view (etaf-doc-ctx-narrow ctx w) pro)))
           :con-body-fn
           (lambda (w)
             (when con (etaf-doc-ctx-child-view (etaf-doc-ctx-narrow ctx w) con)))))))

;;; ---------------------------------------------------------------------------
;;; Registration installers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-catalog--install-viz (registry hooks dialect)
  "Register `chart', `progress', `keymap' and `breadcrumb' into REGISTRY."
  (let ((org-p (eq dialect 'org)))
    (etaf-doc-registry-define registry 'chart :shipped t :name "chart"
      :summary "纯文本图表（line / bar / stacked / heatmap）"
      :attrs `((values :type string ,@(unless org-p '(:required t))
                       :doc "逗号或空格分隔数值或 标签:数值")
               (type :type enum :one-of (line bar stacked heatmap)
                     :default ,(if org-p 'bar 'line) :doc "图表类型")
               (labels :type string :doc "逗号分隔标签")
               (from :type string :doc "绑定具名表格数据源")
               (label-col :type number :integer t :default 1 :min 1
                          :doc "表格标签列")
               (value-col :type number :integer t :default 2 :min 1
                          :doc "表格数值列")
               (unit :type string :doc "数值单位")
               (accent :type accent :default primary :doc "强调色")
               (width :type number :default 40 :integer t :min 1 :doc "宽度")
               (height :type number :default 6 :integer t :min 1 :doc "高度")
               (label :type string :doc "图表标题"))
      :view (lambda (env)
              (etaf-doc-catalog--view-chart registry hooks org-p env)))

    (etaf-doc-registry-define registry 'progress :shipped t :name "progress"
      :summary "简洁无外框进度条"
      :attrs '((title :type string :doc "进度组标题")
               (value :type number :doc "单条当前值")
               (max :type number :default 100 :doc "单条最大值")
               (label :type string :doc "单条标签")
               (accent :type accent :default primary :doc "进度条主色")
               (variant :type accent :doc "强调色别名"))
      :view (lambda (env)
              (etaf-doc-catalog--view-progress registry hooks env)))

    (etaf-doc-registry-define registry 'keymap :shipped t :name "keymap"
      :summary "书刊无框定宽快捷键速查表"
      :attrs '((title :type string :doc "快捷键组标题")
               (columns :type number :default 2 :min 1 :max 3 :integer t
                        :doc "栏数"))
      :accepts '((list :attrs nil))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let ((pairs
                       (delq nil
                             (mapcar
                              (lambda (line)
                                (let ((s (string-trim line)))
                                  (unless (string-empty-p s)
                                    (etaf-doc-catalog--split-colon s))))
                              (etaf-doc-catalog--list-items hooks raw ctx)))))
                  (etaf-doc-widget-keymap-view ctx pairs)))))

    (etaf-doc-registry-define registry 'breadcrumb :shipped t :name "breadcrumb"
      :summary "行内文档层级面包屑"
      :attrs `((items :type string ,@(when org-p '(:required t))
                      :doc "以 > 分隔的层级路径")
               (separator :type string :default "›" :doc "分隔符"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let* ((str (etaf-doc-ctx-attr ctx :items))
                       (tokens (if (and (stringp str) (not (string-blank-p str)))
                                   (split-string str "[ \t]*[>›][ \t]*" t)
                                 (etaf-doc-catalog--list-items hooks raw ctx)))
                       (items (delq nil
                                    (mapcar #'etaf-doc-catalog--breadcrumb-item
                                            tokens))))
                  (etaf-doc-widget-breadcrumb-view
                   ctx items
                   (list :separator
                         (or (etaf-doc-ctx-attr ctx :separator) "›")))))))))

(defun etaf-doc-catalog--install-comparison (registry hooks dialect)
  "Register `diff', `pros-cons' and `demo' into REGISTRY."
  (let ((org-p (eq dialect 'org)))
    (etaf-doc-registry-define registry 'diff :shipped t :name "diff"
      :summary "LCS 配对对齐代码 Diff"
      :attrs '((title :type string :doc "对比标题")
               (mode :type enum :one-of (side unified) :default side
                     :doc "默认视图模式"))
      :accepts '((before :attrs ((title :type string :doc "旧版本标题")))
                 (after :attrs ((title :type string :doc "新版本标题"))))
      :child-syntax 'markers
      :view (lambda (env)
              (etaf-doc-catalog--view-diff registry hooks org-p env)))

    (etaf-doc-registry-define registry 'pros-cons :shipped t :name "pros-cons"
      :summary "无外框等高优劣权衡对比"
      :attrs '((title :type string :doc "整体标题"))
      :accepts '((pro :attrs ((title :type string :doc "优势栏标题")))
                 (con :attrs ((title :type string :doc "局限栏标题"))))
      :child-syntax 'markers
      :view (lambda (env)
              (etaf-doc-catalog--view-pros-cons registry hooks org-p env)))

    (etaf-doc-registry-define registry 'demo :shipped t :name "demo"
      :summary "效果预览画布 + 底部折叠源码栏"
      :attrs '((title :type string :default "效果预览" :doc "底栏说明")
               (open :type boolean :default nil :doc "默认展开源码"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let* ((sfn (plist-get hooks :demo-source-fn))
                       (pair (if (functionp sfn)
                                 (funcall sfn raw ctx)
                               (let ((node (etaf-doc-ctx-node ctx)))
                                 (cons (or (and (consp node)
                                                (or (plist-get node :raw-content)
                                                    (plist-get node :source)))
                                           "")
                                       (if org-p "org" "markdown"))))))
                  (etaf-doc-widget-demo-view
                   ctx (list :title (etaf-doc-ctx-attr ctx :title)
                             :raw-source (car pair)
                             :lang (cdr pair)))))))))

(defun etaf-doc-catalog--install-living-widgets (registry hooks)
  "Register the 7 Emacs living-document schemas into REGISTRY."
  (etaf-doc-registry-define registry 'include :shipped t :name "include"
    :summary "沙箱内嵌工作区真实源码片段"
    :attrs '((src :type string :required t :doc "工作区内相对路径")
             (lines :type string :doc "行号范围")
             (region :type string :doc "#region 名称")
             (section :type string :doc "标题节名")
             (lang :type string :doc "覆盖高亮语言")
             (title :type string :doc "自定义标题"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-widget-include-view
               ctx (etaf-doc-catalog--asset-data hooks raw ctx 'include)))))

  (etaf-doc-registry-define registry 'code-ref :shipped t :name "code-ref"
    :summary "按符号名或行号实时抽取工作区源码"
    :attrs '((src :type string :required t :doc "工作区内源码路径")
             (symbol :type string :doc "符号定义名")
             (lines :type string :doc "回退行号范围")
             (context :type number :default 0 :integer t :min 0
                      :doc "上下文行数")
             (lang :type string :doc "高亮语言")
             (title :type string :doc "标题"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-widget-code-ref-view
               ctx (etaf-doc-catalog--asset-data hooks raw ctx 'code-ref)))))

  (etaf-doc-registry-define registry 'symbol :shipped t :name "symbol"
    :summary "Emacs 实时符号词条卡"
    :attrs '((name :type string :required t :doc "Emacs 符号名"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-widget-symbol-view
               ctx (etaf-doc-catalog--asset-data hooks raw ctx 'symbol)))))

  (etaf-doc-registry-define registry 'project-tree :shipped t :name "project-tree"
    :summary "工作区实时目录树"
    :attrs '((path :type string :default "." :doc "相对路径")
             (depth :type number :default 3 :min 1 :max 6 :integer t
                    :doc "扫描深度")
             (title :type string :doc "标题")
             (ignore :type string :doc "额外忽略目录")
             (clickable :type boolean :default t :doc "文件是否可点击打开"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-widget-project-tree-view
               ctx (etaf-doc-catalog--asset-data hooks raw ctx 'project-tree)))))

  (etaf-doc-registry-define registry 'git-log :shipped t :name "git-log"
    :summary "书刊无框提交历史清单（兼容 Git 与 Jujutsu）"
    :attrs '((limit :type number :default 8 :min 1 :max 50 :integer t
                    :doc "条数上限")
             (path :type string :doc "限定子路径")
             (title :type string :doc "标题"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-widget-git-log-view
               ctx (etaf-doc-catalog--asset-data hooks raw ctx 'git-log)))))

  (etaf-doc-registry-define registry 'git-diff :shipped t :name "git-diff"
    :summary "异步 Git/Jujutsu Diff 卡片"
    :attrs '((range :type string :doc "修订范围")
             (rev :type string :doc "修订范围别名")
             (path :type string :doc "限定文件路径")
             (file :type string :doc "限定文件路径别名")
             (title :type string :doc "标题"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-widget-git-diff-view
               ctx (etaf-doc-catalog--asset-data hooks raw ctx 'git-diff)))))

  (etaf-doc-registry-define registry 'run :shipped t :name "run"
    :summary "显式门禁 Runbook 命令运行卡"
    :attrs '((title :type string :default "运行命令" :doc "标题")
             (cwd :type string :doc "工作区内执行目录"))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (let ((spec (if-let* ((fn (plist-get hooks :run-spec-fn)))
                              (funcall fn raw ctx)
                            (let ((code (etaf-doc-catalog--first-code
                                         hooks ctx)))
                              (list :title (etaf-doc-ctx-attr ctx :title)
                                    :cmd (car code)
                                    :lang (or (cdr code) "sh")
                                    :cwd (etaf-doc-ctx-attr ctx :cwd)
                                    :result (etaf-doc-ctx-state
                                             ctx :run-result nil))))))
                (etaf-doc-widget-run-view ctx spec))))))

(defun etaf-doc-catalog--install-widgets (registry hooks dialect)
  "Register all 14 visualization, comparison and living-doc widgets."
  (etaf-doc-catalog--install-viz registry hooks dialect)
  (etaf-doc-catalog--install-comparison registry hooks dialect)
  (etaf-doc-catalog--install-living-widgets registry hooks))

(provide 'etaf-doc-catalog-widgets)
;;; etaf-doc-catalog-widgets.el ends here
