;;; etaf-doc-live.el --- Shared file watching, frame scheduler, scroll & split sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared live-preview infrastructure for ETAF document applications (`etaf-md',
;; `etaf-org'):
;; - `filenotify' change watching with unique FD-reuse identity tokens and
;;   atomic-save retry re-arming, plus `after-save-hook' and `find-file-hook'.
;; - Frame-coalesced 16 ms / 60 ms `input-pending-p' yield scheduler.
;; - O(1) marker-based follow-scroll line check and 0s cross-window scroll timer.
;; - Non-destructive side-by-side split open, close and toggle controllers.

;;; Code:

(require 'cl-lib)
(require 'filenotify)

(cl-defstruct (etaf-doc-live-hub (:constructor etaf-doc-live--make-hub)
                                 (:copier nil))
  "Shared registry managing file watches and coalesced repaints for one app."
  sessions
  watches
  timers
  deadlines
  aliases
  retry-timers
  (frame-delay 0.016)
  (max-wait 0.060)
  (retry-delay 0.20)
  (max-attempts 3)
  on-repaint
  on-save
  on-visit
  on-event
  save-hook-fn
  visit-hook-fn)

;;; ---------------------------------------------------------------------------
;;; Canonical paths & hub lifecycle
;;; ---------------------------------------------------------------------------

(defun etaf-doc-live-canonical-file (file)
  "Return canonical truename of FILE for watch-table keys, or nil."
  (when (and (stringp file) (not (string-empty-p file)))
    (let ((expanded (expand-file-name file)))
      (if (file-exists-p expanded)
          (condition-case err
              (file-truename expanded)
            (file-error (ignore err) expanded))
        expanded))))

(defun etaf-doc-live-create-hub (&rest opts)
  "Create a live-preview file-watching hub configured by plist OPTS.
OPTS accepts `:frame-delay', `:max-wait', `:retry-delay', `:max-attempts',
`:on-repaint' (fn FILE SESSION), `:on-save' (fn FILE SESSION),
`:on-visit' (fn FILE SESSION BUFFER), and `:on-event' (fn FILE SESSION ACTION)."
  (let ((hub (etaf-doc-live--make-hub
              :sessions (make-hash-table :test #'equal)
              :watches (make-hash-table :test #'equal)
              :timers (make-hash-table :test #'equal)
              :deadlines (make-hash-table :test #'equal)
              :aliases (make-hash-table :test #'equal)
              :retry-timers (make-hash-table :test #'equal)
              :frame-delay (or (plist-get opts :frame-delay) 0.016)
              :max-wait (or (plist-get opts :max-wait) 0.060)
              :retry-delay (or (plist-get opts :retry-delay) 0.20)
              :max-attempts (or (plist-get opts :max-attempts) 3)
              :on-repaint (plist-get opts :on-repaint)
              :on-save (plist-get opts :on-save)
              :on-visit (plist-get opts :on-visit)
              :on-event (plist-get opts :on-event))))
    (setf (etaf-doc-live-hub-save-hook-fn hub)
          (lambda () (etaf-doc-live--on-saved hub)))
    (setf (etaf-doc-live-hub-visit-hook-fn hub)
          (lambda () (etaf-doc-live--on-visit hub)))
    hub))

(defun etaf-doc-live--resolve-key (hub file &optional session)
  "Resolve FILE (or SESSION owner) to its registered canonical key in HUB."
  (let* ((sessions (etaf-doc-live-hub-sessions hub))
         (aliases (etaf-doc-live-hub-aliases hub))
         (exp (and (stringp file) (not (string-empty-p file))
                   (expand-file-name file)))
         (canon (etaf-doc-live-canonical-file file)))
    (or (and canon (gethash canon sessions) canon)
        (and exp
             (let ((mapped (gethash exp aliases)))
               (and mapped (gethash mapped sessions) mapped)))
        (and canon
             (let ((mapped (gethash canon aliases)))
               (and mapped (gethash mapped sessions) mapped)))
        (when session
          (let ((found nil))
            (maphash (lambda (k v)
                       (when (and (null found) (eq v session))
                         (setq found k)))
                     sessions)
            found))
        canon)))

(defun etaf-doc-live-lookup (hub file)
  "Return the registered session in HUB for FILE, or nil."
  (when-let* ((key (etaf-doc-live--resolve-key hub file)))
    (gethash key (etaf-doc-live-hub-sessions hub))))

(defun etaf-doc-live-hub-tables (hub)
  "Return plist of HUB's internal watch/session/timer hash tables."
  (list :sessions (etaf-doc-live-hub-sessions hub)
        :watches (etaf-doc-live-hub-watches hub)
        :timers (etaf-doc-live-hub-timers hub)
        :deadlines (etaf-doc-live-hub-deadlines hub)))

(defun etaf-doc-live-dispatch-event (hub file token event)
  "Dispatch a `filenotify' EVENT for canonical FILE in HUB guarded by TOKEN."
  (etaf-doc-live--handle-event hub file token event))

(defun etaf-doc-live--rm-watch (watch)
  "Safely remove `filenotify' descriptor WATCH when still valid."
  (when (and watch (or (not (fboundp 'file-notify-valid-p))
                       (file-notify-valid-p watch)))
    (condition-case err
        (file-notify-rm-watch watch)
      (file-error (ignore err) nil))))

(defun etaf-doc-live--handle-event (hub file token event)
  "Handle `filenotify' EVENT for FILE in HUB guarded by unique TOKEN.
Ignores stale events from removed watches even when OS reuses the descriptor."
  (let ((entry (gethash file (etaf-doc-live-hub-watches hub))))
    (when (and entry
               (eq token (cdr entry))
               (equal (car event) (car entry)))
      (let ((action (nth 1 event))
            (session (gethash file (etaf-doc-live-hub-sessions hub))))
        (when (memq action '(changed created renamed))
          (when-let* ((on-ev (etaf-doc-live-hub-on-event hub)))
            (when session (funcall on-ev file session action)))
          (etaf-doc-live-schedule hub file))
        (when (memq action '(stopped deleted))
          (etaf-doc-live--rearm hub file (etaf-doc-live-hub-max-attempts hub)))))))

(defun etaf-doc-live--rearm (hub file attempts)
  "Re-arm watch on FILE in HUB, retrying ATTEMPTS times while missing."
  (remhash file (etaf-doc-live-hub-retry-timers hub))
  (when (gethash file (etaf-doc-live-hub-sessions hub))
    (unless (etaf-doc-live-watch-file hub file)
      (when (> attempts 0)
        (puthash file
                 (run-with-timer (etaf-doc-live-hub-retry-delay hub) nil
                                 #'etaf-doc-live--rearm hub file (1- attempts))
                 (etaf-doc-live-hub-retry-timers hub))))))

(defun etaf-doc-live-watch-file (hub file)
  "Arm or re-arm FILE's `filenotify' watch in HUB with a unique identity token.
Return the watch descriptor, or nil when FILE cannot currently be watched."
  (let* ((key (etaf-doc-live-canonical-file file))
         (watches (etaf-doc-live-hub-watches hub)))
    (when key
      (when-let* ((old (gethash key watches)))
        (remhash key watches)
        (etaf-doc-live--rm-watch (car old)))
      (let* ((token (make-symbol "etaf-doc-live-watch"))
             (watch (when (file-exists-p key)
                      (condition-case err
                          (file-notify-add-watch
                           key '(change)
                           (lambda (event)
                             (etaf-doc-live--handle-event hub key token event)))
                        (file-error (ignore err) nil)))))
        (when watch
          (puthash key (cons watch token) watches)
          watch)))))

(defun etaf-doc-live--on-saved (hub)
  "Handle `after-save-hook' for buffers tracked in HUB."
  (when buffer-file-name
    (let* ((key (etaf-doc-live-canonical-file buffer-file-name))
           (session (and key (gethash key (etaf-doc-live-hub-sessions hub)))))
      (when session
        (if-let* ((on-save (etaf-doc-live-hub-on-save hub)))
            (funcall on-save key session)
          (etaf-doc-live-schedule hub key t))))))

(defun etaf-doc-live--on-visit (hub)
  "Handle `find-file-hook' for buffers tracked in HUB."
  (when buffer-file-name
    (let* ((key (etaf-doc-live-canonical-file buffer-file-name))
           (session (and key (gethash key (etaf-doc-live-hub-sessions hub)))))
      (when (and session (functionp (etaf-doc-live-hub-on-visit hub)))
        (funcall (etaf-doc-live-hub-on-visit hub) key session (current-buffer))))))

(defun etaf-doc-live-register-file (hub file session)
  "Register SESSION for canonical FILE in HUB, arming file watch and hooks."
  (when-let* ((key (etaf-doc-live-canonical-file file)))
    (let ((aliases (etaf-doc-live-hub-aliases hub))
          (exp (expand-file-name file)))
      (puthash key session (etaf-doc-live-hub-sessions hub))
      (puthash exp key aliases)
      (puthash key key aliases))
    (etaf-doc-live-watch-file hub key)
    (add-hook 'after-save-hook (etaf-doc-live-hub-save-hook-fn hub) t)
    (add-hook 'find-file-hook (etaf-doc-live-hub-visit-hook-fn hub))
    key))

(defun etaf-doc-live-unregister-file (hub file &optional session)
  "Stop watching FILE in HUB; when SESSION is given, only if still owner."
  (when-let* ((key (etaf-doc-live--resolve-key hub file session)))
    (let ((sessions (etaf-doc-live-hub-sessions hub))
          (aliases (etaf-doc-live-hub-aliases hub))
          (retry-timers (etaf-doc-live-hub-retry-timers hub)))
      (when (or (null session) (eq (gethash key sessions) session))
        (let ((entry (gethash key (etaf-doc-live-hub-watches hub))))
          (remhash key (etaf-doc-live-hub-watches hub))
          (when-let* ((timer (gethash key (etaf-doc-live-hub-timers hub))))
            (cancel-timer timer)
            (remhash key (etaf-doc-live-hub-timers hub)))
          (when-let* ((rtimer (gethash key retry-timers)))
            (cancel-timer rtimer)
            (remhash key retry-timers))
          (remhash key (etaf-doc-live-hub-deadlines hub))
          (remhash key sessions)
          (let ((dead-aliases nil))
            (maphash (lambda (alias target)
                       (when (equal target key)
                         (push alias dead-aliases)))
                     aliases)
            (dolist (alias dead-aliases)
              (remhash alias aliases)))
          (when (zerop (hash-table-count sessions))
            (remove-hook 'after-save-hook (etaf-doc-live-hub-save-hook-fn hub))
            (remove-hook 'find-file-hook (etaf-doc-live-hub-visit-hook-fn hub)))
          (when entry
            (etaf-doc-live--rm-watch (car entry))))))))

;;; ---------------------------------------------------------------------------
;;; Coalesced 16 ms / 60 ms input-pending-p frame scheduler
;;; ---------------------------------------------------------------------------

(defun etaf-doc-live--tick (hub key)
  "Timer tick for KEY in HUB: yield while `input-pending-p' up to deadline."
  (remhash key (etaf-doc-live-hub-timers hub))
  (let ((deadline (or (gethash key (etaf-doc-live-hub-deadlines hub)) 0)))
    (if (and (not noninteractive)
             (input-pending-p)
             (< (float-time) deadline))
        (puthash key
                 (run-with-timer (etaf-doc-live-hub-frame-delay hub) nil
                                 #'etaf-doc-live--tick hub key)
                 (etaf-doc-live-hub-timers hub))
      (remhash key (etaf-doc-live-hub-deadlines hub))
      (when-let* ((session (gethash key (etaf-doc-live-hub-sessions hub)))
                  (on-repaint (etaf-doc-live-hub-on-repaint hub)))
        (funcall on-repaint key session)))))

(defun etaf-doc-live-schedule (hub file &optional immediate delay)
  "Schedule coalesced repaint for FILE in HUB.
When IMMEDIATE is non-nil, clears the defer deadline.  DELAY overrides the
hub's `:frame-delay'."
  (when-let* ((key (etaf-doc-live--resolve-key hub file)))
    (when (gethash key (etaf-doc-live-hub-sessions hub))
      (when immediate
        (puthash key 0 (etaf-doc-live-hub-deadlines hub)))
      (let ((timers (etaf-doc-live-hub-timers hub))
            (deadlines (etaf-doc-live-hub-deadlines hub)))
        (when (and delay (gethash key timers))
          (cancel-timer (gethash key timers))
          (remhash key timers))
        (unless (gethash key timers)
          (unless (gethash key deadlines)
            (puthash key (+ (float-time) (etaf-doc-live-hub-max-wait hub))
                     deadlines))
          (puthash key
                   (run-with-timer (or delay (etaf-doc-live-hub-frame-delay hub))
                                   nil #'etaf-doc-live--tick hub key)
                   timers))))))

;;; ---------------------------------------------------------------------------
;;; Follow-scroll helpers (O(1) marker check + 0s cross-window coalesce)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-live-same-line-p (buffer marker pos)
  "Return non-nil when MARKER and POS sit on the same line of BUFFER in O(1)."
  (and (markerp marker)
       (eq (marker-buffer marker) buffer)
       (let ((mpos (marker-position marker)))
         (and (integerp mpos)
              (or (= mpos pos)
                  (with-current-buffer buffer
                    (= (save-excursion (goto-char mpos) (line-beginning-position))
                       (save-excursion (goto-char pos) (line-beginning-position)))))))))

(defun etaf-doc-live-schedule-scroll (session timer-key pending-key sync-fn
                                              &optional win new-start)
  "Coalesce cross-window follow-scroll onto a 0s timer stored on SESSION.
TIMER-KEY and PENDING-KEY are plist keys on SESSION; SYNC-FN is called with
`(WIN NEW-START)' when the timer fires."
  (plist-put session pending-key (cons win new-start))
  (unless (timerp (plist-get session timer-key))
    (plist-put
     session timer-key
     (run-with-timer
      0 nil
      (lambda ()
        (plist-put session timer-key nil)
        (when-let* ((pending (plist-get session pending-key)))
          (plist-put session pending-key nil)
          (funcall sync-fn (car pending) (cdr pending))))))))

(defun etaf-doc-live-cancel-scroll (session timer-key pending-key &optional marker-key)
  "Cancel pending follow-scroll timer and optional marker on SESSION."
  (when-let* ((tm (plist-get session timer-key)))
    (when (timerp tm) (cancel-timer tm))
    (plist-put session timer-key nil))
  (plist-put session pending-key nil)
  (when marker-key
    (when-let* ((m (plist-get session marker-key)))
      (when (markerp m) (set-marker m nil))
      (plist-put session marker-key nil))))

;;; ---------------------------------------------------------------------------
;;; Non-destructive side-by-side split-window controllers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-live-close-window (window preview-param source-param
                                          source-win origin-buf)
  "Cleanly remove split WINDOW or restore ORIGIN-BUF without touching other panes."
  (let ((split-p (and (window-live-p window)
                      (window-parameter window preview-param)))
        (source-split-p (and (window-live-p source-win)
                             (window-parameter source-win source-param))))
    (cond
     ((and (or split-p source-split-p)
           (window-live-p window)
           (not (one-window-p t)))
      (when (window-live-p source-win)
        (set-window-parameter source-win source-param nil))
      (delete-window window))
     ((and (window-live-p window) (buffer-live-p origin-buf))
      (set-window-buffer window origin-buf)))))

(defun etaf-doc-live-open-split (source-buf opts)
  "Open a non-destructive right-side live preview split beside SOURCE-BUF.
OPTS keys: `:preview-param', `:existing-preview', `:open-preview-fn' (fn),
`:after-open-fn' (fn PREVIEW-BUF SOURCE-WIN)."
  (let* ((source-win (or (get-buffer-window source-buf) (selected-window)))
         (existing (plist-get opts :existing-preview))
         (existing-win (and existing (get-buffer-window existing)))
         (preview-param (plist-get opts :preview-param))
         (preview-buf nil))
    (select-window source-win)
    (unless (eq (window-buffer source-win) source-buf)
      (switch-to-buffer source-buf))
    (if (and (window-live-p existing-win) (not (eq existing-win source-win)))
        (setq preview-buf existing)
      (let ((right-win (condition-case err
                           (split-window-right)
                         (error (ignore err) (split-window-below)))))
        (set-window-parameter right-win preview-param t)
        (select-window right-win)
        (setq preview-buf (funcall (plist-get opts :open-preview-fn)))))
    (when (window-live-p source-win)
      (select-window source-win))
    (when-let* ((after (plist-get opts :after-open-fn)))
      (funcall after preview-buf source-win))
    preview-buf))

(defun etaf-doc-live-close-split (source-buf preview-buf preview-param
                                             source-param close-fn)
  "Close PREVIEW-BUF's split while keeping SOURCE-BUF's window alive."
  (when (buffer-live-p preview-buf)
    (let ((src-win (get-buffer-window source-buf))
          (prev-win (get-buffer-window preview-buf)))
      (when (and (window-live-p src-win)
                 (window-parameter src-win source-param)
                 (window-live-p prev-win)
                 (not (eq prev-win src-win)))
        (set-window-parameter src-win source-param nil)
        (set-window-parameter prev-win preview-param t))
      (with-current-buffer preview-buf
        (funcall close-fn))
      (when (window-live-p src-win)
        (select-window src-win)))))

(defun etaf-doc-live-toggle-split (opts)
  "Toggle between single-window full preview and side-by-side source split.
OPTS keys: `:preview-win', `:source-buf', `:preview-param', `:source-param',
`:on-collapse' (fn), `:on-expand' (fn LEFT-WIN).  Return non-nil when split."
  (let* ((preview-win (plist-get opts :preview-win))
         (source-buf (plist-get opts :source-buf))
         (preview-param (plist-get opts :preview-param))
         (source-param (plist-get opts :source-param))
         (src-win (get-buffer-window source-buf)))
    (if (and (window-live-p src-win) (not (eq src-win preview-win)))
        (let ((was-split (or (window-parameter src-win source-param)
                             (window-parameter preview-win preview-param))))
          (when-let* ((on-col (plist-get opts :on-collapse)))
            (funcall on-col))
          (set-window-parameter preview-win preview-param nil)
          (set-window-parameter src-win source-param nil)
          (when (and was-split (not (one-window-p t)))
            (delete-window src-win))
          (when (window-live-p preview-win)
            (select-window preview-win))
          (message "已切回单窗阅读")
          nil)
      (let ((left-win (condition-case err
                          (split-window preview-win nil 'left)
                        (error (ignore err) (split-window-below)))))
        (set-window-parameter left-win source-param t)
        (set-window-buffer left-win source-buf)
        (when-let* ((on-exp (plist-get opts :on-expand)))
          (funcall on-exp left-win))
        (when (window-live-p preview-win)
          (select-window preview-win))
        (message "已开启双栏对照（再按 v 收起源码，按 e 跳去编辑）")
        t))))

(provide 'etaf-doc-live)
;;; etaf-doc-live.el ends here
