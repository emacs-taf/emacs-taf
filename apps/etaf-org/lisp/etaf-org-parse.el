;;; etaf-org-parse.el --- Pure Org parser entry point and document assembly for etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal parser module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-org-entities)
(require 'etaf-org-node)
(require 'etaf-org-parse-core)
(require 'etaf-org-parse-inlines)
(require 'etaf-org-parse-blocks)
(require 'etaf-org-parse-directives)

(defun etaf-org--parse-blocks (ctx)
  "Parse all blocks of CTX into a list of block plists."
  (let ((index 0)
        (end (etaf-org-ctx-end ctx))
        (saw-blank nil)
        (blocks nil))
    (while (< index end)
      (let ((line (aref (etaf-org-ctx-lines ctx) index)))
        (if (etaf-org--blank-line-p line)
            (progn (setq saw-blank t) (cl-incf index))
          (let* ((result (etaf-org--read-block ctx index))
                 (block (car result))
                 (next (max (cdr result) (1+ index))))
            (when block
              (let ((ls (+ (etaf-org-ctx-line-offset ctx) index))
                    (le (+ (etaf-org-ctx-line-offset ctx) (1- next))))
                (setq block (plist-put (plist-put block :line-start ls)
                                       :line-end le))
                (when saw-blank
                  (setq block (plist-put block :blank-before t))))
              (push block blocks))
            (setq saw-blank nil
                  index next)))))
    (nreverse blocks)))

(defun etaf-org--read-block (ctx index)
  "Read one block starting at INDEX in CTX; return `(BLOCK . NEXT-INDEX)'."
  (let ((line (aref (etaf-org-ctx-lines ctx) index)))
    (cond
     ((string-match-p "\\`[ \t]*#\\+" line)
      (etaf-org--read-directive ctx index))
     ((string-match-p "\\`[ \t]*#\\(?:[ \t]\\|\\'\\)" line)
      (etaf-org--read-comment ctx index))
     ((string-match-p "\\`[ \t]*:[A-Za-z0-9_-]+:[ \t]*\\'" line)
      (etaf-org--read-drawer ctx index))
     ((string-match-p "\\`[ \t]*|" line)
      (etaf-org--read-table ctx index))
     ((string-match-p "\\`[ \t]*:\\(?:[ \t]\\|\\'\\)" line)
      (etaf-org--read-fixed-width ctx index))
     ((etaf-org--list-item-p line)
      (etaf-org--read-list ctx index))
     ((string-match-p "\\`[ \t]*-\\{5,\\}[ \t]*\\'" line)
      (cons (list :type 'horizontal-rule) (1+ index)))
     ((string-match-p "\\`[ \t]*\\\\begin{" line)
      (etaf-org--read-latex-environment ctx index))
     ((string-match-p "\\`[ \t]*\\(?:\\\\\\[\\|\\$\\$\\)" line)
      (etaf-org--read-display-math ctx index))
     (t
      (etaf-org--read-paragraph ctx index)))))

(defun etaf-org--merge-plists (base override)
  "Return a new plist with OVERRIDE entries applied on top of BASE."
  (let ((out (copy-sequence base))
        (rest override))
    (while rest
      (let ((k (pop rest)) (v (pop rest)))
        (setq out (plist-put out k v))))
    out))

(defun etaf-org--apply-nested-attachments (ctx block)
  "Recursively apply attachments inside nested blocks and `etaf-org-node' children."
  (when-let* ((children (plist-get block :blocks)))
    (setq block (plist-put block :blocks
                           (etaf-org--apply-attachments ctx children))))
  (when-let* ((nodes (plist-get block :children)))
    (setq block (plist-put block :children
                           (mapcar
                            (lambda (ch)
                              (cond
                               ((etaf-org-node-p ch)
                                (let ((copy (etaf-org-node-copy ch)))
                                  (when-let* ((kids (etaf-org-node-children copy)))
                                    (setf (etaf-org-node-children copy)
                                          (etaf-org--apply-attachments ctx kids)))
                                  copy))
                               ((and (listp ch) (keywordp (car ch)))
                                (etaf-org--apply-nested-attachments ctx ch))
                               (t ch)))
                            nodes))))
  (when-let* ((items (plist-get block :items)))
    (setq block (plist-put block :items
                           (mapcar
                            (lambda (item)
                              (plist-put item :blocks
                                         (etaf-org--apply-attachments
                                          ctx (plist-get item :blocks))))
                            items))))
  block)

(defun etaf-org--apply-attachments (ctx blocks)
  "Attach CAPTION, NAME, ATTR_* to next block and pair RESULTS to SRC/CALL.
A blank line clears pending affiliated keywords per Org grammar."
  (let ((pending nil)
        (result nil))
    (dolist (block blocks)
      ;; A blank line before a non-keyword block breaks affiliation.
      (when (and pending (plist-get block :blank-before)
                 (not (eq (plist-get block :type) 'keyword)))
        (setq pending nil))
      (if (eq (plist-get block :type) 'keyword)
          (let ((key (plist-get block :key))
                (value (plist-get block :value)))
            (when (and pending (plist-get block :blank-before))
              (setq pending nil))
            (cond
             ((equal key "ATTR_ETAF")
              (push (cons :etaf-attrs (etaf-org--parse-attributes value)) pending)
              (push (plist-put block :attached t) result))
             ((string-prefix-p "ATTR_" key)
              (push (cons :attrs (etaf-org--parse-attributes value)) pending)
              (push (plist-put block :attached t) result))
             ((equal key "CAPTION")
              (push (cons :caption value) pending)
              (push (plist-put block :attached t) result))
             ((equal key "NAME")
              (push (cons :block-name value) pending)
              (push (plist-put block :attached t) result))
             (t (push block result))))
        (let ((block (copy-sequence block))
              (etaf-attrs nil)
              (other-attrs nil)
              (captions nil))
          (dolist (entry (nreverse pending))
            (pcase (car entry)
              (:etaf-attrs (setq etaf-attrs (etaf-org--merge-plists etaf-attrs (cdr entry))))
              (:attrs (setq other-attrs (etaf-org--merge-plists other-attrs (cdr entry))))
              (:caption (push (cdr entry) captions))
              (:block-name (setq block (plist-put block :block-name (cdr entry))))
              (k (setq block (plist-put block k (cdr entry))))))
          (when captions
            (let ((full-cap (string-join (nreverse captions) " ")))
              (setq block (plist-put block :caption full-cap))
              (setq block (plist-put block :caption-inlines
                                     (etaf-org--parse-inlines ctx full-cap)))))
          ;; Merge affiliated attributes: inline-attrs > attr_etaf > other attr_*
          (let* ((merged (etaf-org--merge-plists
                          (etaf-org--merge-plists other-attrs etaf-attrs)
                          (plist-get block :inline-attrs))))
            (when merged
              (setq block (plist-put block :attrs merged)))
            (when etaf-attrs
              (setq block (plist-put block :etaf-attrs etaf-attrs))))
          (when-let* ((bname (or (plist-get block :block-name)
                                 (and (not (eq (plist-get block :type) 'special-block))
                                      (plist-get block :name)))))
            (puthash bname (etaf-org-ctx-current-section ctx)
                     (etaf-org-ctx-targets ctx)))
          (setq pending nil)
          (setq block (etaf-org--apply-nested-attachments ctx block))
          ;; Pair #+RESULTS: directly onto preceding src-block or babel-call.
          (if (and (eq (plist-get block :type) 'results)
                   result
                   (memq (plist-get (car result) :type) '(src-block babel-call))
                   (or (string-empty-p (or (plist-get block :name) ""))
                       (equal (plist-get block :name)
                              (or (plist-get (car result) :block-name)
                                  (plist-get (car result) :name)))))
              (setcar result (plist-put (copy-sequence (car result)) :results block))
            (push block result)))))
    (nreverse result)))

(defun etaf-org--apply-section-attachments (ctx sections)
  "Apply attachment keywords across every body in SECTIONS."
  (dolist (section sections)
    (setf (etaf-org-ctx-current-section ctx) section)
    (setf (etaf-org-section-body section)
          (etaf-org--apply-attachments ctx (etaf-org-section-body section)))
    (etaf-org--apply-section-attachments ctx (etaf-org-section-children section))))

(defun etaf-org--org-todo-keywords ()
  "Return keyword alist from Org's `org-todo-keywords' when Org is loaded.
In Org, a sequence without `|' treats its last string entry as a done state."
  (when (and (boundp 'org-todo-keywords) (consp org-todo-keywords))
    (let ((result nil))
      (dolist (sequence org-todo-keywords)
        (when (listp sequence)
          (let* ((strings (cl-remove-if-not #'stringp sequence))
                 (has-bar (member "|" strings))
                 (last-word (car (last strings)))
                 (done nil))
            (dolist (word strings)
              (if (equal word "|")
                  (setq done t)
                (let* ((name (if (string-match "\\`\\([^()]+\\)(" word)
                                 (match-string 1 word)
                               word))
                       (is-done (or done (and (not has-bar) (equal word last-word)))))
                  (unless (assoc name result)
                    (push (cons name (if is-done 'done 'active)) result))))))))
      (nreverse result))))

(defun etaf-org--lift-section-metadata (sections)
  "Lift leading `:PROPERTIES:' and `:LOGBOOK:' drawers into SECTIONS."
  (cl-labels ((walk (section)
                (let ((body (etaf-org-section-body section)))
                  (when (and body (eq (plist-get (car body) :type) 'property-drawer))
                    (setf (etaf-org-section-properties section)
                          (plist-get (car body) :properties))
                    (setf (etaf-org-section-body section) (cdr body))
                    (setq body (cdr body)))
                  (when (and body (eq (plist-get (car body) :type) 'drawer)
                             (equal (plist-get (car body) :name) "LOGBOOK"))
                    (setf (etaf-org-section-logbook section)
                          (plist-get (car body) :clock))
                    (setf (etaf-org-section-logbook-notes section)
                          (plist-get (car body) :notes))
                    (setf (etaf-org-section-logbook-text section)
                          (plist-get (car body) :text))
                    (setf (etaf-org-section-body section) (cdr body))))
                (when (or (member "ARCHIVE" (etaf-org-section-tags section))
                          (equal (cdr (assoc "ARCHIVE" (etaf-org-section-properties
                                                        section)))
                                 "true"))
                  (setf (etaf-org-section-archived section) t))
                (dolist (child (etaf-org-section-children section))
                  (walk child))))
    (dolist (section sections) (walk section))))

(defun etaf-org--count-blocks (sections preamble)
  "Count PREAMBLE blocks and every block below SECTIONS."
  (let ((count 0))
    (cl-labels ((walk (blocks)
                  (dolist (block blocks)
                    (cond
                     ((etaf-org-node-p block)
                      (when-let* ((kids (etaf-org-node-children block)))
                        (walk kids)))
                     ((and (listp block) (keywordp (car block)))
                      (cl-incf count)
                      (when-let* ((children (plist-get block :blocks)))
                        (walk children))
                      (when-let* ((children (plist-get block :children)))
                        (walk children))
                      (dolist (item (plist-get block :items))
                        (walk (plist-get item :blocks)))))))
                (walk-section (section)
                  (walk (etaf-org-section-body section))
                  (dolist (child (etaf-org-section-children section))
                    (walk-section child))))
      (walk preamble)
      (dolist (section sections) (walk-section section)))
    count))

(defun etaf-org--link-radio-inlines (inlines radio-re)
  "Replace plain occurrences matching RADIO-RE inside INLINES with target links."
  (let ((out nil)
        (case-fold-search t))
    (dolist (node inlines)
      (cond
       ((eq (plist-get node :type) 'text)
        (let* ((txt (or (plist-get node :text) ""))
               (pos 0)
               (len (length txt)))
          (while (and (< pos len) (string-match radio-re txt pos))
            (let ((mb (match-beginning 0))
                  (me (match-end 0))
                  (hit (match-string 0 txt)))
              (when (> mb pos)
                (push (etaf-org--text-node (substring txt pos mb)) out))
              (push (list :type 'link :kind 'other :target hit :radio-link t
                          :desc (list (etaf-org--text-node hit)))
                    out)
              (setq pos me)))
          (when (< pos len)
            (push (etaf-org--text-node (substring txt pos)) out))))
       ((memq (plist-get node :type) '(emphasis mark))
        (push (plist-put (copy-sequence node) :children
                         (etaf-org--link-radio-inlines (plist-get node :children) radio-re))
              out))
       (t (push node out))))
    (nreverse out)))

(defun etaf-org--apply-radio-table-rows (rows radio-re)
  "Auto-link radio targets matching RADIO-RE across table ROWS."
  (mapcar (lambda (row)
            (plist-put
             (copy-sequence row) :cells
             (mapcar (lambda (cell)
                       (plist-put (copy-sequence cell) :inlines
                                  (etaf-org--link-radio-inlines
                                   (plist-get cell :inlines) radio-re)))
                     (plist-get row :cells))))
          rows))

(defun etaf-org--apply-radio-targets (blocks radio-re)
  "Auto-link `<<<radio>>>' target phrases inside BLOCKS."
  (mapcar
   (lambda (b)
     (cond
      ((etaf-org-node-p b)
       (let ((c (etaf-org-node-copy b)))
         (setf (etaf-org-node-children c)
               (etaf-org--apply-radio-targets (etaf-org-node-children c) radio-re))
         c))
      ((and (listp b) (keywordp (car b)))
       (let ((c (copy-sequence b)))
         (when-let* ((inls (plist-get c :inlines)))
           (setq c (plist-put c :inlines (etaf-org--link-radio-inlines inls radio-re))))
         (when (eq (plist-get c :type) 'table)
           (setq c (plist-put c :rows
                              (etaf-org--apply-radio-table-rows
                               (plist-get c :rows) radio-re))))
         (when-let* ((kids (plist-get c :blocks)))
           (setq c (plist-put c :blocks (etaf-org--apply-radio-targets kids radio-re))))
         (when-let* ((kids (plist-get c :children)))
           (setq c (plist-put c :children (etaf-org--apply-radio-targets kids radio-re))))
         (when-let* ((items (plist-get c :items)))
           (setq c (plist-put
                    c :items
                    (mapcar (lambda (it)
                              (plist-put (copy-sequence it) :blocks
                                         (etaf-org--apply-radio-targets
                                          (plist-get it :blocks) radio-re)))
                            items))))
         c))
      (t b)))
   blocks))

(defun etaf-org--degraded-total (ctx)
  "Return the total degraded construct count in CTX."
  (let ((total 0))
    (maphash (lambda (_type count) (cl-incf total count))
             (etaf-org-ctx-degraded ctx))
    total))

(defun etaf-org--degraded-types (ctx)
  "Return degradation counts of CTX as a sorted list of `(TYPE . COUNT)'."
  (let (result)
    (maphash (lambda (type count) (push (cons type count) result))
             (etaf-org-ctx-degraded ctx))
    (sort result (lambda (a b) (string< (symbol-name (car a))
                                        (symbol-name (car b)))))))

(defun etaf-org--footnote-list (ctx)
  "Return CTX's footnotes as a list of plists in numbering order."
  (let* ((registry (etaf-org-ctx-footnotes ctx))
         (order (reverse (etaf-org-footnotes-order registry)))
         (entries (etaf-org-footnotes-entries registry))
         (result nil))
    (dolist (label order)
      (when-let* ((entry (gethash label entries)))
        (unless (or (plist-get entry :inlines) (plist-get entry :blocks))
          (plist-put entry :inlines (list (etaf-org--text-node
                                           (format "（脚注 %s 没有定义）" label)))))
        (push entry result)))
    (nreverse result)))

(cl-defun etaf-org--parse-body-slice (text &key file flavor todo-keywords options macros
                                           link-abbrevs line-offset live-p)
  "Parse an isolated Org body slice TEXT (no headlines) for O(Δ) live edits."
  (let* ((lines (etaf-org--split-lines text))
         (features (etaf-org--resolve-flavor flavor))
         (ctx (etaf-org--make-ctx
               :lines lines
               :end (length lines)
               :line-offset (or line-offset 1)
               :source-file file
               :flavor (or flavor etaf-org-flavor 'etaf)
               :features features
               :live-p live-p
               :todo-keywords (or todo-keywords etaf-org--default-todo-keywords)
               :options (or options (etaf-org--default-options))
               :macros macros
               :link-abbrevs link-abbrevs
               :parse-blocks-fn #'etaf-org--parse-blocks)))
    (etaf-org--apply-attachments ctx (etaf-org--parse-blocks ctx))))

(defun etaf-org--parse-scan-tree (ctx)
  "Scan lines of CTX into `(SECTIONS . PREAMBLE)' with section spans filled."
  (let ((lines (etaf-org-ctx-lines ctx))
        (end (etaf-org-ctx-end ctx))
        (index 0)
        (saw-blank nil)
        (sections nil)
        (preamble nil)
        (stack nil))
    (while (< index end)
      (let ((line (aref lines index)))
        (cond
         ((etaf-org--blank-line-p line)
          (setq saw-blank t)
          (cl-incf index))
         ((etaf-org--headline-line-p line)
          (let* ((headline-idx index)
                 (level (etaf-org--headline-level line))
                 (section (etaf-org--parse-headline ctx index)))
            (setq saw-blank nil)
            (cl-incf index)
            (while (and (< index end)
                        (etaf-org--planning-line-p (aref lines index)))
              (setf (etaf-org-section-planning section)
                    (append (etaf-org--parse-planning ctx (aref lines index))
                            (etaf-org-section-planning section)))
              (cl-incf index))
            (setf (etaf-org-ctx-current-section ctx) section)
            (while (and stack (>= (etaf-org-section-level (car stack)) level))
              (let ((popped (pop stack)))
                (setf (etaf-org-section-line-end popped)
                      (max (etaf-org-section-line-start popped) headline-idx))))
            (if stack
                (push section (etaf-org-section-children (car stack)))
              (push section sections))
            (push section stack)))
         (t
          (let* ((result (etaf-org--read-block ctx index))
                 (block (car result))
                 (next (max (cdr result) (1+ index))))
            (when block
              (setq block (plist-put (plist-put block :line-start (1+ index))
                                     :line-end next))
              (when saw-blank
                (setq block (plist-put block :blank-before t)))
              (if stack
                  (push block (etaf-org-section-body (car stack)))
                (push block preamble)))
            (setq saw-blank nil
                  index next))))))
    (while stack
      (setf (etaf-org-section-line-end (pop stack)) end))
    (cons (nreverse sections) (nreverse preamble))))

(defun etaf-org--reverse-section-tree (sections)
  "Reverse body and child lists recursively across SECTIONS."
  (dolist (node sections)
    (setf (etaf-org-section-body node) (nreverse (etaf-org-section-body node))
          (etaf-org-section-children node) (nreverse (etaf-org-section-children node)))
    (etaf-org--reverse-section-tree (etaf-org-section-children node))))

(defun etaf-org--apply-section-radio-targets (sections re)
  "Apply radio target regex RE recursively across SECTIONS."
  (dolist (s sections)
    (setf (etaf-org-section-body s)
          (etaf-org--apply-radio-targets (etaf-org-section-body s) re))
    (etaf-org--apply-section-radio-targets (etaf-org-section-children s) re)))

(defun etaf-org--assemble-document (ctx sections preamble startup lines text file)
  "Assemble final document plist from CTX, SECTIONS, PREAMBLE and source meta."
  (list :type 'document
        :title (etaf-org-ctx-title ctx)
        :subtitle (etaf-org-ctx-subtitle ctx)
        :author (etaf-org-ctx-author ctx)
        :date (etaf-org-ctx-date ctx)
        :email (etaf-org-ctx-email ctx)
        :language (etaf-org-ctx-language ctx)
        :keywords (etaf-org-ctx-keywords ctx)
        :description (etaf-org-ctx-description ctx)
        :filetags (etaf-org-ctx-filetags ctx)
        :exclude-tags (etaf-org-ctx-exclude-tags ctx)
        :file-properties (etaf-org-ctx-file-properties ctx)
        :roam-aliases (etaf-org-ctx-roam-aliases ctx)
        :options (or (etaf-org-ctx-options ctx) (etaf-org--default-options))
        :flavor (etaf-org-ctx-flavor ctx)
        :features (etaf-org-ctx-features ctx)
        :contract (etaf-org-ctx-contract ctx)
        :startup (or (and (not (eq (etaf-org-ctx-startup ctx) 'content))
                          (etaf-org-ctx-startup ctx))
                     startup
                     'content)
        :todo-keywords (etaf-org-ctx-todo-keywords ctx)
        :priorities (etaf-org-ctx-priorities ctx)
        :macros (etaf-org-ctx-macros ctx)
        :link-abbrevs (etaf-org-ctx-link-abbrevs ctx)
        :abbreviations (etaf-org-ctx-abbreviations ctx)
        :bibliographies (nreverse (etaf-org-ctx-bibliographies ctx))
        :setupfiles (nreverse (etaf-org-ctx-setupfiles ctx))
        :citations (nreverse (copy-sequence (car (etaf-org-ctx-citations ctx))))
        :sections sections
        :preamble preamble
        :targets (etaf-org-ctx-targets ctx)
        :footnotes (etaf-org--footnote-list ctx)
        :degraded (etaf-org--degraded-total ctx)
        :degraded-types (etaf-org--degraded-types ctx)
        :blocks (etaf-org--count-blocks sections preamble)
        :line-count (length lines)
        :chars (length text)
        :file file))

(cl-defun etaf-org--parse (text &key file startup flavor setup-lines live-p)
  "Parse Org TEXT into a pure document plist.
FILE names the source path; STARTUP sets fallback startup fold; FLAVOR
overrides `#+ETAF_FLAVOR:' and `etaf-org-flavor'; SETUP-LINES injects
pre-loaded `#+SETUPFILE:' lines (read outside `:render'); LIVE-P enables
provisional closing of unclosed blocks while typing."
  (let* ((lines (etaf-org--split-lines text))
         (ctx (etaf-org--make-ctx
               :lines lines :end (length lines) :source-file file
               :live-p live-p
               :parse-blocks-fn #'etaf-org--parse-blocks)))
    (etaf-org--scan-settings ctx setup-lines)
    (let* ((opts (or (etaf-org-ctx-options ctx) (etaf-org--default-options)))
           (effective-flavor
            (cond
             (flavor flavor)
             ((not (plist-get opts :etaf)) 'standard)
             (t (or (etaf-org-ctx-flavor ctx) etaf-org-flavor 'etaf)))))
      (setf (etaf-org-ctx-options ctx) opts
            (etaf-org-ctx-flavor ctx) effective-flavor
            (etaf-org-ctx-features ctx) (etaf-org--resolve-flavor effective-flavor)))
    (unless (etaf-org-ctx-todo-keywords ctx)
      (setf (etaf-org-ctx-todo-keywords ctx)
            (or (etaf-org--org-todo-keywords)
                etaf-org--default-todo-keywords)))
    (let* ((tree (etaf-org--parse-scan-tree ctx))
           (sections (car tree))
           (preamble (cdr tree)))
      (etaf-org--reverse-section-tree sections)
      (etaf-org--lift-section-metadata sections)
      (etaf-org--apply-section-attachments ctx sections)
      (setq preamble (etaf-org--apply-attachments ctx preamble))
      ;; Lift file-level `:PROPERTIES:' drawer (e.g. Org-roam `:ID:' / `:ROAM_ALIASES:').
      (when (and preamble (eq (plist-get (car preamble) :type) 'property-drawer))
        (setf (etaf-org-ctx-file-properties ctx)
              (plist-get (car preamble) :properties))
        (setq preamble (cdr preamble)))
      ;; Auto-link `<<<radio>>>' targets when declared.
      (when-let* ((radios (etaf-org-ctx-radio-targets ctx)))
        (let ((re (regexp-opt radios)))
          (setq preamble (etaf-org--apply-radio-targets preamble re))
          (etaf-org--apply-section-radio-targets sections re)))
      (etaf-org--assemble-document ctx sections preamble startup lines text file))))

(provide 'etaf-org-parse)
;;; etaf-org-parse.el ends here
