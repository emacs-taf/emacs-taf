;;; etaf-org-nodes.el --- Collection, interactive & showcase Org containers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers L0 collection (`steps', `timeline', `stats', `field', `file-tree',
;; `chat'), interactive (`tabs', `code-tabs', `collapse', `accordion', `swiper',
;; `code-tree'), and showcase (`home-box', `link-card', `image-card', `qrcode')
;; containers for `etaf-org'.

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
(require 'etaf-org-nodes-core)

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
                               (let ((rest-start (match-end 0)))
                                 (cons (string-trim (substring txt 0 sp))
                                       (string-trim (substring txt rest-start))))
                             (cons (string-trim txt) ""))))
                       (etaf-org-nodes--list-items-of env)))))))

(defun etaf-org-nodes--file-tree-parse (raw)
  "Parse indented RAW lines into a forest of `(:text STR :children LIST)'."
  (let ((entries nil))
    (dolist (line (split-string (or raw "") "\n" t))
      (when (string-match "\\`\\([ \t]*\\)\\(?:[-+*][ \t]+\\)?\\(.*\\)\\'" line)
        (let* ((raw-ws (match-string 1 line))
               (raw-body (match-string 2 line))
               (ws (replace-regexp-in-string "\t" "  " raw-ws))
               (body (string-trim raw-body)))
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
