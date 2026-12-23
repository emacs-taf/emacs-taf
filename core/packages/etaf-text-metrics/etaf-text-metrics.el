;;; etaf-text-metrics.el --- Shared text measurement and Unicode metrics -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: text, unicode, cjk, tools
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Ring 0 text measurement, CJK/kinsoku punctuation classification,
;; Unicode grapheme clustering, usable window width calculation, and
;; debounced display-change watching shared across ETAF layout engines.
;;
;; Public API
;;
;; Load this package with (require 'etaf-text-metrics) after adding the
;; repository root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.
;;
;; Function: etaf-text-metrics-string-pixel-width (string &optional buffer)
;;;###autoload (autoload 'etaf-text-metrics-string-pixel-width "etaf-text-metrics" nil nil)
;; Return the pixel width of STRING rendered with BUFFER's display locals.
;; Uses Emacs 31's two-argument `string-pixel-width' when supported, else
;; synchronizes canonical display locals into a reusable hidden buffer.
;;
;; Function: etaf-text-metrics-string-pixel-size (string &optional buffer)
;;;###autoload (autoload 'etaf-text-metrics-string-pixel-size "etaf-text-metrics" nil nil)
;; Return (WIDTH . HEIGHT) in pixels of STRING rendered in BUFFER.
;; Measures inside the reusable hidden buffer with BUFFER's display locals.
;;
;; Function: etaf-text-metrics-buffer-locals ()
;;;###autoload (autoload 'etaf-text-metrics-buffer-locals "etaf-text-metrics" nil nil)
;; Return a fresh list of canonical display-metric buffer-local variable
;; symbols affecting rendered glyph and line dimensions.
;;
;; Function: etaf-text-metrics-cjk-char-p (char)
;;;###autoload (autoload 'etaf-text-metrics-cjk-char-p "etaf-text-metrics" nil nil)
;; Return non-nil when CHAR falls in canonical CJK ideograph, kana,
;; Hangul, CJK punctuation/symbol, or fullwidth ranges.
;;
;; Function: etaf-text-metrics-cjk-fullwidth-punct-p (char)
;;;###autoload (autoload 'etaf-text-metrics-cjk-fullwidth-punct-p "etaf-text-metrics" nil nil)
;; Return non-nil when CHAR is a full-width CJK punctuation character,
;; excluding full-width alphanumerics and U+3000 ideographic space.
;;
;; Function: etaf-text-metrics-kinsoku-no-start-p (char)
;;;###autoload (autoload 'etaf-text-metrics-kinsoku-no-start-p "etaf-text-metrics" nil nil)
;; Return non-nil when CHAR must not begin a wrapped line under kinsoku rules.
;;
;; Function: etaf-text-metrics-kinsoku-no-end-p (char)
;;;###autoload (autoload 'etaf-text-metrics-kinsoku-no-end-p "etaf-text-metrics" nil nil)
;; Return non-nil when CHAR must not end a wrapped line under kinsoku rules.
;;
;; Function: etaf-text-metrics-extension-char-p (char)
;;;###autoload (autoload 'etaf-text-metrics-extension-char-p "etaf-text-metrics" nil nil)
;; Return non-nil when CHAR extends the preceding grapheme cluster
;; (combining marks, variation selectors, skin tone modifiers, or ZWJ).
;;
;; Function: etaf-text-metrics-regional-indicator-p (char)
;;;###autoload (autoload 'etaf-text-metrics-regional-indicator-p "etaf-text-metrics" nil nil)
;; Return non-nil when CHAR is a Unicode regional indicator (U+1F1E6..1F1FF).
;;
;; Function: etaf-text-metrics-cluster-end (string start end)
;;;###autoload (autoload 'etaf-text-metrics-cluster-end "etaf-text-metrics" nil nil)
;; Return the exclusive end index of the grapheme cluster starting at START
;; in STRING before END.
;;
;; Function: etaf-text-metrics-zero-width-attaching-p (char)
;;;###autoload (autoload 'etaf-text-metrics-zero-width-attaching-p "etaf-text-metrics" nil nil)
;; Return non-nil when zero-width CHAR attaches to the preceding glyph
;; (Mn/Mc/Me combining marks, ZWJ/ZWNJ, CGJ, WJ, BOM, variation selectors).
;;
;; Function: etaf-text-metrics-window-usable-width (&optional window)
;;;###autoload (autoload 'etaf-text-metrics-window-usable-width "etaf-text-metrics" nil nil)
;; Return the usable inner pixel width of WINDOW (default selected window),
;; reserving the truncation/continuation column when no right fringe exists.
;;
;; Function: etaf-text-metrics-watch-display (key callback &optional debounce)
;;;###autoload (autoload 'etaf-text-metrics-watch-display "etaf-text-metrics" nil nil)
;; Register KEY to call (CALLBACK REASONS) debounced by DEBOUNCE seconds
;; (default 0.05) on window size, text-scale, theme, and font changes.
;;
;; Function: etaf-text-metrics-unwatch-display (key)
;;;###autoload (autoload 'etaf-text-metrics-unwatch-display "etaf-text-metrics" nil nil)
;; Unregister display watcher KEY, cancel its timer, and remove global hooks
;; and fallback advices when no watchers remain.

;;; Code:

;;;###autoload
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-text-metrics")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p
                                 (expand-file-name "etaf-text-metrics.el" dir))
                                (file-exists-p
                                 (expand-file-name "etaf-text-metrics.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf-text-metrics-measure)
(require 'etaf-text-metrics-unicode)
(require 'etaf-text-metrics-watch)

(provide 'etaf-text-metrics)
;;; etaf-text-metrics.el ends here
