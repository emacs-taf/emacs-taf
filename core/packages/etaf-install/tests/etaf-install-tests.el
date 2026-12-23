;;; etaf-install-tests.el --- Public acceptance tests for etaf-install -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public behavior acceptance tests for `etaf-install'.

;;; Code:

(require 'ert)
(require 'json)
(require 'package)
(require 'etaf-install)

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
        (package-archive-contents nil))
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
              ;; Applications appear before Games, Extensions and Frameworks
              (should (eq (plist-get (car all) :group) 'application))
              (should (< (cl-position 'application all :key (lambda (s) (plist-get s :group)))
                         (cl-position 'game all :key (lambda (s) (plist-get s :group)))))
              (should (< (cl-position 'game all :key (lambda (s) (plist-get s :group)))
                         (cl-position 'extension all :key (lambda (s) (plist-get s :group)))))
              (should (< (cl-position 'extension all :key (lambda (s) (plist-get s :group)))
                         (cl-position 'framework all :key (lambda (s) (plist-get s :group)))))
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
                    (should (eq (tabulated-list-get-id) 'etaf-manual))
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
                (package-archive-contents nil))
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

(provide 'etaf-install-tests)
;;; etaf-install-tests.el ends here
