;;; etaf-md-nodes.el --- Shipped node definitions for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the shipped `etaf-md' container catalog.  All shared layout,
;; collection, interactive, table and chart views delegate directly to the
;; unified `etaf-doc' view modules via `etaf-md--doc-ctx'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-doc)
(require 'etaf-md-env)

(declare-function etaf-md--inline-text "etaf-md-model" (runs))
(declare-function etaf-md-assets--safe-path "etaf-md-assets" (session relpath))
(declare-function etaf-md-assets-jump-file "etaf-md-assets" (session abs-path &optional line))

;;; ---------------------------------------------------------------------------
;;; Shared validation & geometry helpers
;;; ---------------------------------------------------------------------------

(defun etaf-md--accepts (env child)
  "Return ENV's declaration of CHILD's type, or nil when it accepts it open."
  (let* ((definition (etaf-md-node-definition (etaf-md-type env)))
         (accepts (plist-get definition :accepts))
         (entry (and accepts (assq (etaf-md-node-type child) accepts))))
    (when accepts (or entry 'rejected))))

(defun etaf-md--child-problems (env child)
  "Return messages for CHILD's attributes that break ENV's declaration."
  (let* ((entry (etaf-md--accepts env child))
         (attrs (etaf-md-node-attrs child))
         (decls (etaf-md--declarations
                 (plist-get (and (consp (cdr-safe entry)) (cdr entry)) :attrs)))
         (problems nil))
    (cond
     ((null entry) nil)
     ((eq entry 'rejected)
      (list (format "%s is not a child of %s"
                    (etaf-md-node-type child) (etaf-md-type env))))
     (t
      (dolist (decl decls (nreverse problems))
        (let* ((key (car decl))
               (value (plist-get attrs key))
               (problem (and value
                             (etaf-md--value-problem
                              key (cdr decl) value 'document))))
          (cond ((and (plist-get (cdr decl) :required) (null value))
                 (push (format "%s is required"
                               (substring (symbol-name key) 1))
                       problems))
                (problem (push problem problems)))))))))

(defun etaf-md--child-view (env child)
  "Return CHILD's own body painted under ENV, or its failure line."
  (let ((problems (etaf-md--child-problems env child)))
    (if problems
        (etaf-md--failure-view
         env (or (etaf-md-attr env :title child)
                 (format "%s" (etaf-md-node-type child)))
         (car problems))
      (etaf-md-render env (etaf-md-children env child)))))

(defun etaf-md--non-blank-children-p (nodes)
  "Return non-nil when NODES contains at least one non-blank block."
  (cl-some (lambda (node) (not (eq (plist-get node :type) 'blank))) nodes))

(defun etaf-md--chrome-inset (pad-h &optional border-cols)
  "Return horizontal cells consumed by 2 * PAD-H plus BORDER-COLS (default 2)."
  (etaf-doc-ctx-chrome-inset pad-h border-cols))

(defun etaf-md--narrow-by (env inset &optional declared-width)
  "Return ENV lazily narrowed by INSET horizontal cells."
  (etaf-md--env-narrow-lazy
   env
   (lambda (available)
     (let ((outer (if (consp declared-width)
                      (min available
                           (max 1 (etaf-doc-ctx-length-columns
                                   declared-width available)))
                    available)))
       (max 8 (- outer inset))))))

;;; ---------------------------------------------------------------------------
;;; Structure: box, card, columns, callouts, details, align, window, panel, form
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'box
  :name "box"
  :summary "带底色与内边距的容器"
  :attrs '((surface    :type surface :default none  :doc "外壳底色")
           (padding    :type length  :default "2ch" :doc "左右内边距")
           (text-align :type align   :default start :doc "内容的水平位置")
           (width      :type length                 :doc "自身宽度"))
  :view (lambda (env) (etaf-doc-node-box-view (etaf-md--doc-ctx env))))

(etaf-md--define-shipped 'card
  :name "card"
  :summary "带标题与摘要的卡片"
  :attrs '((title       :type string :required t :pattern "[^[:space:]]" :doc "卡片标题")
           (icon        :type string                          :doc "标题前的图标名")
           (description :type string                          :doc "标题下的一行")
           (href        :type string                          :doc "整张卡片可点")
           (accent      :type accent  :default neutral        :doc "标题的强调色")
           (text-align  :type align   :default start          :doc "内容的水平位置")
           (width       :type length                          :doc "自身宽度"))
  :view (lambda (env) (etaf-doc-node-card-view (etaf-md--doc-ctx env))))

(etaf-md--define-shipped 'columns
  :name "columns"
  :summary "等宽分栏，窄窗减栏"
  :attrs '((columns       :type string :default "2" :doc "一行几栏，或一串轨道")
           (gap           :type length :default "2ch" :doc "栏间距")
           (padding       :type length :doc "左右内边距")
           (min-width     :type length :default "24ch" :doc "每栏最小宽度")
           (align-items   :type enum :one-of (start center end stretch)
                          :default stretch :doc "子块在交叉轴的对齐")
           (justify-content :type enum :one-of (start center end between around)
                            :default start :doc "子块在主轴的对齐")
           (wrap          :type boolean :default nil :doc "放不下时换行")
           (divider       :type boolean :default t   :doc "栏与栏之间画一条竖线")
           (align-self    :type enum :one-of (start center end)
                          :default start :doc "自身在父级里的水平位置"))
  :accepts '((col :attrs ((grow :type number :default 1 :doc "宽度份数"))))
  :view (lambda (env) (etaf-doc-node-columns-view (etaf-md--doc-ctx env))))

(defconst etaf-md--callout-attrs
  '((title             :type string  :doc "提示块的标题，省略用固定标题")
    (collapsible       :type boolean :default nil :doc "允许收起")
    (open              :type boolean :default t   :doc "收起时默认展开")
    (background        :type surface :default quote :doc "底色")
    (border-left-width :type length  :doc "左侧竖条宽度，省略为 3px 细条"))
  "Attributes every callout name shares.")

(defun etaf-md--callout-view (env)
  "Paint callout container in ENV via `etaf-doc-node-callout-view'."
  (let* ((explicit-bg (plist-get (etaf-md-node-attrs (etaf-md-env-node env)) :background))
         (bg (when explicit-bg (etaf-md-surface env (etaf-md-attr env :background)))))
    (etaf-doc-node-callout-view
     (etaf-md--doc-ctx env)
     (list :explicit-bg bg :padding '((lh 0) (ch 2)) :inset 5))))

(dolist (type '(note info tip important warning caution danger))
  (etaf-md--define-shipped type
    :name (symbol-name type)
    :summary "提示块，一个名字一个固定强调色"
    :attrs etaf-md--callout-attrs
    :view #'etaf-md--callout-view))

(etaf-md--define-shipped 'details
  :name "details"
  :summary "一整块的折叠区，默认收起"
  :attrs '((title :type string  :doc "收起时的标题")
           (open  :type boolean :default nil :doc "默认展开"))
  :view (lambda (env)
          (etaf-doc-node-details-view
           (etaf-md--doc-ctx env)
           (list :ref-prefix "etaf-md-details"
                 :has-body-fn (lambda ()
                                (etaf-md--non-blank-children-p (etaf-md-children env)))))))

(dolist (type '(left center right justify))
  (let ((align type))
    (etaf-md--define-shipped type
      :name (symbol-name type)
      :summary "把正文按这个方向对齐"
      :view (lambda (env) (etaf-doc-node-align-view (etaf-md--doc-ctx env) align)))))

(etaf-md--define-shipped 'window
  :name "window"
  :summary "带标题栏的演示窗口"
  :attrs '((title      :type string  :doc "标题栏文字")
           (height     :type length  :doc "内容区高度")
           (gap        :type length  :doc "标题栏与内容之间的空行")
           (no-padding :type boolean :default nil :doc "内容区不留内边距"))
  :view (lambda (env)
          (etaf-doc-node-window-view
           (etaf-md--doc-ctx env)
           (list :gap (etaf-doc-ctx-vertical-length (etaf-md-attr env :gap))
                 :pad-h 2))))

(etaf-md--define-shipped 'panel
  :name "panel"
  :summary "标题与状态都写在顶边上的面板"
  :attrs '((title   :type string :doc "面板标题，写在顶边上")
           (status  :type string :doc "顶边右端的说明")
           (variant :type enum :one-of (default flat) :default default
                    :doc "flat 只留框线，不铺底色")
           (focus   :type boolean :default nil :doc "用强调色画框线")
           (accent  :type accent :default neutral
                    :doc "框线与标题的颜色；neutral 用页面描边色")
           (width   :type length :doc "面板宽度，省略铺满一行")
           (margin-top :type length :default "1lh" :doc "与上一块的距离"))
  :view (lambda (env)
          (etaf-doc-node-panel-view
           (etaf-md--doc-ctx env)
           (list :margin-top (etaf-doc-ctx-vertical-length
                              (etaf-md-attr env :margin-top))))))

(defun etaf-md--list-items-in (env)
  "Return list-item children of ENV's first list child."
  (let ((list-node (car (etaf-md-children env))))
    (and list-node
         (seq-filter (lambda (n) (eq (etaf-md-node-type n) 'list-item))
                     (etaf-md-children env list-node)))))

(defun etaf-md--split-colon-pair (text)
  "Split TEXT on first ASCII or fullwidth colon into `(LABEL . VALUE)'."
  (let ((s (or text "")))
    (if (string-match "\\`\\([^：:]+\\)[：:]\\s-*\\(.*\\)\\'" s)
        (cons (string-trim (match-string 1 s))
              (string-trim (match-string 2 s)))
      (cons (string-trim s) ""))))

(etaf-md--define-shipped 'form
  :name "form"
  :summary "标签加下划线的表单行"
  :attrs '((width :type length :doc "表单宽度，省略铺满一行"))
  :accepts '((list :attrs nil))
  :view (lambda (env)
          (etaf-doc-node-form-view
           (etaf-md--doc-ctx env)
           (mapcar (lambda (it) (etaf-md--split-colon-pair (etaf-md-attr env :text it)))
                   (etaf-md--list-items-in env)))))

(etaf-md--define-shipped 'log
  :name "log"
  :summary "按级别上色的日志，不画框"
  :accepts '((list :attrs nil))
  :view (lambda (env)
          (etaf-doc-node-log-view
           (etaf-md--doc-ctx env)
           (mapcar (lambda (it)
                     (let ((text (or (etaf-md-attr env :text it) "")))
                       (if (string-match "\\`\\([^ \t]+\\)[ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" text)
                           (list :time (match-string 1 text)
                                 :level (match-string 2 text)
                                 :message (match-string 3 text))
                         (list :time "" :level "" :message text))))
                   (etaf-md--list-items-in env)))))

(etaf-md--define-shipped 'statusbar
  :name "statusbar"
  :summary "一行状态栏：模式、按键提示与右端说明"
  :attrs '((mode :type string :doc "当前模式，画成一个填色的小块")
           (keys :type string :doc "按键提示，写成 key:说明，逗号分隔")
           (note :type string :doc "右端的说明"))
  :view (lambda (env)
          (let ((keys (mapcar (lambda (part)
                                (let ((c (string-search ":" part)))
                                  (if c (cons (substring part 0 c) (substring part (1+ c)))
                                    (cons part ""))))
                              (split-string (or (etaf-md-attr env :keys) "") "[,，]" t))))
            (etaf-doc-node-statusbar-view (etaf-md--doc-ctx env) keys))))

;;; ---------------------------------------------------------------------------
;;; Collections: steps, timeline, stats, field, file-tree, chat
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'steps
  :name "steps"
  :summary "有序步骤，每步带正文"
  :attrs '((start      :type number :default 1 :integer t :min 0 :doc "起始编号")
           (list-style :type enum   :one-of (decimal bullet none)
                       :default decimal :doc "记号"))
  :accepts '((step :attrs ((title :type string :required t :doc "步骤标题")))
             (list :attrs nil))
  :view (lambda (env)
          (let* ((children (etaf-md-children env))
                 (items
                  (if (and (= 1 (length children))
                           (eq (etaf-md-node-type (car children)) 'list))
                      (seq-map-indexed
                       (lambda (item idx)
                         (list :key idx :label (or (etaf-md-attr env :text item) "")))
                       (etaf-md-children env (car children)))
                    (let ((inner-env (etaf-md--narrow-by env 10)))
                      (seq-map-indexed
                       (lambda (step idx)
                         (list :key idx
                               :label (or (etaf-md-attr env :title step) "")
                               :content (lambda () (etaf-md--child-view inner-env step))))
                       children)))))
            (etaf-doc-node-steps-view (etaf-md--doc-ctx env) items))))

(etaf-md--define-shipped 'timeline
  :name "timeline"
  :summary "按时间排的事件，每条带正文"
  :attrs '((list-style  :type enum :one-of (decimal bullet none)
                        :default bullet :doc "记号的样式")
           (start       :type number :default 1 :integer t :min 0 :doc "第一项的序号")
           (orientation :type enum :one-of (vertical horizontal)
                        :default vertical :doc "排版方向：vertical 纵向或 horizontal 横向")
           (card        :type boolean :default nil :doc "用浅色卡片包住每条事件正文"))
  :accepts '((event :attrs ((title  :type string :required t :doc "标题")
                            (time   :type string :doc "时间文字")
                            (status :type enum :one-of (success warning danger info)
                                    :doc "状态，决定圆点颜色并画成一个徽标"))))
  :view (lambda (env)
          (etaf-doc-node-timeline-view
           (etaf-md--doc-ctx env) (etaf-md-children env)
           (list :card-pad-v 0))))

(etaf-md--define-shipped 'stats
  :name "stats"
  :summary "一排数字指标卡片，支持趋势与迷你折线，窄窗换行"
  :attrs '((columns :type number :default 3 :min 1 :max 6 :integer t
             :doc "一行几个"))
  :accepts '((stat :attrs ((title  :type string :required t :doc "说明文字")
                           (value  :type string :required t :doc "数字文本")
                           (trend  :type string :doc "趋势文字，如 +12% 或 -3%")
                           (note   :type string :doc "右下角补充说明")
                           (accent :type accent :doc "指标强调色")
                           (spark  :type string :doc "逗号分隔的迷你趋势数列"))))
  :view (lambda (env)
          (etaf-doc-node-stats-view
           (etaf-md--doc-ctx env) (etaf-md-children env)
           (list :simple-when-plain t))))

(etaf-md--define-shipped 'field
  :name "field"
  :summary "一个参数的说明卡，或一张名称与值的字段表"
  :attrs '((name         :type string  :doc "参数名；写了就画成参数卡")
           (type         :type string  :doc "类型注解")
           (type-link    :type string  :doc "类型的链接地址")
           (default      :type string  :doc "默认值")
           (required     :type boolean :default nil :doc "必填")
           (deprecated   :type string  :doc "弃用说明，写了显示弃用徽标")
           (experimental :type string  :doc "实验性说明，写了显示实验徽标")
           (enum         :type string  :doc "可选值，用 | 或逗号分隔")
           (unit         :type string  :doc "单位")
           (format       :type string  :doc "格式")
           (constraint   :type string  :doc "约束")
           (since        :type string  :doc "引入版本")
           (label-width  :type length  :doc "名称列宽度，省略按最长的名称算")
           (separator    :type enum :one-of (colon none)
                         :default colon :doc "名称与值的分隔"))
  :accepts '((list :attrs nil))
  :view (lambda (env)
          (let ((ctx (etaf-md--doc-ctx env)))
            (if (etaf-md-attr env :name)
                (etaf-doc-node-field-card-view ctx)
              (etaf-doc-node-field-list-view
               ctx (mapcar (lambda (it)
                             (etaf-md--split-colon-pair (etaf-md-attr env :text it)))
                           (etaf-md--list-items-in env)))))))

(defun etaf-md--tree-item-strong-p (item)
  "Return non-nil when list-item node ITEM starts with a Markdown `strong' run."
  (let* ((block (etaf-md-node-block item))
         (children (and (listp block) (plist-get block :children)))
         (first-para (car children))
         (inlines (and (listp first-para) (plist-get first-para :children))))
    (and inlines (eq (plist-get (car inlines) :type) 'strong))))

(defun etaf-md--tree-forest (env items)
  "Convert list-item nodes ITEMS into `etaf-doc-node-file-tree-view' forest."
  (mapcar (lambda (item)
            (list :text (or (etaf-md-attr env :text item) "")
                  :strong (etaf-md--tree-item-strong-p item)
                  :children (etaf-md--tree-forest
                             env (seq-filter (lambda (n) (eq (etaf-md-node-type n) 'list-item))
                                             (etaf-md-children env item)))))
          (seq-filter (lambda (n) (eq (etaf-md-node-type n) 'list-item)) items)))

(etaf-md--define-shipped 'file-tree
  :name "file-tree"
  :summary "带树线的目录树，支持目录折叠与文件点击跳转"
  :attrs '((title       :type string  :doc "树上方一行标题")
           (lines       :type boolean :default t   :doc "画不画树线")
           (collapsible :type boolean :default nil :doc "目录项是否支持折叠")
           (clickable   :type boolean :default nil :doc "文件项是否可点击打开")
           (icon        :type enum :one-of (simple colored)
                        :doc "plume 的图标样式，文字页面里不画图标，只接受这个参数"))
  :accepts '((list :attrs nil))
  :view (lambda (env)
          (let ((session (etaf-md-env-session env)))
            (etaf-doc-node-file-tree-view
             (etaf-md--doc-ctx env)
             (etaf-md--tree-forest env (etaf-md--list-items-in env))
             (list :on-open-file
                   (lambda (rel-path)
                     (if-let* ((abs (etaf-md-assets--safe-path session rel-path)))
                         (etaf-md-assets-jump-file session abs)
                       (message "找不到文件：%s" rel-path))))))))

(defun etaf-md--chat-marker (node)
  "Return `(KIND . TEXT)' when NODE is a chat marker paragraph."
  (when (eq (etaf-md-node-type node) 'paragraph)
    (let ((text (string-trim (etaf-md--inline-text (etaf-md-node-block node)))))
      (cond
       ((string-match "\\`{:\\(.+\\)}\\'" text) (cons 'date (match-string 1 text)))
       ((string-match "\\`{\\(.+\\)}\\'" text) (cons 'sender (match-string 1 text)))))))

(defun etaf-md--chat-items (env)
  "Convert ENV's children into `etaf-doc-node-chat-view' items."
  (let ((items nil) (current nil))
    (cl-flet ((finish ()
                (when current
                  (push (list :kind 'message
                              :name (nth 0 current)
                              :self (nth 1 current)
                              :view (etaf-md-render env (nreverse (nth 2 current))))
                        items)
                  (setq current nil))))
      (dolist (child (etaf-md-children env))
        (let ((marker (etaf-md--chat-marker child)))
          (pcase (car-safe marker)
            ('date
             (finish)
             (push (list :kind 'date :text (cdr marker)) items))
            ('sender
             (finish)
             (let ((name (cdr marker)))
               (setq current (list (if (equal name ".") nil name)
                                   (equal name ".") nil))))
            (_ (when current
                 (setcar (nthcdr 2 current) (cons child (nth 2 current))))))))
      (finish))
    (nreverse items)))

(etaf-md--define-shipped 'chat
  :name "chat"
  :summary "一问一答的对话，不画气泡"
  :attrs '((title :type string :doc "对话上方的标题"))
  :view (lambda (env)
          (etaf-doc-node-chat-view (etaf-md--doc-ctx env) (etaf-md--chat-items env))))

;;; ---------------------------------------------------------------------------
;;; Interactive: tabs, code-tabs, tab-panel, accordion
;;; ---------------------------------------------------------------------------

(defun etaf-md--tab-label (env tab)
  "Return TAB's label: its title, or its first fenced code block language."
  (or (etaf-md-attr env :title tab)
      (when-let* ((code (seq-find (lambda (c) (eq (etaf-md-node-type c) 'code-block))
                                  (etaf-md-children env tab))))
        (etaf-md-attr env :language code))
      ""))

(defun etaf-md--code-tab-page (env page)
  "Paint code-tabs PAGE flush without a second border or language header."
  (etaf-node
   'column (list :width 'stretch :item-gap '(lh 0))
   (mapcar
    (lambda (child)
      (if (eq (etaf-md-node-type child) 'code-block)
          (etaf-doc-markdown-view-block
           (plist-put (plist-put (copy-sequence (etaf-md-node-block child)) :header nil)
                      :frame nil)
           (etaf-md--markdown-env env))
        (etaf-md--paint child env)))
    (etaf-md-children env page))))

(etaf-md--define-shipped 'tabs
  :name "tabs"
  :summary "标签页，只画选中那一页的正文"
  :accepts '((tab :attrs ((title    :type string  :required t :doc "标签文字")
                          (selected :type boolean :default nil :doc "打开时选中这一页"))))
  :child-syntax 'markers
  :view (lambda (env)
          (etaf-doc-node-tabs-view
           (etaf-md--doc-ctx env) (etaf-md-children env)
           (list :label-fn (lambda (tb _i _n) (etaf-md--tab-label env tb))))))

(etaf-md--define-shipped 'code-tabs
  :name "code-tabs"
  :summary "代码标签页，标题省略时用围栏语言名"
  :accepts '((tab :attrs ((title    :type string :doc "标签文字，省略取围栏语言")
                          (selected :type boolean :default nil :doc "打开时选中这一页"))))
  :child-syntax 'markers
  :view (lambda (env)
          (etaf-doc-node-tabs-view
           (etaf-md--doc-ctx env) (etaf-md-children env)
           (list :flush-body t
                 :label-fn (lambda (tb _i _n) (etaf-md--tab-label env tb))
                 :body-fn (lambda (_c sel) (etaf-md--code-tab-page env sel))))))

(etaf-md--define-shipped 'tab-panel
  :name "tab-panel"
  :summary "标签坐在面板顶边上的标签页"
  :attrs '((margin-top :type length :default "1lh" :doc "与上一块的距离")
           (width   :type length :doc "面板宽度，省略铺满一行")
           (accent :type accent :default neutral
                   :doc "框线与选中标签的颜色；neutral 用页面描边色"))
  :accepts '((tab :attrs ((title    :type string  :required t :doc "标签文字")
                          (selected :type boolean :default nil :doc "打开时选中这一页"))))
  :child-syntax 'markers
  :view (lambda (env)
          (etaf-doc-node-tabs-view
           (etaf-md--doc-ctx env) (etaf-md-children env)
           (list :edge-p t
                 :margin-top (etaf-doc-ctx-vertical-length
                              (etaf-md-attr env :margin-top))
                 :label-fn (lambda (tb _i _n) (etaf-md--tab-label env tb))))))

(etaf-md--define-shipped 'accordion
  :name "accordion"
  :summary "折叠组，默认同时只开一块"
  :attrs '((expand    :type boolean :default nil :doc "打开时所有块都展开")
           (accordion :type boolean :default t   :doc "同时只开一块；false 可以开多块"))
  :accepts '((collapse :attrs ((title :type string :required t :doc "收起时的标题")
                               (open  :type boolean :default nil :doc "默认展开")
                               (index :type number :integer t :min 0
                                      :doc "显示顺序，省略按书写顺序"))))
  :view (lambda (env)
          (etaf-doc-node-accordion-view
           (etaf-md--doc-ctx env) (etaf-md-children env)
           (list :ref-prefix "etaf-md-accordion"
                 :has-body-fn (lambda (it)
                                (etaf-md--non-blank-children-p
                                 (etaf-md-children env it)))))))

;;; ---------------------------------------------------------------------------
;;; Chart & Table
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'chart
  :name "chart"
  :summary "纯文本图表：折线（line）、条形（bar）、堆叠占比（stacked）与热力格（heatmap）"
  :attrs '((values :type string :required t :doc "空格或逗号分隔的数字，bar/stacked 也支持 标签:数值")
           (type   :type enum :one-of (line bar stacked heatmap) :default line :doc "图表类型")
           (labels :type string :doc "逗号分隔的标签（供 bar/stacked 使用）")
           (unit   :type string :doc "数值单位后缀（如 ms、%）")
           (accent :type accent :default primary :doc "主色")
           (width  :type number :default 40 :integer t :min 1 :doc "宽度，单位格")
           (height :type number :default 6  :integer t :min 1 :doc "高度，单位行")
           (label  :type string :doc "图表上方的标题"))
  :view (lambda (env)
          (let* ((kind (or (etaf-md-attr env :type) 'line))
                 (raw (etaf-md-attr env :values))
                 (labels (etaf-md-attr env :labels))
                 (series (if (memq kind '(bar stacked))
                             (etaf-doc-widget-chart-parse-series raw labels)
                           (mapcar (lambda (v) (cons "" v))
                                   (etaf-doc-widget-chart-parse-values raw)))))
            (when (or (null series) (and (eq kind 'line) (< (length series) 2)))
              (signal 'etaf-md-error
                      (list (if (eq kind 'line)
                                "chart: values needs at least two numbers"
                              (format "chart(%s): values needs at least one number" kind)))))
            (etaf-doc-widget-chart-view
             (etaf-md--doc-ctx env) kind series
             (list :line-style 'braille)))))

(defun etaf-md--table-cell-has-image-p (cell)
  "Return non-nil when table CELL contains an image or inline `<img>' node."
  (let ((block (and cell (etaf-md-node-block cell))))
    (cl-labels ((walk (nodes)
                  (cl-some (lambda (n)
                             (or (eq (plist-get n :type) 'image)
                                 (and (eq (plist-get n :type) 'html)
                                      (string-match-p "<img\\b[^>]*\\bsrc="
                                                      (or (plist-get n :text) "")))
                                 (walk (plist-get n :children))))
                           nodes)))
      (and block (walk (plist-get block :children))))))

(defun etaf-md--table-cell-content (cell md-env env inner-width align)
  "Return rendered inline view list for table CELL under MD-ENV and ENV."
  (let* ((block (etaf-md-node-block cell))
         (inlines (and block (plist-get block :children))))
    (if (null inlines)
        (list (etaf-node 'text nil (list (or (etaf-md-attr env :text cell) ""))))
      (let* ((cell-env (let ((copy (copy-sequence md-env))
                             (w (max 4 (or inner-width (plist-get md-env :width) 24))))
                         (setq copy (plist-put copy :table-cell t))
                         (setq copy (plist-put copy :width w))
                         (setq copy (plist-put copy :table-cell-width w))
                         (setq copy (plist-put copy :table-cell-align (or align 'left)))
                         copy))
             (rendered (etaf-doc-markdown-view-block block cell-env)))
        (if rendered (list rendered)
          (list (etaf-node 'text nil (list (or (etaf-md-attr env :text cell) "")))))))))

(defun etaf-md--table-view (env rows)
  "Paint ROWS of the `:::table' container via `etaf-doc-table-view'."
  (let* ((first-row (car rows))
         (columns (length (etaf-md-children env first-row)))
         (md-env (etaf-md--markdown-env env))
         (sort-state (and (etaf-md-attr env :sortable) (etaf-md-block-state env :sort nil)))
         (border-col (or (etaf-md--palette-value (etaf-md-env-palette env) :border)
                         (etaf-md--muted env)))
         (data-rows
          (mapcar
           (lambda (row)
             (mapcar
              (lambda (cell)
                (let ((c cell))
                  (list :text (or (etaf-md-attr env :text c) "")
                        :align (etaf-md-attr env :align c)
                        :has-image (etaf-md--table-cell-has-image-p c)
                        :content-fn (lambda (inner-w align _hi _hdr)
                                      (etaf-md--table-cell-content
                                       c md-env env inner-w align)))))
              (etaf-md-children env row)))
           rows)))
    (etaf-doc-table-view
     (list :palette (etaf-md-env-palette env)
           :hover-p (etaf-md--hover-p env)
           :hairline (etaf-md--hairline env)
           :header-rule (list '(px 1) 'solid border-col)
           :style 'grid
           :columns columns
           :rows data-rows
           :header-count 1
           :width (etaf-md-available-width env)
           :sortable (etaf-md-attr env :sortable)
           :sort-col (car-safe sort-state)
           :sort-dir (cdr-safe sort-state)
           :on-sort (lambda (col dir)
                      (etaf-md-set-block-state env :sort (when dir (cons col dir))))
           :title (etaf-md-attr env :title)
           :copy (etaf-md-attr env :copy)
           :highlight-rows (etaf-doc-table-parse-int-list (etaf-md-attr env :highlight-rows))
           :highlight-columns (etaf-doc-table-parse-int-list (etaf-md-attr env :highlight-columns))
           :highlight-cells (etaf-doc-table-parse-cell-coords (etaf-md-attr env :highlight-cells))
           :highlight-fg (etaf-md-accent env (etaf-md-attr env :highlight))
           :table-align (etaf-md-attr env :align)
           :text-align (etaf-md-attr env :text-align)
           :header-bg (etaf-md-surface env (etaf-md-attr env :header-background))
           :stripe-bg (etaf-md-surface env (etaf-md-attr env :stripe-background))
           :background (etaf-md-surface env (etaf-md-attr env :background))
           :margin-top (etaf-doc-ctx-vertical-length (etaf-md-attr env :margin-top))
           :margin-bottom (etaf-doc-ctx-vertical-length (etaf-md-attr env :margin-bottom))))))

(etaf-md--define-shipped 'table
  :name "table"
  :summary "带标题、排序与行列高亮的表格"
  :attrs '((title             :type string  :doc "表格上方一行标题")
           (highlight-rows    :type string  :doc "高亮的行号，空格分隔")
           (highlight-columns :type string  :doc "高亮的列号，空格分隔")
           (highlight-cells   :type string  :doc "高亮的单元格，写成 行:列，空格分隔")
           (align             :type enum :one-of (left center right)
                              :doc "整张表的对齐，盖过 text-align")
           (copy              :type boolean :default nil :doc "在标题下画一个复制整表的一行")
           (sortable          :type boolean :default nil :doc "允许点击表头按列排序")
           (highlight         :type accent  :default warning :doc "高亮用哪个强调值")
           (background        :type surface :default page :doc "表格底色")
           (color             :type color   :default "foreground" :doc "表格文字色")
           (header-background :type surface :default table-header :doc "表头底")
           (stripe-background :type surface :default table-stripe :doc "条纹底")
           (text-align        :type align   :default start :doc "单元格文字位置")
           (margin-top        :type length  :default "0ch" :doc "与上一块的距离")
           (margin-bottom     :type length  :default "0ch" :doc "与下一块的距离"))
  :accepts '((table-block :attrs nil))
  :view (lambda (env)
          (let* ((table-node (car (etaf-md-children env)))
                 (rows (and table-node (etaf-md-children env table-node))))
            (if (null rows)
                (etaf-md--child-view env table-node)
              (etaf-md--table-view env rows)))))

;;; ---------------------------------------------------------------------------
;;; Text block schema stubs
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'list :summary "列表；子节点是它的每一项")
(etaf-md--define-shipped 'list-item
  :summary "列表的一项，容器可读它的行文字与层级"
  :derived '((text  :type string :doc "这一项的纯文本")
             (depth :type number :integer t :doc "从零开始的嵌套层数")))
(etaf-md--define-shipped 'table-block :summary "表格块；子节点是它的每一行")
(etaf-md--define-shipped 'table-row
  :summary "表格的一行；子节点是它的单元格"
  :derived '((header :type boolean :doc "是不是表头行")))
(etaf-md--define-shipped 'cell
  :summary "表格的一个单元格，容器可读它的文字与对齐"
  :derived '((text  :type string :doc "单元格的纯文本")
             (align :type align  :doc "这一列的对齐")))
(etaf-md--define-shipped 'code-block
  :summary "围栏代码；语言名供代码标签页取用"
  :derived '((language :type string :doc "围栏的语言名")))

(require 'etaf-md-components)
(require 'etaf-md-widgets)
(etaf-md-load-node-directory)

(provide 'etaf-md-nodes)
;;; etaf-md-nodes.el ends here
