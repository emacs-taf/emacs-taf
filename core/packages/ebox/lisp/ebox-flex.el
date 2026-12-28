;;; ebox-flex.el --- Flex container layout and shared distribution helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Flex containers position their children inside their own content box, with
;; main-axis grow/shrink resolution and min/max freezing.  Also provides
;; shared flow-child ordering, distribution, and alignment helpers reused by
;; `ebox-grid'.  Registers its hooks on `ebox-layout' acyclically.

;;; Code:

(require 'cl-lib)
(require 'ebox-size)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-layout)

;;;; Shared container helpers

(defun ebox--flow-kids (node)
  "Return NODE's in-flow children sorted by their `order'."
  (let (kids ordered)
    (ebox--do-kids (child node)
      (unless (ebox--abs-p child)
        (push child kids)
        (unless (memq (ebox--cv (ebox-node-cs child) 'ebox/order) '(nil 0))
          (setq ordered t))))
    (setq kids (nreverse kids))
    (if ordered
        (cl-stable-sort
         kids #'<
         :key (lambda (kid)
                (or (ebox--cv (ebox-node-cs kid) 'ebox/order) 0)))
      kids)))

(defun ebox--spacing (mode leftover count gap)
  "Return (LEADING BETWEEN) for content distribution MODE."
  (setq leftover (max 0 leftover))
  (pcase mode
    ((or 'flex-end 'end 'right 'bottom) (list leftover gap))
    ('center (list (/ leftover 2) gap))
    ('space-between
     (if (> count 1) (list 0 (+ gap (/ leftover (1- count)))) (list 0 gap)))
    ('space-around
     (let ((unit (if (> count 0) (/ leftover count) 0)))
       (list (/ unit 2) (+ gap unit))))
    ('space-evenly
     (let ((unit (if (> count 0) (/ leftover (1+ count)) 0)))
       (list unit (+ gap unit))))
    (_ (list 0 gap))))

(defun ebox--spread (amount count)
  "Return COUNT whole shares summing to AMOUNT, earlier shares larger."
  (let ((base (if (> count 0) (/ amount count) 0))
        (rest (if (> count 0) (% amount count) 0)))
    (cl-loop for i below count collect (+ base (if (< i rest) 1 0)))))

(defun ebox--align-offset (align extra)
  "Return the cross offset of ALIGN in EXTRA free space."
  (pcase align
    ((or 'flex-end 'end 'self-end 'right 'bottom) (max 0 extra))
    ('center (max 0 (/ extra 2)))
    (_ 0)))

(defun ebox--item-align (child container-align)
  "Return CHILD's cross alignment under CONTAINER-ALIGN."
  (let ((self (ebox--cv (ebox-node-cs child) 'ebox/align-self)))
    (if (memq self '(nil auto)) (or container-align 'stretch) self)))

(defun ebox--auto-height-p (child)
  "Return non-nil when CHILD's height is automatic."
  (and (not (eq (ebox-node-tag child) 'text))
       (memq (ebox-cs-height (ebox-node-cs child)) '(nil auto))))

(defun ebox--stretch-height-p (child)
  "Return non-nil when CHILD's height stretches to its containing block."
  (eq (ebox-cs-height (ebox-node-cs child)) 'stretch))

(defun ebox--bb-width (cs value cbw extras)
  "Return border-box pixels for width VALUE of CS against CBW, or nil."
  (let ((px (ebox--px value cs cbw)))
    (and px (if (eq (ebox-cs-box-sizing cs) 'content-box) (+ px extras)
              (max px extras)))))

(defun ebox--bb-height (cs value cbh extras)
  "Return border-box lines for height VALUE of CS against CBH, or nil."
  (let ((lines (ebox--lines value cs cbh)))
    (and lines (if (eq (ebox-cs-box-sizing cs) 'content-box) (+ lines extras)
                 (max lines extras)))))

;;;; Flexible length resolution

(ebox--defstruct (ebox-flexi (:constructor ebox-flexi--make) (:copier nil))
  "One flex item during main-size resolution."
  node (base 0) (hyp 0) (lo 0) hi (grow 0) (shrink 1) (target 0) frozen (nat 0) mode)

(defun ebox--flex-clamp (item size)
  "Clamp SIZE between ITEM's minimum and maximum main sizes."
  (max (ebox-flexi-lo item)
       (if (ebox-flexi-hi item) (min size (ebox-flexi-hi item)) size)))

(defun ebox--flex-item-weight (item grow)
  "Return ITEM's flex distribution weight under GROW."
  (if grow
      (ebox-flexi-grow item)
    (* (ebox-flexi-shrink item) (ebox-flexi-base item))))

(defun ebox--flex-init-freeze (line space grow)
  "Initialize LINE targets and initial freeze state for SPACE and GROW.
Return `(INITIAL-FREE . HAS-UNFROZEN)'."
  (let ((initial space) (unfrozen nil))
    (dolist (item line (cons initial unfrozen))
      (let ((factor (if grow (ebox-flexi-grow item) (ebox-flexi-shrink item)))
            (base (ebox-flexi-base item))
            (hyp (ebox-flexi-hyp item)))
        (setf (ebox-flexi-target item) hyp)
        (if (or (<= factor 0)
                (if grow (> base hyp) (< base hyp)))
            (progn (setf (ebox-flexi-frozen item) t)
                   (setq initial (- initial hyp)))
          (setf (ebox-flexi-frozen item) nil)
          (setq initial (- initial base) unfrozen t))))))

(defun ebox--flex-integer-shares (active free total grow)
  "Distribute whole FREE units proportionally across ACTIVE items of weight TOTAL."
  (let* ((amount (abs (truncate free)))
         (sign (if (< free 0) -1 1))
         (cells (mapcar (lambda (item)
                          (let ((weight (ebox--flex-item-weight item grow)))
                            (cons weight
                                  (if (> weight 0)
                                      (floor (* amount (float weight)) total)
                                    0))))
                        active))
         (left (- amount (apply #'+ (mapcar #'cdr cells)))))
    (dolist (cell cells)
      (when (and (> left 0) (> (car cell) 0))
        (setcdr cell (1+ (cdr cell)))
        (setq left (1- left))))
    (mapcar (lambda (cell) (* sign (cdr cell))) cells)))

(defun ebox--flex-apply-shares (active free total grow shares)
  "Apply distributed FREE space to ACTIVE items and freeze violating ones."
  (let ((violation 0) mins maxs)
    (dolist (item active)
      (let* ((weight (ebox--flex-item-weight item grow))
             (raw (+ (ebox-flexi-base item)
                     (if shares (pop shares) (* free (/ (float weight) total)))))
             (clamped (ebox--flex-clamp item raw)))
        (setf (ebox-flexi-target item) clamped)
        (cond ((> clamped raw) (push item mins))
              ((< clamped raw) (push item maxs)))
        (setq violation (+ violation (- clamped raw)))))
    (dolist (item (cond ((< (abs violation) 1e-9) active)
                        ((> violation 0) mins)
                        (t maxs)))
      (setf (ebox-flexi-frozen item) t))))

(defun ebox--flex-resolve-step (line space initial grow)
  "Run one flex freeze iteration on LINE; return non-nil if any item stays free."
  (let ((free space) (factors 0) (total 0) active shares)
    (dolist (item line)
      (if (ebox-flexi-frozen item)
          (setq free (- free (ebox-flexi-target item)))
        (setq free (- free (ebox-flexi-base item))
              factors (+ factors (if grow (ebox-flexi-grow item)
                                   (ebox-flexi-shrink item)))
              total (+ total (ebox--flex-item-weight item grow)))
        (push item active)))
    (setq active (nreverse active))
    (when (and (> factors 0) (< factors 1)
               (< (abs (* initial factors)) (abs free)))
      (setq free (* initial factors)))
    (when (and (> total 0) (/= free 0) (= free (floor free)))
      (setq shares (ebox--flex-integer-shares active free total grow)))
    (if (or (<= total 0) (and grow (< free 0)) (and (not grow) (> free 0)))
        (dolist (item active)
          (setf (ebox-flexi-target item) (ebox--flex-clamp item (ebox-flexi-base item))
                (ebox-flexi-frozen item) t))
      (ebox--flex-apply-shares active free total grow shares))
    (cl-some (lambda (item) (not (ebox-flexi-frozen item))) line)))

(defun ebox--flex-quantize (line)
  "Quantize LINE targets at cumulative display boundaries."
  (let ((position 0.0) (previous 0))
    (dolist (item line)
      (let ((target (max 0 (ebox-flexi-target item))))
        (if (and (fixnump target) (= position previous))
            (setq previous (+ previous target) position previous)
          (setq position (+ position target))
          (let ((boundary (floor (+ position 1e-9))))
            (setf (ebox-flexi-target item) (- boundary previous))
            (setq previous boundary))
          (setq target nil))
        (when target (setf (ebox-flexi-target item) target))))))

(defun ebox--flex-resolve (line avail gap)
  "Resolve target main sizes of LINE items in AVAIL with GAP."
  (let* ((count (length line))
         (space (- avail (* gap (max 0 (1- count)))))
         (hyps (cl-loop for item in line sum (ebox-flexi-hyp item)))
         (grow (< hyps space))
         (init (ebox--flex-init-freeze line space grow))
         (initial (car init))
         (unfrozen (cdr init))
         (limit (max 64 (1+ count)))
         (guard 0))
    (while (and unfrozen (< (setq guard (1+ guard)) limit))
      (setq unfrozen (ebox--flex-resolve-step line space initial grow)))
    (ebox--flex-quantize line)
    line))

(defun ebox--flex-break (items limit gap wrap)
  "Break flex ITEMS into lines within LIMIT using GAP when WRAP."
  (if (or (memq wrap '(nil nowrap)) (null limit))
      (list items)
    (let (lines current (size 0))
      (dolist (item items)
        (let ((next (+ size (if current gap 0) (ebox-flexi-hyp item))))
          (if (and current (> next limit))
              (progn (push (nreverse current) lines)
                     (setq current (list item) size (ebox-flexi-hyp item)))
            (push item current)
            (setq size next))))
      (when current (push (nreverse current) lines))
      (nreverse lines))))

;;;; Flex containers

(defun ebox--flex-row-item (child cw)
  "Return CHILD's flex item for a horizontal main axis of CW pixels.
CHILD's intrinsic widths are read, and recorded for change detection, only
when its basis or automatic minimum depends on them."
  (let* ((cs (ebox-node-cs child))
         (text (eq (ebox-node-tag child) 'text))
         (margins (ebox--node-h-margins child cw))
         (extras (ebox--node-h-extras child cw))
         (basis (ebox--cv cs 'ebox/flex-basis))
         (sized (and (not text) (not (memq basis '(nil auto content)))
                     (ebox--bb-width cs basis cw extras)))
         (explicit (and (not text) (ebox--bb-width cs (ebox-cs-min-width cs) cw extras)))
         (outer (if (or text (not sized)
                        (and (not explicit) (eq (ebox-cs-overflow cs) 'visible)))
                    (ebox--outer-intrinsic child cw t)
                  (setf (ebox-node-seen child) nil)))
         (base (cond
                (text (cdr outer))
                ((eq basis 'content) (+ (cdr (ebox--intrinsic child)) extras margins))
                (sized (+ sized margins))
                (t (cdr outer))))
         (hi (and (not text) (ebox--bb-width cs (ebox-cs-max-width cs) cw extras)))
         (lo (cond
              (text (cdr outer))
              (explicit (+ explicit margins))
              ((eq (ebox-cs-overflow cs) 'visible)
               (let ((fixed (ebox--bb-width cs (ebox-cs-width cs) cw extras)))
                 (min (car outer)
                      (if fixed (+ fixed margins) most-positive-fixnum)
                      (if hi (+ hi margins) most-positive-fixnum))))
              (t (+ extras margins))))
         (item (ebox-flexi--make :node child :base (max 0 base) :lo lo
                                 :hi (and hi (+ hi margins))
                                 :grow (if text 0 (or (ebox--cv cs 'ebox/flex-grow) 0))
                                 :shrink (if text 0 (or (ebox--cv cs 'ebox/flex-shrink) 1)))))
    (setf (ebox-flexi-hyp item) (ebox--flex-clamp item (ebox-flexi-base item)))
    item))

(defun ebox--flex-column-item (child cw cbh align &optional wrapping)
  "Return CHILD's flex item for a vertical main axis.
CHILD is laid out at its cross size within CW; CBH is the container's
definite content height; ALIGN is the container's cross alignment.  When
WRAPPING is non-nil, measure CHILD at its intrinsic cross width rather than
stretching it to CW so wrapped columns fit side by side."
  (let* ((cs (ebox-node-cs child))
         (text (eq (ebox-node-tag child) 'text))
         (stretch (and (not wrapping)
                       (memq (ebox--item-align child align) '(stretch normal))))
         (mode (if stretch 'stretch 'shrink))
         (natural (ebox--natural-h child cw mode cbh))
         (geo (ebox-node-layout child))
         (margins (+ (ebox-geo-mt geo) (ebox-geo-mb geo)))
         (extras (+ (ebox-geo-pt geo) (ebox-geo-pb geo)))
         (basis (ebox--cv cs 'ebox/flex-basis))
         (base (cond
                (text natural)
                ((memq basis '(nil auto content)) natural)
                (t (let ((bb (ebox--bb-height cs basis cbh extras)))
                     (if bb (+ bb margins) natural)))))
         (explicit (and (not text) (ebox--bb-height cs (ebox-cs-min-height cs) cbh extras)))
         (hi (and (not text) (ebox--bb-height cs (ebox-cs-max-height cs) cbh extras)))
         (lo (cond
              (text natural)
              (explicit (+ explicit margins))
              ((eq (ebox-cs-overflow cs) 'visible) natural)
              (t (+ extras margins))))
         (item (ebox-flexi--make :node child :base (max 0 base) :lo lo
                                 :hi (and hi (+ hi margins))
                                 :grow (if text 0 (or (ebox--cv cs 'ebox/flex-grow) 0))
                                 :shrink (if text 0 (or (ebox--cv cs 'ebox/flex-shrink) 1))
                                 :nat natural :mode mode)))
    (setf (ebox-flexi-hyp item) (ebox--flex-clamp item (ebox-flexi-base item)))
    item))

(defun ebox--flex-natural (node geo)
  "Return flex NODE's natural content height from its children's recorded sizes.
GEO is NODE's stretched layout.  Return nil for a wrapping container, whose
line breaks follow its stretched size."
  (let ((cs (ebox-node-cs node)))
    (when (memq (ebox--cv cs 'ebox/flex-wrap) '(nil nowrap))
      (let ((kids (ebox--flow-kids node)))
        (if (memq (or (ebox--cv cs 'ebox/flex-direction) 'row) '(row row-reverse))
            (let ((cross 0))
              (dolist (kid kids cross)
                (setq cross (max cross (ebox--recorded-natural kid)))))
          (let ((cw (ebox-geo-cw geo))
                (align (or (ebox--cv cs 'ebox/align-items) 'stretch))
                (sum (* (or (ebox--lines (ebox--cv cs 'ebox/row-gap) cs nil) 0)
                        (max 0 (1- (length kids))))))
            (dolist (kid kids sum)
              (setq sum (+ sum (ebox-flexi-hyp
                                (ebox--flex-column-item kid cw nil align)))))))))))

(defun ebox--layout-flex (node geo cbh)
  "Lay out flex NODE; return its content height."
  (let* ((cs (ebox-node-cs node))
         (direction (or (ebox--cv cs 'ebox/flex-direction) 'row))
         (horizontal (memq direction '(row row-reverse)))
         (reverse (memq direction '(row-reverse column-reverse)))
         (wrap (or (ebox--cv cs 'ebox/flex-wrap) 'nowrap))
         (justify (ebox--cv cs 'ebox/justify-content))
         (align (or (ebox--cv cs 'ebox/align-items) 'stretch))
         (align-content (or (ebox--cv cs 'ebox/align-content) 'stretch))
         (cw (ebox-geo-cw geo))
         (column-gap (or (ebox--px (ebox--cv cs 'ebox/column-gap) cs cw) 0))
         (row-gap (or (ebox--lines (ebox--cv cs 'ebox/row-gap) cs cbh) 0))
         (kids (ebox--flow-kids node))
         (height
          (if horizontal
              (ebox--layout-flex-row node kids cw cbh column-gap row-gap
                                     wrap justify align align-content)
            (ebox--layout-flex-column node kids cw cbh row-gap column-gap
                                      wrap justify align align-content))))
    (when reverse
      (dolist (kid kids)
        (if horizontal
            (setf (ebox-node-x kid) (- cw (ebox-node-x kid) (ebox-node-w kid)))
          (setf (ebox-node-y kid) (- height (ebox-node-y kid) (ebox-node-h kid))))))
    (when (eq wrap 'wrap-reverse)
      (dolist (kid kids)
        (if horizontal
            (setf (ebox-node-y kid) (- height (ebox-node-y kid) (ebox-node-h kid)))
          (setf (ebox-node-x kid) (- cw (ebox-node-x kid) (ebox-node-w kid))))))
    ;; `ebox--flow-kids' returns a fresh list, so sorting may reuse it.
    (ebox--set-items geo (vconcat (sort kids (lambda (a b) (< (ebox-node-y a) (ebox-node-y b))))))
    (setf (ebox-geo-stack geo) nil
          (ebox-geo-kind geo) 'pos)
    height))

(defun ebox--cross-lines (crosses container gap align-content single)
  "Return (CROSSES LEADING BETWEEN) placing flex line CROSSES in CONTAINER."
  (let* ((count (length crosses))
         (natural (+ (apply #'+ crosses) (* gap (max 0 (1- count)))))
         (leftover (if container (- container natural) 0)))
    (cond
     ((and container single (= count 1)) (list (list container) 0 gap))
     ((and container (> leftover 0) (memq align-content '(stretch normal)))
      (list (cl-mapcar #'+ crosses (ebox--spread leftover count)) 0 gap))
     (t (let ((spacing (ebox--spacing align-content leftover count gap)))
          (list crosses (car spacing) (cadr spacing)))))))

(defun ebox--layout-flex-row (_node kids cw cbh gap cross-gap wrap justify align
                                    align-content)
  "Lay out KIDS of a horizontal flex container; return content height.
CW is the main size, CBH the definite content height, GAP the main gap and
CROSS-GAP the gap between lines."
  (let ((items nil) (single (memq wrap '(nil nowrap))) (crosses nil))
    (dolist (kid kids) (push (ebox--flex-row-item kid cw) items))
    (let ((lines (ebox--flex-break (nreverse items) cw gap wrap)))
      (dolist (line lines)
        (ebox--flex-resolve line cw gap)
        (let ((cross 0))
          (dolist (item line)
            (let ((nat (ebox--natural-h (ebox-flexi-node item) (ebox-flexi-target item)
                                        'exact cbh)))
              (setf (ebox-flexi-nat item) nat)
              (setq cross (max cross nat))))
          (push cross crosses)))
      (let* ((placed (ebox--cross-lines (nreverse crosses) cbh cross-gap align-content
                                        single))
             (sizes (car placed))
             (between (nth 2 placed))
             (y (nth 1 placed)))
        (dolist (line lines)
          (let ((cross (car sizes)) (used (* gap (max 0 (1- (length line))))))
            (setq sizes (cdr sizes))
            (dolist (item line) (setq used (+ used (ebox-flexi-target item))))
            (let* ((spacing (ebox--spacing justify (- cw used) (length line) gap))
                   (x (car spacing))
                   (step (cadr spacing)))
              (dolist (item line)
                (let* ((kid (ebox-flexi-node item))
                       (self (ebox--item-align kid align)))
                  (ebox--place-h kid (ebox-flexi-target item) 'exact cbh (ebox-flexi-nat item)
                                 (and (memq self '(stretch normal)) (ebox--auto-height-p kid)
                                      cross))
                  (setf (ebox-node-x kid) x
                        (ebox-node-y kid)
                        (+ y (ebox--align-offset self (- cross (ebox-node-h kid)))))
                  (setq x (+ x (ebox-flexi-target item) step)))))
            (setq y (+ y cross between))))
        (max 0 (- y between))))))

(defun ebox--layout-flex-column (_node kids cw cbh gap cross-gap wrap justify align
                                       align-content)
  "Lay out KIDS of a vertical flex container; return content height.
CW is the cross size, CBH the definite main size or nil, GAP the main gap
and CROSS-GAP the gap between lines."
  (let* ((wrapping (not (memq wrap '(nil nowrap))))
         (items (let (acc)
                  (dolist (kid kids (nreverse acc))
                    (push (ebox--flex-column-item kid cw cbh align wrapping) acc))))
         (lines (ebox--flex-break items cbh gap wrap))
         (single (or (not wrapping) (null (cdr lines))))
         crosses (main 0))
    (dolist (line lines)
      (if cbh
          (ebox--flex-resolve line cbh gap)
        (dolist (item line) (setf (ebox-flexi-target item) (ebox-flexi-hyp item))))
      (let ((cross 0))
        (dolist (item line)
          (let ((kid (ebox-flexi-node item)))
            (ebox--place-h kid cw (ebox-flexi-mode item) cbh (ebox-flexi-nat item)
                           (ebox-flexi-target item))
            (setq cross (max cross (ebox-node-w kid)))))
        (setq main (max main (+ (apply #'+ (mapcar #'ebox-flexi-target line))
                                (* gap (max 0 (1- (length line)))))))
        (push cross crosses)))
    (let ((height (or cbh main)))
      (pcase-let* ((`(,sizes ,leading ,between)
                    (ebox--cross-lines (nreverse crosses) cw
                                       cross-gap align-content single))
                   (x leading))
        (cl-mapc
         (lambda (line cross)
           (let* ((used (+ (apply #'+ (mapcar #'ebox-flexi-target line))
                           (* gap (max 0 (1- (length line))))))
                  (spacing (ebox--spacing justify (- height used) (length line) gap))
                  (y (car spacing)))
             (dolist (item line)
               (let* ((kid (ebox-flexi-node item))
                      (self (ebox--item-align kid align)))
                 (when (and (memq self '(stretch normal))
                            (not (eq (ebox-node-tag kid) 'text))
                            (/= (ebox-node-w kid) cross)
                            (or wrapping (not single)))
                   (ebox--layout kid cross 'stretch cbh (ebox-geo-bh (ebox-node-layout kid))))
                 (setf (ebox-node-x kid)
                       (+ x (ebox--align-offset self (- cross (ebox-node-w kid))))
                       (ebox-node-y kid) y)
                 (setq y (+ y (ebox-flexi-target item) (cadr spacing)))))
             (setq x (+ x cross between))))
         lines sizes))
      (max height main))))

(setq ebox--layout-flex-fn #'ebox--layout-flex
      ebox--flex-natural-fn #'ebox--flex-natural)

(provide 'ebox-flex)

;;; ebox-flex.el ends here
