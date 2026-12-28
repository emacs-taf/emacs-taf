;;; etaf-doc-markdown-parse.el --- Markdown block parser & document assembly -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Block-level Markdown parser and document assembly for `etaf-doc'.
;; Delegates YAML frontmatter to `etaf-doc-frontmatter', syntax tables to
;; `etaf-doc-markdown-syntax', and inline parsing to `etaf-doc-markdown-inline'.
;; Top-level blocks carry `:begin' and `:end', code blocks carry
;; `:code-line-starts', and parsed inlines carry `:source-span (BEG . END)'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc-frontmatter)
(require 'etaf-doc-markdown-syntax)
(require 'etaf-doc-markdown-inline)

(defconst etaf-doc-markdown-block-extensions
  '((definition-list etaf-doc-markdown--definition-list-at)
    (math etaf-doc-markdown--math-block-at)
    (comment etaf-doc-markdown--comment-block-at))
  "Block syntax this module adds, as (NAME RECOGNIZER).")

(defun etaf-doc-markdown--block-extension (lines)
  "Return (BLOCK . REST) when an enabled extension claims LINES."
  (let (claimed)
    (dolist (entry etaf-doc-markdown-block-extensions)
      (unless claimed
        (when (etaf-doc-markdown-extension-p (car entry))
          (setq claimed (funcall (nth 1 entry) lines)))))
    claimed))

;;; ---------------------------------------------------------------------------
;;; Sub-line offset helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--line-starts (lines shift limit)
  "Return the character offsets where LINES start, plus one past the last line."
  (let ((starts (make-vector (1+ (length lines)) 0))
        (position shift)
        (index 0))
    (dolist (line lines)
      (aset starts index position)
      (setq position (+ position (length line) 1)
            index (1+ index)))
    (aset starts index (min position limit))
    starts))

(defun etaf-doc-markdown--sub-starts (starts start-idx offsets)
  "Build a nested line-start vector from STARTS, START-IDX and char OFFSETS."
  (when starts
    (let* ((n (length offsets))
           (vec (make-vector (1+ n) 0))
           (i 0))
      (dolist (off offsets)
        (let* ((src-idx (min (+ start-idx i) (1- (length starts))))
               (base (aref starts src-idx)))
          (aset vec i (+ base (or off 0))))
        (setq i (1+ i)))
      (aset vec n (aref starts (min (+ start-idx n) (1- (length starts)))))
      vec)))

;;; ---------------------------------------------------------------------------
;;; Block collection helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--collect-indented (lines)
  "Split LINES into leading lines indented by four columns and the rest.
Return `(CONTENT OFFSETS . REST)'."
  (let ((content nil)
        (offsets nil)
        (rest lines))
    (while (and rest
                (or (>= (etaf-doc-markdown--indent (car rest)) 4)
                    (etaf-doc-markdown--blank-line-p (car rest))))
      (if (etaf-doc-markdown--blank-line-p (car rest))
          (progn (push "" content) (push 0 offsets))
        (let ((pair (etaf-doc-markdown--strip-indent-count (car rest) 4)))
          (push (car pair) content)
          (push (cdr pair) offsets)))
      (setq rest (cdr rest)))
    (cons (nreverse content) (cons (nreverse offsets) rest))))

(defun etaf-doc-markdown--collect-quote (lines)
  "Split LINES into blockquote content lines, strip offsets and the rest.
Return `(CONTENT OFFSETS . REST)'."
  (let ((content nil)
        (offsets nil)
        (rest lines)
        (started nil))
    (while (and rest
                (let ((stripped (etaf-doc-markdown--blockquote-strip (car rest))))
                  (cond
                   (stripped
                    (push (car stripped) content)
                    (push (cdr stripped) offsets)
                    (setq rest (cdr rest) started t)
                    t)
                   ((and started (not (etaf-doc-markdown--starts-block-p (car rest))))
                    (push (car rest) content)
                    (push 0 offsets)
                    (setq rest (cdr rest))
                    t)
                   (t nil)))))
    (cons (nreverse content) (cons (nreverse offsets) rest))))

(defun etaf-doc-markdown--same-list-marker-p (line ordered base delimiter)
  "Return non-nil when LINE opens an item of the same list."
  (let ((marker (etaf-doc-markdown--list-marker line)))
    (and marker
         (eq (nth 1 marker) ordered)
         (= (nth 0 marker) base)
         (equal (nth 5 marker) delimiter))))

(defun etaf-doc-markdown--collect-list (lines)
  "Split LINES into one list's items and the rest.
Return `(ORDERED START TIGHT ITEMS . REST)'; each item is
`(FIRST-LINE LINES LINE-OFFSET LINE-CHAR-OFFSETS)'."
  (let* ((first-marker (etaf-doc-markdown--list-marker (car lines)))
         (base (nth 0 first-marker))
         (ordered (nth 1 first-marker))
         (start (nth 2 first-marker))
         (delimiter (nth 5 first-marker))
         (items nil)
         (tight t)
         (rest lines)
         (line-offset 0))
    (while (and rest (etaf-doc-markdown--same-list-marker-p
                      (car rest) ordered base delimiter))
      (let* ((marker (etaf-doc-markdown--list-marker (car rest)))
             (content-indent (nth 3 marker))
             (first-content (nth 4 marker))
             (first-col (nth 6 marker))
             (item-offset line-offset)
             (item-lines (list first-content))
             (item-cols (list first-col)))
        (setq rest (cdr rest)
              line-offset (1+ line-offset))
        (while (and rest
                    (not (etaf-doc-markdown--same-list-marker-p
                          (car rest) ordered base delimiter))
                    (let ((line (car rest)))
                      (cond
                       ((etaf-doc-markdown--blank-line-p line)
                        (when (and (cadr rest)
                                   (or (>= (etaf-doc-markdown--indent (cadr rest))
                                           content-indent)
                                       (etaf-doc-markdown--same-list-marker-p
                                        (cadr rest) ordered base delimiter)))
                          (setq tight nil)
                          (push "" item-lines)
                          (push 0 item-cols)
                          t))
                       ((>= (etaf-doc-markdown--indent line) content-indent)
                        (let ((p (etaf-doc-markdown--strip-indent-count
                                  line content-indent)))
                          (push (car p) item-lines)
                          (push (cdr p) item-cols)
                          t))
                       ((not (etaf-doc-markdown--starts-block-p line))
                        (push line item-lines)
                        (push 0 item-cols)
                        t)
                       (t nil))))
          (setq rest (cdr rest)
                line-offset (1+ line-offset)))
        (push (list first-content (nreverse item-lines)
                    item-offset (nreverse item-cols))
              items)))
    (cons (list ordered start tight (nreverse items)) rest)))

(defun etaf-doc-markdown--strip-task-prefix (paragraph)
  "Extract GFM task marker from PARAGRAPH.
Return `(CHECKED . UPDATED-PARAGRAPH)' when a task marker matches, or nil."
  (let* ((children (plist-get paragraph :children))
         (first (car children))
         (text (and first (eq (plist-get first :type) 'text)
                    (plist-get first :text))))
    (when (and text
               (etaf-doc-markdown--feature-p :task-lists)
               (string-match "\\`\\[\\([ xX]?\\)\\][ \t]+" text))
      (let* ((cut (match-end 0))
             (checked (not (string-empty-p (string-trim (match-string 1 text)))))
             (rest (substring text cut))
             (sp (plist-get first :source-span))
             (next-first
              (unless (string-empty-p rest)
                (let ((copy (plist-put (copy-sequence first) :text rest)))
                  (when (and (consp sp) (<= (+ (car sp) cut) (cdr sp)))
                    (setq copy (plist-put copy :source-span
                                          (cons (+ (car sp) cut) (cdr sp)))))
                  copy))))
        (cons checked
              (plist-put paragraph :children
                         (if next-first
                             (cons next-first (cdr children))
                           (cdr children))))))))

(defun etaf-doc-markdown--parse-list-item (item ordered start &optional starts list-idx)
  "Parse one ITEM of a list, with ORDERED and START for its marker."
  (let* ((body (nth 1 item))
         (line-offset (nth 2 item))
         (cols (nth 3 item))
         (sub-starts (when starts
                       (etaf-doc-markdown--sub-starts
                        starts (+ list-idx line-offset) cols)))
         (blocks (etaf-doc-markdown--parse-blocks body sub-starts t))
         (task-match (and blocks
                          (eq (plist-get (car blocks) :type) 'paragraph)
                          (etaf-doc-markdown--strip-task-prefix (car blocks))))
         (task (and task-match t))
         (checked (and task-match (car task-match))))
    (when task-match
      (setcar blocks (cdr task-match)))
    (list :type 'list-item :checked (if task checked nil) :task task
          :line-offset line-offset
          :start (and ordered start) :children blocks)))

(defun etaf-doc-markdown--normalize-cell-spans (cells aligns)
  "Pad or trim `(TEXT . OFFSET)' CELLS to the column count of ALIGNS."
  (let ((count (length aligns)))
    (append (cl-subseq cells 0 (min count (length cells)))
            (make-list (max 0 (- count (length cells))) (cons "" nil)))))

(defun etaf-doc-markdown--parse-table-cells (cell-spans aligns)
  "Return CELL-SPANS normalized to ALIGNS and parsed into inline nodes."
  (mapcar (lambda (entry)
            (etaf-doc-markdown--parse-inlines (car entry) (cdr entry)))
          (etaf-doc-markdown--normalize-cell-spans cell-spans aligns)))

(defun etaf-doc-markdown--take-table (lines &optional starts start-idx)
  "Parse a table from LINES; return (TABLE . REST)."
  (let* ((aligns (etaf-doc-markdown--table-alignments (cadr lines)))
         (hdr-start (and starts (aref starts start-idx)))
         (header (etaf-doc-markdown--split-table-row-spans (car lines) hdr-start))
         (rest (cddr lines))
         (row-idx (+ (or start-idx 0) 2))
         (rows nil))
    (while (and rest
                (not (etaf-doc-markdown--blank-line-p (car rest)))
                (string-match-p "|" (car rest)))
      (let ((rstart (and starts (< row-idx (length starts)) (aref starts row-idx))))
        (push (etaf-doc-markdown--split-table-row-spans (car rest) rstart) rows))
      (setq rest (cdr rest)
            row-idx (1+ row-idx)))
    (cons (list :type 'table
                :aligns aligns
                :header (etaf-doc-markdown--parse-table-cells header aligns)
                :rows (mapcar (lambda (row)
                                (etaf-doc-markdown--parse-table-cells row aligns))
                              (nreverse rows)))
          rest)))

;;; ---------------------------------------------------------------------------
;;; Block extensions
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--definition-list-at (lines)
  "Return (BLOCK . REST) when LINES open a definition list."
  (let ((term (car lines))
        (rest (cdr lines))
        (term-lines nil)
        (items nil))
    (when (and term rest
               (not (etaf-doc-markdown--blank-line-p term))
               (< (etaf-doc-markdown--indent term) 4)
               (not (etaf-doc-markdown--starts-block-p term))
               (etaf-doc-markdown--definition-marker (car rest)))
      (setq term-lines (list term))
      (while (and rest (etaf-doc-markdown--definition-marker (car rest)))
        (let ((definitions nil))
          (while (and rest (etaf-doc-markdown--definition-marker (car rest)))
            (let* ((marker (etaf-doc-markdown--definition-marker (car rest)))
                   (indent (nth 1 marker))
                   (content (list (car marker))))
              (setq rest (cdr rest))
              (while
                  (and rest
                       (if (etaf-doc-markdown--blank-line-p (car rest))
                           (let ((next (cadr rest)))
                             (and next
                                  (or (etaf-doc-markdown--definition-marker next)
                                      (>= (etaf-doc-markdown--indent next) indent))))
                         (>= (etaf-doc-markdown--indent (car rest)) indent)))
                (push (if (etaf-doc-markdown--blank-line-p (car rest))
                          ""
                        (etaf-doc-markdown--strip-indent (car rest) indent))
                      content)
                (setq rest (cdr rest)))
              (push (list :type 'definition
                          :children (etaf-doc-markdown--parse-blocks
                                     (nreverse content) nil t))
                    definitions)))
          (let ((term-str (string-trim (mapconcat #'identity term-lines "\n"))))
            (push (list :type 'definition-item
                        :term term-str
                        :children (etaf-doc-markdown--parse-inlines term-str)
                        :definitions (nreverse definitions))
                  items)))
        (let ((gap rest))
          (while (and gap (etaf-doc-markdown--blank-line-p (car gap)))
            (setq gap (cdr gap)))
          (when (and gap (etaf-doc-markdown--definition-marker (cadr gap)))
            (setq term-lines (list (car gap))
                  rest (cdr gap)))))
      (cons (list :type 'definition-list :items (nreverse items)) rest))))

(defun etaf-doc-markdown--math-block-at (lines)
  "Return (BLOCK . REST) when LINES open a display formula."
  (let ((line (car lines)))
    (when (etaf-doc-markdown--math-block-start-p line)
      (if (string-match "\\` ? ? ?\\$\\$\\(.*?\\)\\$\\$[ \t]*\\'" line)
          (cons (list :type 'math :display t :text (string-trim (match-string 1 line)))
                (cdr lines))
        (let ((rest (cdr lines))
              (content nil)
              (closed nil))
          (while (and rest (not closed))
            (if (string-match-p "\\` ? ? ?\\$\\$[ \t]*\\'" (car rest))
                (setq closed t)
              (push (car rest) content))
            (setq rest (cdr rest)))
          (when closed
            (cons (list :type 'math :display t
                        :text (string-trim (mapconcat #'identity (nreverse content) "\n")
                                           "\n" "\n"))
                  rest)))))))

(defun etaf-doc-markdown--comment-block-at (lines)
  "Return (BLOCK . REST) when LINES open an Obsidian `%%...%%' block."
  (let ((line (car lines)))
    (when (etaf-doc-markdown--comment-block-start-p line)
      (cond
       ((string-match-p "\\` ? ? ?%%.+%%[ \t]*\\'" line)
        (cons (list :type 'comment :text line) (cdr lines)))
       ((string-match-p "\\` ? ? ?%%[ \t]*\\'" line)
        (let ((rest (cdr lines))
              (closed nil))
          (while (and rest (not closed))
            (when (string-match-p "%%[ \t]*\\'" (car rest))
              (setq closed t))
            (setq rest (cdr rest)))
          (when closed
            (cons (list :type 'comment :text "") rest))))))))

(defun etaf-doc-markdown--collect-annotations (body)
  "Return (LABEL . RAW-BODY) alist of `[+label]:' definitions in BODY."
  (let ((lines (split-string body "\n"))
        (fence nil)
        (result nil))
    (while lines
      (let ((line (car lines)))
        (cond
         ((string-match "\\`[ \t]*\\(`\\{3,\\}\\|~\\{3,\\}\\)" line)
          (let ((marker (match-string 1 line))
                (bare (string-match-p "\\`[ \t]*\\'" (substring line (match-end 0)))))
            (if fence
                (when (and bare
                           (eq (aref fence 0) (aref marker 0))
                           (>= (length marker) (length fence)))
                  (setq fence nil))
              (setq fence marker)))
          (setq lines (cdr lines)))
         (fence (setq lines (cdr lines)))
         ((etaf-doc-markdown--annotation-definition line)
          (let* ((def (etaf-doc-markdown--annotation-definition line))
                 (label (car def))
                 (first (cdr def))
                 (content (if (string-empty-p (string-trim first)) nil (list first)))
                 (rest (cdr lines)))
            (while (and rest
                        (or (and (etaf-doc-markdown--blank-line-p (car rest))
                                 (cadr rest)
                                 (>= (etaf-doc-markdown--indent (cadr rest)) 2))
                            (>= (etaf-doc-markdown--indent (car rest)) 2)))
              (push (if (etaf-doc-markdown--blank-line-p (car rest))
                        ""
                      (etaf-doc-markdown--strip-indent (car rest) 2))
                    content)
              (setq rest (cdr rest)))
            (unless (assoc label result)
              (push (cons label (string-trim (mapconcat #'identity (nreverse content) "\n")))
                    result))
            (setq lines rest)))
         (t (setq lines (cdr lines))))))
    (nreverse result)))

;;; ---------------------------------------------------------------------------
;;; Block parser
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--block-with-range (block starts begin end &optional nested-p)
  "Return BLOCK carrying `:begin' and `:end' when STARTS is non-nil and top-level."
  (if (and starts (not nested-p))
      (append block (list :begin (aref starts begin)
                          :end (aref starts end)))
    block))

(defun etaf-doc-markdown--take-fence (lines starts start)
  "Parse a fenced code block at LINES; return `(BLOCK . REST)'."
  (let* ((fence (etaf-doc-markdown--fence-start (car lines)))
         (char (nth 1 fence))
         (length (nth 2 fence))
         (info (nth 3 fence))
         (rest (cdr lines))
         (content nil)
         (line-starts nil)
         (line-idx (1+ start))
         (closed nil))
    (while (and rest (not closed))
      (if (etaf-doc-markdown--fence-close-p (car rest) char length)
          (setq closed t)
        (push (car rest) content)
        (when (and starts (< line-idx (length starts)))
          (push (aref starts line-idx) line-starts)))
      (setq rest (cdr rest)
            line-idx (1+ line-idx)))
    (cons (append (list :type 'code-block
                        :lang (car (split-string info "[ \t]+" t))
                        :info info
                        :text (mapconcat #'identity (nreverse content) "\n"))
                  (when line-starts
                    (list :code-line-starts (nreverse line-starts))))
          rest)))

(defun etaf-doc-markdown--take-footnote-def (lines starts start)
  "Consume a footnote definition at LINES, recording it in `--footnotes'.
Return remaining REST lines."
  (let* ((info (etaf-doc-markdown--footnote-def-info (car lines)))
         (label (nth 0 info))
         (content-indent 4)
         (rest (cdr lines))
         (content (list (nth 1 info)))
         (offsets (list (nth 2 info))))
    (while (and rest
                (or (etaf-doc-markdown--blank-line-p (car rest))
                    (>= (etaf-doc-markdown--indent (car rest)) content-indent)))
      (if (etaf-doc-markdown--blank-line-p (car rest))
          (progn (push "" content) (push 0 offsets))
        (let ((pair (etaf-doc-markdown--strip-indent-count (car rest) content-indent)))
          (push (car pair) content)
          (push (cdr pair) offsets)))
      (setq rest (cdr rest)))
    (let* ((sub-starts (etaf-doc-markdown--sub-starts starts start (nreverse offsets)))
           (definition-blocks (etaf-doc-markdown--parse-blocks
                               (nreverse content) sub-starts t)))
      (unless (assoc label etaf-doc-markdown--footnotes)
        (setf (alist-get label etaf-doc-markdown--footnotes nil nil #'equal)
              definition-blocks)))
    rest))

(defun etaf-doc-markdown--take-paragraph (lines starts start total nested-p)
  "Parse paragraph, setext heading, or paragraph+definition-list at LINES.
Return `(EMITTED-BLOCKS . REST)' where EMITTED-BLOCKS is in document order."
  (let ((rest (cdr lines))
        (texts (list (car lines))))
    (while (and rest
                (not (etaf-doc-markdown--blank-line-p (car rest)))
                (not (etaf-doc-markdown--starts-block-p (car rest)))
                (not (etaf-doc-markdown--setext-level (car rest))))
      (push (car rest) texts)
      (setq rest (cdr rest)))
    (let* ((ordered (nreverse texts))
           (text (mapconcat #'identity ordered "\n"))
           (base (and starts (aref starts start)))
           (level (and rest (etaf-doc-markdown--setext-level (car rest)))))
      (cond
       (level
        (let* ((trimmed (string-trim text))
               (lead (if (string-match "\\`[ \t\n]*" text) (match-end 0) 0)))
          (cons (list (list :type 'heading
                            :level level
                            :text trimmed
                            :children (etaf-doc-markdown--parse-inlines
                                       trimmed (and base (+ base lead)))))
                (cdr rest))))
       ((and (etaf-doc-markdown-extension-p 'definition-list)
             rest
             (etaf-doc-markdown--definition-marker (car rest)))
        (let* ((term (car (last ordered)))
               (body (butlast ordered))
               (claimed (etaf-doc-markdown--definition-list-at (cons term rest)))
               (out nil))
          (when body
            (let ((before (mapconcat #'identity body "\n")))
              (push (etaf-doc-markdown--block-with-range
                     (list :type 'paragraph
                           :text before
                           :children (etaf-doc-markdown--parse-inlines before base))
                     starts start (+ start (length body)) nested-p)
                    out)))
          (push (etaf-doc-markdown--block-with-range
                 (car claimed) starts
                 (+ start (length body))
                 (- total (length (cdr claimed))) nested-p)
                out)
          (cons (nreverse out) (cdr claimed))))
       (t
        (cons (list (list :type 'paragraph
                          :text text
                          :children (etaf-doc-markdown--parse-inlines text base)))
              rest))))))

(defun etaf-doc-markdown--parse-block-step (lines starts start total nested-p)
  "Parse one block step from LINES; return `(NEW-BLOCKS . REST)'."
  (let ((line (car lines)))
    (cond
     ((etaf-doc-markdown--blank-line-p line)
      (cons nil (cdr lines)))
     ((etaf-doc-markdown--atx-heading-info line)
      (pcase-let* ((`(,level ,text ,col) (etaf-doc-markdown--atx-heading-info line))
                   (base (and starts (+ (aref starts start) col))))
        (cons (list (list :type 'heading :level level :text text
                          :children (etaf-doc-markdown--parse-inlines text base)))
              (cdr lines))))
     ((etaf-doc-markdown--fence-start line)
      (let ((res (etaf-doc-markdown--take-fence lines starts start)))
        (cons (list (car res)) (cdr res))))
     ((etaf-doc-markdown--thematic-break-p line)
      (cons (list (list :type 'thematic-break)) (cdr lines)))
     ((etaf-doc-markdown--blockquote-line line)
      (let* ((col (etaf-doc-markdown--collect-quote lines))
             (sub (etaf-doc-markdown--sub-starts starts start (cadr col))))
        (cons (list (list :type 'blockquote
                          :children (etaf-doc-markdown--parse-blocks
                                     (car col) sub t)))
              (cddr col))))
     ((etaf-doc-markdown--footnote-definition line)
      (cons nil (etaf-doc-markdown--take-footnote-def lines starts start)))
     ((and (etaf-doc-markdown-extension-p 'annotation)
           (etaf-doc-markdown--annotation-definition line))
      (let ((rest (cdr lines)))
        (while (and rest
                    (or (and (etaf-doc-markdown--blank-line-p (car rest))
                             (cadr rest)
                             (>= (etaf-doc-markdown--indent (cadr rest)) 2))
                        (>= (etaf-doc-markdown--indent (car rest)) 2)))
          (setq rest (cdr rest)))
        (cons nil rest)))
     ((etaf-doc-markdown--reference-definition line)
      (let ((def (etaf-doc-markdown--reference-definition line)))
        (setf (gethash (car def) etaf-doc-markdown--refs)
              (cons (nth 1 def) (nth 2 def))))
      (cons nil (cdr lines)))
     ((and (etaf-doc-markdown-extension-p 'abbreviation)
           (etaf-doc-markdown--abbreviation-definition line))
      (cons nil (cdr lines)))
     ((etaf-doc-markdown--html-block-start-p line)
      (let ((rest lines) (content nil)
            (comment (string-prefix-p "<!--" (string-trim line))))
        (while (and rest
                    (not (etaf-doc-markdown--blank-line-p (car rest)))
                    (not (and comment content (string-match-p "-->" (car content)))))
          (push (car rest) content)
          (setq rest (cdr rest)))
        (cons (list (list :type 'html-block
                          :text (mapconcat #'identity (nreverse content) "\n")))
              rest)))
     ((and (>= (etaf-doc-markdown--indent line) 4)
           (not (etaf-doc-markdown--list-marker line)))
      (let* ((col (etaf-doc-markdown--collect-indented lines))
             (clines (car col))
             (offs (cadr col))
             (lstarts (when starts
                        (cl-loop for off in offs for idx from start
                                 when (< idx (length starts))
                                 collect (+ (aref starts idx) off)))))
        (cons (list (append
                     (list :type 'code-block :lang nil :info nil
                           :text (string-trim-right
                                  (mapconcat #'identity clines "\n") "\n"))
                     (when lstarts (list :code-line-starts lstarts))))
              (cddr col))))
     ((etaf-doc-markdown--list-marker line)
      (let* ((col (etaf-doc-markdown--collect-list lines))
             (head (car col)))
        (cons (list (list :type 'list
                          :ordered (nth 0 head)
                          :start (nth 1 head)
                          :tight (nth 2 head)
                          :items (mapcar (lambda (it)
                                           (etaf-doc-markdown--parse-list-item
                                            it (nth 0 head) (nth 1 head)
                                            starts start))
                                         (nth 3 head))))
              (cdr col))))
     ((and (etaf-doc-markdown--feature-p :tables)
           (cdr lines)
           (string-match-p "|" line)
           (etaf-doc-markdown--table-delimiter-p (cadr lines)))
      (let ((tbl (etaf-doc-markdown--take-table lines starts start)))
        (cons (list (car tbl)) (cdr tbl))))
     ((when-let* ((claim (etaf-doc-markdown--block-extension lines)))
        (cons (list (car claim)) (cdr claim))))
     (t
      (etaf-doc-markdown--take-paragraph lines starts start total nested-p)))))

(defun etaf-doc-markdown--parse-blocks (lines &optional starts nested-p)
  "Parse LINES into a list of block nodes.
STARTS is the line-offset vector; top-level calls (NESTED-P nil) attach
`:begin' and `:end', while nested calls keep exact inline `:source-span's
without attaching ranges to nested blocks."
  (let ((blocks nil)
        (index 0)
        (total (length lines)))
    (while lines
      (let* ((start index)
             (step (etaf-doc-markdown--parse-block-step
                    lines starts start total nested-p))
             (emitted (car step)))
        (setq lines (cdr step)
              index (- total (length lines)))
        (dolist (blk emitted)
          (push (if (plist-member blk :begin)
                    blk
                  (etaf-doc-markdown--block-with-range
                   blk starts start index nested-p))
                blocks))))
    (nreverse blocks)))

;;; ---------------------------------------------------------------------------
;;; Document assembly
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--stringify-meta-value (val)
  "Format typed frontmatter VAL as a display string for `:meta'."
  (cond
   ((null val) "")
   ((eq val t) "true")
   ((eq val :false) "false")
   ((stringp val) val)
   ((numberp val) (number-to-string val))
   ((listp val)
    (mapconcat #'etaf-doc-markdown--stringify-meta-value val ", "))
   (t (format "%s" val))))

(defun etaf-doc-markdown--front-matter (text)
  "Strip YAML front matter from TEXT via `etaf-doc-frontmatter'.
Return `(META BODY META-SPANS)' where META is an alist of lowercased keys to
strings, and META-SPANS maps lowercased keys to `(BEG . END)' source spans."
  (if-let* ((parsed (etaf-doc-frontmatter--parse-with-spans text)))
      (let ((meta (mapcar (lambda (pair)
                            (cons (downcase (car pair))
                                  (etaf-doc-markdown--stringify-meta-value (cdr pair))))
                          (plist-get parsed :entries)))
            (spans (mapcar (lambda (pair)
                             (cons (downcase (car pair)) (cdr pair)))
                           (plist-get parsed :spans))))
        (list meta (plist-get parsed :body) spans))
    (list nil text nil)))

(defun etaf-doc-markdown--number-footnotes (blocks)
  "Number footnote references in BLOCKS depth-first.
Return (BLOCKS . ORDER) where ORDER holds labels in first-reference order."
  (let ((order nil))
    (cl-labels
        ((number-inline (node)
           (when (eq (plist-get node :type) 'footnote-ref)
             (let* ((label (plist-get node :label))
                    (existing (cl-position label order :test #'equal))
                    (number (if (numberp existing) (1+ existing) (1+ (length order)))))
               (unless (numberp existing)
                 (setq order (append order (list label))))
               (plist-put node :number number)))
           (dolist (child (plist-get node :children))
             (number-inline child)))
         (number-block (block)
           (pcase (plist-get block :type)
             ((or 'heading 'paragraph)
              (dolist (child (plist-get block :children))
                (number-inline child)))
             ((or 'blockquote 'list-item)
              (number-blocks (plist-get block :children)))
             ('list
              (dolist (item (plist-get block :items))
                (number-blocks (plist-get item :children))))
             ('table
              (dolist (cell (plist-get block :header))
                (dolist (child cell) (number-inline child)))
              (dolist (row (plist-get block :rows))
                (dolist (cell row)
                  (dolist (child cell) (number-inline child)))))))
         (number-blocks (blks)
           (dolist (block blks) (number-block block))))
      (number-blocks blocks))
    (cons blocks order)))

(defun etaf-doc-markdown--outline (blocks)
  "Return the outline of BLOCKS as (LEVEL TEXT ID) lists."
  (let ((outline nil))
    (dolist (block blocks)
      (when (eq (plist-get block :type) 'heading)
        (push (list (plist-get block :level)
                    (string-trim
                     (etaf-doc-markdown--plain-text (plist-get block :children)))
                    (plist-get block :id))
              outline)))
    (nreverse outline)))

(defun etaf-doc-markdown--collect-doc-tables (body)
  "Pre-collect link references, abbreviations and annotations from BODY.
Skips fenced code blocks so definitions inside code never leak globally."
  (let ((refs (make-hash-table :test #'equal))
        (abbrs (make-hash-table :test #'equal))
        (ann-raw (when (etaf-doc-markdown-extension-p 'annotation)
                   (etaf-doc-markdown--collect-annotations body)))
        (anns (make-hash-table :test #'equal))
        (fence-char nil)
        (fence-len 0))
    (dolist (line (split-string body "\n"))
      (cond
       (fence-char
        (when (etaf-doc-markdown--fence-close-p line fence-char fence-len)
          (setq fence-char nil fence-len 0)))
       ((when-let* ((f (etaf-doc-markdown--fence-start line)))
          (setq fence-char (nth 1 f) fence-len (nth 2 f))
          t))
       (t
        (when-let* ((def (etaf-doc-markdown--reference-definition line)))
          (puthash (car def) (cons (nth 1 def) (nth 2 def)) refs))
        (when (etaf-doc-markdown-extension-p 'abbreviation)
          (when-let* ((def (etaf-doc-markdown--abbreviation-definition line)))
            (puthash (car def) (cdr def) abbrs))))))
    (dolist (entry ann-raw)
      (puthash (car entry) (cdr entry) anns))
    (list refs abbrs anns ann-raw)))

(defun etaf-doc-markdown-parse (text &optional flavor)
  "Parse markdown TEXT into a document plist.
FLAVOR selects the dialect: a name from `etaf-doc-markdown-flavors' (`etaf' is
the default), a feature plist overriding it, or nil."
  (let* ((text (replace-regexp-in-string "\r\n?" "\n" text))
         (etaf-doc-markdown--features (etaf-doc-markdown--features-for flavor))
         (front (if (etaf-doc-markdown--feature-p :front-matter)
                    (etaf-doc-markdown--front-matter text)
                  (list nil text nil)))
         (meta (nth 0 front))
         (body (nth 1 front))
         (meta-spans (nth 2 front))
         (tables (etaf-doc-markdown--collect-doc-tables body))
         (etaf-doc-markdown--refs (nth 0 tables))
         (etaf-doc-markdown--abbreviations (nth 1 tables))
         (etaf-doc-markdown--abbr-index
          (when (> (hash-table-count (nth 1 tables)) 0)
            (etaf-doc-markdown--build-abbr-index (nth 1 tables))))
         (etaf-doc-markdown--annotations (nth 2 tables))
         (annotation-raw (nth 3 tables))
         (etaf-doc-markdown--footnotes nil)
         (lines (split-string body "\n"))
         (blocks (etaf-doc-markdown--parse-blocks
                  lines
                  (etaf-doc-markdown--line-starts
                   lines (- (length text) (length body)) (length text))))
         (annotation-alist
          (when annotation-raw
            (let ((etaf-doc-markdown--annotations (make-hash-table :test #'equal)))
              (mapcar (lambda (entry)
                        (cons (car entry)
                              (etaf-doc-markdown--parse-blocks
                               (split-string (cdr entry) "\n") nil t)))
                      annotation-raw)))))
    (let ((seen (make-hash-table :test #'equal)))
      (dolist (block blocks)
        (when (eq (plist-get block :type) 'heading)
          (let* ((base (etaf-doc-markdown--slug
                        (etaf-doc-markdown--plain-text (plist-get block :children))))
                 (count (1+ (or (gethash base seen) 0))))
            (puthash base count seen)
            (plist-put block :id (if (= count 1) base (format "%s-%d" base count)))))))
    (let* ((numbered (etaf-doc-markdown--number-footnotes blocks))
           (ordered (cdr numbered))
           (labels (cl-loop for label in ordered
                            for index from 1
                            collect (cons label index)))
           (footnote-nodes
            (cl-loop for label in ordered
                     append (when-let* ((def (alist-get label etaf-doc-markdown--footnotes
                                                        nil nil #'equal)))
                              (list (list :type 'footnote-def
                                          :label label
                                          :number (cdr (assoc label labels))
                                          :children def))))))
      (append
       (list :meta meta
             :features etaf-doc-markdown--features
             :title (or (cdr (assoc "title" meta))
                        (let ((first-h (cl-find-if
                                        (lambda (b) (eq (plist-get b :type) 'heading))
                                        blocks)))
                          (and first-h (string-trim (plist-get first-h :text)))))
             :children blocks
             :outline (etaf-doc-markdown--outline blocks)
             :footnotes footnote-nodes)
       (when meta-spans (list :meta-spans meta-spans))
       (when annotation-alist (list :annotations annotation-alist))))))

(provide 'etaf-doc-markdown-parse)
;;; etaf-doc-markdown-parse.el ends here
