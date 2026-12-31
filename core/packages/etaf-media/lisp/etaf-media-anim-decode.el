;;; etaf-media-anim-decode.el --- Animated image state, slicing and frame presentation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Core state struct, registries, geometry/ascent helpers, row slicing,
;; image cache retirement, disk LRU helpers, and in-place frame presentation
;; for `etaf-animated-image'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'image)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-mpv)

(declare-function image-flush "image.c" (spec &optional frame))
(declare-function image-metadata "image.c" (image &optional frame))
(declare-function font-info "font.c" (name &optional frame))
(defvar etaf-video-ffmpeg-program)

(defcustom etaf-media-autoplay-animations t
  "Whether `etaf-animated-image' starts playing automatically when mounted.
A Component passing `:autoplay t' or `:autoplay nil' overrides this default;
`:autoplay :default' (the default) follows this variable."
  :type 'boolean
  :group 'etaf)

(defconst etaf-animated-image--cache-max-frames 32
  "Maximum frame count whose decoded image descriptors stay pinned in RAM.")

(defconst etaf-animated-image--flush-window 3
  "Number of retired frame specs kept before flushing for long animations.")

(defconst etaf-animated-image--disk-max-frames 360
  "Maximum frame count pre-extracted into the bounded PNG disk frame cache.")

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

(defconst etaf-animated-image--extract-max-concurrent 4
  "Maximum concurrent ffmpeg frame-extraction processes.")

(defvar etaf-animated-image--extract-pending (make-hash-table :test #'equal)
  "In-flight async ffmpeg extraction `(INSTANCE . CB)' lists keyed by dir.")

(defvar etaf-animated-image--extract-procs (make-hash-table :test #'equal)
  "Running async ffmpeg `(PROC . TMP-DIR)' pairs keyed by target dir.")

(defvar etaf-animated-image--extract-queue nil
  "FIFO queue of pending disk-extraction job plists waiting for a slot.")

(defvar etaf-animated-image--global-hook-active nil
  "Non-nil while global visibility hooks are attached for animations.")

(defvar etaf-animated-image--in-present nil
  "Non-nil while `etaf-animated-image' is publishing its own frame text.")

(defvar etaf-animated-image--id-counter 0
  "Monotonic counter for unique retained Host canvas IDs.")

(defvar etaf-animated-image--stream-counter 0
  "Monotonic counter for unique streaming TIFF ring prefixes.")

(defvar etaf-animated-image--ensure-clock-fn #'ignore
  "Hook set by `etaf-media-animation' to start/sync an instance's clock.")

(defvar etaf-animated-image--sync-watchdog-fn #'ignore
  "Hook set by `etaf-media-animation' to sync the jump watchdog timer.")

(cl-defstruct (etaf-anim--inst
               (:conc-name etaf-animated-image--instance-)
               (:constructor etaf-animated-image--instance--make)
               (:predicate etaf-animated-image--instance-p)
               (:copier nil))
  "Mounted state owned by one `etaf-animated-image' Component instance."
  (owner-token (make-symbol "etaf-anim-owner"))
  handle ref cell sources runtime applied
  path data img-type frame-count delays width height has-alpha
  loaded-p playing loop speed ended frame-index accum
  clock-ref graphic-p
  frame-dir frame-ext frame-img-type frame-scale frame-padded-p
  frame-exact-size-p
  extract-token extract-dir
  stream-ctx stream-prefix stream-timer stream-vis-paused stream-last-seq
  stream-frame-scale stream-padded-p stream-exact-size-p
  gpu-handle gpu-ctx gpu-visible gpu-paused-for-vis gpu-occluded gpu-timer
  gpu-start-timers gpu-snap-seq gpu-snap-image
  span-rev span-list span-beg span-end host-synced
  frame-cache retired-images last-image on-ended)

(cl-pushnew 'etaf-anim-owner yank-excluded-properties)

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
         (top (if (consp inset) (min (max 0 (car inset)) (max 0 (1- ch))) 0))
         (bottom (if (consp inset) (min (max 0 (cdr inset)) (max 0 (1- ch))) 0))
         (w (* cols cw))
         (full-h (* rows ch))
         (h (max 1 (- full-h top bottom)))
         (ascent (etaf-animated-image--ascent runtime frame)))
    (list :frame frame :cols cols :rows rows :cw cw :ch ch
          :top top :bottom bottom :w w :h h :full-h full-h
          :ascent ascent :bg (plist-get applied :background))))

(defun etaf-animated-image--placeholder-text (instance &optional full-width)
  "Return blank rows preserving canvas geometry before activation.
When FULL-WIDTH is non-nil, pad each row to INSTANCE's full column width so
every cell in the bounding box carries `etaf-anim-owner' for occlusion checks."
  (let* ((applied (etaf-animated-image--instance-applied instance))
         (cols (if full-width (max 1 (or (plist-get applied :columns) 1)) 1))
         (rows (max 1 (or (plist-get applied :rows) 1)))
         (line (make-string cols ?\s))
         (text (mapconcat #'identity (make-list rows line) "\n")))
    (put-text-property 0 (length text) 'etaf-anim-owner
                       (etaf-animated-image--instance-owner-token instance)
                       text)
    text))

(defun etaf-animated-image--flush-entry (entry)
  "Flush one `(SPEC-OR-SPECS . FRAME)' ENTRY from Emacs's image cache."
  (when (consp entry)
    (let* ((specs (car entry))
           (frame (cdr entry))
           (target (if (and frame (frame-live-p frame)) frame t)))
      (when (and specs (fboundp 'image-flush)
                 (if (eq target t)
                     (cl-some #'window-system (frame-list))
                   (window-system target)))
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

(defun etaf-animated-image--slice-with-ascent (image ascent-pct)
  "Return IMAGE descriptor adjusted to ASCENT-PCT while sharing its payload."
  (let* ((props (copy-sequence (cdr image)))
         (cur (plist-get props :ascent)))
    (if (equal cur ascent-pct)
        image
      (cons 'image (plist-put props :ascent ascent-pct)))))

(defun etaf-animated-image--slice-display (image width y slice-h ascent cell-h inset)
  "Return (DISPLAY . EXTRA-IMAGE) for a WIDTH-pixel slice of IMAGE."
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
        (if (and pct (<= 0 pct 100) (= (floor (* slice-h pct) 100) want))
            (let ((adj (etaf-animated-image--slice-with-ascent image pct)))
              (cons (list slice adj) (unless (eq adj image) adj)))
          (let ((own (floor (* slice-h ascent) 100)))
            (cons (list (list 'raise (/ (float (- want own)) cell-h)) slice image)
                  nil)))))))

(defun etaf-animated-image--slice-text
    (instance image rows cell-h width height ascent top bottom &optional padded-p)
  "Return `(TEXT SPECS . ROW-DISPS)' for ROWS-line sliced display of IMAGE."
  (let* ((specs (list image))
         (row-disps (make-vector rows nil))
         (text
          (if padded-p
              (mapconcat
               (lambda (row)
                 (let ((disp (list (list 'slice 0 (* row cell-h) width cell-h) image)))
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
                     (when (cdr res) (push (cdr res) specs))
                     (aset row-disps row (car res))
                     (propertize " " 'display (car res))))))
             (number-sequence 0 (1- rows))
             "\n"))))
    (put-text-property 0 (length text) 'etaf-anim-owner
                       (etaf-animated-image--instance-owner-token instance)
                       text)
    (cons text (cons specs row-disps))))

(defun etaf-animated-image--dir-bytes (dir)
  "Return total regular-file bytes directly inside DIR."
  (let ((total 0))
    (when (file-directory-p dir)
      (dolist (entry (condition-case _err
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
                (condition-case _err (delete-directory dir t) (file-error nil))
                (setq count (1- count)
                      total-bytes (max 0 (- total-bytes bytes)))))))))))

(defun etaf-animated-image--read-ready-count (dir)
  "Return cached frame count from DIR/.ready, or nil when not ready."
  (let ((marker (expand-file-name ".ready" dir)))
    (when (file-readable-p marker)
      (condition-case _err
          (let ((n (string-to-number
                    (string-trim
                     (with-temp-buffer
                       (insert-file-contents marker)
                       (buffer-string))))))
            (when (> n 0)
              (condition-case _e2 (set-file-times marker) (file-error nil))
              n))
        (file-error nil)))))

(defun etaf-animated-image--normalize-hex (color)
  "Return COLOR as `#RRGGBB' when resolvable, or nil."
  (when (and (stringp color) (not (string-empty-p color)))
    (cond
     ((string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" color) (downcase color))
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

(defun etaf-animated-image--publish-host (instance text)
  "Write TEXT to INSTANCE's mounted Host cell without recursing into hooks."
  (let ((rt (etaf-animated-image--instance-runtime instance)))
    (setcar (etaf-animated-image--instance-cell instance) text)
    (when (and rt (etaf-runtime-mounted-p rt))
      (condition-case _err
          (let ((etaf-animated-image--in-present t))
            (etaf-runtime-update-host-content
             rt (etaf-animated-image--instance-ref instance) text))
        (etaf-runtime-error nil)))))

(defun etaf-animated-image--frame-delay (instance index)
  "Return display duration in seconds for frame INDEX of INSTANCE."
  (let* ((delays (etaf-animated-image--instance-delays instance))
         (d (and (vectorp delays) (< index (length delays)) (aref delays index))))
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
             (meta (condition-case _err (image-metadata spec) (error nil)))
             (md (plist-get meta 'delay)))
        (if (and (numberp md) (>= md 0.02))
            (float md)
          etaf-animated-image--default-delay)))
     (t etaf-animated-image--default-delay))))

(defun etaf-animated-image--build-frame-image (instance index geom)
  "Build `(IMG . USE-PADDED)' for frame INDEX of INSTANCE using GEOM."
  (let* ((w (plist-get geom :w))
         (h (plist-get geom :h))
         (full-h (plist-get geom :full-h))
         (ascent (plist-get geom :ascent))
         (bg (plist-get geom :bg))
         (dir (etaf-animated-image--instance-frame-dir instance))
         (ext (etaf-animated-image--instance-frame-ext instance))
         (ftype (etaf-animated-image--instance-frame-img-type instance))
         (fscale (or (etaf-animated-image--instance-frame-scale instance) 1.0))
         (padded (etaf-animated-image--instance-frame-padded-p instance))
         (exact-p (etaf-animated-image--instance-frame-exact-size-p instance)))
    (cond
     ((and dir ext ftype (image-type-available-p ftype))
      (let ((fpath (expand-file-name (format "f%05d.%s" (1+ index) ext) dir)))
        (when (file-readable-p fpath)
          (cons (if exact-p
                    (apply #'create-image fpath ftype nil
                           :ascent ascent :scale fscale :margin 0
                           (when (and bg (not padded)) (list :background bg)))
                  (apply #'create-image fpath ftype nil
                         :width w :height (if padded full-h h)
                         :ascent ascent :scale 1.0 :margin 0
                         (when (and bg (not padded)) (list :background bg))))
                padded))))
     (t
      (let* ((data (etaf-animated-image--instance-data instance))
             (path (etaf-animated-image--instance-path instance))
             (type (etaf-animated-image--instance-img-type instance)))
        (when (and type (image-type-available-p type) (or data path))
          (cons (apply #'create-image (or data path) type (and data t)
                       :width w :height h :ascent ascent :scale 1 :margin 0
                       (append
                        (when (> (or (etaf-animated-image--instance-frame-count instance) 1) 1)
                          (list :index index))
                        (when bg (list :background bg))))
                nil)))))))

(defun etaf-animated-image--build-frame-text (instance index)
  "Return `(TEXT . ROW-DISPS)' for frame INDEX of INSTANCE, or nil."
  (when (etaf-animated-image--instance-graphic-p instance)
    (let* ((cache (etaf-animated-image--instance-frame-cache instance))
           (hit (and cache (< index (length cache)) (aref cache index))))
      (if hit
          (cdr hit)
        (let* ((geom (etaf-animated-image--geometry instance))
               (built (etaf-animated-image--build-frame-image instance index geom)))
          (when-let* ((img (car built)))
            (let* ((frame (plist-get geom :frame))
                   (sliced (etaf-animated-image--slice-text
                            instance img (plist-get geom :rows)
                            (plist-get geom :ch) (plist-get geom :w)
                            (plist-get geom :h) (plist-get geom :ascent)
                            (plist-get geom :top) (plist-get geom :bottom)
                            (cdr built)))
                   (text (car sliced))
                   (specs (cadr sliced))
                   (row-disps (cddr sliced))
                   (payload (cons text row-disps)))
              (if (and cache (< index (length cache)))
                  (aset cache index (cons (cons specs frame) payload))
                (etaf-animated-image--retire-image instance specs frame))
              payload)))))))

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
  "Return `(FIRST-BEG . LAST-END)' for INSTANCE, recomputing only on change."
  (let ((buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt))))
    (when (etaf-animated-image--cached-spans instance rt buf)
      (cons (etaf-animated-image--instance-span-beg instance)
            (etaf-animated-image--instance-span-end instance)))))

(defvar etaf-animated-image--active-stream-prefixes nil
  "Active streaming TIFF ring prefixes cleaned up on `kill-emacs-hook'.")

(defun etaf-animated-image--delete-ring-prefix (prefix)
  "Delete all rotating TIFF ring files for PREFIX."
  (when (and (stringp prefix) (not (string-empty-p prefix)))
    (dotimes (slot etaf-animated-image--stream-ring-slots)
      (let ((f (format "%s-%d.tif" prefix slot)))
        (when (file-exists-p f)
          (condition-case _err (delete-file f) (file-error nil)))))))

(defun etaf-animated-image--cleanup-on-exit ()
  "Remove temporary TIFF ring files and in-flight extract dirs on exit."
  (dolist (prefix (copy-sequence etaf-animated-image--active-stream-prefixes))
    (etaf-animated-image--delete-ring-prefix prefix))
  (setq etaf-animated-image--active-stream-prefixes nil)
  (maphash (lambda (_dir entry)
             (when (process-live-p (car entry))
               (delete-process (car entry)))
             (when (and (stringp (cdr entry)) (file-directory-p (cdr entry)))
               (condition-case _err (delete-directory (cdr entry) t)
                 (file-error nil))))
           etaf-animated-image--extract-procs)
  (clrhash etaf-animated-image--extract-procs)
  (clrhash etaf-animated-image--extract-pending)
  (setq etaf-animated-image--extract-queue nil))

(add-hook 'kill-emacs-hook #'etaf-animated-image--cleanup-on-exit)

(defun etaf-animated-image--window-shows-p (instance buf win first-beg last-end)
  "Return non-nil when live WIN displays INSTANCE's span in BUF."
  (when (window-live-p win)
    (let ((wstart (window-start win))
          (wend (window-end win t)))
      (and (< first-beg wend)
           (> last-end wstart)
           (with-current-buffer buf
             (let ((probe (max first-beg wstart)))
               (and (< probe (point-max))
                    (eq (get-text-property probe 'etaf-anim-owner)
                        (etaf-animated-image--instance-owner-token instance)))))))))

(defun etaf-animated-image--visible-p (instance)
  "Return non-nil when INSTANCE is currently visible on screen."
  (let* ((rt (etaf-animated-image--instance-runtime instance))
         (buf (and rt (etaf-runtime-mounted-p rt) (etaf-runtime-buffer rt))))
    (cond
     ((not (and buf (buffer-live-p buf))) nil)
     (noninteractive t)
     ((not (etaf-animated-image--instance-graphic-p instance)) nil)
     (t
      (when-let* ((wins (get-buffer-window-list buf nil t))
                  (bounds (etaf-animated-image--cached-span-bounds instance rt)))
        (cl-some (lambda (win)
                   (etaf-animated-image--window-shows-p
                    instance buf win (car bounds) (cdr bounds)))
                 wins))))))

(defun etaf-animated-image--present-in-place (instance buf rt text row-disps)
  "Update INSTANCE's row slice `display' properties in BUF without relayout."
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
                           (< beg pmax) (<= end pmax)
                           (eq (get-text-property beg 'etaf-anim-owner)
                               (etaf-animated-image--instance-owner-token instance)))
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
  "Display frame INDEX of INSTANCE, updating buffer slices in place when safe."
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
        (condition-case _err
            (let ((etaf-animated-image--in-present t))
              (etaf-runtime-update-host-content
               runtime (etaf-animated-image--instance-ref instance) text)
              (setf (etaf-animated-image--instance-host-synced instance) t))
          (etaf-runtime-error nil))))))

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

(provide 'etaf-media-anim-decode)
;;; etaf-media-anim-decode.el ends here
