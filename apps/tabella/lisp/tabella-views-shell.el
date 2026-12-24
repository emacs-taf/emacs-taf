;;; tabella-views-shell.el --- Notion-faithful 2-pane shell, sidebar, main canvas, and Peek -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes Tabella's modern two-pane canvas with isolated reactive sub-panes:
;; full-height collapsible left Sidebar (`tabella-views--sidebar-pane', `w'),
;; wide Main Canvas (`tabella-views--main-pane', `t') with clickable breadcrumb
;; topbar and isolated Table/Board views, on-demand Side Peek (`r'), modals
;; (`tabella-views-modals'), and calm status + reactive key-hint footer above
;; the preserved native Emacs mode-line.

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
(require 'tabella-views-modals)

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
          (setq out (nconc (nreverse (tabella-views--page-tree-rows
                                      pages collapsed pid (1+ d)))
                           out)))))
    (nreverse out)))

(defun tabella-views--sidebar-item
    (icon label active-p indent-ch right-str mode on-press &optional toggle-fn arrow)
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

(defun tabella-views--sidebar-section-heading (title help mode on-add)
  "Render sidebar section header TITLE with `+` button invoking ON-ADD."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center :width 'stretch
         :padding '((lh 1) (ch 2) (lh 0) (ch 2)))
   (list
    (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                          :font-weight 'bold :color (tabella-color :ink-3 mode))
               (list (etaf-node 'text nil (list title))))
    (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo help
                          :role 'button :tab-index 0 :pointer 'hand
                          :on-press (lambda () (when on-add (funcall on-add))))
               (list (etaf-node 'text nil (list "+")))))))

(defun tabella-views--sidebar-fav-item
    (fid snap tkind tid label-budget mode actions)
  "Render one favorite entry for FID inside Sidebar."
  (let ((b (tabella-model--find-base snap fid))
        (pg (tabella-model--find-page snap fid))
        (on-open-base (plist-get actions :on-open-base))
        (on-open-page (plist-get actions :on-open-page)))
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

(defun tabella-views--sidebar-tree-body
    (snap favs tree-rows collapsed tkind tid label-budget mode actions)
  "Render scrollable Favorites, Pages, and Bases sections inside Sidebar."
  (let ((bases (plist-get snap :bases))
        (records (plist-get snap :records))
        (on-open-page (plist-get actions :on-open-page))
        (on-open-base (plist-get actions :on-open-base))
        (on-new-page (plist-get actions :on-new-page))
        (on-new-base (plist-get actions :on-new-base))
        (on-toggle-col (plist-get actions :on-toggle-page-collapse)))
    (etaf-node
     'column
     (list :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
           :min-height '(lh 0) :overflow 'scroll :item-gap '(lh 0))
     (append
      (when favs
        (cons
         (etaf-node 'box (list :padding '((lh 1) (ch 2) (lh 0) (ch 2))
                               :font-weight 'bold :color (tabella-color :ink-3 mode))
                    (list (etaf-node 'text nil (list "收藏"))))
         (delq nil
               (mapcar (lambda (fid)
                         (tabella-views--sidebar-fav-item
                          fid snap tkind tid label-budget mode actions))
                       favs))))
      (cons
       (tabella-views--sidebar-section-heading "页面" "新建页面" mode on-new-page)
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
             (* depth 2) nil mode
             (lambda () (when on-open-page (funcall on-open-page pid)))
             (when has-kids (lambda () (when on-toggle-col (funcall on-toggle-col pid))))
             (cond ((not has-kids) " ") (is-col "▸") (t "▾")))))
        tree-rows))
      (cons
       (tabella-views--sidebar-section-heading "数据表" "新建数据表" mode on-new-base)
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
             0 (number-to-string cnt) mode
             (lambda () (when on-open-base (funcall on-open-base bid))))))
        (seq-remove (lambda (b) (eq (alist-get 'archived b) t)) bases)))))))

(defun tabella-views--sidebar (model sb-cols body-rows actions)
  "Render full-height collapsible left Sidebar with bottom-pinned Trash & status."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (ws (plist-get snap :workspace))
         (ws-name (or (alist-get 'name ws) "Tabella"))
         (favs (alist-get 'favorites ws))
         (pages (plist-get snap :pages))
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
         (on-open-trash (plist-get actions :on-open-trash))
         (on-new-page (plist-get actions :on-new-page))
         (on-palette (plist-get actions :on-open-palette))
         (on-toggle-sb (plist-get actions :on-toggle-sidebar))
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
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
              :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1)) :flex-shrink 0)
        (list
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
       (tabella-views--sidebar-item
        "⌕" "快速搜索" nil 0 "C-k" mode
        (lambda () (when on-palette (funcall on-palette))))
       (when home-id
         (tabella-views--sidebar-item
          "⌂" "工作区主页" (and (eq tkind 'page) (equal tid home-id)) 0 nil mode
          (lambda () (when on-open-page (funcall on-open-page home-id)))))
       (tabella-views-hrule :line-soft mode)
       (tabella-views--sidebar-tree-body
        snap favs tree-rows collapsed tkind tid label-budget mode actions)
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

(etaf-define-component tabella-views--sidebar-pane (&key model sb-cols body-rows actions)
  "Isolated left Sidebar component immune to `:table-sel' cursor updates."
  :render
  (tabella-views--sidebar model sb-cols body-rows actions))

;;; ---------------------------------------------------------------------------
;;; Ultra-thin 1-line Clickable Breadcrumb Topbar & Main Canvas (`t' region)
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

(defun tabella-views--crumb-nodes (crumbs mode on-nav)
  "Render breadcrumb link nodes for CRUMBS."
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
    (number-sequence 0 (1- (length crumbs))))))

(defun tabella-views--main-topbar (model sb-hidden actions)
  "Render ultra-thin 1-line breadcrumb bar for the main canvas."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (target (etaf-value (plist-get model :target)))
         (tkind (plist-get target :kind))
         (tid (plist-get target :id))
         (favs (alist-get 'favorites (plist-get snap :workspace)))
         (pinned-p (and tid (member tid favs)))
         (crumbs (tabella-views--crumbs snap target))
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
      (tabella-views--crumb-nodes crumbs mode on-nav)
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

(defun tabella-views--trash-view (model actions)
  "Render archived pages & records with one-click Restore."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (snap (etaf-value (plist-get model :snapshot)))
         (arch-pages (seq-filter (lambda (p) (plist-get p :archived))
                                 (plist-get snap :pages)))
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
                           (list (etaf-node 'text nil
                                            (list "回收站为空，没有已归档的页面或记录。")))))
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

(defun tabella-views--main-canvas-body (model narrow-p main-cols reading-w actions)
  "Render main canvas interior for Page, Base (Table/Board), Trash, or Empty."
  (let* ((target (etaf-value (plist-get model :target)))
         (tkind (plist-get target :kind))
         (snap (etaf-value (plist-get model :snapshot))))
    (pcase tkind
      ('page
       (let* ((pdata (etaf-value (plist-get model :page-data)))
              (pg (plist-get pdata :page))
              (bid (and pg (plist-get pg :base-id)))
              (base (and bid (tabella-model--find-base snap bid)))
              (rec (and bid (tabella-model--find-record snap (plist-get pg :id))))
              (enriched (list :page pg :record rec
                              :body (plist-get pdata :body)
                              :doc (plist-get pdata :doc))))
         (etaf-node
          'flex (list :flex-direction 'row :justify-content 'center :width 'stretch)
          (list
           (etaf-node 'box
                      (list :width (if narrow-p 'stretch (list 'ch reading-w)))
                      (list (tabella-views-page-content
                             model enriched base narrow-p actions)))))))
      ('base
       (let ((proj (tabella-model-base-projection model))
             (avail (max 36 (- main-cols (if narrow-p 2 6)))))
         (cond
          ((null proj)
           (etaf-view
            (etaf-ui-empty :title "未找到数据表"
                           :description "点击左侧「数据表 +」新建第一张表")))
          ((equal (plist-get proj :view-type) "board")
           (tabella-views-board model proj avail narrow-p actions))
          (t
           (tabella-views-table model proj avail actions)))))
      ('trash (tabella-views--trash-view model actions))
      (_
       (etaf-node
        'box (list :width 'stretch :padding '((lh 4) (ch 2)))
        (list
         (etaf-view
          (etaf-ui-empty :title "欢迎来到 Tabella"
                         :description "点击下方按钮新建第一个页面，或从左侧新建数据表"
                         :action-label "+ 新建页面"
                         :on-action (plist-get actions :on-new-page)))))))))

(etaf-define-component tabella-views--main-pane
    (&key model sb-hidden body-rows narrow-p main-cols reading-w actions)
  "Isolated Main Canvas component (`t' region) mounting Table/Board/Page views."
  :render
  (etaf-node
   'column
   (list :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
         :height (list 'lh body-rows) :min-height '(lh 0) :overflow 'hidden
         :item-gap '(lh 0)
         :region '(:id main :label "主画布" :key "t" :direct t
                       :neighbors (:left sidebar :right peek))
         :ref 'tabella-main)
   (list
    (tabella-views--main-topbar model sb-hidden actions)
    (etaf-node
     'column
     (list :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
           :min-height '(lh 0) :overflow 'scroll :item-gap '(lh 0)
           :padding (if narrow-p '((lh 0) (ch 1) (lh 2) (ch 1))
                      '((lh 0) (ch 3) (lh 2) (ch 3))))
     (list
      (tabella-views--main-canvas-body
       model narrow-p main-cols reading-w actions))))))

;;; ---------------------------------------------------------------------------
;;; On-Demand Side Peek (`r' region) & Bottom Status Footer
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

(defun tabella-views--status-left-text (model tkind peek)
  "Compute left summary string for the single-line bottom status bar."
  (let ((status-msg (etaf-value (plist-get model :status-msg))))
    (cond
     ((and (stringp status-msg) (not (string-empty-p status-msg))) status-msg)
     ((eq tkind 'base)
      (let* ((proj (tabella-model-base-projection model))
             (b (plist-get proj :base))
             (v (plist-get proj :view))
             (cnt (length (plist-get proj :records))))
        (format "%s · %s · %d 条记录%s"
                (or (and b (or (alist-get 'title b) (alist-get 'name b))) "数据表")
                (or (and v (alist-get 'name v)) "Table")
                cnt (if peek " · 详情已展开" ""))))
     ((eq tkind 'page)
      (let* ((pdata (etaf-value (plist-get model :page-data)))
             (snap (etaf-value (plist-get model :snapshot)))
             (pg (plist-get pdata :page))
             (pid (and pg (plist-get pg :id)))
             (kids (if pid
                       (seq-count (lambda (p)
                                    (and (not (plist-get p :archived))
                                         (equal (plist-get p :parent-id) pid)))
                                  (plist-get snap :pages))
                     0)))
        (format "%s · 页面%s"
                (tabella-views-clip (or (and pg (plist-get pg :title)) "页面") 26)
                (if (> kids 0) (format " · %d 子页" kids) ""))))
     ((eq tkind 'trash) "回收站")
     (t "Tabella"))))

(defun tabella-views--footer-bar (model tkind peek wide-footer mode actions)
  "Render bottom single-line status + reactive key-hint bar above mode-line."
  (let* ((status-msg (etaf-value (plist-get model :status-msg)))
         (status-left (tabella-views--status-left-text model tkind peek))
         (hint-items (pcase tkind
                       ('base '(("↑↓←→" . "移动") ("RET" . "编辑") ("o" . "详情")
                                ("a" . "新建") ("C-k" . "快搜")))
                       (_ '(("a" . "插块") ("e" . "源码") ("v" . "分屏")
                            ("C-k" . "快搜") ("[/]" . "历史"))))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 2))
           :border-top (tabella-views-border :line-soft mode)
           :background-color (tabella-color :sidebar-bg mode))
     (delq
      nil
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
                         (etaf-ui-key-hint-bar :items hint-items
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
                    (list (etaf-node 'text nil (list "C-k 搜索 · ? 快捷键"))))))))))

;;; ---------------------------------------------------------------------------
;;; Root Application Shell Component
;;; ---------------------------------------------------------------------------

(defun tabella-views--shell-body-row
    (model layout body-rows char-px reading-w peek actions)
  "Render main horizontal workspace row (Sidebar + Resizer + Main + Side Peek)."
  (let* ((show-sb (plist-get layout :show-sidebar))
         (sb-cols (plist-get layout :sidebar-cols))
         (show-main (plist-get layout :show-main))
         (main-cols (plist-get layout :main-cols))
         (show-side-peek (plist-get layout :show-side-peek))
         (peek-cols (plist-get layout :peek-cols))
         (narrow-p (eq (plist-get layout :tier) 'narrow))
         (sb-px (round (* sb-cols char-px)))
         (peek-px (round (* peek-cols char-px)))
         (on-resize-sb
          (lambda (px)
            (etaf-set-value (plist-get model :sidebar-width)
                            (max 18 (min 36 (round (/ (float px) char-px))))))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'stretch
           :width 'stretch :height (list 'lh body-rows)
           :flex-grow 1 :flex-basis '(lh 0)
           :min-height '(lh 0) :overflow 'hidden)
     (delq
      nil
      (list
       (when show-sb
         (etaf-node 'box
                    (list :width (list 'px sb-px) :height (list 'lh body-rows)
                          :flex-shrink 0 :overflow 'hidden)
                    (list (etaf-node 'tabella-views--sidebar-pane
                                     (list :key 'sidebar-pane :model model
                                           :sb-cols sb-cols :body-rows body-rows
                                           :actions actions)
                                     nil))))
       (when show-sb
         (etaf-view
          (etaf-ui-pane-resizer
           :ref 'tabella-sidebar-resizer :side 'right :size sb-px
           :min (round (* 18 char-px)) :max (round (* 36 char-px))
           :on-change on-resize-sb :on-end on-resize-sb)))
       (when show-main
         (etaf-node 'tabella-views--main-pane
                    (list :key 'main-pane :model model
                          :sb-hidden (not show-sb) :body-rows body-rows
                          :narrow-p narrow-p :main-cols main-cols
                          :reading-w reading-w :actions actions)
                    nil))
       (when show-side-peek
         (etaf-node 'box
                    (list :width (if show-main (list 'px peek-px) 'stretch)
                          :flex-grow (if show-main 0 1)
                          :height (list 'lh body-rows) :flex-shrink 0 :overflow 'hidden)
                    (list (tabella-views--peek-panel model peek body-rows actions)))))))))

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
         (main-cols (plist-get layout :main-cols))
         (show-center-peek (plist-get layout :show-center-peek))
         (tkind (plist-get (etaf-value (plist-get model :target)) :kind))
         (char-px (max 6 (/ (float (max 40 width-px)) (max 40 cols))))
         (reading-w (min (max 42 (- main-cols 4))
                         (or (etaf-value (plist-get model :reading-width)) 78))))
    (etaf-node
     'flex
     (list :flex-direction 'column
           :width (list 'px width-px)
           :height (list 'lh rows)
           :box-sizing 'border-box :overflow 'hidden
           :background-color (tabella-color :canvas-bg mode)
           :color (tabella-color :ink-1 mode)
           :keys keys :help help
           :on-direction (plist-get actions :on-direction)
           :on-dismiss (plist-get actions :on-dismiss))
     (delq
      nil
      (list
       (tabella-views--shell-body-row
        model layout body-rows char-px reading-w peek actions)
       (when (and sb-drawer (not show-sb))
         (etaf-node
          'etaf-ui-dialog
          (list :open t :title "导航栏" :width '(ch 34) :height '(lh 26)
                :compact t :close-label "关闭"
                :on-close (plist-get actions :on-close-overlays))
          (list (etaf-node 'box (list :width 'stretch :height '(lh 22))
                           (list (tabella-views--sidebar model 30 22 actions))))))
       (when show-center-peek
         (tabella-views--center-peek-dialog model peek actions))
       (tabella-views--command-palette model actions)
       (tabella-views-block-menu model actions)
       (tabella-views--popover-modal model actions)
       (tabella-views--footer-bar model tkind peek (>= cols 110) mode actions))))))

(defun tabella-view-root (model keys help actions)
  "Build the single-canvas root View for MODEL."
  (etaf-view (tabella-shell :model model :keys keys :help help :actions actions)))

(provide 'tabella-views-shell)
;;; tabella-views-shell.el ends here
