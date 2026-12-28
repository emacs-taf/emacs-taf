;;; etaf-canvas.el --- Pure-Elisp declarative GPU canvas bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Bridges `egfx''s pure-Elisp hardware-accelerated canvas into ETAF layouts
;; through `etaf-canvas': embeds a live `egfx-canvas' inside any ETAF box with
;; partial-scroll clipping, automatic modal occlusion snapshots, floating
;; panel hole-punching, reactive `:draw' updates, 60 FPS `:on-frame' loops,
;; and clean degradation when `egfx' or a GUI frame is unavailable.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-viewport)
(require 'etaf-color)
(require 'etaf-gpu-backend)

(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-canvas "egfx" (&rest args))
(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-refresh "egfx" (&optional target))
(declare-function egfx-configure "egfx" (canvas &rest options))
(declare-function egfx-close "egfx" (canvas))
(declare-function egfx-draw "egfx" (canvas items))
(declare-function egfx-on-frame "egfx" (canvas fn &optional fps))

(defvar etaf-canvas--instances nil
  "List of live mounted `etaf-canvas' instance plists.")

(defvar etaf-canvas--flush-hook-installed nil
  "Non-nil while `etaf-runtime-after-flush-functions' tracks mounted canvases.")

(defun etaf-canvas--reactive-value (value)
  "Return VALUE, reading it when it is an ETAF reactive source."
  (if (or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-value value)
    value))

(defun etaf-canvas--available-p (&optional backend)
  "Return non-nil when `egfx' is loadable and BACKEND can mount."
  (and (or (featurep 'egfx) (require 'egfx nil t))
       (fboundp 'egfx-available-p)
       (cond
        ((eq backend 'mock) (egfx-available-p 'mock))
        ((memq backend '(nil gpu))
         (and (not noninteractive)
              (plist-get (etaf-display-capabilities) :gpu)
              t))
        ((and (not noninteractive)
              (plist-get (etaf-display-capabilities) :graphic))
         (egfx-available-p backend))
        (t nil))))

(defun etaf-canvas--after-flush (runtime)
  "Refresh mounted `etaf-canvas' instances belonging to flushed RUNTIME."
  (when (fboundp 'egfx-refresh)
    (dolist (inst (copy-sequence etaf-canvas--instances))
      (when (or (null runtime) (eq (plist-get inst :runtime) runtime))
        (when-let* ((cv (plist-get inst :canvas)))
          (when (and (fboundp 'egfx-live-p) (egfx-live-p cv))
            (condition-case err
                (egfx-refresh cv)
              (error (etaf--warn-error 'canvas-refresh err)))))))))

(defun etaf-canvas--register-instance (inst)
  "Track live `etaf-canvas' INST for after-flush geometry updates."
  (unless (memq inst etaf-canvas--instances)
    (push inst etaf-canvas--instances))
  (unless etaf-canvas--flush-hook-installed
    (setq etaf-canvas--flush-hook-installed t)
    (add-hook 'etaf-runtime-after-flush-functions #'etaf-canvas--after-flush)))

(defun etaf-canvas--unregister-instance (inst)
  "Remove unmounted `etaf-canvas' INST from tracking."
  (setq etaf-canvas--instances (delq inst etaf-canvas--instances))
  (when (and (null etaf-canvas--instances) etaf-canvas--flush-hook-installed)
    (setq etaf-canvas--flush-hook-installed nil)
    (remove-hook 'etaf-runtime-after-flush-functions #'etaf-canvas--after-flush)))

(defun etaf-canvas--blank-grid (columns rows)
  "Return a blank COLUMNS x ROWS space grid reserving layout area."
  (mapconcat #'identity
             (make-list (max 1 rows) (make-string (max 1 columns) ?\s))
             "\n"))

(defun etaf-canvas--span-rect (runtime canvas-ref columns rows)
  "Resolve frame-relative pixel rect and clip box for CANVAS-REF in RUNTIME."
  (when-let* ((rect (etaf-host-surface-rect runtime canvas-ref)))
    (let* ((buf (plist-get rect :buffer))
           (gpu-p (and (featurep 'etaf-gpu-backend)
                       (fboundp 'etaf-gpu-info)
                       (plist-get (etaf-gpu-info buf) :active)))
           (dm (and (not gpu-p) (etaf-display-metrics runtime)))
           (fw (if gpu-p
                   (plist-get rect :width)
                 (max 1 (* columns (max 1 (or (plist-get dm :char-width) 8))))))
           (fh (if gpu-p
                   (plist-get rect :height)
                 (max 1 (* rows (max 1 (or (plist-get dm :line-height) 16)))))))
      (append rect (list :w fw :h fh)))))

(defun etaf-canvas--apply-content (inst w h)
  "Push latest `:background', `:draw' or `:on-frame' on INST for size W x H."
  (when-let* ((cv (plist-get inst :canvas)))
    (when (and (fboundp 'egfx-live-p) (egfx-live-p cv))
      (let ((bg (plist-get inst :bg))
            (frame-fn (plist-get inst :on-frame))
            (fps (or (plist-get inst :fps) 60))
            (draw-spec (plist-get inst :draw)))
        (when (and (stringp bg) (not (equal bg (plist-get inst :applied-bg))))
          (plist-put inst :applied-bg bg)
          (when (fboundp 'egfx-configure)
            (condition-case err
                (egfx-configure cv :background bg)
              (error (etaf--warn-error 'canvas-configure err)))))
        (unless (and (eq frame-fn (plist-get inst :applied-on-frame))
                     (eql fps (plist-get inst :applied-fps)))
          (plist-put inst :applied-on-frame frame-fn)
          (plist-put inst :applied-fps fps)
          (when (fboundp 'egfx-on-frame)
            (condition-case err
                (egfx-on-frame cv frame-fn fps)
              (error (etaf--warn-error 'canvas-on-frame err))))
          (when (and (functionp frame-fn) (null draw-spec))
            (condition-case err
                (funcall frame-fn cv 0.0 (/ 1.0 (float (max 1 fps))))
              (error (etaf--warn-error 'canvas-frame-tick err)))))
        (when (and draw-spec (fboundp 'egfx-draw))
          (let ((cmds (if (functionp draw-spec)
                          (funcall draw-spec (max 1.0 (float w)) (max 1.0 (float h)))
                        draw-spec)))
            (when (listp cmds)
              (condition-case err
                  (egfx-draw cv cmds)
                (error (etaf--warn-error 'canvas-draw err))))))))))

(defun etaf-canvas--placeholder-update (inst img)
  "Paint or clear occlusion snapshot IMG on INST's retained host cell."
  (let* ((rt (plist-get inst :runtime))
         (ref (plist-get inst :canvas-ref))
         (cols (plist-get inst :columns))
         (rows (plist-get inst :rows)))
    (when (and (etaf-host-ref-live-p rt ref)
               (not (and (featurep 'etaf-gpu-backend)
                         (fboundp 'etaf-gpu-info)
                         (plist-get (etaf-gpu-info (etaf-runtime-buffer rt)) :active))))
      (let ((content
             (if img
                 (propertize (make-string (max 1 cols) ?\s) 'display img)
               (etaf-canvas--blank-grid cols rows))))
        (condition-case err
            (etaf-runtime-update-host-content rt ref content)
          (error (etaf--warn-error 'canvas-placeholder err)))))))

(defun etaf-canvas--theme-color (key fallback)
  "Resolve Theme token KEY to a `#RRGGBB' string, or FALLBACK."
  (let* ((raw (etaf-canvas--reactive-value (etaf-inject 'theme)))
         (palette (and (proper-list-p raw) (zerop (% (length raw) 2)) raw))
         (val (and palette (plist-member palette key) (plist-get palette key))))
    (or (etaf-color-hex val) fallback)))

(defun etaf-canvas--occluded-p (runtime canvas-ref)
  "Return non-nil when CANVAS-REF in RUNTIME is covered by an active overlay."
  (and (etaf-host-ref-live-p runtime canvas-ref)
       (if-let* ((rect (etaf-host-surface-rect runtime canvas-ref)))
           (plist-get rect :occluded)
         (and (etaf-runtime-overlay-active-p runtime) t))))

(defun etaf-canvas--mount-surface
    (state prop-tick background eff-backend cols row-count canvas-ref
           transparent eff-opacity eff-corner eff-z pan zoom eff-key-mode
           on-click on-hover on-drag on-wheel on-key on-ready)
  "Create and register the `egfx-canvas' instance for mounted STATE."
  (let* ((rt (or (etaf-current-runtime)
                 (etaf-runtime-for-buffer (current-buffer))))
         (bg (if transparent
                 (or (etaf-color-hex (etaf-canvas--reactive-value background))
                     "#00000000")
               (or (plist-get state :bg)
                   (etaf-color-hex (etaf-canvas--reactive-value background))
                   (etaf-canvas--theme-color :ui-panel-bg "#0d1117")))))
    (plist-put state :runtime rt)
    (when (etaf-canvas--available-p eff-backend)
      (let* ((gpu-active (and rt (featurep 'etaf-gpu-backend)
                              (fboundp 'etaf-gpu-info)
                              (plist-get (etaf-gpu-info (etaf-runtime-buffer rt))
                                         :active)))
             (cv (egfx-canvas
                  :in (list :buffer (and rt (etaf-runtime-buffer rt))
                            :rect-fn (lambda ()
                                       (let ((cur-cols (or (plist-get state :columns) cols))
                                             (cur-rows (or (plist-get state :rows) row-count)))
                                         (if (eq eff-backend 'mock)
                                             (list :frame (selected-frame)
                                                   :x 0 :y 0
                                                   :w (* cur-cols 8) :h (* cur-rows 16)
                                                   :clip (list 0 0 (* cur-cols 8)
                                                               (* cur-rows 16))
                                                   :visible t)
                                           (etaf-canvas--span-rect
                                            rt canvas-ref cur-cols cur-rows))))
                            :occluded-fn (lambda ()
                                           (etaf-canvas--occluded-p rt canvas-ref))
                            :placeholder-fn (lambda (img)
                                              (etaf-canvas--placeholder-update
                                               state img)))
                  :backend eff-backend
                  :width (plist-get state :width)
                  :height (plist-get state :height)
                  :transparent transparent
                  :opacity eff-opacity
                  :corner-radius eff-corner
                  :background bg
                  :z-index (if gpu-active (+ 10 eff-z) eff-z)
                  :pan pan :zoom zoom :key-mode eff-key-mode
                  :on-click on-click :on-hover on-hover :on-drag on-drag
                  :on-wheel on-wheel :on-key on-key
                  :on-resize (lambda (_c w h)
                               (plist-put state :width w)
                               (plist-put state :height h)
                               (etaf-canvas--apply-content state w h)))))
        (plist-put state :canvas cv)
        (plist-put state :applied-bg bg)
        (etaf-canvas--register-instance state)
        (setf (etaf-value prop-tick) (1+ (etaf-value prop-tick)))
        (when (functionp on-ready)
          (condition-case err
              (funcall on-ready cv)
            (error (etaf--warn-error 'canvas-on-ready err))))))))

(defun etaf-canvas--validate-props
    (columns rows opacity corner-radius z-index key-mode fps
             on-ready on-click on-hover on-drag on-wheel on-key)
  "Validate `etaf-canvas' component props."
  (etaf-check-prop :columns columns
                   (or (null columns) (and (integerp columns) (> columns 0)))
                   "nil or a positive integer" 'etaf-canvas)
  (etaf-check-prop :rows rows
                   (or (null rows) (and (integerp rows) (> rows 0)))
                   "nil or a positive integer" 'etaf-canvas)
  (etaf-check-prop :opacity opacity
                   (or (null opacity) (and (numberp opacity) (<= 0.0 opacity 1.0)))
                   "nil or a number between 0.0 and 1.0" 'etaf-canvas)
  (etaf-check-prop :corner-radius corner-radius
                   (or (null corner-radius)
                       (and (numberp corner-radius) (>= corner-radius 0)))
                   "nil or a non-negative number" 'etaf-canvas)
  (etaf-check-prop :z-index z-index
                   (or (null z-index) (integerp z-index))
                   "nil or an integer" 'etaf-canvas)
  (etaf-check-prop :key-mode key-mode
                   (or (null key-mode) (memq key-mode '(emacs raw)))
                   "nil or one of emacs or raw" 'etaf-canvas)
  (etaf-check-prop :fps fps
                   (or (null fps) (and (numberp fps) (> fps 0)))
                   "nil or a positive number" 'etaf-canvas)
  (dolist (pair (list (cons :on-ready on-ready)
                      (cons :on-click on-click)
                      (cons :on-hover on-hover)
                      (cons :on-drag on-drag)
                      (cons :on-wheel on-wheel)
                      (cons :on-key on-key)))
    (etaf-check-prop (car pair) (cdr pair)
                     (or (null (cdr pair)) (functionp (cdr pair)))
                     "nil or a function" 'etaf-canvas)))

(etaf-define-component etaf-canvas
    (&key columns rows background corner-radius opacity transparent z-index
          pan zoom key-mode draw on-frame fps on-ready on-click on-hover
          on-drag on-wheel on-key fallback-text backend id ref class)
  "Embed a pure-Elisp hardware-accelerated `egfx-canvas' inside an ETAF layout."
  :bindings
  ((cols (or columns 60))
   (row-count (or rows 18))
   (eff-backend (or backend 'auto))
   (eff-opacity (if (null opacity) 1.0 opacity))
   (eff-corner (or corner-radius 0))
   (eff-z (or z-index 0))
   (eff-key-mode (or key-mode 'emacs))
   (eff-fps (or fps 60))
   (canvas-ref (make-symbol "etaf-canvas-host"))
   (prop-tick (etaf-ref 0 :name 'etaf-canvas-props))
   (state (list :canvas nil :runtime nil :canvas-ref canvas-ref
                :columns cols :rows row-count
                :raw-draw draw :raw-on-frame on-frame
                :draw nil :on-frame nil :applied-on-frame :unset
                :fps eff-fps :applied-fps nil
                :bg nil :applied-bg nil
                :width (* cols 8.0) :height (* row-count 16.0))))
  :validate
  (etaf-canvas--validate-props
   columns rows opacity corner-radius z-index key-mode fps
   on-ready on-click on-hover on-drag on-wheel on-key)
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (etaf-canvas--mount-surface
        state prop-tick background eff-backend cols row-count canvas-ref
        transparent eff-opacity eff-corner eff-z pan zoom eff-key-mode
        on-click on-hover on-drag on-wheel on-key on-ready)))
    (etaf-on-updated
     (lambda ()
       (setf (etaf-value prop-tick) (1+ (etaf-value prop-tick)))))
    (etaf-on-unmounted
     (lambda ()
       (etaf-canvas--unregister-instance state)
       (when-let* ((cv (plist-get state :canvas)))
         (when (and (fboundp 'egfx-close) (fboundp 'egfx-live-p) (egfx-live-p cv))
           (condition-case err
               (egfx-close cv)
             (error (etaf--warn-error 'canvas-close err))))
         (plist-put state :canvas nil))))
    (etaf-watch-effect
     (lambda ()
       (ignore (etaf-value prop-tick))
       (let* ((raw-draw (plist-get state :raw-draw))
              (raw-frame (plist-get state :raw-on-frame))
              (dc (if (functionp raw-draw) raw-draw (etaf-canvas--reactive-value raw-draw)))
              (ff (if (functionp raw-frame) raw-frame (etaf-canvas--reactive-value raw-frame))))
         (plist-put state :draw dc)
         (plist-put state :on-frame ff)
         (etaf-canvas--apply-content
          state (plist-get state :width) (plist-get state :height)))
       nil)
     :flush 'post
     :name 'etaf-canvas-sync))
  :view
  (let* ((cur-cols (or columns 60))
         (cur-rows (or rows 18))
         (raw-bg (etaf-canvas--reactive-value background))
         (bg (if transparent
                 raw-bg
               (or raw-bg (etaf-theme-token :ui-panel-bg "#FFFDF8"))))
         (resolved-bg (if transparent
                          (or (etaf-color-hex raw-bg) "#00000000")
                        (or (etaf-color-hex raw-bg)
                            (etaf-canvas--theme-color :ui-panel-bg "#0d1117"))))
         (_ (progn
              (plist-put state :raw-draw draw)
              (plist-put state :raw-on-frame on-frame)
              (plist-put state :fps (or fps 60))
              (plist-put state :columns cur-cols)
              (plist-put state :rows cur-rows)
              (plist-put state :bg resolved-bg)))
         (fb (etaf-canvas--reactive-value fallback-text))
         (gpu-live (etaf-canvas--available-p eff-backend))
         (body (if (and (not gpu-live) (stringp fb) (not (string-empty-p fb)))
                   fb
                 (etaf-canvas--blank-grid cur-cols cur-rows))))
    (box :id id :ref ref :class (or class "etaf-canvas")
         :width (list 'ch cur-cols)
         :height (list 'lh cur-rows)
         :background-color bg
         :wrap-mode 'none
         :overflow 'hidden
      (text :ref canvas-ref body))))

(provide 'etaf-canvas)
;;; etaf-canvas.el ends here
