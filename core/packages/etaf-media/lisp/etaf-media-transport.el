;;; etaf-media-transport.el --- Headless media transport controller -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared headless media transport controller owning reactive playback refs,
;; `etaf-scoped-timer'-managed 4Hz polling, standalone `etaf-media-audio'
;; lifecycle, and narrow `user-error'-guarded handle commands for
;; `etaf-media-card' (video & audio sub-components) and `etaf-media-viewer'.
;; Zero `:render' `setcar' side channels and zero idle timers when paused.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-audio)
(require 'etaf-media-animation)
(require 'etaf-media-video)
(require 'etaf-media-viewer-theme)

(defconst etaf-media-transport--default-interval 0.25
  "Default 4Hz telemetry polling interval in seconds.")

(cl-defstruct (etaf-media-transport
               (:constructor etaf-media-transport--make))
  "Headless transport state shared by media cards and `etaf-media-viewer'."
  scope buffer interval timer disposed
  playing-ref paused-ref buffering-ref
  position-ref duration-ref speed-ref audio-ref volume-ref
  anim-frame-ref anim-count-ref
  progress-ref clock-ref anim-counter-ref anim-progress-ref
  duration-fn need-poll-fn poll-fn
  audio-player ended-seen ended-src)

(defun etaf-media-transport--set-if-changed (ref val)
  "Update reactive REF to VAL only when `(equal val (etaf-value ref))' is nil."
  (unless (equal val (etaf-value ref))
    (etaf-set-value ref val)))

(defun etaf-media-transport--effective-duration (tr)
  "Return positive total duration seconds for TR from ref or `duration-fn'."
  (let* ((d-ref (float (or (etaf-value (etaf-media-transport-duration-ref tr)) 0.0)))
         (fn (etaf-media-transport-duration-fn tr))
         (d-ext (float (or (and (functionp fn) (funcall fn)) 0.0))))
    (max d-ref d-ext)))

(defun etaf-media-transport--stop-timer (tr)
  "Cancel TR's polling timer immediately if active."
  (when-let* ((tm (etaf-media-transport-timer tr)))
    (setf (etaf-media-transport-timer tr) nil)
    (when (timerp tm)
      (cancel-timer tm))))

(defun etaf-media-transport--live-p (tr)
  "Return non-nil when TR is not disposed and its host buffer is live."
  (and (not (etaf-media-transport-disposed tr))
       (let ((buf (etaf-media-transport-buffer tr)))
         (or (null buf) (buffer-live-p buf)))))

(defun etaf-media-transport--tick (tr)
  "Execute one scheduled 4Hz poll on TR, stopping automatically if dead."
  (if (not (etaf-media-transport--live-p tr))
      (etaf-media-transport--stop-timer tr)
    (when-let* ((fn (etaf-media-transport-poll-fn tr))
                ((functionp fn)))
      (funcall fn tr))
    (etaf-media-transport--sync-timer tr)))

(defun etaf-media-transport--sync-timer (tr)
  "Start or cancel TR's `etaf-scoped-timer' according to `need-poll-fn'."
  (let* ((pred (etaf-media-transport-need-poll-fn tr))
         (need (and (etaf-media-transport--live-p tr)
                    (functionp pred)
                    (funcall pred tr)))
         (cur (etaf-media-transport-timer tr)))
    (cond
     ((and need (not (timerp cur)))
      (let* ((iv (or (etaf-media-transport-interval tr)
                     etaf-media-transport--default-interval))
             (scope (etaf-media-transport-scope tr))
             (spawn (lambda ()
                      (etaf-scoped-timer iv iv #'etaf-media-transport--tick tr))))
        (setf (etaf-media-transport-timer tr)
              (if scope (etaf-scope-run scope spawn) (funcall spawn)))))
     ((and (not need) cur)
      (etaf-media-transport--stop-timer tr)))))

(defun etaf-media-transport--dispose (tr)
  "Dispose TR idempotently: cancel its timer and destroy any audio player."
  (unless (etaf-media-transport-disposed tr)
    (setf (etaf-media-transport-disposed tr) t)
    (etaf-media-transport--stop-timer tr)
    (etaf-media-transport--audio-stop tr t)))

(cl-defun etaf-media-transport--create
    (&key buffer (interval etaf-media-transport--default-interval)
          (playing nil) (position 0.0) (duration 0.0)
          (speed 1) (audio t) (volume 100)
          buffering-clock-p duration-fn need-poll-fn poll-fn)
  "Create a scoped headless media transport controller.
Automatically registers disposal when created inside an active effect scope."
  (let* ((scope (etaf-current-effect-scope))
         (playing-ref (etaf-ref (and playing t) :name "media-tr-playing"))
         (paused-ref (etaf-ref nil :name "media-tr-paused"))
         (buf-ref (etaf-ref nil :name "media-tr-buffering"))
         (pos-ref (etaf-ref (float (or position 0.0)) :name "media-tr-pos"))
         (dur-ref (etaf-ref (float (or duration 0.0)) :name "media-tr-dur"))
         (spd-ref (etaf-ref (or speed 1) :name "media-tr-speed"))
         (aud-ref (etaf-ref (and audio t) :name "media-tr-audio"))
         (vol-ref (etaf-ref (max 0 (min 100 (round (or volume 100))))
                            :name "media-tr-vol"))
         (aframe-ref (etaf-ref 0 :name "media-tr-anim-frame"))
         (acount-ref (etaf-ref 1 :name "media-tr-anim-count"))
         (tr (etaf-media-transport--make
              :scope scope :buffer buffer :interval interval
              :playing-ref playing-ref :paused-ref paused-ref
              :buffering-ref buf-ref :position-ref pos-ref
              :duration-ref dur-ref :speed-ref spd-ref
              :audio-ref aud-ref :volume-ref vol-ref
              :anim-frame-ref aframe-ref :anim-count-ref acount-ref
              :duration-fn duration-fn
              :need-poll-fn need-poll-fn
              :poll-fn poll-fn)))
    (setf (etaf-media-transport-progress-ref tr)
          (etaf-computed
           (lambda ()
             (let ((tot (etaf-media-transport--effective-duration tr)))
               (if (> tot 0.0)
                   (min 100.0 (* 100.0 (/ (float (or (etaf-value pos-ref) 0.0)) tot)))
                 0.0))))
          (etaf-media-transport-clock-ref tr)
          (etaf-computed
           (lambda ()
             (let ((pos (float (or (etaf-value pos-ref) 0.0)))
                   (tot (etaf-media-transport--effective-duration tr)))
               (if (and buffering-clock-p (etaf-value buf-ref) (<= pos 0.05))
                   "缓冲中…"
                 (format "%s / %s"
                         (etaf-media--clock pos)
                         (etaf-media--clock tot))))))
          (etaf-media-transport-anim-counter-ref tr)
          (etaf-computed
           (lambda ()
             (format "%d / %d"
                     (1+ (etaf-value aframe-ref))
                     (max 1 (etaf-value acount-ref)))))
          (etaf-media-transport-anim-progress-ref tr)
          (etaf-computed
           (lambda ()
             (let ((tot (max 1 (etaf-value acount-ref))))
               (if (> tot 1)
                   (min 100.0 (* 100.0 (/ (float (1+ (etaf-value aframe-ref))) tot)))
                 100.0)))))
    (when scope
      (etaf-on-scope-dispose (lambda () (etaf-media-transport--dispose tr))))
    tr))

;;;; Kind Pollers & Narrow Handle Commands

(defun etaf-media-transport--call (handle fn &rest args)
  "Invoke video/animation control FN on HANDLE with ARGS under narrow guard."
  (when handle
    (condition-case nil
        (progn (apply fn handle args) t)
      (user-error nil))))

(defun etaf-media-transport--check-eof (tr src ended-p on-ended)
  "Fire ON-ENDED at most once per natural EOF for SRC on TR."
  (unless (equal src (etaf-media-transport-ended-src tr))
    (setf (etaf-media-transport-ended-src tr) src
          (etaf-media-transport-ended-seen tr) nil))
  (if ended-p
      (unless (etaf-media-transport-ended-seen tr)
        (setf (etaf-media-transport-ended-seen tr) t)
        (when (functionp on-ended)
          (funcall on-ended)))
    (setf (etaf-media-transport-ended-seen tr) nil)))

(defun etaf-media-transport--poll-video (tr handle &optional src on-ended)
  "Poll mounted `etaf-video' HANDLE into TR's reactive refs."
  (when-let* ((st (etaf-media--safe-call #'etaf-video-state handle)))
    (let* ((pos (float (or (plist-get st :position) 0.0)))
           (dur (plist-get st :duration))
           (playing (and (plist-get st :playing) t))
           (ended (and (plist-get st :ended) t))
           (buf (or (and (plist-get st :buffering) t)
                    (and playing (<= pos 0.05)
                         (zerop (or (plist-get st :presented) 0)))))
           (paused (or (not playing) ended)))
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-playing-ref tr) playing)
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-position-ref tr) pos)
      (when (and (numberp dur) (> dur 0))
        (etaf-media-transport--set-if-changed
         (etaf-media-transport-duration-ref tr) (float dur)))
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-buffering-ref tr) buf)
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-paused-ref tr) paused)
      (etaf-media-transport--check-eof tr src ended on-ended))))

(defun etaf-media-transport--poll-animation (tr handle &optional src on-ended)
  "Poll mounted `etaf-animated-image' HANDLE into TR's reactive refs."
  (when-let* ((st (etaf-media--safe-call #'etaf-animated-image-state handle)))
    (let ((playing (and (plist-get st :playing) t))
          (frame (or (plist-get st :frame) 0))
          (count (max 1 (or (plist-get st :frame-count) 1)))
          (ended (and (plist-get st :ended) t)))
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-playing-ref tr) playing)
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-anim-frame-ref tr) frame)
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-anim-count-ref tr) count)
      (etaf-media-transport--check-eof tr src ended on-ended))))

(defun etaf-media-transport--poll-audio (tr)
  "Poll TR's standalone `etaf-media-audio' player into reactive refs."
  (when-let* ((plr (etaf-media-transport-audio-player tr))
              (st (etaf-media-audio--poll plr)))
    (let ((pos (float (or (plist-get st :position) 0.0)))
          (dur (float (or (plist-get st :duration) 0.0)))
          (pl (and (plist-get st :playing) t)))
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-position-ref tr) pos)
      (when (> dur 0.0)
        (etaf-media-transport--set-if-changed
         (etaf-media-transport-duration-ref tr) dur))
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-playing-ref tr) pl))))

;;;; Standalone Audio Lifecycle on Transport

(defun etaf-media-transport--audio-stop (tr &optional silent)
  "Destroy TR's standalone audio player and optionally reset `playing-ref'."
  (let ((plr (etaf-media-transport-audio-player tr)))
    (setf (etaf-media-transport-audio-player tr) nil)
    (when plr
      (etaf-media-audio--destroy plr)))
  (unless silent
    (when (etaf-media-transport--live-p tr)
      (etaf-media-transport--set-if-changed
       (etaf-media-transport-playing-ref tr) nil))
    (etaf-media-transport--sync-timer tr)))

(cl-defun etaf-media-transport--audio-start
    (tr src &key (at 0.0) loop reuse-player reset-pos-on-end on-ended)
  "Start or reuse standalone audio for SRC on TR at AT seconds."
  (let* ((spd (etaf-value (etaf-media-transport-speed-ref tr)))
         (vol (etaf-value (etaf-media-transport-volume-ref tr)))
         (muted (not (etaf-value (etaf-media-transport-audio-ref tr))))
         (dur (etaf-media-transport--effective-duration tr))
         (cur-plr (etaf-media-transport-audio-player tr))
         (on-eof
          (lambda (ended-obj)
            (when (and (etaf-media-transport--live-p tr)
                       (eq ended-obj (etaf-media-transport-audio-player tr)))
              (etaf-set-value (etaf-media-transport-playing-ref tr) nil)
              (if reset-pos-on-end
                  (etaf-set-value (etaf-media-transport-position-ref tr) 0.0)
                (let ((tot (etaf-media-transport--effective-duration tr)))
                  (when (> tot 0.0)
                    (etaf-set-value (etaf-media-transport-position-ref tr) tot))))
              (etaf-media-transport--sync-timer tr)
              (when (functionp on-ended) (funcall on-ended)))))
         (on-stopped
          (lambda (stopped-obj)
            (when (eq stopped-obj (etaf-media-transport-audio-player tr))
              (setf (etaf-media-transport-audio-player tr) nil)
              (when (etaf-media-transport--live-p tr)
                (etaf-set-value (etaf-media-transport-playing-ref tr) nil))
              (etaf-media-transport--sync-timer tr))))
         (ok nil))
    (cond
     ((and reuse-player cur-plr (equal src (etaf-media-audio--player-src cur-plr)))
      (etaf-media-audio--set-duration cur-plr dur)
      (etaf-media-audio--set-mute cur-plr muted)
      (etaf-media-audio--set-loop cur-plr loop)
      (etaf-media-audio--seek cur-plr (float at))
      (setq ok (etaf-media-audio--set-playing cur-plr t)))
     ((and reuse-player cur-plr)
      (setq ok (etaf-media-audio--load
                cur-plr src :start (float at) :playing t :duration dur
                :volume vol :muted muted :speed spd :on-ended on-eof)))
     (t
      (etaf-media-transport--audio-stop tr t)
      (let ((plr (etaf-media-audio--create
                  src :start (float at) :speed spd :volume vol :muted muted
                  :loop loop :duration dur :playing t
                  :on-ended on-eof :on-stopped on-stopped)))
        (setf (etaf-media-transport-audio-player tr) plr
              ok (and plr t)))))
    (when ok
      (etaf-set-value (etaf-media-transport-position-ref tr) (float at))
      (etaf-set-value (etaf-media-transport-playing-ref tr) t)
      (etaf-media-transport--sync-timer tr))
    ok))

(cl-defun etaf-media-transport--audio-toggle
    (tr src &key loop kill-on-pause reset-pos-on-end on-ended)
  "Toggle standalone audio playback for SRC on TR."
  (let ((playing-p (etaf-value (etaf-media-transport-playing-ref tr)))
        (plr (etaf-media-transport-audio-player tr)))
    (if (and playing-p plr)
        (progn
          (when-let* ((st (etaf-media-audio--poll plr)))
            (etaf-set-value (etaf-media-transport-position-ref tr)
                            (float (or (plist-get st :position) 0.0))))
          (etaf-media-audio--set-playing plr nil)
          (etaf-set-value (etaf-media-transport-playing-ref tr) nil)
          (etaf-media-transport--sync-timer tr))
      (if (and plr (not kill-on-pause)
               (equal src (etaf-media-audio--player-src plr)))
          (progn
            (etaf-media-audio--set-playing plr t)
            (etaf-set-value (etaf-media-transport-playing-ref tr) t)
            (etaf-media-transport--sync-timer tr))
        (let* ((cur (float (or (etaf-value (etaf-media-transport-position-ref tr)) 0.0)))
               (tot (etaf-media-transport--effective-duration tr))
               (at (if (and (> tot 0.0) (>= cur (- tot 0.25))) 0.0 cur)))
          (etaf-media-transport--audio-start
           tr src :at at :loop loop :reuse-player t
           :reset-pos-on-end reset-pos-on-end :on-ended on-ended))))))

(defun etaf-media-transport--audio-seek (tr seconds)
  "Seek TR's audio position (and active player if any) to SECONDS."
  (let* ((tot (etaf-media-transport--effective-duration tr))
         (clamped (max 0.0 (if (> tot 0.0) (min (float seconds) tot) (float seconds)))))
    (etaf-set-value (etaf-media-transport-position-ref tr) clamped)
    (when-let* ((plr (etaf-media-transport-audio-player tr)))
      (etaf-media-audio--seek plr clamped))
    clamped))

(provide 'etaf-media-transport)
;;; etaf-media-transport.el ends here
