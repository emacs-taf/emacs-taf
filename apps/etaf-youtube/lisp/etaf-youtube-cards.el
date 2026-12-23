;;; etaf-youtube-cards.el --- Layout helpers, feed gallery, and video cards -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Typography/grid layout helpers, responsive feed card grids, search/topic
;; filter headers, skeleton placeholders, and per-card reactive video cards
;; for `etaf-youtube'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-store)
(require 'etaf-youtube-state)
(require 'etaf-youtube-model)
(require 'etaf-youtube-login)

(declare-function image-size "image.c" (spec &optional pixels frame))

(defconst etaf-youtube--search-filters
  '(("全部" . "all")
    ("视频" . "videos")
    ("频道" . "channels")
    ("播放列表" . "playlists")
    ("直播" . "live"))
  "Search result filter chips shown on the search route.")

;;; ---------------------------------------------------------------------------
;;; Layout & typography helpers
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--border (color &optional px)
  "Return a solid border spec in COLOR with thickness PX (default 1)."
  (list (list 'px (or px 1)) 'solid color))

(defun etaf-youtube--display-cell (metrics)
  "Return METRICS's character cell as `(WIDTH . HEIGHT)' in pixels."
  (let* ((mw (and metrics (plist-get metrics :char-width)))
         (mh (and metrics (plist-get metrics :line-height)))
         (caps (unless (and (numberp mw) (> mw 1) (numberp mh) (> mh 1))
                 (etaf-display-capabilities)))
         (width (or (and (numberp mw) (> mw 1) mw)
                    (and caps (plist-get caps :cell-width))
                    8))
         (height (or (and (numberp mh) (> mh 1) mh)
                     (and caps (plist-get caps :cell-height))
                     17)))
    (cons (max 6 (min 24 width))
          (max 12 (min 48 height)))))

(defun etaf-youtube--columns (viewport metrics)
  "Return VIEWPORT's width in character columns using METRICS."
  (let* ((pixels (car-safe viewport))
         (char-width (car (etaf-youtube--display-cell metrics))))
    (max 24 (min 320 (floor (/ (or pixels 800) char-width))))))

(defun etaf-youtube--image-rows (columns metrics)
  "Return the 16:9 preview height in rows for COLUMNS character columns."
  (pcase-let* ((`(,char-width . ,line-height) (etaf-youtube--display-cell metrics)))
    (max 4 (min 20 (round (/ (* columns char-width 9.0)
                             (* 16.0 line-height)))))))

(defun etaf-youtube--thumbnail-size (image columns rows)
  "Fit IMAGE inside COLUMNS by ROWS without stretching portrait artwork."
  (let* ((size (and image (plist-get (etaf-display-capabilities) :graphic)
                    (image-size image t)))
         (cell (etaf-youtube--display-cell (etaf-display-metrics))))
    (if (not (and size (> (car size) 0) (> (cdr size) 0)))
        (cons columns rows)
      (let ((scale (min (/ (* columns (car cell)) (float (car size)))
                        (/ (* rows (cdr cell)) (float (cdr size))))))
        (cons (max 1 (min columns (round (/ (* scale (car size)) (car cell)))))
              (max 1 (min rows (round (/ (* scale (cdr size)) (cdr cell))))))))))

(defun etaf-youtube--clip (text width)
  "Return TEXT clipped to WIDTH columns with an ellipsis."
  (let ((text (replace-regexp-in-string "[\n\r]+" " " (or text ""))))
    (if (<= (string-width text) width)
        text
      (let ((result "") (index 0))
        (while (and (< index (length text))
                    (< (+ 1 (string-width result)) width))
          (setq result (concat result (char-to-string (aref text index)))
                index (1+ index)))
        (concat (string-trim-right result) "…")))))

(defun etaf-youtube--display-copy (text)
  "Keep one space between Chinese and Latin letters or digits in TEXT."
  (replace-regexp-in-string
   "\\([A-Za-z0-9]\\)\\([一-鿿]\\)" "\\1 \\2"
   (replace-regexp-in-string "\\([一-鿿]\\)\\([A-Za-z0-9]\\)" "\\1 \\2"
                             (or text ""))))

(defun etaf-youtube--clip-pixels (text pixels)
  "Return TEXT shortened so it fits PIXELS display pixels."
  (setq text (etaf-youtube--display-copy text))
  (if (or (string-empty-p text) (<= (etaf-string-pixel-width text) pixels))
      text
    (let ((result "") (index 0))
      (while (and (< index (length text))
                  (let ((candidate (concat result (char-to-string (aref text index)))))
                    (<= (etaf-string-pixel-width candidate) pixels)))
        (setq result (concat result (char-to-string (aref text index)))
              index (1+ index)))
      (string-trim-right result))))

(defun etaf-youtube--caption-lines (text pixels &optional lines)
  "Return TEXT as at most LINES lines fitting PIXELS pixels.
Prefers breaking on ASCII spaces when wrapping Latin words."
  (let ((text (replace-regexp-in-string "[\n\r]+" " "
                                        (etaf-youtube--display-copy text)))
        (lines (or lines 2))
        (result nil) (current "") (index 0) (overflow nil))
    (while (and (< index (length text)) (not overflow))
      (let* ((char (char-to-string (aref text index)))
             (candidate (concat current char)))
        (if (and (not (string-empty-p current))
                 (> (etaf-string-pixel-width candidate) pixels))
            (if (>= (length result) (1- lines))
                (setq overflow t)
              (let* ((len (length current))
                     (space-pos (cl-position ?\s current :from-end t)))
                (if (and space-pos (> space-pos (/ len 2))
                         (not (string= char " ")))
                    (progn
                      (push (string-trim-right (substring current 0 space-pos)) result)
                      (setq current (concat (substring current (1+ space-pos)) char)
                            index (1+ index)))
                  (push (string-trim-right current) result)
                  (setq current (if (string= char " ") "" char)
                        index (1+ index)))))
          (setq current candidate
                index (1+ index)))))
    (setq result (nreverse result))
    (if overflow
        (append result
                (list (concat (etaf-youtube--clip-pixels
                               current (- pixels (etaf-string-pixel-width "…")))
                              "…")))
      (if (string-empty-p current) result (append result (list current))))))

(defun etaf-youtube--chunk (items size)
  "Return ITEMS split into lists of at most SIZE."
  (let ((result nil))
    (while items
      (push (seq-take items size) result)
      (setq items (seq-drop items size)))
    (nreverse result)))

(defun etaf-youtube--card-rows (items columns)
  "Group ITEMS into landscape and portrait rows fitting COLUMNS.
Each entry retains its original zero-based index so visual grouping never
alters which video an activation opens."
  (let* ((entries (cl-loop for item in items for index from 0
                           collect (cons index item)))
         (short-p (lambda (entry)
                    (member (plist-get (cdr entry) :kind) '(short "short"))))
         (rows nil))
    (dolist (portrait '(nil t))
      (let* ((group (seq-filter (lambda (entry)
                                  (eq (not (null (funcall short-p entry))) portrait))
                                entries))
             (count (max 1 (min (if portrait 5 4)
                                (/ (+ columns 2) (if portrait 24 38)))))
             (width (max 18 (/ (- columns (* 2 (1- count))) count)))
             (first t))
        (dolist (row (etaf-youtube--chunk group count))
          (push (list :entries row :columns width :portrait portrait
                      :heading (and portrait first))
                rows)
          (setq first nil))))
    (nreverse rows)))

(defun etaf-youtube--seconds (value)
  "Return VALUE formatted as `M:SS' or `H:MM:SS'."
  (let ((total (etaf-youtube--parse-duration-seconds value)))
    (if (>= total 3600)
        (format "%d:%02d:%02d" (/ total 3600) (/ (% total 3600) 60) (% total 60))
      (format "%d:%02d" (/ total 60) (% total 60)))))

(defun etaf-youtube--view-title (view model)
  "Return human-readable title for VIEW using MODEL."
  (pcase view
    ('home "首页")
    ('shorts "Shorts")
    ('subscriptions "订阅内容")
    ('history "观看历史")
    ('playlists "播放列表")
    ('watch-later "稍后观看")
    ('liked "喜欢的视频")
    ('live "直播")
    ('search (format "搜索：%s" (etaf-youtube--read model :query)))
    ('channel "频道")
    ('playlist "播放列表")
    (_ "YouTube")))

;;; ---------------------------------------------------------------------------
;;; Filter Chips, Skeletons & Video Cards
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--search-filter-nodes (model colors filter)
  "Build search filter pill nodes for FILTER using COLORS."
  (mapcar
   (lambda (pair)
     (let* ((lbl (car pair))
            (val (cdr pair))
            (active (equal val (or filter "all"))))
       (etaf-node
        'box (list :height '(lh 1) :padding '((lh 0) (ch 2))
                   :role 'button :tab-index 0
                   :aria-label lbl :aria-selected active
                   :background-color (plist-get colors (if active :accent-soft :panel2))
                   :border (etaf-youtube--border
                            (plist-get colors (if active :accent :line)))
                   :color (plist-get colors (if active :accent :muted))
                   :pointer (unless active 'hand)
                   :hover-style (unless active
                                  (list :background-color (plist-get colors :hover)
                                        :color (plist-get colors :ink)))
                   :on-press (lambda ()
                               (unless active
                                 (etaf-youtube-set-filter model val))))
        (list (etaf-node 'text nil (list lbl))))))
   etaf-youtube--search-filters))

(etaf-define-component etaf-youtube-chip (&key model colors chip)
  "Render one filter chip with invariant border geometry and no active hover."
  :render
  (let ((selected (and (plist-get chip :selected) t))
        (title (or (plist-get chip :title) "")))
    (etaf-view
     (box :height '(lh 1) :padding '((lh 0) (ch 2))
          :role 'button :tab-index 0 :aria-label title :aria-selected selected
          :background-color (plist-get colors (if selected :accent-soft :panel2))
          :border (etaf-youtube--border (plist-get colors (if selected :accent :line)))
          :color (plist-get colors (if selected :accent :muted))
          :pointer (unless selected 'hand)
          :hover-style (unless selected
                         (list :background-color (plist-get colors :hover)
                               :color (plist-get colors :ink)))
          :on-press (lambda () (unless selected (etaf-youtube-apply-chip model chip)))
       (text (expr title))))))

(etaf-define-component etaf-youtube-chips (&key model colors chips)
  "Render selectable topic or channel tab chips."
  :view
  (flex :flex-direction 'row :flex-wrap 'wrap :column-gap '(ch 1)
        :row-gap '(lh 1) :flex-grow 1
    (etaf-youtube-chip :for (chip chips)
                       :key (or (plist-get chip :title) "")
                       :model model :colors colors :chip chip)))

(etaf-define-component etaf-youtube-list-header
    (&key model colors payload state view filter count)
  "Render the context header, search filter pills, topic chips or channel tabs."
  :render
  (let* ((title (or (etaf-youtube--nonempty-string (plist-get payload :title))
                    (etaf-youtube--view-title view model)))
         (filters (plist-get payload :filters))
         (tabs (plist-get payload :tabs))
         (count-label (if (and (integerp count) (> count 0))
                          (format "%s · %d 条" title count)
                        title)))
    (etaf-view
     (flex :flex-direction 'column :row-gap '(lh 1)
       (flex :flex-direction 'row :align-items 'center :justify-content 'space-between
             :column-gap '(ch 2)
         (flex :if (eq view 'search) :flex-direction 'row :flex-wrap 'wrap
               :column-gap '(ch 1) :row-gap '(lh 0) :flex-grow 1
           (expr (etaf-youtube--search-filter-nodes model colors filter)))
         (etaf-youtube-chips :if (and (not (eq view 'search)) filters)
                             :model model :colors colors :chips filters)
         (text :if (and (not (eq view 'search)) (null filters))
               :font-weight 'bold :color (plist-get colors :ink)
           (expr title))
         (box :if (not (eq state 'loading)) :flex-shrink 0
           (text :color (plist-get colors :dim) (expr count-label))))
       (etaf-youtube-chips :if tabs
                           :model model :colors colors :chips tabs)))))

(etaf-define-component etaf-youtube-skeleton-row (&key columns colors)
  "Render a placeholder card row while a list loads."
  :render
  (let* ((per-row (max 1 (min 4 (floor (/ (+ columns 2) 38)))))
         (card-columns (max 18 (floor (/ (- columns (* 2 (1- per-row))) per-row)))))
    (etaf-view
     (flex :flex-direction 'row :column-gap '(ch 2)
       (box :for (i (number-sequence 1 per-row)) :key i
            :width (list 'ch card-columns) :height '(lh 8)
            :background-color (plist-get colors :surface)
            :border (etaf-youtube--border (plist-get colors :line-soft)))))))

(defun etaf-youtube--card-metrics (model item columns image-rows image)
  "Compute layout and badge metadata plist for one gallery card."
  (let* ((inner-cols (max 14 (- columns 2)))
         (kind (plist-get item :kind))
         (portrait (member kind '(short "short")))
         (vid (plist-get item :id))
         (author (or (plist-get item :author) ""))
         (text-cols (max 10 (- inner-cols 2)))
         (pixels (* (max 8 (1- text-cols))
                    (car (etaf-youtube--display-cell (etaf-display-metrics)))))
         (duration (plist-get item :duration))
         (dur-sec (etaf-youtube--parse-duration-seconds duration))
         (is-live (or (plist-get item :live)
                      (and (stringp duration)
                           (string-match-p "LIVE\\|直播" duration))))
         (cached-resume (and (not is-live) (not portrait)
                             (etaf-youtube--store-cached-resume
                              (plist-get model :store) vid)))
         (resume-sec (and (numberp cached-resume) (> cached-resume 5) cached-resume))
         (pw (plist-get item :percent_watched)))
    (list :inner-cols inner-cols
          :image-size (etaf-youtube--thumbnail-size image inner-cols image-rows)
          :kind kind :portrait portrait :author author
          :channel-id (etaf-youtube--nonempty-string (plist-get item :channel_id))
          :has-author (not (string-empty-p author))
          :pixels pixels
          :title-lines (etaf-youtube--caption-lines (plist-get item :title) pixels 2)
          :meta (string-join
                 (seq-remove #'string-empty-p
                             (list (or (plist-get item :views) "")
                                   (or (plist-get item :published) "")))
                 " · ")
          :pct-watched (cond
                        ((and resume-sec (> dur-sec 0))
                         (min 100 (max 5 (round (* 100.0 (/ (float resume-sec) dur-sec))))))
                        ((and (numberp pw) (> pw 0)) (min 100 (round pw)))
                        (t nil))
          :top-badge (cond
                      (is-live "直播中")
                      (resume-sec (format "续播 %s" (etaf-youtube--clock resume-sec)))
                      ((member kind '(playlist "playlist")) "播放列表"))
          :top-accent (or is-live resume-sec)
          :dur-badge (cond
                      (is-live "LIVE")
                      ((or portrait (equal duration "Shorts")) "Shorts")
                      ((and duration (not (equal duration ""))
                            (> dur-sec 0)
                            (not (member kind '(channel "channel" playlist "playlist"))))
                       (etaf-youtube--seconds duration))))))

(etaf-define-component etaf-youtube-card
    (&key model colors item columns image-rows index)
  "Render one full-bleed bordered media card for ITEM."
  :bindings ((selected (plist-get model :selected))
             (item-index (etaf-prop :index))
             (item-source (etaf-prop :item))
             (selected-p (etaf-computed
                          (lambda () (eql (etaf-value selected) (etaf-value item-index)))))
             (image-version (etaf-youtube-images-version (plist-get model :images)))
             (artwork (etaf-computed
                       (lambda ()
                         (etaf-value image-version)
                         (etaf-youtube-images-descriptor
                          (plist-get model :images)
                          (plist-get (etaf-value item-source) :thumbnail)))
                       :test #'equal)))
  :render
  (let* ((active (etaf-value selected-p))
         (image (etaf-value artwork))
         (m (etaf-youtube--card-metrics model item columns image-rows image))
         (inner-cols (plist-get m :inner-cols))
         (image-size (plist-get m :image-size))
         (kind (plist-get m :kind))
         (portrait (plist-get m :portrait))
         (author (plist-get m :author))
         (channel-id (plist-get m :channel-id))
         (has-author (plist-get m :has-author))
         (pixels (plist-get m :pixels))
         (top-badge (plist-get m :top-badge))
         (top-accent (plist-get m :top-accent))
         (dur-badge (plist-get m :dur-badge))
         (pct-watched (plist-get m :pct-watched))
         (card-ref (intern (format "yt-card-%d" index))))
    (etaf-view
     (box :role 'button :tab-index 0 :aria-label (or (plist-get item :title) "")
          :aria-selected active :ref card-ref
          :width (list 'ch columns) :box-sizing 'border-box :overflow 'hidden
          :background-color (plist-get colors (if active :accent-soft :surface))
          :border (etaf-youtube--border (plist-get colors (if active :accent :line)))
          :pointer (unless active 'hand)
          :on-press (lambda () (etaf-youtube-press-item model index))
       (flex :flex-direction 'column :row-gap '(lh 0)
         (box :position 'relative :width 'stretch
              :height (list 'lh image-rows) :overflow 'hidden
              :background-color (plist-get colors :panel3)
           (flex :if image :flex-direction 'row :justify-content 'center
                 :align-items 'center :height (list 'lh image-rows)
             (image :src image :columns (car image-size) :rows (cdr image-size)))
           (box :if (not image) :width 'stretch :height 'stretch :text-align 'center
                :padding-top (list 'lh (max 0 (/ (- image-rows 1) 2)))
                :color (plist-get colors :dim)
             (text (expr (cond ((member kind '(channel "channel")) "频道")
                               ((member kind '(playlist "playlist")) "播放列表")
                               (t "视频")))))
           (box :if top-badge :position 'absolute :z-index 1
                :left '(ch 1) :top '(lh 0) :padding '((lh 0) (ch 1))
                :background-color (if top-accent
                                      (plist-get colors :accent)
                                    (plist-get colors :badge))
                :color (if top-accent "#FFFFFF" (plist-get colors :badge-ink))
             (text :font-weight 'bold (expr (or top-badge ""))))
           (box :if dur-badge :position 'absolute :z-index 1
                :left (list 'ch (max 0 (- inner-cols (string-width (or dur-badge "")) 2)))
                :top (list 'lh (max 0 (1- image-rows))) :padding '((lh 0) (ch 1))
                :background-color (plist-get colors :badge)
                :color (plist-get colors :badge-ink)
             (text (expr (or dur-badge "")))))
         (flex :if pct-watched :flex-direction 'row :width 'stretch :height '(lh 1)
               :background-color (plist-get colors :panel3)
           (box :width (list '% (or pct-watched 0)) :height '(lh 1)
                :background-color (plist-get colors :accent)))
         (flex :flex-direction 'column :padding '((lh 0.5) (ch 1)) :row-gap '(lh 0)
           (box :height '(lh 2) :overflow 'hidden :color (plist-get colors :ink)
                :hover-style (unless active (list :color (plist-get colors :accent)))
             (text :font-weight 'bold (expr (string-join (plist-get m :title-lines) "\n"))))
           (flex :flex-direction 'row :align-items 'center
                 :justify-content 'space-between :column-gap '(ch 1)
                 :height '(lh 1) :overflow 'hidden :wrap-mode 'none
             (box :if (and has-author (not portrait))
                  :flex-shrink 1 :height '(lh 1) :overflow 'hidden :wrap-mode 'none
                  :role (when channel-id 'button) :tab-index (when channel-id 0)
                  :color (plist-get colors (if active :accent :muted))
                  :pointer (when channel-id 'hand)
                  :hover-style (when channel-id (list :color (plist-get colors :accent)))
                  :help-echo (when channel-id (format "进入频道：%s" author))
                  :on-press (when channel-id
                              (lambda ()
                                (etaf-youtube-locate model 'channel (list :id channel-id))))
               (text (expr (etaf-youtube--clip-pixels author (/ pixels 2)))))
             (text :color (plist-get colors :dim)
                   (expr (etaf-youtube--clip-pixels
                          (plist-get m :meta)
                          (if has-author (/ pixels 2) pixels)))))))))))

(defun etaf-youtube--list-row-node (model colors view metrics row)
  "Build one horizontal card ROW node for `etaf-youtube-list'."
  (let* ((width (plist-get row :columns))
         (portrait (plist-get row :portrait))
         (cell (etaf-youtube--display-cell metrics))
         (height (if portrait
                     (max 4 (min 18 (round (/ (* width (car cell) 16.0)
                                              (* 9.0 (cdr cell))))))
                   (etaf-youtube--image-rows width metrics)))
         (cards (mapcar (lambda (entry)
                          (let ((item (cdr entry)))
                            (etaf-node 'etaf-youtube-card
                                       (list :model model :colors colors
                                             :item item :columns width
                                             :image-rows height
                                             :key (or (plist-get item :id) (car entry))
                                             :index (car entry))
                                       nil)))
                        (plist-get row :entries))))
    (etaf-view
     (flex :flex-direction 'column :row-gap '(lh 1)
       (flex :if (and (not (eq view 'shorts)) (plist-get row :heading))
             :flex-direction 'row :column-gap '(ch 1) :align-items 'center
         (etaf-ui-icon :name 'shorts :set 'etaf-youtube-brand
                       :color (plist-get colors :accent))
         (text :color (plist-get colors :ink) :font-weight 'bold "Shorts"))
       (flex :flex-direction 'row :column-gap '(ch 2) :align-items 'flex-start
         (expr cards))))))

(etaf-define-component etaf-youtube-list (&key model colors columns metrics)
  "Render the current feed, search or channel list as a responsive card grid."
  :bindings ((feed (plist-get model :feed))
             (status (plist-get model :feed-status))
             (more (plist-get model :feed-more))
             (route (plist-get model :route))
             (search-filter (plist-get model :filter)))
  :render
  (let* ((payload (etaf-value feed))
         (items (plist-get payload :items))
         (st-val (etaf-value status))
         (state (plist-get st-val :state))
         (view (plist-get (etaf-value route) :view))
         (cur-filter (etaf-value search-filter))
         (padding (if (< columns 70) 1 2))
         (inner (max 20 (- columns (* 2 padding))))
         (rows (etaf-youtube--card-rows items inner))
         (needs-login (string-match-p
                       "登录\\|login"
                       (concat (or (plist-get st-val :message) "") " "
                               (or (plist-get st-val :hint) "")))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch
           :background-color (plist-get colors :bg)
           :padding (list '(lh 1) (list 'ch padding)) :row-gap '(lh 1)
       (etaf-youtube-list-header :model model :colors colors :payload payload
                                 :state state :view view :filter cur-filter
                                 :count (length items))
       (flex :flex-direction 'column :row-gap '(lh 1) :if (eq state 'loading)
         (etaf-youtube-skeleton-row :columns inner :colors colors)
         (etaf-youtube-skeleton-row :columns inner :colors colors))
       (flex :flex-direction 'column :padding '((lh 2) (ch 2)) :row-gap '(lh 1)
             :background-color (plist-get colors :surface)
             :border (etaf-youtube--border (plist-get colors :line))
             :if (eq state 'error)
         (text :color (plist-get colors :danger) :font-weight 'bold
               (expr (or (plist-get st-val :message) "加载失败")))
         (text :color (plist-get colors :muted)
               (expr (or (plist-get st-val :hint)
                         "检查网络代理或登录状态后重试。")))
         (flex :flex-direction 'row :column-gap '(ch 1)
           (etaf-ui-button :label "重试" :variant 'secondary
                        :on-press (lambda () (etaf-youtube-refresh model)))
           (etaf-ui-button :if needs-login :label "登录" :variant 'primary
                        :on-press (lambda () (etaf-youtube-login model)))))
       (flex :flex-direction 'column :padding '((lh 2) (ch 2)) :row-gap '(lh 1)
             :if (and (eq state 'ready) (null items))
         (text :color (plist-get colors :ink) :font-weight 'bold "这里还没有内容")
         (text :color (plist-get colors :muted) "换个筛选条件，或按 r 刷新一次"))
       (expr
        (when (and items (not (eq state 'loading)))
          (mapcar (lambda (row)
                    (etaf-youtube--list-row-node model colors view metrics row))
                  rows)))
       (flex :flex-direction 'row :justify-content 'center :padding '((lh 1) (ch 0))
             :if (and (plist-get payload :next) (not (eq state 'loading)))
         (etaf-ui-button :label (if (plist-get (etaf-value more) :loading)
                                 "正在加载更多…"
                               "加载更多")
                      :variant 'secondary
                      :disabled (and (plist-get (etaf-value more) :loading) t)
                      :on-press (lambda () (etaf-youtube-load-more model))))))))

(provide 'etaf-youtube-cards)
;;; etaf-youtube-cards.el ends here
