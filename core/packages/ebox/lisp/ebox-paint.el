;;; ebox-paint.el --- Line composition, overlay splicing, and row struts -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Composes laid-out Ebox nodes into flat lists of display strings per root
;; line: stacked/positioned content items, background-composited image slices,
;; borders and shapes, z-ordered overlays with backdrop filtering, interactive
;; decoration, and leading row struts.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-image)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-layout)
(require 'ebox-paint-backdrop)

;;;; Item lookup and image compositing

(defun ebox--item-parts (item i tail)
  "Return the strings of line I of ITEM's margin box followed by TAIL."
  (if (ebox-para-p item)
      (let ((lines (ebox-para-lines item)))
        (cons (if (< i (length lines)) (aref lines i)
                (ebox--space (ebox-para-w item)
                             (ebox-cs-padface (ebox-node-cs (ebox-para-owner item)))))
              tail))
    (cons (ebox--node-parts item i) tail)))

(defun ebox--find-item-next-cursor (seq runs nr cr cidx rn ci)
  "Probe the stacked item immediately after (CR, CIDX) for content line CI."
  (let* ((same (< (1+ cidx) rn))
         (nr2 (if same cr (1+ cr)))
         (ni2 (if same (1+ cidx) 0)))
    (if (>= nr2 nr)
        nil
      (let ((run2 (aref runs nr2)))
        (if (>= ni2 (ebox-run-n run2))
            'miss
          (let* ((item2 (aref (ebox-run-vec run2) ni2))
                 (y2 (+ (ebox-run-dy run2)
                        (if (ebox-para-p item2)
                            (ebox-para-y item2)
                          (ebox-node-y item2)))))
            (cond
             ((< ci y2) nil)
             ((< ci (+ y2 (ebox--item-h item2)))
              (setf (ebox-seq-cr seq) nr2 (ebox-seq-ci seq) ni2)
              item2)
             (t 'miss))))))))

(defun ebox--find-item-at-cursor (seq runs nr ci)
  "Check SEQ's cursor for line CI; return item, nil, or `miss'."
  (let ((cr (ebox-seq-cr seq))
        (cidx (ebox-seq-ci seq)))
    (if (not (and (>= cr 0) (< cr nr)))
        'miss
      (let* ((run (aref runs cr))
             (rn (ebox-run-n run)))
        (if (not (and (>= cidx 0) (< cidx rn)))
            'miss
          (let* ((item (aref (ebox-run-vec run) cidx))
                 (y (+ (ebox-run-dy run)
                       (if (ebox-para-p item) (ebox-para-y item) (ebox-node-y item))))
                 (end (+ y (ebox--item-h item))))
            (cond
             ((and (>= ci y) (< ci end)) item)
             ((< ci end) 'miss)
             (t (ebox--find-item-next-cursor seq runs nr cr cidx rn ci)))))))))

(defun ebox--find-item-bsearch (seq runs nr ci)
  "Binary search RUNS of SEQ for the stacked item covering content line CI."
  (let ((lo 0) (hi (1- nr)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi 1) 2)))
        (if (<= (ebox--item-y (aref (ebox-run-vec (aref runs mid)) 0)) ci)
            (setq lo mid)
          (setq hi (1- mid)))))
    (when (>= hi 0)
      (let* ((r lo)
             (run (aref runs r))
             (vec (ebox-run-vec run))
             (dy (ebox-run-dy run))
             (ilo 0)
             (ihi (1- (ebox-run-n run)))
             found)
        (while (and (<= ilo ihi) (not found))
          (let* ((mid (/ (+ ilo ihi) 2))
                 (item (aref vec mid))
                 (y (+ dy (if (ebox-para-p item) (ebox-para-y item) (ebox-node-y item)))))
            (cond ((< ci y) (setq ihi (1- mid)))
                  ((>= ci (+ y (ebox--item-h item))) (setq ilo (1+ mid)))
                  (t (setf (ebox-seq-cr seq) r (ebox-seq-ci seq) mid)
                     (setq found item)))))
        found))))

(defun ebox--find-item (geo ci)
  "Return the stacked item in GEO covering content line CI, or nil."
  (let* ((seq (ebox-geo-items geo))
         (runs (ebox-seq-runs seq))
         (nr (ebox-seq-nr seq)))
    (when (> nr 0)
      (let ((hit (ebox--find-item-at-cursor seq runs nr ci)))
        (if (eq hit 'miss)
            (ebox--find-item-bsearch seq runs nr ci)
          hit)))))

(defvar ebox--image-backgrounds (make-hash-table :test 'eq :weakness 'key)
  "Image descriptors and slice strings to alists of (BACKGROUND . VARIANT).")

(defun ebox--background-variant (object bg make)
  "Return OBJECT's variant for BG, building it with MAKE once."
  (let ((variants (gethash object ebox--image-backgrounds)))
    (or (cdr (assoc bg variants))
        (let ((variant (funcall make)))
          (puthash object (cons (cons bg variant) variants) ebox--image-backgrounds)
          variant))))

(defun ebox--image-kitty-bg (line bg)
  "Composite Kitty placeholder LINE over background color BG."
  (let* ((face (get-text-property 0 'face line))
         (cur-bg (and (consp face) (plist-get face :background))))
    (if (equal bg cur-bg)
        line
      (ebox--background-variant
       line bg
       (lambda ()
         (let* ((copy (copy-sequence line))
                (fg (and (consp face) (plist-get face :foreground)))
                (new-face (if bg
                              (list :foreground fg :background bg)
                            (list :foreground fg))))
           (put-text-property 0 (length copy) 'face new-face copy)
           copy))))))

(defun ebox--image-raster-bg (line display image bg)
  "Composite raster/SVG slice LINE with DISPLAY and IMAGE over color BG."
  (let* ((face (and (> (length line) 0) (get-text-property 0 'face line)))
         (face-bg (and (consp face) (plist-get face :background))))
    (if (or (not image)
            (and (equal bg (plist-get (cdr image) :background))
                 (equal bg face-bg)))
        line
      (ebox--background-variant
       line bg
       (lambda ()
         (let ((copy (copy-sequence line))
               (variant (ebox--background-variant
                         image bg
                         (lambda ()
                           (cons 'image
                                 (if bg
                                     (plist-put (copy-sequence (cdr image))
                                                :background bg)
                                   (cl-loop for (key value) on (cdr image) by #'cddr
                                            unless (eq key :background)
                                            append (list key value))))))))
           (put-text-property 0 1 'display (append (butlast display) (list variant))
                              copy)
           (when bg
             (add-face-text-property 0 1 (list :background bg) t copy))
           copy))))))

(defun ebox--image-on-background (line node)
  "Return image slice LINE composited over NODE's background."
  (let* ((bg (and (not noninteractive)
                  (or (ebox-cs-bg (ebox-node-cs node))
                      (let ((p (ebox-node-parent node)) (pbg nil))
                        (while (and p (not pbg))
                          (setq pbg (ebox-cs-bg (ebox-node-cs p))
                                p (ebox-node-parent p)))
                        pbg))))
         (bg (and (stringp bg) bg))
         (kitty (and (> (length line) 0) (get-text-property 0 'ebox-kitty-image line)))
         (display (and (> (length line) 0) (get-text-property 0 'display line)))
         (image (and (consp display) (eq (car-safe (car (last display))) 'image)
                     (car (last display)))))
    (if kitty
        (ebox--image-kitty-bg line bg)
      (ebox--image-raster-bg line display image bg))))

;;;; Content and border composition

(defun ebox--content-parts-image (node geo ci cw padface tail)
  "Compose content line CI for image NODE of width CW."
  (if (< ci (ebox-geo-n geo))
      (let* ((width (ebox--image-width node))
             (line (ebox--image-on-background (aref (ebox-geo-items geo) ci) node))
             (fill (- cw width)))
        (cond
         ((< fill 0) (cons (car (ebox--split-parts (list line) cw)) tail))
         ((> fill 0)
          (cons line (cons (ebox--space fill padface) tail)))
         (t (cons line tail))))
    (cons (ebox--space cw padface) tail)))

(defun ebox--content-parts-stack (geo ci cw padface tail)
  "Compose content line CI for stacked container GEO of width CW."
  (let ((item (ebox--find-item geo ci)))
    (if (null item)
        (cons (ebox--space cw padface) tail)
      (let ((x (ebox--item-x item)) (w (ebox--item-w item)))
        (if (> (+ x w) cw)
            (nconc (when (> (min x cw) 0)
                     (list (ebox--space (min x cw) padface)))
                   (when (< x cw)
                     (car (ebox--split-parts
                           (ebox--join-parts
                            (ebox--item-parts item (- ci (ebox--item-y item)) nil))
                           (- cw x))))
                   tail)
          (let* ((right (- cw x w))
                 (parts (ebox--item-parts
                         item (- ci (ebox--item-y item))
                         (if (> right 0)
                             (cons (ebox--space right padface) tail)
                           tail))))
            (if (> x 0)
                (cons (ebox--space x padface) parts)
              parts)))))))

(defun ebox--clip-item-parts (parts skip vis total)
  "Return PARTS clipped by SKIP pixels on the left to VIS pixels wide."
  (let ((flat (ebox--join-parts parts)))
    (when (> skip 0)
      (setq flat (cdr (ebox--split-parts flat skip))))
    (when (< (+ skip vis) total)
      (setq flat (car (ebox--split-parts flat vis))))
    flat))

(defun ebox--content-parts-pos-overlap (hits ci cw padface tail)
  "Composite overlapping HITS on line CI into CW pixels in DOM paint order."
  (let ((parts (if (> cw 0) (list (ebox--space cw padface)) nil)))
    (dolist (item hits)
      (let* ((x (ebox--item-x item))
             (w (ebox--item-w item))
             (start (max x 0))
             (end (min (+ x w) cw))
             (vis (- end start)))
        (when (> vis 0)
          (let ((seg (ebox--join-parts
                      (ebox--item-parts item (- ci (ebox--item-y item)) nil))))
            (when (or (> start x) (< vis w))
              (setq seg (ebox--clip-item-parts seg (- start x) vis w)))
            (setq parts (ebox--splice-parts parts start seg vis))))))
    (nconc parts tail)))

(defun ebox--content-parts-pos (geo ci cw padface tail)
  "Compose content line CI for positioned/row/flex/grid container GEO."
  (let ((items (ebox-geo-items geo))
        (hits nil) (sorted t) (last most-negative-fixnum))
    (dotimes (i (ebox-geo-n geo))
      (let* ((item (aref items i))
             (y (ebox--item-y item)))
        (when (and (>= ci y) (< ci (+ y (ebox--item-h item))))
          (when (< (ebox--item-x item) last) (setq sorted nil))
          (setq last (ebox--item-x item))
          (push item hits))))
    (setq hits (nreverse hits))
    (let* ((ordered (if sorted hits
                      (sort (copy-sequence hits)
                            (lambda (a b) (< (ebox--item-x a) (ebox--item-x b))))))
           (overlap nil)
           (prev-end most-negative-fixnum))
      (dolist (item ordered)
        (let ((x (ebox--item-x item)) (w (ebox--item-w item)))
          (when (< x prev-end) (setq overlap t))
          (setq prev-end (max prev-end (+ x w)))))
      (if overlap
          (ebox--content-parts-pos-overlap hits ci cw padface tail)
        (let ((cursor 0) (shown nil))
          (dolist (item ordered)
            (let* ((x (ebox--item-x item))
                   (w (ebox--item-w item))
                   (start (max x cursor))
                   (end (min (+ x w) cw)))
              (when (and (< start cw) (> end start))
                (push (list (- start cursor) item (- start x) (- end start) w) shown)
                (setq cursor end))))
          (when (> cw cursor)
            (setq tail (cons (ebox--space (- cw cursor) padface) tail)))
          (dolist (entry shown tail)
            (pcase-let* ((`(,gap ,item ,skip ,vis ,w) entry)
                         (parts (ebox--item-parts item (- ci (ebox--item-y item)) nil)))
              (when (or (> skip 0) (< vis w))
                (setq parts (ebox--clip-item-parts parts skip vis w)))
              (setq tail (if (> gap 0)
                             (cons (ebox--space gap padface) (nconc parts tail))
                           (nconc parts tail))))))))))

(defun ebox--content-parts (node geo ci tail)
  "Return the strings of content line CI of NODE followed by TAIL."
  (let ((cw (ebox-geo-cw geo))
        (padface (ebox-cs-padface (ebox-node-cs node))))
    (pcase (ebox-geo-kind geo)
      ('image (ebox--content-parts-image node geo ci cw padface tail))
      ('stack (ebox--content-parts-stack geo ci cw padface tail))
      (_ (ebox--content-parts-pos geo ci cw padface tail)))))

(defun ebox--border-inner-parts (node geo cs bi padface parts)
  "Compose NODE's inner border-box line BI (padding, shape, content) before PARTS."
  (let* ((pt (ebox-geo-pt geo))
         (vh (ebox-geo-vh geo))
         (shape (and (ebox-cs-shaped cs) (ebox--shape node geo bi)))
         (lshape (and (not (ebox-cs-blc cs)) shape))
         (rshape (and (not (ebox-cs-brc cs)) shape))
         (inner (- (ebox-geo-bw geo) (ebox-geo-bl geo) (ebox-geo-br geo)))
         (lh (and shape (ebox--line-px))))
    (cond
     ((and shape (or (>= (car shape) lh) (<= (cadr shape) 0)))
      (cons (ebox--space inner (ebox--parent-padface node)) parts))
     ((and shape (or (> (car shape) 0) (< (cadr shape) lh)))
      (pcase-let ((`(,top ,bottom ,radius ,inside ,outside) shape))
        (cons (ebox--shape-image inner 0 inner (max top -1000) (min bottom 1000)
                                 radius inside outside)
              parts)))
     ((or (< bi pt) (>= bi (+ pt vh)))
      (if (or lshape rshape)
          (let ((half (/ inner 2)))
            (append (if lshape (ebox--shape-end lshape t half padface)
                      (list (ebox--space half padface)))
                    (if rshape (ebox--shape-end rshape nil (- inner half) padface)
                      (list (ebox--space (- inner half) padface)))
                    parts))
        (if (> inner 0) (cons (ebox--space inner padface) parts) parts)))
     (t
      (let* ((pl (ebox-geo-pl geo))
             (pr (ebox-geo-pr geo))
             (rtail (cond (rshape (append (ebox--shape-end rshape nil pr padface) parts))
                          ((> pr 0) (cons (ebox--space pr padface) parts))
                          (t parts)))
             (mid (ebox--content-parts
                   node geo (+ (- bi pt) (ebox-geo-scroll geo)) rtail)))
        (cond (lshape (append (ebox--shape-end lshape t pl padface) mid))
              ((> pl 0) (cons (ebox--space pl padface) mid))
              (t mid)))))))

(defun ebox--border-decorate-whole (node geo cs bi top bottom parts tail)
  "Apply overlays, rounded outlines, and top/bottom border rules to PARTS."
  (let* ((line (if (ebox-node-overlays node)
                   (ebox--apply-overlays node geo bi (ebox--join-parts parts))
                 parts))
         (rounded (and (or top bottom) (not noninteractive)
                       (display-graphic-p (ebox--paint-frame))
                       (ebox--rounded-outline-parts node geo bi line))))
    (cond
     (rounded (cons rounded tail))
     ((not (or top bottom)) (cons line tail))
     (t
      (setq line (ebox--join-fresh line))
      (puthash line (ebox-geo-bw geo) ebox--part-widths)
      (let ((framed (and (or (and top (< bi (ebox-geo-pt geo)))
                             (and bottom (>= bi (+ (ebox-geo-pt geo) (ebox-geo-vh geo)))))
                         (ebox--text-border-rules-p)
                         (ebox--text-frame-ink-p line)
                         (ebox--text-frame-row node geo top))))
        (if framed
            (cons framed tail)
          (when top
            (let ((c (ebox-cs-btc cs)))
              (ebox--add-border-face line :overline (if (eq c 'default) t c))))
          (when bottom
            (let ((c (ebox-cs-bbc cs)))
              (ebox--add-border-face
               line :underline
               (list :position t :color (if (eq c 'default) 'foreground-color c)))))
          (cons line tail)))))))

(defun ebox--border-parts (node geo bi tail)
  "Return the strings of border-box line BI of NODE followed by TAIL."
  (let* ((cs (ebox-node-cs node))
         (padface (ebox-cs-padface cs))
         (pt (ebox-geo-pt geo))
         (pb (ebox-geo-pb geo))
         (vh (ebox-geo-vh geo))
         (bh (ebox-geo-bh geo))
         (top (and (ebox-cs-btop cs) (= bi 0)))
         (bottom (and (ebox-cs-bbot cs) (= bi (1- bh))))
         (has-border (or (ebox-cs-btop cs) (ebox-cs-bbot cs)
                         (ebox-cs-blc cs) (ebox-cs-brc cs)))
         (sub-top-row (and (= bi 0) (< bi pt)))
         (sub-bot-row (and (= bi (1- bh)) (>= bi (+ pt vh))))
         (sub-it (if (and sub-top-row has-border) (ebox--pad-inset (ebox-cs-pt cs) pt) 0))
         (sub-ib (if (and sub-bot-row has-border) (ebox--pad-inset (ebox-cs-pb cs) pb) 0))
         (sub-row (and has-border (or (> sub-it 0) (> sub-ib 0))
                       (ebox--subline-border-row
                        node geo bi sub-top-row sub-bot-row sub-it sub-ib))))
    (if sub-row
        (cons (if (ebox-node-overlays node)
                  (ebox--apply-overlays node geo bi (copy-sequence sub-row))
                sub-row)
              tail)
      (let* ((whole (or top bottom (ebox-node-overlays node)))
             (parts (if whole nil tail)))
        (when (ebox-cs-brc cs)
          (push (ebox--border-side (ebox-geo-br geo) (ebox-cs-brc cs) 'right
                                   (ebox--rule-padface node padface))
                parts))
        (setq parts (ebox--border-inner-parts node geo cs bi padface parts))
        (when (ebox-cs-blc cs)
          (push (ebox--border-side (ebox-geo-bl geo) (ebox-cs-blc cs) 'left
                                   (ebox--rule-padface node padface))
                parts))
        (if whole
            (ebox--border-decorate-whole node geo cs bi top bottom parts tail)
          parts)))))

;;;; Node composition cache

(defconst ebox--line-cache-max 8192
  "Largest margin-box height whose composed lines a node caches.")

(defun ebox--node-parts (node i)
  "Return the strings composing line I of NODE's margin box.
The list is cached on NODE and shared; callers copy it before changing it."
  (let* ((cache (ebox-node-lines node))
         (hit (and (vectorp cache) (< i (length cache)) (aref cache i))))
    (or hit
        (let ((parts (or (ebox--compose-parts node i) (list ""))))
          (cond
           ((vectorp cache) (when (< i (length cache)) (aset cache i parts)))
           ((<= (ebox-node-h node) ebox--line-cache-max)
            (let ((vec (make-vector (ebox-node-h node) nil)))
              (when (< i (length vec)) (aset vec i parts))
              (setf (ebox-node-lines node) vec)))
           ((not (eq cache t)) (setf (ebox-node-lines node) t)))
          parts))))

(defun ebox--compose-fast-stack (geo cs i)
  "Compose line I of a plain unbordered stacked box GEO with style CS."
  (let ((cw (ebox-geo-cw geo))
        (padface (ebox-cs-padface cs))
        (item (ebox--find-item geo i)))
    (if (null item)
        (list (ebox--space cw padface))
      (let ((x (ebox--item-x item)) (w (ebox--item-w item)))
        (if (> (+ x w) cw)
            (nconc (when (> (min x cw) 0)
                     (list (ebox--space (min x cw) padface)))
                   (when (< x cw)
                     (car (ebox--split-parts
                           (ebox--join-parts
                            (ebox--item-parts item (- i (ebox--item-y item)) nil))
                           (- cw x)))))
          (let* ((right (- cw x w))
                 (parts (ebox--item-parts
                         item (- i (ebox--item-y item))
                         (when (> right 0) (list (ebox--space right padface))))))
            (if (> x 0) (cons (ebox--space x padface) parts) parts)))))))

(defun ebox--compose-parts (node i)
  "Compose the strings of line I of NODE's margin box."
  (let* ((geo (ebox-node-layout node))
         (cs (ebox-node-cs node))
         (mt (ebox-geo-mt geo)))
    (if (and (eq (ebox-geo-kind geo) 'stack)
             (zerop mt) (zerop (ebox-geo-ml geo)) (zerop (ebox-geo-mr geo))
             (zerop (ebox-geo-pt geo)) (zerop (ebox-geo-pl geo)) (zerop (ebox-geo-pr geo))
             (zerop (ebox-geo-bl geo)) (zerop (ebox-geo-br geo))
             (zerop (ebox-geo-scroll geo))
             (not (ebox-cs-btop cs)) (not (ebox-cs-bbot cs))
             (not (ebox-cs-shaped cs)) (not (ebox-cs-hidden cs))
             (not (ebox-node-overlays node)) (not (ebox-node-inter node))
             (not (ebox--node-scopes-use-hover-p node))
             (>= i 0) (< i (ebox-geo-vh geo)))
        (ebox--compose-fast-stack geo cs i)
      (let ((parts
             (if (or (< i mt) (>= i (+ mt (ebox-geo-bh geo))) (ebox--hidden-p node))
                 (list (ebox--space (ebox-node-w node) (ebox--parent-padface node)))
               (let* ((ml (ebox-geo-ml geo)) (mr (ebox-geo-mr geo))
                      (face (and (or (> ml 0) (> mr 0)) (ebox--parent-padface node)))
                      (inner (ebox--border-parts
                              node geo (- i mt)
                              (when (> mr 0) (list (ebox--space mr face))))))
                 (if (> ml 0) (cons (ebox--space ml face) inner) inner)))))
        (if (and ebox--decorate-function
                 (or (ebox-node-inter node)
                     (ebox--node-scopes-use-hover-p node)))
            (let ((line (funcall ebox--decorate-function node (ebox--join-fresh parts) t)))
              (puthash line (ebox-node-w node) ebox--part-widths)
              (list line))
          parts)))))

;;;; Overlays and root lines

(defun ebox--raised-kids (host overlays)
  "Return HOST's relatively positioned flow children above some of OVERLAYS."
  (let ((low (ebox-cs-z (ebox-node-cs (car overlays)))) raised)
    (ebox--do-kids (kid host)
      (let ((cs (ebox-node-cs kid)))
        (when (and cs (ebox-node-layout kid)
                   (eq (ebox-cs-position cs) 'relative) (not (ebox-cs-abs cs))
                   (> (ebox-cs-z cs) low))
          (push kid raised))))
    raised))

(defun ebox--splice-node (parts node x y bi bw &optional transparent)
  "Splice NODE's margin-box line at border-box line BI into PARTS."
  (let ((row (- bi y)))
    (if (or (< row 0) (>= row (ebox-node-h node)) (ebox--hidden-p node))
        parts
      (let* ((skip (max 0 (- x)))
             (x (max 0 x))
             (w (min (- (ebox-node-w node) skip) (max 0 (- bw x)))))
        (if (<= w 0)
            parts
          (let ((segment (ebox--join-parts (ebox--node-parts node row))))
            (when (> skip 0)
              (setq segment (cdr (ebox--split-parts segment skip))))
            (when (< w (- (ebox-node-w node) skip))
              (setq segment (car (ebox--split-parts segment w))))
            (when transparent
              (setq segment
                    (ebox--over-backgrounds
                     segment (car (ebox--split-parts (cdr (ebox--split-parts parts x)) w)))))
            (when-let* ((filter (ebox--cv (ebox-node-cs node) 'ebox/backdrop-filter)))
              (when-let* (((= (cadr filter) 1))
                          (cell (ebox--backdrop-uniform-blank segment)))
                (let ((start (ebox--backdrop-text-boundary parts x nil))
                      (end (ebox--backdrop-text-boundary parts (+ x w) t)))
                  (setq x start w (- end start)
                        segment (list (ebox--unit-space w cell 0)))))
              (setq segment
                    (ebox--backdrop-filter-under
                     segment
                     (car (ebox--split-parts (cdr (ebox--split-parts parts x)) w))
                     filter)))
            (ebox--splice-parts parts x segment w)))))))

(defun ebox--apply-overlays (host geo bi parts)
  "Splice HOST's overlays intersecting border-box line BI into PARTS."
  (let ((overlays (ebox--live-overlays host))
        (bw (ebox-geo-bw geo)))
    (when overlays
      (setq overlays
            (sort (copy-sequence overlays)
                  (lambda (a b) (< (ebox-cs-z (ebox-node-cs a))
                                   (ebox-cs-z (ebox-node-cs b))))))
      (let* ((raised (ebox--raised-kids host overlays))
             (top (+ (ebox-geo-pt geo) (- (ebox-geo-scroll geo))))
             (left (+ (ebox-geo-bl geo) (ebox-geo-pl geo)))
             (shown (and raised (>= bi (ebox-geo-pt geo))
                         (< bi (+ (ebox-geo-pt geo) (ebox-geo-vh geo))))))
        (when shown
          (setq raised (sort raised (lambda (a b) (< (ebox-cs-z (ebox-node-cs a))
                                                     (ebox-cs-z (ebox-node-cs b)))))))
        (dolist (node overlays)
          (when shown
            (let ((z (ebox-cs-z (ebox-node-cs node))))
              (while (and raised (< (ebox-cs-z (ebox-node-cs (car raised))) z))
                (let ((kid (pop raised)))
                  (setq parts (ebox--splice-node parts kid (+ left (ebox--item-x kid))
                                                 (+ top (ebox--item-y kid)) bi bw t))))))
          (when (ebox-node-placed node)
            (setq parts (ebox--splice-node parts node (ebox-node-x node) (ebox-node-y node)
                                           bi bw))))
        (when shown
          (dolist (kid raised)
            (setq parts (ebox--splice-node parts kid (+ left (ebox--item-x kid))
                                           (+ top (ebox--item-y kid)) bi bw t))))))
    parts))

(defvar ebox--strut-part-cache nil
  "Last (STRUT HEAD-PROPS . PART) built by `ebox--row-strut-part'.")

(defun ebox--row-strut-part (strut head)
  "Return STRUT carrying HEAD's first cell's text properties."
  (let ((props (text-properties-at 0 head)))
    (if (and ebox--strut-part-cache
             (eq (car ebox--strut-part-cache) strut)
             (equal (cadr ebox--strut-part-cache) props))
        (cddr ebox--strut-part-cache)
      (let ((part (substring strut 0))
            (rest props))
        (while rest
          (unless (memq (car rest) '(display ebox-offset))
            (put-text-property 0 (length part) (car rest) (cadr rest) part))
          (setq rest (cddr rest)))
        (setq ebox--strut-part-cache (cons strut (cons props part)))
        part))))

(defun ebox--root-parts (root i)
  "Return the strings that line I of ROOT writes to a buffer, in order."
  (let ((parts (ebox--join-parts (ebox--node-parts root i))))
    (if-let* ((strut (ebox--row-strut))
              (head (car parts)))
        (cons (ebox--row-strut-part strut head) parts)
      parts)))

(defun ebox--clear-paint-caches ()
  "Clear paint row-strut and image-background caches."
  (setq ebox--strut-part-cache nil)
  (clrhash ebox--image-backgrounds))

(cl-pushnew #'ebox--clear-paint-caches ebox--cache-clear-hooks)

(provide 'ebox-paint)

;;; ebox-paint.el ends here
