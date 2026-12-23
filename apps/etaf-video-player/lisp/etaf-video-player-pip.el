;;; etaf-video-player-pip.el --- Subtitles, screenshot & floating PiP -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; External subtitle commands, PNG screenshot export, grid presets, and
;; floating adaptive Picture-in-Picture (`etaf-video-player-toggle-pip') built
;; on `etaf-media-watch-*'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-media)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-subtitle)
(require 'etaf-video-player-views)
(require 'etaf-video-player-model)
(require 'etaf-video-player-layout)
(require 'etaf-video-player-controls)
(require 'etaf-video-player-commands)

;;;###autoload
(defun etaf-video-player-subtitle-load (file)
  "Load external subtitle FILE (.srt, .vtt, .ass, .ssa) into the player."
  (interactive
   (list (read-file-name
          "字幕文件: "
          (let* ((player (etaf-video-player--buffer-player))
                 (spec (and player (not (etaf-video-player--player-welcome player))
                            (etaf-video-player--spec player))))
            (if (plist-get spec :file)
                (file-name-directory (plist-get spec :file))
              default-directory)))))
  (let* ((player (etaf-video-player--current))
         (expanded (expand-file-name file)))
    (if (etaf-video-player--mpv-p player)
        (progn
          (unless (file-readable-p expanded)
            (signal 'etaf-video-player-subtitle-error
                    (list (format "Subtitle file is not readable: %s" expanded))))
          (let ((h (etaf-video-player--active-handle player)))
            (etaf-video-command h "sub-add" expanded "select")
            (etaf-video-set-property h "sub-visibility" t))
          (etaf-batch
            (etaf-set-value (etaf-video-player--player-subtitle-file-ref player) expanded)
            (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) t))
          (setf (etaf-video-player--player-mpv-meta-at player) nil)
          (etaf-video-player--player-render player)
          (etaf-video-player--flash player "字幕已加载：%s" (file-name-nondirectory expanded))
          (message "字幕已加载：%s" (file-name-nondirectory expanded))
          (condition-case _err
              (etaf-video-player-subtitle-parse expanded)
            (etaf-video-player-subtitle-error nil)))
      (let ((cues (etaf-video-player-subtitle-parse expanded)))
        (etaf-video-player--player-set-subtitle player cues expanded)
        (unless (etaf-video-player--player-explicit-grid player)
          (etaf-video-player--sync-layout player))
        (etaf-video-player--flash player "字幕已加载：%s（%d 条）"
                                  (file-name-nondirectory expanded) (length cues))
        (message "字幕已加载：%s（%d 条）" (file-name-nondirectory expanded) (length cues))
        cues))))

(defun etaf-video-player--subtitle-shift (delta)
  "Shift subtitle timing by DELTA seconds for the current player."
  (let* ((player (etaf-video-player--current))
         (next (+ (etaf-video-player--subtitle-offset player) delta)))
    (if (etaf-video-player--mpv-p player)
        (progn
          (etaf-set-value (etaf-video-player--player-subtitle-offset-ref player) next)
          (etaf-video-set-property (etaf-video-player--active-handle player)
                                   "sub-delay" (float (- next)))
          (etaf-video-player--flash player "字幕偏移：%+.1f 秒" next)
          (message "字幕偏移：%+.1f 秒" next))
      (unless (etaf-video-player--player-subtitle-vec player)
        (user-error "No subtitle track is loaded"))
      (etaf-set-value (etaf-video-player--player-subtitle-offset-ref player) next)
      (etaf-video-player--flash player "字幕偏移：%+.1f 秒" next)
      (message "字幕偏移：%+.1f 秒" next))))

(defun etaf-video-player--subtitle-earlier-command ()
  "Advance subtitles by 0.5 seconds."
  (etaf-video-player--subtitle-shift etaf-video-player--subtitle-offset-step))

(defun etaf-video-player--subtitle-later-command ()
  "Delay subtitles by 0.5 seconds."
  (etaf-video-player--subtitle-shift (- etaf-video-player--subtitle-offset-step)))

(defun etaf-video-player--subtitle-toggle-command ()
  "Toggle subtitles for the current player."
  (let ((player (etaf-video-player--current)))
    (if (etaf-video-player--mpv-p player)
        (let ((stracks (cl-remove-if-not (lambda (x) (eq (plist-get x :type) 'sub))
                                         (etaf-value (etaf-video-player--player-tracks-ref player))))
              (h (etaf-video-player--active-handle player)))
          (if stracks
              (let ((next (not (etaf-video-player--subtitle-on player))))
                (etaf-video-set-property h "sub-visibility" next)
                (when (and next (not (cl-some (lambda (x) (plist-get x :selected)) stracks)))
                  (etaf-video-set-property h "sid" (plist-get (car stracks) :id)))
                (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) next)
                (etaf-video-player--flash player (if next "字幕已开启" "字幕已关闭"))
                (message (if next "字幕已开启" "字幕已关闭")))
            (call-interactively #'etaf-video-player-subtitle-load)))
      (let ((vec (etaf-video-player--player-subtitle-vec player))
            (file (etaf-video-player--subtitle-file player)))
        (if (and vec file)
            (let ((next (not (etaf-video-player--subtitle-on player))))
              (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) next)
              (setf (etaf-video-player--player-subtitle-text player) nil)
              (unless (etaf-video-player--player-explicit-grid player)
                (etaf-video-player--sync-layout player))
              (if next
                  (progn
                    (etaf-video-player--flash player "字幕已开启：%s" (file-name-nondirectory file))
                    (message "字幕已开启：%s" (file-name-nondirectory file)))
                (etaf-video-player--flash player "字幕已关闭")
                (message "字幕已关闭")))
          (let* ((spec (etaf-video-player--spec player))
                 (beside (and (eq (plist-get spec :kind) 'file)
                              (etaf-video-player-subtitle-beside (plist-get spec :file)))))
            (if beside
                (etaf-video-player-subtitle-load beside)
              (call-interactively #'etaf-video-player-subtitle-load))))))))

(defun etaf-video-player-cycle-subtitle-track ()
  "Cycle through embedded and external subtitle tracks."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (if (etaf-video-player--mpv-p player)
        (let ((stracks (cl-remove-if-not (lambda (x) (eq (plist-get x :type) 'sub))
                                         (etaf-value (etaf-video-player--player-tracks-ref player)))))
          (if (null stracks)
              (call-interactively #'etaf-video-player-subtitle-load)
            (let* ((cur-idx (or (cl-position-if (lambda (x) (plist-get x :selected)) stracks) -1))
                   (next (nth (mod (1+ cur-idx) (length stracks)) stracks)))
              (etaf-video-player-set-subtitle-track (plist-get next :id)))))
      (let* ((tracks (etaf-value (etaf-video-player--player-subtitle-tracks-ref player)))
             (cur (etaf-video-player--subtitle-file player)))
        (if (null tracks)
            (call-interactively #'etaf-video-player-subtitle-load)
          (let* ((pos (cl-position cur tracks :test #'equal))
                 (next (nth (if pos (mod (1+ pos) (length tracks)) 0) tracks)))
            (etaf-video-player-subtitle-load next)))))))

;;;###autoload
(defun etaf-video-player-save-screenshot (&optional file)
  "Save the current video frame as a PNG image."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (state (etaf-video-player--state player))
         (spec (etaf-video-player--spec player))
         (position (or (plist-get state :position) 0))
         (source (etaf-video-player--spec-target spec))
         (output (if file (expand-file-name file)
                   (etaf-video-player--screenshot-output spec))))
    (unless source
      (user-error "The built-in demo has no frame to capture"))
    (if (and (etaf-video-player--mpv-p player)
             (let ((h (etaf-video-player--active-handle player)))
               (or (and (eql 0 (etaf-video-command h "screenshot-to-file" output "subtitles"))
                        (file-readable-p output))
                   (and (eql 0 (etaf-video-command h "screenshot-to-file" output "video"))
                        (file-readable-p output)))))
        (progn
          (etaf-video-player--flash player "截图已保存：%s" (file-name-nondirectory output))
          (message "截图已保存：%s" output))
      (etaf-process-run
       (append (list etaf-video-ffmpeg-program "-hide_banner" "-loglevel" "error")
               (etaf-video-player--screenshot-http-args spec)
               (list "-ss" (format "%.3f" position) "-i" source
                     "-frames:v" "1" "-y" output))
       :name "etaf-video-player-screenshot"
       :callback (lambda (result)
                   (if (and (eq (plist-get result :status) 'exit)
                            (eql (plist-get result :exit) 0)
                            (file-readable-p output))
                       (progn
                         (when (buffer-live-p (etaf-video-player--player-buffer player))
                           (etaf-video-player--flash player "截图已保存：%s"
                                                     (file-name-nondirectory output)))
                         (message "截图已保存：%s" output))
                     (let ((detail (string-trim
                                    (or (plist-get result :message)
                                        (plist-get result :stderr) ""))))
                       (message "截图失败：%s"
                                (if (string-empty-p detail)
                                    (format "ffmpeg %s %s" (plist-get result :status)
                                            (plist-get result :exit))
                                  detail)))))))
    output))

(defun etaf-video-player--preset-command ()
  "Apply the grid preset named by the key that invoked this command."
  (let* ((player (etaf-video-player--current))
         (key (or (event-basic-type last-command-event) last-command-event))
         (columns (cdr (assq key etaf-video-player-grid-presets)))
         (runtime (etaf-runtime-for-buffer (etaf-video-player--player-buffer player))))
    (unless columns
      (user-error "No video player grid preset for %S" key))
    (etaf-video-player-set-grid
     columns
     (etaf-video-player--rows-for-columns
      (etaf-video-player--aspect (etaf-video-player--spec player)
                                 (etaf-value (etaf-video-player--player-aspect-ref player)))
      columns runtime))))

(defun etaf-video-player--pip-keys (player)
  "Build PiP `:keys' via `etaf-media-watch-keys' with player-specific overrides."
  (let ((on-toggle (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-toggle-playback)))
        (on-prev (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-previous)))
        (on-next (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-next))))
    (etaf-media-watch-keys
     (etaf-video-player--player-watch player)
     :on-prev on-prev :on-next on-next
     :on-cc (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--subtitle-toggle-command))
     :on-close (lambda () (etaf-video-player--pip-close player t))
     :extra
     (list (list "SPC" on-toggle "播停")
           (list "j" (lambda () (etaf-video-player--player-seek-relative player -10)) "快退 10 秒")
           (list "l" (lambda () (etaf-video-player--player-seek-relative player 10)) "快进 10 秒")
           (list "b" (lambda () (etaf-video-player--player-seek-relative player -5)) "快退 5 秒")
           (list "f" (lambda () (etaf-video-player--player-seek-relative player 5)) "快进 5 秒")
           (list "[" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--volume-down-command)) "降低音量")
           (list "]" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--volume-up-command)) "提高音量")
           (list "m" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--toggle-audio-command)) "静音")
           (list "a" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--toggle-audio-command)) "静音")
           (list "+" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--speed-up-command)) "加速")
           (list "=" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--speed-up-command)) "加速")
           (list "-" (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--speed-down-command)) "减速")
           (list "." (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-cycle-speed)) "切换倍速")
           (list "s" (lambda () (etaf-pip-cycle-size etaf-video-player--pip-id)) "切换窗口大小")
           (list "p" (lambda () (etaf-pip-cycle-corner etaf-video-player--pip-id)) "换角停靠")
           (list "r" (lambda () (etaf-video-player--pip-return player)) "回到主窗口")
           (list "P" (lambda () (etaf-video-player--pip-return player)) "回到主窗口")))))

(etaf-define-component etaf-video-player--pip-view (&key player)
  "Adaptive floating Picture-in-Picture player for `etaf-video-player'."
  :bindings ((theme (etaf-video-player--player-theme-ref player)))
  :setup (etaf-theme-provide theme)
  :render
  (let* ((_palette (etaf-value theme))
         (bounds (or (etaf-pip-bounds etaf-video-player--pip-id)
                     '(:width-px 464 :height-px 288 :cols 58 :rows 18 :cell-w 8 :cell-h 16)))
         (px-w (plist-get bounds :width-px))
         (cols (plist-get bounds :cols))
         (rows (plist-get bounds :rows))
         (cw (plist-get bounds :cell-w))
         (lh (plist-get bounds :cell-h))
         (hpad-cols (if (< cols 52) 1 2))
         (spec (etaf-value (etaf-video-player--player-spec-ref player)))
         (mode (etaf-value (etaf-video-player--player-mode-ref player)))
         (aspect-ov (etaf-value (etaf-video-player--player-aspect-ref player)))
         (sub-on (and (etaf-value (etaf-video-player--player-subtitle-on-ref player)) t))
         (caption-row (and sub-on (not (etaf-video-player--mpv-p player)) (>= rows 9)))
         (trans-rows (if (>= rows 8) 3 2))
         (vrows (max 2 (- rows (if caption-row 1 0) trans-rows)))
         (canvas (etaf-media-watch-fit-canvas
                  (etaf-video-player--aspect spec aspect-ov) cols vrows cw lh))
         (vpad-top (max 0 (/ (- vrows (cdr canvas)) 2)))
         (vpad-bot (max 0 (- vrows (cdr canvas) vpad-top)))
         (clk (or (etaf-video-player--player-clock-text player) "00:00"))
         (dur-str (or (etaf-video-player--player-duration-text player) "00:00"))
         (time-txt (cond ((>= cols 52) (format "%s / %s" clk dur-str))
                         ((>= cols 30) clk)
                         (t "")))
         (sub-txt (or (etaf-video-player--player-pip-subtitle-text player) ""))
         (on-toggle (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-toggle-playback)))
         (on-prev (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-previous)))
         (on-next (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-next))))
    (etaf-view
     (column :width (list 'px px-w) :height (list 'lh rows)
             :item-gap '(lh 0) :overflow 'hidden
             :background-color (etaf-video-player-color :stage)
             :color (etaf-video-player-color :ink)
             :keys (etaf-video-player--pip-keys player)
             :on-dismiss (lambda () (etaf-video-player--pip-close player t))
       (column :width 'stretch :height (list 'lh vrows) :item-gap '(lh 0)
               :tab-index -1 :background-color (etaf-video-player-color :stage)
               :overflow 'hidden
               :border-top (etaf-video-player--border (etaf-video-player-color :line))
               :on-press on-toggle
         (box :if (> vpad-top 0) :width 'stretch :height (list 'lh vpad-top)
              :background-color (etaf-video-player-color :stage))
         (flex :width 'stretch :height (list 'lh (cdr canvas))
               :align-items 'center :justify-content 'center
               :background-color (etaf-video-player-color :stage) :overflow 'hidden
           (etaf-video :src spec :mode mode
                       :columns (car canvas) :rows (cdr canvas)
                       :speed (etaf-video-player--player-speed-ref player)
                       :audio (etaf-video-player--player-audio-ref player)
                       :volume (etaf-video-player--player-volume-ref player)
                       :device-pixel-ratio etaf-video-player-device-pixel-ratio
                       :display-fps etaf-video-player-display-fps
                       :autoplay t
                       :handle (etaf-video-player--player-pip-handle player)))
         (box :if (> vpad-bot 0) :width 'stretch :height (list 'lh vpad-bot)
              :background-color (etaf-video-player-color :stage)))
       (box :if caption-row :width 'stretch :height '(lh 1)
            :padding (list '(lh 0) (list 'ch hpad-cols)) :text-align 'center
            :overflow 'hidden :wrap-mode 'none
            :background-color "#080A0F" :color "#F4F6FA"
         (text :ref etaf-video-player--pip-subtitle-ref
               :id (symbol-name etaf-video-player--pip-subtitle-ref)
           (expr sub-txt)))
       (etaf-video-player--view-cinema-deck
        :px-w px-w :cols cols :rows rows :cw cw
        :playing-ref (etaf-video-player--player-playing-ref player)
        :audio-ref (etaf-video-player--player-audio-ref player)
        :volume-ref (etaf-video-player--player-volume-ref player)
        :speed-ref (etaf-video-player--player-speed-ref player)
        :subtitle-on-ref (etaf-video-player--player-subtitle-on-ref player)
        :progress-ref (etaf-video-player--player-progress-ref player)
        :progress-fill-ref etaf-video-player--pip-progress-fill-ref
        :progress-id 'video-pip-progress
        :time-ref etaf-video-player--pip-time-ref :time-text time-txt
        :on-seek (lambda (pct) (etaf-video-player--player-seek-percent player pct))
        :on-toggle on-toggle :on-prev on-prev :on-next on-next
        :on-toggle-audio (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--toggle-audio-command))
        :on-cycle-speed (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-cycle-speed))
        :on-toggle-sub (lambda () (etaf-video-player--in-buffer player #'etaf-video-player--subtitle-toggle-command)))))))

(defun etaf-video-player-toggle-pip ()
  "Toggle a floating adaptive Picture-in-Picture window for the active video."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (if (etaf-pip-active-p etaf-video-player--pip-id)
        (progn
          (etaf-video-player--pip-return player)
          (etaf-video-player--flash player "已回到主窗口继续播放")
          nil)
      (if (not (plist-get (etaf-display-capabilities) :child-frame))
          (progn
            (etaf-video-player--flash player "终端模式不支持悬浮画中画")
            nil)
        (let* ((st (etaf-video-player--state player))
               (pos (and st (plist-get st :position)))
               (spec (etaf-video-player--spec player))
               (buf (etaf-video-player--player-buffer player)))
          (etaf-video-player--exit-fullscreen player)
          (when (and spec (numberp pos) (> pos 0.0))
            (etaf-set-value (etaf-video-player--player-spec-ref player)
                            (plist-put (copy-sequence spec) :start (float pos))))
          (etaf-set-value (etaf-video-player--player-pip-active-ref player) t)
          (when-let* ((rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
                      ((etaf-runtime-mounted-p rt)))
            (etaf-runtime-flush rt))
          (etaf-pip-open
           etaf-video-player--pip-id
           (etaf-view (etaf-video-player--pip-view :player player))
           :title (lambda () (etaf-video-player--title (etaf-video-player--spec player)))
           :size (or (etaf-video-player--player-pip-size player) 'medium)
           :corner (or (etaf-video-player--player-pip-corner player) 'bottom-right)
           :theme #'etaf-video-player--pip-theme-colors
           :on-return (lambda () (etaf-video-player--pip-return player))
           :on-close (lambda () (etaf-video-player--pip-on-close player))
           :on-size-change (lambda (sz) (setf (etaf-video-player--player-pip-size player) sz))
           :on-corner-change (lambda (cr) (setf (etaf-video-player--player-pip-corner player) cr)))
          (etaf-video-player--flash player "画中画已开启（拖标题栏移动 · 拖边框自由缩放）")
          t)))))

(provide 'etaf-video-player-pip)
;;; etaf-video-player-pip.el ends here
