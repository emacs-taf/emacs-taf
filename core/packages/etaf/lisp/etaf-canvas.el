;;; etaf-canvas.el --- Pure-Elisp declarative GPU canvas bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Bridges `egfx''s pure-Elisp hardware-accelerated canvas into ETAF layouts
;; through `etaf-canvas': embeds a live `egfx-canvas' inside any ETAF box with
;; partial-scroll clipping, automatic modal occlusion snapshots, floating
;; panel hole-punching, reactive `:draw' updates, 60 FPS `:on-frame' loops,
;; and clean degradation when `egfx' or a GUI frame is unavailable.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-context)
(require 'etaf-runtime)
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
            (ignore-errors (egfx-refresh cv))))))))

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
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let* ((buf (etaf-runtime-buffer runtime))
           (win (and buf (buffer-live-p buf) (get-buffer-window buf t)))
           (frame (and win (window-live-p win) (window-frame win))))
      (when (and win frame (frame-live-p frame) (eq (frame-visible-p frame) t))
        (let* ((edges (window-inside-pixel-edges win))
               (wl (nth 0 edges))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (wb (nth 3 edges))
               (clip-w (max 0 (- wr wl)))
               (clip-h (max 0 (- wb wt)))
               (gpu-info (and (fboundp 'etaf-gpu-info) (etaf-gpu-info buf))))
          (if (and gpu-info (plist-get gpu-info :active))
              ;; Exclusive GPU buffer has 0 bytes of buffer text; read exact
              ;; pixel geometry directly from the retained ETAF Host node.
              (when-let* ((geo (etaf-host-ref-geometry runtime canvas-ref)))
                (let* ((lh (float (max 1 (or (plist-get gpu-info :line-height) 16))))
                       (sy (float (or (plist-get gpu-info :scroll-y) 0.0)))
                       (fx (+ wl (round (plist-get geo :x))))
                       (fy (+ wt (round (- (* (float (plist-get geo :y)) lh) sy))))
                       (fw (max 1 (round (plist-get geo :width))))
                       (fh (max 1 (round (* (float (plist-get geo :height)) lh))))
                       (vx1 (max fx wl))
                       (vy1 (max fy wt))
                       (vx2 (min (+ fx fw) (+ wl clip-w)))
                       (vy2 (min (+ fy fh) (+ wt clip-h)))
                       (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                  (list :frame frame
                        :window win
                        :buffer buf
                        :x fx :y fy :w fw :h fh
                        :clip (list wl wt clip-w clip-h)
                        :visible (and in-view t))))
            (let* ((spans (ignore-errors (etaf-host-ref-row-spans runtime canvas-ref)))
                   (dm (ignore-errors (etaf-display-metrics runtime)))
                   (cw (max 1 (or (plist-get dm :char-width) 8)))
                   (ch (max 1 (or (plist-get dm :line-height) 16)))
                   (wstart (window-start win))
                   (wend (window-end win t))
                   (anchor-span nil)
                   (anchor-row 0))
              (when spans
                (let ((idx 0))
                  (dolist (sp spans)
                    (when (and (null anchor-span)
                               (>= (cadr sp) wstart)
                               (< (cadr sp) wend))
                      (setq anchor-span sp
                            anchor-row idx))
                    (cl-incf idx))))
              (when anchor-span
                (let* ((posn (with-current-buffer buf
                               (posn-at-point (cadr anchor-span) win)))
                       (xy (and posn (posn-x-y posn))))
                  (when xy
                    (let* ((fx (+ wl (car xy)))
                           (fy (+ wt (- (cdr xy) (* anchor-row ch))))
                           (fw (max 1 (* columns cw)))
                           (fh (max 1 (* rows ch)))
                           (vx1 (max fx wl))
                           (vy1 (max fy wt))
                           (vx2 (min (+ fx fw) (+ wl clip-w)))
                           (vy2 (min (+ fy fh) (+ wt clip-h)))
                           (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
                      (list :frame frame
                            :window win
                            :buffer buf
                            :x fx :y fy :w fw :h fh
                            :clip (list wl wt clip-w clip-h)
                            :visible (and in-view t)))))))))))))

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
            (ignore-errors (egfx-configure cv :background bg))))
        (unless (and (eq frame-fn (plist-get inst :applied-on-frame))
                     (eql fps (plist-get inst :applied-fps)))
          (plist-put inst :applied-on-frame frame-fn)
          (plist-put inst :applied-fps fps)
          (when (fboundp 'egfx-on-frame)
            (ignore-errors (egfx-on-frame cv frame-fn fps)))
          (when (and (functionp frame-fn) (null draw-spec))
            (ignore-errors (funcall frame-fn cv 0.0 (/ 1.0 (float (max 1 fps)))))))
        (when (and draw-spec (fboundp 'egfx-draw))
          (let ((cmds (if (functionp draw-spec)
                          (funcall draw-spec (max 1.0 (float w)) (max 1.0 (float h)))
                        draw-spec)))
            (when (listp cmds)
              (ignore-errors (egfx-draw cv cmds)))))))))

(defun etaf-canvas--placeholder-update (inst img)
  "Paint or clear occlusion snapshot IMG on INST's retained host cell."
  (let* ((rt (plist-get inst :runtime))
         (ref (plist-get inst :canvas-ref))
         (cols (plist-get inst :columns))
         (rows (plist-get inst :rows)))
    (when (and rt (etaf-runtime-mounted-p rt) ref
               (not (and (fboundp 'etaf-gpu-info)
                         (plist-get (etaf-gpu-info (etaf-runtime-buffer rt)) :active))))
      (let ((content
             (if img
                 (propertize (make-string (max 1 cols) ?\s) 'display img)
               (etaf-canvas--blank-grid cols rows))))
        (ignore-errors (etaf-runtime-update-host-content rt ref content))))))

(defun etaf-canvas--theme-color (key fallback)
  "Resolve Theme token KEY to a `#RRGGBB' string, or FALLBACK."
  (let* ((raw (etaf-canvas--reactive-value (etaf-inject 'theme)))
         (palette (and (proper-list-p raw) (zerop (% (length raw) 2)) raw))
         (val (and palette (plist-member palette key) (plist-get palette key))))
    (or (etaf-color-hex val) fallback)))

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
  (progn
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
    (etaf-check-prop :on-ready on-ready
                     (or (null on-ready) (functionp on-ready))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-click on-click
                     (or (null on-click) (functionp on-click))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-hover on-hover
                     (or (null on-hover) (functionp on-hover))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-drag on-drag
                     (or (null on-drag) (functionp on-drag))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-wheel on-wheel
                     (or (null on-wheel) (functionp on-wheel))
                     "nil or a function" 'etaf-canvas)
    (etaf-check-prop :on-key on-key
                     (or (null on-key) (functionp on-key))
                     "nil or a function" 'etaf-canvas))
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (let* ((rt (or (etaf-current-runtime)
                      (etaf-runtime-for-buffer (current-buffer))))
              (bg (or (plist-get state :bg)
                      (etaf-color-hex (etaf-canvas--reactive-value background))
                      (etaf-canvas--theme-color :ui-panel-bg "#0d1117"))))
         (plist-put state :runtime rt)
         (when (etaf-canvas--available-p eff-backend)
           (let ((cv (egfx-canvas
                      :in (list :buffer (and rt (etaf-runtime-buffer rt))
                                :rect-fn (lambda ()
                                           (if (eq eff-backend 'mock)
                                               (list :frame (selected-frame)
                                                     :x 0 :y 0
                                                     :w (* cols 8) :h (* row-count 16)
                                                     :clip (list 0 0 (* cols 8) (* row-count 16))
                                                     :visible t)
                                             (etaf-canvas--span-rect rt canvas-ref cols row-count)))
                                :occluded-fn (lambda ()
                                               (and rt (etaf-runtime-mounted-p rt)
                                                    (etaf-runtime-overlay-active-p rt)
                                                    t))
                                :placeholder-fn (lambda (img)
                                                  (etaf-canvas--placeholder-update state img)))
                      :backend eff-backend
                      :width (plist-get state :width)
                      :height (plist-get state :height)
                      :transparent transparent
                      :opacity eff-opacity
                      :corner-radius eff-corner
                      :background bg
                      :z-index (if (and rt (fboundp 'etaf-gpu-info)
                                        (plist-get (etaf-gpu-info (etaf-runtime-buffer rt)) :active))
                                   (+ 10 eff-z)
                                 eff-z)
                      :pan pan
                      :zoom zoom
                      :key-mode eff-key-mode
                      :on-click on-click
                      :on-hover on-hover
                      :on-drag on-drag
                      :on-wheel on-wheel
                      :on-key on-key
                      :on-resize (lambda (_c w h)
                                   (plist-put state :width w)
                                   (plist-put state :height h)
                                   (etaf-canvas--apply-content state w h)))))
             (plist-put state :canvas cv)
             (plist-put state :applied-bg bg)
             (etaf-canvas--register-instance state)
             (setf (etaf-value prop-tick) (1+ (etaf-value prop-tick)))
             (when (functionp on-ready)
               (ignore-errors (funcall on-ready cv))))))))
    (etaf-on-updated
     (lambda ()
       (setf (etaf-value prop-tick) (1+ (etaf-value prop-tick)))))
    (etaf-on-unmounted
     (lambda ()
       (etaf-canvas--unregister-instance state)
       (when-let* ((cv (plist-get state :canvas)))
         (when (and (fboundp 'egfx-close) (fboundp 'egfx-live-p) (egfx-live-p cv))
           (ignore-errors (egfx-close cv)))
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
         (bg (or (etaf-canvas--reactive-value background)
                 (etaf-theme-token :ui-panel-bg "#FFFDF8")))
         (resolved-bg (or (etaf-color-hex (etaf-canvas--reactive-value background))
                          (etaf-canvas--theme-color :ui-panel-bg "#0d1117")))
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
