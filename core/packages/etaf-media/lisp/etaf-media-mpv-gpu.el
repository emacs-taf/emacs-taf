;;; etaf-media-mpv-gpu.el --- Native libmpv module loader and egfx GPU layer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Native `etaf-video-mpv' dynamic module loader, `egfx' GPU provider
;; registration, and `egfx'-hosted hardware video surface helpers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-media-source)
(require 'egfx nil t)

(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-capabilities "egfx" (&optional frame))
(declare-function egfx-register-native-module "egfx" (init-fn))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-canvas-info "egfx" (canvas))
(declare-function egfx-configure "egfx" (canvas &rest options))
(declare-function egfx-refresh "egfx" (&optional target))
(declare-function egfx-snapshot "egfx" (canvas &rest args))
(declare-function egfx-close "egfx" (canvas))

(declare-function etaf-video-mpv--native-available-p "etaf-video-mpv" (&optional library))
(declare-function etaf-video-mpv--native-register-egfx "etaf-video-mpv" (abi-handle))
(declare-function etaf-video-mpv--native-create-egfx "etaf-video-mpv" (&optional options))
(declare-function etaf-video-mpv--native-destroy "etaf-video-mpv" (handle))

(defvar etaf-video-engine 'auto
  "Playback engine used by `etaf-video' Components: `auto', `mpv' or `ffmpeg'.
`auto' selects `mpv' on graphical frames in `image' mode when the optional
libmpv native module and shared library are available, and falls back to
`ffmpeg' otherwise.  `mpv' requires libmpv; `ffmpeg' forces the subprocess
pipeline.")

(defvar etaf-video-mpv-library nil
  "Optional explicit path to the libmpv shared library (`dylib', `so' or `dll').
When nil, the native module searches standard system library paths.")

(defconst etaf-video-mpv--native-version "3"
  "Native dynamic module ABI/content version expected by this Elisp layer.")

(defvar etaf-video-mpv--module-file nil
  "Loaded path of the `etaf-video-mpv' dynamic module, or nil.")

(defvar etaf-video-mpv--module-failed nil
  "Cons of (FILE . MTIME) when loading that `etaf-video-mpv' binary failed.")

(defun etaf-video-mpv--module-extension ()
  "Return the native dynamic module extension for the current platform."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun etaf-video-mpv--native-cache-path ()
  "Return the unified user-cache path for the prebuilt `etaf-video-mpv' module."
  (let ((cache-root
         (or (and (boundp 'etaf-install-native-directory)
                  etaf-install-native-directory)
             (expand-file-name
              "emacs-taf/native"
              (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                    (and xdg (not (string-empty-p xdg)) xdg))
                  (expand-file-name "~/.cache"))))))
    (expand-file-name
     (format "etaf-video-mpv.%s" (etaf-video-mpv--module-extension))
     (expand-file-name (concat "etaf-media/" etaf-video-mpv--native-version)
                       cache-root))))

(defun etaf-video-mpv--module-path ()
  "Return `etaf-video-mpv' dynamic module path if in checkout or cache."
  (let* ((root (or (let ((lib (locate-library "etaf-media")))
                     (and lib (not (string-suffix-p ".eln" lib))
                          (file-name-directory lib)))
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        (expand-file-name ".." (file-name-directory load-file-name)))))
         (ext (etaf-video-mpv--module-extension))
         (candidates (delq nil
                           (list (and root
                                      (expand-file-name
                                       (format "native/etaf-video-mpv.%s" ext) root))
                                 (etaf-video-mpv--native-cache-path)))))
    (cl-find-if #'file-exists-p candidates)))

(defun etaf-video-mpv--load-module ()
  "Load the optional `etaf-video-mpv' dynamic module once, or return nil."
  (cond
   (etaf-video-mpv--module-file etaf-video-mpv--module-file)
   ((fboundp 'etaf-video-mpv--native-available-p)
    (setq etaf-video-mpv--module-file (or (etaf-video-mpv--module-path) t)))
   (t
    (when-let* ((file (etaf-video-mpv--module-path))
                (mtime (file-attribute-modification-time (file-attributes file)))
                ((fboundp 'module-load))
                ((not (and (consp etaf-video-mpv--module-failed)
                           (equal (car etaf-video-mpv--module-failed) file)
                           (equal (cdr etaf-video-mpv--module-failed) mtime)))))
      (condition-case _err
          (progn
            (module-load file)
            (setq etaf-video-mpv--module-failed nil
                  etaf-video-mpv--module-file file)
            file)
        (error
         (setq etaf-video-mpv--module-failed (cons file mtime))
         nil))))))

;;;###autoload
(defun etaf-video-mpv-available-p ()
  "Return non-nil when the cross-platform libmpv native backend is ready."
  (and (etaf-video-mpv--load-module)
       (fboundp 'etaf-video-mpv--native-available-p)
       (etaf-video-mpv--native-available-p etaf-video-mpv-library)
       t))

(defvar etaf-video-mpv--egfx-registered nil
  "Non-nil once the `etaf-mpv' native C Provider has registered with `egfx'.")

(defun etaf-video-mpv--ensure-egfx-provider ()
  "Register the `etaf-mpv' native video renderer with `egfx' once."
  (or etaf-video-mpv--egfx-registered
      (and (or (featurep 'egfx) (fboundp 'egfx-canvas) (require 'egfx nil t))
           (fboundp 'egfx-register-native-module)
           (fboundp 'etaf-video-mpv--native-register-egfx)
           (let ((real-handle nil))
             (when (egfx-register-native-module
                    (lambda (abi)
                      (setq real-handle (user-ptrp abi))
                      (etaf-video-mpv--native-register-egfx abi)))
               (if real-handle
                   (setq etaf-video-mpv--egfx-registered t)
                 t))))))

(defun etaf-video-mpv--gpu-available-p ()
  "Return non-nil when the `egfx'-backed native GPU video layer is ready."
  (and (not noninteractive)
       (etaf-video-mpv-available-p)
       (or (featurep 'egfx) (fboundp 'egfx-canvas) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (fboundp 'etaf-video-mpv--native-create-egfx)
       (egfx-available-p 'native-gpu)
       (let ((caps (and (fboundp 'egfx-capabilities) (egfx-capabilities))))
         (or (not (eq (plist-get caps :display) 'wayland))
             (plist-get caps :subsurface)))
       (etaf-video-mpv--ensure-egfx-provider)
       t))

(defun etaf-video-mpv--gpu-clipping-available-p ()
  "Return non-nil when the native GPU layer supports viewport clipping."
  (etaf-video-mpv--gpu-available-p))

(cl-defstruct (etaf-video-mpv--gpu (:constructor etaf-video-mpv--gpu--make))
  "An `egfx' native GPU surface paired with a `libmpv' playback handle."
  ctx surface rect-cell)

(defun etaf-video-mpv--gpu-create (options &optional background)
  "Create an `egfx'-hosted GPU handle bound to a new `libmpv' context.
OPTIONS is the pre-init `(KEY . VALUE)' alist passed to `libmpv'.
BACKGROUND is an optional hex color string (default \"#050607\")."
  (when (etaf-video-mpv--gpu-available-p)
    (when-let* ((pair (etaf-video-mpv--native-create-egfx options))
                (ctx (car pair))
                (token (cdr pair)))
      (let* ((cell (list nil))
             (canvas (condition-case _err
                         (egfx-canvas
                          :in (list :rect-fn (lambda () (car cell)))
                          :backend 'native-gpu
                          :native-renderer 'etaf-mpv
                          :native-args token
                          :background (or background "#050607")
                          :occlusion 'hide
                          :fallback '(native-gpu))
                       (error nil))))
        (if (and canvas (egfx-live-p canvas)
                 (eq (plist-get (egfx-canvas-info canvas) :backend) 'native-gpu))
            (etaf-video-mpv--gpu--make :ctx ctx :surface canvas :rect-cell cell)
          (when (and canvas (egfx-live-p canvas)) (egfx-close canvas))
          (etaf-video-mpv--native-destroy ctx)
          nil)))))

(defun etaf-video-mpv--gpu-configure (gpu frame x y w h visible &optional clip-rect)
  "Update `egfx'-hosted GPU handle geometry, clip box and visibility.
Scroll-only position/clip changes sync layer bounds via `egfx-configure'
without forcing an unnecessary GPU frame repaint."
  (when (and gpu (etaf-video-mpv--gpu-p gpu))
    (let ((surf (etaf-video-mpv--gpu-surface gpu))
          (cell (etaf-video-mpv--gpu-rect-cell gpu)))
      (when (and surf (egfx-live-p surf))
        (let* ((prev (car cell))
               (next
                (when (and visible frame)
                  (list :frame frame
                        :x (float x) :y (float y)
                        :w (float w) :h (float h)
                        :clip (if clip-rect
                                  (list (float (nth 0 clip-rect))
                                        (float (nth 1 clip-rect))
                                        (float (nth 2 clip-rect))
                                        (float (nth 3 clip-rect)))
                                (list (float x) (float y)
                                      (float w) (float h)))
                        :visible t))))
          (unless (equal next prev)
            (setcar cell next)
            (let ((scroll-only
                   (and prev next
                        (eq (plist-get prev :frame) (plist-get next :frame))
                        (eql (plist-get prev :w) (plist-get next :w))
                        (eql (plist-get prev :h) (plist-get next :h))
                        (eq (plist-get prev :visible) (plist-get next :visible)))))
              (if scroll-only
                  (egfx-configure surf)
                (egfx-refresh surf)))))))))

(defun etaf-video-mpv--gpu-hide (gpu)
  "Hide `egfx'-hosted GPU handle without destroying it."
  (etaf-video-mpv--gpu-configure gpu nil 0 0 0 0 nil))

(defun etaf-video-mpv--gpu-redraw (gpu)
  "Request an immediate GPU repaint on `egfx'-hosted GPU handle."
  (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                         (etaf-video-mpv--gpu-surface gpu)))
              ((egfx-live-p surf)))
    (egfx-refresh surf)))

(defun etaf-video-mpv--gpu-set-background (gpu hex)
  "Update the backdrop color of `egfx'-hosted GPU handle to HEX."
  (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                         (etaf-video-mpv--gpu-surface gpu)))
              ((egfx-live-p surf)))
    (egfx-configure surf :background hex)))

(defun etaf-video-mpv--gpu-frame-count (gpu)
  "Return total presented frames reported by `egfx'-hosted GPU handle."
  (or (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                             (etaf-video-mpv--gpu-surface gpu)))
                  ((egfx-live-p surf)))
        (plist-get (egfx-canvas-info surf) :frames))
      0))

(defun etaf-video-mpv--gpu-snapshot-tiff (gpu width height)
  "Capture an in-memory uncompressed RGB24 TIFF snapshot from GPU."
  (when-let* ((surf (and (etaf-video-mpv--gpu-p gpu)
                         (etaf-video-mpv--gpu-surface gpu)))
              ((egfx-live-p surf)))
    (egfx-snapshot surf :width (max 1 width) :height (max 1 height) :format 'tiff)))

(defun etaf-video-mpv--gpu-destroy (gpu)
  "Close GPU's `egfx' canvas before releasing its `libmpv' context."
  (when (and gpu (etaf-video-mpv--gpu-p gpu))
    (when-let* ((cell (etaf-video-mpv--gpu-rect-cell gpu)))
      (setcar cell nil))
    (when-let* ((surf (etaf-video-mpv--gpu-surface gpu)))
      (setf (etaf-video-mpv--gpu-surface gpu) nil)
      (when (egfx-live-p surf) (egfx-close surf)))
    (when-let* ((ctx (etaf-video-mpv--gpu-ctx gpu)))
      (setf (etaf-video-mpv--gpu-ctx gpu) nil)
      (etaf-video-mpv--native-destroy ctx))))

(defun etaf-video-mpv--gpu-anchor-span (window buffer spans)
  "Locate first visible span anchor in WINDOW for BUFFER SPANS.
Return `(XY ROW-INDEX BEG)' or nil when outside WINDOW."
  (let* ((first-beg (cadr (car spans)))
         (last-end (cddr (car (last spans))))
         (same-buf (eq (window-buffer window) buffer))
         (wstart (and same-buf (window-start window)))
         (wend (and same-buf (window-end window)))
         (in-range (or (not same-buf)
                       (and (integerp first-beg) (integerp last-end)
                            (< first-beg wend)
                            (> last-end wstart)))))
    (when in-range
      (if (not same-buf)
          (let* ((posn (and first-beg (posn-at-point first-beg window)))
                 (xy (and posn (posn-x-y posn))))
            (when xy (list xy 0 first-beg)))
        (let ((idx 0)
              (rest spans)
              (found nil))
          (while (and rest (null found))
            (let* ((entry (car rest))
                   (beg (cadr entry))
                   (end (cddr entry)))
              (when (and (integerp beg) (integerp end)
                         (< beg wend) (> end wstart))
                (let* ((posn (posn-at-point (max beg wstart) window))
                       (xy (and posn (posn-x-y posn))))
                  (when xy (setq found (list xy idx beg))))))
            (setq idx (1+ idx)
                  rest (cdr rest)))
          found)))))

(defun etaf-video-mpv--gpu-window-rect
    (window buffer spans disp-w disp-h cell-h &optional top-inset bottom-inset)
  "Compute clipped GPU overlay rect for SPANS in WINDOW displaying BUFFER.
Returns `(FX FY FW FH CLIP-X CLIP-Y CLIP-W CLIP-H FIRST-VIS-BEG)' or nil
when no part of the canvas intersects WINDOW's inside pixel edges."
  (when (and window spans (> disp-w 0) (> disp-h 0))
    (when-let* ((hit (etaf-video-mpv--gpu-anchor-span window buffer spans)))
      (let* ((anchor (nth 0 hit))
             (anchor-row (nth 1 hit))
             (anchor-beg (nth 2 hit))
             (edges (window-inside-pixel-edges window))
             (wl (nth 0 edges))
             (wt (nth 1 edges))
             (wr (nth 2 edges))
             (wb (nth 3 edges))
             (ti (max 0 (or top-inset 0)))
             (bi (max 0 (or bottom-inset 0)))
             (row0-y (- (cdr anchor) (* anchor-row cell-h)))
             (fx (+ wl (car anchor)))
             (fy (+ wt row0-y ti))
             (fw disp-w)
             (fh (max 1 (- disp-h ti bi)))
             (clip-x wl)
             (clip-y wt)
             (clip-w (max 0 (- wr wl)))
             (clip-h (max 0 (- wb wt)))
             (vx1 (max fx clip-x))
             (vy1 (max fy clip-y))
             (vx2 (min (+ fx fw) (+ clip-x clip-w)))
             (vy2 (min (+ fy fh) (+ clip-y clip-h))))
        (when (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))
          (list fx fy fw fh clip-x clip-y clip-w clip-h anchor-beg))))))

(provide 'etaf-media-mpv-gpu)
;;; etaf-media-mpv-gpu.el ends here
