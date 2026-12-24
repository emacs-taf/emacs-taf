;;; etaf-term-bridge.el --- Ecosystem bridge: etaf-island, OSC 51 and Emacs links -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects live terminal events (OSC 9;4 progress, OSC 7501 program status,
;; OSC 9/777 notifications, long command completion, OSC 51 Emacs commands) to
;; ETAF's `etaf-activity' / `etaf-notify' protocol (consumed by `etaf-island'),
;; `etaf-term-store', and safe Emacs buffer navigation.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-term-backend)
(require 'etaf-term-store)

(defcustom etaf-term-eval-cmds
  '(("find-file" . find-file)
    ("find-file-other-window" . find-file-other-window)
    ("dired" . dired)
    ("magit-status" . magit-status)
    ("message" . message))
  "Whitelist alist of (NAME . FUNCTION) commands allowed from OSC 51;E sequences."
  :type '(alist :key-type string :value-type function)
  :group 'etaf-term)

(defcustom etaf-term-activity-min-duration-ms 3000
  "Minimum command duration in ms before completion publishes a notification."
  :type 'integer
  :group 'etaf-term)

(defun etaf-term--activity-id (pane)
  "Return canonical `etaf-activity' identifier for PANE."
  (list 'etaf-term (etaf-term--pane-id pane)))

(defun etaf-term--bridge-title (title fallback)
  "Return non-empty string TITLE, or FALLBACK when TITLE is blank."
  (let ((s (and (stringp title) (string-trim title))))
    (if (and s (not (string-empty-p s))) s fallback)))

(defun etaf-term--bridge-clear-activity (pane)
  "Remove any live `etaf-activity' published for PANE."
  (when pane
    (etaf-activity-remove (etaf-term--activity-id pane))))

(cl-defun etaf-term--bridge-publish-activity
    (pane &key title subtitle state progress tone runtime on-focus)
  "Publish or update PANE's live activity for `etaf-island' and shells."
  (when pane
    (let* ((aid (etaf-term--activity-id pane))
           (actions
            (delq nil
                  (list
                   (when on-focus
                     (list :id 'open :label "查看" :fn on-focus))
                   (list :id 'interrupt :label "中断"
                         :fn (lambda () (etaf-term--pane-signal pane 2)))))))
      (etaf-activity-publish
       aid
       (append
        (list :app 'etaf-term
              :kind 'task
              :state (if (memq state '(active paused waiting done error))
                         state
                       'active)
              :title (etaf-term--bridge-title
                      title (or (etaf-term--pane-name pane) "etaf-term"))
              :subtitle (or subtitle (etaf-term--pane-host-label pane))
              :icon ">_"
              :tone (if (memq tone '(info success warning danger neutral))
                        tone
                      'info)
              :actions actions)
        (when (and progress (listp progress)) (list :progress progress))
        (when (functionp on-focus) (list :open on-focus))
        (when runtime (list :owner-runtime runtime)))))))

(defun etaf-term--bridge-handle-osc51 (content)
  "Safely dispatch whitelisted OSC 51;E command from CONTENT."
  (when (and (stringp content) (string-prefix-p "51;E" content))
    (let* ((body (string-trim (substring content 4)))
           (parts (split-string body "[ \t]+" t))
           (cmd-name (car parts))
           (args (cdr parts))
           (entry (and cmd-name (assoc cmd-name etaf-term-eval-cmds))))
      (when (and entry (functionp (cdr entry)))
        (condition-case err
            (apply (cdr entry) args)
          (error (message "etaf-term OSC 51 `%s' failed: %s"
                          cmd-name (error-message-string err))))))))

(defun etaf-term--bridge-open-link (target &optional base-dir)
  "Open URL or local FILE[:LINE[:COL]] TARGET cleanly in Emacs or browser."
  (when (and (stringp target) (not (string-empty-p target)))
    (cond
     ((string-match-p "\\`https?://" target)
      (browse-url target))
     ((string-match "\\`\\(.+?\\):\\([0-9]+\\)\\(?::\\([0-9]+\\)\\)?\\'" target)
      (let* ((raw (match-string 1 target))
             (line (string-to-number (match-string 2 target)))
             (col (and (match-string 3 target) (string-to-number (match-string 3 target))))
             (path (expand-file-name raw (or base-dir default-directory))))
        (when (file-exists-p path)
          (find-file-other-window path)
          (goto-char (point-min))
          (forward-line (max 0 (1- line)))
          (when (and col (> col 0)) (move-to-column (1- col))))))
     (t
      (let ((path (expand-file-name target (or base-dir default-directory))))
        (when (file-exists-p path)
          (find-file-other-window path)))))))

(cl-defun etaf-term--bridge-on-pane-event (pane event payload &key runtime on-focus)
  "Bridge native terminal EVENT with PAYLOAD into `etaf-island' and `etaf-db'."
  (pcase event
    ('command-finished
     (etaf-term--bridge-clear-activity pane)
     (when (etaf-term--block-p payload)
       (let* ((cmd (etaf-term--block-command payload))
              (rc (or (etaf-term--block-exit-code payload) 0))
              (dur (or (etaf-term--block-duration-ms payload) 0))
              (cwd (etaf-term--block-cwd payload))
              (out (etaf-term--block-output payload)))
         (etaf-term--store-record-command
          (etaf-term--pane-id pane)
          (etaf-term--pane-project-dir pane)
          cwd (etaf-term--pane-host-label pane)
          cmd rc dur out)
         (when (or (/= rc 0) (>= dur etaf-term-activity-min-duration-ms))
           (etaf-notify
            (format "%s：%s"
                    (etaf-term--bridge-title (etaf-term--pane-name pane) "终端")
                    (if (= rc 0) "命令完成" (format "命令失败 (退出 %d)" rc)))
            :app 'etaf-term
            :detail (truncate-string-to-width cmd 60 nil nil "…")
            :variant (if (= rc 0) 'success 'danger))))))
    ('progress
     (let ((st (plist-get payload :state))
           (val (plist-get payload :value)))
       (if (eq st 'remove)
           (etaf-term--bridge-clear-activity pane)
         (etaf-term--bridge-publish-activity
          pane
          :title (format "%s · 任务进度" (etaf-term--pane-name pane))
          :subtitle (if (and (integerp val) (>= val 0))
                        (format "%d%%" val)
                      "运行中")
          :state (if (eq st 'pause) 'paused 'active)
          :progress (list :value (max 0 (or val 0)) :max 100
                          :indeterminate (eq st 'indeterminate))
          :tone (pcase st ('error 'danger) ('pause 'warning) (_ 'info))
          :runtime runtime :on-focus on-focus))))
    ('status
     (let ((st (plist-get payload :state))
           (kind (plist-get payload :kind))
           (prog (plist-get payload :progress))
           (app (or (plist-get payload :app) (etaf-term--pane-name pane)))
           (msg (or (plist-get payload :message) (plist-get payload :title) "")))
       (pcase st
         ('clear (etaf-term--bridge-clear-activity pane))
         ('working
          (etaf-term--bridge-publish-activity
           pane :title app :subtitle (if (string-empty-p msg) "运行中" msg)
           :state 'active
           :progress (when (and (integerp prog) (>= prog 0))
                       (list :value prog :max 100))
           :tone 'info :runtime runtime :on-focus on-focus))
         ('blocked
          (etaf-term--bridge-publish-activity
           pane :title (format "%s 等待处理" app)
           :subtitle (if (string-empty-p msg) (format "需要 %s" kind) msg)
           :state 'active :tone 'warning
           :runtime runtime :on-focus on-focus)
          (etaf-notify
           (format "%s 需要处理 (%s)"
                   (etaf-term--bridge-title app "终端") kind)
           :app 'etaf-term :detail msg :variant 'warning))
         ((or 'done 'error)
          (etaf-term--bridge-clear-activity pane)
          (etaf-notify
           (format "%s %s"
                   (etaf-term--bridge-title app "终端")
                   (if (eq st 'done) "已完成" "出错"))
           :app 'etaf-term :detail msg
           :variant (if (eq st 'done) 'success 'danger))))))
    ('notify
     (etaf-notify
      (etaf-term--bridge-title
       (plist-get payload :title)
       (or (etaf-term--pane-name pane) "终端"))
      :app 'etaf-term
      :detail (or (plist-get payload :body) "")
      :variant 'info))
    ('osc
     (etaf-term--bridge-handle-osc51 (plist-get payload :content)))
    ('exited
     (etaf-term--bridge-clear-activity pane))))

(provide 'etaf-term-bridge)
;;; etaf-term-bridge.el ends here
