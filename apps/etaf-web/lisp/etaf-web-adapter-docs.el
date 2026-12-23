;;; etaf-web-adapter-docs.el --- Tier 2 universal docs-engine adapter -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Tier 2 universal docs-engine adapter views, opener and registration for
;; `etaf-web'.  Renders a full-height two-pane layout with resizable sidebar
;; chapter tree, narrow drawer fallback, and symmetric embedded Markdown pane.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-compile)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-router)
(require 'etaf-web-views)
(require 'etaf-web-adapter-docs-tree)

;;; ---------------------------------------------------------------------------
;;; Tree filtering & dedicated chapter tree view
;;; ---------------------------------------------------------------------------

(defun etaf-web-docs--filter-tree-items (items query)
  "Filter nested docs tree ITEMS by case-insensitive substring QUERY."
  (let ((q (downcase (string-trim (or query "")))))
    (if (string-empty-p q)
        items
      (cl-labels
          ((walk (nodes)
             (delq
              nil
              (mapcar
               (lambda (item)
                 (let* ((lbl (downcase (or (plist-get item :label) "")))
                        (kids (plist-get item :children))
                        (matched-self (string-match-p (regexp-quote q) lbl)))
                   (if kids
                       (let ((filtered-kids (if matched-self kids (walk kids))))
                         (when filtered-kids
                           (list :key (plist-get item :key)
                                 :label (plist-get item :label)
                                 :children filtered-kids)))
                     (when matched-self item))))
               nodes))))
        (walk items)))))

(defun etaf-web-docs--all-branch-keys (items)
  "Return list of all branch `:key' values in nested docs tree ITEMS."
  (let ((acc nil))
    (cl-labels ((walk (nodes)
                  (dolist (it nodes)
                    (when-let* ((kids (plist-get it :children)))
                      (push (plist-get it :key) acc)
                      (walk kids)))))
      (walk items))
    (nreverse acc)))

(defun etaf-web-docs--flatten-tree (items expanded)
  "Flatten visible tree ITEMS under EXPANDED keys into row descriptors."
  (let ((rows nil))
    (cl-labels
        ((walk (nodes depth)
           (dolist (it nodes)
             (let* ((key (plist-get it :key))
                    (kids (plist-get it :children))
                    (open (and kids (member key expanded))))
               (push (list :key key
                           :label (plist-get it :label)
                           :depth depth
                           :branch (and kids t)
                           :open (and open t))
                     rows)
               (when open
                 (walk kids (1+ depth)))))))
      (walk items 0))
    (nreverse rows)))

(defun etaf-web-docs--border (key fallback &optional px)
  "Build solid Theme border token of PX pixels for KEY."
  (let ((w (or px 1)))
    (etaf-theme-token key fallback (lambda (c) (list (list 'px w) 'solid c)))))

(defun etaf-web-docs--render-tree-rows (items expanded active-key panel-cols
                                              on-toggle on-select)
  "Render visible chapter rows for ITEMS fitting live PANEL-COLS.
Highlights ONLY the active chapter leaf (never expanded branch headers) and
truncates dynamically with ellipsis when a title exceeds PANEL-COLS."
  (let* ((rows (etaf-web-docs--flatten-tree items expanded))
         (fg-tok (etaf-theme-token :ui-fg "#d8e1e6"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8496a0"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#5c6e78"))
         (accent-tok (etaf-theme-token :ui-accent "#63c5da"))
         (sel-bg (etaf-theme-token :web-selected-bg "#eef5fc"))
         (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa"))
         (accent-bar (etaf-web-docs--border :ui-accent "#63c5da" 2)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0) :focus-group 'vertical)
     (mapcar
      (lambda (entry)
        (let* ((key (plist-get entry :key))
               (raw-label (or (plist-get entry :label) ""))
               (depth (or (plist-get entry :depth) 0))
               (branch (plist-get entry :branch))
               (open (plist-get entry :open))
               (active (and (not branch) active-key (equal key active-key)))
               (indent (+ 1 (* 2 depth) (if branch 0 2)))
               (budget (max 8 (- panel-cols indent (if branch 6 4))))
               (disp (if (> (string-width raw-label) budget)
                         (truncate-string-to-width raw-label budget 0 nil "…")
                       raw-label))
               (toggle (lambda ()
                         (funcall on-toggle
                                  (if open
                                      (delete key (copy-sequence expanded))
                                    (cons key (copy-sequence expanded)))))))
          (if branch
              (etaf-node
               'flex
               (list :key key
                     :width 'stretch
                     :height '(lh 1)
                     :align-items 'center
                     :padding-left (list 'ch (+ 1 (* 2 depth)))
                     :padding-right '(ch 1)
                     :hover-style (list :background-color hover-bg)
                     :role 'button :tab-index 0 :pointer 'hand
                     :aria-label raw-label
                     :aria-expanded (if open t 'false)
                     :help-echo raw-label
                     :on-direction (lambda (dir)
                                     (pcase dir
                                       ('right (if open 'release
                                                 (funcall toggle) 'handled))
                                       ('left (if open (progn (funcall toggle) 'handled)
                                                'release))
                                       (_ 'release)))
                     :on-press toggle)
               (list
                (etaf-node 'box (list :width '(ch 2) :flex-shrink 0)
                           (list (etaf-node 'text
                                            (list :color (if open accent-tok dim-tok))
                                            (list (if open "▾" "▸")))))
                (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                      :min-width '(ch 0) :overflow 'hidden)
                           (list (etaf-node 'text
                                            (list :color (if open fg-tok muted-tok)
                                                  :font-weight (if open 'bold 'normal))
                                            (list disp))))))
            (let ((item-ref (intern (format "docs-item-%s" key))))
              (etaf-node
               'flex
               (append
                (list :key key
                      :ref item-ref
                      :width 'stretch
                      :height '(lh 1)
                      :align-items 'center
                      :column-gap '(ch 1)
                      :padding-left (list 'ch (max 0 (1- indent)))
                      :padding-right '(ch 1)
                      :role 'button :tab-index 0 :pointer 'hand
                      :aria-label raw-label
                      :help-echo raw-label
                      :on-press (lambda () (funcall on-select key)))
                (if active
                    (list :background-color sel-bg
                          :border-left accent-bar
                          :aria-selected t)
                  (list :hover-style (list :background-color hover-bg))))
               (list
                (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                      :min-width '(ch 0) :overflow 'hidden)
                           (list (etaf-node 'text
                                            (list :color (if active accent-tok muted-tok)
                                                  :font-weight (if active 'bold 'normal))
                                            (list disp))))))))))
      rows))))

(defun etaf-web-docs--render-sidebar-header (in-drawer filter-ref on-toggle-sidebar
                                                       fg-tok dim-tok hover-bg)
  "Render top header and filter input for docs sidebar or drawer."
  (etaf-node
   'column (append
            (list :width 'stretch :flex-shrink 0 :item-gap '(lh 1))
            (if in-drawer
                (list :padding-bottom '(lh 1))
              (list :padding-top '(lh 1) :padding-bottom '(lh 0.5)
                    :padding-left '(ch 2) :padding-right '(ch 2))))
   (delq
    nil
    (list
     (unless in-drawer
       (etaf-node
        'flex (list :width 'stretch :align-items 'center
                    :justify-content 'space-between)
        (list
         (etaf-node 'flex (list :align-items 'center :column-gap '(ch 1))
                    (list (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                                     (list "目录"))))
         (etaf-node 'box (list :flex-shrink 0
                               :hover-style (list :background-color hover-bg))
                    (list (etaf-ui-icon 'sidebar :set 'svg :min-width 2
                                        :color dim-tok
                                        :aria-label "折叠目录"
                                        :help-echo "折叠文档目录 (s)"
                                        :on-press on-toggle-sidebar))))))
     (etaf-web--plain-input-view
      :bind filter-ref
      :ref (if in-drawer 'docs-drawer-filter 'docs-sidebar-filter)
      :label "筛选章节" :icon 'search :placeholder "筛选章节…" :width 'stretch)))))

(defun etaf-web-docs--render-sidebar-footer (lang-switch leaves panel-cols navigate
                                                         dim-tok accent-tok)
  "Render quiet borderless sidebar footer with language switch or count."
  (etaf-node
   'flex (list :width 'stretch :flex-shrink 0
               :align-items 'center :justify-content 'space-between
               :padding-top '(lh 0.5) :padding-bottom '(lh 0.5)
               :padding-left '(ch 2) :padding-right '(ch 2))
   (delq
    nil
    (list
     (if lang-switch
         (let ((lurl (plist-get lang-switch :url))
               (llbl (plist-get lang-switch :label)))
           (etaf-node
            'flex (list :align-items 'center :column-gap '(ch 1) :flex-shrink 0)
            (list
             (etaf-node 'text (list :color dim-tok) (list "语言"))
             (etaf-view
              (etaf-ui-button :label llbl :variant 'ghost :color accent-tok
                           :padding '((lh 0) (ch 0))
                           :aria-label (format "切换语言 %s" llbl)
                           :help-echo lurl
                           :on-press (lambda () (funcall navigate lurl)))))))
       (etaf-node 'text (list :color dim-tok)
                  (list (format "共 %d 章" (length leaves)))))
     (when (>= panel-cols 22)
       (etaf-node 'text (list :color dim-tok) (list "[ / ] 调宽")))))))

(defun etaf-web-docs--render-sidebar-panel (st panel-cols in-drawer)
  "Render sidebar/drawer header, ordinary flat filter, scrollable tree & footer."
  (let* ((items (plist-get st :tree-items))
         (active-key (plist-get st :active-key))
         (leaves (plist-get st :leaves))
         (lang-switch (plist-get st :lang-switch))
         (filter-ref (plist-get st :filter-ref))
         (query (etaf-value filter-ref))
         (filtered (etaf-web-docs--filter-tree-items items query))
         (expanded-ref (plist-get st :expanded-ref))
         (expanded (if (and (stringp query) (not (string-empty-p (string-trim query))))
                       (etaf-web-docs--all-branch-keys filtered)
                     (etaf-value expanded-ref)))
         (on-select (plist-get st :on-select))
         (on-toggle-sidebar (plist-get st :on-toggle-sidebar))
         (navigate (plist-get st :navigate))
         (fg-tok (etaf-theme-token :ui-fg "#d8e1e6"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#5c6e78"))
         (accent-tok (etaf-theme-token :ui-accent "#63c5da"))
         (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa"))
         (on-toggle (lambda (next) (etaf-set-value expanded-ref next)))
         (tree-body
          (if filtered
              (etaf-web-docs--render-tree-rows
               filtered expanded active-key panel-cols on-toggle on-select)
            (etaf-node 'box (list :width 'stretch :padding '((lh 1) (ch 1)))
                       (list (etaf-view
                              (etaf-ui-empty :title "无匹配章节"
                                          :description "清空关键字查看全部目录。")))))))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch
                 :height (if in-drawer 'auto 'stretch)
                 :min-height '(lh 0)
                 :overflow (if in-drawer 'visible 'hidden))
     (delq
      nil
      (list
       (etaf-web-docs--render-sidebar-header
        in-drawer filter-ref on-toggle-sidebar fg-tok dim-tok hover-bg)
       (if in-drawer
           (etaf-node 'box (list :width 'stretch
                                 :padding-left '(ch 1) :padding-right '(ch 1))
                      (list tree-body))
         (etaf-node
          'box (list :ref 'docs-sidebar-scroll :width 'stretch
                     :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0)
                     :overflow 'scroll :role 'region :tab-index 0
                     :aria-label "文档目录列表")
          (list (etaf-node 'column (list :width 'stretch :height 'auto
                                         :padding-left '(ch 1) :padding-right '(ch 1)
                                         :padding-bottom '(lh 1))
                           (list tree-body)))))
       (unless in-drawer
         (etaf-web-docs--render-sidebar-footer
          lang-switch leaves panel-cols navigate dim-tok accent-tok)))))))

(defun etaf-web-docs--render-prev-next (prev next narrow navigate)
  "Render bottom Prev/Next chapter cards aligned to the reading column."
  (when (or prev next)
    (let ((fg-tok (etaf-theme-token :ui-fg "#d8e1e6"))
          (muted-tok (etaf-theme-token :ui-muted-fg "#8496a0"))
          (accent-tok (etaf-theme-token :ui-accent "#63c5da"))
          (panel-bg (etaf-theme-token :web-sidebar-bg "#f7f9fb"))
          (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa"))
          (border (etaf-web-docs--border :ui-border "#36444c" 1)))
      (etaf-node
       'flex (list :width 'stretch :column-gap '(ch 2) :row-gap '(lh 1)
                   :flex-wrap (if narrow 'wrap 'nowrap))
       (delq
        nil
        (list
         (when prev
           (let ((purl (plist-get prev :url))
                 (plbl (plist-get prev :label)))
             (etaf-node
              'column
              (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 22)
                    :padding '((lh 0) (ch 2))
                    :background-color panel-bg
                    :border border
                    :hover-style (list :background-color hover-bg)
                    :role 'button :tab-index 0 :pointer 'hand
                    :ref 'docs-prev-chapter
                    :aria-label (format "上一章 %s" plbl)
                    :on-press (lambda () (funcall navigate purl)))
              (list
               (etaf-node 'text (list :color muted-tok) (list "← 上一章 (H)"))
               (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                          (list plbl))))))
         (when next
           (let ((nurl (plist-get next :url))
                 (nlbl (plist-get next :label)))
             (etaf-node
              'column
              (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 22)
                    :cross-align 'end
                    :padding '((lh 0) (ch 2))
                    :background-color panel-bg
                    :border border
                    :hover-style (list :background-color hover-bg)
                    :role 'button :tab-index 0 :pointer 'hand
                    :ref 'docs-next-chapter
                    :aria-label (format "下一章 %s" nlbl)
                    :on-press (lambda () (funcall navigate nurl)))
              (list
               (etaf-node 'text (list :color muted-tok)
                          (list "下一章 (L) →"))
               (etaf-node 'text (list :font-weight 'bold :color accent-tok)
                          (list nlbl))))))))))))

(defun etaf-web-docs--render-breadcrumb-row (dock-sidebar narrow crumb-line
                                                        on-open-drawer on-toggle-sidebar
                                                        muted-tok dim-tok accent-tok)
  "Render article breadcrumb row with inline drawer/sidebar trigger when folded."
  (when (or (not dock-sidebar)
            (and (stringp crumb-line) (not (string-empty-p crumb-line))))
    (etaf-node
     'flex (list :width 'stretch :align-items 'center
                 :column-gap '(ch 1) :row-gap '(lh 0) :flex-wrap 'wrap)
     (delq
      nil
      (list
       (unless dock-sidebar
         (etaf-view
          (etaf-ui-button :label "≡ 目录" :variant 'ghost :ref 'docs-drawer-trigger
                       :color accent-tok :padding '((lh 0) (ch 1))
                       :help-echo "打开文档目录 (s)"
                       :on-press (if narrow on-open-drawer on-toggle-sidebar))))
       (when (and (not dock-sidebar)
                  (stringp crumb-line) (not (string-empty-p crumb-line)))
         (etaf-node 'text (list :color dim-tok) (list "│")))
       (when (and (stringp crumb-line) (not (string-empty-p crumb-line)))
         (etaf-node 'text (list :color muted-tok) (list crumb-line))))))))

(defun etaf-web-docs--render-article-pane (st right-cols narrow dock-sidebar theme)
  "Render independently scrollable right article pane with symmetric grid."
  (let* ((_media-rev (etaf-value (plist-get st :media-rev)))
         (doc (plist-get st :doc))
         (page-dir (plist-get st :page-dir))
         (open-link (plist-get st :open-link))
         (title (plist-get st :title))
         (breadcrumb (plist-get st :breadcrumb))
         (prev (plist-get st :prev))
         (next (plist-get st :next))
         (navigate (plist-get st :navigate))
         (on-open-drawer (plist-get st :on-open-drawer))
         (on-toggle-sidebar (plist-get st :on-toggle-sidebar))
         (measure-cap (or (etaf-value (plist-get st :measure-ref)) 84))
         (pad-h (if narrow 1 3))
         (avail (max 32 (- right-cols (* 2 pad-h))))
         (content-cols (min measure-cap avail))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8496a0"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#5c6e78"))
         (accent-tok (etaf-theme-token :ui-accent "#63c5da"))
         (crumb-line (mapconcat #'identity
                                (append breadcrumb (when title (list title)))
                                "  /  "))
         (crumb-row (etaf-web-docs--render-breadcrumb-row
                     dock-sidebar narrow crumb-line
                     on-open-drawer on-toggle-sidebar
                     muted-tok dim-tok accent-tok)))
    (etaf-node
     'box
     (list :key 'docs-article-pane :ref 'web-scroll :id "web-scroll"
           :width '(ch 0) :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
           :height 'stretch :min-height '(lh 0) :overflow 'scroll
           :role 'region :tab-index 0 :aria-label "文档正文"
           :region (if dock-sidebar
                       '(:id docs-body :label "文档正文" :key "t" :direct t
                             :neighbors (:left docs-sidebar))
                     '(:id docs-body :label "文档正文" :key "t" :direct t)))
     (list
      (etaf-node
       'column (list :width 'stretch :height 'auto :cross-align 'center
                     :padding (list (list 'lh 1) (list 'ch pad-h)))
       (list
        (etaf-node
         'column (list :width (list 'ch content-cols) :item-gap '(lh 1))
         (delq nil
               (list crumb-row
                     (etaf-web--render-markdown-blocks
                      doc :theme-mode theme :dir page-dir :open-link open-link
                      :line-grid t :max-cols content-cols :show-title t)
                     (etaf-web-docs--render-prev-next
                      prev next narrow navigate))))))))))

(defun etaf-web-docs--render-view (st rctx)
  "Render full-height Docs split-tree Page Controller ST for RCTX."
  (let* ((vw (max 44 (or (plist-get rctx :width) 96)))
         (cw (max 1.0 (float (or (plist-get rctx :char-width)
                                 (car (etaf-web--cell-metrics))))))
         (vw-px (or (plist-get rctx :width-px) (round (* vw cw))))
         (theme (or (plist-get rctx :theme) 'auto))
         (narrow (< vw etaf-web-docs--wide-breakpoint))
         (collapsed (etaf-value (plist-get st :collapsed-ref)))
         (dock-sidebar (and (not narrow) (not collapsed)))
         (drawer-open (plist-get st :drawer-open-ref))
         (sidebar-width-ref (plist-get st :sidebar-width-ref))
         (min-px (round (* etaf-web-docs--min-sidebar-cols cw)))
         (max-px (max (+ min-px (round (* 6 cw)))
                      (round (* 0.44 vw-px))))
         (default-px (round (* etaf-web-docs--default-sidebar-cols cw)))
         (raw-px (or (etaf-value sidebar-width-ref) default-px))
         (clamped-px (max min-px (min raw-px max-px)))
         (sidebar-cols (max etaf-web-docs--min-sidebar-cols
                            (round (/ (float clamped-px) cw))))
         (right-cols (if dock-sidebar
                         (max 40 (- vw sidebar-cols 1))
                       vw)))
    (etaf-node
     'flex (list :flex-direction 'column
                 :width 'stretch
                 :height 'stretch
                 :flex-grow 1
                 :flex-basis '(lh 0)
                 :min-height '(lh 0)
                 :overflow 'hidden)
     (list
      (etaf-node
       'flex (list :flex-direction 'row
                   :width 'stretch
                   :height 'stretch
                   :flex-grow 1
                   :flex-basis '(lh 0)
                   :min-height '(lh 0)
                   :overflow 'hidden)
       (delq
        nil
        (list
         ;; Left fixed-width independently scrollable sidebar (same theme canvas)
         (when dock-sidebar
           (etaf-node
            'flex (list :key 'docs-sidebar-pane
                        :flex-direction 'column
                        :width (list 'px clamped-px)
                        :flex-shrink 0
                        :height 'stretch
                        :min-height '(lh 0)
                        :overflow 'hidden
                        :region '(:id docs-sidebar :label "文档目录" :key "w"
                                      :direct t :number-mode activate
                                      :neighbors (:right docs-body)))
            (list (etaf-web-docs--render-sidebar-panel st sidebar-cols nil))))
         ;; Full-height draggable divider (`etaf-ui-pane-resizer')
         (when dock-sidebar
           (etaf-node
            'box (list :key 'docs-resizer-slot :height 'stretch :flex-shrink 0)
            (list
             (etaf-view
              (etaf-ui-pane-resizer
               :ref 'docs-pane-resizer
               :size clamped-px
               :min min-px
               :max max-px
               :on-change (lambda (next-px)
                            (etaf-set-value sidebar-width-ref next-px)))))))
         ;; Right independently scrollable symmetric article pane
         (etaf-web-docs--render-article-pane st right-cols narrow dock-sidebar theme))))
      ;; Left slide-over drawer (automatically suppressed whenever sidebar docks)
      (etaf-view
       (etaf-ui-drawer
        :open (and (not dock-sidebar) (etaf-value drawer-open))
        :title "文档目录"
        :placement 'left
        :width '(ch 34)
        :modal t
        :on-close (lambda () (etaf-set-value drawer-open nil))
        (expr (etaf-web-docs--render-sidebar-panel st 28 t))))))))

;;; ---------------------------------------------------------------------------
;;; Opener & Registration
;;; ---------------------------------------------------------------------------

(defun etaf-web-docs--window-metrics (buf)
  "Return `(WIDTH-COLS WIDTH-PX CHAR-WIDTH)' for buffer BUF's window."
  (let* ((win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (live (window-live-p win))
         (w (if live (window-body-width win) 96))
         (cell-w (car (etaf-web--cell-metrics)))
         (px (if live (window-body-width win t) (* w cell-w)))
         (cw (if (and live (> w 0) (> px 0))
                 (/ (float px) w)
               (float cell-w))))
    (list w px cw)))

(defun etaf-web-docs--make-controls (buf focus-input sidebar-width-ref
                                         collapsed-ref drawer-open-ref)
  "Return plist of interactive sidebar/filter handlers for docs buffer BUF."
  (list
   :toggle
   (lambda ()
     (interactive)
     (let ((vw (nth 0 (etaf-web-docs--window-metrics buf))))
       (if (< vw etaf-web-docs--wide-breakpoint)
           (etaf-set-value drawer-open-ref (not (etaf-value drawer-open-ref)))
         (etaf-set-value collapsed-ref (not (etaf-value collapsed-ref))))))
   :step
   (lambda (delta-cols)
     (let* ((m (etaf-web-docs--window-metrics buf))
            (vw (nth 0 m))
            (vw-px (nth 1 m))
            (cw (nth 2 m))
            (min-px (round (* etaf-web-docs--min-sidebar-cols cw)))
            (max-px (max (+ min-px (round (* 6 cw))) (round (* 0.44 vw-px))))
            (cur (or (etaf-value sidebar-width-ref)
                     (round (* etaf-web-docs--default-sidebar-cols cw))))
            (next (max min-px (min max-px (+ cur (round (* delta-cols cw)))))))
       (when (>= vw etaf-web-docs--wide-breakpoint)
         (etaf-set-value collapsed-ref nil)
         (etaf-set-value sidebar-width-ref next)
         (message "侧栏宽度: %d 列" (round (/ (float next) cw))))))
   :focus-filter
   (lambda ()
     (interactive)
     (let ((vw (nth 0 (etaf-web-docs--window-metrics buf))))
       (if (< vw etaf-web-docs--wide-breakpoint)
           (progn
             (etaf-set-value drawer-open-ref t)
             (when (functionp focus-input)
               (funcall focus-input 'docs-drawer-filter)))
         (etaf-set-value collapsed-ref nil)
         (when (functionp focus-input)
           (funcall focus-input 'docs-sidebar-filter)))))))

(defun etaf-web-docs--make-keys (controls pn navigate)
  "Build Docs page `:keys' alist from CONTROLS plist, prev/next PN, NAVIGATE."
  (let ((toggle (plist-get controls :toggle))
        (step (plist-get controls :step))
        (focus-filter (plist-get controls :focus-filter)))
    (delq
     nil
     (list
      (list "s" toggle "切换文档目录")
      (list "/" focus-filter "筛选文档章节")
      (list "[" (lambda () (interactive) (funcall step -4)) "缩窄侧栏")
      (list "]" (lambda () (interactive) (funcall step 4)) "加宽侧栏")
      (when (car pn)
        (let ((purl (plist-get (car pn) :url)))
          (list "H" (lambda () (interactive) (funcall navigate purl)) "上一章")))
      (when (cdr pn)
        (let ((nurl (plist-get (cdr pn) :url)))
          (list "L" (lambda () (interactive) (funcall navigate nurl)) "下一章")))))))

(defun etaf-web-docs--build-state (ctx tree doc title page-dir pn)
  "Build Docs controller state plist and controls `(ST . CONTROLS)'."
  (let* ((buf (plist-get ctx :buffer))
         (navigate (plist-get ctx :navigate))
         (key-to-url (plist-get tree :key-to-url))
         (sidebar-width-ref (or (plist-get ctx :sidebar-width-px)
                                (etaf-ref nil :name 'docs-sidebar-width)))
         (measure-ref (or (plist-get ctx :docs-measure)
                          (etaf-ref 84 :name 'docs-measure)))
         (collapsed-ref (etaf-ref nil :name 'docs-collapsed))
         (drawer-open-ref (etaf-ref nil :name 'docs-drawer-open))
         (controls (etaf-web-docs--make-controls
                    buf (plist-get ctx :focus-input)
                    sidebar-width-ref collapsed-ref drawer-open-ref))
         (st (list :title title :doc doc :page-dir page-dir
                   :open-link (plist-get ctx :open-link)
                   :media-rev (etaf-ref 0 :name 'docs-media-rev)
                   :tree-items (plist-get tree :items)
                   :leaves (plist-get tree :leaves)
                   :active-key (plist-get tree :active-key)
                   :lang-switch (plist-get tree :lang-switch)
                   :breadcrumb (plist-get tree :breadcrumb)
                   :prev (car pn) :next (cdr pn)
                   :navigate navigate
                   :sidebar-width-ref sidebar-width-ref
                   :measure-ref measure-ref
                   :collapsed-ref collapsed-ref
                   :drawer-open-ref drawer-open-ref
                   :filter-ref (etaf-ref "" :name 'docs-filter)
                   :expanded-ref (etaf-ref (plist-get tree :expanded)
                                           :name 'docs-expanded)
                   :on-toggle-sidebar (plist-get controls :toggle)
                   :on-open-drawer (lambda () (etaf-set-value drawer-open-ref t))
                   :on-select (lambda (k)
                                (when-let* ((target (gethash k key-to-url)))
                                  (etaf-set-value drawer-open-ref nil)
                                  (funcall navigate target))))))
    (cons st controls)))

(defun etaf-web-docs--open (ctx)
  "Open a Docs split-tree view for CTX, or return `fallback' when unsuitable."
  (let* ((url (plist-get ctx :url))
         (html (plist-get ctx :html))
         (dom (or (plist-get ctx :dom)
                  (and (stringp html) (etaf-web--parse-html html))))
         (sidebar (and dom (etaf-web-docs--find-sidebar dom url)))
         (tree (and sidebar (etaf-web-docs--extract-tree sidebar url)))
         (items (plist-get tree :items))
         (leaves (plist-get tree :leaves)))
    (if (or (null sidebar) (null items) (< (length leaves) 3))
        'fallback
      (let* ((page-dir (etaf-web--page-dir url))
             (index-file (expand-file-name "index.md" page-dir))
             (rewriter (etaf-web--make-local-image-rewriter page-dir))
             (compiled (etaf-web--compile html :base-url url :image-rewriter rewriter))
             (markdown (plist-get compiled :markdown))
             (title (or (plist-get compiled :title) (car (etaf-web--url-parts url)))))
        (if (etaf-web--markdown-thin-p markdown)
            'fallback
          (make-directory page-dir t)
          (etaf-web--write-utf8 (expand-file-name "source.html" page-dir) html)
          (etaf-web--write-utf8 index-file markdown)
          (etaf-web--write-meta page-dir url title nil)
          (let* ((doc (etaf-web--parse-embedded-markdown markdown))
                 (outline (etaf-web--markdown-outline doc))
                 (pn (etaf-web-docs--resolve-prev-next
                      dom leaves (plist-get tree :active-key) url))
                 (built (etaf-web-docs--build-state ctx tree doc title page-dir pn))
                 (st (car built))
                 (controls (cdr built))
                 (measure-ref (plist-get st :measure-ref))
                 (media-rev (plist-get st :media-rev))
                 (buf (plist-get ctx :buffer))
                 (disposed nil)
                 (img-cancel nil)
                 (dispose (lambda ()
                            (setq disposed t)
                            (when (functionp img-cancel)
                              (etaf-web--safe-cancel img-cancel)
                              (setq img-cancel nil)))))
            (funcall
             (plist-get ctx :on-ready)
             (list :title title :mode-label "文档" :own-scroll t :outline outline
                   :render (lambda (rctx) (etaf-web-docs--render-view st rctx))
                   :keys (etaf-web-docs--make-keys controls pn (plist-get ctx :navigate))
                   :on-width (lambda (delta)
                               (let* ((cur (or (etaf-value measure-ref) 84))
                                      (next (max 56 (min 112 (+ cur delta)))))
                                 (etaf-set-value measure-ref next)
                                 next))
                   :dispose dispose))
            (when (and etaf-web-download-images
                       (etaf-web--remote-image-references markdown))
              (setq img-cancel
                    (etaf-web--backfill-images-async
                     page-dir index-file
                     (lambda (changed)
                       (when (and changed (not disposed) (buffer-live-p buf))
                         (etaf-set-value media-rev (1+ (etaf-value media-rev)))
                         (when-let* ((rt (etaf-runtime-for-buffer buf)))
                           (condition-case err
                               (etaf-runtime-flush rt)
                             (error (message "etaf-web-docs: flush error: %s"
                                             (error-message-string err)))))))
                     url)))
            dispose))))))

(etaf-web-register-adapter
 :name 'docs
 :label "文档"
 :priority 60
 :match-html #'etaf-web-docs--match-html-p
 :open #'etaf-web-docs--open)

(provide 'etaf-web-adapter-docs)
;;; etaf-web-adapter-docs.el ends here
