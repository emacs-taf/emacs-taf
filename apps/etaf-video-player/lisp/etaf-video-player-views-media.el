;;; etaf-video-player-views-media.el --- Left Media Drawer views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Pure presentation Components for `etaf-video-player''s collapsible left
;; Media Drawer (Queue, Chapters, Bookmarks, and Watch History tabs).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-media)
(require 'etaf-video-player-views)

(etaf-define-component etaf-video-player--view-track-row
    (&key position title subtitle duration watched active on-press)
  "Render one two-line playlist item with border-left accent and calm hover."
  :render
  (let ((row-ref (intern (format "video-track-%d" position))))
    (etaf-view
     (flex :position 'relative :width 'stretch :height '(lh 2)
           :align-items 'center :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
           :role 'button :tab-index 0 :aria-selected (and active t)
           :pointer (unless active 'hand)
           :ref row-ref
           :help-echo (format "播放第 %d 个：%s" (1+ position) title)
           :on-press on-press
           :background-color (etaf-video-player-color (if active :accent-soft :surface))
           :border-left (list '(px 2) 'solid
                              (etaf-video-player-color (if active :accent :surface)))
       (text (expr (number-to-string (1+ position))))
       (flex :flex-direction 'column :height '(lh 2) :min-width '(ch 0)
             :flex-grow 1 :flex-basis '(ch 0)
         (box :height '(lh 1) :overflow 'hidden :font-weight (if active 'bold 'normal)
              :color (etaf-video-player-color (if active :accent-text :ink))
              :hover-style (unless active (list :color (etaf-video-player-color :accent-text)))
           (text (expr title)))
         (box :height '(lh 1) :overflow 'hidden
              :color (etaf-video-player-color (if active :muted :dim))
           (text (expr (if watched (format "%s · %s" subtitle watched) subtitle)))))
       (box :width '(ch 5) :height '(lh 1) :flex-shrink 0 :text-align 'right
            :color (etaf-video-player-color (if active :accent-text :muted))
         (text (expr duration)))))))

(etaf-define-component etaf-video-player--view-queue-tab
    (&key entries active count filter-ref list-rows total-label
          on-play on-enqueue on-remove on-move-up on-move-down
          on-enqueue-siblings on-sort-queue)
  "Render the filterable, sortable playlist queue inside the left drawer."
  :render
  (let* ((query (string-trim (downcase (or (etaf-video-player--view-value filter-ref) ""))))
         (visible (if (string-empty-p query)
                      entries
                    (cl-remove-if-not
                     (lambda (entry)
                       (or (string-match-p (regexp-quote query)
                                           (downcase (or (plist-get (cdr entry) :title) "")))
                           (string-match-p (regexp-quote query)
                                           (downcase (or (plist-get (cdr entry) :subtitle) "")))))
                     entries)))
         (summary (if (string-empty-p query)
                      total-label
                    (format "命中 %d / %d 个" (length visible) count))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-grow 1 :min-height '(lh 0)
       (flex :height '(lh 2) :flex-shrink 0 :align-items 'center
             :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
         (etaf-text-input :bind filter-ref :placeholder "筛选队列..."
                          :hide-label t :variant 'outlined :width '(ch 18)
                          :ref 'video-queue-filter)
         (etaf-video-player--pill :ref 'video-queue-add :label "+" :tone 'surface
                                  :help "添加视频、目录或 .m3u 到队列" :on-press on-enqueue)
         (etaf-video-player--pill :ref 'video-queue-del :label "−" :tone 'surface
                                  :help "移除当前条目 (D)" :on-press on-remove))
       (etaf-ui-virtual-list
        :if (> list-rows 0)
        :ref 'video-playlist-scroll
        :items visible
        :item-key #'car
        :item-height 2
        :overscan 4
        :width 'stretch
        :height (list 'lh list-rows)
        :selected-key active
        :on-activate (lambda (entry _idx) (funcall on-play (car entry)))
        :empty-label "没有匹配的队列条目"
        :label "播放队列"
        :render-item
        (lambda (entry _idx _sel-p)
          (let ((pos (car entry))
                (info (cdr entry)))
            (etaf-node
             'etaf-video-player--view-track-row
             (list :position pos
                   :title (plist-get info :title)
                   :subtitle (plist-get info :subtitle)
                   :duration (plist-get info :duration)
                   :watched (plist-get info :watched)
                   :active (= pos active)
                   :on-press (lambda () (funcall on-play pos)))
             nil))))
       (flex :height '(lh 1) :flex-shrink 0 :align-items 'center
             :justify-content 'space-between :padding '((lh 0) (ch 1))
             :border-top (etaf-video-player--border (etaf-video-player-color :line))
         (box :height '(lh 1) :flex-grow 1 :min-width '(ch 0) :overflow 'hidden
              :color (etaf-video-player-color :dim)
           (text (expr summary)))
         (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 0))
           (etaf-video-player--pill :ref 'video-queue-siblings :label "同目录" :tone 'ghost
                                    :help "把当前视频同目录全部剧集加入队列"
                                    :on-press on-enqueue-siblings)
           (etaf-video-player--pill :ref 'video-queue-sort :label "排序" :tone 'ghost
                                    :help "按名称排序队列"
                                    :on-press on-sort-queue)
           (etaf-video-player--pill :ref 'video-queue-up :label "↑" :tone 'ghost
                                    :help "上移当前项 (K)" :on-press on-move-up)
           (etaf-video-player--pill :ref 'video-queue-down :label "↓" :tone 'ghost
                                    :help "下移当前项 (J)" :on-press on-move-down)))))))

(defun etaf-video-player--history-subtitle (rec)
  "Format progress subtitle string for history record REC."
  (let* ((pos (plist-get rec :position))
         (dur (plist-get rec :duration))
         (pct (when (and (numberp dur) (> dur 0))
                (min 100 (round (* 100.0 (/ (float pos) dur)))))))
    (if pct
        (format "%s / %s · %d%%"
                (etaf-video-player--fmt-clock pos)
                (etaf-video-player--fmt-clock dur) pct)
      (format "已看 %s" (etaf-video-player--fmt-clock pos)))))

(etaf-define-component etaf-video-player--view-chapter-row
    (&key chapter active on-seek)
  "Render one clickable chapter row in the Chapters tab."
  :render
  (let ((idx (plist-get chapter :index))
        (title (plist-get chapter :title))
        (span (format "%s – %s"
                      (etaf-video-player--fmt-clock (plist-get chapter :start))
                      (etaf-video-player--fmt-clock (plist-get chapter :end)))))
    (etaf-view
     (flex :ref (intern (format "video-chapter-%d" idx))
           :width 'stretch :height '(lh 2) :align-items 'center
           :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
           :role 'button :tab-index 0 :aria-selected (and active t)
           :pointer (unless active 'hand)
           :background-color (etaf-video-player-color (if active :accent-soft :surface))
           :border-left (list '(px 2) 'solid
                              (etaf-video-player-color (if active :accent :surface)))
           :help-echo (format "跳转到章节：%s" title)
           :on-press (lambda () (funcall on-seek (plist-get chapter :start)))
       (text (expr (format "%02d" (1+ idx))))
       (flex :flex-direction 'column :height '(lh 2) :flex-grow 1 :min-width '(ch 0)
         (box :height '(lh 1) :overflow 'hidden
              :font-weight (if active 'bold 'normal)
              :color (etaf-video-player-color (if active :accent-text :ink))
              :hover-style (unless active (list :color (etaf-video-player-color :accent-text)))
           (text (expr title)))
         (box :height '(lh 1) :overflow 'hidden
              :color (etaf-video-player-color :dim)
           (text (expr span))))))))

(etaf-define-component etaf-video-player--view-chapters-tab
    (&key media-ref chapters-ref active-chapter-ref list-rows on-seek)
  "Render embedded container chapters (from libmpv or ffprobe)."
  :render
  (let* ((live-ch (etaf-video-player--view-value chapters-ref))
         (info (etaf-video-player--view-value media-ref))
         (chapters (or live-ch (plist-get info :chapters)))
         (active-idx (etaf-video-player--view-value active-chapter-ref)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-grow 1 :min-height '(lh 0)
       (box :if (> list-rows 0) :ref 'video-chapters-scroll
            :width 'stretch :height (list 'lh list-rows) :overflow 'scroll
         (flex :flex-direction 'column :width 'stretch
           (etaf-video-player--view-chapter-row
            :for (ch chapters) :key (plist-get ch :index)
            :chapter ch :active (eql (plist-get ch :index) active-idx)
            :on-seek on-seek)
           (flex :if (null chapters) :flex-direction 'column :padding '((lh 2) (ch 2))
                 :gap '((lh 1) (ch 0))
             (box :height '(lh 1) :color (etaf-video-player-color :muted)
               (text "当前视频无内嵌章节"))
             (box :height '(lh 1) :color (etaf-video-player-color :dim)
               (text "含章节的 MP4 / MKV 自动显示")))))
       (box :height '(lh 1) :flex-shrink 0 :padding '((lh 0) (ch 2)) :overflow 'hidden
            :border-top (etaf-video-player--border (etaf-video-player-color :line))
            :color (etaf-video-player-color :dim)
         (text (expr (if chapters
                         (format "共 %d 章 · M-p / M-n 切换" (length chapters))
                       "M-p / M-n 上下章"))))))))

(etaf-define-component etaf-video-player--view-bookmarks-tab
    (&key bookmarks-ref list-rows on-add on-seek on-remove)
  "Render SQLite timestamp bookmarks for the active video."
  :render
  (let ((items (etaf-video-player--view-value bookmarks-ref)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-grow 1 :min-height '(lh 0)
       (flex :height '(lh 2) :flex-shrink 0 :align-items 'center
             :justify-content 'space-between :padding '((lh 0) (ch 2))
         (box :height '(lh 1) :color (etaf-video-player-color :muted)
           (text (expr (format "书签 %d 条" (length items)))))
         (etaf-video-player--pill :ref 'video-bookmark-add-drawer
                                  :label "+ 记此刻 m" :tone 'accent
                                  :help "在当前播放位置添加书签 (m)" :on-press on-add))
       (box :if (> list-rows 0) :ref 'video-bookmarks-scroll
            :width 'stretch :height (list 'lh list-rows) :overflow 'scroll
         (flex :flex-direction 'column :width 'stretch
           (flex :for (bm items) :key (plist-get bm :id)
                 :width 'stretch :height '(lh 2) :align-items 'center
                 :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
             (box :height '(lh 1) :flex-shrink 0 :padding '((lh 0) (ch 1))
                  :role 'button :tab-index 0 :pointer 'hand
                  :background-color (etaf-video-player-color :warn-bg)
                  :color (etaf-video-player-color :warn) :font-weight 'bold
                  :help-echo "跳转到此书签"
                  :on-press (lambda () (funcall on-seek (plist-get bm :position)))
               (text (expr (etaf-video-player--fmt-clock (plist-get bm :position)))))
             (box :height '(lh 1) :flex-grow 1 :min-width '(ch 0) :overflow 'hidden
                  :role 'button :tab-index 0 :pointer 'hand
                  :color (etaf-video-player-color :ink)
                  :hover-style (list :color (etaf-video-player-color :accent-text))
                  :help-echo "跳转到此书签"
                  :on-press (lambda () (funcall on-seek (plist-get bm :position)))
               (text (expr (let ((note (plist-get bm :note)))
                             (if (and (stringp note) (not (string-empty-p note)))
                                 note "时间书签")))))
             (etaf-video-player--pill :label "×" :tone 'ghost :help "删除书签"
                                      :on-press (lambda () (funcall on-remove (plist-get bm :id)))))
           (flex :if (null items) :flex-direction 'column :padding '((lh 2) (ch 2))
                 :gap '((lh 1) (ch 0))
             (box :height '(lh 1) :color (etaf-video-player-color :muted)
               (text "暂无书签"))
             (box :height '(lh 1) :color (etaf-video-player-color :dim)
               (text "按 m 标记当前画面位置")))))
       (box :height '(lh 1) :flex-shrink 0 :padding '((lh 0) (ch 2)) :overflow 'hidden
            :border-top (etaf-video-player--border (etaf-video-player-color :line))
            :color (etaf-video-player-color :dim)
         (text "m 添加书签 · 点击时间戳直达"))))))

(etaf-define-component etaf-video-player--view-history-tab
    (&key history-ref list-rows on-open on-delete on-clear)
  "Render recent playback history from SQLite with one-click resume."
  :render
  (let ((items (etaf-video-player--view-value history-ref)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-grow 1 :min-height '(lh 0)
       (flex :height '(lh 2) :flex-shrink 0 :align-items 'center
             :justify-content 'space-between :padding '((lh 0) (ch 2))
         (box :height '(lh 1) :color (etaf-video-player-color :muted)
           (text (expr (format "最近观看 %d 条" (length items)))))
         (etaf-video-player--pill :if items :ref 'video-history-clear
                                  :label "清空" :tone 'ghost
                                  :help "清空全部观看历史" :on-press on-clear))
       (box :if (> list-rows 0) :ref 'video-history-scroll
            :width 'stretch :height (list 'lh list-rows) :overflow 'scroll
         (flex :flex-direction 'column :width 'stretch
           (flex :for (rec items) :key (plist-get rec :path)
                 :width 'stretch :height '(lh 2) :align-items 'center
                 :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
             (flex :flex-direction 'column :height '(lh 2) :flex-grow 1 :min-width '(ch 0)
                   :role 'button :tab-index 0 :pointer 'hand
                   :help-echo (format "打开并续播：%s" (plist-get rec :path))
                   :on-press (lambda () (funcall on-open (plist-get rec :path)))
               (box :height '(lh 1) :overflow 'hidden
                    :color (etaf-video-player-color :ink)
                    :hover-style (list :color (etaf-video-player-color :accent-text))
                 (text (expr (file-name-nondirectory (plist-get rec :path)))))
               (box :height '(lh 1) :overflow 'hidden
                    :color (etaf-video-player-color :dim)
                 (text (expr (etaf-video-player--history-subtitle rec)))))
             (etaf-video-player--pill :label "×" :tone 'ghost :help "删除该条历史"
                                      :on-press (lambda () (funcall on-delete (plist-get rec :path)))))
           (box :if (null items) :padding '((lh 2) (ch 2))
                :color (etaf-video-player-color :dim)
             (text "暂无本地视频观看记录"))))
       (box :height '(lh 1) :flex-shrink 0 :padding '((lh 0) (ch 2)) :overflow 'hidden
            :border-top (etaf-video-player--border (etaf-video-player-color :line))
            :color (etaf-video-player-color :dim)
         (text "点击记录直接打开并续播"))))))

(etaf-define-component etaf-video-player--view-left-drawer
    (&key left-tab-ref count entries active total-label filter-ref
          media-ref chapters-ref active-chapter-ref bookmarks-ref history-ref
          on-select-tab on-play on-enqueue on-remove on-move-up on-move-down
          on-enqueue-siblings on-sort-queue
          on-seek on-bookmark-add on-bookmark-remove
          on-history-open on-history-delete on-history-clear
          position left top width height)
  "Render the collapsible left Media Drawer with four leaf-scoped tabs."
  :render
  (let* ((tab (or (etaf-video-player--view-value left-tab-ref) 'queue))
         (total-rows (if (and (consp height) (eq (car height) 'lh)) (cadr height) 20))
         (list-rows-toolbar (max 0 (- total-rows 5)))
         (list-rows-plain (max 0 (- total-rows 3))))
    (etaf-view
     (flex :position (or position 'static) :left (or left '(px 0)) :top (or top '(lh 0))
           :width (or width (list 'ch etaf-video-player--sidebar-cols))
           :height (or height 'stretch)
           :flex-direction 'column :overflow 'hidden
           :region '(:id media :label "媒体栏" :key "w" :direct t
                         :number-mode activate :enter video-tab-queue)
           :background-color (etaf-video-player-color :surface)
           :border-right (etaf-video-player--border (etaf-video-player-color :line))
       (flex :height '(lh 2) :flex-shrink 0 :align-items 'center
             :border-bottom (etaf-video-player--border (etaf-video-player-color :line))
         (etaf-video-player--tab-item
          :ref 'video-tab-queue :label (format "队列 %d" count)
          :active (eq tab 'queue) :help "播放队列"
          :on-press (lambda () (funcall on-select-tab 'queue)))
         (etaf-video-player--tab-item
          :ref 'video-tab-chapters :label "章节"
          :active (eq tab 'chapters) :help "内嵌章节导航"
          :on-press (lambda () (funcall on-select-tab 'chapters)))
         (etaf-video-player--tab-item
          :ref 'video-tab-bookmarks :label "书签"
          :active (eq tab 'bookmarks) :help "时间戳书签"
          :on-press (lambda () (funcall on-select-tab 'bookmarks)))
         (etaf-video-player--tab-item
          :ref 'video-tab-history :label "历史"
          :active (eq tab 'history) :help "最近观看历史"
          :on-press (lambda () (funcall on-select-tab 'history))))
       (etaf-video-player--view-queue-tab
        :if (eq tab 'queue)
        :entries entries :active active :count count :filter-ref filter-ref
        :list-rows list-rows-toolbar :total-label total-label
        :on-play on-play :on-enqueue on-enqueue :on-remove on-remove
        :on-move-up on-move-up :on-move-down on-move-down
        :on-enqueue-siblings on-enqueue-siblings :on-sort-queue on-sort-queue)
       (etaf-video-player--view-chapters-tab
        :if (eq tab 'chapters)
        :media-ref media-ref :chapters-ref chapters-ref
        :active-chapter-ref active-chapter-ref
        :list-rows list-rows-plain :on-seek on-seek)
       (etaf-video-player--view-bookmarks-tab
        :if (eq tab 'bookmarks)
        :bookmarks-ref bookmarks-ref :list-rows list-rows-toolbar
        :on-add on-bookmark-add :on-seek on-seek :on-remove on-bookmark-remove)
       (etaf-video-player--view-history-tab
        :if (eq tab 'history)
        :history-ref history-ref :list-rows list-rows-toolbar
        :on-open on-history-open :on-delete on-history-delete :on-clear on-history-clear)))))

(provide 'etaf-video-player-views-media)
;;; etaf-video-player-views-media.el ends here
