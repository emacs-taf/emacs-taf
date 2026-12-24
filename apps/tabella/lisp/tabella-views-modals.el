;;; tabella-views-modals.el --- Center Peek, Command Palette, and Popover modals -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Modal dialogs and in-canvas popovers for Tabella: Center Peek dialog,
;; keyboard-navigable `C-k' Command Palette, and six decomposed per-modal
;; popovers (Status/Select Picker, Column Menu, Sort, Filter, Board Group-by,
;; and Property Type Picker).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'tabella-theme)
(require 'tabella-schema)
(require 'tabella-query)
(require 'tabella-model)
(require 'tabella-views-page)

;;; ---------------------------------------------------------------------------
;;; Center Peek Dialog & `C-k' Command Palette
;;; ---------------------------------------------------------------------------

(defun tabella-views--center-peek-dialog (model peek actions)
  "Render Center Peek modal dialog."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (bid (plist-get peek :base-id))
         (base (tabella-model--find-base snap bid))
         (data (plist-get peek :data)))
    (etaf-node
     'etaf-ui-dialog
     (list :open t
           :title "◫ 居中详情预览（按 O 切换形态）"
           :width '(ch 78)
           :height '(lh 28)
           :compact t
           :close-label "关闭"
           :on-close (plist-get actions :on-close-peek))
     (list
      (etaf-node 'column
                 (list :width 'stretch :max-height '(lh 24) :overflow 'scroll
                       :padding '((lh 0) (ch 1)))
                 (list (tabella-views-page-content model data base t actions)))))))

(defun tabella-views--palette-item-row (item idx sel-idx mode on-pick)
  "Render one search result row inside the `C-k' Command Palette."
  (let* ((act (= idx sel-idx))
         (badge (pcase (plist-get item :kind)
                  ('base "数据表")
                  ('page "页面")
                  (_ "记录"))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1))
           :background-color (when act (tabella-color :select mode))
           :hover-style (unless act (list :background-color (tabella-color :hover mode)))
           :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda () (when on-pick (funcall on-pick item))))
     (list
      (etaf-node 'box (list :width '(ch 1) :flex-shrink 0 :color (tabella-color :accent mode))
                 (list (etaf-node 'text nil (list (if act "▎" " ")))))
      (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                            :font-weight (if act 'bold 'normal)
                            :color (tabella-color :ink-1 mode)
                            :wrap-mode 'none :overflow 'hidden)
                 (list (etaf-node 'text nil (list (plist-get item :label)))))
      (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
                 (list (etaf-node 'text nil (list badge))))))))

(defun tabella-views--palette-input-bar (q items sel-idx mode actions)
  "Render search input bar inside the `C-k' Command Palette."
  (let ((on-pick (plist-get actions :on-palette-pick))
        (on-change (plist-get actions :on-palette-query))
        (on-close (plist-get actions :on-close-overlays))
        (on-dir (plist-get actions :on-direction)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
           :width 'stretch :padding '((lh 0) (ch 1))
           :border (tabella-views-border :accent mode))
     (list
      (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :accent mode))
                 (list (etaf-node 'text nil (list "⌕"))))
      (etaf-node
       'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
       (list
        (etaf-view
         (etaf-text-input
          :value q
          :label "搜索工作区"
          :hide-label t
          :placeholder "搜索页面、数据表或记录，↑↓ 选择，回车打开…"
          :variant 'plain
          :width 'stretch
          :ref 'tabella-palette-input
          :keys (list
                 (list "C-n"
                       (lambda () (interactive) (when on-dir (funcall on-dir 'down)))
                       "下一项")
                 (list "C-p"
                       (lambda () (interactive) (when on-dir (funcall on-dir 'up)))
                       "上一项"))
          :on-change on-change
          :on-cancel (lambda (&optional _t) (when on-close (funcall on-close)))
          :on-submit (lambda (_txt)
                       (when (and items on-pick)
                         (funcall on-pick (nth sel-idx items))))))))))))

(defun tabella-views--resolve-palette-items (model q)
  "Read precomputed `:palette-items' from MODEL, or project purely from snapshot."
  (let ((cached (and (plist-get model :palette-items)
                     (etaf-value (plist-get model :palette-items)))))
    (if (not (eq cached :unset))
        cached
      (let ((snap (etaf-value (plist-get model :snapshot))))
        (seq-take (tabella-query-search-workspace
                   (plist-get snap :pages)
                   (plist-get snap :bases)
                   (plist-get snap :records)
                   q)
                  12)))))

(defun tabella-views--command-palette (model actions)
  "Render Spotlight-style `C-k' Global Command Palette with arrow selection."
  (when (etaf-value (plist-get model :palette-open))
    (let* ((mode (etaf-value (plist-get model :theme-mode)))
           (q (or (etaf-value (plist-get model :palette-query)) ""))
           (items (tabella-views--resolve-palette-items model q))
           (raw-idx (or (etaf-value (plist-get model :palette-idx)) 0))
           (sel-idx (if items (max 0 (min (1- (length items)) raw-idx)) 0))
           (on-pick (plist-get actions :on-palette-pick))
           (on-close (plist-get actions :on-close-overlays)))
      (etaf-node
       'etaf-ui-dialog
       (list :open t :title "快速跳转与搜索" :width '(ch 66)
             :compact t :close-label "关闭" :on-close on-close)
       (list
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (append
          (list (tabella-views--palette-input-bar q items sel-idx mode actions)
                (etaf-node 'box (list :height '(lh 1)) nil))
          (if items
              (cl-mapcar
               (lambda (item idx)
                 (tabella-views--palette-item-row item idx sel-idx mode on-pick))
               items
               (number-sequence 0 (1- (length items))))
            (list
             (etaf-node 'box (list :padding '((lh 1) (ch 1))
                                   :color (tabella-color :ink-3 mode))
                        (list (etaf-node 'text nil
                                         (list "未找到匹配的页面或记录")))))))))))))

;;; ---------------------------------------------------------------------------
;;; Six Decomposed In-Canvas Popover Modals
;;; ---------------------------------------------------------------------------

(defconst tabella-views--prop-type-choices
  '(("text"         "Aa" "文本"     "自由单行或多行文字")
    ("number"       "#"  "数字"     "数值，支持求和与平均值统计")
    ("select"       "▾"  "单选"     "从彩色标签中选一项")
    ("multi_select" "#"  "多选标签" "可同时打多个分类标签")
    ("status"       "◉"  "状态"     "按待办/进行/完成三组推进")
    ("date"         "◷"  "日期"     "YYYY-MM-DD 截止或日程日期")
    ("checkbox"     "☑"  "复选框"   "一键勾选完成，支持勾选率统计")
    ("url"          "🔗" "链接"     "外部网址或文档链接"))
  "Human-readable property types shown in in-canvas popovers.")

(defun tabella-views--menu-row (icon label detail mode on-press &optional active-p)
  "Render one uniform clickable row inside an in-canvas popover."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1)
         :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
         :background-color (when active-p (tabella-color :select mode))
         :hover-style (unless active-p (list :background-color (tabella-color :hover mode)))
         :role 'button :tab-index 0 :pointer 'hand
         :on-press on-press)
   (delq
    nil
    (list
     (when icon
       (etaf-node 'box (list :width '(ch 3) :flex-shrink 0 :color (tabella-color :accent mode))
                  (list (etaf-node 'text nil (list icon)))))
     (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                           :font-weight (if active-p 'bold 'normal)
                           :color (tabella-color :ink-1 mode))
                (list (etaf-node 'text nil (list label))))
     (when detail
       (etaf-node 'box (list :flex-shrink 0
                             :color (if active-p (tabella-color :accent mode)
                                      (tabella-color :ink-3 mode))
                             :font-weight (if active-p 'bold 'normal))
                  (list (etaf-node 'text nil (list detail)))))))))

(defun tabella-views--option-picker-row (opt cur dot-p rid key mode bg on-choose)
  "Render one selectable pill option row for Status/Select picker."
  (let* ((nm (alist-get 'name opt))
         (tone (or (alist-get 'tone opt) "muted"))
         (sel (equal nm cur))
         (row-bg (if sel (tabella-color :select mode) bg)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 2))
           :background-color (when sel row-bg)
           :hover-style (unless sel (list :background-color (tabella-color :hover mode)))
           :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda () (when on-choose (funcall on-choose rid key nm))))
     (list
      (tabella-views-pill nm tone mode dot-p nil nil row-bg nil)
      (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)
      (etaf-node 'box (list :color (tabella-color :accent mode) :font-weight 'bold)
                 (list (etaf-node 'text nil (list (if sel "✓" "")))))))))

(defun tabella-views--status-group-rows (g opts cur rid key mode bg on-choose)
  "Render heading and option rows for status group G."
  (let ((gopts (seq-filter (lambda (o) (equal (alist-get 'group o) g)) opts))
        (glabel (pcase g
                  ("todo" "待办 To-do")
                  ("in_progress" "进行中 In progress")
                  (_ "已完成 Complete"))))
    (when gopts
      (cons
       (etaf-node 'box (list :padding '((lh 1) (ch 2) (lh 0) (ch 2))
                             :font-weight 'bold :color (tabella-color :ink-3 mode))
                  (list (etaf-node 'text nil (list glabel))))
       (mapcar
        (lambda (o)
          (tabella-views--option-picker-row o cur t rid key mode bg on-choose))
        gopts)))))

(defun tabella-views--status-select-modal (pop kind mode bg on-choose on-close)
  "Render Modal 1: Status or Select option picker dialog."
  (let* ((prop (plist-get pop :prop))
         (rid (plist-get pop :record-id))
         (key (alist-get 'key prop))
         (cur (plist-get pop :current))
         (opts (alist-get 'options prop))
         (rows (if (eq kind 'status)
                   (apply #'append
                          (mapcar (lambda (g)
                                    (tabella-views--status-group-rows
                                     g opts cur rid key mode bg on-choose))
                                  tabella-status-groups))
                 (mapcar (lambda (o)
                           (tabella-views--option-picker-row
                            o cur nil rid key mode bg on-choose))
                         opts))))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title (format "选择%s" (or (alist-get 'name prop) key))
           :width '(ch 38) :compact t :close-label "取消" :on-close on-close)
     (list (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) rows)))))

(defun tabella-views--col-menu-modal (pop mode on-col-act on-close)
  "Render Modal 2: Column header action menu dialog."
  (let* ((bid (plist-get pop :base-id))
         (key (plist-get pop :key))
         (name (or (plist-get pop :name) key))
         (is-title (equal key "title")))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title (format "列「%s」操作" name)
           :width '(ch 42) :compact t :close-label "关闭" :on-close on-close)
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (delq
        nil
        (list
         (tabella-views--menu-row
          "↑" "按此列升序排列" "A → Z" mode
          (lambda () (when on-col-act (funcall on-col-act bid key 'sort-asc))))
         (tabella-views--menu-row
          "↓" "按此列降序排列" "Z → A" mode
          (lambda () (when on-col-act (funcall on-col-act bid key 'sort-desc))))
         (tabella-views--menu-row
          "Σ" "切换底部统计方式" "Calculate" mode
          (lambda () (when on-col-act (funcall on-col-act bid key 'cycle-calc))))
         (unless is-title
           (tabella-views--menu-row
            "⇄" "转换字段类型" "无损转换" mode
            (lambda () (when on-col-act (funcall on-col-act bid key 'convert-type)))))
         (unless is-title
           (tabella-views--menu-row
            "⊘" "在当前视图隐藏此列" nil mode
            (lambda () (when on-col-act (funcall on-col-act bid key 'hide))))))))))))

(defun tabella-views--sort-prop-row (prop bid vid cur-key cur-dir mode on-sort-set)
  "Render one property sort asc/desc row inside Sort modal."
  (let* ((k (alist-get 'key prop))
         (nm (or (alist-get 'name prop) k))
         (ic (tabella-schema-type-icon (alist-get 'type prop)))
         (is-asc (and (equal k cur-key) (equal cur-dir "asc")))
         (is-desc (and (equal k cur-key) (equal cur-dir "desc"))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1)))
     (list
      (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :color (tabella-color :ink-1 mode))
                 (list (etaf-node 'text nil (list (format "%s %s" ic nm)))))
      (etaf-node 'box
                 (list :flex-shrink 0 :padding '((lh 0) (ch 1))
                       :background-color (when is-asc (tabella-color :accent-soft mode))
                       :color (if is-asc (tabella-color :accent mode) (tabella-color :ink-2 mode))
                       :hover-style (list :color (tabella-color :accent mode))
                       :role 'button :tab-index 0 :pointer 'hand
                       :on-press (lambda () (when on-sort-set (funcall on-sort-set bid vid k "asc"))))
                 (list (etaf-node 'text nil (list "↑ 升序"))))
      (etaf-node 'box
                 (list :flex-shrink 0 :padding '((lh 0) (ch 1))
                       :background-color (when is-desc (tabella-color :accent-soft mode))
                       :color (if is-desc (tabella-color :accent mode) (tabella-color :ink-2 mode))
                       :hover-style (list :color (tabella-color :accent mode))
                       :role 'button :tab-index 0 :pointer 'hand
                       :on-press (lambda () (when on-sort-set (funcall on-sort-set bid vid k "desc"))))
                 (list (etaf-node 'text nil (list "↓ 降序"))))))))

(defun tabella-views--sort-modal (model mode on-sort-set on-close)
  "Render Modal 3: Sort property & direction picker dialog."
  (let* ((proj (tabella-model-base-projection model))
         (base (plist-get proj :base))
         (view (plist-get proj :view))
         (bid (alist-get 'id base))
         (vid (alist-get 'id view))
         (cur-sorts (alist-get 'sorts view))
         (cur-key (and (car cur-sorts) (alist-get 'key (car cur-sorts))))
         (cur-dir (and (car cur-sorts) (alist-get 'dir (car cur-sorts))))
         (props (tabella-schema-properties base)))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title "排序方式"
           :width '(ch 48) :compact t :close-label "关闭" :on-close on-close)
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (append
        (mapcar (lambda (p)
                  (tabella-views--sort-prop-row
                   p bid vid cur-key cur-dir mode on-sort-set))
                props)
        (list
         (tabella-views-hrule :line-soft mode)
         (tabella-views--menu-row
          "×" "清除当前排序" nil mode
          (lambda () (when on-sort-set (funcall on-sort-set bid vid nil nil)))))))))))

(defun tabella-views--filter-pill-band (heading prop key dot-p bid vid mode bg on-filter-set)
  "Render quick-filter pill strip for option PROP."
  (list
   (etaf-node 'box (list :padding '((lh 0) (ch 2)) :font-weight 'bold
                         :color (tabella-color :ink-3 mode))
              (list (etaf-node 'text nil (list heading))))
   (etaf-node
    'flex (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                :width 'stretch :padding '((lh 0) (ch 2) (lh 1) (ch 2)))
    (append
     (mapcar
      (lambda (o)
        (let ((nm (alist-get 'name o)))
          (tabella-views-pill
           nm (or (alist-get 'tone o) "muted") mode dot-p
           (lambda () (when on-filter-set (funcall on-filter-set bid vid key "eq" nm)))
           nil bg nil)))
      (alist-get 'options prop))
     (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))))))

(defun tabella-views--filter-modal (model mode bg on-filter-set on-close)
  "Render Modal 4: Quick Filter popover dialog."
  (let* ((proj (tabella-model-base-projection model))
         (base (plist-get proj :base))
         (view (plist-get proj :view))
         (bid (alist-get 'id base))
         (vid (alist-get 'id view))
         (status-prop (tabella-schema-find-property base "status"))
         (prio-prop (tabella-schema-find-property base "priority"))
         (done-prop (tabella-schema-find-property base "done")))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title "快捷筛选"
           :width '(ch 60) :compact t :close-label "关闭" :on-close on-close)
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (append
        (when status-prop
          (tabella-views--filter-pill-band
           "按状态筛选" status-prop "status" t bid vid mode bg on-filter-set))
        (when prio-prop
          (tabella-views--filter-pill-band
           "按优先级筛选" prio-prop "priority" nil bid vid mode bg on-filter-set))
        (delq
         nil
         (list
          (when done-prop
            (tabella-views--menu-row
             "☑" "仅看已完成" "done = true" mode
             (lambda () (when on-filter-set (funcall on-filter-set bid vid "done" "eq" t)))))
          (when done-prop
            (tabella-views--menu-row
             "☐" "仅看未完成" "done = false" mode
             (lambda () (when on-filter-set (funcall on-filter-set bid vid "done" "neq" t)))))
          (tabella-views-hrule :line-soft mode)
          (tabella-views--menu-row
           "⌕" "按标题关键词筛选…" nil mode
           (lambda () (when on-filter-set (funcall on-filter-set bid vid 'prompt-keyword nil nil))))
          (tabella-views--menu-row
           "×" "清除全部筛选" nil mode
           (lambda () (when on-filter-set (funcall on-filter-set bid vid nil nil nil))))))))))))

(defun tabella-views--group-modal (model mode actions on-group-set on-close)
  "Render Modal 5: Board Group-by settings dialog."
  (let* ((proj (tabella-model-base-projection model))
         (base (plist-get proj :base))
         (view (plist-get proj :view))
         (bid (alist-get 'id base))
         (vid (alist-get 'id view))
         (cur-g (or (alist-get 'group_by view) "status"))
         (show-hid (plist-get (etaf-value (plist-get model :board-sel)) :show-hidden))
         (groupable (seq-filter
                     (lambda (p) (member (alist-get 'type p) '("status" "select" "checkbox")))
                     (tabella-schema-properties base))))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title "看板分组设置"
           :width '(ch 42) :compact t :close-label "关闭" :on-close on-close)
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (append
        (mapcar
         (lambda (p)
           (let* ((k (alist-get 'key p))
                  (nm (or (alist-get 'name p) k))
                  (ic (tabella-schema-type-icon (alist-get 'type p)))
                  (act (equal k cur-g)))
             (tabella-views--menu-row
              ic (format "按「%s」分组" nm) (if act "✓" nil) mode
              (lambda () (when on-group-set (funcall on-group-set bid vid k)))
              act)))
         groupable)
        (list
         (tabella-views-hrule :line-soft mode)
         (tabella-views--menu-row
          "▸" (if show-hid "收起隐藏分组" "展开所有隐藏分组") "G" mode
          (lambda ()
            (when on-close (funcall on-close))
            (when-let* ((fn (plist-get actions :on-toggle-hidden)))
              (funcall fn)))))))))))

(defun tabella-views--prop-type-modal (pop mode on-type-pick on-close)
  "Render Modal 6: Property Type picker for adding or converting columns."
  (let* ((bid (plist-get pop :base-id))
         (mode-act (plist-get pop :mode))
         (key (plist-get pop :key))
         (title (if (eq mode-act 'convert)
                    (format "将「%s」转换为类型" key)
                  "选择新属性列类型")))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title title
           :width '(ch 50) :compact t :close-label "取消" :on-close on-close)
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (mapcar
        (lambda (spec)
          (let ((tp (nth 0 spec))
                (ic (nth 1 spec))
                (nm (nth 2 spec))
                (desc (nth 3 spec)))
            (tabella-views--menu-row
             ic nm desc mode
             (lambda () (when on-type-pick (funcall on-type-pick mode-act bid key tp))))))
        tabella-views--prop-type-choices))))))

(defun tabella-views--popover-modal (model actions)
  "Render active in-canvas Popover dialog by dispatching to per-modal builders."
  (when-let* ((pop (etaf-value (plist-get model :popover))))
    (let* ((mode (etaf-value (plist-get model :theme-mode)))
           (kind (plist-get pop :kind))
           (bg (tabella-color :canvas-bg mode))
           (on-close (plist-get actions :on-close-overlays)))
      (pcase kind
        ((or 'status 'select)
         (tabella-views--status-select-modal
          pop kind mode bg (plist-get actions :on-popover-choose) on-close))
        ('col-menu
         (tabella-views--col-menu-modal
          pop mode (plist-get actions :on-col-action) on-close))
        ('sort
         (tabella-views--sort-modal
          model mode (plist-get actions :on-sort-set) on-close))
        ('filter
         (tabella-views--filter-modal
          model mode bg (plist-get actions :on-filter-set) on-close))
        ('group
         (tabella-views--group-modal
          model mode actions (plist-get actions :on-group-set) on-close))
        ('prop-type
         (tabella-views--prop-type-modal
          pop mode (plist-get actions :on-prop-type-pick) on-close))))))

(provide 'tabella-views-modals)
;;; tabella-views-modals.el ends here
