;;; etaf-md-theme.el --- Palettes for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Thin `etaf-md' theme adapter built on `etaf-doc-theme'.

;;; Code:

(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)

(define-error 'etaf-md-error "Markdown preview error")

(etaf-ui-define-app-theme etaf-md
  :default 'auto
  :group 'etaf-md
  :title "Markdown 文档")

(defconst etaf-md-themes etaf-doc-theme-palettes
  "Color palettes of the markdown previewer.")

(defconst etaf-md--surface-modes
  '((light . "亮") (auto . "随") (dark . "暗") (sepia . "纸"))
  "Host switch modes.")

(defun etaf-md--hex-color (color)
  "Return COLOR as #rrggbb, or COLOR unchanged when it does not resolve."
  (etaf-doc-theme-hex-color color))

(defun etaf-md--mix-color (base overlay weight)
  "Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as #rrggbb."
  (etaf-doc-theme-mix-color base overlay weight))

(defun etaf-md-auto-theme ()
  "Return the palette matching the host appearance."
  (etaf-appearance))

(defun etaf-md--palette-from-faces (&optional frame)
  "Return a palette derived from FRAME's own faces."
  (etaf-doc-theme-palette-from-faces frame))

(defun etaf-md--resolve-palette (theme &optional frame)
  "Resolve `etaf-md' palette alist for THEME and optional FRAME."
  (etaf-doc-theme-resolve theme 'etaf-md frame 'etaf-md-error))

(defun etaf-md-color (key theme)
  "Return THEME's color for semantic KEY, signaling `etaf-md-error' if unknown."
  (let ((pal (etaf-md--resolve-palette theme)))
    (or (cdr (assq key pal))
        (signal 'etaf-md-error
                (list (format "Unknown markdown preview color: %S" key))))))

(defun etaf-md--env-color (env key)
  "Return ENV's color for semantic KEY.
ENV's face-derived `:palette', when present, wins over the named theme; an
unknown key in either source signals `etaf-md-error'."
  (if-let* ((palette (plist-get env :palette)))
      (or (cdr (assq key palette))
          (signal 'etaf-md-error
                  (list (format "Unknown markdown preview color: %S" key))))
    (etaf-md-color key (plist-get env :theme))))

(defun etaf-md--cell-metrics ()
  "Return (CHAR-WIDTH . LINE-HEIGHT) in pixels of the page's own text."
  (etaf-doc-theme-cell-metrics))

(defun etaf-md--base-pixels ()
  "Return pixel size of page text."
  (cdr (etaf-doc-theme-cell-metrics)))

(defun etaf-md-theme-tokens (theme &optional palette)
  "Return the ETAF UI token plist for palette THEME or face PALETTE."
  (etaf-doc-theme-tokens (or palette (etaf-md--resolve-palette theme))
                         'etaf-md-error))

(provide 'etaf-md-theme)
;;; etaf-md-theme.el ends here
