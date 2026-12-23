;;; etaf-youtube-watch-side.el --- Watch controls, cinema HUD, and 5-tab workbench -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared Watch View primitives (`etaf-youtube--watch-chip',
;; `etaf-youtube--cinema-topbar', `etaf-youtube--cinema-deck') and the 5-tab
;; editorial workbench (`简介', `字幕', `评论', `推荐', `队列').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-state)
(require 'etaf-youtube-player)
(require 'etaf-youtube-model)

(defun etaf-youtube--watch-border (color)
  "Return a 1px solid border spec in COLOR."
  (list '(px 1) 'solid color))

(defun etaf-youtube--watch-truncate (text max-cols)
  "Truncate TEXT to at most MAX-COLS display columns with an ellipsis."
  (let ((str (or text "")))
    (if (<= (string-width str) max-cols)
        str
      (let ((limit (max 1 (1- max-cols)))
            (acc "")
            (w 0)
            (i 0)
            (len (length str)))
        (while (and (< i len)
                    (<= (+ w (char-width (aref str i))) limit))
          (setq w (+ w (char-width (aref str i)))
                acc (concat acc (substring str i (1+ i)))
                i (1+ i)))
        (concat acc "…")))))

(defun etaf-youtube--watch-canvas-fit (media stage-cols stage-rows cw lh)
  "Compute `(COLUMNS . ROWS)' fitting MEDIA's native aspect in STAGE."
  (etaf-media-watch-fit-canvas media stage-cols stage-rows cw lh))

(defun etaf-youtube--watch-palette (mode)
  "Return semantic color plist for `etaf-media-watch-*' HUD Components."
  (list :panel (etaf-youtube-color :panel2 mode)
        :chip (etaf-youtube-color :panel3 mode)
        :line (etaf-youtube-color :line mode)
        :hover (etaf-youtube-color :hover mode)
        :ink (etaf-youtube-color :ink mode)
        :muted (etaf-youtube-color :muted mode)
        :accent (etaf-youtube-color :accent mode)
        :accent-soft (etaf-youtube-color :accent-soft mode)
        :accent-text (etaf-youtube-color :accent mode)))

(defun etaf-youtube--confirm-action (prompt callback)
  "Ask user PROMPT via `y-or-n-p' (skipped in batch), then run CALLBACK."
  (when (or noninteractive (y-or-n-p prompt))
    (funcall callback)))

;;; ---------------------------------------------------------------------------
;;; Shared Watch Chip, Cinema Top Bar & 4-Tier Transport Deck
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-youtube--watch-chip
    (&key label icon active accent-color soft width help on-press ref mode)
  "De-boxed Watch control with zero-jitter invariant geometry and strict hover."
  :render
  (let* ((m (or mode etaf-youtube-theme))
         (fg (cond (active (etaf-youtube-color :accent m))
                   (accent-color accent-color)
                   (t (etaf-youtube-color :muted m))))
         (bg (cond (active (etaf-youtube-color :accent-soft m))
                   (soft (etaf-youtube-color :panel3 m))
                   (t nil))))
    (etaf-view
     (box :ref ref :width width :height '(lh 1) :padding '((lh 0) (ch 1))
          :text-align (when width 'center) :flex-shrink 0
          :role 'button :tab-index 0 :help-echo help
          :background-color bg :color fg
          :pointer (unless active 'hand)
          :hover-style (unless active
                         (list :color (etaf-youtube-color :ink m)
                               :background-color (etaf-youtube-color :hover m)))
          :on-press on-press
       (etaf-ui-icon :if icon :name icon :set 'svg :size 0.85 :min-width 2 :color fg)
       (text :if (not icon) (expr label))))))

(etaf-define-component etaf-youtube--cinema-topbar
    (&key model cols mode fs-mode on-drawer on-toggle-frame on-toggle-pip on-exit)
  "Ultra-slim 1-row Pure Fullscreen top bar backed by `etaf-media-watch-topbar'."
  :render
  (let* ((video (etaf-value (plist-get model :video)))
         (media (etaf-value (plist-get model :media)))
         (title (or (plist-get video :title) (plist-get media :title) "正在加载视频…"))
         (queue (etaf-value (plist-get model :queue)))
         (qidx (etaf-value (plist-get model :queue-index)))
         (qbadge (when (and (> (length queue) 1) (integerp qidx))
                   (format "%d / %d" (1+ qidx) (length queue))))
         (author (or (plist-get video :author) ""))
         (q-label (or (plist-get media :quality_label)
                      (when-let* ((h (plist-get media :height))) (format "%dp" h))))
         (meta (when (or (not (string-empty-p author)) q-label)
                 (string-join (delq nil (list (unless (string-empty-p author) author)
                                              q-label))
                              " · "))))
    (etaf-node
     'etaf-media-watch-topbar
     (list :title title :badge qbadge :meta meta :cols cols
           :fs-mode fs-mode :palette (etaf-youtube--watch-palette mode)
           :frame-key "F" :pip-key "v" :ref-prefix "yt-cinema"
           :on-drawer on-drawer :on-toggle-frame on-toggle-frame
           :on-toggle-pip on-toggle-pip :on-exit on-exit)
     nil)))

(etaf-define-component etaf-youtube--cinema-deck
    (&key watch px-w cols rows cw gap-mid mode playing loading-p muted vol spd cc-on
          quality-label progress-ref progress-fill-ref progress-id
          time-ref time-text on-seek on-toggle on-prev on-next
          on-toggle-mute on-vol-delta on-cycle-speed on-open-quality on-toggle-cc)
  "Shared 4-tier transport deck backed by `etaf-media-watch-hud'."
  :render
  (etaf-node
   'etaf-media-watch-hud
   (list :watch watch :px-w px-w :cols cols :rows rows :cw cw :gap-mid gap-mid
         :palette (etaf-youtube--watch-palette mode) :ref-prefix "yt-cinema"
         :playing playing :buffering loading-p :audio-on (not muted)
         :volume vol :volume-step 5 :speed spd :cc-on cc-on
         :progress-ref progress-ref :progress-fill-ref progress-fill-ref
         :progress-id progress-id :time-ref time-ref :time-text time-text
         :on-seek on-seek :on-toggle on-toggle
         :on-prev on-prev :on-next on-next
         :on-toggle-audio on-toggle-mute :on-vol-delta on-vol-delta
         :on-cycle-speed on-cycle-speed :on-toggle-cc on-toggle-cc
         :extra-right
         (when (and (>= cols 88) quality-label on-open-quality)
           (list (etaf-node
                  'etaf-youtube--watch-chip
                  (list :ref 'yt-cinema-quality :mode mode :label quality-label
                        :accent-color (etaf-youtube-color :accent mode)
                        :help "切换画质与线路 (Q)" :on-press on-open-quality)
                  nil))))
   nil))

;;; ---------------------------------------------------------------------------
;;; Comment Card & Reply Helpers
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--timestamp-chips (model stamps mode)
  "Build clickable timestamp jump row for STAMPS."
  (when stamps
    (etaf-node
     'flex (list :width 'stretch :gap '((lh 0) (ch 1)))
     (mapcar
      (lambda (pair)
        (let ((sec (car pair)) (tok (cdr pair)))
          (etaf-node
           'box (list :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                      :color (etaf-youtube-color :link mode)
                      :hover-style (list :color (etaf-youtube-color :accent mode))
                      :help-echo (format "跳转到 %s" tok)
                      :on-press (lambda () (etaf-youtube-seek model (float sec))))
           (list (etaf-node 'text nil (list (format "↗ %s" tok)))))))
      stamps))))

(defun etaf-youtube--comment-replies-node (loaded-replies width mode)
  "Build the indented list of LOADED-REPLIES within WIDTH."
  (etaf-node
   'column (list :width 'stretch :padding '((lh 0) (ch 2)) :item-gap '(lh 0)
                 :border-left (etaf-youtube--watch-border (etaf-youtube-color :line mode)))
   (mapcar
    (lambda (rep)
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (list
        (etaf-node 'text (list :color (etaf-youtube-color :ink mode) :font-weight 'bold)
                   (list (format "%s  ·  %s"
                                 (or (plist-get rep :author) "")
                                 (or (plist-get rep :published) ""))))
        (etaf-node 'text (list :color (etaf-youtube-color :muted mode))
                   (list (etaf-youtube--watch-truncate
                          (or (plist-get rep :text) "") (max 24 (- width 10))))))))
    loaded-replies)))

(defun etaf-youtube--comment-reply-controls (model cid entry has-cursor reply-count
                                                   loaded-replies collapsed mode)
  "Build the load-more / collapse action row for comment CID."
  (let* ((next-cursor (plist-get entry :next))
         (exhausted (plist-get entry :exhausted))
         (load-btn
          (when (or (and (null entry) has-cursor)
                    (and entry next-cursor (not exhausted)))
            (etaf-node
             'box (list :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                        :color (etaf-youtube-color :link mode)
                        :hover-style (list :color (etaf-youtube-color :accent mode))
                        :on-press (lambda () (etaf-youtube-load-replies model cid)))
             (list (etaf-node 'text nil
                              (list (cond
                                     (loaded-replies "加载更多回复")
                                     ((not (string-empty-p reply-count))
                                      (format "展开 %s 条回复" reply-count))
                                     (t "查看回复"))))))))
         (toggle-btn
          (when loaded-replies
            (etaf-node
             'box (list :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                        :color (etaf-youtube-color :dim mode)
                        :hover-style (list :color (etaf-youtube-color :ink mode))
                        :on-press (lambda ()
                                    (etaf-youtube--toggle-replies-collapsed model cid)))
             (list (etaf-node 'text nil
                              (list (if collapsed
                                        (format "显示已加载回复 (%d)" (length loaded-replies))
                                      "收起回复"))))))))
    (etaf-node 'flex (list :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2)))
               (delq nil (list load-btn toggle-btn)))))

(defun etaf-youtube--render-comment-card (model comment width mode replies-map collapsed-map)
  "Render one COMMENT card with clickable timestamps and reactive replies."
  (let* ((cid (plist-get comment :id))
         (author (or (plist-get comment :author) "匿名"))
         (pub (or (plist-get comment :published) ""))
         (likes (or (plist-get comment :likes) ""))
         (body (or (plist-get comment :text) ""))
         (reply-count (or (plist-get comment :reply_count) ""))
         (has-cursor (plist-get comment :replies))
         (entry (and (hash-table-p replies-map) (gethash cid replies-map)))
         (loaded-replies (plist-get entry :items))
         (collapsed (and (hash-table-p collapsed-map) (gethash cid collapsed-map)))
         (stamps (etaf-youtube--extract-timestamps body))
         (meta (string-join
                (delq nil (list (unless (string-empty-p pub) pub)
                                (unless (string-empty-p likes) (format "♥ %s" likes))))
                " · ")))
    (etaf-node
     'column
     (list :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
           :background-color (etaf-youtube-color :panel2 mode)
           :border (etaf-youtube--watch-border (etaf-youtube-color :line-soft mode)))
     (delq
      nil
      (list
       (etaf-node
        'flex (list :width 'stretch :height '(lh 1) :align-items 'center
                    :justify-content 'space-between :gap '((lh 0) (ch 1)))
        (list
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                               :overflow 'hidden :wrap-mode 'none
                               :color (etaf-youtube-color :ink mode) :font-weight 'bold)
                    (list (etaf-node 'text nil (list author))))
         (etaf-node 'text (list :color (etaf-youtube-color :dim mode)) (list meta))))
       (etaf-node 'box (list :width 'stretch :color (etaf-youtube-color :muted mode))
                  (list (etaf-node 'text nil (list (etaf-youtube--watch-truncate body 280)))))
       (when stamps (etaf-youtube--timestamp-chips model (seq-take stamps 4) mode))
       (when (and loaded-replies (not collapsed))
         (etaf-youtube--comment-replies-node loaded-replies width mode))
       (when (or has-cursor loaded-replies)
         (etaf-youtube--comment-reply-controls
          model cid entry has-cursor reply-count loaded-replies collapsed mode)))))))

;;; ---------------------------------------------------------------------------
;;; 5-Tab Workbench Builders
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--wb-tab-bar (model tab th mode queue)
  "Build the 5-tab bar aligned flush with the creator/engagement strip."
  (let ((tabs (list (cons 'info "简介")
                    (cons 'subtitles "字幕")
                    (cons 'comments "评论")
                    (cons 'related "推荐")
                    (cons 'queue (if (> (length queue) 0)
                                     (format "队列 %d" (length queue))
                                   "队列")))))
    (etaf-node
     'flex
     (list :width 'stretch :height (list 'lh th) :align-items 'center
           :gap '((lh 0) (ch 1)) :padding '((lh 0) (ch 1))
           :background-color (etaf-youtube-color :surface mode)
           :border-bottom (etaf-youtube--watch-border (etaf-youtube-color :line mode)))
     (mapcar
      (lambda (pair)
        (let ((key (car pair)) (lbl (cdr pair)) (active (eq (car pair) tab)))
          (etaf-node
           'box
           (list :height '(lh 1) :padding '((lh 0) (ch 1))
                 :role 'button :tab-index 0
                 :aria-label lbl :aria-selected active
                 :color (etaf-youtube-color (if active :accent :muted) mode)
                 :background-color (when active (etaf-youtube-color :accent-soft mode))
                 :pointer (unless active 'hand)
                 :hover-style (unless active
                                (list :color (etaf-youtube-color :ink mode)
                                      :background-color (etaf-youtube-color :hover mode)))
                 :on-press (lambda () (etaf-youtube--write model :watch-tab key)))
           (list (etaf-node 'text nil (list lbl))))))
      tabs))))

(defun etaf-youtube--wb-chapters-nodes (model chapters width mode)
  "Build clickable chapter jump nodes for CHAPTERS within WIDTH."
  (when chapters
    (cons
     (etaf-node 'text (list :color (etaf-youtube-color :ink mode) :font-weight 'bold)
                (list (format "章节导航（共 %d 章 · 点击空降）" (length chapters))))
     (mapcar
      (lambda (ch)
        (let ((start (or (plist-get ch :start) 0))
              (ctitle (or (plist-get ch :title) "")))
          (etaf-node
           'box
           (list :width 'stretch :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                 :hover-style (list :background-color (etaf-youtube-color :hover mode)
                                    :color (etaf-youtube-color :accent mode))
                 :on-press (lambda () (etaf-youtube-seek model (float start))))
           (list (etaf-node 'text (list :color (etaf-youtube-color :link mode))
                            (list (format "%s  %s"
                                          (etaf-youtube--clock start)
                                          (etaf-youtube--watch-truncate
                                           ctitle (max 14 (- width 13))))))))))
      chapters))))

(defun etaf-youtube--wb-tab-info (model video media width mode)
  "Build the Info & Chapters workbench tab for MODEL."
  (let* ((chapters (etaf-value (plist-get model :chapters)))
         (desc-exp (etaf-value (plist-get model :desc-expanded)))
         (desc (or (plist-get video :description) ""))
         (short-desc (if (and (not desc-exp) (> (length desc) 220))
                         (concat (substring desc 0 220) "…")
                       desc))
         (needs-toggle (> (length desc) 220))
         (q-label (or (plist-get media :quality_label)
                      (when-let* ((h (plist-get media :height))) (format "%dp" h))
                      "解析中…"))
         (vid (or (plist-get video :id) (plist-get media :id) ""))
         (desc-stamps (and (null chapters) (etaf-youtube--extract-timestamps desc))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (append
      (list
       (etaf-node 'text (list :color (etaf-youtube-color :ink mode) :font-weight 'bold)
                  (list "视频信息"))
       (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                  (list (string-join
                         (delq nil (list (plist-get video :views)
                                         (plist-get video :published)
                                         (plist-get video :subscribers)))
                         " · ")))
       (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                  (list (format "ID: %s · %s %s %s" vid q-label
                                (or (plist-get media :codec_label) "")
                                (or (plist-get media :protocol) ""))))
       (etaf-node 'box (list :width 'stretch :color (etaf-youtube-color :muted mode))
                  (list (etaf-node 'text nil
                                   (list (if (string-empty-p desc) "暂无简介" short-desc))))))
      (when needs-toggle
        (list
         (etaf-node
          'box (list :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                     :color (etaf-youtube-color :link mode)
                     :hover-style (list :color (etaf-youtube-color :accent mode))
                     :on-press (lambda ()
                                 (etaf-youtube--write model :desc-expanded (not desc-exp))))
          (list (etaf-node 'text nil (list (if desc-exp "收起简介" "展开全部简介")))))))
      (when desc-stamps
        (list (etaf-youtube--timestamp-chips model (seq-take desc-stamps 6) mode)))
      (etaf-youtube--wb-chapters-nodes model chapters width mode)
      (list
       (etaf-node 'etaf-ui-divider nil nil)
       (etaf-node
        'flex (list :width 'stretch :gap '((lh 0) (ch 1)))
        (list
         (etaf-node 'etaf-youtube--watch-chip
                    (list :mode mode :soft t :label "复制 Org 链接 (y)"
                          :on-press (lambda () (etaf-youtube--copy-org-link model)))
                    nil)
         (etaf-node 'etaf-youtube--watch-chip
                    (list :mode mode :soft t :label "浏览器 (O)"
                          :on-press (lambda () (etaf-youtube--open-in-browser model)))
                    nil))))))))

(defun etaf-youtube--wb-tab-subtitles (model width mode)
  "Build the Subtitles & Searchable Transcript workbench tab for MODEL."
  (let* ((tracks (etaf-youtube--available-subtitle-tracks model))
         (cap-on (etaf-value (plist-get model :captions-on)))
         (cap-lang (etaf-value (plist-get model :caption-language)))
         (captions (etaf-value (plist-get model :captions)))
         (cap-filter (string-trim (or (etaf-value (plist-get model :caption-filter)) "")))
         (cues (plist-get captions :cues))
         (filtered (if (string-empty-p cap-filter)
                       cues
                     (let ((needle (downcase cap-filter)))
                       (seq-filter (lambda (c)
                                     (string-match-p (regexp-quote needle)
                                                     (downcase (or (plist-get c :text) ""))))
                                   cues)))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (append
      (list
       (etaf-node
        'flex (list :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1)))
        (cons
         (etaf-node 'etaf-youtube--watch-chip
                    (list :mode mode :label "关" :active (not cap-on)
                          :on-press (lambda () (etaf-youtube--select-caption-track model nil)))
                    nil)
         (mapcar
          (lambda (tr)
            (let* ((lang (plist-get tr :language))
                   (active (and cap-on (equal cap-lang lang)))
                   (lbl (etaf-youtube--watch-truncate (or (plist-get tr :name) lang) 10)))
              (etaf-node 'etaf-youtube--watch-chip
                         (list :mode mode :label lbl :active active
                               :help (format "%s (%s)" (or (plist-get tr :name) lang)
                                             (or (plist-get tr :kind) ""))
                               :on-press (lambda () (etaf-youtube--select-caption-track model tr)))
                         nil)))
          (seq-take tracks 5))))
       (etaf-node 'etaf-ui-search-field
                  (list :ref 'yt-sub-search :bind (plist-get model :caption-filter)
                        :placeholder "筛选字幕文稿（点击空降）")
                  nil))
      (if filtered
          (mapcar
           (lambda (cue)
             (let ((sec (or (plist-get cue :start) 0))
                   (txt (or (plist-get cue :text) "")))
               (etaf-node
                'box
                (list :width 'stretch :padding '((lh 0) (ch 1))
                      :role 'button :tab-index 0 :pointer 'hand
                      :hover-style (list :background-color (etaf-youtube-color :hover mode))
                      :on-press (lambda () (etaf-youtube-seek model (float sec))))
                (list (etaf-node 'text (list :color (etaf-youtube-color :ink mode))
                                 (list (format "%s  %s"
                                               (etaf-youtube--clock sec)
                                               (etaf-youtube--watch-truncate
                                                txt (max 14 (- width 13))))))))))
           (seq-take filtered 90))
        (list (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                         (list (cond
                                ((and cap-on (null cues)) "正在加载字幕文稿…")
                                (tracks "点击上方语言开启字幕，即可全文检索并点击空降")
                                (t "当前视频暂无 CC / 自动字幕轨道"))))))))))

(defun etaf-youtube--wb-comment-composer (model can-comment req-channel mode)
  "Build the comment input composer or channel notice for MODEL."
  (cond
   (can-comment
    (list
     (etaf-node
      'flex (list :width 'stretch :gap '((lh 0) (ch 1)) :align-items 'center)
      (list
       (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
                  (list (etaf-node 'etaf-text-input
                                   (list :ref 'yt-comment-input
                                         :bind (plist-get model :comment-draft)
                                         :width 'stretch :hide-label t
                                         :placeholder "写一条公开评论…")
                                   nil)))
       (etaf-node
        'etaf-ui-button
        (list :label "发布" :variant 'primary
              :on-press
              (lambda ()
                (let ((draft (string-trim
                              (or (etaf-value (plist-get model :comment-draft)) ""))))
                  (if (string-empty-p draft)
                      (etaf-youtube--note model "请先输入评论内容" 'info)
                    (etaf-youtube--confirm-action
                     (format "确认公开提交评论：「%s」？"
                             (etaf-youtube--watch-truncate draft 40))
                     (lambda ()
                       (etaf-youtube-comment model draft t)
                       (etaf-youtube--write model :comment-draft "")))))))
        nil)))))
   (req-channel
    (list (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                     (list "当前账号尚未创建 YouTube 频道，暂不可评论"))))))

(defun etaf-youtube--wb-tab-comments (model width mode)
  "Build the Comments workbench tab for MODEL."
  (let* ((comments (etaf-value (plist-get model :comments)))
         (c-status (etaf-value (plist-get model :comments-status)))
         (c-more (etaf-value (plist-get model :comments-more)))
         (replies-map (etaf-value (plist-get model :replies)))
         (_rver (etaf-value (plist-get model :replies-version)))
         (collapsed-map (plist-get model :replies-collapsed))
         (items (plist-get comments :items))
         (sort-opts (plist-get comments :sort))
         (cur-sort (etaf-value (plist-get model :comments-sort)))
         (next-cur (plist-get comments :next)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (append
      (list
       (etaf-node
        'flex (list :width 'stretch :height '(lh 1) :align-items 'center
                    :justify-content 'space-between :gap '((lh 0) (ch 1)))
        (list
         (etaf-node 'text (list :color (etaf-youtube-color :ink mode) :font-weight 'bold)
                    (list (format "评论 %s" (or (plist-get comments :count) ""))))
         (etaf-node
          'flex (list :height '(lh 1) :gap '((lh 0) (ch 1)))
          (mapcar
           (lambda (s)
             (let* ((scur (plist-get s :cursor))
                    (sel (if cur-sort (equal cur-sort scur) (plist-get s :selected))))
               (etaf-node 'etaf-youtube--watch-chip
                          (list :mode mode :label (plist-get s :title) :active sel
                                :on-press (lambda () (etaf-youtube-sort-comments model scur)))
                          nil)))
           sort-opts)))))
      (etaf-youtube--wb-comment-composer
       model (plist-get comments :can_comment)
       (plist-get comments :requires_channel) mode)
      (cond
       ((eq (plist-get c-status :state) 'loading)
        (list (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                         (list "正在加载评论…"))))
       ((eq (plist-get c-status :state) 'error)
        (list (etaf-node 'text (list :color (etaf-youtube-color :danger mode))
                         (list (or (plist-get c-status :message) "评论加载失败")))))
       (items
        (mapcar (lambda (c)
                  (etaf-youtube--render-comment-card
                   model c width mode replies-map collapsed-map))
                items))
       (t
        (list (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                         (list "暂无评论或已关闭评论")))))
      (when next-cur
        (list
         (etaf-node
          'etaf-ui-button
          (list :label (if c-more "正在加载更多评论…" "加载更多评论")
                :variant 'secondary :disabled c-more
                :on-press (lambda () (etaf-youtube--load-more-comments model)))
          nil)))))))

(defun etaf-youtube--wb-tab-related (model video width mode on-close-drawer)
  "Build the Related videos workbench tab for MODEL."
  (let* ((auto-next (etaf-value (plist-get model :auto-next)))
         (r-more (etaf-value (plist-get model :related-more)))
         (rel (plist-get video :related))
         (rel-next (plist-get video :related_next)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (append
      (list
       (etaf-node
        'flex (list :width 'stretch :height '(lh 1) :align-items 'center
                    :justify-content 'space-between)
        (list
         (etaf-node
          'box (list :height '(lh 1) :role 'button :tab-index 0 :pointer 'hand
                     :color (etaf-youtube-color (if auto-next :ok :muted) mode)
                     :hover-style (list :color (etaf-youtube-color :ink mode))
                     :on-press (lambda () (etaf-youtube--toggle-auto-next model)))
          (list (etaf-node 'text (list :font-weight 'bold)
                           (list (if auto-next "● 自动连播开 (L)" "○ 自动连播关 (L)")))))
         (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                    (list (format "%d 条" (length rel)))))))
      (if rel
          (mapcar
           (lambda (row)
             (let* ((rid (plist-get row :id))
                    (rtitle (etaf-youtube--watch-truncate
                             (or (plist-get row :title) "") (max 16 (- width 8))))
                    (d (plist-get row :duration))
                    (dur-s (cond ((and (stringp d) (not (string-empty-p d))) d)
                                 ((and (numberp d) (> d 0)) (etaf-youtube--clock d))))
                    (rmeta (string-join
                            (delq nil (list (etaf-youtube--nonempty-string (plist-get row :author))
                                            (etaf-youtube--nonempty-string (plist-get row :views))
                                            dur-s))
                            " · ")))
               (etaf-node
                'column
                (list :width 'stretch :padding '((lh 0) (ch 1)) :item-gap '(lh 0)
                      :role 'button :tab-index 0 :pointer 'hand
                      :background-color (etaf-youtube-color :panel2 mode)
                      :on-press (lambda ()
                                  (when on-close-drawer (funcall on-close-drawer))
                                  (etaf-youtube-open-video model rid)))
                (list
                 (etaf-node 'box (list :width 'stretch :color (etaf-youtube-color :ink mode)
                                       :hover-style (list :color (etaf-youtube-color :accent mode)))
                            (list (etaf-node 'text nil (list rtitle))))
                 (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                            (list (etaf-youtube--watch-truncate rmeta (max 14 (- width 8)))))))))
           rel)
        (list (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                         (list "正在加载相关推荐…"))))
      (when rel-next
        (list
         (etaf-node
          'etaf-ui-button
          (list :label (if r-more "正在加载更多推荐…" "加载更多推荐")
                :variant 'secondary :disabled r-more
                :on-press (lambda () (etaf-youtube--load-more-related model)))
          nil)))))))

(defun etaf-youtube--wb-tab-queue (model queue qidx width mode on-close-drawer)
  "Build the Playback Queue workbench tab for MODEL."
  (etaf-node
   'column (list :width 'stretch :item-gap '(lh 1))
   (cons
    (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
               (list (format "当前播放队列 · 共 %d 条（N 下一条 / P 上一条）" (length queue))))
    (if queue
        (cl-loop
         for item in queue for i from 0 collect
         (let* ((idx i)
                (active (eql idx qidx))
                (iid (plist-get item :id))
                (ititle (etaf-youtube--watch-truncate
                         (or (plist-get item :title) "") (max 16 (- width 12))))
                (iauthor (or (plist-get item :author) "")))
           (etaf-node
            'column
            (list :width 'stretch :padding '((lh 0) (ch 1)) :item-gap '(lh 0)
                  :role 'button :tab-index 0
                  :background-color (when active (etaf-youtube-color :accent-soft mode))
                  :border-left (etaf-youtube--watch-border
                                (etaf-youtube-color (if active :accent :surface) mode))
                  :pointer (unless active 'hand)
                  :on-press (lambda ()
                              (unless active
                                (etaf-youtube--write model :queue-index idx)
                                (when on-close-drawer (funcall on-close-drawer))
                                (etaf-youtube-open-video model iid))))
            (list
             (etaf-node
              'flex (list :width 'stretch :height '(lh 1) :align-items 'center)
              (list
               (etaf-node 'box (list :width '(ch 2) :flex-shrink 0
                                     :color (etaf-youtube-color (if active :accent :dim) mode))
                          (list (etaf-node 'text nil (list (if active "▸" "")))))
               (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                     :overflow 'hidden :wrap-mode 'none
                                     :color (etaf-youtube-color (if active :accent :ink) mode)
                                     :hover-style (unless active
                                                    (list :color (etaf-youtube-color :accent mode))))
                          (list (etaf-node 'text nil (list (format "%d. %s" (1+ idx) ititle)))))))
             (etaf-node 'box (list :padding '((lh 0) (ch 2))
                                   :color (etaf-youtube-color :dim mode))
                        (list (etaf-node 'text nil (list iauthor))))))))
      (list (etaf-node 'text (list :color (etaf-youtube-color :dim mode))
                       (list "从列表或播放列表打开视频时会自动生成播放队列")))))))

(etaf-define-component etaf-youtube--watch-workbench
    (&key model width height tab-height mode on-close-drawer)
  "5-Tab editorial workbench: 简介, 字幕, 评论, 推荐, 队列."
  :render
  (let* ((tab (etaf-value (plist-get model :watch-tab)))
         (th (or tab-height 3))
         (body-h (max 6 (- height th)))
         (video (etaf-value (plist-get model :video)))
         (media (etaf-value (plist-get model :media)))
         (queue (etaf-value (plist-get model :queue)))
         (qidx (etaf-value (plist-get model :queue-index)))
         (body (pcase tab
                 ('info (etaf-youtube--wb-tab-info model video media width mode))
                 ('subtitles (etaf-youtube--wb-tab-subtitles model width mode))
                 ('comments (etaf-youtube--wb-tab-comments model width mode))
                 ('related (etaf-youtube--wb-tab-related model video width mode on-close-drawer))
                 ('queue (etaf-youtube--wb-tab-queue model queue qidx width mode on-close-drawer)))))
    (etaf-node
     'column
     (list :width 'stretch :height (list 'lh height)
           :background-color (etaf-youtube-color :surface mode)
           :overflow 'hidden
           :region (list :id etaf-youtube-region-comments :label "评论与工作台"
                         :key ?r :direct t))
     (list
      (etaf-youtube--wb-tab-bar model tab th mode queue)
      (etaf-node
       'box
       (list :ref 'yt-watch-side-scroll :width 'stretch :height (list 'lh body-h)
             :overflow 'scroll :padding '((lh 1) (ch 2)))
       (list body))))))

(provide 'etaf-youtube-watch-side)
;;; etaf-youtube-watch-side.el ends here
