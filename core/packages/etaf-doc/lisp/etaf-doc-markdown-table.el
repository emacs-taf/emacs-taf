;;; etaf-doc-markdown-table.el --- GFM table & HTML block rendering for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; GFM pipe-table rendering (proportional tracks, compact narrow layout, and
;; stacked responsive cards) plus raw HTML block rendering for `etaf-doc'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc-span)
(require 'etaf-doc-markdown-inline-view)

(defconst etaf-doc-markdown--table-cell-padding 2
  "Cells of a column, in character widths on each side.")

(defconst etaf-doc-markdown--table-image-min-width 12
  "Minimum content width in character cells reserved for an image column.")

(defconst etaf-doc-markdown--table-image-weight 18
  "Minimum proportional weight for a table column containing images.")

(defun etaf-doc-markdown--table-floors (rows columns)
  "Return the min-width floors of COLUMNS for table ROWS."
  (let ((widths (make-list columns 0)))
    (dolist (row rows)
      (cl-loop for inlines in row
               for column from 0
               do (let ((cell-floor (apply #'max 0
                                           (etaf-doc-markdown--inline-segments inlines))))
                    (when (etaf-doc-markdown--cell-has-image-p inlines)
                      (setq cell-floor (max cell-floor
                                            etaf-doc-markdown--table-image-min-width)))
                    (setf (nth column widths)
                          (max (nth column widths) cell-floor)))))
    (mapcar (lambda (width)
              (+ (* 2 etaf-doc-markdown--table-cell-padding)
                 1
                 (min etaf-doc-markdown--cell-max-floor (or width 0))))
            widths)))

(defun etaf-doc-markdown--table-resolved-widths (floors frs total-inner)
  "Return resolved per-column track widths for FLOORS and FRS within TOTAL-INNER."
  (let* ((count (length floors))
         (sizes (vconcat floors))
         (flexible (number-sequence 0 (1- count)))
         (remaining (max (apply #'+ floors) (or total-inner 0))))
    (while flexible
      (let* ((total-fr (cl-loop for i in flexible sum (max 1 (nth i frs))))
             (unit (/ (float (max 0 remaining)) (max 1 total-fr)))
             (frozen (cl-remove-if-not
                      (lambda (i) (> (aref sizes i) (* unit (max 1 (nth i frs)))))
                      flexible)))
        (if frozen
            (dolist (i frozen)
              (setq remaining (- remaining (aref sizes i))
                    flexible (delq i flexible)))
          (dolist (i flexible)
            (aset sizes i (floor (* unit (max 1 (nth i frs))))))
          (setq flexible nil))))
    (append sizes nil)))

(defun etaf-doc-markdown--table-cell-env (env inner-width align)
  "Return a copy of ENV scoped to a table cell of INNER-WIDTH columns and ALIGN."
  (let ((width (max 4 inner-width))
        (copy (copy-sequence env)))
    (setq copy (plist-put copy :table-cell t))
    (setq copy (plist-put copy :width width))
    (setq copy (plist-put copy :table-cell-width width))
    (setq copy (plist-put copy :table-cell-align (or align 'left)))
    copy))

(defun etaf-doc-markdown--table-tracks (floors weights)
  "Return the grid tracks of a table from FLOORS and content WEIGHTS."
  (cl-loop for floor in floors
           for weight in weights
           collect (list 'minmax (list 'ch floor)
                         (list 'fr (max 4 (min 32 weight))))))

(defun etaf-doc-markdown--header-fill (env)
  "Return the header tint for a table in ENV, deepened to stay visible."
  (let* ((page (or (plist-get env :background)
                   (etaf-doc-markdown--env-color env :panel)))
         (ink (etaf-doc-markdown--env-color env :ink))
         (tint (etaf-doc-markdown--env-color env :table-header)))
    (if (< (etaf-ui-color-contrast tint page) 1.12)
        (etaf-ui-color-mix page ink 0.08)
      tint)))

(defun etaf-doc-markdown--table-distribute (extra weights)
  "Distribute integer EXTRA proportionally across positive WEIGHTS."
  (let ((wsum (apply #'+ weights))
        (columns (length weights)))
    (if (<= wsum 0)
        (make-list columns 0)
      (let* ((raw (mapcar (lambda (w) (* (float extra) (/ (float w) wsum))) weights))
             (floors (mapcar #'floor raw))
             (rem (- extra (apply #'+ floors)))
             (order (sort (number-sequence 0 (1- columns))
                          (lambda (a b)
                            (> (- (nth a raw) (nth a floors))
                               (- (nth b raw) (nth b floors)))))))
        (dotimes (k (max 0 rem))
          (let ((idx (nth (mod k columns) order)))
            (setf (nth idx floors) (1+ (nth idx floors)))))
        floors))))

(defun etaf-doc-markdown--table-compact-widths (weights avail)
  "Return per-column widths summing to `(- AVAIL 2)' for compact grid layout."
  (let* ((columns (length weights))
         (inner-budget (- avail 2))
         (chrome 3)
         (min-cols (mapcar (lambda (w) (+ chrome (min (max 2 (or w 2)) 6))) weights))
         (min-sum (apply #'+ min-cols)))
    (when (and (> columns 0) (<= min-sum inner-budget))
      (let* ((want-cols (mapcar (lambda (w)
                                  (+ chrome (min etaf-doc-markdown--cell-max-floor
                                                 (max 4 (or w 4)))))
                                weights))
             (extra (- inner-budget min-sum))
             (demands (cl-mapcar (lambda (want lo) (max 0 (- want lo)))
                                 want-cols min-cols))
             (alloc (etaf-doc-markdown--table-distribute extra demands))
             (result (cl-mapcar #'+ min-cols alloc))
             (leftover (- inner-budget (apply #'+ result))))
        (when (> leftover 0)
          (let ((pos-weights (mapcar (lambda (w) (max 1 (or w 1))) weights)))
            (setq result (cl-mapcar #'+ result
                                    (etaf-doc-markdown--table-distribute
                                     leftover pos-weights)))))
        result))))

(defun etaf-doc-markdown--table-card-pair (h v idx pair-count two-col
                                             label-w val-w card-w env muted soft-line)
  "Return one key/value field View inside a responsive table record card."
  (if two-col
      (etaf-node
       'grid
       (list :width 'stretch
             :grid-template-columns
             (list (list 'ch label-w)
                   (list 'minmax (list 'ch val-w) '(fr 1)))
             :border-bottom (and (< idx (1- pair-count)) soft-line))
       (list
        (etaf-node 'box
                   (list :width 'stretch :padding '((lh 0) (ch 1))
                         :wrap-mode 'word :border-right soft-line)
                   (etaf-doc-markdown--runs-view h env (list :bold t :color muted)))
        (etaf-node 'box
                   (list :width 'stretch :padding '((lh 0) (ch 1)) :wrap-mode 'word)
                   (etaf-doc-markdown--runs-view
                    v
                    (etaf-doc-markdown--table-cell-env env (max 8 (- val-w 2)) 'left)
                    nil))))
    (etaf-node
     'column
     (list :width 'stretch :padding '((lh 0) (ch 1)) :item-gap '(lh 0)
           :border-bottom (and (< idx (1- pair-count)) soft-line))
     (list
      (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                 (etaf-doc-markdown--runs-view h env (list :bold t :color muted)))
      (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                 (etaf-doc-markdown--runs-view
                  v
                  (etaf-doc-markdown--table-cell-env env (max 8 (- card-w 4)) 'left)
                  nil))))))

(defun etaf-doc-markdown--table-cards-node (rows env line header-fill avail)
  "Render table ROWS as responsive stacked record cards inside AVAIL cells."
  (let* ((header (car rows))
         (body (cdr rows))
         (muted (etaf-doc-markdown--env-color env :muted))
         (card-w (max 20 avail))
         (two-col (>= card-w 34))
         (label-w (max 8 (min 18 (/ card-w 3))))
         (val-w (max 8 (- card-w label-w 4)))
         (soft-line (list '(px 1) 'solid
                          (etaf-ui-color-mix
                           (or (plist-get env :background)
                               (etaf-doc-markdown--env-color env :panel))
                           (etaf-doc-markdown--env-color env :ink) 0.12))))
    (if (null body)
        (etaf-node
         'column
         (list :width 'stretch :max-width (list 'ch card-w)
               :border line :background-color header-fill :item-gap '(lh 0))
         (cl-loop for cell in header
                  for idx from 0
                  collect (etaf-node 'box
                                     (list :width 'stretch
                                           :padding '((lh 0) (ch 1))
                                           :wrap-mode 'word
                                           :border-bottom (and (< idx (1- (length header)))
                                                               soft-line))
                                     (etaf-doc-markdown--runs-view
                                      cell
                                      (etaf-doc-markdown--table-cell-env
                                       env (max 8 (- card-w 4)) 'left)
                                      (list :bold t)))))
      (etaf-node
       'column
       (list :width 'stretch :max-width (list 'ch card-w) :item-gap '(lh 1))
       (mapcar
        (lambda (row)
          (let* ((lead-hdr (car header))
                 (lead-val (car row))
                 (rest-hdr (cdr header))
                 (rest-val (cdr row))
                 (pair-count (length rest-val)))
            (etaf-node
             'column
             (list :width 'stretch :border line :item-gap '(lh 0))
             (cons
              (etaf-node
               'box
               (list :width 'stretch :padding '((lh 0) (ch 1))
                     :wrap-mode 'word :background-color header-fill
                     :border-bottom (and (> pair-count 0) line))
               (append
                (when (and lead-hdr (> (etaf-doc-markdown--inline-width lead-hdr) 0))
                  (append (etaf-doc-markdown--runs-view lead-hdr env (list :color muted))
                          (list (etaf-node 'text (list :color muted) (list " · ")))))
                (etaf-doc-markdown--runs-view
                 lead-val
                 (etaf-doc-markdown--table-cell-env env (max 8 (- card-w 4)) 'left)
                 (list :bold t))))
              (cl-loop for h in rest-hdr
                       for v in rest-val
                       for idx from 0
                       collect (etaf-doc-markdown--table-card-pair
                                h v idx pair-count two-col
                                label-w val-w card-w env muted soft-line))))))
        body)))))

(defun etaf-doc-markdown--table-grid-cells (rows aligns cell-envs active-floors
                                                cell-pad line header-fill)
  "Build flat grid cell Views for table ROWS."
  (let ((columns (length aligns))
        (last-row (1- (length rows)))
        (cells nil))
    (cl-loop for row in rows
             for row-index from 0
             do (cl-loop for inlines in row
                         for align in aligns
                         for column-index from 0
                         do (push
                             (etaf-node
                              'box
                              (list :padding `((lh 0) (ch ,cell-pad))
                                    :min-width (list 'ch (nth column-index active-floors))
                                    :width 'stretch
                                    :overflow 'hidden
                                    :wrap-mode 'word
                                    :text-align (or align 'left)
                                    :border-bottom (and (< row-index last-row) line)
                                    :border-right (and (/= column-index (1- columns)) line)
                                    :background-color (and (zerop row-index) header-fill))
                              (etaf-doc-markdown--runs-view
                               inlines
                               (nth column-index cell-envs)
                               (when (zerop row-index) (list :bold t))))
                             cells)))
    (nreverse cells)))

(defun etaf-doc-markdown--table-node (block env)
  "Return the table View of BLOCK in ENV."
  (let* ((aligns (plist-get block :aligns))
         (columns (length aligns))
         (rows (append (list (plist-get block :header)) (plist-get block :rows)))
         (floors (etaf-doc-markdown--table-floors rows columns))
         (natural-w (+ 2 (apply #'+ floors)))
         (weights (cl-loop for column below columns
                           collect (cl-loop for row in rows
                                            for cell = (nth column row)
                                            for w = (etaf-doc-markdown--inline-width cell)
                                            maximize (if (etaf-doc-markdown--cell-has-image-p cell)
                                                         (max w etaf-doc-markdown--table-image-weight)
                                                       w))))
         (ideal-w (+ 2 (cl-loop for w in weights
                                sum (+ (* 2 etaf-doc-markdown--table-cell-padding)
                                       1
                                       (max 2 (min etaf-doc-markdown--cell-max-floor w))))))
         (measure (let ((w (plist-get env :width)))
                    (and (integerp w) (> w 0) w)))
         (max-w (let ((tw (plist-get env :table-max-width)))
                  (if (and (integerp tw) (> tw 0)) tw measure)))
         (line (list '(px 1) 'solid
                     (etaf-ui-color-mix
                      (or (plist-get env :background)
                          (etaf-doc-markdown--env-color env :panel))
                      (etaf-doc-markdown--env-color env :ink) 0.2)))
         (header-fill (etaf-doc-markdown--header-fill env))
         (compact-cols (and max-w (> natural-w max-w)
                            (etaf-doc-markdown--table-compact-widths weights max-w)))
         (use-cards (and max-w (> natural-w max-w) (null compact-cols))))
    (if use-cards
        (etaf-doc-markdown--table-cards-node rows env line header-fill max-w)
      (let* ((cell-pad (if compact-cols 1 etaf-doc-markdown--table-cell-padding))
             (active-floors (or compact-cols floors))
             (tracks (if compact-cols
                         (cl-loop for w in compact-cols
                                  collect (list 'minmax (list 'ch w) (list 'fr (max 1 w))))
                       (etaf-doc-markdown--table-tracks floors weights)))
             (min-w (+ 2 (apply #'+ active-floors)))
             (box-max-w
              (cond
               ((null max-w) nil)
               (compact-cols max-w)
               ((and measure (> max-w measure) (> natural-w measure))
                (min max-w (max natural-w ideal-w)))
               ((and measure (> max-w measure)) measure)
               (t max-w)))
             (table-w (max min-w (or box-max-w max-w measure ideal-w 40)))
             (resolved-cols
              (if compact-cols
                  compact-cols
                (etaf-doc-markdown--table-resolved-widths
                 active-floors
                 (mapcar (lambda (w) (max 4 (min 32 w))) weights)
                 (max (apply #'+ active-floors) (- table-w 2)))))
             (cell-envs
              (cl-loop for align in aligns
                       for col-w in resolved-cols
                       collect (etaf-doc-markdown--table-cell-env
                                env (max 4 (- col-w (* 2 cell-pad) 1)) align)))
             (cells (etaf-doc-markdown--table-grid-cells
                     rows aligns cell-envs active-floors cell-pad line header-fill)))
        (etaf-node 'box
                   (append (list :width 'stretch :min-width (list 'ch min-w) :border line)
                           (when box-max-w (list :max-width (list 'ch box-max-w))))
                   (list (etaf-node 'grid
                                    (list :width 'stretch :grid-template-columns tracks)
                                    cells)))))))

;;; ---------------------------------------------------------------------------
;;; Raw HTML blocks
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--html-code-node (text env &optional span)
  "Return a muted monospace block View for raw HTML TEXT in ENV."
  (etaf-node 'box
             (list :width 'stretch :wrap-mode 'char :translate 'no
                   :background-color (etaf-doc-markdown--env-color env :panel)
                   :padding-top '(lh 1)
                   :padding-bottom '(lh 1)
                   :padding-left '(ch 2)
                   :padding-right '(ch 2))
             (list (etaf-node 'text
                              (list :color (etaf-doc-markdown--env-color env :muted))
                              (list (etaf-doc-span-propertize text span))))))

(defun etaf-doc-markdown--html-block-node (block env)
  "Return the View of raw HTML BLOCK in ENV, or nil."
  (let* ((text (plist-get block :text))
         (media (and (not (etaf-doc-markdown--html-comment-p text))
                     (etaf-doc-markdown--html-media text)))
         (span (when (and (integerp (plist-get block :begin))
                          (integerp (plist-get block :end)))
                 (cons (plist-get block :begin) (plist-get block :end)))))
    (cond
     ((etaf-doc-markdown--html-comment-p text) nil)
     (media (etaf-doc-markdown--render-media (plist-get media :kind) media env))
     (t (etaf-doc-markdown--html-code-node text env span)))))

(provide 'etaf-doc-markdown-table)
;;; etaf-doc-markdown-table.el ends here
