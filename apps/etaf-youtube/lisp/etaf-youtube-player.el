;;; etaf-youtube-player.el --- Playback, HUD polling, streams, and subtitles -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Playback engine orchestration for `etaf-youtube': stream resolution and
;; caching, failover, background audio-only mode, 200ms Retained Host HUD
;; updates, Live Activity publishing, playback controls, and O(log N)
;; multi-track subtitle lookup.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-media)
(require 'etaf-youtube-images)
(require 'etaf-youtube-service)
(require 'etaf-youtube-store)
(require 'etaf-youtube-state)

(defvar etaf-youtube--step-queue-fn nil
  "Callback `(APP DELTA &optional FROM-END)' advancing playback queue.")

;;; ---------------------------------------------------------------------------
;;; Background audio-only playback & teardown
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--bg-audio-stop (app)
  "Stop any background audio-only process owned by APP."
  (when-let* ((proc (plist-get app :bg-audio-proc)))
    (when (process-live-p proc)
      (delete-process proc))
    (etaf-youtube--set app :bg-audio-proc nil))
  (etaf-youtube--set app :bg-audio-start-wall nil))

(defun etaf-youtube--bg-audio-position (app)
  "Return estimated playback seconds for APP's background audio process."
  (let ((base (float (or (plist-get app :bg-audio-base-pos) 0.0)))
        (wall (plist-get app :bg-audio-start-wall))
        (spd (float (or (etaf-youtube--read app :speed) 1.0)))
        (dur (float (or (plist-get app :live-duration) 0.0))))
    (if (and wall (etaf-youtube--read app :playing))
        (let ((pos (+ base (* (- (float-time) wall) spd))))
          (if (> dur 0) (min pos dur) pos))
      base)))

(defun etaf-youtube--bg-audio-start (app &optional start-sec)
  "Start lightweight background audio-only playback for APP at START-SEC."
  (etaf-youtube--bg-audio-stop app)
  (when-let* ((src (etaf-youtube-media-src app)))
    (let* ((target (or (plist-get src :audio-url) (plist-get src :url)))
           (pos (float (max 0 (or start-sec (plist-get app :live-position) 0))))
           (vol (or (etaf-youtube--read app :volume) 100))
           (spd (or (etaf-youtube--read app :speed) 1))
           (muted (etaf-youtube--read app :muted))
           (proxy (plist-get src :proxy))
           (ua (cdr (assoc "User-Agent" (plist-get src :headers))))
           (mpv (executable-find "mpv"))
           (ffplay (executable-find "ffplay"))
           (cmd
            (cond
             (mpv
              (append
               (list mpv "--no-config" "--no-video" "--terminal=no" "--ytdl=no"
                     (format "--start=%.2f" pos)
                     (format "--volume=%d" (if muted 0 vol))
                     (format "--speed=%g" spd)
                     "--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
               (when proxy (list (format "--http-proxy=%s" proxy)))
               (when ua (list (format "--user-agent=%s" ua)))
               (list target)))
             (ffplay
              (append
               (list ffplay "-nodisp" "-autoexit" "-loglevel" "error"
                     "-ss" (format "%.2f" pos)
                     "-volume" (number-to-string (if muted 0 vol)))
               (when proxy (list "-http_proxy" proxy))
               (when ua (list "-user_agent" ua))
               (list target)))
             (t nil))))
      (if (null cmd)
          (etaf-youtube--note app "未找到 mpv 或 ffplay，无法开启纯音频后台模式" 'danger)
        (let ((proc (make-process :name "etaf-youtube-bg-audio"
                                  :command cmd
                                  :connection-type 'pipe
                                  :noquery t)))
          (etaf-youtube--set app :bg-audio-proc proc)
          (etaf-youtube--set app :bg-audio-base-pos pos)
          (etaf-youtube--set app :bg-audio-start-wall (float-time))
          (etaf-youtube--set app :live-position pos)
          (etaf-youtube--write app :playing t))))))

(defun etaf-youtube-destroy (app)
  "Release APP's transport, downloads, timers, audio and store."
  (etaf-youtube--record-resume app t)
  (when-let* ((watch (plist-get app :watch)))
    (etaf-media-watch-configure watch :buffer (plist-get app :buffer))
    (etaf-media-watch-dispose watch))
  (etaf-youtube--stop-player-timer app)
  (etaf-youtube--bg-audio-stop app)
  (when-let* ((timer (plist-get app :toast-timer)))
    (cancel-timer timer)
    (etaf-youtube--set app :toast-timer nil))
  (when (and (fboundp 'etaf-activity-get) (etaf-activity-get 'etaf-youtube))
    (etaf-activity-remove 'etaf-youtube))
  (when-let* ((svc (plist-get app :service)))
    (etaf-youtube-service-cancel svc)
    (etaf-youtube-service-close svc))
  (when-let* ((imgs (plist-get app :images)))
    (etaf-youtube-images-cancel imgs))
  (when-let* ((store (plist-get app :store)))
    (etaf-youtube-store-close store))
  (etaf-youtube--write app :playing nil)
  t)

;;; ---------------------------------------------------------------------------
;;; Stream resolution & failover
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--apply-resolved-media (app media start-pos)
  "Commit resolved MEDIA at START-POS into APP and begin first-frame buffering."
  (etaf-youtube--set app :loading-reason 'first-frame)
  (let* ((glyph (aref etaf-youtube--spinner-frames
                      (or (plist-get app :spinner-index) 0)))
         (stage-txt (if (and (numberp start-pos) (> start-pos 5))
                        (format "%s 正在缓冲 %s 画面…" glyph (etaf-youtube--clock start-pos))
                      (format "%s 正在连接 libmpv 并缓冲首帧…" glyph))))
    (etaf-youtube--set app :live-spinner-text stage-txt)
    (etaf-youtube--set app :live-status-text (format "%s 缓冲首帧…" glyph)))
  (etaf-batch
    (etaf-youtube--write app :has-frame nil)
    (etaf-youtube--write app :buffering t)
    (etaf-youtube--write app :media media)
    (etaf-youtube--write app :media-status (list :state 'ready))
    (etaf-youtube--write app :play-error nil))
  (when-let* ((dur (plist-get media :duration)))
    (when (> dur 0)
      (etaf-youtube--write app :duration dur)
      (etaf-youtube--set app :live-duration (float dur))
      (etaf-youtube--set app :live-duration-text (etaf-youtube--clock dur))))
  (etaf-youtube--merge-chapters app)
  (etaf-youtube--start-player-timer app))

(defun etaf-youtube--resolve-media (app id &optional quality start-pos force)
  "Resolve video ID's media at QUALITY (or APP's choice) for APP."
  (let* ((quality (or quality (etaf-youtube--read app :quality) 720))
         (cache (plist-get app :media-cache))
         (cached (and (not force) (gethash id cache))))
    (if (and (etaf-youtube--media-cache-valid-p cached)
             (plist-get (plist-get cached :media) :streams))
        (let* ((media (copy-sequence (plist-get cached :media)))
               (streams (plist-get media :streams))
               (chosen (or (seq-find (lambda (s)
                                       (<= (or (plist-get s :height) 0) quality))
                                     streams)
                           (car (last streams)))))
          (when chosen
            (setq media (etaf-youtube--apply-stream-to-media media chosen start-pos)))
          (etaf-youtube--apply-resolved-media app media start-pos))
      (etaf-youtube--set app :loading-reason 'resolving)
      (etaf-youtube--write app :media-status (list :state 'loading))
      (etaf-youtube--start-player-timer app)
      (etaf-youtube--request
       app :source (list "source" id "--quality" (number-to-string quality))
       (lambda (result)
         (if (eq (plist-get result :status) 'ok)
             (let* ((raw (plist-get result :value))
                    (media (if (and (numberp start-pos) (> start-pos 5))
                               (plist-put (copy-sequence raw) :start-offset start-pos)
                             raw)))
               (puthash id (list :media raw :at (float-time)) cache)
               (etaf-youtube--apply-resolved-media app media start-pos))
           (etaf-youtube--set app :loading-reason nil)
           (etaf-batch
             (etaf-youtube--write app :buffering nil)
             (etaf-youtube--write app :media-status
                                  (list :state 'error
                                        :message (plist-get result :message)
                                        :hint (plist-get result :hint))))))))))

(defun etaf-youtube--select-stream (app stream)
  "Switch active playback in APP to STREAM at the current second without refetch."
  (when-let* ((media (etaf-youtube--read app :media)))
    (let* ((pos (float (or (plist-get app :live-position)
                           (etaf-youtube--read app :position) 0)))
           (height (plist-get stream :height))
           (updated (etaf-youtube--apply-stream-to-media media stream pos)))
      (when (memq height etaf-youtube--quality-levels)
        (etaf-youtube--write app :quality height)
        (etaf-youtube--store-put-setting (plist-get app :store) "quality" height))
      (etaf-youtube--set app :use-alt-proto nil)
      (etaf-youtube--set app :loading-reason 'switching)
      (etaf-batch
        (etaf-youtube--write app :quality-menu nil)
        (etaf-youtube--write app :play-error nil)
        (etaf-youtube--write app :has-frame nil)
        (etaf-youtube--write app :buffering t)
        (etaf-youtube--write app :media updated))
      (etaf-youtube--start-player-timer app)
      (etaf-youtube--note app
                          (format "已切换至 %s %s（从 %s 续播）"
                                  (or (plist-get stream :label) (format "%dp" height))
                                  (or (plist-get stream :codec_label) "")
                                  (etaf-youtube--clock pos))
                          'info))))

(defun etaf-youtube--failover-stream (app)
  "Switch APP to an alternate protocol stream or re-resolve fresh URLs."
  (let* ((media (etaf-youtube--read app :media))
         (alt-v (etaf-youtube--nonempty-string (plist-get media :alt_video_url)))
         (alt-a (etaf-youtube--nonempty-string (plist-get media :alt_audio_url)))
         (pos (float (or (plist-get app :live-position)
                         (etaf-youtube--read app :position) 0))))
    (if (and alt-v (not (plist-get app :use-alt-proto)))
        (let ((updated (copy-sequence media)))
          (etaf-youtube--set app :use-alt-proto t)
          (etaf-youtube--set app :loading-reason 'switching)
          (setq updated (plist-put updated :video_url alt-v))
          (setq updated (plist-put updated :audio_url alt-a))
          (setq updated (plist-put updated :start-offset pos))
          (etaf-batch
            (etaf-youtube--write app :quality-menu nil)
            (etaf-youtube--write app :play-error nil)
            (etaf-youtube--write app :has-frame nil)
            (etaf-youtube--write app :buffering t)
            (etaf-youtube--write app :media updated))
          (etaf-youtube--start-player-timer app)
          (etaf-youtube--note app "已切换至备用传输协议线路" 'info))
      (when-let* ((id (or (plist-get (etaf-youtube--read app :video) :id)
                          (plist-get (plist-get (etaf-youtube--read app :route) :args) :id))))
        (remhash id (plist-get app :media-cache))
        (etaf-youtube--set app :use-alt-proto nil)
        (etaf-youtube--write app :quality-menu nil)
        (etaf-youtube--write app :play-error nil)
        (etaf-youtube--note app "正在重新解析播放源…" 'info)
        (etaf-youtube--resolve-media app id nil pos t)))))

;;; ---------------------------------------------------------------------------
;;; Retained Host 200ms HUD & Live Activity
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--start-player-timer (app)
  "Start APP's 200ms zero-rerender Watch HUD poll timer."
  (unless (plist-get app :player-timer)
    (etaf-youtube--set app :player-timer
                       (run-at-time 0.20 0.20
                                    (lambda () (etaf-youtube--sync-player app))))))

(defun etaf-youtube--stop-player-timer (app)
  "Stop APP's HUD poll timer."
  (when-let* ((timer (plist-get app :player-timer)))
    (cancel-timer timer)
    (etaf-youtube--set app :player-timer nil)))

(defun etaf-youtube--next-spinner-glyph (app)
  "Advance and return the next Braille spinner glyph for APP."
  (let* ((count (length etaf-youtube--spinner-frames))
         (idx (% (1+ (or (plist-get app :spinner-index) 0)) count)))
    (etaf-youtube--set app :spinner-index idx)
    (aref etaf-youtube--spinner-frames idx)))

(defun etaf-youtube--loading-copy (app glyph)
  "Return (STAGE-TEXT . STATUS-TEXT) describing APP's current loading state."
  (let* ((media (etaf-youtube--read app :media))
         (src (etaf-youtube-media-src app))
         (has-frame (etaf-youtube--read app :has-frame))
         (reason (plist-get app :loading-reason))
         (pos (or (plist-get app :live-position) 0.0))
         (q (or (plist-get media :quality_label)
                (when-let* ((h (plist-get media :height))) (format "%dp" h)))))
    (cond
     ((null src)
      (cons (format "%s 正在解析高清视频流…" glyph)
            (format "%s 解析视频流…" glyph)))
     ((not has-frame)
      (cons (cond
             ((and (eq reason 'switching) q)
              (format "%s 正在切换至 %s 画面…" glyph q))
             ((and (numberp pos) (> pos 5))
              (format "%s 正在缓冲 %s 画面…" glyph (etaf-youtube--clock pos)))
             (t (format "%s 正在连接 libmpv 并缓冲首帧…" glyph)))
            (format "%s 缓冲首帧…" glyph)))
     (t
      (cons (format "%s 正在缓冲…" glyph)
            (format "%s 缓冲中…" glyph))))))

(defun etaf-youtube--publish-hud-watch (runtime loading-p entries time-str dur-str prev-time prev-dur)
  "Push Retained Host HUD leaf updates into the main Watch RUNTIME."
  (when runtime
    (let* ((updates nil)
           (vp (etaf-youtube--runtime-viewport runtime))
           (met (etaf-youtube--runtime-metrics runtime))
           (cw (max 1 (or (plist-get met :char-width) 8)))
           (cols (max 24 (floor (or (car-safe vp) 960) cw)))
           (c-time (cond (loading-p (if (< cols 44) "···" "··· 缓冲中"))
                         ((>= cols 52) (format "%s / %s" time-str dur-str))
                         ((>= cols 30) time-str)
                         (t "")))
           (c-prev (cond (loading-p "")
                         ((>= cols 52) (format "%s / %s" prev-time prev-dur))
                         ((>= cols 30) prev-time)
                         (t ""))))
      (dolist (entry entries)
        (when (and (not (equal (nth 1 entry) (nth 2 entry)))
                   (etaf-runtime-host-props-for runtime (car entry)))
          (push (cons (car entry) (nth 1 entry)) updates)))
      (when (and (not (equal c-time c-prev))
                 (etaf-runtime-host-props-for runtime etaf-youtube--hud-cinema-time-ref))
        (push (cons etaf-youtube--hud-cinema-time-ref c-time) updates))
      (etaf-youtube--runtime-update-hosts runtime updates))))

(defun etaf-youtube--publish-hud-pip (loading-p time-str dur-str prev-time prev-dur sub-str prev-sub)
  "Push Retained Host HUD leaf updates into the active YouTube PiP buffer."
  (when-let* ((pbuf (etaf-pip-buffer etaf-youtube--pip-id))
              ((buffer-live-p pbuf))
              (prt (etaf-runtime-for-buffer pbuf))
              ((etaf-runtime-mounted-p prt)))
    (let* ((bounds (etaf-pip-bounds etaf-youtube--pip-id))
           (pcols (or (plist-get bounds :cols) 58))
           (p-full (>= pcols 52))
           (p-show (>= pcols 30))
           (p-time (cond (loading-p (if (< pcols 44) "···" "··· 缓冲中"))
                         (p-full (format "%s / %s" time-str dur-str))
                         (p-show time-str) (t "")))
           (p-prev (cond (loading-p "")
                         (p-full (format "%s / %s" prev-time prev-dur))
                         (p-show prev-time) (t "")))
           (p-sub (if (string-empty-p sub-str) "" (concat "CC  " sub-str)))
           (p-prev-sub (if (string-empty-p prev-sub) "" (concat "CC  " prev-sub)))
           (p-updates nil))
      (when (and (not (equal p-time p-prev))
                 (etaf-runtime-host-props-for prt etaf-youtube--pip-time-ref))
        (push (cons etaf-youtube--pip-time-ref p-time) p-updates))
      (when (and (not (equal p-sub p-prev-sub))
                 (etaf-runtime-host-props-for prt etaf-youtube--pip-subtitle-ref))
        (push (cons etaf-youtube--pip-subtitle-ref p-sub) p-updates))
      (etaf-youtube--runtime-update-hosts prt p-updates))))

(defun etaf-youtube--publish-hud (app pos dur buffering status-override)
  "Push changed Watch HUD leaf nodes through Retained Host updates (0 reflow)."
  (let* ((time-str (etaf-youtube--clock pos))
         (dur-str (etaf-youtube--clock dur))
         (sub-str (or (etaf-youtube-caption-text app) ""))
         (audio-only (etaf-youtube--read app :audio-only))
         (has-frame (etaf-youtube--read app :has-frame))
         (src (etaf-youtube-media-src app))
         (err (or (etaf-youtube--read app :play-error)
                  (eq (plist-get (etaf-youtube--read app :media-status) :state) 'error)))
         (loading-p (and (not audio-only) (not err)
                         (or (null src) (not has-frame) buffering)))
         (copy (when loading-p
                 (etaf-youtube--loading-copy app (etaf-youtube--next-spinner-glyph app))))
         (spinner-str (if copy (car copy) ""))
         (status-str (or status-override
                         (and copy (cdr copy))
                         (let ((eng (plist-get app :live-engine))
                               (m (etaf-youtube--read app :media)))
                           (if (and has-frame (eq eng 'mpv))
                               (format "● libmpv · %s%s"
                                       (or (plist-get m :quality_label)
                                           (format "%dp" (or (plist-get m :height) 720)))
                                       (if (plist-get m :codec_label)
                                           (format " %s" (plist-get m :codec_label)) ""))
                             ""))))
         (pct (if (> dur 0) (min 100.0 (max 0.0 (* 100.0 (/ (float pos) dur)))) 0.0))
         (prev-time (plist-get app :live-time-text))
         (prev-dur (plist-get app :live-duration-text))
         (prev-sub (plist-get app :live-subtitle-text))
         (prev-status (plist-get app :live-status-text))
         (prev-spinner (plist-get app :live-spinner-text))
         (buf (plist-get app :buffer))
         (runtime (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
         (in-watch (eq (plist-get (etaf-youtube--read app :route) :view) 'watch)))
    (etaf-youtube--set app :live-time-text time-str)
    (etaf-youtube--set app :live-duration-text dur-str)
    (etaf-youtube--set app :live-subtitle-text sub-str)
    (etaf-youtube--set app :live-status-text status-str)
    (etaf-youtube--set app :live-spinner-text spinner-str)
    (when in-watch
      (etaf-youtube--publish-hud-watch
       runtime loading-p
       (list (list etaf-youtube--hud-time-ref time-str prev-time)
             (list etaf-youtube--hud-duration-ref dur-str prev-dur)
             (list etaf-youtube--hud-subtitle-ref sub-str prev-sub)
             (list etaf-youtube--hud-status-ref status-str prev-status)
             (list etaf-youtube--hud-spinner-ref spinner-str prev-spinner))
       time-str dur-str prev-time prev-dur))
    (etaf-youtube--publish-hud-pip
     loading-p time-str dur-str prev-time prev-dur sub-str prev-sub)
    (when (and (or in-watch (etaf-pip-active-p etaf-youtube--pip-id))
               (not (etaf-youtube--read app :scrub)))
      (let ((cur-pct (etaf-youtube--read app :progress-ref)))
        (when (or (not (numberp cur-pct))
                  (>= (abs (- pct cur-pct)) 0.25)
                  (and (= pct 0.0) (/= cur-pct 0.0))
                  (and (= pct 100.0) (/= cur-pct 100.0)))
          (etaf-youtube--write app :progress-ref pct))))))

(defun etaf-youtube--sync-activity (app pos dur)
  "Publish APP's playback state to `etaf-activity-publish' when available."
  (when (fboundp 'etaf-activity-publish)
    (let* ((video (etaf-youtube--read app :video))
           (media (etaf-youtube--read app :media))
           (title (or (plist-get video :title) (plist-get media :title)))
           (author (or (plist-get video :author) "YouTube"))
           (playing (and (etaf-youtube--read app :playing) t))
           (audio-only (and (etaf-youtube--read app :audio-only) t))
           (raw-sec (max 0 (floor (or pos 0.0))))
           (sec (if (and playing (not audio-only)) (* 2 (/ raw-sec 2)) raw-sec))
           (max-sec (max 1 (floor (or dur 0.0))))
           (act-state (if (or playing audio-only) 'active 'paused))
           (existing (and (fboundp 'etaf-activity-get)
                          (etaf-activity-get 'etaf-youtube)))
           (existing-prog (and existing (plist-get existing :progress)))
           (buf (plist-get app :buffer))
           (rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
      (when (and title (or playing audio-only)
                 (not (and existing
                           (eq (plist-get existing :state) act-state)
                           (equal (plist-get existing :title) title)
                           (equal (plist-get existing-prog :value) sec)
                           (equal (plist-get existing-prog :max) max-sec))))
        (etaf-activity-publish
         'etaf-youtube
         (list :app 'etaf-youtube :kind 'media :priority 81 :state act-state
               :icon (if playing "▶" "⏸") :title title :compact title
               :subtitle (format "%s · %s / %s"
                                 author (etaf-youtube--clock sec)
                                 (etaf-youtube--clock max-sec))
               :progress (list :value sec :max max-sec :unit 'seconds)
               :owner-runtime rt
               :open (lambda () (when (buffer-live-p buf) (pop-to-buffer buf)))
               :actions
               (list (list :id 'toggle :label (if playing "⏸" "▶")
                           :fn (lambda () (etaf-youtube-toggle-playback app)))
                     (list :id 'next :label "下一条"
                           :fn (lambda ()
                                 (when (functionp etaf-youtube--step-queue-fn)
                                   (funcall etaf-youtube--step-queue-fn app 1)))))))))))

(defun etaf-youtube--sync-player-audio (app)
  "Advance audio-only background HUD and handle natural end for APP."
  (let* ((pos (etaf-youtube--bg-audio-position app))
         (dur (float (or (plist-get app :live-duration)
                         (etaf-youtube--read app :duration) 0)))
         (proc (plist-get app :bg-audio-proc)))
    (etaf-youtube--set app :live-position pos)
    (etaf-youtube--publish-hud app pos dur nil "♫ 纯音频后台")
    (etaf-youtube--sync-activity app pos dur)
    (if (and proc (not (process-live-p proc)) (etaf-youtube--read app :playing))
        (progn
          (etaf-youtube--write app :playing nil)
          (etaf-youtube--record-resume app t 0)
          (when (and (etaf-youtube--read app :auto-next)
                     (functionp etaf-youtube--step-queue-fn))
            (funcall etaf-youtube--step-queue-fn app 1 t)))
      (etaf-youtube--record-resume app nil pos))))

(defun etaf-youtube--sync-player-video (app state)
  "Update APP telemetry, pending seek, and end handling from video STATE."
  (let* ((playing (and (plist-get state :playing) t))
         (presented (or (plist-get state :presented) 0))
         (ended (and (plist-get state :ended) t))
         (err (plist-get state :error))
         (raw-buf (and (plist-get state :buffering) t))
         (has-frame (or (> presented 0) (etaf-youtube--read app :has-frame)))
         (buf-p (and (not err) (not ended) (or raw-buf (not has-frame))))
         (pos (float (or (plist-get state :position)
                         (plist-get app :live-position) 0)))
         (sdur (plist-get state :duration))
         (dur (float (if (and (numberp sdur) (> sdur 0))
                         sdur
                       (or (plist-get app :live-duration)
                           (etaf-youtube--read app :duration) 0)))))
    (etaf-youtube--set app :live-engine (plist-get state :engine))
    (etaf-youtube--set app :live-position pos)
    (when (> dur 0) (etaf-youtube--set app :live-duration dur))
    (when (and (> presented 0) (not (etaf-youtube--read app :has-frame)))
      (etaf-youtube--set app :loading-reason nil)
      (etaf-youtube--write app :has-frame t))
    (when (and buf-p (etaf-youtube--read app :has-frame))
      (etaf-youtube--set app :loading-reason 'buffering))
    (unless (eq playing (and (etaf-youtube--read app :playing) t))
      (etaf-youtube--write app :playing playing))
    (unless (eq buf-p (and (etaf-youtube--read app :buffering) t))
      (etaf-youtube--write app :buffering buf-p))
    (when (and err (not (equal err (etaf-youtube--read app :play-error))))
      (etaf-youtube--write
       app :play-error
       (if (string-match-p "403\\|unrecognized\\|Failed to open\\|loading failed" err)
           (format "%s（可能因代理出口 IP 不一致或链接过期，可重试或用外部 mpv / 浏览器打开）" err)
         err)))
    (when-let* ((seek (etaf-youtube--read app :pending-seek)))
      (etaf-youtube--write app :pending-seek nil)
      (etaf-youtube--video-call (etaf-youtube--active-handle app) #'etaf-video-seek seek)
      (etaf-youtube--set app :live-position (float seek))
      (setq pos (float seek)))
    (etaf-youtube--publish-hud app pos dur buf-p nil)
    (etaf-youtube--sync-activity app pos dur)
    (if ended
        (unless (plist-get app :ended-seen)
          (etaf-youtube--set app :ended-seen t)
          (etaf-youtube--write app :playing nil)
          (etaf-youtube--record-resume app t 0)
          (when (and (not err) (etaf-youtube--read app :auto-next)
                     (functionp etaf-youtube--step-queue-fn))
            (funcall etaf-youtube--step-queue-fn app 1 t)))
      (etaf-youtube--set app :ended-seen nil)
      (etaf-youtube--record-resume app nil pos))))

(defun etaf-youtube--sync-player (app)
  "Read mounted player (or background audio) telemetry at 200ms without rerender."
  (cond
   ((etaf-youtube--read app :audio-only)
    (etaf-youtube--sync-player-audio app))
   ((when-let* ((state (etaf-youtube--player-state app)))
      (etaf-youtube--sync-player-video app state)
      t))
   ((and (or (eq (plist-get (etaf-youtube--read app :route) :view) 'watch)
             (etaf-youtube--read app :pip-active))
         (not (etaf-youtube--read app :play-error))
         (not (eq (plist-get (etaf-youtube--read app :media-status) :state) 'error)))
    (let ((pos (float (or (plist-get app :live-position)
                          (etaf-youtube--read app :position) 0)))
          (dur (float (or (plist-get app :live-duration)
                          (etaf-youtube--read app :duration) 0))))
      (etaf-youtube--publish-hud app pos dur t nil)))))

;;; ---------------------------------------------------------------------------
;;; Playback controls
;;; ---------------------------------------------------------------------------

(defun etaf-youtube-toggle-playback (app)
  "Toggle APP's video between playing and paused."
  (interactive)
  (cond
   ((etaf-youtube--read app :audio-only)
    (if (etaf-youtube--read app :playing)
        (let ((pos (etaf-youtube--bg-audio-position app)))
          (etaf-youtube--set app :live-position pos)
          (etaf-youtube--set app :bg-audio-base-pos pos)
          (etaf-youtube--bg-audio-stop app)
          (etaf-youtube--write app :playing nil)
          (etaf-youtube--record-resume app t pos))
      (etaf-youtube--bg-audio-start app (plist-get app :live-position))))
   ((null (etaf-youtube--read app :media))
    (when-let* ((video (etaf-youtube--read app :video)))
      (etaf-youtube--resolve-media app (plist-get video :id))))
   ((etaf-youtube--player-state app)
    (etaf-youtube--video-call (etaf-youtube--active-handle app)
                              #'etaf-video-toggle-playback)
    (let ((playing (and (plist-get (etaf-youtube--player-state app) :playing) t)))
      (etaf-youtube--write app :playing playing)
      (unless playing (etaf-youtube--record-resume app t))))
   (t (etaf-youtube--note app "播放器正在准备中…" 'info)))
  app)

(defun etaf-youtube-seek (app seconds)
  "Move APP's video to SECONDS."
  (interactive)
  (let* ((duration (max (float (or (plist-get app :live-duration) 0))
                        (float (or (etaf-youtube--read app :duration) 0))))
         (target (max 0 (if (> duration 0) (min seconds duration) seconds))))
    (etaf-youtube--set app :live-position (float target))
    (etaf-youtube--write app :position target)
    (cond
     ((etaf-youtube--read app :audio-only)
      (etaf-youtube--set app :bg-audio-base-pos (float target))
      (when (etaf-youtube--read app :playing)
        (etaf-youtube--bg-audio-start app target)))
     ((etaf-youtube--player-state app)
      (etaf-youtube--video-call (etaf-youtube--active-handle app)
                                #'etaf-video-seek target)
      (when (and (etaf-youtube--read app :playing)
                 (plist-get (etaf-youtube--player-state app) :buffering))
        (etaf-youtube--set app :loading-reason 'buffering)
        (etaf-youtube--write app :buffering t)))
     (t
      (etaf-youtube--write app :pending-seek target)))
    (etaf-youtube--publish-hud app (float target) duration
                               (etaf-youtube--read app :buffering) nil))
  app)

(defun etaf-youtube-seek-by (app delta)
  "Move APP's video DELTA seconds from its current position."
  (let ((base (or (and (numberp (plist-get app :live-position))
                       (plist-get app :live-position))
                  (etaf-youtube--read app :position)
                  0)))
    (etaf-youtube-seek app (+ base delta))))

(defun etaf-youtube-commit-scrub (app)
  "Seek APP's video to its scrubbed position and clear the preview."
  (when-let* ((value (etaf-youtube--read app :scrub)))
    (etaf-youtube--write app :scrub nil)
    (etaf-youtube-seek app value))
  app)

(defun etaf-youtube-set-volume (app volume)
  "Set APP's volume to VOLUME between 0 and 100."
  (interactive)
  (let ((clamped (etaf-media-watch-set-volume (plist-get app :watch) volume)))
    (when (and (etaf-youtube--read app :audio-only)
               (etaf-youtube--read app :playing))
      (etaf-youtube--bg-audio-start app (etaf-youtube--bg-audio-position app)))
    (etaf-youtube--store-put-setting (plist-get app :store) "volume" clamped))
  app)

(defun etaf-youtube-set-speed (app speed)
  "Set APP's playback rate to SPEED, a positive number."
  (interactive)
  (let ((next (etaf-media-watch-set-speed (plist-get app :watch) speed)))
    (when (and (etaf-youtube--read app :audio-only)
               (etaf-youtube--read app :playing))
      (etaf-youtube--bg-audio-start app (etaf-youtube--bg-audio-position app)))
    (etaf-youtube--store-put-setting (plist-get app :store) "speed" next))
  app)

(defun etaf-youtube--cycle-speed (app)
  "Cycle APP's playback speed through `etaf-youtube--speeds'."
  (etaf-youtube-set-speed app 'cycle)
  (etaf-youtube--note app (format "播放倍速：%gx" (etaf-youtube--read app :speed)) 'info))

(defun etaf-youtube--step-speed (app delta)
  "Step APP's playback speed up (+1) or down (-1)."
  (etaf-youtube-set-speed app (if (>= delta 0) 'up 'down))
  (etaf-youtube--note app (format "播放倍速：%gx" (etaf-youtube--read app :speed)) 'info))

(defun etaf-youtube-set-quality (app quality)
  "Switch APP's video to QUALITY, a supported height."
  (interactive)
  (unless (memq quality etaf-youtube--quality-levels)
    (user-error "Unsupported quality: %S" quality))
  (etaf-youtube--write app :quality quality)
  (etaf-youtube--store-put-setting (plist-get app :store) "quality" quality)
  (when-let* ((video (etaf-youtube--read app :video)))
    (let* ((media (etaf-youtube--read app :media))
           (streams (plist-get media :streams))
           (matched (and streams
                         (seq-find (lambda (s) (equal (plist-get s :height) quality))
                                   streams))))
      (if matched
          (etaf-youtube--select-stream app matched)
        (let ((pos (or (plist-get app :live-position)
                       (etaf-youtube--read app :position))))
          (etaf-youtube--write app :pending-seek
                               (and (numberp pos) (> pos 1) pos))
          (etaf-youtube--resolve-media app (plist-get video :id) quality pos t)))))
  app)

(defun etaf-youtube-toggle-mute (app)
  "Toggle APP's audio via `etaf-media-watch-toggle-mute'."
  (interactive)
  (etaf-media-watch-toggle-mute (plist-get app :watch))
  (when (and (etaf-youtube--read app :audio-only)
             (etaf-youtube--read app :playing))
    (etaf-youtube--bg-audio-start app (etaf-youtube--bg-audio-position app)))
  app)

(defun etaf-youtube--toggle-audio-only (app)
  "Toggle zero-CPU background audio-only mode for APP."
  (let* ((next (not (etaf-youtube--read app :audio-only)))
         (pos (float (or (plist-get app :live-position)
                         (etaf-youtube--read app :position) 0))))
    (if next
        (progn
          (etaf-youtube--write app :audio-only t)
          (etaf-youtube--bg-audio-start app pos)
          (etaf-youtube--start-player-timer app)
          (etaf-youtube--note app "已进入纯音频后台模式（按 b 返回列表仍可继续听）" 'info))
      (let ((resume-pos (etaf-youtube--bg-audio-position app)))
        (etaf-youtube--bg-audio-stop app)
        (etaf-youtube--set app :loading-reason 'first-frame)
        (when-let* ((media (etaf-youtube--read app :media)))
          (etaf-youtube--write app :media
                               (plist-put (copy-sequence media) :start-offset resume-pos)))
        (etaf-youtube--set app :live-position resume-pos)
        (etaf-batch
          (etaf-youtube--write app :has-frame nil)
          (etaf-youtube--write app :buffering t)
          (etaf-youtube--write app :audio-only nil))
        (etaf-youtube--start-player-timer app)
        (etaf-youtube--note app "已恢复视频画面" 'info)))))

(defun etaf-youtube--toggle-auto-next (app)
  "Toggle automatic queue advance on video end."
  (let ((next (not (etaf-youtube--read app :auto-next))))
    (etaf-youtube--write app :auto-next next)
    (etaf-youtube--store-put-setting
     (plist-get app :store) "auto-next" (if next "t" "nil"))
    (etaf-youtube--note app (if next "自动连播：开启" "自动连播：关闭") 'info)))

;;; ---------------------------------------------------------------------------
;;; Multi-track subtitle loading
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--select-caption-track (app track)
  "Load subtitle TRACK plist for APP, or turn subtitles off when TRACK is nil."
  (if (null track)
      (progn
        (etaf-youtube--set app :caption-vec nil)
        (etaf-batch
          (etaf-youtube--write app :captions-on nil)
          (etaf-youtube--write app :captions nil)
          (etaf-youtube--write app :caption-language nil))
        (etaf-youtube--publish-hud app
                                   (or (plist-get app :live-position) 0)
                                   (or (plist-get app :live-duration) 0)
                                   nil nil))
    (let* ((language (plist-get track :language))
           (url (etaf-youtube--nonempty-string (plist-get track :url)))
           (video (etaf-youtube--read app :video))
           (id (or (plist-get video :id)
                   (plist-get (etaf-youtube--read app :media) :id))))
      (if (and language id)
          (progn
            (etaf-batch
              (etaf-youtube--write app :captions-on t)
              (etaf-youtube--write app :caption-language language))
            (etaf-youtube--request
             app :captions
             (append (list "captions" id "--language" language)
                     (when url (list "--url" url)))
             (lambda (result)
               (if (eq (plist-get result :status) 'ok)
                   (let* ((val (plist-get result :value))
                          (cues (plist-get val :cues))
                          (vec (vconcat cues)))
                     (etaf-youtube--set app :caption-vec vec)
                     (etaf-youtube--write app :captions val)
                     (etaf-youtube--publish-hud app
                                                (or (plist-get app :live-position) 0)
                                                (or (plist-get app :live-duration) 0)
                                                nil nil))
                 (etaf-youtube--set app :caption-vec nil)
                 (etaf-batch
                   (etaf-youtube--write app :captions-on nil)
                   (etaf-youtube--write app :caption-language nil))
                 (etaf-youtube--note app
                                     (or (plist-get result :message) "无法加载字幕")
                                     'danger)))))
        (etaf-youtube--note app "当前视频暂无可用字幕轨道" 'info))))
  app)

(defun etaf-youtube-toggle-captions (app)
  "Turn APP's subtitles on or off."
  (interactive)
  (if (etaf-youtube--read app :captions-on)
      (etaf-youtube--select-caption-track app nil)
    (let ((tracks (etaf-youtube--available-subtitle-tracks app)))
      (if tracks
          (etaf-youtube--select-caption-track app (car tracks))
        (etaf-youtube--note app "当前视频暂无字幕轨道" 'info))))
  app)

(defun etaf-youtube--cycle-captions (app)
  "Cycle through available subtitle tracks and off."
  (let* ((tracks (etaf-youtube--available-subtitle-tracks app))
         (cur-lang (and (etaf-youtube--read app :captions-on)
                        (etaf-youtube--read app :caption-language)))
         (idx (and cur-lang
                   (cl-position cur-lang tracks
                                :key (lambda (tr) (plist-get tr :language))
                                :test #'equal))))
    (cond
     ((null tracks)
      (etaf-youtube--note app "当前视频暂无字幕轨道" 'info))
     ((null cur-lang)
      (etaf-youtube--select-caption-track app (car tracks))
      (etaf-youtube--note app (format "字幕：%s" (or (plist-get (car tracks) :name)
                                                     (plist-get (car tracks) :language)))
                          'info))
     ((and idx (< (1+ idx) (min 4 (length tracks))))
      (let ((next (nth (1+ idx) tracks)))
        (etaf-youtube--select-caption-track app next)
        (etaf-youtube--note app (format "字幕：%s" (or (plist-get next :name)
                                                       (plist-get next :language)))
                            'info)))
     (t
      (etaf-youtube--select-caption-track app nil)
      (etaf-youtube--note app "字幕：已关闭" 'info)))))

(provide 'etaf-youtube-player)
;;; etaf-youtube-player.el ends here
