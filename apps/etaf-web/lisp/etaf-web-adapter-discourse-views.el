;;; etaf-web-adapter-discourse-views.el --- Discourse topic list & navigation views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Presentational two-pane topic list, category overview grid, and left
;; navigation rail views for the `etaf-web' Discourse adapter.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-views)
(require 'etaf-web-adapter-discourse-data)

;;; ---------------------------------------------------------------------------
;;; View rendering: Two-Pane Forum & Airy Topic List
;;; ---------------------------------------------------------------------------

(defun etaf-web-discourse--render-topic-row-narrow (row-props topic selected-p
                                                              fg-tok muted-tok dim-tok
                                                              accent-tok dot-tok tag-str)
  "Render narrow stacked layout for Discourse TOPIC row."
  (let ((title (plist-get topic :title))
        (cat-name (plist-get topic :category-name))
        (author (plist-get topic :author))
        (replies (plist-get topic :replies))
        (views (etaf-web-discourse--compact-count (plist-get topic :views)))
        (activity (plist-get topic :activity)))
    (etaf-node
     'column (append row-props (list :item-gap '(lh 0)))
     (list
      (etaf-node 'text (list :font-weight (if selected-p 'bold 'normal) :color fg-tok)
                 (list title))
      (etaf-node
       'flex (list :align-items 'center :column-gap '(ch 1) :flex-wrap 'wrap)
       (delq
        nil
        (list
         (when cat-name (etaf-ui-icon 'dot :set 'svg :min-width 1 :color dot-tok))
         (when cat-name (etaf-node 'text (list :color muted-tok) (list cat-name)))
         (unless (string-empty-p author)
           (etaf-node 'text (list :color dim-tok) (list (format "· @%s" author))))
         (when tag-str
           (etaf-node 'text (list :color (if selected-p accent-tok muted-tok))
                      (list tag-str)))
         (etaf-node
          'text (list :color dim-tok)
          (list (mapconcat #'identity
                           (delq nil
                                 (list (format "· 回复 %d" replies)
                                       (format "浏览 %s" views)
                                       (unless (string-empty-p activity) activity)))
                           " · "))))))))))

(defun etaf-web-discourse--render-topic-row-wide (row-props topic selected-p
                                                            fg-tok muted-tok dim-tok
                                                            accent-tok dot-tok
                                                            people-line tag-str)
  "Render wide single-line column layout for Discourse TOPIC row."
  (let ((title (plist-get topic :title))
        (cat-name (plist-get topic :category-name))
        (replies (plist-get topic :replies))
        (views (etaf-web-discourse--compact-count (plist-get topic :views)))
        (activity (plist-get topic :activity)))
    (etaf-node
     'flex (append row-props (list :align-items 'center :column-gap '(ch 2)))
     (list
      (etaf-node
       'column (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 26) :item-gap '(lh 0))
       (delq nil
             (list
              (etaf-node 'text (list :font-weight (if selected-p 'bold 'normal) :color fg-tok)
                         (list title))
              (when (or (not (string-empty-p people-line)) tag-str)
                (etaf-node
                 'flex (list :align-items 'center :column-gap '(ch 1) :flex-wrap 'wrap)
                 (delq nil
                       (list
                        (unless (string-empty-p people-line)
                          (etaf-node 'text (list :color (if selected-p muted-tok dim-tok))
                                     (list people-line)))
                        (when (and (not (string-empty-p people-line)) tag-str)
                          (etaf-node 'text (list :color dim-tok) (list "·")))
                        (when tag-str
                          (etaf-node 'text (list :color (if selected-p accent-tok muted-tok))
                                     (list tag-str))))))))))
      (etaf-node
       'flex (list :width '(ch 18) :flex-shrink 0 :align-items 'center :column-gap '(ch 1))
       (if cat-name
           (list (etaf-node 'box (list :flex-shrink 0)
                            (list (etaf-ui-icon 'dot :set 'svg :min-width 2 :color dot-tok)))
                 (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                                       :min-width '(ch 0) :overflow 'hidden)
                            (list (etaf-node 'text (list :color muted-tok)
                                             (list (truncate-string-to-width
                                                    cat-name 14 0 nil "…"))))))
         (list (etaf-node 'text (list :color dim-tok) (list "—")))))
      (etaf-node
       'flex (list :flex-shrink 0 :align-items 'center :column-gap '(ch 1))
       (list
        (etaf-node 'box (list :width '(ch 6) :flex-shrink 0 :text-align 'right)
                   (list (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                                    (list (format "%d" replies)))))
        (etaf-node 'box (list :width '(ch 7) :flex-shrink 0 :text-align 'right)
                   (list (etaf-node 'text (list :color muted-tok) (list views))))
        (etaf-node 'box (list :width '(ch 11) :flex-shrink 0 :text-align 'right)
                   (list (etaf-node 'text (list :color dim-tok) (list activity))))))))))

(defun etaf-web-discourse--render-topic-row (topic idx selected-p narrow navigate)
  "Render one airy editorial Discourse TOPIC row at IDX for WIDE or NARROW."
  (let* ((fg-tok (etaf-theme-token :ui-fg "#1f2328"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#59636e"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
         (accent-tok (etaf-theme-token :ui-accent "#0969da"))
         (sel-bg (etaf-theme-token :web-selected-bg "#eef5fc"))
         (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa"))
         (accent-bar (etaf-web-discourse--border :ui-accent "#0969da" 3))
         (row-border (etaf-web-discourse--border :web-border-soft "#eaeef2" 1))
         (title (plist-get topic :title))
         (dot-tok (etaf-web-discourse--category-dot-token (plist-get topic :category-id)))
         (author (plist-get topic :author))
         (last-poster (plist-get topic :last-poster))
         (tags (plist-get topic :tags))
         (people-line
          (mapconcat #'identity
                     (delq nil
                           (list (unless (string-empty-p author) (format "@%s" author))
                                 (when (and (not (string-empty-p last-poster))
                                            (not (equal last-poster author)))
                                   (format "最新回复 @%s" last-poster))))
                     " · "))
         (tag-str (when tags
                    (mapconcat (lambda (tg) (format "#%s" tg)) (seq-take tags 3) " ")))
         (url (plist-get topic :url))
         (row-props
          (append
           (list :key (format "topic-%S-%d" (plist-get topic :id) idx)
                 :ref (intern (format "discourse-topic-%d" idx))
                 :width 'stretch :padding-top '(lh 0.5) :padding-bottom '(lh 0.5)
                 :padding-left '(ch 1) :padding-right '(ch 1)
                 :border-bottom row-border :role 'button :tab-index 0 :pointer 'hand
                 :aria-label title :on-press (lambda () (funcall navigate url)))
           (if selected-p
               (list :background-color sel-bg :border-left accent-bar :aria-selected t)
             (list :hover-style (list :background-color hover-bg))))))
    (if narrow
        (etaf-web-discourse--render-topic-row-narrow
         row-props topic selected-p fg-tok muted-tok dim-tok accent-tok dot-tok tag-str)
      (etaf-web-discourse--render-topic-row-wide
       row-props topic selected-p fg-tok muted-tok dim-tok accent-tok dot-tok
       people-line tag-str))))

(defun etaf-web-discourse--render-category-row (cat origin navigate fg-tok muted-tok
                                                    dim-tok border-soft hover-bg)
  "Render one category overview row for CAT."
  (let* ((cid (alist-get 'id cat))
         (slug (or (alist-get 'slug cat) "category"))
         (name (or (alist-get 'name cat) slug))
         (desc (string-trim (or (alist-get 'description_text cat) "")))
         (count (or (alist-get 'topic_count cat) 0))
         (week (or (alist-get 'topics_week cat) 0))
         (dot-tok (etaf-web-discourse--category-dot-token cid))
         (target (format "%s/c/%s/%d" origin slug cid)))
    (etaf-node
     'flex
     (list :key (format "cat-%S" cid) :width 'stretch :align-items 'center
           :column-gap '(ch 2) :padding-top '(lh 0.5) :padding-bottom '(lh 0.5)
           :padding-left '(ch 1) :padding-right '(ch 1)
           :border-bottom border-soft :hover-style (list :background-color hover-bg)
           :role 'button :tab-index 0 :pointer 'hand :aria-label name
           :on-press (lambda () (funcall navigate target)))
     (list
      (etaf-node
       'column (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 16) :item-gap '(lh 0))
       (delq nil
             (list
              (etaf-node 'flex (list :align-items 'center :column-gap '(ch 1))
                         (list (etaf-ui-icon 'dot :set 'svg :min-width 2 :color dot-tok)
                               (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                                          (list name))))
              (unless (string-empty-p desc)
                (etaf-node 'text (list :color muted-tok)
                           (list (truncate-string-to-width desc 92 0 nil "…")))))))
      (etaf-node
       'box (list :flex-shrink 0)
       (list (etaf-node 'text (list :color dim-tok)
                        (list (format "话题 %s · 本周 %d"
                                      (etaf-web-discourse--compact-count count)
                                      week)))))))))

(defun etaf-web-discourse--render-categories-grid (cats origin navigate)
  "Render clean frameless Discourse CATS overview list."
  (let ((fg-tok (etaf-theme-token :ui-fg "#1f2328"))
        (muted-tok (etaf-theme-token :ui-muted-fg "#59636e"))
        (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
        (border-soft (etaf-web-discourse--border :web-border-soft "#eaeef2" 1))
        (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa")))
    (if (null cats)
        (etaf-view (etaf-ui-empty :title "暂无分类数据"
                               :description "该论坛未公开分类目录。"))
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (mapcar (lambda (cat)
                 (etaf-web-discourse--render-category-row
                  cat origin navigate fg-tok muted-tok dim-tok border-soft hover-bg))
               cats)))))

(defun etaf-web-discourse--render-nav-item (key ref label active-p on-press
                                                icon-name &optional icon-color
                                                count-str panel-cols)
  "Render one inset Swiss-grid navigation row for sidebar or drawer.
Uses a fixed 2ch leading `etaf-ui-icon' gutter so view icons and category dots
align along one vertical axis."
  (let* ((fg-tok (etaf-theme-token :ui-fg "#1f2328"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#59636e"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
         (accent-tok (etaf-theme-token :ui-accent "#0969da"))
         (sel-bg (etaf-theme-token :web-selected-bg "#eef5fc"))
         (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa"))
         (accent-bar (etaf-web-discourse--border :ui-accent "#0969da" 2))
         (is-cat (eq icon-name 'dot))
         (glyph-color (cond
                       (icon-color icon-color)
                       (active-p accent-tok)
                       (t dim-tok)))
         (reserve (+ 7 (if count-str (+ 2 (string-width count-str)) 0)))
         (budget (max 8 (- (or panel-cols 26) reserve)))
         (disp (if (> (string-width label) budget)
                   (truncate-string-to-width label budget 0 nil "…")
                 label)))
    (etaf-node
     'flex
     (append
      (list :key key
            :width 'stretch
            :height '(lh 1)
            :align-items 'center
            :column-gap '(ch 1)
            :padding-left '(ch 1)
            :padding-right '(ch 1)
            :role 'button :tab-index 0 :pointer 'hand
            :aria-label label
            :help-echo label
            :on-press on-press)
      (when ref (list :ref ref))
      (if active-p
          (list :background-color sel-bg
                :border-left accent-bar
                :aria-selected t)
        (list :hover-style (list :background-color hover-bg))))
     (delq
      nil
      (list
       (etaf-node 'box (list :width '(ch 2) :flex-shrink 0)
                  (list (etaf-ui-icon icon-name :set 'svg :min-width 2
                                      :color glyph-color)))
       (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                             :min-width '(ch 0) :overflow 'hidden)
                  (list (etaf-node 'text
                                   (list :color (if active-p
                                                    (if is-cat fg-tok accent-tok)
                                                  muted-tok)
                                         :font-weight (if active-p 'bold 'normal))
                                   (list disp))))
       (when (and count-str (not (string-empty-p count-str)))
         (etaf-node 'box (list :flex-shrink 0)
                    (list (etaf-node 'text
                                     (list :color (if active-p muted-tok dim-tok))
                                     (list count-str))))))))))

(defun etaf-web-discourse--render-nav-body (tab cat-id shown-cats pick-tab pick-cat
                                                panel-cols dim-tok border-soft)
  "Render navigation views and category links list for the Discourse rail."
  (etaf-node
   'column (list :width 'stretch :item-gap '(lh 0) :focus-group 'vertical)
   (append
    (list
     (etaf-node 'flex (list :width 'stretch :align-items 'center
                            :justify-content 'space-between
                            :padding-left '(ch 1) :padding-right '(ch 1)
                            :padding-bottom '(lh 0))
                (list (etaf-node 'text (list :font-weight 'bold :color dim-tok)
                                 (list "发现"))))
     (etaf-web-discourse--render-nav-item
      'nav-latest 'discourse-tab-latest "最新话题"
      (and (eq tab 'latest) (null cat-id))
      (funcall pick-tab 'latest) 'clock nil nil panel-cols)
     (etaf-web-discourse--render-nav-item
      'nav-top 'discourse-tab-top "热门讨论"
      (and (eq tab 'top) (null cat-id))
      (funcall pick-tab 'top) 'star nil nil panel-cols)
     (etaf-web-discourse--render-nav-item
      'nav-unanswered 'discourse-tab-unanswered "未回复"
      (and (eq tab 'unanswered) (null cat-id))
      (funcall pick-tab 'unanswered) 'reply nil nil panel-cols)
     (etaf-web-discourse--render-nav-item
      'nav-categories 'discourse-tab-categories "全部分类"
      (eq tab 'categories)
      (funcall pick-tab 'categories) 'list nil nil panel-cols))
    (when shown-cats
      (append
       (list
        (etaf-node 'box (list :width 'stretch :padding-left '(ch 1) :padding-right '(ch 1))
                   (list (etaf-node 'box (list :width 'stretch :height '(lh 1)
                                               :border-bottom border-soft)
                                    nil)))
        (etaf-node 'flex (list :width 'stretch :align-items 'center
                               :justify-content 'space-between
                               :padding-top '(lh 1) :padding-left '(ch 1)
                               :padding-right '(ch 1))
                   (list
                    (etaf-node 'text (list :font-weight 'bold :color dim-tok) (list "分类"))
                    (etaf-node 'text (list :color dim-tok)
                               (list (format "%d" (length shown-cats)))))))
       (mapcar
        (lambda (cat)
          (let* ((cid (alist-get 'id cat))
                 (slug (or (alist-get 'slug cat) ""))
                 (name (or (alist-get 'name cat) slug))
                 (count (or (alist-get 'topic_count cat) 0))
                 (cnt-str (when (> count 0) (etaf-web-discourse--compact-count count))))
            (etaf-web-discourse--render-nav-item
             (format "rail-cat-%S" cid) nil name (eql cid cat-id)
             (funcall pick-cat cid slug)
             'dot (etaf-web-discourse--category-dot-token cid)
             cnt-str panel-cols)))
        shown-cats))))))

(defun etaf-web-discourse--render-nav-header (site-title site-desc panel-cols
                                                         on-toggle-sidebar
                                                         fg-tok dim-tok hover-bg)
  "Render site identity header and collapse button for the Discourse rail."
  (etaf-node
   'column (list :width 'stretch :flex-shrink 0
                 :padding-top '(lh 1) :padding-bottom '(lh 1)
                 :padding-left '(ch 2) :padding-right '(ch 2) :item-gap '(lh 0))
   (delq
    nil
    (list
     (etaf-node
      'flex (list :width 'stretch :align-items 'center
                  :justify-content 'space-between :column-gap '(ch 1))
      (list
       (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)
                             :min-width '(ch 0) :overflow 'hidden)
                  (list (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                                   (list (truncate-string-to-width
                                          site-title (max 10 (- panel-cols 7)) 0 nil "…")))))
       (etaf-node 'box (list :flex-shrink 0 :hover-style (list :background-color hover-bg))
                  (list (etaf-ui-icon 'sidebar :set 'svg :min-width 2 :color dim-tok
                                      :aria-label "折叠侧栏" :help-echo "折叠导航栏 (s)"
                                      :on-press on-toggle-sidebar)))))
     (when (and (stringp site-desc) (not (string-empty-p site-desc)))
       (etaf-node 'text (list :color dim-tok)
                  (list (truncate-string-to-width
                         site-desc (max 12 (- panel-cols 4)) 0 nil "…"))))))))

(defun etaf-web-discourse--render-nav-panel (st panel-cols in-drawer)
  "Render seamless same-canvas left navigation rail for ST."
  (let* ((tab (etaf-value (plist-get st :tab)))
         (cat-id (etaf-value (plist-get st :category-id)))
         (cats (etaf-value (plist-get st :categories)))
         (site-title (or (plist-get st :site-title) (plist-get st :origin)))
         (site-desc (plist-get st :site-desc))
         (on-tab (plist-get st :on-tab))
         (on-category (plist-get st :on-category))
         (on-toggle-sidebar (plist-get st :on-toggle-sidebar))
         (drawer-open (plist-get st :drawer-open-ref))
         (fg-tok (etaf-theme-token :ui-fg "#1f2328"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
         (hover-bg (etaf-theme-token :web-hover-bg "#f4f7fa"))
         (border-soft (etaf-web-discourse--border :web-border-soft "#eaeef2" 1))
         (pick-tab (lambda (k)
                     (lambda () (etaf-set-value drawer-open nil) (funcall on-tab k))))
         (pick-cat (lambda (cid slug)
                     (lambda () (etaf-set-value drawer-open nil)
                       (funcall on-category cid slug))))
         (nav-body (etaf-web-discourse--render-nav-body
                    tab cat-id (seq-take cats 24) pick-tab pick-cat
                    panel-cols dim-tok border-soft)))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch
                 :height (if in-drawer 'auto 'stretch) :min-height '(lh 0)
                 :overflow (if in-drawer 'visible 'hidden))
     (delq
      nil
      (list
       (unless in-drawer
         (etaf-web-discourse--render-nav-header
          site-title site-desc panel-cols on-toggle-sidebar fg-tok dim-tok hover-bg))
       (if in-drawer
           (etaf-node 'box (list :width 'stretch :padding-left '(ch 1) :padding-right '(ch 1))
                      (list nav-body))
         (etaf-node
          'box (list :ref 'discourse-sidebar-scroll :width 'stretch
                     :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0)
                     :overflow 'scroll :role 'region :tab-index 0 :aria-label "论坛导航")
          (list (etaf-node 'column (list :width 'stretch :height 'auto
                                         :padding-left '(ch 1) :padding-right '(ch 1)
                                         :padding-bottom '(lh 1))
                           (list nav-body)))))
       (unless in-drawer
         (etaf-node
          'flex (list :width 'stretch :flex-shrink 0 :align-items 'center
                      :justify-content 'space-between :padding-top '(lh 0.5)
                      :padding-bottom '(lh 0.5) :padding-left '(ch 2) :padding-right '(ch 2))
          (delq nil
                (list (etaf-node 'text (list :color dim-tok) (list "s 折叠"))
                      (when (>= panel-cols 20)
                        (etaf-node 'text (list :color dim-tok) (list "[ / ] 调宽"))))))))))))

(defun etaf-web-discourse--active-heading (tab cat-id by-id)
  "Return human heading string for active Discourse TAB and CAT-ID."
  (cond
   ((and cat-id by-id (gethash cat-id by-id))
    (or (alist-get 'name (gethash cat-id by-id)) "分类"))
   ((eq tab 'top) "热门讨论")
   ((eq tab 'unanswered) "未回复")
   ((eq tab 'categories) "全部分类")
   (t "最新话题")))

(defun etaf-web-discourse--render-feed-header (dock-sidebar narrow-rows heading tab
                                                            topics query-ref on-search
                                                            on-toggle-sidebar
                                                            fg-tok dim-tok accent-tok)
  "Render feed title bar with optional sidebar trigger and flat search input."
  (etaf-node
   'flex (list :width 'stretch :align-items 'center
               :justify-content 'space-between
               :column-gap '(ch 2) :row-gap '(lh 1) :flex-wrap 'wrap)
   (list
    (etaf-node
     'flex (list :align-items 'center :column-gap '(ch 1) :flex-wrap 'wrap)
     (delq
      nil
      (list
       (unless dock-sidebar
         (etaf-view
          (etaf-ui-button :label "≡ 分类" :variant 'ghost :color accent-tok
                       :padding '((lh 0) (ch 1))
                       :help-echo "打开论坛导航栏 (s)" :on-press on-toggle-sidebar)))
       (unless dock-sidebar
         (etaf-node 'text (list :color dim-tok) (list "│")))
       (etaf-node 'text (list :font-weight 'bold :color fg-tok) (list heading))
       (unless (eq tab 'categories)
         (etaf-node 'text (list :color dim-tok)
                    (list (format "· %d 条" (length topics))))))))
    (etaf-node
     'box (list :width (if narrow-rows 'stretch '(ch 30)) :flex-shrink 0)
     (list
      (etaf-web--plain-input-view
       :bind query-ref :ref 'discourse-search-input
       :label "搜索话题" :icon 'search :width 'stretch
       :placeholder "搜索话题或关键词…"
       :on-submit on-search
       :on-clear (lambda () (funcall on-search ""))))))))

(defun etaf-web-discourse--render-feed-table (topics selected-idx narrow-rows navigate
                                                     dim-tok border-soft)
  "Render topic table with wide column header or empty state."
  (etaf-node
   'column (list :width 'stretch :item-gap '(lh 0))
   (delq
    nil
    (append
     (unless narrow-rows
       (list
        (etaf-node
         'flex (list :width 'stretch :column-gap '(ch 2)
                     :padding-bottom '(lh 0.5) :padding-left '(ch 1)
                     :padding-right '(ch 1) :border-bottom border-soft)
         (list
          (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0))
                     (list (etaf-node 'text (list :color dim-tok) (list "话题"))))
          (etaf-node 'box (list :width '(ch 18) :flex-shrink 0)
                     (list (etaf-node 'text (list :color dim-tok) (list "分类"))))
          (etaf-node
           'flex (list :flex-shrink 0 :align-items 'center :column-gap '(ch 1))
           (list
            (etaf-node 'box (list :width '(ch 6) :flex-shrink 0 :text-align 'right)
                       (list (etaf-node 'text (list :color dim-tok) (list "回复"))))
            (etaf-node 'box (list :width '(ch 7) :flex-shrink 0 :text-align 'right)
                       (list (etaf-node 'text (list :color dim-tok) (list "浏览"))))
            (etaf-node 'box (list :width '(ch 11) :flex-shrink 0 :text-align 'right)
                       (list (etaf-node 'text (list :color dim-tok) (list "活跃"))))))))))
     (if topics
         (cl-loop for tp in topics
                  for idx from 0
                  collect (etaf-web-discourse--render-topic-row
                           tp idx (eql idx selected-idx) narrow-rows navigate))
       (list (etaf-view (etaf-ui-empty :title "没有找到话题"
                                    :description "换个关键词或分类再试试。"))))))))

(defun etaf-web-discourse--render-feed-footer (page-num topics more-url loading-more
                                                        on-more narrow-rows dim-tok)
  "Render pagination footer and shortcut hint for Discourse topic list."
  (etaf-node
   'flex (list :width 'stretch :align-items 'center :justify-content 'space-between
               :column-gap '(ch 2) :row-gap '(lh 1) :flex-wrap 'wrap
               :padding-top '(lh 0.5))
   (delq
    nil
    (list
     (etaf-node
      'flex (list :align-items 'center :column-gap '(ch 2))
      (delq nil
            (list
             (etaf-node 'text (list :color dim-tok)
                        (list (format "第 %d 页 · 已载入 %d 条"
                                      page-num (length topics))))
             (when more-url
               (etaf-view
                (etaf-ui-button
                 :label (if loading-more "加载中…" "加载更多 →")
                 :variant 'secondary :disabled (and loading-more t)
                 :ref 'discourse-load-more :padding '((lh 0) (ch 1))
                 :on-press on-more))))))
     (unless narrow-rows
       (etaf-node 'text (list :color dim-tok)
                  (list "n/p 移动 · RET 进帖 · / 搜索 · s 侧栏")))))))

(defun etaf-web-discourse--render-feed-pane (st dock-sidebar narrow-rows pad-h container-w)
  "Render independently scrollable Discourse feed pane for ST."
  (let* ((tab (etaf-value (plist-get st :tab)))
         (cat-id (etaf-value (plist-get st :category-id)))
         (topics (etaf-value (plist-get st :topics)))
         (cats (etaf-value (plist-get st :categories)))
         (selected-idx (or (etaf-value (plist-get st :selected)) 0))
         (loading-more (etaf-value (plist-get st :loading-more)))
         (more-url (etaf-value (plist-get st :more-url)))
         (page-num (or (etaf-value (plist-get st :page-num)) 1))
         (active-search (etaf-value (plist-get st :active-search)))
         (origin (plist-get st :origin))
         (navigate (plist-get st :navigate))
         (on-search (plist-get st :on-search))
         (heading (etaf-web-discourse--active-heading tab cat-id (plist-get st :by-id)))
         (fg-tok (etaf-theme-token :ui-fg "#1f2328"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
         (accent-tok (etaf-theme-token :ui-accent "#0969da"))
         (border-soft (etaf-web-discourse--border :web-border-soft "#eaeef2" 1))
         (search-banner
          (when (and (stringp active-search) (not (string-empty-p active-search)))
            (etaf-node
             'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2))
             (list
              (etaf-node 'text (list :color accent-tok)
                         (list (format "搜索结果：%s（%d 条）" active-search (length topics))))
              (etaf-view
               (etaf-ui-button :label "清除搜索" :variant 'ghost :padding '((lh 0) (ch 1))
                            :on-press (lambda () (funcall on-search "")))))))))
    (etaf-node
     'box
     (list :key 'discourse-feed-pane :ref 'web-scroll :id "web-scroll"
           :width '(ch 0) :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
           :height 'stretch :min-height '(lh 0) :overflow 'scroll
           :role 'region :tab-index 0 :aria-label "论坛话题列表"
           :region (if dock-sidebar
                       '(:id discourse-feed :label "话题列表" :key "t"
                             :direct t :number-mode activate
                             :neighbors (:left discourse-sidebar))
                     '(:id discourse-feed :label "话题列表" :key "t"
                           :direct t :number-mode activate)))
     (list
      (etaf-node
       'column (list :width 'stretch :height 'auto :cross-align 'center
                     :padding (list (list 'lh 1) (list 'ch pad-h)))
       (list
        (etaf-node
         'column (list :width (list 'ch container-w) :item-gap '(lh 1))
         (delq
          nil
          (list
           (etaf-web-discourse--render-feed-header
            dock-sidebar narrow-rows heading tab topics (plist-get st :query-ref)
            on-search (plist-get st :on-toggle-sidebar) fg-tok dim-tok accent-tok)
           search-banner
           (if (eq tab 'categories)
               (etaf-web-discourse--render-categories-grid cats origin navigate)
             (etaf-web-discourse--render-feed-table
              topics selected-idx narrow-rows navigate dim-tok border-soft))
           (unless (eq tab 'categories)
             (etaf-web-discourse--render-feed-footer
              page-num topics more-url loading-more (plist-get st :on-more)
              narrow-rows dim-tok)))))))))))

(defun etaf-web-discourse--render-list-view (st rctx)
  "Render full-height two-pane Discourse topic list Page Controller ST."
  (let* ((vw (max 44 (or (plist-get rctx :width) 96)))
         (cw (max 1.0 (float (or (plist-get rctx :char-width)
                                 (car (etaf-web--cell-metrics))))))
         (vw-px (or (plist-get rctx :width-px) (round (* vw cw))))
         (narrow-pane (< vw etaf-web-discourse--wide-breakpoint))
         (collapsed (etaf-value (plist-get st :collapsed-ref)))
         (dock-sidebar (and (not narrow-pane) (not collapsed)))
         (drawer-open (plist-get st :drawer-open-ref))
         (sidebar-width-ref (plist-get st :sidebar-width-ref))
         (min-px (round (* etaf-web-discourse--min-sidebar-cols cw)))
         (max-px (max (+ min-px (round (* 6 cw))) (round (* 0.36 vw-px))))
         (default-cols (max etaf-web-discourse--default-sidebar-cols
                            (min 34 (round (* 0.17 vw)))))
         (clamped-px (max min-px (min (or (etaf-value sidebar-width-ref)
                                          (round (* default-cols cw)))
                                      max-px)))
         (sidebar-cols (max etaf-web-discourse--min-sidebar-cols
                            (round (/ (float clamped-px) cw))))
         (right-cols (if dock-sidebar (max 44 (- vw sidebar-cols 1)) vw))
         (narrow-rows (< right-cols etaf-web-discourse--narrow-breakpoint))
         (pad-h (cond (narrow-rows 1) ((>= right-cols 124) 4) (t 2)))
         (container-w (min 144 (max 40 (- right-cols (* 2 pad-h) 2))))
         (feed-pane (etaf-web-discourse--render-feed-pane
                     st dock-sidebar narrow-rows pad-h container-w)))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :height 'stretch
                 :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0) :overflow 'hidden)
     (list
      (etaf-node
       'flex (list :flex-direction 'row :width 'stretch :height 'stretch
                   :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0) :overflow 'hidden)
       (delq
        nil
        (list
         (when dock-sidebar
           (etaf-node
            'flex (list :key 'discourse-sidebar-pane :flex-direction 'column
                        :width (list 'px clamped-px) :flex-shrink 0
                        :height 'stretch :min-height '(lh 0) :overflow 'hidden
                        :region '(:id discourse-sidebar :label "论坛导航" :key "w"
                                      :direct t :number-mode activate
                                      :neighbors (:right discourse-feed)))
            (list (etaf-web-discourse--render-nav-panel st sidebar-cols nil))))
         (when dock-sidebar
           (etaf-node
            'box (list :key 'discourse-resizer-slot :height 'stretch :flex-shrink 0)
            (list
             (etaf-view
              (etaf-ui-pane-resizer
               :ref 'discourse-pane-resizer :size clamped-px
               :min min-px :max max-px
               :on-change (lambda (next-px)
                            (etaf-set-value sidebar-width-ref next-px)))))))
         feed-pane)))
      (etaf-view
       (etaf-ui-drawer
        :open (and (not dock-sidebar) (etaf-value drawer-open))
        :title (or (plist-get st :site-title) "论坛分类")
        :placement 'left :width '(ch 32) :modal t
        :on-close (lambda () (etaf-set-value drawer-open nil))
        (expr (etaf-web-discourse--render-nav-panel st 26 t))))))))


(provide 'etaf-web-adapter-discourse-views)
;;; etaf-web-adapter-discourse-views.el ends here
