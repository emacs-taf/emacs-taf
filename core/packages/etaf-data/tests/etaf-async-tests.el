;;; etaf-async-tests.el --- Public asynchronous loading behavior -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Native timers and external adapter callbacks exercise Data ownership.

;;; Code:
(require 'ert)
(require 'etaf)
(require 'etaf-data)

(defun etaf-async-test-wait (predicate)
  "Process native callbacks until PREDICATE succeeds, with a bounded deadline."
  (let ((deadline (+ (float-time) 2)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.005))
    (should (funcall predicate))))

(ert-deftest etaf-async-validates-adapters-and-synchronous-page-preparation ()
  "Invalid adapters become errors; synchronous preparation never starts async IO."
  (should-error (etaf-async 42) :type 'wrong-type-argument)
  (let ((source (etaf-data-source :load (lambda (&rest _args) '(:items nil)))))
    (should-error (etaf-data-controller source :timeout 0) :type 'etaf-async-error))
  (dolist (start (list (lambda (_yes _no) (error "cannot start"))
                       (lambda (_yes _no) 42)
                       (lambda (_yes no) (funcall no "invalid condition") nil)))
    (let ((controller (etaf-data-controller
                       (etaf-data-source
                        :load (lambda (&rest _args) (etaf-async start))))))
      (unwind-protect
          (progn
            (ignore-errors (etaf-data-load controller))
            (should (eq 'error (etaf-value (etaf-data-status controller)))))
        (etaf-data-stop controller))))
  (let* ((started nil)
         (source (etaf-data-source
                  :load (lambda (&rest _args)
                          (etaf-async (lambda (_yes _no) (setq started t)))))))
    (should-error (etaf-data-source-load-page source) :type 'etaf-async-error)
    (should-not started)))

(ert-deftest etaf-async-data-native-search-keeps-only-current-result ()
  "A slow old search finishing after a new search cannot change the current page."
  (let (finished timers controller)
    (setq controller
          (etaf-data-controller
           (etaf-data-source
            :load
            (lambda (query _page _size)
              (etaf-async
               (lambda (resolve _reject)
                 (push (run-at-time
                        (if (equal query "old") 0.06 0.01) nil
                        (lambda ()
                          (funcall resolve (list :items (list query) :total 1 :page 1))
                          (push query finished))) timers)
                 nil))))
           :query "old" :auto-load t))
    (unwind-protect
        (progn
          (should (eq 'loading (etaf-value (etaf-data-status controller))))
          (etaf-data-set-query controller "new")
          (etaf-async-test-wait (lambda () (member "new" finished)))
          (should (equal '("new") (etaf-value (etaf-data-items controller))))
          (etaf-async-test-wait (lambda () (member "old" finished)))
          (should (equal '("new") (etaf-value (etaf-data-items controller))))
          (should (eq 'success (etaf-value (etaf-data-status controller))))
          (etaf-data-reload controller)
          (should (eq 'refreshing (etaf-value (etaf-data-status controller)))))
      (etaf-data-stop controller)
      (mapc #'cancel-timer timers))))

(ert-deftest etaf-async-data-cancel-timeout-and-malformed-result-retain-items ()
  "Cancellation, timeout and invalid source pages preserve the accepted collection."
  (let (resolve (cancelled 0) controller)
    (setq controller
          (etaf-data-controller
           (etaf-data-source
            :load (lambda (&rest _args)
                    (etaf-async
                     (lambda (yes _no)
                       (setq resolve yes)
                       (lambda () (cl-incf cancelled))))))
           :initial-result '(:items (saved) :total 1) :timeout 0.02))
    (unwind-protect
        (progn
          (etaf-data-load controller)
          (etaf-data-cancel controller)
          (should (eq 'cancelled (etaf-value (etaf-data-status controller))))
          (funcall resolve '(:items (late)))
          (etaf-data-load controller)
          (etaf-async-test-wait (lambda () (eq 'error (etaf-value (etaf-data-status controller)))))
          (should (eq 'etaf-async-timeout (car (etaf-value (etaf-data-error controller)))))
          (should (= 2 cancelled))
          (etaf-data-load controller)
          (funcall resolve 'invalid-page)
          (should (eq 'error (etaf-value (etaf-data-status controller))))
          (should (equal '(saved) (etaf-value (etaf-data-items controller))))
          (etaf-data-load controller)
          (funcall resolve '(:items (recovered)))
          (should (equal '(recovered) (etaf-value (etaf-data-items controller)))))
      (etaf-data-stop controller))))

(ert-deftest etaf-async-data-committed-write-retries-only-failed-refresh ()
  "An asynchronous committed write is never replayed when its refresh fails."
  (let ((writes 0) (fail-read t) timer controller)
    (setq controller
          (etaf-data-controller
           (etaf-data-source
            :load (lambda (&rest _args)
                    (etaf-async
                     (lambda (resolve reject)
                       (setq timer (run-at-time
                                    0.01 nil
                                    (lambda ()
                                      (if fail-read (funcall reject '(error "refresh failed"))
                                        (funcall resolve '(:items (saved) :total 1))))))
                       (lambda () (cancel-timer timer)))))
            :mutate (lambda (_op _payload)
                      (etaf-async
                       (lambda (resolve _reject)
                         (setq timer
                               (run-at-time 0.01 nil
                                            (lambda ()
                                              (cl-incf writes)
                                              (funcall resolve '(:certainty committed :result saved)))))
                         (lambda () (cancel-timer timer))))))))
    (unwind-protect
        (progn
          (should-not (etaf-data-mutate controller 'save 'draft))
          (should (plist-get (etaf-data-mutation-outcome controller) :pending-p))
          (should-error (etaf-data-mutate controller 'save 'draft) :type 'etaf-data-error)
          (etaf-async-test-wait (lambda () (eq 'error (etaf-value (etaf-data-status controller)))))
          (should (= 1 writes))
          (should (eq 'committed (plist-get (etaf-data-mutation-outcome controller) :certainty)))
          (should-not (plist-get (etaf-data-mutation-outcome controller) :pending-p))
          (setq fail-read nil)
          (etaf-data-retry-reconciliation controller)
          (etaf-async-test-wait (lambda () (eq 'success (etaf-value (etaf-data-status controller)))))
          (should (equal '(saved) (etaf-value (etaf-data-items controller))))
          (should (eq 'reconciled (etaf-data-reconciliation-state controller)))
          (should-not (etaf-data-retry-reconciliation controller))
          (should (= 1 writes)))
      (etaf-data-stop controller)
      (when timer (cancel-timer timer)))))

(ert-deftest etaf-async-data-write-certainty-survives-cancel-and-rejection ()
  "Only explicit provider evidence means rollback; cancelled writes remain unknown."
  (dolist (mode '(rollback reject cancel timeout unknown malformed))
    (let (resolve reject controller)
      (setq controller
            (etaf-data-controller
             (etaf-data-source
              :load (lambda (&rest _args) '(:items nil))
              :mutate
              (lambda (&rest _args)
                (etaf-async (lambda (yes no) (setq resolve yes reject no) nil))))
             :timeout 0.02))
      (unwind-protect
          (progn
            (etaf-data-mutate controller 'save 'draft)
            (pcase mode
              ('rollback (funcall resolve '(:certainty rolled-back :error (error "rejected"))))
              ('reject (funcall reject '(error "connection lost")))
              ('cancel (etaf-data-cancel controller))
              ('timeout (etaf-async-test-wait
                         (lambda () (eq 'error (etaf-value (etaf-data-status controller))))))
              ('unknown (funcall resolve '(:certainty external-unknown)))
              ('malformed (funcall resolve '(:certainty invalid-certainty))))
            (should (eq (if (eq mode 'rollback) 'rolled-back 'external-unknown)
                        (plist-get (etaf-data-mutation-outcome controller) :certainty)))
            (should-not (plist-get (etaf-data-mutation-outcome controller) :pending-p))
            (should-not (etaf-data-retry-reconciliation controller))
            (when (memq mode '(cancel timeout))
              (funcall resolve '(:certainty committed :result late))
              (should (eq 'external-unknown
                          (plist-get (etaf-data-mutation-outcome controller) :certainty)))))
        (etaf-data-stop controller)))))

(etaf-define-component etaf-async-test-owner (&key source ready)
  :bindings ((data (etaf-data-controller source)))
  :setup (etaf-on-mounted
          (lambda () (funcall ready data)
            (etaf-data-load data)))
  :view (column
          (text (expr (format "%s" (etaf-value (etaf-data-status data)))))
          (text (expr (format "%S" (etaf-value (etaf-data-items data)))))))

(ert-deftest etaf-async-mounted-owner-unmount-invalidates-late-work ()
  "Unmount cancels owned work; late completion cannot revive the UI."
  (let ((buffer (generate-new-buffer " *async-owner*"))
        data finish-data finish-write
        (cancelled 0) (external-writes 0) items status runtime)
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (etaf-async-test-owner
             :source (etaf-data-source
                      :load (lambda (&rest _args)
                              (etaf-async
                               (lambda (resolve _reject)
                                 (setq finish-data resolve)
                                 (lambda () (cl-incf cancelled)))))
                      :mutate (lambda (&rest _args)
                                (etaf-async
                                 (lambda (resolve _reject)
                                   (setq finish-write
                                         (lambda () (cl-incf external-writes)
                                           (funcall resolve 'saved)))
                                   nil))))
             :ready (lambda (d) (setq data d)))))
          (setq runtime (etaf-runtime-for-buffer buffer)
                items (etaf-data-items data) status (etaf-data-status data))
          (should (string-match-p "loading" (with-current-buffer buffer (buffer-string))))
          (etaf-data-mutate data 'save 'draft)
          (etaf-unmount runtime)
          (funcall finish-data '(:items (late)))
          (funcall finish-write)
          (should (= 1 external-writes))
          (should (= 1 cancelled))
          (should-not (etaf-value items))
          (should (eq 'loading (etaf-value status)))
          (should-not (etaf-runtime-for-buffer buffer))
          (should-error (etaf-data-load data) :type 'etaf-data-stopped-error))
      (when (etaf-runtime-for-buffer buffer) (etaf-unmount (etaf-runtime-for-buffer buffer)))
      (kill-buffer buffer))))

(ert-deftest etaf-async-data-outcome-is-reactive-while-status-stays-loading ()
  "A pending write and its commit are observable even before first page completion."
  (let* (resolve stop seen
        (controller
         (etaf-data-controller
          (etaf-data-source
           :load (lambda (&rest _args) (etaf-async (lambda (_yes _no) nil)))
           :mutate (lambda (&rest _args)
                     (etaf-async (lambda (yes _no) (setq resolve yes) nil))))
          :auto-load t)))
    (setq stop
          (etaf-watch (lambda () (etaf-data-mutation-outcome controller))
                      (lambda (new _old) (push new seen))))
    (unwind-protect
        (progn
          (etaf-data-mutate controller 'save 'draft)
          (should (plist-get (car seen) :pending-p))
          (should (eq 'loading (etaf-value (etaf-data-status controller))))
          (funcall resolve 'saved)
          (should (eq 'committed (plist-get (car seen) :certainty)))
          (should-not (plist-get (car seen) :pending-p))
          (should (eq 'loading (etaf-value (etaf-data-status controller)))))
      (funcall stop)
      (etaf-data-stop controller))))

(provide 'etaf-async-tests)
;;; etaf-async-tests.el ends here
