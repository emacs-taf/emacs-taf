;;; ebox-grid.el --- CSS Grid track sizing and container layout -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Grid containers place items onto explicit or auto-generated rows and
;; columns, resolve fixed, intrinsic, minmax, and fractional track sizes, and
;; align placed children inside their grid areas.  Registers its layout and
;; intrinsic-width hooks on `ebox-layout' acyclically.

;;; Code:

(require 'cl-lib)
(require 'ebox-size)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-layout)
(require 'ebox-flex)

;;;; Track definitions and auto-placement

(defun ebox--grid-expand (tracks)
  "Expand `repeat' forms in TRACKS."
  (cl-mapcan
   (lambda (track)
     (if (and (consp track) (eq (car track) 'repeat))
         (let ((body (nth 2 track)))
           (setq body (if (and (consp body)
                               (not (memq (car body) '(fr minmax px ch lh % vw vh
                                                       calc min max clamp))))
                          body (list body)))
           (cl-loop repeat (nth 1 track) append (ebox--grid-expand body)))
       (list track)))
   (if (and (consp tracks) (memq (car tracks) '(fr minmax repeat px ch lh %)))
       (list tracks)
     tracks)))

(defun ebox--grid-track (track cs base horizontal)
  "Normalize TRACK to (KIND . DATA) resolving fixed sizes against BASE."
  (cond
   ((or (null track) (eq track 'auto)) '(auto))
   ((memq track '(min-content max-content)) (list track))
   ((and (consp track) (eq (car track) 'fr)) (cons 'fr (cadr track)))
   ((and (consp track) (eq (car track) 'minmax))
    (let ((lo (ebox--grid-track (nth 1 track) cs base horizontal))
          (hi (ebox--grid-track (nth 2 track) cs base horizontal)))
      (when (and (eq (car lo) 'fixed) (eq (car hi) 'fixed) (< (cdr hi) (cdr lo)))
        (setq hi lo))
      (list 'minmax lo hi)))
   (t (let ((size (if horizontal (ebox--px track cs base) (ebox--lines track cs base))))
        (if size (cons 'fixed (max 0 size)) '(auto))))))

(defun ebox--grid-tracks (cs id auto-id count base horizontal)
  "Return COUNT normalized tracks of CS from template ID and AUTO-ID."
  (let* ((explicit (mapcar (lambda (track) (ebox--grid-track track cs base horizontal))
                           (ebox--grid-expand (ebox--cv cs id))))
         (auto-value (ebox--cv cs auto-id))
         (auto (ebox--grid-track
                (if (and (consp auto-value) (null (cdr auto-value))
                         (not (memq (car auto-value) '(fr minmax px ch lh %))))
                    (car auto-value) auto-value)
                cs base horizontal)))
    (append explicit (make-list (max 0 (- count (length explicit))) auto))))

(defun ebox--grid-span-part (value)
  "Return (START . SPAN) of grid placement VALUE; START 0 means automatic."
  (pcase value
    ((or 'nil 'auto) (cons 0 1))
    ((pred integerp) (cons value 1))
    (`(:span ,span) (cons 0 span))
    (`(,start) (cons start 1))
    (`(,start :span ,span) (cons start span))
    (`(,start ,end) (cons start (- end start)))
    (_ (cons 0 1))))

(ebox--defstruct (ebox-gridi (:constructor ebox-gridi--make) (:copier nil))
  "One placed grid item."
  node (row 0) (col 0) (rspan 1) (cspan 1) (nat 0) width mode)

(ebox--defstruct (ebox--grid-board (:constructor ebox--grid-board-make) (:copier nil))
  "Incremental occupancy state during `ebox--grid-place'."
  cells nrows ncols flow (first (cons 0 0)) first-extent row-first column-first)

(defun ebox--grid-free-p (board r c rs cs)
  "Return non-nil when rectangle (R, C, RS, CS) is unoccupied on BOARD."
  (let ((cells (ebox--grid-board-cells board)))
    (cl-loop for i from r below (+ r rs)
             always (cl-loop for j from c below (+ c cs)
                             never (gethash (cons i j) cells)))))

(defun ebox--grid-mark (board r c rs cs)
  "Mark rectangle (R, C, RS, CS) occupied on BOARD and update extents."
  (let ((cells (ebox--grid-board-cells board)))
    (cl-loop for i from r below (+ r rs)
             do (cl-loop for j from c below (+ c cs)
                         do (puthash (cons i j) t cells)))
    (setf (ebox--grid-board-nrows board) (max (ebox--grid-board-nrows board) (+ r rs))
          (ebox--grid-board-ncols board) (max (ebox--grid-board-ncols board) (+ c cs)))))

(defun ebox--grid-first-in-row (board r)
  "Return first unoccupied column in row R of BOARD."
  (let ((cells (ebox--grid-board-cells board))
        (table (ebox--grid-board-row-first board)))
    (let ((c (gethash r table 0)))
      (while (gethash (cons r c) cells) (setq c (1+ c)))
      (puthash r c table))))

(defun ebox--grid-first-in-col (board c)
  "Return first unoccupied row in column C of BOARD."
  (let ((cells (ebox--grid-board-cells board))
        (table (ebox--grid-board-column-first board)))
    (let ((r (gethash c table 0)))
      (while (gethash (cons r c) cells) (setq r (1+ r)))
      (puthash c r table))))

(defun ebox--grid-first-free (board major across)
  "Advance and return first free `(MAJOR . MINOR)' cell on BOARD."
  (unless (eql (ebox--grid-board-first-extent board) across)
    (setf (ebox--grid-board-first board) (cons 0 0)
          (ebox--grid-board-first-extent board) across))
  (let* ((first (ebox--grid-board-first board))
         (cells (ebox--grid-board-cells board))
         (col-flow (eq (ebox--grid-board-flow board) 'column))
         (i (car first))
         (j (cdr first)))
    (while (and (< i major)
                (gethash (if col-flow (cons j i) (cons i j)) cells))
      (setq j (1+ j))
      (when (>= j across) (setq i (1+ i) j 0)))
    (setf (ebox--grid-board-first board) (cons i j))))

(defun ebox--grid-find-cell (board r c rs cs)
  "Return `(ROW . COL)' placement for an item of span (RS, CS) on BOARD."
  (let ((nrows (ebox--grid-board-nrows board))
        (ncols (ebox--grid-board-ncols board)))
    (cond
     ((and (>= r 0) (>= c 0)) (cons r c))
     ((>= r 0)
      (or (cl-loop for j from (ebox--grid-first-in-row board r) to (max 0 (- ncols cs))
                   when (ebox--grid-free-p board r j rs cs) return (cons r j))
          (cons r ncols)))
     ((>= c 0)
      (cl-loop for i from (ebox--grid-first-in-col board c) to nrows
               when (ebox--grid-free-p board i c rs cs) return (cons i c)))
     ((eq (ebox--grid-board-flow board) 'column)
      (let ((start (ebox--grid-first-free board ncols nrows)))
        (or (cl-loop for j from (car start) below ncols
                     thereis (cl-loop for i from (if (= j (car start)) (cdr start) 0)
                                      to (max 0 (- nrows rs))
                                      when (ebox--grid-free-p board i j rs cs)
                                      return (cons i j)))
            (cons 0 ncols))))
     (t
      (let ((start (ebox--grid-first-free board nrows ncols)))
        (or (cl-loop for i from (car start) below nrows
                     thereis (cl-loop for j from (if (= i (car start)) (cdr start) 0)
                                      to (max 0 (- ncols cs))
                                      when (ebox--grid-free-p board i j rs cs)
                                      return (cons i j)))
            (cons nrows 0)))))))

(defun ebox--grid-place (kids columns rows flow)
  "Place KIDS on a grid of at least COLUMNS by ROWS cells using FLOW.
Return (ITEMS ROW-COUNT COLUMN-COUNT) with zero-based cells."
  (let ((board (ebox--grid-board-make
                :cells (make-hash-table :test 'equal)
                :nrows (max 1 rows)
                :ncols (max 1 columns)
                :flow flow
                :row-first (make-hash-table)
                :column-first (make-hash-table)))
        items)
    (dolist (kid kids)
      (let* ((cs (ebox-node-cs kid))
             (rp (ebox--grid-span-part (ebox--cv cs 'ebox/grid-row)))
             (cp (ebox--grid-span-part (ebox--cv cs 'ebox/grid-column)))
             (rs (max 1 (or (ebox--cv cs 'ebox/grid-row-span) (cdr rp))))
             (cs* (max 1 (or (ebox--cv cs 'ebox/grid-column-span) (cdr cp))))
             (pos (ebox--grid-find-cell board (1- (car rp)) (1- (car cp)) rs cs*)))
        (ebox--grid-mark board (car pos) (cdr pos) rs cs*)
        (push (ebox-gridi--make :node kid :row (car pos) :col (cdr pos)
                                :rspan rs :cspan cs*)
              items)))
    (list (nreverse items)
          (ebox--grid-board-nrows board)
          (ebox--grid-board-ncols board))))

;;;; Track sizing

(defun ebox--grid-contribution (item kind horizontal cbw)
  "Return ITEM's KIND size contribution on the HORIZONTAL axis."
  (let* ((kid (ebox-gridi-node item))
         (span (if horizontal (ebox-gridi-cspan item) (ebox-gridi-rspan item))))
    (if horizontal
        (let ((outer (ebox--outer-intrinsic kid cbw t)))
          (pcase kind
            ('min-content (car outer))
            ('max-content (cdr outer))
            (_ (let ((cs (ebox-node-cs kid)))
                 (cond
                  ((eq (ebox-node-tag kid) 'text) (car outer))
                  ((and (> span 1) (null (ebox--px (ebox-cs-min-width cs) cs cbw))) 0)
                  ((ebox--px (ebox-cs-min-width cs) cs cbw)
                   (+ (ebox--node-h-margins kid cbw)
                      (ebox--bb-width cs (ebox-cs-min-width cs) cbw
                                      (ebox--node-h-extras kid cbw))))
                  ((eq (ebox-cs-overflow cs) 'visible) (car outer))
                  (t (+ (ebox--node-h-margins kid cbw)
                        (ebox--node-h-extras kid cbw))))))))
      (ebox-gridi-nat item))))

(defun ebox--grid-track-min (track)
  "Return fixed minimum size of normalized TRACK, or nil."
  (pcase (car track)
    ('fixed (cdr track))
    ('minmax (ebox--grid-track-min (nth 1 track)))
    (_ nil)))

(defun ebox--grid-track-max (track)
  "Return fixed maximum size of normalized TRACK, or nil."
  (pcase (car track)
    ('fixed (cdr track))
    ('minmax (ebox--grid-track-max (nth 2 track)))
    (_ nil)))

(defun ebox--grid-track-factor (track)
  "Return fractional flex factor of normalized TRACK, or 0."
  (pcase (car track)
    ('fr (cdr track))
    ('minmax (ebox--grid-track-factor (nth 2 track)))
    (_ 0)))

(defun ebox--grid-track-intrinsic (track index items horizontal cbw)
  "Return intrinsic base size of TRACK at INDEX for ITEMS."
  (pcase (car track)
    ('fixed (cdr track))
    ('minmax (ebox--grid-track-intrinsic (nth 1 track) index items horizontal cbw))
    (kind
     (let ((mode (if (eq kind 'fr) 'auto-min kind)) (best 0))
       (dolist (item items best)
         (let ((start (if horizontal (ebox-gridi-col item) (ebox-gridi-row item)))
               (span (if horizontal (ebox-gridi-cspan item) (ebox-gridi-rspan item))))
           (when (and (<= start index) (< index (+ start span))
                      (or (= span 1) (not horizontal) (eq mode 'auto-min)))
             (let ((contrib (ebox--grid-contribution item mode horizontal cbw)))
               (setq best (max best (if (> span 1) (/ contrib span) contrib)))))))))))

(defun ebox--grid-resolve-fr (sizes tracks flexible items horizontal avail gap cbw)
  "Distribute fractional space across FLEXIBLE track indices in SIZES."
  (let ((count (length tracks)))
    (if avail
        (let ((remaining (- avail (* gap (max 0 (1- count)))
                            (cl-loop for i below count
                                     unless (memq i flexible) sum (aref sizes i)))))
          (while flexible
            (let* ((total (cl-loop for i in flexible
                                   sum (ebox--grid-track-factor (nth i tracks))))
                   (unit (/ (float (max 0 remaining)) (max 1 total)))
                   (frozen (cl-remove-if-not
                            (lambda (i)
                              (> (aref sizes i)
                                 (* unit (ebox--grid-track-factor (nth i tracks)))))
                            flexible)))
              (if frozen
                  (dolist (i frozen)
                    (setq remaining (- remaining (aref sizes i))
                          flexible (delq i flexible)))
                (dolist (i flexible)
                  (aset sizes i (* unit (ebox--grid-track-factor (nth i tracks)))))
                (setq flexible nil)))))
      (let ((unit (cl-loop for i in flexible
                           maximize (/ (float (max (aref sizes i)
                                                   (ebox--grid-track-intrinsic
                                                    '(max-content) i items horizontal cbw)))
                                       (max 1 (ebox--grid-track-factor (nth i tracks)))))))
        (dolist (i flexible)
          (aset sizes i (* unit (ebox--grid-track-factor (nth i tracks)))))))))

(defun ebox--grid-track-limit (track index base items horizontal cbw)
  "Return growth limit of normalized TRACK at INDEX given BASE size."
  (pcase (car track)
    ((or 'fixed 'fr 'min-content 'max-content) base)
    ('auto
     (max base (ebox--grid-track-intrinsic '(max-content) index items horizontal cbw)))
    ('minmax
     (let ((hi (nth 2 track)))
       (pcase (car hi)
         ('fixed (max base (cdr hi)))
         ('fr base)
         ('min-content
          (max base (ebox--grid-track-intrinsic '(min-content) index items horizontal cbw)))
         ((or 'max-content 'auto)
          (max base (ebox--grid-track-intrinsic '(max-content) index items horizontal cbw)))
         (_ base))))
    (_ base)))

(defun ebox--grid-maximize (sizes limits avail gap)
  "Grow tracks in SIZES toward LIMITS using positive free space in AVAIL."
  (let* ((count (length sizes))
         (growable (cl-loop for i below count
                            when (> (aref limits i) (aref sizes i))
                            collect i)))
    (when growable
      (if (null avail)
          (dolist (i growable)
            (aset sizes i (aref limits i)))
        (let ((free (- avail (* gap (max 0 (1- count)))
                       (cl-loop for i below count sum (aref sizes i)))))
          (while (and growable (> free 0))
            (let* ((share (/ (float free) (length growable)))
                   (frozen nil)
                   (used 0.0))
              (dolist (i growable)
                (let ((room (- (aref limits i) (aref sizes i))))
                  (when (<= room share)
                    (aset sizes i (aref limits i))
                    (setq used (+ used room))
                    (push i frozen))))
              (if frozen
                  (progn
                    (setq free (- free used))
                    (dolist (i frozen)
                      (setq growable (delq i growable))))
                (dolist (i growable)
                  (aset sizes i (+ (aref sizes i) share)))
                (setq growable nil)))))))))

(defun ebox--grid-sizes (tracks items horizontal avail gap cbw)
  "Resolve TRACKS for ITEMS on the HORIZONTAL axis within AVAIL with GAP."
  (let* ((count (length tracks))
         (sizes (make-vector count 0))
         (limits (make-vector count 0))
         flexible)
    (dotimes (i count)
      (let* ((track (nth i tracks))
             (size (ebox--grid-track-intrinsic track i items horizontal cbw))
             (lo (ebox--grid-track-min track))
             (hi (ebox--grid-track-max track)))
        (when (and hi (not (eq (car track) 'fixed))) (setq size (min size hi)))
        (when lo (setq size (max size lo)))
        (aset sizes i size)
        (aset limits i (ebox--grid-track-limit track i size items horizontal cbw))
        (when (> (ebox--grid-track-factor track) 0) (push i flexible))))
    (ebox--grid-maximize sizes limits avail gap)
    (when flexible
      (ebox--grid-resolve-fr sizes tracks (nreverse flexible)
                             items horizontal avail gap cbw))
    (vconcat (ebox-size-quantize (append sizes nil)))))

(defun ebox--grid-layout-tracks (sizes gap avail align)
  "Return (SIZES OFFSETS BETWEEN) for track SIZES distributed in AVAIL by ALIGN."
  (let* ((count (length sizes))
         (natural (+ (apply #'+ (append sizes nil)) (* gap (max 0 (1- count)))))
         (leftover (if avail (- avail natural) 0)))
    (when (and (> leftover 0) (memq align '(stretch normal)) (> count 0))
      (setq sizes (vconcat (cl-mapcar #'+ sizes (ebox--spread leftover count)))
            leftover 0))
    (let* ((spacing (ebox--spacing (if (memq align '(stretch normal)) 'start align)
                                   leftover count gap))
           (offsets (make-vector (1+ count) 0))
           (pos (car spacing)))
      (dotimes (i count)
        (aset offsets i pos)
        (setq pos (+ pos (aref sizes i) (if (< i (1- count)) (cadr spacing) 0))))
      (aset offsets count pos)
      (list sizes offsets (cadr spacing)))))

(defun ebox--grid-extent (sizes _offsets start span gap)
  "Return the extent of SPAN tracks from START in SIZES with GAP."
  (+ (cl-loop for i from start below (min (length sizes) (+ start span))
              sum (aref sizes i))
     (* gap (max 0 (1- span)))))

;;;; Grid container layout and intrinsic widths

(defun ebox--layout-grid (node geo cbh)
  "Lay out grid NODE; return its content height."
  (let* ((cs (ebox-node-cs node))
         (cw (ebox-geo-cw geo))
         (column-gap (or (ebox--px (ebox--cv cs 'ebox/column-gap) cs cw) 0))
         (row-gap (or (ebox--lines (ebox--cv cs 'ebox/row-gap) cs cbh) 0))
         (kids (ebox--flow-kids node))
         (explicit-cols (length (ebox--grid-expand (ebox--cv cs 'ebox/grid-template-columns))))
         (explicit-rows (length (ebox--grid-expand (ebox--cv cs 'ebox/grid-template-rows))))
         (placed (ebox--grid-place kids explicit-cols explicit-rows
                                   (or (ebox--cv cs 'ebox/grid-auto-flow) 'row)))
         (items (car placed))
         (justify-items (or (ebox--cv cs 'ebox/justify-items) 'stretch))
         (align-items (or (ebox--cv cs 'ebox/align-items) 'stretch))
         (col-tracks (ebox--grid-tracks cs 'ebox/grid-template-columns
                                        'ebox/grid-auto-columns (nth 2 placed) cw t))
         (col-layout (ebox--grid-layout-tracks
                      (ebox--grid-sizes col-tracks items t cw column-gap cw)
                      column-gap cw
                      (or (ebox--cv cs 'ebox/justify-content) 'start)))
         (widths (car col-layout)) (xs (nth 1 col-layout)) (cgap (nth 2 col-layout)))
    (dolist (item items)
      (let* ((kid (ebox-gridi-node item))
             (width (ebox--grid-extent widths xs (ebox-gridi-col item)
                                       (ebox-gridi-cspan item) cgap))
             (justify (let ((self (ebox--cv (ebox-node-cs kid) 'ebox/justify-self)))
                        (if (memq self '(nil auto)) justify-items self))))
        (setf (ebox-gridi-width item) width
              (ebox-gridi-mode item) (if (memq justify '(stretch normal)) 'stretch 'shrink)
              (ebox-gridi-nat item)
              (ebox--natural-h kid width (ebox-gridi-mode item)
                               (unless (ebox--stretch-height-p kid) cbh)))
        (setf (ebox-node-x kid)
              (+ (aref xs (ebox-gridi-col item))
                 (ebox--align-offset justify (- width (ebox-node-w kid)))))))
    (let* ((row-tracks (ebox--grid-tracks cs 'ebox/grid-template-rows
                                          'ebox/grid-auto-rows (nth 1 placed) cbh nil))
           (row-layout (ebox--grid-layout-tracks
                        (ebox--grid-sizes row-tracks items nil cbh row-gap cw)
                        row-gap cbh
                        (or (ebox--cv cs 'ebox/align-content) 'start)))
           (heights (car row-layout)) (ys (nth 1 row-layout)) (rgap (nth 2 row-layout)))
      (dolist (item items)
        (let* ((kid (ebox-gridi-node item))
               (height (ebox--grid-extent heights ys (ebox-gridi-row item)
                                          (ebox-gridi-rspan item) rgap))
               (align (ebox--item-align kid align-items)))
          (ebox--place-h kid (ebox-gridi-width item) (ebox-gridi-mode item)
                         (unless (ebox--stretch-height-p kid) cbh)
                         (ebox-gridi-nat item)
                         (and (or (ebox--stretch-height-p kid)
                                  (and (memq align '(stretch normal))
                                       (ebox--auto-height-p kid)))
                              height))
          (setf (ebox-node-y kid)
                (+ (aref ys (ebox-gridi-row item))
                   (ebox--align-offset align (- height (ebox-node-h kid)))))))
      (ebox--set-items geo (vconcat (sort (copy-sequence kids)
                                          (lambda (a b) (< (ebox-node-y a) (ebox-node-y b))))))
      (setf (ebox-geo-stack geo) nil
            (ebox-geo-kind geo) 'pos)
      (let ((count (length heights)))
        (if (zerop count) 0
          (+ (aref ys (1- count)) (aref heights (1- count))))))))

(defun ebox--grid-intrinsic (node)
  "Return (MIN . MAX) content widths of grid NODE."
  (let* ((cs (ebox-node-cs node))
         (gap (or (ebox--px (ebox--cv cs 'ebox/column-gap) cs nil) 0))
         (kids (ebox--flow-kids node))
         (placed (ebox--grid-place
                  kids (length (ebox--grid-expand (ebox--cv cs 'ebox/grid-template-columns)))
                  (length (ebox--grid-expand (ebox--cv cs 'ebox/grid-template-rows)))
                  (or (ebox--cv cs 'ebox/grid-auto-flow) 'row)))
         (tracks (ebox--grid-tracks cs 'ebox/grid-template-columns
                                    'ebox/grid-auto-columns (nth 2 placed) nil t))
         (count (length tracks))
         (gaps (* gap (max 0 (1- count))))
         (minw 0) (maxw 0))
    (dotimes (i count)
      (let ((track (nth i tracks)) (lo 0) (hi 0))
        (pcase (car track)
          ('fixed (setq lo (cdr track) hi (cdr track)))
          (_ (dolist (item (car placed))
               (when (and (= (ebox-gridi-col item) i) (= (ebox-gridi-cspan item) 1))
                 (let ((outer (ebox--outer-intrinsic (ebox-gridi-node item) nil)))
                   (setq lo (max lo (car outer)) hi (max hi (cdr outer))))))))
        (setq minw (+ minw lo) maxw (+ maxw hi))))
    (cons (+ minw gaps) (+ maxw gaps))))

(setq ebox--layout-grid-fn #'ebox--layout-grid
      ebox--grid-intrinsic-fn #'ebox--grid-intrinsic)

(provide 'ebox-grid)

;;; ebox-grid.el ends here
