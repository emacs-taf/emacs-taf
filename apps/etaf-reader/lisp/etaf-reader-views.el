;;; etaf-reader-views.el --- Root, detail and modal Views of etaf-reader -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Root View composition, book detail inspector, and navigation/settings modal
;; dialogs for `etaf-reader'.  Line/reading renderers live in
;; `etaf-reader-views-reading' and shelf controls live in
;; `etaf-reader-views-shelf'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-reader-theme)
(require 'etaf-reader-model)
(require 'etaf-reader-navigation)
(require 'etaf-reader-views-reading)
(require 'etaf-reader-views-shelf)

;;; ---------------------------------------------------------------------------
;;; Detail panel
;;; ---------------------------------------------------------------------------

(defconst etaf-reader--detail-note-limit 3
  "How many annotations the detail panel previews.")

(defun etaf-reader--format-chars (chars)
  "Format character count CHARS concisely."
  (cond ((or (null chars) (<= chars 0)) nil)
        ((>= chars 10000) (format "%.1f 万字" (/ chars 10000.0)))
        (t (format "%d 字" chars))))

(defun etaf-reader--file-size (bytes)
  "Return BYTES as a short human readable size."
  (cond ((null bytes) "—")
        ((>= bytes (* 1024 1024)) (format "%.1f MB" (/ bytes 1048576.0)))
        ((>= bytes 1024) (format "%d KB" (/ bytes 1024)))
        (t (format "%d B" bytes))))

(defun etaf-reader--view-detail-row (theme label value)
  "Return one LABEL and VALUE row of the detail panel."
  (etaf-view
   (flex :width 'stretch :height '(lh 1) :align-items 'center
         :gap '((lh 0) (ch 1))
     (box :width '(ch 8) :flex-shrink 0
       (text :color (etaf-reader-color :dim theme) (expr label)))
     (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
          :overflow 'hidden :wrap-mode 'none
       (text (expr (etaf-reader--clip value 24)))))))

(defun etaf-reader--view-detail-note (theme row)
  "Return one annotation ROW of the detail panel as a quote line."
  (let* ((kind (or (plist-get row :kind) "highlight"))
         (color (etaf-reader--color-key (plist-get row :color)))
         (quote-str (etaf-reader--single-line (plist-get row :quote)))
         (note-str (etaf-reader--single-line (plist-get row :note)))
         (text (cond ((not (string-empty-p note-str))
                      (if (equal kind "note")
                          (format "想法：%s" note-str)
                        (if (string-empty-p quote-str) note-str quote-str)))
                     ((not (string-empty-p quote-str)) quote-str)
                     (t (format "第 %d 章的一处标记"
                                (1+ (or (plist-get row :chapter) 0))))))
         (glyph (pcase kind
                  ("highlight" "▌")
                  ("underline" "─")
                  ("wavy" "~")
                  ("note" "▪")
                  (_ "·"))))
    (etaf-view
     (flex :width 'stretch :height '(lh 1) :align-items 'center
           :gap '((lh 0) (ch 1))
       (text :color (etaf-reader-color color theme) (expr glyph))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :overflow 'hidden :wrap-mode 'none
         (text :color (etaf-reader-color :muted theme)
               (expr (etaf-reader--clip text 30))))))))

(defun etaf-reader--view-detail-notes (session theme)
  "Return SESSION's annotation preview for the shelf cursor's book."
  (let ((notes (etaf-reader--read session :shelf-notes)))
    (when notes
      (etaf-view
       (column :width 'stretch :item-gap '(lh 0)
         (flex :width 'stretch :height '(lh 1) :align-items 'center
               :border-top (etaf-reader--line theme :line)
           (text :font-weight 'bold :color (etaf-reader-color :dim theme) "标注")
           (box :flex-grow 1)
           (text :color (etaf-reader-color :dim theme)
                 (expr (format "%d 条" (length notes)))))
         (expr (mapcar (lambda (row) (etaf-reader--view-detail-note theme row))
                       (seq-take notes etaf-reader--detail-note-limit)))
         (expr (when (> (length notes) etaf-reader--detail-note-limit)
                 (etaf-view
                  (text :color (etaf-reader-color :dim theme)
                        (expr (format "还有 %d 条"
                                      (- (length notes)
                                         etaf-reader--detail-note-limit))))))))))))

(defun etaf-reader--view-detail-hero (theme book progress-line)
  "Render the cover preview and title header for BOOK in the detail panel."
  (let* ((title (or (plist-get book :title) "未命名"))
         (author (etaf-reader--book-author book))
         (path (etaf-reader--cover-path book))
         (tint (etaf-reader--cover-tint theme title)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'column :width 'stretch :height '(lh 13)
             :justify-content 'center :align-items 'center :gap '((lh 0) (ch 0))
             :background-color (etaf-reader-color :subtle theme)
         (box :width '(ch 16) :height '(lh 11) :overflow 'hidden
              :border (etaf-reader--line theme :line)
              :background-color (car tint)
           (expr (when path
                   (etaf-node 'image (list :src path :columns 16 :rows 11) nil)))
           (expr (unless path
                   (etaf-view
                    (flex :flex-direction 'column :width 'stretch
                          :height 'stretch :overflow 'hidden
                          :justify-content 'center :align-items 'stretch
                          :wrap-mode 'word :padding '((lh 1) (ch 1))
                      (box :width 'stretch :text-align 'center
                        (text :font-weight 'bold :color (cdr tint)
                              (expr (etaf-reader--clip title 28))))))))))
       (box :height '(lh 1))
       (box :width 'stretch :text-align 'center :overflow 'hidden
            :wrap-mode 'none
         (text :font-weight 'bold (expr (etaf-reader--clip title 32))))
       (box :width 'stretch :text-align 'center :overflow 'hidden
            :wrap-mode 'none
         (text :color (etaf-reader-color :accent-text theme)
               (expr (etaf-reader--clip author 32))))
       (box :width 'stretch :text-align 'center :overflow 'hidden
            :wrap-mode 'none
         (text :color (etaf-reader-color :dim theme) (expr progress-line)))))))

(defun etaf-reader--view-detail-actions (session theme book percent notes)
  "Render pinned action buttons at the bottom of BOOK's detail panel."
  (let ((open-label (if (> percent 0) "继续阅读" "开始阅读"))
        (export-label (if notes
                          (format "导出笔记（%d 条）" (length notes))
                        "导出笔记")))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-shrink 0
           :gap '((lh 0) (ch 0))
       (box :width 'stretch :height '(lh 1)
            :border-bottom (etaf-reader--line theme :line))
       (etaf-ui-button :ref 'shelf-detail-open
                       :label open-label :variant 'primary :width 'stretch
                       :on-press (lambda ()
                                   (etaf-reader-guard
                                    session
                                    (lambda ()
                                      (etaf-reader-open-book session book))))
         (flex :width 'stretch :justify-content 'center :align-items 'center
               :gap '((lh 0) (ch 1))
           (text :font-weight 'bold (expr open-label))))
       (etaf-ui-button :ref 'shelf-detail-restart
                       :label "从头开始" :variant 'secondary :width 'stretch
                       :on-press (lambda ()
                                   (etaf-reader-guard
                                    session
                                    (lambda ()
                                      (etaf-reader--open-book-and-then
                                       session book
                                       (lambda (_opened)
                                         (etaf-reader-goto-percent session 0))))))
         (flex :width 'stretch :justify-content 'center :align-items 'center
               :gap '((lh 0) (ch 1))
           (text "从头开始")))
       (etaf-ui-button :ref 'shelf-detail-export
                       :label export-label :variant 'ghost :width 'stretch
                       :on-press (lambda ()
                                   (etaf-reader-guard
                                    session
                                    (lambda ()
                                      (when-let* ((fn (etaf-reader--action
                                                       session :export-book)))
                                        (funcall fn session book)))))
         (flex :width 'stretch :justify-content 'center :align-items 'center
               :gap '((lh 0) (ch 1))
           (text (expr export-label))))))))

(defun etaf-reader--view-detail (session theme book)
  "Return SESSION's detail panel for BOOK."
  (let* ((percent (etaf-reader--book-percent session book))
         (state (etaf-reader-book-state session (plist-get book :id)))
         (opened (plist-get state :last_read))
         (format (upcase (or (plist-get book :format) "")))
         (colors (etaf-reader-format-colors format theme))
         (chapters (plist-get book :chapters))
         (pages (plist-get book :pages))
         (chars-text (etaf-reader--format-chars (plist-get book :chars)))
         (size (plist-get book :size))
         (notes (etaf-reader--read session :shelf-notes))
         (progress-line
          (cond ((and (> percent 0) opened (> opened 0))
                 (format "已读 %d%% · 上次 %s"
                         (round percent)
                         (format-time-string "%m-%d %H:%M"
                                             (seconds-to-time opened))))
                ((> percent 0) (format "已读 %d%%" (round percent)))
                (t "未读"))))
    (etaf-view
     (flex :flex-direction 'column :width '(ch 38) :height 'stretch
           :flex-shrink 0 :overflow 'hidden
           :region '(:id shelf-detail :label "书籍详情" :key ?r :direct t
                     :number-mode activate :neighbors (:left shelf-main))
           :background-color (etaf-reader-color :panel theme)
           :border-left (etaf-reader--line theme :line)
           :padding '((lh 1) (ch 2) (lh 1) (ch 2)) :gap '((lh 0) (ch 0))
       (flex :flex-direction 'column :ref 'shelf-detail-scroll
             :id "shelf-detail-scroll"
             :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
             :min-height '(lh 0) :overflow 'scroll :gap '((lh 0) (ch 0))
             :aria-label "书籍详情"
         (column :width 'stretch :flex-shrink 0 :item-gap '(lh 1)
           (expr (etaf-reader--view-detail-hero theme book progress-line))
           (column :width 'stretch :item-gap '(lh 0)
             (flex :width 'stretch :height '(lh 1) :align-items 'center
                   :gap '((lh 0) (ch 1))
                   :border-top (etaf-reader--line theme :line)
               (text :font-weight 'bold :color (etaf-reader-color :dim theme)
                     "详情"))
             (expr (etaf-reader--view-detail-row theme "格式" format))
             (expr (when (and chapters (> chapters 0))
                     (etaf-reader--view-detail-row
                      theme "章节" (format "%d 章" chapters))))
             (expr (when (and pages (> pages 0))
                     (etaf-reader--view-detail-row
                      theme "页数" (format "%d 页" pages))))
             (expr (when chars-text
                     (etaf-reader--view-detail-row theme "字数" chars-text)))
             (expr (etaf-reader--view-detail-row
                    theme "大小" (etaf-reader--file-size size))))
           (column :width 'stretch :item-gap '(lh 0)
             (box :width 'stretch :height '(lh 1)
                  :border-top (etaf-reader--line theme :line)
               (text :font-weight 'bold :color (etaf-reader-color :dim theme)
                     "文件"))
             (flex :width 'stretch :height '(lh 1) :align-items 'center
                   :gap '((lh 0) (ch 1))
               (box :width '(ch 6) :flex-shrink 0 :height '(lh 1)
                    :text-align 'center :background-color (cdr colors)
                 (text :font-weight 'bold :color (car colors) (expr format)))
               (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                    :overflow 'hidden :wrap-mode 'none
                 (text (expr (etaf-reader--clip
                              (file-name-nondirectory
                               (or (plist-get book :path) ""))
                              26))))))
           (expr (etaf-reader--view-detail-notes session theme))))
       (expr (etaf-reader--view-detail-actions
              session theme book percent notes))))))

;;; ---------------------------------------------------------------------------
;;; Whole shelf
;;; ---------------------------------------------------------------------------

(defun etaf-reader--view-shelf (session)
  "Return SESSION's shelf: sidebar, grid/list, detail panel."
  (let* ((theme (etaf-reader--read session :theme))
         (page (etaf-reader-library-page session))
         (items (plist-get page :items))
         (grid (etaf-reader--shelf-grid session))
         (columns (max 1 (plist-get grid :columns)))
         (cover-rows (or (plist-get grid :cover-rows) etaf-reader--cover-rows))
         (facets (etaf-reader--library-facets session))
         (sidebar (plist-get grid :sidebar-shown))
         (width (or (let ((shown (etaf-reader--read session :window-columns)))
                      (and shown (> shown 0) shown))
                    160))
         (detail (and (etaf-reader--read session :detail) (>= width 130)))
         (list-p (eq (etaf-reader--read session :shelf-view) 'list))
         (main-columns (max 24 (- width (if sidebar 26 0) (if detail 38 0) 4)))
         (book (or (let ((id (etaf-reader--read session :shelf-cursor)))
                     (when id
                       (seq-find (lambda (row) (equal id (plist-get row :id)))
                                 items)))
                   (car items))))
    (etaf-view
     (flex :flex-direction 'row :width 'stretch :height 'stretch
           :on-direction (etaf-reader--action session :direction)
           :background-color (etaf-reader-color :bg theme)
           :color (etaf-reader-color :ink theme)
           :gap '((lh 0) (ch 0))
       (expr (when sidebar
               (etaf-reader--view-shelf-sidebar session theme facets)))
       (flex :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0)
             :min-width '(ch 0) :height 'stretch :overflow 'hidden
             :gap '((lh 0) (ch 0))
             :region '(:id shelf-main :label "书架" :key ?t :direct t
                       :number-mode select-actions
                       :neighbors (:left shelf-sidebar :right shelf-detail))
             :keys (etaf-reader--action session :wheel-keys)
         (expr (etaf-reader--view-shelf-toolbar session theme page width))
         (expr (etaf-reader--view-shelf-chips session theme width))
         (flex :flex-direction 'column :flex-grow 1 :flex-basis '(lh 0)
               :min-height '(lh 0) :overflow 'hidden
               :padding (cond (list-p '((lh 1) (ch 2)))
                              ((< width 92) '((lh 0) (ch 1)))
                              (t '((lh 0) (ch 2))))
               :gap '((lh 1) (ch 0))
           (etaf-ui-empty
            :if (null items)
            :title (if (and (string-empty-p
                             (etaf-reader--read session :shelf-query))
                            (null (etaf-reader--read session :facet-format))
                            (null (etaf-reader--read session :facet-author))
                            (eq (etaf-reader--read session :filter) 'all))
                       "书架是空的" "没有找到这本书")
            :description (if (or (etaf-reader--read session :facet-format)
                                 (etaf-reader--read session :facet-author)
                                 (not (eq (etaf-reader--read session :filter)
                                          'all)))
                             "换个筛选条件，或按 清除筛选 回到全部书籍"
                           "把电子书放进 ~/ebooks 后扫描，或换个书名、作者试试"))
           (expr (when items
                   (if list-p
                       (etaf-reader--view-shelf-list
                        session theme items main-columns)
                     (cl-loop for row in (etaf-reader--shelf-groups items columns)
                              for row-idx from 0
                              collect (etaf-reader--view-shelf-row
                                       session theme row cover-rows row-idx))))))
         (expr (etaf-reader--view-shelf-footer session theme page book width)))
       (expr (when (and detail book)
               (etaf-reader--view-detail session theme book)))))))

;;; ---------------------------------------------------------------------------
;;; Navigation and settings panes
;;; ---------------------------------------------------------------------------

(defun etaf-reader--view-settings (session)
  "Return catalog controls for SESSION's persisted reading preferences."
  (let* ((metrics (etaf-reader--read session :metrics))
         (col-val (if (plist-get metrics :manual)
                      (or (plist-get metrics :requested-columns)
                          (plist-get metrics :columns))
                    'auto))
         (col-options
          (let ((base '((auto . "自适应")
                        (32 . "窄 32")
                        (40 . "标准 40")
                        (48 . "宽 48"))))
            (if (assq col-val base)
                base
              (append base
                      (list (cons col-val (format "%d 列" col-val))))))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 1)
       (etaf-ui-select :label "外观" :presentation 'chips
                       :value (etaf-reader--read session :theme)
                       :options '((dark . "夜间") (light . "明亮") (sepia . "纸色"))
                       :on-change (lambda (value)
                                    (etaf-reader-configure session :theme value)))
       (etaf-ui-select :label "阅读" :presentation 'chips
                       :value (etaf-reader--read session :mode)
                       :options '((page . "翻页") (scroll . "滚动"))
                       :on-change (lambda (value)
                                    (etaf-reader-configure session :mode value)))
       (etaf-ui-select :label "段落" :presentation 'chips
                       :value (etaf-reader--read session :density)
                       :options '((comfortable . "舒适") (compact . "紧凑"))
                       :on-change (lambda (value)
                                    (etaf-reader-configure session :density value)))
       (etaf-ui-select :label "栏宽" :presentation 'chips
                       :value col-val
                       :options col-options
                       :on-change (lambda (value)
                                    (etaf-reader-configure session :columns value)))
       (text "设置会自动保存；调整窗口或切换侧栏后保持原来的阅读位置。")))))

(defun etaf-reader--view-pane-list (session pane width close)
  "Render the paged list dialog for navigation PANE."
  (let* ((items (etaf-reader--pane-items session))
         (size (etaf-reader--pane-page-size session))
         (pages (max 1 (ceiling (length items) size)))
         (page (min (1- pages) (etaf-reader--read session :pane-page)))
         (visible (seq-subseq items (* page size)
                              (min (length items) (* (1+ page) size))))
         (cur-ch (and (eq pane 'toc)
                      (plist-get (etaf-reader--read session :chapter) :index)))
         (selected (when (and cur-ch
                              (seq-some (lambda (row)
                                          (equal (plist-get row :key) cur-ch))
                                        visible))
                     cur-ch))
         (bookmarks (and (eq pane 'bookmarks)
                         (etaf-reader--read session :bookmarks))))
    (etaf-view
     (etaf-ui-dialog :open t :width (list 'ch width)
                     :close-label "关闭" :compact t :on-close close
                     :title (pcase pane
                              ('toc "目录") ('notes "笔记与划线")
                              ('bookmarks "书签") (_ "搜索结果"))
       (column :width 'stretch :item-gap '(lh 1)
         (etaf-ui-empty :if (null items) :title "这里还没有内容"
                        :description "阅读时可以添加书签、划线，或搜索全书。")
         (etaf-ui-list :if (not (null visible))
                       :items visible
                       :selected selected
                       :on-select (lambda (key)
                                    (etaf-reader--choose-pane-item session key)))
         (etaf-ui-button
          :if (and (eq pane 'notes) items)
          :label "导出 Markdown" :variant 'ghost
          :on-press
          (lambda ()
            (let ((file (etaf-call-with-input
                         (lambda ()
                           (read-file-name "导出笔记到：" nil nil nil
                                           "阅读笔记.md")))))
              (etaf-reader-export-notes session file))))
         (etaf-ui-menu
          :if bookmarks :label "删除书签"
          :items (cl-loop for row in bookmarks
                          for index from 1
                          collect (list :key (plist-get row :id)
                                        :label (format "%d. %s" index
                                                       (etaf-reader--clip
                                                        (etaf-reader--single-line
                                                         (or (plist-get row :label)
                                                             ""))
                                                        36))))
          :on-select
          (lambda (id)
            (etaf-reader-store-delete-bookmark id)
            (etaf-reader--write
             session :bookmarks
             (etaf-reader-store-bookmarks
              (plist-get (etaf-reader--read session :book) :id)))))
         (flex :if (> (length items) 0)
               :width 'stretch :gap '((lh 0) (ch 1)) :align-items 'center
           (etaf-ui-button :label "上一页" :variant 'ghost :disabled (= page 0)
                           :on-press (lambda ()
                                       (etaf-reader--step-pane session -1)))
           (text (expr (format "%d / %d · %d 项"
                               (1+ page) pages (length items))))
           (etaf-ui-button :label "下一页" :variant 'ghost
                           :disabled (= (1+ page) pages)
                           :on-press (lambda ()
                                       (etaf-reader--step-pane session 1)))))))))

(defun etaf-reader--view-pane (session)
  "Return a compact, navigable dialog for SESSION's current pane."
  (let* ((pane (etaf-reader--read session :pane))
         (metrics (etaf-reader--read session :metrics))
         (win-cols (or (etaf-reader--read session :window-columns) 80))
         (width (if (eq (plist-get metrics :layout) 'narrow)
                    (max 28 (min (- win-cols 4)
                                 (+ 2 (plist-get metrics :columns))))
                  (min 62 (max 44 (- win-cols 8)))))
         (close (lambda () (etaf-reader--write session :pane nil))))
    (when pane
      (pcase pane
        ('settings
         (etaf-view
          (etaf-ui-dialog :open t :title "阅读设置" :width (list 'ch width)
                          :close-label "关闭" :compact t :on-close close
            (expr (etaf-reader--view-settings session)))))
        (_
         (etaf-reader--view-pane-list session pane width close))))))

;;; ---------------------------------------------------------------------------
;;; Whole application
;;; ---------------------------------------------------------------------------

(defun etaf-reader-view (session)
  "Return the View of SESSION."
  (etaf-reader--read session :revision)
  (let ((view (etaf-reader--read session :view)))
    (etaf-node
     'box
     (list :width 'stretch :height 'stretch :overflow 'hidden
           :aria-label "电子书阅读器"
           :help '("书库扫描本地电子书；进度、书签、划线和阅读设置保存在本地数据库。"
                   "选择文字后可标注或添加想法；标注跟随章节与文字位置，窗口重排不改变锚点。"
                   "目录、笔记、书签与搜索结果支持分页，跳转后可返回原阅读位置。")
           :background-color
           (etaf-reader-color :bg (etaf-reader--read session :theme)))
     (delq nil
           (if (eq view 'reader)
               (list (etaf-reader--view-reader session)
                     (etaf-reader--view-toolbar session)
                     (etaf-reader--view-pane session))
             (list (etaf-reader--view-shelf session)
                   (etaf-reader--view-pane session)))))))

(provide 'etaf-reader-views)
;;; etaf-reader-views.el ends here
