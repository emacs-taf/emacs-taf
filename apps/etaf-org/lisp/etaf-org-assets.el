;;; etaf-org-assets.el --- Async workspace assets (L1) & explicit actions (L2) -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Asynchronous background L1 workspace jobs (`git-log', `git-diff',
;; `backlinks', workspace `org-query'/`kanban'), publish-time asset attachment,
;; and explicit user-triggered L2 actions (`run', checkbox toggle, TODO cycle,
;; Babel execution, table recalculation) for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc)
(require 'etaf-org-cache)
(require 'etaf-org-parse)
(require 'etaf-org-derive)
(require 'etaf-org-state)
(require 'etaf-org-assets-query)

(declare-function org-babel-execute-src-block "ob-core" (&optional arg info params executor-type))
(declare-function org-table-recalculate "org-table" (&optional all noalign))
(defvar org-confirm-babel-evaluate)

(defun etaf-org-assets--store-async (session key value &optional on-refresh)
  "Store async asset VALUE under KEY in SESSION and trigger ON-REFRESH."
  (let ((table (or (plist-get session :assets)
                   (let ((ht (make-hash-table :test #'equal)))
                     (plist-put session :assets ht)
                     ht)))
        (pending (plist-get session :assets-running)))
    (when (hash-table-p pending) (remhash key pending))
    (puthash key value table)
    (let ((cb (or on-refresh (plist-get session :on-refresh-assets))))
      (when (and (buffer-live-p (plist-get session :buffer))
                 (functionp cb))
        (funcall cb session)))))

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

(defun etaf-org-assets--collect-section-ids (sections acc)
  "Push `:ID:' property values from SECTIONS onto ACC and return ACC."
  (dolist (s sections)
    (when-let* ((id (cdr (assoc-string "ID" (etaf-org-section-properties s) t))))
      (push id acc))
    (setq acc (etaf-org-assets--collect-section-ids (etaf-org-section-children s) acc)))
  acc)

(defun etaf-org-assets--backlinks-parse-rg (output root self-true limit)
  "Parse ripgrep OUTPUT lines under ROOT, skipping SELF-TRUE up to LIMIT hits."
  (let ((hits nil))
    (dolist (line (split-string (or output "") "\n" t))
      (when (string-match "\\`\\([^:]+\\):\\([0-9]+\\):\\(.*\\)\\'" line)
        (let* ((raw-rel (match-string 1 line))
               (raw-lno (match-string 2 line))
               (raw-ctx (match-string 3 line))
               (rel (string-trim-left raw-rel "\\./"))
               (lno (string-to-number raw-lno))
               (ctx (string-trim raw-ctx))
               (full (expand-file-name rel root)))
          (unless (and self-true (equal (etaf-org--safe-truename full) self-true))
            (push (list :file full :rel rel :line lno :context ctx) hits)))))
    (let ((ordered (nreverse hits)))
      (cl-subseq ordered 0 (min limit (length ordered))))))

(defun etaf-org-assets--backlinks-scan-file (file root re)
  "Scan readable Org FILE under ROOT for up to 3 lines matching RE."
  (when (file-readable-p file)
    (let ((found nil))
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
                  found))))
      (nreverse found))))

(defun etaf-org-assets--backlinks-elisp (session key root self-true needles limit)
  "Chunked non-blocking pure-Elisp backlinks scan for SESSION."
  (let* ((files (etaf-org-assets--collect-org-files root 80))
         (hits nil)
         (re (regexp-opt needles))
         (step nil))
    (setq step
          (lambda ()
            (when (buffer-live-p (plist-get session :buffer))
              (let ((chunk 0))
                (while (and files (< chunk 6) (< (length hits) limit))
                  (let ((file (pop files)))
                    (unless (and self-true (equal (etaf-org--safe-truename file) self-true))
                      (dolist (hit (etaf-org-assets--backlinks-scan-file file root re))
                        (push hit hits))))
                  (cl-incf chunk)))
              (if (and files (< (length hits) limit))
                  (let ((tm nil))
                    (setq tm (run-at-time
                              0.01 nil
                              (lambda ()
                                (etaf-org-assets--untrack-timer session tm)
                                (funcall step))))
                    (etaf-org-assets--track-timer session tm))
                (let ((ordered (nreverse hits)))
                  (etaf-org-assets--store-async
                   session key
                   (list :ok t :links (cl-subseq ordered 0 (min limit (length ordered))))))))))
    (let ((tm nil))
      (setq tm (run-at-time
                0 nil
                (lambda ()
                  (etaf-org-assets--untrack-timer session tm)
                  (funcall step))))
      (etaf-org-assets--track-timer session tm))))

(defun etaf-org-assets--request-backlinks (session key attrs)
  "Scan workspace `.org' files asynchronously for incoming links to SESSION."
  (let* ((root (etaf-org-assets--workspace-root session))
         (self (plist-get session :file))
         (self-true (etaf-org--safe-truename self))
         (base (and self (file-name-nondirectory self)))
         (doc (etaf-org--read session :document))
         (ids (when doc
                (let ((acc nil))
                  (when-let* ((fid (cdr (assoc-string "ID" (plist-get doc :file-properties) t))))
                    (push fid acc))
                  (etaf-org-assets--collect-section-ids (plist-get doc :sections) acc))))
         (needles (delete-dups (delq nil (append (when base (list base)) (nreverse ids)))))
         (raw-limit (plist-get attrs :limit))
         (limit (cond ((integerp raw-limit) (max 1 (min 100 raw-limit)))
                      ((and (stringp raw-limit) (string-match-p "\\`[0-9]+\\'" raw-limit))
                       (max 1 (min 100 (string-to-number raw-limit))))
                      (t 20))))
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
                 (etaf-org-assets--store-async
                  session key
                  (list :ok t
                        :links (etaf-org-assets--backlinks-parse-rg
                                (plist-get res :output) root self-true limit))))))
        (etaf-org-assets--track-job session job)))
     (t
      (etaf-org-assets--backlinks-elisp session key root self-true needles limit)))))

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
             t)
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

(defun etaf-org-assets--finish-run-command (env start-time res)
  "Record completion state from process result RES into ENV's block state."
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
    (etaf-org-set-block-state env :output capped)))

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
                   (etaf-org-assets--finish-run-command env start-time res))))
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
              (when-let* ((fn (plist-get session :on-refresh)))
                (funcall fn session))
              res)))))
     ((and file (file-writable-p file))
      (let ((res nil))
        (with-temp-buffer
          (insert-file-contents file)
          (when-let* ((r (funcall apply-fn)))
            (setq res r)
            (write-region (point-min) (point-max) file nil 'silent)))
        (when res
          (when-let* ((fn (plist-get session :on-refresh)))
            (funcall fn session))
          res)))
     ((and (null target-file) (stringp (plist-get session :text)))
      (let ((res nil) (updated nil))
        (with-temp-buffer
          (insert (plist-get session :text))
          (when-let* ((r (funcall apply-fn)))
            (setq res r updated (buffer-string))))
        (when updated
          (plist-put session :text updated)
          (when-let* ((fn (plist-get session :on-refresh)))
            (funcall fn session))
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
              (when-let* ((fn (plist-get session :on-refresh)))
                (funcall fn session))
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
              (when-let* ((fn (plist-get session :on-refresh)))
                (funcall fn session))
              (message "已重算第 %d 行表格公式" source-line))))))))

(provide 'etaf-org-assets)
;;; etaf-org-assets.el ends here
