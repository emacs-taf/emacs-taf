;;; etaf-agent-bridge.el --- Declarative ETAF Framework Pack for Superchat -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers `'etaf' as a declarative Framework Pack on `Superchat' when
;; `superchat-dispatch' is available on `load-path', delegating task execution,
;; `waiting' approval, atomic `undo', `/learn` distillation, and `superchat-chat'
;; follow-up to the universal kernel while projecting live task telemetry into
;; `etaf-agent--tasks-ref', `etaf-activity-*' (`etaf-island'), `mode-line', and
;; `etaf-notify'.  Uses `declare-function' so `etaf-agent' compiles and passes
;; standalone CI tests cleanly when `Superchat' is absent.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agent-theme)
(require 'etaf-agent-context)
(require 'etaf-agent-scheduler)

(declare-function superchat-framework-define "superchat-plugin" (name &rest args))
(declare-function superchat-capture-origin "superchat-dispatch" (&optional window))
(declare-function superchat-dispatch "superchat-dispatch" (prompt &optional origin))
(declare-function superchat-dispatch-tasks "superchat-dispatch" (&optional status))
(declare-function superchat-dispatch-cancel "superchat-dispatch" (id-or-tape))
(declare-function superchat-dispatch-cancel-all "superchat-dispatch" ())
(declare-function superchat-dispatch-clear "superchat-dispatch" (&optional include-all))
(declare-function superchat-dispatch-approve "superchat-dispatch" (id-or-tape decision))
(declare-function superchat-dispatch-undo "superchat-dispatch" (id-or-tape))
(declare-function superchat-dispatch-followup "superchat-dispatch" (id-or-tape &optional prompt))
(declare-function superchat-learn "superchat-learn" (prefix))

(defvar etaf-agent--pack-registered nil
  "Non-nil once the `'etaf' Framework Pack is registered with Superchat.")

(defconst etaf-agent--framework-rules
  "ETAF Framework Protocol:
- Registered ETAF applications are listed by `(etaf-app-list)`. Every ETAF package declares its complete supported public API in its root `<pkg>.el` Commentary (`describe` with `symbol` returns it directly in < 20 ms; never call internal `--` functions).
- ETAF packages follow two public API contracts (check `describe` first):
  1. Buffer-scoped apps (such as `etaf-agenda`, `etaf-translate`): public functions take no session argument and operate directly inside `(with-current-buffer BUFFER ...)` (e.g. `(with-current-buffer (or (get-buffer \"*Agenda*\") (etaf-agenda-open)) ...)`). NEVER poke inside `(etaf-app-state BUFFER)` private `:store`/`:model` slots.
  2. Session-handle apps (such as `zettel`, `tabella`, `etaf-ncm`, `etaf-reader`, `etaf-pomodoro`, `etaf-md`): `(PKG-create ...)` returns an opaque session handle (never pass it to `plist-get` or `etaf-value`), and `(PKG-state session)` returns a plain PLIST `(:k1 v1 :k2 v2 ...)` — read fields with `plist-get` (never `(mapcar #'car plist)`!).
- Floating panels (`etaf-posframe-show`) and notifications (`etaf-notify`) belong to core package `etaf`; vector PDF/SVG export (`etaf-ext-export-pdf`, `etaf-ext-export-svg`) belongs to package `etaf-ext` (do NOT require obsolete `etaf-posframe` or `etaf-export`)."
  "Declarative rules injected by Superchat only when a task involves ETAF.")

(defun etaf-agent--mounted-etaf-apps ()
  "Collect concise facts on currently mounted ETAF application buffers."
  (let (acc)
    (dolist (b (buffer-list) (nreverse acc))
      (when (and (< (length acc) 16)
                 (buffer-live-p b)
                 (not (minibufferp b))
                 (not (string-prefix-p " " (buffer-name b))))
        (let ((aid (etaf-app-id b))
              (st (etaf-app-state b)))
          (when (or aid st)
            (push (list :app (and aid (symbol-name aid))
                        :buffer (buffer-name b)
                        :has-live-state (not (null st))
                        :visible (not (null (get-buffer-window b t))))
                  acc)))))))

(defun etaf-agent--framework-detect (buffer)
  "Non-nil when live BUFFER is an ETAF application or reactive surface."
  (and (buffer-live-p buffer)
       (or (not (null (etaf-app-id buffer)))
           (not (null (etaf-app-state buffer))))))

(defun etaf-agent--framework-origin (buffer window)
  "Build T=0 ETAF origin facts plist for BUFFER and WINDOW."
  (let* ((aid (etaf-app-id buffer))
         (rt (etaf-runtime-for-buffer buffer))
         (mounted (and rt (etaf-runtime-mounted-p rt)))
         (fref (when mounted (etaf-focused-host-ref rt))))
    (list :framework "etaf"
          :app (and aid (symbol-name aid))
          :has-live-state (not (null (etaf-app-state buffer)))
          :focused-ref (and fref (format "%s" fref))
          :visible-excerpt (etaf-agent--visible-excerpt buffer window)
          :mounted-apps (etaf-agent--mounted-etaf-apps))))

(defun etaf-agent--etaf-package-p (name)
  "Non-nil when string NAME identifies `etaf' or an ETAF monorepo package."
  (let* ((clean (string-remove-suffix "-" name))
         (valid (string-match-p "\\`[a-zA-Z0-9._+-]+\\'" clean))
         (sym (and valid (intern clean)))
         (lib (and valid (locate-library clean))))
    (and valid
         (or (equal clean "etaf")
             (member clean '("ebox" "ecss" "ekp"))
             (string-prefix-p "etaf-" clean)
             (and lib (or (string-search "/etaf-mono/" lib)
                          (string-search "/emacs-taf/" lib)))
             (not (null (etaf-app-get sym)))
             (cl-some (lambda (m) (eq (plist-get m :feature) sym)) (etaf-app-list))))))

(defun etaf-agent--framework-describe (target &optional _kind)
  "Return authoritative ETAF package Commentary or app catalog for TARGET."
  (when (stringp target)
    (let ((clean (string-remove-suffix "-" target)))
      (cond
       ((equal clean "etaf-posframe")
        (concat "NOTE: `etaf-posframe' was merged into core package `etaf' — `(require 'etaf)` (do NOT require `etaf-posframe`) and call `etaf-posframe-show' / `etaf-posframe-hide'.\n\n"
                (or (etaf-agent-package-api "etaf") "")))
       ((equal clean "etaf-export")
        (concat "NOTE: `etaf-export' was merged into package `etaf-ext' — `(require 'etaf-ext)` (do NOT require `etaf-export`) and call `etaf-ext-export-svg' / `etaf-ext-export-pdf'.\n\n"
                (or (etaf-agent-package-api "etaf-ext") "")))
       ((equal clean "etaf")
        (let ((apps (mapconcat
                     (lambda (m)
                       (format "- %s (%s): %s"
                               (plist-get m :id)
                               (or (plist-get m :feature) (plist-get m :id))
                               (or (plist-get m :description) (plist-get m :title) "")))
                     (etaf-app-list) "\n")))
          (concat "Registered ETAF Applications:\n" apps "\n\n"
                  (or (etaf-agent-package-api "etaf") ""))))
       ((etaf-agent--etaf-package-p clean)
        (etaf-agent-package-api clean))))))

(defun etaf-agent--normalize-sc-task (tk)
  "Normalize a `superchat-dispatch' task plist TK for `etaf-agent' views."
  (let ((copy (copy-sequence tk)))
    (setq copy (plist-put copy :backend 'superchat))
    (setq copy (plist-put copy :origin-app (plist-get tk :origin-package)))
    copy))

(defun etaf-agent--on-superchat-event (event task)
  "Project Superchat dispatch lifecycle EVENT and TASK into ETAF shell."
  (when (fboundp 'superchat-dispatch-tasks)
    (let ((norm (mapcar #'etaf-agent--normalize-sc-task (superchat-dispatch-tasks))))
      (etaf-agent--merge-superchat-tasks norm)))
  (if (null task)
      (when (functionp etaf-agent--toast-task-fn)
        (funcall etaf-agent--toast-task-fn event nil))
    (let* ((nt (etaf-agent--normalize-sc-task task))
           (id (plist-get nt :id))
           (ans (plist-get nt :answer))
           (sum (plist-get nt :summary)))
      (etaf-agent--publish-activity nt)
      (etaf-agent--sync-mode-line)
      (when (functionp etaf-agent--toast-task-fn)
        (funcall etaf-agent--toast-task-fn event nt))
      (pcase event
        ('waiting
         (let ((tool (or (plist-get (plist-get nt :question) :tool) "high-risk")))
           (etaf-notify (format "⏸ #%d 待批准高危操作 (%s)" id tool)
                        :id (cons 'etaf-agent-wait id)
                        :app 'etaf-agent
                        :detail (or (plist-get (plist-get nt :question) :summary)
                                    (plist-get nt :prompt))
                        :variant 'warning
                        :ttl (max 10.0 etaf-agent-notify-ttl))))
        ('done
         (let ((has-ans (and (stringp ans) (not (string-empty-p ans)))))
           (etaf-notify (format "✓ #%d %s" id (or sum "任务已完成"))
                        :id (cons 'etaf-agent-done id)
                        :app 'etaf-agent
                        :detail (or (and has-ans ans) (plist-get nt :prompt))
                        :variant 'success
                        :ttl (if has-ans (max 12.0 etaf-agent-notify-ttl)
                               etaf-agent-notify-ttl))))
        ('error
         (etaf-notify (format "✕ #%d 任务失败：%s" id (or (plist-get nt :error) "未知错误"))
                      :id (cons 'etaf-agent-err id)
                      :app 'etaf-agent
                      :detail (plist-get nt :prompt)
                      :variant 'danger
                      :ttl (max 6.0 etaf-agent-notify-ttl)))))))

(defun etaf-agent-register-superchat-pack ()
  "Register the `'etaf' declarative Framework Pack when Superchat is loaded."
  (when (and (not etaf-agent--pack-registered)
             (require 'superchat-plugin nil t)
             (fboundp 'superchat-framework-define))
    (setq etaf-agent--pack-registered t)
    (superchat-framework-define
     'etaf
     :doc "ETAF reactive text application framework"
     :detect-fn #'etaf-agent--framework-detect
     :origin-fn #'etaf-agent--framework-origin
     :describe-fn #'etaf-agent--framework-describe
     :rules etaf-agent--framework-rules
     :observer-fn #'etaf-agent--on-superchat-event)))

(defun etaf-agent--use-superchat-p ()
  "Non-nil when `etaf-agent' should delegate to the universal Superchat kernel."
  (and (null etaf-agent-backend-function)
       (require 'superchat-dispatch nil t)
       (fboundp 'superchat-dispatch)
       (progn (etaf-agent-register-superchat-pack) t)))

(defun etaf-agent--superchat-submit (prompt context)
  "Submit PROMPT with optional CONTEXT to `superchat-dispatch' when active."
  (when (etaf-agent--use-superchat-p)
    (let* ((sc-orig (if (plist-get context :captured-at)
                        (if (plist-get context :origin)
                            (superchat-capture-origin)
                          context)
                      (superchat-capture-origin)))
           (id (superchat-dispatch prompt sc-orig)))
      (etaf-set-value etaf-agent--selected-ref id)
      id)))

(setq etaf-agent--dispatch-delegate #'etaf-agent--superchat-submit
      etaf-agent--cancel-delegate (lambda (id)
                                    (and (fboundp 'superchat-dispatch-cancel)
                                         (superchat-dispatch-cancel id)))
      etaf-agent--clear-delegate (lambda (all)
                                   (when (fboundp 'superchat-dispatch-clear)
                                     (superchat-dispatch-clear all))))

(with-eval-after-load 'superchat-plugin
  (etaf-agent-register-superchat-pack))

(provide 'etaf-agent-bridge)
;;; etaf-agent-bridge.el ends here
