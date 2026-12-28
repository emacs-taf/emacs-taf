;;; etaf-doc-markdown-inline.el --- Markdown inline parser & extensions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Inline Markdown parser and extension recognizers for `etaf-doc'.
;; Records `:source-span (BEG . END)' provenance on parsed inline nodes
;; whenever called with an anchored base source offset.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc-markdown-syntax)

(defconst etaf-doc-markdown-inline-extensions
  '((mark ?= etaf-doc-markdown--try-mark)
    (plot ?! etaf-doc-markdown--try-plot)
    (comment ?% etaf-doc-markdown--try-comment)
    (wiki-link ?\[ etaf-doc-markdown--try-wiki-link)
    (annotation ?\[ etaf-doc-markdown--try-annotation)
    (math ?$ etaf-doc-markdown--try-math)
    (subscript ?~ etaf-doc-markdown--try-subscript)
    (superscript ?^ etaf-doc-markdown--try-superscript)
    (abbreviation nil etaf-doc-markdown--try-abbreviation)
    (emoji ?: etaf-doc-markdown--try-emoji)
    (icon ?: etaf-doc-markdown--try-icon)
    (kbd ?: etaf-doc-markdown--try-kbd)
    (badge ?: etaf-doc-markdown--try-badge)
    (color-chip ?: etaf-doc-markdown--try-color-chip)
    (symbol ?: etaf-doc-markdown--try-symbol))
  "Inline syntax this module adds, as (NAME TRIGGER-CHAR RECOGNIZER).")

(defun etaf-doc-markdown--inline-extension (text position end)
  "Return (NODE . NEXT) when an enabled extension claims POSITION in TEXT."
  (let* ((char (aref text position))
         (word-start (or (>= char 128)
                         (and (>= char ?A) (<= char ?Z))
                         (and (>= char ?a) (<= char ?z))))
         (result nil))
    (dolist (entry etaf-doc-markdown-inline-extensions)
      (when (and (not result)
                 (etaf-doc-markdown-extension-p (car entry))
                 (if (nth 1 entry)
                     (eq char (nth 1 entry))
                   word-start))
        (setq result (funcall (nth 2 entry) text position end))))
    result))

(defun etaf-doc-markdown--with-span (node rel-beg rel-end)
  "Attach `:source-span' to NODE from REL-BEG..REL-END when anchored."
  (let ((base etaf-doc-markdown--inline-base))
    (if (and (integerp base) (listp node) (not (plist-member node :source-span)))
        (append node (list :source-span (cons (+ base rel-beg) (+ base rel-end))))
      node)))

(defun etaf-doc-markdown--sub-base (rel-offset)
  "Return shifted source offset for REL-OFFSET inside current inline text."
  (and (integerp etaf-doc-markdown--inline-base)
       (+ etaf-doc-markdown--inline-base rel-offset)))

;;; ---------------------------------------------------------------------------
;;; Core inline helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--delimiter-run (text index char)
  "Return the length of the run of CHAR at INDEX in TEXT."
  (let ((length 0))
    (while (and (< (+ index length) (length text))
                (eq (aref text (+ index length)) char))
      (setq length (1+ length)))
    length))

(defun etaf-doc-markdown--skip-code-span (text index end)
  "Advance INDEX past a backtick code span in TEXT up to END."
  (let ((span (etaf-doc-markdown--try-code-span text index end)))
    (if span
        (cdr span)
      (+ index (etaf-doc-markdown--delimiter-run text index ?`)))))

(defun etaf-doc-markdown--emphasis-close (text from char end)
  "Find a closing run of CHAR in TEXT searching from FROM to END.
Return (START END LENGTH) of the closing delimiter run, or nil."
  (let ((index from)
        (found nil))
    (while (and (< index end) (not found))
      (let ((ch (aref text index)))
        (cond
         ((and (eq ch ?\\)
               (< (1+ index) end)
               (etaf-doc-markdown--punctuation-p (aref text (1+ index))))
          (setq index (+ index 2)))
         ((eq ch ?`)
          (setq index (etaf-doc-markdown--skip-code-span text index end)))
         ((eq ch char)
          (let* ((length (etaf-doc-markdown--delimiter-run text index char))
                 (before (and (> index 0) (aref text (1- index))))
                 (after (and (< (+ index length) end)
                             (aref text (+ index length))))
                 (before-space (or (null before) (memq before '(?\s ?\t ?\n))))
                 (after-space (or (null after) (memq after '(?\s ?\t ?\n))))
                 (before-punct (etaf-doc-markdown--punctuation-p before))
                 (after-punct (etaf-doc-markdown--punctuation-p after))
                 (right-flanking (and (not before-space)
                                      (or (not before-punct)
                                          after-space
                                          after-punct))))
            (if (and right-flanking
                     (or (not (eq char ?_))
                         after-space
                         after-punct))
                (setq found (list index (+ index length) length))
              (setq index (+ index length)))))
         (t (setq index (1+ index))))))
    found))

(defun etaf-doc-markdown--emphasis-can-open-p (text position end char run)
  "Return non-nil when a delimiter run at POSITION can open emphasis."
  (let* ((before (and (> position 0) (aref text (1- position))))
         (after (and (< (+ position run) end) (aref text (+ position run))))
         (before-space (or (null before) (memq before '(?\s ?\t ?\n))))
         (after-space (or (null after) (memq after '(?\s ?\t ?\n))))
         (before-punct (etaf-doc-markdown--punctuation-p before))
         (after-punct (etaf-doc-markdown--punctuation-p after))
         (left-flanking (and (not after-space)
                             (or (not after-punct)
                                 before-space
                                 before-punct))))
    (if (eq char ?_)
        (and left-flanking
             (or (not (and (not before-space)
                           (or (not before-punct) after-space after-punct)))
                 before-punct))
      left-flanking)))

(defun etaf-doc-markdown--find-closing-bracket (text from end)
  "Return the index of the `]' matching the `[' before FROM, or nil."
  (if (and (hash-table-p etaf-doc-markdown--bracket-pairs) (> from 0))
      (let ((hit (gethash (1- from) etaf-doc-markdown--bracket-pairs)))
        (and hit (< hit end) hit))
    (let ((depth 0) (index from) (found nil))
      (while (and (< index end) (not found))
        (let ((char (aref text index)))
          (cond ((eq char ?\[) (setq depth (1+ depth)))
                ((eq char ?\])
                 (if (= depth 0) (setq found index) (setq depth (1- depth))))
                ((eq char ?\\) (setq index (1+ index)))))
        (setq index (1+ index)))
      found)))

(defun etaf-doc-markdown--parse-destination (text from end)
  "Parse a link destination at FROM in TEXT up to END.
Return (URL TITLE NEXT) or nil."
  (when (and (< from end) (eq (aref text from) ?\())
    (let ((index (1+ from)))
      (while (and (< index end) (memq (aref text index) '(?\s ?\t ?\n)))
        (setq index (1+ index)))
      (let ((url nil)
            (title nil)
            (next nil))
        (cond
         ((and (< index end) (eq (aref text index) ?<))
          (let ((close (cl-position ?> text :start (1+ index) :end end)))
            (when close
              (setq url (substring text (1+ index) close)
                    index (1+ close)))))
         (t
          (let ((start index)
                (depth 0))
            (while (and (< index end)
                        (not (and (= depth 0)
                                  (memq (aref text index) '(?\s ?\t ?\n ?\))))))
              (cond ((eq (aref text index) ?\() (setq depth (1+ depth)))
                    ((eq (aref text index) ?\)) (setq depth (1- depth)))
                    ((eq (aref text index) ?\\) (setq index (1+ index))))
              (setq index (1+ index)))
            (when (> index start)
              (setq url (substring text start index))))))
        (when url
          (while (and (< index end) (memq (aref text index) '(?\s ?\t ?\n)))
            (setq index (1+ index)))
          (when (and (< index end)
                     (memq (aref text index) '(?\" ?\' ?\()))
            (let* ((open (aref text index))
                   (close (if (eq open ?\() ?\) open))
                   (title-end (cl-position close text :start (1+ index) :end end)))
              (when title-end
                (setq title (substring text (1+ index) title-end)
                      index (1+ title-end)))))
          (while (and (< index end) (memq (aref text index) '(?\s ?\t ?\n)))
            (setq index (1+ index)))
          (when (and (< index end) (eq (aref text index) ?\)))
            (setq next (1+ index))))
        (when (and url next)
          (list url title next))))))

(defun etaf-doc-markdown--make-link-or-image (image url title label label-pos)
  "Build an image or link AST node for LABEL at LABEL-POS."
  (let ((parsed (etaf-doc-markdown--parse-inlines
                 label (etaf-doc-markdown--sub-base label-pos))))
    (if image
        (list :type 'image :url url :title title
              :alt (etaf-doc-markdown--plain-text parsed))
      (list :type 'link :url url :title title :children parsed))))

(defun etaf-doc-markdown--try-bracket (text position end)
  "Parse a link, image or footnote reference at POSITION in TEXT.
Return (NODE . NEXT) or nil."
  (unless (and (integerp etaf-doc-markdown--last-rbracket)
               (<= etaf-doc-markdown--last-rbracket position))
    (cond
     ((and (etaf-doc-markdown--feature-p :footnotes)
           (< (1+ position) end)
           (eq (aref text (1+ position)) ?^))
      (let* ((close (cl-position ?\] text :start (+ position 2) :end end))
             (label (and close (substring text (+ position 2) close))))
        (when (and close (>= (length label) 1))
          (cons (etaf-doc-markdown--with-span
                 (list :type 'footnote-ref :label label) position (1+ close))
                (1+ close)))))
     (t
      (let* ((image (and (> position 0) (eq (aref text (1- position)) ?!)))
             (close (etaf-doc-markdown--find-closing-bracket text (1+ position) end)))
        (when close
          (let ((label (substring text (1+ position) close))
                (label-pos (1+ position))
                (after (1+ close))
                (node nil)
                (next nil))
            (cond
             ((and (< after end) (eq (aref text after) ?\())
              (when-let* ((dest (etaf-doc-markdown--parse-destination text after end)))
                (setq next (nth 2 dest)
                      node (etaf-doc-markdown--make-link-or-image
                            image (nth 0 dest) (nth 1 dest) label label-pos))))
             ((and (< after end) (eq (aref text after) ?\[))
              (when-let* ((ref-close (etaf-doc-markdown--find-closing-bracket
                                      text (1+ after) end))
                          (ref-label (substring text (1+ after) ref-close))
                          (key (downcase (string-trim
                                          (if (string-empty-p ref-label) label ref-label))))
                          (def (gethash key etaf-doc-markdown--refs)))
                (setq next (1+ ref-close)
                      node (etaf-doc-markdown--make-link-or-image
                            image (car def) (cdr def) label label-pos))))
             (t
              (when-let* ((key (downcase (string-trim label)))
                          (def (gethash key etaf-doc-markdown--refs)))
                (setq next after
                      node (if image
                               (list :type 'image :url (car def)
                                     :title (cdr def) :alt label)
                             (etaf-doc-markdown--make-link-or-image
                              nil (car def) (cdr def) label label-pos))))))
            (when (and node next)
              (cons (etaf-doc-markdown--with-span
                     node (if image (1- position) position) next)
                    next)))))))))

(defun etaf-doc-markdown--try-code-span (text position end)
  "Parse a code span at POSITION in TEXT up to END.
Return (NODE . NEXT) or nil."
  (let* ((run (etaf-doc-markdown--delimiter-run text position ?`))
         (search (+ position run))
         (found nil))
    (while (and (< search end) (not found))
      (if (and (eq (aref text search) ?`)
               (= (etaf-doc-markdown--delimiter-run text search ?`) run))
          (setq found search)
        (setq search (1+ search))))
    (when found
      (let* ((code-beg (+ position run))
             (code-end found)
             (code (substring text code-beg code-end)))
        (when (and (>= (length code) 2)
                   (eq (aref code 0) ?\s)
                   (eq (aref code (1- (length code))) ?\s)
                   (not (string-blank-p code)))
          (setq code (substring code 1 -1)
                code-beg (1+ code-beg)
                code-end (1- code-end)))
        (cons (etaf-doc-markdown--with-span
               (list :type 'code :text code) code-beg code-end)
              (+ found run))))))

(defun etaf-doc-markdown--try-bare-url (text position end)
  "Parse a GFM bare URL at POSITION in TEXT up to END."
  (when (and (or (= position 0)
                 (not (etaf-doc-markdown--word-char-p (aref text (1- position)))))
             (etaf-doc-markdown--bare-url-prefix-p text position end)
             (string-match "[^ \t\n<>]+" text position)
             (= (match-beginning 0) position))
    (let* ((matched (match-string 0 text))
           (start (match-beginning 0))
           (finish (match-end 0)))
      (while (and (> (length matched) 1)
                  (string-match-p "[.,:;!?]\\'" matched))
        (setq matched (substring matched 0 -1)
              finish (1- finish)))
      (while (and (> (length matched) 1)
                  (string-suffix-p ")" matched)
                  (> (cl-count ?\) matched) (cl-count ?\( matched)))
        (setq matched (substring matched 0 -1)
              finish (1- finish)))
      (let ((min-len (cond ((string-prefix-p "https://" matched) 8)
                           ((string-prefix-p "http://" matched) 7)
                           (t 4))))
        (when (> (length matched) min-len)
          (cons (list :type 'link
                      :url (if (string-prefix-p "www." matched)
                               (concat "http://" matched)
                             matched)
                      :title nil
                      :children (list (etaf-doc-markdown--with-span
                                       (list :type 'text :text matched)
                                       start finish)))
                finish))))))

(defun etaf-doc-markdown--find-double-delimiter (text from char end)
  "Return offset of closing CHAR+CHAR in TEXT from FROM up to END, or nil."
  (let ((index from)
        (found nil))
    (while (and (< (1+ index) end) (not found))
      (let ((ch (aref text index)))
        (cond
         ((and (eq ch ?\\)
               (etaf-doc-markdown--punctuation-p (aref text (1+ index))))
          (setq index (+ index 2)))
         ((eq ch ?`)
          (setq index (etaf-doc-markdown--skip-code-span text index end)))
         ((and (eq ch char) (eq (aref text (1+ index)) char))
          (setq found index))
         (t (setq index (1+ index))))))
    found))

(defun etaf-doc-markdown--try-strike (text position end)
  "Parse strikethrough at POSITION in TEXT up to END."
  (when (and (< (+ position 2) end)
             (eq (aref text (1+ position)) ?~))
    (let ((close (etaf-doc-markdown--find-double-delimiter
                  text (+ position 2) ?~ end)))
      (when (and close (> close (+ position 2)))
        (cons (list :type 'strike
                    :children (etaf-doc-markdown--parse-inlines
                               (substring text (+ position 2) close)
                               (etaf-doc-markdown--sub-base (+ position 2))))
              (+ close 2))))))

(defun etaf-doc-markdown--try-emphasis (text position end)
  "Parse emphasis or strong emphasis at POSITION in TEXT up to END."
  (let* ((char (aref text position))
         (run (min 3 (etaf-doc-markdown--delimiter-run text position char))))
    (when (etaf-doc-markdown--emphasis-can-open-p text position end char run)
      (let ((close (etaf-doc-markdown--emphasis-close text (+ position run)
                                                    char end)))
        (when (and close (> (nth 0 close) (+ position run)))
          (let* ((strong (and (>= run 2) (>= (nth 2 close) 2)))
                 (triple (and (>= run 3) (>= (nth 2 close) 3)))
                 (width (cond (triple 3) (strong 2) (t 1)))
                 (inner-start (+ position width))
                 (inner (substring text inner-start (nth 0 close)))
                 (children (etaf-doc-markdown--parse-inlines
                            inner (etaf-doc-markdown--sub-base inner-start)))
                 (node (cond
                        (triple (list :type 'emph
                                      :children (list (list :type 'strong
                                                            :children children))))
                        (strong (list :type 'strong :children children))
                        (t (list :type 'emph :children children)))))
            (cons node (+ (nth 0 close) width))))))))

(defun etaf-doc-markdown--try-angle (text position end)
  "Parse an autolink or raw inline HTML at POSITION in TEXT up to END."
  (let ((close (cl-position ?> text :start (1+ position) :end end)))
    (when close
      (let* ((inner (substring text (1+ position) close))
             (url (cond ((string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*:[^ \t]*\\'" inner)
                         inner)
                        ((string-match-p "\\`[^ @<>]+@[^ @<>]+\\.[^ @<>]+\\'" inner)
                         (concat "mailto:" inner))
                        (t nil))))
        (cond
         (url (cons (list :type 'autolink
                          :url url
                          :children (list (etaf-doc-markdown--with-span
                                           (list :type 'text :text inner)
                                           (1+ position) close)))
                    (1+ close)))
         ((string-match-p "\\`/?[a-zA-Z!][^>]*\\'" inner)
          (cons (etaf-doc-markdown--with-span
                 (list :type 'html :text (substring text position (1+ close)))
                 position (1+ close))
                (1+ close)))
         (t nil))))))

(defun etaf-doc-markdown--try-entity (text position end)
  "Parse a character reference at POSITION in TEXT up to END."
  (let ((semicolon (cl-position ?\; text :start position :end end)))
    (when (and semicolon (<= (- semicolon position) 32))
      (let ((decoded (etaf-doc-markdown--decode-entity
                      (substring text (1+ position) semicolon))))
        (when decoded
          (cons decoded (1+ semicolon)))))))

;;; ---------------------------------------------------------------------------
;;; Inline extension recognizers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--script-at (text position end marker table type)
  "Return (NODE . NEXT) for a TYPE run marked by MARKER at POSITION."
  (let ((start (1+ position)))
    (when (and (< start end)
               (not (memq (aref text start) '(?\s ?\t ?\n)))
               (not (eq (aref text start) marker)))
      (let ((index start)
            (close nil))
        (while (and (< index end) (not close))
          (let ((char (aref text index)))
            (cond
             ((eq char ?\n) (setq index end))
             ((and (eq char marker)
                   (> index start)
                   (not (memq (aref text (1- index)) '(?\s ?\t)))
                   (or (>= (1+ index) end)
                       (not (eq (aref text (1+ index)) marker))))
              (setq close index))
             (t (setq index (1+ index))))))
        (when close
          (let ((content (substring text start close)))
            (when-let* ((rendered (etaf-doc-markdown--script-text content table)))
              (cons (etaf-doc-markdown--with-span
                     (list :type type :text content :rendered rendered)
                     start close)
                    (1+ close)))))))))

(defun etaf-doc-markdown--try-subscript (text position end)
  "Return (NODE . NEXT) for a `~text~' subscript at POSITION."
  (etaf-doc-markdown--script-at text position end ?~
                                etaf-doc-markdown-subscript-table 'subscript))

(defun etaf-doc-markdown--try-superscript (text position end)
  "Return (NODE . NEXT) for a `^text^' superscript at POSITION."
  (etaf-doc-markdown--script-at text position end ?^
                                etaf-doc-markdown-superscript-table 'superscript))

(defun etaf-doc-markdown--math-close (text from end)
  "Return the index of the `$' closing a formula starting at FROM."
  (let ((index from)
        (close nil))
    (while (and (< index end) (not close))
      (let ((char (aref text index)))
        (cond
         ((eq char ?\n) (setq index end))
         ((and (eq char ?$)
               (> index from)
               (not (memq (aref text (1- index)) '(?\s ?\t)))
               (or (>= (1+ index) end)
                   (not (and (>= (aref text (1+ index)) ?0)
                             (<= (aref text (1+ index)) ?9)))))
          (setq close index))
         (t (setq index (1+ index))))))
    close))

(defun etaf-doc-markdown--try-math (text position end)
  "Return (NODE . NEXT) for a `$...$' formula at POSITION."
  (let ((start (1+ position)))
    (when (and (< start end)
               (not (memq (aref text start) '(?\s ?\t ?\n ?$))))
      (when-let* ((close (etaf-doc-markdown--math-close text start end)))
        (cons (etaf-doc-markdown--with-span
               (list :type 'math :display nil :text (substring text start close))
               start close)
              (1+ close))))))

(defun etaf-doc-markdown--try-emoji (text position end)
  "Return (NODE . NEXT) for a `:name:' shortcode at POSITION in TEXT."
  (let ((start (1+ position)))
    (when (and (< start end)
               (or (= position 0)
                   (not (etaf-doc-markdown--word-char-p (aref text (1- position)))))
               (let ((char (aref text start)))
                 (or (and (>= char ?a) (<= char ?z))
                     (and (>= char ?A) (<= char ?Z))
                     (and (>= char ?0) (<= char ?9))
                     (memq char '(?+ ?-)))))
      (let ((index start))
        (while (and (< index end)
                    (let ((char (aref text index)))
                      (or (and (>= char ?a) (<= char ?z))
                          (and (>= char ?A) (<= char ?Z))
                          (and (>= char ?0) (<= char ?9))
                          (memq char '(?_ ?- ?+)))))
          (setq index (1+ index)))
        (when (and (< index end)
                   (eq (aref text index) ?:)
                   (> index start)
                   (or (= (1+ index) end)
                       (not (etaf-doc-markdown--word-char-p (aref text (1+ index))))))
          (let* ((name (downcase (substring text start index)))
                 (char (cdr (assoc name etaf-doc-markdown-emoji))))
            (when char
              (cons (etaf-doc-markdown--with-span
                     (list :type 'emoji :text (substring text position (1+ index))
                           :char char)
                     position (1+ index))
                    (1+ index)))))))))

(defun etaf-doc-markdown--inline-class (text position end)
  "Return (CLASS . NEXT) for a `{.name}' after POSITION in TEXT."
  (if (and (< position end)
           (eq (aref text position) ?{))
      (let ((close (cl-position ?} text :start position :end end)))
        (if (and close
                 (string-match-p "\\`\\.[a-zA-Z0-9_-]+\\'"
                                 (substring text (1+ position) close)))
            (cons (substring text (+ position 2) close) (1+ close))
          (cons nil position)))
    (cons nil position)))

(defun etaf-doc-markdown--try-mark (text position end)
  "Return (NODE . NEXT) for `==text==' at POSITION in TEXT."
  (when (and (<= (+ position 2) end)
             (eq (aref text position) ?=)
             (eq (aref text (1+ position)) ?=))
    (let* ((start (+ position 2))
           (close (etaf-doc-markdown--find-double-delimiter text start ?= end)))
      (when (and close (< close end) (> close start)
                 (not (memq (aref text start) '(?\s ?\t)))
                 (not (memq (aref text (1- close)) '(?\s ?\t))))
        (let* ((class (etaf-doc-markdown--inline-class text (+ close 2) end))
               (content (substring text start close)))
          (cons (list :type 'mark
                      :class (car class)
                      :text (substring text position (cdr class))
                      :children (etaf-doc-markdown--parse-inlines
                                 content (etaf-doc-markdown--sub-base start)))
                (cdr class)))))))

(defun etaf-doc-markdown--try-icon (text position end)
  "Return (NODE . NEXT) for an `::name::' icon at POSITION in TEXT."
  (when (and (<= (+ position 4) end)
             (eq (aref text position) ?:)
             (eq (aref text (1+ position)) ?:))
    (let* ((start (+ position 2))
           (close (string-match "::" text start)))
      (when (and close (< close end) (> close start))
        (let ((name (substring text start close)))
          (when (string-match-p "\\`[a-zA-Z0-9_.:-]+\\'" name)
            (cons (etaf-doc-markdown--with-span
                   (list :type 'icon :name name
                         :text (substring text position (+ close 2)))
                   position (+ close 2))
                  (+ close 2))))))))

(defun etaf-doc-markdown--try-kbd (text position end)
  "Return (NODE . NEXT) for a `:kbd[KEY+KEY]' group at POSITION in TEXT."
  (when (and (<= (+ position 5) end)
             (eq (aref text position) ?:)
             (string-match-p "\\`kbd\\["
                             (substring text (1+ position) (+ position 5))))
    (let* ((start (+ position 5))
           (close (cl-position ?\] text :start start :end end)))
      (when (and close (> close start))
        (let ((keys (mapcar #'string-trim
                            (split-string (substring text start close)
                                          "[+]" t " "))))
          (when keys
            (cons (etaf-doc-markdown--with-span
                   (list :type 'kbd :keys keys
                         :text (substring text position (1+ close)))
                   position (1+ close))
                  (1+ close))))))))

(defun etaf-doc-markdown--try-plot (text position end)
  "Return (NODE . NEXT) for `!!spoiler!!' hidden text at POSITION in TEXT."
  (when (and (<= (+ position 2) end)
             (eq (aref text position) ?!)
             (eq (aref text (1+ position)) ?!))
    (let* ((start (+ position 2))
           (close (etaf-doc-markdown--find-double-delimiter text start ?! end)))
      (when (and close (< close end) (> close start)
                 (not (memq (aref text start) '(?\s ?\t ?\n)))
                 (not (memq (aref text (1- close)) '(?\s ?\t ?\n))))
        (let* ((class (etaf-doc-markdown--inline-class text (+ close 2) end))
               (content (substring text start close)))
          (cons (etaf-doc-markdown--with-span
                 (list :type 'plot
                       :class (car class)
                       :text (substring text position (cdr class))
                       :children (etaf-doc-markdown--parse-inlines
                                  content (etaf-doc-markdown--sub-base start)))
                 position (cdr class))
                (cdr class)))))))

(defun etaf-doc-markdown--try-comment (text position end)
  "Return (NODE . NEXT) for an Obsidian inline `%%comment%%' at POSITION."
  (when (and (<= (+ position 2) end)
             (eq (aref text position) ?%)
             (eq (aref text (1+ position)) ?%))
    (let* ((start (+ position 2))
           (close (etaf-doc-markdown--find-double-delimiter text start ?% end)))
      (when (and close (< close end) (>= close start))
        (cons (list :type 'comment
                    :text (substring text position (+ close 2)))
              (+ close 2))))))

(defun etaf-doc-markdown--try-wiki-link (text position end)
  "Return (NODE . NEXT) for `[[target#anchor|alias]]' at POSITION in TEXT."
  (when (and (not (and (integerp etaf-doc-markdown--last-rbracket)
                       (<= etaf-doc-markdown--last-rbracket (1+ position))))
             (<= (+ position 4) end)
             (eq (aref text position) ?\[)
             (eq (aref text (1+ position)) ?\[))
    (let* ((start (+ position 2))
           (close (etaf-doc-markdown--find-double-delimiter text start ?\] end)))
      (when (and close (> close start)
                 (not (string-search "\n" (substring text start close))))
        (let* ((inner (string-trim (substring text start close)))
               (bar (string-search "|" inner))
               (dest (string-trim (if bar (substring inner 0 bar) inner)))
               (alias (and bar (string-trim (substring inner (1+ bar)))))
               (hash (string-search "#" dest))
               (target (string-trim (if hash (substring dest 0 hash) dest)))
               (anchor (and hash (string-trim (substring dest (1+ hash)))))
               (label (cond
                       ((and alias (not (string-empty-p alias))) alias)
                       ((and (not (string-empty-p target))
                             anchor (not (string-empty-p anchor)))
                        (format "%s › %s" target anchor))
                       ((not (string-empty-p target)) target)
                       ((and anchor (not (string-empty-p anchor))) anchor)
                       (t inner))))
          (unless (string-empty-p dest)
            (cons (etaf-doc-markdown--with-span
                   (list :type 'wiki-link
                         :target target :anchor anchor :label label
                         :text (substring text position (+ close 2)))
                   position (+ close 2))
                  (+ close 2))))))))

(defun etaf-doc-markdown--try-annotation (text position end)
  "Return (NODE . NEXT) for a defined `[+label]' annotation at POSITION."
  (when (and (not (and (integerp etaf-doc-markdown--last-rbracket)
                       (<= etaf-doc-markdown--last-rbracket position)))
             (<= (+ position 3) end)
             (eq (aref text position) ?\[)
             (eq (aref text (1+ position)) ?+))
    (let ((close (cl-position ?\] text :start (+ position 2) :end end)))
      (when (and close (> close (+ position 2)))
        (let ((label (string-trim (substring text (+ position 2) close))))
          (when (and (not (string-empty-p label))
                     (hash-table-p etaf-doc-markdown--annotations)
                     (gethash label etaf-doc-markdown--annotations))
            (cons (etaf-doc-markdown--with-span
                   (list :type 'annotation-ref :label label
                         :text (substring text position (1+ close)))
                   position (1+ close))
                  (1+ close))))))))

(defun etaf-doc-markdown--try-color-chip (text position end)
  "Return (NODE . NEXT) for `:color[#4493f8]' at POSITION in TEXT."
  (when (and (<= (+ position 11) end)
             (eq (aref text position) ?:)
             (string-prefix-p "color[" (substring text (1+ position) (min end (+ position 8)))))
    (let* ((start (+ position 7))
           (close (cl-position ?\] text :start start :end end)))
      (when (and close (> close start))
        (let ((hex (string-trim (substring text start close))))
          (when (string-match-p "\\`#\\(?:[[:xdigit:]]\\{3\\}\\|[[:xdigit:]]\\{6\\}\\)\\'" hex)
            (cons (etaf-doc-markdown--with-span
                   (list :type 'color-chip :color hex
                         :text (substring text position (1+ close)))
                   position (1+ close))
                  (1+ close))))))))

(defun etaf-doc-markdown--try-symbol (text position end)
  "Return (NODE . NEXT) for `:sym[name]' Emacs symbol chip at POSITION."
  (when (and (<= (+ position 7) end)
             (eq (aref text position) ?:)
             (string-prefix-p "sym[" (substring text (1+ position) (min end (+ position 6)))))
    (let* ((start (+ position 5))
           (close (cl-position ?\] text :start start :end end)))
      (when (and close (> close start))
        (let ((name (string-trim (substring text start close))))
          (when (string-match-p "\\`[^[:space:]]+\\'" name)
            (cons (etaf-doc-markdown--with-span
                   (list :type 'symbol :name name
                         :text (substring text position (1+ close)))
                   position (1+ close))
                  (1+ close))))))))

(defun etaf-doc-markdown--try-badge (text position end)
  "Return (NODE . NEXT) for a `:badge[TEXT]' badge at POSITION in TEXT."
  (when (and (<= (+ position 7) end)
             (eq (aref text position) ?:)
             (string-match-p "\\`badge\\["
                             (substring text (1+ position) (+ position 7))))
    (let* ((start (+ position 7))
           (close (cl-position ?\] text :start start :end end)))
      (when (and close (> close start))
        (let* ((content (substring text start close))
               (variant (etaf-doc-markdown--inline-class text (1+ close) end)))
          (cons (etaf-doc-markdown--with-span
                 (list :type 'badge
                       :text (substring text position (cdr variant))
                       :content content
                       :variant (car variant))
                 position (cdr variant))
                (cdr variant)))))))

(defun etaf-doc-markdown--try-abbreviation (text position end)
  "Return (NODE . NEXT) for a defined abbreviation starting at POSITION."
  (let ((table etaf-doc-markdown--abbreviations)
        (best nil))
    (when (and (hash-table-p table)
               (> (hash-table-count table) 0)
               (or (= position 0)
                   (not (etaf-doc-markdown--word-char-p
                         (aref text (1- position))))))
      (let* ((idx (or etaf-doc-markdown--abbr-index
                      (setq etaf-doc-markdown--abbr-index
                            (etaf-doc-markdown--build-abbr-index table))))
             (bucket (gethash (aref text position) idx)))
        (while (and bucket (not best))
          (let* ((entry (pop bucket))
                 (word (car entry))
                 (stop (+ position (length word))))
            (when (and (<= stop end)
                       (eq t (compare-strings word 0 nil text position stop))
                       (or (= stop end)
                           (not (etaf-doc-markdown--word-char-p
                                 (aref text stop)))))
              (setq best entry))))))
    (when best
      (let ((stop (+ position (length (car best)))))
        (cons (etaf-doc-markdown--with-span
               (list :type 'abbreviation :text (car best) :title (cdr best))
               position stop)
              stop)))))

;;; ---------------------------------------------------------------------------
;;; Main inline loop
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--merge-text-p (prev node)
  "Return non-nil when text NODE can merge into PREV without losing spans."
  (and prev
       (eq (plist-get prev :type) 'text)
       (eq (plist-get node :type) 'text)
       (not (string-suffix-p "\n" (plist-get prev :text)))
       (let ((s1 (plist-get prev :source-span))
             (s2 (plist-get node :source-span)))
         (cond
          ((and (null s1) (null s2)) t)
          ((and (consp s1) (consp s2))
           (and (= (- (cdr s1) (car s1)) (length (plist-get prev :text)))
                (= (- (cdr s2) (car s2)) (length (plist-get node :text)))
                (= (cdr s1) (car s2))))
          (t nil)))))

(defun etaf-doc-markdown--dispatch-inline (text position end)
  "Try inline extension or core syntax recognizer at POSITION in TEXT."
  (or (etaf-doc-markdown--inline-extension text position end)
      (pcase (aref text position)
        (?` (etaf-doc-markdown--try-code-span text position end))
        (?\[ (etaf-doc-markdown--try-bracket text position end))
        (?! (and (< (1+ position) end)
                 (eq (aref text (1+ position)) ?\[)
                 (etaf-doc-markdown--try-bracket text (1+ position) end)))
        (?< (etaf-doc-markdown--try-angle text position end))
        (?& (etaf-doc-markdown--try-entity text position end))
        ((or ?h ?w)
         (and (etaf-doc-markdown--feature-p :autolinks)
              (etaf-doc-markdown--try-bare-url text position end)))
        (?~ (and (etaf-doc-markdown--feature-p :strikethrough)
                 (etaf-doc-markdown--try-strike text position end)))
        ((or ?* ?_) (etaf-doc-markdown--try-emphasis text position end))
        (_ nil))))

(defun etaf-doc-markdown--parse-inlines (text &optional base-offset)
  "Parse markdown inline TEXT into a list of inline nodes.
When BASE-OFFSET is an integer, attaches 0-based `:source-span (BEG . END)'
provenance to every parsed inline node."
  (let* ((bidx (etaf-doc-markdown--index-brackets text))
         (etaf-doc-markdown--bracket-pairs (car bidx))
         (etaf-doc-markdown--last-rbracket (cdr bidx))
         (etaf-doc-markdown--inline-base base-offset)
         (nodes nil)
         (position 0)
         (literal 0)
         (end (length text)))
    (cl-labels
        ((push-node (node)
           (if (etaf-doc-markdown--merge-text-p (car nodes) node)
               (let* ((prev (car nodes))
                      (s1 (plist-get prev :source-span))
                      (s2 (plist-get node :source-span))
                      (merged (plist-put (copy-sequence prev) :text
                                         (concat (plist-get prev :text)
                                                 (plist-get node :text)))))
                 (when (and s1 s2)
                   (setq merged (plist-put merged :source-span
                                           (cons (car s1) (cdr s2)))))
                 (setcar nodes merged))
             (push node nodes)))
         (flush ()
           (when (> position literal)
             (push-node (etaf-doc-markdown--with-span
                         (list :type 'text :text (substring text literal position))
                         literal position)))))
      (while (< position end)
        (let ((char (aref text position))
              (result (etaf-doc-markdown--dispatch-inline text position end)))
          (cond
           (result
            (flush)
            (let ((val (car result))
                  (next (cdr result)))
              (push-node (if (stringp val)
                             (etaf-doc-markdown--with-span
                              (list :type 'text :text val) position next)
                           (etaf-doc-markdown--with-span val position next)))
              (setq position next literal next)))
           ((and (eq char ?\n) (>= position 2)
                 (eq (aref text (- position 1)) ?\s)
                 (eq (aref text (- position 2)) ?\s))
            (when (> (- position 2) literal)
              (push-node (etaf-doc-markdown--with-span
                          (list :type 'text
                                :text (substring text literal (- position 2)))
                          literal (- position 2))))
            (push-node (etaf-doc-markdown--with-span
                        (list :type 'break :hard t) (- position 2) (1+ position)))
            (setq position (1+ position) literal position))
           ((eq char ?\n)
            (flush)
            (push-node (etaf-doc-markdown--with-span
                        (list :type 'break :hard nil) position (1+ position)))
            (setq position (1+ position) literal position))
           ((and (eq char ?\\) (< (1+ position) end)
                 (eq (aref text (1+ position)) ?\n))
            (flush)
            (push-node (etaf-doc-markdown--with-span
                        (list :type 'break :hard t) position (+ position 2)))
            (setq position (+ position 2) literal position))
           ((and (eq char ?\\) (< (1+ position) end)
                 (etaf-doc-markdown--punctuation-p (aref text (1+ position))))
            (flush)
            (push-node (etaf-doc-markdown--with-span
                        (list :type 'text
                              :text (char-to-string (aref text (1+ position))))
                        position (+ position 2)))
            (setq position (+ position 2) literal position))
           (t (setq position (1+ position))))))
      (flush)
      (nreverse nodes))))

(provide 'etaf-doc-markdown-inline)
;;; etaf-doc-markdown-inline.el ends here
