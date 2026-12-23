;;; etaf-org-nodes.el --- Core Org nodes & L0 structure/collection/interactive containers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the built-in Org core node types (`headline', `src', `table',
;; `quote', `callout', `drawer', `planning', `math', `image-card') and
;; delegates all shared L0 layout, collection, interactive and showcase
;; containers onto `etaf-doc-node-*'.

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
(require 'etaf-org-typeset)
(require 'etaf-org-qrcode)

(declare-function etaf-org--block-view "etaf-org-views" (block env))
(declare-function etaf-org--table-view "etaf-org-views" (block env &optional opts))
(declare-function etaf-org--code-block-view "etaf-org-views" (block env &optional label opts))
(declare-function etaf-org--quote-view "etaf-org-views" (block env &optional opts))
(declare-function etaf-org--heading-view "etaf-org-views" (section state env))
(declare-function etaf-org--planning-view "etaf-org-views" (planning env &optional opts))
(declare-function etaf-org--drawer-view "etaf-org-views" (drawer env hidden &optional opts))
(declare-function etaf-org--math-view "etaf-org-views" (block env &optional opts))
(declare-function etaf-org--inline-nodes "etaf-org-views" (inlines env &optional inherited))
(declare-function etaf-org--read "etaf-org-model" (session key))
(declare-function etaf-org--activate-media "etaf-org-model" (session kind path &optional caption loop-p start-position))
(declare-function etaf-org-inline-plain-text "etaf-org-parse" (inlines))
(declare-function etaf-org--parse-inlines "etaf-org-parse" (ctx string))
(declare-function etaf-org--make-ctx "etaf-org-parse" (&rest args))
(declare-function etaf-org--resolve-flavor "etaf-org-parse" (flavor))

;;; ---------------------------------------------------------------------------
;;; Helpers shared by Org containers & widgets
;;; ---------------------------------------------------------------------------

(defun etaf-org-nodes--list-items-of (env)
  "Extract flat list items from ENV's children when body contains a plain list."
  (let ((out nil))
    (dolist (ch (etaf-org-children env))
      (let ((b (if (etaf-org-node-p ch) (etaf-org-node-block ch) ch)))
        (when (and (listp b) (eq (plist-get b :type) 'list))
          (setq out (append out (plist-get b :items))))))
    out))

(defun etaf-org-nodes--item-plain-text (item)
  "Return plain text of first paragraph of list ITEM."
  (let ((first (car (plist-get item :blocks))))
    (cond
     ((plist-get item :term)
      (concat (etaf-org-inline-plain-text (plist-get item :term))
              " : "
              (if (and first (eq (plist-get first :type) 'paragraph))
                  (etaf-org-inline-plain-text (plist-get first :inlines))
                "")))
     ((and first (eq (plist-get first :type) 'paragraph))
      (etaf-org-inline-plain-text (plist-get first :inlines)))
     (t (or (plist-get first :text) "")))))

(defun etaf-org-nodes--sparkline (values-str)
  "Render comma-separated numeric VALUES-STR as a Unicode sparkline string."
  (etaf-doc-node-sparkline values-str))

(defun etaf-org-nodes--block-children (env child-type)
  "Return child blocks of ENV that are special blocks named CHILD-TYPE."
  (let ((want (downcase (symbol-name child-type)))
        (out nil))
    (dolist (ch (etaf-org-children env))
      (cond
       ((and (etaf-org-node-p ch) (eq (etaf-org-node-type ch) child-type))
        (push ch out))
       ((and (listp ch) (eq (plist-get ch :type) 'special-block)
             (equal (downcase (or (plist-get ch :name) "")) want))
        (push (etaf-org-node-create
               :type child-type
               :attrs (plist-get ch :attrs)
               :children (or (plist-get ch :children) (plist-get ch :blocks))
               :source (plist-get ch :source)
               :line (plist-get ch :line-start)
               :block ch)
              out))))
    (nreverse out)))

(defun etaf-org-nodes--resolve-named-table (env table-name)
  "Look up a parsed Org table named TABLE-NAME in ENV's document."
  (when-let* ((session (etaf-org-env-session env))
              (doc (etaf-org--read session :document))
              (named (plist-get doc :named-blocks))
              (block (and (hash-table-p named) (gethash table-name named)))
              ((eq (plist-get block :type) 'table)))
    block))

;;; ---------------------------------------------------------------------------
;;; 1. Built-in Org Core Node Types (styleable via `etaf-org-set-attr')
;;; ---------------------------------------------------------------------------

(etaf-org--define-shipped 'headline
  :summary "Org 标题节，级别由星号个数决定"
  :derived '((level :type number :min 1 :max 8 :integer t :doc "标题层级")
             (number :type string :doc "派生章节号")
             (todo :type string :doc "TODO 关键词")
             (todo-state :type enum :one-of (active done) :doc "待办分类")
             (priority :type string :doc "优先级字母")
             (tags :type string :doc "有效标签")
             (archived :type boolean :doc "是否归档")
             (commented :type boolean :doc "是否注释标题")
             (has-children :type boolean :doc "是否含子标题"))
  :attrs '((color :type color :doc "标题字色")
           (font-weight :type enum :one-of (normal bold) :default bold :doc "字重")
           (prefix :type string :default "" :doc "标题显示前缀（不影响锚点）")
           (numbering :type enum :one-of (none decimal lower-roman upper-alpha)
                      :default none :doc "章节编号格式")
           (rule :type boolean :doc "标题下方分隔线")
           (accent :type accent :default neutral :doc "标题左侧强调色"))
  :view (lambda (env)
          (when-let* ((sec (etaf-org-env-section env))
                      (leg (etaf-org-env-legacy-env env)))
            (etaf-org--heading-view sec 'open leg))))

(etaf-org--define-shipped 'src
  :summary "Org 源码块（#+begin_src）"
  :derived '((language :type string :doc "源码语言")
             (tangled :type boolean :doc "是否声明 :tangle")
             (has-results :type boolean :doc "是否附带 #+RESULTS:"))
  :attrs '((title :type string :doc "代码块标题")
           (line-numbers :type boolean :default nil :doc "显示行号")
           (collapsed-lines :type number :min 1 :integer t :doc "默认折叠行数")
           (highlight :type string :doc "高亮行区间如 1,3-5")
           (word :type string :doc "高亮关键词")
           (indent-guides :type boolean :default nil :doc "缩进参考线")
           (whitespace :type boolean :default nil :doc "显示空白符")
           (background :type surface :default raised :doc "底色面")
           (label-color :type color :default "muted" :doc "语言标签色")
           (copy :type boolean :default t :doc "显示复制按钮"))
  :view (lambda (env)
          (etaf-org--code-block-view
           (etaf-org-env-block env) (etaf-org-env-legacy-env env) nil
           (list :title (etaf-org-attr env :title)
                 :line-numbers (etaf-org-attr env :line-numbers)
                 :collapsed-lines (etaf-org-attr env :collapsed-lines)
                 :highlight (etaf-org-attr env :highlight)
                 :word (etaf-org-attr env :word)
                 :indent-guides (etaf-org-attr env :indent-guides)
                 :whitespace (etaf-org-attr env :whitespace)
                 :background (etaf-org-attr env :background)
                 :label-color (etaf-org-attr env :label-color)
                 :copy (etaf-org-attr env :copy)
                 :env env))))

(etaf-org--define-shipped 'table
  :name "table"
  :summary "Org 表格（支持排序、行列高亮与复制）"
  :derived '((number :type string :doc "派生表格编号")
             (columns :type number :integer t :doc "列数")
             (rows :type number :integer t :doc "行数")
             (has-formula :type boolean :doc "是否附带 #+TBLFM:"))
  :attrs '((title :type string :doc "表格标题")
           (sortable :type boolean :default nil :doc "点击表头排序")
           (copy :type boolean :default nil :doc "显示复制按钮")
           (highlight-rows :type string :doc "高亮行号，空格分隔")
           (highlight-columns :type string :doc "高亮列号，空格分隔")
           (highlight-cells :type string :doc "高亮单元格 行:列")
           (highlight :type accent :default warning :doc "高亮强调色")
           (zebra :type boolean :default nil :doc "启用条纹行")
           (align :type align :doc "整表对齐")
           (header-background :type surface :default table-header :doc "表头面")
           (stripe-background :type surface :default table-stripe :doc "条纹面")
           (numbering :type enum :one-of (none decimal) :default none :doc "表格编号"))
  :view (lambda (env)
          (let* ((block (etaf-org-env-block env))
                 (tbl (if (eq (plist-get block :type) 'table)
                          block
                        (cl-find-if (lambda (b) (eq (plist-get b :type) 'table))
                                    (etaf-org-children env)))))
            (if tbl
                (etaf-org--table-view
                 tbl (etaf-org-env-legacy-env env)
                 (list :title (or (etaf-org-attr env :title) (plist-get tbl :caption))
                       :sortable (etaf-org-attr env :sortable)
                       :copy (etaf-org-attr env :copy)
                       :highlight-rows (etaf-org-attr env :highlight-rows)
                       :highlight-columns (etaf-org-attr env :highlight-columns)
                       :highlight-cells (etaf-org-attr env :highlight-cells)
                       :highlight (etaf-org-attr env :highlight)
                       :zebra (etaf-org-attr env :zebra)
                       :align (etaf-org-attr env :align)
                       :header-background (etaf-org-attr env :header-background)
                       :stripe-background (etaf-org-attr env :stripe-background)
                       :numbering (etaf-org-attr env :numbering)
                       :env env))
              (etaf-org-content env)))))

(etaf-org--define-shipped 'quote
  :summary "Org 引用块（#+begin_quote）"
  :derived '((has-attribution :type boolean :doc "是否带署名行"))
  :attrs '((background :type surface :default quote :doc "引用底色")
           (border-left-width :type length :default "1ch" :doc "左侧竖条宽")
           (font-style :type enum :one-of (normal italic) :default normal :doc "倾斜")
           (margin-top :type length :default "0lh" :doc "上间距")
           (margin-bottom :type length :default "0lh" :doc "下间距"))
  :view (lambda (env)
          (etaf-org--quote-view
           (etaf-org-env-block env) (etaf-org-env-legacy-env env)
           (list :background (etaf-org-attr env :background)
                 :border-left-width (etaf-org-attr env :border-left-width)
                 :font-style (etaf-org-attr env :font-style)
                 :margin-top (etaf-org-attr env :margin-top)
                 :margin-bottom (etaf-org-attr env :margin-bottom)))))

(etaf-org--define-shipped 'drawer
  :summary "Org 抽屉（:PROPERTIES: / :LOGBOOK: / 自定义抽屉）"
  :derived '((name :type string :doc "抽屉名称")
             (has-clock :type boolean :doc "是否包含 CLOCK 记录"))
  :attrs '((open :type boolean :default nil :doc "默认展开")
           (surface :type surface :default raised :doc "抽屉底面"))
  :view (lambda (env)
          (let ((leg (etaf-org-env-legacy-env env)))
            (etaf-org--drawer-view
             (etaf-org-env-block env) leg
             (or (etaf-org-attr env :open) (plist-get leg :hidden))
             (list :surface (etaf-org-attr env :surface) :env env)))))

(etaf-org--define-shipped 'planning
  :summary "Org 计划行（SCHEDULED / DEADLINE / CLOSED）"
  :derived '((overdue :type boolean :doc "是否已逾期")
             (due-soon :type boolean :doc "是否即将到期")
             (has-deadline :type boolean :doc "是否含截止日期")
             (has-scheduled :type boolean :doc "是否含计划日期"))
  :attrs '((relative-date :type boolean :default t :doc "显示相对到期提示")
           (accent :type accent :default danger :doc "逾期强调色"))
  :view (lambda (env)
          (etaf-org--planning-view
           (etaf-org-env-block env) (etaf-org-env-legacy-env env)
           (list :relative-date (etaf-org-attr env :relative-date)
                 :accent (etaf-org-attr env :accent)
                 :env env))))

(etaf-org--define-shipped 'math
  :summary "Org 块级数学公式"
  :derived '((number :type string :doc "公式编号")
             (environment :type string :doc "LaTeX 环境名"))
  :attrs '((numbering :type enum :one-of (none decimal) :default decimal :doc "公式编号")
           (align :type align :default center :doc "对齐方式"))
  :view (lambda (env)
          (etaf-org--math-view
           (etaf-org-env-block env) (etaf-org-env-legacy-env env)
           (list :numbering (etaf-org-attr env :numbering)
                 :align (etaf-org-attr env :align)))))

;;; ---------------------------------------------------------------------------
;;; 2. Shared Layout & Chrome Containers (delegated to `etaf-doc-nodes-layout')
;;; ---------------------------------------------------------------------------

(defconst etaf-org-nodes--callout-specs
  '((note      . ("提示" primary "✎"))
    (info      . ("信息" primary "ℹ"))
    (tip       . ("要点" success "✓"))
    (important . ("重要" important "★"))
    (warning   . ("警告" warning "▲"))
    (caution   . ("小心" warning "◆"))
    (danger    . ("危险" danger "✕")))
  "Mapping from callout node type to `(DEFAULT-LABEL ACCENT ICON)'.")

(defun etaf-org-nodes--paint-callout (env)
  "Shared paint for all seven callout containers (`note'..`danger')."
  (let* ((type (etaf-org-type env))
         (spec (or (assq type etaf-org-nodes--callout-specs)
                   '(note "提示" primary "✎")))
         (accent (or (etaf-org-attr env :accent) (nth 2 spec)))
         (tone (if (and (eq type 'info) (eq accent 'primary)) 'info accent))
         (collapsible (etaf-org-attr env :collapsible))
         (default-open (let ((v (etaf-org-attr env :open)))
                         (if (null v) (not collapsible) v))))
    (etaf-doc-node-callout-view
     (etaf-org--doc-ctx env)
     (list :default-title (nth 1 spec)
           :icon (or (nth 3 spec) "✎")
           :accent accent
           :tone tone
           :explicit-bg (etaf-org-surface env (etaf-org-attr env :background))
           :default-open default-open
           :border-width (etaf-doc-ctx-border-width
                          (etaf-org-attr env :border-left-width) 3)
           :padding '((lh 1) (ch 2))
           :id (etaf-org-attr env :id)))))

(dolist (entry etaf-org-nodes--callout-specs)
  (let ((type (car entry))
        (label (nth 1 entry))
        (accent (nth 2 entry)))
    (etaf-org--define-shipped type
      :name (symbol-name type)
      :summary (format "%s提示块" label)
      :attrs `((title :type string :doc "自定义标题")
               (accent :type accent :default ,accent :doc "强调色")
               (collapsible :type boolean :default nil :doc "允许折叠")
               (open :type boolean :default t :doc "默认展开")
               (background :type surface :default none :doc "底色面")
               (border-left-width :type length :default "1ch" :doc "左侧竖条宽")
               (id :type string :doc "锚点 ID"))
      :view #'etaf-org-nodes--paint-callout)))

(etaf-org--define-shipped 'callout
  :summary "通用提示块语义类型"
  :derived '((kind :type string :doc "提示类别"))
  :attrs '((title :type string :doc "标题")
           (accent :type accent :default primary :doc "强调色")
           (collapsible :type boolean :default nil :doc "允许折叠")
           (open :type boolean :default t :doc "默认展开")
           (background :type surface :default none :doc "底色面")
           (border-left-width :type length :default "1ch" :doc "竖条宽"))
  :view #'etaf-org-nodes--paint-callout)

(etaf-org--define-shipped 'box
  :name "box"
  :summary "带底色、框线、强调边与内边距的容器盒（对齐 etaf-md）"
  :attrs '((surface :type surface :default none :doc "底色面")
           (accent :type accent :default neutral :doc "左边框强调")
           (padding :type length :default "2ch" :doc "内边距")
           (text-align :type align :default start :doc "水平对齐")
           (width :type length :doc "宽度")
           (id :type string :doc "块 ID（供跨块接线或宿主推送）")
           (empty :type string :doc "无内容时的占位提示"))
  :view (lambda (env)
          (etaf-doc-node-box-view
           (etaf-org--doc-ctx env)
           (list :use-padding-spec t
                 :accent (or (etaf-org-attr env :accent) 'neutral)
                 :pushed-view (etaf-org-block-state env :pushed-view)
                 :id (etaf-org-attr env :id)
                 :empty (etaf-org-attr env :empty)))))

(etaf-org--define-shipped 'card
  :name "card"
  :summary "带标题与语义强调边的卡片容器（etaf-card）"
  :attrs '((title :type string :doc "卡片标题")
           (description :type string :doc "标题下摘要")
           (icon :type string :doc "图标名")
           (href :type string :doc "整卡跳转链接")
           (accent :type accent :default neutral :doc "强调色")
           (text-align :type align :default start :doc "内容对齐")
           (width :type length :doc "自身宽度")
           (id :type string :doc "锚点 ID"))
  :view (lambda (env)
          (etaf-doc-node-card-view
           (etaf-org--doc-ctx env)
           (list :href-arrow t :id (etaf-org-attr env :id)))))

(etaf-org--define-shipped 'col
  :name "col"
  :summary "columns 容器内的单个分栏"
  :attrs '((grow :type number :default 1 :min 0.1 :doc "宽度权重"))
  :view (lambda (env) (etaf-org-content env)))

(etaf-org--define-shipped 'columns
  :name "columns"
  :summary "响应式多栏布局容器（支持 col :grow、轨道串、wrap 与 justify-content，对齐 etaf-md）"
  :accepts '((col :attrs ((grow :type number :default 1))))
  :attrs '((columns :type string :default "2" :doc "栏数（如 2、3）或轨道串（如 2fr 1fr、20ch 30%）")
           (gap :type length :default "2ch" :doc "栏间距")
           (padding :type length :doc "左右内边距")
           (min-width :type length :default "24ch" :doc "每栏最小宽度")
           (divider :type boolean :default nil :doc "栏间竖线")
           (wrap :type boolean :default nil :doc "放不下时换行")
           (align-items :type enum :one-of (start center end stretch) :default stretch :doc "交叉轴对齐")
           (justify-content :type enum :one-of (start center end between around) :default start :doc "主轴对齐")
           (align-self :type enum :one-of (start center end) :default start :doc "自身水平位置")
           (id :type string :doc "锚点 ID"))
  :view (lambda (env)
          (etaf-doc-node-columns-view
           (etaf-org--doc-ctx env)
           (list :cols (or (etaf-org-nodes--block-children env 'col)
                           (etaf-org-children env))
                 :empty-text "（空分栏）"
                 :stretch-flex t
                 :render-col-fn (lambda (child-ctx col)
                                  (etaf-doc-ctx-paint-node child-ctx col))
                 :id (etaf-org-attr env :id)))))

(etaf-org--define-shipped 'details
  :name "details"
  :summary "单块可折叠详情容器（etaf-accordion）"
  :attrs '((title :type string :default "详情" :doc "折叠标题")
           (open :type boolean :default nil :doc "默认展开")
           (id :type string :doc "锚点 ID"))
  :view (lambda (env)
          (etaf-doc-node-details-view
           (etaf-org--doc-ctx env)
           (list :ref-prefix "etaf-org-details"
                 :inset 0
                 :id (etaf-org-attr env :id)))))

(dolist (pair '((left . left) (center . center) (right . right) (justify . left)))
  (let ((sym (car pair)) (align (cdr pair)))
    (etaf-org--define-shipped sym
      :name (symbol-name sym)
      :summary (format "块级对齐容器（%s）" sym)
      :attrs '((width :type length :doc "宽度"))
      :view (lambda (env)
              (let* ((leg (etaf-org-env-legacy-env env))
                     (aligned-env
                      (if leg
                          (etaf-org-env-create
                           :session (etaf-org-env-session env)
                           :node (etaf-org-env-node env)
                           :width (etaf-org-env-width env)
                           :state (etaf-org-env-state env)
                           :state-scope (etaf-org-env-state-scope env)
                           :palette (etaf-org-env-palette env)
                           :theme (etaf-org-env-theme env)
                           :block (etaf-org-env-block env)
                           :slot (etaf-org-env-slot env)
                           :section (etaf-org-env-section env)
                           :legacy-env (plist-put (copy-sequence leg)
                                                  :text-align align))
                        env)))
                (etaf-doc-node-align-view
                 (etaf-org--doc-ctx aligned-env)
                 align
                 (list :width (etaf-org-attr env :width))))))))

(etaf-org--define-shipped 'window
  :name "window"
  :summary "带标题栏的演示窗口容器（etaf-window-chrome）"
  :attrs '((title :type string :default "窗口" :doc "标题栏文字")
           (height :type length :doc "内容区高度")
           (no-padding :type boolean :default nil :doc "关闭内容内边距"))
  :view (lambda (env)
          (etaf-doc-node-window-view (etaf-org--doc-ctx env))))

(etaf-org--define-shipped 'panel
  :name "panel"
  :summary "顶边嵌标题的窗格面板（etaf-edge-panel）"
  :attrs '((title :type string :doc "顶边标题")
           (status :type string :doc "右端状态文字")
           (variant :type enum :one-of (default flat) :default default :doc "风格")
           (focus :type boolean :default nil :doc "强调边框")
           (accent :type accent :default neutral :doc "强调色")
           (width :type length :doc "面板宽度"))
  :view (lambda (env)
          (etaf-doc-node-panel-view (etaf-org--doc-ctx env))))

(etaf-org--define-shipped 'form
  :name "form"
  :summary "下划线键值表单（etaf-underline-field）"
  :attrs '((width :type length :doc "表单宽度"))
  :view (lambda (env)
          (let ((rows
                 (mapcar (lambda (item)
                           (let* ((txt (etaf-org-nodes--item-plain-text item))
                                  (sp (string-match "[：:]" txt)))
                             (if sp
                                 (cons (string-trim (substring txt 0 sp))
                                       (string-trim (substring txt (1+ sp))))
                               (cons txt ""))))
                         (etaf-org-nodes--list-items-of env))))
            (etaf-doc-node-form-view (etaf-org--doc-ctx env) rows))))

(etaf-org--define-shipped 'log
  :name "log"
  :summary "结构化日志流（etaf-log）"
  :attrs '((title :type string :doc "日志标题"))
  :view (lambda (env)
          (let* ((raw (or (plist-get (etaf-org-env-block env) :raw-content) ""))
                 (rows (cl-loop for line in (split-string raw "\n" t)
                                for trimmed = (string-trim line)
                                collect
                                (cond
                                 ((string-match "\\`\\[\\([^]]+\\)\\][ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" trimmed)
                                  (list :time (match-string 1 trimmed)
                                        :level (upcase (match-string 2 trimmed))
                                        :message (match-string 3 trimmed)))
                                 ((string-match "\\`\\([0-9:.-]+\\)[ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" trimmed)
                                  (list :time (match-string 1 trimmed)
                                        :level (upcase (match-string 2 trimmed))
                                        :message (match-string 3 trimmed)))
                                 (t (list :time "" :level "INFO" :message trimmed))))))
            (etaf-doc-node-log-view
             (etaf-org--doc-ctx env) rows (list :title (etaf-org-attr env :title))))))

(defun etaf-org-nodes--parse-status-keys (keys-str)
  "Parse KEYS-STR into `(KEY . LABEL)' pairs for `etaf-status-bar'."
  (when (and (stringp keys-str) (not (string-empty-p (string-trim keys-str))))
    (cl-loop for raw in (split-string keys-str "[·,|;]+" t "[ \t]+")
             for item = (string-trim raw)
             unless (string-empty-p item)
             collect
             (cond
              ((string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" item)
               (cons (string-trim (match-string 1 item))
                     (string-trim (match-string 2 item))))
              ((string-match "\\`\\(.+\\)[ \t]+\\([^ \t]+\\)\\'" item)
               (cons (string-trim (match-string 1 item))
                     (string-trim (match-string 2 item))))
              (t (cons item ""))))))

(etaf-org--define-shipped 'statusbar
  :name "statusbar"
  :summary "静态状态条（etaf-status-bar）"
  :attrs '((mode :type string :default "ORG" :doc "模式标签")
           (keys :type string :default "" :doc "快捷键提示")
           (note :type string :default "" :doc "右侧说明"))
  :view (lambda (env)
          (etaf-doc-node-statusbar-view
           (etaf-org--doc-ctx env)
           (etaf-org-nodes--parse-status-keys (etaf-org-attr env :keys))
           (list :default-mode "ORG"))))

;;; ---------------------------------------------------------------------------
;;; 3. Shared Collection Containers (delegated to `etaf-doc-nodes-collections')
;;; ---------------------------------------------------------------------------

(etaf-org--define-shipped 'step
  :name "step"
  :summary "steps 内的单个步骤"
  :attrs '((title :type string :required t :doc "步骤标题"))
  :view (lambda (env) (etaf-org-content env)))

(etaf-org--define-shipped 'steps
  :name "steps"
  :summary "编号步骤条（etaf-steps，支持 step 子块或有序列表）"
  :accepts '((step :attrs ((title :type string :required t))))
  :attrs '((start :type number :integer t :default 1 :doc "起始编号")
           (list-style :type enum :one-of (decimal bullet none) :default decimal :doc "序号样式"))
  :view (lambda (env)
          (let* ((start (max 0 (or (etaf-org-attr env :start) 1)))
                 (step-nodes (etaf-org-nodes--block-children env 'step))
                 (items
                  (if step-nodes
                      (cl-loop for sn in step-nodes for i from 0
                               collect
                               (let ((node sn))
                                 (list :key i
                                       :label (or (etaf-org-attr env :title node)
                                                  (format "步骤 %d" (+ start i)))
                                       :content (lambda ()
                                                  (etaf-org-content
                                                   (etaf-org--env-for-node env node))))))
                    (cl-loop for item in (etaf-org-nodes--list-items-of env)
                             for i from 0
                             collect (list :key i
                                           :label (etaf-org-nodes--item-plain-text item))))))
            (etaf-doc-node-steps-view
             (etaf-org--doc-ctx env) items (list :empty-text "（空步骤）")))))

(etaf-org--define-shipped 'event
  :name "event"
  :summary "timeline 内的单条时间线事件"
  :attrs '((title :type string :required t :doc "事件标题")
           (time :type string :doc "时间文字")
           (status :type enum :one-of (neutral info success warning danger) :default info :doc "状态色"))
  :view (lambda (env) (etaf-org-content env)))

(etaf-org--define-shipped 'timeline
  :name "timeline"
  :summary "垂直或水平时间线容器（单列宽 < 28ch 自动退化纵向，对齐 etaf-md）"
  :accepts '((event :attrs ((title :type string :required t) (time :type string) (status :type string))))
  :attrs '((list-style :type enum :one-of (bullet decimal none) :default bullet :doc "标记样式")
           (start :type number :integer t :default 1 :doc "起始序号")
           (orientation :type enum :one-of (vertical horizontal) :default vertical :doc "排版方向")
           (card :type boolean :default nil :doc "卡片化每一项"))
  :view (lambda (env)
          (etaf-doc-node-timeline-view
           (etaf-org--doc-ctx env)
           (etaf-org-nodes--block-children env 'event)
           (list :card-pad-v 1
                 :empty-text "（空时间线）"
                 :event-body-fn
                 (lambda (_c ev w framed)
                   (let ((inner (etaf-org-content (etaf-org--env-for-node env ev w))))
                     (if (and framed inner)
                         (etaf-node 'box
                                    (list :width 'stretch
                                          :background-color (etaf-org-surface env 'raised)
                                          :border (etaf-org--hairline env)
                                          :padding '((lh 1) (ch 2)))
                                    (list inner))
                       inner)))))))

(etaf-org--define-shipped 'stat
  :name "stat"
  :summary "stats 内的单个 4 象限指标卡（对齐 etaf-md）"
  :attrs '((title :type string :required t :doc "指标名称")
           (value :type string :required t :doc "指标数值")
           (trend :type string :doc "变化趋势如 +18%")
           (note :type string :doc "右下角补充说明")
           (accent :type accent :doc "强调色")
           (spark :type string :doc "趋势微线数字序列"))
  :view (lambda (env)
          (etaf-doc-node-stat-card-view (etaf-org--doc-ctx env) (etaf-org-env-node env))))

(etaf-org--define-shipped 'stats
  :name "stats"
  :summary "关键数字指标组（4 象限等高卡，支持 :from 绑定 Org 表格）"
  :accepts '((stat :attrs ((title :type string) (value :type string)
                           (trend :type string) (note :type string)
                           (accent :type accent) (spark :type string))))
  :child-syntax 'markers
  :attrs '((columns :type number :integer t :default 3 :min 1 :max 6 :doc "每行指标数")
           (from :type string :doc "绑定具名 #+NAME: Org 表格作为指标数据源"))
  :view (lambda (env)
          (let* ((from-name (etaf-org-attr env :from))
                 (stat-nodes
                  (if from-name
                      (when-let* ((tbl (etaf-org-nodes--resolve-named-table env from-name)))
                        (mapcar (lambda (row)
                                  (let ((cs (plist-get row :cells)))
                                    (etaf-org-node-create
                                     :type 'stat
                                     :attrs (list :title (or (plist-get (nth 0 cs) :raw) "")
                                                  :value (or (plist-get (nth 1 cs) :raw) "")
                                                  :trend (plist-get (nth 2 cs) :raw)))))
                                (nthcdr (or (plist-get tbl :header-count) 0)
                                        (plist-get tbl :rows))))
                    (or (etaf-org-nodes--block-children env 'stat)
                        (cl-remove-if-not (lambda (c) (and (etaf-org-node-p c)
                                                           (eq (etaf-org-node-type c) 'stat)))
                                          (etaf-org-children env))))))
            (etaf-doc-node-stats-view
             (etaf-org--doc-ctx env) stat-nodes
             (list :empty-text "（无指标数据）"
                   :render-card-fn (lambda (card-ctx sn)
                                     (etaf-doc-ctx-paint-node card-ctx sn)))))))

(etaf-org--define-shipped 'field
  :name "field"
  :summary "API 参数卡或书刊风键值字段表（对齐 etaf-md）"
  :attrs '((name :type string :doc "参数名（声明即进入参数卡模式）")
           (type :type string :doc "类型注解")
           (type-link :type string :doc "类型跳转链接")
           (default :type string :doc "默认值")
           (required :type boolean :default nil :doc "是否必填")
           (deprecated :type string :doc "弃用说明")
           (experimental :type string :doc "实验性说明")
           (enum :type string :doc "枚举值")
           (unit :type string :doc "单位")
           (format :type string :doc "格式")
           (constraint :type string :doc "约束")
           (since :type string :doc "引入版本")
           (label-width :type length :doc "字段表名称列宽")
           (separator :type enum :one-of (colon none) :default colon :doc "名称与值分隔"))
  :view (lambda (env)
          (let ((ctx (etaf-org--doc-ctx env)))
            (if (etaf-org-attr env :name)
                (etaf-doc-node-field-card-view ctx)
              (etaf-doc-node-field-list-view
               ctx
               (mapcar (lambda (it)
                         (let* ((txt (etaf-org-nodes--item-plain-text it))
                                (sp (or (string-match "[ \t]+[：:][ \t]+" txt)
                                        (and (> (length txt) 1)
                                             (string-match "[：:]" txt 1)))))
                           (if sp
                               (cons (string-trim (substring txt 0 sp))
                                     (string-trim (substring txt (match-end 0))))
                             (cons (string-trim txt) ""))))
                       (etaf-org-nodes--list-items-of env)))))))

(defun etaf-org-nodes--file-tree-parse (raw)
  "Parse indented RAW lines into a forest of `(:text STR :children LIST)'."
  (let ((entries nil))
    (dolist (line (split-string (or raw "") "\n" t))
      (when (string-match "\\`\\([ \t]*\\)\\(?:[-+*][ \t]+\\)?\\(.*\\)\\'" line)
        (let* ((ws (replace-regexp-in-string "\t" "  " (match-string 1 line)))
               (body (string-trim (match-string 2 line))))
          (unless (string-empty-p body)
            (push (cons (length ws) body) entries)))))
    (setq entries (nreverse entries))
    (cl-labels ((take (min-indent)
                  (let ((nodes nil))
                    (while (and entries (>= (caar entries) min-indent))
                      (let* ((cur (pop entries))
                             (ind (car cur))
                             (txt (cdr cur))
                             (kids (when (and entries (> (caar entries) ind))
                                     (take (caar entries)))))
                        (push (list :text txt :children kids) nodes)))
                    (nreverse nodes))))
      (take 0))))

(etaf-org--define-shipped 'file-tree
  :name "file-tree"
  :summary "带树线的目录文件树（支持 ++/-- 变更标色、# 注释与可折叠目录）"
  :attrs '((title :type string :doc "树标题")
           (lines :type boolean :default t :doc "绘制框线树枝")
           (collapsible :type boolean :default nil :doc "允许折叠目录")
           (clickable :type boolean :default nil :doc "点击文件打开"))
  :view (lambda (env)
          (let ((forest (etaf-org-nodes--file-tree-parse
                         (or (plist-get (etaf-org-env-block env) :raw-content) ""))))
            (etaf-doc-node-file-tree-view
             (etaf-org--doc-ctx env) forest
             (list :on-open-file
                   (lambda (rel-path)
                     (etaf-org-follow-link env (concat "file:" rel-path))))))))

(defun etaf-org-nodes--chat-items (env)
  "Parse Org `chat' raw content into `etaf-doc-node-chat-view' items."
  (let* ((raw (or (plist-get (etaf-org-env-block env) :raw-content) ""))
         (leg (etaf-org-env-legacy-env env))
         (doc (and leg (plist-get leg :document)))
         (flavor (or (and doc (plist-get doc :flavor)) 'etaf))
         (parse-ctx (and (fboundp 'etaf-org--make-ctx)
                         (etaf-org--make-ctx
                          :flavor flavor
                          :features (etaf-org--resolve-flavor flavor)
                          :options (and doc (plist-get doc :options)))))
         (items nil) (sender nil) (self-p nil) (buf nil))
    (cl-labels
        ((render-msg (msg)
           (let ((inlines (if (and leg parse-ctx
                                   (fboundp 'etaf-org--parse-inlines)
                                   (fboundp 'etaf-org--inline-nodes))
                              (etaf-org--inline-nodes
                               (etaf-org--parse-inlines parse-ctx msg) leg)
                            (list (etaf-node 'text nil (list msg))))))
             (etaf-node 'box (list :width 'stretch :wrap-mode 'word) inlines)))
         (flush ()
           (when buf
             (push (list :kind 'message
                         :name (unless self-p sender)
                         :self self-p
                         :view (render-msg (string-join (nreverse buf) "\n")))
                   items)
             (setq buf nil))))
      (dolist (line (split-string raw "\n"))
        (let ((tr (string-trim line)))
          (cond
           ((string-match "\\`{:\\(.+\\)}\\'" tr)
            (flush) (push (list :kind 'date :text (match-string 1 tr)) items))
           ((equal tr "{.}") (flush) (setq sender nil self-p t))
           ((string-match "\\`{\\([^}]+\\)}\\'" tr)
            (flush) (setq sender (match-string 1 tr) self-p nil))
           ((string-match "\\`#\\+msg:[ \t]*\\(.*\\)\\'" tr)
            (flush)
            (let* ((rest (match-string 1 tr))
                   (right-p (string-match-p ":side[ \t]+right" rest))
                   (clean (string-trim (replace-regexp-in-string ":side[ \t]+\\S-+" "" rest))))
              (setq sender (unless right-p (unless (string-empty-p clean) clean))
                    self-p (and right-p t))))
           ((not (string-empty-p tr)) (push tr buf)))))
      (flush))
    (nreverse items)))

(etaf-org--define-shipped 'chat
  :name "chat"
  :summary "书刊风一问一答对话记录（不画气泡，支持 {名}/{.}/{:日期} 与 #+msg:）"
  :attrs '((title :type string :doc "对话标题"))
  :view (lambda (env)
          (etaf-doc-node-chat-view
           (etaf-org--doc-ctx env) (etaf-org-nodes--chat-items env))))

;;; ---------------------------------------------------------------------------
;;; 4. Shared Interactive Containers (delegated to `etaf-doc-nodes-interactive')
;;; ---------------------------------------------------------------------------

(defun etaf-org-nodes--tab-label (env tb index &optional code-p)
  "Return display label for tab node TB at INDEX in ENV."
  (let ((first-block (car (etaf-org-children env tb))))
    (or (etaf-org-attr env :title tb)
        (and code-p (listp first-block) (plist-get first-block :lang))
        (format "标签 %d" (1+ index)))))

(defun etaf-org-nodes--code-tab-page (env page)
  "Paint code-tabs PAGE flush without repeating a second border or language bar."
  (let ((leg (etaf-org-env-legacy-env env)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (delq nil
           (mapcar
            (lambda (child)
              (let ((blk (if (etaf-org-node-p child) (etaf-org-node-block child) child)))
                (if (and (listp blk) (eq (plist-get blk :type) 'src-block))
                    (etaf-org--code-block-view blk leg nil '(:frame nil :header nil))
                  (etaf-org--paint child env))))
            (etaf-org-children env page))))))

(defun etaf-org-nodes--paint-tabs (env &optional code-p edge-p)
  "Shared paint for `tabs', `code-tabs' and `tab-panel'."
  (etaf-doc-node-tabs-view
   (etaf-org--doc-ctx env) (etaf-org-children env)
   (list :flush-body code-p
         :edge-p edge-p
         :edge-body-pad '((lh 0) (ch 1))
         :state-key :selected
         :empty-text "（空标签页）"
         :label-fn (lambda (tb idx _count) (etaf-org-nodes--tab-label env tb idx code-p))
         :body-fn (lambda (_c tab)
                    (let ((cur-env (etaf-org--env-for-node env tab)))
                      (if code-p
                          (etaf-org-nodes--code-tab-page cur-env tab)
                        (etaf-org-content cur-env)))))))

(etaf-org--define-shipped 'tabs
  :name "tabs"
  :summary "可切换标签页容器（etaf-tabs，#+tab: 标记子块）"
  :accepts '((tab :attrs ((title :type string) (selected :type boolean))))
  :child-syntax 'markers
  :attrs '((accent :type accent :default primary :doc "选中标签强调色")
           (target :type string :doc "联动目标区域 ID")
           (id :type string :doc "锚点 ID"))
  :view (lambda (env) (etaf-org-nodes--paint-tabs env nil nil)))

(etaf-org--define-shipped 'code-tabs
  :name "code-tabs"
  :summary "单框多语言代码标签页（etaf-tabs，省略标题时取代码块语言名）"
  :accepts '((tab :attrs ((title :type string) (selected :type boolean))))
  :child-syntax 'markers
  :attrs '((accent :type accent :default primary :doc "强调色"))
  :view (lambda (env) (etaf-org-nodes--paint-tabs env t nil)))

(etaf-org--define-shipped 'tab-panel
  :name "tab-panel"
  :summary "顶边一体化标签面板（etaf-edge-tabs）"
  :accepts '((tab :attrs ((title :type string) (selected :type boolean))))
  :child-syntax 'markers
  :attrs '((accent :type accent :default neutral :doc "框线与选中强调色")
           (width :type length :doc "宽度"))
  :view (lambda (env) (etaf-org-nodes--paint-tabs env nil t)))

(etaf-org--define-shipped 'collapse
  :name "collapse"
  :summary "accordion 内的单个可折叠子块"
  :attrs '((title :type string :required t :doc "折叠标题")
           (open :type boolean :default nil :doc "默认展开")
           (index :type number :integer t :min 0 :doc "显示顺序"))
  :view (lambda (env) (etaf-org-content env)))

(etaf-org--define-shipped 'accordion
  :name "accordion"
  :summary "手风琴折叠组容器（etaf-accordion）"
  :accepts '((collapse :attrs ((title :type string :required t)
                               (open :type boolean)
                               (index :type number))))
  :attrs '((expand :type boolean :default nil :doc "打开时展开全部项")
           (accordion :type boolean :default t :doc "同时仅展开一项"))
  :view (lambda (env)
          (etaf-doc-node-accordion-view
           (etaf-org--doc-ctx env)
           (etaf-org-nodes--block-children env 'collapse)
           (list :ref-prefix "etaf-org-accordion"
                 :inset 0
                 :empty-text "（空折叠组）"
                 :item-body-fn (lambda (_c node)
                                 (etaf-org-content (etaf-org--env-for-node env node)))))))

(etaf-org--define-shipped 'swiper
  :name "swiper"
  :summary "分页轮播展示容器（etaf-tabs + 沉底舞台，#+slide: 标记每页）"
  :accepts '((slide :attrs ((title :type string) (selected :type boolean))))
  :child-syntax 'markers
  :attrs '((accent :type accent :default primary :doc "强调色"))
  :view (lambda (env)
          (etaf-doc-node-swiper-view
           (etaf-org--doc-ctx env) (etaf-org-children env)
           (list :state-key :selected
                 :empty-text "（空轮播）"
                 :slide-body-fn (lambda (_c slide)
                                  (etaf-org-content (etaf-org--env-for-node env slide)))))))

(etaf-org--define-shipped 'code-tree
  :name "code-tree"
  :summary "左侧文件列表 + 右侧单框代码面板（#+file: 标记每个文件）"
  :accepts '((file :attrs ((title :type string))))
  :child-syntax 'markers
  :attrs '((title :type string :doc "标题")
           (height :type number :integer t :doc "代码区行数（超出滚动），省略自适应"))
  :view (lambda (env)
          (let* ((file-nodes (etaf-org-children env))
                 (files
                  (cl-loop for f in file-nodes for i from 0
                           for first-src = (cl-find-if
                                            (lambda (c)
                                              (let ((b (if (etaf-org-node-p c)
                                                           (etaf-org-node-block c)
                                                         c)))
                                                (and (listp b) (eq (plist-get b :type) 'src-block))))
                                            (etaf-org-children env f))
                           for src-blk = (when first-src
                                           (if (etaf-org-node-p first-src)
                                               (etaf-org-node-block first-src)
                                             first-src))
                           collect
                           (let ((node f) (sb src-blk))
                             (list :path (or (etaf-org-attr env :title node)
                                             (format "file-%d" (1+ i)))
                                   :lang (and sb (plist-get sb :lang))
                                   :code-view-fn
                                   (lambda (pane-w)
                                     (if sb
                                         (etaf-org--code-block-view
                                          sb (etaf-org-env-legacy-env
                                              (etaf-org--env-with-width env pane-w))
                                          nil '(:frame nil :header nil))
                                       (etaf-org-content
                                        (etaf-org--env-for-node env node pane-w)))))))))
            (etaf-doc-node-code-tree-view
             (etaf-org--doc-ctx env) files
             (list :state-key :selected
                   :responsive-narrow t
                   :header-shows-path t)))))

;;; ---------------------------------------------------------------------------
;;; 5. Site & Showcase Cards: home-box, link-card, image-card, qrcode
;;; ---------------------------------------------------------------------------

(defun etaf-org-nodes--format-cta (env href &optional cta)
  "Return readable CTA text for HREF in ENV, honoring explicit CTA."
  (cond
   ((and (stringp cta) (not (string-empty-p cta)))
    (format "→ %s" cta))
   ((and (stringp href) (string-prefix-p "#" href))
    (let* ((id (substring href 1))
           (session (etaf-org-env-session env))
           (doc (and session (etaf-org--read session :document)))
           (hit (and doc (cl-find id (plist-get doc :outline)
                                  :key (lambda (e) (nth 2 e)) :test #'equal))))
      (format "→ %s" (if hit (nth 1 hit) id))))
   ((and (stringp href) (string-prefix-p "file:" href))
    (let* ((raw (substring href 5))
           (base (car (split-string raw "::"))))
      (format "→ %s" (file-name-nondirectory base))))
   (t (format "→ %s" (or href "")))))

(etaf-org--define-shipped 'home-box
  :name "home-box"
  :summary "首屏强调展示盒（对齐 etaf-md）"
  :attrs '((title :type string :required t :doc "主标题")
           (description :type string :doc "副标题摘要")
           (href :type string :doc "行动链接")
           (cta :type string :doc "行动链接文字")
           (accent :type accent :default primary :doc "强调色")
           (background :type surface :default raised :doc "底色"))
  :view (lambda (env)
          (let ((href (etaf-org-attr env :href))
                (cta (etaf-org-attr env :cta)))
            (etaf-doc-node-home-box-view
             (etaf-org--doc-ctx env)
             (list :cta-text (when href (etaf-org-nodes--format-cta env href cta)))))))

(etaf-org--define-shipped 'link-card
  :name "link-card"
  :summary "整块可点链接卡片（对齐 etaf-md）"
  :attrs '((href :type string :required t :doc "跳转地址")
           (title :type string :required t :doc "链接标题")
           (description :type string :doc "摘要说明")
           (cta :type string :doc "自定义链接文字"))
  :view (lambda (env)
          (let ((href (etaf-org-attr env :href))
                (cta (etaf-org-attr env :cta)))
            (etaf-doc-node-link-card-view
             (etaf-org--doc-ctx env)
             (list :cta-text (etaf-org-nodes--format-cta env href cta)
                   :card-tab-index -1)))))

(etaf-org--define-shipped 'image-card
  :name "image-card"
  :summary "图文展示卡片（对齐 etaf-md）"
  :attrs '((src :type string :required t :doc "图片路径或 URL")
           (title :type string :doc "图片标题")
           (description :type string :doc "说明文字")
           (href :type string :doc "点击链接")
           (width :type length :doc "卡片宽度"))
  :view (lambda (env)
          (let* ((block (etaf-org-env-block env))
                 (src (etaf-org-attr env :src))
                 (title (etaf-org-attr env :title))
                 (desc (etaf-org-attr env :description))
                 (href (etaf-org-attr env :href))
                 (session (etaf-org-env-session env))
                 (media (plist-get block :image-card-media))
                 (local (plist-get media :path))
                 (exists (and media (plist-get media :exists) local))
                 (px (and (plist-get media :width) (plist-get media :height)
                          (cons (plist-get media :width) (plist-get media :height))))
                 (avail (min 46 (max 20 (- (etaf-org-available-width env) 4))))
                 (open-media
                  (when exists
                    (lambda ()
                      (if href
                          (etaf-org-follow-link env href)
                        (when (and session (fboundp 'etaf-org--activate-media))
                          (etaf-org--activate-media
                           session 'image local (or title desc) nil)))))))
            (etaf-node 'column
                       (list :width (or (etaf-org-attr env :width) 'stretch)
                             :cross-align 'start :item-gap '(lh 0)
                             :background-color (etaf-org-surface env 'raised)
                             :border (etaf-org--hairline env)
                             :padding '((lh 1) (ch 2))
                             :tab-index (if (and href (null title)) 0 -1)
                             :pointer (when href 'hand)
                             :on-press (when href (lambda () (etaf-org-follow-link env href))))
                       (delq nil
                             (list
                              (if exists
                                  (let ((grid (etaf-org-typeset--grid-for-pixels px avail 14)))
                                    (etaf-node
                                     'column (list :width 'stretch :cross-align 'center)
                                     (list
                                      (etaf-node 'image
                                                 (list :src local
                                                       :columns (car grid) :rows (cdr grid)
                                                       :adapter 'auto
                                                       :role 'button :tab-index 0 :pointer 'hand
                                                       :on-press open-media
                                                       :help-echo (if href href "点击放大查看"))
                                                 nil))))
                                (etaf-node 'text (list :color (etaf-org--muted env))
                                           (list (format "图片：%s" src))))
                              (when (or title desc) (etaf-node 'text nil '(" ")))
                              (when title
                                (if href
                                    (etaf-org--leaf-button env title
                                                           (lambda () (etaf-org-follow-link env href))
                                                           :role 'link :bold t :help href)
                                  (etaf-node 'text (list :font-weight 'bold) (list title))))
                              (when desc
                                (etaf-node 'text (list :color (etaf-org--muted env)) (list desc)))))))))

(etaf-org--define-shipped 'qrcode
  :name "qrcode"
  :summary "可扫描二维码块（qrencode 异步绘制，居中无框）"
  :attrs '((text :type string :doc "编码文本")
           (title :type string :doc "二维码说明"))
  :view (lambda (env)
          (let* ((block (etaf-org-env-block env))
                 (text (or (etaf-org-attr env :text)
                           (string-trim (or (plist-get block :raw-content) ""))))
                 (qr-path (plist-get block :qr))
                 (qr-px (plist-get block :qr-pixels))
                 (img-view
                  (when qr-path
                    (let ((grid (if qr-px
                                    (etaf-org-typeset--grid-for-pixels qr-px 24 12)
                                  '(20 . 10))))
                      (etaf-node 'image
                                 (list :src qr-path :columns (car grid)
                                       :rows (cdr grid) :adapter 'auto)
                                 nil)))))
            (etaf-doc-node-qrcode-view
             (etaf-org--doc-ctx env)
             (list :image-view img-view
                   :available-p (plist-get block :qr-avail)
                   :loading-text (format "（二维码生成中：%s）" text)
                   :missing-text (format "（需要 qrencode 绘制二维码：%s）" text))))))

(provide 'etaf-org-nodes)
;;; etaf-org-nodes.el ends here
