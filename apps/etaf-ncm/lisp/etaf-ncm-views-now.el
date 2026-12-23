;;; etaf-ncm-views-now.el --- Compact card and full-page now-playing views -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Compact card/tile presentation and full-page now-playing screen (geometry,
;; spectrum bars, lyrics and backdrop composition) for `etaf-ncm'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ncm-theme)
(require 'etaf-ncm-model)
(require 'etaf-ncm-egfx)
(require 'etaf-ncm-views)
(require 'etaf-ncm-views-player)

;;; ---------------------------------------------------------------------------
;;; The small-size card
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-ncm--view-lyric-list
    (&key projection rows (align 'center) (columns 0))
  "Render a viewport-sized lyric pool, centred by default.
The pool keeps one retained Host per row, so the moving current line repaints
its text without rebuilding the card."
  :render
  (let ((offsets (and (> rows 0) (number-sequence 0 (1- rows)))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :height (list 'lh (max 1 rows))
           :min-height '(lh 0) :gap '((lh 0) (px 0))
           :align-items 'center :justify-content 'center :overflow 'hidden
       (etaf-ncm--view-lyric-cell :for (index offsets) :key index
                                  :projection projection :index index
                                  :align align :columns columns)))))

(etaf-define-component etaf-ncm--view-tile-head
    (&key title artist liked on-like)
  "Render the tile's single header row: the track and the like.
At the smallest size every row belongs to the lyric, so the switch keeps to
its keys and returns as tabs one size up."
  :view
  (flex :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
    (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :height '(lh 1)
         :overflow 'hidden :font-weight 'bold
      (text :ref 'ncm-track-title (expr (etaf-ncm--track-label title artist nil))))
    (etaf-ncm--view-control :ref 'ncm-like :icons '(heart . heart-filled) :value liked
                            :help "喜欢 / 取消喜欢 (f / F)" :on-press on-like)))

(etaf-define-component etaf-ncm--view-card-head
    (&key title artist album cover liked on-like on-cover)
  "Render the now-playing identity of a card: the cover, the track and the like.
Pressing the cover opens the full-page view, as the player bar's cover does."
  :view
  (box :width 'stretch
   (flex :width 'stretch :height '(lh 3)
         :gap '((lh 0) (ch 1)) :align-items 'center
     (box :id "ncm-cover" :ref 'ncm-cover :width '(ch 6) :height '(lh 3)
          :role 'button :tab-index 0 :aria-label "打开播放页"
          :help-echo "打开播放页" :on-press on-cover
       (etaf-ncm--view-cover :size '(ch 6) :height '(lh 3) :chars 6 :lines 3 :file cover))
     (flex :flex-direction 'column :flex-grow 1 :flex-basis '(px 0)
           :min-width '(ch 0) :height '(lh 3) :gap '((lh 0) (px 0))
           :justify-content 'center :overflow 'hidden
       (box :height '(lh 1) :overflow 'hidden :font-weight 'bold
         (text :ref 'ncm-track-title (expr (or (etaf-ncm--reactive-text title) "未在播放"))))
       (box :height '(lh 1) :overflow 'hidden :color (etaf-ncm-color :muted)
         (text (expr (or (etaf-ncm--reactive-text artist) ""))))
       (box :height '(lh 1) :overflow 'hidden :color (etaf-ncm-color :dim)
             ;; font-size-allow: secondary metadata scale (etaf-ncm-font-meta)
             :font-size etaf-ncm-font-meta
         (text (expr (or (etaf-ncm--reactive-text album) "")))))
     (etaf-ncm--view-control :ref 'ncm-like :icons '(heart . heart-filled) :value liked
                             :help "喜欢 / 取消喜欢 (f / F)" :on-press on-like))))

(etaf-define-component etaf-ncm--view-card-tabs
    (&key pane-list section on-library on-aside)
  "Render the one-row switch of the card: two libraries and the panel.
A compact frame shows one pane at a time and is read for two libraries, so
the strip names them instead of a generic list: 收藏 opens the liked songs and
推荐 the daily recommendation, and 歌词 brings the panel.  The panel still
switches between the lyrics and the queue through `i', so the queue keeps its
place without a tab of its own.  Every other library stays its digit key
away; while one of those is in front no tab is marked, because none of the
three names it.  Each tab reads its sources here, and the player re-renders
on a library or pane write, so the mark follows the pane in front."
  :render
  (let* ((list-p (etaf-value pane-list))
         (liked-p (and list-p (eq (etaf-value section) :liked)))
         (daily-p (and list-p (eq (etaf-value section) :daily)))
         (panel-p (not list-p))
         (tabs (list (list :liked "收藏" liked-p)
                     (list :panel "歌词" panel-p)
                     (list :daily "推荐" daily-p))))
    (etaf-view
     (flex :ref 'ncm-card-tabs :width 'stretch :height '(lh 1)
           :gap '((lh 0) (ch 2))
           :align-items 'center :justify-content 'center
           :flex-shrink 0 :overflow 'hidden
           :focus-group 'horizontal
       (box :for (tab tabs)
            :key (car tab)
            :height '(lh 1) :padding '((lh 0) (ch 1))
            :role 'tab :tab-index 0
            :aria-selected (nth 2 tab)
            :hover-style (unless (nth 2 tab) (etaf-ncm--hover-surface))
            :help-echo (nth 1 tab)
            :background-color (if (nth 2 tab)
                                  (etaf-ncm-color :accent-soft)
                                (etaf-ncm-color :panel))
            :color (if (nth 2 tab) (etaf-ncm-color :accent) (etaf-ncm-color :muted))
            :font-weight (if (nth 2 tab) 'bold 'normal)
            :on-press (lambda ()
                        (pcase (car tab)
                          (:panel (funcall on-aside 'lyrics))
                          (library (funcall on-library library))))
         (text (expr (nth 1 tab))))))))

(etaf-define-component etaf-ncm--view-card
    (&key model tile title artist album cover liked projection rows queue-projection
          pane-list lyrics queue section playing elapsed duration error message
          selection list-keys list-direction on-list-focus on-press on-action
          queue-keys queue-direction on-jump
          on-toggle on-next on-previous on-like on-seek on-library on-aside on-cover)
  "Render the small-size player: identity, one content pane, switch, transport.
The card replaces the header, chip strip, panel and player bar a stacked
layout would draw, and keeps only what a small frame is read for: the track,
the lyric or the library, the pane switch and the transport.  One clear row
separates the cover band, the content and the pane switch, so the card never
reads as one dense block.  TILE drops the cover, the album line and the
progress line: at that size the track, the lyric and the three transport
controls are the whole interface.  PANE-LIST, LYRICS and QUEUE are reactive
sources; the three content panes stay mounted and only their visibility
changes, so a switch keeps their retained hosts.  SECTION is the library in
front, which decides whether the switch marks 收藏 or 推荐, and ON-LIBRARY
opens one of those libraries in this pane.  ERROR reveals MESSAGE over the
content, because the card has no banner row."
  :render
  (let ((content-rows (or rows 1)))
    (etaf-view
     (box :position 'absolute :left '(ch 0) :top '(lh 0)
          :width 'stretch :height 'stretch :z-index 1 :overflow 'hidden
          :background-color (etaf-ncm-color :bg)
          :padding (if tile
                       (list '(lh 1) (list 'ch etaf-ncm-layout-tile-pad-columns)
                             '(lh 1) (list 'ch etaf-ncm-layout-tile-pad-columns))
                     (list '(lh 1) (list 'ch etaf-ncm-layout-card-pad-columns)
                           '(lh 1) (list 'ch etaf-ncm-layout-card-pad-columns)))
       (flex :flex-direction 'column :width 'stretch :height 'stretch
             :gap '((lh 0) (px 0)) :min-height '(lh 0)
         (etaf-ncm--view-tile-head
          :if tile :title title :artist artist :liked liked :on-like on-like)
         (etaf-ncm--view-card-head
          :if (not tile) :title title :artist artist :album album :cover cover
          :liked liked :on-like on-like :on-cover on-cover)
         (box :width 'stretch :height '(lh 1) :flex-shrink 0)
         (box :position 'relative :width 'stretch :flex-grow 1 :flex-basis '(lh 0)
              :min-height '(lh 0) :overflow 'hidden
           (box :position 'absolute :left '(ch 0) :top '(lh 0)
                :width 'stretch :height 'stretch :overflow 'hidden
                :visibility (if (etaf-value pane-list) 'visible 'hidden)
             (etaf-ncm--view-list
              :model model :compact t :selection selection
              :keys list-keys :direction list-direction :on-focus on-list-focus
              :on-press on-press :on-action on-action))
           (box :position 'absolute :left '(ch 0) :top '(lh 0)
                :width 'stretch :height 'stretch :overflow 'hidden
                :visibility (if (etaf-value lyrics) 'visible 'hidden)
             (etaf-ncm--view-lyric-list :projection projection :rows content-rows))
           (box :position 'absolute :left '(ch 0) :top '(lh 0)
                :width 'stretch :height 'stretch :overflow 'hidden
                :visibility (if (etaf-value queue) 'visible 'hidden)
             (etaf-ncm--view-queue
              :bare t :projection queue-projection :rows content-rows
              :keys queue-keys :direction queue-direction :on-jump on-jump))
           (box :position 'absolute :z-index 3 :left '(ch 0) :top '(lh 0)
                :width 'stretch :height '(lh 2) :overflow 'hidden
                :visibility (if error 'visible 'hidden)
                :padding '((lh 0) (ch 1))
                :background-color (etaf-ncm-color :danger-bg)
                :color (etaf-ncm-color :danger)
             (box :height 'stretch :overflow 'hidden :wrap-mode 'word
               (text (expr (or (etaf-ncm--reactive-text message) ""))))))
         (box :width 'stretch :height '(lh 1) :flex-shrink 0)
         (etaf-ncm--view-card-tabs
          :if (not tile)
          :pane-list pane-list :section section
          :on-library on-library :on-aside on-aside)
         (box :if (not tile) :width 'stretch :height '(lh 1) :flex-shrink 0)
         (etaf-ncm--view-progress :if (not tile) :elapsed elapsed :duration duration
                                  :on-seek on-seek)
         (etaf-ncm--view-transport
          :compact t :repeat-control nil :playing playing
          :on-previous on-previous :on-toggle on-toggle :on-next on-next))))))

;;; ---------------------------------------------------------------------------
;;; The full-page now-playing view
;;; ---------------------------------------------------------------------------

(defconst etaf-ncm-now-bars 22
  "Spectral columns the now-playing page draws.")

(defconst etaf-ncm-now-bar-rows 4
  "Text rows one spectrum occupies.
A spacer row follows it, because block glyphs are taller than a text row and
would otherwise touch the progress line.")

(defconst etaf-ncm--now-content-max 54
  "Widest the page's track column grows, so a huge window stays a page.")

(defconst etaf-ncm--now-glyphs
  [?\s ?▁ ?▂ ?▃ ?▄ ?▅ ?▆ ?▇ ?█]
  "Eighth blocks the spectrum grows through, lowest first.")

(defun etaf-ncm--now-bars-text (levels rows &optional width)
  "Return LEVELS as ROWS lines of eighth-block bars, one gap column apart.
A level is a height from nothing to ROWS whole rows: each finished row is a
full block, and the row the level stops in shows its fraction, so silence
paints nothing instead of a full bar.

WIDTH fills the band: the bars are resampled to `(width + 1) / 2' of them, so
the meter runs from the elapsed time to the duration instead of stopping short
and leaving the right end empty."
  (let* ((count (if (and width (> width 1)) (max 1 (/ (1+ width) 2)) (length levels)))
         (levels (if (and (listp levels) (> (length levels) 0))
                     (cl-loop for index below count
                              collect (nth (min (1- (length levels))
                                                (floor (* index (length levels)) count))
                                           levels))
                   (make-list count 0)))
         (cells (mapcar (lambda (level)
                          ;; One eighth of a row at silence: the band keeps its
                          ;; place on the page instead of appearing when the
                          ;; music starts and pushing the words up.
                          (max 1 (round (* (max 0 (min 1 level)) rows 8))))
                        levels)))
    (mapconcat
     (lambda (row)
       (let ((from-bottom (- rows 1 row)))
         (mapconcat
          (lambda (cell)
            (let ((whole (/ cell 8))
                  (part (% cell 8)))
              (cond ((< from-bottom whole) "█")
                    ((= from-bottom whole)
                     ;; `aref' on the glyph vector returns a character
                     ;; code point, and `mapconcat' needs a string.
                     (if (> part 0)
                         (char-to-string (aref etaf-ncm--now-glyphs part))
                       " "))
                    (t " "))))
          cells " ")))
     (number-sequence 0 (1- rows)) "\n")))

(defconst etaf-ncm-now-modes '(auto immersive split)
  "The page designs: `auto' picks one per window, `immersive' is a poster with
the controls under it, `split' gives the picture and the text one half each.")

(defconst etaf-ncm-now-min-hero 8
  "Fewest rows the picture keeps on a stacked page.
The artwork is the page's subject; a block of words that grew until the picture
was a sliver read as a list with a picture behind it.  Eight rows is where the
cover still reads as a picture.")

(defconst etaf-ncm-now-bottom-margin 1
  "Rows kept clear under the page's content.
The list page keeps the same margin, so the two pages end the same way at any
size.  It is a margin, not a size: the parts decide how tall the page is and
this stays free under them.")

(defun etaf-ncm-now-geometry (columns rows char-width line-height &optional mode spectrum lyric-lines)
  "Return the page's cell geometry for a COLUMNS by ROWS region.
MODE is `auto', `immersive' or `split' (see `etaf-ncm-now-modes') and SPECTRUM,
when non-nil, is the bar text the page has to draw; without it the bars take no
rows, because a block of empty lines under the transport is what a stopped
player looked like.  A wide
window puts the text beside the picture; a narrow or short one stacks them.
The returned plist carries the picture band (`:hero-columns', `:hero-rows'),
the text block (`:panel-left', `:panel-top', `:panel-columns', `:panel-rows',
`:content-columns') and the square the sharp cover keeps (`:art-columns',
`:art-rows', `:art-left', `:art-top')."
  (let* ((columns (max 24 (or columns 0)))
         (rows (max 12 (or rows 0)))
         (char-width (max 1 (or char-width 1)))
         (line-height (max 1 (or line-height 1)))
         (mode (if (memq mode etaf-ncm-now-modes) mode 'auto))
         (wide (and (>= columns 96) (>= rows 22)))
         ;; `auto' splits whenever there is a wide window to split: the picture
         ;; on one side and the text on the other is the design that reads
         ;; best; a narrow page becomes a poster instead.
         ;; A wide page keeps one picture across the window and lays the text
         ;; on its right half, so the artwork runs behind the text instead of
         ;; stopping at a pane edge.
         ;; `auto' opens the split design, where the artwork and the text each
         ;; get a full half.  `immersive' is the poster: one picture across the
         ;; whole page with the text block floating over its faded side.
         (immersive (eq mode 'immersive))
         (half (round (/ columns 2.0)))
         (panel-columns (cond ((not wide) columns)
                              ;; The poster's block is only as wide as its text,
                              ;; so the artwork stays visible around it.
                              ;; The poster's block floats over the picture, so
                              ;; it takes a little over half the page: pressed to
                              ;; one edge it read as a pane with a picture behind
                              ;; it instead of a poster.
                              (immersive (max 26 (min (- columns 8)
                                                      (+ etaf-ncm--now-content-max 8))))
                              (t (- columns half))))
         (hero-columns (cond (immersive columns)
                             (wide half)
                             (t columns)))
         ;; A stacked page gives the controls a fixed slice and leaves the rest
         ;; to the picture: the block needs ten rows for its header, track,
         ;; progress and transport, and anything more is padding nobody reads.
         ;; A window too short for a stack of its own keeps the picture across
         ;; the whole page and floats one row of controls at the bottom, so the
         ;; artwork is as large as the space allows instead of the sliver a
         ;; three-row block would leave it.
         (tiny (and (not wide) (< rows 16)))
         ;; A stacked page shows both halves: the picture takes what the text
         ;; does not need, and the text never grows past its own parts.  Giving
         ;; the text a fixed slice and the rest to the picture left the picture
         ;; a sliver on a tall window, which reads as a dark band on top.
         ;; A stacked page gives the picture its share first, then the text
         ;; gets exactly the rows its own parts need: budgeting the text and
         ;; letting the layout round it off is what left a band of empty
         ;; surface under the transport.
         ;; The picture keeps its floor and the block takes the rest up to what
         ;; its own parts need: no share of the window, no percentage, so every
         ;; size gets the same rule and a tall window grows the words only until
         ;; the lyric cap instead of starving the artwork.
         (panel-max (- rows etaf-ncm-now-min-hero etaf-ncm-now-bottom-margin))
         ;; One query decides both the height and the parts.  Asking twice with
         ;; different row counts made them disagree: the budget was measured with
         ;; the bars in, then the parts were measured without them, so the block
         ;; kept five rows it never drew — blank lines that grew with the window.
         (text-parts (etaf-ncm-now-sections panel-max nil spectrum lyric-lines))
         (text-budget (max 6 (min panel-max (plist-get text-parts :rows))))
         ;; The block takes the share the text was budgeted, and its parts
         ;; centre inside it.  Sizing the block by the parts instead made a
         ;; short block disagree with itself: five rows reported that it held a
         ;; track, then refused to draw it, because a track asks for six.
         ;; Whatever the design, the content ends the same margin above the
         ;; bottom edge: the wide page gives that row up from its pane, the
         ;; stacked one from the picture.
         (panel-rows (cond (wide (- rows etaf-ncm-now-bottom-margin))
                           ;; A floating bar still needs the clear row above it
                           ;; and the transport under it.
                           (tiny 2)
                           (t text-budget)))
         ;; One clear row under the block, the same bottom margin the list page
         ;; keeps: two rows read as leftover space.
         (hero-rows (cond (tiny (- rows panel-rows))
                          ((or immersive wide) rows)
                          (t (- rows panel-rows etaf-ncm-now-bottom-margin))))
         (panel-top (cond (wide 0)
                          (tiny (1- rows))
                          (t (- rows panel-rows))))
         ;; `immersive' keeps the picture across the page but gives the sharp
         ;; cover only the free left side, so the text column beside it never
         ;; covers the artwork; `split' sizes the cover to its own pane.
         ;; The poster's text block floats over the picture, so it may only be
         ;; as tall as its parts need and never taller than fourteen rows: a
         ;; block that grew with the window covered the artwork and read as a
         ;; pane with a picture behind it instead of a poster.  On a small window
         ;; it drops the lyric: the picture is the page there, and words crowded
         ;; into the middle of it read as neither.
         (poster-small (or (< rows 26) (< columns 60)))

         (art-width (if immersive (- hero-columns panel-columns 8) hero-columns))
         (art-height (if (and immersive (not wide)) panel-top hero-rows))
         ;; Whole cells, one in from every edge of the band: the cover keeps a
         ;; margin that stays the same at any size, instead of a share of it.
         (art-pixels (round (* (min (- art-width 2)
                                    (/ (* (- art-height 2) line-height) char-width))
                             char-width)))
         ;; A poster on a small window leaves the rectangle empty so the cover
         ;; centres on the whole picture instead of landing in a corner.
         (art-columns (if poster-small 0
                        (max 6 (min (- art-width 4) (round (/ art-pixels char-width))))))
         (art-rows (if poster-small 0
                     (max 4 (min (- art-height 2) (round (/ art-pixels line-height)))))))
    (list :mode mode
          ;; The parts are measured from the block's own height, so the two can
          ;; never disagree about how many rows exist.
          ;; The parts are measured from the height the block actually paints,
          ;; so the two can never disagree about how many rows exist.  The
          ;; poster's block is the full height of the page now, and on a small
          ;; window it still drops the lyric.
          :sections (etaf-ncm-now-sections panel-rows
                                           (if (and immersive poster-small) 0 nil)
                                           spectrum lyric-lines)
          :floating (or immersive tiny)
          :stacked (not (or wide tiny))
          :hero-columns hero-columns :hero-rows (max 8 hero-rows)
          ;; The poster's block keeps a margin on the right: pressed against
          ;; the edge it reads as a panel bolted on rather than floating over
          ;; the picture.
          ;; The poster's block meets the right edge: a gap there read as a
          ;; pane that had not finished drawing.
          :panel-left (cond (immersive (- columns panel-columns))
                            (wide (- columns half))
                            (t 0))
          ;; The poster's block keeps the right of the page from edge to edge,
          ;; as the split design does: a floating block left a band of picture
          ;; above and below it, and at any size that read as a gap in the pane
          ;; rather than a design.
          :panel-top (if immersive 0 panel-top)
          :panel-columns panel-columns
          :panel-rows (max 1 (if immersive rows panel-rows))
          :content-columns (max 16 (min etaf-ncm--now-content-max
                                        (- panel-columns 4)))
          :art-columns art-columns :art-rows art-rows
          :art-left (max 1 (round (/ (- art-width art-columns) 2)))
          :art-top (max 0 (round (/ (- art-height art-rows) 2)))
          :fade (if (and wide (not immersive)) 'right 'right))))

(defun etaf-ncm-now-sections (rows &optional max-lyrics spectrum lyric-lines)
  "Return the playing page's parts for a window ROWS tall.
MAX-LYRICS caps the lyric block; zero drops it, which is what a poster on a
small window wants: the picture, the track and the controls, without words
crowded into the middle.  LYRIC-LINES answers whether the song has words at all.
SPECTRUM is accepted for callers that still measure with it and does not change
the parts: the meter keeps its rows from the start, so the words are never laid
out over its place and then pushed up.

The page adds a part only at the height where it reads: a short window is the
poster and one row of transport buttons, and each further part — the track, the
artist, the progress line, the spectrum and the lyric — appears at its own
height.  `:rows' is the block all of them occupy, so the page never claims rows
the window does not have."
  (let* ((header (>= rows 22))
         ;; A page tall enough for a line of text names the song: the track is
         ;; the one part a reader looks for, so it comes before the header and
         ;; the artist, not after them.
         (title (if (>= rows 6) 1 0))
         (artist (>= rows 14))
         ;; The progress line comes before the lyric: it tells a reader where the
         ;; song is, which the words alone cannot.  A block of seven rows holds
         ;; the track, the progress and the transport.
         (progress (>= rows 7))
         ;; The transport is one row in a compact bar and two in a full one, and
         ;; the page budgets what it draws.  Counting one row for a two-row bar
         ;; left a row of empty surface under the buttons.
         (transport-rows (if (>= rows 22) 2 1))
         ;; The bars claim rows only when there is a spectrum to draw into them;
         ;; the value stays the row count, because the block adds it up.
         ;; The meter keeps its rows from the start.  Taking them only once the
         ;; first sample arrived made the page lay the words out over the meter's
         ;; place and then shove them up when the music began.
         (_spectrum spectrum)
         (bars (when (and (>= rows 28) etaf-ncm-now-bar-rows)
                 etaf-ncm-now-bar-rows))
         ;; One clear row above the block, then each part.  The row carrying the
         ;; way back to the player is always drawn, so it is always budgeted;
         ;; only the "正在播放" label beside it waits for a taller page.  A second
         ;; row below the block only spent a line the lyric could have used.
         (fixed (+ 1                    ;; the clear row above the block
                    (if header 2 0)     ;; the way back, and a clear row under it
                    title
                    (if artist 1 0)
                    ;; The progress line, its spacer and the transport.
                    (if progress (+ 2 transport-rows) 1)
                    (if bars (+ bars 1) 0)))
         ;; ROWS is what the block may use, so the parts must never claim more
         ;; than that — and `:rows' is exactly what they claim, which is what
         ;; lets the page end one clear row above the bottom edge instead of
         ;; leaving rows it never fills.  Two lines already read as a lyric: the
         ;; one being sung and the one before it.
         (spare (- rows fixed))
         (room (if (and max-lyrics (<= max-lyrics 0)) 0 spare))
         ;; A song with no words leaves no block; a song with words takes every
         ;; row the page has for them.  LYRIC-LINES only answers "are there
         ;; words": it is the projection of the visible window, not the length of
         ;; the song, so using it as a cap showed ten lines in a fifty-row page.
         (room (if (and lyric-lines (<= lyric-lines 0)) 0 room))
         (lyrics (cond ((< room 2) 0)
                       (max-lyrics (min room max-lyrics))
                       (t room))))
    (list :header header :title title :artist artist :progress progress
          :bars bars :lyrics lyrics
          :rows (+ fixed lyrics))))


(defun etaf-ncm--view-now-column
    (title artist album spectrum accent panel-color surface-color
           playing liked elapsed duration projection content sections
           on-back on-toggle on-next on-previous on-like on-seek)
  "Build the inner text, lyric, visualizer and transport column for now-playing."
  (let ((bars (plist-get sections :bars))
        (lyrics (plist-get sections :lyrics)))
    (etaf-view
     (flex :flex-direction 'column :width (list 'ch content)
           :height 'stretch :overflow 'hidden
       (box :position 'relative :height '(lh 1) :width 'stretch
            :flex-shrink 0
         (box :position 'absolute :left '(ch 0) :top '(lh 0)
              :width '(ch 7) :height '(lh 1)
              :color (etaf-ncm-color :dim)
              :ref 'ncm-now-back :role 'button :tab-index 0
              :aria-label "返回播放器" :help-echo "返回播放器 (Esc / o)"
              :on-press on-back :on-dismiss on-back
           (text (expr "← 返回")))
         (box :if (plist-get sections :header)
              :height '(lh 1) :width 'stretch :text-align 'center
              :color (etaf-ncm-color :muted)
           (text (expr "正在播放"))))
       (flex :if (plist-get sections :header) :height '(lh 1) :flex-shrink 0)
       (box :if (plist-get sections :title)
            :height (list 'lh (plist-get sections :title))
            :flex-shrink 0
            :width 'stretch :color (etaf-ncm-color :ink)
            :text-align 'center
            :font-weight 'bold :overflow 'hidden :ref 'ncm-now-title
         (text (expr (or (etaf-ncm--reactive-text title) "未在播放"))))
       (box :if (plist-get sections :artist)
            :height '(lh 1) :flex-shrink 0 :width 'stretch :text-align 'center
            :color (etaf-ncm-color :muted) :overflow 'hidden
            :ref 'ncm-now-source
         (text (expr (string-trim
                      (concat (or (etaf-ncm--reactive-text artist) "")
                              " · "
                              (or (etaf-ncm--reactive-text album) ""))
                      " ·"))))
       (flex :if (> lyrics 1) :height (list 'lh lyrics) :flex-grow 1
             :width 'stretch :overflow 'hidden
         (etaf-ncm--view-lyric-list :projection projection :rows lyrics
                                    :columns content))
       (flex :if bars :height (list 'lh bars) :width 'stretch :flex-shrink 0
             :color accent :overflow 'hidden
         (etaf-canvas
          :if (etaf-ncm--visualizer-gpu-p)
          :columns content :rows bars
          :corner-radius 0 :background surface-color
          :fps 60
          :on-frame (etaf-ncm--visualizer-make-on-frame
                     spectrum playing accent surface-color))
         (text :if (not (etaf-ncm--visualizer-gpu-p))
               :ref 'ncm-now-bars
               (expr (etaf-ncm--now-bars-text
                      (etaf-ncm--reactive-text spectrum) bars content))))
       (flex :if bars :height '(lh 1))
       (flex :if (plist-get sections :progress) :height '(lh 1) :flex-shrink 0)
       (etaf-ncm--view-progress :visible (plist-get sections :progress)
                                :prefix "ncm-now" :track-color panel-color
                                :elapsed elapsed :duration duration
                                :on-seek on-seek)
       (etaf-ncm--view-transport :compact (plist-get sections :compact)
                                 :playing playing :repeat nil :liked liked
                                 :on-previous on-previous :on-toggle on-toggle
                                 :on-next on-next :on-repeat #'ignore
                                 :on-like on-like)))))

(etaf-define-component etaf-ncm--view-now
    (&key title artist album cover hero spectrum accent panel playing liked
          elapsed duration projection geometry sections
          on-back on-toggle on-next on-previous on-like on-seek)
  "Render the whole window as the playing song.
GEOMETRY comes from `etaf-ncm-now-geometry' and SECTIONS from
`etaf-ncm-now-sections'."
  :render
  (let* ((_ cover)
         (panel-color panel)
         (surface-color (etaf-ncm--now-surface accent panel-color))
         (stacked (plist-get geometry :stacked))
         (hero-columns (plist-get geometry :hero-columns))
         (hero-rows (plist-get geometry :hero-rows))
         (panel-rows (plist-get geometry :panel-rows))
         (content (plist-get geometry :content-columns))
         (immersive (eq (plist-get geometry :mode) 'immersive))
         (floating (or immersive (plist-get geometry :floating)))
         (picture (and (stringp hero) (not (string-empty-p hero)) hero))
         (band
          (etaf-view
           (flex :width (list 'ch hero-columns)
                 :height (list 'lh hero-rows) :flex-shrink 0
                 :overflow 'hidden :bgcolor panel-color
             (image :if picture :src picture
                    :columns hero-columns :rows hero-rows))))
         (column
          (etaf-ncm--view-now-column
           title artist album spectrum accent panel-color surface-color
           playing liked elapsed duration projection content sections
           on-back on-toggle on-next on-previous on-like on-seek))
         (panel-node
          (etaf-view
           (flex :flex-direction 'column
                 :position (if floating 'absolute 'static)
                 :left (when floating (list 'ch (plist-get geometry :panel-left)))
                 :top (when floating (list 'lh (plist-get geometry :panel-top)))
                 :width (list 'ch (plist-get geometry :panel-columns))
                 :height (list 'lh panel-rows)
                 :flex-grow (if floating 0 1)
                 :flex-basis '(px 0)
                 :flex-shrink 0 :min-width '(px 0)
                 :overflow 'hidden :align-items 'center
                 :gap '((lh 0) (px 3))
                 :padding '((lh 1) (ch 0) (lh 0) (ch 0))
                 :bgcolor surface-color
             (expr column)))))
    (etaf-view
     (flex :ref 'ncm-now
           :flex-direction (if stacked 'column 'row)
           :width 'stretch
           :height (list 'lh (if stacked
                                 (+ hero-rows panel-rows etaf-ncm-now-bottom-margin)
                               (max hero-rows panel-rows)))
           :bgcolor surface-color
           :role 'dialog :aria-label "正在播放"
           :tab-index 0 :on-dismiss on-back
       (expr band)
       (expr panel-node)))))

(provide 'etaf-ncm-views-now)
;;; etaf-ncm-views-now.el ends here
