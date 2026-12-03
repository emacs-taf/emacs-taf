;;; etaf-browser-backend.el --- Native WebView module loader and egfx container bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal native bridge for `etaf-browser'.  Loads the optional
;; `etaf-browser-webview' dynamic module once, registers its GPU-less
;; `"etaf-webview"' native container provider with `egfx', and provides thin
;; Elisp wrappers around `egfx-native-call' and async JavaScript callbacks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(declare-function etaf-browser--native-available-p "etaf-browser-webview" ())
(declare-function etaf-browser--native-engine "etaf-browser-webview" ())
(declare-function etaf-browser--native-register-egfx "etaf-browser-webview" (abi-handle))

(defvar etaf-browser--native-module-file nil
  "Explicit path to the compiled `etaf-browser-webview' dynamic module, or nil.")

(defvar etaf-browser--loaded-module-file nil
  "Loaded path of the `etaf-browser-webview' dynamic module, or nil.")

(defvar etaf-browser--module-failed nil
  "Cons `(FILE . MTIME)' recording a previously failed module load attempt.")

(defvar etaf-browser--egfx-registered nil
  "Non-nil once the `etaf-webview' provider has been registered with `egfx'.")

(defconst etaf-browser--native-abi-version "1"
  "Cache ABI directory version for prebuilt `etaf-browser-webview' binaries.")

(defun etaf-browser--module-extension ()
  "Return the platform shared-library extension for Emacs dynamic modules."
  (pcase system-type
    ('darwin "dylib")
    ('windows-nt "dll")
    (_ "so")))

(defun etaf-browser--cache-module-path ()
  "Return the user-cache path for a prebuilt `etaf-browser-webview' module."
  (let ((cache-root
         (or (and (boundp 'etaf-install-native-directory)
                  (symbol-value 'etaf-install-native-directory))
             (expand-file-name
              "emacs-taf/native"
              (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                    (and xdg (not (string-empty-p xdg)) xdg))
                  (expand-file-name "~/.cache"))))))
    (expand-file-name
     (format "etaf-browser-webview.%s" (etaf-browser--module-extension))
     (expand-file-name (concat "etaf-browser/" etaf-browser--native-abi-version)
                       cache-root))))

(defun etaf-browser--package-root ()
  "Return the root directory of `etaf-browser', or nil."
  (or (let ((lib (ignore-errors (locate-library "etaf-browser"))))
        (and lib (not (string-suffix-p ".eln" lib))
             (file-name-directory lib)))
      (and load-file-name
           (not (string-suffix-p ".eln" load-file-name))
           (expand-file-name ".." (file-name-directory load-file-name)))))

(defun etaf-browser--discover-module-path ()
  "Locate the compiled `etaf-browser-webview' dynamic module on disk, or nil."
  (let* ((root (etaf-browser--package-root))
         (ext (etaf-browser--module-extension))
         (candidates
          (delq nil
                (list etaf-browser--native-module-file
                      (and root
                           (expand-file-name
                            (format "native/etaf-browser-webview.%s" ext) root))
                      (etaf-browser--cache-module-path)))))
    (cl-find-if #'file-exists-p candidates)))

(defun etaf-browser--load-module ()
  "Load `etaf-browser-webview' once and register it with `egfx'.
Return the loaded module path (or t) on success, or nil on failure."
  (let ((loaded
         (cond
          (etaf-browser--loaded-module-file etaf-browser--loaded-module-file)
          ((fboundp 'etaf-browser--native-available-p)
           (setq etaf-browser--loaded-module-file
                 (or (etaf-browser--discover-module-path) t)))
          (t
           (when-let* ((file (etaf-browser--discover-module-path))
                       (attrs (file-attributes file))
                       (mtime (file-attribute-modification-time attrs))
                       ((fboundp 'module-load))
                       ((not (and (consp etaf-browser--module-failed)
                                  (equal (car etaf-browser--module-failed) file)
                                  (equal (cdr etaf-browser--module-failed) mtime)))))
             (if (condition-case nil
                     (progn (module-load file) t)
                   (error nil))
                 (setq etaf-browser--module-failed nil
                       etaf-browser--loaded-module-file file)
               (setq etaf-browser--module-failed (cons file mtime))
               nil))))))
    (when (and loaded (not etaf-browser--egfx-registered)
               (fboundp 'etaf-browser--native-register-egfx))
      (when (egfx-register-native-module #'etaf-browser--native-register-egfx)
        (setq etaf-browser--egfx-registered t)))
    loaded))

(defun etaf-browser--engine-symbol ()
  "Return the active native WebView engine symbol, or `unavailable'."
  (if (and (etaf-browser--load-module)
           (fboundp 'etaf-browser--native-engine))
      (etaf-browser--native-engine)
    'unavailable))

(defun etaf-browser--native-ready-p (&optional frame)
  "Return non-nil when `egfx' containers and WebView are usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx-available-p 'native-container f)
         (etaf-browser--load-module)
         etaf-browser--egfx-registered
         (fboundp 'etaf-browser--native-available-p)
         (etaf-browser--native-available-p)
         t)))

(defun etaf-browser--call (canvas method &rest args)
  "Invoke native WebView METHOD with ARGS on live CANVAS safely."
  (when (and canvas (egfx-live-p canvas))
    (apply #'egfx-native-call canvas method args)))

(defun etaf-browser--mount-canvas (window profile-dir on-event)
  "Mount an `egfx-canvas' hosting `etaf-webview' in WINDOW.
PROFILE-DIR selects persistent cookie/storage location; ON-EVENT receives
custom native WebView events.  Returns the created `egfx-canvas', or nil
when no native or mock backend is available."
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (cond
                   (use-mock 'mock)
                   ((etaf-browser--native-ready-p (and (window-live-p window)
                                                       (window-frame window)))
                    'native-container)
                   (t nil))))
    (when backend
      (unless (or use-mock (null profile-dir) (string-empty-p profile-dir))
        (ignore-errors (make-directory profile-dir t)))
      (let ((cv (egfx-canvas
                 :in window
                 :backend backend
                 :fallback (if use-mock '(mock) '(ascii))
                 :native-renderer 'etaf-webview
                 :native-args (or profile-dir "")
                 :multi-window 'active-only
                 :on-native-event on-event)))
        (if (and cv (egfx-live-p cv)
                 (eq (plist-get (egfx-canvas-info cv) :backend) backend))
            cv
          (when (and cv (egfx-live-p cv))
            (egfx-close cv))
          nil)))))

(provide 'etaf-browser-backend)
;;; etaf-browser-backend.el ends here
