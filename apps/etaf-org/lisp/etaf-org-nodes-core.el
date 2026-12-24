;;; etaf-org-nodes-core.el --- Core Org node definitions & layout containers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared node helpers, built-in Org core node types (`headline', `src',
;; `table', `quote', `drawer', `planning', `math'), and L0 layout/chrome
;; containers (`callout', `box', `card', `col', `columns', `details', `window',
;; `panel', `form', `log', `statusbar').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-theme)
(require 'etaf-org-state)
(require 'etaf-org-typeset)
(require 'etaf-org-qrcode)
(require 'etaf-org-model)
(require 'etaf-org-env)
(require 'etaf-org-views)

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
  "Parse KEYS-STR into `(KEY . LABEL)' pairs for `etaf-ui-status-bar'."
  (when (and (stringp keys-str) (not (string-empty-p (string-trim keys-str))))
    (cl-loop for raw in (split-string keys-str "[·,|;]+" t "[ \t]+")
             for item = (string-trim raw)
             unless (string-empty-p item)
             collect
             (cond
              ((string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" item)
               (let ((k (match-string 1 item)) (v (match-string 2 item)))
                 (cons (string-trim k) (string-trim v))))
              ((string-match "\\`\\(.+\\)[ \t]+\\([^ \t]+\\)\\'" item)
               (let ((k (match-string 1 item)) (v (match-string 2 item)))
                 (cons (string-trim k) (string-trim v))))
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

(provide 'etaf-org-nodes-core)
;;; etaf-org-nodes-core.el ends here
