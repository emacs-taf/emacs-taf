;;; ebox-query.el --- Geometry queries, hit testing, occlusion, and selectors -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Read-only geometry, box-metrics, row-span, buffer-bound, paint-snapshot,
;; hit-testing, style inspection, and ECSS selector queries over mounted Ebox
;; trees.  Caches pre-sorted overlay occlusion intervals once per flush on
;; `ebox-mount' for fast visibility checks during focus traversal and bounds.

;;; Code:

(require 'cl-lib)
(require 'ecss)
(require 'ebox-style)
(require 'ebox-style-scope)
(require 'ebox-measure)
(require 'ebox-image)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-paint)
(require 'ebox-writer)
(require 'ebox-buffer)

;;;; Geometry and box-model queries

(defun ebox-node-root-line (node)
  "Return the root line of NODE's border-box top, or nil when not laid out."
  (when (and (ebox-node-layout node) (ebox-node-cs node))
    (+ (ebox--item-top-in-root node) (ebox-geo-mt (ebox-node-layout node)))))

(defun ebox-node-geometry (node)
  "Return NODE's border box as a plist (:x :y :width :height).
X and WIDTH are pixels, Y and HEIGHT root lines; nil when not laid out."
  (let ((geo (ebox-node-layout node)))
    (when (and geo (ebox-node-cs node))
      (let ((xy (ebox--root-xy node)))
        (list :x (+ (car xy) (ebox-geo-ml geo))
              :y (+ (ebox--item-top-in-root node) (ebox-geo-mt geo))
              :width (ebox-geo-bw geo)
              :height (ebox-geo-bh geo))))))

(defun ebox-node-box-metrics (node)
  "Return resolved box-model metrics for laid-out NODE, or nil."
  (ebox--check-node node)
  (let ((geo (ebox-node-layout node))
        (cs (ebox-node-cs node))
        (rect (ebox-node-geometry node)))
    (when (and geo cs rect)
      (list :x (plist-get rect :x)
            :y (plist-get rect :y)
            :margin (list :top (ebox-geo-mt geo)
                          :right (ebox-geo-mr geo)
                          :bottom (ebox-geo-mb geo)
                          :left (ebox-geo-ml geo))
            :border (list :top (if (ebox-cs-btop cs) 1 0)
                          :right (ebox-geo-br geo)
                          :bottom (if (ebox-cs-bbot cs) 1 0)
                          :left (ebox-geo-bl geo))
            :padding (list :top (ebox-geo-pt geo)
                           :right (ebox-geo-pr geo)
                           :bottom (ebox-geo-pb geo)
                           :left (ebox-geo-pl geo))
            :border-box (list :width (ebox-geo-bw geo)
                              :height (ebox-geo-bh geo))
            :content-box (list :width (ebox-geo-cw geo)
                               :height (ebox-geo-ch geo))
            :viewport-height (ebox-geo-vh geo)
            :scroll (ebox-geo-scroll geo)
            :layout-kind (ebox-geo-kind geo)
            :gap (ebox-geo-gap geo)
            :natural-width (ebox-geo-nat geo)))))

(defun ebox--clip-vertical-band (node mount)
  "Return (TOP . BOTTOM) 0-based visible line band for NODE inside MOUNT."
  (let ((top 0)
        (bot (ebox-mount-lines mount))
        (cur (ebox-node-parent node)))
    (while cur
      (when-let* ((cs (ebox-node-cs cur))
                  ((memq (ebox-cs-overflow cs) '(scroll auto hidden)))
                  (rect (ebox-node-geometry cur)))
        (let ((ct (plist-get rect :y))
              (cb (+ (plist-get rect :y) (max 0 (plist-get rect :height)))))
          (setq top (max top ct)
                bot (min bot cb))))
      (setq cur (ebox-node-parent cur)))
    (cons top bot)))

(defun ebox--pos-at-x (bol x)
  "Return the buffer position at pixel X of the line starting at BOL."
  (let* ((eol (save-excursion (goto-char bol) (line-end-position)))
         (string (buffer-substring bol eol)))
    (+ bol (car (ebox--px-cut string x 0 0)))))

(defun ebox--text-row-span-at-line (node row)
  "Return `(ROW BEG . END)' for text NODE on the current buffer line, or nil."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (run (text-property-any bol eol 'ebox-node node)))
    (when run
      (let ((stop eol))
        (while (and (> stop run)
                    (not (eq (get-text-property (1- stop) 'ebox-node) node)))
          (setq stop (1- stop)))
        (while (and (> stop run)
                    (eq (car-safe (get-text-property (1- stop) 'display)) 'space))
          (setq stop (1- stop)))
        (when (> stop run)
          (cons row (cons run stop)))))))

(defun ebox--text-row-spans (node mount)
  "Return per-line (LINE BEG . END) spans for text NODE in MOUNT."
  (let* ((parent (ebox-node-parent node))
         (geometry (and parent (ebox-node-geometry parent))))
    (when (and geometry (> (plist-get geometry :height) 0))
      (pcase-let* ((`(,clip-top . ,clip-bot) (ebox--clip-vertical-band parent mount))
                   (y (plist-get geometry :y))
                   (top (max y clip-top))
                   (bot (min (+ y (plist-get geometry :height)) clip-bot))
                   (spans nil))
        (when (< top bot)
          (with-current-buffer (ebox-mount-buffer mount)
            (save-excursion
              (ebox--goto-line mount top)
              (let ((row top))
                (while (< row bot)
                  (when-let* ((span (ebox--text-row-span-at-line node row)))
                    (push span spans))
                  (setq row (1+ row))
                  (when (< row bot) (forward-line 1)))))))
        (nreverse spans)))))

(defun ebox--node-visible-p (node)
  "Return non-nil when NODE and its ancestors paint."
  (let ((ok t))
    (while (and ok node)
      (when (or (null (ebox-node-cs node)) (ebox--hidden-p node)
                (and (ebox--abs-p node) (not (ebox-node-placed node))))
        (setq ok nil))
      (setq node (ebox-node-parent node)))
    ok))

(defun ebox--node-slotted-p (node)
  "Return non-nil when NODE owns cells in its mount's buffer."
  (let ((ok t))
    (while (and ok node)
      (when (or (null (ebox-node-cs node))
                (and (ebox--abs-p node)
                     (or (ebox--hidden-p node) (not (ebox-node-placed node)))))
        (setq ok nil))
      (setq node (ebox-node-parent node)))
    ok))

(defun ebox--box-row-span-at-line (row x right)
  "Return `(ROW BEG . END)' for pixel span X..RIGHT on current line, or nil."
  (let* ((bol (line-beginning-position))
         (eol (line-end-position))
         (beg (min eol (max bol (ebox--pos-at-x bol x))))
         (end (min eol (max beg (ebox--pos-at-x bol right)))))
    (when (< beg end)
      (cons row (cons beg end)))))

(defun ebox-node-row-spans (node)
  "Return exact painted (LINE BEG . END) buffer spans for visible rows of NODE."
  (ebox--check-node node)
  (let ((mount (ebox--mount-of node)))
    (when mount
      (if (ebox-node-text-p node)
          (ebox--text-row-spans node mount)
        (let ((geometry (ebox-node-geometry node)))
          (when (and geometry (> (plist-get geometry :height) 0)
                     (> (plist-get geometry :width) 0)
                     (ebox--node-slotted-p node))
            (pcase-let* ((`(,clip-top . ,clip-bot) (ebox--clip-vertical-band node mount))
                         (y (plist-get geometry :y))
                         (top (max y clip-top))
                         (bot (min (+ y (plist-get geometry :height)) clip-bot))
                         (x (plist-get geometry :x))
                         (right (+ x (plist-get geometry :width)))
                         (spans nil))
              (when (< top bot)
                (with-current-buffer (ebox-mount-buffer mount)
                  (save-excursion
                    (ebox--goto-line mount top)
                    (let ((row top))
                      (while (< row bot)
                        (when-let* ((span (ebox--box-row-span-at-line row x right)))
                          (push span spans))
                        (setq row (1+ row))
                        (when (< row bot) (forward-line 1)))))))
              (nreverse spans))))))))

;;;; Pre-computed & sorted overlay occlusion cache

(defun ebox--sorted-host-overlays (host)
  "Return HOST's live placed visible overlays in descending paint order."
  (let (active)
    (dolist (ov (ebox-node-overlays host))
      (when (and (ebox-node-placed ov) (ebox-node-layout ov)
                 (ebox-node-cs ov) (eq (ebox-node-host ov) host)
                 (not (ebox--hidden-p ov)))
        (push ov active)))
    (when active
      (nreverse
       (sort (nreverse active)
             (lambda (a b) (< (ebox-cs-z (ebox-node-cs a))
                              (ebox-cs-z (ebox-node-cs b)))))))))

(defun ebox--collect-occlusion (node rx0 rx1 ry0 ry1 rects host-overlays)
  "Walk NODE collecting reachable overlay rects and pre-sorted host tables.
RX0..RX1 and RY0..RY1 bound pixels/lines reachable in NODE from above."
  (let ((geo (ebox-node-layout node)))
    (when (and geo (ebox-node-cs node))
      (let* ((origin (ebox--root-xy node))
             (ox (car origin))
             (oy (cdr origin))
             (sorted (ebox--sorted-host-overlays node)))
        (when sorted
          (puthash node sorted host-overlays)
          (dolist (ov sorted)
            (let* ((vx0 (+ ox (ebox-geo-ml geo) (ebox-node-x ov)))
                   (vy0 (+ oy (ebox-geo-mt geo) (ebox-node-y ov)))
                   (cx0 (max rx0 vx0))
                   (cx1 (min rx1 (+ vx0 (ebox-node-w ov))))
                   (cy0 (max ry0 vy0))
                   (cy1 (min ry1 (+ vy0 (ebox-node-h ov)))))
              (when (and (< cx0 cx1) (< cy0 cy1))
                (push (list cx0 cx1 cy0 cy1 ov) rects)
                (setq rects (ebox--collect-occlusion
                             ov cx0 cx1 cy0 cy1 rects host-overlays))))))
        (when (memq (ebox-geo-kind geo) '(stack pos))
          (let* ((cx (+ ox (ebox-geo-ml geo) (ebox-geo-bl geo) (ebox-geo-pl geo)))
                 (cy (+ oy (ebox-geo-mt geo) (ebox-geo-pt geo)))
                 (bx0 (max rx0 cx))
                 (bx1 (min rx1 (+ cx (ebox-geo-cw geo))))
                 (by0 (max ry0 cy))
                 (by1 (min ry1 (+ cy (ebox-geo-vh geo)))))
            (when (and (< bx0 bx1) (< by0 by1))
              (ebox--do-items (item geo)
                (when (ebox-node-p item)
                  (let* ((ix0 (+ cx (ebox-node-x item)))
                         (iy0 (+ cy (- (ebox--item-y item) (ebox-geo-scroll geo))))
                         (nx0 (max bx0 ix0))
                         (nx1 (min bx1 (+ ix0 (ebox-node-w item))))
                         (ny0 (max by0 iy0))
                         (ny1 (min by1 (+ iy0 (ebox-node-h item)))))
                    (when (and (< nx0 nx1) (< ny0 ny1))
                      (setq rects (ebox--collect-occlusion
                                   item nx0 nx1 ny0 ny1 rects host-overlays))))))))))
      rects)))

(defun ebox--occlusion-cache (mount)
  "Return cached overlay occlusion index for MOUNT, building once per flush.
Returns `none' when no placed visible overlays exist, else
`(SORTED-RECTS . HOST-OVERLAYS-HT)' with SORTED-RECTS ordered by ascending X0."
  (or (ebox-mount-occlusion-cache mount)
      (let* ((root (ebox-mount-root mount))
             (host-overlays (make-hash-table :test #'eq))
             (rects (and root (ebox-node-layout root)
                         (ebox--collect-occlusion
                          root most-negative-fixnum most-positive-fixnum
                          most-negative-fixnum most-positive-fixnum
                          nil host-overlays)))
             (cache (if rects
                        (cons (sort rects (lambda (a b) (< (car a) (car b))))
                              host-overlays)
                      'none)))
        (setf (ebox-mount-occlusion-cache mount) cache))))

(defun ebox--clip-chain (node)
  "Return list of nodes from root down to NODE along `ebox--clip-parent'."
  (let ((chain nil) (cur node))
    (while cur
      (push cur chain)
      (setq cur (ebox--clip-parent cur)))
    chain))

(defun ebox--overlay-occludes-p (ov node host-overlays)
  "Return non-nil when overlay OV paints above NODE at overlapping cells.
HOST-OVERLAYS maps each host node to its descending paint-order overlays."
  (unless (or (ebox-node-ancestor-p ov node)
              (ebox-node-ancestor-p node ov))
    (let ((ca (ebox--clip-chain ov))
          (cb (ebox--clip-chain node))
          (lca nil))
      (while (and ca cb (eq (car ca) (car cb)))
        (setq lca (pop ca) cb (cdr cb)))
      (when (and lca ca cb)
        (let* ((ba (car ca))
               (bb (car cb))
               (overlays (gethash lca host-overlays))
               (a-tail (memq ba overlays))
               (b-tail (memq bb overlays)))
          (cond
           ((and a-tail b-tail) (and (memq bb a-tail) t))
           (a-tail t)
           (b-tail nil)
           (t (let* ((geo (ebox-node-layout lca))
                     (items (and geo (ebox-geo-items geo))))
                (and (vectorp items)
                     (let ((ia (cl-position ba items :test #'eq :end (ebox-geo-n geo)))
                           (ib (cl-position bb items :test #'eq :end (ebox-geo-n geo))))
                       (and ia ib (< ia ib))))))))))))

(defun ebox--uncovered-x (node mount geometry)
  "Return the first pixel X on NODE's first line not covered by an overlay.
Uses MOUNT's pre-sorted overlay occlusion intervals built once per flush."
  (let* ((line (plist-get geometry :y))
         (x (plist-get geometry :x))
         (end (+ x (plist-get geometry :width))))
    (when (< x end)
      (let ((cache (ebox--occlusion-cache mount)))
        (if (eq cache 'none)
            x
          (let ((rects (car cache))
                (host-overlays (cdr cache))
                (cur x))
            (catch 'done
              (dolist (rect rects)
                (let ((ox0 (car rect)))
                  (when (> ox0 cur) (throw 'done cur))
                  (let ((ox1 (nth 1 rect))
                        (oy0 (nth 2 rect))
                        (oy1 (nth 3 rect))
                        (ov (nth 4 rect)))
                    (when (and (<= oy0 line) (< line oy1) (> ox1 cur)
                               (ebox--overlay-occludes-p ov node host-overlays))
                      (setq cur ox1)
                      (when (>= cur end) (throw 'done nil))))))
              (and (< cur end) cur))))))))

;;;; Bounds and hit testing

(defun ebox--text-bounds-stop (node run end all-lines)
  "Return exclusive end buffer position for text NODE starting at RUN before END."
  (let ((stop (if all-lines
                  (let ((last end))
                    (while (not (eq (get-text-property (1- last) 'ebox-node) node))
                      (setq last (1- last)))
                    last)
                (or (text-property-not-all run end 'ebox-node node) end))))
    (while (and (> stop run)
                (eq (car-safe (get-text-property (1- stop) 'display)) 'space))
      (setq stop (1- stop)))
    stop))

(defun ebox--text-bounds (node mount &optional all-lines)
  "Return (START . END) of text NODE's first painted run in MOUNT, or nil."
  (let ((geometry (and (ebox-node-parent node) (ebox-node-geometry (ebox-node-parent node)))))
    (when (and geometry (> (plist-get geometry :height) 0)
               (< (plist-get geometry :y) (ebox-mount-lines mount)))
      (with-current-buffer (ebox-mount-buffer mount)
        (save-excursion
          (ebox--goto-line mount (plist-get geometry :y))
          (let* ((start (point))
                 (end (progn (forward-line (plist-get geometry :height)) (point)))
                 (run (text-property-any start end 'ebox-node node)))
            (when run
              (let ((stop (ebox--text-bounds-stop node run end all-lines)))
                (and (> stop run) (cons run stop))))))))))

(defun ebox-node-bounds (node &optional all-lines)
  "Return (START . END) buffer positions of NODE's first painted line.
With ALL-LINES, END instead ends NODE's last painted line."
  (let ((mount (ebox--mount-of node))
        (geometry (ebox-node-geometry node)))
    (if (and mount (ebox-node-text-p node))
        (ebox--text-bounds node mount all-lines)
      (when (and mount geometry (> (plist-get geometry :height) 0)
                 (< (plist-get geometry :y) (ebox-mount-lines mount))
                 (ebox--node-slotted-p node))
        (let ((x (ebox--uncovered-x node mount geometry))
              (y (plist-get geometry :y))
              (right (+ (plist-get geometry :x) (plist-get geometry :width))))
          (when x
            (with-current-buffer (ebox-mount-buffer mount)
              (save-excursion
                (ebox--goto-line mount y)
                (let ((start (ebox--pos-at-x (point) x)))
                  (when all-lines
                    (forward-line (1- (min (plist-get geometry :height)
                                           (- (ebox-mount-lines mount) y)))))
                  (cons start (ebox--pos-at-x (line-beginning-position) right)))))))))))

(defun ebox-node-position (node)
  "Return the buffer position of NODE's first painted character, or nil."
  (car (ebox-node-bounds node)))

(defun ebox--hit (node line x &optional host-overlays)
  "Return the innermost node of NODE's margin box covering LINE and pixel X."
  (let* ((geo (ebox-node-layout node))
         (mt (ebox-geo-mt geo)) (ml (ebox-geo-ml geo))
         (overlays (if host-overlays
                       (gethash node host-overlays)
                     (ebox--sorted-host-overlays node)))
         (hit nil))
    (dolist (overlay overlays)
      (unless hit
        (let ((oy (- line mt (ebox-node-y overlay)))
              (ox (- x ml (ebox-node-x overlay))))
          (when (and (>= oy 0) (< oy (ebox-node-h overlay))
                     (>= ox 0) (< ox (ebox-node-w overlay)))
            (setq hit (ebox--hit overlay oy ox host-overlays))))))
    (or hit
        (let* ((bi (- line mt))
               (ci (- bi (ebox-geo-pt geo)))
               (cx (- x ml (ebox-geo-bl geo) (ebox-geo-pl geo)))
               (items (ebox-geo-items geo)))
          (when (and (>= ci 0) (< ci (ebox-geo-vh geo)) (>= cx 0) (< cx (ebox-geo-cw geo))
                     (memq (ebox-geo-kind geo) '(stack pos)))
            (setq ci (+ ci (ebox-geo-scroll geo)))
            (if (eq (ebox-geo-kind geo) 'stack)
                (let ((item (ebox--find-item geo ci)))
                  (when (ebox-node-p item)
                    (let ((iy (- ci (ebox--item-y item)))
                          (ix (- cx (ebox-node-x item))))
                      (when (and (>= iy 0) (< iy (ebox-node-h item))
                                 (>= ix 0) (< ix (ebox-node-w item)))
                        (setq hit (ebox--hit item iy ix host-overlays))))))
              (let ((i 0) (n (ebox-geo-n geo)))
                (while (and (not hit) (< i n))
                  (let ((item (aref items i)))
                    (when (ebox-node-p item)
                      (let ((iy (- ci (ebox--item-y item)))
                            (ix (- cx (ebox-node-x item))))
                        (when (and (>= iy 0) (< iy (ebox-node-h item))
                                   (>= ix 0) (< ix (ebox-node-w item)))
                          (setq hit (ebox--hit item iy ix host-overlays))))))
                  (setq i (1+ i))))))
          hit)
        node)))

(defun ebox-node-at (&optional position buffer-or-name)
  "Return the innermost node painted at POSITION in BUFFER-OR-NAME."
  (let ((buffer (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (with-current-buffer buffer
      (let* ((pos (or position (point)))
             (node (and (< pos (point-max)) (get-text-property pos 'ebox-node))))
        (if (and node (ebox-node-text-p node))
            node
          (let* ((mount ebox--buffer-mount)
                 (hit (when (and mount (ebox-node-layout (ebox-mount-root mount)))
                        (let* ((bol (save-excursion (goto-char pos)
                                                    (line-beginning-position)))
                               (line (ebox--line-of mount pos))
                               (x (if (= bol pos) 0
                                    (ebox--measure-raw (buffer-substring bol pos))))
                               (cache (ebox--occlusion-cache mount))
                               (ht (and (consp cache) (cdr cache))))
                          (ebox--hit (ebox-mount-root mount) line x ht)))))
            (if (and node hit (not (ebox-node-ancestor-p node hit)))
                node
              (or hit node))))))))

(defun ebox-node-at-pixel (buffer-or-name x y)
  "Return the innermost laid-out node at pixel (X, Y) in BUFFER-OR-NAME."
  (when-let* ((mount (ebox-buffer-mount buffer-or-name))
              (root (ebox-mount-root mount))
              ((ebox-node-layout root)))
    (let* ((metrics (ebox-display-metrics (ebox-mount-buffer mount)))
           (lh (max 1 (or (plist-get metrics :line-height) 1)))
           (px (round x))
           (line (floor y lh))
           (cache (ebox--occlusion-cache mount))
           (ht (and (consp cache) (cdr cache))))
      (when (and (>= px 0) (< px (ebox-node-w root))
                 (>= line 0) (< line (ebox-node-h root)))
        (ebox--hit root line px ht)))))

;;;; Paint-target snapshot API

(defvar ebox--paint-id-counter 0
  "Monotonic stable ID counter assigned to laid-out nodes and runs.")

(defvar ebox--paint-ids (make-hash-table :test #'eq :weakness 'key)
  "Weak map assigning a stable integer ID to any `ebox-node' or `ebox-run'.")

(defvar ebox--input-paint-info-function nil
  "Hook `(SESSION PARA-NODES) -> PLIST' returning input caret/region for GPU paint.")

(defun ebox--paint-id (obj)
  "Return stable positive integer paint ID for OBJ."
  (or (gethash obj ebox--paint-ids)
      (puthash obj (cl-incf ebox--paint-id-counter) ebox--paint-ids)))

(defun ebox--paint-node-runs (geo)
  "Return list of (RUN-ID . RUN-DY) pairs for stacked items in GEO."
  (let ((gitems (ebox-geo-items geo)) runs)
    (when (recordp gitems)
      (let ((rvec (ebox-seq-runs gitems)))
        (dotimes (r (ebox-seq-nr gitems))
          (let ((run (aref rvec r)))
            (push (cons (ebox--paint-id run) (ebox-run-dy run)) runs)))))
    (nreverse runs)))

(defun ebox--paint-node-items (geo mount)
  "Return paint-target item list for container GEO under MOUNT."
  (let (items)
    (when (memq (ebox-geo-kind geo) '(stack pos))
      (ebox--do-items (item geo)
        (cond
         ((ebox-node-p item) (push item items))
         ((ebox-para-p item)
          (let* ((prun (ebox-para-run item))
                 (sess (and mount (ebox-mount-session mount)))
                 (in-st (and sess (functionp ebox--input-paint-info-function)
                             (funcall ebox--input-paint-info-function
                                      sess (ebox-para-nodes item)))))
            (push (list :kind 'para
                        :id (ebox--paint-id item)
                        :x (ebox-para-x item) :y (ebox-para-y item)
                        :run-id (and prun (ebox--paint-id prun))
                        :run-dy (if prun (ebox-run-dy prun) 0)
                        :w (ebox-para-w item) :h (ebox-para-h item)
                        :lines (ebox-para-lines item)
                        :input-state in-st)
                  items))))))
    (nreverse items)))

(defun ebox--paint-node-overlays (node)
  "Return NODE's placed visible overlays sorted in ascending `:z-index' order."
  (let (overlays)
    (dolist (ov (ebox--live-overlays node))
      (when (and (ebox-node-placed ov) (ebox-node-layout ov)
                 (not (ebox--hidden-p ov)))
        (push ov overlays)))
    (sort (nreverse overlays)
          (lambda (a b) (< (ebox-cs-z (ebox-node-cs a))
                           (ebox-cs-z (ebox-node-cs b)))))))

(defun ebox-paint-node-info (node &optional buffer-or-name)
  "Return a paint-target snapshot plist for laid-out NODE, or nil."
  (ebox--check-node node)
  (let ((geo (ebox-node-layout node))
        (cs (ebox-node-cs node)))
    (when (and geo cs)
      (let* ((mount (or (and buffer-or-name (ebox-buffer-mount buffer-or-name))
                        (ebox--mount-of node)))
             (irun (ebox-node-irun node))
             (color (ebox--cv cs 'ebox/color))
             (color (if (eq color 'currentColor) nil color))
             (op (ebox--cv cs 'ebox/opacity))
             (rad (or (ebox--px (ebox--cv cs 'ebox/border-radius) cs nil) 0))
             (inter (ebox-node-inter node))
             (img (and (eq (ebox-node-tag node) 'image) (ebox-node-image node))))
        (list :id (ebox--paint-id node)
              :tag (ebox-node-tag node)
              :hidden (and (ebox-cs-hidden cs) t)
              :abs (and (ebox--abs-p node) t)
              :placed (and (ebox-node-placed node) t)
              :z-index (or (ebox-cs-z cs) 0)
              :x (ebox-node-x node) :y (ebox-node-y node)
              :effective-y (ebox--item-y node)
              :w (ebox-node-w node) :h (ebox-node-h node)
              :run-id (and irun (ebox--paint-id irun))
              :run-dy (if irun (ebox-run-dy irun) 0)
              :runs (ebox--paint-node-runs geo)
              :ml (ebox-geo-ml geo) :mr (ebox-geo-mr geo)
              :mt (ebox-geo-mt geo) :mb (ebox-geo-mb geo)
              :bl (ebox-geo-bl geo) :br (ebox-geo-br geo)
              :btop (if (ebox-cs-btop cs) 1 0) :bbot (if (ebox-cs-bbot cs) 1 0)
              :pl (ebox-geo-pl geo) :pr (ebox-geo-pr geo)
              :pt (ebox-geo-pt geo) :pb (ebox-geo-pb geo)
              :bw (ebox-geo-bw geo) :bh (ebox-geo-bh geo)
              :cw (ebox-geo-cw geo) :vh (ebox-geo-vh geo) :ch (ebox-geo-ch geo)
              :scroll (ebox-geo-scroll geo) :overflow (ebox-cs-overflow cs)
              :bg (ebox--cv cs 'ebox/background-color)
              :inherited-bg (ebox-cs-bg cs)
              :color color
              :border-colors (list :top (ebox-cs-btc cs) :right (ebox-cs-brc cs)
                                   :bottom (ebox-cs-bbc cs) :left (ebox-cs-blc cs))
              :border-radius rad
              :opacity (if (numberp op) op 1.0)
              :backdrop-filter (ebox--cv cs 'ebox/backdrop-filter)
              :box-shadow (ebox--cv cs 'ebox/box-shadow)
              :transform (ebox--cv cs 'ebox/transform)
              :background-gradient (ebox--cv cs 'ebox/background-gradient)
              :font (list :family (ebox--cv cs 'ebox/font-family)
                          :size (ebox--cv cs 'ebox/font-size)
                          :weight (or (ebox--cv cs 'ebox--css-weight) 400)
                          :style (ebox--cv cs 'ebox/font-style)
                          :deco (ebox-cs-deco cs))
              :focused (and mount (eq node (ebox-mount-focus mount)))
              :hovered (and (ebox-node-hover node) t)
              :active (and mount (eq node (ebox-mount-active mount)))
              :disabled (and (plist-get inter :disabled) t)
              :pointer (plist-get inter :pointer)
              :image-source (and img (ebox-image--prepared-source img))
              :items (ebox--paint-node-items geo mount)
              :overlays (ebox--paint-node-overlays node))))))

;;;; Style inspection and selector queries

(defun ebox--inspect-rule-matches-p (node root selector decls origin)
  "Return non-nil when SELECTOR with DECLS at ORIGIN matches NODE under ROOT."
  (let ((sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-declare-layers sheet nil origin)
    (ecss-stylesheet-add-rule sheet ebox-style-schemas selector decls :origin origin)
    (let ((probe (ecss-compute-style
                  ebox-style-schemas node
                  :adapter ebox--ecss-adapter
                  :scopes (list (ecss-scope-create root sheet :subjects t)))))
      (or (ecss-computed-style-specified-properties probe)
          (ecss-computed-style-custom-properties probe)))))

(defun ebox--inspect-declarations-list (compiled-decls prov-plist inline-p origin norm-sel)
  "Return declaration inspection plists for COMPILED-DECLS against PROV-PLIST."
  (let (out)
    (cl-loop for (id val) on compiled-decls by #'cddr do
             (let* ((key (ebox-style--public-property-name id))
                    (prov (plist-get prov-plist id))
                    (winner
                     (and prov
                          (eq (plist-get prov :source) 'declaration)
                          (if inline-p
                              (plist-get prov :inline)
                            (and (not (plist-get prov :inline))
                                 (eq (plist-get prov :origin) origin)
                                 (equal (plist-get prov :selector) norm-sel))))))
               (push (list :property key
                           :value (copy-tree val)
                           :winner (and winner t))
                     out)))
    (nreverse out)))

(defun ebox--inspect-matched-rules (node scopes raw-prov)
  "Collect matched rule plists for NODE across inline decls and SCOPES."
  (let (matched)
    (when-let* ((decls (ebox-node-decls node)))
      (push (list :origin 'inline :inline t :selector nil :specificity nil
                  :layer nil :scope-root nil
                  :declarations (ebox--inspect-declarations-list
                                 decls raw-prov t 'author :inline))
            matched))
    (dolist (entry scopes)
      (let* ((scope (car entry))
             (root (nth 1 entry))
             (origin (or (ebox-style-scope-origin scope) 'author)))
        (dolist (rule (ebox-style-scope-rules scope))
          (let* ((sel-str (car rule))
                 (parsed (ecss-selector-parse sel-str))
                 (norm (ecss-selector-normalize parsed))
                 (compiled (ebox-style-compile-declarations (cdr rule) t)))
            (when (and compiled
                       (ebox--inspect-rule-matches-p node root parsed compiled origin))
              (push (list :origin origin :inline nil
                          :selector (copy-sequence sel-str)
                          :specificity (ecss-selector-specificity parsed)
                          :layer nil :scope-root root
                          :declarations (ebox--inspect-declarations-list
                                         compiled raw-prov nil origin norm))
                    matched))))))
    (nreverse matched)))

(defun ebox-node-inspect-style (node)
  "Return on-demand style cascade and provenance details for styled NODE, or nil.
Computes ECSS provenance only for NODE without mutating caches or buffers.
Return nil when NODE has not been styled yet.  Otherwise return a detached
plist containing `:values', `:specified', `:custom-properties', `:provenance',
`:matched-rules', `:states' and `:diagnostics'."
  (unless (ebox-node-p node)
    (signal 'wrong-type-argument (list 'ebox-node-p node)))
  (when (ebox-node-cs node)
    (let* ((mount (ebox-node-mount (ebox-node-root node)))
           (ebox--ctx (or ebox--ctx
                          (and mount (ebox--layout-ctx-make :current-mount mount))))
           (parent (ebox-node-parent node))
           (parent-cs (and parent (ebox-node-cs parent)))
           (env (ebox--node-env node))
           (scopes (and env (ebox--applicable-scopes node env)))
           (ecss-scopes
            (mapcar (lambda (entry)
                      (ebox-style--mounted-ecss-scope
                       (car entry) (nth 1 entry)))
                    scopes))
           (style (ecss-compute-style
                   ebox-style-schemas node
                   :declarations (ebox-node-decls node)
                   :parent-style (and parent-cs
                                      (or (ebox-cs-raw parent-cs)
                                          (ebox-cs-vals parent-cs)))
                   :adapter ebox--ecss-adapter
                   :provenance t
                   :scopes ecss-scopes))
           (raw-prov (ecss-computed-style-provenance style))
           (spec-ids (ecss-computed-style-specified-properties style))
           (pub-prov nil))
      (cl-loop for (id fact) on raw-prov by #'cddr do
               (unless (eq (plist-get fact :source) 'initial)
                 (push (cons (ebox-style--public-property-name id)
                             (copy-tree fact))
                       pub-prov)))
      (list :values (ebox-style--public-computed-values style)
            :specified (mapcar #'ebox-style--public-property-name spec-ids)
            :custom-properties (ecss-computed-style-custom-properties style)
            :provenance (nreverse pub-prov)
            :matched-rules (ebox--inspect-matched-rules node scopes raw-prov)
            :states (copy-sequence (ebox--node-all-states node))
            :diagnostics (ecss-computed-style-diagnostics style)))))

(defun ebox-selector-query (root selector)
  "Return ROOT's descendants-or-self matching SELECTOR in document order."
  (let* ((selector (if (stringp selector) (ecss-selector-parse selector) selector))
         (mount (ebox-node-mount (ebox-node-root root)))
         (ebox--ctx (ebox--layout-ctx-make
                     :current-mount (and (ebox-mount-p mount) mount)))
         matches)
    (ebox-node-walk root (lambda (node)
                           (when (ecss-selector-match-p selector node ebox--ecss-adapter)
                             (push node matches))))
    (nreverse matches)))

(defun ebox-selector-query-buffer (buffer-or-name selector)
  "Return nodes mounted in BUFFER-OR-NAME matching SELECTOR."
  (let ((root (ebox-buffer-root buffer-or-name)))
    (and root (ebox-selector-query root selector))))

(provide 'ebox-query)

;;; ebox-query.el ends here
