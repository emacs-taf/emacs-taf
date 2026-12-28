;;; ebox-viewport.el --- Event-loop viewport and display delivery -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Bridges Emacs window, text-scale, theme, and font change events to mounted
;; Ebox trees via `ebox--tm-watch-display'.  Hooks and timers stay
;; registered only while at least one mounted buffer is live, so unmounting
;; leaves no lingering watchers or timers.

;;; Code:

(require 'cl-lib)
(require 'ebox-text-metrics)
(require 'ebox-measure)
(require 'ebox-writer)
(require 'ebox-buffer)

(defvar ebox--viewport-mounts (make-hash-table :test #'eq)
  "Live mounted buffers currently tracked by the viewport bridge.")

(defvar ebox--viewport-watch-delay nil
  "Debounce delay currently registered with `ebox--tm-watch-display'.")

(defvar ebox--window-size-change-in-progress nil
  "Non-nil while Ebox is draining one batch of viewport notifications.")

(defvar ebox--window-size-change-pending-frames nil
  "Frames awaiting viewport synchronization, deduplicated by EQ.")

(defvar ebox--text-scale-pending nil
  "Buffers awaiting metric refresh in the shared viewport task.")

(defvar ebox--viewport-frame-sizes (make-hash-table :test #'eq :weakness 'key)
  "Last frame size seen by the viewport bridge, keyed by frame.")

(defvar ebox--window-size-change-timer nil
  "Fallback timer for buffer-change and minibuffer-exit viewport events.")

(defcustom ebox-viewport-settle-delay 0.12
  "Seconds of quiet after the last size change before Ebox reflows."
  :type 'number
  :group 'ebox)

(defvar ebox-display-window-change-functions nil
  "Abnormal hook run in a mounted BUFFER with BUFFER and its display WINDOW.
Runs once a window change settles, after BUFFER's mount was refit, when
WINDOW became BUFFER's display window or its body pixel size changed since
the hook last ran for BUFFER.")

(defvar ebox--display-window-geometry (make-hash-table :test #'eq :weakness 'key)
  "Display window and body pixel size last delivered per mounted buffer.")

(defun ebox--viewport-frame-size (frame)
  "Return FRAME's size in character rows and columns, or nil."
  (when (frame-live-p frame)
    (cons (frame-width frame) (frame-height frame))))

(defun ebox--viewport-transient-space-borrow-p (frame)
  "Return non-nil when FRAME's transient UI currently borrows window space."
  (or (let ((minibuffer (active-minibuffer-window)))
        (and minibuffer
             (eq (window-frame minibuffer) frame)))
      (and (current-message) t)))

(defun ebox--display-window-notify (buffer window borrowed)
  "Run `ebox-display-window-change-functions' when BUFFER's WINDOW changed."
  (let ((geometry (list window (window-body-width window t)
                        (window-body-height window t)))
        (last (gethash buffer ebox--display-window-geometry)))
    (unless (or (equal geometry last)
                (and borrowed (consp last) (eq window (car last))
                     (< (nth 2 geometry) (nth 2 last))))
      (puthash buffer geometry ebox--display-window-geometry)
      (with-current-buffer buffer
        (run-hook-with-args 'ebox-display-window-change-functions buffer window)))))

(defun ebox--window-size-change-sync-frame (frame)
  "Refit mounted Ebox buffers whose display window is in FRAME."
  (when (frame-live-p frame)
    (let ((seen (make-hash-table :test #'eq))
          (frame-size (ebox--viewport-frame-size frame))
          (frame-changed
           (not (equal (ebox--viewport-frame-size frame)
                       (gethash frame ebox--viewport-frame-sizes)))))
      (dolist (window (window-list frame 'no-minibuf))
        (let ((buffer (window-buffer window)))
          (unless (gethash buffer seen)
            (puthash buffer t seen)
            (let ((mount (ebox-buffer-mount buffer))
                  (display-window (ebox--display-window buffer)))
              (when (and mount (window-live-p display-window)
                         (eq (window-frame display-window) frame))
                (let* ((height (window-body-height display-window))
                       (borrowed (and (not frame-changed)
                                      (ebox--viewport-transient-space-borrow-p frame)))
                       (drop (- (or (ebox-mount-vh mount) 0) height)))
                  (unless (and borrowed (< height (or (ebox-mount-vh mount) -1))
                               (<= drop 3))
                    (ebox-refit buffer))
                  (when (buffer-live-p buffer)
                    (ebox--display-window-notify buffer display-window borrowed))))))))
      (when frame-size
        (puthash frame frame-size ebox--viewport-frame-sizes)))))

(defun ebox--window-size-change-schedule ()
  "Schedule one fallback task for live viewport intents outside a drain."
  (setq ebox--window-size-change-pending-frames
        (cl-delete-if-not #'frame-live-p ebox--window-size-change-pending-frames)
        ebox--text-scale-pending
        (cl-delete-if-not (lambda (buffer)
                            (and (buffer-live-p buffer) (ebox-buffer-mount buffer)))
                          ebox--text-scale-pending))
  (when (and (or ebox--window-size-change-pending-frames ebox--text-scale-pending)
             (not ebox--window-size-change-in-progress))
    (when ebox--window-size-change-timer
      (cancel-timer ebox--window-size-change-timer))
    (setq ebox--window-size-change-timer
          (run-at-time ebox-viewport-settle-delay nil
                       #'ebox--window-size-change-drain))))

(defun ebox--window-size-change-drain ()
  "Consume one batch of viewport and metric intents, resuming on quit."
  (unless ebox--window-size-change-in-progress
    (let ((ebox--window-size-change-in-progress t)
          (frames (nreverse ebox--window-size-change-pending-frames))
          (buffers (nreverse ebox--text-scale-pending))
          first-error)
      (when ebox--window-size-change-timer
        (cancel-timer ebox--window-size-change-timer)
        (setq ebox--window-size-change-timer nil))
      (unwind-protect
          (progn
            (setq ebox--window-size-change-pending-frames nil
                  ebox--text-scale-pending nil)
            (when buffers (ebox-clear-cache))
            (let ((inhibit-quit nil))
              (while buffers
                (let ((buffer (pop buffers)))
                  (when (buffer-live-p buffer)
                    (condition-case failure
                        (ebox--refresh-metrics buffer)
                      (error (unless first-error (setq first-error failure))))))))
            (let ((inhibit-quit nil))
              (while frames
                (let ((frame (pop frames)))
                  (condition-case failure
                      (ebox--window-size-change-sync-frame frame)
                    (error (unless first-error (setq first-error failure))))))))
        (dolist (buffer buffers)
          (unless (memq buffer ebox--text-scale-pending)
            (push buffer ebox--text-scale-pending)))
        (dolist (frame frames)
          (unless (memq frame ebox--window-size-change-pending-frames)
            (push frame ebox--window-size-change-pending-frames)))
        (let ((ebox--window-size-change-in-progress nil))
          (ebox--window-size-change-schedule)))
      (when first-error (signal (car first-error) (cdr first-error))))))

(defun ebox--viewport-on-display (reasons)
  "Handle settled `ebox--tm-watch-display' notification REASONS."
  (when (or (memq 'theme reasons) (memq 'font reasons))
    (maphash (lambda (buf _)
               (when (and (buffer-live-p buf) (ebox-buffer-mount buf)
                          (not (memq buf ebox--text-scale-pending)))
                 (push buf ebox--text-scale-pending)))
             ebox--viewport-mounts))
  (when (or ebox--window-size-change-pending-frames ebox--text-scale-pending)
    (ebox--window-size-change-drain)))

(defun ebox--window-size-change (frame)
  "Record FRAME's latest viewport intent without rendering inside the hook."
  (when (and (frame-live-p frame) (not noninteractive))
    (unless (memq frame ebox--window-size-change-pending-frames)
      (push frame ebox--window-size-change-pending-frames))
    (unless (eql ebox--viewport-watch-delay ebox-viewport-settle-delay)
      (setq ebox--viewport-watch-delay ebox-viewport-settle-delay)
      (ebox--tm-watch-display
       'ebox-viewport #'ebox--viewport-on-display ebox-viewport-settle-delay))))

(defun ebox--window-buffer-change (frame)
  "Record FRAME after a buffer switch in one of its windows."
  (when (and (frame-live-p frame) (not noninteractive))
    (unless (memq frame ebox--window-size-change-pending-frames)
      (push frame ebox--window-size-change-pending-frames))
    (ebox--window-size-change-schedule)))

(defun ebox--window-size-change-minibuffer-exit ()
  "Recheck viewports once the minibuffer releases borrowed space."
  (let ((any nil))
    (dolist (frame (frame-list))
      (when (and (frame-live-p frame) (not noninteractive))
        (unless (memq frame ebox--window-size-change-pending-frames)
          (push frame ebox--window-size-change-pending-frames))
        (setq any t)))
    (when any (ebox--window-size-change-schedule))))

(defun ebox--text-scale-change ()
  "Record the current buffer's text scale change as a viewport intent."
  (when (ebox-buffer-mount (current-buffer))
    (unless (memq (current-buffer) ebox--text-scale-pending)
      (push (current-buffer) ebox--text-scale-pending))
    (unless (eql ebox--viewport-watch-delay ebox-viewport-settle-delay)
      (setq ebox--viewport-watch-delay ebox-viewport-settle-delay)
      (ebox--tm-watch-display
       'ebox-viewport #'ebox--viewport-on-display ebox-viewport-settle-delay))))

(defun ebox--viewport-prune-mounts ()
  "Remove dead or unmounted buffers from `ebox--viewport-mounts'."
  (let (stale)
    (maphash (lambda (buf _)
               (unless (and (buffer-live-p buf) (ebox-buffer-mount buf))
                 (push buf stale)))
             ebox--viewport-mounts)
    (dolist (buf stale) (remhash buf ebox--viewport-mounts))))

(defun ebox--viewport-install-bridge ()
  "Install `ebox-text-metrics' display watcher and intent hooks."
  (setq ebox--viewport-watch-delay ebox-viewport-settle-delay)
  (ebox--tm-watch-display
   'ebox-viewport #'ebox--viewport-on-display ebox-viewport-settle-delay)
  (when (boundp 'window-size-change-functions)
    (add-hook 'window-size-change-functions #'ebox--window-size-change))
  (when (boundp 'window-buffer-change-functions)
    (add-hook 'window-buffer-change-functions #'ebox--window-buffer-change))
  (when (boundp 'minibuffer-exit-hook)
    (add-hook 'minibuffer-exit-hook #'ebox--window-size-change-minibuffer-exit))
  (add-hook 'text-scale-mode-hook #'ebox--text-scale-change))

(defun ebox--viewport-uninstall-bridge ()
  "Unregister display watcher, remove intent hooks, and clear pending state."
  (ebox--tm-unwatch-display 'ebox-viewport)
  (setq ebox--viewport-watch-delay nil)
  (when (boundp 'window-size-change-functions)
    (remove-hook 'window-size-change-functions #'ebox--window-size-change))
  (when (boundp 'window-buffer-change-functions)
    (remove-hook 'window-buffer-change-functions #'ebox--window-buffer-change))
  (when (boundp 'minibuffer-exit-hook)
    (remove-hook 'minibuffer-exit-hook #'ebox--window-size-change-minibuffer-exit))
  (remove-hook 'text-scale-mode-hook #'ebox--text-scale-change)
  (when ebox--window-size-change-timer
    (cancel-timer ebox--window-size-change-timer)
    (setq ebox--window-size-change-timer nil))
  (setq ebox--window-size-change-pending-frames nil
        ebox--text-scale-pending nil))

(defun ebox--viewport-register-mount (buffer)
  "Track BUFFER as an active mounted buffer, installing hooks on 0 -> 1."
  (ebox--viewport-prune-mounts)
  (let ((was-empty (zerop (hash-table-count ebox--viewport-mounts))))
    (puthash buffer t ebox--viewport-mounts)
    (when was-empty
      (ebox--viewport-install-bridge))))

(defun ebox--viewport-unregister-mount (buffer)
  "Untrack BUFFER from active mounts, tearing down hooks on 1 -> 0."
  (remhash buffer ebox--viewport-mounts)
  (setq ebox--text-scale-pending (delq buffer ebox--text-scale-pending))
  (ebox--viewport-prune-mounts)
  (when (zerop (hash-table-count ebox--viewport-mounts))
    (ebox--viewport-uninstall-bridge)))

(defun ebox--viewport-refresh-all ()
  "Refresh display metrics on every live mounted buffer."
  (let (bufs)
    (maphash (lambda (buf _)
               (when (and (buffer-live-p buf) (ebox-buffer-mount buf))
                 (push buf bufs)))
             ebox--viewport-mounts)
    (dolist (buf bufs)
      (when (buffer-live-p buf)
        (ebox--refresh-metrics buf)))))

(setq ebox--mount-added-fn #'ebox--viewport-register-mount
      ebox--mount-removed-fn #'ebox--viewport-unregister-mount
      ebox--refresh-all-mounts-fn #'ebox--viewport-refresh-all)

(provide 'ebox-viewport)

;;; ebox-viewport.el ends here
