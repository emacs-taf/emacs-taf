;;; etaf-video-player-commands.el --- Interactive commands & PiP view -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Public playback, drawer, chapter, bookmark, track, queue, subtitle,
;; screenshot, fullscreen, and Picture-in-Picture commands for
;; `etaf-video-player'.

;;; Code:

(require 'cl-lib)
(require 'seq)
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
(require 'etaf-video-player-controls)

(defun etaf-video-player-toggle-fullscreen ()
  "Toggle in-window pure cinema fullscreen mode."
  (interactive)
  (etaf-video-player--toggle-fullscreen (etaf-video-player--current) 'window))

(defun etaf-video-player-toggle-frame-fullscreen ()
  "Toggle dedicated OS/frame fullscreen mode."
  (interactive)
  (etaf-video-player--toggle-fullscreen (etaf-video-player--current) 'frame))

(defun etaf-video-player-toggle-theater ()
  "Toggle Cinema Theater mode (collapse or restore both side drawers)."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (left (etaf-video-player--left-open player))
         (right (etaf-video-player--right-open player)))
    (when (etaf-value (etaf-video-player--player-fullscreen-ref player))
      (etaf-video-player--exit-fullscreen player))
    (if (or left right)
        (progn
          (setf (etaf-video-player--player-saved-drawers player) (cons left right))
          (etaf-batch
            (etaf-set-value (etaf-video-player--player-left-open-ref player) nil)
            (etaf-set-value (etaf-video-player--player-right-open-ref player) nil))
          (etaf-video-player--sync-layout player)
          (etaf-video-player--flash player "已进入剧场模式"))
      (let* ((saved (etaf-video-player--player-saved-drawers player))
             (restore-l (if (consp saved) (car saved) t))
             (restore-r (if (consp saved) (cdr saved) t)))
        (etaf-batch
          (etaf-set-value (etaf-video-player--player-left-open-ref player) restore-l)
          (etaf-set-value (etaf-video-player--player-right-open-ref player) restore-r))
        (etaf-video-player--sync-layout player)
        (etaf-video-player--flash player "已退出剧场模式")))
    t))

(defun etaf-video-player-toggle-media-panel ()
  "Toggle the left Media drawer (Queue, Chapters, Bookmarks, History)."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (next (not (etaf-video-player--left-open player))))
    (etaf-set-value (etaf-video-player--player-left-open-ref player) next)
    (when next
      (etaf-set-value (etaf-video-player--player-history-ref player)
                      (etaf-video-player-history-recent 40)))
    (etaf-video-player--sync-layout player)
    (etaf-video-player--flash player (if next "已展开媒体栏" "已收起媒体栏"))
    next))

(defun etaf-video-player-toggle-inspector ()
  "Toggle the right Studio drawer (Playback, Tracks, Video and Media Info)."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (next (not (etaf-video-player--right-open player))))
    (etaf-set-value (etaf-video-player--player-right-open-ref player) next)
    (etaf-video-player--sync-layout player)
    (etaf-video-player--flash player (if next "已展开控制与信息栏" "已收起控制与信息栏"))
    next))

(defun etaf-video-player-toggle-playback ()
  "Toggle the current player between playing and paused."
  (interactive)
  (etaf-video-player--toggle-playback-for (etaf-video-player--current)))

(defun etaf-video-player-step ()
  "Pause the current player and present one frame forward."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-video-step (etaf-video-player--active-handle player))
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-step-back ()
  "Pause the current player and step one frame backward."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-video-step-back (etaf-video-player--active-handle player))
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-seek (seconds)
  "Move the current player to SECONDS via `etaf-media-watch-seek'."
  (interactive "nSeconds: ")
  (unless (numberp seconds)
    (user-error "Seek target must be a number in seconds: %S" seconds))
  (let ((player (etaf-video-player--current)))
    (etaf-media-watch-seek (etaf-video-player--player-watch player) seconds)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-goto-time (time)
  "Seek the current player to TIME (`SS', `MM:SS', `H:MM:SS', `50%' or `+15')."
  (interactive "sJump to time (MM:SS, 50%%, +30/-15): ")
  (let* ((player (etaf-video-player--current))
         (state (etaf-video-player--state player))
         (pos (or (plist-get state :position) 0.0))
         (dur (or (plist-get state :duration)
                  (plist-get (etaf-video-player--spec player) :duration)))
         (target (if (numberp time)
                     time
                   (etaf-video-player--parse-time-input time pos dur))))
    (etaf-video-player-seek target)
    (etaf-video-player--flash player "已跳转到 %s" (etaf-video-player--clock target))
    target))

(defun etaf-video-player-copy-timestamp ()
  "Copy the current playback timestamp (`MM:SS' or `H:MM:SS') to `kill-ring'."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (pos (or (plist-get (etaf-video-player--state player) :position) 0.0))
         (stamp (etaf-video-player--clock pos)))
    (kill-new stamp)
    (etaf-video-player--flash player "已复制时间戳：%s" stamp)
    stamp))

(defun etaf-video-player-toggle-stop-after-current ()
  "Toggle pausing automatically when the current video finishes."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (next (not (etaf-value (etaf-video-player--player-stop-after-ref player)))))
    (etaf-set-value (etaf-video-player--player-stop-after-ref player) next)
    (etaf-video-player--flash player (if next "已开启：播完当前集自动暂停" "已关闭：播完自动暂停"))
    next))

(defun etaf-video-player-set-ab-start (&optional seconds)
  "Set the A-B loop start point to SECONDS or the current playback position."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (pos (float (or seconds (plist-get (etaf-video-player--state player) :position) 0.0)))
         (ab (etaf-value (etaf-video-player--player-ab-ref player)))
         (b (and (cdr ab) (> (cdr ab) (+ pos 0.25)) (cdr ab))))
    (etaf-set-value (etaf-video-player--player-ab-ref player) (cons pos b))
    (when (etaf-video-player--mpv-p player)
      (let ((h (etaf-video-player--active-handle player)))
        (etaf-video-set-property h "ab-loop-a" pos)
        (unless b (etaf-video-set-property h "ab-loop-b" "no"))))
    (etaf-video-player--flash player "已设 A 点：%s" (etaf-video-player--clock pos))
    (cons pos b)))

(defun etaf-video-player-set-ab-end (&optional seconds)
  "Set the A-B loop end point to SECONDS or the current position.
When a complete A-B loop is already active and SECONDS is nil, clear it."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (ab (etaf-value (etaf-video-player--player-ab-ref player))))
    (if (and (null seconds) (car ab) (cdr ab))
        (etaf-video-player-clear-ab)
      (let* ((pos (float (or seconds (plist-get (etaf-video-player--state player) :position) 0.0)))
             (a (or (car ab) 0.0)))
        (unless (> pos (+ a 0.25))
          (user-error "A-B loop end (%s) must be after start (%s)"
                      (etaf-video-player--clock pos) (etaf-video-player--clock a)))
        (let ((pair (cons a pos)))
          (etaf-set-value (etaf-video-player--player-ab-ref player) pair)
          (when (etaf-video-player--mpv-p player)
            (let ((h (etaf-video-player--active-handle player)))
              (etaf-video-set-property h "ab-loop-a" a)
              (etaf-video-set-property h "ab-loop-b" pos)))
          (etaf-video-player--flash player "A-B 循环生效：%s – %s"
                                    (etaf-video-player--clock a)
                                    (etaf-video-player--clock pos))
          pair)))))

(defun etaf-video-player-clear-ab ()
  "Clear any active A-B loop range on the current player."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-set-value (etaf-video-player--player-ab-ref player) nil)
    (setf (etaf-video-player--player-ab-seek-at player) nil)
    (when (etaf-video-player--mpv-p player)
      (let ((h (etaf-video-player--active-handle player)))
        (etaf-video-set-property h "ab-loop-a" "no")
        (etaf-video-set-property h "ab-loop-b" "no")))
    (etaf-video-player--flash player "已清除 A-B 循环")
    nil))

(defun etaf-video-player--ab-cycle-button (player)
  "Cycle A-B loop state from the transport pill: none -> A -> B -> clear."
  (let ((ab (etaf-value (etaf-video-player--player-ab-ref player))))
    (cond ((and (car ab) (cdr ab)) (etaf-video-player-clear-ab))
          ((car ab) (etaf-video-player-set-ab-end))
          (t (etaf-video-player-set-ab-start)))))

(defun etaf-video-player-add-bookmark (&optional note)
  "Save a persistent timestamp bookmark at the current playback position."
  (interactive (list (read-string "书签备注 (可留空): ")))
  (let* ((player (etaf-video-player--current))
         (spec (etaf-video-player--spec player))
         (target (etaf-video-player--spec-target spec))
         (pos (or (plist-get (etaf-video-player--state player) :position) 0.0)))
    (unless target
      (user-error "The built-in demo cannot store bookmarks"))
    (let ((bm (etaf-video-player-bookmark-add target pos note)))
      (etaf-set-value (etaf-video-player--player-bookmarks-ref player)
                      (etaf-video-player-bookmarks target))
      (etaf-video-player--flash player "已添加书签 %s%s"
                                (etaf-video-player--clock pos)
                                (if (and (stringp note) (not (string-empty-p (string-trim note))))
                                    (format " · %s" (string-trim note))
                                  ""))
      bm)))

(defun etaf-video-player--step-chapter (delta)
  "Jump DELTA chapters (+1 or -1) in the current video."
  (let* ((player (etaf-video-player--current))
         (chapters (etaf-video-player--active-chapters player)))
    (unless chapters
      (user-error "Current video has no embedded chapters"))
    (let* ((pos (or (plist-get (etaf-video-player--state player) :position) 0.0))
           (cur (etaf-video-player-media-chapter-at chapters pos))
           (idx (if cur (plist-get cur :index) 0))
           (target-idx (max 0 (min (1- (length chapters)) (+ idx delta))))
           (ch (nth target-idx chapters)))
      (etaf-video-player-seek (plist-get ch :start))
      (etaf-video-player--flash player "章节 %02d：%s"
                                (1+ target-idx) (plist-get ch :title))
      ch)))

(defun etaf-video-player-next-chapter ()
  "Jump to the next embedded chapter."
  (interactive)
  (etaf-video-player--step-chapter 1))

(defun etaf-video-player-previous-chapter ()
  "Jump to the previous embedded chapter."
  (interactive)
  (etaf-video-player--step-chapter -1))

(defun etaf-video-player-set-audio-track (track-id)
  "Select audio TRACK-ID (integer) on the current libmpv player."
  (interactive "nAudio track id: ")
  (let ((player (etaf-video-player--current)))
    (unless (etaf-video-player--mpv-p player)
      (user-error "Audio track switching requires the libmpv engine"))
    (etaf-video-set-property (etaf-video-player--active-handle player) "aid" track-id)
    (setf (etaf-video-player--player-mpv-meta-at player) nil)
    (etaf-video-player--player-render player)
    (etaf-video-player--flash player "已切换至音轨 #%d" track-id)
    track-id))

(defun etaf-video-player-cycle-audio-track ()
  "Cycle through available embedded audio tracks on libmpv."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (atracks (cl-remove-if-not (lambda (x) (eq (plist-get x :type) 'audio))
                                    (etaf-value (etaf-video-player--player-tracks-ref player)))))
    (unless (etaf-video-player--mpv-p player)
      (user-error "Audio track switching requires the libmpv engine"))
    (unless atracks
      (user-error "Current video has no selectable audio tracks"))
    (let* ((cur-idx (or (cl-position-if (lambda (x) (plist-get x :selected)) atracks) -1))
           (next (nth (mod (1+ cur-idx) (length atracks)) atracks)))
      (etaf-video-player-set-audio-track (plist-get next :id)))))

(defun etaf-video-player-set-subtitle-track (track-id)
  "Select primary subtitle TRACK-ID (integer or nil to hide) on libmpv."
  (interactive "nSubtitle track id: ")
  (let* ((player (etaf-video-player--current))
         (handle (etaf-video-player--active-handle player)))
    (unless (etaf-video-player--mpv-p player)
      (user-error "Track-id subtitle selection requires the libmpv engine"))
    (if track-id
        (progn
          (etaf-video-set-property handle "sid" track-id)
          (etaf-video-set-property handle "sub-visibility" t)
          (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) t)
          (etaf-video-player--flash player "已切换至字幕轨 #%d" track-id))
      (etaf-video-set-property handle "sub-visibility" nil)
      (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) nil)
      (etaf-video-player--flash player "已关闭字幕"))
    (setf (etaf-video-player--player-mpv-meta-at player) nil)
    (etaf-video-player--player-render player)
    track-id))

(defun etaf-video-player-set-secondary-subtitle (track-id)
  "Select bilingual secondary subtitle TRACK-ID (or nil to disable) on libmpv."
  (interactive "P")
  (let ((player (etaf-video-player--current)))
    (unless (etaf-video-player--mpv-p player)
      (user-error "Bilingual secondary subtitles require the libmpv engine"))
    (etaf-video-set-property (etaf-video-player--active-handle player)
                             "secondary-sid" (if track-id track-id "no"))
    (etaf-set-value (etaf-video-player--player-secondary-sid-ref player) track-id)
    (etaf-video-player--flash player (if track-id
                                         (format "已开启双语次字幕 #%d" track-id)
                                       "已关闭双语次字幕"))
    track-id))

(defun etaf-video-player-rotate (&optional degrees)
  "Rotate video by DEGREES, or cycle 0° -> 90° -> 180° -> 270° -> 0°."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (cur (or (etaf-value (etaf-video-player--player-rotate-ref player)) 0))
         (next (if (numberp degrees) degrees (mod (+ cur 90) 360))))
    (etaf-video-player--set-rotate player next)
    next))

(defun etaf-video-player-set-render-mode (mode)
  "Switch the current player to render MODE (`image', `ascii' or `color')."
  (interactive
   (list (intern (completing-read "Render mode: " '("image" "ascii" "color")
                                  nil t nil nil
                                  (symbol-name etaf-video-player-render-style)))))
  (let ((player (etaf-video-player--current)))
    (etaf-video-player--player-set-mode player mode)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-cycle-render-mode ()
  "Cycle the current player through render modes."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (pixels (plist-get (etaf-display-capabilities (etaf-video-player--frame player))
                            :pixel-stream))
         (order (if pixels '(image ascii color) '(ascii color)))
         (current (if pixels
                      (etaf-video-player--mode player)
                    (or (plist-get (etaf-video-player--state player) :mode)
                        (etaf-video-player--mode player))))
         (next (or (cadr (memq current order)) (car order)))
         (label (pcase next ('image "图像") ('ascii "字符") ('color "彩色字符"))))
    (etaf-video-player--player-set-mode player next)
    (etaf-video-player--flash player "渲染方式：%s" label)
    (message "渲染方式：%s" label)
    next))

(defun etaf-video-player-set-speed (speed)
  "Set the current player's rate to SPEED, a positive number."
  (interactive "nPlayback speed: ")
  (unless (and (numberp speed) (> speed 0))
    (user-error "Playback speed must be a positive number: %S" speed))
  (let ((player (etaf-video-player--current)))
    (etaf-media-watch-set-speed (etaf-video-player--player-watch player) speed)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-set-volume (volume)
  "Set the current player's audio volume to VOLUME, from 0 to 100."
  (interactive "nAudio volume (0-100): ")
  (unless (and (numberp volume) (<= 0 volume 100))
    (user-error "Audio volume must be between 0 and 100: %S" volume))
  (let ((player (etaf-video-player--current)))
    (setf (etaf-video-player--player-scrubbing player) nil)
    (etaf-media-watch-set-volume (etaf-video-player--player-watch player) volume)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-set-audio (audio)
  "Turn the current player's audio on (non-nil) or off (nil)."
  (interactive "P")
  (let* ((player (etaf-video-player--current))
         (want (and audio t)))
    (unless (eq want (and (etaf-video-player--audio player) t))
      (etaf-media-watch-toggle-mute (etaf-video-player--player-watch player)))
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-set-grid (columns rows)
  "Resize the current player's canvas to COLUMNS by ROWS cells."
  (interactive "nColumns: \nnRows: ")
  (unless (and (integerp columns) (> columns 0) (integerp rows) (> rows 0))
    (user-error "Canvas size must be positive integers: %S by %S" columns rows))
  (let ((player (etaf-video-player--current)))
    (setf (etaf-video-player--player-explicit-grid player) t)
    (unless (and (eql columns (etaf-value (etaf-video-player--player-columns-ref player)))
                 (eql rows (etaf-value (etaf-video-player--player-rows-ref player))))
      (etaf-batch
        (etaf-set-value (etaf-video-player--player-columns-ref player) columns)
        (etaf-set-value (etaf-video-player--player-rows-ref player) rows)))
    (etaf-video-player--sync-layout player)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-fit ()
  "Fit the current player's canvas to the window showing it."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (window (etaf-video-player--window player)))
    (setf (etaf-video-player--player-explicit-grid player) nil)
    (unless window
      (user-error "The video player buffer is not shown in a window"))
    (etaf-video-player--sync-layout player)
    t))

(defun etaf-video-player-next ()
  "Play the next playlist item, wrapping to the first one at the end."
  (interactive)
  (etaf-video-player--step-track-for (etaf-video-player--current) 1))

(defun etaf-video-player-previous ()
  "Play the previous playlist item, wrapping around at the first one."
  (interactive)
  (etaf-video-player--step-track-for (etaf-video-player--current) -1))

(defun etaf-video-player-play-index (index)
  "Play playlist item INDEX, starting from the beginning."
  (interactive "nPlaylist index: ")
  (etaf-video-player--player-select (etaf-video-player--current) index t)
  t)

(defun etaf-video-player-enqueue (source)
  "Append SOURCE (file, directory or .m3u) to the current player's playlist."
  (interactive (list (read-file-name "Add video, directory or .m3u: " nil default-directory
                                     (confirm-nonexistent-file-or-buffer))))
  (let* ((player (etaf-video-player--current))
         (added (mapcar #'etaf-video-player--prepare-source
                        (etaf-video-player--expand-sources (list source))))
         (queue (append (etaf-video-player--queue player) added)))
    (etaf-set-value (etaf-video-player--player-queue-ref player) queue)
    (when (etaf-video-player--shuffle player)
      (etaf-video-player--rebuild-shuffle player t))
    (etaf-video-player--flash player "已加入队列 %d 项" (length added)))
  t)

(defun etaf-video-player-enqueue-siblings ()
  "Add all sibling media files from the active item's directory to the queue."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (file (etaf-video-player--player-source-file player)))
    (unless file
      (user-error "Sibling discovery requires a local media file"))
    (let* ((dir (file-name-directory file))
           (existing (mapcar (lambda (it) (plist-get it :file))
                             (etaf-video-player--queue player)))
           (siblings (cl-remove-if (lambda (f) (member f existing))
                                   (etaf-video-player--directory-videos dir)))
           (added (mapcar #'etaf-video-player--prepare-source siblings)))
      (if (null added)
          (etaf-video-player--flash player "同目录媒体已全部在队列中")
        (etaf-set-value (etaf-video-player--player-queue-ref player)
                        (append (etaf-video-player--queue player) added))
        (when (etaf-video-player--shuffle player)
          (etaf-video-player--rebuild-shuffle player t))
        (etaf-video-player--flash player "已加入同目录 %d 个媒体" (length added)))
      (length added))))

(defun etaf-video-player-sort-queue ()
  "Sort the current playlist alphabetically by title, preserving active item."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (queue (etaf-video-player--queue player))
         (active-item (nth (etaf-video-player--index player) queue))
         (sorted (sort (copy-sequence queue)
                       (lambda (a b)
                         (string-lessp (downcase (etaf-video-player--title a))
                                       (downcase (etaf-video-player--title b))))))
         (new-idx (or (cl-position active-item sorted :test #'eq) 0)))
    (etaf-batch
      (etaf-set-value (etaf-video-player--player-queue-ref player) sorted)
      (etaf-set-value (etaf-video-player--player-index-ref player) new-idx))
    (when (etaf-video-player--shuffle player)
      (etaf-video-player--rebuild-shuffle player t))
    (etaf-video-player--flash player "已按名称排序队列")
    t))

(defun etaf-video-player-remove (index)
  "Remove playlist item INDEX from the current player."
  (interactive "nRemove playlist index: ")
  (let* ((player (etaf-video-player--current))
         (queue (etaf-video-player--queue player))
         (count (length queue))
         (index (max 0 (min (1- count) index))))
    (when (<= count 1)
      (user-error "The playlist has only one item"))
    (let ((remaining (append (seq-take queue index) (seq-drop queue (1+ index))))
          (current (etaf-video-player--index player)))
      (etaf-set-value (etaf-video-player--player-queue-ref player) remaining)
      (if (= index current)
          (etaf-video-player--player-select
           player (min index (1- (length remaining)))
           (plist-get (etaf-video-player--state player) :playing))
        (when (> current index) (cl-decf current))
        (etaf-set-value (etaf-video-player--player-index-ref player) current)
        (etaf-video-player--player-render player))
      (when (etaf-video-player--shuffle player)
        (etaf-video-player--rebuild-shuffle player t))))
  t)

(defun etaf-video-player--remove-current-command ()
  "Remove the currently active item from the playlist."
  (let ((player (etaf-video-player--current)))
    (etaf-video-player-remove (etaf-video-player--index player))))

(defun etaf-video-player--move-item (delta)
  "Move the active playlist item by DELTA (-1 up, +1 down)."
  (let* ((player (etaf-video-player--current))
         (queue (copy-sequence (etaf-video-player--queue player)))
         (count (length queue))
         (idx (etaf-video-player--index player))
         (target (+ idx delta)))
    (when (and (> count 1) (<= 0 target) (< target count))
      (let ((tmp (nth idx queue)))
        (setf (nth idx queue) (nth target queue)
              (nth target queue) tmp))
      (etaf-batch
        (etaf-set-value (etaf-video-player--player-queue-ref player) queue)
        (etaf-set-value (etaf-video-player--player-index-ref player) target))
      (when (etaf-video-player--shuffle player)
        (etaf-video-player--rebuild-shuffle player t))
      (etaf-video-player--flash player "已移至第 %d 位" (1+ target)))
    t))

(defun etaf-video-player-move-up ()
  "Move the current item one position up in the playlist."
  (interactive)
  (etaf-video-player--move-item -1))

(defun etaf-video-player-move-down ()
  "Move the current item one position down in the playlist."
  (interactive)
  (etaf-video-player--move-item 1))

(defun etaf-video-player-toggle-loop ()
  "Cycle the current player's loop mode: none, all, one."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (next (pcase (etaf-video-player--loop player)
                 ('none 'all) ('all 'one) (_ 'none))))
    (etaf-set-value (etaf-video-player--player-loop-ref player) next)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-toggle-shuffle ()
  "Toggle shuffle playback for the current player."
  (interactive)
  (let* ((player (etaf-video-player--current))
         (next (not (etaf-video-player--shuffle player))))
    (etaf-set-value (etaf-video-player--player-shuffle-ref player) next)
    (if next
        (etaf-video-player--rebuild-shuffle player t)
      (setf (etaf-video-player--player-shuffle-order player) nil))
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-state ()
  "Return the current player's state as a detached plist."
  (let ((player (etaf-video-player--current t)))
    (if (etaf-video-player--player-welcome player)
        (list :welcome t :engine (if (etaf-video-mpv-available-p) 'mpv 'ffmpeg)
              :source nil :playing nil :position 0 :duration nil
              :queue-length 0 :index 0 :ended nil)
      (let* ((state (etaf-video-player--state player))
             (spec (etaf-video-player--spec player)))
        (list :welcome nil
              :engine (or (plist-get state :engine) (etaf-video-player--engine player))
              :render-backend (or (plist-get state :render-backend)
                                  (etaf-value (etaf-video-player--player-backend-ref player)))
              :source (plist-get state :source) :playing (plist-get state :playing)
              :position (plist-get state :position) :duration (plist-get state :duration)
              :speed (plist-get state :speed)
              :columns (etaf-video-player--columns player) :rows (etaf-video-player--rows player)
              :mode (etaf-video-player--mode player) :render-mode (plist-get state :mode)
              :fps (plist-get state :display-fps)
              :presented-fps (or (etaf-video-player--player-sample-fps player) 0.0)
              :source-fps (plist-get state :source-fps)
              :source-width (plist-get spec :width) :source-height (plist-get spec :height)
              :received (plist-get state :received) :presented (plist-get state :presented)
              :dropped (plist-get state :dropped)
              :audio (etaf-video-player--audio player) :volume (etaf-video-player--volume player)
              :title (etaf-video-player--title spec)
              :queue-length (length (etaf-video-player--queue player))
              :index (etaf-video-player--index player) :loop (etaf-video-player--loop player)
              :shuffle (and (etaf-video-player--shuffle player) t)
              :stop-after-current (and (etaf-value (etaf-video-player--player-stop-after-ref player)) t)
              :ab-loop (etaf-value (etaf-video-player--player-ab-ref player))
              :theater (and (not (etaf-video-player--left-open player))
                            (not (etaf-video-player--right-open player)))
              :media-panel (and (etaf-video-player--left-open player) t)
              :inspector (and (etaf-video-player--right-open player) t)
              :chapters (length (etaf-video-player--active-chapters player))
              :bookmarks (length (etaf-value (etaf-video-player--player-bookmarks-ref player)))
              :tracks (etaf-value (etaf-video-player--player-tracks-ref player))
              :rotate (or (etaf-value (etaf-video-player--player-rotate-ref player)) 0)
              :aspect (etaf-value (etaf-video-player--player-aspect-ref player))
              :subtitle-file (etaf-video-player--subtitle-file player)
              :subtitle-on (and (etaf-video-player--subtitle-on player) t)
              :buffering (and (plist-get state :buffering) t)
              :error (plist-get state :error) :ended (plist-get state :ended))))))

(defun etaf-video-player--resolve-seek-step (seconds default-step)
  "Resolve optional prefix/numeric SECONDS against DEFAULT-STEP."
  (let ((step (if seconds
                  (if (numberp seconds) seconds (prefix-numeric-value seconds))
                default-step)))
    (unless (numberp step)
      (user-error "Seek step must be a number in seconds: %S" step))
    (float step)))

(defun etaf-video-player-forward (&optional seconds)
  "Seek forward by SECONDS (or `etaf-video-player-seek-step')."
  (interactive "P")
  (etaf-video-player--player-seek-relative
   (etaf-video-player--current)
   (etaf-video-player--resolve-seek-step seconds etaf-video-player-seek-step)))

(defun etaf-video-player-backward (&optional seconds)
  "Seek backward by SECONDS (or `etaf-video-player-seek-step')."
  (interactive "P")
  (etaf-video-player--player-seek-relative
   (etaf-video-player--current)
   (- (etaf-video-player--resolve-seek-step seconds etaf-video-player-seek-step))))

(defun etaf-video-player-forward-fine (&optional seconds)
  "Seek forward by fine step SECONDS (or `etaf-video-player-seek-fine-step')."
  (interactive "P")
  (etaf-video-player--player-seek-relative
   (etaf-video-player--current)
   (etaf-video-player--resolve-seek-step seconds etaf-video-player-seek-fine-step)))

(defun etaf-video-player-backward-fine (&optional seconds)
  "Seek backward by fine step SECONDS (or `etaf-video-player-seek-fine-step')."
  (interactive "P")
  (etaf-video-player--player-seek-relative
   (etaf-video-player--current)
   (- (etaf-video-player--resolve-seek-step seconds etaf-video-player-seek-fine-step))))

(defun etaf-video-player-forward-long (&optional seconds)
  "Seek forward by long step SECONDS (or `etaf-video-player-seek-long-step')."
  (interactive "P")
  (etaf-video-player--player-seek-relative
   (etaf-video-player--current)
   (etaf-video-player--resolve-seek-step seconds etaf-video-player-seek-long-step)))

(defun etaf-video-player-backward-long (&optional seconds)
  "Seek backward by long step SECONDS (or `etaf-video-player-seek-long-step')."
  (interactive "P")
  (etaf-video-player--player-seek-relative
   (etaf-video-player--current)
   (- (etaf-video-player--resolve-seek-step seconds etaf-video-player-seek-long-step))))

(defun etaf-video-player-restart ()
  "Restart the current media item from position zero."
  (interactive)
  (etaf-video-player-seek 0))

(defun etaf-video-player--step-subtitle-cue (step)
  "Jump to subtitle or lyric cue at STEP (`-1' prev, `0' replay, `1' next)."
  (let* ((player (etaf-video-player--current))
         (vec (etaf-video-player--player-subtitle-vec player)))
    (cond
     ((and vec (> (length vec) 0))
      (let* ((pos (or (plist-get (etaf-video-player--state player) :position) 0.0))
             (off (etaf-video-player--subtitle-offset player))
             (hit (etaf-video-player-subtitle--cue-step vec (+ pos off) step))
             (target (max 0.0 (- (car hit) off))))
        (etaf-video-player-seek target)
        (etaf-video-player--flash player "%s · %s"
                                  (etaf-video-player--clock target)
                                  (cdr hit))
        target))
     ((and (etaf-video-player--mpv-p player)
           (cl-some (lambda (tr) (eq (plist-get tr :type) 'sub))
                    (etaf-value (etaf-video-player--player-tracks-ref player))))
      (etaf-video-command (etaf-video-player--active-handle player)
                          "sub-seek" (number-to-string step))
      (etaf-video-player--player-render player)
      (etaf-video-player--flash player
                                (pcase step
                                  (-1 "已跳至上一句字幕")
                                  (1 "已跳至下一句字幕")
                                  (_ "已重放当前句字幕")))
      t)
     (t
      (user-error "No subtitle or lyric track is loaded")))))

(defun etaf-video-player-previous-subtitle ()
  "Seek to the start of the previous subtitle or lyric line."
  (interactive)
  (etaf-video-player--step-subtitle-cue -1))

(defun etaf-video-player-replay-subtitle ()
  "Seek back to the start of the current (or most recent) subtitle line."
  (interactive)
  (etaf-video-player--step-subtitle-cue 0))

(defun etaf-video-player-next-subtitle ()
  "Seek to the start of the next subtitle or lyric line."
  (interactive)
  (etaf-video-player--step-subtitle-cue 1))

(defun etaf-video-player--direction (direction)
  "Seek the media with DIRECTION and return the result symbol."
  (pcase direction
    ('left (etaf-video-player-backward) 'handled)
    ('right (etaf-video-player-forward) 'handled)
    (_ 'release)))

(defun etaf-video-player-cycle-speed ()
  "Cycle the current player through the supported playback rates."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-media-watch-set-speed (etaf-video-player--player-watch player) 'cycle)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-speed-up ()
  "Raise the playback rate to the next supported value."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-media-watch-set-speed (etaf-video-player--player-watch player) 'up)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-speed-down ()
  "Lower the playback rate to the next supported value."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-media-watch-set-speed (etaf-video-player--player-watch player) 'down)
    (etaf-video-player--player-render player))
  t)

(defun etaf-video-player-speed-reset ()
  "Reset the playback rate to 1x."
  (interactive)
  (etaf-video-player-set-speed 1))

(defun etaf-video-player--step-volume (delta)
  "Adjust the current player's volume by DELTA, clamped to 0..100."
  (let ((vol (etaf-video-player--volume (etaf-video-player--current))))
    (etaf-video-player-set-volume (max 0 (min 100 (+ vol delta))))))

(defun etaf-video-player-volume-up ()
  "Raise the audio volume by one step, capped at 100."
  (interactive)
  (etaf-video-player--step-volume etaf-video-player--volume-step))

(defun etaf-video-player-volume-down ()
  "Lower the audio volume by one step, capped at 0."
  (interactive)
  (etaf-video-player--step-volume (- etaf-video-player--volume-step)))

(defun etaf-video-player-toggle-mute ()
  "Toggle the current player's audio mute state."
  (interactive)
  (let ((player (etaf-video-player--current)))
    (etaf-media-watch-toggle-mute (etaf-video-player--player-watch player))
    (etaf-video-player--player-render player)))

(defun etaf-video-player-toggle-theme ()
  "Toggle the player between dark and light appearances."
  (interactive)
  (etaf-video-player--toggle-theme))

(provide 'etaf-video-player-commands)
;;; etaf-video-player-commands.el ends here
