;;; etaf-org-parse-blocks.el --- Headline, paragraph, drawer, list, table and math block parsers for etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal parser module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-org-parse-core)
(require 'etaf-org-parse-inlines)

(defconst etaf-org--headline-regexp
  "\\`\\(\\*+\\)\\(?:[ \t]+\\|\\'\\)\\(.*\\)\\'"
  "An Org headline line.")

(defun etaf-org--headline-line-p (line)
  "Return non-nil when LINE starts an Org headline."
  (string-match-p "\\`\\*+[ \t]" line))

(defun etaf-org--headline-level (line)
  "Return LINE's headline star level."
  (if (string-match "\\`\\(\\*+\\)" line) (length (match-string 1 line)) 0))

(defun etaf-org--parse-headline-title (ctx rest)
  "Split headline REST into TODO, priority, tags, cookie, comment and title.
Matches `COMMENT' and TODO keywords case-sensitively so `* Comment on design'
or `* Todo list' stay normal titles."
  (let ((commented nil)
        (todo nil)
        (todo-state nil)
        (priority nil)
        (tags nil)
        (cookie nil)
        (case-fold-search nil)
        (keywords (or (etaf-org-ctx-todo-keywords ctx)
                      etaf-org--default-todo-keywords))
        (prio-bounds (etaf-org-ctx-priorities ctx)))
    (setq rest (string-trim rest))
    (when (string-match "\\`COMMENT\\(?:[ \t]+\\(.*\\)\\|\\'\\)" rest)
      (setq commented t
            rest (or (match-string 1 rest) "")))
    (dolist (keyword keywords)
      (when (and (not todo)
                 (string-match (format "\\`%s\\(?:[ \t]+\\(.*\\)\\|\\'\\)"
                                       (regexp-quote (car keyword)))
                               rest))
        (setq todo (car keyword)
              todo-state (cdr keyword)
              rest (or (match-string 1 rest) ""))))
    ;; Also allow `* TODO COMMENT Title' ordering.
    (when (and (not commented)
               (string-match "\\`COMMENT\\(?:[ \t]+\\(.*\\)\\|\\'\\)" rest))
      (setq commented t
            rest (or (match-string 1 rest) "")))
    (when (string-match "\\`\\[#\\([A-Za-z0-9]\\)\\][ \t]*\\(.*\\)\\'" rest)
      (let* ((pstr (upcase (match-string 1 rest)))
             (pch (aref pstr 0))
             (hi (nth 0 prio-bounds))
             (lo (nth 1 prio-bounds)))
        (when (or (null hi) (null lo) (and (>= pch hi) (<= pch lo)))
          (setq priority pstr
                rest (match-string 2 rest)))))
    (when (string-match "\\(?:[ \t]\\|\\`\\)\\(:[A-Za-z0-9_@#%:]+:\\)[ \t]*\\'" rest)
      (let ((tag-text (match-string 1 rest))
            (tag-start (match-beginning 0)))
        (setq tags (etaf-org--parse-tag-string tag-text)
              rest (string-trim (substring rest 0 tag-start)))))
    (when (string-match "\\(\\[[0-9]*/[0-9]*\\]\\|\\[[0-9]+%\\]\\)[ \t]*\\'" rest)
      (setq cookie (match-string 1 rest)
            rest (string-trim (substring rest 0 (match-beginning 0)))))
    (list :todo todo
          :todo-state todo-state
          :priority priority
          :tags tags
          :cookie cookie
          :commented commented
          :title rest
          :title-inlines (etaf-org--parse-inlines ctx rest))))

(defun etaf-org--planning-line-p (line)
  "Return non-nil when LINE carries SCHEDULED/DEADLINE/CLOSED keywords."
  (string-match-p "\\`[ \t]*\\(?:SCHEDULED\\|DEADLINE\\|CLOSED\\):" line))

(defun etaf-org--parse-planning (_ctx line)
  "Return the planning plist parsed from LINE."
  (let ((planning nil))
    (with-temp-buffer
      (insert line)
      (goto-char (point-min))
      (while (re-search-forward
              "\\(SCHEDULED\\|DEADLINE\\|CLOSED\\):[ \t]*\\(<[^>]+>\\(?:--<[^>]+>\\)?\\|\\[[^]]+\\]\\(?:--\\[[^]]+\\]\\)?\\)"
              nil t)
        (let* ((key (downcase (match-string 1)))
               (stamp (etaf-org--parse-timestamp (match-string 2) 0)))
          (when stamp
            (setq planning (plist-put planning (intern (concat ":" key))
                                      (car stamp)))))))
    planning))

(defun etaf-org--parse-headline (ctx index)
  "Return an `etaf-org-section' for the headline at INDEX in CTX."
  (let* ((line (aref (etaf-org-ctx-lines ctx) index))
         (level (etaf-org--headline-level line))
         (rest (if (string-match etaf-org--headline-regexp line)
                   (match-string 2 line)
                 ""))
         (fields (etaf-org--parse-headline-title ctx rest))
         (lno (+ (etaf-org-ctx-line-offset ctx) index)))
    (etaf-org--section-create
     :level level
     :todo (plist-get fields :todo)
     :todo-state (plist-get fields :todo-state)
     :priority (plist-get fields :priority)
     :title (plist-get fields :title)
     :title-plain (etaf-org-inline-plain-text (plist-get fields :title-inlines))
     :title-inlines (plist-get fields :title-inlines)
     :cookie (plist-get fields :cookie)
     :tags (plist-get fields :tags)
     :commented (plist-get fields :commented)
     :line-start lno
     :line-end lno)))

;;; ---------------------------------------------------------------------------
;;; Blocks
;;; ---------------------------------------------------------------------------

(defun etaf-org--block-stop-p (_ctx line)
  "Return non-nil when LINE starts a new block and cannot continue a paragraph."
  (or (etaf-org--blank-line-p line)
      (etaf-org--headline-line-p line)
      (string-match-p "\\`[ \t]*#\\+" line)
      (string-match-p "\\`[ \t]*|" line)
      (string-match-p "\\`[ \t]*:[ \t]" line)
      (string-match-p "\\`[ \t]*:\\'" line)
      (string-match-p "\\`[ \t]*:[A-Za-z0-9_-]+:[ \t]*\\'" line)
      (etaf-org--list-item-p line)
      (string-match-p "\\`[ \t]*-\\{5,\\}[ \t]*\\'" line)
      (string-match-p "\\`[ \t]*\\\\begin{" line)
      (string-match-p "\\`[ \t]*\\(?:\\\\\\[\\|\\$\\$\\)" line)
      (string-match-p "\\`\\[fn:[^]: \t\n]+\\]\\(?:[ \t]\\|\\'\\)" line)
      (string-match-p "\\`[ \t]*#\\(?:[ \t]\\|\\'\\)" line)))

(defun etaf-org--read-paragraph (ctx index)
  "Read a paragraph or multi-paragraph footnote definition at INDEX in CTX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (cursor index)
         (collected nil)
         (first-line (aref lines index)))
    (if (string-match "\\`\\[fn:\\([^]: \t\n]+\\)\\]\\(?:[ \t]+\\(.*\\)\\|\\'\\)\\'" first-line)
        ;; Multi-paragraph footnote definition: starts at column 0 with a named
        ;; label (never `[fn::inline]'), continuing until next headline, next
        ;; footnote definition, or two consecutive blank lines.
        (let ((label (match-string 1 first-line))
              (rest (or (match-string 2 first-line) ""))
              (blank-run 0)
              (def-lines nil)
              (stop nil))
          (push rest def-lines)
          (setq cursor (1+ cursor))
          (while (and (< cursor end) (not stop))
            (let ((cur (aref lines cursor)))
              (cond
               ((etaf-org--headline-line-p cur) (setq stop t))
               ((string-match-p "\\`\\[fn:[^]: \t\n]+\\]\\(?:[ \t]\\|\\'\\)" cur) (setq stop t))
               ((and (> blank-run 0)
                     (let ((case-fold-search t))
                       (string-match-p "\\`[ \t]*#\\+\\(?:PRINT_BIBLIOGRAPHY\\|TOC\\):" cur)))
                (setq stop t))
               ((etaf-org--blank-line-p cur)
                (cl-incf blank-run)
                (if (>= blank-run 2)
                    (setq stop t)
                  (push "" def-lines)
                  (cl-incf cursor)))
               (t
                (setq blank-run 0)
                (push cur def-lines)
                (cl-incf cursor)))))
          ;; Trim trailing blank line consumed before stop.
          (while (and def-lines (string-blank-p (car def-lines)))
            (pop def-lines))
          (setq def-lines (nreverse def-lines))
          (let* ((sub-ctx (copy-etaf-org-ctx ctx))
                 (vec (vconcat def-lines)))
            (setf (etaf-org-ctx-lines sub-ctx) vec
                  (etaf-org-ctx-end sub-ctx) (length vec)
                  (etaf-org-ctx-line-offset sub-ctx)
                  (+ (etaf-org-ctx-line-offset ctx) index))
            (let* ((blocks (etaf-org--ctx-parse-blocks sub-ctx))
                   (inlines (if (and (= (length blocks) 1)
                                     (eq (plist-get (car blocks) :type) 'paragraph))
                                (plist-get (car blocks) :inlines)
                              (etaf-org--parse-inlines
                               ctx (etaf-org--paragraph-text def-lines)))))
              (etaf-org--footnote-register ctx label inlines blocks)
              (cons (list :type 'footnote-def :label label) cursor))))
      (while (and (< cursor end)
                  (not (etaf-org--block-stop-p ctx (aref lines cursor))))
        (push (aref lines cursor) collected)
        (cl-incf cursor))
      (let ((text (etaf-org--paragraph-text (nreverse collected))))
        (cons (list :type 'paragraph
                    :text text
                    :inlines (etaf-org--parse-inlines ctx text))
              cursor)))))

(defun etaf-org--read-comment (ctx index)
  "Read consecutive `# ' (or bare `#') comment lines starting at INDEX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (cursor index)
         (text nil))
    (while (and (< cursor end)
                (string-match-p "\\`[ \t]*#\\(?:[ \t]\\|\\'\\)" (aref lines cursor)))
      (push (string-trim-left (aref lines cursor) "[ \t]*#[ \t]?") text)
      (cl-incf cursor))
    (cons (list :type 'comment :text (string-join (nreverse text) "\n"))
          cursor)))

(defun etaf-org--read-fixed-width (ctx index)
  "Read consecutive `: ' fixed-width lines starting at INDEX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (cursor index)
         (text nil))
    (while (and (< cursor end)
                (string-match "\\`[ \t]*:\\([ \t]\\(.*\\)\\|\\'\\)"
                              (aref lines cursor)))
      (push (or (match-string 2 (aref lines cursor)) "") text)
      (cl-incf cursor))
    (cons (list :type 'fixed-width :text (string-join (nreverse text) "\n"))
          cursor)))

(defun etaf-org--read-drawer (ctx index)
  "Read a `:NAME: ... :END:' drawer starting at INDEX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (line (aref lines index))
         (name (progn (string-match "\\`[ \t]*:\\([A-Za-z0-9_-]+\\):" line)
                      (upcase (match-string 1 line))))
         (cursor (1+ index))
         (content nil)
         (closed nil))
    (while (and (< cursor end) (not closed))
      (let ((current (aref lines cursor)))
        (if (string-match-p "\\`[ \t]*:END:[ \t]*\\'" current)
            (setq closed t)
          (push current content)))
      (cl-incf cursor))
    (setq content (nreverse content))
    (when (and (not closed) content)
      (etaf-org--degrade ctx 'drawer))
    (cond
     ((equal name "PROPERTIES")
      (cons (list :type 'property-drawer
                  :properties (etaf-org--parse-properties content))
            cursor))
     ((equal name "LOGBOOK")
      (let ((parsed (etaf-org--parse-logbook content)))
        (cons (list :type 'drawer :name name
                    :text (string-join content "\n")
                    :clock (plist-get parsed :clock)
                    :notes (plist-get parsed :notes))
              cursor)))
     (t
      (let* ((sub-ctx (copy-etaf-org-ctx ctx))
             (vec (vconcat content))
             (inner-blocks
              (when content
                (setf (etaf-org-ctx-lines sub-ctx) vec
                      (etaf-org-ctx-end sub-ctx) (length vec)
                      (etaf-org-ctx-line-offset sub-ctx)
                      (+ (etaf-org-ctx-line-offset ctx) index 1))
                (etaf-org--ctx-parse-blocks sub-ctx))))
        (cons (list :type 'drawer :name name
                    :text (string-join content "\n")
                    :blocks inner-blocks)
              cursor))))))

(defun etaf-org--parse-properties (lines)
  "Return property `(KEY . VALUE)' pairs parsed from drawer LINES."
  (let ((properties nil) (last-key nil))
    (dolist (line lines)
      (cond
       ((string-match "\\`[ \t]*:\\([^: \t]+\\):[ \t]*\\(.*\\)\\'" line)
        (let ((key (match-string 1 line))
              (value (match-string 2 line)))
          (if (string-suffix-p "+" key)
              (let* ((base (substring key 0 -1))
                     (cell (assoc base properties)))
                (if cell
                    (setcdr cell (concat (cdr cell) "\n" value))
                  (push (cons base value) properties)))
            (push (cons key value) properties)
            (setq last-key key))))
       ((and last-key (string-match "\\`[ \t]+\\(.*\\)\\'" line))
        (when-let* ((cell (assoc last-key properties)))
          (setcdr cell (concat (cdr cell) " " (match-string 1 line)))))
       (t nil)))
    (nreverse properties)))

(defun etaf-org--parse-logbook (lines)
  "Parse CLOCK entries (including running clocks) and state notes from LINES."
  (let ((entries nil) (notes nil))
    (dolist (line lines)
      (cond
       ((string-match
         "\\`[ \t]*CLOCK:[ \t]*\\(\\[[^]]+\\]\\)--\\(\\[[^]]+\\]\\)[ \t]*\\(?:=>[ \t]*\\([0-9]+\\):\\([0-9]+\\)\\)?"
         line)
        (push (list :start (match-string 1 line)
                    :end (match-string 2 line)
                    :minutes (and (match-string 3 line)
                                  (+ (* 60 (string-to-number (match-string 3 line)))
                                     (string-to-number (match-string 4 line)))))
              entries))
       ((string-match "\\`[ \t]*CLOCK:[ \t]*\\(\\[[^]]+\\]\\)[ \t]*\\'" line)
        (push (list :start (match-string 1 line) :end nil :running t :minutes 0)
              entries))
       ((string-match
         "\\`[ \t]*-[ \t]+State[ \t]+\"\\([^\"]+\\)\"[ \t]+from[ \t]+\"\\([^\"]*\\)\"[ \t]+\\(\\[[^]]+\\]\\)"
         line)
        (push (list :kind 'state
                    :to (match-string 1 line)
                    :from (match-string 2 line)
                    :timestamp (match-string 3 line))
              notes))
       ((string-match
         "\\`[ \t]*-[ \t]+Note taken on[ \t]+\\(\\[[^]]+\\]\\)[ \t]*\\\\\\\\[ \t]*\\(.*\\)\\'"
         line)
        (push (list :kind 'note
                    :timestamp (match-string 1 line)
                    :text (string-trim (match-string 2 line)))
              notes))))
    (list :clock (nreverse entries) :notes (nreverse notes))))

;;; ---------------------------------------------------------------------------
;;; Lists
;;; ---------------------------------------------------------------------------

(defun etaf-org--alpha-marker-ok-p (marker content &optional in-alpha)
  "Return non-nil when alphabetical list MARKER with CONTENT is a real list item.
Avoids misparsing author initials like `A. Einstein' as an ordered list while
keeping explicit `a.'/`a)'/`A)' lists and continuing alpha sequences intact."
  (let ((ch (aref marker 0))
        (delim (aref marker 1)))
    (or in-alpha
        (and (>= ch ?a) (<= ch ?z))
        (eq delim ?\))
        (and (eq ch ?A)
             (not (let ((case-fold-search nil))
                    (string-match-p "\\`[A-Z][a-z]+\\(?:[ \t]\\|\\'\\)" content)))))))

(defun etaf-org--item-match (line &optional in-alpha)
  "Return `(INDENT MARKER CONTENT COLUMN)' for list item LINE, or nil."
  (when (string-match
         "\\`\\([ \t]*\\)\\([-+*]\\|[0-9]+[.)]\\|[A-Za-z][.)]\\)\\([ \t]+\\)\\(.*\\)\\'"
         line)
    (let* ((indent (etaf-org--indent-columns line))
           (marker (match-string 2 line))
           (gap (match-string 3 line))
           (content (match-string 4 line))
           (column (etaf-org--indent-columns
                    (concat (match-string 1 line) marker gap))))
      (cond
       ((and (equal marker "*") (zerop indent)) nil)
       ((and (= (length marker) 2)
             (string-match-p "\\`[A-Za-z][.)]\\'" marker)
             (not (etaf-org--alpha-marker-ok-p marker content in-alpha)))
        nil)
       (t (list indent marker content column))))))

(defun etaf-org--list-item-p (line)
  "Return non-nil when LINE starts a plain-list item."
  (and (etaf-org--item-match line) t))

(defun etaf-org--list-marker-compatible-p (first-marker candidate-marker ordered style)
  "Return non-nil when CANDIDATE-MARKER belongs to the same list as FIRST-MARKER."
  (let ((cand-ord (and (string-match-p "[0-9A-Za-z][.)]\\'" candidate-marker) t)))
    (if ordered
        (and cand-ord
             (eq (aref candidate-marker (1- (length candidate-marker))) style)
             (equal (string-match-p "\\`[0-9]" first-marker)
                    (string-match-p "\\`[0-9]" candidate-marker)))
      (and (not cand-ord)
           (equal first-marker candidate-marker)))))

(defun etaf-org--read-list (ctx index)
  "Read a plain list starting at INDEX in CTX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (first (etaf-org--item-match (aref lines index)))
         (base (nth 0 first))
         (first-marker (nth 1 first))
         (ordered (and (string-match-p "[0-9A-Za-z][.)]\\'" first-marker) t))
         (alpha-p (and ordered (string-match-p "\\`[A-Za-z]" first-marker) t))
         (style (and ordered (aref first-marker (1- (length first-marker)))))
         (items nil)
         (cursor index)
         (stop-list nil))
    (while (and (< cursor end) (not stop-list))
      (let* ((line (aref lines cursor))
             (match (etaf-org--item-match line alpha-p)))
        (cond
         ;; Skip single blank line between list items (2 blank lines terminate list).
         ((etaf-org--blank-line-p line)
          (let ((next cursor) (blanks 0))
            (while (and (< next end) (etaf-org--blank-line-p (aref lines next)))
              (cl-incf blanks)
              (cl-incf next))
            (let ((nm (and (< blanks 2) (< next end)
                           (etaf-org--item-match (aref lines next) alpha-p))))
              (if (and nm (= (nth 0 nm) base)
                       (etaf-org--list-marker-compatible-p
                        first-marker (nth 1 nm) ordered style))
                  (setq cursor next)
                (setq stop-list t)))))
         ((and match (= (nth 0 match) base)
               (etaf-org--list-marker-compatible-p
                first-marker (nth 1 match) ordered style))
          (let* ((item-start cursor)
                 (marker (nth 1 match))
                 (content (nth 2 match))
                 (column (nth 3 match))
                 (item-lines (list content))
                 (in-fenced nil)
                 (blank-run 0)
                 (item-done nil)
                 (case-fold-search t))
            (cl-incf cursor)
            (while (and (< cursor end) (not item-done))
              (let ((cur (aref lines cursor)))
                (cond
                 (in-fenced
                  (push (etaf-org--strip-columns cur column) item-lines)
                  (when (string-match-p
                         (format "\\`[ \t]*#\\+END_%s[ \t]*\\'" (regexp-quote in-fenced))
                         cur)
                    (setq in-fenced nil))
                  (cl-incf cursor))
                 ((etaf-org--blank-line-p cur)
                  (cl-incf blank-run)
                  (if (>= blank-run 2)
                      (setq item-done t)
                    (push "" item-lines)
                    (cl-incf cursor)))
                 ((let ((cm (etaf-org--item-match cur alpha-p)))
                    (and cm (<= (nth 0 cm) base)))
                  (setq item-done t))
                 ((> (etaf-org--indent-columns cur) base)
                  (setq blank-run 0)
                  (when (string-match "\\`[ \t]*#\\+BEGIN_\\([A-Za-z0-9_-]+\\)\\(?:[ \t]\\|\\'\\)" cur)
                    (setq in-fenced (upcase (match-string 1 cur))))
                  (push (etaf-org--strip-columns cur column) item-lines)
                  (cl-incf cursor))
                 (t
                  (setq item-done t)))))
            ;; Trim trailing blank lines belonging between items.
            (while (and (cdr item-lines) (string-blank-p (car item-lines)))
              (pop item-lines))
            (setq item-lines (nreverse item-lines))
            (push (etaf-org--list-item
                   ctx marker item-lines ordered
                   (and ordered (string-match "[0-9]+" marker)
                        (string-to-number (match-string 0 marker)))
                   (+ (etaf-org-ctx-line-offset ctx) item-start))
                  items)))
         (t (setq stop-list t)))))
    (cons (list :type 'list
                :ordered ordered
                :items (nreverse items))
          cursor)))

(defun etaf-org--list-item (ctx marker lines ordered number source-line)
  "Return a list item plist with SOURCE-LINE recorded for checkbox toggling."
  (let* ((first (car lines))
         (rest (cdr lines))
         (counter nil)
         (checkbox nil)
         (term nil))
    (when (string-match "\\`\\[@\\([0-9]+\\)\\][ \t]*" first)
      (setq counter (match-string 1 first)
            first (substring first (match-end 0))))
    (when (string-match "\\`\\[\\([ xX-]\\)\\][ \t]*" first)
      (setq checkbox (pcase (match-string 1 first)
                       (" " 'off)
                       ("-" 'partial)
                       (_ 'on))
            first (substring first (match-end 0))))
    (when (string-match "\\`\\(.*?\\)[ \t]+::[ \t]*\\(.*\\)\\'" first)
      (let ((raw-term (match-string 1 first))
            (raw-body (match-string 2 first)))
        (setq term (etaf-org--parse-inlines ctx raw-term)
              first raw-body)))
    (let* ((sub-lines (cons first rest))
           (sub-ctx (copy-etaf-org-ctx ctx)))
      (setf (etaf-org-ctx-lines sub-ctx) (vconcat sub-lines)
            (etaf-org-ctx-end sub-ctx) (length sub-lines)
            (etaf-org-ctx-line-offset sub-ctx) source-line)
      (list :type 'list-item
            :marker marker
            :ordered ordered
            :number number
            :counter counter
            :checkbox checkbox
            :term term
            :line-start source-line
            :blocks (etaf-org--ctx-parse-blocks sub-ctx)))))

;;; ---------------------------------------------------------------------------
;;; Tables
;;; ---------------------------------------------------------------------------

(defun etaf-org--table-separator-p (line)
  "Return non-nil when LINE is an Org table rule (`|---+---|')."
  (and (string-match-p "\\`[ \t]*|" line)
       (let ((rest (string-trim-left (substring line (1+ (string-match "|" line))))))
         (and (string-prefix-p "-" rest)
              (string-match-p "\\`[-+:| \t]+\\'" rest)))))

(defun etaf-org--table-cells (line)
  "Return the raw cell strings of a table LINE."
  (let* ((trimmed (string-trim line))
         (body (if (string-prefix-p "|" trimmed) (substring trimmed 1) trimmed))
         (body (if (string-suffix-p "|" body) (substring body 0 -1) body)))
    (mapcar #'string-trim (split-string body "|"))))

(defun etaf-org--table-cookie (cell)
  "Return `(ALIGN . WIDTH)' described by table cookie CELL."
  (let ((align nil) (width nil))
    (when (string-match "<\\([lcr]\\)?\\([0-9]*\\)>" cell)
      (setq align (pcase (match-string 1 cell)
                    ("l" 'left) ("c" 'center) ("r" 'right) (_ nil))
            width (and (not (string-empty-p (match-string 2 cell)))
                       (string-to-number (match-string 2 cell)))))
    (cons align width)))

(defun etaf-org--read-table (ctx index)
  "Read an Org table starting at INDEX in CTX, including multi-line `#+TBLFM:'."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (cursor index)
         (rows nil)
         (rules nil)
         (aligns nil)
         (widths nil)
         (col-groups nil)
         (header-count 0)
         (seen-rule nil)
         (tblfms nil))
    (while (and (< cursor end)
                (string-match-p "\\`[ \t]*|" (aref lines cursor)))
      (let* ((line (aref lines cursor))
             (separator (etaf-org--table-separator-p line))
             (cells (etaf-org--table-cells line))
             (cookie-row (and (not separator)
                              (cl-every (lambda (cell)
                                          (or (string-empty-p cell)
                                              (string-match-p "\\`<\\(?:[lcr]?[0-9]*\\)>\\'"
                                                              cell)))
                                        cells)
                              (cl-some (lambda (cell) (not (string-empty-p cell))) cells)))
             (group-row (and (not separator)
                             (equal (car cells) "/")
                             (cl-every (lambda (cell)
                                         (member cell '("" "<" ">" "<>")))
                                       (cdr cells)))))
        (cond
         (group-row
          (setq col-groups (cdr cells)))
         (cookie-row
          (setq aligns (mapcar (lambda (c) (car (etaf-org--table-cookie c))) cells)
                widths (mapcar (lambda (c) (cdr (etaf-org--table-cookie c))) cells)))
         (separator
          (unless aligns
            (setq aligns (mapcar (lambda (c) (car (etaf-org--table-cookie c))) cells)
                  widths (mapcar (lambda (c) (cdr (etaf-org--table-cookie c))) cells)))
          ;; Leading top hline (`|---+---|' before row 0) does not suppress header.
          (when (and (not seen-rule) (> (length rows) 0))
            (setq header-count (length rows)
                  seen-rule t))
          (push (length rows) rules))
         (t
          (push (list :type 'table-row
                      :cells (mapcar
                              (lambda (cell)
                                (list :raw cell
                                      :inlines (etaf-org--parse-inlines ctx cell)))
                              cells))
                rows)))
        (cl-incf cursor)))
    (while (and (< cursor end)
                (string-match "\\`[ \t]*#\\+\\(?:TBLFM\\|tblfm\\):[ \t]*\\(.*\\)\\'"
                              (aref lines cursor)))
      (push (string-trim (match-string 1 (aref lines cursor))) tblfms)
      (cl-incf cursor))
    (let* ((rows (nreverse rows))
           (columns (apply #'max 1 (mapcar (lambda (row)
                                             (length (plist-get row :cells)))
                                           rows)))
           (rows (mapcar (lambda (row) (plist-put row :columns columns)) rows))
           (tblfm (when tblfms (string-join (nreverse tblfms) "\n"))))
      (cons (list :type 'table
                  :rows rows
                  :columns columns
                  :rules (nreverse rules)
                  :aligns aligns
                  :widths widths
                  :col-groups col-groups
                  :header-count header-count
                  :tblfm tblfm)
            cursor))))

;;; ---------------------------------------------------------------------------
;;; Math & LaTeX environments
;;; ---------------------------------------------------------------------------

(defun etaf-org--read-latex-environment (ctx index)
  "Read a `\\begin{env} ... \\end{env}' block starting at INDEX with depth tracking."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (line (aref lines index))
         (name (progn (string-match "\\\\begin{\\([^}]+\\)}" line)
                      (match-string 1 line)))
         (open-re (format "\\\\begin{%s}" (regexp-quote name)))
         (close-re (format "\\\\end{%s}" (regexp-quote name)))
         (cursor index)
         (depth 0)
         (text nil)
         (closed nil))
    (while (and (< cursor end) (not closed))
      (let ((current (aref lines cursor))
            (pos 0))
        (push current text)
        (while (string-match open-re current pos)
          (cl-incf depth)
          (setq pos (match-end 0)))
        (setq pos 0)
        (while (string-match close-re current pos)
          (cl-decf depth)
          (setq pos (match-end 0)))
        (when (<= depth 0)
          (setq closed t)))
      (cl-incf cursor))
    (cons (list :type 'latex-environment :name name
                :text (string-join (nreverse text) "\n"))
          cursor)))

(defun etaf-org--read-display-math (ctx index)
  "Read `$$...$$' or `\\[...\\]' display math starting at INDEX."
  (let* ((lines (etaf-org-ctx-lines ctx))
         (end (etaf-org-ctx-end ctx))
         (trimmed (string-trim (aref lines index)))
         (double (string-prefix-p "$$" trimmed))
         (opener (if double "$$" "\\["))
         (closer (if double "$$" "\\]"))
         (closer-re (concat (regexp-quote closer) "[ \t]*\\'"))
         (first-body (string-trim (substring trimmed (length opener))))
         (cursor (1+ index))
         (text nil)
         (closed nil))
    (cond
     ((string-match closer-re first-body)
      (push (string-trim (substring first-body 0 (match-beginning 0))) text)
      (setq closed t))
     (t
      (unless (string-empty-p first-body) (push first-body text))
      (while (and (< cursor end) (not closed))
        (let ((current (aref lines cursor)))
          (cond
           ((string-match-p (concat "\\`[ \t]*" closer-re) current)
            (setq closed t))
           ((string-match closer-re current)
            (let ((before (string-trim-right (substring current 0 (match-beginning 0)))))
              (unless (string-empty-p before) (push before text)))
            (setq closed t))
           (t (push current text))))
        (cl-incf cursor))))
    (let ((raw (string-join (nreverse text) "\n")))
      (cons (list :type 'display-math
                  :raw raw
                  :text (etaf-org--tex-to-unicode raw))
            cursor))))

;;; ---------------------------------------------------------------------------
;;; Directives, depth-counting containers, markers & dynamic blocks
;;; ---------------------------------------------------------------------------

(provide 'etaf-org-parse-blocks)
;;; etaf-org-parse-blocks.el ends here
