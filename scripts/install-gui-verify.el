;;; -*- lexical-binding: t; -*-
;;; install-gui-verify.el --- Clean-profile GUI install & smoke verification

;;; Commentary:
;; Loaded inside disposable graphical Emacs `-Q' processes orchestrated by
;; `scripts/install-gui-verify.py'.  Verifies clean `etaf-install' installation,
;; dependency provenance, prebuilt native module activation, cold-start
;; autoloads, basic GUI rendering, lightweight interaction and clean shutdown
;; using public package interfaces only.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'package)
(require 'server)
(require 'subr-x)

(defvar etaf-install-archive-url)
(defvar etaf-install-auto-native)
(defvar etaf-install-native-directory)
(defvar etaf-install-native-url)
(defvar url-proxy-services)
(defvar native-comp-jit-compilation)
(defvar telega-directory)
(defvar telega-use-docker)
(defvar etaf-telega-backend-create-function)
(defvar etaf-weread-settings-file)
(defvar etaf-manual-reader-position-file)
(defvar etaf-tanks-progress-file)
(defvar etaf-video-player-history-file)
(defvar etaf-ncm-meter-cache-directory)
(declare-function etaf-install "etaf-install" (&optional package no-open))
(declare-function etaf-install-ensure "etaf-install" (packages &optional refresh))
(declare-function etaf-install-doctor "etaf-install" (&optional package))
(declare-function etaf-install-status "etaf-install" (&optional package))
(declare-function etaf-install-native "etaf-install" (&optional package force))
(declare-function etaf-install-manage "etaf-install" ())
(declare-function etaf-runtime-for-buffer "etaf" (buffer-or-name))
(declare-function etaf-unmount "etaf" (&optional runtime))
(declare-function etaf-app-list "etaf" ())
(declare-function etaf-app-get "etaf" (id))
(declare-function etaf-manual-book "etaf-manual" (&optional language))
(declare-function etaf-bili-close "etaf-bili" ())
(declare-function maillist-open "maillist" (&rest args))
(declare-function etaf-telega-backend-fake-create "etaf-telega" (&rest args))
(declare-function etaf-telega-next-chat "etaf-telega" ())
(declare-function etaf-telega-close "etaf-telega" ())
(declare-function etaf-posframe-bind-app "etaf-posframe" (id &rest args))
(declare-function etaf-posframe-app "etaf-posframe" (id))
(declare-function etaf-posframe-show "etaf-posframe" (view &rest args))
(declare-function etaf-posframe-hide "etaf-posframe" (&optional panel))
(declare-function etaf-ext-mode "etaf-ext" (&optional arg))
(declare-function etaf-ext-list "etaf-ext" ())
(declare-function etaf-hints-start "etaf-hints" (&optional runtime))
(declare-function etaf-hints-active-codes "etaf-hints" (&optional runtime))
(declare-function etaf-hints-cancel "etaf-hints" (&optional runtime))
(declare-function etaf-highlight-entries "etaf-highlight" (&optional runtime))
(declare-function etaf-highlight-list "etaf-highlight" (&optional runtime))
(declare-function etaf-translate-panel "etaf-translate" (&optional runtime))
(declare-function etaf-export-svg "etaf-export" (&optional output-file &rest args))

(defvar etaf-verify--config nil
  "Decoded verification configuration hash table for this Emacs process.")
(defvar etaf-verify--profile-dir nil
  "Absolute truename of the disposable verification profile directory.")
(defvar etaf-verify--elpa-dir nil
  "Absolute truename of the disposable `package-user-dir'.")
(defvar etaf-verify--fixtures-dir nil
  "Directory containing fixture `.md' and `.org' documents.")
(defvar etaf-verify--state-dir nil
  "Directory isolating writable app state inside the disposable profile.")
(defvar etaf-verify--active-buffers nil
  "Buffers opened by the active target check for clean teardown.")
(defvar etaf-verify--active-panels nil
  "Floating panels opened by the active target check for clean teardown.")
(defvar etaf-verify--active-cleanup nil
  "Optional zero-argument cleanup thunk for the active target check.")

(defconst etaf-verify--expected-autoloads
  '((etaf-install       etaf-install etaf-install-manage etaf-install-doctor etaf-install-update etaf-install-native)
    (etaf-ui            etaf-ui-gallery-open)
    (etaf-posframe      etaf-posframe-show etaf-posframe-hide etaf-posframe-app)
    (etaf-ext           etaf-ext-mode etaf-ext-manage etaf-ext-dispatch)
    (etaf-hints         etaf-hints-start etaf-hints-cancel)
    (etaf-highlight     etaf-highlight-add etaf-highlight-list)
    (etaf-translate     etaf-translate-toggle etaf-translate-panel)
    (etaf-export        etaf-export etaf-export-svg etaf-export-pdf)
    (etaf-manual        etaf-manual-open)
    (etaf-md            etaf-md-open)
    (etaf-org           etaf-org-open)
    (etaf-video-player  etaf-video-player-open)
    (etaf-desktop       etaf-desktop-open)
    (etaf-telega        etaf-telega-open etaf-telega-close)
    (etaf-weread        etaf-weread-open)
    (etaf-ncm           etaf-ncm-open)
    (etaf-bili          etaf-bili-open)
    (etaf-youtube       etaf-youtube-open)
    (etaf-pomodoro      etaf-pomodoro-open)
    (maillist           maillist-open)
    (etaf-xiangqi       etaf-xiangqi-open)
    (etaf-tanks         etaf-tanks-open))
  "Public interactive entry commands expected to be autoloaded at cold start.")

(defconst etaf-verify--fatal-message-regexp
  (rx (or "Symbol's function definition is void"
          "Symbol’s function definition is void"
          "Symbol's value as variable is void"
          "Symbol’s value as variable is void"
          "Cannot open load file"
          "Wrong number of arguments"
          "Invalid function"
          "Error running timer"
          "error in process sentinel"
          "error in process filter"
          "ETAF render must be side-effect free"
          "Eager macro-expansion failure"
          "File is missing"
          "End of file during parsing"))
  "Message patterns indicating a broken runtime symbol, load or timer error.")

;;; Utilities

(defun etaf-verify--json-read-file (path)
  "Read and decode JSON file at PATH into hash tables and lists."
  (with-temp-buffer
    (insert-file-contents path)
    (json-parse-buffer :object-type 'hash-table
                       :array-type 'list
                       :null-object nil
                       :false-object nil)))

(defun etaf-verify--json-encode (obj)
  "Encode OBJ as UTF-8 JSON with print-circle safety."
  (let ((print-circle t))
    (json-encode obj)))

(defun etaf-verify--first-font (families)
  "Return the first font family in FAMILIES installed on this host."
  (catch 'found
    (dolist (family families)
      (when (find-font (font-spec :family family))
        (throw 'found family)))))

(defun etaf-verify--setup-fonts-and-frame ()
  "Configure crisp Latin/CJK/symbol fonts and a steady verification frame."
  (when (display-graphic-p)
    (setq inhibit-compacting-font-caches t)
    (let ((latin (etaf-verify--first-font
                  '("PragmataPro"
                    "JetBrains Mono"
                    "SF Mono"
                    "Menlo"
                    "Source Code Pro for Powerline"))))
      (when latin
        (set-face-attribute 'default nil
                            :family latin
                            :height (cond ((eq system-type 'darwin) 135)
                                          ((eq system-type 'windows-nt) 110)
                                          (t 110)))))
    (let ((unicode (etaf-verify--first-font
                    '("Symbola" "Apple Color Emoji" "Symbol"))))
      (when unicode
        (set-fontset-font t 'unicode (font-spec :family unicode) nil 'append)))
    (let ((cjk (etaf-verify--first-font
                '("LXGW WenKai Mono" "PingFang SC" "Hiragino Sans GB"))))
      (when cjk
        (dolist (charset '(kana han hangul cjk-misc bopomofo))
          (set-fontset-font t charset (font-spec :family cjk)))))
    (dolist (entry
             '((emoji "Apple Color Emoji" "Noto Color Emoji")
               ((#x2500 . #x257f) "Sarasa Mono SC" "Menlo" "Monaco")
               ((#x25a0 . #x25ff) "Sarasa Mono SC" "Menlo" "Monaco")))
      (let ((font (etaf-verify--first-font (cdr entry))))
        (when font
          (set-fontset-font t (car entry) (font-spec :family font)))))
    (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
    (when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
    (set-frame-size (selected-frame) 150 42)
    (set-frame-position (selected-frame) 60 60)
    (redisplay t)))

(defun etaf-verify--configure-isolated-app-state (state-dir)
  "Point writable app settings and caches inside STATE-DIR.
Preserves read-only user login caches where apps inspect them while ensuring
verification never mutates personal state or locks `~/.telega'."
  (make-directory state-dir t)
  (let ((telega-dir (expand-file-name "telega" state-dir))
        (ncm-meter-dir (expand-file-name "ncm-meter" state-dir)))
    (make-directory telega-dir t)
    (make-directory ncm-meter-dir t)
    (set 'telega-directory telega-dir)
    (set 'telega-use-docker nil)
    (set 'etaf-weread-settings-file (expand-file-name "weread-settings.eld" state-dir))
    (set 'etaf-manual-reader-position-file (expand-file-name "manual-position.eld" state-dir))
    (set 'etaf-tanks-progress-file (expand-file-name "tanks-progress.eld" state-dir))
    (set 'etaf-video-player-history-file (expand-file-name "video-history.eld" state-dir))
    (set 'etaf-ncm-meter-cache-directory ncm-meter-dir)))

(defun etaf-verify-boot (config-file)
  "Bootstrap a clean verification Emacs process from JSON CONFIG-FILE.
Starts the named server and writes the ready sentinel file so the Python
orchestrator can drive steps over `emacsclient'."
  (when (equal command-line-args-left '("-NSAppSleepDisabled" "YES"))
    (setq command-line-args-left nil))
  (let* ((cfg (etaf-verify--json-read-file config-file))
         (profile (file-name-as-directory (expand-file-name (gethash "profile" cfg))))
         (elpa (file-name-as-directory (expand-file-name (gethash "elpa" cfg))))
         (native-dir (file-name-as-directory (expand-file-name (gethash "native_dir" cfg))))
         (fixtures-dir (file-name-as-directory (expand-file-name (gethash "fixtures_dir" cfg))))
         (state-dir (file-name-as-directory (expand-file-name (gethash "state_dir" cfg))))
         (archive (gethash "archive" cfg))
         (standard-base (gethash "standard_archives" cfg))
         (native-url (gethash "native_url" cfg))
         (fetch-native (and (gethash "fetch_native" cfg t) t))
         (server (gethash "server_name" cfg))
         (ready-file (gethash "ready_file" cfg))
         (phase (gethash "phase" cfg))
         (extra-path (gethash "exec_path" cfg)))
    (setq etaf-verify--config cfg
          etaf-verify--profile-dir (file-truename profile)
          etaf-verify--elpa-dir (progn (make-directory elpa t) (file-truename elpa))
          etaf-verify--fixtures-dir fixtures-dir
          etaf-verify--state-dir state-dir
          user-emacs-directory profile
          package-user-dir elpa
          package-directory-list nil
          custom-file (expand-file-name "custom.el" profile)
          etaf-install-archive-url (if (string-suffix-p "/" archive) archive (concat archive "/"))
          etaf-install-native-directory native-dir
          etaf-install-native-url (and (stringp native-url)
                                       (not (string-empty-p native-url))
                                       native-url)
          etaf-install-auto-native fetch-native
          gc-cons-threshold (* 256 1024 1024)
          native-comp-jit-compilation nil
          inhibit-startup-screen t
          inhibit-startup-echo-area-message user-login-name
          ring-bell-function #'ignore
          load-prefer-newer t
          package-archives
          (list (cons "etaf" etaf-install-archive-url)
                (cons "gnu" (if standard-base
                                (concat (file-name-as-directory standard-base) "gnu/")
                              "https://elpa.gnu.org/packages/"))
                (cons "nongnu" (if standard-base
                                   (concat (file-name-as-directory standard-base) "nongnu/")
                                 "https://elpa.nongnu.org/nongnu/"))
                (cons "melpa" (if standard-base
                                  (concat (file-name-as-directory standard-base) "melpa/")
                                "https://melpa.org/packages/"))))
    (when (listp extra-path)
      (let ((dirs (cl-remove-if-not #'file-directory-p extra-path)))
        (dolist (d (reverse dirs))
          (add-to-list 'exec-path d))
        (setenv "PATH" (mapconcat #'identity
                                  (delete-dups (append dirs (parse-colon-path (or (getenv "PATH") ""))))
                                  path-separator))))
    ;; Bypass proxies for ELPA/ETAF/localhost archive fetches so url.el never
    ;; stalls on a local TLS-terminating proxy.
    (setq url-proxy-services
          (cons (cons "no_proxy"
                      (regexp-opt '("elpa.gnu.org" "elpa.nongnu.org"
                                    "melpa.org" "etaf.top"
                                    "127.0.0.1" "localhost")))
                (assoc-delete-all "no_proxy" url-proxy-services)))
    (etaf-verify--configure-isolated-app-state state-dir)
    (etaf-verify--setup-fonts-and-frame)
    (when (equal phase "cold")
      ;; Cold-start phase initializes installed autoloads only — zero ETAF
      ;; features are required upfront.
      (package-initialize))
    (setq server-name server)
    (server-start)
    (let ((payload (etaf-verify--json-encode
                    (list :status "ready"
                          :phase phase
                          :pid (emacs-pid)
                          :emacs emacs-version
                          :system (symbol-name system-type)
                          :graphic (and (display-graphic-p) t)
                          :server server-name
                          :frame_width (frame-width)
                          :frame_height (frame-height)
                          :elpa etaf-verify--elpa-dir))))
      (write-region (concat payload "\n") nil ready-file nil 'silent))))

;;; Phase 1 (GUI): Clean Install via `etaf-install'

(defun etaf-verify--refresh-archives-with-retry (has-standard-snapshot)
  "Refresh configured `package-archives' with bounded retry for live hosts."
  (let ((attempt 0)
        (missing nil)
        (last-error nil))
    (while (progn
             (condition-case err
                 (package-refresh-contents)
               (error
                (setq last-error (error-message-string err))))
             (setq attempt (1+ attempt)
                   missing (cl-remove-if
                            (lambda (archive)
                              (or (equal (car archive) "etaf")
                                  (cl-some (lambda (entry)
                                             (equal (package-desc-archive (cadr entry))
                                                    (car archive)))
                                           package-archive-contents)))
                            package-archives))
             (and missing (< attempt (if has-standard-snapshot 1 3))))
      (sleep-for (* 3 attempt)))
    (list :attempts attempt :missing (mapcar #'car missing) :error last-error)))

(defun etaf-verify--buffer-text (name)
  "Return plain text of buffer NAME, or empty string if absent."
  (if-let* ((buf (get-buffer name)))
      (with-current-buffer buf
        (buffer-substring-no-properties (point-min) (point-max)))
    ""))

(defun etaf-verify--collect-leaks (baseline-commands etaf-pkg-names)
  "Return sorted list of private `--' interactive commands leaked by ETAF."
  (let ((etaf-dirs
         (delq nil
               (mapcar (lambda (entry)
                         (when (member (symbol-name (car entry)) etaf-pkg-names)
                           (let ((dir (package-desc-dir (cadr entry))))
                             (and dir (file-name-as-directory (file-truename dir))))))
                       package-alist)))
        (leaks nil))
    (mapatoms
     (lambda (sym)
       (when (and (commandp sym)
                  (not (gethash sym baseline-commands))
                  (string-match-p "--" (symbol-name sym)))
         (let* ((name (symbol-name sym))
                (fn (symbol-function sym))
                (file (or (ignore-errors (symbol-file sym 'defun))
                          (and (autoloadp fn)
                               (stringp (nth 1 fn))
                               (locate-library (nth 1 fn)))))
                (true-file (and (stringp file)
                                (file-exists-p file)
                                (file-truename file)))
                (in-etaf-dir
                 (and true-file
                      (cl-some (lambda (d) (string-prefix-p d true-file)) etaf-dirs)))
                (matches-etaf
                 (and (null true-file)
                      (cl-some (lambda (p) (string-prefix-p (concat p "--") name))
                               etaf-pkg-names))))
           (when (or in-etaf-dir matches-etaf)
             (push name leaks))))))
    (sort (delete-dups leaks) #'string<)))

(defun etaf-verify--provenance-check (pkg-names)
  "Verify every package in PKG-NAMES resolves inside `etaf-verify--elpa-dir'."
  (let ((escapes nil))
    (dolist (name pkg-names)
      (let* ((lib (locate-library name))
             (true (and lib (file-exists-p lib) (file-truename lib))))
        (unless (and true (file-in-directory-p true etaf-verify--elpa-dir))
          (push (list :package name :library (or lib "not-found")) escapes))))
    (nreverse escapes)))

(defun etaf-verify-run-install ()
  "Install `etaf-install' and the configured target suite cleanly.
Opens `*ETAF Packages*' before returning JSON diagnostics so the caller can
capture a screenshot of the installer manager."
  (let* ((cfg etaf-verify--config)
         (targets (mapcar #'intern (gethash "targets" cfg)))
         (install-targets (cl-remove 'etaf-install targets))
         (has-snapshot (not (null (gethash "standard_archives" cfg))))
         (fetch-native (and (gethash "fetch_native" cfg t) t))
         (baseline-commands (make-hash-table :test #'eq))
         (install-errors nil)
         (native-installed nil)
         (native-failed nil)
         (doctor-reports nil)
         (status-reports nil)
         (manage-ok nil)
         (manage-error nil)
         (started (float-time)))
    (mapatoms (lambda (sym)
                (when (commandp sym)
                  (puthash sym t baseline-commands))))
    (package-initialize)
    (let ((refresh (etaf-verify--refresh-archives-with-retry has-snapshot)))
      (condition-case err
          (progn
            (unless (package-installed-p 'etaf-install)
              (package-install 'etaf-install))
            (require 'etaf-install)
            (setq etaf-install-auto-native fetch-native))
        (error
         (push (list :target "etaf-install"
                     :phase "bootstrap"
                     :error (error-message-string err))
               install-errors)))
      (when (featurep 'etaf-install)
        ;; Ensure all requested targets; if a batch call fails partway,
        ;; continue individually so every broken target is reported in one pass.
        (condition-case err
            (let ((res (funcall 'etaf-install-ensure install-targets)))
              (setq native-installed (plist-get res :native-installed)
                    native-failed (plist-get res :native-failed)))
          (error
           (push (list :target "etaf-install-ensure"
                       :phase "ensure"
                       :error (error-message-string err))
                 install-errors)
           (dolist (pkg install-targets)
             (unless (package-installed-p pkg)
               (condition-case perr
                   (progn
                     (funcall 'etaf-install pkg t))
                 (error
                  (push (list :target (symbol-name pkg)
                              :phase "install-fallback"
                              :error (error-message-string perr))
                        install-errors)))))))
        ;; For local/dev archives without an explicit `etaf-install-native-url',
        ;; `etaf-install-ensure' intentionally skips auto-native to avoid
        ;; surprise network traffic.  When online native checks are enabled,
        ;; invoke the public `etaf-install-native' API so each package's own
        ;; `native/manifest.json' mirror URLs are exercised verbatim.
        (when (and fetch-native
                   (null etaf-install-native-url)
                   (not (string-prefix-p "https://" etaf-install-archive-url)))
          (dolist (pkg install-targets)
            (when (package-installed-p pkg)
              (condition-case nerr
                  (when (eq (plist-get (funcall 'etaf-install-status pkg) :native)
                            'available)
                    (let ((nres (funcall 'etaf-install-native pkg)))
                      (setq native-installed
                            (append native-installed (plist-get nres :installed)))))
                (error
                 (push (cons pkg (error-message-string nerr)) native-failed))))))
        ;; Collect status and doctor reports for every requested target.
        (dolist (pkg targets)
          (when (package-installed-p pkg)
            (condition-case derr
                (let* ((facts (funcall 'etaf-install-doctor pkg))
                       (missing-req (mapcar (lambda (f)
                                              (list :label (car f) :remedy (nth 2 f)))
                                            (cl-remove-if #'cadr (plist-get facts :required))))
                       (missing-opt (mapcar (lambda (f)
                                              (list :label (car f) :remedy (nth 2 f)))
                                            (cl-remove-if #'cadr (plist-get facts :optional)))))
                  (push (list :target (symbol-name pkg)
                              :ready (and (plist-get facts :ready) t)
                              :missing_required (vconcat missing-req)
                              :missing_optional (vconcat missing-opt))
                        doctor-reports))
              (error
               (push (list :target (symbol-name pkg)
                           :ready :json-false
                           :error (error-message-string derr))
                     doctor-reports)))
            (condition-case serr
                (let ((st (funcall 'etaf-install-status pkg)))
                  (push (list :target (symbol-name pkg)
                              :installed (or (plist-get st :installed) "")
                              :available (or (plist-get st :available) "")
                              :native (if (plist-get st :native)
                                          (symbol-name (plist-get st :native))
                                        "none")
                              :runtime (or (plist-get st :runtime) ""))
                        status-reports))
              (error
               (push (list :target (symbol-name pkg)
                           :error (error-message-string serr))
                     status-reports)))))
        ;; Open *ETAF Packages* for screenshot verification.
        (condition-case merr
            (progn
              (delete-other-windows)
              (call-interactively 'etaf-install-manage)
              (when-let* ((buf (get-buffer "*ETAF Packages*")))
                (switch-to-buffer buf)
                (delete-other-windows)
                (redisplay t)
                (sit-for 0.25)
                (setq manage-ok (> (buffer-size buf) 100))))
          (error
           (setq manage-error (error-message-string merr)))))
      (let* ((etaf-pkg-names
              (cl-loop for entry in package-archive-contents
                       when (equal (package-desc-archive (cadr entry)) "etaf")
                       collect (symbol-name (car entry))))
             (installed-alist
              (mapcar (lambda (entry)
                        (cons (symbol-name (car entry))
                              (package-version-join (package-desc-version (cadr entry)))))
                      package-alist))
             (installed-names (mapcar #'car installed-alist))
             (missing-targets
              (cl-loop for pkg in targets
                       unless (package-installed-p pkg)
                       collect (symbol-name pkg)))
             (escapes (etaf-verify--provenance-check installed-names))
             (leaks (etaf-verify--collect-leaks baseline-commands etaf-pkg-names))
             (compile-log (etaf-verify--buffer-text "*Compile-Log*"))
             (warnings-log (etaf-verify--buffer-text "*Warnings*"))
             (messages-log (etaf-verify--buffer-text "*Messages*")))
        (etaf-verify--json-encode
         (list :status (if (and (null install-errors)
                                (null missing-targets)
                                (null escapes)
                                (null leaks)
                                manage-ok)
                           "ok" "failed")
               :seconds (round (* 1000 (- (float-time) started)))
               :refresh refresh
               :installed_count (length installed-alist)
               :installed installed-alist
               :etaf_archive_packages (vconcat (sort (copy-sequence etaf-pkg-names) #'string<))
               :missing_targets (vconcat missing-targets)
               :install_errors (vconcat (nreverse install-errors))
               :provenance_escapes (vconcat escapes)
               :private_command_leaks (vconcat leaks)
               :native_installed (vconcat (mapcar (lambda (x) (format "%S" x)) native-installed))
               :native_failed (vconcat (mapcar (lambda (x) (format "%S" x)) native-failed))
               :manage_ok (and manage-ok t)
               :manage_error manage-error
               :doctor (vconcat (nreverse doctor-reports))
               :target_status (vconcat (nreverse status-reports))
               :compile_log compile-log
               :warnings_log warnings-log
               :messages_tail (if (> (length messages-log) 16000)
                                  (substring messages-log (- (length messages-log) 16000))
                                messages-log)))))))

;;; Phase 2 (GUI): Cold-Start Autoload Sweep & Per-Target Smoke

(defun etaf-verify-cold-autoload-sweep ()
  "Verify every configured target is unloaded and its public commands autoload."
  (let* ((targets (mapcar #'intern (gethash "targets" etaf-verify--config)))
         (results nil))
    (dolist (pkg targets)
      (let* ((expected (cdr (assq pkg etaf-verify--expected-autoloads)))
             (already-loaded (and (featurep pkg) t))
             (missing-cmds nil)
             (non-interactive nil))
        (dolist (cmd expected)
          (cond
           ((not (fboundp cmd)) (push (symbol-name cmd) missing-cmds))
           ((not (commandp cmd)) (push (symbol-name cmd) non-interactive))))
        (push (list :target (symbol-name pkg)
                    :cold (not already-loaded)
                    :expected (vconcat (mapcar #'symbol-name expected))
                    :missing (vconcat (nreverse missing-cmds))
                    :non_interactive (vconcat (nreverse non-interactive))
                    :ok (and (not already-loaded)
                             (null missing-cmds)
                             (null non-interactive)))
              results)))
    (etaf-verify--json-encode (vconcat (nreverse results)))))

(defun etaf-verify--diag-snapshot ()
  "Capture current lengths of `*Warnings*' and `*Messages*'."
  (cons (length (etaf-verify--buffer-text "*Warnings*"))
        (length (etaf-verify--buffer-text "*Messages*"))))

(defun etaf-verify--diag-diff (mark)
  "Return new warnings text and fatal message lines since MARK."
  (let* ((warn-all (etaf-verify--buffer-text "*Warnings*"))
         (msg-all (etaf-verify--buffer-text "*Messages*"))
         (warn-new (if (> (length warn-all) (car mark))
                       (string-trim (substring warn-all (car mark)))
                     ""))
         (msg-new (if (> (length msg-all) (cdr mark))
                      (substring msg-all (cdr mark))
                    ""))
         (fatal-lines
          (cl-remove-if-not
           (lambda (line)
             (and (not (string-empty-p (string-trim line)))
                  (string-match-p etaf-verify--fatal-message-regexp line)))
           (split-string msg-new "\n"))))
    (list :warnings warn-new
          :fatal_messages (vconcat fatal-lines))))

(defun etaf-verify--settle (predicate max-seconds &optional interval)
  "Wait up to MAX-SECONDS until PREDICATE returns non-nil, pumping redisplay."
  (let ((deadline (+ (float-time) max-seconds))
        (step (or interval 0.2))
        (val nil))
    (redisplay t)
    (while (and (not (setq val (ignore-errors (funcall predicate))))
                (< (float-time) deadline))
      (sit-for step)
      (redisplay t))
    (redisplay t)
    val))

(defun etaf-verify--buffer-summary (buf)
  "Return size, runtime presence and text snippet for BUF."
  (if (and buf (buffer-live-p buf))
      (with-current-buffer buf
        (let* ((raw (buffer-substring-no-properties (point-min) (point-max)))
               (trimmed (string-trim (replace-regexp-in-string "[ \t\n]+" " " raw)))
               (rt (and (fboundp 'etaf-runtime-for-buffer)
                        (funcall 'etaf-runtime-for-buffer buf))))
          (list :buffer (buffer-name buf)
                :size (buffer-size buf)
                :has_runtime (and rt t)
                :snippet (if (> (length trimmed) 200)
                             (substring trimmed 0 200)
                           trimmed))))
    (list :buffer nil :size 0 :has_runtime nil :snippet "")))

(defun etaf-verify--display-only (buf)
  "Display BUF cleanly as the sole window on the selected frame."
  (when (and buf (buffer-live-p buf))
    (switch-to-buffer buf)
    (delete-other-windows)
    (redisplay t)))

(defun etaf-verify--track-buffer (buf)
  "Register BUF for teardown when the current target closes."
  (when (and buf (buffer-live-p buf))
    (cl-pushnew buf etaf-verify--active-buffers)))

(defun etaf-verify--find-new-buffer (before-bufs &optional preferred-names)
  "Locate the primary new visible or created buffer compared to BEFORE-BUFS."
  (or (cl-some (lambda (n) (and (stringp n) (get-buffer n))) preferred-names)
      (let ((cur (window-buffer (selected-window))))
        (and (not (memq cur before-bufs)) cur))
      (cl-find-if (lambda (b)
                    (and (not (memq b before-bufs))
                         (not (string-prefix-p " " (buffer-name b)))))
                  (buffer-list))
      (window-buffer (selected-window))))

(defun etaf-verify--safe-key (buf keys &optional wait)
  "Send KEYS to BUF through `execute-kbd-macro' and settle briefly."
  (when (and buf (buffer-live-p buf))
    (with-current-buffer buf
      (execute-kbd-macro (kbd keys)))
    (sit-for (or wait 0.15))
    (redisplay t)))

(defun etaf-verify--check-provenance (pkg-sym entry-cmds)
  "Verify PKG-SYM and ENTRY-CMDS resolve inside `etaf-verify--elpa-dir'."
  (let ((issues nil)
        (lib (locate-library (symbol-name pkg-sym))))
    (unless (and lib (file-exists-p lib)
                 (file-in-directory-p (file-truename lib) etaf-verify--elpa-dir))
      (push (format "library %s resolved outside profile: %s" pkg-sym (or lib "nil")) issues))
    (dolist (cmd entry-cmds)
      (when (fboundp cmd)
        (let* ((file (ignore-errors (symbol-file cmd 'defun)))
               (true (and (stringp file) (file-exists-p file) (file-truename file))))
          (when (and true (not (file-in-directory-p true etaf-verify--elpa-dir)))
            (push (format "command %s resolved outside profile: %s" cmd true) issues)))))
    (nreverse issues)))

(defun etaf-verify--open-md-fixture ()
  "Open the Markdown smoke fixture through `etaf-md-open' and return its buffer."
  (let* ((file (expand-file-name "smoke.md" etaf-verify--fixtures-dir))
         (src (find-file-noselect file)))
    (etaf-verify--track-buffer src)
    (with-current-buffer src
      (let ((buf (call-interactively 'etaf-md-open)))
        (etaf-verify--track-buffer buf)
        (etaf-verify--display-only buf)
        buf))))

(defun etaf-verify--open-extension-host-page ()
  "Open a mounted ETAF page for testing `etaf-ext' extensions.
Prefers `etaf-md' when installed; otherwise mounts a minimal ETAF View so
standalone extension checks work without requiring `etaf-md'."
  (if (package-installed-p 'etaf-md)
      (etaf-verify--open-md-fixture)
    (require 'etaf)
    (let ((buf (generate-new-buffer "*ETAF Extension Smoke*")))
      (etaf-verify--track-buffer buf)
      (eval
       `(etaf-mount ,buf
                    (etaf-view
                     (box :padding (1 2)
                          (text "ETAF Extension Smoke Host")
                          (button :label "Smoke Action" :on-click (lambda () nil)))))
       t)
      (etaf-verify--display-only buf)
      buf)))

(defun etaf-verify--open-org-fixture ()
  "Open the Org smoke fixture through `etaf-org-open' and return its buffer."
  (let* ((file (expand-file-name "smoke.org" etaf-verify--fixtures-dir))
         (src (find-file-noselect file)))
    (etaf-verify--track-buffer src)
    (with-current-buffer src
      (let ((buf (call-interactively 'etaf-org-open)))
        (etaf-verify--track-buffer buf)
        (etaf-verify--display-only buf)
        buf))))

(defun etaf-verify--doctor-ready-p (pkg)
  "Return (READY . MISSING-LABELS) from PKG's `<pkg>-doctor' if defined."
  (let ((fn (intern (format "%s-doctor" pkg))))
    (if (not (fboundp fn))
        (cons t nil)
      (let ((facts (funcall fn)))
        (if (plist-member facts :required)
            (let ((missing (mapcar #'car (cl-remove-if #'cadr (plist-get facts :required)))))
              (cons (null missing) missing))
          (cons (and (plist-get facts :ready) t)
                (unless (plist-get facts :ready) (list (format "%s not ready" pkg)))))))))

(defun etaf-verify-open-target (target-name)
  "Cold-open TARGET-NAME, run lightweight basic functional smoke, keep visible.
Returns a JSON object describing status, checks, provenance and diagnostics."
  (let* ((pkg (intern target-name))
         (expected-cmds (cdr (assq pkg etaf-verify--expected-autoloads)))
         (pre-cold (not (featurep pkg)))
         (pre-autoload-missing
          (cl-loop for cmd in expected-cmds
                   unless (and (fboundp cmd) (commandp cmd))
                   collect (symbol-name cmd)))
         (diag-mark (etaf-verify--diag-snapshot))
         (before-bufs (buffer-list))
         (started (float-time))
         (status "ok")
         (notes nil)
         (error-msg nil)
         (skipped-reason nil)
         (target-buf nil)
         (has-child-frame nil)
         (require-runtime t))
    (setq etaf-verify--active-buffers nil
          etaf-verify--active-panels nil
          etaf-verify--active-cleanup nil)
    (switch-to-buffer (get-buffer-create "*scratch*"))
    (delete-other-windows)
    (redisplay t)
    (condition-case err
        (pcase pkg
          ('etaf-ui
           (call-interactively 'etaf-ui-gallery-open)
           (setq target-buf (get-buffer "*ETAF UI Gallery*"))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 200)))
            4.0)
           (etaf-verify--safe-key target-buf "<tab>" 0.2)
           (push "gallery mounted and Tab focus moved" notes))

          ('etaf-manual
           (setq target-buf (call-interactively 'etaf-manual-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs '("*ETAF 手册*"))))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 200)))
            4.0)
           (let ((en (funcall 'etaf-manual-book "en"))
                 (zh (funcall 'etaf-manual-book "zh-CN")))
             (unless (and (plist-get en :chapters) (plist-get zh :chapters))
               (error "Manual book chapters missing (en=%S zh=%S)"
                      (length (plist-get en :chapters))
                      (length (plist-get zh :chapters))))
             (push (format "chapters en=%d zh=%d"
                           (length (plist-get en :chapters))
                           (length (plist-get zh :chapters)))
                   notes))
           (etaf-verify--safe-key target-buf "<down>" 0.15))

          ('etaf-md
           (setq target-buf (etaf-verify--open-md-fixture))
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (with-current-buffer target-buf
                     (string-match-p "ETAF Markdown Smoke"
                                     (buffer-substring-no-properties (point-min) (point-max))))))
            5.0)
           (with-current-buffer target-buf
             (unless (string-match-p "ETAF Markdown Smoke"
                                     (buffer-substring-no-properties (point-min) (point-max)))
               (error "Markdown heading did not render")))
           (etaf-verify--safe-key target-buf "<down>" 0.15)
           (push "fixture markdown rendered with math/mermaid/table" notes))

          ('etaf-org
           (setq target-buf (etaf-verify--open-org-fixture))
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (with-current-buffer target-buf
                     (string-match-p "ETAF Org Smoke"
                                     (buffer-substring-no-properties (point-min) (point-max))))))
            5.0)
           (with-current-buffer target-buf
             (unless (string-match-p "ETAF Org Smoke"
                                     (buffer-substring-no-properties (point-min) (point-max)))
               (error "Org heading did not render")))
           (etaf-verify--safe-key target-buf "<down>" 0.15)
           (push "fixture org document rendered" notes))

          ('etaf-desktop
           (call-interactively 'etaf-desktop-open)
           (setq target-buf (etaf-verify--find-new-buffer before-bufs '("*ETAF Desktop*")))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 50)))
            3.0)
           (let ((apps (if (fboundp 'etaf-app-list) (length (funcall 'etaf-app-list)) 0)))
             (push (format "desktop mounted (registered apps=%d)" apps) notes)))

          ('etaf-pomodoro
           (setq target-buf (call-interactively 'etaf-pomodoro-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 30)))
            3.0)
           (etaf-verify--safe-key target-buf "p" 0.2)
           (etaf-verify--safe-key target-buf "p" 0.2)
           (push "pomodoro mounted and start/pause toggled" notes))

          ('etaf-video-player
           (setq target-buf (call-interactively 'etaf-video-player-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 40)))
            3.0)
           (push "video player welcome view mounted" notes))

          ('etaf-weread
           (setq target-buf (call-interactively 'etaf-weread-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (> (buffer-size target-buf) 120)
                   (not (with-current-buffer target-buf
                          (string-match-p "正在连接\\|加载中"
                                          (buffer-substring-no-properties (point-min) (point-max)))))))
            5.0)
           (etaf-verify--safe-key target-buf "<down>" 0.2)
           (push "weread mounted and settled" notes))

          ('etaf-ncm
           (setq target-buf (call-interactively 'etaf-ncm-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (> (buffer-size target-buf) 120)
                   (not (with-current-buffer target-buf
                          (string-match-p "正在加载\\|连接中"
                                          (buffer-substring-no-properties (point-min) (point-max)))))))
            5.0)
           (etaf-verify--safe-key target-buf "<down>" 0.2)
           (push "ncm mounted and settled" notes))

          ('etaf-bili
           (setq target-buf (call-interactively 'etaf-bili-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (> (buffer-size target-buf) 120)
                   (not (with-current-buffer target-buf
                          (string-match-p "加载推荐中\\|加载中"
                                          (buffer-substring-no-properties (point-min) (point-max)))))))
            5.0)
           (etaf-verify--safe-key target-buf "<down>" 0.2)
           (setq etaf-verify--active-cleanup
                 (lambda () (when (fboundp 'etaf-bili-close) (ignore-errors (funcall 'etaf-bili-close)))))
           (push "bili mounted and settled" notes))

          ('etaf-youtube
           (setq target-buf (call-interactively 'etaf-youtube-open))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (> (buffer-size target-buf) 900)))
            5.0)
           (etaf-verify--safe-key target-buf "<down>" 0.2)
           (push "youtube mounted and settled" notes))

          ('maillist
           (require 'maillist)
           (setq target-buf (funcall 'maillist-open :sync nil))
           (unless (bufferp target-buf)
             (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 60)))
            3.0)
           (etaf-verify--safe-key target-buf "<down>" 0.15)
           (push "maillist mounted offline (:sync nil)" notes))

          ('etaf-telega
           (require 'etaf-telega)
           ;; Verify MELPA telega package loads from the clean profile.
           (require 'telega)
           (let ((telega-lib (locate-library "telega")))
             (unless (and telega-lib
                          (file-in-directory-p (file-truename telega-lib) etaf-verify--elpa-dir))
               (error "telega dependency escaped clean profile: %s" telega-lib)))
           ;; Use the public offline fake backend so user's ~/.telega is never locked.
           (let* ((histories (make-hash-table :test #'equal))
                  (_ (puthash 1 (list (list :id 11 :sender "Alice" :time "10:02"
                                            :date "2026-12-04" :text "Clean install smoke OK"))
                              histories))
                  (etaf-telega-backend-create-function
                   (lambda ()
                     (funcall 'etaf-telega-backend-fake-create
                              :chats (list (list :id 1 :title "Alice" :unread 1
                                                 :preview "Clean install smoke OK"
                                                 :time "10:02" :kind 'private :username "alice")
                                           (list :id 2 :title "ETAF Dev Group" :unread 0
                                                 :preview "Release verified"
                                                 :time "09:45" :kind 'group))
                              :histories histories))))
             (setq target-buf (call-interactively 'etaf-telega-open)))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda ()
              (and (buffer-live-p target-buf)
                   (with-current-buffer target-buf
                     (string-match-p "Alice"
                                     (buffer-substring-no-properties (point-min) (point-max))))))
            3.0)
           (when (fboundp 'etaf-telega-next-chat)
             (funcall 'etaf-telega-next-chat))
           (setq etaf-verify--active-cleanup
                 (lambda () (when (fboundp 'etaf-telega-close) (ignore-errors (funcall 'etaf-telega-close)))))
           (push "telega MELPA dep loaded + etaf-telega rendered fixture chats" notes))

          ('etaf-xiangqi
           (require 'etaf-xiangqi)
           (let ((ready-info (etaf-verify--doctor-ready-p 'etaf-xiangqi)))
             (if (not (car ready-info))
                 (setq status "skipped"
                       require-runtime nil
                       skipped-reason (format "missing runtime: %s"
                                              (mapconcat #'identity (cdr ready-info) ", ")))
               (call-interactively 'etaf-xiangqi-open)
               (setq target-buf (etaf-verify--find-new-buffer before-bufs))
               (etaf-verify--track-buffer target-buf)
               (etaf-verify--display-only target-buf)
               (etaf-verify--settle
                (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 80)))
                5.0)
               (push "xiangqi board mounted with OpenSpiel runtime" notes))))

          ('etaf-tanks
           (require 'etaf-tanks)
           (let ((ready-info (etaf-verify--doctor-ready-p 'etaf-tanks)))
             (if (not (car ready-info))
                 (setq status "skipped"
                       require-runtime nil
                       skipped-reason (format "missing runtime: %s"
                                              (mapconcat #'identity (cdr ready-info) ", ")))
               (call-interactively 'etaf-tanks-open)
               (setq target-buf (etaf-verify--find-new-buffer before-bufs))
               (etaf-verify--track-buffer target-buf)
               (etaf-verify--display-only target-buf)
               (etaf-verify--settle
                (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 60)))
                5.0)
               (push "tanks mounted with Godot runtime" notes))))

          ('etaf-posframe
           (setq require-runtime nil)
           (require 'etaf-posframe)
           (let ((pf-lib (locate-library "posframe")))
             (unless (and pf-lib
                          (file-in-directory-p (file-truename pf-lib) etaf-verify--elpa-dir))
               (error "posframe dependency escaped clean profile: %s" pf-lib)))
           (let ((panel
                  (if (and (package-installed-p 'etaf-pomodoro)
                           (require 'etaf-pomodoro nil t)
                           (fboundp 'etaf-app-get)
                           (funcall 'etaf-app-get 'etaf-pomodoro))
                      (progn
                        (funcall 'etaf-posframe-bind-app 'etaf-pomodoro)
                        (funcall 'etaf-posframe-app 'etaf-pomodoro))
                    (require 'etaf)
                    (funcall 'etaf-posframe-show
                             (eval '(etaf-view (box :padding (1 2)
                                                    (text "ETAF Posframe Clean Install Smoke")))
                                   t)
                             :title "ETAF Posframe Smoke"
                             :width 48 :height 10))))
             (push panel etaf-verify--active-panels)
             (setq etaf-verify--active-cleanup
                   (lambda ()
                     (dolist (p etaf-verify--active-panels)
                       (ignore-errors (funcall 'etaf-posframe-hide p)))
                     (setq etaf-verify--active-panels nil)))
             (sit-for 0.4)
             (redisplay t)
             (setq has-child-frame (and (cl-some #'frame-parent (frame-list)) t))
             (unless has-child-frame
               (error "etaf-posframe did not create a child frame"))
             (push "posframe MELPA dep loaded + floating child-frame visible" notes)))

          ('etaf-ext
           (require 'etaf-ext)
           (funcall 'etaf-ext-mode 1)
           (dolist (ext '(etaf-hints etaf-highlight etaf-translate etaf-export))
             (when (package-installed-p ext)
               (require ext)))
           (let ((registered (funcall 'etaf-ext-list)))
             (dolist (ext '(etaf-hints etaf-highlight etaf-translate etaf-export))
               (when (and (package-installed-p ext) (not (memq ext registered)))
                 (error "Installed extension %s did not register in etaf-ext-list" ext)))
             (push (format "registered extensions=%S" registered) notes))
           (setq target-buf (call-interactively 'etaf-ext-manage))
           (etaf-verify--track-buffer target-buf)
           (etaf-verify--display-only target-buf)
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 80)))
            3.0))

          ('etaf-hints
           (require 'etaf-ext)
           (funcall 'etaf-ext-mode 1)
           (require 'etaf-hints)
           (unless (memq 'etaf-hints (funcall 'etaf-ext-list))
             (error "etaf-hints not registered in etaf-ext"))
           (setq target-buf (etaf-verify--open-extension-host-page))
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 20)))
            4.0)
           (with-current-buffer target-buf
             (funcall 'etaf-hints-start)
             (redisplay t)
             (sit-for 0.25)
             (let ((codes (funcall 'etaf-hints-active-codes)))
               (push (format "hints activated (codes=%d)" (length codes)) notes))
             (setq etaf-verify--active-cleanup
                   (let ((b target-buf))
                     (lambda ()
                       (when (buffer-live-p b)
                         (with-current-buffer b
                           (ignore-errors (funcall 'etaf-hints-cancel)))))))))

          ('etaf-highlight
           (require 'etaf-ext)
           (funcall 'etaf-ext-mode 1)
           (require 'etaf-highlight)
           (unless (memq 'etaf-highlight (funcall 'etaf-ext-list))
             (error "etaf-highlight not registered in etaf-ext"))
           (setq target-buf (etaf-verify--open-extension-host-page))
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 20)))
            4.0)
           (with-current-buffer target-buf
             (let ((entries (funcall 'etaf-highlight-entries)))
               (push (format "highlight registered (entries=%d)" (length entries)) notes))
             (ignore-errors (funcall 'etaf-highlight-list))
             (redisplay t)
             (sit-for 0.25)))

          ('etaf-translate
           (require 'etaf-ext)
           (funcall 'etaf-ext-mode 1)
           (require 'etaf-translate)
           (unless (memq 'etaf-translate (funcall 'etaf-ext-list))
             (error "etaf-translate not registered in etaf-ext"))
           (setq target-buf (etaf-verify--open-extension-host-page))
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 20)))
            4.0)
           (with-current-buffer target-buf
             (funcall 'etaf-translate-panel)
             (redisplay t)
             (sit-for 0.3)
             (setq has-child-frame (and (cl-some #'frame-parent (frame-list)) t))
             (setq etaf-verify--active-cleanup
                   (let ((b target-buf))
                     (lambda ()
                       (when (buffer-live-p b)
                         (with-current-buffer b
                           (ignore-errors (funcall 'etaf-translate-panel)))))))
             (push (format "translate panel opened (child-frame=%S)" has-child-frame) notes)))

          ('etaf-export
           (require 'etaf-ext)
           (funcall 'etaf-ext-mode 1)
           (require 'etaf-export)
           (unless (memq 'etaf-export (funcall 'etaf-ext-list))
             (error "etaf-export not registered in etaf-ext"))
           (setq target-buf (etaf-verify--open-extension-host-page))
           (etaf-verify--settle
            (lambda () (and (buffer-live-p target-buf) (> (buffer-size target-buf) 20)))
            4.0)
           (let* ((svg-out (expand-file-name "etaf-export-smoke.svg" etaf-verify--state-dir))
                  (res (with-current-buffer target-buf
                         (funcall 'etaf-export-svg svg-out))))
             (unless (and (file-readable-p svg-out)
                          (> (file-attribute-size (file-attributes svg-out)) 200))
               (error "etaf-export-svg did not produce a valid SVG: %S" res))
             (push (format "exported SVG (%d bytes, pages=%s)"
                           (file-attribute-size (file-attributes svg-out))
                           (plist-get res :pages))
                   notes)))

          (_
           (require pkg)
           (let ((open-fn (intern (format "%s-open" pkg))))
             (when (fboundp open-fn)
               (setq target-buf (call-interactively open-fn))
               (unless (bufferp target-buf)
                 (setq target-buf (etaf-verify--find-new-buffer before-bufs)))
               (etaf-verify--track-buffer target-buf)
               (etaf-verify--display-only target-buf)
               (sit-for 0.5)))))
      (error
       (setq status "failed"
             error-msg (error-message-string err))))
    (redisplay t)
    (sit-for 0.2)
    (let* ((summary (etaf-verify--buffer-summary target-buf))
           (prov-issues (etaf-verify--check-provenance pkg expected-cmds))
           (diag (etaf-verify--diag-diff diag-mark))
           (warnings-new (plist-get diag :warnings))
           (fatal-msgs (plist-get diag :fatal_messages)))
      (when (and (equal status "ok")
                 (or pre-autoload-missing
                     prov-issues
                     (not (string-empty-p warnings-new))
                     (> (length fatal-msgs) 0)
                     (and require-runtime
                          (or (not (plist-get summary :has_runtime))
                              (< (plist-get summary :size) 20)))))
        (setq status "failed")
        (unless error-msg
          (setq error-msg
                (cond
                 (pre-autoload-missing
                  (format "missing cold autoload(s): %s"
                          (mapconcat #'identity pre-autoload-missing ", ")))
                 (prov-issues (mapconcat #'identity prov-issues "; "))
                 ((not (string-empty-p warnings-new))
                  (format "new *Warnings*: %s"
                          (substring warnings-new 0 (min 300 (length warnings-new)))))
                 ((> (length fatal-msgs) 0)
                  (format "runtime error in *Messages*: %s" (aref fatal-msgs 0)))
                 ((and require-runtime (not (plist-get summary :has_runtime)))
                  "target buffer did not mount an ETAF runtime")
                 (t (format "rendered buffer too small (%d bytes)"
                            (plist-get summary :size)))))))
      (etaf-verify--json-encode
       (list :target target-name
             :status status
             :seconds (round (* 1000 (- (float-time) started)))
             :cold (and pre-cold t)
             :missing_autoloads (vconcat pre-autoload-missing)
             :provenance_issues (vconcat prov-issues)
             :buffer (plist-get summary :buffer)
             :buffer_size (plist-get summary :size)
             :has_runtime (and (plist-get summary :has_runtime) t)
             :has_child_frame (and has-child-frame t)
             :snippet (plist-get summary :snippet)
             :notes (vconcat (nreverse notes))
             :skipped_reason skipped-reason
             :warnings warnings-new
             :fatal_messages fatal-msgs
             :error error-msg)))))

(defun etaf-verify-close-target (target-name)
  "Cleanly close buffers, child frames and sessions opened for TARGET-NAME."
  (let ((diag-mark (etaf-verify--diag-snapshot))
        (close-error nil))
    (condition-case err
        (progn
          (when (functionp etaf-verify--active-cleanup)
            (funcall etaf-verify--active-cleanup))
          (setq etaf-verify--active-cleanup nil)
          ;; Delete any lingering child frames so they never bleed into the next capture.
          (dolist (f (frame-list))
            (when (and (frame-live-p f) (frame-parent f))
              (ignore-errors (make-frame-invisible f))
              (ignore-errors (delete-frame f t))))
          (dolist (buf (copy-sequence etaf-verify--active-buffers))
            (when (buffer-live-p buf)
              (when (and (fboundp 'etaf-runtime-for-buffer)
                         (funcall 'etaf-runtime-for-buffer buf))
                (with-current-buffer buf
                  (ignore-errors (funcall 'etaf-unmount))))
              (let ((kill-buffer-query-functions nil))
                (kill-buffer buf))))
          (setq etaf-verify--active-buffers nil
                etaf-verify--active-panels nil)
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (delete-other-windows)
          (redisplay t))
      (error
       (setq close-error (error-message-string err))))
    (let ((diag (etaf-verify--diag-diff diag-mark)))
      (etaf-verify--json-encode
       (list :target target-name
             :status (if (and (null close-error)
                              (string-empty-p (plist-get diag :warnings))
                              (= (length (plist-get diag :fatal_messages)) 0))
                         "ok" "failed")
             :error close-error
             :warnings (plist-get diag :warnings)
             :fatal_messages (plist-get diag :fatal_messages))))))

(provide 'install-gui-verify)
;;; install-gui-verify.el ends here
