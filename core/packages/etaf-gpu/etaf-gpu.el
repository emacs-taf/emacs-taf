;;; etaf-gpu.el --- GPU paint-target backend bridging ETAF/Ebox to EGFX -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27") (ebox "3.1.20"))
;; Keywords: ui, tools, convenience
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Exclusive GPU paint-target renderer registering `gpu' and `gpu-mock'
;; drivers into ETAF's renderer registry when loaded.
;;
;; Public API
;;
;; Load this package with (require 'etaf-gpu) after adding the repository
;; root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.
;;
;; Function: etaf-gpu-available-p (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-gpu-available-p "etaf-gpu" nil nil)
;; Return non-nil when hardware GPU rendering is available for BUFFER-OR-NAME.
;;
;; Function: etaf-gpu-info (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-gpu-info "etaf-gpu" nil nil)
;; Return a diagnostic plist for BUFFER-OR-NAME's active GPU renderer, or nil.
;;
;; Function: etaf-gpu-host-pixel-bounds (runtime host-ref &optional pixel-width pixel-height)
;;;###autoload (autoload 'etaf-gpu-host-pixel-bounds "etaf-gpu" nil nil)
;; Return frame-relative pixel bounds plist for HOST-REF in GPU RUNTIME, or nil.
;; Returns nil when RUNTIME is not actively using the exclusive GPU renderer or
;; has no visible window.  Optional PIXEL-WIDTH and PIXEL-HEIGHT override the
;; measured Host pixel dimensions.
;;
;;; Code:

;;;###autoload
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-gpu")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-gpu.el" dir))
                                (file-exists-p (expand-file-name "etaf-gpu.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf)
(require 'ebox)
(require 'etaf-gpu-backend)

(provide 'etaf-gpu)
;;; etaf-gpu.el ends here
