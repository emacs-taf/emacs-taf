;;; etaf-text-metrics-watch.el --- Debounced display-change watcher -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Central registry that notifies subscribers (debounced per key) when
;; window geometry, text scale, active themes, or frame fonts change.
;; Automatically installs hooks on first subscriber and removes all
;; hooks, advices, and pending timers when the last subscriber leaves.

;;; Code:

(require 'cl-lib)

(defconst etaf-text-metrics--default-debounce 0.05
  "Default debounce delay in seconds for display-change watchers.")

(cl-defstruct (etaf-text-metrics--watcher
               (:constructor etaf-text-metrics--watcher-create))
  "One registered display-change watcher."
  callback debounce timer reasons)

(defvar etaf-text-metrics--watchers (make-hash-table :test 'equal)
  "Registry mapping KEY to `etaf-text-metrics--watcher'.")

(defvar etaf-text-metrics--hooks-installed nil
  "Non-nil while global display hooks are installed.")

(defvar etaf-text-metrics--theme-fallback-advices nil
  "List of theme functions carrying Emacs 29 fallback `:after' advice.")

(defun etaf-text-metrics--fire-watcher (key)
  "Invoke the registered watcher for KEY with accumulated reasons."
  (when-let* ((entry (gethash key etaf-text-metrics--watchers)))
    (let ((callback (etaf-text-metrics--watcher-callback entry))
          (reasons (nreverse (etaf-text-metrics--watcher-reasons entry))))
      (setf (etaf-text-metrics--watcher-timer entry) nil
            (etaf-text-metrics--watcher-reasons entry) nil)
      (when reasons
        (funcall callback reasons)))))

(defun etaf-text-metrics--schedule-reason (reason)
  "Record REASON on every active watcher and reschedule its debounce timer."
  (maphash
   (lambda (key entry)
     (unless (memq reason (etaf-text-metrics--watcher-reasons entry))
       (push reason (etaf-text-metrics--watcher-reasons entry)))
     (when-let* ((timer (etaf-text-metrics--watcher-timer entry)))
       (cancel-timer timer))
     (setf (etaf-text-metrics--watcher-timer entry)
           (run-at-time (etaf-text-metrics--watcher-debounce entry)
                        nil
                        #'etaf-text-metrics--fire-watcher
                        key)))
   etaf-text-metrics--watchers))

(defun etaf-text-metrics--on-window-size (&rest _args)
  "Notify watchers of a window size or configuration change."
  (etaf-text-metrics--schedule-reason 'window-size))

(defun etaf-text-metrics--on-text-scale (&rest _args)
  "Notify watchers of a buffer text-scale change."
  (etaf-text-metrics--schedule-reason 'text-scale))

(defun etaf-text-metrics--on-theme-change (&rest _args)
  "Notify watchers of a theme enable or disable change."
  (etaf-text-metrics--schedule-reason 'theme))

(defun etaf-text-metrics--on-font-change (&rest _args)
  "Notify watchers of a frame font change."
  (etaf-text-metrics--schedule-reason 'font))

(defun etaf-text-metrics--install-theme-hooks ()
  "Install theme hooks, using `:after' advice when hooks are absent."
  (if (boundp 'enable-theme-functions)
      (add-hook 'enable-theme-functions #'etaf-text-metrics--on-theme-change)
    (advice-add 'enable-theme :after #'etaf-text-metrics--on-theme-change)
    (cl-pushnew 'enable-theme etaf-text-metrics--theme-fallback-advices))
  (if (boundp 'disable-theme-functions)
      (add-hook 'disable-theme-functions #'etaf-text-metrics--on-theme-change)
    (advice-add 'disable-theme :after #'etaf-text-metrics--on-theme-change)
    (cl-pushnew 'disable-theme etaf-text-metrics--theme-fallback-advices)))

(defun etaf-text-metrics--uninstall-theme-hooks ()
  "Remove theme hooks and any Emacs 29 fallback advices."
  (when (boundp 'enable-theme-functions)
    (remove-hook 'enable-theme-functions #'etaf-text-metrics--on-theme-change))
  (when (boundp 'disable-theme-functions)
    (remove-hook 'disable-theme-functions #'etaf-text-metrics--on-theme-change))
  (dolist (fn etaf-text-metrics--theme-fallback-advices)
    (advice-remove fn #'etaf-text-metrics--on-theme-change))
  (setq etaf-text-metrics--theme-fallback-advices nil))

(defun etaf-text-metrics--install-hooks ()
  "Install global display-change hooks when not already installed."
  (unless etaf-text-metrics--hooks-installed
    (when (boundp 'window-size-change-functions)
      (add-hook 'window-size-change-functions
                #'etaf-text-metrics--on-window-size))
    (when (boundp 'window-configuration-change-hook)
      (add-hook 'window-configuration-change-hook
                #'etaf-text-metrics--on-window-size))
    (add-hook 'text-scale-mode-hook #'etaf-text-metrics--on-text-scale)
    (when (boundp 'after-setting-font-hook)
      (add-hook 'after-setting-font-hook #'etaf-text-metrics--on-font-change))
    (etaf-text-metrics--install-theme-hooks)
    (setq etaf-text-metrics--hooks-installed t)))

(defun etaf-text-metrics--uninstall-hooks ()
  "Remove all global display-change hooks and fallback advices."
  (when etaf-text-metrics--hooks-installed
    (when (boundp 'window-size-change-functions)
      (remove-hook 'window-size-change-functions
                   #'etaf-text-metrics--on-window-size))
    (when (boundp 'window-configuration-change-hook)
      (remove-hook 'window-configuration-change-hook
                   #'etaf-text-metrics--on-window-size))
    (remove-hook 'text-scale-mode-hook #'etaf-text-metrics--on-text-scale)
    (when (boundp 'after-setting-font-hook)
      (remove-hook 'after-setting-font-hook #'etaf-text-metrics--on-font-change))
    (etaf-text-metrics--uninstall-theme-hooks)
    (setq etaf-text-metrics--hooks-installed nil)))

(defun etaf-text-metrics-watch-display (key callback &optional debounce)
  "Register KEY to invoke CALLBACK after display-change events settle.
CALLBACK is called as (CALLBACK REASONS), where REASONS is a non-empty
list of trigger symbols from `(window-size text-scale theme font)'.
DEBOUNCE is the trailing delay in seconds (default 0.05).  Re-registering
an existing KEY cancels its pending timer and replaces its settings."
  (unless (functionp callback)
    (signal 'wrong-type-argument (list 'functionp callback)))
  (let ((delay (if (null debounce)
                   etaf-text-metrics--default-debounce
                 debounce)))
    (unless (and (numberp delay) (>= delay 0))
      (signal 'wrong-type-argument (list 'natnump delay)))
    (when-let* ((existing (gethash key etaf-text-metrics--watchers))
                (timer (etaf-text-metrics--watcher-timer existing)))
      (cancel-timer timer))
    (puthash key
             (etaf-text-metrics--watcher-create
              :callback callback
              :debounce delay
              :timer nil
              :reasons nil)
             etaf-text-metrics--watchers)
    (etaf-text-metrics--install-hooks)
    key))

(defun etaf-text-metrics-unwatch-display (key)
  "Unregister display watcher KEY, cancelling any pending timer.
Removes all global hooks and fallback advices when no watchers remain.
Returns non-nil if KEY was registered, nil otherwise."
  (when-let* ((entry (gethash key etaf-text-metrics--watchers)))
    (when-let* ((timer (etaf-text-metrics--watcher-timer entry)))
      (cancel-timer timer)
      (setf (etaf-text-metrics--watcher-timer entry) nil))
    (remhash key etaf-text-metrics--watchers)
    (when (zerop (hash-table-count etaf-text-metrics--watchers))
      (etaf-text-metrics--uninstall-hooks))
    t))

(provide 'etaf-text-metrics-watch)
;;; etaf-text-metrics-watch.el ends here
