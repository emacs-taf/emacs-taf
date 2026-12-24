;;; etaf-doc-catalog-containers.el --- Standard shared container catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the 36 shared layout, chrome, collection, interactive and
;; site-showcase container schemas (`box', `card', `columns', 7 callouts,
;; `details', 4 alignments, `window', `panel', `form', `log', `statusbar',
;; `steps', `timeline', `stats', `field', `file-tree', `chat', `tabs',
;; `code-tabs', `tab-panel', `accordion', `swiper', `code-tree', `home-box',
;; `link-card', `image-card', `qrcode') into an `etaf-doc-registry'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-qrcode)
(require 'etaf-doc-ctx)
(require 'etaf-doc-registry)
(require 'etaf-doc-nodes-layout)
(require 'etaf-doc-nodes-collections)
(require 'etaf-doc-nodes-interactive)
(require 'etaf-doc-catalog-base)

;;; ---------------------------------------------------------------------------
;;; Top-level view helpers (keeps S-exp depth shallow and functions compact)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-catalog--view-steps (registry hooks env)
  "Render `steps' container for ENV using REGISTRY and HOOKS."
  (pcase-let ((`(,ctx . ,raw)
               (etaf-doc-catalog--ensure-ctx registry hooks env)))
    (let* ((kids (etaf-doc-ctx-children ctx))
           (list-only (and (= 1 (length kids))
                           (eq (etaf-doc-catalog--child-type (car kids)) 'list)))
           (step-nodes (unless list-only
                         (etaf-doc-catalog--block-children hooks raw ctx 'step)))
           (inner-ctx (etaf-doc-ctx-narrow-by ctx 10))
           (items
            (if (and step-nodes (not list-only))
                (seq-map-indexed
                 (lambda (st idx)
                   (list :key idx
                         :label (or (etaf-doc-ctx-attr ctx :title st)
                                    (format "步骤 %d" (1+ idx)))
                         :content (lambda ()
                                    (etaf-doc-ctx-child-view inner-ctx st))))
                 step-nodes)
              (seq-map-indexed
               (lambda (txt idx) (list :key idx :label txt))
               (etaf-doc-catalog--list-items hooks raw ctx)))))
      (etaf-doc-node-steps-view ctx items))))

(defun etaf-doc-catalog--view-tabs (registry hooks code-p edge-p env)
  "Render `tabs', `code-tabs' or `tab-panel' for ENV."
  (pcase-let ((`(,ctx . ,raw)
               (etaf-doc-catalog--ensure-ctx registry hooks env)))
    (let ((lbl-fn (plist-get hooks :tab-label-fn))
          (code-body-fn (plist-get hooks :code-tab-body-fn)))
      (etaf-doc-node-tabs-view
       ctx (etaf-doc-ctx-children ctx)
       (list :flush-body code-p
             :edge-p edge-p
             :margin-top (when edge-p
                           (etaf-doc-ctx-vertical-length
                            (etaf-doc-ctx-attr ctx :margin-top)))
             :label-fn
             (lambda (tb idx count)
               (if (functionp lbl-fn)
                   (funcall lbl-fn raw ctx tb idx count code-p)
                 (or (etaf-doc-ctx-attr ctx :title tb)
                     (format "标签 %d" (1+ idx)))))
             :body-fn
             (when (and code-p (functionp code-body-fn))
               (lambda (inner-c sel)
                 (funcall code-body-fn raw inner-c sel))))))))

(defun etaf-doc-catalog--view-code-tree (registry hooks org-p env)
  "Render `code-tree' container for ENV."
  (pcase-let ((`(,ctx . ,raw)
               (etaf-doc-catalog--ensure-ctx registry hooks env)))
    (let ((files (if-let* ((fn (plist-get hooks :code-tree-files-fn)))
                     (funcall fn raw ctx)
                   (cl-loop
                    for f in (etaf-doc-ctx-children ctx)
                    for idx from 0
                    collect
                    (let ((file f))
                      (list :path (or (etaf-doc-ctx-attr ctx :title file)
                                      (format "file-%d" (1+ idx)))
                            :lang (etaf-doc-ctx-attr ctx :lang file)
                            :code-view-fn
                            (lambda (w)
                              (etaf-doc-ctx-child-view
                               (etaf-doc-ctx-narrow ctx w) file))))))))
      (etaf-doc-node-code-tree-view
       ctx files (list :default-height (unless org-p 18)
                       :responsive-narrow org-p
                       :header-shows-path org-p)))))

(defun etaf-doc-catalog--resolve-cta (hooks raw ctx)
  "Format CTA string for `home-box' or `link-card' from HOOKS and CTX."
  (let ((href (etaf-doc-ctx-attr ctx :href))
        (cta (etaf-doc-ctx-attr ctx :cta))
        (cta-fn (plist-get hooks :cta-fn)))
    (cond
     ((and href (functionp cta-fn)) (funcall cta-fn raw ctx href cta))
     ((and cta (not (string-empty-p cta))) (format "→ %s" cta))
     (href (format "→ %s" href)))))

;;; ---------------------------------------------------------------------------
;;; 1. Structure & Chrome schemas (20 types)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-catalog--install-structure (registry hooks dialect)
  "Register `box', `card', `columns', 7 callouts, `details' and 4 alignments."
  (let ((org-p (eq dialect 'org)))
    (etaf-doc-registry-define registry 'box :shipped t :name "box"
      :summary "带底色与内边距的容器"
      :attrs '((surface :type surface :default none :doc "外壳底色")
               (accent :type accent :default neutral :doc "左边框强调色")
               (padding :type length :default "2ch" :doc "内边距")
               (text-align :type align :default start :doc "水平对齐")
               (width :type length :doc "自身宽度")
               (id :type string :doc "锚点 ID")
               (empty :type string :doc "空内容占位提示"))
      :view (lambda (env)
              (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
                (etaf-doc-node-box-view
                 ctx (list :use-padding-spec org-p
                           :accent (or (etaf-doc-ctx-attr ctx :accent) 'neutral)
                           :pushed-view (etaf-doc-ctx-state ctx :pushed-view)
                           :id (etaf-doc-ctx-attr ctx :id)
                           :empty (etaf-doc-ctx-attr ctx :empty))))))

    (etaf-doc-registry-define registry 'card :shipped t :name "card"
      :summary "带标题与摘要的卡片"
      :attrs `((title :type string
                      ,@(unless org-p '(:required t :pattern "[^[:space:]]"))
                      :doc "卡片标题")
               (icon :type string :doc "标题图标名")
               (description :type string :doc "标题下摘要")
               (href :type string :doc "整卡跳转链接")
               (accent :type accent :default neutral :doc "强调色")
               (text-align :type align :default start :doc "水平对齐")
               (width :type length :doc "自身宽度")
               (id :type string :doc "锚点 ID"))
      :view (lambda (env)
              (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
                (etaf-doc-node-card-view
                 ctx (list :href-arrow org-p :id (etaf-doc-ctx-attr ctx :id))))))

    (etaf-doc-registry-define registry 'columns :shipped t :name "columns"
      :summary "响应式多栏布局容器"
      :attrs `((columns :type string :default "2" :doc "栏数或轨道串")
               (gap :type length :default "2ch" :doc "栏间距")
               (padding :type length :doc "左右内边距")
               (min-width :type length :default "24ch" :doc "每栏最小宽度")
               (align-items :type enum :one-of (start center end stretch)
                            :default stretch :doc "交叉轴对齐")
               (justify-content :type enum
                                :one-of (start center end between around)
                                :default start :doc "主轴对齐")
               (wrap :type boolean :default nil :doc "放不下时换行")
               (divider :type boolean :default ,(not org-p) :doc "栏间竖线")
               (align-self :type enum :one-of (start center end)
                           :default start :doc "自身水平位置")
               (id :type string :doc "锚点 ID"))
      :accepts '((col :attrs ((grow :type number :default 1 :doc "宽度权重"))))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-columns-view
                 ctx (list :cols (etaf-doc-catalog--block-children
                                  hooks raw ctx 'col)
                           :stretch-flex org-p
                           :id (etaf-doc-ctx-attr ctx :id))))))))

(defun etaf-doc-catalog--install-callouts-and-align (registry hooks dialect)
  "Register 7 callouts, `details' and 4 alignments into REGISTRY."
  (let ((org-p (eq dialect 'org)))
    (dolist (spec '((note primary "提示") (info primary "信息")
                    (tip success "要点") (important important "重要")
                    (warning warning "警告") (caution danger "小心")
                    (danger danger "危险")))
      (let ((type (nth 0 spec))
            (def-acc (nth 1 spec))
            (zh-label (nth 2 spec)))
        (etaf-doc-registry-define registry type :shipped t
          :name (symbol-name type)
          :summary (format "%s提示块" zh-label)
          :attrs `((title :type string :doc "提示块标题")
                   (accent :type accent :default ,def-acc :doc "强调色")
                   (collapsible :type boolean :default nil :doc "允许收起")
                   (open :type boolean :default t :doc "默认展开")
                   (background :type surface :default ,(if org-p 'none 'quote)
                               :doc "底色")
                   (border-left-width :type length :doc "左侧竖条宽度")
                   (id :type string :doc "锚点 ID"))
          :view (lambda (env)
                  (let* ((ctx (car (etaf-doc-catalog--ensure-ctx
                                    registry hooks env)))
                         (bg-w (etaf-doc-ctx-attr ctx :background))
                         (bg (and bg-w (not (eq bg-w 'quote))
                                  (etaf-doc-ctx-surface ctx bg-w))))
                    (etaf-doc-node-callout-view
                     ctx (list :explicit-bg bg
                               :id (etaf-doc-ctx-attr ctx :id))))))))

    (etaf-doc-registry-define registry 'details :shipped t :name "details"
      :summary "可折叠详情区"
      :attrs '((title :type string :doc "收起时的标题")
               (open :type boolean :default nil :doc "默认展开")
               (id :type string :doc "锚点 ID"))
      :view (lambda (env)
              (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
                (etaf-doc-node-details-view
                 ctx (list :id (etaf-doc-ctx-attr ctx :id))))))

    (dolist (type '(left center right justify))
      (let ((align (if (and org-p (eq type 'justify)) 'left type)))
        (etaf-doc-registry-define registry type :shipped t
          :name (symbol-name type)
          :summary (format "块级对齐容器（%s）" type)
          :attrs '((width :type length :doc "宽度"))
          :view (lambda (env)
                  (let ((ctx (car (etaf-doc-catalog--ensure-ctx
                                   registry hooks env))))
                    (etaf-doc-node-align-view
                     ctx align
                     (list :width (etaf-doc-ctx-attr ctx :width))))))))))

(defun etaf-doc-catalog--install-chrome (registry hooks)
  "Register `window', `panel', `form', `log' and `statusbar' into REGISTRY."
  (etaf-doc-registry-define registry 'window :shipped t :name "window"
    :summary "带标题栏的演示窗口"
    :attrs '((title :type string :doc "标题栏文字")
             (height :type length :doc "内容区高度")
             (gap :type length :doc "标题栏与内容间距")
             (no-padding :type boolean :default nil :doc "关闭内边距"))
    :view (lambda (env)
            (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
              (etaf-doc-node-window-view
               ctx (list :gap (etaf-doc-ctx-vertical-length
                               (etaf-doc-ctx-attr ctx :gap))
                         :pad-h 2)))))

  (etaf-doc-registry-define registry 'panel :shipped t :name "panel"
    :summary "顶边嵌标题与状态的面板"
    :attrs '((title :type string :doc "顶边标题")
             (status :type string :doc "顶边右端说明")
             (variant :type enum :one-of (default flat) :default default
                      :doc "面板风格")
             (focus :type boolean :default nil :doc "强调边框")
             (accent :type accent :default neutral :doc "强调色")
             (width :type length :doc "面板宽度")
             (margin-top :type length :default "1lh" :doc "上间距"))
    :view (lambda (env)
            (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
              (etaf-doc-node-panel-view
               ctx (list :margin-top (etaf-doc-ctx-vertical-length
                                      (etaf-doc-ctx-attr ctx :margin-top)))))))

  (etaf-doc-registry-define registry 'form :shipped t :name "form"
    :summary "标签加下划线的键值表单"
    :attrs '((width :type length :doc "表单宽度"))
    :accepts '((list :attrs nil))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (etaf-doc-node-form-view
               ctx (mapcar #'etaf-doc-catalog--split-colon
                           (etaf-doc-catalog--list-items hooks raw ctx))))))

  (etaf-doc-registry-define registry 'log :shipped t :name "log"
    :summary "按级别上色的结构化日志"
    :attrs '((title :type string :doc "日志标题"))
    :accepts '((list :attrs nil))
    :view (lambda (env)
            (pcase-let ((`(,ctx . ,raw)
                         (etaf-doc-catalog--ensure-ctx registry hooks env)))
              (let ((rows (if-let* ((fn (plist-get hooks :log-rows-fn)))
                              (funcall fn raw ctx)
                            (mapcar #'etaf-doc-catalog--parse-log-line
                                    (etaf-doc-catalog--list-items
                                     hooks raw ctx)))))
                (etaf-doc-node-log-view
                 ctx rows (list :title (etaf-doc-ctx-attr ctx :title)))))))

  (etaf-doc-registry-define registry 'statusbar :shipped t :name "statusbar"
    :summary "一行状态栏：模式、按键提示与右端说明"
    :attrs '((mode :type string :doc "当前模式")
             (keys :type string :doc "按键提示")
             (note :type string :doc "右端说明"))
    :view (lambda (env)
            (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
              (etaf-doc-node-statusbar-view
               ctx (etaf-doc-catalog--parse-status-keys
                    (etaf-doc-ctx-attr ctx :keys)))))))

;;; ---------------------------------------------------------------------------
;;; 2. Collections, Interactive & Site Showcase schemas (16 types)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-catalog--install-collections (registry hooks dialect)
  "Register `steps', `timeline', `stats', `field', `file-tree' and `chat'."
  (let ((org-p (eq dialect 'org)))
    (etaf-doc-registry-define registry 'steps :shipped t :name "steps"
      :summary "有序步骤条"
      :attrs '((start :type number :default 1 :integer t :min 0 :doc "起始编号")
               (list-style :type enum :one-of (decimal bullet none)
                           :default decimal :doc "序号样式"))
      :accepts '((step :attrs ((title :type string :required t :doc "步骤标题")))
                 (list :attrs nil))
      :view (lambda (env)
              (etaf-doc-catalog--view-steps registry hooks env)))

    (etaf-doc-registry-define registry 'timeline :shipped t :name "timeline"
      :summary "垂直或水平时间线"
      :attrs '((list-style :type enum :one-of (decimal bullet none)
                           :default bullet :doc "标记样式")
               (start :type number :default 1 :integer t :min 0 :doc "起始序号")
               (orientation :type enum :one-of (vertical horizontal)
                            :default vertical :doc "排版方向")
               (card :type boolean :default nil :doc "卡片化每条事件"))
      :accepts '((event :attrs ((title :type string :required t :doc "标题")
                                (time :type string :doc "时间文字")
                                (status :type enum
                                        :one-of (neutral success warning danger info)
                                        :doc "状态色"))))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-timeline-view
                 ctx (etaf-doc-catalog--block-children hooks raw ctx 'event)
                 (list :card-pad-v (if org-p 1 0))))))

    (etaf-doc-registry-define registry 'stats :shipped t :name "stats"
      :summary "关键数字指标卡片网格"
      :attrs '((columns :type number :default 3 :min 1 :max 6 :integer t
                        :doc "每行指标数")
               (from :type string :doc "绑定具名表格数据源"))
      :child-syntax (if org-p 'markers 'blocks)
      :accepts '((stat :attrs ((title :type string :required t :doc "指标名称")
                               (value :type string :required t :doc "指标数值")
                               (trend :type string :doc "变化趋势")
                               (note :type string :doc "补充说明")
                               (accent :type accent :doc "强调色")
                               (spark :type string :doc "迷你趋势数列"))))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let ((nodes (if-let* ((fn (plist-get hooks :stats-nodes-fn)))
                                 (funcall fn raw ctx)
                               (etaf-doc-catalog--block-children
                                hooks raw ctx 'stat))))
                  (etaf-doc-node-stats-view
                   ctx nodes (list :simple-when-plain (not org-p)))))))))

(defun etaf-doc-catalog--install-collections-ext (registry hooks)
  "Register `field', `file-tree' and `chat' into REGISTRY."
  (etaf-doc-registry-define registry 'field :shipped t :name "field"
      :summary "API 参数卡或书刊风键值字段表"
      :attrs '((name :type string :doc "参数名")
               (type :type string :doc "类型注解")
               (type-link :type string :doc "类型链接")
               (default :type string :doc "默认值")
               (required :type boolean :default nil :doc "必填")
               (deprecated :type string :doc "弃用说明")
               (experimental :type string :doc "实验性说明")
               (enum :type string :doc "可选值")
               (unit :type string :doc "单位")
               (format :type string :doc "格式")
               (constraint :type string :doc "约束")
               (since :type string :doc "引入版本")
               (label-width :type length :doc "名称列宽度")
               (separator :type enum :one-of (colon none)
                          :default colon :doc "分隔符"))
      :accepts '((list :attrs nil))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (if (etaf-doc-ctx-attr ctx :name)
                    (etaf-doc-node-field-card-view ctx)
                  (etaf-doc-node-field-list-view
                   ctx (mapcar #'etaf-doc-catalog--split-colon
                               (etaf-doc-catalog--list-items
                                hooks raw ctx)))))))

  (etaf-doc-registry-define registry 'file-tree :shipped t :name "file-tree"
      :summary "带树线的目录文件树"
      :attrs '((title :type string :doc "树标题")
               (lines :type boolean :default t :doc "绘制树线")
               (collapsible :type boolean :default nil :doc "目录可折叠")
               (clickable :type boolean :default nil :doc "文件可点击")
               (icon :type enum :one-of (simple colored) :doc "图标样式"))
      :accepts '((list :attrs nil))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-file-tree-view
                 ctx (etaf-doc-catalog--default-file-tree hooks raw ctx)
                 (list :on-open-file
                       (lambda (rel)
                         (if-let* ((fn (plist-get hooks :open-rel-file-fn)))
                             (funcall fn raw ctx rel)
                           (etaf-doc-ctx-follow-link ctx rel))))))))

  (etaf-doc-registry-define registry 'chat :shipped t :name "chat"
      :summary "书刊风一问一答对话"
      :attrs '((title :type string :doc "对话标题"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-chat-view
                 ctx (etaf-doc-catalog--default-chat-items hooks raw ctx))))))

(defun etaf-doc-catalog--install-interactive (registry hooks dialect)
  "Register `tabs', `code-tabs', `tab-panel', `accordion', `swiper', `code-tree'."
  (let ((org-p (eq dialect 'org)))
    (etaf-doc-registry-define registry 'tabs :shipped t :name "tabs"
      :summary "可切换标签页容器"
      :attrs '((accent :type accent :default primary :doc "强调色")
               (target :type string :doc "联动目标 ID")
               (id :type string :doc "锚点 ID"))
      :accepts `((tab :attrs ((title :type string
                                     ,@(unless org-p '(:required t))
                                     :doc "标签文字")
                              (selected :type boolean :default nil
                                        :doc "默认选中"))))
      :child-syntax 'markers
      :view (lambda (env)
              (etaf-doc-catalog--view-tabs registry hooks nil nil env)))

    (etaf-doc-registry-define registry 'code-tabs :shipped t :name "code-tabs"
      :summary "单框多语言代码标签页"
      :attrs '((accent :type accent :default primary :doc "强调色"))
      :accepts '((tab :attrs ((title :type string :doc "标签文字")
                              (selected :type boolean :default nil
                                        :doc "默认选中"))))
      :child-syntax 'markers
      :view (lambda (env)
              (etaf-doc-catalog--view-tabs registry hooks t nil env)))

    (etaf-doc-registry-define registry 'tab-panel :shipped t :name "tab-panel"
      :summary "顶边一体化标签面板"
      :attrs '((margin-top :type length :default "1lh" :doc "上间距")
               (width :type length :doc "面板宽度")
               (accent :type accent :default neutral :doc "强调色"))
      :accepts `((tab :attrs ((title :type string
                                     ,@(unless org-p '(:required t))
                                     :doc "标签文字")
                              (selected :type boolean :default nil
                                        :doc "默认选中"))))
      :child-syntax 'markers
      :view (lambda (env)
              (etaf-doc-catalog--view-tabs registry hooks nil t env)))

    (etaf-doc-registry-define registry 'accordion :shipped t :name "accordion"
      :summary "手风琴折叠组"
      :attrs '((expand :type boolean :default nil :doc "全部展开")
               (accordion :type boolean :default t :doc "同时仅开一项"))
      :accepts '((collapse :attrs ((title :type string :required t :doc "标题")
                                   (open :type boolean :default nil
                                         :doc "默认展开")
                                   (index :type number :integer t :min 0
                                          :doc "显示顺序"))))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-accordion-view
                 ctx (etaf-doc-catalog--block-children
                      hooks raw ctx 'collapse)))))

    (etaf-doc-registry-define registry 'swiper :shipped t :name "swiper"
      :summary "分页轮播展示容器"
      :attrs '((accent :type accent :default primary :doc "强调色"))
      :accepts '((slide :attrs ((title :type string :doc "切换条文字")
                                (selected :type boolean :default nil
                                          :doc "默认停留"))))
      :child-syntax 'markers
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let ((slide-fn (plist-get hooks :swiper-slide-fn)))
                  (etaf-doc-node-swiper-view
                   ctx (etaf-doc-ctx-children ctx)
                   (when (functionp slide-fn)
                     (list :slide-body-fn
                           (lambda (ic sl) (funcall slide-fn raw ic sl)))))))))

    (etaf-doc-registry-define registry 'code-tree :shipped t :name "code-tree"
      :summary "左侧文件列表 + 右侧代码面板"
      :attrs '((title :type string :doc "标题")
               (height :type number :integer t :doc "代码区行数"))
      :accepts '((file :attrs ((title :type string :required t
                                      :doc "文件路径"))))
      :child-syntax 'markers
      :view (lambda (env)
              (etaf-doc-catalog--view-code-tree registry hooks org-p env)))))

(defun etaf-doc-catalog--install-showcase (registry hooks dialect)
  "Register `home-box', `link-card', `image-card' and `qrcode' into REGISTRY."
  (let ((org-p (eq dialect 'org)))
    (etaf-doc-registry-define registry 'home-box :shipped t :name "home-box"
      :summary "首屏大块：标题、摘要、行动链接与正文"
      :attrs `((title :type string ,@(when org-p '(:required t)) :doc "主标题")
               (description :type string :doc "副标题摘要")
               (href :type string :doc "行动链接")
               (cta :type string :doc "行动链接文字")
               (accent :type accent :default primary :doc "强调色")
               (background :type surface :default raised :doc "底色"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-home-box-view
                 ctx (list :cta-text
                           (etaf-doc-catalog--resolve-cta hooks raw ctx))))))

    (etaf-doc-registry-define registry 'link-card :shipped t :name "link-card"
      :summary "整块可点的链接卡片"
      :attrs '((href :type string :required t :doc "跳转地址")
               (title :type string :required t :doc "卡片标题")
               (description :type string :doc "摘要说明")
               (cta :type string :doc "自定义链接文字"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (etaf-doc-node-link-card-view
                 ctx (list :cta-text
                           (etaf-doc-catalog--resolve-cta hooks raw ctx)
                           :card-tab-index (if org-p -1 0))))))

    (etaf-doc-registry-define registry 'image-card :shipped t :name "image-card"
      :summary "带图片的展示卡片"
      :attrs `((src :type string :required t :doc "图片路径或 URL")
               (title :type string :doc "图片标题")
               (description :type string :doc "说明文字")
               (href :type string :doc "点击链接")
               (width :type ,(if org-p 'length 'number) :doc "图片或卡片宽度"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let ((opts (when-let* ((fn (plist-get hooks :image-card-fn)))
                              (funcall fn raw ctx))))
                  (etaf-doc-node-image-card-view ctx opts)))))

    (etaf-doc-registry-define registry 'qrcode :shipped t :name "qrcode"
      :summary "把文本画成可扫描的二维码"
      :attrs `((text :type string ,@(unless org-p '(:required t))
                     :doc "编码文本")
               (title :type string :doc "二维码说明"))
      :view (lambda (env)
              (pcase-let ((`(,ctx . ,raw)
                           (etaf-doc-catalog--ensure-ctx registry hooks env)))
                (let ((opts (if-let* ((fn (plist-get hooks :qrcode-fn)))
                                (funcall fn raw ctx)
                              (list :available-p
                                    (etaf-doc-qrcode-available-p)))))
                  (etaf-doc-node-qrcode-view ctx opts)))))))

(defun etaf-doc-catalog--install-containers (registry hooks dialect)
  "Register all 36 shared container schemas into REGISTRY."
  (etaf-doc-catalog--install-structure registry hooks dialect)
  (etaf-doc-catalog--install-callouts-and-align registry hooks dialect)
  (etaf-doc-catalog--install-chrome registry hooks)
  (etaf-doc-catalog--install-collections registry hooks dialect)
  (etaf-doc-catalog--install-collections-ext registry hooks)
  (etaf-doc-catalog--install-interactive registry hooks dialect)
  (etaf-doc-catalog--install-showcase registry hooks dialect))

(defun etaf-doc-catalog--install-child-nodes (registry hooks)
  "Optionally register standalone child block schemas (`col', `step', etc.)."
  (dolist (spec '((col "columns 分栏" ((grow :type number :default 1 :min 0.1)))
                  (step "steps 步骤" ((title :type string :required t)))
                  (event "timeline 事件"
                         ((title :type string :required t)
                          (time :type string)
                          (status :type enum
                                  :one-of (neutral info success warning danger)
                                  :default info)))
                  (collapse "accordion 子块"
                            ((title :type string :required t)
                             (open :type boolean :default nil)
                             (index :type number :integer t :min 0)))))
    (etaf-doc-registry-define registry (nth 0 spec) :shipped t
      :name (symbol-name (nth 0 spec))
      :summary (nth 1 spec)
      :attrs (nth 2 spec)
      :view (lambda (env)
              (let ((ctx (car (etaf-doc-catalog--ensure-ctx
                               registry hooks env))))
                (etaf-doc-ctx-content ctx)))))
  (etaf-doc-registry-define registry 'stat :shipped t :name "stat"
    :summary "stats 四象限指标卡"
    :attrs '((title :type string :required t)
             (value :type string :required t)
             (trend :type string) (note :type string)
             (accent :type accent) (spark :type string))
    :view (lambda (env)
            (let ((ctx (car (etaf-doc-catalog--ensure-ctx registry hooks env))))
              (etaf-doc-node-stat-card-view ctx (etaf-doc-ctx-node ctx))))))

(provide 'etaf-doc-catalog-containers)
;;; etaf-doc-catalog-containers.el ends here
