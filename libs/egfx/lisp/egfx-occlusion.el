;;; egfx-occlusion.el --- Occlusion detection, hole-punching and snapshot fallback -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Coordinates how a native GPU surface behaves when Emacs overlays, modals,
;; completion popups, or child frames sit above it.  Supports regional
;; hole-punching masks when supported by the platform host, and zero-disk
;; in-memory GPU snapshots (or Emacs 32 canvas handoff) for full occlusion.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)
(require 'egfx-anchor)
(require 'egfx-fallback)

(declare-function egfx--native-surface-snapshot-tiff "egfx-core" (handle width height))

(defun egfx--rect-intersect (ax ay aw ah bx by bw bh)
  "Return `(X Y W H)' intersection of A and B relative to A's origin, or nil."
  (let* ((x1 (max ax bx))
         (y1 (max ay by))
         (x2 (min (+ ax aw) (+ bx bw)))
         (y2 (min (+ ay ah) (+ by bh)))
         (w (- x2 x1))
         (h (- y2 y1)))
    (when (and (> w 0.5) (> h 0.5))
      (list (- x1 ax) (- y1 ay) w h))))

(defun egfx--collect-occlusion (surface geom)
  "Evaluate occlusion for SURFACE at resolved GEOM.
Returns `nil' (clear), `t' (fully occluded), or `(:holes ((X Y W H) ...))'
where hole coordinates are relative to the clipped visible surface origin."
  (let* ((anchor (egfx-surface-anchor surface))
         (frame (plist-get geom :frame))
         (x (plist-get geom :x))
         (y (plist-get geom :y))
         (w (plist-get geom :w))
         (h (plist-get geom :h))
         (clip (or (plist-get geom :clip) (list x y w h)))
         (vx1 (max x (nth 0 clip)))
         (vy1 (max y (nth 1 clip)))
         (vx2 (min (+ x w) (+ (nth 0 clip) (nth 2 clip))))
         (vy2 (min (+ y h) (+ (nth 1 clip) (nth 3 clip))))
         (vw (- vx2 vx1))
         (vh (- vy2 vy1))
         (full nil)
         (holes nil))
    (cl-flet ((absorb (res)
                (cond
                 ((eq res t) (setq full t))
                 ((and (consp res) (eq (car res) :holes))
                  (dolist (r (cadr res))
                    (when (= (length r) 4)
                      (when-let* ((hr (egfx--rect-intersect
                                       vx1 vy1 vw vh
                                       (nth 0 r) (nth 1 r) (nth 2 r) (nth 3 r))))
                        (push hr holes)))))
                 ((and (listp res) (consp (car res)))
                  (dolist (r res)
                    (when (and (listp r) (= (length r) 4))
                      (when-let* ((hr (egfx--rect-intersect
                                       vx1 vy1 vw vh
                                       (nth 0 r) (nth 1 r) (nth 2 r) (nth 3 r))))
                        (push hr holes))))))))
      (when (and anchor (functionp (egfx--anchor-occluded-fn anchor)))
        (absorb (ignore-errors (funcall (egfx--anchor-occluded-fn anchor)))))
      (unless full
        (dolist (fn egfx-occlusion-detectors)
          (unless full
            (absorb (ignore-errors (funcall fn surface frame)))))))
    (cond
     (full t)
     (holes (list :holes (nreverse holes)))
     (t nil))))

(defun egfx--enter-full-occlusion (surface geom)
  "Freeze SURFACE into an in-memory snapshot/canvas placeholder beneath overlays."
  (unless (egfx-surface-occluded-p surface)
    (setf (egfx-surface-occluded-p surface) t)
    (let ((policy (or (egfx-surface-occlusion-mode surface) egfx-occlusion-strategy))
          (w (max 1 (round (or (plist-get geom :w) (egfx-surface-width surface) 64))))
          (h (max 1 (round (or (plist-get geom :h) (egfx-surface-height surface) 64))))
          (anchor (egfx-surface-anchor surface)))
      (when (memq policy '(auto snapshot))
        (let ((handle (egfx-surface-native-handle surface)))
          (when (and handle (fboundp 'egfx--native-surface-snapshot-tiff)
                     (image-type-available-p 'tiff))
            (when-let* ((tiff (ignore-errors
                                (egfx--native-surface-snapshot-tiff handle w h)))
                        (img (create-image tiff 'tiff t :scale 1.0 :ascent 'center)))
              (setf (egfx-surface-occlusion-image surface) img)
              (cond
               ((and anchor (eq (egfx--anchor-kind anchor) 'custom)
                     (functionp (egfx--anchor-placeholder-fn anchor)))
                (ignore-errors (funcall (egfx--anchor-placeholder-fn anchor) img)))
               ((when-let* ((ov (egfx--fallback-target-overlay surface)))
                  (overlay-put ov 'display img)))))))))))

(defun egfx--leave-full-occlusion (surface)
  "Release any temporary occlusion snapshot and restore native GPU display."
  (when (egfx-surface-occluded-p surface)
    (setf (egfx-surface-occluded-p surface) nil)
    (when (egfx-surface-occlusion-image surface)
      (setf (egfx-surface-occlusion-image surface) nil)
      (let ((anchor (egfx-surface-anchor surface)))
        (cond
         ((and anchor (eq (egfx--anchor-kind anchor) 'custom)
               (functionp (egfx--anchor-placeholder-fn anchor)))
          (ignore-errors (funcall (egfx--anchor-placeholder-fn anchor) nil)))
         (t
          (egfx--fallback-clear-overlay surface)))))))

(defun egfx--detect-child-frame-occlusion (_surface frame)
  "Detect visible child frames (such as posframes) floating over FRAME.
Returns `(:holes ((X Y W H) ...))' in FRAME-relative logical pixels, or nil."
  (when (and (framep frame) (frame-live-p frame))
    (let ((rects nil))
      (dolist (cf (frame-list))
        (when (and (not (eq cf frame))
                   (frame-live-p cf)
                   (eq (frame-parent cf) frame)
                   (eq (frame-visible-p cf) t))
          (let* ((edges (ignore-errors (frame-edges cf 'outer-edges)))
                 (pos (and (not edges) (ignore-errors (frame-position cf))))
                 (x (cond (edges (nth 0 edges))
                          ((consp pos) (car pos))
                          (t nil)))
                 (y (cond (edges (nth 1 edges))
                          ((consp pos) (cdr pos))
                          (t nil)))
                 (w (if edges
                        (- (nth 2 edges) (nth 0 edges))
                      (frame-pixel-width cf)))
                 (h (if edges
                        (- (nth 3 edges) (nth 1 edges))
                      (frame-pixel-height cf))))
            (when (and (numberp x) (numberp y)
                       (numberp w) (> w 1)
                       (numberp h) (> h 1))
              (push (list (float x) (float y) (float w) (float h)) rects)))))
      (when rects
        (list :holes (nreverse rects))))))

(add-hook 'egfx-occlusion-detectors #'egfx--detect-child-frame-occlusion)

(provide 'egfx-occlusion)
;;; egfx-occlusion.el ends here
