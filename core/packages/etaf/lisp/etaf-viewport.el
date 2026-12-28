;;; etaf-viewport.el --- Nested viewport regions for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A viewport is the region a mounted subtree lays out into.  The mount itself
;; provides the Runtime's viewport (see `etaf-runtime-viewport').  A nested
;; `etaf-viewport-region' wraps its content in one Host whose committed size
;; becomes the viewport of every Component below it, so an application reads
;; one reactive value whether it fills a buffer, a window or a pane.

;; Regions publish after each Ebox flush, when committed geometry is readable.
;; The region Host carries no padding or border, so its border box is exactly
;; the space its descendants lay out into.

;; Resolution walks the Component segment ancestors of the reader rather than
;; the inherited Context: content passed through a slot is compiled at its
;; call site, so a Context value provided inside a wrapper would not reach it.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-component)
(require 'etaf-events)
(require 'etaf-runtime)

(defvar etaf-overlay-sync-functions nil
  "Hook run with no arguments after fullscreen or floating viewport transitions.
Native overlay backends (such as hardware video layers in `etaf-media') add
functions here so viewport hosts stay decoupled from media packages.")

(defvar etaf--viewport-region-cells (make-hash-table :test #'eq :weakness 'key)
  "Reactive viewport cell of each region, keyed by its Component instance.")

(defvar etaf--viewport-region-hosts (make-hash-table :test #'eq :weakness 'key)
  "Viewport regions of each Runtime as HOST-REF -> CELL.")

(defun etaf--viewport-region-cell ()
  "Return the cell of the nearest enclosing viewport region, or nil."
  (let ((seg (or etaf--active-seg
                 (let ((instance (and etaf--current-frame
                                      (etaf--frame-instance etaf--current-frame))))
                   (and (etaf--instance-p instance)
                        (etaf--instance-seg instance)))))
        cell)
    (while (and seg (null cell))
      (let ((data (etaf--seg-data seg)))
        (when (etaf--instance-p data)
          (setq cell (gethash data etaf--viewport-region-cells))))
      (setq seg (etaf--seg-parent seg)))
    cell))

;;;###autoload
(defun etaf-viewport ()
  "Return the viewport of the current Component subtree as (PIXELS . ROWS).
PIXELS is the width in pixels and ROWS the height in lines.  Inside an
`etaf-viewport-region' the value is that region's committed size; elsewhere
it is the mounted Runtime's viewport.  A region reads as nil until its first
flush commits geometry.

The value is reactive: a render, effect or computed that reads it runs again
after the region or Runtime viewport changes."
  (if-let* ((cell (etaf--viewport-region-cell)))
      (etaf-value cell)
    (etaf-runtime-viewport)))

(defun etaf--viewport-region-install (ref cell)
  "Register the current Component's region Host REF as publishing CELL.
Called from `etaf-viewport-region' setup, which guarantees a mounted Runtime."
  (let ((runtime (and etaf--current-frame
                      (etaf--frame-runtime etaf--current-frame)))
        (instance (and etaf--current-frame
                       (etaf--frame-instance etaf--current-frame))))
    (unless (and runtime (etaf--instance-p instance))
      (error "Viewport region requires a mounted Component setup"))
    (puthash instance cell etaf--viewport-region-cells)
    (puthash ref cell
             (or (gethash runtime etaf--viewport-region-hosts)
                 (puthash runtime (make-hash-table :test #'eq)
                          etaf--viewport-region-hosts)))
    (etaf-on-scope-dispose
     (lambda () (etaf--viewport-region-remove runtime instance ref)))))

(defun etaf--viewport-region-remove (runtime instance ref)
  "Remove INSTANCE's viewport region REF from RUNTIME."
  (remhash instance etaf--viewport-region-cells)
  (when-let* ((table (gethash runtime etaf--viewport-region-hosts)))
    (remhash ref table)
    (when (zerop (hash-table-count table))
      (remhash runtime etaf--viewport-region-hosts))))

(defun etaf--viewport-region-refresh (buffer)
  "Publish the committed size of every viewport region in BUFFER."
  (when-let* ((runtime (etaf-runtime-for-buffer buffer))
              (table (gethash runtime etaf--viewport-region-hosts)))
    (when (> (hash-table-count table) 0)
      (etaf-batch
        (maphash (lambda (ref cell)
                   (when-let* ((size (etaf-host-ref-size runtime ref)))
                     (etaf-set-value cell size)))
                 table)))))

(add-hook 'ebox-after-flush-functions #'etaf--viewport-region-refresh)

(etaf-define-component etaf-viewport-region ()
  "Wrap its content in a nested viewport region.

The region fills the space its parent gives it and publishes that committed
box as the viewport of every Component below it (see `etaf-viewport').
Application content wrapped in it lays out for the region instead of the
whole mount.  Host attributes passed at the call site (`:class', `:width',
`:height' and the other Host attributes) override the region's own defaults.

Do not give a region padding or a border: its border box is the published
viewport, so inset the content inside the region instead."
  :bindings
  ((cell (etaf-ref nil :test #'equal :name 'etaf-viewport-region))
   (ref (etaf-local-ref 'viewport-region)))
  :setup
  (progn (etaf--viewport-region-install ref cell) nil)
  :view
  (column :ref ref :class "etaf-viewport-region"
          :width 'stretch :height 'stretch
          :flex-grow 1 :flex-shrink 1 :flex-basis '(lh 0) :min-height '(lh 0)
    (slot)))

;;; Fitting a layout to the canvas

;; A canvas draws its `ch' and `lh' in its own cell, which a canvas font or a
;; text scale sets apart from the frame's face.  Dividing viewport pixels by
;; the frame's cell therefore reports fewer columns than the canvas has, and
;; the page it lays out stops short of the region: the remainder collects on
;; one side and grows with the window.  These two readers answer from the
;; canvas itself, so an application never has to name the frame.

;;;###autoload
(defun etaf-canvas-cell (&optional runtime)
  "Return the cell the canvas draws as (CHAR-WIDTH . LINE-HEIGHT) pixels.
RUNTIME defaults to the canvas in the current buffer.  An unmounted canvas
answers from the frame's face, the only measurement left before a mount."
  (let* ((rt (or runtime
                 (and etaf--current-frame
                      (etaf--frame-runtime etaf--current-frame))
                 (etaf-runtime-for-buffer (current-buffer))))
         (metrics (and (etaf-runtime-p rt)
                       (etaf-runtime-mounted-p rt)
                       (etaf-display-metrics rt))))
    (cons (max 1 (or (plist-get metrics :char-width) (frame-char-width)))
          (max 1 (or (plist-get metrics :line-height) (frame-char-height))))))

;;;###autoload
(defun etaf-canvas-columns (&optional runtime)
  "Return how many whole cells wide the active viewport is.
Honors an enclosing `etaf-viewport-region' when RUNTIME is omitted or
matches the active Runtime, falling back to `etaf-runtime-viewport' before
a region commits its first layout.  A reactive read: a render that fits its
layout this way reruns when the viewport or cell changes."
  (let* ((cell (etaf-canvas-cell runtime))
         (ahead (car cell))
         (vp (if (or (null runtime) (eq runtime (etaf-current-runtime)))
                 (or (etaf-viewport) (etaf-runtime-viewport runtime))
               (etaf-runtime-viewport runtime)))
         (pixels (car-safe vp)))
    (max 1 (floor (if (and (numberp pixels) (> pixels 0)) pixels ahead)
                  ahead))))

;;;###autoload
(defun etaf-fit-columns (available preferred minimum &optional gap)
  "Return a plist fitting AVAILABLE canvas cells into columns.
Each item wants PREFERRED cells and keeps at least MINIMUM; GAP defaults to 3
cells between items.  The result is `(:across ACROSS :item ITEM :offset
OFFSET)`, where ACROSS is how many items a row holds, ITEM their width and
OFFSET the cells to leave on one side so the remainder is symmetric.

Columns are added only while every item keeps MINIMUM, so a wide canvas gains
a column instead of leaving one side blank, and a canvas narrower than one
preferred item keeps that item whole instead of shrinking it for nothing."
  (let* ((gap (or gap 3))
         (available (max minimum available))
         (across (max 1 (floor (+ available gap) (+ preferred gap))))
         (item (floor (- available (* gap (1- across))) across)))
    (while (and (> across 1) (< item minimum))
      (setq across (1- across)
            item (floor (- available (* gap (1- across))) across)))
    (list :across across
          :item (max 1 (min preferred item))
          :offset (max 0 (/ (- available
                              (* across (min preferred item))
                              (* gap (1- across)))
                           2)))))

(defun etaf--host-in-top-overlay-p (runtime ref)
  "Return non-nil when Host REF sits inside RUNTIME's topmost active overlay."
  (when-let* ((seg (etaf--runtime-host-seg runtime ref)))
    (let ((overlays (etaf-runtime-overlay-entries runtime))
          (cur seg)
          (in-modal nil))
      (while (etaf--seg-parent cur)
        (when (and (eq (etaf--seg-kind cur) 'host)
                   (eq (plist-get (etaf--host-props (etaf--seg-data cur))
                                  :focus-scope)
                       'modal))
          (setq in-modal t))
        (setq cur (etaf--seg-parent cur)))
      (if overlays
          (eq cur (cdr (car (last overlays))))
        in-modal))))

(defun etaf--surface-display-window (buffer window)
  "Resolve live WINDOW displaying BUFFER, or pick the primary displaying window."
  (cond
   ((window-live-p window)
    (and (eq (window-buffer window) buffer) window))
   (window nil)
   (t
    (or (let ((sel (selected-window)))
          (and (window-live-p sel) (eq (window-buffer sel) buffer) sel))
        (get-buffer-window buffer (selected-frame))
        (get-buffer-window buffer t)))))

(defun etaf--surface-gpu-box (runtime ref wl wt gpu-info)
  "Compute `(FX FY FW FH)' for Host REF in GPU RUNTIME from GPU-INFO."
  (when-let* ((geo (etaf-host-ref-geometry runtime ref)))
    (let ((lh (float (max 1 (or (plist-get gpu-info :line-height) 16))))
          (sy (float (or (plist-get gpu-info :scroll-y) 0.0))))
      (list (+ wl (round (plist-get geo :x)))
            (+ wt (round (- (* (float (plist-get geo :y)) lh) sy)))
            (max 1 (round (or (plist-get geo :width) 1)))
            (max 1 (round (* (float (or (plist-get geo :height) 1)) lh)))))))

(defun etaf--surface-text-box (runtime ref buf win wl wt)
  "Compute `(FX FY FW FH)' for Host REF in text-mounted RUNTIME."
  (let* ((dm (etaf-display-metrics runtime))
         (cw (max 1 (or (plist-get dm :char-width) 8)))
         (ch (max 1 (or (plist-get dm :line-height) 16)))
         (geo (etaf-host-ref-geometry runtime ref))
         (spans (etaf-host-ref-row-spans runtime ref))
         (wstart (window-start win))
         (wend (window-end win t))
         (anchor-span nil)
         (anchor-row 0))
    (let ((idx 0))
      (dolist (sp spans)
        (when (and (null anchor-span) (>= (cadr sp) wstart) (< (cadr sp) wend))
          (setq anchor-span sp anchor-row idx))
        (cl-incf idx)))
    (let* ((posn (and anchor-span
                      (with-current-buffer buf
                        (posn-at-point (cadr anchor-span) win))))
           (xy (and posn (posn-x-y posn)))
           (span-cols (and spans
                           (apply #'max 1
                                  (mapcar (lambda (s)
                                            (let ((end (if (consp (cddr s))
                                                           (nth 2 s)
                                                         (cddr s))))
                                              (- end (cadr s))))
                                          spans)))))
      (cond
       (xy
        (list (+ wl (car xy))
              (+ wt (- (cdr xy) (* anchor-row ch)))
              (max 1 (round (or (and geo (plist-get geo :width))
                                (* (or span-cols 1) cw))))
              (max 1 (round (* (or (and geo (plist-get geo :height))
                                   (length spans))
                               ch)))))
       (geo
        (let ((srows (with-current-buffer buf
                       (count-lines (point-min) wstart))))
          (list (+ wl (round (plist-get geo :x)))
                (+ wt (round (* (- (float (plist-get geo :y)) srows) ch)))
                (max 1 (round (or (plist-get geo :width) cw)))
                (max 1 (round (* (float (or (plist-get geo :height) 1)) ch))))))))))

;;;###autoload
(defun etaf-host-surface-rect (runtime ref &optional window)
  "Return frame-relative pixel bounds and clip plist for Host REF in RUNTIME.
Resolves uniformly across text-buffer mounts and GPU mounts.  Optional WINDOW
selects a specific window displaying RUNTIME's buffer.  Returns nil without
signaling when RUNTIME is unmounted, REF is absent, or no visible window shows
the buffer.  Returned keys are `:frame', `:window', `:buffer', `:x', `:y',
`:width', `:height', `:clip', `:visible', and `:occluded'."
  (when (etaf-host-ref-live-p runtime ref)
    (let* ((buf (etaf-runtime-buffer runtime))
           (win (etaf--surface-display-window buf window))
           (frame (and win (window-frame win))))
      (when (and win frame (frame-live-p frame) (eq (frame-visible-p frame) t))
        (let* ((edges (window-inside-pixel-edges win))
               (wl (nth 0 edges))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (wb (nth 3 edges))
               (gpu-info (and (featurep 'etaf-gpu-backend)
                              (fboundp 'etaf-gpu-info)
                              (etaf-gpu-info buf)))
               (box (if (and gpu-info (plist-get gpu-info :active))
                        (etaf--surface-gpu-box runtime ref wl wt gpu-info)
                      (etaf--surface-text-box runtime ref buf win wl wt))))
          (when box
            (pcase-let* ((`(,fx ,fy ,fw ,fh) box)
                         (in-view (and (>= (- (min (+ fx fw) wr) (max fx wl)) 1)
                                       (>= (- (min (+ fy fh) wb) (max fy wt)) 1)))
                         (occluded (and (etaf-runtime-overlay-active-p runtime)
                                        (not (etaf--host-in-top-overlay-p runtime ref))
                                        t)))
              (list :frame frame :window win :buffer buf
                    :x fx :y fy :width fw :height fh
                    :clip (list wl wt (max 0 (- wr wl)) (max 0 (- wb wt)))
                    :visible (and in-view t)
                    :occluded occluded))))))))

(provide 'etaf-viewport)
;;; etaf-viewport.el ends here
