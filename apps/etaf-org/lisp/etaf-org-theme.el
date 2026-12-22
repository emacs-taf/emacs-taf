;;; etaf-org-theme.el --- Palettes and color metrics for etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Thin Org palette facade delegating shared palettes, face derivation,
;; color math and cell metrics to `etaf-doc-theme'.

;;; Code:

(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)

(defun etaf-org--hex-color (color)
  "Return COLOR as `#rrggbb', or COLOR unchanged when it does not resolve."
  (etaf-doc-theme-hex-color color))

(defun etaf-org--mix-color (base overlay weight)
  "Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as `#rrggbb'."
  (etaf-doc-theme-mix-color base overlay weight))

(defun etaf-org--contrast-ratio (first second)
  "Return the WCAG contrast ratio between FIRST and SECOND, or nil."
  (etaf-doc-theme-contrast-ratio first second))

(defconst etaf-org-themes etaf-doc-theme-palettes
  "Color palettes of `etaf-org', shared with `etaf-doc' and `etaf-md'.")

(defconst etaf-org--surface-modes
  '((light . "亮") (auto . "随") (dark . "暗") (sepia . "纸"))
  "Host switch modes.")

(etaf-ui-define-app-theme etaf-org
  :default 'auto
  :group 'etaf-org
  :title "Org 文档")

(defun etaf-org--palette-from-faces (&optional frame)
  "Return a palette derived from FRAME's own faces via `etaf-doc-theme'."
  (etaf-doc-theme-palette-from-faces frame))

(defun etaf-org-color (key palette)
  "Return PALETTE's color for semantic KEY."
  (or (cdr (assq key palette))
      (plist-get palette key)
      (error "Unknown etaf-org color: %S" key)))

(defun etaf-org--cell-metrics ()
  "Return `(CELL-WIDTH . CELL-HEIGHT)' in pixels from active display metrics."
  (etaf-doc-theme-cell-metrics))

(defun etaf-org--base-pixels ()
  "Return pixel height of page text."
  (cdr (etaf-org--cell-metrics)))

(defun etaf-org-theme-tokens (theme-or-palette)
  "Return the ETAF UI token plist for THEME-OR-PALETTE."
  (etaf-doc-theme-tokens theme-or-palette 'etaf-org-error))

(provide 'etaf-org-theme)
;;; etaf-org-theme.el ends here
