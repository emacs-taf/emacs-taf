;;; etaf-doc-svg.el --- XML/DOM SVG sanitizer and safe cache key validation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure XML/DOM SVG sanitizer and cache-key validator shared by
;; `etaf-doc-typeset' and `etaf-doc-cache'.  Strips DTD/ENTITY declarations,
;; XML processing instructions, active/scriptable elements, event handler
;; attributes (including unquoted forms), dangerous URI schemes (after full
;; HTML/XML entity decoding), and unsafe CSS expressions/URLs.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xml)

(defconst etaf-doc-svg--banned-elements
  '("script" "iframe" "object" "embed" "foreignobject"
    "animate" "animatemotion" "animatetransform" "set"
    "feimage" "handler" "listener" "meta" "base" "link")
  "Lowercased local SVG/HTML element names stripped during sanitization.")

(defconst etaf-doc-svg--uri-attrs
  '("href" "src" "action" "formaction" "poster" "data")
  "Lowercased local attribute names checked for dangerous URI schemes.")

(defconst etaf-doc-svg--unsafe-schemes
  '("javascript:" "vbscript:" "data:" "file:")
  "URI schemes rejected inside SVG attributes and CSS url() values.")

(defconst etaf-doc-svg--named-entities
  '(("amp" . "&") ("lt" . "<") ("gt" . ">") ("quot" . "\"")
    ("apos" . "'") ("colon" . ":") ("tab" . "\t") ("newline" . "\n")
    ("nbsp" . " "))
  "Named HTML/XML character entities decoded during URI inspection.")

(defun etaf-doc-svg--validate-key (key)
  "Validate cache KEY is a safe single-segment basename; signal on violation."
  (unless (and (stringp key)
               (> (length key) 0)
               (<= (length key) 200)
               (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'" key)
               (not (string-search ".." key)))
    (error "Invalid typeset SVG cache key: %S" key))
  key)

(defun etaf-doc-svg--local-name (name)
  "Return lowercased local name of XML symbol or string NAME."
  (let* ((s (downcase (if (symbolp name) (symbol-name name) (format "%s" name))))
         (colon (cl-position ?: s :from-end t)))
    (if colon (substring s (1+ colon)) s)))

(defun etaf-doc-svg--decode-entity-match (str)
  "Decode one matched HTML/XML entity from STR match data."
  (let ((hex (match-string 1 str))
        (dec (match-string 2 str))
        (named (match-string 3 str)))
    (cond
     (hex
      (let ((cp (string-to-number hex 16)))
        (if (and (>= cp 0) (<= cp #x10ffff)
                 (not (and (>= cp #xd800) (<= cp #xdfff))))
            (char-to-string cp)
          "")))
     (dec
      (let ((cp (string-to-number dec 10)))
        (if (and (>= cp 0) (<= cp #x10ffff)
                 (not (and (>= cp #xd800) (<= cp #xdfff))))
            (char-to-string cp)
          "")))
     (named
      (or (cdr (assoc (downcase named) etaf-doc-svg--named-entities))
          (match-string 0 str)))
     (t (match-string 0 str)))))

(defun etaf-doc-svg--decode-entities (text)
  "Iteratively decode HTML/XML character references in TEXT."
  (let ((cur (or text ""))
        (pass 0)
        (case-fold-search t))
    (while (< pass 4)
      (let ((next (replace-regexp-in-string
                   "&\\(?:#x\\([0-9a-fA-F]+\\);?\\|#\\([0-9]+\\);?\\|\\([a-zA-Z]+\\);\\)"
                   (lambda (m)
                     (save-match-data
                       (if (string-match
                            "\\`&\\(?:#x\\([0-9a-fA-F]+\\);?\\|#\\([0-9]+\\);?\\|\\([a-zA-Z]+\\);\\)\\'"
                            m)
                           (etaf-doc-svg--decode-entity-match m)
                         m)))
                   cur t t)))
        (if (equal next cur)
            (setq pass 4)
          (setq cur next pass (1+ pass)))))
    cur))

(defun etaf-doc-svg--unsafe-uri-p (value)
  "Return non-nil when URI VALUE resolves to a forbidden scheme."
  (when (stringp value)
    (let* ((decoded (etaf-doc-svg--decode-entities value))
           (compact (downcase
                     (replace-regexp-in-string "[\x00-\x20\x7f]+" "" decoded))))
      (cl-some (lambda (scheme) (string-prefix-p scheme compact))
               etaf-doc-svg--unsafe-schemes))))

(defun etaf-doc-svg--sanitize-css (css)
  "Strip unsafe directives, expressions, and forbidden url() schemes from CSS."
  (let* ((case-fold-search t)
         (clean (etaf-doc-svg--decode-entities (or css ""))))
    (setq clean (replace-regexp-in-string "/\\*\\(?:[^*]\\|\\*+[^*/]\\)*\\*+/" "" clean t t))
    (setq clean (replace-regexp-in-string "@import\\b[^;]*;?" "" clean t t))
    (setq clean (replace-regexp-in-string "expression[ \t\r\n]*(" "blocked(" clean t t))
    (replace-regexp-in-string
     "url[ \t\r\n]*([ \t\r\n]*\\(?:\"\\([^\"]*\\)\"\\|'\\([^']*\\)'\\|\\([^)]*\\)\\)[ \t\r\n]*)"
     (lambda (match)
       (save-match-data
         (if (string-match
              "\\`url[ \t\r\n]*([ \t\r\n]*\\(?:\"\\([^\"]*\\)\"\\|'\\([^']*\\)'\\|\\([^)]*\\)\\)[ \t\r\n]*)\\'"
              match)
             (let ((target (or (match-string 1 match)
                               (match-string 2 match)
                               (match-string 3 match)
                               "")))
               (if (etaf-doc-svg--unsafe-uri-p target) "none" match))
           match)))
     clean t t)))

(defun etaf-doc-svg--sanitize-attr (name val)
  "Return `(NAME-STR . CLEAN-VAL)' when attribute is safe, or nil to drop it."
  (let* ((raw-name (if (symbolp name) (symbol-name name) (format "%s" name)))
         (local (etaf-doc-svg--local-name raw-name))
         (str-val (if (stringp val) val (format "%s" (or val "")))))
    (cond
     ((string-empty-p local) nil)
     ((string-prefix-p "on" local) nil)
     ((member local etaf-doc-svg--uri-attrs)
      (unless (etaf-doc-svg--unsafe-uri-p str-val)
        (cons raw-name str-val)))
     ((equal local "style")
      (let ((safe-css (string-trim (etaf-doc-svg--sanitize-css str-val))))
        (unless (string-empty-p safe-css)
          (cons raw-name safe-css))))
     ((string-match-p "url[ \t\r\n]*(" (downcase str-val))
      (cons raw-name (etaf-doc-svg--sanitize-css str-val)))
     (t
      (cons raw-name str-val)))))

(defun etaf-doc-svg--escape-xml (text &optional attr-p)
  "XML-escape TEXT; when ATTR-P is non-nil also escape double quotes."
  (let ((out (replace-regexp-in-string "&" "&amp;" (or text "") t t)))
    (setq out (replace-regexp-in-string "<" "&lt;" out t t))
    (setq out (replace-regexp-in-string ">" "&gt;" out t t))
    (when attr-p
      (setq out (replace-regexp-in-string "\"" "&quot;" out t t)))
    out))

(defun etaf-doc-svg--strip-doctype-at-point ()
  "Delete a `<!DOCTYPE ...>' declaration starting at point, handling `[...]'."
  (let ((beg (point))
        (bracket 0)
        (quote-ch nil)
        (done nil))
    (forward-char 2)
    (while (and (not (eobp)) (not done))
      (let ((ch (char-after)))
        (cond
         (quote-ch
          (when (eq ch quote-ch) (setq quote-ch nil))
          (forward-char 1))
         ((memq ch '(?\" ?\'))
          (setq quote-ch ch)
          (forward-char 1))
         ((eq ch ?\[)
          (setq bracket (1+ bracket))
          (forward-char 1))
         ((and (eq ch ?\]) (> bracket 0))
          (setq bracket (1- bracket))
          (forward-char 1))
         ((and (eq ch ?>) (= bracket 0))
          (forward-char 1)
          (setq done t))
         (t (forward-char 1)))))
    (delete-region beg (point))))

(defun etaf-doc-svg--strip-prolog (svg)
  "Strip DTD/ENTITY declarations, processing instructions, and comments."
  (with-temp-buffer
    (insert svg)
    (let ((case-fold-search t))
      (goto-char (point-min))
      (while (re-search-forward "<!--" nil t)
        (let ((beg (match-beginning 0)))
          (if (search-forward "-->" nil t)
              (delete-region beg (point))
            (delete-region beg (point-max)))
          (goto-char beg)))
      (goto-char (point-min))
      (while (re-search-forward "<\\?" nil t)
        (let ((beg (match-beginning 0)))
          (if (search-forward "?>" nil t)
              (delete-region beg (point))
            (delete-region beg (point-max)))
          (goto-char beg)))
      (goto-char (point-min))
      (while (re-search-forward
              "<!\\(?:DOCTYPE\\|ENTITY\\|ELEMENT\\|ATTLIST\\|NOTATION\\)\\b"
              nil t)
        (goto-char (match-beginning 0))
        (etaf-doc-svg--strip-doctype-at-point)))
    (buffer-string)))

(defun etaf-doc-svg--emit-dom-element (node in-style stack)
  "Emit sanitized XML element NODE into current buffer; return updated STACK."
  (let* ((tag-name (symbol-name (car node)))
         (local (etaf-doc-svg--local-name tag-name)))
    (if (member local etaf-doc-svg--banned-elements)
        stack
      (insert "<" tag-name)
      (dolist (pair (cadr node))
        (when-let* ((clean (etaf-doc-svg--sanitize-attr (car pair) (cdr pair))))
          (insert " " (car clean) "=\""
                  (etaf-doc-svg--escape-xml (cdr clean) t)
                  "\"")))
      (let ((children (cddr node)))
        (if (null children)
            (progn (insert "/>") stack)
          (insert ">")
          (push (list :close tag-name) stack)
          (let ((child-style (or in-style (equal local "style"))))
            (dolist (child (reverse children))
              (push (list :node child child-style) stack)))
          stack)))))

(defun etaf-doc-svg--serialize-clean-dom (roots)
  "Iteratively sanitize and serialize `xml-parse-region' ROOTS into SVG text."
  (with-temp-buffer
    (let ((stack (mapcar (lambda (n) (list :node n nil)) roots)))
      (while stack
        (let ((frame (pop stack)))
          (if (eq (car frame) :close)
              (insert "</" (cadr frame) ">")
            (let ((node (nth 1 frame))
                  (in-style (nth 2 frame)))
              (cond
               ((stringp node)
                (insert (if in-style
                            (etaf-doc-svg--escape-xml
                             (etaf-doc-svg--sanitize-css node))
                          (etaf-doc-svg--escape-xml node))))
               ((and (consp node) (symbolp (car node)))
                (setq stack (etaf-doc-svg--emit-dom-element
                             node in-style stack)))))))))
    (buffer-string)))

(defun etaf-doc-svg--strip-banned-tags (svg)
  "Strip all banned tag blocks, self-closing tags, and orphan tags from SVG."
  (let* ((alt (mapconcat #'regexp-quote etaf-doc-svg--banned-elements "\\|"))
         (open-re (format "<\\(?:[a-z0-9_-]+:\\)?\\(%s\\)\\(?:[ \t\r\n/][^>]*\\)?>" alt))
         (orphan-close-re (format "</\\(?:[a-z0-9_-]+:\\)?\\(?:%s\\)[ \t\r\n]*>" alt)))
    (with-temp-buffer
      (insert svg)
      (let ((case-fold-search t))
        (goto-char (point-min))
        (while (re-search-forward open-re nil t)
          (let* ((beg (match-beginning 0))
                 (end (match-end 0))
                 (tag (downcase (match-string 1)))
                 (raw (match-string 0))
                 (self-close (string-match-p "/[ \t\r\n]*>\\'" raw))
                 (close-re (format "</\\(?:[a-z0-9_-]+:\\)?%s[ \t\r\n]*>"
                                   (regexp-quote tag))))
            (if self-close
                (delete-region beg end)
              (if (re-search-forward close-re nil t)
                  (delete-region beg (point))
                (delete-region beg (point-max))))
            (goto-char beg)))
        (goto-char (point-min))
        (while (re-search-forward orphan-close-re nil t)
          (delete-region (match-beginning 0) (match-end 0))))
      (buffer-string))))

(defun etaf-doc-svg--read-attr-value (body i len)
  "Read quoted or unquoted attribute value at I in BODY; return `(VAL . NEXT)'."
  (let ((ch (aref body i)))
    (if (memq ch '(?\" ?\'))
        (let* ((start (1+ i))
               (pos start))
          (while (and (< pos len) (not (eq (aref body pos) ch)))
            (setq pos (1+ pos)))
          (cons (substring body start pos) (if (< pos len) (1+ pos) pos)))
      (let ((start i)
            (pos i))
        (while (and (< pos len)
                    (not (memq (aref body pos) '(?\s ?\t ?\r ?\n ?>))))
          (setq pos (1+ pos)))
        (cons (substring body start pos) pos)))))

(defun etaf-doc-svg--parse-tag-attrs (body)
  "Parse attribute `(NAME . VALUE)' pairs from opening tag BODY string."
  (let ((i 0)
        (len (length body))
        (attrs nil))
    (while (< i len)
      (while (and (< i len) (memq (aref body i) '(?\s ?\t ?\r ?\n ?/)))
        (setq i (1+ i)))
      (let ((name-start i))
        (while (and (< i len)
                    (not (memq (aref body i) '(?\s ?\t ?\r ?\n ?= ?/ ?>))))
          (setq i (1+ i)))
        (when (> i name-start)
          (let ((name (substring body name-start i))
                (val ""))
            (while (and (< i len) (memq (aref body i) '(?\s ?\t ?\r ?\n)))
              (setq i (1+ i)))
            (when (and (< i len) (eq (aref body i) ?=))
              (setq i (1+ i))
              (while (and (< i len) (memq (aref body i) '(?\s ?\t ?\r ?\n)))
                (setq i (1+ i)))
              (when (< i len)
                (let ((parsed (etaf-doc-svg--read-attr-value body i len)))
                  (setq val (car parsed) i (cdr parsed)))))
            (push (cons name val) attrs)))))
    (nreverse attrs)))

(defun etaf-doc-svg--rebuild-opening-tag (tag raw-body)
  "Return sanitized opening tag string for TAG and RAW-BODY."
  (let* ((self-close (string-match-p "/[ \t\r\n]*\\'" raw-body))
         (body (if self-close
                   (replace-regexp-in-string "/[ \t\r\n]*\\'" "" raw-body)
                 raw-body))
         (attrs (etaf-doc-svg--parse-tag-attrs body)))
    (concat
     "<" tag
     (mapconcat
      (lambda (pair)
        (when-let* ((clean (etaf-doc-svg--sanitize-attr (car pair) (cdr pair))))
          (format " %s=\"%s\""
                  (car clean)
                  (etaf-doc-svg--escape-xml
                   (etaf-doc-svg--decode-entities (cdr clean)) t))))
      attrs "")
     (if self-close "/>" ">"))))

(defun etaf-doc-svg--sanitize-opening-tags (svg)
  "Rewrite every opening tag in SVG removing event handlers and unsafe URIs."
  (with-temp-buffer
    (insert svg)
    (let ((case-fold-search t))
      (goto-char (point-min))
      (while (re-search-forward
              "<\\([A-Za-z][A-Za-z0-9_:-]*\\)\\(\\(?:[ \t\r\n/][^<>]*\\)?\\)>"
              nil t)
        (let* ((beg (match-beginning 0))
               (end (match-end 0))
               (tag (match-string 1))
               (raw-body (or (match-string 2) ""))
               (rebuilt (etaf-doc-svg--rebuild-opening-tag tag raw-body)))
          (delete-region beg end)
          (goto-char beg)
          (insert rebuilt))))
    (buffer-string)))

(defun etaf-doc-svg--sanitize-style-blocks (svg)
  "Sanitize CSS text inside `<style>...</style>' blocks in SVG."
  (with-temp-buffer
    (insert svg)
    (let ((case-fold-search t))
      (goto-char (point-min))
      (while (re-search-forward "<style\\b[^>]*>" nil t)
        (let ((body-beg (point)))
          (when (re-search-forward "</style[ \t\r\n]*>" nil t)
            (let* ((body-end (match-beginning 0))
                   (orig (buffer-substring-no-properties body-beg body-end))
                   (clean (etaf-doc-svg--sanitize-css orig)))
              (unless (equal orig clean)
                (delete-region body-beg body-end)
                (goto-char body-beg)
                (insert clean)
                (re-search-forward "</style[ \t\r\n]*>" nil t)))))))
    (buffer-string)))

(defun etaf-doc-svg--sanitize-fallback (svg)
  "Iteratively sanitize non-XML or malformed SVG markup to a fixed point."
  (let ((cur (or svg ""))
        (pass 0))
    (while (< pass 16)
      (let* ((s1 (etaf-doc-svg--strip-prolog cur))
             (s2 (etaf-doc-svg--strip-banned-tags s1))
             (s3 (etaf-doc-svg--sanitize-opening-tags s2))
             (next (etaf-doc-svg--sanitize-style-blocks s3)))
        (if (equal next cur)
            (setq pass 16)
          (setq cur next pass (1+ pass)))))
    cur))

(defun etaf-doc-svg--sanitize (svg)
  "Sanitize SVG text using XML DOM traversal with strict fallback."
  (let ((stripped (etaf-doc-svg--strip-prolog (or svg ""))))
    (if (not (string-search "<" stripped))
        stripped
      (condition-case nil
          (let ((roots (with-temp-buffer
                         (insert stripped)
                         (xml-parse-region (point-min) (point-max)))))
            (if (and roots (consp (car roots)))
                (etaf-doc-svg--serialize-clean-dom roots)
              (etaf-doc-svg--sanitize-fallback stripped)))
        (error
         (etaf-doc-svg--sanitize-fallback stripped))))))

(provide 'etaf-doc-svg)
;;; etaf-doc-svg.el ends here
