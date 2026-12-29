;;; etaf-process-tests.el --- Run-to-completion subprocesses -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(defun etaf-process-test-run (command &rest options)
  "Run COMMAND with OPTIONS and return its result plist, waiting up to 5 s."
  (let* ((results nil)
         (job (apply #'etaf-process-run command
                     :callback (lambda (result) (push result results))
                     options))
         (deadline (+ (float-time) 5)))
    ;; The callback never runs before `etaf-process-run' returns.
    (should-not results)
    (while (and (null results) (< (float-time) deadline))
      (sleep-for 0.02))
    (sleep-for 0.1)
    (should (= (length results) 1))
    (should-not (etaf-process-live-p job))
    (car results)))

(ert-deftest etaf-process-run-reads-both-streams-after-exit ()
  "A finished command reports its exit code, stdout and stderr in full."
  (let ((result (etaf-process-test-run
                 '("sh" "-c" "printf hello; printf oops >&2; exit 3"))))
    (should (eq (plist-get result :status) 'exit))
    (should (= (plist-get result :exit) 3))
    (should (equal (plist-get result :output) "hello"))
    (should (equal (plist-get result :stderr) "oops"))))

(ert-deftest etaf-process-run-parses-json-output ()
  "JSON output arrives as plists and lists; invalid JSON arrives as nil."
  (should (equal (plist-get (etaf-process-test-run
                             '("sh" "-c" "printf '{\"a\":1,\"b\":null,\"c\":false,\"d\":[1,2]}\\n'")
                             :output 'json)
                            :output)
                 '(:a 1 :b nil :c :false :d (1 2))))
  (should-not (plist-get (etaf-process-test-run '("sh" "-c" "printf 'not json'")
                                                :output 'json)
                         :output)))

(ert-deftest etaf-process-run-applies-environment-and-directory ()
  "ENVIRONMENT overrides variables and DIRECTORY sets the working directory."
  (let* ((directory (file-truename (make-temp-file "etaf-process" t)))
         (result (unwind-protect
                     (etaf-process-test-run
                      '("sh" "-c" "printf '%s:%s' \"$ETAF_PROCESS_TEST\" \"$(pwd -P)\"")
                      :environment '("ETAF_PROCESS_TEST=yes")
                      :directory directory)
                   (delete-directory directory))))
    (should (equal (plist-get result :output)
                   (concat "yes:" (directory-file-name directory))))))

(ert-deftest etaf-process-run-times-out-and-reports-failures ()
  "A timeout stops the process; a missing program settles as `failed'."
  (let ((result (etaf-process-test-run '("sleep" "5") :timeout 0.2)))
    (should (eq (plist-get result :status) 'timeout))
    (should (stringp (plist-get result :message))))
  (let ((result (etaf-process-test-run '("etaf-process-test-missing-program"))))
    (should (eq (plist-get result :status) 'failed))
    (should (stringp (plist-get result :message)))))

(ert-deftest etaf-process-cancel-never-calls-back ()
  "Cancelling a running or failed job suppresses its callback."
  (dolist (command '(("sleep" "5") ("etaf-process-test-missing-program")))
    (let* ((called nil)
           (job (etaf-process-run command :callback (lambda (_) (setq called t)))))
      (should (etaf-process-live-p job))
      (should (etaf-process-cancel job))
      (should-not (etaf-process-cancel job))
      (should-not (etaf-process-live-p job))
      (sleep-for 0.2)
      (should-not called))))

(ert-deftest etaf-process-run-defers-callback-during-render ()
  "A sentinel firing during render defers its callback until render finishes."
  (let* ((cell (etaf-ref "before"))
         (done nil)
         (callback-error nil)
         (job (etaf-process-run
               '("sh" "-c" "printf settled")
               :callback (lambda (result)
                           (condition-case err
                               (progn
                                 (setf (etaf-value cell) (plist-get result :output))
                                 (setq done t))
                             (error (setq callback-error err)))))))
    (etaf-render
     (etaf-view
      (text (expr (progn
                    (let ((deadline (+ (float-time) 0.5)))
                      (while (< (float-time) deadline)
                        (accept-process-output nil 0.05)))
                    "rendered")))))
    (let ((deadline (+ (float-time) 5.0)))
      (while (and (not done) (null callback-error) (< (float-time) deadline))
        (sleep-for 0.02)))
    (should-not callback-error)
    (should done)
    (should-not (etaf-process-live-p job))
    (should (equal (etaf-value cell) "settled"))))

(ert-deftest etaf-process-make-and-call-handle-windows-unicode-argv ()
  "`etaf-process-make' and `etaf-process-call' isolate Windows `CP_ACP' argv limits."
  (let* ((tmp (make-temp-file "etaf-w32-proc-" t))
         (prog (expand-file-name "ffprobe.exe" tmp))
         (cjk-deg (expand-file-name "加贺美 - 37°2.mp3" tmp))
         (kor-83 (expand-file-name "Soran - 시험기간.mp3" tmp))
         (kor-no83 (expand-file-name "Soran - 책상정리 🎵.mp3" tmp))
         (short-path (expand-file-name "SORAN-~1.MP3" tmp))
         captured-plist captured-call)
    (unwind-protect
        (progn
          (dolist (f (list prog cjk-deg kor-83 kor-no83 short-path))
            (write-region "x" nil f nil 'silent))
          (set-file-modes prog #o755)
          (let ((system-type 'windows-nt)
                (locale-coding-system 'chinese-gbk)
                (default-process-coding-system '(utf-8-dos . utf-8-unix)))
            (cl-letf (((symbol-function 'make-process)
                       (lambda (&rest plist)
                         (setq captured-plist plist)
                         'mock-proc))
                      ((symbol-function 'call-process)
                       (lambda (p _in _dest _disp &rest a)
                         (setq captured-call (list :prog p :args a
                                                   :write coding-system-for-write
                                                   :read coding-system-for-read))
                         0))
                      ((symbol-function 'w32-short-file-name)
                       (lambda (f)
                         (if (equal f kor-83) short-path f))))
              ;; 1) CJK + degree symbol fit in chinese-gbk: no wrapper, spawn coding uses gbk!
              (etaf-process-make :name "p1" :command (list prog cjk-deg)
                                 :coding 'utf-8-unix)
              (should (equal (plist-get captured-plist :command)
                             (list prog cjk-deg)))
              (should (equal (plist-get captured-plist :coding)
                             '(utf-8-unix . chinese-gbk)))
              ;; 2) Korean path with valid 8.3 short name uses short name directly!
              (etaf-process-make :name "p2" :command (list prog kor-83)
                                 :coding 'utf-8-unix)
              (should (equal (plist-get captured-plist :command)
                             (list prog short-path)))
              ;; 3) Korean + Emoji path without 8.3 short name uses pure-ASCII wide launcher!
              (etaf-process-make :name "p3" :command (list prog kor-no83)
                                 :coding 'utf-8-unix)
              (let ((cmd (plist-get captured-plist :command)))
                (should (> (length cmd) 2))
                (should (cl-every (lambda (s)
                                    (string-match-p "\\`[\000-\177]*\\'" s))
                                  cmd)))
              ;; 4) Missing executable with non-CP936 arg is not wrapped!
              (etaf-process-make :name "p4"
                                 :command (list "etaf-nonexistent-exe-xyz" kor-no83)
                                 :coding 'utf-8-unix)
              (should (equal (car (plist-get captured-plist :command))
                             "etaf-nonexistent-exe-xyz"))
              ;; 5) Synchronous `etaf-process-call' binds write coding to locale-coding-system!
              (should (eql 0 (etaf-process-call prog nil t nil cjk-deg)))
              (should (eq (plist-get captured-call :write) 'chinese-gbk))
              (should (equal (plist-get captured-call :args) (list cjk-deg))))))
      (delete-directory tmp t))))

;;; etaf-process-tests.el ends here
