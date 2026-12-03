;;; egfx-input.el --- Internal zero-polling OS pipe wakeup and event dispatch -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Delivers native pointer, scroll wheel, trackpad pinch, and physical key
;; events into Emacs Lisp with < 1 ms latency via Emacs 28+ `make-pipe-process'
;; + `open_channel' (zero idle CPU and zero polling timers), with automatic
;; timer fallback only when `open_channel' is unavailable.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)

(declare-function egfx--native-set-event-channel "egfx-core" (pipe-process))
(declare-function egfx--native-surface-poll-events "egfx-core" (handle))

(defvar egfx--event-pipe-process nil
  "Pipe process registered via `open_channel' for <1ms native event wakeup.")

(defvar egfx--event-timer nil
  "Fallback polling timer used only when OS pipe wakeup is unavailable.")

(defconst egfx--builtin-input-types
  '(pointer-move pointer-down pointer-up pointer-leave wheel pinch key-down key-up)
  "Built-in OS input event types normalized from C.")

(defun egfx--decode-modifiers (mask)
  "Decode C modifier bitmask MASK into a list of modifier symbols."
  (let ((mods nil))
    (when (/= (logand mask 1) 0) (push 'shift mods))
    (when (/= (logand mask 2) 0) (push 'control mods))
    (when (/= (logand mask 4) 0) (push 'meta mods))
    (when (/= (logand mask 8) 0) (push 'super mods))
    (nreverse mods)))

(defun egfx--decode-phase (code)
  "Decode C event phase integer CODE into a symbol."
  (pcase code
    (1 'begin)
    (2 'changed)
    (3 'end)
    (_ nil)))

(defun egfx--normalize-event (raw)
  "Normalize a raw event plist RAW returned by `egfx--native-surface-poll-events'."
  (let ((type (plist-get raw :type)))
    (if (not (memq type egfx--builtin-input-types))
        raw
      (let* ((mods (egfx--decode-modifiers (or (plist-get raw :modifiers) 0)))
             (phase (egfx--decode-phase (or (plist-get raw :phase) 0)))
             (code (or (plist-get raw :code) 0))
             (ev (list :type type
                       :x (plist-get raw :x)
                       :y (plist-get raw :y)
                       :modifiers mods)))
        (pcase type
          ((or 'pointer-down 'pointer-up 'pointer-move)
           (append ev (list :button (pcase code (1 'left) (2 'middle) (3 'right) (_ nil))
                            :clicks (plist-get raw :clicks))))
          ('pointer-leave ev)
          ('wheel
           (append ev (list :dx (plist-get raw :dx)
                            :dy (plist-get raw :dy)
                            :phase phase)))
          ('pinch
           (append ev (list :scale (plist-get raw :dx)
                            :delta (plist-get raw :dy)
                            :phase phase)))
          ((or 'key-down 'key-up)
           (append ev (list :scancode code
                            :key (plist-get raw :key)
                            :repeat (and (> (or (plist-get raw :clicks) 0) 0) t))))
          (_ ev))))))

(defun egfx--surface-listens-events-p (surface)
  "Return non-nil when live native SURFACE may receive OS events."
  (and (egfx-surface-live-p surface)
       (egfx--native-backend-p (egfx-surface-backend surface))
       (egfx-surface-native-handle surface)
       (or (not (eq (or (egfx-surface-pointer-mode surface) 'pass-through)
                    'pass-through))
           (eq (egfx-surface-keyboard-mode surface) 'raw)
           (functionp (egfx-surface-on-event surface)))))

(defun egfx--any-interactive-surface-p ()
  "Return non-nil when at least one live native surface expects events."
  (cl-some #'egfx--surface-listens-events-p egfx--surfaces))

(defun egfx--poll-all-events ()
  "Drain queued native events across all live surfaces."
  (if (not (egfx--any-interactive-surface-p))
      (egfx--input-update-timer)
    (dolist (s (copy-sequence egfx--surfaces))
      (when (and (egfx--surface-listens-events-p s)
                 (fboundp 'egfx--native-surface-poll-events))
        (let ((raw-events (ignore-errors
                            (egfx--native-surface-poll-events
                             (egfx-surface-native-handle s))))
              (cb (egfx-surface-on-event s)))
          (dolist (raw raw-events)
            (let ((ev (egfx--normalize-event raw)))
              (when (functionp cb)
                (condition-case err
                    (funcall cb s ev)
                  (error
                   (when (functionp (egfx-surface-on-error s))
                     (ignore-errors (funcall (egfx-surface-on-error s) s err)))))))))))))

(defun egfx--event-pipe-filter (_proc _chunk)
  "Wake immediately when C writes a byte to the `open_channel' pipe."
  (egfx--poll-all-events))

(defun egfx--stop-event-pipe ()
  "Detach and delete the OS event pipe process if active."
  (when (fboundp 'egfx--native-set-event-channel)
    (ignore-errors (egfx--native-set-event-channel nil)))
  (when egfx--event-pipe-process
    (when (process-live-p egfx--event-pipe-process)
      (ignore-errors (delete-process egfx--event-pipe-process)))
    (setq egfx--event-pipe-process nil)))

(defun egfx--ensure-event-pipe ()
  "Ensure the zero-polling `open_channel' event pipe is active."
  (cond
   ((and egfx--event-pipe-process (process-live-p egfx--event-pipe-process))
    t)
   ((and (not noninteractive)
         (fboundp 'make-pipe-process)
         (fboundp 'egfx--native-set-event-channel))
    (egfx--stop-event-pipe)
    (let ((proc (ignore-errors
                  (make-pipe-process
                   :name "egfx-events"
                   :noquery t
                   :coding 'binary
                   :filter #'egfx--event-pipe-filter
                   :sentinel #'ignore))))
      (if (and proc (ignore-errors (egfx--native-set-event-channel proc)))
          (progn
            (setq egfx--event-pipe-process proc)
            t)
        (when (and proc (process-live-p proc))
          (ignore-errors (delete-process proc)))
        nil)))
   (t nil)))

(defun egfx--input-update-timer ()
  "Ensure the optimal event delivery channel (OS pipe or fallback timer) is active."
  (if (egfx--any-interactive-surface-p)
      (if (egfx--ensure-event-pipe)
          (when egfx--event-timer
            (cancel-timer egfx--event-timer)
            (setq egfx--event-timer nil))
        (unless egfx--event-timer
          (setq egfx--event-timer
                (run-at-time egfx--event-poll-interval
                             (max 0.008 egfx--event-poll-interval)
                             #'egfx--poll-all-events))))
    (egfx--stop-event-pipe)
    (when egfx--event-timer
      (cancel-timer egfx--event-timer)
      (setq egfx--event-timer nil))))

(provide 'egfx-input)
;;; egfx-input.el ends here
