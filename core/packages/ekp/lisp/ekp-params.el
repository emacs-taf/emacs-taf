;;; ekp-params.el --- Parameters, caches, and shared metrics for EKP -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Public customization options, spacing parameters, measurement cache,
;; and low-level property/context helpers shared across EKP modules.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ekp-text-metrics)

(defgroup ekp nil
  "Knuth-Plass optimal line breaking with CJK support."
  :group 'text
  :prefix "ekp-"
  :link '(url-link "https://github.com/emacs-taf/etaf"))

(define-error 'ekp-backend-contract-error
  "Malformed C backend result")

;;;; Safe-value Predicates

(defun ekp--safe-break-policy-value-p (value)
  "Return non-nil when VALUE is a documented break-policy value."
  (memq value '(normal no-hyphen no-break)))

(defun ekp--safe-hyphenation-value-p (value)
  "Return non-nil when VALUE is a documented hyphenation value."
  (memq value '(auto on off)))

(defun ekp--safe-token-break-policies-p (value)
  "Return non-nil when VALUE is a safe token-policy alist."
  (and (proper-list-p value)
       (seq-every-p
        (lambda (entry)
          (and (consp entry)
               (memq (car entry) '(url path identifier number-unit))
               (ekp--safe-break-policy-value-p (cdr entry))))
        value)))

(defun ekp--safe-emergency-stretch-pixel-p (value)
  "Return non-nil when VALUE is a safe emergency-stretch setting."
  (or (null value) (and (integerp value) (>= value 0))))

;;;; Policy & Language Options

(defcustom ekp-inline-code-policy 'no-hyphen
  "Default break policy for automatic inline code spans.
`normal' uses ordinary breaks and hyphenation.  `no-hyphen' keeps
ordinary legal breaks but suppresses discretionary dictionary
hyphens.  `no-break' makes fitting automatic spans rigid; overwide
automatic spans downgrade to `no-hyphen'.  This option does not
affect explicit `ekp-no-break' regions."
  :type '(choice (const normal) (const no-hyphen) (const no-break))
  :safe #'ekp--safe-break-policy-value-p
  :group 'ekp)

(defcustom ekp-hyphenation 'auto
  "Global discretionary hyphenation policy.
`auto' and `on' use the configured dictionary when available;
missing dictionaries disable hyphenation without signaling.
`off' disables discretionary hyphenation."
  :type '(choice (const auto) (const on) (const off))
  :safe #'ekp--safe-hyphenation-value-p
  :group 'ekp)

(defcustom ekp-token-break-policies
  '((url . no-hyphen)
    (path . no-hyphen)
    (identifier . no-hyphen)
    (number-unit . no-break))
  "Break policies for bounded automatic token classifiers."
  :type '(alist :key-type (choice (const url) (const path)
                                  (const identifier) (const number-unit))
                :value-type (choice (const normal) (const no-hyphen)
                                    (const no-break)))
  :safe #'ekp--safe-token-break-policies-p
  :group 'ekp)

(defcustom ekp-number-unit-suffixes
  '("%" "‰" "°C" "°F" "px" "pt" "pc" "em" "rem" "ms" "s" "min" "h"
    "Hz" "kHz" "MHz" "GHz" "B" "KB" "MB" "GB" "TB" "KiB" "MiB"
    "GiB" "TiB" "μm" "mm" "cm" "m" "km" "mg" "g" "kg")
  "Exact suffixes recognized by the compact number-unit classifier."
  :type '(repeat string)
  :safe (lambda (value)
          (and (proper-list-p value) (seq-every-p #'stringp value)))
  :group 'ekp)

(defcustom ekp-kinsoku-profile 'common
  "Kinsoku profile used when compiling paragraph break permissions."
  :type '(choice (const common) (const zh) (const ja)
                 (const off) (const custom))
  :safe (lambda (value) (memq value '(common zh ja off custom)))
  :group 'ekp)

(defcustom ekp-cjk-no-line-start-extra ""
  "Custom/Japanese CJK letters that must not start a line.
Used only by the `custom' kinsoku profile.  The `ja' profile uses
an immutable built-in Japanese addition set."
  :type 'string
  :safe #'stringp
  :group 'ekp)

(defcustom ekp-cjk-no-line-end-extra ""
  "Custom CJK characters that must not end a line.
Used only by the `custom' kinsoku profile."
  :type 'string
  :safe #'stringp
  :group 'ekp)

(defcustom ekp-overlong-token-policy 'emergency
  "Policy for ordinary non-CJK tokens wider than the measure."
  :type '(choice (const emergency) (const overflow) (const natural))
  :safe (lambda (value) (memq value '(emergency overflow natural)))
  :group 'ekp)

(defcustom ekp-latin-lang "en_US"
  "Language code for hyphenation (e.g., \"en_US\", \"de_DE\")."
  :type 'string
  :group 'ekp)

(defcustom ekp-use-c-module t
  "When non-nil, use C dynamic module for DP computation if available.
The C module provides significant performance improvement for large texts.
Set to nil to force pure Elisp implementation."
  :type 'boolean
  :group 'ekp)

(defcustom ekp-para-cache-limit 256
  "Maximum number of cached paragraphs.
When exceeded, the whole paragraph cache is flushed (cheap to rebuild)."
  :type 'natnum
  :group 'ekp)

;;;; K-P Algorithm & Typography Options

(defcustom ekp-default-cws-stretch-pixel 2
  "Max stretched pixel of whitespace between CJK chars."
  :type 'natnum
  :group 'ekp)

(defcustom ekp-line-penalty 10
  "Penalty for each line break.  Higher = fewer lines.  Default 10."
  :type 'number
  :group 'ekp)

(defcustom ekp-hyphen-penalty 50
  "Penalty for hyphenated breaks.  Higher = avoid hyphenation.  Default 50.
Note: added to demerits as penalty², following the K-P formula."
  :type 'number
  :group 'ekp)

(defcustom ekp-adjacent-fitness-penalty 100
  "Penalty when adjacent lines differ in tightness by >1 class."
  :type 'number
  :group 'ekp)

(defcustom ekp-consecutive-hyphen-penalty 100
  "Base penalty multiplier for consecutive hyphenated lines.
Actual penalty = this × count², encouraging spread of hyphens."
  :type 'number
  :group 'ekp)

(defcustom ekp-last-line-short-penalty 50
  "Penalty multiplier for underfilled last lines.
Applied as: this × (1 - fill-ratio) when fill < `ekp-last-line-min-ratio'."
  :type 'number
  :group 'ekp)

(defcustom ekp-last-line-min-ratio 0.5
  "Minimum fill ratio for last line (0.0-1.0)."
  :type 'float
  :group 'ekp)

(defcustom ekp-alignment 'justify
  "Paragraph alignment mode.
`justify'      — flush both edges (default)
`ragged-right' — natural spacing, lines end ragged on the right
`ragged-left'  — natural spacing, lines start ragged on the left
`center'       — natural spacing, both edges share the leftover
Non-justify modes keep inter-word glue rigid; the K-P optimizer still
picks breaks that minimize raggedness within
`ekp-ragged-stretch-pixel' per line."
  :type '(choice (const :tag "Justify (flush both edges)" justify)
                 (const :tag "Ragged right" ragged-right)
                 (const :tag "Ragged left" ragged-left)
                 (const :tag "Center" center))
  :group 'ekp)

(defcustom ekp-ragged-stretch-pixel nil
  "Per-line end-of-line flexibility (pixels) for non-justify alignment.
This is what a ragged line may fall short of the target width without
badness reaching infinity (like \\raggedright with a finite \\rightskip
stretch).  nil derives 8× the Latin word-space ideal (≈2 em)."
  :type '(choice (const :tag "Auto (≈2 em)" nil) natnum)
  :group 'ekp)

(defcustom ekp-emergency-stretch-pixel nil
  "Fixed final-pass emergency stretch budget in pixels.
nil derives a display-context-local value from the current font metrics.
The value is a paragraph setting, not a fraction of the candidate line
width; the strict DP pass uses zero and the final pass uses this fixed
budget with ordinary badness, fitness, and demerits."
  :type '(choice (const :tag "Auto (3 em)" nil) natnum)
  :safe #'ekp--safe-emergency-stretch-pixel-p
  :group 'ekp)

(defcustom ekp-protrusion nil
  "Non-nil enables right-edge character protrusion (hanging punctuation).
A line ending in punctuation lets part of that glyph hang past the
flush edge, per `ekp-protrusion-ratios' — CLREQ line-end punctuation
squeeze and microtype-style hanging periods/hyphens in one mechanism.
Left-edge protrusion is not implemented: Emacs cannot render text
before the line origin.  Buffer integration reserves the protrusion
width in its layout when enabled."
  :type 'boolean
  :group 'ekp)

(defcustom ekp-protrusion-ratios
  '((cjk-close . 0.5) (latin-close . 0.5) (hyphen . 1.0))
  "Alist CLASS → RATIO of the glyph width allowed to protrude.
`cjk-close': fullwidth closers (。、」); 0.5 hangs exactly the
whitespace half of the glyph — visually equivalent to CLREQ line-end
compression.  `latin-close': closing punctuation ending a word
\(period, comma, quotes).  `hyphen': the soft hyphen inserted at a break."
  :type '(alist :key-type (choice (const cjk-close)
                                  (const latin-close)
                                  (const hyphen))
                :value-type float)
  :group 'ekp)

(defcustom ekp-parshape nil
  "Per-line layout, as a sequence of (INDENT . WIDTH) cons cells.
Line i (0-based) uses element i; lines beyond the last element reuse
it (like TeX \\parshape).  INDENT is the left offset in pixels,
WIDTH the text width — the rendered line occupies INDENT + WIDTH.
Line-number-dependent widths require the (position × line-count) DP,
so this is Elisp-only: the C module is bypassed while set."
  :type '(choice (const :tag "Off" nil) sexp)
  :group 'ekp)

(defcustom ekp-first-line-indent nil
  "First-line indentation: pixels, or t for 2 em of the paragraph font.
Sugar for the common CJK paragraph convention; ignored when
`ekp-parshape' is set."
  :type '(choice (const :tag "Off" nil)
                 (const :tag "2 em" t)
                 natnum)
  :group 'ekp)

(defcustom ekp-looseness 0
  "Target line count offset: 0=optimal, +1=looser (more lines), -1=tighter.
When non-zero, a full (position × line-count) dynamic program is run
and the path whose line count is closest to (optimal + looseness) with
the lowest demerits is selected.  Only supported by the Elisp engine;
when non-zero the C module is bypassed automatically."
  :type 'integer
  :group 'ekp)

;;;; Glue Parameters

(defvar ekp--lws-ideal-pixel nil "Ideal Latin word spacing (pixels).")
(defvar ekp--lws-stretch-pixel nil "Max stretch for Latin spacing.")
(defvar ekp--lws-shrink-pixel nil "Max shrink for Latin spacing.")
(defvar ekp--mws-ideal-pixel nil "Ideal mixed (Latin-CJK) spacing.")
(defvar ekp--mws-stretch-pixel nil "Max stretch for mixed spacing.")
(defvar ekp--mws-shrink-pixel nil "Max shrink for mixed spacing.")
(defvar ekp--cws-ideal-pixel nil "Ideal CJK character spacing.")
(defvar ekp--cws-stretch-pixel nil "Max stretch for CJK spacing.")
(defvar ekp--cws-shrink-pixel nil "Max shrink for CJK spacing.")

(defvar ekp--lws-max-pixel nil)
(defvar ekp--lws-min-pixel nil)
(defvar ekp--mws-max-pixel nil)
(defvar ekp--mws-min-pixel nil)
(defvar ekp--cws-max-pixel nil)
(defvar ekp--cws-min-pixel nil)

(defvar ekp--params-explicit nil
  "Non-nil after `ekp-param-set' has been called.
Spacing parameters then persist until `ekp-param-reset'; when nil,
defaults are derived from each string.")

(defvar ekp--last-para nil
  "Fast path for the most recently resolved paragraph: (STRING KEY PARA).")

(defvar ekp--allow-native-live-append nil
  "Non-nil when auto live append may use a loaded native DP module.")

(defvar ekp--policy-measure nil
  "Current measure available to width-dependent policy compilation.")

(defun ekp--params-set-p ()
  "Return non-nil if all spacing parameters are set."
  (and ekp--lws-ideal-pixel ekp--lws-stretch-pixel ekp--lws-shrink-pixel
       ekp--mws-ideal-pixel ekp--mws-stretch-pixel ekp--mws-shrink-pixel
       ekp--cws-ideal-pixel ekp--cws-stretch-pixel ekp--cws-shrink-pixel))

(defun ekp--spacing-signature ()
  "Return the spacing inputs that determine paragraph preprocessing."
  (if (and ekp--params-explicit (ekp--params-set-p))
      (list ekp--lws-ideal-pixel ekp--lws-stretch-pixel
            ekp--lws-shrink-pixel ekp--mws-ideal-pixel
            ekp--mws-stretch-pixel ekp--mws-shrink-pixel
            ekp--cws-ideal-pixel ekp--cws-stretch-pixel
            ekp--cws-shrink-pixel)
    (cons 'auto ekp-default-cws-stretch-pixel)))

(defun ekp--param-apply (lws-i lws-+ lws-- mws-i mws-+ mws-- cws-i cws-+ cws--)
  "Set the nine spacing variables and derived limits (internal).
The nine pixel arguments are ideal/stretch/shrink per glue class:
LWS-I LWS-+ LWS-- for Latin word space, MWS-I MWS-+ MWS-- for mixed
Latin-CJK, and CWS-I CWS-+ CWS-- for CJK."
  (setq ekp--lws-ideal-pixel lws-i ekp--lws-stretch-pixel lws-+
        ekp--lws-shrink-pixel lws-- ekp--mws-ideal-pixel mws-i
        ekp--mws-stretch-pixel mws-+ ekp--mws-shrink-pixel mws--
        ekp--cws-ideal-pixel cws-i ekp--cws-stretch-pixel cws-+
        ekp--cws-shrink-pixel cws--)
  (unless (ekp--params-set-p)
    (error "All spacing parameters must be non-nil"))
  (setq ekp--lws-max-pixel (+ lws-i lws-+) ekp--lws-min-pixel (- lws-i lws--)
        ekp--mws-max-pixel (+ mws-i mws-+) ekp--mws-min-pixel (- mws-i mws--)
        ekp--cws-max-pixel (+ cws-i cws-+) ekp--cws-min-pixel (- cws-i cws--))
  (setq ekp--last-para nil))

(defun ekp-param-set (lws-i lws-+ lws-- mws-i mws-+ mws-- cws-i cws-+ cws--)
  "Set all spacing parameters explicitly; persist until `ekp-param-reset'.
The nine pixel values, in order, are LWS-I LWS-+ LWS-- MWS-I MWS-+
MWS-- CWS-I CWS-+ CWS--: ideal, stretch (+) and shrink (-) for the
Latin (LWS), mixed (MWS) and CJK (CWS) word spaces."
  (dolist (val (list lws-i lws-+ lws-- mws-i mws-+ mws-- cws-i cws-+ cws--))
    (unless (natnump val)
      (user-error "Spacing parameter must be a nonnegative integer, got %S"
                  val)))
  (when (or (> lws-- lws-i) (> mws-- mws-i) (> cws-- cws-i))
    (user-error
     "Spacing shrink must not exceed ideal (LWS %d/%d, MWS %d/%d, CWS %d/%d)"
     lws-- lws-i mws-- mws-i cws-- cws-i))
  (ekp--param-apply lws-i lws-+ lws-- mws-i mws-+ mws-- cws-i cws-+ cws--)
  (setq ekp--params-explicit t))

;;;###autoload
(defun ekp-param-reset ()
  "Clear explicit spacing parameters; defaults are derived per string again."
  (interactive)
  (setq ekp--params-explicit nil)
  (setq ekp--lws-ideal-pixel nil ekp--lws-stretch-pixel nil
        ekp--lws-shrink-pixel nil ekp--mws-ideal-pixel nil
        ekp--mws-stretch-pixel nil ekp--mws-shrink-pixel nil
        ekp--cws-ideal-pixel nil ekp--cws-stretch-pixel nil
        ekp--cws-shrink-pixel nil)
  (setq ekp--last-para nil))

(defun ekp--glue-ideal-pixel (type)
  "Return the ideal glue pixel width for glue TYPE."
  (cond ((or (null type) (eq 'nws type)) 0)
        ((eq 'lws type) ekp--lws-ideal-pixel)
        ((eq 'mws type) ekp--mws-ideal-pixel)
        ((eq 'cws type) ekp--cws-ideal-pixel)))

(defun ekp--glue-min-pixel (type)
  "Return the minimum glue pixel width for glue TYPE."
  (cond ((or (null type) (eq 'nws type)) 0)
        ((eq 'lws type) ekp--lws-min-pixel)
        ((eq 'mws type) ekp--mws-min-pixel)
        ((eq 'cws type) ekp--cws-min-pixel)))

(defun ekp--glue-max-pixel (type)
  "Return the maximum glue pixel width for glue TYPE."
  (cond ((or (null type) (eq 'nws type)) 0)
        ((eq 'lws type) ekp--lws-max-pixel)
        ((eq 'mws type) ekp--mws-max-pixel)
        ((eq 'cws type) ekp--cws-max-pixel)))

;;;; Shared Value, Property, and Width Helpers

(defconst ekp--private-policy-properties
  '(ekp--break-policy ekp--hyphenation ekp--literal-spacing
    ekp--policy-provenance ekp--automatic-no-break ekp--resolved-policy
    ekp--no-hyphen ekp--token-category ekp--downgraded-no-break
    ekp--face-break-policy)
  "Implementation-private properties used only during analysis.")

(defconst ekp--key-ignored-props '(fontified jit-lock-defer-multiline)
  "Text properties that never affect layout and churn constantly.")

(defvar ekp--box-width-cache (make-hash-table :test 'equal :size 4096)
  "Global measurement cache: box key → pixel width.")

(defvar ekp--box-width-cache-limit 65536
  "Entry cap for `ekp--box-width-cache'; the cache is flushed beyond it.")

(defvar ekp--glue-string-cache (make-hash-table :test 'eql)
  "PIXEL → shared glue string for empty payloads (pure, shareable).")

(defvar ekp--glue-space-string-cache (make-hash-table :test 'eql)
  "PIXEL → shared glue string for a plain single-space payload.")

(defconst ekp--glue-string-cache-limit 4096
  "Entry cap for glue string caches before flushing.")

(defun ekp--copy-layout-context-value (value)
  "Return a consumer-owned copy of layout context VALUE."
  (cond
   ((stringp value)
    (copy-sequence value))
   ((vectorp value)
    (let ((copy (copy-sequence value)))
      (dotimes (i (length copy))
        (aset copy i (ekp--copy-layout-context-value (aref copy i))))
      copy))
   ((consp value)
    (cons (ekp--copy-layout-context-value (car value))
          (ekp--copy-layout-context-value (cdr value))))
   (t value)))

(defun ekp--strip-private-policy-properties (string)
  "Remove implementation-private policy properties from STRING."
  (remove-text-properties
   0 (length string)
   (apply #'append (mapcar (lambda (prop) (list prop nil))
                           ekp--private-policy-properties))
   string)
  string)

(defun ekp--private-policy-properties-p (string)
  "Return non-nil when STRING carries implementation-private policy properties."
  (catch 'found
    (dolist (interval (object-intervals string))
      (let ((properties (nth 2 interval)))
        (dolist (property ekp--private-policy-properties)
          (when (plist-member properties property)
            (throw 'found t)))))
    nil))

(defun ekp--clean-private-policy-source (string)
  "Return STRING without private policy properties, copying only when needed."
  (if (ekp--private-policy-properties-p string)
      (ekp--strip-private-policy-properties (copy-sequence string))
    string))

(defun ekp--key-intervals (string)
  "Property intervals of STRING with volatile bookkeeping removed.
Like `object-intervals', minus `ekp--key-ignored-props'; intervals
left with no properties are dropped entirely."
  (let (out)
    (dolist (iv (object-intervals string))
      (let ((plist (nth 2 iv)) filtered)
        (while plist
          (unless (memq (car plist) ekp--key-ignored-props)
            (push (car plist) filtered)
            (push (cadr plist) filtered))
          (setq plist (cddr plist)))
        (when filtered
          (let ((start (nth 0 iv))
                (end (nth 1 iv))
                (props (nreverse filtered)))
            (if (and out (= (nth 1 (car out)) start)
                     (equal (nth 2 (car out)) props))
                (setcar (cdr (car out)) end)
              (push (list start end props) out))))))
    (nreverse out)))

(defun ekp--display-frame ()
  "Return the frame whose metrics govern the current buffer."
  (let ((win (if (eq (window-buffer (selected-window)) (current-buffer))
                 (selected-window)
               (or (get-buffer-window (current-buffer) t)
                   (selected-window)))))
    (if (window-live-p win)
        (window-frame win)
      (selected-frame))))

(defun ekp--effective-metric-frame (raw-frame ws font height)
  "Return parent frame when child RAW-FRAME shares WS, FONT, and HEIGHT."
  (let ((parent (and ws (frame-parent raw-frame))))
    (if (and parent
             (frame-live-p parent)
             (eq (window-system parent) ws)
             (equal (frame-parameter parent 'font) font)
             (equal (face-attribute 'default :height parent) height))
        parent
      raw-frame)))

(defun ekp--width-context ()
  "Return an immutable display-metric fingerprint for box measurement.
Captures frame, window-system, font, default face height, cell width,
text-scale amount, face remapping, tab width, and display table so
scaled or multi-frame buffers never receive stale cached pixel widths."
  (let* ((raw-frame (ekp--display-frame))
         (ws (window-system raw-frame))
         (font (and ws (frame-parameter raw-frame 'font)))
         (height (and ws (face-attribute 'default :height raw-frame)))
         (frame (ekp--effective-metric-frame raw-frame ws font height))
         (char-w (frame-char-width frame)) ; frame metric
         (scale (and (boundp 'text-scale-mode-amount)
                     text-scale-mode-amount))
         (remap (and face-remapping-alist
                     (copy-tree face-remapping-alist))))
    (list frame ws font height char-w scale remap
          tab-width buffer-display-table)))

(defun ekp--measured-width (str)
  "Return pixel width of STR in the current display context, cached."
  (let* ((source (ekp--clean-private-policy-source str))
         (ivs (ekp--key-intervals source))
         (ctx (ekp--width-context))
         (key (list source ivs ctx)))
    (or (gethash key ekp--box-width-cache)
        (progn
          (when (>= (hash-table-count ekp--box-width-cache)
                    ekp--box-width-cache-limit)
            (clrhash ekp--box-width-cache))
          (puthash key (ekp--tm-string-pixel-width source)
                   ekp--box-width-cache)))))

(defun ekp--resolved-emergency-stretch-pixel ()
  "Return the fixed final-pass emergency stretch budget in pixels."
  (or ekp-emergency-stretch-pixel
      (* 3 (max 1 (ekp--measured-width "M")))))

(defun ekp--policy-signature ()
  "Return public policy inputs that affect paragraph construction."
  (ekp--copy-layout-context-value
   (list ekp-inline-code-policy ekp-hyphenation
         ekp-token-break-policies ekp-number-unit-suffixes
         ekp-kinsoku-profile ekp-cjk-no-line-start-extra
         ekp-cjk-no-line-end-extra ekp-overlong-token-policy)))

(defun ekp--validate-width (line-pixel)
  "Signal a user error unless LINE-PIXEL is a positive integer."
  (unless (and (integerp line-pixel) (> line-pixel 0))
    (user-error "Line width must be a positive integer, got %S"
                line-pixel)))

(defun ekp--make-text-property-default-nonsticky (property)
  "Make PROPERTY nonsticky by default in every buffer."
  (let ((defaults (copy-tree
                   (default-toplevel-value
                    'text-property-default-nonsticky))))
    (setf (alist-get property defaults) t)
    (set-default-toplevel-value 'text-property-default-nonsticky defaults)))

(provide 'ekp-params)

;;; ekp-params.el ends here
