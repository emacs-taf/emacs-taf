;;; ebox-damage.el --- Overlay hosting, anchoring, and damage planning -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Overlay host registration, anchored/edge placement in root coordinates,
;; line cache invalidation, and conversion of layout damage records into
;; sorted, merged root-line edit plans.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)

;;;; Line cache invalidation and damage records

(defun ebox--uncache (node)
  "Forget the composed lines of NODE and of every box composing them."
  (while (and node (ebox-node-lines node))
    (setf (ebox-node-lines node) nil)
    (when (ebox--abs-p node) (ebox--uncache (ebox-node-host node)))
    (setq node (ebox-node-parent node))))

(defun ebox--damage-owner (item)
  "Return the node whose lines damage ITEM concerns."
  (cond ((ebox-para-p item) (ebox-para-owner item))
        ((consp item) (nth 1 item))
        (t item)))

(defun ebox--damage-whole (node old-h)
  "Record that every line of NODE changed; it had OLD-H lines."
  (ebox--ctx-push-damage (list node 0 old-h (ebox-node-h node))))

(defun ebox--damage-prune (damages)
  "Return DAMAGES without entries superseded by a later whole-node entry.
DAMAGES is newest first; a whole-node entry, whose item is a node, covers
earlier damage owned by that node or its descendants.  A node laid out more
than once in a pass keeps its first old height, the one the buffer shows."
  (let ((whole nil) (kept nil))
    (dolist (damage damages)
      (let ((owner (ebox--damage-owner (car damage))) (covered nil))
        (when whole
          (let ((node owner))
            (while (and node (not covered))
              (let ((entry (gethash node whole)))
                (if (not entry)
                    (setq node (ebox-node-parent node))
                  (setq covered t)
                  (when (eq (car damage) node)
                    (setf (nth 2 entry) (nth 2 damage))))))))
        (unless covered
          (push damage kept)
          (when (ebox-node-p (car damage))
            (unless whole (setq whole (make-hash-table :test 'eq)))
            (puthash (car damage) damage whole)))))
    (nreverse kept)))

(defun ebox--border-damage (node geo old-bh)
  "Repaint NODE's border lines whose position moved since OLD-BH lines."
  (let* ((cs (ebox-node-cs node))
         (bh (ebox-geo-bh geo))
         (delta (- bh old-bh))
         (mt (ebox-geo-mt geo))
         (rounded (> (or (ebox--px (ebox--cv cs 'ebox/border-radius) cs nil) 0) 1)))
    (when (and (ebox--ctx-record-p) (/= delta 0) (> bh 0))
      (when (or (ebox-cs-bbot cs) rounded)
        (ebox--ctx-push-damage (list (list 'lines node (+ mt (1- bh)) 'border) 0 1 1))
        (when (and (> delta 0) (> old-bh 0))
          (ebox--ctx-push-damage (list (list 'lines node (+ mt (1- old-bh)) 'border) 0 1 1))))
      (when (or (ebox-cs-btop cs) rounded)
        (ebox--ctx-push-damage (list (list 'lines node mt 'border) 0 1 1))
        (when (and (> delta 0) (< delta bh))
          (ebox--ctx-push-damage (list (list 'lines node (+ mt delta) 'border) 0 1 1)))))))

;;;; Overlay hosting and anchoring

(defun ebox--host-cs-p (cs)
  "Return non-nil when a node styled CS hosts absolutely positioned children."
  (not (eq (ebox-cs-outer cs) 'inline)))

(defun ebox--host-of (node)
  "Return the positioning host of absolutely positioned NODE.
That is the nearest non-inline parent, or the root for `:layer root'."
  (if (eq (ebox--cv (ebox-node-cs node) 'ebox/layer) 'root)
      (ebox-node-root node)
    (let ((parent (ebox-node-parent node)))
      (while (and (ebox-node-parent parent)
                  (not (ebox--host-cs-p (ebox-node-cs parent))))
        (setq parent (ebox-node-parent parent)))
      parent)))

(defun ebox--register-overlay (node)
  "Register absolutely positioned NODE with its host."
  (let* ((host (ebox--host-of node))
         (list (ebox-node-overlays host)))
    (unless (memq node list)
      (setf (ebox-node-overlays host) (append list (list node))))
    (setf (ebox-node-host node) host)
    host))

(defun ebox--unhost (node)
  "Detach overlay NODE from its host, repainting the lines it covered."
  (let ((host (ebox-node-host node)))
    (when host
      (when (ebox-node-placed node) (ebox--overlay-vacated node))
      (setf (ebox-node-overlays host) (delq node (ebox-node-overlays host))
            (ebox-node-host node) nil
            (ebox-node-placed node) nil))))

(defun ebox--rehost (node)
  "Register overlay NODE with its current host; return non-nil on a change."
  (unless (eq (ebox-node-host node) (ebox--host-of node))
    (ebox--unhost node)
    (ebox--register-overlay node)
    t))

(defun ebox--rehost-below (node)
  "Move overlays below NODE whose positioning host changed."
  (ebox--do-kids (kid node)
    (ebox-node-walk kid (lambda (n)
                          (when (and (ebox-node-cs n) (ebox-cs-abs (ebox-node-cs n))
                                     (ebox--rehost n))
                            (ebox--mark n ebox--d-layout))))))

(defun ebox--live-overlays (host)
  "Return HOST's overlays that are still attached under it."
  (let ((list (ebox-node-overlays host)) live)
    (dolist (node list)
      (when (and (ebox-node-cs node) (ebox--abs-p node)
                 (eq (ebox-node-host node) host)
                 (ebox-node-ancestor-p host node))
        (push node live)))
    (setq live (nreverse live))
    (unless (= (length live) (length list))
      (setf (ebox-node-overlays host) live))
    live))

(defun ebox--doc-path (node)
  "Return NODE's child-index path from its root."
  (let (path)
    (while (ebox-node-parent node)
      (push (ebox-node-index node) path)
      (setq node (ebox-node-parent node)))
    path))

(defun ebox--doc-before-p (a b)
  "Return non-nil when node A precedes node B in document order."
  (let ((pa (ebox--doc-path a)) (pb (ebox--doc-path b)))
    (while (and pa pb (= (car pa) (car pb)))
      (setq pa (cdr pa) pb (cdr pb)))
    (if (and pa pb) (< (car pa) (car pb)) (and pb t))))

(defun ebox--ordered-overlays (host)
  "Return HOST's live overlays, kept in document order for equal z-index."
  (let ((live (ebox--live-overlays host)))
    (when (cdr live)
      (setq live (sort (copy-sequence live) #'ebox--doc-before-p))
      (setf (ebox-node-overlays host) live))
    live))

(defun ebox--root-xy (node)
  "Return (X . Y) of NODE's margin box in root margin-box coordinates."
  (let ((parent (ebox-node-parent node)))
    (cond
     ((null parent) (cons 0 0))
     ((null (ebox-node-layout node)) (ebox--root-xy parent))
     ((ebox--abs-p node)
      (let* ((host (ebox-node-host node))
             (hgeo (ebox-node-layout host))
             (origin (ebox--root-xy host)))
        (cons (+ (car origin) (ebox-geo-ml hgeo) (ebox-node-x node))
              (+ (cdr origin) (ebox-geo-mt hgeo) (ebox-node-y node)))))
     (t
      (let* ((geo (ebox-node-layout parent))
             (origin (ebox--root-xy parent)))
        (cons (+ (car origin) (ebox-geo-ml geo) (ebox-geo-bl geo) (ebox-geo-pl geo)
                 (ebox-node-x node))
              (+ (cdr origin) (ebox-geo-mt geo) (ebox-geo-pt geo)
                 (- (ebox-geo-scroll geo)) (ebox--item-y node))))))))

(defun ebox--find-anchor (host id)
  "Find the node with ID under HOST's root tree."
  (let ((name (ebox--token id)) found)
    (catch 'done
      (ebox-node-walk (ebox-node-root host)
                      (lambda (node)
                        (when (equal (ebox-node-id node) name)
                          (setq found node) (throw 'done nil)))))
    found))

(defvar ebox--anchor-targets (make-hash-table :test 'eq :weakness 'key)
  "The resolved anchor target of each anchored overlay.")

(defun ebox--anchor-target (host node id)
  "Return the node with ID that overlay NODE in HOST is anchored to."
  (let ((cached (gethash node ebox--anchor-targets)))
    (if (and cached (equal (ebox-node-id cached) (ebox--token id))
             (eq (ebox-node-root cached) (ebox-node-root host)))
        cached
      (let ((found (ebox--find-anchor host id)))
        (if found
            (puthash node found ebox--anchor-targets)
          (remhash node ebox--anchor-targets))
        found))))

(defun ebox--place-unanchored-dock (cs hgeo node x y width height placement)
  "Compute docked `(X . Y)' for unanchored overlay NODE under PLACEMENT."
  (let* ((lw (ebox-node-w node))
         (lh (ebox-node-h node))
         (root-layer (eq (ebox--cv cs 'ebox/layer) 'root))
         (avail-w (if root-layer width
                    (- width (ebox-geo-bl hgeo) (ebox-geo-br hgeo))))
         (ox (if root-layer
                 (or (ebox--px (ebox--cv cs 'ebox/left) cs width) 0)
               x))
         (vh (ebox--ctx-vh))
         (vis-h (if (and root-layer vh (> vh 0)) (min height vh) height))
         (base-x (+ (if root-layer 0 (ebox-geo-bl hgeo)) ox))
         (cx (pcase placement
               ('left base-x)
               ('right (+ base-x (max 0 (- avail-w lw))))
               (_ (+ base-x (max 0 (floor (/ (- avail-w lw) 2)))))))
         (cy (pcase placement
               ('top y)
               ('bottom (+ y (max 0 (- vis-h lh))))
               (_ (+ y (max 0 (floor (/ (- vis-h lh) 2))))))))
    (cons (max 0 (min cx (max 0 (- width lw))))
          (max 0 (min cy (max 0 (- height lh)))))))

(defun ebox--place-anchored-node (host node cs anchor x y width height)
  "Compute `(X . Y)' for NODE anchored to ANCHOR inside HOST, or nil."
  (let ((target (ebox--anchor-target host node anchor)))
    (when (and target (ebox-node-layout target) (not (ebox--hidden-p target))
               (not (ebox-node-ancestor-p node target)))
      (let* ((target-xy (ebox--root-xy target))
             (host-xy (ebox--root-xy host))
             (hgeo (ebox-node-layout host))
             (tgeo (ebox-node-layout target))
             (tx (- (+ (car target-xy) (ebox-geo-ml tgeo))
                    (car host-xy) (ebox-geo-ml hgeo)))
             (ty (- (+ (cdr target-xy) (ebox-geo-mt tgeo))
                    (cdr host-xy) (ebox-geo-mt hgeo)))
             (tw (ebox-geo-bw tgeo)) (th (ebox-geo-bh tgeo))
             (lw (ebox-node-w node)) (lh (ebox-node-h node))
             (placement (or (ebox--cv cs 'ebox/placement) 'bottom-start))
             (above (memq placement '(top-start top-end)))
             (left (+ tx x (if (memq placement '(bottom-end top-end)) (- tw lw) 0)))
             (top (+ y ty (if above (- lh) th)))
             (other (+ y ty (if above th (- lh)))))
        (when (and (or (< top 0) (> (+ top lh) height))
                   (>= other 0) (<= (+ other lh) height))
          (setq top other))
        (cons (max 0 (min left (max 0 (- width lw))))
              (max 0 (min top (max 0 (- height lh)))))))))

(defun ebox--place-overlay (host node)
  "Resolve absolutely positioned NODE's origin in HOST's border box."
  (let* ((cs (ebox-node-cs node))
         (hgeo (ebox-node-layout host))
         (width (ebox-geo-bw hgeo))
         (height (ebox-geo-bh hgeo))
         (placement (or (ebox--cv cs 'ebox/placement) 'bottom-start))
         (x (+ (ebox-geo-bl hgeo)
               (or (ebox--px (ebox--cv cs 'ebox/left) cs
                             (- width (ebox-geo-bl hgeo) (ebox-geo-br hgeo)))
                   0)))
         (y (or (ebox--lines (ebox--cv cs 'ebox/top) cs height) 0))
         (anchor (ebox--cv cs 'ebox/anchor)))
    (cond
     ((and (not anchor) (memq placement '(center top bottom left right)))
      (ebox--place-unanchored-dock cs hgeo node x y width height placement))
     ((and (not anchor) (eq (ebox--cv cs 'ebox/layer) 'root))
      (cons (or (ebox--px (ebox--cv cs 'ebox/left) cs width) 0) y))
     ((not anchor)
      (cons (+ x (ebox-geo-pl hgeo)) (+ y (ebox-geo-pt hgeo))))
     (t
      (ebox--place-anchored-node host node cs anchor x y width height)))))

(defun ebox--overlay-damage (host y h)
  "Record damage for HOST's border-box lines Y to Y+H under an overlay."
  (let* ((hgeo (ebox-node-layout host))
         (top (max 0 (min (+ (ebox-geo-mt hgeo) y) (ebox-node-h host))))
         (bottom (max top (min (+ top h) (ebox-node-h host)))))
    (when (> bottom top)
      (ebox--ctx-push-damage
       (list (list 'lines host top 'border) 0 (- bottom top) (- bottom top))))))

(defun ebox--anchored-p (node)
  "Return non-nil when NODE is an anchored overlay."
  (let ((cs (ebox-node-cs node)))
    (and cs (ebox-cs-abs cs) (ebox-node-parent node) (ebox--cv cs 'ebox/anchor) t)))

(defun ebox--collect-anchored (root)
  "Return the anchored overlays under ROOT."
  (let (found)
    (ebox-node-walk root (lambda (node) (when (ebox--anchored-p node) (push node found))))
    found))

(defun ebox--place-anchored (root overlays)
  "Place anchored OVERLAYS of ROOT after layout and return the live ones."
  (let* ((live (cl-remove-if-not
                (lambda (node)
                  (let ((host (ebox-node-host node)))
                    (and (ebox--anchored-p node) host
                         (ebox-node-layout host) (ebox-node-layout node)
                         (ebox-node-ancestor-p host node)
                         (eq (ebox-node-root node) root))))
                overlays))
         (rounds (1+ (length live)))
         (moved t))
    (while (and moved (> rounds 0))
      (setq moved nil rounds (1- rounds))
      (dolist (node live)
        (let* ((host (ebox-node-host node))
               (origin (ebox--place-overlay host node))
               (x (if origin (car origin) 0))
               (y (if origin (cdr origin) 0)))
          (unless (and (= x (ebox-node-x node)) (= y (ebox-node-y node))
                       (eq (and origin t) (ebox-node-placed node)))
            (when (and (ebox--ctx-record-p) (ebox-node-placed node))
              (ebox--overlay-damage host (ebox-node-y node) (ebox-node-h node)))
            (setf (ebox-node-x node) x (ebox-node-y node) y
                  (ebox-node-placed node) (and origin t))
            (when (and (ebox--ctx-record-p) origin)
              (ebox--overlay-damage host y (ebox-node-h node)))
            (setq moved t)))))
    live))

;;;; Damage to root lines

(defun ebox--item-top-in-root (item)
  "Return ITEM's first line in root margin-box coordinates."
  (cond
   ((ebox-para-p item)
    (let* ((owner (ebox-para-owner item))
           (geo (ebox-node-layout owner)))
      (+ (ebox--item-y item) (ebox-geo-mt geo) (ebox-geo-pt geo)
         (- (ebox-geo-scroll geo))
         (ebox--item-top-in-root owner))))
   ((null (ebox-node-parent item)) 0)
   ((ebox--abs-p item)
    (let ((host (ebox-node-host item)))
      (+ (ebox-node-y item) (ebox-geo-mt (ebox-node-layout host))
         (ebox--item-top-in-root host))))
   (t
    (let* ((owner (ebox-node-parent item))
           (geo (ebox-node-layout owner)))
      (+ (ebox--item-y item) (ebox-geo-mt geo) (ebox-geo-pt geo)
         (- (ebox-geo-scroll geo))
         (ebox--item-top-in-root owner))))))

(defun ebox--clip-parent (node)
  "Return the node whose content box positions NODE: its host or parent."
  (if (and (ebox-node-cs node) (ebox--abs-p node))
      (ebox-node-host node)
    (ebox-node-parent node)))

(defun ebox--clip-same-height (ranges top end)
  "Return same-height RANGES clipped to visible span [TOP, END)."
  (let (out)
    (dolist (r ranges (nreverse out))
      (let* ((from (max (car r) top))
             (to (min (+ (car r) (nth 2 r)) end)))
        (when (< from to)
          (let ((n (- to from)))
            (push (list from n n nil) out)))))))

(defun ebox--clip-border-extras (node geo start new extras)
  "Return EXTRAS plus any 1-line border repaints triggered by a pure edit."
  (let* ((cs (ebox-node-cs node))
         (bh (ebox-geo-bh geo))
         (rounded (> (or (ebox--px (ebox--cv cs 'ebox/border-radius) cs nil) 0) 1))
         (btop (+ (ebox--item-top-in-root node) (ebox-geo-mt geo)))
         (bend (+ btop bh)))
    (when (> bh 0)
      (when (and (or (ebox-cs-btop cs) rounded)
                 (<= start btop) (< (+ start new) bend))
        (push (list (+ start new) 1 1 nil) extras))
      (when (and (or (ebox-cs-bbot cs) rounded)
                 (>= (+ start new) bend) (> start btop))
        (push (list (1- start) 1 1 nil) extras)))
    extras))

(defun ebox--clip-range (range node &optional child)
  "Restrict root-line RANGE (START OLD NEW WHOLE) through NODE and ancestors."
  (pcase-let ((`(,start ,old ,new ,whole) range)
              (extras nil))
    (while (and node (or start extras))
      (when-let* ((geo (ebox-node-layout node)))
        (when (and start (/= old new))
          (let ((non-stack (not (ebox-geo-stack geo)))
                (overlays (cl-some #'ebox-node-placed (ebox-node-overlays node))))
            (when (or non-stack overlays)
              (let* ((box-top (if (and non-stack child)
                                  (ebox--item-top-in-root child)
                                (+ (ebox--item-top-in-root node)
                                   (ebox-geo-mt geo) (ebox-geo-pt geo))))
                     (box-end (if (and non-stack child)
                                  (+ box-top (ebox-node-h child))
                                (+ box-top (ebox-geo-vh geo))))
                     (from (max start box-top)))
                (if (< from box-end)
                    (setq start from old (- box-end from)
                          new (- box-end from) whole nil)
                  (setq start nil))))))
        (when (or (> (ebox-geo-ch geo) (ebox-geo-vh geo))
                  (> (ebox-geo-scroll geo) 0))
          (let* ((top (+ (ebox--item-top-in-root node)
                         (ebox-geo-mt geo) (ebox-geo-pt geo)))
                 (end (+ top (ebox-geo-vh geo))))
            (when start
              (let ((from (max start top))
                    (to (if (= old new) (min (+ start new) end) end)))
                (if (< from to)
                    (setq start from old (- to from) new (- to from) whole nil)
                  (setq start nil))))
            (when extras
              (setq extras (ebox--clip-same-height extras top end)))))
        (when (and start (/= old new) (or (zerop old) (zerop new)))
          (setq extras (ebox--clip-border-extras node geo start new extras))))
      (setq child node
            node (ebox--clip-parent node)))
    (if start (cons (list start old new whole) extras) extras)))

(defun ebox--damage-range (damage)
  "Return a list of (START OLD NEW WHOLE) root ranges for DAMAGE, or nil."
  (pcase-let ((`(,item ,from ,old ,new) damage))
    (cond
     ((and (consp item) (eq (car item) 'lines))
      (let* ((node (nth 1 item))
             (geo (ebox-node-layout node))
             (border (eq (nth 3 item) 'border))
             (start (if border
                        (nth 2 item)
                      (+ (nth 2 item) (ebox-geo-mt geo) (ebox-geo-pt geo)
                         (- (ebox-geo-scroll geo))))))
        (ebox--clip-range (list (+ (ebox--item-top-in-root node) start from) old new nil)
                          (if border (ebox--clip-parent node) node)
                          (and border node))))
     ((ebox-para-p item)
      (ebox--clip-range (list (+ (ebox--item-top-in-root item) from) old new nil)
                        (ebox-para-owner item)))
     (t
      (ebox--clip-range (list (+ (ebox--item-top-in-root item) from) old new (= from 0))
                        (ebox--clip-parent item)
                        item)))))

(defun ebox--damage-live-p (damage root)
  "Return non-nil when DAMAGE's owner is laid out under ROOT."
  (let ((node (ebox--damage-owner (car damage))))
    (and (ebox-node-layout node) (eq (ebox-node-root node) root))))

(defun ebox--sort-ranges (ranges)
  "Sort root damage RANGES in post-layout order for contiguous merging."
  (if (cdr ranges)
      (sort ranges
            (lambda (a b)
              (or (< (car a) (car b))
                  (and (= (car a) (car b))
                       (or (and (zerop (nth 2 a)) (> (nth 2 b) 0))
                           (and (> (nth 2 a) 0) (> (nth 2 b) 0)
                                (> (nth 2 a) (nth 2 b))))))))
    ranges))

(defun ebox--merge-ranges (ranges)
  "Merge sorted RANGES into ordered edits, or return `full' on overlap."
  (let (merged)
    (catch 'full
      (dolist (range ranges)
        (let* ((prev (car merged))
               (prev-end (and prev (+ (car prev) (nth 2 prev))))
               (end (+ (car range) (nth 2 range))))
          (cond
           ((or (null prev) (> (car range) prev-end))
            (push range merged))
           ((= (car range) prev-end)
            (setf (nth 1 prev) (+ (nth 1 prev) (nth 1 range))
                  (nth 2 prev) (+ (nth 2 prev) (nth 2 range))
                  (nth 3 prev) nil))
           ((and (<= end prev-end)
                 (or (= (nth 1 range) (nth 2 range))
                     (and (nth 3 prev) (/= (nth 1 prev) (nth 2 prev)))))
            nil)
           ((or (= (nth 1 prev) (nth 2 prev)) (= (nth 1 range) (nth 2 range)))
            (let ((delta (+ (- (nth 2 prev) (nth 1 prev))
                            (- (nth 2 range) (nth 1 range))))
                  (span (- (max prev-end end) (car prev))))
              (setf (nth 1 prev) (- span delta)
                    (nth 2 prev) span
                    (nth 3 prev) nil)))
           (t (throw 'full 'full)))))
      (dolist (edit merged) (setcdr (nthcdr 2 edit) nil))
      (nreverse merged))))

(defun ebox--root-edits (root damages &optional old-lines)
  "Convert DAMAGES under ROOT to sorted, merged (START OLD NEW) edits.
Return `full' when ranges overlap irreconcilably or fail to match ROOT's
new height against OLD-LINES."
  (let ((height (ebox-node-h root))
        ranges)
    (dolist (damage damages)
      (when (ebox--damage-live-p damage root)
        (dolist (r (ebox--damage-range damage))
          (cond ((null r))
                ((/= (nth 1 r) (nth 2 r)) (push r ranges))
                ((>= (car r) height))
                ((> (+ (car r) (nth 2 r)) height)
                 (let ((n (- height (car r))))
                   (push (list (car r) n n (nth 3 r)) ranges)))
                (t (push r ranges))))))
    (let ((edits (ebox--merge-ranges (ebox--sort-ranges (nreverse ranges)))))
      (if (eq edits 'full)
          'full
        (let ((delta 0) (valid t))
          (dolist (edit edits)
            (let ((start (car edit)) (old (nth 1 edit)) (new (nth 2 edit)))
              (when (or (< start 0) (< old 0) (< new 0)
                        (> (+ start new) height)
                        (and old-lines (> (+ start old) (+ old-lines delta))))
                (setq valid nil))
              (setq delta (+ delta (- new old)))))
          (if (or (not valid)
                  (and old-lines (/= (+ old-lines delta) height)))
              'full
            edits))))))

(provide 'ebox-damage)

;;; ebox-damage.el ends here
