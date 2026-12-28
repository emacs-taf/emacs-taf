;;; etaf-ui-sheet-geom.el --- Sheet geometry, paint and caches -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Internal geometry, coordinate mapping, theme palette, face/stripe/text
;; caches and styled row builders shared by `etaf-ui-sheet'.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-cell-line)

(defconst etaf-ui--sheet-overscan 8
  "Rows built beyond each edge of a sheet's viewport.")

(defconst etaf-ui--sheet-cache-limit 200000
  "Cell texts a sheet keeps before dropping its cache.")

(defconst etaf-ui--sheet-style-cache-limit 1024
  "Maximum cached faces or stripes kept across sheets.")

(defvar etaf-ui--sheet-caches (make-hash-table :test 'equal)
  "Cell text cache of each mounted sheet, keyed by `(RUNTIME . SELF)'.")

(defvar etaf-ui--sheet-faces (make-hash-table :test 'equal)
  "Cached cell faces, keyed by kind, rule and palette.")

(defvar etaf-ui--sheet-stripes (make-hash-table :test 'equal)
  "Cached separators, keyed by stripe and colour.")

(defun etaf-ui--sheet-prop-value (value)
  "Return VALUE, reading it when it is a reactive source."
  (if (or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-value value)
    value))

;;; Geometry

(defun etaf-ui--sheet-height (heights row)
  "Return how many lines ROW takes, from HEIGHTS."
  (1+ (or (and heights (gethash row heights)) 0)))

(defun etaf-ui--sheet-offset (heights row)
  "Return the first line of ROW, from HEIGHTS."
  (let ((line row))
    (when heights
      (maphash (lambda (other extra)
                 (when (< other row) (cl-incf line extra)))
               heights))
    line))

(defun etaf-ui--sheet-total (heights rows)
  "Return how many lines ROWS rows take, from HEIGHTS."
  (etaf-ui--sheet-offset heights rows))

(defun etaf-ui--sheet-row-at-line (heights rows line)
  "Return the logical row index in [0, ROWS-1] containing visual LINE."
  (let ((target (max 0 line)))
    (if (or (null heights) (= (hash-table-count heights) 0))
        (min (1- rows) target)
      (let ((pairs nil)
            (extra-before 0))
        (maphash (lambda (r extra)
                   (when (and (integerp r) (>= r 0) (< r rows)
                              (integerp extra) (> extra 0))
                     (push (cons r extra) pairs)))
                 heights)
        (setq pairs (sort pairs (lambda (a b) (< (car a) (car b)))))
        (catch 'found
          (dolist (pair pairs)
            (let* ((r (car pair))
                   (extra (cdr pair))
                   (r-start (+ r extra-before))
                   (r-end (+ r-start 1 extra)))
              (cond
               ((< target r-start)
                (throw 'found (min (1- rows) (max 0 (- target extra-before)))))
               ((< target r-end)
                (throw 'found r))
               (t (setq extra-before (+ extra-before extra))))))
          (min (1- rows) (max 0 (- target extra-before))))))))

(defun etaf-ui--sheet-span (heights rows height start)
  "Return the built rows (FIRST . END) of ROWS shown for HEIGHT lines from START."
  (let* ((first (max 0 (min start (1- rows))))
         (end first)
         (lines 0)
         (target (+ height (* 2 etaf-ui--sheet-overscan))))
    (while (and (< end rows) (< lines target))
      (cl-incf lines (etaf-ui--sheet-height heights end))
      (cl-incf end))
    (cons first end)))

(defun etaf-ui--sheet-head-width (rows)
  "Return the row number column's content width in characters."
  (max 3 (1+ (length (number-to-string rows)))))

(defun etaf-ui--sheet-cell-px (width char-width)
  "Return the pixels column content WIDTH takes, separator included."
  (+ (* (+ (* 2 etaf-ui-cell-line-padding) width) char-width) 1))

(defun etaf-ui--sheet-head-px (state char-width)
  "Return the pixels STATE's row number column takes, separator included."
  (if (plist-get state :row-head)
      (+ (* (+ 2 (etaf-ui--sheet-head-width (plist-get state :rows))) char-width) 1)
    0))

(defun etaf-ui--sheet-avail (state &optional runtime)
  "Return the pixels STATE has for columns right of its row numbers."
  (let ((metrics (if runtime (etaf-display-metrics runtime) (etaf-display-metrics)))
        (viewport (if runtime (etaf-runtime-viewport runtime) (etaf-viewport))))
    (- (car viewport) (etaf-ui--sheet-head-px state (plist-get metrics :char-width)))))

(defun etaf-ui--sheet-visible-cols (state char-width avail &optional left)
  "Return the columns of STATE shown in AVAIL pixels from LEFT."
  (let* ((widths (etaf-ui--sheet-prop-value (plist-get state :widths)))
         (columns (length widths))
         (used 0)
         (col (or left 0))
         shown)
    (while (and (< col columns)
                (<= (+ used (etaf-ui--sheet-cell-px (aref widths col) char-width))
                    avail))
      (push col shown)
      (cl-incf used (etaf-ui--sheet-cell-px (aref widths col) char-width))
      (cl-incf col))
    (or (nreverse shown) (and (> columns 0) (list 0)))))

;;; Paint

(defconst etaf-ui--sheet-dark-colors
  '(:border "#4b515a" :rule "#4b515a" :selected "#2c4166" :selected-fg nil
    :head "#262a31" :muted "#7c8797" :accent "#5b9cf5")
  "Sheet colours for a dark frame, where the catalog palette is too bright.")

(defun etaf-ui--sheet-palette (&optional colors)
  "Return the colours a sheet paints with, overridden by COLORS.
Injected Theme tokens override defaults; otherwise light frames use the
catalog palette, dark frames use dark colours, and COLORS win over all."
  (let* ((theme (etaf-ui--current-theme))
         (dark-p (eq (etaf-theme-current-mode) 'dark))
         (pick (lambda (key dark-key)
                 (or (and theme (plist-member theme key)
                          (etaf-ui--resolve-color key theme))
                     (if dark-p
                         (plist-get etaf-ui--sheet-dark-colors dark-key)
                       (etaf-ui--resolve-color key nil))))))
    (append colors
            (list :border (funcall pick :ui-table-border :border)
                  :rule (funcall pick :ui-table-border :rule)
                  :selected (funcall pick :ui-table-selected-bg :selected)
                  :selected-fg (funcall pick :ui-table-selected-fg :selected-fg)
                  :head (funcall pick :ui-panel-bg :head)
                  :muted (funcall pick :ui-muted-fg :muted)
                  :accent (funcall pick :ui-accent :accent)))))

(defun etaf-ui--sheet-face (kind under palette)
  "Return the face of a cell of KIND with the row rule when UNDER."
  (let ((key (list kind under palette)))
    (or (gethash key etaf-ui--sheet-faces)
        (progn
          (when (>= (hash-table-count etaf-ui--sheet-faces)
                    etaf-ui--sheet-style-cache-limit)
            (clrhash etaf-ui--sheet-faces))
          (puthash key
                   (let ((rule (list :color (plist-get palette :rule) :position t)))
                     (append
                      (pcase kind
                        ('normal nil)
                        ('selected
                         (append (list :background (plist-get palette :selected))
                                 (and (plist-get palette :selected-fg)
                                      (list :foreground
                                            (plist-get palette :selected-fg)))))
                        ('cursor (list :overline (plist-get palette :accent)))
                        ('head (list :background (plist-get palette :head)
                                     :foreground (plist-get palette :muted)))
                        ('head-selected (list :background (plist-get palette :selected)
                                              :weight 'bold)))
                      (when under (list :underline rule))))
                   etaf-ui--sheet-faces)))))

(defun etaf-ui--sheet-stripe (colour stripe)
  "Return the separator painted with COLOUR for STRIPE."
  (let ((key (list colour stripe)))
    (or (gethash key etaf-ui--sheet-stripes)
        (progn
          (when (>= (hash-table-count etaf-ui--sheet-stripes)
                    etaf-ui--sheet-style-cache-limit)
            (clrhash etaf-ui--sheet-stripes))
          (puthash key (etaf-ui--cell-line-stripe colour stripe)
                   etaf-ui--sheet-stripes)))))

(defun etaf-ui--sheet-cache-key (state)
  "Return the `(RUNTIME . SELF)' cache key for STATE."
  (cons (or (plist-get state :runtime) (etaf-current-runtime))
        (plist-get state :self)))

(defun etaf-ui--sheet-cell-text (state row col)
  "Return the text of the cell at ROW and COL in STATE, from its cache."
  (let* ((cache-key (etaf-ui--sheet-cache-key state))
         (version (etaf-ui--sheet-prop-value (plist-get state :version)))
         (entry (gethash cache-key etaf-ui--sheet-caches)))
    (unless (and entry (equal (car entry) version))
      (setq entry (cons version (make-hash-table :test 'equal)))
      (puthash cache-key entry etaf-ui--sheet-caches))
    (let* ((table (cdr entry))
           (key (cons row col))
           (cached (gethash key table)))
      (unless cached
        (when (> (hash-table-count table) etaf-ui--sheet-cache-limit)
          (clrhash table))
        (setq cached (or (funcall (plist-get state :cell-text) row col) ""))
        (puthash key cached table))
      cached)))

(defun etaf-ui--sheet-region (state)
  "Return STATE's selection as (TOP BOTTOM LEFT RIGHT)."
  (let* ((cursor (etaf-value (plist-get state :cursor)))
         (region-ref (plist-get state :region))
         (region (and region-ref (etaf-value region-ref))))
    (if (null region)
        (list (car cursor) (car cursor) (cdr cursor) (cdr cursor))
      (list (min (car cursor) (car region)) (max (car cursor) (car region))
            (min (cdr cursor) (cdr region)) (max (cdr cursor) (cdr region))))))

(defun etaf-ui--sheet-cells (state row line)
  "Return the cells of ROW's LINE as `etaf-ui-cell-line' cell plists."
  (let* ((widths (etaf-ui--sheet-prop-value (plist-get state :widths)))
         (heights (plist-get state :heights))
         (palette (plist-get state :palette))
         (cursor (etaf-value (plist-get state :cursor)))
         (region (etaf-ui--sheet-region state))
         (left (etaf-value (plist-get state :left)))
         (char-width (plist-get (etaf-display-metrics) :char-width))
         (columns (etaf-ui--sheet-visible-cols
                   state char-width (etaf-ui--sheet-avail state) left))
         (under (= line (1- (etaf-ui--sheet-height heights row))))
         (blank (> line 0))
         (top-row (nth 0 region))
         (bottom-row (nth 1 region))
         (left-col (nth 2 region))
         (right-col (nth 3 region))
         (in-row (<= top-row row bottom-row))
         (head (plist-get state :row-head))
         (border (plist-get palette :border))
         (accent (plist-get palette :accent))
         (cells nil))
    (when head
      (push (list :width (etaf-ui--sheet-head-width (plist-get state :rows))
                  :text (unless blank
                          (pcase head
                            ('t (number-to-string (1+ row)))
                            (_ (funcall head row))))
                  :align 'right
                  :face (etaf-ui--sheet-face
                         (if in-row 'head-selected 'head) under palette)
                  :edge (if (eql (cdr cursor) left) accent border))
            cells))
    (dolist (col columns)
      (let ((kind (cond ((and (eql col (cdr cursor)) (eql row (car cursor))) 'cursor)
                        ((and in-row (<= left-col col right-col)) 'selected)
                        (t 'normal))))
        (push (list :width (aref widths col)
                    :text (unless blank
                            (etaf-ui--sheet-cell-text state row col))
                    :align (let ((align (plist-get state :cell-align)))
                             (if align (funcall align row col) 'left))
                    :face (let ((own (and (plist-get state :cell-face)
                                          (funcall (plist-get state :cell-face)
                                                   row col))))
                            (if own
                                (list own (etaf-ui--sheet-face kind under palette))
                              (etaf-ui--sheet-face kind under palette)))
                    :edge (if (or (eql col (cdr cursor))
                                  (eql (1+ col) (cdr cursor)))
                              accent border))
              cells)))
    (nreverse cells)))

(defun etaf-ui--sheet-line (state row line &optional part)
  "Return ROW's LINE of STATE as styled text.
PART `before' or `after' stops at the edited cell, which is a Host of its own."
  (let* ((cells (etaf-ui--sheet-cells state row line))
         (editing (and (plist-get state :editing)
                       (etaf-value (plist-get state :editing))))
         (left (etaf-value (plist-get state :left)))
         (palette (plist-get state :palette))
         (under (= line (1- (etaf-ui--sheet-height (plist-get state :heights) row))))
         (edited-edge nil))
    (when (and editing (eql (car editing) row) cells)
      (let* ((head (if (plist-get state :row-head) 1 0))
             (index (+ head (- (cdr editing) left)))
             (index (max 0 (min index (1- (length cells))))))
        (setq edited-edge (plist-get (nth index cells) :edge))
        (setq cells (pcase part
                      ('before (cl-subseq cells 0 index))
                      ('after (cl-subseq cells (1+ index)))
                      (_ cells)))))
    (etaf-ui-cell-line
     cells
     :stripe (if (plist-get (etaf-display-capabilities) :graphic) 'px 'glyph)
     :border-color (plist-get palette :border)
     :rule under
     :rule-color (plist-get palette :rule)
     :leading-edge
     (if (eq part 'after)
         (or edited-edge (plist-get palette :border))
       (if (and (not (plist-get state :row-head))
                (eql (cdr (etaf-value (plist-get state :cursor))) left))
           (plist-get palette :accent)
         (plist-get palette :border))))))

(defun etaf-ui--sheet-row-text (state row &optional start-line)
  "Return ROW's text in STATE from START-LINE (default 0) through its bottom."
  (let ((height (etaf-ui--sheet-height (plist-get state :heights) row))
        (lines nil))
    (cl-loop for line from (or start-line 0) below height
             do (push (etaf-ui--sheet-line state row line) lines))
    (mapconcat #'identity (nreverse lines) "\n")))

(provide 'etaf-ui-sheet-geom)
;;; etaf-ui-sheet-geom.el ends here
