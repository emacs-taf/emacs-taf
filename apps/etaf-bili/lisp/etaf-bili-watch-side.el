;;; etaf-bili-watch-side.el --- Watch View side panel and quality picker -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reusable Watch View controls, side panel tabs (Parts/Chapters, Subtitles,
;; Danmaku settings & feed, Comments with clickable timestamps, Related), and
;; the keyboard-navigable Quality/CDN picker list.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-bili-theme)
(require 'etaf-bili-views)
(require 'etaf-bili-model)

(defun etaf-bili--watch-focus-ref (runtime ref)
  "Focus host REF inside live RUNTIME (or current buffer's runtime)."
  (let ((rt (or runtime (etaf-runtime-for-buffer (current-buffer)))))
    (when (and rt ref (etaf-runtime-mounted-p rt)
               (etaf-runtime-host-props-for rt ref))
      (condition-case nil
          (etaf-focus rt ref)
        ((etaf-runtime-error etaf-event-error) nil)))))

(etaf-define-component etaf-bili--watch-chip
    (&key label icon active accent-color soft help on-press ref id)
  "Borderless modern transport/action control with quiet active/hover wash."
  :render
  (let ((fg (cond (active (etaf-bili-color :accent))
                  (accent-color accent-color)
                  (t (etaf-bili-color :muted))))
        (bg (cond (active (etaf-bili-color :accent-soft))
                  (soft (etaf-bili-color :panel3))
                  (t nil))))
    (etaf-view
     (box :ref ref :id id :height '(lh 1) :padding '((lh 0) (ch 1)) :flex-shrink 0
          :role 'button :tab-index 0 :help-echo help
          :background-color bg :color fg
          :font-weight (if (or active accent-color) 'bold 'normal)
          :pointer (unless active 'hand)
          :hover-style (unless active
                         (list :color (etaf-bili-color :ink)
                               :background-color (etaf-bili-color :hover)))
          :on-press on-press
       (etaf-ui-icon :if icon :name icon :set 'svg :size 0.85 :min-width 2 :color fg)
       (text :if (not icon) (expr label))))))

;;; Side Panel Tabs

(defun etaf-bili--side-tab-bar (pages tab tab-ref th)
  "Build the side panel tab strip for PAGES, active TAB, TAB-REF and height TH."
  (let ((tabs (list (cons 'parts (if (> (length pages) 1)
                                     (format "选集 %d" (length pages))
                                   "选集"))
                    (cons 'subtitles "字幕")
                    (cons 'danmaku "弹幕")
                    (cons 'comments "评论")
                    (cons 'related "相关"))))
    (etaf-node
     'flex
     (list :width 'stretch :height (list 'lh th) :align-items 'center
           :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 2))
           :background-color (etaf-bili-color :surface)
           :border-bottom (etaf-bili--border (etaf-bili-color :line)))
     (mapcar
      (lambda (pair)
        (let ((key (car pair))
              (lbl (cdr pair))
              (active (eq (car pair) tab)))
          (etaf-node
           'box
           (list :ref (intern (format "bili-watch-tab-%s" key))
                 :id (format "bili-watch-tab-%s" key)
                 :height '(lh 1) :padding '((lh 0) (ch 1))
                 :role 'button :tab-index 0
                 :color (etaf-bili-color (if active :accent :muted))
                 :font-weight (if active 'bold 'normal)
                 :background-color (when active (etaf-bili-color :accent-soft))
                 :pointer (unless active 'hand)
                 :hover-style (unless active
                                (list :color (etaf-bili-color :ink)
                                      :background-color (etaf-bili-color :hover)))
                 :on-press (lambda () (etaf-set-value tab-ref key)))
           (list (etaf-node 'text nil (list lbl))))))
      tabs))))

(defun etaf-bili--side-episode-row (label dur active on-press)
  "Build one selectable part or season row with LABEL, DUR, ACTIVE, ON-PRESS."
  (etaf-node
   'flex
   (list :width 'stretch :height '(lh 1) :align-items 'center
         :justify-content 'space-between :padding '((lh 0) (ch 1))
         :role 'button :tab-index 0
         :background-color (when active (etaf-bili-color :accent-soft))
         :pointer (unless active 'hand)
         :on-press on-press)
   (list
    (etaf-node 'box
               (list :height '(lh 1)
                     :color (etaf-bili-color (if active :accent :ink))
                     :font-weight (if active 'bold 'normal)
                     :hover-style (unless active
                                    (list :color (etaf-bili-color :accent))))
               (list (etaf-node 'text nil (list label))))
    (etaf-node 'text (list :color (etaf-bili-color (if active :accent :dim)))
               (list dur)))))

(defun etaf-bili--side-chapters-nodes (chapters width on-seek)
  "Build clickable chapter jump nodes for CHAPTERS within WIDTH."
  (when chapters
    (cons
     (etaf-node 'text (list :color (etaf-bili-color :ink) :font-weight 'bold)
                (list "看点章节（点击空降）"))
     (mapcar
      (lambda (ch)
        (let ((from (or (plist-get ch :from) 0))
              (ctitle (or (plist-get ch :title) "")))
          (etaf-node
           'box
           (list :width 'stretch :height '(lh 1) :role 'button :tab-index 0
                 :pointer 'hand
                 :hover-style (list :color (etaf-bili-color :accent))
                 :on-press (lambda () (funcall on-seek (float from))))
           (list (etaf-node 'text (list :color (etaf-bili-color :info))
                            (list (format "%s  %s"
                                          (etaf-bili--clock from)
                                          (etaf-bili--truncate ctitle (- width 12)))))))))
      chapters))))

(defun etaf-bili--side-tab-parts (session source width on-select-part on-seek on-toggle-auto-next)
  "Build the Parts/Season/Description/Chapters tab body for SESSION and SOURCE."
  (let* ((pages (plist-get source :pages))
         (season (plist-get source :season))
         (cur-cid (plist-get source :cid))
         (cur-bvid (plist-get source :bvid))
         (q-label (or (plist-get source :quality-label) ""))
         (c-label (or (plist-get source :codec-label) ""))
         (chapters (etaf-value (etaf-bili--session-watch-chapters-ref session)))
         (auto-next (etaf-value (etaf-bili--session-watch-auto-next-ref session)))
         (total-eps (max 1 (length (or (and (> (length pages) 1) pages) season pages))))
         (desc (or (plist-get source :description) "")))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (append
      (list
       (etaf-view
        (flex :width 'stretch :height '(lh 1) :align-items 'center
              :justify-content 'space-between
          (box :role 'button :tab-index 0 :pointer 'hand
               :color (etaf-bili-color (if auto-next :ok :muted))
               :hover-style (list :color (etaf-bili-color :ink))
               :on-press on-toggle-auto-next
            (text :font-weight 'bold
              (expr (if auto-next "● 连播开 (L)" "○ 连播关 (L)"))))
          (text :color (etaf-bili-color :dim)
            (expr (format "共 %d 集" total-eps))))))
      (when (> (length pages) 1)
        (mapcar
         (lambda (p)
           (let ((cid (plist-get p :cid)))
             (etaf-bili--side-episode-row
              (format "P%d  %s" (plist-get p :page)
                      (etaf-bili--truncate (plist-get p :part) (- width 16)))
              (etaf-bili--clock (plist-get p :duration))
              (equal cid cur-cid)
              (lambda () (funcall on-select-part cur-bvid cid)))))
         pages))
      (when (and (<= (length pages) 1) (> (length season) 1))
        (cons
         (etaf-node 'text (list :color (etaf-bili-color :dim) :font-weight 'bold)
                    (list "所属合集"))
         (mapcar
          (lambda (ep)
            (let ((ebvid (plist-get ep :bvid))
                  (ecid (plist-get ep :cid)))
              (etaf-bili--side-episode-row
               (etaf-bili--truncate (plist-get ep :title) (- width 12))
               (etaf-bili--clock (plist-get ep :duration))
               (equal ebvid cur-bvid)
               (lambda () (funcall on-select-part ebvid ecid)))))
          (seq-take season 30))))
      (list
       (etaf-node 'etaf-ui-divider nil nil)
       (etaf-node 'text (list :color (etaf-bili-color :ink) :font-weight 'bold)
                  (list "视频简介"))
       (etaf-node 'text (list :color (etaf-bili-color :dim))
                  (list (format "%s%s" (or cur-bvid "")
                                (if (string-empty-p q-label) ""
                                  (format "  ·  %s %s" q-label c-label)))))
       (etaf-node 'box (list :width 'stretch :color (etaf-bili-color :muted))
                  (list (etaf-node 'text nil
                                   (list (if (string-empty-p desc) "暂无简介" desc))))))
      (etaf-bili--side-chapters-nodes chapters width on-seek)))))

(defun etaf-bili--side-tab-subtitles (session width on-select-sub on-sub-filter on-seek)
  "Build the searchable Subtitles tab body for SESSION within WIDTH."
  (let* ((sub-tracks (etaf-value (etaf-bili--session-watch-subtitles-list-ref session)))
         (sub-idx (etaf-value (etaf-bili--session-watch-subtitle-index-ref session)))
         (sub-cues (etaf-value (etaf-bili--session-watch-subtitle-cues-ref session)))
         (sub-filter (string-trim
                      (or (etaf-value (etaf-bili--session-watch-subtitle-filter-ref session))
                          "")))
         (filtered
          (if (string-empty-p sub-filter)
              sub-cues
            (let ((needle (downcase sub-filter)))
              (seq-filter (lambda (c)
                            (string-match-p (regexp-quote needle)
                                            (downcase (nth 2 c))))
                          sub-cues)))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (append
      (list
       (etaf-node
        'flex (list :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1)))
        (cons
         (etaf-node 'etaf-bili--watch-chip
                    (list :label "关" :active (null sub-idx)
                          :on-press (lambda () (funcall on-select-sub nil)))
                    nil)
         (cl-loop for tr in sub-tracks for idx from 0 collect
                  (let ((i idx))
                    (etaf-node 'etaf-bili--watch-chip
                               (list :label (etaf-bili--truncate (plist-get tr :label) 8)
                                     :active (equal sub-idx i)
                                     :on-press (lambda () (funcall on-select-sub i)))
                               nil)))))
       (etaf-node 'etaf-ui-search-field
                  (list :ref 'bili-sub-search
                        :bind (etaf-bili--session-watch-subtitle-filter-ref session)
                        :placeholder "筛选字幕关键词（点击空降）"
                        :on-submit on-sub-filter)
                  nil))
      (if filtered
          (mapcar
           (lambda (cue)
             (let ((sec (nth 0 cue))
                   (txt (nth 2 cue)))
               (etaf-node
                'box
                (list :width 'stretch :padding '((lh 0) (ch 1))
                      :role 'button :tab-index 0 :pointer 'hand
                      :hover-style (list :background-color (etaf-bili-color :hover))
                      :on-press (lambda () (funcall on-seek sec)))
                (list (etaf-node 'text (list :color (etaf-bili-color :ink))
                                 (list (format "%s  %s"
                                               (etaf-bili--clock sec)
                                               (etaf-bili--truncate txt (- width 13)))))))))
           (seq-take filtered 80))
        (list (etaf-node 'text (list :color (etaf-bili-color :dim))
                         (list (if sub-tracks
                                   "无匹配字幕条目"
                                 "当前视频暂无 CC / AI 字幕（登录账号可解锁更多 AI 字幕）")))))))))

(defun etaf-bili--side-dm-row (label items)
  "Build one danmaku settings row with LABEL and control ITEMS."
  (etaf-node
   'flex (list :width 'stretch :height '(lh 1)
               :align-items 'center :gap '((lh 0) (ch 1)))
   (cons (etaf-node 'box (list :width '(ch 4) :flex-shrink 0
                               :color (etaf-bili-color :muted))
                    (list (etaf-node 'text nil (list label))))
         items)))

(defun etaf-bili--side-dm-pill (lbl active key val on-dm-setting)
  "Build one danmaku enum choice chip for KEY and VAL."
  (let ((tag (format "bili-dm-%s-%s" (substring (symbol-name key) 1) val)))
    (etaf-node 'etaf-bili--watch-chip
               (list :ref (intern tag) :id tag :label lbl
                     :active active :soft (not active)
                     :on-press (lambda ()
                                 (when on-dm-setting
                                   (funcall on-dm-setting key val))))
               nil)))

(defun etaf-bili--side-dm-toggle (lbl active key on-dm-setting)
  "Build one danmaku boolean toggle chip for KEY."
  (etaf-node 'etaf-bili--watch-chip
             (list :label (concat (if active "✓ " "× ") lbl)
                   :active active :soft (not active)
                   :on-press (lambda ()
                               (when on-dm-setting
                                 (funcall on-dm-setting key (not active)))))
             nil))

(defun etaf-bili--side-dm-settings-card (session on-toggle-danmaku on-dm-setting)
  "Build the danmaku overlay settings card for SESSION."
  (let ((dm-on (etaf-value (etaf-bili--session-watch-danmaku-enabled-ref session)))
        (dm-area (etaf-value (etaf-bili--session-watch-dm-area-ref session)))
        (dm-op (etaf-value (etaf-bili--session-watch-dm-opacity-ref session)))
        (dm-sz (etaf-value (etaf-bili--session-watch-dm-size-ref session)))
        (dm-den (etaf-value (etaf-bili--session-watch-dm-density-ref session)))
        (dm-scr (etaf-value (etaf-bili--session-watch-dm-scroll-ref session)))
        (dm-top (etaf-value (etaf-bili--session-watch-dm-top-ref session)))
        (dm-bot (etaf-value (etaf-bili--session-watch-dm-bottom-ref session))))
    (etaf-node
     'column
     (list :width 'stretch :padding '((lh 1) (ch 1)) :item-gap '(lh 1)
           :background-color (etaf-bili-color :panel2)
           :border (etaf-bili--border (etaf-bili-color :line)))
     (list
      (etaf-node
       'flex (list :width 'stretch :height '(lh 1)
                   :align-items 'center :justify-content 'space-between)
       (list
        (etaf-node 'text (list :color (etaf-bili-color :ink) :font-weight 'bold)
                   (list "弹幕显示设置"))
        (etaf-node 'etaf-bili--watch-chip
                   (list :label (if dm-on "● 开启" "○ 关闭")
                         :active dm-on :soft (not dm-on)
                         :help "开关原生画面弹幕 (d)，画面零抖动"
                         :on-press on-toggle-danmaku)
                   nil)))
      (etaf-bili--side-dm-row
       "区域"
       (list (etaf-bili--side-dm-pill "1/4" (eq dm-area 'quarter) :area 'quarter on-dm-setting)
             (etaf-bili--side-dm-pill "半屏" (eq dm-area 'half) :area 'half on-dm-setting)
             (etaf-bili--side-dm-pill "全屏" (eq dm-area 'full) :area 'full on-dm-setting)))
      (etaf-bili--side-dm-row
       "透明"
       (list (etaf-bili--side-dm-pill "100%" (eql dm-op 100) :opacity 100 on-dm-setting)
             (etaf-bili--side-dm-pill "80%" (eql dm-op 80) :opacity 80 on-dm-setting)
             (etaf-bili--side-dm-pill "60%" (eql dm-op 60) :opacity 60 on-dm-setting)
             (etaf-bili--side-dm-pill "40%" (eql dm-op 40) :opacity 40 on-dm-setting)))
      (etaf-bili--side-dm-row
       "字号"
       (list (etaf-bili--side-dm-pill "小" (eq dm-sz 'small) :font-size 'small on-dm-setting)
             (etaf-bili--side-dm-pill "中" (eq dm-sz 'medium) :font-size 'medium on-dm-setting)
             (etaf-bili--side-dm-pill "大" (eq dm-sz 'large) :font-size 'large on-dm-setting)))
      (etaf-bili--side-dm-row
       "密度"
       (list (etaf-bili--side-dm-pill "精简" (eq dm-den 'low) :density 'low on-dm-setting)
             (etaf-bili--side-dm-pill "适中" (eq dm-den 'medium) :density 'medium on-dm-setting)
             (etaf-bili--side-dm-pill "海量" (eq dm-den 'high) :density 'high on-dm-setting)))
      (etaf-bili--side-dm-row
       "类型"
       (list (etaf-bili--side-dm-toggle "滚动" dm-scr :show-scroll on-dm-setting)
             (etaf-bili--side-dm-toggle "顶部" dm-top :show-top on-dm-setting)
             (etaf-bili--side-dm-toggle "底部" dm-bot :show-bottom on-dm-setting)))))))

(defun etaf-bili--side-dm-item-node (d width on-seek)
  "Build one clickable danmaku list row for entry D within WIDTH."
  (let* ((tm (plist-get d :time))
         (raw-col (plist-get d :color))
         (hex-col (cond
                   ((and (stringp raw-col) (string-prefix-p "#" raw-col)) raw-col)
                   ((integerp raw-col) (format "#%06X" (logand raw-col #xffffff)))
                   (t nil)))
         (col (if (or (null hex-col) (string-equal-ignore-case hex-col "#FFFFFF"))
                  (etaf-bili-color :dim)
                hex-col))
         (txt (plist-get d :text)))
    (etaf-node
     'flex
     (list :width 'stretch :height '(lh 1) :align-items 'center
           :gap '((lh 0) (ch 1)) :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda () (funcall on-seek tm)))
     (list
      (etaf-node 'text (list :color (etaf-bili-color :dim))
                 (list (etaf-bili--clock tm)))
      (etaf-node 'text (list :color col) (list "●"))
      (etaf-node 'box
                 (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                       :height '(lh 1) :overflow 'hidden :wrap-mode 'none
                       :color (etaf-bili-color :ink)
                       :hover-style (list :color (etaf-bili-color :accent)))
                 (list (etaf-node 'text nil
                                  (list (etaf-bili--truncate txt (- width 14))))))))))

(defun etaf-bili--side-tab-danmaku (session width on-toggle-danmaku on-dm-setting on-seek)
  "Build the Danmaku tab body for SESSION within WIDTH."
  (let* ((pos (or (etaf-bili--session-watch-position session) 0.0))
         (danmaku (etaf-value (etaf-bili--session-watch-danmaku-list-ref session)))
         (settings-card (etaf-bili--side-dm-settings-card
                         session on-toggle-danmaku on-dm-setting)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (cons
      settings-card
      (if danmaku
          (let ((nearby (or (seq-filter
                             (lambda (d) (>= (plist-get d :time) (max 0.0 (- pos 5.0))))
                             danmaku)
                            danmaku)))
            (list
             (etaf-node
              'column (list :width 'stretch :item-gap '(lh 0))
              (cons
               (etaf-node 'text (list :color (etaf-bili-color :dim))
                          (list (format "共 %d 条弹幕（点击空降）" (length danmaku))))
               (mapcar (lambda (d) (etaf-bili--side-dm-item-node d width on-seek))
                       (seq-take nearby 60))))))
        (list (etaf-node 'text (list :color (etaf-bili-color :dim))
                         (list "暂无弹幕数据"))))))))

(defun etaf-bili--side-comment-stamp-node (pair on-seek)
  "Build one clickable timestamp jump chip from PAIR `(SEC . LABEL)'."
  (let ((sec (car pair))
        (tok (cdr pair)))
    (etaf-node
     'box
     (list :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
           :color (etaf-bili-color :info)
           :hover-style (list :color (etaf-bili-color :accent))
           :on-press (lambda () (funcall on-seek (float sec))))
     (list (etaf-node 'text nil (list (format "↗ %s" tok)))))))

(defun etaf-bili--side-comment-node (comment on-seek)
  "Build one comment card node for COMMENT with clickable timestamp jumps."
  (let* ((author (plist-get comment :author))
         (likes (plist-get comment :likes))
         (msg (plist-get comment :message))
         (top (plist-get comment :top))
         (stamps (etaf-bili-extract-timestamps msg))
         (header (etaf-node 'text
                            (list :color (etaf-bili-color (if top :accent :muted))
                                  :font-weight 'bold)
                            (list (format "%s%s  ·  ♥ %s"
                                          (if top "[置顶] " "")
                                          author
                                          (etaf-bili--count likes)))))
         (body (etaf-node 'box (list :width 'stretch :color (etaf-bili-color :ink))
                          (list (etaf-node 'text nil
                                           (list (etaf-bili--truncate msg 140))))))
         (stamp-row
          (when stamps
            (list
             (etaf-node
              'flex (list :width 'stretch :gap '((lh 0) (ch 1)))
              (mapcar (lambda (pair) (etaf-bili--side-comment-stamp-node pair on-seek))
                      (seq-take stamps 4)))))))
    (etaf-node
     'column
     (append (list :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
                   :background-color (etaf-bili-color :panel2))
             (when top
               (list :border-left (etaf-bili--border (etaf-bili-color :accent)))))
     (append (list header body) stamp-row))))

(defun etaf-bili--side-tab-comments (session on-seek)
  "Build the Comments tab body with clickable timestamp jumps for SESSION."
  (let ((comments (etaf-value (etaf-bili--session-watch-comments-ref session))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (if comments
         (mapcar (lambda (c) (etaf-bili--side-comment-node c on-seek))
                 (seq-take comments 20))
       (list (etaf-node 'text (list :color (etaf-bili-color :dim))
                        (list "正在加载热评或暂无评论…")))))))

(defun etaf-bili--side-tab-related (session width on-play-related)
  "Build the Related videos tab body for SESSION within WIDTH."
  (let ((related (etaf-value (etaf-bili--session-watch-related-ref session))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (if related
         (mapcar
          (lambda (row)
            (let ((bvid (plist-get row :bvid))
                  (rtitle (etaf-bili--truncate (plist-get row :title) (- width 8)))
                  (rmeta (format "%s · %s 播放 · %s"
                                 (etaf-bili--truncate (plist-get row :author) 10)
                                 (etaf-bili--count (plist-get row :views))
                                 (etaf-bili--clock (plist-get row :duration)))))
              (etaf-node
               'column
               (list :width 'stretch :padding '((lh 0) (ch 1)) :item-gap '(lh 0)
                     :role 'button :tab-index 0 :pointer 'hand
                     :background-color (etaf-bili-color :panel2)
                     :on-press (lambda () (funcall on-play-related bvid)))
               (list
                (etaf-node 'box
                           (list :width 'stretch :color (etaf-bili-color :ink)
                                 :hover-style (list :color (etaf-bili-color :accent)))
                           (list (etaf-node 'text nil (list rtitle))))
                (etaf-node 'text (list :color (etaf-bili-color :dim)) (list rmeta))))))
          (seq-take related 20))
       (list (etaf-node 'text (list :color (etaf-bili-color :dim))
                        (list "正在加载相关推荐…")))))))

(etaf-define-component etaf-bili--watch-side-content
    (&key session source tab-ref height width tab-height on-select-part on-seek
          on-select-sub on-sub-filter on-play-related on-toggle-auto-next
          on-toggle-danmaku on-dm-setting)
  "Editorial side panel for Parts, Subtitles, Danmaku, Comments and Related."
  :render
  (let* ((tab (etaf-value tab-ref))
         (th (or tab-height 3))
         (list-h (max 6 (- height th)))
         (pages (plist-get source :pages))
         (body (pcase tab
                 ('parts
                  (etaf-bili--side-tab-parts
                   session source width on-select-part on-seek on-toggle-auto-next))
                 ('subtitles
                  (etaf-bili--side-tab-subtitles
                   session width on-select-sub on-sub-filter on-seek))
                 ('danmaku
                  (etaf-bili--side-tab-danmaku
                   session width on-toggle-danmaku on-dm-setting on-seek))
                 ('comments
                  (etaf-bili--side-tab-comments session on-seek))
                 ('related
                  (etaf-bili--side-tab-related session width on-play-related)))))
    (etaf-node
     'column
     (list :width (list 'ch width) :height (list 'lh height)
           :background-color (etaf-bili-color :surface) :overflow 'hidden)
     (list
      (etaf-bili--side-tab-bar pages tab tab-ref th)
      (etaf-node
       'box
       (list :ref 'bili-watch-side-scroll :width 'stretch :height (list 'lh list-h)
             :overflow 'scroll :padding '((lh 1) (ch 2)))
       (list body))))))

;;; Quality Stream Picker

(defun etaf-bili--quality-row-node (session st row-idx cur-qid cursor-idx on-select)
  "Build one quality option row for stream ST at ROW-IDX."
  (let* ((qid (plist-get st :id))
         (active (equal qid cur-qid))
         (focused (= row-idx cursor-idx))
         (sw (plist-get st :width))
         (sh (plist-get st :height))
         (sfps (plist-get st :fps))
         (spec (string-join
                (delq nil
                      (list (when active "当前")
                            (when (and (numberp sw) (numberp sh) (> sw 0))
                              (format "%dx%d" sw sh))
                            (when (and (numberp sfps) (>= sfps 45))
                              (format "%dfps" (round sfps)))
                            (plist-get st :codec-label)))
                " · ")))
    (etaf-node
     'flex
     (list :ref (intern (format "bili-quality-row-%d" row-idx))
           :id (format "bili-quality-row-%d" row-idx)
           :width 'stretch :height '(lh 1) :align-items 'center
           :justify-content 'space-between :padding '((lh 0) (ch 2))
           :role 'button :tab-index 0
           :background-color (cond (active (etaf-bili-color :accent-soft))
                                   (focused (etaf-bili-color :hover))
                                   (t nil))
           :pointer (unless active 'hand)
           :hover-style (unless (or active focused)
                          (list :background-color (etaf-bili-color :hover)))
           :on-press (lambda ()
                       (etaf-set-value
                        (etaf-bili--session-watch-quality-cursor-ref session)
                        row-idx)
                       (funcall on-select st)))
     (list
      (etaf-node 'text
                 (list :color (etaf-bili-color (if active :accent :ink))
                       :font-weight (if (or active focused) 'bold 'normal))
                 (list (plist-get st :label)))
      (etaf-node 'text
                 (list :color (etaf-bili-color
                               (cond (active :accent)
                                     (focused :muted)
                                     (t :dim))))
                 (list spec))))))

(etaf-define-component etaf-bili--quality-list
    (&key session source on-select-quality)
  "Column-aligned quality stream picker with automatic keyboard focus on mount."
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (let* ((rt (etaf-current-runtime))
              (streams (plist-get source :streams))
              (cur (or (etaf-value
                        (etaf-bili--session-watch-quality-cursor-ref session))
                       0)))
         (when (and rt streams (< cur (length streams)))
           (let* ((row-ref (intern (format "bili-quality-row-%d" cur)))
                  (apply-focus
                   (lambda (r ref check-cur)
                     (when (equal (etaf-value
                                   (etaf-bili--session-watch-quality-cursor-ref session))
                                  check-cur)
                       (etaf-bili--watch-focus-ref r ref)))))
             (etaf-bili--watch-focus-ref rt row-ref)
             ;; Re-assert focus after both next-tick and child-frame portal
             ;; modal reveal so initial focus lands on the active quality row.
             (run-at-time 0 nil apply-focus rt row-ref cur)
             (run-at-time 0.06 nil apply-focus rt row-ref cur))))))
    nil)
  :render
  (let* ((streams (plist-get source :streams))
         (cur-qid (plist-get source :quality-id))
         (albl (plist-get source :audio-label))
         (cursor-idx (or (etaf-value
                          (etaf-bili--session-watch-quality-cursor-ref session))
                         0)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (cons
      (etaf-node 'text (list :color (etaf-bili-color :dim))
                 (list (if albl
                           (format "音频轨道：%s（原声同源） · ↑↓ 选择 · RET 切换" albl)
                         "↑↓ 选择清晰度 · RET 确认切换 · 自动保持当前进度")))
      (if streams
          (cl-loop for st in streams
                   for idx from 0
                   collect (etaf-bili--quality-row-node
                            session st idx cur-qid cursor-idx on-select-quality))
        (list (etaf-node 'text (list :color (etaf-bili-color :muted))
                         (list "当前视频无可选多画质轨道"))))))))

(provide 'etaf-bili-watch-side)
;;; etaf-bili-watch-side.el ends here
