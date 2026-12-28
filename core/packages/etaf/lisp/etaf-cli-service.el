;;; etaf-cli-service.el --- Async JSON CLI service lifecycle -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Reusable subprocess JSON-CLI service handle for ETAF applications.
;; Provides safe package-root lookup across source checkouts, ELPA installs
;; and native-compiled `.eln' loads, per-key request deduplication and
;; superseding cancellation, timeout timers, UTF-8 JSON stdout decoding,
;; stderr capture, effect-scope disposal, and a synchronous helper.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-process)

(cl-defstruct (etaf-cli-service (:constructor etaf-cli-service--make)
                                (:copier nil))
  "Reusable asynchronous JSON-CLI service handle."
  name program args-fn cwd env timeout-seconds decode-fn
  in-flight by-key (counter 0) (disposed nil))

(cl-defstruct (etaf-cli-service--entry (:constructor etaf-cli-service--entry-make)
                                       (:copier nil))
  "One in-flight CLI invocation tracked by an `etaf-cli-service'."
  id key command job deferred
  on-success on-error (settled nil) (cancelled nil) (allow-disposed nil))

(defun etaf-cli-service--candidate-dirs (file)
  "Return candidate package root directories derived from FILE."
  (when (and (stringp file) (not (string-suffix-p ".eln" file)))
    (let* ((dir (file-name-directory file))
           (base (and dir (file-name-nondirectory (directory-file-name dir)))))
      (when dir
        (if (equal base "lisp")
            (list (file-name-as-directory (expand-file-name ".." dir))
                  (file-name-as-directory dir))
          (list (file-name-as-directory dir)))))))

;;;###autoload
(defun etaf-cli-service-package-root (feature marker-file &optional load-file)
  "Resolve root directory for FEATURE containing MARKER-FILE.
Handles `.eln' native-compiled loads, LOAD-FILE (or `load-file-name'),
`locate-library', `package-alist', and `buffer-file-name'.  MARKER-FILE is
a relative path (file or directory) checked inside each candidate root."
  (let* ((feat-sym (if (symbolp feature) feature (intern (format "%s" feature))))
         (feat-name (symbol-name feat-sym))
         (desc (and (boundp 'package-alist)
                    (cadr (assq feat-sym package-alist))))
         (pkg-dir (and desc (fboundp 'package-desc-dir)
                       (package-desc-dir desc)))
         (lib (locate-library feat-name))
         (candidates
          (delete-dups
           (delq nil
                 (append
                  (etaf-cli-service--candidate-dirs (or load-file load-file-name))
                  (etaf-cli-service--candidate-dirs lib)
                  (and (stringp pkg-dir) (list (file-name-as-directory pkg-dir)))
                  (etaf-cli-service--candidate-dirs buffer-file-name)))))
         (has-marker (and (stringp marker-file) (not (string-empty-p marker-file))))
         (matched
          (and has-marker
               (cl-find-if
                (lambda (dir)
                  (file-exists-p (expand-file-name marker-file dir)))
                candidates))))
    (file-name-as-directory
     (or matched (car candidates) default-directory))))

(defun etaf-cli-service--check-service (service)
  "Verify SERVICE is an `etaf-cli-service' struct."
  (unless (etaf-cli-service-p service)
    (signal 'wrong-type-argument (list 'etaf-cli-service-p service))))

(defun etaf-cli-service--check-timeout (timeout)
  "Verify TIMEOUT is nil or a positive number."
  (unless (or (null timeout) (and (numberp timeout) (> timeout 0)))
    (signal 'wrong-type-argument (list '(or null (number > 0)) timeout))))

;;;###autoload
(cl-defun etaf-cli-service-create
    (&key name program args-fn cwd env timeout-seconds decode-fn)
  "Create a reusable async JSON-CLI service handle.
NAME labels subprocesses.  PROGRAM is a string, a list of command-prefix
strings, a zero-arg function returning either, or nil when ARGS-FN or
`:args' supplies the full argv.  ARGS-FN transforms `:args' into a list of
strings.  CWD and ENV are default working directory and extra \"K=V\"
environment strings (or zero-arg functions).  TIMEOUT-SECONDS sets the
default timeout.  DECODE-FN decodes stdout text; nil uses UTF-8 JSON."
  (etaf-cli-service--check-timeout timeout-seconds)
  (when (and args-fn (not (functionp args-fn)))
    (signal 'wrong-type-argument (list 'functionp args-fn)))
  (when (and decode-fn (not (functionp decode-fn)))
    (signal 'wrong-type-argument (list 'functionp decode-fn)))
  (let ((service
         (etaf-cli-service--make
          :name (or name "etaf-cli")
          :program program
          :args-fn args-fn
          :cwd cwd
          :env env
          :timeout-seconds timeout-seconds
          :decode-fn decode-fn
          :in-flight (make-hash-table :test #'equal)
          :by-key (make-hash-table :test #'equal))))
    (when (etaf-current-effect-scope)
      (etaf-on-scope-dispose
       (lambda () (etaf-cli-service-dispose service))))
    service))

(defun etaf-cli-service--resolve-program (program)
  "Resolve PROGRAM to a list of command prefix strings."
  (let ((resolved (if (functionp program) (funcall program) program)))
    (cond
     ((null resolved) nil)
     ((stringp resolved) (list resolved))
     ((and (listp resolved) (cl-every #'stringp resolved))
      (copy-sequence resolved))
     (t (signal 'wrong-type-argument
                (list 'string-or-list-of-strings resolved))))))

(defun etaf-cli-service--build-command (service args)
  "Build full argv list of strings for SERVICE and ARGS."
  (let* ((prog-list (etaf-cli-service--resolve-program
                     (etaf-cli-service-program service)))
         (args-fn (etaf-cli-service-args-fn service))
         (arg-list (if args-fn (funcall args-fn args) args))
         (command (append prog-list arg-list)))
    (unless (and (consp command) (cl-every #'stringp command))
      (signal 'wrong-type-argument (list 'list-of-strings command)))
    command))

(defun etaf-cli-service--resolve-cwd (service)
  "Return expanded working directory for SERVICE, or `default-directory'."
  (let* ((raw (etaf-cli-service-cwd service))
         (dir (if (functionp raw) (funcall raw) raw)))
    (if (and (stringp dir) (not (string-empty-p dir)))
        (file-name-as-directory (expand-file-name dir))
      default-directory)))

(defun etaf-cli-service--resolve-extra-env (service)
  "Return extra \"NAME=VALUE\" override strings configured for SERVICE."
  (let ((raw (etaf-cli-service-env service)))
    (if (functionp raw) (funcall raw) raw)))

(defun etaf-cli-service--resolve-env (service)
  "Return `process-environment' with SERVICE's overrides prepended."
  (let ((extra (etaf-cli-service--resolve-extra-env service)))
    (if extra (append extra process-environment) process-environment)))

(defun etaf-cli-service--default-decode (text)
  "Decode UTF-8 JSON TEXT as plists and lists; signal on empty/invalid JSON."
  (let ((trimmed (string-trim (or text ""))))
    (when (string-empty-p trimmed)
      (error "Empty JSON output"))
    (json-parse-string trimmed
                       :object-type 'plist
                       :array-type 'list
                       :null-object nil
                       :false-object nil)))

(defun etaf-cli-service--decode-stdout (service stdout)
  "Decode STDOUT using SERVICE's decode-fn or default JSON decoder.
Return `(:ok t :value VAL)' or `(:ok nil :message MSG)'."
  (let ((decoder (or (etaf-cli-service-decode-fn service)
                     #'etaf-cli-service--default-decode)))
    (condition-case err
        (list :ok t :value (funcall decoder stdout))
      (error (list :ok nil :message (error-message-string err))))))

(defun etaf-cli-service--buffer-text (buffer)
  "Return BUFFER's complete text, or empty string when dead."
  (if (buffer-live-p buffer)
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max)))
    ""))

(defun etaf-cli-service--detach (service entry)
  "Remove ENTRY from SERVICE tracking tables and cancel any deferred timer."
  (let ((id (etaf-cli-service--entry-id entry))
        (key (etaf-cli-service--entry-key entry))
        (by-key (etaf-cli-service-by-key service)))
    (remhash id (etaf-cli-service-in-flight service))
    (when (and key (equal (gethash key by-key) id))
      (remhash key by-key)))
  (when-let* ((deferred (etaf-cli-service--entry-deferred entry)))
    (cancel-timer deferred)
    (setf (etaf-cli-service--entry-deferred entry) nil)))

(defun etaf-cli-service--can-deliver-p (service entry fn)
  "Return non-nil when FN may still run for ENTRY on SERVICE."
  (and fn
       (not (etaf-cli-service--entry-cancelled entry))
       (or (etaf-cli-service--entry-allow-disposed entry)
           (not (etaf-cli-service-disposed service)))))

(defun etaf-cli-service--invoke-later (service entry fn payload)
  "Invoke FN with PAYLOAD for ENTRY, deferring out of render/tracking passes."
  (if (or (etaf-render-phase-p) (etaf-reactive-tracking-p))
      (setf (etaf-cli-service--entry-deferred entry)
            (run-at-time
             0 nil
             (lambda ()
               (setf (etaf-cli-service--entry-deferred entry) nil)
               (etaf-cli-service--invoke-later service entry fn payload))))
    (etaf-cli-service--detach service entry)
    (when (etaf-cli-service--can-deliver-p service entry fn)
      (funcall fn payload))))

(defun etaf-cli-service--deliver-error (service entry err-plist)
  "Settle ENTRY as error with ERR-PLIST and invoke `:on-error' once."
  (unless (etaf-cli-service--entry-settled entry)
    (setf (etaf-cli-service--entry-settled entry) t)
    (etaf-cli-service--invoke-later
     service entry (etaf-cli-service--entry-on-error entry) err-plist)))

(defun etaf-cli-service--deliver-success (service entry value)
  "Settle ENTRY as success with VALUE and invoke `:on-success' once."
  (unless (etaf-cli-service--entry-settled entry)
    (setf (etaf-cli-service--entry-settled entry) t)
    (etaf-cli-service--invoke-later
     service entry (etaf-cli-service--entry-on-success entry) value)))

(defun etaf-cli-service--build-exit-result (service status exit stdout stderr cmd)
  "Decode exit result for STATUS, EXIT, STDOUT, STDERR and CMD.
Return `(:ok t :value VAL :exit 0 :stderr STDERR)' or an error plist."
  (if (and (eq status 'exit) (eql exit 0))
      (let ((decoded (etaf-cli-service--decode-stdout service stdout)))
        (if (plist-get decoded :ok)
            (list :ok t :value (plist-get decoded :value) :exit 0 :stderr stderr)
          (list :ok nil :status 'decode-error :exit 0
                :message (plist-get decoded :message)
                :stdout stdout :stderr stderr :command cmd)))
    (let* ((decoded (etaf-cli-service--decode-stdout service stdout))
           (data (and (plist-get decoded :ok) (plist-get decoded :value)))
           (trimmed (string-trim (or stderr "")))
           (msg (if (not (string-empty-p trimmed))
                    trimmed
                  (format "%s exited with status %s (%s)"
                          (etaf-cli-service-name service) exit status))))
      (list :ok nil :status status :exit exit :message msg
            :stderr stderr :stdout stdout :data data :command cmd))))

(defun etaf-cli-service--translate-job-result (service cmd eff-timeout result)
  "Convert `etaf-process-run' RESULT plist for SERVICE, CMD and EFF-TIMEOUT."
  (let ((status (plist-get result :status))
        (stderr (or (plist-get result :stderr) "")))
    (pcase status
      ('timeout
       (list :ok nil :status 'timeout :timeout eff-timeout
             :message (or (plist-get result :message)
                          (format "%s timed out after %ss"
                                  (etaf-cli-service-name service) eff-timeout))
             :stderr stderr :command cmd))
      ('failed
       (list :ok nil :status 'failed
             :message (or (plist-get result :message) "Subprocess failed")
             :stderr stderr :command cmd))
      (_
       (etaf-cli-service--build-exit-result
        service status (plist-get result :exit)
        (or (plist-get result :output) "") stderr cmd)))))

(defun etaf-cli-service--cancel-entry (service entry)
  "Silently cancel ENTRY and stop its underlying `etaf-process' job."
  (when (and (not (etaf-cli-service--entry-cancelled entry))
             (or (not (etaf-cli-service--entry-settled entry))
                 (timerp (etaf-cli-service--entry-deferred entry))))
    (setf (etaf-cli-service--entry-settled entry) t
          (etaf-cli-service--entry-cancelled entry) t)
    (etaf-cli-service--detach service entry)
    (when-let* ((job (etaf-cli-service--entry-job entry)))
      (etaf-process-cancel job))
    t))

(defun etaf-cli-service--schedule-failure (service entry message)
  "Schedule async spawn-failure delivery of MESSAGE for ENTRY."
  (let ((err-plist (list :ok nil :status 'failed :message message
                         :stderr "" :command (etaf-cli-service--entry-command entry))))
    (setf (etaf-cli-service--entry-deferred entry)
          (run-at-time
           0 nil
           (lambda ()
             (setf (etaf-cli-service--entry-deferred entry) nil)
             (etaf-cli-service--deliver-error service entry err-plist))))))

;;;###autoload
(cl-defun etaf-cli-service-call
    (service &key args key input timeout on-success on-error)
  "Invoke CLI SERVICE asynchronously with ARGS.
When KEY is non-nil, any prior in-flight request with the same KEY is
cancelled before starting.  INPUT is an optional UTF-8 string written to
stdin followed by EOF.  TIMEOUT overrides SERVICE's default timeout.
ON-SUCCESS receives decoded stdout; ON-ERROR receives a failure plist.
Return an opaque call id."
  (etaf-cli-service--check-service service)
  (etaf-cli-service--check-timeout timeout)
  (when (and input (not (stringp input)))
    (signal 'wrong-type-argument (list 'stringp input)))
  (when key
    (etaf-cli-service-cancel service key))
  (let* ((id (cons 'etaf-cli-call-id (cl-incf (etaf-cli-service-counter service))))
         (name (etaf-cli-service-name service))
         (eff-timeout (or timeout (etaf-cli-service-timeout-seconds service)))
         (entry (etaf-cli-service--entry-make
                 :id id :key key :on-success on-success :on-error on-error)))
    (puthash id entry (etaf-cli-service-in-flight service))
    (when key
      (puthash key id (etaf-cli-service-by-key service)))
    (if (etaf-cli-service-disposed service)
        (progn
          (setf (etaf-cli-service--entry-allow-disposed entry) t)
          (etaf-cli-service--schedule-failure
           service entry "CLI service has been disposed"))
      (condition-case err
          (let* ((cmd (etaf-cli-service--build-command service args))
                 (cwd (etaf-cli-service--resolve-cwd service))
                 (extra-env (etaf-cli-service--resolve-extra-env service)))
            (setf (etaf-cli-service--entry-command entry) cmd
                  (etaf-cli-service--entry-job entry)
                  (etaf-process-run
                   cmd
                   :name name
                   :directory cwd
                   :environment extra-env
                   :timeout eff-timeout
                   :input input
                   :coding '(utf-8-unix . utf-8-unix)
                   :detached t
                   :callback
                   (lambda (result)
                     (unless (etaf-cli-service--entry-settled entry)
                       (let ((res (etaf-cli-service--translate-job-result
                                   service cmd eff-timeout result)))
                         (if (plist-get res :ok)
                             (etaf-cli-service--deliver-success
                              service entry (plist-get res :value))
                           (etaf-cli-service--deliver-error
                            service entry res))))))))
        (error
         (etaf-cli-service--schedule-failure
          service entry (error-message-string err)))))
    id))

;;;###autoload
(defun etaf-cli-service-cancel (service &optional key)
  "Cancel in-flight request matching KEY (or call id) on SERVICE.
When KEY is nil, cancel every in-flight request.  Return cancelled count."
  (etaf-cli-service--check-service service)
  (if (null key)
      (etaf-cli-service-cancel-all service)
    (let* ((by-key (etaf-cli-service-by-key service))
           (in-flight (etaf-cli-service-in-flight service))
           (id (or (gethash key by-key)
                   (and (eq (car-safe key) 'etaf-cli-call-id) key)))
           (entry (and id (gethash id in-flight))))
      (if (and entry (etaf-cli-service--cancel-entry service entry))
          1
        0))))

;;;###autoload
(defun etaf-cli-service-cancel-all (service)
  "Cancel every in-flight request on SERVICE and return cancelled count."
  (etaf-cli-service--check-service service)
  (let ((count 0)
        (entries nil))
    (maphash (lambda (_id entry) (push entry entries))
             (etaf-cli-service-in-flight service))
    (dolist (entry entries)
      (when (etaf-cli-service--cancel-entry service entry)
        (cl-incf count)))
    (clrhash (etaf-cli-service-in-flight service))
    (clrhash (etaf-cli-service-by-key service))
    count))

;;;###autoload
(defun etaf-cli-service-dispose (service)
  "Dispose SERVICE, cancelling all in-flight processes and timers.
Safe to call repeatedly and from `etaf-on-scope-dispose'."
  (etaf-cli-service--check-service service)
  (setf (etaf-cli-service-disposed service) t)
  (etaf-cli-service-cancel-all service))

(defun etaf-cli-service--sync-no-timeout (service cmd input)
  "Run CMD synchronously via `call-process-region' with optional INPUT."
  (let ((err-file (make-temp-file "etaf-cli-stderr-"))
        (out-buf (generate-new-buffer " *etaf-cli-sync stdout*" t))
        (default-directory (etaf-cli-service--resolve-cwd service))
        (process-environment (etaf-cli-service--resolve-env service))
        (coding-system-for-read 'utf-8-unix)
        (coding-system-for-write 'utf-8-unix))
    (unwind-protect
        (condition-case err
            (let* ((exit (with-temp-buffer
                           (when input (insert input))
                           (apply #'call-process-region
                                  (point-min) (point-max)
                                  (car cmd) nil (list out-buf err-file) nil
                                  (cdr cmd))))
                   (stdout (etaf-cli-service--buffer-text out-buf))
                   (stderr (if (file-readable-p err-file)
                               (with-temp-buffer
                                 (insert-file-contents err-file)
                                 (buffer-string))
                             "")))
              (etaf-cli-service--build-exit-result
               service (if (integerp exit) 'exit 'signal)
               exit stdout stderr cmd))
          (error
           (list :ok nil :status 'failed
                 :message (error-message-string err) :stderr "" :command cmd)))
      (when (buffer-live-p out-buf)
        (let ((kill-buffer-query-functions nil)) (kill-buffer out-buf)))
      (when (file-exists-p err-file)
        (delete-file err-file)))))

(defun etaf-cli-service--sync-with-timeout (service cmd input timeout)
  "Run CMD synchronously up to TIMEOUT seconds with optional INPUT."
  (let* ((settled nil)
         (raw-result nil)
         (deadline (+ (float-time) timeout 1.0))
         (job (etaf-process-run
               cmd
               :name (etaf-cli-service-name service)
               :directory (etaf-cli-service--resolve-cwd service)
               :environment (etaf-cli-service--resolve-extra-env service)
               :timeout timeout
               :input input
               :coding '(utf-8-unix . utf-8-unix)
               :detached t
               :callback (lambda (res)
                           (setq raw-result res settled t)))))
    (unwind-protect
        (progn
          (while (and (not settled) (< (float-time) deadline))
            (accept-process-output nil 0.02))
          (if settled
              (etaf-cli-service--translate-job-result
               service cmd timeout raw-result)
            (etaf-process-cancel job)
            (list :ok nil
                  :status 'timeout
                  :timeout timeout
                  :message (format "%s timed out after %ss"
                                   (etaf-cli-service-name service) timeout)
                  :stderr ""
                  :command cmd)))
      (when (etaf-process-live-p job)
        (etaf-process-cancel job)))))

;;;###autoload
(cl-defun etaf-cli-service-call-sync (service &key args input timeout)
  "Run CLI SERVICE synchronously with ARGS and return a result plist.
INPUT is optional UTF-8 stdin text; TIMEOUT overrides SERVICE's default.
Returns `(:ok t :value DECODED :exit 0 :stderr TEXT)' on success, or
`(:ok nil :status KIND :message MSG :stderr TEXT ...)' on failure."
  (etaf-cli-service--check-service service)
  (etaf-cli-service--check-timeout timeout)
  (when (and input (not (stringp input)))
    (signal 'wrong-type-argument (list 'stringp input)))
  (if (etaf-cli-service-disposed service)
      (list :ok nil :status 'failed
            :message "CLI service has been disposed" :stderr "")
    (condition-case err
        (let ((cmd (etaf-cli-service--build-command service args))
              (eff-timeout (or timeout
                               (etaf-cli-service-timeout-seconds service))))
          (if eff-timeout
              (etaf-cli-service--sync-with-timeout service cmd input eff-timeout)
            (etaf-cli-service--sync-no-timeout service cmd input)))
      (error
       (list :ok nil :status 'failed
             :message (error-message-string err) :stderr "")))))

(provide 'etaf-cli-service)
;;; etaf-cli-service.el ends here
