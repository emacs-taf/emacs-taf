;;; etaf-web-compile-blocks.el --- Block-level HTML to Markdown emission -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Block-level emitters for code blocks, tables, lists, definition lists,
;; details, callouts, figures, and blockquotes in `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-lang)
(require 'etaf-web-compile-sanitize)
(require 'etaf-web-compile-inline)

;;; ---------------------------------------------------------------------------
;;; Block emission: code, tables, lists, dl, details, callouts, figures
;;; ---------------------------------------------------------------------------

(defun etaf-web--raw-code-text (node)
  "Extract literal text from code/pre DOM NODE preserving indentation and lines."
  (cond
   ((stringp node) node)
   ((not (etaf-web--node-p node)) "")
   ((eq (dom-tag node) 'br) "\n")
   ((memq (dom-tag node) '(div p tr))
    (let* ((kids (dom-children node))
           (has-subblock (cl-some (lambda (c)
                                    (and (etaf-web--node-p c)
                                         (memq (dom-tag c) '(div p tr))))
                                  kids))
           (txt (mapconcat #'etaf-web--raw-code-text kids "")))
      (if (or has-subblock (string-suffix-p "\n" txt))
          txt
        (concat txt "\n"))))
   (t (mapconcat #'etaf-web--raw-code-text (dom-children node) ""))))

(defun etaf-web--emit-code-block (pre-node &optional ctx)
  "Emit a fenced code block for `<pre>' DOM PRE-NODE under optional CTX."
  (let* ((code-node (etaf-web--find-first
                     pre-node (lambda (n) (eq (dom-tag n) 'code))))
         (raw (replace-regexp-in-string
               "\r\n?" "\n"
               (etaf-web--raw-code-text (or code-node pre-node))))
         ;; Trim a single leading/trailing newline from pretty-printed HTML.
         (body (replace-regexp-in-string "\\`\n\\|\n\\'" "" raw))
         (lang (if (string-blank-p body)
                   "text"
                 (etaf-web-lang--detect
                  pre-node code-node body
                  (and ctx (etaf-web--ctx-parent-map ctx))
                  (and ctx (etaf-web--ctx-page-lang-prior ctx)))))
         (max-run 2)
         (pos 0))
    (while (string-match "`+" body pos)
      (setq max-run (max max-run (- (match-end 0) (match-beginning 0)))
            pos (match-end 0)))
    (let ((fence (make-string (max 3 (1+ max-run)) ?`)))
      (if (string-blank-p body)
          ""
        (format "%s%s\n%s\n%s" fence lang body fence)))))

(defun etaf-web--collect-cell-parts (cell-node ctx)
  "Collect flattened inline text fragments from table CELL-NODE under CTX."
  (let ((parts nil)
        (inline-buf nil))
    (cl-labels
        ((flush-inlines ()
           (when inline-buf
             (let* ((text (etaf-web--emit-inlines (nreverse inline-buf) ctx))
                    (segs (split-string text "\\\\\n\\|\n" t)))
               (dolist (s segs)
                 (let ((clean (string-trim (etaf-web--collapse-ws s))))
                   (unless (string-empty-p clean)
                     (push clean parts)))))
             (setq inline-buf nil)))
         (collect (children)
           (dolist (child children)
             (cond
              ((and (etaf-web--node-p child)
                    (memq (dom-tag child) '(ul ol)))
               (flush-inlines)
               (dolist (li (dom-children child))
                 (when (and (etaf-web--node-p li) (eq (dom-tag li) 'li))
                   (dolist (p (etaf-web--collect-cell-parts li ctx))
                     (push p parts)))))
              ((and (etaf-web--node-p child)
                    (memq (dom-tag child) etaf-web--block-tags))
               (flush-inlines)
               (dolist (p (etaf-web--collect-cell-parts child ctx))
                 (push p parts)))
              (t (push child inline-buf))))))
      (collect (dom-children cell-node))
      (flush-inlines))
    (nreverse parts)))

(defun etaf-web--compile-table-cell (cell-node ctx)
  "Compile table CELL-NODE to a single pipe-escaped GFM table cell string.
Multiple block children or hard breaks are joined with \"；\"."
  (let ((joined (mapconcat #'identity
                           (etaf-web--collect-cell-parts cell-node ctx)
                           "；")))
    (string-replace "|" "\\|"
                    (string-trim (etaf-web--collapse-ws joined)))))

(defun etaf-web--table-rows (table-node)
  "Return ordered list of `<tr>' DOM nodes inside TABLE-NODE."
  (let ((thead-rows nil)
        (body-rows nil)
        (tfoot-rows nil))
    (dolist (child (dom-children table-node))
      (when (etaf-web--node-p child)
        (pcase (dom-tag child)
          ('thead
           (dolist (tr (dom-children child))
             (when (and (etaf-web--node-p tr) (eq (dom-tag tr) 'tr))
               (push tr thead-rows))))
          ('tbody
           (dolist (tr (dom-children child))
             (when (and (etaf-web--node-p tr) (eq (dom-tag tr) 'tr))
               (push tr body-rows))))
          ('tfoot
           (dolist (tr (dom-children child))
             (when (and (etaf-web--node-p tr) (eq (dom-tag tr) 'tr))
               (push tr tfoot-rows))))
          ('tr (push child body-rows)))))
    (append (nreverse thead-rows) (nreverse body-rows) (nreverse tfoot-rows))))

(defun etaf-web--layout-table-p (table-node trs)
  "Return non-nil when HTML `<table>' TABLE-NODE is a layout container.
Treats `role=presentation|none', tables nesting another `<table>', 1-column
tables without `<th>', single-row headerless tables, and headerless tables
containing long essays or block structures (`<pre>', `<blockquote>', `h1'-`h3')
as layout wrappers rather than GFM data tables."
  (let* ((role (downcase (string-trim (or (etaf-web--attr table-node 'role) ""))))
         (has-thead (cl-some (lambda (c)
                               (and (etaf-web--node-p c) (eq (dom-tag c) 'thead)))
                             (dom-children table-node)))
         (has-th nil)
         (has-nested-table nil)
         (has-prose-block nil)
         (max-cols 0)
         (max-cell-len 0)
         (total-cells 0)
         (empty-cells 0)
         (empty-rows 0))
    (dolist (tr trs)
      (let ((cols 0)
            (row-has-content nil))
        (dolist (cell (dom-children tr))
          (when (and (etaf-web--node-p cell) (memq (dom-tag cell) '(th td)))
            (when (eq (dom-tag cell) 'th) (setq has-th t))
            (let* ((cspan (max 1 (min 32 (string-to-number
                                          (or (etaf-web--attr cell 'colspan) "1")))))
                   (cell-len (length (etaf-web--clean-text cell))))
              (setq total-cells (+ total-cells cspan)
                    cols (+ cols cspan)
                    max-cell-len (max max-cell-len cell-len))
              (if (> cell-len 0)
                  (setq row-has-content t)
                (setq empty-cells (+ empty-cells cspan))))
            (when (etaf-web--find-first
                   cell (lambda (n) (and (not (eq n cell))
                                         (eq (dom-tag n) 'table))))
              (setq has-nested-table t))
            (when (etaf-web--find-first
                   cell (lambda (n) (memq (dom-tag n) '(pre blockquote h1 h2 h3))))
              (setq has-prose-block t))))
        (unless row-has-content
          (setq empty-rows (1+ empty-rows)))
        (setq max-cols (max max-cols cols))))
    (or (member role '("presentation" "none"))
        has-nested-table
        (and (<= max-cols 1) (not has-th))
        (and (not has-th) (not has-thead)
             (or (<= (length trs) 1)
                 (> max-cell-len 400)
                 has-prose-block
                 (and (>= (length trs) 3)
                      (or (>= empty-rows 2)
                          (and (> total-cells 0)
                               (> (/ (float empty-cells) total-cells) 0.45)))))))))

(defun etaf-web--emit-layout-table (trs ctx)
  "Emit rows TRS of a layout `<table>' as regular Markdown blocks under CTX."
  (let ((blocks nil))
    (dolist (tr trs)
      (let ((row-parts nil)
            (has-block nil))
        (dolist (cell (dom-children tr))
          (when (and (etaf-web--node-p cell) (memq (dom-tag cell) '(th td)))
            (let ((rendered (etaf-web--ctx-emit-children
                             (dom-children cell) ctx)))
              (unless (string-empty-p rendered)
                (when (or (string-match-p "\n" rendered)
                          (> (length (etaf-web--clean-text cell)) 120))
                  (setq has-block t))
                (push rendered row-parts)))))
        (setq row-parts (nreverse row-parts))
        (when row-parts
          (push (mapconcat #'identity row-parts (if has-block "\n\n" " "))
                blocks))))
    (mapconcat #'identity (nreverse blocks) "\n\n")))

(defun etaf-web--fill-table-grid (trs ctx)
  "Populate `(GRID ALIGNS MAX-COLS)' for table rows TRS under CTX."
  (let ((grid (make-hash-table :test #'equal))
        (aligns (make-hash-table :test #'eql))
        (max-cols 0))
    (cl-loop
     for tr in trs
     for r from 0
     do
     (let ((c 0))
       (dolist (cell (dom-children tr))
         (when (and (etaf-web--node-p cell) (memq (dom-tag cell) '(th td)))
           (while (gethash (cons r c) grid)
             (setq c (1+ c)))
           (let* ((colspan (max 1 (min 32 (string-to-number
                                           (or (etaf-web--attr cell 'colspan) "1")))))
                  (rowspan (max 1 (min 64 (string-to-number
                                           (or (etaf-web--attr cell 'rowspan) "1")))))
                  (text (etaf-web--compile-table-cell cell ctx))
                  (align (downcase (string-trim (or (etaf-web--attr cell 'align) "")))))
             (dotimes (dr rowspan)
               (dotimes (dc colspan)
                 (puthash (cons (+ r dr) (+ c dc)) text grid)))
             (when (member align '("left" "center" "right"))
               (dotimes (dc colspan)
                 (unless (gethash (+ c dc) aligns)
                   (puthash (+ c dc) align aligns))))
             (setq c (+ c colspan)
                   max-cols (max max-cols c)))))))
    (list grid aligns max-cols)))

(defun etaf-web--format-gfm-table (grid aligns max-cols)
  "Render table GRID with ALIGNS and MAX-COLS into a GFM pipe table string."
  (let* ((total-rows
          (1+ (cl-loop for key being the hash-keys of grid maximize (car key))))
         (cols (number-sequence 0 (1- max-cols)))
         (format-row
          (lambda (r)
            (concat "| "
                    (mapconcat (lambda (c) (or (gethash (cons r c) grid) ""))
                               cols " | ")
                    " |")))
         (sep-row
          (concat "| "
                  (mapconcat
                   (lambda (c)
                     (pcase (gethash c aligns)
                       ("left" ":---")
                       ("center" ":---:")
                       ("right" "---:")
                       (_ "---")))
                   cols " | ")
                  " |"))
         (lines (list (funcall format-row 0) sep-row)))
    (cl-loop for r from 1 below total-rows
             do (setq lines (append lines (list (funcall format-row r)))))
    (mapconcat #'identity lines "\n")))

(defun etaf-web--emit-table (table-node ctx)
  "Compile HTML `<table>' TABLE-NODE into a GFM pipe table under CTX.
Layout tables are unwrapped into normal Markdown blocks; data tables expand
`colspan' and `rowspan' by repeating the cell value."
  (let* ((trs (etaf-web--table-rows table-node))
         (row-count (length trs)))
    (cond
     ((<= row-count 0) nil)
     ((etaf-web--layout-table-p table-node trs)
      (etaf-web--emit-layout-table trs ctx))
     (t
      (pcase-let ((`(,grid ,aligns ,max-cols) (etaf-web--fill-table-grid trs ctx)))
        (when (> max-cols 0)
          (etaf-web--format-gfm-table grid aligns max-cols)))))))

(defun etaf-web--extract-checkbox (children)
  "Check if list item CHILDREN begin with a checkbox `<input>'.
Return `(STATE . REST-CHILDREN)' where STATE is `checked', `unchecked' or nil."
  (let ((trimmed (cl-member-if-not
                  (lambda (c) (and (stringp c) (string-blank-p c)))
                  children)))
    (cond
     ((and trimmed
           (etaf-web--node-p (car trimmed))
           (eq (dom-tag (car trimmed)) 'input)
           (equal (downcase (or (etaf-web--attr (car trimmed) 'type) ""))
                  "checkbox"))
      (cons (if (assq 'checked (dom-attributes (car trimmed)))
                'checked
              'unchecked)
            (cdr trimmed)))
     ((and trimmed
           (etaf-web--node-p (car trimmed))
           (eq (dom-tag (car trimmed)) 'p))
      (let ((inner (etaf-web--extract-checkbox (dom-children (car trimmed)))))
        (if (car inner)
            (cons (car inner)
                  (cons (cons 'p (cons (dom-attributes (car trimmed))
                                       (cdr inner)))
                        (cdr trimmed)))
          (cons nil children))))
     (t (cons nil children)))))

(defun etaf-web--emit-list-item (li-node marker depth ctx)
  "Emit one `<li>' node at nesting DEPTH with MARKER string under CTX."
  (let* ((indent (make-string (* 2 depth) ?\s))
         (check (etaf-web--extract-checkbox (dom-children li-node)))
         (checkbox (pcase (car check)
                     ('checked "[x] ")
                     ('unchecked "[ ] ")
                     (_ "")))
         (children (cdr check))
         (inline-buf nil)
         (blocks nil))
    (cl-labels
        ((flush-inlines ()
           (when inline-buf
             (let ((s (string-trim (etaf-web--emit-inlines (nreverse inline-buf) ctx))))
               (unless (string-empty-p s)
                 (push (cons 'text s) blocks)))
             (setq inline-buf nil))))
      (dolist (child children)
        (cond
         ((and (etaf-web--node-p child) (memq (dom-tag child) '(ul ol)))
          (flush-inlines)
          (let ((sub (etaf-web--emit-list child (1+ depth) ctx)))
            (unless (string-empty-p sub)
              (push (cons 'list sub) blocks))))
         ((and (etaf-web--node-p child)
               (or (memq (dom-tag child) etaf-web--block-tags)
                   (etaf-web--has-block-child-p child)))
          (flush-inlines)
          (let ((blk (etaf-web--ctx-emit-block child ctx)))
            (unless (string-empty-p blk)
              (push (cons 'block blk) blocks))))
         (t (push child inline-buf))))
      (flush-inlines))
    (setq blocks (nreverse blocks))
    (when blocks
      (let* ((prefix (concat indent marker checkbox))
             (cont-indent (make-string (+ (* 2 depth) (length marker)) ?\s))
             (first (car blocks))
             (rest (cdr blocks))
             (lines nil))
        (if (eq (car first) 'list)
            (progn
              (push (string-trim-right prefix) lines)
              (push (cdr first) lines))
          (let ((first-lines (split-string (cdr first) "\n")))
            (push (concat prefix (car first-lines)) lines)
            (dolist (l (cdr first-lines))
              (push (if (string-empty-p l) "" (concat cont-indent l)) lines))))
        (dolist (blk rest)
          (if (eq (car blk) 'list)
              (push (cdr blk) lines)
            (push "" lines)
            (dolist (l (split-string (cdr blk) "\n"))
              (push (if (string-empty-p l) "" (concat cont-indent l)) lines))))
        (mapconcat #'identity (nreverse lines) "\n")))))

(defun etaf-web--emit-list (list-node depth ctx)
  "Emit `<ul>' or `<ol>' LIST-NODE at nesting DEPTH under CTX."
  (let* ((ordered (eq (dom-tag list-node) 'ol))
         (start (if ordered
                    (max 1 (string-to-number
                            (or (etaf-web--attr list-node 'start) "1")))
                  1))
         (index start)
         (items nil))
    (dolist (child (dom-children list-node))
      (when (and (etaf-web--node-p child) (eq (dom-tag child) 'li))
        (let* ((marker (if ordered (format "%d. " index) "- "))
               (rendered (etaf-web--emit-list-item child marker depth ctx)))
          (when (and rendered (not (string-empty-p rendered)))
            (push rendered items)
            (when ordered (setq index (1+ index)))))))
    (mapconcat #'identity (nreverse items) "\n")))

(defun etaf-web--format-dd-body (body)
  "Format definition BODY string with leading `: ' and 2-space continuation."
  (let ((lines (split-string body "\n")))
    (mapconcat #'identity
               (cons (concat ": " (car lines))
                     (mapcar (lambda (l) (if (string-empty-p l) "" (concat "  " l)))
                             (cdr lines)))
               "\n")))

(defun etaf-web--emit-dl (dl-node ctx)
  "Emit `<dl>' DL-NODE as an etaf-dialect definition list under CTX."
  (let ((entries nil)
        (current-term nil)
        (current-defs nil))
    (cl-flet ((flush-entry ()
                (when (and current-term current-defs)
                  (push (concat current-term "\n"
                                (mapconcat #'identity (nreverse current-defs) "\n"))
                        entries))
                (setq current-term nil current-defs nil)))
      (dolist (child (dom-children dl-node))
        (when (etaf-web--node-p child)
          (pcase (dom-tag child)
            ('dt
             (when current-defs (flush-entry))
             (let ((term (string-trim
                          (etaf-web--collapse-ws
                           (etaf-web--emit-inlines (dom-children child) ctx)))))
               (unless (string-empty-p term)
                 (setq current-term term))))
            ('dd
             (let ((body (etaf-web--ctx-emit-children (dom-children child) ctx)))
               (unless (string-empty-p body)
                 (push (etaf-web--format-dd-body body) current-defs))))
            ('div
             (let ((sub (etaf-web--emit-dl child ctx)))
               (unless (string-empty-p sub)
                 (flush-entry)
                 (push sub entries)))))))
      (flush-entry))
    (mapconcat #'identity (nreverse entries) "\n\n")))

(defun etaf-web--emit-heading-text (children ctx)
  "Compile heading inline CHILDREN under CTX into single-line Markdown text.
Unwraps same-page `#anchor' wrappers and turns `<br>' into spaces so headings
never carry literal backslashes or self-referential anchor links."
  (let ((saved (etaf-web--ctx-in-heading ctx))
        (raw nil))
    (setf (etaf-web--ctx-in-heading ctx) t)
    (unwind-protect
        (setq raw (etaf-web--emit-inlines children ctx))
      (setf (etaf-web--ctx-in-heading ctx) saved))
    (string-trim (etaf-web--collapse-ws raw))))

(defun etaf-web--details-unwrap-p (open-p summary-node body-children)
  "Return non-nil when an open `<details>' acts as a document chapter/section.
Closed disclosures and short single-topic open `<details>' stay as
`:::details' containers; open `<details>' whose `<summary>' contains a
heading or whose body holds headings, multiple substantive blocks (`>= 4')
or substantial prose (`> 600' chars) unwrap into normal top-level headings
and blocks so full article sections never sit inside tall vertical frames."
  (when open-p
    (let ((summary-has-heading
           (and summary-node
                (etaf-web--find-first
                 summary-node
                 (lambda (n) (memq (dom-tag n) '(h1 h2 h3 h4 h5 h6))))))
          (body-has-heading
           (cl-some (lambda (c)
                      (etaf-web--find-first
                       c (lambda (n) (memq (dom-tag n) '(h1 h2 h3 h4 h5 h6)))))
                    body-children)))
      (or summary-has-heading
          body-has-heading
          (let ((block-count 0)
                (plain-len 0))
            (dolist (c body-children)
              (setq plain-len (+ plain-len (length (etaf-web--clean-text c))))
              (setq block-count
                    (+ block-count
                       (length (etaf-web--find-all
                                c (lambda (n)
                                    (memq (dom-tag n)
                                          '(p pre ul ol table blockquote
                                              figure dl details))))))))
            (or (>= block-count 4) (> plain-len 600)))))))

(defun etaf-web--details-heading-level (summary-node body-children)
  "Return Markdown heading level (2..6) for an unwrapped `<details open>'."
  (let* ((sum-h (and summary-node
                     (etaf-web--find-first
                      summary-node
                      (lambda (n) (memq (dom-tag n) '(h1 h2 h3 h4 h5 h6))))))
         (base (if sum-h
                   (max 2 (string-to-number (substring (symbol-name (dom-tag sum-h)) 1)))
                 2))
         (body-min nil))
    (dolist (c body-children)
      (dolist (h (etaf-web--find-all
                  c (lambda (n) (memq (dom-tag n) '(h1 h2 h3 h4 h5 h6)))))
        (let ((lvl (max 2 (string-to-number (substring (symbol-name (dom-tag h)) 1)))))
          (when (or (null body-min) (< lvl body-min))
            (setq body-min lvl)))))
    (if (and body-min (<= body-min base))
        (max 2 (1- body-min))
      base)))

(defun etaf-web--emit-details (node ctx)
  "Emit `<details>' DOM NODE under CTX as a section or `:::details' container."
  (let* ((open-p (and (assq 'open (dom-attributes node))
                      (not (equal (downcase (or (etaf-web--attr node 'open) ""))
                                  "false"))))
         (summary-node nil)
         (rest-children nil))
    (dolist (child (dom-children node))
      (if (and (null summary-node)
               (etaf-web--node-p child)
               (eq (dom-tag child) 'summary))
          (setq summary-node child)
        (push child rest-children)))
    (setq rest-children (nreverse rest-children))
    (if (etaf-web--details-unwrap-p open-p summary-node rest-children)
        (let* ((level (etaf-web--details-heading-level summary-node rest-children))
               (heading (and summary-node
                             (etaf-web--emit-heading-text
                              (dom-children summary-node) ctx)))
               (body (etaf-web--ctx-emit-children rest-children ctx))
               (head-line (when (and heading (not (string-empty-p heading)))
                            (concat (make-string level ?#) " " heading))))
          (cond
           ((and head-line (not (string-empty-p body)))
            (concat head-line "\n\n" body))
           (head-line head-line)
           (t body)))
      (let* ((title (and summary-node
                         (etaf-web--sanitize-attr-value
                          (etaf-web--clean-text summary-node))))
             (body (etaf-web--ctx-emit-children rest-children ctx))
             (attrs (concat (when (and title (not (string-empty-p title)))
                              (format "title=\"%s\" " title))
                            (format "open=%s" (if open-p "true" "false")))))
        (if (string-empty-p body)
            (format ":::details {%s}\n:::" attrs)
          (format ":::details {%s}\n%s\n:::" attrs body))))))

(defun etaf-web--callout-title-node-p (node)
  "Return non-nil when DOM NODE is an explicit title inside a callout."
  (when (etaf-web--node-p node)
    (let ((classes (etaf-web--class-list node)))
      (or (cl-some (lambda (c)
                     (string-match-p "title\\|heading\\|header\\|label" c))
                   classes)
          (memq (dom-tag node) '(h3 h4 h5 h6))))))

(defun etaf-web--emit-callout (node kind ctx)
  "Emit DOM NODE as a `:::KIND' callout container under CTX."
  (let* ((children (cl-remove-if
                    (lambda (c) (and (stringp c) (string-blank-p c)))
                    (dom-children node)))
         (first (car children))
         (title nil)
         (body-nodes children))
    (when (and first (etaf-web--callout-title-node-p first) (> (length children) 1))
      (setq title (etaf-web--sanitize-attr-value (etaf-web--clean-text first))
            body-nodes (cdr children)))
    (let ((body (etaf-web--ctx-emit-children body-nodes ctx)))
      (unless (string-empty-p body)
        (if (and title (not (string-empty-p title)))
            (format ":::%s {title=\"%s\"}\n%s\n:::" kind title body)
          (format ":::%s\n%s\n:::" kind body))))))

(defun etaf-web--emit-figure (node ctx)
  "Emit `<figure>' DOM NODE.
For an image figure with `<figcaption>', uses the caption's plain text as the
image alt text without emitting an extra caption paragraph."
  (let ((caption-node nil)
        (content-nodes nil))
    (dolist (child (dom-children node))
      (if (and (etaf-web--node-p child) (eq (dom-tag child) 'figcaption))
          (setq caption-node child)
        (push child content-nodes)))
    (setq content-nodes (nreverse content-nodes))
    (let* ((caption-text (and caption-node (etaf-web--clean-text caption-node)))
           (has-caption (and caption-text (not (string-empty-p caption-text))))
           (media-node (cl-find-if
                        (lambda (n)
                          (and (etaf-web--node-p n)
                               (memq (dom-tag n) '(img picture))))
                        content-nodes))
           (nested-img (or media-node
                           (etaf-web--find-first
                            node (lambda (n) (memq (dom-tag n) '(picture img))))))
           (is-img-figure (and nested-img
                               (not (etaf-web--find-first
                                     node (lambda (n) (memq (dom-tag n) '(pre table))))))))
      (if is-img-figure
          (when-let* ((info (etaf-web--extract-img-info nested-img ctx)))
            (etaf-web--format-block-img info (when has-caption caption-text)))
        (let ((parts nil)
              (rendered (etaf-web--ctx-emit-children content-nodes ctx)))
          (unless (string-empty-p rendered)
            (push rendered parts))
          (when has-caption
            (let ((inline-cap (string-trim
                               (etaf-web--emit-inlines (dom-children caption-node) ctx))))
              (unless (string-empty-p inline-cap)
                (push (etaf-web--wrap-inline "*" inline-cap) parts))))
          (mapconcat #'identity (nreverse parts) "\n\n"))))))

(defun etaf-web--emit-blockquote (node ctx)
  "Emit `<blockquote>' DOM NODE under CTX."
  (let ((body (etaf-web--ctx-emit-children (dom-children node) ctx)))
    (unless (string-empty-p body)
      (mapconcat (lambda (line)
                   (if (string-empty-p line) ">" (concat "> " line)))
                 (split-string body "\n")
                 "\n"))))


(provide 'etaf-web-compile-blocks)
;;; etaf-web-compile-blocks.el ends here
