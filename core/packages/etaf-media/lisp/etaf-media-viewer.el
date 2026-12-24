;;; etaf-media-viewer.el --- Open media viewer panel Component -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Open media viewer panel (`etaf-media--viewer-open') owning keyboard
;; shortcuts, zoom, playback polling, and stage/footer transport controls for
;; images, animated GIF/WebP, videos, and audio.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-audio)
(require 'etaf-media-animation)
(require 'etaf-media-video)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)

(defun etaf-media--viewer-sync-meta
    (kind src source-size natural-cache natural-ref audio-meta-ref
          mounted-box buffer kind-input src-input)
  "Probe natural size and audio metadata for viewer outside `:render'."
  (let* ((cache-key (list kind src source-size))
         (nat (or (gethash cache-key natural-cache)
                  (puthash cache-key
                           (or (etaf-media--natural-size kind src source-size)
                               (and (eq kind 'audio) (cons 640 360))
                               '(16 . 9))
                           natural-cache))))
    (unless (equal nat (etaf-value natural-ref))
      (etaf-set-value natural-ref nat))
    (if (eq kind 'audio)
        (let ((meta (etaf-media-probe--audio-metadata
                     src
                     (lambda ()
                       (when (and (car mounted-box) (buffer-live-p buffer)
                                  (eq (etaf-value kind-input) 'audio)
                                  (equal (etaf-value src-input) src))
                         (etaf-set-value
                          audio-meta-ref
                          (etaf-media-probe--audio-metadata src)))))))
          (unless (equal meta (etaf-value audio-meta-ref))
            (etaf-set-value audio-meta-ref meta)))
      (when (etaf-value audio-meta-ref)
        (etaf-set-value audio-meta-ref nil)))))

(defun etaf-media--viewer-header-node
    (header title subtitle muted img-p zoom-step zoom-label zoomed-p zoom-reset
            zoom-actual dark-mode-p toggle-theme video on-open-player
            open-full-player close palette controls)
  "Build the 1-row header flex bar for `etaf-media--viewer-open'."
  (etaf-node
   'flex
   (list :ref header :width 'stretch :height '(lh 1)
         :justify-content 'space-between :align-items 'center
         :padding '((lh 0) (ch 2)))
   (list
    (etaf-node 'box (list :flex-grow 1 :min-width '(ch 0) :height '(lh 1)
                          :overflow 'hidden :wrap-mode 'none)
               (list (etaf-node 'text (list :font-weight 'bold)
                                (list (or title "")))
                     (etaf-node 'text (list :color muted)
                                (list (if subtitle (concat "  " subtitle) "")))))
    (etaf-node
     'flex
     (list :height '(lh 1) :align-items 'center :column-gap '(ch 1))
     (delq nil
           (append
            (when img-p
              (list
               (etaf-node 'etaf-media--control
                          (list :icon 'zoom-out :width 3 :help "缩小 (-)"
                                :palette palette :controls controls
                                :on-press (lambda () (funcall zoom-step -1)))
                          nil)
               (etaf-node 'etaf-media--control
                          (list :label zoom-label :width 6
                                :help "适配窗口 (0) / 100% (1)"
                                :palette palette
                                :on-press (if zoomed-p zoom-reset zoom-actual))
                          nil)
               (etaf-node 'etaf-media--control
                          (list :icon 'zoom-in :width 3 :help "放大 (+)"
                                :palette palette :controls controls
                                :on-press (lambda () (funcall zoom-step 1)))
                          nil)))
            (list
             (etaf-node 'etaf-media--control
                        (list :label (if dark-mode-p "浅底" "暗底")
                              :width 6
                              :help (if dark-mode-p "切换浅色背景 (t)"
                                      "切换暗房背景 (t)")
                              :palette palette
                              :on-press toggle-theme)
                        nil))
            (when (and video (functionp on-open-player))
              (list
               (etaf-node 'etaf-media--control
                          (list :icon 'external-link :width 4
                                :help "在视频播放器打开"
                                :palette palette :controls controls
                                :on-press open-full-player)
                          nil)))
            (etaf-current-slot 'default)
            (list (etaf-node 'etaf-media--control
                             (list :icon 'close :help "Close (Esc)"
                                   :palette palette :controls controls
                                   :on-press close)
                             nil))))))))

(etaf-define-component etaf-media--viewer-open
    (&key kind src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player autoplay (loop :default)
          audio volume start-position in-portal host-theme controls)
  "Render the open media viewer and own its keys, zoom and playback polling."
  :bindings
  ((panel (etaf-local-ref 'panel))
   (header (etaf-local-ref 'header))
   (stage (etaf-local-ref 'stage))
   (footer (etaf-local-ref 'footer))
   (buffer (if-let* ((runtime (etaf-current-runtime)))
               (etaf-runtime-buffer runtime)
             (current-buffer)))
   (handle (make-symbol "etaf-media-viewer"))
   (kind-input (etaf-prop 'kind))
   (src-input (etaf-prop 'src))
   (source-size-input (etaf-prop 'source-size))
   (duration-input (etaf-prop 'duration))
   (autoplay-input (etaf-prop 'autoplay))
   (start-position-input (etaf-prop 'start-position))
   (close-input (etaf-prop 'on-close))
   (previous-input (etaf-prop 'on-previous))
   (next-input (etaf-prop 'on-next))
   (ended-input (etaf-prop 'on-ended))
   (player-input (etaf-prop 'on-open-player))
   (theme-override (etaf-ref nil :name "media-theme-override"))
   (theme-state-box (list 'dark 'dark))
   (natural-ref (etaf-ref '(16 . 9) :name "media-natural-size"))
   (audio-meta-ref (etaf-ref nil :name "media-audio-meta"))
   (mounted-box (list nil))
   (playing (etaf-ref nil :name "media-playing"))
   (position (etaf-ref (float (or start-position 0)) :name "media-position"))
   (total-time (etaf-ref 0 :name "media-duration"))
   (anim-frame (etaf-ref 0 :name "media-anim-frame"))
   (anim-count (etaf-ref 1 :name "media-anim-count"))
   (zoom-ref (etaf-ref 'fit :name "media-zoom"))
   (stage-metrics-box (list '(16 . 9) 800 20))
   (speed (etaf-ref 1 :name "media-speed"))
   (audio-ref (etaf-ref (if (eq audio :default) (and etaf-video-audio t) (and audio t))
                        :name "media-audio"))
   (volume-ref (etaf-ref (max 0 (min 100 (round (or volume etaf-video-audio-volume))))
                         :name "media-volume"))
   (ended-seen nil)
   (ended-src nil)
   (duration-value
    (lambda ()
      (if (eq (etaf-value kind-input) 'audio)
          (let ((d (etaf-value duration-input))
                (t0 (etaf-value total-time)))
            (if (and (numberp d) (> d 0)) d (or t0 0)))
        (etaf-value total-time))))
   (clock (etaf-computed
           (lambda ()
             (format "%s / %s"
                     (etaf-media--clock (etaf-value position))
                     (etaf-media--clock (funcall duration-value))))))
   (anim-counter (etaf-computed
                  (lambda ()
                    (format "%d / %d"
                            (1+ (etaf-value anim-frame))
                            (max 1 (etaf-value anim-count))))))
   (anim-progress (etaf-computed
                   (lambda ()
                     (let ((total (max 1 (etaf-value anim-count))))
                       (if (> total 1)
                           (min 100 (* 100.0 (/ (float (1+ (etaf-value anim-frame))) total)))
                         100)))))
   (progress (etaf-computed
              (lambda ()
                (let ((total (funcall duration-value)))
                  (if (> total 0)
                      (min 100 (* 100.0 (/ (etaf-value position) total)))
                    0)))))
   (natural-cache (make-hash-table :test #'equal))
   (return-focus
    (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
      (delq nil (list (etaf-focused-host-ref runtime)))))
   (saved-win (unless in-portal
                (and (buffer-live-p buffer)
                     (or (and (eq (window-buffer (selected-window)) buffer)
                              (selected-window))
                         (get-buffer-window buffer t)))))
   (saved-point (unless in-portal
                  (when (buffer-live-p buffer)
                    (with-current-buffer buffer (point)))))
   (saved-win-start (when (window-live-p saved-win)
                      (window-start saved-win)))
   (timer nil)
   (mounted-p nil)
   (active-media-key nil)
   (cursor-restore nil)
   (audio-player nil)
   (poll-sync-box (list nil))
   (image-p (lambda () (eq (etaf-value kind-input) 'image)))
   (video-p (lambda () (eq (etaf-value kind-input) 'video)))
   (anim-p (lambda () (eq (etaf-value kind-input) 'animation)))
   (audio-p (lambda () (eq (etaf-value kind-input) 'audio)))
   (control (lambda (function &rest args)
              (when (or (funcall video-p) (funcall anim-p))
                (condition-case nil (apply function handle args)
                  (user-error nil)))))
   (audio-stop
    (lambda ()
      (let ((plr audio-player))
        (setq audio-player nil)
        (when plr
          (etaf-media-audio--destroy plr)))))
   (audio-start
    (lambda (at &optional reuse-player)
      (let ((cur-src (etaf-value src-input))
            (cur-speed (etaf-value speed))
            (cur-vol (etaf-value volume-ref))
            (cur-muted (not (etaf-value audio-ref)))
            (cur-dur (funcall duration-value))
            (on-audio-ended
             (lambda (ended-obj)
               (when (and mounted-p (eq ended-obj audio-player))
                 (etaf-set-value playing nil)
                 (let ((tot (funcall duration-value)))
                   (when (> tot 0) (etaf-set-value position tot)))
                 (when (functionp (car poll-sync-box))
                   (funcall (car poll-sync-box)))
                 (let ((cb (etaf-value ended-input)))
                   (when (functionp cb) (funcall cb))))))
            (on-audio-stopped
             (lambda (stopped-obj)
               (when (eq stopped-obj audio-player)
                 (setq audio-player nil)
                 (when (and mounted-p (buffer-live-p buffer))
                   (etaf-set-value playing nil)
                   (when (functionp (car poll-sync-box))
                     (funcall (car poll-sync-box)))))))
            (ok nil))
        (if (and reuse-player audio-player)
            (setq ok (etaf-media-audio--load
                      audio-player cur-src
                      :start at :playing t
                      :duration cur-dur
                      :volume cur-vol
                      :muted cur-muted
                      :speed cur-speed
                      :on-ended on-audio-ended))
          (funcall audio-stop)
          (setq audio-player
                (etaf-media-audio--create
                 cur-src
                 :start at :speed cur-speed
                 :volume cur-vol :muted cur-muted
                 :duration cur-dur
                 :playing t
                 :on-ended on-audio-ended
                 :on-stopped on-audio-stopped)
                ok (and audio-player t)))
        (when ok
          (etaf-set-value playing t)
          (etaf-set-value position (float at))))))
   (poll (lambda ()
           (cond
            ((funcall audio-p)
             (when audio-player
               (when-let* ((st (etaf-media-audio--poll audio-player)))
                 (let ((pos (or (plist-get st :position) 0.0))
                       (dur (or (plist-get st :duration) 0.0))
                       (pl (and (plist-get st :playing) t)))
                   (unless (equal pos (etaf-value position))
                     (etaf-set-value position pos))
                   (when (and (> dur 0) (not (equal dur (etaf-value total-time))))
                     (etaf-set-value total-time dur))
                   (unless (eq pl (and (etaf-value playing) t))
                     (etaf-set-value playing pl))))))
            ((funcall anim-p)
             (let ((cur-src (etaf-value src-input)))
               (unless (equal cur-src ended-src)
                 (setq ended-src cur-src ended-seen nil)))
             (when-let* ((state (etaf-media--safe-call #'etaf-animated-image-state handle)))
               (etaf-set-value playing (and (plist-get state :playing) t))
               (etaf-set-value anim-frame (or (plist-get state :frame) 0))
               (etaf-set-value anim-count (max 1 (or (plist-get state :frame-count) 1)))
               (if (plist-get state :ended)
                   (unless ended-seen
                     (setq ended-seen t)
                     (let ((cb (etaf-value ended-input)))
                       (when (functionp cb) (funcall cb))))
                 (setq ended-seen nil))))
            ((funcall video-p)
             (let ((cur-src (etaf-value src-input)))
               (unless (equal cur-src ended-src)
                 (setq ended-src cur-src ended-seen nil)))
             (when-let* ((state (etaf-media--safe-call #'etaf-video-state handle)))
               (etaf-set-value playing (and (plist-get state :playing) t))
               (etaf-set-value position (or (plist-get state :position) 0))
               (etaf-set-value total-time (or (plist-get state :duration) 0))
               (if (plist-get state :ended)
                   (unless ended-seen
                     (setq ended-seen t)
                     (let ((cb (etaf-value ended-input)))
                       (when (functionp cb) (funcall cb))))
                 (setq ended-seen nil)))))
           (when (functionp (car poll-sync-box))
             (funcall (car poll-sync-box)))))
   (sync-poll-timer
    (lambda ()
      (let* ((cur-kind (etaf-value kind-input))
             (need (and mounted-p
                        (buffer-live-p buffer)
                        (cond
                         ((eq cur-kind 'video) t)
                         ((memq cur-kind '(audio animation))
                          (and (etaf-value playing) t))
                         (t nil)))))
        (cond
         ((and need (not (timerp timer)))
          (setq timer (run-at-time 0.25 0.25
                                   (lambda ()
                                     (if (and mounted-p (buffer-live-p buffer))
                                         (funcall poll)
                                       (when (timerp timer) (cancel-timer timer))
                                       (setq timer nil))))))
         ((and (not need) (timerp timer))
          (cancel-timer timer)
          (setq timer nil))))))
   (sync-media-source
    (lambda (initial-p)
      (let* ((cur-kind (etaf-value kind-input))
             (cur-src (etaf-value src-input))
             (next-key (cons cur-kind cur-src)))
        (when (or initial-p (not (equal next-key active-media-key)))
          (let ((was-audio (eq (car-safe active-media-key) 'audio))
                (was-playing (and (not initial-p)
                                  (eq (car-safe active-media-key) 'audio)
                                  (or audio-player (etaf-value playing))))
                (start-at (float (or (etaf-value start-position-input) 0)))
                (should-auto (etaf-value autoplay-input)))
            (setq active-media-key next-key
                  ended-src cur-src
                  ended-seen nil)
            (let ((reuse-plr (and was-audio (eq cur-kind 'audio) audio-player
                                  (or should-auto was-playing))))
              (unless reuse-plr
                (funcall audio-stop))
              (etaf-set-value position start-at)
              (etaf-set-value playing nil)
              (unless (eq cur-kind 'video)
                (etaf-set-value total-time 0))
              (unless initial-p
                (etaf-set-value zoom-ref 'fit))
              (when (eq cur-kind 'video)
                (etaf-media-audio--stop-active))
              (when (and (eq cur-kind 'audio)
                         (or should-auto was-playing))
                (funcall audio-start start-at reuse-plr))
              (funcall poll)))))))
   (toggle (lambda ()
             (cond
              ((funcall audio-p)
               (if audio-player
                   (let ((next (not (etaf-value playing))))
                     (etaf-media-audio--set-playing audio-player next)
                     (etaf-set-value playing next))
                 (let ((start-at (let ((cur (or (etaf-value position) 0.0))
                                       (tot (funcall duration-value)))
                                   (if (and (> tot 0) (>= cur (- tot 0.25))) 0.0 cur))))
                   (funcall audio-start start-at))))
              ((funcall anim-p)
               (funcall control #'etaf-animated-image-toggle))
              (t (funcall control #'etaf-video-toggle-playback)))
             (funcall poll)))
   (step-anim (lambda (delta)
                (when (funcall anim-p)
                  (funcall control (if (< delta 0)
                                       #'etaf-animated-image-step-back
                                     #'etaf-animated-image-step))
                  (funcall poll))))
   (zoom-step (lambda (delta)
                (when (funcall image-p)
                  (let ((next (etaf-media--step-zoom
                               (etaf-value zoom-ref) delta
                               (nth 0 stage-metrics-box)
                               (nth 1 stage-metrics-box)
                               (nth 2 stage-metrics-box))))
                    (etaf-set-value zoom-ref next)))))
   (zoom-reset (lambda ()
                 (when (funcall image-p)
                   (etaf-set-value zoom-ref 'fit))))
   (zoom-actual (lambda ()
                  (when (funcall image-p)
                    (etaf-set-value zoom-ref 1.0))))
   (seek-to-seconds (lambda (seconds)
                      (let ((target (max 0 (if (> (funcall duration-value) 0)
                                               (min seconds (funcall duration-value))
                                             seconds))))
                        (if (funcall audio-p)
                            (progn
                              (when audio-player
                                (etaf-media-audio--seek audio-player target))
                              (etaf-set-value position target))
                          (funcall control #'etaf-video-seek target)
                          (etaf-set-value position target)))))
   (seek-by (lambda (delta)
              (funcall seek-to-seconds (+ (etaf-value position) delta))))
   (seek-to (lambda (percent)
              (when (> (funcall duration-value) 0)
                (funcall seek-to-seconds
                         (* (funcall duration-value) (/ percent 100.0))))))
   (cycle-speed (lambda ()
                  (let ((next (or (cadr (member (etaf-value speed) etaf-media--speeds))
                                  (car etaf-media--speeds))))
                    (etaf-set-value speed next)
                    (when (and (funcall audio-p) audio-player)
                      (etaf-media-audio--set-speed audio-player next)))))
   (toggle-audio (lambda ()
                   (let ((next (not (etaf-value audio-ref))))
                     (etaf-set-value audio-ref next)
                     (when (and (funcall audio-p) audio-player)
                       (etaf-media-audio--set-mute audio-player (not next))))))
   (change-volume (lambda (delta)
                    (let ((next (max 0 (min 100 (+ (etaf-value volume-ref) delta)))))
                      (etaf-set-value volume-ref next)
                      (when (and (> next 0) (not (etaf-value audio-ref)))
                        (etaf-set-value audio-ref t))
                      (when (and (funcall audio-p) audio-player)
                        (etaf-media-audio--set-volume audio-player next)
                        (etaf-media-audio--set-mute
                         audio-player (not (etaf-value audio-ref)))))))
   (navigate (lambda (direction)
               (etaf-set-value zoom-ref 'fit)
               (let ((callback (etaf-value (if (eq direction 'next)
                                               next-input
                                             previous-input))))
                 (when (functionp callback) (funcall callback)))))
   (open-full-player (lambda ()
                       (when-let* ((cb (etaf-value player-input))
                                   ((functionp cb)))
                         (let ((cur (etaf-value src-input))
                               (pos (etaf-value position)))
                           (funcall cb cur pos)))))
   (close (lambda ()
            (funcall audio-stop)
            (let ((callback (etaf-value close-input)))
              (when (functionp callback) (funcall callback)))))
   (panel-press (lambda ()
                  (unless (etaf-event-pointer-p)
                    (funcall toggle))))
   (swipe (lambda (direction)
            (funcall navigate (if (eq direction 'left) 'next 'previous))))
   (toggle-theme
    (lambda ()
      (let* ((base-app (car theme-state-box))
             (cur-app (cadr theme-state-box))
             (target (if (eq cur-app 'dark) 'light 'dark)))
        (etaf-set-value theme-override
                        (if (eq target base-app) nil target)))))
   (keys
    (list (list "q" close "关闭")
          (list "t" toggle-theme "切换浅底 / 暗底")
          (list "SPC" toggle "播放/暂停")
          (list "+" (lambda () (funcall zoom-step 1)) "放大图片")
          (list "=" (lambda () (funcall zoom-step 1)) "放大图片")
          (list "-" (lambda () (funcall zoom-step -1)) "缩小图片")
          (list "0" zoom-reset "适配窗口")
          (list "1" zoom-actual "原始尺寸 100%")
          (list "j" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall seek-by -10))) "后退 10 秒")
          (list "l" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall seek-by 10))) "前进 10 秒")
          (list "[" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall change-volume -10))) "降低音量")
          (list "]" (lambda () (when (or (funcall video-p) (funcall audio-p))
                                 (funcall change-volume 10))) "提高音量")
          (list "p" (lambda () (funcall navigate 'previous)) "上一项")
          (list "n" (lambda () (funcall navigate 'next)) "下一项")
          (list "," (lambda () (funcall step-anim -1)) "上一帧")
          (list "m" toggle-audio "静音/声音")
          (list "s" (lambda () (when (funcall anim-p) (funcall cycle-speed))) "切换倍速")
          (list "." (lambda ()
                      (if (funcall anim-p)
                          (funcall step-anim 1)
                        (funcall cycle-speed)))
                "下一帧 / 倍速")))
   (direction
    (lambda (direction)
      (pcase direction
        ('left (if (funcall video-p) (funcall seek-by -10) (funcall navigate 'previous))
               'handled)
        ('right (if (funcall video-p) (funcall seek-by 10) (funcall navigate 'next))
                'handled)
        (_ 'release)))))
  :setup
  (progn
    (setcar poll-sync-box sync-poll-timer)
    (etaf-watch
     (lambda ()
       (list (etaf-value kind-input)
             (etaf-value src-input)
             (etaf-value source-size-input)))
     (lambda (cur _old)
       (etaf-media--viewer-sync-meta
        (nth 0 cur) (nth 1 cur) (nth 2 cur)
        natural-cache natural-ref audio-meta-ref
        mounted-box buffer kind-input src-input))
     :immediate t :flush 'pre :test #'equal)
    (etaf-on-mounted
     (lambda ()
       (setq mounted-p t)
       (setcar mounted-box t)
       (when-let* ((runtime (or (etaf-current-runtime)
                                (etaf-runtime-for-buffer buffer)))
                   ((etaf-runtime-mounted-p runtime)))
         (condition-case nil (etaf-focus runtime panel)
           ((etaf-event-error etaf-runtime-error) nil)))
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq cursor-restore (list (local-variable-p 'cursor-type) cursor-type))
           (setq-local cursor-type nil)))
       (funcall sync-media-source t)))
    (etaf-on-updated
     (lambda ()
       (when mounted-p
         (funcall sync-media-source nil))))
    (etaf-on-unmounted
     (lambda ()
       (setq mounted-p nil
             active-media-key nil)
       (setcar mounted-box nil)
       (funcall audio-stop)
       (when timer (cancel-timer timer) (setq timer nil))
       (when (and cursor-restore (buffer-live-p buffer))
         (with-current-buffer buffer
           (if (car cursor-restore)
               (setq-local cursor-type (cadr cursor-restore))
             (kill-local-variable 'cursor-type)))
         (setq cursor-restore nil))
       (when-let* ((runtime (etaf-runtime-for-buffer buffer))
                   ((etaf-runtime-mounted-p runtime)))
         (dolist (target return-focus)
           (when (etaf-host-ref-position runtime target)
             (condition-case nil (etaf-focus runtime target)
               ((etaf-event-error etaf-runtime-error) nil)))))
       (unless in-portal
         (etaf-media--restore-window-state buffer saved-win saved-point saved-win-start)
         (etaf-next-tick
          (lambda ()
            (etaf-media--restore-window-state
             buffer saved-win saved-point saved-win-start)))))))
  :render
  (let* ((viewport (or (etaf-viewport) (etaf-runtime-viewport)))
         (lines (max 8 (or (cdr viewport) 24)))
         (visible-top (if in-portal 0 (etaf-media--window-visible-top-line buffer)))
         (cell (etaf-canvas-cell))
         (cw (max 1 (car cell)))
         (lh (max 1 (cdr cell)))
         (video (eq kind 'video))
         (anim (eq kind 'animation))
         (img-p (eq kind 'image))
         (eff-loop (if (eq loop :default) anim (and loop t)))
         (playable (memq kind '(video audio)))
         (stage-playable (memq kind '(video audio animation)))
         (stage-rows (max 3 (- lines 6)))
         (stage-px (max (* 4 cw)
                        (- (car viewport) (* 2 etaf-media--gutter cw))))
         (natural (or (etaf-value natural-ref) '(16 . 9)))
         (_ (progn
              (setcar stage-metrics-box natural)
              (setcar (nthcdr 1 stage-metrics-box) stage-px)
              (setcar (nthcdr 2 stage-metrics-box) stage-rows)))
         (cur-zoom (if img-p (etaf-value zoom-ref) 'fit))
         (zoomed-p (and img-p (numberp cur-zoom)))
         (zoom-label (if zoomed-p (format "%d%%" (round (* 100 cur-zoom))) "适配"))
         (grid (etaf-media--viewer-grid natural stage-px stage-rows playable
                                        (when zoomed-p cur-zoom)))
         (video-src (if video (etaf-media--with-start src start-position) src))
         (base-palette (etaf-media--resolve-palette host-theme nil))
         (palette (if-let* ((ov (etaf-value theme-override)))
                      (etaf-media--resolve-palette host-theme ov)
                    base-palette))
         (_ (progn
              (setcar theme-state-box (plist-get base-palette :appearance))
              (setcar (cdr theme-state-box) (plist-get palette :appearance))))
         (dark-mode-p (eq (plist-get palette :appearance) 'dark))
         (fg (plist-get palette :fg))
         (muted (plist-get palette :muted))
         (ctrl (plist-get palette :control))
         (track (plist-get palette :track))
         (scrim-bg (plist-get palette :scrim))
         (accent (etaf-media--style-token :ui-accent)))
    (cl-flet ((arrow (icon callback help)
                (etaf-node 'flex
                           (list :width (list 'ch etaf-media--gutter)
                                 :height (list 'lh stage-rows)
                                 :justify-content 'center :align-items 'center)
                           (when callback
                             (list (etaf-node 'etaf-media--control
                                              (list :icon icon :help help
                                                    :palette palette
                                                    :controls controls
                                                    :on-press callback)
                                              nil)))))
              (air () (etaf-node 'box (list :height '(lh 1)) nil)))
      (let* ((panel-attrs
              (append
               (list :ref panel :role 'dialog :aria-label (or title "媒体预览")
                     :tab-index -1 :on-dismiss close
                     :keys keys :on-direction direction
                     :width '(% 100) :height (list 'lh lines)
                     :background-color scrim-bg :color fg
                     :pointer 'arrow :on-press panel-press :on-swipe swipe)
               (if in-portal
                   (list :focus-scope 'local)
                 (list :focus-scope 'modal
                       :position 'absolute :layer 'root :z-index 1002
                       :left '(px 0) :top (list 'lh visible-top)))))
             (viewer-panel
              (etaf-node
               'column
               panel-attrs
               (list
                (air)
                ;; Header: title & counter on the left, zoom/theme/player/close on the right.
                (etaf-media--viewer-header-node
                 header title subtitle muted img-p zoom-step zoom-label zoomed-p
                 zoom-reset zoom-actual dark-mode-p toggle-theme video
                 on-open-player open-full-player close palette controls)
                (air)
                ;; Stage: the media centered between optional navigation arrows.
                (etaf-node
                 'flex
                 (list :width 'stretch :height (list 'lh stage-rows) :align-items 'center)
                 (list
                  (arrow 'chevron-left on-previous "上一项 (p / ←)")
                  (etaf-node
                   'flex
                   (append
                    (list :flex-grow 1 :min-width '(ch 0) :height (list 'lh stage-rows)
                          :justify-content 'center :align-items 'center)
                    (when zoomed-p (list :overflow 'scroll)))
                   (list
                    (if (eq kind 'audio)
                        (etaf-media--audio-stage
                         stage src title caption palette accent
                         (and (etaf-value playing) t)
                         stage-px stage-rows cw lh toggle
                         (etaf-value audio-meta-ref) controls)
                      (etaf-node
                       'box
                       (list :ref stage
                             :tab-index -1
                             :width (list 'ch (car grid))
                             :height (list 'lh (cdr grid))
                             :overflow 'hidden
                             :on-press (when stage-playable toggle)
                             :help-echo (when stage-playable "播放/暂停 (Space)"))
                       (list
                        (cond
                         (video
                          (etaf-node 'etaf-video
                                     (list :src video-src :columns (car grid) :rows (cdr grid)
                                           :handle handle :autoplay autoplay
                                           :loop eff-loop
                                           :audio audio-ref :volume volume-ref :speed speed)
                                     nil))
                         (anim
                          (etaf-node 'etaf-animated-image
                                     (list :src src :columns (car grid) :rows (cdr grid)
                                           :handle handle :autoplay autoplay
                                           :loop eff-loop :speed speed
                                           :background scrim-bg)
                                     nil))
                         (t
                          (etaf-node 'image (list :src src :columns (car grid)
                                                  :rows (cdr grid))
                                     nil))))))))
                  (arrow 'chevron-right on-next "下一项 (n / →)")))
                (air)
                ;; Footer: transport bar for video/audio, frame bar for animation, caption for images.
                (cond
                 (playable
                  (etaf-node
                   'flex
                   (list :ref footer :width 'stretch :height '(lh 1) :align-items 'center
                         :padding (list '(lh 0) (list 'ch etaf-media--gutter))
                         :column-gap '(ch 1))
                   (list
                    (etaf-node 'etaf-media--toggle-icon
                               (list :value playing :off 'play :on 'pause :set 'svg
                                     :size 0.9 :min-width 4
                                     :color ctrl :controls controls
                                     :help-echo "播放/暂停 (Space)"
                                     :on-press toggle)
                               nil)
                    (etaf-node 'etaf-media--control
                               (list :label "−10" :help "后退 10 秒 (j)"
                                     :palette palette
                                     :on-press (lambda () (funcall seek-by -10)))
                               nil)
                    (etaf-node 'etaf-media--control
                               (list :label "+10" :help "前进 10 秒 (l)"
                                     :palette palette
                                     :on-press (lambda () (funcall seek-by 10)))
                               nil)
                    (etaf-node 'box (list :width '(ch 17) :height '(lh 1) :text-align 'center
                                          :flex-shrink 0 :color muted)
                               (list (etaf-view (text (expr (etaf-value clock))))))
                    (etaf-node 'flex (list :flex-grow 1 :flex-basis '(ch 0)
                                           :min-width '(ch 4) :height '(lh 1))
                               (list (etaf-node 'etaf-media--scrubber
                                                (list :min 0 :max 100 :bar-height 35
                                                      :value progress
                                                      :color accent
                                                      :track-color track
                                                      :label "定位"
                                                      :controls controls
                                                      :on-commit seek-to)
                                                nil)))
                    (etaf-node 'etaf-media--control
                               (list :label (format "%gx" (etaf-value speed)) :width 6
                                     :help "倍速 (.)"
                                     :palette palette
                                     :on-press cycle-speed)
                               nil)
                    (etaf-node 'etaf-media--toggle-icon
                               (list :value audio-ref :off 'volume-mute :on 'volume :set 'svg
                                     :size 0.9 :min-width 4
                                     :color ctrl :controls controls
                                     :help-echo "静音 (m)，音量 ([ / ])"
                                     :on-press toggle-audio)
                               nil))))
                 (anim
                  (etaf-node
                   'flex
                   (list :ref footer :width 'stretch :height '(lh 1) :align-items 'center
                         :padding (list '(lh 0) (list 'ch etaf-media--gutter))
                         :column-gap '(ch 1))
                   (delq nil
                         (list
                          (etaf-node 'etaf-media--toggle-icon
                                     (list :value playing :off 'play :on 'pause :set 'svg
                                           :size 0.9 :min-width 4
                                           :color ctrl :controls controls
                                           :help-echo "播放/暂停 (Space)"
                                           :on-press toggle)
                                     nil)
                          (etaf-node 'etaf-media--control
                                     (list :icon 'step-back :width 3 :help "上一帧 (,)"
                                           :palette palette :controls controls
                                           :on-press (lambda () (funcall step-anim -1)))
                                     nil)
                          (etaf-node 'etaf-media--control
                                     (list :icon 'step-forward :width 3 :help "下一帧 (.)"
                                           :palette palette :controls controls
                                           :on-press (lambda () (funcall step-anim 1)))
                                     nil)
                          (etaf-node 'box (list :width '(ch 11) :height '(lh 1) :text-align 'center
                                                :flex-shrink 0 :color muted)
                                     (list (etaf-view (text (expr (etaf-value anim-counter))))))
                          (etaf-node 'flex (list :flex-grow 1 :flex-basis '(ch 0)
                                                 :min-width '(ch 4) :height '(lh 1))
                                     (list (etaf-node 'etaf-media--scrubber
                                                      (list :min 0 :max 100 :bar-height 35
                                                            :value anim-progress
                                                            :color accent
                                                            :track-color track
                                                            :disabled t
                                                            :controls controls
                                                            :label "动图帧进度")
                                                      nil)))
                          (etaf-node 'etaf-media--control
                                     (list :label (format "%gx" (etaf-value speed)) :width 6
                                           :help "切换倍速 (s)"
                                           :palette palette
                                           :on-press cycle-speed)
                                     nil)
                          (when (and (stringp caption) (not (string-empty-p caption)))
                            (etaf-node 'box (list :max-width '(ch 24) :height '(lh 1)
                                                  :overflow 'hidden :wrap-mode 'none
                                                  :color muted)
                                       (list (etaf-node 'text nil (list caption)))))))))
                 (t
                  (etaf-node 'box (list :ref footer :width 'stretch :height '(lh 1)
                                        :overflow 'hidden :wrap-mode 'none
                                        :text-align 'center :color muted)
                             (list (or caption "")))))
                (air)))))
        (if in-portal
            viewer-panel
          (let ((scrim
                 (etaf-node
                  'box
                  (list :position 'absolute :layer 'root :z-index 1001
                        :left '(px 0) :top '(lh 0) :width '(% 100) :height '(% 100)
                        :background-color scrim-bg
                        :role 'presentation :tab-index -1
                        :pointer 'arrow)
                  nil)))
            (etaf-node 'fragment nil (list scrim viewer-panel))))))))

(provide 'etaf-media-viewer)
;;; etaf-media-viewer.el ends here
