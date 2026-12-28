;;; ebox-paint-backdrop.el --- Borders, shapes, splicing, and backdrop filters -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Pixel-exact part splicing, terminal and graphical border painting, rounded
;; and sub-line SVG background shapes, transparent overlay backgrounds, and
;; `:backdrop-filter' face and image dimming.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-image)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)

;;;; Part width and splicing

(defun ebox--part-width (string)
  "Return the pixel width of composed part STRING."
  (or (gethash string ebox--part-widths)
      (puthash string (nth 1 (ebox--px-cut string most-positive-fixnum 0 0))
               ebox--part-widths)))

(defun ebox--sized-substring (string from to width)
  "Return STRING from FROM to TO, recording its WIDTH pixels."
  (let ((part (substring string from to)))
    (puthash part width ebox--part-widths)
    part))

(defun ebox--split-parts (parts x)
  "Split the composed strings PARTS at pixel X; return (LEFT . RIGHT).
Only a string straddling X is cut; other strings stay shared.  LEFT is
padded with a space when PARTS end before X."
  (let ((px 0) (left nil) (rest parts) (done nil))
    (while (and rest (not done))
      (let* ((string (car rest)) (w (ebox--part-width string)))
        (cond
         ((>= px x) (setq done t))
         ((<= (+ px w) x) (push string left) (setq px (+ px w) rest (cdr rest)))
         (t
          (pcase-let* ((at (- x px))
                       (`(,pos ,upx ,next ,uw) (ebox--px-cut string at 0 0))
                       (len (length string))
                       (right (cdr rest)))
            (when (> pos 0)
              (push (ebox--sized-substring string 0 pos upx) left))
            (when (< upx at)
              (push (ebox--unit-space (- at upx) string pos) left))
            (cond
             ((>= pos len))
             (next
              (when (< next len)
                (push (ebox--sized-substring string next len (- w upx uw)) right))
              (push (ebox--unit-space (- (+ upx uw) at) string pos (- at upx)) right))
             (t (push (ebox--sized-substring string pos len (- w upx)) right)))
            (setq rest right done t))))))
    (when (and (not done) (< px x))
      (push (ebox--space (- x px) nil) left))
    (cons (nreverse left) rest)))

(defun ebox--splice-parts (parts x segment width)
  "Replace pixels X..X+WIDTH of the composed strings PARTS with SEGMENT.
SEGMENT is a list of composed strings; return the new list."
  (let* ((head (ebox--split-parts parts x))
         (tail (ebox--split-parts (cdr head) width)))
    (nconc (car head) (append segment (cdr tail)))))

;;;; Border helpers

(defsubst ebox--parent-padface (node)
  "Return the face of the area around NODE's border box."
  (let ((parent (ebox-node-parent node)))
    (and parent (ebox-cs-padface (ebox-node-cs parent)))))

(defun ebox--paint-frame ()
  "Return the frame targeted by the active layout or paint pass."
  (or (ebox--ctx-measure-frame)
      (let ((buf (or (ebox--ctx-measure-buffer) (current-buffer))))
        (window-frame (or (get-buffer-window buf t) (selected-window))))))

(defvar ebox--rule-char-single-width 'unknown
  "Cached non-nil when box-drawing rule char `─' occupies one terminal cell.")

(defun ebox--text-border-rules-p ()
  "Return non-nil when the active display is a text frame with 1-cell rules."
  (and (ebox--text-display-p)
       (if (eq ebox--rule-char-single-width 'unknown)
           (setq ebox--rule-char-single-width (= 1 (string-width "─")))
         ebox--rule-char-single-width)))

(defun ebox--text-border-face (color bg)
  "Return a face painting COLOR as text on background BG."
  (let ((fg (if (eq color 'default)
                (face-foreground 'default (ebox--paint-frame) t)
              color)))
    (if bg (list :foreground fg :background bg) (list :foreground fg))))

(defconst ebox--border-side-cache-limit 512
  "Maximum cached vertical border strings retained per session.")

(defvar ebox--border-side-cache (make-hash-table :test 'equal)
  "Cached immutable vertical border strings keyed by display, width and style.")

(defun ebox--border-side (width color side bgface)
  "Return a WIDTH-cell vertical border on SIDE painted with COLOR.
A graphical frame fills the cells; a text frame draws one rule on the outer
edge over the background of BGFACE.  Side border cells carry `ebox-border' so
hover decoration preserves their border paint instead of erasing it."
  (let* ((rules (ebox--text-border-rules-p))
         (bg (and rules (ebox--face-background bgface)))
         (fg (if (and rules (eq color 'default))
                 (face-foreground 'default (ebox--paint-frame) t)
               color))
         (key (if rules
                  (list 'rules width fg side bg)
                (list (ebox--text-display-p) width color))))
    (or (gethash key ebox--border-side-cache)
        (let ((cell
               (if (not rules)
                   (ebox--space width (ebox--border-face color))
                 (let* ((face (if bg (list :foreground fg :background bg)
                                (list :foreground fg)))
                        (rule (propertize "│" 'face face))
                        (pad (ebox--space
                              (max 0 (1- width))
                              (and bg (ebox--intern-face (list :background bg))))))
                   (if (eq side 'left) (concat rule pad) (concat pad rule))))))
          (when (> (length cell) 0)
            (setq cell (copy-sequence cell))
            (put-text-property 0 (length cell) 'ebox-border t cell)
            (puthash cell width ebox--part-widths))
          (when (>= (hash-table-count ebox--border-side-cache)
                    ebox--border-side-cache-limit)
            (clrhash ebox--border-side-cache))
          (puthash key cell ebox--border-side-cache)))))

(defun ebox--merge-face-attr (face key value)
  "Return FACE carrying border attribute KEY VALUE without mutating FACE."
  (ebox--intern-face
   (cond
    ((null face) (list key value))
    ((keywordp (car-safe face))
     (plist-put (copy-sequence face) key value))
    ((listp face)
     (cons (list key value) face))
    (t (list (list key value) face)))))

(defun ebox--add-border-mouse-face (string pos next key value)
  "Merge border attribute KEY VALUE onto `mouse-face' runs in STRING[POS..NEXT]."
  (let ((mpos pos))
    (while (< mpos next)
      (let* ((mnext (or (next-single-property-change mpos 'mouse-face string next) next))
             (mf (get-text-property mpos 'mouse-face string)))
        (when mf
          (put-text-property mpos mnext 'mouse-face
                             (ebox--merge-face-attr mf key value)
                             string))
        (setq mpos mnext)))))

(defun ebox--add-border-face (string key value)
  "Apply border attribute KEY VALUE to STRING's `face' and `mouse-face' runs.
Skips `ebox-kitty-image' cells so underline border colors cannot collide with
Kitty placement ID encoding or slash across terminal image pixels."
  (let ((len (length string))
        (pos 0))
    (while (< pos len)
      (let ((next (or (next-single-property-change pos 'ebox-kitty-image string len) len)))
        (unless (get-text-property pos 'ebox-kitty-image string)
          (add-face-text-property pos next (list key value) t string)
          (ebox--add-border-mouse-face string pos next key value))
        (setq pos next)))))

(defun ebox--text-frame-ink-p (line)
  "Return non-nil when LINE holds only blanks and vertical border rules."
  (and (not (text-property-not-all 0 (length line) 'ebox-kitty-image nil line))
       (not (string-match-p "[^│ \t]" (substring-no-properties line)))))

(defun ebox--text-frame-row (node geo top)
  "Return box-drawing text for NODE's blank top or bottom border row."
  (let* ((cs (ebox-node-cs node))
         (bw (ebox-geo-bw geo))
         (bl (ebox-geo-bl geo))
         (br (ebox-geo-br geo))
         (inner (- bw bl br))
         (color (if top (ebox-cs-btc cs) (ebox-cs-bbc cs)))
         (bg (ebox--face-background (ebox--parent-padface node)))
         (face (ebox--text-border-face color bg))
         parts)
    (when (>= inner 0)
      (when (> bl 0)
        (push (propertize (if top "┌" "└") 'face
                          (ebox--text-border-face (ebox-cs-blc cs) bg))
              parts)
        (when (> bl 1)
          (push (propertize (make-string (1- bl) ?─) 'face face) parts)))
      (when (> inner 0)
        (push (propertize (make-string inner ?─) 'face face) parts))
      (when (> br 0)
        (when (> br 1)
          (push (propertize (make-string (1- br) ?─) 'face face) parts))
        (push (propertize (if top "┐" "┘") 'face
                          (ebox--text-border-face (ebox-cs-brc cs) bg))
              parts))
      (let ((line (apply #'concat (nreverse parts))))
        (puthash line bw ebox--part-widths)
        line))))

(defun ebox--rule-padface (node padface)
  "Return the face under NODE's side border, given NODE's own PADFACE."
  (if (ebox--text-border-rules-p)
      (ebox--parent-padface node)
    (or padface (ebox--parent-padface node))))

;;;; Background shapes and rounded/sub-line SVG borders

(defconst ebox--shape-cache-limit 256
  "Maximum cached background shape image strings retained per session.")

(defvar ebox--shape-cache (make-hash-table :test 'equal)
  "Background shape image strings keyed by their drawing parameters.")

(defun ebox--shape-cache-put (key value)
  "Store KEY -> VALUE in `ebox--shape-cache', bounding cache growth."
  (when (>= (hash-table-count ebox--shape-cache) ebox--shape-cache-limit)
    (clrhash ebox--shape-cache))
  (puthash key value ebox--shape-cache))

(defun ebox--svg-color (color frame &optional fallback)
  "Return COLOR normalized as `#RRGGBB' for SVG attributes on FRAME."
  (cond
   ((and (stringp color)
         (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color))
    color)
   ((stringp color)
    (let ((rgb (or (color-values color frame)
                   (ebox--backdrop-filter-components color))))
      (if (and (proper-list-p rgb) (= 3 (length rgb)))
          (format "#%02x%02x%02x"
                  (ash (nth 0 rgb) -8)
                  (ash (nth 1 rgb) -8)
                  (ash (nth 2 rgb) -8))
        (or fallback "none"))))
   (t (or fallback "none"))))

(defun ebox--ancestor-bg (node)
  "Return nearest painted ancestor background color for NODE, or frame default."
  (let ((p (ebox-node-parent node)) (bg nil))
    (while (and p (null bg))
      (setq bg (ebox-cs-bg (ebox-node-cs p))
            p (ebox-node-parent p)))
    (or bg (face-background 'default (ebox--paint-frame) t))))

(defun ebox--shape-image (width x0 x1 top bottom radius inside outside)
  "Return a one-glyph string WIDTH pixels wide and one line tall.
It paints OUTSIDE and over it an INSIDE rectangle from X0 to X1 and TOP to
BOTTOM pixels, with corners of RADIUS pixels."
  (let* ((frame (ebox--paint-frame))
         (metrics (ebox--frame-metrics frame))
         (in-c (ebox--svg-color inside frame))
         (out-c (ebox--svg-color outside frame))
         (key (list width x0 x1 top bottom radius in-c out-c metrics)))
    (or (gethash key ebox--shape-cache)
        (let* ((height (nth 1 metrics))
               (r (max 0 (min radius (/ (- bottom top) 2) (/ (- x1 x0) 2))))
               (svg (format
                     (concat "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'>"
                             "<rect width='%d' height='%d' fill='%s'/>"
                             "<rect x='%d' y='%d' width='%d' height='%d' rx='%d' fill='%s'/>"
                             "</svg>")
                     width height width height out-c
                     x0 top (- x1 x0) (- bottom top) r in-c))
               (image (create-image svg 'svg t :ascent (nth 2 metrics)
                                    :scale 1 :margin 0)))
          (ebox--shape-cache-put
           key (propertize " " 'display (list (list 'slice 0 0 width height) image)))))))

(defun ebox--shape (node geo bi)
  "Return NODE's background shape on border-box line BI, or nil.
The value is (TOP BOTTOM RADIUS INSIDE OUTSIDE) in pixels relative to the
line's top when the shape does not simply fill the line."
  (let ((cs (ebox-node-cs node))
        (frame (ebox--paint-frame)))
    (when (and (ebox-cs-padface cs) (not noninteractive) (display-graphic-p frame))
      (let* ((radius (min (or (ebox--px (ebox--cv cs 'ebox/border-radius) cs nil) 0)
                          (ebox--line-px)))
             (it (ebox--pad-inset (ebox-cs-pt cs) (ebox-geo-pt geo)))
             (ib (ebox--pad-inset (ebox-cs-pb cs) (ebox-geo-pb geo)))
             (lh (ebox--line-px))
             (top (- it (* bi lh)))
             (bottom (- (* (ebox-geo-bh geo) lh) ib (* bi lh))))
        (when (and (or (> radius 1) (> it 0) (> ib 0))
                   (or (> top (- radius)) (< bottom (+ lh radius)))
                   (ebox--frame-metrics frame)
                   (image-type-available-p 'svg))
          (let ((inside (ebox-cs-bg cs))
                (outside (ebox--ancestor-bg node)))
            (unless (equal inside outside)
              (list top bottom (if (> radius 1) radius 0) inside outside))))))))

(defun ebox--shape-end (shape left width padface)
  "Return the strings of WIDTH pixels of side padding under SHAPE.
LEFT selects the left side, whose outer end comes first."
  (pcase-let* ((`(,top ,bottom ,radius ,inside ,outside) shape)
               (r (min radius width)))
    (if (or (< r 2) (and (<= top (- radius)) (>= bottom (+ (ebox--line-px) radius))))
        (list (ebox--space width padface))
      (let ((corner (if left
                        (ebox--shape-image r 0 (* 4 radius) top bottom radius inside outside)
                      (ebox--shape-image r (- r (* 4 radius)) r top bottom radius
                                         inside outside)))
            (rest (ebox--space (- width r) padface)))
        (if left (list corner rest) (list rest corner))))))

(defun ebox--outline-slice (width offset box-width box-height y radius inside outside stroke)
  "Paint a rounded one-pixel outline in a WIDTH-pixel line slice.
OFFSET and Y locate the slice within the box."
  (let* ((frame (ebox--paint-frame))
         (metrics (ebox--frame-metrics frame))
         (in-c (ebox--svg-color inside frame))
         (out-c (ebox--svg-color outside frame))
         (st-c (ebox--svg-color stroke frame))
         (key (list 'outline width offset box-width box-height y radius
                    in-c out-c st-c metrics)))
    (or (gethash key ebox--shape-cache)
        (let* ((height (nth 1 metrics))
               (svg (format
                     (concat "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'>"
                             "<rect width='%d' height='%d' fill='%s'/>"
                             "<rect x='%.3f' y='%.3f' width='%.3f' height='%.3f' rx='%.3f'"
                             " fill='%s' stroke='%s' stroke-width='1'/></svg>")
                     width height width height out-c
                     (- 0.5 offset) (- 0.5 y) (1- box-width) (1- box-height)
                     (max 0 (- radius 0.5)) in-c st-c))
               (image (create-image svg 'svg t :ascent (nth 2 metrics)
                                    :scale 1 :margin 0)))
          (ebox--shape-cache-put
           key (propertize " " 'display (list (list 'slice 0 0 width height) image)))))))

(defun ebox--background-cells-p (text)
  "Return non-nil when TEXT contains only padding cells, not text or media ink."
  (and (string-match-p "\\`[ \t]*\\'" text)
       (let ((position 0) (plain t))
         (while (and plain (< position (length text)))
           (let ((display (get-text-property position 'display text)))
             (setq plain (or (null display) (eq (car-safe display) 'space))))
           (setq position (next-single-property-change position 'display text (length text))))
         plain)))

(defun ebox--rounded-outline-parts (node geo bi parts)
  "Round a complete 1px solid frame on its first or last line, or return nil."
  (let* ((cs (ebox-node-cs node))
         (frame (ebox--paint-frame))
         (color (ebox-cs-blc cs))
         (radius (or (ebox--px (ebox--cv cs 'ebox/border-radius) cs nil) 0)))
    (when (and (> radius 1) color (ebox-cs-btop cs) (ebox-cs-bbot cs)
               (= (ebox-geo-bl geo) 1) (= (ebox-geo-br geo) 1)
               (equal color (ebox-cs-brc cs)) (equal color (ebox-cs-btc cs))
               (equal color (ebox-cs-bbc cs))
               (not noninteractive) (display-graphic-p frame)
               (image-type-available-p 'svg) (ebox--frame-metrics frame))
      (let* ((line (ebox--join-fresh parts))
             (width (ebox-geo-bw geo))
             (lh (ebox--line-px))
             (height (* (ebox-geo-bh geo) lh))
             (r (max 1 (floor (min radius lh (/ width 2) (/ height 2)))))
             (left-cut (ebox--px-cut line r 0 0))
             (right-cut (ebox--px-cut line (- width r) 0 0)))
        (when (and (> r 1)
                   (ebox--background-cells-p
                    (substring line 0 (or (nth 2 left-cut) (car left-cut))))
                   (ebox--background-cells-p (substring line (car right-cut))))
          (let* ((middle (copy-sequence
                          (car (ebox--split-at (ebox--cut-right line r left-cut)
                                               (- width (* 2 r))))))
                 (base (or (ebox-cs-bg cs) (face-background 'default frame t)))
                 (outside (or (ebox--face-background (ebox--parent-padface node))
                              (face-background 'default frame t)))
                 (left-bg (or (and (> (length middle) 0)
                                   (ebox--face-background (get-text-property 0 'face middle)))
                              base))
                 (right-bg (or (and (> (length middle) 0)
                                    (ebox--face-background
                                     (get-text-property (1- (length middle)) 'face middle)))
                               base))
                 (stroke (if (eq color 'default) (face-foreground 'default frame t) color)))
            (when (= bi 0)
              (ebox--add-border-face middle :overline stroke))
            (when (= bi (1- (ebox-geo-bh geo)))
              (ebox--add-border-face middle :underline (list :position t :color stroke)))
            (puthash middle (- width (* 2 r)) ebox--part-widths)
            (list (ebox--outline-slice r 0 width height (* bi lh) r left-bg outside stroke)
                  middle
                  (ebox--outline-slice r (- width r) width height (* bi lh) r
                                       right-bg outside stroke))))))))

(defun ebox--subline-round-svg (cs geo width lh outside inside top y0 y1 radius blc)
  "Build SVG markup for a rounded uniform 1px sub-line border slice."
  (let* ((top-in (if (> (ebox-geo-pt geo) 0)
                     (ebox--pad-inset (ebox-cs-pt cs) (ebox-geo-pt geo))
                   0))
         (bot-in (if (> (ebox-geo-pb geo) 0)
                     (ebox--pad-inset (ebox-cs-pb cs) (ebox-geo-pb geo))
                   0))
         (top-off (if (> top-in 0) (max 0 (- top-in (if (ebox-cs-btop cs) 1 0))) 0))
         (bot-off (if (> bot-in 0) (max 0 (- bot-in (if (ebox-cs-bbot cs) 1 0))) 0))
         (total-h (max 2 (- (* (ebox-geo-bh geo) lh) top-off bot-off)))
         (box-y (if top y0 (- lh (- total-h (- lh y1)))))
         (r (max 0 (min radius (- y1 y0) (/ (1- total-h) 2.0) (/ (1- width) 2.0)))))
    (format
     (concat "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'>"
             "<rect width='%d' height='%d' fill='%s'/>"
             "<rect x='0.5' y='%.3f' width='%.3f' height='%.3f' rx='%.3f'"
             " fill='%s' stroke='%s' stroke-width='1'/></svg>")
     width lh width lh outside
     (+ box-y 0.5) (float (max 0 (1- width))) (float (max 0 (1- total-h)))
     (max 0.0 (- r 0.5)) inside blc)))

(defun ebox--subline-rect-svg (width lh outside inside y0 y1 btop bbot bl br btc bbc blc brc)
  "Build SVG markup for a rectangular sub-line border slice."
  (concat
   (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'>" width lh)
   (format "<rect width='%d' height='%d' fill='%s'/>" width lh outside)
   (unless (equal inside outside)
     (format "<rect x='0' y='%d' width='%d' height='%d' fill='%s'/>"
             y0 width (- y1 y0) inside))
   (when (and (> bl 0) blc)
     (format "<rect x='0' y='%d' width='%d' height='%d' fill='%s'/>"
             y0 bl (- y1 y0) blc))
   (when (and (> br 0) brc)
     (format "<rect x='%d' y='%d' width='%d' height='%d' fill='%s'/>"
             (- width br) y0 br (- y1 y0) brc))
   (when (and btop btc)
     (format "<rect x='0' y='%d' width='%d' height='1' fill='%s'/>"
             y0 width btc))
   (when (and bbot bbc)
     (format "<rect x='0' y='%d' width='%d' height='1' fill='%s'/>"
             (1- y1) width bbc))
   "</svg>"))

(defun ebox--subline-border-row (node geo bi top bottom it ib)
  "Return a single cached SVG slice for a bordered sub-line padding row, or nil."
  (let* ((cs (ebox-node-cs node))
         (frame (ebox--paint-frame))
         (metrics (and (not noninteractive) (display-graphic-p frame)
                       (image-type-available-p 'svg)
                       (ebox--frame-metrics frame))))
    (when (and metrics (or (and top (> it 0)) (and bottom (> ib 0))))
      (let* ((width (ebox-geo-bw geo))
             (lh (nth 1 metrics))
             (ascent (nth 2 metrics))
             (outside (ebox--svg-color (ebox--ancestor-bg node) frame "#000000"))
             (inside (ebox--svg-color (or (ebox-cs-bg cs) outside) frame outside))
             (btop (and top (ebox-cs-btop cs)))
             (bbot (and bottom (ebox-cs-bbot cs)))
             (bl (ebox-geo-bl geo))
             (br (ebox-geo-br geo))
             (fg (ebox--svg-color (face-foreground 'default frame t) frame "#ffffff"))
             (btc (and (ebox-cs-btc cs)
                       (if (eq (ebox-cs-btc cs) 'default) fg
                         (ebox--svg-color (ebox-cs-btc cs) frame fg))))
             (bbc (and (ebox-cs-bbc cs)
                       (if (eq (ebox-cs-bbc cs) 'default) fg
                         (ebox--svg-color (ebox-cs-bbc cs) frame fg))))
             (blc (and (ebox-cs-blc cs)
                       (if (eq (ebox-cs-blc cs) 'default) fg
                         (ebox--svg-color (ebox-cs-blc cs) frame fg))))
             (brc (and (ebox-cs-brc cs)
                       (if (eq (ebox-cs-brc cs) 'default) fg
                         (ebox--svg-color (ebox-cs-brc cs) frame fg))))
             (y0 (if top (max 0 (- it (if btop 1 0))) 0))
             (y1 (if bottom (min lh (+ (- lh ib) (if bbot 1 0))) lh))
             (radius (min (or (ebox--px (ebox--cv cs 'ebox/border-radius) cs nil) 0) lh))
             (uniform-round
              (and (> radius 1) blc (= bl 1) (= br 1)
                   (or (not btop) (equal btc blc))
                   (or (not bbot) (equal bbc blc))
                   (equal brc blc)))
             (key (list 'subline-border width lh ascent outside inside
                        y0 y1 btop bbot bl br btc bbc blc brc
                        (and uniform-round radius) bi (ebox-geo-bh geo))))
        (when (and (> width 0) (> y1 y0))
          (or (gethash key ebox--shape-cache)
              (let* ((svg (if uniform-round
                              (ebox--subline-round-svg
                               cs geo width lh outside inside top y0 y1 radius blc)
                            (ebox--subline-rect-svg
                             width lh outside inside y0 y1 btop bbot bl br
                             btc bbc blc brc)))
                     (img (create-image svg 'svg t :ascent ascent :scale 1 :margin 0))
                     (str (propertize " " 'display (list (list 'slice 0 0 width lh) img))))
                (puthash str width ebox--part-widths)
                (ebox--shape-cache-put key str))))))))

;;;; Transparent backgrounds and `:backdrop-filter'

(defun ebox--over-backgrounds (segment under)
  "Return SEGMENT with UNDER's backgrounds behind its transparent pixels."
  (let ((out nil))
    (dolist (string under)
      (let* ((split (ebox--split-parts segment (ebox--part-width string)))
             (bg (and (> (length string) 0)
                      (ebox--face-background (get-text-property 0 'face string)))))
        (setq segment (cdr split))
        (dolist (piece (car split))
          (if (not bg)
              (push piece out)
            (let ((piece (copy-sequence piece)))
              (add-face-text-property 0 (length piece) (list :background bg) t piece)
              (push piece out))))))
    (nreverse (nconc (nreverse segment) out))))

(defconst ebox--backdrop-filter-cache-limit 2048
  "Most dimmed faces a session remembers.")

(defvar ebox--backdrop-filter-faces (make-hash-table :test 'equal)
  "Dimmed faces keyed by (FACE FILTER FOREGROUND BACKGROUND).")

(defvar-local ebox--canvas-remap-entry nil
  "The `face-remapping-alist' spec entry owned by Ebox's canvas sync, or nil.")

(defun ebox--base-default-remap (buffer)
  "Return BUFFER's `default' face remapping excluding Ebox's own canvas cookie."
  (let ((remap (cdr (assq 'default (buffer-local-value 'face-remapping-alist buffer))))
        (owned (buffer-local-value 'ebox--canvas-remap-entry buffer)))
    (if (and owned (memq owned remap))
        (remq owned remap)
      remap)))

(defun ebox--backdrop-filter-default (attribute)
  "Return the frame default color for ATTRIBUTE, or nil when unspecified."
  (let* ((buffer (or (ebox--ctx-measure-buffer) (current-buffer)))
         (value (or (ebox--face-attribute (ebox--base-default-remap buffer) attribute)
                    (face-attribute 'default attribute (ebox--paint-frame) t))))
    (and (stringp value)
         (not (string-empty-p value))
         (not (member value '("unspecified-fg" "unspecified-bg")))
         value)))

(defun ebox--backdrop-filter-components (color)
  "Return COLOR's 16-bit RGB components, or nil when it has no value."
  (cond
   ((and (stringp color)
         (string-match-p "\\`#[[:xdigit:]]+\\'" color))
    (let* ((digits (substring color 1))
           (width (/ (length digits) 3)))
      (when (and (memq width '(1 2 3 4))
                 (= (* width 3) (length digits)))
        (cl-loop for part from 0 below 3
                 for start = (* part width)
                 for value = (string-to-number (substring digits start (+ start width)) 16)
                 collect (round (* value (/ 65535.0 (1- (ash 1 (* 4 width))))))))))
   ((stringp color)
    (let ((rgb (color-values color)))
      (and (proper-list-p rgb) (= 3 (length rgb)) rgb)))
   (t nil)))

(defun ebox--backdrop-filter-color (color brightness)
  "Return COLOR with each channel multiplied by BRIGHTNESS, or nil."
  (if (= brightness 1)
      color
    (when-let* ((rgb (ebox--backdrop-filter-components color)))
      (apply #'format "#%04X%04X%04X"
             (mapcar (lambda (value)
                       (min 65535 (round (* value brightness))))
                     rgb)))))

(defun ebox--backdrop-filter-plain-face-p (face)
  "Return non-nil for nil, a face plist or nested lists of face plists."
  (or (null face) (keywordp (car-safe face))
      (and (consp face) (cl-every #'ebox--backdrop-filter-plain-face-p face))))

(defun ebox--backdrop-filter-plist (face)
  "Flatten Ebox FACE, preserving the first value of each attribute."
  (cond
   ((null face) nil)
   ((keywordp (car-safe face)) (copy-sequence face))
   ((consp face)
    (let (plist)
      (dolist (part face plist)
        (cl-loop for (key value) on (ebox--backdrop-filter-plist part) by #'cddr
                 unless (plist-member plist key)
                 do (setq plist (plist-put plist key value))))))
   (t nil)))

(defun ebox--backdrop-filter-deco (spec brightness)
  "Return face decoration SPEC with any explicit color dimmed by BRIGHTNESS."
  (cond
   ((stringp spec)
    (or (ebox--backdrop-filter-color spec brightness) spec))
   ((and (consp spec) (keywordp (car spec)))
    (let ((color (plist-get spec :color)))
      (if (stringp color)
          (plist-put (copy-sequence spec) :color
                     (or (ebox--backdrop-filter-color color brightness) color))
        spec)))
   (t spec)))

(defun ebox--backdrop-filter-attr-any (face attr)
  "Resolve ATTR across FACE, including named face symbols and mixed lists."
  (cond
   ((null face) nil)
   ((symbolp face)
    (when (facep face)
      (let ((val (face-attribute face attr (ebox--paint-frame) t)))
        (unless (eq val 'unspecified) val))))
   ((keywordp (car-safe face))
    (plist-get face attr))
   ((consp face)
    (let (val)
      (while (and face (null val))
        (setq val (ebox--backdrop-filter-attr-any (pop face) attr)))
      val))
   (t nil)))

(defun ebox--backdrop-filter-face-plain (face brightness dimmed behind changed)
  "Build dimmed plain face plist from FACE using BRIGHTNESS, DIMMED, and BEHIND."
  (let ((plist (ebox--backdrop-filter-plist face)))
    (dolist (attr '(:overline :underline :strike-through :box))
      (when (plist-member plist attr)
        (let* ((orig (plist-get plist attr))
               (next (ebox--backdrop-filter-deco orig brightness)))
          (unless (equal next orig)
            (setq plist (plist-put plist attr next)
                  changed t)))))
    (if (not changed)
        face
      (when dimmed (setq plist (plist-put plist :foreground dimmed)))
      (when behind (setq plist (plist-put plist :background behind)))
      plist)))

(defun ebox--backdrop-filter-face-mixed (face brightness dimmed behind changed)
  "Build dimmed face overlay for named or mixed FACE."
  (let ((over nil))
    (dolist (attr '(:overline :underline :strike-through :box))
      (let* ((orig (ebox--backdrop-filter-attr-any face attr))
             (next (and orig (ebox--backdrop-filter-deco orig brightness))))
        (when (and next (not (equal next orig)))
          (setq over (plist-put over attr next)
                changed t))))
    (if (not changed)
        face
      (when dimmed (setq over (plist-put over :foreground dimmed)))
      (when behind (setq over (plist-put over :background behind)))
      (cons over (if (consp face) face (list face))))))

(defun ebox--backdrop-filter-face (face filter)
  "Return FACE with foreground, background and border lines dimmed by FILTER."
  (let* ((brightness (cadr filter))
         (plain (ebox--backdrop-filter-plain-face-p face))
         (foreground (or (if plain
                             (ebox--face-attribute face :foreground)
                           (ebox--backdrop-filter-attr-any face :foreground))
                         (ebox--backdrop-filter-default :foreground)))
         (background (or (if plain
                             (ebox--face-attribute face :background)
                           (ebox--backdrop-filter-attr-any face :background))
                         (ebox--backdrop-filter-default :background)))
         (key (list face filter foreground background)))
    (or (gethash key ebox--backdrop-filter-faces)
        (let* ((dimmed (or (and foreground
                                (ebox--backdrop-filter-color foreground brightness))
                           foreground))
               (behind (or (and background
                                (ebox--backdrop-filter-color background brightness))
                           background))
               (changed (not (and (equal dimmed foreground)
                                  (equal behind background))))
               (result (if plain
                           (ebox--backdrop-filter-face-plain
                            face brightness dimmed behind changed)
                         (ebox--backdrop-filter-face-mixed
                          face brightness dimmed behind changed))))
          (when (> (hash-table-count ebox--backdrop-filter-faces)
                   ebox--backdrop-filter-cache-limit)
            (clrhash ebox--backdrop-filter-faces))
          (puthash key result ebox--backdrop-filter-faces)))))

(defun ebox--backdrop-filter-dim-run (string position next filter)
  "Dim one property run STRING[POSITION..NEXT] according to FILTER."
  (let* ((face (get-text-property position 'face string))
         (kitty (get-text-property position 'ebox-kitty-image string))
         (display (get-text-property position 'display string))
         (image (ebox-image--display-image display)))
    (if kitty
        (let* ((bg (ebox--face-attribute face :background))
               (dim-bg (and bg (ebox--backdrop-filter-color bg (cadr filter)))))
          (when (and dim-bg (not (equal dim-bg bg)))
            (let ((fg (ebox--face-attribute face :foreground)))
              (put-text-property position next 'face
                                 (if fg
                                     (list :foreground fg :background dim-bg)
                                   (list :background dim-bg))
                                 string))))
      (let ((dimmed (ebox--backdrop-filter-face face filter)))
        (when dimmed
          (put-text-property position next 'face dimmed string))
        (when image
          (let* ((own-bg (plist-get (cdr image) :background))
                 (foreground (or (plist-get (cdr image) :foreground)
                                 (ebox--face-attribute face :foreground)
                                 (ebox--backdrop-filter-default :foreground)))
                 (background (if own-bg
                                 (ebox--backdrop-filter-color own-bg (cadr filter))
                               (ebox--face-attribute dimmed :background)))
                 (variant (ebox-image--brightness-display
                           display (cadr filter) foreground background)))
            (put-text-property position next 'display variant string)))))))

(defun ebox--backdrop-filter-owned-string (string filter)
  "Dim the text and image runs of owned STRING by FILTER and return it."
  (unless (= (cadr filter) 1)
    (let ((length (length string))
          (position 0))
      (while (< position length)
        (let ((next (min (next-single-property-change position 'face string length)
                         (next-single-property-change position 'display string length)
                         (next-single-property-change position 'ebox-kitty-image string length))))
          (ebox--backdrop-filter-dim-run string position next filter)
          (setq position next)))))
  string)

(defun ebox--backdrop-filter-blank-at-p (string position)
  "Return non-nil when the cell at POSITION of STRING paints no content."
  (let ((display (get-text-property position 'display string)))
    (and (eq (aref string position) ?\s)
         (or (null display) (eq (car-safe display) 'space)))))

(defun ebox--backdrop-filter-blank-p (string)
  "Return non-nil when STRING paints only blank cells."
  (let ((blank t)
        (position 0)
        (length (length string)))
    (while (and blank (< position length))
      (unless (ebox--backdrop-filter-blank-at-p string position)
        (setq blank nil))
      (cl-incf position))
    blank))

(defun ebox--backdrop-input-at (string position)
  "Return the native input properties at POSITION in STRING."
  (cl-loop for property in '(ebox-node keymap help-echo pointer mouse-face)
           append (list property (get-text-property position property string))))

(defun ebox--backdrop-input-equal-p (a b)
  "Return non-nil when native input property plists A and B match."
  (cl-loop for (key value) on a by #'cddr
           always (if (memq key '(ebox-node keymap))
                      (eq value (plist-get b key))
                    (equal value (plist-get b key)))))

(defun ebox--backdrop-uniform-blank (parts)
  "Return a blank cell of PARTS when they have one uniform input owner."
  (let (cell props (uniform t))
    (dolist (string parts)
      (unless (ebox--backdrop-filter-blank-p string) (setq uniform nil))
      (let ((position 0) (length (length string)))
        (while (and uniform (< position length))
          (let ((input (ebox--backdrop-input-at string position)))
            (if cell
                (unless (ebox--backdrop-input-equal-p input props)
                  (setq uniform nil))
              (setq cell (substring string position (1+ position)) props input)))
          (setq position (next-property-change position string length)))))
    (and uniform cell)))

(defun ebox--backdrop-text-boundary (parts x end)
  "Keep pixel X unless it cuts an unsliceable display unit in PARTS.
For such a unit return its start, or its end when END is non-nil."
  (let ((px 0) (rest parts) (boundary x))
    (while (and rest (< px x))
      (let* ((string (pop rest)) (width (ebox--part-width string)))
        (if (< x (+ px width))
            (progn
              (pcase-let ((`(,pos ,offset ,next ,unit-width)
                           (ebox--px-cut string (- x px) 0 0)))
                (let ((display (and next (get-text-property pos 'display string))))
                  (when (and next
                             (not (ebox--fixed-space-width display))
                             (not (ebox-image--display-image display)))
                    (setq boundary (+ px offset (if end unit-width 0))))))
              (setq rest nil))
          (setq px (+ px width)))))
    boundary))

(defun ebox--backdrop-cover-parts (parts cover filter)
  "Dim PARTS by FILTER and replace their native input properties with COVER's."
  (let ((position 0) (length (length cover)) (rest parts) out)
    (while (< position length)
      (let* ((next (next-property-change position cover length))
             (width (ebox--part-width (substring cover position next)))
             (split (ebox--split-parts rest width))
             (props (ebox--backdrop-input-at cover position)))
        (dolist (part (car split))
          (let ((copy (copy-sequence part)))
            (ebox--backdrop-filter-owned-string copy filter)
            (add-text-properties 0 (length copy) props copy)
            (push copy out)))
        (setq position next rest (cdr split))))
    (nreverse out)))

(defun ebox--backdrop-filter-merge-part (string behind filter)
  "Return STRING with blank cells replaced by BEHIND pixels dimmed by FILTER."
  (cond
   ((zerop (length string)) (cons (list string) behind))
   ((ebox--backdrop-filter-blank-p string)
    (let ((split (ebox--split-parts behind (ebox--part-width string))))
      (cons (if (car split)
                (ebox--backdrop-cover-parts (car split) string filter)
              (list string))
            (cdr split))))
   ((not (string-match-p " " string))
    (let ((split (ebox--split-parts behind (ebox--part-width string))))
      (cons (list string) (cdr split))))
   (t
    (let ((out nil) (rest behind) (position 0) (length (length string)))
      (while (< position length)
        (if (ebox--backdrop-filter-blank-at-p string position)
            (let* ((cell (substring string position (1+ position)))
                   (split (ebox--split-parts rest (ebox--part-width cell))))
              (setq rest (cdr split))
              (dolist (piece (ebox--backdrop-cover-parts (car split) cell filter))
                (push piece out))
              (cl-incf position))
          (let ((start position))
            (cl-incf position)
            (while (and (< position length)
                        (not (ebox--backdrop-filter-blank-at-p string position)))
              (cl-incf position))
            (let* ((run (substring string start position))
                   (split (ebox--split-parts rest (ebox--part-width run))))
              (setq rest (cdr split))
              (push run out)))))
      (cons (nreverse out) rest)))))

(defun ebox--backdrop-filter-under (segment under filter)
  "Return SEGMENT showing UNDER, dimmed by FILTER, through its blank cells."
  (let ((behind under) (out nil))
    (dolist (string segment (nreverse out))
      (pcase-let ((`(,merged . ,rest)
                   (ebox--backdrop-filter-merge-part string behind filter)))
        (setq behind rest)
        (dolist (piece merged) (push piece out))))))

(defun ebox--clear-paint-backdrop-caches ()
  "Clear border, shape, and backdrop-filter caches."
  (setq ebox--rule-char-single-width 'unknown)
  (clrhash ebox--border-side-cache)
  (clrhash ebox--shape-cache)
  (clrhash ebox--backdrop-filter-faces))

(cl-pushnew #'ebox--clear-paint-backdrop-caches ebox--cache-clear-hooks)

(provide 'ebox-paint-backdrop)

;;; ebox-paint-backdrop.el ends here
