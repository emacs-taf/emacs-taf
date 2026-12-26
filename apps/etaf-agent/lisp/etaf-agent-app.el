;;; etaf-agent-app.el --- Interactive entrypoints and global minor mode -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Provides the non-blocking `etaf-agent-ask' minibuffer command, read-only
;; camera navigation commands, `*ETAF Agent*' buffer lifecycle, `etaf-agent-mode'
;; mode-line integration, and `etaf-agent-doctor'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agent-theme)
(require 'etaf-agent-context)
(require 'etaf-agent-backend)
(require 'etaf-agent-bridge)
(require 'etaf-agent-scheduler)
(require 'etaf-agent-views)
(require 'etaf-agent-toast)

(declare-function superchat-capture-origin "superchat-dispatch" (&optional window))
(declare-function superchat-dispatch-approve "superchat-dispatch" (id-or-tape decision))
(declare-function superchat-dispatch-followup "superchat-dispatch" (id-or-tape &optional prompt))
(declare-function superchat-dispatch-undo "superchat-dispatch" (id-or-tape))
(declare-function superchat-learn "superchat-learn" (prefix))

(defun etaf-agent--prompt-string (ctx)
  "Build concise minibuffer prompt showing locked `T=0' target from CTX."
  (let* ((origin (plist-get ctx :origin))
         (app (plist-get origin :app))
         (buf (plist-get origin :buffer))
         (sel (plist-get origin :selection))
         (target (cond
                  ((and app sel) (format "%s · selection" app))
                  (app (format "%s" app))
                  (buf buf)
                  (t "Emacs"))))
    (format "Agent [%s] > " target)))

(defvar etaf-agent-prompt-history nil
  "Minibuffer input history for `etaf-agent-ask'.")

;;;###autoload
(defun etaf-agent-ask (prompt &optional context)
  "Dispatch natural-language PROMPT asynchronously without blocking Emacs.
When called interactively, freezes `T=0' workspace CONTEXT before opening the
minibuffer, reads one instruction line, immediately returns keyboard control
to the active buffer, and runs the task in the background."
  (interactive
   (if (etaf-agent--use-superchat-p)
       (let* ((orig (superchat-capture-origin))
              (app (cl-some (lambda (f) (plist-get f :app)) (plist-get orig :frameworks)))
              (label (format "Agent [%s%s] > "
                             (or app (plist-get orig :package) (plist-get orig :buffer) "Emacs")
                             (if (plist-get orig :region) " · region" ""))))
         (list (read-string label nil 'etaf-agent-prompt-history) orig))
     (let ((ctx (etaf-agent-capture-context)))
       (list (read-string (etaf-agent--prompt-string ctx)
                          nil 'etaf-agent-prompt-history)
             ctx))))
  (unless (bound-and-true-p etaf-agent-mode)
    (etaf-agent-mode 1))
  (etaf-agent-submit prompt context))

;;;###autoload
(defun etaf-agent-next-task ()
  "Select the next task row in the read-only monitor."
  (interactive)
  (etaf-agent-move-selection 1))

;;;###autoload
(defun etaf-agent-prev-task ()
  "Select the previous task row in the read-only monitor."
  (interactive)
  (etaf-agent-move-selection -1))

;;;###autoload
(defun etaf-agent-filter-all ()
  "Show all tasks in the read-only monitor."
  (interactive)
  (etaf-agent-set-filter 'all))

;;;###autoload
(defun etaf-agent-filter-active ()
  "Show running and queued tasks in the read-only monitor."
  (interactive)
  (etaf-agent-set-filter 'active))

;;;###autoload
(defun etaf-agent-filter-done ()
  "Show completed tasks in the read-only monitor."
  (interactive)
  (etaf-agent-set-filter 'done))

;;;###autoload
(defun etaf-agent-filter-error ()
  "Show failed, waiting, or cancelled tasks in the read-only monitor."
  (interactive)
  (etaf-agent-set-filter 'error))

(defun etaf-agent--selected-task ()
  "Return the currently selected task plist in the monitor, or nil."
  (let* ((scope (etaf-untracked (etaf-value etaf-agent--filter-ref)))
         (visible (etaf-agent-tasks scope))
         (sel (etaf-untracked (etaf-value etaf-agent--selected-ref))))
    (or (cl-find-if (lambda (x) (eql (plist-get x :id) sel)) visible)
        (car visible))))

;;;###autoload
(defun etaf-agent-toggle-detail ()
  "Toggle expanded Elisp code and output trace for the selected task."
  (interactive)
  (when-let* ((tk (etaf-agent--selected-task))
              (id (plist-get tk :id)))
    (let ((cur (etaf-untracked (etaf-value etaf-agent--expanded-ref))))
      (etaf-set-value etaf-agent--expanded-ref
                      (if (memq id cur) (delq id (copy-sequence cur)) (cons id cur))))))

;;;###autoload
(defun etaf-agent-cancel-selected ()
  "Cancel the currently selected active or waiting task."
  (interactive)
  (let ((tk (or (etaf-agent--selected-task)
                (user-error "No task selected"))))
    (unless (etaf-agent-cancel (plist-get tk :id))
      (user-error "Task #%d is not active" (plist-get tk :id)))))

;;;###autoload
(defun etaf-agent-followup-task ()
  "Open the selected task's Tape in `superchat-chat' for multi-turn follow-up."
  (interactive)
  (let ((tk (or (etaf-agent--selected-task)
                (user-error "No task selected"))))
    (unless (and (eq (plist-get tk :backend) 'superchat)
                 (fboundp 'superchat-dispatch-followup))
      (user-error "Task #%d is not backed by a Superchat Tape" (plist-get tk :id)))
    (superchat-dispatch-followup (plist-get tk :id))))

;;;###autoload
(defun etaf-agent-undo-task ()
  "Atomically roll back buffer mutations made by the selected task."
  (interactive)
  (let ((tk (or (etaf-agent--selected-task)
                (user-error "No task selected"))))
    (unless (and (eq (plist-get tk :backend) 'superchat)
                 (fboundp 'superchat-dispatch-undo))
      (user-error "Task #%d has no atomic undo record" (plist-get tk :id)))
    (let ((bufs (superchat-dispatch-undo (plist-get tk :id))))
      (etaf-notify (format "↺ #%d 已回滚修改" (plist-get tk :id))
                   :id (cons 'etaf-agent-undo (plist-get tk :id))
                   :app 'etaf-agent
                   :detail (string-join bufs ", ")
                   :variant 'info
                   :ttl etaf-agent-notify-ttl)
      bufs)))

;;;###autoload
(defun etaf-agent-approve-task ()
  "Approve the waiting high-risk tool call on the selected task once."
  (interactive)
  (let ((tk (or (etaf-agent--selected-task)
                (user-error "No task selected"))))
    (unless (and (eq (plist-get tk :status) 'waiting)
                 (fboundp 'superchat-dispatch-approve))
      (user-error "Task #%d is not waiting for approval" (plist-get tk :id)))
    (superchat-dispatch-approve (plist-get tk :id) 'allow)))

;;;###autoload
(defun etaf-agent-always-allow-task ()
  "Allow the waiting high-risk tool for the rest of the selected task."
  (interactive)
  (let ((tk (or (etaf-agent--selected-task)
                (user-error "No task selected"))))
    (unless (and (eq (plist-get tk :status) 'waiting)
                 (fboundp 'superchat-dispatch-approve))
      (user-error "Task #%d is not waiting for approval" (plist-get tk :id)))
    (superchat-dispatch-approve (plist-get tk :id) 'always)))

;;;###autoload
(defun etaf-agent-deny-task ()
  "Deny the waiting high-risk tool call on the selected task."
  (interactive)
  (let ((tk (or (etaf-agent--selected-task)
                (user-error "No task selected"))))
    (unless (and (eq (plist-get tk :status) 'waiting)
                 (fboundp 'superchat-dispatch-approve))
      (user-error "Task #%d is not waiting for approval" (plist-get tk :id)))
    (superchat-dispatch-approve (plist-get tk :id) 'deny)))

;;;###autoload
(defun etaf-agent-learn-task ()
  "Draft a reusable learned skill from verified recipes on the Tape."
  (interactive)
  (unless (and (require 'superchat-learn nil t) (fboundp 'superchat-learn))
    (user-error "Superchat `/learn` is not available"))
  (let* ((tk (etaf-agent--selected-task))
         (default-pfx (and tk (car (plist-get tk :targets))
                           (concat (symbol-name (car (plist-get tk :targets))) "-")))
         (pfx (read-string "Learn skill for package prefix: " default-pfx)))
    (superchat-learn pfx)))

(defun etaf-agent--effective-keys ()
  "Build root Host `:keys' table for `*ETAF Agent*'."
  (append etaf-agent-keys
          (list (list :close #'etaf-agent-close "Close monitor"))))

;;;###autoload
(defun etaf-agent-view ()
  "Return the mountable Read-Only Live UI View for `etaf-agent'."
  (etaf-view
   (etaf-agent-root-view :keys (etaf-agent--effective-keys))))

;;;###autoload
(defun etaf-agent-open ()
  "Open or select the `*ETAF Agent*' Read-Only Live UI monitor buffer."
  (interactive)
  (if-let* ((existing (etaf-app-buffer etaf-agent-buffer-name)))
      (progn
        (pop-to-buffer-same-window existing)
        existing)
    (etaf-app-open
     etaf-agent-buffer-name
     (etaf-agent-view)
     :app 'etaf-agent
     :state '(:kind monitor)
     :mode-line t
     :cursor nil
     :background (lambda () (etaf-agent-color :surface-0))
     :foreground (lambda () (etaf-agent-color :ink-1))
     :meta '(:app etaf-agent :kind monitor :title "ETAF Agent"))))

;;;###autoload
(defun etaf-agent-close ()
  "Close the `*ETAF Agent*' monitor buffer without stopping background tasks."
  (interactive)
  (if-let* ((buf (etaf-app-buffer etaf-agent-buffer-name)))
      (etaf-app-close buf)
    (user-error "ETAF Agent monitor is not open")))

(setq etaf-agent--open-monitor-fn #'etaf-agent-open)

;;;###autoload
(define-minor-mode etaf-agent-mode
  "Global minor mode presenting bottom-right agent cards and `mode-line' status."
  :global t
  :group 'etaf-agent
  (unless global-mode-string
    (setq global-mode-string '("")))
  (if etaf-agent-mode
      (progn
        (etaf-agent-register-superchat-pack)
        (add-hook 'etaf-notify-functions #'etaf-agent--on-notify)
        (unless (memq 'etaf-agent-mode-line-string global-mode-string)
          (setq global-mode-string
                (append global-mode-string '(etaf-agent-mode-line-string))))
        (etaf-agent--sync-mode-line))
    (remove-hook 'etaf-notify-functions #'etaf-agent--on-notify)
    (etaf-agent--toast-dismiss-all)
    (setq global-mode-string
          (delq 'etaf-agent-mode-line-string global-mode-string))
    (force-mode-line-update t)))

;;;###autoload
(defun etaf-agent-doctor ()
  "Return capability facts for `etaf-agent' matching `etaf-install-doctor'."
  (let ((curl-path (and (stringp etaf-agent-curl-program)
                        (executable-find etaf-agent-curl-program)))
        (has-key (not (null (or (functionp etaf-agent-backend-function)
                                (etaf-agent--resolve-api-key))))))
    (list :required
          (list (list "curl HTTP client"
                      curl-path
                      "Install curl and ensure `etaf-agent-curl-program' is on PATH"))
          :optional
          (list (list "Model API key"
                      has-key
                      "Set `DEEPSEEK_API_KEY' / `OPENAI_API_KEY' or `etaf-agent-api-key'"))
          :endpoint etaf-agent-endpoint
          :model etaf-agent-model
          :api-key-configured has-key)))

(provide 'etaf-agent-app)
;;; etaf-agent-app.el ends here
