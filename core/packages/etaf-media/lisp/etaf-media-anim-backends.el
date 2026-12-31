;;; etaf-media-anim-backends.el --- Disk, GPU and streaming backends for animations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Tier 0 (native GPU surface via `egfx'+`libmpv'), Tier 1 (bounded LRU disk
;; PNG frame extraction via `ffmpeg'), and Tier 2 (12-slot `libmpv' TIFF ring)
;; backends for `etaf-animated-image'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf)
(require 'etaf-media-mpv)
(require 'etaf-media-anim-decode)

(declare-function etaf-video-mpv--native-create "etaf-video-mpv" (&optional options))
(declare-function etaf-video-mpv--native-destroy "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-command "etaf-video-mpv" (handle args))
(declare-function etaf-video-mpv--native-set-property "etaf-video-mpv" (handle name value))
(declare-function etaf-video-mpv--native-get-property "etaf-video-mpv" (handle name &optional type))
(declare-function etaf-video-mpv--native-poll-events "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-async-start "etaf-video-mpv" (handle prefix width height &optional max-fps))
(declare-function etaf-video-mpv--native-async-take "etaf-video-mpv" (handle))
(declare-function etaf-gpu-info "etaf" (&optional buffer))
(defvar etaf-video-render-backend)

;;;; Tier 1: HiDPI async ffmpeg PNG disk cache

(defun etaf-animated-image--plan-disk-extract (instance path)
  "Compute extraction plan plist (:dir :vf :scale :padded-p :exact-size-p)."
  (let* ((geom (etaf-animated-image--geometry instance))
         (frame (plist-get geom :frame))
         (w (plist-get geom :w))
         (h (plist-get geom :h))
         (full-h (plist-get geom :full-h))
         (top (plist-get geom :top))
         (bottom (plist-get geom :bottom))
         (padded-p (or (> top 0) (> bottom 0)))
         (dpr (etaf-animated-image--frame-dpr frame))
         (phys-w (max 1 (round (* w dpr))))
         (phys-h (max 1 (round (* h dpr))))
         (phys-full-h (max 1 (round (* full-h dpr))))
         (phys-top (round (* top dpr)))
         (src-w (etaf-animated-image--instance-width instance))
         (src-h (etaf-animated-image--instance-height instance))
         (known-src (and (integerp src-w) (> src-w 0) (integerp src-h) (> src-h 0)))
         (attrs (file-attributes path))
         (true (condition-case _err (file-truename path) (file-error path)))
         (fsize (and attrs (file-attribute-size attrs)))
         (fmtime (and attrs (file-attribute-modification-time attrs)))
         (scale 1.0) (exact-size-p nil) (vf nil) (key-str nil))
    (cond
     ((or (not known-src) (and (>= src-w phys-w) (>= src-h phys-h)))
      (let* ((inv-dpr (/ 1.0 dpr))
             (target-h (if padded-p phys-full-h phys-h))
             (logical-h (if padded-p full-h h)))
        (setq scale inv-dpr
              exact-size-p (and (= (round (* phys-w inv-dpr)) w)
                                (= (round (* target-h inv-dpr)) logical-h))
              vf (if padded-p
                     (format "scale=%d:%d:flags=lanczos,format=rgba,pad=%d:%d:0:%d:color=black@0.0"
                             phys-w phys-h phys-w phys-full-h phys-top)
                   (format "scale=%d:%d:flags=lanczos" phys-w phys-h))
              key-str (format "v4:scaled:%s:%S:%S:%dx%d:%dx%d:%d:%s"
                              true fsize fmtime phys-w phys-h phys-w phys-full-h
                              phys-top (if padded-p "pad" "raw")))))
     ((and (<= src-w phys-w) (<= src-h phys-h))
      (if padded-p
          (let* ((pad-top (round (* top (/ (float src-h) (max 1 h)))))
                 (pad-bot (round (* bottom (/ (float src-h) (max 1 h)))))
                 (out-full-h (+ src-h pad-top pad-bot)))
            (setq vf (format "format=rgba,pad=%d:%d:0:%d:color=black@0.0"
                             src-w out-full-h pad-top)
                  key-str (format "v4:native-pad:%s:%S:%S:%dx%d:%d"
                                  true fsize fmtime src-w out-full-h pad-top)))
        (setq key-str (format "v4:native:%s:%S:%S" true fsize fmtime))))
     (t
      (let* ((fit-ratio (min (/ (float phys-w) src-w) (/ (float phys-h) src-h)))
             (out-w (max 1 (round (* src-w fit-ratio))))
             (out-h (max 1 (round (* src-h fit-ratio)))))
        (if padded-p
            (let* ((pad-top (round (* top (/ (float out-h) (max 1 h)))))
                   (pad-bot (round (* bottom (/ (float out-h) (max 1 h)))))
                   (out-full-h (+ out-h pad-top pad-bot)))
              (setq vf (format "scale=%d:%d:flags=lanczos,format=rgba,pad=%d:%d:0:%d:color=black@0.0"
                               out-w out-h out-w out-full-h pad-top)
                    key-str (format "v4:fit-pad:%s:%S:%S:%dx%d:%dx%d:%d"
                                    true fsize fmtime out-w out-h out-w out-full-h pad-top)))
          (setq vf (format "scale=%d:%d:flags=lanczos" out-w out-h)
                key-str (format "v4:fit:%s:%S:%S:%dx%d"
                                true fsize fmtime out-w out-h))))))
    (list :dir (expand-file-name (sha1 key-str) (etaf-animated-image--cache-root))
          :vf vf :scale scale :padded-p padded-p :exact-size-p exact-size-p)))

(defun etaf-animated-image--apply-disk-frames (instance token plan ready-count)
  "Install extracted disk frames from PLAN onto INSTANCE when TOKEN matches."
  (when (and (eql token (etaf-animated-image--instance-extract-token instance))
             (etaf-animated-image--buffer instance))
    (etaf-animated-image--flush-all instance)
    (setf (etaf-animated-image--instance-frame-dir instance) (plist-get plan :dir)
          (etaf-animated-image--instance-frame-ext instance) "png"
          (etaf-animated-image--instance-frame-img-type instance) 'png
          (etaf-animated-image--instance-frame-scale instance) (plist-get plan :scale)
          (etaf-animated-image--instance-frame-padded-p instance) (plist-get plan :padded-p)
          (etaf-animated-image--instance-frame-exact-size-p instance)
          (plist-get plan :exact-size-p)
          (etaf-animated-image--instance-frame-count instance) (max 1 ready-count)
          (etaf-animated-image--instance-frame-cache instance)
          (when (<= ready-count etaf-animated-image--cache-max-frames)
            (make-vector (max 1 ready-count) nil))
          (etaf-animated-image--instance-data instance) nil)
    (let ((cur (min (etaf-animated-image--instance-frame-index instance)
                    (max 0 (1- ready-count)))))
      (etaf-animated-image--present instance cur t))
    (when (and (etaf-animated-image--instance-playing instance)
               (> ready-count 1)
               (etaf-animated-image--visible-p instance))
      (funcall etaf-animated-image--ensure-clock-fn instance))))

(defun etaf-animated-image--finish-disk-extract (proc dir tmp-dir)
  "Finalize async ffmpeg extraction PROC from TMP-DIR into DIR."
  (remhash dir etaf-animated-image--extract-procs)
  (let ((waiters (gethash dir etaf-animated-image--extract-pending))
        (n 0))
    (remhash dir etaf-animated-image--extract-pending)
    (dolist (w waiters)
      (when (and (consp w) (etaf-animated-image--instance-p (car w))
                 (equal (etaf-animated-image--instance-extract-dir (car w)) dir))
        (setf (etaf-animated-image--instance-extract-dir (car w)) nil)))
    (when (and (eq (process-status proc) 'exit)
               (zerop (process-exit-status proc))
               (file-directory-p tmp-dir))
      (setq n (length (directory-files tmp-dir nil "\\`f[0-9]+\\.png\\'")))
      (when (> n 0)
        (condition-case _err
            (progn
              (when (file-directory-p dir) (delete-directory dir t))
              (rename-file tmp-dir dir t)
              (when (file-directory-p dir)
                (write-region (format "%d\n" n) nil
                              (expand-file-name ".ready" dir) nil 'silent)))
          (file-error nil))))
    (when (file-directory-p tmp-dir)
      (condition-case _err (delete-directory tmp-dir t) (file-error nil)))
    (when (> n 0)
      (dolist (w (nreverse waiters))
        (when (functionp (cdr w)) (funcall (cdr w) n)))))
  (etaf-animated-image--pump-extract-queue))

(defun etaf-animated-image--launch-extract-job (job)
  "Start ffmpeg process for queued extraction JOB."
  (let* ((dir (plist-get job :dir))
         (vf (plist-get job :vf))
         (ffmpeg (plist-get job :ffmpeg))
         (path (plist-get job :path))
         (token (plist-get job :token))
         (root (etaf-animated-image--cache-root))
         (tmp-dir (concat dir ".part-" (number-to-string (emacs-pid))
                          "-" (number-to-string token))))
    (unless (file-directory-p root)
      (condition-case _err (make-directory root t) (file-error nil)))
    (etaf-animated-image--prune-disk-cache)
    (when (file-directory-p tmp-dir)
      (condition-case _err (delete-directory tmp-dir t) (file-error nil)))
    (condition-case _err (make-directory tmp-dir t) (file-error nil))
    (if (not (file-directory-p tmp-dir))
        (remhash dir etaf-animated-image--extract-pending)
      (let* ((pattern (expand-file-name "f%05d.png" tmp-dir))
             (cmd (append (list ffmpeg "-y" "-hide_banner" "-loglevel" "error"
                                "-i" path "-fps_mode" "passthrough")
                          (when vf (list "-vf" vf))
                          (list "-compression_level" "1" pattern))))
        (condition-case _err
            (let ((proc (etaf-process-make
                         :name "etaf-anim-decode" :command cmd
                         :buffer nil :coding 'no-conversion
                         :connection-type 'pipe :noquery t
                         :sentinel (lambda (p _ev)
                                     (when (memq (process-status p) '(exit signal))
                                       (etaf-animated-image--finish-disk-extract
                                        p dir tmp-dir))))))
              (puthash dir (cons proc tmp-dir) etaf-animated-image--extract-procs))
          (file-error
           (remhash dir etaf-animated-image--extract-pending)
           (when (file-directory-p tmp-dir)
             (condition-case _e2 (delete-directory tmp-dir t) (file-error nil)))))))))

(defun etaf-animated-image--pump-extract-queue ()
  "Launch queued ffmpeg extractions up to the concurrency cap."
  (while (and etaf-animated-image--extract-queue
              (< (hash-table-count etaf-animated-image--extract-procs)
                 etaf-animated-image--extract-max-concurrent))
    (let* ((job (pop etaf-animated-image--extract-queue))
           (dir (plist-get job :dir)))
      (when (and (gethash dir etaf-animated-image--extract-pending)
                 (not (gethash dir etaf-animated-image--extract-procs)))
        (etaf-animated-image--launch-extract-job job)))))

(defun etaf-animated-image--cancel-disk-extract (instance)
  "Detach INSTANCE from in-flight disk extraction; kill ffmpeg if unawaited."
  (when-let* ((dir (etaf-animated-image--instance-extract-dir instance)))
    (setf (etaf-animated-image--instance-extract-dir instance) nil)
    (let ((rest (cl-remove-if (lambda (w) (eq (car w) instance))
                              (gethash dir etaf-animated-image--extract-pending))))
      (if rest
          (puthash dir rest etaf-animated-image--extract-pending)
        (remhash dir etaf-animated-image--extract-pending)
        (setq etaf-animated-image--extract-queue
              (cl-remove-if (lambda (job) (equal (plist-get job :dir) dir))
                            etaf-animated-image--extract-queue))
        (when-let* ((entry (gethash dir etaf-animated-image--extract-procs)))
          (let ((proc (car entry)))
            (when (process-live-p proc)
              (delete-process proc))))))))

(defun etaf-animated-image--spawn-disk-extract (instance ffmpeg path plan token apply-ready)
  "Launch, queue, or join an async ffmpeg PNG extraction for INSTANCE."
  (etaf-animated-image--cancel-disk-extract instance)
  (let* ((dir (plist-get plan :dir))
         (existing (gethash dir etaf-animated-image--extract-pending)))
    (setf (etaf-animated-image--instance-extract-dir instance) dir)
    (if existing
        (puthash dir (cons (cons instance apply-ready) existing)
                 etaf-animated-image--extract-pending)
      (puthash dir (list (cons instance apply-ready))
               etaf-animated-image--extract-pending)
      (setq etaf-animated-image--extract-queue
            (nconc etaf-animated-image--extract-queue
                   (list (list :ffmpeg ffmpeg :path path
                               :vf (plist-get plan :vf)
                               :token token :dir dir))))
      (etaf-animated-image--pump-extract-queue))))

(defun etaf-animated-image--start-disk-extract (instance)
  "Ensure HiDPI-sharp PNG frames exist on disk for INSTANCE asynchronously."
  (let* ((path (etaf-animated-image--instance-path instance))
         (ffmpeg (etaf-animated-image--ffmpeg-program)))
    (when (and path ffmpeg (not noninteractive)
               (etaf-animated-image--instance-graphic-p instance))
      (let* ((plan (etaf-animated-image--plan-disk-extract instance path))
             (dir (plist-get plan :dir))
             (token (cl-incf (etaf-animated-image--instance-extract-token instance)))
             (apply-ready
              (lambda (ready-count)
                (etaf-animated-image--apply-disk-frames
                 instance token plan ready-count))))
        (if-let* ((cached-count (etaf-animated-image--read-ready-count dir)))
            (funcall apply-ready cached-count)
          (etaf-animated-image--spawn-disk-extract
           instance ffmpeg path plan token apply-ready))))))

;;;; Tier 0: Hardware-accelerated native GPU surface

(defun etaf-animated-image--gpu-active-count (&optional exclude)
  "Return count of mounted GPU animations, excluding EXCLUDE if non-nil."
  (let ((n 0))
    (maphash (lambda (_k inst)
               (when (and (not (eq inst exclude))
                          (etaf-animated-image--instance-gpu-ctx inst))
                 (setq n (1+ n))))
             etaf-animated-image--instances)
    n))

(defun etaf-animated-image--gpu-supported-p (instance)
  "Return non-nil when INSTANCE should render on the native GPU overlay layer."
  (let* ((backend (and (boundp 'etaf-video-render-backend)
                       etaf-video-render-backend))
         (count (or (etaf-animated-image--instance-frame-count instance) 1))
         (src-w (or (etaf-animated-image--instance-width instance) 0))
         (src-h (or (etaf-animated-image--instance-height instance) 0))
         (geom (etaf-animated-image--geometry instance))
         (disp-w (or (plist-get geom :w) 0))
         (disp-h (or (plist-get geom :h) 0))
         (area (max (* src-w src-h) (* disp-w disp-h)))
         (frame (plist-get geom :frame))
         (is-child (and frame (frame-live-p frame) (frame-parent frame) t)))
    (and (not noninteractive)
         (memq backend '(auto gpu nil))
         (etaf-animated-image--instance-graphic-p instance)
         (> count 1)
         (not (etaf-animated-image--instance-has-alpha instance))
         (etaf-video-mpv--gpu-available-p)
         (if is-child
             t
           (and (etaf-video-mpv--gpu-clipping-available-p)
                (or (eq backend 'gpu)
                    (>= count etaf-animated-image--gpu-min-frames)
                    (>= area etaf-animated-image--gpu-min-pixels))
                (< (etaf-animated-image--gpu-active-count instance)
                   etaf-animated-image--gpu-max-active))))))

(defun etaf-animated-image--gpu-stop-timer (instance)
  "Cancel INSTANCE's low-frequency GPU event timer if active."
  (when-let* ((tm (etaf-animated-image--instance-gpu-timer instance)))
    (when (timerp tm) (cancel-timer tm))
    (setf (etaf-animated-image--instance-gpu-timer instance) nil)))

(defun etaf-animated-image--gpu-clear-snapshot (instance)
  "Release any temporary occlusion snapshot held by GPU INSTANCE."
  (when-let* ((entry (etaf-animated-image--instance-gpu-snap-image instance)))
    (etaf-animated-image--flush-entry entry)
    (setf (etaf-animated-image--instance-gpu-snap-image instance) nil)))

(defun etaf-animated-image--gpu-hide (instance)
  "Hide INSTANCE's native GPU layer if it is not already recorded hidden."
  (when-let* ((gpu (etaf-animated-image--instance-gpu-handle instance)))
    (unless (eq (etaf-animated-image--instance-gpu-visible instance) 'hidden)
      (setf (etaf-animated-image--instance-gpu-visible instance) 'hidden)
      (etaf-video-mpv--gpu-hide gpu))))

(defun etaf-animated-image--gpu-destroy (instance)
  "Destroy INSTANCE's `egfx' GPU surface, timer and temporary snapshot."
  (etaf-animated-image--gpu-stop-timer instance)
  (dolist (tm (etaf-animated-image--instance-gpu-start-timers instance))
    (when (timerp tm) (cancel-timer tm)))
  (setf (etaf-animated-image--instance-gpu-start-timers instance) nil)
  (etaf-animated-image--gpu-clear-snapshot instance)
  (if-let* ((gpu (etaf-animated-image--instance-gpu-handle instance)))
      (progn
        (setf (etaf-animated-image--instance-gpu-handle instance) nil
              (etaf-animated-image--instance-gpu-ctx instance) nil)
        (etaf-video-mpv--gpu-destroy gpu))
    (when-let* ((ctx (etaf-animated-image--instance-gpu-ctx instance)))
      (setf (etaf-animated-image--instance-gpu-ctx instance) nil)
      (etaf-video-mpv--native-destroy ctx)))
  (setf (etaf-animated-image--instance-gpu-visible instance) nil
        (etaf-animated-image--instance-gpu-paused-for-vis instance) nil
        (etaf-animated-image--instance-gpu-occluded instance) nil
        (etaf-animated-image--instance-gpu-snap-seq instance) nil))

(defun etaf-animated-image--gpu-set-placeholder (instance)
  "Restore full-width owner-tagged blank rows under GPU INSTANCE."
  (setf (etaf-animated-image--instance-host-synced instance) nil)
  (etaf-animated-image--publish-host
   instance (etaf-animated-image--placeholder-text instance t)))

(defun etaf-animated-image--gpu-enter-occluded (instance frame)
  "Hide GPU layer and paint a zero-disk GPU snapshot underneath overlays."
  (etaf-animated-image--gpu-hide instance)
  (when-let* ((gpu (etaf-animated-image--instance-gpu-handle instance))
              (rt (etaf-animated-image--instance-runtime instance))
              ((etaf-runtime-mounted-p rt)))
    (let* ((geom (etaf-animated-image--geometry instance))
           (w (plist-get geom :w))
           (h (plist-get geom :h))
           (dpr (etaf-animated-image--frame-dpr frame))
           (seq (1+ (or (etaf-animated-image--instance-gpu-snap-seq instance) 0)))
           (tiff (and (image-type-available-p 'tiff)
                      (etaf-video-mpv--gpu-snapshot-tiff
                       gpu (max 1 (round (* w dpr))) (max 1 (round (* h dpr)))))))
      (if tiff
          (let* ((img (create-image tiff 'tiff t :id seq :width w :height h
                                    :ascent (plist-get geom :ascent)
                                    :scale 1.0 :margin 0))
                 (sliced (etaf-animated-image--slice-text
                          instance img (plist-get geom :rows) (plist-get geom :ch)
                          w h (plist-get geom :ascent)
                          (plist-get geom :top) (plist-get geom :bottom) nil)))
            (etaf-animated-image--gpu-clear-snapshot instance)
            (setf (etaf-animated-image--instance-gpu-snap-seq instance) seq
                  (etaf-animated-image--instance-gpu-snap-image instance)
                  (cons (cadr sliced) frame))
            (etaf-animated-image--publish-host instance (car sliced)))
        (etaf-animated-image--present instance 0 t)))))

(defun etaf-animated-image--gpu-leave-occluded (instance)
  "Clear temporary occlusion snapshot before unhiding INSTANCE's GPU layer."
  (etaf-animated-image--gpu-clear-snapshot instance)
  (etaf-animated-image--gpu-set-placeholder instance)
  (when-let* ((gpu (etaf-animated-image--instance-gpu-handle instance)))
    (etaf-video-mpv--gpu-redraw gpu)))

(defun etaf-animated-image--gpu-read-frame (instance)
  "Read live 0-based frame index from INSTANCE's GPU `libmpv' handle."
  (let ((count (max 1 (etaf-animated-image--instance-frame-count instance)))
        (ctx (etaf-animated-image--instance-gpu-ctx instance)))
    (or (when ctx
          (let ((efn (etaf-video-mpv--native-get-property
                      ctx "estimated-frame-number" 'int)))
            (if (and (integerp efn) (>= efn 0))
                (min (1- count) efn)
              (let ((pct (etaf-video-mpv--native-get-property
                          ctx "percent-pos" 'float)))
                (when (and (numberp pct) (>= pct 0.0))
                  (min (1- count)
                       (max 0 (round (* (/ (min 100.0 (float pct)) 100.0)
                                        (max 0 (1- count)))))))))))
        (etaf-animated-image--instance-frame-index instance))))

(defun etaf-animated-image--gpu-tick (instance)
  "Low-frequency event drain for GPU INSTANCE (EOF detection while playing)."
  (setf (etaf-animated-image--instance-gpu-timer instance) nil)
  (when-let* ((ctx (etaf-animated-image--instance-gpu-ctx instance)))
    (let ((buf (etaf-animated-image--buffer instance)))
      (cond
       ((null buf) (etaf-animated-image--gpu-destroy instance))
       ((eq (etaf-animated-image--instance-gpu-visible instance) 'hidden)
        (funcall etaf-animated-image--sync-watchdog-fn))
       (t
        (dolist (ev (etaf-video-mpv--native-poll-events ctx))
          (when (and (eq (plist-get ev :event) 'end-file)
                     (eq (plist-get ev :reason) 'eof)
                     (not (etaf-animated-image--instance-loop instance)))
            (setf (etaf-animated-image--instance-playing instance) nil
                  (etaf-animated-image--instance-ended instance) t)
            (when-let* ((cb (etaf-animated-image--instance-on-ended instance)))
              (when (functionp cb) (funcall cb)))))
        (when (and (etaf-animated-image--instance-playing instance)
                   (not (etaf-animated-image--instance-loop instance))
                   (etaf-video-mpv--native-get-property ctx "eof-reached" 'bool))
          (setf (etaf-animated-image--instance-playing instance) nil
                (etaf-animated-image--instance-ended instance) t)
          (when-let* ((cb (etaf-animated-image--instance-on-ended instance)))
            (when (functionp cb) (funcall cb))))
        (when (and (etaf-animated-image--instance-playing instance)
                   (not (eq (etaf-animated-image--instance-gpu-visible instance) 'hidden)))
          (setf (etaf-animated-image--instance-gpu-timer instance)
                (run-at-time 0.25 nil #'etaf-animated-image--gpu-tick instance))))))))

(defun etaf-animated-image--gpu-pause-for-vis (instance ctx)
  "Pause GPU INSTANCE for invisibility/occlusion if not already paused."
  (unless (etaf-animated-image--instance-gpu-paused-for-vis instance)
    (setf (etaf-animated-image--instance-gpu-paused-for-vis instance) t)
    (etaf-video-mpv--native-set-property ctx "pause" t)))

(defun etaf-animated-image--span-has-overlay-p (beg end)
  "Return non-nil when an Emacs buffer overlay covers any char in BEG..END."
  (cl-some
   (lambda (ov)
     (or (overlay-get ov 'display)
         (overlay-get ov 'invisible)
         (overlay-get ov 'before-string)
         (overlay-get ov 'after-string)
         (overlay-get ov 'face)))
   (overlays-in beg end)))

(defun etaf-animated-image--spans-occluded-p (instance buf spans)
  "Return non-nil when any row or char of SPANS in BUF is occluded."
  (or (null spans)
      (not (buffer-live-p buf))
      (let ((prev nil) (gap nil))
        (dolist (sp spans)
          (let ((row (car sp)))
            (when (and prev (integerp prev) (integerp row)
                       (/= row (1+ prev)))
              (setq gap t))
            (setq prev row)))
        gap)
      (with-current-buffer buf
        (let ((pmax (point-max)))
          (cl-some
           (lambda (sp)
             (let ((beg (cadr sp)) (end (cddr sp)))
               (or (not (integerp beg)) (not (integerp end))
                   (<= end beg) (< beg (point-min)) (> end pmax)
                   (not (eq (get-text-property beg 'etaf-anim-owner)
                            (etaf-animated-image--instance-owner-token instance)))
                   (< (or (next-single-property-change
                           beg 'etaf-anim-owner nil end)
                          end)
                      end)
                   (etaf-animated-image--span-has-overlay-p beg end))))
           spans)))))

(defun etaf-animated-image--child-frame-occludes-p (frame rect)
  "Return non-nil when a visible child frame of FRAME intersects RECT."
  (when (and frame (frame-live-p frame) rect)
    (let* ((ax1 (nth 0 rect))
           (ay1 (nth 1 rect))
           (ax2 (+ ax1 (nth 2 rect)))
           (ay2 (+ ay1 (nth 3 rect))))
      (cl-some
       (lambda (child)
         (when (and (frame-live-p child)
                    (not (eq child frame))
                    (eq (frame-parent child) frame)
                    (eq (frame-visible-p child) t))
           (let* ((pos (frame-position child))
                  (bx1 (car pos))
                  (by1 (cdr pos))
                  (bx2 (+ bx1 (frame-pixel-width child)))
                  (by2 (+ by1 (frame-pixel-height child))))
             (and (< ax1 bx2) (> ax2 bx1)
                  (< ay1 by2) (> ay2 by1)))))
       (frame-list)))))

(defun etaf-animated-image--gpu-occluded-p (instance buf spans surf frame)
  "Return non-nil when any overlay, modal, or child frame intersects INSTANCE."
  (when surf
    (let ((is-child (and frame (frame-live-p frame) (frame-parent frame) t))
          (pure-gpu (and buf (fboundp 'etaf-gpu-info)
                         (plist-get (etaf-gpu-info buf) :active) t))
          (rect (list (plist-get surf :x) (plist-get surf :y)
                      (plist-get surf :w) (plist-get surf :h))))
      (or (and (not is-child) (plist-get surf :occluded))
          (and (not pure-gpu)
               (etaf-animated-image--spans-occluded-p instance buf spans))
          (etaf-animated-image--child-frame-occludes-p frame rect)))))

(defun etaf-animated-image--gpu-sync (instance &optional known-win)
  "Synchronize INSTANCE's native GPU overlay rect, clip box and occlusion."
  (when-let* ((ctx (etaf-animated-image--instance-gpu-ctx instance)))
    (let* ((rt (etaf-animated-image--instance-runtime instance))
           (ref (etaf-animated-image--instance-ref instance))
           (buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt)))
           (win (if (and known-win (window-live-p known-win)
                         buf (eq (window-buffer known-win) buf))
                    known-win
                  (and buf (buffer-live-p buf) (get-buffer-window buf t))))
           (frame (and win (window-frame win)))
           (vis-frame (and frame (frame-live-p frame)
                           (display-graphic-p frame) (frame-visible-p frame))))
      (if (not vis-frame)
          (progn
            (etaf-animated-image--gpu-hide instance)
            (etaf-animated-image--gpu-stop-timer instance)
            (etaf-animated-image--gpu-pause-for-vis instance ctx))
        (let* ((geom (etaf-animated-image--geometry instance))
               (pure-gpu (and buf (fboundp 'etaf-gpu-info)
                              (plist-get (etaf-gpu-info buf) :active) t))
               (spans (unless pure-gpu
                        (etaf-animated-image--cached-spans instance rt buf)))
               (surf (etaf-video-mpv--gpu-window-rect
                      rt ref win (plist-get geom :w) (plist-get geom :full-h)
                      (plist-get geom :top) (plist-get geom :bottom)))
               (occluded (etaf-animated-image--gpu-occluded-p
                          instance buf spans surf frame)))
          (cond
           ((not (and surf (plist-get surf :visible)))
            (etaf-animated-image--gpu-hide instance)
            (etaf-animated-image--gpu-stop-timer instance)
            (etaf-animated-image--gpu-pause-for-vis instance ctx)
            (funcall etaf-animated-image--sync-watchdog-fn))
           (occluded
            (etaf-animated-image--gpu-stop-timer instance)
            (etaf-animated-image--gpu-pause-for-vis instance ctx)
            (unless (etaf-animated-image--instance-gpu-occluded instance)
              (setf (etaf-animated-image--instance-gpu-occluded instance) t)
              (etaf-animated-image--gpu-enter-occluded instance frame)))
           (t
            (when (etaf-animated-image--instance-gpu-occluded instance)
              (setf (etaf-animated-image--instance-gpu-occluded instance) nil
                    (etaf-animated-image--instance-span-rev instance) nil)
              (etaf-animated-image--gpu-leave-occluded instance)
              (setq spans (unless pure-gpu
                            (etaf-animated-image--cached-spans instance rt buf))
                    surf (etaf-video-mpv--gpu-window-rect
                          rt ref win (plist-get geom :w) (plist-get geom :full-h)
                          (plist-get geom :top) (plist-get geom :bottom))))
            (when (and surf (plist-get surf :visible))
              (let ((gpu (etaf-animated-image--instance-gpu-handle instance)))
                (setf (etaf-animated-image--instance-gpu-visible instance) 'visible)
                (etaf-video-mpv--gpu-configure
                 gpu frame
                 (plist-get surf :x) (plist-get surf :y)
                 (plist-get surf :w) (plist-get surf :h)
                 t (plist-get surf :clip))
                (when (etaf-animated-image--instance-gpu-paused-for-vis instance)
                  (setf (etaf-animated-image--instance-gpu-paused-for-vis instance) nil)
                  (when (etaf-animated-image--instance-playing instance)
                    (etaf-video-mpv--native-set-property ctx "pause" nil)))
                (when (and (etaf-animated-image--instance-playing instance)
                           (null (etaf-animated-image--instance-gpu-timer instance)))
                  (setf (etaf-animated-image--instance-gpu-timer instance)
                        (run-at-time 0.25 nil #'etaf-animated-image--gpu-tick instance))))))))))))

(defun etaf-animated-image--sync-all-gpu (&rest _ignored)
  "Synchronize geometry and occlusion for every mounted GPU animation."
  (unless etaf-animated-image--gpu-in-sync
    (let ((etaf-animated-image--gpu-in-sync t))
      (maphash (lambda (_k inst)
                 (when (etaf-animated-image--instance-gpu-ctx inst)
                   (etaf-animated-image--gpu-sync inst)))
               etaf-animated-image--instances))))

(defun etaf-animated-image--gpu-start (instance)
  "Start hardware-accelerated `egfx' GPU playback for INSTANCE."
  (etaf-animated-image--gpu-destroy instance)
  (let* ((path (etaf-animated-image--instance-path instance))
         (geom (etaf-animated-image--geometry instance))
         (frame (plist-get geom :frame))
         (bg-hex (or (etaf-animated-image--normalize-hex
                      (or (plist-get geom :bg)
                          (and frame (frame-live-p frame)
                               (face-background 'default frame t))))
                     "#1e222a"))
         (playing (and (etaf-animated-image--instance-playing instance) t))
         (loop (and (etaf-animated-image--instance-loop instance) t))
         (speed (max 0.05 (float (or (etaf-animated-image--instance-speed instance) 1))))
         (opts (list (cons "pause" (if playing "no" "yes"))
                     (cons "audio" "no")
                     (cons "ao" "null")
                     (cons "loop-file" (if loop "inf" "no"))
                     (cons "speed" (format "%g" speed))
                     (cons "keepaspect" "yes")
                     (cons "background-color" bg-hex)))
         (gpu (etaf-video-mpv--gpu-create opts bg-hex))
         (ctx (and gpu (etaf-video-mpv--gpu-ctx gpu))))
    (when (and gpu ctx)
      (setf (etaf-animated-image--instance-gpu-handle instance) gpu
            (etaf-animated-image--instance-gpu-ctx instance) ctx
            (etaf-animated-image--instance-gpu-visible instance) nil
            (etaf-animated-image--instance-gpu-paused-for-vis instance) nil
            (etaf-animated-image--instance-gpu-occluded instance) nil
            (etaf-animated-image--instance-data instance) nil)
      (etaf-animated-image--gpu-set-placeholder instance)
      (etaf-video-mpv--native-command ctx (list "loadfile" path "replace"))
      (etaf-animated-image--gpu-sync instance)
      (dolist (delay '(0.04 0.16))
        (let (tm)
          (setq tm
                (run-at-time delay nil
                             (lambda (inst g)
                               (setf (etaf-animated-image--instance-gpu-start-timers inst)
                                     (delq tm (etaf-animated-image--instance-gpu-start-timers inst)))
                               (when (eq (etaf-animated-image--instance-gpu-handle inst) g)
                                 (etaf-animated-image--gpu-sync inst)
                                 (etaf-video-mpv--gpu-redraw g)))
                             instance gpu))
          (push tm (etaf-animated-image--instance-gpu-start-timers instance))))
      t)))

;;;; Tier 2: 12-slot libmpv TIFF ring

(defun etaf-animated-image--stream-supported-p (instance)
  "Return non-nil when INSTANCE should use the 12-slot libmpv streaming ring."
  (and (not noninteractive)
       (etaf-animated-image--instance-graphic-p instance)
       (not (etaf-animated-image--instance-has-alpha instance))
       (> (or (etaf-animated-image--instance-frame-count instance) 1)
          etaf-animated-image--disk-max-frames)
       (image-type-available-p 'tiff)
       (fboundp 'etaf-video-mpv-available-p)
       (etaf-video-mpv-available-p)
       (fboundp 'etaf-video-mpv--native-async-start)
       (fboundp 'etaf-video-mpv--native-async-take)))

(defun etaf-animated-image--stream-stop-timer (instance)
  "Cancel INSTANCE's streaming poll timer if active."
  (when-let* ((tm (etaf-animated-image--instance-stream-timer instance)))
    (when (timerp tm) (cancel-timer tm))
    (setf (etaf-animated-image--instance-stream-timer instance) nil)))

(defun etaf-animated-image--stream-destroy (instance)
  "Destroy INSTANCE's libmpv streaming handle and remove its 12 ring files."
  (etaf-animated-image--stream-stop-timer instance)
  (when-let* ((ctx (etaf-animated-image--instance-stream-ctx instance)))
    (setf (etaf-animated-image--instance-stream-ctx instance) nil)
    (etaf-video-mpv--native-destroy ctx))
  (when-let* ((prefix (etaf-animated-image--instance-stream-prefix instance)))
    (setf (etaf-animated-image--instance-stream-prefix instance) nil)
    (etaf-animated-image--delete-ring-prefix prefix)
    (setq etaf-animated-image--active-stream-prefixes
          (delete prefix etaf-animated-image--active-stream-prefixes)))
  (setf (etaf-animated-image--instance-stream-vis-paused instance) nil
        (etaf-animated-image--instance-stream-last-seq instance) nil
        (etaf-animated-image--instance-stream-exact-size-p instance) nil))

(defun etaf-animated-image--stream-present-frame (instance frame-info)
  "Present one async TIFF ring FRAME-INFO `(SLOT PATH SEQ)' on INSTANCE."
  (when (and (consp frame-info)
             (stringp (nth 1 frame-info))
             (not (eql (nth 2 frame-info)
                       (etaf-animated-image--instance-stream-last-seq instance))))
    (let* ((path (nth 1 frame-info))
           (seq (nth 2 frame-info))
           (runtime (etaf-animated-image--instance-runtime instance))
           (geom (etaf-animated-image--geometry instance))
           (frame (plist-get geom :frame))
           (w (plist-get geom :w))
           (h (plist-get geom :h))
           (ascent (plist-get geom :ascent))
           (scale (or (etaf-animated-image--instance-stream-frame-scale instance) 1.0))
           (padded (etaf-animated-image--instance-stream-padded-p instance))
           (exact-p (etaf-animated-image--instance-stream-exact-size-p instance))
           (logical-h (if padded (plist-get geom :full-h) h))
           (img (if exact-p
                    (create-image path 'tiff nil :id seq :ascent ascent
                                  :scale scale :margin 0
                                  :max-width w :max-height logical-h)
                  (create-image path 'tiff nil :id seq :width w :height logical-h
                                :ascent ascent :scale 1.0 :margin 0)))
           (sliced (etaf-animated-image--slice-text
                    instance img (plist-get geom :rows) (plist-get geom :ch)
                    w h ascent (plist-get geom :top) (plist-get geom :bottom) padded))
           (text (car sliced))
           (specs (cadr sliced))
           (row-disps (cddr sliced)))
      (setf (etaf-animated-image--instance-stream-last-seq instance) seq)
      (when (and runtime (etaf-runtime-mounted-p runtime))
        (let ((buf (etaf-runtime-buffer runtime)))
          (if (etaf-animated-image--present-in-place
               instance buf runtime text row-disps)
              (etaf-animated-image--retire-image instance specs frame)
            (setcar (etaf-animated-image--instance-cell instance) text)
            (condition-case _err
                (let ((etaf-animated-image--in-present t))
                  (etaf-runtime-update-host-content
                   runtime (etaf-animated-image--instance-ref instance) text)
                  (setf (etaf-animated-image--instance-host-synced instance) t)
                  (etaf-animated-image--retire-image instance specs frame))
              (etaf-runtime-error nil))))))))

(defun etaf-animated-image--stream-tick (instance)
  "Poll one async frame from INSTANCE's streaming libmpv ring when visible."
  (setf (etaf-animated-image--instance-stream-timer instance) nil)
  (when-let* ((ctx (etaf-animated-image--instance-stream-ctx instance)))
    (let ((buf (etaf-animated-image--buffer instance)))
      (cond
       ((null buf) (etaf-animated-image--stream-destroy instance))
       ((not (etaf-animated-image--visible-p instance))
        (unless (etaf-animated-image--instance-stream-vis-paused instance)
          (setf (etaf-animated-image--instance-stream-vis-paused instance) t)
          (etaf-video-mpv--native-set-property ctx "pause" t))
        (funcall etaf-animated-image--sync-watchdog-fn))
       (t
        (when (etaf-animated-image--instance-stream-vis-paused instance)
          (setf (etaf-animated-image--instance-stream-vis-paused instance) nil)
          (when (etaf-animated-image--instance-playing instance)
            (etaf-video-mpv--native-set-property ctx "pause" nil)))
        (dolist (ev (etaf-video-mpv--native-poll-events ctx))
          (when (and (eq (plist-get ev :event) 'end-file)
                     (eq (plist-get ev :reason) 'eof)
                     (not (etaf-animated-image--instance-loop instance)))
            (setf (etaf-animated-image--instance-playing instance) nil
                  (etaf-animated-image--instance-ended instance) t)
            (when-let* ((cb (etaf-animated-image--instance-on-ended instance)))
              (when (functionp cb) (funcall cb)))))
        (if (etaf-animated-image--scroll-paused-p buf)
            (unless (etaf-animated-image--instance-stream-vis-paused instance)
              (setf (etaf-animated-image--instance-stream-vis-paused instance) t)
              (etaf-video-mpv--native-set-property ctx "pause" t))
          (when (etaf-animated-image--instance-stream-vis-paused instance)
            (setf (etaf-animated-image--instance-stream-vis-paused instance) nil)
            (when (etaf-animated-image--instance-playing instance)
              (etaf-video-mpv--native-set-property ctx "pause" nil)))
          (when-let* ((frame-info (etaf-video-mpv--native-async-take ctx)))
            (etaf-animated-image--stream-present-frame instance frame-info)
            (let* ((count (max 1 (etaf-animated-image--instance-frame-count instance)))
                   (cur (etaf-animated-image--instance-frame-index instance)))
              (setf (etaf-animated-image--instance-frame-index instance)
                    (mod (1+ cur) count)))))
        (when (etaf-animated-image--instance-playing instance)
          (setf (etaf-animated-image--instance-stream-timer instance)
                (run-at-time 0.033 nil #'etaf-animated-image--stream-tick instance))))))))

(defun etaf-animated-image--stream-start (instance)
  "Start the 12-slot uncompressed `libmpv' TIFF ring for INSTANCE."
  (etaf-animated-image--stream-destroy instance)
  (let* ((path (etaf-animated-image--instance-path instance))
         (geom (etaf-animated-image--geometry instance))
         (frame (plist-get geom :frame))
         (w (plist-get geom :w))
         (h (plist-get geom :h))
         (full-h (plist-get geom :full-h))
         (top (plist-get geom :top))
         (bottom (plist-get geom :bottom))
         (has-inset (or (> top 0) (> bottom 0)))
         (bg-hex (when has-inset
                   (etaf-animated-image--normalize-hex
                    (or (plist-get geom :bg)
                        (and frame (frame-live-p frame)
                             (face-background 'default frame t))))))
         (padded (and has-inset bg-hex t))
         (ratio (etaf-animated-image--frame-dpr frame))
         (src-w (etaf-animated-image--instance-width instance))
         (src-h (etaf-animated-image--instance-height instance))
         (logical-h (if padded full-h h)))
    (when (and (integerp src-w) (> src-w 0) (integerp src-h) (> src-h 0))
      (setq ratio (min ratio
                       (max 1.0 (/ (float src-w) (max 1 w)))
                       (max 1.0 (/ (float src-h) (max 1 h))))))
    (let ((px (* (float w) (max 1 logical-h) ratio ratio)))
      (when (> px etaf-animated-image--stream-max-pixels)
        (setq ratio (max 1.0 (min ratio
                                  (sqrt (/ (float etaf-animated-image--stream-max-pixels)
                                           (max 1.0 (* (float w) (max 1 logical-h))))))))))
    (let* ((out-w (max 2 (* 2 (/ (max 2 (round (* w ratio))) 2))))
           (out-h (max 2 (* 2 (/ (max 2 (round (* h ratio))) 2))))
           (out-full-h (max 2 (* 2 (/ (max 2 (round (* full-h ratio))) 2))))
           (out-top (round (* top ratio)))
           (scale (/ 1.0 ratio))
           (out-target-h (if padded out-full-h out-h))
           (exact-size-p (and (= (round (* out-w scale)) w)
                              (= (round (* out-target-h scale)) logical-h)))
           (playing (and (etaf-animated-image--instance-playing instance) t))
           (loop (and (etaf-animated-image--instance-loop instance) t))
           (speed (max 0.05 (float (or (etaf-animated-image--instance-speed instance) 1))))
           (vf-pad (when (and padded (>= out-full-h (+ out-h out-top)))
                     (format "lavfi=[scale=%d:%d:flags=bicubic,pad=%d:%d:0:%d:color=0x%s]"
                             out-w out-h out-w out-full-h out-top (substring bg-hex 1))))
           (opts (append
                  (list (cons "pause" (if playing "no" "yes"))
                        (cons "audio" "no")
                        (cons "ao" "null")
                        (cons "loop-file" (if loop "inf" "no"))
                        (cons "speed" (format "%g" speed))
                        (cons "sws-allow-zimg" "no")
                        (cons "sws-scaler" "bicubic")
                        (cons "sws-fast" "no"))
                  (when vf-pad (list (cons "vf" vf-pad)))))
           (prefix (expand-file-name
                    (format "etaf-anim-ring-%d-%d"
                            (emacs-pid) (cl-incf etaf-animated-image--stream-counter))
                    (file-truename temporary-file-directory)))
           (ctx (etaf-video-mpv--native-create opts)))
      (when ctx
        (setf (etaf-animated-image--instance-stream-ctx instance) ctx
              (etaf-animated-image--instance-stream-prefix instance) prefix
              (etaf-animated-image--instance-stream-frame-scale instance) scale
              (etaf-animated-image--instance-stream-padded-p instance) (and vf-pad t)
              (etaf-animated-image--instance-stream-exact-size-p instance) exact-size-p
              (etaf-animated-image--instance-stream-vis-paused instance) nil
              (etaf-animated-image--instance-stream-last-seq instance) nil
              (etaf-animated-image--instance-data instance) nil)
        (push prefix etaf-animated-image--active-stream-prefixes)
        (etaf-video-mpv--native-command ctx (list "loadfile" path "replace"))
        (if (etaf-video-mpv--native-async-start
             ctx prefix out-w (if vf-pad out-full-h out-h) 24)
            (progn
              (setf (etaf-animated-image--instance-stream-timer instance)
                    (run-at-time 0.03 nil #'etaf-animated-image--stream-tick instance))
              t)
          (etaf-animated-image--stream-destroy instance)
          nil)))))

(provide 'etaf-media-anim-backends)
;;; etaf-media-anim-backends.el ends here
