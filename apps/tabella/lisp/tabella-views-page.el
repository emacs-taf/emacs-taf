;;; tabella-views-page.el --- Notion-style Page & inline property views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reusable editorial Page view shared across Full Page, Side Peek, and Center
;; Peek: clean document heading typography, framed borderless-pill property
;; panel, `etaf-doc' Markdown rendering with live checkbox write-back,
;; child-page and backlink navigation cards, and `a' block-insert modal.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'tabella-theme)
(require 'tabella-schema)
(require 'tabella-frontmatter)
(require 'tabella-model)

;;; ---------------------------------------------------------------------------
;;; Shared Visual Primitives (Trimmed Pills, Hairlines, Clipping)
;;; ---------------------------------------------------------------------------

(defun tabella-views-clip (text max-cols)
  "Clip TEXT to fit within MAX-COLS display columns, adding `…' when truncated."
  (let* ((s (or text ""))
         (limit (max 4 (or max-cols 20))))
    (if (<= (string-width s) limit)
        s
      (let ((acc "")
            (w 0)
            (target (max 1 (- limit 1)))
            (i 0)
            (len (length s)))
        (while (and (< i len) (< w target))
          (let* ((ch (aref s i))
                 (cw (char-width ch)))
            (when (<= (+ w cw) target)
              (setq acc (concat acc (char-to-string ch))
                    w (+ w cw))))
          (setq i (1+ i)))
        (concat acc "…")))))

(defun tabella-views-border (role &optional mode)
  "Return a crisp 1px solid border spec using semantic colour ROLE."
  (list '(px 1) 'solid (tabella-color role mode)))

(defun tabella-views-pill
    (label tone &optional mode dot-p on-press active-p trim-bg bordered-p)
  "Render a compact 1-line modern semantic badge pill.
When BORDERED-P is nil, a 1px top/bottom trim matching TRIM-BG prevents pills
on consecutive rows from welding vertically."
  (let* ((tc (tabella-tone-colors tone mode))
         (fg (plist-get tc :fg))
         (bg (plist-get tc :bg))
         (bd (when bordered-p
               (list '(px 1) 'solid (if active-p (tabella-color :accent mode)
                                      (plist-get tc :border)))))
         (trim-edge (unless bd
                      (list '(px 1) 'solid (or trim-bg (tabella-color :canvas-bg mode)))))
         (txt (if dot-p (concat "● " label) label)))
    (etaf-node
     'box
     (append
      (list :flex-shrink 0 :height '(lh 1)
            :padding '((lh 0) (ch 1))
            :background-color bg
            :border bd
            :border-top (unless bd trim-edge)
            :border-bottom (unless bd trim-edge)
            :color fg
            :font-weight (if active-p 'bold 'normal))
      (when on-press
        (list :role 'button :tab-index 0 :pointer 'hand :on-press on-press)))
     (list (etaf-node 'text nil (list txt))))))

(defun tabella-views-hrule (&optional role mode)
  "Render a crisp single-line vertically centered horizontal hairline."
  (etaf-node 'box
             (list :width 'stretch :min-width '(ch 0) :height '(lh 1)
                   :flex-shrink 0 :overflow 'hidden :wrap-mode 'none
                   :color (tabella-color (or role :line-soft) mode))
             (list (etaf-node 'text nil (list (make-string 240 ?─))))))

;;; ---------------------------------------------------------------------------
;;; Task Checkbox Offset Resolver for Live `etaf-doc' Write-Back
;;; ---------------------------------------------------------------------------

(defun tabella-views--task-index (blocks target-block item-index)
  "Compute 0-based global task checkbox index across BLOCKS.
TARGET-BLOCK is the list AST node and ITEM-INDEX is 1-based inside it."
  (let ((acc 0)
        (found nil))
    (cl-labels
        ((walk (nodes)
           (dolist (blk nodes)
             (unless found
               (when (eq blk target-block)
                 (let ((items (plist-get blk :items))
                       (k 0))
                   (cl-loop for it in items for idx from 1 do
                            (when (and (< idx item-index) (plist-get it :task))
                              (setq k (1+ k))))
                   (setq acc (+ acc k)
                         found t)))
               (unless found
                 (when (eq (plist-get blk :type) 'list)
                   (dolist (it (plist-get blk :items))
                     (when (plist-get it :task)
                       (setq acc (1+ acc)))
                     (when-let* ((sub (plist-get it :children)))
                       (walk sub))))
                 (when-let* ((children (plist-get blk :children)))
                   (walk children)))))))
      (walk blocks))
    acc))

;;; ---------------------------------------------------------------------------
;;; Inline Framed Two-Column Property Panel
;;; ---------------------------------------------------------------------------

(defun tabella-views--prop-checkbox-node (checked record-id key mode on-toggle)
  "Render checkbox property toggle for RECORD-ID and KEY."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
         :role 'button :tab-index 0 :pointer 'hand
         :help-echo "点击切换完成状态"
         :on-press (lambda () (when on-toggle (funcall on-toggle record-id key))))
   (list
    (etaf-node 'box
               (list :color (if checked (tabella-color :ok mode)
                              (tabella-color :ink-3 mode))
                     :font-weight 'bold)
               (list (etaf-node 'text nil (list (if checked "[✓]" "[ ]")))))
    (etaf-node 'box
               (list :color (if checked (tabella-color :ink-1 mode)
                              (tabella-color :ink-3 mode)))
               (list (etaf-node 'text nil (list (if checked "已完成" "未完成"))))))))

(defun tabella-views--prop-value-node (prop val mode record-id panel-bg actions)
  "Render value cell for PROP with VAL inside Page/Peek property panel."
  (let* ((key (alist-get 'key prop))
         (type (alist-get 'type prop))
         (on-edit (plist-get actions :on-edit-prop))
         (on-toggle (plist-get actions :on-toggle-check))
         (edit-fn (lambda () (when on-edit (funcall on-edit record-id key)))))
    (pcase type
      ("status"
       (let* ((name (or (and (stringp val) val) "Todo"))
              (tone (tabella-schema-option-tone prop name)))
         (etaf-node
          'flex (list :flex-direction 'row :align-items 'center :width 'stretch)
          (list (tabella-views-pill name tone mode t edit-fn nil panel-bg nil)
                (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)))))
      ("select"
       (if (and (stringp val) (not (string-empty-p val)))
           (let ((tone (tabella-schema-option-tone prop val)))
             (etaf-node
              'flex (list :flex-direction 'row :align-items 'center :width 'stretch)
              (list (tabella-views-pill val tone mode nil edit-fn nil panel-bg nil)
                    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))))
         (etaf-node 'box
                    (list :role 'button :tab-index 0 :pointer 'hand
                          :color (tabella-color :ink-3 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo "点击选择" :on-press edit-fn)
                    (list (etaf-node 'text nil (list "未设置"))))))
      ("multi_select"
       (if (and (listp val) val)
           (etaf-node
            'flex
            (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                  :width 'stretch :role 'button :tab-index 0 :pointer 'hand
                  :help-echo "点击编辑标签" :on-press edit-fn)
            (append
             (mapcar (lambda (tag)
                       (tabella-views-pill
                        tag (tabella-schema-option-tone prop tag)
                        mode nil nil nil panel-bg nil))
                     val)
             (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))))
         (etaf-node 'box
                    (list :role 'button :tab-index 0 :pointer 'hand
                          :color (tabella-color :ink-3 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo "点击添加标签" :on-press edit-fn)
                    (list (etaf-node 'text nil (list "添加标签"))))))
      ("checkbox"
       (tabella-views--prop-checkbox-node (eq val t) record-id key mode on-toggle))
      (_
       (let ((display (cond
                       ((null val) "未填写")
                       ((numberp val) (number-to-string val))
                       ((stringp val) (if (string-empty-p val) "未填写" val))
                       (t (format "%s" val)))))
         (etaf-node 'box
                    (list :role 'button :tab-index 0 :pointer 'hand
                          :color (if (equal display "未填写")
                                     (tabella-color :ink-3 mode)
                                   (tabella-color :ink-1 mode))
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo "点击编辑" :on-press edit-fn)
                    (list (etaf-node 'text nil (list display)))))))))

(defun tabella-views--schema-prop-row (prop vals record-id panel-bg mode actions)
  "Render one two-column schema property row inside the property panel."
  (let* ((key (alist-get 'key prop))
         (name (or (alist-get 'name prop) key))
         (icon (tabella-schema-type-icon (alist-get 'type prop)))
         (val (alist-get (intern key) vals)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :min-height '(lh 1)
           :padding '((lh 0) (ch 0)) :gap '((lh 0) (ch 2)))
     (list
      (etaf-node 'box
                 (list :width '(ch 14) :flex-shrink 0
                       :color (tabella-color :ink-3 mode))
                 (list (etaf-node 'text nil (list (format "%s %s" icon name)))))
      (etaf-node 'flex
                 (list :flex-direction 'row :align-items 'center
                       :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
                 (list (tabella-views--prop-value-node
                        prop val mode record-id panel-bg actions)))))))

(defun tabella-views--raw-prop-row (pair mode)
  "Render one plain frontmatter key-value PAIR row."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center
         :width 'stretch :min-height '(lh 1) :gap '((lh 0) (ch 2)))
   (list
    (etaf-node 'box
               (list :width '(ch 14) :flex-shrink 0
                     :color (tabella-color :ink-3 mode))
               (list (etaf-node 'text nil (list (format "≡ %s" (car pair))))))
    (etaf-node 'box
               (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                     :color (tabella-color :ink-1 mode))
               (list (etaf-node 'text nil (list (format "%s" (or (cdr pair) "")))))))))

(defun tabella-views--inline-properties (base record page mode actions)
  "Render a calm, framed two-column property panel under the page title."
  (let* ((record-id (or (and record (plist-get record :id))
                        (and page (plist-get page :id))))
         (vals (or (and record (plist-get record :values))
                   (and page (plist-get page :props))))
         (props (when base
                  (seq-remove (lambda (pr) (equal (alist-get 'key pr) "title"))
                              (tabella-schema-properties base))))
         (panel-bg (tabella-color :header-bg mode))
         (on-add-prop (plist-get actions :on-add-prop)))
    (when (or props vals)
      (etaf-node
       'column
       (list :width 'stretch :item-gap '(lh 0)
             :padding '((lh 1) (ch 2))
             :background-color panel-bg
             :border (tabella-views-border :line-soft mode))
       (append
        (if props
            (mapcar (lambda (prop)
                      (tabella-views--schema-prop-row
                       prop vals record-id panel-bg mode actions))
                    props)
          (mapcar (lambda (pair) (tabella-views--raw-prop-row pair mode)) vals))
        (when (and base on-add-prop)
          (list
           (etaf-node 'box
                      (list :padding-top '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                            :color (tabella-color :ink-3 mode)
                            :hover-style (list :color (tabella-color :accent mode))
                            :help-echo "为此数据表新增属性列"
                            :on-press (lambda () (funcall on-add-prop (alist-get 'id base))))
                      (list (etaf-node 'text nil (list "+ 添加属性")))))))))))

;;; ---------------------------------------------------------------------------
;;; Shared Editorial Page View (Full Page / Side Peek / Center Peek)
;;; ---------------------------------------------------------------------------

(defun tabella-views--nav-card (icon title badge mode on-press)
  "Render one refined clickable page/backlink card."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1)
         :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
         :background-color (tabella-color :header-bg mode)
         :border (tabella-views-border :line-soft mode)
         :hover-style (list :background-color (tabella-color :hover mode))
         :role 'button :tab-index 0 :pointer 'hand
         :on-press on-press)
   (list
    (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :accent mode))
               (list (etaf-node 'text nil (list icon))))
    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                          :font-weight 'bold :color (tabella-color :ink-1 mode)
                          :hover-style (list :color (tabella-color :accent mode)))
               (list (etaf-node 'text nil (list title))))
    (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
               (list (etaf-node 'text nil (list badge)))))))

(defun tabella-views--page-action-strip (icon entity-id compact-p mode actions)
  "Render top page action strip (+ Insert Block, Edit Source, Split Preview)."
  (let ((on-block-menu (plist-get actions :on-open-block-menu))
        (on-edit-source (plist-get actions :on-edit-source))
        (on-split (plist-get actions :on-toggle-split)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 2))
           :width 'stretch :padding '((lh 1) (ch 0) (lh 0) (ch 0)))
     (delq
      nil
      (list
       (etaf-node 'box (list :color (tabella-color :accent mode) :font-weight 'bold)
                  (list (etaf-node 'text nil (list icon))))
       (etaf-node 'box
                  (list :role 'button :tab-index 0 :pointer 'hand
                        :color (tabella-color :ink-3 mode)
                        :hover-style (list :color (tabella-color :accent mode))
                        :help-echo "插入 Markdown 内容块（快捷键 a）"
                        :on-press (lambda () (when on-block-menu (funcall on-block-menu))))
                  (list (etaf-node 'text nil (list "+ 插入块"))))
       (etaf-node 'box
                  (list :role 'button :tab-index 0 :pointer 'hand
                        :color (tabella-color :ink-3 mode)
                        :hover-style (list :color (tabella-color :accent mode))
                        :help-echo "切入原生 Emacs buffer 编辑源码（快捷键 e）"
                        :on-press (lambda () (when on-edit-source (funcall on-edit-source entity-id))))
                  (list (etaf-node 'text nil (list "✎ 编辑源码"))))
       (unless compact-p
         (etaf-node 'box
                    (list :role 'button :tab-index 0 :pointer 'hand
                          :color (tabella-color :ink-3 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo "左右分屏实时联动预览（快捷键 v）"
                          :on-press (lambda () (when on-split (funcall on-split))))
                    (list (etaf-node 'text nil (list "◫ 分屏预览"))))))))))

(defun tabella-views--page-title-block
    (title entity-id editing-title compact-p mode actions)
  "Render document heading or inline title editor for ENTITY-ID."
  (let ((on-title-submit (plist-get actions :on-title-submit))
        (on-title-cancel (plist-get actions :on-title-cancel))
        (on-start-title (plist-get actions :on-start-title)))
    (if editing-title
        (etaf-node
         'box (list :width 'stretch :padding '((lh 1) (ch 0)))
         (list
          (etaf-view
           (etaf-text-input :value title
                            :label "页面标题"
                            :hide-label t
                            :width 'stretch
                            :ref 'tabella-title-input
                            :on-submit (lambda (txt)
                                         (when on-title-submit
                                           (funcall on-title-submit entity-id txt)))
                            :on-cancel (lambda (&optional _t)
                                         (when on-title-cancel
                                           (funcall on-title-cancel)))))))
      (etaf-node
       'box
       (list :width 'stretch
             :padding (if compact-p '((lh 0) (ch 0) (lh 1) (ch 0)) '((lh 1) (ch 0)))
             :role 'button :tab-index 0 :pointer 'hand
             :font-size (if compact-p 1.25 1.55) ; font-size-allow: document-heading
             :font-weight 'bold
             :color (tabella-color :ink-1 mode)
             :help-echo "点击原地修改标题"
             :on-press (lambda () (when on-start-title (funcall on-start-title entity-id))))
       (list (etaf-node 'text nil (list title)))))))

(defun tabella-views--page-links-section (heading pages icon badge mode on-open-page)
  "Render child-pages or backlinks section with HEADING for PAGES."
  (etaf-node
   'column
   (list :width 'stretch :item-gap '(lh 0) :padding '((lh 2) (ch 0) (lh 0) (ch 0)))
   (cons
    (etaf-node 'box (list :color (tabella-color :ink-3 mode) :font-weight 'bold
                          :padding-bottom '(lh 0))
               (list (etaf-node 'text nil
                                (list (format "%s (%d)" heading (length pages))))))
    (mapcar
     (lambda (item)
       (let ((pid (plist-get item :id)))
         (tabella-views--nav-card
          (or icon (plist-get item :icon) "◫")
          (plist-get item :title)
          badge mode
          (lambda () (when on-open-page (funcall on-open-page pid))))))
     pages))))

(defun tabella-views-page-content (model data base compact-p actions)
  "Render Page heading, framed properties, `etaf-doc' body, children, backlinks.
DATA is (:page PG :record REC :body BODY :doc DOC) preloaded by the model."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (pg (plist-get data :page))
         (rec (plist-get data :record))
         (entity-id (or (and pg (plist-get pg :id)) (and rec (plist-get rec :id))))
         (title (or (and pg (plist-get pg :title))
                    (and rec (plist-get rec :title))
                    "Untitled"))
         (icon (or (and pg (plist-get pg :icon)) "◫"))
         (blocks (plist-get (plist-get data :doc) :children))
         (body (or (plist-get data :body) ""))
         (editing-title (equal (etaf-value (plist-get model :editing-title)) entity-id))
         (on-open-link (plist-get actions :on-open-link))
         (on-toggle-task (plist-get actions :on-toggle-page-task))
         (on-block-menu (plist-get actions :on-open-block-menu))
         (on-open-page (plist-get actions :on-open-page))
         (env (list :palette (tabella-palette mode)
                    :line-grid nil
                    :open-link (lambda (url)
                                 (when on-open-link (funcall on-open-link url)))
                    :on-toggle-task
                    (when (and pg on-toggle-task)
                      (lambda (blk _item item-index)
                        (let ((gidx (tabella-views--task-index blocks blk item-index)))
                          (funcall on-toggle-task (plist-get pg :id) gidx))))
                    :features '(:tables t :task-lists t :alerts t
                                :wiki-links t :front-matter t)))
         (body-views (when (consp blocks)
                       (etaf-doc-markdown-view-blocks blocks env)))
         (snap (etaf-value (plist-get model :snapshot)))
         (children (seq-filter
                    (lambda (p) (and (not (plist-get p :archived))
                                     (equal (plist-get p :parent-id) entity-id)))
                    (plist-get snap :pages)))
         (backlinks (when pg (tabella-model-backlinks model (plist-get pg :id)))))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0))
     (delq
      nil
      (list
       (tabella-views--page-action-strip icon entity-id compact-p mode actions)
       (tabella-views--page-title-block
        title entity-id editing-title compact-p mode actions)
       (tabella-views--inline-properties base rec pg mode actions)
       (etaf-node 'box (list :height '(lh 1)) nil)
       (cond
        (body-views
         (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) body-views))
        ((not (string-empty-p (string-trim body)))
         (etaf-node 'box (list :width 'stretch :color (tabella-color :ink-1 mode)
                               :wrap-mode 'word)
                    (list (etaf-node 'text nil (list body)))))
        (t
         (etaf-node
          'box
          (list :width 'stretch :padding '((lh 1) (ch 2))
                :background-color (tabella-color :header-bg mode)
                :border (tabella-views-border :line-soft mode)
                :role 'button :tab-index 0 :pointer 'hand
                :color (tabella-color :ink-3 mode)
                :hover-style (list :color (tabella-color :accent mode))
                :on-press (lambda () (when on-block-menu (funcall on-block-menu))))
          (list (etaf-node 'text nil
                           (list (if (and rec (not pg))
                                     "+ 点击开始撰写正文（自动物化为独立 Markdown 页面）"
                                   "+ 空白页面 · 点击插入内容块，或点击上方「编辑源码」写作")))))))
       (when children
         (tabella-views--page-links-section
          "子页面" children nil "打开 →" mode on-open-page))
       (when backlinks
         (tabella-views--page-links-section
          "反向链接" backlinks "↩" "引用此页 →" mode on-open-page)))))))

;;; ---------------------------------------------------------------------------
;;; Slash-style Block Insert Modal (`a' in Page view)
;;; ---------------------------------------------------------------------------

(defun tabella-views--block-menu-row (item idx mode on-insert)
  "Render one block-insert choice row for ITEM at IDX."
  (let ((kind (nth 0 item))
        (ic (nth 1 item))
        (label (nth 2 item))
        (syntax (nth 3 item)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
           :hover-style (list :background-color (tabella-color :hover mode))
           :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda () (when on-insert (funcall on-insert kind))))
     (list
      (etaf-node 'box (list :width '(ch 2) :flex-shrink 0
                            :color (tabella-color :ink-3 mode))
                 (list (etaf-node 'text nil (list (number-to-string (1+ idx))))))
      (etaf-node 'box (list :width '(ch 4) :flex-shrink 0 :font-weight 'bold
                            :color (tabella-color :accent mode))
                 (list (etaf-node 'text nil (list ic))))
      (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                            :color (tabella-color :ink-1 mode))
                 (list (etaf-node 'text nil (list label))))
      (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
                 (list (etaf-node 'text nil (list syntax))))))))

(defun tabella-views-block-menu (model actions)
  "Render slash-style Markdown block insert modal when active."
  (when (etaf-value (plist-get model :block-menu-open))
    (let* ((mode (etaf-value (plist-get model :theme-mode)))
           (on-insert (plist-get actions :on-insert-block))
           (on-close (plist-get actions :on-close-overlays))
           (items '((heading  "H2"  "二级标题"       "## 标题")
                    (todo     "☑"   "待办任务"       "- [ ] 任务")
                    (callout  "ℹ"   "提示框 Callout" "> [!NOTE]")
                    (toggle   "▸"   "折叠块 Toggle"  ":::details")
                    (code     "</>" "代码块"         "```elisp")
                    (mermaid  "◇"   "Mermaid 图表"   "```mermaid")
                    (divider  "—"   "分割线"         "---")
                    (subpage  "◫"   "新建子页面"     "[[子页面]]"))))
      (etaf-node
       'etaf-ui-dialog
       (list :open t :title "插入内容块" :width '(ch 54)
             :compact t :close-label "取消" :on-close on-close)
       (list
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (cl-mapcar
          (lambda (item idx)
            (tabella-views--block-menu-row item idx mode on-insert))
          items
          (number-sequence 0 (1- (length items))))))))))

(provide 'tabella-views-page)
;;; tabella-views-page.el ends here
