;;; etaf-doc-theme.el --- Shared document palettes, color metrics and pulse helper -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared palette construction, dual-theme plist/alist normalization, host-face
;; theme derivation, color helpers, display cell metrics and source-line
;; highlight pulse shared across ETAF document applications (`etaf-org',
;; `etaf-md', `zettel', `tabella').

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'etaf)

(defun etaf-doc-theme-hex-color (color)
  "Return COLOR as `#rrggbb', or COLOR unchanged when it does not resolve."
  (cond
   ((and (stringp color) (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color))
    color)
   ((when-let* ((e (and (stringp color)
                        (assoc-string color color-name-rgb-alist t))))
      (apply #'format "#%02x%02x%02x"
             (mapcar (lambda (v) (ash v -8)) (cl-subseq (cdr e) 0 3)))))
   (t color)))

(defun etaf-doc-theme-mix-color (base overlay weight)
  "Return BASE mixed toward OVERLAY by WEIGHT (0 to 1) as `#rrggbb'."
  (etaf-color-mix (etaf-doc-theme-hex-color base)
                  (etaf-doc-theme-hex-color overlay)
                  weight))

(defun etaf-doc-theme-contrast-ratio (first second)
  "Return the WCAG contrast ratio between FIRST and SECOND, or nil."
  (let ((r (etaf-color-contrast (etaf-doc-theme-hex-color first)
                                (etaf-doc-theme-hex-color second))))
    (and (> r 0) r)))

(defun etaf-doc-theme--raw-get (palette key)
  "Read raw KEY directly from PALETTE (alist or plist), or return nil."
  (when (consp palette)
    (if (keywordp (car palette))
        (plist-get palette key)
      (cdr (assq key palette)))))

(defun etaf-doc-theme--dual-p (palette)
  "Return non-nil when PALETTE carries dual-theme surface or ink keys."
  (and (consp palette)
       (or (etaf-doc-theme--raw-get palette :ink-1)
           (etaf-doc-theme--raw-get palette :ink-2)
           (etaf-doc-theme--raw-get palette :surface-0)
           (etaf-doc-theme--raw-get palette :surface-1)
           (etaf-doc-theme--raw-get palette :canvas)
           (etaf-doc-theme--raw-get palette :border-1))
       t))

(defun etaf-doc-theme--derive-dual-role (palette key)
  "Derive semantic document role KEY from dual-theme PALETTE, or nil."
  (let* ((raw (lambda (k) (etaf-doc-theme--raw-get palette k)))
         (bg (or (funcall raw :bg) (funcall raw :surface-0)
                 (funcall raw :canvas) (funcall raw :page) "#ffffff"))
         (ink (or (funcall raw :ink) (funcall raw :ink-1)
                  (funcall raw :fg) "#1f2328"))
         (muted (or (funcall raw :muted) (funcall raw :ink-2)
                    (etaf-doc-theme-mix-color ink bg 0.42)))
         (faint (or (funcall raw :faint) (funcall raw :ink-3)
                    (funcall raw :dim) muted))
         (bdr (or (funcall raw :border) (funcall raw :border-1)
                  (funcall raw :line) (funcall raw :border-subtle)
                  (etaf-doc-theme-mix-color bg ink 0.16)))
         (s1 (or (funcall raw :panel) (funcall raw :surface-1)
                 (funcall raw :surface)
                 (etaf-doc-theme-mix-color bg ink 0.05)))
         (s2 (or (funcall raw :panel2) (funcall raw :surface-2)
                 (funcall raw :surface2) (funcall raw :sunken)
                 (etaf-doc-theme-mix-color bg ink 0.09)))
         (acc (or (funcall raw :accent) "#0969da"))
         (asoft (or (funcall raw :accent-soft)
                    (etaf-doc-theme-mix-color bg acc 0.14)))
         (ok (or (funcall raw :ok) (funcall raw :success) "#1a7f37"))
         (warn (or (funcall raw :warn) (funcall raw :warning) "#9a6700"))
         (danger (or (funcall raw :danger) "#cf222e"))
         (imp (or (funcall raw :important) (funcall raw :violet) "#8250df")))
    (pcase key
      ((or :bg :canvas :surface-0 :page) bg)
      ((or :ink :ink-1 :fg :heading) ink)
      ((or :muted :ink-2 :hold) muted)
      ((or :faint :ink-3 :dim) faint)
      ((or :panel :surface-1 :surface :code-bg) s1)
      ((or :panel2 :surface-2 :surface2 :sunken :tag-bg) s2)
      ((or :border :border-1 :line :rule) bdr)
      (:heading-rule (or (funcall raw :border-subtle) bdr))
      (:quote-bg (etaf-doc-theme-mix-color bg ink 0.045))
      (:quote-bar (or (funcall raw :border-strong)
                      (etaf-doc-theme-mix-color bg ink 0.22)))
      (:table-header (etaf-doc-theme-mix-color bg ink 0.08))
      (:table-border (etaf-doc-theme-mix-color bg ink 0.22))
      (:table-stripe (etaf-doc-theme-mix-color bg ink 0.022))
      ((or :accent :link :info :progress) acc)
      ((or :accent-soft :info-soft :progress-soft) asoft)
      ((or :ok :done) ok)
      ((or :ok-soft :done-soft)
       (or (funcall raw :ok-soft) (funcall raw :ok-bg)
           (funcall raw :success-bg) (etaf-doc-theme-mix-color bg ok 0.14)))
      ((or :warn :warning :todo) warn)
      ((or :warn-soft :warning-soft :todo-soft)
       (or (funcall raw :warn-soft) (funcall raw :warn-bg)
           (funcall raw :warning-soft) (etaf-doc-theme-mix-color bg warn 0.14)))
      ((or :danger :urgent) danger)
      ((or :danger-soft :urgent-soft)
       (or (funcall raw :danger-soft) (funcall raw :danger-bg)
           (etaf-doc-theme-mix-color bg danger 0.14)))
      (:important imp)
      (:important-soft
       (or (funcall raw :important-soft) (funcall raw :violet-soft)
           (etaf-doc-theme-mix-color bg imp 0.14)))
      (:hold-soft (etaf-doc-theme-mix-color bg ink 0.07))
      (:date (etaf-doc-theme-mix-color acc ink 0.22))
      (_ nil))))

(defun etaf-doc-theme-color (palette key &optional fallback)
  "Return semantic color KEY from PALETTE (alist or plist), or FALLBACK.
Seamlessly accepts both `etaf-dual-theme-palette' plists and legacy alists."
  (or (etaf-doc-theme--raw-get palette key)
      (when (etaf-doc-theme--dual-p palette)
        (etaf-doc-theme--derive-dual-role palette key))
      (pcase key
        (:code-bg (etaf-doc-theme--raw-get palette :panel))
        (:heading-rule (etaf-doc-theme--raw-get palette :border))
        (_ nil))
      fallback))

(defconst etaf-doc-theme--semantic-roles
  '(:bg :surface-0 :canvas :ink :ink-1 :muted :ink-2 :faint :ink-3
    :heading :heading-rule :rule :border :border-1 :panel :surface-1
    :panel2 :surface-2 :sunken :code-bg :quote-bg :quote-bar
    :table-header :table-border :table-stripe :accent :accent-soft
    :link :info :info-soft :ok :ok-soft :warn :warn-soft
    :danger :danger-soft :important :important-soft :tag-bg
    :todo :todo-soft :progress :progress-soft :done :done-soft
    :hold :hold-soft :urgent :urgent-soft :date)
  "Standard semantic color keys projected into normalized document alists.")

(defun etaf-doc-theme-palette (palette)
  "Normalize PALETTE (dual-theme plist or legacy alist) into a document alist."
  (when (consp palette)
    (let ((extra (if (keywordp (car palette))
                     (cl-loop for (k v) on palette by #'cddr collect (cons k v))
                   palette))
          (roles nil))
      (dolist (key etaf-doc-theme--semantic-roles)
        (when-let* ((val (etaf-doc-theme-color palette key)))
          (push (cons key val) roles)))
      (append (nreverse roles) extra))))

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
                  (cons :quote-bar (etaf-color-mix bg ink 0.22))
                  (cons :quote-bg (etaf-color-mix bg ink 0.045))
                  (cons :table-header (etaf-color-mix bg ink 0.08))
                  (cons :table-border (etaf-color-mix bg ink 0.22))
                  (cons :table-stripe (etaf-color-mix bg ink 0.022))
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
                  (cons :hold-soft (etaf-color-mix bg ink 0.07))
                  (cons :urgent (plist-get p :danger))
                  (cons :urgent-soft (plist-get p :danger-soft))
                  (cons :date (or date (etaf-color-mix acc ink 0.22))))
            (cl-loop for (k v) on p by #'cddr collect (cons k v)))))

(defconst etaf-doc-theme-palettes
  (list
   (cons 'dark
         (etaf-doc-theme--alist
          (etaf-dual-theme-palette :family 'document :appearance 'dark)
          "#e6edf3" "#79b8ff"))
   (cons 'light
         (etaf-doc-theme--alist
          (etaf-dual-theme-palette :family 'document :appearance 'light)
          "#1f2328" "#2b6cb0"))
   (cons 'sepia
         (etaf-doc-theme--alist
          (etaf-host-theme-palette
           :curated t :aliases t :mode 'light
           :bg "#f5ecd9" :fg "#3b3024" :ink-2 "#7a6a53" :ink-3 "#9a8a72"
           :accent "#1d5f8a" :accent-soft "#dce9f0" :border "#d8c9ab"
           :surface-1 "#fbf5e8" :sunken "#e6d8bc" :surface-2 "#e9dcc2"
           :ok "#3f6212" :warn "#b45309" :danger "#9f1239" :important "#6d28d9")
          "#3b3024" "#7c4a1e")))
  "Curated reading palettes (`dark', `light', `sepia') backed by `etaf'.")

(defun etaf-doc-theme-valid-p (theme)
  "Return non-nil when THEME names a valid document or ETAF theme."
  (and (symbolp theme)
       (or (memq theme '(auto inherit dark light sepia native))
           (assq theme etaf-doc-theme-palettes)
           (assq theme (etaf-theme-families)))))

(defun etaf-doc-theme--from-dual (palette)
  "Project `etaf-dual-theme-palette' PALETTE into a document alist."
  (etaf-doc-theme--alist palette (plist-get palette :ink-1)))

(defun etaf-doc-theme--face-attr (face attr &optional frame)
  "Read ATTR of FACE on FRAME safely when FACE and FRAME are valid."
  (when (and (facep face) (or (null frame) (frame-live-p frame)))
    (let ((val (face-attribute face attr frame t)))
      (and (stringp val) (not (string-prefix-p "unspecified" val)) val))))

(defun etaf-doc-theme-palette-from-faces (&optional frame)
  "Return a semantic palette alist derived from FRAME's Emacs faces."
  (etaf-appearance)
  (let* ((raw-bg (etaf-doc-theme--face-attr 'default :background frame))
         (p (apply #'etaf-host-theme-palette
                   :mode 'auto :frame frame :calm-dark nil :aliases t
                   (unless raw-bg (list :bg "#ffffff"))))
         (raw-h (etaf-doc-theme--face-attr 'outline-1 :foreground frame)))
    (etaf-doc-theme--alist
     p (if (and raw-h (>= (etaf-color-contrast raw-h (plist-get p :ink-1)) 1.35))
           (etaf-doc-theme-hex-color raw-h)
         (etaf-doc-theme-mix-color
          (plist-get p :accent) (plist-get p :surface-0) 0.35)))))

(defun etaf-doc-theme-resolve (theme &optional app frame error-symbol)
  "Return semantic document palette alist for THEME, APP and FRAME.
Accepts theme symbols, dual-theme plists, or legacy alists.
Signals ERROR-SYMBOL (default `user-error') on unknown theme symbols."
  (let* ((app-var (and app (etaf-app-theme-variable app)))
         (app-val (and app-var (boundp app-var) (symbol-value app-var)))
         (pinned-family-p
          (and app-val
               (not (memq app-val '(auto dark light sepia native))))))
    (cond
     ((consp theme)
      (etaf-doc-theme-palette theme))
     ((memq theme '(auto nil))
      (if (and pinned-family-p (not (eq app-val 'inherit)))
          (etaf-doc-theme--from-dual
           (etaf-dual-theme-palette :app app :frame frame))
        (etaf-doc-theme-palette-from-faces frame)))
     ((eq theme 'inherit)
      (etaf-doc-theme--from-dual
       (etaf-dual-theme-palette :app app :frame frame)))
     ((eq theme 'native)
      (etaf-doc-theme-palette-from-faces frame))
     ((assq theme etaf-doc-theme-palettes)
      (if (and pinned-family-p
               (not (memq app-val '(inherit document)))
               (memq theme '(dark light)))
          (etaf-doc-theme--from-dual
           (etaf-dual-theme-palette :app app :appearance theme :frame frame))
        (cdr (assq theme etaf-doc-theme-palettes))))
     ((assq theme (etaf-theme-families))
      (etaf-doc-theme--from-dual
       (etaf-dual-theme-palette :family theme :frame frame)))
     (t
      (signal (or error-symbol 'user-error)
              (list (format "Unknown document theme: %S" theme)))))))

(defun etaf-doc-theme-tokens (theme-or-palette &optional error-symbol)
  "Return the ETAF UI theme token plist for THEME-OR-PALETTE.
Signals ERROR-SYMBOL (default `user-error') for unknown theme symbols."
  (etaf-host-theme-tokens
   :palette (etaf-doc-theme-resolve theme-or-palette nil nil error-symbol)))

(defun etaf-doc-theme-cell-metrics ()
  "Return `(CELL-WIDTH . CELL-HEIGHT)' in pixels from active display metrics."
  (let* ((m (or (and (fboundp 'etaf-runtime-for-buffer)
                     (etaf-runtime-for-buffer (current-buffer))
                     (etaf-display-metrics))
                (etaf-display-capabilities)))
         (cw (and (listp m) (or (plist-get m :char-width)
                                (plist-get m :cell-width))))
         (ch (and (listp m) (or (plist-get m :line-height)
                                (plist-get m :cell-height)))))
    (cons (max 1 (if (and (numberp cw) (> cw 1)) cw 8))
          (max 1 (if (and (numberp ch) (> ch 1)) ch 16)))))

(defun etaf-doc-theme--rgb-hex (rgb)
  "Format normalized `(R G B)' triplet RGB as 6-digit `#rrggbb'."
  (color-rgb-to-hex (nth 0 rgb) (nth 1 rgb) (nth 2 rgb) 2))

(defun etaf-doc-theme--face-bg (face)
  "Read background color of FACE safely when FACE is defined."
  (when (facep face)
    (let ((val (face-background face nil t)))
      (and (stringp val) (not (string-prefix-p "unspecified" val)) val))))

(defun etaf-doc-theme-pulse-line (&optional buffer)
  "Momentarily highlight the current line in BUFFER (safe on TTY and GUI)."
  (with-current-buffer (or buffer (current-buffer))
    (unless noninteractive
      (let* ((beg (line-beginning-position))
             (end (min (point-max) (1+ (line-end-position))))
             (bg (etaf-doc-theme--face-bg 'default))
             (hi (etaf-doc-theme--face-bg 'highlight))
             (bg-rgb (and bg (color-name-to-rgb bg)))
             (hi-rgb (and hi (color-name-to-rgb hi)))
             (ov (make-overlay beg end))
             (steps 6))
        (overlay-put ov 'priority 1000)
        (if (and bg-rgb hi-rgb)
            (let* ((grad (append (color-gradient hi-rgb bg-rgb steps)
                                 (list bg-rgb)))
                   (idx 0)
                   (timer nil))
              (overlay-put ov 'face
                           (list :background
                                 (etaf-doc-theme--rgb-hex (car grad))))
              (setq timer
                    (run-with-timer
                     0.06 0.06
                     (lambda ()
                       (setq idx (1+ idx))
                       (if (or (>= idx (length grad)) (not (overlay-buffer ov)))
                           (progn
                             (when (timerp timer) (cancel-timer timer))
                             (delete-overlay ov))
                         (overlay-put
                          ov 'face
                          (list :background
                                (etaf-doc-theme--rgb-hex (nth idx grad)))))))))
          (overlay-put ov 'face 'highlight)
          (run-with-timer
           0.35 nil
           (lambda () (when (overlay-buffer ov) (delete-overlay ov)))))))))

(provide 'etaf-doc-theme)
;;; etaf-doc-theme.el ends here
