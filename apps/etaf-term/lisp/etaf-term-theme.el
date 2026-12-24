;;; etaf-term-theme.el --- Dual-theme and ANSI palette configuration for etaf-term -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Adaptive dark/light semantic tokens (via `etaf-define-app-theme') and
;; customizable 16-color ANSI palettes for `etaf-term'.  VT cell-run decoding
;; and ETAF `text' row construction live in `etaf-term-render'.

;;; Code:

(require 'color)
(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-term nil
  "Native-feel terminal emulator and embeddable terminal surface for ETAF."
  :group 'applications
  :prefix "etaf-term-")

(etaf-define-app-theme etaf-term
  :default 'tokyo-night
  :group 'etaf-term
  :title "终端"
  :generate-helpers t)

(defalias 'etaf-term--theme-tokens #'etaf-term-theme-defaults)

(defcustom etaf-term-ansi-palette-dark
  ["#282C34" "#E97067" "#4DB759" "#D29922"
   "#58A6FF" "#A883EB" "#56D4DD" "#CDD6DF"
   "#5C6370" "#F28B82" "#6DD47A" "#E8B949"
   "#79C0FF" "#C3A4F5" "#7AE5EE" "#FFFFFF"]
  "16-color ANSI palette vector for dark appearance."
  :type '(vector (string :tag "Black") (string :tag "Red")
                 (string :tag "Green") (string :tag "Yellow")
                 (string :tag "Blue") (string :tag "Magenta")
                 (string :tag "Cyan") (string :tag "White")
                 (string :tag "Bright Black") (string :tag "Bright Red")
                 (string :tag "Bright Green") (string :tag "Bright Yellow")
                 (string :tag "Bright Blue") (string :tag "Bright Magenta")
                 (string :tag "Bright Cyan") (string :tag "Bright White"))
  :group 'etaf-term)

(defcustom etaf-term-ansi-palette-light
  ["#24292F" "#C0212B" "#187533" "#8E5F00"
   "#0861C9" "#784ACD" "#0E7490" "#6E7781"
   "#57606A" "#D93840" "#218C3F" "#A87000"
   "#2176DB" "#8E63DF" "#148BA8" "#1F2328"]
  "16-color ANSI palette vector for light appearance."
  :type '(vector (string :tag "Black") (string :tag "Red")
                 (string :tag "Green") (string :tag "Yellow")
                 (string :tag "Blue") (string :tag "Magenta")
                 (string :tag "Cyan") (string :tag "White")
                 (string :tag "Bright Black") (string :tag "Bright Red")
                 (string :tag "Bright Green") (string :tag "Bright Yellow")
                 (string :tag "Bright Blue") (string :tag "Bright Magenta")
                 (string :tag "Bright Cyan") (string :tag "Bright White"))
  :group 'etaf-term)

(defvar etaf-term--palette-cache nil
  "Cached (BASE-PALETTE . PALETTE-PLIST) avoiding per-frame allocations.")

(defun etaf-term--blend-hex (hex-a hex-b alpha)
  "Linearly blend HEX-A toward HEX-B by ALPHA in [0.0, 1.0]."
  (let* ((a (color-name-to-rgb hex-a))
         (b (color-name-to-rgb hex-b)))
    (if (and a b)
        (let ((r (+ (* (nth 0 a) (- 1.0 alpha)) (* (nth 0 b) alpha)))
              (g (+ (* (nth 1 a) (- 1.0 alpha)) (* (nth 1 b) alpha)))
              (bl (+ (* (nth 2 a) (- 1.0 alpha)) (* (nth 2 b) alpha))))
          (format "#%02X%02X%02X"
                  (max 0 (min 255 (truncate (* r 255))))
                  (max 0 (min 255 (truncate (* g 255))))
                  (max 0 (min 255 (truncate (* bl 255))))))
      hex-a)))

(defun etaf-term--palette (&optional appearance)
  "Return semantic theme plist for APPEARANCE (`auto', `dark', or `light')."
  (let* ((base (etaf-term-palette appearance))
         (mode (if (plist-get base :dark-p) 'dark 'light)))
    (if (and etaf-term--palette-cache
             (eq (car etaf-term--palette-cache) base))
        (cdr etaf-term--palette-cache)
      (let* ((dark-p (plist-get base :dark-p))
             (ansi (if dark-p
                       etaf-term-ansi-palette-dark
                     etaf-term-ansi-palette-light))
             (term-bg (plist-get base :sunken))
             (accent (plist-get base :accent))
             (cursor-soft (etaf-term--blend-hex
                           term-bg accent (if dark-p 0.28 0.22)))
             (pal (append base
                          (list :term-bg term-bg
                                :term-fg (plist-get base :ink-1)
                                :cursor-soft cursor-soft
                                :ansi ansi
                                :fg-only-cache (make-hash-table :test #'eql)
                                :sig (list mode
                                           term-bg
                                           (plist-get base :ink-1)
                                           (aref ansi 1)
                                           (aref ansi 4))))))
        (setq etaf-term--palette-cache (cons base pal))
        pal))))

(provide 'etaf-term-theme)
;;; etaf-term-theme.el ends here
