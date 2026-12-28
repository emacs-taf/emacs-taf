;;; etaf-media-animation.el --- Lightweight animated image Component for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Lightweight `etaf-animated-image' Component for multi-frame GIF and
;; animated WebP images.  Engineered for smooth, low-CPU, bounded-RAM
;; playback and scrolling across arbitrary animation lengths:
;;
;; - Event-driven visibility gating: off-screen, hidden-buffer, or occluded
;;   animations unsubscribe from the shared clock immediately (0 Hz) and wake
;;   automatically via buffer-local scroll/window hooks when scrolled into view.
;; - Scroll-burst pause: active scrolling temporarily defers frame writes so
;;   Emacs's native bitblt scroll fast path stays unbroken, resuming seamlessly
;;   once scrolling settles.
;; - Lazy off-screen mount: large animations mounted below the fold defer full
;;   decoding until they enter the viewport.
;; - Pre-scaled async frame pipeline: graphical multi-frame animations decode
;;   once asynchronously with `ffmpeg -fps_mode passthrough' into exact target
;;   pixel dimensions inside a bounded LRU disk cache, eliminating macOS
;;   ImageIO's O(N^2) GIF `:index' re-decompression and CoreGraphics software
;;   resampling, while keeping Emacs's C image cache strictly bounded in RAM.
;; - Streaming ring for ultra-long animations (> 360 frames): delegates to a
;;   bounded 12-slot `libmpv' TIFF ring when available so multi-thousand-frame
;;   screen recordings start instantly with O(1) disk and RAM.
;; - Deterministic headless/batch mode so ERT tests require no subprocesses.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'image)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-mpv)
(require 'etaf-media-anim-decode)
(require 'etaf-media-anim-backends)

(declare-function image-multi-frame-p "image.c" (image))
(declare-function etaf-video-mpv--native-command "etaf-video-mpv" (handle args))
(declare-function etaf-video-mpv--native-set-property "etaf-video-mpv" (handle name value))
(defvar etaf-overlay-sync-functions)

(defun etaf-animated-image--ensure-clock (instance)
  "Subscribe INSTANCE to the shared ETAF animation clock when visible and playing."
  (cond
   ((etaf-animated-image--instance-gpu-ctx instance)
    (etaf-animated-image--gpu-sync instance))
   ((etaf-animated-image--instance-stream-ctx instance)
    (when (and (etaf-animated-image--instance-playing instance)
               (etaf-animated-image--visible-p instance)
               (null (etaf-animated-image--instance-stream-timer instance)))
      (setf (etaf-animated-image--instance-stream-timer instance)
            (run-at-time 0.016 nil #'etaf-animated-image--stream-tick instance))))
   ((and (etaf-animated-image--instance-playing instance)
         (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
         (null (etaf-animated-image--instance-clock-ref instance))
         (or noninteractive (etaf-animated-image--visible-p instance)))
    (setf (etaf-animated-image--instance-clock-ref instance)
          (etaf-animation-tick
           (lambda (dt _elapsed)
             (etaf-animated-image--tick instance dt))
           :interval (etaf-animated-image--clock-interval instance)
           :name 'etaf-animated-image)))))

(defun etaf-animated-image--tick (instance dt)
  "Advance INSTANCE by DT animation seconds when playing and visible.
When scrolled off screen or occluded, unsubscribes immediately (0 Hz)."
  (cond
   ((or (not (etaf-animated-image--instance-playing instance))
        (<= (or (etaf-animated-image--instance-frame-count instance) 1) 1))
    (etaf-animated-image--stop-clock instance))
   ((not (etaf-animated-image--visible-p instance))
    (etaf-animated-image--stop-clock instance)
    (etaf-animated-image--sync-watchdog))
   ((and (not noninteractive)
         (etaf-animated-image--scroll-paused-p
          (etaf-animated-image--buffer instance)))
    nil)
   (t
    ;; Wait briefly while async ffmpeg pre-scaling prepares disk frames so
    ;; Emacs never falls back to O(N^2) GIF `:index' decompression mid-extract.
    (if (and (not noninteractive)
             (null (etaf-animated-image--instance-frame-dir instance))
             (etaf-animated-image--ffmpeg-program)
             (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
             (null (etaf-animated-image--instance-data instance)))
        nil
      (let* ((spd (max 0.05 (float (or (etaf-animated-image--instance-speed instance) 1))))
             (count (etaf-animated-image--instance-frame-count instance))
             (idx (etaf-animated-image--instance-frame-index instance))
             (delay (etaf-animated-image--frame-delay instance idx))
             (accum (+ (or (etaf-animated-image--instance-accum instance) 0.0)
                       (* (max 0.0 (float dt)) spd))))
        (if (< accum delay)
            (setf (etaf-animated-image--instance-accum instance) accum)
          (let ((next (1+ idx)))
            (setf (etaf-animated-image--instance-accum instance)
                  (min (- accum delay) delay))
            (cond
             ((< next count)
              (etaf-animated-image--present instance next))
             ((etaf-animated-image--instance-loop instance)
              (etaf-animated-image--present instance 0))
             (t
              (setf (etaf-animated-image--instance-playing instance) nil
                    (etaf-animated-image--instance-ended instance) t)
              (etaf-animated-image--stop-clock instance)
              (when-let* ((cb (etaf-animated-image--instance-on-ended instance)))
                (when (functionp cb) (funcall cb))))))))))))

;;;; Per-buffer visibility hooks (scroll / window-config / buffer switch)

(defun etaf-animated-image--need-watchdog-p ()
  "Return non-nil when any displayed buffer has a sleeping playing animation."
  (catch 'need
    (maphash
     (lambda (buf insts)
       (when (and (buffer-live-p buf) (get-buffer-window buf t))
         (dolist (inst insts)
           (when (and (etaf-animated-image--instance-playing inst)
                      (null (etaf-animated-image--instance-clock-ref inst))
                      (null (etaf-animated-image--instance-stream-timer inst))
                      (null (etaf-animated-image--instance-gpu-timer inst)))
             (throw 'need t)))))
     etaf-animated-image--buffer-instances)
    nil))

(defun etaf-animated-image--watchdog-tick ()
  "Wake sleeping animations if programmatic `set-window-start' moved them in view."
  (let ((any-needed nil))
    (maphash
     (lambda (buf insts)
       (when-let* (((buffer-live-p buf))
                   (win (get-buffer-window buf t)))
         (let ((ws (window-start win))
               (prev (gethash buf etaf-animated-image--buffer-win-starts)))
           (unless (eql ws prev)
             (puthash buf ws etaf-animated-image--buffer-win-starts)
             (etaf-animated-image--refresh-buffer buf)))
         (dolist (inst insts)
           (when (and (etaf-animated-image--instance-playing inst)
                      (null (etaf-animated-image--instance-clock-ref inst))
                      (null (etaf-animated-image--instance-stream-timer inst))
                      (null (etaf-animated-image--instance-gpu-timer inst)))
             (setq any-needed t)))))
     etaf-animated-image--buffer-instances)
    (unless any-needed
      (when (timerp etaf-animated-image--watchdog-timer)
        (cancel-timer etaf-animated-image--watchdog-timer))
      (setq etaf-animated-image--watchdog-timer nil))))

(defun etaf-animated-image--sync-watchdog ()
  "Start or stop the 1.5s jump watchdog based on sleeping animations."
  (unless noninteractive
    (let ((need (etaf-animated-image--need-watchdog-p)))
      (cond
       ((and need (not (timerp etaf-animated-image--watchdog-timer)))
        (setq etaf-animated-image--watchdog-timer
              (run-at-time 1.5 1.5 #'etaf-animated-image--watchdog-tick)))
       ((and (not need) (timerp etaf-animated-image--watchdog-timer))
        (cancel-timer etaf-animated-image--watchdog-timer)
        (setq etaf-animated-image--watchdog-timer nil))))))

(defun etaf-animated-image--refresh-buffer (buf)
  "Reconcile clock, GPU overlay and lazy activation for every animation in BUF."
  (when (and buf (buffer-live-p buf))
    (when-let* ((win (get-buffer-window buf t)))
      (puthash buf (window-start win) etaf-animated-image--buffer-win-starts))
    (dolist (inst (copy-sequence (gethash buf etaf-animated-image--buffer-instances)))
      (when (eq (etaf-animated-image--buffer inst) buf)
        (cond
         ((etaf-animated-image--instance-gpu-ctx inst)
          (etaf-animated-image--gpu-sync inst))
         ((etaf-animated-image--visible-p inst)
          (unless (etaf-animated-image--instance-loaded-p inst)
            (etaf-animated-image--activate-source inst))
          (when (etaf-animated-image--instance-playing inst)
            (etaf-animated-image--ensure-clock inst)))
         (t
          (etaf-animated-image--stop-clock inst)
          (when-let* ((ctx (etaf-animated-image--instance-stream-ctx inst)))
            (etaf-animated-image--stream-stop-timer inst)
            (unless (etaf-animated-image--instance-stream-vis-paused inst)
              (setf (etaf-animated-image--instance-stream-vis-paused inst) t)
              (etaf-video-mpv--native-set-property ctx "pause" t)))))))
    (etaf-animated-image--sync-watchdog)))

(defun etaf-animated-image--on-post-command ()
  "Wake sleeping animations after cursor or programmatic scroll commands.
Avoids duplicating `gpu-sync' before redisplay, since `window-scroll-functions'
already synchronizes visible GPU rects during redisplay."
  (let* ((buf (current-buffer))
         (win (get-buffer-window buf t)))
    (when (and win (gethash buf etaf-animated-image--buffer-instances))
      (let ((ws (window-start win)))
        (unless (eql ws (gethash buf etaf-animated-image--buffer-win-starts))
          (puthash buf ws etaf-animated-image--buffer-win-starts)
          (etaf-animated-image--schedule-buffer-refresh buf 0.02))))))

(defun etaf-animated-image--schedule-buffer-refresh (buf delay)
  "Schedule one debounced visibility refresh for BUF after DELAY seconds."
  (when (and buf (buffer-live-p buf))
    (when-let* ((old (gethash buf etaf-animated-image--buffer-wake-timers)))
      (when (timerp old) (cancel-timer old)))
    (puthash buf
             (run-at-time
              delay nil
              (lambda (b)
                (remhash b etaf-animated-image--buffer-wake-timers)
                (etaf-animated-image--refresh-buffer b))
              buf)
             etaf-animated-image--buffer-wake-timers)))

(defun etaf-animated-image--on-window-scroll (win _start)
  "Sync GPU clip rects immediately and pause slice animations during scroll."
  (when (window-live-p win)
    (let* ((buf (window-buffer win))
           (insts (gethash buf etaf-animated-image--buffer-instances)))
      (when insts
        (puthash buf (window-start win) etaf-animated-image--buffer-win-starts)
        (puthash buf (+ (float-time) etaf-animated-image--scroll-pause-seconds)
                 etaf-animated-image--buffer-scroll-until)
        (let ((etaf-animated-image--gpu-in-sync t))
          (dolist (inst insts)
            (when (etaf-animated-image--instance-gpu-ctx inst)
              (etaf-animated-image--gpu-sync inst win))))
        (etaf-animated-image--schedule-buffer-refresh
         buf (+ etaf-animated-image--scroll-pause-seconds 0.02))))))

(defun etaf-animated-image--on-window-config (&rest _ignored)
  "Refresh animation visibility and GPU overlay positions on window changes."
  (etaf-animated-image--sync-all-gpu)
  (maphash (lambda (buf _insts)
             (when (buffer-live-p buf)
               (etaf-animated-image--schedule-buffer-refresh buf 0.02)))
           etaf-animated-image--buffer-instances))

(defun etaf-animated-image--on-runtime-flush (runtime)
  "Reconcile animation visibility after an external ETAF flush on RUNTIME."
  (unless etaf-animated-image--in-present
    (when-let* ((buf (and runtime (etaf-runtime-buffer runtime)))
                ((buffer-live-p buf))
                (insts (gethash buf etaf-animated-image--buffer-instances)))
      (dolist (inst insts)
        (when (etaf-animated-image--instance-gpu-ctx inst)
          (etaf-animated-image--gpu-sync inst)))
      (etaf-animated-image--schedule-buffer-refresh buf 0.02))))

(defun etaf-animated-image--register-buffer-hooks (instance)
  "Register INSTANCE in per-buffer visibility tracking hooks."
  (when-let* ((buf (etaf-animated-image--buffer instance)))
    (let ((existing (gethash buf etaf-animated-image--buffer-instances)))
      (unless (memq instance existing)
        (puthash buf (cons instance existing)
                 etaf-animated-image--buffer-instances)
        (when (and (null existing) (not noninteractive))
          (with-current-buffer buf
            (add-hook 'window-scroll-functions
                      #'etaf-animated-image--on-window-scroll nil t)
            (add-hook 'window-configuration-change-hook
                      #'etaf-animated-image--on-window-config nil t)
            (add-hook 'post-command-hook
                      #'etaf-animated-image--on-post-command nil t)))
        (when (and (not noninteractive)
                   (not etaf-animated-image--global-hook-active))
          (setq etaf-animated-image--global-hook-active t)
          (add-hook 'buffer-list-update-hook
                    #'etaf-animated-image--on-window-config)
          (add-hook 'window-size-change-functions
                    #'etaf-animated-image--on-window-config)
          (add-hook 'etaf-runtime-after-flush-functions
                    #'etaf-animated-image--on-runtime-flush)
          (add-hook 'etaf-overlay-sync-functions
                    #'etaf-animated-image--sync-all-gpu))))))

(defun etaf-animated-image--unregister-buffer-hooks (instance)
  "Remove INSTANCE from per-buffer visibility hooks and clean up if last."
  (let ((target-buf nil))
    (maphash (lambda (buf insts)
               (when (memq instance insts)
                 (setq target-buf buf)))
             etaf-animated-image--buffer-instances)
    (when target-buf
      (let ((rest (delq instance (gethash target-buf etaf-animated-image--buffer-instances))))
        (if rest
            (puthash target-buf rest etaf-animated-image--buffer-instances)
          (remhash target-buf etaf-animated-image--buffer-instances)
          (remhash target-buf etaf-animated-image--buffer-scroll-until)
          (remhash target-buf etaf-animated-image--buffer-win-starts)
          (when-let* ((tm (gethash target-buf etaf-animated-image--buffer-wake-timers)))
            (when (timerp tm) (cancel-timer tm))
            (remhash target-buf etaf-animated-image--buffer-wake-timers))
          (when (buffer-live-p target-buf)
            (with-current-buffer target-buf
              (remove-hook 'window-scroll-functions
                           #'etaf-animated-image--on-window-scroll t)
              (remove-hook 'window-configuration-change-hook
                           #'etaf-animated-image--on-window-config t)
              (remove-hook 'post-command-hook
                           #'etaf-animated-image--on-post-command t))))))
    (when (and etaf-animated-image--global-hook-active
               (zerop (hash-table-count etaf-animated-image--buffer-instances)))
      (setq etaf-animated-image--global-hook-active nil)
      (remove-hook 'buffer-list-update-hook
                   #'etaf-animated-image--on-window-config)
      (remove-hook 'window-size-change-functions
                   #'etaf-animated-image--on-window-config)
      (remove-hook 'etaf-runtime-after-flush-functions
                   #'etaf-animated-image--on-runtime-flush)
      (remove-hook 'etaf-overlay-sync-functions
                   #'etaf-animated-image--sync-all-gpu))
    (etaf-animated-image--sync-watchdog)))

;;;; Source loading & activation

(defun etaf-animated-image--probe-source (instance src)
  "Probe lightweight header metadata for SRC without reading huge files."
  (etaf-animated-image--cancel-disk-extract instance)
  (etaf-animated-image--gpu-destroy instance)
  (etaf-animated-image--stream-destroy instance)
  (etaf-animated-image--flush-all instance)
  (cl-incf (etaf-animated-image--instance-extract-token instance))
  (let* ((path (etaf-media--local-path src))
         (readable (and path (file-readable-p path) (not (file-directory-p path))))
         (probe (and readable (etaf-media-probe path)))
         (graphic (and readable (display-graphic-p (etaf-animated-image--frame instance))))
         (ext (and readable (etaf-media--source-extension path)))
         (img-type (cond
                    ((equal ext "gif") 'gif)
                    ((equal ext "webp") 'webp)
                    ((equal ext "png") 'png)
                    (t nil)))
         (count (or (plist-get probe :frame-count)
                    (if (plist-get probe :animated) 2 1))))
    (setf (etaf-animated-image--instance-path instance) (and readable path)
          (etaf-animated-image--instance-data instance) nil
          (etaf-animated-image--instance-img-type instance) img-type
          (etaf-animated-image--instance-graphic-p instance) (and graphic t)
          (etaf-animated-image--instance-frame-count instance) (max 1 count)
          (etaf-animated-image--instance-delays instance) (plist-get probe :delays)
          (etaf-animated-image--instance-width instance) (plist-get probe :width)
          (etaf-animated-image--instance-height instance) (plist-get probe :height)
          (etaf-animated-image--instance-has-alpha instance) (and (plist-get probe :has-alpha) t)
          (etaf-animated-image--instance-frame-index instance) 0
          (etaf-animated-image--instance-accum instance) 0.0
          (etaf-animated-image--instance-ended instance) nil
          (etaf-animated-image--instance-loaded-p instance) nil
          (etaf-animated-image--instance-frame-dir instance) nil
          (etaf-animated-image--instance-frame-ext instance) nil
          (etaf-animated-image--instance-frame-img-type instance) nil
          (etaf-animated-image--instance-frame-scale instance) 1.0
          (etaf-animated-image--instance-frame-padded-p instance) nil
          (etaf-animated-image--instance-frame-exact-size-p instance) nil
          (etaf-animated-image--instance-frame-cache instance) nil
          (etaf-animated-image--instance-host-synced instance) nil)))

(defun etaf-animated-image--activate-source (instance)
  "Activate decoding for INSTANCE once it is visible (or in batch mode)."
  (unless (etaf-animated-image--instance-loaded-p instance)
    (setf (etaf-animated-image--instance-loaded-p instance) t)
    (let* ((path (etaf-animated-image--instance-path instance))
           (graphic (etaf-animated-image--instance-graphic-p instance)))
      (when (and path (file-readable-p path) (not (file-directory-p path)))
        ;; Complete pure-Elisp GIF delay/count scan lazily for > 4 MB GIFs.
        (when (and (null (etaf-animated-image--instance-delays instance))
                   (equal (etaf-media--source-extension path) "gif"))
          (when-let* ((full (etaf-media--scan-gif-file path)))
            (when (plist-get full :frame-count)
              (setf (etaf-animated-image--instance-frame-count instance)
                    (max 1 (plist-get full :frame-count))))
            (when (plist-get full :delays)
              (setf (etaf-animated-image--instance-delays instance)
                    (plist-get full :delays)))
            (setf (etaf-animated-image--instance-has-alpha instance)
                  (and (plist-get full :has-alpha) t))))
        (when graphic
          (let ((type (etaf-animated-image--instance-img-type instance)))
            (unless (and type (image-type-available-p type))
              (setq type (condition-case nil (image-type path nil nil) (error nil)))
              (setf (etaf-animated-image--instance-img-type instance) type))
            ;; Resolve frame count for animated WebP/APNG when header lacked it.
            (when (and (null (etaf-animated-image--instance-delays instance))
                       type (image-type-available-p type)
                       (fboundp 'image-multi-frame-p))
              (when-let* ((mf (condition-case nil
                                  (image-multi-frame-p (create-image path type nil))
                                (error nil))))
                (when (and (consp mf) (integerp (car mf)) (> (car mf) 1))
                  (setf (etaf-animated-image--instance-frame-count instance) (car mf))
                  (when (and (numberp (cdr mf)) (> (cdr mf) 0))
                    (setf (etaf-animated-image--instance-delays instance)
                          (make-vector (car mf) (float (cdr mf)))))))))
          (let ((count (etaf-animated-image--instance-frame-count instance)))
            (cond
             ;; Tier 0: Native GPU overlay (zero disk cache, Retina crisp, <5% CPU).
             ((and (etaf-animated-image--gpu-supported-p instance)
                   (etaf-animated-image--gpu-start instance))
              t)
             ;; Tier 2: Ultra-long opaque animation -> 12-slot libmpv streaming ring.
             ((and (etaf-animated-image--stream-supported-p instance)
                   (etaf-animated-image--stream-start instance))
              (etaf-animated-image--present instance 0 t)
              t)
             ;; Tier 1: Interactive graphical multi-frame with ffmpeg -> pre-scaled cache.
             ((and (not noninteractive) (> count 1) (etaf-animated-image--ffmpeg-program))
              (etaf-animated-image--present instance 0 t)
              (etaf-animated-image--start-disk-extract instance))
             ;; Tier 3: Fallback (no ffmpeg or single frame or batch tests).
             (t
              (when (<= count etaf-animated-image--cache-max-frames)
                (setf (etaf-animated-image--instance-frame-cache instance)
                      (make-vector (max 1 count) nil)))
              (etaf-animated-image--present instance 0 t)))))))))

;;;; Component lifecycle

(defun etaf-animated-image--mount (instance autoplay on-ended)
  "Mount INSTANCE, probe header, activate if visible and attach hooks."
  (let* ((handle (etaf-animated-image--instance-handle instance))
         (existing (gethash handle etaf-animated-image--instances)))
    (when (and existing (not (eq existing instance)))
      (user-error "An etaf-animated-image is already mounted for handle %S" handle))
    (puthash handle instance etaf-animated-image--instances))
  (let* ((inputs (etaf-animated-image--read-inputs instance))
         (want-play (if (eq autoplay :default)
                        (and etaf-media-autoplay-animations t)
                      (and autoplay t))))
    (setf (etaf-animated-image--instance-runtime instance) (etaf-current-runtime)
          (etaf-animated-image--instance-applied instance) inputs
          (etaf-animated-image--instance-loop instance) (plist-get inputs :loop)
          (etaf-animated-image--instance-speed instance) (plist-get inputs :speed)
          (etaf-animated-image--instance-on-ended instance) on-ended)
    (etaf-animated-image--probe-source instance (plist-get inputs :src))
    (setf (etaf-animated-image--instance-playing instance)
          (and want-play
               (> (etaf-animated-image--instance-frame-count instance) 1)))
    (etaf-animated-image--register-buffer-hooks instance)
    (cond
     ((or noninteractive
          (not (etaf-animated-image--instance-graphic-p instance)))
      (etaf-animated-image--activate-source instance)
      (etaf-animated-image--ensure-clock instance))
     (t
      ;; Publish lightweight owner-tagged placeholder so visibility checks
      ;; work immediately, then activate synchronously if already visible,
      ;; or defer until window/scroll hooks reveal this canvas.
      (etaf-animated-image--gpu-set-placeholder instance)
      (if (etaf-animated-image--visible-p instance)
          (progn
            (etaf-animated-image--activate-source instance)
            (etaf-animated-image--ensure-clock instance))
        ;; Buffer may be displayed right after `etaf-mount' finishes: schedule
        ;; one immediate visibility check on the next event-loop turn.
        (when-let* ((buf (etaf-animated-image--buffer instance)))
          (etaf-animated-image--schedule-buffer-refresh buf 0.0)))))))

(defun etaf-animated-image--unmount (instance)
  "Stop clock/stream/GPU, flush cached frame descriptors and unregister INSTANCE."
  (cl-incf (etaf-animated-image--instance-extract-token instance))
  (etaf-animated-image--cancel-disk-extract instance)
  (etaf-animated-image--stop-clock instance)
  (etaf-animated-image--gpu-destroy instance)
  (etaf-animated-image--stream-destroy instance)
  (etaf-animated-image--unregister-buffer-hooks instance)
  (etaf-animated-image--flush-all instance)
  (setf (etaf-animated-image--instance-playing instance) nil
        (etaf-animated-image--instance-loaded-p instance) nil
        (etaf-animated-image--instance-data instance) nil
        (etaf-animated-image--instance-host-synced instance) nil
        (etaf-animated-image--instance-runtime instance) nil)
  (let ((handle (etaf-animated-image--instance-handle instance)))
    (when (eq (gethash handle etaf-animated-image--instances) instance)
      (remhash handle etaf-animated-image--instances))))

(defun etaf-animated-image--apply (instance inputs)
  "Apply updated INPUTS to mounted INSTANCE."
  (let ((old (etaf-animated-image--instance-applied instance)))
    (when (and old (not (equal old inputs)))
      (let ((src-changed (not (equal (plist-get old :src) (plist-get inputs :src))))
            (rows-changed (not (equal (plist-get old :rows) (plist-get inputs :rows))))
            (bg-changed (not (equal (plist-get old :background) (plist-get inputs :background))))
            (geom-changed (or (not (equal (plist-get old :columns) (plist-get inputs :columns)))
                              (not (equal (plist-get old :rows) (plist-get inputs :rows)))
                              (not (equal (plist-get old :background) (plist-get inputs :background)))
                              (not (equal (plist-get old :inset) (plist-get inputs :inset)))))
            (loop-changed (not (equal (plist-get old :loop) (plist-get inputs :loop))))
            (speed-changed (not (equal (plist-get old :speed) (plist-get inputs :speed)))))
        (setf (etaf-animated-image--instance-applied instance) inputs
              (etaf-animated-image--instance-loop instance) (plist-get inputs :loop)
              (etaf-animated-image--instance-speed instance) (plist-get inputs :speed))
        (when-let* ((ctx (or (etaf-animated-image--instance-gpu-ctx instance)
                             (etaf-animated-image--instance-stream-ctx instance))))
          (when loop-changed
            (etaf-video-mpv--native-set-property
             ctx "loop-file" (if (plist-get inputs :loop) "inf" "no")))
          (when speed-changed
            (etaf-video-mpv--native-set-property
             ctx "speed" (max 0.05 (float (or (plist-get inputs :speed) 1))))))
        (cond
         (src-changed
          (etaf-animated-image--stop-clock instance)
          (etaf-animated-image--probe-source instance (plist-get inputs :src))
          (if (or noninteractive (etaf-animated-image--visible-p instance))
              (progn
                (etaf-animated-image--activate-source instance)
                (when (and (etaf-animated-image--instance-playing instance)
                           (> (etaf-animated-image--instance-frame-count instance) 1))
                  (etaf-animated-image--ensure-clock instance)))
            (etaf-animated-image--gpu-set-placeholder instance)))
         (geom-changed
          (if-let* ((gpu-ctx (etaf-animated-image--instance-gpu-ctx instance))
                    (gpu (etaf-animated-image--instance-gpu-handle instance)))
              (progn
                (when bg-changed
                  (let ((frame (etaf-animated-image--frame instance)))
                    (when-let* ((hex (etaf-animated-image--normalize-hex
                                      (or (plist-get inputs :background)
                                          (and frame (frame-live-p frame)
                                               (face-background 'default frame t))))))
                      (etaf-video-mpv--native-set-property gpu-ctx "background-color" hex)
                      (etaf-video-mpv--gpu-set-background gpu hex)
                      (etaf-video-mpv--gpu-redraw gpu))))
                (when rows-changed
                  (etaf-animated-image--gpu-set-placeholder instance)
                  (setf (etaf-animated-image--instance-span-rev instance) nil))
                (etaf-animated-image--gpu-sync instance))
            (etaf-animated-image--flush-all instance)
            (setf (etaf-animated-image--instance-frame-dir instance) nil
                  (etaf-animated-image--instance-frame-cache instance) nil
                  (etaf-animated-image--instance-host-synced instance) nil)
            (when (etaf-animated-image--instance-loaded-p instance)
              (cond
               ((etaf-animated-image--instance-stream-ctx instance)
                (etaf-animated-image--stream-start instance))
               ((and (not noninteractive)
                     (> (etaf-animated-image--instance-frame-count instance) 1)
                     (etaf-animated-image--ffmpeg-program))
                (etaf-animated-image--present
                 instance (etaf-animated-image--instance-frame-index instance) t)
                (etaf-animated-image--start-disk-extract instance))
               (t
                (when (<= (etaf-animated-image--instance-frame-count instance)
                          etaf-animated-image--cache-max-frames)
                  (setf (etaf-animated-image--instance-frame-cache instance)
                        (make-vector (max 1 (etaf-animated-image--instance-frame-count instance)) nil)))
                (etaf-animated-image--present
                 instance (etaf-animated-image--instance-frame-index instance) t)))))))))))

(defun etaf-animated-image--view-content (instance)
  "Return INSTANCE's current retained canvas text."
  (or (car (etaf-animated-image--instance-cell instance)) " "))

(etaf-define-component etaf-animated-image
    (&key src (columns 48) (rows 14) (autoplay :default) (loop t) (speed 1)
          handle background inset on-ended)
  "Render a lightweight multi-frame GIF or animated WebP in COLUMNS by ROWS.

SRC is a local image path (or `file://' URI).  AUTOPLAY defaults to
`:default' (follows `etaf-media-autoplay-animations'); pass t or nil to
override per instance.  LOOP defaults to t and SPEED defaults to 1 (both
also accept reactive refs or computeds).  HANDLE is an optional symbol
registered while mounted for the `etaf-animated-image-*' control functions.
INSET is nil (default) or a `(TOP . BOTTOM)' cons of non-negative pixel
insets left open at the first and last rows (matching the Ebox `image' Host)
so surrounding native box borders stay crisp.
ON-ENDED is an optional zero-argument callback invoked once when a
non-looping animation reaches its final frame.

On graphical frames each frame renders through ETAF's retained Host update
boundary with event-driven visibility gating (0 Hz when off screen or
occluded), scroll-burst pausing, and pre-scaled async frame caching.  On
non-graphical frames it renders static frame 0 through the image Host."
  :validate
  (progn
    (etaf-check-prop :columns columns
                     (and (integerp columns) (> columns 0))
                     "a positive integer")
    (etaf-check-prop :rows rows
                     (and (integerp rows) (> rows 0))
                     "a positive integer")
    (etaf-check-prop :speed speed
                     (or (etaf-ref-p speed) (etaf-computed-p speed)
                         (and (numberp speed) (> speed 0)))
                     "a positive number, or a reactive source")
    (etaf-check-prop :handle handle
                     (or (null handle) (symbolp handle))
                     "nil or a symbol")
    (etaf-check-prop :inset inset
                     (or (null inset)
                         (and (consp inset)
                              (integerp (car inset)) (>= (car inset) 0)
                              (integerp (cdr inset)) (>= (cdr inset) 0)))
                     "nil or (TOP . BOTTOM) of non-negative integers")
    (etaf-check-prop :on-ended on-ended
                     (or (null on-ended) (functionp on-ended))
                     "nil or a function"))
  :bindings
  ((src-input (etaf-prop 'src))
   (columns-input (etaf-prop 'columns))
   (rows-input (etaf-prop 'rows))
   (loop-input (etaf-prop 'loop))
   (speed-input (etaf-prop 'speed))
   (bg-input (etaf-prop 'background))
   (inset-input (etaf-prop 'inset))
   (content-ref (etaf-local-ref 'anim-content))
   (content-id (etaf-animated-image--next-id))
   (instance (etaf-animated-image--instance--make
              :handle (or handle (make-symbol "etaf-animated-image"))
              :ref content-ref
              :cell (cons " " nil)
              :frame-count 1
              :frame-index 0
              :accum 0.0
              :extract-token 0
              :sources (list :src src-input :columns columns-input
                             :rows rows-input :loop loop-input
                             :speed speed-input :background bg-input
                             :inset inset-input))))
  :setup
  (progn
    (etaf-on-mounted
     (lambda () (etaf-animated-image--mount instance autoplay on-ended)))
    (etaf-on-unmounted
     (lambda () (etaf-animated-image--unmount instance)))
    (etaf-watch-effect
     (lambda ()
       (etaf-animated-image--apply instance (etaf-animated-image--read-inputs instance))
       nil)
     :name 'etaf-animated-image-inputs))
  :view
  (box :width (list 'ch columns)
       :height (list 'lh rows)
       :wrap-mode 'none
       :overflow 'hidden
    (text :if (display-graphic-p)
          :ref content-ref :id content-id
          (expr (etaf-animated-image--view-content instance)))
    (image :if (not (display-graphic-p))
           :src (or (etaf-media--local-path src) src)
           :columns columns :rows rows :adapter 'auto)))

;;;; Public playback controls

;;;###autoload
(defun etaf-animated-image-play (handle)
  "Start or resume the mounted `etaf-animated-image' identified by HANDLE."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (unless (etaf-animated-image--instance-loaded-p instance)
      (etaf-animated-image--activate-source instance))
    (when (etaf-animated-image--instance-ended instance)
      (setf (etaf-animated-image--instance-ended instance) nil
            (etaf-animated-image--instance-accum instance) 0.0)
      (if-let* ((ctx (or (etaf-animated-image--instance-gpu-ctx instance)
                         (etaf-animated-image--instance-stream-ctx instance))))
          (etaf-video-mpv--native-command ctx '("seek" "0" "absolute"))
        (etaf-animated-image--present instance 0)))
    (when (> (etaf-animated-image--instance-frame-count instance) 1)
      (setf (etaf-animated-image--instance-playing instance) t)
      (cond
       ((etaf-animated-image--instance-gpu-ctx instance)
        (let ((ctx (etaf-animated-image--instance-gpu-ctx instance)))
          (setf (etaf-animated-image--instance-gpu-paused-for-vis instance) nil)
          (etaf-video-mpv--native-set-property ctx "pause" nil)
          (etaf-animated-image--gpu-sync instance)))
       ((etaf-animated-image--instance-stream-ctx instance)
        (let ((ctx (etaf-animated-image--instance-stream-ctx instance)))
          (setf (etaf-animated-image--instance-stream-vis-paused instance) nil)
          (etaf-video-mpv--native-set-property ctx "pause" nil)
          (etaf-animated-image--ensure-clock instance)))
       (t
        (etaf-animated-image--ensure-clock instance))))
    t))

;;;###autoload
(defun etaf-animated-image-pause (handle)
  "Pause the mounted `etaf-animated-image' identified by HANDLE."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (setf (etaf-animated-image--instance-playing instance) nil)
    (etaf-animated-image--stop-clock instance)
    (etaf-animated-image--stream-stop-timer instance)
    (etaf-animated-image--gpu-stop-timer instance)
    (if-let* ((ctx (or (etaf-animated-image--instance-gpu-ctx instance)
                       (etaf-animated-image--instance-stream-ctx instance))))
        (etaf-video-mpv--native-set-property ctx "pause" t)
      (when (and (etaf-animated-image--instance-loaded-p instance)
                 (etaf-animated-image--instance-graphic-p instance))
        (etaf-animated-image--present
         instance (etaf-animated-image--instance-frame-index instance) t)))
    t))

;;;###autoload
(defun etaf-animated-image-toggle (handle)
  "Toggle playback of the mounted `etaf-animated-image' identified by HANDLE."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (if (etaf-animated-image--instance-playing instance)
        (etaf-animated-image-pause handle)
      (etaf-animated-image-play handle))))

;;;###autoload
(defun etaf-animated-image-step (handle)
  "Pause the mounted `etaf-animated-image' HANDLE and advance one frame."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (unless (etaf-animated-image--instance-loaded-p instance)
      (etaf-animated-image--activate-source instance))
    (let* ((count (max 1 (etaf-animated-image--instance-frame-count instance)))
           (cur (if (etaf-animated-image--instance-gpu-ctx instance)
                    (etaf-animated-image--gpu-read-frame instance)
                  (etaf-animated-image--instance-frame-index instance)))
           (next (mod (1+ cur) count)))
      (etaf-animated-image-pause handle)
      (setf (etaf-animated-image--instance-ended instance) nil
            (etaf-animated-image--instance-accum instance) 0.0
            (etaf-animated-image--instance-frame-index instance) next)
      (cond
       ((etaf-animated-image--instance-gpu-ctx instance)
        (let ((ctx (etaf-animated-image--instance-gpu-ctx instance))
              (gpu (etaf-animated-image--instance-gpu-handle instance)))
          (etaf-video-mpv--native-command ctx '("frame-step"))
          (etaf-video-mpv--gpu-redraw gpu)))
       ((etaf-animated-image--instance-stream-ctx instance)
        (let ((ctx (etaf-animated-image--instance-stream-ctx instance)))
          (etaf-video-mpv--native-command ctx '("frame-step"))
          (setf (etaf-animated-image--instance-stream-timer instance)
                (run-at-time 0.04 nil #'etaf-animated-image--stream-tick instance))))
       (t
        (etaf-animated-image--present instance next t)))
      t)))

;;;###autoload
(defun etaf-animated-image-step-back (handle)
  "Pause the mounted `etaf-animated-image' HANDLE and step back one frame."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (unless (etaf-animated-image--instance-loaded-p instance)
      (etaf-animated-image--activate-source instance))
    (let* ((count (max 1 (etaf-animated-image--instance-frame-count instance)))
           (cur (if (etaf-animated-image--instance-gpu-ctx instance)
                    (etaf-animated-image--gpu-read-frame instance)
                  (etaf-animated-image--instance-frame-index instance)))
           (prev (mod (1- cur) count)))
      (etaf-animated-image-pause handle)
      (setf (etaf-animated-image--instance-ended instance) nil
            (etaf-animated-image--instance-accum instance) 0.0
            (etaf-animated-image--instance-frame-index instance) prev)
      (cond
       ((etaf-animated-image--instance-gpu-ctx instance)
        (let ((ctx (etaf-animated-image--instance-gpu-ctx instance))
              (gpu (etaf-animated-image--instance-gpu-handle instance)))
          (etaf-video-mpv--native-command ctx '("frame-back-step"))
          (etaf-video-mpv--gpu-redraw gpu)))
       ((etaf-animated-image--instance-stream-ctx instance)
        (let ((ctx (etaf-animated-image--instance-stream-ctx instance)))
          (etaf-video-mpv--native-command ctx '("frame-back-step"))
          (setf (etaf-animated-image--instance-stream-timer instance)
                (run-at-time 0.04 nil #'etaf-animated-image--stream-tick instance))))
       (t
        (etaf-animated-image--present instance prev t)))
      t)))

(defun etaf-animated-image--backend (instance)
  "Return active rendering backend symbol for INSTANCE."
  (cond
   ((etaf-animated-image--instance-gpu-ctx instance) 'gpu)
   ((etaf-animated-image--instance-stream-ctx instance) 'stream)
   ((etaf-animated-image--instance-frame-dir instance) 'disk-cache)
   ((etaf-animated-image--instance-graphic-p instance) 'image)
   (t 'tty)))

;;;###autoload
(defun etaf-animated-image-state (handle)
  "Return the mounted `etaf-animated-image' HANDLE state as a detached plist.
Keys are `:handle', `:backend', `:playing', `:frame', `:frame-count', `:loop',
`:speed', `:width', `:height' and `:ended'."
  (let* ((instance (etaf-animated-image--instance-for handle))
         (frame-idx (if (etaf-animated-image--instance-gpu-ctx instance)
                        (etaf-animated-image--gpu-read-frame instance)
                      (etaf-animated-image--instance-frame-index instance))))
    (setf (etaf-animated-image--instance-frame-index instance) frame-idx)
    (list :handle handle
          :backend (etaf-animated-image--backend instance)
          :playing (and (etaf-animated-image--instance-playing instance) t)
          :frame frame-idx
          :frame-count (etaf-animated-image--instance-frame-count instance)
          :loop (and (etaf-animated-image--instance-loop instance) t)
          :speed (etaf-animated-image--instance-speed instance)
          :width (etaf-animated-image--instance-width instance)
          :height (etaf-animated-image--instance-height instance)
          :ended (and (etaf-animated-image--instance-ended instance) t))))

(setq etaf-animated-image--ensure-clock-fn #'etaf-animated-image--ensure-clock
      etaf-animated-image--sync-watchdog-fn #'etaf-animated-image--sync-watchdog)

(provide 'etaf-media-animation)
;;; etaf-media-animation.el ends here
