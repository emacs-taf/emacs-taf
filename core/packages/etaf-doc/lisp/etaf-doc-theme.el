;;; etaf-doc-theme.el --- Shared document palettes, color metrics and pulse helper -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared palette construction, host-face theme derivation, color helpers,
;; display cell metrics and source-line highlight pulse shared across ETAF
;; document applications (`etaf-org', `etaf-md').

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'etaf)
(require 'etaf-ui)

(defun etaf-doc-theme-hex-color (color)
  "Return COLOR as `#rrggbb', or COLOR unchanged when it does not resolve."
  (cond
   ((and (stringp color) (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color)) color)
   ((when-let* ((e (and (stringp color) (assoc-string color color-name-rgb-alist t))))
      (apply #'format "#%02x%02x%02x"
             (mapcar (lambda (v) (ash v -8)) (cl-subseq (cdr e) 0 3)))))
   (t color)))

(defun etaf-doc-theme-mix-color (base overlay weight)
  "Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as `#rrggbb'."
  (etaf-ui-color-mix (etaf-doc-theme-hex-color base)
                     (etaf-doc-theme-hex-color overlay)
                     weight))

(defun etaf-doc-theme-contrast-ratio (first second)
  "Return the WCAG contrast ratio between FIRST and SECOND, or nil."
  (let ((r (etaf-ui-color-contrast (etaf-doc-theme-hex-color first)
                                   (etaf-doc-theme-hex-color second))))
    (and (> r 0) r)))

(defun etaf-doc-theme--alist (p heading &optional date)
  "Convert host-theme palette plist P, HEADING and DATE into a semantic alist."
  (let ((bg (plist-get p :surface-0))
        (ink (plist-get p :ink-1))
        (bdr (plist-get p :border))
        (acc (plist-get p :accent))
        (asoft (plist-get p :accent-soft)))
    (append (list (cons :link acc)
                  (cons :heading heading)
                  (cons :heading-rule bdr)
                  (cons :rule bdr)
                  (cons :quote-bar (etaf-ui-color-mix bg ink 0.22))
                  (cons :quote-bg (etaf-ui-color-mix bg ink 0.045))
                  (cons :table-header (etaf-ui-color-mix bg ink 0.08))
                  (cons :table-border (etaf-ui-color-mix bg ink 0.22))
                  (cons :table-stripe (etaf-ui-color-mix bg ink 0.022))
                  (cons :info acc)
                  (cons :info-soft asoft)
                  (cons :tag-bg (plist-get p :surface-2))
                  (cons :todo (plist-get p :warn))
                  (cons :todo-soft (plist-get p :warn-soft))
                  (cons :progress acc)
                  (cons :progress-soft asoft)
                  (cons :done (plist-get p :ok))
                  (cons :done-soft (plist-get p :ok-soft))
                  (cons :hold (plist-get p :ink-2))
                  (cons :hold-soft (etaf-ui-color-mix bg ink 0.07))
                  (cons :urgent (plist-get p :danger))
                  (cons :urgent-soft (plist-get p :danger-soft))
                  (cons :date (or date (etaf-ui-color-mix acc ink 0.22))))
            (cl-loop for (k v) on p by #'cddr collect (cons k v)))))

(defconst etaf-doc-theme-palettes
  (list
   (cons 'dark
         (etaf-doc-theme--alist
          (etaf-ui-dual-theme-palette :family 'document :appearance 'dark)
          "#e6edf3" "#79b8ff"))
   (cons 'light
         (etaf-doc-theme--alist
          (etaf-ui-dual-theme-palette :family 'document :appearance 'light)
          "#1f2328" "#2b6cb0"))
   (cons 'sepia
         (etaf-doc-theme--alist
          (etaf-ui-host-theme-palette
           :curated t :aliases t :mode 'light
           :bg "#f5ecd9" :fg "#3b3024" :ink-2 "#7a6a53" :ink-3 "#9a8a72"
           :accent "#1d5f8a" :accent-soft "#dce9f0" :border "#d8c9ab"
           :surface-1 "#fbf5e8" :sunken "#e6d8bc" :surface-2 "#e9dcc2"
           :ok "#3f6212" :warn "#b45309" :danger "#9f1239" :important "#6d28d9")
          "#3b3024" "#7c4a1e")))
  "Curated reading palettes (`dark', `light', `sepia') backed by `etaf-ui'.")

(defun etaf-doc-theme-valid-p (theme)
  "Return non-nil when THEME names a valid document or `etaf-ui' theme."
  (and (symbolp theme)
       (or (memq theme '(auto inherit dark light sepia native))
           (assq theme etaf-doc-theme-palettes)
           (assq theme (etaf-ui-theme-families)))))

(defun etaf-doc-theme--from-dual (palette)
  "Project `etaf-ui-dual-theme-palette' PALETTE into a document alist."
  (etaf-doc-theme--alist palette (plist-get palette :ink-1)))

(defun etaf-doc-theme-palette-from-faces (&optional frame)
  "Return a semantic palette alist derived from FRAME's Emacs faces."
  (etaf-appearance)
  (let* ((raw-bg (ignore-errors (face-attribute 'default :background frame t)))
         (has-bg (and (stringp raw-bg) (not (string-prefix-p "unspecified" raw-bg))))
         (p (if has-bg
                (etaf-ui-host-theme-palette :mode 'auto :frame frame :calm-dark nil :aliases t)
              (etaf-ui-host-theme-palette :curated t :aliases t :mode 'light
                                          :bg "#ffffff" :fg "#1f2328"
                                          :ink-2 "#59636e" :ink-3 "#818b98"
                                          :accent "#0969da" :accent-soft "#ddf4ff"
                                          :border "#d1d9e0" :surface-1 "#f6f8fa"
                                          :sunken "#eaeef2" :surface-2 "#e6ebf1")))
         (raw-h (let ((v (ignore-errors (face-attribute 'outline-1 :foreground frame t))))
                  (and (stringp v) (not (string-prefix-p "unspecified" v)) v))))
    (etaf-doc-theme--alist
     p (if (and raw-h (>= (etaf-ui-color-contrast raw-h (plist-get p :ink-1)) 1.35))
           (etaf-doc-theme-hex-color raw-h)
         (etaf-doc-theme-mix-color (plist-get p :accent) (plist-get p :surface-0) 0.35)))))

(defun etaf-doc-theme-resolve (theme &optional app frame error-symbol)
  "Return semantic document palette alist for THEME, APP and FRAME.
Signals ERROR-SYMBOL (default `user-error') on unknown theme symbols."
  (let* ((app-var (and app (etaf-ui-app-theme-variable app)))
         (app-val (and app-var (boundp app-var) (symbol-value app-var)))
         (pinned-family-p
          (and app-val
               (not (memq app-val '(auto dark light sepia native))))))
    (cond
     ((listp theme) theme)
     ((memq theme '(auto nil))
      (if (and pinned-family-p (not (eq app-val 'inherit)))
          (etaf-doc-theme--from-dual
           (etaf-ui-dual-theme-palette :app app :frame frame))
        (etaf-doc-theme-palette-from-faces frame)))
     ((eq theme 'inherit)
      (etaf-doc-theme--from-dual
       (etaf-ui-dual-theme-palette :app app :frame frame)))
     ((eq theme 'native)
      (etaf-doc-theme-palette-from-faces frame))
     ((assq theme etaf-doc-theme-palettes)
      (if (and pinned-family-p
               (not (memq app-val '(inherit document)))
               (memq theme '(dark light)))
          (etaf-doc-theme--from-dual
           (etaf-ui-dual-theme-palette :app app :appearance theme :frame frame))
        (cdr (assq theme etaf-doc-theme-palettes))))
     ((assq theme (etaf-ui-theme-families))
      (etaf-doc-theme--from-dual
       (etaf-ui-dual-theme-palette :family theme :frame frame)))
     (t
      (signal (or error-symbol 'user-error)
              (list (format "Unknown document theme: %S" theme)))))))

(defun etaf-doc-theme-tokens (theme-or-palette &optional error-symbol)
  "Return the ETAF UI theme token plist for THEME-OR-PALETTE.
Signals ERROR-SYMBOL (default `user-error') for unknown theme symbols."
  (etaf-ui-host-theme-tokens
   :palette (etaf-doc-theme-resolve theme-or-palette nil nil error-symbol)))

(defun etaf-doc-theme-cell-metrics ()
  "Return `(CELL-WIDTH . CELL-HEIGHT)' in pixels from active display metrics."
  (let* ((m (or (ignore-errors (etaf-display-metrics))
                (ignore-errors (etaf-display-capabilities))))
         (cw (and (listp m) (plist-get m :cell-width)))
         (ch (and (listp m) (plist-get m :cell-height))))
    (cons (max 1 (if (and (numberp cw) (> cw 1)) cw 8))
          (max 1 (if (and (numberp ch) (> ch 1)) ch 16)))))

(defun etaf-doc-theme-pulse-line (&optional buffer)
  "Momentarily highlight the current line in BUFFER (safe on TTY and GUI)."
  (with-current-buffer (or buffer (current-buffer))
    (unless noninteractive
      (let* ((beg (line-beginning-position))
             (end (min (point-max) (1+ (line-end-position))))
             (bg (ignore-errors (face-background 'default nil t)))
             (hi (ignore-errors (face-background 'highlight nil t)))
             (bg-rgb (and (stringp bg) (not (string-prefix-p "unspecified" bg))
                          (color-name-to-rgb bg)))
             (hi-rgb (and (stringp hi) (not (string-prefix-p "unspecified" hi))
                          (color-name-to-rgb hi)))
             (ov (make-overlay beg end))
             (steps 6))
        (overlay-put ov 'priority 1000)
        (if (and bg-rgb hi-rgb)
            (let* ((grad (append (color-gradient hi-rgb bg-rgb steps) (list bg-rgb)))
                   (idx 0)
                   (timer nil))
              (overlay-put ov 'face (list :background (apply #'color-rgb-to-hex (car grad))))
              (setq timer
                    (run-with-timer
                     0.06 0.06
                     (lambda ()
                       (setq idx (1+ idx))
                       (if (or (>= idx (length grad)) (not (overlay-buffer ov)))
                           (progn
                             (when (timerp timer) (cancel-timer timer))
                             (delete-overlay ov))
                         (overlay-put ov 'face
                                      (list :background
                                            (apply #'color-rgb-to-hex (nth idx grad)))))))))
          (overlay-put ov 'face 'highlight)
          (run-with-timer 0.35 nil
                          (lambda () (when (overlay-buffer ov) (delete-overlay ov)))))))))

(provide 'etaf-doc-theme)
;;; etaf-doc-theme.el ends here
