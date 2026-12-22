;;; tabella-views-shell.el --- Notion-faithful 2-pane shell, Peek, and popovers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes Tabella's modern two-pane canvas: full-height collapsible left
;; Sidebar (`w') with bottom-pinned Trash & sync status, wide Main Canvas (`t')
;; with clickable breadcrumb topbar and `:on-direction' arrow navigation,
;; on-demand Side/Center Peek (`r'), keyboard-navigable `C-k' Command Palette,
;; complete in-canvas popover suite (Status/Select, Column Menu, Sort, Filter,
;; Board Group-by, Property Type), and calm status + reactive key-hint footer
;; above the preserved native Emacs mode-line.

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
(require 'tabella-views-table)
(require 'tabella-views-board)

;;; ---------------------------------------------------------------------------
;;; Sidebar (`w' region) — Full-Height with Bottom-Pinned Footer
;;; ---------------------------------------------------------------------------

(defun tabella-views--page-tree-rows (pages collapsed &optional parent-id depth)
  "Flatten non-archived PAGES into indented tree row plists."
  (let* ((d (or depth 0))
         (kids (seq-filter
                (lambda (pg)
                  (and (not (plist-get pg :archived))
                       (not (plist-get pg :base-id))
                       (equal (plist-get pg :parent-id) parent-id)))
                pages))
         (out nil))
    (dolist (pg kids)
      (let* ((pid (plist-get pg :id))
             (sub (seq-some
                   (lambda (other)
                     (and (not (plist-get other :archived))
                          (not (plist-get other :base-id))
                          (equal (plist-get other :parent-id) pid)))
                   pages)))
        (push (list :page pg :depth d :has-kids sub) out)
        (when (and sub (not (member pid collapsed)))
          (setq out (nconc (nreverse (tabella-views--page-tree-rows pages collapsed pid (1+ d)))
                           out)))))
    (nreverse out)))

(defun tabella-views--sidebar-item (icon label active-p indent-ch right-str mode on-press &optional toggle-fn arrow)
  "Render one single-line sidebar navigation row with invariant box geometry."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1)
         :padding (list '(lh 0) '(ch 1) '(lh 0) (list 'ch indent-ch))
         :background-color (when active-p (tabella-color :select mode))
         :hover-style (unless active-p (list :background-color (tabella-color :hover mode)))
         :role 'button :tab-index 0 :pointer (unless active-p 'hand)
         :on-press on-press)
   (delq
    nil
    (list
     (etaf-node 'box (list :width '(ch 1) :flex-shrink 0 :color (tabella-color :accent mode))
                (list (etaf-node 'text nil (list (if active-p "▎" " ")))))
     (when arrow
       (etaf-node 'box
                  (append
                   (list :width '(ch 2) :flex-shrink 0 :color (tabella-color :ink-3 mode))
                   (when toggle-fn
                     (list :role 'button :tab-index -1 :pointer 'hand :on-press toggle-fn)))
                  (list (etaf-node 'text nil (list arrow)))))
     (etaf-node 'box (list :width '(ch 2) :flex-shrink 0
                           :color (if active-p (tabella-color :accent mode)
                                    (tabella-color :ink-3 mode)))
                (list (etaf-node 'text nil (list icon))))
     (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                           :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                           :font-weight (if active-p 'bold 'normal)
                           :color (if active-p (tabella-color :ink-1 mode)
                                    (tabella-color :ink-2 mode)))
                (list (etaf-node 'text nil (list label))))
     (when right-str
       (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
                  (list (etaf-node 'text nil (list right-str)))))))))

(defun tabella-views--sidebar (model sb-cols body-rows actions)
  "Render full-height collapsible left Sidebar with bottom-pinned Trash & status."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (ws (plist-get snap :workspace))
         (ws-name (or (alist-get 'name ws) "Tabella"))
         (favs (alist-get 'favorites ws))
         (pages (plist-get snap :pages))
         (bases (plist-get snap :bases))
         (records (plist-get snap :records))
         (target (etaf-value (plist-get model :target)))
         (tkind (plist-get target :kind))
         (tid (plist-get target :id))
         (collapsed (etaf-value (plist-get model :collapsed-pages)))
         (tree-rows (tabella-views--page-tree-rows pages collapsed))
         (archived-cnt (+ (seq-count (lambda (p) (plist-get p :archived)) pages)
                          (seq-count (lambda (r) (and (plist-get r :archived)
                                                      (not (plist-get r :page-id))))
                                     records)))
         (home-id (alist-get 'home_page_id ws))
         (on-open-page (plist-get actions :on-open-page))
         (on-open-base (plist-get actions :on-open-base))
         (on-open-trash (plist-get actions :on-open-trash))
         (on-new-page (plist-get actions :on-new-page))
         (on-new-base (plist-get actions :on-new-base))
         (on-palette (plist-get actions :on-open-palette))
         (on-toggle-sb (plist-get actions :on-toggle-sidebar))
         (on-toggle-col (plist-get actions :on-toggle-page-collapse))
         (label-budget (max 10 (- sb-cols 8))))
    (etaf-node
     'flex
     (list :flex-direction 'column
           :width 'stretch
           :height (if body-rows (list 'lh body-rows) 'stretch)
           :min-height '(lh 0)
           :background-color (tabella-color :sidebar-bg mode)
           :overflow 'hidden
           :region '(:id sidebar :label "导航栏" :key "w" :direct t
                         :neighbors (:right main))
           :ref 'tabella-sidebar)
     (delq
      nil
      (list
       ;; Workspace Header
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
              :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1)) :flex-shrink 0)
        (list
         (etaf-view (etaf-region-badge :region-id 'sidebar :shortcut "w"))
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                               :font-weight 'bold :color (tabella-color :ink-1 mode)
                               :wrap-mode 'none :overflow 'hidden)
                    (list (etaf-node 'text nil (list (tabella-views-clip ws-name label-budget)))))
         (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                               :hover-style (list :color (tabella-color :ink-1 mode))
                               :help-echo "折叠左侧导航栏（快捷键 \\）"
                               :role 'button :tab-index 0 :pointer 'hand
                               :on-press (lambda () (when on-toggle-sb (funcall on-toggle-sb))))
                    (list (etaf-node 'text nil (list "«"))))
         (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                               :hover-style (list :color (tabella-color :accent mode))
                               :help-echo "新建空白页面"
                               :role 'button :tab-index 0 :pointer 'hand
                               :on-press (lambda () (when on-new-page (funcall on-new-page))))
                    (list (etaf-node 'text nil (list "+"))))))
       ;; Quick entries
       (tabella-views--sidebar-item
        "⌕" "快速搜索" nil 0 "C-k" mode
        (lambda () (when on-palette (funcall on-palette))))
       (when home-id
         (tabella-views--sidebar-item
          "⌂" "工作区主页" (and (eq tkind 'page) (equal tid home-id)) 0 nil mode
          (lambda () (when on-open-page (funcall on-open-page home-id)))))
       (tabella-views-hrule :line-soft mode)
       ;; Scrollable Tree Body (fills all remaining height so footer stays pinned!)
       (etaf-node
        'column
        (list :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
              :min-height '(lh 0) :overflow 'scroll :item-gap '(lh 0))
        (append
         ;; FAVORITES
         (when favs
           (cons
            (etaf-node 'box (list :padding '((lh 1) (ch 2) (lh 0) (ch 2))
                                  :font-weight 'bold :color (tabella-color :ink-3 mode))
                       (list (etaf-node 'text nil (list "收藏"))))
            (delq
             nil
             (mapcar
              (lambda (fid)
                (let ((b (tabella-model--find-base snap fid))
                      (pg (tabella-model--find-page snap fid)))
                  (cond
                   (b
                    (tabella-views--sidebar-item
                     (or (alist-get 'icon b) "▤")
                     (tabella-views-clip (or (alist-get 'title b) "") label-budget)
                     (and (eq tkind 'base) (equal tid fid)) 0 nil mode
                     (lambda () (when on-open-base (funcall on-open-base fid)))))
                   (pg
                    (tabella-views--sidebar-item
                     (or (plist-get pg :icon) "◫")
                     (tabella-views-clip (plist-get pg :title) label-budget)
                     (and (eq tkind 'page) (equal tid fid)) 0 nil mode
                     (lambda () (when on-open-page (funcall on-open-page fid))))))))
              favs))))
         ;; PAGES
         (cons
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'center :width 'stretch
                 :padding '((lh 1) (ch 2) (lh 0) (ch 2)))
           (list
            (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                  :font-weight 'bold :color (tabella-color :ink-3 mode))
                       (list (etaf-node 'text nil (list "页面"))))
            (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                                  :hover-style (list :color (tabella-color :accent mode))
                                  :help-echo "新建页面"
                                  :role 'button :tab-index 0 :pointer 'hand
                                  :on-press (lambda () (when on-new-page (funcall on-new-page))))
                       (list (etaf-node 'text nil (list "+"))))))
          (mapcar
           (lambda (row)
             (let* ((pg (plist-get row :page))
                    (pid (plist-get pg :id))
                    (depth (plist-get row :depth))
                    (has-kids (plist-get row :has-kids))
                    (is-col (member pid collapsed)))
               (tabella-views--sidebar-item
                (or (plist-get pg :icon) "◫")
                (tabella-views-clip (plist-get pg :title) (max 8 (- label-budget (* depth 2))))
                (and (eq tkind 'page) (equal tid pid))
                (* depth 2)
                nil
                mode
                (lambda () (when on-open-page (funcall on-open-page pid)))
                (when has-kids (lambda () (when on-toggle-col (funcall on-toggle-col pid))))
                (cond ((not has-kids) " ") (is-col "▸") (t "▾")))))
           tree-rows))
         ;; BASES
         (cons
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'center :width 'stretch
                 :padding '((lh 1) (ch 2) (lh 0) (ch 2)))
           (list
            (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                  :font-weight 'bold :color (tabella-color :ink-3 mode))
                       (list (etaf-node 'text nil (list "数据表"))))
            (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                                  :hover-style (list :color (tabella-color :accent mode))
                                  :help-echo "新建数据表"
                                  :role 'button :tab-index 0 :pointer 'hand
                                  :on-press (lambda () (when on-new-base (funcall on-new-base))))
                       (list (etaf-node 'text nil (list "+"))))))
          (mapcar
           (lambda (b)
             (let* ((bid (alist-get 'id b))
                    (cnt (seq-count (lambda (r)
                                      (and (equal (plist-get r :base-id) bid)
                                           (not (plist-get r :archived))))
                                    records)))
               (tabella-views--sidebar-item
                (or (alist-get 'icon b) "▤")
                (tabella-views-clip (or (alist-get 'title b) "") label-budget)
                (and (eq tkind 'base) (equal tid bid))
                0
                (number-to-string cnt)
                mode
                (lambda () (when on-open-base (funcall on-open-base bid))))))
           (seq-remove (lambda (b) (eq (alist-get 'archived b) t)) bases)))))
       ;; Bottom-Pinned Footer: Trash + Local Sync Status
       (etaf-node
        'column
        (list :width 'stretch :flex-shrink 0 :item-gap '(lh 0)
              :border-top (tabella-views-border :line-soft mode))
        (list
         (tabella-views--sidebar-item
          "⌫" "回收站" (eq tkind 'trash) 0 (number-to-string archived-cnt) mode
          (lambda () (when on-open-trash (funcall on-open-trash))))
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1)) :flex-shrink 0)
          (list
           (etaf-node 'box (list :color (tabella-color :ok mode))
                      (list (etaf-node 'text nil (list "●"))))
           (etaf-node 'box (list :color (tabella-color :ink-3 mode))
                      (list (etaf-node 'text nil (list "本地 · 索引已同步")))))))))))))

;;; ---------------------------------------------------------------------------
;;; Ultra-thin 1-line Clickable Breadcrumb Topbar
;;; ---------------------------------------------------------------------------

(defun tabella-views--crumbs (snap target)
  "Build breadcrumb list of (LABEL . TARGET-OR-NIL) pairs."
  (let* ((ws (plist-get snap :workspace))
         (ws-name (or (alist-get 'name ws) "Workspace"))
         (home-id (alist-get 'home_page_id ws))
         (root-dst (when home-id (list :kind 'page :id home-id)))
         (kind (plist-get target :kind))
         (id (plist-get target :id)))
    (pcase kind
      ('base
       (let ((b (tabella-model--find-base snap id)))
         (list (cons ws-name root-dst)
               (cons (or (alist-get 'title b) "Base") nil))))
      ('page
       (let* ((pg (tabella-model--find-page snap id))
              (pid (and pg (plist-get pg :parent-id)))
              (bid (and pg (plist-get pg :base-id)))
              (parent-pg (and pid (tabella-model--find-page snap pid)))
              (parent-base (and bid (tabella-model--find-base snap bid))))
         (delq nil
               (list (cons ws-name (unless (equal id home-id) root-dst))
                     (when parent-base
                       (cons (alist-get 'title parent-base)
                             (list :kind 'base :id bid)))
                     (when parent-pg
                       (cons (plist-get parent-pg :title)
                             (list :kind 'page :id pid)))
                     (cons (or (and pg (plist-get pg :title)) "Page") nil)))))
      ('trash (list (cons ws-name root-dst) (cons "回收站" nil)))
      (_ (list (cons ws-name nil))))))

(defun tabella-views--main-topbar (model layout actions)
  "Render ultra-thin 1-line breadcrumb bar for the main canvas."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (target (etaf-value (plist-get model :target)))
         (tkind (plist-get target :kind))
         (tid (plist-get target :id))
         (favs (alist-get 'favorites (plist-get snap :workspace)))
         (pinned-p (and tid (member tid favs)))
         (crumbs (tabella-views--crumbs snap target))
         (sb-hidden (not (plist-get layout :show-sidebar)))
         (on-nav (plist-get actions :on-navigate))
         (on-pin (plist-get actions :on-toggle-pin))
         (on-toggle-sb (plist-get actions :on-toggle-sidebar))
         (on-edit-src (plist-get actions :on-edit-source))
         (on-split (plist-get actions :on-toggle-split)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
           :flex-shrink 0 :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
           :border-bottom (tabella-views-border :line-soft mode))
     (append
      (when sb-hidden
        (list
         (etaf-node 'box
                    (list :flex-shrink 0 :color (tabella-color :ink-2 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo "打开左侧导航栏（快捷键 \\）"
                          :role 'button :tab-index 0 :pointer 'hand
                          :on-press (lambda () (when on-toggle-sb (funcall on-toggle-sb))))
                    (list (etaf-node 'text nil (list "≡"))))))
      (list (etaf-view (etaf-region-badge :region-id 'main :shortcut "t")))
      (apply
       #'append
       (cl-mapcar
        (lambda (pair idx)
          (let ((lbl (car pair))
                (dst (cdr pair))
                (last-p (= idx (1- (length crumbs)))))
            (delq
             nil
             (list
              (when (> idx 0)
                (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
                           (list (etaf-node 'text nil (list "/")))))
              (etaf-node 'box
                         (append
                          (list :flex-shrink 0
                                :font-weight (if last-p 'bold 'normal)
                                :color (if last-p (tabella-color :ink-1 mode)
                                         (tabella-color :ink-2 mode)))
                          (when dst
                            (list :role 'button :tab-index 0 :pointer 'hand
                                  :hover-style (list :color (tabella-color :accent mode))
                                  :on-press (lambda () (when on-nav (funcall on-nav dst))))))
                         (list (etaf-node 'text nil (list (tabella-views-clip lbl 28)))))))))
        crumbs
        (number-sequence 0 (1- (length crumbs)))))
      (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))
      (when (eq tkind 'page)
        (list
         (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-2 mode)
                               :hover-style (list :color (tabella-color :accent mode))
                               :help-echo "切入原生 Markdown 编辑（快捷键 e）"
                               :role 'button :tab-index 0 :pointer 'hand
                               :on-press (lambda () (when on-edit-src (funcall on-edit-src tid))))
                    (list (etaf-node 'text nil (list "✎ 源码"))))
         (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-2 mode)
                               :hover-style (list :color (tabella-color :accent mode))
                               :help-echo "左右分屏实时预览（快捷键 v）"
                               :role 'button :tab-index 0 :pointer 'hand
                               :on-press (lambda () (when on-split (funcall on-split))))
                    (list (etaf-node 'text nil (list "◫ 分屏"))))))
      (list
       (etaf-node 'box (list :flex-shrink 0
                             :color (if pinned-p (tabella-color :warn mode)
                                      (tabella-color :ink-3 mode))
                             :font-weight (if pinned-p 'bold 'normal)
                             :help-echo (if pinned-p "取消收藏（快捷键 P）" "加入收藏（快捷键 P）")
                             :role 'button :tab-index 0 :pointer 'hand
                             :on-press (lambda () (when on-pin (funcall on-pin))))
                  (list (etaf-node 'text nil (list (if pinned-p "★" "☆"))))))))))

;;; ---------------------------------------------------------------------------
;;; On-Demand Side Peek (`r' region) & Center Peek
;;; ---------------------------------------------------------------------------

(defun tabella-views--peek-panel (model peek body-rows actions)
  "Render on-demand Side Peek (`r' region) reusing `tabella-views-page-content'."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (rid (plist-get peek :record-id))
         (bid (plist-get peek :base-id))
         (base (tabella-model--find-base snap bid))
         (data (plist-get peek :data))
         (on-close (plist-get actions :on-close-peek))
         (on-cycle (plist-get actions :on-cycle-peek))
         (on-full (plist-get actions :on-open-full-page))
         (on-edit-src (plist-get actions :on-edit-source)))
    (etaf-node
     'column
     (list :width 'stretch
           :height (if body-rows (list 'lh body-rows) 'stretch)
           :min-height '(lh 0)
           :background-color (tabella-color :canvas-bg mode)
           :border-left (tabella-views-border :line mode)
           :overflow 'hidden :item-gap '(lh 0)
           :region '(:id peek :label "详情抽屉" :key "r" :direct t
                         :neighbors (:left main))
           :ref 'tabella-peek)
     (list
      (etaf-node
       'flex
       (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
             :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 2)) :flex-shrink 0
             :border-bottom (tabella-views-border :line-soft mode))
       (list
        (etaf-view (etaf-region-badge :region-id 'peek :shortcut "r"))
        (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-2 mode)
                              :hover-style (list :color (tabella-color :accent mode))
                              :help-echo "关闭侧栏详情（Esc）"
                              :role 'button :tab-index 0 :pointer 'hand
                              :on-press (lambda () (when on-close (funcall on-close))))
                   (list (etaf-node 'text nil (list "» 关闭"))))
        (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-2 mode)
                              :hover-style (list :color (tabella-color :accent mode))
                              :help-echo "以全页模式打开"
                              :role 'button :tab-index 0 :pointer 'hand
                              :on-press (lambda () (when on-full (funcall on-full rid))))
                   (list (etaf-node 'text nil (list "⤢ 全页"))))
        (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                              :hover-style (list :color (tabella-color :accent mode))
                              :help-echo "切换 侧栏 / 居中 / 全页 形态（快捷键 O）"
                              :role 'button :tab-index 0 :pointer 'hand
                              :on-press (lambda () (when on-cycle (funcall on-cycle))))
                   (list (etaf-node 'text nil (list "◫ 侧栏 ▾"))))
        (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)
        (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-2 mode)
                              :hover-style (list :color (tabella-color :accent mode))
                              :help-echo "编辑 Markdown 源码（快捷键 e）"
                              :role 'button :tab-index 0 :pointer 'hand
                              :on-press (lambda () (when on-edit-src (funcall on-edit-src rid))))
                   (list (etaf-node 'text nil (list "✎ 源码"))))))
      (etaf-node
       'column
       (list :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
             :min-height '(lh 0) :overflow 'scroll
             :padding '((lh 0) (ch 2) (lh 1) (ch 2)))
       (list (tabella-views-page-content model data base t actions)))))))

(defun tabella-views--center-peek-dialog (model peek actions)
  "Render Center Peek modal dialog."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (bid (plist-get peek :base-id))
         (base (tabella-model--find-base snap bid))
         (data (plist-get peek :data)))
    (etaf-node
     'etaf-dialog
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

;;; ---------------------------------------------------------------------------
;;; Keyboard-Navigable `C-k' Command Palette
;;; ---------------------------------------------------------------------------

(defun tabella-views--command-palette (model actions)
  "Render Spotlight-style `C-k' Global Command Palette with arrow selection."
  (when (etaf-value (plist-get model :palette-open))
    (let* ((mode (etaf-value (plist-get model :theme-mode)))
           (snap (etaf-value (plist-get model :snapshot)))
           (q (or (etaf-value (plist-get model :palette-query)) ""))
           (items (seq-take
                   (tabella-query-search-workspace
                    (plist-get snap :pages)
                    (plist-get snap :bases)
                    (plist-get snap :records)
                    q)
                   12))
           (raw-idx (or (etaf-value (plist-get model :palette-idx)) 0))
           (sel-idx (if items (max 0 (min (1- (length items)) raw-idx)) 0))
           (on-pick (plist-get actions :on-palette-pick))
           (on-change (plist-get actions :on-palette-query))
           (on-close (plist-get actions :on-close-overlays)))
      (etaf-node
       'etaf-dialog
       (list :open t
             :title "快速跳转与搜索"
             :width '(ch 66)
             :compact t
             :close-label "关闭"
             :on-close on-close)
       (list
        (etaf-node
         'column
         (list :width 'stretch :item-gap '(lh 0))
         (append
          (list
           (etaf-node
            'flex
            (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                  :width 'stretch :padding '((lh 0) (ch 1))
                  :border (tabella-views-border :accent mode))
            (list
             (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :accent mode))
                        (list (etaf-node 'text nil (list "⌕"))))
             (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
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
                                        (lambda ()
                                          (interactive)
                                          (when-let* ((fn (plist-get actions :on-direction)))
                                            (funcall fn 'down)))
                                        "下一项")
                                  (list "C-p"
                                        (lambda ()
                                          (interactive)
                                          (when-let* ((fn (plist-get actions :on-direction)))
                                            (funcall fn 'up)))
                                        "上一项"))
                           :on-change on-change
                           :on-cancel (lambda (&optional _t)
                                        (when on-close (funcall on-close)))
                           :on-submit (lambda (_txt)
                                        (when (and items on-pick)
                                          (funcall on-pick (nth sel-idx items))))))))))
           (etaf-node 'box (list :height '(lh 1)) nil))
          (if items
              (cl-mapcar
               (lambda (item idx)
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
               items
               (number-sequence 0 (1- (length items))))
            (list
             (etaf-node 'box (list :padding '((lh 1) (ch 1)) :color (tabella-color :ink-3 mode))
                        (list (etaf-node 'text nil (list "未找到匹配的页面或记录")))))))))))))

;;; ---------------------------------------------------------------------------
;;; Complete In-Canvas Popover Suite (Zero Cryptic Minibuffer Prompts)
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

(defun tabella-views--popover-modal (model actions)
  "Render active in-canvas Popover dialog for Status, Column, Sort, Filter, Group."
  (when-let* ((pop (etaf-value (plist-get model :popover))))
    (let* ((mode (etaf-value (plist-get model :theme-mode)))
           (kind (plist-get pop :kind))
           (on-close (plist-get actions :on-close-overlays))
           (on-choose (plist-get actions :on-popover-choose))
           (on-col-act (plist-get actions :on-col-action))
           (on-sort-set (plist-get actions :on-sort-set))
           (on-filter-set (plist-get actions :on-filter-set))
           (on-group-set (plist-get actions :on-group-set))
           (on-type-pick (plist-get actions :on-prop-type-pick))
           (bg (tabella-color :canvas-bg mode)))
      (pcase kind
        ;; 1. Status / Select Picker
        ((or 'status 'select)
         (let* ((prop (plist-get pop :prop))
                (rid (plist-get pop :record-id))
                (key (alist-get 'key prop))
                (cur (plist-get pop :current))
                (opts (alist-get 'options prop))
                (is-status (eq kind 'status)))
           (etaf-node
            'etaf-dialog
            (list :open t
                  :title (format "选择%s" (or (alist-get 'name prop) key))
                  :width '(ch 38) :compact t :close-label "取消" :on-close on-close)
            (list
             (etaf-node
              'column (list :width 'stretch :item-gap '(lh 0))
              (if is-status
                  (apply
                   #'append
                   (mapcar
                    (lambda (g)
                      (let ((gopts (seq-filter (lambda (o) (equal (alist-get 'group o) g)) opts)))
                        (when gopts
                          (cons
                           (etaf-node 'box (list :padding '((lh 1) (ch 2) (lh 0) (ch 2))
                                                 :font-weight 'bold :color (tabella-color :ink-3 mode))
                                      (list (etaf-node 'text nil
                                                       (list (pcase g
                                                               ("todo" "待办 To-do")
                                                               ("in_progress" "进行中 In progress")
                                                               (_ "已完成 Complete"))))))
                           (mapcar
                            (lambda (o)
                              (let* ((nm (alist-get 'name o))
                                     (tone (or (alist-get 'tone o) "muted"))
                                     (sel (equal nm cur))
                                     (row-bg (if sel (tabella-color :select mode) bg)))
                                (etaf-node
                                 'flex
                                 (list :flex-direction 'row :align-items 'center
                                       :width 'stretch :height '(lh 1)
                                       :padding '((lh 0) (ch 2))
                                       :background-color (when sel row-bg)
                                       :hover-style (unless sel (list :background-color (tabella-color :hover mode)))
                                       :role 'button :tab-index 0 :pointer 'hand
                                       :on-press (lambda () (when on-choose (funcall on-choose rid key nm))))
                                 (list
                                  (tabella-views-pill nm tone mode t nil nil row-bg nil)
                                  (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)
                                  (etaf-node 'box (list :color (tabella-color :accent mode) :font-weight 'bold)
                                             (list (etaf-node 'text nil (list (if sel "✓" "")))))))))
                            gopts)))))
                    tabella-status-groups))
                (mapcar
                 (lambda (o)
                   (let* ((nm (alist-get 'name o))
                          (tone (or (alist-get 'tone o) "muted"))
                          (sel (equal nm cur))
                          (row-bg (if sel (tabella-color :select mode) bg)))
                     (etaf-node
                      'flex
                      (list :flex-direction 'row :align-items 'center
                            :width 'stretch :height '(lh 1)
                            :padding '((lh 0) (ch 2))
                            :background-color (when sel row-bg)
                            :hover-style (unless sel (list :background-color (tabella-color :hover mode)))
                            :role 'button :tab-index 0 :pointer 'hand
                            :on-press (lambda () (when on-choose (funcall on-choose rid key nm))))
                      (list
                       (tabella-views-pill nm tone mode nil nil nil row-bg nil)
                       (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)
                       (etaf-node 'box (list :color (tabella-color :accent mode) :font-weight 'bold)
                                  (list (etaf-node 'text nil (list (if sel "✓" "")))))))))
                 opts)))))))

        ;; 2. Column Header Action Menu
        ('col-menu
         (let* ((bid (plist-get pop :base-id))
                (key (plist-get pop :key))
                (name (or (plist-get pop :name) key))
                (is-title (equal key "title")))
           (etaf-node
            'etaf-dialog
            (list :open t :title (format "列「%s」操作" name)
                  :width '(ch 42) :compact t :close-label "关闭" :on-close on-close)
            (list
             (etaf-node
              'column (list :width 'stretch :item-gap '(lh 0))
              (delq
               nil
               (list
                (tabella-views--menu-row "↑" "按此列升序排列" "A → Z" mode
                                         (lambda () (when on-col-act (funcall on-col-act bid key 'sort-asc))))
                (tabella-views--menu-row "↓" "按此列降序排列" "Z → A" mode
                                         (lambda () (when on-col-act (funcall on-col-act bid key 'sort-desc))))
                (tabella-views--menu-row "Σ" "切换底部统计方式" "Calculate" mode
                                         (lambda () (when on-col-act (funcall on-col-act bid key 'cycle-calc))))
                (unless is-title
                  (tabella-views--menu-row "⇄" "转换字段类型" "无损转换" mode
                                           (lambda () (when on-col-act (funcall on-col-act bid key 'convert-type)))))
                (unless is-title
                  (tabella-views--menu-row "⊘" "在当前视图隐藏此列" nil mode
                                           (lambda () (when on-col-act (funcall on-col-act bid key 'hide))))))))))))

        ;; 3. Sort Popover
        ('sort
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
            'etaf-dialog
            (list :open t :title "排序方式"
                  :width '(ch 48) :compact t :close-label "关闭" :on-close on-close)
            (list
             (etaf-node
              'column (list :width 'stretch :item-gap '(lh 0))
              (append
               (mapcar
                (lambda (p)
                  (let* ((k (alist-get 'key p))
                         (nm (or (alist-get 'name p) k))
                         (ic (tabella-schema-type-icon (alist-get 'type p)))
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
                props)
               (list
                (tabella-views-hrule :line-soft mode)
                (tabella-views--menu-row "×" "清除当前排序" nil mode
                                         (lambda () (when on-sort-set (funcall on-sort-set bid vid nil nil)))))))))))

        ;; 4. Quick Filter Popover
        ('filter
         (let* ((proj (tabella-model-base-projection model))
                (base (plist-get proj :base))
                (view (plist-get proj :view))
                (bid (alist-get 'id base))
                (vid (alist-get 'id view))
                (status-prop (tabella-schema-find-property base "status"))
                (prio-prop (tabella-schema-find-property base "priority"))
                (done-prop (tabella-schema-find-property base "done")))
            (etaf-node
             'etaf-dialog
             (list :open t :title "快捷筛选"
                   :width '(ch 60) :compact t :close-label "关闭" :on-close on-close)
            (list
             (etaf-node
              'column (list :width 'stretch :item-gap '(lh 0))
              (delq
               nil
               (list
                (when status-prop
                  (etaf-node 'box (list :padding '((lh 0) (ch 2)) :font-weight 'bold
                                        :color (tabella-color :ink-3 mode))
                             (list (etaf-node 'text nil (list "按状态筛选")))))
                (when status-prop
                  (etaf-node
                   'flex (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                               :width 'stretch :padding '((lh 0) (ch 2) (lh 1) (ch 2)))
                   (append
                    (mapcar
                     (lambda (o)
                       (let ((nm (alist-get 'name o)))
                         (tabella-views-pill
                          nm (or (alist-get 'tone o) "muted") mode t
                          (lambda () (when on-filter-set (funcall on-filter-set bid vid "status" "eq" nm)))
                          nil bg nil)))
                     (alist-get 'options status-prop))
                    (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)))))
                (when prio-prop
                  (etaf-node 'box (list :padding '((lh 0) (ch 2)) :font-weight 'bold
                                        :color (tabella-color :ink-3 mode))
                             (list (etaf-node 'text nil (list "按优先级筛选")))))
                (when prio-prop
                  (etaf-node
                   'flex (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1))
                               :width 'stretch :padding '((lh 0) (ch 2) (lh 1) (ch 2)))
                   (append
                    (mapcar
                     (lambda (o)
                       (let ((nm (alist-get 'name o)))
                         (tabella-views-pill
                          nm (or (alist-get 'tone o) "muted") mode nil
                          (lambda () (when on-filter-set (funcall on-filter-set bid vid "priority" "eq" nm)))
                          nil bg nil)))
                     (alist-get 'options prio-prop))
                    (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)))))
                (when done-prop
                  (tabella-views--menu-row "☑" "仅看已完成" "done = true" mode
                                           (lambda () (when on-filter-set (funcall on-filter-set bid vid "done" "eq" t)))))
                (when done-prop
                  (tabella-views--menu-row "☐" "仅看未完成" "done = false" mode
                                           (lambda () (when on-filter-set (funcall on-filter-set bid vid "done" "neq" t)))))
                (tabella-views-hrule :line-soft mode)
                (tabella-views--menu-row "⌕" "按标题关键词筛选…" nil mode
                                         (lambda () (when on-filter-set (funcall on-filter-set bid vid 'prompt-keyword nil nil))))
                (tabella-views--menu-row "×" "清除全部筛选" nil mode
                                         (lambda () (when on-filter-set (funcall on-filter-set bid vid nil nil nil)))))))))))

        ;; 5. Board Group-by Popover
        ('group
         (let* ((proj (tabella-model-base-projection model))
                (base (plist-get proj :base))
                (view (plist-get proj :view))
                (bid (alist-get 'id base))
                (vid (alist-get 'id view))
                (cur-g (or (alist-get 'group_by view) "status"))
                (show-hid (plist-get (etaf-value (plist-get model :board-sel)) :show-hidden))
                (groupable (seq-filter (lambda (p) (member (alist-get 'type p) '("status" "select" "checkbox")))
                                       (tabella-schema-properties base))))
           (etaf-node
            'etaf-dialog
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

        ;; 6. Property Type Picker (for Add Property or Convert Type)
        ('prop-type
         (let* ((bid (plist-get pop :base-id))
                (mode-act (plist-get pop :mode))
                (key (plist-get pop :key))
                (title (if (eq mode-act 'convert)
                           (format "将「%s」转换为类型" key)
                         "选择新属性列类型")))
           (etaf-node
            'etaf-dialog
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
               tabella-views--prop-type-choices))))))))))

;;; ---------------------------------------------------------------------------
;;; Trash / Archive Restore View
;;; ---------------------------------------------------------------------------

(defun tabella-views--trash-view (model actions)
  "Render archived pages & records with one-click Restore."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (arch-pages (seq-filter (lambda (p) (plist-get p :archived)) (plist-get snap :pages)))
         (arch-recs (seq-filter (lambda (r) (and (plist-get r :archived)
                                                 (not (plist-get r :page-id))))
                                (plist-get snap :records)))
         (on-restore-page (plist-get actions :on-restore-page))
         (on-restore-rec (plist-get actions :on-restore-record)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 1) :padding '((lh 1) (ch 2)))
     (append
      (list (etaf-node 'box (list :font-weight 'bold
                                  :font-size 1.35 ; font-size-allow: document-heading
                                  :color (tabella-color :ink-1 mode))
                       (list (etaf-node 'text nil (list "⌫ 回收站")))))
      (if (and (null arch-pages) (null arch-recs))
          (list (etaf-node 'box (list :padding '((lh 2) (ch 2))
                                      :border (tabella-views-border :line-soft mode)
                                      :background-color (tabella-color :header-bg mode)
                                      :color (tabella-color :ink-3 mode))
                           (list (etaf-node 'text nil (list "回收站为空，没有已归档的页面或记录。")))))
        (append
         (mapcar
          (lambda (pg)
            (let ((pid (plist-get pg :id)))
              (tabella-views--nav-card
               "◫" (plist-get pg :title) "点击恢复" mode
               (lambda () (when on-restore-page (funcall on-restore-page pid))))))
          arch-pages)
         (mapcar
          (lambda (rec)
            (let ((rid (plist-get rec :id)))
              (tabella-views--nav-card
               "·" (plist-get rec :title) "点击恢复" mode
               (lambda () (when on-restore-rec (funcall on-restore-rec rid))))))
          arch-recs)))))))

;;; ---------------------------------------------------------------------------
;;; Root Application Shell Component
;;; ---------------------------------------------------------------------------

(etaf-define-component tabella-shell (&key model keys help actions)
  "Render Tabella's modern 2-pane canvas + on-demand Peek shell."
  :setup
  (etaf-theme-provide (tabella-theme (plist-get model :theme-mode)))
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (cols (etaf-value (plist-get model :width)))
         (width-px (etaf-value (plist-get model :width-px)))
         (rows (etaf-value (plist-get model :height)))
         (body-rows (max 10 (1- rows)))
         (sb-open (etaf-value (plist-get model :sidebar-open)))
         (sb-pref (etaf-value (plist-get model :sidebar-width)))
         (sb-drawer (etaf-value (plist-get model :sidebar-drawer)))
         (peek (etaf-value (plist-get model :peek)))
         (layout (tabella-model-layout cols rows sb-pref sb-open
                                       (not (null peek))
                                       (and peek (plist-get peek :style))))
         (show-sb (plist-get layout :show-sidebar))
         (sb-cols (plist-get layout :sidebar-cols))
         (show-main (plist-get layout :show-main))
         (main-cols (plist-get layout :main-cols))
         (show-side-peek (plist-get layout :show-side-peek))
         (peek-cols (plist-get layout :peek-cols))
         (show-center-peek (plist-get layout :show-center-peek))
         (narrow-p (eq (plist-get layout :tier) 'narrow))
         (target (etaf-value (plist-get model :target)))
         (tkind (plist-get target :kind))
         (snap (etaf-value (plist-get model :snapshot)))
         (char-px (max 6 (/ (float (max 40 width-px)) (max 40 cols))))
         (sb-px (round (* sb-cols char-px)))
         (peek-px (round (* peek-cols char-px)))
         (reading-w (min (max 42 (- main-cols 4))
                         (or (etaf-value (plist-get model :reading-width)) 78)))
         (wide-footer (>= cols 110))
         (status-msg (etaf-value (plist-get model :status-msg)))
         (base-proj (when (eq tkind 'base)
                      (tabella-model-base-projection model)))
         (page-data (when (eq tkind 'page)
                      (etaf-value (plist-get model :page-data))))
         (status-left
          (cond
           ((and (stringp status-msg) (not (string-empty-p status-msg)))
            status-msg)
           ((eq tkind 'base)
            (let* ((b (plist-get base-proj :base))
                   (v (plist-get base-proj :view))
                   (cnt (length (plist-get base-proj :records))))
              (format "%s · %s · %d 条记录%s"
                      (or (and b (or (alist-get 'title b) (alist-get 'name b))) "数据表")
                      (or (and v (alist-get 'name v)) "Table")
                      cnt
                      (if peek " · 详情已展开" ""))))
           ((eq tkind 'page)
            (let* ((pg (plist-get page-data :page))
                   (pid (and pg (plist-get pg :id)))
                   (kids (if pid
                             (length (seq-filter
                                      (lambda (p)
                                        (and (not (plist-get p :archived))
                                             (equal (plist-get p :parent-id) pid)))
                                      (plist-get snap :pages)))
                           0)))
              (format "%s · 页面%s"
                      (tabella-views-clip (or (and pg (plist-get pg :title)) "页面") 26)
                      (if (> kids 0) (format " · %d 子页" kids) ""))))
           ((eq tkind 'trash) "回收站")
           (t "Tabella")))
         (hint-items (pcase tkind
                       ('base '(("↑↓←→" . "移动") ("RET" . "编辑") ("o" . "详情")
                                ("a" . "新建") ("C-k" . "快搜")))
                       (_ '(("a" . "插块") ("e" . "源码") ("v" . "分屏")
                            ("C-k" . "快搜") ("[/]" . "历史"))))))
    (etaf-node
      'flex
      (list :flex-direction 'column
            :width (list 'px width-px)
            :height (list 'lh rows)
            :box-sizing 'border-box :overflow 'hidden
            :background-color (tabella-color :canvas-bg mode)
            :color (tabella-color :ink-1 mode)
            :keys keys
            :help help
            :on-direction (plist-get actions :on-direction)
            :on-dismiss (plist-get actions :on-dismiss))
      (delq
       nil
       (list
        ;; Main body row (full-height Sidebar + Resizer + Main Canvas + on-demand Side Peek)
        (etaf-node
         'flex
         (list :flex-direction 'row :align-items 'stretch
               :width 'stretch :height (list 'lh body-rows)
               :flex-grow 1 :flex-basis '(lh 0)
               :min-height '(lh 0) :overflow 'hidden)
         (delq
          nil
          (list
           ;; Full-Height Collapsible Sidebar (wide only)
           (when show-sb
             (etaf-node 'box
                        (list :width (list 'px sb-px) :height (list 'lh body-rows)
                              :flex-shrink 0 :overflow 'hidden)
                        (list (tabella-views--sidebar model sb-cols body-rows actions))))
           ;; Thin draggable sidebar resizer
           (when show-sb
             (etaf-view
              (etaf-pane-resizer
               :ref 'tabella-sidebar-resizer
               :side 'right
               :size sb-px
               :min (round (* 18 char-px))
               :max (round (* 36 char-px))
               :on-change (lambda (px)
                            (etaf-set-value (plist-get model :sidebar-width)
                                            (max 18 (min 36 (round (/ (float px) char-px))))))
               :on-end (lambda (px)
                         (etaf-set-value (plist-get model :sidebar-width)
                                         (max 18 (min 36 (round (/ (float px) char-px)))))))))
           ;; Central Main Canvas (`t' region)
           (when show-main
             (etaf-node
              'column
              (list :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
                    :height (list 'lh body-rows) :min-height '(lh 0) :overflow 'hidden
                    :item-gap '(lh 0)
                    :region '(:id main :label "主画布" :key "t" :direct t
                                  :neighbors (:left sidebar :right peek))
                    :ref 'tabella-main)
              (list
               (tabella-views--main-topbar model layout actions)
               (etaf-node
                'column
                (list :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
                      :min-height '(lh 0) :overflow 'scroll :item-gap '(lh 0)
                      :padding (if narrow-p '((lh 0) (ch 1) (lh 2) (ch 1))
                                 '((lh 0) (ch 3) (lh 2) (ch 3))))
                (list
                 (pcase tkind
                   ('page
                    (let* ((pdata page-data)
                           (pg (plist-get pdata :page))
                           (bid (and pg (plist-get pg :base-id)))
                           (base (and bid (tabella-model--find-base snap bid)))
                           (rec (and bid (tabella-model--find-record snap (plist-get pg :id))))
                           (enriched (list :page pg :record rec
                                           :body (plist-get pdata :body)
                                           :doc (plist-get pdata :doc))))
                      (etaf-node
                       'flex
                       (list :flex-direction 'row :justify-content 'center :width 'stretch)
                       (list
                        (etaf-node 'box
                                   (list :width (if narrow-p 'stretch (list 'ch reading-w)))
                                   (list (tabella-views-page-content
                                          model enriched base narrow-p actions)))))))
                   ('base
                    (let ((proj base-proj))
                      (cond
                       ((null proj)
                        (etaf-view
                         (etaf-empty :title "未找到数据表"
                                     :description "点击左侧「数据表 +」新建第一张表")))
                       ((equal (plist-get proj :view-type) "board")
                        (tabella-views-board
                         model proj (max 36 (- main-cols (if narrow-p 2 6))) narrow-p actions))
                       (t
                        (tabella-views-table
                         model proj (max 36 (- main-cols (if narrow-p 2 6))) actions)))))
                   ('trash (tabella-views--trash-view model actions))
                   (_
                    (etaf-node
                     'box
                     (list :width 'stretch :padding '((lh 4) (ch 2)))
                     (list
                      (etaf-view
                       (etaf-empty :title "欢迎来到 Tabella"
                                   :description "点击下方按钮新建第一个页面，或从左侧新建数据表"
                                   :action-label "+ 新建页面"
                                   :on-action (plist-get actions :on-new-page))))))))))))
           ;; On-Demand Right Side Peek Drawer (`r' region; 0 width when closed!)
           (when show-side-peek
             (etaf-node 'box
                        (list :width (if show-main (list 'px peek-px) 'stretch)
                              :flex-grow (if show-main 0 1)
                              :height (list 'lh body-rows) :flex-shrink 0 :overflow 'hidden)
                        (list (tabella-views--peek-panel model peek body-rows actions)))))))
        ;; Responsive Left Sidebar Drawer on Medium / Narrow frames
        (when (and sb-drawer (not show-sb))
          (etaf-node
           'etaf-dialog
           (list :open t
                 :title "导航栏"
                 :width '(ch 34)
                 :height '(lh 26)
                 :compact t
                 :close-label "关闭"
                 :on-close (plist-get actions :on-close-overlays))
           (list (etaf-node 'box (list :width 'stretch :height '(lh 22))
                            (list (tabella-views--sidebar model 30 22 actions))))))
        ;; Center Peek Modal
        (when show-center-peek
          (tabella-views--center-peek-dialog model peek actions))
        ;; Spotlight-style Command Palette Modal (`C-k')
        (tabella-views--command-palette model actions)
        ;; Slash-style Block Insert Modal (`a' on Page)
        (tabella-views-block-menu model actions)
        ;; Complete In-Canvas Popover Suite
        (tabella-views--popover-modal model actions)
        ;; Bottom single-line status + reactive ETAF key-hint bar above mode-line
        (etaf-node
         'flex
         (list :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1) :flex-shrink 0
               :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 2))
               :border-top (tabella-views-border :line-soft mode)
               :background-color (tabella-color :sidebar-bg mode))
         (list
          (etaf-node 'box
                     (list :flex-shrink 0 :max-width '(ch 46)
                           :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                           :color (if (and (stringp status-msg)
                                           (not (string-empty-p status-msg)))
                                      (tabella-color :accent mode)
                                    (tabella-color :ink-3 mode)))
                     (list (etaf-node 'text nil (list status-left))))
          (etaf-node 'box
                     (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                           :height '(lh 1) :overflow 'hidden)
                     (list (etaf-view
                            (etaf-key-hint-bar :items hint-items
                                               :show-regions wide-footer
                                               :show-numbers t
                                               :show-core wide-footer))))
          (when wide-footer
            (etaf-node 'box
                       (list :flex-shrink 0 :height '(lh 1)
                             :color (tabella-color :ink-3 mode)
                             :hover-style (list :color (tabella-color :accent mode))
                             :role 'button :tab-index 0 :pointer 'hand
                             :help-echo "打开快速搜索（C-k）"
                             :on-press (lambda ()
                                         (when-let* ((fn (plist-get actions :on-open-palette)))
                                           (funcall fn))))
                       (list (etaf-node 'text nil (list "C-k 搜索 · ? 快捷键"))))))))))))

(defun tabella-view-root (model keys help actions)
  "Build the single-canvas root View for MODEL."
  (etaf-view (tabella-shell :model model :keys keys :help help :actions actions)))

(provide 'tabella-views-shell)
;;; tabella-views-shell.el ends here
