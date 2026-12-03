;;; egfx-canvas.el --- Pure-Elisp high-level interactive canvas, connectors & animations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unified pure-Elisp canvas layer for `egfx'.  Completely encapsulates all
;; native GPU, OS compositor, anchor geometry, event wakeup, and animation
;; scheduling details behind an idiomatic Emacs Lisp API:
;;
;; - `egfx-canvas', `egfx-close', `egfx-live-p', `egfx-canvas-size',
;;   `egfx-canvas-info', `egfx-configure', `egfx-refresh', `egfx-with-canvas'
;; - `egfx-add', `egfx-connect', `egfx-update', `egfx-remove', `egfx-get',
;;   `egfx-clear', `egfx-batch', `egfx-draw'
;; - `egfx-camera', `egfx-hit-test', `egfx-focus', `egfx-focused',
;;   `egfx-focus-next'
;; - `egfx-animate', `egfx-on-frame'
;; - `egfx-present-pixels', `egfx-snapshot'

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx-core)
(require 'egfx-anchor)
(require 'egfx-sync)
(require 'egfx-surface)
(require 'egfx-2d)

(cl-defstruct (egfx-canvas (:constructor egfx--canvas-make))
  "A pure-Elisp interactive, animatable graphics canvas."
  surface
  background
  pan-p
  zoom-p
  (min-zoom 0.25)
  (max-zoom 4.0)
  (key-mode 'emacs)
  on-click
  on-double-click
  on-hover
  on-drag
  on-wheel
  on-resize
  on-key
  on-focus-change
  on-native-event
  items
  (order-counter 0)
  (cam-x 0.0)
  (cam-y 0.0)
  (cam-zoom 1.0)
  (batch-depth 0)
  dirty
  hovered-id
  focused-id
  press-id
  press-button
  press-sx
  press-sy
  last-sx
  last-sy
  last-wx
  last-wy
  dragging-p
  tweens
  on-frame-fn
  (frame-fps 60)
  frame-timer
  frame-start-time
  frame-last-time)

;; ---------------------------------------------------------------------------
;; Normalization, math & geometry helpers
;; ---------------------------------------------------------------------------

(defun egfx--canvas-hypot (dx dy)
  "Return Euclidean length of vector (DX, DY)."
  (sqrt (+ (* dx dx) (* dy dy))))

(defun egfx--canvas-norm-type (type)
  "Normalize item TYPE (keyword or symbol) to a canonical symbol."
  (pcase type
    ((or :box 'box :rect 'rect :rrect 'rrect) 'box)
    ((or :circle 'circle) 'circle)
    ((or :line 'line) 'line)
    ((or :polyline 'polyline) 'polyline)
    ((or :curve 'curve :bezier 'bezier) 'curve)
    ((or :triangle 'triangle) 'triangle)
    ((or :polygon 'polygon) 'polygon)
    ((or :arc 'arc) 'arc)
    ((or :pie 'pie) 'pie)
    ((or :text 'text) 'text)
    ((or :image 'image) 'image)
    ((or :connector 'connector) 'connector)
    (_ (user-error "Unknown egfx item type: %S" type))))

(defun egfx--canvas-normalize-props (props)
  "Expand shorthand keys (`:at', `:size', `:from', `:to') in PROPS plist."
  (let ((out nil)
        (rest props))
    (while rest
      (let ((k (car rest))
            (v (cadr rest)))
        (pcase k
          (:at
           (when v
             (let ((xy (egfx--pt-xy v)))
               (setq out (plist-put out :x (car xy)))
               (setq out (plist-put out :y (cdr xy))))))
          (:size
           (cond
            ((consp v)
             (let ((wh (egfx--pt-xy v)))
               (setq out (plist-put out :w (car wh)))
               (setq out (plist-put out :h (cdr wh)))))
            (v
             (setq out (plist-put out :size v)))))
          (:r
           (setq out (plist-put out :radius v)))
          (:inner-r
           (setq out (plist-put out :inner-radius v)))
          (_
           (setq out (plist-put out k v)))))
      (setq rest (cddr rest)))
    out))

(defun egfx--canvas-merge-plist (base overlay)
  "Return a new plist with OVERLAY entries applied on top of BASE."
  (let ((res (copy-sequence base))
        (rest overlay))
    (while rest
      (setq res (plist-put res (car rest) (cadr rest)))
      (setq rest (cddr rest)))
    res))

(defun egfx--canvas-screen-to-world (canvas sx sy)
  "Convert canvas-local screen point (SX, SY) to world `(WX . WY)'."
  (let ((z (max 0.05 (float (egfx-canvas-cam-zoom canvas)))))
    (cons (+ (/ (float sx) z) (float (egfx-canvas-cam-x canvas)))
          (+ (/ (float sy) z) (float (egfx-canvas-cam-y canvas))))))

(defun egfx--canvas-item-interactive-p (spec)
  "Return non-nil when item SPEC participates in pointer hit-testing."
  (if (plist-member spec :interactive)
      (plist-get spec :interactive)
    (or (plist-get spec :draggable)
        (plist-get spec :hover-style)
        (plist-get spec :focus-style)
        (plist-get spec :on-click)
        (plist-get spec :on-double-click)
        (plist-get spec :on-hover)
        (plist-get spec :on-drag)
        (plist-get spec :on-drag-start)
        (plist-get spec :on-drag-end)
        (plist-get spec :on-wheel)
        (plist-get spec :focusable)
        (plist-member spec :data))))

(defun egfx--canvas-item-focusable-p (spec)
  "Return non-nil when item SPEC can receive Emacs logical focus."
  (and (not (eq (plist-get spec :type) 'connector))
       (not (and (plist-member spec :visible) (null (plist-get spec :visible))))
       (if (plist-member spec :focusable)
           (plist-get spec :focusable)
         (egfx--canvas-item-interactive-p spec))))

(defun egfx--canvas-desired-pointer-mode (canvas)
  "Compute optimal native pointer routing policy for CANVAS automatically."
  (cond
   ((or (egfx-canvas-pan-p canvas)
        (egfx-canvas-zoom-p canvas)
        (functionp (egfx-canvas-on-click canvas))
        (functionp (egfx-canvas-on-double-click canvas))
        (functionp (egfx-canvas-on-drag canvas))
        (functionp (egfx-canvas-on-wheel canvas)))
    'capture)
   (t
    (let ((mode (if (functionp (egfx-canvas-on-hover canvas)) 'hover 'pass-through)))
      (maphash
       (lambda (_id entry)
         (let ((spec (cdr entry)))
           (cond
            ((or (plist-get spec :draggable)
                 (plist-get spec :on-click)
                 (plist-get spec :on-double-click)
                 (plist-get spec :on-drag)
                 (plist-get spec :on-drag-start)
                 (plist-get spec :on-drag-end)
                 (plist-get spec :on-wheel))
             (setq mode 'capture))
            ((and (eq mode 'pass-through)
                  (or (plist-get spec :hover-style)
                      (plist-get spec :on-hover)))
             (setq mode 'hover)))))
       (egfx-canvas-items canvas))
      mode))))

(defun egfx--canvas-sync-pointer-mode (canvas)
  "Automatically upgrade or downgrade CANVAS pointer policy when needed."
  (let ((surf (egfx-canvas-surface canvas)))
    (when (egfx--surface-live-p surf)
      (let ((want (egfx--canvas-desired-pointer-mode canvas)))
        (unless (eq want (egfx-surface-pointer-mode surf))
          (egfx--surface-configure surf :pointer want))))))

(defun egfx--canvas-item-bounds (spec)
  "Return `(X Y W H CX CY)' world bounding box for item SPEC, or nil."
  (pcase (plist-get spec :type)
    ((or 'box 'image)
     (let ((x (float (or (plist-get spec :x) 0)))
           (y (float (or (plist-get spec :y) 0)))
           (w (float (or (plist-get spec :w) 0)))
           (h (float (or (plist-get spec :h) 0))))
       (list x y w h (+ x (* 0.5 w)) (+ y (* 0.5 h)))))
    ((or 'circle 'arc 'pie)
     (let ((cx (float (or (plist-get spec :cx) (plist-get spec :x) 0)))
           (cy (float (or (plist-get spec :cy) (plist-get spec :y) 0)))
           (r (float (or (plist-get spec :radius) (plist-get spec :r) 0))))
       (list (- cx r) (- cy r) (* 2.0 r) (* 2.0 r) cx cy)))
    ('text
     (let* ((x (float (or (plist-get spec :x) 0)))
            (y (float (or (plist-get spec :y) 0)))
            (sz (float (or (plist-get spec :size) (plist-get spec :text-size) 13.0)))
            (txt (format "%s" (or (plist-get spec :text) "")))
            (w (* (max 1 (length txt)) sz 0.65))
            (h (* sz 1.35))
            (ox (pcase (plist-get spec :align) ('center (* -0.5 w)) ('right (- w)) (_ 0.0)))
            (oy (pcase (plist-get spec :valign) ((or 'middle 'center) (* -0.5 h)) ('bottom (- h)) (_ 0.0))))
       (list (+ x ox) (+ y oy) w h (+ x ox (* 0.5 w)) (+ y oy (* 0.5 h)))))
    (_ nil)))

(defun egfx--canvas-dist-to-seg (px py ax ay bx by)
  "Return Euclidean distance from point (PX, PY) to segment (AX, AY)-(BX, BY)."
  (let* ((dx (- bx ax)) (dy (- by ay))
         (len2 (+ (* dx dx) (* dy dy)))
         (u (if (< len2 1e-6) 0.0
              (min 1.0 (max 0.0 (/ (+ (* (- px ax) dx) (* (- py ay) dy)) len2)))))
         (qx (+ ax (* u dx)))
         (qy (+ ay (* u dy))))
    (egfx--canvas-hypot (- px qx) (- py qy))))

(defun egfx--canvas-point-in-poly-p (px py pts)
  "Return non-nil when (PX, PY) lies inside polygon PTS via ray casting."
  (let ((inside nil)
        (n (length pts)))
    (when (>= n 3)
      (let ((j (1- n)))
        (dotimes (i n)
          (let* ((pi-xy (egfx--pt-xy (nth i pts)))
                 (pj-xy (egfx--pt-xy (nth j pts)))
                 (xi (car pi-xy)) (yi (cdr pi-xy))
                 (xj (car pj-xy)) (yj (cdr pj-xy)))
            (when (and (not (eq (> yi py) (> yj py)))
                       (< px (+ (/ (* (- xj xi) (- py yi))
                                   (if (= yj yi) 1e-9 (- yj yi)))
                                xi)))
              (setq inside (not inside))))
          (setq j i))))
    inside))

(defun egfx--canvas-connector-geom (canvas spec)
  "Compute `(START C1 C2 END)' points for connector SPEC in CANVAS, or nil."
  (let* ((from-e (gethash (plist-get spec :from-id) (egfx-canvas-items canvas)))
         (to-e (gethash (plist-get spec :to-id) (egfx-canvas-items canvas)))
         (from-s (cdr from-e))
         (to-s (cdr to-e)))
    (when (and from-s to-s
               (not (and (plist-member from-s :visible) (null (plist-get from-s :visible))))
               (not (and (plist-member to-s :visible) (null (plist-get to-s :visible)))))
      (when-let* ((ab (egfx--canvas-item-bounds from-s))
                  (bb (egfx--canvas-item-bounds to-s)))
        (let* ((ax (nth 0 ab)) (ay (nth 1 ab)) (aw (nth 2 ab)) (ah (nth 3 ab))
               (acx (nth 4 ab)) (acy (nth 5 ab))
               (bx (nth 0 bb)) (by (nth 1 bb)) (bw (nth 2 bb)) (bh (nth 3 bb))
               (bcx (nth 4 bb)) (bcy (nth 5 bb))
               (dx (- bcx acx))
               (dy (- bcy acy)))
          (if (>= (abs dx) (abs dy))
              (if (>= dx 0.0)
                  (let* ((sx (+ ax aw)) (sy acy)
                         (ex bx) (ey bcy)
                         (sp (max 36.0 (* 0.45 (abs (- ex sx))))))
                    (list (list sx sy) (list (+ sx sp) sy)
                          (list (- ex sp) ey) (list ex ey)))
                (let* ((sx ax) (sy acy)
                       (ex (+ bx bw)) (ey bcy)
                       (sp (max 36.0 (* 0.45 (abs (- sx ex))))))
                  (list (list sx sy) (list (- sx sp) sy)
                        (list (+ ex sp) ey) (list ex ey))))
            (if (>= dy 0.0)
                (let* ((sx acx) (sy (+ ay ah))
                       (ex bcx) (ey by)
                       (sp (max 32.0 (* 0.45 (abs (- ey sy))))))
                  (list (list sx sy) (list sx (+ sy sp))
                        (list ex (- ey sp)) (list ex ey)))
              (let* ((sx acx) (sy ay)
                     (ex bcx) (ey (+ by bh))
                     (sp (max 32.0 (* 0.45 (abs (- sy ey))))))
                (list (list sx sy) (list sx (- sy sp))
                      (list ex (+ ey sp)) (list ex ey))))))))))

(defun egfx--canvas-item-hit-p (canvas spec wx wy)
  "Return non-nil when world point (WX, WY) hits item SPEC in CANVAS."
  (let ((ty (plist-get spec :type)))
    (pcase ty
      ((or 'box 'image)
       (let ((x (float (or (plist-get spec :x) 0)))
             (y (float (or (plist-get spec :y) 0)))
             (w (float (or (plist-get spec :w) 0)))
             (h (float (or (plist-get spec :h) 0))))
         (and (>= wx x) (<= wx (+ x w)) (>= wy y) (<= wy (+ y h)))))
      ((or 'circle 'arc 'pie)
       (let* ((cx (float (or (plist-get spec :cx) (plist-get spec :x) 0)))
              (cy (float (or (plist-get spec :cy) (plist-get spec :y) 0)))
              (r (float (or (plist-get spec :radius) (plist-get spec :r) 0)))
              (ir (if (eq ty 'arc) (float (or (plist-get spec :inner-radius) 0)) 0.0))
              (d (egfx--canvas-hypot (- wx cx) (- wy cy))))
         (and (<= d r) (>= d ir))))
      ('line
       (let* ((from (plist-get spec :from))
              (to (plist-get spec :to))
              (a (if from (egfx--pt-xy from)
                   (cons (float (or (plist-get spec :x1) 0))
                         (float (or (plist-get spec :y1) 0)))))
              (b (if to (egfx--pt-xy to)
                   (cons (float (or (plist-get spec :x2) 0))
                         (float (or (plist-get spec :y2) 0)))))
              (tol (max 5.0 (* 0.5 (float (or (plist-get spec :line-width) 2.0))))))
         (<= (egfx--canvas-dist-to-seg wx wy (car a) (cdr a) (car b) (cdr b)) tol)))
      ('curve
       (let ((p0 (or (plist-get spec :p0) (plist-get spec :from)))
             (p1 (or (plist-get spec :p1) (plist-get spec :c1)))
             (p2 (or (plist-get spec :p2) (plist-get spec :c2)))
             (p3 (or (plist-get spec :p3) (plist-get spec :to)))
             (tol (max 5.0 (* 0.5 (float (or (plist-get spec :line-width) 2.0))))))
         (when (and p0 p1 p2 p3)
           (let* ((q0 (egfx--pt-xy p0)) (q1 (egfx--pt-xy p1))
                  (q2 (egfx--pt-xy p2)) (q3 (egfx--pt-xy p3))
                  (px (car q0)) (py (cdr q0))
                  (hit nil))
             (cl-loop for k from 1 to 16 until hit do
                      (let* ((u (/ (float k) 16.0)) (v (- 1.0 u))
                             (nx (+ (* v v v (car q0)) (* 3 v v u (car q1))
                                    (* 3 v u u (car q2)) (* u u u (car q3))))
                             (ny (+ (* v v v (cdr q0)) (* 3 v v u (cdr q1))
                                    (* 3 v u u (cdr q2)) (* u u u (cdr q3)))))
                        (when (<= (egfx--canvas-dist-to-seg wx wy px py nx ny) tol)
                          (setq hit t))
                        (setq px nx py ny)))
             hit))))
      ('connector
       (when-let* ((g (egfx--canvas-connector-geom canvas spec)))
         (let ((p0 (nth 0 g)) (p1 (nth 1 g)) (p2 (nth 2 g)) (p3 (nth 3 g))
               (tol (max 6.0 (* 0.5 (float (or (plist-get spec :line-width) 2.0))))))
           (if (and (plist-member spec :curve) (null (plist-get spec :curve)))
               (<= (egfx--canvas-dist-to-seg wx wy (car p0) (cadr p0) (car p3) (cadr p3)) tol)
             (let ((px (car p0)) (py (cadr p0)) (hit nil))
               (cl-loop for k from 1 to 16 until hit do
                        (let* ((u (/ (float k) 16.0)) (v (- 1.0 u))
                               (nx (+ (* v v v (car p0)) (* 3 v v u (car p1))
                                      (* 3 v u u (car p2)) (* u u u (car p3))))
                               (ny (+ (* v v v (cadr p0)) (* 3 v v u (cadr p1))
                                      (* 3 v u u (cadr p2)) (* u u u (cadr p3)))))
                          (when (<= (egfx--canvas-dist-to-seg wx wy px py nx ny) tol)
                            (setq hit t))
                          (setq px nx py ny)))
               hit)))))
      ('triangle
       (let ((p0 (plist-get spec :p0)) (p1 (plist-get spec :p1)) (p2 (plist-get spec :p2)))
         (and p0 p1 p2
              (egfx--point-in-tri-p (cons wx wy)
                                    (egfx--pt-xy p0) (egfx--pt-xy p1) (egfx--pt-xy p2)))))
      ('polygon
       (let ((pts (plist-get spec :points)))
         (egfx--canvas-point-in-poly-p wx wy (if (vectorp pts) (append pts nil) pts))))
      ('text
       (when-let* ((b (egfx--canvas-item-bounds spec)))
         (and (>= wx (nth 0 b)) (<= wx (+ (nth 0 b) (nth 2 b)))
              (>= wy (nth 1 b)) (<= wy (+ (nth 1 b) (nth 3 b))))))
      (_ nil))))

(defun egfx--canvas-sorted-entries (canvas)
  "Return list of `(ID ORDER SPEC)' sorted by paint order (:z asc, order asc)."
  (let ((acc nil))
    (maphash (lambda (id entry)
               (push (list id (car entry) (cdr entry)) acc))
             (egfx-canvas-items canvas))
    (sort acc (lambda (a b)
                (let ((za (or (plist-get (nth 2 a) :z) 0))
                      (zb (or (plist-get (nth 2 b) :z) 0)))
                  (if (= za zb)
                      (< (nth 1 a) (nth 1 b))
                    (< za zb)))))))

(defun egfx--canvas-effective-spec (canvas id spec)
  "Return SPEC merged with active `:hover-style' and `:focus-style' for ID."
  (let ((eff spec))
    (when (equal id (egfx-canvas-hovered-id canvas))
      (when-let* ((hs (plist-get spec :hover-style)))
        (setq eff (egfx--canvas-merge-plist eff (egfx--canvas-normalize-props hs)))))
    (when (equal id (egfx-canvas-focused-id canvas))
      (when-let* ((fs (plist-get spec :focus-style)))
        (setq eff (egfx--canvas-merge-plist eff (egfx--canvas-normalize-props fs)))))
    eff))

(defun egfx--canvas-connector-commands (canvas spec)
  "Compile connector item SPEC in CANVAS into GPU draw commands."
  (when-let* ((g (egfx--canvas-connector-geom canvas spec)))
    (let* ((from-id (plist-get spec :from-id))
           (to-id (plist-get spec :to-id))
           (hov (egfx-canvas-hovered-id canvas))
           (foc (egfx-canvas-focused-id canvas))
           (hl-ok (if (plist-member spec :highlight-on-related)
                      (plist-get spec :highlight-on-related)
                    t))
           (related (and hl-ok
                         (or (and hov (or (equal hov from-id) (equal hov to-id)))
                             (and foc (or (equal foc from-id) (equal foc to-id))))))
           (stroke (if related
                       (or (plist-get spec :highlight-stroke) "#38bdf8")
                     (or (plist-get spec :stroke) "#475569")))
           (lw (float (if related
                          (or (plist-get spec :highlight-width)
                              (+ (float (or (plist-get spec :line-width) 2.0)) 0.8))
                        (or (plist-get spec :line-width) 2.0))))
           (opac (if (plist-member spec :opacity) (plist-get spec :opacity) 1.0))
           (curved (if (plist-member spec :curve) (plist-get spec :curve) t))
           (arrow (if (plist-member spec :arrow) (plist-get spec :arrow) t))
           (p0 (nth 0 g)) (p1 (nth 1 g)) (p2 (nth 2 g)) (p3 (nth 3 g))
           (cmds nil))
      (if curved
          (push (list 'bezier :p0 p0 :p1 p1 :p2 p2 :p3 p3
                      :stroke stroke :line-width lw :opacity opac)
                cmds)
        (push (list 'line :from p0 :to p3
                    :stroke stroke :line-width lw :opacity opac)
              cmds))
      (when arrow
        (let* ((ref (if curved p2 p0))
               (tx (- (car p3) (car ref)))
               (ty (- (cadr p3) (cadr ref)))
               (len (max 1e-4 (egfx--canvas-hypot tx ty)))
               (ux (/ tx len))
               (uy (/ ty len))
               (nx (- uy))
               (ny ux)
               (alen (max 7.5 (* lw 3.4)))
               (awid (max 4.2 (* lw 1.9)))
               (base-x (- (car p3) (* ux alen)))
               (base-y (- (cadr p3) (* uy alen)))
               (left (list (+ base-x (* nx awid)) (+ base-y (* ny awid))))
               (right (list (- base-x (* nx awid)) (- base-y (* ny awid)))))
          (push (list 'circle :x (car p0) :y (cadr p0)
                      :r (max 2.5 (* lw 1.25)) :fill stroke :opacity opac)
                cmds)
          (push (list 'triangle :p0 p3 :p1 left :p2 right
                      :fill stroke :opacity opac)
                cmds)))
      (nreverse cmds))))

(defun egfx--canvas-item-commands (canvas id raw-spec)
  "Compile retained item ID with RAW-SPEC into GPU draw commands."
  (if (and (plist-member raw-spec :visible) (null (plist-get raw-spec :visible)))
      nil
    (let* ((spec (egfx--canvas-effective-spec canvas id raw-spec))
           (ty (plist-get spec :type)))
      (if (eq ty 'connector)
          (egfx--canvas-connector-commands canvas spec)
        (let ((cmds (list (cons ty spec)))
              (label (and (not (eq ty 'text))
                          (or (plist-get spec :text) (plist-get spec :label)))))
          (when (and (stringp label) (> (length label) 0))
            (let* ((sublabel (or (plist-get spec :subtext) (plist-get spec :sublabel)))
                   (bounds (egfx--canvas-item-bounds spec))
                   (cx (if bounds (nth 4 bounds) (float (or (plist-get spec :x) 0))))
                   (cy (if bounds (nth 5 bounds) (float (or (plist-get spec :y) 0))))
                   (off (or (plist-get spec :text-offset) (plist-get spec :label-offset)))
                   (ox (if (consp off) (float (car off)) 0.0))
                   (oy (if (consp off) (float (cdr off)) 0.0))
                   (sz (float (or (plist-get spec :text-size) (plist-get spec :label-size) 13.0)))
                   (col (or (plist-get spec :text-color) (plist-get spec :label-color) "#f0f4f8"))
                   (fam (or (plist-get spec :font) (plist-get spec :label-family)))
                   (al (or (plist-get spec :text-align) (plist-get spec :label-align) 'center))
                   (val (or (plist-get spec :text-valign) (plist-get spec :label-valign) 'middle))
                   (opac (if (plist-member spec :opacity) (plist-get spec :opacity) 1.0)))
              (push (list 'text
                          :x (+ cx ox)
                          :y (+ cy oy (if (and (stringp sublabel) (> (length sublabel) 0))
                                          (* -0.55 sz) 0.0))
                          :text label
                          :size sz
                          :color col
                          :align al
                          :valign val
                          :font fam
                          :opacity opac)
                    cmds)
              (when (and (stringp sublabel) (> (length sublabel) 0))
                (let ((ssz (float (or (plist-get spec :subtext-size)
                                      (plist-get spec :sublabel-size)
                                      (* sz 0.82))))
                      (scol (or (plist-get spec :subtext-color)
                                (plist-get spec :sublabel-color)
                                "#94a3b8")))
                  (push (list 'text
                              :x (+ cx ox)
                              :y (+ cy oy (* 0.68 sz))
                              :text sublabel
                              :size ssz
                              :color scol
                              :align al
                              :valign val
                              :font fam
                              :opacity opac)
                        cmds)))))
          (nreverse cmds))))))

(defun egfx--canvas-flush (canvas)
  "Compile CANVAS retained items under camera transform and submit once."
  (when (and (egfx-canvas-p canvas)
             (<= (egfx-canvas-batch-depth canvas) 0))
    (setf (egfx-canvas-dirty canvas) nil)
    (let ((surf (egfx-canvas-surface canvas)))
      (when (egfx--surface-live-p surf)
        (let ((cmds nil)
              (bg (egfx-canvas-background canvas))
              (cx (float (egfx-canvas-cam-x canvas)))
              (cy (float (egfx-canvas-cam-y canvas)))
              (zm (max 0.05 (float (egfx-canvas-cam-zoom canvas)))))
          (when bg
            (push (list 'clear bg) cmds))
          (push (list 'save) cmds)
          (unless (= zm 1.0)
            (push (list 'scale zm zm) cmds))
          (when (or (/= cx 0.0) (/= cy 0.0))
            (push (list 'translate (- cx) (- cy)) cmds))
          (dolist (e (egfx--canvas-sorted-entries canvas))
            (dolist (c (egfx--canvas-item-commands canvas (nth 0 e) (nth 2 e)))
              (push c cmds)))
          (push (list 'restore) cmds)
          (egfx--2d-submit surf (nreverse cmds)))))))

(defun egfx--canvas-mark-dirty (canvas)
  "Mark CANVAS dirty and flush immediately unless inside `egfx-batch'."
  (setf (egfx-canvas-dirty canvas) t)
  (when (<= (egfx-canvas-batch-depth canvas) 0)
    (egfx--canvas-flush canvas)))

(defmacro egfx-batch (canvas &rest body)
  "Execute BODY coalescing all CANVAS mutations into a single GPU commit."
  (declare (indent 1) (debug (form body)))
  (let ((c-var (make-symbol "canvas")))
    `(let ((,c-var ,canvas))
       (cl-incf (egfx-canvas-batch-depth ,c-var))
       (unwind-protect
           (progn ,@body)
         (cl-decf (egfx-canvas-batch-depth ,c-var))
         (when (and (<= (egfx-canvas-batch-depth ,c-var) 0)
                    (egfx-canvas-dirty ,c-var))
           (egfx--canvas-flush ,c-var))))))

;; ---------------------------------------------------------------------------
;; Semantic pointer & keyboard interaction dispatch
;; ---------------------------------------------------------------------------

(defun egfx--canvas-item-data (canvas id)
  "Return `:data' payload for item ID in CANVAS, or nil."
  (when-let* ((id id)
              (entry (gethash id (egfx-canvas-items canvas))))
    (plist-get (cdr entry) :data)))

(defun egfx--canvas-has-related-connector-p (canvas id)
  "Return non-nil when any connector in CANVAS highlights for endpoint ID."
  (let ((found nil))
    (when id
      (maphash
       (lambda (_cid entry)
         (unless found
           (let ((s (cdr entry)))
             (when (and (eq (plist-get s :type) 'connector)
                        (if (plist-member s :highlight-on-related)
                            (plist-get s :highlight-on-related)
                          t)
                        (or (equal (plist-get s :from-id) id)
                            (equal (plist-get s :to-id) id)))
               (setq found t)))))
       (egfx-canvas-items canvas)))
    found))

(defun egfx--canvas-emit (canvas ev item-cb-key canvas-cb-fn)
  "Dispatch clean 1-arg event EV to item ITEM-CB-KEY and CANVAS-CB-FN."
  (let* ((target (plist-get ev :id))
         (entry (and target (gethash target (egfx-canvas-items canvas))))
         (spec (cdr entry))
         (icb (and spec item-cb-key (plist-get spec item-cb-key))))
    (when (functionp icb)
      (funcall icb ev))
    (when (functionp canvas-cb-fn)
      (funcall canvas-cb-fn ev))))

(defun egfx--canvas-handle-event (canvas _surf raw-ev)
  "Translate raw OS input RAW-EV into built-in behaviors and 1-arg callbacks."
  (let* ((ty (plist-get raw-ev :type))
         (sx (float (or (plist-get raw-ev :x) 0.0)))
         (sy (float (or (plist-get raw-ev :y) 0.0)))
         (world (egfx--canvas-screen-to-world canvas sx sy))
         (wx (car world))
         (wy (cdr world))
         (mods (plist-get raw-ev :modifiers)))
    (pcase ty
      ('pointer-move
       (if (egfx-canvas-press-button canvas)
           (progn
             (unless (egfx-canvas-dragging-p canvas)
               (when (>= (egfx--canvas-hypot (- sx (or (egfx-canvas-press-sx canvas) sx))
                                             (- sy (or (egfx-canvas-press-sy canvas) sy)))
                         3.0)
                 (setf (egfx-canvas-dragging-p canvas) t)
                 (let ((pid (egfx-canvas-press-id canvas)))
                   (egfx--canvas-emit
                    canvas
                    (list :canvas canvas :type 'drag-start :id pid :target pid
                          :data (egfx--canvas-item-data canvas pid)
                          :x sx :y sy :world-x wx :world-y wy
                          :dx 0.0 :dy 0.0 :screen-dx 0.0 :screen-dy 0.0
                          :button (egfx-canvas-press-button canvas)
                          :modifiers mods)
                    :on-drag-start (egfx-canvas-on-drag canvas)))))
             (when (egfx-canvas-dragging-p canvas)
               (let* ((pid (egfx-canvas-press-id canvas))
                      (dwx (- wx (or (egfx-canvas-last-wx canvas) wx)))
                      (dwy (- wy (or (egfx-canvas-last-wy canvas) wy)))
                      (dsx (- sx (or (egfx-canvas-last-sx canvas) sx)))
                      (dsy (- sy (or (egfx-canvas-last-sy canvas) sy)))
                      (pentry (and pid (gethash pid (egfx-canvas-items canvas))))
                      (pspec (cdr pentry)))
                 (setf (egfx-canvas-last-sx canvas) sx
                       (egfx-canvas-last-sy canvas) sy
                       (egfx-canvas-last-wx canvas) wx
                       (egfx-canvas-last-wy canvas) wy)
                 ;; Built-in declarative drag for :draggable items and :pan background.
                 (cond
                  ((and pid pspec (plist-get pspec :draggable))
                   (let* ((nx (+ (float (or (plist-get pspec :x) (plist-get pspec :cx) 0)) dwx))
                          (ny (+ (float (or (plist-get pspec :y) (plist-get pspec :cy) 0)) dwy)))
                     (egfx-update canvas pid :x nx :y ny)))
                  ((and (null pid) (egfx-canvas-pan-p canvas))
                   (let ((z (max 0.05 (float (egfx-canvas-cam-zoom canvas)))))
                     (setf (egfx-canvas-cam-x canvas) (- (egfx-canvas-cam-x canvas) (/ dsx z))
                           (egfx-canvas-cam-y canvas) (- (egfx-canvas-cam-y canvas) (/ dsy z)))
                     (egfx--canvas-mark-dirty canvas))))
                 (egfx--canvas-emit
                  canvas
                  (list :canvas canvas :type 'drag-move :id pid :target pid
                        :data (egfx--canvas-item-data canvas pid)
                        :x sx :y sy :world-x wx :world-y wy
                        :dx dwx :dy dwy :screen-dx dsx :screen-dy dsy
                        :button (egfx-canvas-press-button canvas)
                        :modifiers mods)
                  :on-drag (egfx-canvas-on-drag canvas)))))
         (let* ((top (car (egfx-hit-test canvas sx sy)))
                (prev (egfx-canvas-hovered-id canvas)))
           (if (equal top prev)
               (when (functionp (egfx-canvas-on-hover canvas))
                 (funcall (egfx-canvas-on-hover canvas)
                          (list :canvas canvas :type 'hover-move
                                :id top :target top
                                :data (egfx--canvas-item-data canvas top)
                                :x sx :y sy :world-x wx :world-y wy :modifiers mods)))
             (let* ((prev-spec (and prev (cdr (gethash prev (egfx-canvas-items canvas)))))
                    (top-spec (and top (cdr (gethash top (egfx-canvas-items canvas)))))
                    (need-redraw
                     (or (and prev-spec (plist-get prev-spec :hover-style))
                         (and top-spec (plist-get top-spec :hover-style))
                         (egfx--canvas-has-related-connector-p canvas prev)
                         (egfx--canvas-has-related-connector-p canvas top))))
               (when prev
                 (egfx--canvas-emit
                  canvas
                  (list :canvas canvas :type 'hover-leave :id prev :target prev
                        :data (egfx--canvas-item-data canvas prev)
                        :x sx :y sy :world-x wx :world-y wy :modifiers mods)
                  :on-hover (egfx-canvas-on-hover canvas)))
               (setf (egfx-canvas-hovered-id canvas) top)
               (when top
                 (egfx--canvas-emit
                  canvas
                  (list :canvas canvas :type 'hover-enter :id top :target top
                        :data (egfx--canvas-item-data canvas top)
                        :x sx :y sy :world-x wx :world-y wy :modifiers mods)
                  :on-hover (egfx-canvas-on-hover canvas)))
               (when need-redraw
                 (egfx--canvas-mark-dirty canvas)))))))
      ('pointer-leave
       (let* ((prev (egfx-canvas-hovered-id canvas))
              (prev-spec (and prev (cdr (gethash prev (egfx-canvas-items canvas)))))
              (need-redraw (and prev
                                (or (and prev-spec (plist-get prev-spec :hover-style))
                                    (egfx--canvas-has-related-connector-p canvas prev)))))
         (setf (egfx-canvas-hovered-id canvas) nil)
         (if prev
             (egfx--canvas-emit
              canvas
              (list :canvas canvas :type 'hover-leave :id prev :target prev
                    :data (egfx--canvas-item-data canvas prev)
                    :x sx :y sy :world-x wx :world-y wy :modifiers mods)
              :on-hover (egfx-canvas-on-hover canvas))
           (when (functionp (egfx-canvas-on-hover canvas))
             (funcall (egfx-canvas-on-hover canvas)
                      (list :canvas canvas :type 'hover-leave :id nil :target nil
                            :x sx :y sy :world-x wx :world-y wy :modifiers mods))))
         (when need-redraw
           (egfx--canvas-mark-dirty canvas))))
      ('pointer-down
       (let ((top (car (egfx-hit-test canvas sx sy)))
             (btn (or (plist-get raw-ev :button) 'left)))
         (setf (egfx-canvas-press-id canvas) top
               (egfx-canvas-press-button canvas) btn
               (egfx-canvas-press-sx canvas) sx
               (egfx-canvas-press-sy canvas) sy
               (egfx-canvas-last-sx canvas) sx
               (egfx-canvas-last-sy canvas) sy
               (egfx-canvas-last-wx canvas) wx
               (egfx-canvas-last-wy canvas) wy
               (egfx-canvas-dragging-p canvas) nil)))
      ('pointer-up
       (let ((was-drag (egfx-canvas-dragging-p canvas))
             (pid (egfx-canvas-press-id canvas))
             (btn (or (plist-get raw-ev :button) (egfx-canvas-press-button canvas) 'left))
             (clicks (or (plist-get raw-ev :clicks) 1)))
         (setf (egfx-canvas-press-id canvas) nil
               (egfx-canvas-press-button canvas) nil
               (egfx-canvas-dragging-p canvas) nil)
         (if was-drag
             (egfx--canvas-emit
              canvas
              (list :canvas canvas :type 'drag-end :id pid :target pid
                    :data (egfx--canvas-item-data canvas pid)
                    :x sx :y sy :world-x wx :world-y wy
                    :button btn :modifiers mods)
              :on-drag-end (egfx-canvas-on-drag canvas))
           (let ((top (car (egfx-hit-test canvas sx sy))))
             (egfx--canvas-emit
              canvas
              (list :canvas canvas :type 'click :id top :target top
                    :data (egfx--canvas-item-data canvas top)
                    :x sx :y sy :world-x wx :world-y wy
                    :button btn :clicks clicks :modifiers mods)
              :on-click (egfx-canvas-on-click canvas))
             (when (>= clicks 2)
               (egfx--canvas-emit
                canvas
                (list :canvas canvas :type 'double-click :id top :target top
                      :data (egfx--canvas-item-data canvas top)
                      :x sx :y sy :world-x wx :world-y wy
                      :button btn :clicks clicks :modifiers mods)
                :on-double-click (egfx-canvas-on-double-click canvas)))))))
      ((or 'wheel 'pinch)
       (when (egfx-canvas-zoom-p canvas)
         (let* ((old-z (max 0.05 (float (egfx-canvas-cam-zoom canvas))))
                (factor (if (eq ty 'pinch)
                            (+ 1.0 (float (or (plist-get raw-ev :delta) 0.0)))
                          (exp (* (max -12.0 (min 12.0 (float (or (plist-get raw-ev :dy) 0.0))))
                                  0.025))))
                (new-z (min (float (egfx-canvas-max-zoom canvas))
                            (max (float (egfx-canvas-min-zoom canvas))
                                 (* old-z factor)))))
           (unless (= new-z old-z)
             ;; Anchor zoom around cursor position so world point stays fixed.
             (let ((new-cx (- wx (/ sx new-z)))
                   (new-cy (- wy (/ sy new-z))))
               (setf (egfx-canvas-cam-zoom canvas) new-z
                     (egfx-canvas-cam-x canvas) new-cx
                     (egfx-canvas-cam-y canvas) new-cy)
               (egfx--canvas-mark-dirty canvas)))))
       (let ((top (car (egfx-hit-test canvas sx sy))))
         (egfx--canvas-emit
          canvas
          (append (list :canvas canvas :id top :target top
                        :data (egfx--canvas-item-data canvas top)
                        :world-x wx :world-y wy)
                  raw-ev)
          :on-wheel (egfx-canvas-on-wheel canvas))))
      ((or 'key-down 'key-up)
       (when (functionp (egfx-canvas-on-key canvas))
         (funcall (egfx-canvas-on-key canvas)
                  (append (list :canvas canvas) raw-ev))))
      (_
       (when (functionp (egfx-canvas-on-native-event canvas))
         (funcall (egfx-canvas-on-native-event canvas)
                  (append (list :canvas canvas) raw-ev)))))))

;; ---------------------------------------------------------------------------
;; Pure-Elisp 60 FPS Animation & Frame Loop (0% Idle CPU when inactive)
;; ---------------------------------------------------------------------------

(defun egfx--ease (easing u)
  "Evaluate EASING curve at normalized progress U in 0..1."
  (let ((u (max 0.0 (min 1.0 (float u)))))
    (pcase easing
      ('linear u)
      ('ease-in (* u u))
      ('ease-in-out
       (if (< u 0.5)
           (* 4.0 u u u)
         (let ((k (+ (* -2.0 u) 2.0)))
           (- 1.0 (* 0.5 k k k)))))
      ('spring
       (if (>= u 1.0)
           1.0
         (- 1.0 (* (exp (* -6.0 u)) (cos (* 12.0 u))))))
      (_ ;; ease-out default
       (let ((k (- 1.0 u)))
         (- 1.0 (* k k k)))))))

(defun egfx--lerp-value (from to u color-p)
  "Interpolate between FROM and TO at progress U (color RGBA or float)."
  (if color-p
      (egfx--rgba-to-hex
       (list (+ (nth 0 from) (* (- (nth 0 to) (nth 0 from)) u))
             (+ (nth 1 from) (* (- (nth 1 to) (nth 1 from)) u))
             (+ (nth 2 from) (* (- (nth 2 to) (nth 2 from)) u))
             (+ (nth 3 from) (* (- (nth 3 to) (nth 3 from)) u))))
    (+ (float from) (* (- (float to) (float from)) u))))

(defun egfx--canvas-stop-loop (canvas)
  "Cancel CANVAS's internal animation/frame timer immediately."
  (when-let* ((tm (egfx-canvas-frame-timer canvas)))
    (cancel-timer tm)
    (setf (egfx-canvas-frame-timer canvas) nil)))

(defun egfx--canvas-visible-for-frame-p (canvas)
  "Return non-nil when CANVAS is visible and should run `:on-frame' ticks."
  (let ((surf (egfx-canvas-surface canvas)))
    (and (egfx--surface-live-p surf)
         (egfx-surface-visible surf)
         (or (not (egfx--native-backend-p (egfx-surface-backend surf)))
             (null (egfx-surface-anchor surf))
             (and (egfx-surface-last-geometry surf) t)))))

(defun egfx--canvas-loop-tick (canvas)
  "Run one animation + `egfx-on-frame' tick on CANVAS."
  (if (not (egfx-live-p canvas))
      (egfx--canvas-stop-loop canvas)
    (let* ((now (float-time))
           (start (or (egfx-canvas-frame-start-time canvas)
                      (setf (egfx-canvas-frame-start-time canvas) now)))
           (last (or (egfx-canvas-frame-last-time canvas) now))
           (dt (max 0.001 (min 0.1 (- now last))))
           (elapsed (- now start))
           (done-callbacks nil))
      (setf (egfx-canvas-frame-last-time canvas) now)
      ;; Advance active tweens and user frame callback in a single GPU batch.
      (egfx-batch canvas
        (let ((remaining nil))
          (dolist (tw (egfx-canvas-tweens canvas))
            (let* ((id (plist-get tw :id))
                   (entry (gethash id (egfx-canvas-items canvas))))
              (when entry
                (let* ((dur (max 0.001 (float (plist-get tw :duration))))
                       (raw-u (/ (- now (plist-get tw :start-time)) dur))
                       (u (egfx--ease (plist-get tw :easing) raw-u))
                       (spec (copy-sequence (cdr entry))))
                  (dolist (tr (plist-get tw :tracks))
                    (let ((k (nth 0 tr))
                          (from (nth 1 tr))
                          (to (nth 2 tr))
                          (col-p (nth 3 tr)))
                      (setq spec (plist-put spec k (egfx--lerp-value from to u col-p)))))
                  (setcdr entry spec)
                  (setf (egfx-canvas-dirty canvas) t)
                  (if (>= raw-u 1.0)
                      (when-let* ((cb (plist-get tw :on-done)))
                        (push (cons cb id) done-callbacks))
                    (push tw remaining))))))
          (setf (egfx-canvas-tweens canvas) (nreverse remaining)))
        (when-let* ((fn (egfx-canvas-on-frame-fn canvas)))
          (when (and (functionp fn) (egfx--canvas-visible-for-frame-p canvas))
            (condition-case nil
                (funcall fn canvas elapsed dt)
              (error nil)))))
      (dolist (pair (nreverse done-callbacks))
        (when (and (egfx-live-p canvas) (functionp (car pair)))
          (ignore-errors (funcall (car pair) canvas (cdr pair)))))
      ;; Auto-stop timer when idle (0% CPU).
      (unless (and (egfx-live-p canvas)
                   (or (egfx-canvas-tweens canvas)
                       (functionp (egfx-canvas-on-frame-fn canvas))))
        (egfx--canvas-stop-loop canvas)))))

(defun egfx--canvas-update-loop (canvas)
  "Start or stop CANVAS's animation timer automatically based on demand."
  (if (and (egfx-live-p canvas)
           (or (egfx-canvas-tweens canvas)
               (functionp (egfx-canvas-on-frame-fn canvas))))
      (unless (egfx-canvas-frame-timer canvas)
        (let ((interval (/ 1.0 (float (max 1 (min 120 (or (egfx-canvas-frame-fps canvas) 60)))))))
          (setf (egfx-canvas-frame-last-time canvas) (float-time)
                (egfx-canvas-frame-timer canvas)
                (run-with-timer interval interval #'egfx--canvas-loop-tick canvas))))
    (egfx--canvas-stop-loop canvas)))

;; ---------------------------------------------------------------------------
;; Public Lifecycle API
;; ---------------------------------------------------------------------------

(defun egfx--canvas-make-anchor (in columns rows width height margins x y)
  "Build internal anchor and optional owned overlay from `:in' spec IN.
Returns `(ANCHOR . OWNED-OVERLAY)'."
  (cond
   ((eq in 'detached)
    (cons nil nil))
   ((or (null in) (eq in 'point))
    (let* ((cols (max 1 (or columns 64)))
           (rws (max 1 (or rows 20)))
           (beg (point))
           (line (make-string cols ?\s)))
      (dotimes (i rws)
        (insert line)
        (when (< i (1- rws))
          (insert "\n")))
      (let ((ov (make-overlay beg (point) nil t nil)))
        (cons (egfx--make-anchor-overlay ov :columns cols :rows rws
                                         :pixel-width width :pixel-height height)
              ov))))
   ((windowp in)
    (cons (egfx--make-anchor-window in :margins (or margins '(0 0 0 0))) nil))
   ((overlayp in)
    (cons (egfx--make-anchor-overlay in :columns columns :rows rows
                                     :pixel-width width :pixel-height height)
          nil))
   ((framep in)
    (cons (egfx--make-anchor-frame in :x x :y y :width width :height height) nil))
   ((and (listp in) (plist-get in :rect-fn))
    (cons (apply #'egfx--make-anchor-custom in) nil))
   ((and (listp in) (= (length in) 3) (bufferp (nth 0 in)))
    (cons (egfx--make-anchor-region (nth 0 in) (nth 1 in) (nth 2 in)
                                    :columns columns :rows rows
                                    :pixel-width width :pixel-height height)
          nil))
   (t
    (user-error "Unsupported egfx-canvas :in target: %S" in))))

(cl-defun egfx-canvas
    (&key (in 'point)
          (columns 64)
          (rows 20)
          (width nil)
          (height nil)
          (margins '(0 0 0 0))
          (x 0)
          (y 0)
          (background "#0f172a")
          (corner-radius 0)
          (opacity 1.0)
          (transparent nil)
          (z-index 0)
          (pan nil)
          (zoom nil)
          (min-zoom 0.25)
          (max-zoom 4.0)
          (key-mode 'emacs)
          (occlusion nil)
          (multi-window 'mirror)
          (fallback nil)
          (backend nil)
          (on-click nil)
          (on-double-click nil)
          (on-hover nil)
          (on-drag nil)
          (on-wheel nil)
          (on-resize nil)
          (on-key nil)
          (on-focus-change nil)
          (on-native-event nil)
          (native-renderer nil)
          (native-args nil))
  "Create, mount, and return a pure-Elisp interactive `egfx-canvas'.
IN specifies where the canvas lives:
- `point' (default): inserts an inline COLUMNS x ROWS grid at point;
- a window: fills that window (respecting MARGINS `(TOP RIGHT BOTTOM LEFT)');
- an overlay or frame: pins to that overlay or frame;
- a plist with `:rect-fn': custom reactive layout;
- `detached': creates an unmounted canvas.

Pointer capture is configured automatically from PAN, ZOOM, callbacks, and
interactive items added via `egfx-add'.  KEY-MODE defaults to `emacs' so
Emacs keybindings always keep working; pass `raw' for physical game input.
ON-NATIVE-EVENT receives custom provider events emitted by NATIVE-RENDERER."
  (let* ((mounted (egfx--canvas-make-anchor in columns rows width height margins x y))
         (anchor (car mounted))
         (owned-ov (cdr mounted))
         (cv (egfx--canvas-make
              :background background
              :pan-p (and pan t)
              :zoom-p (and zoom t)
              :min-zoom (float (max 0.05 (or min-zoom 0.25)))
              :max-zoom (float (max 0.1 (or max-zoom 4.0)))
              :key-mode key-mode
              :on-click on-click
              :on-double-click on-double-click
              :on-hover on-hover
              :on-drag on-drag
              :on-wheel on-wheel
              :on-resize on-resize
              :on-key on-key
              :on-focus-change on-focus-change
              :on-native-event on-native-event
              :items (make-hash-table :test #'equal)))
         (pm (egfx--canvas-desired-pointer-mode cv))
         (surf (egfx--surface-create
                :backend backend
                :provider (or native-renderer 'egfx-2d)
                :provider-args native-args
                :width width
                :height height
                :transparent transparent
                :opacity opacity
                :corner-radius corner-radius
                :background (or background "#000000")
                :z-index z-index
                :pointer pm
                :keyboard key-mode
                :pacing 'on-demand
                :occlusion occlusion
                :multi-window multi-window
                :fallback fallback
                :owner-canvas cv
                :on-event (lambda (s ev) (egfx--canvas-handle-event cv s ev))
                :on-resize (lambda (_s w h _sc)
                             (when (functionp (egfx-canvas-on-resize cv))
                               (funcall (egfx-canvas-on-resize cv) cv w h)))
                :on-destroy (lambda (_s) (egfx-close cv)))))
    (setf (egfx-canvas-surface cv) surf)
    (when owned-ov
      (setf (egfx-surface-owned-overlay surf) owned-ov))
    (push cv egfx--canvases)
    (when anchor
      (egfx--attach surf anchor))
    cv))

(defun egfx-live-p (canvas)
  "Return non-nil when CANVAS is a live `egfx-canvas'."
  (and (egfx-canvas-p canvas)
       (egfx--surface-live-p (egfx-canvas-surface canvas))))

(defun egfx-close (canvas)
  "Close CANVAS idempotently, stopping animations and releasing all resources."
  (when (egfx-canvas-p canvas)
    (egfx--canvas-stop-loop canvas)
    (setf (egfx-canvas-tweens canvas) nil
          (egfx-canvas-on-frame-fn canvas) nil
          (egfx-canvas-hovered-id canvas) nil
          (egfx-canvas-focused-id canvas) nil
          (egfx-canvas-press-id canvas) nil
          (egfx-canvas-dragging-p canvas) nil)
    (when (hash-table-p (egfx-canvas-items canvas))
      (clrhash (egfx-canvas-items canvas)))
    (setq egfx--canvases (delq canvas egfx--canvases))
    (when-let* ((surf (egfx-canvas-surface canvas)))
      (setf (egfx-surface-on-destroy surf) nil)
      (egfx--surface-destroy surf)))
  t)

(defun egfx-canvas-size (canvas)
  "Return `(WIDTH . HEIGHT)' in logical pixels for CANVAS, or nil if unknown."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (let* ((surf (egfx-canvas-surface canvas))
         (w (and surf (egfx-surface-width surf)))
         (h (and surf (egfx-surface-height surf))))
    (when (and w h)
      (cons w h))))

(defun egfx-canvas-info (canvas)
  "Return a detached status plist describing CANVAS."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (let* ((surf (egfx-canvas-surface canvas))
         (sinfo (and surf (egfx--surface-info surf))))
    (append sinfo
            (list :item-count (hash-table-count (egfx-canvas-items canvas))
                  :camera (list :x (egfx-canvas-cam-x canvas)
                                :y (egfx-canvas-cam-y canvas)
                                :zoom (egfx-canvas-cam-zoom canvas))
                  :animating (and (or (egfx-canvas-tweens canvas)
                                      (functionp (egfx-canvas-on-frame-fn canvas)))
                                  t)))))

(defun egfx-configure (canvas &rest options)
  "Update presentation or interaction OPTIONS on live CANVAS."
  (unless (egfx-live-p canvas)
    (user-error "Cannot configure a closed egfx canvas"))
  (let ((surf (egfx-canvas-surface canvas))
        (surf-opts nil))
    (when (plist-member options :background)
      (let ((bg (plist-get options :background)))
        (setf (egfx-canvas-background canvas) bg)
        (setq surf-opts (plist-put surf-opts :background (or bg "#000000")))))
    (dolist (k '(:transparent :opacity :corner-radius :z-index :visible
                 :occlusion :multi-window))
      (when (plist-member options k)
        (setq surf-opts (plist-put surf-opts k (plist-get options k)))))
    (when (plist-member options :pan)
      (setf (egfx-canvas-pan-p canvas) (and (plist-get options :pan) t)))
    (when (plist-member options :zoom)
      (setf (egfx-canvas-zoom-p canvas) (and (plist-get options :zoom) t)))
    (when (plist-member options :min-zoom)
      (setf (egfx-canvas-min-zoom canvas) (float (max 0.05 (plist-get options :min-zoom)))))
    (when (plist-member options :max-zoom)
      (setf (egfx-canvas-max-zoom canvas) (float (max 0.1 (plist-get options :max-zoom)))))
    (when (plist-member options :key-mode)
      (let ((km (plist-get options :key-mode)))
        (setf (egfx-canvas-key-mode canvas) km)
        (setq surf-opts (plist-put surf-opts :keyboard km))))
    (when (plist-member options :on-click)
      (setf (egfx-canvas-on-click canvas) (plist-get options :on-click)))
    (when (plist-member options :on-double-click)
      (setf (egfx-canvas-on-double-click canvas) (plist-get options :on-double-click)))
    (when (plist-member options :on-hover)
      (setf (egfx-canvas-on-hover canvas) (plist-get options :on-hover)))
    (when (plist-member options :on-drag)
      (setf (egfx-canvas-on-drag canvas) (plist-get options :on-drag)))
    (when (plist-member options :on-wheel)
      (setf (egfx-canvas-on-wheel canvas) (plist-get options :on-wheel)))
    (when (plist-member options :on-resize)
      (setf (egfx-canvas-on-resize canvas) (plist-get options :on-resize)))
    (when (plist-member options :on-key)
      (setf (egfx-canvas-on-key canvas) (plist-get options :on-key)))
    (when (plist-member options :on-focus-change)
      (setf (egfx-canvas-on-focus-change canvas) (plist-get options :on-focus-change)))
    (when (plist-member options :on-native-event)
      (setf (egfx-canvas-on-native-event canvas) (plist-get options :on-native-event)))
    (setq surf-opts (plist-put surf-opts :pointer (egfx--canvas-desired-pointer-mode canvas)))
    (apply #'egfx--surface-configure surf surf-opts)
    (when (and (plist-member options :background)
               (> (hash-table-count (egfx-canvas-items canvas)) 0))
      (egfx--canvas-mark-dirty canvas)))
  canvas)

(defun egfx-native-call (canvas method &rest args)
  "Invoke a custom native renderer command METHOD with ARGS on live CANVAS.
METHOD is a symbol or string handled by the canvas's `:native-renderer'
provider.  Return the provider's result, or nil on non-native backends
except `mock' (which records the call and returns t)."
  (unless (egfx-live-p canvas)
    (user-error "Cannot invoke native command on a closed egfx canvas"))
  (apply #'egfx--surface-call (egfx-canvas-surface canvas) method args))

(defun egfx-refresh (&optional target)
  "Synchronize geometry and floating-panel occlusion holes for TARGET.
TARGET may be nil (refresh all live canvases), an `egfx-canvas', a window,
or a buffer.  When TARGET is a live canvas, also requests an immediate repaint."
  (cond
   ((egfx-canvas-p target)
    (when (egfx-live-p target)
      (let ((surf (egfx-canvas-surface target)))
        (egfx--sync surf)
        (egfx--surface-invalidate surf))))
   (t
    (egfx--sync target)))
  t)

(defmacro egfx-with-canvas (binding &rest body)
  "Bind an `egfx-canvas' created from BINDING, run BODY, then close it.
BINDING has the form `(VAR . CANVAS-ARGS)' passed to `egfx-canvas'."
  (declare (indent 1) (debug ((symbolp &rest form) body)))
  (let ((var (car binding))
        (args (cdr binding)))
    `(let ((,var (egfx-canvas ,@args)))
       (unwind-protect
           (progn ,@body)
         (egfx-close ,var)))))

;; ---------------------------------------------------------------------------
;; Public Retained Graphics, Connectors & Stateless Draw API
;; ---------------------------------------------------------------------------

(defun egfx-add (canvas id type &rest props)
  "Insert or replace named item ID of TYPE with PROPS in CANVAS.
TYPE is one of `:box', `:circle', `:line', `:polyline', `:curve',
`:triangle', `:polygon', `:arc', `:pie', `:text', or `:image'.
Supports `:at', `:size', `:draggable', `:hover-style', `:focus-style',
and 1-arg callbacks (`:on-click', `:on-hover', `:on-drag', etc.)."
  (unless (egfx-live-p canvas)
    (user-error "Cannot add item to a closed egfx canvas"))
  (let* ((norm-type (egfx--canvas-norm-type type))
         (raw-props (cond
                     ((and (eq norm-type 'text) (stringp (car props)))
                      (cons :text props))
                     ((and (eq norm-type 'image) (stringp (car props)))
                      (cons :file props))
                     (t props)))
         (norm-props (plist-put (egfx--canvas-normalize-props raw-props) :type norm-type))
         (items (egfx-canvas-items canvas))
         (existing (gethash id items))
         (order (if existing (car existing)
                  (cl-incf (egfx-canvas-order-counter canvas)))))
    (puthash id (cons order norm-props) items)
    (egfx--canvas-sync-pointer-mode canvas)
    (egfx--canvas-mark-dirty canvas)
    id))

(defun egfx-connect (canvas id from-id to-id &rest props)
  "Connect items FROM-ID and TO-ID with a live-routing connector ID in CANVAS.
Automatically updates endpoints whenever FROM-ID or TO-ID moves via drag,
`egfx-update', or `egfx-animate'.  PROPS accepts `:curve' (default t),
`:arrow' (default t), `:stroke', `:line-width', `:z' (default -10),
`:highlight-on-related' (default t), `:highlight-stroke', and `:on-click'."
  (unless (egfx-live-p canvas)
    (user-error "Cannot connect items on a closed egfx canvas"))
  (let* ((base (egfx--canvas-normalize-props props))
         (spec (egfx--canvas-merge-plist
                (list :type 'connector
                      :from-id from-id
                      :to-id to-id
                      :curve t
                      :arrow t
                      :z -10
                      :stroke "#475569"
                      :line-width 2.0
                      :highlight-on-related t)
                base))
         (items (egfx-canvas-items canvas))
         (existing (gethash id items))
         (order (if existing (car existing)
                  (cl-incf (egfx-canvas-order-counter canvas)))))
    (puthash id (cons order spec) items)
    (egfx--canvas-sync-pointer-mode canvas)
    (egfx--canvas-mark-dirty canvas)
    id))

(defun egfx-update (canvas id &rest props)
  "Update PROPS on existing item ID in CANVAS, then flush if unbatched."
  (unless (egfx-live-p canvas)
    (user-error "Cannot update item on a closed egfx canvas"))
  (let ((entry (gethash id (egfx-canvas-items canvas))))
    (unless entry
      (user-error "Unknown canvas item id: %S" id))
    (let ((norm (egfx--canvas-normalize-props props)))
      (setcdr entry (egfx--canvas-merge-plist (cdr entry) norm)))
    (egfx--canvas-sync-pointer-mode canvas)
    (egfx--canvas-mark-dirty canvas)
    id))

(defun egfx-remove (canvas id)
  "Remove item or connector ID from CANVAS."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (when (gethash id (egfx-canvas-items canvas))
    (remhash id (egfx-canvas-items canvas))
    (when (equal (egfx-canvas-hovered-id canvas) id)
      (setf (egfx-canvas-hovered-id canvas) nil))
    (when (equal (egfx-canvas-focused-id canvas) id)
      (setf (egfx-canvas-focused-id canvas) nil))
    (when (equal (egfx-canvas-press-id canvas) id)
      (setf (egfx-canvas-press-id canvas) nil))
    (setf (egfx-canvas-tweens canvas)
          (cl-remove-if (lambda (tw) (equal (plist-get tw :id) id))
                        (egfx-canvas-tweens canvas)))
    (egfx--canvas-sync-pointer-mode canvas)
    (egfx--canvas-update-loop canvas)
    (egfx--canvas-mark-dirty canvas))
  t)

(defun egfx-get (canvas id)
  "Return a detached copy of item ID's property plist in CANVAS, or nil."
  (when-let* ((entry (and (egfx-canvas-p canvas)
                          (gethash id (egfx-canvas-items canvas)))))
    (copy-sequence (cdr entry))))

(defun egfx-clear (canvas)
  "Remove all items, connectors, and active animations from CANVAS."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (clrhash (egfx-canvas-items canvas))
  (setf (egfx-canvas-hovered-id canvas) nil
        (egfx-canvas-focused-id canvas) nil
        (egfx-canvas-press-id canvas) nil
        (egfx-canvas-dragging-p canvas) nil
        (egfx-canvas-tweens canvas) nil)
  (egfx--canvas-sync-pointer-mode canvas)
  (egfx--canvas-update-loop canvas)
  (egfx--canvas-mark-dirty canvas)
  t)

(defun egfx-draw (canvas items)
  "Draw declarative 2D vector, image, and text ITEMS directly on CANVAS.
Ideal for charts, custom visualizers, and 60 FPS `egfx-on-frame' loops."
  (unless (egfx-live-p canvas)
    (user-error "Cannot draw on a closed egfx canvas"))
  (egfx--2d-submit (egfx-canvas-surface canvas) items))

;; ---------------------------------------------------------------------------
;; Public Camera, Hit-Testing & Emacs Logical Focus API
;; ---------------------------------------------------------------------------

(cl-defun egfx-camera (canvas &key x y zoom center-on)
  "Query or update CANVAS's camera origin (X, Y) and ZOOM.
When called with no keyword arguments, return `(:x X :y Y :zoom Z)'.
When CENTER-ON is an item ID, centers the viewport on that item."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (let ((changed nil))
    (when zoom
      (setf (egfx-canvas-cam-zoom canvas)
            (min (float (egfx-canvas-max-zoom canvas))
                 (max (float (egfx-canvas-min-zoom canvas)) (float zoom)))
            changed t))
    (when x
      (setf (egfx-canvas-cam-x canvas) (float x) changed t))
    (when y
      (setf (egfx-canvas-cam-y canvas) (float y) changed t))
    (when center-on
      (when-let* ((entry (gethash center-on (egfx-canvas-items canvas)))
                  (bounds (egfx--canvas-item-bounds (cdr entry))))
        (let* ((sz (or (egfx-canvas-size canvas) '(640.0 . 400.0)))
               (z (max 0.05 (float (egfx-canvas-cam-zoom canvas))))
               (cx (nth 4 bounds))
               (cy (nth 5 bounds)))
          (setf (egfx-canvas-cam-x canvas) (- cx (/ (* 0.5 (float (car sz))) z))
                (egfx-canvas-cam-y canvas) (- cy (/ (* 0.5 (float (cdr sz))) z))
                changed t))))
    (when changed
      (egfx--canvas-mark-dirty canvas)))
  (list :x (egfx-canvas-cam-x canvas)
        :y (egfx-canvas-cam-y canvas)
        :zoom (egfx-canvas-cam-zoom canvas)))

(defun egfx-hit-test (canvas sx sy)
  "Return list of interactive item IDs under canvas-local (SX, SY), topmost first."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (let* ((world (egfx--canvas-screen-to-world canvas sx sy))
         (wx (car world))
         (wy (cdr world))
         (entries (nreverse (egfx--canvas-sorted-entries canvas)))
         (hits nil))
    (dolist (e entries)
      (let ((id (nth 0 e))
            (spec (nth 2 e)))
        (when (and (not (and (plist-member spec :visible) (null (plist-get spec :visible))))
                   (egfx--canvas-item-interactive-p spec)
                   (egfx--canvas-item-hit-p canvas spec wx wy))
          (push id hits))))
    (nreverse hits)))

(defun egfx-focus (canvas id)
  "Set Emacs logical focus in CANVAS to item ID (or nil)."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (let ((prev (egfx-canvas-focused-id canvas)))
    (unless (equal prev id)
      (let* ((prev-spec (and prev (cdr (gethash prev (egfx-canvas-items canvas)))))
             (next-spec (and id (cdr (gethash id (egfx-canvas-items canvas)))))
             (need-redraw
              (or (and prev-spec (plist-get prev-spec :focus-style))
                  (and next-spec (plist-get next-spec :focus-style))
                  (egfx--canvas-has-related-connector-p canvas prev)
                  (egfx--canvas-has-related-connector-p canvas id))))
        (setf (egfx-canvas-focused-id canvas) id)
        (when need-redraw
          (egfx--canvas-mark-dirty canvas))
        (when (functionp (egfx-canvas-on-focus-change canvas))
          (funcall (egfx-canvas-on-focus-change canvas)
                   (list :canvas canvas
                         :type 'focus-change
                         :id id
                         :target id
                         :previous prev
                         :data (egfx--canvas-item-data canvas id)))))))
  id)

(defun egfx-focused (canvas)
  "Return the currently focused item ID in CANVAS, or nil."
  (and (egfx-canvas-p canvas) (egfx-canvas-focused-id canvas)))

(defun egfx-focus-next (canvas &optional backward)
  "Cycle Emacs logical focus to the next (or previous if BACKWARD) item."
  (unless (egfx-canvas-p canvas)
    (user-error "Expected an egfx-canvas: %S" canvas))
  (let ((focusables nil))
    (maphash (lambda (id entry)
               (let ((spec (cdr entry)))
                 (when (egfx--canvas-item-focusable-p spec)
                   (push (list id
                               (float (or (plist-get spec :y) (plist-get spec :cy) 0))
                               (float (or (plist-get spec :x) (plist-get spec :cx) 0))
                               (car entry))
                         focusables))))
             (egfx-canvas-items canvas))
    (setq focusables
          (sort focusables
                (lambda (a b)
                  (cond
                   ((/= (nth 1 a) (nth 1 b)) (< (nth 1 a) (nth 1 b)))
                   ((/= (nth 2 a) (nth 2 b)) (< (nth 2 a) (nth 2 b)))
                   (t (< (nth 3 a) (nth 3 b)))))))
    (let* ((ids (mapcar #'car focusables))
           (n (length ids))
           (cur (egfx-canvas-focused-id canvas))
           (idx (and cur (cl-position cur ids :test #'equal)))
           (next-id (cond
                     ((= n 0) nil)
                     ((null idx) (if backward (car (last ids)) (car ids)))
                     (backward (nth (mod (1- idx) n) ids))
                     (t (nth (mod (1+ idx) n) ids)))))
      (egfx-focus canvas next-id))))

;; ---------------------------------------------------------------------------
;; Public Pure-Elisp Animation & Frame Loop API
;; ---------------------------------------------------------------------------

(defconst egfx--anim-color-keys '(:fill :stroke :text-color :subtext-color :color)
  "Item property keys interpolated as RGBA colors by `egfx-animate'.")

(defun egfx-animate (canvas id &rest props)
  "Smoothly animate item ID's properties in CANVAS at 60 FPS.
PROPS contains target properties (`:at', `:size', `:x', `:y', `:w', `:h',
`:radius', `:opacity', `:line-width', `:start', `:sweep', `:fill', `:stroke')
plus optional `:duration' (seconds, default 0.25), `:easing' (`linear',
`ease-in', `ease-out', `ease-in-out', or `spring'), and `:on-done'
callback `(lambda (canvas id) ...)'.  Automatically stops at 0% CPU when done."
  (unless (egfx-live-p canvas)
    (user-error "Cannot animate item on a closed egfx canvas"))
  (when-let* ((entry (gethash id (egfx-canvas-items canvas))))
    (let* ((props (if (and (consp (car props)) (keywordp (caar props)))
                      (append (car props) (cdr props))
                    props))
           (duration (float (or (plist-get props :duration) 0.25)))
           (easing (or (plist-get props :easing) 'ease-out))
           (on-done (plist-get props :on-done))
           (clean (let ((out nil) (rest props))
                    (while rest
                      (unless (memq (car rest) '(:duration :easing :on-done))
                        (setq out (nconc out (list (car rest) (cadr rest)))))
                      (setq rest (cddr rest)))
                    (egfx--canvas-normalize-props out)))
           (spec (cdr entry))
           (tracks nil)
           (track-keys nil)
           (rest clean))
      (while rest
        (let ((k (car rest))
              (target (cadr rest)))
          (cond
           ((memq k egfx--anim-color-keys)
            (let ((from-c (egfx--parse-color-rgba (or (plist-get spec k) "#00000000") 1.0))
                  (to-c (egfx--parse-color-rgba target 1.0)))
              (push (list k from-c to-c t) tracks)
              (push k track-keys)))
           ((numberp target)
            (let ((from-v (float (or (plist-get spec k)
                                     (if (eq k :opacity) 1.0 0.0)))))
              (push (list k from-v (float target) nil) tracks)
              (push k track-keys)))))
        (setq rest (cddr rest)))
      (when tracks
        (if (<= duration 0.0)
            (progn
              (apply #'egfx-update canvas id clean)
              (when (functionp on-done)
                (funcall on-done canvas id)))
          ;; Cancel any conflicting tracks for the same item.
          (let ((kept nil))
            (dolist (tw (egfx-canvas-tweens canvas))
              (if (not (equal (plist-get tw :id) id))
                  (push tw kept)
                (let ((rem (cl-remove-if (lambda (tr) (memq (nth 0 tr) track-keys))
                                         (plist-get tw :tracks))))
                  (when rem
                    (push (plist-put (copy-sequence tw) :tracks rem) kept)))))
            (push (list :id id
                        :start-time (float-time)
                        :duration duration
                        :easing easing
                        :on-done on-done
                        :tracks (nreverse tracks))
                  kept)
            (setf (egfx-canvas-tweens canvas) (nreverse kept)))
          (egfx--canvas-update-loop canvas)))))
  id)

(defun egfx-on-frame (canvas fn &optional fps)
  "Run FN every frame on CANVAS at target FPS (default 60).
FN is called as `(funcall FN CANVAS ELAPSED DT)' while CANVAS is live and
visible.  Pass FN as nil to stop the frame loop and return to 0% idle CPU."
  (unless (egfx-live-p canvas)
    (user-error "Cannot register frame callback on a closed egfx canvas"))
  (when (and fn (not (functionp fn)))
    (user-error "Frame callback must be a function or nil: %S" fn))
  (let ((new-fps (max 1 (min 120 (round (or fps (egfx-canvas-frame-fps canvas) 60))))))
    (when (and (egfx-canvas-frame-timer canvas)
               (/= new-fps (egfx-canvas-frame-fps canvas)))
      (egfx--canvas-stop-loop canvas))
    (setf (egfx-canvas-frame-fps canvas) new-fps
          (egfx-canvas-on-frame-fn canvas) fn)
    (when fn
      (setf (egfx-canvas-frame-start-time canvas) (float-time)
            (egfx-canvas-frame-last-time canvas) (float-time)))
    (egfx--canvas-update-loop canvas))
  canvas)

;; ---------------------------------------------------------------------------
;; Public Direct Pixel & Snapshot API
;; ---------------------------------------------------------------------------

(cl-defun egfx-present-pixels (canvas bytes width height &key (format 'rgba8) stride file)
  "Present raw pixel BYTES (or raw pixel FILE) of WIDTH x HEIGHT on live CANVAS.
FORMAT is `rgba8' (default), `bgra8', `rgb24', or `gray8'.  When FILE is given
on a native GPU canvas, BYTES may be nil and the native module reads FILE
directly into its staging buffer with zero Elisp heap allocation."
  (unless (egfx-live-p canvas)
    (user-error "Cannot present pixels on a closed egfx canvas"))
  (egfx--surface-present-pixels
   (egfx-canvas-surface canvas) bytes width height
   :format format :stride stride :file file))

(cl-defun egfx-snapshot (canvas &key width height (format 'image))
  "Capture the current rendered picture of live CANVAS without disk I/O.
FORMAT is `image' (Emacs image spec, default), `rgba8', or `tiff'."
  (unless (egfx-live-p canvas)
    (user-error "Cannot snapshot a closed egfx canvas"))
  (egfx--surface-snapshot
   (egfx-canvas-surface canvas) :width width :height height :format format))

(provide 'egfx-canvas)
;;; egfx-canvas.el ends here
