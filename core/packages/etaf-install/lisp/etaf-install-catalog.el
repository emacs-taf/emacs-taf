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
  '((etaf-manual "ETAF reference manual" application etaf-manual-open)
    (etaf-md "Markdown reading view" application etaf-md-open)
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
    (etaf-xiangqi "Xiangqi" game etaf-xiangqi-open)
    (etaf-tanks "Tank battle" game etaf-tanks-open)
    (etaf-highlight "Highlighter and notes extension" extension nil melpa)
    (etaf-translate "Immersive page translation extension" extension nil melpa)
    (etaf-export "Vector PDF and SVG export extension" extension nil melpa)
    (etaf-install "Install ETAF" framework etaf-install)
    (etaf "ETAF core microkernel" framework nil)
    (etaf-anim "Reactive animation and color transitions" framework nil)
    (etaf-data "Reactive data controllers, async, store and processes" framework nil)
    (etaf-gpu "GPU vector renderer and egfx host bridge" framework nil)
    (etaf-shell "Application shell, pane navigation, palette and help" framework nil)
    (etaf-ui "ETAF components and gallery" framework etaf-ui-gallery-open)
    (etaf-doc "Shared document parsing, typesetting and widgets" framework nil)
    (etaf-ext "Universal extension engine and manager" framework etaf-ext-manage melpa)
    ;; The window manager itself comes from MELPA, which the installer only
    ;; registers when a target asks for it.
    (etaf-posframe "Floating panel host" framework nil melpa)
    (etaf-db "ETAF SQLite backend" framework nil sqlite)
    (etaf-media "Native video playback (libmpv/ffmpeg)" framework nil)
    (etaf-gamekit "Game runtime for Godot battles" framework nil)
    (ebox "Box model renderer" framework nil)
    (ecss "CSS cascade engine" framework nil)
    (ekp "Knuth-Plass paragraph layout" framework nil))
  "Installable targets as (PACKAGE LABEL GROUP OPEN &rest CAPABILITIES).
GROUP groups the menu: `application', `game', `extension' or `framework'.
Only packages built on `etaf-ext' use `extension'.  OPEN is the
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
      (error nil))))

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

(defun etaf-install--sync-manifest (base)
  "Synchronously fetch or read `manifest.json' from BASE into local cache."
  (setq etaf-install--manifest-sync-gen (1+ etaf-install--manifest-sync-gen))
  (let* ((cache-file (etaf-install--manifest-cache-file))
         (parsed nil))
    (condition-case nil
        (if (etaf-install--remote-archive-p base)
            (let* ((url (concat (string-remove-suffix "/" base) "/manifest.json"))
                   (tmp (concat cache-file ".part")))
              (make-directory (file-name-directory cache-file) t)
              (when (file-exists-p tmp) (delete-file tmp))
              (unwind-protect
                  (progn
                    (cond
                     ((executable-find "curl")
                      (let ((rc (call-process (executable-find "curl") nil nil nil
                                              "-fsSL" "--connect-timeout" "8"
                                              "--max-time" "15" "-o" tmp url)))
                        (when (and (integerp rc) (= rc 0))
                          (setq parsed (etaf-install--parse-manifest-file tmp)))))
                     (t
                      (let ((buf (url-retrieve-synchronously url t t 5)))
                        (when (buffer-live-p buf)
                          (unwind-protect
                              (with-current-buffer buf
                                (goto-char (point-min))
                                (when (re-search-forward "\r?\n\r?\n" nil t)
                                  (let ((coding-system-for-write 'utf-8-unix))
                                    (write-region (point) (point-max) tmp nil 'silent))
                                  (setq parsed (etaf-install--parse-manifest-file tmp))))
                            (kill-buffer buf))))))
                    (when parsed
                      (rename-file tmp cache-file t)))
                (when (file-exists-p tmp) (delete-file tmp))))
          (let ((src (expand-file-name "manifest.json" base)))
            (when (file-readable-p src)
              (setq parsed (etaf-install--parse-manifest-file src))
              (when parsed
                (make-directory (file-name-directory cache-file) t)
                (copy-file src cache-file t)))))
      (error nil))
    (etaf-install--apply-manifest-cache base cache-file parsed)))

(defun etaf-install--sync-manifest-async (base &optional callback)
  "Asynchronously fetch `manifest.json' from BASE into local cache.
Calls CALLBACK with the parsed manifest hash table on success (or nil on
failure).  Returns non-nil when a fetch started or finished synchronously."
  (if (not (etaf-install--remote-archive-p base))
      (let ((parsed (etaf-install--sync-manifest base)))
        (when (functionp callback)
          (funcall callback parsed))
        t)
    (let* ((cache-file (etaf-install--manifest-cache-file))
           (key (cons base cache-file)))
      (unless (equal etaf-install--manifest-sync-in-flight key)
        (setq etaf-install--manifest-sync-gen (1+ etaf-install--manifest-sync-gen)
              etaf-install--manifest-sync-in-flight key)
        (let* ((gen etaf-install--manifest-sync-gen)
               (url (concat (string-remove-suffix "/" base) "/manifest.json"))
               (tmp (format "%s.async-%d.part" cache-file gen))
               (curl (executable-find "curl"))
               (finish
                (lambda (ok)
                  (when (equal etaf-install--manifest-sync-in-flight key)
                    (setq etaf-install--manifest-sync-in-flight nil))
                  (let ((parsed nil))
                    (unwind-protect
                        (when (and ok
                                   (= gen etaf-install--manifest-sync-gen)
                                   (file-readable-p tmp))
                          (setq parsed (etaf-install--parse-manifest-file tmp))
                          (when parsed
                            (make-directory (file-name-directory cache-file) t)
                            (rename-file tmp cache-file t)
                            (etaf-install--apply-manifest-cache base cache-file parsed)))
                      (when (file-exists-p tmp)
                        (ignore-errors (delete-file tmp))))
                    (when (functionp callback)
                      (funcall callback parsed))))))
          (condition-case nil
              (progn
                (make-directory (file-name-directory cache-file) t)
                (when (file-exists-p tmp) (delete-file tmp))
                (if curl
                    (make-process
                     :name "etaf-manifest-sync"
                     :buffer nil
                     :command (list curl "-fsSL" "--connect-timeout" "8"
                                    "--max-time" "15" "-o" tmp url)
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
                           (unless (plist-get status :error)
                             (goto-char (point-min))
                             (when (re-search-forward "\r?\n\r?\n" nil t)
                               (let ((coding-system-for-write 'utf-8-unix))
                                 (write-region (point) (point-max) tmp nil 'silent))
                               (setq ok t)))
                         (when (buffer-live-p buf)
                           (kill-buffer buf)))
                       (funcall finish ok)))
                   nil t t))
                t)
            (error
             (funcall finish nil)
             nil)))))))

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
                      (desc (cadr (assq sym package-archive-contents)))
                      (avail (and desc (package-version-join (package-desc-version desc))))
                      (mver (etaf-install--manifest-package-version sym))
                      (stamp (etaf-install--manifest-package-updated sym)))
                 (and avail
                      (or (not (equal mver avail))
                          (null stamp)))))
             etaf-install--targets))))))

(defun etaf-install--parse-iso-time (stamp)
  "Parse ISO 8601 timestamp string STAMP into an Emacs time value, or nil."
  (when (and (stringp stamp) (not (string-empty-p stamp)))
    (ignore-errors (parse-iso8601-time-string stamp))))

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

(defun etaf-install--catalog-entry-to-target (name record)
  "Convert manifest catalog NAME and RECORD hash table into a target tuple."
  (let* ((pkg (intern name))
         (label (or (gethash "label" record) name))
         (group-name (or (gethash "group" record) "application"))
         (group (or (intern-soft group-name) 'application))
         (open-name (or (gethash "open" record) ""))
         (open-sym (and (stringp open-name)
                        (not (string-empty-p open-name))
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
                 (when (hash-table-p record)
                   (push (etaf-install--catalog-entry-to-target name record) entries)))
               catalog))
    entries))

(defun etaf-install--archive-targets ()
  "Return community packages this table does not curate.

  They are installed the same way as a curated target, in the group and under
  the label the archive states. The open command and the capability checks
  belong to whoever wrote such a package, so its row carries neither."
  (let ((records (etaf-install--community))
        (dynamic-catalog (etaf-install--catalog-targets))
        extra)
    (when (hash-table-p records)
      (maphash (lambda (name record)
                 (let ((sym (intern name)))
                   (when (and (not (assq sym etaf-install--targets))
                              (not (assq sym dynamic-catalog))
                              (assq sym package-archive-contents))
                     (push (list sym
                                 (or (gethash "label" record) name)
                                 (or (intern-soft (or (gethash "group" record) "application"))
                                     'application)
                                 (intern-soft (or (gethash "open" record) "")))
                           extra))))
               records))
    (nreverse extra)))

(defconst etaf-install--group-labels
  '((application . "Application")
    (game . "Game")
    (extension . "Extension")
    (framework . "Framework"))
  "Menu prefix for each target group, in display order.")

(defconst etaf-install--group-descriptions
  '((application . "Standalone end-user applications")
    (game . "Playable games built on ETAF")
    (extension . "Add-on extensions managed by etaf-ext")
    (framework . "Core libraries & frameworks (installed automatically as dependencies)"))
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

;;; Manual system CLI catalog and platform install commands

(defvar etaf-install--package-manager-override nil
  "Internal test override for `etaf-install--detect-package-manager'.
When set to a package manager symbol (such as `brew', `apt', `pacman' or
`winget'), forces that package manager; when `none', simulates none found.")

(defconst etaf-install--cli-catalog
  '((ffmpeg
     :name "ffmpeg" :label "ffmpeg" :binaries ("ffmpeg" "ffprobe")
     :packages ((brew . "ffmpeg") (apt . "ffmpeg") (dnf . "ffmpeg")
                (pacman . "ffmpeg") (zypper . "ffmpeg")
                (winget . "Gyan.FFmpeg") (scoop . "ffmpeg") (choco . "ffmpeg"))
     :purpose "Video decoding, ffprobe metadata and inline playback.")
    (mpv
     :name "mpv" :label "mpv" :binaries ("mpv")
     :packages ((brew . "mpv") (apt . "mpv") (dnf . "mpv")
                (pacman . "mpv") (zypper . "mpv")
                (winget . "shinchiro.mpv") (scoop . "mpv") (choco . "mpv"))
     :purpose "Audio playback engine.")
    (node
     :name "node" :label "Node.js" :binaries ("node")
     :packages ((brew . "node") (apt . "nodejs") (dnf . "nodejs")
                (pacman . "nodejs") (zypper . "nodejs22")
                (winget . "OpenJS.NodeJS.LTS") (scoop . "nodejs-lts")
                (choco . "nodejs-lts"))
     :purpose "Runs the package's bundled JavaScript backend (Node.js 22+).")
    (python3
     :name "python3" :label "Python 3" :binaries ("python3")
     :packages ((brew . "python") (apt . "python3") (dnf . "python3")
                (pacman . "python") (zypper . "python3")
                (winget . "Python.Python.3.12") (scoop . "python")
                (choco . "python"))
     :purpose "Runs Python helper scripts or game-engine virtual environments.")
    (rsvg-convert
     :name "rsvg-convert" :label "rsvg-convert" :binaries ("rsvg-convert")
     :extra-paths ("/opt/homebrew/bin/rsvg-convert"
                   "/usr/local/bin/rsvg-convert"
                   "/usr/bin/rsvg-convert")
     :packages ((brew . "librsvg") (apt . "librsvg2-bin")
                (dnf . "librsvg2-tools") (pacman . "librsvg")
                (zypper . "rsvg-convert") (scoop . "librsvg"))
     :purpose "Converts vector SVG pages to PDF (SVG/live preview need none).")
    (telega-server
     :name "telega-server" :label "telega-server" :binaries ("telega-server")
     :packages nil
     :custom-note
     "Install TDLib (e.g. brew install tdlib), then run M-x telega-server-build and ensure telega-server is on exec-path."
     :purpose "Native TDLib bridge required by Telega.")
    (qrencode
     :name "qrencode" :label "qrencode" :binaries ("qrencode")
     :packages ((brew . "qrencode") (apt . "qrencode") (dnf . "qrencode")
                (pacman . "qrencode") (zypper . "qrencode"))
     :purpose "Draws PNG QR codes for QR blocks and QR sign-in.")
    (git
     :name "git" :label "git" :binaries ("git")
     :packages ((brew . "git") (apt . "git") (dnf . "git")
                (pacman . "git") (zypper . "git")
                (winget . "Git.Git") (scoop . "git") (choco . "git"))
     :purpose "Powers git-log and git-diff live document widgets.")
    (rg
     :name "rg" :label "ripgrep (rg)" :binaries ("rg")
     :packages ((brew . "ripgrep") (apt . "ripgrep") (dnf . "ripgrep")
                (pacman . "ripgrep") (zypper . "ripgrep")
                (winget . "BurntSushi.ripgrep.MSVC") (scoop . "ripgrep")
                (choco . "ripgrep"))
     :purpose "Accelerates workspace backlink scans.")
    (dot
     :name "dot" :label "Graphviz (dot)" :binaries ("dot")
     :packages ((brew . "graphviz") (apt . "graphviz") (dnf . "graphviz")
                (pacman . "graphviz") (zypper . "graphviz")
                (winget . "Graphviz.Graphviz") (scoop . "graphviz")
                (choco . "graphviz"))
     :purpose "Renders Graphviz dot source blocks.")
    (plantuml
     :name "plantuml" :label "PlantUML" :binaries ("plantuml")
     :packages ((brew . "plantuml") (apt . "plantuml") (dnf . "plantuml")
                (pacman . "plantuml") (zypper . "plantuml")
                (scoop . "plantuml") (choco . "plantuml"))
     :purpose "Renders PlantUML source blocks.")
    (curl
     :name "curl" :label "curl" :binaries ("curl")
     :packages ((brew . "curl") (apt . "curl") (dnf . "curl")
                (pacman . "curl") (zypper . "curl")
                (winget . "cURL.cURL") (scoop . "curl") (choco . "curl"))
     :purpose "Calls HTTP APIs, translation engines and thumbnail/cover downloads.")
    (yt-dlp
     :name "yt-dlp" :label "yt-dlp" :binaries ("yt-dlp")
     :packages ((brew . "yt-dlp") (apt . "yt-dlp") (dnf . "yt-dlp")
                (pacman . "yt-dlp") (zypper . "yt-dlp")
                (winget . "yt-dlp.yt-dlp") (scoop . "yt-dlp") (choco . "yt-dlp"))
     :purpose "Resolves adaptive YouTube video/audio streams, chapters and subtitles."))
  "Catalog of external OS CLI tools users install themselves.
Excludes prebuilt native dynamic modules (auto-downloaded via
`etaf-install-native'), bundled `backends/' scripts shipped inside package
tarballs, and ETAF-managed game engines (`etaf-gamekit-install-*').")

(defconst etaf-install--system-tools
  '((etaf-export       :required (rsvg-convert))
    (etaf-translate    :optional (curl))
    (etaf-md           :optional (ffmpeg qrencode git))
    (etaf-org          :optional (ffmpeg qrencode git rg dot plantuml))
    (etaf-video-player :required (ffmpeg))
    (etaf-telega       :required (telega-server))
    (etaf-weread       :required (node))
    (etaf-ncm          :required (node python3 mpv) :optional (qrencode))
    (etaf-bili         :required (curl) :optional (node ffmpeg mpv))
    (etaf-youtube      :required (node yt-dlp curl) :optional (ffmpeg mpv))
    (etaf-xiangqi      :required (python3)
                       :managed-engines (("OpenSpiel runtime" etaf-gamekit-install-openspiel)))
    (etaf-tanks        :managed-engines (("Godot runtime" etaf-gamekit-install-godot))))
  "Manual system CLI and managed-engine metadata for curated ETAF targets.
`:required' and `:optional' list ONLY external OS CLI tool keys from
`etaf-install--cli-catalog'.  Auto-downloaded prebuilt native modules and
bundled package backends are intentionally excluded from `System CLI'.")

(defun etaf-install--detect-package-manager ()
  "Return the OS package manager available on PATH, or nil."
  (cond
   ((eq etaf-install--package-manager-override 'none) nil)
   (etaf-install--package-manager-override)
   ((eq system-type 'darwin)
    (and (executable-find "brew") 'brew))
   ((eq system-type 'windows-nt)
    (cond ((executable-find "winget") 'winget)
          ((executable-find "scoop") 'scoop)
          ((executable-find "choco") 'choco)))
   (t
    (cond ((or (executable-find "apt") (executable-find "apt-get")) 'apt)
          ((executable-find "dnf") 'dnf)
          ((executable-find "pacman") 'pacman)
          ((executable-find "zypper") 'zypper)
          ((executable-find "brew") 'brew)))))

(defun etaf-install--preferred-package-manager ()
  "Return the detected OS package manager, or this OS's standard default."
  (or (etaf-install--detect-package-manager)
      (pcase system-type
        ('darwin 'brew)
        ('windows-nt 'winget)
        (_ 'apt))))

(defun etaf-install--cli-installed-p (tool)
  "Return non-nil when manual system CLI TOOL is installed on this machine."
  (let* ((spec (cdr (assq tool etaf-install--cli-catalog)))
         (binaries (plist-get spec :binaries))
         (extras (plist-get spec :extra-paths)))
    (and binaries
         (cl-every
          (lambda (bin)
            (or (executable-find bin)
                (and extras
                     (cl-some #'file-executable-p extras))))
          binaries))))

(defun etaf-install--pm-command (pm packages)
  "Format one copyable shell command for package manager PM and PACKAGES."
  (let ((pkgs (delete-dups (delq nil (copy-sequence packages)))))
    (when pkgs
      (pcase pm
        ('brew (concat "brew install " (mapconcat #'identity pkgs " ")))
        ('apt (concat "sudo apt install " (mapconcat #'identity pkgs " ")))
        ('dnf (concat "sudo dnf install " (mapconcat #'identity pkgs " ")))
        ('pacman (concat "sudo pacman -S " (mapconcat #'identity pkgs " ")))
        ('zypper (concat "sudo zypper install " (mapconcat #'identity pkgs " ")))
        ('scoop (concat "scoop install " (mapconcat #'identity pkgs " ")))
        ('choco (concat "choco install " (mapconcat #'identity pkgs " ")))
        ('winget (mapconcat (lambda (p) (concat "winget install " p)) pkgs " && "))
        (_ nil)))))

(defun etaf-install--cli-install-commands (tools &optional pm)
  "Return combined copyable install command(s) for TOOLS under PM.
Return a list of command strings (usually 1 string combining OS packages)."
  (let* ((pm (or pm (etaf-install--preferred-package-manager)))
         (pm-pkgs nil)
         (custom-cmds nil))
    (dolist (tool (delete-dups (copy-sequence tools)))
      (let* ((spec (cdr (assq tool etaf-install--cli-catalog)))
             (pkg (cdr (assq pm (plist-get spec :packages))))
             (custom (plist-get spec :custom-cmd)))
        (cond
         (pkg (push pkg pm-pkgs))
         (custom (push custom custom-cmds)))))
    (let ((pm-cmd (etaf-install--pm-command pm (nreverse pm-pkgs)))
          (extras (delete-dups (nreverse custom-cmds))))
      (if pm-cmd (cons pm-cmd extras) extras))))

(defun etaf-install--cli-combined-command (tools &optional pm)
  "Return a single copyable shell command installing TOOLS, or nil."
  (let ((cmds (etaf-install--cli-install-commands tools pm)))
    (when cmds
      (mapconcat #'identity cmds " && "))))

(defun etaf-install--cli-remedy (tool &optional optional-p)
  "Return a platform-aware remedy sentence for missing manual CLI TOOL."
  (let* ((spec (cdr (assq tool etaf-install--cli-catalog)))
         (label (or (plist-get spec :label) (symbol-name tool)))
         (purpose (plist-get spec :purpose))
         (custom-note (plist-get spec :custom-note))
         (cmd (etaf-install--cli-combined-command (list tool)))
         (prefix (if optional-p "Optional: " "")))
    (cond
     (custom-note (concat prefix custom-note))
     (cmd (format "%sInstall %s (%s).%s"
                  prefix label cmd
                  (if purpose (concat " " purpose) "")))
     (t (format "%sInstall %s with your system package manager.%s"
                prefix label (if purpose (concat " " purpose) ""))))))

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
            (setq plist (plist-put plist :managed-engines
                                   (mapcar (lambda (pair)
                                             (list (car pair) (intern (cadr pair))))
                                           engs))))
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

(defun etaf-install--built-in-file-p (file)
  "Return non-nil when FILE belongs to this Emacs's own Lisp tree."
  (and file
       (let ((directory (or (and (boundp 'lisp-directory) lisp-directory)
                            (expand-file-name "../lisp" data-directory))))
         (file-in-directory-p file (file-name-as-directory directory)))))

(defun etaf-install--check-source (package)
  "Refuse unresolved source code or a preloaded checkout for PACKAGE."
  (let* ((library (locate-library (symbol-name package)))
         (loaded (car (cl-find-if
                       (lambda (entry) (member (cons 'provide package) (cdr entry)))
                       load-history)))
         (installed (cdr (assq package package-alist))))
    (dolist (file (delete-dups (delq nil (list library loaded))))
      (unless (or (etaf-install--built-in-file-p file)
                  (cl-some (lambda (descriptor)
                             (let ((directory (package-desc-dir descriptor)))
                               (and directory (file-in-directory-p file directory))))
                           installed))
        (user-error "%s already comes from %s; keep that installation or remove its load-path entry and restart before using package.el"
                    package file)))))

(defun etaf-install--check-plan (descriptor &optional installed-only)
  "Check sources in DESCRIPTOR's dependency closure.
INSTALLED-ONLY checks offline reopening without computing an upgrade plan."
  (let* ((plan (unless installed-only
                 (package-compute-transaction
                  (list descriptor) (package-desc-reqs descriptor))))
         (pending (list descriptor))
         seen)
    (dolist (item plan)
      ;; A loaded installed package must be restarted before its replacement
      ;; can be used.  A built-in is always loaded; install its replacement for
      ;; the next session instead of aborting before this one can finish.
      (when (and (featurep (package-desc-name item))
                 (not (package-installed-p (package-desc-name item)
                                           (package-desc-version item)))
                 (not (package-built-in-p (package-desc-name item))))
        (user-error "A newer %s is required; restart Emacs and install before opening ETAF"
                    (package-desc-name item))))
    (while pending
      (let* ((item (pop pending))
             (name (package-desc-name item)))
        (unless (memq name seen)
          (push name seen)
          (etaf-install--check-source name)
          (dolist (requirement (package-desc-reqs item))
            (let ((dependency (or (cl-find (car requirement) plan :key #'package-desc-name)
                                  (cadr (assq (car requirement) package-alist)))))
              (when dependency (push dependency pending)))))))))

(defun etaf-install--added-packages (before)
  "Return descriptors added to `package-alist' since BEFORE."
  (cl-loop for (_ . descriptors) in package-alist
           append (cl-remove-if
                   (lambda (descriptor)
                     (cl-find (package-desc-full-name descriptor) before
                              :key #'package-desc-full-name :test #'equal))
                   descriptors)))


(defun etaf-install--version-string (version)
  "Return VERSION as a dotted string, or nil."
  (and version (package-version-join version)))

(defun etaf-install--live-installed-descs (package)
  "Return live installed descriptors for PACKAGE from `package-alist'."
  (let ((descs (cdr (assq package package-alist))))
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

(provide 'etaf-install-catalog)
;;; etaf-install-catalog.el ends here
