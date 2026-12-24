;;; etaf-org-parse-inlines.el --- Inline markup parser for etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal parser module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc)
(require 'etaf-org-entities)
(require 'etaf-org-parse-core)

(defconst etaf-org--inline-candidate
  (concat "\\[\\[\\|\\[fn:\\|\\[cite\\|\\[@\\|<[0-9]\\|<%%(\\|\\[[0-9]"
          "\\|<\\(?:https?\\|mailto\\|file\\):[^ \t\n>]+"
          "\\|<\\{2,3\\}\\|{{{\\|@@\\|==\\|!!"
          "\\|\\(?:src\\|call\\)_[A-Za-z0-9_+-]+"
          "\\|\\(?:https?\\|mailto\\):[^ \t\n]+"
          "\\|\\\\"
          "\\|[*_/+=~^$]")
  "Regexp matching the first character of any inline Org construct.")

(defun etaf-org--ascii-alnum-p (char)
  "Return non-nil when CHAR is an ASCII letter or digit."
  (and (integerp char)
       (or (and (>= char ?a) (<= char ?z))
           (and (>= char ?A) (<= char ?Z))
           (and (>= char ?0) (<= char ?9)))))

(defun etaf-org--boundary-ok-p (string position)
  "Return non-nil when emphasis may start or end at POSITION in STRING.
ASCII letters/digits block boundaries (so `foo_bar' stays literal), while
CJK ideographs allow emphasis (`中文*粗体*中文')."
  (let ((char (and (>= position 0) (< position (length string))
                   (aref string position))))
    (not (etaf-org--ascii-alnum-p char))))

(defun etaf-org--text-node (text)
  "Return a text inline node for TEXT."
  (list :type 'text :text text))

(defun etaf-org--inline-at-emphasis (ctx string start)
  "Parse an Org emphasis or code construct of STRING at START."
  (let* ((marker (aref string start))
         (verbatim (memq marker '(?= ?~)))
         (end (length string))
         (search (1+ start))
         (found nil))
    (when (and (etaf-org--boundary-ok-p string (1- start))
               (< search end)
               (not (memq (aref string search) '(?\s ?\t ?\n))))
      (while (and (not found)
                  (string-match (regexp-quote (char-to-string marker))
                                string search))
        (let ((close (match-beginning 0)))
          (if (and (> close (1+ start))
                   (not (memq (aref string (1- close)) '(?\s ?\t ?\n)))
                   (etaf-org--boundary-ok-p string (1+ close)))
              (setq found close)
            (setq search (1+ close)))))
      (when found
        (let ((content (substring string (1+ start) found)))
          (cons
           (if verbatim
               (list :type 'code :verbatim (eq marker ?=) :text content)
             (list :type 'emphasis
                   :marker (char-to-string marker)
                   :children (etaf-org--parse-inlines ctx content)))
           (1+ found)))))))

(defun etaf-org--inline-at-mark (ctx string start)
  "Parse `==highlight==' in `etaf' flavor at START in STRING."
  (when (and (etaf-org--feature-p ctx :inline-marks)
             (etaf-org--boundary-ok-p string (1- start))
             (< (+ start 3) (length string))
             (eq (aref string start) ?=)
             (eq (aref string (1+ start)) ?=)
             (not (memq (aref string (+ start 2)) '(?\s ?\t ?=))))
    (when (string-match "==" string (+ start 2))
      (let* ((close (match-beginning 0))
             (content (substring string (+ start 2) close)))
        (when (and (not (string-empty-p content))
                   (not (memq (aref content (1- (length content))) '(?\s ?\t)))
                   (etaf-org--boundary-ok-p string (+ close 2)))
          (cons (list :type 'mark
                      :children (etaf-org--parse-inlines ctx content))
                (+ close 2)))))))

(defun etaf-org--inline-at-spoiler (ctx string start)
  "Parse `!!spoiler!!' in `etaf' flavor at START in STRING."
  (when (and (etaf-org--feature-p ctx :spoilers)
             (etaf-org--boundary-ok-p string (1- start))
             (< (+ start 3) (length string))
             (eq (aref string start) ?!)
             (eq (aref string (1+ start)) ?!)
             (not (memq (aref string (+ start 2)) '(?\s ?\t ?!))))
    (when (string-match "!!" string (+ start 2))
      (let* ((close (match-beginning 0))
             (content (substring string (+ start 2) close)))
        (when (and (not (string-empty-p content))
                   (not (memq (aref content (1- (length content))) '(?\s ?\t)))
                   (etaf-org--boundary-ok-p string (+ close 2)))
          (cons (list :type 'spoiler
                      :text content
                      :children (etaf-org--parse-inlines ctx content))
                (+ close 2)))))))

(defun etaf-org--substitute-map (string table)
  "Translate every char of STRING via TABLE, or return nil if any is unmapped."
  (let ((result nil) (ok t) (index 0) (length (length string)))
    (while (and ok (< index length))
      (let ((mapped (cdr (assq (aref string index) table))))
        (if mapped (push mapped result) (setq ok nil)))
      (cl-incf index))
    (when (and ok (not (string-empty-p string)))
      (apply #'concat (nreverse result)))))

(defun etaf-org--match-at (regexp string pos)
  "Return non-nil when REGEXP matches STRING starting exactly at POS."
  (and (<= pos (length string))
       (string-match regexp string pos)
       (= (match-beginning 0) pos)))

(defun etaf-org--subsup-bare-ok-p (string start marker prev)
  "Return non-nil when bare sub/superscript MARKER at START is valid."
  (or (eq marker ?^)
      (and (etaf-org--ascii-alnum-p prev)
           (or (< start 2)
               (let ((pp (aref string (- start 2))))
                 (not (or (etaf-org--ascii-alnum-p pp) (eq pp ?_))))))))

(defun etaf-org--inline-at-subsup (ctx string start)
  "Parse subscript or superscript at START in STRING, respecting `^:' option."
  (let* ((opt (plist-get (or (etaf-org-ctx-options ctx)
                             (etaf-org--default-options))
                         :subsup))
         (prev (and (> start 0) (aref string (1- start))))
         (end (length string)))
    (when (and opt prev (< (1+ start) end)
               (not (memq prev '(?\s ?\t ?\n ?\( ?\[ ?\{ ?_ ?^ ?* ?/ ?= ?~ ?+))))
      (let* ((marker (aref string start))
             (kind (if (eq marker ?_) 'sub 'sup))
             (table (if (eq marker ?_) etaf-org-subscripts etaf-org-superscripts))
             (next-pos (1+ start))
             (match
              (cond
               ((eq (aref string next-pos) ?{)
                (when-let* ((close (string-match "}" string (+ start 2))))
                  (cons (substring string (+ start 2) close) (1+ close))))
               ((eq opt 'brace) nil)
               ((etaf-org--match-at "[+-]?[0-9]+" string next-pos)
                (cons (substring string next-pos (match-end 0)) (match-end 0)))
               ((and (etaf-org--subsup-bare-ok-p string start marker prev)
                     (etaf-org--match-at
                      (if (eq marker ?_) "[A-Za-z0-9]\\b" "[A-Za-z][A-Za-z0-9]*")
                      string next-pos))
                (cons (substring string next-pos (match-end 0)) (match-end 0))))))
        (when-let* ((raw (car match))
                    (mapped (etaf-org--substitute-map raw table)))
          (cons (list :type 'subsup :kind kind :text mapped) (cdr match)))))))

(defun etaf-org--tex-to-unicode (text)
  "Convert TeX formula TEXT into crisp Unicode typography for inline display.
Uses `etaf-doc-markdown-math-text' for fractions, roots, superscripts and
subscripts, then resolves any remaining Org entity macros."
  (let ((case-fold-search nil)
        (cleaned (or text "")))
    (setq cleaned (replace-regexp-in-string "\\\\\\(?:left\\|right\\)\\b" "" cleaned t t))
    (setq cleaned (replace-regexp-in-string
                   "\\\\\\(?:text\\|mathrm\\|mathbf\\|mathit\\|operatorname\\){\\([^{}]*\\)}"
                   "\\1" cleaned t))
    (setq cleaned (etaf-doc-markdown-math-text cleaned))
    (replace-regexp-in-string
     "\\\\\\([A-Za-z]+\\)"
     (lambda (match)
       (save-match-data
         (let ((name (match-string 1 match)))
           (or (cdr (assoc name etaf-org-entities)) match))))
     cleaned t t)))

(defun etaf-org--inline-at-entity (ctx string start)
  "Parse an entity, inline LaTeX fragment, or hard break at START."
  (let ((end (length string)))
    (when (< (1+ start) end)
      (cond
       ((and (eq (aref string (1+ start)) ?\\)
             (or (= (+ start 2) end)
                 (memq (aref string (+ start 2)) '(?\s ?\t ?\n))))
        (cons (list :type 'break :hard t) (+ start 2)))
       ((eq (aref string (1+ start)) ?\()
        (let ((close (string-match "\\\\)" string (+ start 2))))
          (when close
            (let ((raw (substring string (+ start 2) close)))
              (cons (list :type 'latex-fragment :display nil
                          :raw raw
                          :text (etaf-org--tex-to-unicode raw))
                    (+ close 2))))))
       ((eq (aref string (1+ start)) ?\[)
        (let ((close (string-match "\\\\]" string (+ start 2))))
          (when close
            (let ((raw (substring string (+ start 2) close)))
              (cons (list :type 'latex-fragment :display t
                          :raw raw
                          :text (etaf-org--tex-to-unicode raw))
                    (+ close 2))))))
       (t
        (let ((next-pos (1+ start))
              (entities-on (plist-get (or (etaf-org-ctx-options ctx)
                                          (etaf-org--default-options))
                                      :entities)))
          (cond
           ((and entities-on
                 (etaf-org--match-at "\\([A-Za-z][A-Za-z0-9]*\\)\\(?:{}\\)?" string next-pos))
            (let* ((name (match-string 1 string))
                   (mend (match-end 0))
                   (utf8 (cdr (assoc name etaf-org-entities))))
              (when utf8
                (cons (list :type 'entity :name name :text utf8)
                      mend))))
           ((etaf-org--match-at "\\([][{}()*+/_=~^$<>&#%!-]\\)" string next-pos)
            (cons (etaf-org--text-node (match-string 1 string))
                  (match-end 0)))
           (t nil))))))))

(defun etaf-org--link-kind (target)
  "Return the semantic kind of Org link TARGET."
  (cond
   ((string-prefix-p "http://" target) 'url)
   ((string-prefix-p "https://" target) 'url)
   ((string-prefix-p "mailto:" target) 'mail)
   ((string-prefix-p "file:" target) 'file)
   ((string-prefix-p "id:" target) 'id)
   ((string-prefix-p "attachment:" target) 'attachment)
   ((string-prefix-p "elisp:" target) 'elisp)
   ((string-prefix-p "shell:" target) 'shell)
   ((string-prefix-p "info:" target) 'info)
   ((string-prefix-p "help:" target) 'help)
   ((string-prefix-p "doi:" target) 'doi)
   ((string-prefix-p "roam:" target) 'roam)
   ((string-prefix-p "denote:" target) 'denote)
   ((string-prefix-p "*" target) 'headline)
   ((string-prefix-p "#" target) 'custom-id)
   ((string-match "\\`\\([a-z][a-z0-9-]*\\):" target)
    (let ((scheme (match-string 1 target)))
      (if (member scheme etaf-org--custom-inline-schemes)
          'custom-widget
        'other)))
   (t 'fuzzy)))

(defun etaf-org--link-target (target ctx)
  "Expand link abbreviation TARGET through CTX, or return it unchanged."
  (if (string-match "\\`\\([A-Za-z][A-Za-z0-9+.-]*\\)::?\\(.*\\)\\'" target)
      (let* ((scheme (match-string 1 target))
             (rest (match-string 2 target))
             (abbrev (cdr (assoc scheme (etaf-org-ctx-link-abbrevs ctx)))))
        (if abbrev
            (if (string-match-p "%s" abbrev)
                (replace-regexp-in-string "%s" rest abbrev t t)
              (concat abbrev rest))
          target))
    target))

(defun etaf-org--unescape-org-brackets (text)
  "Unescape `\\[' and `\\]' inside Org link targets."
  (if (and (stringp text) (string-match-p "\\\\[][]" text))
      (replace-regexp-in-string "\\\\\\([][]\\)" "\\1" text t)
    text))

(defun etaf-org--inline-at-link (ctx string start)
  "Parse an Org `[[target][desc]]' link or custom micro-widget at START.
Supports balanced nested brackets such as `[[url][[[file:img.png]]]]'."
  (let ((len (length string)))
    (when (and (< (+ start 2) len)
               (eq (aref string start) ?\[)
               (eq (aref string (1+ start)) ?\[))
      ;; Scan balanced target bracket `[...]'.
      (let ((i (+ start 2))
            (t-end nil))
        (while (and (< i len) (null t-end))
          (let ((c (aref string i)))
            (cond
             ((and (eq c ?\\) (< (1+ i) len)) (setq i (+ i 2)))
             ((eq c ?\]) (setq t-end i))
             (t (cl-incf i)))))
        (when (and t-end (< (1+ t-end) len))
          (let ((raw-target (etaf-org--unescape-org-brackets
                             (substring string (+ start 2) t-end)))
                (raw-desc nil)
                (after nil))
            (cond
             ;; `[[target]]'
             ((eq (aref string (1+ t-end)) ?\])
              (setq after (+ t-end 2)))
             ;; `[[target][desc]]' with balanced nested `[...]' inside desc
             ((eq (aref string (1+ t-end)) ?\[)
              (let ((j (+ t-end 2))
                    (depth 1)
                    (d-end nil))
                (while (and (< j len) (null d-end))
                  (let ((c (aref string j)))
                    (cond
                     ((and (eq c ?\\) (< (1+ j) len)) (setq j (+ j 2)))
                     ((eq c ?\[) (cl-incf depth) (cl-incf j))
                     ((eq c ?\])
                      (cl-decf depth)
                      (if (zerop depth)
                          (setq d-end j)
                        (cl-incf j)))
                     (t (cl-incf j)))))
                (when (and d-end (< (1+ d-end) len)
                           (eq (aref string (1+ d-end)) ?\]))
                  (setq raw-desc (substring string (+ t-end 2) d-end)
                        after (+ d-end 2))))))
            (when after
              (let* ((target (etaf-org--link-target raw-target ctx))
                     (kind (etaf-org--link-kind target))
                     (scheme (when (string-match "\\`\\([a-z][a-z0-9-]*\\):\\(.*\\)\\'" target)
                               (cons (match-string 1 target) (match-string 2 target)))))
                (if (and scheme
                         (member (car scheme) etaf-org--custom-inline-schemes)
                         (etaf-org--feature-p ctx :custom-links))
                    (cons (list :type 'inline-widget
                                :scheme (intern (car scheme))
                                :payload (cdr scheme)
                                :label raw-desc
                                :target target)
                          after)
                  (cons (list :type 'link
                              :target target
                              :kind (if (eq kind 'custom-widget) 'other kind)
                              :desc (when raw-desc
                                      (etaf-org--parse-inlines ctx raw-desc)))
                        after))))))))))

(defun etaf-org--inline-at-angle-link (ctx string start)
  "Parse an Org angle link `<https://...>', `<mailto:...>' or `<file:...>'."
  (when (and (eq (aref string start) ?<)
             (etaf-org--match-at "<\\(\\(?:https?\\|mailto\\|file\\):[^ \t\n>]+\\)>" string start))
    (let* ((raw (match-string 1 string))
           (after (match-end 0))
           (target (etaf-org--link-target raw ctx))
           (kind (etaf-org--link-kind target)))
      (cons (list :type 'link
                  :target target
                  :kind kind
                  :desc (list (etaf-org--text-node
                               (if (string-prefix-p "mailto:" target)
                                   (substring target 7)
                                 target))))
            after))))

(defun etaf-org--footnote-register (ctx label inlines &optional blocks)
  "Register footnote LABEL with INLINES or BLOCKS in CTX and return number."
  (let* ((registry (etaf-org-ctx-footnotes ctx))
         (entries (etaf-org-footnotes-entries registry))
         (existing (gethash label entries)))
    (if existing
        (progn
          (when inlines (plist-put existing :inlines inlines))
          (when blocks (plist-put existing :blocks blocks))
          (plist-get existing :number))
      (let ((number (cl-incf (etaf-org-footnotes-counter registry))))
        (puthash label (list :label label :number number
                             :inlines inlines :blocks blocks)
                 entries)
        (push label (etaf-org-footnotes-order registry))
        number))))

(defun etaf-org--inline-at-footnote (ctx string start)
  "Parse a footnote reference `[fn:label]' or `[fn::inline def]' at START.
Tracks balanced nested brackets so inline links inside `[fn::...]' work."
  (let ((len (length string)))
    (when (and (<= (+ start 4) len)
               (string-prefix-p "[fn:" (substring string start (+ start 4))))
      (let ((i (+ start 4))
            (depth 1)
            (close nil))
        (while (and (< i len) (null close))
          (let ((c (aref string i)))
            (cond
             ((and (eq c ?\\) (< (1+ i) len)) (setq i (+ i 2)))
             ((eq c ?\[) (cl-incf depth) (cl-incf i))
             ((eq c ?\])
              (cl-decf depth)
              (if (zerop depth)
                  (setq close i)
                (cl-incf i)))
             (t (cl-incf i)))))
        (when close
          (let* ((body (substring string (+ start 4) close))
                 (colon (string-match ":" body))
                 (label (if colon (substring body 0 colon) body))
                 (definition (and colon (substring body (1+ colon))))
                 (label (if (string-empty-p label)
                            (format "anon-%d"
                                    (1+ (etaf-org-footnotes-counter
                                         (etaf-org-ctx-footnotes ctx))))
                          label))
                 (number (etaf-org--footnote-register
                          ctx label
                          (and definition
                               (etaf-org--parse-inlines ctx definition)))))
            (cons (list :type 'footnote-ref :label label :number number)
                  (1+ close))))))))

(defun etaf-org--parse-citation-body (ctx body)
  "Parse citation BODY inside `[...]' in CTX and return citation plist or nil."
  (let ((style nil)
        (rest-body body)
        (global-pre nil)
        (global-suf nil)
        (keys nil)
        (items nil))
    (when (string-match "\\`cite\\(?:/\\([^:]+\\)\\)?:" body)
      (setq style (match-string 1 body)
            rest-body (substring body (match-end 0))))
    (let ((segs (split-string rest-body ";" t)))
      (when (and segs (not (string-match-p "@" (car segs))))
        (let ((p (string-trim (pop segs))))
          (unless (string-empty-p p) (setq global-pre p))))
      (when (and segs (not (string-match-p "@" (car (last segs)))))
        (let ((sf (string-trim (car (last segs)))))
          (setq segs (butlast segs))
          (unless (string-empty-p sf) (setq global-suf sf))))
      (dolist (seg segs)
        (let ((s (string-trim seg)))
          (when (string-match "@\\([A-Za-z0-9_:.#$-]+\\)" s)
            (let* ((k (match-string 1 s))
                   (mbeg (match-beginning 0))
                   (mend (match-end 0))
                   (pre (string-trim (substring s 0 mbeg)))
                   (suf (string-trim (substring s mend))))
              (push k keys)
              (push (list :key k
                          :prefix (unless (string-empty-p pre) pre)
                          :suffix (unless (string-empty-p suf) suf))
                    items)
              (cl-pushnew k (car (etaf-org-ctx-citations ctx)) :test #'equal))))))
    (when keys
      (list :type 'citation :style style :prefix global-pre :suffix global-suf
            :keys (nreverse keys) :items (nreverse items)
            :raw (concat "[" body "]")))))

(defun etaf-org--inline-at-citation (ctx string start)
  "Parse Org-cite `[cite/style:prefix @key suffix; @key2]' or `[@key]'."
  (when (eq (aref string start) ?\[)
    (when-let* ((close (string-match "\\]" string (1+ start)))
                (body (substring string (1+ start) close))
                ((and (string-match-p "@" body)
                      (or (string-prefix-p "@" body)
                          (string-prefix-p "cite" body))))
                (node (etaf-org--parse-citation-body ctx body)))
      (cons node (1+ close)))))

(defun etaf-org--parse-single-timestamp (string start)
  "Parse one `<...>', `[...]' or diary `<%%(...)>' Org timestamp at START."
  (let* ((active (eq (aref string start) ?<))
         (close (and (< (1+ start) (length string))
                     (string-match (if active ">" "\\]") string (1+ start)))))
    (when close
      (let ((body (substring string (1+ start) close)))
        (cond
         ;; Diary sexp timestamp `<%%(diary-float ...)>'
         ((and active (string-prefix-p "%%(" body))
          (cons (list :type 'timestamp
                      :active t
                      :diary t
                      :raw (concat "<" body ">")
                      :expr (substring body 2))
                (1+ close)))
         ((string-match
           "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\(?:[ \t]+\\([^ \t0-9+.:-]+\\)\\)?\\(?:[ \t]+\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\(?:-\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\)?\\)?\\(?:[ \t]+\\(\\(?:\\.\\+\\|\\+\\+\\|\\+\\)[0-9]+[hdwmy]\\(?:/[0-9]+[hdwmy]\\)?\\)\\)?\\(?:[ \t]+\\(--?[0-9]+[hdwmy]\\)\\)?[ \t]*\\'"
           body)
          (let* ((y (string-to-number (match-string 1 body)))
                 (m (string-to-number (match-string 2 body)))
                 (d (string-to-number (match-string 3 body)))
                 (day (match-string 4 body))
                 (hh (and (match-string 5 body)
                          (string-to-number (match-string 5 body))))
                 (mm (and (match-string 6 body)
                          (string-to-number (match-string 6 body))))
                 (end-hh (and (match-string 7 body)
                              (string-to-number (match-string 7 body))))
                 (end-mm (and (match-string 8 body)
                              (string-to-number (match-string 8 body))))
                 (repeater (match-string 9 body))
                 (warning (match-string 10 body)))
            (cons (list :type 'timestamp
                        :active active
                        :raw (concat (if active "<" "[") body (if active ">" "]"))
                        :start (list :y y :m m :d d :day day
                                     :hh hh :mm mm
                                     :end-hh end-hh :end-mm end-mm)
                        :repeater repeater
                        :warning warning)
                  (1+ close)))))))))

(defun etaf-org--parse-timestamp (string start)
  "Parse an Org timestamp or timestamp range `<d1>--<d2>' at START."
  (when-let* ((first (etaf-org--parse-single-timestamp string start)))
    (let* ((node (car first))
           (next (cdr first)))
      (if (and (< (+ next 2) (length string))
               (string-prefix-p "--" (substring string next (+ next 2)))
               (memq (aref string (+ next 2)) '(?< ?\[)))
          (if-let* ((second (etaf-org--parse-single-timestamp string (+ next 2))))
              (let ((merged (copy-sequence node)))
                (setq merged (plist-put merged :end (car second)))
                (setq merged (plist-put merged :range-end (car second)))
                (setq merged (plist-put merged :raw
                                        (concat (plist-get node :raw)
                                                "--"
                                                (plist-get (car second) :raw))))
                (cons merged (cdr second)))
            first)
        first))))

(defun etaf-org--inline-at-timestamp (_ctx string start)
  "Parse an inline timestamp (including diary `<%%(...)>') at START in STRING."
  (and (memq (aref string start) '(?< ?\[))
       (< (1+ start) (length string))
       (or (and (>= (aref string (1+ start)) ?0)
                (<= (aref string (1+ start)) ?9))
           (and (eq (aref string start) ?<)
                (eq (aref string (1+ start)) ?%)))
       (etaf-org--parse-timestamp string start)))

(defun etaf-org--inline-at-target (ctx string start)
  "Parse a `<<target>>' or `<<<radio>>>' target at START in STRING."
  (cond
   ((and (<= (+ start 3) (length string))
         (string-prefix-p "<<<" (substring string start (+ start 3)))
         (string-match ">>>" string (+ start 3)))
    (let* ((close (match-beginning 0))
           (name (substring string (+ start 3) close)))
      (puthash name (etaf-org-ctx-current-section ctx)
               (etaf-org-ctx-targets ctx))
      (unless (string-blank-p name)
        (cl-pushnew name (etaf-org-ctx-radio-targets ctx) :test #'equal))
      (cons (list :type 'target :name name :radio t) (+ close 3))))
   ((and (<= (+ start 2) (length string))
         (string-prefix-p "<<" (substring string start (+ start 2)))
         (string-match ">>" string (+ start 2)))
    (let* ((close (match-beginning 0))
           (name (substring string (+ start 2) close)))
      (puthash name (etaf-org-ctx-current-section ctx)
               (etaf-org-ctx-targets ctx))
      (cons (list :type 'target :name name) (+ close 2))))
   (t nil)))

(defun etaf-org--expand-macro (_ctx template args)
  "Expand macro TEMPLATE with ARGS using Org's `$1' convention."
  (let ((expanded template) (index 1))
    (dolist (arg args)
      (setq expanded (replace-regexp-in-string (format "\\$%d" index) arg
                                               expanded t t))
      (cl-incf index))
    (setq expanded (replace-regexp-in-string "\\$0" template expanded t t))
    expanded))

(defun etaf-org--inline-at-macro (ctx string start)
  "Parse a `{{{macro}}}' call at START in STRING."
  (when (and (<= (+ start 3) (length string))
             (string-prefix-p "{{{" (substring string start (+ start 3)))
             (string-match "}}}" string (+ start 3)))
    (let* ((close (match-beginning 0))
           (body (substring string (+ start 3) close))
           (name (if (string-match "\\`\\([^()]+\\)" body)
                     (match-string 1 body)
                   body))
           (args (if (string-match "(\\(.*\\))\\'" body)
                     (split-string (match-string 1 body) "," t)
                   nil))
           (template (cdr (assoc name (etaf-org-ctx-macros ctx)))))
      (cond
       (template
        (cons (etaf-org--text-node (etaf-org--expand-macro ctx template args))
              (+ close 3)))
       ((member name '("title" "author" "date" "email" "input-file"))
        (cons (etaf-org--text-node
               (or (pcase name
                     ("title" (etaf-org-ctx-title ctx))
                     ("author" (etaf-org-ctx-author ctx))
                     ("date" (etaf-org-ctx-date ctx))
                     ("email" (etaf-org-ctx-email ctx))
                     ("input-file" (etaf-org-ctx-source-file ctx)))
                   ""))
              (+ close 3)))
       (t
        (etaf-org--degrade ctx 'macro)
        (cons (etaf-org--text-node (concat "{{{" body "}}}"))
              (+ close 3)))))))

(defun etaf-org--find-balanced-close (string start open-ch close-ch)
  "Find matching CLOSE-CH for OPEN-CH starting at START (depth 1), or nil."
  (let ((i start)
        (len (length string))
        (depth 1)
        (found nil))
    (while (and (< i len) (null found))
      (let ((c (aref string i)))
        (cond
         ((and (eq c ?\\) (< (1+ i) len)) (setq i (+ i 2)))
         ((eq c open-ch) (cl-incf depth) (cl-incf i))
         ((eq c close-ch)
          (cl-decf depth)
          (if (zerop depth)
              (setq found i)
            (cl-incf i)))
         (t (cl-incf i)))))
    found))

(defun etaf-org--inline-at-inline-src (_ctx string start)
  "Parse inline `src_lang[hdr]{...}' or `call_name[hdr](...)[end]' at START."
  (cond
   ((etaf-org--match-at "src_\\([A-Za-z0-9_+-]+\\)\\(?:\\[[^]]*\\]\\)?{" string start)
    (let* ((language (downcase (match-string 1 string)))
           (body-start (match-end 0))
           (close (etaf-org--find-balanced-close string body-start ?{ ?})))
      (when close
        (cons (list :type 'inline-src
                    :lang language
                    :text (substring string body-start close))
              (1+ close)))))
   ((etaf-org--match-at "call_\\([A-Za-z0-9_+-]+\\)\\(?:\\[[^]]*\\]\\)?\\([({]\\)" string start)
    (let* ((open-ch (aref (match-string 2 string) 0))
           (close-ch (if (eq open-ch ?\() ?\) ?}))
           (body-start (match-end 0))
           (close (etaf-org--find-balanced-close string body-start open-ch close-ch)))
      (when close
        (let ((after (1+ close)))
          (when (and (eq open-ch ?\()
                     (etaf-org--match-at "\\[[^]]*\\]" string after))
            (setq after (match-end 0)))
          (cons (list :type 'inline-src
                      :lang nil
                      :call t
                      :text (substring string start after))
                after)))))))

(defun etaf-org--inline-at-snippet (_ctx string start)
  "Parse an export snippet `@@backend:payload@@' at START."
  (when (and (<= (+ start 2) (length string))
             (string-prefix-p "@@" (substring string start (+ start 2)))
             (string-match "@@" string (+ start 2)))
    (let* ((close (match-beginning 0))
           (body (substring string (+ start 2) close))
           (colon (string-match ":" body)))
      (cons (list :type 'export-snippet
                  :backend (and colon (substring body 0 colon))
                  :text (if colon (substring body (1+ colon)) body))
            (+ close 2)))))

(defun etaf-org--inline-at-url (_ctx string start)
  "Parse a bare URL at START in STRING, preserving balanced Wikipedia parens."
  (when (etaf-org--match-at "\\(?:https?\\|mailto\\):[^ \t\n<>]+" string start)
    (let* ((raw (match-string 0 string))
           (end (length raw)))
      ;; Strip trailing punctuation while preserving balanced `(...)'.
      (while (and (> end 0)
                  (let ((ch (aref raw (1- end))))
                    (or (memq ch '(?. ?, ?\; ?: ?! ?? ?\" ?\'))
                        (and (eq ch ?\))
                             (> (cl-count ?\) raw :end end)
                                (cl-count ?\( raw :end end))))))
        (cl-decf end))
      (let ((url (substring raw 0 end)))
        (cons (list :type 'link :target url
                    :kind (if (string-prefix-p "mailto:" url) 'mail 'url)
                    :desc (list (etaf-org--text-node
                                 (if (string-prefix-p "mailto:" url)
                                     (substring url 7)
                                   url))))
              (+ start end))))))

(defun etaf-org--inline-at-cookie (_ctx string start)
  "Parse a statistics cookie `[2/5]' or `[50%]' at START."
  (when (eq (aref string start) ?\[)
    (let ((close (string-match "\\]" string (1+ start))))
      (when close
        (let ((body (substring string (1+ start) close)))
          (when (string-match "\\`\\(?:[0-9]*/[0-9]*\\|[0-9]+%\\)\\'" body)
            (cons (list :type 'statistics-cookie :text (concat "[" body "]"))
                  (1+ close))))))))

(defun etaf-org--math-close-valid-p (string start close len)
  "Return non-nil when `$' at CLOSE validly terminates inline math from START."
  (let ((inner (substring string (1+ start) close)))
    (and (> close (1+ start))
         (not (memq (aref string (1- close)) '(?\s ?\t ?\n ?, ?\.)))
         (or (= (1+ close) len)
             (let ((nxt (aref string (1+ close))))
               (and (not (eq nxt ?$)) (not (etaf-org--ascii-alnum-p nxt)))))
         (not (string-match-p "\\`[0-9]+\\(?:[.,][0-9]+\\)*\\(?:[ \t]\\|\\cc\\)" inner)))))

(defun etaf-org--inline-at-math (_ctx string start)
  "Parse an inline `$...$' LaTeX fragment obeying strict Org boundaries.
Allows CJK neighbors (`公式$x^2$说明') and CJK inside `\\text{...}', while
rejecting currency forms like `$100 and $200' or `$100 到 $200'."
  (let ((len (length string)))
    (when (and (eq (aref string start) ?$)
               (< (+ start 2) len)
               (not (eq (aref string (1+ start)) ?$))
               (or (= start 0)
                   (let ((prev (aref string (1- start))))
                     (and (not (eq prev ?$)) (not (etaf-org--ascii-alnum-p prev)))))
               (not (memq (aref string (1+ start)) '(?\s ?\t ?\n ?, ?\; ?\. ?\?))))
      (let ((search (1+ start)) (found nil) (stop nil))
        (while (and (not found) (not stop) (string-match "\\$" string search))
          (let ((close (match-beginning 0)))
            (cond
             ((and (> close start) (eq (aref string (1- close)) ?\\))
              (setq search (1+ close)))
             ((string-match-p "\n" (substring string (1+ start) close))
              (setq stop t))
             (t
              (when (etaf-org--math-close-valid-p string start close len)
                (setq found close))
              (setq stop t)))))
        (when found
          (let ((raw (substring string (1+ start) found)))
            (cons (list :type 'latex-fragment :display nil
                        :raw raw :text (etaf-org--tex-to-unicode raw))
                  (1+ found))))))))

(defun etaf-org--parse-inline-at (ctx string start)
  "Parse the inline Org construct at START in STRING."
  (or (etaf-org--inline-at-link ctx string start)
      (etaf-org--inline-at-angle-link ctx string start)
      (etaf-org--inline-at-footnote ctx string start)
      (etaf-org--inline-at-citation ctx string start)
      (etaf-org--inline-at-timestamp ctx string start)
      (etaf-org--inline-at-target ctx string start)
      (etaf-org--inline-at-cookie ctx string start)
      (etaf-org--inline-at-macro ctx string start)
      (etaf-org--inline-at-snippet ctx string start)
      (etaf-org--inline-at-inline-src ctx string start)
      (etaf-org--inline-at-mark ctx string start)
      (etaf-org--inline-at-spoiler ctx string start)
      (and (eq (aref string start) ?\\)
           (etaf-org--inline-at-entity ctx string start))
      (and (eq (aref string start) ?$)
           (etaf-org--inline-at-math ctx string start))
      (and (memq (aref string start) '(?* ?/ ?_ ?+ ?= ?~))
           (etaf-org--inline-at-emphasis ctx string start))
      (and (memq (aref string start) '(?_ ?^))
           (etaf-org--inline-at-subsup ctx string start))
      (etaf-org--inline-at-url ctx string start)))

(defun etaf-org--parse-inlines (ctx string)
  "Parse STRING into inline nodes for CTX."
  (let ((position 0)
        (length (length string))
        (nodes nil))
    (while (< position length)
      (if (string-match etaf-org--inline-candidate string position)
          (let ((start (match-beginning 0)))
            (when (> start position)
              (push (etaf-org--text-node (substring string position start))
                    nodes))
            (let ((result (etaf-org--parse-inline-at ctx string start)))
              (if result
                  (progn
                    (push (car result) nodes)
                    (setq position (cdr result)))
                (push (etaf-org--text-node (substring string start (1+ start)))
                      nodes)
                (setq position (1+ start)))))
        (push (etaf-org--text-node (substring string position)) nodes)
        (setq position length)))
    (nreverse nodes)))

(defun etaf-org-inline-plain-text (inlines)
  "Return INLINES as plain text, stripping markers and handlers."
  (let ((parts nil))
    (dolist (node inlines)
      (let ((type (plist-get node :type)))
        (push
         (pcase type
           ((or 'text 'code 'inline-src 'entity 'subsup 'statistics-cookie)
            (or (plist-get node :text) ""))
           ((or 'emphasis 'mark)
            (etaf-org-inline-plain-text (plist-get node :children)))
           ('spoiler (or (plist-get node :text) ""))
           ('inline-widget
            (or (plist-get node :label) (plist-get node :payload) ""))
           ('link (if (plist-get node :desc)
                      (etaf-org-inline-plain-text (plist-get node :desc))
                    (or (plist-get node :target) "")))
           ('timestamp (or (plist-get node :raw) ""))
           ('footnote-ref (format "[fn:%s]" (plist-get node :label)))
           ('citation (or (plist-get node :raw) ""))
           ('latex-fragment (or (plist-get node :text) ""))
           ('break " ")
           (_ ""))
         parts)))
    (apply #'concat (nreverse parts))))

;;; ---------------------------------------------------------------------------
;;; Headlines and planning
;;; ---------------------------------------------------------------------------

(provide 'etaf-org-parse-inlines)
;;; etaf-org-parse-inlines.el ends here
