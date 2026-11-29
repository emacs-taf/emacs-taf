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
            (list "-af" (format "atempo=%s" speed)))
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
          (let ((proc (make-process
                       :name "etaf-video-audio"
                       :command (cons (executable-find etaf-video-ffplay-program)
                                      (etaf-video--audio-arguments
                                       spec position speed volume))
                       :buffer buffer
                       :coding '(no-conversion . no-conversion)
                       :connection-type 'pipe
                       :filter (when (or on-clock on-stats)
                                 #'etaf-video--audio-filter)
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

;;;; Pure-audio libmpv controller (zero-respawn seek, mute, volume, speed & switch)

(cl-defstruct (etaf-media-audio--player
               (:constructor etaf-media-audio--player--make))
  "Standalone pure-audio playback controller backed by `libmpv'."
  ctx src playing position duration volume muted speed loop ended file-loaded on-ended)

(defun etaf-media-audio--mpv-available-p ()
  "Return non-nil when interactive pure-audio `libmpv' playback is available."
  (and (not noninteractive)
       (fboundp 'etaf-video-mpv-available-p)
       (etaf-video-mpv-available-p)
       t))

(cl-defun etaf-media-audio--create
    (src &key (start 0.0) (speed 1) (volume 100) muted loop (playing t) on-ended)
  "Create a pure-audio `libmpv' controller for local path or URL SRC.
Disables video and cover-art decoding (`vid=no', `audio-display=no') while
keeping instant in-place seek, mute, volume, speed and track switching."
  (when (and (stringp src) (not (string-empty-p src))
             (etaf-media-audio--mpv-available-p))
    (let* ((start-f (max 0.0 (float (or start 0.0))))
           (spd (max 0.1 (float (or speed 1))))
           (vol (max 0 (min 150 (round (or volume 100)))))
           (opts (append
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
           (ctx (ignore-errors (etaf-video-mpv--native-create opts))))
      (when ctx
        (let ((player (etaf-media-audio--player--make
                       :ctx ctx
                       :src src
                       :playing (and playing t)
                       :position start-f
                       :duration 0.0
                       :volume vol
                       :muted (and muted t)
                       :speed spd
                       :loop (and loop t)
                       :ended nil
                       :file-loaded nil
                       :on-ended on-ended)))
          (ignore-errors
            (etaf-video-mpv--native-command ctx (list "loadfile" src "replace")))
          player)))))

(defun etaf-media-audio--destroy (player)
  "Destroy pure-audio `libmpv' PLAYER and release its native resources."
  (when (etaf-media-audio--player-p player)
    (when-let* ((ctx (etaf-media-audio--player-ctx player)))
      (setf (etaf-media-audio--player-ctx player) nil
            (etaf-media-audio--player-playing player) nil)
      (ignore-errors (etaf-video-mpv--native-destroy ctx)))))

(cl-defun etaf-media-audio--load (player src &key (start 0.0) (playing t) on-ended)
  "Switch pure-audio PLAYER to SRC in place without respawning a process."
  (when (and (etaf-media-audio--player-p player)
             (etaf-media-audio--player-ctx player)
             (stringp src) (not (string-empty-p src)))
    (let ((ctx (etaf-media-audio--player-ctx player))
          (start-f (max 0.0 (float (or start 0.0)))))
      (setf (etaf-media-audio--player-src player) src
            (etaf-media-audio--player-playing player) (and playing t)
            (etaf-media-audio--player-position player) start-f
            (etaf-media-audio--player-duration player) 0.0
            (etaf-media-audio--player-ended player) nil
            (etaf-media-audio--player-file-loaded player) nil)
      (when on-ended
        (setf (etaf-media-audio--player-on-ended player) on-ended))
      (ignore-errors
        (etaf-video-mpv--native-set-property
         ctx "start" (if (> start-f 0.05) (format "%.3f" start-f) "none"))
        (etaf-video-mpv--native-command ctx (list "loadfile" src "replace"))
        (etaf-video-mpv--native-set-property ctx "pause" (not playing)))
      t)))

(defun etaf-media-audio--set-playing (player playing)
  "Pause or resume pure-audio PLAYER in place."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (when (and playing (etaf-media-audio--player-ended player))
      (setf (etaf-media-audio--player-ended player) nil
            (etaf-media-audio--player-position player) 0.0)
      (ignore-errors
        (etaf-video-mpv--native-command ctx '("seek" "0" "absolute"))))
    (setf (etaf-media-audio--player-playing player) (and playing t))
    (ignore-errors (etaf-video-mpv--native-set-property ctx "pause" (not playing)))
    t))

(defun etaf-media-audio--seek (player seconds)
  "Seek pure-audio PLAYER to SECONDS in place with zero audio respawn."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (let ((target (max 0.0 (float seconds))))
      (setf (etaf-media-audio--player-position player) target
            (etaf-media-audio--player-ended player) nil)
      (ignore-errors
        (etaf-video-mpv--native-command
         ctx (list "seek" (format "%.3f" target) "absolute")))
      t)))

(defun etaf-media-audio--set-volume (player volume)
  "Set pure-audio PLAYER volume (0..150) in place."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (let ((v (max 0 (min 150 (round volume)))))
      (setf (etaf-media-audio--player-volume player) v)
      (ignore-errors (etaf-video-mpv--native-set-property ctx "volume" (float v)))
      t)))

(defun etaf-media-audio--set-mute (player muted)
  "Mute or unmute pure-audio PLAYER in place."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (setf (etaf-media-audio--player-muted player) (and muted t))
    (ignore-errors (etaf-video-mpv--native-set-property ctx "mute" (and muted t)))
    t))

(defun etaf-media-audio--set-speed (player speed)
  "Set pure-audio PLAYER playback rate in place."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (let ((s (max 0.1 (float speed))))
      (setf (etaf-media-audio--player-speed player) s)
      (ignore-errors (etaf-video-mpv--native-set-property ctx "speed" s))
      t)))

(defun etaf-media-audio--set-loop (player loop)
  "Enable or disable looping on pure-audio PLAYER in place."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (setf (etaf-media-audio--player-loop player) (and loop t))
    (ignore-errors
      (etaf-video-mpv--native-set-property ctx "loop-file" (if loop "inf" "no")))
    t))

(defun etaf-media-audio--poll (player)
  "Drain events and read live playback state plist from pure-audio PLAYER."
  (when-let* ((ctx (and (etaf-media-audio--player-p player)
                        (etaf-media-audio--player-ctx player))))
    (let ((fired-eof nil))
      (dolist (ev (ignore-errors (etaf-video-mpv--native-poll-events ctx)))
        (pcase (plist-get ev :event)
          ('file-loaded
           (setf (etaf-media-audio--player-file-loaded player) t
                 (etaf-media-audio--player-ended player) nil)
           (when-let* ((dur (ignore-errors
                              (etaf-video-mpv--native-get-property ctx "duration" 'float))))
             (when (and (numberp dur) (> dur 0))
               (setf (etaf-media-audio--player-duration player) dur))))
          ('end-file
           (when (and (eq (plist-get ev :reason) 'eof)
                      (not (etaf-media-audio--player-loop player)))
             (setf (etaf-media-audio--player-playing player) nil
                   (etaf-media-audio--player-ended player) t)
             (setq fired-eof t)))))
      (when (etaf-media-audio--player-file-loaded player)
        (when-let* ((pos (ignore-errors
                           (etaf-video-mpv--native-get-property ctx "time-pos" 'float))))
          (when (and (numberp pos) (>= pos 0))
            (setf (etaf-media-audio--player-position player) pos)))
        (when (<= (or (etaf-media-audio--player-duration player) 0.0) 0.0)
          (when-let* ((dur (ignore-errors
                             (etaf-video-mpv--native-get-property ctx "duration" 'float))))
            (when (and (numberp dur) (> dur 0))
              (setf (etaf-media-audio--player-duration player) dur))))
        (when (and (not fired-eof)
                   (not (etaf-media-audio--player-ended player))
                   (not (etaf-media-audio--player-loop player))
                   (ignore-errors
                     (etaf-video-mpv--native-get-property ctx "eof-reached" 'bool)))
          (setf (etaf-media-audio--player-playing player) nil
                (etaf-media-audio--player-ended player) t)
          (setq fired-eof t)))
      (when (and fired-eof (functionp (etaf-media-audio--player-on-ended player)))
        (ignore-errors (funcall (etaf-media-audio--player-on-ended player) player)))
      (list :playing (and (etaf-media-audio--player-playing player) t)
            :position (or (etaf-media-audio--player-position player) 0.0)
            :duration (or (etaf-media-audio--player-duration player) 0.0)
            :ended (and (etaf-media-audio--player-ended player) t)))))

(provide 'etaf-media-audio)
;;; etaf-media-audio.el ends here
