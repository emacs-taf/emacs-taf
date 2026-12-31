;;; etaf-doc-span.el --- Source character-span provenance for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Canonical `:source-span' `(BEG . END)' provenance stamping and O(1) buffer
;; lookup shared by `etaf-doc' renderers and document previews (`etaf-md').
;;
;; Stamping splits 1:1 text runs at whitespace boundaries so every word carries
;; its own `(BEG . END)' cons cell in the `etaf-doc-source-span' text property.
;; Even when Ebox drops a space at a word-wrap boundary, adjacent words keep
;; exact source offsets and reverse-jump lookup stays O(1) without re-parsing
;; the source document.

;;; Code:

(require 'cl-lib)

(cl-pushnew 'etaf-doc-source-span yank-excluded-properties)

(defun etaf-doc-span-propertize (text span)
  "Return a copy of TEXT stamped with `etaf-doc-source-span' from SPAN.
SPAN is `(BEG . END)' in 0-based half-open source character offsets.
When `(- END BEG)' equals `(length TEXT)', splits on whitespace boundaries so
each word and space run carries its exact sub-span across Ebox line wrapping."
  (if (or (not (stringp text)) (string-empty-p text)
          (not (consp span))
          (not (integerp (car span)))
          (not (integerp (cdr span))))
      text
    (let* ((copy (copy-sequence text))
           (len (length copy))
           (beg (car span))
           (end (cdr span)))
      (if (/= (- end beg) len)
          (put-text-property 0 len 'etaf-doc-source-span (cons beg end) copy)
        (let ((i 0))
          (while (< i len)
            (let* ((ws (memq (aref copy i) '(?\s ?\t ?\n)))
                   (j (1+ i)))
              (while (and (< j len)
                          (eq (and (memq (aref copy j) '(?\s ?\t ?\n)) t)
                              (and ws t)))
                (setq j (1+ j)))
              (put-text-property i j 'etaf-doc-source-span
                                 (cons (+ beg i) (+ beg j))
                                 copy)
              (setq i j)))))
      copy)))

(defun etaf-doc-span--count-same-before (pos span)
  "Count characters before POS sharing `eq' `etaf-doc-source-span' SPAN.
Handles the rare case where one unbroken token wraps across a newline."
  (let ((count 0)
        (cur pos)
        (pmin (point-min)))
    (while (> cur pmin)
      (let ((prev-span (get-text-property (1- cur) 'etaf-doc-source-span)))
        (cond
         ((eq prev-span span)
          (setq count (1+ count)
                cur (1- cur)))
         ((null prev-span)
          ;; Skip Ebox padding/newline gap only if the same `eq' span resumes
          ;; on the immediately preceding wrapped line.
          (let ((scan (1- cur))
                (nl-seen 0))
            (while (and (> scan pmin)
                        (null (get-text-property (1- scan) 'etaf-doc-source-span))
                        (<= nl-seen 1))
              (when (eq (char-after (1- scan)) ?\n)
                (setq nl-seen (1+ nl-seen)))
              (setq scan (1- scan)))
            (if (and (> scan pmin)
                     (= nl-seen 1)
                     (eq (get-text-property (1- scan) 'etaf-doc-source-span) span))
                (setq cur scan)
              (setq cur pmin))))
         (t (setq cur pmin)))))
    count))

(defun etaf-doc-span--count-same-after (pos span)
  "Count characters from POS onward sharing `eq' `etaf-doc-source-span' SPAN."
  (let ((count 0)
        (cur pos)
        (pmax (point-max)))
    (while (< cur pmax)
      (let ((cur-span (get-text-property cur 'etaf-doc-source-span)))
        (cond
         ((eq cur-span span)
          (setq count (1+ count)
                cur (1+ cur)))
         ((null cur-span)
          (let ((scan (1+ cur))
                (nl-seen (if (eq (char-after cur) ?\n) 1 0)))
            (while (and (< scan pmax)
                        (null (get-text-property scan 'etaf-doc-source-span))
                        (<= nl-seen 1))
              (when (eq (char-after scan) ?\n)
                (setq nl-seen (1+ nl-seen)))
              (setq scan (1+ scan)))
            (if (and (< scan pmax)
                     (= nl-seen 1)
                     (eq (get-text-property scan 'etaf-doc-source-span) span))
                (setq cur scan)
              (setq cur pmax))))
         (t (setq cur pmax)))))
    count))

(defun etaf-doc-span--offset-at-char (pos after-p)
  "Return 0-based source offset for character at POS (or after POS if AFTER-P)."
  (let ((span (get-text-property pos 'etaf-doc-source-span)))
    (when (and (consp span) (integerp (car span)) (integerp (cdr span)))
      (let* ((beg (car span))
             (end (cdr span))
             (before (etaf-doc-span--count-same-before pos span))
             (after (etaf-doc-span--count-same-after pos span))
             (total (+ before after)))
        (if (= (- end beg) total)
            (min end (+ beg (if after-p (1+ before) before)))
          (if after-p end beg))))))

(defun etaf-doc-span--line-fallback (pos)
  "Search current line around POS for the nearest `etaf-doc-source-span'."
  (let ((bol (line-beginning-position))
        (eol (line-end-position)))
    (or (let ((p pos) (hit nil))
          (while (and (< p eol) (null hit))
            (if (get-text-property p 'etaf-doc-source-span)
                (setq hit (etaf-doc-span--offset-at-char p nil))
              (setq p (next-single-property-change p 'etaf-doc-source-span nil eol))))
          hit)
        (let ((p pos) (hit nil))
          (while (and (> p bol) (null hit))
            (if (get-text-property (1- p) 'etaf-doc-source-span)
                (setq hit (etaf-doc-span--offset-at-char (1- p) t))
              (setq p (previous-single-property-change p 'etaf-doc-source-span nil bol))))
          hit))))

(defun etaf-doc-span-at (buffer pos &optional prefer-before)
  "Return 0-based source character offset for POS in BUFFER, or nil.
Inspects the `etaf-doc-source-span' text property in O(1).  When PREFER-BEFORE
is non-nil (for example after incremental search lands immediately past a
match), prefers the span of `(1- POS)' over the character at POS."
  (when (and (buffer-live-p buffer) (integerp pos))
    (with-current-buffer buffer
      (save-excursion
        (let* ((pmin (point-min))
               (pmax (point-max))
               (p (max pmin (min pmax pos))))
          (goto-char p)
          (cond
           ((and prefer-before
                 (> p pmin)
                 (get-text-property (1- p) 'etaf-doc-source-span))
            (etaf-doc-span--offset-at-char (1- p) t))
           ((and (< p pmax)
                 (get-text-property p 'etaf-doc-source-span))
            (etaf-doc-span--offset-at-char p nil))
           ((and (> p pmin)
                 (get-text-property (1- p) 'etaf-doc-source-span))
            (etaf-doc-span--offset-at-char (1- p) t))
           (t
            (etaf-doc-span--line-fallback p))))))))

(defun etaf-doc-span--shift-pair (pair delta)
  "Return PAIR `(BEG . END)' shifted by DELTA."
  (when (and (consp pair) (integerp (car pair)) (integerp (cdr pair)))
    (cons (+ (car pair) delta) (+ (cdr pair) delta))))

(defun etaf-doc-span--shift-node (node delta)
  "Return copy of AST plist NODE with all source offsets shifted by DELTA."
  (if (not (and (listp node) (keywordp (car node))))
      node
    (let ((copy (copy-sequence node)))
      (when (integerp (plist-get copy :begin))
        (setq copy (plist-put copy :begin (+ (plist-get copy :begin) delta))))
      (when (integerp (plist-get copy :end))
        (setq copy (plist-put copy :end (+ (plist-get copy :end) delta))))
      (when-let* ((sp (plist-get copy :source-span)))
        (setq copy (plist-put copy :source-span
                              (etaf-doc-span--shift-pair sp delta))))
      (when-let* ((lstarts (plist-get copy :code-line-starts)))
        (setq copy (plist-put copy :code-line-starts
                              (mapcar (lambda (o) (+ o delta)) lstarts))))
      (when-let* ((aspans (plist-get copy :attr-spans)))
        (setq copy (plist-put copy :attr-spans
                              (mapcar (lambda (entry)
                                        (cons (car entry)
                                              (etaf-doc-span--shift-pair
                                               (cdr entry) delta)))
                                      aspans))))
      (when-let* ((kids (plist-get copy :children)))
        (setq copy (plist-put copy :children
                              (etaf-doc-span-shift-tree kids delta))))
      (when-let* ((items (plist-get copy :items)))
        (setq copy (plist-put copy :items
                              (etaf-doc-span-shift-tree items delta))))
      (when-let* ((defs (plist-get copy :definitions)))
        (setq copy (plist-put copy :definitions
                              (etaf-doc-span-shift-tree defs delta))))
      (when-let* ((hdr (plist-get copy :header)))
        (setq copy (plist-put copy :header
                              (mapcar (lambda (cell)
                                        (etaf-doc-span-shift-tree cell delta))
                                      hdr))))
      (when-let* ((rows (plist-get copy :rows)))
        (setq copy (plist-put copy :rows
                              (mapcar (lambda (row)
                                        (mapcar (lambda (cell)
                                                  (etaf-doc-span-shift-tree
                                                   cell delta))
                                                row))
                                      rows))))
      copy)))

(defun etaf-doc-span-shift-tree (nodes delta)
  "Return list NODES with all `:begin', `:end' and `:source-span' shifted by DELTA."
  (if (or (null nodes) (zerop delta))
      nodes
    (mapcar (lambda (node) (etaf-doc-span--shift-node node delta)) nodes)))

(provide 'etaf-doc-span)
;;; etaf-doc-span.el ends here
