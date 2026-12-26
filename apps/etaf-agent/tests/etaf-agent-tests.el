;;; etaf-agent-tests.el --- Public-behavior acceptance tests for etaf-agent -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Verifies `etaf-agent' strictly through its declared public API in
;; `etaf-agent.el': `T=0' context isolation across buffer switches, package
;; Commentary introspection, multi-task concurrency & queueing, live
;; `etaf-activity' / `etaf-notify' / mode-line synchronization, window and
;; minibuffer-prompt protection, cancellation, and Read-Only Live UI mounting.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-agent)

(defvar etaf-agent-tests--scratch-cell nil
  "Scratch variable mutated by test-dispatched background Elisp.")

(defmacro etaf-agent-tests--with-clean-env (&rest body)
  "Run BODY with isolated `etaf-agent' state and deterministic cleanup."
  (declare (indent 0))
  `(let ((etaf-agent-backend-function nil)
         (etaf-agent-max-concurrency 2)
         (etaf-agent-max-steps 4)
         (etaf-agent-notify-ttl 2.0)
         (was-mode etaf-agent-mode))
     (etaf-agent-clear t)
     (etaf-notify-clear)
     (setq etaf-agent-tests--scratch-cell nil)
     (unwind-protect
         (progn ,@body)
       (when (etaf-app-buffer etaf-agent-buffer-name)
         (etaf-agent-close))
       (etaf-agent-clear t)
       (etaf-notify-clear)
       (etaf-agent-mode (if was-mode 1 -1)))))

(ert-deftest etaf-agent-t0-context-freezes-before-buffer-switch ()
  "T=0 context captures origin buffer & selection across buffer switches."
  (etaf-agent-tests--with-clean-env
    (let ((buf-a (generate-new-buffer " *agent-test-origin*"))
          (buf-b (generate-new-buffer " *agent-test-other*"))
          captured-user-msg
          pending-on-done)
      (unwind-protect
          (progn
            (setq etaf-agent-backend-function
                  (lambda (messages on-done _on-err)
                    (setq captured-user-msg (plist-get (cadr messages) :content))
                    (setq pending-on-done on-done)
                    #'ignore))
            (save-window-excursion
              (set-window-buffer (selected-window) buf-a)
              (with-current-buffer buf-a
                (insert "Paragraph 1\nGolden Quote in Paragraph 2\nParagraph 3\n")
                (goto-char (point-min))
                (search-forward "Golden Quote")
                (set-mark (line-beginning-position))
                (goto-char (line-end-position))
                (activate-mark)
                (let ((ctx (etaf-agent-capture-context (selected-window))))
                  ;; User immediately switches buffer right after T=0 capture!
                  (set-window-buffer (selected-window) buf-b)
                  (let ((id (etaf-agent-submit "Save selected quote" ctx)))
                    (should (= id 1))
                    (should (string-match-p "\\*agent-test-origin\\*" captured-user-msg))
                    (should (string-match-p "Golden Quote in Paragraph 2" captured-user-msg))
                    (funcall pending-on-done
                             "{\"op\":\"done\",\"summary\":\"Quote archived\"}")
                    (should (eq 'done (plist-get (etaf-agent-task id) :status))))))))
        (kill-buffer buf-a)
        (kill-buffer buf-b)))))

(ert-deftest etaf-agent-package-api-reads-public-commentary ()
  "Package introspection extracts authoritative Public API Commentary."
  (let ((api (etaf-agent-package-api 'etaf-agent)))
    (should (stringp api))
    (should (string-match-p "Function: etaf-agent-ask" api))
    (should (string-match-p "Function: etaf-agent-submit" api))))

(ert-deftest etaf-agent-concurrent-pool-and-out-of-order-completion ()
  "Multiple tasks run concurrently, queue beyond limit, and publish status."
  (etaf-agent-tests--with-clean-env
    (etaf-agent-mode 1)
    (let ((callbacks (make-hash-table :test #'equal))
          (cancelled-flag nil))
      (setq etaf-agent-max-concurrency 2)
      (setq etaf-agent-backend-function
            (lambda (messages on-done _on-err)
              (let ((txt (plist-get (cadr messages) :content)))
                (cond
                 ((string-match-p "TASK_ALPHA" txt) (puthash 'alpha on-done callbacks))
                 ((string-match-p "TASK_BETA" txt)  (puthash 'beta on-done callbacks))
                 ((string-match-p "TASK_GAMMA" txt) (puthash 'gamma on-done callbacks))))
              (lambda () (setq cancelled-flag t))))

      (let ((id1 (etaf-agent-submit "TASK_ALPHA"))
            (id2 (etaf-agent-submit "TASK_BETA"))
            (id3 (etaf-agent-submit "TASK_GAMMA")))
        ;; 2 running concurrently, 1 queued!
        (let ((st (etaf-agent-status)))
          (should (= 2 (plist-get st :running)))
          (should (= 1 (plist-get st :queued)))
          (should (string-match-p "2\\+1" (plist-get st :mode-line))))
        (should (>= (length (etaf-activity-list 'task)) 3))

        ;; Complete BETA (#2) BEFORE ALPHA (#1) -> GAMMA (#3) automatically starts!
        (funcall (gethash 'beta callbacks)
                 "{\"op\":\"eval\",\"final\":true,\"summary\":\"Beta done\",\"code\":\"(setq etaf-agent-tests--scratch-cell (cons 'beta etaf-agent-tests--scratch-cell))\"}")
        (should (eq 'done (plist-get (etaf-agent-task id2) :status)))
        (should (eq 'running (plist-get (etaf-agent-task id3) :status)))
        (should (equal '(beta) etaf-agent-tests--scratch-cell))

        ;; Cancel ALPHA (#1) while GAMMA (#3) continues cleanly.
        (should (etaf-agent-cancel id1))
        (should cancelled-flag)
        (should (eq 'cancelled (plist-get (etaf-agent-task id1) :status)))

        ;; Multi-step inspect -> eval -> done on GAMMA (#3).
        (let ((turn 0))
          (setq etaf-agent-backend-function
                (lambda (_messages on-done _on-err)
                  (setq turn (1+ turn))
                  (if (= turn 1)
                      (funcall on-done
                               "{\"op\":\"eval\",\"final\":false,\"stage\":\"Mutate scratch\",\"code\":\"(push 'gamma etaf-agent-tests--scratch-cell)\"}")
                    (funcall on-done
                             "{\"op\":\"done\",\"summary\":\"Gamma verified\"}"))
                  #'ignore))
          (funcall (gethash 'gamma callbacks)
                   "{\"op\":\"inspect\",\"stage\":\"Inspect API\",\"packages\":[\"etaf-agent\"]}"))

        (should (eq 'done (plist-get (etaf-agent-task id3) :status)))
        (should (equal '(gamma beta) etaf-agent-tests--scratch-cell))
        (should (equal "" (plist-get (etaf-agent-status) :mode-line)))
        (should (>= (length (etaf-notify-list)) 2))))))

(ert-deftest etaf-agent-preserves-active-window-and-blocks-minibuffer-hijack ()
  "Background Elisp cannot steal selected window or pop minibuffer prompts."
  (etaf-agent-tests--with-clean-env
    (let ((work-buf (generate-new-buffer " *agent-user-typing*"))
          (other-buf (generate-new-buffer " *agent-intruder*"))
          (step 0))
      (unwind-protect
          (save-window-excursion
            (set-window-buffer (selected-window) work-buf)
            (with-current-buffer work-buf
              (insert "User is actively typing here...")
              (goto-char 12))
            (setq etaf-agent-backend-function
                  (lambda (messages on-done _on-err)
                    (setq step (1+ step))
                    (if (= step 1)
                        (funcall
                         on-done
                         (json-serialize
                          (list :op "eval"
                                :final :false
                                :code (format "(progn (switch-to-buffer %S) (read-string \"Steal focus: \"))"
                                              (buffer-name other-buf)))))
                      (let ((last-feedback (plist-get (car (last messages)) :content)))
                        (should (string-match-p "EVAL_ERROR" last-feedback))
                        (funcall
                         on-done
                         (json-serialize
                          (list :op "eval"
                                :final t
                                :summary "Recovered cleanly"
                                :code (format "(progn (switch-to-buffer %S) 42)"
                                              (buffer-name other-buf)))))))
                    #'ignore))
            (let ((id (etaf-agent-submit "Test firewall")))
              (should (eq 'done (plist-get (etaf-agent-task id) :status)))
              (should (eq (window-buffer (selected-window)) work-buf))
              (should (= 12 (window-point (selected-window))))))
        (kill-buffer work-buf)
        (kill-buffer other-buf)))))

(ert-deftest etaf-agent-read-only-live-ui-mounts-and-switches-lenses ()
  "Read-Only Live UI monitor mounts cleanly and reacts to lens APIs."
  (etaf-agent-tests--with-clean-env
    (setq etaf-agent-backend-function
          (lambda (_msgs on-done _on-err)
            (funcall on-done "{\"op\":\"done\",\"summary\":\"Completed task\"}")
            #'ignore))
    (let ((id1 (etaf-agent-submit "First background job"))
          (id2 (etaf-agent-submit "Second background job")))
      (save-window-excursion
        (let ((buf (etaf-agent-open)))
          (should (buffer-live-p buf))
          (should (eq 'etaf-agent (etaf-app-id buf)))
          (should (eq 'done (etaf-agent-set-filter 'done)))
          (should (= id1 (etaf-agent-select-task id1)))
          (should (= id2 (etaf-agent-move-selection -1)))
          (etaf-agent-filter-all)
          (etaf-agent-toggle-detail)
          (etaf-agent-toggle-detail)
          (etaf-agent-close)
          (should-not (buffer-live-p buf)))))))

(cl-defstruct etaf-agent-tests--cyclic-node
  label peer payload)

(ert-deftest etaf-agent-handles-cyclic-records-and-propertized-intervals ()
  "Cyclic structs and propertized strings serialize in O(1) without hanging."
  (etaf-agent-tests--with-clean-env
    (let* ((a (make-etaf-agent-tests--cyclic-node :label "alpha"))
           (b (make-etaf-agent-tests--cyclic-node :label "beta" :peer a))
           (s (propertize "cyclic-interval" 'owner a)))
      (setf (etaf-agent-tests--cyclic-node-peer a) b)
      (setf (etaf-agent-tests--cyclic-node-payload a) s)
      (setq etaf-agent-tests--scratch-cell a)
      (setq etaf-agent-backend-function
            (lambda (_msgs on-done _on-err)
              (funcall
               on-done
               (json-serialize
                (list :op "eval"
                      :final t
                      :summary "Formatted cyclic struct safely"
                      :code "(list (format \"%S\" etaf-agent-tests--scratch-cell) etaf-agent-tests--scratch-cell)")))
              #'ignore))
      (let* ((t0 (float-time))
             (id (etaf-agent-submit "Test cyclic struct safety"))
             (elapsed-ms (* 1000.0 (- (float-time) t0))))
        (should (< elapsed-ms 50.0))
        (should (eq 'done (plist-get (etaf-agent-task id) :status)))))))

(ert-deftest etaf-agent-async-eval-and-answer-delivery ()
  "Asynchronous `eval_async' resolves callback values and delivers `:answer'."
  (etaf-agent-tests--with-clean-env
    (let ((turn 0))
      (setq etaf-agent-backend-function
            (lambda (messages on-done _on-err)
              (setq turn (1+ turn))
              (if (= turn 1)
                  (funcall
                   on-done
                   (json-serialize
                    (list :op "eval_async"
                          :stage "Fetch DOM"
                          :code "(lambda (resolve) (run-at-time 0.01 nil (lambda () (funcall resolve \"Last reply by @alice: Ship it!\"))))")))
                (let ((feedback (plist-get (car (last messages)) :content)))
                  (should (string-match-p "ASYNC_OK" feedback))
                  (should (string-match-p "Ship it!" feedback))
                  (funcall
                   on-done
                   (json-serialize
                    (list :op "done"
                          :summary "已读取最后一条回复"
                          :answer "最后一条回复来自 @alice：Ship it!")))))
              #'ignore))
      (let ((id (etaf-agent-submit "What is the last reply?"))
            (deadline (+ (float-time) 2.0)))
        (while (and (not (eq 'done (plist-get (etaf-agent-task id) :status)))
                    (< (float-time) deadline))
          (accept-process-output nil 0.01)
          (sleep-for 0.01))
        (let ((task (etaf-agent-task id)))
          (should (eq 'done (plist-get task :status)))
          (should (equal "最后一条回复来自 @alice：Ship it!"
                         (plist-get task :answer))))))))

(ert-deftest etaf-agent-universal-mode-and-obarray-reflection ()
  "Any Emacs major-mode resolves its owning package and reflected functions."
  (require 'dired)
  (let ((buf (dired-noselect default-directory)))
    (unwind-protect
        (save-window-excursion
          (set-window-buffer (selected-window) buf)
          (let* ((ctx (etaf-agent-capture-context (selected-window)))
                 (origin (plist-get ctx :origin))
                 (api (etaf-agent-package-api (plist-get origin :package))))
            (should (eq 'dired-mode (plist-get origin :major-mode)))
            (should (eq 'dired (plist-get origin :package)))
            (should (stringp api))
            (should (string-match-p "Function: dired-" api))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest etaf-agent-blocks-leaked-repeating-timers-and-keeps-echo-quiet ()
  "Direct repeating timers in `eval' are blocked and notifications stay out of echo area."
  (etaf-agent-tests--with-clean-env
    (etaf-agent-mode 1)
    (let ((timers-before (length timer-list))
          (step 0))
      (setq etaf-agent-backend-function
            (lambda (messages on-done _on-err)
              (setq step (1+ step))
              (if (= step 1)
                  (funcall
                   on-done
                   (json-serialize
                    (list :op "eval"
                          :final :false
                          :code "(run-at-time 0.02 0.02 (lambda () (message \"STATE: spam\")))")))
                (let ((feedback (plist-get (car (last messages)) :content)))
                  (should (string-match-p "blocks repeating timers" feedback))
                  (funcall
                   on-done
                   (json-serialize
                    (list :op "done"
                          :summary "已静默完成"
                          :answer "右下角通知卡片展示，不写回显区")))))
              #'ignore))
      (message nil)
      (let ((id (etaf-agent-submit "Test timer leak and quiet echo")))
        (should (eq 'done (plist-get (etaf-agent-task id) :status)))
        (should (= (length timer-list) timers-before))
        (should (null (current-message)))
        (should (= 1 (length (etaf-notify-list))))))))

(provide 'etaf-agent-tests)
;;; etaf-agent-tests.el ends here
