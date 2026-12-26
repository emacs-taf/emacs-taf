;;; etaf-org-assets-query.el --- Workspace sandbox and synchronous L1 snapshots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Customization options, session job/timer lifecycle, workspace path sandbox,
;; setupfiles, bibliography loading, and synchronous L1 workspace snapshots
;; (`include', `code-ref', `symbol', `project-tree', `org-query',
;; `clock-summary', `transclude') for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'etaf)
(require 'etaf-doc)
(require 'etaf-org-cache)
(require 'etaf-org-parse)
(require 'etaf-org-derive)
(require 'etaf-org-state)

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
      (when (recordp job)
        (condition-case err
            (etaf-process-cancel job)
          (wrong-type-argument nil)
          (error
           (message "etaf-org-assets: cancel job failed: %s"
                    (error-message-string err))))))
    (plist-put session :active-jobs nil)
    (dolist (timer (plist-get session :active-timers))
      (when (timerp timer) (cancel-timer timer)))
    (plist-put session :active-timers nil)
    (dolist (tkey '(:image-refresh-timer :qr-refresh-timer :typeset-timer :follow-scroll-timer))
      (when-let* ((tm (plist-get session tkey)))
        (when (timerp tm) (cancel-timer tm))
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
      (let* ((raw-type (match-string 1 text))
             (raw-key (match-string 2 text))
             (body-start (match-end 0))
             (entry-type (downcase raw-type))
             (key (string-trim raw-key))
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

(defun etaf-org-assets--csl-author-string (au)
  "Format CSL JSON author field AU as a comma-separated string."
  (if (listp au)
      (mapconcat (lambda (a)
                   (or (plist-get a :family) (plist-get a :literal) ""))
                 au ", ")
    (format "%s" (or au ""))))

(defun etaf-org-assets--load-csl-json (text table)
  "Parse CSL JSON TEXT and populate bibliography hash TABLE."
  (when-let* ((items (condition-case _err
                         (json-parse-string text :object-type 'plist
                                            :array-type 'list)
                       (json-error nil))))
    (dolist (item items)
      (when-let* ((id (plist-get item :id)))
        (let* ((iss (plist-get item :issued))
               (year (format "%s" (or (car (car (plist-get iss :date-parts))) ""))))
          (puthash id
                   (list :key id
                         :title (plist-get item :title)
                         :author (etaf-org-assets--csl-author-string
                                  (plist-get item :author))
                         :year year
                         :doi (plist-get item :DOI))
                   table))))))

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
                (etaf-org-assets--load-csl-json text table)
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
           (let ((tp (etaf-org--safe-truename p)))
             (and tp
                  (or (equal (file-name-as-directory tp) root-true)
                      (file-in-directory-p tp root-true)))))
         (walk (d depth)
           (let ((canon (etaf-org--safe-truename d)))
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
  (let* ((true (or (etaf-org--safe-truename file) file))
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

(defun etaf-org-assets--filter-str (val)
  "Normalize query filter VAL (string, symbol, or list) into a filter string."
  (cond ((null val) nil)
        ((stringp val) val)
        ((symbolp val) (string-remove-prefix ":" (symbol-name val)))
        ((listp val) (mapconcat #'etaf-org-assets--filter-str val ","))
        (t (format "%s" val))))

(defun etaf-org-assets--match-query-row (row attrs)
  "Return non-nil when query ROW satisfies filter ATTRS."
  (let ((todo-want (etaf-org-assets--filter-str (plist-get attrs :todo)))
        (tags-want (etaf-org-assets--filter-str (plist-get attrs :tags)))
        (pri-want (etaf-org-assets--filter-str (plist-get attrs :priority)))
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
      (let* ((raw-k (match-string 1 where-want))
             (raw-v (match-string 2 where-want))
             (k (upcase (string-trim raw-k)))
             (v (string-trim raw-v))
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

(defun etaf-org-assets--async-key (kind attrs)
  "Return cache key for async asset KIND + ATTRS."
  (format "%s:%s" kind (secure-hash 'sha1 (prin1-to-string attrs))))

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

(provide 'etaf-org-assets-query)
;;; etaf-org-assets-query.el ends here
