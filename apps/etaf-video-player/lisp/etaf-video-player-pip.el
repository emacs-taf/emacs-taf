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
  "Load external subtitle or lyric FILE (.srt, .vtt, .lrc, .ass, .ssa)."
  (interactive
   (list (read-file-name
          "字幕或歌词文件: "
          (let* ((player (etaf-video-player--buffer-player))
                 (spec (and player (not (etaf-video-player--player-welcome player))
                            (etaf-video-player--spec player))))
            (if (plist-get spec :file)
                (file-name-directory (plist-get spec :file))
              default-directory)))))
  (let* ((player (etaf-video-player--current))
         (expanded (expand-file-name file))
         (audio-p (etaf-video-player--spec-audio-p
                   (etaf-video-player--spec player)
                   (etaf-value (etaf-video-player--player-media-ref player)))))
    (if (and (etaf-video-player--mpv-p player) (not audio-p))
        (let ((parsed (condition-case _err
                          (etaf-video-player-subtitle-parse expanded)
                        (etaf-video-player-subtitle-error nil))))
          (unless (file-readable-p expanded)
            (signal 'etaf-video-player-subtitle-error
                    (list (format "Subtitle file is not readable: %s" expanded))))
          (let ((h (etaf-video-player--active-handle player)))
            (etaf-video-command h "sub-add" expanded "select")
            (etaf-video-set-property h "sub-visibility" t))
          (setf (etaf-video-player--player-subtitle-vec player)
                (and parsed (> (length parsed) 0) (vconcat parsed)))
          (etaf-batch
            (etaf-set-value (etaf-video-player--player-subtitle-file-ref player) expanded)
            (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) t))
          (setf (etaf-video-player--player-mpv-meta-at player) nil)
          (etaf-video-player--player-render player)
          (etaf-video-player--flash player "字幕已加载：%s" (file-name-nondirectory expanded))
          (message "字幕已加载：%s" (file-name-nondirectory expanded))
          parsed)
      (let ((cues (etaf-video-player-subtitle-parse expanded)))
        (etaf-video-player--player-set-subtitle player cues expanded)
        (unless (etaf-video-player--player-explicit-grid player)
          (etaf-video-player--sync-layout player))
        (etaf-video-player--player-render player)
        (etaf-video-player--flash player "字幕已加载：%s（%d 条）"
                                  (file-name-nondirectory expanded) (length cues))
        (message "字幕已加载：%s（%d 条）" (file-name-nondirectory expanded) (length cues))
        cues))))

(defun etaf-video-player--subtitle-shift (delta)
  "Shift subtitle timing by DELTA seconds for the current player."
  (let* ((player (etaf-video-player--current))
         (audio-p (etaf-video-player--spec-audio-p
                   (etaf-video-player--spec player)
                   (etaf-value (etaf-video-player--player-media-ref player))))
         (next (+ (etaf-video-player--subtitle-offset player) delta)))
    (if (and (etaf-video-player--mpv-p player) (not audio-p))
        (progn
          (etaf-set-value (etaf-video-player--player-subtitle-offset-ref player) next)
          (etaf-video-set-property (etaf-video-player--active-handle player)
                                   "sub-delay" (float (- next)))
          (etaf-video-player--flash player "字幕偏移：%+.1f 秒" next)
          (message "字幕偏移：%+.1f 秒" next))
      (unless (etaf-video-player--player-subtitle-vec player)
        (user-error "No subtitle track is loaded"))
      (etaf-set-value (etaf-video-player--player-subtitle-offset-ref player) next)
      (etaf-video-player--player-render player)
      (etaf-video-player--flash player "字幕偏移：%+.1f 秒" next)
      (message "字幕偏移：%+.1f 秒" next))))

(defun etaf-video-player-subtitle-earlier ()
  "Advance subtitles or lyrics by 0.5 seconds."
  (interactive)
  (etaf-video-player--subtitle-shift etaf-video-player--subtitle-offset-step))

(defun etaf-video-player-subtitle-later ()
  "Delay subtitles or lyrics by 0.5 seconds."
  (interactive)
  (etaf-video-player--subtitle-shift (- etaf-video-player--subtitle-offset-step)))

(defun etaf-video-player-toggle-subtitle ()
  "Toggle subtitles or lyrics on the current player, or load a file."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (audio-p (etaf-video-player--spec-audio-p
                   (etaf-video-player--spec player)
                   (etaf-value (etaf-video-player--player-media-ref player)))))
    (if (and (etaf-video-player--mpv-p player) (not audio-p))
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
              (etaf-video-player--player-render player)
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

(defun etaf-video-player--pip-default-bounds ()
  "Return default PiP inner bounds plist derived from `etaf-media-pip-dimensions'."
  (let* ((dims (etaf-media-pip-dimensions 'default))
         (cols (car dims))
         (rows (cdr dims)))
    (list :width-px (* cols 8) :height-px (* rows 16)
          :cols cols :rows rows :cell-w 8 :cell-h 16)))

(defun etaf-video-player--pip-keys (player)
  "Build PiP `:keys' via `etaf-media-pip-standard-keys' & watch keys."
  (let ((watch (etaf-video-player--player-watch player))
        (on-toggle (lambda () (etaf-video-player--toggle-playback-for player)))
        (on-close (lambda () (etaf-video-player--pip-close player t)))
        (on-restore (lambda () (etaf-video-player--pip-return player)))
        (on-mute (lambda () (etaf-media-watch-toggle-mute (etaf-video-player--player-watch player))))
        (on-prev (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-previous)))
        (on-next (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-next))))
    (etaf-media-watch-keys
     watch
     :on-prev on-prev :on-next on-next
     :on-cc (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-toggle-subtitle))
     :on-close on-close
     :extra
     (append
      (etaf-media-pip-standard-keys
       :on-toggle on-toggle :on-close on-close
       :on-restore on-restore :on-mute on-mute)
      (list (list "b" (lambda ()
                        (etaf-video-player--player-seek-relative
                         player (- etaf-video-player-seek-step)))
                  (format "快退 %g 秒" etaf-video-player-seek-step))
            (list "f" (lambda ()
                        (etaf-video-player--player-seek-relative
                         player etaf-video-player-seek-step))
                  (format "快进 %g 秒" etaf-video-player-seek-step))
            (list "a" on-mute "静音")
            (list "s" (lambda () (etaf-pip-cycle-size etaf-video-player--pip-id)) "切换窗口大小")
            (list "p" (lambda () (etaf-pip-cycle-corner etaf-video-player--pip-id)) "换角停靠")
            (list "r" on-restore "回到主窗口")
            (list "P" on-restore "回到主窗口"))))))

(etaf-define-component etaf-video-player--pip-view (&key player)
  "Adaptive floating Picture-in-Picture player backed by `etaf-media-watch-*'."
  :bindings ((theme (etaf-video-player--player-theme-ref player)))
  :setup (etaf-theme-provide theme)
  :render
  (let* ((_palette (etaf-value theme))
         (watch (etaf-video-player--player-watch player))
         (bounds (or (etaf-pip-bounds etaf-video-player--pip-id)
                     (etaf-video-player--pip-default-bounds)))
         (px-w (plist-get bounds :width-px)) (cols (plist-get bounds :cols))
         (rows (plist-get bounds :rows)) (cw (plist-get bounds :cell-w))
         (spec (etaf-value (etaf-video-player--player-spec-ref player)))
         (sub-on (and (etaf-value (etaf-video-player--player-subtitle-on-ref player)) t))
         (audio-p (etaf-video-player--spec-audio-p
                   spec (etaf-value (etaf-video-player--player-media-ref player))))
         (pip-src (if audio-p (plist-put (copy-sequence spec) :audio-only t) spec))
         (caption-row (and sub-on (or audio-p (not (etaf-video-player--mpv-p player))) (>= rows 9)))
         (vrows (max 2 (- rows (if caption-row 1 0) (if (>= rows 8) 3 2))))
         (clk (or (etaf-video-player--player-clock-text player) "00:00"))
         (dur-str (or (etaf-video-player--player-duration-text player) "00:00"))
         (time-txt (cond ((>= cols 52) (format "%s / %s" clk dur-str))
                         ((>= cols 30) clk) (t "")))
         (sub-line (or (etaf-video-player--player-subtitle-text player) ""))
         (stage-node
          (etaf-node
           'etaf-media-watch-stage
           (list :watch watch :src pip-src
                 :mode (etaf-value (etaf-video-player--player-mode-ref player))
                 :handle (etaf-video-player--player-pip-handle player)
                 :aspect (etaf-video-player--aspect
                          spec (etaf-value (etaf-video-player--player-aspect-ref player)))
                 :stage-cols cols :stage-rows vrows :cw cw :lh (plist-get bounds :cell-h)
                 :scrim-bg (etaf-video-player-color :stage)
                 :device-pixel-ratio etaf-video-player-device-pixel-ratio
                 :display-fps etaf-video-player-display-fps :autoplay t
                 :show-subtitle caption-row :subtitle-ref etaf-video-player--pip-subtitle-ref
                 :subtitle-text (if (string-empty-p sub-line) "" (concat "CC  " sub-line)))
           nil)))
    (if (< rows 8)
        (etaf-node
         'etaf-media-pip-shell
         (list :title (etaf-video-player--title spec)
               :playing (etaf-value (etaf-video-player--player-playing-ref player))
               :duration (plist-get spec :duration) :video-view stage-node
               :on-toggle (lambda () (etaf-video-player--toggle-playback-for player))
               :on-close (lambda () (etaf-video-player--pip-close player t))
               :on-restore (lambda () (etaf-video-player--pip-return player))
               :palette (etaf-video-player--pip-theme-colors) :compact t)
         nil)
      (etaf-view
       (column :width (list 'px px-w) :height (list 'lh rows)
               :item-gap '(lh 0) :overflow 'hidden
               :background-color (etaf-video-player-color :stage)
               :color (etaf-video-player-color :ink)
               :keys (etaf-video-player--pip-keys player)
               :on-dismiss (lambda () (etaf-video-player--pip-close player t))
         (expr stage-node)
         (etaf-video-player--view-cinema-deck
          :watch watch :px-w px-w :cols cols :rows rows :cw cw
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
          :on-prev (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-previous))
          :on-next (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-next))
          :on-toggle-sub (lambda () (etaf-video-player--in-buffer player #'etaf-video-player-toggle-subtitle))))))))

(defun etaf-video-player-toggle-pip ()
  "Toggle floating adaptive Picture-in-Picture via `etaf-media-watch-toggle-pip'."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (watch (etaf-video-player--player-watch player)))
    (if (etaf-pip-active-p etaf-video-player--pip-id)
        (progn
          (etaf-media-watch-toggle-pip watch 'return)
          (etaf-video-player--flash player "已回到主窗口继续播放")
          nil)
      (if (not (plist-get (etaf-display-capabilities) :child-frame))
          (progn
            (etaf-video-player--flash player "终端模式不支持悬浮画中画")
            nil)
        (let* ((st (etaf-video-player--safe-video #'etaf-video-player--state player))
               (pos (and st (plist-get st :position)))
               (spec (etaf-video-player--spec player)))
          (when (and spec (numberp pos) (> pos 0.0))
            (etaf-set-value (etaf-video-player--player-spec-ref player)
                            (plist-put (copy-sequence spec) :start (float pos))))
          (etaf-media-watch-configure
           watch :buffer (etaf-video-player--player-buffer player))
          (etaf-media-watch-toggle-pip watch 'open)
          (etaf-video-player--flash player "画中画已开启（拖标题栏移动 · 拖边框自由缩放）")
          t)))))

(provide 'etaf-video-player-pip)
;;; etaf-video-player-pip.el ends here
