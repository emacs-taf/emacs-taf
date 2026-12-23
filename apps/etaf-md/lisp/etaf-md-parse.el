;;; etaf-md-parse.el --- Markdown and container parsing for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Front-matter dialect selection, `:::name {attrs}' container parsing,
;; `@child' marker parsing, outline collection, footnote resolution and source
;; attribute-span provenance for `etaf-md'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc)
(require 'etaf-md-theme)

(declare-function etaf-md--child-syntax "etaf-md-node" (type))

(defcustom etaf-md-flavor nil
  "Default Markdown dialect of `etaf-md-create'.
Nil defers to `etaf-doc-markdown-flavor', which is the widest preset and the one
a reader expects to open a document.  A document may name its own dialect in
its front matter (`flavor: gfm'), and a session's `:flavor' argument overrides
both: the argument, then the document, then this variable."
  :type '(choice (const :tag "The renderer's default" nil)
                 (const :tag "ETAF dialect" etaf)
                 (const :tag "GitHub Flavored Markdown" gfm)
                 (const :tag "CommonMark only" commonmark)
                 (sexp :tag "Feature plist"))
  :group 'etaf-md)

(defconst etaf-md--markdown-file-regexp "\\.\\(md\\|markdown\\|mdown\\|mkd\\)\\'"
  "File names this package reads as a markdown document.")

(defconst etaf-md--container-open
  "\\`:::\\([[:alpha:]][[:alnum:]-]*\\)[ \t]*\\(?:{\\(.*\\)}[ \t]*\\)?\\'"
  "Shape of a container opening line.")

(defconst etaf-md--container-close "\\`:::\\'"
  "Shape of a container closing line.")

(defconst etaf-md--child-marker
  "\\`@\\([[:alpha:]][[:alnum:]-]*\\)\\(?:[ \t]+\\(.*\\)\\)?\\'"
  "Shape of a child marker: a name, then a title or `{attrs}'.")

(defvar etaf-md--footnote-def-collector nil
  "Mutable cell `(ALIST)' collecting footnote definitions during container parse.")

(defvar etaf-md--annotation-def-collector nil
  "Mutable cell `(ALIST)' collecting `[+label]:' defs during container parse.")

(defvar etaf-md--footnote-base-offset 0
  "0-based document offset of the current nested container slice.")

(defun etaf-md--document-flavor (text)
  "Return the dialect TEXT's front matter names, or nil.
Only the front matter block is read, so a `flavor:' line further down a
document is body text and cannot change how the rest of it parses."
  (when (stringp text)
    (let ((found (cdr (assoc "flavor" (etaf-doc-frontmatter-parse text)))))
      (when (and (stringp found)
                 (string-match-p "\\`[a-z][a-z0-9-]*\\'" found))
        (intern found)))))

(defun etaf-md--flavor-for (session text)
  "Return the dialect SESSION parses TEXT with.
A session's own `:flavor' wins, then the document's front matter, then
`etaf-md-flavor'; nil leaves the choice to `etaf-doc-markdown-parse'."
  (or (plist-get session :flavor)
      (etaf-md--document-flavor text)
      etaf-md-flavor))

(defun etaf-md--read-source (file)
  "Return FILE's text, signaling `etaf-md-error' on failure."
  (unless (file-readable-p file)
    (signal 'etaf-md-error (list (format "Cannot read file: %s" file))))
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun etaf-md--parse-attributes-with-spans (text &optional base-offset)
  "Parse TEXT's attribute body and return `(PLIST . ATTR-SPANS)'.
When BASE-OFFSET is an integer, ATTR-SPANS maps each keyword key to its 0-based
source character span `(BEG . END)'."
  (let ((position 0)
        (length (length text))
        (result nil)
        (spans nil))
    (while (< position length)
      (if (memq (aref text position) '(?\s ?\t))
          (setq position (1+ position))
        (let ((start position))
          (while (and (< position length)
                      (not (memq (aref text position) '(?\s ?\t ?=))))
            (setq position (1+ position)))
          (let ((key (intern (format ":%s" (substring text start position)))))
            (if (not (and (< position length) (eq (aref text position) ?=)))
                (setq result (plist-put result key t))
              (setq position (1+ position))
              (if (and (< position length) (eq (aref text position) ?\"))
                  (let* ((val-start (1+ position))
                         (end val-start))
                    (while (and (< end length) (not (eq (aref text end) ?\")))
                      (setq end (1+ end)))
                    (setq result (plist-put result key (substring text val-start end)))
                    (when (integerp base-offset)
                      (push (cons key (cons (+ base-offset val-start)
                                            (+ base-offset end)))
                            spans))
                    (setq position (min length (1+ end))))
                (let* ((val-start position)
                       (end position))
                  (while (and (< end length)
                              (not (memq (aref text end) '(?\s ?\t))))
                    (setq end (1+ end)))
                  (setq result (plist-put result key (substring text val-start end)))
                  (when (integerp base-offset)
                    (push (cons key (cons (+ base-offset val-start)
                                          (+ base-offset end)))
                          spans))
                  (setq position end))))))))
    (cons result (nreverse spans))))

(defun etaf-md--parse-attributes (text)
  "Return TEXT's attribute body as a keyword plist.
A quoted value keeps its spaces; a bare value ends at the next blank; a name
without `=' is a flag set to t."
  (car (etaf-md--parse-attributes-with-spans text)))

(defun etaf-md--shift-blocks (blocks offset)
  "Return BLOCKS with all source ranges and spans moved by OFFSET."
  (etaf-doc-span-shift-tree blocks offset))

(defun etaf-md--child-marker-attrs-with-spans (rest &optional rest-offset)
  "Parse child marker REST and return `(ATTRS . ATTR-SPANS)'."
  (cond
   ((or (null rest) (string-empty-p (string-trim rest))) (cons nil nil))
   ((string-match "\\`[ \t]*{\\(.*\\)}[ \t]*\\'" rest)
    (let ((base (and (integerp rest-offset) (+ rest-offset (match-beginning 1)))))
      (etaf-md--parse-attributes-with-spans (match-string 1 rest) base)))
   (t
    (let* ((trimmed (string-trim rest))
           (lead (if (string-match "\\`[ \t]*" rest) (match-end 0) 0))
           (spans (when (integerp rest-offset)
                    (list (cons :title (cons (+ rest-offset lead)
                                             (+ rest-offset lead (length trimmed))))))))
      (cons (list :title trimmed) spans)))))

(defun etaf-md--child-marker-attrs (rest)
  "Return the attribute plist the rest of a child marker line writes."
  (car (etaf-md--child-marker-attrs-with-spans rest)))

(defun etaf-md--scan-child-markers (text base)
  "Scan top-level `@type' markers in TEXT starting at BASE.
Returns `(MARKERS . PREAMBLE)'."
  (let ((offset 0) (line-number 0) (fence nil) (depth 0)
        (markers nil) (preamble nil))
    (dolist (line (split-string text "\n"))
      (setq line-number (1+ line-number))
      (let ((line-start offset)
            (line-end (+ offset (length line))))
        (cond
         ((string-match "\\`[ \t]*\\(```+\\|~~~+\\)" line)
          (let ((marker (match-string 1 line)))
            (if fence
                (when (string= fence marker) (setq fence nil))
              (setq fence marker))))
         (fence nil)
         ((and (zerop depth) (string-match etaf-md--child-marker line))
          (let* ((mname (match-string 1 line))
                 (mrest (match-string 2 line))
                 (rbeg (and mrest (+ base line-start (match-beginning 2))))
                 (parsed (etaf-md--child-marker-attrs-with-spans mrest rbeg)))
            (push (list :name mname
                        :attrs (car parsed)
                        :attr-spans (cdr parsed)
                        :start line-start
                        :end line-end)
                  markers)))
         ((and (null markers)
               (not (string-empty-p (string-trim line))))
          (unless preamble
            (setq preamble (cons line-number line))))
         ((string-match etaf-md--container-close line)
          (when (> depth 0) (cl-decf depth)))
         ((string-match etaf-md--container-open line)
          (cl-incf depth)))
        (setq offset (1+ line-end))))
    (cons (nreverse markers) preamble)))

(defun etaf-md--parse-marker-children (name text flavor base)
  "Return NAME's children from TEXT, one per `@type' marker.
BASE is where TEXT starts in the page."
  (let* ((scan (etaf-md--scan-child-markers text base))
         (markers (car scan))
         (preamble (cdr scan)))
    (cond
     ((null markers)
      (signal 'etaf-md-error
              (list (if preamble
                        (format "%s: line %d comes before its first @ marker: %S"
                                name (car preamble) (cdr preamble))
                      (format "%s needs at least one @ marker" name)))))
     (preamble
      (signal 'etaf-md-error
              (list (format "%s: line %d comes before its first @ marker: %S"
                            name (car preamble) (cdr preamble)))))
     (t
      (cl-loop
       for rest on markers
       for marker = (car rest)
       for next = (cadr rest)
       for body-start = (min (length text) (1+ (plist-get marker :end)))
       for body-end = (if next (plist-get next :start) (length text))
       for parsed = (let ((etaf-md--footnote-base-offset (+ base body-start)))
                      (etaf-md--parse (substring text body-start body-end) flavor))
       collect (append
                (list :type 'container
                      :name (plist-get marker :name)
                      :attrs (plist-get marker :attrs)
                      :children (etaf-md--shift-blocks
                                 (plist-get parsed :children)
                                 (+ base body-start))
                      :begin (+ base (plist-get marker :start))
                      :end (+ base body-end)
                      :source (substring text
                                         (plist-get marker :start)
                                         body-end))
                (when-let* ((as (plist-get marker :attr-spans)))
                  (list :attr-spans as))))))))

(defun etaf-md--chat-split-markers (text)
  "Return TEXT with a blank line around every chat marker line."
  (mapconcat
   #'identity
   (cl-loop for line in (split-string text "\n")
            if (string-match-p "\\`{[^}]+}[ \t]*\\'" line)
            append (list "" line "")
            else collect line)
   "\n"))

(defun etaf-md--line-indent (line)
  "Return LINE's leading space count with tabs counted as four columns."
  (let ((indent 0) (index 0) (len (length line)))
    (while (and (< index len) (memq (aref line index) '(?\s ?\t)))
      (setq indent (+ indent (if (eq (aref line index) ?\t) 4 1))
            index (1+ index)))
    indent))

(defun etaf-md--fence-step (line fence)
  "Update FENCE state when LINE opens or closes a code fence.
Returns `(HANDLED . NEXT-FENCE)'."
  (if (not (string-match "\\`[ \t]*\\(`\\{3,\\}\\|~\\{3,\\}\\)" line))
      (cons nil fence)
    (let ((marker (match-string 1 line))
          (bare (string-match-p "\\`[ \t]*\\'" (substring line (match-end 0)))))
      (if fence
          (cons t (if (and bare
                           (eq (aref fence 0) (aref marker 0))
                           (>= (length marker) (length fence)))
                      nil
                    fence))
        (cons t marker)))))

(defun etaf-md--collect-footnote-defs (text collector &optional base-offset)
  "Collect GFM footnote definitions from TEXT into COLLECTOR with BASE-OFFSET.
Each stored entry is `(LABEL RAW-TEXT . DOC-OFFSET)'."
  (let ((pos 0)
        (len (length text))
        (base (or base-offset 0))
        (fence nil))
    (while (< pos len)
      (let* ((nl (or (string-search "\n" text pos) len))
             (raw-line (substring text pos nl))
             (line (if (string-suffix-p "\r" raw-line)
                       (substring raw-line 0 -1)
                     raw-line))
             (next-pos (min len (1+ nl)))
             (fstep (etaf-md--fence-step line fence)))
        (cond
         ((car fstep)
          (setq fence (cdr fstep) pos next-pos))
         (fence
          (setq pos next-pos))
         ((string-match "\\` ? ? ?\\[\\^\\([^]]+\\)\\]:[ \t]*\\(.*\\)\\'" line)
          (let ((label (match-string 1 line))
                (def-start pos)
                (def-lines (list line))
                (scan next-pos))
            (while (and (< scan len)
                        (let* ((snl (or (string-search "\n" text scan) len))
                               (sraw (substring text scan snl))
                               (sline (if (string-suffix-p "\r" sraw)
                                          (substring sraw 0 -1)
                                        sraw)))
                          (when (or (string-match-p "\\`[ \t]*\\'" sline)
                                    (>= (etaf-md--line-indent sline) 4))
                            (push sline def-lines)
                            (setq scan (min len (1+ snl)))
                            t))))
            (unless (assoc label (car collector))
              (setcar collector
                      (cons (cons label
                                  (cons (mapconcat #'identity (nreverse def-lines) "\n")
                                        (+ base def-start)))
                            (car collector))))
            (setq pos scan)))
         (t
          (setq pos next-pos)))))))

(defun etaf-md--heading-plain-text (inlines)
  "Return the concatenated plain text of heading inline NODES."
  (mapconcat
   (lambda (node)
     (pcase (plist-get node :type)
       ((or 'text 'code 'html 'abbreviation) (or (plist-get node :text) ""))
       ((or 'emph 'strong 'strike 'link 'autolink 'mark)
        (etaf-md--heading-plain-text (plist-get node :children)))
       ((or 'subscript 'superscript)
        (or (plist-get node :rendered) (plist-get node :text) ""))
       ('emoji (or (plist-get node :char) (plist-get node :text) ""))
       ('image (or (plist-get node :alt) ""))
       ('break " ")
       ('footnote-ref (format "[%s]" (or (plist-get node :label) "")))
       ('badge (or (plist-get node :content) ""))
       (_ "")))
   inlines ""))

(defun etaf-md--heading-slug (text)
  "Return a stable anchor slug for heading TEXT."
  (let ((slug (downcase (string-trim text))))
    (setq slug (replace-regexp-in-string "[^[:alnum:]\u4e00-\u9fff]+" "-" slug))
    (setq slug (replace-regexp-in-string "\\`-+\\|-+\\'" "" slug))
    (if (string-empty-p slug) "section" slug)))

(defun etaf-md--collect-outline (blocks)
  "Assign unique heading ids across BLOCKS in document order and return outline."
  (let ((seen (make-hash-table :test #'equal))
        (used (make-hash-table :test #'equal))
        (outline nil))
    (cl-labels
        ((walk (items)
           (dolist (block items)
             (pcase (plist-get block :type)
               ('heading
                (let* ((text (string-trim
                              (etaf-md--heading-plain-text
                               (plist-get block :children))))
                       (base (etaf-md--heading-slug text))
                       (count (1+ (or (gethash base seen) 0)))
                       (id (if (= count 1) base (format "%s-%d" base count))))
                  (while (gethash id used)
                    (setq count (1+ count)
                          id (format "%s-%d" base count)))
                  (puthash base count seen)
                  (puthash id t used)
                  (plist-put block :id id)
                  (push (list (plist-get block :level) text id) outline)))
               ('container
                (walk (plist-get block :children)))))))
      (walk blocks))
    (nreverse outline)))

(defun etaf-md--renumber-footnotes (blocks)
  "Renumber footnote references in BLOCKS in document order.
Return the list of referenced labels in first-reference order."
  (let ((order nil))
    (cl-labels
        ((visit-inline (node)
           (when (and (listp node) (keywordp (car node)))
             (when (eq (plist-get node :type) 'footnote-ref)
               (let* ((label (plist-get node :label))
                      (existing (cl-position label order :test #'equal))
                      (number (if (numberp existing)
                                  (1+ existing)
                                (1+ (length order)))))
                 (unless (numberp existing)
                   (setq order (append order (list label))))
                 (plist-put node :number number)))
             (dolist (child (plist-get node :children))
               (visit-inline child))))
         (visit-block (block)
           (pcase (plist-get block :type)
             ((or 'heading 'paragraph)
              (dolist (child (plist-get block :children))
                (visit-inline child)))
             ((or 'blockquote 'list-item 'container)
              (visit-blocks (plist-get block :children)))
             ('list
              (dolist (item (plist-get block :items))
                (visit-blocks (plist-get item :children))))
             ('table
              (dolist (cell (plist-get block :header))
                (dolist (child cell) (visit-inline child)))
              (dolist (row (plist-get block :rows))
                (dolist (cell row)
                  (dolist (child cell) (visit-inline child)))))
             ('definition-list
              (dolist (item (plist-get block :items))
                (dolist (child (plist-get item :children))
                  (visit-inline child))
                (dolist (def (plist-get item :definitions))
                  (visit-blocks (plist-get def :children)))))))
         (visit-blocks (items)
           (dolist (block items)
             (visit-block block))))
      (visit-blocks blocks))
    order))

(defun etaf-md--resolve-footnotes (blocks defs flavor)
  "Renumber footnote refs in BLOCKS and return resolved footnote definitions.
DEFS is an alist of `(LABEL RAW-TEXT . DOC-OFFSET)' collected in document order.
Shifts each resolved footnote's AST spans back to its true document offset."
  (let ((ordered (etaf-md--renumber-footnotes blocks)))
    (when (and ordered defs)
      (let ((picked (delq nil (mapcar (lambda (label) (assoc label defs)) ordered))))
        (when picked
          (let* ((refs (mapconcat (lambda (label) (format "[^%s]" label)) ordered " "))
                 (prefix (concat refs "\n\n"))
                 (pos (length prefix))
                 (synth-offsets nil)
                 (parts (list prefix)))
            (dolist (entry picked)
              (let ((label (car entry))
                    (raw (cadr entry))
                    (doc-off (cddr entry)))
                (push (list label pos doc-off) synth-offsets)
                (push raw parts)
                (push "\n\n" parts)
                (setq pos (+ pos (length raw) 2))))
            (let* ((synthetic (apply #'concat (nreverse parts)))
                   (parsed (etaf-doc-markdown-parse synthetic flavor))
                   (fns (plist-get parsed :footnotes)))
              (mapcar
               (lambda (fn)
                 (let* ((label (plist-get fn :label))
                        (info (assoc label synth-offsets))
                        (delta (if (and info (integerp (nth 2 info)))
                                   (- (nth 2 info) (nth 1 info))
                                 0)))
                   (if (zerop delta)
                       fn
                     (car (etaf-doc-span-shift-tree (list fn) delta)))))
               fns))))))))

(defun etaf-md--parse-container-body (name text flavor base)
  "Return NAME's children parsed from TEXT, which starts at BASE in the page."
  (if (eq (etaf-md--child-syntax (intern name)) 'markers)
      (etaf-md--parse-marker-children name text flavor base)
    (let ((etaf-md--footnote-base-offset base))
      (etaf-md--shift-blocks
       (plist-get (etaf-md--parse
                   (if (equal name "chat")
                       (etaf-md--chat-split-markers text)
                     text)
                   flavor)
                  :children)
       base))))

(defun etaf-md--make-container-block (container body flavor end-pos text)
  "Construct one parsed container block plist from CONTAINER metadata."
  (let ((inner-start (plist-get container :content-start))
        (name (plist-get container :name)))
    (append
     (list :type 'container
           :name name
           :attrs (plist-get container :attrs)
           :children (etaf-md--parse-container-body name body flavor inner-start)
           :begin (plist-get container :begin)
           :end end-pos
           :source (substring text (plist-get container :begin) end-pos))
     (when-let* ((as (plist-get container :attr-spans)))
       (list :attr-spans as)))))

(defun etaf-md--finalize-container-doc (template result flavor top-level)
  "Finalize container parse document from TEMPLATE and RESULT blocks."
  (let ((document (copy-sequence (or template
                                     (etaf-doc-markdown-parse "" flavor)))))
    (setf (plist-get document :children) result)
    (plist-put document :meta (or (plist-get document :meta) nil))
    (when top-level
      (let* ((outline (etaf-md--collect-outline result))
             (footnotes (etaf-md--resolve-footnotes
                         result
                         (nreverse (car etaf-md--footnote-def-collector))
                         flavor))
             (annotations (nreverse (car etaf-md--annotation-def-collector))))
        (setq document (plist-put document :outline outline))
        (setq document (plist-put document :footnotes footnotes))
        (when annotations
          (setq document (plist-put document :annotations annotations)))
        (unless (plist-get document :title)
          (when-let* ((first (car outline)))
            (setq document (plist-put document :title (nth 1 first)))))))
    document))

(defun etaf-md--parse-containers (text flavor)
  "Parse TEXT with FLAVOR, reading `:::name {attrs}' containers."
  (let* ((top-level (null etaf-md--footnote-def-collector))
         (etaf-md--footnote-def-collector
          (or etaf-md--footnote-def-collector (list nil)))
         (etaf-md--annotation-def-collector
          (or etaf-md--annotation-def-collector (list nil)))
         (offset 0) (plain-start 0) (container nil) (depth 0) (fence nil)
         (result nil) (template nil))
    (cl-flet ((flush (end)
                (when (< plain-start end)
                  (let* ((slice (substring text plain-start end))
                         (parsed (etaf-doc-markdown-parse slice flavor))
                         (blocks (plist-get parsed :children)))
                    (etaf-md--collect-footnote-defs
                     slice etaf-md--footnote-def-collector
                     (+ etaf-md--footnote-base-offset plain-start))
                    (dolist (ann (plist-get parsed :annotations))
                      (unless (assoc (car ann) (car etaf-md--annotation-def-collector))
                        (setcar etaf-md--annotation-def-collector
                                (cons ann (car etaf-md--annotation-def-collector)))))
                    (when (and (null template) (= plain-start 0))
                      (setq template parsed))
                    (setq result (nconc result (etaf-md--shift-blocks blocks plain-start)))))))
      (dolist (line (split-string text "\n"))
        (let* ((line-start offset)
               (line-end (+ offset (length line)))
               (fstep (etaf-md--fence-step line fence)))
          (cond
           ((car fstep) (setq fence (cdr fstep)))
           (fence nil)
           ((and (null container) (string-match etaf-md--container-open line))
            (let* ((name (match-string 1 line))
                   (attr-str (match-string 2 line))
                   (attr-base (and attr-str (+ line-start (match-beginning 2))))
                   (parsed-attrs (etaf-md--parse-attributes-with-spans
                                  (or attr-str "") attr-base)))
              (flush line-start)
              (setq container (list :name name
                                    :attrs (car parsed-attrs)
                                    :attr-spans (cdr parsed-attrs)
                                    :begin line-start
                                    :content-start (min (length text) (1+ line-end)))
                    depth 0)))
           ((and container (string-match etaf-md--container-close line))
            (if (> depth 0)
                (cl-decf depth)
              (let ((inner-start (plist-get container :content-start)))
                (setq result
                      (nconc result
                             (list (etaf-md--make-container-block
                                    container (substring text inner-start line-start)
                                    flavor line-end text))))
                (setq container nil
                      plain-start (min (length text) (1+ line-end))))))
           ((and container (string-match etaf-md--container-open line))
            (cl-incf depth)))
          (setq offset (1+ line-end))))
      (if container
          (let ((inner-start (plist-get container :content-start)))
            (setq result
                  (nconc result
                         (list (etaf-md--make-container-block
                                container (substring text inner-start)
                                flavor (length text) text)))))
        (flush (length text)))
      (etaf-md--finalize-container-doc template result flavor top-level))))

(defun etaf-md--container-syntax-p (text)
  "Return non-nil when TEXT has a container line outside a fenced block."
  (let ((fence nil) (found nil))
    (dolist (line (split-string text "\n") found)
      (cond
       ((string-match "\\`[ \t]*\\(```+\\|~~~+\\)" line)
        (let ((marker (match-string 1 line)))
          (if fence
              (when (string= fence marker) (setq fence nil))
            (setq fence marker))))
       ((and (not fence) (string-match "\\`:::" line))
        (setq found t))))))

(defun etaf-md--doc-defs-extract (text)
  "Extract link-reference and abbreviation definition lines from TEXT, or nil."
  (let ((len (length text))
        (pos 0)
        (fence nil)
        (defs nil))
    (while (< pos len)
      (let* ((nl (or (string-search "\n" text pos) len))
             (line (substring text pos nl))
             (fstep (etaf-md--fence-step line fence)))
        (cond
         ((car fstep) (setq fence (cdr fstep)))
         (fence nil)
         ((or (string-match-p "\\` ? ? ?\\[[^^\n]+\\]:[ \t]*" line)
              (string-match-p "\\`\\*\\[[^\n]+\\]:[ \t]*" line))
          (push line defs)))
        (setq pos (1+ nl))))
    (when defs
      (mapconcat #'identity (nreverse defs) "\n"))))

(defun etaf-md--parse (text flavor &optional skip-defs)
  "Parse TEXT with FLAVOR, reporting failures as `etaf-md-error'."
  (condition-case err
      (let ((parsed
             (if (etaf-md--container-syntax-p text)
                 (etaf-md--parse-containers text flavor)
               (let ((doc (etaf-doc-markdown-parse text flavor)))
                 (when etaf-md--footnote-def-collector
                   (etaf-md--collect-footnote-defs
                    text etaf-md--footnote-def-collector
                    etaf-md--footnote-base-offset))
                 (when etaf-md--annotation-def-collector
                   (dolist (ann (plist-get doc :annotations))
                     (unless (assoc (car ann) (car etaf-md--annotation-def-collector))
                       (setcar etaf-md--annotation-def-collector
                               (cons ann (car etaf-md--annotation-def-collector))))))
                 doc))))
        (when (and (not skip-defs) (null etaf-md--footnote-def-collector))
          (setq parsed (plist-put (copy-sequence parsed)
                                  :doc-defs (etaf-md--doc-defs-extract text))))
        parsed)
    (etaf-doc-markdown-error
     (signal 'etaf-md-error (cdr err)))))

(provide 'etaf-md-parse)
;;; etaf-md-parse.el ends here
