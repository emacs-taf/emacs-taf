;;; etaf-process.el --- Run-to-completion subprocesses -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Applications reach their backends through command-line programs that run
;; once per request and reply on stdout.  This module owns the plumbing those
;; clients otherwise repeat: separate stdout and stderr streams, a complete
;; read of both after exit, an optional timeout, cancellation, and a single
;; settlement that reports one result plist.
;;
;; An exited process can still have output in flight, because stderr is a
;; pipe process of its own and the exit event can arrive before the data.
;; Settlement drains both streams with a zero timeout: the exit means the
;; writer finished, so its bytes are already in the kernel buffers, and a
;; zero timeout reads them without waiting (a timeout-less wait from a
;; sentinel prints "Blocking call to accept-process-output with quit
;; inhibited").  Draining can run timers, so settlement rechecks whether a
;; timeout or a cancellation already finished the job.  The stderr pipe gets
;; an ignoring sentinel, which keeps Emacs's "Process ... finished" line out
;; of the captured text.
;;
;; Protocols stay with their clients: what an exit code, a JSON field or a
;; stderr line means is decided by the caller that reads the result.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)

(declare-function w32-short-file-name "w32fns.c" (filename))

(cl-defstruct (etaf-process--job (:constructor etaf-process--job-create)
                                 (:copier nil))
  "One run-to-completion subprocess and its pending settlement."
  name process timer deferred stdout stderr callback output settled)

(defvar etaf-process--w32-python-cache 'unset
  "Cached verified Windows Python executable for wide-character launching.")

(defun etaf-process--w32-encodable-p (str cs)
  "Return non-nil when STR round-trips losslessly through coding system CS."
  (or (not (stringp str))
      (null cs)
      (string-match-p "\\`[\000-\177]*\\'" str)
      (equal str (decode-coding-string (encode-coding-string str cs) cs))))

(defun etaf-process--ascii-json-string (str)
  "Encode STR as a pure-ASCII JSON string literal using `\\uXXXX' escapes."
  (let ((out (list "\"")))
    (dotimes (i (length str))
      (let ((ch (aref str i)))
        (push (cond
               ((= ch ?\") "\\\"")
               ((= ch ?\\) "\\\\")
               ((= ch ?\n) "\\n")
               ((= ch ?\r) "\\r")
               ((= ch ?\t) "\\t")
               ((and (>= ch #x20) (<= ch #x7e)) (char-to-string ch))
               ((<= ch #xffff) (format "\\u%04x" ch))
               (t (let ((u (- ch #x10000)))
                    (format "\\u%04x\\u%04x"
                            (+ #xd800 (ash u -10))
                            (+ #xdc00 (logand u #x3ff))))))
              out)))
    (push "\"" out)
    (apply #'concat (nreverse out))))

(defun etaf-process--ascii-json-array (strings)
  "Encode list of STRINGS as a pure-ASCII JSON array."
  (concat "[" (mapconcat #'etaf-process--ascii-json-string strings ",") "]"))

(defun etaf-process--w32-python-program ()
  "Return a verified Windows Python executable, ignoring Store alias stubs."
  (when (eq etaf-process--w32-python-cache 'unset)
    (setq etaf-process--w32-python-cache
          (cl-some
           (lambda (name)
             (let ((bin (executable-find name)))
               (and (stringp bin)
                    (not (string-match-p "[/\\]WindowsApps[/\\]" bin))
                    (> (or (file-attribute-size (file-attributes bin)) 0) 0)
                    (etaf-process--w32-encodable-p
                     bin (or locale-coding-system 'undecided))
                    bin)))
           '("python3" "python"))))
  etaf-process--w32-python-cache)

(defun etaf-process--w32-wide-command (command)
  "Wrap COMMAND in a pure-ASCII wide-character `CreateProcessW' launcher."
  (let* ((prog (car command))
         (resolved-prog (or (and (file-name-absolute-p prog)
                                 (file-executable-p prog)
                                 prog)
                            (executable-find prog)
                            prog))
         (resolved (cons resolved-prog (cdr command)))
         (py (etaf-process--w32-python-program)))
    (if py
        (list py "-c"
              (concat "import ctypes,json,subprocess,sys\n"
                      "try:\n"
                      " k=ctypes.windll.kernel32;k.CreateJobObjectW.restype=ctypes.c_void_p;"
                      "k.GetCurrentProcess.restype=ctypes.c_void_p;j=k.CreateJobObjectW(None,None);"
                      "b=(ctypes.c_uint64*18)();b[2]=0x2000;"
                      "k.SetInformationJobObject(ctypes.c_void_p(j),9,ctypes.byref(b),ctypes.sizeof(b));"
                      "k.AssignProcessToJobObject(ctypes.c_void_p(j),ctypes.c_void_p(k.GetCurrentProcess()))\n"
                      "except Exception:\n pass\n"
                      "sys.exit(subprocess.call(json.loads(sys.argv[1])))")
              (etaf-process--ascii-json-array resolved))
      (let* ((ps (or (executable-find "pwsh")
                     (executable-find "powershell")
                     (expand-file-name
                      "System32/WindowsPowerShell/v1.0/powershell.exe"
                      (or (getenv "SystemRoot") "C:/Windows"))))
             (quote-ps (lambda (s)
                         (concat "'"
                                 (replace-regexp-in-string "'" "''" s t t)
                                 "'")))
             (script (concat
                      "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8;"
                      "& " (funcall quote-ps (car resolved))
                      (mapconcat (lambda (a)
                                   (concat " " (funcall quote-ps a)))
                                 (cdr resolved) "")
                      ";exit $LASTEXITCODE"))
             (b64 (base64-encode-string
                   (encode-coding-string script 'utf-16le) t)))
        (list ps "-NoProfile" "-NonInteractive" "-EncodedCommand" b64)))))

(defun etaf-process--w32-prepare-command (command)
  "Prepare COMMAND list for Windows `CreateProcess' narrow codepage limits."
  (if (not (and (eq system-type 'windows-nt)
                (consp command)
                (cl-every #'stringp command)))
      command
    (let* ((cs (or locale-coding-system 'undecided))
           (mapped
            (mapcar
             (lambda (arg)
               (if (or (etaf-process--w32-encodable-p arg cs)
                       (not (fboundp 'w32-short-file-name))
                       (string-empty-p arg)
                       (not (file-exists-p arg)))
                   arg
                 (let ((short (w32-short-file-name arg)))
                   (if (and (stringp short)
                            (etaf-process--w32-encodable-p short cs)
                            (file-exists-p short))
                       short
                     arg))))
             command)))
      (if (cl-every (lambda (arg) (etaf-process--w32-encodable-p arg cs))
                    mapped)
          mapped
        (let ((prog (car command)))
          (if (or (and (file-name-absolute-p prog) (file-executable-p prog))
                  (executable-find prog))
              (etaf-process--w32-wide-command command)
            mapped))))))

;;;###autoload
(defun etaf-process-make (&rest args)
  "Create an asynchronous subprocess like `make-process' with Unicode ARGS.
On Windows, encodes `:command' arguments for the active system codepage
\(resolving 8.3 short paths or a wide-character launcher for characters
outside `locale-coding-system') while preserving `:coding' on the returned
process and its `:stderr' pipe."
  (if (not (eq system-type 'windows-nt))
      (apply #'make-process args)
    (let* ((cmd (etaf-process--w32-prepare-command (plist-get args :command)))
           (has-coding (plist-member args :coding))
           (raw-coding (if has-coding
                           (plist-get args :coding)
                         default-process-coding-system))
           (decode-cs (if (consp raw-coding) (car raw-coding) raw-coding))
           (encode-cs (if (consp raw-coding) (cdr raw-coding) raw-coding))
           (spawn-cs (cons decode-cs (or locale-coding-system encode-cs)))
           (spawn-args (plist-put
                        (plist-put (copy-sequence args) :command cmd)
                        :coding spawn-cs))
           (proc (apply #'make-process spawn-args)))
      (when (processp proc)
        (set-process-coding-system proc decode-cs encode-cs))
      (when-let* ((stderr-buf (plist-get args :stderr))
                  (err-proc (and (bufferp stderr-buf)
                                 (get-buffer-process stderr-buf))))
        (when (processp err-proc)
          (set-process-coding-system err-proc decode-cs encode-cs)))
      proc)))

;;;###autoload
(defun etaf-process-call (program &optional infile destination display &rest args)
  "Call PROGRAM synchronously like `call-process' with Unicode ARGS.
On Windows, encodes command-line arguments for `locale-coding-system' (or
dispatches through a wide-character launcher when needed) while preserving
`coding-system-for-read' for process output."
  (if (not (eq system-type 'windows-nt))
      (apply #'call-process program infile destination display args)
    (let* ((cmd (etaf-process--w32-prepare-command (cons program args)))
           (read-cs (or coding-system-for-read
                        (car default-process-coding-system)
                        'utf-8))
           (coding-system-for-read read-cs)
           (coding-system-for-write
            (or locale-coding-system coding-system-for-write)))
      (apply #'call-process (car cmd) infile destination display (cdr cmd)))))

(defun etaf-process--kill-streams (job)
  "Delete any live stderr pipe and kill JOB's stream buffers."
  (dolist (buffer (list (etaf-process--job-stderr job)
                        (etaf-process--job-stdout job)))
    (when (buffer-live-p buffer)
      (when-let* ((pipe (get-buffer-process buffer)))
        (when (process-live-p pipe)
          (delete-process pipe)))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer)))))

(defun etaf-process--text (buffer)
  "Return BUFFER's text, or an empty string when it is gone."
  (if (buffer-live-p buffer)
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max)))
    ""))

(defun etaf-process--decode (text output)
  "Decode TEXT as the OUTPUT kind `string' or `json'."
  (if (eq output 'json)
      (let ((trimmed (string-trim text)))
        (unless (string-empty-p trimmed)
          (condition-case nil
              (json-parse-string trimmed
                                 :object-type 'plist
                                 :array-type 'list
                                 :null-object nil
                                 :false-object :false)
            (json-error nil))))
    text))

(defun etaf-process--invoke-callback (job result)
  "Run JOB's callback with RESULT, deferring out of render/tracking passes."
  (if (or (etaf-render-phase-p)
          (etaf-reactive-tracking-p))
      (unless (etaf-process--job-deferred job)
        (setf (etaf-process--job-deferred job)
              (run-at-time 0 nil
                           (lambda ()
                             (setf (etaf-process--job-deferred job) nil)
                             (etaf-process--invoke-callback job result)))))
    (when-let* ((callback (etaf-process--job-callback job)))
      (setf (etaf-process--job-callback job) nil)
      (funcall callback result))))

(defun etaf-process--deliver (job result)
  "Settle JOB with RESULT and run its callback, at most once.
When an asynchronous process sentinel or timer fires re-entrantly during an
active ETAF render or reactive tracking pass, settle JOB and cancel its
timeout immediately, then defer CALLBACK to the next event-loop turn."
  (unless (etaf-process--job-settled job)
    (setf (etaf-process--job-settled job) t)
    (when-let* ((timer (etaf-process--job-timer job)))
      (cancel-timer timer)
      (setf (etaf-process--job-timer job) nil))
    (when-let* ((deferred (etaf-process--job-deferred job)))
      (cancel-timer deferred)
      (setf (etaf-process--job-deferred job) nil))
    (etaf-process--invoke-callback job result)))

(defun etaf-process--settle (job process)
  "Read the result of exited PROCESS and settle JOB."
  (let ((stderr (etaf-process--job-stderr job)))
    (unless (etaf-process--job-settled job)
      (while (accept-process-output process 0))
      (let ((pipe (and (buffer-live-p stderr) (get-buffer-process stderr))))
        (while (and pipe (accept-process-output pipe 0)))))
    (let ((output (etaf-process--text (etaf-process--job-stdout job)))
          (errors (etaf-process--text stderr)))
      (etaf-process--kill-streams job)
      ;; Draining may have run the timeout, which already settled the job.
      (etaf-process--deliver
       job (list :status (process-status process)
                 :exit (process-exit-status process)
                 :output (etaf-process--decode output (etaf-process--job-output job))
                 :stderr errors)))))

(defun etaf-process--expire (job timeout)
  "Settle JOB as timed out after TIMEOUT seconds and stop its process."
  (unless (etaf-process--job-settled job)
    (let ((process (etaf-process--job-process job))
          (stderr-text (etaf-process--text (etaf-process--job-stderr job))))
      (when (processp process)
        (set-process-sentinel process nil)
        (when (process-live-p process)
          (delete-process process)))
      (etaf-process--kill-streams job)
      (etaf-process--deliver
       job (list :status 'timeout
                 :message (format "%s timed out after %ss"
                                  (etaf-process--job-name job) timeout)
                 :stderr stderr-text)))))

;;;###autoload
(cl-defun etaf-process-run (command &key callback timeout environment directory
                                    (output 'string) (coding 'utf-8-unix) name
                                    input detached)
  "Run COMMAND, a list of a program and its arguments, and return a job.
CALLBACK receives one result plist when the job settles, never before this
function returns and never after `etaf-process-cancel':
  :status  `exit', `signal', `timeout' or `failed' (the program did not start)
  :exit    the exit code or signal number, for `exit' and `signal'
  :output  stdout as a string, or with OUTPUT `json' its parsed value
           (objects as plists, arrays as lists, null as nil, false as
           :false), nil when it is empty or not valid JSON
  :stderr  the complete standard error text
  :message a description, for `timeout' and `failed'.
TIMEOUT, in seconds, stops the process and settles the job as `timeout'.
ENVIRONMENT is a list of \"NAME=VALUE\" strings that override
`process-environment'; DIRECTORY is the working directory.  CODING decodes
both streams.  NAME labels the process, by default after the program.
INPUT, when non-nil, is a string written to stdin followed by EOF.  Unless
DETACHED is non-nil, an active `etaf-effect-scope' cancels the job on disposal."
  (unless (and (consp command) (cl-every #'stringp command))
    (signal 'wrong-type-argument (list 'list-of-strings command)))
  (unless (memq output '(string json))
    (signal 'wrong-type-argument (list '(member string json) output)))
  (unless (or (null timeout) (and (numberp timeout) (> timeout 0)))
    (signal 'wrong-type-argument (list '(or null (number > 0)) timeout)))
  (when (and input (not (stringp input)))
    (signal 'wrong-type-argument (list 'stringp input)))
  (let* ((name (or name (file-name-nondirectory (car command))))
         (job (etaf-process--job-create
               :name name :callback callback :output output
               :stdout (generate-new-buffer (format " *%s stdout*" name) t)
               :stderr (generate-new-buffer (format " *%s stderr*" name) t))))
    (condition-case error
        (let ((default-directory (if directory
                                     (file-name-as-directory (expand-file-name directory))
                                   default-directory))
              (process-environment (append environment process-environment))
              proc)
          (setq proc
                (etaf-process-make
                 :name name
                 :buffer (etaf-process--job-stdout job)
                 :stderr (etaf-process--job-stderr job)
                 :command command
                 :connection-type 'pipe
                 :noquery t
                 :coding coding
                 :sentinel (lambda (process _event)
                             (when (memq (process-status process) '(exit signal failed))
                               (etaf-process--settle job process)))))
          (setf (etaf-process--job-process job) proc)
          (when-let* ((pipe (get-buffer-process (etaf-process--job-stderr job))))
            (set-process-sentinel pipe #'ignore))
          (when input
            (process-send-string proc input)
            (process-send-eof proc))
          (when timeout
            (setf (etaf-process--job-timer job)
                  (run-at-time timeout nil #'etaf-process--expire job timeout))))
      (error
       (let ((process (etaf-process--job-process job)))
         (when (processp process)
           (set-process-sentinel process nil)
           (when (process-live-p process)
             (delete-process process))))
       (etaf-process--kill-streams job)
       (let ((message (error-message-string error)))
         (setf (etaf-process--job-timer job)
               (run-at-time 0 nil #'etaf-process--deliver job
                            (list :status 'failed :message message))))))
    (when (and (not detached) (etaf-current-effect-scope))
      (etaf-on-scope-dispose (lambda () (etaf-process-cancel job))))
    job))

;;;###autoload
(defun etaf-process-cancel (job)
  "Stop JOB without running its callback.
Return non-nil when JOB had not finished delivering yet."
  (when (or (not (etaf-process--job-settled job))
            (timerp (etaf-process--job-deferred job)))
    (setf (etaf-process--job-settled job) t
          (etaf-process--job-callback job) nil)
    (when-let* ((timer (etaf-process--job-timer job)))
      (cancel-timer timer)
      (setf (etaf-process--job-timer job) nil))
    (when-let* ((deferred (etaf-process--job-deferred job)))
      (cancel-timer deferred)
      (setf (etaf-process--job-deferred job) nil))
    (let ((process (etaf-process--job-process job)))
      (when (processp process)
        (set-process-sentinel process nil)
        (when (process-live-p process)
          (delete-process process))))
    (etaf-process--kill-streams job)
    t))

;;;###autoload
(defun etaf-process-live-p (job)
  "Return non-nil while JOB has neither settled nor been cancelled."
  (and (etaf-process--job-p job)
       (or (not (etaf-process--job-settled job))
           (timerp (etaf-process--job-deferred job)))))

(provide 'etaf-process)
;;; etaf-process.el ends here
