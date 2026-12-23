;;; etaf-media-workbench.el --- Reusable 4Hz watch controller for ETAF video apps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Unified, reusable video watch controller (`etaf-media-watch-*') providing
;; reactive playback state, 4Hz zero-reflow Retained-Host HUD polling,
;; transport actions (play/pause, seek, speed, volume, mute), fullscreen and
;; Picture-in-Picture orchestration, progress/EOF/close hooks, canonical
;; transport keybindings, and aspect-preserving canvas sizing.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-video)
(require 'etaf-media-pip)
(require 'etaf-media-fullscreen)
(require 'etaf-media-viewer-theme)

(defconst etaf-media-watch--default-speeds '(0.5 0.75 1 1.25 1.5 2)
  "Default playback rate ladder for `etaf-media-watch-create'.")

(defconst etaf-media-watch--default-interval 0.25
  "Default 4Hz retained-HUD polling interval in seconds.")

(defconst etaf-media-watch--default-save-interval 5.0
  "Default periodic progress-save interval in seconds while playing.")

(cl-defstruct (etaf-media-watch
               (:constructor etaf-media-watch--make)
               (:predicate etaf-media-watch--p))
  "Reactive controller owning video watch transport, HUD polling, and PiP."
  handle pip-handle pip-id buffer
  speeds interval save-interval
  playing-ref position-ref duration-ref progress-ref
  speed-ref volume-ref audio-ref muted-ref
  buffering-ref ended-ref error-ref
  fullscreen-ref pip-active-ref
  time-ref duration-host-ref cinema-time-ref
  pip-time-ref subtitle-ref pip-subtitle-ref status-ref
  on-save-progress on-ended on-close on-tick
  on-fullscreen-change on-pip-open on-pip-close on-pip-return
  subtitle-fn status-fn
  pip-view-fn pip-title-fn pip-theme-fn pip-size pip-corner
  timer disposed scrubbing ended-seen
  live-position live-duration last-saved-at
  time-text duration-text cinema-time-text
  pip-time-text subtitle-text pip-subtitle-text status-text)

(defun etaf-media-watch-p (object)
  "Return non-nil when OBJECT is an `etaf-media-watch' controller."
  (etaf-media-watch--p object))

(cl-defun etaf-media-watch-configure
    (watch &key (buffer :keep) (handle :keep) (pip-handle :keep)
           (on-fullscreen-change :keep) (on-save-progress :keep)
           (on-ended :keep) (on-close :keep) (on-tick :keep))
  "Update mutable runtime bindings on WATCH without recreating its refs.
Any omitted keyword retains its current value.  Returns WATCH."
  (unless (eq buffer :keep)
    (setf (etaf-media-watch-buffer watch) buffer))
  (unless (eq handle :keep)
    (setf (etaf-media-watch-handle watch) handle))
  (unless (eq pip-handle :keep)
    (setf (etaf-media-watch-pip-handle watch) pip-handle))
  (unless (eq on-fullscreen-change :keep)
    (setf (etaf-media-watch-on-fullscreen-change watch) on-fullscreen-change))
  (unless (eq on-save-progress :keep)
    (setf (etaf-media-watch-on-save-progress watch) on-save-progress))
  (unless (eq on-ended :keep)
    (setf (etaf-media-watch-on-ended watch) on-ended))
  (unless (eq on-close :keep)
    (setf (etaf-media-watch-on-close watch) on-close))
  (unless (eq on-tick :keep)
    (setf (etaf-media-watch-on-tick watch) on-tick))
  watch)

;;;; Pure Geometry & Formatting

(defun etaf-media-watch--aspect-ratio (aspect-or-size)
  "Return a positive float width/height aspect ratio from ASPECT-OR-SIZE.
Accepts a positive number, a `(WIDTH . HEIGHT)' cons, or a plist containing
`:width' and `:height'."
  (cond
   ((and (numberp aspect-or-size) (> aspect-or-size 0))
    (float aspect-or-size))
   ((and (consp aspect-or-size)
         (numberp (car aspect-or-size))
         (numberp (cdr aspect-or-size))
         (> (car aspect-or-size) 0)
         (> (cdr aspect-or-size) 0))
    (/ (float (car aspect-or-size)) (float (cdr aspect-or-size))))
   ((and (listp aspect-or-size)
         (numberp (plist-get aspect-or-size :width))
         (numberp (plist-get aspect-or-size :height))
         (> (plist-get aspect-or-size :width) 0)
         (> (plist-get aspect-or-size :height) 0))
    (/ (float (plist-get aspect-or-size :width))
       (float (plist-get aspect-or-size :height))))
   (t (/ 16.0 9.0))))

(defun etaf-media-watch-fit-canvas (aspect-or-size stage-cols stage-rows cell-w cell-h)
  "Compute `(COLUMNS . ROWS)' fitting ASPECT-OR-SIZE in STAGE-COLS x STAGE-ROWS.
CELL-W and CELL-H are character cell pixel dimensions."
  (let* ((aspect (etaf-media-watch--aspect-ratio aspect-or-size))
         (cw (max 1 (or cell-w 8)))
         (lh (max 1 (or cell-h 16)))
         (scols (max 4 (or stage-cols 16)))
         (srows (max 1 (or stage-rows 9)))
         (avail-px (float (* scols cw)))
         (avail-py (float (* srows lh)))
         (fit-py (min avail-py (/ avail-px aspect)))
         (rows (max 1 (min srows (floor fit-py lh))))
         (fit-px (min avail-px (* rows lh aspect)))
         (cols (max 4 (min scols (round (/ fit-px cw))))))
    (cons cols rows)))

(defun etaf-media-watch--cinema-time-text (cols time-text dur-text &optional buffering)
  "Format responsive cinema/PiP time readout for COLS."
  (cond
   (buffering (if (< cols 44) "···" "··· 缓冲中"))
   ((>= cols 52) (format "%s / %s" time-text dur-text))
   ((>= cols 30) time-text)
   (t "")))

;;;; Safe Video Handle Access

(defun etaf-media-watch--active-handle (watch)
  "Return WATCH's active video handle (PiP handle when PiP is active)."
  (if (and (etaf-value (etaf-media-watch-pip-active-ref watch))
           (etaf-media-watch-pip-handle watch))
      (etaf-media-watch-pip-handle watch)
    (etaf-media-watch-handle watch)))

(defun etaf-media-watch--read-video-state (handle)
  "Read `etaf-video-state' for HANDLE, returning nil if not mounted."
  (when handle
    (condition-case _err
        (etaf-video-state handle)
      (user-error nil))))

(defun etaf-media-watch--call-video (watch fn &rest args)
  "Invoke video control FN on WATCH's active handle with ARGS if mounted."
  (when-let* ((h (etaf-media-watch--active-handle watch)))
    (condition-case _err
        (apply fn h args)
      (user-error nil))))

(defun etaf-media-watch--set-ref-if-changed (ref value)
  "Write VALUE to reactive REF only when it differs from current value."
  (unless (equal value (etaf-value ref))
    (etaf-set-value ref value)))

;;;; Construction, Refs & Snapshot

(defun etaf-media-watch--init-refs (watch speed volume audio)
  "Populate reactive refs on WATCH using initial SPEED, VOLUME, and AUDIO."
  (let* ((vol (max 0 (min 100 (round (or volume etaf-video-audio-volume 100)))))
         (spd (if (and (numberp speed) (> speed 0)) speed 1))
         (aud (and audio t)))
    (setf (etaf-media-watch-playing-ref watch) (etaf-ref nil :name "watch-playing")
          (etaf-media-watch-position-ref watch) (etaf-ref 0.0 :name "watch-position")
          (etaf-media-watch-duration-ref watch) (etaf-ref 0.0 :name "watch-duration")
          (etaf-media-watch-progress-ref watch) (etaf-ref 0.0 :name "watch-progress")
          (etaf-media-watch-speed-ref watch) (etaf-ref spd :name "watch-speed")
          (etaf-media-watch-volume-ref watch) (etaf-ref vol :name "watch-volume")
          (etaf-media-watch-audio-ref watch) (etaf-ref aud :name "watch-audio")
          (etaf-media-watch-muted-ref watch) (etaf-ref (not aud) :name "watch-muted")
          (etaf-media-watch-buffering-ref watch) (etaf-ref nil :name "watch-buffering")
          (etaf-media-watch-ended-ref watch) (etaf-ref nil :name "watch-ended")
          (etaf-media-watch-error-ref watch) (etaf-ref nil :name "watch-error")
          (etaf-media-watch-fullscreen-ref watch) (etaf-ref nil :name "watch-fullscreen")
          (etaf-media-watch-pip-active-ref watch) (etaf-ref nil :name "watch-pip-active"))))

(defun etaf-media-watch--start-timer (watch)
  "Start WATCH's 4Hz HUD timer when `:interval' is a positive number."
  (let ((iv (etaf-media-watch-interval watch)))
    (when (and (numberp iv) (> iv 0) (not (etaf-media-watch-disposed watch)))
      (when (timerp (etaf-media-watch-timer watch))
        (cancel-timer (etaf-media-watch-timer watch)))
      (setf (etaf-media-watch-timer watch)
            (run-at-time iv iv #'etaf-media-watch--timer-cb watch)))))

(defun etaf-media-watch--stop-timer (watch)
  "Cancel WATCH's 4Hz HUD timer if running."
  (when (timerp (etaf-media-watch-timer watch))
    (cancel-timer (etaf-media-watch-timer watch))
    (setf (etaf-media-watch-timer watch) nil)))

(defun etaf-media-watch--timer-cb (watch)
  "Timer entry point polling WATCH and auto-stopping on dead buffers."
  (let ((buf (etaf-media-watch-buffer watch)))
    (cond
     ((etaf-media-watch-disposed watch)
      (etaf-media-watch--stop-timer watch))
     ((and buf (not (buffer-live-p buf)))
      (etaf-media-watch-dispose watch))
     (t (etaf-media-watch-tick watch)))))

(cl-defun etaf-media-watch-create
    (&key handle pip-handle pip-id buffer
          (speeds etaf-media-watch--default-speeds)
          (speed 1) (volume etaf-video-audio-volume) (audio t)
          (interval etaf-media-watch--default-interval)
          (save-interval etaf-media-watch--default-save-interval)
          on-save-progress on-ended on-close on-tick
          on-fullscreen-change on-pip-open on-pip-close on-pip-return
          subtitle-fn status-fn
          pip-view-fn pip-title-fn pip-theme-fn
          (pip-size 'medium) (pip-corner 'bottom-right)
          (time-ref 'etaf-watch-time)
          (duration-ref 'etaf-watch-duration)
          (cinema-time-ref 'etaf-watch-cinema-time)
          (pip-time-ref 'etaf-watch-pip-time)
          (subtitle-ref 'etaf-watch-subtitle)
          (pip-subtitle-ref 'etaf-watch-pip-subtitle)
          (status-ref 'etaf-watch-status))
  "Create a reusable 4Hz retained-HUD video watch controller.
When called inside an active ETAF effect scope, automatically registers
`etaf-media-watch-dispose' on scope disposal."
  (let ((watch (etaf-media-watch--make
                :handle handle
                :pip-handle pip-handle
                :pip-id pip-id
                :buffer buffer
                :speeds (or speeds etaf-media-watch--default-speeds)
                :interval interval
                :save-interval (or save-interval etaf-media-watch--default-save-interval)
                :time-ref time-ref
                :duration-host-ref duration-ref
                :cinema-time-ref cinema-time-ref
                :pip-time-ref pip-time-ref
                :subtitle-ref subtitle-ref
                :pip-subtitle-ref pip-subtitle-ref
                :status-ref status-ref
                :on-save-progress on-save-progress
                :on-ended on-ended
                :on-close on-close
                :on-tick on-tick
                :on-fullscreen-change on-fullscreen-change
                :on-pip-open on-pip-open
                :on-pip-close on-pip-close
                :on-pip-return on-pip-return
                :subtitle-fn subtitle-fn
                :status-fn status-fn
                :pip-view-fn pip-view-fn
                :pip-title-fn pip-title-fn
                :pip-theme-fn pip-theme-fn
                :pip-size pip-size
                :pip-corner pip-corner
                :live-position 0.0
                :live-duration 0.0
                :time-text "00:00"
                :duration-text "00:00"
                :cinema-time-text "00:00 / 00:00"
                :pip-time-text "00:00 / 00:00"
                :subtitle-text ""
                :pip-subtitle-text ""
                :status-text "")))
    (etaf-media-watch--init-refs watch speed volume audio)
    (etaf-media-watch--start-timer watch)
    (when (etaf-current-effect-scope)
      (etaf-on-scope-dispose (lambda () (etaf-media-watch-dispose watch))))
    watch))

(defun etaf-media-watch-ref (watch key)
  "Return the reactive ETAF ref for KEY on WATCH."
  (pcase key
    (:playing (etaf-media-watch-playing-ref watch))
    (:position (etaf-media-watch-position-ref watch))
    (:duration (etaf-media-watch-duration-ref watch))
    (:progress (etaf-media-watch-progress-ref watch))
    (:speed (etaf-media-watch-speed-ref watch))
    (:volume (etaf-media-watch-volume-ref watch))
    (:audio (etaf-media-watch-audio-ref watch))
    (:muted (etaf-media-watch-muted-ref watch))
    (:buffering (etaf-media-watch-buffering-ref watch))
    (:ended (etaf-media-watch-ended-ref watch))
    (:error (etaf-media-watch-error-ref watch))
    (:fullscreen (etaf-media-watch-fullscreen-ref watch))
    (:pip-active (etaf-media-watch-pip-active-ref watch))
    (_ (error "Unknown etaf-media-watch ref key: %S" key))))

(defun etaf-media-watch-state (watch)
  "Return a detached plist snapshot of WATCH's current playback state."
  (list :playing (and (etaf-value (etaf-media-watch-playing-ref watch)) t)
        :position (or (etaf-media-watch-live-position watch) 0.0)
        :duration (or (etaf-media-watch-live-duration watch) 0.0)
        :progress (or (etaf-value (etaf-media-watch-progress-ref watch)) 0.0)
        :speed (etaf-value (etaf-media-watch-speed-ref watch))
        :volume (etaf-value (etaf-media-watch-volume-ref watch))
        :audio (and (etaf-value (etaf-media-watch-audio-ref watch)) t)
        :muted (and (etaf-value (etaf-media-watch-muted-ref watch)) t)
        :buffering (and (etaf-value (etaf-media-watch-buffering-ref watch)) t)
        :ended (and (etaf-value (etaf-media-watch-ended-ref watch)) t)
        :error (etaf-value (etaf-media-watch-error-ref watch))
        :fullscreen (etaf-value (etaf-media-watch-fullscreen-ref watch))
        :pip-active (and (etaf-value (etaf-media-watch-pip-active-ref watch)) t)
        :disposed (and (etaf-media-watch-disposed watch) t)))

;;;; Retained-Host HUD Publishing & 4Hz Tick

(defun etaf-media-watch--runtime-cols (runtime)
  "Return estimated viewport column count for mounted RUNTIME."
  (let* ((vp (etaf-runtime-viewport runtime))
         (cw (max 1 (or (car-safe (etaf-canvas-cell)) 8))))
    (max 24 (floor (or (car-safe vp) 960) cw))))

(defun etaf-media-watch--push-main-hud (watch pos dur buffering)
  "Push changed Retained-Host leaf text updates to WATCH's main buffer."
  (let* ((t-str (etaf-media--clock pos))
         (d-str (etaf-media--clock dur))
         (sub-fn (etaf-media-watch-subtitle-fn watch))
         (sub-str (or (and (functionp sub-fn) (funcall sub-fn pos)) ""))
         (st-fn (etaf-media-watch-status-fn watch))
         (st-str (or (and (functionp st-fn) (funcall st-fn watch pos dur buffering))
                     (if buffering "··· 缓冲中" "")))
         (buf (etaf-media-watch-buffer watch))
         (rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
         (updates nil))
    (when (and rt (etaf-runtime-mounted-p rt))
      (let* ((cols (etaf-media-watch--runtime-cols rt))
             (c-str (etaf-media-watch--cinema-time-text cols t-str d-str buffering)))
        (dolist (spec (list (list (etaf-media-watch-time-ref watch)
                                  t-str (etaf-media-watch-time-text watch))
                            (list (etaf-media-watch-duration-host-ref watch)
                                  d-str (etaf-media-watch-duration-text watch))
                            (list (etaf-media-watch-cinema-time-ref watch)
                                  c-str (etaf-media-watch-cinema-time-text watch))
                            (list (etaf-media-watch-subtitle-ref watch)
                                  sub-str (etaf-media-watch-subtitle-text watch))
                            (list (etaf-media-watch-status-ref watch)
                                  st-str (etaf-media-watch-status-text watch))))
          (when (and (car spec)
                     (not (equal (nth 1 spec) (nth 2 spec)))
                     (etaf-runtime-host-props-for rt (car spec)))
            (push (cons (car spec) (nth 1 spec)) updates)))
        (setf (etaf-media-watch-cinema-time-text watch) c-str)
        (when updates
          (etaf-runtime-update-host-contents rt (nreverse updates)))))
    (setf (etaf-media-watch-time-text watch) t-str
          (etaf-media-watch-duration-text watch) d-str
          (etaf-media-watch-subtitle-text watch) sub-str
          (etaf-media-watch-status-text watch) st-str)))

(defun etaf-media-watch--push-pip-hud (watch buffering)
  "Push changed Retained-Host leaf text updates to WATCH's active PiP buffer."
  (when-let* ((pid (etaf-media-watch-pip-id watch))
              (pbuf (etaf-pip-buffer pid))
              ((buffer-live-p pbuf))
              (prt (etaf-runtime-for-buffer pbuf))
              ((etaf-runtime-mounted-p prt)))
    (let* ((bounds (etaf-pip-bounds pid))
           (pcols (or (plist-get bounds :cols) 58))
           (p-time (etaf-media-watch--cinema-time-text
                    pcols
                    (etaf-media-watch-time-text watch)
                    (etaf-media-watch-duration-text watch)
                    buffering))
           (sub (etaf-media-watch-subtitle-text watch))
           (p-sub (if (string-empty-p sub) "" (concat "CC  " sub)))
           (updates nil))
      (when (and (etaf-media-watch-pip-time-ref watch)
                 (not (equal p-time (etaf-media-watch-pip-time-text watch)))
                 (etaf-runtime-host-props-for prt (etaf-media-watch-pip-time-ref watch)))
        (push (cons (etaf-media-watch-pip-time-ref watch) p-time) updates))
      (when (and (etaf-media-watch-pip-subtitle-ref watch)
                 (not (equal p-sub (etaf-media-watch-pip-subtitle-text watch)))
                 (etaf-runtime-host-props-for prt (etaf-media-watch-pip-subtitle-ref watch)))
        (push (cons (etaf-media-watch-pip-subtitle-ref watch) p-sub) updates))
      (setf (etaf-media-watch-pip-time-text watch) p-time
            (etaf-media-watch-pip-subtitle-text watch) p-sub)
      (when updates
        (etaf-runtime-update-host-contents prt (nreverse updates))))))

(defun etaf-media-watch--update-progress (watch pos dur)
  "Sync WATCH's progress percentage ref when not actively scrubbing."
  (unless (etaf-media-watch-scrubbing watch)
    (let* ((pct (if (> dur 0)
                    (max 0.0 (min 100.0 (* 100.0 (/ (float pos) dur))))
                  0.0))
           (cur (etaf-value (etaf-media-watch-progress-ref watch))))
      (when (or (not (numberp cur))
                (>= (abs (- pct cur)) 0.15)
                (and (= pct 0.0) (/= cur 0.0))
                (and (= pct 100.0) (/= cur 100.0)))
        (etaf-set-value (etaf-media-watch-progress-ref watch) pct)))))

(defun etaf-media-watch--maybe-save-progress (watch &optional force)
  "Invoke WATCH's `:on-save-progress' hook when FORCE or save interval elapsed."
  (when-let* ((cb (etaf-media-watch-on-save-progress watch))
              ((functionp cb)))
    (let* ((now (float-time))
           (last (etaf-media-watch-last-saved-at watch))
           (iv (or (etaf-media-watch-save-interval watch)
                   etaf-media-watch--default-save-interval)))
      (when (or force (null last) (>= (- now last) iv))
        (setf (etaf-media-watch-last-saved-at watch) now)
        (funcall cb watch
                 (or (etaf-media-watch-live-position watch) 0.0)
                 (or (etaf-media-watch-live-duration watch) 0.0))))))

(defun etaf-media-watch-tick (watch)
  "Run one 4Hz telemetry poll, Retained-Host HUD push, and hook dispatch."
  (unless (etaf-media-watch-disposed watch)
    (let* ((state (etaf-media-watch--read-video-state
                   (etaf-media-watch--active-handle watch))))
      (when state
        (let* ((playing (and (plist-get state :playing) t))
               (pos (float (or (plist-get state :position)
                               (etaf-media-watch-live-position watch) 0.0)))
               (sdur (plist-get state :duration))
               (dur (float (if (and (numberp sdur) (> sdur 0))
                               sdur
                             (or (etaf-media-watch-live-duration watch) 0.0))))
               (buffering (and (plist-get state :buffering) t))
               (ended (and (plist-get state :ended) t))
               (err (plist-get state :error)))
          (setf (etaf-media-watch-live-position watch) pos
                (etaf-media-watch-live-duration watch) dur)
          (etaf-media-watch--set-ref-if-changed
           (etaf-media-watch-playing-ref watch) playing)
          (etaf-media-watch--set-ref-if-changed
           (etaf-media-watch-buffering-ref watch) buffering)
          (etaf-media-watch--set-ref-if-changed
           (etaf-media-watch-ended-ref watch) ended)
          (etaf-media-watch--set-ref-if-changed
           (etaf-media-watch-error-ref watch) err)
          (etaf-media-watch--update-progress watch pos dur)
          (etaf-media-watch--push-main-hud watch pos dur buffering)
          (etaf-media-watch--push-pip-hud watch buffering)
          (when playing
            (etaf-media-watch--maybe-save-progress watch nil))
          (if (and ended (not err))
              (unless (etaf-media-watch-ended-seen watch)
                (setf (etaf-media-watch-ended-seen watch) t)
                (etaf-media-watch--maybe-save-progress watch t)
                (when-let* ((cb (etaf-media-watch-on-ended watch))
                            ((functionp cb)))
                  (funcall cb watch)))
            (setf (etaf-media-watch-ended-seen watch) nil))))
      (when-let* ((tick-cb (etaf-media-watch-on-tick watch))
                  ((functionp tick-cb)))
        (funcall tick-cb watch state))))
  watch)

;;;; Transport Actions

(defun etaf-media-watch-play-pause (watch)
  "Toggle playback on WATCH and return the updated playing boolean."
  (let* ((handle (etaf-media-watch--active-handle watch))
         (before (and (etaf-value (etaf-media-watch-playing-ref watch)) t)))
    (etaf-media-watch--call-video watch #'etaf-video-toggle-playback)
    (let* ((st (etaf-media-watch--read-video-state handle))
           (next (if st (and (plist-get st :playing) t) (not before))))
      (etaf-media-watch--set-ref-if-changed
       (etaf-media-watch-playing-ref watch) next)
      (unless next
        (etaf-media-watch--maybe-save-progress watch t))
      next)))

(defun etaf-media-watch-seek (watch seconds &optional relative)
  "Seek WATCH to SECONDS, or by delta SECONDS when RELATIVE is non-nil.
Clamps to `[0, duration]' when duration is known and returns target seconds."
  (let* ((base (or (etaf-media-watch-live-position watch)
                   (etaf-value (etaf-media-watch-position-ref watch))
                   0.0))
         (dur (or (etaf-media-watch-live-duration watch) 0.0))
         (raw (float (if relative (+ base seconds) seconds)))
         (target (max 0.0 (if (> dur 0.0) (min raw dur) raw))))
    (setf (etaf-media-watch-live-position watch) target)
    (etaf-media-watch--set-ref-if-changed
     (etaf-media-watch-position-ref watch) target)
    (etaf-media-watch--call-video watch #'etaf-video-seek target)
    (etaf-media-watch--update-progress watch target dur)
    (etaf-media-watch--push-main-hud
     watch target dur (etaf-value (etaf-media-watch-buffering-ref watch)))
    (etaf-media-watch--push-pip-hud
     watch (etaf-value (etaf-media-watch-buffering-ref watch)))
    target))

(defun etaf-media-watch--resolve-speed (watch speed)
  "Resolve numeric or symbolic SPEED (`cycle', `up', `down', `reset') for WATCH."
  (let* ((ladder (or (etaf-media-watch-speeds watch)
                     etaf-media-watch--default-speeds))
         (cur (or (etaf-value (etaf-media-watch-speed-ref watch)) 1)))
    (pcase speed
      ('reset 1)
      ('cycle (or (cl-find-if (lambda (s) (> s cur)) ladder) (car ladder)))
      ('up (or (cl-find-if (lambda (s) (> s cur)) ladder) (car (last ladder))))
      ('down (or (car (last (cl-remove-if (lambda (s) (>= s cur)) ladder)))
                 (car ladder)))
      ((pred numberp)
       (unless (> speed 0)
         (user-error "Playback speed must be positive: %S" speed))
       speed)
      (_ (user-error "Unsupported playback speed: %S" speed)))))

(defun etaf-media-watch-set-speed (watch speed)
  "Set playback rate of WATCH to SPEED (number or `cycle'/`up'/`down'/`reset')."
  (let ((next (etaf-media-watch--resolve-speed watch speed)))
    (etaf-media-watch--set-ref-if-changed (etaf-media-watch-speed-ref watch) next)
    (etaf-media-watch--call-video watch #'etaf-video-set-speed next)
    next))

(defun etaf-media-watch-set-volume (watch volume &optional relative)
  "Set WATCH audio volume (0..100), adding VOLUME when RELATIVE is non-nil."
  (let* ((cur (or (etaf-value (etaf-media-watch-volume-ref watch)) 100))
         (raw (if relative (+ cur volume) volume))
         (clamped (max 0 (min 100 (round raw)))))
    (etaf-media-watch--set-ref-if-changed
     (etaf-media-watch-volume-ref watch) clamped)
    (when (and (> clamped 0) (etaf-value (etaf-media-watch-muted-ref watch)))
      (etaf-media-watch--set-ref-if-changed (etaf-media-watch-muted-ref watch) nil)
      (etaf-media-watch--set-ref-if-changed (etaf-media-watch-audio-ref watch) t)
      (etaf-media-watch--call-video watch #'etaf-video-set-audio t))
    (etaf-media-watch--call-video watch #'etaf-video-set-volume clamped)
    clamped))

(defun etaf-media-watch-toggle-mute (watch)
  "Toggle audio mute on WATCH and return non-nil when muted."
  (let ((muted (not (etaf-value (etaf-media-watch-muted-ref watch)))))
    (etaf-media-watch--set-ref-if-changed (etaf-media-watch-muted-ref watch) muted)
    (etaf-media-watch--set-ref-if-changed
     (etaf-media-watch-audio-ref watch) (not muted))
    (etaf-media-watch--call-video watch #'etaf-video-set-audio (not muted))
    muted))

;;;; Fullscreen, PiP & Disposal

(defun etaf-media-watch-toggle-fullscreen (watch &optional mode)
  "Toggle fullscreen MODE (`window', `frame', or `exit') for WATCH."
  (let* ((target (or mode 'window))
         (buf (etaf-media-watch-buffer watch))
         (cb (etaf-media-watch-on-fullscreen-change watch))
         (notify (lambda (m)
                   (etaf-media-watch--set-ref-if-changed
                    (etaf-media-watch-fullscreen-ref watch) m)
                   (when (functionp cb) (funcall cb m)))))
    (cond
     ((eq target 'exit)
      (when (and buf (buffer-live-p buf))
        (etaf-fullscreen-exit buf))
      (funcall notify nil)
      nil)
     ((and buf (buffer-live-p buf))
      (etaf-fullscreen-toggle target buf :hide-mode-line t :on-change notify))
     (t
      (let* ((cur (etaf-value (etaf-media-watch-fullscreen-ref watch)))
             (next (if (eq cur target) nil target)))
        (funcall notify next)
        next)))))

(defun etaf-media-watch--pip-handle-close (watch)
  "Internal PiP close handler saving progress and notifying WATCH."
  (etaf-media-watch--maybe-save-progress watch t)
  (etaf-media-watch--set-ref-if-changed
   (etaf-media-watch-pip-active-ref watch) nil)
  (when-let* ((cb (etaf-media-watch-on-pip-close watch))
              ((functionp cb)))
    (funcall cb watch)))

(defun etaf-media-watch--pip-close-now (watch &optional restore-focus)
  "Close WATCH's PiP window when active."
  (let ((pid (etaf-media-watch-pip-id watch)))
    (if (and pid (etaf-pip-active-p pid))
        (etaf-pip-close pid restore-focus)
      (when (etaf-value (etaf-media-watch-pip-active-ref watch))
        (etaf-media-watch--pip-handle-close watch))))
  nil)

(defun etaf-media-watch--pip-open-now (watch)
  "Open WATCH's floating Picture-in-Picture window via `etaf-pip-open'."
  (let ((pid (etaf-media-watch-pip-id watch))
        (view-fn (etaf-media-watch-pip-view-fn watch)))
    (unless (and pid (functionp view-fn))
      (user-error "Watch PiP requires :pip-id and :pip-view-fn"))
    (etaf-media-watch-toggle-fullscreen watch 'exit)
    (etaf-media-watch--set-ref-if-changed
     (etaf-media-watch-pip-active-ref watch) t)
    (when-let* ((buf (etaf-media-watch-buffer watch))
                ((buffer-live-p buf))
                (rt (etaf-runtime-for-buffer buf))
                ((etaf-runtime-mounted-p rt)))
      (etaf-runtime-flush rt))
    (etaf-pip-open
     pid (funcall view-fn watch)
     :title (etaf-media-watch-pip-title-fn watch)
     :size (or (etaf-media-watch-pip-size watch) 'medium)
     :corner (or (etaf-media-watch-pip-corner watch) 'bottom-right)
     :theme (etaf-media-watch-pip-theme-fn watch)
     :on-return (lambda ()
                  (etaf-media-watch-toggle-pip watch 'return))
     :on-close (lambda ()
                 (etaf-media-watch--pip-handle-close watch))
     :on-size-change (lambda (sz) (setf (etaf-media-watch-pip-size watch) sz))
     :on-corner-change (lambda (cr) (setf (etaf-media-watch-pip-corner watch) cr)))
    (when-let* ((cb (etaf-media-watch-on-pip-open watch))
                ((functionp cb)))
      (funcall cb watch))
    t))

(defun etaf-media-watch-toggle-pip (watch &optional action)
  "Toggle floating Picture-in-Picture on WATCH.
Optional ACTION is nil (toggle), `open', `close', or `return'."
  (let* ((pid (etaf-media-watch-pip-id watch))
         (active (or (and pid (etaf-pip-active-p pid))
                     (etaf-value (etaf-media-watch-pip-active-ref watch)))))
    (pcase action
      ('close (etaf-media-watch--pip-close-now watch t))
      ('return
       (etaf-media-watch--pip-close-now watch t)
       (when-let* ((cb (etaf-media-watch-on-pip-return watch))
                   ((functionp cb)))
         (funcall cb watch))
       nil)
      ('open (if active t (etaf-media-watch--pip-open-now watch)))
      (_ (if active
             (etaf-media-watch-toggle-pip watch 'return)
           (etaf-media-watch--pip-open-now watch))))))

(defun etaf-media-watch-dispose (watch)
  "Dispose WATCH idempotently: stop 4Hz timer, exit fullscreen/PiP, save."
  (unless (etaf-media-watch-disposed watch)
    (setf (etaf-media-watch-disposed watch) t)
    (etaf-media-watch--stop-timer watch)
    (etaf-media-watch--maybe-save-progress watch t)
    (when (etaf-value (etaf-media-watch-fullscreen-ref watch))
      (let ((buf (etaf-media-watch-buffer watch)))
        (when (and buf (buffer-live-p buf))
          (etaf-fullscreen-exit buf)))
      (etaf-media-watch--set-ref-if-changed
       (etaf-media-watch-fullscreen-ref watch) nil))
    (when (or (etaf-value (etaf-media-watch-pip-active-ref watch))
              (and (etaf-media-watch-pip-id watch)
                   (etaf-pip-active-p (etaf-media-watch-pip-id watch))))
      (etaf-media-watch--pip-close-now watch nil))
    (when-let* ((cb (etaf-media-watch-on-close watch))
                ((functionp cb)))
      (funcall cb watch)))
  nil)

;;;; Canonical Watch Transport Keymap

(defun etaf-media-watch--merge-keys (defaults extra)
  "Merge EXTRA key specs over DEFAULTS, replacing entries with matching keys."
  (let ((override-keys (mapcar #'car extra)))
    (append
     (cl-remove-if (lambda (entry) (member (car entry) override-keys)) defaults)
     extra)))

(cl-defun etaf-media-watch-keys
    (watch &key extra (seek-step 10) (volume-step 10)
           on-prev on-next on-cc on-close)
  "Return canonical ETAF `:keys' bindings driving WATCH transport controls.
EXTRA is an optional list of `(KEY FN DESC)' specs overriding defaults."
  (let* ((play-fn (lambda () (etaf-media-watch-play-pause watch)))
         (vol-up (lambda () (etaf-media-watch-set-volume watch volume-step t)))
         (vol-dn (lambda () (etaf-media-watch-set-volume watch (- volume-step) t)))
         (mute-fn (lambda () (etaf-media-watch-toggle-mute watch)))
         (base
          (delq
           nil
           (list
            (list "SPC" play-fn "播放 / 暂停")
            (list "k" play-fn "播放 / 暂停")
            (list "j" (lambda () (etaf-media-watch-seek watch (- seek-step) t))
                  (format "快退 %d 秒" seek-step))
            (list "l" (lambda () (etaf-media-watch-seek watch seek-step t))
                  (format "快进 %d 秒" seek-step))
            (list "[" vol-dn "降低音量")
            (list "]" vol-up "提高音量")
            (list "m" mute-fn "静音 / 取消静音")
            (list "+" (lambda () (etaf-media-watch-set-speed watch 'up)) "提高倍速")
            (list "=" (lambda () (etaf-media-watch-set-speed watch 'up)) "提高倍速")
            (list "-" (lambda () (etaf-media-watch-set-speed watch 'down)) "降低倍速")
            (list "." (lambda () (etaf-media-watch-set-speed watch 'cycle)) "切换倍速")
            (list "f" (lambda () (etaf-media-watch-toggle-fullscreen watch 'window))
                  "窗口全屏")
            (list "F" (lambda () (etaf-media-watch-toggle-fullscreen watch 'frame))
                  "系统真全屏")
            (when (etaf-media-watch-pip-id watch)
              (list "v" (lambda () (etaf-media-watch-toggle-pip watch)) "画中画"))
            (when (functionp on-prev) (list "P" on-prev "上一条"))
            (when (functionp on-prev) (list "<" on-prev "上一条"))
            (when (functionp on-next) (list "N" on-next "下一条"))
            (when (functionp on-next) (list ">" on-next "下一条"))
            (when (functionp on-cc) (list "c" on-cc "开关字幕"))
            (when (functionp on-close) (list "q" on-close "关闭播放器"))))))
    (if extra (etaf-media-watch--merge-keys base extra) base)))

(provide 'etaf-media-workbench)
;;; etaf-media-workbench.el ends here
