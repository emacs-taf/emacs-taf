;;; etaf-media-animation.el --- Lightweight animated image Component for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Lightweight `etaf-animated-image' Component for multi-frame GIF and
;; animated WebP images.  Unlike `etaf-video', this component spawns no
;; external ffmpeg/libmpv process and allocates no GPU overlay layer:
;;
;; - Subscribes to ETAF's single shared animation clock (`etaf-animation-tick').
;; - Updates only its own retained text Host span via
;;   `etaf-runtime-update-host-content' (zero VDOM rebuild).
;; - Gates frame work on live viewport visibility and occlusion: animated
;;   images scrolled off screen or covered by a modal overlay pause
;;   automatically with zero repaint overhead.
;; - Keeps per-instance image descriptors separate from `ebox-image''s shared
;;   static cache, with bounded rolling `image-flush' and full cleanup on
;;   unmount.
;; - Falls back cleanly to static frame 0 on non-graphical/terminal frames
;;   while keeping the playback state machine deterministic for headless tests.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'image)
(require 'etaf)
(require 'etaf-media-probe)

;; Optional C/GUI image functions absent from text-only Emacs 29 builds.
(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function image-flush "image.c" (spec &optional frame))
(declare-function image-multi-frame-p "image.c" (image))
(declare-function image-metadata "image.c" (image &optional frame))
(declare-function font-info "font.c" (name &optional frame))

(defcustom etaf-media-autoplay-animations t
  "Whether `etaf-animated-image' starts playing automatically when mounted.
A Component passing `:autoplay t' or `:autoplay nil' overrides this default;
`:autoplay :default' (the default) follows this variable."
  :type 'boolean
  :group 'etaf)

(defconst etaf-animated-image--cache-max-frames 60
  "Maximum frame count whose sliced image descriptors are kept cached in RAM.
Longer animations flush older frame descriptors in a rolling window so
Emacs's C image cache stays bounded.")

(defconst etaf-animated-image--flush-window 8
  "Number of retired frame specs kept before batch-flushing long animations.")

(defconst etaf-animated-image--default-delay 0.1
  "Fallback frame delay in seconds when an animation omits delay metadata.")

(defvar etaf-animated-image--instances (make-hash-table :test #'eq)
  "Mounted `etaf-animated-image' instances keyed by HANDLE symbol.")

(defvar etaf-animated-image--id-counter 0
  "Monotonic counter for unique retained Host canvas IDs.")

(cl-defstruct (etaf-animated-image--instance
               (:constructor etaf-animated-image--instance--make))
  "Mounted state owned by one `etaf-animated-image' Component instance."
  handle ref content-id cell sources runtime applied
  data img-type frame-count delays width height
  playing loop speed ended frame-index accum
  clock-ref graphic-p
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

(defun etaf-animated-image--frame (instance)
  "Return the Emacs frame showing INSTANCE's buffer, or `selected-frame'."
  (let* ((rt (etaf-animated-image--instance-runtime instance))
         (buf (and rt (etaf-runtime-buffer rt)))
         (win (and buf (buffer-live-p buf) (get-buffer-window buf t))))
    (if win (window-frame win) (selected-frame))))

(defun etaf-animated-image--cell-size (runtime frame)
  "Return `(CHAR-WIDTH . LINE-HEIGHT)' for RUNTIME on FRAME."
  (let* ((buf (and runtime (etaf-runtime-buffer runtime)))
         (m (ignore-errors
              (if (and buf (buffer-live-p buf))
                  (with-current-buffer buf (etaf-display-metrics))
                (etaf-display-metrics)))))
    (cons (max 1 (or (and m (plist-get m :char-width))
                     (ignore-errors (frame-char-width frame))
                     8))
          (max 1 (or (and m (plist-get m :line-height))
                     (ignore-errors (frame-char-height frame))
                     16)))))

(defun etaf-animated-image--ascent (runtime frame line-height)
  "Return baseline ascent percentage for RUNTIME on FRAME and LINE-HEIGHT."
  (let* ((buf (and runtime (etaf-runtime-buffer runtime)))
         (m (ignore-errors
              (if (and buf (buffer-live-p buf))
                  (with-current-buffer buf (etaf-display-metrics))
                (etaf-display-metrics))))
         (m-asc (and m (integerp (plist-get m :line-height))
                     (>= (plist-get m :line-height) 10)
                     (plist-get m :ascent))))
    (or (and (integerp m-asc) (>= m-asc 1) (<= m-asc 100) m-asc)
        (ignore-errors
          (let* ((info (and (fboundp 'font-info)
                            (font-info (face-font 'default frame) frame)))
                 (ascent (and (vectorp info) (> (length info) 8) (aref info 8)))
                 (height (and (vectorp info) (> (length info) 3) (aref info 3))))
            (when (and (numberp ascent) (numberp height) (> height 0) (> ascent 0))
              (min 100 (max 1 (ceiling (* 100.0 (/ (float ascent) height))))))))
        (if (and (numberp line-height) (> line-height 0)) 82 82))))

(defun etaf-animated-image--flush-entry (entry)
  "Flush one `(SPEC-OR-SPECS . FRAME)' ENTRY from Emacs's image cache."
  (when (consp entry)
    (let ((specs (car entry))
          (frame (cdr entry))
          (target nil))
      (setq target (if (and frame (frame-live-p frame)) frame t))
      (when (and specs (fboundp 'image-flush))
        (if (eq (car-safe specs) 'image)
            (ignore-errors (image-flush specs target))
          (dolist (spec specs)
            (when (eq (car-safe spec) 'image)
              (ignore-errors (image-flush spec target)))))))))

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
  "Keep previous frame live and batch-flush older specs for long animations."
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

(defun etaf-animated-image--slice-text (instance image rows cell-h width height ascent top bottom)
  "Return (TEXT . SPECS) for ROWS-line sliced display of IMAGE for INSTANCE.
TOP and BOTTOM are pixel insets left open at the first and last rows."
  (let* ((specs (list image))
         (text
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
                   (propertize " " 'display (car res))))))
           (number-sequence 0 (1- rows))
           "\n")))
    (put-text-property 0 (length text) 'etaf-anim-owner instance text)
    (cons text specs)))

(defun etaf-animated-image--frame-delay (instance index)
  "Return display duration in seconds for frame INDEX of INSTANCE."
  (let* ((delays (etaf-animated-image--instance-delays instance))
         (d (and (vectorp delays)
                 (< index (length delays))
                 (aref delays index))))
    (cond
     ((and (numberp d) (>= d 0.02)) (float d))
     ((and (etaf-animated-image--instance-graphic-p instance)
           (fboundp 'image-metadata)
           (etaf-animated-image--instance-data instance)
           (etaf-animated-image--instance-img-type instance))
      (let* ((spec (create-image (etaf-animated-image--instance-data instance)
                                 (etaf-animated-image--instance-img-type instance)
                                 t :index index))
             (meta (ignore-errors (image-metadata spec)))
             (md (plist-get meta 'delay)))
        (if (and (numberp md) (>= md 0.02))
            (float md)
          etaf-animated-image--default-delay)))
     (t etaf-animated-image--default-delay))))

(defun etaf-animated-image--build-frame-text (instance index)
  "Return sliced display text for frame INDEX of INSTANCE, or nil."
  (let* ((data (etaf-animated-image--instance-data instance))
         (type (etaf-animated-image--instance-img-type instance))
         (runtime (etaf-animated-image--instance-runtime instance))
         (applied (etaf-animated-image--instance-applied instance)))
    (when (and data type (etaf-animated-image--instance-graphic-p instance)
               (image-type-available-p type))
      (let* ((cache (etaf-animated-image--instance-frame-cache instance))
             (hit (and cache (< index (length cache)) (aref cache index))))
        (if hit
            (cdr hit)
          (let* ((frame (etaf-animated-image--frame instance))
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
                 (h (max 1 (- (* rows ch) top bottom)))
                 (ascent (etaf-animated-image--ascent runtime frame ch))
                 (bg (plist-get applied :background))
                 (img (apply #'create-image data type t
                             :width w :height h
                             :ascent ascent :scale 1 :margin 0
                             (append
                              (when (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
                                (list :index index))
                              (when bg (list :background bg)))))
                 (sliced (etaf-animated-image--slice-text
                          instance img rows ch w h ascent top bottom))
                 (text (car sliced))
                 (specs (cdr sliced)))
            (if (and cache (< index (length cache)))
                (aset cache index (cons (cons specs frame) text))
              (etaf-animated-image--retire-image instance specs frame))
            text))))))

(defun etaf-animated-image--present (instance index)
  "Display frame INDEX of INSTANCE through the retained Host update path."
  (setf (etaf-animated-image--instance-frame-index instance) index)
  (when-let* ((runtime (etaf-animated-image--instance-runtime instance))
              ((etaf-runtime-mounted-p runtime))
              ((etaf-animated-image--instance-graphic-p instance))
              (text (etaf-animated-image--build-frame-text instance index)))
    (setcar (etaf-animated-image--instance-cell instance) text)
    (condition-case nil
        (etaf-runtime-update-host-content
         runtime (etaf-animated-image--instance-ref instance) text)
      (etaf-runtime-error nil))))

(defun etaf-animated-image--visible-p (instance)
  "Return non-nil when INSTANCE should advance frames on the current tick.
Returns t in batch/noninteractive mode so headless tests run deterministically.
On graphical frames, requires the buffer to be shown in a live window, the
canvas span to overlap the visible window range, and the canvas not to be
covered by an in-buffer overlay."
  (let* ((rt (etaf-animated-image--instance-runtime instance))
         (buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt))))
    (cond
     ((not (and buf (buffer-live-p buf))) nil)
     (noninteractive t)
     ((not (etaf-animated-image--instance-graphic-p instance)) nil)
     (t
      (let* ((win (get-buffer-window buf t))
             (spans (and win (ignore-errors
                               (etaf-host-ref-row-spans
                                rt (etaf-animated-image--instance-ref instance))))))
        (when (and win spans)
          (let* ((wstart (window-start win))
                 (wend (window-end win))
                 (first-beg (cadr (car spans)))
                 (last-end (cddr (car (last spans)))))
            (and (integerp first-beg) (integerp last-end)
                 (< first-beg wend)
                 (> last-end wstart)
                 ;; Check that no in-buffer overlay replaced this canvas's characters.
                 (with-current-buffer buf
                   (let ((probe (max first-beg wstart)))
                     (and (< probe (point-max))
                          (eq (get-text-property probe 'etaf-anim-owner)
                              instance))))))))))))

(defun etaf-animated-image--stop-clock (instance)
  "Unsubscribe INSTANCE from ETAF's shared animation clock."
  (when-let* ((clk (etaf-animated-image--instance-clock-ref instance)))
    (ignore-errors (etaf-animation-stop clk))
    (setf (etaf-animated-image--instance-clock-ref instance) nil)))

(defun etaf-animated-image--tick (instance dt)
  "Advance INSTANCE by DT animation seconds when playing and visible."
  (when (and (etaf-animated-image--instance-playing instance)
             (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
             (etaf-animated-image--visible-p instance))
    (let* ((spd (max 0.05 (float (or (etaf-animated-image--instance-speed instance) 1))))
           (count (etaf-animated-image--instance-frame-count instance))
           (idx (etaf-animated-image--instance-frame-index instance))
           (delay (etaf-animated-image--frame-delay instance idx))
           (accum (+ (or (etaf-animated-image--instance-accum instance) 0.0)
                     (* (max 0.0 (float dt)) spd))))
      (if (< accum delay)
          (setf (etaf-animated-image--instance-accum instance) accum)
        ;; Advance at most one frame per tick so spikes never thrash decoding.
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
              (when (functionp cb) (funcall cb))))))))))

(defun etaf-animated-image--ensure-clock (instance)
  "Subscribe INSTANCE to the shared ETAF animation clock when needed."
  (when (and (etaf-animated-image--instance-playing instance)
             (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
             (null (etaf-animated-image--instance-clock-ref instance)))
    (setf (etaf-animated-image--instance-clock-ref instance)
          (etaf-animation-tick
           (lambda (dt _elapsed)
             (etaf-animated-image--tick instance dt))
           :interval 0.016
           :name 'etaf-animated-image))))

(defun etaf-animated-image--load-source (instance src)
  "Load local animation bytes and frame metadata for SRC into INSTANCE."
  (etaf-animated-image--flush-all instance)
  (let* ((path (etaf-media--local-path src))
         (probe (and path (etaf-media-probe path)))
         (graphic (display-graphic-p (etaf-animated-image--frame instance)))
         (data nil)
         (type nil)
         (count (or (plist-get probe :frame-count) 1))
         (delays (plist-get probe :delays)))
    (when (and path (file-readable-p path) (not (file-directory-p path)))
      (when graphic
        (setq data (ignore-errors
                     (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally path)
                       (buffer-string))))
        (when data
          (setq type (ignore-errors (image-type data nil t)))
          (when (and type (image-type-available-p type)
                     (fboundp 'image-multi-frame-p))
            (when-let* ((mf (ignore-errors
                              (image-multi-frame-p (create-image data type t)))))
              (when (and (consp mf) (integerp (car mf)) (> (car mf) 1))
                (setq count (car mf))
                (when (and (null delays) (numberp (cdr mf)) (> (cdr mf) 0))
                  (setq delays (make-vector count (float (cdr mf)))))))))))
    (setf (etaf-animated-image--instance-data instance) data
          (etaf-animated-image--instance-img-type instance) type
          (etaf-animated-image--instance-graphic-p instance) (and graphic data type t)
          (etaf-animated-image--instance-frame-count instance) (max 1 count)
          (etaf-animated-image--instance-delays instance) delays
          (etaf-animated-image--instance-width instance) (plist-get probe :width)
          (etaf-animated-image--instance-height instance) (plist-get probe :height)
          (etaf-animated-image--instance-frame-index instance) 0
          (etaf-animated-image--instance-accum instance) 0.0
          (etaf-animated-image--instance-ended instance) nil
          (etaf-animated-image--instance-frame-cache instance)
          (when (and graphic data type
                     (<= count etaf-animated-image--cache-max-frames))
            (make-vector (max 1 count) nil)))))

(defun etaf-animated-image--mount (instance autoplay on-ended)
  "Mount INSTANCE, load source, present frame 0 and start clock if AUTOPLAY.
ON-ENDED is invoked once when a non-looping animation finishes."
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
    (etaf-animated-image--load-source instance (plist-get inputs :src))
    (etaf-animated-image--present instance 0)
    (setf (etaf-animated-image--instance-playing instance)
          (and want-play
               (> (etaf-animated-image--instance-frame-count instance) 1)))
    (etaf-animated-image--ensure-clock instance)))

(defun etaf-animated-image--unmount (instance)
  "Stop clock, flush cached frame descriptors and unregister INSTANCE."
  (etaf-animated-image--stop-clock instance)
  (etaf-animated-image--flush-all instance)
  (setf (etaf-animated-image--instance-playing instance) nil
        (etaf-animated-image--instance-data instance) nil
        (etaf-animated-image--instance-runtime instance) nil)
  (let ((handle (etaf-animated-image--instance-handle instance)))
    (when (eq (gethash handle etaf-animated-image--instances) instance)
      (remhash handle etaf-animated-image--instances))))

(defun etaf-animated-image--apply (instance inputs)
  "Apply updated INPUTS to mounted INSTANCE."
  (let ((old (etaf-animated-image--instance-applied instance)))
    (when (and old (not (equal old inputs)))
      (let ((src-changed (not (equal (plist-get old :src) (plist-get inputs :src))))
            (geom-changed (or (not (equal (plist-get old :columns) (plist-get inputs :columns)))
                              (not (equal (plist-get old :rows) (plist-get inputs :rows)))
                              (not (equal (plist-get old :background) (plist-get inputs :background)))
                              (not (equal (plist-get old :inset) (plist-get inputs :inset))))))
        (setf (etaf-animated-image--instance-applied instance) inputs
              (etaf-animated-image--instance-loop instance) (plist-get inputs :loop)
              (etaf-animated-image--instance-speed instance) (plist-get inputs :speed))
        (cond
         (src-changed
          (etaf-animated-image--stop-clock instance)
          (etaf-animated-image--load-source instance (plist-get inputs :src))
          (etaf-animated-image--present instance 0)
          (when (and (etaf-animated-image--instance-playing instance)
                     (> (etaf-animated-image--instance-frame-count instance) 1))
            (etaf-animated-image--ensure-clock instance)))
         (geom-changed
          (etaf-animated-image--flush-all instance)
          (when-let* ((cache (etaf-animated-image--instance-frame-cache instance)))
            (dotimes (i (length cache)) (aset cache i nil)))
          (etaf-animated-image--present
           instance (etaf-animated-image--instance-frame-index instance))))))))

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
boundary driven by the shared `etaf-animation-tick' clock and pauses
automatically when scrolled off screen or covered by an overlay.  On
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
              :content-id content-id
              :cell (cons " " nil)
              :frame-count 1
              :frame-index 0
              :accum 0.0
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

;;;###autoload
(defun etaf-animated-image-play (handle)
  "Start or resume the mounted `etaf-animated-image' identified by HANDLE."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (when (etaf-animated-image--instance-ended instance)
      (setf (etaf-animated-image--instance-ended instance) nil
            (etaf-animated-image--instance-accum instance) 0.0)
      (etaf-animated-image--present instance 0))
    (when (> (etaf-animated-image--instance-frame-count instance) 1)
      (setf (etaf-animated-image--instance-playing instance) t)
      (etaf-animated-image--ensure-clock instance))
    t))

;;;###autoload
(defun etaf-animated-image-pause (handle)
  "Pause the mounted `etaf-animated-image' identified by HANDLE."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (setf (etaf-animated-image--instance-playing instance) nil)
    (etaf-animated-image--stop-clock instance)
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
  (let* ((instance (etaf-animated-image--instance-for handle))
         (count (max 1 (etaf-animated-image--instance-frame-count instance)))
         (next (mod (1+ (etaf-animated-image--instance-frame-index instance)) count)))
    (etaf-animated-image-pause handle)
    (setf (etaf-animated-image--instance-ended instance) nil
          (etaf-animated-image--instance-accum instance) 0.0)
    (etaf-animated-image--present instance next)
    t))

;;;###autoload
(defun etaf-animated-image-step-back (handle)
  "Pause the mounted `etaf-animated-image' HANDLE and step back one frame."
  (let* ((instance (etaf-animated-image--instance-for handle))
         (count (max 1 (etaf-animated-image--instance-frame-count instance)))
         (prev (mod (1- (etaf-animated-image--instance-frame-index instance)) count)))
    (etaf-animated-image-pause handle)
    (setf (etaf-animated-image--instance-ended instance) nil
          (etaf-animated-image--instance-accum instance) 0.0)
    (etaf-animated-image--present instance prev)
    t))

;;;###autoload
(defun etaf-animated-image-state (handle)
  "Return the mounted `etaf-animated-image' HANDLE state as a detached plist.
Keys are `:handle', `:playing', `:frame', `:frame-count', `:loop',
`:speed', `:width', `:height' and `:ended'."
  (let ((instance (etaf-animated-image--instance-for handle)))
    (list :handle handle
          :playing (and (etaf-animated-image--instance-playing instance) t)
          :frame (etaf-animated-image--instance-frame-index instance)
          :frame-count (etaf-animated-image--instance-frame-count instance)
          :loop (and (etaf-animated-image--instance-loop instance) t)
          :speed (etaf-animated-image--instance-speed instance)
          :width (etaf-animated-image--instance-width instance)
          :height (etaf-animated-image--instance-height instance)
          :ended (and (etaf-animated-image--instance-ended instance) t))))

(provide 'etaf-media-animation)
;;; etaf-media-animation.el ends here
