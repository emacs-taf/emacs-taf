;;; egfx-core.el --- Internal L0 state, native module loader and capabilities -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal L0 foundation for `egfx': dynamic module loading, capability
;; probing, input policy mapping, color parsing, and internal surface state.
;; Upper-layer applications never interact with this module directly; they use
;; the pure-Elisp `egfx-canvas' API exported by `egfx.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function egfx--native-version "egfx-core" ())
(declare-function egfx--native-gpu-available-p "egfx-core" ())
(declare-function egfx--native-container-available-p "egfx-core" ())
(declare-function egfx--native-platform-info "egfx-core" ())
(declare-function egfx--native-abi-handle "egfx-core" ())
(declare-function egfx--native-providers "egfx-core" ())
(declare-function egfx--native-set-event-channel "egfx-core" (pipe-process))
(declare-function egfx--native-surface-create "egfx-core"
                  (provider &optional transparent opacity corner z-index
                            pointer-mode keyboard-mode pacing fps
                            bg-r bg-g bg-b bg-a init-args))
(declare-function egfx--native-surface-configure "egfx-core"
                  (handle window-id title outer-x outer-y content-w content-h is-child
                          x y w h clip-x clip-y clip-w clip-h visible
                          &optional transparent opacity corner z-index
                          pointer-mode keyboard-mode pacing fps
                          bg-r bg-g bg-b bg-a holes))
(declare-function egfx--native-surface-set-provider "egfx-core"
                  (handle provider &optional init-args))
(declare-function egfx--native-surface-call "egfx-core"
                  (handle method &rest args))
(declare-function egfx--native-surface-invalidate "egfx-core" (handle))
(declare-function egfx--native-surface-poll-events "egfx-core" (handle))
(declare-function egfx--native-surface-grab-rgba "egfx-core" (handle width height))
(declare-function egfx--native-surface-snapshot-tiff "egfx-core" (handle width height))
(declare-function egfx--native-surface-frame-count "egfx-core" (handle))
(declare-function egfx--native-surface-destroy "egfx-core" (handle))
(declare-function egfx--native-canvas-blit "egfx-core" (canvas rgba width height))
(declare-function egfx--native-encode-tiff "egfx-core" (rgba width height))

(define-error 'egfx-error "EGFX error")

(defgroup egfx nil
  "Pure-Elisp hardware-accelerated canvas and graphics engine for Emacs."
  :group 'multimedia
  :prefix "egfx-")

(defcustom egfx-default-backend 'auto
  "Default rendering backend for newly created `egfx' canvases.
Supported symbols are `auto', `native-gpu', `native-container',
`emacs-canvas', `image', `kitty', `halfblock', `ascii', and `mock'."
  :type '(choice (const auto) (const native-gpu) (const native-container)
                 (const emacs-canvas) (const image) (const kitty)
                 (const halfblock) (const ascii) (const mock))
  :group 'egfx)

(defcustom egfx-occlusion-strategy 'auto
  "Default occlusion handling policy when floating panels overlap a canvas.
`auto' punches real-time holes for floating child frames and falls back to
in-memory snapshots for full occlusion.  `mask', `snapshot', and `hide'
force a single strategy."
  :type '(choice (const auto) (const mask) (const snapshot) (const hide))
  :group 'egfx)

(defvar egfx-occlusion-detectors nil
  "Hook functions queried to detect floating UI occluding a native canvas.
Each function receives `(SURFACE FRAME)' and returns nil, t (fully occluded),
or a list of `(X Y W H)' frame-relative logical pixel rectangles.")

(defvar egfx--default-fallback '(emacs-canvas image kitty halfblock ascii)
  "Ordered internal fallback backends tried when GPU acceleration is unavailable.")

(defvar egfx--event-poll-interval 0.016
  "Internal fallback polling interval when OS pipe wakeup is unavailable.")

(defvar egfx--ascii-ramp " .:-=+*#%@"
  "Luminance ramp from dark to light used by the `ascii' fallback backend.")

(defvar egfx--native-module-file nil
  "Explicit path to the compiled `egfx-core' dynamic module, or nil to auto-detect.")

(defconst egfx--native-abi-version "3"
  "Native ABI directory version for cached prebuilt `egfx-core' binaries.")

(defvar egfx--loaded-module-file nil
  "Loaded path of the `egfx-core' dynamic module, or nil.")

(defvar egfx--module-failed nil
  "Cons of (FILE . MTIME) when loading that module file previously failed.")

(defvar egfx--surfaces nil
  "List of currently live internal `egfx-surface' instances.")

(defvar egfx--canvases nil
  "List of currently live `egfx-canvas' instances.")

(defvar egfx--id-counter 0
  "Monotonic counter for unique surface identifiers.")

(cl-defstruct (egfx-surface (:constructor egfx--surface-make))
  "Internal low-level graphics surface managed behind `egfx-canvas'."
  id
  live-p
  requested-backend
  backend
  provider
  provider-args
  provider-state
  fallback
  native-handle
  anchor
  width
  height
  scale
  transparent
  opacity
  corner-radius
  background
  z-index
  pointer-mode
  keyboard-mode
  input-mode
  pacing
  fps
  occlusion-mode
  multi-window
  on-event
  on-resize
  on-error
  on-destroy
  owner-canvas
  visible
  occluded-p
  occlusion-holes
  occlusion-image
  last-geometry
  last-pixels
  last-pixels-w
  last-pixels-h
  last-pixels-format
  canvas-spec
  fallback-overlay
  owned-overlay
  mirror-overlays
  mirror-last-time
  kitty-id
  frames
  mock-log)

(defun egfx--surface-prop (surface key &optional default)
  "Read internal state KEY on SURFACE, returning DEFAULT if unset."
  (let ((tbl (egfx-surface-provider-state surface)))
    (if (hash-table-p tbl)
        (gethash key tbl default)
      default)))

(defun egfx--surface-set-prop (surface key value)
  "Store internal state KEY to VALUE on SURFACE and return VALUE."
  (let ((tbl (egfx-surface-provider-state surface)))
    (unless (hash-table-p tbl)
      (setq tbl (make-hash-table :test #'eq))
      (setf (egfx-surface-provider-state surface) tbl))
    (puthash key value tbl)))

(defun egfx--module-extension ()
  "Return the platform shared-library extension for Emacs dynamic modules."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun egfx--cache-module-path ()
  "Return the user-cache path for a prebuilt `egfx-core' dynamic module."
  (let ((cache-root
         (or (and (boundp 'etaf-install-native-directory)
                  (symbol-value 'etaf-install-native-directory))
             (expand-file-name
              "emacs-taf/native"
              (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                    (and xdg (not (string-empty-p xdg)) xdg))
                  (expand-file-name "~/.cache"))))))
    (expand-file-name
     (format "egfx-core.%s" (egfx--module-extension))
     (expand-file-name (concat "egfx/" egfx--native-abi-version) cache-root))))

(defun egfx--discover-module-path ()
  "Locate the compiled `egfx-core' dynamic module on disk, or return nil."
  (let* ((root (or (let ((lib (ignore-errors (locate-library "egfx"))))
                     (and lib (not (string-suffix-p ".eln" lib))
                          (file-name-directory lib)))
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        (expand-file-name ".." (file-name-directory load-file-name)))))
         (ext (egfx--module-extension))
         (candidates
          (delq nil
                (list egfx--native-module-file
                      (and root (expand-file-name (format "native/egfx-core.%s" ext) root))
                      (egfx--cache-module-path)))))
    (cl-find-if #'file-exists-p candidates)))

(defun egfx--load-module ()
  "Load the optional `egfx-core' native dynamic module once, returning path or nil."
  (cond
   (egfx--loaded-module-file egfx--loaded-module-file)
   ((fboundp 'egfx--native-version)
    (setq egfx--loaded-module-file (or (egfx--discover-module-path) t)))
   (t
    (when-let* ((file (egfx--discover-module-path))
                (attrs (file-attributes file))
                (mtime (file-attribute-modification-time attrs))
                ((fboundp 'module-load))
                ((not (and (consp egfx--module-failed)
                           (equal (car egfx--module-failed) file)
                           (equal (cdr egfx--module-failed) mtime)))))
      (if (condition-case nil
              (progn (module-load file) t)
            (error nil))
          (setq egfx--module-failed nil
                egfx--loaded-module-file file)
        (setq egfx--module-failed (cons file mtime))
        nil)))))

(defun egfx--native-gpu-ready-p (&optional frame)
  "Return non-nil when hardware GPU rendering is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx--load-module)
         (fboundp 'egfx--native-gpu-available-p)
         (egfx--native-gpu-available-p)
         t)))

(defun egfx--native-container-ready-p (&optional frame)
  "Return non-nil when pure OS native child-view hosting is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx--load-module)
         (fboundp 'egfx--native-container-available-p)
         (egfx--native-container-available-p)
         t)))

(defun egfx--native-backend-p (backend)
  "Return non-nil when BACKEND is hosted by the `egfx-core' native module."
  (memq backend '(native-gpu native-container)))

(defun egfx--emacs-canvas-ready-p (&optional frame)
  "Return non-nil when Emacs 32 native `:type canvas' images are usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (image-type-available-p 'canvas)
         (fboundp 'canvas-refresh)
         t)))

(defun egfx--image-ready-p (&optional frame)
  "Return non-nil when Emacs image display is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (display-graphic-p f)
         (or (image-type-available-p 'tiff)
             (image-type-available-p 'pbm))
         t)))

(defun egfx--kitty-ready-p (&optional frame)
  "Return non-nil when Kitty terminal graphics look available on FRAME."
  (let* ((f (or frame (selected-frame)))
         (prog (downcase (or (getenv "TERM_PROGRAM") "")))
         (ver (or (getenv "TERM_PROGRAM_VERSION") "")))
    (and (not (display-graphic-p f))
         (or (getenv "KITTY_WINDOW_ID")
             (member prog '("wezterm" "ghostty" "kitty"))
             (and (string= prog "iterm.app")
                  (string-match "\\`\\([0-9]+\\)\\.\\([0-9]+\\)" ver)
                  (let ((maj (string-to-number (match-string 1 ver)))
                        (min (string-to-number (match-string 2 ver))))
                    (or (> maj 3) (and (= maj 3) (>= min 6))))))
         t)))

(defvar egfx--color-cache (make-hash-table :test 'equal :size 128)
  "Cache mapping normalized color keys to immutable `(R G B A)' float lists.")

(defvar egfx--color-u32-cache (make-hash-table :test 'equal :size 128)
  "Cache mapping color strings to packed little-endian RGBA8 `u32' integers.")

(defun egfx--rgba-list-to-u32 (rgba &optional opacity)
  "Pack `(R G B A)' 0..1 float list RGBA (scaled by OPACITY) into RGBA8 `u32'."
  (if (null rgba)
      0
    (let* ((op (if opacity (float opacity) 1.0))
           (r (min 255 (max 0 (round (* 255.0 (nth 0 rgba))))))
           (g (min 255 (max 0 (round (* 255.0 (nth 1 rgba))))))
           (b (min 255 (max 0 (round (* 255.0 (nth 2 rgba))))))
           (a (min 255 (max 0 (round (* 255.0 (* (nth 3 rgba) op)))))))
      (logior r (ash g 8) (ash b 16) (ash a 24)))))

(defun egfx--parse-color-u32 (color &optional opacity)
  "Parse COLOR into packed RGBA8 `u32' (`R | G<<8 | B<<16 | A<<24') with OPACITY."
  (if (and (stringp color) (or (null opacity) (= opacity 1.0)))
      (or (gethash color egfx--color-u32-cache)
          (let ((packed (egfx--rgba-list-to-u32
                         (egfx--parse-color-rgba color 1.0) 1.0)))
            (when (> (hash-table-count egfx--color-u32-cache) 1024)
              (clrhash egfx--color-u32-cache))
            (puthash color packed egfx--color-u32-cache)))
    (let* ((op (if opacity (float opacity) 1.0))
           (base
            (cond
             ((null color) 0)
             ((stringp color)
              (or (gethash color egfx--color-u32-cache)
                  (let ((packed (egfx--rgba-list-to-u32
                                 (egfx--parse-color-rgba color 1.0) 1.0)))
                    (when (> (hash-table-count egfx--color-u32-cache) 1024)
                      (clrhash egfx--color-u32-cache))
                    (puthash color packed egfx--color-u32-cache))))
             (t
              (egfx--rgba-list-to-u32 (egfx--parse-color-rgba color 1.0) 1.0)))))
      (if (= op 1.0)
          base
        (let ((a (min 255 (max 0 (round (* (float (logand (ash base -24) #xff)) op))))))
          (logior (logand base #xffffff) (ash a 24)))))))

(defsubst egfx--write-u32 (buf pos v)
  "Write 32-bit integer V in little-endian order into unibyte BUF at POS."
  (let ((n (logand (truncate v) #xffffffff)))
    (aset buf pos (logand n #xff))
    (aset buf (+ pos 1) (logand (ash n -8) #xff))
    (aset buf (+ pos 2) (logand (ash n -16) #xff))
    (aset buf (+ pos 3) (logand (ash n -24) #xff))))

(defsubst egfx--to-utf8-str (raw)
  "Return RAW as a multibyte string without copying when already multibyte."
  (cond
   ((null raw) "")
   ((stringp raw) (if (multibyte-string-p raw) raw (string-to-multibyte raw)))
   (t (string-to-multibyte (format "%s" raw)))))

(defun egfx--parse-color-rgba (color &optional alpha-default)
  "Parse COLOR (hex string or Emacs color name) to `(R G B A)' floats in 0..1."
  (let ((a (float (or alpha-default 1.0))))
    (cond
     ((stringp color)
      (let* ((key (if (= a 1.0) color (cons color a)))
             (cached (gethash key egfx--color-cache)))
        (or cached
            (let ((res
                   (cond
                    ((string-match
                      "\\`#\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)\\([0-9a-fA-F]\\{2\\}\\)?\\'"
                      color)
                     (list (/ (string-to-number (match-string 1 color) 16) 255.0)
                           (/ (string-to-number (match-string 2 color) 16) 255.0)
                           (/ (string-to-number (match-string 3 color) 16) 255.0)
                           (if (match-string 4 color)
                               (/ (string-to-number (match-string 4 color) 16) 255.0)
                             a)))
                    ((string-match
                      "\\`#\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\'"
                      color)
                     (list (/ (string-to-number (match-string 1 color) 16) 15.0)
                           (/ (string-to-number (match-string 2 color) 16) 15.0)
                           (/ (string-to-number (match-string 3 color) 16) 15.0)
                           a))
                    ((fboundp 'color-name-to-rgb)
                     (if-let* ((rgb (ignore-errors (color-name-to-rgb color))))
                         (list (float (nth 0 rgb)) (float (nth 1 rgb))
                               (float (nth 2 rgb)) a)
                       (list 0.0 0.0 0.0 a)))
                    (t (list 0.0 0.0 0.0 a)))))
              (when (> (hash-table-count egfx--color-cache) 1024)
                (clrhash egfx--color-cache))
              (puthash key res egfx--color-cache)))))
     ((and (listp color) (= (length color) 4) (cl-every #'numberp color))
      (mapcar #'float color))
     ((null color)
      '(0.0 0.0 0.0 0.0))
     (t
      (list 0.0 0.0 0.0 a)))))

(defun egfx--rgba-to-hex (rgba)
  "Format `(R G B A)' floats in 0..1 into an `#RRGGBBAA' hex string."
  (format "#%02x%02x%02x%02x"
          (min 255 (max 0 (round (* 255.0 (nth 0 rgba)))))
          (min 255 (max 0 (round (* 255.0 (nth 1 rgba)))))
          (min 255 (max 0 (round (* 255.0 (nth 2 rgba)))))
          (min 255 (max 0 (round (* 255.0 (nth 3 rgba)))))))

(defun egfx--format-code (format)
  "Map pixel FORMAT symbol to internal C integer."
  (pcase format
    ('rgba8 1)
    ('bgra8 2)
    ('rgb24 3)
    ('gray8 4)
    (_ (user-error "Unsupported egfx pixel format: %S" format))))

(defun egfx--pointer-mode-code (mode)
  "Map pointer policy MODE to internal C integer."
  (pcase mode
    ('pass-through 0)
    ('hover 1)
    ('capture 2)
    (_ (user-error "Unsupported egfx pointer mode: %S" mode))))

(defun egfx--keyboard-mode-code (mode)
  "Map keyboard policy MODE to internal C integer."
  (pcase mode
    ('emacs 0)
    ('raw 1)
    (_ (user-error "Unsupported egfx keyboard mode: %S" mode))))

(defun egfx--derive-input-mode (pointer keyboard)
  "Derive summary input mode symbol from POINTER and KEYBOARD."
  (cond
   ((eq keyboard 'raw) 'game)
   ((eq pointer 'capture) 'capture)
   ((eq pointer 'hover) 'hybrid)
   (t 'pass-through)))

(defun egfx--resolve-input-modes (pointer keyboard input-mode)
  "Resolve `(POINTER KEYBOARD INPUT-MODE)' from explicit flags and shorthand."
  (let* ((preset
          (pcase input-mode
            ('nil nil)
            ('pass-through '(pass-through . emacs))
            ('hybrid '(hover . emacs))
            ('capture '(capture . emacs))
            ('game '(capture . raw))
            (_ (user-error "Unsupported egfx input mode: %S" input-mode))))
         (pm (or pointer (car preset) 'pass-through))
         (km (or keyboard (cdr preset) 'emacs)))
    (egfx--pointer-mode-code pm)
    (egfx--keyboard-mode-code km)
    (list pm km (or input-mode (egfx--derive-input-mode pm km)))))

(defun egfx--pacing-code (pacing)
  "Map internal PACING symbol to C integer."
  (pcase pacing
    ('on-demand 0)
    ('vsync 1)
    ('manual 2)
    (_ (user-error "Unsupported egfx pacing mode: %S" pacing))))

(defun egfx-available-p (&optional backend frame)
  "Return non-nil when BACKEND is available on FRAME.
When BACKEND is nil or `auto', return non-nil if any graphical or fallback
backend is usable.  Recognized values: `gpu' (or `native-gpu'),
`native-container', `metal', `d3d11', `vulkan', `emacs-canvas', `image',
`kitty', `halfblock', `ascii', and `mock'."
  (let ((f (or frame (selected-frame))))
    (pcase backend
      ((or 'nil 'auto) t)
      ((or 'gpu 'native-gpu) (egfx--native-gpu-ready-p f))
      ('native-container (egfx--native-container-ready-p f))
      ((or 'metal 'd3d11 'vulkan)
       (and (egfx--native-gpu-ready-p f)
            (fboundp 'egfx--native-platform-info)
            (eq (plist-get (egfx--native-platform-info) :gpu-api) backend)))
      ('emacs-canvas (egfx--emacs-canvas-ready-p f))
      ('image (egfx--image-ready-p f))
      ('kitty (egfx--kitty-ready-p f))
      ((or 'halfblock 'ascii 'mock) t)
      (_ nil))))

(defun egfx-capabilities (&optional frame)
  "Return a detached capability plist describing `egfx' on FRAME."
  (let* ((f (or frame (selected-frame)))
         (mod-loaded (and (egfx--load-module) t))
         (pinfo (and mod-loaded (fboundp 'egfx--native-platform-info)
                     (egfx--native-platform-info)))
         (gpu-ok (egfx--native-gpu-ready-p f))
         (container-ok (egfx--native-container-ready-p f))
         (canvas-ok (egfx--emacs-canvas-ready-p f))
         (img-ok (egfx--image-ready-p f))
         (kitty-ok (egfx--kitty-ready-p f))
         (backends (delq nil
                         (list (and gpu-ok 'native-gpu)
                               (and container-ok 'native-container)
                               (and canvas-ok 'emacs-canvas)
                               (and img-ok 'image)
                               (and kitty-ok 'kitty)
                               'halfblock
                               'ascii
                               'mock)))
         (scale (or (ignore-errors (frame-scale-factor f)) 1.0))
         (renderers (and mod-loaded (fboundp 'egfx--native-providers)
                         (egfx--native-providers))))
    (list :platform (or (plist-get pinfo :platform) system-type)
          :display (or (plist-get pinfo :display)
                       (if (display-graphic-p f) (window-system f) 'tty))
          :gpu (and gpu-ok t)
          :gpu-api (and gpu-ok (plist-get pinfo :gpu-api))
          :native-container (and container-ok t)
          :native-module-loaded mod-loaded
          :native-module-path (and (stringp egfx--loaded-module-file)
                                   egfx--loaded-module-file)
          :pipe-events (and mod-loaded
                            (fboundp 'make-pipe-process)
                            (fboundp 'egfx--native-set-event-channel)
                            t)
          :backends backends
          :transparent (and gpu-ok (plist-get pinfo :transparent) t)
          :region-mask (and gpu-ok (plist-get pinfo :region-mask) t)
          :gestures (and gpu-ok (plist-get pinfo :gestures) t)
          :capture-keys (and gpu-ok (plist-get pinfo :capture-keys) t)
          :emacs-canvas canvas-ok
          :scale-factor (float scale)
          :native-renderers renderers)))

(defun egfx-register-native-module (init-fn)
  "Register a sibling native rendering module with `egfx' via INIT-FN.
Loads the internal `egfx-core' module if needed and invokes INIT-FN with
`egfx''s opaque native registration handle.  Return non-nil on success."
  (unless (functionp init-fn)
    (user-error "Expected a registration function: %S" init-fn))
  (when (and (egfx--load-module) (fboundp 'egfx--native-abi-handle))
    (when-let* ((handle (egfx--native-abi-handle)))
      (and (funcall init-fn handle) t))))

(defun egfx-doctor ()
  "Display an interactive diagnostic report for `egfx' capabilities."
  (interactive)
  (let* ((caps (egfx-capabilities))
         (lines
          (list
           "egfx Capability Doctor"
           "======================"
           (format "Emacs version:      %s" emacs-version)
           (format "Platform / Display: %s / %s"
                   (plist-get caps :platform) (plist-get caps :display))
           (format "Hardware GPU:       %s%s"
                   (if (plist-get caps :gpu) "ready" "fallback only")
                   (if-let* ((api (plist-get caps :gpu-api)))
                       (format " (%s)" api)
                     ""))
           (format "Native container:   %s"
                   (if (plist-get caps :native-container) "ready" "unavailable"))
           (format "Event delivery:     %s"
                   (if (plist-get caps :pipe-events) "<1ms OS pipe" "timer fallback"))
           (format "Available backends: %S" (plist-get caps :backends))
           (format "Emacs 32 canvas:    %s" (if (plist-get caps :emacs-canvas) "yes" "no"))
           (format "Transparent / Mask: %s / %s"
                   (if (plist-get caps :transparent) "yes" "no")
                   (if (plist-get caps :region-mask) "yes" "no"))
           (format "Gestures / Keys:    %s / %s"
                   (if (plist-get caps :gestures) "yes" "no")
                   (if (plist-get caps :capture-keys) "yes" "no"))
           (format "Scale factor:       %gx" (plist-get caps :scale-factor))
           (format "Live canvases:      %d" (length egfx--canvases)))))
    (when (called-interactively-p 'any)
      (if noninteractive
          (princ (concat (mapconcat #'identity lines "\n") "\n"))
        (with-current-buffer (get-buffer-create "*egfx-doctor*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n"))
          (special-mode)
          (goto-char (point-min))
          (display-buffer (current-buffer)))))
    caps))

(provide 'egfx-core)
;;; egfx-core.el ends here
