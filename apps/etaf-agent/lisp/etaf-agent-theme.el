;;; etaf-agent-theme.el --- Customization, errors, and theme for etaf-agent -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Defines the error condition, user options, and dual-theme palette helpers
;; for `etaf-agent'.

;;; Code:

(require 'cl-lib)
(require 'etaf)

(define-error 'etaf-agent-error "Invalid ETAF Agent operation")

(defgroup etaf-agent nil
  "Asynchronous multi-task natural-language agent for ETAF applications."
  :group 'etaf
  :prefix "etaf-agent-")

(defcustom etaf-agent-buffer-name "*ETAF Agent*"
  "Buffer name of the read-only live task monitor."
  :type 'string
  :group 'etaf-agent)

(defcustom etaf-agent-endpoint "https://api.deepseek.com/v1/chat/completions"
  "OpenAI-compatible Chat Completions endpoint URL used by background workers."
  :type 'string
  :group 'etaf-agent)

(defcustom etaf-agent-model "deepseek-chat"
  "Model identifier sent to `etaf-agent-endpoint'."
  :type 'string
  :group 'etaf-agent)

(defcustom etaf-agent-api-key nil
  "API key for `etaf-agent-endpoint'.
May be a string, a zero-argument function returning a string, or nil to read
`DEEPSEEK_API_KEY' and then `OPENAI_API_KEY' from the environment."
  :type '(choice (const :tag "From environment" nil)
                 string
                 function)
  :group 'etaf-agent)

(defcustom etaf-agent-curl-program "curl"
  "Executable name or path of `curl' used for non-blocking HTTP requests."
  :type 'string
  :group 'etaf-agent)

(defcustom etaf-agent-max-concurrency 3
  "Maximum number of agent tasks running concurrently in the background."
  :type 'integer
  :group 'etaf-agent)

(defcustom etaf-agent-max-steps 8
  "Maximum inspect/eval turns allowed for a single background task."
  :type 'integer
  :group 'etaf-agent)

(defcustom etaf-agent-request-timeout 60
  "Timeout in seconds for a single asynchronous model request."
  :type 'number
  :group 'etaf-agent)

(defcustom etaf-agent-notify-ttl 5.0
  "Display duration in seconds for bottom-right task completion cards."
  :type 'number
  :group 'etaf-agent)

(defcustom etaf-agent-async-eval-timeout 15.0
  "Timeout in seconds for a single `eval_async' callback evaluation step."
  :type 'number
  :group 'etaf-agent)

(defcustom etaf-agent-backend-function nil
  "Optional custom asynchronous transport function overriding built-in HTTP.
When non-nil, called as `(FUNCALL FN MESSAGES ON-DONE ON-ERROR)' where
MESSAGES is a list of `(:role ROLE :content TEXT)' plists, ON-DONE receives
the assistant response string, and ON-ERROR receives an error string.  Must
return a zero-argument cancel function or nil."
  :type '(choice (const :tag "Built-in OpenAI-compatible HTTP" nil)
                 function)
  :group 'etaf-agent)

(defcustom etaf-agent-keys
  '(("j" etaf-agent-next-task "Next task")
    ("k" etaf-agent-prev-task "Previous task")
    ("1" etaf-agent-filter-all "Show all tasks")
    ("2" etaf-agent-filter-active "Show active tasks")
    ("3" etaf-agent-filter-done "Show completed tasks")
    ("4" etaf-agent-filter-error "Show failed or waiting tasks")
    ("v" etaf-agent-toggle-detail "Expand or fold code trace")
    ("f" etaf-agent-followup-task "Follow up task in Superchat")
    ("u" etaf-agent-undo-task "Atomically undo buffer edits")
    ("y" etaf-agent-approve-task "Approve waiting task once")
    ("a" etaf-agent-always-allow-task "Always allow tool on timeline")
    ("n" etaf-agent-deny-task "Deny waiting task call")
    ("x" etaf-agent-cancel-selected "Cancel selected task")
    ("c" etaf-agent-clear "Clear finished tasks")
    ("L" etaf-agent-learn-task "Distill verified skill"))
  "Read-only camera and control keys `(KEY COMMAND LABEL)' in `*ETAF Agent*'."
  :type '(repeat (list string symbol string))
  :group 'etaf-agent)

(etaf-define-app-theme etaf-agent 'inherit
  "Unified dual-theme configuration for `etaf-agent'."
  :group 'etaf-agent
  :title "ETAF Agent"
  :generate-helpers t
  :prefix "etaf-agent"
  :error-symbol 'etaf-agent-error)

(provide 'etaf-agent-theme)
;;; etaf-agent-theme.el ends here
