;;; etaf-org-widgets.el --- Org-exclusive L1 superpower widgets -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers Org-exclusive living-document widgets (`org-query', `kanban',
;; `clock-summary', `transclude', `backlinks').  All 50 shared containers and
;; living-document widgets live in `etaf-doc-catalog' via `etaf-org-nodes'.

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

(defun etaf-org-widgets--status-pill (env text variant)
  "Return a subtle soft-tinted status pill (no outer border)."
  (etaf-doc-widget-status-badge (etaf-org-env-palette env) text variant))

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

(defun etaf-org-widgets--kanban-card-meta (env pri dl overdue)
  "Render priority/deadline metadata row for a Kanban card in ENV."
  (when (or pri dl)
    (let ((short-dl (when dl
                      (if (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" dl)
                          (match-string 1 dl)
                        dl))))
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
              (when short-dl
                (etaf-node 'text
                           (list :color (if overdue
                                            (etaf-org-accent env 'danger)
                                          (etaf-org--muted env)))
                           (list (if overdue
                                     (concat "逾期 " short-dl)
                                   short-dl))))))))))

(defun etaf-org-widgets--render-kanban-card (env session row)
  "Render one Kanban task card for ROW in ENV and SESSION."
  (etaf-node
   'column
   (list :width 'stretch :item-gap '(lh 0)
         :background-color (etaf-org--env-color env :bg)
         :border (etaf-org--hairline env)
         :padding '((lh 0) (ch 1)))
   (delq nil
         (list
          (etaf-node 'box '(:width stretch :wrap-mode word)
                     (list (etaf-org--leaf-button
                            env (or (plist-get row :title) "")
                            (lambda () (etaf-org-widgets--jump-query-row session row))
                            :color (etaf-org--env-color env :ink) :bold t
                            :help "跳到此任务")))
          (etaf-org-widgets--kanban-card-meta
           env (plist-get row :priority) (plist-get row :deadline)
           (plist-get row :overdue))))))

(defun etaf-org-widgets--render-kanban-lane (env session bucket per-row)
  "Render one Kanban lane for `(NAME . ITEMS)' BUCKET in ENV."
  (let* ((cname (car bucket))
         (items (cdr bucket))
         (accent (cond ((member (upcase cname) '("DONE" "CLOSED")) 'success)
                       ((member (upcase cname) '("NEXT" "DOING" "STARTED")) 'primary)
                       ((member (upcase cname) '("WAIT" "HOLD")) 'neutral)
                       (t 'warning)))
         (accent-col (etaf-org-accent env accent)))
    (etaf-node
     'column
     (append (list :width 'stretch :item-gap '(lh 1)
                   :background-color (etaf-org-surface env 'raised)
                   :border-left (etaf-org--hairline env)
                   :border-right (etaf-org--hairline env)
                   :border-bottom (etaf-org--hairline env)
                   :border-top (list '(px 1) 'solid accent-col)
                   :padding '((lh 1) (ch 1)))
             (when (> per-row 1)
               '(:flex-basis (ch 0) :flex-grow 1 :min-width (ch 0))))
     (cons
      (etaf-node 'flex (list :width 'stretch :align-items 'center
                             :justify-content 'space-between
                             :padding-bottom '(lh 0))
                 (list (etaf-node 'text (list :color accent-col :font-weight 'bold)
                                  (list cname))
                       (etaf-node 'text (list :color (etaf-org--muted env))
                                  (list (format "%d" (length items))))))
      (if items
          (mapcar (lambda (r)
                    (etaf-org-widgets--render-kanban-card env session r))
                  items)
        (list (etaf-node 'text
                         (list :color (etaf-org--env-color env :faint))
                         '("（空）"))))))))

(defun etaf-org-widgets--render-kanban-columns (env session rows col-names title)
  "Render ROWS grouped into responsive Kanban lanes (min 22ch per lane)."
  (let* ((avail (etaf-org-available-width env))
         (n (max 1 (length col-names)))
         (per-row (max 1 (min n (floor (/ (+ avail 2) 24)))))
         (buckets (mapcar (lambda (name)
                            (cons name
                                  (cl-remove-if-not
                                   (lambda (r)
                                     (equal (upcase (or (plist-get r :todo) ""))
                                            (upcase name)))
                                   rows)))
                          col-names))
         (lane-views (mapcar (lambda (b)
                               (etaf-org-widgets--render-kanban-lane
                                env session b per-row))
                             buckets))
         (lane-rows (seq-partition lane-views per-row)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (delq nil
           (cons
            (when title
              (etaf-node 'text (list :font-weight 'bold) (list title)))
            (mapcar (lambda (chunk)
                      (if (= (length chunk) 1)
                          (car chunk)
                        (etaf-node 'flex
                                   (list :width 'stretch :column-gap '(ch 2)
                                         :align-items 'stretch)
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
                  (cond ((equal pri "A") 'danger)
                        ((equal pri "B") 'warning)
                        (t 'neutral))))
               (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1 :wrap-mode word)
                          (list title-btn))
               (when date-str
                 (etaf-node 'text
                            (list :color (if overdue (etaf-org-accent env 'danger) muted))
                            (list (if overdue (concat "逾期 " date-str) date-str))))))))
      ('timeline
       (let ((bar-col (if overdue
                          (etaf-org-accent env 'danger)
                        (etaf-org-accent env 'primary))))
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
                         (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1 :wrap-mode word)
                                    (list title-btn))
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
                  (cond ((equal pri "A") 'danger)
                        ((equal pri "B") 'warning)
                        (t 'neutral))))
               (etaf-node 'box '(:flex-basis (ch 0) :flex-grow 1 :wrap-mode word)
                          (list title-btn))
               (when date-str
                 (etaf-node 'text
                            (list :color (if overdue (etaf-org-accent env 'danger) muted))
                            (list (if overdue (concat "逾期 " date-str) date-str))))
               (when tags
                 (etaf-node 'text (list :color faint)
                            (list (concat ":" (string-join tags ":") ":")))))))))))

(defun etaf-org-widgets--view-org-query (env)
  "Render `org-query' widget in ENV."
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
             (split-string (or (etaf-org-attr env :columns) "TODO,NEXT,WAIT,DONE")
                           "[, \t]+" t)
             title))
           ((null rows)
            (etaf-node 'text (list :color muted)
                       (list (format "%s：无匹配条目" title))))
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
               (cons
                (etaf-node 'flex
                           (list :width 'stretch :align-items 'center
                                 :padding-bottom '(lh 1))
                           (list (etaf-node 'text (list :font-weight 'bold) (list title))
                                 (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                                 (etaf-node 'text (list :color muted)
                                            (list (format "共 %d 条" (length ordered))))))
                (cl-loop for r in ordered for idx from 0
                         collect (etaf-org-widgets--query-row-view
                                  env session r idx mode)))))))))))

(etaf-org--define-shipped 'org-query
  :name "org-query"
  :summary "Org 原生活任务/笔记查询视图（书刊无框列表，支持 table/list/timeline/kanban）"
  :attrs '((scope :type enum :one-of (file subtree workspace) :default file :doc "查询范围")
           (todo :type string :doc "过滤 TODO 关键词（逗号分隔）")
           (tags :type string :doc "过滤标签（支持 -tag 排除）")
           (priority :type string :doc "过滤优先级如 A,B")
           (where :type string :doc "属性等值过滤如 OWNER=我")
           (sort :type enum :one-of (none deadline scheduled priority title)
                 :default none :doc "排序字段")
           (view :type enum :one-of (table list timeline kanban)
                 :default table :doc "呈现形态")
           (columns :type string :default "TODO,NEXT,WAIT,DONE" :doc "kanban 模式栏列表")
           (limit :type number :integer t :default 50 :min 1 :max 200 :doc "最大条数")
           (title :type string :doc "标题"))
  :view #'etaf-org-widgets--view-org-query)

(defun etaf-org-widgets--view-kanban (env)
  "Render `kanban' widget in ENV."
  (let* ((data (plist-get (etaf-org-env-block env) :asset-data))
         (session (etaf-org-env-session env))
         (cols (split-string (or (etaf-org-attr env :columns) "TODO,NEXT,WAIT,DONE")
                             "[, \t]+" t))
         (title (or (etaf-org-attr env :title) "任务看板")))
    (or (etaf-org-widgets--asset-error-view env data "正在构建任务看板…")
        (etaf-org-widgets--render-kanban-columns
         env session (plist-get data :rows) cols title))))

(etaf-org--define-shipped 'kanban
  :name "kanban"
  :summary "Org 原生响应式多栏任务看板（从当前子树、#custom-id 或工作区生成）"
  :attrs '((source :type string :default "subtree" :doc "subtree / file / workspace / #custom-id")
           (columns :type string :default "TODO,NEXT,WAIT,DONE" :doc "看板列状态（逗号分隔）")
           (tags :type string :doc "过滤标签")
           (title :type string :doc "看板标题"))
  :view #'etaf-org-widgets--view-kanban)

(defun etaf-org-widgets--clock-summary-row (pair total mx lw bar-cap accent muted faint)
  "Render one bar row for clock-summary PAIR."
  (let* ((mins (cdr pair))
         (filled (max 1 (min bar-cap (round (* bar-cap (/ (float mins) mx))))))
         (empty (max 0 (- bar-cap filled)))
         (pct (if (> total 0) (round (* 100.0 (/ (float mins) total))) 0)))
    (etaf-node
     'flex (list :width 'stretch :column-gap '(ch 1) :align-items 'center)
     (list
      (etaf-node 'box (list :width (list 'ch lw) :flex-shrink 0 :text-align 'right)
                 (list (etaf-node 'text (list :color muted)
                                  (list (truncate-string-to-width
                                         (car pair) lw nil nil "…")))))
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

(defun etaf-org-widgets--view-clock-summary (env)
  "Render `clock-summary' widget in ENV."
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
     (cons
      (etaf-node 'flex (list :width 'stretch :align-items 'center :padding-bottom '(lh 1))
                 (list (etaf-node 'text (list :font-weight 'bold) (list title))
                       (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                       (etaf-node 'text (list :color accent :font-weight 'bold)
                                  (list (format "总计 %d:%02d" (/ total 60) (% total 60))))))
      (if (null items)
          (list (etaf-node 'text (list :color muted) '("（暂无 CLOCK 工时记录）")))
        (let* ((mx (max 1 (apply #'max 1 (mapcar #'cdr items))))
               (lw (min 22 (max 8 (apply #'max 8
                                         (mapcar (lambda (p) (string-width (car p)))
                                                 items)))))
               (bar-cap (max 10 (min 30 (- avail lw 16)))))
          (mapcar (lambda (pair)
                    (etaf-org-widgets--clock-summary-row
                     pair total mx lw bar-cap accent muted faint))
                  items)))))))

(etaf-org--define-shipped 'clock-summary
  :name "clock-summary"
  :summary "Org LOGBOOK 书刊无框工时统计与占比条形图"
  :attrs '((scope :type enum :one-of (file subtree) :default file :doc "统计范围")
           (group-by :type enum :one-of (section tag) :default section :doc "分组维度")
           (title :type string :default "工时统计" :doc "标题"))
  :view #'etaf-org-widgets--view-clock-summary)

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

(defun etaf-org-widgets--view-transclude (env)
  "Render `transclude' widget in ENV."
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
               (imp (etaf-org-accent env 'important))
               (header
                (unless only-contents
                  (etaf-node
                   'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2))
                   (list (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1
                                               :min-width '(ch 12) :wrap-mode 'word)
                                    (list (etaf-node 'text (list :color imp :font-weight 'bold)
                                                     (list (format "⇄ %s" (or title target))))))
                         (etaf-node 'box (list :flex-shrink 0)
                                    (list (etaf-org--leaf-button
                                           env "跳转源节 ↗"
                                           (lambda ()
                                             (when session (etaf-org--open-target session target)))
                                           :role 'link :color (etaf-org--muted env)
                                           :help target))))))))
          (etaf-node 'column
                     (list :width 'stretch :item-gap '(lh 1)
                           :background-color (etaf-org--env-color env :quote-bg)
                           :border-left (list '(px 3) 'solid imp)
                           :padding '((lh 1) (ch 2)))
                     (delq nil (cons header body-views)))))))

(etaf-org--define-shipped 'transclude
  :name "transclude"
  :summary "L1 只读活嵌入另一篇 Org 文档的指定章节"
  :attrs '((target :type string :required t :doc "目标如 file:arch.org::#invariants")
           (only-contents :type boolean :default nil :doc "仅嵌入正文，不重复标题")
           (minlevel :type number :integer t :min 1 :max 6 :doc "最低层级")
           (lines :type string :doc "行号区间如 1-10")
           (title :type string :doc "覆盖标题"))
  :view #'etaf-org-widgets--view-transclude)

(defun etaf-org-widgets--backlink-row (env hit idx)
  "Render one backlink HIT row at IDX in ENV."
  (let ((file (plist-get hit :file))
        (line (plist-get hit :line))
        (muted (etaf-org--muted env)))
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
                                  (list (or (plist-get hit :context) "")))))))))

(defun etaf-org-widgets--view-backlinks (env)
  "Render `backlinks' widget in ENV."
  (let ((data (plist-get (etaf-org-env-block env) :asset-data))
        (title (or (etaf-org-attr env :title) "反向链接"))
        (muted (etaf-org--muted env)))
    (or (etaf-org-widgets--asset-error-view env data "正在扫描反向链接…")
        (let ((links (plist-get data :links)))
          (etaf-node
           'column (list :width 'stretch :item-gap '(lh 0))
           (cons
            (etaf-node 'flex (list :width 'stretch :align-items 'center :padding-bottom '(lh 1))
                       (list (etaf-node 'text (list :font-weight 'bold) (list title))
                             (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                             (etaf-node 'text (list :color muted)
                                        (list (format "%d 处引用" (length links))))))
            (if (null links)
                (list (etaf-node 'text (list :color muted) '("（工作区内未发现反向链接）")))
              (cl-loop for hit in links for idx from 0
                       collect (etaf-org-widgets--backlink-row env hit idx)))))))))

(etaf-org--define-shipped 'backlinks
  :name "backlinks"
  :summary "L1 异步工作区反向链接面板（书刊无框清单）"
  :attrs '((scope :type enum :one-of (workspace) :default workspace :doc "扫描范围")
           (limit :type number :integer t :default 20 :min 1 :max 100 :doc "最大条数")
           (title :type string :default "反向链接" :doc "标题"))
  :view #'etaf-org-widgets--view-backlinks)

(provide 'etaf-org-widgets)
;;; etaf-org-widgets.el ends here
