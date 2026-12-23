;;; etaf-ncm-views-player.el --- Lyrics, queue, aside and player-bar views -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Lyrics panel, queue panel, side rail and bottom player bar components for
;; `etaf-ncm'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-model)
(require 'etaf-ncm-views)

;;; ---------------------------------------------------------------------------
;;; Lyrics, queue and player
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-ncm--view-tabs (&key kind on-switch)
  "Render the lyrics/queue switch with KIND active.
The active tab is a tinted pill, not an underline: the two tabs keep their
width, so switching cannot shift the row, and the state reads from the
typography and the surface together.  Each aside variant draws its own
static tab row."
  :view
  (flex :width 'stretch :height '(lh 2) :gap '((lh 0) (ch 1))
        :align-items 'center :focus-group 'horizontal
        :border-bottom (etaf-ncm--view-border 'bottom (etaf-ncm-color :line))
    (box :height '(lh 1) :padding '((lh 0) (ch 2)) :role 'tab :tab-index 0
         :aria-selected (eq kind 'lyrics)
         :hover-style (unless (eq kind 'lyrics) (etaf-ncm--hover-surface))
         :help-echo "看歌词"
         :font-weight (if (eq kind 'lyrics) 'bold 'normal)
         :background-color (if (eq kind 'lyrics) (etaf-ncm-color :accent-soft)
                             (etaf-ncm-color :panel))
         :color (if (eq kind 'lyrics) (etaf-ncm-color :accent)
                  (etaf-ncm-color :muted))
         :on-press (lambda () (funcall on-switch 'lyrics))
      (text "歌词"))
    (box :height '(lh 1) :padding '((lh 0) (ch 2)) :role 'tab :tab-index 0
         :aria-selected (eq kind 'queue)
         :hover-style (unless (eq kind 'queue) (etaf-ncm--hover-surface))
         :help-echo "看播放队列"
         :font-weight (if (eq kind 'queue) 'bold 'normal)
         :background-color (if (eq kind 'queue) (etaf-ncm-color :accent-soft)
                             (etaf-ncm-color :panel))
         :color (if (eq kind 'queue) (etaf-ncm-color :accent)
                  (etaf-ncm-color :muted))
         :on-press (lambda () (funcall on-switch 'queue))
      (text "播放队列"))))

(defun etaf-ncm--shade (color factor)
  "Return COLOR, a hex string, multiplied by FACTOR.
Used to build the text side's surface out of the cover's own colour: the page
then reads as one picture instead of a black slab beside the artwork."
  (if (and (stringp color)
           (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color)
           (numberp factor))
      (let ((v (string-to-number (substring color 1) 16)))
        (format "#%02x%02x%02x"
                (round (* factor (ash (logand v #xff0000) -16)))
                (round (* factor (ash (logand v #x00ff00) -8)))
                (round (* factor (logand v #x0000ff)))))
    color))

(defun etaf-ncm--now-surface (accent panel-color)
  "Return the playing page's text surface.
On a dark host the surface is the cover's own colour, dimmed, so the page reads
as one picture.  On a light host that same slab is a black block beside a white
window: the surface there is the light palette's panel, which the glyphs already
have ink for."
  (if (eq (etaf-ncm--effective-mode) 'light)
      (etaf-ncm-color :panel)
    (etaf-ncm--shade (or accent panel-color) 0.34)))

(defun etaf-ncm--center-text (text columns)
  "Return TEXT padded to sit centred in COLUMNS cells.
`text-align' is not honoured inside a nested component, so the lyric centres
itself: the padding is part of the string and every glyph stays where it is
put."
  (if (or (not (stringp text)) (not (numberp columns)) (<= columns 0))
      (or text "")
    (let* ((width (string-width text))
           (pad (max 0 (- columns width)))
           (left (/ pad 2)))
      (concat (make-string left ?\s)
              text
              (make-string (- pad left) ?\s)))))

(etaf-define-component etaf-ncm--view-lyric-cell
    (&key projection index (align 'center) (columns 0))
  "Keep one physical lyric row while its text and current-line paint change.
ALIGN centres the line in a small-size card and keeps it left in the panel."
  :bindings ((cell (etaf-computed
                   (lambda () (nth index (plist-get (etaf-value projection) :cells))) :test #'equal)))
  :view
  ;; A stretched row inside an absolutely positioned column resolved against
  ;; the page instead of the column, so every lyric line painted a dark bar
  ;; across the artwork.  Rows take the column's own width instead.
  (box :height '(lh 1) :width (if (> (or columns 0) 0)
                                  (list 'ch columns)
                                'stretch)
       :overflow 'hidden :text-align align
       :color (let ((row (etaf-value cell)))
                (etaf-ncm-color (cond ((plist-get row :current) :accent)
                                      ((plist-get row :translation) :dim) (t :muted))))
       :font-weight (if (plist-get (etaf-value cell) :current) 'bold 'normal)
    ;; A translation is told apart by its colour, not by a smaller face: Ebox
    ;; does not scale text, so a `:height' face on the line drew a stray rule
    ;; through it that read as an underline.
    (text (expr (let* ((row (etaf-value cell))
                       (text (or (plist-get row :text) "")))
                  (if (eq align 'center)
                      (etaf-ncm--center-text text columns)
                    text))))))

(etaf-define-component etaf-ncm--view-lyrics
    (&key title artist album cover projection rows)
  "Render retained metadata and a viewport-sized lyric row pool."
  :render
  (let* ((offsets (and (> rows 0) (number-sequence 0 (1- rows))))
         (tier (plist-get (etaf-display-capabilities) :tier))
         ;; Size cover boxes cleanly for each display tier's cell proportions.
         (cover-chars (pcase tier ((or 'gpu 'graphic) 10) ('kitty 14) (_ 18)))
         (cover-lines (pcase tier ((or 'gpu 'graphic 'kitty) 7) (_ 9))))
   (etaf-view
  (flex :flex-direction 'column :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
        :min-height '(lh 0) :gap '((lh 0) (px 0)) :overflow 'hidden
    (flex :width 'stretch :gap '((lh 0) (ch 1)) :align-items 'center
      (etaf-ncm--view-cover :size (list 'ch cover-chars) :chars cover-chars
                            :lines cover-lines :file cover)
      (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :item-gap '(lh 0)
        (box :height '(lh 1) :overflow 'hidden :font-weight 'bold
          (text (expr (or (etaf-ncm--reactive-text title) "还没有播放"))))
        (box :height '(lh 1) :overflow 'hidden :color (etaf-ncm-color :muted)
          (text (expr (or (etaf-ncm--reactive-text artist) ""))))
        (box :height '(lh 1) :overflow 'hidden :color (etaf-ncm-color :dim)
             ;; font-size-allow: secondary metadata scale (etaf-ncm-font-meta)
             :font-size etaf-ncm-font-meta
          (text (expr (or (etaf-ncm--reactive-text album) ""))))))
    (box :height '(lh 1))
    (flex :flex-direction 'column :width 'stretch :flex-grow 1
          :min-height '(lh 0) :gap '((lh 0) (px 0)) :overflow 'hidden
      (etaf-ncm--view-lyric-cell :for (index offsets) :key index :projection projection :index index))
    (box :width 'stretch :height '(lh 1) :color (etaf-ncm-color :dim)
         ;; font-size-allow: secondary metadata scale (etaf-ncm-font-meta)
         :font-size etaf-ncm-font-meta :text-align 'center
      (text (expr (let ((data (etaf-value projection)))
                    (if (plist-get data :lines)
                        (format "%s / %s" (or (plist-get data :position) 0) (or (plist-get data :total) 0)) "")))))))))

(etaf-define-component etaf-ncm--view-queue-cell (&key projection index on-jump)
  "Render one retained queue slot, resolving its current identity on activation."
  :bindings ((entry (etaf-computed (lambda () (nth index (plist-get (etaf-value projection) :entries))) :test #'equal))
             (glyph (car (etaf-ui-icon-lines 'play :set 'svg :color (etaf-ncm-color :accent)))))
  :view
  (flex :if (etaf-value entry)
        :width 'stretch :height '(lh 1) :role 'button :tab-index 0
        :ref (intern (format "ncm-queue-cell-%d" index))
        :aria-current (plist-get (etaf-value entry) :current)
        :aria-label (let ((row (etaf-value entry)))
                      (if row (format "队列 %s：%s" (plist-get row :index) (plist-get row :name)) "队列"))
        :visibility (if (etaf-value entry) 'visible 'hidden)
        :help-echo (lambda (&rest _)
                     (let ((row (etaf-value entry)))
                       (when row (format "播放队列第 %s 首：%s" (plist-get row :index) (plist-get row :name)))))
        :hover-style (unless (plist-get (etaf-value entry) :current)
                       (etaf-ncm--hover-surface))
        :gap '((lh 0) (ch 1)) :align-items 'center
        :background-color (if (plist-get (etaf-value entry) :current)
                              (etaf-ncm-color :accent-soft) (etaf-ncm-color :panel))
        :color (if (plist-get (etaf-value entry) :current) (etaf-ncm-color :accent) (etaf-ncm-color :muted))
        :font-weight (if (plist-get (etaf-value entry) :current) 'bold 'normal)
        :on-press (lambda () (when-let* ((row (etaf-value entry))) (funcall on-jump (plist-get row :index))))
        :disabled (null (etaf-value entry))
        ;; The cell is a keyboard stop of the queue's focus group; RET jumps to
        ;; the entry the focused cell shows, as a click does.
        :keys (list (list "RET" (lambda ()
                                  (when-let* ((row (etaf-value entry)))
                                    (funcall on-jump (plist-get row :index))))
                          "跳转到这首"))
    (box :width '(ch 5) :height '(lh 1) :color (etaf-ncm-color :dim)
      (text (expr (let ((row (etaf-value entry)))
                    (cond ((null row) "") ((plist-get row :current) glyph)
                          (t (format "%s." (plist-get row :index))))))))
    (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :height '(lh 1) :overflow 'hidden
      (text (expr (or (plist-get (etaf-value entry) :name) ""))))
    (box :width '(ch 5) :height '(lh 1) :text-align 'right :color (etaf-ncm-color :dim)
      (text (expr (or (plist-get (etaf-value entry) :right) ""))))))

(etaf-define-component etaf-ncm--view-queue (&key projection rows keys direction on-jump bare)
  "Render a viewport-sized queue pool without replacing rows on every scroll.
The cells form one vertical focus group entered at the playing entry; KEYS
are the group's `:keys' and DIRECTION moves its selection and scrolls past
the pool's first and last cell.  BARE drops the heading and its count line, so
the pool fills a small-size card's content area."
  :render
  ;; Virtualize the exact queue entries via `etaf-ui-virtual-list' so scroll height
  ;; matches the live queue length while mounting only visible rows + overscan.
  (let* ((entries (plist-get (etaf-value projection) :entries))
         (offsets (and entries (number-sequence 0 (1- (length entries))))))
   (etaf-view
  (flex :position 'relative :flex-direction 'column :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
        :min-height '(lh 0) :gap '((lh 0) (px 0)) :overflow 'hidden
        :ref 'ncm-queue :focus-group 'vertical :keys keys :on-direction direction
    (column :if (not bare) :width 'stretch :height '(lh 2) :item-gap '(lh 0)
      (text :font-weight 'bold "播放队列")
      (text :color (etaf-ncm-color :dim)
            (expr (let* ((data (etaf-value projection)) (entries (plist-get data :entries)))
                    (format "第 %s-%s 首 / 共 %s 首" (or (plist-get (car entries) :index) 0)
                            (or (plist-get (car (last entries)) :index) 0) (or (plist-get data :count) 0))))))
    (box :position 'absolute :z-index 0 :top (list 'lh (if bare 0 2)) :left '(ch 0) :height '(lh 1)
         :visibility (if (plist-get (etaf-value projection) :entries) 'hidden 'visible)
         :color (etaf-ncm-color :dim)
      (text "队列是空的"))
    ;; One windowed virtual scrolling canvas: the wheel scrolls it natively
    ;; while mounting only the visible queue slice plus overscan.
    (etaf-ui-virtual-list
     :ref 'ncm-queue-scroll
     :items offsets
     :item-key #'identity
     :item-height 1
     :height 'stretch
     :width 'stretch
     :overscan 8
     :label "播放队列"
     :render-item (lambda (index _i _sel)
                    (etaf-view
                     (etaf-ncm--view-queue-cell :projection projection
                                                :index index
                                                :on-jump on-jump))))))))

(etaf-define-component etaf-ncm--view-aside
    (&key kind visible layout columns window-rows title artist album cover
          projection rows queue-keys queue-direction on-switch on-jump)
  "Render one absolute aside variant: KIND is `lyrics' or `queue'.
Both variants are panels of the root stage; VISIBLE is the reactive source
that reveals this one, so switching panels publishes retained visibility
updates instead of rebuilding the view.  QUEUE-KEYS are the queue's
`:keys'.  LAYOUT and COLUMNS size and place
the panel in the same cells the wheel hit test uses.  The panel ends at the
window bottom; the player bar paints over its last rows, and the row budgets
already stop the content above it."
  :render
  (let* ((columns (or columns 0))
         ;; The panel spans the window; ROWS is the row budget each panel view
         ;; keeps for its own pool, so this local must not shadow that prop.
         (window-height (or window-rows 0))
         (height (and (> window-height 0)
                      (etaf-ncm-layout-aside-rows layout window-height)))
         (left (cond ((eq layout 'wide)
                      (max 0 (- columns etaf-ncm-layout-aside-columns)))
                     ((eq layout 'medium) etaf-ncm-layout-rail-columns)
                     (t 0)))
         (width (cond ((eq layout 'wide) (max 1 etaf-ncm-layout-aside-columns))
                      ((eq layout 'medium) (max 1 (- columns etaf-ncm-layout-rail-columns)))
                      (t (max 1 columns)))))
    (etaf-view
     (box :position 'absolute :left (list 'ch left) :top '(lh 0)
          :width (list 'ch width) :height (if height (list 'lh height) '(% 100)) :z-index 0
          :region (when (etaf-value visible)
                    (list :id (intern (format "ncm-aside-%s" kind))
                          :label (if (eq kind 'lyrics) "歌词" "播放队列")
                          :key ?r
                          :direct t
                          :number-mode (when (eq kind 'queue) 'activate)
                          :neighbors '(:left ncm-tracks :down ncm-player)))
          :visibility (if (etaf-value visible) 'visible 'hidden)
          :ref (intern (format "ncm-aside-%s" kind))
          :padding '((lh 1) (ch 2))
          :background-color (etaf-ncm-color :panel)
          :border-left (etaf-ncm--view-border 'left (etaf-ncm-color :line))
       (flex :flex-direction 'column
             :width (list 'ch (max 1 (- width 4))) :height 'stretch
             :min-width '(ch 0) :gap '((lh 0) (px 0))
         (etaf-ncm--view-tabs :kind kind :on-switch on-switch)
         (etaf-ncm--view-lyrics :if (eq kind 'lyrics)
           :title title :artist artist :album album :cover cover
           :projection projection :rows rows)
         (etaf-ncm--view-queue :if (eq kind 'queue)
           :projection projection :rows rows :keys queue-keys :direction queue-direction :on-jump on-jump))))))


(etaf-define-component etaf-ncm--view-control (&key icon icons glyph label help on-press active value ref)
  "Render one compact player action.
ICON names an `etaf-ui-icon' in the SVG style, so the control keeps one
optical size and never changes the row height.  ICONS, when given, is an
\(OFF . ON) icon-name pair rendered by `etaf-ui-toggle-icon'; VALUE is then the
reactive source that selects the variant, so a state change publishes a
retained Host text update instead of re-rendering the view.  GLYPH is the
plain-text alternative for controls that are words (词 ON) instead of
pictures.  LABEL appends a small count or state next to the icon."
  :view
  (flex :width 'max-content :height '(lh 1) :align-items 'center :flex-shrink 0
        :gap '((lh 0) (ch 1))
    (etaf-ui-toggle-icon :if icons :value (or value active)
                         :off (car icons) :on (cdr icons)
                         :set 'svg :size 1.0
                         :color (etaf-ncm-color :muted)
                         :on-color (etaf-ncm-color :accent)
                         :min-width 3 :help-echo help :on-press on-press :ref ref)
    (etaf-ui-icon :if (and icon (not icons)) :name (or icon 'music) :set 'svg :size 1.0
                  :color (etaf-ncm-color (if active :accent :muted))
                  :min-width 3 :help-echo help :on-press on-press :ref ref)
    (box :if (and (not icon) (not icons) glyph) :height '(lh 1) :role 'button :tab-index 0
         :aria-label help
         :color (etaf-ncm-color (if active :accent :muted))
         :hover-style (etaf-ncm--hover-surface)
         :help-echo help :on-press on-press
      (text (expr (or glyph ""))))
    (box :if label :height '(lh 1) :color (etaf-ncm-color :muted)
      (text (expr (format "%s" (or (etaf-ncm--reactive-text label) "")))))))

(defun etaf-ncm--track-label (title artist vip)
  "Format retained TITLE, ARTIST and VIP without changing dependency branches."
  (let ((name (or (etaf-ncm--reactive-text title) ""))
        (performer (or (etaf-ncm--reactive-text artist) ""))
        (premium (etaf-ncm--active-value vip)))
    (concat (if premium (propertize "VIP " 'face (list :foreground (etaf-ncm-color :accent) :weight 'normal)) "")
            (if (string-empty-p name) "未在播放" name)
            (if (string-empty-p performer) "" (concat " - " performer)))))

(etaf-define-component etaf-ncm--view-track
    (&key title artist vip queue-count compact shuffle message liked cover
          on-cover on-add on-like on-shuffle on-stop on-queue)
  "Render the cover, one-line track identity and the small action row.
Pressing the cover opens the full-page view of the playing song."
  :view
  (grid :width 'stretch :height (if compact '(lh 1) '(lh 3))
        :grid-template-columns (if compact '((fr 1) (ch 24)) '((ch 6) (fr 1)))
        :gap '((lh 0) (ch 1)) :align-items 'center
    (box :if (not compact) :id "ncm-cover" :ref 'ncm-cover :width '(ch 6) :height '(lh 3)
         :role 'button :tab-index 0
         :help-echo "打开播放页"
         :on-press on-cover
      (etaf-ncm--view-cover :size '(ch 6) :height '(lh 3) :chars 6 :lines 3
                            :file (and (not compact) cover)))
    (box :if compact :height '(lh 1) :width 'stretch
         :min-width '(ch 0) :overflow 'hidden :font-weight 'bold
      (text :ref 'ncm-track-title (expr (etaf-ncm--track-label title artist vip))))
    (flex :flex-direction 'column :width 'stretch :min-width '(ch 0)
          :gap '((lh 0) (ch 1)) :justify-content 'center
      (flex :if (not compact) :height '(lh 1) :width 'stretch
            :min-width '(ch 0)
            :gap '((lh 0) (ch 1)) :align-items 'center
        (box :height '(lh 1) :flex-grow 1 :flex-basis '(px 0)
             :min-width '(ch 0) :overflow 'hidden :font-weight 'bold
          (text :ref 'ncm-track-title (expr (etaf-ncm--track-label title artist vip)))))
      (flex :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
            :focus-group 'horizontal
        (etaf-ncm--view-control :ref 'ncm-plus :icon 'plus :help "加入队列 (a)" :on-press on-add)
        (etaf-ncm--view-control :ref 'ncm-like :icons '(heart . heart-filled)
                                :value liked
                                :help "喜欢 / 取消喜欢 (f / F)" :on-press on-like)
        (etaf-ncm--view-control :ref 'ncm-shuffle :icons '(shuffle . shuffle)
                                :value shuffle
                                :help "随机播放 (z)" :on-press on-shuffle)
        (etaf-ncm--view-control :ref 'ncm-stop :icon 'close :help "停止" :on-press on-stop)
        (etaf-ncm--view-control :ref 'ncm-queue :icon 'queue :help "显示播放列表" :on-press on-queue
                                :label queue-count))
      (box :if (not compact) :height '(lh 1) :width 'stretch
           :overflow 'hidden :color (etaf-ncm-color :dim)
        (text (expr (or (etaf-ncm--reactive-text message) "")))))))

(etaf-define-component etaf-ncm--view-transport
    (&key playing repeat liked compact (repeat-control t)
          on-like on-previous on-toggle on-next on-repeat)
  "Render the centred transport with an accent play control.
PLAYING is the reactive boolean that selects the play/pause glyph, and REPEAT
the reactive flag that paints the repeat control; both publish through
retained Host text, so a toggle never rebuilds the bar.  A graphical frame
keeps one artwork icon per button and a three-cell accent pill for the play
control.  A text terminal cannot draw those icons, and its fonts render the
media glyphs at uneven sizes, so it shows the same controls as words: `上一首',
`播放' / `暂停' in the accent colour, `下一首'.  Those name the action instead
of leaning on a font-dependent glyph, and every control stays one line high.
REPEAT-CONTROL nil drops the repeat control, which a small-size card leaves to
its keyboard shortcut."
  :view
  (let ((svg-p (plist-get (etaf-display-capabilities) :svg)))
    (flex :height (if compact '(lh 1) '(lh 2))
          :gap (if compact '((lh 0) (ch 2)) '((lh 0) (ch 3)))
          :align-items 'center :justify-content 'center :focus-group 'horizontal
      ;; Single unified control order across GUI and terminals:
      ;; like, previous, play/pause, next, repeat.
      (etaf-ncm--view-control :if on-like :ref 'ncm-like
                              :icons (when svg-p '(heart . heart-filled))
                              :glyph (unless svg-p "喜欢")
                              :value liked
                              :help "喜欢 / 取消喜欢 (f / F)" :on-press on-like)
      (etaf-ncm--view-control :ref 'ncm-previous
                              :icon (when svg-p 'previous)
                              :glyph (unless svg-p "上一首")
                              :help "上一首 (p)" :on-press on-previous)
      (flex :if svg-p :width 'max-content :height '(lh 1)
            :align-items 'center :flex-shrink 0 :gap '((lh 0) (ch 1))
        (box :id "ncm-play" :ref 'ncm-play :width '(ch 3)
             :height '(lh 1) :flex-shrink 0
             :role 'button :tab-index 0 :aria-label "播放 / 暂停"
             :help-echo "播放 / 暂停 (SPC)" :on-press on-toggle
             :background-color (etaf-ncm-color :accent)
          (etaf-ui-toggle-icon :value playing :off 'play :on 'pause :set 'svg :size 1.0
                               :color (etaf-ncm-color :accent-fg)
                               :on-color (etaf-ncm-color :accent-fg)
                               ;; Span the whole pill so the glyph centres with one inset on
                               ;; both sides; a narrower icon leaves the right side heavier.
                               :min-width 3
                               :help-echo "播放 / 暂停 (SPC)" :tab-index -1
                               :on-press on-toggle)))
      (box :if (not svg-p) :id "ncm-play" :ref 'ncm-play
           :height '(lh 1) :flex-shrink 0
           :role 'button :tab-index 0 :aria-label "播放 / 暂停"
           :color (etaf-ncm-color :accent)
           :hover-style (etaf-ncm--hover-surface)
           :help-echo "播放 / 暂停 (SPC)" :on-press on-toggle
        (text (expr (if (etaf-ncm--active-value playing) "暂停" "播放"))))
      (etaf-ncm--view-control :ref 'ncm-next
                              :icon (when svg-p 'next)
                              :glyph (unless svg-p "下一首")
                              :help "下一首 (n)" :on-press on-next)
      (etaf-ncm--view-control :if repeat-control :ref 'ncm-repeat
                              :icons '(repeat . repeat) :value repeat
                              :help "列表循环 (R)" :on-press on-repeat))))

(etaf-define-component etaf-ncm--view-progress
    (&key elapsed duration on-seek (prefix "ncm") track-color (visible t))
  "Render elapsed, a draggable progress range and the duration.
Both ELAPSED and DURATION are read by retained Host bindings: the range
clamps a reactive :max itself, so a song change updates the meter in place
instead of re-rendering this Component and republishing the view.  PREFIX
names the retained Hosts, so the player bar and a full-page view can each own a
meter in the same Runtime.  TRACK-COLOR paints the unfilled part; a caller that
sits on a flat panel passes that panel's colour and the track disappears into
it."
  :render
  (let ((elapsed-ref (intern (format "%s-elapsed" prefix)))
        (seek-ref (intern (format "%s-seek" prefix)))
        (meter-ref (intern (format "%s-meter" prefix))))
    (etaf-view
     (flex :if visible :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
       (box :width '(ch 5) :height '(lh 1) :text-align 'right
            :color (etaf-ncm-color :dim) :flex-shrink 0
         (text :ref elapsed-ref :id (format "%s-elapsed" prefix)
               (expr (etaf-ncm--format-seconds (etaf-ncm--active-value elapsed)))))
       (flex :flex-direction 'row :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
             :height '(lh 1)
         (etaf-ui-range :value elapsed :min 0 :max duration
                     :ref seek-ref :fill-ref meter-ref :key-step 5
                     :aria-label "播放进度，点击或拖动跳转"
                     ;; One-pixel rule: a native-style player reads the meter as a
                     ;; hairline inside a full-height hit row, not as a slider bar.
                     :bar-height 8
                     :color (etaf-ncm-color :accent)
                     :track-color (or track-color (etaf-ncm-color :panel3))
                     :on-commit on-seek))
       (box :width '(ch 5) :height '(lh 1) :color (etaf-ncm-color :dim) :flex-shrink 0
         (text (expr (etaf-ncm--format-seconds (etaf-ncm--active-value duration)))))))))

(etaf-define-component etaf-ncm--view-player-tools
    (&key quality lyrics volume compact on-lyrics on-queue on-volume)
  "Render the reported quality, pane controls and a draggable volume range.
Controls sit in separated groups so the right edge reads as three ideas
(quality badge, pane switches, volume) instead of one crowded line."
  :bindings ((muted (etaf-computed
                    (lambda () (zerop (or (etaf-ncm--active-value volume) 0))))))
  :view
  (flex :height '(lh 1) :align-items 'center :flex-shrink 0
        :justify-content 'end :gap (if compact '((lh 0) (ch 0.5)) '((lh 0) (ch 1)))
    (box :if (not compact) :id "ncm-quality" :ref 'ncm-quality :height '(lh 1)
         :visibility (if (etaf-ncm--active-value quality) 'visible 'hidden)
         :flex-shrink 0 :width '(ch 10) :overflow 'hidden
         :help-echo (lambda (&rest _) (etaf-ncm--active-value quality))
         :color (etaf-ncm-color :muted)
      (text (expr (let ((label (etaf-ncm--active-value quality))) (if label (format "[%s]" label) "")))))
    (box :if (not compact) :width '(ch 1) :height '(lh 1) (text " "))
    (flex :height '(lh 1) :align-items 'center :flex-shrink 0 :focus-group 'horizontal
          :gap (if compact '((lh 0) (ch 0.5)) '((lh 0) (ch 1)))
      (etaf-ncm--view-control :ref 'ncm-lyrics :icons '(lyrics . lyrics) :value lyrics
                              :help "显示歌词 (i)" :on-press on-lyrics)
      (etaf-ncm--view-control :ref 'ncm-queue-aside :icon 'queue :help "显示播放列表"
                              :on-press on-queue))
    (box :width '(ch 1) :height '(lh 1) (text " "))
    (etaf-ui-toggle-icon :value muted :off 'volume :on 'volume-mute
                         :set 'svg :size 0.9 :color (etaf-ncm-color :muted) :min-width 2)
    (flex :flex-direction 'row :width (if compact '(ch 8) '(ch 12)) :height '(lh 1)
          :flex-shrink 0
      (etaf-ui-range :value (or volume 0) :min 0 :max 100 :ref 'ncm-volume :key-step 5
                  :fill-ref 'ncm-volume-fill
                  :aria-label "音量，点击或拖动调节"
                  :bar-height 8
                  :color (etaf-ncm-color :accent)
                  :track-color (etaf-ncm-color :panel3)
                  :on-commit on-volume))
    (box :width '(ch 4) :height '(lh 1) :text-align 'right
         :color (etaf-ncm-color :dim)
      (text (expr (format "%d%%" (or (etaf-ncm--active-value volume) 0)))))))

(etaf-define-component etaf-ncm--view-player
    (&key title artist vip quality playing elapsed duration volume shuffle repeat lyrics message
          queue-count compact liked cover on-toggle on-next on-previous on-stop on-like on-add
          on-volume on-seek on-shuffle on-repeat
          on-lyrics on-queue on-cover)
  "Render a native-style three-column bar, or three compact rows.
The bar is an absolutely positioned panel: the app reserves its five lines
with a positioned host, while the panel itself stays a retained publication
address so its controls update without rebuilding the view.  The bar box is
exactly those five rows: one padding row above the content, the three
content rows and the closing padding row that keeps the text one row from
the bottom edge, since the hosting window adds no inset of its own.  It
paints no border of its own: a pixel border would push the box off the row
grid and eat the closing line; the pane tab strip above it carries the
separator where one is drawn."
  :view
  (box :position 'absolute :left '(px 0) :top '(lh 0)
       :width '(% 100) :height '(% 100) :z-index 1
       :region '(:id ncm-player :label "播放栏" :key ?b :direct t
                 :number-mode activate :neighbors (:up ncm-tracks))
       :padding '((lh 1) (ch 2) (lh 1) (ch 2))
       :background-color (etaf-ncm-color :panel)
    (grid :if (not compact) :width 'stretch :height '(lh 3)
          :grid-template-columns '((fr 1) (fr 1) (fr 1)) :gap '((lh 0) (ch 2))
      (etaf-ncm--view-track :title title :artist artist :vip vip :queue-count queue-count
                            :message message :shuffle shuffle :liked liked :cover cover
                            :on-cover on-cover :on-add on-add
                            :on-like on-like :on-shuffle on-shuffle :on-stop on-stop :on-queue on-queue)
      (flex :flex-direction 'column :width 'stretch :height '(lh 3)
        (etaf-ncm--view-transport :playing playing :repeat repeat :on-like on-like
                                :on-previous on-previous :on-toggle on-toggle :on-next on-next :on-repeat on-repeat)
        (etaf-ncm--view-progress :elapsed elapsed :duration duration
                               :on-seek on-seek))
      (flex :width 'stretch :height '(lh 3) :align-items 'center
        (etaf-ncm--view-player-tools :quality quality :lyrics lyrics :volume volume
                                   :on-lyrics on-lyrics :on-queue on-queue
                                   :on-volume on-volume)))
    (flex :if compact :width 'stretch :height '(lh 3) :flex-direction 'column
      (etaf-ncm--view-track :title title :artist artist :vip vip :queue-count queue-count
                            :compact t :shuffle shuffle :liked liked :cover cover
                            :on-add on-add :on-like on-like
                            :on-shuffle on-shuffle :on-stop on-stop :on-queue on-queue)
      (flex :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2))
        (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :height '(lh 1)
          (etaf-ncm--view-transport :playing playing :repeat repeat :compact t :on-like on-like
                                  :on-previous on-previous :on-toggle on-toggle :on-next on-next :on-repeat on-repeat))
        (flex :width '(ch 24) :height '(lh 1) :flex-shrink 0 :flex-direction 'row
          (etaf-ncm--view-player-tools :lyrics lyrics :volume volume :compact t
                                     :on-lyrics on-lyrics :on-queue on-queue
                                     :on-volume on-volume)))
      (etaf-ncm--view-progress :elapsed elapsed :duration duration
                             :on-seek on-seek))))


(provide 'etaf-ncm-views-player)
;;; etaf-ncm-views-player.el ends here
