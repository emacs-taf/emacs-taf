;;; etaf-media-viewer.el --- Open media viewer panel Component -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Open media viewer panel (`etaf-media--viewer-open') owning keyboard
;; shortcuts, zoom, `etaf-media-transport'-backed playback polling, and
;; modular header/stage/footer sub-builders for images, animated GIF/WebP,
;; videos, and audio with zero `:render' `setcar' side channels.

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
(require 'etaf-media-transport)

(cl-defstruct (etaf-media--viewer-session
               (:constructor etaf-media--viewer-session--make))
  "Mutable non-render lifecycle state for one mounted `etaf-media--viewer-open'."
  buffer handle in-portal
  return-focus saved-win saved-point saved-win-start
  mounted-p active-media-key cursor-restore)

(defun etaf-media--viewer-sync-meta
    (kind src source-size natural-cache natural-ref audio-meta-ref
          sess kind-input src-input)
  "Probe natural size and audio metadata for viewer outside `:render'."
  (let* ((cache-key (list kind src source-size))
         (nat (or (gethash cache-key natural-cache)
                  (puthash cache-key
                           (or (etaf-media--natural-size kind src source-size)
                               (and (eq kind 'audio) (cons 640 360))
                               '(16 . 9))
                           natural-cache)))
         (buf (etaf-media--viewer-session-buffer sess)))
    (unless (equal nat (etaf-value natural-ref))
      (etaf-set-value natural-ref nat))
    (if (eq kind 'audio)
        (let ((meta (etaf-media-probe--audio-metadata
                     src
                     (lambda ()
                       (when (and (etaf-media--viewer-session-mounted-p sess)
                                  (buffer-live-p buf)
                                  (eq (etaf-value kind-input) 'audio)
                                  (equal (etaf-value src-input) src))
                         (etaf-set-value
                          audio-meta-ref
                          (etaf-media-probe--audio-metadata src)))))))
          (unless (equal meta (etaf-value audio-meta-ref))
            (etaf-set-value audio-meta-ref meta)))
      (when (etaf-value audio-meta-ref)
        (etaf-set-value audio-meta-ref nil)))))

(defun etaf-media--viewer-stage-metrics (buffer in-portal natural-ref)
  "Compute live stage metrics plist without mutating state in `:render'."
  (let* ((rt (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
         (viewport (or (etaf-viewport)
                       (and rt (etaf-runtime-viewport rt))
                       '(640 . 24)))
         (lines (max 8 (or (cdr viewport) 24)))
         (visible-top (if in-portal 0 (etaf-media--window-visible-top-line buffer)))
         (cell (etaf-canvas-cell))
         (cw (max 1 (car cell)))
         (lh (max 1 (cdr cell)))
         (stage-rows (max 3 (- lines 6)))
         (stage-px (max (* 4 cw)
                        (- (or (car viewport) 640) (* 2 etaf-media--gutter cw))))
         (natural (or (etaf-value natural-ref) '(16 . 9))))
    (list :lines lines :visible-top visible-top :cw cw :lh lh
          :stage-rows stage-rows :stage-px stage-px :natural natural)))

;;;; Pure View Sub-Builders

(defun etaf-media--viewer-header-node
    (header title subtitle muted img-p zoom-label zoomed-p dark-mode-p
            video on-open-player act palette controls)
  "Build the 1-row header flex bar for `etaf-media--viewer-open'."
  (let ((zoom-step (plist-get act :zoom-step))
        (zoom-reset (plist-get act :zoom-reset))
        (zoom-actual (plist-get act :zoom-actual)))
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
                                  :help "适配窗口 (0) / 100% (1)" :palette palette
                                  :on-press (if zoomed-p zoom-reset zoom-actual))
                            nil)
                 (etaf-node 'etaf-media--control
                            (list :icon 'zoom-in :width 3 :help "放大 (+)"
                                  :palette palette :controls controls
                                  :on-press (lambda () (funcall zoom-step 1)))
                            nil)))
              (list
               (etaf-node 'etaf-media--control
                          (list :label (if dark-mode-p "浅底" "暗底") :width 6
                                :help (if dark-mode-p "切换浅色背景 (t)"
                                        "切换暗房背景 (t)")
                                :palette palette
                                :on-press (plist-get act :toggle-theme))
                          nil))
              (when (and video (functionp on-open-player))
                (list (etaf-node 'etaf-media--control
                                 (list :icon 'external-link :width 4
                                       :help "在视频播放器打开"
                                       :palette palette :controls controls
                                       :on-press (plist-get act :open-full-player))
                                 nil)))
              (etaf-current-slot 'default)
              (list (etaf-node 'etaf-media--control
                               (list :icon 'close :help "Close (Esc)"
                                     :palette palette :controls controls
                                     :on-press (plist-get act :close))
                               nil)))))))))

(defun etaf-media--viewer-arrow-node (icon callback help stage-rows palette controls)
  "Build one lateral gallery navigation arrow column."
  (etaf-node
   'flex (list :width (list 'ch etaf-media--gutter)
               :height (list 'lh stage-rows)
               :justify-content 'center :align-items 'center)
   (when callback
     (list (etaf-node 'etaf-media--control
                      (list :icon icon :help help :palette palette
                            :controls controls :on-press callback)
                      nil)))))

(defun etaf-media--viewer-stage-node
    (stage kind src video-src title caption grid zoomed-p stage-px stage-rows
           cw lh handle autoplay eff-loop tr audio-meta palette accent
           scrim-bg on-previous on-next toggle controls)
  "Build the centered media stage between optional previous/next arrows."
  (let ((video (eq kind 'video))
        (anim (eq kind 'animation))
        (stage-playable (memq kind '(video audio animation)))
        (playing-ref (etaf-media-transport-playing-ref tr)))
    (etaf-node
     'flex (list :width 'stretch :height (list 'lh stage-rows) :align-items 'center)
     (list
      (etaf-media--viewer-arrow-node
       'chevron-left on-previous "上一项 (p / ←)" stage-rows palette controls)
      (etaf-node
       'flex
       (append (list :flex-grow 1 :min-width '(ch 0)
                     :height (list 'lh stage-rows)
                     :justify-content 'center :align-items 'center)
               (when zoomed-p (list :overflow 'scroll)))
       (list
        (if (eq kind 'audio)
            (etaf-media--audio-stage
             stage src title caption palette accent
             (and (etaf-value playing-ref) t)
             stage-px stage-rows cw lh toggle audio-meta controls)
          (etaf-node
           'box (list :ref stage :tab-index -1
                      :width (list 'ch (car grid)) :height (list 'lh (cdr grid))
                      :overflow 'hidden
                      :on-press (when stage-playable toggle)
                      :help-echo (when stage-playable "播放/暂停 (Space)"))
           (list
            (cond
             (video
              (etaf-node 'etaf-video
                         (list :src video-src :columns (car grid) :rows (cdr grid)
                               :handle handle :autoplay autoplay :loop eff-loop
                               :audio (etaf-media-transport-audio-ref tr)
                               :volume (etaf-media-transport-volume-ref tr)
                               :speed (etaf-media-transport-speed-ref tr))
                         nil))
             (anim
              (etaf-node 'etaf-animated-image
                         (list :src src :columns (car grid) :rows (cdr grid)
                               :handle handle :autoplay autoplay :loop eff-loop
                               :speed (etaf-media-transport-speed-ref tr)
                               :background scrim-bg)
                         nil))
             (t
              (etaf-node 'image
                         (list :src src :columns (car grid) :rows (cdr grid))
                         nil))))))))
      (etaf-media--viewer-arrow-node
       'chevron-right on-next "下一项 (n / →)" stage-rows palette controls)))))

(defun etaf-media--viewer-playable-footer
    (footer tr palette accent act controls)
  "Build the 1-row transport footer bar for video and audio media."
  (let ((ctrl (plist-get palette :control))
        (muted (plist-get palette :muted))
        (track (plist-get palette :track))
        (playing (etaf-media-transport-playing-ref tr))
        (clock (etaf-media-transport-clock-ref tr))
        (progress (etaf-media-transport-progress-ref tr))
        (speed (etaf-media-transport-speed-ref tr))
        (audio-ref (etaf-media-transport-audio-ref tr))
        (seek-by (plist-get act :seek-by)))
    (etaf-node
     'flex (list :ref footer :width 'stretch :height '(lh 1) :align-items 'center
                 :padding (list '(lh 0) (list 'ch etaf-media--gutter))
                 :column-gap '(ch 1))
     (list
      (etaf-node 'etaf-media--toggle-icon
                 (list :value playing :off 'play :on 'pause :set 'svg
                       :size 0.9 :min-width 4 :color ctrl :controls controls
                       :help-echo "播放/暂停 (Space)"
                       :on-press (plist-get act :toggle))
                 nil)
      (etaf-node 'etaf-media--control
                 (list :label "−10" :help "后退 10 秒 (j)" :palette palette
                       :on-press (lambda () (funcall seek-by -10)))
                 nil)
      (etaf-node 'etaf-media--control
                 (list :label "+10" :help "前进 10 秒 (l)" :palette palette
                       :on-press (lambda () (funcall seek-by 10)))
                 nil)
      (etaf-node 'box (list :width '(ch 17) :height '(lh 1) :text-align 'center
                            :flex-shrink 0 :color muted)
                 (list (etaf-view (text (expr (etaf-value clock))))))
      (etaf-node 'flex (list :flex-grow 1 :flex-basis '(ch 0)
                             :min-width '(ch 4) :height '(lh 1))
                 (list (etaf-node 'etaf-media--scrubber
                                  (list :min 0 :max 100 :bar-height 35
                                        :value progress :color accent
                                        :track-color track :label "定位"
                                        :controls controls
                                        :on-commit (plist-get act :seek-to))
                                  nil)))
      (etaf-node 'etaf-media--control
                 (list :label (format "%gx" (etaf-value speed)) :width 6
                       :help "倍速 (.)" :palette palette
                       :on-press (plist-get act :cycle-speed))
                 nil)
      (etaf-node 'etaf-media--toggle-icon
                 (list :value audio-ref :off 'volume-mute :on 'volume :set 'svg
                       :size 0.9 :min-width 4 :color ctrl :controls controls
                       :help-echo "静音 (m)，音量 ([ / ])"
                       :on-press (plist-get act :toggle-audio))
                 nil)))))

(defun etaf-media--viewer-anim-footer
    (footer tr caption palette accent act controls)
  "Build the 1-row animation frame-stepper footer bar."
  (let ((ctrl (plist-get palette :control))
        (muted (plist-get palette :muted))
        (track (plist-get palette :track))
        (playing (etaf-media-transport-playing-ref tr))
        (anim-counter (etaf-media-transport-anim-counter-ref tr))
        (anim-progress (etaf-media-transport-anim-progress-ref tr))
        (speed (etaf-media-transport-speed-ref tr))
        (step-anim (plist-get act :step-anim)))
    (etaf-node
     'flex (list :ref footer :width 'stretch :height '(lh 1) :align-items 'center
                 :padding (list '(lh 0) (list 'ch etaf-media--gutter))
                 :column-gap '(ch 1))
     (delq
      nil
      (list
       (etaf-node 'etaf-media--toggle-icon
                  (list :value playing :off 'play :on 'pause :set 'svg
                        :size 0.9 :min-width 4 :color ctrl :controls controls
                        :help-echo "播放/暂停 (Space)"
                        :on-press (plist-get act :toggle))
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
                                         :value anim-progress :color accent
                                         :track-color track :disabled t
                                         :controls controls :label "动图帧进度")
                                   nil)))
       (etaf-node 'etaf-media--control
                  (list :label (format "%gx" (etaf-value speed)) :width 6
                        :help "切换倍速 (s)" :palette palette
                        :on-press (plist-get act :cycle-speed))
                  nil)
       (when (and (stringp caption) (not (string-empty-p caption)))
         (etaf-node 'box (list :max-width '(ch 24) :height '(lh 1)
                               :overflow 'hidden :wrap-mode 'none :color muted)
                    (list (etaf-node 'text nil (list caption))))))))))

;;;; Lifecycle & Input Wiring

(defun etaf-media--viewer-sync-source
    (sess tr kind-input src-input start-pos-input autoplay-input ended-input
          zoom-ref initial-p)
  "Reconcile viewer media source changes on SESS and transport TR."
  (let* ((cur-kind (etaf-value kind-input))
         (cur-src (etaf-value src-input))
         (next-key (cons cur-kind cur-src))
         (prev-key (etaf-media--viewer-session-active-media-key sess)))
    (when (or initial-p (not (equal next-key prev-key)))
      (let* ((was-audio (eq (car-safe prev-key) 'audio))
             (was-playing (and (not initial-p) was-audio
                               (or (etaf-media-transport-audio-player tr)
                                   (etaf-value (etaf-media-transport-playing-ref tr)))))
             (start-at (float (or (etaf-value start-pos-input) 0.0)))
             (should-auto (etaf-value autoplay-input))
             (reuse-plr (and was-audio (eq cur-kind 'audio)
                             (etaf-media-transport-audio-player tr)
                             (or should-auto was-playing))))
        (setf (etaf-media--viewer-session-active-media-key sess) next-key
              (etaf-media-transport-ended-src tr) cur-src
              (etaf-media-transport-ended-seen tr) nil)
        (unless reuse-plr
          (etaf-media-transport--audio-stop tr t))
        (etaf-set-value (etaf-media-transport-position-ref tr) start-at)
        (etaf-set-value (etaf-media-transport-playing-ref tr) nil)
        (unless (eq cur-kind 'video)
          (etaf-set-value (etaf-media-transport-duration-ref tr) 0.0))
        (unless initial-p
          (etaf-set-value zoom-ref 'fit))
        (when (eq cur-kind 'video)
          (etaf-media-audio--stop-active))
        (when (and (eq cur-kind 'audio) (or should-auto was-playing))
          (etaf-media-transport--audio-start
           tr cur-src :at start-at :reuse-player reuse-plr
           :on-ended (lambda ()
                       (let ((cb (etaf-value ended-input)))
                         (when (functionp cb) (funcall cb))))))
        (when-let* ((pfn (etaf-media-transport-poll-fn tr)))
          (funcall pfn tr))
        (etaf-media-transport--sync-timer tr)))))

(defun etaf-media--viewer-mount (sess panel sync-fn)
  "Focus PANEL, hide buffer cursor, and run initial SYNC-FN on mount."
  (let ((buf (etaf-media--viewer-session-buffer sess)))
    (setf (etaf-media--viewer-session-mounted-p sess) t)
    (when-let* ((rt (or (etaf-current-runtime) (etaf-runtime-for-buffer buf)))
                ((etaf-runtime-mounted-p rt)))
      (condition-case nil (etaf-focus rt panel)
        ((etaf-event-error etaf-runtime-error) nil)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setf (etaf-media--viewer-session-cursor-restore sess)
              (list (local-variable-p 'cursor-type) cursor-type))
        (setq-local cursor-type nil)))
    (funcall sync-fn t)))

(defun etaf-media--viewer-unmount (sess tr)
  "Dispose TR and restore cursor, focus, and window scroll state for SESS."
  (let ((buf (etaf-media--viewer-session-buffer sess))
        (cur-rest (etaf-media--viewer-session-cursor-restore sess))
        (saved-win (etaf-media--viewer-session-saved-win sess))
        (saved-pt (etaf-media--viewer-session-saved-point sess))
        (saved-ws (etaf-media--viewer-session-saved-win-start sess)))
    (setf (etaf-media--viewer-session-mounted-p sess) nil
          (etaf-media--viewer-session-active-media-key sess) nil
          (etaf-media--viewer-session-cursor-restore sess) nil)
    (etaf-media-transport--dispose tr)
    (when (and cur-rest (buffer-live-p buf))
      (with-current-buffer buf
        (if (car cur-rest)
            (setq-local cursor-type (cadr cur-rest))
          (kill-local-variable 'cursor-type))))
    (when-let* ((rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
                ((etaf-runtime-mounted-p rt)))
      (dolist (target (etaf-media--viewer-session-return-focus sess))
        (when (etaf-host-ref-position rt target)
          (condition-case nil (etaf-focus rt target)
            ((etaf-event-error etaf-runtime-error) nil)))))
    (unless (etaf-media--viewer-session-in-portal sess)
      (etaf-media--restore-window-state buf saved-win saved-pt saved-ws)
      (etaf-next-tick
       (lambda ()
         (etaf-media--restore-window-state buf saved-win saved-pt saved-ws))))))

(defun etaf-media--viewer-build-keys (kind-input act)
  "Build `(KEYS . DIRECTION-FN)' from KIND-INPUT and actions plist ACT."
  (let ((playable-p (lambda () (memq (etaf-value kind-input) '(video audio))))
        (anim-p (lambda () (eq (etaf-value kind-input) 'animation)))
        (video-p (lambda () (eq (etaf-value kind-input) 'video)))
        (zoom-step (plist-get act :zoom-step))
        (seek-by (plist-get act :seek-by))
        (change-vol (plist-get act :change-volume))
        (navigate (plist-get act :navigate))
        (step-anim (plist-get act :step-anim))
        (cycle-spd (plist-get act :cycle-speed)))
    (cons
     (list (list "q" (plist-get act :close) "关闭")
           (list "t" (plist-get act :toggle-theme) "切换浅底 / 暗底")
           (list "SPC" (plist-get act :toggle) "播放/暂停")
           (list "+" (lambda () (funcall zoom-step 1)) "放大图片")
           (list "=" (lambda () (funcall zoom-step 1)) "放大图片")
           (list "-" (lambda () (funcall zoom-step -1)) "缩小图片")
           (list "0" (plist-get act :zoom-reset) "适配窗口")
           (list "1" (plist-get act :zoom-actual) "原始尺寸 100%")
           (list "j" (lambda () (when (funcall playable-p) (funcall seek-by -10)))
                 "后退 10 秒")
           (list "l" (lambda () (when (funcall playable-p) (funcall seek-by 10)))
                 "前进 10 秒")
           (list "[" (lambda () (when (funcall playable-p) (funcall change-vol -10)))
                 "降低音量")
           (list "]" (lambda () (when (funcall playable-p) (funcall change-vol 10)))
                 "提高音量")
           (list "p" (lambda () (funcall navigate 'previous)) "上一项")
           (list "n" (lambda () (funcall navigate 'next)) "下一项")
           (list "," (lambda () (funcall step-anim -1)) "上一帧")
           (list "m" (plist-get act :toggle-audio) "静音/声音")
           (list "s" (lambda () (when (funcall anim-p) (funcall cycle-spd)))
                 "切换倍速")
           (list "." (lambda ()
                       (if (funcall anim-p) (funcall step-anim 1) (funcall cycle-spd)))
                 "下一帧 / 倍速"))
     (lambda (dir)
       (pcase dir
         ('left (if (funcall video-p) (funcall seek-by -10)
                  (funcall navigate 'previous))
                'handled)
         ('right (if (funcall video-p) (funcall seek-by 10)
                   (funcall navigate 'next))
                 'handled)
         (_ 'release))))))

(defun etaf-media--viewer-transport-actions
    (handle tr kind-input src-input ended-input)
  "Build playback transport action callbacks for `etaf-media--viewer-open'."
  (let* ((poll-now (lambda ()
                     (funcall (etaf-media-transport-poll-fn tr) tr)
                     (etaf-media-transport--sync-timer tr)))
         (seek-sec
          (lambda (seconds)
            (if (eq (etaf-value kind-input) 'audio)
                (etaf-media-transport--audio-seek tr seconds)
              (let* ((tot (etaf-media-transport--effective-duration tr))
                     (target (max 0.0 (if (> tot 0.0) (min seconds tot) seconds))))
                (when (eq (etaf-value kind-input) 'video)
                  (etaf-media-transport--call handle #'etaf-video-seek target))
                (etaf-set-value (etaf-media-transport-position-ref tr) target))))))
    (list
     :toggle
     (lambda ()
       (pcase (etaf-value kind-input)
         ('audio
          (etaf-media-transport--audio-toggle
           tr (etaf-value src-input)
           :on-ended (lambda ()
                       (let ((cb (etaf-value ended-input)))
                         (when (functionp cb) (funcall cb))))))
         ('animation
          (etaf-media-transport--call handle #'etaf-animated-image-toggle)
          (funcall poll-now))
         ('video
          (etaf-media-transport--call handle #'etaf-video-toggle-playback)
          (funcall poll-now))))
     :step-anim
     (lambda (delta)
       (when (eq (etaf-value kind-input) 'animation)
         (etaf-media-transport--call handle
                                     (if (< delta 0)
                                         #'etaf-animated-image-step-back
                                       #'etaf-animated-image-step))
         (funcall poll-now)))
     :seek-by
     (lambda (delta)
       (funcall seek-sec
                (+ (etaf-value (etaf-media-transport-position-ref tr)) delta)))
     :seek-to
     (lambda (percent)
       (let ((tot (etaf-media-transport--effective-duration tr)))
         (when (> tot 0.0)
           (funcall seek-sec (* tot (/ percent 100.0))))))
     :cycle-speed
     (lambda ()
       (let* ((spd-ref (etaf-media-transport-speed-ref tr))
              (next (or (cadr (member (etaf-value spd-ref) etaf-media--speeds))
                        (car etaf-media--speeds))))
         (etaf-set-value spd-ref next)
         (when-let* (((eq (etaf-value kind-input) 'audio))
                     (plr (etaf-media-transport-audio-player tr)))
           (etaf-media-audio--set-speed plr next))))
     :toggle-audio
     (lambda ()
       (let* ((aud-ref (etaf-media-transport-audio-ref tr))
              (next (not (etaf-value aud-ref))))
         (etaf-set-value aud-ref next)
         (when-let* (((eq (etaf-value kind-input) 'audio))
                     (plr (etaf-media-transport-audio-player tr)))
           (etaf-media-audio--set-mute plr (not next)))))
     :change-volume
     (lambda (delta)
       (let* ((vol-ref (etaf-media-transport-volume-ref tr))
              (aud-ref (etaf-media-transport-audio-ref tr))
              (next (max 0 (min 100 (+ (etaf-value vol-ref) delta)))))
         (etaf-set-value vol-ref next)
         (when (and (> next 0) (not (etaf-value aud-ref)))
           (etaf-set-value aud-ref t))
         (when-let* (((eq (etaf-value kind-input) 'audio))
                     (plr (etaf-media-transport-audio-player tr)))
           (etaf-media-audio--set-volume plr next)
           (etaf-media-audio--set-mute plr (not (etaf-value aud-ref)))))))))

(defun etaf-media--viewer-chrome-actions
    (sess tr kind-input src-input host-theme-input injected-theme
          theme-override natural-ref zoom-ref
          close-input prev-input next-input player-input)
  "Build zoom, gallery navigation, theme, and close callbacks."
  (let ((buf (etaf-media--viewer-session-buffer sess))
        (in-portal (etaf-media--viewer-session-in-portal sess)))
    (list
     :zoom-step
     (lambda (delta)
       (when (eq (etaf-value kind-input) 'image)
         (let ((m (etaf-media--viewer-stage-metrics buf in-portal natural-ref)))
           (etaf-set-value zoom-ref
                           (etaf-media--step-zoom
                            (etaf-value zoom-ref) delta
                            (plist-get m :natural)
                            (plist-get m :stage-px)
                            (plist-get m :stage-rows))))))
     :zoom-reset
     (lambda ()
       (when (eq (etaf-value kind-input) 'image) (etaf-set-value zoom-ref 'fit)))
     :zoom-actual
     (lambda ()
       (when (eq (etaf-value kind-input) 'image) (etaf-set-value zoom-ref 1.0)))
     :navigate
     (lambda (dir)
       (etaf-set-value zoom-ref 'fit)
       (let ((cb (etaf-value (if (eq dir 'next) next-input prev-input))))
         (when (functionp cb) (funcall cb))))
     :open-full-player
     (lambda ()
       (when-let* ((cb (etaf-value player-input)) ((functionp cb)))
         (funcall cb (etaf-value src-input)
                  (etaf-value (etaf-media-transport-position-ref tr)))))
     :close
     (lambda ()
       (etaf-media-transport--audio-stop tr t)
       (let ((cb (etaf-value close-input)))
         (when (functionp cb) (funcall cb))))
     :toggle-theme
     (lambda ()
       (let* ((th (or (etaf-value host-theme-input)
                      (let ((raw (etaf-media--reactive-value injected-theme)))
                        (and (proper-list-p raw) (zerop (% (length raw) 2)) raw))))
              (base-app (plist-get (etaf-media--resolve-palette th nil) :appearance))
              (cur-app (or (etaf-value theme-override) base-app))
              (target (if (eq cur-app 'dark) 'light 'dark)))
         (etaf-set-value theme-override (unless (eq target base-app) target)))))))

(defun etaf-media--viewer-render-panel
    (refs sess tr act natural-ref zoom-ref audio-meta-ref theme-override
          kind src title subtitle caption autoplay loop start-position
          in-portal host-theme on-previous on-next on-open-player controls)
  "Render the open media viewer panel (and non-portal scrim when needed)."
  (let* ((buf (etaf-media--viewer-session-buffer sess))
         (handle (etaf-media--viewer-session-handle sess))
         (m (etaf-media--viewer-stage-metrics buf in-portal natural-ref))
         (lines (plist-get m :lines))
         (stage-rows (plist-get m :stage-rows))
         (stage-px (plist-get m :stage-px))
         (video (eq kind 'video))
         (anim (eq kind 'animation))
         (img-p (eq kind 'image))
         (playable (memq kind '(video audio)))
         (eff-loop (if (eq loop :default) anim (and loop t)))
         (cur-zoom (if img-p (etaf-value zoom-ref) 'fit))
         (zoomed-p (and img-p (numberp cur-zoom)))
         (zoom-label (if zoomed-p (format "%d%%" (round (* 100 cur-zoom))) "适配"))
         (grid (etaf-media--viewer-grid (plist-get m :natural) stage-px
                                        stage-rows playable
                                        (when zoomed-p cur-zoom)))
         (video-src (if video (etaf-media--with-start src start-position) src))
         (palette (etaf-media--resolve-palette host-theme (etaf-value theme-override)))
         (dark-mode-p (eq (plist-get palette :appearance) 'dark))
         (scrim-bg (plist-get palette :scrim))
         (muted (plist-get palette :muted))
         (accent (etaf-media--style-token :ui-accent))
         (air (etaf-node 'box (list :height '(lh 1)) nil))
         (toggle (plist-get act :toggle))
         (navigate (plist-get act :navigate))
         (panel-attrs
          (append
           (list :ref (nth 0 refs) :role 'dialog :aria-label (or title "媒体预览")
                 :tab-index -1 :on-dismiss (plist-get act :close)
                 :keys (plist-get act :keys) :on-direction (plist-get act :direction)
                 :width '(% 100) :height (list 'lh lines)
                 :background-color scrim-bg :color (plist-get palette :fg)
                 :pointer 'arrow
                 :on-press (lambda () (unless (etaf-event-pointer-p) (funcall toggle)))
                 :on-swipe (lambda (d)
                             (funcall navigate (if (eq d 'left) 'next 'previous))))
           (if in-portal
               (list :focus-scope 'local)
             (list :focus-scope 'modal :position 'absolute :layer 'root
                   :z-index 1002 :left '(px 0)
                   :top (list 'lh (plist-get m :visible-top))))))
         (footer-node
          (cond
           (playable
            (etaf-media--viewer-playable-footer
             (nth 3 refs) tr palette accent act controls))
           (anim
            (etaf-media--viewer-anim-footer
             (nth 3 refs) tr caption palette accent act controls))
           (t
            (etaf-node 'box (list :ref (nth 3 refs) :width 'stretch :height '(lh 1)
                                  :overflow 'hidden :wrap-mode 'none
                                  :text-align 'center :color muted)
                       (list (or caption ""))))))
         (viewer-panel
          (etaf-node
           'column panel-attrs
           (list air
                 (etaf-media--viewer-header-node
                  (nth 1 refs) title subtitle muted img-p zoom-label zoomed-p
                  dark-mode-p video on-open-player act palette controls)
                 air
                 (etaf-media--viewer-stage-node
                  (nth 2 refs) kind src video-src title caption grid zoomed-p
                  stage-px stage-rows (plist-get m :cw) (plist-get m :lh)
                  handle autoplay eff-loop tr (etaf-value audio-meta-ref)
                  palette accent scrim-bg on-previous on-next toggle controls)
                 air footer-node air))))
    (if in-portal
        viewer-panel
      (etaf-node
       'fragment nil
       (list (etaf-node 'box
                        (list :position 'absolute :layer 'root :z-index 1001
                              :left '(px 0) :top '(lh 0)
                              :width '(% 100) :height '(% 100)
                              :background-color scrim-bg
                              :role 'presentation :tab-index -1 :pointer 'arrow)
                        nil)
             viewer-panel)))))

;;;; Open Viewer Component

(defun etaf-media--viewer-make-transport
    (sess buffer handle start-position audio volume kind-input src-input
          duration-input ended-input)
  "Create headless `etaf-media-transport' controller for viewer session SESS."
  (etaf-media-transport--create
   :buffer buffer :position (float (or start-position 0))
   :audio (if (eq audio :default) (and etaf-video-audio t) (and audio t))
   :volume (or volume etaf-video-audio-volume)
   :duration-fn
   (lambda ()
     (when (eq (etaf-value kind-input) 'audio)
       (let ((d (etaf-value duration-input))) (and (numberp d) (> d 0) d))))
   :need-poll-fn
   (lambda (t0)
     (and (etaf-media--viewer-session-mounted-p sess)
          (pcase (etaf-value kind-input)
            ('video t)
            ((or 'audio 'animation)
             (and (etaf-value (etaf-media-transport-playing-ref t0)) t))
            (_ nil))))
   :poll-fn
   (lambda (t0)
     (let ((eof (lambda ()
                  (let ((cb (etaf-value ended-input)))
                    (when (functionp cb) (funcall cb))))))
       (pcase (etaf-value kind-input)
         ('audio (etaf-media-transport--poll-audio t0))
         ('animation (etaf-media-transport--poll-animation
                      t0 handle (etaf-value src-input) eof))
         ('video (etaf-media-transport--poll-video
                  t0 handle (etaf-value src-input) eof)))))))

(etaf-define-component etaf-media--viewer-open
    (&key kind src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player autoplay (loop :default)
          audio volume start-position in-portal host-theme controls)
  "Render the open media viewer and own its keys, zoom and playback transport."
  :bindings
  ((refs (list (etaf-local-ref 'panel) (etaf-local-ref 'header)
               (etaf-local-ref 'stage) (etaf-local-ref 'footer)))
   (buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt) (current-buffer)))
   (handle (make-symbol "etaf-media-viewer"))
   (kind-input (etaf-prop 'kind)) (src-input (etaf-prop 'src))
   (source-size-input (etaf-prop 'source-size))
   (duration-input (etaf-prop 'duration))
   (autoplay-input (etaf-prop 'autoplay))
   (start-position-input (etaf-prop 'start-position))
   (host-theme-input (etaf-prop 'host-theme))
   (ended-input (etaf-prop 'on-ended))
   (theme-override (etaf-ref nil :name "media-theme-override"))
   (natural-ref (etaf-ref '(16 . 9) :name "media-natural-size"))
   (audio-meta-ref (etaf-ref nil :name "media-audio-meta"))
   (zoom-ref (etaf-ref 'fit :name "media-zoom"))
   (natural-cache (make-hash-table :test #'equal))
   (saved-win (unless in-portal
                (and (buffer-live-p buffer)
                     (or (and (eq (window-buffer (selected-window)) buffer)
                              (selected-window))
                         (get-buffer-window buffer t)))))
   (sess (etaf-media--viewer-session--make
          :buffer buffer :handle handle :in-portal in-portal
          :return-focus (when-let* ((rt (etaf-runtime-for-buffer buffer)))
                          (delq nil (list (etaf-focused-host-ref rt))))
          :saved-win saved-win
          :saved-point (and (not in-portal) (buffer-live-p buffer)
                            (with-current-buffer buffer (point)))
          :saved-win-start (and (window-live-p saved-win)
                                (window-start saved-win))))
   (tr (etaf-media--viewer-make-transport
        sess buffer handle start-position audio volume
        kind-input src-input duration-input ended-input))
   (sync-now (lambda (init-p)
               (etaf-media--viewer-sync-source
                sess tr kind-input src-input start-position-input
                autoplay-input ended-input zoom-ref init-p)))
   (act (let* ((base (append
                      (etaf-media--viewer-transport-actions
                       handle tr kind-input src-input ended-input)
                      (etaf-media--viewer-chrome-actions
                       sess tr kind-input src-input host-theme-input
                       (etaf-inject 'theme) theme-override natural-ref zoom-ref
                       (etaf-prop 'on-close) (etaf-prop 'on-previous)
                       (etaf-prop 'on-next) (etaf-prop 'on-open-player))))
               (km (etaf-media--viewer-build-keys kind-input base)))
          (append base (list :keys (car km) :direction (cdr km))))))
  :setup
  (progn
    (etaf-watch
     (lambda () (list (etaf-value kind-input) (etaf-value src-input)
                      (etaf-value source-size-input)))
     (lambda (cur _old)
       (etaf-media--viewer-sync-meta
        (nth 0 cur) (nth 1 cur) (nth 2 cur)
        natural-cache natural-ref audio-meta-ref sess kind-input src-input))
     :immediate t :flush 'pre :test #'equal)
    (etaf-on-mounted (lambda () (etaf-media--viewer-mount sess (car refs) sync-now)))
    (etaf-on-updated (lambda ()
                       (when (etaf-media--viewer-session-mounted-p sess)
                         (funcall sync-now nil))))
    (etaf-on-unmounted (lambda () (etaf-media--viewer-unmount sess tr))))
  :render
  (etaf-media--viewer-render-panel
   refs sess tr act natural-ref zoom-ref audio-meta-ref theme-override
   kind src title subtitle caption autoplay loop start-position
   in-portal host-theme on-previous on-next on-open-player controls))

(provide 'etaf-media-viewer)
;;; etaf-media-viewer.el ends here
