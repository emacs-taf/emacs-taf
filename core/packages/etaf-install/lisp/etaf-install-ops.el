;;; etaf-install-ops.el --- Installation, updates and removal lifecycle -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Package installation, rollback, declarative ensure, bottom-up ETAF
;; dependency upgrades, obsolete pruning and safe removal for `etaf-install'.

;;; Code:

(require 'cl-lib)
(require 'package)
(require 'subr-x)
(require 'etaf-install-catalog)
(require 'etaf-install-native)
(require 'etaf-install-doctor)

(defvar etaf-install--skip-refresh nil
  "Non-nil when a batch caller has already refreshed the required archives.")

(defvar etaf-install--last-native-report nil
  "Internal collector for native installation results during batch ensure.")

;;; Source checkout and loaded-library guards

(defun etaf-install--built-in-file-p (file)
  "Return non-nil when FILE belongs to this Emacs's own Lisp tree."
  (and file
       (let ((directory (or (and (boundp 'lisp-directory) lisp-directory)
                            (expand-file-name "../lisp" data-directory))))
         (file-in-directory-p file (file-name-as-directory directory)))))

(defun etaf-install--package-dir-match-p (file dir)
  "Return non-nil when FILE lies inside directory DIR."
  (and (stringp file) (stringp dir)
       (let ((norm-dir (file-name-as-directory dir)))
         (or (file-in-directory-p file norm-dir)
             (and (file-exists-p file)
                  (file-exists-p norm-dir)
                  (file-in-directory-p (file-truename file)
                                       (file-name-as-directory
                                        (file-truename norm-dir))))))))

(defun etaf-install--feature-load-file (feature)
  "Return the file path in `load-history' that provided FEATURE, or nil."
  (car (cl-find-if
        (lambda (entry) (member (cons 'provide feature) (cdr entry)))
        load-history)))

(defun etaf-install--other-package-prefix-p (feature-name pkg-name)
  "Return non-nil when FEATURE-NAME belongs to a package other than PKG-NAME."
  (let ((pkg-len (length pkg-name))
        (known (delete-dups
                (append (mapcar #'car etaf-install--targets)
                        (mapcar #'car (bound-and-true-p package-alist))
                        (mapcar #'car (bound-and-true-p package-archive-contents))))))
    (cl-some
     (lambda (other)
       (let ((oname (symbol-name other)))
         (and (> (length oname) pkg-len)
              (or (equal feature-name oname)
                  (string-prefix-p (concat oname "-") feature-name)))))
     known)))

(defun etaf-install--metadata-load-file-p (file)
  "Return non-nil when FILE is package autoloads or metadata, not runtime code."
  (and (stringp file)
       (string-match-p "-\\(?:autoloads\\|pkg\\)\\(?:\\.elc?\\)?\\'"
                       (file-name-nondirectory file))))

(defun etaf-install--package-loaded-p (name)
  "Return non-nil when package NAME or one of its sub-libraries is loaded."
  (let ((descs (etaf-install--live-installed-descs name))
        (pkg-name (symbol-name name))
        (prefix (concat (symbol-name name) "-")))
    (or (featurep name)
        (cl-some
         (lambda (desc)
           (let ((dir (package-desc-dir desc)))
             (and (stringp dir)
                  (cl-some (lambda (entry)
                             (and (not (etaf-install--metadata-load-file-p (car entry)))
                                  (etaf-install--package-dir-match-p (car entry) dir)))
                           load-history))))
         descs)
        (cl-some
         (lambda (feat)
           (let ((fname (symbol-name feat)))
             (when (and (string-prefix-p prefix fname)
                        (not (string-suffix-p "-autoloads" fname))
                        (not (etaf-install--other-package-prefix-p fname pkg-name)))
               (let ((src (etaf-install--feature-load-file feat)))
                 (or (null src)
                     (and (not (etaf-install--metadata-load-file-p src))
                          (not (etaf-install--built-in-file-p src))
                          (or (null descs)
                              (cl-some (lambda (d)
                                         (etaf-install--package-dir-match-p
                                          src (package-desc-dir d)))
                                       descs))))))))
         features))))

(defun etaf-install--check-source (package)
  "Refuse unresolved source code or a preloaded checkout for PACKAGE."
  (let* ((library (locate-library (symbol-name package)))
         (loaded (etaf-install--feature-load-file package))
         (installed (cdr (assq package (bound-and-true-p package-alist)))))
    (dolist (file (delete-dups (delq nil (list library loaded))))
      (unless (or (etaf-install--built-in-file-p file)
                  (cl-some (lambda (descriptor)
                             (etaf-install--package-dir-match-p
                              file (package-desc-dir descriptor)))
                           installed))
        (user-error "%s already comes from %s; keep that installation or remove its load-path entry and restart before using package.el"
                    package file)))))

(defun etaf-install--check-plan (descriptor &optional installed-only allow-loaded)
  "Check sources in DESCRIPTOR's dependency closure.
INSTALLED-ONLY checks offline reopening without computing an upgrade plan.
ALLOW-LOADED permits upgrading already-loaded installed packages during
`etaf-install-update' while still rejecting unmanaged source checkouts."
  (when (package-desc-p descriptor)
    (let* ((plan (unless installed-only
                   (package-compute-transaction
                    (list descriptor) (package-desc-reqs descriptor))))
           (pending (list descriptor))
           seen)
      (unless allow-loaded
        (dolist (item plan)
          ;; A loaded installed package must be restarted before its replacement
          ;; can be used.  A built-in is always loaded; install its replacement
          ;; for the next session instead of aborting before this one finishes.
          (when (and (etaf-install--package-loaded-p (package-desc-name item))
                     (not (package-installed-p (package-desc-name item)
                                               (package-desc-version item)))
                     (not (package-built-in-p (package-desc-name item))))
            (user-error "A newer %s is required; restart Emacs and install before opening ETAF"
                        (package-desc-name item)))))
      (while pending
        (let* ((item (pop pending))
               (name (package-desc-name item)))
          (unless (memq name seen)
            (push name seen)
            (etaf-install--check-source name)
            (dolist (requirement (package-desc-reqs item))
              (let ((dependency
                     (or (cl-find (car requirement) plan :key #'package-desc-name)
                         (etaf-install--newest-installed-desc (car requirement)))))
                (when dependency (push dependency pending))))))))))

(defun etaf-install--added-packages (before)
  "Return descriptors added to `package-alist' since BEFORE."
  (cl-loop for (_ . descriptors) in package-alist
           append (cl-remove-if
                   (lambda (descriptor)
                     (cl-find (package-desc-full-name descriptor) before
                              :key #'package-desc-full-name :test #'equal))
                   descriptors)))

;;; Rollback and selection persistence

(defun etaf-install--remove-from-package-alist (desc)
  "Remove DESC from `package-alist', dropping empty package entries."
  (when-let* ((entry (assq (package-desc-name desc) package-alist)))
    (let ((remaining (delq desc (cdr entry))))
      (if remaining
          (setcdr entry remaining)
        (setq package-alist (delq entry package-alist))))))

(defun etaf-install--drop-load-path-dir (dir)
  "Remove directory DIR from `load-path' when present."
  (when (stringp dir)
    (let ((norm (directory-file-name (expand-file-name dir))))
      (setq load-path
            (cl-remove-if
             (lambda (entry)
               (and (stringp entry)
                    (equal (directory-file-name (expand-file-name entry)) norm)))
             load-path)))))

(defun etaf-install--rollback-added (before before-load-path selected)
  "Roll back packages added since BEFORE and restore SELECTED and `load-path'."
  (setq etaf-install--restart-required t
        package-selected-packages selected)
  (dolist (added (etaf-install--added-packages before))
    (let ((dir (package-desc-dir added)))
      (condition-case cleanup-error
          (progn
            (package-delete added t t)
            (etaf-install--remove-from-package-alist added)
            (etaf-install--drop-load-path-dir dir))
        (error
         (message "ETAF cleanup failed for %s: %s; remove it with M-x list-packages after restarting"
                  (package-desc-full-name added)
                  (error-message-string cleanup-error))))))
  (setq load-path
        (cl-remove-if
         (lambda (entry)
           (and (not (member entry before-load-path))
                (stringp entry)
                (not (file-directory-p entry))))
         load-path))
  (message "ETAF installation failed; previous packages were kept. Restart Emacs before retrying."))

(defun etaf-install--save-selected (package)
  "Record PACKAGE in `package-selected-packages' and persist it."
  (unless (memq package package-selected-packages)
    (setq package-selected-packages
          (cons package (copy-sequence package-selected-packages)))
    (when (fboundp 'package--save-selected-packages)
      (package--save-selected-packages package-selected-packages))))

;;; Installation and declarative ensure

(defun etaf-install--install-from-archive (package)
  "Install PACKAGE from the \"etaf\" archive with full rollback on failure."
  (unless etaf-install--skip-refresh
    (message "ETAF: checking the official package archive…")
    ;; Scope the refresh to ETAF without discarding the user's other archive
    ;; configuration.  No global signature setting or proxy is rewritten.
    (etaf-install--refresh-archives (list package)))
  (let* ((descriptor (etaf-install--archive-desc package))
         (before (apply #'append (mapcar #'cdr package-alist)))
         (before-load-path (copy-sequence load-path))
         (selected (copy-sequence package-selected-packages)))
    (unless descriptor
      (user-error "ETAF archive did not provide %s; check the connection and run M-x etaf-install again"
                  package))
    (etaf-install--check-plan descriptor)
    (condition-case error-data
        (progn
          (message "ETAF: installing %s and its dependencies…" package)
          ;; Do not persist selected-package configuration until installation
          ;; and entry loading have both succeeded.
          (package-install descriptor t)
          (unless (package-installed-p package)
            (error "Package installation did not activate %s" package))
          (require package)
          (etaf-install--save-selected package)
          ;; Remove superseded older ETAF versions only after load and selection.
          (let ((etaf-names (mapcar #'car (etaf-install--available-targets))))
            (etaf-install--prune-obsolete-packages
             (cl-remove-if-not
              (lambda (name) (etaf-install--etaf-package-p name etaf-names))
              (mapcar #'package-desc-name
                      (etaf-install--added-packages before))))))
      ((error quit)
       (etaf-install--rollback-added before before-load-path selected)
       (signal (car error-data) (cdr error-data))))))

(defun etaf-install--post-install (package target no-open)
  "Verify loaded plan, fetch native modules, run doctor and open PACKAGE."
  (when-let* ((installed-desc (etaf-install--newest-installed-desc package)))
    (etaf-install--check-plan installed-desc t))
  (require package)
  (let* ((native-auto (etaf-install--native-ensure-best-effort package))
         (native-installed (plist-get native-auto :installed))
         (native-failed (plist-get native-auto :failed))
         (native-restart (plist-get native-auto :restart))
         (post-facts (etaf-install-doctor package))
         (missing (cl-remove-if #'cadr (plist-get post-facts :required)))
         (managed-started nil))
    (setq etaf-install--last-native-report native-auto)
    (when (and missing (not no-open) (not noninteractive))
      (let* ((engine (etaf-install--missing-managed-engine package missing))
             (missing-clis (etaf-install--missing-cli-tools-from-facts
                            post-facts :required)))
        (when (and engine
                   (null missing-clis)
                   (fboundp (cadr engine))
                   (y-or-n-p (format "%s requires %s. Download and install it now? "
                                     package (car engine))))
          (call-interactively (cadr engine))
          (setq managed-started (car engine)))))
    (cond
     (managed-started
      (message "ETAF: %s is installed; installing %s in *ETAF engine install*. Re-run M-x etaf-install when done."
               package managed-started))
     (missing
      (when (and (not no-open) (not noninteractive))
        (etaf-install--display-doctor package post-facts))
      (let* ((cmd (etaf-install--missing-install-command package post-facts))
             (first-remedy (or (nth 2 (car missing)) "")))
        (message "ETAF: %s is installed; missing for use: %s. %s%s Run M-x etaf-install-doctor for all details."
                 package
                 (mapconcat (lambda (fact) (car fact)) missing ", ")
                 first-remedy
                 (if (and cmd (not (string-match-p (regexp-quote cmd) first-remedy)))
                     (format " Try: %s." cmd)
                   ""))))
     (t
      (when (and (not no-open) (nth 3 target))
        (etaf-install--invoke-open package (nth 3 target)))
      (cond
       (native-failed
        (message "ETAF: %s is ready (using fallback; native download failed: %s; retry with M-x etaf-install-native)."
                 package (cdar native-failed)))
       (native-installed
        (message "ETAF: %s is ready (prebuilt native acceleration active%s).  M-x etaf-install opens installed targets; M-x etaf-install-manage updates or removes them."
                 package (if native-restart "; restart Emacs to switch to the updated binary" "")))
       ((eq (etaf-install--native-status package) 'available)
        (message "ETAF: %s is ready. Optional prebuilt native acceleration available: run M-x etaf-install-native." package))
       (t
        (message "ETAF: %s is ready.  M-x etaf-install opens installed targets; M-x etaf-install-manage updates or removes them." package)))))))

(defun etaf-install--install-one (package no-open)
  "Install PACKAGE if absent and run post-install steps unless NO-OPEN."
  (let* ((target (etaf-install--target package))
         (facts (etaf-install-doctor package)))
    ;; Only installation prerequisites stop the install: an Emacs that is too
    ;; old and the SQLite capability the package is compiled against.  A
    ;; target's own runtime tools are reported after installation instead.
    (dolist (fact (plist-get facts :required))
      (when (member (car fact) '("Emacs 29.1 or newer" "SQLite built into Emacs"))
        (unless (cadr fact) (user-error "%s: %s" (car fact) (nth 2 fact)))))
    (unless package--initialized (package-initialize))
    (etaf-install--check-source package)
    (unless (package-installed-p package)
      (etaf-install--install-from-archive package))
    (etaf-install--post-install package target no-open)
    package))

(defun etaf-install (&optional package no-open)
  "Install supported PACKAGE and open it unless NO-OPEN is non-nil."
  (interactive (list (etaf-install--read-target)))
  (when etaf-install--busy
    (user-error "An ETAF installation is already running in this Emacs"))
  (when etaf-install--restart-required
    (user-error "Restart Emacs before retrying; a failed installation left partially loaded Lisp"))
  (let ((etaf-install--busy t))
    (etaf-install--install-one (or package 'etaf-ui) no-open)))

(defun etaf-install-ensure (packages &optional refresh)
  "Ensure every target in PACKAGES is installed from the official ETAF archive.
PACKAGES may be a single package symbol or a list of package symbols, suitable
for declarative use in an Emacs init file alongside `use-package'.  Registers
the ETAF archive locally without modifying user init files.

When every requested package is already installed and REFRESH is nil, performs
no network requests and returns immediately so startup stays fast and offline.
When any package is missing (or REFRESH is non-nil), refreshes the required
archives once, installs each missing target without opening its application,
and ensures declared prebuilt native modules when `etaf-install-auto-native'
is non-nil.

Return a plist with `:installed', `:already', `:native-installed' and
`:native-failed'."
  (let* ((raw (cond
               ((null packages) nil)
               ((and (symbolp packages) (not (eq packages t))) (list packages))
               ((listp packages) packages)
               (t (user-error "PACKAGES must be a symbol or list of symbols: %S" packages))))
         (requested (delete-dups (copy-sequence raw))))
    (dolist (pkg requested)
      (unless (and (symbolp pkg) (not (memq pkg '(nil t))))
        (user-error "Invalid ETAF package symbol: %S" pkg)))
    (unless package--initialized (package-initialize))
    (etaf-install--archive)
    (if (null requested)
        (list :installed nil :already nil
              :native-installed nil :native-failed nil)
      (let (already missing)
        (dolist (pkg requested)
          (if (package-installed-p pkg)
              (push pkg already)
            (push pkg missing)))
        (setq already (nreverse already)
              missing (nreverse missing))
        (if (and (null missing) (not refresh))
            (list :installed nil
                  :already already
                  :native-installed nil
                  :native-failed nil)
          (when etaf-install--busy
            (user-error "An ETAF installation is already running in this Emacs"))
          (when etaf-install--restart-required
            (user-error "Restart Emacs before retrying; a failed installation left partially loaded Lisp"))
          (let ((etaf-install--busy t)
                (etaf-install--skip-refresh t)
                (etaf-install--last-native-report nil)
                installed native-installed native-failed)
            (etaf-install--refresh-archives (if refresh requested missing))
            (dolist (pkg missing)
              (setq etaf-install--last-native-report nil)
              (etaf-install--install-one pkg t)
              (push pkg installed)
              (when etaf-install--last-native-report
                (setq native-installed
                      (append native-installed
                              (plist-get etaf-install--last-native-report :installed))
                      native-failed
                      (append native-failed
                              (plist-get etaf-install--last-native-report :failed)))))
            (when refresh
              (dolist (pkg already)
                (let ((one (etaf-install--native-ensure-best-effort pkg)))
                  (setq native-installed
                        (append native-installed (plist-get one :installed))
                        native-failed
                        (append native-failed (plist-get one :failed))))))
            (list :installed (nreverse installed)
                  :already already
                  :native-installed native-installed
                  :native-failed native-failed)))))))

;;; Target status, updates and removal

(defun etaf-install--installed-version (package)
  "Return PACKAGE's highest installed version list, or nil."
  (when (package-installed-p package)
    (let ((descriptor (etaf-install--newest-installed-desc package)))
      (and descriptor (package-desc-version descriptor)))))

(defun etaf-install--available-version (package)
  "Return PACKAGE's version list from the \"etaf\" archive, or nil."
  (let ((descriptor (etaf-install--archive-desc package)))
    (and descriptor (package-desc-version descriptor))))

(defun etaf-install--package-reqs (package)
  "Return direct dependency symbols of PACKAGE from archive or installed data."
  (let ((desc (or (etaf-install--archive-desc package)
                  (cadr (assq package package-archive-contents))
                  (etaf-install--newest-installed-desc package))))
    (when desc
      (delq 'emacs (mapcar #'car (package-desc-reqs desc))))))

(defun etaf-install--sort-by-dependencies (packages)
  "Return PACKAGES ordered bottom-up so dependencies precede dependents.
Preserves input order for unrelated packages and guards against cycles."
  (let ((allowed (copy-sequence packages))
        (visited (make-hash-table :test #'eq))
        (visiting (make-hash-table :test #'eq))
        result)
    (cl-labels
        ((visit (pkg)
           (unless (or (gethash pkg visited) (gethash pkg visiting))
             (puthash pkg t visiting)
             (dolist (dep (etaf-install--package-reqs pkg))
               (when (memq dep allowed)
                 (visit dep)))
             (remhash pkg visiting)
             (puthash pkg t visited)
             (push pkg result))))
      (dolist (pkg packages)
        (visit pkg)))
    (nreverse result)))

(defun etaf-install--descriptor-deletable-p (desc)
  "Return non-nil when DESC lives inside `package-user-dir' and is removable."
  (let ((dir (and (package-desc-p desc) (package-desc-dir desc))))
    (and (stringp dir)
         (not (and (fboundp 'package-vc-p) (funcall 'package-vc-p desc)))
         (file-in-directory-p
          dir
          (file-name-as-directory (expand-file-name package-user-dir))))))

(defun etaf-install--descriptor-retained-p (desc)
  "Return non-nil when Emacs retention policy or `package-load-list' keeps DESC."
  (let* ((name (package-desc-name desc))
         (version (package-version-join (package-desc-version desc)))
         (load-entry (assq name package-load-list))
         (pinned-ver (and (consp load-entry)
                          (if (consp (cdr load-entry))
                              (cadr load-entry)
                            (cdr load-entry))))
         (pinned (and (stringp pinned-ver)
                      (equal pinned-ver version))))
    (or pinned
        (and (boundp 'package-retention-policy)
             (fboundp 'package-matches-selector-p)
             (funcall 'package-matches-selector-p
                      (symbol-value 'package-retention-policy)
                      desc)))))

(defun etaf-install--prune-obsolete-packages (packages)
  "Delete superseded older versions of PACKAGES from `package-user-dir'.
Keeps the highest installed version of each package, respects
`package-retention-policy' and `package-load-list', deduplicates stale or
duplicate entries in `package-alist', and never fails an already-completed
install or update.  Return deleted full package names."
  (let (pruned)
    (dolist (name (delete-dups (copy-sequence packages)))
      (when-let* ((entry (assq name package-alist))
                  (descs (cdr entry))
                  ((> (length descs) 1))
                  (newest (etaf-install--newest-installed-desc name)))
        (let* ((newest-ver (package-desc-version newest))
               (newest-raw (package-desc-dir newest))
               (newest-dir (and (stringp newest-raw)
                                (file-directory-p newest-raw)
                                (file-truename newest-raw))))
          (dolist (desc (copy-sequence descs))
            (unless (eq desc newest)
              (let* ((dir (and (package-desc-p desc) (package-desc-dir desc)))
                     (live (and (stringp dir) (file-directory-p dir)))
                     (same-dir (and live newest-dir
                                    (equal (file-truename dir) newest-dir))))
                (cond
                 (same-dir
                  (setcdr entry (delq desc (cdr entry))))
                 ((and (stringp dir) (not live))
                  (setcdr entry (delq desc (cdr entry))))
                 ((and live
                       (version-list-< (package-desc-version desc) newest-ver)
                       (etaf-install--descriptor-deletable-p desc)
                       (not (etaf-install--descriptor-retained-p desc)))
                  (condition-case err
                      (progn
                        (package-delete desc t t)
                        (unless (file-directory-p dir)
                          (setcdr entry (delq desc (cdr entry)))
                          (push (package-desc-full-name desc) pruned)))
                    (error
                     (message "ETAF: could not remove old %s: %s"
                              (package-desc-full-name desc)
                              (error-message-string err))))))))))))
    (nreverse pruned)))

(defun etaf-install--installed-targets ()
  "Return installed supported targets in menu order."
  (cl-loop for target in (etaf-install--available-targets)
           when (package-installed-p (car target))
           collect (car target)))

(defun etaf-install--dependency-names (descriptor)
  "Return DESCRIPTOR's package dependency closure as symbols.
Follow archive descriptors so a target such as Telega shows its MELPA/GNU
dependencies rather than only direct requirements."
  (let ((seen nil) (names nil) (pending (list descriptor)))
    (while pending
      (dolist (requirement (package-desc-reqs (pop pending)))
        (let ((name (car requirement)))
          (unless (or (eq name 'emacs) (memq name seen))
            (push name seen)
            (push name names)
            (let ((dependency (or (etaf-install--archive-desc name)
                                  (cadr (assq name package-archive-contents)))))
              (when dependency (push dependency pending)))))))
    (nreverse names)))

(defun etaf-install--target-runtime-fact (package)
  "Return PACKAGE's first missing required fact, or nil."
  (let* ((facts (etaf-install-doctor package))
         (missing (cl-find-if (lambda (fact) (not (cadr fact)))
                              (plist-get facts :required))))
    missing))

(defun etaf-install--target-status (package)
  "Return a status plist for PACKAGE."
  (let* ((target (etaf-install--target package))
         (installed (etaf-install--installed-version package))
         (available (etaf-install--available-version package))
         (installed-p (not (null installed)))
         (update (and installed available (version-list-< installed available)))
         (runtime-fact (and installed-p (etaf-install--target-runtime-fact package)))
         (native-status (and installed-p (etaf-install--native-status package)))
         (runtime (cond ((not installed-p) "—")
                        (runtime-fact (format "%s missing" (car runtime-fact)))
                        ((eq native-status 'installed) "Ready · native")
                        ((eq native-status 'available) "Ready · native: n")
                        (t "Ready")))
         (remedy (or (nth 2 runtime-fact)
                     (and (eq native-status 'available)
                          "Optional prebuilt native module available: press `n' or run M-x etaf-install-native.")))
         (descriptor (or (etaf-install--archive-desc package)
                         (etaf-install--newest-installed-desc package))))
    (list :package package
          :label (nth 1 target)
          :group (nth 2 target)
          :installed (etaf-install--version-string installed)
          :available (etaf-install--version-string available)
          :updated (etaf-install--manifest-package-updated package)
          :installed-p installed-p
          :update update
          :ready (and installed-p (null runtime-fact))
          :native native-status
          :runtime runtime
          :system-cli (etaf-install--system-cli-summary package)
          :remedy remedy
          :dependencies (and descriptor (etaf-install--dependency-names descriptor)))))

(defun etaf-install-status (&optional package)
  "Return status plists for PACKAGE, or for every supported target.
Each plist has :package, :label, :group, :installed, :available, :updated,
:installed-p, :update, :ready, :native, :runtime, :system-cli, :remedy and
:dependencies."
  (unless package--initialized (package-initialize))
  (if package
      (etaf-install--target-status package)
    (mapcar #'etaf-install--target-status
            (mapcar #'car (etaf-install--available-targets)))))

(defun etaf-install--read-installed-target (&optional prompt)
  "Read an installed target with completion."
  (unless package--initialized (package-initialize))
  (let ((installed (etaf-install--installed-targets)))
    (unless installed (user-error "No ETAF target is installed"))
    (intern (completing-read (or prompt "Target: ")
                             (mapcar #'symbol-name installed) nil t))))

(defun etaf-install--format-update-summary (report)
  "Format a concise one-line status message for `etaf-install-update' REPORT."
  (let ((updated (plist-get report :updated))
        (pruned (plist-get report :pruned))
        (failed (plist-get report :failed)))
    (format "ETAF: %s%s%s%s"
            (if updated
                (format "updated %s"
                        (mapconcat (lambda (item)
                                     (format "%s %s" (car item) (cdr item)))
                                   updated ", "))
              "no updates")
            (if (and pruned (null updated))
                (format "; cleaned %d old package version%s"
                        (length pruned)
                        (if (= (length pruned) 1) "" "s"))
              "")
            (if failed (format "; %d failed" (length failed)) "")
            (if updated "; restart Emacs to use it" ""))))

(defun etaf-install--update-scope (package)
  "Return installed ETAF packages in update scope for PACKAGE or all targets."
  (if package
      (delete-dups (etaf-install--etaf-dependency-closure package))
    (let* ((roots (etaf-install--installed-targets))
           (roots (if (package-installed-p 'etaf-install)
                      (cons 'etaf-install roots)
                    roots))
           (all nil))
      (dolist (root (delete-dups roots))
        (dolist (dep (etaf-install--etaf-dependency-closure root))
          (push dep all)))
      (delete-dups (nreverse all)))))

(defun etaf-install--upgrade-one (name)
  "Upgrade installed ETAF package NAME from \"etaf\" archive if newer exists.
Return (NAME . VERSION-STRING) when upgraded, or nil when already current."
  (let* ((installed-desc (etaf-install--newest-installed-desc name))
         (installed (and installed-desc (package-desc-version installed-desc)))
         (avail-desc (etaf-install--archive-desc name))
         (available (and avail-desc (package-desc-version avail-desc))))
    (when (and installed available (version-list-< installed available))
      (when (and (fboundp 'package-vc-p) (funcall 'package-vc-p installed-desc))
        (user-error "Use `package-vc-upgrade' for VC package %s" name))
      (etaf-install--check-source name)
      (etaf-install--check-plan avail-desc nil t)
      (package-install avail-desc 'dont-select)
      (cons name (etaf-install--version-string available)))))

(defun etaf-install--update-prune-scope (ordered added-names)
  "Return deduplicated ETAF packages eligible for obsolete-version pruning."
  (let* ((etaf-names (mapcar #'car (etaf-install--available-targets)))
         (prune-scope
          (cl-remove-if-not
           (lambda (dep) (etaf-install--etaf-package-p dep etaf-names))
           (append ordered added-names))))
    (dolist (name ordered)
      (when (package-installed-p name)
        (dolist (dep (etaf-install--installed-dependency-closure name))
          (when (etaf-install--etaf-package-p dep etaf-names)
            (push dep prune-scope)))))
    prune-scope))

(defun etaf-install-update (&optional package)
  "Update PACKAGE with its installed ETAF dependencies, or all targets.
Refresh the ETAF archive and the standard archives installed targets need,
upgrade installed ETAF packages in bottom-up dependency order (expanding
PACKAGE or every installed target to its installed ETAF dependency closure
without upgrading unrelated targets or third-party packages), remove
superseded older ETAF versions (respecting `package-retention-policy' and
`package-load-list'), and return a plist with `:updated', `:pruned',
`:failed', `:native-installed', `:native-failed' and `:restart'.  Restart
Emacs when a loaded package changes; package.el remains the package manager."
  (interactive (list (unless current-prefix-arg
                       (etaf-install--read-installed-target "Update: "))))
  (when etaf-install--busy
    (user-error "An ETAF installation is already running in this Emacs"))
  (when etaf-install--restart-required
    (user-error "Restart Emacs before retrying; a failed installation left partially loaded Lisp"))
  (unless package--initialized (package-initialize))
  (let* ((etaf-install--busy t)
         (all (etaf-install--update-scope package))
         updated pruned failed)
    (condition-case error
        (etaf-install--refresh-archives all)
      (error (push (cons 'archives (error-message-string error)) failed)))
    (unless failed
      (setq all (etaf-install--update-scope package))
      (let* ((ordered (etaf-install--sort-by-dependencies all))
             (before (apply #'append (mapcar #'cdr package-alist))))
        (dolist (name ordered)
          (condition-case error
              (when-let* ((item (etaf-install--upgrade-one name)))
                (push item updated))
            (error (push (cons name (error-message-string error)) failed))))
        (let ((added-names nil))
          (dolist (desc (etaf-install--added-packages before))
            (let ((dep-name (package-desc-name desc)))
              (push dep-name added-names)
              (unless (assq dep-name updated)
                (push (cons dep-name
                            (etaf-install--version-string
                             (package-desc-version desc)))
                      updated))))
          (when updated
            (let ((order (etaf-install--sort-by-dependencies
                          (mapcar #'car updated))))
              (setq updated
                    (delq nil (mapcar (lambda (n) (assq n updated)) order)))))
          (setq pruned (etaf-install--prune-obsolete-packages
                        (etaf-install--update-prune-scope ordered added-names))))))
    (let (native-installed native-failed)
      (when updated
        (setq etaf-install--restart-needed t)
        (dolist (item updated)
          (let ((one (etaf-install--native-ensure-best-effort (car item))))
            (setq native-installed (append native-installed (plist-get one :installed))
                  native-failed (append native-failed (plist-get one :failed))))))
      (let ((report (list :updated updated
                          :pruned pruned
                          :failed (nreverse failed)
                          :native-installed native-installed
                          :native-failed native-failed
                          :restart (and updated t))))
        (when (called-interactively-p 'interactive)
          (message "%s" (etaf-install--format-update-summary report)))
        report))))

(defun etaf-install-remove (package &optional no-confirm)
  "Remove PACKAGE's package files and selection.
Application data, logins and caches are kept; shared dependencies remain
installed.  With NO-CONFIRM, skip the prompt."
  (interactive (list (etaf-install--read-installed-target "Remove: ")))
  (when etaf-install--busy
    (user-error "An ETAF installation is already running in this Emacs"))
  (unless package--initialized (package-initialize))
  (etaf-install--target package)
  (unless (package-installed-p package)
    (user-error "%s is not installed" package))
  (unless (or no-confirm
              (y-or-n-p (format "Remove %s? Package files only; app data, logins and caches stay. "
                                package)))
    (user-error "Cancelled"))
  (let* ((descs (etaf-install--live-installed-descs package))
         (newest (etaf-install--newest-installed-desc package))
         (dependents
          (cl-loop for (other . other-descs) in package-alist
                   unless (eq other package)
                   when (cl-some
                         (lambda (od)
                           (let ((dir (package-desc-dir od)))
                             (and (or (not (stringp dir)) (file-directory-p dir))
                                  (assq package (package-desc-reqs od)))))
                         other-descs)
                   collect other)))
    (when dependents
      (user-error "Cannot remove %s; still required by %s"
                  package (mapconcat #'symbol-name dependents ", ")))
    (unless (and newest (etaf-install--descriptor-deletable-p newest))
      (user-error "Cannot remove %s; it is not installed under %s"
                  package package-user-dir))
    (let* ((newest-raw (package-desc-dir newest))
           (seen-dirs (when (and (stringp newest-raw) (file-directory-p newest-raw))
                        (list (file-truename newest-raw)))))
      ;; Delete newest first so a refusal leaves older installations untouched.
      (package-delete newest nil t)
      (etaf-install--remove-from-package-alist newest)
      (dolist (desc (remq newest descs))
        (let* ((dir (and (package-desc-p desc) (package-desc-dir desc)))
               (true-dir (and (stringp dir) (file-directory-p dir)
                              (file-truename dir))))
          (when (and true-dir
                     (not (member true-dir seen-dirs))
                     (etaf-install--descriptor-deletable-p desc))
            (package-delete desc t t)
            (push true-dir seen-dirs))
          (etaf-install--remove-from-package-alist desc))))
    (setq package-alist (assq-delete-all package package-alist)
          package-selected-packages
          (delete package (copy-sequence package-selected-packages)))
    (when (fboundp 'package--save-selected-packages)
      (package--save-selected-packages package-selected-packages))
    (message "ETAF: %s removed. App data, logins and caches were kept." package)
    package))

(provide 'etaf-install-ops)
;;; etaf-install-ops.el ends here
