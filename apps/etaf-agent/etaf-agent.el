;;; etaf-agent.el --- Asynchronous multi-task natural-language agent for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27") (etaf-ui "0.3.22"))
;; Keywords: convenience, tools, ui
;; URL: https://github.com/emacs-taf/emacs-taf

;;; Commentary:

;; Public API
;;
;; `etaf-agent' decouples human reading from application mutation across the
;; ETAF ecosystem.  Invoke `etaf-agent-ask' from any buffer, enter one natural
;; language instruction in the minibuffer, and immediately keep working in
;; Emacs while multiple background tasks run concurrently.
;;
;; At `T=0' (before entering the minibuffer), `etaf-agent-capture-context'
;; snapshots the active buffer, selection, focused Host, and open ETAF
;; sessions in < 1 ms so switching buffers or closing windows afterward never
;; misdirects in-flight tasks.  Background workers inspect registered package
;; `;;; Commentary:' Public APIs directly via `etaf-agent-package-api' and
;; evaluate plain public Elisp functions inside a `save-selected-window' and
;; prompt-blocking boundary, updating live `etaf-ref' views or headless stores
;; without stealing focus.  Active tasks publish to `etaf-activity-*' (and
;; `global-mode-string' when `etaf-agent-mode' is active), while execution
;; progress, approval prompts, and completions surface as bottom-right stacked
;; floating notification cards (`etaf-posframe-show') and publish to
;; `etaf-notify' without polluting Emacs's minibuffer.
;;
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below `lisp/' from
;; consumers.  This Commentary is the authoritative export list.
;;
;; Error: etaf-agent-error
;; Signals an invalid ETAF Agent prompt, filter scope, task ID, or blocked
;; background interactive prompt.
;;
;; Variable: etaf-agent-buffer-name
;; Buffer name of the `*ETAF Agent*' read-only task monitor.
;;
;; Variable: etaf-agent-endpoint
;; OpenAI-compatible Chat Completions endpoint URL for background workers.
;;
;; Variable: etaf-agent-model
;; Model identifier sent to `etaf-agent-endpoint'.
;;
;; Variable: etaf-agent-api-key
;; API key string, zero-argument function, or nil (`DEEPSEEK_API_KEY' /
;; `OPENAI_API_KEY' environment fallback).
;;
;; Variable: etaf-agent-curl-program
;; Executable name or path of `curl' used for non-blocking HTTP requests.
;;
;; Variable: etaf-agent-max-concurrency
;; Maximum number of background agent tasks running simultaneously.
;;
;; Variable: etaf-agent-max-steps
;; Maximum inspect/eval turns allowed per task.
;;
;; Variable: etaf-agent-request-timeout
;; Timeout in seconds for a single asynchronous model request.
;;
;; Variable: etaf-agent-notify-ttl
;; Display duration in seconds for completion notifications.
;;
;; Variable: etaf-agent-async-eval-timeout
;; Timeout in seconds for a single asynchronous callback evaluation step.
;;
;; Variable: etaf-agent-backend-function
;; Optional custom async transport `(messages on-done on-error) -> cancel-fn'.
;;
;; Variable: etaf-agent-keys
;; Customizable `(KEY COMMAND LABEL)' read-only camera keybindings in `*ETAF Agent*'.
;;
;; Variable: etaf-agent-theme
;; Unified per-application dual-theme configuration (`inherit' by default).
;;
;; Variable: etaf-agent-mode
;; Non-nil when the global `etaf-agent-mode' minor mode is active.
;;
;; Function: etaf-agent-mode (&optional arg)
;;;###autoload (autoload 'etaf-agent-mode "etaf-agent" nil t)
;; Toggle bottom-right floating notification cards and `mode-line' indicator
;; for concurrent background agent tasks.
;;
;; Function: etaf-agent-ask (prompt &optional context)
;;;###autoload (autoload 'etaf-agent-ask "etaf-agent" nil t)
;; Capture `T=0' CONTEXT before minibuffer input, read PROMPT, and dispatch
;; asynchronously in the background, returning the positive integer task ID.
;;
;; Function: etaf-agent-submit (prompt &optional context)
;;;###autoload (autoload 'etaf-agent-submit "etaf-agent" nil nil)
;; Enqueue PROMPT non-interactively with optional `T=0' CONTEXT and return
;; its positive integer task ID immediately.
;;
;; Function: etaf-agent-capture-context (&optional window)
;;;###autoload (autoload 'etaf-agent-capture-context "etaf-agent" nil nil)
;; Return a detached `T=0' context snapshot plist (`:captured-at', `:origin',
;; `:open-apps', `:registered-apps') for WINDOW.
;;
;; Function: etaf-agent-package-api (package)
;;;###autoload (autoload 'etaf-agent-package-api "etaf-agent" nil nil)
;; Return the authoritative `;;; Commentary:' Public API text for PACKAGE, or nil.
;;
;; Function: etaf-agent-tasks (&optional status)
;;;###autoload (autoload 'etaf-agent-tasks "etaf-agent" nil nil)
;; Return detached task plists newest-first, optionally filtered by STATUS
;; (`all', `active', `queued', `running', `done', `error', `cancelled').
;;
;; Function: etaf-agent-task (id)
;;;###autoload (autoload 'etaf-agent-task "etaf-agent" nil nil)
;; Return a detached task plist for integer ID, or nil.
;;
;; Function: etaf-agent-status ()
;;;###autoload (autoload 'etaf-agent-status "etaf-agent" nil nil)
;; Return aggregate counts `(:running :queued :active :done :error :cancelled :total :mode-line)'.
;;
;; Function: etaf-agent-cancel (id)
;;;###autoload (autoload 'etaf-agent-cancel "etaf-agent" nil nil)
;; Cancel queued or running task ID and return non-nil when cancelled.
;;
;; Function: etaf-agent-cancel-all ()
;;;###autoload (autoload 'etaf-agent-cancel-all "etaf-agent" nil t)
;; Cancel all queued and running tasks and return the cancelled count.
;;
;; Function: etaf-agent-clear (&optional include-all)
;;;###autoload (autoload 'etaf-agent-clear "etaf-agent" nil t)
;; Remove finished tasks (or cancel and clear all when INCLUDE-ALL is non-nil).
;;
;; Function: etaf-agent-set-filter (scope)
;;;###autoload (autoload 'etaf-agent-set-filter "etaf-agent" nil nil)
;; Switch read-only monitor lens SCOPE (`all', `active', `done', `error').
;;
;; Function: etaf-agent-select-task (id)
;;;###autoload (autoload 'etaf-agent-select-task "etaf-agent" nil nil)
;; Select task ID in the read-only monitor detail pane.
;;
;; Function: etaf-agent-move-selection (delta)
;;;###autoload (autoload 'etaf-agent-move-selection "etaf-agent" nil nil)
;; Move read-only monitor selection by DELTA rows and return selected task ID.
;;
;; Function: etaf-agent-next-task ()
;;;###autoload (autoload 'etaf-agent-next-task "etaf-agent" nil t)
;; Interactive camera command selecting the next task row.
;;
;; Function: etaf-agent-prev-task ()
;;;###autoload (autoload 'etaf-agent-prev-task "etaf-agent" nil t)
;; Interactive camera command selecting the previous task row.
;;
;; Function: etaf-agent-filter-all ()
;;;###autoload (autoload 'etaf-agent-filter-all "etaf-agent" nil t)
;; Interactive camera command switching monitor lens to `all'.
;;
;; Function: etaf-agent-filter-active ()
;;;###autoload (autoload 'etaf-agent-filter-active "etaf-agent" nil t)
;; Interactive camera command switching monitor lens to `active'.
;;
;; Function: etaf-agent-filter-done ()
;;;###autoload (autoload 'etaf-agent-filter-done "etaf-agent" nil t)
;; Interactive camera command switching monitor lens to `done'.
;;
;; Function: etaf-agent-filter-error ()
;;;###autoload (autoload 'etaf-agent-filter-error "etaf-agent" nil t)
;; Interactive camera command switching monitor lens to `error'.
;;
;; Function: etaf-agent-toggle-detail ()
;;;###autoload (autoload 'etaf-agent-toggle-detail "etaf-agent" nil t)
;; Toggle expanded Elisp code and output trace for the selected task.
;;
;; Function: etaf-agent-cancel-selected ()
;;;###autoload (autoload 'etaf-agent-cancel-selected "etaf-agent" nil t)
;; Cancel the currently selected active or waiting task.
;;
;; Function: etaf-agent-followup-task ()
;;;###autoload (autoload 'etaf-agent-followup-task "etaf-agent" nil t)
;; Open the selected task's Superchat Tape in `superchat-chat' for follow-up.
;;
;; Function: etaf-agent-undo-task ()
;;;###autoload (autoload 'etaf-agent-undo-task "etaf-agent" nil t)
;; Atomically roll back buffer mutations recorded by the selected task.
;;
;; Function: etaf-agent-approve-task ()
;;;###autoload (autoload 'etaf-agent-approve-task "etaf-agent" nil t)
;; Approve the waiting high-risk call on the selected task once.
;;
;; Function: etaf-agent-always-allow-task ()
;;;###autoload (autoload 'etaf-agent-always-allow-task "etaf-agent" nil t)
;; Always allow the waiting high-risk tool on the selected task's timeline.
;;
;; Function: etaf-agent-deny-task ()
;;;###autoload (autoload 'etaf-agent-deny-task "etaf-agent" nil t)
;; Deny the waiting high-risk call on the selected task.
;;
;; Function: etaf-agent-learn-task ()
;;;###autoload (autoload 'etaf-agent-learn-task "etaf-agent" nil t)
;; Draft a reusable learned skill from verified recipes on the Tape.
;;
;; Function: etaf-agent-register-superchat-pack ()
;;;###autoload (autoload 'etaf-agent-register-superchat-pack "etaf-agent" nil nil)
;; Register the `'etaf' declarative Framework Pack when Superchat is loaded.
;;
;; Function: etaf-agent-view ()
;;;###autoload (autoload 'etaf-agent-view "etaf-agent" nil nil)
;; Return the embeddable Read-Only Live UI View for `etaf-agent'.
;;
;; Function: etaf-agent-open ()
;;;###autoload (autoload 'etaf-agent-open "etaf-agent" nil t)
;; Open or select the `*ETAF Agent*' Read-Only Live UI monitor buffer.
;;
;; Function: etaf-agent-close ()
;;;###autoload (autoload 'etaf-agent-close "etaf-agent" nil t)
;; Close the `*ETAF Agent*' monitor buffer while leaving tasks running.
;;
;; Function: etaf-agent-doctor ()
;;;###autoload (autoload 'etaf-agent-doctor "etaf-agent" nil nil)
;; Return capability facts plist (`:required', `:optional', `:endpoint', `:model').

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-agent")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-agent.el" dir))
                                (file-exists-p (expand-file-name "etaf-agent.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agent-theme)
(require 'etaf-agent-context)
(require 'etaf-agent-eval)
(require 'etaf-agent-backend)
(require 'etaf-agent-scheduler)
(require 'etaf-agent-bridge)
(require 'etaf-agent-views)
(require 'etaf-agent-toast)
(require 'etaf-agent-app)

;;;###autoload
(with-eval-after-load 'etaf
  (etaf-app-register 'etaf-agent
    :title "Agent"
    :icon "✦"
    :category 'utility
    :description "Asynchronous multi-task natural-language agent for ETAF"
    :feature 'etaf-agent
    :theme 'inherit
    :open 'etaf-agent-open
    :doctor 'etaf-agent-doctor
    :hosts '(buffer)))

(provide 'etaf-agent)
;;; etaf-agent.el ends here
