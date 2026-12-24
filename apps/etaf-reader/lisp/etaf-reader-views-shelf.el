;;; etaf-reader-views-shelf.el --- Shelf sidebar, toolbar, grid and list Views -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure renderers for the shelf sidebar, filter chips, toolbar, book cover
;; shelves, responsive list view, and pagination footer of `etaf-reader'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-reader-theme)
(require 'etaf-reader-model)
(require 'etaf-reader-navigation)
(require 'etaf-reader-views-reading)

(defconst etaf-reader--cover-rows 7
  "Default text lines a shelf cover occupies.")

(defconst etaf-reader--cover-columns 12
  "Character columns a shelf cover occupies.")

(defconst etaf-reader--cover-tints
  '((:accent-soft :accent-text) (:green-soft :green) (:orange-soft :orange)
    (:purple-soft :purple) (:red-soft :red) (:panel2 :muted))
  "Fill and ink of a generated cover, paired by tone.")

(defun etaf-reader--cover-path (book)
  "Return BOOK's cached cover file name, or nil."
  (let ((cover (plist-get book :cover)))
    (unless (or (null cover) (string-empty-p cover))
      (expand-file-name
       cover (etaf-reader--cache-book-directory (plist-get book :id))))))

(defun etaf-reader--cover-tint (theme title)
  "Return (FILL . INK) for a generated cover of TITLE."
  (let* ((index (mod (cl-loop for character across (or title "")
                              sum (logand character 255))
                     (length etaf-reader--cover-tints)))
         (pair (nth index etaf-reader--cover-tints)))
    (cons (etaf-reader-color (car pair) theme)
          (etaf-reader-color (cadr pair) theme))))

(defun etaf-reader--book-percent (session book)
  "Return BOOK's progress percent from SESSION's cached states."
  (or (plist-get (etaf-reader-book-state session (plist-get book :id)) :percent)
      0))

(defun etaf-reader--shelf-title (session)
  "Return the shelf's current view title."
  (let ((format (etaf-reader--read session :facet-format))
        (author (etaf-reader--read session :facet-author)))
    (cond (format format)
          (author author)
          (t (pcase (etaf-reader--read session :filter)
               ('reading "在读") ('unread "未读") ('finished "已读")
               (_ "全部书籍"))))))

;;; ---------------------------------------------------------------------------
;;; Shelf Sidebar
;;; ---------------------------------------------------------------------------

(defun etaf-reader--view-sidebar-item (theme key label count selected on-press
                                             &optional icon badge-colors)
  "Return one sidebar row: KEY, LABEL, COUNT, optional ICON or BADGE-COLORS."
  (let ((item-ref (intern (format "shelf-side-%s" key))))
    (etaf-view
     (etaf-ui-button :key key :ref item-ref
                     :variant 'ghost :width 'stretch :height '(lh 1)
                     :padding '((lh 0) (ch 1))
                     :label label :aria-selected (and selected t)
                     :on-press on-press
       (flex :width 'stretch :height '(lh 1) :align-items 'center
             :gap '((lh 0) (ch 1))
         (box :width '(px 2) :height '(lh 1) :flex-shrink 0
              :background-color (if selected
                                    (etaf-reader-color :accent theme)
                                  (etaf-reader-color :sidebar theme)))
         (expr (when icon
                 (etaf-ui-icon icon :min-width 1
                               :color (if selected
                                          (etaf-reader-color :accent-text theme)
                                        (etaf-reader-color :dim theme)))))
         (expr
          (if badge-colors
              (etaf-view
               (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                    :height '(lh 1) :overflow 'hidden
                 (flex :height '(lh 1) :align-items 'center
                   (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                        :background-color (cdr badge-colors)
                     (text :font-weight 'bold :color (car badge-colors)
                           (expr label))))))
            (etaf-view
             (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                  :overflow 'hidden :wrap-mode 'none
               (text :font-weight (if selected 'bold 'normal)
                     :color (if selected (etaf-reader-color :accent-text theme)
                              (etaf-reader-color :ink theme))
                     (expr (etaf-reader--clip label (if icon 12 14))))))))
         (expr (when count
                 (etaf-view
                  (box :flex-shrink 0
                    (text :color (if selected
                                     (etaf-reader-color :accent-text theme)
                                   (etaf-reader-color :dim theme))
                          (expr (number-to-string count))))))))))))

(defun etaf-reader--view-sidebar-section (theme title count)
  "Return a sidebar group heading with TITLE and COUNT."
  (etaf-view
   (flex :height '(lh 1) :width 'stretch :align-items 'center
         :padding '((lh 0) (ch 1))
     (box :flex-grow 1
       (text :font-weight 'bold
             :color (etaf-reader-color :dim theme) (expr title)))
     (expr (when count
             (etaf-view
              (text :color (etaf-reader-color :faint theme)
                    (expr (number-to-string count)))))))))

(defun etaf-reader--view-shelf-sidebar-nav (session theme facets)
  "Render the scrollable filter/facet list inside the shelf sidebar."
  (let* ((filter (etaf-reader--read session :filter))
         (format-facet (etaf-reader--read session :facet-format))
         (author-facet (etaf-reader--read session :facet-author))
         (formats (plist-get facets :formats))
         (authors (plist-get facets :authors))
         (total (or (plist-get facets :total) 0)))
    (etaf-view
     (column :width 'stretch :flex-shrink 0 :item-gap '(lh 0)
       (expr (etaf-reader--view-sidebar-item
              theme 'all "全部书籍" total (eq filter 'all)
              (lambda ()
                (etaf-reader-filter-library
                 session (etaf-reader--read session :shelf-query) 'all))
              'list))
       (expr (etaf-reader--view-sidebar-item
              theme 'reading "在读" (plist-get facets :reading)
              (eq filter 'reading)
              (lambda ()
                (etaf-reader-filter-library
                 session (etaf-reader--read session :shelf-query) 'reading))
              'clock))
       (expr (etaf-reader--view-sidebar-item
              theme 'unread "未读" (plist-get facets :unread)
              (eq filter 'unread)
              (lambda ()
                (etaf-reader-filter-library
                 session (etaf-reader--read session :shelf-query) 'unread))
              'eye))
       (expr (etaf-reader--view-sidebar-item
              theme 'finished "已读" (plist-get facets :finished)
              (eq filter 'finished)
              (lambda ()
                (etaf-reader-filter-library
                 session (etaf-reader--read session :shelf-query) 'finished))
              'check))
       (box :height '(lh 1))
       (expr (etaf-reader--view-sidebar-section theme "格式" (length formats)))
       (expr (mapcar
              (lambda (row)
                (etaf-reader--view-sidebar-item
                 theme (format "format:%s" (car row)) (car row) (cdr row)
                 (equal (car row) format-facet)
                 (lambda ()
                   (etaf-reader-set-facet
                    session 'format
                    (unless (equal (car row)
                                   (etaf-reader--read session :facet-format))
                      (car row))))
                 nil (etaf-reader-format-colors (car row) theme)))
              formats))
       (box :height '(lh 1))
       (expr (etaf-reader--view-sidebar-section theme "作者" (length authors)))
       (expr (mapcar
              (lambda (row)
                (etaf-reader--view-sidebar-item
                 theme (format "author:%s" (car row)) (car row) (cdr row)
                 (equal (car row) author-facet)
                 (lambda ()
                   (etaf-reader-set-facet
                    session 'author
                    (unless (equal (car row)
                                   (etaf-reader--read session :facet-author))
                      (car row))))))
              authors))))))

(defun etaf-reader--view-shelf-sidebar (session theme facets)
  "Return SESSION's full-height scrollable shelf sidebar."
  (let* ((total (or (plist-get facets :total) 0))
         (dir-label (if (and (listp etaf-reader-library-directories)
                             (cdr etaf-reader-library-directories))
                        "多个目录"
                      (abbreviate-file-name
                       (or (car etaf-reader-library-directories) "~/ebooks"))))
         (suffix (format " · %d 本" total))
         (subtitle (concat (etaf-reader--clip
                            dir-label (max 4 (- 22 (string-width suffix))))
                           suffix)))
    (etaf-view
     (flex :flex-direction 'column :width '(ch 26) :height 'stretch
           :flex-shrink 0 :overflow 'hidden
           :region '(:id shelf-sidebar :label "筛选侧栏" :key ?w :direct t
                     :number-mode activate :neighbors (:right shelf-main))
           :background-color (etaf-reader-color :sidebar theme)
           :border-right (etaf-reader--line theme :line)
           :padding '((lh 1) (ch 1) (lh 1) (ch 1)) :gap '((lh 0) (ch 0))
       (flex :flex-direction 'column :width 'stretch :height '(lh 2)
             :flex-shrink 0 :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 0))
             :border-bottom (etaf-reader--line theme :line)
         (flex :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 1))
           (text :font-weight 'bold "本地书库"))
         (box :height '(lh 1) :overflow 'hidden :wrap-mode 'none
           (text :color (etaf-reader-color :muted theme) (expr subtitle))))
       (box :height '(lh 1) :flex-shrink 0)
       (flex :flex-direction 'column :ref 'shelf-sidebar-scroll
             :id "shelf-sidebar-scroll"
             :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
             :min-height '(lh 0) :overflow 'scroll :gap '((lh 0) (ch 0))
             :aria-label "书库导航"
         (expr (etaf-reader--view-shelf-sidebar-nav session theme facets)))
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
             :gap '((lh 0) (ch 0))
         (box :height '(lh 1) :width 'stretch
              :border-bottom (etaf-reader--line theme :line))
         (etaf-ui-button :label "扫描书库" :variant 'ghost :width 'stretch
                         :height '(lh 1) :padding '((lh 0) (ch 1))
                         :on-press (lambda ()
                                     (etaf-reader-refresh-library session))
           (flex :width 'stretch :height '(lh 1) :align-items 'center
                 :gap '((lh 0) (ch 1))
             (expr (etaf-ui-icon 'refresh :min-width 1
                                 :color (etaf-reader-color :muted theme)))
             (text :color (etaf-reader-color :muted theme) "扫描书库")))
         (etaf-ui-button :label "阅读设置" :variant 'ghost :width 'stretch
                         :height '(lh 1) :padding '((lh 0) (ch 1))
                         :on-press (lambda ()
                                     (etaf-reader-show-pane session 'settings))
           (flex :width 'stretch :height '(lh 1) :align-items 'center
                 :gap '((lh 0) (ch 1))
             (expr (etaf-ui-icon 'settings :min-width 1
                                 :color (etaf-reader-color :muted theme)))
             (text :color (etaf-reader-color :muted theme) "阅读设置"))))))))

;;; ---------------------------------------------------------------------------
;;; Toolbar, chips, grid, list, footer
;;; ---------------------------------------------------------------------------

(defun etaf-reader--view-shelf-chips (session theme width)
  "Return the shelf's facet chips: reading state, format, author and sort."
  (let* ((filter (etaf-reader--read session :filter))
         (format (etaf-reader--read session :facet-format))
         (author (etaf-reader--read session :facet-author))
         (facets (etaf-reader--library-facets session))
         (query (etaf-reader--read session :shelf-query))
         (sort-key (etaf-reader--read session :shelf-sort))
         (state-label (pcase filter
                        ('reading "在读") ('unread "未读") ('finished "已读")
                        (_ "全部")))
         (sort-caption (pcase sort-key
                         ('title "按书名") ('author "按作者")
                         (_ "按最近阅读 ↓")))
         (has-filter (or format author
                         (not (string-empty-p query))
                         (not (eq filter 'all))))
         (format-items
          (cons (list :key "all" :label "全部格式")
                (mapcar (lambda (row)
                          (list :key (car row)
                                :label (format "%s · %d" (car row) (cdr row))))
                        (plist-get facets :formats))))
         (author-items
          (cons (list :key "all" :label "全部作者")
                (mapcar (lambda (row)
                          (list :key (car row)
                                :label (format "%s · %d" (car row) (cdr row))))
                        (plist-get facets :authors)))))
    (etaf-view
     (flex :height '(lh 1) :width 'stretch :flex-shrink 0 :align-items 'center
           :padding (if (< width 92) '((lh 0) (ch 1)) '((lh 0) (ch 2)))
           :gap '((lh 0) (ch 1))
       (etaf-ui-menu
        :label (format "状态 · %s" state-label)
        :items (list (list :key 'all :label "全部状态")
                     (list :key 'reading :label "在读")
                     (list :key 'unread :label "未读")
                     (list :key 'finished :label "已读"))
        :on-select (lambda (key)
                     (etaf-reader-filter-library
                      session query (if (eq key 'all) 'all key)
                      (etaf-reader--read session :shelf-sort))))
       (etaf-ui-menu
        :label (format "格式 · %s" (or format "全部"))
        :items format-items
        :on-select (lambda (key)
                     (etaf-reader-set-facet session 'format
                                            (unless (equal key "all") key))))
       (etaf-ui-menu
        :label (format "作者 · %s" (etaf-reader--clip (or author "全部") 12))
        :items author-items
        :on-select (lambda (key)
                     (etaf-reader-set-facet session 'author
                                            (unless (equal key "all") key))))
       (box :flex-grow 1)
       (expr (if has-filter
                 (etaf-view
                  (etaf-ui-button
                   :label "清除筛选" :variant 'ghost
                   :on-press (lambda ()
                               (etaf-reader-set-facet session 'format nil)
                               (etaf-reader-set-facet session 'author nil)
                               (etaf-reader-filter-library session "" 'all))))
               (when (>= width 92)
                 (etaf-view
                  (text :color (etaf-reader-color :dim theme)
                        (expr sort-caption))))))))))

(defun etaf-reader--view-shelf-toolbar (session theme page width)
  "Return SESSION's shelf toolbar for PAGE at viewport WIDTH."
  (let ((narrow (< width 92)))
    (etaf-view
     (flex :height '(lh 3) :width 'stretch :flex-shrink 0 :align-items 'center
           :padding (if narrow '((lh 0) (ch 1)) '((lh 0) (ch 2)))
           :gap '((lh 0) (ch 1))
       (box :overflow 'hidden :wrap-mode 'none :flex-shrink 1 :min-width '(ch 4)
         (text :font-weight 'bold
               (expr (etaf-reader--clip (etaf-reader--shelf-title session)
                                        (if narrow 10 20)))))
       (box :flex-shrink 0
         (text :color (etaf-reader-color :dim theme)
               (expr (format "%d 本" (plist-get page :total)))))
       (box :flex-grow 1)
       (etaf-ui-search-field :if (>= width 136)
                             :value (etaf-reader--read session :shelf-query)
                             :placeholder "搜索书名、作者" :icon t :width '(ch 24)
                             :on-change (lambda (value)
                                          (etaf-reader-filter-library
                                           session value
                                           (etaf-reader--read session :filter))))
       (etaf-ui-segmented :options '((grid . "网格") (list . "列表"))
                          :bind (etaf-reader--ref session :shelf-view))
       (etaf-ui-menu :label "排序"
                     :items '((:key recent :label "最近阅读")
                              (:key title :label "书名")
                              (:key author :label "作者"))
                     :on-select (lambda (key)
                                  (etaf-reader-filter-library
                                   session (etaf-reader--read session :shelf-query)
                                   (etaf-reader--read session :filter) key)))
       (etaf-ui-button :if (>= width 130) :label "详情" :variant 'ghost
                       :aria-selected (and (etaf-reader--read session :detail) t)
                       :on-press (lambda ()
                                   (etaf-reader--toggle-detail session)))
       (etaf-ui-button :label (if narrow "扫描" "扫描书库") :variant 'primary
                       :on-press (lambda ()
                                   (etaf-reader-refresh-library session)))))))

(defun etaf-reader--shelf-book-actions (session book)
  "Return the shared `:item-actions' list for shelf BOOK in SESSION."
  (list
   (list "打开阅读"
         (lambda ()
           (etaf-reader-guard
            session (lambda () (etaf-reader-open-book session book)))))
   (list "从头开始"
         (lambda ()
           (etaf-reader-guard
            session
            (lambda ()
              (etaf-reader--open-book-and-then
               session book
               (lambda (_opened)
                 (etaf-reader-goto-percent session 0)))))))
   (list "导出笔记"
         (lambda ()
           (etaf-reader-guard
            session
            (lambda ()
              (when-let* ((fn (etaf-reader--action session :export-book)))
                (funcall fn session book))))))))

(defun etaf-reader--view-shelf-cover (session theme book cover-rows)
  "Return one book standing flush on the shelf board, lifting when selected."
  (let* ((title (or (plist-get book :title) "未命名"))
         (author (etaf-reader--book-author book))
         (selected (equal (plist-get book :id)
                          (etaf-reader--read session :shelf-cursor)))
         (path (etaf-reader--cover-path book))
         (tint (etaf-reader--cover-tint theme title))
         (slot-rows (1+ cover-rows))
         (book-ref (intern (format "shelf-book-%s" (plist-get book :id)))))
    (etaf-view
     (etaf-ui-button :key (plist-get book :id) :ref book-ref
                     :item-actions (etaf-reader--shelf-book-actions session book)
                     :variant 'ghost :pointer 'hand
                     :width (list 'ch etaf-reader--cover-columns)
                     :height (list 'lh slot-rows) :padding '((lh 0) (ch 0))
                     :label (format "《%s》" title)
                     :aria-label (format "《%s》，%s" title author)
                     :help-echo (if selected "再按一次打开这本书" "选中这本书")
                     :on-press (lambda ()
                                 (etaf-reader-guard
                                  session
                                  (lambda ()
                                    (etaf-reader--press-book session book))))
       (flex :flex-direction 'column :width 'stretch :height (list 'lh slot-rows)
             :gap '((lh 0) (ch 0))
             :justify-content (if selected 'flex-start 'flex-end)
         (box :width 'stretch :height (list 'lh cover-rows)
              :overflow 'hidden :background-color (car tint)
              :border (etaf-reader--line theme (if selected :accent :line))
           (expr (when path
                   (etaf-node 'image
                              (list :src path
                                    :columns etaf-reader--cover-columns
                                    :rows cover-rows)
                              nil)))
           (expr (unless path
                   (etaf-view
                    (flex :flex-direction 'column :width 'stretch
                          :height (list 'lh cover-rows)
                          :overflow 'hidden
                          :padding (if (>= cover-rows 7)
                                       '((lh 1) (ch 1))
                                     '((lh 0) (ch 1)))
                          :gap '((lh 0) (ch 0))
                      (box :if (>= cover-rows 7) :height '(lh 1)
                           :overflow 'hidden :wrap-mode 'none
                        (text :color (etaf-reader-color :muted theme)
                              (expr (etaf-reader--clip
                                     author (- etaf-reader--cover-columns 2)))))
                      (box :flex-grow 1)
                      (box :width 'stretch :overflow 'hidden
                        (text :font-weight 'bold :color (cdr tint)
                              (expr (etaf-reader--clip title 20))))))))))))))

(defun etaf-reader--meter (theme percent columns)
  "Return a COLUMNS wide two tone line meter at PERCENT."
  (let* ((percent (max 0 (min 100 percent)))
         (filled (round (* percent columns 0.01))))
    (etaf-node
     'flex (list :width (list 'ch columns) :height '(lh 1) :flex-shrink 0
                 :align-items 'flex-end)
     (list (etaf-node 'box
                      (list :width (list 'ch filled) :height '(lh 1)
                            :border-bottom
                            (list '(px 1) 'solid
                                  (etaf-reader-color :accent theme)))
                      nil)
           (etaf-node 'box
                      (list :flex-grow 1 :height '(lh 1)
                            :border-bottom
                            (list '(px 1) 'solid
                                  (etaf-reader-color :line theme)))
                      nil)))))

(defun etaf-reader--view-shelf-label (session theme book)
  "Return BOOK's title and author under the shelf board."
  (let* ((selected (equal (plist-get book :id)
                          (etaf-reader--read session :shelf-cursor)))
         (title (or (plist-get book :title) "未命名"))
         (author (etaf-reader--book-author book)))
    (etaf-view
     (column :width (list 'ch etaf-reader--cover-columns) :height '(lh 2)
             :item-gap '(lh 0) :overflow 'hidden
       (flex :height '(lh 1) :align-items 'center :gap '((lh 0) (ch 1))
             :overflow 'hidden
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
              :height '(lh 1) :overflow 'hidden :wrap-mode 'none
           (text :font-weight (if selected 'bold 'normal)
                 :color (if selected (etaf-reader-color :accent-text theme)
                          (etaf-reader-color :ink theme))
                 (expr (etaf-reader--clip
                        title (max 6 (- etaf-reader--cover-columns 2)))))))
       (box :height '(lh 1) :overflow 'hidden :wrap-mode 'none
         (text :color (etaf-reader-color :dim theme)
               (expr (etaf-reader--clip author etaf-reader--cover-columns))))))))

(defun etaf-reader--view-shelf-board (session theme books)
  "Return the shelf ledge BOOKS stand flush on, with integrated progress rails."
  (let ((count (length books)))
    (etaf-view
     (flex :width 'stretch :height '(lh 1) :align-items 'stretch
           :gap '((lh 0) (ch 0))
       (expr
        (cl-loop
         for book in books
         for idx from 0
         for last = (= idx (1- count))
         for selected = (equal (plist-get book :id)
                               (etaf-reader--read session :shelf-cursor))
         for percent = (max 0 (min 100 (etaf-reader--book-percent session book)))
         for filled = (if (> percent 0)
                          (max 1 (round (* percent etaf-reader--cover-columns 0.01)))
                        0)
         for rest = (- etaf-reader--cover-columns filled)
         collect
         (etaf-view
          (flex :width (list 'ch (+ etaf-reader--cover-columns
                                    (if last 0 etaf-reader--cell-gap)))
                :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 0))
                :background-color (etaf-reader-color :plank-face theme)
            (box :if (> filled 0) :width (list 'ch filled) :height '(lh 1)
                 :border-top (etaf-reader--line theme :accent)
                 :border-bottom
                 (etaf-reader--line theme (if selected :accent :plank-edge)))
            (box :if (> rest 0) :width (list 'ch rest) :height '(lh 1)
                 :border-top (etaf-reader--line theme :plank-top)
                 :border-bottom
                 (etaf-reader--line theme (if selected :accent :plank-edge)))
            (box :if (not last) :width (list 'ch etaf-reader--cell-gap)
                 :height '(lh 1)
                 :border-top (etaf-reader--line theme :plank-top)
                 :border-bottom (etaf-reader--line theme :plank-edge))))))
       (box :flex-grow 1 :height '(lh 1)
            :background-color (etaf-reader-color :plank-face theme)
            :border-top (etaf-reader--line theme :plank-top)
            :border-bottom (etaf-reader--line theme :plank-edge))))))

(defun etaf-reader--view-shelf-row (session theme books cover-rows
                                            &optional row-key)
  "Return one shelf of BOOKS: covers resting flush on the ledge, and labels."
  (let ((slot-rows (1+ cover-rows)))
    (etaf-view
     (column :key row-key :width 'stretch :item-gap '(lh 0)
       (flex :width 'stretch :height (list 'lh slot-rows) :align-items 'flex-end
             :gap (list '(lh 0) (list 'ch etaf-reader--cell-gap))
         (expr (mapcar (lambda (book)
                         (etaf-reader--view-shelf-cover
                          session theme book cover-rows))
                       books)))
       (expr (etaf-reader--view-shelf-board session theme books))
       (flex :width 'stretch :height '(lh 2)
             :gap (list '(lh 0) (list 'ch etaf-reader--cell-gap))
         (expr (mapcar (lambda (book)
                         (etaf-reader--view-shelf-label session theme book))
                       books)))))))

;;; ---------------------------------------------------------------------------
;;; List View
;;; ---------------------------------------------------------------------------

(defun etaf-reader--list-tier (main-columns)
  "Return responsive column tier (`full', `medium', or `compact') for MAIN-COLUMNS."
  (cond ((>= main-columns 84) 'full)
        ((>= main-columns 58) 'medium)
        (t 'compact)))

(defun etaf-reader--view-shelf-list-header (theme tier)
  "Return the list view's column headings for responsive TIER."
  (etaf-view
   (flex :height '(lh 1) :width 'stretch :align-items 'center
         :gap '((lh 0) (ch 1)) :padding '((lh 0) (px 2) (lh 0) (px 2))
     (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
       (text :color (etaf-reader-color :dim theme) "标题"))
     (box :if (memq tier '(full medium))
          :width (if (eq tier 'full) '(ch 14) '(ch 12)) :flex-shrink 0
       (text :color (etaf-reader-color :dim theme) "作者"))
     (box :width '(ch 5) :flex-shrink 0
       (text :color (etaf-reader-color :dim theme) "格式"))
     (box :if (eq tier 'full) :width '(ch 7) :flex-shrink 0 :text-align 'right
       (text :color (etaf-reader-color :dim theme) "章节"))
     (box :width (pcase tier ('full '(ch 14)) ('medium '(ch 12)) (_ '(ch 5)))
          :flex-shrink 0 :text-align (if (eq tier 'compact) 'right 'left)
       (text :color (etaf-reader-color :dim theme) "进度"))
     (box :if (eq tier 'full) :width '(ch 12) :flex-shrink 0 :text-align 'right
       (text :color (etaf-reader-color :dim theme) "最近阅读")))))

(defun etaf-reader--view-shelf-list-progress (theme tier percent)
  "Render the progress cell in list view for TIER at PERCENT."
  (let ((pct-text (if (> percent 0) (format "%d%%" (round percent)) "未读"))
        (pct-color (if (> percent 0)
                       (etaf-reader-color :muted theme)
                     (etaf-reader-color :dim theme))))
    (if (eq tier 'compact)
        (etaf-view
         (box :width '(ch 5) :flex-shrink 0 :text-align 'right
           (text :color pct-color (expr pct-text))))
      (let ((bar-w (if (eq tier 'full) 7 5)))
        (etaf-view
         (flex :width (if (eq tier 'full) '(ch 14) '(ch 12))
               :flex-shrink 0 :height '(lh 1) :align-items 'center
               :gap '((lh 0) (ch 1))
           (expr (etaf-reader--meter theme percent bar-w))
           (box :width '(ch 5) :flex-shrink 0 :text-align 'right
             (text :color pct-color (expr pct-text)))))))))

(defun etaf-reader--view-shelf-list-row (session theme book tier title-columns)
  "Return one line of the list view for BOOK at TIER and TITLE-COLUMNS."
  (let* ((id (plist-get book :id))
         (title (or (plist-get book :title) "未命名"))
         (author (etaf-reader--book-author book))
         (selected (equal id (etaf-reader--read session :shelf-cursor)))
         (percent (max 0 (min 100 (etaf-reader--book-percent session book))))
         (format (upcase (or (plist-get book :format) "")))
         (colors (etaf-reader-format-colors format theme))
         (state (etaf-reader-book-state session id))
         (opened (plist-get state :last_read))
         (book-ref (intern (format "shelf-book-%s" id))))
    (etaf-view
     (etaf-ui-button :key id :ref book-ref
                     :item-actions (etaf-reader--shelf-book-actions session book)
                     :variant 'ghost :width 'stretch :height '(lh 1)
                     :padding '((lh 0) (ch 0)) :label (format "《%s》" title)
                     :aria-label (format "《%s》，%s" title author)
                     :aria-selected (and selected t)
                     :on-press (lambda ()
                                 (etaf-reader-guard
                                  session
                                  (lambda ()
                                    (etaf-reader--press-book session book))))
       (flex :width 'stretch :height '(lh 1) :align-items 'center
             :gap '((lh 0) (ch 1)) :padding '((lh 0) (px 2) (lh 0) (px 2))
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
              :overflow 'hidden :wrap-mode 'none
           (text :font-weight (if selected 'bold 'normal)
                 :color (if selected (etaf-reader-color :accent-text theme)
                          (etaf-reader-color :ink theme))
                 (expr (etaf-reader--clip title (max 10 title-columns)))))
         (box :if (memq tier '(full medium))
              :width (if (eq tier 'full) '(ch 14) '(ch 12))
              :flex-shrink 0 :overflow 'hidden :wrap-mode 'none
           (text :color (etaf-reader-color :muted theme)
                 (expr (etaf-reader--clip author (if (eq tier 'full) 14 12)))))
         (box :width '(ch 5) :flex-shrink 0
           (text :color (car colors) (expr format)))
         (box :if (eq tier 'full) :width '(ch 7) :flex-shrink 0
              :text-align 'right
           (text :color (etaf-reader-color :dim theme)
                 (expr (let ((chapters (plist-get book :chapters)))
                         (if (and chapters (> chapters 0))
                             (format "%d 章" chapters) "—")))))
         (expr (etaf-reader--view-shelf-list-progress theme tier percent))
         (box :if (eq tier 'full) :width '(ch 12) :flex-shrink 0
              :text-align 'right
           (text :color (etaf-reader-color :dim theme)
                 (expr (if (and opened (> opened 0))
                           (format-time-string "%m-%d %H:%M"
                                               (seconds-to-time opened))
                         "—")))))))))

(defun etaf-reader--view-shelf-list (session theme items main-columns)
  "Return the responsive list view of ITEMS inside MAIN-COLUMNS."
  (let* ((tier (etaf-reader--list-tier main-columns))
         (fixed (pcase tier ('full 60) ('medium 36) (_ 16)))
         (title-columns (max 12 (- main-columns fixed))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (expr (etaf-reader--view-shelf-list-header theme tier))
       (box :width 'stretch :height '(lh 1)
            :border-bottom (etaf-reader--line theme :line))
       (column :width 'stretch :item-gap '(lh 0)
         (expr (mapcar (lambda (book)
                         (etaf-reader--view-shelf-list-row
                          session theme book tier title-columns))
                       items)))))))

(defun etaf-reader--shelf-groups (items columns)
  "Split ITEMS into rows of COLUMNS books."
  (let (rows)
    (while items
      (push (seq-take items columns) rows)
      (setq items (nthcdr columns items)))
    (nreverse rows)))

(defun etaf-reader--view-shelf-footer (session theme page book width)
  "Return SESSION's shelf footer for PAGE, showing status or cursor hint."
  (let* ((narrow (< width 92))
         (msg (etaf-reader--read session :message))
         (hint (cond ((>= width 132)
                      (when book
                        (format "选中《%s》 · 回车打开 · j/k/h/l 移动"
                                (etaf-reader--clip
                                 (or (plist-get book :title) "") 18))))
                     ((>= width 92) "回车打开 · j/k/h/l 移动")
                     (t nil)))
         (center (or msg hint)))
    (etaf-view
     (flex :height '(lh 2) :width 'stretch :flex-shrink 0 :align-items 'center
           :padding (if narrow '((lh 0) (ch 1)) '((lh 0) (ch 2)))
           :gap '((lh 0) (ch 1))
           :border-top (etaf-reader--line theme :line)
       (etaf-ui-button :label "上一页" :variant 'ghost
                       :disabled (= (plist-get page :index) 0)
                       :on-press (lambda ()
                                   (etaf-reader-page-library session -1)))
       (box :flex-shrink 0
         (text :color (etaf-reader-color :muted theme)
               (expr (format "第 %d / %d 页" (1+ (plist-get page :index))
                             (plist-get page :pages)))))
       (etaf-ui-button :label "下一页" :variant 'ghost
                       :disabled (= (1+ (plist-get page :index))
                                    (plist-get page :pages))
                       :on-press (lambda ()
                                   (etaf-reader-page-library session 1)))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :height '(lh 1)
            :overflow 'hidden :wrap-mode 'none :text-align 'center
         (text :color (if msg (etaf-reader-color :muted theme)
                        (etaf-reader-color :dim theme))
               (expr (or center ""))))
       (box :flex-shrink 0
         (text :color (etaf-reader-color :dim theme)
               (expr (format "共 %d 本" (plist-get page :total)))))))))

(provide 'etaf-reader-views-shelf)
;;; etaf-reader-views-shelf.el ends here
