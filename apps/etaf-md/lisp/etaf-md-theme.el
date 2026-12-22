;;; etaf-md-theme.el --- Palettes for etaf-md -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(etaf-ui-define-app-theme etaf-md
  :default 'auto
  :group 'etaf-md
  :title "Markdown 文档")

(defun etaf-md--hex-color (color)
  "Return COLOR as #rrggbb, or COLOR unchanged when it does not resolve."
  (cond ((and (stringp color) (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color)) color)
        ((when-let* ((e (and (stringp color) (assoc-string color color-name-rgb-alist t))))
           (apply #'format "#%02x%02x%02x" (mapcar (lambda (v) (ash v -8)) (cl-subseq (cdr e) 0 3)))))
        (t color)))

(defun etaf-md--mix-color (base overlay weight)
  "Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as #rrggbb."
  (etaf-ui-color-mix (etaf-md--hex-color base) (etaf-md--hex-color overlay) weight))

(defun etaf-md--alist (p heading)
  "Convert dual/host-theme palette P and HEADING into an `etaf-md' alist."
  (let ((bg (plist-get p :surface-0))
        (ink (plist-get p :ink-1))
        (bdr (plist-get p :border)))
    (append (list (cons :heading heading)
                  (cons :heading-rule bdr)
                  (cons :quote-bar (etaf-ui-color-mix bg ink 0.22))
                  (cons :quote-bg (etaf-ui-color-mix bg ink 0.028))
                  (cons :table-header (etaf-ui-color-mix bg ink 0.08))
                  (cons :table-stripe (etaf-ui-color-mix bg ink 0.022)))
            (cl-loop for (k v) on p by #'cddr collect (cons k v)))))

(defconst etaf-md-themes
  (list
   (cons 'dark
         (etaf-md--alist
          (etaf-ui-dual-theme-palette :family 'document :appearance 'dark)
          "#e6edf3"))
   (cons 'light
         (etaf-md--alist
          (etaf-ui-dual-theme-palette :family 'document :appearance 'light)
          "#1f2328"))
   (cons 'sepia
         (etaf-md--alist
          (etaf-ui-host-theme-palette
           :curated t :aliases t :mode 'light
           :bg "#f5ecd9" :fg "#3b3024" :ink-2 "#7a6a53" :ink-3 "#9a8a72"
           :accent "#b3541e" :accent-soft "#efddc4" :border "#d8c9ab"
           :surface-1 "#fbf5e8" :sunken "#e6d8bc" :surface-2 "#e9dcc2"
           :ok "#3f6212" :warn "#92400e" :danger "#9f1239" :important "#6d28d9")
          "#3b3024")))
  "Color palettes of the markdown previewer.")

(defconst etaf-md--surface-modes
  '((light . "亮") (auto . "随") (dark . "暗") (sepia . "纸"))
  "Host switch modes.")

(defun etaf-md-auto-theme ()
  "Return the palette matching the host appearance."
  (etaf-appearance))

(defun etaf-md--palette-from-faces (&optional frame)
  "Return a palette derived from FRAME's own faces via `etaf-ui-host-theme'."
  (etaf-appearance)
  (let* ((raw-bg (let ((v (ignore-errors (face-attribute 'default :background frame t))))
                   (and (stringp v) (not (string-prefix-p "unspecified" v)) v)))
         (p (apply #'etaf-ui-host-theme-palette :mode 'auto :frame frame :calm-dark nil :aliases t
                   (unless raw-bg (list :bg "#ffffff"))))
         (raw-h (let ((v (ignore-errors (face-attribute 'outline-1 :foreground frame t))))
                  (and (stringp v) (not (string-prefix-p "unspecified" v)) v))))
    (etaf-md--alist
     p (if (and raw-h (>= (etaf-ui-color-contrast raw-h (plist-get p :ink-1)) 1.35))
           raw-h
         (etaf-md--mix-color (plist-get p :accent) (plist-get p :surface-0) 0.35)))))

(defun etaf-md--resolve-palette (theme &optional frame)
  "Resolve `etaf-md' palette alist for THEME and optional FRAME."
  (let ((app-val (and (boundp 'etaf-md-theme) etaf-md-theme)))
    (cond
     ((listp theme) theme)
     ((eq theme 'native) (etaf-md--palette-from-faces frame))
     ((eq theme 'inherit)
      (let ((p (etaf-ui-dual-theme-palette :app 'etaf-md :frame frame)))
        (etaf-md--alist p (plist-get p :ink-1))))
     ((eq theme 'auto)
      (if (and app-val (not (memq app-val '(auto dark light sepia native))))
          (let ((p (etaf-ui-dual-theme-palette :app 'etaf-md :frame frame)))
            (etaf-md--alist p (plist-get p :ink-1)))
        (etaf-md--palette-from-faces frame)))
     ((assq theme etaf-md-themes)
      (if (and app-val
               (not (memq app-val '(auto inherit document dark light sepia native)))
               (memq theme '(dark light)))
          (let ((p (etaf-ui-dual-theme-palette
                    :app 'etaf-md :appearance theme :frame frame)))
            (etaf-md--alist p (plist-get p :ink-1)))
        (cdr (assq theme etaf-md-themes))))
     ((assq theme (etaf-ui-theme-families))
      (let ((p (etaf-ui-dual-theme-palette :family theme :frame frame)))
        (etaf-md--alist p (plist-get p :ink-1))))
     (t
      (signal 'etaf-md-error
              (list (format "Unknown markdown preview theme: %S" theme)))))))

(defun etaf-md-color (key theme)
  "Return THEME's color for semantic KEY, signaling `etaf-md-error' if unknown."
  (let ((pal (etaf-md--resolve-palette theme)))
    (or (cdr (assq key pal))
        (signal 'etaf-md-error
                (list (format "Unknown markdown preview color: %S" key))))))

(defun etaf-md--cell-metrics ()
  "Return (CHAR-WIDTH . LINE-HEIGHT) in pixels of the page's own text."
  (let ((caps (etaf-display-capabilities)))
    (cons (max 1 (or (plist-get caps :cell-width) 8))
          (max 1 (or (plist-get caps :cell-height) 16)))))

(defun etaf-md--base-pixels ()
  "Return pixel size of page text."
  (cdr (etaf-md--cell-metrics)))

(defun etaf-md-theme-tokens (theme &optional palette)
  "Return the ETAF UI token plist for palette THEME or face PALETTE."
  (etaf-ui-host-theme-tokens
   :palette (or palette (etaf-md--resolve-palette theme))))

(provide 'etaf-md-theme)
;;; etaf-md-theme.el ends here
