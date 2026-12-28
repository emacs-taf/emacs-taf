;;; etaf-doc-markdown-syntax.el --- Markdown syntax tables, dialects and line helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Leaf syntax module for `etaf-doc' Markdown parsing: error condition,
;; dialect/feature tables, line-level block recognizers, character/entity
;; helpers, emoji and script tables, and TeX plain-text math formatting.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(define-error 'etaf-doc-markdown-error "Markdown document error")

(defvar etaf-doc-markdown--refs nil
  "Link reference definitions of the document being parsed.")

(defvar etaf-doc-markdown--features nil
  "Extension feature flags of the document being parsed.")

(defvar etaf-doc-markdown--abbreviations nil
  "Abbreviation definitions of the document being parsed.")

(defvar etaf-doc-markdown--abbr-index nil
  "First-character hash index over `etaf-doc-markdown--abbreviations'.")

(defvar etaf-doc-markdown--bracket-pairs nil
  "Hash table mapping matched `[' indices to closing `]' in current inline.")

(defvar etaf-doc-markdown--last-rbracket nil
  "Index of last `]' in current inline text, or -1 when absent.")

(defvar etaf-doc-markdown--annotations nil
  "Annotation definitions of the document being parsed.")

(defvar etaf-doc-markdown--footnotes nil
  "Footnote definitions of the document being parsed.")

(defvar etaf-doc-markdown--inline-base nil
  "Current 0-based source offset for inline parsing, or nil when unanchored.")

(defconst etaf-doc-markdown-gfm-features
  '(:front-matter t :tables t :task-lists t
    :strikethrough t :autolinks t :footnotes t :alerts t)
  "The feature flags GitHub Flavored Markdown enables as a whole.")

(defconst etaf-doc-markdown-flavors
  `((commonmark . (:front-matter nil :tables nil :task-lists nil
                    :strikethrough nil :autolinks nil :footnotes nil
                    :alerts nil :extensions nil))
    (gfm . ,etaf-doc-markdown-gfm-features)
    (etaf . ,(append etaf-doc-markdown-gfm-features
                     '(:extensions (definition-list subscript superscript
                                    abbreviation math emoji mark icon kbd
                                    badge plot annotation wiki-link comment
                                    color-chip symbol)))))
  "Named markdown dialects and the syntax each one enables.")

(defcustom etaf-doc-markdown-flavor 'etaf
  "Default Markdown dialect of `etaf-doc-markdown-parse'.
A FLAVOR argument overrides it."
  :type '(choice (const :tag "ETAF dialect" etaf)
                 (const :tag "GitHub Flavored Markdown" gfm)
                 (const :tag "CommonMark only" commonmark)
                 (sexp :tag "Feature plist"))
  :group 'text)

(defun etaf-doc-markdown--features-for (flavor)
  "Return the feature plist for FLAVOR, signaling on unknown dialect names."
  (let* ((fallback (or etaf-doc-markdown-flavor 'etaf))
         (base (cdr (assq fallback etaf-doc-markdown-flavors))))
    (cond
     ((null flavor) (copy-sequence base))
     ((and (symbolp flavor) (assq flavor etaf-doc-markdown-flavors))
      (copy-sequence (cdr (assq flavor etaf-doc-markdown-flavors))))
     ((listp flavor)
      (let ((merged (copy-sequence base))
            (tail flavor))
        (while tail
          (setq merged (plist-put merged (pop tail) (pop tail))))
        merged))
     (t (signal 'etaf-doc-markdown-error
                (list (format "Unknown markdown flavor: %S" flavor)))))))

(defun etaf-doc-markdown--feature-p (key)
  "Return non-nil when the document being parsed enables feature KEY."
  (plist-get etaf-doc-markdown--features key))

(defun etaf-doc-markdown-extension-p (name)
  "Return non-nil when the document being parsed enables extension NAME.
NAME is a symbol from `etaf-doc-markdown-flavors' `:extensions' list."
  (and (memq name (plist-get etaf-doc-markdown--features :extensions)) t))

;;; ---------------------------------------------------------------------------
;;; Line helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--blank-line-p (line)
  "Return non-nil when LINE contains only whitespace."
  (string-match-p "\\`[ \t]*\\'" line))

(defun etaf-doc-markdown--indent (line)
  "Return LINE's leading space count with tabs counted as four columns."
  (let ((indent 0)
        (index 0))
    (while (and (< index (length line))
                (memq (aref line index) '(?\s ?\t)))
      (setq indent (+ indent (if (eq (aref line index) ?\t) 4 1)))
      (setq index (1+ index)))
    indent))

(defun etaf-doc-markdown--strip-indent-count (line count)
  "Return `(STRIPPED . CHARS-REMOVED)' removing up to COUNT indent columns."
  (let ((index 0)
        (removed 0))
    (while (and (< index (length line))
                (< removed count)
                (memq (aref line index) '(?\s ?\t)))
      (setq removed (+ removed (if (eq (aref line index) ?\t) 4 1)))
      (setq index (1+ index)))
    (cons (substring line index) index)))

(defun etaf-doc-markdown--strip-indent (line count)
  "Return LINE with up to COUNT leading columns of indentation removed."
  (car (etaf-doc-markdown--strip-indent-count line count)))

(defun etaf-doc-markdown--atx-heading-info (line)
  "Return `(LEVEL TEXT OFFSET)' when LINE is an ATX heading, else nil."
  (when (string-match "\\` ? ? ?\\(#\\{1,6\\}\\)\\(?:[ \t]+\\(.*?\\)\\|[ \t]*\\)[ \t]*#*[ \t]*\\'" line)
    (let* ((level (length (match-string 1 line)))
           (raw (or (match-string 2 line) ""))
           (raw-beg (or (match-beginning 2) (length line)))
           (no-tail (replace-regexp-in-string "[ \t]+#+[ \t]*\\'" "" raw))
           (trimmed (string-trim no-tail))
           (lead (if (string-match "\\`[ \t]*" no-tail) (match-end 0) 0)))
      (list level trimmed (+ raw-beg lead)))))

(defun etaf-doc-markdown--atx-heading (line)
  "Return (LEVEL . TEXT) when LINE is an ATX heading, else nil."
  (when-let* ((info (etaf-doc-markdown--atx-heading-info line)))
    (cons (nth 0 info) (nth 1 info))))

(defun etaf-doc-markdown--setext-level (line)
  "Return 1 or 2 when LINE is a Setext heading underline, else nil."
  (let ((trimmed (string-trim line)))
    (when (and (>= (length trimmed) 1)
               (string-match-p "\\`\\(=+\\|-+\\)\\'" trimmed))
      (if (eq (aref trimmed 0) ?=) 1 2))))

(defun etaf-doc-markdown--thematic-break-p (line)
  "Return non-nil when LINE is a thematic break."
  (let ((trimmed (replace-regexp-in-string "[ \t]" "" (string-trim line))))
    (and (>= (length trimmed) 3)
         (string-match-p "\\`\\(\\*+\\|-+\\|_+\\)\\'" trimmed))))

(defun etaf-doc-markdown--fence-start (line)
  "Return (INDENT MARKER-CHAR MARKER-LENGTH INFO) when LINE opens a fence."
  (when (string-match "\\` ? ? ?\\(`\\{3,\\}\\|~\\{3,\\}\\)\\(.*\\)\\'" line)
    (let ((fence (match-string 1 line)))
      (list (etaf-doc-markdown--indent line)
            (aref fence 0)
            (length fence)
            (string-trim (match-string 2 line))))))

(defun etaf-doc-markdown--fence-close-p (line char length)
  "Return non-nil when LINE closes a fence of CHAR repeated LENGTH times."
  (let ((trimmed (string-trim line)))
    (and (>= (length trimmed) length)
         (cl-every (lambda (candidate) (eq candidate char))
                   (string-to-list trimmed)))))

(defun etaf-doc-markdown--blockquote-strip (line)
  "Return `(CONTENT . OFFSET)' when LINE is a blockquote line, else nil."
  (when (string-match "\\` ? ? ?> ?\\(.*\\)\\'" line)
    (cons (match-string 1 line) (match-beginning 1))))

(defun etaf-doc-markdown--blockquote-line (line)
  "Return LINE's blockquote content, or nil when LINE is not a quote line."
  (car (etaf-doc-markdown--blockquote-strip line)))

(defun etaf-doc-markdown--list-marker (line)
  "Return (INDENT ORDERED START CONTENT-INDENT CONTENT DELIMITER CONTENT-COL)."
  (let ((indent (etaf-doc-markdown--indent line)))
    (when (< indent 4)
      (let ((rest (substring line indent)))
        (cond
         ((string-match "\\`\\([-+*]\\)\\(?:[ \t]+\\(.*\\)\\|\\'\\)\\'" rest)
          (list indent nil nil
                (+ indent (if (match-string 2 rest) 2 1))
                (or (match-string 2 rest) "")
                (match-string 1 rest)
                (+ indent (or (match-beginning 2) (length rest)))))
         ((string-match "\\`\\([0-9]\\{1,9\\}\\)\\([.)]\\)\\(?:[ \t]+\\(.*\\)\\|\\'\\)\\'" rest)
          (list indent t (string-to-number (match-string 1 rest))
                (+ indent (if (match-string 3 rest) 2 1))
                (or (match-string 3 rest) "")
                (match-string 2 rest)
                (+ indent (or (match-beginning 3) (length rest)))))
         (t nil))))))

(defun etaf-doc-markdown--table-delimiter-p (line)
  "Return non-nil when LINE is a table delimiter row."
  (let ((trimmed (string-trim line)))
    (and (string-match-p "|" trimmed)
         (string-match-p "\\`|?[ \t]*:?-+:?[ \t]*\\(?:|[ \t]*:?-+:?[ \t]*\\)*|?\\'" trimmed)
         (string-match-p "-" trimmed))))

(defun etaf-doc-markdown--footnote-def-info (line)
  "Return `(LABEL TEXT OFFSET)' when LINE defines a footnote."
  (when (string-match "\\` ? ? ?\\[\\^\\([^]]+\\)\\]:[ \t]*\\(.*\\)\\'" line)
    (list (match-string 1 line) (match-string 2 line) (match-beginning 2))))

(defun etaf-doc-markdown--footnote-definition (line)
  "Return (LABEL . TEXT) when LINE defines a footnote."
  (when-let* ((info (etaf-doc-markdown--footnote-def-info line)))
    (cons (nth 0 info) (nth 1 info))))

(defun etaf-doc-markdown--annotation-definition (line)
  "Return (LABEL . TEXT) when LINE defines an inline annotation `[+label]:'."
  (when (string-match "\\` ? ? ?\\[\\+\\([^]]+\\)\\]:[ \t]*\\(.*\\)\\'" line)
    (let ((label (match-string 1 line)) (body (match-string 2 line)))
      (cons (string-trim label) body))))

(defun etaf-doc-markdown--abbreviation-definition (line)
  "Return (WORD . TITLE) when LINE defines an abbreviation `*[WORD]: TITLE'."
  (when (string-match "\\` ? ? ?\\*\\[\\([^]]+\\)\\]:[ \t]+\\(.*\\)\\'" line)
    (cons (match-string 1 line) (string-trim (match-string 2 line)))))

(defun etaf-doc-markdown--definition-marker (line)
  "Return (TEXT INDENT) when LINE opens a definition, else nil."
  (when (and (stringp line)
             (string-match "\\` ? ? ?[:~][ \t]+\\(.*\\)\\'" line))
    (list (match-string 1 line) (match-beginning 1))))

(defun etaf-doc-markdown--math-block-start-p (line)
  "Return non-nil when LINE opens a display formula."
  (and line (string-match-p "\\` ? ? ?\\$\\$" line)))

(defun etaf-doc-markdown--comment-block-start-p (line)
  "Return non-nil when LINE opens an Obsidian `%%' comment block."
  (and line (string-match-p "\\` ? ? ?%%" line)))

(defun etaf-doc-markdown--reference-definition (line)
  "Return (LABEL URL TITLE) when LINE defines a link reference."
  (when (string-match "\\` ? ? ?\\[\\([^]]+\\)\\]:[ \t]*\\(.*\\)\\'" line)
    (let* ((raw-label (match-string 1 line))
           (raw-rest (match-string 2 line))
           (label (downcase (string-trim raw-label)))
           (rest (string-trim raw-rest))
           (url nil)
           (title nil))
      (unless (and (etaf-doc-markdown-extension-p 'annotation)
                   (string-prefix-p "+" raw-label))
        (when (and (not (string-empty-p rest))
                   (string-match
                    "\\`\\(?:<\\([^>]*\\)>\\|\\([^ \t]+\\)\\)\\(?:[ \t]+\\(?:\"\\([^\"]*\\)\"\\|'\\([^']*\\)'\\)\\)?[ \t]*\\'"
                    rest))
          (setq url (or (match-string 1 rest) (match-string 2 rest)))
          (setq title (or (match-string 3 rest) (match-string 4 rest)))
          (list label url title))))))

(defconst etaf-doc-markdown--html-block-tags
  '("address" "article" "aside" "base" "blockquote" "body" "caption" "center"
    "col" "colgroup" "dd" "details" "dialog" "dir" "div" "dl" "dt" "fieldset"
    "figcaption" "figure" "footer" "form" "frame" "frameset" "h1" "h2" "h3"
    "h4" "h5" "h6" "head" "header" "hr" "html" "iframe" "legend" "li" "link"
    "main" "menu" "menuitem" "nav" "noframes" "ol" "optgroup" "option" "p"
    "param" "search" "section" "summary" "table" "tbody" "td" "tfoot" "th"
    "thead" "title" "tr" "track" "ul" "video" "audio" "source" "img" "svg")
  "Tag names that open an HTML block.")

(defun etaf-doc-markdown--html-block-start-p (line)
  "Return non-nil when LINE opens a raw HTML block."
  (let ((trimmed (string-trim line)))
    (or (string-prefix-p "<!--" trimmed)
        (string-prefix-p "<!" trimmed)
        (string-prefix-p "<?" trimmed)
        (when (string-match "\\`</?\\([a-zA-Z][a-zA-Z0-9-]*\\)" trimmed)
          (member (downcase (match-string 1 trimmed))
                  etaf-doc-markdown--html-block-tags)))))

(defun etaf-doc-markdown--starts-block-p (line)
  "Return non-nil when LINE starts a block construct."
  (or (etaf-doc-markdown--blank-line-p line)
      (and (etaf-doc-markdown--atx-heading line) t)
      (etaf-doc-markdown--fence-start line)
      (etaf-doc-markdown--blockquote-line line)
      (etaf-doc-markdown--list-marker line)
      (etaf-doc-markdown--thematic-break-p line)
      (etaf-doc-markdown--footnote-definition line)
      (etaf-doc-markdown--reference-definition line)
      (etaf-doc-markdown--html-block-start-p line)
      (and (etaf-doc-markdown-extension-p 'definition-list)
           (etaf-doc-markdown--definition-marker line))
      (and (etaf-doc-markdown-extension-p 'math)
           (etaf-doc-markdown--math-block-start-p line))
      (and (etaf-doc-markdown-extension-p 'abbreviation)
           (etaf-doc-markdown--abbreviation-definition line))
      (and (etaf-doc-markdown-extension-p 'annotation)
           (etaf-doc-markdown--annotation-definition line))
      (and (etaf-doc-markdown-extension-p 'comment)
           (etaf-doc-markdown--comment-block-start-p line))
      (>= (etaf-doc-markdown--indent line) 4)))

(defun etaf-doc-markdown--split-table-row-spans (line &optional line-start)
  "Return list of `(CELL-TEXT . SOURCE-OFFSET)' for pipe table LINE.
SOURCE-OFFSET is an integer when LINE-START is given and the cell contains no
escaped pipe substitutions that shift offsets; nil otherwise."
  (let* ((lead-ws (if (string-match "\\`[ \t]*" line) (match-end 0) 0))
         (trimmed (string-trim line))
         (had-lead-pipe (string-prefix-p "|" trimmed))
         (inner (if had-lead-pipe (substring trimmed 1) trimmed))
         (inner (if (and (string-suffix-p "|" inner)
                         (not (string-suffix-p "\\|" inner)))
                    (substring inner 0 (1- (length inner)))
                  inner))
         (base (and (integerp line-start)
                    (+ line-start lead-ws (if had-lead-pipe 1 0))))
         (cells nil)
         (start 0)
         (index 0))
    (while (< index (length inner))
      (when (and (eq (aref inner index) ?|)
                 (not (and (> index 0) (eq (aref inner (1- index)) ?\\))))
        (push (cons (substring inner start index)
                    (and base (+ base start)))
              cells)
        (setq start (1+ index)))
      (setq index (1+ index)))
    (push (cons (substring inner start) (and base (+ base start))) cells)
    (mapcar (lambda (entry)
              (let* ((raw (car entry))
                     (raw-off (cdr entry))
                     (lws (if (string-match "\\`[ \t]*" raw) (match-end 0) 0))
                     (has-esc (string-search "\\|" raw))
                     (clean (string-trim (string-replace "\\|" "|" raw))))
                (cons clean
                      (when (and raw-off (not has-esc))
                        (+ raw-off lws)))))
            (nreverse cells))))

(defun etaf-doc-markdown--split-table-row (line)
  "Return LINE's table cells as a list of trimmed strings."
  (mapcar #'car (etaf-doc-markdown--split-table-row-spans line)))

(defun etaf-doc-markdown--table-alignments (line)
  "Return the alignment list described by delimiter LINE."
  (mapcar (lambda (cell)
            (let ((left (string-prefix-p ":" cell))
                  (right (string-suffix-p ":" cell)))
              (cond ((and left right) 'center)
                    (right 'right)
                    (left 'left)
                    (t nil))))
          (etaf-doc-markdown--split-table-row line)))

;;; ---------------------------------------------------------------------------
;;; Character, entity, plain-text, script, emoji and math tables
;;; ---------------------------------------------------------------------------

(defconst etaf-doc-markdown--entities
  '(("amp" . "&") ("lt" . "<") ("gt" . ">") ("quot" . "\"") ("apos" . "'")
    ("nbsp" . "\u00a0") ("copy" . "\u00a9") ("reg" . "\u00ae") ("trade" . "\u2122")
    ("hellip" . "\u2026") ("mdash" . "\u2014") ("ndash" . "\u2013")
    ("laquo" . "\u00ab") ("raquo" . "\u00bb") ("times" . "\u00d7")
    ("divide" . "\u00f7") ("deg" . "\u00b0") ("plusmn" . "\u00b1")
    ("frac12" . "\u00bd") ("frac14" . "\u00bc") ("frac34" . "\u00be")
    ("larr" . "\u2190") ("rarr" . "\u2192") ("uarr" . "\u2191") ("darr" . "\u2193")
    ("harr" . "\u2194") ("bull" . "\u2022") ("middot" . "\u00b7")
    ("sect" . "\u00a7") ("para" . "\u00b6") ("dagger" . "\u2020")
    ("Dagger" . "\u2021") ("permil" . "\u2030") ("lsquo" . "\u2018")
    ("rsquo" . "\u2019") ("ldquo" . "\u201c") ("rdquo" . "\u201d")
    ("star" . "\u2606") ("check" . "\u2713") ("cross" . "\u2717"))
  "Named character references decoded in inline text.")

(defun etaf-doc-markdown--decode-codepoint (code)
  "Return a 1-character string for Unicode scalar CODE, or nil when invalid."
  (when (and (integerp code) (> code 0) (<= code #x10ffff)
             (not (and (>= code #xd800) (<= code #xdfff))))
    (char-to-string code)))

(defun etaf-doc-markdown--decode-entity (name)
  "Return the character for entity NAME, or nil."
  (cond
   ((and (string-prefix-p "#x" name)
         (string-match-p "\\`#x[0-9a-fA-F]+\\'" name))
    (etaf-doc-markdown--decode-codepoint (string-to-number (substring name 2) 16)))
   ((and (string-prefix-p "#X" name)
         (string-match-p "\\`#X[0-9a-fA-F]+\\'" name))
    (etaf-doc-markdown--decode-codepoint (string-to-number (substring name 2) 16)))
   ((and (string-prefix-p "#" name)
         (string-match-p "\\`#[0-9]+\\'" name))
    (etaf-doc-markdown--decode-codepoint (string-to-number (substring name 1))))
   (t (cdr (assoc name etaf-doc-markdown--entities)))))

(defun etaf-doc-markdown--punctuation-p (char)
  "Return non-nil when CHAR is punctuation."
  (and (characterp char)
       (or (and (< char 128)
                (string-match-p "[!-/:-@\\[-`{-~]" (char-to-string char)))
           (memq (char-charset char) '(latin-iso8859-1 unicode)))))

(defun etaf-doc-markdown--word-char-p (char)
  "Return non-nil when CHAR belongs to a Latin word or number."
  (or (and (>= char ?0) (<= char ?9))
      (and (>= char ?A) (<= char ?Z))
      (and (>= char ?a) (<= char ?z))
      (eq char ?_)))

(defun etaf-doc-markdown--plain-text (nodes)
  "Return the concatenated plain text of inline NODES."
  (mapconcat
   (lambda (node)
     (pcase (plist-get node :type)
       ((or 'text 'code 'symbol) (or (plist-get node :text) (plist-get node :name) ""))
       ((or 'emph 'strong 'strike 'link 'autolink 'mark 'plot)
        (etaf-doc-markdown--plain-text (plist-get node :children)))
       ('wiki-link (or (plist-get node :label) (plist-get node :target) ""))
       ('color-chip (or (plist-get node :color) ""))
       ('badge (or (plist-get node :content) ""))
       ('image (or (plist-get node :alt) ""))
       ('break " ")
       ('html (or (plist-get node :text) ""))
       ('footnote-ref (format "[%s]" (or (plist-get node :label) "")))
       ((or 'annotation-ref 'comment) "")
       (_ "")))
   nodes))

(defun etaf-doc-markdown--slug (text)
  "Return a stable anchor slug for TEXT."
  (let ((slug (downcase (string-trim text))))
    (setq slug (replace-regexp-in-string "[^[:alnum:]\u4e00-\u9fff]+" "-" slug))
    (setq slug (replace-regexp-in-string "\\`-+\\|-+\\'" "" slug))
    (if (string-empty-p slug) "section" slug)))

(defconst etaf-doc-markdown-subscript-table
  '((?0 . ?₀) (?1 . ?₁) (?2 . ?₂) (?3 . ?₃) (?4 . ?₄) (?5 . ?₅) (?6 . ?₆)
    (?7 . ?₇) (?8 . ?₈) (?9 . ?₉) (?+ . ?₊) (?- . ?₋) (?= . ?₌)
    (?\( . ?₍) (?\) . ?₎)
    (?a . ?ₐ) (?e . ?ₑ) (?h . ?ₕ) (?i . ?ᵢ) (?j . ?ⱼ) (?k . ?ₖ) (?l . ?ₗ)
    (?m . ?ₘ) (?n . ?ₙ) (?o . ?ₒ) (?p . ?ₚ) (?r . ?ᵣ) (?s . ?ₛ) (?t . ?ₜ)
    (?u . ?ᵤ) (?v . ?ᵥ) (?x . ?ₓ))
  "Characters a subscript run can be written with, as (CHAR . SCRIPT).")

(defconst etaf-doc-markdown-superscript-table
  '((?0 . ?⁰) (?1 . ?¹) (?2 . ?²) (?3 . ?³) (?4 . ?⁴) (?5 . ?⁵) (?6 . ?⁶)
    (?7 . ?⁷) (?8 . ?⁸) (?9 . ?⁹) (?+ . ?⁺) (?- . ?⁻) (?= . ?⁼)
    (?\( . ?⁽) (?\) . ?⁾)
    (?a . ?ᵃ) (?b . ?ᵇ) (?c . ?ᶜ) (?d . ?ᵈ) (?e . ?ᵉ) (?f . ?ᶠ) (?g . ?ᵍ)
    (?h . ?ʰ) (?i . ?ⁱ) (?j . ?ʲ) (?k . ?ᵏ) (?l . ?ˡ) (?m . ?ᵐ) (?n . ?ⁿ)
    (?o . ?ᵒ) (?p . ?ᵖ) (?r . ?ʳ) (?s . ?ˢ) (?t . ?ᵗ) (?u . ?ᵘ) (?v . ?ᵛ)
    (?w . ?ʷ) (?x . ?ˣ) (?y . ?ʸ) (?z . ?ᶻ))
  "Characters a superscript run can be written with, as (CHAR . SCRIPT).")

(defun etaf-doc-markdown--script-text (text table)
  "Return TEXT written in TABLE's script characters, or nil when unmapped."
  (let ((result nil))
    (catch 'unmapped
      (dotimes (index (length text))
        (let ((mapped (alist-get (aref text index) table)))
          (unless mapped (throw 'unmapped nil))
          (push mapped result)))
      (apply #'string (nreverse result)))))

(defconst etaf-doc-markdown-emoji
  '(("smile" . "😄") ("grin" . "😁") ("joy" . "😂") ("laughing" . "😆")
    ("wink" . "😉") ("blush" . "😊") ("heart_eyes" . "😍") ("thinking" . "🤔")
    ("sob" . "😭") ("cry" . "😢") ("sunglasses" . "😎") ("sweat_smile" . "😅")
    ("thumbsup" . "👍") ("+1" . "👍") ("thumbsdown" . "👎") ("-1" . "👎")
    ("clap" . "👏") ("wave" . "👋") ("muscle" . "💪") ("pray" . "🙏")
    ("ok_hand" . "👌") ("point_right" . "👉") ("eyes" . "👀") ("brain" . "🧠")
    ("heart" . "❤️") ("broken_heart" . "💔") ("sparkling_heart" . "💖")
    ("fire" . "🔥") ("star" . "⭐") ("star2" . "🌟") ("sparkles" . "✨")
    ("zap" . "⚡") ("boom" . "💥") ("tada" . "🎉") ("rocket" . "🚀")
    ("bug" . "🐛") ("wrench" . "🔧") ("hammer" . "🔨") ("gear" . "⚙️")
    ("package" . "📦") ("truck" . "🚚") ("globe_with_meridians" . "🌐")
    ("lock" . "🔒") ("key" . "🔑") ("bell" . "🔔") ("calendar" . "📅")
    ("clock1" . "🕐") ("hourglass" . "⌛") ("chart_with_upwards_trend" . "📈")
    ("bar_chart" . "📊") ("clipboard" . "📋") ("memo" . "📝")
    ("book" . "📖") ("books" . "📚") ("bulb" . "💡") ("pushpin" . "📌")
    ("paperclip" . "📎") ("scissors" . "✂️") ("mag" . "🔍") ("link" . "🔗")
    ("computer" . "💻") ("keyboard" . "⌨️") ("phone" . "☎️") ("email" . "✉️")
    ("inbox_tray" . "📥") ("outbox_tray" . "📤") ("floppy_disk" . "💾")
    ("battery" . "🔋") ("sunny" . "☀️") ("cloud" . "☁️") ("umbrella" . "☔")
    ("snowflake" . "❄️") ("droplet" . "💧") ("rainbow" . "🌈") ("moon" . "🌙")
    ("apple" . "🍎") ("coffee" . "☕") ("beer" . "🍺") ("pizza" . "🍕")
    ("cake" . "🍰") ("gift" . "🎁") ("trophy" . "🏆") ("medal_sports" . "🏅")
    ("crown" . "👑") ("gem" . "💎") ("money_with_wings" . "💸")
    ("credit_card" . "💳") ("moneybag" . "💰") ("white_check_mark" . "✅")
    ("heavy_check_mark" . "✔️") ("x" . "❌") ("warning" . "⚠️")
    ("no_entry" . "⛔") ("information_source" . "ℹ️") ("question" . "❓")
    ("exclamation" . "❗") ("construction" . "🚧") ("art" . "🎨")
    ("musical_note" . "🎵") ("headphones" . "🎧") ("microphone" . "🎤")
    ("video_camera" . "📹") ("camera" . "📷") ("pencil2" . "✏️")
    ("mega" . "📣") ("speech_balloon" . "💬") ("thought_balloon" . "💭")
    ("zzz" . "💤") ("100" . "💯") ("see_no_evil" . "🙈") ("cat" . "🐱")
    ("dog" . "🐶") ("penguin" . "🐧") ("snake" . "🐍") ("unicorn" . "🦄"))
  "Emoji shortcodes this renderer knows, as (NAME . CHARACTER).")

(defconst etaf-doc-markdown--math-symbols
  '(("\\Alpha" . "Α") ("\\Beta" . "Β") ("\\Gamma" . "Γ") ("\\Delta" . "Δ")
    ("\\Theta" . "Θ") ("\\Lambda" . "Λ") ("\\Pi" . "Π") ("\\Sigma" . "Σ")
    ("\\Phi" . "Φ") ("\\Psi" . "Ψ") ("\\Omega" . "Ω")
    ("\\alpha" . "α") ("\\beta" . "β") ("\\gamma" . "γ") ("\\delta" . "δ")
    ("\\epsilon" . "ε") ("\\zeta" . "ζ") ("\\eta" . "η") ("\\theta" . "θ")
    ("\\iota" . "ι") ("\\kappa" . "κ") ("\\lambda" . "λ") ("\\mu" . "μ")
    ("\\nu" . "ν") ("\\xi" . "ξ") ("\\pi" . "π") ("\\rho" . "ρ")
    ("\\sigma" . "σ") ("\\tau" . "τ") ("\\phi" . "φ") ("\\chi" . "χ")
    ("\\psi" . "ψ") ("\\omega" . "ω")
    ("\\times" . "×") ("\\cdot" . "·") ("\\div" . "÷") ("\\pm" . "±")
    ("\\mp" . "∓") ("\\le" . "≤") ("\\leq" . "≤") ("\\ge" . "≥")
    ("\\geq" . "≥") ("\\ne" . "≠") ("\\neq" . "≠") ("\\approx" . "≈")
    ("\\equiv" . "≡") ("\\propto" . "∝") ("\\sim" . "∼")
    ("\\to" . "→") ("\\rightarrow" . "→") ("\\leftarrow" . "←")
    ("\\Rightarrow" . "⇒") ("\\Leftarrow" . "⇐") ("\\leftrightarrow" . "↔")
    ("\\infty" . "∞") ("\\partial" . "∂") ("\\nabla" . "∇")
    ("\\sum" . "∑") ("\\prod" . "∏") ("\\int" . "∫") ("\\oint" . "∮")
    ("\\in" . "∈") ("\\notin" . "∉") ("\\subset" . "⊂") ("\\supset" . "⊃")
    ("\\cup" . "∪") ("\\cap" . "∩") ("\\forall" . "∀") ("\\exists" . "∃")
    ("\\emptyset" . "∅") ("\\angle" . "∠") ("\\perp" . "⊥")
    ("\\parallel" . "∥") ("\\therefore" . "∴") ("\\ldots" . "…")
    ("\\cdots" . "⋯") ("\\degree" . "°") ("\\circ" . "∘")
    ("\\left" . "") ("\\right" . "") ("\\," . " ") ("\\;" . " ")
    ("\\!" . "") ("\\quad" . "  ") ("\\qquad" . "    "))
  "TeX command names a plain-text rendering spells as a symbol.")

(defconst etaf-doc-markdown--math-symbol-table
  (let ((table (make-hash-table :test #'equal)))
    (dolist (pair etaf-doc-markdown--math-symbols table)
      (puthash (car pair) (cdr pair) table)))
  "Hash table of `etaf-doc-markdown--math-symbols' keyed by command name.")

(defun etaf-doc-markdown--math-replace-symbols (text)
  "Replace complete TeX command names in TEXT with their plain symbols."
  (let ((case-fold-search nil))
    (replace-regexp-in-string
     "\\\\\\(?:[A-Za-z]+\\|[^A-Za-z\n]\\)"
     (lambda (command)
       (gethash command etaf-doc-markdown--math-symbol-table command))
     text t t)))

(defun etaf-doc-markdown--math-replace-fraction (text)
  "Return TEXT with every `\\frac{A}{B}' written as `A/B'."
  (let ((previous nil))
    (while (not (equal previous text))
      (setq previous text)
      (setq text (replace-regexp-in-string
                  "\\\\frac ?{\\([^{}]*\\)} ?{\\([^{}]*\\)}"
                  "\\1/\\2" text)))
    text))

(defun etaf-doc-markdown-math-text (source)
  "Return SOURCE, a TeX formula, written as plain text.
Command names become their symbols, `\\frac{a}{b}' becomes `a/b', `\\sqrt{x}'
becomes `√(x)', and `^{}' and `_{}' become Unicode script characters."
  (let ((text (or source "")))
    (setq text (etaf-doc-markdown--math-replace-symbols text))
    (setq text (replace-regexp-in-string
                "\\\\sqrt ?{\\([^{}]*\\)}" "√(\\1)" text))
    (setq text (etaf-doc-markdown--math-replace-fraction text))
    (dolist (pair '((superscript . "\\^\\(?:{\\([^{}]*\\)}\\|\\(.\\)\\)")
                    (subscript . "_\\(?:{\\([^{}]*\\)}\\|\\(.\\)\\)")))
      (let ((table (if (eq (car pair) 'superscript)
                       etaf-doc-markdown-superscript-table
                     etaf-doc-markdown-subscript-table))
            (regexp (cdr pair)))
        (setq text
              (replace-regexp-in-string
               regexp
               (lambda (match)
                 (save-match-data
                   (let* ((body (or (match-string 1 match) (match-string 2 match)))
                          (script (etaf-doc-markdown--script-text body table))
                          (replacement (or script (format "(%s)" body))))
                     (string-replace "\\" "\\\\" replacement))))
               text))))
    (setq text (string-replace "\\{" "\0L" text))
    (setq text (string-replace "\\}" "\0R" text))
    (setq text (replace-regexp-in-string "[{}]" "" text))
    (setq text (string-replace "\0L" "{" text))
    (setq text (string-replace "\0R" "}" text))
    (string-trim (replace-regexp-in-string "[ \t]+" " " text))))

(defun etaf-doc-markdown--index-brackets (text)
  "Return `(PAIRS . LAST-RBRACKET)' for `['/`]' positions in TEXT in O(N)."
  (if (not (string-search "[" text))
      (cons nil -1)
    (let ((stack nil)
          (pairs (make-hash-table :test #'eql))
          (last-rb -1)
          (i 0)
          (end (length text)))
      (while (< i end)
        (let ((ch (aref text i)))
          (cond
           ((eq ch ?\\) (setq i (1+ i)))
           ((eq ch ?\[) (push i stack))
           ((eq ch ?\])
            (setq last-rb i)
            (when stack
              (puthash (pop stack) i pairs)))))
        (setq i (1+ i)))
      (cons pairs last-rb))))

(defun etaf-doc-markdown--build-abbr-index (table)
  "Build first-char hash index of `(WORD . TITLE)' sorted longest-first."
  (let ((idx (make-hash-table :test #'eql)))
    (maphash (lambda (word title)
               (when (> (length word) 0)
                 (let ((ch (aref word 0)))
                   (puthash ch (cons (cons word title) (gethash ch idx)) idx))))
             table)
    (maphash (lambda (ch items)
               (puthash ch
                        (sort items (lambda (a b)
                                      (> (length (car a)) (length (car b)))))
                        idx))
             idx)
    idx))

(defconst etaf-doc-markdown--bare-url-prefixes
  '("https://" "http://" "www.")
  "Prefixes that begin a GFM bare URL, longest first per length.")

(defun etaf-doc-markdown--bare-url-prefix-p (text position end)
  "Return non-nil when a bare URL prefix starts at POSITION in TEXT."
  (cl-some (lambda (prefix)
             (let ((finish (+ position (length prefix))))
               (and (<= finish end)
                    (eq t (compare-strings prefix nil nil text position finish)))))
           etaf-doc-markdown--bare-url-prefixes))

(provide 'etaf-doc-markdown-syntax)
;;; etaf-doc-markdown-syntax.el ends here
