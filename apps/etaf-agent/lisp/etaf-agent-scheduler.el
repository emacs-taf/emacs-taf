;;; etaf-agent-scheduler.el --- Concurrent task pool and ETAF activity bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Manages the reactive task queue (`queued', `running', `done', `error',
;; `cancelled'), runs up to `etaf-agent-max-concurrency' tasks simultaneously,
;; executes bounded `inspect -> eval -> done' steps, and bridges live progress
;; and completion notifications to `etaf-activity-*', `etaf-notify', and
;; `global-mode-string'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agent-theme)
(require 'etaf-agent-context)
(require 'etaf-agent-eval)
(require 'etaf-agent-backend)

(defvar etaf-agent--dispatch-delegate nil
  "Optional function `(PROMPT CONTEXT)' delegating to a universal kernel.")

(defvar etaf-agent--cancel-delegate nil
  "Optional function `(ID)' cancelling a task on the universal kernel.")

(defvar etaf-agent--clear-delegate nil
  "Optional function `(INCLUDE-ALL)' clearing tasks on the universal kernel.")

(defvar etaf-agent--toast-task-fn nil
  "Optional function `(EVENT TASK)' presenting bottom-right task cards.")

(defvar etaf-agent--tasks-ref (etaf-ref nil :name 'etaf-agent-tasks)
  "Reactive ref holding task plists, newest first.")

(defvar etaf-agent--expanded-ref (etaf-ref nil :name 'etaf-agent-expanded)
  "Reactive ref holding task IDs whose code traces are expanded.")

(defvar etaf-agent--filter-ref (etaf-ref 'all :name 'etaf-agent-filter)
  "Reactive ref holding read-only lens scope (`all', `active', `done', `error').")

(defvar etaf-agent--selected-ref (etaf-ref nil :name 'etaf-agent-selected)
  "Reactive ref holding the selected integer task ID in the monitor view.")

(defvar etaf-agent--counter 0
  "Monotonically increasing task identifier counter.")

(defvar etaf-agent--cancels (make-hash-table :test #'eql)
  "Map from active integer task ID to its in-flight zero-arg cancel closure.")

(defvar etaf-agent-mode-line-string ""
  "Zero-noise mode-line indicator showing active background agent count.")
(put 'etaf-agent-mode-line-string 'risky-local-variable t)

(defun etaf-agent--system-prompt ()
  "Return the system prompt instructing the background Elisp orchestrator."
  (concat
   "You are ETAF Agent, an asynchronous background Elisp orchestrator running inside GNU Emacs.\n"
   "The user submitted a natural-language instruction while continuing to work in Emacs.\n"
   "You receive an immutable T=0 snapshot captured at the exact moment the user pressed the key:\n"
   "- `:captured-at` gives the exact current local date, weekday, and time (use this to compute relative dates such as Friday, this weekend, or next Wednesday accurately).\n"
   "- `:origin` describes the exact buffer, app, selection, focused item, `:app-state`, and visible reading excerpt the user was looking at when they spoke.\n"
   "- `:open-apps` lists currently open ETAF application buffers (`:app`, `:buffer`, `:has-state`).\n"
   "- `:registered-apps` lists installed ETAF packages.\n\n"
   "HOW EMACS AND ETAF PACKAGES WORK:\n"
   "1. Every buffer in `:origin` and `:open-apps` reports its exact `:buffer` name (copy verbatim, including any Unicode `…`), `:buffer-size`, `:major-mode`, and owning Emacs `:package` (plus `:app` and `:has-state` when mounted on ETAF). NEVER call internal `--` functions and NEVER guess unfamiliar function names or argument lists: always call `{\"op\": \"inspect\", \"packages\": [...]}` on the target `:package` first!\n"
   "2. When an ETAF app buffer is open (`:has-state t`), `(etaf-app-state BUFFER)` returns its live reactive session/model. Read plain data via the package's public `*-state` function rather than printing opaque structs, and mutate that live session with its public functions so its Read-Only Live UI updates in real time.\n"
   "3. When an ETAF target app is NOT open, `(require 'pkg)` first, then call its global capture helper or create a headless session (`pkg-create` ... `pkg-destroy` / `pkg-dispose`).\n"
   "4. When a buffer is backed by a non-text view, external process, or database (for example `:buffer-size` is `0` or `:app` is nil), inspect its `:package` first and query/drive that buffer using the package's own public functions inside `(with-current-buffer BUFFER ...)` rather than `(buffer-string)`.\n"
   "5. NEVER call interactive minibuffer prompts (`read-string`, `read-from-minibuffer`, `completing-read`, `y-or-n-p`) and NEVER call `sleep-for` or `sit-for` inside `eval`. Whenever an inspected public API delivers its result via a `CALLBACK` argument, use `\"op\": \"eval_async\"`.\n"
   "6. Keep `\"preserve_window\": true` for background data/query/capture tasks so the user's active window and cursor are never hijacked; set `\"preserve_window\": false` WHENEVER the user explicitly asks to OPEN, SHOW, or SWITCH TO an application or buffer on screen.\n"
   "7. Batch related synchronous mutations into ONE `(progn ...)` eval step with `\"final\": true` once you have inspected the needed public APIs. Never inspect undocumented internal struct/plist fields.\n\n"
   "RESPONSE PROTOCOL — Reply with ONE strict JSON object (no markdown outside JSON):\n"
   "- To inspect Public API docs and function signatures of ANY Emacs or ETAF package:\n"
   "  {\"op\": \"inspect\", \"stage\": \"查阅公开接口\", \"packages\": [\"<package>\"]}\n"
   "- To run a synchronous Elisp step:\n"
   "  {\"op\": \"eval\", \"stage\": \"执行数据操作\", \"preserve_window\": true, \"final\": true, \"summary\": \"已完成操作摘要\", \"code\": \"(progn ...)\"}\n"
   "- To run an asynchronous callback-based Elisp step (`code` MUST evaluate to `(lambda (resolve &optional reject) ...)` and pass `resolve` directly as the callback — `resolve` accepts any number of callback arguments `(&rest results)`):\n"
   "  {\"op\": \"eval_async\", \"stage\": \"异步读取回调数据\", \"code\": \"(lambda (resolve) ...)\"}\n"
   "- To finish (for user questions, put the full clear answer in `\"answer\"` and a short headline in `\"summary\"`):\n"
   "  {\"op\": \"done\", \"summary\": \"简明结论标题\", \"answer\": \"完整回答内容\"}\n"))

(defun etaf-agent--copy-task (task)
  "Return a detached copy of TASK plist."
  (when task
    (let ((copy (copy-sequence task)))
      (when-let* ((steps (plist-get copy :steps)))
        (setq copy (plist-put copy :steps (mapcar #'copy-sequence steps))))
      copy)))

(defun etaf-agent--raw-tasks ()
  "Read current raw task list untracked."
  (etaf-untracked (etaf-value etaf-agent--tasks-ref)))

(defun etaf-agent--merge-superchat-tasks (sc-tasks)
  "Merge normalized Superchat SC-TASKS with any standalone tasks."
  (let* ((local (seq-filter (lambda (x) (not (eq (plist-get x :backend) 'superchat)))
                            (etaf-agent--raw-tasks)))
         (merged (append sc-tasks local)))
    (etaf-batch
      (etaf-set-value etaf-agent--tasks-ref merged)
      (when (and merged (null (etaf-untracked (etaf-value etaf-agent--selected-ref))))
        (etaf-set-value etaf-agent--selected-ref (plist-get (car merged) :id))))
    (etaf-agent--sync-mode-line)))

(defun etaf-agent--sync-mode-line ()
  "Refresh `etaf-agent-mode-line-string' from active and waiting counts."
  (let* ((tasks (etaf-agent--raw-tasks))
         (running (cl-count-if (lambda (x) (eq (plist-get x :status) 'running)) tasks))
         (queued (cl-count-if (lambda (x) (eq (plist-get x :status) 'queued)) tasks))
         (waiting (cl-count-if (lambda (x) (eq (plist-get x :status) 'waiting)) tasks))
         (active (+ running queued waiting)))
    (setq etaf-agent-mode-line-string
          (cond
           ((> waiting 0)
            (if (> (+ running queued) 0)
                (format " [✦ %d · %d 待批]" (+ running queued) waiting)
              (format " [✦ %d 待批]" waiting)))
           ((> active 0)
            (if (> queued 0)
                (format " [✦ %d+%d]" running queued)
              (format " [✦ %d]" running)))
           (t "")))
    (force-mode-line-update t)))

(defun etaf-agent--publish-activity (task)
  "Publish or remove ETAF live activity corresponding to TASK."
  (let* ((id (plist-get task :id))
         (act-id (cons 'etaf-agent id))
         (st (plist-get task :status)))
    (if (memq st '(queued running waiting))
        (etaf-activity-publish
         act-id
         (list :app 'etaf-agent
               :kind 'task
               :state (if (eq st 'waiting) 'paused 'active)
               :tone (if (eq st 'waiting) 'warning 'info)
               :priority (pcase st ('waiting 90) ('running 75) (_ 60))
               :title (format "#%d %s" id
                              (or (etaf-agent--truncate (plist-get task :prompt) 44)
                                  "Agent Task"))
               :subtitle (or (plist-get task :stage)
                             (pcase st
                               ('waiting "待确认高危操作")
                               ('queued "排队等待中")
                               (_ "执行中")))
               :compact (format "✦ #%d %s" id (or (plist-get task :stage) "运行中"))
               :actions (list (list :id 'cancel
                                    :label "Cancel"
                                    :fn (lambda () (etaf-agent-cancel id))))))
      (etaf-activity-remove act-id))))

(defun etaf-agent--update-task (id updater)
  "Replace task ID with `(FUNCALL UPDATER OLD-TASK)' reactively."
  (let* ((old-list (etaf-agent--raw-tasks))
         (updated-task nil)
         (new-list
          (mapcar (lambda (t-item)
                    (if (eql (plist-get t-item :id) id)
                        (let ((next (funcall updater (copy-sequence t-item))))
                          (setq updated-task next)
                          next)
                      t-item))
                  old-list)))
    (when updated-task
      (etaf-set-value etaf-agent--tasks-ref new-list)
      (etaf-agent--publish-activity updated-task)
      (etaf-agent--sync-mode-line)
      (when (and (functionp etaf-agent--toast-task-fn)
                 (memq (plist-get updated-task :status) '(queued running waiting)))
        (funcall etaf-agent--toast-task-fn 'updated updated-task)))
    updated-task))

(defun etaf-agent--append-step (id kind detail &optional extra)
  "Append step telemetry record `(KIND DETAIL EXTRA)' onto task ID."
  (etaf-agent--update-task
   id
   (lambda (task)
     (let* ((prev (plist-get task :steps))
            (entry (append (list :kind kind
                                 :detail detail
                                 :at (format-time-string "%H:%M:%S"))
                           extra)))
       (plist-put task :steps (append prev (list entry)))))))

(defun etaf-agent--finish-task (id status summary &optional err-msg answer)
  "Settle task ID into terminal STATUS (`done', `error', `cancelled')."
  (remhash id etaf-agent--cancels)
  (let ((done-task
         (etaf-agent--update-task
          id
          (lambda (task)
            (let* ((t0 (or (plist-get task :started-float)
                           (plist-get task :created-float)
                           (float-time)))
                   (elapsed (* 1000.0 (- (float-time) t0))))
              (setq task (plist-put task :status status))
              (setq task (plist-put task :stage
                                    (pcase status
                                      ('done "已完成")
                                      ('cancelled "已取消")
                                      (_ "执行失败"))))
              (setq task (plist-put task :summary summary))
              (setq task (plist-put task :answer answer))
              (setq task (plist-put task :error err-msg))
              (setq task (plist-put task :finished-at (format-time-string "%H:%M:%S")))
              (setq task (plist-put task :elapsed-ms elapsed))
              task)))))
    (when done-task
      (when (functionp etaf-agent--toast-task-fn)
        (funcall etaf-agent--toast-task-fn status done-task))
      (pcase status
        ('done
         (let ((has-ans (and (stringp answer) (not (string-empty-p answer)))))
           (etaf-notify (format "✓ #%d %s" id (or summary "任务已完成"))
                        :id (cons 'etaf-agent-done id)
                        :app 'etaf-agent
                        :detail (or (and has-ans answer)
                                    (plist-get done-task :prompt))
                        :variant 'success
                        :ttl (if has-ans
                                 (max 12.0 etaf-agent-notify-ttl)
                               etaf-agent-notify-ttl))))
        ('error
         (etaf-notify (format "✕ #%d 任务失败：%s" id (or err-msg "未知错误"))
                      :id (cons 'etaf-agent-err id)
                      :app 'etaf-agent
                      :detail (plist-get done-task :prompt)
                      :variant 'danger
                      :ttl (max 6.0 etaf-agent-notify-ttl)))))
    (etaf-agent--pump)))

(defun etaf-agent--do-inspect (id messages step-num reply-text cmd)
  "Handle an `inspect' operation CMD for task ID."
  (let* ((pkgs (plist-get cmd :packages))
         (pkg-list (cond ((listp pkgs) pkgs)
                         ((stringp pkgs) (list pkgs))
                         (t nil)))
         (docs
          (mapcar (lambda (p)
                    (format "=== PACKAGE %s ===\n%s"
                            p (or (etaf-agent-package-api p)
                                  "(package Commentary not found)")))
                  pkg-list))
         (joined (string-join docs "\n\n")))
    (etaf-agent--append-step
     id 'inspect
     (format "查阅公开 API: %s"
             (mapconcat (lambda (x) (format "%s" x)) pkg-list ", ")))
    (etaf-agent--run-turn
     id
     (append messages
             (list (list :role "assistant" :content reply-text)
                   (list :role "user" :content joined)))
     (1+ step-num))))

(defun etaf-agent--do-eval (id messages step-num reply-text cmd)
  "Handle an `eval' operation CMD for task ID."
  (let* ((code (or (plist-get cmd :code) ""))
         (stage (plist-get cmd :stage))
         (preserve (not (eq (plist-get cmd :preserve_window) :false)))
         (final-p (and (plist-get cmd :final)
                       (not (eq (plist-get cmd :final) :false))))
         (summary (plist-get cmd :summary))
         (answer (plist-get cmd :answer))
         (origin-buf (plist-get (etaf-agent-task id) :origin-buffer))
         (outcome (etaf-agent--safe-eval code preserve origin-buf))
         (ok (plist-get outcome :ok))
         (eval-ms (plist-get outcome :eval-ms)))
    (etaf-agent--append-step
     id 'eval
     (or stage "执行 Elisp")
     (list :code (etaf-agent--truncate code 1200)
           :ok ok
           :eval-ms eval-ms
           :output (if ok (plist-get outcome :printed) (plist-get outcome :error))))
    (etaf-agent--update-task
     id (lambda (t-item) (plist-put t-item :last-code code)))
    (if (and ok final-p)
        (etaf-agent--finish-task
         id 'done
         (or (and (stringp summary) (not (string-empty-p summary)) summary)
             (plist-get outcome :printed)
             "执行完成")
         nil answer)
      (let ((feedback
             (if ok
                 (format "EVAL_OK (%.2f ms): %s"
                         eval-ms (or (plist-get outcome :printed) "nil"))
               (format "EVAL_ERROR: %s\nFix the Elisp using only declared public functions and retry."
                       (plist-get outcome :error)))))
        (etaf-agent--run-turn
         id
         (append messages
                 (list (list :role "assistant" :content reply-text)
                       (list :role "user" :content feedback)))
         (1+ step-num))))))

(defun etaf-agent--do-eval-async (id messages step-num reply-text cmd)
  "Handle an asynchronous `eval_async' operation CMD for task ID."
  (let* ((code (or (plist-get cmd :code) ""))
         (stage (plist-get cmd :stage))
         (preserve (not (eq (plist-get cmd :preserve_window) :false)))
         (final-p (and (plist-get cmd :final)
                       (not (eq (plist-get cmd :final) :false))))
         (summary (plist-get cmd :summary))
         (answer (plist-get cmd :answer))
         (origin-buf (plist-get (etaf-agent-task id) :origin-buffer))
         (cancel-fn nil))
    (setq cancel-fn
          (etaf-agent--safe-eval-async
           code preserve etaf-agent-async-eval-timeout
           (lambda (outcome)
             (remhash id etaf-agent--cancels)
             (let ((cur (etaf-agent-task id)))
               (when (and cur (eq (plist-get cur :status) 'running))
                 (let ((ok (plist-get outcome :ok))
                       (eval-ms (plist-get outcome :eval-ms)))
                   (etaf-agent--append-step
                    id 'eval_async
                    (or stage "异步读取回调")
                    (list :code (etaf-agent--truncate code 1200)
                          :ok ok
                          :eval-ms eval-ms
                          :output (if ok (plist-get outcome :printed)
                                    (plist-get outcome :error))))
                   (etaf-agent--update-task
                    id (lambda (t-item) (plist-put t-item :last-code code)))
                   (if (and ok final-p)
                       (etaf-agent--finish-task
                        id 'done
                        (or (and (stringp summary)
                                 (not (string-empty-p summary)) summary)
                            (plist-get outcome :printed)
                            "执行完成")
                        nil answer)
                     (let ((feedback
                            (if ok
                                (format "ASYNC_OK (%.2f ms): %s"
                                        eval-ms (or (plist-get outcome :printed) "nil"))
                              (format "ASYNC_ERROR: %s"
                                      (plist-get outcome :error)))))
                       (etaf-agent--run-turn
                        id
                        (append messages
                                (list (list :role "assistant" :content reply-text)
                                      (list :role "user" :content feedback)))
                        (1+ step-num))))))))
           origin-buf))
    (when (and (functionp cancel-fn)
               (eq 'running (plist-get (etaf-agent-task id) :status)))
      (puthash id cancel-fn etaf-agent--cancels))))

(defun etaf-agent--handle-reply (id messages step-num reply-text)
  "Process one model JSON REPLY-TEXT for task ID at STEP-NUM."
  (let ((cur (etaf-agent-task id)))
    (when (and cur (eq (plist-get cur :status) 'running))
      (let ((cmd (etaf-agent--extract-json-object reply-text)))
        (if (not (and (listp cmd) (stringp (plist-get cmd :op))))
            (etaf-agent--finish-task
             id 'error nil
             (format "Invalid JSON command from model: %s"
                     (or (etaf-agent--truncate reply-text 180) "empty")))
          (let ((op (plist-get cmd :op))
                (stage (plist-get cmd :stage)))
            (when (and (stringp stage) (not (string-empty-p stage)))
              (etaf-agent--update-task
               id (lambda (t-item) (plist-put t-item :stage stage))))
            (cond
             ((equal op "inspect")
              (etaf-agent--do-inspect id messages step-num reply-text cmd))
             ((equal op "eval")
              (etaf-agent--do-eval id messages step-num reply-text cmd))
             ((equal op "eval_async")
              (etaf-agent--do-eval-async id messages step-num reply-text cmd))
             ((equal op "done")
              (etaf-agent--finish-task
               id 'done
               (or (plist-get cmd :summary) "任务已完成")
               nil
               (plist-get cmd :answer)))
             (t
              (etaf-agent--finish-task
               id 'error nil (format "Unsupported agent op: %s" op))))))))))

(defun etaf-agent--run-turn (id messages step-num)
  "Execute turn STEP-NUM of task ID with conversation MESSAGES."
  (let ((cur (etaf-agent-task id)))
    (when (and cur (eq (plist-get cur :status) 'running))
      (if (> step-num etaf-agent-max-steps)
          (etaf-agent--finish-task
           id 'error nil
           (format "Exceeded maximum agent steps (%d)" etaf-agent-max-steps))
        (let ((cancel-fn
               (etaf-agent--request
                messages
                (lambda (reply-text)
                  (remhash id etaf-agent--cancels)
                  (etaf-agent--handle-reply id messages step-num reply-text))
                (lambda (err-str)
                  (remhash id etaf-agent--cancels)
                  (etaf-agent--finish-task id 'error nil err-str)))))
          (when (functionp cancel-fn)
            (puthash id cancel-fn etaf-agent--cancels)))))))

(defun etaf-agent--start-task (task)
  "Transition queued TASK into `running' and dispatch its first async turn."
  (let* ((id (plist-get task :id))
         (prompt (plist-get task :prompt))
         (ctx (plist-get task :context))
         (user-msg
          (format "USER_INSTRUCTION:\n%s\n\nT0_CONTEXT_SNAPSHOT:\n%s"
                  prompt (etaf-agent--safe-prin1 ctx 12000 7 60)))
         (messages
          (list (list :role "system" :content (etaf-agent--system-prompt))
                (list :role "user" :content user-msg))))
    (etaf-agent--update-task
     id
     (lambda (t-item)
       (setq t-item (plist-put t-item :status 'running))
       (setq t-item (plist-put t-item :stage "推理规划中"))
       (setq t-item (plist-put t-item :started-float (float-time)))
       t-item))
    (etaf-agent--append-step id 'start "启动后台推理与现场绑定")
    (etaf-agent--run-turn id messages 1)))

(defun etaf-agent--pump ()
  "Start queued tasks in FIFO order up to `etaf-agent-max-concurrency'."
  (let* ((tasks (etaf-agent--raw-tasks))
         (running (cl-count-if (lambda (x) (eq (plist-get x :status) 'running)) tasks))
         (slots (max 0 (- (max 1 etaf-agent-max-concurrency) running))))
    (when (> slots 0)
      (let* ((queued (nreverse (seq-filter (lambda (x) (eq (plist-get x :status) 'queued))
                                           tasks)))
             (to-run (seq-take queued slots)))
        (dolist (t-item to-run)
          (etaf-agent--start-task t-item))))))

;;;###autoload
(defun etaf-agent-submit (prompt &optional context)
  "Enqueue natural-language PROMPT asynchronously with `T=0' CONTEXT.
Delegates to `superchat-dispatch' when Superchat is active, or falls back to
the standalone scheduler in offline batch environments."
  (let ((trimmed (string-trim (or prompt ""))))
    (when (string-empty-p trimmed)
      (signal 'etaf-agent-error '("Agent prompt must be a nonempty string")))
    (if (and (null etaf-agent-backend-function)
             (functionp etaf-agent--dispatch-delegate)
             (funcall etaf-agent--dispatch-delegate trimmed context))
        (etaf-untracked (etaf-value etaf-agent--selected-ref))
      (let* ((ctx (or context (etaf-agent-capture-context)))
             (origin (plist-get ctx :origin))
             (app (plist-get origin :app))
             (pkg (plist-get origin :package))
             (id (setq etaf-agent--counter (1+ etaf-agent--counter)))
             (task (list :id id
                         :prompt trimmed
                         :status 'queued
                         :stage "排队中"
                         :origin-buffer (plist-get origin :buffer)
                         :origin-app app
                         :targets (delq nil (list (or app pkg)))
                         :created-at (format-time-string "%H:%M:%S")
                         :created-float (float-time)
                         :context ctx
                         :steps nil)))
        (etaf-batch
          (etaf-set-value etaf-agent--tasks-ref
                          (cons task (etaf-agent--raw-tasks)))
          (when (null (etaf-untracked (etaf-value etaf-agent--selected-ref)))
            (etaf-set-value etaf-agent--selected-ref id)))
        (etaf-agent--publish-activity task)
        (etaf-agent--sync-mode-line)
        (when (functionp etaf-agent--toast-task-fn)
          (funcall etaf-agent--toast-task-fn 'queued task))
        (etaf-agent--pump)
        id))))

;;;###autoload
(defun etaf-agent-tasks (&optional status)
  "Return detached task plists (newest first), optionally filtered by STATUS.
STATUS is nil/`all', `active' (`queued', `running', `waiting'), `queued',
`running', `waiting', `done', `error', or `cancelled'."
  (let* ((all (etaf-agent--raw-tasks))
         (filtered
          (cond
           ((or (null status) (eq status 'all)) all)
           ((eq status 'active)
            (seq-filter (lambda (x) (memq (plist-get x :status) '(queued running waiting))) all))
           ((eq status 'error)
            (seq-filter (lambda (x) (memq (plist-get x :status) '(error waiting cancelled))) all))
           (t
            (seq-filter (lambda (x) (eq (plist-get x :status) status)) all)))))
    (mapcar (lambda (x)
              (let ((c (etaf-agent--copy-task x)))
                (plist-put c :context nil)))
            filtered)))

;;;###autoload
(defun etaf-agent-task (id)
  "Return detached task plist for integer ID, or nil when absent."
  (when-let* ((found (cl-find-if (lambda (x) (eql (plist-get x :id) id))
                                 (etaf-agent--raw-tasks))))
    (let ((c (etaf-agent--copy-task found)))
      (plist-put c :context nil))))

;;;###autoload
(defun etaf-agent-status ()
  "Return aggregate task counts and mode-line string as a detached plist."
  (let* ((tasks (etaf-agent--raw-tasks))
         (running (cl-count-if (lambda (x) (eq (plist-get x :status) 'running)) tasks))
         (queued (cl-count-if (lambda (x) (eq (plist-get x :status) 'queued)) tasks))
         (waiting (cl-count-if (lambda (x) (eq (plist-get x :status) 'waiting)) tasks))
         (done (cl-count-if (lambda (x) (eq (plist-get x :status) 'done)) tasks))
         (err (cl-count-if (lambda (x) (eq (plist-get x :status) 'error)) tasks))
         (cancelled (cl-count-if (lambda (x) (eq (plist-get x :status) 'cancelled)) tasks)))
    (list :running running
          :queued queued
          :waiting waiting
          :active (+ running queued waiting)
          :done done
          :error err
          :cancelled cancelled
          :total (length tasks)
          :mode-line etaf-agent-mode-line-string)))

;;;###autoload
(defun etaf-agent-cancel (id)
  "Cancel queued, waiting, or running task ID and return non-nil when cancelled."
  (let ((found (cl-find-if (lambda (x) (eql (plist-get x :id) id))
                           (etaf-agent--raw-tasks))))
    (when (and found (memq (plist-get found :status) '(queued running waiting)))
      (if (and (eq (plist-get found :backend) 'superchat)
               (functionp etaf-agent--cancel-delegate))
          (funcall etaf-agent--cancel-delegate id)
        (when-let* ((cancel-fn (gethash id etaf-agent--cancels)))
          (remhash id etaf-agent--cancels)
          (funcall cancel-fn))
        (etaf-agent--append-step id 'cancel "用户取消任务")
        (etaf-agent--finish-task id 'cancelled "已取消")
        t))))

;;;###autoload
(defun etaf-agent-cancel-all ()
  "Cancel all queued, waiting, and running tasks and return the cancelled count."
  (interactive)
  (let ((count 0))
    (dolist (task (copy-sequence (etaf-agent--raw-tasks)) count)
      (when (memq (plist-get task :status) '(queued running waiting))
        (when (etaf-agent-cancel (plist-get task :id))
          (setq count (1+ count)))))))

;;;###autoload
(defun etaf-agent-clear (&optional include-all)
  "Remove finished tasks and return the remaining task count.
With INCLUDE-ALL non-nil, cancel active tasks first and clear every record."
  (interactive "P")
  (when include-all
    (etaf-agent-cancel-all))
  (when (functionp etaf-agent--clear-delegate)
    (funcall etaf-agent--clear-delegate include-all))
  (let ((kept (if include-all
                  nil
                (seq-filter (lambda (x)
                              (memq (plist-get x :status) '(queued running waiting)))
                            (etaf-agent--raw-tasks)))))
    (etaf-batch
      (etaf-set-value etaf-agent--tasks-ref kept)
      (etaf-set-value etaf-agent--selected-ref
                      (and kept (plist-get (car kept) :id))))
    (etaf-agent--sync-mode-line)
    (when (functionp etaf-agent--toast-task-fn)
      (funcall etaf-agent--toast-task-fn 'cleared nil))
    (length kept)))

;;;###autoload
(defun etaf-agent-set-filter (scope)
  "Set read-only monitor lens SCOPE (`all', `active', `done', `error')."
  (unless (memq scope '(all active done error))
    (signal 'etaf-agent-error (list "Unsupported filter scope" scope)))
  (etaf-set-value etaf-agent--filter-ref scope)
  (let* ((visible (etaf-agent-tasks scope))
         (sel (etaf-untracked (etaf-value etaf-agent--selected-ref))))
    (unless (cl-find-if (lambda (x) (eql (plist-get x :id) sel)) visible)
      (etaf-set-value etaf-agent--selected-ref
                      (and visible (plist-get (car visible) :id)))))
  scope)

;;;###autoload
(defun etaf-agent-select-task (id)
  "Select integer task ID in the read-only monitor detail pane."
  (unless (etaf-agent-task id)
    (signal 'etaf-agent-error (list "Unknown task ID" id)))
  (etaf-set-value etaf-agent--selected-ref id))

;;;###autoload
(defun etaf-agent-move-selection (delta)
  "Move read-only monitor selection by DELTA rows and return selected task ID."
  (let* ((scope (etaf-untracked (etaf-value etaf-agent--filter-ref)))
         (visible (etaf-agent-tasks scope))
         (len (length visible)))
    (when (> len 0)
      (let* ((cur (etaf-untracked (etaf-value etaf-agent--selected-ref)))
             (idx (or (cl-position-if (lambda (x) (eql (plist-get x :id) cur))
                                      visible)
                      0))
             (next-idx (max 0 (min (1- len) (+ idx delta))))
             (next-id (plist-get (nth next-idx visible) :id)))
        (etaf-set-value etaf-agent--selected-ref next-id)
        next-id))))

(provide 'etaf-agent-scheduler)
;;; etaf-agent-scheduler.el ends here
