;;; etaf-ncm-views.el --- Views of the NetEase Cloud Music player -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Core presentation primitives, sidebar, header and list views of `etaf-ncm'.
;; Pure rendering only: cover-art pixel metadata is preloaded in
;; `etaf-ncm-state'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-model)
(require 'etaf-ncm-egfx)

(require 'etaf-ncm-egfx)

(etaf-ui-icon-set-register
 'ncm-nav
 '(:kind font :family "monospace" :height 1.0
   ;; The sidebar marks are Han characters: a terminal draws CJK at one exact
   ;; width in its own font, so the category column shares size and alignment.
   :glyphs ((star . "荐") (radio . "台") (heart . "心") (list . "单")
            (disc . "碟") (account . "人") (chart . "榜") (mic . "筒")
            (clock . "近"))
   :fallback ((star . "*") (radio . "~") (heart . "<3") (list . "=")
              (disc . "o") (account . "u") (chart . "=") (mic . "!") (clock . "c"))))

;;; ---------------------------------------------------------------------------
;;; Shared geometry
;;; ---------------------------------------------------------------------------

(defconst etaf-ncm--sidebar-width (list 'ch etaf-ncm-layout-sidebar-columns)
  "Width of the library sidebar.")

(defconst etaf-ncm--rail-width (list 'ch etaf-ncm-layout-rail-columns)
  "Width of the glyph-only library rail of a compact layout.")

(defun etaf-ncm--view-border (_side color)
  "Return the border value of SIDE drawn with COLOR."
  (list '(px 1) 'solid color))

(defun etaf-ncm--hover-surface ()
  "Return the hover declarations of a clickable row.
Ebox hover styles accept colours only, so this is the surface a pointer moves
over, one step above the panel it sits on."
  (list :background-color (etaf-ncm-color :panel2)))

(defun etaf-ncm--lyric-window (lines index size)
  "Return (START . VISIBLE) for a window of SIZE LINES around INDEX."
  (let* ((total (length lines))
         (size (max 0 (min size total)))
         (start (max 0 (min (- index (/ size 3)) (- total size)))))
    (cons start (seq-subseq lines start (+ start size)))))


(defun etaf-ncm--reactive-text (text)
  "Return TEXT's current string, reading a reactive source in place.
Reading inside the Host expression keeps the dependency on the source instead
of subscribing the rendering Component to it."
  (if (or (etaf-ref-p text) (etaf-computed-p text)) (etaf-value text) text))

(defun etaf-ncm--active-value (active)
  "Return ACTIVE's current boolean for a HOST binding.
A reactive source, ref or computed, is read at the call site, which keeps the
read inside the host property binding instead of subscribing the whole
component.  A computed object is truthy on its own, so failing to read it
would mark every row as playing."
  (if (or (etaf-ref-p active) (etaf-computed-p active)) (etaf-value active) active))


;;; ---------------------------------------------------------------------------
;;; Primitive Views
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-ncm--view-nav-item
    (&key icon label section entry-key badge on-press chip compact width tight help nav-ref)
  "Render one library entry, retaining its active paint across navigation.
CHIP renders the glyph-only strip entry of the narrow layout, COMPACT the icon
rail of the medium one.  WIDTH is the chip width in columns.  TIGHT drops the
spacer line so a height-constrained sidebar shows every entry."
  :bindings ((active (etaf-computed (lambda () (eq (etaf-value section) entry-key)))))
  :view
  (flex :width (if chip (list 'ch (or width 5)) 'stretch)
        :height (if (or chip tight) '(lh 1) '(lh 2)) :flex-direction 'column
        :ref nav-ref
        :role 'button :tab-index 0
        :aria-current (etaf-value active)
        :aria-label (or help label "音乐库")
        :help-echo (or help label "音乐库")
        :on-press on-press
        ;; The row is a keyboard stop of the sidebar's focus group; RET opens
        ;; the library the focused row names, as a click does.
        :keys (and on-press (list (list "RET" on-press "打开")))
    ;; A callbackless button here would block the cell's inherited keymap.
    (flex :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
          :align-items 'center
          :justify-content (if (or chip compact) 'center 'start)
          :padding (cond ((and chip width (= width 5)) '((lh 0) (ch 1)))
                         (chip '((lh 0) (ch 0)))
                         (compact '((lh 0) (ch 0)))
                         (t '((lh 0) (ch 1))))
          :hover-style (unless (etaf-value active) (etaf-ncm--hover-surface))
          :background-color (if (etaf-value active) (etaf-ncm-color :accent-soft)
                              (etaf-ncm-color :panel))
          :color (if (etaf-value active) (etaf-ncm-color :ink) (etaf-ncm-color :muted))
          :font-weight 'normal
      (let ((svg-p (plist-get (etaf-display-capabilities) :svg)))
        (etaf-ui-toggle-icon :value active :off (or icon 'music) :on (or icon 'music)
                             :set (if svg-p 'svg 'ncm-nav)
                             :size 1.0 :min-width (if svg-p 3 2)
                             :color (etaf-ncm-color :muted)
                             :on-color (etaf-ncm-color :accent)))
      (box :if (and (not chip) (not compact)) :flex-grow 1 :flex-basis '(px 0)
           :min-width '(ch 0) :height '(lh 1)
           :overflow 'hidden :font-weight 'normal
        (text (expr (or label ""))))
      (box :if (and (not chip) (not compact) badge) :width '(ch 5) :height '(lh 1)
           :text-align 'right
           :font-weight 'normal :color (etaf-ncm-color :dim)
        (text (expr badge))))
    (box :if (not (or chip compact tight)) :height '(lh 1))))

(defun etaf-ncm--row-cue-label (active play-glyph number)
  "Return the invariant-width leading index or play indicator string."
  (if active play-glyph (format "%2s" number)))

(etaf-define-component etaf-ncm--view-row
    (&key offset row playing selection variant press on-action row-ref)
  "Render library ROW number INDEX with content-driven text only.
The selection and playing highlight live on the list's overlay bars, so this
row has no paint bindings to repaint a whole plane.  ROW and PLAYING may be
retained reactive sources; the row reads them inside its Host text bindings,
so a list reply updates prepared values instead of rebuilding the row.
VARIANT selects the columns the layout can afford (see
`etaf-ncm-layout-row-variant'): the name never leaves, `compact' folds the
artist into the name cell, `tiny' drops the badge as well.  PRESS is called
with INDEX when the row is clicked, and ON-ACTION with INDEX plus the action
key (`download' or `queue') of the inline action the reader pressed."
  :bindings ((play-glyph (car (etaf-ui-icon-lines 'play :set 'svg :size 1.0
                                                  :color (etaf-ncm-color :accent))))
             (downloaded (etaf-computed
                          (lambda () (plist-get (etaf-ncm--reactive-text row) :downloaded))))
             (index (etaf-computed
                     (lambda () (or (plist-get (etaf-ncm--reactive-text row) :display-index) 0)))))
  :view
  ;; The list container is the keyboard stop; a row stays a click target and
  ;; participates in viewport-relative 1-9 number reuse with Layer 3 actions.
  (grid :z-index 0
        :ref row-ref
        :width 'stretch :height '(lh 1) :role 'option
        :disabled (null (etaf-ncm--reactive-text row))
        :item-actions (when (etaf-ncm--reactive-text row)
                        (list
                         (list "播放" (lambda ()
                                        (when (etaf-ncm--reactive-text row)
                                          (funcall on-action (etaf-ncm--active-value index) 'play))))
                         (list "加入队列" (lambda ()
                                            (when (etaf-ncm--reactive-text row)
                                              (funcall on-action (etaf-ncm--active-value index) 'queue))))
                         (list "下载" (lambda ()
                                        (when (etaf-ncm--reactive-text row)
                                          (funcall on-action (etaf-ncm--active-value index) 'download))))))
        :visibility (if (etaf-ncm--reactive-text row) 'visible 'hidden)
        :grid-template-columns (etaf-ncm-layout-row-columns variant)
        :gap '((lh 0) (ch 1)) :align-items 'center :padding '((lh 0) (ch 1))
        ;; The selection and playing highlight are painted by the list's two
        ;; overlay bars.  The row keeps only content-driven changes, so a
        ;; marker move does not repaint the whole list plane.
        :color (etaf-ncm-color :ink)
        ;; The playing bar behind the row is its own surface, so hover must not
        ;; repaint it; the read stays inside this host binding.
        :hover-style (unless (etaf-ncm--active-value playing)
                       (etaf-ncm--hover-surface))
        :help-echo "播放这一行"
        :on-press (lambda () (when (etaf-ncm--reactive-text row)
                               (funcall press (etaf-ncm--active-value index))))
    (box :width (if (eq variant 'tiny) '(ch 2) '(ch 3)) :height '(lh 1)
         :justify-self 'end
         :color (etaf-ncm-color :dim)
      ;; Both states belong to the same retained text Host. A hidden absolute
      ;; overlay has no initial composition target and poisons the fast cohort.
      (text (expr (etaf-ncm--row-cue-label
                   (etaf-ncm--active-value playing)
                   play-glyph
                   (etaf-ncm--active-value index)))))
    (box :height '(lh 1) :overflow 'hidden
      ;; A compact row folds the artist into the name cell instead of
      ;; squeezing the name away: the library row must stay identifiable.
      (text (expr (let* ((data (etaf-ncm--reactive-text row))
                         (title (or (and data (plist-get data :name)) ""))
                         (artist (or (and data (plist-get data :subtitle)) "")))
                    (if (and (memq variant '(compact tiny))
                             (not (string-empty-p artist)))
                        (concat title
                                (propertize (format " · %s" artist)
                                            'face (list :foreground (etaf-ncm-color :dim))))
                      title)))))
    (box :if (memq variant '(full regular)) :height '(lh 1) :overflow 'hidden
         :font-weight 'normal
         :color (etaf-ncm-color :muted)
      (text (expr (or (plist-get (etaf-ncm--reactive-text row) :subtitle) ""))))
    (box :if (eq variant 'full) :height '(lh 1) :overflow 'hidden :font-weight 'normal
         :color (etaf-ncm-color :dim)
      (text (expr (or (plist-get (etaf-ncm--reactive-text row) :meta) ""))))
    (box :if (not (eq variant 'tiny)) :height '(lh 1) :justify-self 'end :font-weight 'normal
         :color (etaf-ncm-color :gold)
      (text (expr (or (plist-get (etaf-ncm--reactive-text row) :badge) ""))))
    (box :height '(lh 1) :justify-self 'end :font-weight 'normal
         :color (etaf-ncm-color :dim)
      (text (expr (or (plist-get (etaf-ncm--reactive-text row) :right) ""))))
    (box :height '(lh 1) :justify-self 'center :min-width '(ch 2)
      ;; The download button doubles as the local-library marker: a registered
      ;; song shows a check and stays clickable to refresh the file.  The SVG
      ;; icon keeps the row at one line height.
      (etaf-ui-toggle-icon :value downloaded :off 'download :on 'check
                           :set 'svg :size 1.0 :min-width 2
                           :color (etaf-ncm-color :dim)
                           :on-color (etaf-ncm-color :accent)
                           :help-echo "下载到本地（勾号表示已下载，点击可重新下载）"
                           :tab-index -1
                           :on-press (lambda () (when (etaf-ncm--reactive-text row)
                                                  (funcall on-action (etaf-ncm--active-value index) 'download)))))
    (box :if (eq variant 'full) :height '(lh 1) :justify-self 'center :min-width '(ch 2)
      (etaf-ui-icon :name 'plus :set 'svg :size 1.0 :min-width 2
                    :color (etaf-ncm-color :dim)
                    :help-echo "加入队列" :tab-index -1
                    :on-press (lambda () (when (etaf-ncm--reactive-text row)
                                           (funcall on-action (etaf-ncm--active-value index) 'queue)))))))

(etaf-define-component etaf-ncm--view-note (&key text)
  "Render TEXT as a quiet placeholder filling the content area.
TEXT may be a retained reactive source, so the note updates as prepared text."
  :view
  (box :width 'stretch :height '(lh 6) :text-align 'center
       :color (etaf-ncm-color :dim)
    (text (expr (or (etaf-ncm--reactive-text text) "")))))


(defun etaf-ncm--cover-grid (file chars lines)
  "Return the (COLS . ROWS) cell grid for FILE inside a CHARS x LINES cover.
Reads preloaded pixel dimensions from `etaf-ncm--cached-cover-size' so view
rendering stays completely pure."
  (let* ((size (or (etaf-ncm--cached-cover-size file) '(1 . 1)))
         (caps (etaf-display-capabilities))
         (cell-w (max 1 (plist-get caps :cell-width)))
         (cell-h (max 1 (plist-get caps :cell-height)))
         (image-w (max 1 (or (car-safe size) 1)))
         (image-h (max 1 (or (cdr-safe size) 1)))
         (cols (max 1 (round (/ (* (float lines) cell-h image-w)
                                (* (float image-h) cell-w)))))
         (rows lines))
    (when (> cols chars)
      (setq cols chars
            rows (max 1 (min lines (round (/ (* (float chars) cell-w image-h)
                                              (* (float image-w) cell-h)))))))
    (cons cols rows)))

(etaf-define-component etaf-ncm--view-cover
    (&key size glyph height file (chars 10) (lines 7))
  "Render FILE's album art, or a square placeholder of SIZE characters.
FILE is a reactive source or a literal path; CHARS and LINES bound the area
the art may use.  Cover dimensions come from the model artwork cache so this
view performs no filesystem I/O or image creation during render."
  :render
  (let* ((value (and file (if (or (etaf-ref-p file) (etaf-computed-p file))
                              (etaf-value file)
                            file)))
         (caps (etaf-display-capabilities))
         (has-art (and (stringp value) (not (string-empty-p value))))
         (grid (and has-art (etaf-ncm--cover-grid value chars lines)))
         (square-rows (max 1 (round (/ (* chars (plist-get caps :cell-width))
                                       (max 1 (plist-get caps :cell-height))))))
         (box-width (if grid (list 'ch (car grid)) size))
         (box-height (cond (grid (list 'lh (cdr grid)))
                           (height height)
                           (t (list 'lh square-rows)))))
    (etaf-view
     (flex :flex-direction 'column :width box-width :height box-height
           :bgcolor (etaf-ncm-color :panel3)
           :align-items 'center :justify-content 'center
       (image :if grid :key value :src value :columns (car grid) :rows (cdr grid))
       (etaf-ui-icon :if (and (not grid) (not glyph)) :name 'music :set 'svg
                     :size 1.0 :min-width 2 :color (etaf-ncm-color :accent))
       (text :if (and (not grid) glyph) :height '(lh 1) :text-align 'center
             (expr glyph))))))

(etaf-define-component etaf-ncm--view-sidebar
    (&key model groups compact height on-locate on-login)
  "Render the library sidebar with MODEL's current SECTION highlighted.
COMPACT renders the glyph-only rail a medium layout has room for.  A HEIGHT
that cannot hold the two-line entries switches the sidebar to a tight
one-line-per-entry form, so every library stays visible in short frames.
The account row is a status line, not a coloured square: the account icon
and the nickname carry the login state, and pressing the row starts the
sign-in when there is no account.  The component reads the session sources
itself, so a library switch repaints the sidebar instead of the whole
application."
  :render
  (let* ((section (etaf-ncm--ref model :section))
         (account (etaf-ncm--read model :account))
         (nick (and account (or (plist-get account :nick) "已登录")))
         (vip (and account (etaf-ncm--truthy-string-p (plist-get account :vip))))
         (rows (and (eq (car-safe height) 'lh) (numberp (cadr height)) (cadr height)))
         (entries (apply #'append (mapcar #'cdr groups)))
         (tight (and rows
                     (< rows (+ 2 (* 2 (length entries))
                                (* 3 (1- (length groups))))))))
    (etaf-view
  (flex :position 'absolute :left '(px 0) :top '(lh 0)
        :flex-direction 'column :focus-group 'vertical
        :region '(:id ncm-sidebar :label "音乐库" :key ?w :direct t :number-mode activate
                  :neighbors (:right ncm-tracks :down ncm-player))
        :width (if compact etaf-ncm--rail-width etaf-ncm--sidebar-width)
        :height height
        :padding '((lh 1) (ch 1)) :gap '((lh 0) (ch 0))
        :background-color (etaf-ncm-color :panel)
        :border-right (etaf-ncm--view-border 'right (etaf-ncm-color :line))
    (flex :width 'stretch :height '(lh 2) :gap '((lh 0) (ch 1))
          :align-items 'center
          :justify-content (if compact 'center 'start)
          :padding (if compact '((lh 0) (ch 0)) '((lh 0) (ch 1)))
      (etaf-ui-icon :if compact :name 'music :set 'svg :size 1.0 :min-width 2
                    :color (etaf-ncm-color :accent))
      (box :if (not compact) :height '(lh 1)
        (text :font-weight 'bold "网易云音乐")))
    (column :for (group groups) :key (car group) :width 'stretch :item-gap '(lh 0)
      ;; A group reads as a section: a blank line, a small bold label, one more
      ;; blank line and then its entries, so the label cannot be mistaken for
      ;; the first entry.
      (box :if (and (not compact) (not tight) (not (eq group (car groups)))) :height '(lh 1))
      (box :if (and (not compact) (not tight) (not (eq group (car groups)))) :height '(lh 1)
           :padding '((lh 0) (ch 2)) :font-size etaf-ncm-font-meta :font-weight 'bold
           :color (etaf-ncm-color :muted)
        (text (expr (format "%s" (car group)))))
      (box :if (and (not compact) (not tight) (not (eq group (car groups)))) :height '(lh 1))
      (etaf-ncm--view-nav-item :for (entry (cdr group)) :key (car entry)
        :nav-ref (intern (format "ncm-nav-%s" (car entry)))
        :icon (nth 2 entry)
        :label (if compact "" (nth 1 entry)) :help (nth 1 entry)
        :compact compact :tight tight
        :section section :entry-key (car entry)
        :on-press (lambda () (funcall on-locate (car entry)))))
    (box :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0))
    (flex :width 'stretch :height '(lh 3) :gap '((lh 0) (ch 1)) :align-items 'center
          :padding '((lh 1) (ch 1))
          :border-top (etaf-ncm--view-border 'top (etaf-ncm-color :line))
          :role (and (not account) 'button) :tab-index (and (not account) 0)
          :aria-label "短信登录"
          :help-echo (if account
                          (format "%s%s" nick (if vip " · VIP" ""))
                        "未登录：按 L 登录")
          :on-press (unless account on-login)
      (etaf-ui-icon :name 'account :set 'svg :size 1.0 :min-width 2
                    :color (if account (etaf-ncm-color :ok) (etaf-ncm-color :dim)))
      (box :if (not compact) :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
           :height '(lh 1) :overflow 'hidden
        (text (expr (if account (or nick "已登录") "未登录"))))
      (box :if (and (not compact) account vip) :height '(lh 1) :flex-shrink 0
           :font-weight 'bold :color (etaf-ncm-color :gold)
        (text "VIP"))
      (box :if (and (not compact) (not account)) :height '(lh 1) :flex-shrink 0
           :font-size etaf-ncm-font-meta :color (etaf-ncm-color :dim)
        (text "L 登录")))))))

(etaf-define-component etaf-ncm--view-chips
    (&key model groups columns on-locate)
  "Render the libraries as a strip of glyph chips, as a narrow layout does.
The strip replaces the sidebar: every library stays one press away while the
header keeps showing the current library's name.  COLUMNS is the window
width; the chip size shrinks with it so the strip keeps every library.  The
component reads the session source itself, so a library switch repaints the
chips only."
  :render
  (let* ((section (etaf-ncm--ref model :section))
         (entries (apply #'append (mapcar #'cdr groups)))
         (plan (etaf-ncm-layout-chips columns (length entries)))
         (width (car plan))
         (gap (cdr plan)))
    (etaf-view
     (flex :position 'absolute :z-index 0 :left '(ch 1) :top '(lh 3)
           :width (list 'ch (etaf-ncm-layout-list-columns 'narrow columns))
           :height '(lh 2) :gap (list (list 'lh 0) (list 'ch gap))
           :align-items 'center :overflow 'hidden :focus-group 'horizontal
       (etaf-ncm--view-nav-item :for (entry entries) :key (car entry)
         :chip t :width width :icon (nth 2 entry) :label (nth 1 entry)
         :section section :entry-key (car entry)
         :on-press (lambda () (funcall on-locate (car entry))))))))

(etaf-define-component etaf-ncm--view-header-action
    (&key label primary hidden on-press help)
  "Render one header action with the shared button component.
The button sizes itself from its label, and the wrapper refuses to shrink,
so a cramped row moves the search field instead of clipping the word."
  :view
  (box :flex-shrink 0 :visibility (if hidden 'hidden 'visible)
    (etaf-ui-button :label label
                 :variant (if primary 'primary 'ghost)
                 :pointer (if primary 'hand nil)
                 :help-echo help :on-press on-press)))

(etaf-define-component etaf-ncm--view-header
    (&key model layout columns short on-search on-play-library on-refresh)
  "Render the content header for MODEL's current library.
LAYOUT is the window's tier; a compact one stacks the search field under the
title.  The subtitle only appears when COLUMNS can hold it, and SHORT frames
drop it.  Every width comes from `etaf-ncm-layout': the search field shrinks
toward its minimum while the actions keep their intrinsic width, so a pressed
button can never be clipped into a shorter word.  The component reads the
session sources itself, so a title or loading change repaints the header
instead of the whole application.  The reload action reads `换一批` only on
private FM, where the backend answers with a new batch, and `刷新` elsewhere."
  :bindings ((playable (etaf-ncm--ref model :playable)))
  :render
  (let* ((compact (not (eq layout 'wide)))
         (title (etaf-ncm--ref model :title))
         (subtitle (etaf-ncm--ref model :subtitle))
         (query (etaf-ncm--read model :query))
         ;; Only private FM answers a reload with a different batch, so only
         ;; there does the action promise one; every other library reloads
         ;; itself, because the backend returns the same rows for the same
         ;; request and the daily recommendation is one batch per day.
         (refresh-label (if (eq (etaf-ncm--read model :section) :fm) "换一批" "刷新"))
         (title-min (list 'ch etaf-ncm-layout-title-min-columns))
         (search-min (list 'ch etaf-ncm-layout-search-min-columns))
         (search-width (list 'ch etaf-ncm-layout-search-columns))
         (show-subtitle (and (not short)
                             (etaf-ncm-layout-subtitle-p layout columns))))
    (etaf-view
  (column :position 'absolute :z-index 0
          :left (list 'ch (if compact 1 2)) :top '(lh 0)
          :width (list 'ch (etaf-ncm-layout-list-columns layout columns))
          :height (if compact '(lh 3) '(lh 2)) :item-gap '(lh 0)
    (flex :if compact :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
          :align-items 'center
      (box :flex-grow 1 :flex-shrink 1 :flex-basis '(px 0) :min-width title-min
           :height '(lh 1) :overflow 'hidden :font-weight 'bold
        (text (expr (or (etaf-value title) ""))))
      (box :if show-subtitle :height '(lh 1) :overflow 'hidden :flex-shrink 0
           :color (etaf-ncm-color :muted) :font-size etaf-ncm-font-meta
        (text (expr (or (etaf-value subtitle) ""))))
      (etaf-ncm--view-header-action
       :label refresh-label :help-echo refresh-label :on-press on-refresh))
    (flex :if compact :width 'stretch :height '(lh 2) :gap '((lh 0) (ch 1))
          :align-items 'center
      (flex :flex-grow 1 :flex-shrink 1 :flex-basis '(px 0) :min-width search-min
            :height '(lh 1)
        (etaf-text-input :value query :label "搜索"
                         :placeholder "搜索歌曲、歌手、歌单或专辑"
                         :hide-label t :on-change on-search))
      (etaf-ncm--view-header-action
       :primary t :label "播放全部" :help-echo "播放整个列表"
       :hidden (not (etaf-value playable)) :on-press on-play-library))
    (column :if (not compact) :width 'stretch :height '(lh 2) :item-gap '(lh 0)
      (flex :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
            :align-items 'center
        (box :height '(lh 1) :flex-shrink 1 :min-width title-min :overflow 'hidden
             :font-weight 'bold
          (text (expr (or (etaf-value title) ""))))
        ;; The subtitle follows the title on the same row, one gap column
        ;; apart; the row below stays clear so the header keeps its air.
        (box :if show-subtitle :height '(lh 1) :flex-shrink 0 :overflow 'hidden
             :color (etaf-ncm-color :muted) :font-size etaf-ncm-font-meta
          (text (expr (or (etaf-value subtitle) ""))))
        (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1))
        (box :width search-width :height '(lh 1) :flex-shrink 1 :min-width search-min
          (etaf-text-input :value query :label "搜索"
                           :placeholder "搜索歌曲、歌手、歌单或专辑"
                           :hide-label t :on-change on-search))
        (etaf-ncm--view-header-action
         :primary t :label "播放全部" :help-echo "播放整个列表"
         :hidden (not (etaf-value playable)) :on-press on-play-library)
        (etaf-ncm--view-header-action
         :label refresh-label :help-echo refresh-label :on-press on-refresh))
      (box :flex-grow 1 :flex-basis '(lh 0)))))))

(defun etaf-ncm--pane-tab-source (key pane-list lyrics queue)
  "Return KEY's reactive active source among the pane switch flags."
  (pcase key
    ('list pane-list)
    ('lyrics lyrics)
    (_ queue)))

(etaf-define-component etaf-ncm--view-pane-tabs
    (&key pane-list lyrics queue on-pane on-aside)
  "Render the list/lyrics/queue switch a compact layout uses.
PANE-LIST, LYRICS and QUEUE are reactive sources; each tab reads them inside
its Host bindings, so switching a pane publishes retained paint instead of
rebuilding the view."
  :view
  (flex :position 'relative :z-index 2
        :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
        :flex-shrink 0 :align-items 'center :padding '((lh 0) (ch 2))
        :background-color (etaf-ncm-color :panel)
        :border-top (etaf-ncm--view-border 'top (etaf-ncm-color :line))
    (flex :focus-group 'horizontal :height '(lh 1) :gap '((lh 0) (ch 1))
          :flex-shrink 0 :align-items 'center
    (flex :for (tab (list (list 'list "列表")
                          (list 'lyrics "歌词")
                          (list 'queue "队列"))) :key (car tab)
      :width '(ch 8) :height '(lh 1) :flex-grow 0 :flex-shrink 0
      :justify-content 'center :align-items 'center
      :padding '((lh 0) (ch 1)) :role 'tab :tab-index 0
      :aria-selected (etaf-value (etaf-ncm--pane-tab-source
                                  (car tab) pane-list lyrics queue))
      :hover-style (unless (etaf-value (etaf-ncm--pane-tab-source
                                        (car tab) pane-list lyrics queue))
                     (etaf-ncm--hover-surface))
      :help-echo (nth 1 tab)
      :background-color (if (etaf-value (etaf-ncm--pane-tab-source
                                         (car tab) pane-list lyrics queue))
                            (etaf-ncm-color :accent-soft)
                          (etaf-ncm-color :panel))
      :color (if (etaf-value (etaf-ncm--pane-tab-source
                              (car tab) pane-list lyrics queue))
                 (etaf-ncm-color :accent)
               (etaf-ncm-color :muted))
      :font-weight (if (etaf-value (etaf-ncm--pane-tab-source
                                    (car tab) pane-list lyrics queue))
                       'bold 'normal)
      :on-press (if (eq (car tab) 'list)
                    (lambda () (funcall on-pane 'list))
                  (lambda () (funcall on-aside (car tab))))
      (box :height '(lh 1)
        (text (expr (nth 1 tab))))))
    (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
         :height '(lh 1) :text-align 'right :color (etaf-ncm-color :dim)
         :font-size etaf-ncm-font-meta :overflow 'hidden
      (text (expr (let ((list-p (etaf-value pane-list))
                        (lyrics-p (etaf-value lyrics))
                        (queue-p (etaf-value queue)))
                    (cond (list-p "↑↓ 选择 · Tab 切换")
                          (queue-p "l 切换面板")
                          (lyrics-p "i 歌词/队列")
                          (t "l 切换面板"))))))))

(etaf-define-component etaf-ncm--view-list
    (&key model compact selection keys direction on-focus on-press on-action)
  "Render MODEL's visible rows through retained row slots and a page footer.
Each visible row keeps its slot identity across library switches, so a reply
updates prepared row text instead of rebuilding the list.  The selection and
playing highlight are two absolute overlay bars whose `:top' is the only
thing that moves; rows stay transparent and content-driven, so moving the
highlight never repaints the whole plane.  The page fills every row the
window budget leaves after the header, the tabs and the player bar, and the
wheel scrolls the window through the loaded rows, so a long library is fully
reachable.  In the card family the list fills the card's content area
instead: no footer, no header, and the page is that content area.
SELECTION is the player's reactive selection source; ON-PRESS is
called with a row's page index when that row is clicked, and ON-ACTION with
that index plus an inline action key.  The list is one keyboard stop: KEYS
are its `:keys', and ON-FOCUS runs when focus enters it."
  :render
  (let* ((slots (plist-get model :row-slots))
         (playing (plist-get model :row-playing))
         (visible (etaf-ncm--ref model :visible-count))
         (count (max 1 (min (etaf-ncm--render-rows model) (length slots))))
         (offsets (number-sequence 0 (1- count)))
         (page-label (etaf-ncm--ref model :page-label))
         (loaded-label (etaf-ncm--ref model :loaded-label))
         (footer-visible (etaf-ncm--ref model :footer-visible))
         (more-visible (etaf-ncm--ref model :more-visible))
         (empty-note (etaf-ncm--ref model :empty-note))
         (layout (etaf-ncm--read model :layout))
         (widget (etaf-ncm-layout-widget-p layout))
         (columns (or (etaf-ncm--read model :columns) 0))
         (window-rows (etaf-ncm--read model :window-rows))
         (variant (etaf-ncm-layout-row-variant layout columns))
         (short (etaf-ncm-layout-short-p window-rows))
         ;; The view lives in the list panel, whose content box starts one
         ;; row below the window top; the layout budget counts from the
         ;; window, hence the conversion.  A card already owns that inset.
         (top (if widget 0 (1- (etaf-ncm-layout-list-top layout))))
         (footer-rows (if widget 0 (etaf-ncm-layout-footer-rows-for window-rows)))
         (hint (cond (widget nil)
                     ((and (not compact) (not short)) "w 侧栏 · t 曲目 · y 歌词 · b 播控 · 1~9 直达 · / 搜索 · ? 帮助")
                     ((and (<= 44 columns) (not short)) "↑↓ 选择 · Tab 切换 · ? 命令")
                     (t nil)))
         (height (cond
                  ;; A card gives the list a flexible region, not a row count:
                  ;; the canvas must fill it and scroll inside it.
                  (widget '(% 100))
                  ((and window-rows (> window-rows 0))
                   ;; The panel inset converts the window-level budget into
                   ;; this view's coordinate: page rows plus the footer
                   ;; reach exactly the bar, so the footer cannot slide
                   ;; under it.
                   (max 1 (- window-rows (1+ top)
                             (etaf-ncm-layout-tabs-rows layout)
                             etaf-ncm-layout-bar-rows)))
                  (t (+ count footer-rows)))))
    (etaf-view
     (flex :position 'absolute :z-index 0
           :left (list 'ch (cond (widget 0) ((eq layout 'wide) 2) (t 1)))
           :top (list 'lh top)
           :flex-direction 'column
           :width (if widget 'stretch
                    (list 'ch (etaf-ncm-layout-list-columns layout columns)))
           :height (if (consp height) height (list 'lh height))
           :min-height '(lh 0) :gap '((lh 0) (px 0)) :overflow 'hidden
           :ref 'ncm-list :role 'listbox :aria-label "歌曲列表" :tab-index 0
           :keys keys :on-direction direction :on-focus-enter on-focus
       (box :position 'absolute :z-index 0 :left '(ch 0) :top '(lh 0)
            :width 'stretch :height '(lh 6)
            :visibility (if (zerop (etaf-value visible)) 'visible 'hidden)
         (etaf-ncm--view-note :text empty-note))
       ;; The rows live in one scrolling canvas, so Ebox scrolls them
       ;; natively: a wheel or trackpad gesture runs continuously and keeps its
       ;; momentum instead of being translated into a page move here.
       (box :ref 'ncm-list-scroll :id "ncm-list-scroll"
            :width 'stretch
            :height (if widget '(% 100) (list 'lh (max 1 (- height footer-rows))))
            :min-height '(lh 0) :flex-shrink 0 :overflow 'scroll
         (box :position 'relative :width 'stretch :height (list 'lh count)
           ;; Two static bars behind the rows: selection first, playing on top.
           ;; The app moves them through retained host geometry (`:top' is
           ;; their only change), so a highlight move never repaints the plane.
           (box :position 'absolute :z-index 0 :left '(ch 0) :top '(lh -1)
                :width 'stretch :height '(lh 1)
                :ref 'ncm-list-selection :id "ncm-list-selection"
                :background-color (etaf-ncm-color :panel2))
           (box :position 'absolute :z-index 0 :left '(ch 0) :top '(lh -1)
                :width 'stretch :height '(lh 1)
                :ref 'ncm-list-playing :id "ncm-list-playing"
                :background-color (etaf-ncm-color :accent-soft))
           (column :position 'relative :z-index 1 :left '(ch 0) :top '(lh 0)
                   :width 'stretch :item-gap '(lh 0)
             (etaf-ncm--view-row :for (offset offsets) :key offset
               :row-ref (intern (format "ncm-row-%d" offset))
               :offset offset
               :row (aref slots offset)
               :playing (aref playing offset)
               :selection selection
               :variant variant
               :press on-press
               :on-action on-action))))
       (flex :if (not widget) :position 'relative :z-index 0 :left '(ch 0)
             :flex-direction 'column
             :width 'stretch :height (list 'lh footer-rows)
             :flex-shrink 0 :gap '((lh 0) (px 0))
             :color (etaf-ncm-color :dim) :font-size etaf-ncm-font-meta
         (flex :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2))
           (box :height '(lh 1) :flex-shrink 0
             ;; The row stays painted and each label reads its own sources
             ;; inside its Host binding: gating the whole row on a
             ;; component-level read left it invisible until some unrelated
             ;; write happened to re-render the list.
             (text (expr (if (etaf-value footer-visible)
                             (or (etaf-ncm--reactive-text page-label) "")
                           ""))))
           (box :if hint :height '(lh 1) :overflow 'hidden
                :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
             (text (expr (or hint "")))))
         (box :if (not short)
              :height '(lh 1)
           (text (expr (if (and (etaf-value footer-visible)
                                (etaf-value more-visible))
                           (or (etaf-ncm--reactive-text loaded-label) "")
                         "")))))))))

(defun etaf-ncm--notice-lines (text layout columns)
  "Return how many wrapped lines TEXT needs in the library panel.
LAYOUT and COLUMNS come from the session; the result is between one and four
lines, so a long failure stays fully readable without covering the library."
  (let ((width (max 8 (etaf-ncm-layout-list-columns layout columns))))
    (max 1 (min 4 (/ (+ (string-width (or text "")) width -1) width)))))

(etaf-define-component etaf-ncm--view-list-panel
    (&key layout columns window-rows visible)
  "Wrap the library column in an absolute stage panel.
VISIBLE is the reactive source that shows the list; LAYOUT, COLUMNS and
WINDOW-ROWS place and size the panel in the same cells the content budgets
assume, keeping its footer above the pane switch and the player bar.  The
panel is a direct child of the root plane, so the rows inside it keep a
retained canvas and a selection change publishes retained row paint instead
of rebuilding the view."
  :render
  (let* ((columns (or columns 0))
         (wide-p (eq layout 'wide))
         (rows (or window-rows 0))
         (height (and (> rows 0)
                      (max 1 (- rows etaf-ncm-layout-bar-rows
                               (etaf-ncm-layout-tabs-rows layout)))))
         (left (cond (wide-p etaf-ncm-layout-sidebar-columns)
                     ((eq layout 'medium) etaf-ncm-layout-rail-columns)
                     (t 0)))
         (width (+ (etaf-ncm-layout-list-columns layout columns)
                   (if wide-p 4 2))))
    (etaf-view
     (box :position 'absolute :left (list 'ch left) :top '(lh 0)
          :width (list 'ch width) :height (if height (list 'lh height) '(% 100)) :z-index 0
          :region (when (etaf-value visible)
                    '(:id ncm-tracks :label "歌曲列表" :key ?t :direct t
                      :number-mode select-actions
                      :neighbors (:left ncm-sidebar :down ncm-player)))
          :visibility (if (etaf-value visible) 'visible 'hidden)
       (flex :position 'absolute :z-index 0 :left '(ch 0) :top '(lh 0)
             :flex-direction 'column
             :width (list 'ch (+ (etaf-ncm-layout-list-columns layout columns)
                                 (if wide-p 4 2)))
             :height 'stretch
             :min-width '(ch 0) :min-height '(lh 0)
             :padding '((lh 1) (ch 0) (lh 0) (ch 0))
             :gap '((lh 1) (px 0))
         (expr (etaf-current-slot 'default)))))))


(provide 'etaf-ncm-views)
;;; etaf-ncm-views.el ends here
