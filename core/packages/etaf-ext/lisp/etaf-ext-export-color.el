;;; etaf-ext-export-color.el --- Export options, color remapping & media headers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Configuration options, error conditions, color normalization, perceptual
;; dark-to-light paper remapping, Emacs face resolution, display property
;; parsing and intrinsic image header probing for `etaf-ext-export'.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ext-core)

;;;; Error Condition & Customization Options

(define-error 'etaf-ext-export-error "ETAF export error")

(defgroup etaf-ext-export nil
  "Zero-browser vector PDF and SVG export extension for ETAF."
  :group 'etaf-ext
  :prefix "etaf-ext-export-")

(defcustom etaf-ext-export-default-page-layout 'a4
  "Default page layout mode when exporting an ETAF page."
  :type '(choice (const :tag "A4 paginated" a4)
                 (const :tag "US Letter paginated" letter)
                 (const :tag "Single continuous page" single))
  :group 'etaf-ext-export)

(defcustom etaf-ext-export-default-theme 'current
  "Default color theme strategy when exporting an ETAF page."
  :type '(choice (const :tag "Follow current page theme" current)
                 (const :tag "Force light print palette" light))
  :group 'etaf-ext-export)

(defcustom etaf-ext-export-page-numbers t
  "When non-nil, draw centered `N / M' footers on multi-page exports."
  :type 'boolean
  :group 'etaf-ext-export)

(defcustom etaf-ext-export-margin 28
  "Default page margin in PDF points (1 pt = 1/72 inch)."
  :type 'number
  :group 'etaf-ext-export)

(defcustom etaf-ext-export-font-family nil
  "Optional SVG font-family override string, or nil to inherit frame font."
  :type '(choice (const :tag "Inherit frame font" nil)
                 (string :tag "CSS font-family list"))
  :group 'etaf-ext-export)

(defcustom etaf-ext-export-rsvg-convert-program "rsvg-convert"
  "Program name or absolute path to `rsvg-convert'."
  :type 'string
  :group 'etaf-ext-export)

;;;; Color Conversion and Light-Print Remapping

(defun etaf-ext-export--color-hex (color)
  "Normalize Emacs COLOR specification to lowercase \"#rrggbb\", or nil."
  (cond
   ((or (null color) (eq color 'unspecified) (eq color t)) nil)
   ((not (stringp color)) nil)
   ((string-prefix-p "unspecified" color) nil)
   ((string-match "\\`#\\([0-9a-fA-F]\\{6\\}\\)\\'" color)
    (downcase color))
   ((string-match "\\`#\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\([0-9a-fA-F]\\)\\'"
                  color)
    (downcase (format "#%s%s%s%s%s%s"
                      (match-string 1 color) (match-string 1 color)
                      (match-string 2 color) (match-string 2 color)
                      (match-string 3 color) (match-string 3 color))))
   ((string-match
     "\\`#\\([0-9a-fA-F]\\{2\\}\\)[0-9a-fA-F]\\{2\\}\\([0-9a-fA-F]\\{2\\}\\)[0-9a-fA-F]\\{2\\}\\([0-9a-fA-F]\\{2\\}\\)[0-9a-fA-F]\\{2\\}\\'"
     color)
    (downcase (format "#%s%s%s"
                      (match-string 1 color)
                      (match-string 2 color)
                      (match-string 3 color))))
   (t
    (when-let* ((rgb (color-values color)))
      (format "#%02x%02x%02x"
              (ash (nth 0 rgb) -8)
              (ash (nth 1 rgb) -8)
              (ash (nth 2 rgb) -8))))))

(defun etaf-ext-export--hex-to-rgb01 (hex)
  "Convert \"#rrggbb\" HEX to normalized (R G B) floats in [0.0, 1.0]."
  (when (and (stringp hex) (= (length hex) 7) (= (aref hex 0) ?#))
    (list (/ (string-to-number (substring hex 1 3) 16) 255.0)
          (/ (string-to-number (substring hex 3 5) 16) 255.0)
          (/ (string-to-number (substring hex 5 7) 16) 255.0))))

(defun etaf-ext-export--rgb01-to-hex (r g b)
  "Convert normalized (R G B) floats in [0.0, 1.0] to lowercase \"#rrggbb\"."
  (format "#%02x%02x%02x"
          (max 0 (min 255 (round (* r 255.0))))
          (max 0 (min 255 (round (* g 255.0))))
          (max 0 (min 255 (round (* b 255.0))))))

(defun etaf-ext-export--color-luma (hex)
  "Return relative WCAG luminance of HEX in [0.0, 1.0]."
  (if-let* ((rgb (etaf-ext-export--hex-to-rgb01 hex)))
      (cl-labels ((lin (c)
                    (if (<= c 0.03928)
                        (/ c 12.92)
                      (expt (/ (+ c 0.055) 1.055) 2.4))))
        (+ (* 0.2126 (lin (nth 0 rgb)))
           (* 0.7152 (lin (nth 1 rgb)))
           (* 0.0722 (lin (nth 2 rgb)))))
    0.5))

(defun etaf-ext-export--dark-p (hex)
  "Return non-nil when HEX is a dark surface color."
  (< (etaf-ext-export--color-luma (or hex "#ffffff")) 0.42))

(defun etaf-ext-export--rgb-chroma (r g b)
  "Return RGB chroma (max - min) in [0.0, 1.0], robust near white and black."
  (- (max r g b) (min r g b)))

(defun etaf-ext-export--remap-bg-light (hex canvas-hex)
  "Remap background HEX from dark CANVAS-HEX onto a clean white-paper surface."
  (let ((c (etaf-ext-export--color-hex hex)))
    (cond
     ((null c) nil)
     ((not (etaf-ext-export--dark-p canvas-hex)) c)
     ((equal c canvas-hex) "#ffffff")
     (t
      (pcase-let* ((`(,r ,g ,b) (etaf-ext-export--hex-to-rgb01 c))
                   (chroma (etaf-ext-export--rgb-chroma r g b))
                   (`(,h ,s ,l) (color-rgb-to-hsl r g b))
                   (`(,cr ,cg ,cb) (etaf-ext-export--hex-to-rgb01 canvas-hex))
                   (`(,_ch ,_cs ,cl) (color-rgb-to-hsl cr cg cb))
                   (dl (max 0.0 (- l cl))))
        (if (< chroma 0.07)
            (let* ((nl (max 0.86 (min 0.985 (- 0.985 (* dl 1.35)))))
                   (nrgb (color-hsl-to-rgb h (* s 0.25) nl)))
              (etaf-ext-export--rgb01-to-hex (nth 0 nrgb) (nth 1 nrgb)
                                             (nth 2 nrgb)))
          (let* ((ns (min s 0.65))
                 (nl (max 0.90 (min 0.96 (- 0.965 (* dl 0.35)))))
                 (nrgb (color-hsl-to-rgb h ns nl)))
            (etaf-ext-export--rgb01-to-hex (nth 0 nrgb) (nth 1 nrgb)
                                           (nth 2 nrgb)))))))))

(defun etaf-ext-export--remap-border-light (hex canvas-hex)
  "Remap border or rule HEX from dark CANVAS-HEX to crisp light-paper ink."
  (let ((c (etaf-ext-export--color-hex hex)))
    (cond
     ((null c) nil)
     ((not (etaf-ext-export--dark-p canvas-hex)) c)
     (t
      (pcase-let* ((`(,r ,g ,b) (etaf-ext-export--hex-to-rgb01 c))
                   (chroma (etaf-ext-export--rgb-chroma r g b))
                   (`(,h ,s ,l) (color-rgb-to-hsl r g b)))
        (if (< chroma 0.08)
            (let* ((nl (max 0.62 (min 0.87 (- 1.06 l))))
                   (nrgb (color-hsl-to-rgb h (* s 0.2) nl)))
              (etaf-ext-export--rgb01-to-hex (nth 0 nrgb) (nth 1 nrgb)
                                             (nth 2 nrgb)))
          (etaf-color-legible c "#ffffff" 3.2)))))))

(defun etaf-ext-export--remap-fg-light (hex bg-light canvas-hex &optional rule-p)
  "Remap foreground HEX from dark CANVAS-HEX to stay legible over BG-LIGHT.
When RULE-P is non-nil (for pure box-drawing rules), subtle dark-on-dark ink
remaps to crisp light-paper border grey; readable text always preserves at
least 4.5:1 WCAG AA contrast over BG-LIGHT."
  (let ((c (etaf-ext-export--color-hex hex))
        (bg (or bg-light "#ffffff")))
    (cond
     ((null c) nil)
     ((not (etaf-ext-export--dark-p canvas-hex)) c)
     (t
      (pcase-let* ((`(,r ,g ,b) (etaf-ext-export--hex-to-rgb01 c))
                   (chroma (etaf-ext-export--rgb-chroma r g b))
                   (`(,h ,s ,l) (color-rgb-to-hsl r g b)))
        (cond
         ((and rule-p (< chroma 0.09) (< l 0.38))
          (etaf-ext-export--remap-border-light c canvas-hex))
         ((< chroma 0.09)
          (let* ((nl (if (< l 0.38)
                         (max 0.12 (min 0.35 l))
                       (max 0.12 (min 0.44 (- 1.03 l)))))
                 (nrgb (color-hsl-to-rgb h (* s 0.18) nl))
                 (cand (etaf-ext-export--rgb01-to-hex
                        (nth 0 nrgb) (nth 1 nrgb) (nth 2 nrgb))))
            (etaf-color-legible cand bg 4.5)))
         (t
          (let* ((nl (min l 0.44))
                 (nrgb (color-hsl-to-rgb h (min 0.85 (max s 0.45)) nl))
                 (cand (etaf-ext-export--rgb01-to-hex
                        (nth 0 nrgb) (nth 1 nrgb) (nth 2 nrgb))))
            (etaf-color-legible cand bg 4.5)))))))))

(defconst etaf-ext-export--svg-named-colors
  '(("white" . "#ffffff")
    ("black" . "#000000")
    ("gray" . "#808080")
    ("grey" . "#808080")
    ("silver" . "#c0c0c0")
    ("lightgray" . "#d3d3d3")
    ("lightgrey" . "#d3d3d3")
    ("darkgray" . "#a9a9a9")
    ("darkgrey" . "#a9a9a9")
    ("dimgray" . "#696969")
    ("dimgrey" . "#696969")
    ("gainsboro" . "#dcdcdc")
    ("whitesmoke" . "#f5f5f5"))
  "Common CSS named neutral colors recognized during SVG light-paper remapping.")

(defun etaf-ext-export--parse-css-color-hex (raw)
  "Convert CSS color RAW (`#rrggbb', `#rgb', `rgb(...)' or name) to `#rrggbb'."
  (save-match-data
    (let ((s (downcase (string-trim (or raw "")))))
      (cond
       ((string-match "\\`#\\([0-9a-f]\\{6\\}\\)\\'" s) s)
       ((string-match "\\`#\\([0-9a-f]\\)\\([0-9a-f]\\)\\([0-9a-f]\\)\\'" s)
        (format "#%s%s%s%s%s%s"
                (match-string 1 s) (match-string 1 s)
                (match-string 2 s) (match-string 2 s)
                (match-string 3 s) (match-string 3 s)))
       ((string-match
         "\\`rgb([ \t]*\\([0-9]+\\)[ \t]*,[ \t]*\\([0-9]+\\)[ \t]*,[ \t]*\\([0-9]+\\)[ \t]*)\\'"
         s)
        (format "#%02x%02x%02x"
                (max 0 (min 255 (string-to-number (match-string 1 s))))
                (max 0 (min 255 (string-to-number (match-string 2 s))))
                (max 0 (min 255 (string-to-number (match-string 3 s))))))
       (t (cdr (assoc s etaf-ext-export--svg-named-colors)))))))

(defun etaf-ext-export--remap-svg-token (prop tok canvas-hex)
  "Remap one CSS color token TOK for SVG property PROP against CANVAS-HEX."
  (when-let* ((raw (etaf-ext-export--parse-css-color-hex tok)))
    (cond
     ((equal raw canvas-hex) "#ffffff")
     ((string= prop "color")
      (etaf-ext-export--remap-fg-light raw "#ffffff" canvas-hex))
     ((string= prop "stroke")
      (if (< (etaf-ext-export--color-luma raw) 0.25)
          (etaf-ext-export--remap-border-light raw canvas-hex)
        (etaf-ext-export--remap-fg-light raw "#ffffff" canvas-hex)))
     ((> (etaf-ext-export--color-luma raw) 0.65)
      (etaf-ext-export--remap-fg-light raw "#ffffff" canvas-hex))
     ((< (etaf-ext-export--color-luma raw) 0.22)
      (etaf-ext-export--remap-bg-light raw canvas-hex))
     (t raw))))

(defconst etaf-ext-export--svg-color-re
  (concat
   "\\b\\(fill\\|stroke\\|color\\)\\([ \t]*[:=][ \t]*[\"']?\\)"
   "\\(#[0-9a-fA-F]\\{6\\}\\b\\|#[0-9a-fA-F]\\{3\\}\\b"
   "\\|rgb([ \t]*[0-9]+[ \t]*,[ \t]*[0-9]+[ \t]*,[ \t]*[0-9]+[ \t]*)"
   "\\|\\(?:white\\|black\\|gray\\|grey\\|silver\\|lightgray\\|lightgrey"
   "\\|darkgray\\|darkgrey\\|dimgray\\|dimgrey\\|gainsboro\\|whitesmoke\\)\\b\\)")
  "Regexp matching SVG color attributes and CSS declarations.")

(defun etaf-ext-export--remap-svg-fragment (fragment canvas-hex)
  "Remap color attributes or CSS rules inside SVG FRAGMENT against CANVAS-HEX."
  (let ((case-fold-search t))
    (replace-regexp-in-string
     etaf-ext-export--svg-color-re
     (lambda (match)
       (let* ((prop (downcase (match-string 1 match)))
              (sep (match-string 2 match))
              (tok (match-string 3 match))
              (mapped (save-match-data
                        (etaf-ext-export--remap-svg-token prop tok canvas-hex))))
         (concat prop sep (or mapped tok))))
     fragment t t)))

(defun etaf-ext-export--svg-style-open-p (tag)
  "Return non-nil when TAG is a non-self-closing opening `<style>' tag."
  (let ((case-fold-search t))
    (and (string-match-p "\\`<style\\(?:[ \t\n\r>]\\)" tag)
         (not (string-suffix-p "/>" tag)))))

(defun etaf-ext-export--remap-svg-style-body (svg-text pos canvas-hex)
  "Remap CSS inside a `<style>' block in SVG-TEXT from POS.
Return `(NEXT-POS . FRAGMENTS)' where FRAGMENTS are pushed in order."
  (let* ((case-fold-search t)
         (close (string-match "</style[ \t\n\r]*>" svg-text pos)))
    (if (null close)
        (cons (length svg-text)
              (list (etaf-ext-export--remap-svg-fragment
                     (substring svg-text pos) canvas-hex)))
      (let ((cend (match-end 0)))
        (cons cend
              (list (etaf-ext-export--remap-svg-fragment
                     (substring svg-text pos close) canvas-hex)
                    (substring svg-text close cend)))))))

(defun etaf-ext-export--remap-svg-at-lt (svg-text lt canvas-hex)
  "Process one XML tag/comment/CDATA/style block starting at LT in SVG-TEXT.
Return `(NEXT-POS . FRAGMENTS)'."
  (let ((len (length svg-text)))
    (cond
     ((string-prefix-p "<!--" (substring svg-text lt (min len (+ lt 4))))
      (let* ((end (string-search "-->" svg-text (+ lt 4)))
             (next (if end (+ end 3) len)))
        (cons next (list (substring svg-text lt next)))))
     ((string-prefix-p "<![CDATA[" (substring svg-text lt (min len (+ lt 9))))
      (let* ((end (string-search "]]>" svg-text (+ lt 9)))
             (next (if end (+ end 3) len)))
        (cons next (list (substring svg-text lt next)))))
     (t
      (let ((gt (string-search ">" svg-text lt)))
        (if (null gt)
            (cons len (list (substring svg-text lt)))
          (let* ((tag (substring svg-text lt (1+ gt)))
                 (mapped-tag (etaf-ext-export--remap-svg-fragment tag canvas-hex))
                 (next (1+ gt)))
            (if (etaf-ext-export--svg-style-open-p tag)
                (let ((step (etaf-ext-export--remap-svg-style-body
                             svg-text next canvas-hex)))
                  (cons (car step) (cons mapped-tag (cdr step))))
              (cons next (list mapped-tag))))))))))

(defun etaf-ext-export--remap-svg-light (svg-text canvas-hex)
  "Adapt dark-themed colors inside SVG-TEXT for crisp light-paper printing.
Remaps XML tag attributes and `<style>' blocks while leaving text node content
\(such as `<text>...</text>') untouched."
  (if (not (and (stringp svg-text) (etaf-ext-export--dark-p canvas-hex)))
      svg-text
    (let ((pos 0) (len (length svg-text)) (parts nil))
      (while (< pos len)
        (let ((lt (string-search "<" svg-text pos)))
          (if (null lt)
              (progn (push (substring svg-text pos) parts) (setq pos len))
            (when (> lt pos)
              (push (substring svg-text pos lt) parts))
            (let ((step (etaf-ext-export--remap-svg-at-lt
                         svg-text lt canvas-hex)))
              (dolist (frag (cdr step)) (push frag parts))
              (setq pos (car step))))))
      (apply #'concat (nreverse parts)))))

;;;; Face Resolution & Theme Mapping

(defun etaf-ext-export--flatten-face (face-spec &optional frame seen)
  "Flatten FACE-SPEC on FRAME into an ordered list of face attribute plists.
SEEN tracks visited face symbols to break `:inherit' cycles."
  (cond
   ((null face-spec) nil)
   ((symbolp face-spec)
    (when (and (facep face-spec) (not (memq face-spec seen)))
      (let ((next-seen (cons face-spec seen))
            (attrs nil)
            (inh (face-attribute face-spec :inherit frame nil)))
        (dolist (k '(:foreground :background :weight :slant :height
                                 :underline :overline :strike-through
                                 :box :extend :family))
          (let ((v (face-attribute face-spec k frame nil)))
            (unless (eq v 'unspecified)
              (setq attrs (plist-put attrs k v)))))
        (append (and attrs (list attrs))
                (when (and inh (not (eq inh 'unspecified)))
                  (etaf-ext-export--flatten-face inh frame next-seen))))))
   ((and (consp face-spec) (keywordp (car face-spec)))
    (let ((inh (plist-get face-spec :inherit)))
      (append (list face-spec)
              (when (and inh (not (eq inh 'unspecified)))
                (etaf-ext-export--flatten-face inh frame seen)))))
   ((listp face-spec)
    (cl-mapcan (lambda (f) (etaf-ext-export--flatten-face f frame seen))
               face-spec))
   (t nil)))

(defun etaf-ext-export--deco-color (spec eff-fg &optional allow-fg-sym)
  "Extract normalized hex color from face decoration SPEC using EFF-FG."
  (cond
   ((eq spec t) eff-fg)
   ((stringp spec) (or (etaf-ext-export--color-hex spec) eff-fg))
   ((consp spec)
    (let ((c (plist-get spec :color)))
      (if (and allow-fg-sym (or (null c) (eq c 'foreground-color)))
          eff-fg
        (or (etaf-ext-export--color-hex c) eff-fg))))
   (t nil)))

(defun etaf-ext-export--resolve-face (face-spec canvas-bg canvas-fg base-height
                                                &optional frame)
  "Resolve FACE-SPEC on FRAME into a style plist against CANVAS-BG/CANVAS-FG.
BASE-HEIGHT is the default face height in 1/10 pt."
  (let ((fg nil) (bg nil) (weight nil) (slant nil) (scale 1.0) (height-seen nil)
        (underline nil) (overline nil) (strike nil) (box nil)
        (extend nil) (extend-seen nil) (family nil))
    (dolist (pl (etaf-ext-export--flatten-face face-spec frame))
      (when (and (null fg) (plist-member pl :foreground))
        (setq fg (etaf-ext-export--color-hex (plist-get pl :foreground))))
      (when (and (null bg) (plist-member pl :background))
        (setq bg (etaf-ext-export--color-hex (plist-get pl :background))))
      (when (and (null weight) (plist-member pl :weight))
        (let ((w (plist-get pl :weight)))
          (unless (eq w 'unspecified) (setq weight w))))
      (when (and (null slant) (plist-member pl :slant))
        (let ((s (plist-get pl :slant)))
          (unless (eq s 'unspecified) (setq slant s))))
      (when (and (not height-seen) (plist-member pl :height))
        (let ((h (plist-get pl :height)))
          (cond
           ((integerp h)
            (setq scale (/ (float h) (float (max 60 base-height)))
                  height-seen t))
           ((floatp h) (setq scale h height-seen t)))))
      (when (and (null underline) (plist-member pl :underline))
        (let ((u (plist-get pl :underline)))
          (unless (or (null u) (eq u 'unspecified)) (setq underline u))))
      (when (and (null overline) (plist-member pl :overline))
        (let ((o (plist-get pl :overline)))
          (unless (or (null o) (eq o 'unspecified)) (setq overline o))))
      (when (and (null strike) (plist-member pl :strike-through))
        (let ((st (plist-get pl :strike-through)))
          (unless (or (null st) (eq st 'unspecified)) (setq strike st))))
      (when (and (null box) (plist-member pl :box))
        (let ((bx (plist-get pl :box)))
          (unless (or (null bx) (eq bx 'unspecified)) (setq box bx))))
      (when (and (not extend-seen) (plist-member pl :extend))
        (let ((ex (plist-get pl :extend)))
          (unless (eq ex 'unspecified)
            (setq extend (and ex t)
                  extend-seen t))))
      (when (and (null family) (stringp (plist-get pl :family)))
        (setq family (plist-get pl :family))))
    (let* ((eff-fg (or fg canvas-fg))
           (eff-bg (or bg canvas-bg))
           (box-color (etaf-ext-export--deco-color box eff-fg))
           (box-lw (cond
                    ((and (consp box) (integerp (plist-get box :line-width)))
                     (abs (plist-get box :line-width)))
                    ((and (consp box) (consp (plist-get box :line-width)))
                     (abs (car (plist-get box :line-width))))
                    (box-color 1)
                    (t 0))))
      (list :fg eff-fg
            :bg eff-bg
            :explicit-bg (and bg (not (equal bg canvas-bg)))
            :bold (memq weight '(bold extra-bold ultra-bold semi-bold demibold))
            :italic (memq slant '(italic oblique reverse-italic reverse-oblique))
            :scale (max 0.5 (min 4.0 scale))
            :underline (etaf-ext-export--deco-color underline eff-fg t)
            :underline-style (if (and (consp underline)
                                      (eq (plist-get underline :style) 'wave))
                                 'wave 'line)
            :overline (etaf-ext-export--deco-color overline eff-fg)
            :strike (etaf-ext-export--deco-color strike eff-fg)
            :box box-color
            :box-width box-lw
            :extend extend
            :family family))))

(defun etaf-ext-export--box-rule-text-p (text)
  "Return non-nil when TEXT contains only whitespace and box-drawing rules."
  (and (stringp text)
       (string-match-p "[\u2500-\u257f]" text)
       (string-match-p "\\`[ \t\u2500-\u257f]+\\'" text)))

(defun etaf-ext-export--apply-theme-to-style (style theme orig-canvas-bg
                                                    &optional rule-p)
  "Apply THEME (`current' or `light') to STYLE derived from ORIG-CANVAS-BG.
RULE-P marks pure box-drawing rules for subtle border remapping."
  (if (or (not (eq theme 'light))
          (not (etaf-ext-export--dark-p orig-canvas-bg)))
      style
    (let* ((copy (copy-sequence style))
           (bg (etaf-ext-export--remap-bg-light (plist-get style :bg)
                                                orig-canvas-bg))
           (fg (etaf-ext-export--remap-fg-light (plist-get style :fg) bg
                                                orig-canvas-bg rule-p))
           (ul (when-let* ((u (plist-get style :underline)))
                 (if (equal u (plist-get style :fg))
                     fg
                   (etaf-ext-export--remap-border-light u orig-canvas-bg))))
           (ol (when-let* ((o (plist-get style :overline)))
                 (etaf-ext-export--remap-border-light o orig-canvas-bg)))
           (st (when-let* ((s (plist-get style :strike)))
                 (etaf-ext-export--remap-fg-light s bg orig-canvas-bg)))
           (bx (when-let* ((b (plist-get style :box)))
                 (etaf-ext-export--remap-border-light b orig-canvas-bg))))
      (plist-put copy :bg bg)
      (plist-put copy :fg fg)
      (plist-put copy :underline ul)
      (plist-put copy :overline ol)
      (plist-put copy :strike st)
      (plist-put copy :box bx)
      copy)))

;;;; Display Property Parsing & Intrinsic Image Header Probing

(defun etaf-ext-export--image-display-plist (img slice raise)
  "Build normalized image display plist from IMG descriptor, SLICE and RAISE."
  (let ((props (cdr img)))
    (list :kind 'image
          :descriptor img
          :type (plist-get props :type)
          :data (plist-get props :data)
          :file (plist-get props :file)
          :img-w (plist-get props :width)
          :img-h (plist-get props :height)
          :scale (plist-get props :scale)
          :ascent (plist-get props :ascent)
          :slice slice
          :raise raise)))

(defun etaf-ext-export--parse-display (display)
  "Parse Emacs text `display' property DISPLAY into a structured plist, or nil."
  (cond
   ((null display) nil)
   ((stringp display) (list :kind 'string :text display))
   ((eq (car-safe display) 'space)
    (let* ((w (plist-get (cdr display) :width))
           (h (plist-get (cdr display) :height))
           (a (plist-get (cdr display) :align-to))
           (h-px (when (and (consp h) (numberp (car h))) (float (car h)))))
      (cond
       ((and (consp w) (numberp (car w)))
        (list :kind 'space :px (float (car w)) :height-px h-px))
       ((numberp w)
        (list :kind 'space :cols (float w) :height-px h-px))
       (a (list :kind 'align-to :spec a :height-px h-px))
       (t (list :kind 'space :cols 1.0 :height-px h-px)))))
   ((eq (car-safe display) 'raise)
    (list :kind 'raise
          :factor (if (numberp (cadr display)) (float (cadr display)) 0.0)))
   ((eq (car-safe display) 'height)
    (list :kind 'height
          :factor (if (numberp (cadr display)) (float (cadr display)) 1.0)))
   ((eq (car-safe display) 'image)
    (etaf-ext-export--image-display-plist display nil nil))
   ((and (consp display) (listp (car display)))
    (let ((img nil) (slice nil) (raise nil) (height nil))
      (dolist (item display)
        (pcase (car-safe item)
          ('image (setq img item))
          ('slice (setq slice (cdr item)))
          ('raise (when (numberp (cadr item)) (setq raise (float (cadr item)))))
          ('height (when (numberp (cadr item))
                     (setq height (float (cadr item)))))))
      (cond
       (img (etaf-ext-export--image-display-plist img slice raise))
       ((or raise height)
        (list :kind 'text-mod :raise (or raise 0.0) :height height))
       (t nil))))
   (t nil)))

(defun etaf-ext-export--image-bytes (spec)
  "Return `(TYPE . BYTES)' for image SPEC, or nil when unreadable."
  (let* ((type (plist-get spec :type))
         (data (plist-get spec :data))
         (file (plist-get spec :file))
         (bytes (cond
                 ((stringp data) data)
                 ((and (stringp file) (file-readable-p file))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string)))
                 (t nil)))
         (eff-type (or type
                       (and (stringp file)
                            (pcase (downcase (or (file-name-extension file) ""))
                              ("svg" 'svg)
                              ("png" 'png)
                              ((or "jpg" "jpeg") 'jpeg)
                              ("gif" 'gif)
                              ("webp" 'webp)
                              (_ nil))))))
    (when (and bytes (not (string-empty-p bytes)))
      (when (and (null eff-type)
                 (string-match-p "<svg\\b"
                                 (substring bytes 0 (min 512 (length bytes)))))
        (setq eff-type 'svg))
      (cons (or eff-type 'png) bytes))))

(defun etaf-ext-export--parse-svg-length (val)
  "Parse positive numeric pixel/unit length from SVG attribute VAL, or nil."
  (when (and (stringp val)
             (not (string-match-p "%" val))
             (string-match "\\`[ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)" val))
    (let ((n (string-to-number (match-string 1 val))))
      (when (> n 0) (float n)))))

(defun etaf-ext-export--intrinsic-svg-size (bytes)
  "Parse intrinsic `(WIDTH . HEIGHT)' floats from SVG BYTES, or nil."
  (let* ((head (if (multibyte-string-p bytes)
                   (substring bytes 0 (min 2048 (length bytes)))
                 (decode-coding-string
                  (substring bytes 0 (min 2048 (length bytes))) 'utf-8 t))))
    (when (string-match "<svg\\([^>]*\\)>" head)
      (let* ((attrs (match-string 1 head))
             (get-attr
              (lambda (name)
                (let ((case-fold-search nil)
                      (re (format "\\b%s[ \t\n]*=[ \t\n]*\\(?:\"\\([^\"]*\\)\"\\|'\\([^']*\\)'\\)"
                                  (regexp-quote name))))
                  (when (string-match re attrs)
                    (or (match-string 1 attrs) (match-string 2 attrs))))))
             (w (etaf-ext-export--parse-svg-length (funcall get-attr "width")))
             (h (etaf-ext-export--parse-svg-length (funcall get-attr "height")))
             (vb (funcall get-attr "viewBox")))
        (when (and (or (null w) (null h)) (stringp vb))
          (let ((nums (mapcar #'string-to-number
                              (split-string (string-trim vb) "[ \t,]+" t))))
            (when (= (length nums) 4)
              (unless w (setq w (float (nth 2 nums))))
              (unless h (setq h (float (nth 3 nums)))))))
        (when (and w h (> w 0) (> h 0))
          (cons w h))))))

(defun etaf-ext-export--u16-be (bytes idx)
  "Read unsigned 16-bit big-endian integer from BYTES at IDX."
  (+ (ash (aref bytes idx) 8) (aref bytes (1+ idx))))

(defun etaf-ext-export--intrinsic-jpeg-size (bytes)
  "Parse intrinsic `(WIDTH . HEIGHT)' floats from JPEG BYTES, or nil."
  (when (and (>= (length bytes) 4)
             (= (aref bytes 0) #xff) (= (aref bytes 1) #xd8))
    (let ((i 2) (len (length bytes)) (found nil))
      (while (and (< (+ i 9) len) (null found))
        (if (/= (aref bytes i) #xff)
            (setq i (1+ i))
          (while (and (< i len) (= (aref bytes i) #xff))
            (setq i (1+ i)))
          (when (< i len)
            (let ((marker (aref bytes i)))
              (setq i (1+ i))
              (cond
               ((memq marker '(#xc0 #xc1 #xc2 #xc3 #xc5 #xc6 #xc7
                                    #xc9 #xca #xcb #xcd #xce #xcf))
                (when (< (+ i 6) len)
                  (let ((h (etaf-ext-export--u16-be bytes (+ i 3)))
                        (w (etaf-ext-export--u16-be bytes (+ i 5))))
                    (when (and (> w 0) (> h 0))
                      (setq found (cons (float w) (float h)))))))
               ((or (memq marker '(#xd8 #xd9 #x01)) (<= #xd0 marker #xd7)) nil)
               ((< (+ i 1) len)
                (setq i (+ i (max 2 (etaf-ext-export--u16-be bytes i)))))
               (t (setq i len)))))))
      found)))

(defun etaf-ext-export--intrinsic-webp-size (bytes)
  "Parse intrinsic `(WIDTH . HEIGHT)' floats from WebP BYTES, or nil."
  (when (and (>= (length bytes) 30)
             (string-prefix-p "RIFF" bytes)
             (string= (substring bytes 8 12) "WEBP"))
    (let ((chunk (substring bytes 12 16)))
      (cond
       ((and (string= chunk "VP8X") (>= (length bytes) 30))
        (let ((w (1+ (+ (aref bytes 24) (ash (aref bytes 25) 8)
                        (ash (aref bytes 26) 16))))
              (h (1+ (+ (aref bytes 27) (ash (aref bytes 28) 8)
                        (ash (aref bytes 29) 16)))))
          (cons (float w) (float h))))
       ((and (string= chunk "VP8 ") (>= (length bytes) 30)
             (= (aref bytes 23) #x9d) (= (aref bytes 24) #x01)
             (= (aref bytes 25) #x2a))
        (let ((w (logand (+ (aref bytes 26) (ash (aref bytes 27) 8)) #x3fff))
              (h (logand (+ (aref bytes 28) (ash (aref bytes 29) 8)) #x3fff)))
          (when (and (> w 0) (> h 0)) (cons (float w) (float h)))))
       ((and (string= chunk "VP8L") (>= (length bytes) 25)
             (= (aref bytes 20) #x2f))
        (let* ((b0 (aref bytes 21)) (b1 (aref bytes 22))
               (b2 (aref bytes 23)) (b3 (aref bytes 24))
               (w (1+ (logior b0 (ash (logand b1 #x3f) 8))))
               (h (1+ (logior (ash b1 -6) (ash b2 2)
                              (ash (logand b3 #x0f) 10)))))
          (cons (float w) (float h))))))))

(defun etaf-ext-export--intrinsic-image-size (type bytes)
  "Return intrinsic `(WIDTH . HEIGHT)' floats from image TYPE and BYTES."
  (when (and (stringp bytes) (> (length bytes) 0))
    (pcase type
      ('svg (etaf-ext-export--intrinsic-svg-size bytes))
      ('png
       (when (and (>= (length bytes) 24)
                  (= (aref bytes 0) #x89) (= (aref bytes 1) ?P)
                  (= (aref bytes 2) ?N) (= (aref bytes 3) ?G))
         (let ((w (+ (ash (aref bytes 16) 24) (ash (aref bytes 17) 16)
                     (ash (aref bytes 18) 8) (aref bytes 19)))
               (h (+ (ash (aref bytes 20) 24) (ash (aref bytes 21) 16)
                     (ash (aref bytes 22) 8) (aref bytes 23))))
           (when (and (> w 0) (> h 0)) (cons (float w) (float h))))))
      ('gif
       (when (and (>= (length bytes) 10)
                  (or (string-prefix-p "GIF87a" bytes)
                      (string-prefix-p "GIF89a" bytes)))
         (let ((w (+ (aref bytes 6) (ash (aref bytes 7) 8)))
               (h (+ (aref bytes 8) (ash (aref bytes 9) 8))))
           (when (and (> w 0) (> h 0)) (cons (float w) (float h))))))
      ('jpeg (etaf-ext-export--intrinsic-jpeg-size bytes))
      ('webp (etaf-ext-export--intrinsic-webp-size bytes))
      (_ nil))))

(provide 'etaf-ext-export-color)
;;; etaf-ext-export-color.el ends here
