;;; ebox-layout.el --- Retained box, flow, column, and row layout -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Assigns margin boxes measured in pixels horizontally and lines vertically,
;; positioned inside each parent's content box.  Owns intrinsic sizing, layout
;; caching, full node layout for block/flow/column/row/image boxes, and
;; dispatch hooks registered by `ebox-relayout', `ebox-flex', and `ebox-grid'.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-image)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-damage)

;;;; Upper-layer dispatch hooks (registered acyclically)

(defvar ebox--layout-flex-fn nil
  "Hook `(NODE GEO CBH) -> HEIGHT' registered by `ebox-flex'.")

(defvar ebox--flex-natural-fn nil
  "Hook `(NODE GEO) -> HEIGHT-OR-NIL' registered by `ebox-flex'.")

(defvar ebox--layout-grid-fn nil
  "Hook `(NODE GEO CBH) -> HEIGHT' registered by `ebox-grid'.")

(defvar ebox--grid-intrinsic-fn nil
  "Hook `(NODE) -> (MIN . MAX)' registered by `ebox-grid'.")

(defvar ebox--relayout-partial-fn nil
  "Hook `(NODE) -> MOVED-P' registered by `ebox-relayout'.")

;;;; Images and intrinsic sizes

(defun ebox--image-width (node)
  "Return image NODE's content width in pixels."
  (ebox-image--width (ebox-node-image node)))

(defun ebox--layout-image (node geo)
  "Lay out image NODE; return its content height."
  (let ((lines (ebox-image--lines (ebox-node-image node))))
    (setf (ebox-geo-kind geo) 'image)
    (ebox--set-items geo (vconcat lines))
    (length lines)))

(defun ebox--intrinsic (node)
  "Return (MIN . MAX) content-box intrinsic widths of NODE."
  (or (ebox-node-intr node)
      (setf (ebox-node-intr node) (ebox--compute-intrinsic node))))

(defun ebox--outer-intrinsic (node cbw &optional record)
  "Return (MIN . MAX) margin-box widths of NODE against CBW.
RECORD notes the result as the widths NODE's container laid it out from.
A fixed width does not read NODE's content."
  (let* ((cs (ebox-node-cs node))
         (extras (ebox--node-h-extras node cbw))
         (margins (ebox--node-h-margins node cbw))
         (width (ebox-cs-width cs))
         (fixed (and (not (eq (ebox-node-tag node) 'text)) (ebox--px width cs cbw)))
         minc maxc)
    (if fixed
        (setq minc (if (eq (ebox-cs-box-sizing cs) 'content-box) (+ fixed extras) fixed)
              maxc minc)
      (let ((content (ebox--intrinsic node)))
        (setq minc (+ (car content) extras)
              maxc (+ (cdr content) extras))
        (pcase width
          ('min-content (setq maxc minc))
          ('max-content (setq minc maxc)))))
    (let* ((cbox (eq (ebox-cs-box-sizing cs) 'content-box))
           (lo (ebox--px (ebox-cs-min-width cs) cs cbw))
           (hi (ebox--px (ebox-cs-max-width cs) cs cbw)))
      (when hi
        (let ((bhi (if cbox (+ hi extras) (max hi extras))))
          (setq minc (min minc bhi) maxc (min maxc bhi))))
      (when lo
        (let ((blo (if cbox (+ lo extras) (max lo extras))))
          (setq minc (max minc blo) maxc (max maxc blo)))))
    (let ((result (cons (+ minc margins) (+ maxc margins))))
      (when record (setf (ebox-node-seen node) result))
      result)))

(defun ebox--contribution (node)
  "Return NODE's margin-box intrinsic widths without a containing width."
  (let ((cache (ebox-node-contrib node))
        (cs (ebox-node-cs node)))
    (if (and cache (eq (car cache) cs) (eq (cadr cache) (ebox-node-intr node)))
        (cddr cache)
      (let ((size (ebox--outer-intrinsic node nil)))
        (unless (ebox-cs-vunits cs)
          (setf (ebox-node-contrib node) (cons cs (cons (ebox-node-intr node) size))))
        size))))

(defun ebox--container-intrinsic (node tag)
  "Compute (MIN . MAX) content intrinsic widths for container NODE of TAG."
  (let* ((cs (ebox-node-cs node))
         (horizontal (or (eq tag 'row)
                         (and (eq tag 'flex)
                              (memq (ebox--cv cs 'ebox/flex-direction)
                                    '(row row-reverse)))))
         (wrapping (and (eq tag 'flex)
                        (not (eq (ebox--cv cs 'ebox/flex-wrap) 'nowrap))))
         (gap (if (eq tag 'row)
                  (or (ebox--px (ebox-cs-gap cs) cs nil) 0)
                (or (ebox--px (ebox--cv cs 'ebox/column-gap) cs nil) 0)))
         (minw 0) (maxw 0) (count 0))
    (cl-flet ((add (size)
                (setq count (1+ count))
                (if horizontal
                    (setq minw (if wrapping (max minw (car size)) (+ minw (car size)))
                          maxw (+ maxw (cdr size)))
                  (setq minw (max minw (car size))
                        maxw (max maxw (cdr size))))))
      (if (eq tag 'box)
          (dolist (group (ebox--flow-groups node))
            (add (if (consp group) (ebox--para-intrinsic group)
                   (ebox--contribution group))))
        (ebox--do-kids (kid node)
          (unless (ebox--abs-p kid) (add (ebox--contribution kid))))))
    (when (and horizontal (> count 1))
      (setq maxw (+ maxw (* gap (1- count))))
      (unless wrapping
        (setq minw (+ minw (* gap (1- count))))))
    (cons minw maxw)))

(defun ebox--compute-intrinsic (node)
  "Compute (MIN . MAX) content intrinsic widths of NODE."
  (pcase (ebox-node-tag node)
    ('text (ebox--para-intrinsic (list node)))
    ('image (let ((w (ebox--image-width node))) (cons w w)))
    ('grid (funcall ebox--grid-intrinsic-fn node))
    (tag (ebox--container-intrinsic node tag))))

;;;; Layout entry and constraint caching

(defsubst ebox--constraint (node)
  "Return NODE's last layout constraint vector, or nil."
  (ebox-node-avail node))

(defun ebox--paint-only-desc (node dirty)
  "Return non-nil when repainting NODE also covers its dirty children."
  (and (/= 0 (logand dirty ebox--d-paint))
       (null (ebox-node-ops node))
       (let ((kids (ebox-node-dkids node))
             (mask (logior ebox--d-style ebox--d-layout ebox--d-desc)))
         (while (and kids (zerop (logand (ebox-node-dirty (car kids)) mask)))
           (setq kids (cdr kids)))
         (when (null kids)
           (dolist (kid (ebox-node-dkids node))
             (setf (ebox-node-dirty kid)
                   (logand (ebox-node-dirty kid) (lognot ebox--d-queued))))
           (setf (ebox-node-dkids node) nil
                 (ebox-node-dirty node) (logand (ebox-node-dirty node)
                                                (lognot ebox--d-desc)))
           t))))

(defun ebox--repaint (node)
  "Rebuild the cached paragraph lines below NODE and clear its paint dirt."
  (setf (ebox-node-dirty node) (logand (ebox-node-dirty node) (lognot ebox--d-paint)))
  (ebox--uncache node)
  (when-let* ((geo (ebox-node-layout node)))
    (ebox--do-items (item geo)
      (when (ebox-para-p item)
        (ebox--layout-para item (ebox-para-w item)))))
  (ebox--do-kids (kid node) (ebox--repaint kid)))

(defun ebox--layout (node avail mode cbh &optional fh)
  "Lay out NODE's margin box within AVAIL pixels.
MODE is stretch, shrink or exact; CBH is the containing height in lines or
nil; FH forces the border-box height in lines.  Return non-nil when NODE's
geometry or its children's sizes may have changed."
  (let ((key (ebox--constraint node))
        (dirty (ebox-node-dirty node)))
    (unless (ebox-cs-vcbh (ebox-node-cs node)) (setq cbh nil))
    (if (and key (zerop (logand dirty 3))
             (eql (aref key 0) avail) (eq (aref key 1) mode)
             (eql (aref key 2) cbh) (eql (aref key 3) fh))
        (let ((old-h (ebox-node-h node))
              (moved
               (when (and (/= 0 (logand dirty ebox--d-desc))
                          (not (ebox--paint-only-desc node dirty)))
                 (let ((used (ebox-geo-iused (ebox-node-layout node))))
                   (if (and used (not (equal used (ebox--intrinsic node))))
                       (progn (ebox--layout-full node avail mode cbh fh) t)
                     (funcall ebox--relayout-partial-fn node))))))
          (when (/= 0 (logand (ebox-node-dirty node) ebox--d-paint))
            (ebox--repaint node)
            (when (ebox--ctx-record-p) (ebox--damage-whole node old-h)))
          moved)
      (ebox--layout-full node avail mode cbh fh)
      t)))

(defun ebox--natural-h (node avail mode cbh)
  "Return NODE's margin-box height laid out without a forced height."
  (let ((key (ebox--constraint node))
        (geo (ebox-node-layout node))
        (dirty (ebox-node-dirty node)))
    (unless (ebox-cs-vcbh (ebox-node-cs node)) (setq cbh nil))
    (if (and key (aref key 3) (ebox-geo-nat geo)
             (zerop (logand dirty 3))
             (eql (aref key 0) avail) (eq (aref key 1) mode) (eql (aref key 2) cbh)
             (or (zerop (logand dirty ebox--d-desc))
                 (progn
                   (ebox--layout node avail mode cbh (aref key 3))
                   (let ((natural (ebox--stretched-natural node)))
                     (when natural
                       (setf (ebox-geo-nat (ebox-node-layout node)) natural))))))
        (ebox-geo-nat (ebox-node-layout node))
      (ebox--layout node avail mode cbh)
      (ebox-node-h node))))

(defun ebox--place-h (node avail mode cbh natural lines)
  "Lay out NODE stretched to LINES margin-box lines unless NATURAL fits."
  (if (or (null lines) (= natural lines))
      (ebox--layout node avail mode cbh)
    (let ((geo (ebox-node-layout node)))
      (ebox--layout node avail mode cbh
                    (max 0 (- lines (ebox-geo-mt geo) (ebox-geo-mb geo))))
      (setf (ebox-geo-nat (ebox-node-layout node)) natural))))

(defun ebox--stretched-natural (node)
  "Return NODE's natural margin-box height after a stretched relayout."
  (let* ((key (ebox--constraint node))
         (geo (ebox-node-layout node))
         (tag (ebox-node-tag node))
         (content
          (and (memq tag '(box column row text image flex))
               (not (catch 'found
                      (ebox--do-kids (kid node)
                        (when (ebox-cs-vcbh (ebox-node-cs kid)) (throw 'found t)))
                      nil))
               (if (eq tag 'flex)
                   (funcall ebox--flex-natural-fn node geo)
                 (ebox-geo-ch geo)))))
    (when content
      (+ (ebox-geo-mt geo) (ebox-geo-mb geo)
         (if (eq tag 'text) content
           (ebox--resolve-height node geo content (aref key 2) nil))))))

(defun ebox--recorded-natural (node)
  "Return NODE's natural margin-box height recorded by its last layout."
  (let ((key (ebox--constraint node)))
    (or (and key (aref key 3) (ebox-geo-nat (ebox-node-layout node)))
        (ebox-node-h node))))

(defun ebox--layout-places (node)
  "Return NODE's own geometry and its children's places, for damage checks."
  (let* ((geo (ebox-node-layout node))
         (places (list (ebox-node-w node) (ebox-node-h node) (ebox-geo-bw geo)
                       (ebox-geo-bh geo) (ebox-geo-scroll geo))))
    (ebox--do-kids (kid node)
      (setq places (cons (and (ebox-node-layout kid) t)
                         (cons (ebox-node-placed kid)
                               (cons (ebox-node-h kid)
                                     (cons (ebox-node-w kid)
                                           (cons (ebox-node-y kid)
                                                 (cons (ebox-node-x kid)
                                                       (cons kid places)))))))))
    places))

(defun ebox--layout-full (node avail mode cbh fh)
  "Lay out NODE completely and record its damage."
  (let* ((old-h (ebox-node-h node))
         (fresh (null (ebox-node-layout node)))
         (record (ebox--ctx-record-p))
         (precise (and record (not fresh)
                       (zerop (logand (ebox-node-dirty node) 7))
                       (null (ebox-node-ops node))
                       (null (gethash node ebox--vacated))
                       (memq (ebox-node-tag node) '(column row flex grid))))
         (before (and precise (ebox--layout-places node)))
         (inner nil))
    (unless (zerop (logand (ebox-node-dirty node) 3))
      (setf (ebox-node-intr node) nil))
    (ebox--uncache node)
    (let ((saved-rec (and ebox--ctx (ebox--layout-ctx-record ebox--ctx)))
          (saved-dmg (and ebox--ctx (ebox--layout-ctx-damage ebox--ctx))))
      (when ebox--ctx
        (setf (ebox--layout-ctx-record ebox--ctx) precise
              (ebox--layout-ctx-damage ebox--ctx) nil))
      (unwind-protect
          (progn
            (ebox--do-layout node avail mode cbh fh)
            (setq inner (and ebox--ctx (ebox--layout-ctx-damage ebox--ctx))))
        (when ebox--ctx
          (setf (ebox--layout-ctx-record ebox--ctx) saved-rec
                (ebox--layout-ctx-damage ebox--ctx) saved-dmg))))
    (ebox--drop-dkids node)
    (remhash node ebox--vacated)
    (setf (ebox-node-avail node) (vector avail mode cbh fh)
          (ebox-node-dirty node) (logand (ebox-node-dirty node) ebox--d-queued))
    (when (and record (not fresh))
      (if (and precise (equal before (ebox--layout-places node)))
          (ebox--ctx-set-damage (nconc inner (ebox--ctx-damage)))
        (ebox--damage-whole node old-h)))))

;;;; Full layout of one node

(defun ebox--resolve-width (node geo avail mode)
  "Return NODE's border-box width for AVAIL margin-box pixels under MODE."
  (let* ((cs (ebox-node-cs node))
         (extras (ebox--h-extras geo))
         (space (max 0 (- avail (ebox--h-margins geo))))
         (width (ebox-cs-width cs))
         (fixed (ebox--px width cs avail))
         (bw
          (cond
           ((eq mode 'exact) space)
           (fixed (if (eq (ebox-cs-box-sizing cs) 'content-box) (+ fixed extras) fixed))
           ((eq width 'stretch) space)
           ((eq width 'min-content)
            (+ (car (setf (ebox-geo-iused geo) (ebox--intrinsic node))) extras))
           ((eq width 'max-content)
            (+ (cdr (setf (ebox-geo-iused geo) (ebox--intrinsic node))) extras))
           ((or (eq width 'fit-content) (eq mode 'shrink)
                (and (consp width) (eq (car width) 'fit-content)))
            (let ((size (setf (ebox-geo-iused geo) (ebox--intrinsic node))))
              (min (+ (cdr size) extras) (max (+ (car size) extras) space))))
           (t space)))
         (lo (ebox--px (ebox-cs-min-width cs) cs avail))
         (hi (ebox--px (ebox-cs-max-width cs) cs avail)))
    (unless (eq mode 'exact)
      (when hi (setq bw (min bw (if (eq (ebox-cs-box-sizing cs) 'content-box)
                                    (+ hi extras) hi))))
      (when lo (setq bw (max bw (if (eq (ebox-cs-box-sizing cs) 'content-box)
                                    (+ lo extras) lo)))))
    (max bw extras)))

(defun ebox--resolve-height (node geo content cbh fh)
  "Return NODE's border-box height for CONTENT lines."
  (let* ((cs (ebox-node-cs node))
         (extras (+ (ebox-geo-pt geo) (ebox-geo-pb geo)))
         (cbox (eq (ebox-cs-box-sizing cs) 'content-box))
         (natural (+ content extras))
         (fixed (ebox--lines (ebox-cs-height cs) cs cbh))
         (bh (cond (fh fh)
                   (fixed (if cbox (+ fixed extras) fixed))
                   ((and (eq (ebox-cs-height cs) 'stretch) cbh)
                    (max 0 (- cbh (ebox-geo-mt geo) (ebox-geo-mb geo))))
                   (t natural)))
         (lo (ebox--lines (ebox-cs-min-height cs) cs cbh))
         (hi (ebox--lines (ebox-cs-max-height cs) cs cbh)))
    (unless fh
      (when hi (setq bh (min bh (if cbox (+ hi extras) hi))))
      (when lo (setq bh (max bh (if cbox (+ lo extras) lo)))))
    (when (and (eq (ebox-cs-overflow cs) 'visible) (> natural bh))
      (setq bh natural))
    (max bh extras)))

(defun ebox--definite-height (node geo cbh fh)
  "Return NODE's definite content height in lines, or nil."
  (let* ((cs (ebox-node-cs node))
         (extras (+ (ebox-geo-pt geo) (ebox-geo-pb geo)))
         (fixed (and (not fh) (ebox--lines (ebox-cs-height cs) cs cbh))))
    (cond
     (fh (max 0 (- fh extras)))
     (fixed
      (let* ((cbox (eq (ebox-cs-box-sizing cs) 'content-box))
             (bh (if cbox (+ fixed extras) fixed))
             (lo (ebox--lines (ebox-cs-min-height cs) cs cbh))
             (hi (ebox--lines (ebox-cs-max-height cs) cs cbh)))
        (when hi (setq bh (min bh (if cbox (+ hi extras) hi))))
        (when lo (setq bh (max bh (if cbox (+ lo extras) lo))))
        (max 0 (- bh extras))))
     ((and cbh (eq (ebox-cs-height cs) 'stretch))
      (max 0 (- (ebox--resolve-height node geo 0 cbh nil) extras))))))

(defun ebox--pos-extent (geo content)
  "Return CONTENT lines extended to the bottom of GEO's positioned items."
  (ebox--do-items (item geo)
    (setq content (max content (+ (ebox--item-y item) (ebox-node-h item)))))
  content)

(defun ebox--resolved-scroll (node content viewport)
  "Return NODE's scroll offset for CONTENT lines shown in VIEWPORT lines."
  (let ((limit (max 0 (- content viewport))))
    (if (and (ebox-node-pinned node)
             (eq (ebox--cv (ebox-node-cs node) 'ebox/scroll-anchor)
                 'end))
        (setf (ebox-node-scroll node) limit)
      (max 0 (min (ebox-node-scroll node) limit)))))

(defun ebox--stack-items (geo items gap)
  "Stack the list ITEMS with GAP lines between them in GEO; return the height."
  (let ((y 0) (first t))
    (ebox--release-items ebox--old-items)
    (dolist (item items)
      (unless first (setq y (+ y gap)))
      (setq first nil)
      (if (ebox-para-p item) (setf (ebox-para-y item) y) (setf (ebox-node-y item) y))
      (setq y (+ y (ebox--item-h item))))
    (setf (ebox-geo-items geo) (ebox--seq-build items #'ebox--item-ref)
          (ebox-geo-n geo) (length items)
          (ebox-geo-stack geo) t
          (ebox-geo-kind geo) 'stack
          (ebox-geo-gap geo) gap)
    y))

(defun ebox--cross-x (node cw align)
  "Return NODE's x in CW content pixels for cross ALIGN."
  (let ((free (- cw (ebox-node-w node))))
    (pcase align
      ('center (max 0 (/ free 2)))
      ('end (max 0 free))
      (_ 0))))

(defun ebox--layout-flow (node geo cbh)
  "Lay out box NODE's block and inline children; return content height."
  (let* ((cw (ebox-geo-cw geo))
         (groups (ebox--flow-groups node))
         items)
    (if (and groups (null (cdr groups)) (consp (car groups)))
        (ebox--layout-para-items node geo (car groups))
      (dolist (group groups)
        (if (consp group)
            (push (ebox--layout-para (ebox-para--make :owner node :nodes group) cw) items)
          (ebox--layout group cw 'stretch cbh)
          (setf (ebox-node-x group) 0)
          (push group items)))
      (ebox--stack-items geo (nreverse items) 0))))

(defun ebox--layout-column (node geo cbh)
  "Lay out column NODE; return content height."
  (let* ((cs (ebox-node-cs node))
         (cw (ebox-geo-cw geo))
         (cross (ebox-cs-cross cs))
         (gap (or (ebox--lines (ebox-cs-gap cs) cs cbh) 0))
         items)
    (ebox--do-kids (child node)
      (unless (ebox--abs-p child)
        (ebox--layout child cw (if (eq cross 'stretch) 'stretch 'shrink) cbh)
        (setf (ebox-node-x child) (ebox--cross-x child cw cross))
        (push child items)))
    (ebox--stack-items geo (nreverse items) gap)))

(defun ebox--pct-spec-p (value)
  "Return non-nil when size VALUE contains a percentage expression."
  (and (consp value)
       (or (eq (car value) '%)
           (cl-some #'ebox--pct-spec-p (cdr value)))))

(defun ebox--row-child-uses-pct-p (child)
  "Return non-nil when CHILD's horizontal sizing depends on row width."
  (unless (eq (ebox-node-tag child) 'text)
    (let ((ccs (ebox-node-cs child)))
      (or (ebox--pct-spec-p (ebox-cs-width ccs))
          (ebox--pct-spec-p (ebox-cs-min-width ccs))
          (ebox--pct-spec-p (ebox-cs-max-width ccs))
          (ebox--pct-spec-p (ebox-cs-ml ccs))
          (ebox--pct-spec-p (ebox-cs-mr ccs))
          (ebox--pct-spec-p (ebox-cs-pl ccs))
          (ebox--pct-spec-p (ebox-cs-pr ccs))))))

(defun ebox--layout-row (node geo cbh)
  "Lay out row NODE; return content height."
  (let* ((cs (ebox-node-cs node))
         (cw (ebox-geo-cw geo))
         (cross (ebox-cs-cross cs))
         (gap (or (ebox--px (ebox-cs-gap cs) cs cw) 0))
         (x 0) (height 0) items)
    (ebox--do-kids (child node)
      (unless (ebox--abs-p child)
        (when items (setq x (+ x gap)))
        (let* ((avail (if (ebox--row-child-uses-pct-p child)
                          cw
                        (max 0 (- cw x))))
               (natural (ebox--natural-h child avail 'shrink cbh)))
          (setf (ebox-node-x child) x (ebox-node-y child) 0)
          (setq x (+ x (ebox-node-w child))
                height (max height natural))
          (push (list child avail natural) items))))
    (setq items (nreverse items))
    (pcase-dolist (`(,child ,avail ,natural) items)
      (ebox--place-h child avail 'shrink cbh natural
                     (and (eq cross 'stretch) (< natural height)
                          (memq (ebox-cs-height (ebox-node-cs child)) '(auto nil))
                          (not (eq (ebox-node-tag child) 'text))
                          height)))
    (setq items (mapcar #'car items))
    (dolist (child items)
      (setf (ebox-node-y child)
            (pcase cross
              ('center (/ (- height (ebox-node-h child)) 2))
              ('end (- height (ebox-node-h child)))
              (_ 0))))
    (ebox--set-items geo (vconcat items))
    (setf (ebox-geo-stack geo) nil
          (ebox-geo-kind geo) 'pos)
    height))

(defun ebox--layout-overlay (host node &optional record)
  "Lay out and place overlay NODE in HOST; return non-nil when it changed."
  (let* ((hgeo (ebox-node-layout host))
         (old (list (ebox-node-x node) (ebox-node-y node) (ebox-node-w node)
                    (ebox-node-h node) (ebox-node-placed node)))
         (saved-rec (and ebox--ctx (ebox--layout-ctx-record ebox--ctx))))
    (when ebox--ctx
      (setf (ebox--layout-ctx-record ebox--ctx) record))
    (unwind-protect
        (ebox--layout node (ebox-geo-bw hgeo) 'shrink (ebox-geo-bh hgeo))
      (when ebox--ctx
        (setf (ebox--layout-ctx-record ebox--ctx) saved-rec)))
    (let ((origin (ebox--place-overlay host node)))
      (setf (ebox-node-x node) (if origin (car origin) 0)
            (ebox-node-y node) (if origin (cdr origin) 0)
            (ebox-node-placed node) (and origin t))
      (not (equal old (list (ebox-node-x node) (ebox-node-y node) (ebox-node-w node)
                            (ebox-node-h node) (and origin t)))))))

(defun ebox--layout-overlays (host)
  "Lay out every overlay registered on HOST after its flow layout."
  (dolist (node (ebox--ordered-overlays host))
    (setf (ebox-node-dirty node) (logior (ebox-node-dirty node) ebox--d-layout))
    (ebox--layout-overlay host node)))

(defun ebox--do-layout (node avail mode cbh fh)
  "Compute NODE's geometry and items for the given constraints."
  (let* ((old (ebox-node-layout node))
         (ebox--old-items (and old (ebox-geo-items old)))
         (geo (ebox--box-metrics node avail old))
         (tag (ebox-node-tag node))
         (bw (if (eq tag 'text)
                 (if (eq mode 'shrink)
                     (let ((size (setf (ebox-geo-iused geo) (ebox--intrinsic node))))
                       (min (cdr size) (max (car size) avail)))
                   avail)
               (ebox--resolve-width node geo avail mode)))
         (cw (max 0 (- bw (ebox--h-extras geo))))
         (inner-cbh (ebox--definite-height node geo cbh fh))
         (content
          (progn
            (setf (ebox-geo-cw geo) cw (ebox-geo-bw geo) bw
                  (ebox-node-layout node) geo)
            (pcase tag
              ('text (ebox--layout-para-items node geo (list node)))
              ('image (ebox--layout-image node geo))
              ('box (ebox--layout-flow node geo inner-cbh))
              ('column (ebox--layout-column node geo inner-cbh))
              ('row (ebox--layout-row node geo inner-cbh))
              ('flex (funcall ebox--layout-flex-fn node geo inner-cbh))
              ('grid (funcall ebox--layout-grid-fn node geo inner-cbh)))))
         (content (if (eq (ebox-geo-kind geo) 'pos)
                      (ebox--pos-extent geo content)
                    content))
         (bh (if (eq tag 'text) content
               (ebox--resolve-height node geo content cbh fh))))
    (setf (ebox-geo-ch geo) content
          (ebox-geo-bh geo) bh
          (ebox-geo-vh geo) (max 0 (- bh (ebox-geo-pt geo) (ebox-geo-pb geo)))
          (ebox-geo-scroll geo)
          (ebox--resolved-scroll
           node content (max 0 (- bh (ebox-geo-pt geo) (ebox-geo-pb geo))))
          (ebox-node-w node) (+ bw (ebox--h-margins geo))
          (ebox-node-h node) (+ bh (ebox-geo-mt geo) (ebox-geo-mb geo)))
    (ebox--layout-overlays node)
    node))

(provide 'ebox-layout)

;;; ebox-layout.el ends here
