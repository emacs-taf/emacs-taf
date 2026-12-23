;;; etaf-media-video.el --- Native video Component and controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The `etaf-video' Component renders a live video source inside any ETAF
;; layout.  A playback session decodes the source into raw frames, the
;; Component maps each frame into the canvas and publishes it through the
;; retained Host content boundary, so one displayed frame is one retained
;; Ebox publication instead of an ordinary ETAF render.  Three render modes
;; are available:
;;
;;   image  one scaled JPEG per frame as an image cell (graphical frames);
;;   ascii  one density-ramp character per pixel;
;;   color  two full-color pixels per `▀' half-block cell.
;;
;; `image' falls back to `ascii' when the target buffer is not shown in a
;; graphical frame, so a layout built for one environment still renders in
;; the other.  The density ramp, decoder programs and audio defaults are
;; variables; applications keep canvas layout, input and chrome.
;;
;; Components are driven by handle: callers pass `:handle' and use the
;; `etaf-video-play', `etaf-video-pause', `etaf-video-toggle-playback',
;; `etaf-video-step', `etaf-video-seek', `etaf-video-set-speed',
;; `etaf-video-set-volume', `etaf-video-set-audio' and `etaf-video-state'
;; functions.  A video placed with the plain `etaf-video' DSL form and no
;; handle still plays itself.

;;; Code:

(require 'cl-lib)
(require 'ebox)
(require 'etaf)
(require 'etaf-media-audio)
(require 'etaf-media-mpv)
(require 'etaf-media-probe)
(require 'etaf-media-animation)
(require 'etaf-media-session)
(require 'etaf-media-source)
(require 'etaf-media-video-render)

(defun etaf-video--node-in-root-overlay-p (buffer spans)
  "Return non-nil when the video canvas in BUFFER lives inside a root overlay."
  (when-let* ((first-beg (cadr (car spans)))
              (node (with-current-buffer buffer
                      (get-text-property first-beg 'ebox-node))))
    (let ((cur node) (found nil))
      (while (and cur (not found))
        (let ((props (ebox-node-props cur)))
          (when (and (eq (plist-get props :layer) 'root)
                     (numberp (plist-get props :z-index))
                     (>= (plist-get props :z-index) 1000))
            (setq found t)))
        (setq cur (ebox-node-parent cur)))
      found)))

(defun etaf-video--instance-gpu-occluded-p (instance runtime buffer spans _rows)
  "Return non-nil when an in-buffer overlay/modal covers INSTANCE's canvas.
A canvas whose bottom rows are clipped by a shorter container still has
contiguous rendered row spans and remains visible (clamped to its rendered
spans) rather than falsely treated as occluded."
  (or (and (etaf-runtime-overlay-active-p runtime)
           (not (etaf-video--node-in-root-overlay-p buffer spans)))
      (null spans)
      (let ((prev nil)
            (gap nil))
        (dolist (span spans)
          (let ((row (car span)))
            (when (and prev (integerp prev) (integerp row)
                       (/= row (1+ prev)))
              (setq gap t))
            (setq prev row)))
        gap)
      (with-current-buffer buffer
        (cl-some
         (lambda (span)
           (let ((beg (cadr span))
                 (end (cddr span)))
             (or (<= end beg)
                 (not (eq (get-text-property beg 'etaf-video-canvas-owner) instance))
                 (< (or (next-single-property-change
                         beg 'etaf-video-canvas-owner nil end)
                        end)
                    end))))
         spans))))

(defun etaf-video--instance-gpu-clear-snapshot (instance)
  "Release any temporary occlusion snapshot image held by INSTANCE."
  (when-let* ((entry (etaf-video--instance-gpu-snapshot-image instance)))
    (etaf-video--flush-image-entry entry)
    (setf (etaf-video--instance-gpu-snapshot-image instance) nil)))

(defun etaf-video--instance-gpu-enter-occluded (instance frame)
  "Hide GPU layer and paint one zero-disk GPU snapshot underneath overlays."
  (let* ((session (etaf-video--instance-session instance))
         (runtime (etaf-video--instance-runtime instance))
         (disp (etaf-video--instance-display-size instance))
         (dw (max 1 (or (car-safe disp) 640)))
         (dh (max 1 (or (cdr-safe disp) 360))))
    (when (and session (etaf-video-mpv--session-p session)
               (etaf-video-mpv--session-gpu-p session))
      (etaf-video-mpv--session-gpu-configure session nil 0 0 0 0 nil)
      (when (and (> (or (etaf-video-mpv--session-presented session) 0) 0)
                 runtime (etaf-runtime-mounted-p runtime)
                 (image-type-available-p 'tiff))
        (when-let* ((snap (etaf-video-mpv--session-gpu-snapshot session dw dh)))
          (let* ((ascent (etaf-video--image-ascent
                          frame
                          (cdr (etaf-video--canvas-cell runtime frame))
                          runtime))
                 (img (create-image (car snap) 'tiff t
                                    :id (cdr snap)
                                    :ascent ascent
                                    :scale 1.0
                                    :max-width dw
                                    :max-height dh))
                 (text (etaf-video--image-grid-text instance img instance)))
            (etaf-video--instance-gpu-clear-snapshot instance)
            (setf (etaf-video--instance-gpu-snapshot-image instance)
                  (cons img frame))
            (setcar (etaf-video--instance-cell instance) text)
            (etaf-runtime-update-host-content
             runtime (etaf-video--instance-ref instance) text)))))))

(defun etaf-video--instance-gpu-leave-occluded (instance)
  "Clear temporary occlusion snapshot before unhiding INSTANCE's GPU layer."
  (etaf-video--instance-clear-canvas instance instance)
  (etaf-video--instance-gpu-clear-snapshot instance)
  (when-let* ((session (etaf-video--instance-session instance)))
    (etaf-video-mpv--gpu-schedule-redraw session 0.03)))

(defun etaf-video--instance-gpu-hide (instance session)
  "Hide INSTANCE's native GPU layer if it is not already recorded hidden."
  (unless (eq (etaf-video--instance-gpu-last-visible instance) 'hidden)
    (setf (etaf-video--instance-gpu-last-visible instance) 'hidden)
    (etaf-video-mpv--session-gpu-configure session nil 0 0 0 0 nil)))

(defun etaf-video--instance-sync-gpu (instance)
  "Synchronize INSTANCE's native GPU overlay rectangle and occlusion state."
  (let* ((session (etaf-video--instance-session instance))
         (runtime (etaf-video--instance-runtime instance))
         (buffer (and runtime (etaf-runtime-mounted-p runtime)
                      (etaf-runtime-buffer runtime))))
    (when (and session (etaf-video-mpv--session-p session)
               (etaf-video-mpv--session-gpu-p session))
      (let* ((window (and buffer (buffer-live-p buffer)
                          (get-buffer-window buffer t)))
             (frame (and window (window-frame window)))
             (visible-frame (and frame (frame-live-p frame)
                                 (display-graphic-p frame)
                                 (eq (frame-visible-p frame) t))))
        (if (not visible-frame)
            (unless (eq (etaf-video--instance-gpu-last-visible instance) 'hidden)
              (etaf-video--instance-gpu-hide instance session))
          (let* ((applied (etaf-video--instance-applied instance))
                 (rows (max 1 (or (plist-get applied :rows) 1)))
                 (cache-key (cons (etaf-runtime-revision runtime)
                                  (buffer-chars-modified-tick buffer)))
                 (cache-hit (equal cache-key
                                   (etaf-video--instance-gpu-span-rev instance)))
                 (spans (if cache-hit
                            (etaf-video--instance-gpu-spans instance)
                          (etaf-host-ref-row-spans
                           runtime (etaf-video--instance-ref instance))))
                 (occluded (if cache-hit
                               (etaf-video--instance-gpu-occluded-cached instance)
                             (etaf-video--instance-gpu-occluded-p
                              instance runtime buffer spans rows))))
            (unless cache-hit
              (setf (etaf-video--instance-gpu-span-rev instance) cache-key
                    (etaf-video--instance-gpu-spans instance) spans
                    (etaf-video--instance-gpu-occluded-cached instance) occluded))
            (cond
             (occluded
              (unless (etaf-video--instance-gpu-occluded instance)
                (setf (etaf-video--instance-gpu-occluded instance) t)
                (etaf-video--instance-gpu-enter-occluded instance frame))
              (unless (eq (etaf-video--instance-gpu-last-visible instance) 'hidden)
                (etaf-video--instance-gpu-hide instance session)))
             (t
              (when (etaf-video--instance-gpu-occluded instance)
                (setf (etaf-video--instance-gpu-occluded instance) nil
                      (etaf-video--instance-gpu-span-rev instance) nil)
                (etaf-video--instance-gpu-leave-occluded instance)
                (setq spans (etaf-host-ref-row-spans runtime (etaf-video--instance-ref instance)))
                (setf (etaf-video--instance-gpu-span-rev instance)
                      (cons (etaf-runtime-revision runtime)
                            (buffer-chars-modified-tick buffer))
                      (etaf-video--instance-gpu-spans instance) spans
                      (etaf-video--instance-gpu-occluded-cached instance) nil))
              (let* ((disp (etaf-video--instance-display-size instance))
                     (cell-h (max 1 (or (cdr (etaf-video--canvas-cell runtime frame))
                                        (frame-char-height frame))))
                     (rect (and disp
                                (etaf-video-mpv--gpu-window-rect
                                 window buffer spans
                                 (car disp) (cdr disp) cell-h))))
                (if (not rect)
                    (unless (eq (etaf-video--instance-gpu-last-visible instance) 'hidden)
                      (etaf-video--instance-gpu-hide instance session))
                  (let* ((fx (nth 0 rect))
                         (fy (nth 1 rect))
                         (fw (nth 2 rect))
                         (fh (nth 3 rect))
                         (clip (list (nth 4 rect) (nth 5 rect)
                                     (nth 6 rect) (nth 7 rect))))
                    (setf (etaf-video--instance-gpu-last-visible instance) 'visible)
                    (etaf-video-mpv--session-gpu-configure
                     session frame fx fy fw fh t clip))))))))))))

(defun etaf-video--sync-all-gpu-instances ()
  "Synchronize every mounted native GPU `etaf-video' instance."
  (unless etaf-video--gpu-in-sync
    (let ((etaf-video--gpu-in-sync t))
      (dolist (inst (copy-sequence etaf-video--gpu-instances))
        (etaf-video--instance-sync-gpu inst)))))

(defun etaf-video--sync-all-gpu-instances-arg (_arg)
  "One-argument hook adapter for `etaf-video--sync-all-gpu-instances'."
  (etaf-video--sync-all-gpu-instances))

(defun etaf-video--sync-all-gpu-instances-flush (runtime)
  "Synchronize native GPU instances owned by flushed RUNTIME."
  (unless etaf-video--gpu-in-sync
    (let ((etaf-video--gpu-in-sync t))
      (dolist (inst (copy-sequence etaf-video--gpu-instances))
        (when (or (null runtime)
                  (eq (etaf-video--instance-runtime inst) runtime))
          (etaf-video--instance-sync-gpu inst))))))

(defun etaf-video--sync-all-gpu-instances-scroll (win _start)
  "Synchronize native GPU instances whose buffer is displayed in scrolled WIN."
  (unless etaf-video--gpu-in-sync
    (let ((etaf-video--gpu-in-sync t)
          (wbuf (and (window-live-p win) (window-buffer win))))
      (dolist (inst (copy-sequence etaf-video--gpu-instances))
        (let* ((rt (etaf-video--instance-runtime inst))
               (ibuf (and rt (etaf-runtime-buffer rt))))
          (when (or (null wbuf) (eq ibuf wbuf))
            (etaf-video--instance-sync-gpu inst)))))))

(defun etaf-video--gpu-register (instance)
  "Register INSTANCE for reactive native GPU geometry and occlusion sync."
  (unless (memq instance etaf-video--gpu-instances)
    (let ((was-empty (null etaf-video--gpu-instances)))
      (push instance etaf-video--gpu-instances)
      (when was-empty
        (add-hook 'window-configuration-change-hook #'etaf-video--sync-all-gpu-instances)
        (add-hook 'window-size-change-functions #'etaf-video--sync-all-gpu-instances-arg)
        (add-hook 'buffer-list-update-hook #'etaf-video--sync-all-gpu-instances)
        (add-hook 'window-scroll-functions #'etaf-video--sync-all-gpu-instances-scroll)
        (add-hook 'etaf-runtime-after-flush-functions #'etaf-video--sync-all-gpu-instances-flush)))))

(defun etaf-video--gpu-unregister (instance)
  "Unregister INSTANCE from native GPU geometry hooks when unmounted."
  (setq etaf-video--gpu-instances (delq instance etaf-video--gpu-instances))
  (unless etaf-video--gpu-instances
    (remove-hook 'window-configuration-change-hook #'etaf-video--sync-all-gpu-instances)
    (remove-hook 'window-size-change-functions #'etaf-video--sync-all-gpu-instances-arg)
    (remove-hook 'buffer-list-update-hook #'etaf-video--sync-all-gpu-instances)
    (remove-hook 'window-scroll-functions #'etaf-video--sync-all-gpu-instances-scroll)
    (remove-hook 'etaf-runtime-after-flush-functions #'etaf-video--sync-all-gpu-instances-flush)))

(defun etaf-video--instance-register (instance)
  "Register INSTANCE's handle, refusing a handle owned by another video."
  (let ((handle (etaf-video--instance-handle instance)))
    (let ((existing (gethash handle etaf-video--instances)))
      (when (and existing (not (eq existing instance)))
        (user-error "An etaf-video is already mounted for handle %S" handle)))
    (puthash handle instance etaf-video--instances)))

(defun etaf-video--instance-build (instance &optional start playing)
  "Create INSTANCE's playback session from its applied inputs.
START is the seek position in seconds and PLAYING says whether the new
session starts playing; a paused session presents one frame instead."
  (let* ((applied (etaf-video--instance-applied instance))
         (size (etaf-video--instance-frame-size instance))
         (engine (etaf-video--instance-effective-engine instance))
         (raw-src (plist-get applied :src))
         (live-spec (etaf-video--normalize-source raw-src t))
         (session
          (if (eq engine 'mpv)
              (etaf-video-mpv--session-create
               live-spec
               :format (nth 0 size)
               :width (nth 1 size)
               :height (nth 2 size)
               :speed (plist-get applied :speed)
               :fps (plist-get applied :display-fps)
               :start (or start 0)
               :audio (plist-get applied :audio)
               :volume (plist-get applied :volume)
               :loop (plist-get applied :loop)
               :playing playing
               :visible-p (lambda ()
                            (let* ((rt (etaf-video--instance-runtime instance))
                                   (buf (and rt (etaf-runtime-buffer rt))))
                              (and buf (buffer-live-p buf)
                                   (or noninteractive
                                       (not (null (get-buffer-window buf t)))))))
               :gpu-sync-fn (lambda ()
                              (unless etaf-video--gpu-in-sync
                                (let ((etaf-video--gpu-in-sync t))
                                  (etaf-video--instance-sync-gpu instance))))
               :on-frame (lambda (frame _session)
                           (etaf-video--instance-present instance frame)))
            (etaf-video-session-create
             live-spec
             :format (nth 0 size)
             :width (nth 1 size)
             :height (nth 2 size)
             :speed (plist-get applied :speed)
             :fps (plist-get applied :display-fps)
             :start (or start 0)
             :audio (plist-get applied :audio)
             :volume (plist-get applied :volume)
             :loop (plist-get applied :loop)
             :on-frame (lambda (frame _session)
                         (etaf-video--instance-present instance frame))))))
    (setf (etaf-video--instance-session instance) session
          (etaf-video--instance-image-scale instance) (nth 3 size)
          (etaf-video--instance-image-max-width instance) (nth 4 size)
          (etaf-video--instance-image-max-height instance) (nth 5 size)
          (etaf-video--instance-gpu-occluded instance) nil
          (etaf-video--instance-gpu-span-rev instance) nil
          (etaf-video--instance-gpu-spans instance) nil
          (etaf-video--instance-gpu-occluded-cached instance) nil
          (etaf-video--instance-gpu-last-visible instance) nil)
    (when (eq (etaf-video--instance-effective-backend instance) 'kitty)
      (etaf-video--instance-destroy-kitty instance)
      (when-let* ((stream (ebox-image-kitty-stream-create
                           (plist-get applied :columns)
                           (plist-get applied :rows)
                           (etaf-video--instance-frame instance))))
        (let ((grid (ebox-image-kitty-stream-grid stream))
              (runtime (etaf-video--instance-runtime instance)))
          (setf (etaf-video--instance-kitty-stream instance) stream
                (etaf-video--instance-kitty-width instance) (nth 1 size)
                (etaf-video--instance-kitty-height instance) (nth 2 size))
          (setcar (etaf-video--instance-cell instance) grid)
          (when (and runtime (etaf-runtime-mounted-p runtime))
            (etaf-runtime-update-host-content
             runtime (etaf-video--instance-ref instance) grid)))))
    (when (and (etaf-video-mpv--session-p session)
               (etaf-video-mpv--session-gpu-p session))
      (etaf-video--gpu-register instance)
      (let ((etaf-video--gpu-in-sync t))
        (etaf-video--instance-clear-canvas instance instance)
        (etaf-video--instance-sync-gpu instance))
      ;; Re-sync once after the first Emacs redisplay settles posn-at-point.
      (run-at-time 0.016 nil
                   (lambda (inst)
                     (when (and (memq inst etaf-video--gpu-instances)
                                (not etaf-video--gpu-in-sync))
                       (let ((etaf-video--gpu-in-sync t))
                         (etaf-video--instance-sync-gpu inst))))
                   instance))
    (unless (eq engine 'mpv)
      (if playing
          (etaf-video-session-play session)
        (etaf-video-session-step session)))))

(defun etaf-video--source-start-offset (src)
  "Return initial seek offset in seconds declared on SRC, or 0."
  (let ((start (and (consp src) (plist-get src :start))))
    (if (and (numberp start) (>= start 0)) start 0)))

(defun etaf-video--instance-mount (instance autoplay)
  "Mount INSTANCE, start its session and honor AUTOPLAY."
  (setf (etaf-video--instance-runtime instance) (etaf-current-runtime)
        (etaf-video--instance-autoplay instance) (and autoplay t))
  (etaf-video--instance-register instance)
  (setf (etaf-video--instance-applied instance)
        (etaf-video--instance-read-inputs instance))
  (etaf-video--instance-build
   instance
   (etaf-video--source-start-offset
    (plist-get (etaf-video--instance-applied instance) :src))
   autoplay))

(defun etaf-video--instance-unmount (instance)
  "Release INSTANCE's session and handle registration."
  (etaf-video--gpu-unregister instance)
  (etaf-video--instance-gpu-clear-snapshot instance)
  (etaf-video--instance-destroy-kitty instance)
  (setf (etaf-video--instance-gpu-occluded instance) nil)
  (etaf-video--instance-flush-all-images instance)
  (when-let* ((session (etaf-video--instance-session instance)))
    (etaf-video--session-destroy-any session)
    (setf (etaf-video--instance-session instance) nil))
  (let ((handle (etaf-video--instance-handle instance)))
    (when (eq (gethash handle etaf-video--instances) instance)
      (remhash handle etaf-video--instances)))
  (setf (etaf-video--instance-runtime instance) nil))

(defun etaf-video--instance-apply (instance inputs)
  "Apply new tracked INPUTS to INSTANCE.
A source change rebuilds the session at the start of the new source.  On
libmpv, size changes resize the output surface in place without restarting
playback; on ffmpeg, size, mode, ramp or device pixel ratio changes rebuild
at the current position.  Speed, volume and audio update in place."
  (let ((old (etaf-video--instance-applied instance)))
    (unless (equal old inputs)
      (let* ((session (etaf-video--instance-session instance))
             (mpv-p (etaf-video-mpv--session-p session))
             (src-changed (not (equal (plist-get old :src) (plist-get inputs :src))))
             (size-changed (or (not (equal (plist-get old :columns) (plist-get inputs :columns)))
                               (not (equal (plist-get old :rows) (plist-get inputs :rows)))
                               (not (equal (plist-get old :device-pixel-ratio)
                                           (plist-get inputs :device-pixel-ratio)))))
             (mode-changed (or (not (equal (plist-get old :mode) (plist-get inputs :mode)))
                               (not (equal (plist-get old :ramp) (plist-get inputs :ramp)))
                               (not (equal (plist-get old :display-fps)
                                           (plist-get inputs :display-fps)))))
             (structural (or src-changed mode-changed (and size-changed (not mpv-p)))))
        (setf (etaf-video--instance-applied instance) inputs)
        (cond
         ((and mpv-p size-changed (not src-changed) (not mode-changed))
          (let ((size (etaf-video--instance-frame-size instance)))
            (setf (etaf-video--instance-image-scale instance) (nth 3 size)
                  (etaf-video--instance-image-max-width instance) (nth 4 size)
                  (etaf-video--instance-image-max-height instance) (nth 5 size))
            (when (etaf-video-mpv--session-gpu-p session)
              (let ((etaf-video--gpu-in-sync t))
                (etaf-video--instance-clear-canvas instance instance)))
            (etaf-video-mpv--session-resize session (nth 1 size) (nth 2 size))
            (when (etaf-video-mpv--session-gpu-p session)
              (dolist (delay '(0.016 0.08))
                (run-at-time delay nil
                             (lambda (inst)
                               (when (and (memq inst etaf-video--gpu-instances)
                                          (not etaf-video--gpu-in-sync))
                                 (let ((etaf-video--gpu-in-sync t))
                                   (etaf-video--instance-sync-gpu inst))))
                             instance)))))
         (structural
          (when session
            (let* ((state (etaf-video--session-state-any session))
                   (duration (plist-get state :duration))
                   (playing (if src-changed
                                (or (plist-get state :playing)
                                    (etaf-video--instance-autoplay instance))
                              (plist-get state :playing)))
                   (position
                    (cond (src-changed
                           (etaf-video--source-start-offset (plist-get inputs :src)))
                          ((and (not playing) duration
                                (or (plist-get state :ended)
                                    (>= (plist-get state :position) duration)))
                           (max 0 (- duration
                                     (/ 1.0 (or (plist-get state :source-fps) 25)))))
                          (t (plist-get state :position)))))
              ;; Paint a full-width blank grid BEFORE unlinking/flushing old
              ;; frame files so adjacent layout columns never collapse.
              (etaf-video--gpu-unregister instance)
              (etaf-video--instance-gpu-clear-snapshot instance)
              (etaf-video--instance-destroy-kitty instance)
              (setf (etaf-video--instance-gpu-occluded instance) nil)
              (etaf-video--instance-clear-canvas instance)
              (etaf-video--session-destroy-any session)
              (setf (etaf-video--instance-session instance) nil)
              (etaf-video--instance-flush-all-images instance)
              (when (etaf-video--instance-runtime instance)
                (etaf-video--instance-build instance position playing)))))
         (session
          (unless (equal (plist-get old :speed) (plist-get inputs :speed))
            (if mpv-p
                (etaf-video-mpv--session-set-speed session (plist-get inputs :speed))
              (etaf-video-session-set-speed session (plist-get inputs :speed))))
          (unless (equal (plist-get old :volume) (plist-get inputs :volume))
            (if mpv-p
                (etaf-video-mpv--session-set-volume session (plist-get inputs :volume))
              (etaf-video-session-set-volume session (plist-get inputs :volume))))
          (unless (equal (plist-get old :audio) (plist-get inputs :audio))
            (if mpv-p
                (etaf-video-mpv--session-set-audio session (plist-get inputs :audio))
              (etaf-video-session-set-audio session (plist-get inputs :audio))))
          (unless (equal (plist-get old :loop) (plist-get inputs :loop))
            (if mpv-p
                (etaf-video-mpv--session-set-loop session (plist-get inputs :loop))
              (etaf-video-session-set-loop session (plist-get inputs :loop))))))))))

(etaf-define-component etaf-video
    (&key src (columns 100) (rows 30) (mode 'image)
          (ramp etaf-video-density-ramp)
          (audio etaf-video-audio) (volume etaf-video-audio-volume) (speed 1)
          (loop nil) (autoplay t) handle device-pixel-ratio display-fps
          position left top z-index)
  "Render a live video source in a fixed COLUMNS by ROWS canvas.

SRC is nil for the built-in demo, a local file name, an HTTP(S) URL, or a
plist accepted by the video source normalizer; a normalized metadata plist
from `etaf-video-source-info' mounts without another probe.  MODE selects
how the canvas renders:
`image' shows one scaled JPEG per frame and needs a graphical frame (it falls
back to `ascii' otherwise), `ascii' maps each pixel to one density-ramp
character, and `color' shows two full-color pixels per `▀' half-block cell.
RAMP defaults to `etaf-video-density-ramp'.

AUDIO, VOLUME and SPEED configure the running playback; AUTOPLAY starts it
as soon as the Component is mounted, otherwise the first frame is shown
paused.  DISPLAY-FPS caps the presented frame rate, defaulting to
`etaf-video-display-fps'.  DEVICE-PIXEL-RATIO overrides the display's device
pixel ratio for `image' frames, defaulting to `frame-scale-factor' so Retina
displays stay sharp.

POSITION, LEFT, TOP and Z-INDEX place the canvas; they are declared on the
canvas node itself so the retained content route can prove an inline
placement winner and publish frames without an ordinary publication.

HANDLE is a symbol used by the `etaf-video-play' family of control
functions; the Component registers it while mounted.  Without HANDLE the
video still plays itself but cannot be controlled."

  :validate
  (progn
    (etaf-check-prop :columns columns
                     (and (integerp columns) (> columns 0))
                     "a positive integer")
    (etaf-check-prop :rows rows
                     (and (integerp rows) (> rows 0))
                     "a positive integer")
    (etaf-check-prop :mode mode
                     (memq mode '(image ascii color))
                     "image, ascii or color")
    (etaf-check-prop :ramp ramp
                     (and (stringp ramp) (> (length ramp) 0)
                          (not (string-match-p "\n" ramp)))
                     "a nonempty single-line string")
    (etaf-check-prop :volume volume
                     (or (etaf-ref-p volume) (etaf-computed-p volume)
                         (and (numberp volume) (<= 0 volume 100)))
                     "a number between 0 and 100, or a reactive source")
    (etaf-check-prop :speed speed
                     (or (etaf-ref-p speed) (etaf-computed-p speed)
                         (and (numberp speed) (> speed 0)))
                     "a positive number, or a reactive source")
    (etaf-check-prop :handle handle
                     (or (null handle) (symbolp handle))
                     "nil or a symbol")
    (etaf-check-prop :display-fps display-fps
                     (or (null display-fps)
                         (and (integerp display-fps) (> display-fps 0)))
                     "nil or a positive integer")
    (etaf-check-prop :device-pixel-ratio device-pixel-ratio
                     (or (null device-pixel-ratio)
                         (and (numberp device-pixel-ratio)
                              (> device-pixel-ratio 0)))
                     "nil or a positive number"))

  :bindings
  ((src-input (etaf-prop 'src))
   (columns-input (etaf-prop 'columns))
   (rows-input (etaf-prop 'rows))
   (mode-input (etaf-prop 'mode))
   (ramp-input (etaf-prop 'ramp))
   (audio-input (etaf-prop 'audio))
   (volume-input (etaf-prop 'volume))
   (speed-input (etaf-prop 'speed))
   (loop-input (etaf-prop 'loop))
   (ratio-input (etaf-prop 'device-pixel-ratio))
   (fps-input (etaf-prop 'display-fps))
   (content-ref (etaf-local-ref 'content))
   (content-id (etaf-video--next-content-id))
   (instance (etaf-video--instance--make
              :handle (or handle (make-symbol "etaf-video"))
              :ref content-ref
              :cell (cons " " nil)
              :sources (list :src src-input :columns columns-input
                             :rows rows-input :mode mode-input
                             :ramp ramp-input :audio audio-input
                             :volume volume-input :speed speed-input
                             :loop loop-input
                             :device-pixel-ratio ratio-input
                             :display-fps fps-input))))

  :setup
  (progn
    (etaf-on-mounted
     (lambda () (etaf-video--instance-mount instance autoplay)))
    (etaf-on-unmounted
     (lambda () (etaf-video--instance-unmount instance)))
    ;; Inputs are tracked through the Component's own sources, so a change
    ;; republishes first and only then restarts or retunes the session.  The
    ;; watcher runs the getter directly so every changed prop source can
    ;; reach it without an intermediate cached computed.
    (etaf-watch-effect
     (lambda ()
       (etaf-video--instance-apply instance (etaf-video--instance-read-inputs instance))
       nil)
     :name 'etaf-video-inputs))

  :view
  ;; Placement is declared on the canvas node itself so Ebox's retained
  ;; content route can prove an inline placement winner; a call-site prop
  ;; that only reaches the node through component scoping would keep a
  ;; playing canvas on the ordinary publication route.
  (box :width (list 'ch columns)
       :height (list 'lh rows)
       :position (or position 'static)
       :left (or left '(px 0))
       :top (or top '(lh 0))
       :z-index (or z-index 0)
       :wrap-mode 'none
       :overflow 'hidden
       :background-color "#050607"
    (text :ref content-ref :id content-id
          (expr (etaf-video--instance-view-content instance)))))

(defun etaf-video-play (handle)
  "Start or resume the mounted video identified by HANDLE."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-play session)
      (etaf-video-session-play session)))
  t)

(defun etaf-video-pause (handle)
  "Pause the mounted video identified by HANDLE."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-pause session)
      (etaf-video-session-pause session)))
  t)

(defun etaf-video-toggle-playback (handle)
  "Toggle the mounted video identified by HANDLE between play and pause.
A finished video restarts from its beginning."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-toggle session)
      (etaf-video-session-toggle session)))
  t)

(defun etaf-video-step (handle)
  "Pause the mounted video identified by HANDLE and present one more frame."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-step session)
      (etaf-video-session-step session)))
  t)

(defun etaf-video-step-back (handle)
  "Pause the mounted video identified by HANDLE and step backward one frame.
Requires the libmpv engine; on the ffmpeg backend this seeks back 1 second."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-step-back session)
      (let ((pos (max 0.0 (- (or (plist-get (etaf-video-session-state session) :position) 0.0) 1.0))))
        (etaf-video-session-pause session)
        (etaf-video-session-seek session pos))))
  t)

(defun etaf-video-seek (handle seconds)
  "Move the mounted video identified by HANDLE to SECONDS."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-seek session seconds)
      (etaf-video-session-seek session seconds)))
  t)

(defun etaf-video-set-speed (handle speed)
  "Set the playback rate of the mounted video identified by HANDLE."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-set-speed session speed)
      (etaf-video-session-set-speed session speed)))
  t)

(defun etaf-video-set-volume (handle volume)
  "Set the audio volume of the mounted video identified by HANDLE, 0 to 100."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-set-volume session volume)
      (etaf-video-session-set-volume session volume)))
  t)

(defun etaf-video-set-audio (handle audio)
  "Turn audio of the mounted video identified by HANDLE on or off."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-set-audio session audio)
      (etaf-video-session-set-audio session audio)))
  t)

(defun etaf-video-set-loop (handle loop)
  "Enable or disable looping on the mounted video identified by HANDLE."
  (let ((session (etaf-video--session-for handle)))
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-set-loop session loop)
      (etaf-video-session-set-loop session loop)))
  t)

(defun etaf-video-set-property (handle name value)
  "Set playback engine property NAME to VALUE on mounted video HANDLE.
Supported on the libmpv engine (returns t on success, nil when unsupported)."
  (let ((session (etaf-video--session-for handle)))
    (when (etaf-video-mpv--session-p session)
      (etaf-video-mpv--session-set-property session name value))))

(defun etaf-video-get-property (handle name &optional type)
  "Read playback engine property NAME from mounted video HANDLE.
TYPE is `node' (default), `string', `bool', `int' or `float'.  Returns nil on
engines that do not expose properties."
  (let ((session (etaf-video--session-for handle)))
    (when (etaf-video-mpv--session-p session)
      (etaf-video-mpv--session-get-property session name type))))

(defun etaf-video-command (handle &rest args)
  "Send command ARGS to the playback engine of mounted video HANDLE.
Supported on the libmpv engine; returns nil on engines without commands."
  (let ((session (etaf-video--session-for handle)))
    (when (etaf-video-mpv--session-p session)
      (etaf-video-mpv--session-command session args))))

;;;###autoload
(defun etaf-video-gpu-available-p ()
  "Return non-nil when the native hardware GPU video layer is available.
Requires `etaf-video-mpv-available-p' and a graphical session with platform
GPU overlay support (macOS Metal, Windows Direct3D 11, or Linux Vulkan)."
  (and (etaf-video-mpv--gpu-available-p) t))

(defun etaf-video-state (handle)
  "Return the mounted video identified by HANDLE as a detached plist.
Keys include `:handle', `:engine', `:render-backend', `:mode', `:source',
`:playing', `:position', `:duration', `:speed', `:format', `:width',
`:height', `:display-fps', `:source-fps', `:received', `:presented',
`:dropped', `:audio', `:buffering', `:error' and `:ended'."
  (let ((instance (etaf-video--instance-for handle)))
    (append (list :handle handle
                  :mode (etaf-video--instance-effective-mode instance)
                  :render-backend (etaf-video--instance-effective-backend instance))
            (etaf-video--session-state-any (etaf-video--session-for handle)))))

(add-hook 'etaf-overlay-sync-functions #'etaf-video--sync-all-gpu-instances)

(provide 'etaf-media-video)
;;; etaf-media-video.el ends here
