;;; egfx.el --- Pure-Elisp hardware-accelerated canvas and graphics engine for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.0
;; URL: https://github.com/emacs-taf/egfx
;; Keywords: multimedia, graphics, gpu, tools
;; Package-Requires: ((emacs "29.1"))

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Pure-Elisp hardware-accelerated graphics canvas for GNU Emacs 29.1+.
;;
;; Upper-layer packages and users program exclusively in Emacs Lisp:
;; - Create a canvas inline at point, inside a window, overlay, or frame with
;;   `egfx-canvas' (with automatic GPU acceleration, platform-native UTF-8/CJK
;;   typography, rounded GPU images, floating-panel occlusion hole-punching,
;;   and graceful software/terminal fallbacks).
;; - Build interactive diagrams, graphs, dashboards, and visualizers with
;;   retained items (`egfx-add'), auto-routing connectors (`egfx-connect'),
;;   built-in `:draggable' / `:hover-style' / `:focus-style', built-in `:pan'
;;   and `:zoom', Emacs-first keyboard focus (`egfx-focus-next'), declarative
;;   batch drawing (`egfx-draw'), and automatic 0%-idle to 60 FPS animations
;;   (`egfx-animate' and `egfx-on-frame').
;; - All native C/GPU/compositor plumbing stays completely encapsulated inside
;;   `egfx'.
;;
;; Public API
;;
;; Load this package with (require 'egfx) after adding the repository
;; root to `load-path'.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.
;;
;; --- Configuration, Capabilities & Errors ---
;;
;; Error: egfx-error
;; Root error signaled when an `egfx' rendering operation fails.
;;
;; Variable: egfx-default-backend
;; Default rendering backend for newly created `egfx' canvases.
;;
;; Variable: egfx-occlusion-strategy
;; Default occlusion handling policy when floating panels overlap a canvas.
;;
;; Hook: egfx-occlusion-detectors
;; Functions `(SURFACE FRAME)' returning nil, t, or `(X Y W H)' hole rects.
;;
;; Function: egfx-available-p (&optional backend frame)
;; Return non-nil when BACKEND is available on FRAME.
;;;###autoload (autoload 'egfx-available-p "egfx" nil nil)
;;
;; Function: egfx-capabilities (&optional frame)
;; Return a detached capability plist describing `egfx' on FRAME.
;;;###autoload (autoload 'egfx-capabilities "egfx" nil nil)
;;
;; Function: egfx-doctor ()
;; Display an interactive diagnostic report for `egfx' capabilities.
;;;###autoload (autoload 'egfx-doctor "egfx" nil t)
;;
;; Function: egfx-register-native-module (init-fn)
;; Register a sibling native rendering module with `egfx' via INIT-FN.
;;;###autoload (autoload 'egfx-register-native-module "egfx" nil nil)
;;
;; --- Canvas Lifecycle ---
;;
;; Function: egfx-canvas (&key (in 'point) (columns 64) (rows 20) (width nil) (height nil) (margins '(0 0 0 0)) (x 0) (y 0) (background "#0f172a") (corner-radius 0) (opacity 1.0) (transparent nil) (z-index 0) (pan nil) (zoom nil) (min-zoom 0.25) (max-zoom 4.0) (key-mode 'emacs) (occlusion nil) (multi-window 'mirror) (fallback nil) (backend nil) (on-click nil) (on-double-click nil) (on-hover nil) (on-drag nil) (on-wheel nil) (on-resize nil) (on-key nil) (on-focus-change nil) (on-native-event nil) (native-renderer nil) (native-args nil))
;; Create, mount, and return a pure-Elisp interactive `egfx-canvas'.
;;;###autoload (autoload 'egfx-canvas "egfx" nil nil)

;; Function: egfx-native-call (canvas method &rest args)
;; Invoke a custom native renderer command METHOD with ARGS on live CANVAS.
;;;###autoload (autoload 'egfx-native-call "egfx" nil nil)
;;
;; Function: egfx-live-p (canvas)
;; Return non-nil when CANVAS is a live `egfx-canvas'.
;;;###autoload (autoload 'egfx-live-p "egfx" nil nil)
;;
;; Function: egfx-close (canvas)
;; Close CANVAS idempotently, stopping animations and releasing all resources.
;;;###autoload (autoload 'egfx-close "egfx" nil nil)
;;
;; Function: egfx-canvas-size (canvas)
;; Return `(WIDTH . HEIGHT)' in logical pixels for CANVAS, or nil if unknown.
;;;###autoload (autoload 'egfx-canvas-size "egfx" nil nil)
;;
;; Function: egfx-canvas-info (canvas)
;; Return a detached status plist describing CANVAS.
;;;###autoload (autoload 'egfx-canvas-info "egfx" nil nil)
;;
;; Function: egfx-configure (canvas &rest options)
;; Update presentation or interaction OPTIONS on live CANVAS.
;;;###autoload (autoload 'egfx-configure "egfx" nil nil)
;;
;; Function: egfx-refresh (&optional target)
;; Synchronize geometry and floating-panel occlusion holes for TARGET.
;;;###autoload (autoload 'egfx-refresh "egfx" nil nil)
;;
;; Macro: egfx-with-canvas (binding &rest body)
;; Bind an `egfx-canvas' created from BINDING, run BODY, then close it.
;;
;; --- Retained Graphics, Connectors & Declarative Draw ---
;;
;; Function: egfx-add (canvas id type &rest props)
;; Insert or replace named item ID of TYPE with PROPS in CANVAS.
;;;###autoload (autoload 'egfx-add "egfx" nil nil)
;;
;; Function: egfx-connect (canvas id from-id to-id &rest props)
;; Connect items FROM-ID and TO-ID with a live-routing connector ID in CANVAS.
;;;###autoload (autoload 'egfx-connect "egfx" nil nil)
;;
;; Function: egfx-update (canvas id &rest props)
;; Update PROPS on existing item ID in CANVAS, then flush if unbatched.
;;;###autoload (autoload 'egfx-update "egfx" nil nil)
;;
;; Function: egfx-remove (canvas id)
;; Remove item or connector ID from CANVAS.
;;;###autoload (autoload 'egfx-remove "egfx" nil nil)
;;
;; Function: egfx-get (canvas id)
;; Return a detached copy of item ID's property plist in CANVAS, or nil.
;;;###autoload (autoload 'egfx-get "egfx" nil nil)
;;
;; Function: egfx-clear (canvas)
;; Remove all items, connectors, and active animations from CANVAS.
;;;###autoload (autoload 'egfx-clear "egfx" nil nil)
;;
;; Macro: egfx-batch (canvas &rest body)
;; Execute BODY coalescing all CANVAS mutations into a single GPU commit.
;;
;; Function: egfx-draw (canvas items)
;; Draw declarative 2D vector, image, and text ITEMS directly on CANVAS.
;;;###autoload (autoload 'egfx-draw "egfx" nil nil)
;;
;; --- Camera, Hit-Testing & Emacs Logical Focus ---
;;
;; Function: egfx-camera (canvas &key x y zoom center-on)
;; Query or update CANVAS's camera origin (X, Y) and ZOOM.
;;;###autoload (autoload 'egfx-camera "egfx" nil nil)
;;
;; Function: egfx-hit-test (canvas sx sy)
;; Return list of interactive item IDs under canvas-local (SX, SY), topmost first.
;;;###autoload (autoload 'egfx-hit-test "egfx" nil nil)
;;
;; Function: egfx-focus (canvas id)
;; Set Emacs logical focus in CANVAS to item ID (or nil).
;;;###autoload (autoload 'egfx-focus "egfx" nil nil)
;;
;; Function: egfx-focused (canvas)
;; Return the currently focused item ID in CANVAS, or nil.
;;;###autoload (autoload 'egfx-focused "egfx" nil nil)
;;
;; Function: egfx-focus-next (canvas &optional backward)
;; Cycle Emacs logical focus to the next (or previous if BACKWARD) item.
;;;###autoload (autoload 'egfx-focus-next "egfx" nil nil)
;;
;; --- Pure-Elisp Animation & Frame Loop ---
;;
;; Function: egfx-animate (canvas id &rest props)
;; Smoothly animate item ID's properties in CANVAS at 60 FPS.
;;;###autoload (autoload 'egfx-animate "egfx" nil nil)
;;
;; Function: egfx-on-frame (canvas fn &optional fps)
;; Run FN every frame on CANVAS at target FPS (default 60).
;;;###autoload (autoload 'egfx-on-frame "egfx" nil nil)
;;
;; --- Direct Pixels & Snapshots ---
;;
;; Function: egfx-present-pixels (canvas bytes width height &key (format 'rgba8) stride file)
;; Present raw pixel BYTES (or direct-read FILE) of WIDTH x HEIGHT and FORMAT on live CANVAS.
;;;###autoload (autoload 'egfx-present-pixels "egfx" nil nil)
;;
;; Function: egfx-snapshot (canvas &key width height (format 'image))
;; Capture the current rendered picture of live CANVAS without disk I/O.
;;;###autoload (autoload 'egfx-snapshot "egfx" nil nil)
;;
;; --- Native Retained Scene, Text Metrics & Cursor ---
;;
;; Function: egfx-measure-text (text &key (size 13.0) font weight italic)
;; Measure UTF-8 TEXT using the native GPU font engine and return metrics plist.
;;;###autoload (autoload 'egfx-measure-text "egfx" nil nil)
;;
;; Function: egfx-set-cursor (canvas cursor)
;; Set the native OS pointer CURSOR shape on live CANVAS.
;;;###autoload (autoload 'egfx-set-cursor "egfx" nil nil)
;;
;; Function: egfx-scene-apply (canvas ops)
;; Apply incremental delta OPS to CANVAS's native retained GPU scene in one call.
;;;###autoload (autoload 'egfx-scene-apply "egfx" nil nil)
;;
;; Function: egfx-scene-stats (canvas)
;; Return retained scene counters `(:items N :groups G :gen K)' for CANVAS.
;;;###autoload (autoload 'egfx-scene-stats "egfx" nil nil)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx.el" dir))
                                (file-exists-p (expand-file-name "egfx.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

;; Internal L0/L1 core
(require 'egfx-core)
(require 'egfx-anchor)
(require 'egfx-fallback)
(require 'egfx-occlusion)
(require 'egfx-input)
(require 'egfx-sync)
(require 'egfx-surface)
(require 'egfx-2d)

;; Public pure-Elisp canvas & retained scene API
(require 'egfx-canvas)
(require 'egfx-scene)

(provide 'egfx)
;;; egfx.el ends here
