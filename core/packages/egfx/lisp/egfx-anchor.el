;;; egfx-anchor.el --- Internal canvas mount targets and geometry calculation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal geometry resolver mapping Emacs overlays, regions, windows, frames,
;; or custom rect callbacks into normalized logical pixel rectangles and
;; viewport clip boxes.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)

(cl-defstruct (egfx-anchor (:constructor egfx--anchor-make)
                           (:conc-name egfx--anchor-))
  "Internal mount descriptor determining where a surface appears on screen."
  kind
  buffer
  overlay
  beg
  end
  window
  frame
  columns
  rows
  pixel-width
  pixel-height
  x
  y
  margins
  top-inset
  bottom-inset
  clip
  rect-fn
  occluded-fn
  placeholder-fn)

(defun egfx--make-anchor-overlay (overlay &rest options)
  "Create an internal anchor pinning a surface onto buffer OVERLAY."
  (unless (overlayp overlay)
    (user-error "Expected an Emacs overlay: %S" overlay))
  (egfx--anchor-make
   :kind 'overlay
   :overlay overlay
   :buffer (overlay-buffer overlay)
   :columns (plist-get options :columns)
   :rows (plist-get options :rows)
   :pixel-width (plist-get options :pixel-width)
   :pixel-height (plist-get options :pixel-height)
   :top-inset (or (plist-get options :top-inset) 0)
   :bottom-inset (or (plist-get options :bottom-inset) 0)
   :clip t))

(defun egfx--make-anchor-region (buffer beg end &rest options)
  "Create an internal anchor pinning a surface to BEG..END inside BUFFER."
  (unless (bufferp buffer)
    (user-error "Expected a buffer: %S" buffer))
  (let ((mbeg (copy-marker (with-current-buffer buffer beg)))
        (mend (copy-marker (with-current-buffer buffer end) t)))
    (egfx--anchor-make
     :kind 'region
     :buffer buffer
     :beg mbeg
     :end mend
     :columns (plist-get options :columns)
     :rows (plist-get options :rows)
     :pixel-width (plist-get options :pixel-width)
     :pixel-height (plist-get options :pixel-height)
     :top-inset (or (plist-get options :top-inset) 0)
     :bottom-inset (or (plist-get options :bottom-inset) 0)
     :clip t)))

(defun egfx--make-anchor-window (window &rest options)
  "Create an internal anchor filling Emacs WINDOW for its current buffer."
  (unless (windowp window)
    (user-error "Expected an Emacs window: %S" window))
  (egfx--anchor-make
   :kind 'window
   :window window
   :buffer (or (plist-get options :buffer)
               (and (window-live-p window) (window-buffer window)))
   :margins (or (plist-get options :margins) '(0 0 0 0))
   :clip t))

(defun egfx--make-anchor-frame (frame &rest options)
  "Create an internal anchor positioned in FRAME (including child frames)."
  (unless (framep frame)
    (user-error "Expected an Emacs frame: %S" frame))
  (egfx--anchor-make
   :kind 'frame
   :frame frame
   :x (or (plist-get options :x) 0)
   :y (or (plist-get options :y) 0)
   :pixel-width (plist-get options :width)
   :pixel-height (plist-get options :height)
   :clip (if (plist-member options :clip) (plist-get options :clip) t)))

(defun egfx--make-anchor-custom (&rest options)
  "Create an internal anchor driven by caller callbacks."
  (unless (functionp (plist-get options :rect-fn))
    (user-error "Custom mount plist requires a :rect-fn function"))
  (egfx--anchor-make
   :kind 'custom
   :buffer (plist-get options :buffer)
   :rect-fn (plist-get options :rect-fn)
   :occluded-fn (plist-get options :occluded-fn)
   :placeholder-fn (plist-get options :placeholder-fn)
   :clip t))

(defun egfx--frame-geometry (frame)
  "Return host-window lookup geometry for FRAME.
Format: `(WINDOW-ID TITLE OUTER-X OUTER-Y CONTENT-W CONTENT-H IS-CHILD)'."
  (let* ((is-child (and (frame-parent frame) t))
         (outer
          (let ((raw (or (ignore-errors (frame-edges frame 'outer-edges))
                         (let ((p (frame-position frame)))
                           (list (car p) (cdr p) 0 0)))))
            (if-let* ((par (and is-child (frame-parent frame)))
                      (pe (ignore-errors (frame-edges par 'inner-edges))))
                (list (+ (nth 0 pe) (nth 0 raw))
                      (+ (nth 1 pe) (nth 1 raw))
                      (+ (nth 0 pe) (nth 2 raw))
                      (+ (nth 1 pe) (nth 3 raw)))
              raw)))
         (title (or (frame-parameter frame 'title)
                    (frame-parameter frame 'name)
                    ""))
         (wid (or (frame-parameter frame 'window-id)
                  (frame-parameter frame 'outer-window-id))))
    (list wid title
          (float (nth 0 outer)) (float (nth 1 outer))
          (float (frame-pixel-width frame)) (float (frame-pixel-height frame))
          is-child)))

(defun egfx--resolve-inline-rect (buffer beg end anchor surface)
  "Compute clipped frame pixel rect for BEG..END in BUFFER."
  (when (and buffer (buffer-live-p buffer) (integerp beg) (integerp end))
    (let* ((windows (get-buffer-window-list buffer nil t))
           (sel (selected-window))
           (policy (or (and (egfx-surface-p surface) (egfx-surface-multi-window surface))
                       'mirror))
           (win (cond
                 ((memq sel windows) sel)
                 ((and (eq policy 'active-only) (> (length windows) 1)) nil)
                 (t (car windows))))
           (extra-windows (and win (delq win (copy-sequence windows))))
           (frame (and win (window-live-p win) (window-frame win))))
      (when (and win frame (frame-live-p frame))
        (let* ((cw (frame-char-width frame))  ; frame metric
               (ch (frame-char-height frame)) ; frame metric
               (disp-w (or (egfx--anchor-pixel-width anchor)
                           (and (egfx--anchor-columns anchor)
                                (* (egfx--anchor-columns anchor) cw))
                           (egfx-surface-width surface)
                           (* 64 cw)))
               (disp-h (or (egfx--anchor-pixel-height anchor)
                           (and (egfx--anchor-rows anchor)
                                (* (egfx--anchor-rows anchor) ch))
                           (egfx-surface-height surface)
                           (* 20 ch)))
               (wstart (window-start win))
               (wend (window-end win t))
               (edges (window-inside-pixel-edges win))
               (wl (nth 0 edges))
               (wt (nth 1 edges))
               (wr (nth 2 edges))
               (wb (nth 3 edges))
               (ti (max 0 (or (egfx--anchor-top-inset anchor) 0)))
               (bi (max 0 (or (egfx--anchor-bottom-inset anchor) 0)))
               (visible-p (and (< beg wend) (> end wstart)))
               (anchor-xy nil)
               (hidden-lines 0))
          (when visible-p
            (with-current-buffer buffer
              (save-excursion
                (if (>= beg wstart)
                    (let ((posn (posn-at-point beg win)))
                      (setq anchor-xy (and posn (posn-x-y posn))))
                  (setq hidden-lines (count-lines beg wstart))
                  (let ((posn (posn-at-point wstart win)))
                    (setq anchor-xy (and posn (posn-x-y posn))))))))
          (when anchor-xy
            (let* ((fx (+ wl (car anchor-xy)))
                   (fy (+ wt (- (cdr anchor-xy) (* hidden-lines ch)) ti))
                   (fw (max 1 disp-w))
                   (fh (max 1 (- disp-h ti bi)))
                   (clip-x wl)
                   (clip-y wt)
                   (clip-w (max 0 (- wr wl)))
                   (clip-h (max 0 (- wb wt)))
                   (vx1 (max fx clip-x))
                   (vy1 (max fy clip-y))
                   (vx2 (min (+ fx fw) (+ clip-x clip-w)))
                   (vy2 (min (+ fy fh) (+ clip-y clip-h)))
                   (in-view (and (>= (- vx2 vx1) 1) (>= (- vy2 vy1) 1))))
              (list :frame frame
                    :window win
                    :extra-windows extra-windows
                    :buffer buffer
                    :beg beg
                    :end end
                    :x fx :y fy :w fw :h fh
                    :clip (list clip-x clip-y clip-w clip-h)
                    :visible (and in-view (eq (frame-visible-p frame) t) t)))))))))

(defun egfx--anchor-resolve (anchor surface)
  "Resolve ANCHOR for SURFACE into a normalized geometry plist or nil."
  (when anchor
    (pcase (egfx--anchor-kind anchor)
      ('overlay
       (let* ((ov (egfx--anchor-overlay anchor))
              (buf (and (overlayp ov) (overlay-buffer ov))))
         (when (and buf (buffer-live-p buf))
           (setf (egfx--anchor-buffer anchor) buf)
           (egfx--resolve-inline-rect
            buf (overlay-start ov) (overlay-end ov) anchor surface))))
      ('region
       (let* ((buf (egfx--anchor-buffer anchor))
              (beg (egfx--anchor-beg anchor))
              (end (egfx--anchor-end anchor)))
         (when (and buf (buffer-live-p buf)
                    (marker-position beg) (marker-position end))
           (egfx--resolve-inline-rect
            buf (marker-position beg) (marker-position end) anchor surface))))
      ('window
       (let* ((orig-win (egfx--anchor-window anchor))
              (owner-buf (egfx--anchor-buffer anchor))
              (win (cond
                    ((and (windowp orig-win) (window-live-p orig-win)
                          (or (null owner-buf)
                              (eq (window-buffer orig-win) owner-buf)))
                     orig-win)
                    ((and (bufferp owner-buf) (buffer-live-p owner-buf))
                     (get-buffer-window owner-buf t))
                    (t nil))))
         (when (and (windowp win) (window-live-p win))
           (let* ((frame (window-frame win))
                  (edges (window-inside-pixel-edges win))
                  (m (or (egfx--anchor-margins anchor) '(0 0 0 0)))
                  (mt (nth 0 m)) (mr (nth 1 m)) (mb (nth 2 m)) (ml (nth 3 m))
                  (x (+ (nth 0 edges) ml))
                  (y (+ (nth 1 edges) mt))
                  (w (max 0 (- (nth 2 edges) (nth 0 edges) ml mr)))
                  (h (max 0 (- (nth 3 edges) (nth 1 edges) mt mb))))
             (list :frame frame
                   :window win
                   :buffer (window-buffer win)
                   :x x :y y :w w :h h
                   :clip (list x y w h)
                   :visible (and (> w 0) (> h 0) (eq (frame-visible-p frame) t) t))))))
      ('frame
       (let ((frame (egfx--anchor-frame anchor)))
         (when (and (framep frame) (frame-live-p frame))
           (let* ((fw (frame-pixel-width frame))
                  (fh (frame-pixel-height frame))
                  (x (or (egfx--anchor-x anchor) 0))
                  (y (or (egfx--anchor-y anchor) 0))
                  (w (or (egfx--anchor-pixel-width anchor) (egfx-surface-width surface) fw))
                  (h (or (egfx--anchor-pixel-height anchor) (egfx-surface-height surface) fh)))
             (list :frame frame
                   :x x :y y :w w :h h
                   :clip (if (egfx--anchor-clip anchor) (list 0 0 fw fh) (list x y w h))
                   :visible (and (> w 0) (> h 0) (eq (frame-visible-p frame) t) t))))))
      ('custom
       (when-let* ((fn (egfx--anchor-rect-fn anchor))
                   (res (ignore-errors (funcall fn))))
         res)))))

(defun egfx--anchor-live-buffer (anchor)
  "Return the live owner buffer associated with ANCHOR, or nil."
  (when anchor
    (let ((buf (pcase (egfx--anchor-kind anchor)
                 ('overlay (and (overlayp (egfx--anchor-overlay anchor))
                                (overlay-buffer (egfx--anchor-overlay anchor))))
                 ('window (or (egfx--anchor-buffer anchor)
                              (and (window-live-p (egfx--anchor-window anchor))
                                   (window-buffer (egfx--anchor-window anchor)))))
                 (_ (egfx--anchor-buffer anchor)))))
      (and buf (buffer-live-p buf) buf))))

(provide 'egfx-anchor)
;;; egfx-anchor.el ends here
