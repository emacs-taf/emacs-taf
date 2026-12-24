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
(require 'etaf-doc)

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
;;; YAML Frontmatter Parsing & Patching (via `etaf-doc')
;;; ---------------------------------------------------------------------------

(defun tabella-fm-split (text)
  "Split Markdown TEXT into frontmatter and body.
Return plist (:has-fm BOOL :lines LIST :entries ALIST :body STRING).
Each entry in :entries is (KEY-STRING . PARSED-VALUE) in document order."
  (let* ((norm (replace-regexp-in-string "\r\n" "\n" (or text "")))
         (split (etaf-doc-frontmatter-split norm)))
    (if split
        (let* ((raw-fm (plist-get split :frontmatter))
               (fm-lines (if (string-empty-p raw-fm)
                             nil
                           (split-string raw-fm "\n")))
               (entries (mapcar (lambda (pair)
                                  (cons (downcase (car pair)) (cdr pair)))
                                (etaf-doc-frontmatter-parse norm))))
          (list :has-fm t
                :lines fm-lines
                :entries entries
                :body (replace-regexp-in-string "\\`\n+" ""
                                                (plist-get split :body))))
      (list :has-fm nil
            :lines nil
            :entries nil
            :body norm))))

(defun tabella-fm--build-patch-alist (existing updates remove-keys)
  "Translate Tabella UPDATES and REMOVE-KEYS against EXISTING entries.
Return an alist for `etaf-doc-frontmatter-patch', mapping nil values and
REMOVE-KEYS to `:delete' while matching existing keys case-insensitively."
  (let ((case-map (make-hash-table :test #'equal))
        (remove-set (make-hash-table :test #'equal))
        (final-vals (make-hash-table :test #'equal))
        (ordered-keys nil)
        (patch nil))
    (dolist (pair existing)
      (let* ((k (car pair))
             (lk (downcase k))
             (cur (gethash lk case-map)))
        (unless (member k cur)
          (puthash lk (append cur (list k)) case-map))))
    (dolist (k remove-keys)
      (let ((lk (downcase k)))
        (puthash lk t remove-set)
        (dolist (orig-k (or (gethash lk case-map) (list lk)))
          (push (cons orig-k :delete) patch))))
    (dolist (pair updates)
      (let ((lk (downcase (car pair))))
        (unless (gethash lk remove-set)
          (unless (gethash lk final-vals)
            (push lk ordered-keys))
          (puthash lk (cons t (cdr pair)) final-vals))))
    (dolist (lk (nreverse ordered-keys))
      (let ((val (cdr (gethash lk final-vals)))
            (orig-keys (gethash lk case-map)))
        (if (null val)
            (dolist (orig-k (or orig-keys (list lk)))
              (push (cons orig-k :delete) patch))
          (dolist (dup (cdr orig-keys))
            (push (cons dup :delete) patch))
          (push (cons (or (car orig-keys) lk) val) patch))))
    (nreverse patch)))

(defun tabella-fm-patch (text updates &optional remove-keys)
  "Patch Markdown TEXT's YAML frontmatter with UPDATES, dropping REMOVE-KEYS.
UPDATES is an alist of (KEY-STRING . VALUE).  Preserves all unknown existing
YAML lines verbatim in their original order."
  (let* ((norm (replace-regexp-in-string "\r\n" "\n" (or text "")))
         (orig-split (etaf-doc-frontmatter-split norm))
         (existing (when orig-split (etaf-doc-frontmatter-parse norm)))
         (patch (tabella-fm--build-patch-alist existing updates remove-keys))
         (patched (etaf-doc-frontmatter-patch norm patch))
         (res-split (etaf-doc-frontmatter-split patched)))
    (cond
     (res-split
      (concat (plist-get res-split :raw-header)
              "\n"
              (string-trim-left (plist-get res-split :body) "\n+")))
     (orig-split
      (string-trim-left patched "\n+"))
     (t patched))))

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
      (let* ((end (match-end 0))
             (raw-target (match-string 1 str))
             (raw-label (match-string 2 str))
             (target (string-trim raw-target))
             (label (and raw-label (string-trim raw-label))))
        (unless (string-empty-p target)
          (push (cons target (or label target)) res))
        (setq pos end)))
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
