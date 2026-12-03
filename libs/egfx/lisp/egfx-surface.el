;;; egfx-surface.el --- Internal L0 surface lifecycle and native bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal L0 lifecycle primitives hidden behind `egfx-canvas': backend
;; selection, native handle creation/reconfiguration, internal native RPC,
;; raw pixel presentation, zero-disk in-memory snapshots, and teardown.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)
(require 'egfx-anchor)
(require 'egfx-fallback)
(require 'egfx-occlusion)
(require 'egfx-input)
(require 'egfx-sync)

(declare-function egfx--native-surface-create "egfx-core"
                  (provider &optional transparent opacity corner z-index
                            pointer-mode keyboard-mode pacing fps
                            bg-r bg-g bg-b bg-a init-args))
(declare-function egfx--native-surface-set-provider "egfx-core"
                  (handle provider &optional init-args))
(declare-function egfx--native-surface-call "egfx-core" (handle method &rest args))
(declare-function egfx--native-surface-invalidate "egfx-core" (handle))
(declare-function egfx--native-surface-grab-rgba "egfx-core" (handle width height))
(declare-function egfx--native-surface-snapshot-tiff "egfx-core" (handle width height))
(declare-function egfx--native-surface-frame-count "egfx-core" (handle))
(declare-function egfx--native-surface-destroy "egfx-core" (handle))
(declare-function egfx--native-encode-tiff "egfx-core" (rgba width height))

(defun egfx--select-backend (requested fallback &optional frame)
  "Select the best usable backend given REQUESTED and FALLBACK chain on FRAME."
  (let* ((f (or frame (selected-frame)))
         (pref (pcase (or requested egfx-default-backend 'auto)
                 ('gpu 'native-gpu)
                 (other other)))
         (chain (if (eq pref 'auto)
                    (cons 'native-gpu (or fallback egfx--default-fallback))
                  (cons pref (or fallback egfx--default-fallback)))))
    (or (cl-find-if (lambda (b) (egfx-available-p b f)) chain)
        'ascii)))

(cl-defun egfx--surface-create
    (&key (backend nil)
          (provider 'egfx-2d)
          (provider-args nil)
          (anchor nil)
          (width nil)
          (height nil)
          (transparent nil)
          (opacity 1.0)
          (corner-radius 0)
          (background "#000000")
          (z-index 0)
          (pointer 'pass-through)
          (keyboard 'emacs)
          (pacing 'on-demand)
          (fps 60)
          (occlusion nil)
          (multi-window 'mirror)
          (fallback nil)
          (on-event nil)
          (on-resize nil)
          (on-error nil)
          (on-destroy nil)
          (owner-canvas nil))
  "Create and return an internal `egfx-surface'."
  (unless (and (symbolp provider) provider)
    (user-error "Internal renderer must be a symbol: %S" provider))
  (unless (and (numberp opacity) (<= 0.0 opacity 1.0))
    (user-error "Opacity must be a number in 0.0..1.0: %S" opacity))
  (unless (and (numberp corner-radius) (>= corner-radius 0))
    (user-error "Corner radius must be non-negative: %S" corner-radius))
  (unless (integerp z-index)
    (user-error "Z-index must be an integer: %S" z-index))
  (egfx--pacing-code pacing)

  (let* ((modes (egfx--resolve-input-modes pointer keyboard nil))
         (pm (nth 0 modes))
         (km (nth 1 modes))
         (im (nth 2 modes))
         (fb (or fallback egfx--default-fallback))
         (effective (egfx--select-backend backend fb))
         (handle nil)
         (bg-rgba (egfx--parse-color-rgba background (if transparent 0.0 1.0))))
    (when (egfx--native-backend-p effective)
      (setq handle
            (ignore-errors
              (egfx--native-surface-create
               (symbol-name provider)
               (and transparent t)
               (float opacity)
               (float corner-radius)
               z-index
               (egfx--pointer-mode-code pm)
               (egfx--keyboard-mode-code km)
               (egfx--pacing-code pacing)
               (float (or fps 60.0))
               (nth 0 bg-rgba) (nth 1 bg-rgba) (nth 2 bg-rgba) (nth 3 bg-rgba)
               (and (stringp provider-args) provider-args))))
      (unless handle
        (setq effective (or (cl-find-if (lambda (b)
                                          (and (not (egfx--native-backend-p b))
                                               (egfx-available-p b)))
                                        fb)
                            'ascii))))
    (let ((surf (egfx--surface-make
                 :id (cl-incf egfx--id-counter)
                 :live-p t
                 :requested-backend (or backend egfx-default-backend)
                 :backend effective
                 :provider provider
                 :provider-args provider-args
                 :provider-state (make-hash-table :test #'eq)
                 :fallback fb
                 :native-handle handle
                 :width (and width (float width))
                 :height (and height (float height))
                 :scale 1.0
                 :transparent (and transparent t)
                 :opacity (float opacity)
                 :corner-radius (float corner-radius)
                 :background background
                 :z-index z-index
                 :pointer-mode pm
                 :keyboard-mode km
                 :input-mode im
                 :pacing pacing
                 :fps (float (or fps 60.0))
                 :occlusion-mode occlusion
                 :multi-window multi-window
                 :on-event on-event
                 :on-resize on-resize
                 :on-error on-error
                 :on-destroy on-destroy
                 :owner-canvas owner-canvas
                 :visible t
                 :frames 0)))
      (push surf egfx--surfaces)
      (egfx--input-update-timer)
      (when anchor
        (egfx--attach surf anchor))
      surf)))

(defun egfx--surface-live-p (surface)
  "Return non-nil when internal SURFACE is live."
  (and (egfx-surface-p surface) (egfx-surface-live-p surface) t))

(defun egfx--surface-info (surface)
  "Return a detached info plist for internal SURFACE."
  (let* ((handle (egfx-surface-native-handle surface))
         (frames (if (and (egfx-surface-live-p surface)
                          handle
                          (fboundp 'egfx--native-surface-frame-count))
                     (egfx--native-surface-frame-count handle)
                   (egfx-surface-frames surface))))
    (list :id (egfx-surface-id surface)
          :live (and (egfx-surface-live-p surface) t)
          :backend (egfx-surface-backend surface)
          :attached (and (egfx-surface-anchor surface) t)
          :visible (and (egfx-surface-visible surface) t)
          :occluded (and (egfx-surface-occluded-p surface) t)
          :holes (copy-sequence (egfx-surface-occlusion-holes surface))
          :width (egfx-surface-width surface)
          :height (egfx-surface-height surface)
          :scale (egfx-surface-scale surface)
          :transparent (and (egfx-surface-transparent surface) t)
          :opacity (egfx-surface-opacity surface)
          :corner-radius (egfx-surface-corner-radius surface)
          :background (egfx-surface-background surface)
          :z-index (egfx-surface-z-index surface)
          :pointer (egfx-surface-pointer-mode surface)
          :keyboard (egfx-surface-keyboard-mode surface)
          :frames frames)))

(defun egfx--surface-call (surface method &rest args)
  "Invoke internal native command METHOD with ARGS on live SURFACE."
  (unless (egfx--surface-live-p surface)
    (user-error "Cannot draw on a closed egfx canvas"))
  (pcase (egfx-surface-backend surface)
    ((or 'native-gpu 'native-container)
     (if (and (egfx-surface-native-handle surface)
              (fboundp 'egfx--native-surface-call))
         (let ((res (apply #'egfx--native-surface-call
                           (egfx-surface-native-handle surface)
                           (if (symbolp method) (symbol-name method) method)
                           args)))
           (if (and (consp res) (eq (car res) t))
               (cdr res)
             (signal 'egfx-error
                     (list (or (cdr-safe res)
                               (format "Native render command %S failed" method))))))
       (signal 'egfx-error
               (list (format "Native render command %S unavailable" method)))))
    ('mock
     (push (cons :call (cons method args)) (egfx-surface-mock-log surface))
     t)
    (_ nil)))

(defun egfx--surface-ensure-provider (surface target-provider)
  "Transparently switch SURFACE between built-in `egfx-2d' and `pixels' engines."
  (when (and (egfx--surface-live-p surface)
             (not (eq (egfx-surface-provider surface) target-provider))
             (memq (egfx-surface-provider surface) '(egfx-2d pixels)))
    (when (and (eq (egfx-surface-backend surface) 'native-gpu)
               (egfx-surface-native-handle surface)
               (fboundp 'egfx--native-surface-set-provider))
      (unless (egfx--native-surface-set-provider
               (egfx-surface-native-handle surface)
               (symbol-name target-provider)
               nil)
        (signal 'egfx-error
                (list (format "Failed to activate internal engine %S" target-provider)))))
    (setf (egfx-surface-provider surface) target-provider)))

(defun egfx--surface-configure (surface &rest options)
  "Update presentation properties of internal live SURFACE."
  (unless (egfx--surface-live-p surface)
    (user-error "Cannot configure a closed egfx canvas"))
  (when (plist-member options :transparent)
    (setf (egfx-surface-transparent surface) (and (plist-get options :transparent) t)))
  (when (plist-member options :opacity)
    (let ((op (plist-get options :opacity)))
      (unless (and (numberp op) (<= 0.0 op 1.0))
        (user-error "Opacity must be in 0.0..1.0: %S" op))
      (setf (egfx-surface-opacity surface) (float op))))
  (when (plist-member options :corner-radius)
    (let ((cr (plist-get options :corner-radius)))
      (unless (and (numberp cr) (>= cr 0))
        (user-error "Corner radius must be non-negative: %S" cr))
      (setf (egfx-surface-corner-radius surface) (float cr))))
  (when (plist-member options :background)
    (setf (egfx-surface-background surface) (plist-get options :background)))
  (when (plist-member options :z-index)
    (let ((z (plist-get options :z-index)))
      (unless (integerp z) (user-error "Z-index must be an integer: %S" z))
      (setf (egfx-surface-z-index surface) z)))
  (when (or (plist-member options :pointer)
            (plist-member options :keyboard))
    (let* ((pm (if (plist-member options :pointer)
                   (plist-get options :pointer)
                 (egfx-surface-pointer-mode surface)))
           (km (if (plist-member options :keyboard)
                   (plist-get options :keyboard)
                 (egfx-surface-keyboard-mode surface)))
           (modes (egfx--resolve-input-modes pm km nil)))
      (setf (egfx-surface-pointer-mode surface) (nth 0 modes)
            (egfx-surface-keyboard-mode surface) (nth 1 modes)
            (egfx-surface-input-mode surface) (nth 2 modes))))
  (when (plist-member options :occlusion)
    (setf (egfx-surface-occlusion-mode surface) (plist-get options :occlusion)))
  (when (plist-member options :multi-window)
    (let ((mw (plist-get options :multi-window)))
      (unless (memq mw '(mirror active-only hide-others))
        (user-error "Unsupported :multi-window policy: %S" mw))
      (setf (egfx-surface-multi-window surface) mw)))
  (when (plist-member options :on-event)
    (setf (egfx-surface-on-event surface) (plist-get options :on-event)))
  (when (plist-member options :on-resize)
    (setf (egfx-surface-on-resize surface) (plist-get options :on-resize)))
  (when (plist-member options :on-error)
    (setf (egfx-surface-on-error surface) (plist-get options :on-error)))
  (when (plist-member options :visible)
    (setf (egfx-surface-visible surface) (and (plist-get options :visible) t)))
  (when (eq (egfx-surface-backend surface) 'mock)
    (push (cons :configure options) (egfx-surface-mock-log surface)))
  (egfx--input-update-timer)
  (when (egfx-surface-anchor surface)
    (egfx--sync surface))
  surface)

(defun egfx--surface-invalidate (surface)
  "Request an immediate repaint of internal live SURFACE."
  (when (egfx--surface-live-p surface)
    (pcase (egfx-surface-backend surface)
      ((or 'native-gpu 'native-container)
       (when-let* ((h (egfx-surface-native-handle surface)))
         (when (fboundp 'egfx--native-surface-invalidate)
           (egfx--native-surface-invalidate h))))
      ('mock
       (cl-incf (egfx-surface-frames surface))
       (push '(:invalidate) (egfx-surface-mock-log surface)))))
  t)

(cl-defun egfx--surface-present-pixels (surface bytes width height &key (format 'rgba8) stride file)
  "Present raw pixel BYTES (or raw pixel FILE) of WIDTH x HEIGHT on SURFACE.
When FILE is a filename string on the `native-gpu' backend, the C pixel
provider reads FILE directly into its staging buffer without allocating an
Emacs Lisp byte string, avoiding GC pressure at 60 FPS."
  (unless (egfx--surface-live-p surface)
    (user-error "Cannot present pixels on a closed egfx canvas"))
  (unless (and (integerp width) (> width 0) (integerp height) (> height 0))
    (user-error "Invalid pixel buffer dimensions: %Sx%S" width height))
  (cond
   ((and (stringp file) (not (string-empty-p file))
         (eq (egfx-surface-backend surface) 'native-gpu)
         (egfx-surface-native-handle surface))
    (egfx--surface-ensure-provider surface 'pixels)
    (let ((ok (egfx--surface-call surface 'present-file (expand-file-name file)
                                  width height (egfx--format-code format)
                                  (or stride 0))))
      (when ok
        (setf (egfx-surface-last-pixels surface) nil
              (egfx-surface-last-pixels-w surface) width
              (egfx-surface-last-pixels-h surface) height
              (egfx-surface-last-pixels-format surface) 'rgba8))
      ok))
   (t
    (let ((data (cond
                 ((stringp bytes) bytes)
                 ((and (stringp file) (file-exists-p file))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (let ((coding-system-for-read 'no-conversion)
                          (file-name-handler-alist nil))
                      (insert-file-contents-literally file))
                    (buffer-string)))
                 (t nil))))
      (unless (stringp data)
        (user-error "Invalid pixel buffer data or missing file: %S" (or file bytes)))
      (let* ((bpp (pcase format ('rgb24 3) ('gray8 1) (_ 4)))
             (eff-stride (or stride (* width bpp))))
        (when (< (length data) (* eff-stride height))
          (user-error "Pixel buffer too small: got %d bytes, need %d"
                      (length data) (* eff-stride height)))
        (let ((rgba (if (= eff-stride (* width bpp))
                        (egfx--pixels-to-rgba data width height format)
                      data)))
          (setf (egfx-surface-last-pixels surface) rgba
                (egfx-surface-last-pixels-w surface) width
                (egfx-surface-last-pixels-h surface) height
                (egfx-surface-last-pixels-format surface) 'rgba8)
          (if (and (eq (egfx-surface-backend surface) 'native-gpu)
                   (egfx-surface-native-handle surface))
              (progn
                (egfx--surface-ensure-provider surface 'pixels)
                (egfx--surface-call surface 'present data width height
                                    (egfx--format-code format) (or stride 0)))
            (egfx--fallback-present-rgba surface rgba width height))))))))

(cl-defun egfx--surface-snapshot (surface &key width height (format 'image))
  "Capture the current rendered picture of internal SURFACE without disk I/O."
  (unless (egfx--surface-live-p surface)
    (user-error "Cannot snapshot a closed egfx canvas"))
  (let* ((w (max 1 (round (or width (egfx-surface-width surface)
                              (egfx-surface-last-pixels-w surface) 64))))
         (h (max 1 (round (or height (egfx-surface-height surface)
                              (egfx-surface-last-pixels-h surface) 64))))
         (handle (egfx-surface-native-handle surface)))
    (cond
     ((and (eq (egfx-surface-backend surface) 'native-gpu) handle)
      (pcase format
        ('rgba8
         (and (fboundp 'egfx--native-surface-grab-rgba)
              (egfx--native-surface-grab-rgba handle w h)))
        ('tiff
         (and (fboundp 'egfx--native-surface-snapshot-tiff)
              (egfx--native-surface-snapshot-tiff handle w h)))
        ('image
         (when-let* ((tiff (and (fboundp 'egfx--native-surface-snapshot-tiff)
                                (egfx--native-surface-snapshot-tiff handle w h))))
           (create-image tiff 'tiff t :scale 1.0 :ascent 'center)))
        (_ (user-error "Unsupported snapshot format: %S" format))))
     (t
      (let* ((rgba (or (egfx-surface-last-pixels surface)
                       (let* ((bg (egfx--parse-color-rgba
                                   (egfx-surface-background surface)
                                   (if (egfx-surface-transparent surface) 0.0 1.0)))
                              (r (round (* 255 (nth 0 bg))))
                              (g (round (* 255 (nth 1 bg))))
                              (b (round (* 255 (nth 2 bg))))
                              (a (round (* 255 (nth 3 bg))))
                              (n (* w h))
                              (buf (make-string (* n 4) 0)))
                         (dotimes (i n)
                           (let ((o (* i 4)))
                             (aset buf o r)
                             (aset buf (+ o 1) g)
                             (aset buf (+ o 2) b)
                             (aset buf (+ o 3) a)))
                         buf)))
             (sw (or (egfx-surface-last-pixels-w surface) w))
             (sh (or (egfx-surface-last-pixels-h surface) h)))
        (pcase format
          ('rgba8 rgba)
          ('tiff
           (when (and (egfx--load-module) (fboundp 'egfx--native-encode-tiff))
             (egfx--native-encode-tiff rgba sw sh)))
          ('image
           (egfx--rgba-to-image rgba sw sh))
          (_ (user-error "Unsupported snapshot format: %S" format))))))))

(defun egfx--surface-destroy (surface)
  "Destroy internal SURFACE idempotently, releasing all native and Emacs resources."
  (when (and (egfx-surface-p surface) (egfx-surface-live-p surface))
    (setf (egfx-surface-live-p surface) nil)
    (egfx--leave-full-occlusion surface)
    (egfx--clear-mirror-overlays surface)
    (egfx--fallback-clear-overlay surface)
    (when-let* ((ov (egfx-surface-owned-overlay surface)))
      (when (overlayp ov) (delete-overlay ov))
      (setf (egfx-surface-owned-overlay surface) nil))
    (when-let* ((h (egfx-surface-native-handle surface)))
      (when (fboundp 'egfx--native-surface-destroy)
        (ignore-errors (egfx--native-surface-destroy h)))
      (setf (egfx-surface-native-handle surface) nil))
    (setf (egfx-surface-anchor surface) nil
          (egfx-surface-last-pixels surface) nil
          (egfx-surface-provider-state surface) nil
          (egfx-surface-canvas-spec surface) nil
          (egfx-surface-owner-canvas surface) nil
          (egfx-surface-on-destroy surface) nil)
    (setq egfx--surfaces (delq surface egfx--surfaces))
    (egfx--update-hooks)
    (egfx--input-update-timer))
  t)

(provide 'egfx-surface)
;;; egfx-surface.el ends here
