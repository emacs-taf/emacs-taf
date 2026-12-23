;;; etaf-doc-table.el --- Unified sortable & highlighted table view for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared sortable, copyable, row/column/cell-highlighted table renderer used
;; by both `etaf-md' (`:::table' grid style) and `etaf-org' (Org booktabs
;; tables).  Supports numeric and lexical column sorting, TSV clipboard export,
;; water-filling or proportional narrow-viewport clamping, wide-viewport
;; breakout, optional zebra striping, midrules, and custom footer bars.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc-widgets)

;;; ---------------------------------------------------------------------------
;;; Parsing, sorting & TSV export
;;; ---------------------------------------------------------------------------

(defun etaf-doc-table-parse-int-list (text)
  "Parse positive integers from space/comma-separated TEXT."
  (delq nil
        (mapcar (lambda (word)
                  (when (string-match-p "\\`[0-9]+\\'" word)
                    (string-to-number word)))
                (split-string (or text "") "[, \t]+" t))))

(defun etaf-doc-table-parse-cell-coords (text)
  "Parse `ROW:COL' pairs from space/comma-separated TEXT as `(ROW . COL)' conses."
  (delq nil
        (mapcar (lambda (word)
                  (when (string-match "\\`\\([0-9]+\\):\\([0-9]+\\)\\'" word)
                    (cons (string-to-number (match-string 1 word))
                          (string-to-number (match-string 2 word)))))
                (split-string (or text "") "[, \t]+" t))))

(defun etaf-doc-table--numeric-cell-p (text)
  "Return non-nil when trimmed TEXT represents a number (optional `%' suffix)."
  (or (string-empty-p text)
      (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?%?\\'" text)))

(defun etaf-doc-table-sort-rows (rows col-idx dir &optional key-fn)
  "Return BODY ROWS sorted by 0-based COL-IDX in DIR (`asc' or `desc').
KEY-FN extracts a cell string from `(ROW COL-IDX)'; defaults to reading
`:text' of `(nth COL-IDX ROW)'."
  (let* ((extract (or key-fn
                      (lambda (row idx)
                        (let ((cell (nth idx row)))
                          (if (listp cell) (or (plist-get cell :text) "") "")))))
         (vals (mapcar (lambda (row)
                         (string-trim (or (funcall extract row col-idx) "")))
                       rows))
         (numeric (and vals (cl-every #'etaf-doc-table--numeric-cell-p vals)))
         (indexed (cl-loop for r in rows for v in vals collect (cons v r)))
         (sorted
          (sort indexed
                (lambda (a b)
                  (if numeric
                      (let ((na (string-to-number (string-remove-suffix "%" (car a))))
                            (nb (string-to-number (string-remove-suffix "%" (car b)))))
                        (if (eq dir 'desc) (> na nb) (< na nb)))
                    (if (eq dir 'desc)
                        (string> (car a) (car b))
                      (string< (car a) (car b))))))))
    (mapcar #'cdr sorted)))

(defun etaf-doc-table-tsv (rows &optional cell-text-fn)
  "Format ROWS as tab-separated text for clipboard copy.
CELL-TEXT-FN extracts plain text from each cell (defaults to `:text')."
  (let ((extract (or cell-text-fn
                     (lambda (cell)
                       (if (listp cell) (or (plist-get cell :text) "") "")))))
    (mapconcat
     (lambda (row)
       (mapconcat (lambda (cell) (or (funcall extract cell) "")) row "\t"))
     rows "\n")))

;;; ---------------------------------------------------------------------------
;;; Column width fitting (water-fill, proportional & booktabs expansion)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-table--water-fill-shrink (raw-widths avail)
  "Trim widest columns in RAW-WIDTHS first until sum fits AVAIL."
  (let ((widths (copy-sequence raw-widths))
        (excess (- (apply #'+ raw-widths) avail)))
    (while (> excess 0)
      (let ((max-w (apply #'max widths)))
        (if (<= max-w 4)
            (setq excess 0)
          (let ((changed nil))
            (dotimes (i (length widths))
              (when (and (> excess 0) (= (nth i widths) max-w))
                (setf (nth i widths) (1- max-w))
                (cl-decf excess)
                (setq changed t)))
            (unless changed (setq excess 0))))))
    widths))

(defun etaf-doc-table-column-widths (raw-widths avail &optional opts)
  "Clamp or expand RAW-WIDTHS for AVAIL columns according to OPTS.
OPTS supports `:shrink' (`water-fill' or `proportional'), `:expand'
(`proportional', `last', or nil), and `:expand-target' (default AVAIL)."
  (let* ((columns (length raw-widths))
         (sum-w (apply #'+ raw-widths))
         (shrink (or (plist-get opts :shrink) 'water-fill))
         (expand (plist-get opts :expand))
         (target (or (plist-get opts :expand-target) avail)))
    (cond
     ((<= columns 0) nil)
     ((<= sum-w avail)
      (cond
       ((and (eq expand 'last) (> columns 1) (< sum-w target))
        (let ((expanded (copy-sequence raw-widths)))
          (setf (car (last expanded))
                (+ (car (last expanded)) (- target sum-w)))
          expanded))
       ((and (eq expand 'proportional) (> columns 1) (< sum-w target))
        (let* ((extra (- target sum-w))
               (expanded (mapcar (lambda (w)
                                   (+ w (floor (* extra (/ (float w) (max 1 sum-w))))))
                                 raw-widths))
               (rem (- target (apply #'+ expanded))))
          (when (> rem 0)
            (setf (car (last expanded)) (+ (car (last expanded)) rem)))
          expanded))
       (t raw-widths)))
     ((<= columns 1) (list (max 4 avail)))
     ((eq shrink 'proportional)
      (let* ((scaled (mapcar (lambda (w)
                               (max 4 (floor (* avail (/ (float w) sum-w)))))
                             raw-widths))
             (rem (- avail (apply #'+ scaled))))
        (when (> rem 0)
          (setf (car (last scaled)) (+ (car (last scaled)) rem)))
        scaled))
     (t (etaf-doc-table--water-fill-shrink raw-widths avail)))))

;;; ---------------------------------------------------------------------------
;;; Shared table View renderer
;;; ---------------------------------------------------------------------------

(defun etaf-doc-table--palette-color (palette key &optional fallback)
  "Return KEY from PALETTE (alist or plist), or FALLBACK."
  (or (cdr (assq key palette)) (plist-get palette key) fallback))

(defun etaf-doc-table--compute-raw-widths (rows columns header-count sortable
                                                widths-cookie img-min hdr-extra)
  "Return natural per-column cell widths for ROWS across COLUMNS."
  (cl-loop for col below columns
           collect
           (let ((cookie (and widths-cookie (nth col widths-cookie))))
             (if (and (integerp cookie) (> cookie 0))
                 (+ 3 cookie)
               (+ 4
                  (cl-loop for row in rows
                           for r-idx from 0
                           for is-h = (< r-idx header-count)
                           for cell = (nth col row)
                           for txt = (if (listp cell) (or (plist-get cell :text) "") "")
                           for has-img = (and (listp cell) (plist-get cell :has-image))
                           for w0 = (+ (string-width txt)
                                       (if (and is-h sortable) hdr-extra 0))
                           maximize (if has-img (max img-min w0) w0)
                           into w
                           finally return (max 3 w)))))))

(defun etaf-doc-table--sort-header-button (cell col-idx spec highlighted)
  "Return sortable header button View for CELL at COL-IDX."
  (let* ((palette (plist-get spec :palette))
         (hover-p (if (plist-member spec :hover-p) (plist-get spec :hover-p) t))
         (sort-col (plist-get spec :sort-col))
         (sort-dir (plist-get spec :sort-dir))
         (on-sort (plist-get spec :on-sort))
         (active-col (eql sort-col col-idx))
         (indicator (cond ((and active-col (eq sort-dir 'asc)) " ▲")
                          ((and active-col (eq sort-dir 'desc)) " ▼")
                          (t " ⇅")))
         (next-dir (if active-col
                       (pcase sort-dir ('asc 'desc) ('desc nil) (_ 'asc))
                     'asc))
         (label (concat (or (plist-get cell :text) "") indicator))
         (ink (etaf-doc-table--palette-color palette :ink "#1f2328"))
         (accent (etaf-doc-table--palette-color palette :accent "#4493f8"))
         (hi-fg (plist-get spec :highlight-fg))
         (fg (cond (active-col accent)
                   ((and highlighted hi-fg) hi-fg)
                   (t ink))))
    (list
     (etaf-doc-widget-leaf-button
      palette label
      (lambda ()
        (when (functionp on-sort)
          (funcall on-sort (and next-dir col-idx) next-dir)))
      :selected active-col
      :keep-pointer t
      :hover hover-p
      :color fg
      :bold t
      :help "点击按此列排序"))))

(defun etaf-doc-table--header-bar (spec display-rows table-width cross-align)
  "Return optional title + copy button header View above table."
  (let* ((title (plist-get spec :title))
         (copy-p (plist-get spec :copy))
         (on-copy (plist-get spec :on-copy))
         (palette (plist-get spec :palette))
         (hover-p (if (plist-member spec :hover-p) (plist-get spec :hover-p) t))
         (booktabs (eq (plist-get spec :style) 'booktabs)))
    (when (or title copy-p)
      (let* ((tsv (and copy-p (etaf-doc-table-tsv display-rows)))
             (row-count (length display-rows))
             (bar
              (etaf-node
               'flex
               (list :width (if (or booktabs (eq cross-align 'start))
                                'stretch
                              table-width)
                     :align-items 'center :column-gap '(ch 2)
                     :padding-bottom (when booktabs '(lh 1)))
               (delq nil
                     (list
                      (when title
                        (if booktabs
                            (etaf-node 'box
                                       (list :flex-basis '(ch 0) :flex-grow 1
                                             :min-width '(ch 12) :wrap-mode 'word)
                                       (list (etaf-node 'text (list :font-weight 'bold)
                                                        (list title))))
                          (etaf-node 'text (list :font-weight 'bold) (list title))))
                      (unless (and booktabs title)
                        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil))
                      (when copy-p
                        (etaf-doc-widget-leaf-button
                         palette "复制表格"
                         (lambda ()
                           (if (functionp on-copy)
                               (funcall on-copy tsv row-count)
                             (kill-new tsv)
                             (message "已复制表格（%d 行）" row-count)))
                         :bold nil :hover hover-p
                         :help "把整张表复制成制表符分隔的文本")))))))
        (if booktabs (list bar)
          (list bar (etaf-node 'text nil (list " "))))))))

(defun etaf-doc-table--build-cell (cell row-idx col-idx row-meta spec
                                        clamped-widths tracks cell-pad)
  "Build one table cell Box View for CELL at ROW-IDX, COL-IDX."
  (let* ((is-header (plist-get row-meta :is-header))
         (is-hdr-bottom (plist-get row-meta :is-header-bottom))
         (is-midrule (plist-get row-meta :is-midrule))
         (row-num (plist-get row-meta :row-num))
         (row-hi (plist-get row-meta :row-hi))
         (row-bg (plist-get row-meta :row-bg))
         (col-num (1+ col-idx))
         (booktabs (eq (plist-get spec :style) 'booktabs))
         (sortable (plist-get spec :sortable))
         (hi-cols (plist-get spec :highlight-columns))
         (hi-cells (plist-get spec :highlight-cells))
         (cell-hi (and (or (not booktabs) (not is-header))
                       (or (memq col-num hi-cols)
                           (member (cons row-num col-num) hi-cells))))
         (highlighted (or row-hi cell-hi))
         (hi-fg (plist-get spec :highlight-fg))
         (hi-bg (plist-get spec :highlight-bg))
         (cbg (or (when (and cell-hi hi-bg) hi-bg) row-bg))
         (align (or (and (listp cell) (plist-get cell :align))
                    (plist-get spec :table-align)
                    (plist-get spec :text-align)
                    'left))
         (col-w (nth col-idx clamped-widths))
         (inner-w (max 4 (- col-w (* 2 cell-pad) (if booktabs 0 1))))
         (content
          (cond
           ((and is-header sortable)
            (etaf-doc-table--sort-header-button cell col-idx spec highlighted))
           ((and (listp cell) (functionp (plist-get cell :content-fn)))
            (funcall (plist-get cell :content-fn) inner-w align highlighted is-header))
           (t
            (list (etaf-node 'text nil
                             (list (if (listp cell) (or (plist-get cell :text) "") "")))))))
         (line (plist-get spec :hairline))
         (hdr-rule (or (plist-get spec :header-rule) line)))
    (etaf-node
     'box
     (append
      (list :width (nth col-idx tracks)
            :padding (list '(lh 0) (list 'ch cell-pad))
            :overflow 'hidden
            :wrap-mode 'word
            :text-align align)
      (if booktabs
          (list :border-top (when (= row-idx 0) line)
                :border-bottom (if (or is-hdr-bottom is-midrule) hdr-rule line))
        (list :border-bottom (if (= row-idx 0) hdr-rule line)
              :border-right line
              :border-left (and (= col-idx 0) line)
              :border-top (and (= row-idx 0) line)
              :color (and highlighted hi-fg)
              :font-weight (and (or is-header highlighted) 'bold)))
      (when cbg (list :background-color cbg)))
     content)))

(defun etaf-doc-table--build-rows (rows columns header-count norm-spec
                                        clamped tracks table-width cell-pad)
  "Build flex row Views for ROWS in NORM-SPEC."
  (let* ((booktabs (eq (plist-get norm-spec :style) 'booktabs))
         (hi-rows (plist-get norm-spec :highlight-rows))
         (hi-bg (plist-get norm-spec :highlight-bg))
         (hdr-bg (plist-get norm-spec :header-bg))
         (stripe-bg (plist-get norm-spec :stripe-bg))
         (zebra (if (plist-member norm-spec :zebra)
                    (plist-get norm-spec :zebra)
                  (and stripe-bg t)))
         (rules (plist-get norm-spec :rules)))
    (cl-loop
     for row in rows for r-idx from 0
     for is-h = (< r-idx header-count)
     for row-num = (if booktabs
                       (if is-h 0 (1+ (- r-idx header-count)))
                     (1+ r-idx))
     for row-hi = (and (or (not booktabs) (not is-h))
                       (memq row-num hi-rows))
     for row-bg = (cond
                   (is-h hdr-bg)
                   ((and row-hi hi-bg) hi-bg)
                   ((and zebra stripe-bg
                         (if booktabs (cl-evenp row-num) (cl-oddp row-num)))
                    stripe-bg)
                   (t nil))
     for meta = (list :is-header is-h
                      :is-header-bottom (and (> header-count 0)
                                             (= r-idx (1- header-count)))
                      :is-midrule (and (not is-h) (memq (1+ r-idx) rules))
                      :row-num row-num
                      :row-hi row-hi
                      :row-bg row-bg)
     collect
     (etaf-node
      'flex (list :width table-width)
      (cl-loop for c-idx below columns
               collect (etaf-doc-table--build-cell
                        (nth c-idx row) r-idx c-idx meta norm-spec
                        clamped tracks cell-pad))))))

(defun etaf-doc-table-view (spec)
  "Render a unified sortable/highlighted table View described by plist SPEC."
  (let* ((palette (plist-get spec :palette))
         (columns (max 1 (or (plist-get spec :columns) 1)))
         (all-rows (plist-get spec :rows))
         (header-count (or (plist-get spec :header-count) 1))
         (sortable (plist-get spec :sortable))
         (sort-col (plist-get spec :sort-col))
         (sort-dir (plist-get spec :sort-dir))
         (head-rows (cl-subseq all-rows 0 (min header-count (length all-rows))))
         (body-rows (nthcdr (min header-count (length all-rows)) all-rows))
         (sorted-body (if (and sortable (integerp sort-col) sort-dir body-rows)
                          (etaf-doc-table-sort-rows body-rows sort-col sort-dir)
                        body-rows))
         (rows (append head-rows sorted-body))
         (booktabs (eq (plist-get spec :style) 'booktabs))
         (measure (max 16 (or (plist-get spec :width) 88)))
         (vp (plist-get spec :viewport-width))
         (gutter (or (plist-get spec :measure-gutter) 4))
         (can-breakout (and booktabs (not (plist-get spec :narrowed))
                            (integerp vp) (> vp (+ measure 8))))
         (img-min (if (and booktabs (>= columns 3)) 12 18))
         (hdr-extra (if booktabs 4 2))
         (raw-widths (etaf-doc-table--compute-raw-widths
                      rows columns header-count sortable
                      (plist-get spec :widths-cookie) img-min hdr-extra))
         (sum-w (apply #'+ raw-widths))
         (avail (if (and can-breakout (> sum-w measure))
                    (min 148 (max measure (- vp (* 2 gutter))))
                  measure))
         (table-align (plist-get spec :table-align))
         (clamped (etaf-doc-table-column-widths
                   raw-widths avail
                   (list :shrink (or (plist-get spec :shrink)
                                     (if booktabs 'water-fill 'proportional))
                         :expand (cond
                                  (table-align nil)
                                  (booktabs 'proportional)
                                  (sortable 'last)
                                  (t nil))
                         :expand-target (min avail measure))))
         (tracks (mapcar (lambda (w) (list 'ch w)) clamped))
         (total-w (apply #'+ clamped))
         (table-width (list 'ch total-w))
         (cell-pad (if booktabs (if (> sum-w avail) 1 2) 1))
         (cross-align (pcase table-align
                        ('center 'center)
                        ('right 'end)
                        (_ (if (and booktabs (> total-w measure)) 'center 'start))))
         (line (or (plist-get spec :hairline)
                   (list '(px 1) 'solid
                         (etaf-doc-table--palette-color palette :border "#d1d9e0"))))
         (norm-spec (plist-put (copy-sequence spec) :hairline line))
         (row-views (etaf-doc-table--build-rows
                     rows columns header-count norm-spec
                     clamped tracks table-width cell-pad))
         (header-nodes (etaf-doc-table--header-bar norm-spec rows table-width cross-align))
         (footer (plist-get spec :footer-view))
         (grid-col (etaf-node
                    'column
                    (append (list :width table-width :item-gap '(lh 0))
                            (when-let* ((bg (plist-get spec :background)))
                              (list :background-color bg)))
                    row-views)))
    (etaf-node
     'column
     (append (list :width 'stretch :cross-align cross-align :item-gap '(lh 0))
             (when-let* ((mt (plist-get spec :margin-top))) (list :margin-top mt))
             (when-let* ((mb (plist-get spec :margin-bottom))) (list :margin-bottom mb)))
     (if booktabs
         (list (etaf-node 'column (list :width table-width :item-gap '(lh 0))
                          (delq nil (append header-nodes (list grid-col footer)))))
       (delq nil (append header-nodes (list grid-col footer)))))))

(provide 'etaf-doc-table)
;;; etaf-doc-table.el ends here
