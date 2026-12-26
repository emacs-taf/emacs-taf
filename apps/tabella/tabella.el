;;; tabella.el --- Local-first pages, structured databases, and workspaces -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27") (etaf-ui "0.3.22") (etaf-doc "0.1.5"))
;; Keywords: outlines, data, convenience, tools
;; URL: https://github.com/emacs-taf/emacs-taf

;;; Commentary:

;; Tabella is a local-first structured knowledge and database workspace for
;; Emacs built on ETAF.  Disk plain-text files (standard Markdown pages with
;; flat `tabella.*' YAML frontmatter, `base.json' schemas/views, and
;; `rows.jsonl' lightweight records) remain the single source of truth, while
;; `.tabella/index.sqlite3' (`etaf-db') provides a rebuildable high-speed
;; index.  Records materialize atomically into standalone Markdown pages on
;; demand (Row = Page = File).
;;
;; The UI pairs a calm two-pane canvas (collapsible left Sidebar + wide Main
;; Canvas) with on-demand Side Peek / Center Peek drawers, borderless inline
;; page property tables, minimalist Tables with Calculate footers, and Kanban
;; Boards with hidden-group rails.  All colours derive from the active Emacs
;; theme and the native mode-line is preserved.
;;
;; Public API
;;
;; Load this package with (require 'tabella) after adding this repository root
;; and ETAF provider roots to `load-path'.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from
;; consumers.  This Commentary is the authoritative export list;
;; implementations and precise docstrings remain beside their definitions.
;;
;; Variable: tabella-default-workspace
;; Default directory path for the Tabella workspace.
;;
;; Variable: tabella-buffer-name
;; Buffer name of the mounted Tabella workspace.
;;
;; Variable: tabella-sidebar-width
;; Default width in columns of the collapsible left sidebar on wide frames.
;;
;; Variable: tabella-peek-style
;; Default opening style for database records (`side-peek', `center-peek', or
;; `full-page').
;;
;; Variable: tabella-peek-width-ratio
;; Fraction of the main canvas allocated to Side Peek when open on wide frames.
;;
;; Variable: tabella-split-preview-side
;; Side where the Markdown source window opens for live split editing.
;;
;; Variable: tabella-confirm-archive
;; When non-nil, prompt before archiving pages or records.
;;
;; Variable: tabella-seed-demo-on-empty
;; When non-nil, seed a starter workspace when opening an empty directory.
;;
;; Variable: tabella-keys
;; Customizable (KEY COMMAND LABEL) keybinding table for Tabella.
;;
;; Error: tabella-error
;; Tabella domain and storage error condition.
;;
;; Function: tabella (&optional directory)
;;;###autoload (autoload 'tabella "tabella" nil t)
;; Open the Tabella workspace at DIRECTORY (alias of `tabella-open').
;;
;; Function: tabella-open (&optional directory mount-options)
;;;###autoload (autoload 'tabella-open "tabella" nil t)
;; Open Tabella workspace at DIRECTORY and return its mounted buffer.
;;
;; Function: tabella-close ()
;;;###autoload (autoload 'tabella-close "tabella" nil t)
;; Close the Tabella workspace buffer.
;;
;; Function: tabella-sync (&optional directory)
;;;###autoload (autoload 'tabella-sync "tabella" nil t)
;; Incrementally sync workspace disk files into the SQLite index.
;;
;; Function: tabella-capture (title &optional base-id)
;;;###autoload (autoload 'tabella-capture "tabella" nil t)
;; Quickly capture TITLE into BASE-ID (or as a new Page when BASE-ID is nil).
;;
;; Function: tabella-doctor (&optional directory)
;;;###autoload (autoload 'tabella-doctor "tabella" nil t)
;; Return capability facts about Tabella workspace DIRECTORY as a plist.
;;
;; Function: tabella-create (&rest options)
;; Create a headless Tabella session from OPTIONS (`:workspace', `:seed').
;;
;; Function: tabella-view (session)
;; Return mountable ETAF root View for headless SESSION.
;;
;; Function: tabella-state (session)
;; Return public read-only state snapshot plist of SESSION (`:workspace',
;; `:target', `:peek', `:pages', `:bases', `:records', `:base-list',
;; `:page-list', `:theme-mode').
;;
;; Function: tabella-bases (session)
;; Return detached list of active Base summary plists (`:id', `:title',
;; `:slug', `:description') in SESSION.
;;
;; Function: tabella-pages (session)
;; Return detached list of active Page summary plists (`:id', `:title',
;; `:parent-id', `:relpath') in SESSION.
;;
;; Function: tabella-destroy (session)
;; Release store resources held by headless SESSION.
;;
;; Function: tabella-create-page (session title &optional parent-id body props)
;; Create a Markdown page titled TITLE in SESSION and return its ID.
;;
;; Function: tabella-create-base (session title &optional description)
;; Create a Base titled TITLE in SESSION and return its ID.
;;
;; Function: tabella-add-property (session base-id name &optional type)
;; Add property column NAME of TYPE (default `"text"') to BASE-ID and return key.
;;
;; Function: tabella-create-record (session base-id title &optional values)
;; Create a lightweight record in BASE-ID of SESSION and return its ID.
;; VALUES may be an alist or plist keyed by property key/name (symbol or string).
;;
;; Function: tabella-update-record (session record-id key value)
;; Update property KEY (key or column name, string or symbol) of RECORD-ID to VALUE.
;;
;; Function: tabella-materialize-record (session record-id &optional initial-body)
;; Atomically materialize light RECORD-ID to Markdown file in SESSION.
;;
;; Function: tabella-query-base (session base-id &optional view-id)
;; Return filtered, sorted, grouped, and calculated projection for BASE-ID.
;;
;; Function: tabella-calculate-column (session base-id key calc-type)
;; Compute CALC-TYPE over active records of BASE-ID for property KEY.
;;
;; Variable: tabella-theme
;; Unified per-application theme configuration (`inherit' by default, following
;; `etaf-theme-family' and `etaf-theme-appearance').

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "tabella")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "tabella.el" dir))
                                (file-exists-p (expand-file-name "tabella.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'tabella-theme)
(require 'tabella-frontmatter)
(require 'tabella-schema)
(require 'tabella-query)
(require 'tabella-store)
(require 'tabella-model)
(require 'tabella-keys)
(require 'tabella-views-page)
(require 'tabella-views-table)
(require 'tabella-views-board)
(require 'tabella-views-modals)
(require 'tabella-views-shell)
(require 'tabella-actions)
(require 'tabella-app)

;;;###autoload
(with-eval-after-load 'etaf
  (etaf-app-register 'tabella
    :title "Tabella"
    :icon "▤"
    :category 'productivity
    :feature 'tabella
    :open 'tabella-open
    :doctor 'tabella-doctor
    :hosts '(buffer)))

(provide 'tabella)
;;; tabella.el ends here
