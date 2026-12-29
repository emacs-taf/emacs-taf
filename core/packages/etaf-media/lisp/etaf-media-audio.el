;;; etaf-media-audio.el --- Audio sidecar for native video -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; ffplay plays a source's audio track as a sidecar: no video window, auto
;; exit at the end of the stream, started at a position and rate.  A playback
;; session owns at most one sidecar process.  Sources that report no audio
;; stream, the built-in demo and a missing ffplay all stay silent.  A source
;; with a separate `:audio-url' plays that stream instead of the video
;; stream, carrying the same `:headers' and `:proxy' as the video decoder.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-media-source)

(declare-function etaf-video-mpv-available-p "etaf-media-mpv" ())
(declare-function etaf-video-mpv--native-create "etaf-media-mpv" (&optional options))
(declare-function etaf-video-mpv--native-destroy "etaf-media-mpv" (handle))
(declare-function etaf-video-mpv--native-command "etaf-media-mpv" (handle args))
(declare-function etaf-video-mpv--native-set-property "etaf-media-mpv" (handle name value))
(declare-function etaf-video-mpv--native-get-property "etaf-media-mpv" (handle name &optional type))
(declare-function etaf-video-mpv--native-poll-events "etaf-media-mpv" (handle))

(defvar etaf-video-ffplay-program "ffplay"
  "Name or absolute path of the ffplay executable used for audio.
Part of the ffmpeg installation.")

(defvar etaf-video-audio nil
  "Whether new playback sessions play their source's audio by default.
A session's `:audio' argument overrides it.")

(defvar etaf-video-audio-volume 100
  "Default audio volume for new sessions, from 0 to 100.")

(defun etaf-video--audio-available-p ()
  "Return non-nil when an ffplay executable can be found."
  (and (executable-find etaf-video-ffplay-program) t))

(defun etaf-video--atempo-filter (speed)
  "Build an ffmpeg `atempo' filter chain for positive playback SPEED."
  (let ((s (float speed))
        (parts nil))
    (while (< s 0.5)
      (push "atempo=0.5" parts)
      (setq s (* s 2.0)))
    (while (> s 2.0)
      (push "atempo=2.0" parts)
      (setq s (/ s 2.0)))
    (push (format "atempo=%g" s) parts)
    (mapconcat #'identity (nreverse parts) ",")))

(defun etaf-video--audio-arguments (spec position speed volume)
  "Return ffplay arguments for SPEC at POSITION, SPEED and VOLUME.
A separate `:audio-url' becomes the sidecar input, and the source's
`:headers' and `:proxy' precede it as input options, so an authenticated
stream plays the same track the video decoder was given.  `-stats' emits the
live CoreAudio/SDL playback clock on stderr so the video session locks frame
presentation to the real hardware audio clock."
  (append (list "-nodisp" "-autoexit" "-stats" "-loglevel" "error"
                "-volume" (number-to-string
                           (max 0 (min 100 (round (or volume 100))))))
          (when (and (numberp position) (> position 0))
            (list "-ss" (number-to-string position)))
          (when (and (numberp speed) (not (= speed 1)))
            (list "-af" (etaf-video--atempo-filter speed)))
          (let ((target (or (plist-get spec :audio-target)
                            (plist-get spec :target))))
            (if (etaf-video--url-p target)
                (append (etaf-video--http-arguments (plist-get spec :headers)
                                                    (plist-get spec :proxy))
                        (list "-reconnect" "1" "-reconnect_streamed" "1"
                              "-reconnect_delay_max" "5"
                              "-probesize" "32768"
                              "-analyzeduration" "200000")
                        (list target))
              (list target)))))

(defun etaf-video--audio-parse-clock (text)
  "Return the newest numeric audio clock from ffplay `-stats' TEXT, or nil."
  (let ((pos 0) (found nil))
    (while (string-match
            "\\(-?[0-9]+\\.[0-9]+\\)[ \t]+\\(?:M-A\\|A-V\\):"
            text pos)
      (setq found (string-to-number (match-string 1 text))
            pos (match-end 0)))
    found))

(defun etaf-video--audio-filter (process chunk)
  "Parse live playback clock samples from ffplay `-stats' CHUNK."
  (let* ((carry (or (process-get process 'etaf-video-audio-carry) ""))
         (text (concat carry chunk))
         (on-stats (process-get process 'etaf-video-audio-on-stats))
         (on-clock (process-get process 'etaf-video-audio-on-clock)))
    (when (and on-stats
               (not (process-get process 'etaf-video-audio-stats-seen))
               (or (string-match-p "\\(?:M-A\\|A-V\\|aq=\\|fd=\\)" text)
                   (string-match-p "[ \t]nan[ \t]+:" text)))
      (process-put process 'etaf-video-audio-stats-seen t)
      (funcall on-stats))
    (when-let* ((clk (and on-clock (etaf-video--audio-parse-clock text))))
      (funcall on-clock clk (float-time)))
    ;; Keep only the incomplete tail after the last carriage return / newline.
    (let ((tail (if (string-match "[\r\n]\\([^\r\n]*\\)\\'" text)
                    (match-string 1 text)
                  text)))
      (when (> (length tail) 160)
        (setq tail (substring tail (- (length tail) 160))))
      (process-put process 'etaf-video-audio-carry tail))))

(defun etaf-video--audio-start (spec position speed volume
                                     &optional on-clock on-stats)
  "Start an ffplay sidecar for SPEC, or return nil when it is not needed.
POSITION is the start offset in seconds, SPEED the playback rate and VOLUME
the 0 to 100 level.  When ON-CLOCK is non-nil, call `(ON-CLOCK SECONDS NOW)'
on every live hardware audio clock sample from `-stats'; when ON-STATS is
non-nil, call it once as soon as ffplay emits its first status line.
Sources without a reported audio stream and the built-in demo stay silent."
  (when (and (plist-get spec :audio)
             (etaf-video--audio-available-p))
    (let ((buffer (generate-new-buffer " *etaf-video audio*")))
      (condition-case nil
          (let ((proc (etaf-process-make
                       :name "etaf-video-audio"
                       :command (cons (executable-find etaf-video-ffplay-program)
                                      (etaf-video--audio-arguments
                                       spec position speed volume))
                       :buffer buffer
                       :coding '(no-conversion . no-conversion)
                       :connection-type 'pipe
                       :filter (when (or on-clock on-stats)
                                 #'etaf-video--audio-filter)
                       :sentinel (lambda (process _event)
                                   (when (memq (process-status process) '(exit signal))
                                     (let ((buf (process-buffer process)))
                                       (when (buffer-live-p buf)
                                         (kill-buffer buf)))))
                       :noquery t)))
            (when on-clock (process-put proc 'etaf-video-audio-on-clock on-clock))
            (when on-stats (process-put proc 'etaf-video-audio-on-stats on-stats))
            proc)
        (error (when (buffer-live-p buffer) (kill-buffer buffer)) nil)))))

(defun etaf-video--audio-stop (process)
  "Terminate the ffplay sidecar PROCESS and release its buffer."
  (when (process-live-p process) (delete-process process))
  (when-let* ((buffer (process-buffer process)))
    (when (buffer-live-p buffer) (kill-buffer buffer))))

;;;; Unified standalone pure-audio controller (`libmpv' + `ffplay' fallback)

(defvar etaf-media-audio--active-stop nil
  "Zero-argument callback stopping whichever standalone media audio plays now.")

(defun etaf-media-audio--stop-active (&optional except)
  "Stop any currently playing standalone audio unless its stopper is EXCEPT."
  (let ((fn etaf-media-audio--active-stop))
    (when (and (functionp fn) (not (eq fn except)))
      (setq etaf-media-audio--active-stop nil)
      (funcall fn))))

(cl-defstruct (etaf-media-audio--player
               (:constructor etaf-media-audio--player--make))
  "Standalone pure-audio playback controller backed by `libmpv' or `ffplay'."
  backend ctx proc src
  playing position duration speed volume muted loop ended
  file-loaded stamp on-ended on-stopped stopper)

(defun etaf-media-audio--mpv-available-p ()
  "Return non-nil when interactive pure-audio `libmpv' playback is available."
  (and (not noninteractive)
       (fboundp 'etaf-video-mpv-available-p)
       (etaf-video-mpv-available-p)
       t))

(defun etaf-media-audio--available-p ()
  "Return non-nil when either `libmpv' pure-audio or `ffplay' is available."
  (or (etaf-media-audio--mpv-available-p)
      (etaf-video--audio-available-p)))

(defun etaf-media-audio--ffplay-start (src position speed volume on-exit)
  "Start an `ffplay' process for standalone audio SRC at POSITION/SPEED/VOLUME.
ON-EXIT receives the process when it terminates.  Return the process, or nil."
  (when-let* ((program (executable-find etaf-video-ffplay-program)))
    (let ((buffer (generate-new-buffer " *etaf-media audio*")))
      (condition-case nil
          (etaf-process-make
           :name "etaf-media-audio"
           :command (append (list program "-nodisp" "-autoexit" "-hide_banner"
                                  "-loglevel" "error"
                                  "-ss" (format "%.3f" (max 0.0 (float position)))
                                  "-volume" (number-to-string
                                             (max 0 (min 100 (round volume)))))
                            (when (and (numberp speed) (/= speed 1))
                              (list "-af" (etaf-video--atempo-filter speed)))
                            (list src))
           :buffer buffer
           :coding '(no-conversion . no-conversion)
           :connection-type 'pipe
           :noquery t
           :sentinel (lambda (process _event)
                       (when (memq (process-status process) '(exit signal))
                         (when (buffer-live-p (process-buffer process))
                           (kill-buffer (process-buffer process)))
                         (when (functionp on-exit)
                           (funcall on-exit process)))))
        (error (when (buffer-live-p buffer) (kill-buffer buffer)) nil)))))

(defun etaf-media-audio--ffplay-kill (player)
  "Terminate PLAYER's active `ffplay' subprocess without firing EOF."
  (let ((proc (etaf-media-audio--player-proc player)))
    (setf (etaf-media-audio--player-proc player) nil)
    (when (and proc (process-live-p proc))
      (delete-process proc))))

(defun etaf-media-audio--ffplay-elapsed (player)
  "Return current playback seconds for `ffplay'-backed PLAYER."
  (let* ((base (float (or (etaf-media-audio--player-position player) 0.0)))
         (dur (float (or (etaf-media-audio--player-duration player) 0.0)))
         (raw (if (and (etaf-media-audio--player-playing player)
                       (etaf-media-audio--player-proc player))
                  (let ((rate (max 0.1 (float (or (etaf-media-audio--player-speed player) 1)))))
                    (+ base (* (- (float-time)
                                  (or (etaf-media-audio--player-stamp player) (float-time)))
                               rate)))
                base)))
    (if (> dur 0.0) (min dur (max 0.0 raw)) (max 0.0 raw))))

(defun etaf-media-audio--ffplay-launch (player at)
  "Spawn a fresh `ffplay' subprocess for PLAYER starting at AT seconds."
  (etaf-media-audio--ffplay-kill player)
  (let* ((vol (if (etaf-media-audio--player-muted player)
                  0
                (or (etaf-media-audio--player-volume player) 100)))
         (spd (or (etaf-media-audio--player-speed player) 1))
         (src (etaf-media-audio--player-src player))
         (start-f (max 0.0 (float at)))
         (proc (etaf-media-audio--ffplay-start
                src start-f spd vol
                (lambda (ended-proc)
                  (when (eq ended-proc (etaf-media-audio--player-proc player))
                    (setf (etaf-media-audio--player-proc player) nil)
                    (if (etaf-media-audio--player-loop player)
                        (etaf-media-audio--ffplay-launch player 0.0)
                      (when (eq etaf-media-audio--active-stop
                                (etaf-media-audio--player-stopper player))
                        (setq etaf-media-audio--active-stop nil))
                      (let ((dur (float (or (etaf-media-audio--player-duration player) 0.0))))
                        (setf (etaf-media-audio--player-playing player) nil
                              (etaf-media-audio--player-ended player) t
                              (etaf-media-audio--player-position player)
                              (if (> dur 0.0) dur (etaf-media-audio--player-position player))))
                      (when-let* ((cb (etaf-media-audio--player-on-ended player))
                                  ((functionp cb)))
                        (funcall cb player))))))))
    (when (and proc (process-live-p proc))
      (setf (etaf-media-audio--player-proc player) proc
            (etaf-media-audio--player-position player) start-f
            (etaf-media-audio--player-stamp player) (float-time)
            (etaf-media-audio--player-playing player) t
            (etaf-media-audio--player-ended player) nil
            etaf-media-audio--active-stop (etaf-media-audio--player-stopper player))
      t)))

(cl-defun etaf-media-audio--create
    (src &key (start 0.0) (speed 1) (volume 100) muted loop (playing t)
         duration on-ended on-stopped)
  "Create a standalone pure-audio controller for local path or URL SRC.
Uses `libmpv' (`vid=no', `audio-display=no') for zero-respawn control when
available, and falls back to `ffplay' otherwise.  Automatically stops any
previously playing standalone audio."
  (when (and (stringp src) (not (string-empty-p src)))
    (let* ((start-f (max 0.0 (float (or start 0.0))))
           (spd (max 0.1 (float (or speed 1))))
           (vol (max 0 (min 150 (round (or volume 100)))))
           (dur (max 0.0 (float (or duration 0.0))))
           (player (etaf-media-audio--player--make
                    :src src
                    :playing nil
                    :position start-f
                    :duration dur
                    :speed spd
                    :volume vol
                    :muted (and muted t)
                    :loop (and loop t)
                    :ended nil
                    :file-loaded nil
                    :stamp (float-time)
                    :on-ended on-ended
                    :on-stopped on-stopped)))
      (setf (etaf-media-audio--player-stopper player)
            (lambda ()
              (let ((cb (etaf-media-audio--player-on-stopped player)))
                (etaf-media-audio--destroy player)
                (when (functionp cb) (funcall cb player)))))
      (let ((created nil))
        (when (etaf-media-audio--mpv-available-p)
          (let* ((opts (append
                        (list (cons "vid" "no")
                              (cons "audio-display" "no")
                              (cons "pause" (if playing "no" "yes"))
                              (cons "mute" (if muted "yes" "no"))
                              (cons "volume" (format "%d" vol))
                              (cons "speed" (format "%g" spd))
                              (cons "loop-file" (if loop "inf" "no")))
                        (when (> start-f 0.05)
                          (list (cons "start" (format "%.3f" start-f))))
                        (when (etaf-video--url-p src)
                          (list (cons "cache" "yes")
                                (cons "network-timeout" "15")))))
                 (ctx (etaf-video-mpv--native-create opts)))
            (when ctx
              (when playing
                (etaf-media-audio--stop-active (etaf-media-audio--player-stopper player)))
              (setf (etaf-media-audio--player-backend player) 'mpv
                    (etaf-media-audio--player-ctx player) ctx
                    (etaf-media-audio--player-playing player) (and playing t))
              (when playing
                (setq etaf-media-audio--active-stop
                      (etaf-media-audio--player-stopper player)))
              (etaf-video-mpv--native-command ctx (list "loadfile" src "replace"))
              (setq created player))))
        (when (and (null created) (etaf-video--audio-available-p))
          (setf (etaf-media-audio--player-backend player) 'ffplay)
          (if playing
              (progn
                (etaf-media-audio--stop-active (etaf-media-audio--player-stopper player))
                (when (etaf-media-audio--ffplay-launch player start-f)
                  (setq created player)))
            (setq created player)))
        created))))

(defun etaf-media-audio--destroy (player)
  "Destroy standalone pure-audio PLAYER and release its native resources."
  (when (etaf-media-audio--player-p player)
    (when (eq etaf-media-audio--active-stop
              (etaf-media-audio--player-stopper player))
      (setq etaf-media-audio--active-stop nil))
    (setf (etaf-media-audio--player-playing player) nil)
    (when-let* ((ctx (etaf-media-audio--player-ctx player)))
      (setf (etaf-media-audio--player-ctx player) nil)
      (etaf-video-mpv--native-destroy ctx))
    (etaf-media-audio--ffplay-kill player)))

(cl-defun etaf-media-audio--load
    (player src &key (start 0.0) (playing t) duration
            (volume :keep) (muted :keep) (speed :keep) on-ended)
  "Switch standalone pure-audio PLAYER to SRC cleanly."
  (when (and (etaf-media-audio--player-p player)
             (stringp src) (not (string-empty-p src)))
    (let ((start-f (max 0.0 (float (or start 0.0)))))
      (setf (etaf-media-audio--player-src player) src
            (etaf-media-audio--player-position player) start-f
            (etaf-media-audio--player-duration player) (max 0.0 (float (or duration 0.0)))
            (etaf-media-audio--player-ended player) nil
            (etaf-media-audio--player-file-loaded player) nil)
      (unless (eq volume :keep)
        (setf (etaf-media-audio--player-volume player)
              (max 0 (min 150 (round (or volume 100))))))
      (unless (eq muted :keep)
        (setf (etaf-media-audio--player-muted player) (and muted t)))
      (unless (eq speed :keep)
        (setf (etaf-media-audio--player-speed player)
              (max 0.1 (float (or speed 1)))))
      (when on-ended
        (setf (etaf-media-audio--player-on-ended player) on-ended))
      (when playing
        (etaf-media-audio--stop-active (etaf-media-audio--player-stopper player)))
      (pcase (etaf-media-audio--player-backend player)
        ('mpv
         (when-let* ((ctx (etaf-media-audio--player-ctx player)))
           (setf (etaf-media-audio--player-playing player) (and playing t))
           (when playing
             (setq etaf-media-audio--active-stop
                   (etaf-media-audio--player-stopper player)))
           (unless (eq volume :keep)
             (etaf-video-mpv--native-set-property
              ctx "volume" (float (etaf-media-audio--player-volume player))))
           (unless (eq muted :keep)
             (etaf-video-mpv--native-set-property
              ctx "mute" (etaf-media-audio--player-muted player)))
           (unless (eq speed :keep)
             (etaf-video-mpv--native-set-property
              ctx "speed" (etaf-media-audio--player-speed player)))
           (etaf-video-mpv--native-set-property
            ctx "start" (if (> start-f 0.05) (format "%.3f" start-f) "none"))
           (etaf-video-mpv--native-command ctx (list "loadfile" src "replace"))
           (etaf-video-mpv--native-set-property ctx "pause" (not playing))
           t))
        ('ffplay
         (etaf-media-audio--ffplay-kill player)
         (if playing
             (etaf-media-audio--ffplay-launch player start-f)
           (setf (etaf-media-audio--player-playing player) nil)
           t))))))

(defun etaf-media-audio--set-playing (player playing)
  "Pause or resume standalone pure-audio PLAYER."
  (when (etaf-media-audio--player-p player)
    (pcase (etaf-media-audio--player-backend player)
      ('mpv
       (when-let* ((ctx (etaf-media-audio--player-ctx player)))
         (when playing
           (etaf-media-audio--stop-active (etaf-media-audio--player-stopper player))
           (setq etaf-media-audio--active-stop
                 (etaf-media-audio--player-stopper player)))
         (when (and playing (etaf-media-audio--player-ended player))
           (setf (etaf-media-audio--player-ended player) nil
                 (etaf-media-audio--player-position player) 0.0)
           (etaf-video-mpv--native-command ctx '("seek" "0" "absolute+exact")))
         (setf (etaf-media-audio--player-playing player) (and playing t))
         (etaf-video-mpv--native-set-property ctx "pause" (not playing))
         t))
      ('ffplay
       (if playing
           (progn
             (etaf-media-audio--stop-active (etaf-media-audio--player-stopper player))
             (let* ((cur (float (or (etaf-media-audio--player-position player) 0.0)))
                    (dur (float (or (etaf-media-audio--player-duration player) 0.0)))
                    (at (if (or (etaf-media-audio--player-ended player)
                                (and (> dur 0.0) (>= cur (- dur 0.25))))
                            0.0
                          cur)))
               (etaf-media-audio--ffplay-launch player at)))
         (let ((now (etaf-media-audio--ffplay-elapsed player)))
           (etaf-media-audio--ffplay-kill player)
           (when (eq etaf-media-audio--active-stop
                     (etaf-media-audio--player-stopper player))
             (setq etaf-media-audio--active-stop nil))
           (setf (etaf-media-audio--player-position player) now
                 (etaf-media-audio--player-playing player) nil)
           t))))))

(defun etaf-media-audio--seek (player seconds)
  "Seek standalone pure-audio PLAYER to SECONDS."
  (when (etaf-media-audio--player-p player)
    (let ((target (max 0.0 (float seconds))))
      (setf (etaf-media-audio--player-position player) target
            (etaf-media-audio--player-ended player) nil)
      (pcase (etaf-media-audio--player-backend player)
        ('mpv
         (when-let* ((ctx (etaf-media-audio--player-ctx player)))
           (etaf-video-mpv--native-command
            ctx (list "seek" (format "%.3f" target) "absolute+exact"))
           t))
        ('ffplay
         (if (etaf-media-audio--player-playing player)
             (etaf-media-audio--ffplay-launch player target)
           (etaf-media-audio--ffplay-kill player)
           t))))))

(defun etaf-media-audio--set-volume (player volume)
  "Set standalone pure-audio PLAYER VOLUME (0..150)."
  (when (etaf-media-audio--player-p player)
    (let* ((v (max 0 (min 150 (round volume))))
           (changed (not (eql v (etaf-media-audio--player-volume player)))))
      (setf (etaf-media-audio--player-volume player) v)
      (pcase (etaf-media-audio--player-backend player)
        ('mpv
         (when-let* ((ctx (etaf-media-audio--player-ctx player)))
           (etaf-video-mpv--native-set-property ctx "volume" (float v))
           t))
        ('ffplay
         (when (and changed (etaf-media-audio--player-playing player))
           (etaf-media-audio--ffplay-launch
            player (etaf-media-audio--ffplay-elapsed player)))
         t)))))

(defun etaf-media-audio--set-mute (player muted)
  "Mute or unmute standalone pure-audio PLAYER."
  (when (etaf-media-audio--player-p player)
    (let* ((m (and muted t))
           (changed (not (eq m (etaf-media-audio--player-muted player)))))
      (setf (etaf-media-audio--player-muted player) m)
      (pcase (etaf-media-audio--player-backend player)
        ('mpv
         (when-let* ((ctx (etaf-media-audio--player-ctx player)))
           (etaf-video-mpv--native-set-property ctx "mute" m)
           t))
        ('ffplay
         (when (and changed (etaf-media-audio--player-playing player))
           (etaf-media-audio--ffplay-launch
            player (etaf-media-audio--ffplay-elapsed player)))
         t)))))

(defun etaf-media-audio--set-speed (player speed)
  "Set standalone pure-audio PLAYER playback rate."
  (when (etaf-media-audio--player-p player)
    (let* ((s (max 0.1 (float speed)))
           (changed (not (equal s (etaf-media-audio--player-speed player)))))
      (setf (etaf-media-audio--player-speed player) s)
      (pcase (etaf-media-audio--player-backend player)
        ('mpv
         (when-let* ((ctx (etaf-media-audio--player-ctx player)))
           (etaf-video-mpv--native-set-property ctx "speed" s)
           t))
        ('ffplay
         (when (and changed (etaf-media-audio--player-playing player))
           (etaf-media-audio--ffplay-launch
            player (etaf-media-audio--ffplay-elapsed player)))
         t)))))

(defun etaf-media-audio--set-loop (player loop)
  "Enable or disable looping on standalone pure-audio PLAYER."
  (when (etaf-media-audio--player-p player)
    (setf (etaf-media-audio--player-loop player) (and loop t))
    (pcase (etaf-media-audio--player-backend player)
      ('mpv
       (when-let* ((ctx (etaf-media-audio--player-ctx player)))
         (etaf-video-mpv--native-set-property ctx "loop-file" (if loop "inf" "no"))
         t))
      ('ffplay t))))

(defun etaf-media-audio--set-duration (player duration)
  "Update known DURATION seconds on standalone pure-audio PLAYER."
  (when (and (etaf-media-audio--player-p player)
             (numberp duration) (> duration 0))
    (setf (etaf-media-audio--player-duration player) (float duration))))

(defun etaf-media-audio--poll (player)
  "Drain events and read live playback state plist from standalone PLAYER."
  (when (etaf-media-audio--player-p player)
    (pcase (etaf-media-audio--player-backend player)
      ('mpv
       (when-let* ((ctx (etaf-media-audio--player-ctx player)))
         (let ((fired-eof nil))
           (dolist (ev (etaf-video-mpv--native-poll-events ctx))
             (pcase (plist-get ev :event)
               ('file-loaded
                (setf (etaf-media-audio--player-file-loaded player) t
                      (etaf-media-audio--player-ended player) nil)
                (when-let* ((dur (etaf-video-mpv--native-get-property ctx "duration" 'float)))
                  (when (and (numberp dur) (> dur 0))
                    (setf (etaf-media-audio--player-duration player) dur))))
               ('end-file
                (when (and (eq (plist-get ev :reason) 'eof)
                           (not (etaf-media-audio--player-loop player)))
                  (setf (etaf-media-audio--player-playing player) nil
                        (etaf-media-audio--player-ended player) t)
                  (setq fired-eof t)))))
           (when (etaf-media-audio--player-file-loaded player)
             (when-let* ((pos (etaf-video-mpv--native-get-property ctx "time-pos" 'float)))
               (when (and (numberp pos) (>= pos 0))
                 (setf (etaf-media-audio--player-position player) pos)))
             (when (<= (or (etaf-media-audio--player-duration player) 0.0) 0.0)
               (when-let* ((dur (etaf-video-mpv--native-get-property ctx "duration" 'float)))
                 (when (and (numberp dur) (> dur 0))
                   (setf (etaf-media-audio--player-duration player) dur))))
             (when (and (not fired-eof)
                        (not (etaf-media-audio--player-ended player))
                        (not (etaf-media-audio--player-loop player))
                        (etaf-video-mpv--native-get-property ctx "eof-reached" 'bool))
               (setf (etaf-media-audio--player-playing player) nil
                     (etaf-media-audio--player-ended player) t)
               (setq fired-eof t)))
           (when (and fired-eof (functionp (etaf-media-audio--player-on-ended player)))
             (funcall (etaf-media-audio--player-on-ended player) player))
           (list :playing (and (etaf-media-audio--player-playing player) t)
                 :position (or (etaf-media-audio--player-position player) 0.0)
                 :duration (or (etaf-media-audio--player-duration player) 0.0)
                 :ended (and (etaf-media-audio--player-ended player) t)))))
      ('ffplay
       (let ((pos (etaf-media-audio--ffplay-elapsed player)))
         (list :playing (and (etaf-media-audio--player-playing player) t)
               :position pos
               :duration (or (etaf-media-audio--player-duration player) 0.0)
               :ended (and (etaf-media-audio--player-ended player) t)))))))

(provide 'etaf-media-audio)
;;; etaf-media-audio.el ends here
