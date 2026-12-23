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
(require 'etaf-anim)
(require 'etaf-media-probe)
(require 'etaf-media-mpv)

;; Optional C/GUI image and native libmpv functions.
(declare-function image-flush "image.c" (spec &optional frame))
(declare-function image-multi-frame-p "image.c" (image))
(declare-function image-metadata "image.c" (image &optional frame))
(declare-function font-info "font.c" (name &optional frame))
(declare-function etaf-video-mpv--native-create "etaf-video-mpv" (&optional options))
(declare-function etaf-video-mpv--native-destroy "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-command "etaf-video-mpv" (handle args))
(declare-function etaf-video-mpv--native-set-property "etaf-video-mpv" (handle name value))
(declare-function etaf-video-mpv--native-get-property "etaf-video-mpv" (handle name &optional type))
(declare-function etaf-video-mpv--native-poll-events "etaf-video-mpv" (handle))
(declare-function etaf-video-mpv--native-async-start "etaf-video-mpv" (handle prefix width height &optional max-fps))
(declare-function etaf-video-mpv--native-async-take "etaf-video-mpv" (handle))
(defvar etaf-video-ffmpeg-program)
(defvar etaf-video-render-backend)
(defvar etaf-overlay-sync-functions)

(defcustom etaf-media-autoplay-animations t
  "Whether `etaf-animated-image' starts playing automatically when mounted.
A Component passing `:autoplay t' or `:autoplay nil' overrides this default;
`:autoplay :default' (the default) follows this variable."
  :type 'boolean
  :group 'etaf)

(defconst etaf-animated-image--cache-max-frames 32
  "Maximum frame count whose decoded image descriptors stay pinned in RAM.
With single-spec pre-scaled frames, 32 frames stay compact in RAM while
avoiding repeated decoding on short loops; longer animations flush older
frame descriptors in a tiny rolling window.")

(defconst etaf-animated-image--flush-window 3
  "Number of retired frame specs kept before flushing for long animations.")

(defconst etaf-animated-image--disk-max-frames 360
  "Maximum frame count pre-extracted into the bounded PNG disk frame cache.
Longer opaque animations (> 360 frames) stream through a 12-slot
uncompressed `libmpv' TIFF ring when available.")

(defconst etaf-animated-image--disk-lru-limit 24
  "Maximum cached pre-scaled animation directories retained on disk.")

(defconst etaf-animated-image--disk-byte-limit (* 512 1024 1024)
  "Maximum aggregate bytes retained across pre-scaled animation cache dirs.")

(defconst etaf-animated-image--scroll-pause-seconds 0.14
  "Seconds to defer frame presentation after a buffer scroll event.")

(defconst etaf-animated-image--default-delay 0.1
  "Fallback frame delay in seconds when an animation omits delay metadata.")

(defconst etaf-animated-image--stream-ring-slots 12
  "Number of rotating TIFF files used by the ultra-long streaming backend.")

(defconst etaf-animated-image--stream-max-pixels 1600000
  "Maximum physical pixel budget per frame for the libmpv streaming ring.")

(defconst etaf-animated-image--gpu-max-active 4
  "Maximum concurrent native GPU surfaces allocated to inline animations.")

(defconst etaf-animated-image--gpu-min-frames 16
  "Frame-count threshold above which opaque inline animations prefer GPU.")

(defconst etaf-animated-image--gpu-min-pixels 16384
  "Pixel-area threshold above which opaque inline animations prefer GPU.")

(defvar etaf-animated-image--gpu-in-sync nil
  "Re-entrancy guard for native GPU geometry sync callbacks.")

(defvar etaf-animated-image--instances (make-hash-table :test #'eq)
  "Mounted `etaf-animated-image' instances keyed by HANDLE symbol.")

(defvar etaf-animated-image--buffer-instances (make-hash-table :test #'eq)
  "Mounted `etaf-animated-image' instances grouped by live Emacs buffer.")

(defvar etaf-animated-image--buffer-scroll-until (make-hash-table :test #'eq)
  "Per-buffer timestamp until which scroll-burst presentation pause stays active.")

(defvar etaf-animated-image--buffer-wake-timers (make-hash-table :test #'eq)
  "Per-buffer debounced one-shot wake timers after scrolling or window changes.")

(defvar etaf-animated-image--buffer-win-starts (make-hash-table :test #'eq)
  "Last observed `window-start' per animation buffer for O(1) jump detection.")

(defvar etaf-animated-image--watchdog-timer nil
  "Low-frequency watchdog waking sleeping animations after programmatic jumps.")

(defvar etaf-animated-image--extract-pending (make-hash-table :test #'equal)
  "In-flight async ffmpeg extraction callback lists keyed by cache directory.")

(defvar etaf-animated-image--global-hook-active nil
  "Non-nil while global visibility hooks are attached for animations.")

(defvar etaf-animated-image--in-present nil
  "Non-nil while `etaf-animated-image' is publishing its own frame text.")

(defvar etaf-animated-image--id-counter 0
  "Monotonic counter for unique retained Host canvas IDs.")

(defvar etaf-animated-image--stream-counter 0
  "Monotonic counter for unique streaming TIFF ring prefixes.")

(cl-defstruct (etaf-anim--inst
               (:conc-name etaf-animated-image--instance-)
               (:constructor etaf-animated-image--instance--make)
               (:predicate etaf-animated-image--instance-p)
               (:copier nil))
  "Mounted state owned by one `etaf-animated-image' Component instance."
  handle ref cell sources runtime applied
  path data img-type frame-count delays width height has-alpha
  loaded-p playing loop speed ended frame-index accum
  clock-ref graphic-p
  frame-dir frame-ext frame-img-type frame-scale frame-padded-p
  frame-exact-size-p
  extract-token
  stream-ctx stream-prefix stream-timer stream-vis-paused stream-last-seq
  stream-frame-scale stream-padded-p stream-exact-size-p
  gpu-handle gpu-ctx gpu-visible gpu-paused-for-vis gpu-occluded gpu-timer
  gpu-snap-seq gpu-snap-image
  span-rev span-list span-beg span-end host-synced
  frame-cache retired-images last-image on-ended)

(defun etaf-animated-image--next-id ()
  "Return a unique canvas Host ID string."
  (format "etaf-anim-canvas-%d" (cl-incf etaf-animated-image--id-counter)))

(defun etaf-animated-image--instance-for (handle)
  "Return the mounted `etaf-animated-image' instance for HANDLE."
  (unless (and handle (symbolp handle))
    (user-error "Animation handle must be a symbol: %S" handle))
  (or (gethash handle etaf-animated-image--instances)
      (user-error "No mounted etaf-animated-image for handle %S" handle)))

(defun etaf-animated-image--ffmpeg-program ()
  "Return executable path for ffmpeg, or nil when unavailable."
  (executable-find (or (and (boundp 'etaf-video-ffmpeg-program)
                            (stringp etaf-video-ffmpeg-program)
                            etaf-video-ffmpeg-program)
                       "ffmpeg")))

(defun etaf-animated-image--cache-root ()
  "Return canonical root directory for pre-scaled animation frame caches."
  (expand-file-name "etaf-anim-frames"
                    (file-truename temporary-file-directory)))

(defun etaf-animated-image--control-value (source)
  "Read control SOURCE (plain value or reactive ref/computed)."
  (if (or (etaf-ref-p source) (etaf-computed-p source))
      (etaf-value source)
    source))

(defun etaf-animated-image--read-inputs (instance)
  "Read tracked prop inputs of INSTANCE as a plist."
  (let ((s (etaf-animated-image--instance-sources instance)))
    (list :src (etaf-value (plist-get s :src))
          :columns (etaf-value (plist-get s :columns))
          :rows (etaf-value (plist-get s :rows))
          :loop (and (etaf-animated-image--control-value
                      (etaf-value (plist-get s :loop)))
                     t)
          :speed (etaf-animated-image--control-value
                  (etaf-value (plist-get s :speed)))
          :background (etaf-value (plist-get s :background))
          :inset (etaf-value (plist-get s :inset)))))

(defun etaf-animated-image--buffer (instance)
  "Return live buffer owning INSTANCE, or nil."
  (let* ((rt (etaf-animated-image--instance-runtime instance))
         (buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt))))
    (and buf (buffer-live-p buf) buf)))

(defun etaf-animated-image--frame (instance)
  "Return the Emacs frame showing INSTANCE's buffer, or `selected-frame'."
  (let* ((buf (etaf-animated-image--buffer instance))
         (win (and buf (get-buffer-window buf t))))
    (if win (window-frame win) (selected-frame))))

(defun etaf-animated-image--display-metrics (runtime)
  "Return `etaf-display-metrics' for RUNTIME's live buffer, or current metrics."
  (let ((buf (and runtime (etaf-runtime-mounted-p runtime)
                  (etaf-runtime-buffer runtime))))
    (if (and buf (buffer-live-p buf))
        (with-current-buffer buf (etaf-display-metrics))
      (etaf-display-metrics))))

(defun etaf-animated-image--cell-size (runtime frame)
  "Return `(CHAR-WIDTH . LINE-HEIGHT)' for RUNTIME on FRAME."
  (let ((m (etaf-animated-image--display-metrics runtime))
        (live-frame (and frame (frame-live-p frame) frame)))
    (cons (max 1 (or (and m (plist-get m :char-width))
                     (and live-frame (frame-char-width live-frame))
                     8))
          (max 1 (or (and m (plist-get m :line-height))
                     (and live-frame (frame-char-height live-frame))
                     16)))))

(defun etaf-animated-image--ascent (runtime frame)
  "Return baseline ascent percentage for RUNTIME on FRAME."
  (let* ((m (etaf-animated-image--display-metrics runtime))
         (m-asc (and m (integerp (plist-get m :line-height))
                     (>= (plist-get m :line-height) 10)
                     (plist-get m :ascent))))
    (or (and (integerp m-asc) (>= m-asc 1) (<= m-asc 100) m-asc)
        (when (and frame (frame-live-p frame) (display-graphic-p frame)
                   (fboundp 'font-info))
          (when-let* ((font (face-font 'default frame))
                      (info (font-info font frame)))
            (let ((ascent (and (vectorp info) (> (length info) 8) (aref info 8)))
                  (height (and (vectorp info) (> (length info) 3) (aref info 3))))
              (when (and (numberp ascent) (numberp height) (> height 0) (> ascent 0))
                (min 100 (max 1 (ceiling (* 100.0 (/ (float ascent) height)))))))))
        82)))

(defun etaf-animated-image--geometry (instance)
  "Return geometry plist for INSTANCE on its current frame."
  (let* ((runtime (etaf-animated-image--instance-runtime instance))
         (applied (etaf-animated-image--instance-applied instance))
         (frame (etaf-animated-image--frame instance))
         (cols (max 1 (or (plist-get applied :columns) 1)))
         (rows (max 1 (or (plist-get applied :rows) 1)))
         (cell (etaf-animated-image--cell-size runtime frame))
         (cw (car cell))
         (ch (cdr cell))
         (inset (plist-get applied :inset))
         (top (if (consp inset)
                  (min (max 0 (car inset)) (max 0 (1- ch)))
                0))
         (bottom (if (consp inset)
                     (min (max 0 (cdr inset)) (max 0 (1- ch)))
                   0))
         (w (* cols cw))
         (full-h (* rows ch))
         (h (max 1 (- full-h top bottom)))
         (ascent (etaf-animated-image--ascent runtime frame)))
    (list :frame frame :cols cols :rows rows :cw cw :ch ch
          :top top :bottom bottom :w w :h h :full-h full-h
          :ascent ascent :bg (plist-get applied :background))))

(defun etaf-animated-image--placeholder-text (instance)
  "Return lightweight blank rows preserving canvas geometry before activation."
  (let* ((applied (etaf-animated-image--instance-applied instance))
         (rows (max 1 (or (plist-get applied :rows) 1)))
         (text (mapconcat #'identity (make-list rows " ") "\n")))
    (put-text-property 0 (length text) 'etaf-anim-owner instance text)
    text))

;;;; Image descriptor cache & flush helpers

(defun etaf-animated-image--flush-entry (entry)
  "Flush one `(SPEC-OR-SPECS . FRAME)' ENTRY from Emacs's image cache."
  (when (consp entry)
    (let* ((specs (car entry))
           (frame (cdr entry))
           (target (if (and frame (frame-live-p frame)) frame t)))
      (when (and specs (fboundp 'image-flush))
        (if (eq (car-safe specs) 'image)
            (image-flush specs target)
          (dolist (spec specs)
            (when (eq (car-safe spec) 'image)
              (image-flush spec target))))))))

(defun etaf-animated-image--flush-all (instance)
  "Release every cached or retired image descriptor owned by INSTANCE."
  (when-let* ((cache (etaf-animated-image--instance-frame-cache instance)))
    (dotimes (i (length cache))
      (when-let* ((entry (aref cache i)))
        (etaf-animated-image--flush-entry (car entry))
        (aset cache i nil))))
  (when-let* ((last (etaf-animated-image--instance-last-image instance)))
    (etaf-animated-image--flush-entry last)
    (setf (etaf-animated-image--instance-last-image instance) nil))
  (dolist (entry (etaf-animated-image--instance-retired-images instance))
    (etaf-animated-image--flush-entry entry))
  (setf (etaf-animated-image--instance-retired-images instance) nil))

(defun etaf-animated-image--retire-image (instance image frame)
  "Keep previous frame live and flush older specs promptly to bound RSS."
  (when-let* ((prev (etaf-animated-image--instance-last-image instance)))
    (push prev (etaf-animated-image--instance-retired-images instance)))
  (setf (etaf-animated-image--instance-last-image instance)
        (and image (cons image frame)))
  (let ((retired (etaf-animated-image--instance-retired-images instance)))
    (when (> (length retired) etaf-animated-image--flush-window)
      (dolist (old (cdr retired))
        (etaf-animated-image--flush-entry old))
      (setf (etaf-animated-image--instance-retired-images instance)
            (list (car retired))))))

;;;; Slice display construction

(defun etaf-animated-image--slice-with-ascent (image ascent-pct)
  "Return IMAGE descriptor adjusted to ASCENT-PCT while sharing its payload."
  (let* ((props (copy-sequence (cdr image)))
         (cur (plist-get props :ascent)))
    (if (equal cur ascent-pct)
        image
      (cons 'image (plist-put props :ascent ascent-pct)))))

(defun etaf-animated-image--slice-display (image width y slice-h ascent cell-h inset)
  "Return (DISPLAY . EXTRA-IMAGE) for a WIDTH-pixel slice of IMAGE.
Matches `ebox-image--slice': prefers zero-`raise' `:ascent' alignment so
box `:overline' and `:underline' borders stay locked to row edges."
  (let ((slice (list 'slice 0 y width slice-h)))
    (if (= slice-h cell-h)
        (cons (list slice image) nil)
      (let* ((font-ascent (floor (* cell-h ascent) 100))
             (want (if (eq inset 'bottom)
                       font-ascent
                     (- slice-h (- cell-h font-ascent))))
             (pct (and (> slice-h 0)
                       (>= want 0)
                       (<= want slice-h)
                       (let ((r (round (/ (* 100.0 want) slice-h))))
                         (if (= (floor (* slice-h r) 100) want)
                             r
                           (ceiling (* 100 want) slice-h))))))
        (if (and pct
                 (<= 0 pct 100)
                 (= (floor (* slice-h pct) 100) want))
            (let ((adj (etaf-animated-image--slice-with-ascent image pct)))
              (cons (list slice adj) (unless (eq adj image) adj)))
          (let ((own (floor (* slice-h ascent) 100)))
            (cons (list (list 'raise (/ (float (- want own)) cell-h)) slice image)
                  nil)))))))

(defun etaf-animated-image--slice-text
    (instance image rows cell-h width height ascent top bottom &optional padded-p)
  "Return `(TEXT SPECS . ROW-DISPS)' for ROWS-line sliced display of IMAGE.
ROW-DISPS is a vector of length ROWS containing each row's `display' property
so steady-state frame advances can update buffer properties in place without
re-running full Ebox layout.  When PADDED-P is non-nil, IMAGE already includes
TOP and BOTTOM transparent or background inset pixels so every row uses full
CELL-H slices sharing one single `image' descriptor."
  (let* ((specs (list image))
         (row-disps (make-vector rows nil))
         (text
          (if padded-p
              (mapconcat
               (lambda (row)
                 (let ((disp (list (list 'slice 0 (* row cell-h) width cell-h)
                                   image)))
                   (aset row-disps row disp)
                   (propertize " " 'display disp)))
               (number-sequence 0 (1- rows))
               "\n")
            (mapconcat
             (lambda (row)
               (let* ((start (max 0 (- (* row cell-h) top)))
                      (end (min height (- (* (1+ row) cell-h) top)))
                      (slice-h (- end start)))
                 (if (<= slice-h 0)
                     " "
                   (let ((res (etaf-animated-image--slice-display
                               image width start slice-h ascent cell-h
                               (and (= row (1- rows)) (> bottom 0) 'bottom))))
                     (when (cdr res)
                       (push (cdr res) specs))
                     (aset row-disps row (car res))
                     (propertize " " 'display (car res))))))
             (number-sequence 0 (1- rows))
             "\n"))))
    (put-text-property 0 (length text) 'etaf-anim-owner instance text)
    (cons text (cons specs row-disps))))

;;;; Bounded LRU disk frame cache (Tier 1: async ffmpeg pre-scaling)

(defun etaf-animated-image--dir-bytes (dir)
  "Return total regular-file bytes directly inside DIR."
  (let ((total 0))
    (when (file-directory-p dir)
      (dolist (entry (condition-case nil
                         (directory-files-and-attributes dir t "\\`[^.]")
                       (file-error nil)))
        (let ((size (file-attribute-size (cdr entry))))
          (when (integerp size)
            (setq total (+ total size))))))
    total))

(defun etaf-animated-image--prune-disk-cache ()
  "Evict oldest cached animation directories beyond count or byte limits."
  (let ((root (etaf-animated-image--cache-root)))
    (when (file-directory-p root)
      (let* ((entries
              (cl-loop for name in (directory-files root t "\\`[^.]")
                       when (file-directory-p name)
                       collect (let* ((marker (expand-file-name ".ready" name))
                                      (attrs (or (file-attributes marker)
                                                 (file-attributes name)))
                                      (mt (and attrs (file-attribute-modification-time attrs))))
                                 (list name
                                       (if mt (float-time mt) 0.0)
                                       (etaf-animated-image--dir-bytes name)))))
             (total-bytes (cl-loop for e in entries sum (nth 2 e)))
             (count (length entries)))
        (when (or (> count etaf-animated-image--disk-lru-limit)
                  (> total-bytes etaf-animated-image--disk-byte-limit))
          (setq entries (sort entries (lambda (a b) (< (nth 1 a) (nth 1 b)))))
          (while (and entries
                      (or (> count etaf-animated-image--disk-lru-limit)
                          (> total-bytes etaf-animated-image--disk-byte-limit)))
            (let* ((victim (pop entries))
                   (dir (nth 0 victim))
                   (bytes (nth 2 victim)))
              (unless (gethash dir etaf-animated-image--extract-pending)
                (condition-case nil (delete-directory dir t) (file-error nil))
                (setq count (1- count)
                      total-bytes (max 0 (- total-bytes bytes)))))))))))

(defun etaf-animated-image--read-ready-count (dir)
  "Return cached frame count from DIR/.ready, or nil when not ready."
  (let ((marker (expand-file-name ".ready" dir)))
    (when (file-readable-p marker)
      (condition-case nil
          (let ((n (string-to-number
                    (string-trim
                     (with-temp-buffer
                       (insert-file-contents marker)
                       (buffer-string))))))
            (when (> n 0)
              (condition-case nil (set-file-times marker) (file-error nil))
              n))
        (file-error nil)))))

(defun etaf-animated-image--normalize-hex (color)
  "Return COLOR as `#RRGGBB' when resolvable, or nil."
  (when (and (stringp color) (not (string-empty-p color)))
    (cond
     ((string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" color)
      (downcase color))
     ((fboundp 'color-values)
      (when-let* ((rgb (color-values color)))
        (format "#%02x%02x%02x"
                (ash (nth 0 rgb) -8)
                (ash (nth 1 rgb) -8)
                (ash (nth 2 rgb) -8)))))))

(defun etaf-animated-image--frame-dpr (frame)
  "Return backing pixel ratio (>= 1.0) for FRAME."
  (let ((sf (and (fboundp 'frame-scale-factor)
                 (frame-live-p frame)
                 (frame-scale-factor frame))))
    (if (and (numberp sf) (> sf 1.0)) (float sf) 1.0)))

(defun etaf-animated-image--start-disk-extract (instance)
  "Ensure HiDPI-sharp PNG frames exist on disk for INSTANCE asynchronously.
Always uses PNG (never JPEG) because Emacs's `libpng' decodes once into a
cached bitmap across all row slices, whereas macOS CoreGraphics re-decodes
sliced JPEGs on every row draw.  Matches the frame's physical Retina
pixel ratio (`frame-scale-factor') via Lanczos downscaling when the source
is larger than the physical target, and preserves exact native source pixels
without upscaling when the source is smaller than the physical target."
  (let* ((path (etaf-animated-image--instance-path instance))
         (ffmpeg (etaf-animated-image--ffmpeg-program)))
    (when (and path ffmpeg (not noninteractive)
               (etaf-animated-image--instance-graphic-p instance))
      (let* ((geom (etaf-animated-image--geometry instance))
             (frame (plist-get geom :frame))
             (w (plist-get geom :w))
             (h (plist-get geom :h))
             (full-h (plist-get geom :full-h))
             (top (plist-get geom :top))
             (bottom (plist-get geom :bottom))
             (has-inset (or (> top 0) (> bottom 0)))
             (dpr (etaf-animated-image--frame-dpr frame))
             (phys-w (max 1 (round (* w dpr))))
             (phys-h (max 1 (round (* h dpr))))
             (phys-full-h (max 1 (round (* full-h dpr))))
             (phys-top (round (* top dpr)))
             (src-w (etaf-animated-image--instance-width instance))
             (src-h (etaf-animated-image--instance-height instance))
             (known-src (and (integerp src-w) (> src-w 0)
                             (integerp src-h) (> src-h 0)))
             (ext "png")
             (img-type 'png)
             (padded-p has-inset)
             (attrs (file-attributes path))
             (true (condition-case nil (file-truename path) (file-error path)))
             (fsize (and attrs (file-attribute-size attrs)))
             (fmtime (and attrs (file-attribute-modification-time attrs)))
             (scale 1.0)
             (exact-size-p nil)
             (vf nil)
             (key-str nil))
        (cond
         ;; Regime A: Source meets or exceeds physical Retina target size ->
         ;; Lanczos-downscale to exact physical pixels for zero CoreGraphics
         ;; per-draw resampling and razor-sharp HiDPI rendering.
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
                                  true fsize fmtime
                                  phys-w phys-h phys-w phys-full-h phys-top
                                  (if padded-p "pad" "raw")))))
         ;; Regime B1: Source fits inside physical Retina target -> extract
         ;; native pixels untouched (no upscaling, no swscale blur); without
         ;; inset keeps indexed pal8 PNGs and shares one cache across sizes.
         ((and (<= src-w phys-w) (<= src-h phys-h))
          (setq scale 1.0
                exact-size-p nil)
          (if padded-p
              (let* ((pad-top (round (* top (/ (float src-h) (max 1 h)))))
                     (pad-bot (round (* bottom (/ (float src-h) (max 1 h)))))
                     (out-full-h (+ src-h pad-top pad-bot)))
                (setq vf (format "format=rgba,pad=%d:%d:0:%d:color=black@0.0"
                                 src-w out-full-h pad-top)
                      key-str (format "v4:native-pad:%s:%S:%S:%dx%d:%d"
                                      true fsize fmtime src-w out-full-h pad-top)))
            (setq vf nil
                  key-str (format "v4:native:%s:%S:%S" true fsize fmtime))))
         ;; Regime B2: Only one axis exceeds physical target -> proportionally
         ;; downscale with Lanczos to fit inside physical target.
         (t
          (let* ((fit-ratio (min (/ (float phys-w) src-w)
                                 (/ (float phys-h) src-h)))
                 (out-w (max 1 (round (* src-w fit-ratio))))
                 (out-h (max 1 (round (* src-h fit-ratio)))))
            (setq scale 1.0
                  exact-size-p nil)
            (if padded-p
                (let* ((pad-top (round (* top (/ (float out-h) (max 1 h)))))
                       (pad-bot (round (* bottom (/ (float out-h) (max 1 h)))))
                       (out-full-h (+ out-h pad-top pad-bot)))
                  (setq vf (format "scale=%d:%d:flags=lanczos,format=rgba,pad=%d:%d:0:%d:color=black@0.0"
                                   out-w out-h out-w out-full-h pad-top)
                        key-str (format "v4:fit-pad:%s:%S:%S:%dx%d:%dx%d:%d"
                                        true fsize fmtime
                                        out-w out-h out-w out-full-h pad-top)))
              (setq vf (format "scale=%d:%d:flags=lanczos" out-w out-h)
                    key-str (format "v4:fit:%s:%S:%S:%dx%d"
                                    true fsize fmtime out-w out-h))))))
        (let* ((dir (expand-file-name (sha1 key-str) (etaf-animated-image--cache-root)))
               (token (cl-incf (etaf-animated-image--instance-extract-token instance)))
               (apply-ready
                (lambda (ready-count)
                  (when (and (eql token (etaf-animated-image--instance-extract-token instance))
                             (etaf-animated-image--buffer instance))
                    (etaf-animated-image--flush-all instance)
                    (setf (etaf-animated-image--instance-frame-dir instance) dir
                          (etaf-animated-image--instance-frame-ext instance) ext
                          (etaf-animated-image--instance-frame-img-type instance) img-type
                          (etaf-animated-image--instance-frame-scale instance) scale
                          (etaf-animated-image--instance-frame-padded-p instance) padded-p
                          (etaf-animated-image--instance-frame-exact-size-p instance) exact-size-p
                          (etaf-animated-image--instance-frame-count instance) (max 1 ready-count)
                          (etaf-animated-image--instance-frame-cache instance)
                          (when (<= ready-count etaf-animated-image--cache-max-frames)
                            (make-vector (max 1 ready-count) nil)))
                    ;; Free raw unibyte file bytes once disk frames are active.
                    (setf (etaf-animated-image--instance-data instance) nil)
                    (let ((cur (min (etaf-animated-image--instance-frame-index instance)
                                    (max 0 (1- ready-count)))))
                      (etaf-animated-image--present instance cur t))
                    (when (and (etaf-animated-image--instance-playing instance)
                               (> ready-count 1)
                               (etaf-animated-image--visible-p instance))
                      (etaf-animated-image--ensure-clock instance))))))
          (if-let* ((cached-count (etaf-animated-image--read-ready-count dir)))
              (funcall apply-ready cached-count)
            (let ((existing (gethash dir etaf-animated-image--extract-pending)))
              (if existing
                  (puthash dir (cons apply-ready existing)
                           etaf-animated-image--extract-pending)
                (let ((root (etaf-animated-image--cache-root)))
                  (unless (file-directory-p root)
                    (condition-case nil (make-directory root t) (file-error nil)))
                  (etaf-animated-image--prune-disk-cache)
                  (let ((tmp-dir (concat dir ".part-" (number-to-string (emacs-pid))
                                         "-" (number-to-string token))))
                    (when (file-directory-p tmp-dir)
                      (condition-case nil (delete-directory tmp-dir t) (file-error nil)))
                    (condition-case nil (make-directory tmp-dir t) (file-error nil))
                    (when (file-directory-p tmp-dir)
                      (puthash dir (list apply-ready)
                               etaf-animated-image--extract-pending)
                      (let* ((pattern (expand-file-name "f%05d.png" tmp-dir))
                             (cmd (append
                                   (list ffmpeg "-y" "-hide_banner" "-loglevel" "error"
                                         "-i" path "-fps_mode" "passthrough")
                                   (when vf (list "-vf" vf))
                                   (list "-compression_level" "1" pattern))))
                        (condition-case nil
                            (make-process
                             :name "etaf-anim-decode"
                             :command cmd
                             :buffer nil
                             :connection-type 'pipe
                             :noquery t
                             :sentinel
                             (lambda (proc _ev)
                               (when (memq (process-status proc) '(exit signal))
                                 (let ((cbs (gethash dir etaf-animated-image--extract-pending))
                                       (n 0))
                                   (remhash dir etaf-animated-image--extract-pending)
                                   (when (and (eq (process-status proc) 'exit)
                                              (zerop (process-exit-status proc))
                                              (file-directory-p tmp-dir))
                                     (setq n (length (directory-files
                                                      tmp-dir nil "\\`f[0-9]+\\.png\\'")))
                                     (when (> n 0)
                                       (condition-case nil
                                           (progn
                                             (when (file-directory-p dir)
                                               (delete-directory dir t))
                                             (rename-file tmp-dir dir t)
                                             (when (file-directory-p dir)
                                               (write-region (format "%d\n" n) nil
                                                             (expand-file-name ".ready" dir)
                                                             nil 'silent)))
                                         (file-error nil))))
                                   (when (file-directory-p tmp-dir)
                                     (condition-case nil (delete-directory tmp-dir t)
                                       (file-error nil)))
                                   (when (> n 0)
                                     (dolist (cb (nreverse cbs))
                                       (when (functionp cb) (funcall cb n))))))))
                          (file-error
                           (remhash dir etaf-animated-image--extract-pending)
                           (when (file-directory-p tmp-dir)
                             (condition-case nil (delete-directory tmp-dir t)
                               (file-error nil)))))))))))))))))

;;;; Tier 0: Hardware-accelerated native GPU surface (libmpv + platform GPU layer)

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
  "Return non-nil when INSTANCE should render on the native GPU overlay layer.
Child-frame previews (such as `etaf-media-viewer') always prefer GPU for
opaque animations.  Inline scrolling documents require hardware viewport
clipping and reserve GPU surfaces for content-sized or multi-frame animations
within the active surface budget; tiny icons, transparent alpha animations,
and hosts without `libmpv' GPU fall back cleanly to the HiDPI PNG slice
pipeline."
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

(defun etaf-animated-image--publish-host (instance text)
  "Write TEXT to INSTANCE's mounted Host cell without recursing into flush hooks."
  (let ((rt (etaf-animated-image--instance-runtime instance)))
    (setcar (etaf-animated-image--instance-cell instance) text)
    (when (and rt (etaf-runtime-mounted-p rt))
      (condition-case nil
          (let ((etaf-animated-image--in-present t))
            (etaf-runtime-update-host-content
             rt (etaf-animated-image--instance-ref instance) text))
        (etaf-runtime-error nil)))))

(defun etaf-animated-image--gpu-set-placeholder (instance)
  "Restore lightweight owner-tagged blank rows under GPU INSTANCE."
  (setf (etaf-animated-image--instance-host-synced instance) nil)
  (etaf-animated-image--publish-host
   instance (etaf-animated-image--placeholder-text instance)))

(defun etaf-animated-image--gpu-enter-occluded (instance frame)
  "Hide GPU layer and paint a zero-disk GPU snapshot underneath overlays."
  (etaf-animated-image--gpu-hide instance)
  (when-let* ((gpu (etaf-animated-image--instance-gpu-handle instance))
              (rt (etaf-animated-image--instance-runtime instance))
              ((etaf-runtime-mounted-p rt)))
    (let* ((geom (etaf-animated-image--geometry instance))
           (w (plist-get geom :w))
           (h (plist-get geom :h))
           (rows (plist-get geom :rows))
           (ch (plist-get geom :ch))
           (top (plist-get geom :top))
           (bottom (plist-get geom :bottom))
           (ascent (plist-get geom :ascent))
           (dpr (etaf-animated-image--frame-dpr frame))
           (snap-w (max 1 (round (* w dpr))))
           (snap-h (max 1 (round (* h dpr))))
           (seq (1+ (or (etaf-animated-image--instance-gpu-snap-seq instance) 0)))
           (tiff (and (image-type-available-p 'tiff)
                      (etaf-video-mpv--gpu-snapshot-tiff gpu snap-w snap-h))))
      (if tiff
          (let* ((img (create-image tiff 'tiff t
                                    :id seq :width w :height h
                                    :ascent ascent :scale 1.0 :margin 0))
                 (sliced (etaf-animated-image--slice-text
                          instance img rows ch w h ascent top bottom nil)))
            (etaf-animated-image--gpu-clear-snapshot instance)
            (setf (etaf-animated-image--instance-gpu-snap-seq instance) seq
                  (etaf-animated-image--instance-gpu-snap-image instance)
                  (cons (cadr sliced) frame))
            (etaf-animated-image--publish-host instance (car sliced)))
        ;; Fallback to static frame 0 when GPU snapshot readback is unavailable.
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
       ((null buf)
        (etaf-animated-image--gpu-destroy instance))
       ((eq (etaf-animated-image--instance-gpu-visible instance) 'hidden)
        (etaf-animated-image--sync-watchdog))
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

(defun etaf-animated-image--gpu-sync (instance &optional known-win)
  "Synchronize INSTANCE's native GPU overlay rect, clip box and occlusion.
When KNOWN-WIN is a live window displaying INSTANCE's buffer, reuse it directly
without scanning all frames."
  (when-let* ((ctx (etaf-animated-image--instance-gpu-ctx instance)))
    (let* ((rt (etaf-animated-image--instance-runtime instance))
           (buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt)))
           (win (if (and known-win (window-live-p known-win)
                         buf (eq (window-buffer known-win) buf))
                    known-win
                  (and buf (buffer-live-p buf) (get-buffer-window buf t))))
           (frame (and win (window-frame win)))
           (vis-frame (and frame (frame-live-p frame)
                           (display-graphic-p frame)
                           (frame-visible-p frame))))
      (if (not vis-frame)
          (progn
            (etaf-animated-image--gpu-hide instance)
            (etaf-animated-image--gpu-stop-timer instance)
            (unless (etaf-animated-image--instance-gpu-paused-for-vis instance)
              (setf (etaf-animated-image--instance-gpu-paused-for-vis instance) t)
              (etaf-video-mpv--native-set-property ctx "pause" t)))
        (let* ((geom (etaf-animated-image--geometry instance))
               (spans (etaf-animated-image--cached-spans instance rt buf))
               (rect (and spans
                          (etaf-video-mpv--gpu-window-rect
                           win buf spans
                           (plist-get geom :w) (plist-get geom :full-h)
                           (plist-get geom :ch)
                           (plist-get geom :top) (plist-get geom :bottom))))
               (is-child (and (frame-parent frame) t))
               (anchor-beg (and rect (nth 8 rect)))
               (occluded
                (and rect
                     (or (and (not is-child)
                              (fboundp 'etaf-runtime-overlay-active-p)
                              (etaf-runtime-overlay-active-p rt))
                         (and (integerp anchor-beg)
                              (with-current-buffer buf
                                (and (< anchor-beg (point-max))
                                     (not (eq (get-text-property anchor-beg 'etaf-anim-owner)
                                              instance)))))))))
          (cond
           ((null rect)
            (etaf-animated-image--gpu-hide instance)
            (etaf-animated-image--gpu-stop-timer instance)
            (unless (etaf-animated-image--instance-gpu-paused-for-vis instance)
              (setf (etaf-animated-image--instance-gpu-paused-for-vis instance) t)
              (etaf-video-mpv--native-set-property ctx "pause" t))
            (etaf-animated-image--sync-watchdog))
           (occluded
            (etaf-animated-image--gpu-stop-timer instance)
            (unless (etaf-animated-image--instance-gpu-paused-for-vis instance)
              (setf (etaf-animated-image--instance-gpu-paused-for-vis instance) t)
              (etaf-video-mpv--native-set-property ctx "pause" t))
            (unless (etaf-animated-image--instance-gpu-occluded instance)
              (setf (etaf-animated-image--instance-gpu-occluded instance) t)
              (etaf-animated-image--gpu-enter-occluded instance frame)))
           (t
            (when (etaf-animated-image--instance-gpu-occluded instance)
              (setf (etaf-animated-image--instance-gpu-occluded instance) nil
                    (etaf-animated-image--instance-span-rev instance) nil)
              (etaf-animated-image--gpu-leave-occluded instance)
              (setq spans (etaf-animated-image--cached-spans instance rt buf)
                    rect (and spans
                              (etaf-video-mpv--gpu-window-rect
                               win buf spans
                               (plist-get geom :w) (plist-get geom :full-h)
                               (plist-get geom :ch)
                               (plist-get geom :top) (plist-get geom :bottom)))))
            (when rect
              (let* ((gpu (etaf-animated-image--instance-gpu-handle instance))
                     (clip (list (nth 4 rect) (nth 5 rect)
                                 (nth 6 rect) (nth 7 rect))))
                (setf (etaf-animated-image--instance-gpu-visible instance) 'visible)
                (etaf-video-mpv--gpu-configure
                 gpu frame
                 (nth 0 rect) (nth 1 rect) (nth 2 rect) (nth 3 rect)
                 t clip)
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
      ;; Nudge frame 1 display right after async decode completes (important
      ;; when mounted paused so the first frame paints immediately).
      (dolist (delay '(0.04 0.16))
        (run-at-time delay nil
                     (lambda (inst g)
                       (when (eq (etaf-animated-image--instance-gpu-handle inst) g)
                         (etaf-animated-image--gpu-sync inst)
                         (etaf-video-mpv--gpu-redraw g)))
                     instance gpu))
      t)))

;;;; Ultra-long animation streaming backend (Tier 2: 12-slot libmpv TIFF ring)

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
    (dotimes (slot etaf-animated-image--stream-ring-slots)
      (let ((f (format "%s-%d.tif" prefix slot)))
        (when (file-exists-p f)
          (condition-case nil (delete-file f) (file-error nil))))))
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
           (rows (plist-get geom :rows))
           (ch (plist-get geom :ch))
           (w (plist-get geom :w))
           (h (plist-get geom :h))
           (top (plist-get geom :top))
           (bottom (plist-get geom :bottom))
           (ascent (plist-get geom :ascent))
           (scale (or (etaf-animated-image--instance-stream-frame-scale instance) 1.0))
           (padded (etaf-animated-image--instance-stream-padded-p instance))
           (exact-p (etaf-animated-image--instance-stream-exact-size-p instance))
           (full-h (plist-get geom :full-h))
           (logical-h (if padded full-h h))
           (img (if exact-p
                    (create-image path 'tiff nil
                                  :id seq :ascent ascent :scale scale :margin 0
                                  :max-width w :max-height logical-h)
                  (create-image path 'tiff nil
                                :id seq :width w :height logical-h
                                :ascent ascent :scale 1.0 :margin 0)))
           (sliced (etaf-animated-image--slice-text
                    instance img rows ch w h ascent top bottom padded))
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
            (condition-case nil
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
       ((null buf)
        (etaf-animated-image--stream-destroy instance))
       ((not (etaf-animated-image--visible-p instance))
        ;; Sleep at 0 Hz while scrolled off screen or hidden.
        (unless (etaf-animated-image--instance-stream-vis-paused instance)
          (setf (etaf-animated-image--instance-stream-vis-paused instance) t)
          (etaf-video-mpv--native-set-property ctx "pause" t))
        (etaf-animated-image--sync-watchdog))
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
         (dpr (etaf-animated-image--frame-dpr frame))
         (src-w (etaf-animated-image--instance-width instance))
         (src-h (etaf-animated-image--instance-height instance))
         (ratio dpr)
         (_ (when (and (integerp src-w) (> src-w 0)
                       (integerp src-h) (> src-h 0))
              (setq ratio (min ratio
                               (max 1.0 (/ (float src-w) (max 1 w)))
                               (max 1.0 (/ (float src-h) (max 1 h)))))))
         (logical-h (if padded full-h h))
         (_ (let ((px (* (float w) (max 1 logical-h) ratio ratio)))
              (when (> px etaf-animated-image--stream-max-pixels)
                (setq ratio (max 1.0 (min ratio
                                          (sqrt (/ (float etaf-animated-image--stream-max-pixels)
                                                   (max 1.0 (* (float w) (max 1 logical-h)))))))))))
         (out-w (max 2 (* 2 (/ (max 2 (round (* w ratio))) 2))))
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
      (etaf-video-mpv--native-command ctx (list "loadfile" path "replace"))
      (etaf-video-mpv--native-async-start
       ctx prefix out-w (if vf-pad out-full-h out-h) 24)
      (setf (etaf-animated-image--instance-stream-timer instance)
            (run-at-time 0.03 nil #'etaf-animated-image--stream-tick instance))
      t)))

;;;; Frame delay and text building

(defun etaf-animated-image--frame-delay (instance index)
  "Return display duration in seconds for frame INDEX of INSTANCE."
  (let* ((delays (etaf-animated-image--instance-delays instance))
         (d (and (vectorp delays)
                 (< index (length delays))
                 (aref delays index))))
    (cond
     ((and (numberp d) (>= d 0.02)) (float d))
     ((and (vectorp delays) (> (length delays) 0))
      (let ((fallback (aref delays (mod index (length delays)))))
        (if (and (numberp fallback) (>= fallback 0.02))
            (float fallback)
          etaf-animated-image--default-delay)))
     ((and (etaf-animated-image--instance-graphic-p instance)
           (fboundp 'image-metadata)
           (etaf-animated-image--instance-data instance)
           (etaf-animated-image--instance-img-type instance))
      (let* ((spec (create-image (etaf-animated-image--instance-data instance)
                                 (etaf-animated-image--instance-img-type instance)
                                 t :index index))
             (meta (condition-case nil (image-metadata spec) (error nil)))
             (md (plist-get meta 'delay)))
        (if (and (numberp md) (>= md 0.02))
            (float md)
          etaf-animated-image--default-delay)))
     (t etaf-animated-image--default-delay))))

(defun etaf-animated-image--build-frame-text (instance index)
  "Return `(TEXT . ROW-DISPS)' for frame INDEX of INSTANCE, or nil."
  (when (etaf-animated-image--instance-graphic-p instance)
    (let* ((cache (etaf-animated-image--instance-frame-cache instance))
           (hit (and cache (< index (length cache)) (aref cache index))))
      (if hit
          (cdr hit)
        (let* ((geom (etaf-animated-image--geometry instance))
               (frame (plist-get geom :frame))
               (rows (plist-get geom :rows))
               (ch (plist-get geom :ch))
               (w (plist-get geom :w))
               (h (plist-get geom :h))
               (full-h (plist-get geom :full-h))
               (top (plist-get geom :top))
               (bottom (plist-get geom :bottom))
               (ascent (plist-get geom :ascent))
               (bg (plist-get geom :bg))
               (dir (etaf-animated-image--instance-frame-dir instance))
               (ext (etaf-animated-image--instance-frame-ext instance))
               (ftype (etaf-animated-image--instance-frame-img-type instance))
               (fscale (or (etaf-animated-image--instance-frame-scale instance) 1.0))
               (padded (etaf-animated-image--instance-frame-padded-p instance))
               (exact-p (etaf-animated-image--instance-frame-exact-size-p instance))
               (img nil)
               (use-padded nil))
          (cond
           ;; Fast Tier 1: pre-scaled or native single-frame file on disk.
           ((and dir ext ftype (image-type-available-p ftype))
            (let ((fpath (expand-file-name (format "f%05d.%s" (1+ index) ext) dir)))
              (when (file-readable-p fpath)
                (setq use-padded padded
                      img (if exact-p
                              (apply #'create-image fpath ftype nil
                                     :ascent ascent :scale fscale :margin 0
                                     (when (and bg (not padded))
                                       (list :background bg)))
                            (apply #'create-image fpath ftype nil
                                   :width w :height (if padded full-h h)
                                   :ascent ascent :scale 1.0 :margin 0
                                   (when (and bg (not padded))
                                     (list :background bg))))))))
           ;; Fallback: file-backed or byte-backed Emacs image descriptor.
           (t
            (let* ((data (etaf-animated-image--instance-data instance))
                   (path (etaf-animated-image--instance-path instance))
                   (type (etaf-animated-image--instance-img-type instance)))
              (when (and type (image-type-available-p type) (or data path))
                (setq img
                      (apply #'create-image (or data path) type (and data t)
                             :width w :height h
                             :ascent ascent :scale 1 :margin 0
                             (append
                              (when (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
                                (list :index index))
                              (when bg (list :background bg)))))))))
          (when img
            (let* ((sliced (etaf-animated-image--slice-text
                            instance img rows ch w h ascent top bottom use-padded))
                   (text (car sliced))
                   (specs (cadr sliced))
                   (row-disps (cddr sliced))
                   (payload (cons text row-disps)))
              (if (and cache (< index (length cache)))
                  (aset cache index (cons (cons specs frame) payload))
                (etaf-animated-image--retire-image instance specs frame))
              payload)))))))

(defun etaf-animated-image--present-in-place (instance buf rt text row-disps)
  "Update INSTANCE's row slice `display' properties in BUF without relayout.
Return non-nil when every row span matched an unoccluded single-cell slot
owned by INSTANCE; otherwise return nil so the caller falls back to a full
retained Host content update."
  (when (and (not noninteractive) buf (buffer-live-p buf) rt
             (vectorp row-disps)
             (etaf-animated-image--instance-host-synced instance))
    (when-let* ((spans (etaf-animated-image--cached-spans instance rt buf))
                ((= (length spans) (length row-disps))))
      (with-current-buffer buf
        (let ((pmax (point-max))
              (ok t)
              (rest spans))
          (while (and ok rest)
            (let* ((entry (car rest))
                   (beg (cadr entry))
                   (end (cddr entry)))
              (unless (and (integerp beg) (integerp end)
                           (= (- end beg) 1)
                           (< beg pmax)
                           (<= end pmax)
                           (eq (get-text-property beg 'etaf-anim-owner) instance))
                (setq ok nil)))
            (setq rest (cdr rest)))
          (when ok
            (let ((inhibit-read-only t)
                  (idx 0))
              (with-silent-modifications
                (dolist (entry spans)
                  (let ((disp (aref row-disps idx)))
                    (if disp
                        (put-text-property (cadr entry) (cddr entry) 'display disp)
                      (remove-text-properties (cadr entry) (cddr entry) '(display nil))))
                  (setq idx (1+ idx)))))
            (setcar (etaf-animated-image--instance-cell instance) text)
            t))))))

(defun etaf-animated-image--present (instance index &optional force-host)
  "Display frame INDEX of INSTANCE, updating buffer slices in place when safe.
When FORCE-HOST is non-nil (initial paint, pause, step, or geometry change),
commit through `etaf-runtime-update-host-content' so Ebox's retained text
matches the displayed frame."
  (setf (etaf-animated-image--instance-frame-index instance) index)
  (when-let* ((runtime (etaf-animated-image--instance-runtime instance))
              ((etaf-runtime-mounted-p runtime))
              ((etaf-animated-image--instance-graphic-p instance))
              (payload (etaf-animated-image--build-frame-text instance index)))
    (let ((text (car payload))
          (row-disps (cdr payload))
          (buf (etaf-runtime-buffer runtime)))
      (unless (and (not force-host)
                   (etaf-animated-image--present-in-place
                    instance buf runtime text row-disps))
        (setcar (etaf-animated-image--instance-cell instance) text)
        (condition-case nil
            (let ((etaf-animated-image--in-present t))
              (etaf-runtime-update-host-content
               runtime (etaf-animated-image--instance-ref instance) text)
              (setf (etaf-animated-image--instance-host-synced instance) t))
          (etaf-runtime-error nil))))))

;;;; Event-driven visibility, O(1) span cache & scroll-burst gating

(defun etaf-animated-image--scroll-paused-p (buf)
  "Return non-nil while BUF is inside an active scroll burst."
  (when-let* ((until (gethash buf etaf-animated-image--buffer-scroll-until)))
    (< (float-time) until)))

(defun etaf-animated-image--cached-spans (instance rt buf)
  "Return row spans for INSTANCE, recomputing only on revision or tick change."
  (when (and rt (etaf-runtime-mounted-p rt))
    (let ((key (cons (etaf-runtime-revision rt)
                     (and buf (buffer-live-p buf) (buffer-chars-modified-tick buf)))))
      (if (and (car key)
               (equal key (etaf-animated-image--instance-span-rev instance))
               (etaf-animated-image--instance-span-list instance))
          (etaf-animated-image--instance-span-list instance)
        (when-let* ((spans (etaf-host-ref-row-spans
                            rt (etaf-animated-image--instance-ref instance))))
          (let ((first-beg (cadr (car spans)))
                (last-end (cddr (car (last spans)))))
            (when (and (integerp first-beg) (integerp last-end))
              (setf (etaf-animated-image--instance-span-rev instance) key
                    (etaf-animated-image--instance-span-list instance) spans
                    (etaf-animated-image--instance-span-beg instance) first-beg
                    (etaf-animated-image--instance-span-end instance) last-end)
              spans)))))))

(defun etaf-animated-image--cached-span-bounds (instance rt)
  "Return `(FIRST-BEG . LAST-END)' for INSTANCE, recomputing only on rev change."
  (let ((buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt))))
    (when (etaf-animated-image--cached-spans instance rt buf)
      (cons (etaf-animated-image--instance-span-beg instance)
            (etaf-animated-image--instance-span-end instance)))))

(defun etaf-animated-image--visible-p (instance)
  "Return non-nil when INSTANCE is currently visible on screen.
Returns t in batch/noninteractive mode so headless tests run deterministically."
  (let* ((rt (etaf-animated-image--instance-runtime instance))
         (buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt))))
    (cond
     ((not (and buf (buffer-live-p buf))) nil)
     (noninteractive t)
     ((not (etaf-animated-image--instance-graphic-p instance)) nil)
     (t
      (let* ((win (get-buffer-window buf t))
             (bounds (and win (etaf-animated-image--cached-span-bounds instance rt))))
        (when (and win bounds)
          (let ((wstart (window-start win))
                (wend (window-end win))
                (first-beg (car bounds))
                (last-end (cdr bounds)))
            (and (< first-beg wend)
                 (> last-end wstart)
                 (with-current-buffer buf
                   (let ((probe (max first-beg wstart)))
                     (and (< probe (point-max))
                          (eq (get-text-property probe 'etaf-anim-owner)
                              instance))))))))))))

(defun etaf-animated-image--stop-clock (instance)
  "Unsubscribe INSTANCE from ETAF's shared animation clock."
  (when-let* ((clk (etaf-animated-image--instance-clock-ref instance)))
    (etaf-animation-stop clk)
    (setf (etaf-animated-image--instance-clock-ref instance) nil)))

(defun etaf-animated-image--clock-interval (instance)
  "Return adaptive clock tick interval in seconds for INSTANCE."
  (let* ((delays (etaf-animated-image--instance-delays instance))
         (min-d etaf-animated-image--default-delay)
         (spd (max 0.05 (float (or (etaf-animated-image--instance-speed instance) 1)))))
    (when (and (vectorp delays) (> (length delays) 0))
      (setq min-d (aref delays 0))
      (dotimes (i (length delays))
        (let ((d (aref delays i)))
          (when (and (numberp d) (>= d 0.02) (< d min-d))
            (setq min-d (float d))))))
    (min 0.05 (max 0.016 (/ min-d (* 2.0 spd))))))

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
             ((etaf-animated-image--stream-supported-p instance)
              (etaf-animated-image--present instance 0 t)
              (etaf-animated-image--stream-start instance))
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

(provide 'etaf-media-animation)
;;; etaf-media-animation.el ends here
