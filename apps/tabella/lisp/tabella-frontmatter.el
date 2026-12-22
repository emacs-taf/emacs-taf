;;; tabella-frontmatter.el --- Pure YAML frontmatter and Markdown helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure, side-effect-free parser and order-preserving patch writer for flat
;; top-level YAML frontmatter compatible with `etaf-doc-markdown-parse'.
;; Structural Tabella keys live in the `tabella.*' namespace while user
;; database properties stay at top level alongside unknown external YAML keys.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar tabella--id-counter 0
  "Monotonic counter preventing duplicate IDs within the same second.")

(defun tabella-now-iso ()
  "Return current UTC timestamp in ISO-8601 format."
  (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))

(defun tabella-new-id (prefix)
  "Generate a compact, unique opaque ID starting with PREFIX."
  (setq tabella--id-counter (1+ tabella--id-counter))
  (format "%s_%x%03x"
          prefix
          (floor (float-time))
          (mod (+ (* tabella--id-counter 37) (random 4096)) 4096)))

(defun tabella-slugify (text)
  "Convert TEXT into a clean lowercase filename slug."
  (let* ((raw (downcase (string-trim (or text ""))))
         (clean (replace-regexp-in-string "[^[:alnum:]\u4e00-\u9fff_-]+" "-" raw))
         (collapsed (replace-regexp-in-string "-+" "-" clean))
         (trimmed (replace-regexp-in-string "\\`-\\|-\\'" "" collapsed)))
    (if (string-empty-p trimmed)
        "untitled"
      (substring trimmed 0 (min 40 (length trimmed))))))

;;; ---------------------------------------------------------------------------
;;; YAML Frontmatter Parsing
;;; ---------------------------------------------------------------------------

(defun tabella-fm--unquote (raw)
  "Remove outer matching quotes from RAW YAML scalar string."
  (let ((s (string-trim (or raw ""))))
    (cond
     ((and (>= (length s) 2)
           (eq (aref s 0) ?\")
           (eq (aref s (1- (length s))) ?\"))
      (let ((inner (substring s 1 -1)))
        (setq inner (replace-regexp-in-string "\\\\\"" "\"" inner))
        (setq inner (replace-regexp-in-string "\\\\\\\\" "\\\\" inner))
        inner))
     ((and (>= (length s) 2)
           (eq (aref s 0) ?')
           (eq (aref s (1- (length s))) ?'))
      (replace-regexp-in-string "''" "'" (substring s 1 -1)))
     (t s))))

(defun tabella-fm-parse-value (raw)
  "Parse RAW YAML value string into Elisp scalar, boolean (:false), or list."
  (let ((s (string-trim (or raw ""))))
    (cond
     ((or (string-empty-p s) (member s '("null" "~" "NULL"))) nil)
     ((equal s "true") t)
     ((equal s "false") :false)
     ((and (>= (length s) 2) (eq (aref s 0) ?\[) (eq (aref s (1- (length s))) ?\]))
      (let ((inner (string-trim (substring s 1 -1))))
        (if (string-empty-p inner)
            nil
          (mapcar (lambda (part) (tabella-fm--unquote part))
                  (split-string inner "," t "[ \t]+")))))
     ((string-match-p "\\`-?[0-9]+\\(\\.[0-9]+\\)?\\'" s)
      (string-to-number s))
     (t (tabella-fm--unquote s)))))

(defun tabella-fm-format-scalar (val)
  "Format scalar Elisp VAL for flat YAML frontmatter."
  (cond
   ((null val) "null")
   ((eq val t) "true")
   ((eq val :false) "false")
   ((numberp val) (number-to-string val))
   ((listp val)
    (concat "["
            (mapconcat (lambda (item)
                         (tabella-fm-format-scalar
                          (if (stringp item) item (format "%s" item))))
                       val
                       ", ")
            "]"))
   (t
    (let ((s (if (stringp val) val (format "%s" val))))
      (if (or (string-empty-p s)
              (string-match-p "\\`[ \t]\\|[ \t]\\'\\|: \\|#\\|\\`[\"'\\[\\{\\*&!|>%@`]\\|\\`\\(true\\|false\\|null\\|~\\)\\'" s))
          (concat "\""
                  (replace-regexp-in-string
                   "\"" "\\\\\""
                   (replace-regexp-in-string "\\\\" "\\\\\\\\" s))
                  "\"")
        s)))))

(defun tabella-fm-split (text)
  "Split Markdown TEXT into frontmatter and body.
Return plist (:has-fm BOOL :lines LIST :entries ALIST :body STRING).
Each entry in :entries is (KEY-STRING . PARSED-VALUE) in document order."
  (let* ((norm (replace-regexp-in-string "\r\n" "\n" (or text "")))
         (lines (split-string norm "\n"))
         (close (and (equal (string-trim (or (car lines) "")) "---")
                     (cl-position-if
                      (lambda (line)
                        (member (string-trim line) '("---" "...")))
                      (cdr lines)))))
    (if close
        (let* ((fm-lines (cl-subseq (cdr lines) 0 close))
               (body-lines (nthcdr (+ close 2) lines))
               (body (mapconcat #'identity body-lines "\n"))
               (entries nil))
          (dolist (line fm-lines)
            (when (string-match "\\`\\([A-Za-z0-9_.-]+\\):[ \t]*\\(.*\\)\\'" line)
              (let ((key (downcase (match-string 1 line)))
                    (raw (match-string 2 line)))
                (push (cons key (tabella-fm-parse-value raw)) entries))))
          (list :has-fm t
                :lines fm-lines
                :entries (nreverse entries)
                :body (replace-regexp-in-string "\\`\n+" "" body)))
      (list :has-fm nil
            :lines nil
            :entries nil
            :body norm))))

(defun tabella-fm-patch (text updates &optional remove-keys)
  "Patch Markdown TEXT's YAML frontmatter with UPDATES alist, dropping REMOVE-KEYS.
UPDATES is an alist of (KEY-STRING . VALUE).  Preserves all unknown existing
YAML lines verbatim in their original order."
  (let* ((parsed (tabella-fm-split text))
         (orig-lines (plist-get parsed :lines))
         (body (plist-get parsed :body))
         (update-map (make-hash-table :test #'equal))
         (remove-set (make-hash-table :test #'equal))
         (seen (make-hash-table :test #'equal))
         (out-lines nil))
    (dolist (pair updates)
      (puthash (downcase (car pair)) (cdr pair) update-map))
    (dolist (k remove-keys)
      (puthash (downcase k) t remove-set))
    (dolist (line orig-lines)
      (if (string-match "\\`\\([A-Za-z0-9_.-]+\\):[ \t]*\\(.*\\)\\'" line)
          (let ((key (downcase (match-string 1 line))))
            (cond
             ((gethash key remove-set) nil)
             ((not (eq (gethash key update-map :missing) :missing))
              (puthash key t seen)
              (let ((val (gethash key update-map)))
                (unless (null val)
                  (push (format "%s: %s" key (tabella-fm-format-scalar val)) out-lines))))
             (t (push line out-lines))))
        (push line out-lines)))
    ;; Append newly introduced keys in deterministic order of UPDATES
    (dolist (pair updates)
      (let ((key (downcase (car pair)))
            (val (cdr pair)))
        (when (and (not (gethash key seen))
                   (not (gethash key remove-set))
                   (not (null val)))
          (puthash key t seen)
          (push (format "%s: %s" key (tabella-fm-format-scalar val)) out-lines))))
    (setq out-lines (nreverse out-lines))
    (if out-lines
        (concat "---\n"
                (mapconcat #'identity out-lines "\n")
                "\n---\n\n"
                (string-trim-left body "\n+"))
      body)))

;;; ---------------------------------------------------------------------------
;;; Markdown Metadata & Block Helpers
;;; ---------------------------------------------------------------------------

(defun tabella-fm-extract-title (entries body relpath)
  "Resolve page title from frontmatter ENTRIES, first H1 in BODY, or RELPATH."
  (or (let ((v (cdr (assoc "title" entries))))
        (and (stringp v) (not (string-empty-p (string-trim v))) (string-trim v)))
      (when (and (stringp body)
                 (string-match "^#[ \t]+\\(.+\\)$" body))
        (string-trim (match-string 1 body)))
      (file-name-sans-extension (file-name-nondirectory (or relpath "Untitled")))))

(defun tabella-fm-extract-links (body)
  "Return list of (TARGET-REF . LABEL) pairs for `[[...]]' links in BODY."
  (let ((res nil)
        (pos 0)
        (str (or body "")))
    (while (string-match "\\[\\[\\([^]\n|]+\\)\\(?:|\\([^]\n]+\\)\\)?\\]\\]" str pos)
      (let ((target (string-trim (match-string 1 str)))
            (label (and (match-string 2 str) (string-trim (match-string 2 str)))))
        (unless (string-empty-p target)
          (push (cons target (or label target)) res)))
      (setq pos (match-end 0)))
    (nreverse res)))

(defun tabella-fm-extract-excerpt (body &optional max-len)
  "Extract a clean single-line excerpt of at most MAX-LEN chars from BODY."
  (let* ((limit (or max-len 140))
         (lines (split-string (or body "") "\n"))
         (parts nil))
    (dolist (line lines)
      (let ((s (string-trim line)))
        (unless (or (string-empty-p s)
                    (string-prefix-p "#" s)
                    (string-prefix-p "```" s)
                    (string-prefix-p "---" s)
                    (string-prefix-p ":::" s))
          (setq s (replace-regexp-in-string "^[-*+>][ \t]+\\(\\[[ xX]\\][ \t]+\\)?" "" s))
          (push s parts))))
    (let ((joined (mapconcat #'identity (nreverse parts) " ")))
      (if (> (length joined) limit)
          (concat (substring joined 0 (max 0 (- limit 1))) "…")
        joined))))

(defun tabella-fm-toggle-checkbox (body index)
  "Toggle the INDEX-th (0-based) Markdown task checkbox in BODY."
  (let ((lines (split-string (or body "") "\n"))
        (seen 0)
        (out nil))
    (dolist (line lines)
      (if (string-match "\\`\\([ \t]*[-*+][ \t]+\\[\\)\\([ xX]\\)\\(\\].*\\)\\'" line)
          (progn
            (if (= seen index)
                (let* ((mark (match-string 2 line))
                       (next (if (equal mark " ") "x" " ")))
                  (push (concat (match-string 1 line) next (match-string 3 line)) out))
              (push line out))
            (setq seen (1+ seen)))
        (push line out)))
    (mapconcat #'identity (nreverse out) "\n")))

(defun tabella-fm-append-block (body kind &optional title)
  "Append a Markdown block of KIND (with optional TITLE) to BODY."
  (let* ((base (string-trim-right (or body "")))
         (label (if (and title (not (string-empty-p (string-trim title))))
                    (string-trim title)
                  nil))
         (snippet
          (pcase kind
            ('heading (format "## %s" (or label "新章节")))
            ('todo (format "- [ ] %s" (or label "新待办事项")))
            ('callout (format "> [!NOTE]\n> %s" (or label "补充要点说明。")))
            ('toggle (format ":::details %s\n展开内容。\n:::" (or label "可折叠说明")))
            ('code (format "```%s\n\n```" (or label "elisp")))
            ('mermaid "```mermaid\nflowchart LR\n  A[Start] --> B[Done]\n```")
            ('quote (format "> %s" (or label "引用摘录")))
            ('divider "---")
            ('subpage (format "- [[%s]]" (or label "新子页面")))
            (_ (or label "")))))
    (if (string-empty-p base)
        (concat snippet "\n")
      (concat base "\n\n" snippet "\n"))))

(provide 'tabella-frontmatter)
;;; tabella-frontmatter.el ends here
