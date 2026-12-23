;;; etaf-bili-pip.el --- Core media controls, ASS danmaku sync, and PiP -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Progress persistence, background audio-only playback, native libass danmaku
;; synchronization, volume/speed/fullscreen primitives, and the floating
;; Picture-in-Picture (PiP) player built on `etaf-pip'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-bili-theme)
(require 'etaf-bili-service)
(require 'etaf-bili-store)
(require 'etaf-bili-model)
(require 'etaf-bili-views)
(require 'etaf-bili-watch)
(require 'etaf-bili-gallery)

(defconst etaf-bili--pip-time-ref 'bili-pip-time
  "Retained Host ref for PiP elapsed / total time readout.")

(defconst etaf-bili--pip-subtitle-ref 'bili-pip-subtitle
  "Retained Host ref for PiP optional CC subtitle strip.")

(defconst etaf-bili--pip-progress-fill-ref 'bili-pip-progress-fill
  "Retained Host ref for PiP progress fill.")

(defconst etaf-bili--pip-id 'etaf-bili
  "Shared `etaf-pip' host identifier for Bilibili.")

;;; Progress, Background Audio & Core Watch Primitives

(defun etaf-bili--save-progress (session &optional send-heartbeat)
  "Persist SESSION's current watch position locally and optionally to Bilibili."
  (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
              (bvid (plist-get src :bvid))
              (cid (plist-get src :cid))
              (pos (etaf-bili--session-watch-position session)))
    (when (> pos 1.0)
      (etaf-bili-store-progress-put bvid cid pos
                                    (etaf-bili--session-watch-duration session)
                                    (plist-get src :title))
      (when (and send-heartbeat
                 (etaf-value (etaf-bili--session-account-ref session))
                 (plist-get src :aid) (> (plist-get src :aid) 0))
        (let ((now (float-time)))
          (when (or (null (etaf-bili--session-heartbeat-at session))
                    (>= (- now (etaf-bili--session-heartbeat-at session)) 15.0))
            (setf (etaf-bili--session-heartbeat-at session) now)
            (etaf-bili-client-call
             (etaf-bili--session-client session)
             (list :op :heartbeat :aid (plist-get src :aid)
                   :cid cid :played-time pos)
             #'ignore)))))))

(defun etaf-bili--bg-audio-stop (session)
  "Stop SESSION's background audio-only ffplay process."
  (when-let* ((proc (etaf-bili--session-audio-bg-process session)))
    (when (process-live-p proc)
      (delete-process proc))
    (when-let* ((buf (process-buffer proc)))
      (when (buffer-live-p buf) (kill-buffer buf)))
    (setf (etaf-bili--session-audio-bg-process session) nil)))

(defun etaf-bili--bg-audio-start (session &optional start-pos)
  "Start ffplay in audio-only mode for SESSION's active watch source."
  (etaf-bili--bg-audio-stop session)
  (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
              (target (or (plist-get src :audio-url) (plist-get src :url)))
              (prog (executable-find etaf-video-ffplay-program)))
    (let* ((pos (max 0.0 (float (or start-pos (etaf-bili--session-watch-position session) 0.0))))
           (spd (etaf-value (etaf-bili--session-watch-speed-ref session)))
           (vol (if (etaf-value (etaf-bili--session-watch-audio-ref session))
                    (etaf-value (etaf-bili--session-watch-volume-ref session))
                  0))
           (headers (format "Referer: %s\r\n" etaf-bili--referer))
           (buf (generate-new-buffer " *etaf-bili-audio*"))
           (cmd (append (list prog "-nodisp" "-autoexit" "-hide_banner" "-loglevel" "error"
                              "-volume" (number-to-string (round vol)))
                        (when (> pos 0) (list "-ss" (format "%.3f" pos)))
                        (when (and (numberp spd) (/= spd 1))
                          (list "-af" (format "atempo=%s" spd)))
                        (list "-user_agent" etaf-bili--user-agent
                              "-headers" headers
                              "-reconnect" "1" "-reconnect_streamed" "1"
                              "-reconnect_delay_max" "5"
                              "-probesize" "32768" "-analyzeduration" "200000"
                              target)))
           (proc (condition-case nil
                     (make-process
                      :name "etaf-bili-bg-audio"
                      :command cmd :buffer buf
                      :coding '(no-conversion . no-conversion)
                      :connection-type 'pipe :noquery t
                      :sentinel
                      (lambda (p _ev)
                        (when (memq (process-status p) '(exit signal))
                          (when (buffer-live-p (process-buffer p))
                            (kill-buffer (process-buffer p)))
                          (when (eq p (etaf-bili--session-audio-bg-process session))
                            (setf (etaf-bili--session-audio-bg-process session) nil)
                            (unless (etaf-bili--session-disposed session)
                              (etaf-set-value
                               (etaf-bili--session-watch-playing-ref session) nil))))))
                   (file-error (when (buffer-live-p buf) (kill-buffer buf)) nil))))
      (when proc
        (setf (etaf-bili--session-audio-bg-process session) proc
              (etaf-bili--session-audio-bg-base session) pos
              (etaf-bili--session-audio-bg-stamp session) (float-time)
              (etaf-bili--session-watch-position session) pos)
        (etaf-set-value (etaf-bili--session-watch-playing-ref session) t)))))

(defun etaf-bili--bg-audio-toggle (session)
  "Toggle background audio-only playback in SESSION."
  (if (etaf-bili--session-audio-bg-process session)
      (progn
        (etaf-bili--save-progress session t)
        (etaf-bili--bg-audio-stop session)
        (etaf-set-value (etaf-bili--session-watch-playing-ref session) nil))
    (etaf-bili--bg-audio-start session (etaf-bili--session-watch-position session))))

(defun etaf-bili--watch-sync-bg-audio (session)
  "Restart background audio process when SESSION is in audio-only mode."
  (when (and (etaf-value (etaf-bili--session-watch-audio-only-ref session))
             (etaf-bili--session-audio-bg-process session))
    (etaf-bili--bg-audio-start session (etaf-bili--session-watch-position session))))

(defun etaf-bili--watch-toggle-audio (session)
  "Mute or unmute Watch audio via `etaf-media-watch-toggle-mute'."
  (let ((muted (etaf-media-watch-toggle-mute (etaf-bili--session-watch session))))
    (etaf-bili-store-pref-put "audio" (not muted))
    (etaf-bili--watch-sync-bg-audio session)))

(defun etaf-bili--watch-volume-delta (session delta)
  "Adjust Watch volume by DELTA (0..100) via `etaf-media-watch-set-volume'."
  (let* ((watch (etaf-bili--session-watch session))
         (was-audio (etaf-value (etaf-bili--session-watch-audio-ref session)))
         (next (etaf-media-watch-set-volume watch delta t)))
    (when (and (> next 0) (not was-audio))
      (etaf-bili-store-pref-put "audio" t))
    (etaf-bili-store-pref-put "volume" next)
    (etaf-bili--watch-sync-bg-audio session)
    (etaf-bili--toast session (format "音量：%d%%" next) 'info)))

(defun etaf-bili--watch-set-speed (session speed)
  "Set Watch playback speed via `etaf-media-watch-set-speed'."
  (let ((next (etaf-media-watch-set-speed (etaf-bili--session-watch session) speed)))
    (etaf-bili-store-pref-put "speed" next)
    (etaf-bili--watch-sync-bg-audio session)
    (etaf-bili--toast session (format "倍速：%gx" next) 'info)))

(defun etaf-bili--watch-cycle-speed (session)
  "Cycle Watch playback speed through `etaf-bili--speeds'."
  (etaf-bili--watch-set-speed session 'cycle))

(defun etaf-bili--watch-step-speed (session delta)
  "Step Watch playback speed up (+1) or down (-1)."
  (etaf-bili--watch-set-speed session (if (>= delta 0) 'up 'down)))

(defun etaf-bili--watch-configure (session)
  "Bind SESSION's live buffer and fullscreen sync callback on its watch."
  (etaf-media-watch-configure
   (etaf-bili--session-watch session)
   :buffer (etaf-bili--session-buffer session)
   :on-fullscreen-change
   (lambda (_m)
     (unless (etaf-bili--session-disposed session)
       (etaf-bili--sync-viewport session nil t)))))

(defun etaf-bili--watch-exit-fullscreen (session)
  "Exit Pure Fullscreen for SESSION via `etaf-media-watch-toggle-fullscreen'."
  (etaf-media-watch-toggle-fullscreen (etaf-bili--watch-configure session) 'exit))

(defun etaf-bili--watch-toggle-fullscreen (session &optional mode)
  "Toggle SESSION's Pure Fullscreen MODE (`window' or `frame')."
  (etaf-media-watch-toggle-fullscreen
   (etaf-bili--watch-configure session) (or mode 'window)))

(defun etaf-bili--watch-toggle-theater (session)
  "Toggle wide theater mode (hides/shows right side panel)."
  (if (etaf-value (etaf-bili--session-watch-fullscreen-ref session))
      (progn
        (etaf-bili--watch-exit-fullscreen session)
        (etaf-set-value (etaf-bili--session-watch-theater-ref session) t))
    (etaf-update-value (etaf-bili--session-watch-theater-ref session) #'not)))

(defun etaf-bili--watch-stop-timer (session)
  "Cancel SESSION's 250ms watch HUD timer."
  (when-let* ((tm (etaf-bili--session-watch-timer session)))
    (cancel-timer tm)
    (setf (etaf-bili--session-watch-timer session) nil)))

;;; Native libass Danmaku Synchronization

(defun etaf-bili--watch-dm-options (session)
  "Return SESSION's current ASS danmaku compilation options plist."
  (list :area (etaf-value (etaf-bili--session-watch-dm-area-ref session))
        :opacity (etaf-value (etaf-bili--session-watch-dm-opacity-ref session))
        :font-size (etaf-value (etaf-bili--session-watch-dm-size-ref session))
        :density (etaf-value (etaf-bili--session-watch-dm-density-ref session))
        :show-scroll (etaf-value (etaf-bili--session-watch-dm-scroll-ref session))
        :show-top (etaf-value (etaf-bili--session-watch-dm-top-ref session))
        :show-bottom (etaf-value (etaf-bili--session-watch-dm-bottom-ref session))))

(defun etaf-bili--watch-dm-cleanup (session)
  "Remove SESSION's temporary ASS danmaku file and clear load state."
  (when-let* ((file (etaf-bili--session-watch-dm-ass-file session)))
    (etaf-bili--safe-delete-file file)
    (setf (etaf-bili--session-watch-dm-ass-file session) nil))
  (setf (etaf-bili--session-watch-dm-loaded-ass session) nil
        (etaf-bili--session-pip-dm-loaded-ass session) nil))

(defun etaf-bili--watch-dm-compile (session &optional force)
  "Compile SESSION's danmaku list into a temporary `.ass' file and return path.
Reuses an existing compiled file unless FORCE is non-nil."
  (let* ((entries (etaf-value (etaf-bili--session-watch-danmaku-list-ref session)))
         (existing (etaf-bili--session-watch-dm-ass-file session)))
    (cond
     ((null entries) nil)
     ((and (not force) existing (file-exists-p existing)) existing)
     (t
      (let ((path (or existing
                      (make-temp-file (format "etaf-bili-dm-%d-" (emacs-pid))
                                      nil ".ass"))))
        (setf (etaf-bili--session-watch-dm-ass-file session) path)
        (etaf-bili--danmaku-write-ass entries path
                                      (etaf-bili--watch-dm-options session)))))))

(defun etaf-bili--watch-dm-sync-handle (session handle enabled &optional reload pip-p)
  "Attach or toggle SESSION's ASS danmaku on live libmpv HANDLE.
When ENABLED is non-nil, ensures the compiled `.ass' track is loaded and
visible; when nil, hides the track via `sub-visibility' with zero layout
shift.  RELOAD forces re-attaching after danmaku display settings change."
  (when handle
    (let* ((st (etaf-bili--video-state handle))
           (mpv-ready (and st (eq (plist-get st :engine) 'mpv)
                           (> (or (plist-get st :presented) 0) 0))))
      (when mpv-ready
        (let* ((loaded (if pip-p
                           (etaf-bili--session-pip-dm-loaded-ass session)
                         (etaf-bili--session-watch-dm-loaded-ass session)))
               (same-handle (and (consp loaded) (eq (car loaded) handle)))
               (path (when (or enabled reload same-handle)
                       (etaf-bili--watch-dm-compile session reload))))
          (cond
           ((and path reload same-handle)
            (etaf-bili--video-call handle #'etaf-video-command "sub-remove")
            (etaf-bili--video-call handle #'etaf-video-command "sub-add" path "select")
            (if pip-p
                (setf (etaf-bili--session-pip-dm-loaded-ass session) (cons handle path))
              (setf (etaf-bili--session-watch-dm-loaded-ass session) (cons handle path))))
           ((and path (not same-handle))
            (when (eql 0 (etaf-bili--video-call
                          handle #'etaf-video-command "sub-add" path "select"))
              (if pip-p
                  (setf (etaf-bili--session-pip-dm-loaded-ass session) (cons handle path))
                (setf (etaf-bili--session-watch-dm-loaded-ass session) (cons handle path))))))
          (etaf-bili--video-call
           handle #'etaf-video-set-property "sub-visibility" (and enabled t)))))))

;;; Floating Picture-in-Picture (PiP)

(defun etaf-bili--pip-theme-colors ()
  "Return theme color plist for `etaf-pip-open'."
  (let ((mode (etaf-value etaf-bili--theme-mode-ref)))
    (list :bg (etaf-bili-color :bg mode)
          :panel (etaf-bili-color :panel2 mode)
          :chip (etaf-bili-color :panel3 mode)
          :hover (etaf-bili-color :hover mode)
          :ink (etaf-bili-color :ink mode)
          :muted (etaf-bili-color :muted mode)
          :accent (etaf-bili-color :accent mode)
          :accent-soft (etaf-bili-color :accent-soft mode)
          :border-inactive (if (eq mode 'light) "#CBD3E0" "#2D364A"))))

(defun etaf-bili--pip-apply-theme (_session)
  "Repaint Bilibili's PiP chrome when Dark/Light mode changes."
  (when (etaf-pip-active-p etaf-bili--pip-id)
    (etaf-pip-refresh-chrome etaf-bili--pip-id)))

(defun etaf-bili--pip-canvas-fit (source cols rows cw lh)
  "Fit SOURCE aspect inside COLS by ROWS via `etaf-media-watch-fit-canvas'."
  (etaf-media-watch-fit-canvas source cols rows cw lh))

(defun etaf-bili--pip-cycle-size (_session)
  "Cycle PiP window size among Small, Medium and Large."
  (etaf-pip-cycle-size etaf-bili--pip-id))

(defun etaf-bili--pip-cycle-corner (_session)
  "Snap PiP clockwise to the next parent-frame corner."
  (etaf-pip-cycle-corner etaf-bili--pip-id))

(defun etaf-bili--pip-toggle-cc (session)
  "Toggle CC subtitle strip inside PiP."
  (etaf-update-value (etaf-bili--session-pip-cc-ref session) #'not))

(defun etaf-bili--pip-toggle-danmaku (session)
  "Toggle native libass danmaku inside PiP without layout shift."
  (let ((next (not (etaf-value (etaf-bili--session-pip-dm-ref session)))))
    (etaf-set-value (etaf-bili--session-pip-dm-ref session) next)
    (etaf-bili--watch-dm-sync-handle
     session (etaf-bili--session-pip-handle session) next nil t)))

(defun etaf-bili--pip-seek (session seconds)
  "Seek active PiP video to SECONDS and update PiP HUD."
  (when-let* ((h (etaf-bili--session-pip-handle session)))
    (let* ((dur (etaf-bili--session-watch-duration session))
           (target (max 0.0 (if (> dur 0) (min (float seconds) dur) (float seconds)))))
      (setf (etaf-bili--session-watch-position session) target)
      (etaf-bili--video-call h #'etaf-video-seek target)
      (etaf-bili--save-progress session))))

(defun etaf-bili--pip-on-close (session)
  "Save latest PiP progress and clear SESSION's PiP refs when host closes."
  (when-let* ((h (etaf-bili--session-pip-handle session))
              (st (etaf-bili--video-state h))
              (pos (plist-get st :position)))
    (when (and (numberp pos) (> pos 0.0))
      (setf (etaf-bili--session-watch-position session) (float pos))
      (etaf-bili--save-progress session t)))
  (setf (etaf-bili--session-pip-handle session) nil
        (etaf-bili--session-pip-backup-index session) 0
        (etaf-bili--session-pip-refresh-tried session) nil
        (etaf-bili--session-pip-dm-loaded-ass session) nil)
  (etaf-batch
    (etaf-set-value (etaf-bili--session-pip-src-ref session) nil)
    (etaf-set-value (etaf-bili--session-pip-buffering-ref session) nil)
    (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
    (etaf-set-value (etaf-bili--session-pip-active-ref session) nil)))

(defun etaf-bili--pip-close (session &optional restore-focus)
  "Close SESSION's Picture-in-Picture floating frame cleanly."
  (if (etaf-pip-active-p etaf-bili--pip-id)
      (etaf-pip-close etaf-bili--pip-id restore-focus)
    (when (or (etaf-bili--session-pip-handle session)
              (etaf-value (etaf-bili--session-pip-active-ref session)))
      (etaf-bili--pip-on-close session))))

(defun etaf-bili--pip-return (session)
  "Close PiP and seamlessly resume playback in `*Bili*' Watch View."
  (let* ((fr (etaf-pip-frame etaf-bili--pip-id))
         (parent (and fr (frame-live-p fr) (frame-parent fr)))
         (pos (or (when-let* ((h (etaf-bili--session-pip-handle session))
                              (st (etaf-bili--video-state h)))
                    (plist-get st :position))
                  (etaf-bili--session-watch-position session)
                  0.0)))
    (etaf-bili--pip-close session t)
    (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session))))
      (setf (etaf-bili--session-watch-position session) (float pos)
            (etaf-bili--session-watch-dm-loaded-ass session) nil)
      (etaf-batch
        (etaf-set-value (etaf-bili--session-watch-source-ref session)
                        (plist-put (copy-sequence src) :start (float pos)))
        (etaf-set-value (etaf-bili--session-watch-audio-only-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-playing-ref session) t)
        (etaf-set-value (etaf-bili--session-view-mode-ref session) 'watch))
      (when (and parent (frame-live-p parent))
        (select-frame-set-input-focus parent))
      (when-let* ((buf (etaf-bili--session-buffer session))
                  ((buffer-live-p buf)))
        (switch-to-buffer buf)))))

(defun etaf-bili--url-expired-p (url &optional margin)
  "Return non-nil when Bilibili CDN URL's `deadline=' timestamp is expired."
  (when (and (stringp url)
             (string-match "[?&]deadline=\\([0-9]+\\)" url))
    (let ((dl (string-to-number (match-string 1 url))))
      (and (> dl 0) (< (- dl (or margin 180)) (float-time))))))

(defun etaf-bili--pip-refresh-stream (session pos)
  "Re-fetch fresh Bilibili stream URLs for SESSION's PiP and resume at POS."
  (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
              (bvid (plist-get src :bvid)))
    (let ((cid (plist-get src :cid))
          (qn (plist-get src :quality-id))
          (target-pos (float (max 0.0 (or pos 0.0)))))
      (etaf-batch
        (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
        (etaf-set-value (etaf-bili--session-pip-buffering-ref session) t))
      (etaf-bili-client-call
       (etaf-bili--session-client session)
       (append (list :op :play :bvid bvid)
               (when cid (list :cid cid))
               (when qn (list :qn qn)))
       (lambda (reply)
         (unless (or (etaf-bili--session-disposed session)
                     (not (etaf-pip-active-p etaf-bili--pip-id)))
           (if-let* ((fresh (plist-get reply :ok)))
               (let ((pip-fresh (plist-put (copy-sequence fresh) :start target-pos)))
                 (setf (etaf-bili--session-pip-backup-index session) 0
                       (etaf-bili--session-pip-dm-loaded-ass session) nil)
                 (etaf-batch
                   (etaf-set-value (etaf-bili--session-watch-source-ref session) fresh)
                   (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
                   (etaf-set-value (etaf-bili--session-pip-buffering-ref session) nil)
                   (etaf-set-value (etaf-bili--session-pip-playing-ref session) t)
                   (etaf-set-value (etaf-bili--session-pip-src-ref session) pip-fresh))
                 (etaf-pip-refresh-chrome etaf-bili--pip-id))
             (etaf-batch
               (etaf-set-value (etaf-bili--session-pip-buffering-ref session) nil)
               (etaf-set-value (etaf-bili--session-pip-playing-ref session) nil)
               (etaf-set-value (etaf-bili--session-pip-error-ref session)
                               (or (plist-get reply :error) "无法刷新视频流"))))))))))

(defun etaf-bili--pip-failover-or-refresh (session err)
  "Recover SESSION's PiP stream from ERR via backup CDN or fresh `:play' URL."
  (let* ((cur (or (etaf-value (etaf-bili--session-pip-src-ref session))
                  (etaf-value (etaf-bili--session-watch-source-ref session))))
         (pos (etaf-bili--session-watch-position session))
         (backups (and cur (plist-get cur :backup-urls)))
         (audio-backups (and cur (plist-get cur :audio-backup-urls)))
         (bidx (or (etaf-bili--session-pip-backup-index session) 0)))
    (cond
     ((and cur (< bidx (length backups)))
      (let ((updated (copy-sequence cur)))
        (setf (etaf-bili--session-pip-backup-index session) (1+ bidx)
              (etaf-bili--session-pip-dm-loaded-ass session) nil)
        (setq updated (plist-put updated :url (nth bidx backups)))
        (setq updated (plist-put updated :start (float (max 0.0 pos))))
        (when (and audio-backups (< bidx (length audio-backups)))
          (setq updated (plist-put updated :audio-url (nth bidx audio-backups))))
        (etaf-batch
          (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
          (etaf-set-value (etaf-bili--session-pip-buffering-ref session) t)
          (etaf-set-value (etaf-bili--session-pip-playing-ref session) t)
          (etaf-set-value (etaf-bili--session-pip-src-ref session) updated))))
     ((and cur (plist-get cur :bvid)
           (not (etaf-bili--session-pip-refresh-tried session)))
      (setf (etaf-bili--session-pip-refresh-tried session) t)
      (etaf-bili--pip-refresh-stream session pos))
     (t
      (etaf-batch
        (etaf-set-value (etaf-bili--session-pip-buffering-ref session) nil)
        (etaf-set-value (etaf-bili--session-pip-playing-ref session) nil)
        (etaf-set-value (etaf-bili--session-pip-error-ref session)
                        (or err "播放连接失败")))))))

(defun etaf-bili--pip-toggle-play (session)
  "Toggle play/pause inside SESSION's PiP, or retry immediately if errored."
  (let* ((ph (etaf-bili--session-pip-handle session))
         (st (etaf-bili--video-state ph))
         (err (or (etaf-value (etaf-bili--session-pip-error-ref session))
                  (and st (plist-get st :error))))
         (stalled (or (null st)
                      (and (plist-get st :ended)
                           (= 0 (or (plist-get st :presented) 0))))))
    (if (or err stalled)
        (let ((pos (etaf-bili--session-watch-position session)))
          (setf (etaf-bili--session-pip-refresh-tried session) nil
                (etaf-bili--session-pip-backup-index session) 0)
          (if (plist-get (etaf-value (etaf-bili--session-watch-source-ref session)) :bvid)
              (etaf-bili--pip-refresh-stream session pos)
            (when-let* ((cur (etaf-value (etaf-bili--session-pip-src-ref session))))
              (etaf-batch
                (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
                (etaf-set-value (etaf-bili--session-pip-playing-ref session) t)
                (etaf-set-value (etaf-bili--session-pip-src-ref session)
                                (plist-put (copy-sequence cur) :start (float pos)))))))
      (etaf-bili--video-call ph #'etaf-video-toggle-playback)
      (let* ((after (etaf-bili--video-state ph))
             (now-playing (and after (plist-get after :playing) t)))
        (etaf-set-value (etaf-bili--session-pip-playing-ref session) now-playing)
        (etaf-set-value (etaf-bili--session-watch-playing-ref session) now-playing)))))

(defun etaf-bili--pip-publish-hud (session pos dur)
  "Push Retained Host updates to SESSION's active PiP buffer."
  (when-let* ((pbuf (etaf-pip-buffer etaf-bili--pip-id))
              ((buffer-live-p pbuf))
              (prt (etaf-runtime-for-buffer pbuf))
              ((etaf-runtime-mounted-p prt)))
    (let* ((bounds (etaf-pip-bounds etaf-bili--pip-id))
           (cols (or (plist-get bounds :cols) 58))
           (full-time (>= cols 52))
           (show-time (>= cols 30))
           (t-str (etaf-bili--clock pos))
           (d-str (etaf-bili--clock dur))
           (disp-time (cond (full-time (format "%s / %s" t-str d-str))
                            (show-time t-str) (t "")))
           (prev-t (etaf-bili--session-pip-time-text session))
           (prev-d (etaf-bili--session-pip-duration-text session))
           (prev-disp (cond (full-time (format "%s / %s" prev-t prev-d))
                            (show-time prev-t) (t "")))
           (cues (etaf-bili--session-watch-subtitle-cues session))
           (sub-line (let ((cue (etaf-bili-subtitle-at cues pos)))
                       (if cue (concat "CC  " cue) "")))
           (prev-sub (etaf-bili--session-pip-subtitle-text session))
           (pct (if (> dur 0) (max 0.0 (min 100.0 (* 100.0 (/ pos dur)))) 0.0))
           (updates nil))
      (setf (etaf-bili--session-pip-time-text session) t-str
            (etaf-bili--session-pip-duration-text session) d-str
            (etaf-bili--session-pip-subtitle-text session) sub-line)
      (when (and (not (etaf-value (etaf-bili--session-pip-buffering-ref session)))
                 (not (equal disp-time prev-disp))
                 (etaf-runtime-host-props-for prt etaf-bili--pip-time-ref))
        (push (cons etaf-bili--pip-time-ref disp-time) updates))
      (when (and (not (equal sub-line prev-sub))
                 (etaf-runtime-host-props-for prt etaf-bili--pip-subtitle-ref))
        (push (cons etaf-bili--pip-subtitle-ref sub-line) updates))
      (etaf-bili--runtime-update-hosts prt updates)
      (let ((cur-pct (etaf-value (etaf-bili--session-pip-progress-ref session))))
        (when (or (not (numberp cur-pct))
                  (>= (abs (- pct cur-pct)) 0.2)
                  (and (= pct 0.0) (/= cur-pct 0.0))
                  (and (= pct 100.0) (/= cur-pct 100.0)))
          (etaf-set-value (etaf-bili--session-pip-progress-ref session) pct))))))

(defun etaf-bili--pip-keys (session on-toggle on-prev on-next)
  "Build PiP key binding list for SESSION."
  (let ((on-seek-by (lambda (delta)
                      (etaf-bili--pip-seek
                       session (+ (etaf-bili--session-watch-position session) delta)))))
    (etaf-media-watch-keys
     (etaf-bili--session-watch session)
     :on-prev on-prev :on-next on-next
     :on-cc (lambda () (etaf-bili--pip-toggle-cc session))
     :on-close (lambda () (etaf-bili--pip-close session t))
     :extra (list
             (list "SPC" on-toggle "播停")
             (list "j" (lambda () (funcall on-seek-by -10)) "快退 10 秒")
             (list "l" (lambda () (funcall on-seek-by 10)) "快进 10 秒")
             (list "[" (lambda () (etaf-bili--watch-volume-delta session -10)) "降低音量")
             (list "]" (lambda () (etaf-bili--watch-volume-delta session 10)) "提高音量")
             (list "m" (lambda () (etaf-bili--watch-toggle-audio session)) "静音")
             (list "+" (lambda () (etaf-bili--watch-step-speed session 1)) "加速")
             (list "=" (lambda () (etaf-bili--watch-step-speed session 1)) "加速")
             (list "-" (lambda () (etaf-bili--watch-step-speed session -1)) "减速")
             (list "." (lambda () (etaf-bili--watch-cycle-speed session)) "切换倍速")
             (list "d" (lambda () (etaf-bili--pip-toggle-danmaku session)) "开关弹幕")
             (list "s" (lambda () (etaf-bili--pip-cycle-size session)) "切换窗口大小")
             (list "p" (lambda () (etaf-bili--pip-cycle-corner session)) "换角停靠")
             (list "r" (lambda () (etaf-bili--pip-return session)) "回主界面")
             (list "b" (lambda () (etaf-bili--pip-return session)) "回主界面")
             (list "v" (lambda () (etaf-bili--pip-close session t)) "关闭画中画")))))

(etaf-define-component etaf-bili--pip-stage
    (&key session pip-src handle cols vrows canvas play-err on-toggle)
  "Adaptive PiP video stage preserving stable `etaf-video' mount path."
  :render
  (let* ((vpad-top (max 0 (/ (- vrows (cdr canvas)) 2)))
         (vpad-bot (max 0 (- vrows (cdr canvas) vpad-top))))
    (etaf-view
     (column :width 'stretch :height (list 'lh vrows) :item-gap '(lh 0)
             :tab-index -1 :background-color "#050607" :overflow 'hidden
             :border-top (etaf-bili--border (etaf-bili-color :line))
             :on-press on-toggle
       (box :if (and (not play-err) pip-src (> vpad-top 0))
            :width 'stretch :height (list 'lh vpad-top)
            :background-color "#050607")
       (flex :width 'stretch
             :height (list 'lh (if (and (not play-err) pip-src) (cdr canvas) vrows))
             :align-items 'center :justify-content 'center
             :background-color (if play-err (etaf-bili-color :panel2) "#050607")
             :overflow 'hidden
         (column :if play-err
                 :width (list 'ch (max 16 (- cols 6)))
                 :padding '((lh 1) (ch 2)) :item-gap '(lh 1) :cross-align 'center
                 :background-color (etaf-bili-color :danger-bg)
                 :border (etaf-bili--border (etaf-bili-color :danger))
           (text :color (etaf-bili-color :danger) :font-weight 'bold
             (expr (etaf-bili--truncate (format "播放异常：%s" play-err)
                                        (max 10 (- cols 10)))))
           (etaf-button :label "重试续播" :variant 'primary :on-press on-toggle))
         (box :if (and (not play-err) (null pip-src))
              :padding '((lh 0) (ch 1)) :color (etaf-bili-color :muted)
           (text "··· 正在获取视频流…"))
         (etaf-video :if (and (not play-err) pip-src)
                     :src pip-src :columns (car canvas) :rows (cdr canvas)
                     :handle handle
                     :audio (etaf-bili--session-watch-audio-ref session)
                     :volume (etaf-bili--session-watch-volume-ref session)
                     :speed (etaf-bili--session-watch-speed-ref session)
                     :autoplay t))
       (box :if (and (not play-err) pip-src (> vpad-bot 0))
            :width 'stretch :height (list 'lh vpad-bot)
            :background-color "#050607")))))

(etaf-define-component etaf-bili--pip-view (&key session src-ref handle on-step)
  "Reactive floating Picture-in-Picture player adapting to any window geometry."
  :render
  (let* ((_mode (etaf-value etaf-bili--theme-mode-ref))
         (pip-src (etaf-value src-ref))
         (bounds (or (etaf-pip-bounds etaf-bili--pip-id)
                     '(:width-px 464 :height-px 288 :cols 58 :rows 18 :cell-w 8 :cell-h 16)))
         (px-w (plist-get bounds :width-px))
         (cols (plist-get bounds :cols))
         (rows (plist-get bounds :rows))
         (cw (plist-get bounds :cell-w))
         (lh (plist-get bounds :cell-h))
         (hpad-cols (if (< cols 52) 1 2))
         (cc-on (and (etaf-value (etaf-bili--session-pip-cc-ref session)) t))
         (dm-on (and (etaf-value (etaf-bili--session-pip-dm-ref session)) t))
         (show-cc (and cc-on (>= rows 9)))
         (vrows (max 2 (- rows (if show-cc 1 0) (if (>= rows 8) 3 2))))
         (playing (etaf-value (etaf-bili--session-pip-playing-ref session)))
         (buffering (etaf-value (etaf-bili--session-pip-buffering-ref session)))
         (play-err (etaf-value (etaf-bili--session-pip-error-ref session)))
         (audio-on (etaf-value (etaf-bili--session-watch-audio-ref session)))
         (vol (etaf-value (etaf-bili--session-watch-volume-ref session)))
         (spd (etaf-value (etaf-bili--session-watch-speed-ref session)))
         (canvas (etaf-bili--pip-canvas-fit
                  (or pip-src '(:width 16 :height 9)) cols vrows cw lh))
         (time-txt (cond
                    (buffering (if (< cols 44) "···" "··· 缓冲中"))
                    ((>= cols 52)
                     (format "%s / %s"
                             (etaf-bili--session-pip-time-text session)
                             (etaf-bili--session-pip-duration-text session)))
                    ((>= cols 30) (etaf-bili--session-pip-time-text session))
                    (t "")))
         (on-toggle (lambda () (etaf-bili--pip-toggle-play session)))
         (on-prev (lambda () (when on-step (funcall on-step -1))))
         (on-next (lambda () (when on-step (funcall on-step 1)))))
    (etaf-view
     (column :width (list 'px px-w) :height (list 'lh rows)
             :item-gap '(lh 0) :overflow 'hidden
             :background-color "#050607" :color (etaf-bili-color :ink)
             :keys (etaf-bili--pip-keys session on-toggle on-prev on-next)
             :on-dismiss (lambda () (etaf-bili--pip-close session t))
       (etaf-bili--pip-stage
        :session session :pip-src pip-src :handle handle
        :cols cols :vrows vrows :canvas canvas
        :play-err play-err :on-toggle on-toggle)
       (box :if show-cc :width 'stretch :height '(lh 1)
            :padding (list '(lh 0) (list 'ch hpad-cols)) :text-align 'center
            :overflow 'hidden :wrap-mode 'none
            :background-color "#080A0F" :color "#F4F6FA"
         (text :ref etaf-bili--pip-subtitle-ref
               :id (symbol-name etaf-bili--pip-subtitle-ref)
           (expr (etaf-bili--session-pip-subtitle-text session))))
       (etaf-bili--cinema-deck
        :px-w px-w :cols cols :rows rows :cw cw
        :playing playing :buffering buffering :audio-on audio-on :vol vol :spd spd
        :cc-on cc-on :dm-on dm-on
        :progress-ref (etaf-bili--session-pip-progress-ref session)
        :progress-fill-ref etaf-bili--pip-progress-fill-ref
        :progress-id 'bili-pip-progress
        :time-ref etaf-bili--pip-time-ref :time-text time-txt
        :on-seek (lambda (pct)
                   (let ((dur (etaf-bili--session-watch-duration session)))
                     (when (> dur 0)
                       (etaf-bili--pip-seek session (* dur (/ pct 100.0))))))
        :on-toggle on-toggle :on-prev on-prev :on-next on-next
        :on-toggle-audio (lambda () (etaf-bili--watch-toggle-audio session))
        :on-cycle-speed (lambda () (etaf-bili--watch-cycle-speed session))
        :on-toggle-cc (lambda () (etaf-bili--pip-toggle-cc session))
        :on-toggle-dm (lambda () (etaf-bili--pip-toggle-danmaku session)))))))

(provide 'etaf-bili-pip)
;;; etaf-bili-pip.el ends here
