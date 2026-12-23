;;; etaf-video-player-controls.el --- Playback lifecycle, watch bridge & mpv controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Bridges `etaf-video-player' onto `etaf-media-watch' (4Hz retained-HUD
;; heartbeat, fullscreen, PiP, transport actions, and disposal) alongside
;; playlist selection, libmpv picture/audio controls, and Live Activity sync.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-subtitle)
(require 'etaf-video-player-media)
(require 'etaf-video-player-history)
(require 'etaf-video-player-views)
(require 'etaf-video-player-model)
(require 'etaf-video-player-layout)

(defun etaf-video-player--safe-video (fn &rest args)
  "Invoke video control FN with ARGS, returning nil on unmounted `user-error'."
  (condition-case _err
      (apply fn args)
    (user-error nil)))

(defun etaf-video-player--in-buffer (player fn)
  "Invoke zero-argument FN with PLAYER's main buffer current."
  (when-let* ((buf (etaf-video-player--player-buffer player))
              ((buffer-live-p buf)))
    (with-current-buffer buf
      (funcall fn))))

(defun etaf-video-player--flash (player fmt &rest args)
  "Show a transient context-bar status message on PLAYER for 3.5 seconds."
  (let ((msg (apply #'format fmt args)))
    (setf (etaf-video-player--player-flash player) (cons msg (+ (float-time) 3.5)))
    (unless (etaf-video-player--player-welcome player)
      (etaf-video-player--player-render player))
    msg))

(defun etaf-video-player--load-track-extras (player spec)
  "Refresh bookmarks, recent history and async ffprobe metadata for SPEC."
  (let ((target (etaf-video-player--spec-target spec)))
    (etaf-batch
      (etaf-set-value (etaf-video-player--player-bookmarks-ref player)
                      (and target (etaf-video-player-bookmarks target)))
      (etaf-set-value (etaf-video-player--player-history-ref player)
                      (etaf-video-player-history-recent 40))
      (etaf-set-value (etaf-video-player--player-media-ref player)
                      (and target (etaf-video-player-media-cached target)))
      (etaf-set-value (etaf-video-player--player-chapters-ref player) nil)
      (etaf-set-value (etaf-video-player--player-tracks-ref player) nil)
      (etaf-set-value (etaf-video-player--player-secondary-sid-ref player) nil)
      (etaf-set-value (etaf-video-player--player-active-chapter-ref player) nil))
    (when target
      (etaf-video-player-media-probe-async
       spec
       (etaf-video-player--screenshot-http-args spec)
       (lambda (probed-target info)
         (when (and info
                    (buffer-live-p (etaf-video-player--player-buffer player))
                    (not (etaf-video-player--player-welcome player))
                    (equal probed-target
                           (etaf-video-player--spec-target (etaf-video-player--spec player))))
           (etaf-set-value (etaf-video-player--player-media-ref player) info)
           (etaf-video-player--player-render player)))))))

(defun etaf-video-player--toggle-playback-for (player)
  "Toggle playback for PLAYER via its `etaf-media-watch' controller."
  (etaf-video-toggle-playback (etaf-video-player--active-handle player))
  (etaf-video-player--player-render player)
  t)

(defun etaf-video-player--step-track-for (player delta)
  "Step DELTA tracks (+1 or -1) in PLAYER, honoring shuffle."
  (let* ((count (length (etaf-video-player--queue player)))
         (index (etaf-video-player--index player))
         (state (etaf-video-player--state player))
         (playing (or (plist-get state :playing) (plist-get state :ended)))
         (target (if (etaf-video-player--shuffle player)
                     (etaf-video-player--shuffle-step player delta t)
                   (mod (+ index delta) count))))
    (etaf-video-player--player-select player target playing))
  t)

(defun etaf-video-player--sync-activity (player state)
  "Publish PLAYER's playback state to `etaf-activity-publish' when available."
  (when (fboundp 'etaf-activity-publish)
    (let* ((spec (etaf-video-player--spec player))
           (title (and spec (etaf-video-player--title spec)))
           (playing (and (plist-get state :playing) t))
           (pos (or (plist-get state :position) 0.0))
           (dur (or (plist-get state :duration) (plist-get spec :duration) 0.0))
           (raw-sec (max 0 (floor pos)))
           (sec (if playing (* 2 (/ raw-sec 2)) raw-sec))
           (max-sec (max 1 (floor dur)))
           (act-state (if playing 'active 'paused))
           (existing (and (fboundp 'etaf-activity-get)
                          (etaf-activity-get 'etaf-video-player)))
           (existing-prog (and existing (plist-get existing :progress)))
           (buf (etaf-video-player--player-buffer player))
           (rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
      (when (and title
                 (not (and existing
                           (eq (plist-get existing :state) act-state)
                           (equal (plist-get existing :title) title)
                           (equal (plist-get existing-prog :value) sec)
                           (equal (plist-get existing-prog :max) max-sec))))
        (etaf-activity-publish
         'etaf-video-player
         (list :app 'etaf-video-player :kind 'media :priority 80 :state act-state
               :icon (if playing "▶" "⏸") :title title :compact title
               :subtitle (format "%s · %s / %s"
                                 (etaf-video-player--source-label spec)
                                 (etaf-video-player--clock sec)
                                 (etaf-video-player--clock max-sec))
               :progress (list :value sec :max max-sec :unit 'seconds)
               :owner-runtime rt
               :open (lambda () (when (buffer-live-p buf) (pop-to-buffer buf)))
               :actions
               (list (list :id 'toggle :label (if playing "⏸" "▶")
                           :fn (lambda ()
                                 (etaf-video-player--in-buffer
                                  player (lambda () (etaf-video-player--toggle-playback-for player)))))
                     (list :id 'next :label "下一条"
                           :fn (lambda ()
                                 (etaf-video-player--in-buffer
                                  player (lambda () (etaf-video-player--step-track-for player 1))))))))))))

(defun etaf-video-player--player-render (player)
  "Publish PLAYER's transport, status, mpv telemetry and A-B loop check."
  (unless (etaf-video-player--player-welcome player)
    (let* ((state (etaf-video-player--state player))
           (runtime (etaf-runtime-for-buffer (etaf-video-player--player-buffer player)))
           (playing (and (plist-get state :playing) t))
           (position (or (plist-get state :position) 0))
           (duration (plist-get (etaf-video-player--spec player) :duration))
           (ab (etaf-value (etaf-video-player--player-ab-ref player))))
      (etaf-video-player--sync-mpv-telemetry player state)
      (etaf-video-player--sampled-fps player state)
      (etaf-video-player--sync-activity player state)
      (when playing
        (etaf-video-player--player-record-position player state)
        (when (and (not (etaf-video-player--mpv-p player))
                   (car ab) (cdr ab) (>= position (cdr ab))
                   (> (- (float-time) (or (etaf-video-player--player-ab-seek-at player) 0)) 0.35))
          (setf (etaf-video-player--player-ab-seek-at player) (float-time))
          (etaf-video-player--safe-video
           #'etaf-video-seek (etaf-video-player--active-handle player) (car ab))))
      (unless (eq playing (etaf-value (etaf-video-player--player-playing-ref player)))
        (etaf-set-value (etaf-video-player--player-playing-ref player) playing))
      (when runtime
        (etaf-video-player--publish-status player runtime state duration))
      (etaf-video-player--handle-ended-state player state ab))))

(defun etaf-video-player--handle-ended-state (player state ab)
  "Handle natural EOF transition for PLAYER given STATE and A-B range AB."
  (if (plist-get state :ended)
      (unless (etaf-video-player--player-ended-seen player)
        (setf (etaf-video-player--player-ended-seen player) t)
        (when (and (not (plist-get state :error))
                   (buffer-live-p (etaf-video-player--player-buffer player)))
          (cond
           ((etaf-value (etaf-video-player--player-stop-after-ref player))
            (etaf-set-value (etaf-video-player--player-stop-after-ref player) nil)
            (etaf-video-player--flash player "本集已播完并自动暂停"))
           ((and (not (etaf-video-player--mpv-p player)) (car ab) (cdr ab))
            (let ((handle (etaf-video-player--active-handle player)))
              (setf (etaf-video-player--player-ended-seen player) nil)
              (etaf-video-player--safe-video #'etaf-video-seek handle (car ab))
              (etaf-video-player--safe-video #'etaf-video-play handle)))
           (t (etaf-video-player--player-advance player)))))
    (setf (etaf-video-player--player-ended-seen player) nil)))

(defun etaf-video-player--stop-timer (player)
  "Cancel PLAYER's 4Hz watch timer when active."
  (when-let* ((timer (etaf-video-player--player-hud-timer player)))
    (cancel-timer timer)
    (setf (etaf-video-player--player-hud-timer player) nil)))

(defun etaf-video-player--start-timer (player)
  "Attach PLAYER's buffer to its `etaf-media-watch' and start 4Hz polling."
  (etaf-media-watch-configure
   (etaf-video-player--player-watch player)
   :buffer (etaf-video-player--player-buffer player)
   :on-fullscreen-change (lambda (_m) (etaf-video-player--sync-layout player)))
  (etaf-video-player--stop-timer player)
  (setf (etaf-video-player--player-hud-timer player)
        (run-at-time 0.0 etaf-video-player--hud-interval
                     #'etaf-video-player--player-tick player)))

(defun etaf-video-player--player-tick (player)
  "Refresh PLAYER's status line while its buffer is alive."
  (if (not (buffer-live-p (etaf-video-player--player-buffer player)))
      (etaf-video-player--stop-timer player)
    (condition-case problem
        (etaf-video-player--player-render player)
      ((error quit)
       (etaf-video-player--stop-timer player)
       (message "etaf-video-player: %s" (error-message-string problem))))))

(defun etaf-video-player--player-select (player index &optional play)
  "Show queue item INDEX in PLAYER, starting from the beginning."
  (let* ((count (length (etaf-video-player--queue player)))
         (index (max 0 (min (1- count) index)))
         (old-spec (etaf-video-player--spec player)))
    (when-let* ((st (etaf-video-player--safe-video #'etaf-video-player--state player)))
      (etaf-video-player--player-record-position player st t))
    (let* ((spec (etaf-video-player--ensure-probed player index))
           (same-spec (equal old-spec spec))
           (handle (etaf-video-player--active-handle player)))
      (setf (etaf-video-player--player-ended-seen player) nil
            (etaf-video-player--player-last-error player) nil
            (etaf-video-player--player-scrubbing player) nil
            (etaf-video-player--player-ab-seek-at player) nil
            (etaf-video-player--player-mpv-meta-at player) nil)
      (etaf-video-player--reset-track-picture-state player)
      (etaf-video-player--player-adopt-subtitle player spec)
      (etaf-batch
        (etaf-set-value (etaf-video-player--player-spec-ref player) spec)
        (etaf-set-value (etaf-video-player--player-index-ref player) index))
      (when same-spec
        (etaf-video-player--safe-video #'etaf-video-seek handle 0))
      (when play
        (etaf-video-player--safe-video #'etaf-video-play handle))
      (when (etaf-pip-active-p etaf-video-player--pip-id)
        (etaf-pip-refresh-chrome etaf-video-player--pip-id))
      (etaf-video-player--load-track-extras player spec)
      (etaf-video-player--sync-layout player)
      (when-let* ((runtime (etaf-runtime-for-buffer
                            (etaf-video-player--player-buffer player)))
                  ((etaf-runtime-mounted-p runtime))
                  (ref (intern (format "video-track-%d" index)))
                  ((etaf-host-ref-position runtime ref)))
        (etaf-scroll-into-view runtime ref))
      (etaf-video-player--player-render player)
      index)))

(defun etaf-video-player--player-advance (player)
  "Advance PLAYER after its current item ended, honoring loop and shuffle."
  (let* ((count (length (etaf-video-player--queue player)))
         (index (etaf-video-player--index player))
         (loop (etaf-video-player--loop player))
         (shuffle (etaf-video-player--shuffle player)))
    (if (eq loop 'one)
        (let ((handle (etaf-video-player--active-handle player)))
          (setf (etaf-video-player--player-ended-seen player) nil)
          (etaf-video-player--safe-video #'etaf-video-seek handle 0)
          (etaf-video-player--safe-video #'etaf-video-play handle)
          (etaf-video-player--player-render player))
      (let* ((wrap (eq loop 'all))
             (next (cond (shuffle (etaf-video-player--shuffle-step player 1 wrap))
                         (wrap (mod (1+ index) count))
                         ((< (1+ index) count) (1+ index)))))
        (when next
          (etaf-video-player--player-select player next t))))))

(defun etaf-video-player--player-seek-relative (player delta)
  "Move PLAYER DELTA seconds from its current position and repaint."
  (let* ((state (etaf-video-player--state player))
         (position (or (plist-get state :position) 0))
         (duration (or (plist-get state :duration)
                       (plist-get (etaf-video-player--spec player) :duration)))
         (target (max 0 (if (numberp duration)
                            (min duration (+ position delta))
                          (+ position delta)))))
    (etaf-video-seek (etaf-video-player--active-handle player) target)
    (etaf-video-player--player-render player)))

(defun etaf-video-player--player-seek-percent (player percent)
  "Seek PLAYER to PERCENT of its duration and repaint."
  (setf (etaf-video-player--player-scrubbing player) nil)
  (let ((duration (or (plist-get (etaf-video-player--state player) :duration)
                      (plist-get (etaf-video-player--spec player) :duration))))
    (when (and (numberp duration) (> duration 0))
      (etaf-video-seek (etaf-video-player--active-handle player)
                       (* duration (/ (float percent) 100.0)))
      (etaf-video-player--player-render player))))

(defun etaf-video-player--preview-seek (player percent)
  "Update PLAYER's clock Host while dragging the progress bar without seeking."
  (setf (etaf-video-player--player-scrubbing player) (cons 'seek (float-time)))
  (let ((duration (plist-get (etaf-video-player--spec player) :duration)))
    (when (and (numberp duration) (> duration 0))
      (let ((clock (etaf-video-player--clock (* duration (/ (float percent) 100.0)))))
        (unless (equal clock (etaf-video-player--player-clock-text player))
          (setf (etaf-video-player--player-clock-text player) clock)
          (etaf-video-player--update-host player etaf-video-player--time-ref clock))))))

(defun etaf-video-player--preview-volume (player percent)
  "Update PLAYER's volume percentage Host while dragging the volume slider."
  (setf (etaf-video-player--player-scrubbing player) (cons 'volume (float-time)))
  (let ((text (format "%d%%" (round percent))))
    (unless (equal text (etaf-video-player--player-volume-text player))
      (setf (etaf-video-player--player-volume-text player) text)
      (etaf-video-player--update-host player etaf-video-player--volume-ref text))))

(defun etaf-video-player--set-aspect (player aspect)
  "Override PLAYER's video aspect ratio (`auto', `16:9', `4:3' or `2.39:1')."
  (etaf-set-value (etaf-video-player--player-aspect-ref player) aspect)
  (when (etaf-video-player--mpv-p player)
    (etaf-video-set-property (etaf-video-player--active-handle player)
                             "video-aspect-override"
                             (if (eq aspect 'auto) "-1" aspect)))
  (unless (etaf-video-player--player-explicit-grid player)
    (etaf-video-player--sync-layout player))
  (etaf-video-player--flash player "画面比例：%s" (if (eq aspect 'auto) "自动" aspect)))

(defun etaf-video-player--set-rotate (player degrees)
  "Rotate PLAYER's video output to DEGREES (0, 90, 180, 270) on libmpv."
  (let ((deg (mod (round degrees) 360)))
    (etaf-set-value (etaf-video-player--player-rotate-ref player) deg)
    (if (etaf-video-player--mpv-p player)
        (progn
          (etaf-video-player--sync-mpv-vf player)
          (etaf-video-player--flash player "画面旋转：%d°" deg))
      (etaf-video-player--flash player "画面旋转需要 libmpv 引擎"))))

(defun etaf-video-player--toggle-mirror (player)
  "Toggle horizontal mirror flip on PLAYER (libmpv)."
  (if (not (etaf-video-player--mpv-p player))
      (etaf-video-player--flash player "水平镜像需要 libmpv 引擎")
    (let ((next (not (etaf-value (etaf-video-player--player-mirror-ref player)))))
      (etaf-set-value (etaf-video-player--player-mirror-ref player) next)
      (etaf-video-player--sync-mpv-vf player)
      (etaf-video-player--flash player (if next "已开启水平镜像" "已关闭水平镜像")))))

(defun etaf-video-player--toggle-deinterlace (player)
  "Toggle deinterlacing on PLAYER (libmpv)."
  (if (not (etaf-video-player--mpv-p player))
      (etaf-video-player--flash player "去隔行需要 libmpv 引擎")
    (let ((next (not (etaf-value (etaf-video-player--player-deint-ref player)))))
      (etaf-set-value (etaf-video-player--player-deint-ref player) next)
      (etaf-video-set-property (etaf-video-player--active-handle player)
                               "deinterlace" next)
      (etaf-video-player--flash player (if next "已开启去隔行" "已关闭去隔行")))))

(defun etaf-video-player--adjust-eq (player prop delta)
  "Adjust libmpv color equalizer PROP by DELTA on PLAYER."
  (if (not (etaf-video-player--mpv-p player))
      (etaf-video-player--flash player "色彩均衡需要 libmpv 引擎")
    (let* ((ref (pcase prop
                  ('brightness (etaf-video-player--player-brightness-ref player))
                  ('contrast (etaf-video-player--player-contrast-ref player))
                  ('saturation (etaf-video-player--player-saturation-ref player))))
           (label (pcase prop
                    ('brightness "亮度") ('contrast "对比度") ('saturation "饱和度")))
           (next (max -100 (min 100 (+ (or (etaf-value ref) 0) delta)))))
      (etaf-set-value ref next)
      (etaf-video-player--sync-mpv-vf player)
      (etaf-video-player--flash player "%s：%+d" label next))))

(defun etaf-video-player--reset-video (player)
  "Reset aspect, rotation, mirror, deinterlace and color equalizer on PLAYER."
  (let ((handle (etaf-video-player--active-handle player)))
    (etaf-batch
      (etaf-set-value (etaf-video-player--player-aspect-ref player) 'auto)
      (etaf-set-value (etaf-video-player--player-rotate-ref player) 0)
      (etaf-set-value (etaf-video-player--player-mirror-ref player) nil)
      (etaf-set-value (etaf-video-player--player-deint-ref player) nil)
      (etaf-set-value (etaf-video-player--player-brightness-ref player) 0)
      (etaf-set-value (etaf-video-player--player-contrast-ref player) 0)
      (etaf-set-value (etaf-video-player--player-saturation-ref player) 0))
    (when (etaf-video-player--mpv-p player)
      (etaf-video-set-property handle "video-aspect-override" "-1")
      (etaf-video-set-property handle "vf" "")
      (etaf-video-set-property handle "deinterlace" nil))
    (unless (etaf-video-player--player-explicit-grid player)
      (etaf-video-player--sync-layout player))
    (etaf-video-player--flash player "已重置画面参数")))

(defun etaf-video-player--shift-audio-delay (player delta)
  "Shift libmpv audio delay by DELTA seconds on PLAYER."
  (if (not (etaf-video-player--mpv-p player))
      (etaf-video-player--flash player "音画延迟调节需要 libmpv 引擎")
    (let ((next (/ (round (* 10.0 (+ (or (etaf-value (etaf-video-player--player-audio-delay-ref player)) 0.0)
                                     delta)))
                   10.0)))
      (etaf-set-value (etaf-video-player--player-audio-delay-ref player) next)
      (etaf-video-set-property (etaf-video-player--active-handle player) "audio-delay" (float next))
      (etaf-video-player--flash player "音频延迟：%+.1f 秒" next))))

(defun etaf-video-player--scale-subtitle (player delta)
  "Adjust libmpv subtitle scale by DELTA on PLAYER."
  (when (etaf-video-player--mpv-p player)
    (let* ((cur (or (etaf-value (etaf-video-player--player-subtitle-scale-ref player)) 1.0))
           (next (max 0.4 (min 3.0 (/ (round (* 10.0 (+ cur delta))) 10.0)))))
      (etaf-set-value (etaf-video-player--player-subtitle-scale-ref player) next)
      (etaf-video-set-property (etaf-video-player--active-handle player) "sub-scale" (float next))
      (etaf-video-player--flash player "字幕字号：%.1fx" next))))

(defun etaf-video-player--player-set-mode (player mode)
  "Switch PLAYER to render MODE: `image', `ascii' or `color'."
  (unless (memq mode '(image ascii color))
    (user-error "Render mode must be `image', `ascii' or `color': %S" mode))
  (unless (eq mode (etaf-video-player--mode player))
    (etaf-set-value (etaf-video-player--player-mode-ref player) mode)
    (unless (etaf-video-player--player-explicit-grid player)
      (etaf-video-player--sync-layout player)))
  mode)

(defun etaf-video-player--toggle-theme ()
  "Switch the player between dark and light palettes."
  (let* ((player (etaf-video-player--current t))
         (cur (if (memq etaf-video-player-theme '(dark light))
                  etaf-video-player-theme
                (cdr (etaf-ui-app-theme-spec 'etaf-video-player))))
         (next (if (eq cur 'dark) 'light 'dark)))
    (etaf-ui-set-app-theme 'etaf-video-player next)
    (etaf-set-value (etaf-video-player--player-theme-ref player)
                    (etaf-video-player-theme-defaults next))
    (etaf-video-player--fit-fringe player)
    (when (etaf-pip-active-p etaf-video-player--pip-id)
      (etaf-pip-refresh-chrome etaf-video-player--pip-id))
    t))

(defun etaf-video-player--exit-fullscreen (player)
  "Exit Pure Fullscreen for PLAYER via `etaf-media-watch-toggle-fullscreen'."
  (let ((watch (etaf-video-player--player-watch player)))
    (etaf-media-watch-configure
     watch :buffer (etaf-video-player--player-buffer player)
     :on-fullscreen-change (lambda (_m) (etaf-video-player--sync-layout player)))
    (etaf-media-watch-toggle-fullscreen watch 'exit)))

(defun etaf-video-player--toggle-fullscreen (player &optional mode)
  "Toggle PLAYER's Pure Fullscreen MODE (`window' or `frame')."
  (let ((watch (etaf-video-player--player-watch player)))
    (etaf-media-watch-configure
     watch :buffer (etaf-video-player--player-buffer player)
     :on-fullscreen-change (lambda (_m) (etaf-video-player--sync-layout player)))
    (etaf-media-watch-toggle-fullscreen watch (or mode 'window))))

(defun etaf-video-player--pip-theme-colors ()
  "Return `etaf-pip' theme color plist derived from the active palette."
  (let ((mode etaf-video-player-theme))
    (list :bg (etaf-video-player-color :bg)
          :stage (etaf-video-player-color :stage)
          :panel (etaf-video-player-color :panel2)
          :chip (etaf-video-player-color :panel3)
          :hover (etaf-video-player-color :track)
          :ink (etaf-video-player-color :ink)
          :muted (etaf-video-player-color :muted)
          :accent (etaf-video-player-color :accent)
          :accent-soft (etaf-video-player-color :accent-soft)
          :border-inactive (if (eq mode 'light) "#CBD3E0" "#2D364A"))))

(defun etaf-video-player--pip-on-close (player)
  "Save final PiP progress and clear PLAYER's active PiP state."
  (when-let* ((st (etaf-video-player--safe-video
                   #'etaf-video-state (etaf-video-player--player-pip-handle player))))
    (etaf-video-player--player-record-position player st t))
  (etaf-set-value (etaf-video-player--player-pip-active-ref player) nil))

(defun etaf-video-player--pip-close (player &optional restore-focus)
  "Close `etaf-video-player' Picture-in-Picture window cleanly."
  (if (etaf-pip-active-p etaf-video-player--pip-id)
      (etaf-pip-close etaf-video-player--pip-id restore-focus)
    (when (etaf-value (etaf-video-player--player-pip-active-ref player))
      (etaf-video-player--pip-on-close player))))

(defun etaf-video-player--pip-return (player)
  "Close PiP and seamlessly resume playback in `*Video Player*'."
  (let* ((fr (etaf-pip-frame etaf-video-player--pip-id))
         (parent (and fr (frame-live-p fr) (frame-parent fr)))
         (st (etaf-video-player--safe-video
              #'etaf-video-state (etaf-video-player--player-pip-handle player)))
         (pos (and st (plist-get st :position)))
         (spec (etaf-video-player--spec player))
         (buf (etaf-video-player--player-buffer player)))
    (etaf-video-player--pip-close player t)
    (when (and spec (numberp pos) (> pos 0.0))
      (etaf-set-value (etaf-video-player--player-spec-ref player)
                      (plist-put (copy-sequence spec) :start (float pos))))
    (etaf-set-value (etaf-video-player--player-pip-active-ref player) nil)
    (when (and parent (frame-live-p parent))
      (select-frame-set-input-focus parent))
    (when (and buf (buffer-live-p buf))
      (switch-to-buffer buf))))

(defun etaf-video-player--player-close (player)
  "Release what PLAYER holds outside its View via `etaf-media-watch-dispose'."
  (unless (etaf-video-player--player-welcome player)
    (when-let* ((st (etaf-video-player--safe-video #'etaf-video-player--state player)))
      (etaf-video-player--player-record-position player st t)))
  (etaf-video-player--stop-timer player)
  (when-let* ((watch (etaf-video-player--player-watch player)))
    (etaf-media-watch-configure watch :buffer (etaf-video-player--player-buffer player))
    (etaf-media-watch-dispose watch))
  (when (and (fboundp 'etaf-activity-get) (etaf-activity-get 'etaf-video-player))
    (etaf-activity-remove 'etaf-video-player)))

(provide 'etaf-video-player-controls)
;;; etaf-video-player-controls.el ends here
