;;; egfx-sync.el --- Internal reactive geometry sync and mount hooks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal geometry synchronizer keeping mounted `egfx' surfaces aligned with
;; Emacs window scrolling, resizing, buffer switching, frame deletion, and
;; floating child-frame occlusion.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)
(require 'egfx-anchor)
(require 'egfx-occlusion)
(require 'egfx-input)

(declare-function egfx--native-surface-configure "egfx-core"
                  (handle window-id title outer-x outer-y content-w content-h is-child
                          x y w h clip-x clip-y clip-w clip-h visible
                          &optional transparent opacity corner z-index
                          pointer-mode keyboard-mode pacing fps
                          bg-r bg-g bg-b bg-a holes))
(declare-function egfx--native-surface-snapshot-tiff "egfx-core" (handle width height))
(declare-function egfx--surface-destroy "egfx-surface" (surface))

(defvar egfx--hooks-installed nil
  "Non-nil while global Emacs hooks for `egfx' sync are active.")

(defvar egfx--in-sync nil
  "Reentrancy guard during `egfx--sync'.")

(defun egfx--clear-mirror-overlays (surface)
  "Delete any secondary-window mirror overlays belonging to SURFACE."
  (when-let* ((ovs (egfx-surface-mirror-overlays surface)))
    (dolist (ov ovs)
      (when (overlayp ov)
        (delete-overlay ov)))
    (setf (egfx-surface-mirror-overlays surface) nil)))

(defun egfx--sync-mirrors (surface geom)
  "Synchronize secondary-window mirror overlays for SURFACE at GEOM."
  (let ((policy (or (egfx-surface-multi-window surface) 'mirror))
        (extras (plist-get geom :extra-windows))
        (buf (plist-get geom :buffer))
        (beg (plist-get geom :beg))
        (end (plist-get geom :end)))
    (if (or (not (eq policy 'mirror))
            (null extras)
            (not (and buf (buffer-live-p buf) (integerp beg) (integerp end))))
        (egfx--clear-mirror-overlays surface)
      (let* ((now (float-time))
             (last (or (egfx-surface-mirror-last-time surface) 0.0))
             (w (max 1 (round (or (plist-get geom :w) (egfx-surface-width surface) 64))))
             (h (max 1 (round (or (plist-get geom :h) (egfx-surface-height surface) 64))))
             (img
              (cond
               ((and (eq (egfx-surface-backend surface) 'native-gpu)
                     (egfx-surface-native-handle surface)
                     (fboundp 'egfx--native-surface-snapshot-tiff)
                     (image-type-available-p 'tiff)
                     (or (null (egfx-surface-mirror-overlays surface))
                         (>= (- now last) 0.1)))
                (when-let* ((tiff (ignore-errors
                                    (egfx--native-surface-snapshot-tiff
                                     (egfx-surface-native-handle surface) w h))))
                  (setf (egfx-surface-mirror-last-time surface) now)
                  (create-image tiff 'tiff t :scale 1.0 :ascent 'center)))
               ((egfx-surface-last-pixels surface)
                (egfx--rgba-to-image
                 (egfx-surface-last-pixels surface)
                 (or (egfx-surface-last-pixels-w surface) w)
                 (or (egfx-surface-last-pixels-h surface) h)))
               ((when-let* ((first-ov (car (egfx-surface-mirror-overlays surface))))
                  (and (overlayp first-ov) (overlay-get first-ov 'display))))
               (t nil))))
        (egfx--clear-mirror-overlays surface)
        (when img
          (let ((new-ovs nil))
            (dolist (ew extras)
              (when (window-live-p ew)
                (let ((ov (make-overlay beg end buf)))
                  (overlay-put ov 'window ew)
                  (overlay-put ov 'display img)
                  (overlay-put ov 'priority 10)
                  (push ov new-ovs))))
            (setf (egfx-surface-mirror-overlays surface) (nreverse new-ovs))))))))

(defun egfx--apply-native-hidden (surface)
  "Hide SURFACE's native GPU host without destroying it."
  (when-let* ((h (egfx-surface-native-handle surface)))
    (when (fboundp 'egfx--native-surface-configure)
      (egfx--native-surface-configure
       h nil "" 0.0 0.0 0.0 0.0 nil
       0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 nil))))

(defun egfx--sync-one (surface)
  "Synchronize one live SURFACE against its anchor and occlusion state."
  (when (and (egfx-surface-p surface) (egfx-surface-live-p surface))
    (let* ((anchor (egfx-surface-anchor surface))
           (geom (and anchor (egfx--anchor-resolve anchor surface)))
           (want-vis (and (egfx-surface-visible surface)
                          geom
                          (plist-get geom :visible)
                          t))
           (backend (egfx-surface-backend surface)))
      (when (eq backend 'mock)
        (push (list :sync want-vis
                    (and geom (plist-get geom :x))
                    (and geom (plist-get geom :y))
                    (and geom (plist-get geom :w))
                    (and geom (plist-get geom :h)))
              (egfx-surface-mock-log surface)))
      (if (not want-vis)
          (progn
            (setf (egfx-surface-occlusion-holes surface) nil
                  (egfx-surface-last-geometry surface) nil)
            (egfx--clear-mirror-overlays surface)
            (when (egfx--native-backend-p backend)
              (egfx--leave-full-occlusion surface)
              (egfx--apply-native-hidden surface)))
        (let* ((frame (or (plist-get geom :frame) (selected-frame)))
               (x (float (or (plist-get geom :x) 0)))
               (y (float (or (plist-get geom :y) 0)))
               (w (float (max 1 (or (plist-get geom :w) (egfx-surface-width surface) 1))))
               (h (float (max 1 (or (plist-get geom :h) (egfx-surface-height surface) 1))))
               (clip (or (plist-get geom :clip) (list x y w h)))
               (scale (float (or (ignore-errors (frame-scale-factor frame)) 1.0)))
               (occ (egfx--collect-occlusion surface geom))
               (policy (or (egfx-surface-occlusion-mode surface) egfx-occlusion-strategy))
               (full-occ (or (eq occ t)
                             (and (consp occ) (eq (car occ) :holes)
                                  (memq policy '(snapshot hide)))))
               (holes (and (not full-occ)
                           (consp occ) (eq (car occ) :holes)
                           (cadr occ)))
               (prev-w (egfx-surface-width surface))
               (prev-h (egfx-surface-height surface))
               (prev-scale (egfx-surface-scale surface))
               (resized (or (not (eql prev-w w))
                            (not (eql prev-h h))
                            (not (eql prev-scale scale)))))
          (setf (egfx-surface-width surface) w
                (egfx-surface-height surface) h
                (egfx-surface-scale surface) scale
                (egfx-surface-occlusion-holes surface) holes
                (egfx-surface-last-geometry surface) geom)
          (when resized
            (when (functionp (egfx-surface-on-resize surface))
              (ignore-errors (funcall (egfx-surface-on-resize surface) surface w h scale))))
          (when (egfx--native-backend-p backend)
            (if full-occ
                (progn
                  (egfx--enter-full-occlusion surface geom)
                  (egfx--apply-native-hidden surface))
              (egfx--leave-full-occlusion surface)
              (when-let* ((handle (egfx-surface-native-handle surface)))
                (let* ((fg (egfx--frame-geometry frame))
                       (bg (egfx--parse-color-rgba
                            (egfx-surface-background surface)
                            (if (egfx-surface-transparent surface) 0.0 1.0))))
                  (egfx--native-surface-configure
                   handle
                   (nth 0 fg) (nth 1 fg) (nth 2 fg) (nth 3 fg)
                   (nth 4 fg) (nth 5 fg) (nth 6 fg)
                   x y w h
                   (float (nth 0 clip)) (float (nth 1 clip))
                   (float (nth 2 clip)) (float (nth 3 clip))
                   t
                   (and (egfx-surface-transparent surface) t)
                   (float (or (egfx-surface-opacity surface) 1.0))
                   (float (or (egfx-surface-corner-radius surface) 0.0))
                   (or (egfx-surface-z-index surface) 0)
                   (egfx--pointer-mode-code (or (egfx-surface-pointer-mode surface) 'pass-through))
                   (egfx--keyboard-mode-code (or (egfx-surface-keyboard-mode surface) 'emacs))
                   (egfx--pacing-code (or (egfx-surface-pacing surface) 'on-demand))
                   (float (or (egfx-surface-fps surface) 60.0))
                   (nth 0 bg) (nth 1 bg) (nth 2 bg) (nth 3 bg)
                   holes)))))
          (egfx--sync-mirrors surface geom))))))

(defun egfx--sync (&optional target)
  "Synchronize mounted internal surfaces with Emacs window geometry."
  (unless egfx--in-sync
    (let ((egfx--in-sync t))
      (cond
       ((egfx-surface-p target)
        (ignore-errors (egfx--sync-one target)))
       ((bufferp target)
        (dolist (s (copy-sequence egfx--surfaces))
          (when (eq (egfx--anchor-live-buffer (egfx-surface-anchor s)) target)
            (ignore-errors (egfx--sync-one s)))))
       ((windowp target)
        (let ((buf (and (window-live-p target) (window-buffer target))))
          (dolist (s (copy-sequence egfx--surfaces))
            (let ((a (egfx-surface-anchor s)))
              (when (or (eq (and a (egfx--anchor-window a)) target)
                        (and buf (eq (egfx--anchor-live-buffer a) buf)))
                (ignore-errors (egfx--sync-one s)))))))
       (t
        (dolist (s (copy-sequence egfx--surfaces))
          (when (egfx-surface-anchor s)
            (ignore-errors (egfx--sync-one s))))))))
  t)

(defun egfx--hook-sync-all (&rest _args)
  "Hook adapter syncing all mounted surfaces."
  (egfx--sync))

(defun egfx--hook-sync-scroll (win _start)
  "Hook adapter syncing surfaces shown in scrolled WIN."
  (egfx--sync win))

(defun egfx--close-surface-owner (surface)
  "Close SURFACE's owning canvas if registered, else destroy SURFACE directly."
  (if (functionp (egfx-surface-on-destroy surface))
      (ignore-errors (funcall (egfx-surface-on-destroy surface) surface))
    (ignore-errors (egfx--surface-destroy surface))))

(defun egfx--hook-kill-buffer ()
  "Auto-close canvases anchored to the buffer being killed."
  (let ((buf (current-buffer)))
    (dolist (s (copy-sequence egfx--surfaces))
      (when (eq (egfx--anchor-live-buffer (egfx-surface-anchor s)) buf)
        (egfx--close-surface-owner s)))))

(defun egfx--hook-delete-frame (frame)
  "Auto-close canvases anchored directly to deleted FRAME."
  (dolist (s (copy-sequence egfx--surfaces))
    (let ((a (egfx-surface-anchor s)))
      (when (and a (eq (egfx--anchor-kind a) 'frame)
                 (eq (egfx--anchor-frame a) frame))
        (egfx--close-surface-owner s)))))

(defun egfx--update-hooks ()
  "Install global Emacs hooks while attached surfaces exist, remove when idle."
  (let ((any-attached (cl-some (lambda (s)
                                 (and (egfx-surface-live-p s)
                                      (egfx-surface-anchor s)))
                               egfx--surfaces)))
    (cond
     ((and any-attached (not egfx--hooks-installed))
      (setq egfx--hooks-installed t)
      (add-hook 'window-scroll-functions #'egfx--hook-sync-scroll)
      (add-hook 'window-configuration-change-hook #'egfx--hook-sync-all)
      (add-hook 'window-size-change-functions #'egfx--hook-sync-all)
      (add-hook 'buffer-list-update-hook #'egfx--hook-sync-all)
      (add-hook 'kill-buffer-hook #'egfx--hook-kill-buffer)
      (add-hook 'delete-frame-functions #'egfx--hook-delete-frame))
     ((and (not any-attached) egfx--hooks-installed)
      (setq egfx--hooks-installed nil)
      (remove-hook 'window-scroll-functions #'egfx--hook-sync-scroll)
      (remove-hook 'window-configuration-change-hook #'egfx--hook-sync-all)
      (remove-hook 'window-size-change-functions #'egfx--hook-sync-all)
      (remove-hook 'buffer-list-update-hook #'egfx--hook-sync-all)
      (remove-hook 'kill-buffer-hook #'egfx--hook-kill-buffer)
      (remove-hook 'delete-frame-functions #'egfx--hook-delete-frame)))))

(defun egfx--attach (surface anchor)
  "Attach internal live SURFACE to ANCHOR and synchronize its presentation."
  (unless (and (egfx-surface-p surface) (egfx-surface-live-p surface))
    (user-error "Cannot attach a destroyed or invalid egfx surface"))
  (unless (egfx-anchor-p anchor)
    (user-error "Expected an egfx anchor: %S" anchor))
  (setf (egfx-surface-anchor surface) anchor)
  (egfx--update-hooks)
  (egfx--input-update-timer)
  (egfx--sync surface)
  (when (and (not noninteractive)
             (egfx--native-backend-p (egfx-surface-backend surface)))
    (run-at-time 0.016 nil
                 (lambda (s)
                   (when (and (egfx-surface-live-p s) (egfx-surface-anchor s))
                     (egfx--sync s)))
                 surface))
  surface)

(defun egfx--detach (surface)
  "Detach internal SURFACE from its current anchor and hide it."
  (when (and (egfx-surface-p surface) (egfx-surface-live-p surface))
    (egfx--leave-full-occlusion surface)
    (egfx--clear-mirror-overlays surface)
    (egfx--fallback-clear-overlay surface)
    (when (egfx--native-backend-p (egfx-surface-backend surface))
      (egfx--apply-native-hidden surface))
    (setf (egfx-surface-anchor surface) nil
          (egfx-surface-last-geometry surface) nil)
    (egfx--update-hooks)
    (egfx--input-update-timer))
  surface)

(provide 'egfx-sync)
;;; egfx-sync.el ends here
