;;; zettel-parse.el --- Markdown frontmatter, tags, wikilinks and excerpts -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure parsing and serialization utilities for `zettel' Markdown files:
;;   - Flat YAML frontmatter reader/writer preserving unknown user keys.
;;   - Multi-level `#domain/topic' and YAML `tags:' extraction outside code.
;;   - Relative folder `group' path normalization and ancestor expansion.
;;   - `[[target]]' and `[[target|label]]' wiki-link extraction and rewrite to
;;     `[label](card:target)' for `etaf-doc' inline link rendering.
;;   - Title fallback and plain-text excerpt derivation for untitled cards.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'etaf-doc)

(defun zettel--strip-code (text)
  "Return TEXT with fenced code blocks and inline code spans blanked out."
  (let* ((s (or text ""))
         (no-fence (replace-regexp-in-string
                    "\\(?:^\\|\n\\)[ \t]*\\(?:```+\\|~~~+\\)[^\n]*\n\\(?:.\\|\n\\)*?\\(?:^\\|\n\\)[ \t]*\\(?:```+\\|~~~+\\)[ \t]*"
                    "\n" s))
         (no-inline (replace-regexp-in-string "`[^`\n]+`" " " no-fence)))
    no-inline))

(defun zettel-parse-markdown (content)
  "Split Markdown CONTENT into `(:meta ALIST :body STRING :has-frontmatter BOOL)'."
  (let* ((text (replace-regexp-in-string "\r\n" "\n" (or content "")))
         (split (etaf-doc-frontmatter-split text)))
    (if (not split)
        (list :meta nil :body text :has-frontmatter nil)
      (list :meta (etaf-doc-frontmatter-parse text)
            :body (replace-regexp-in-string "\\`\n+" "" (plist-get split :body))
            :has-frontmatter t))))

(defun zettel-format-markdown (card &optional extra-meta)
  "Serialize CARD plist (and optional EXTRA-META alist) to Markdown with YAML."
  (let* ((known '("id" "title" "source" "pinned" "archived" "created" "updated"))
         (entries nil)
         (push-kv
          (lambda (k v &optional keep-false)
            (when (or keep-false
                      (and v (not (and (stringp v) (string-empty-p v)))))
              (push (cons k v) entries)))))
    (funcall push-kv "id" (plist-get card :id))
    (funcall push-kv "title" (or (plist-get card :title) ""))
    (funcall push-kv "source" (plist-get card :source))
    (when (plist-get card :pinned) (funcall push-kv "pinned" t t))
    (when (plist-get card :archived) (funcall push-kv "archived" t t))
    (funcall push-kv "created" (plist-get card :created))
    (funcall push-kv "updated" (plist-get card :updated))
    (dolist (pair extra-meta)
      (unless (member (car pair) known)
        (push pair entries)))
    (let ((front (etaf-doc-frontmatter-serialize (nreverse entries)))
          (body (string-trim-right (or (plist-get card :body) ""))))
      (concat (if (string-empty-p front) "---\n---\n" front)
              "\n"
              body
              "\n"))))

(defun zettel--valid-tag-p (raw)
  "Return non-nil when RAW (without leading `#') is a semantic tag, not hex/num."
  (and (not (string-empty-p raw))
       (not (string-match-p "\\`[0-9]+\\'" raw))
       (not (string-match-p "\\`[0-9A-Fa-f]\\{3\\}\\'" raw))
       (not (string-match-p "\\`[0-9A-Fa-f]\\{6\\}\\'" raw))
       (not (string-match-p "\\`[0-9A-Fa-f]\\{8\\}\\'" raw))
       (not (string-prefix-p "/" raw))))

(defun zettel-extract-tags (text)
  "Return deduplicated list of `#tag' or `#parent/child' strings in TEXT."
  (let ((clean (zettel--strip-code text))
        (pos 0)
        (tags nil))
    (while (string-match
            "\\(?:\\`\\|[ \t\n(（「[\"']\\)#\\([^]# \t\n.,;:!?()（）[{}\"'`<>|]+\\)"
            clean pos)
      (let* ((raw-match (match-string 1 clean))
             (next-pos (match-end 0))
             (raw (string-trim-right raw-match "/+"))
             (full (concat "#" raw)))
        (setq pos next-pos)
        (when (and (zettel--valid-tag-p raw)
                   (not (member full tags)))
          (push full tags))))
    (nreverse tags)))

(defun zettel-tag-ancestors (tag)
  "Expand `#a/b/c' TAG into `(\"#a\" \"#a/b\" \"#a/b/c\")'."
  (let* ((clean (string-remove-prefix "#" (or tag "")))
         (parts (split-string clean "/" t))
         (acc nil)
         (cur ""))
    (dolist (part parts)
      (setq cur (if (string-empty-p cur) (concat "#" part) (concat cur "/" part)))
      (push cur acc))
    (nreverse acc)))

(defun zettel-extract-frontmatter-tags (meta)
  "Extract normalized `#tag' strings from YAML frontmatter META alist."
  (let ((raw-vals (list (alist-get "tags" meta nil nil #'equal)
                        (alist-get "tag" meta nil nil #'equal)))
        (tokens nil)
        (out nil))
    (dolist (val raw-vals)
      (cond
       ((stringp val)
        (dolist (part (split-string val "[, \t\n]+" t))
          (push part tokens)))
       ((consp val)
        (dolist (item val)
          (when (or (stringp item) (symbolp item))
            (dolist (part (split-string (format "%s" item) "[, \t\n]+" t))
              (push part tokens)))))))
    (dolist (tok (nreverse tokens))
      (let* ((clean (string-trim-right (string-remove-prefix "#" (string-trim tok))
                                       "/+"))
             (full (concat "#" clean)))
        (when (and (zettel--valid-tag-p clean)
                   (not (member full out)))
          (push full out))))
    (nreverse out)))

(defun zettel-merge-tags (primary-tags secondary-tags)
  "Return deduplicated union of PRIMARY-TAGS and SECONDARY-TAGS in order."
  (let ((out nil))
    (dolist (tg (append primary-tags secondary-tags))
      (when (and (stringp tg) (not (member tg out)))
        (push tg out)))
    (nreverse out)))

(defun zettel-normalize-group (group)
  "Normalize relative folder GROUP path (`nil' for root Ungrouped cards).
Signals `zettel-error' on traversal or hidden dot-directory segments."
  (when (and (stringp group) (not (string-empty-p (string-trim group))))
    (let* ((slashed (replace-regexp-in-string "\\\\" "/" (string-trim group)))
           (parts (mapcar #'string-trim (split-string slashed "/" t))))
      (when parts
        (dolist (seg parts)
          (when (or (string-empty-p seg)
                    (string-prefix-p "." seg)
                    (string-match-p "[\0\r\n]" seg))
            (signal 'zettel-error
                    (list (format "Invalid group folder name: %s" group)))))
        (string-join parts "/")))))

(defun zettel-relpath-group (relpath)
  "Extract normalized folder group from card RELPATH, or nil at root."
  (when (stringp relpath)
    (let ((dir (file-name-directory
                (replace-regexp-in-string "\\\\" "/" relpath))))
      (when (and dir (not (member dir '("./" "/"))))
        (let* ((clean (directory-file-name dir))
               (parts (split-string clean "/" t)))
          (when (and parts
                     (cl-notany (lambda (s) (string-prefix-p "." s)) parts))
            (string-join parts "/")))))))

(defun zettel-group-ancestors (group)
  "Expand `a/b/c' folder GROUP into `(\"a\" \"a/b\" \"a/b/c\")'."
  (let ((norm (zettel-normalize-group group)))
    (when norm
      (let ((parts (split-string norm "/" t))
            (acc nil)
            (cur ""))
        (dolist (part parts)
          (setq cur (if (string-empty-p cur) part (concat cur "/" part)))
          (push cur acc))
        (nreverse acc)))))

(defun zettel-extract-links (text)
  "Return deduplicated list of wiki-link target strings from `[[target|label]]'."
  (let ((clean (zettel--strip-code text))
        (pos 0)
        (links nil))
    (while (string-match "\\[\\[\\([^]\n|]+\\)\\(?:|\\([^]\n]+\\)\\)?\\]\\]" clean pos)
      (let* ((raw-target (match-string 1 clean))
             (next-pos (match-end 0))
             (target (string-trim raw-target)))
        (setq pos next-pos)
        (when (and (not (string-empty-p target))
                   (not (member target links)))
          (push target links))))
    (nreverse links)))

(defun zettel-rewrite-wikilinks (text)
  "Rewrite `[[target]]' and `[[target|label]]' in TEXT into Markdown `card:' links.
Preserves fenced code blocks and inline code spans unchanged."
  (let ((src (or text ""))
        (pos 0)
        (chunks nil))
    (while (< pos (length src))
      (let ((code-pos (string-match
                       "\\(?:^\\|\n\\)[ \t]*\\(?:```+\\|~~~+\\)[^\n]*\n\\(?:.\\|\n\\)*?\\(?:^\\|\n\\)[ \t]*\\(?:```+\\|~~~+\\)[ \t]*\\|`[^`\n]+`"
                       src pos)))
        (if (not code-pos)
            (progn
              (push (zettel--rewrite-plain-segment (substring src pos)) chunks)
              (setq pos (length src)))
          (when (> code-pos pos)
            (push (zettel--rewrite-plain-segment (substring src pos code-pos))
                  chunks))
          (push (match-string 0 src) chunks)
          (setq pos (match-end 0)))))
    (apply #'concat (nreverse chunks))))

(defun zettel--rewrite-plain-segment (segment)
  "Rewrite `[[target|label]]' inside non-code SEGMENT to `[label](card:target)'."
  (replace-regexp-in-string
   "\\[\\[\\([^]\n|]+\\)\\(?:|\\([^]\n]+\\)\\)?\\]\\]"
   (lambda (m)
     (let ((raw-target (match-string 1 m))
           (raw-label (match-string 2 m)))
       (save-match-data
         (let* ((target (string-trim raw-target))
                (label (string-trim (or raw-label target)))
                (encoded (url-hexify-string target)))
           (format "[⟦%s⟧](card:%s)" label encoded)))))
   segment t t))

(defun zettel-clean-inline (text)
  "Strip Markdown markup from short TEXT for compact card previews."
  (let* ((s (or text ""))
         (s (replace-regexp-in-string "\\[\\[\\([^]\n|]+\\)|\\([^]\n]+\\)\\]\\]" "⟦\\2⟧" s))
         (s (replace-regexp-in-string "\\[\\[\\([^]\n]+\\)\\]\\]" "⟦\\1⟧" s))
         (s (replace-regexp-in-string "\\[\\([^]\n]+\\)\\]([^)\n]+)" "\\1" s))
         (s (replace-regexp-in-string "[*_~`]+" "" s)))
    (string-trim s)))

(defun zettel-derive-title (explicit-title body created id)
  "Derive display title from EXPLICIT-TITLE, `# Heading' in BODY, CREATED or ID."
  (let ((trimmed (string-trim (or explicit-title ""))))
    (cond
     ((not (string-empty-p trimmed)) trimmed)
     ((string-match "\\`[ \t\n]*#[ \t]+\\([^\n]+\\)" (or body ""))
      (zettel-clean-inline (match-string 1 body)))
     ((and (stringp created) (not (string-empty-p created))) created)
     (t (or id "Untitled")))))

(defun zettel--tag-only-line-p (trimmed)
  "Return non-nil when TRIMMED consists solely of `#tag' tokens and whitespace."
  (and (not (string-empty-p trimmed))
       (let ((tokens (split-string trimmed "[ \t]+" t)))
         (and tokens
              (cl-every (lambda (tok)
                          (string-match-p "\\`#[^]# \t.,;:!?()（）[{}\"'`<>|]+\\'" tok))
                        tokens)))))

(defun zettel--cjk-char-p (ch)
  "Return non-nil when character CH can break at character boundary."
  (or (and (>= ch #x2E80) (<= ch #x9FFF))
      (and (>= ch #xF900) (<= ch #xFAFF))
      (and (>= ch #xFF00) (<= ch #xFFEF))
      (and (>= ch #x3000) (<= ch #x303F))
      (>= ch #x20000)))

(defun zettel--slice-long-token (token max-w)
  "Slice an overlong single TOKEN into pieces each at most MAX-W columns wide."
  (let ((limit (max 4 max-w))
        (rest token)
        (pieces nil))
    (while (> (string-width rest) limit)
      (let* ((head (truncate-string-to-width rest limit))
             (hlen (max 1 (length head))))
        (push (substring rest 0 hlen) pieces)
        (setq rest (substring rest hlen))))
    (unless (string-empty-p rest)
      (push rest pieces))
    (nreverse pieces)))

(defun zettel--wrap-units (text max-w)
  "Tokenize single-line TEXT into `(SPACE-BEFORE . UNIT)' pairs <= MAX-W wide."
  (let ((len (length text))
        (i 0)
        (had-space nil)
        (units nil))
    (while (< i len)
      (let ((ch (aref text i)))
        (cond
         ((memq ch '(?\s ?\t))
          (setq had-space t
                i (1+ i)))
         ((zettel--cjk-char-p ch)
          (push (cons had-space (char-to-string ch)) units)
          (setq had-space nil
                i (1+ i)))
         (t
          (let ((start i))
            (while (and (< i len)
                        (let ((c (aref text i)))
                          (and (not (memq c '(?\s ?\t)))
                               (not (zettel--cjk-char-p c)))))
              (setq i (1+ i)))
            (let ((slices (zettel--slice-long-token (substring text start i) max-w))
                  (first t))
              (dolist (sl slices)
                (push (cons (and first had-space) sl) units)
                (setq first nil)))
            (setq had-space nil))))))
    (nreverse units)))

(defun zettel-wrap-line (text max-cols &optional first-prefix cont-prefix)
  "Wrap single-line TEXT across lines of <= MAX-COLS display columns.
FIRST-PREFIX leads line 1; CONT-PREFIX leads wrapped continuation lines."
  (let* ((limit (max 10 max-cols))
         (p1 (or first-prefix ""))
         (p2 (or cont-prefix ""))
         (p1-w (string-width p1))
         (p2-w (string-width p2))
         (units (zettel--wrap-units text (max 4 (- limit (max p1-w p2-w)))))
         (cur p1)
         (cur-w p1-w)
         (has-content nil)
         (lines nil))
    (dolist (pair units)
      (let* ((sp (car pair))
             (tok (cdr pair))
             (tw (string-width tok))
             (sep-w (if (and has-content sp) 1 0)))
        (if (or (not has-content)
                (<= (+ cur-w sep-w tw) limit))
            (setq cur (concat cur (if (= sep-w 1) " " "") tok)
                  cur-w (+ cur-w sep-w tw)
                  has-content t)
          (push cur lines)
          (setq cur (concat p2 tok)
                cur-w (+ p2-w tw)
                has-content t))))
    (when has-content
      (push cur lines))
    (nreverse lines)))

(defun zettel--append-ellipsis (line max-cols)
  "Append trailing ellipsis to LINE while keeping width <= MAX-COLS."
  (let* ((clean (replace-regexp-in-string "[.,;: \t]+\\'" "" (or line "")))
         (limit (max 4 max-cols)))
    (if (< (string-width clean) limit)
        (concat clean "…")
      (concat (truncate-string-to-width clean (max 3 (1- limit))) "…"))))

(defun zettel-derive-excerpt (body &optional max-lines max-cols)
  "Wrap BODY into up to MAX-LINES `(KIND . LINE)' preview rows <= MAX-COLS wide.
Skips `# Heading' titles and standalone `#tag' lines (already rendered in card
headers and footers).  Appends an ellipsis to the final line ONLY when BODY
actually overflows MAX-LINES."
  (let* ((limit-lines (max 1 (or max-lines 5)))
         (limit-cols (max 12 (or max-cols 54)))
         (raw-lines (split-string (or body "") "\n"))
         (in-fence nil)
         (all nil)
         (overflow nil))
    (catch 'done
      (dolist (raw raw-lines)
        (let ((trimmed (string-trim raw)))
          (cond
           ((string-match-p "\\`\\(?:```+\\|~~~+\\)" trimmed)
            (setq in-fence (not in-fence)))
           (in-fence
            (unless (string-empty-p trimmed)
              (if (>= (length all) limit-lines)
                  (progn (setq overflow t) (throw 'done nil))
                (push (cons 'code (truncate-string-to-width
                                   trimmed (max 8 (- limit-cols 2)) 0 nil "…"))
                      all))))
           ((string-empty-p trimmed) nil)
           ((string-match "\\`#[ \t]+" trimmed) nil)
           ((zettel--tag-only-line-p trimmed) nil)
           ((string-match "\\`>[ \t]*\\(.*\\)" trimmed)
            (let ((wrapped (zettel-wrap-line
                            (concat "“" (zettel-clean-inline (match-string 1 trimmed)) "”")
                            limit-cols "" " ")))
              (dolist (wln wrapped)
                (if (>= (length all) limit-lines)
                    (progn (setq overflow t) (throw 'done nil))
                  (push (cons 'quote wln) all)))))
           ((string-match "\\`[-*+][ \t]+\\(.*\\)" trimmed)
            (let ((wrapped (zettel-wrap-line
                            (zettel-clean-inline (match-string 1 trimmed))
                            limit-cols "· " "  ")))
              (dolist (wln wrapped)
                (if (>= (length all) limit-lines)
                    (progn (setq overflow t) (throw 'done nil))
                  (push (cons 'text wln) all)))))
           (t
            (let ((clean (zettel-clean-inline trimmed)))
              (unless (string-empty-p clean)
                (dolist (wln (zettel-wrap-line clean limit-cols))
                  (if (>= (length all) limit-lines)
                      (progn (setq overflow t) (throw 'done nil))
                    (push (cons 'text wln) all))))))))))
    (when (and overflow all)
      (setcdr (car all) (zettel--append-ellipsis (cdar all) limit-cols)))
    (nreverse all)))

(defun zettel-backlink-snippet (body target-id target-title &optional max-cols)
  "Return a 1-line context snippet in BODY referencing TARGET-ID or TARGET-TITLE."
  (let* ((cols (or max-cols 30))
         (lines (split-string (or body "") "\n" t))
         (needle-1 (and target-id (format "[[%s" target-id)))
         (needle-2 (and target-title (not (string-empty-p target-title))
                        (format "[[%s" target-title)))
         (hit (seq-find
               (lambda (ln)
                 (or (and needle-1 (string-match-p (regexp-quote needle-1) ln))
                     (and needle-2 (string-match-p (regexp-quote needle-2) ln))))
               lines)))
    (truncate-string-to-width
     (zettel-clean-inline (or hit (car lines) ""))
     cols 0 nil "…")))

(provide 'zettel-parse)
;;; zettel-parse.el ends here
