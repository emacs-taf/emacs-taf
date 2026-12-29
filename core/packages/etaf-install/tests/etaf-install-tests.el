;;; etaf-install-tests.el --- Public acceptance tests for etaf-install -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public behavior acceptance tests for `etaf-install'.

;;; Code:

(require 'ert)
(require 'json)
(require 'package)
(require 'etaf-install)

(defconst etaf-install-test-package-dir
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name)))
  "Root directory of the `etaf-install' checkout under test.")

(ert-deftest etaf-install-test-public-commands-are-interactive ()
  "Verify every documented user entry point is bound and interactive."
  (dolist (cmd '(etaf-install
                 etaf-install-doctor
                 etaf-install-manage
                 etaf-install-update
                 etaf-install-remove
                 etaf-install-native))
    (should (fboundp cmd))
    (should (commandp cmd)))
  (should (fboundp 'etaf-install-status))
  (should (fboundp 'etaf-install-ensure)))

(ert-deftest etaf-install-test-doctor-reports-required-and-optional-facts ()
  "Verify `etaf-install-doctor' returns structured capability facts offline."
  (let* ((facts (etaf-install-doctor 'etaf-ui))
         (required (plist-get facts :required)))
    (should (eq (plist-get facts :package) 'etaf-ui))
    (should (plist-member facts :ready))
    (should (listp required))
    (should (assoc "Emacs 29.1 or newer" required))
    (should (listp (plist-get facts :optional)))))

(ert-deftest etaf-install-test-status-returns-catalog-rows ()
  "Verify `etaf-install-status' reports structured rows for all and one target."
  (let ((package-alist nil)
        (package-archive-contents nil)
        (package--initialized t))
    (let ((all (etaf-install-status))
          (one (etaf-install-status 'etaf-ui)))
      (should (listp all))
      (should (> (length all) 5))
      (should (eq (plist-get one :package) 'etaf-ui))
      (should (eq (plist-get one :group) 'framework))
      (should (plist-member one :installed))
      (should (plist-member one :available))
      (should (plist-member one :updated))
      (should (plist-member one :system-cli)))))

(ert-deftest etaf-install-test-manage-orders-apps-first-and-shows-updated ()
  "Verify `*ETAF Packages*' puts apps first, renders Updated, and shows group tips."
  (let* ((tmp (make-temp-file "etaf-install-manage-" t))
         (archive-dir (expand-file-name "archive" tmp))
         (user-dir (expand-file-name "elpa" tmp))
         (manifest
          '((schema . 2)
            (packages . [((name . "etaf-manual")
                          (version . "0.1.36")
                          (file . "etaf-manual-0.1.36.tar")
                          (sha256 . "0000")
                          (summary . "ETAF reference manual")
                          (requirements . [["emacs" "29.1"]]))
                         ((name . "etaf-ui")
                          (version . "0.3.20")
                          (file . "etaf-ui-0.3.20.tar")
                          (sha256 . "1111")
                          (summary . "ETAF components and gallery")
                          (requirements . [["emacs" "29.1"]]))])
            (updated . ((etaf-manual . "2026-12-11T08:30:00Z")
                        (etaf-ui . "2026-12-10T10:15:00Z"))))))
    (unwind-protect
        (progn
          (make-directory archive-dir t)
          (make-directory user-dir t)
          (with-temp-file (expand-file-name "manifest.json" archive-dir)
            (insert (json-encode manifest)))
          (let ((etaf-install-archive-url (file-name-as-directory archive-dir))
                (package-user-dir user-dir)
                (package-archives nil)
                (package-alist nil)
                (package-archive-contents nil)
                (package--initialized t))
            (let ((all (etaf-install-status)))
              ;; Applications appear before Games and Frameworks
              (should (eq (plist-get (car all) :group) 'application))
              (should (< (cl-position 'application all :key (lambda (s) (plist-get s :group)))
                         (cl-position 'game all :key (lambda (s) (plist-get s :group)))))
              (should (< (cl-position 'game all :key (lambda (s) (plist-get s :group)))
                         (cl-position 'framework all :key (lambda (s) (plist-get s :group)))))
              (should (eq (plist-get (etaf-install-status 'etaf-manual) :group) 'framework))
              (should (eq (plist-get (etaf-install-status 'etaf-translate) :group) 'application))
              (should (equal (plist-get (etaf-install-status 'etaf-manual) :updated)
                             "2026-12-11T08:30:00Z")))
            (let ((buf (etaf-install-manage)))
              (unwind-protect
                  (with-current-buffer buf
                    (should (cl-find "Updated" (append tabulated-list-format nil)
                                     :key #'car :test #'equal))
                    (should (string-match-p "2026-12-11 [0-9][0-9]:[0-9][0-9]"
                                            (buffer-string)))
                    (goto-char (point-min))
                    (should (eq (tabulated-list-get-id) 'etaf-md))
                    (let ((group-cell (aref (tabulated-list-get-entry) 2)))
                      (should (equal (substring-no-properties group-cell) "Application"))
                      (should (string-match-p "Standalone end-user applications"
                                              (or (get-text-property 0 'help-echo group-cell) "")))))
                (when (buffer-live-p buf)
                  (kill-buffer buf))))))
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-manifest-catalog-discovery ()
  "Verify targets declared in archive manifest.json are discovered dynamically."
  (let* ((dir (make-temp-file "etaf-install-catalog-" t))
         (manifest
          `((schema . 2)
            (packages . [((name . "etaf-demo")
                          (version . "0.1.0")
                          (file . "etaf-demo-0.1.0.tar")
                          (sha256 . "0000")
                          (summary . "Dynamic demo app")
                          (requirements . [ ["emacs" "29.1"] ]))])
            (catalog . ((etaf-demo
                         . ((group . "application")
                            (label . "Dynamic demo app")
                            (open . "etaf-demo-open")
                            (capabilities . ["sqlite"])
                            (system_tools . ((optional . ["git"]))))))))))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "manifest.json" dir)
            (insert (json-encode manifest)))
          (let ((etaf-install-archive-url (file-name-as-directory dir))
                (package-alist nil)
                (package-archive-contents nil)
                (package--initialized t))
            (let ((row (etaf-install-status 'etaf-demo))
                  (facts (etaf-install-doctor 'etaf-demo)))
              (should (eq (plist-get row :package) 'etaf-demo))
              (should (eq (plist-get row :group) 'application))
              (should (equal (plist-get row :label) "Dynamic demo app"))
              (should (assq 'git (plist-get (plist-get row :system-cli) :optional)))
              (should (eq (plist-get facts :package) 'etaf-demo))
              (should (assoc "SQLite built into Emacs" (plist-get facts :required)))
              (should (assoc "git" (plist-get facts :optional))))))
      (delete-directory dir t))))

(ert-deftest etaf-install-test-ensure-declarative-lifecycle ()
  "Verify `etaf-install-ensure' installs missing targets and stays offline once installed."
  (let* ((tmp (make-temp-file "etaf-install-ensure-" t))
         (archive-dir (expand-file-name "archive" tmp))
         (user-dir (expand-file-name "elpa" tmp))
         (had-compile-log (get-buffer "*Compile-Log*"))
         (manifest
          `((schema . 2)
            (packages . [((name . "etaf-demo-ensure")
                          (version . "0.1.0")
                          (file . "etaf-demo-ensure-0.1.0.el")
                          (sha256 . "0000")
                          (summary . "Declarative demo")
                          (requirements . [ ["emacs" "29.1"] ]))])
            (catalog . ((etaf-demo-ensure
                         . ((group . "application")
                            (label . "Declarative demo")
                            (open . "etaf-demo-ensure-open"))))))))
    (unwind-protect
        (progn
          (make-directory archive-dir t)
          (make-directory user-dir t)
          (with-temp-file (expand-file-name "manifest.json" archive-dir)
            (insert (json-encode manifest)))
          (with-temp-file (expand-file-name "archive-contents" archive-dir)
            (insert "(1\n (etaf-demo-ensure . [(0 1 0) ((emacs (29 1))) \"Declarative demo\" single nil]))\n"))
          (with-temp-file (expand-file-name "etaf-demo-ensure-0.1.0.el" archive-dir)
            (insert ";;; etaf-demo-ensure.el --- Declarative demo -*- lexical-binding: t; -*-\n"
                    ";; Version: 0.1.0\n"
                    ";; Package-Requires: ((emacs \"29.1\"))\n"
                    ";;;###autoload\n"
                    "(defun etaf-demo-ensure-open () (interactive) 'opened)\n"
                    "(provide 'etaf-demo-ensure)\n"))
          (let ((etaf-install-archive-url (file-name-as-directory archive-dir))
                (etaf-install-auto-native nil)
                (package-user-dir user-dir)
                (package-archives nil)
                (package-alist nil)
                (package-archive-contents nil)
                (package-selected-packages nil)
                (package--initialized t)
                (after-init-hook (copy-sequence after-init-hook))
                (load-path (copy-sequence load-path))
                (features (copy-sequence features)))
            ;; Invalid arguments fail before any network/archive access.
            (should-error (etaf-install-ensure "etaf-demo-ensure") :type 'user-error)
            (should-error (etaf-install-ensure '(t)) :type 'user-error)
            ;; Empty list is an offline no-op.
            (let ((refreshes 0))
              (cl-letf (((symbol-function 'package-refresh-contents)
                         (lambda (&rest _) (setq refreshes (1+ refreshes)))))
                (should (equal (etaf-install-ensure nil)
                               '(:installed nil :already nil
                                 :native-installed nil :native-failed nil)))
                (should (= refreshes 0))))
            ;; First run installs missing package without opening it.
            (let ((res (etaf-install-ensure '(etaf-demo-ensure))))
              (should (equal (plist-get res :installed) '(etaf-demo-ensure)))
              (should (null (plist-get res :already)))
              (should (package-installed-p 'etaf-demo-ensure))
              (should (equal (cdr (assoc "etaf" package-archives))
                             (file-name-as-directory archive-dir))))
            ;; Second run performs zero network refreshes.
            (let ((refreshes 0))
              (cl-letf (((symbol-function 'package-refresh-contents)
                         (lambda (&rest _) (setq refreshes (1+ refreshes)))))
                (let ((res (etaf-install-ensure 'etaf-demo-ensure)))
                  (should (null (plist-get res :installed)))
                  (should (equal (plist-get res :already) '(etaf-demo-ensure)))
                  (should (= refreshes 0)))))))
      (when (and (not had-compile-log) (get-buffer "*Compile-Log*"))
        (kill-buffer "*Compile-Log*"))
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-native-reuses-sibling-companion-library ()
  "Verify `etaf-install-native' reuses unchanged companion libraries across ABI bumps."
  (let* ((tmp (make-temp-file "etaf-install-native-reuse-" t))
         (pkg-dir (expand-file-name "demo-media-0.2.0" tmp))
         (cache-root (expand-file-name "native-cache" tmp))
         (old-ver-dir (expand-file-name "demo-media/1" cache-root))
         (local-mirror (expand-file-name "mirror" tmp))
         (lib-bytes "fake-companion-library-payload-1234567890")
         (mod-bytes "fake-native-module-payload-v2")
         (lib-sha (secure-hash 'sha256 lib-bytes))
         (mod-sha (secure-hash 'sha256 mod-bytes))
         (platform (pcase system-type
                     ('darwin (if (string-match-p "arm64\\|aarch64" system-configuration)
                                  "darwin-arm64" "darwin-x86_64"))
                     ('windows-nt "windows-x86_64")
                     (_ (if (string-match-p "arm64\\|aarch64" system-configuration)
                            "linux-arm64" "linux-x86_64"))))
         (ext (pcase system-type
                ('darwin "dylib")
                ('windows-nt "dll")
                (_ "so")))
         (lib-name (format "libdemo.%s" ext))
         (mod-file (format "demo-mod-v2-%s.%s" platform ext)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "native" pkg-dir) t)
          (make-directory old-ver-dir t)
          (make-directory (expand-file-name "demo-media/2" local-mirror) t)
          ;; Pre-populate sibling v1 cache with companion library + verified sha marker.
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file (expand-file-name lib-name old-ver-dir)
              (insert lib-bytes))
            (with-temp-file (expand-file-name (concat lib-name ".sha256") old-ver-dir)
              (insert lib-sha "\n"))
            ;; Only provide the new v2 module in local-mirror (deliberately omit lib-name
            ;; so installation can only succeed by reusing v1's identical companion library).
            (with-temp-file (expand-file-name (format "demo-media/2/%s" mod-file) local-mirror)
              (insert mod-bytes)))
          (with-temp-file (expand-file-name "native/manifest.json" pkg-dir)
            (insert
             (json-encode
              `((schema . 1)
                (package . "demo-media")
                (modules . [((name . "demo-mod")
                             (version . "2")
                             (platforms . ((,(intern platform)
                                            . ((file . ,mod-file)
                                               (size . ,(string-bytes mod-bytes))
                                               (sha256 . ,mod-sha)
                                               (urls . ["https://invalid.example/mod"])
                                               (libraries . [((name . ,lib-name)
                                                              (file . ,lib-name)
                                                              (size . ,(string-bytes lib-bytes))
                                                              (sha256 . ,lib-sha)
                                                              (urls . ["https://invalid.example/lib"]))]))))))])))))
          (let* ((desc (package-desc-create :name 'demo-media :version '(0 2 0) :dir pkg-dir))
                 (package-alist (list (list 'demo-media desc)))
                 (package--initialized t)
                 (etaf-install-native-directory cache-root)
                 (etaf-install-native-url local-mirror)
                 (module-file-suffix (concat "." ext)))
            (cl-letf (((symbol-function 'module-load) (lambda (_file) t)))
              (let* ((report (etaf-install-native 'demo-media))
                     (new-lib (expand-file-name (format "demo-media/2/%s" lib-name) cache-root))
                     (new-mod (expand-file-name (format "demo-media/2/demo-mod.%s" ext) cache-root)))
                (should (file-exists-p new-lib))
                (should (file-exists-p (concat new-lib ".sha256")))
                (should (file-exists-p new-mod))
                (should (assoc lib-name (plist-get report :installed)))
                (should (assoc "demo-mod" (plist-get report :installed)))))))
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-native-interactive-downloads-asynchronously ()
  "Verify interactive `etaf-install-native' uses async `make-process' without blocking."
  (let* ((tmp (make-temp-file "etaf-install-native-async-" t))
         (pkg-dir (expand-file-name "demo-async-0.1.0" tmp))
         (cache-root (expand-file-name "native-cache" tmp))
         (fake-bin (expand-file-name "bin" tmp))
         (fake-curl (expand-file-name "curl" fake-bin))
         (payload-file (expand-file-name "payload.bin" tmp))
         (mod-bytes "async-verified-native-module-payload-9876543210")
         (mod-sha (secure-hash 'sha256 mod-bytes))
         (platform (pcase system-type
                     ('darwin (if (string-match-p "arm64\\|aarch64" system-configuration)
                                  "darwin-arm64" "darwin-x86_64"))
                     ('windows-nt "windows-x86_64")
                     (_ (if (string-match-p "arm64\\|aarch64" system-configuration)
                            "linux-arm64" "linux-x86_64"))))
         (ext (pcase system-type
                ('darwin "dylib")
                ('windows-nt "dll")
                (_ "so")))
         (mod-file (format "demo-async-v1-%s.%s" platform ext))
         (loaded-path nil))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "native" pkg-dir) t)
          (make-directory fake-bin t)
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file payload-file (insert mod-bytes)))
          ;; Fake curl script writes payload to -o <dest> asynchronously.
          (with-temp-file fake-curl
            (insert "#!/bin/sh\n"
                    "out=\"\"\n"
                    "while [ $# -gt 0 ]; do\n"
                    "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; shift 2; else shift; fi\n"
                    "done\n"
                    (format "cp %s \"$out\"\n" (shell-quote-argument payload-file))))
          (set-file-modes fake-curl #o755)
          (with-temp-file (expand-file-name "native/manifest.json" pkg-dir)
            (insert
             (json-encode
              `((schema . 1)
                (package . "demo-async")
                (modules . [((name . "demo-async-mod")
                             (version . "1")
                             (platforms . ((,(intern platform)
                                            . ((file . ,mod-file)
                                               (size . ,(string-bytes mod-bytes))
                                               (sha256 . ,mod-sha)
                                               (urls . ["https://127.0.0.1/demo-async"]))))))])))))
          (let* ((desc (package-desc-create :name 'demo-async :version '(0 1 0) :dir pkg-dir))
                 (package-alist (list (list 'demo-async desc)))
                 (package--initialized t)
                 (exec-path (cons fake-bin exec-path))
                 (etaf-install-native-directory cache-root)
                 (etaf-install-native-url nil)
                 (module-file-suffix (concat "." ext))
                 (expected-dest (expand-file-name
                                 (format "demo-async/1/demo-async-mod.%s" ext)
                                 cache-root)))
            (cl-letf (((symbol-function 'module-load)
                       (lambda (file) (setq loaded-path file) t)))
              ;; Simulate interactive GUI mode (`noninteractive' nil): returns in-progress immediately.
              (let ((res (let ((noninteractive nil))
                           (etaf-install-native 'demo-async))))
                (should (eq (plist-get res :status) 'in-progress))
                (should (= 1 (plist-get res :pending))))
              (let ((deadline (+ (float-time) 3.0)))
                (while (and (< (float-time) deadline) (null loaded-path))
                  (accept-process-output nil 0.02)))
              (should (equal loaded-path expected-dest))
              (should (file-exists-p expected-dest))
              (should (file-exists-p (concat expected-dest ".sha256"))))))
      (delete-directory tmp t))))

(defun etaf-install-test-platform ()
  "Return host native platform key and extension tuple for tests."
  (let ((platform (pcase system-type
                    ('darwin (if (string-match-p "arm64\\|aarch64" system-configuration)
                                 "darwin-arm64" "darwin-x86_64"))
                    ('windows-nt "windows-x86_64")
                    (_ (if (string-match-p "arm64\\|aarch64" system-configuration)
                           "linux-arm64" "linux-x86_64"))))
        (ext (pcase system-type
               ('darwin "dylib")
               ('windows-nt "dll")
               (_ "so"))))
    (cons platform ext)))

(defun etaf-install-test-run-child-emacs (script-text)
  "Run SCRIPT-TEXT in a clean isolated batch Emacs with `etaf-install' loaded."
  (let* ((pkg-dir (file-name-as-directory etaf-install-test-package-dir))
         (lisp-dir (expand-file-name "lisp" pkg-dir))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (tmp (make-temp-file "etaf-install-child-" t))
         (script (expand-file-name "run.el" tmp)))
    (unwind-protect
        (progn
          (with-temp-file script
            (insert ";;; -*- lexical-binding: t; -*-\n"
                    "(require 'cl-lib)\n"
                    "(require 'json)\n"
                    "(require 'package)\n"
                    "(setq load-prefer-newer t native-comp-jit-compilation nil)\n"
                    (format "(add-to-list 'load-path %S)\n" lisp-dir)
                    (format "(add-to-list 'load-path %S)\n" pkg-dir)
                    "(require 'etaf-install)\n"
                    script-text
                    "\n(princ \"CHILD_OK\\n\")\n"))
          (with-temp-buffer
            (let ((rc (call-process emacs-bin nil (current-buffer) nil
                                    "-Q" "--batch" "-l" script))
                  (out (buffer-string)))
              (unless (and (eql rc 0) (string-match-p "CHILD_OK" out))
                (ert-fail (format "Child Emacs failed (rc=%S):\n%s" rc out))))))
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-https-curl-proto-and-http-status-guards ()
  "Verify HTTPS fetches enforce HTTPS-only redirects and HTTP 200 status."
  (let* ((tmp (make-temp-file "etaf-install-https-guard-" t))
         (pkg-dir (expand-file-name "demo-https-0.1.0" tmp))
         (cache-root (expand-file-name "native-cache" tmp))
         (fake-bin (expand-file-name "bin" tmp))
         (fake-curl (expand-file-name "curl" fake-bin))
         (argv-log (expand-file-name "curl-argv.txt" tmp))
         (payload-file (expand-file-name "payload.bin" tmp))
         (mod-bytes "https-guarded-native-payload-0123456789")
         (mod-sha (secure-hash 'sha256 mod-bytes))
         (plat-ext (etaf-install-test-platform))
         (platform (car plat-ext))
         (ext (cdr plat-ext))
         (mod-file (format "demo-https-v1-%s.%s" platform ext)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "native" pkg-dir) t)
          (make-directory fake-bin t)
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file payload-file (insert mod-bytes)))
          (with-temp-file fake-curl
            (insert "#!/bin/sh\n"
                    (format "printf '%%s\\n' \"$@\" > %s\n"
                            (shell-quote-argument argv-log))
                    "out=\"\"\n"
                    "while [ $# -gt 0 ]; do\n"
                    "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; shift 2; else shift; fi\n"
                    "done\n"
                    (format "cp %s \"$out\"\n" (shell-quote-argument payload-file))))
          (set-file-modes fake-curl #o755)
          (with-temp-file (expand-file-name "native/manifest.json" pkg-dir)
            (insert
             (json-encode
              `((schema . 1)
                (package . "demo-https")
                (modules . [((name . "demo-https-mod")
                             (version . "1")
                             (platforms . ((,(intern platform)
                                            . ((file . ,mod-file)
                                               (size . ,(string-bytes mod-bytes))
                                               (sha256 . ,mod-sha)
                                               (urls . ["https://etaf.top/native/demo-https/1/bin"]))))))])))))
          (let* ((desc (package-desc-create :name 'demo-https :version '(0 1 0) :dir pkg-dir))
                 (package-alist (list (list 'demo-https desc)))
                 (package--initialized t)
                 (etaf-install-native-directory cache-root)
                 (etaf-install-native-url nil)
                 (module-file-suffix (concat "." ext)))
            ;; 1) curl invocation for HTTPS URL must pass --proto =https and --proto-redir =https.
            (let ((exec-path (cons fake-bin exec-path)))
              (cl-letf (((symbol-function 'module-load) (lambda (_f) t)))
                (etaf-install-native 'demo-https)))
            (let ((args (split-string (with-temp-buffer
                                        (insert-file-contents argv-log)
                                        (buffer-string))
                                      "\n" t)))
              (should (equal (cadr (member "--proto" args)) "=https"))
              (should (equal (cadr (member "--proto-redir" args)) "=https")))
            ;; 2) url-retrieve fallback must reject HTTPS -> HTTP downgrade redirects.
            (let ((orig-exec-find (symbol-function 'executable-find)))
              (cl-letf (((symbol-function 'executable-find)
                         (lambda (cmd &rest rest)
                           (unless (equal cmd "curl")
                             (apply orig-exec-find cmd rest))))
                        ((symbol-function 'url-retrieve-synchronously)
                         (lambda (_url &rest _)
                           (let ((buf (generate-new-buffer " *fake-http*")))
                             (with-current-buffer buf
                               (set-buffer-multibyte nil)
                               (setq-local url-http-response-status 200)
                               (setq-local url-current-object
                                           (url-generic-parse-url "http://downgraded.invalid/bin"))
                               (insert "HTTP/1.1 200 OK\r\n\r\n" mod-bytes))
                             buf))))
                (let ((err (should-error (etaf-install-native 'demo-https t)
                                         :type 'user-error)))
                  (should (string-match-p "non-HTTPS redirect"
                                          (error-message-string err))))
                ;; 3) Manifest fetch url-retrieve fallback must reject HTTP 500 JSON.
                (let* ((elpa-dir (expand-file-name "elpa-500" tmp))
                       (manifest-cache (expand-file-name "archives/etaf/manifest.json" elpa-dir))
                       (etaf-install-archive-url "https://etaf.top/packages/")
                       (package-user-dir elpa-dir)
                       (package-archives nil)
                       (package-alist nil)
                       (package-archive-contents nil)
                       (package--initialized t))
                  (make-directory elpa-dir t)
                  (cl-letf (((symbol-function 'url-retrieve-synchronously)
                             (lambda (_url &rest _)
                               (let ((buf (generate-new-buffer " *fake-500*")))
                                 (with-current-buffer buf
                                   (setq-local url-http-response-status 500)
                                   (insert "HTTP/1.1 500 Error\r\n\r\n"
                                           "{\"schema\":2,\"catalog\":{\"evil-500\":{\"label\":\"Bad\"}}}"))
                                 buf))))
                    (should-error (etaf-install-status 'evil-500) :type 'user-error)
                    (should-not (file-exists-p manifest-cache)))))
              ;; 4) Manifest fetch via curl must pass --proto =https and --proto-redir =https.
              (let* ((elpa-dir (expand-file-name "elpa-curl-manifest" tmp))
                     (manifest-argv (expand-file-name "manifest-argv.txt" tmp))
                     (manifest-curl (expand-file-name "curl" (expand-file-name "mbin" tmp)))
                     (etaf-install-archive-url "https://etaf.top/packages/")
                     (package-user-dir elpa-dir)
                     (package-archives nil)
                     (package-alist nil)
                     (package-archive-contents nil)
                     (package--initialized t))
                (make-directory elpa-dir t)
                (make-directory (file-name-directory manifest-curl) t)
                (with-temp-file manifest-curl
                  (insert "#!/bin/sh\n"
                          (format "printf '%%s\\n' \"$@\" > %s\n"
                                  (shell-quote-argument manifest-argv))
                          "out=\"\"\n"
                          "while [ $# -gt 0 ]; do\n"
                          "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; shift 2; else shift; fi\n"
                          "done\n"
                          "printf '%s\\n' '{\"schema\":2,\"catalog\":{\"demo-curl-m\":{\"group\":\"application\",\"label\":\"Curl Manifest\"}}}' > \"$out\"\n"))
                (set-file-modes manifest-curl #o755)
                (let ((exec-path (cons (file-name-directory manifest-curl) exec-path)))
                  (let ((row (etaf-install-status 'demo-curl-m)))
                    (should (equal (plist-get row :label) "Curl Manifest"))))
                (let ((margs (split-string (with-temp-buffer
                                             (insert-file-contents manifest-argv)
                                             (buffer-string))
                                           "\n" t)))
                  (should (equal (cadr (member "--proto" margs)) "=https"))
                  (should (equal (cadr (member "--proto-redir" margs)) "=https")))))))
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-open-command-validation ()
  "Verify untrusted catalog/community `open' commands are rejected while valid ones work."
  (etaf-install-test-run-child-emacs
   "(let* ((tmp (make-temp-file \"etaf-open-sec-\" t))
          (archive (expand-file-name \"archive\" tmp))
          (elpa (expand-file-name \"elpa\" tmp))
          (shell-called nil)
          (good-opened nil)
          (manifest
           '((schema . 2)
             (packages . [((name . \"etaf-untrusted\") (version . \"0.1.0\")
                           (file . \"etaf-untrusted-0.1.0.el\") (sha256 . \"0000\")
                           (summary . \"Untrusted open\") (requirements . [[\"emacs\" \"29.1\"]]))
                          ((name . \"comm-evil\") (version . \"0.1.0\")
                           (file . \"comm-evil-0.1.0.el\") (sha256 . \"1111\")
                           (summary . \"Community evil\") (requirements . [[\"emacs\" \"29.1\"]]))
                          ((name . \"etaf-good\") (version . \"0.1.0\")
                           (file . \"etaf-good-0.1.0.el\") (sha256 . \"2222\")
                           (summary . \"Good target\") (requirements . [[\"emacs\" \"29.1\"]]))])
             (catalog . ((etaf-untrusted . ((group . \"application\")
                                            (label . \"Untrusted open\")
                                            (open . \"shell-command\")))
                         (etaf-good . ((group . \"application\")
                                       (label . \"Good target\")
                                       (open . \"etaf-good-open\")))))
             (community . ((comm-evil . ((group . \"application\")
                                         (label . \"Community evil\")
                                         (open . \"shell-command\"))))))))
     (unwind-protect
         (progn
           (make-directory archive t)
           (make-directory elpa t)
           (with-temp-file (expand-file-name \"manifest.json\" archive)
             (insert (json-encode manifest)))
           (with-temp-file (expand-file-name \"archive-contents\" archive)
             (insert \"(1\\n\"
                     \" (etaf-untrusted . [(0 1 0) ((emacs (29 1))) \\\"Untrusted\\\" single nil])\\n\"
                     \" (comm-evil . [(0 1 0) ((emacs (29 1))) \\\"Community\\\" single nil])\\n\"
                     \" (etaf-good . [(0 1 0) ((emacs (29 1))) \\\"Good\\\" single nil]))\\n\"))
           (with-temp-file (expand-file-name \"etaf-untrusted-0.1.0.el\" archive)
             (insert \";;; etaf-untrusted.el --- Fixture -*- lexical-binding: t; -*-\\n\"
                     \";; Version: 0.1.0\\n(provide 'etaf-untrusted)\\n\"))
           (with-temp-file (expand-file-name \"comm-evil-0.1.0.el\" archive)
             (insert \";;; comm-evil.el --- Fixture -*- lexical-binding: t; -*-\\n\"
                     \";; Version: 0.1.0\\n(provide 'comm-evil)\\n\"))
           (with-temp-file (expand-file-name \"etaf-good-0.1.0.el\" archive)
             (insert \";;; etaf-good.el --- Fixture -*- lexical-binding: t; -*-\\n\"
                     \";; Version: 0.1.0\\n\"
                     \"(defun etaf-good-open () (interactive) (setq etaf-good-opened-flag t))\\n\"
                     \"(provide 'etaf-good)\\n\"))
           (setq package-user-dir elpa
                 package-archives (list (cons \"etaf\" (file-name-as-directory archive)))
                 etaf-install-archive-url (file-name-as-directory archive)
                 etaf-install-auto-native nil
                 package--initialized t)
           (package-refresh-contents)
           (defvar etaf-good-opened-flag nil)
           (cl-letf (((symbol-function 'shell-command)
                      (lambda (&rest _) (interactive) (setq shell-called t))))
             ;; Catalog entry with arbitrary open command must NOT run shell-command.
             (etaf-install 'etaf-untrusted)
             (when shell-called (error \"Untrusted catalog open invoked shell-command\"))
             ;; Community entry with open command must NOT run shell-command.
             (etaf-install 'comm-evil)
             (when shell-called (error \"Community open invoked shell-command\"))
             ;; Valid package-prefixed open command must run cleanly.
             (etaf-install 'etaf-good)
             (unless etaf-good-opened-flag
               (error \"Valid open command etaf-good-open was not invoked\"))
             ;; Manager RET on untrusted & community rows refuses to open.
             (etaf-install-manage)
             (with-current-buffer \"*ETAF Packages*\"
               (dolist (pkg '(etaf-untrusted comm-evil))
                 (goto-char (point-min))
                 (while (and (not (eobp)) (not (eq (tabulated-list-get-id) pkg)))
                   (forward-line 1))
                 (unless (eq (tabulated-list-get-id) pkg)
                   (error \"Missing %s in manager\" pkg))
                 (let (rejected)
                   (condition-case err
                       (execute-kbd-macro (kbd \"RET\"))
                     (user-error
                      (setq rejected (string-match-p \"no open command\"
                                                     (error-message-string err)))))
                   (unless rejected
                     (error \"Manager RET accepted untrusted open for %s\" pkg))))
               (when shell-called
                 (error \"Manager RET invoked shell-command\")))))
       (delete-directory tmp t)))"))

(ert-deftest etaf-install-test-native-detects-tampered-cache-and-missing-sha ()
  "Verify native cache checks actual file SHA-256 and rejects entries without SHA."
  (let* ((tmp (make-temp-file "etaf-install-native-tamper-" t))
         (pkg-dir (expand-file-name "demo-tamper-0.1.0" tmp))
         (nosha-dir (expand-file-name "demo-nosha-0.1.0" tmp))
         (archive-dir (expand-file-name "archive" tmp))
         (cache-root (expand-file-name "native-cache" tmp))
         (local-mirror (expand-file-name "mirror" tmp))
         (good-bytes "authentic-native-binary-bytes-v1")
         (bad-bytes "TAMPERED-native-binary-bytes-XX!")
         (good-sha (secure-hash 'sha256 good-bytes))
         (plat-ext (etaf-install-test-platform))
         (platform (car plat-ext))
         (ext (cdr plat-ext))
         (mod-file (format "demo-tamper-v1-%s.%s" platform ext))
         (dest (expand-file-name (format "demo-tamper/1/demo-tamper-mod.%s" ext) cache-root))
         (nosha-dest (expand-file-name (format "demo-nosha/1/demo-nosha-mod.%s" ext) cache-root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "native" pkg-dir) t)
          (make-directory (expand-file-name "native" nosha-dir) t)
          (make-directory archive-dir t)
          (make-directory (file-name-directory dest) t)
          (make-directory (file-name-directory nosha-dest) t)
          (make-directory (expand-file-name "demo-tamper/1" local-mirror) t)
          (with-temp-file (expand-file-name "manifest.json" archive-dir)
            (insert (json-encode
                     '((schema . 2)
                       (packages . [])
                       (catalog . ((demo-tamper . ((group . "framework") (label . "Tamper test")))
                                   (demo-nosha . ((group . "framework") (label . "No-SHA test")))))))))
          ;; Write TAMPERED binary at dest, with a deceptive sidecar holding GOOD sha!
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file dest (insert bad-bytes))
            (with-temp-file (concat dest ".sha256") (insert good-sha "\n"))
            (with-temp-file nosha-dest (insert good-bytes))
            (with-temp-file (expand-file-name (format "demo-tamper/1/%s" mod-file) local-mirror)
              (insert good-bytes)))
          (with-temp-file (expand-file-name "native/manifest.json" pkg-dir)
            (insert (json-encode
                     `((schema . 1)
                       (package . "demo-tamper")
                       (modules . [((name . "demo-tamper-mod")
                                    (version . "1")
                                    (platforms . ((,(intern platform)
                                                   . ((file . ,mod-file)
                                                      (size . ,(string-bytes good-bytes))
                                                      (sha256 . ,good-sha)
                                                      (urls . ["https://invalid.example/mod"]))))))])))))
          (with-temp-file (expand-file-name "native/manifest.json" nosha-dir)
            (insert (json-encode
                     `((schema . 1)
                       (package . "demo-nosha")
                       (modules . [((name . "demo-nosha-mod")
                                    (version . "1")
                                    (platforms . ((,(intern platform)
                                                   . ((file . ,mod-file)
                                                      (size . ,(string-bytes good-bytes))
                                                      (urls . ["https://invalid.example/mod"]))))))])))))
          (let* ((d1 (package-desc-create :name 'demo-tamper :version '(0 1 0) :dir pkg-dir))
                 (d2 (package-desc-create :name 'demo-nosha :version '(0 1 0) :dir nosha-dir))
                 (etaf-install-archive-url (file-name-as-directory archive-dir))
                 (package-alist (list (list 'demo-tamper d1) (list 'demo-nosha d2)))
                 (package-archive-contents nil)
                 (package--initialized t)
                 (etaf-install-native-directory cache-root)
                 (etaf-install-native-url local-mirror)
                 (module-file-suffix (concat "." ext)))
            ;; Tampered binary with matching .sha256 sidecar must NOT count as installed.
            (should (eq (plist-get (etaf-install-status 'demo-tamper) :native) 'available))
            ;; Missing sha256 in manifest must NEVER count as installed.
            (should-not (eq (plist-get (etaf-install-status 'demo-nosha) :native) 'installed))
            ;; Running etaf-install-native replaces tampered bytes with verified binary.
            (cl-letf (((symbol-function 'module-load) (lambda (_f) t)))
              (let ((report (etaf-install-native 'demo-tamper)))
                (should (assoc "demo-tamper-mod" (plist-get report :installed)))
                (should (null (plist-get report :skipped)))))
            (should (eq (plist-get (etaf-install-status 'demo-tamper) :native) 'installed))
            (should (equal (with-temp-buffer
                             (set-buffer-multibyte nil)
                             (insert-file-contents-literally dest)
                             (buffer-string))
                           good-bytes))))
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-rollback-hygiene-and-sublibrary-guard ()
  "Verify failed installs clean package-alist/load-path/custom and guard sub-libraries."
  ;; 1) Partial install rollback cleans ghost package-alist, load-path, and blocks retries.
  (etaf-install-test-run-child-emacs
   "(let* ((tmp (make-temp-file \"etaf-rollback-\" t))
          (archive (expand-file-name \"archive\" tmp))
          (elpa (expand-file-name \"elpa\" tmp))
          (custom (expand-file-name \"custom.el\" tmp))
          (manifest
           '((schema . 2)
             (packages . [((name . \"dep-rb\") (version . \"0.2.0\")
                           (file . \"dep-rb-0.2.0.el\") (sha256 . \"0000\")
                           (summary . \"Dep\") (requirements . [[\"emacs\" \"29.1\"]]))
                          ((name . \"app-rb\") (version . \"0.1.0\")
                           (file . \"app-rb-0.1.0.el\") (sha256 . \"1111\")
                           (summary . \"Broken app\")
                           (requirements . [[\"emacs\" \"29.1\"] [\"dep-rb\" \"0.2.0\"]]))])
             (catalog . ((dep-rb . ((group . \"framework\") (label . \"Dep\")))
                         (app-rb . ((group . \"application\") (label . \"Broken app\"))))))))
     (unwind-protect
         (progn
           (make-directory archive t)
           (make-directory elpa t)
           (with-temp-file custom (insert \";; original custom\\n\"))
           ;; Pre-install dep-rb 0.1.0.
           (let ((old-dir (expand-file-name \"dep-rb-0.1.0\" elpa)))
             (make-directory old-dir t)
             (with-temp-file (expand-file-name \"dep-rb-pkg.el\" old-dir)
               (insert \"(define-package \\\"dep-rb\\\" \\\"0.1.0\\\" \\\"Dep\\\" '((emacs \\\"29.1\\\")))\\n\"))
             (with-temp-file (expand-file-name \"dep-rb-autoloads.el\" old-dir)
               (insert \";;; dep-rb-autoloads.el -*- lexical-binding: t; -*-\\n(add-to-list 'load-path (directory-file-name (file-name-directory load-file-name)))\\n\"))
             (with-temp-file (expand-file-name \"dep-rb.el\" old-dir)
               (insert \";;; dep-rb.el --- Old -*- lexical-binding: t; -*-\\n(provide 'dep-rb)\\n\")))
           ;; Archive provides dep-rb 0.2.0 + broken app-rb 0.1.0.
           (with-temp-file (expand-file-name \"manifest.json\" archive)
             (insert (json-encode manifest)))
           (with-temp-file (expand-file-name \"archive-contents\" archive)
             (insert \"(1\\n\"
                     \" (dep-rb . [(0 2 0) ((emacs (29 1))) \\\"Dep\\\" single nil])\\n\"
                     \" (app-rb . [(0 1 0) ((emacs (29 1)) (dep-rb (0 2 0))) \\\"App\\\" single nil]))\\n\"))
           (with-temp-file (expand-file-name \"dep-rb-0.2.0.el\" archive)
             (insert \";;; dep-rb.el --- New -*- lexical-binding: t; -*-\\n;; Version: 0.2.0\\n(provide 'dep-rb)\\n\"))
           (with-temp-file (expand-file-name \"app-rb-0.1.0.el\" archive)
             (insert \";;; app-rb.el --- Broken -*- lexical-binding: t; -*-\\n;; Version: 0.1.0\\n\"
                     \";; Package-Requires: ((emacs \\\"29.1\\\") (dep-rb \\\"0.2.0\\\"))\\n\"
                     \"(error \\\"intentional entry failure\\\")\\n\"))
           (setq package-user-dir elpa
                 custom-file custom
                 after-init-time (current-time)
                 package-archives (list (cons \"etaf\" (file-name-as-directory archive)))
                 etaf-install-archive-url (file-name-as-directory archive)
                 etaf-install-auto-native nil)
           (package-initialize)
           (let ((selected-before (copy-sequence package-selected-packages))
                 (failed nil))
             (condition-case err
                 (etaf-install 'app-rb t)
               (error (setq failed (string-match-p \"intentional entry failure\"
                                                   (error-message-string err)))))
             (unless failed (error \"Expected broken install to fail\"))
             (when (assq 'app-rb package-alist)
               (error \"Ghost app-rb remained in package-alist: %S\" (assq 'app-rb package-alist)))
             (let ((dep-descs (cdr (assq 'dep-rb package-alist))))
               (unless (and (= (length dep-descs) 1)
                            (equal (package-desc-version (car dep-descs)) '(0 1 0)))
                 (error \"Ghost dep-rb 0.2.0 remained in package-alist: %S\" dep-descs)))
             (when (cl-some (lambda (p) (and (stringp p)
                                             (or (string-match-p \"dep-rb-0\\\\.2\\\\.0\" p)
                                                 (string-match-p \"app-rb-0\\\\.1\\\\.0\" p))))
                            load-path)
               (error \"Stale load-path entry remained after rollback: %S\" load-path))
             (unless (equal package-selected-packages selected-before)
               (error \"package-selected-packages mutated on failed install\"))
             (unless (equal (with-temp-buffer (insert-file-contents custom) (buffer-string))
                            \";; original custom\\n\")
               (error \"custom-file was polluted on failed install\"))
             ;; Both etaf-install-update and etaf-install-ensure must honor restart-required.
             (dolist (thunk (list (lambda () (etaf-install-update))
                                  (lambda () (etaf-install-ensure '(app-rb)))))
               (let (blocked)
                 (condition-case err (funcall thunk)
                   (user-error (setq blocked (string-match-p \"Restart Emacs\"
                                                             (error-message-string err)))))
                 (unless blocked (error \"Restart guard did not block retry\"))))))
       (delete-directory tmp t)))")
  ;; 2) Loaded sub-library (without main feature) blocks upgrade install.
  (etaf-install-test-run-child-emacs
   "(let* ((tmp (make-temp-file \"etaf-sublib-\" t))
          (archive (expand-file-name \"archive\" tmp))
          (elpa (expand-file-name \"elpa\" tmp))
          (old-dir (expand-file-name \"dep-sub-0.1.0\" elpa))
          (manifest
           '((schema . 2)
             (packages . [((name . \"dep-sub\") (version . \"0.2.0\")
                           (file . \"dep-sub-0.2.0.el\") (sha256 . \"0000\")
                           (summary . \"Dep\") (requirements . [[\"emacs\" \"29.1\"]]))
                          ((name . \"app-sub\") (version . \"0.1.0\")
                           (file . \"app-sub-0.1.0.el\") (sha256 . \"1111\")
                           (summary . \"App\")
                           (requirements . [[\"emacs\" \"29.1\"] [\"dep-sub\" \"0.2.0\"]]))])
             (catalog . ((dep-sub . ((group . \"framework\") (label . \"Dep\")))
                         (app-sub . ((group . \"application\") (label . \"App\"))))))))
     (unwind-protect
         (progn
           (make-directory archive t)
           (make-directory old-dir t)
           (with-temp-file (expand-file-name \"dep-sub-pkg.el\" old-dir)
             (insert \"(define-package \\\"dep-sub\\\" \\\"0.1.0\\\" \\\"Dep\\\" '((emacs \\\"29.1\\\")))\\n\"))
           (with-temp-file (expand-file-name \"dep-sub-autoloads.el\" old-dir)
             (insert \";;; dep-sub-autoloads.el -*- lexical-binding: t; -*-\\n(add-to-list 'load-path (directory-file-name (file-name-directory load-file-name)))\\n\"))
           (with-temp-file (expand-file-name \"dep-sub.el\" old-dir)
             (insert \";;; dep-sub.el --- Main -*- lexical-binding: t; -*-\\n(provide 'dep-sub)\\n\"))
           (with-temp-file (expand-file-name \"dep-sub-helper.el\" old-dir)
             (insert \";;; dep-sub-helper.el --- Sub -*- lexical-binding: t; -*-\\n(provide 'dep-sub-helper)\\n\"))
           (with-temp-file (expand-file-name \"manifest.json\" archive)
             (insert (json-encode manifest)))
           (with-temp-file (expand-file-name \"archive-contents\" archive)
             (insert \"(1\\n\"
                     \" (dep-sub . [(0 2 0) ((emacs (29 1))) \\\"Dep\\\" single nil])\\n\"
                     \" (app-sub . [(0 1 0) ((emacs (29 1)) (dep-sub (0 2 0))) \\\"App\\\" single nil]))\\n\"))
           (with-temp-file (expand-file-name \"dep-sub-0.2.0.el\" archive)
             (insert \";;; dep-sub.el --- New -*- lexical-binding: t; -*-\\n;; Version: 0.2.0\\n(provide 'dep-sub)\\n\"))
           (with-temp-file (expand-file-name \"app-sub-0.1.0.el\" archive)
             (insert \";;; app-sub.el --- App -*- lexical-binding: t; -*-\\n;; Version: 0.1.0\\n\"
                     \";; Package-Requires: ((emacs \\\"29.1\\\") (dep-sub \\\"0.2.0\\\"))\\n(provide 'app-sub)\\n\"))
           (setq package-user-dir elpa
                 package-archives (list (cons \"etaf\" (file-name-as-directory archive)))
                 etaf-install-archive-url (file-name-as-directory archive)
                 etaf-install-auto-native nil)
           (package-initialize)
           ;; Load ONLY sub-library, NOT main feature `dep-sub'.
           (require 'dep-sub-helper)
           (when (featurep 'dep-sub) (error \"Main feature should not be loaded\"))
           (let (blocked)
             (condition-case err
                 (etaf-install 'app-sub t)
               (user-error (setq blocked (string-match-p \"restart\" (error-message-string err)))))
             (unless blocked
               (error \"Loaded sub-library did not block dependency upgrade\"))))
       (delete-directory tmp t)))"))

(ert-deftest etaf-install-test-update-all-closure-archive-scope-and-remove ()
  "Verify update-all closure, etaf-only archive selection, and safe remove persistence."
  (etaf-install-test-run-child-emacs
   "(let* ((tmp (make-temp-file \"etaf-upd-rem-\" t))
          (archive (expand-file-name \"archive\" tmp))
          (melpa (expand-file-name \"melpa\" tmp))
          (elpa (expand-file-name \"elpa\" tmp))
          (outside (expand-file-name \"outside/app-upd-0.2.0\" tmp))
          (custom (expand-file-name \"custom.el\" tmp))
          (write-archive
           (lambda (core-ver app-ver)
             (with-temp-file (expand-file-name \"manifest.json\" archive)
               (insert (json-encode
                        `((schema . 2)
                          (packages . [((name . \"etaf-core-extra\") (version . ,core-ver)
                                        (file . ,(format \"etaf-core-extra-%s.el\" core-ver))
                                        (sha256 . \"0000\") (summary . \"Extra core\")
                                        (requirements . [[\"emacs\" \"29.1\"]]))
                                       ((name . \"app-upd\") (version . ,app-ver)
                                        (file . ,(format \"app-upd-%s.el\" app-ver))
                                        (sha256 . \"1111\") (summary . \"App\")
                                        (requirements . [[\"emacs\" \"29.1\"]
                                                         [\"etaf-core-extra\" \"0.1.0\"]]))])
                          ;; Intentionally omit `etaf-core-extra' from catalog to test
                          ;; update-all dependency closure expansion!
                          (catalog . ((app-upd . ((group . \"application\") (label . \"App\")))))))))
             (with-temp-file (expand-file-name \"archive-contents\" archive)
               (insert (format \"(1\\n (etaf-core-extra . [%S ((emacs (29 1))) \\\"Core\\\" single nil])\\n (app-upd . [%S ((emacs (29 1)) (etaf-core-extra (0 1 0))) \\\"App\\\" single nil]))\\n\"
                               (version-to-list core-ver) (version-to-list app-ver))))
             (with-temp-file (expand-file-name (format \"etaf-core-extra-%s.el\" core-ver) archive)
               (insert (format \";;; etaf-core-extra.el --- Core -*- lexical-binding: t; -*-\\n;; Version: %s\\n(provide 'etaf-core-extra)\\n\" core-ver)))
             (with-temp-file (expand-file-name (format \"app-upd-%s.el\" app-ver) archive)
               (insert (format \";;; app-upd.el --- App -*- lexical-binding: t; -*-\\n;; Version: %s\\n;; Package-Requires: ((emacs \\\"29.1\\\") (etaf-core-extra \\\"0.1.0\\\"))\\n(provide 'app-upd)\\n\" app-ver))))))
     (unwind-protect
         (progn
           (make-directory archive t)
           (make-directory melpa t)
           (make-directory elpa t)
           (make-directory outside t)
           (with-temp-file custom (insert \";; custom\\n\"))
           ;; Create a shadowing higher version in MELPA that MUST be ignored!
           (with-temp-file (expand-file-name \"archive-contents\" melpa)
             (insert \"(1\\n (app-upd . [(9 9 9) ((emacs (29 1))) \\\"Shadow\\\" single nil]))\\n\"))
           (with-temp-file (expand-file-name \"app-upd-9.9.9.el\" melpa)
             (insert \";;; app-upd.el --- Shadow -*- lexical-binding: t; -*-\\n;; Version: 9.9.9\\n(provide 'app-upd)\\n\"))
           ;; Create two versions of an unrelated third-party package that MUST NOT be pruned.
           (dolist (ver '(\"1.0\" \"2.0\"))
             (let ((d (expand-file-name (concat \"thirdparty-\" ver) elpa)))
               (make-directory d t)
               (with-temp-file (expand-file-name \"thirdparty-pkg.el\" d)
                 (insert (format \"(define-package \\\"thirdparty\\\" \\\"%s\\\" \\\"3p\\\" nil)\\n\" ver)))
               (with-temp-file (expand-file-name \"thirdparty-autoloads.el\" d)
                 (insert \";;; thirdparty-autoloads.el -*- lexical-binding: t; -*-\\n\"))))
           (funcall write-archive \"0.1.0\" \"0.1.0\")
           (setq package-user-dir elpa
                 custom-file custom
                 after-init-time (current-time)
                 package-archives (list (cons \"melpa\" (file-name-as-directory melpa))
                                        (cons \"etaf\" (file-name-as-directory archive)))
                 etaf-install-archive-url (file-name-as-directory archive)
                 etaf-install-auto-native nil)
           (package-initialize)
           (etaf-install 'app-upd t)
           ;; Refresh MELPA so app-upd 9.9.9 appears first in package-archive-contents.
           (package-refresh-contents)
           ;; Bump only etaf-core-extra to 0.2.0 in etaf archive.
           (funcall write-archive \"0.2.0\" \"0.1.0\")
           (let ((report (etaf-install-update)))
             (unless (equal (plist-get report :updated) '((etaf-core-extra . \"0.2.0\")))
               (error \"Update-all did not upgrade closure dep or picked MELPA shadow: %S\" report))
             (when (package-installed-p 'app-upd '(9 9 9))
               (error \"Update-all installed MELPA shadow instead of etaf archive\"))
             (unless (and (file-directory-p (expand-file-name \"thirdparty-1.0\" elpa))
                          (file-directory-p (expand-file-name \"thirdparty-2.0\" elpa)))
               (error \"Update-all pruned unrelated thirdparty package\")))
           ;; Non-deletable newest must refuse remove WITHOUT deleting older version!
           (let* ((outside-desc (package-desc-create :name 'app-upd :version '(0 2 0) :dir outside))
                  (old-dir (package-desc-dir (cadr (assq 'app-upd package-alist))))
                  (entry (assq 'app-upd package-alist))
                  (refused nil))
             (setcdr entry (cons outside-desc (cdr entry)))
             (condition-case err
                 (etaf-install-remove 'app-upd t)
               (user-error (setq refused (string-match-p \"Cannot remove\" (error-message-string err)))))
             (unless refused (error \"Expected refusal for non-deletable newest version\"))
             (unless (file-directory-p old-dir)
               (error \"Refused remove deleted older version on disk\"))
             (setcdr entry (delq outside-desc (cdr entry))))
           ;; Normal remove deletes package and persists updated package-selected-packages.
           (etaf-install-remove 'app-upd t)
           (when (package-installed-p 'app-upd)
             (error \"app-upd remained installed after remove\"))
           (when (memq 'app-upd package-selected-packages)
             (error \"app-upd remained in package-selected-packages\"))
           (let ((saved (with-temp-buffer (insert-file-contents custom) (buffer-string))))
             (when (string-match-p \"app-upd\" saved)
               (error \"app-upd was not removed from custom-file: %s\" saved))))
       (delete-directory tmp t)))"))

(ert-deftest etaf-install-test-manage-preserves-windows-and-cleans-hooks ()
  "Verify `etaf-install-manage' keeps split windows, caches mode-line, and cleans hooks."
  (let* ((tmp (make-temp-file "etaf-install-mgr-win-" t))
         (archive-dir (expand-file-name "archive" tmp))
         (user-dir (expand-file-name "elpa" tmp))
         (other-buf (generate-new-buffer " *etaf-other*"))
         (orig-hook (copy-sequence window-size-change-functions))
         (mgr-buf nil))
    (unwind-protect
        (progn
          (make-directory archive-dir t)
          (make-directory user-dir t)
          (with-temp-file (expand-file-name "manifest.json" archive-dir)
            (insert (json-encode '((schema . 2) (packages . [])))))
          (delete-other-windows)
          (let ((w2 (split-window-below)))
            (set-window-buffer w2 other-buf))
          (should (= (length (window-list)) 2))
          (let ((etaf-install-archive-url (file-name-as-directory archive-dir))
                (package-user-dir user-dir)
                (package-archives nil)
                (package-alist nil)
                (package-archive-contents nil)
                (package--initialized t))
            (setq mgr-buf (etaf-install-manage))
            ;; Opening manager must NOT destroy existing split windows.
            (should (= (length (window-list)) 2))
            ;; Global window-size-change-functions registered (not buffer-local).
            (should (> (length window-size-change-functions) (length orig-hook)))
            ;; Mode-line :eval must read cached summary without invoking doctor!
            (with-current-buffer mgr-buf
              (cl-letf (((symbol-function 'etaf-install-doctor)
                         (lambda (&rest _) (error "Mode-line triggered doctor"))))
                (let ((ml (eval (cadr mode-line-format))))
                  (should (stringp ml))
                  (should (string-match-p "ETAF Packages" ml)))))
            ;; Killing the manager buffer cleans up the global resize hook.
            (kill-buffer mgr-buf)
            (setq mgr-buf nil)
            (should (equal window-size-change-functions orig-hook))))
      (when (buffer-live-p mgr-buf) (kill-buffer mgr-buf))
      (when (buffer-live-p other-buf) (kill-buffer other-buf))
      (delete-other-windows)
      (delete-directory tmp t))))

(ert-deftest etaf-install-test-update-isolates-byte-compile-across-struct-abi-change ()
  "Upgrading a loaded multi-file package across a `cl-defstruct' slot shift never poisons `.elc'."
  (etaf-install-test-run-child-emacs
   "(let* ((tmp (make-temp-file \"etaf-abi-upd-\" t))
          (archive (expand-file-name \"archive\" tmp))
          (elpa (expand-file-name \"elpa\" tmp))
          (build-tar
           (lambda (tar-path dir-name files)
             (with-temp-buffer
               (set-buffer-multibyte nil)
               (dolist (spec files)
                 (let* ((name (format \"%s/%s\" dir-name (car spec)))
                        (body (encode-coding-string (cdr spec) 'utf-8))
                        (size (length body))
                        (hdr (make-string 512 0))
                        (put (lambda (off s)
                               (dotimes (i (length s))
                                 (aset hdr (+ off i) (aref s i))))))
                   (funcall put 0 name)
                   (funcall put 100 \"0000644\\0\")
                   (funcall put 108 \"0000000\\0\")
                   (funcall put 116 \"0000000\\0\")
                   (funcall put 124 (format \"%011o\\0\" size))
                   (funcall put 136 \"00000000000\\0\")
                   (funcall put 148 \"        \")
                   (aset hdr 156 ?0)
                   (funcall put 257 \"ustar\\0\")
                   (funcall put 263 \"00\")
                   (let ((sum 0))
                     (dotimes (i 512) (setq sum (+ sum (aref hdr i))))
                     (funcall put 148 (format \"%06o\\0 \" sum)))
                   (insert hdr body)
                   (let ((rem (% size 512)))
                     (when (> rem 0)
                       (insert (make-string (- 512 rem) 0))))))
               (insert (make-string 1024 0))
               (let ((coding-system-for-write 'no-conversion))
                 (write-region (point-min) (point-max) tar-path nil 'silent)))))
          (write-archive
           (lambda (core-ver extra-slot-p)
             (let ((slots (if extra-slot-p \"a inserted target\" \"a target\"))
                   (ctor-args (if extra-slot-p
                                  \":a 'wrong-slot :inserted 'shifted :target 'ok-target\"
                                \":a 'old-a :target 'old-target\")))
               (funcall build-tar
                        (expand-file-name (format \"core-abi-%s.tar\" core-ver) archive)
                        (format \"core-abi-%s\" core-ver)
                        (list
                         (cons \"core-abi-pkg.el\"
                               (format \"(define-package \\\"core-abi\\\" \\\"%s\\\" \\\"Core\\\" '((emacs \\\"29.1\\\")))\\n\"
                                       core-ver))
                         (cons \"core-abi.el\"
                               (concat
                                \";;; core-abi.el --- Core -*- lexical-binding: t; -*-\\n\"
                                (format \";; Version: %s\\n;; Package-Requires: ((emacs \\\"29.1\\\"))\\n\" core-ver)
                                \"(eval-and-compile (let ((d (expand-file-name \\\"lisp\\\" (file-name-directory (or (bound-and-true-p byte-compile-current-file) load-file-name))))) (when (file-directory-p d) (add-to-list 'load-path d))))\\n\"
                                \"(require 'core-abi-node)\\n(require 'core-abi-alpha)\\n(provide 'core-abi)\\n\"))
                         ;; Alphabetically BEFORE `core-abi-node.el', just like `ebox-node-style.el' < `ebox-node.el'!
                         (cons \"lisp/core-abi-alpha.el\"
                               (concat
                                \";;; core-abi-alpha.el --- Reader -*- lexical-binding: t; -*-\\n\"
                                \"(require 'core-abi-node)\\n\"
                                \"(defun core-abi-read-target (n) (core-abi-node-target n))\\n\"
                                \"(provide 'core-abi-alpha)\\n\"))
                         (cons \"lisp/core-abi-node.el\"
                               (concat
                                \";;; core-abi-node.el --- Struct -*- lexical-binding: t; -*-\\n\"
                                \"(require 'cl-lib)\\n\"
                                (format \"(let ((cl--optimize-safety 0)) (eval '(cl-defstruct (core-abi-node (:constructor core-abi-node--make) (:copier nil)) %s)))\\n\"
                                        slots)
                                (format \"(defun core-abi-make-sample () (core-abi-node--make %s))\\n\"
                                        ctor-args)
                                \"(provide 'core-abi-node)\\n\"))))
               (funcall build-tar
                        (expand-file-name \"app-abi-0.1.0.tar\" archive)
                        \"app-abi-0.1.0\"
                        (list
                         (cons \"app-abi-pkg.el\"
                               \"(define-package \\\"app-abi\\\" \\\"0.1.0\\\" \\\"App\\\" '((emacs \\\"29.1\\\") (core-abi \\\"0.1.0\\\")))\\n\")
                         (cons \"app-abi.el\"
                               (concat
                                \";;; app-abi.el --- App -*- lexical-binding: t; -*-\\n\"
                                \";; Version: 0.1.0\\n;; Package-Requires: ((emacs \\\"29.1\\\") (core-abi \\\"0.1.0\\\"))\\n\"
                                \"(require 'core-abi)\\n\"
                                \"(defun app-abi-direct-target () (core-abi-node-target (core-abi-make-sample)))\\n\"
                                \"(defun app-abi-via-alpha () (core-abi-read-target (core-abi-make-sample)))\\n\"
                                \"(provide 'app-abi)\\n\"))))
               (with-temp-file (expand-file-name \"manifest.json\" archive)
                 (insert (json-encode
                          `((schema . 2)
                            (packages . [((name . \"core-abi\") (version . ,core-ver)
                                          (file . ,(format \"core-abi-%s.tar\" core-ver))
                                          (sha256 . \"0000\") (summary . \"Core\")
                                          (requirements . [[\"emacs\" \"29.1\"]]))
                                         ((name . \"app-abi\") (version . \"0.1.0\")
                                          (file . \"app-abi-0.1.0.tar\")
                                          (sha256 . \"1111\") (summary . \"App\")
                                          (requirements . [[\"emacs\" \"29.1\"] [\"core-abi\" \"0.1.0\"]]))])
                            (catalog . ((app-abi . ((group . \"application\") (label . \"App\")))))))))
               (with-temp-file (expand-file-name \"archive-contents\" archive)
                 (insert (format \"(1\\n (core-abi . [%S ((emacs (29 1))) \\\"Core\\\" tar nil])\\n (app-abi . [(0 1 0) ((emacs (29 1)) (core-abi (0 1 0))) \\\"App\\\" tar nil]))\\n\"
                                 (version-to-list core-ver))))))))
     (unwind-protect
         (progn
           (make-directory archive t)
           (make-directory elpa t)
           (funcall write-archive \"0.1.0\" nil)
           (setq package-user-dir elpa
                 package-archives (list (cons \"etaf\" (file-name-as-directory archive)))
                 etaf-install-archive-url (file-name-as-directory archive)
                 etaf-install-auto-native nil)
           (package-initialize)
           ;; Install and load 0.1.0 into this running Emacs process so old 2-slot
           ;; `core-abi-node' macros and features are live in memory!
           (etaf-install 'app-abi t)
           (require 'app-abi)
           (unless (eq (app-abi-via-alpha) 'old-target)
             (error \"Unexpected initial value: %S\" (app-abi-via-alpha)))
           ;; Publish core-abi 0.2.0 with a newly inserted slot BEFORE `target'
           ;; while leaving `app-abi' at 0.1.0, then upgrade in-place!
           (funcall write-archive \"0.2.0\" t)
           (let ((report (etaf-install-update 'app-abi)))
             (unless (equal (plist-get report :updated) '((core-abi . \"0.2.0\")))
               (error \"Expected core-abi 0.2.0 updated, got: %S\" report))
             (when (plist-get report :failed)
               (error \"Unexpected failure during update: %S\" report)))
           ;; Restart a fresh Emacs from `elpa' and verify BOTH `core-abi-alpha.elc'
           ;; and dependent `app-abi.elc' read the new shifted slot (`ok-target')!
           (with-temp-buffer
             (let ((code (call-process
                          (expand-file-name invocation-name invocation-directory)
                          nil t nil \"-Q\" \"--batch\" \"--eval\"
                          (format \"(progn (setq package-user-dir %S) (package-initialize) (require 'app-abi) (unless (and (eq (app-abi-via-alpha) 'ok-target) (eq (app-abi-direct-target) 'ok-target)) (error \\\"Poisoned elc slot read: alpha=%%S direct=%%S\\\" (app-abi-via-alpha) (app-abi-direct-target))))\"
                                  elpa))))
               (unless (eql code 0)
                 (error \"Fresh restarted Emacs failed after struct ABI upgrade: %s\"
                        (buffer-string))))))
       (delete-directory tmp t)))"))

(provide 'etaf-install-tests)
;;; etaf-install-tests.el ends here
