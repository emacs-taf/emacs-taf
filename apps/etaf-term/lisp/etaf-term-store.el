;;; etaf-term-store.el --- Persistent command history via etaf-db -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Persists structured OSC 133 command history (metadata and output separated
;; across two tables) in SQLite through the public `etaf-db' Data Source
;; contract, with an automatic in-memory fallback when Emacs lacks SQLite
;; support.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)

(defcustom etaf-term-db-file
  (expand-file-name
   "emacs-taf/etaf-term.db"
   (or (getenv "XDG_DATA_HOME") (expand-file-name "~/.local/share")))
  "SQLite database file for `etaf-term' command history.
Set to nil to keep history in memory only."
  :type '(choice (const :tag "In-memory only" nil) file)
  :group 'etaf-term)

(defcustom etaf-term-history-ignore-patterns
  '("\\`[ \t]"
    "\\b\\(TOKEN\\|PASSWORD\\|PASSWD\\|SECRET\\|API_KEY\\|AUTH\\)=")
  "Regexps matching commands that must never be persisted to history."
  :type '(repeat regexp)
  :group 'etaf-term)

(defcustom etaf-term-history-max-output-chars 65536
  "Maximum output characters stored per command in the output split table."
  :type 'integer
  :group 'etaf-term)

(defvar etaf-term--store-active-file nil)
(defvar etaf-term--store-cmd-source nil)
(defvar etaf-term--store-out-source nil)
(defvar etaf-term--store-mem-commands nil)
(defvar etaf-term--store-seq 0)

(defun etaf-term--store-tables ()
  "Return plist of `etaf-db-table' descriptors for `etaf-term'."
  (list
   :commands
   (etaf-db-table
    'term-commands
    (list (etaf-db-column :id "id" :type 'text :primary t)
          (etaf-db-column :session_id "session_id" :type 'text)
          (etaf-db-column :project_dir "project_dir" :type 'text :nullable t)
          (etaf-db-column :cwd "cwd" :type 'text)
          (etaf-db-column :host "host" :type 'text)
          (etaf-db-column :command "command" :type 'text)
          (etaf-db-column :exit_code "exit_code" :type 'integer :nullable t)
          (etaf-db-column :started_at "started_at" :type 'integer)
          (etaf-db-column :duration_ms "duration_ms" :type 'integer :nullable t)
          (etaf-db-column :line_count "line_count" :type 'integer)
          (etaf-db-column :pinned "pinned" :type 'integer))
    :id)
   :outputs
   (etaf-db-table
    'term-command-outputs
    (list (etaf-db-column :id "id" :type 'text :primary t)
          (etaf-db-column :plain_text "plain_text" :type 'text))
    :id)))

(defun etaf-term--store-ensure ()
  "Initialize SQLite sources when `etaf-term-db-file' is configured and usable."
  (unless (equal etaf-term--store-active-file etaf-term-db-file)
    (setq etaf-term--store-active-file etaf-term-db-file
          etaf-term--store-cmd-source nil
          etaf-term--store-out-source nil
          etaf-term--store-mem-commands nil))
  (when (and etaf-term-db-file (null etaf-term--store-cmd-source))
    (condition-case nil
        (let* ((dir (file-name-directory etaf-term-db-file))
               (tables (etaf-term--store-tables)))
          (when dir (make-directory dir t))
          (let ((cmd-db (etaf-db-initialize
                         (etaf-db-database etaf-term-db-file (plist-get tables :commands))))
                (out-db (etaf-db-initialize
                         (etaf-db-database etaf-term-db-file (plist-get tables :outputs)))))
            (setq etaf-term--store-cmd-source (etaf-db-source cmd-db)
                  etaf-term--store-out-source (etaf-db-source out-db))))
      (etaf-db-unavailable nil)
      (etaf-db-error nil)
      (file-error nil))))

(defun etaf-term--store-ignored-p (command)
  "Return non-nil when COMMAND matches `etaf-term-history-ignore-patterns'."
  (or (null command)
      (string-empty-p (string-trim command))
      (cl-some (lambda (rx) (string-match-p rx command))
               etaf-term-history-ignore-patterns)))

(defun etaf-term--store-record-command (session-id project-dir cwd host command
                                                   exit-code duration-ms output)
  "Persist one completed command record and its split output text."
  (unless (etaf-term--store-ignored-p command)
    (etaf-term--store-ensure)
    (let* ((now (truncate (float-time)))
           (id (format "cmd-%d-%d" now (cl-incf etaf-term--store-seq)))
           (plain (or output ""))
           (trimmed-out (if (> (length plain) etaf-term-history-max-output-chars)
                            (substring plain 0 etaf-term-history-max-output-chars)
                          plain))
           (lines (if (string-empty-p trimmed-out)
                      0
                    (1+ (cl-count ?\n trimmed-out))))
           (meta (list :id id
                       :session_id (or session-id "local")
                       :project_dir (or project-dir cwd)
                       :cwd (or cwd default-directory)
                       :host (or host "local")
                       :command (string-trim command)
                       :exit_code (or exit-code 0)
                       :started_at now
                       :duration_ms (or duration-ms 0)
                       :line_count lines
                       :pinned 0))
           (out-row (list :id id :plain_text trimmed-out)))
      (push (append meta (list :plain_text trimmed-out)) etaf-term--store-mem-commands)
      (when (> (length etaf-term--store-mem-commands) 500)
        (setcdr (nthcdr 499 etaf-term--store-mem-commands) nil))
      (when (and etaf-term--store-cmd-source etaf-term--store-out-source)
        (condition-case nil
            (let ((c-ctrl (etaf-data-controller
                           etaf-term--store-cmd-source :auto-load nil))
                  (o-ctrl (etaf-data-controller
                           etaf-term--store-out-source :auto-load nil)))
              (unwind-protect
                  (progn
                    (etaf-data-mutate c-ctrl 'insert meta)
                    (when (> (length trimmed-out) 0)
                      (etaf-data-mutate o-ctrl 'insert out-row)))
                (etaf-data-stop c-ctrl)
                (etaf-data-stop o-ctrl)))
          ((etaf-db-error sqlite-error file-error) nil)))
      meta)))

(defun etaf-term--store-search-commands (&optional query limit)
  "Return recent commands matching substring QUERY, newest first, up to LIMIT."
  (etaf-term--store-ensure)
  (let* ((cap (or limit 50))
         (q (and (stringp query) (downcase (string-trim query))))
         (rows (if etaf-term--store-cmd-source
                   (or (condition-case nil
                           (let ((ctrl (etaf-data-controller
                                        etaf-term--store-cmd-source
                                        :auto-load t :page-size 500)))
                             (unwind-protect
                                 (copy-sequence (etaf-data-items ctrl))
                               (etaf-data-stop ctrl)))
                         ((etaf-db-error sqlite-error file-error) nil))
                       etaf-term--store-mem-commands)
                 etaf-term--store-mem-commands))
         (filtered
          (if (or (null q) (string-empty-p q))
              rows
            (cl-remove-if-not
             (lambda (r)
               (or (string-match-p (regexp-quote q)
                                   (downcase (or (plist-get r :command) "")))
                   (string-match-p (regexp-quote q)
                                   (downcase (or (plist-get r :cwd) "")))))
             rows)))
         (sorted (sort (copy-sequence filtered)
                       (lambda (a b)
                         (> (or (plist-get a :started_at) 0)
                            (or (plist-get b :started_at) 0))))))
    (cl-subseq sorted 0 (min cap (length sorted)))))

(provide 'etaf-term-store)
;;; etaf-term-store.el ends here
