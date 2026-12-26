;;; etaf-pomodoro-session.el --- Countdown state of one Pomodoro session -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; A session owns the timer's reactive state: the seconds left, the length the
;; session started with, whether it is running and the visual style.  Every
;; displayed value is a ref, so the countdown, a button and a key all repaint
;; through the framework instead of calling a refresh.  The session also owns
;; the one-second tick timer; it starts when a View mounts it and stops when
;; that View unmounts or the caller closes the session.

;;; Code:

(require 'cl-lib)
(require 'etaf)

(define-error 'etaf-pomodoro-error "Invalid Pomodoro operation")

(defvar etaf-pomodoro-default-minutes)

(defconst etaf-pomodoro--styles '(minimal ring card)
  "Visual styles, in cycling order.")

(cl-defstruct (etaf-pomodoro--session (:constructor etaf-pomodoro--session-make)
                                      (:copier nil))
  "Reactive state of one timer."
  remaining total running style timer)

(defun etaf-pomodoro--session-check (session)
  "Return SESSION (or the open `*ETAF Pomodoro*' session), signaling if invalid."
  (let ((resolved (or (and (null session)
                           (when-let* ((b (etaf-app-buffer "*ETAF Pomodoro*")))
                             (etaf-app-state b)))
                      session)))
    (unless (etaf-pomodoro--session-p resolved)
      (signal 'etaf-pomodoro-error
              (list (format "Not a Pomodoro session: %S" session))))
    resolved))

(cl-defun etaf-pomodoro-create (&key minutes style)
  "Return a new Pomodoro session.
MINUTES is the focus length, `etaf-pomodoro-default-minutes' by default.
STYLE is `minimal' (default), `ring' or `card'.  The session starts paused;
mounting its View through `etaf-pomodoro-view' starts the one-second tick,
and closing it stops the tick."
  (let* ((minutes (or minutes etaf-pomodoro-default-minutes))
         (style (or style 'minimal)))
    (unless (and (wholenump minutes) (> minutes 0))
      (signal 'etaf-pomodoro-error
              (list (format "Focus length must be a positive number of minutes: %S"
                            minutes))))
    (unless (memq style etaf-pomodoro--styles)
      (signal 'etaf-pomodoro-error
              (list (format "Unknown Pomodoro style: %S" style))))
    (let ((seconds (* 60 minutes)))
      (etaf-pomodoro--session-make
       :remaining (etaf-ref seconds)
       :total (etaf-ref seconds)
       :running (etaf-ref nil)
       :style (etaf-ref style)))))

(defun etaf-pomodoro-state (&optional session)
  "Return SESSION's (default open `*ETAF Pomodoro*') public state as a plist.
The keys are `:remaining' (seconds left), `:total' (seconds the session
started with), `:running' (non-nil while counting) and `:style'."
  (let ((s (etaf-pomodoro--session-check session)))
    (list :remaining (etaf-value (etaf-pomodoro--session-remaining s))
          :total (etaf-value (etaf-pomodoro--session-total s))
          :running (etaf-value (etaf-pomodoro--session-running s))
          :style (etaf-value (etaf-pomodoro--session-style s)))))

(defun etaf-pomodoro--sync-activity (session)
  "Publish SESSION's current countdown to ETAF's live activity protocol."
  (when (etaf-pomodoro--session-p session)
    (let* ((rem (max 0 (etaf-untracked
                        (etaf-value (etaf-pomodoro--session-remaining session)))))
           (tot (max 1 (etaf-untracked
                        (etaf-value (etaf-pomodoro--session-total session)))))
           (running (etaf-untracked
                     (etaf-value (etaf-pomodoro--session-running session))))
           (done (max 0 (- tot rem)))
           (clock (format "%02d:%02d" (/ rem 60) (% rem 60)))
           (total-clock (format "%02d:%02d" (/ tot 60) (% tot 60))))
      (if (and (not running) (= rem tot))
          (etaf-activity-remove 'etaf-pomodoro)
        (etaf-activity-publish
         'etaf-pomodoro
         (list :app 'etaf-pomodoro
               :kind 'timer
               :state (if running 'active 'paused)
               :priority 90
               :icon "●"
               :tone (if running 'success 'warning)
               :title "深度专注"
               :subtitle (format "本轮 %s · %s" total-clock
                                 (if running "专注进行中" "已暂停"))
               :compact (format "专注 %s" clock)
               :progress (list :value done :max tot)
               :open (lambda ()
                       (when (fboundp 'etaf-pomodoro-open)
                         (etaf-pomodoro-open)))
               :actions (list (list :id 'toggle
                                    :label (if running "暂停" "继续")
                                    :primary t
                                    :fn (lambda () (etaf-pomodoro-toggle session)))
                              (list :id 'extend :label "+5 分"
                                    :fn (lambda () (etaf-pomodoro-extend session 5)))
                              (list :id 'reset :label "重置"
                                    :fn (lambda () (etaf-pomodoro-reset session))))))))))

(defun etaf-pomodoro-toggle (&optional session)
  "Start or pause SESSION's (default open `*ETAF Pomodoro*') countdown."
  (let* ((s (etaf-pomodoro--session-check session))
         (running (etaf-pomodoro--session-running s)))
    (etaf-batch (setf (etaf-value running) (not (etaf-value running))))
    (etaf-pomodoro--sync-activity s)
    (etaf-value running)))

(defun etaf-pomodoro-reset (session)
  "Return SESSION's countdown to its full length and pause it."
  (etaf-pomodoro--session-check session)
  (etaf-batch
    (setf (etaf-value (etaf-pomodoro--session-remaining session))
          (etaf-value (etaf-pomodoro--session-total session)))
    (setf (etaf-value (etaf-pomodoro--session-running session)) nil))
  (etaf-pomodoro--sync-activity session)
  (etaf-pomodoro-state session))

(defun etaf-pomodoro-extend (session &optional minutes)
  "Add MINUTES of focus, 5 by default, to SESSION's countdown.
The extra time also extends the session's full length, so the progress line
keeps measuring the whole countdown."
  (etaf-pomodoro--session-check session)
  (let ((seconds (* 60 (or minutes 5))))
    (unless (and (wholenump seconds) (> seconds 0))
      (signal 'etaf-pomodoro-error
              (list (format "Extension must be a positive number of minutes: %S"
                            minutes))))
    (etaf-batch
      (setf (etaf-value (etaf-pomodoro--session-remaining session))
            (+ (etaf-value (etaf-pomodoro--session-remaining session)) seconds))
      (setf (etaf-value (etaf-pomodoro--session-total session))
            (+ (etaf-value (etaf-pomodoro--session-total session)) seconds)))
    (etaf-pomodoro--sync-activity session)
    (etaf-pomodoro-state session)))

(defun etaf-pomodoro-next-style (session)
  "Switch SESSION to the next visual style and return that style."
  (etaf-pomodoro--session-check session)
  (let* ((style (etaf-pomodoro--session-style session))
         (next (car (or (cdr (memq (etaf-value style) etaf-pomodoro--styles))
                        etaf-pomodoro--styles))))
    (etaf-batch (setf (etaf-value style) next))
    next))

(defun etaf-pomodoro--tick (session)
  "Advance SESSION's countdown by one second while it runs.
The countdown stops at zero and publishes a completion alert through
`etaf-notify'; the timer keeps ticking so the next start needs no new timer."
  (when (etaf-value (etaf-pomodoro--session-running session))
    (let ((left (1- (etaf-value (etaf-pomodoro--session-remaining session)))))
      (if (> left 0)
          (progn
            (etaf-batch
              (setf (etaf-value (etaf-pomodoro--session-remaining session)) left))
            (etaf-pomodoro--sync-activity session))
        (etaf-batch
          (setf (etaf-value (etaf-pomodoro--session-remaining session)) 0)
          (setf (etaf-value (etaf-pomodoro--session-running session)) nil))
        (etaf-activity-remove 'etaf-pomodoro)
        (etaf-notify
         "番茄专注完成"
         :app 'etaf-pomodoro
         :detail "本轮专注已结束，起来走走休息 5 分钟"
         :variant 'success
         :group 'etaf-pomodoro
         :ttl 8.0
         :actions (list (list :id 'restart :label "再来一轮" :primary t
                              :fn (lambda ()
                                    (etaf-pomodoro-reset session)
                                    (etaf-pomodoro-toggle session)))))
        (message "番茄完成，起来走走")))))

(defun etaf-pomodoro--start (session)
  "Start SESSION's one-second tick unless it already runs."
  (etaf-pomodoro--session-check session)
  (unless (timerp (etaf-pomodoro--session-timer session))
    (setf (etaf-pomodoro--session-timer session)
          (run-at-time 1 1 (lambda () (etaf-pomodoro--tick session))))))

(defun etaf-pomodoro-stop-session (session)
  "Stop SESSION's one-second tick and return SESSION.
The countdown keeps its values, so a session mounted again continues from
where it stopped."
  (when (etaf-pomodoro--session-p session)
    (when (timerp (etaf-pomodoro--session-timer session))
      (cancel-timer (etaf-pomodoro--session-timer session)))
    (setf (etaf-pomodoro--session-timer session) nil)
    (etaf-activity-remove 'etaf-pomodoro))
  session)

(provide 'etaf-pomodoro-session)
;;; etaf-pomodoro-session.el ends here
