;;; tabella-views-table.el --- Modern sealed Table view & Database header -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Implements Tabella's modern framed Database Table view: segmented View
;; Switcher, self-explanatory progressive Filter/Sort/Search toolbar, 4-sided
;; sealed table card with flexible Title track, compact floating trimmed pills,
;; direct cell click-to-focus/edit, inline `+ 新建记录' creation, and an aligned
;; 3-family `Calculate' summary footer band.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'tabella-theme)
(require 'tabella-schema)
(require 'tabella-query)
(require 'tabella-views-page)

;;; ---------------------------------------------------------------------------
;;; Shared Database Header (Editorial Title + Segmented Tabs + Clear Toolbar)
;;; ---------------------------------------------------------------------------

(defun tabella-views--toolbar-btn (label active-p mode help on-press)
  "Render one refined toolbar action button with hover tint and tooltip."
  (etaf-node
   'box
   (list :flex-shrink 0 :height '(lh 1)
         :padding '((lh 0) (ch 1))
         :background-color (when active-p (tabella-color :accent-soft mode))
         :color (if active-p (tabella-color :accent mode)
                  (tabella-color :ink-2 mode))
         :font-weight (if active-p 'bold 'normal)
         :hover-style (list :background-color (tabella-color :hover mode)
                            :color (tabella-color :ink-1 mode))
         :help-echo help
         :role 'button :tab-index 0 :pointer 'hand
         :on-press on-press)
   (list (etaf-node 'text nil (list label)))))

(defun tabella-views-db-header (model proj avail-cols actions)
  "Render modern Database heading, segmented View Tabs, and progressive toolbar."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (base (plist-get proj :base))
         (view (plist-get proj :view))
         (vtype (plist-get proj :view-type))
         (views (alist-get 'views base))
         (active-vid (alist-get 'id view))
         (compact-p (< avail-cols 82))
         (filters (alist-get 'rules (alist-get 'filters view)))
         (sorts (alist-get 'sorts view))
         (search (or (etaf-value (plist-get model :search)) ""))
         (search-active (etaf-value (plist-get model :search-active)))
         (gkey (or (alist-get 'group_by view) "status"))
         (gprop (tabella-schema-find-property base gkey))
         (glabel (or (and gprop (alist-get 'name gprop)) gkey))
         (on-switch-view (plist-get actions :on-switch-base-view))
         (on-start-draft (plist-get actions :on-start-draft))
         (on-filter (plist-get actions :on-filter))
         (on-sort (plist-get actions :on-sort))
         (on-group (plist-get actions :on-group-menu))
         (on-search-toggle (plist-get actions :on-search-toggle))
         (on-search-change (plist-get actions :on-search-change))
         (on-clear-filter (plist-get actions :on-clear-filters))
         (on-clear-sort (plist-get actions :on-clear-sorts))
         ;; Unified 1px-bordered segmented switcher (no double-underline clash!)
         (segmented-tabs
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'center :flex-shrink 0
                 :role 'tablist :focus-group 'horizontal
                 :border (tabella-views-border :line mode))
           (cl-mapcar
            (lambda (v idx)
              (let* ((vid (alist-get 'id v))
                     (vname (or (alist-get 'name v) vid))
                     (icon (if (equal (alist-get 'type v) "board") "◫ " "⊞ "))
                     (act (equal vid active-vid)))
                (etaf-node
                 'box
                 (list :flex-shrink 0 :height '(lh 1)
                       :padding '((lh 0) (ch 1))
                       :border-left (when (> idx 0) (tabella-views-border :line-soft mode))
                       :background-color (when act (tabella-color :accent-soft mode))
                       :font-weight (if act 'bold 'normal)
                       :color (if act (tabella-color :accent mode)
                                (tabella-color :ink-2 mode))
                       :hover-style (unless act
                                      (list :background-color (tabella-color :hover mode)
                                            :color (tabella-color :ink-1 mode)))
                       :role 'tab :tab-index 0 :aria-selected (and act t)
                       :pointer (unless act 'hand)
                       :help-echo (format "切换至视图「%s」（M-%d）" vname (1+ idx))
                       :on-press (lambda ()
                                   (when (and on-switch-view (not act))
                                     (funcall on-switch-view vid))))
                 (list (etaf-node 'text nil (list (concat icon vname)))))))
            views
            (number-sequence 0 (1- (length views))))))
         (toolbar-links
          (delq
           nil
           (list
            (when (equal vtype "board")
              (tabella-views--toolbar-btn
               (format "分组：%s ▾" glabel) t mode
               "切换看板分组字段或展开隐藏列"
               (lambda () (when on-group (funcall on-group)))))
            (tabella-views--toolbar-btn
             (if filters (format "筛选 %d" (length filters)) "筛选")
             (not (null filters)) mode
             "按字段条件筛选记录（快捷键 f）"
             (lambda () (when on-filter (funcall on-filter))))
            (tabella-views--toolbar-btn
             (if sorts (format "排序 %d" (length sorts)) "排序")
             (not (null sorts)) mode
             "按字段升降序排列（快捷键 s）"
             (lambda () (when on-sort (funcall on-sort))))
            (tabella-views--toolbar-btn
             "⌕ 搜索"
             (or search-active (not (string-empty-p search))) mode
             "在当前视图内实时搜索（快捷键 /）"
             (lambda () (when on-search-toggle (funcall on-search-toggle)))))))
         ;; Calm refined primary CTA (soft-accent tint + crisp accent border)
         (new-btn
          (etaf-node 'box
                     (list :flex-shrink 0 :height '(lh 1)
                           :padding '((lh 0) (ch 2))
                           :background-color (tabella-color :accent-soft mode)
                           :border (tabella-views-border :accent mode)
                           :color (tabella-color :accent mode)
                           :font-weight 'bold
                           :help-echo "原地新建一条记录（快捷键 a）"
                           :role 'button :tab-index 0 :pointer 'hand
                           :on-press (lambda () (when on-start-draft (funcall on-start-draft nil))))
                     (list (etaf-node 'text nil (list "+ 新建"))))))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0))
     (delq
      nil
      (list
       ;; Database Heading
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
              :width 'stretch :padding '((lh 1) (ch 0) (lh 0) (ch 0)))
        (list
         (etaf-node 'box (list :flex-shrink 0 :font-weight 'bold
                               :font-size 1.35 ; font-size-allow: document-heading
                               :color (tabella-color :accent mode))
                    (list (etaf-node 'text nil (list (or (alist-get 'icon base) "▤")))))
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                               :font-size 1.35 ; font-size-allow: document-heading
                               :font-weight 'bold :color (tabella-color :ink-1 mode))
                    (list (etaf-node 'text nil (list (or (alist-get 'title base) "Base")))))))
       ;; Muted 1-line description
       (when (and (not compact-p)
                  (stringp (alist-get 'description base))
                  (not (string-empty-p (alist-get 'description base))))
         (etaf-node 'box (list :width 'stretch :color (tabella-color :ink-3 mode)
                               :padding '((lh 0) (ch 0) (lh 1) (ch 0)))
                    (list (etaf-node 'text nil (list (alist-get 'description base))))))
       ;; Segmented View Switcher + Clean Toolbar (1 row wide, 2 clean rows compact)
       (if compact-p
           (etaf-node
            'column
            (list :width 'stretch :item-gap '(lh 0) :padding '((lh 1) (ch 0) (lh 0) (ch 0)))
            (list
             (etaf-node 'flex
                        (list :flex-direction 'row :align-items 'center
                              :width 'stretch :gap '((lh 0) (ch 1)))
                        (list segmented-tabs
                              (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)
                              new-btn))
             (etaf-node 'flex
                        (list :flex-direction 'row :align-items 'center
                              :width 'stretch :gap '((lh 0) (ch 1))
                              :padding '((lh 1) (ch 0) (lh 0) (ch 0)))
                        toolbar-links)))
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center
                :width 'stretch :gap '((lh 0) (ch 1)))
          (append (list segmented-tabs
                        (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))
                  toolbar-links
                  (list new-btn))))
       ;; Live inline search box when active
       (when (or search-active (not (string-empty-p search)))
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                :width 'stretch :margin-top '(lh 1)
                :padding '((lh 0) (ch 1))
                :background-color (tabella-color :canvas-bg mode)
                :border (tabella-views-border :accent mode))
          (list
           (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :accent mode))
                      (list (etaf-node 'text nil (list "⌕"))))
           (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
                      (list (etaf-view
                             (etaf-text-input :value search
                                              :label "筛选记录"
                                              :hide-label t
                                              :placeholder "输入关键字实时筛选，Esc 清除…"
                                              :variant 'plain
                                              :width 'stretch
                                              :ref 'tabella-view-search
                                              :on-change on-search-change
                                              :on-cancel (lambda (&optional _t)
                                                           (when on-search-change (funcall on-search-change ""))
                                                           (when on-search-toggle (funcall on-search-toggle)))))))
           (when (not (string-empty-p search))
             (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                                   :hover-style (list :color (tabella-color :danger mode))
                                   :role 'button :tab-index 0 :pointer 'hand
                                   :on-press (lambda () (when on-search-change (funcall on-search-change ""))))
                        (list (etaf-node 'text nil (list "清除"))))))))
       ;; Progressive active Filter / Sort pills (occupies 0 lines when empty)
       (when (or filters sorts)
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                :width 'stretch :padding '((lh 1) (ch 0) (lh 0) (ch 0)))
          (append
           (mapcar
            (lambda (r)
              (let* ((k (alist-get 'key r))
                     (p (tabella-schema-find-property base k))
                     (nm (or (and p (alist-get 'name p)) k)))
                (tabella-views-pill
                 (format "筛选: %s %s %s ×" nm (alist-get 'op r) (or (alist-get 'value r) ""))
                 "accent" mode nil
                 (lambda () (when on-clear-filter (funcall on-clear-filter)))
                 nil (tabella-color :canvas-bg mode) t)))
            filters)
           (mapcar
            (lambda (s)
              (let* ((k (alist-get 'key s))
                     (p (tabella-schema-find-property base k))
                     (nm (or (and p (alist-get 'name p)) k)))
                (tabella-views-pill
                 (format "排序: %s %s ×" nm (if (equal (alist-get 'dir s) "desc") "↓" "↑"))
                 "muted" mode nil
                 (lambda () (when on-clear-sort (funcall on-clear-sort)))
                 nil (tabella-color :canvas-bg mode) t)))
            sorts)))))))))

;;; ---------------------------------------------------------------------------
;;; Sealed Modern Table Cell & Row Rendering
;;; ---------------------------------------------------------------------------

(defun tabella-views--table-cell (rec prop cw flex-p ridx cidx focused-row focused-cell mode actions)
  "Render one sealed Table cell at (RIDX, CIDX) with compact floating pills."
  (let* ((rid (plist-get rec :id))
         (key (alist-get 'key prop))
         (type (alist-get 'type prop))
         (val (tabella-query--record-value rec key))
         (on-open (plist-get actions :on-open-record))
         (on-cell-click (plist-get actions :on-table-cell-click))
         (mat (not (null (plist-get rec :page-id))))
         (row-bg (cond
                  (focused-cell (tabella-color :accent-soft mode))
                  (focused-row (tabella-color :row-hover mode))
                  (t (tabella-color :canvas-bg mode))))
         (inner-w (max 6 (- cw 2))))
    (etaf-node
     'box
     (append
      (if flex-p
          (list :flex-grow 1 :flex-basis (list 'ch cw) :min-width '(ch 18))
        (list :width (list 'ch cw) :flex-shrink 0))
      (list :height '(lh 1)
            :padding '((lh 0) (ch 1))
            :overflow 'hidden :wrap-mode 'none
            :border-right (tabella-views-border :line-soft mode)
            :background-color (unless (equal row-bg (tabella-color :canvas-bg mode)) row-bg)
            :role 'button :tab-index -1 :pointer 'hand
            :help-echo (pcase type
                         ("title" "点击右侧预览详情（快捷键 o / RET）")
                         ("checkbox" "点击切换完成状态（快捷键 x）")
                         ((or "status" "select") "点击选择选项（快捷键 RET）")
                         (_ "点击编辑此单元格（快捷键 RET）"))
            :on-press (lambda ()
                        (when on-cell-click
                          (funcall on-cell-click ridx cidx rid key type)))))
     (list
      (pcase type
        ("title"
         (let* ((open-w (if focused-row 8 0))
                (budget (max 10 (- inner-w open-w 3)))
                (title-str (tabella-views-clip (or val "Untitled") budget)))
           (etaf-node
            'flex
            (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1))
            (delq
             nil
             (list
              ;; Invariant-width active row accent stripe
              (etaf-node 'box (list :width '(ch 1) :flex-shrink 0
                                    :color (tabella-color :accent mode))
                         (list (etaf-node 'text nil (list (if focused-row "▎" " ")))))
              (etaf-node 'box (list :flex-shrink 0
                                    :color (if mat (tabella-color :accent mode)
                                             (tabella-color :ink-3 mode)))
                         (list (etaf-node 'text nil (list (if mat "◫ " "· ")))))
              (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                    :font-weight (if focused-row 'bold 'normal)
                                    :color (tabella-color :ink-1 mode)
                                    :wrap-mode 'none :overflow 'hidden)
                         (list (etaf-node 'text nil (list title-str))))
              (when focused-row
                (etaf-node 'box (list :flex-shrink 0
                                      :padding '((lh 0) (ch 1))
                                      :background-color (tabella-color :canvas-bg mode)
                                      :border (tabella-views-border :line mode)
                                      :color (tabella-color :accent mode)
                                      :font-weight 'bold
                                      :role 'button :tab-index -1 :pointer 'hand
                                      :on-press (lambda () (when on-open (funcall on-open rid))))
                           (list (etaf-node 'text nil (list "打开"))))))))))
        ("status"
         (let* ((name (or (and (stringp val) val) "Todo"))
                (tone (tabella-schema-option-tone prop name)))
           (etaf-node
            'flex
            (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1))
            (list
             (tabella-views-pill
              (tabella-views-clip name (- inner-w 4)) tone mode t nil nil row-bg nil)
             (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)))))
        ("select"
         (if (and (stringp val) (not (string-empty-p val)))
             (let ((tone (tabella-schema-option-tone prop val)))
               (etaf-node
                'flex
                (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1))
                (list
                 (tabella-views-pill
                  (tabella-views-clip val (- inner-w 2)) tone mode nil nil nil row-bg nil)
                 (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))))
           (etaf-node 'text nil (list ""))))
        ("multi_select"
         (if (and (listp val) val)
             (etaf-node
              'flex
              (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                    :width 'stretch :overflow 'hidden)
              (append
               (mapcar
                (lambda (tag)
                  (tabella-views-pill
                   tag (tabella-schema-option-tone prop tag) mode nil nil nil row-bg nil))
                (seq-take val 2))
               (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))))
           (etaf-node 'text nil (list ""))))
        ("checkbox"
         (let ((checked (eq val t)))
           (etaf-node 'box (list :width 'stretch :text-align 'center
                                 :color (if checked (tabella-color :ok mode)
                                          (tabella-color :ink-3 mode))
                                 :font-weight 'bold)
                      (list (etaf-node 'text nil (list (if checked "[✓]" "[ ]")))))))
        ("number"
         (etaf-node 'box (list :width 'stretch :text-align 'right
                               :color (tabella-color :ink-1 mode))
                    (list (etaf-node 'text nil
                                     (list (if (numberp val)
                                               (tabella-query--fmt-num val)
                                             ""))))))
        (_
         (etaf-node 'box (list :color (tabella-color :ink-2 mode))
                    (list (etaf-node 'text nil
                                     (list (tabella-views-clip
                                            (if val (format "%s" val) "") inner-w)))))))))))

(defun tabella-views--fit-columns (fields avail-cols)
  "Select visible column subset fitting AVAIL-COLS inside the sealed frame.
The Title column is marked `:flex t' so the framed table seals flush at 100%."
  (let ((budget (max 24 (- avail-cols 6))) ; reserve 4ch `+' col + 2px outer border
        (used 0)
        (out nil))
    (dolist (pair fields)
      (let* ((prop (car pair))
             (fs (cdr pair))
             (key (alist-get 'key prop))
             (is-title (equal key "title"))
             (pref (or (alist-get 'width fs) (if is-title 30 13)))
             (w (if is-title
                    (min pref (max 20 (- budget 14)))
                  (max 8 (min 24 pref)))))
        (when (or (null out) (<= (+ used w) budget))
          (push (list :prop prop :width (if (null out) (min w budget) w) :flex is-title) out)
          (setq used (+ used w)))))
    (let* ((cols (nreverse out))
           (extra (max 0 (- budget used))))
      (mapcar (lambda (c)
                (if (plist-get c :flex)
                    (plist-put (copy-sequence c) :width (+ (plist-get c :width) extra))
                  c))
              cols))))

(defun tabella-views-table (model proj avail-cols actions)
  "Render sealed modern Table view (header, rows, inline draft, Calculate)."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (base (plist-get proj :base))
         (view (plist-get proj :view))
         (bid (alist-get 'id base))
         (vid (alist-get 'id view))
         (rows (plist-get proj :records))
         (cols (tabella-views--fit-columns (plist-get proj :fields) avail-cols))
         (calcs (plist-get proj :calculations))
         (sel (etaf-value (plist-get model :table-sel)))
         (f-row (or (plist-get sel :row) 0))
         (f-col (or (plist-get sel :col) 0))
         (on-start-draft (plist-get actions :on-start-draft))
         (on-add-col (plist-get actions :on-add-prop))
         (on-col-menu (plist-get actions :on-col-menu))
         (on-calc (plist-get actions :on-cycle-calc))
         (draft (etaf-value (plist-get model :inline-draft)))
         (header-bg (tabella-color :header-bg mode)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0))
     (list
      (tabella-views-db-header model proj avail-cols actions)
      (etaf-node 'box (list :height '(lh 1)) nil)
      (if (and (null rows) (not draft))
          ;; Framed Empty State
          (etaf-node
           'box
           (list :width 'stretch :padding '((lh 3) (ch 2))
                 :border (tabella-views-border :line mode)
                 :background-color (tabella-color :canvas-bg mode))
           (list
            (etaf-view
             (etaf-ui-empty :title "暂无符合条件的记录"
                         :description "点击下方按钮原地新建，或清除当前筛选条件"
                         :action-label "+ 新建记录"
                         :on-action (lambda () (when on-start-draft (funcall on-start-draft nil)))))))
        ;; 4-sided Sealed Modern Table Card
        (etaf-node
         'column
         (list :width 'stretch :item-gap '(lh 0)
               :border (tabella-views-border :line mode)
               :background-color (tabella-color :canvas-bg mode))
         (append
          ;; Column Header Band (subtle surface tint, sealed left & right!)
          (list
           (etaf-node
            'flex
            (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                  :background-color header-bg
                  :border-bottom (tabella-views-border :line mode))
            (append
             (mapcar
              (lambda (col)
                (let* ((prop (plist-get col :prop))
                       (cw (plist-get col :width))
                       (flex-p (plist-get col :flex))
                       (key (alist-get 'key prop))
                       (lbl (format "%s %s"
                                    (tabella-schema-type-icon (alist-get 'type prop))
                                    (or (alist-get 'name prop) key))))
                  (etaf-node
                   'box
                   (append
                    (if flex-p
                        (list :flex-grow 1 :flex-basis (list 'ch cw) :min-width '(ch 18))
                      (list :width (list 'ch cw) :flex-shrink 0))
                    (list :height '(lh 1)
                          :padding '((lh 0) (ch 1))
                          :border-right (tabella-views-border :line-soft mode)
                          :font-weight 'bold
                          :color (tabella-color :ink-2 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo (format "点击打开「%s」列操作菜单" (or (alist-get 'name prop) key))
                          :role 'button :tab-index 0 :pointer 'hand
                          :on-press (lambda () (when on-col-menu (funcall on-col-menu bid key)))))
                   (list (etaf-node 'text nil (list (tabella-views-clip lbl (- cw 2))))))))
              cols)
             (list
              (etaf-node 'box
                         (list :width '(ch 4) :flex-shrink 0 :height '(lh 1)
                               :text-align 'center :font-weight 'bold
                               :color (tabella-color :ink-3 mode)
                               :hover-style (list :color (tabella-color :accent mode))
                               :help-echo "新增自定义属性列（快捷键 A）"
                               :role 'button :tab-index 0 :pointer 'hand
                               :on-press (lambda () (when on-add-col (funcall on-add-col bid))))
                         (list (etaf-node 'text nil (list "+"))))))))
          ;; Data Rows (flush inside sealed 4-sided card)
          (cl-mapcar
           (lambda (rec ridx)
             (let ((is-row (= ridx f-row)))
               (etaf-node
                'flex
                (list :flex-direction 'row :align-items 'center
                      :width 'stretch :height '(lh 1)
                      :border-bottom (tabella-views-border :line-soft mode)
                      :key (plist-get rec :id)
                      :ref (intern (concat "tabella-row-" (plist-get rec :id))))
                (append
                 (cl-mapcar
                  (lambda (col cidx)
                    (tabella-views--table-cell
                     rec (plist-get col :prop) (plist-get col :width) (plist-get col :flex)
                     ridx cidx is-row (and is-row (= cidx f-col)) mode actions))
                  cols
                  (number-sequence 0 (1- (length cols))))
                 ;; Rightmost 4ch tail aligned cleanly under `+' header
                 (list
                  (etaf-node 'box
                             (list :width '(ch 4) :flex-shrink 0 :height '(lh 1)
                                   :background-color (when is-row (tabella-color :row-hover mode)))
                             nil))))))
           rows
           (number-sequence 0 (1- (length rows))))
          ;; Inline "+ 新建记录" draft input OR ghost trigger row
          (if (and draft (eq (plist-get draft :kind) 'row))
              (list
               (etaf-node
                'flex
                (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                      :padding '((lh 0) (ch 2))
                      :background-color (tabella-color :accent-soft mode)
                      :border-bottom (tabella-views-border :line-soft mode))
                (list
                 (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :accent mode))
                            (list (etaf-node 'text nil (list "+ "))))
                 (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
                            (list
                             (etaf-view
                              (etaf-text-input
                               :value (or (plist-get draft :text) "")
                               :label "新记录名称"
                               :hide-label t
                               :placeholder "输入新记录标题，回车创建，Esc 取消…"
                               :variant 'plain
                               :width 'stretch
                               :ref 'tabella-draft-input
                               :on-submit (plist-get actions :on-draft-submit)
                               :on-cancel (plist-get actions :on-draft-cancel))))))))
            (list
             (etaf-node
              'box
              (list :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 2))
                    :color (tabella-color :ink-3 mode)
                    :hover-style (list :background-color (tabella-color :row-hover mode)
                                       :color (tabella-color :accent mode))
                    :help-echo "原地新增一行记录（快捷键 a）"
                    :role 'button :tab-index 0 :pointer 'hand
                    :on-press (lambda () (when on-start-draft (funcall on-start-draft nil))))
              (list (etaf-node 'text nil (list "+ 新建记录"))))))
          ;; Sealed Calculate Summary Footer Band (aligned 1-to-1 with columns above!)
          (list
           (etaf-node
            'flex
            (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                  :background-color header-bg
                  :border-top (tabella-views-border :line mode))
            (append
             (mapcar
              (lambda (col)
                (let* ((prop (plist-get col :prop))
                       (cw (plist-get col :width))
                       (flex-p (plist-get col :flex))
                       (key (alist-get 'key prop))
                       (calc-txt (or (cdr (assoc key calcs)) "")))
                  (etaf-node
                   'box
                   (append
                    (if flex-p
                        (list :flex-grow 1 :flex-basis (list 'ch cw) :min-width '(ch 18))
                      (list :width (list 'ch cw) :flex-shrink 0))
                    (list :height '(lh 1)
                          :padding '((lh 0) (ch 1))
                          :overflow 'hidden :wrap-mode 'none
                          :border-right (tabella-views-border :line-soft mode)
                          :text-align 'right
                          :font-weight (unless (string-empty-p calc-txt) 'bold)
                          :color (if (string-empty-p calc-txt)
                                     (tabella-color :ink-3 mode)
                                   (tabella-color :ink-2 mode))
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo "点击切换此列底部统计方式（快捷键 C）"
                          :role 'button :tab-index 0 :pointer 'hand
                          :on-press (lambda () (when on-calc (funcall on-calc bid vid key)))))
                   (list (etaf-node 'text nil
                                    (list (if (string-empty-p calc-txt)
                                              ""
                                            (tabella-views-clip calc-txt (- cw 2)))))))))
              cols)
             (list (etaf-node 'box (list :width '(ch 4) :flex-shrink 0 :height '(lh 1)) nil))))))))))))

(provide 'tabella-views-table)
;;; tabella-views-table.el ends here
