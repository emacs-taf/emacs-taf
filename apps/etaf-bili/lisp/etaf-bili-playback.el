;;; etaf-bili-playback.el --- Watch playback lifecycle, HUD polling, and controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Watch View playback orchestration: Retained Host 200ms HUD polling, Live
;; Activity publishing, PiP activation, stream failover, quality switching,
;; subtitle/danmaku toggles, episode stepping, Bilibili engagement actions,
;; and external mpv / browser handoff.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'browse-url)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-bili-theme)
(require 'etaf-bili-service)
(require 'etaf-bili-store)
(require 'etaf-bili-model)
(require 'etaf-bili-views)
(require 'etaf-bili-watch)
(require 'etaf-bili-gallery)
(require 'etaf-bili-pip)

(defcustom etaf-bili-external-player "mpv"
  "External video player program launched by `etaf-bili-open-external'."
  :type 'string
  :group 'etaf-bili)

;;; Watch Workbench Bridge & Live Activity

(defun etaf-bili--sync-activity (session pos dur)
  "Publish SESSION's active video or audio playback to ETAF Live Activity."
  (let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
         (in-watch (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch))
         (pip-on (and (etaf-value (etaf-bili--session-pip-active-ref session)) t))
         (audio-only (and (etaf-value (etaf-bili--session-watch-audio-only-ref session)) t))
         (playing (and (etaf-value (etaf-bili--session-watch-playing-ref session)) t)))
    (if (not (and src (or in-watch audio-only pip-on)))
        (when (etaf-activity-get 'etaf-bili)
          (etaf-activity-remove 'etaf-bili))
      (let* ((raw-sec (max 0 (floor (or pos 0.0))))
             (sec (if (and (or in-watch pip-on) (not audio-only) playing)
                      (* 2 (/ raw-sec 2))
                    raw-sec))
             (max-sec (max 1 (floor (or dur 0.0))))
             (state (if (or playing audio-only) 'active 'paused))
             (title (or (plist-get src :title) "哔哩哔哩"))
             (existing (etaf-activity-get 'etaf-bili))
             (existing-prog (and existing (plist-get existing :progress))))
        (unless (and existing
                     (eq (plist-get existing :state) state)
                     (equal (plist-get existing :title) title)
                     (equal (plist-get existing-prog :value) sec)
                     (equal (plist-get existing-prog :max) max-sec))
          (let* ((author (string-trim (or (plist-get src :author) "")))
                 (buf (etaf-bili--session-buffer session))
                 (sub-parts (delq nil
                                  (list (unless (string-empty-p author) author)
                                        (cond (audio-only "后台音频")
                                              (pip-on "画中画"))
                                        (format "%s / %s"
                                                (etaf-bili--clock sec)
                                                (etaf-bili--clock max-sec))))))
            (etaf-activity-publish
             'etaf-bili
             (list
              :app 'etaf-bili :kind 'media :priority 82 :state state
              :icon (if (eq state 'active) "▶" "⏸")
              :title title
              :subtitle (mapconcat #'identity sub-parts " · ")
              :compact title
              :progress (list :value sec :max max-sec :unit 'seconds)
              :open (lambda ()
                      (when (and buf (buffer-live-p buf))
                        (pop-to-buffer buf)))
              :actions
              (list (list :id 'toggle :label (if (eq state 'active) "⏸" "▶")
                          :fn (lambda () (etaf-bili--watch-toggle session)))
                    (list :id 'stop :label "停止"
                          :fn (lambda () (etaf-bili--stop-all-playback session))))))))))))

(defun etaf-bili--watch-handle-ended (session)
  "Handle natural video completion by advancing to the next part or video."
  (when (etaf-value (etaf-bili--session-watch-auto-next-ref session))
    (etaf-bili--watch-step-episode session 1 t)))

(defun etaf-bili--watch-tick-audio (session)
  "Advance estimated audio-only playback HUD for SESSION."
  (when-let* ((proc (etaf-bili--session-audio-bg-process session))
              ((process-live-p proc)))
    (let* ((spd (or (etaf-value (etaf-bili--session-watch-speed-ref session)) 1))
           (dur (or (etaf-bili--session-watch-duration session) 0.0))
           (pos (+ (etaf-bili--session-audio-bg-base session)
                   (* (- (float-time) (etaf-bili--session-audio-bg-stamp session)) spd)))
           (clamped (if (> dur 0) (min pos dur) pos))
           (t-str (etaf-bili--clock clamped))
           (d-str (etaf-bili--clock dur))
           (sub (or (etaf-bili-subtitle-at
                     (etaf-bili--session-watch-subtitle-cues session) clamped)
                    ""))
           (buf (etaf-bili--session-buffer session))
           (rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
           (in-watch (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch)))
      (setf (etaf-bili--session-watch-position session) clamped
            (etaf-bili--session-watch-time-text session) t-str
            (etaf-bili--session-watch-duration-text session) d-str
            (etaf-bili--session-watch-subtitle-text session) sub)
      (etaf-bili--sync-activity session clamped dur)
      (when (and in-watch rt (etaf-runtime-mounted-p rt))
        (let ((updates nil))
          (dolist (pair (list (cons etaf-bili--watch-time-ref t-str)
                              (cons etaf-bili--watch-duration-ref d-str)
                              (cons etaf-bili--watch-subtitle-ref sub)))
            (when (etaf-runtime-host-props-for rt (car pair))
              (push pair updates)))
          (etaf-bili--runtime-update-hosts rt updates))
        (when (> dur 0)
          (etaf-set-value (etaf-bili--session-watch-progress-ref session)
                          (max 0.0 (min 100.0 (* 100.0 (/ clamped dur))))))))))

(defun etaf-bili--on-watch-tick (session state)
  "Handle `etaf-media-watch' 4Hz `:on-tick' for SESSION with video STATE."
  (unless (etaf-bili--session-disposed session)
    (let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
           (pip-on (and (etaf-value (etaf-bili--session-pip-active-ref session)) t)))
      (cond
       ((and pip-on (not (etaf-pip-active-p etaf-bili--pip-id)))
        (etaf-bili--pip-close session))
       ((etaf-value (etaf-bili--session-watch-audio-only-ref session))
        (etaf-bili--watch-tick-audio session))
       (state
        (let* ((pos (float (or (plist-get state :position)
                               (etaf-bili--session-watch-position session) 0.0)))
               (sdur (plist-get state :duration))
               (dur (float (if (and (numberp sdur) (> sdur 0))
                               sdur
                             (or (and src (plist-get src :duration))
                                 (etaf-bili--session-watch-duration session) 0.0))))
               (err (plist-get state :error)))
          (setf (etaf-bili--session-watch-position session) pos
                (etaf-bili--session-watch-duration session) dur
                (etaf-bili--session-watch-time-text session) (etaf-bili--clock pos)
                (etaf-bili--session-watch-duration-text session) (etaf-bili--clock dur))
          (if pip-on
              (progn
                (when (and err (null (etaf-value (etaf-bili--session-pip-error-ref session))))
                  (etaf-bili--pip-failover-or-refresh session err))
                (etaf-bili--watch-dm-sync-handle
                 session (etaf-bili--session-pip-handle session)
                 (etaf-value (etaf-bili--session-pip-dm-ref session)) nil t))
            (let ((h (etaf-bili--session-watch-handle session)))
              (when (and (etaf-value (etaf-bili--session-watch-danmaku-list-ref session))
                         (not (and (consp (etaf-bili--session-watch-dm-loaded-ass session))
                                   (eq (car (etaf-bili--session-watch-dm-loaded-ass session)) h))))
                (etaf-bili--watch-dm-sync-handle
                 session h
                 (etaf-value (etaf-bili--session-watch-danmaku-enabled-ref session)) nil nil))
              (when (and err (null (etaf-value (etaf-bili--session-watch-play-error-ref session))))
                (let ((backups (and src (plist-get src :backup-urls)))
                      (bidx (etaf-bili--session-watch-backup-index session)))
                  (if (< bidx (length backups))
                      (etaf-bili--watch-failover-cdn session t)
                    (etaf-set-value (etaf-bili--session-watch-play-error-ref session) err))))))
          (etaf-bili--sync-activity session pos dur)))))))

(defun etaf-bili--bind-watch (session)
  "Configure SESSION's `etaf-media-watch' with live buffer, hooks, and PiP."
  (setf (etaf-bili--session-pip-view-fn session)
        (lambda (s _w)
          (etaf-view
           (etaf-bili--pip-view
            :session s
            :src-ref (etaf-bili--session-pip-src-ref s)
            :handle (etaf-bili--session-pip-handle s)
            :on-step (lambda (delta) (etaf-bili--watch-step-episode s delta)))))
        (etaf-bili--session-pip-theme-fn session)
        (lambda (_s) (etaf-bili--pip-theme-colors))
        (etaf-bili--session-on-pip-close session) #'etaf-bili--pip-on-close
        (etaf-bili--session-on-pip-return session) #'etaf-bili--pip-on-return)
  (etaf-media-watch-configure
   (etaf-bili--watch-configure session)
   :on-save-progress
   (lambda (_w pos dur)
     (when (> pos 0.0)
       (setf (etaf-bili--session-watch-position session) pos))
     (when (> dur 0.0)
       (setf (etaf-bili--session-watch-duration session) dur))
     (etaf-bili--save-progress session t))
   :on-ended (lambda (_w) (etaf-bili--watch-handle-ended session))
   :on-tick (lambda (_w state) (etaf-bili--on-watch-tick session state))))

;;; PiP Activation & Playback Lifecycle

(defun etaf-bili--watch-toggle-pip (session)
  "Toggle floating Picture-in-Picture via `etaf-media-watch-toggle-pip'."
  (let ((watch (etaf-bili--session-watch session)))
    (if (etaf-pip-active-p etaf-bili--pip-id)
        (progn
          (etaf-media-watch-toggle-pip watch 'close)
          (etaf-bili--toast session "已关闭画中画" 'info))
      (if (not (plist-get (etaf-display-capabilities) :child-frame))
          (etaf-bili--toast
           session "终端模式不支持悬浮画中画，请用 A 键切换纯音频后台模式" 'info)
        (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session))))
          (let* ((pos (etaf-bili--session-watch-position session))
                 (expired (and (plist-get src :bvid)
                               (etaf-bili--url-expired-p (plist-get src :url))))
                 (pip-src (unless expired (plist-put (copy-sequence src) :start pos))))
            (etaf-bili--bind-watch session)
            (etaf-bili--bg-audio-stop session)
            (setf (etaf-bili--session-pip-backup-index session) 0
                  (etaf-bili--session-pip-refresh-tried session) nil
                  (etaf-bili--session-pip-dm-loaded-ass session) nil)
            (etaf-batch
              (etaf-set-value (etaf-bili--session-pip-src-ref session) pip-src)
              (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
              (etaf-set-value (etaf-bili--session-watch-buffering-ref session) t)
              (etaf-set-value (etaf-bili--session-watch-playing-ref session) t)
              (etaf-set-value (etaf-bili--session-pip-cc-ref session)
                              (not (null (etaf-value
                                          (etaf-bili--session-watch-subtitle-index-ref session)))))
              (etaf-set-value (etaf-bili--session-pip-dm-ref session) nil))
            (etaf-media-watch-toggle-pip watch 'open)
            (when expired (etaf-bili--pip-refresh-stream session pos))
            (etaf-bili--toast
             session "画中画已开启（拖标题栏移动 · 拖边框自由缩放 · ↩ 主）" 'info)))))))

(defun etaf-bili--start-playback (session source &optional explicit-start)
  "Open Watch View (or switch in-place inside active PiP) for SOURCE."
  (unless (etaf-bili--session-disposed session)
    (etaf-bili--bg-audio-stop session)
    (etaf-bili--bind-watch session)
    (let* ((in-pip (etaf-pip-active-p etaf-bili--pip-id))
           (bvid (plist-get source :bvid))
           (cid (plist-get source :cid))
           (dur (float (or (plist-get source :duration) 0.0)))
           (start (if (numberp explicit-start)
                      (max 0.0 (float explicit-start))
                    (etaf-bili-store-resume-seconds bvid cid 0.0 dur)))
           (prepared (if (> start 0.0)
                         (plist-put (copy-sequence source) :start start)
                       source))
           (value (list :source prepared :title (plist-get prepared :title)))
           (pct (if (> dur 0) (* 100.0 (/ start dur)) 0.0)))
      (etaf-bili--watch-dm-cleanup session)
      (setf (etaf-bili--session-playback session) value
            (etaf-bili--session-watch-position session) start
            (etaf-bili--session-watch-duration session) dur
            (etaf-bili--session-watch-backup-index session) 0
            (etaf-bili--session-watch-time-text session) (etaf-bili--clock start)
            (etaf-bili--session-watch-duration-text session) (etaf-bili--clock dur)
            (etaf-bili--session-watch-subtitle-text session) ""
            (etaf-bili--session-watch-status-text session)
            (if (> start 5.0) (format "已续播 %s" (etaf-bili--clock start)) ""))
      (when in-pip
        (setf (etaf-bili--session-pip-backup-index session) 0
              (etaf-bili--session-pip-refresh-tried session) nil
              (etaf-bili--session-pip-dm-loaded-ass session) nil))
      (etaf-batch
        (etaf-set-value (etaf-bili--session-watch-source-ref session) prepared)
        (etaf-set-value (etaf-bili--session-watch-audio-only-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-play-error-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-playing-ref session) t)
        (etaf-set-value (etaf-bili--session-watch-liked-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-coined-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-faved-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-toviewed-ref session) nil)
        (etaf-set-value (etaf-bili--session-watch-progress-ref session) pct)
        (if in-pip
            (progn
              (etaf-set-value (etaf-bili--session-pip-error-ref session) nil)
              (etaf-set-value (etaf-bili--session-watch-buffering-ref session) t)
              (etaf-set-value (etaf-bili--session-pip-src-ref session) prepared))
          (etaf-set-value (etaf-bili--session-view-mode-ref session) 'watch)))
      (when in-pip (etaf-pip-refresh-chrome etaf-bili--pip-id))
      (etaf-media-watch-tick (etaf-bili--session-watch session))
      (etaf-bili--sync-activity session start dur)
      (etaf-bili--load-watch-companions
       session prepared
       (lambda (cloud-sec)
         (when (and (null explicit-start) (< start 5.0)
                    (< (etaf-bili--session-watch-position session) 8.0)
                    (> cloud-sec 10.0)
                    (or (<= dur 0) (< cloud-sec (- dur 12.0))))
           (etaf-bili--watch-seek session cloud-sec)
           (etaf-bili--toast
            session (format "已同步云端续播至 %s" (etaf-bili--clock cloud-sec)) 'info)))))))

(defun etaf-bili--play-selected-into-watch (session)
  "Resolve SESSION's selected gallery video and open Watch View."
  (etaf-bili-play-selected
   session (lambda (source) (etaf-bili--start-playback session source))))

(defun etaf-bili--watch-open-target (session target &optional start-sec cid)
  "Resolve TARGET plist (`:bvid' or `:aid') and open Watch View."
  (etaf-bili-play-target
   session target
   (lambda (source) (etaf-bili--start-playback session source start-sec))
   cid))

(defun etaf-bili--watch-open-bvid (session bvid &optional cid start-sec)
  "Open BVID (optional CID and START-SEC) in SESSION's Watch View."
  (etaf-bili--save-progress session t)
  (etaf-bili--watch-open-target session (list :bvid bvid) start-sec cid))

(defun etaf-bili--handle-search-submit (session query)
  "Handle SearchField submit: open direct BV/av/URL targets or search QUERY."
  (let ((target (etaf-bili-parse-target query)))
    (cond
     ((plist-get target :short-url)
      (etaf-bili--status session "正在解析短链接…")
      (etaf-bili-client-call
       (etaf-bili--session-client session)
       (list :op :resolve-url :url (plist-get target :short-url))
       (lambda (reply)
         (unless (etaf-bili--session-disposed session)
           (if-let* ((resolved (plist-get reply :ok)))
               (etaf-bili--watch-open-target session resolved)
             (etaf-bili--toast session (or (plist-get reply :error) "无法解析短链接")
                               'error))))))
     (target (etaf-bili--watch-open-target session target))
     (t (etaf-bili-search session query)))))

(defun etaf-bili--watch-leave (session)
  "Return from Watch View to Gallery View.
If Audio-only mode or floating PiP is active, keep playback running!"
  (etaf-bili--watch-exit-fullscreen session)
  (etaf-bili--save-progress session t)
  (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil)
  (etaf-set-value (etaf-bili--session-watch-drawer-ref session) nil)
  (if (or (etaf-value (etaf-bili--session-watch-audio-only-ref session))
          (etaf-value (etaf-bili--session-pip-active-ref session)))
      (etaf-set-value (etaf-bili--session-view-mode-ref session) 'gallery)
    (etaf-bili--stop-playback session)))

(defun etaf-bili--return-to-watch (session)
  "Re-enter Watch View for SESSION's current video."
  (if (etaf-value (etaf-bili--session-watch-source-ref session))
      (etaf-set-value (etaf-bili--session-view-mode-ref session) 'watch)
    (etaf-bili--toast session "当前没有正在播放的视频" 'info)))

(defun etaf-bili--stop-playback (session)
  "Stop Watch View playback and return to the Gallery."
  (cl-incf (etaf-bili--session-play-request session))
  (etaf-bili--watch-exit-fullscreen session)
  (etaf-bili--save-progress session t)
  (etaf-bili--bg-audio-stop session)
  (etaf-bili--pip-close session)
  (etaf-bili--watch-dm-cleanup session)
  (when (etaf-activity-get 'etaf-bili)
    (etaf-activity-remove 'etaf-bili))
  (setf (etaf-bili--session-playback session) nil)
  (etaf-batch
    (etaf-set-value (etaf-bili--session-watch-playing-ref session) nil)
    (etaf-set-value (etaf-bili--session-watch-audio-only-ref session) nil)
    (etaf-set-value (etaf-bili--session-view-mode-ref session) 'gallery)))

(defun etaf-bili--stop-all-playback (session)
  "Stop playback completely and clear the persistent mini-player."
  (etaf-bili--stop-playback session)
  (etaf-set-value (etaf-bili--session-watch-source-ref session) nil))

;;; Watch Controls & Actions

(defun etaf-bili--watch-direction (session dir)
  "Handle arrow keys in Watch View: Left/Right seek ±5s, Up/Down adjust volume."
  (pcase dir
    ('left (etaf-bili--watch-seek-by session -5) 'handled)
    ('right (etaf-bili--watch-seek-by session 5) 'handled)
    ('up (etaf-bili--watch-volume-delta session 10) 'handled)
    ('down (etaf-bili--watch-volume-delta session -10) 'handled)
    (_ 'release)))

(defun etaf-bili--watch-toggle (session)
  "Toggle play/pause in Watch View or active PiP."
  (cond
   ((etaf-value (etaf-bili--session-watch-audio-only-ref session))
    (etaf-bili--bg-audio-toggle session))
   ((etaf-value (etaf-bili--session-pip-active-ref session))
    (etaf-bili--pip-toggle-play session))
   (t
    (etaf-media-watch-play-pause (etaf-bili--session-watch session))
    (etaf-media-watch-tick (etaf-bili--session-watch session)))))

(defun etaf-bili--watch-seek (session seconds)
  "Seek active Watch or PiP playback to SECONDS."
  (let* ((dur (etaf-bili--session-watch-duration session))
         (target (max 0.0 (if (> dur 0) (min (float seconds) dur) (float seconds)))))
    (setf (etaf-bili--session-watch-position session) target)
    (if (etaf-value (etaf-bili--session-watch-audio-only-ref session))
        (progn
          (when (etaf-bili--session-audio-bg-process session)
            (etaf-bili--bg-audio-start session target))
          (etaf-bili--watch-tick-audio session))
      (etaf-media-watch-seek (etaf-bili--session-watch session) target))
    (etaf-bili--save-progress session)))

(defun etaf-bili--watch-seek-by (session delta)
  "Seek active Watch playback by DELTA seconds."
  (etaf-bili--watch-seek session (+ (etaf-bili--session-watch-position session) delta)))

(defun etaf-bili--watch-toggle-quality-menu (session)
  "Toggle the quality picker dialog in Watch View."
  (let ((next (not (etaf-value (etaf-bili--session-watch-quality-menu-ref session)))))
    (when next
      (let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
             (streams (and src (plist-get src :streams)))
             (cur-qid (and src (plist-get src :quality-id)))
             (idx (or (and streams
                           (cl-position cur-qid streams
                                        :key (lambda (s) (plist-get s :id))
                                        :test #'equal))
                      0)))
        (etaf-set-value (etaf-bili--session-watch-quality-cursor-ref session) idx)))
    (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) next)))

(defun etaf-bili--watch-switch-quality (session stream)
  "Switch active Watch video to STREAM plist at the exact current second."
  (when-let* ((cur (etaf-value (etaf-bili--session-watch-source-ref session)))
              (url (plist-get stream :url)))
    (if (equal (plist-get stream :id) (plist-get cur :quality-id))
        (progn
          (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil)
          (etaf-bili--toast
           session (format "当前已是 %s" (or (plist-get stream :label) "该画质")) 'info))
      (let* ((pos (etaf-bili--session-watch-position session))
             (updated (copy-sequence cur)))
        (setq updated (plist-put updated :url url))
        (setq updated (plist-put updated :start pos))
        (setq updated (plist-put updated :quality-id (plist-get stream :id)))
        (setq updated (plist-put updated :quality-label (plist-get stream :label)))
        (setq updated (plist-put updated :codec-label (plist-get stream :codec-label)))
        (setq updated (plist-put updated :backup-urls (plist-get stream :backup-urls)))
        (when (plist-get stream :width)
          (setq updated (plist-put updated :width (plist-get stream :width))))
        (when (plist-get stream :height)
          (setq updated (plist-put updated :height (plist-get stream :height))))
        (when (plist-get stream :fps)
          (setq updated (plist-put updated :fps (plist-get stream :fps))))
        (etaf-bili-store-pref-put "quality" (plist-get stream :id))
        (setf (etaf-bili--session-watch-backup-index session) 0
              (etaf-bili--session-watch-dm-loaded-ass session) nil)
        (etaf-batch
          (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil)
          (etaf-set-value (etaf-bili--session-watch-play-error-ref session) nil)
          (etaf-set-value (etaf-bili--session-watch-source-ref session) updated))
        (etaf-bili--toast session
                          (format "已切换至 %s %s（从 %s 续播）"
                                  (plist-get stream :label)
                                  (or (plist-get stream :codec-label) "")
                                  (etaf-bili--clock pos))
                          'info)))))

(defun etaf-bili--watch-failover-cdn (session &optional auto)
  "Switch active Watch source to its next backup CDN URL at current position."
  (when-let* ((cur (etaf-value (etaf-bili--session-watch-source-ref session))))
    (let* ((backups (plist-get cur :backup-urls))
           (audio-backups (plist-get cur :audio-backup-urls))
           (idx (etaf-bili--session-watch-backup-index session)))
      (if (< idx (length backups))
          (let* ((pos (etaf-bili--session-watch-position session))
                 (updated (copy-sequence cur)))
            (setf (etaf-bili--session-watch-backup-index session) (1+ idx)
                  (etaf-bili--session-watch-dm-loaded-ass session) nil)
            (setq updated (plist-put updated :url (nth idx backups)))
            (setq updated (plist-put updated :start pos))
            (when (and audio-backups (< idx (length audio-backups)))
              (setq updated (plist-put updated :audio-url (nth idx audio-backups))))
            (etaf-batch
              (etaf-set-value (etaf-bili--session-watch-quality-menu-ref session) nil)
              (etaf-set-value (etaf-bili--session-watch-play-error-ref session) nil)
              (etaf-set-value (etaf-bili--session-watch-source-ref session) updated))
            (etaf-bili--toast session
                              (if auto "主线路异常，已自动切换备用线路"
                                (format "已切换备用 CDN 线路 #%d" (1+ idx)))
                              'info))
        (etaf-bili--toast session "没有更多备用线路，正在重新获取地址…" 'info)
        (etaf-bili--watch-retry session)))))

(defun etaf-bili--watch-retry (session)
  "Re-resolve current video stream fresh (bypassing cache) and resume."
  (when-let* ((cur (etaf-value (etaf-bili--session-watch-source-ref session))))
    (let ((pos (etaf-bili--session-watch-position session)))
      (etaf-bili-play-target
       session (list :bvid (plist-get cur :bvid))
       (lambda (source) (etaf-bili--start-playback session source pos))
       (plist-get cur :cid) (plist-get cur :quality-id) t))))

(defun etaf-bili--watch-select-subtitle (session index)
  "Select subtitle track INDEX (or nil to disable) and persist preference."
  (etaf-bili-store-pref-put "subtitle" (not (null index)))
  (etaf-bili--select-subtitle-track session index))

(defun etaf-bili--watch-cycle-subtitle (session)
  "Cycle through available subtitle tracks (and off)."
  (let* ((tracks (etaf-value (etaf-bili--session-watch-subtitles-list-ref session)))
         (cur (etaf-value (etaf-bili--session-watch-subtitle-index-ref session))))
    (if (null tracks)
        (etaf-bili--toast session "当前视频没有可用的 CC / AI 字幕" 'info)
      (let ((next (cond ((null cur) 0)
                        ((< (1+ cur) (length tracks)) (1+ cur))
                        (t nil))))
        (etaf-bili--watch-select-subtitle session next)
        (etaf-bili--toast session
                          (if next
                              (format "字幕：%s" (plist-get (nth next tracks) :label))
                            "字幕：已关闭")
                          'info)))))

(defun etaf-bili--watch-toggle-danmaku (session)
  "Toggle native libass danmaku overlay without shifting video layout."
  (let ((next (not (etaf-value (etaf-bili--session-watch-danmaku-enabled-ref session)))))
    (etaf-set-value (etaf-bili--session-watch-danmaku-enabled-ref session) next)
    (etaf-bili-store-pref-put "danmaku" next)
    (etaf-bili--watch-dm-sync-handle
     session (etaf-bili--session-watch-handle session) next nil nil)
    (etaf-bili--toast session (if next "弹幕：开启" "弹幕：关闭") 'info)))

(defun etaf-bili--watch-set-dm-setting (session key value)
  "Update danmaku display setting KEY to VALUE and hot-reload ASS track."
  (pcase key
    (:area
     (etaf-set-value (etaf-bili--session-watch-dm-area-ref session) value)
     (etaf-bili-store-pref-put "dm-area" (symbol-name value)))
    (:opacity
     (etaf-set-value (etaf-bili--session-watch-dm-opacity-ref session) value)
     (etaf-bili-store-pref-put "dm-opacity" value))
    (:font-size
     (etaf-set-value (etaf-bili--session-watch-dm-size-ref session) value)
     (etaf-bili-store-pref-put "dm-size" (symbol-name value)))
    (:density
     (etaf-set-value (etaf-bili--session-watch-dm-density-ref session) value)
     (etaf-bili-store-pref-put "dm-density" (symbol-name value)))
    (:show-scroll
     (etaf-set-value (etaf-bili--session-watch-dm-scroll-ref session) (and value t))
     (etaf-bili-store-pref-put "dm-scroll" (and value t)))
    (:show-top
     (etaf-set-value (etaf-bili--session-watch-dm-top-ref session) (and value t))
     (etaf-bili-store-pref-put "dm-top" (and value t)))
    (:show-bottom
     (etaf-set-value (etaf-bili--session-watch-dm-bottom-ref session) (and value t))
     (etaf-bili-store-pref-put "dm-bottom" (and value t))))
  (etaf-bili--watch-dm-sync-handle
   session (etaf-bili--session-watch-handle session)
   (etaf-value (etaf-bili--session-watch-danmaku-enabled-ref session)) t nil)
  (when-let* ((ph (etaf-bili--session-pip-handle session)))
    (etaf-bili--watch-dm-sync-handle
     session ph (etaf-value (etaf-bili--session-pip-dm-ref session)) t t)))

(defun etaf-bili--watch-toggle-auto-next (session)
  "Toggle auto-advance to next part/video on end."
  (let ((next (not (etaf-value (etaf-bili--session-watch-auto-next-ref session)))))
    (etaf-set-value (etaf-bili--session-watch-auto-next-ref session) next)
    (etaf-bili-store-pref-put "auto-next" next)))

(defun etaf-bili--watch-toggle-audio-only (session)
  "Switch between full video playback and zero-CPU audio-only background mode."
  (let* ((cur (etaf-value (etaf-bili--session-watch-audio-only-ref session)))
         (next (not cur))
         (pos (etaf-bili--session-watch-position session)))
    (if next
        (progn
          (etaf-set-value (etaf-bili--session-watch-audio-only-ref session) t)
          (etaf-bili--bg-audio-start session pos)
          (etaf-bili--toast session "已进入纯音频模式（按 b 返回列表仍可继续听）" 'info))
      (etaf-bili--bg-audio-stop session)
      (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session))))
        (etaf-set-value (etaf-bili--session-watch-source-ref session)
                        (plist-put (copy-sequence src) :start pos)))
      (etaf-set-value (etaf-bili--session-watch-audio-only-ref session) nil)
      (etaf-bili--toast session "已恢复视频画面" 'info))))

(defun etaf-bili--watch-step-episode (session delta &optional from-end)
  "Move DELTA parts/episodes/videos forward or backward without looping self."
  (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session))))
    (let* ((bvid (plist-get src :bvid))
           (cid (plist-get src :cid))
           (pages (plist-get src :pages))
           (season (plist-get src :season))
           (p-idx (and (> (length pages) 1)
                       (cl-position cid pages :key (lambda (p) (plist-get p :cid)))))
           (s-idx (and (null p-idx) (> (length season) 1)
                       (cl-position bvid season :key (lambda (e) (plist-get e :bvid))))))
      (cond
       ((and p-idx (<= 0 (+ p-idx delta) (1- (length pages))))
        (let ((next-p (nth (+ p-idx delta) pages)))
          (etaf-bili--watch-open-bvid session bvid (plist-get next-p :cid) 0.0)))
       ((and s-idx (<= 0 (+ s-idx delta) (1- (length season))))
        (let ((next-ep (nth (+ s-idx delta) season)))
          (etaf-bili--watch-open-bvid
           session (plist-get next-ep :bvid) (plist-get next-ep :cid) 0.0)))
       (t
        (let* ((count (length (etaf-bili--session-items session)))
               (cur-i (etaf-bili--session-selected session))
               (next-i (+ cur-i delta)))
          (cond
           ((and (> count 0) (<= 0 next-i (1- count)))
            (etaf-bili-move session delta)
            (etaf-bili--play-selected-into-watch session))
           ((and from-end (> delta 0)
                 (car (etaf-value (etaf-bili--session-watch-related-ref session))))
            (let ((rel (car (etaf-value (etaf-bili--session-watch-related-ref session)))))
              (etaf-bili--watch-open-bvid session (plist-get rel :bvid) nil 0.0)))
           (t
            (etaf-bili--toast
             session
             (if (> delta 0) "已经是列表最后一个视频" "已经是列表第一个视频")
             'info)))))))))

(defun etaf-bili--watch-action (session action)
  "Perform signed-in Bilibili ACTION (`:like', `:coin', `:fav', `:toview')."
  (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session))))
    (let ((client (etaf-bili--session-client session))
          (bvid (plist-get src :bvid))
          (aid (plist-get src :aid)))
      (pcase action
        (:like
         (etaf-bili-client-call
          client (list :op :like :bvid bvid :like 1)
          (lambda (reply)
            (if (plist-get reply :error)
                (etaf-bili--toast session (plist-get reply :error) 'error)
              (etaf-set-value (etaf-bili--session-watch-liked-ref session) t)
              (etaf-bili--toast session "点赞成功！" 'ok)))))
        (:coin
         (etaf-bili-client-call
          client (list :op :coin :bvid bvid :multiply 1)
          (lambda (reply)
            (if (plist-get reply :error)
                (etaf-bili--toast session (plist-get reply :error) 'error)
              (etaf-set-value (etaf-bili--session-watch-coined-ref session) t)
              (etaf-bili--toast session "投币成功！" 'ok)))))
        (:toview
         (etaf-bili-client-call
          client (list :op :toview-add :bvid bvid)
          (lambda (reply)
            (if (plist-get reply :error)
                (etaf-bili--toast session (plist-get reply :error) 'error)
              (etaf-set-value (etaf-bili--session-watch-toviewed-ref session) t)
              (etaf-bili--toast session "已加入稍后再看" 'ok)))))
        (:fav
         (let ((mid (etaf-bili--session-account-mid session)))
           (if (not (and (numberp mid) (> mid 0)))
               (etaf-bili--toast session "收藏需要先扫码登录" 'info)
             (etaf-bili-client-call
              client (list :op :fav-folders :mid mid)
              (lambda (reply)
                (if-let* ((first (car (plist-get reply :ok)))
                          (fid (plist-get first :id)))
                    (etaf-bili-client-call
                     client (list :op :fav-add :aid aid :folder-id fid)
                     (lambda (r2)
                       (if (plist-get r2 :error)
                           (etaf-bili--toast session (plist-get r2 :error) 'error)
                         (etaf-set-value (etaf-bili--session-watch-faved-ref session) t)
                         (etaf-bili--toast
                          session (format "已收藏到「%s」" (plist-get first :title)) 'ok))))
                  (etaf-bili--toast
                   session (or (plist-get reply :error) "未找到收藏夹") 'error)))))))))))

(defun etaf-bili--open-external (session)
  "Launch `etaf-bili-external-player' at SESSION's current position."
  (when-let* ((src (etaf-value (etaf-bili--session-watch-source-ref session)))
              (url (plist-get src :url)))
    (let ((prog (executable-find etaf-bili-external-player)))
      (if (not prog)
          (etaf-bili--toast
           session (format "未找到外部播放器：%s" etaf-bili-external-player) 'error)
        (let* ((pos (etaf-bili--session-watch-position session))
               (audio (plist-get src :audio-url))
               (title (or (plist-get src :title) (plist-get src :bvid) "Bilibili"))
               (dm-ass (when (etaf-value (etaf-bili--session-watch-danmaku-enabled-ref session))
                         (etaf-bili--watch-dm-compile session)))
               (args (append
                      (list (format "--referrer=%s" etaf-bili--referer)
                            (format "--user-agent=%s" etaf-bili--user-agent)
                            (format "--force-media-title=%s" title)
                            (format "--start=%.1f" (max 0.0 pos)))
                      (when audio (list (format "--audio-file=%s" audio)))
                      (when (and dm-ass (file-exists-p dm-ass))
                        (list (format "--sub-file=%s" dm-ass)))
                      (list url))))
          (etaf-bili--video-call (etaf-bili--session-watch-handle session) #'etaf-video-pause)
          (etaf-bili--watch-exit-fullscreen session)
          (etaf-bili--bg-audio-stop session)
          (apply #'start-process "etaf-bili-external" nil prog args)
          (etaf-bili--toast
           session (format "已在 %s 中从 %s 打开播放"
                           (file-name-nondirectory prog) (etaf-bili--clock pos))
           'info))))))

(defun etaf-bili--open-browser (session)
  "Open active video in system browser at the current part and timestamp."
  (when-let* ((src (or (etaf-value (etaf-bili--session-watch-source-ref session))
                       (etaf-bili-selected-row session)))
              (bvid (plist-get src :bvid)))
    (let* ((part (or (plist-get src :part-index) 1))
           (sec (max 0 (round (or (etaf-bili--session-watch-position session) 0))))
           (url (format "https://www.bilibili.com/video/%s?p=%d&t=%d" bvid part sec)))
      (browse-url url)
      (etaf-bili--toast session (format "已在浏览器打开 %s" bvid) 'info))))

(provide 'etaf-bili-playback)
;;; etaf-bili-playback.el ends here
