;;; ekp-hyphen.el --- Liang hyphenation algorithm -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Keywords: text, hyphenation, typesetting

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Implementation of Frank Liang's hyphenation algorithm.
;; See: Liang, F.M.  "Word Hy-phen-a-tion by Com-put-er" (1983).

;;; Code:

(require 'cl-lib)

;;; Data Structure

(cl-defstruct (ekp-hyphen (:constructor ekp-hyphen--create))
  "Hyphenator object.
PATTERNS: hash-table, pattern-string -> (offset . priority-values).
CACHE: hash-table, word -> list of break positions.
MAXLEN: longest pattern length (bounds substring search).
LEFT/RIGHT: minimum chars before first / after last break.
NEXT-PATTERNS/NEXT-MAXLEN: level-2 table when NEXTLEVEL is declared.
NOHYPHEN: list of characters adjacent to which hyphens are suppressed.
COMPOUND-LEFT/COMPOUND-RIGHT: compound part margins for two-level dicts."
  patterns cache maxlen left right
  next-patterns next-maxlen nohyphen compound-left compound-right)

;;; Global State

(define-error 'ekp-hyphen-error "Hyphenation error")
(define-error 'ekp-hyphen-dictionary-not-found
  "Hyphenation dictionary not found"
  'ekp-hyphen-error)
(define-error 'ekp-hyphen-unsupported-pattern
  "Dictionary uses unsupported replacement patterns"
  'ekp-hyphen-error)

(defvar ekp-hyphen--cache (make-hash-table :test 'equal)
  "Cache: dictionary path -> compiled ekp-hyphen.")

(defvar ekp-hyphen--unsupported-cache (make-hash-table :test 'equal)
  "Cache: dictionary path -> unsupported replacement-pattern count.")

(defvar ekp-hyphen--langs (make-hash-table :test 'equal)
  "Registry: language code -> dictionary file path.")

(defvar ekp-hyphen--langs-short (make-hash-table :test 'equal)
  "Fallback: short code (e.g., \"en\") -> first matching dict path.")

(defconst ekp-hyphen--cache-miss (make-symbol "ekp-hyphen-cache-miss")
  "Sentinel distinguishing an absent word from a cached nil result.")

(defconst ekp-hyphen--word-cache-limit 8192
  "Maximum cached words per compiled hyphenator before clearing.")

(defun ekp-hyphen--clear-word-caches ()
  "Clear cached word break positions across all compiled hyphenators."
  (maphash (lambda (_path h)
             (when (hash-table-p (ekp-hyphen-cache h))
               (clrhash (ekp-hyphen-cache h))))
           ekp-hyphen--cache))

;;; Dictionary Loading

(defun ekp-hyphen--normalize-lang (lang)
  "Return the normalized registry key for LANG."
  (downcase (replace-regexp-in-string "-" "_" lang)))

(defun ekp-hyphen--load-languages (dir)
  "Scan DIR for .dic files, populate language registry."
  (dolist (file (directory-files dir t "\\.dic\\'"))
    (let* ((name (file-name-nondirectory file))
           (lang (replace-regexp-in-string "\\(^hyph_\\|\\.dic$\\)" "" name))
           (normalized (ekp-hyphen--normalize-lang lang))
           (short (car (split-string lang "_"))))
      (puthash lang file ekp-hyphen--langs)
      (puthash normalized file ekp-hyphen--langs)
      (unless (gethash short ekp-hyphen--langs-short)
        (puthash short file ekp-hyphen--langs-short)))))

(defun ekp-hyphen--resolve-lang (lang)
  "Resolve LANG to dictionary path, trying exact then short forms."
  (or (gethash lang ekp-hyphen--langs)
      (let* ((norm (ekp-hyphen--normalize-lang lang))
             (parts (split-string norm "_"))
             found)
        (setq found (gethash norm ekp-hyphen--langs))
        (while (and parts (not found))
          (setq found (gethash (string-join parts "_")
                               ekp-hyphen--langs-short)
                parts (butlast parts)))
        found)))

;;; Pattern Compilation

(defun ekp-hyphen--coding-system (charset)
  "Resolve dictionary header CHARSET name to an Emacs coding system."
  (let* ((norm (downcase (string-trim (or charset ""))))
         (sym (cond
               ((or (string-empty-p norm) (member norm '("utf-8" "utf8")))
                'utf-8)
               ((string-match "\\`iso-?8859-\\([0-9]+\\)\\'" norm)
                (intern (format "iso-8859-%s" (match-string 1 norm))))
               ((string-match "\\`\\(?:microsoft-\\)?cp\\([0-9]+\\)\\'" norm)
                (intern (format "cp%s" (match-string 1 norm))))
               ((string-match "\\`windows-\\([0-9]+\\)\\'" norm)
                (intern (format "windows-%s" (match-string 1 norm))))
               (t (intern norm)))))
    (if (coding-system-p sym) sym 'utf-8)))

(defun ekp-hyphen--read-charset (path)
  "Read line 1 of dictionary PATH and return its Emacs coding system."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path nil 0 256)
    (goto-char (point-min))
    (when (looking-at "\357\273\277")
      (goto-char (match-end 0)))
    (let ((header (buffer-substring-no-properties
                   (point) (line-end-position))))
      (ekp-hyphen--coding-system header))))

(defun ekp-hyphen--parse-nohyphen (spec)
  "Parse libhyphen NOHYPHEN SPEC into a list of suppressed characters."
  (let ((len (length spec))
        (pos 0)
        chars)
    (while (< pos len)
      (let ((ch (aref spec pos)))
        (cond
         ((= ch ?,)
          (if (and (< (1+ pos) len) (= (aref spec (1+ pos)) ?,))
              (progn (push ?, chars) (setq pos (+ pos 2)))
            (setq pos (1+ pos))))
         (t
          (push ch chars)
          (setq pos (1+ pos))))))
    (nreverse chars)))

(defun ekp-hyphen--parse-pattern (pat)
  "Parse PAT like \"hy3ph\" into (letters offset . values).
Values array has length = letters + 1 (position after last letter).
E.g., \"a1bc2\" -> letters=\"abc\", values=(0 1 0 2)."
  (let ((pos 0) (len (length pat)) letters values)
    (while (< pos len)
      (let ((digit 0))
        (while (and (< pos len)
                    (>= (aref pat pos) ?0)
                    (<= (aref pat pos) ?9))
          (setq digit (max digit (- (aref pat pos) ?0)))
          (cl-incf pos))
        (push digit values)
        (when (< pos len)
          (push (aref pat pos) letters)
          (cl-incf pos))))
    (when (and (> len 0)
               (or (< (aref pat (1- len)) ?0) (> (aref pat (1- len)) ?9)))
      (push 0 values))
    (setq letters (apply #'string (nreverse letters))
          values (vconcat (nreverse values)))
    (let ((start 0) (end (length values)))
      (while (and (< start end) (= (aref values start) 0)) (cl-incf start))
      (while (and (> end start) (= (aref values (1- end)) 0)) (cl-decf end))
      (when (> end start)
        (list letters start (cl-subseq values start end))))))

(defun ekp-hyphen--decode-carets (line coding)
  "Expand TeX ^^xx hex escapes in LINE using dictionary CODING."
  (if (not (string-search "^^" line))
      line
    (replace-regexp-in-string
     "\\^\\^\\([0-9a-fA-F]\\{2\\}\\)"
     (lambda (m)
       (decode-coding-string
        (unibyte-string (string-to-number (match-string 1 m) 16))
        coding))
     line t t)))

(defun ekp-hyphen--compile (path &optional language)
  "Compile dictionary at PATH into ekp-hyphen struct.
Decodes PATH using the charset declared on line 1, honors
LEFTHYPHENMIN, RIGHTHYPHENMIN, COMPOUND*HYPHENMIN, NOHYPHEN, and
two-level NEXTLEVEL sections, and signals
`ekp-hyphen-unsupported-pattern' for replacement patterns.
LANGUAGE identifies the dictionary in that condition."
  (let ((coding (ekp-hyphen--read-charset path))
        (patterns (make-hash-table :test 'equal))
        (next-patterns nil)
        (maxlen 0) (next-maxlen 0)
        (left 2) (right 2)
        (cleft nil) (cright nil)
        (nohyphen nil)
        (level 1)
        (alternative-count 0))
    (with-temp-buffer
      (let ((coding-system-for-read coding))
        (insert-file-contents path))
      (forward-line 1)
      (while (not (eobp))
        (let ((line (string-trim (buffer-substring-no-properties
                                  (point) (line-end-position)))))
          (cond
           ((or (string-empty-p line) (string-match-p "^[%#]" line)) nil)
           ((string-match "^\\(LEFT\\|RIGHT\\)HYPHENMIN[ \t]+\\([0-9]+\\)"
                          line)
            (let ((n (string-to-number (match-string 2 line))))
              (if (equal (match-string 1 line) "LEFT")
                  (setq left n)
                (setq right n))))
           ((string-match
             "^COMPOUND\\(LEFT\\|RIGHT\\)HYPHENMIN[ \t]+\\([0-9]+\\)" line)
            (let ((n (string-to-number (match-string 2 line))))
              (if (equal (match-string 1 line) "LEFT")
                  (setq cleft n)
                (setq cright n))))
           ((string-match "^NOHYPHEN[ \t]+\\(.+\\)" line)
            (setq nohyphen
                  (delete-dups
                   (append nohyphen
                           (ekp-hyphen--parse-nohyphen
                            (match-string 1 line))))))
           ((string-match-p "^NEXTLEVEL\\(?:[ \t]\\|$\\)" line)
            (when (= level 1)
              (setq level 2
                    next-patterns (make-hash-table :test 'equal))))
           ((string-search "/" line)
            (cl-incf alternative-count))
           (t
            (let* ((decoded (ekp-hyphen--decode-carets line coding))
                   (parsed (ekp-hyphen--parse-pattern decoded)))
              (when parsed
                (if (= level 1)
                    (progn
                      (puthash (car parsed) (cdr parsed) patterns)
                      (setq maxlen (max maxlen (length (car parsed)))))
                  (puthash (car parsed) (cdr parsed) next-patterns)
                  (setq next-maxlen
                        (max next-maxlen (length (car parsed))))))))))
        (forward-line 1)))
    (when (> alternative-count 0)
      (signal 'ekp-hyphen-unsupported-pattern
              (list (or language path) path alternative-count)))
    (when (and next-patterns (zerop (hash-table-count patterns)))
      (setq patterns next-patterns
            maxlen next-maxlen
            next-patterns nil
            next-maxlen 0))
    (ekp-hyphen--create :patterns patterns
                        :cache (make-hash-table :test 'equal)
                        :maxlen maxlen
                        :left left :right right
                        :next-patterns next-patterns
                        :next-maxlen next-maxlen
                        :nohyphen nohyphen
                        :compound-left (or cleft left)
                        :compound-right (or cright right))))

;;; Hyphenation Algorithm

(defun ekp-hyphen--match-table (patterns maxlen lower)
  "Compute Liang break positions in LOWER using PATTERNS and MAXLEN."
  (let* ((padded (concat "." lower "."))
         (len (length padded))
         (wlen (length lower))
         (prio (make-vector (1+ len) 0)))
    (dotimes (i (1- len))
      (cl-loop for j from (1+ i) to (min (+ i maxlen) len)
               for pat = (gethash (substring padded i j) patterns)
               when pat do
               (let ((off (car pat)) (vals (cadr pat)))
                 (dotimes (k (length vals))
                   (let ((pos (+ i off k)))
                     (when (< pos (length prio))
                       (aset prio pos (max (aref prio pos)
                                           (aref vals k)))))))))
    (let (result)
      (dotimes (i (length prio))
        (when (cl-oddp (aref prio i))
          (let ((p (1- i)))
            (when (and (> p 0) (< p wlen))
              (push p result)))))
      (nreverse result))))

(defun ekp-hyphen--compute-two-level (h lower)
  "Compute two-level (compound + syllable) breaks for LOWER in H."
  (let* ((wlen (length lower))
         (l1 (ekp-hyphen--match-table
              (ekp-hyphen-patterns h) (ekp-hyphen-maxlen h) lower))
         (next-pats (ekp-hyphen-next-patterns h))
         (next-max (ekp-hyphen-next-maxlen h))
         (cleft (or (ekp-hyphen-compound-left h) (ekp-hyphen-left h)))
         (cright (or (ekp-hyphen-compound-right h) (ekp-hyphen-right h)))
         (bounds (append (list 0) l1 (list wlen)))
         (all (copy-sequence l1)))
    (while (cdr bounds)
      (let* ((start (car bounds))
             (end (cadr bounds))
             (sublen (- end start)))
        (when (> sublen 1)
          (dolist (p (ekp-hyphen--match-table
                      next-pats next-max
                      (substring lower start end)))
            (when (and (or (= start 0) (>= p cleft))
                       (or (= end wlen) (<= p (- sublen cright))))
              (push (+ start p) all)))))
      (setq bounds (cdr bounds)))
    (sort (delete-dups all) #'<)))

(defun ekp-hyphen--compute (h word)
  "Compute break positions for WORD using hyphenator H."
  (let* ((lower (downcase word))
         (wlen (length lower))
         (positions (if (ekp-hyphen-next-patterns h)
                        (ekp-hyphen--compute-two-level h lower)
                      (ekp-hyphen--match-table
                       (ekp-hyphen-patterns h)
                       (ekp-hyphen-maxlen h)
                       lower)))
         (nohyphen (ekp-hyphen-nohyphen h)))
    (if (null nohyphen)
        positions
      (cl-remove-if
       (lambda (p)
         (or (<= p 0) (>= p wlen)
             (memq (aref lower (1- p)) nohyphen)
             (memq (aref lower p) nohyphen)))
       positions))))

(defun ekp-hyphen--positions (h word)
  "Return cached break positions for WORD using hyphenator H."
  (let* ((key (downcase word))
         (cache (ekp-hyphen-cache h))
         (cached (gethash key cache ekp-hyphen--cache-miss)))
    (if (eq cached ekp-hyphen--cache-miss)
        (progn
          (when (>= (hash-table-count cache) ekp-hyphen--word-cache-limit)
            (clrhash cache))
          (puthash key (ekp-hyphen--compute h word) cache))
      cached)))

;;; Public and Internal Entry Points

(defun ekp-hyphen-create (&optional lang file left right)
  "Create hyphenator for LANG or dictionary FILE.
LEFT/RIGHT override the minimum characters kept before/after breaks;
by default the dictionary's own LEFTHYPHENMIN/RIGHTHYPHENMIN apply
\(2/2 when it declares none)."
  (let ((path (or (and lang (ekp-hyphen--resolve-lang lang)) file)))
    (unless path
      (signal 'ekp-hyphen-dictionary-not-found (list lang)))
    (when-let* ((count (gethash path ekp-hyphen--unsupported-cache)))
      (signal 'ekp-hyphen-unsupported-pattern
              (list (or lang path) path count)))
    (let ((h (or (gethash path ekp-hyphen--cache)
                 (condition-case err
                     (puthash path (ekp-hyphen--compile path lang)
                              ekp-hyphen--cache)
                   (ekp-hyphen-unsupported-pattern
                    (puthash path (nth 3 err)
                             ekp-hyphen--unsupported-cache)
                    (signal (car err) (cdr err)))))))
      (if (or left right)
          (ekp-hyphen--create :patterns (ekp-hyphen-patterns h)
                              :cache (ekp-hyphen-cache h)
                              :maxlen (ekp-hyphen-maxlen h)
                              :left (or left (ekp-hyphen-left h))
                              :right (or right (ekp-hyphen-right h))
                              :next-patterns (ekp-hyphen-next-patterns h)
                              :next-maxlen (ekp-hyphen-next-maxlen h)
                              :nohyphen (ekp-hyphen-nohyphen h)
                              :compound-left (ekp-hyphen-compound-left h)
                              :compound-right (ekp-hyphen-compound-right h))
        h))))

(defun ekp-hyphen--valid-positions (h word)
  "Return valid break positions in WORD for H, respecting margins."
  (let ((left (ekp-hyphen-left h))
        (right (- (length word) (ekp-hyphen-right h))))
    (cl-remove-if-not (lambda (p) (and (>= p left) (<= p right)))
                      (ekp-hyphen--positions h word))))

(defun ekp-hyphen--inserted (h word &optional hyphen)
  "Return WORD with HYPHEN inserted at H's break points."
  (let ((positions (ekp-hyphen--valid-positions h word)))
    (if (null positions)
        word
      (let ((hyphen (or hyphen "-")) (start 0) parts)
        (dolist (pos positions)
          (push (substring word start pos) parts)
          (push hyphen parts)
          (setq start pos))
        (push (substring word start) parts)
        (apply #'concat (nreverse parts))))))

(defun ekp-hyphen--boxes (h word)
  "Split WORD into syllables at H's break points."
  (split-string (ekp-hyphen--inserted h word " ") " "))

(provide 'ekp-hyphen)

;;; ekp-hyphen.el ends here
