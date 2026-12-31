;;; etaf-media-video-render.el --- Video frame rendering, sizing and caching -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Instance state, sizing math, ASCII/half-block/image/Kitty frame rendering,
;; and Emacs image-cache retirement for the `etaf-video' Component.

;;; Code:

(require 'cl-lib)
(require 'ebox)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-mpv)
(require 'etaf-media-session)
(require 'etaf-media-source)

(declare-function image-flush "image.c" (spec &optional frame))
(declare-function font-info "font.c" (name &optional frame))

(defvar etaf-video-density-ramp " .:-=+*#%@"
  "Characters used for one video pixel in the `ascii' render mode.
The ramp maps darkness to density from left to right.  It must be nonempty
and single-line.  A canvas captures the ramp when it is built; changing this
default affects canvases built afterwards and does not repaint a mounted one.")

(defvar etaf-video--cached-ramp-table nil
  "Cached byte-to-character translation table, or nil.")
(defvar etaf-video--cached-ramp nil
  "Ramp the cached translation table was built from.")

(defvar etaf-video-render-backend 'auto
  "Rendering backend for `etaf-video' Components.
Supported values are `auto', `gpu', `kitty' and `image'.
`auto' (default) prefers the native hardware `gpu' video layer when `libmpv'
and the platform GPU surface are available in a live graphical frame (giving
browser-grade low-CPU playback without recompiling Emacs), and falls back to
`image'; on compliant 24-bit text terminals `auto' uses `kitty' Unicode
placeholder streaming in `image' mode.  `gpu' requests the native GPU layer
(falling back to `image' when unavailable).  `kitty' requests Kitty terminal
graphics on text frames.  `image' forces the pure-Emacs image frame pipeline.")

(defun etaf-video--ramp-table (ramp)
  "Return RAMP's byte-to-character translation table.
RAMP is a nonempty single-line string; each byte selects the ramp character
nearest to its darkness.  Tables are cached per ramp."
  (unless (and (stringp ramp) (> (length ramp) 0)
               (not (string-match-p "\n" ramp)))
    (user-error "Video density ramp must be a nonempty single-line string: %S"
                ramp))
  (unless (and etaf-video--cached-ramp-table
               etaf-video--cached-ramp
               (equal etaf-video--cached-ramp ramp))
    (let ((table (make-char-table 'translation-table))
          (last (1- (length ramp))))
      (dotimes (byte 256)
        (aset table byte (aref ramp (/ (+ (* byte last) 127) 255))))
      (setq etaf-video--cached-ramp-table table
            etaf-video--cached-ramp (copy-sequence ramp))))
  etaf-video--cached-ramp-table)

(defun etaf-video--ascii-grid-text (bytes columns rows ramp)
  "Return BYTES as ROWS lines of COLUMNS ramp characters.
BYTES holds COLUMNS times ROWS grayscale bytes.  The result carries no text
properties."
  (let ((buffer (generate-new-buffer " *etaf-video grid*")))
    (unwind-protect
        (with-current-buffer buffer
          (erase-buffer)
          (set-buffer-multibyte nil)
          (insert bytes)
          (translate-region (point-min) (point-max) (etaf-video--ramp-table ramp))
          (let ((row (1- rows)))
            (while (> row 0)
              (goto-char (1+ (* row columns)))
              (insert "\n")
              (setq row (1- row))))
          (buffer-substring-no-properties (point-min) (point-max)))
      (kill-buffer buffer))))

(defvar etaf-video--hex-pairs (make-vector 256 nil)
  "Two-digit lowercase hex text for every byte, indexed by value.")

(dotimes (byte 256)
  (aset etaf-video--hex-pairs byte (format "%02x" byte)))

(defun etaf-video--color-grid-text (bytes columns rows)
  "Return BYTES as ROWS lines of half-block cells with true color.
BYTES holds COLUMNS by twice ROWS RGB24 pixels in row-major order.  The top
pixel of each cell becomes the foreground of a `▀' character and the bottom
pixel its background, so one character cell shows two full-color pixels."
  (let ((text (mapconcat #'identity
                         (make-list rows (make-string columns ?▀))
                         "\n"))
        (hex etaf-video--hex-pairs)
        (position 0))
    (dotimes (row rows)
      (let ((top (* (* 2 row) columns 3))
            (bottom (* (1+ (* 2 row)) columns 3)))
        (dotimes (column columns)
          (let* ((top-offset (+ top (* column 3)))
                 (bottom-offset (+ bottom (* column 3))))
            (put-text-property
             position (1+ position) 'face
             (list :foreground
                   (concat "#" (aref hex (aref bytes top-offset))
                           (aref hex (aref bytes (+ top-offset 1)))
                           (aref hex (aref bytes (+ top-offset 2))))
                   :background
                   (concat "#" (aref hex (aref bytes bottom-offset))
                           (aref hex (aref bytes (+ bottom-offset 1)))
                           (aref hex (aref bytes (+ bottom-offset 2)))))
             text)
            (setq position (1+ position))))
        (when (< row (1- rows))
          (setq position (1+ position)))))
    text))

(defvar etaf-video--instances (make-hash-table :test #'eq)
  "Mounted `etaf-video' instances by handle.
The Component registers its instance after its first publication and removes
it on unmount, so the control functions always address a live session.")

(defvar etaf-video--content-id-counter 0
  "Number of allocated canvas Host ids, used to make each one unique.")

(defun etaf-video--next-content-id ()
  "Return a canvas Host id that is unique within this Emacs session."
  (format "etaf-video-canvas-%d" (cl-incf etaf-video--content-id-counter)))

(defun etaf-video--instance-for (handle)
  "Return the mounted video instance registered under HANDLE."
  (unless (and handle (symbolp handle))
    (user-error "Video handle must be a symbol: %S" handle))
  (or (gethash handle etaf-video--instances)
      (user-error "No mounted etaf-video for handle %S" handle)))

(defun etaf-video--session-for (handle)
  "Return the playback session registered under HANDLE."
  (let ((instance (etaf-video--instance-for handle)))
    (or (etaf-video--instance-session instance)
        (user-error "The etaf-video for handle %S has no session" handle))))

(defconst etaf-video--image-max-pixels (* 1920 1080)
  "Automatic pixel budget for software `image' frames when DPR is unset.")

(defconst etaf-video--image-flush-batch 4
  "Number of retired frames buffered before batch-flushing Emacs's image cache.")

(defconst etaf-video--kitty-max-pixels (* 640 360)
  "Maximum pixel budget for Kitty terminal video frames.")

(cl-defstruct (etaf-video--instance (:constructor etaf-video--instance--make))
  "Mounted state owned by one `etaf-video' Component instance."
  (owner-token (make-symbol "etaf-video-owner"))
  handle ref cell sources runtime session applied autoplay image-scale
  image-max-width image-max-height image-last image-retired
  gpu-occluded gpu-snapshot-image gpu-sync-timers
  gpu-span-rev gpu-spans gpu-occluded-cached gpu-last-visible
  kitty-stream kitty-width kitty-height)

(cl-pushnew 'etaf-video-canvas-owner yank-excluded-properties)

(defvar etaf-video--gpu-instances nil
  "Active `etaf-video' instances currently backed by a native GPU surface.")

(defvar etaf-video--gpu-in-sync nil
  "Non-nil while synchronizing native GPU video overlays to prevent recursion.")

(defun etaf-video--session-destroy-any (session)
  "Destroy SESSION whether backed by libmpv or ffmpeg."
  (when session
    (if (etaf-video-mpv--session-p session)
        (etaf-video-mpv--session-destroy session)
      (etaf-video-session-destroy session))))

(defun etaf-video--session-state-any (session)
  "Read detached state plist from SESSION whether libmpv or ffmpeg."
  (if (etaf-video-mpv--session-p session)
      (etaf-video-mpv--session-state session)
    (append (list :engine 'ffmpeg) (etaf-video-session-state session))))

(defun etaf-video--blank-grid-text (columns rows &optional owner)
  "Return a solid COLUMNS by ROWS grid of spaces that preserves canvas width.
When OWNER is non-nil, tag every cell with `etaf-video-canvas-owner' so native
GPU occlusion checks can detect any in-buffer overlay covering the canvas."
  (let* ((line (make-string (max 1 (or columns 1)) ?\s))
         (text (mapconcat (lambda (_) line)
                          (number-sequence 1 (max 1 (or rows 1)))
                          "\n")))
    (when owner
      (put-text-property 0 (length text) 'etaf-video-canvas-owner
                         (if (etaf-video--instance-p owner)
                             (etaf-video--instance-owner-token owner)
                           owner)
                         text))
    text))

(defun etaf-video--instance-clear-canvas (instance &optional owner)
  "Replace INSTANCE's displayed image with a full-width blank grid."
  (let* ((applied (etaf-video--instance-applied instance))
         (blank (etaf-video--blank-grid-text (plist-get applied :columns)
                                             (plist-get applied :rows)
                                             owner))
         (runtime (etaf-video--instance-runtime instance)))
    (setcar (etaf-video--instance-cell instance) blank)
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (etaf-runtime-update-host-content
       runtime (etaf-video--instance-ref instance) blank))))

(defun etaf-video--instance-view-content (instance)
  "Return INSTANCE's current canvas text for ordinary publications."
  (or (car (etaf-video--instance-cell instance)) " "))

(defun etaf-video--instance-frame (instance)
  "Return the frame showing INSTANCE's buffer, or the selected frame."
  (let* ((runtime (etaf-video--instance-runtime instance))
         (buffer (and runtime (etaf-runtime-buffer runtime)))
         (window (and buffer (buffer-live-p buffer)
                      (get-buffer-window buffer t))))
    (if window (window-frame window) (selected-frame))))

(defun etaf-video--instance-graphic-p (instance)
  "Return non-nil when INSTANCE's buffer is shown in a graphical frame."
  (display-graphic-p (etaf-video--instance-frame instance)))

(defun etaf-video--control-value (source)
  "Read a playback control SOURCE without subscribing the View to its value."
  (if (or (etaf-ref-p source) (etaf-computed-p source))
      (etaf-value source)
    source))

(defun etaf-video--instance-read-inputs (instance)
  "Return INSTANCE's current tracked input values as a plist."
  (let ((sources (etaf-video--instance-sources instance)))
    (list :src (etaf-value (plist-get sources :src))
          :columns (etaf-value (plist-get sources :columns))
          :rows (etaf-value (plist-get sources :rows))
          :mode (etaf-value (plist-get sources :mode))
          :ramp (etaf-value (plist-get sources :ramp))
          :audio (etaf-video--control-value (etaf-value (plist-get sources :audio)))
          :volume (etaf-video--control-value (etaf-value (plist-get sources :volume)))
          :speed (etaf-video--control-value (etaf-value (plist-get sources :speed)))
          :loop (and (etaf-video--control-value (etaf-value (plist-get sources :loop))) t)
          :device-pixel-ratio (etaf-value (plist-get sources :device-pixel-ratio))
          :display-fps (etaf-value (plist-get sources :display-fps)))))

(defun etaf-video--instance-kitty-caps (instance)
  "Return Kitty capability plist when INSTANCE should stream via Kitty, or nil."
  (when (and (memq etaf-video-render-backend '(kitty auto))
             (not (etaf-video--instance-graphic-p instance))
             (eq (plist-get (etaf-video--instance-applied instance) :mode) 'image))
    (ebox-image-kitty-available-p (etaf-video--instance-frame instance))))

(defun etaf-video--instance-effective-mode (instance)
  "Return INSTANCE's render mode after the graphic fallback."
  (let ((mode (plist-get (etaf-video--instance-applied instance) :mode)))
    (if (and (eq mode 'image)
             (not (etaf-video--instance-graphic-p instance))
             (not (etaf-video--instance-kitty-caps instance)))
        'ascii
      mode)))

(defun etaf-video--source-audio-file-p (src)
  "Return non-nil when SRC designates a pure-audio or album-art audio file."
  (or (and (consp src)
           (or (plist-get src :audio-only)
               (plist-get src :attached-pic)))
      (let* ((target (cond ((stringp src) src)
                           ((consp src) (or (plist-get src :target)
                                            (plist-get src :file)
                                            (plist-get src :url)))))
             (ext (and (stringp target)
                       (etaf-media--source-extension target))))
        (and ext (member ext etaf-media-audio-extensions) t))))

(defun etaf-video--instance-gpu-p (instance)
  "Return non-nil when INSTANCE can use the native hardware GPU video layer."
  (let* ((applied (etaf-video--instance-applied instance))
         (src (plist-get applied :src))
         (kind (and (consp src) (plist-get src :kind)))
         (demo-p (or (null src) (eq kind 'demo)
                     (and (consp src) (or (eq (car src) :demo)
                                          (plist-get src :demo))))))
    (and (not demo-p)
         (not (etaf-video--source-audio-file-p src))
         (not (eq etaf-video-engine 'ffmpeg))
         (eq (etaf-video--instance-effective-mode instance) 'image)
         (etaf-video--instance-graphic-p instance)
         (etaf-video-mpv--gpu-available-p))))

(defun etaf-video--instance-effective-backend (instance)
  "Return INSTANCE's rendering backend after the capability fallback."
  (cond
   ((and (memq etaf-video-render-backend '(gpu auto))
         (etaf-video--instance-gpu-p instance))
    'gpu)
   ((etaf-video--instance-kitty-caps instance)
    'kitty)
   (t 'image)))

(defun etaf-video--instance-effective-engine (instance)
  "Return INSTANCE's playback engine: `mpv' or `ffmpeg'."
  (let* ((applied (etaf-video--instance-applied instance))
         (src (plist-get applied :src))
         (kind (and (consp src) (plist-get src :kind)))
         (demo-p (or (null src) (eq kind 'demo)
                     (and (consp src) (or (eq (car src) :demo) (plist-get src :demo)))))
         (audio-only (and (consp src) (plist-get src :audio-only)))
         (mode (etaf-video--instance-effective-mode instance)))
    (pcase etaf-video-engine
      ('ffmpeg 'ffmpeg)
      ('mpv (if demo-p 'ffmpeg 'mpv))
      (_ (if (and (not demo-p)
                  (or audio-only
                      (and (eq mode 'image)
                           (etaf-video--instance-graphic-p instance)
                           (or (etaf-video--instance-gpu-p instance)
                               (image-type-available-p 'tiff)
                               (image-type-available-p 'pbm))))
                  (etaf-video-mpv-available-p))
             'mpv
           'ffmpeg)))))

(defun etaf-video--canvas-cell (runtime frame)
  "Return the cell RUNTIME draws as (CHAR-WIDTH . LINE-HEIGHT) pixels."
  (let ((metrics (and runtime (etaf-runtime-mounted-p runtime)
                      (etaf-display-metrics runtime))))
    (cons (max 1 (or (plist-get metrics :char-width) (frame-char-width frame)))
          (max 1 (or (plist-get metrics :line-height)
                     (frame-char-height frame))))))

(defun etaf-video--instance-display-size (instance)
  "Return INSTANCE's canvas size in pixels as `(WIDTH . HEIGHT)'."
  (let* ((applied (etaf-video--instance-applied instance))
         (columns (plist-get applied :columns))
         (rows (plist-get applied :rows))
         (frame (etaf-video--instance-frame instance))
         (runtime (etaf-video--instance-runtime instance))
         (buffer (and runtime (etaf-runtime-buffer runtime)))
         (window (and buffer (buffer-live-p buffer)
                      (get-buffer-window buffer t)))
         (cell (etaf-video--canvas-cell runtime frame))
         (width (* columns (car cell)))
         (height (* rows (cdr cell))))
    (cons (if window (min width (window-body-width window t)) width)
          (if window (min height (window-body-height window t)) height))))

(defun etaf-video--instance-pixel-frame-size (instance format &optional ratio)
  "Return INSTANCE's pixel frame size for FORMAT.
WIDTH and HEIGHT are producer pixels; SCALE maps device pixels back to
logical pixels for display, and the last two elements are display WIDTH
and HEIGHT in logical pixels."
  (let* ((applied (etaf-video--instance-applied instance))
         (columns (plist-get applied :columns))
         (rows (plist-get applied :rows))
         (frame (etaf-video--instance-frame instance))
         (explicit-ratio (or ratio (plist-get applied :device-pixel-ratio)))
         (ratio (or explicit-ratio
                    (and (fboundp 'frame-scale-factor)
                         (frame-live-p frame)
                         (frame-scale-factor frame))
                    1.0))
         (display (etaf-video--instance-display-size instance))
         (cell (etaf-video--canvas-cell
                (etaf-video--instance-runtime instance) frame))
         (width (if display (car display) (max 1 (* columns (car cell)))))
         (height (if display (cdr display) (max 1 (* rows (cdr cell))))))
    (when (and (null explicit-ratio) (> ratio 1.0))
      (let* ((src (plist-get applied :src))
             (sw (and (consp src) (plist-get src :width)))
             (sh (and (consp src) (plist-get src :height)))
             (src-px (and (numberp sw) (numberp sh) (> sw 0) (> sh 0)
                          (* (float sw) sh)))
             (budget (if src-px
                         (min (float etaf-video--image-max-pixels) src-px)
                       (float etaf-video--image-max-pixels))))
        (when (> (* (float width) height ratio ratio) budget)
          (setq ratio (max 1.0 (min ratio
                                    (sqrt (/ budget
                                             (max 1.0 (* (float width) height))))))))))
    (list format
          (max 1 (round (* width ratio)))
          (max 1 (round (* height ratio)))
          (if (> ratio 0) (/ 1.0 ratio) 1.0)
          width height)))

(defun etaf-video--instance-kitty-frame-size (instance)
  "Return `(rgb24 WIDTH HEIGHT 1.0 nil nil)' sized for Kitty terminal cells."
  (let* ((applied (etaf-video--instance-applied instance))
         (columns (plist-get applied :columns))
         (rows (plist-get applied :rows))
         (caps (etaf-video--instance-kitty-caps instance))
         (cw (max 1 (or (plist-get caps :cell-width) 9)))
         (ch (max 1 (or (plist-get caps :cell-height) 18)))
         (box-w (max 2 (* columns cw)))
         (box-h (max 2 (* rows ch)))
         (src (plist-get applied :src))
         (sw (and (consp src) (plist-get src :width)))
         (sh (and (consp src) (plist-get src :height)))
         (fit-w box-w)
         (fit-h box-h))
    (when (and (numberp sw) (numberp sh) (> sw 0) (> sh 0))
      (let ((scale (min (/ (float box-w) sw) (/ (float box-h) sh))))
        (setq fit-w (max 2 (round (* sw scale)))
              fit-h (max 2 (round (* sh scale))))))
    (let ((px (* (float fit-w) fit-h))
          (budget (float etaf-video--kitty-max-pixels)))
      (when (> px budget)
        (let ((down (sqrt (/ budget px))))
          (setq fit-w (max 2 (round (* fit-w down)))
                fit-h (max 2 (round (* fit-h down)))))))
    (setq fit-w (max 2 (* 2 (/ fit-w 2)))
          fit-h (max 2 (* 2 (/ fit-h 2))))
    (list 'rgb24 fit-w fit-h 1.0 nil nil)))

(defun etaf-video--instance-frame-size (instance)
  "Return INSTANCE's `(FORMAT WIDTH HEIGHT SCALE MAX-WIDTH MAX-HEIGHT)'."
  (let* ((applied (etaf-video--instance-applied instance))
         (columns (plist-get applied :columns))
         (rows (plist-get applied :rows))
         (engine (etaf-video--instance-effective-engine instance)))
    (cond
     ((eq engine 'mpv)
      (pcase (etaf-video--instance-effective-backend instance)
        ('gpu (etaf-video--instance-pixel-frame-size instance 'gpu 1.0))
        (_ (pcase (etaf-video--instance-effective-mode instance)
             ('image (etaf-video--instance-pixel-frame-size
                      instance
                      (cond
                       ((and (image-type-available-p 'tiff)
                             (or (fboundp 'etaf-video-mpv--native-async-start)
                                 (fboundp 'etaf-video-mpv--native-render-tiff-file)))
                        'tiff-file)
                       ((and (image-type-available-p 'tiff)
                             (fboundp 'etaf-video-mpv--native-render-tiff))
                        'tiff)
                       (t 'ppm))))
             ('color (list 'rgb24 columns (* 2 rows) 1.0 nil nil))
             (_ (list 'gray columns rows 1.0 nil nil))))))
     ((eq (etaf-video--instance-effective-backend instance) 'kitty)
      (etaf-video--instance-kitty-frame-size instance))
     (t
      (pcase (etaf-video--instance-effective-mode instance)
        ('image (etaf-video--instance-pixel-frame-size instance 'mjpeg))
        ('color (list 'rgb24 columns (* 2 rows) 1.0 nil nil))
        (_ (list 'gray columns rows 1.0 nil nil)))))))

(defun etaf-video--image-ascent (frame &optional line runtime)
  "Return the image ascent percentage that keeps a row at the canvas line."
  (let* ((metrics (and runtime (etaf-runtime-mounted-p runtime)
                       (etaf-display-metrics runtime)))
         (metric-ascent (plist-get metrics :ascent)))
    (if (and (integerp metric-ascent) (<= 1 metric-ascent 100))
        metric-ascent
      (let* ((height (max 1 (or line (frame-char-height frame))))
             (font (and (display-graphic-p frame) (face-font 'default frame)))
             (info (and font (fboundp 'font-info) (font-info font)))
             (ascent (and (vectorp info) (> (length info) 9) (aref info 8)))
             (descent (and (vectorp info) (> (length info) 9) (aref info 9))))
        (if (and (numberp ascent) (numberp descent) (numberp height)
                 (> height 0) (> ascent 0) (>= descent 0))
            (min 100 (max 1 (ceiling (* 100.0 (/ (float ascent) height)))))
          82)))))

(defun etaf-video--image-grid-text (instance image &optional owner)
  "Return INSTANCE's canvas text cropping IMAGE into one cell per row."
  (let* ((applied (etaf-video--instance-applied instance))
         (rows (max 1 (or (plist-get applied :rows) 1)))
         (frame (etaf-video--instance-frame instance))
         (row-height (cdr (etaf-video--canvas-cell
                           (etaf-video--instance-runtime instance) frame)))
         (display (etaf-video--instance-display-size instance))
         (width (max 1 (or (car-safe display) 1)))
         (height (max 1 (or (cdr-safe display) row-height)))
         (text
          (mapconcat
           (lambda (row)
             (let ((y (* row row-height)))
               (if (>= y height)
                   " "
                 (propertize
                  " "
                  'display
                  (list (list 'slice 0 y width (min row-height (- height y)))
                        image)))))
           (number-sequence 0 (1- rows))
           "\n")))
    (when owner
      (put-text-property 0 (length text) 'etaf-video-canvas-owner
                         (if (etaf-video--instance-p owner)
                             (etaf-video--instance-owner-token owner)
                           owner)
                         text))
    text))

(defun etaf-video--instance-destroy-kitty (instance)
  "Release INSTANCE's Kitty video stream, if any."
  (when-let* ((stream (etaf-video--instance-kitty-stream instance)))
    (ebox-image-kitty-stream-destroy stream)
    (setf (etaf-video--instance-kitty-stream instance) nil
          (etaf-video--instance-kitty-width instance) nil
          (etaf-video--instance-kitty-height instance) nil)))

(defun etaf-video--instance-present-kitty (instance frame)
  "Present raw RGB24 FRAME into INSTANCE's Kitty stream in place."
  (let ((stream (etaf-video--instance-kitty-stream instance))
        (w (etaf-video--instance-kitty-width instance))
        (h (etaf-video--instance-kitty-height instance))
        (runtime (etaf-video--instance-runtime instance)))
    (when (and stream w h (stringp frame)
               runtime (etaf-runtime-mounted-p runtime))
      (let* ((buf (etaf-runtime-buffer runtime))
             (visible (and buf (buffer-live-p buf)
                           (get-buffer-window buf t))))
        (when visible
          (ebox-image-kitty-stream-present stream frame w h 'rgb24))))))

(defun etaf-video--flush-image-entry (entry)
  "Flush one `(IMAGE . FRAME)' ENTRY from Emacs's image cache."
  (when (consp entry)
    (let* ((spec (car entry))
           (frame (cdr entry))
           (target (if (and frame (frame-live-p frame)) frame t)))
      (when (and spec (fboundp 'image-flush)
                 (if (eq target t)
                     (cl-some #'window-system (frame-list))
                   (window-system target)))
        (image-flush spec target)))))

(defun etaf-video--instance-flush-all-images (instance)
  "Flush every cached video frame spec owned by INSTANCE."
  (when-let* ((last (etaf-video--instance-image-last instance)))
    (etaf-video--flush-image-entry last)
    (setf (etaf-video--instance-image-last instance) nil))
  (dolist (entry (etaf-video--instance-image-retired instance))
    (etaf-video--flush-image-entry entry))
  (setf (etaf-video--instance-image-retired instance) nil))

(defun etaf-video--instance-retire-image (instance image frame)
  "Record IMAGE on FRAME as INSTANCE's current frame and batch-flush old ones."
  (when-let* ((previous (etaf-video--instance-image-last instance)))
    (push previous (etaf-video--instance-image-retired instance)))
  (setf (etaf-video--instance-image-last instance)
        (and image (cons image frame)))
  (let ((retired (etaf-video--instance-image-retired instance)))
    (when (> (length retired) etaf-video--image-flush-batch)
      (dolist (old (cdr retired))
        (etaf-video--flush-image-entry old))
      (setf (etaf-video--instance-image-retired instance)
            (list (car retired))))))

(defun etaf-video--make-frame-image (instance runtime win-frame img-type frame)
  "Build an Emacs image descriptor for FRAME on INSTANCE and WIN-FRAME."
  (let ((ascent (etaf-video--image-ascent
                 win-frame
                 (cdr (etaf-video--canvas-cell runtime win-frame))
                 runtime))
        (scale (etaf-video--instance-image-scale instance))
        (max-w (etaf-video--instance-image-max-width instance))
        (max-h (etaf-video--instance-image-max-height instance)))
    (if (and (consp frame) (stringp (cadr frame)))
        (create-image (cadr frame) img-type nil
                      :id (nth 2 frame) :ascent ascent
                      :scale scale :max-width max-w :max-height max-h)
      (create-image frame img-type t
                    :ascent ascent :scale scale
                    :max-width max-w :max-height max-h))))

(defun etaf-video--instance-present-image (instance frame)
  "Map FRAME for INSTANCE's effective mode and publish it."
  (let ((runtime (etaf-video--instance-runtime instance)))
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (let* ((applied (etaf-video--instance-applied instance))
             (cell (etaf-video--instance-cell instance))
             (ref (etaf-video--instance-ref instance))
             (mode (etaf-video--instance-effective-mode instance))
             (session (etaf-video--instance-session instance))
             (win-frame (and (eq mode 'image)
                             (etaf-video--instance-frame instance)))
             (img-type (if (etaf-video-mpv--session-p session)
                           (pcase (etaf-video-mpv--session-format session)
                             ((or 'tiff 'tiff-file) 'tiff)
                             ('ppm 'pbm)
                             (_ 'jpeg))
                         'jpeg))
             (missing-file (and (eq mode 'image) (consp frame) (stringp (cadr frame))
                                (not (file-readable-p (cadr frame)))))
             (image (and (eq mode 'image) (not missing-file)
                         (etaf-video--make-frame-image
                          instance runtime win-frame img-type frame)))
             (content
              (unless missing-file
                (pcase mode
                  ('image (etaf-video--image-grid-text instance image))
                  ('color (etaf-video--color-grid-text
                           frame
                           (plist-get applied :columns)
                           (plist-get applied :rows)))
                  (_ (etaf-video--ascii-grid-text
                      frame
                      (plist-get applied :columns)
                      (plist-get applied :rows)
                      (plist-get applied :ramp)))))))
        (when content
          (setcar cell content)
          (condition-case problem
              (progn
                (etaf-runtime-update-host-content runtime ref content)
                (when image
                  (etaf-video--instance-retire-image instance image win-frame)))
            (etaf-runtime-error
             (unless (etaf-runtime-mounted-p runtime)
               (when-let* ((sess (etaf-video--instance-session instance)))
                 (etaf-video--session-destroy-any sess)
                 (setf (etaf-video--instance-session instance) nil)))
             (message "etaf-video: %s" (error-message-string problem)))))))))

(defun etaf-video--instance-present (instance frame)
  "Draw FRAME for INSTANCE through its effective backend."
  (pcase (etaf-video--instance-effective-backend instance)
    ('kitty (etaf-video--instance-present-kitty instance frame))
    (_ (etaf-video--instance-present-image instance frame))))

(provide 'etaf-media-video-render)
;;; etaf-media-video-render.el ends here
