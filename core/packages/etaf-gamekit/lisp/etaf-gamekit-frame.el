;;; -*- lexical-binding: t; -*-
;;; etaf-gamekit-frame.el --- Published native frames via GPU pixels or image strips

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A native renderer publishes a frame canvas out of band for
;; `etaf-gamekit-frame-canvas':
;;
;; - When `egfx' GPU acceleration is available and the producer publishes a raw
;;   pixel frame (`:raw' file + `:width' / `:height' / `:format'), the canvas
;;   streams pixel bytes directly to a GPU `egfx-canvas' via
;;   `egfx-present-pixels', bypassing PNG compression, per-line slicing, Emacs
;;   buffer mutation, and `image-flush' frame garbage.  Modal and overlay
;;   occlusion automatically swaps in a line-sliced snapshot beneath overlays.
;; - On Kitty-graphics text terminals (Kitty, Ghostty, iTerm2 3.6+), the same
;;   raw pixel frame streams directly to a Kitty Unicode placeholder grid via
;;   `etaf-image-kitty-stream-present' (zero-copy `t=f' locally).
;; - Otherwise, graphical frames display per-line PNG strips (`:strips') inside
;;   a Text Host and replace only the strips whose serial changed.
;; - Cell-only text displays (`:graphic' nil) show the caller's fallback `:text'.
;;
;; The producer owns its transport and its artwork.  This module owns the
;; client side of the frame contract documented in the package manual.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'image)

(declare-function image-flush "image" (image &optional))
(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-present-pixels "egfx" (canvas bytes width height &rest options))
(declare-function egfx-configure "egfx" (canvas &rest options))
(declare-function egfx-refresh "egfx" (&optional target))
(declare-function egfx-close "egfx" (canvas))
(declare-function etaf-gpu-info "etaf-gpu" (&optional buffer))

(defconst etaf-gamekit--frame-canvas-flush-batch 10
  "Frames shown before replaced strip images leave Emacs's image cache.
Evicting an image garbages the whole frame for one full redisplay, so the
replaced images of several frames are released together.")

(defvar etaf-gamekit--frame-egfx-instances nil
  "List of live `etaf-gamekit--frame-canvas' instances backed by `egfx'.")

(defvar etaf-gamekit--frame-egfx-flush-hook-installed nil
  "Non-nil while `etaf-runtime-after-flush-functions' tracks GPU frame canvases.")

(cl-defstruct (etaf-gamekit--frame-canvas (:constructor etaf-gamekit--frame-canvas-create)
                                          (:copier nil))
  "Mutable presentation state of one mounted frame canvas.
RUNTIME and REF address the mounted Host, BOX-REF addresses its enclosing box,
and CELL holds its content.  FRAME is the latest frame description; SHOWN is
the (BLOCK LINE WIDTH ASCENT) presentation of strip IMAGES and SERIALS.
EGFX-CV, RAW-BUFFER, RAW-ID, RAW-SHAPE, APPLIED-BG, OCCLUDED-IMG, and SYNCING
manage the optional direct GPU pixel stream.  KITTY-STREAM and KITTY-SIZE
manage the optional Kitty terminal pixel stream."
  runtime ref box-ref cell geometry directory ascent background frame
  shown images serials cells retired (presented 0)
  egfx-cv raw-buffer raw-id raw-shape applied-bg occluded-img syncing
  kitty-stream kitty-size)

(defun etaf-gamekit--frame-egfx-available-p ()
  "Return non-nil when `egfx' GPU pixel presentation can be mounted."
  (and (not noninteractive)
       (display-graphic-p)
       (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (fboundp 'egfx-present-pixels)
       (egfx-available-p 'gpu)
       t))

(defun etaf-gamekit--frame-kitty-available-p (&optional runtime)
  "Return non-nil when Kitty terminal pixel streaming is ready for RUNTIME."
  (and (fboundp 'etaf-display-capabilities)
       (fboundp 'etaf-image-kitty-stream-create)
       (plist-get (etaf-display-capabilities runtime) :kitty)
       t))

(defun etaf-gamekit--frame-raw-p (frame)
  "Return non-nil when FRAME describes a raw pixel file for GPU presentation."
  (and (listp frame)
       (stringp (plist-get frame :raw))
       (not (string-empty-p (plist-get frame :raw)))
       (integerp (plist-get frame :width)) (> (plist-get frame :width) 0)
       (integerp (plist-get frame :height)) (> (plist-get frame :height) 0)))

(defun etaf-gamekit--frame-pixel-format (format-value)
  "Normalize raw pixel FORMAT-VALUE into a symbol for `egfx-present-pixels'."
  (pcase format-value
    ((or 'rgba8 "rgba8" 'nil) 'rgba8)
    ((or 'bgra8 "bgra8") 'bgra8)
    ((or 'rgb24 "rgb24") 'rgb24)
    ((or 'gray8 "gray8") 'gray8)
    (_ nil)))

(defun etaf-gamekit--frame-format-bpp (fmt)
  "Return bytes per pixel for normalized pixel format symbol FMT."
  (pcase fmt
    ('rgb24 3)
    ('gray8 1)
    (_ 4)))

(defun etaf-gamekit--frame-canvas-matches-p (canvas frame)
  "Whether FRAME was drawn for CANVAS's current geometry.
A renderer needs one frame to adopt a new block or strip size; until then the
canvas keeps showing the frame it has."
  (let* ((geometry (etaf-gamekit--frame-canvas-geometry canvas))
         (density (plist-get geometry :density))
         (pixel-height (plist-get geometry :pixel-height)))
    (and frame (plist-get geometry :graphic)
         (eql (plist-get frame :block) (plist-get geometry :device-block))
         (eql (plist-get frame :line) (plist-get geometry :device-line))
         (eql (plist-get frame :width) (* (plist-get geometry :pixel-width) density))
         (or (not (etaf-gamekit--frame-raw-p frame))
             (null pixel-height)
             (eql (plist-get frame :height) (* pixel-height density))))))

(defun etaf-gamekit--frame-canvas-resolve-bg (canvas)
  "Resolve CANVAS's current background color string, or a dark default."
  (let* ((runtime (etaf-gamekit--frame-canvas-runtime canvas))
         (ref (etaf-gamekit--frame-canvas-ref canvas))
         (box-ref (etaf-gamekit--frame-canvas-box-ref canvas))
         (buf (and runtime (etaf-runtime-mounted-p runtime)
                   (etaf-runtime-buffer runtime)))
         (bounds (and buf (buffer-live-p buf)
                      (etaf-host-ref-bounds runtime ref)))
         (face-bg (and bounds (< (car bounds) (with-current-buffer buf (point-max)))
                       (let ((face (with-current-buffer buf
                                     (get-text-property (car bounds) 'face))))
                         (and (consp face) (plist-get face :background)))))
         (host-bg (and runtime box-ref (etaf-runtime-mounted-p runtime)
                       (plist-get (etaf-runtime-host-props-for runtime box-ref)
                                  :background-color)))
         (prop-bg (etaf-gamekit--frame-canvas-background canvas)))
    (cond
     ((and (stringp face-bg) (not (string-empty-p face-bg))) face-bg)
     ((and (stringp host-bg) (not (string-empty-p host-bg))) host-bg)
     ((and (stringp prop-bg) (not (string-empty-p prop-bg))) prop-bg)
     ((and (consp prop-bg) (eq (car prop-bg) 'etaf-theme-token)
           (stringp (nth 2 prop-bg)))
      (nth 2 prop-bg))
     (t "#000000"))))

(defun etaf-gamekit--frame-canvas-blank (canvas &optional tagged)
  "Return blank lines reserving CANVAS's layout box.
When TAGGED is non-nil, fill each row to CANVAS's columns and tag every
character with `etaf-gamekit-frame-owner' for GPU occlusion tracking."
  (let* ((geometry (etaf-gamekit--frame-canvas-geometry canvas))
         (rows (max 1 (or (plist-get geometry :rows) 1)))
         (cols (if tagged (max 1 (or (plist-get geometry :columns) 1)) 1))
         (text (mapconcat #'identity (make-list rows (make-string cols ?\s)) "\n")))
    (when tagged
      (put-text-property 0 (length text) 'etaf-gamekit-frame-owner canvas text))
    text))

;;; Direct GPU (`egfx') pixel streaming

(defun etaf-gamekit--frame-egfx-call (op fn &rest args)
  "Call external GPU backend FN with ARGS, logging any OP failure at debug."
  (condition-case err
      (apply fn args)
    (error
     (display-warning 'etaf-gamekit
                      (format "Frame canvas GPU %s failed: %s"
                              op (error-message-string err))
                      :debug)
     nil)))

(defun etaf-gamekit--frame-egfx-after-flush (runtime)
  "Sync mounted GPU frame canvases belonging to flushed RUNTIME."
  (when (fboundp 'egfx-refresh)
    (dolist (canvas (copy-sequence etaf-gamekit--frame-egfx-instances))
      (when (and (not (etaf-gamekit--frame-canvas-syncing canvas))
                 (or (null runtime)
                     (eq (etaf-gamekit--frame-canvas-runtime canvas) runtime)))
        (when-let* ((cv (etaf-gamekit--frame-canvas-egfx-cv canvas)))
          (when (and (fboundp 'egfx-live-p) (egfx-live-p cv))
            (let ((bg (etaf-gamekit--frame-canvas-resolve-bg canvas)))
              (when (and (stringp bg)
                         (not (equal bg (etaf-gamekit--frame-canvas-applied-bg canvas)))
                         (fboundp 'egfx-configure))
                (setf (etaf-gamekit--frame-canvas-applied-bg canvas) bg)
                (etaf-gamekit--frame-egfx-call 'configure #'egfx-configure cv :background bg)))
            (etaf-gamekit--frame-egfx-call 'refresh #'egfx-refresh cv)))))))

(defun etaf-gamekit--frame-egfx-register (canvas)
  "Track GPU-backed CANVAS for after-flush geometry and occlusion sync."
  (unless (memq canvas etaf-gamekit--frame-egfx-instances)
    (push canvas etaf-gamekit--frame-egfx-instances))
  (unless etaf-gamekit--frame-egfx-flush-hook-installed
    (setq etaf-gamekit--frame-egfx-flush-hook-installed t)
    (add-hook 'etaf-runtime-after-flush-functions #'etaf-gamekit--frame-egfx-after-flush)))

(defun etaf-gamekit--frame-egfx-unregister (canvas)
  "Stop tracking CANVAS for after-flush sync."
  (setq etaf-gamekit--frame-egfx-instances
        (delq canvas etaf-gamekit--frame-egfx-instances))
  (when (and (null etaf-gamekit--frame-egfx-instances)
             etaf-gamekit--frame-egfx-flush-hook-installed)
    (setq etaf-gamekit--frame-egfx-flush-hook-installed nil)
    (remove-hook 'etaf-runtime-after-flush-functions #'etaf-gamekit--frame-egfx-after-flush)))

(defun etaf-gamekit--frame-canvas-rect (canvas)
  "Resolve frame-relative pixel rect and clip box for GPU-backed CANVAS."
  (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (let* ((buf (etaf-runtime-buffer runtime))
             (wins (and buf (buffer-live-p buf) (get-buffer-window-list buf nil t)))
             (sel (selected-window))
             (win (cond ((memq sel wins) sel) (t (car wins))))
             (frame (and win (window-live-p win) (window-frame win))))
        (when (and win frame (frame-live-p frame) (eq (frame-visible-p frame) t))
          (let* ((edges (window-inside-pixel-edges win))
                 (wl (nth 0 edges))
                 (wt (nth 1 edges))
                 (wr (nth 2 edges))
                 (wb (nth 3 edges))
                 (clip-w (max 0 (- wr wl)))
                 (clip-h (max 0 (- wb wt)))
                 (ref (etaf-gamekit--frame-canvas-ref canvas))
                 (geometry (etaf-gamekit--frame-canvas-geometry canvas))
                 (gpu-info (and (fboundp 'etaf-gpu-info) (etaf-gpu-info buf))))
            (if (and gpu-info (plist-get gpu-info :active))
                (when-let* ((geo (etaf-host-ref-geometry runtime ref)))
                  (let* ((lh (float (max 1 (or (plist-get gpu-info :line-height)
                                               (plist-get geometry :line-height) 16))))
                         (sy (float (or (plist-get gpu-info :scroll-y) 0.0)))
                         (fx (+ wl (round (plist-get geo :x))))
                         (fy (+ wt (round (- (* (float (plist-get geo :y)) lh) sy))))
                         (fw (max 1 (round (or (plist-get geometry :pixel-width)
                                               (plist-get geo :width) 1))))
                         (fh (max 1 (round (or (plist-get geometry :pixel-height)
                                               (* (float (plist-get geo :height)) lh) 1))))
                         (vx1 (max fx wl))
                         (vy1 (max fy wt))
                         (vx2 (min (+ fx fw) wr))
                         (vy2 (min (+ fy fh) wb))
                         (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                    (list :frame frame :window win :buffer buf
                          :x fx :y fy :w fw :h fh
                          :clip (list wl wt clip-w clip-h)
                          :visible (and in-view t))))
              (let* ((spans (etaf-host-ref-row-spans runtime ref))
                     (geo (etaf-host-ref-geometry runtime ref))
                     (ch (max 1 (or (plist-get geometry :line-height)
                                    (frame-char-height frame) 16)))
                     (wstart (window-start win))
                     (wend (window-end win t))
                     (anchor-span nil))
                (dolist (sp spans)
                  (when (and (null anchor-span)
                             (>= (cadr sp) wstart)
                             (< (cadr sp) wend))
                    (setq anchor-span sp)))
                (cond
                 (anchor-span
                  (let* ((posn (with-current-buffer buf
                                 (posn-at-point (cadr anchor-span) win)))
                         (xy (and posn (posn-x-y posn))))
                    (when xy
                      (let* ((node-y (or (and geo (plist-get geo :y)) (caar spans)))
                             (anchor-offset (- (car anchor-span) node-y))
                             (fx (+ wl (car xy)))
                             (fy (+ wt (- (cdr xy) (* anchor-offset ch))))
                             (fw (max 1 (or (plist-get geometry :pixel-width)
                                            (and geo (round (plist-get geo :width))) 1)))
                             (fh (max 1 (or (plist-get geometry :pixel-height)
                                            (* (max 1 (or (plist-get geometry :rows) 1)) ch))))
                             (band-top (+ fy (* (- (caar spans) node-y) ch)))
                             (band-bot (+ fy (* (1+ (- (car (car (last spans))) node-y)) ch)))
                             (cx1 wl)
                             (cy1 (max wt band-top))
                             (cx2 (if (and geo (numberp (plist-get geo :width)))
                                      (min wr (+ fx (max 1 (round (plist-get geo :width)))))
                                    wr))
                             (cy2 (min wb band-bot))
                             (eff-cw (max 0 (- cx2 cx1)))
                             (eff-ch (max 0 (- cy2 cy1)))
                             (vx1 (max fx cx1))
                             (vy1 (max fy cy1))
                             (vx2 (min (+ fx fw) cx2))
                             (vy2 (min (+ fy fh) cy2))
                             (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                        (list :frame frame :window win :buffer buf
                              :x fx :y fy :w fw :h fh
                              :clip (list cx1 cy1 eff-cw eff-ch)
                              :visible (and in-view t))))))
                 ((and geo (etaf-runtime-overlay-active-p runtime))
                  ;; An in-buffer modal backdrop replaced text spans; keep a
                  ;; valid rect from retained Host geometry so `egfx' enters
                  ;; full occlusion and shows the frozen snapshot behind it.
                  (let* ((fx (+ wl (round (or (plist-get geo :x) 0))))
                         (fy (+ wt (* (or (plist-get geo :y) 0) ch)))
                         (fw (max 1 (or (plist-get geometry :pixel-width)
                                        (round (or (plist-get geo :width) 1)))))
                         (fh (max 1 (or (plist-get geometry :pixel-height)
                                        (* (max 1 (or (plist-get geometry :rows) 1)) ch))))
                         (vx1 (max fx wl))
                         (vy1 (max fy wt))
                         (vx2 (min (+ fx fw) wr))
                         (vy2 (min (+ fy fh) wb))
                         (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                    (list :frame frame :window win :buffer buf
                          :x fx :y fy :w fw :h fh
                          :clip (list wl wt clip-w clip-h)
                          :visible (and in-view t)))))))))))))

(defun etaf-gamekit--frame-canvas-occluded-p (canvas)
  "Return non-nil when an overlay, modal, or floating window occludes CANVAS."
  (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (or (and (etaf-runtime-overlay-active-p runtime) t)
          (let* ((buf (etaf-runtime-buffer runtime))
                 (gpu-info (and buf (fboundp 'etaf-gpu-info) (etaf-gpu-info buf))))
            (unless (and gpu-info (plist-get gpu-info :active))
              (let ((spans (etaf-host-ref-row-spans
                            runtime (etaf-gamekit--frame-canvas-ref canvas))))
                (or (null spans)
                    (let ((prev nil) (gap nil))
                      (dolist (sp spans)
                        (let ((row (car sp)))
                          (when (and prev (integerp prev) (integerp row)
                                     (/= row (1+ prev)))
                            (setq gap t))
                          (setq prev row)))
                      gap)
                    (and (buffer-live-p buf)
                         (with-current-buffer buf
                           (cl-some
                            (lambda (sp)
                              (let ((beg (cadr sp)) (end (cddr sp)))
                                (or (<= end beg)
                                    (not (eq (get-text-property beg 'etaf-gamekit-frame-owner)
                                             canvas))
                                    (< (or (next-single-property-change
                                            beg 'etaf-gamekit-frame-owner nil end)
                                           end)
                                       end))))
                            spans)))))))))))

(defun etaf-gamekit--frame-canvas-sliced-snapshot (canvas img)
  "Slice occlusion snapshot IMG into uniform-height rows matching CANVAS."
  (let* ((geometry (etaf-gamekit--frame-canvas-geometry canvas))
         (rows (max 1 (or (plist-get geometry :rows) 1)))
         (lh (max 1 (or (plist-get geometry :line-height) 16)))
         (width (max 1 (or (plist-get geometry :pixel-width) 1)))
         (height (max 1 (or (plist-get geometry :pixel-height) (* rows lh))))
         (ascent (or (etaf-gamekit--frame-canvas-ascent canvas) 'center))
         (sliced-img (let ((copy (copy-sequence img)))
                       (when (consp copy)
                         (plist-put (cdr copy) :ascent ascent))
                       copy))
         (text (mapconcat
                (lambda (row)
                  (let ((y (* row lh)))
                    (if (>= y height)
                        " "
                      (propertize
                       " "
                       'display
                       (list (list 'slice 0 y width (min lh (- height y)))
                             sliced-img)))))
                (number-sequence 0 (1- rows))
                "\n")))
    (put-text-property 0 (length text) 'etaf-gamekit-frame-owner canvas text)
    (cons sliced-img text)))

(defun etaf-gamekit--frame-canvas-clear-occluded-img (canvas)
  "Flush and drop any temporary occlusion snapshot held by CANVAS."
  (when-let* ((old (etaf-gamekit--frame-canvas-occluded-img canvas)))
    (when (and (consp old) (eq (car old) 'image))
      (image-flush old))
    (setf (etaf-gamekit--frame-canvas-occluded-img canvas) nil)))

(defun etaf-gamekit--frame-canvas-placeholder (canvas img)
  "Paint or clear line-sliced occlusion snapshot IMG on CANVAS's Host."
  (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
    (when (and runtime (etaf-runtime-mounted-p runtime)
               (not (and (fboundp 'etaf-gpu-info)
                         (plist-get (etaf-gpu-info (etaf-runtime-buffer runtime)) :active))))
      (setf (etaf-gamekit--frame-canvas-syncing canvas) t)
      (unwind-protect
          (let ((content
                 (if img
                     (let ((pair (etaf-gamekit--frame-canvas-sliced-snapshot canvas img)))
                       (etaf-gamekit--frame-canvas-clear-occluded-img canvas)
                       (setf (etaf-gamekit--frame-canvas-occluded-img canvas) (car pair))
                       (cdr pair))
                   (etaf-gamekit--frame-canvas-clear-occluded-img canvas)
                   (etaf-gamekit--frame-canvas-blank canvas t))))
            (setcar (etaf-gamekit--frame-canvas-cell canvas) content)
            (when (etaf-runtime-mounted-p runtime)
              (etaf-runtime-update-host-content
               runtime (etaf-gamekit--frame-canvas-ref canvas) content)))
        (setf (etaf-gamekit--frame-canvas-syncing canvas) nil)))))

(defun etaf-gamekit--frame-canvas-ensure-egfx (canvas)
  "Ensure GPU-backed `egfx-canvas' is mounted for CANVAS; return it or nil."
  (let ((cv (etaf-gamekit--frame-canvas-egfx-cv canvas)))
    (if (and cv (fboundp 'egfx-live-p) (egfx-live-p cv))
        cv
      (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
        (when (and runtime (etaf-runtime-mounted-p runtime)
                   (etaf-gamekit--frame-egfx-available-p))
          ;; Retire any previous strip images and ensure tagged blank rows exist.
          (when (etaf-gamekit--frame-canvas-images canvas)
            (etaf-gamekit--frame-canvas-retire canvas)
            (etaf-gamekit--frame-canvas-release canvas))
          (let ((blank (etaf-gamekit--frame-canvas-blank canvas t)))
            (unless (equal (car (etaf-gamekit--frame-canvas-cell canvas)) blank)
              (setf (etaf-gamekit--frame-canvas-syncing canvas) t)
              (unwind-protect
                  (progn
                    (setcar (etaf-gamekit--frame-canvas-cell canvas) blank)
                    (etaf-runtime-update-host-content
                     runtime (etaf-gamekit--frame-canvas-ref canvas) blank))
                (setf (etaf-gamekit--frame-canvas-syncing canvas) nil))))
          (let* ((geometry (etaf-gamekit--frame-canvas-geometry canvas))
                 (pw (max 1 (or (plist-get geometry :pixel-width) 64)))
                 (ph (max 1 (or (plist-get geometry :pixel-height) 64)))
                 (bg (etaf-gamekit--frame-canvas-resolve-bg canvas))
                 (new-cv
                  (etaf-gamekit--frame-egfx-call
                   'create
                   #'egfx-canvas
                   :in (list :buffer (etaf-runtime-buffer runtime)
                             :rect-fn (lambda () (etaf-gamekit--frame-canvas-rect canvas))
                             :occluded-fn (lambda () (etaf-gamekit--frame-canvas-occluded-p canvas))
                             :placeholder-fn (lambda (img) (etaf-gamekit--frame-canvas-placeholder canvas img)))
                   :backend 'gpu
                   :native-renderer 'pixels
                   :key-mode 'emacs
                   :background bg
                   :z-index (if (and (fboundp 'etaf-gpu-info)
                                     (plist-get (etaf-gpu-info (etaf-runtime-buffer runtime)) :active))
                                10
                              0)
                   :width pw
                   :height ph)))
            (when (and new-cv (egfx-live-p new-cv))
              (setf (etaf-gamekit--frame-canvas-egfx-cv canvas) new-cv
                    (etaf-gamekit--frame-canvas-applied-bg canvas) bg)
              (etaf-gamekit--frame-egfx-register canvas)
              new-cv)))))))

(defun etaf-gamekit--frame-canvas-close-egfx (canvas)
  "Close CANVAS's GPU surface and scratch resources idempotently."
  (etaf-gamekit--frame-egfx-unregister canvas)
  (when-let* ((cv (etaf-gamekit--frame-canvas-egfx-cv canvas)))
    (setf (etaf-gamekit--frame-canvas-egfx-cv canvas) nil)
    (when (and (fboundp 'egfx-close)
               (or (not (fboundp 'egfx-live-p)) (egfx-live-p cv)))
      (etaf-gamekit--frame-egfx-call 'close #'egfx-close cv)))
  (etaf-gamekit--frame-canvas-clear-occluded-img canvas)
  (when-let* ((buf (etaf-gamekit--frame-canvas-raw-buffer canvas)))
    (setf (etaf-gamekit--frame-canvas-raw-buffer canvas) nil)
    (when (buffer-live-p buf)
      (kill-buffer buf)))
  (setf (etaf-gamekit--frame-canvas-raw-id canvas) nil
        (etaf-gamekit--frame-canvas-raw-shape canvas) nil
        (etaf-gamekit--frame-canvas-applied-bg canvas) nil))

(defun etaf-gamekit--frame-canvas-read-raw (canvas file)
  "Read raw pixel bytes from FILE using CANVAS's reused unibyte buffer."
  (when (file-exists-p file)
    (let ((buf (etaf-gamekit--frame-canvas-raw-buffer canvas)))
      (unless (and buf (buffer-live-p buf))
        (setq buf (generate-new-buffer " *etaf-gamekit-raw*"))
        (with-current-buffer buf
          (set-buffer-multibyte nil))
        (setf (etaf-gamekit--frame-canvas-raw-buffer canvas) buf))
      (with-current-buffer buf
        (let ((inhibit-modification-hooks t)
              (coding-system-for-read 'no-conversion)
              (file-name-handler-alist nil))
          (erase-buffer)
          (condition-case nil
              (insert-file-contents-literally file)
            (file-error nil))
          (buffer-string))))))

(defun etaf-gamekit--frame-canvas-present-raw (canvas)
  "Present CANVAS's raw pixel frame on its GPU surface; return non-nil if updated."
  (let ((frame (etaf-gamekit--frame-canvas-frame canvas)))
    (when (and (etaf-gamekit--frame-raw-p frame)
               (etaf-gamekit--frame-canvas-matches-p canvas frame))
      (let* ((id (plist-get frame :id))
             (width (plist-get frame :width))
             (height (plist-get frame :height))
             (fmt (etaf-gamekit--frame-pixel-format (plist-get frame :format)))
             (shape (list width height fmt))
             (had-cv (and (etaf-gamekit--frame-canvas-egfx-cv canvas)
                          (fboundp 'egfx-live-p)
                          (egfx-live-p (etaf-gamekit--frame-canvas-egfx-cv canvas)))))
        (when fmt
          (if (and had-cv
                   (eql id (etaf-gamekit--frame-canvas-raw-id canvas))
                   (equal shape (etaf-gamekit--frame-canvas-raw-shape canvas)))
              nil
            (when-let* ((cv (etaf-gamekit--frame-canvas-ensure-egfx canvas))
                        (directory (etaf-gamekit--frame-canvas-directory canvas))
                        (file (expand-file-name (plist-get frame :raw) directory)))
              (when (file-exists-p file)
                (let ((presented
                       (condition-case nil
                           (egfx-present-pixels cv nil width height :format fmt :file file)
                         (error
                          (when-let* ((bytes (etaf-gamekit--frame-canvas-read-raw canvas file))
                                      (expected (* width height (etaf-gamekit--frame-format-bpp fmt))))
                            (when (>= (length bytes) expected)
                              (egfx-present-pixels cv bytes width height :format fmt)
                              t))))))
                  (when presented
                    (setf (etaf-gamekit--frame-canvas-raw-id canvas) id
                          (etaf-gamekit--frame-canvas-raw-shape canvas) shape)
                    (when (and (not had-cv) (fboundp 'egfx-refresh))
                      (etaf-gamekit--frame-egfx-call 'refresh #'egfx-refresh cv))
                    t))))))))))

;;; Kitty terminal pixel streaming (T1: Kitty / Ghostty / iTerm2 3.6+)

(defun etaf-gamekit--frame-canvas-close-kitty (canvas)
  "Destroy CANVAS's Kitty terminal pixel stream idempotently."
  (when-let* ((stream (etaf-gamekit--frame-canvas-kitty-stream canvas)))
    (setf (etaf-gamekit--frame-canvas-kitty-stream canvas) nil
          (etaf-gamekit--frame-canvas-kitty-size canvas) nil)
    (when (fboundp 'etaf-image-kitty-stream-destroy)
      (etaf-image-kitty-stream-destroy stream)))
  (setf (etaf-gamekit--frame-canvas-raw-id canvas) nil
        (etaf-gamekit--frame-canvas-raw-shape canvas) nil))

(defun etaf-gamekit--frame-canvas-ensure-kitty (canvas)
  "Ensure a Kitty terminal pixel stream matches CANVAS's cell dimensions."
  (let* ((geometry (etaf-gamekit--frame-canvas-geometry canvas))
         (cols (max 1 (or (plist-get geometry :columns) 1)))
         (rows (max 1 (or (plist-get geometry :rows) 1)))
         (size (cons cols rows))
         (existing (etaf-gamekit--frame-canvas-kitty-stream canvas)))
    (if (and existing (equal size (etaf-gamekit--frame-canvas-kitty-size canvas)))
        existing
      (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
        (when (and runtime (etaf-runtime-mounted-p runtime)
                   (etaf-gamekit--frame-kitty-available-p runtime))
          (etaf-gamekit--frame-canvas-close-kitty canvas)
          (let* ((buf (etaf-runtime-buffer runtime))
                 (win (and buf (buffer-live-p buf) (get-buffer-window buf t)))
                 (frame (if (and win (window-live-p win)) (window-frame win) (selected-frame)))
                 (stream (and (frame-live-p frame)
                              (etaf-image-kitty-stream-create cols rows frame))))
            (when stream
              (let ((grid (etaf-image-kitty-stream-grid stream)))
                (setf (etaf-gamekit--frame-canvas-kitty-stream canvas) stream
                      (etaf-gamekit--frame-canvas-kitty-size canvas) size)
                (setcar (etaf-gamekit--frame-canvas-cell canvas) grid)
                (etaf-runtime-update-host-content
                 runtime (etaf-gamekit--frame-canvas-ref canvas) grid)
                stream))))))))

(defun etaf-gamekit--frame-canvas-present-kitty (canvas)
  "Present CANVAS's raw pixel frame via Kitty terminal graphics.
Return non-nil when a frame was transmitted."
  (let ((frame (etaf-gamekit--frame-canvas-frame canvas)))
    (when (and (etaf-gamekit--frame-raw-p frame)
               (etaf-gamekit--frame-canvas-matches-p canvas frame))
      (let* ((id (plist-get frame :id))
             (width (plist-get frame :width))
             (height (plist-get frame :height))
             (fmt (etaf-gamekit--frame-pixel-format (plist-get frame :format)))
             (kitty-fmt (pcase fmt
                          ('rgba8 'rgba32-file)
                          ('rgb24 'rgb24-file)
                          (_ nil)))
             (geometry (etaf-gamekit--frame-canvas-geometry canvas))
             (cols (max 1 (or (plist-get geometry :columns) 1)))
             (rows (max 1 (or (plist-get geometry :rows) 1)))
             (shape (list width height fmt cols rows)))
        (when kitty-fmt
          (if (and (etaf-gamekit--frame-canvas-kitty-stream canvas)
                   (eql id (etaf-gamekit--frame-canvas-raw-id canvas))
                   (equal shape (etaf-gamekit--frame-canvas-raw-shape canvas)))
              nil
            (when-let* ((stream (etaf-gamekit--frame-canvas-ensure-kitty canvas))
                        (directory (etaf-gamekit--frame-canvas-directory canvas))
                        (file (expand-file-name (plist-get frame :raw) directory)))
              (when (and (file-exists-p file)
                         (etaf-image-kitty-stream-present stream file width height kitty-fmt))
                (setf (etaf-gamekit--frame-canvas-raw-id canvas) id
                      (etaf-gamekit--frame-canvas-raw-shape canvas) shape)
                t))))))))

;;; Strip image fallback

(defun etaf-gamekit--frame-canvas-adopt (canvas)
  "Load the strips of CANVAS's frame that changed; return non-nil if any did.
A strip whose file is gone keeps its previous image: a producer retires a file
only after writing newer versions, which a later frame then names."
  (let ((frame (etaf-gamekit--frame-canvas-frame canvas)))
    (when (and (not (etaf-gamekit--frame-raw-p frame))
               (etaf-gamekit--frame-canvas-matches-p canvas frame))
      (let* ((strips (append (plist-get frame :strips) nil)) (count (length strips))
             (shape (list (plist-get frame :block) (plist-get frame :line)
                          (plist-get frame :width) (etaf-gamekit--frame-canvas-ascent canvas)))
             (scale (/ 1.0 (plist-get (etaf-gamekit--frame-canvas-geometry canvas) :density)))
             (directory (etaf-gamekit--frame-canvas-directory canvas))
             (changed nil))
        (unless (and (equal shape (etaf-gamekit--frame-canvas-shown canvas))
                     (= count (length (etaf-gamekit--frame-canvas-images canvas))))
          (etaf-gamekit--frame-canvas-retire canvas)
          (setf (etaf-gamekit--frame-canvas-shown canvas) shape
                (etaf-gamekit--frame-canvas-images canvas) (make-vector count nil)
                (etaf-gamekit--frame-canvas-serials canvas) (make-vector count nil)
                (etaf-gamekit--frame-canvas-cells canvas) (make-vector count " ")))
        (let ((images (etaf-gamekit--frame-canvas-images canvas))
              (serials (etaf-gamekit--frame-canvas-serials canvas))
              (cells (etaf-gamekit--frame-canvas-cells canvas)))
          (cl-loop for serial in strips for row from 0 do
                   (unless (eql serial (aref serials row))
                     (let ((file (expand-file-name (format "%d-%d.png" row serial) directory)))
                       (when (file-exists-p file)
                         (when (aref images row)
                           (push (aref images row) (etaf-gamekit--frame-canvas-retired canvas)))
                         (let ((image (create-image file 'png nil :scale scale
                                                    :ascent (etaf-gamekit--frame-canvas-ascent canvas))))
                           (aset images row image)
                           (aset serials row serial)
                           (aset cells row (propertize " " 'display image))
                           (setq changed t)))))))
        changed))))

(defun etaf-gamekit--frame-canvas-retire (canvas)
  "Schedule every strip image CANVAS shows for eviction."
  (let ((images (etaf-gamekit--frame-canvas-images canvas)))
    (when images
      (cl-loop for image across images
               when image do (push image (etaf-gamekit--frame-canvas-retired canvas))))
    (setf (etaf-gamekit--frame-canvas-images canvas) nil
          (etaf-gamekit--frame-canvas-serials canvas) nil
          (etaf-gamekit--frame-canvas-cells canvas) nil
          (etaf-gamekit--frame-canvas-shown canvas) nil)))

(defun etaf-gamekit--frame-canvas-release (canvas)
  "Evict CANVAS's retired strip images from Emacs's image cache."
  (dolist (image (etaf-gamekit--frame-canvas-retired canvas))
    (image-flush image))
  (setf (etaf-gamekit--frame-canvas-retired canvas) nil))

(defun etaf-gamekit--frame-canvas-content (canvas)
  "Return CANVAS's text: one strip image per line, or blank lines."
  (let ((cells (etaf-gamekit--frame-canvas-cells canvas)))
    (if (and cells (> (length cells) 0))
        (mapconcat #'identity cells "\n")
      (etaf-gamekit--frame-canvas-blank canvas (etaf-gamekit--frame-egfx-available-p)))))

(defun etaf-gamekit--frame-canvas-present (canvas)
  "Replace CANVAS's mounted content with its current strips."
  (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (let ((content (etaf-gamekit--frame-canvas-content canvas)))
        (setcar (etaf-gamekit--frame-canvas-cell canvas) content)
        (etaf-runtime-update-host-content runtime (etaf-gamekit--frame-canvas-ref canvas) content)
        (when (>= (cl-incf (etaf-gamekit--frame-canvas-presented canvas))
                  etaf-gamekit--frame-canvas-flush-batch)
          (setf (etaf-gamekit--frame-canvas-presented canvas) 0)
          (etaf-gamekit--frame-canvas-release canvas))))))

(defun etaf-gamekit--frame-canvas-update (canvas &optional geometry-changed)
  "Present CANVAS's latest frame via GPU pixels, Kitty pixel stream, or strips."
  (let ((frame (etaf-gamekit--frame-canvas-frame canvas))
        (runtime (etaf-gamekit--frame-canvas-runtime canvas)))
    (cond
     ((and (etaf-gamekit--frame-raw-p frame)
           (etaf-gamekit--frame-egfx-available-p))
      (when (etaf-gamekit--frame-canvas-kitty-stream canvas)
        (etaf-gamekit--frame-canvas-close-kitty canvas))
      (when (and geometry-changed
                 (etaf-gamekit--frame-canvas-egfx-cv canvas)
                 (null (etaf-gamekit--frame-canvas-occluded-img canvas)))
        (let ((blank (etaf-gamekit--frame-canvas-blank canvas t)))
          (when (and runtime (etaf-runtime-mounted-p runtime))
            (setf (etaf-gamekit--frame-canvas-syncing canvas) t)
            (unwind-protect
                (progn
                  (setcar (etaf-gamekit--frame-canvas-cell canvas) blank)
                  (etaf-runtime-update-host-content
                   runtime (etaf-gamekit--frame-canvas-ref canvas) blank))
              (setf (etaf-gamekit--frame-canvas-syncing canvas) nil)))))
      (etaf-gamekit--frame-canvas-present-raw canvas)
      (when-let* ((cv (and geometry-changed (etaf-gamekit--frame-canvas-egfx-cv canvas))))
        (when (and (fboundp 'egfx-live-p) (egfx-live-p cv) (fboundp 'egfx-refresh))
          (etaf-gamekit--frame-egfx-call 'refresh #'egfx-refresh cv))))
     ((and (etaf-gamekit--frame-raw-p frame)
           (etaf-gamekit--frame-kitty-available-p runtime))
      (when (etaf-gamekit--frame-canvas-egfx-cv canvas)
        (etaf-gamekit--frame-canvas-close-egfx canvas))
      (when (and geometry-changed
                 (etaf-gamekit--frame-canvas-kitty-stream canvas)
                 (not (etaf-gamekit--frame-canvas-matches-p canvas frame)))
        (etaf-gamekit--frame-canvas-close-kitty canvas)
        (let ((blank (etaf-gamekit--frame-canvas-blank canvas nil)))
          (when (and runtime (etaf-runtime-mounted-p runtime))
            (setcar (etaf-gamekit--frame-canvas-cell canvas) blank)
            (etaf-runtime-update-host-content
             runtime (etaf-gamekit--frame-canvas-ref canvas) blank))))
      (etaf-gamekit--frame-canvas-present-kitty canvas))
     (t
      (when (etaf-gamekit--frame-canvas-egfx-cv canvas)
        (etaf-gamekit--frame-canvas-close-egfx canvas))
      (when (etaf-gamekit--frame-canvas-kitty-stream canvas)
        (etaf-gamekit--frame-canvas-close-kitty canvas))
      (when (or (etaf-gamekit--frame-canvas-adopt canvas) geometry-changed)
        (etaf-gamekit--frame-canvas-present canvas))))))

(defvar etaf-gamekit--frame-canvas-counter 0
  "Counter giving each mounted frame canvas a session-unique Host id.")

(etaf-define-component etaf-gamekit-frame-canvas
    (&key frame text geometry directory background ref label)
  "Show the native canvas published as FRAME, or TEXT when no frame matches.
FRAME is a reactive frame description; GEOMETRY is the reactive geometry
plist; DIRECTORY holds the frame files (raw pixel frames for `egfx' GPU
surfaces or strip PNGs named ROW-SERIAL.png).  TEXT is the reactive fallback
shown on text displays or until a matching frame arrives.  LABEL is the
region's accessible name; REF is the canvas Host reference."
  :bindings ((content-ref (etaf-local-ref 'content))
             (content-id (format "etaf-gamekit-frame-canvas-%d" (cl-incf etaf-gamekit--frame-canvas-counter)))
             (canvas (etaf-gamekit--frame-canvas-create
                      :ref content-ref :box-ref ref :cell (cons " " nil)
                      :directory directory :background background
                      :ascent (plist-get (etaf-value geometry) :ascent))))
  :setup
  (let ((graphic (plist-get (etaf-value geometry) :graphic)))
    ;; A remounted canvas starts from the latest frame: producers publish only
    ;; on change, so a static scene may never send another one.
    (setf (etaf-gamekit--frame-canvas-geometry canvas) (etaf-value geometry))
    (if graphic
        (progn
          (setf (etaf-gamekit--frame-canvas-frame canvas) (etaf-value frame))
          (unless (and (etaf-gamekit--frame-raw-p (etaf-gamekit--frame-canvas-frame canvas))
                       (etaf-gamekit--frame-egfx-available-p))
            (etaf-gamekit--frame-canvas-adopt canvas))
          (setcar (etaf-gamekit--frame-canvas-cell canvas)
                  (etaf-gamekit--frame-canvas-content canvas)))
      (setcar (etaf-gamekit--frame-canvas-cell canvas) (or (etaf-value text) " ")))
    (etaf-on-mounted (lambda ()
                       (setf (etaf-gamekit--frame-canvas-runtime canvas) (etaf-current-runtime))
                       (when graphic
                         (etaf-gamekit--frame-canvas-update canvas t))))
    (etaf-on-unmounted (lambda ()
                         (etaf-gamekit--frame-canvas-close-egfx canvas)
                         (etaf-gamekit--frame-canvas-close-kitty canvas)
                         (etaf-gamekit--frame-canvas-retire canvas)
                         (etaf-gamekit--frame-canvas-release canvas)
                         (setf (etaf-gamekit--frame-canvas-runtime canvas) nil)))
    (if graphic
        (progn
          ;; Resizing renders the box first; the frame follows once the
          ;; renderer has drawn for the new geometry.
          (etaf-watch geometry (lambda (next _old)
                                 (setf (etaf-gamekit--frame-canvas-geometry canvas) next
                                       (etaf-gamekit--frame-canvas-ascent canvas) (plist-get next :ascent))
                                 (etaf-gamekit--frame-canvas-update canvas t))
                      :flush 'post :test #'equal)
          (etaf-watch frame (lambda (next _old)
                              (setf (etaf-gamekit--frame-canvas-frame canvas) next)
                              (etaf-gamekit--frame-canvas-update canvas nil))
                      :flush 'post :test #'equal))
      (etaf-watch text (lambda (next _old)
                         (let ((runtime (etaf-gamekit--frame-canvas-runtime canvas)))
                           (setcar (etaf-gamekit--frame-canvas-cell canvas) (or next " "))
                           (when (and runtime (etaf-runtime-mounted-p runtime))
                             (etaf-runtime-update-host-content runtime content-ref (or next " ")))))
                  :flush 'post :test #'equal)))
  :view
  (box :ref ref :width (let ((g (etaf-value geometry)))
                         (if (and (plist-get g :graphic)
                                  (not (plist-get g :kitty)))
                             (list 'px (plist-get g :pixel-width))
                           (list 'ch (plist-get g :columns))))
       :height (list 'lh (plist-get (etaf-value geometry) :rows))
       :position 'static :left '(px 0) :top '(lh 0) :z-index 0
       :wrap-mode 'none :overflow 'hidden :background-color background
       :tab-index 0 :role 'region :aria-label (or label "Frame canvas")
    (text :ref content-ref :id content-id (expr (car (etaf-gamekit--frame-canvas-cell canvas))))))

(provide 'etaf-gamekit-frame)
;;; etaf-gamekit-frame.el ends here
