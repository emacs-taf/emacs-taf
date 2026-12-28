;;; etaf-install-catalog.el --- Target catalog, manifest and CLI registry -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal target catalog, archive manifest loader, OS package-manager
;; command builder and archive refresh helpers for `etaf-install'.

;;; Code:

(require 'cl-lib)
(require 'package)
(require 'parse-time)
(require 'subr-x)
(require 'etaf-install-cli)

(defvar url-http-response-status)
(defvar url-current-object)
(declare-function url-type "url-parse" (cl-x))

(defgroup etaf-install nil
  "Install the ETAF framework and its Lisp applications."
  :group 'applications)

(defcustom etaf-install-archive-url "https://etaf.top/packages/"
  "ETAF package archive URL, or an absolute local archive directory."
  :type 'string
  :group 'etaf-install)

(defcustom etaf-install-auto-native t
  "When non-nil, automatically download and activate prebuilt native modules.
Applies during `etaf-install' and `etaf-install-update' for the target and its
installed ETAF dependencies so users need no compiler and no second command.
Missing or unreachable native prebuilds fall back cleanly without failing the
Lisp installation."
  :type 'boolean
  :group 'etaf-install)

(defcustom etaf-install-native-directory nil
  "Directory holding verified prebuilt native dynamic modules, or nil.
When nil, resolves to `${XDG_CACHE_HOME:-~/.cache}/emacs-taf/native/'."
  :type '(choice (const :tag "Default XDG cache" nil) directory)
  :group 'etaf-install)

(defcustom etaf-install-native-url nil
  "Optional override HTTPS base URL or local directory for native binaries.
When nil, uses the pinned HTTPS mirrors declared in each package's
`native/manifest.json'."
  :type '(choice (const :tag "Use package manifest mirrors" nil) string)
  :group 'etaf-install)

(defconst etaf-install--targets
  '((etaf-md "Markdown reading view" application etaf-md-open)
    (etaf-org "Org reading view and living documents" application etaf-org-open)
    (etaf-video-player "Video with sound in a buffer" application etaf-video-player-open)
    (etaf-desktop "Windows and workspaces" application etaf-desktop-open)
    ;; MELPA supplies Telega and Transient; Transient needs Compat from GNU ELPA.
    (etaf-telega "Telegram client" application etaf-telega-open melpa gnu)
    (etaf-weread "WeChat Reading" application etaf-weread-open)
    (etaf-ncm "NetEase Cloud Music" application etaf-ncm-open)
    (etaf-bili "Bilibili client" application etaf-bili-open)
    (etaf-youtube "YouTube client" application etaf-youtube-open)
    (etaf-pomodoro "Focus timer" application etaf-pomodoro-open)
    (maillist "Mailing-list archive client" application maillist-open sqlite)
    (zettel "Spatial card-note wall and linked-note workspace" application zettel-open sqlite)
    (etaf-agenda "Daily log, task list, calendar and habits" application etaf-agenda-open sqlite)
    (etaf-translate "Immersive page translation" application nil)
    (etaf-xiangqi "Xiangqi" game etaf-xiangqi-open)
    (etaf-tanks "Tank battle" game etaf-tanks-open)
    (etaf-install "Install ETAF" framework etaf-install)
    (etaf-manual "ETAF reference manual" framework etaf-manual-open)
    (etaf "ETAF core runtime, application shell and floating panel host" framework nil)
    (etaf-ui "ETAF components and gallery" framework etaf-ui-gallery-open)
    (etaf-doc "Shared document parsing, typesetting and widgets" framework nil)
    (etaf-ext "Universal extension engine and manager" framework etaf-ext-manage)
    (etaf-media "Native video playback (libmpv/ffmpeg)" framework nil)
    (etaf-gamekit "Game runtime for Godot battles" framework nil)
    (ebox "Box model renderer" framework nil)
    (ecss "CSS cascade engine" framework nil)
    (ekp "Knuth-Plass paragraph layout" framework nil))
  "Installable targets as (PACKAGE LABEL GROUP OPEN &rest CAPABILITIES).
GROUP groups the menu: `application', `game' or `framework'.  OPEN is the
command that presents the installed target, or nil.  CAPABILITIES lists extra
required features, such as `sqlite'.")

(defconst etaf-install--extra-archives
  '((gnu . "https://elpa.gnu.org/packages/")
    (nongnu . "https://elpa.nongnu.org/nongnu/")
    (melpa . "https://melpa.org/packages/"))
  "Standard archives a target may declare as a capability, keyed by symbol.
They are registered only for the target that needs them, and stay registered
so the ETAF manager and later upgrades through `M-x list-packages` resolve them.")
(defvar etaf-install--busy nil)
(defvar etaf-install--restart-required nil)
(defvar etaf-install--restart-needed nil
  "Non-nil when an update replaced loaded Lisp; restart before using it.")

(defvar etaf-install-community-cache nil
  "Community packages read from the archive manifest, or nil when unread.")

(defvar etaf-install--manifest-cache nil
  "Parsed `manifest.json' hash table cached from the archive, or nil.")

(defvar etaf-install--manifest-source nil
  "Key `(BASE . CACHE-FILE)' describing `etaf-install--manifest-cache'.")

(defvar etaf-install--manifest-mtime nil
  "Modification time of the file backing `etaf-install--manifest-cache'.")

(defvar etaf-install--manifest-sync-gen 0
  "Monotonic generation counter preventing stale async manifest writes.")

(defvar etaf-install--manifest-sync-in-flight nil
  "Target key `(BASE . CACHE-FILE)' while an async manifest fetch runs.")

(defun etaf-install--archive-base ()
  "Return the active ETAF archive base URL or directory with trailing slash."
  (file-name-as-directory
   (if (and (stringp etaf-install-archive-url)
            (not (string-empty-p etaf-install-archive-url))
            (not (equal etaf-install-archive-url "https://etaf.top/packages/")))
       etaf-install-archive-url
     (or (cdr (assoc "etaf" package-archives))
         etaf-install-archive-url))))

(defun etaf-install--remote-archive-p (base)
  "Return non-nil when archive BASE is an HTTP(S) URL."
  (and (stringp base) (string-match-p "\\`https?://" base)))

(defun etaf-install--allowed-remote-url-p (url)
  "Return non-nil when remote URL uses HTTPS or loopback HTTP."
  (and (stringp url)
       (or (string-prefix-p "https://" url)
           (string-prefix-p "http://127.0.0.1:" url)
           (string-prefix-p "http://localhost:" url))))

(defun etaf-install--manifest-curl-args (url destination)
  "Return curl arguments for fetching manifest URL to DESTINATION."
  (append
   (list "-fsSL")
   (if (string-prefix-p "https://" url)
       (list "--proto" "=https" "--proto-redir" "=https")
     (list "--proto" "=http,https" "--proto-redir" "=http,https"))
   (list "--noproxy" "127.0.0.1,localhost"
         "--connect-timeout" "8"
         "--max-time" "15"
         "-o" destination url)))

(defun etaf-install--http-response-ok-p (url &optional status)
  "Return non-nil when the current `url' response for URL is valid HTTP 200."
  (let ((redir (plist-get status :redirect))
        (code (and (boundp 'url-http-response-status)
                   url-http-response-status))
        (https-p (string-prefix-p "https://" url)))
    (and (not (plist-get status :error))
         (integerp code)
         (= code 200)
         (or (not https-p)
             (not (stringp redir))
             (string-prefix-p "https://" redir))
         (or (not https-p)
             (not (boundp 'url-current-object))
             (null url-current-object)
             (not (fboundp 'url-type))
             (equal (url-type url-current-object) "https")))))

(defun etaf-install--manifest-cache-file ()
  "Return local disk cache path for the ETAF archive `manifest.json'."
  (expand-file-name "archives/etaf/manifest.json" package-user-dir))

(defun etaf-install--parse-manifest-file (file)
  "Parse `manifest.json' FILE into a hash table, or return nil."
  (when (and (stringp file) (file-readable-p file))
    (condition-case nil
        (with-temp-buffer
          (insert-file-contents file)
          (let ((parsed (json-parse-buffer :object-type 'hash-table
                                           :array-type 'list
                                           :null-object nil)))
            (when (hash-table-p parsed)
              parsed)))
      ((file-error json-error) nil))))

(defun etaf-install--apply-manifest-cache (base cache-file parsed)
  "Update in-memory manifest cache for BASE and CACHE-FILE with PARSED."
  (when (hash-table-p parsed)
    (let* ((backing (if (etaf-install--remote-archive-p base)
                        cache-file
                      (expand-file-name "manifest.json" base)))
           (attrs (and (file-exists-p backing) (file-attributes backing))))
      (setq etaf-install--manifest-cache parsed
            etaf-install--manifest-source (cons base cache-file)
            etaf-install--manifest-mtime
            (and attrs (file-attribute-modification-time attrs))
            etaf-install-community-cache (gethash "community" parsed))))
  parsed)

(defun etaf-install--write-http-manifest-body (url tmp)
  "Write HTTP response body in current buffer for URL to TMP; return non-nil."
  (when (etaf-install--http-response-ok-p url)
    (goto-char (point-min))
    (when (re-search-forward "\r?\n\r?\n" nil t)
      (let ((coding-system-for-write
             (if enable-multibyte-characters 'utf-8-unix 'no-conversion)))
        (write-region (point) (point-max) tmp nil 'silent))
      t)))

(defun etaf-install--sync-manifest (base)
  "Synchronously fetch or read `manifest.json' from BASE into local cache."
  (setq etaf-install--manifest-sync-gen (1+ etaf-install--manifest-sync-gen))
  (let* ((cache-file (etaf-install--manifest-cache-file))
         (parsed nil))
    (condition-case nil
        (if (etaf-install--remote-archive-p base)
            (when (etaf-install--allowed-remote-url-p base)
              (let ((url (concat (string-remove-suffix "/" base) "/manifest.json"))
                    (curl (executable-find "curl"))
                    (tmp nil))
                (make-directory (file-name-directory cache-file) t)
                (unwind-protect
                    (progn
                      (setq tmp (make-temp-file (concat cache-file ".") nil ".part"))
                      (if curl
                          (let ((rc (apply #'call-process curl nil nil nil
                                           (etaf-install--manifest-curl-args url tmp))))
                            (when (and (integerp rc) (= rc 0))
                              (setq parsed (etaf-install--parse-manifest-file tmp))))
                        (let ((buf (url-retrieve-synchronously url t t 5)))
                          (when (buffer-live-p buf)
                            (unwind-protect
                                (with-current-buffer buf
                                  (when (etaf-install--write-http-manifest-body url tmp)
                                    (setq parsed (etaf-install--parse-manifest-file tmp))))
                              (kill-buffer buf)))))
                      (when parsed
                        (rename-file tmp cache-file t)))
                  (when (and tmp (file-exists-p tmp))
                    (condition-case nil (delete-file tmp) (file-error nil))))))
          (let ((src (expand-file-name "manifest.json" base)))
            (when (file-readable-p src)
              (setq parsed (etaf-install--parse-manifest-file src))
              (when parsed
                (make-directory (file-name-directory cache-file) t)
                (copy-file src cache-file t)))))
      ((file-error json-error url-http-error) nil))
    (etaf-install--apply-manifest-cache base cache-file parsed)))

(defun etaf-install--sync-manifest-async (base &optional callback)
  "Asynchronously fetch `manifest.json' from BASE into local cache.
Calls CALLBACK with the parsed manifest hash table on success (or nil on
failure).  Returns non-nil when a fetch started or finished synchronously."
  (cond
   ((not (etaf-install--remote-archive-p base))
    (let ((parsed (etaf-install--sync-manifest base)))
      (when (functionp callback)
        (funcall callback parsed))
      t))
   ((not (etaf-install--allowed-remote-url-p base))
    (when (functionp callback)
      (funcall callback nil))
    nil)
   (t
    (let* ((cache-file (etaf-install--manifest-cache-file))
           (key (cons base cache-file)))
      (unless (equal etaf-install--manifest-sync-in-flight key)
        (setq etaf-install--manifest-sync-gen (1+ etaf-install--manifest-sync-gen)
              etaf-install--manifest-sync-in-flight key)
        (let* ((gen etaf-install--manifest-sync-gen)
               (url (concat (string-remove-suffix "/" base) "/manifest.json"))
               (tmp nil)
               (curl (executable-find "curl"))
               (finish
                (lambda (ok)
                  (when (equal etaf-install--manifest-sync-in-flight key)
                    (setq etaf-install--manifest-sync-in-flight nil))
                  (let ((parsed nil))
                    (unwind-protect
                        (when (and ok tmp
                                   (= gen etaf-install--manifest-sync-gen)
                                   (file-readable-p tmp))
                          (setq parsed (etaf-install--parse-manifest-file tmp))
                          (when parsed
                            (make-directory (file-name-directory cache-file) t)
                            (rename-file tmp cache-file t)
                            (etaf-install--apply-manifest-cache base cache-file parsed)))
                      (when (and tmp (file-exists-p tmp))
                        (condition-case nil (delete-file tmp) (file-error nil))))
                    (when (functionp callback)
                      (funcall callback parsed))))))
          (condition-case nil
              (progn
                (make-directory (file-name-directory cache-file) t)
                (setq tmp (make-temp-file (concat cache-file ".async-") nil ".part"))
                (if curl
                    (make-process
                     :name "etaf-manifest-sync"
                     :buffer nil
                     :command (cons curl (etaf-install--manifest-curl-args url tmp))
                     :noquery t
                     :connection-type 'pipe
                     :sentinel
                     (lambda (proc _event)
                       (when (memq (process-status proc) '(exit signal))
                         (funcall finish (and (eq (process-status proc) 'exit)
                                              (= (process-exit-status proc) 0))))))
                  (url-retrieve
                   url
                   (lambda (status)
                     (let ((buf (current-buffer))
                           (ok nil))
                       (unwind-protect
                           (when (etaf-install--http-response-ok-p url status)
                             (setq ok (etaf-install--write-http-manifest-body url tmp)))
                         (when (buffer-live-p buf)
                           (kill-buffer buf)))
                       (funcall finish ok)))
                   nil t t))
                t)
            (error
             (funcall finish nil)
             nil))))))))

(defun etaf-install--manifest (&optional force)
  "Return the cached archive `manifest.json' hash table, or nil.
Without FORCE, performs zero network I/O: reads local directory archives
directly or loads the disk cache `archives/etaf/manifest.json' when present.
When FORCE is non-nil, synchronizes the manifest from the active archive."
  (let* ((base (etaf-install--archive-base))
         (cache-file (etaf-install--manifest-cache-file))
         (source-key (cons base cache-file)))
    (if force
        (etaf-install--sync-manifest base)
      (let* ((backing (if (etaf-install--remote-archive-p base)
                          cache-file
                        (let ((direct (expand-file-name "manifest.json" base)))
                          (if (file-readable-p direct) direct cache-file))))
             (attrs (and (file-exists-p backing) (file-attributes backing)))
             (mtime (and attrs (file-attribute-modification-time attrs))))
        (unless (and (equal etaf-install--manifest-source source-key)
                     (equal etaf-install--manifest-mtime mtime))
          (let ((parsed (and mtime (etaf-install--parse-manifest-file backing))))
            (setq etaf-install--manifest-source source-key
                  etaf-install--manifest-mtime mtime
                  etaf-install--manifest-cache parsed
                  etaf-install-community-cache
                  (and (hash-table-p parsed) (gethash "community" parsed)))))
        etaf-install--manifest-cache))))

(defun etaf-install--manifest-package-updated (package)
  "Return cached ISO 8601 updated timestamp string for PACKAGE, or nil."
  (let* ((manifest (etaf-install--manifest))
         (name (symbol-name package))
         (updated-map (and (hash-table-p manifest) (gethash "updated" manifest)))
         (stamp (and (hash-table-p updated-map) (gethash name updated-map))))
    (if (and (stringp stamp) (not (string-empty-p stamp)))
        stamp
      (let* ((pkgs (and (hash-table-p manifest) (gethash "packages" manifest)))
             (rec (cl-find-if (lambda (r)
                                (and (hash-table-p r)
                                     (equal (gethash "name" r) name)))
                              pkgs))
             (alt (and rec (gethash "updated" rec))))
        (and (stringp alt) (not (string-empty-p alt)) alt)))))

(defun etaf-install--manifest-package-version (package)
  "Return cached version string for PACKAGE from `manifest.json', or nil."
  (let* ((manifest (etaf-install--manifest))
         (name (symbol-name package))
         (pkgs (and (hash-table-p manifest) (gethash "packages" manifest)))
         (rec (cl-find-if (lambda (r)
                            (and (hash-table-p r)
                                 (equal (gethash "name" r) name)))
                          pkgs)))
    (and rec (gethash "version" rec))))

(defun etaf-install--manifest-needs-sync-p ()
  "Return non-nil when remote archive `manifest.json' cache is missing or stale."
  (let ((base (etaf-install--archive-base)))
    (when (etaf-install--remote-archive-p base)
      (let* ((cache-file (etaf-install--manifest-cache-file))
             (ac-file (expand-file-name "archives/etaf/archive-contents" package-user-dir))
             (cache-attrs (and (file-exists-p cache-file) (file-attributes cache-file)))
             (ac-attrs (and (file-exists-p ac-file) (file-attributes ac-file)))
             (manifest (and cache-attrs (etaf-install--manifest))))
        (or (null cache-attrs)
            (not (hash-table-p manifest))
            (and ac-attrs
                 (time-less-p (file-attribute-modification-time cache-attrs)
                              (file-attribute-modification-time ac-attrs)))
            (cl-some
             (lambda (entry)
               (let* ((sym (car entry))
                      (desc (etaf-install--archive-desc sym))
                      (avail (and desc (package-version-join (package-desc-version desc))))
                      (mver (etaf-install--manifest-package-version sym))
                      (stamp (etaf-install--manifest-package-updated sym)))
                 (and avail
                      (or (not (equal mver avail))
                          (null stamp)))))
             etaf-install--targets))))))

(defun etaf-install--parse-iso-time (stamp)
  "Parse ISO 8601 timestamp string STAMP into an Emacs time value, or nil."
  (when (and (stringp stamp)
             (string-match-p
              "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}[T ][0-9]\\{2\\}:[0-9]\\{2\\}"
              stamp))
    (condition-case nil
        (parse-iso8601-time-string stamp)
      ((wrong-type-argument range-error args-out-of-range) nil))))

(defun etaf-install--format-updated (stamp &optional with-time)
  "Format ISO 8601 STAMP in local time, or `—' when absent.
When WITH-TIME is non-nil, formats as `YYYY-MM-DD HH:MM'; else `YYYY-MM-DD'."
  (let ((parsed (etaf-install--parse-iso-time stamp)))
    (cond
     (parsed
      (format-time-string (if with-time "%Y-%m-%d %H:%M" "%Y-%m-%d") parsed))
     ((and with-time (stringp stamp)
           (string-match "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[T ]\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)"
                         stamp))
      (format "%s %s" (match-string 1 stamp) (match-string 2 stamp)))
     ((and (stringp stamp)
           (string-match "\\`\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" stamp))
      (match-string 1 stamp))
     (t "—"))))

(defun etaf-install--format-updated-tooltip (stamp)
  "Format human-readable tooltip text for archive timestamp STAMP, or nil."
  (let* ((parsed (etaf-install--parse-iso-time stamp))
         (when-str (cond
                    (parsed (format-time-string "%Y-%m-%d %H:%M %Z" parsed))
                    ((and (stringp stamp) (not (string-empty-p stamp))) stamp)
                    (t nil))))
    (when when-str
      (format "Updated: %s" when-str))))

(defun etaf-install--community ()
  "Return the community records cached from the archive manifest, or nil."
  (or etaf-install-community-cache
      (when-let* ((manifest (etaf-install--manifest)))
        (setq etaf-install-community-cache (gethash "community" manifest)))))

(defun etaf-install--valid-open-name-p (package open-name)
  "Return non-nil when OPEN-NAME is an allowed open command for PACKAGE."
  (and (symbolp package)
       (stringp open-name)
       (not (string-empty-p open-name))
       (let* ((pkg-name (symbol-name package))
              (curated (assq package etaf-install--targets))
              (curated-open (and curated (nth 3 curated))))
         (or (equal open-name pkg-name)
             (string-prefix-p (concat pkg-name "-") open-name)
             (and curated-open
                  (equal open-name (symbol-name curated-open)))))))

(defun etaf-install--valid-open-command-p (package open)
  "Return non-nil when OPEN is an allowed open command symbol for PACKAGE."
  (and (symbolp open)
       (not (memq open '(nil t)))
       (etaf-install--valid-open-name-p package (symbol-name open))))

(defun etaf-install--invoke-open (package open)
  "Validate and interactively invoke OPEN command for installed PACKAGE."
  (unless (etaf-install--valid-open-command-p package open)
    (user-error "Refusing untrusted open command %S for %s" open package))
  (require package nil t)
  (unless (commandp open)
    (user-error "Open command %s for %s is not an interactive command"
                open package))
  (call-interactively open))

(defun etaf-install--catalog-entry-to-target (name record)
  "Convert manifest catalog NAME and RECORD hash table into a target tuple."
  (let* ((pkg (intern name))
         (label (or (gethash "label" record) name))
         (group-name (or (gethash "group" record) "application"))
         (group (if (stringp group-name)
                    (or (intern-soft group-name) 'application)
                  'application))
         (open-name (or (gethash "open" record) ""))
         (open-sym (and (etaf-install--valid-open-name-p pkg open-name)
                        (intern open-name)))
         (caps (mapcar #'intern
                       (cl-remove-if-not
                        (lambda (c) (and (stringp c) (not (string-empty-p c))))
                        (gethash "capabilities" record)))))
    (append (list pkg label group open-sym) caps)))

(defun etaf-install--catalog-targets ()
  "Return dynamic first-party targets from `manifest.json' `catalog', or nil."
  (let* ((manifest (etaf-install--manifest))
         (catalog (and (hash-table-p manifest) (gethash "catalog" manifest)))
         (entries nil))
    (when (hash-table-p catalog)
      (maphash (lambda (name record)
                 (when (and (stringp name) (hash-table-p record))
                   (push (etaf-install--catalog-entry-to-target name record) entries)))
               catalog))
    entries))

(defun etaf-install--archive-targets ()
  "Return community packages this table does not curate.

They are installed the same way as a curated target, in the group and under
the label the archive states.  The open command and the capability checks
belong to whoever wrote such a package, so its row carries neither."
  (let ((records (etaf-install--community))
        (dynamic-catalog (etaf-install--catalog-targets))
        extra)
    (when (hash-table-p records)
      (maphash (lambda (name record)
                 (when (and (stringp name) (hash-table-p record))
                   (let ((sym (intern name))
                         (group-name (gethash "group" record)))
                     (when (and (not (assq sym etaf-install--targets))
                                (not (assq sym dynamic-catalog))
                                (assq sym package-archive-contents))
                       (push (list sym
                                   (or (gethash "label" record) name)
                                   (if (stringp group-name)
                                       (or (intern-soft group-name) 'application)
                                     'application)
                                   nil)
                             extra)))))
               records))
    (nreverse extra)))

(defconst etaf-install--group-labels
  '((application . "Application")
    (game . "Game")
    (framework . "Framework"))
  "Menu prefix for each target group, in display order.")

(defconst etaf-install--group-descriptions
  '((application . "Standalone end-user applications")
    (game . "Playable games built on ETAF")
    (framework . "Core framework, manual & tooling (installed automatically as dependencies)"))
  "Hover tooltip descriptions for each target group.")

(defun etaf-install--available-targets ()
  "Return curated targets merged with manifest catalog and community targets.
Built-in `etaf-install--targets' keeps offline menus working and preserves
within-group order; `manifest.json' `catalog' overrides labels/capabilities and
adds newly published first-party packages without upgrading `etaf-install'.
Entries are grouped in `etaf-install--group-labels' display order."
  (let* ((dynamic (etaf-install--catalog-targets))
         (by-name (make-hash-table :test #'eq))
         (result nil))
    (dolist (entry dynamic)
      (puthash (car entry) entry by-name))
    (dolist (curated etaf-install--targets)
      (let* ((sym (car curated))
             (override (gethash sym by-name)))
        (push (or override curated) result)
        (remhash sym by-name)))
    (let (added)
      (maphash (lambda (_sym entry) (push entry added)) by-name)
      (setq result (nreverse result))
      (when added
        (setq result (append result
                             (sort added (lambda (a b)
                                           (string< (symbol-name (car a))
                                                    (symbol-name (car b)))))))))
    (let* ((combined (append result
                             (and (boundp 'package-archive-contents)
                                  (etaf-install--archive-targets))))
           (group-order (mapcar #'car etaf-install--group-labels))
           (grouped nil))
      (dolist (group group-order)
        (dolist (entry combined)
          (when (eq (nth 2 entry) group)
            (push entry grouped))))
      (dolist (entry combined)
        (unless (memq (nth 2 entry) group-order)
          (push entry grouped)))
      (nreverse grouped))))

(defun etaf-install--target (package)
  "Return the supported target description for PACKAGE."
  (or (assq package (etaf-install--available-targets))
      (progn
        (etaf-install--manifest t)
        (assq package (etaf-install--available-targets)))
      (user-error "Unsupported target %s; run M-x etaf-install to choose one" package)))

(defun etaf-install--target-choices ()
  "Return completion candidates as (LABEL . PACKAGE), grouped in menu order."
  (let (choices)
    (dolist (group (mapcar #'car etaf-install--group-labels))
      (dolist (target (cl-remove-if-not (lambda (entry) (eq (nth 2 entry) group))
                                  (etaf-install--available-targets)))
        (push (cons (format "%s — %s (%s)"
                            (car target) (nth 1 target)
                            (cdr (assq group etaf-install--group-labels)))
                    (car target))
              choices)))
    (nreverse choices)))

(defun etaf-install--read-target ()
  "Read a supported package with standard Emacs completion."
  (let* ((choices (etaf-install--target-choices))
         (default (or (car (cl-find 'etaf-ui choices :key #'cdr))
                      (caar choices)))
         (choice (completing-read "Install: " (mapcar #'car choices)
                                  nil t nil nil default)))
    (or (cdr (assoc choice choices))
        (user-error "No installation target selected"))))

(defun etaf-install--target-system-tools (package)
  "Return manual system CLI and managed-engine plist for PACKAGE.
Reads dynamic `manifest.json' `catalog' metadata when available and
falls back to the built-in `etaf-install--system-tools' table offline."
  (let* ((manifest (etaf-install--manifest))
         (catalog (and (hash-table-p manifest) (gethash "catalog" manifest)))
         (record (and (hash-table-p catalog) (gethash (symbol-name package) catalog)))
         (st (and (hash-table-p record) (gethash "system_tools" record))))
    (if (hash-table-p st)
        (let (plist)
          (when-let* ((req (gethash "required" st)))
            (setq plist (plist-put plist :required (mapcar #'intern req))))
          (when-let* ((opt (gethash "optional" st)))
            (setq plist (plist-put plist :optional (mapcar #'intern opt))))
          (when-let* ((engs (gethash "managed_engines" st)))
            (let ((valid
                   (cl-loop for pair in engs
                            for label = (and (consp pair) (car pair))
                            for cmd = (and (consp pair) (cadr pair))
                            when (and (stringp label) (stringp cmd)
                                      (or (string-prefix-p "etaf-gamekit-install-" cmd)
                                          (etaf-install--valid-open-name-p package cmd)))
                            collect (list label (intern cmd)))))
              (when valid
                (setq plist (plist-put plist :managed-engines valid)))))
          plist)
      (cdr (assq package etaf-install--system-tools)))))

(defun etaf-install--label-to-cli-tool (label)
  "Map a doctor fact LABEL string to a tool key in `etaf-install--cli-catalog'."
  (let ((low (downcase (or label ""))))
    (or (cl-loop for (key . spec) in etaf-install--cli-catalog
                 for name = (downcase (or (plist-get spec :name) ""))
                 for disp = (downcase (or (plist-get spec :label) ""))
                 for bins = (mapcar #'downcase (plist-get spec :binaries))
                 when (or (equal low name)
                          (equal low disp)
                          (member low bins)
                          (and (not (string-empty-p name))
                               (string-prefix-p (concat name " ") low))
                          (and (not (string-empty-p disp))
                               (string-prefix-p disp low)))
                 return key)
        (cond
         ((string-prefix-p "node" low) 'node)
         ((string-prefix-p "python" low) 'python3)
         ((equal low "ffplay") 'ffmpeg)
         ((string-prefix-p "ripgrep" low) 'rg)
         ((string-prefix-p "graphviz" low) 'dot)
         (t nil)))))

(defun etaf-install--enrich-fact (fact)
  "Append a platform-specific install command to unavailable FACT when helpful."
  (let ((label (car fact))
        (avail (cadr fact))
        (remedy (or (nth 2 fact) "")))
    (if avail
        fact
      (let* ((tool (etaf-install--label-to-cli-tool label))
             (cmd (and tool (etaf-install--cli-combined-command (list tool)))))
        (if (and cmd (not (string-match-p (regexp-quote cmd) remedy)))
            (list label avail (format "%s  Try: %s" remedy cmd))
          fact)))))

(defun etaf-install--system-cli-summary (package)
  "Return manual system CLI summary plist for PACKAGE, or nil if none."
  (let* ((entry (etaf-install--target-system-tools package))
         (req-tools (plist-get entry :required))
         (opt-tools (plist-get entry :optional)))
    (when (or req-tools opt-tools)
      (let* ((req-alist (mapcar (lambda (tool)
                                  (cons tool (and (etaf-install--cli-installed-p tool) t)))
                                req-tools))
             (opt-alist (mapcar (lambda (tool)
                                  (cons tool (and (etaf-install--cli-installed-p tool) t)))
                                opt-tools))
             (missing-req (cl-loop for (tool . ok) in req-alist
                                   unless ok collect tool))
             (missing-opt (cl-loop for (tool . ok) in opt-alist
                                   unless ok collect tool))
             (cmd (etaf-install--cli-combined-command
                   (or missing-req missing-opt))))
        (list :required req-alist
              :optional opt-alist
              :missing-required missing-req
              :missing-optional missing-opt
              :install-command cmd)))))

(defun etaf-install--missing-cli-tools-from-facts (facts section)
  "Return manual CLI tool symbols unavailable in FACTS's SECTION."
  (let (tools)
    (dolist (fact (plist-get facts section))
      (unless (cadr fact)
        (when-let* ((tool (etaf-install--label-to-cli-tool (car fact))))
          (push tool tools))))
    (delete-dups (nreverse tools))))

(defun etaf-install--missing-install-command (_package facts)
  "Return the combined copyable install command for missing required CLIs."
  (let ((missing-req (etaf-install--missing-cli-tools-from-facts facts :required)))
    (when missing-req
      (etaf-install--cli-combined-command missing-req))))

(defun etaf-install--missing-managed-engine (package missing-facts)
  "Return (LABEL COMMAND) for the first missing managed engine of PACKAGE."
  (let ((engines (plist-get (etaf-install--target-system-tools package)
                            :managed-engines)))
    (cl-find-if
     (lambda (eng)
       (cl-some (lambda (fact) (equal (car fact) (car eng))) missing-facts))
     engines)))


(defun etaf-install--register-target-archives (package)
  "Register the standard archives PACKAGE's dependency closure needs."
  (dolist (capability (nthcdr 4 (etaf-install--target package)))
    (let ((archive (assq capability etaf-install--extra-archives)))
      (when (and archive (not (assoc (symbol-name (car archive)) package-archives)))
        (add-to-list 'package-archives
                     (cons (symbol-name (car archive)) (cdr archive)) t)))))

(defun etaf-install--register-installed-archives ()
  "Register standard archives for every installed ETAF target."
  (dolist (target (etaf-install--available-targets))
    (when (package-installed-p (car target))
      (etaf-install--register-target-archives (car target)))))

(defun etaf-install--archive ()
  "Register the configured ETAF archive without changing other sources or policies."
  (unless (or (string-prefix-p "https://" etaf-install-archive-url)
              (and (file-name-absolute-p etaf-install-archive-url)
                   (file-directory-p etaf-install-archive-url)))
    (user-error "ETAF archive must use HTTPS or an existing local directory"))
  (let ((url (file-name-as-directory etaf-install-archive-url)))
    (setq package-archives
          (cons (cons "etaf" url)
                (cl-remove "etaf" package-archives :key #'car :test #'equal)))))

(defun etaf-install--refresh-archives (packages)
  "Refresh ETAF and the standard archives PACKAGES need.
PACKAGES may include the installer itself; only supported targets contribute
extra archives.  Refresh stays scoped so unrelated sources are untouched."
  (etaf-install--archive)
  (etaf-install--manifest t)
  (dolist (package packages)
    (when (assq package (etaf-install--available-targets))
      (etaf-install--register-target-archives package)))
  (let* ((needed (cons "etaf"
                       (cl-loop for package in packages
                                when (assq package (etaf-install--available-targets))
                                append (cl-loop for capability in (nthcdr 4 (etaf-install--target package))
                                                for archive = (assq capability etaf-install--extra-archives)
                                                when archive collect (symbol-name (car archive))))))
         (package-archives (cl-remove-if-not
                            (lambda (entry) (member (car entry) needed))
                            package-archives)))
    (package-refresh-contents)))

(defun etaf-install--version-string (version)
  "Return VERSION as a dotted string, or nil."
  (and version (package-version-join version)))

(defun etaf-install--archive-desc (package)
  "Return the newest archive descriptor for PACKAGE from the \"etaf\" archive."
  (let ((descs (cl-remove-if-not
                (lambda (desc) (equal (package-desc-archive desc) "etaf"))
                (cdr (assq package (bound-and-true-p package-archive-contents))))))
    (when descs
      (cl-reduce (lambda (a b)
                   (if (version-list-< (package-desc-version a)
                                       (package-desc-version b))
                       b a))
                 descs))))

(defun etaf-install--live-installed-descs (package)
  "Return live installed descriptors for PACKAGE from `package-alist'."
  (let ((descs (cdr (assq package (bound-and-true-p package-alist)))))
    (cl-remove-if
     (lambda (desc)
       (let ((dir (package-desc-dir desc)))
         (and (stringp dir) (not (file-directory-p dir)))))
     descs)))

(defun etaf-install--newest-installed-desc (package)
  "Return the highest-version live installed descriptor for PACKAGE, or nil."
  (when-let* ((descs (etaf-install--live-installed-descs package)))
    (cl-reduce (lambda (a b)
                 (if (version-list-< (package-desc-version a)
                                     (package-desc-version b))
                     b a))
               descs)))

(defun etaf-install--etaf-package-p (name &optional etaf-names)
  "Return non-nil when NAME belongs to the ETAF target set or archive."
  (or (memq name (or etaf-names
                     (mapcar #'car (etaf-install--available-targets))))
      (not (null (etaf-install--archive-desc name)))
      (when-let* ((desc (etaf-install--newest-installed-desc name)))
        (equal (package-desc-archive desc) "etaf"))))

(provide 'etaf-install-catalog)
;;; etaf-install-catalog.el ends here
