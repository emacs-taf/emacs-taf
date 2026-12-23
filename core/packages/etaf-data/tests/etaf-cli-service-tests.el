;;; etaf-cli-service-tests.el --- Tests for etaf-cli-service -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(defun etaf-cli-test--wait (pred &optional seconds)
  "Wait up to SECONDS (default 5) until PRED returns non-nil."
  (let ((deadline (+ (float-time) (or seconds 5.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (sleep-for 0.02)))
  (funcall pred))

(defun etaf-cli-test--live-buffers (prefix)
  "Return live buffers whose names start with PREFIX."
  (cl-remove-if-not
   (lambda (buf) (string-prefix-p prefix (buffer-name buf)))
   (buffer-list)))

(ert-deftest etaf-cli-service-package-root-handles-eln-and-marker ()
  "Package root lookup skips .eln paths and finds directories with marker."
  (let* ((tmp (file-truename (make-temp-file "etaf-cli-root-" t)))
         (lisp-dir (expand-file-name "lisp" tmp))
         (marker-dir (expand-file-name "backends/demo" tmp))
         (fake-load (expand-file-name "demo-svc.el" lisp-dir)))
    (unwind-protect
        (progn
          (make-directory lisp-dir t)
          (make-directory marker-dir t)
          (let ((found (etaf-cli-service-package-root
                        'etaf-cli-nonexistent-feature
                        "backends/demo"
                        fake-load)))
            (should (equal (file-truename found) (file-name-as-directory tmp))))
          ;; An .eln path must not be treated as the source root.
          (let ((eln-found (etaf-cli-service-package-root
                            'etaf-data
                            "etaf-data.el"
                            "/tmp/eln-cache/foo.eln")))
            (should (file-exists-p (expand-file-name "etaf-data.el" eln-found)))))
      (delete-directory tmp t))))

(ert-deftest etaf-cli-service-decodes-json-and-stdin ()
  "Default decoder parses UTF-8 JSON plists/lists and supports stdin input."
  (let* ((svc (etaf-cli-service-create
               :name "etaf-cli-json-test"
               :program "sh"
               :args-fn (lambda (args) (cons "-c" args))))
         (got nil)
         (err nil))
    (unwind-protect
        (progn
          (etaf-cli-service-call
           svc
           :args '("cat")
           :input "{\"ok\":true,\"items\":[1,2],\"flag\":false,\"none\":null,\"zh\":\"中文\"}"
           :on-success (lambda (val) (setq got val))
           :on-error (lambda (e) (setq err e)))
          (should (etaf-cli-test--wait (lambda () (or got err))))
          (should-not err)
          (should (equal got '(:ok t :items (1 2) :flag nil :none nil :zh "中文")))
          (should-not (etaf-cli-test--live-buffers " *etaf-cli-json-test")))
      (etaf-cli-service-dispose svc))))

(ert-deftest etaf-cli-service-custom-decode-fn-and-env-cwd ()
  "Custom decode-fn, env overrides, and cwd all propagate cleanly."
  (let* ((dir (file-truename (make-temp-file "etaf-cli-cwd-" t)))
         (svc (etaf-cli-service-create
               :name "etaf-cli-env-test"
               :program '("sh" "-c")
               :cwd dir
               :env (lambda () '("ETAF_CLI_VAR=hello"))
               :decode-fn #'string-trim))
         (got nil))
    (unwind-protect
        (progn
          (etaf-cli-service-call
           svc
           :args '("printf '%s:%s\\n' \"$ETAF_CLI_VAR\" \"$(pwd -P)\"")
           :on-success (lambda (val) (setq got val)))
          (should (etaf-cli-test--wait (lambda () got)))
          (should (equal got (concat "hello:" (directory-file-name dir)))))
      (etaf-cli-service-dispose svc)
      (delete-directory dir t))))

(ert-deftest etaf-cli-service-reports-stderr-and-decode-errors ()
  "Non-zero exit captures stderr and invalid JSON triggers decode-error."
  (let* ((svc (etaf-cli-service-create
               :name "etaf-cli-err-test"
               :program '("sh" "-c")))
         (err1 nil)
         (err2 nil))
    (unwind-protect
        (progn
          (etaf-cli-service-call
           svc
           :args '("printf '{\"code\":\"E_AUTH\"}'; printf 'bad creds\\n' >&2; exit 2")
           :on-error (lambda (e) (setq err1 e)))
          (should (etaf-cli-test--wait (lambda () err1)))
          (should (eq (plist-get err1 :status) 'exit))
          (should (= (plist-get err1 :exit) 2))
          (should (string-match-p "bad creds" (plist-get err1 :stderr)))
          (should (equal (plist-get err1 :data) '(:code "E_AUTH")))
          (etaf-cli-service-call
           svc
           :args '("printf 'not-valid-json'")
           :on-error (lambda (e) (setq err2 e)))
          (should (etaf-cli-test--wait (lambda () err2)))
          (should (eq (plist-get err2 :status) 'decode-error))
          (should (= (plist-get err2 :exit) 0)))
      (etaf-cli-service-dispose svc))))

(ert-deftest etaf-cli-service-key-supersedes-prior-request ()
  "A second call with the same :key cancels the prior request with no leaks."
  (let* ((svc (etaf-cli-service-create
               :name "etaf-cli-dedupe-test"
               :program '("sh" "-c")))
         (first-called nil)
         (second-val nil))
    (unwind-protect
        (progn
          (etaf-cli-service-call
           svc
           :key :search
           :args '("sleep 5; printf '{\"n\":1}'")
           :on-success (lambda (_) (setq first-called 'ok))
           :on-error (lambda (_) (setq first-called 'err)))
          (etaf-cli-service-call
           svc
           :key :search
           :args '("printf '{\"n\":2}'")
           :on-success (lambda (v) (setq second-val v)))
          (should (etaf-cli-test--wait (lambda () second-val)))
          (sleep-for 0.1)
          (should-not first-called)
          (should (equal second-val '(:n 2)))
          (should-not (etaf-cli-test--live-buffers " *etaf-cli-dedupe-test"))
          (should (= 0 (etaf-cli-service-cancel-all svc))))
      (etaf-cli-service-dispose svc))))

(ert-deftest etaf-cli-service-timeout-and-zero-leaks ()
  "Timeouts kill processes, report timeout status, and leave zero buffers/timers."
  (let* ((svc (etaf-cli-service-create
               :name "etaf-cli-timeout-test"
               :program "sleep"
               :timeout-seconds 0.2))
         (err nil)
         (ok nil))
    (unwind-protect
        (progn
          (etaf-cli-service-call
           svc
           :args '("5")
           :on-success (lambda (v) (setq ok v))
           :on-error (lambda (e) (setq err e)))
          (should (etaf-cli-test--wait (lambda () err)))
          (should-not ok)
          (should (eq (plist-get err :status) 'timeout))
          (should (string-match-p "timed out" (plist-get err :message)))
          (should-not (etaf-cli-test--live-buffers " *etaf-cli-timeout-test"))
          (should (= 0 (etaf-cli-service-cancel-all svc))))
      (etaf-cli-service-dispose svc))))

(ert-deftest etaf-cli-service-cancel-and-scope-dispose ()
  "Explicit cancel and effect-scope disposal cleanly stop all processes."
  (let* ((called nil)
         (svc nil)
         (scope (etaf-effect-scope :detached t)))
    (etaf-scope-run
     scope
     (lambda ()
       (setq svc (etaf-cli-service-create
                  :name "etaf-cli-scope-test"
                  :program "sleep"))))
    (etaf-cli-service-call
     svc :key :a :args '("5")
     :on-success (lambda (_) (setq called t))
     :on-error (lambda (_) (setq called t)))
    (etaf-cli-service-call
     svc :key :b :args '("5")
     :on-success (lambda (_) (setq called t))
     :on-error (lambda (_) (setq called t)))
    (should (= 1 (etaf-cli-service-cancel svc :a)))
    (should (= 0 (etaf-cli-service-cancel svc :a)))
    ;; Disposing the owning scope must dispose svc and cancel :b too.
    (etaf-scope-stop scope)
    (sleep-for 0.1)
    (should-not called)
    (should-not (etaf-cli-test--live-buffers " *etaf-cli-scope-test"))
    (should (= 0 (etaf-cli-service-cancel-all svc)))))

(ert-deftest etaf-cli-service-call-sync-works-and-times-out ()
  "Synchronous helper handles JSON, stdin, stderr, and timeouts cleanly."
  (let ((svc (etaf-cli-service-create
              :name "etaf-cli-sync-test"
              :program '("sh" "-c"))))
    (unwind-protect
        (progn
          (let ((ok (etaf-cli-service-call-sync
                     svc :args '("cat") :input "{\"v\":42}")))
            (should (plist-get ok :ok))
            (should (equal (plist-get ok :value) '(:v 42)))
            (should (= 0 (plist-get ok :exit))))
          (let ((fail (etaf-cli-service-call-sync
                       svc :args '("printf 'boom\\n' >&2; exit 4"))))
            (should-not (plist-get fail :ok))
            (should (eq (plist-get fail :status) 'exit))
            (should (= 4 (plist-get fail :exit)))
            (should (string-match-p "boom" (plist-get fail :stderr))))
          (let ((to (etaf-cli-service-call-sync
                     svc :args '("sleep 5") :timeout 0.2)))
            (should-not (plist-get to :ok))
            (should (eq (plist-get to :status) 'timeout)))
          (should-not (etaf-cli-test--live-buffers " *etaf-cli-sync-test")))
      (etaf-cli-service-dispose svc))))

;;; etaf-cli-service-tests.el ends here
