;;; etaf-doc-frontmatter.el --- Canonical order-preserving YAML frontmatter -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Order-preserving YAML frontmatter splitter, typed parser, patcher and
;; serializer shared across ETAF document applications (`etaf-doc', `etaf-md',
;; `etaf-web', `zettel', `tabella').
;;
;; Type mapping:
;; - YAML `true' -> `t'
;; - YAML `false' -> `:false'
;; - YAML `null' / `~' / empty -> `nil'
;; - Integers and floats -> Emacs numbers (ISO dates stay strings)
;; - Inline `[a, b]' and block `- item' lists -> proper lists
;; - Single-quoted, double-quoted and unquoted scalars -> strings

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defconst etaf-doc-frontmatter--key-re
  "\\`\\([A-Za-z0-9_.-]+\\):\\(?:[ \t]*\\(.*\\)\\)?\\'"
  "Regexp matching a top-level YAML frontmatter key-value line.")

(defconst etaf-doc-frontmatter--block-item-re
  "\\`[ \t]+-[ \t]+\\(.*\\)\\'"
  "Regexp matching an indented YAML block-sequence item line.")

(defconst etaf-doc-frontmatter--empty-block-item-re
  "\\`[ \t]+-[ \t]*\\'"
  "Regexp matching an empty indented YAML block-sequence item line.")

(defun etaf-doc-frontmatter--strip-comment (raw)
  "Strip trailing YAML `# comment' outside quotes from RAW."
  (let ((len (length raw))
        (i 0)
        (quote nil)
        (cut nil))
    (while (and (< i len) (null cut))
      (let ((ch (aref raw i)))
        (cond
         (quote
          (cond
           ((and (eq quote ?\") (eq ch ?\\) (< (1+ i) len))
            (setq i (1+ i)))
           ((and (eq quote ?') (eq ch ?') (< (1+ i) len)
                 (eq (aref raw (1+ i)) ?'))
            (setq i (1+ i)))
           ((eq ch quote)
            (setq quote nil))))
         ((or (eq ch ?\") (eq ch ?'))
          (setq quote ch))
         ((and (eq ch ?#)
               (or (= i 0) (memq (aref raw (1- i)) '(?\s ?\t))))
          (setq cut i))))
      (setq i (1+ i)))
    (string-trim (if cut (substring raw 0 cut) raw))))

(defun etaf-doc-frontmatter--decode-double (inner)
  "Decode backslash escape sequences inside double-quoted YAML INNER."
  (let ((len (length inner))
        (i 0)
        (out nil))
    (while (< i len)
      (let ((ch (aref inner i)))
        (if (and (eq ch ?\\) (< (1+ i) len))
            (let ((next (aref inner (1+ i))))
              (push (pcase next
                      (?n ?\n)
                      (?r ?\r)
                      (?t ?\t)
                      (?\" ?\")
                      (?\\ ?\\)
                      (?/ ?/)
                      (_ next))
                    out)
              (setq i (+ i 2)))
          (push ch out)
          (setq i (1+ i)))))
    (apply #'string (nreverse out))))

(defun etaf-doc-frontmatter--split-flow-items (inner)
  "Split comma-separated YAML flow-list INNER respecting quotes and brackets."
  (let ((len (length inner))
        (i 0)
        (start 0)
        (quote nil)
        (depth 0)
        (items nil))
    (while (< i len)
      (let ((ch (aref inner i)))
        (cond
         (quote
          (cond
           ((and (eq quote ?\") (eq ch ?\\) (< (1+ i) len))
            (setq i (1+ i)))
           ((and (eq quote ?') (eq ch ?') (< (1+ i) len)
                 (eq (aref inner (1+ i)) ?'))
            (setq i (1+ i)))
           ((eq ch quote)
            (setq quote nil))))
         ((or (eq ch ?\") (eq ch ?'))
          (setq quote ch))
         ((memq ch '(?\[ ?\{))
          (setq depth (1+ depth)))
         ((memq ch '(?\] ?\}))
          (setq depth (max 0 (1- depth))))
         ((and (eq ch ?,) (= depth 0))
          (let ((part (string-trim (substring inner start i))))
            (unless (string-empty-p part)
              (push part items)))
          (setq start (1+ i)))))
      (setq i (1+ i)))
    (let ((tail (string-trim (substring inner start))))
      (unless (string-empty-p tail)
        (push tail items)))
    (nreverse items)))

(defun etaf-doc-frontmatter--parse-scalar (raw)
  "Parse RAW YAML scalar or inline list string into a typed Elisp value."
  (let ((s (etaf-doc-frontmatter--strip-comment (or raw ""))))
    (cond
     ((string-empty-p s) nil)
     ((and (>= (length s) 2)
           (eq (aref s 0) ?\")
           (eq (aref s (1- (length s))) ?\"))
      (etaf-doc-frontmatter--decode-double (substring s 1 -1)))
     ((and (>= (length s) 2)
           (eq (aref s 0) ?')
           (eq (aref s (1- (length s))) ?'))
      (string-replace "''" "'" (substring s 1 -1)))
     ((and (>= (length s) 2)
           (eq (aref s 0) ?\[)
           (eq (aref s (1- (length s))) ?\]))
      (let ((inner (string-trim (substring s 1 -1))))
        (unless (string-empty-p inner)
          (mapcar #'etaf-doc-frontmatter--parse-scalar
                  (etaf-doc-frontmatter--split-flow-items inner)))))
     ((member s '("true" "True" "TRUE")) t)
     ((member s '("false" "False" "FALSE")) :false)
     ((member s '("null" "Null" "NULL" "~")) nil)
     ((string-match-p "\\`-?\\(?:0\\|[1-9][0-9]*\\)\\(?:\\.[0-9]+\\)?\\'" s)
      (string-to-number s))
     (t s))))

(defun etaf-doc-frontmatter--fence-end (text)
  "Find opening and closing fence offsets in TEXT.
Returns `(FM-START FM-END BODY-START)' or nil if TEXT has no frontmatter."
  (let* ((len (length text))
         (start (if (and (> len 0) (eq (aref text 0) ?\ufeff)) 1 0)))
    (when (string-match "\\`---[ \t]*\\(?:\r?\n\\)" (substring text start))
      (let* ((fm-start (+ start (match-end 0)))
             (pos fm-start)
             (found nil))
        (while (and (<= pos len) (null found))
          (let* ((nl (string-search "\n" text pos))
                 (line-end (or nl len))
                 (cr-end (if (and (> line-end pos)
                                  (eq (aref text (1- line-end)) ?\r))
                             (1- line-end)
                           line-end))
                 (line (string-trim (substring text pos cr-end))))
            (if (member line '("---" "..."))
                (let ((fm-end (if (and (> pos fm-start)
                                       (eq (aref text (1- pos)) ?\n))
                                  (if (and (> (1- pos) fm-start)
                                           (eq (aref text (- pos 2)) ?\r))
                                      (- pos 2)
                                    (1- pos))
                                pos))
                      (body-start (if nl (1+ nl) len)))
                  (setq found (list fm-start fm-end body-start)))
              (setq pos (if nl (1+ nl) (1+ len))))))
        found))))

(defun etaf-doc-frontmatter-split (text)
  "Split YAML frontmatter from TEXT.
Return plist `(:frontmatter RAW :body BODY :bounds (START . END)
:raw-header HEADER)' when TEXT begins with a valid `---' frontmatter block,
or nil when no frontmatter is present."
  (when (stringp text)
    (when-let* ((offsets (etaf-doc-frontmatter--fence-end text)))
      (pcase-let ((`(,fm-start ,fm-end ,body-start) offsets))
        (list :frontmatter (substring text fm-start fm-end)
              :body (substring text body-start)
              :bounds (cons 0 body-start)
              :raw-header (substring text 0 body-start))))))

(defun etaf-doc-frontmatter--block-item-line-p (line)
  "Return non-nil when LINE is a YAML block sequence item."
  (or (string-match-p etaf-doc-frontmatter--block-item-re line)
      (string-match-p etaf-doc-frontmatter--empty-block-item-re line)))

(defun etaf-doc-frontmatter--take-block-list (rest base-offset)
  "Consume leading block-sequence lines from REST starting at BASE-OFFSET.
Return `(ITEMS SPAN . REMAINING)'."
  (let ((items nil)
        (first-beg nil)
        (last-end nil))
    (while (and rest (etaf-doc-frontmatter--block-item-line-p (cdar rest)))
      (let* ((ic (pop rest))
             (ipos (car ic))
             (iline (cdr ic)))
        (if (string-match etaf-doc-frontmatter--block-item-re iline)
            (let ((ibeg (+ base-offset ipos (match-beginning 1)))
                  (iend (+ base-offset ipos (match-end 1))))
              (unless first-beg (setq first-beg ibeg))
              (setq last-end iend)
              (push (etaf-doc-frontmatter--parse-scalar (match-string 1 iline))
                    items))
          (push nil items))))
    (cons (nreverse items)
          (cons (and first-beg last-end (cons first-beg last-end))
                rest))))

(defun etaf-doc-frontmatter--scalar-span (raw-val trimmed vbeg)
  "Compute `(BEG . END)' value span for RAW-VAL/TRIMMED starting at VBEG."
  (ignore raw-val)
  (let ((unq-off (if (and (>= (length trimmed) 2)
                          (memq (aref trimmed 0) '(?\" ?'))
                          (eq (aref trimmed (1- (length trimmed)))
                              (aref trimmed 0)))
                     1 0)))
    (cons (+ vbeg unq-off)
          (+ vbeg (max unq-off (- (length trimmed) unq-off))))))

(defun etaf-doc-frontmatter--split-indexed-lines (raw)
  "Return list of `(OFFSET . LINE)' pairs for RAW."
  (let ((pos 0)
        (len (length raw))
        (lines nil))
    (while (<= pos len)
      (let* ((nl (string-search "\n" raw pos))
             (line-end (or nl len))
             (cr-end (if (and (> line-end pos)
                              (eq (aref raw (1- line-end)) ?\r))
                         (1- line-end)
                       line-end)))
        (push (cons pos (substring raw pos cr-end)) lines)
        (setq pos (if nl (1+ nl) (1+ len)))))
    (nreverse lines)))

(defun etaf-doc-frontmatter--parse-lines-with-spans (raw base-offset)
  "Parse RAW YAML lines starting at BASE-OFFSET.
Returns `(ENTRIES . SPANS)' where ENTRIES is `((KEY . VAL) ...)' and SPANS
is `((KEY . (BEG . END)) ...)' pointing to each key's value text."
  (let ((entries nil)
        (spans nil)
        (rest (etaf-doc-frontmatter--split-indexed-lines raw)))
    (while rest
      (let* ((cell (pop rest))
             (lpos (car cell))
             (line (cdr cell)))
        (when (and (not (string-blank-p line))
                   (not (string-prefix-p "#" (string-trim-left line)))
                   (string-match etaf-doc-frontmatter--key-re line))
          (let* ((key (match-string 1 line))
                 (raw-val (or (match-string 2 line) ""))
                 (val-col (or (match-beginning 2) (length line)))
                 (trimmed (etaf-doc-frontmatter--strip-comment raw-val)))
            (if (and (string-empty-p trimmed)
                     rest
                     (etaf-doc-frontmatter--block-item-line-p (cdar rest)))
                (let ((taken (etaf-doc-frontmatter--take-block-list
                              rest base-offset)))
                  (push (cons key (car taken)) entries)
                  (when (cadr taken)
                    (push (cons key (cadr taken)) spans))
                  (setq rest (cddr taken)))
              (push (cons key (etaf-doc-frontmatter--parse-scalar raw-val)) entries)
              (push (cons key (etaf-doc-frontmatter--scalar-span
                               raw-val trimmed (+ base-offset lpos val-col)))
                    spans))))))
    (cons (nreverse entries) (nreverse spans))))

(defun etaf-doc-frontmatter--parse-with-spans (text)
  "Return plist of `:entries', `:spans', `:body' and `:bounds' for TEXT."
  (when (stringp text)
    (when-let* ((offsets (etaf-doc-frontmatter--fence-end text)))
      (pcase-let* ((`(,fm-start ,fm-end ,body-start) offsets)
                   (raw (substring text fm-start fm-end))
                   (parsed (etaf-doc-frontmatter--parse-lines-with-spans raw fm-start)))
        (list :entries (car parsed)
              :spans (cdr parsed)
              :body (substring text body-start)
              :bounds (cons 0 body-start))))))

(defun etaf-doc-frontmatter-parse (text)
  "Parse YAML frontmatter of TEXT into an ordered alist `((KEY . VAL) ...)'.
Returns nil when TEXT has no frontmatter block.  Key order is preserved.
YAML `true' parses as `t', `false' as `:false', `null'/`~'/empty as `nil',
numbers as numbers, inline/block lists as proper lists, and strings as strings."
  (when-let* ((parsed (etaf-doc-frontmatter--parse-with-spans text)))
    (plist-get parsed :entries)))

(defun etaf-doc-frontmatter--needs-quote-p (str)
  "Return non-nil when YAML scalar string STR should be double-quoted."
  (or (string-empty-p str)
      (string-match-p "\\`[ \t]\\|[ \t]\\'" str)
      (string-match-p "[\n\r\t]" str)
      (string-match-p "\\`[-?:,\\[\\]{}#&*!|>%@'\"`]" str)
      (string-match-p ": \\|:\\'\\|[ \t]#" str)
      (member str '("true" "True" "TRUE" "false" "False" "FALSE"
                    "null" "Null" "NULL" "~"))
      (string-match-p "\\`-?\\(?:0\\|[1-9][0-9]*\\)\\(?:\\.[0-9]+\\)?\\'" str)))

(defun etaf-doc-frontmatter--quote-string (str)
  "Double-quote STR for YAML output."
  (let ((len (length str))
        (i 0)
        (out (list ?\")))
    (while (< i len)
      (let ((ch (aref str i)))
        (pcase ch
          (?\\ (push ?\\ out) (push ?\\ out))
          (?\" (push ?\\ out) (push ?\" out))
          (?\n (push ?\\ out) (push ?n out))
          (?\r (push ?\\ out) (push ?r out))
          (?\t (push ?\\ out) (push ?t out))
          (_ (push ch out))))
      (setq i (1+ i)))
    (push ?\" out)
    (apply #'string (nreverse out))))

(defun etaf-doc-frontmatter--format-value (val)
  "Format scalar or list VAL for YAML frontmatter."
  (cond
   ((null val) "null")
   ((eq val t) "true")
   ((eq val :false) "false")
   ((numberp val) (number-to-string val))
   ((listp val)
    (concat "["
            (mapconcat #'etaf-doc-frontmatter--format-flow-item val ", ")
            "]"))
   (t
    (let ((s (if (stringp val) val (format "%s" val))))
      (if (etaf-doc-frontmatter--needs-quote-p s)
          (etaf-doc-frontmatter--quote-string s)
        s)))))

(defun etaf-doc-frontmatter--format-flow-item (val)
  "Format one item VAL inside a YAML inline flow list `[...]'."
  (cond
   ((stringp val)
    (if (or (etaf-doc-frontmatter--needs-quote-p val)
            (string-match-p "[,\\[\\]{}]" val))
        (etaf-doc-frontmatter--quote-string val)
      val))
   (t (etaf-doc-frontmatter--format-value val))))

(defun etaf-doc-frontmatter--format-entry (key val)
  "Format a single frontmatter KEY and VAL as one YAML line."
  (format "%s: %s"
          (if (symbolp key) (symbol-name key) key)
          (etaf-doc-frontmatter--format-value val)))

(defun etaf-doc-frontmatter-serialize (alist)
  "Serialize ordered frontmatter ALIST into a YAML frontmatter block string.
Returns `\"\"' when ALIST is empty, otherwise `\"---\\n...\\n---\\n\"'."
  (if (null alist)
      ""
    (concat "---\n"
            (mapconcat (lambda (pair)
                         (etaf-doc-frontmatter--format-entry (car pair) (cdr pair)))
                       alist "\n")
            "\n---\n")))

(defun etaf-doc-frontmatter--skip-block-items (lines)
  "Drop leading indented YAML block-sequence item lines from LINES."
  (while (and lines
              (or (string-match-p etaf-doc-frontmatter--block-item-re (car lines))
                  (string-match-p etaf-doc-frontmatter--empty-block-item-re (car lines))))
    (setq lines (cdr lines)))
  lines)

(defun etaf-doc-frontmatter--patch-lines (orig-lines updates)
  "Apply UPDATES alist to ORIG-LINES preserving key order and untouched lines.
An entry `(KEY . :delete)' removes KEY and any block-list continuation lines."
  (let ((update-map (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'equal))
        (rest orig-lines)
        (out nil))
    (dolist (pair updates)
      (let ((k (if (symbolp (car pair)) (symbol-name (car pair)) (car pair))))
        (puthash k (cdr pair) update-map)))
    (while rest
      (let ((line (pop rest)))
        (if (and (not (string-blank-p line))
                 (not (string-prefix-p "#" (string-trim-left line)))
                 (string-match etaf-doc-frontmatter--key-re line))
            (let* ((key (match-string 1 line))
                   (raw-val (or (match-string 2 line) ""))
                   (val (gethash key update-map :missing))
                   (had-block-list (string-empty-p
                                    (etaf-doc-frontmatter--strip-comment raw-val))))
              (if (eq val :missing)
                  (push line out)
                (puthash key t seen)
                (when had-block-list
                  (setq rest (etaf-doc-frontmatter--skip-block-items rest)))
                (unless (eq val :delete)
                  (push (etaf-doc-frontmatter--format-entry key val) out))))
          (push line out))))
    (dolist (pair updates)
      (let ((k (if (symbolp (car pair)) (symbol-name (car pair)) (car pair)))
            (v (cdr pair)))
        (when (and (not (gethash k seen))
                   (not (eq v :delete)))
          (puthash k t seen)
          (push (etaf-doc-frontmatter--format-entry k v) out))))
    (nreverse out)))

(defun etaf-doc-frontmatter-patch (text updates)
  "Update, insert or delete frontmatter keys in TEXT according to UPDATES.
UPDATES is an alist of `(KEY . VAL)' pairs.  Setting VAL to `:delete' deletes
KEY.  Preserves existing key order, comments, and formatting of untouched
lines.  When TEXT has no frontmatter and UPDATES adds keys, prepends a new
YAML frontmatter block."
  (let* ((split (etaf-doc-frontmatter-split text))
         (body (if split (plist-get split :body) (or text "")))
         (orig-lines (if split
                         (let ((fm (plist-get split :frontmatter)))
                           (if (string-empty-p fm)
                               nil
                             (split-string fm "\r?\n")))
                       nil))
         (patched (etaf-doc-frontmatter--patch-lines orig-lines updates))
         (has-content (cl-some (lambda (l) (not (string-blank-p l))) patched)))
    (cond
     ((and (null split) (not has-content))
      body)
     ((not has-content)
      body)
     (t
      (concat "---\n"
              (mapconcat #'identity patched "\n")
              "\n---\n"
              body)))))

(provide 'etaf-doc-frontmatter)
;;; etaf-doc-frontmatter.el ends here
