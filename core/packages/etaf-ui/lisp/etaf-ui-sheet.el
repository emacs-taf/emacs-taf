;;; etaf-ui-sheet.el --- Scrollable sheet of cells with Ebox-style borders  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A Sheet shows a caller-owned grid of cells: caller-owned column widths and
;; row heights, a cursor cell and a rectangular selection, one line of text per
;; row built by `etaf-ui-cell-line', and an in-place editor that promotes the cell
;; being edited into a real `etaf-text-input' Host.
;;
;; The Sheet owns the viewport: which rows and columns are built, where the
;; scroller sits, and which cell a pointer landed on.  It owns no cells: the
;; caller supplies the text, the widths, the heights and the callbacks, and the
;; caller's model stays authoritative.  Row heights may differ from one line,
;; so the caller declares the exceptions in a hash instead of a height per row:
;; a sheet of a million rows keeps one line per row and pays for nothing else.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-cell-line)
(require 'etaf-ui-sheet-geom)

(defvar etaf-ui--sheet-drag nil
  "Transient state of the sheet gesture in flight.")

;;; Header

(defun etaf-ui--sheet-column-name (col)
  "Return the spreadsheet name of COL."
  (let ((name "")
        (number (1+ col)))
    (while (> number 0)
      (let ((remainder (% (1- number) 26)))
        (setq name (concat (string (+ ?A remainder)) name)
              number (/ (- number remainder) 26))))
    name))

(defun etaf-ui--sheet-column-ref (state col)
  "Return the uninterned Host reference of STATE's heading for COL."
  (let ((table (plist-get state :col-refs)))
    (or (gethash col table)
        (progn
          (when (> (hash-table-count table) 512) (clrhash table))
          (puthash col (make-symbol (format "%s-header-%d"
                                            (plist-get state :self) col))
                   table)))))

(defun etaf-ui--sheet-header-children (state)
  "Return STATE's column header as a list of Hosts."
  (let* ((palette (plist-get state :palette))
         (header (plist-get state :header))
         (row-head (plist-get state :row-head))
         (left (etaf-value (plist-get state :left)))
         (cursor (etaf-value (plist-get state :cursor)))
         (region (etaf-ui--sheet-region state))
         (char-width (plist-get (etaf-display-metrics) :char-width))
         (columns (etaf-ui--sheet-visible-cols
                   state char-width (etaf-ui--sheet-avail state) left))
         (widths (etaf-ui--sheet-prop-value (plist-get state :widths)))
         (head-width (etaf-ui--sheet-head-width (plist-get state :rows)))
         (border (plist-get palette :border))
         (accent (plist-get palette :accent))
         (stripe (if (plist-get (etaf-display-capabilities) :graphic) 'px 'glyph))
         (head-face (etaf-ui--sheet-face 'head t palette))
         (children nil)
         (left-col (nth 2 region))
         (right-col (nth 3 region)))
    (when header
      (push (etaf-node 'text (list :key 'leading)
                       (list (etaf-ui--sheet-stripe
                              (if (and (not row-head) (eql (cdr cursor) left))
                                  accent border)
                              stripe)))
            children)
      (when row-head
        (push (etaf-node 'text (list :key 'corner)
                         (list (concat (propertize
                                        (make-string (+ 2 head-width) ?\s)
                                        'face head-face)
                                       (etaf-ui--sheet-stripe
                                        (if (eql (cdr cursor) left) accent border)
                                        stripe))))
              children))
      (dolist (col columns)
        (let* ((width (aref widths col))
               (face (etaf-ui--sheet-face
                      (if (<= left-col col right-col) 'head-selected 'head)
                      t palette))
               (name (pcase header
                       ('t (etaf-ui--sheet-column-name col))
                       (_ (funcall header col))))
               (pad (/ (max 0 (- (1+ width) (length name))) 2))
               (text (concat " " (make-string pad ?\s) name
                             (make-string (max 0 (- width pad (length name))) ?\s)
                             " ")))
          (push (etaf-node 'box (list :ref (etaf-ui--sheet-column-ref state col)
                                      :class "etaf-sheet-header-cell"
                                      :on-drag (lambda (gesture)
                                                 (etaf-ui--sheet-resize-column
                                                  state gesture col))
                                      :width (list 'ch (+ 2 width)))
                           (list (etaf-node 'text nil
                                            (list (propertize text 'face face)))))
                children)
          (push (etaf-node 'text nil
                           (list (etaf-ui--sheet-stripe
                                  (if (eql col (cdr cursor)) accent border)
                                  stripe)))
                children))))
    (nreverse children)))

;;; Rows

(defun etaf-ui--sheet-editor (state row col)
  "Return the editor Host for the cell at ROW and COL in STATE."
  (let* ((widths (etaf-ui--sheet-prop-value (plist-get state :widths)))
         (text-fn (or (plist-get state :cell-edit-text) (plist-get state :cell-text))))
    (etaf-node 'box
               (list :class "etaf-sheet-editor"
                     :width (list 'ch (+ 2 (aref widths col))))
               (list (etaf-node 'etaf-text-input
                                (list :ref (plist-get state :editor)
                                      :value (or (funcall text-fn row col) "")
                                      :variant 'plain :hide-label t
                                      :width 'stretch
                                      :on-submit (plist-get state :submit)
                                      :on-cancel (plist-get state :cancel))
                                nil)))))

(defun etaf-ui--sheet-row-children (state row)
  "Return ROW's children in STATE: its text, or text around the edited cell."
  (let ((editing (and (plist-get state :editing)
                      (etaf-value (plist-get state :editing))))
        (row-height (etaf-ui--sheet-height (plist-get state :heights) row)))
    (if (and editing (eql (car editing) row))
        (let ((first-line
               (list (etaf-view (text (expr (etaf-ui--sheet-line state row 0 'before))))
                     (etaf-ui--sheet-editor state row (cdr editing))
                     (etaf-view (text (expr (etaf-ui--sheet-line state row 0 'after)))))))
          (if (> row-height 1)
              (list (etaf-node
                     'column '(:class "etaf-sheet-edit-row"
                               :width stretch :item-gap (lh 0))
                     (list (etaf-node 'row '(:class "etaf-sheet-edit-line"
                                             :height (lh 1) :wrap-mode none
                                             :overflow hidden)
                                      first-line)
                           (etaf-view
                            (text (expr (etaf-ui--sheet-row-text state row 1)))))))
            first-line))
      (list (etaf-view (text (expr (etaf-ui--sheet-row-text state row))))))))

;;; View

(defun etaf-ui--sheet-view (state)
  "Return the view of STATE's sheet."
  (let* ((rows (plist-get state :rows))
         (height (plist-get state :height))
         (heights (plist-get state :heights))
         (start (etaf-value (plist-get state :start)))
         (version (plist-get state :version))
         (header (plist-get state :header))
         (span (etaf-ui--sheet-span heights rows height start))
         (first (car span))
         (end (cdr span)))
    (etaf-view
     (column :ref (plist-get state :self)
             :class "etaf-sheet"
             :role 'img :aria-label (plist-get state :label)
             :keys (plist-get state :keys)
             :on-direction (plist-get state :direction)
             :on-reveal (plist-get state :reveal)
             :on-scroll (plist-get state :scroll)
             :on-cell-at (plist-get state :cell-at)
       (row :ref (plist-get state :header-host)
            :class "etaf-sheet-header"
            :height (list 'lh (if header 1 0))
         (expr (etaf-ui--sheet-header-children state)))
       (column :ref (plist-get state :body)
               :class "etaf-sheet-body"
               :height (list 'lh height)
               :on-scroll (plist-get state :follow)
               :on-drag (plist-get state :drag)
         (box :key 'above
              :height (list 'lh (progn (etaf-value version)
                                       (etaf-ui--sheet-offset heights first))))
         (row :for (r (number-sequence first (1- end))) :key r
              :class "etaf-sheet-row"
              :ref (etaf-ui--sheet-row-ref state r)
              :on-drag (plist-get state :drag)
              :height (list 'lh (progn (etaf-value version)
                                       (etaf-ui--sheet-height heights r)))
           (expr (etaf-ui--sheet-row-children state r)))
         (box :key 'below
              :height (list 'lh (progn (etaf-value version)
                                       (- (etaf-ui--sheet-total heights rows)
                                          (etaf-ui--sheet-offset heights end))))))))))

;;; Commands

(defun etaf-ui--sheet-clamp (state cell)
  "Return CELL clamped to STATE's cells."
  (cons (max 0 (min (1- (plist-get state :rows)) (car cell)))
        (max 0 (min (1- (plist-get state :columns)) (cdr cell)))))

(defun etaf-ui--sheet-line-height-px ()
  "Return one sheet line's height in pixels."
  (or (plist-get (etaf-display-metrics) :line-height) 16))

(defun etaf-ui--sheet-reveal-now (state)
  "Scroll STATE's viewport so its cursor cell is visible."
  (when-let* ((runtime (etaf-current-runtime))
              (body (plist-get state :body))
              (cursor (etaf-value (plist-get state :cursor))))
    (let* ((heights (plist-get state :heights))
           (height (plist-get state :height))
           (top (etaf-ui--sheet-offset heights (car cursor)))
           (bottom (+ top (etaf-ui--sheet-height heights (car cursor))))
           (offset (etaf-scroll-offset runtime body)))
      (cond ((< top offset) (etaf-scroll-to runtime body top))
            ((> bottom (+ offset height))
             (etaf-scroll-to runtime body (- bottom height))))
      (let* ((left-ref (plist-get state :left))
             (char-width (plist-get (etaf-display-metrics runtime) :char-width))
             (avail (etaf-ui--sheet-avail state runtime))
             (shown (etaf-ui--sheet-visible-cols state char-width avail
                                                 (etaf-value left-ref))))
        (cond ((< (cdr cursor) (etaf-value left-ref))
               (etaf-set-value left-ref (cdr cursor)))
              ((not (memq (cdr cursor) shown))
               (let ((next (etaf-value left-ref)))
                 (while (and (< next (cdr cursor))
                             (not (memq (cdr cursor)
                                        (etaf-ui--sheet-visible-cols
                                         state char-width avail next))))
                   (cl-incf next))
                 (etaf-set-value left-ref next))))))))

(defun etaf-ui--sheet-move (state row-delta col-delta extend)
  "Move STATE's cursor by ROW-DELTA and COL-DELTA, extending when EXTEND."
  (let* ((cursor-ref (plist-get state :cursor))
         (region-ref (plist-get state :region))
         (cursor (etaf-value cursor-ref))
         (cell (etaf-ui--sheet-clamp state
                                     (cons (+ (car cursor) row-delta)
                                           (+ (cdr cursor) col-delta)))))
    (when (and extend region-ref (null (etaf-value region-ref)))
      (etaf-set-value region-ref cursor))
    (etaf-set-value cursor-ref cell)
    (when (and region-ref (not extend))
      (etaf-set-value region-ref cell))
    (etaf-ui--sheet-reveal-now state)))

(defun etaf-ui--sheet-begin-edit-now (state)
  "Begin editing STATE's cursor cell."
  (when-let* (((plist-get state :editable))
              (editing (plist-get state :editing))
              (cell (etaf-value (plist-get state :cursor))))
    (etaf-set-value editing cell)
    (etaf-text-input-begin (etaf-current-runtime) (plist-get state :editor))))

(defun etaf-ui--sheet-finish-edit (state text)
  "Finish STATE's edit with TEXT and tell its caller."
  (let ((editing (plist-get state :editing)))
    (when-let* ((cell (and editing (etaf-value editing))))
      (etaf-set-value editing nil)
      (when (plist-get state :commit)
        (funcall (plist-get state :commit) (car cell) (cdr cell) text)))))

(defun etaf-ui--sheet-cancel-edit (state text)
  "Abandon STATE's edit of TEXT."
  (when-let* ((editing (plist-get state :editing)))
    (etaf-set-value editing nil)
    (when (plist-get state :cancel-edit)
      (funcall (plist-get state :cancel-edit) text))))

;;; Pointer

(defun etaf-ui--sheet-row-ref (state row)
  "Return the uninterned Host reference of STATE's ROW."
  (let ((table (plist-get state :row-refs)))
    (or (gethash row table)
        (progn
          (when (> (hash-table-count table) 2048) (clrhash table))
          (let ((ref (make-symbol (format "%s-row-%d" (plist-get state :self) row))))
            (put ref 'etaf-sheet-row row)
            (puthash row ref table))))))

(defun etaf-ui--sheet-line-at (_state x y)
  "Return the row the sheet paints at window coordinates X and Y."
  (when-let* ((runtime (etaf-current-runtime))
              (window (get-buffer-window (current-buffer) t))
              (position (posn-point (posn-at-x-y (or x 1) y window)))
              (ref (etaf-host-ref-at
                    runtime position
                    (lambda (reference)
                      (and (symbolp reference)
                           (get reference 'etaf-sheet-row))))))
    (get ref 'etaf-sheet-row)))

(defun etaf-ui--sheet-col-at (state x)
  "Return the column STATE paints at X."
  (when-let* ((runtime (etaf-current-runtime))
              (char-width (plist-get (etaf-display-metrics runtime) :char-width))
              (avail (etaf-ui--sheet-avail state runtime))
              (widths (etaf-ui--sheet-prop-value (plist-get state :widths)))
              (columns (etaf-ui--sheet-visible-cols
                        state char-width avail (etaf-value (plist-get state :left)))))
    (let* ((geo (etaf-host-ref-geometry runtime (plist-get state :self)))
           (sheet-x (or (and geo (plist-get geo :x)) 0))
           (relative (- x sheet-x (etaf-ui--sheet-head-px state char-width)))
           (used 0)
           (col nil))
      (when (>= relative 0)
        (dolist (candidate columns)
          (when (null col)
            (cl-incf used (etaf-ui--sheet-cell-px (aref widths candidate) char-width))
            (when (< relative used) (setq col candidate)))))
      col)))

(defun etaf-ui--sheet-drag (state gesture)
  "Track STATE's GESTURE: select cells, or resize a row's height.
A gesture without a position comes from the keyboard: its `:delta' moves the
cursor by whole cells from wherever the cursor was when the gesture started."
  (pcase (plist-get gesture :phase)
    ('start
     (let* ((position (plist-get gesture :position))
            (x (car position))
            (y (cdr position))
            (char-width (plist-get (etaf-display-metrics) :char-width))
            (head-px (etaf-ui--sheet-head-px state char-width))
            (row-head (and position (plist-get state :row-head) (< x head-px))))
       (setq etaf-ui--sheet-drag
             (list :mode (if row-head 'row 'select)
                   :row (and row-head (etaf-ui--sheet-line-at state x y))
                   :anchor (etaf-value (plist-get state :cursor))))
       (unless row-head
         (if (null position)
             ;; Keyboard drag: the cursor is already the gesture's target.
             (when-let* ((region (plist-get state :region)))
               (etaf-set-value region (etaf-value (plist-get state :cursor))))
           (when-let* ((col (etaf-ui--sheet-col-at state x))
                       (row (etaf-ui--sheet-line-at state x y)))
             (etaf-set-value (plist-get state :cursor) (cons row col))
             (when-let* ((region (plist-get state :region)))
               (etaf-set-value region (cons row col))))))))
    ('move
     (let ((mode (plist-get etaf-ui--sheet-drag :mode))
           (position (plist-get gesture :position)))
       (if (eq mode 'row)
           (when-let* ((row (plist-get etaf-ui--sheet-drag :row))
                       (resize (plist-get state :resize-row)))
             (let ((lines (max 1 (min 4 (1+ (round (cdr (plist-get gesture :delta))
                                                   (etaf-ui--sheet-line-height-px)))))))
               (unless (= lines (etaf-ui--sheet-height (plist-get state :heights) row))
                 (funcall resize row lines))))
         (if (null position)
             (let* ((delta (plist-get gesture :delta))
                    (char-width (plist-get (etaf-display-metrics) :char-width))
                    (lines (round (cdr delta) (etaf-ui--sheet-line-height-px)))
                    (columns (round (car delta) char-width))
                    (anchor (or (plist-get etaf-ui--sheet-drag :anchor)
                                (etaf-value (plist-get state :cursor)))))
               (etaf-set-value (plist-get state :cursor)
                               (etaf-ui--sheet-clamp
                                state (cons (+ (car anchor) lines)
                                            (+ (cdr anchor) columns)))))
           (when-let* ((col (etaf-ui--sheet-col-at state (car position)))
                       (row (etaf-ui--sheet-line-at state (car position) (cdr position))))
             (etaf-set-value (plist-get state :cursor) (cons row col)))))))
    ((or 'end 'cancel) (setq etaf-ui--sheet-drag nil))))

(defun etaf-ui--sheet-resize-column (state gesture &optional own-col)
  "Resize a column of STATE from its heading GESTURE through the caller.
OWN-COL names the heading's column for a gesture without a position; a pointer
gesture finds the column under it."
  (let ((resize (plist-get state :resize-column))
        (phase (plist-get gesture :phase))
        (position (plist-get gesture :position)))
    (when (and resize (memq phase '(start move end cancel)))
      (let* ((char-width (plist-get (etaf-display-metrics) :char-width))
             (col (or own-col
                      (if position
                          (etaf-ui--sheet-col-at state (car position))
                        (plist-get etaf-ui--sheet-drag :col))))
             (widths (etaf-ui--sheet-prop-value (plist-get state :widths))))
        (pcase phase
          ('start
           (when col
             (setq etaf-ui--sheet-drag (list :mode 'column :col col
                                             :width (aref widths col)))))
          ((or 'move 'end)
           (when col
             (let* ((start-width (plist-get etaf-ui--sheet-drag :width))
                    (width (max 2 (+ (or start-width (aref widths col))
                                     (round (car (plist-get gesture :delta))
                                            char-width)))))
               (unless (= width (aref widths col))
                 (funcall resize col width))))
           (when (eq phase 'end)
             (setq etaf-ui--sheet-drag nil)))
          ('cancel
           (let ((start-width (plist-get etaf-ui--sheet-drag :width))
                 (drag-col (or (plist-get etaf-ui--sheet-drag :col) col)))
             (setq etaf-ui--sheet-drag nil)
             (when (and drag-col start-width (/= start-width (aref widths drag-col)))
               (funcall resize drag-col start-width)))))))))

(defun etaf-ui--sheet-wheel-columns (state)
  "Scroll STATE's columns with the horizontal wheel."
  (let* ((event last-command-event)
         (delta (and (fboundp 'event-line-count) (consp event)
                     (event-line-count event)))
         (dx (cond ((consp delta) (car delta))
                   ((and (integerp delta) (consp event))
                    (pcase (event-basic-type event)
                      ('wheel-left (- (* delta 14)))
                      ('wheel-right (* delta 14))))))
         (left-ref (plist-get state :left))
         (left (etaf-value left-ref)))
    (when (and (numberp dx) (/= dx 0))
      (let* ((steps (max 1 (round (abs dx) 14)))
             (direction (if (eq mouse-wheel-flip-direction t) (- dx) dx))
             (next (if (> direction 0) (+ left steps) (- left steps))))
        (etaf-set-value left-ref
                        (max 0 (min (1- (plist-get state :columns)) next)))))))

;;; Component

(defun etaf-ui--sheet-build (spec)
  "Return the view of a sheet described by SPEC."
  (let* ((state spec)
         (start (plist-get state :start))
         (move-command
          (lambda (row-delta col-delta extend)
            (lambda () (interactive)
              (etaf-ui--sheet-move state row-delta col-delta extend))))
         (edit-command (lambda () (interactive)
                         (etaf-ui--sheet-begin-edit-now state)))
         (keys (append
                (plist-get state :keys)
                (list (list "<f2>" edit-command "Edit cell")
                      (list "<return>" edit-command "Edit cell")
                      (list "S-<left>" (funcall move-command 0 -1 t) "Extend left")
                      (list "S-<right>" (funcall move-command 0 1 t) "Extend right")
                      (list "S-<up>" (funcall move-command -1 0 t) "Extend up")
                      (list "S-<down>" (funcall move-command 1 0 t) "Extend down")
                      (list "<wheel-left>"
                            (lambda () (interactive)
                              (etaf-ui--sheet-wheel-columns state))
                            "Columns left")
                      (list "<wheel-right>"
                            (lambda () (interactive)
                              (etaf-ui--sheet-wheel-columns state))
                            "Columns right")))))
    (setq state (plist-put state :palette
                           (etaf-ui--sheet-palette (plist-get state :colors))))
    (setq state (plist-put state :keys keys))
    (setq state (plist-put state :commit (plist-get state :on-commit)))
    (setq state (plist-put state :cancel-edit (plist-get state :on-edit-cancel)))
    (setq state
          (plist-put state :header-drag
                     (lambda (gesture) (etaf-ui--sheet-resize-column state gesture))))
    (setq state
          (plist-put state :direction
                     (lambda (direction)
                       (pcase direction
                         ('up (etaf-ui--sheet-move state -1 0 nil))
                         ('down (etaf-ui--sheet-move state 1 0 nil))
                         ('left (etaf-ui--sheet-move state 0 -1 nil))
                         ('right (etaf-ui--sheet-move state 0 1 nil)))
                       'handled)))
    (setq state
          (plist-put state :reveal
                     (lambda () (etaf-ui--sheet-reveal-now state))))
    (setq state
          (plist-put state :cell-at
                     (lambda (xy)
                       (let ((col (etaf-ui--sheet-col-at state (car xy)))
                             (row (etaf-ui--sheet-line-at state (car xy) (cdr xy))))
                         (and col row (cons row col))))))
    (setq state
          (plist-put state :scroll
                     (lambda (lines)
                       (let ((delta (if (eq lines 'page)
                                        (plist-get state :height)
                                      lines)))
                         (when (integerp delta)
                           (etaf-scroll-by (etaf-current-runtime)
                                           (plist-get state :body) delta))))))
    (setq state
          (plist-put state :follow
                     (lambda (offset)
                       (let* ((heights (plist-get state :heights))
                              (rows (plist-get state :rows))
                              (height (plist-get state :height))
                              (span (etaf-ui--sheet-span
                                     heights rows height (etaf-value start)))
                              (first (car span))
                              (end (cdr span))
                              (first-line (etaf-ui--sheet-offset heights first))
                              (end-line (etaf-ui--sheet-offset heights end)))
                         (when (or (and (> first 0) (< offset first-line))
                                   (and (< end rows) (> (+ offset height) end-line)))
                           (let* ((cand (etaf-ui--sheet-row-at-line
                                         heights rows
                                         (max 0 (- offset etaf-ui--sheet-overscan))))
                                  (cand-span (etaf-ui--sheet-span
                                              heights rows height cand))
                                  (cand-end (etaf-ui--sheet-offset
                                             heights (cdr cand-span))))
                             (setf (etaf-value start)
                                   (if (and (< (cdr cand-span) rows)
                                            (< cand-end (+ offset height)))
                                       (etaf-ui--sheet-row-at-line
                                        heights rows offset)
                                     cand))))))))
    (setq state
          (plist-put state :drag
                     (lambda (gesture) (etaf-ui--sheet-drag state gesture))))
    (setq state
          (plist-put state :submit
                     (lambda (text) (etaf-ui--sheet-finish-edit state text))))
    (setq state
          (plist-put state :cancel
                     (lambda (text) (etaf-ui--sheet-cancel-edit state text))))
    (etaf-ui--sheet-view state)))

(defun etaf-ui--sheet-validate
    (rows columns widths height cell-text cell-align cell-face heights
          cursor region editing on-commit header row-head keys colors label)
  "Validate `etaf-ui-sheet' props."
  (etaf-check-prop :rows rows (and (integerp rows) (> rows 0))
                   "a positive integer" 'etaf-ui-sheet)
  (etaf-check-prop :columns columns (and (integerp columns) (> columns 0))
                   "a positive integer" 'etaf-ui-sheet)
  (etaf-check-prop :widths widths
                   (or (vectorp widths) (etaf-ref-p widths) (etaf-computed-p widths))
                   "a vector of widths or a reactive source" 'etaf-ui-sheet)
  (etaf-check-prop :height height (and (integerp height) (> height 0))
                   "a positive integer" 'etaf-ui-sheet)
  (etaf-check-prop :cell-text cell-text (functionp cell-text)
                   "a function of row and column" 'etaf-ui-sheet)
  (etaf-check-prop :cell-align cell-align (or (null cell-align) (functionp cell-align))
                   "a function or nil" 'etaf-ui-sheet)
  (etaf-check-prop :cell-face cell-face (or (null cell-face) (functionp cell-face))
                   "a function or nil" 'etaf-ui-sheet)
  (etaf-check-prop :heights heights (or (null heights) (hash-table-p heights))
                   "a hash table or nil" 'etaf-ui-sheet)
  (etaf-check-prop :cursor cursor (etaf-ref-p cursor)
                   "a writable ref" 'etaf-ui-sheet)
  (etaf-check-prop :region region (or (null region) (etaf-ref-p region))
                   "a writable ref or nil" 'etaf-ui-sheet)
  (etaf-check-prop :editing editing (or (null editing) (etaf-ref-p editing))
                   "a writable ref or nil" 'etaf-ui-sheet)
  (etaf-check-prop :on-commit on-commit (or (null on-commit) (functionp on-commit))
                   "a function of row, column and text, or nil" 'etaf-ui-sheet)
  (etaf-check-prop :header header
                   (or (null header) (eq header t) (functionp header))
                   "t, a function or nil" 'etaf-ui-sheet)
  (etaf-check-prop :row-head row-head
                   (or (null row-head) (eq row-head t) (functionp row-head))
                   "t, a function or nil" 'etaf-ui-sheet)
  (etaf-check-prop :keys keys (or (null keys) (listp keys))
                   "a key list or nil" 'etaf-ui-sheet)
  (etaf-check-prop :colors colors (or (null colors) (listp colors))
                   "a colour plist or nil" 'etaf-ui-sheet)
  (etaf-check-prop :label label (or (null label) (stringp label))
                   "a string or nil" 'etaf-ui-sheet))

(etaf-define-component etaf-ui-sheet
    (&key rows columns widths heights version cell-text cell-face cell-align
          header row-head cursor region height editing cell-edit-text colors
          on-commit on-edit-cancel on-resize-column on-resize-row keys
          label ref)
  "Show a caller-owned grid of cells as a scrolling sheet.

ROWS and COLUMNS are the sheet's size.  WIDTHS is a vector of content widths
in characters, or a reactive source holding one.  CELL-TEXT is called with a
row and a column and returns the cell's one-line text; CELL-ALIGN returns
`left' (the default), `right' or `center'.  HEIGHTS is an optional eql hash
mapping rows to extra lines, for the few rows taller than one line.  VERSION
is an optional writable ref the caller bumps after changing cell text, so the
sheet asks CELL-TEXT again.

CURSOR is the writable ref of the active cell (ROW . COL) and REGION the
writable ref of the selection's other corner; without REGION the sheet selects
the cursor cell alone.  HEIGHT is the visible body in lines.  HEADER and
ROW-HEAD draw column letters and row numbers: `t' for the built-in naming, a
function of the index, or nil to leave them out.

EDITING, a writable ref, promotes the cell it names into an `etaf-text-input'
Host; ON-COMMIT receives (ROW COL TEXT) after a submit and ON-EDIT-CANCEL the
abandoned text.  A sheet edited programmatically needs a stable REF, because
`etaf-ui-sheet-begin-edit' addresses the editor through it.  ON-RESIZE-COLUMN
receives (COL WIDTH) from a dragged column header and ON-RESIZE-ROW receives
(ROW LINES) from a dragged row number.

The sheet builds one text Host per visible row, so its cost follows the
viewport rather than the sheet.  It owns no cells, no caller data and no
formulas: every cell it paints comes from CELL-TEXT, and every change goes
back through the caller's callbacks."
  :bindings ((runtime (etaf-current-runtime))
             (local (etaf-local-ref 'sheet))
             (self (or ref local))
             (start (etaf-ref 0))
             (left (etaf-ref 0))
             (body (etaf-local-ref 'sheet-body))
             (header-host (etaf-local-ref 'sheet-header))
             (row-refs (make-hash-table :test 'eql))
             (col-refs (make-hash-table :test 'eql))
             (editor (if ref (intern (format "%s-editor" ref))
                       (etaf-local-ref 'sheet-editor)))
             (edit-cell (or editing (etaf-ref nil :test #'equal)))
             (revision (or version (etaf-ref 0))))
  :setup
  (etaf-on-unmounted
   (lambda ()
     (remhash (cons runtime self) etaf-ui--sheet-caches)
     (clrhash row-refs)
     (clrhash col-refs)))
  :validate
  (etaf-ui--sheet-validate
   rows columns widths height cell-text cell-align cell-face heights
   cursor region editing on-commit header row-head keys colors label)
  :render
  (etaf-ui--sheet-build
   (list :runtime runtime :self self :rows rows :columns columns
         :widths widths :heights heights :version revision
         :cell-text cell-text :cell-face cell-face :cell-align cell-align
         :cell-edit-text cell-edit-text
         :header header :row-head row-head
         :cursor cursor :region region :editing edit-cell
         :editable (and (or editing on-commit) t)
         :height height :editor editor :body body :header-host header-host
         :row-refs row-refs :col-refs col-refs
         :start start :left left
         :colors colors :label (or label "Sheet")
         :keys keys :on-commit on-commit :on-edit-cancel on-edit-cancel
         :resize-row on-resize-row :resize-column on-resize-column))
  :styles
  ((".etaf-sheet-header, .etaf-sheet-row"
    :wrap-mode none :overflow hidden)
   (".etaf-sheet-header-cell"
    :padding ((lh 0) (ch 0)) :height (lh 1) :wrap-mode none)
   (".etaf-sheet-editor"
    :padding ((lh 0) (ch 0)) :height (lh 1) :wrap-mode none :overflow hidden)
   (".etaf-sheet-body" :overflow scroll)))

(defun etaf-ui-sheet-cell-at (runtime ref x y)
  "Return the cell `(ROW . COL)' of the sheet REF in RUNTIME at X and Y.
X and Y are window pixels, as a pointer gesture reports them. The result is
nil when the position is outside the sheet's body, which is what an
application needs to tell a press on a cell from one on the chrome."
  (etaf-dispatch-event runtime ref 'cell-at (cons x y) t))

(defun etaf-ui-sheet-begin-edit (runtime ref editing cell)
  "Begin editing CELL in the sheet REF of RUNTIME.
EDITING is the writable ref the sheet took as `:editing'; REF is the sheet's
stable `:ref'.  Return the field's reference, or nil when the sheet or its
editor is not mounted."
  (when (etaf-runtime-mounted-p runtime)
    (etaf-set-value editing cell)
    (etaf-text-input-begin runtime (intern (format "%s-editor" ref)))))

(defun etaf-ui-sheet-reveal (runtime &optional ref)
  "Scroll the sheet REF of RUNTIME so its cursor cell is visible.
REF defaults to `etaf-ui-sheet'."
  (etaf-dispatch-event runtime (or ref 'etaf-ui-sheet) 'reveal))

(defun etaf-ui-sheet-scroll (runtime &optional ref lines)
  "Scroll the sheet REF of RUNTIME by LINES, negative upwards.
REF defaults to `etaf-ui-sheet'.  LINES defaults to one page, which is the
sheet's visible body height; scrolling keeps the cursor where it is, so an
application that pages the viewport also moves `:cursor'."
  (etaf-dispatch-event runtime (or ref 'etaf-ui-sheet) 'scroll
                       (or lines 'page) t))

(provide 'etaf-ui-sheet)
;;; etaf-ui-sheet.el ends here
