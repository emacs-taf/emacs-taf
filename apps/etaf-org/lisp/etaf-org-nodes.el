;;; etaf-org-nodes.el --- Core Org AST nodes & shared 50-schema catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the 8 core Org AST node schemas (`headline', `src', `table',
;; `quote', `drawer', `planning', `math', `callout') and installs the shared
;; 50-schema container and living-document catalog (plus standalone child block
;; schemas `col', `step', `event', `stat', `collapse') onto
;; `etaf-org--registry' via `etaf-doc-install-standard-catalog'.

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

(etaf-org--define-shipped 'callout
  :summary "通用提示块语义类型"
  :derived '((kind :type string :doc "提示类别"))
  :attrs '((title :type string :doc "标题")
           (accent :type accent :default primary :doc "强调色")
           (collapsible :type boolean :default nil :doc "允许折叠")
           (open :type boolean :default t :doc "默认展开")
           (background :type surface :default none :doc "底色面")
           (border-left-width :type length :default "1ch" :doc "竖条宽"))
  :view (lambda (env)
          (etaf-doc-node-callout-view
           (etaf-org--doc-ctx env)
           (list :default-title "提示" :icon "✎"
                 :accent (or (etaf-org-attr env :accent) 'primary)
                 :explicit-bg (etaf-org-surface env (etaf-org-attr env :background))
                 :border-width (etaf-doc-ctx-border-width
                                (etaf-org-attr env :border-left-width) 3)
                 :padding '((lh 1) (ch 2))))))

;;; ---------------------------------------------------------------------------
;;; 2. Org Dialect Adapters for `etaf-doc-install-standard-catalog'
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

(defun etaf-org-nodes--catalog-list-items (env _ctx)
  "Extract plain-text list item strings for catalog containers in ENV."
  (mapcar #'etaf-org-nodes--item-plain-text (etaf-org-nodes--list-items-of env)))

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

(defun etaf-org-nodes--catalog-block-children (env _ctx want-type)
  "Return child nodes of ENV matching WANT-TYPE for catalog containers."
  (let ((typed (etaf-org-nodes--block-children env want-type)))
    (if (eq want-type 'col)
        (or typed (etaf-org-children env))
      typed)))

(defun etaf-org-nodes--resolve-named-table (env table-name)
  "Look up a parsed Org table named TABLE-NAME in ENV's document."
  (when-let* ((session (etaf-org-env-session env))
              (doc (etaf-org--read session :document))
              (named (plist-get doc :named-blocks))
              (block (and (hash-table-p named) (gethash table-name named)))
              ((eq (plist-get block :type) 'table)))
    block))

(defun etaf-org-nodes--catalog-stats-nodes (env _ctx)
  "Resolve `stats' child nodes from `:from' named Org table or `stat' children."
  (let ((from-name (etaf-org-attr env :from)))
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
      (etaf-org-nodes--block-children env 'stat))))

(defun etaf-org-nodes--catalog-chart-series (env _ctx _kind)
  "Extract `((LABEL . VALUE) ...)' from `:from' Org table or `:values' string."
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
      (etaf-doc-widget-chart-parse-series values-str labels-str)))))

(defun etaf-org-nodes--catalog-log-rows (env _ctx)
  "Parse raw lines of `#+begin_log' in ENV into structured log row plists."
  (let ((raw (or (plist-get (etaf-org-env-block env) :raw-content) "")))
    (cl-loop for line in (split-string raw "\n" t)
             for s = (string-trim line)
             collect
             (cond
              ((string-match
                "\\`\\[\\([^]]+\\)\\][ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" s)
               (list :time (match-string 1 s)
                     :level (upcase (match-string 2 s))
                     :message (match-string 3 s)))
              ((string-match
                "\\`\\([0-9:.-]+\\)[ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" s)
               (list :time (match-string 1 s)
                     :level (upcase (match-string 2 s))
                     :message (match-string 3 s)))
              (t (list :time "" :level "INFO" :message s))))))

(defun etaf-org-nodes--file-tree-item-text (it)
  "Extract raw Org line text for `file-tree' item IT, converting `*bold*'."
  (let* ((first (car (plist-get it :blocks)))
         (raw (or (and first (plist-get first :raw))
                  (etaf-org-nodes--item-plain-text it)))
         (trimmed (string-trim raw)))
    (if (string-match "\\`\\*\\([^*]+\\)\\*\\(.*\\)\\'" trimmed)
        (cons (concat (match-string 1 trimmed)
                      (match-string 2 trimmed))
              t)
      (cons trimmed nil))))

(defun etaf-org-nodes--walk-org-list-tree (items)
  "Convert parsed Org list ITEMS into `etaf-doc-node-file-tree-view' forest."
  (mapcar
   (lambda (it)
     (let* ((pair (etaf-org-nodes--file-tree-item-text it))
            (sub-lists (cl-remove-if-not
                        (lambda (b) (and (listp b) (eq (plist-get b :type) 'list)))
                        (cdr (plist-get it :blocks))))
            (sub-items (cl-mapcan (lambda (l) (copy-sequence (plist-get l :items)))
                                  sub-lists)))
       (list :text (car pair)
             :strong (cdr pair)
             :children (etaf-org-nodes--walk-org-list-tree sub-items))))
   items))

(defun etaf-org-nodes--chat-items (env _ctx)
  "Parse Org `chat' raw content (`#+msg:' and `{name}'/`{.}') into items."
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
                   (clean (string-trim
                           (replace-regexp-in-string ":side[ \t]+\\S-+" "" rest))))
              (setq sender (unless right-p (unless (string-empty-p clean) clean))
                    self-p (and right-p t))))
           ((not (string-empty-p tr)) (push tr buf)))))
      (flush))
    (nreverse items)))

(defun etaf-org-nodes--first-src-block (env &optional node)
  "Return the first `src-block' plist inside NODE (or ENV), or nil."
  (let ((found (cl-find-if
                (lambda (c)
                  (let ((b (if (etaf-org-node-p c) (etaf-org-node-block c) c)))
                    (and (listp b) (eq (plist-get b :type) 'src-block))))
                (etaf-org-children env node))))
    (when found
      (if (etaf-org-node-p found) (etaf-org-node-block found) found))))

(defun etaf-org-nodes--tab-label (env _ctx tb index _count code-p)
  "Return display label for tab node TB at INDEX in ENV."
  (let ((first-src (and code-p (etaf-org-nodes--first-src-block env tb))))
    (or (etaf-org-attr env :title tb)
        (and first-src (plist-get first-src :lang))
        (format "标签 %d" (1+ index)))))

(defun etaf-org-nodes--code-tab-page (env _inner-ctx page)
  "Paint `code-tabs' PAGE flush without a second border or language bar."
  (let* ((cur-env (etaf-org--env-for-node env page))
         (leg (etaf-org-env-legacy-env cur-env)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (delq nil
           (mapcar
            (lambda (child)
              (let ((blk (if (etaf-org-node-p child)
                             (etaf-org-node-block child)
                           child)))
                (if (and (listp blk) (eq (plist-get blk :type) 'src-block))
                    (etaf-org--code-block-view blk leg nil '(:frame nil :header nil))
                  (etaf-org--paint child cur-env))))
            (etaf-org-children cur-env page))))))

(defun etaf-org-nodes--code-tree-files (env _ctx)
  "Build `code-tree' file descriptors from ENV's `#+file:' children."
  (cl-loop for f in (etaf-org-children env)
           for i from 0
           for sb = (etaf-org-nodes--first-src-block env f)
           collect
           (let ((node f) (src-blk sb))
             (list :path (or (etaf-org-attr env :title node)
                             (format "file-%d" (1+ i)))
                   :lang (and src-blk (plist-get src-blk :lang))
                   :code-view-fn
                   (lambda (pane-w)
                     (if src-blk
                         (etaf-org--code-block-view
                          src-blk
                          (etaf-org-env-legacy-env
                           (etaf-org--env-with-width env pane-w))
                          nil '(:frame nil :header nil))
                       (etaf-org-content
                        (etaf-org--env-for-node env node pane-w))))))))

(defun etaf-org-nodes--format-cta (env _ctx href cta)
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

(defun etaf-org-nodes--image-card-opts (env _ctx)
  "Build `etaf-doc-node-image-card-view' options for Org ENV."
  (let* ((block (etaf-org-env-block env))
         (session (etaf-org-env-session env))
         (title (etaf-org-attr env :title))
         (desc (etaf-org-attr env :description))
         (media (plist-get block :image-card-media))
         (local (and (plist-get media :exists) (plist-get media :path)))
         (px (when (and (plist-get media :width) (plist-get media :height))
               (cons (plist-get media :width) (plist-get media :height)))))
    (list :image-path local
          :pixels px
          :cell-metrics (etaf-org--cell-metrics)
          :link-title-p t
          :on-open-image
          (when local
            (lambda (p)
              (when (and session (fboundp 'etaf-org--activate-media))
                (etaf-org--activate-media
                 session 'image p (or title desc) nil)))))))

(defun etaf-org-nodes--qrcode-opts (env _ctx)
  "Build `etaf-doc-node-qrcode-view' options for Org ENV."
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
    (list :image-view img-view
          :available-p (plist-get block :qr-avail)
          :loading-text (format "（二维码生成中：%s）" text)
          :missing-text (format "（需要 qrencode 绘制二维码：%s）" text))))

(defun etaf-org-nodes--diff-lines (env child)
  "Extract raw text lines from `diff' slot CHILD in ENV."
  (let ((src (etaf-org-nodes--first-src-block env child)))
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

(defun etaf-org-nodes--diff-view (env)
  "Render `diff' widget View for `etaf-org-node' children in ENV."
  (let* ((children (etaf-org-children env))
         (before (cl-find 'before children :key #'etaf-org-node-type))
         (after (cl-find 'after children :key #'etaf-org-node-type)))
    (if (not (and before after))
        (etaf-doc-widget-notice
         (etaf-org-env-palette env)
         "diff 需要 #+before: 与 #+after: 两个子块" 'danger)
      (let* ((old-src (etaf-org-nodes--first-src-block env before))
             (new-src (etaf-org-nodes--first-src-block env after))
             (old-lang (and old-src (plist-get old-src :lang)))
             (new-lang (or (and new-src (plist-get new-src :lang)) old-lang)))
        (etaf-doc-widget-diff-view
         (etaf-org--doc-ctx env)
         (list :title (or (etaf-org-attr env :title) "代码变更")
               :old-title (or (etaf-org-attr env :title before) "修改前")
               :new-title (or (etaf-org-attr env :title after) "修改后")
               :old-lines (etaf-org-nodes--diff-lines env before)
               :new-lines (etaf-org-nodes--diff-lines env after)
               :old-lang old-lang
               :new-lang new-lang))))))

(defun etaf-org-nodes--pros-cons-side (env nodes col-w accent)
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
                                  (etaf-node 'text
                                             (list :color fg :font-weight 'bold)
                                             (list ntitle)))
                                (etaf-org-content
                                 (etaf-org--env-for-node env node col-w)))))))
               nodes)))))

(defun etaf-org-nodes--pros-cons-view (env)
  "Render `pros-cons' widget View for `etaf-org-node' children in ENV."
  (let* ((children (etaf-org-children env))
         (pros (cl-remove-if-not
                (lambda (n) (eq (etaf-org-node-type n) 'pro)) children))
         (cons-l (cl-remove-if-not
                  (lambda (n) (eq (etaf-org-node-type n) 'con)) children)))
    (etaf-doc-widget-pros-cons-view
     (etaf-org--doc-ctx env)
     (list :title (etaf-org-attr env :title)
           :has-pro (and pros t)
           :has-con (and cons-l t)
           :pro-title (if (= (length pros) 1)
                          (or (etaf-org-attr env :title (car pros)) "优势")
                        "优势")
           :con-title (if (= (length cons-l) 1)
                          (or (etaf-org-attr env :title (car cons-l)) "局限")
                        "局限")
           :pro-body-fn
           (lambda (w) (etaf-org-nodes--pros-cons-side env pros w 'success))
           :con-body-fn
           (lambda (w) (etaf-org-nodes--pros-cons-side env cons-l w 'danger))))))

(defun etaf-org-nodes--run-spec (env _ctx)
  "Build `etaf-doc-widget-run-view' spec plist for Org ENV."
  (let* ((first-src (etaf-org-nodes--first-src-block env))
         (lang (or (and first-src (plist-get first-src :lang)) "sh"))
         (cmd (string-trim
               (or (and first-src (plist-get first-src :text))
                   (plist-get (etaf-org-env-block env) :raw-content) "")))
         (status (etaf-org-block-state env :status))
         (out (etaf-org-block-state env :output))
         (res (when (or status out)
                (list :status status
                      :exit (etaf-org-block-state env :exit)
                      :duration (etaf-org-block-state env :duration)
                      :lines (when (stringp out) (split-string out "\n"))))))
    (list :title (or (etaf-org-attr env :title) "运行命令")
          :cmd cmd :lang lang :cwd (etaf-org-attr env :cwd)
          :result res
          :disabled-p (null etaf-org-allow-actions)
          :disabled-text "执行已禁用"
          :empty-error "（空命令）")))

;;; ---------------------------------------------------------------------------
;;; 3. Install Shared 50-Schema Catalog (+ Child Block Schemas)
;;; ---------------------------------------------------------------------------

(etaf-doc-install-standard-catalog
 etaf-org--registry
 :dialect 'org
 :include-child-nodes t
 :ctx-fn #'etaf-org--doc-ctx
 :inline-text
 (lambda (node)
   (let ((b (if (etaf-org-node-p node) (etaf-org-node-block node) node)))
     (or (and (listp b) (or (plist-get b :raw-content) (plist-get b :text)))
         "")))
 :list-items-fn #'etaf-org-nodes--catalog-list-items
 :log-rows-fn #'etaf-org-nodes--catalog-log-rows
 :block-children-fn #'etaf-org-nodes--catalog-block-children
 :stats-nodes-fn #'etaf-org-nodes--catalog-stats-nodes
 :chart-series-fn #'etaf-org-nodes--catalog-chart-series
 :file-tree-fn
 (lambda (env _ctx)
   (let ((items (etaf-org-nodes--list-items-of env)))
     (if items
         (etaf-org-nodes--walk-org-list-tree items)
       (let ((raw (or (plist-get (etaf-org-env-block env) :raw-content) "")))
         (mapcar (lambda (l) (list :text (string-trim l) :children nil))
                 (split-string raw "\n" t "[ \t]+"))))))
 :open-rel-file-fn
 (lambda (env _ctx rel-path)
   (etaf-org-follow-link env (concat "file:" rel-path)))
 :chat-items-fn #'etaf-org-nodes--chat-items
 :tab-label-fn #'etaf-org-nodes--tab-label
 :code-tab-body-fn #'etaf-org-nodes--code-tab-page
 :code-tree-files-fn #'etaf-org-nodes--code-tree-files
 :cta-fn #'etaf-org-nodes--format-cta
 :image-card-fn #'etaf-org-nodes--image-card-opts
 :qrcode-fn #'etaf-org-nodes--qrcode-opts
 :demo-source-fn
 (lambda (env _ctx)
   (cons (string-trim (or (plist-get (etaf-org-env-block env) :raw-content) ""))
         "org"))
 :asset-data
 (lambda (env _ctx _kind)
   (plist-get (etaf-org-env-block env) :asset-data))
 :run-spec-fn #'etaf-org-nodes--run-spec)

(defconst etaf-org-nodes--callout-specs
  '((note      . ("提示" primary "✎"))
    (info      . ("信息" primary "ℹ"))
    (tip       . ("要点" success "✓"))
    (important . ("重要" important "★"))
    (warning   . ("警告" warning "▲"))
    (caution   . ("小心" warning "◆"))
    (danger    . ("危险" danger "✕")))
  "Mapping from Org callout type to `(DEFAULT-LABEL ACCENT ICON)'.")

(defun etaf-org-nodes--paint-callout (env)
  "Render Org callouts (`note'..`danger') with localized labels and icons."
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

(defun etaf-org-nodes--install-shipped-view (type fn)
  "Install dialect-shipped view FN for catalog node TYPE in `etaf-org'."
  (let ((def (etaf-doc-registry-set-view etaf-org--registry type fn :replace t)))
    (when-let* ((shipped (plist-get def :shipped)))
      (plist-put shipped :view fn))))

(dolist (entry etaf-org-nodes--callout-specs)
  (etaf-org-nodes--install-shipped-view
   (car entry) #'etaf-org-nodes--paint-callout))
(etaf-org-nodes--install-shipped-view 'diff #'etaf-org-nodes--diff-view)
(etaf-org-nodes--install-shipped-view 'pros-cons #'etaf-org-nodes--pros-cons-view)
(etaf-org--sync-definitions)

(provide 'etaf-org-nodes)
;;; etaf-org-nodes.el ends here
