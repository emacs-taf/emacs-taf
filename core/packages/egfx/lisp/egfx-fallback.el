;;; egfx-fallback.el --- Emacs 32 canvas, image, halfblock, ASCII and mock backends -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Provides non-GPU presentation backends so every `egfx' consumer degrades
;; gracefully on Emacs 32 `:type canvas', pure Emacs images, 24-bit text
;; terminals, ASCII terminals, and headless batch CI (`mock').

;;; Code:

(require 'cl-lib)
(require 'egfx-core)
(require 'egfx-anchor)

(declare-function canvas-refresh "image.c" (image &optional reload-data))
(declare-function egfx--native-encode-tiff "egfx-core" (rgba width height))
(declare-function egfx--native-canvas-blit "egfx-core" (canvas rgba width height))

(defvar egfx--hex-pairs
  (let ((vec (make-vector 256 nil)))
    (dotimes (i 256)
      (aset vec i (format "%02x" i)))
    vec)
  "Precomputed lowercase 2-digit hex strings for bytes 0..255.")

(defun egfx--pixels-to-rgba (bytes width height format)
  "Convert pixel BYTES of FORMAT into tightly packed RGBA8 unibyte string."
  (let ((n (* width height)))
    (pcase format
      ('rgba8 bytes)
      ('bgra8
       (let ((out (make-string (* n 4) 0)))
         (dotimes (i n)
           (let ((o (* i 4)))
             (aset out o       (aref bytes (+ o 2)))
             (aset out (+ o 1) (aref bytes (+ o 1)))
             (aset out (+ o 2) (aref bytes o))
             (aset out (+ o 3) (aref bytes (+ o 3)))))
         out))
      ('rgb24
       (let ((out (make-string (* n 4) 0)))
         (fillarray out 255)
         (dotimes (i n)
           (let ((si (* i 3)) (di (* i 4)))
             (aset out di       (aref bytes si))
             (aset out (+ di 1) (aref bytes (+ si 1)))
             (aset out (+ di 2) (aref bytes (+ si 2)))))
         out))
      ('gray8
       (let ((out (make-string (* n 4) 0)))
         (fillarray out 255)
         (dotimes (i n)
           (let ((g (aref bytes i)) (di (* i 4)))
             (aset out di g)
             (aset out (+ di 1) g)
             (aset out (+ di 2) g)))
         out))
      (_ bytes))))

(defun egfx--rgba-to-ppm (rgba width height)
  "Encode RGBA8 unibyte string into a binary P6 PPM unibyte string."
  (let* ((header (format "P6\n%d %d\n255\n" width height))
         (hlen (length header))
         (n (* width height))
         (out (make-string (+ hlen (* n 3)) 0)))
    (dotimes (i hlen)
      (aset out i (aref header i)))
    (dotimes (i n)
      (let ((si (* i 4))
            (di (+ hlen (* i 3))))
        (aset out di       (aref rgba si))
        (aset out (+ di 1) (aref rgba (+ si 1)))
        (aset out (+ di 2) (aref rgba (+ si 2)))))
    out))

(defun egfx--rgba-to-image (rgba width height &optional frame)
  "Create an in-memory Emacs image spec from RGBA8 bytes with zero disk I/O."
  (let ((f (or frame (selected-frame))))
    (cond
     ((and (image-type-available-p 'tiff)
           (egfx--load-module)
           (fboundp 'egfx--native-encode-tiff))
      (when-let* ((tiff (egfx--native-encode-tiff rgba width height)))
        (create-image tiff 'tiff t :scale 1.0 :ascent 'center)))
     ((image-type-available-p 'pbm)
      (let ((ppm (egfx--rgba-to-ppm rgba width height)))
        (create-image ppm 'pbm t :scale 1.0 :ascent 'center)))
     (t
      (ignore f)
      nil))))

(defun egfx--rgba-to-halfblock (rgba src-w src-h cols rows)
  "Sample RGBA8 buffer into COLS x ROWS true-color `▀' half-block text."
  (let ((out-lines nil)
        (hex egfx--hex-pairs)
        (cols (max 1 cols))
        (rows (max 1 rows)))
    (dotimes (r rows)
      (let ((line (make-string cols ?▀))
            (y0 (min (1- src-h) (/ (* (* 2 r) src-h) (* 2 rows))))
            (y1 (min (1- src-h) (/ (* (1+ (* 2 r)) src-h) (* 2 rows)))))
        (dotimes (c cols)
          (let* ((x (min (1- src-w) (/ (* c src-w) cols)))
                 (o0 (* (+ (* y0 src-w) x) 4))
                 (o1 (* (+ (* y1 src-w) x) 4))
                 (fg (concat "#" (aref hex (aref rgba o0))
                             (aref hex (aref rgba (+ o0 1)))
                             (aref hex (aref rgba (+ o0 2)))))
                 (bg (concat "#" (aref hex (aref rgba o1))
                             (aref hex (aref rgba (+ o1 1)))
                             (aref hex (aref rgba (+ o1 2))))))
            (put-text-property c (1+ c) 'face (list :foreground fg :background bg) line)))
        (push line out-lines)))
    (mapconcat #'identity (nreverse out-lines) "\n")))

(defun egfx--rgba-to-ascii (rgba src-w src-h cols rows)
  "Sample RGBA8 buffer into COLS x ROWS ASCII density characters."
  (let* ((ramp (if (and (stringp egfx--ascii-ramp) (> (length egfx--ascii-ramp) 0))
                   egfx--ascii-ramp
                 " .:-=+*#%@"))
         (last (1- (length ramp)))
         (cols (max 1 cols))
         (rows (max 1 rows))
         (lines nil))
    (dotimes (r rows)
      (let ((line (make-string cols ?\s))
            (y (min (1- src-h) (/ (* r src-h) rows))))
        (dotimes (c cols)
          (let* ((x (min (1- src-w) (/ (* c src-w) cols)))
                 (o (* (+ (* y src-w) x) 4))
                 (lum (/ (+ (* 299 (aref rgba o))
                            (* 587 (aref rgba (+ o 1)))
                            (* 114 (aref rgba (+ o 2))))
                         1000))
                 (idx (/ (+ (* lum last) 127) 255)))
            (aset line c (aref ramp idx))))
        (push line lines)))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun egfx--fallback-target-overlay (surface)
  "Return the overlay used to display fallback content for SURFACE, or nil."
  (let ((anchor (egfx-surface-anchor surface)))
    (cond
     ((and anchor (eq (egfx--anchor-kind anchor) 'overlay)
           (overlayp (egfx--anchor-overlay anchor))
           (overlay-buffer (egfx--anchor-overlay anchor)))
      (egfx--anchor-overlay anchor))
     ((and (overlayp (egfx-surface-fallback-overlay surface))
           (overlay-buffer (egfx-surface-fallback-overlay surface)))
      (egfx-surface-fallback-overlay surface))
     ((and anchor (eq (egfx--anchor-kind anchor) 'region))
      (let ((buf (egfx--anchor-buffer anchor))
            (beg (egfx--anchor-beg anchor))
            (end (egfx--anchor-end anchor)))
        (when (and buf (buffer-live-p buf) (marker-position beg) (marker-position end))
          (let ((ov (make-overlay (marker-position beg) (marker-position end) buf)))
            (setf (egfx-surface-fallback-overlay surface) ov)
            ov))))
     (t nil))))

(defconst egfx--kitty-diacritics
  [#x0305 #x030D #x030E #x0310 #x0312 #x033D #x033E #x033F
   #x0346 #x034A #x034B #x034C #x0350 #x0351 #x0352 #x0357
   #x035B #x0363 #x0364 #x0365 #x0366 #x0367 #x0368 #x0369
   #x036A #x036B #x036C #x036D #x036E #x036F #x0483 #x0484
   #x0485 #x0486 #x0487 #x0592 #x0593 #x0594 #x0595 #x0597
   #x0598 #x0599 #x059C #x059D #x059E #x059F #x05A0 #x05A1
   #x05A8 #x05A9 #x05AB #x05AC #x05AF #x05C4 #x0610 #x0611
   #x0612 #x0613 #x0614 #x0615 #x0616 #x0617 #x0657 #x0658]
  "Official Kitty Graphics Protocol Unicode placeholder row/column diacritics.")

(defun egfx--rgba-to-rgb24 (rgba width height)
  "Strip alpha channel from RGBA8 unibyte string into packed RGB24 bytes."
  (let* ((n (* width height))
         (out (make-string (* n 3) 0)))
    (dotimes (i n)
      (let ((si (* i 4))
            (di (* i 3)))
        (aset out di       (aref rgba si))
        (aset out (+ di 1) (aref rgba (+ si 1)))
        (aset out (+ di 2) (aref rgba (+ si 2)))))
    out))

(defun egfx--kitty-encode-frame (rgba width height cols rows id)
  "Build Kitty Graphics Protocol escape payload and U+10EEEE placeholder grid.
Returns a cons `(ESCAPE-SEQ . PLACEHOLDER-STRING)'."
  (let* ((rgb (egfx--rgba-to-rgb24 rgba width height))
         (b64 (base64-encode-string rgb t))
         (len (length b64))
         (chunk-size 4096)
         (pos 0)
         (parts nil)
         (safe-id (max 1 (min #xFFFFFF (or id 1))))
         (cols (max 1 (min 256 cols)))
         (rows (max 1 (min (length egfx--kitty-diacritics) rows))))
    (while (or (< pos len) (and (= len 0) (null parts)))
      (let* ((end (min len (+ pos chunk-size)))
             (more (if (< end len) 1 0))
             (chunk (substring b64 pos end)))
        (if (= pos 0)
            (push (format "\e_Ga=T,f=24,s=%d,v=%d,c=%d,r=%d,i=%d,U=1,q=2,m=%d;%s\e\\"
                          width height cols rows safe-id more chunk)
                  parts)
          (push (format "\e_Gm=%d;%s\e\\" more chunk) parts))
        (setq pos end)
        (when (= len 0) (setq pos 1))))
    (let* ((fg (format "#%06x" safe-id))
           (d0 (aref egfx--kitty-diacritics 0))
           (lines nil))
      (dotimes (r rows)
        (let* ((dr (aref egfx--kitty-diacritics r))
               (head (string #x10EEEE dr d0 d0))
               (rest (if (> cols 1) (make-string (1- cols) #x10EEEE) ""))
               (line (concat head rest)))
          (put-text-property 0 (length line) 'face (list :foreground fg) line)
          (push line lines)))
      (cons (apply #'concat (nreverse parts))
            (mapconcat #'identity (nreverse lines) "\n")))))

(defun egfx--kitty-delete-image (id)
  "Send Kitty Graphics Protocol delete command for image ID on TTY frames."
  (when (and (integerp id) (> id 0) (not noninteractive) (not (display-graphic-p)))
    (ignore-errors
      (send-string-to-terminal (format "\e_Ga=d,d=i,i=%d,q=2\e\\" id)))))

(defun egfx--fallback-clear-overlay (surface)
  "Clear any fallback display properties applied to SURFACE's anchor."
  (when-let* ((kid (egfx-surface-kitty-id surface)))
    (egfx--kitty-delete-image kid)
    (setf (egfx-surface-kitty-id surface) nil))
  (when-let* ((ov (egfx-surface-fallback-overlay surface)))
    (when (overlayp ov)
      (delete-overlay ov))
    (setf (egfx-surface-fallback-overlay surface) nil))
  (let ((anchor (egfx-surface-anchor surface)))
    (when (and anchor (eq (egfx--anchor-kind anchor) 'overlay)
               (overlayp (egfx--anchor-overlay anchor))
               (overlay-buffer (egfx--anchor-overlay anchor)))
      (overlay-put (egfx--anchor-overlay anchor) 'display nil))))

(defun egfx--fallback-present-rgba (surface rgba width height)
  "Present RGBA8 buffer through SURFACE's active non-GPU backend."
  (let ((backend (egfx-surface-backend surface))
        (ov (egfx--fallback-target-overlay surface))
        (anchor (egfx-surface-anchor surface)))
    (cl-incf (egfx-surface-frames surface))
    (pcase backend
      ('mock
       (push (list :present-pixels width height (length rgba))
             (egfx-surface-mock-log surface))
       t)
      ('emacs-canvas
       (let ((spec (egfx-surface-canvas-spec surface)))
         (unless (and spec
                      (eql (plist-get (cdr spec) :data-width) width)
                      (eql (plist-get (cdr spec) :data-height) height))
           (setq spec (list 'image :type 'canvas
                            :id (make-symbol "egfx-canvas")
                            :data (make-string (* width height 4) 0)
                            :data-width width :data-height height
                            :scale 1.0 :ascent 'center))
           (setf (egfx-surface-canvas-spec surface) spec))
         (when (and (egfx--load-module) (fboundp 'egfx--native-canvas-blit))
           (egfx--native-canvas-blit spec rgba width height))
         (when ov
           (overlay-put ov 'display spec))
         (when (fboundp 'canvas-refresh)
           (ignore-errors (canvas-refresh spec)))
         t))
      ('image
       (when-let* ((img (egfx--rgba-to-image rgba width height)))
         (cond
          ((and anchor (eq (egfx--anchor-kind anchor) 'custom)
                (functionp (egfx--anchor-placeholder-fn anchor)))
           (funcall (egfx--anchor-placeholder-fn anchor) img))
          (ov
           (overlay-put ov 'display img)))
         t))
      ('kitty
       (let* ((cols (or (and anchor (egfx--anchor-columns anchor)) 40))
              (rows (or (and anchor (egfx--anchor-rows anchor)) 16))
              (kid (or (egfx-surface-kitty-id surface)
                       (let ((nid (1+ (mod (or (egfx-surface-id surface) 1) #xFFFFFE))))
                         (setf (egfx-surface-kitty-id surface) nid)
                         nid)))
              (encoded (egfx--kitty-encode-frame rgba width height cols rows kid))
              (seq (car encoded))
              (grid (cdr encoded)))
         (when (and (not noninteractive) (not (display-graphic-p)))
           (ignore-errors (send-string-to-terminal seq)))
         (when ov
           (overlay-put ov 'display grid))
         encoded))
      ('halfblock
       (let* ((cols (or (and anchor (egfx--anchor-columns anchor)) 40))
              (rows (or (and anchor (egfx--anchor-rows anchor)) 16))
              (txt (egfx--rgba-to-halfblock rgba width height cols rows)))
         (when ov
           (overlay-put ov 'display txt))
         txt))
      ('ascii
       (let* ((cols (or (and anchor (egfx--anchor-columns anchor)) 40))
              (rows (or (and anchor (egfx--anchor-rows anchor)) 16))
              (txt (egfx--rgba-to-ascii rgba width height cols rows)))
         (when ov
           (overlay-put ov 'display txt))
         txt))
      (_ nil))))

(provide 'egfx-fallback)
;;; egfx-fallback.el ends here
