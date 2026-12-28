;;; etaf-doc-markdown-code.el --- Fenced code block rendering for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Fenced and indented code block rendering for `etaf-doc': fence info parsing,
;; line highlight/diff/focus/word-highlight annotations, line numbers,
;; collapsible long blocks, syntax highlighting via `etaf-doc-highlight', and
;; `:code-line-starts' source-span stamping.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-highlight)
(require 'etaf-doc-span)
(require 'etaf-doc-markdown-inline-view)

(defcustom etaf-doc-markdown-code-renderers nil
  "Renderers for one fenced language, as an alist of (LANGUAGE . FUNCTION).
FUNCTION receives the block and ENV and returns a View, or nil to keep the
default.  ENV's `:render-code-block' is consulted first."
  :type '(alist :key-type string :value-type function)
  :group 'text)

(defun etaf-doc-markdown--code-block-renderer (block env)
  "Return the View ENV's renderer for BLOCK's language draws, or nil."
  (let* ((lang (plist-get block :lang))
         (entry (and lang (assoc (downcase lang) etaf-doc-markdown-code-renderers))))
    (or (when-let* ((renderer (plist-get env :render-code-block)))
          (funcall renderer block env))
        (when-let* ((renderer (cdr entry)))
          (funcall renderer block env)))))

(defun etaf-doc-markdown--code-block-node (block env)
  "Return the code block View of BLOCK in ENV."
  (or (etaf-doc-markdown--code-block-renderer block env)
      (etaf-doc-markdown--default-code-block-node block env)))

(defconst etaf-doc-markdown--code-mark-regexp
  "[ \t]*\\(?:\\(?://\\|#\\|;\\|<!--\\)[ \t]*\\)?\\[!code \\([^]]+\\)\\][ \t]*\\(?:-->[ \t]*\\)?\\'"
  "Trailing marker a code line uses to state how it is painted.")

(defun etaf-doc-markdown--code-numbers (spec)
  "Return the line numbers SPEC names, as `(LOW . HIGH)' pairs."
  (let ((numbers nil))
    (dolist (part (split-string (or spec "") "[, ]+" t))
      (cond
       ((string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)\\'" part)
        (push (cons (string-to-number (match-string 1 part))
                    (string-to-number (match-string 2 part)))
              numbers))
       ((string-match "\\`[0-9]+\\'" part)
        (let ((number (string-to-number part)))
          (push (cons number number) numbers)))))
    numbers))

(defun etaf-doc-markdown--code-line-marked-p (line-number ranges)
  "Return non-nil when 1-based LINE-NUMBER falls inside any range in RANGES."
  (cl-some (lambda (range)
             (and (<= (car range) line-number)
                  (<= line-number (cdr range))))
           ranges))

(defun etaf-doc-markdown--code-info (block)
  "Return BLOCK's fence options plist."
  (let* ((info (or (plist-get block :info) ""))
         (title (when (string-match "title=\"\\([^\"]*\\)\"" info)
                  (match-string 1 info)))
         (spec (when (string-match "{\\([^}]*\\)}" info)
                 (match-string 1 info)))
         (numbers (cond
                   ((string-match ":no-line-numbers" info) nil)
                   ((string-match ":line-numbers=\\([0-9]+\\)" info)
                    (string-to-number (match-string 1 info)))
                   ((string-match ":line-numbers" info) 1)
                   (t nil)))
         (collapsed (cond
                     ((string-match ":no-collapsed-lines" info) nil)
                     ((string-match ":collapsed-lines=\\([0-9]+\\)" info)
                      (max 1 (string-to-number (match-string 1 info))))
                     ((string-match ":collapsed-lines\\b" info) 15)
                     (t nil)))
         (whitespace (and (string-match-p ":whitespace\\b" info) t))
         (indent-guides (and (string-match-p ":indent-guides\\b" info) t))
         (stripped (replace-regexp-in-string
                    "title=\"[^\"]*\"\\|{[^}]*}\\|:no-line-numbers\\|:line-numbers\\(=[0-9]+\\)?\\|:no-collapsed-lines\\|:collapsed-lines\\(=[0-9]+\\)?\\|:whitespace\\b\\|:indent-guides\\b"
                    "" info))
         (words nil)
         (pos 0))
    (while (string-match "/\\([^/ \t\n][^/\n]*?\\)/" stripped pos)
      (push (match-string 1 stripped) words)
      (setq pos (match-end 0)))
    (setq stripped (string-trim
                    (replace-regexp-in-string "/[^/ \t\n][^/\n]*?/" "" stripped)))
    (list :lang (and (not (equal stripped ""))
                     (car (split-string stripped "[ \t]+" t)))
          :title title
          :lines (etaf-doc-markdown--code-numbers spec)
          :numbers numbers
          :collapsed-lines collapsed
          :words (nreverse words)
          :whitespace whitespace
          :indent-guides indent-guides)))

(defun etaf-doc-markdown--code-line-states (lines)
  "Return one paint state per entry of LINES and the text without markers."
  (let ((texts nil)
        (states nil)
        (line-words nil)
        (focus nil))
    (dolist (line lines)
      (let ((state nil)
            (count 0)
            (words nil))
        (while (and (string-search "[!code " line)
                    (string-match etaf-doc-markdown--code-mark-regexp line))
          (let ((word (match-string 1 line)))
            (setq line (substring line 0 (match-beginning 0)))
            (cond
             ((equal word "highlight") (setq state 'highlight))
             ((equal word "++") (setq state 'add))
             ((equal word "--") (setq state 'remove))
             ((equal word "warning") (setq state 'warning))
             ((equal word "error") (setq state 'error))
             ((string-match "\\`word:\\(.+\\)\\'" word)
              (let ((term (string-trim (match-string 1 word))))
                (unless (string-empty-p term)
                  (push term words))))
             ((string-match "\\`focus\\(?::\\([0-9]+\\)\\)?\\'" word)
              (setq state 'focus)
              (setq count (if (match-string 1 word)
                              (string-to-number (match-string 1 word)) 0))))))
        (setq focus (or focus (eq state 'focus)))
        (push line texts)
        (push (cons state count) states)
        (push (nreverse words) line-words)))
    (list :texts (nreverse texts)
          :states (nreverse states)
          :words (nreverse line-words)
          :focus focus)))

(defun etaf-doc-markdown--code-highlight-words (runs words word-fill)
  "Split RUNS so every occurrence of WORDS carries `:word-highlight' WORD-FILL."
  (let ((clean-words (cl-remove-if
                      (lambda (w) (or (not (stringp w)) (string-empty-p w)))
                      words)))
    (if (null clean-words)
        runs
      (let ((regexp (mapconcat #'regexp-quote clean-words "\\|")))
        (cl-loop
         for run in runs
         append
         (let ((text (or (plist-get run :text) ""))
               (props (plist-get run :props))
               (pos 0)
               (out nil))
           (while (and (< pos (length text))
                       (string-match regexp text pos))
             (let ((mb (match-beginning 0))
                   (me (match-end 0)))
               (when (> mb pos)
                 (push (list :text (substring text pos mb) :props props) out))
               (push (list :text (substring text mb me)
                           :props (plist-put (copy-sequence props)
                                             :word-highlight word-fill))
                     out)
               (setq pos (max (1+ pos) me))))
           (when (< pos (length text))
             (push (list :text (substring text pos) :props props) out))
           (nreverse out)))))))

(defun etaf-doc-markdown--code-decorate-run (run state whitespace indent-guides faint)
  "Decorate one code RUN mutating cons STATE `(IN-INDENT . COL)'; return runs."
  (let* ((text (or (plist-get run :text) ""))
         (props (plist-get run :props))
         (out nil)
         (buf ""))
    (cl-flet ((flush ()
                (unless (string-empty-p buf)
                  (push (list :text buf :props props) out)
                  (setq buf ""))))
      (dotimes (i (length text))
        (let ((ch (aref text i))
              (in-indent (car state))
              (col (cdr state)))
          (cond
           ((and in-indent (eq ch ?\s))
            (flush)
            (let ((glyph (cond
                          ((and indent-guides (> col 0) (zerop (% col 2))) "│")
                          (whitespace "·")
                          (t " "))))
              (push (list :text glyph
                          :props (if (equal glyph " ") props
                                   (list :color faint :raw-color t)))
                    out))
            (setcdr state (1+ col)))
           ((eq ch ?\t)
            (flush)
            (push (list :text (if whitespace "→ " "  ")
                        :props (if whitespace (list :color faint :raw-color t) props))
                  out)
            (setcdr state (+ col 2)))
           ((and whitespace (eq ch ?\s))
            (flush)
            (push (list :text "·" :props (list :color faint :raw-color t)) out)
            (setcdr state (1+ col)))
           (t
            (setcar state nil)
            (setq buf (concat buf (char-to-string ch)))
            (setcdr state (1+ col))))))
      (flush))
    (nreverse out)))

(defun etaf-doc-markdown--code-decorate-leading (runs whitespace indent-guides faint)
  "Decorate leading indentation in RUNS when WHITESPACE or INDENT-GUIDES is set."
  (if (not (or whitespace indent-guides))
      runs
    (let ((state (cons t 0))
          (out nil))
      (dolist (run runs (nreverse out))
        (if (not (or (car state) whitespace))
            (push run out)
          (dolist (piece (etaf-doc-markdown--code-decorate-run
                          run state whitespace indent-guides faint))
            (push piece out)))))))

(defun etaf-doc-markdown--code-split-runs (runs)
  "Split RUNS at newlines, returning one run list per line."
  (let ((lines (list nil)))
    (dolist (run runs)
      (let ((text (plist-get run :text))
            (start 0))
        (while (<= start (length text))
          (let ((newline (string-search "\n" text start)))
            (if newline
                (progn
                  (when (> newline start)
                    (setcar lines
                            (cons (plist-put (copy-sequence run) :text
                                             (substring text start newline))
                                  (car lines))))
                  (setq lines (cons nil lines))
                  (setq start (1+ newline)))
              (when (> (length text) start)
                (setcar lines
                        (cons (plist-put (copy-sequence run) :text
                                         (substring text start))
                              (car lines))))
              (setq start (1+ (length text))))))))
    (mapcar #'nreverse (nreverse lines))))

(defun etaf-doc-markdown--code-stamp-line-runs (line-runs line-start)
  "Stamp `etaf-doc-source-span' onto LINE-RUNS anchored at LINE-START."
  (if (not (integerp line-start))
      line-runs
    (let ((col 0)
          (out nil))
      (dolist (run line-runs (nreverse out))
        (let* ((text (or (plist-get run :text) ""))
               (len (length text))
               (stamped (etaf-doc-span-propertize
                         text (cons (+ line-start col) (+ line-start col len)))))
          (setq col (+ col len))
          (push (plist-put (copy-sequence run) :text stamped) out))))))

(defun etaf-doc-markdown--code-line-colour (props env surface dim)
  "Return the ink of a code run with PROPS on SURFACE, dimmed when DIM."
  (let* ((dark (etaf-doc-markdown--dark-page-p env))
         (ink (etaf-doc-markdown--env-color env :ink))
         (colour (or (etaf-doc-highlight-color props dark)
                     (or (plist-get props :color) ink))))
    (etaf-color-legible
     (if dim (etaf-color-mix colour surface 0.55) colour)
     surface)))

(defun etaf-doc-markdown--code-row (line-runs kind number number-width fill dim
                                             env code-bg mono ink muted
                                             &optional colour-fn line-start)
  "Return one painted code ROW with optional COLOUR-FN and LINE-START span."
  (let* ((surface (or fill code-bg))
         (resolve (or colour-fn
                      (lambda (props s d)
                        (etaf-doc-markdown--code-line-colour props env s d))))
         (children
          (if line-runs
              (mapcar
               (lambda (run)
                 (let* ((props (plist-get run :props))
                        (wfill (plist-get props :word-highlight))
                        (raw-color (plist-get props :raw-color))
                        (run-surface (or wfill surface))
                        (clean-props (let ((copy (copy-sequence props)))
                                       (setq copy (plist-put copy :word-highlight nil))
                                       (setq copy (plist-put copy :raw-color nil))
                                       copy))
                        (final-props
                         (append
                          (plist-put clean-props
                                     :color (if raw-color
                                                (plist-get props :color)
                                              (funcall resolve props run-surface dim)))
                          (when wfill (list :background-color wfill)))))
                   (etaf-node 'text final-props (list (plist-get run :text)))))
               line-runs)
            (list (etaf-node 'text
                             (list :color (if dim muted ink))
                             (list (if (integerp line-start)
                                       (etaf-doc-span-propertize
                                        " " (cons line-start line-start))
                                     " ")))))))
    (if (and (null number) (not (memq kind '(add remove))))
        (etaf-node
         'box
         (append (list :width 'stretch :padding-inline '(ch 2) :wrap-mode 'word)
                 (when fill (list :background-color fill)))
         children)
      (etaf-node
       'flex
       (append (list :width 'stretch :align-items 'start :padding-inline '(ch 2))
               (when fill (list :background-color fill)))
       (append
        (when number
          (list (etaf-node
                 'box (list :padding-right '(ch 1))
                 (list (etaf-node 'text
                                  (list :font-family mono
                                        :color (etaf-color-legible muted surface))
                                  (list (format (format "%%%dd " number-width)
                                                number)))))))
        (when (memq kind '(add remove))
          (list (etaf-node
                 'text
                 (list :font-family mono
                       :color (etaf-color-legible
                               (etaf-doc-markdown--env-color-or
                                env (if (eq kind 'add) :ok :danger) :accent)
                               surface))
                 (list (if (eq kind 'add) "+ " "- ")))))
        (list (etaf-node 'box
                         (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                         children)))))))

(defun etaf-doc-markdown--code-row-fill (kind index line-ranges env accent code-bg)
  "Return background fill color for code row INDEX with state KIND, or nil."
  (cond
   ((eq kind 'highlight)
    (etaf-color-mix accent code-bg 0.82))
   ((eq kind 'add)
    (etaf-color-mix (etaf-doc-markdown--env-color-or env :ok :accent) code-bg 0.80))
   ((memq kind '(remove error))
    (etaf-color-mix (etaf-doc-markdown--env-color-or env :danger :accent) code-bg 0.80))
   ((eq kind 'warning)
    (etaf-color-mix (etaf-doc-markdown--env-color-or env :warn :accent) code-bg 0.80))
   ((etaf-doc-markdown--code-line-marked-p (1+ index) line-ranges)
    (etaf-color-mix accent code-bg 0.82))))

(defun etaf-doc-markdown--code-header-view (label title clean line-count env
                                                 mono border ink muted accent hover)
  "Return the code block header View with copy action."
  (let ((on-copy (plist-get env :on-copy)))
    (etaf-node
     'flex
     (list :width 'stretch :align-items 'center
           :border-bottom (list '(px 1) 'solid border)
           :padding '((lh 0) (ch 2)))
     (list
      (etaf-node 'text
                 (list :font-family mono
                       :font-weight (if title 'bold nil)
                       :color (if title ink muted))
                 (list label))
      (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
      (etaf-node 'text
                 (append
                  (list :color accent :role 'button :tab-index 0
                        :pointer 'hand
                        :help-echo "把这段代码复制下来"
                        :on-press (lambda ()
                                    (kill-new clean)
                                    (when (functionp on-copy)
                                      (funcall on-copy 'code clean line-count))))
                  (when hover
                    (list :hover-style (list :background-color hover))))
                 (list " 复制 "))))))

(defun etaf-doc-markdown--code-fold-footer (line-count collapsed-limit expanded
                                                      fold-key env border accent hover)
  "Return collapsible expand/collapse footer View for a long code block."
  (let ((hidden (- line-count collapsed-limit)))
    (etaf-node
     'box
     (list :width 'stretch
           :border-top (list '(px 1) 'solid border)
           :padding '((lh 0) (ch 2))
           :text-align 'center)
     (list
      (etaf-node
       'text
       (append
        (list :color accent :font-weight 'bold
              :role 'button :tab-index 0 :pointer 'hand
              :help-echo (if expanded "收起代码块" "展开完整代码")
              :on-press (lambda ()
                          (etaf-doc-markdown--set-block-state
                           env fold-key (not expanded))))
        (when hover
          (list :hover-style (list :background-color hover))))
       (list (if expanded
                 (format " ▴ 收起代码（共 %d 行） " line-count)
               (format " ▾ 展开剩余 %d 行（共 %d 行） "
                       hidden line-count))))))))

(defun etaf-doc-markdown--code-focus-lines (states focus-any)
  "Return list of focused 0-based line indices from STATES when FOCUS-ANY."
  (let ((focus-lines nil))
    (when focus-any
      (cl-loop for state in states
               for index from 0
               when (eq (car state) 'focus)
               do (dotimes (offset (1+ (or (cdr state) 0)))
                    (push (+ index offset) focus-lines))))
    focus-lines))

(defun etaf-doc-markdown--code-colour-resolver (dark ink)
  "Return memoized color resolver closure for code runs in DARK theme with INK."
  (let ((cache (make-hash-table :test #'equal)))
    (lambda (props surface dim)
      (let* ((role (plist-get props :role))
             (raw (or (etaf-doc-highlight-color props dark)
                      (plist-get props :color)
                      ink))
             (ckey (list role raw surface dim)))
        (or (gethash ckey cache)
            (puthash ckey
                     (etaf-color-legible
                      (if dim (etaf-color-mix raw surface 0.55) raw)
                      surface)
                     cache))))))

(defun etaf-doc-markdown--default-code-block-node (block env)
  "Return the default fenced code block View of BLOCK in ENV."
  (let* ((mono (etaf-doc-markdown--mono-family env))
         (frame (or (not (plist-member block :frame)) (plist-get block :frame)))
         (border (etaf-doc-markdown--env-color env :border))
         (info (etaf-doc-markdown--code-info block))
         (lang (plist-get info :lang))
         (title (plist-get info :title))
         (label (or title lang))
         (numbers (plist-get info :numbers))
         (collapsed-limit (plist-get info :collapsed-lines))
         (text (string-trim-right (or (plist-get block :text) "") "\n"))
         (parsed (etaf-doc-markdown--code-line-states (split-string text "\n")))
         (texts (plist-get parsed :texts))
         (states (plist-get parsed :states))
         (per-line-words (plist-get parsed :words))
         (focus-any (plist-get parsed :focus))
         (clean (mapconcat #'identity texts "\n"))
         (code-bg (etaf-doc-markdown--code-color env))
         (ink (etaf-doc-markdown--env-color env :ink))
         (muted (etaf-doc-markdown--env-color env :muted))
         (faint (etaf-doc-markdown--env-color-or env :faint :muted))
         (accent (etaf-doc-markdown--env-color-or env :accent :link))
         (word-fill (etaf-doc-markdown--env-color-or env :warn-soft :accent-soft))
         (runs (unless (and (plist-member env :highlight-code)
                            (null (plist-get env :highlight-code)))
                 (etaf-doc-highlight-code lang clean)))
         (run-lines (if runs
                        (etaf-doc-markdown--code-split-runs runs)
                      (mapcar (lambda (line) (list (list :text line))) texts)))
         (line-starts (plist-get block :code-line-starts))
         (line-ranges (plist-get info :lines))
         (number-width (length (number-to-string
                                (+ (or numbers 1) (max 0 (1- (length texts)))))))
         (focus-lines (etaf-doc-markdown--code-focus-lines states focus-any))
         (line-count (length texts))
         (collapsible (and collapsed-limit (> line-count collapsed-limit)))
         (fold-key (cons 'code-expanded
                         (or (plist-get block :begin)
                             (plist-get block :id)
                             (secure-hash 'sha1 clean))))
         (expanded (or (not collapsible)
                       (etaf-doc-markdown--block-state env fold-key nil)))
         (visible-count (if expanded line-count collapsed-limit))
         (hover (etaf-doc-markdown--hover-fill env))
         (resolve-colour
          (etaf-doc-markdown--code-colour-resolver
           (etaf-doc-markdown--dark-page-p env) ink))
         (rows
          (cl-loop for line-runs in run-lines
                   for state in states
                   for lwords in per-line-words
                   for index from 0 below visible-count
                   for lstart = (and line-starts (nth index line-starts))
                   for stamped = (etaf-doc-markdown--code-stamp-line-runs
                                  line-runs lstart)
                   for decorated = (etaf-doc-markdown--code-decorate-leading
                                    (etaf-doc-markdown--code-highlight-words
                                     stamped (append (plist-get info :words) lwords)
                                     word-fill)
                                    (plist-get info :whitespace)
                                    (plist-get info :indent-guides) faint)
                   for fill = (etaf-doc-markdown--code-row-fill
                               (car state) index line-ranges env accent code-bg)
                   for dim = (and focus-any (not (memq index focus-lines)))
                   collect (etaf-doc-markdown--code-row
                            decorated (car state)
                            (and numbers (+ numbers index))
                            number-width fill dim env code-bg mono ink muted
                            resolve-colour lstart)))
         (body (etaf-node 'column
                          (list :width 'stretch :item-gap '(lh 0)
                                :padding '((lh 1) (ch 0)))
                          rows))
         (header (when (and label
                            (or (not (plist-member block :header))
                                (plist-get block :header)))
                   (etaf-doc-markdown--code-header-view
                    label title clean line-count env mono border ink muted accent hover)))
         (fold-footer
          (when collapsible
            (etaf-doc-markdown--code-fold-footer
             line-count collapsed-limit expanded fold-key env border accent hover))))
    (etaf-node 'box
               (append (list :width 'stretch :translate 'no :background-color code-bg)
                       (when frame (list :border (list '(px 1) 'solid border))))
               (append (when header (list header))
                       (list body)
                       (when fold-footer (list fold-footer))))))

(provide 'etaf-doc-markdown-code)
;;; etaf-doc-markdown-code.el ends here
