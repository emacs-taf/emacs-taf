;;; etaf-agenda.el --- Daily log, task list, calendar and habits in one model -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.2.1
;; Package-Requires: ((emacs "29.1") (etaf "0.3.28") (etaf-ui "0.3.23"))
;; Keywords: convenience, calendar
;; URL: https://github.com/emacs-taf/etaf-agenda

;;; Commentary:

;; ETAF Agenda keeps a personal agenda in one single-canvas Emacs buffer:
;; today's overdue/events/tasks/notes/migrated items, a month/week calendar,
;; a grouped task list, staged project progress, a 21-day square-tile habit
;; matrix and a monthly review dashboard.  All records live in one local
;; SQLite database, and `etaf-ui's generalized paired Light/Dark dual-theme
;; system (18 built-in Light/Dark families, user `etaf-custom-themes' and
;; `native' Emacs-face mode) repaints in place cleanly across themes or via `V'.
;;
;; Navigation integrates with ETAF's native pane and keyboard contract: M-1..M-6
;; switch views, `Tab'/`S-Tab' and arrow keys move across panes and controls,
;; `;' (active pane) and `F' (full canvas) invoke prefix-free home-row
;; quick-jump badges for 100% keyboard reach, `J'/`K' and
;; `C-d'/`C-u' jump groups and half-pages, `.' opens inline item actions,
;; `:' opens the command palette, `j'/`k' move rows, `a'/`e' edit in place
;; with a zero-wireframe 1-line capture bar, on-demand 2D borderless attribute
;; rows (`Tab'/`Down' expands rows, `Up'/`Down' switches rows, `Left'/`Right'
;; selects directly, `Space' toggles tags/presets, `C-RET' batch next) and
;; live `@'/`+'/`#' inline candidates,
;; `RET' opens the interactive right-rail inspector, `x' completes or checks
;; off habits, `m' migrates smartly, `u' undoes the last mutation and `?'
;; opens the native help modal.
;;
;; Load this package with (require 'etaf-agenda) after adding this repository
;; root and the ETAF, ETAF UI and ETAF DB roots to `load-path'.
;;
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from
;; consumers.  This Commentary is the authoritative export list;
;; implementations and precise docstrings stay beside their definitions.
;;
;; Function: etaf-agenda-open (&optional file mount-options)
;;;###autoload (autoload 'etaf-agenda-open "etaf-agenda" nil t)
;; Mount or switch to the agenda over the SQLite database at FILE and return
;; its buffer.  When `*Agenda*' is already mounted over the same FILE and
;; MOUNT-OPTIONS is nil, preserves active view, filters and undo history.
;; FILE defaults to `etaf-agenda-database-file'; directories and tables are
;; created on first use and older schemas migrate in order.  MOUNT-OPTIONS is
;; forwarded to `etaf-app-open' for tests and scripts that pin viewport sizes.
;; Closing the buffer releases the model and store.
;;
;; Function: etaf-agenda-close ()
;;;###autoload (autoload 'etaf-agenda-close "etaf-agenda" nil t)
;; Close the agenda buffer.  Signals `user-error' when it is not open.
;;
;; Function: etaf-agenda-capture (text)
;;;###autoload (autoload 'etaf-agenda-capture "etaf-agenda" nil t)
;; Add one entry from natural-language TEXT and return its title.
;; Understands dates anywhere as bounded words (`today', `tomorrow', `fri',
;; `next mon', `Dec 20', `今天', `明天', `周五', `下周一', `2026-11-25',
;; `12-20', `12月20日'), times (`15:00', `15:00-16:00'), priority (`!1'..`!3',
;; `P1'..`P3'), tags (`#tag'), area (`@area' or `@"Area Name"'), project
;; (`+project' or `+"Project Name"'), estimate
;; (`~30m', `~1.5h'), deadline (`due:fri', `截止:周五'), recurrence
;; (`repeat:weekly', `every:day', `重复:每周'), habits (`daily', `weekdays',
;; `weekly', `3x/week', `每天', `工作日', `每周3次') and leading `- ' (note) or
;; `? ' (question).  Unrecognised tokens remain in the title.  Works inside an
;; agenda buffer and globally from any Emacs buffer.
;;
;; Function: etaf-agenda-search (query)
;;;###autoload (autoload 'etaf-agenda-search "etaf-agenda" nil t)
;; Filter visible entries in the current agenda buffer by space-separated
;; keywords in QUERY (empty string clears search).
;;
;; Function: etaf-agenda-undo-last ()
;;;###autoload (autoload 'etaf-agenda-undo-last "etaf-agenda" nil t)
;; Undo the most recent entry or instance mutation (delete, drop, migrate,
;; toggle or property edit) in the current agenda buffer.
;;
;; Function: etaf-agenda-add-area (name)
;;;###autoload (autoload 'etaf-agenda-add-area "etaf-agenda" nil t)
;; Create a new area named NAME in the current agenda buffer and return its id.
;;
;; Function: etaf-agenda-add-project (name &optional goal)
;;;###autoload (autoload 'etaf-agenda-add-project "etaf-agenda" nil t)
;; Create a new project named NAME (with optional GOAL), switch to it and
;; return its id.
;;
;; Function: etaf-agenda-add-stage (name)
;;;###autoload (autoload 'etaf-agenda-add-stage "etaf-agenda" nil t)
;; Create a new stage named NAME in the current project and return its id.
;;
;; Function: etaf-agenda-complete (id-or-title &optional reopen)
;;;###autoload (autoload 'etaf-agenda-complete "etaf-agenda" nil t)
;; Mark active entry matching ID-OR-TITLE `"done"' (or `"open"' when REOPEN is
;; non-nil) in the live `*Agenda*' buffer or `etaf-agenda-database-file'.
;;
;; Function: etaf-agenda-delete (id-or-title)
;;;###autoload (autoload 'etaf-agenda-delete "etaf-agenda" nil t)
;; Soft-delete active entry matching ID-OR-TITLE (undoable via
;; `etaf-agenda-undo-last' when `*Agenda*' is open) and return its entry ID.
;;
;; Function: etaf-agenda-doctor ()
;;;###autoload (autoload 'etaf-agenda-doctor "etaf-agenda" nil t)
;; Return capability facts about the agenda database as a plist with keys
;; `:required', `:optional', `:file', `:directory', `:writable' and `:entries'.
;;
;; Function: etaf-agenda-state (&optional file)
;;;###autoload (autoload 'etaf-agenda-state "etaf-agenda" nil nil)
;; Return a plain read-only snapshot plist of the agenda database (`:file',
;; `:open', `:view', `:query', `:areas', `:projects', `:entries', `:habits').
;; Reads the open `*Agenda*' buffer when FILE is nil (or matches its database),
;; and otherwise inspects FILE (default `etaf-agenda-database-file') directly.
;;
;; Function: etaf-agenda-view-today ()
;;;###autoload (autoload 'etaf-agenda-view-today "etaf-agenda" nil t)
;; Show the Today page.
;;
;; Function: etaf-agenda-view-calendar ()
;;;###autoload (autoload 'etaf-agenda-view-calendar "etaf-agenda" nil t)
;; Show the Calendar page (year, month or 7-day week view plus selected day rail).
;;
;; Function: etaf-agenda-view-list ()
;;;###autoload (autoload 'etaf-agenda-view-list "etaf-agenda" nil t)
;; Show the List page grouped by time, area, project or status.
;;
;; Function: etaf-agenda-view-project ()
;;;###autoload (autoload 'etaf-agenda-view-project "etaf-agenda" nil t)
;; Show the Projects page with completion progress and stages.
;;
;; Function: etaf-agenda-view-habits ()
;;;###autoload (autoload 'etaf-agenda-view-habits "etaf-agenda" nil t)
;; Show the Habits page with its 21-day square-tile check-in matrix.
;;
;; Function: etaf-agenda-view-review ()
;;;###autoload (autoload 'etaf-agenda-view-review "etaf-agenda" nil t)
;; Show the Review page with monthly KPIs, breakdowns, heatmap and insights.
;;
;; Variable: etaf-agenda-language
;; Display language of the user interface (`"en"' by default; built-in major
;; languages: `"en"', `"zh-CN"', `"ja"', `"es"', `"fr"', `"de"').
;;
;; Variable: etaf-agenda-theme
;; Unified per-application theme configuration (`inherit' by default, following
;; `etaf-theme-family' and `etaf-theme-appearance' across 18 built-in
;; Light/Dark dual-theme families, user `etaf-custom-themes' and `native',
;; or pinning a specific family / `(:family FAMILY :appearance APPEARANCE)').
;;
;; Variable: etaf-agenda-database-file
;; Path to the default SQLite database opened by `etaf-agenda-open' and
;; targeted by global `etaf-agenda-capture' when no agenda buffer is open.
;;
;; Variable: etaf-agenda-key-bindings
;; Optional alist mapping action keywords (such as `:add', `:toggle',
;; `:migrate', `:restore') to custom key strings.
;;
;; Variable: etaf-agenda-section-limit
;; Initial visible rows mounted per section before progressive expansion.

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-agenda")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-agenda.el" dir))
                                (file-exists-p (expand-file-name "etaf-agenda.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf-agenda-i18n-locales)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-store)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-model-ops)
(require 'etaf-agenda-model-capture)
(require 'etaf-agenda-model-draft)
(require 'etaf-agenda-keys)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-capture)
(require 'etaf-agenda-views-today)
(require 'etaf-agenda-views-cal-cells)
(require 'etaf-agenda-views-calendar)
(require 'etaf-agenda-views-list)
(require 'etaf-agenda-views-habits)
(require 'etaf-agenda-views-chrome)
(require 'etaf-agenda-views-inspector)
(require 'etaf-agenda-views)
(require 'etaf-agenda-prompts)
(require 'etaf-agenda-commands)
(require 'etaf-agenda-app)

;;;###autoload
(with-eval-after-load 'etaf
  (etaf-app-register 'etaf-agenda
    :title "Agenda"
    :icon "A"
    :category 'productivity
    :theme 'inherit
    :feature 'etaf-agenda
    :open 'etaf-agenda-open
    :doctor 'etaf-agenda-doctor
    :hosts '(buffer)))

(provide 'etaf-agenda)
;;; etaf-agenda.el ends here
