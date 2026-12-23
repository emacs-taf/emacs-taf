;;; etaf-text-metrics-measure.el --- Pixel measurement and window metrics -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared pixel text measurement and usable window width calculation.
;; Uses Emacs 31's two-argument `string-pixel-width' when available and
;; falls back to a single reusable hidden buffer synchronized with the
;; source buffer's display-metric local variables.

;;; Code:

(require 'cl-lib)

(defconst etaf-text-metrics--work-buffer-name " *etaf-text-metrics*"
  "Name of the single reusable hidden measurement buffer.")

(defvar etaf-text-metrics--work-buffer
  (get-buffer-create etaf-text-metrics--work-buffer-name t)
  "Single reusable hidden buffer used for fallback and size measurement.")

(defun etaf-text-metrics--work-buffer ()
  "Return the live reusable hidden measurement buffer."
  (if (buffer-live-p etaf-text-metrics--work-buffer)
      etaf-text-metrics--work-buffer
    (setq etaf-text-metrics--work-buffer
          (get-buffer-create etaf-text-metrics--work-buffer-name t))))

(defconst etaf-text-metrics--buffer-locals
  '(face-remapping-alist
    text-scale-mode-amount
    buffer-face-mode-face
    buffer-display-table
    overline-margin
    line-spacing
    tab-width
    default-text-properties
    char-property-alias-alist
    bidi-paragraph-direction)
  "Canonical buffer-local variables that affect measured text size.")

(defconst etaf-text-metrics--native-buffer-pixel-width
  (let ((max (cdr (func-arity 'string-pixel-width))))
    (or (eq max 'many) (>= max 2)))
  "Non-nil when `string-pixel-width' accepts a BUFFER argument (Emacs 31+).")

(defun etaf-text-metrics-buffer-locals ()
  "Return a fresh list of canonical display-metric buffer-local variables."
  (declare (important-return-value t))
  (copy-sequence etaf-text-metrics--buffer-locals))

(defun etaf-text-metrics--resolve-buffer (buffer)
  "Resolve BUFFER to a live buffer, defaulting to `current-buffer'."
  (let ((resolved
         (cond ((null buffer) (current-buffer))
               ((bufferp buffer) buffer)
               ((stringp buffer)
                (or (get-buffer buffer)
                    (error "No buffer named %s" buffer)))
               (t (signal 'wrong-type-argument (list 'bufferp buffer))))))
    (unless (buffer-live-p resolved)
      (error "Cannot measure text in killed buffer %S" resolved))
    resolved))

(defun etaf-text-metrics--capture-locals (source)
  "Return an alist of active display-metric overrides in SOURCE."
  (let ((is-current (eq source (current-buffer)))
        overrides)
    (dolist (variable etaf-text-metrics--buffer-locals)
      (cond
       ((local-variable-p variable source)
        (push (cons variable (buffer-local-value variable source)) overrides))
       ((and is-current
             (boundp variable)
             (or (not (default-boundp variable))
                 (not (equal (symbol-value variable)
                             (default-value variable)))))
        (push (cons variable (symbol-value variable)) overrides))))
    (nreverse overrides)))

(defun etaf-text-metrics--measure-in-buffer (string source)
  "Return (WIDTH . HEIGHT) of STRING measured with SOURCE's display locals."
  (let ((locals (etaf-text-metrics--capture-locals source)))
    (with-current-buffer (etaf-text-metrics--work-buffer)
      (dolist (variable etaf-text-metrics--buffer-locals)
        (when (local-variable-p variable)
          (kill-local-variable variable)))
      (pcase-dolist (`(,variable . ,value) locals)
        (set (make-local-variable variable) value))
      (setq-local display-line-numbers nil
                  line-prefix nil
                  wrap-prefix nil
                  truncate-lines t)
      (let ((inhibit-read-only t)
            deactivate-mark)
        (erase-buffer)
        (insert string)
        (when (> (point-max) (point-min))
          (add-text-properties (point-min) (point-max)
                               '(line-prefix "" wrap-prefix "")))
        (prog1 (buffer-text-pixel-size nil nil t)
          (erase-buffer))))))

(defun etaf-text-metrics--native-fast-path-p (string source)
  "Return non-nil when Emacs 31 `string-pixel-width' matches SOURCE."
  (and etaf-text-metrics--native-buffer-pixel-width
       (not (buffer-local-value 'buffer-display-table source))
       (or (not (string-search "\t" string))
           (not (local-variable-p 'tab-width source)))
       (or (not (eq source (current-buffer)))
           (local-variable-p 'face-remapping-alist source)
           (equal face-remapping-alist
                  (default-value 'face-remapping-alist)))))

(defun etaf-text-metrics-string-pixel-width (string &optional buffer)
  "Return the pixel width of STRING as rendered in BUFFER.
BUFFER defaults to the current buffer.  Uses Emacs 31's two-argument
`string-pixel-width' when supported, else synchronizes canonical
display-metric locals into a single reusable hidden work buffer."
  (declare (important-return-value t))
  (unless (stringp string)
    (signal 'wrong-type-argument (list 'stringp string)))
  (let ((source (etaf-text-metrics--resolve-buffer buffer)))
    (cond
     ((zerop (length string)) 0)
     ((etaf-text-metrics--native-fast-path-p string source)
      (with-suppressed-warnings ((callargs string-pixel-width))
        ;; string-pixel-width-allow: arity-probed Emacs 31+ fast path
        (string-pixel-width string source)))
     (t
      (car (etaf-text-metrics--measure-in-buffer string source))))))

(defun etaf-text-metrics-string-pixel-size (string &optional buffer)
  "Return (WIDTH . HEIGHT) in pixels of STRING as rendered in BUFFER.
BUFFER defaults to the current buffer.  Measures in a reusable hidden
work buffer carrying BUFFER's display-metric local variables."
  (declare (important-return-value t))
  (unless (stringp string)
    (signal 'wrong-type-argument (list 'stringp string)))
  (let ((source (etaf-text-metrics--resolve-buffer buffer)))
    (etaf-text-metrics--measure-in-buffer string source)))

(defun etaf-text-metrics-window-usable-width (&optional window)
  "Return the usable inner pixel width of WINDOW, or nil if not live.
WINDOW defaults to the selected window.  Accounts for fringes, margins,
scroll bars, and the truncation/continuation glyph column reserved when
no right fringe is present."
  (declare (important-return-value t))
  (let ((win (or window (selected-window))))
    (when (window-live-p win)
      (let* ((outer (window-pixel-width win))
             (body (window-body-width win t))
             (fringes (window-fringes win))
             (margins (window-margins win))
             (frame (window-frame win))
             (char-width (frame-char-width frame)) ; frame metric
             (decoration (+ (or (nth 0 fringes) 0)
                            (or (nth 1 fringes) 0)
                            (or (window-scroll-bar-width win) 0)
                            (* (+ (or (car margins) 0)
                                  (or (cdr margins) 0))
                               char-width)))
             (expected (max 0 (- outer decoration)))
             (tolerance (max 1 (* 2 char-width)))
             (width (if (<= (abs (- body expected)) tolerance)
                        body
                      expected)))
        (if (zerop (or (nth 1 fringes) 0))
            (max 0 (- width char-width
                      (if (display-graphic-p frame) 1 0)))
          width)))))

(provide 'etaf-text-metrics-measure)
;;; etaf-text-metrics-measure.el ends here
