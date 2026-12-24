;;; etaf-org-parse-directives.el --- Directives, containers, src blocks and dynamic blocks for etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal parser module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-org-node)
(require 'etaf-org-parse-core)
(require 'etaf-org-parse-inlines)
(require 'etaf-org-parse-blocks)

(defconst etaf-org--begin-regexp
  "\\`[ \t]*#\\+\\(BEGIN\\|begin\\)_\\([A-Za-z0-9_-]+\\)\\(?:[ \t]+\\(.*\\)\\)?[ \t]*\\'"
  "A `#+BEGIN_NAME [ARGS]' line.")

(defun etaf-org--find-block-end (ctx index name &optional verbatim)
  "Return the index of the matching `#+END_NAME' after INDEX in CTX.
For non-VERBATIM blocks, counts nested `#+BEGIN_NAME'/`#+END_NAME' depth so
same-name containers like nested `#+begin_card' match accurately."
  (let ((lines (etaf-org-ctx-lines ctx))
        (end (etaf-org-ctx-end ctx))
        (cursor (1+ index))
        (open-re (format "\\`[ \t]*#\\+BEGIN_%s\\(?:[ \t]\\|\\'\\)"
                         (regexp-quote name)))
        (close-re (format "\\`[ \t]*#\\+END_%s[ \t]*\\'"
                          (regexp-quote name)))
        (case-fold-search t)
        (depth 1)
        (found nil))
    (while (and (< cursor end) (not found))
      (let ((cur (aref lines cursor)))
        (cond
         ((and (not verbatim) (string-match-p open-re cur))
          (cl-incf depth))
         ((string-match-p close-re cur)
          (cl-decf depth)
          (when (zerop depth)
            (setq found cursor)))))
      (cl-incf cursor))
    found))

(defun etaf-org--block-content (ctx index end-index begin-indent)
  "Return block content lines between INDEX and END-INDEX stripped by BEGIN-INDENT."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (result nil))
    (cl-loop for cursor from (1+ index) below end-index
             do (push (etaf-org--strip-columns (aref lines cursor) begin-indent)
                      result))
    (nreverse result)))

(defun etaf-org--parse-src-header (argument)
  "Parse `#+begin_src LANG SWITCHES :key val ...' ARGUMENT.
Return plist `(:lang :switches :header-args)'."
  (let* ((str (string-trim (or argument "")))
         (pos 0)
         (len (length str))
         (lang nil)
         (switches nil)
         (header-text ""))
    (when (string-match "\\`\\([^ \t]+\\)" str)
      (setq lang (downcase (match-string 1 str))
            pos (match-end 0)))
    (while (and (< pos len) (memq (aref str pos) '(?\s ?\t)))
      (cl-incf pos))
    ;; Consume switches (`-n', `+n', `-n 20', `-r', `-i', `-k') before `:key'.
    (while (and (< pos len)
                (memq (aref str pos) '(?- ?+)))
      (let ((start pos))
        (while (and (< pos len) (not (memq (aref str pos) '(?\s ?\t))))
          (cl-incf pos))
        (let ((tok (substring str start pos)))
          (push tok switches)
          (while (and (< pos len) (memq (aref str pos) '(?\s ?\t)))
            (cl-incf pos))
          (when (and (member tok '("-n" "+n"))
                     (< pos len)
                     (string-match "\\`\\([0-9]+\\)" (substring str pos)))
            (push (match-string 1 (substring str pos)) switches)
            (setq pos (+ pos (match-end 0)))
            (while (and (< pos len) (memq (aref str pos) '(?\s ?\t)))
              (cl-incf pos))))))
    (when (< pos len)
      (setq header-text (substring str pos)))
    (list :lang (unless (or (null lang) (string-empty-p lang)) lang)
          :switches (string-join (nreverse switches) " ")
          :header-args (car (etaf-org--parse-plist-string header-text)))))

(defun etaf-org--read-results-block (ctx index name)
  "Read `#+RESULTS:' at INDEX with NAME in CTX.
Supports fixed-width, table, list, src/example, drawer and paragraph bodies."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (cursor (1+ index)))
    (while (and (< cursor end) (etaf-org--blank-line-p (aref lines cursor)))
      (cl-incf cursor))
    (if (>= cursor end)
        (cons (list :type 'results :name name :text "") cursor)
      (let ((next-line (aref lines cursor)))
        (cond
         ;; Drawer :RESULTS: ... :END:
         ((string-match-p "\\`[ \t]*:RESULTS:[ \t]*\\'" next-line)
          (let* ((res (etaf-org--read-drawer ctx cursor))
                 (drawer (car res)))
            (cons (list :type 'results :name name
                        :text (or (plist-get drawer :text) ""))
                  (cdr res))))
         ;; Table result
         ((string-match-p "\\`[ \t]*|" next-line)
          (let ((res (etaf-org--read-table ctx cursor)))
            (cons (list :type 'results :name name :body-block (car res))
                  (cdr res))))
         ;; Block result (#+begin_example / #+begin_src / etc.)
         ((string-match-p etaf-org--begin-regexp next-line)
          (let ((res (etaf-org--read-directive ctx cursor)))
            (cons (list :type 'results :name name :body-block (car res))
                  (cdr res))))
         ;; Fixed-width `: ' lines
         ((string-match-p "\\`[ \t]*:" next-line)
          (let ((res (etaf-org--read-fixed-width ctx cursor)))
            (cons (list :type 'results :name name
                        :text (or (plist-get (car res) :text) ""))
                  (cdr res))))
         ;; Lone image/file link result `[[file:...]]'
         ((string-match-p "\\`[ \t]*\\[\\[" next-line)
          (let ((res (etaf-org--read-paragraph ctx cursor)))
            (cons (list :type 'results :name name :body-block (car res))
                  (cdr res))))
         (t
          (cons (list :type 'results :name name :text "") (1+ index))))))))

(defun etaf-org--read-dynamic-block (ctx index name raw-args)
  "Read a `#+BEGIN: NAME RAW-ARGS ... #+END:' dynamic block at INDEX in CTX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (parsed-args (etaf-org--parse-plist-string raw-args))
         (cursor (1+ index))
         (closed nil)
         (content nil)
         (case-fold-search t))
    (while (and (< cursor end) (not closed))
      (if (string-match-p "\\`[ \t]*#\\+END:[ \t]*\\'" (aref lines cursor))
          (setq closed t)
        (push (aref lines cursor) content))
      (cl-incf cursor))
    (setq content (nreverse content))
    (let* ((sub-ctx (copy-etaf-org-ctx ctx))
           (vec (vconcat content))
           (inner-blocks (when content
                           (setf (etaf-org-ctx-lines sub-ctx) vec
                                 (etaf-org-ctx-end sub-ctx) (length vec)
                                 (etaf-org-ctx-line-offset sub-ctx)
                                 (+ (etaf-org-ctx-line-offset ctx) index 1))
                           (etaf-org--ctx-parse-blocks sub-ctx)))
           (known-dblock (or (member name '("clocktable" "columnview"))
                             (and (etaf-org--feature-p ctx :dynamic-widgets)
                                  (etaf-org--definition-by-name name)))))
      (unless known-dblock
        (etaf-org--degrade ctx 'dynamic-block))
      (cons (list :type 'dynamic-block
                  :name name
                  :args raw-args
                  :attrs (car parsed-args)
                  :dup-attrs (cadr parsed-args)
                  :blocks inner-blocks
                  :text (string-join content "\n")
                  :source (mapconcat #'identity
                                     (cl-subseq lines index (min end cursor))
                                     "\n"))
            cursor))))

(defun etaf-org--read-directive (ctx index)
  "Read a `#+` directive or block starting at INDEX in CTX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (line (aref lines index))
         (case-fold-search t))
    (cond
     ;; Container blocks: #+BEGIN_NAME ... #+END_NAME.
     ((string-match etaf-org--begin-regexp line)
      (etaf-org--read-container ctx index
                                (upcase (match-string 2 line))
                                (match-string 3 line)))
     ;; Dynamic block: #+BEGIN: name :args ... #+END:
     ((string-match "\\`[ \t]*#\\+BEGIN:[ \t]*\\([^ \t]+\\)\\(?:[ \t]+\\(.*\\)\\)?\\'" line)
      (etaf-org--read-dynamic-block
       ctx index (downcase (match-string 1 line))
       (string-trim (or (match-string 2 line) ""))))
     ;; Inline TOC directive: #+TOC: headlines 2 | tables | listings
     ((string-match "\\`[ \t]*#\\+TOC:[ \t]*\\(.*\\)\\'" line)
      (let* ((raw (string-trim (match-string 1 line)))
             (parts (split-string raw "[ \t]+" t))
             (kind (downcase (or (car parts) "headlines")))
             (depth (and (nth 1 parts)
                         (string-match-p "\\`[0-9]+\\'" (nth 1 parts))
                         (string-to-number (nth 1 parts)))))
        (cons (list :type 'toc-directive :kind kind :depth depth :raw raw)
              (1+ index))))
     ;; #+PRINT_BIBLIOGRAPHY:
     ((string-match "\\`[ \t]*#\\+PRINT_BIBLIOGRAPHY:[ \t]*\\(.*\\)\\'" line)
      (cons (list :type 'print-bibliography
                  :args (string-trim (match-string 1 line)))
            (1+ index)))
     ((string-match "\\`[ \t]*#\\+TBLFM:[ \t]*\\(.*\\)\\'" line)
      (cons (list :type 'keyword :key "TBLFM" :value (match-string 1 line) :hidden t)
            (1+ index)))
     ((string-match "\\`[ \t]*#\\+CAPTION\\(?:\\[\\([^]]*\\)\\]\\)?:[ \t]*\\(.*\\)\\'" line)
      (cons (list :type 'keyword
                  :key "CAPTION"
                  :short (match-string 1 line)
                  :value (match-string 2 line))
            (1+ index)))
     ((string-match "\\`[ \t]*#\\+\\(NAME\\|ATTR_[A-Za-z0-9_-]+\\):[ \t]*\\(.*\\)\\'"
                    line)
      (cons (list :type 'keyword
                  :key (upcase (match-string 1 line))
                  :value (match-string 2 line))
            (1+ index)))
     ((string-match "\\`[ \t]*#\\+RESULTS\\(?:\\[[^]]*\\]\\)?:[ \t]*\\(.*\\)\\'" line)
      (etaf-org--read-results-block ctx index (string-trim (match-string 1 line))))
     ((string-match "\\`[ \t]*#\\+CALL:[ \t]*\\([^ \t(]+\\)\\(.*\\)\\'" line)
      (cons (list :type 'babel-call
                  :name (match-string 1 line)
                  :args (string-trim (or (match-string 2 line) "")))
            (1+ index)))
     ((string-match "\\`[ \t]*#\\+INCLUDE:[ \t]*\\(\"[^\"]+\"\\|[^ \t]+\\)\\(.*\\)\\'" line)
      (let ((raw-target (or (match-string 1 line) ""))
            (raw-args (or (match-string 2 line) "")))
        (cons (list :type 'include-card
                    :target (string-trim raw-target "\"" "\"")
                    :args (string-trim raw-args))
              (1+ index))))
     ((string-match etaf-org--keyword-line-regexp line)
      (cons (list :type 'keyword
                  :key (upcase (match-string 1 line))
                  :value (string-trim (or (match-string 2 line) ""))
                  :hidden t)
            (1+ index)))
     (t
      (etaf-org--degrade ctx 'directive)
      (cons (list :type 'paragraph :text line
                  :inlines (list (etaf-org--text-node line)))
            (1+ index))))))

(defun etaf-org--split-marker-children (ctx lines allowed-markers base-line)
  "Split LINES of a `:child-syntax markers' container by `#+<marker>:' lines.
Returns `(CHILDREN . ERRORS)'."
  (let ((allowed-names (mapcar (lambda (entry) (downcase (symbol-name (car entry))))
                               allowed-markers))
        (children nil)
        (errors nil)
        (cur-marker nil)
        (cur-attrs nil)
        (cur-line base-line)
        (cur-body nil)
        (line-idx 0)
        (in-code nil))
    (cl-labels
        ((flush-child ()
           (when cur-marker
             (let* ((body-lines (nreverse cur-body))
                    (sub-ctx (copy-etaf-org-ctx ctx))
                    (vec (vconcat body-lines)))
               (setf (etaf-org-ctx-lines sub-ctx) vec
                     (etaf-org-ctx-end sub-ctx) (length vec)
                     (etaf-org-ctx-line-offset sub-ctx) (1+ cur-line))
               (push (etaf-org-node-create
                      :type (intern cur-marker)
                      :attrs cur-attrs
                      :children (etaf-org--ctx-parse-blocks sub-ctx)
                      :line cur-line
                      :source (string-join body-lines "\n"))
                     children))
             (setq cur-marker nil cur-attrs nil cur-body nil))))
      (dolist (line lines)
        (let ((case-fold-search t))
          (cond
           ((string-match-p "\\`[ \t]*#\\+BEGIN_\\(SRC\\|EXAMPLE\\|EXPORT\\|COMMENT\\)" line)
            (setq in-code t)
            (if cur-marker (push line cur-body)
              (push (format "line %d: 第一个子块标记之前不能有正文"
                            (+ base-line line-idx))
                    errors)))
           ((and in-code
                 (string-match-p "\\`[ \t]*#\\+END_\\(SRC\\|EXAMPLE\\|EXPORT\\|COMMENT\\)" line))
            (setq in-code nil)
            (when cur-marker (push line cur-body)))
           ((and (not in-code)
                 (string-match "\\`[ \t]*#\\+\\([A-Za-z][A-Za-z0-9_-]*\\):[ \t]*\\(.*\\)\\'" line)
                 (member (downcase (match-string 1 line)) allowed-names))
            (let* ((mname (downcase (match-string 1 line)))
                   (raw-rest (or (match-string 2 line) "")))
              (flush-child)
              (let* ((rest (string-trim raw-rest))
                     (attrs (cond
                             ((string-empty-p rest) nil)
                             ((string-prefix-p ":" rest)
                              (car (etaf-org--parse-plist-string rest)))
                             (t (list :title rest)))))
                (setq cur-marker mname
                      cur-attrs attrs
                      cur-line (+ base-line line-idx)
                      cur-body nil))))
           ;; Also accept `@marker' as a gentle shorthand when inside markers container
           ((and (not in-code)
                 (string-match "\\`[ \t]*@\\([A-Za-z][A-Za-z0-9_-]*\\)\\(?:[ \t]+\\(.*\\)\\)?\\'" line)
                 (member (downcase (match-string 1 line)) allowed-names))
            (let* ((mname (downcase (match-string 1 line)))
                   (raw-rest (or (match-string 2 line) "")))
              (flush-child)
              (let* ((rest (string-trim raw-rest))
                     (attrs (cond
                             ((string-empty-p rest) nil)
                             ((string-prefix-p ":" rest)
                              (car (etaf-org--parse-plist-string rest)))
                             (t (list :title rest)))))
                (setq cur-marker mname
                      cur-attrs attrs
                      cur-line (+ base-line line-idx)
                      cur-body nil))))
           (t
            (if cur-marker
                (push line cur-body)
              (unless (string-blank-p line)
                (push (format "line %d: 第一个子块标记之前不能有正文"
                              (+ base-line line-idx))
                      errors))))))
        (cl-incf line-idx))
      (flush-child))
    (cons (nreverse children) (nreverse errors))))

(defun etaf-org--unescape-org-lines (lines)
  "Strip Org comma escapes (`^[ \t]*,\\(\\*\\|#\\+\\)') from verbatim LINES."
  (mapcar (lambda (ln)
            (if (string-match "\\`\\([ \t]*\\),\\(\\*\\|#\\+\\)" ln)
                (concat (match-string 1 ln) (substring ln (1+ (match-end 1))))
              ln))
          lines))

(defun etaf-org--read-container (ctx index name argument)
  "Read `#+BEGIN_NAME ARGUMENT ... #+END_NAME' at INDEX in CTX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (verbatim (member name '("SRC" "EXAMPLE" "VERSE" "COMMENT" "EXPORT")))
         (found (etaf-org--find-block-end ctx index name verbatim))
         (end-index (or found end))
         (begin-indent (etaf-org--indent-columns (aref lines index)))
         (raw-content (etaf-org--block-content ctx index end-index begin-indent))
         (content (if (member name '("SRC" "EXAMPLE" "EXPORT"))
                      (etaf-org--unescape-org-lines raw-content)
                    raw-content))
         (next (if found (1+ found) end))
         (text (string-join content "\n"))
         (lno (+ (etaf-org-ctx-line-offset ctx) index))
         (raw-source (mapconcat #'identity
                                (cl-subseq lines index (min end next))
                                "\n")))
    (unless (or found (etaf-org-ctx-live-p ctx))
      (etaf-org--degrade ctx 'unclosed-block))
    (cons
     (pcase name
       ("SRC"
        (let* ((hdr (etaf-org--parse-src-header argument))
               (hargs (plist-get hdr :header-args))
               (exports (let ((ex (plist-get hargs :exports)))
                          (and (stringp ex) (downcase (string-trim ex))))))
          (list :type 'src-block
                :lang (plist-get hdr :lang)
                :switches (plist-get hdr :switches)
                :header-args hargs
                :exports exports
                :text text
                :unclosed (not found))))
       ("EXAMPLE" (list :type 'example-block :text text :unclosed (not found)))
       ("QUOTE" (etaf-org--container-node ctx 'quote-block content nil lno))
       ("VERSE"
        (list :type 'verse-block
              :text text
              :lines (mapcar (lambda (ln)
                               (list :indent (etaf-org--indent-columns ln)
                                     :inlines (etaf-org--parse-inlines
                                               ctx (string-trim-left ln))))
                             content)))
       ("CENTER" (etaf-org--container-node ctx 'center-block content nil lno))
       ("COMMENT" (list :type 'comment-block :text text))
       ("EXPORT" (list :type 'export-block
                       :backend (string-trim (or argument ""))
                       :text text))
       (_
        (let* ((lname (downcase name))
               (parsed-args (etaf-org--parse-plist-string argument))
               (inline-attrs (car parsed-args))
               (dup-attrs (cadr parsed-args))
               (depth (1+ (etaf-org-ctx-nesting-depth ctx)))
               (def-entry (and (etaf-org--feature-p ctx :containers)
                               (etaf-org--definition-by-name lname)))
               (def (cdr def-entry))
               (errors nil))
          (when (> depth etaf-org--max-nesting-depth)
            (etaf-org--degrade ctx 'nesting-depth)
            (push (format "line %d: 第 %d 层嵌套超过上限 %d 层"
                          lno depth etaf-org--max-nesting-depth)
                  errors))
          (dolist (dup dup-attrs)
            (push (format "line %d: %s 的属性 %s 重复声明"
                          lno lname (substring (symbol-name dup) 1))
                  errors))
          (unless (or found (etaf-org-ctx-live-p ctx))
            (push (format "line %d: #+begin_%s 缺少闭合行 #+end_%s"
                          lno lname lname)
                  errors))
          (if (and def (eq (plist-get def :child-syntax) 'markers))
              (let* ((sub-ctx (copy-etaf-org-ctx ctx))
                     (_ (setf (etaf-org-ctx-nesting-depth sub-ctx) depth))
                     (split (etaf-org--split-marker-children
                             sub-ctx content (plist-get def :accepts) (1+ lno)))
                     (all-errs (append (nreverse errors) (cdr split))))
                (list :type 'special-block
                      :name lname
                      :node-type (car def-entry)
                      :inline-attrs inline-attrs
                      :children (car split)
                      :raw-content text
                      :source raw-source
                      :errors all-errs))
            (let* ((sub-ctx (copy-etaf-org-ctx ctx))
                   (_ (setf (etaf-org-ctx-nesting-depth sub-ctx) depth))
                   (node (etaf-org--container-node sub-ctx 'special-block
                                                   content lname lno)))
              (plist-put node :node-type (car def-entry))
              (plist-put node :inline-attrs inline-attrs)
              (plist-put node :raw-content text)
              (plist-put node :source raw-source)
              (plist-put node :errors (nreverse errors))
              node)))))
     next)))

(defun etaf-org--container-node (ctx type lines &optional name base-line)
  "Return a container block of TYPE parsing LINES in CTX."
  (let ((attribution nil)
        (attribution-inlines nil)
        (last (car (last lines))))
    (when (and (eq type 'quote-block) last
               (string-match "\\`[ \t]*--[ \t]+\\(.+\\)\\'" last))
      (setq attribution (string-trim (match-string 1 last))
            attribution-inlines (etaf-org--parse-inlines ctx attribution)
            lines (butlast lines)))
    (let* ((sub-ctx (copy-etaf-org-ctx ctx))
           (vector (vconcat lines)))
      (setf (etaf-org-ctx-lines sub-ctx) vector
            (etaf-org-ctx-end sub-ctx) (length vector)
            (etaf-org-ctx-line-offset sub-ctx) (1+ (or base-line 0)))
      (list :type type
            :name name
            :attribution attribution
            :attribution-inlines attribution-inlines
            :blocks (etaf-org--ctx-parse-blocks sub-ctx)))))

;;; ---------------------------------------------------------------------------
;;; Attachments, RESULTS pairing & Document assembly
;;; ---------------------------------------------------------------------------

(provide 'etaf-org-parse-directives)
;;; etaf-org-parse-directives.el ends here
