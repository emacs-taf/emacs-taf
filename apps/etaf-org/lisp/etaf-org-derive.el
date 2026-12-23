;;; etaf-org-derive.el --- Document-wide derivation pass for etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Runs once per document publish (and on style-rule changes, without
;; re-parsing) to compute document-wide derived facts:
;; - Stable section IDs (`CUSTOM_ID' > `ID' > positional `s1.1')
;; - Outline list `(LEVEL TITLE ID TODO TAGS)'
;; - Section numbering (`decimal', `lower-roman', `upper-alpha') honoring
;;   `#+OPTIONS: num:' and `(headline)' style `:numbering'
;; - Inherited tags (`#+FILETAGS:' + ancestor tags -> `:effective-tags')
;; - Named-block table (`#+NAME:' -> block plist) for `chart :from' & jumps
;; - Table numbering (`1', `2', ...) and display equation numbering (`(1)', ...)
;; - Real deadline overdue / due-soon calculation against `:today'
;; - Aggregate counts (`:todo', `:done', `:deadline', `:overdue', `:clock-minutes')

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-org-node)
(require 'etaf-org-parse)

(defun etaf-org-derive--to-roman (n)
  "Format positive integer N as lowercase Roman numerals."
  (let ((table '((1000 . "m") (900 . "cm") (500 . "d") (400 . "cd")
                 (100 . "c") (90 . "xc") (50 . "l") (40 . "xl")
                 (10 . "x") (9 . "ix") (5 . "v") (4 . "iv") (1 . "i")))
        (rem (max 1 n))
        (out nil))
    (dolist (pair table)
      (while (>= rem (car pair))
        (push (cdr pair) out)
        (setq rem (- rem (car pair)))))
    (apply #'concat (nreverse out))))

(defun etaf-org-derive--to-alpha (n)
  "Format positive integer N as uppercase letter(s) A..Z."
  (let ((idx (mod (max 0 (1- n)) 26)))
    (char-to-string (+ ?A idx))))

(defun etaf-org-derive--format-number (counters style)
  "Format COUNTERS (outermost first) in numbering STYLE."
  (pcase style
    ('lower-roman (mapconcat #'etaf-org-derive--to-roman counters "."))
    ('upper-alpha (mapconcat #'etaf-org-derive--to-alpha counters "."))
    ('decimal (mapconcat #'number-to-string counters "."))
    (_ nil)))

(defun etaf-org-derive--today-days (&optional today)
  "Return absolute day count for TODAY (`(Y M D)' or `YYYY-MM-DD' or nil)."
  (let* ((ymd
          (cond
           ((and (listp today) (= (length today) 3)) today)
           ((and (stringp today)
                 (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'"
                               today))
            (list (string-to-number (match-string 1 today))
                  (string-to-number (match-string 2 today))
                  (string-to-number (match-string 3 today))))
           (t
            (let ((decoded (decode-time (current-time))))
              (list (nth 5 decoded) (nth 4 decoded) (nth 3 decoded)))))))
    (time-to-days (encode-time 0 0 12 (nth 2 ymd) (nth 1 ymd) (nth 0 ymd)))))

(defun etaf-org-derive--stamp-days (stamp)
  "Return absolute day count of parsed Org timestamp STAMP, or nil."
  (when-let* ((start (plist-get stamp :start))
              (y (plist-get start :y))
              (m (plist-get start :m))
              (d (plist-get start :d)))
    (when (and (integerp y) (integerp m) (integerp d))
      (condition-case _err
          (time-to-days (encode-time 0 0 12 d m y))
        ((range-error args-out-of-range) nil)))))

(defun etaf-org-derive--deadline-delta (planning todo-state today-days)
  "Return integer days until deadline (negative means overdue), or nil.
Completed (`done') sections are never overdue."
  (when (and planning (not (eq todo-state 'done)))
    (when-let* ((deadline (plist-get planning :deadline))
                (ddays (etaf-org-derive--stamp-days deadline)))
      (- ddays today-days))))

(defun etaf-org-derive--section-numbering-style (document level)
  "Return effective heading numbering style for LEVEL in DOCUMENT, or nil."
  (let* ((opts (plist-get document :options))
         (opt-num (plist-get opts :num))
         (dummy (etaf-org-node-create :type 'headline :derived (list :level level)))
         (explicit-rule nil))
    (dolist (entry etaf-org-styles)
      (when (etaf-org--selector-matches-p (car entry) dummy)
        (dolist (pair (cdr entry))
          (when (eq (etaf-org--attr-key (car pair)) :numbering)
            (setq explicit-rule (cons t (cadr pair)))))))
    (cond
     ((and explicit-rule (eq (cdr explicit-rule) 'none)) nil)
     ((and explicit-rule (cdr explicit-rule) (not (eq (cdr explicit-rule) :default)))
      (cdr explicit-rule))
     ((or (eq opt-num t) (and (integerp opt-num) (> opt-num 0))) 'decimal)
     (t nil))))

(cl-defstruct (etaf-org-derive--state (:constructor etaf-org-derive--state-create))
  document today-days num-limit exclude-tags
  named-blocks section-by-id outline tables-index listings-index
  (table-seq 0) (eq-seq 0) (todo-count 0) (done-count 0)
  (deadline-count 0) (overdue-count 0) (clock-minutes 0))

(defun etaf-org-derive--unnumbered-value (props)
  "Return raw UNNUMBERED property string from PROPS, or nil."
  (cdr (assoc-string "UNNUMBERED" props t)))

(defun etaf-org-derive--unnumbered-p (unnum-raw)
  "Return non-nil when UNNUM-RAW disables section numbering."
  (and unnum-raw
       (not (member (downcase (string-trim unnum-raw))
                    '("" "nil" "no" "false")))))

(defun etaf-org-derive--unique-id (state base)
  "Return an unused section ID derived from BASE in derivation STATE."
  (let ((by-id (etaf-org-derive--state-section-by-id state)))
    (if (not (gethash base by-id))
        base
      (let ((suffix 2)
            (cand (format "%s-2" base)))
        (while (gethash cand by-id)
          (cl-incf suffix)
          (setq cand (format "%s-%d" base suffix)))
        cand))))

(defun etaf-org-derive--record-block (state block section-id)
  "Record named/numbered metadata for plist BLOCK under SECTION-ID in STATE."
  (let ((named (etaf-org-derive--state-named-blocks state)))
    (when-let* ((bname (plist-get block :block-name)))
      (puthash bname block named))
    (when-let* ((aid (plist-get (plist-get block :attrs) :id)))
      (puthash aid block named)))
  (pcase (plist-get block :type)
    ('table
     (let ((seq (cl-incf (etaf-org-derive--state-table-seq state))))
       (plist-put block :derived-number (number-to-string seq))
       (push (list :number seq
                   :caption (or (plist-get block :caption)
                                (plist-get block :block-name)
                                (format "表格 %d" seq))
                   :section-id section-id
                   :line-start (plist-get block :line-start))
             (etaf-org-derive--state-tables-index state))))
    ('src-block
     (when (or (plist-get block :caption) (plist-get block :block-name))
       (push (list :caption (or (plist-get block :caption)
                                (plist-get block :block-name))
                   :lang (plist-get block :lang)
                   :section-id section-id
                   :line-start (plist-get block :line-start))
             (etaf-org-derive--state-listings-index state))))
    ((or 'display-math 'latex-environment)
     (when (or (plist-get block :block-name)
               (and (eq (plist-get block :type) 'latex-environment)
                    (member (plist-get block :name)
                            '("equation" "align" "gather"))))
       (let ((seq (cl-incf (etaf-org-derive--state-eq-seq state))))
         (plist-put block :derived-number (format "(%d)" seq)))))))

(defun etaf-org-derive--walk-blocks (state blocks section-id)
  "Walk BLOCKS under SECTION-ID, mutating derivation STATE."
  (dolist (block blocks)
    (cond
     ((etaf-org-node-p block)
      (when-let* ((inner (etaf-org-node-block block)))
        (etaf-org-derive--walk-blocks state (list inner) section-id))
      (when-let* ((kids (etaf-org-node-children block)))
        (etaf-org-derive--walk-blocks state kids section-id)))
     ((and (listp block) (keywordp (car block)))
      (etaf-org-derive--record-block state block section-id)
      (when-let* ((kids (plist-get block :blocks)))
        (etaf-org-derive--walk-blocks state kids section-id))
      (when-let* ((kids (plist-get block :children)))
        (etaf-org-derive--walk-blocks state kids section-id))
      (dolist (item (plist-get block :items))
        (etaf-org-derive--walk-blocks state (plist-get item :blocks) section-id))))))

(defun etaf-org-derive--walk-section (state section path ancestor-tags counters)
  "Derive metadata for SECTION at PATH with ANCESTOR-TAGS and COUNTERS."
  (let* ((doc (etaf-org-derive--state-document state))
         (props (etaf-org-section-properties section))
         (custom (or (cdr (assoc-string "CUSTOM_ID" props t))
                     (cdr (assoc-string "ID" props t))))
         (id (etaf-org-derive--unique-id state (or custom path)))
         (level (etaf-org-section-level section))
         (own-tags (etaf-org-section-tags section))
         (eff-tags (delete-dups (append ancestor-tags own-tags)))
         (unnum-raw (etaf-org-derive--unnumbered-value props))
         (unnumbered (etaf-org-derive--unnumbered-p unnum-raw))
         (notoc (and unnum-raw (equal (downcase (string-trim unnum-raw)) "notoc")))
         (exclude-tags (etaf-org-derive--state-exclude-tags state))
         (excluded (and exclude-tags
                        (cl-some (lambda (tg) (member tg eff-tags)) exclude-tags)))
         (todo (etaf-org-section-todo section))
         (todo-state (etaf-org-section-todo-state section))
         (planning (etaf-org-section-planning section))
         (delta (etaf-org-derive--deadline-delta
                 planning todo-state (etaf-org-derive--state-today-days state)))
         (num-style (etaf-org-derive--section-numbering-style doc level))
         (number (when (and num-style (not unnumbered) (not excluded)
                            (not (etaf-org-section-commented section))
                            (<= level (etaf-org-derive--state-num-limit state)))
                   (etaf-org-derive--format-number counters num-style))))
    (setf (etaf-org-section-id section) id
          (etaf-org-section-effective-tags section) eff-tags
          (etaf-org-section-number section) number
          (etaf-org-section-unnumbered section) (if notoc 'notoc unnumbered)
          (etaf-org-section-excluded section) excluded)
    (when planning
      (setq planning (plist-put (copy-sequence planning) :deadline-delta delta))
      (setq planning (plist-put planning :overdue (and delta (< delta 0))))
      (setq planning (plist-put planning :due-soon (and delta (>= delta 0) (<= delta 3))))
      (setf (etaf-org-section-planning section) planning))
    (puthash id section (etaf-org-derive--state-section-by-id state))
    (when todo
      (if (eq todo-state 'done)
          (cl-incf (etaf-org-derive--state-done-count state))
        (cl-incf (etaf-org-derive--state-todo-count state))))
    (when (plist-get planning :deadline)
      (cl-incf (etaf-org-derive--state-deadline-count state))
      (when (and delta (< delta 0))
        (cl-incf (etaf-org-derive--state-overdue-count state))))
    (dolist (entry (etaf-org-section-logbook section))
      (cl-incf (etaf-org-derive--state-clock-minutes state)
               (or (plist-get entry :minutes) 0)))
    ;; Keep exact 5-element prefix `(LEVEL TITLE ID TODO TAGS)' for
    ;; public `etaf-org-outline' compatibility.
    (unless (or excluded notoc)
      (push (list level (etaf-org-section-title-plain section) id todo own-tags)
            (etaf-org-derive--state-outline state)))
    (etaf-org-derive--walk-blocks state (etaf-org-section-body section) id)
    (etaf-org-derive--walk-children
     state (etaf-org-section-children section) path eff-tags counters)))

(defun etaf-org-derive--walk-children (state children path-prefix ancestor-tags counters)
  "Walk sibling SECTIONS in CHILDREN under PATH-PREFIX, ANCESTOR-TAGS, COUNTERS."
  (let ((idx 0)
        (num-idx 0))
    (dolist (child children)
      (cl-incf idx)
      (let* ((cprops (etaf-org-section-properties child))
             (skip-num (or (etaf-org-section-commented child)
                           (etaf-org-derive--unnumbered-p
                            (etaf-org-derive--unnumbered-value cprops))))
             (child-path (if path-prefix
                             (format "%s.%d" path-prefix idx)
                           (format "s%d" idx))))
        (unless skip-num (cl-incf num-idx))
        (etaf-org-derive--walk-section
         state child child-path ancestor-tags
         (append counters (list (max 1 num-idx))))))))

(defun etaf-org-derive (document &optional today)
  "Run the document-wide derivation pass over DOCUMENT for date TODAY.
Populates `:outline', `:named-blocks', `:counts', `:tables-index',
`:listings-index', section IDs, section numbers, inherited tags, overdue
flags, and table/equation numbers.  Returns DOCUMENT."
  (let* ((opts (plist-get document :options))
         (num-opt (plist-get opts :num))
         (state (etaf-org-derive--state-create
                 :document document
                 :today-days (etaf-org-derive--today-days today)
                 :num-limit (if (integerp num-opt) num-opt 8)
                 :exclude-tags (plist-get document :exclude-tags)
                 :named-blocks (make-hash-table :test #'equal)
                 :section-by-id (make-hash-table :test #'equal))))
    (etaf-org-derive--walk-blocks state (plist-get document :preamble) nil)
    (etaf-org-derive--walk-children
     state (plist-get document :sections) nil (plist-get document :filetags) nil)
    (setq document (plist-put document :outline
                              (nreverse (etaf-org-derive--state-outline state))))
    (setq document (plist-put document :named-blocks
                              (etaf-org-derive--state-named-blocks state)))
    (setq document (plist-put document :section-by-id
                              (etaf-org-derive--state-section-by-id state)))
    (setq document (plist-put document :tables-index
                              (nreverse (etaf-org-derive--state-tables-index state))))
    (setq document (plist-put document :listings-index
                              (nreverse (etaf-org-derive--state-listings-index state))))
    (setq document (plist-put document :counts
                              (list :todo (etaf-org-derive--state-todo-count state)
                                    :done (etaf-org-derive--state-done-count state)
                                    :deadline (etaf-org-derive--state-deadline-count state)
                                    :overdue (etaf-org-derive--state-overdue-count state)
                                    :clock-minutes (etaf-org-derive--state-clock-minutes state))))
    document))

(provide 'etaf-org-derive)
;;; etaf-org-derive.el ends here
