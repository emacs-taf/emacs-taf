;;; etaf-org-parse-core.el --- Core structures, flavors and settings pass for etaf-org parser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal parser module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(define-error 'etaf-org-parse-error "Org document parse error")

;;; ---------------------------------------------------------------------------
;;; Flavors & feature flags
;;; ---------------------------------------------------------------------------

(defcustom etaf-org-flavor 'etaf
  "Default Org dialect of `etaf-org-create' when no `:flavor' is passed.
`etaf' enables Org-native containers, `#+attr_etaf:' attributes, custom inline
link widgets, and `==mark==' / `!!spoiler!!' sugars.  `standard' parses pure
Org syntax only.  A feature plist toggles individual flags."
  :type '(choice (const :tag "ETAF extended Org" etaf)
                 (const :tag "Standard Org only" standard)
                 (plist :tag "Custom feature plist"))
  :group 'etaf-org)

(defconst etaf-org--flavor-presets
  '((standard . (:containers nil
                 :custom-links nil
                 :inline-marks nil
                 :spoilers nil
                 :dynamic-widgets nil))
    (etaf . (:containers t
             :custom-links t
             :inline-marks t
             :spoilers t
             :dynamic-widgets t)))
  "Named Org dialect presets.")

(defun etaf-org--resolve-flavor (flavor)
  "Resolve FLAVOR (nil, symbol or plist) into a normalized feature plist."
  (let ((spec (or flavor etaf-org-flavor 'etaf)))
    (cond
     ((symbolp spec)
      (or (copy-sequence (cdr (assq spec etaf-org--flavor-presets)))
          (signal 'etaf-org-error (list (format "Unknown Org flavor: %S" spec)))))
     ((listp spec)
      (let ((base (copy-sequence (cdr (assq 'etaf etaf-org--flavor-presets))))
            (rest spec))
        (while rest
          (let ((k (pop rest)) (v (pop rest)))
            (setq base (plist-put base k (and v t)))))
        base))
     (t (signal 'etaf-org-error (list (format "Invalid Org flavor: %S" spec)))))))

(defun etaf-org--feature-p (ctx flag)
  "Return non-nil when dialect FLAG is enabled in CTX."
  (plist-get (etaf-org-ctx-features ctx) flag))

;;; ---------------------------------------------------------------------------
;;; Context and records
;;; ---------------------------------------------------------------------------

(cl-defstruct (etaf-org-footnotes
               (:constructor etaf-org--make-footnotes))
  "Footnote registry shared across all sub-contexts of one document."
  (counter 0)
  (order nil)
  (entries (make-hash-table :test #'equal)))

(cl-defstruct (etaf-org-ctx (:constructor etaf-org--make-ctx))
  (lines [])
  (end 0)
  (line-offset 1)
  (source-file nil)
  (flavor 'etaf)
  (features nil)
  (live-p nil)
  (nesting-depth 0)
  (title nil)
  (subtitle nil)
  (author nil)
  (date nil)
  (email nil)
  (language nil)
  (keywords nil)
  (description nil)
  (filetags nil)
  (exclude-tags nil)
  (file-properties nil)
  (roam-aliases nil)
  (options nil)
  (startup 'content)
  (todo-keywords nil)
  (priorities nil)
  (macros nil)
  (link-abbrevs nil)
  (abbreviations nil)
  (bibliographies nil)
  (setupfiles nil)
  (contract nil)
  (degraded (make-hash-table :test #'equal))
  (footnotes (etaf-org--make-footnotes))
  (targets (make-hash-table :test #'equal))
  (radio-targets nil)
  (citations (cons nil nil))
  (current-section nil)
  (parse-blocks-fn nil))

(defun etaf-org--ctx-parse-blocks (ctx)
  "Invoke CTX's block parser on CTX and return parsed block plists."
  (funcall (etaf-org-ctx-parse-blocks-fn ctx) ctx))

(cl-defstruct (etaf-org-section
               (:constructor etaf-org--section-create))
  (id nil)
  (level 1)
  (number nil)
  (todo nil)
  (todo-state nil)
  (priority nil)
  (title nil)
  (title-plain "")
  (title-inlines nil)
  (cookie nil)
  (tags nil)
  (effective-tags nil)
  (planning nil)
  (properties nil)
  (logbook nil)
  (logbook-notes nil)
  (logbook-text nil)
  (archived nil)
  (commented nil)
  (excluded nil)
  (unnumbered nil)
  (line-start 1)
  (line-end 1)
  (children nil)
  (body nil))

(defconst etaf-org--image-extensions
  '("png" "jpg" "jpeg" "gif" "svg" "webp" "bmp" "tif" "tiff")
  "Image file extensions rendered as pictures.")

(defconst etaf-org--video-extensions
  '("mp4" "mov" "m4v" "webm" "mkv" "avi")
  "Video file extensions rendered as media cards.")

(defconst etaf-org--default-todo-keywords
  '(("TODO" . active) ("DONE" . done))
  "Default TODO keyword set when neither the document nor Org defines one.")

(defconst etaf-org--custom-inline-schemes
  '("kbd" "badge" "sym" "color" "spoiler" "icon" "abbr" "roam" "denote")
  "Org custom link schemes rendered as inline micro-widgets in `etaf' flavor.")

;;; ---------------------------------------------------------------------------
;;; Line helpers
;;; ---------------------------------------------------------------------------

(defun etaf-org--split-lines (text)
  "Return TEXT as a vector of lines with CRLF and BOM normalized."
  (let ((text (if (and (>= (length text) 1) (eq (aref text 0) #xFEFF))
                  (substring text 1)
                text)))
    (setq text (replace-regexp-in-string "\r\n?" "\n" text))
    (vconcat (split-string text "\n"))))

(defun etaf-org--indent-columns (string)
  "Return column width of STRING's leading whitespace."
  (let ((column 0) (index 0) (length (length string)))
    (while (and (< index length) (memq (aref string index) '(?\s ?\t)))
      (setq column (if (eq (aref string index) ?\t)
                       (* 8 (1+ (/ column 8)))
                     (1+ column)))
      (cl-incf index))
    column))

(defun etaf-org--strip-columns (string columns)
  "Return STRING without its first COLUMNS columns of whitespace."
  (let ((column 0) (index 0) (length (length string)))
    (while (and (< index length) (< column columns)
                (memq (aref string index) '(?\s ?\t)))
      (setq column (if (eq (aref string index) ?\t)
                       (* 8 (1+ (/ column 8)))
                     (1+ column)))
      (cl-incf index))
    (substring string index)))

(defun etaf-org--blank-line-p (line)
  "Return non-nil when LINE holds only whitespace."
  (string-blank-p line))

(defun etaf-org--degrade (ctx type)
  "Count one degradation of TYPE in CTX."
  (puthash type (1+ (gethash type (etaf-org-ctx-degraded ctx) 0))
           (etaf-org-ctx-degraded ctx)))

(defun etaf-org--cjk-char-p (char)
  "Return non-nil when CHAR belongs to a CJK script."
  (and (integerp char)
       (or (and (>= char #x2E80) (<= char #x9FFF))
           (and (>= char #xF900) (<= char #xFAFF))
           (and (>= char #xFF00) (<= char #xFFEF))
           (and (>= char #x20000) (<= char #x3FFFF)))))

(defun etaf-org--join-lines (lines)
  "Join paragraph LINES the way Org exports them, in linear time."
  (when lines
    (let ((parts nil)
          (prev nil))
      (dolist (line lines)
        (if (null prev)
            (push line parts)
          (let* ((len (length prev))
                 (last-char (and (> len 0) (aref prev (1- len))))
                 (prev2 (and (> len 1) (aref prev (- len 2))))
                 (first-char (and (> (length line) 0) (aref line 0))))
            (cond
             ((and last-char (= last-char ?\\) prev2 (= prev2 ?\\))
              (setcar parts (substring prev 0 -2))
              (push "\n" parts)
              (push line parts))
             ((and (etaf-org--cjk-char-p last-char)
                   (etaf-org--cjk-char-p first-char))
              (push line parts))
             (t
              (push " " parts)
              (push line parts)))))
        (setq prev line))
      (list (apply #'concat (nreverse parts))))))

(defun etaf-org--paragraph-text (lines)
  "Return the joined text of paragraph LINES."
  (or (car (etaf-org--join-lines lines)) ""))

;;; ---------------------------------------------------------------------------
;;; Org plist attribute parser (`:key val :key2 "quoted string"')
;;; ---------------------------------------------------------------------------

(defun etaf-org--plist-read-value (str pos len)
  "Read one attribute value starting at POS in STR (of length LEN).
Returns `(VALUE . NEXT-POS)'."
  (cond
   ((>= pos len) (cons "t" pos))
   ;; Next token starts a new `:key': bare flag -> "t".
   ((and (eq (aref str pos) ?:)
         (< (1+ pos) len)
         (string-match-p "[A-Za-z]" (char-to-string (aref str (1+ pos)))))
    (cons "t" pos))
   ((eq (aref str pos) ?\")
    (cl-incf pos)
    (let ((chars nil) (done nil))
      (while (and (< pos len) (not done))
        (let ((ch (aref str pos)))
          (cond
           ((and (eq ch ?\\) (< (1+ pos) len))
            (cl-incf pos)
            (push (aref str pos) chars))
           ((eq ch ?\") (setq done t))
           (t (push ch chars)))
          (cl-incf pos)))
      (cons (apply #'string (nreverse chars)) pos)))
   (t
    (let ((vstart pos))
      (while (and (< pos len) (not (memq (aref str pos) '(?\s ?\t))))
        (cl-incf pos))
      (cons (substring str vstart pos) pos)))))

(defun etaf-org--parse-plist-string (text)
  "Parse Org `:key value' pairs in TEXT.
Return `(PLIST DUPLICATES)' where PLIST maps keyword keys to string values
and DUPLICATES lists any attribute key written more than once."
  (let* ((str (string-trim (or text "")))
         (len (length str))
         (pos 0)
         (plist nil)
         (seen nil)
         (dups nil))
    (while (< pos len)
      (while (and (< pos len) (memq (aref str pos) '(?\s ?\t)))
        (cl-incf pos))
      (when (< pos len)
        (if (not (eq (aref str pos) ?:))
            (while (and (< pos len) (not (memq (aref str pos) '(?\s ?\t))))
              (cl-incf pos))
          (let ((kstart (1+ pos)))
            (cl-incf pos)
            (while (and (< pos len)
                        (not (memq (aref str pos) '(?\s ?\t ?=))))
              (cl-incf pos))
            (let* ((kname (downcase (substring str kstart pos)))
                   (key (and (not (string-empty-p kname))
                             (intern (concat ":" kname)))))
              (while (and (< pos len) (memq (aref str pos) '(?\s ?\t)))
                (cl-incf pos))
              (let ((res (etaf-org--plist-read-value str pos len)))
                (setq pos (cdr res))
                (when key
                  (if (memq key seen)
                      (push key dups)
                    (push key seen)
                    (setq plist (plist-put plist key (car res)))))))))))
    (list plist (nreverse dups))))

(defun etaf-org--parse-attributes (value)
  "Return the keyword pairs of an `#+ATTR_*' VALUE as a plist."
  (car (etaf-org--parse-plist-string value)))

;;; ---------------------------------------------------------------------------
;;; Settings pass
;;; ---------------------------------------------------------------------------

(defconst etaf-org--keyword-line-regexp
  "^[ \t]*#\\+\\([A-Za-z_][A-Za-z0-9_-]*\\):[ \t]*\\(.*\\)$"
  "A `#+KEY: value' line.")

(defun etaf-org--parse-value-list (value)
  "Return VALUE split on whitespace and commas."
  (split-string value "[ \t,]+" t))

(defun etaf-org--parse-todo-keywords (value)
  "Return the keyword alist described by TODO VALUE.
When no `|' separator is present, Org treats the last keyword as a done state."
  (let* ((words (etaf-org--parse-value-list value))
         (has-bar (member "|" words))
         (last-word (car (last words)))
         (done nil)
         (result nil))
    (dolist (word words)
      (cond
       ((equal word "|") (setq done t))
       (t (let* ((name (if (string-match "\\`\\([^()]+\\)(" word)
                           (match-string 1 word)
                         word))
                 (is-done (or done (and (not has-bar) (equal word last-word)))))
            (push (cons name (if is-done 'done 'active)) result)))))
    (nreverse result)))

(defun etaf-org--merge-todo-keywords (existing added)
  "Append ADDED TODO keywords onto EXISTING without losing earlier sequences."
  (let ((result (copy-sequence existing)))
    (dolist (pair added)
      (unless (assoc (car pair) result)
        (setq result (append result (list pair)))))
    result))

(defun etaf-org--parse-priorities (value)
  "Return (HIGHEST LOWEST DEFAULT) from PRIORITIES VALUE."
  (let ((words (etaf-org--parse-value-list value)))
    (list (and (nth 0 words) (aref (nth 0 words) 0))
          (and (nth 1 words) (aref (nth 1 words) 0))
          (and (nth 2 words) (aref (nth 2 words) 0)))))

(defun etaf-org--default-options ()
  "Return default `#+OPTIONS:' plist."
  (list :toc 2 :num nil :todo t :tags t :priority t :subsup t
        :entities t :footnotes t :stat t :drawers nil
        :headline-levels 8 :etaf t))

(defun etaf-org--parse-options (value &optional base)
  "Merge `#+OPTIONS:' VALUE into BASE option plist."
  (let ((options (copy-sequence (or base (etaf-org--default-options)))))
    (dolist (word (etaf-org--parse-value-list value))
      (when (string-match "\\`\\([^:]+\\):\\(.*\\)\\'" word)
        (let ((key (downcase (match-string 1 word)))
              (raw (match-string 2 word)))
          (pcase key
            ("toc" (setq options
                         (plist-put options :toc
                                    (cond ((equal raw "nil") nil)
                                          ((equal raw "t") 3)
                                          (t (string-to-number raw))))))
            ("num" (setq options
                         (plist-put options :num
                                    (cond ((equal raw "nil") nil)
                                          ((equal raw "t") t)
                                          (t (string-to-number raw))))))
            ("todo" (setq options (plist-put options :todo (not (equal raw "nil")))))
            ("tags" (setq options (plist-put options :tags (not (equal raw "nil")))))
            ("pri" (setq options (plist-put options :priority (not (equal raw "nil")))))
            ((or "^" "_")
             (setq options (plist-put options :subsup
                                      (cond ((equal raw "nil") nil)
                                            ((equal raw "{}") 'brace)
                                            (t t)))))
            ("-" (setq options (plist-put options :entities (not (equal raw "nil")))))
            ("f" (setq options (plist-put options :footnotes (not (equal raw "nil")))))
            ("stat" (setq options (plist-put options :stat (not (equal raw "nil")))))
            ("h" (setq options (plist-put options :headline-levels
                                          (if (equal raw "nil") 8
                                            (string-to-number raw)))))
            ("d" (setq options (plist-put options :drawers (not (equal raw "nil")))))
            ("etaf" (setq options (plist-put options :etaf (not (equal raw "nil")))))
            (_ nil)))))
    options))

(defun etaf-org--parse-startup (value)
  "Return the startup fold state named by VALUE, or nil."
  (let ((words (mapcar #'downcase (etaf-org--parse-value-list value))))
    (cond
     ((member "overview" words) 'overview)
     ((member "folded" words) 'folded)
     ((member "show2levels" words) 'show2levels)
     ((member "show3levels" words) 'show3levels)
     ((cl-intersection words '("content" "showall" "showeverything" "nofold")
                       :test #'equal)
      'content)
     (t nil))))

(defun etaf-org--parse-tag-string (value)
  "Return tag list from `:a:b:' or whitespace-separated VALUE."
  (let ((trimmed (string-trim value)))
    (if (string-match-p ":" trimmed)
        (split-string trimmed ":" t)
      (etaf-org--parse-value-list trimmed))))

(defun etaf-org--apply-setting-line (ctx line)
  "Apply a single `#+KEY: VALUE' LINE to CTX."
  (when (string-match etaf-org--keyword-line-regexp line)
    (let* ((key (upcase (match-string 1 line)))
           (value (string-trim (match-string 2 line))))
      (pcase key
        ("TITLE" (setf (etaf-org-ctx-title ctx) value))
        ("SUBTITLE" (setf (etaf-org-ctx-subtitle ctx) value))
        ("AUTHOR" (setf (etaf-org-ctx-author ctx) value))
        ("DATE" (setf (etaf-org-ctx-date ctx) value))
        ("EMAIL" (setf (etaf-org-ctx-email ctx) value))
        ("LANGUAGE" (setf (etaf-org-ctx-language ctx) value))
        ("KEYWORDS" (setf (etaf-org-ctx-keywords ctx)
                          (append (etaf-org-ctx-keywords ctx)
                                  (etaf-org--parse-value-list value))))
        ("DESCRIPTION" (setf (etaf-org-ctx-description ctx) value))
        ("FILETAGS" (setf (etaf-org-ctx-filetags ctx)
                          (delete-dups
                           (append (etaf-org-ctx-filetags ctx)
                                   (etaf-org--parse-tag-string value)))))
        ("EXCLUDE_TAGS" (setf (etaf-org-ctx-exclude-tags ctx)
                              (delete-dups
                               (append (etaf-org-ctx-exclude-tags ctx)
                                       (etaf-org--parse-tag-string value)))))
        ("ROAM_ALIASES" (setf (etaf-org-ctx-roam-aliases ctx)
                              (delete-dups
                               (append (etaf-org-ctx-roam-aliases ctx)
                                       (etaf-org--parse-value-list value)))))
        ((or "TODO" "SEQ_TODO" "TYP_TODO")
         (setf (etaf-org-ctx-todo-keywords ctx)
               (etaf-org--merge-todo-keywords
                (etaf-org-ctx-todo-keywords ctx)
                (etaf-org--parse-todo-keywords value))))
        ("PRIORITIES" (setf (etaf-org-ctx-priorities ctx)
                            (etaf-org--parse-priorities value)))
        ("OPTIONS" (setf (etaf-org-ctx-options ctx)
                         (etaf-org--parse-options value (etaf-org-ctx-options ctx))))
        ("STARTUP" (when-let* ((startup (etaf-org--parse-startup value)))
                     (setf (etaf-org-ctx-startup ctx) startup)))
        ("MACRO" (when (string-match "\\`\\([^ \t]+\\)[ \t]+\\(.*\\)\\'" value)
                   (push (cons (match-string 1 value) (match-string 2 value))
                         (etaf-org-ctx-macros ctx))))
        ("LINK" (when (string-match "\\`\\([^ \t]+\\)[ \t]+\\(.*\\)\\'" value)
                  (push (cons (match-string 1 value) (match-string 2 value))
                        (etaf-org-ctx-link-abbrevs ctx))))
        ("ABBR" (when (string-match "\\`\\([^ \t:]+\\)[ \t:]+\\(.*\\)\\'" value)
                  (push (cons (match-string 1 value) (match-string 2 value))
                        (etaf-org-ctx-abbreviations ctx))))
        ("BIBLIOGRAPHY"
         (unless (string-empty-p value)
           (push (string-trim value "\"" "\"") (etaf-org-ctx-bibliographies ctx))))
        ("SETUPFILE"
         (unless (string-empty-p value)
           (push (string-trim value "\"" "\"") (etaf-org-ctx-setupfiles ctx))))
        ("ETAF_FLAVOR"
         (let ((sym (intern (downcase value))))
           (when (assq sym etaf-org--flavor-presets)
             (setf (etaf-org-ctx-flavor ctx) sym))))
        ("ETAF_CONTRACT"
         (when (string-match-p "\\`[0-9]+\\'" value)
           (setf (etaf-org-ctx-contract ctx) (string-to-number value))))
        (_ nil)))))

(defun etaf-org--scan-settings-lines (ctx seq)
  "Apply `#+KEY:' lines in SEQ (list or vector) to CTX, skipping verbatim blocks."
  (let ((in-verbatim nil)
        (case-fold-search t))
    (cl-labels
        ((handle (line)
           (cond
            (in-verbatim
             (when (string-match-p
                    (format "\\`[ \t]*#\\+END_%s[ \t]*\\'" (regexp-quote in-verbatim))
                    line)
               (setq in-verbatim nil)))
            ((string-match "\\`[ \t]*#\\+BEGIN_\\(SRC\\|EXAMPLE\\|COMMENT\\|EXPORT\\)\\(?:[ \t]\\|\\'\\)"
                           line)
             (setq in-verbatim (upcase (match-string 1 line))))
            (t
             (etaf-org--apply-setting-line ctx line)))))
      (if (vectorp seq)
          (dotimes (i (length seq))
            (handle (aref seq i)))
        (dolist (line seq)
          (handle line))))))

(defun etaf-org--scan-settings (ctx &optional setup-lines)
  "Read file-level keywords of CTX (preceded by optional SETUP-LINES)."
  (when setup-lines
    (etaf-org--scan-settings-lines ctx setup-lines))
  (etaf-org--scan-settings-lines ctx (etaf-org-ctx-lines ctx)))

;;; ---------------------------------------------------------------------------
;;; Inline parsing
;;; ---------------------------------------------------------------------------

(provide 'etaf-org-parse-core)
;;; etaf-org-parse-core.el ends here
