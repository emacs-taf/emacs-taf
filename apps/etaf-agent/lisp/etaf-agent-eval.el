;;; etaf-agent-eval.el --- Non-disruptive main-thread Elisp evaluator -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Evaluates agent-generated Elisp expressions on Emacs's main thread inside
;; a strict non-disruption boundary: preserves the user's selected frame,
;; selected window, buffer, point and scroll start unless window display was
;; explicitly requested, blocks unexpected interactive minibuffer hijacks,
;; suppresses echo-area chatter, and measures main-thread commit latency.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-agent-theme)
(require 'etaf-agent-context)

(defun etaf-agent--read-all-forms (code)
  "Parse all top-level Lisp forms from CODE string and wrap in `progn'."
  (let ((pos 0)
        (len (length code))
        forms)
    (while (progn
             (when (string-match "\\`[ \t\n\r]+" code pos)
               (setq pos (match-end 0)))
             ;; Skip top-level line comments between forms.
             (while (and (< pos len) (eq (aref code pos) ?\;))
               (let ((nl (string-search "\n" code pos)))
                 (setq pos (if nl (1+ nl) len)))
               (when (string-match "\\`[ \t\n\r]+" code pos)
                 (setq pos (match-end 0))))
             (< pos len))
      (let ((parsed (read-from-string code pos)))
        (push (car parsed) forms)
        (setq pos (cdr parsed))))
    (cons 'progn (nreverse forms))))

(defun etaf-agent--snapshot-frame-windows (frame)
  "Record `(WINDOW BUFFER POINT START)' for all live windows on FRAME."
  (when (frame-live-p frame)
    (mapcar (lambda (w)
              (list w
                    (window-buffer w)
                    (window-point w)
                    (window-start w)))
            (window-list frame 'no-minibuf))))

(defun etaf-agent--restore-active-window (sel-win saved-entry)
  "Restore SEL-WIN's buffer, point, and window-start from SAVED-ENTRY."
  (when (and (window-live-p sel-win) saved-entry)
    (let ((buf (nth 1 saved-entry))
          (pt (nth 2 saved-entry))
          (st (nth 3 saved-entry)))
      (when (buffer-live-p buf)
        (unless (eq (window-buffer sel-win) buf)
          (set-window-buffer sel-win buf t))
        (set-window-start sel-win st t)
        (set-window-point sel-win pt)))))

(defun etaf-agent--guard-sync-timer (orig secs repeat fn args)
  "Block direct repeating timers and silence one-shot timers in `eval'."
  (when repeat
    (signal 'etaf-agent-error
            '("Background eval blocks repeating timers (they leak after return); use eval_async with (lambda (resolve) ...)")))
  (apply orig secs repeat
         (lambda (&rest a)
           (let ((inhibit-message t) (print-circle t))
             (apply fn a)))
         args))

(defun etaf-agent--instrument-sync-form (form)
  "Instrument direct timer calls in synchronous agent FORM."
  (let ((tm (lambda (f)
              (lambda (s r cb &rest a)
                `(etaf-agent--guard-sync-timer #',f ,s ,r ,cb (list ,@a))))))
    (macroexpand-all
     form `((run-at-time . ,(funcall tm 'run-at-time))
            (run-with-timer . ,(funcall tm 'run-with-timer))
            (run-with-idle-timer . ,(funcall tm 'run-with-idle-timer))))))

(defun etaf-agent--run-in-target (target-buf block-prompt thunk)
  "Invoke THUNK in TARGET-BUFFER quietly with minibuffer prompts blocked."
  (save-selected-window
    (with-temp-buffer
      (with-current-buffer (if (buffer-live-p target-buf) target-buf (current-buffer))
        (let ((inhibit-message t)
              (message-log-max nil)
              (print-level (or print-level 5))
              (print-length (or print-length 30))
              (print-circle t))
          (cl-letf (((symbol-function 'read-from-minibuffer) block-prompt)
                    ((symbol-function 'read-string) block-prompt)
                    ((symbol-function 'completing-read) block-prompt)
                    ((symbol-function 'y-or-n-p) block-prompt)
                    ((symbol-function 'yes-or-no-p) block-prompt))
            (funcall thunk)))))))

(defun etaf-agent--safe-eval (code &optional preserve-window origin-buffer)
  "Evaluate Elisp CODE string safely without disrupting user activity.
Evaluates with `current-buffer' bound to live ORIGIN-BUFFER when available
\(otherwise an ephemeral temp buffer), while preserving the user's selected
window, point, and scroll offset when PRESERVE-WINDOW is non-nil (default t)."
  (let* ((keep-win (if (null preserve-window) nil t))
         (orig-frame (selected-frame))
         (orig-win (selected-window))
         (win-snaps (etaf-agent--snapshot-frame-windows orig-frame))
         (orig-entry (assq orig-win win-snaps))
         (target-buf (and (stringp origin-buffer) (get-buffer origin-buffer)))
         (t0 (float-time))
         (block-prompt
          (lambda (&rest args)
            (signal 'etaf-agent-error
                    (list "Background task attempted interactive minibuffer prompt; pass explicit Lisp arguments instead"
                          (car-safe args))))))
    (condition-case err
        (let ((form (etaf-agent--instrument-sync-form
                     (etaf-agent--read-all-forms (or code ""))))
              result)
          (unwind-protect
              (setq result
                    (etaf-agent--run-in-target
                     target-buf block-prompt (lambda () (eval form t))))
            (when (frame-live-p orig-frame)
              (select-frame orig-frame 'norecord))
            (when keep-win
              (etaf-agent--restore-active-window orig-win orig-entry)))
          (let* ((elapsed-ms (* 1000.0 (- (float-time) t0)))
                 (clean (etaf-agent--sanitize-value result)))
            (list :ok t
                  :value clean
                  :printed (etaf-agent--safe-prin1 clean 1600 6 40)
                  :eval-ms elapsed-ms)))
      ((error quit)
       (when (frame-live-p orig-frame)
         (select-frame orig-frame 'norecord))
       (when keep-win
         (etaf-agent--restore-active-window orig-win orig-entry))
       (list :ok nil
             :error (let* ((print-circle t) (print-level 6) (print-length 30)
                           (s (error-message-string err)))
                      (etaf-agent--truncate s 2000))
             :eval-ms (* 1000.0 (- (float-time) t0)))))))

(defun etaf-agent--with-async-timers (state reject thunk)
  "Run THUNK tracking spawned timers in STATE `(SETTLED . TIMERS)' quietly."
  (let ((orig-at (symbol-function 'run-at-time))
        (orig-with (symbol-function 'run-with-timer)))
    (cl-labels ((wrap (fn)
                  (lambda (&rest a)
                    (unless (car state)
                      (condition-case err
                          (let ((inhibit-message t) (print-circle t))
                            (etaf-agent--with-async-timers
                             state reject (lambda () (apply fn a))))
                        (error
                         (funcall reject
                                  (let ((print-circle t) (print-level 6) (print-length 30))
                                    (etaf-agent--truncate (error-message-string err) 2000))))))))
                (spawn (orig secs repeat fn &rest a)
                  (let ((tm (cl-letf (((symbol-function 'run-at-time) orig-at)
                                      ((symbol-function 'run-with-timer) orig-with))
                              (apply orig secs repeat (wrap fn) a))))
                    (when (timerp tm) (push tm (cdr state)))
                    tm)))
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (s r f &rest a) (apply #'spawn orig-at s r f a)))
                ((symbol-function 'run-with-timer)
                 (lambda (s r f &rest a) (apply #'spawn orig-with s r f a))))
        (funcall thunk)))))

(defun etaf-agent--safe-eval-async (code preserve-window timeout on-settle
                                         &optional origin-buffer)
  "Evaluate async `(lambda (resolve &optional reject) ...)' CODE safely.
Binds `current-buffer' to live ORIGIN-BUFFER during callback initiation,
calls ON-SETTLE once, and returns a zero-argument cancel closure."
  (let* ((t0 (float-time))
         (state (cons nil nil))
         (timer nil)
         (target-buf (and (stringp origin-buffer) (get-buffer origin-buffer)))
         (finish
          (lambda (ok val err-str)
            (unless (car state)
              (setcar state t)
              (when (timerp timer) (cancel-timer timer))
              (mapc #'cancel-timer (cdr state))
              (let ((ms (* 1000.0 (- (float-time) t0))))
                (if ok
                    (let ((clean (etaf-agent--sanitize-value val)))
                      (funcall on-settle
                               (list :ok t :value clean
                                     :printed (etaf-agent--safe-prin1 clean 3600 6 50)
                                     :eval-ms ms)))
                  (funcall on-settle (list :ok nil :error err-str :eval-ms ms)))))))
         (resolve (lambda (&rest vals)
                    (funcall finish t (if (<= (length vals) 1) (car vals) vals) nil)))
         (reject (lambda (&rest reasons)
                   (funcall finish nil nil
                            (mapconcat (lambda (x) (format "%s" x)) reasons " "))))
         (block-prompt
          (lambda (&rest args)
            (signal 'etaf-agent-error
                    (list "Background task attempted interactive minibuffer prompt"
                          (car-safe args))))))
    (setq timer
          (run-at-time (max 1.0 (or timeout 15.0)) nil
                       (lambda ()
                         (funcall finish nil nil
                                  "Async evaluation timed out waiting for callback"))))
    (let* ((keep-win (if (null preserve-window) nil t))
           (orig-frame (selected-frame))
           (orig-win (selected-window))
           (orig-entry (assq orig-win (etaf-agent--snapshot-frame-windows orig-frame))))
      (condition-case err
          (let ((fn (eval (etaf-agent--read-all-forms (or code "")) t)))
            (if (not (functionp fn))
                (funcall finish nil nil
                         "eval_async code must evaluate to `(lambda (resolve) ...)'")
              (unwind-protect
                  (etaf-agent--run-in-target
                   target-buf block-prompt
                   (lambda ()
                     (etaf-agent--with-async-timers
                      state reject
                      (lambda ()
                        (if (equal 1 (cdr (func-arity fn)))
                            (funcall fn resolve)
                          (funcall fn resolve reject))))))
                (when (frame-live-p orig-frame)
                  (select-frame orig-frame 'norecord))
                (when keep-win
                  (etaf-agent--restore-active-window orig-win orig-entry)))))
        ((error quit)
         (when (frame-live-p orig-frame)
           (select-frame orig-frame 'norecord))
         (when keep-win
           (etaf-agent--restore-active-window orig-win orig-entry))
         (funcall finish nil nil
                  (let* ((print-circle t) (print-level 6) (print-length 30)
                         (s (error-message-string err)))
                    (etaf-agent--truncate s 2000))))))
    (lambda ()
      (unless (car state)
        (setcar state t)
        (when (timerp timer) (cancel-timer timer))
        (mapc #'cancel-timer (cdr state))))))

(provide 'etaf-agent-eval)
;;; etaf-agent-eval.el ends here
