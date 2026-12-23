;;; etaf-org-assets.el --- Workspace sandbox assets (L1) & actions (L2) -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Read-only workspace assets (L1) and explicit user-triggered actions (L2)
;; powering the living-document features of `etaf-org'.
;;
;; Every filesystem read, subprocess and network call stays strictly outside
;; ETAF's `:render' phase:
;; - Publish-time bounded L1 snapshots: `#+SETUPFILE:', `#+INCLUDE:',
;;   `#+BIBLIOGRAPHY:' (`.bib' / CSL JSON), `include', `code-ref', `symbol',
;;   `project-tree', `org-query', `kanban', `clock-summary', `transclude'.
;; - Async background L1 jobs (`etaf-process-run` / chunked timers): `git-log',
;;   `git-diff', `backlinks' (rg/Elisp), workspace-scope `org-query'/`kanban'.
;; - Explicit L2 actions: `run', source checkbox toggling
;;   (`etaf-org-interactive-checkbox'), opt-in TODO cycling
;;   (`etaf-org-interactive-todo'), opt-in Babel execution (`etaf-org-allow-babel'),
;;   and table formula recalculation.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-doc)
(require 'etaf-org-cache)
(require 'etaf-org-parse)
(require 'etaf-org-derive)
(require 'etaf-org-env)

(declare-function etaf-org--read "etaf-org-model" (session key))
(declare-function etaf-org--refresh-block-assets "etaf-org-model" (session))
(declare-function etaf-org--walk-document-blocks "etaf-org-model" (document fn))
(declare-function etaf-org-refresh "etaf-org-model" (session))
(declare-function org-babel-execute-src-block "ob-core" (&optional arg info params executor-type))
(declare-function org-table-recalculate "org-table" (&optional all noalign))
(defvar org-confirm-babel-evaluate)

;;; ---------------------------------------------------------------------------
;;; Trust & behavior customization
;;; ---------------------------------------------------------------------------

(defcustom etaf-org-allow-local-read t
  "Whether read-only workspace features may read files inside the project root.
Applies to `#+SETUPFILE:', `#+INCLUDE:', `#+BIBLIOGRAPHY:', `include',
`code-ref', `project-tree', `org-query', `kanban', `transclude', `git-log',
`git-diff' and `backlinks'.  Paths escaping the workspace root are always
rejected."
  :type 'boolean
  :group 'etaf-org)

(defcustom etaf-org-allow-actions 'ask
  "Whether explicit executable widget actions (`run') are permitted.
`ask' prompts with `yes-or-no-p' before each execution, `t' allows execution
without prompting, and `nil' disables execution."
  :type '(choice (const :tag "Prompt before running" ask)
                 (const :tag "Allow without prompt" t)
                 (const :tag "Disable executable actions" nil))
  :group 'etaf-org)

(defcustom etaf-org-allow-babel nil
  "Whether `#+begin_src' blocks show an explicit `[运行]' Babel trigger.
Default nil keeps code blocks completely non-executable.  `ask' prompts
before executing via Org Babel; `t' runs on click without prompting."
  :type '(choice (const :tag "Disabled (read-only)" nil)
                 (const :tag "Prompt before executing" ask)
                 (const :tag "Execute on click" t))
  :group 'etaf-org)

(defcustom etaf-org-interactive-checkbox t
  "Whether clicking a checkbox toggles `[ ]' and `[X]' in source.
Also updates enclosing `[n/m]' and `[p%]' progress cookies."
  :type 'boolean
  :group 'etaf-org)

(defcustom etaf-org-interactive-todo nil
  "Whether clicking a headline TODO chip cycles its keyword in source."
  :type 'boolean
  :group 'etaf-org)

(defcustom etaf-org-media-lightbox 'auto
  "Whether activating media opens the in-buffer `etaf-media-viewer' lightbox.
Applies uniformly to images, animated GIF/WebP and playable videos.
`auto' uses the lightbox on graphical frames and opens externally in text/batch;
`t' always uses the lightbox; `nil' always opens externally."
  :type '(choice (const :tag "On graphical frames" auto)
                 (const :tag "Always use lightbox" t)
                 (const :tag "Open externally" nil))
  :group 'etaf-org)

(defconst etaf-org-assets--max-file-bytes (* 64 1024)
  "Maximum bytes read per workspace source file.")

(defconst etaf-org-assets--max-lines 400
  "Maximum lines kept for one source slice snapshot.")

(defconst etaf-org-assets--default-ignore
  '(".git" ".jj" "node_modules" ".DS_Store" "__pycache__" "target" "dist" "build" ".cache")
  "Directory and file names skipped during workspace scans.")

(defvar etaf-org-assets--workspace-doc-cache (make-hash-table :test #'equal)
  "Bounded mtime-keyed cache mapping canonical `.org' path to `(MTIME TODAY ROWS)'.")

;;; ---------------------------------------------------------------------------
;;; Session job & timer lifecycle
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets--track-job (session job)
  "Register active subprocess JOB on SESSION for clean cancellation on close."
  (when (and session job)
    (plist-put session :active-jobs (cons job (plist-get session :active-jobs))))
  job)

(defun etaf-org-assets--untrack-job (session job)
  "Remove settled subprocess JOB from SESSION."
  (when (and session job)
    (plist-put session :active-jobs (delq job (plist-get session :active-jobs)))))

(defun etaf-org-assets--track-timer (session timer)
  "Register pending background TIMER on SESSION for clean cancellation on close."
  (when (and session (timerp timer))
    (plist-put session :active-timers (cons timer (plist-get session :active-timers))))
  timer)

(defun etaf-org-assets--untrack-timer (session timer)
  "Remove finished TIMER from SESSION."
  (when (and session timer)
    (plist-put session :active-timers (delq timer (plist-get session :active-timers)))))

(defun etaf-org-assets-cancel-session (session)
  "Cancel all in-flight subprocess jobs and pending timers belonging to SESSION."
  (when session
    (dolist (job (plist-get session :active-jobs))
      (ignore-errors (etaf-process-cancel job)))
    (plist-put session :active-jobs nil)
    (dolist (timer (plist-get session :active-timers))
      (when (timerp timer) (ignore-errors (cancel-timer timer))))
    (plist-put session :active-timers nil)
    (dolist (tkey '(:image-refresh-timer :qr-refresh-timer :typeset-timer :follow-scroll-timer))
      (when-let* ((tm (plist-get session tkey)))
        (when (timerp tm) (ignore-errors (cancel-timer tm)))
        (plist-put session tkey nil)))
    (plist-put session :image-refresh-pending nil)
    (plist-put session :qr-refresh-pending nil)
    (plist-put session :typeset-pending nil)))

(defun etaf-org-assets-clear-session (session)
  "Clear cached async L1 results on SESSION so reload re-fetches fresh data."
  (when session
    (when-let* ((ht (plist-get session :assets)))
      (when (hash-table-p ht) (clrhash ht)))
    (when-let* ((ht (plist-get session :assets-running)))
      (when (hash-table-p ht) (clrhash ht)))))

;;; ---------------------------------------------------------------------------
;;; Workspace sandbox helpers
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets--session-dir (session)
  "Return the base directory for SESSION."
  (or (and session (plist-get session :dir)) default-directory))

(defun etaf-org-assets--workspace-root (session)
  "Return the canonical workspace root directory for SESSION."
  (etaf-doc-assets-workspace-root (etaf-org-assets--session-dir session)))

(defun etaf-org-assets--safe-path (session relpath &optional base-dir)
  "Resolve RELPATH from BASE-DIR (default SESSION dir) inside workspace root."
  (when (and (stringp relpath) (not (string-blank-p relpath)))
    (if (null base-dir)
        (etaf-doc-assets-safe-path (etaf-org-assets--session-dir session) relpath)
      (let* ((root (etaf-org-assets--workspace-root session))
             (candidate (expand-file-name (string-trim relpath) base-dir))
             (resolved (if (file-exists-p candidate)
                           (file-truename candidate)
                         candidate))
             (root-true (if (file-exists-p root) (file-truename root) root)))
        (when (or (equal (file-name-as-directory resolved)
                         (file-name-as-directory root-true))
                  (file-in-directory-p resolved root-true))
          candidate)))))

(defun etaf-org-assets--lang-for-path (path)
  "Infer syntax highlight language from PATH extension."
  (etaf-doc-assets-lang-for-path path))

;;; ---------------------------------------------------------------------------
;;; Native Org L1: #+SETUPFILE:, #+INCLUDE:, #+BIBLIOGRAPHY:
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets-collect-setupfiles (session text &optional visited depth base-dir)
  "Collect `#+KEY:' setting lines from local `#+SETUPFILE:' directives in TEXT.
Respects `etaf-org-allow-local-read', workspace root, cycle detection and max
depth 4.  Skips lines inside verbatim `src'/`example'/`comment'/`export' blocks
and resolves nested setupfiles relative to their parent setupfile's directory."
  (when (and etaf-org-allow-local-read (< (or depth 0) 4))
    (let ((seen (or visited (make-hash-table :test #'equal)))
          (collected nil)
          (in-verbatim nil)
          (case-fold-search t))
      (dolist (line (split-string (or text "") "\n"))
        (cond
         (in-verbatim
          (when (string-match-p
                 (format "^[ \t]*#\\+end_%s[ \t]*$" (regexp-quote in-verbatim))
                 line)
            (setq in-verbatim nil)))
         ((string-match "^[ \t]*#\\+begin_\\(src\\|example\\|comment\\|export\\)\\(?:[ \t]\\|$\\)" line)
          (setq in-verbatim (downcase (match-string 1 line))))
         ((string-match "^[ \t]*#\\+SETUPFILE:[ \t]*\\(.*\\)$" line)
          (let* ((raw (string-trim (match-string 1 line) "[ \t\"]+" "[ \t\"]+"))
                 (path (etaf-org-assets--safe-path session raw base-dir))
                 (true (and path (file-readable-p path) (file-truename path))))
            (when (and true (not (gethash true seen)))
              (puthash true t seen)
              (let ((body (with-temp-buffer
                            (insert-file-contents path nil 0 etaf-org-assets--max-file-bytes)
                            (buffer-string))))
                (setq collected
                      (append collected
                              (etaf-org-assets-collect-setupfiles
                               session body seen (1+ (or depth 0))
                               (file-name-directory path))
                              (split-string body "\n")))))))))
      collected)))

(defun etaf-org-assets--read-bib-field-value (body pos)
  "Read one BibTeX field value starting at POS in BODY.
Supports nested `{...}' braces, quoted strings and bare numbers/tokens.
Returns `(VALUE . NEXT-POS)' or nil."
  (let ((len (length body))
        (i pos))
    (while (and (< i len) (memq (aref body i) '(?\s ?\t ?\n ?\r)))
      (cl-incf i))
    (when (< i len)
      (let ((ch (aref body i)))
        (cond
         ((eq ch ?{)
          (let ((start (1+ i))
                (depth 1)
                (j (1+ i)))
            (while (and (< j len) (> depth 0))
              (let ((c (aref body j)))
                (cond ((eq c ?\\) (cl-incf j))
                      ((eq c ?{) (cl-incf depth))
                      ((eq c ?}) (cl-decf depth))))
              (cl-incf j))
            (cons (substring body start (max start (if (zerop depth) (1- j) j)))
                  j)))
         ((eq ch ?\")
          (let ((start (1+ i))
                (j (1+ i))
                (closed nil))
            (while (and (< j len) (not closed))
              (let ((c (aref body j)))
                (cond ((eq c ?\\) (cl-incf j))
                      ((eq c ?\") (setq closed t))))
              (cl-incf j))
            (cons (substring body start (max start (if closed (1- j) j)))
                  j)))
         ((string-match "\\([A-Za-z0-9_.-]+\\)" body i)
          (cons (match-string 1 body) (match-end 1)))
         (t nil))))))

(defun etaf-org-assets--parse-bib-text (text)
  "Parse BibTeX TEXT into a hash table mapping cite key to metadata plist."
  (let ((table (make-hash-table :test #'equal))
        (pos 0)
        (len (length text))
        (case-fold-search t))
    (while (string-match "@\\([A-Za-z]+\\)[ \t]*{[ \t]*\\([^, \t\n]+\\)[ \t]*," text pos)
      (let* ((entry-type (downcase (match-string 1 text)))
             (key (string-trim (match-string 2 text)))
             (body-start (match-end 0))
             (scan body-start)
             (depth 1))
        (while (and (< scan len) (> depth 0))
          (let ((ch (aref text scan)))
            (cond ((eq ch ?\\) (cl-incf scan))
                  ((eq ch ?{) (cl-incf depth))
                  ((eq ch ?}) (cl-decf depth))))
          (cl-incf scan))
        (let ((body (substring text body-start (max body-start (1- scan))))
              (fields (list :key key :entry-type entry-type))
              (fpos 0))
          (while (string-match "\\([A-Za-z][A-Za-z0-9_-]*\\)[ \t]*=" body fpos)
            (let* ((fk (intern (concat ":" (downcase (match-string 1 body)))))
                   (parsed (etaf-org-assets--read-bib-field-value body (match-end 0))))
              (if parsed
                  (let* ((raw-val (car parsed))
                         (clean (string-trim
                                 (replace-regexp-in-string
                                  "[ \t\n\r]+" " "
                                  (replace-regexp-in-string "[{}]" "" raw-val)))))
                    (setq fields (plist-put fields fk clean))
                    (setq fpos (cdr parsed)))
                (setq fpos (match-end 0)))))
          (unless (member entry-type '("comment" "preamble" "string"))
            (puthash key fields table)))
        (setq pos scan)))
    table))

(defun etaf-org-assets-load-bibliographies (session document)
  "Load local `#+BIBLIOGRAPHY:' `.bib' or `.json' files for DOCUMENT."
  (let ((table (make-hash-table :test #'equal)))
    (when etaf-org-allow-local-read
      (dolist (rel (plist-get document :bibliographies))
        (when-let* ((path (etaf-org-assets--safe-path session rel))
                    ((file-readable-p path)))
          (let ((ext (downcase (or (file-name-extension path) "")))
                (text (with-temp-buffer
                        (insert-file-contents path nil 0 (* 256 1024))
                        (buffer-string))))
            (if (equal ext "json")
                (when-let* ((items (ignore-errors
                                     (json-parse-string text :object-type 'plist
                                                        :array-type 'list))))
                  (dolist (item items)
                    (when-let* ((id (plist-get item :id)))
                      (puthash id
                               (list :key id
                                     :title (plist-get item :title)
                                     :author (let ((au (plist-get item :author)))
                                               (if (listp au)
                                                   (mapconcat (lambda (a)
                                                                (or (plist-get a :family)
                                                                    (plist-get a :literal) ""))
                                                              au ", ")
                                                 (format "%s" (or au ""))))
                                     :year (let ((iss (plist-get item :issued)))
                                             (format "%s"
                                                     (or (car (car (plist-get iss :date-parts)))
                                                         "")))
                                     :doi (plist-get item :DOI))
                               table))))
              (maphash (lambda (k v) (puthash k v table))
                       (etaf-org-assets--parse-bib-text text)))))))
    table))

(defun etaf-org-assets--compute-org-include (session block)
  "Compute L1 expansion for native `#+INCLUDE: target args' BLOCK."
  (let ((target (plist-get block :target))
        (args (or (plist-get block :args) "")))
    (cond
     ((not etaf-org-allow-local-read)
      (list :disabled t :target target))
     (t
      (let* ((parts (split-string (or target "") "::"))
             (file-part (car parts))
             (search (cadr parts))
             (plist (car (etaf-org--parse-plist-string args)))
             (kind (cond
                    ((string-match "\\`src[ \t]+\\([^ \t]+\\)" args)
                     (cons 'src (match-string 1 args)))
                    ((string-match-p "\\`example\\(?:[ \t]\\|$\\)" args) (cons 'example nil))
                    ((string-match-p "\\`quote\\(?:[ \t]\\|$\\)" args) (cons 'quote nil))
                    (t (cons 'org nil)))))
        (if (eq (car kind) 'org)
            (etaf-org-assets--compute-transclude
             session
             (list :target target
                   :only-contents (plist-get plist :only-contents)
                   :minlevel (plist-get plist :minlevel)
                   :lines (plist-get plist :lines)))
          (let ((slice (etaf-doc-assets-read-slice
                        (etaf-org-assets--session-dir session)
                        file-part
                        (list :lines (plist-get plist :lines)
                              :region (plist-get plist :region)
                              :section (plist-get plist :section)
                              :lang (cdr kind)
                              :max-bytes etaf-org-assets--max-file-bytes
                              :max-lines etaf-org-assets--max-lines))))
            (if (plist-get slice :ok)
                (append (list :kind (car kind) :search search) slice)
              slice))))))))

;;; ---------------------------------------------------------------------------
;;; L1 Sync Workspace Widgets (include, code-ref, symbol, project-tree)
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets--compute-include (session attrs)
  "Compute `#+begin_include' L1 snapshot for ATTRS in SESSION."
  (let ((src (plist-get attrs :src)))
    (cond
     ((not etaf-org-allow-local-read)
      (list :error "本地文件读取已禁用（etaf-org-allow-local-read 为 nil）"))
     ((or (null src) (string-blank-p src))
      (list :error "include 缺少 :src 属性"))
     (t
      (etaf-doc-assets-read-slice
       (etaf-org-assets--session-dir session) src
       (list :lines (plist-get attrs :lines)
             :region (plist-get attrs :region)
             :section (plist-get attrs :section)
             :lang (plist-get attrs :lang)
             :max-bytes etaf-org-assets--max-file-bytes
             :max-lines etaf-org-assets--max-lines))))))

(defun etaf-org-assets--compute-code-ref (session attrs)
  "Compute `#+begin_code-ref' live slice for ATTRS in SESSION."
  (let ((src (plist-get attrs :src)))
    (cond
     ((not etaf-org-allow-local-read)
      (list :error "本地文件读取已禁用（etaf-org-allow-local-read 为 nil）"))
     ((or (null src) (string-blank-p src))
      (list :error "code-ref 缺少 :src 属性"))
     (t
      (etaf-doc-assets-read-slice
       (etaf-org-assets--session-dir session) src
       (list :symbol (plist-get attrs :symbol)
             :lines (plist-get attrs :lines)
             :context (plist-get attrs :context)
             :lang (plist-get attrs :lang)
             :default-lines 24
             :max-bytes etaf-org-assets--max-file-bytes
             :max-lines etaf-org-assets--max-lines))))))

(defun etaf-org-assets-compute-symbol (attrs &optional session)
  "Compute live Emacs symbol introspection card data for ATTRS in SESSION."
  (let ((name (plist-get attrs :name)))
    (if (or (null name) (string-blank-p name))
        (list :error "symbol 缺少 :name 属性")
      (let* ((data (etaf-doc-assets-inspect-symbol
                    name (and session (etaf-org-assets--session-dir session))))
             (src-file (plist-get data :file)))
        (if (plist-get data :ok)
            (plist-put (copy-sequence data) :readable
                       (and (stringp src-file) (file-readable-p src-file)))
          data)))))

(defun etaf-org-assets--compute-project-tree (session attrs)
  "Compute `#+begin_project-tree' directory tree inside workspace sandbox."
  (if (not etaf-org-allow-local-read)
      (list :error "本地文件读取已禁用（etaf-org-allow-local-read 为 nil）")
    (etaf-doc-assets-project-tree
     (etaf-org-assets--session-dir session)
     (or (plist-get attrs :path) ".")
     (list :depth (or (plist-get attrs :depth) 2)
           :ignore (plist-get attrs :ignore)
           :trailing-slash t
           :limit 150))))

;;; ---------------------------------------------------------------------------
;;; Org-Exclusive L1 Superpowers: org-query, kanban, clock-summary, transclude
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets--collect-org-files (dir max-files)
  "Collect up to MAX-FILES `.org' files recursively inside canonical DIR."
  (let* ((root-true (file-name-as-directory
                     (if (file-exists-p dir) (file-truename dir) (expand-file-name dir))))
         (visited (make-hash-table :test #'equal))
         (files nil))
    (cl-labels
        ((contained-p (p)
           (let ((tp (ignore-errors (file-truename p))))
             (and tp
                  (or (equal (file-name-as-directory tp) root-true)
                      (file-in-directory-p tp root-true)))))
         (walk (d depth)
           (let ((canon (ignore-errors (file-truename d))))
             (when (and canon (file-directory-p canon) (<= depth 4)
                        (< (length files) max-files)
                        (contained-p canon)
                        (not (gethash canon visited)))
               (puthash canon t visited)
               (dolist (name (sort (condition-case nil
                                       (directory-files d nil "\\`[^.]" t)
                                     (file-error nil))
                                   #'string<))
                 (unless (or (member name etaf-org-assets--default-ignore)
                             (>= (length files) max-files))
                   (let ((full (expand-file-name name d)))
                     (when (contained-p full)
                       (cond
                        ((file-directory-p full) (walk full (1+ depth)))
                        ((string-suffix-p ".org" (downcase name))
                         (push full files)))))))))))
      (walk dir 1))
    (nreverse files)))

(defun etaf-org-assets--extract-section-rows (doc file-label)
  "Flatten sections of DOC into queryable row plists."
  (let ((rows nil))
    (cl-labels ((walk (sections)
                  (dolist (sec sections)
                    (let* ((plan (etaf-org-section-planning sec))
                           (dl (plist-get plan :deadline))
                           (sc (plist-get plan :scheduled))
                           (clk (cl-loop for e in (etaf-org-section-logbook sec)
                                         sum (or (plist-get e :minutes) 0))))
                      (push (list :id (etaf-org-section-id sec)
                                  :level (etaf-org-section-level sec)
                                  :title (etaf-org-section-title-plain sec)
                                  :todo (etaf-org-section-todo sec)
                                  :todo-state (etaf-org-section-todo-state sec)
                                  :priority (etaf-org-section-priority sec)
                                  :tags (etaf-org-section-effective-tags sec)
                                  :own-tags (etaf-org-section-tags sec)
                                  :properties (etaf-org-section-properties sec)
                                  :deadline (and dl (plist-get dl :raw))
                                  :scheduled (and sc (plist-get sc :raw))
                                  :overdue (plist-get plan :overdue)
                                  :due-soon (plist-get plan :due-soon)
                                  :clock-minutes clk
                                  :file (plist-get doc :file)
                                  :file-label file-label
                                  :line-start (etaf-org-section-line-start sec))
                            rows))
                    (walk (etaf-org-section-children sec)))))
      (walk (plist-get doc :sections)))
    (nreverse rows)))

(defun etaf-org-assets--cached-file-rows (file root today)
  "Return section rows for workspace FILE using mtime cache."
  (let* ((true (or (ignore-errors (file-truename file)) file))
         (mtime (when-let* ((attrs (file-attributes file)))
                  (file-attribute-modification-time attrs)))
         (cached (gethash true etaf-org-assets--workspace-doc-cache)))
    (if (and cached
             (equal (nth 0 cached) mtime)
             (equal (nth 1 cached) today))
        (nth 2 cached)
      (when (file-readable-p file)
        (let* ((txt (with-temp-buffer
                      (insert-file-contents file nil 0 etaf-org-assets--max-file-bytes)
                      (buffer-string)))
               (subdoc (etaf-org-derive
                        (etaf-org--parse txt :file file :flavor 'standard)
                        today))
               (rows (etaf-org-assets--extract-section-rows
                      subdoc (file-relative-name file root))))
          (when (> (hash-table-count etaf-org-assets--workspace-doc-cache) 128)
            (clrhash etaf-org-assets--workspace-doc-cache))
          (puthash true (list mtime today rows) etaf-org-assets--workspace-doc-cache)
          rows)))))

(defun etaf-org-assets--match-query-row (row attrs)
  "Return non-nil when query ROW satisfies filter ATTRS."
  (let ((todo-want (plist-get attrs :todo))
        (tags-want (plist-get attrs :tags))
        (pri-want (plist-get attrs :priority))
        (where-want (plist-get attrs :where))
        (ok t))
    (when (and ok todo-want (not (string-blank-p todo-want)))
      (let ((allowed (mapcar #'upcase (split-string todo-want "[, \t]+" t)))
            (actual (upcase (or (plist-get row :todo) ""))))
        (unless (member actual allowed)
          (setq ok nil))))
    (when (and ok tags-want (not (string-blank-p tags-want)))
      (let ((rt (plist-get row :tags)))
        (dolist (tok (split-string tags-want "[, \t]+" t))
          (if (string-prefix-p "-" tok)
              (when (member (substring tok 1) rt) (setq ok nil))
            (unless (member (string-trim-left tok "\\+") rt) (setq ok nil))))))
    (when (and ok pri-want (not (string-blank-p pri-want)))
      (let ((allowed (mapcar #'upcase (split-string pri-want "[, \t#]+" t))))
        (unless (member (upcase (or (plist-get row :priority) "")) allowed)
          (setq ok nil))))
    (when (and ok where-want (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" where-want))
      (let* ((k (upcase (string-trim (match-string 1 where-want))))
             (v (string-trim (match-string 2 where-want)))
             (pv (or (cdr (assoc-string k (plist-get row :properties) t)) "")))
        (unless (equal pv v) (setq ok nil))))
    ok))

(defun etaf-org-assets--finalize-query-rows (rows scope attrs)
  "Filter, sort and cap ROWS according to ATTRS and return result plist."
  (let* ((filtered (cl-remove-if-not
                    (lambda (r) (etaf-org-assets--match-query-row r attrs))
                    rows))
         (sort-raw (plist-get attrs :sort))
         (sort-key (if sort-raw (downcase (format "%s" sort-raw)) ""))
         (sorted
          (pcase sort-key
            ("deadline"
             (sort (copy-sequence filtered)
                   (lambda (a b)
                     (string< (or (plist-get a :deadline) "9999")
                              (or (plist-get b :deadline) "9999")))))
            ("scheduled"
             (sort (copy-sequence filtered)
                   (lambda (a b)
                     (string< (or (plist-get a :scheduled) "9999")
                              (or (plist-get b :scheduled) "9999")))))
            ("priority"
             (sort (copy-sequence filtered)
                   (lambda (a b)
                     (string< (or (plist-get a :priority) "Z")
                              (or (plist-get b :priority) "Z")))))
            ("title"
             (sort (copy-sequence filtered)
                   (lambda (a b)
                     (string< (or (plist-get a :title) "")
                              (or (plist-get b :title) "")))))
            (_ filtered)))
         (limit (let ((raw (plist-get attrs :limit)))
                  (cond ((integerp raw) raw)
                        ((and (stringp raw) (string-match-p "\\`[0-9]+\\'" raw))
                         (string-to-number raw))
                        (t 50)))))
    (list :ok t :scope scope
          :total (length sorted)
          :rows (cl-subseq sorted 0 (min limit (length sorted))))))

(defun etaf-org-assets--compute-org-query (session document attrs &optional section)
  "Compute `#+begin_org-query' or `#+begin_kanban' rows for ATTRS.
Mounted sessions resolve `workspace' scope asynchronously via `:assets' cache
so the UI thread never blocks parsing 60 files."
  (let* ((scope-raw (or (plist-get attrs :scope)
                        (plist-get attrs :source)
                        "file"))
         (scope (downcase (format "%s" scope-raw)))
         (mounted (and session (buffer-live-p (plist-get session :buffer)))))
    (cond
     ((and (equal scope "workspace") (not etaf-org-allow-local-read))
      (list :error "工作区查询需要开启 etaf-org-allow-local-read"))
     ((equal scope "workspace")
      (let* ((assets-ht (and session (plist-get session :assets)))
             (key (etaf-org-assets--async-key "org-query-ws" attrs))
             (cached (and (hash-table-p assets-ht) (gethash key assets-ht))))
        (cond
         (cached cached)
         (mounted (list :loading t :scope "workspace"))
         (t
          (let* ((root (etaf-org-assets--workspace-root session))
                 (files (etaf-org-assets--collect-org-files root 60))
                 (today (plist-get session :today))
                 (rows nil))
            (dolist (file files)
              (setq rows (nconc rows (copy-sequence
                                      (etaf-org-assets--cached-file-rows file root today)))))
            (let ((res (etaf-org-assets--finalize-query-rows rows scope attrs)))
              (when (hash-table-p assets-ht)
                (puthash key res assets-ht))
              res))))))
     ((and (equal scope "subtree") section)
      (etaf-org-assets--finalize-query-rows
       (etaf-org-assets--extract-section-rows
        (list :sections (etaf-org-section-children section)
              :file (plist-get document :file))
        (etaf-org-section-title-plain section))
       scope attrs))
     ((string-prefix-p "#" scope)
      (let* ((target-id (substring scope 1))
             (sec-map (plist-get document :section-by-id))
             (sec (and (hash-table-p sec-map) (gethash target-id sec-map))))
        (etaf-org-assets--finalize-query-rows
         (if sec
             (etaf-org-assets--extract-section-rows
              (list :sections (etaf-org-section-children sec)
                    :file (plist-get document :file))
              (etaf-org-section-title-plain sec))
           nil)
         scope attrs)))
     (t
      (etaf-org-assets--finalize-query-rows
       (etaf-org-assets--extract-section-rows
        document (or (and (plist-get document :file)
                          (file-name-nondirectory (plist-get document :file)))
                     "当前文档"))
       scope attrs)))))

(defun etaf-org-assets--request-workspace-query (session key attrs)
  "Scan workspace `.org' files incrementally in non-blocking timer chunks."
  (let* ((root (etaf-org-assets--workspace-root session))
         (files (etaf-org-assets--collect-org-files root 60))
         (today (plist-get session :today))
         (acc nil)
         (step nil))
    (setq step
          (lambda ()
            (when (buffer-live-p (plist-get session :buffer))
              (let ((chunk 0))
                (while (and files (< chunk 6))
                  (let ((f (pop files)))
                    (setq acc (nconc acc (copy-sequence
                                          (etaf-org-assets--cached-file-rows f root today)))))
                  (cl-incf chunk)))
              (if files
                  (let ((tm nil))
                    (setq tm (run-at-time
                              0.01 nil
                              (lambda ()
                                (etaf-org-assets--untrack-timer session tm)
                                (funcall step))))
                    (etaf-org-assets--track-timer session tm))
                (etaf-org-assets--store-async
                 session key
                 (etaf-org-assets--finalize-query-rows acc "workspace" attrs))))))
    (let ((tm nil))
      (setq tm (run-at-time
                0 nil
                (lambda ()
                  (etaf-org-assets--untrack-timer session tm)
                  (funcall step))))
      (etaf-org-assets--track-timer session tm))))

(defun etaf-org-assets--compute-clock-summary (document attrs &optional section)
  "Compute `#+begin_clock-summary' aggregated time entries from DOCUMENT."
  (let* ((scope (downcase (or (plist-get attrs :scope) "file")))
         (group-by (downcase (or (plist-get attrs :group-by) "section")))
         (roots (if (and (equal scope "subtree") section)
                    (list section)
                  (plist-get document :sections)))
         (buckets (make-hash-table :test #'equal))
         (order nil)
         (total 0))
    (cl-labels ((add-mins (key mins)
                  (when (> mins 0)
                    (unless (gethash key buckets) (push key order))
                    (puthash key (+ (gethash key buckets 0) mins) buckets)
                    (setq total (+ total mins))))
                (walk (secs)
                  (dolist (sec secs)
                    (let ((mins (cl-loop for e in (etaf-org-section-logbook sec)
                                         sum (or (plist-get e :minutes) 0))))
                      (when (> mins 0)
                        (if (equal group-by "tag")
                            (let ((tags (or (etaf-org-section-effective-tags sec) '("未分类"))))
                              (dolist (tag tags) (add-mins (concat ":" tag ":") mins)))
                          (add-mins (etaf-org-section-title-plain sec) mins))))
                    (walk (etaf-org-section-children sec)))))
      (walk roots))
    (list :ok t
          :total-minutes total
          :group-by group-by
          :items (mapcar (lambda (k) (cons k (gethash k buckets 0)))
                         (nreverse order)))))

(defun etaf-org-assets--find-section-in-doc (doc search)
  "Locate section in DOC matching SEARCH (`#custom-id', `*Title' or plain title)."
  (let* ((s (string-trim (or search "")))
         (sec-map (plist-get doc :section-by-id)))
    (cond
     ((string-prefix-p "#" s)
      (and (hash-table-p sec-map) (gethash (substring s 1) sec-map)))
     ((string-prefix-p "*" s)
      (let ((want (string-trim (string-trim-left s "\\*+")))
            (found nil))
        (cl-labels ((walk (secs)
                      (dolist (sec secs)
                        (when (and (null found)
                                   (equal (etaf-org-section-title-plain sec) want))
                          (setq found sec))
                        (walk (etaf-org-section-children sec)))))
          (walk (plist-get doc :sections)))
        found))
     (t
      (or (and (hash-table-p sec-map) (gethash s sec-map))
          (etaf-org-assets--find-section-in-doc doc (concat "*" s)))))))

(defun etaf-org-assets--compute-transclude (session attrs &optional depth)
  "Compute `#+begin_transclude' read-only Org section snapshot with cycle cap."
  (let ((target (plist-get attrs :target))
        (only-contents (plist-get attrs :only-contents))
        (minlevel (plist-get attrs :minlevel))
        (line-spec (plist-get attrs :lines)))
    (cond
     ((not etaf-org-allow-local-read)
      (list :error "本地文件读取已禁用（etaf-org-allow-local-read 为 nil）"))
     ((>= (or depth 0) 3)
      (list :error "transclude 嵌套深度超过上限（3 层），已中止以防环引用"))
     ((or (null target) (string-blank-p target))
      (list :error "transclude 缺少 :target 属性"))
     (t
      (let* ((raw (if (string-prefix-p "file:" target) (substring target 5) target))
             (parts (split-string raw "::"))
             (file-part (car parts))
             (search (cadr parts))
             (path (etaf-org-assets--safe-path session file-part)))
        (cond
         ((null path) (list :error (format "路径超出工作区范围：%s" target)))
         ((not (file-readable-p path)) (list :error (format "找不到嵌入文件：%s" target)))
         (t
          (let* ((raw-text (with-temp-buffer
                             (insert-file-contents path nil 0 etaf-org-assets--max-file-bytes)
                             (buffer-string)))
                 (text (if (and (stringp line-spec) (not (string-blank-p line-spec)))
                           (let ((sl (etaf-doc-assets-read-slice
                                      (etaf-org-assets--session-dir session)
                                      file-part
                                      (list :lines line-spec
                                            :max-bytes etaf-org-assets--max-file-bytes
                                            :max-lines etaf-org-assets--max-lines))))
                             (or (and (plist-get sl :ok) (plist-get sl :content)) raw-text))
                         raw-text))
                 (doc (etaf-org-derive
                       (etaf-org--parse text :file path :flavor 'standard)
                       (plist-get session :today)))
                 (sec (when (and search (not (string-empty-p search)))
                        (etaf-org-assets--find-section-in-doc doc search)))
                 (only-p (and only-contents
                              (not (member (downcase (format "%s" only-contents))
                                           '("nil" "false" "no"))))))
            (cond
             ((and search (not (string-empty-p search)) (null sec))
              (list :error (format "在 %s 中找不到目标节：%s" file-part search)))
             (sec
              (list :ok t :path path :target target
                    :title (etaf-org-section-title-plain sec)
                    :only-contents only-p
                    :minlevel (and minlevel
                                   (if (integerp minlevel) minlevel
                                     (string-to-number (format "%s" minlevel))))
                    :blocks (etaf-org-section-body sec)
                    :sections (etaf-org-section-children sec)
                    :section sec))
             (t
              (list :ok t :path path :target target
                    :title (or (plist-get doc :title) (file-name-nondirectory path))
                    :only-contents (or only-p t)
                    :minlevel (and minlevel
                                   (if (integerp minlevel) minlevel
                                     (string-to-number (format "%s" minlevel))))
                    :blocks (plist-get doc :preamble)
                    :sections (plist-get doc :sections))))))))))))

;;; ---------------------------------------------------------------------------
;;; Async L1 jobs: git-log, git-diff, backlinks, workspace org-query
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets--async-key (kind attrs)
  "Return cache key for async asset KIND + ATTRS."
  (format "%s:%s" kind (secure-hash 'sha1 (prin1-to-string attrs))))

(defun etaf-org-assets--store-async (session key value)
  "Store async asset VALUE under KEY in SESSION and trigger repaint."
  (let ((table (or (plist-get session :assets)
                   (let ((ht (make-hash-table :test #'equal)))
                     (plist-put session :assets ht)
                     ht)))
        (pending (plist-get session :assets-running)))
    (when (hash-table-p pending) (remhash key pending))
    (puthash key value table)
    (when (and (buffer-live-p (plist-get session :buffer))
               (fboundp 'etaf-org--refresh-block-assets))
      (etaf-org--refresh-block-assets session))))

(defun etaf-org-assets--request-git-log (session key attrs)
  "Run `git log' or Jujutsu log asynchronously inside workspace root."
  (let ((job nil))
    (setq job
          (etaf-doc-assets-git-log-async
           (etaf-org-assets--session-dir session)
           (lambda (res)
             (etaf-org-assets--untrack-job session job)
             (etaf-org-assets--store-async session key res))
           (list :path (plist-get attrs :path)
                 :limit (let ((r (plist-get attrs :limit)))
                          (cond ((integerp r) (min 30 (max 1 r)))
                                ((and (stringp r) (string-match-p "\\`[0-9]+\\'" r))
                                 (min 30 (max 1 (string-to-number r))))
                                (t 8))))))
    (etaf-org-assets--track-job session job)))

(defun etaf-org-assets--request-git-diff (session key attrs)
  "Run `git diff' or Jujutsu diff asynchronously inside workspace root."
  (let ((job nil))
    (setq job
          (etaf-doc-assets-git-diff-async
           (etaf-org-assets--session-dir session)
           (lambda (res)
             (etaf-org-assets--untrack-job session job)
             (if (plist-get res :ok)
                 (etaf-org-assets--store-async
                  session key
                  (list :ok t
                        :content (string-join (or (plist-get res :lines) nil) "\n")
                        :truncated (plist-get res :truncated)))
               (etaf-org-assets--store-async session key res)))
           (list :path (or (plist-get attrs :file) (plist-get attrs :path))
                 :range (plist-get attrs :range)
                 :rev (plist-get attrs :rev)
                 :max-lines 400)))
    (etaf-org-assets--track-job session job)))

(defun etaf-org-assets--request-backlinks (session key attrs)
  "Scan workspace `.org' files asynchronously for incoming links to SESSION."
  (let* ((root (etaf-org-assets--workspace-root session))
         (self (plist-get session :file))
         (base (and self (file-name-nondirectory self)))
         (doc (etaf-org--read session :document))
         (ids nil))
    (when doc
      (when-let* ((fid (cdr (assoc-string "ID" (plist-get doc :file-properties) t))))
        (push fid ids))
      (cl-labels ((collect (secs)
                    (dolist (s secs)
                      (when-let* ((id (cdr (assoc-string "ID" (etaf-org-section-properties s) t))))
                        (push id ids))
                      (collect (etaf-org-section-children s)))))
        (collect (plist-get doc :sections))))
    (let* ((needles (delete-dups (delq nil (append (when base (list base)) (nreverse ids)))))
           (limit (let ((r (plist-get attrs :limit)))
                    (cond ((integerp r) (max 1 (min 100 r)))
                          ((and (stringp r) (string-match-p "\\`[0-9]+\\'" r))
                           (max 1 (min 100 (string-to-number r))))
                          (t 20)))))
      (cond
       ((null needles)
        (etaf-org-assets--store-async session key '(:ok t :links nil)))
       ((executable-find "rg")
        (let ((cmd (append (list "rg" "-F" "-n" "-H" "--no-heading" "--color=never"
                                 "--glob" "*.org" "-m" "5")
                           (cl-loop for n in needles append (list "-e" n))
                           (list "--" ".")))
              (default-directory root)
              (job nil))
          (setq job
                (etaf-process-run
                 cmd
                 :name "etaf-org-backlinks" :timeout 10
                 :callback
                 (lambda (res)
                   (etaf-org-assets--untrack-job session job)
                   (let ((hits nil)
                         (self-true (and self (ignore-errors (file-truename self)))))
                     (dolist (line (split-string (or (plist-get res :output) "") "\n" t))
                       (when (string-match "\\`\\([^:]+\\):\\([0-9]+\\):\\(.*\\)\\'" line)
                         (let* ((raw-rel (match-string 1 line))
                                (raw-lno (match-string 2 line))
                                (raw-ctx (match-string 3 line))
                                (rel (string-trim-left raw-rel "\\./"))
                                (lno (string-to-number raw-lno))
                                (ctx (string-trim raw-ctx))
                                (full (expand-file-name rel root)))
                           (unless (and self-true
                                        (equal (ignore-errors (file-truename full)) self-true))
                             (push (list :file full :rel rel :line lno :context ctx) hits)))))
                     (etaf-org-assets--store-async
                      session key (list :ok t :links (cl-subseq (nreverse hits)
                                                                0 (min limit (length hits)))))))))
          (etaf-org-assets--track-job session job)))
       (t
        ;; Chunked non-blocking pure-Elisp fallback when ripgrep is unavailable.
        (let* ((files (etaf-org-assets--collect-org-files root 80))
               (hits nil)
               (self-true (and self (ignore-errors (file-truename self))))
               (re (regexp-opt needles))
               (step nil))
          (setq step
                (lambda ()
                  (when (buffer-live-p (plist-get session :buffer))
                    (let ((chunk 0))
                      (while (and files (< chunk 6) (< (length hits) limit))
                        (let ((file (pop files)))
                          (unless (and self-true
                                       (equal (ignore-errors (file-truename file)) self-true))
                            (when (file-readable-p file)
                              (with-temp-buffer
                                (insert-file-contents file nil 0 etaf-org-assets--max-file-bytes)
                                (goto-char (point-min))
                                (let ((count 0))
                                  (while (and (< count 3) (re-search-forward re nil t))
                                    (cl-incf count)
                                    (push (list :file file
                                                :rel (file-relative-name file root)
                                                :line (line-number-at-pos)
                                                :context (string-trim
                                                          (buffer-substring-no-properties
                                                           (line-beginning-position)
                                                           (line-end-position))))
                                          hits)))))))
                        (cl-incf chunk)))
                    (if (and files (< (length hits) limit))
                        (let ((tm nil))
                          (setq tm (run-at-time
                                    0.01 nil
                                    (lambda ()
                                      (etaf-org-assets--untrack-timer session tm)
                                      (funcall step))))
                          (etaf-org-assets--track-timer session tm))
                      (etaf-org-assets--store-async
                       session key (list :ok t :links (cl-subseq (nreverse hits)
                                                                 0 (min limit (length hits)))))))))
          (let ((tm nil))
            (setq tm (run-at-time
                      0 nil
                      (lambda ()
                        (etaf-org-assets--untrack-timer session tm)
                        (funcall step))))
            (etaf-org-assets--track-timer session tm))))))))

;;; ---------------------------------------------------------------------------
;;; Publish-time attachment & async trigger
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets-attach-block (session document block &optional section)
  "Attach publish-time L1 `:asset-data' snapshot to BLOCK (zero I/O in `:render')."
  (let ((type (plist-get block :type)))
    (cond
     ((eq type 'include-card)
      (plist-put (copy-sequence block) :asset-data
                 (etaf-org-assets--compute-org-include session block)))
     ((memq type '(special-block dynamic-block))
      (let* ((name (downcase (or (plist-get block :name) "")))
             (attrs (plist-get block :attrs))
             (assets-ht (plist-get session :assets))
             (async-key (when (member name '("git-log" "git-diff" "backlinks"))
                          (etaf-org-assets--async-key name attrs)))
             (data
              (pcase name
                ("include" (etaf-org-assets--compute-include session attrs))
                ("code-ref" (etaf-org-assets--compute-code-ref session attrs))
                ("symbol" (etaf-org-assets-compute-symbol attrs session))
                ("project-tree" (etaf-org-assets--compute-project-tree session attrs))
                ((or "org-query" "kanban")
                 (etaf-org-assets--compute-org-query session document attrs section))
                ("clock-summary"
                 (etaf-org-assets--compute-clock-summary document attrs section))
                ("transclude"
                 (etaf-org-assets--compute-transclude session attrs 0))
                ((or "git-log" "git-diff" "backlinks")
                 (if (not etaf-org-allow-local-read)
                     '(:error "本地文件读取已禁用（etaf-org-allow-local-read 为 nil）")
                   (or (and (hash-table-p assets-ht) (gethash async-key assets-ht))
                       '(:loading t))))
                (_ nil))))
        (if data
            (plist-put (copy-sequence block) :asset-data data)
          block)))
     (t block))))

(defun etaf-org-assets-request (session)
  "Start async L1 jobs (`git-log', `git-diff', `backlinks', workspace `org-query').
Runs only when `etaf-org-allow-local-read' is non-nil and SESSION is mounted."
  (when (and etaf-org-allow-local-read
             (buffer-live-p (plist-get session :buffer))
             (fboundp 'etaf-org--walk-document-blocks))
    (let ((assets-ht (or (plist-get session :assets)
                         (let ((ht (make-hash-table :test #'equal)))
                           (plist-put session :assets ht) ht)))
          (pending (or (plist-get session :assets-running)
                       (let ((ht (make-hash-table :test #'equal)))
                         (plist-put session :assets-running ht) ht))))
      (etaf-org--walk-document-blocks
       (etaf-org--read session :document)
       (lambda (block)
         (when (memq (plist-get block :type) '(special-block dynamic-block))
           (let* ((name (downcase (or (plist-get block :name) "")))
                  (attrs (plist-get block :attrs))
                  (ws-query (and (member name '("org-query" "kanban"))
                                 (equal (downcase (or (plist-get attrs :scope)
                                                      (plist-get attrs :source)
                                                      "file"))
                                        "workspace")))
                  (key (cond
                        ((member name '("git-log" "git-diff" "backlinks"))
                         (etaf-org-assets--async-key name attrs))
                        (ws-query
                         (etaf-org-assets--async-key "org-query-ws" attrs)))))
             (when (and key (not (gethash key assets-ht)) (not (gethash key pending)))
               (puthash key t pending)
               (cond
                (ws-query
                 (etaf-org-assets--request-workspace-query session key attrs))
                ((equal name "git-log")
                 (etaf-org-assets--request-git-log session key attrs))
                ((equal name "git-diff")
                 (etaf-org-assets--request-git-diff session key attrs))
                ((equal name "backlinks")
                 (etaf-org-assets--request-backlinks session key attrs)))))))))))

;;; ---------------------------------------------------------------------------
;;; L2 Explicit Controlled Actions
;;; ---------------------------------------------------------------------------

(defun etaf-org-assets--confirm-action (description)
  "Check `etaf-org-allow-actions' gate for DESCRIPTION."
  (pcase etaf-org-allow-actions
    ('t t)
    ('ask (if noninteractive
              nil
            (yes-or-no-p (format "etaf-org 执行确认：%s？ " description))))
    (_ (message "可执行动作已禁用（etaf-org-allow-actions 为 nil）") nil)))

(defun etaf-org-assets-run-command (env command &optional cwd)
  "Execute shell COMMAND for a `run' widget with explicit trust confirmation.
Honors SESSION's `:on-action' interceptor and optional sandboxed CWD."
  (when (and (stringp command) (not (string-blank-p command)))
    (let* ((session (etaf-org-env-session env))
           (on-action (and session (plist-get session :on-action)))
           (trimmed (string-trim command))
           (dir (if (and (stringp cwd) (not (string-blank-p cwd)))
                    (etaf-org-assets--safe-path session cwd)
                  (etaf-org-assets--workspace-root session))))
      (cond
       ((and (functionp on-action)
             (funcall on-action 'run (list :command trimmed :cwd dir :env env)))
        t)
       ((null dir)
        (etaf-org-set-block-state env :status 'error)
        (etaf-org-set-block-state env :output (format "工作目录超出工作区范围：%s" cwd)))
       ((etaf-org-assets--confirm-action
         (format "在 %s 中运行完整命令：\n%s" dir trimmed))
        (let ((default-directory dir)
              (start-time (float-time))
              (job nil))
          (etaf-org-set-block-state env :status 'running)
          (etaf-org-set-block-state env :exit nil)
          (etaf-org-set-block-state env :duration nil)
          (etaf-org-set-block-state env :output "正在执行...")
          (setq job
                (etaf-process-run
                 (list shell-file-name shell-command-switch trimmed)
                 :name "etaf-org-run" :timeout 30 :directory dir
                 :callback
                 (lambda (res)
                   (etaf-org-assets--untrack-job session job)
                   (let* ((elapsed (max 0.0 (- (float-time) start-time)))
                          (exit-code (plist-get res :exit))
                          (raw-out (string-trim-right (or (plist-get res :output) "")))
                          (raw-err (string-trim-right (or (plist-get res :stderr) "")))
                          (combined (cond
                                     ((and (not (string-empty-p raw-out))
                                           (not (string-empty-p raw-err)))
                                      (concat raw-out "\n" raw-err))
                                     ((not (string-empty-p raw-out)) raw-out)
                                     (t raw-err)))
                          (lines (split-string combined "\n"))
                          (capped (if (> (length lines) 80)
                                      (concat (string-join (seq-take lines 80) "\n")
                                              (format "\n…（已截断，共 %d 行）" (length lines)))
                                    combined)))
                     (etaf-org-set-block-state
                      env :status (if (and (eq (plist-get res :status) 'exit)
                                           (eql exit-code 0))
                                      'ok 'error))
                     (etaf-org-set-block-state env :exit exit-code)
                     (etaf-org-set-block-state env :duration elapsed)
                     (etaf-org-set-block-state env :output capped)))))
          (etaf-org-assets--track-job session job)))))))

(defun etaf-org-assets--update-parent-cookies ()
  "Recompute `[n/m]' and `[p%]' cookies on the immediate enclosing heading.
Skips verbatim `src'/`example'/`comment' blocks so code never skews counts."
  (save-excursion
    (when (re-search-backward "^\\(\\*+\\)[ \t]+" nil t)
      (let* ((h-start (line-beginning-position))
             (h-end-line (line-end-position))
             (has-cookie (save-excursion
                           (re-search-forward
                            "\\[\\([0-9]*/[0-9]*\\|[0-9]+%\\)\\]" h-end-line t))))
        (when has-cookie
          (let* ((h-end (save-excursion
                          (forward-line 1)
                          (if (re-search-forward "^\\*+[ \t]" nil t)
                              (line-beginning-position)
                            (point-max))))
                 (total 0) (done 0)
                 (in-verbatim nil)
                 (case-fold-search t))
            (save-excursion
              (goto-char h-start)
              (forward-line 1)
              (while (< (point) h-end)
                (let ((line (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))))
                  (cond
                   (in-verbatim
                    (when (string-match-p
                           (format "^[ \t]*#\\+end_%s[ \t]*$" (regexp-quote in-verbatim))
                           line)
                      (setq in-verbatim nil)))
                   ((string-match "^[ \t]*#\\+begin_\\(src\\|example\\|comment\\|export\\)\\(?:[ \t]\\|$\\)" line)
                    (setq in-verbatim (downcase (match-string 1 line))))
                   ((string-match "^[ \t]*\\(?:[-+*]\\|[0-9]+[.)]\\)[ \t]+\\[\\([ xX-]\\)\\]" line)
                    (cl-incf total)
                    (when (member (match-string 1 line) '("x" "X"))
                      (cl-incf done)))))
                (forward-line 1)))
            (when (> total 0)
              (goto-char h-start)
              (when (re-search-forward "\\[\\([0-9]*/[0-9]*\\|[0-9]+%\\)\\]" h-end-line t)
                (let ((is-pct (string-suffix-p "%" (match-string 1))))
                  (replace-match
                   (if is-pct
                       (format "[%d%%]" (round (* 100.0 (/ (float done) total))))
                     (format "[%d/%d]" done total))
                   t t))))))))))

(defun etaf-org-assets--mutate-source (session apply-fn &optional target-file)
  "Apply APPLY-FN inside SESSION's live buffer, TARGET-FILE, or `:text'.
Widens safely inside `save-restriction' and respects `buffer-read-only'."
  (let* ((file (or target-file (plist-get session :file)))
         (visiting (and file (find-buffer-visiting file)))
         (src-buf (or (and (null target-file)
                           (let ((sb (plist-get session :source-buffer)))
                             (and (buffer-live-p sb) sb)))
                      (and (buffer-live-p visiting) visiting))))
    (cond
     ((buffer-live-p src-buf)
      (with-current-buffer src-buf
        (if buffer-read-only
            (progn (message "源码缓冲区为只读，无法修改") nil)
          (save-restriction
            (widen)
            (when-let* ((res (funcall apply-fn)))
              (etaf-org-refresh session)
              res)))))
     ((and file (file-writable-p file))
      (let ((res nil))
        (with-temp-buffer
          (insert-file-contents file)
          (when-let* ((r (funcall apply-fn)))
            (setq res r)
            (write-region (point-min) (point-max) file nil 'silent)))
        (when res
          (etaf-org-refresh session)
          res)))
     ((and (null target-file) (stringp (plist-get session :text)))
      (let ((res nil) (updated nil))
        (with-temp-buffer
          (insert (plist-get session :text))
          (when-let* ((r (funcall apply-fn)))
            (setq res r updated (buffer-string))))
        (when updated
          (plist-put session :text updated)
          (etaf-org-refresh session)
          res))))))

(defun etaf-org-assets-toggle-checkbox (session source-line)
  "Toggle Org checkbox on 1-based SOURCE-LINE in SESSION's source buffer/file."
  (when (and etaf-org-interactive-checkbox (integerp source-line) (> source-line 0))
    (etaf-org-assets--mutate-source
     session
     (lambda ()
       (save-excursion
         (goto-char (point-min))
         (when (zerop (forward-line (1- source-line)))
           (when (looking-at "^\\([ \t]*\\(?:[-+*]\\|[0-9]+[.)]\\)[ \t]+\\)\\[\\([ xX-]\\)\\]")
             (let ((cur (match-string 2)))
               (replace-match (if (member cur '("x" "X")) "\\1[ ]" "\\1[X]") t)
               (etaf-org-assets--update-parent-cookies)
               t))))))))

(defun etaf-org-assets-cycle-todo (session source-line current-todo &optional target-file force)
  "Cycle TODO keyword on 1-based SOURCE-LINE in SESSION (or TARGET-FILE).
Requires `etaf-org-interactive-todo' unless FORCE is non-nil."
  (when (and (or force etaf-org-interactive-todo)
             (integerp source-line) (> source-line 0)
             (stringp current-todo) (not (string-empty-p current-todo)))
    (let* ((keywords (mapcar #'car (or (plist-get session :todo-keywords)
                                       etaf-org--default-todo-keywords)))
           (tail (cdr (member current-todo keywords)))
           (next (or (car tail) (car keywords))))
      (etaf-org-assets--mutate-source
       session
       (lambda ()
         (save-excursion
           (goto-char (point-min))
           (when (zerop (forward-line (1- source-line)))
             (when (looking-at (format "^\\(\\*+[ \t]+\\)%s\\([ \t]+\\|$\\)"
                                       (regexp-quote current-todo)))
               (replace-match (format "\\1%s\\2" next) t)
               next))))
       target-file))))

(defun etaf-org-assets-execute-babel (session source-line)
  "Execute Org Babel block at SOURCE-LINE in SESSION when allowed.
Honors `etaf-org-allow-babel' (`nil', `ask' or `t')."
  (when (and etaf-org-allow-babel (integerp source-line))
    (let ((ok (or (eq etaf-org-allow-babel t)
                  (and (eq etaf-org-allow-babel 'ask)
                       (not noninteractive)
                       (yes-or-no-p
                        (format "确认执行第 %d 行的 Org Babel 代码块？ " source-line))))))
      (when ok
        (let* ((file (plist-get session :file))
               (existing-buf (or (let ((sb (plist-get session :source-buffer)))
                                   (and (buffer-live-p sb) sb))
                                 (and file (find-buffer-visiting file))))
               (opened-temp (and (null existing-buf) file (file-readable-p file)))
               (buf (or existing-buf (and opened-temp (find-file-noselect file)))))
          (if (not (buffer-live-p buf))
              (message "需要关联的 Org 文件或 buffer 才能执行 Babel")
            (require 'ob-core nil t)
            (if (not (fboundp 'org-babel-execute-src-block))
                (message "当前 Emacs 未加载 Org Babel (ob-core)")
              (with-current-buffer buf
                (if buffer-read-only
                    (message "源码缓冲区为只读，无法写回 Babel 结果")
                  (save-restriction
                    (widen)
                    (save-excursion
                      (goto-char (point-min))
                      (forward-line (1- source-line))
                      (let ((org-confirm-babel-evaluate nil))
                        (org-babel-execute-src-block))))
                  (when (and opened-temp (buffer-modified-p))
                    (save-buffer))))
              (unless (plist-get session :source-buffer)
                (plist-put session :source-buffer buf))
              (etaf-org-refresh session)
              (message "已执行第 %d 行代码块并刷新结果" source-line))))))))

(defun etaf-org-assets-recalc-table (session source-line)
  "Recalculate Org table formula (`#+TBLFM:') at SOURCE-LINE when Babel allowed."
  (when (and etaf-org-allow-babel (integerp source-line))
    (let ((ok (or (eq etaf-org-allow-babel t)
                  (and (eq etaf-org-allow-babel 'ask)
                       (not noninteractive)
                       (yes-or-no-p
                        (format "确认重算第 %d 行的 Org 表格公式？ " source-line))))))
      (when ok
        (let* ((file (plist-get session :file))
               (existing-buf (or (let ((sb (plist-get session :source-buffer)))
                                   (and (buffer-live-p sb) sb))
                                 (and file (find-buffer-visiting file))))
               (opened-temp (and (null existing-buf) file (file-readable-p file)))
               (buf (or existing-buf (and opened-temp (find-file-noselect file)))))
          (if (not (buffer-live-p buf))
              (message "需要关联的 Org 文件或 buffer 才能重算表格公式")
            (require 'org-table nil t)
            (if (not (fboundp 'org-table-recalculate))
                (message "当前 Emacs 未加载 org-table")
              (with-current-buffer buf
                (if buffer-read-only
                    (message "源码缓冲区为只读，无法重算表格")
                  (save-restriction
                    (widen)
                    (save-excursion
                      (goto-char (point-min))
                      (forward-line (1- source-line))
                      (org-table-recalculate 'iterate)))
                  (when (and opened-temp (buffer-modified-p))
                    (save-buffer))))
              (unless (plist-get session :source-buffer)
                (plist-put session :source-buffer buf))
              (etaf-org-refresh session)
              (message "已重算第 %d 行表格公式" source-line))))))))

(provide 'etaf-org-assets)
;;; etaf-org-assets.el ends here
