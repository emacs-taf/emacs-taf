;;; etaf-color.el --- Color math, WCAG legibility and semantic theme tokens -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Core color mathematics, WCAG linearized luminance and contrast ratios,
;; hue-preserving legibility adjustment, hover-state stepping, canonical border
;; helpers and palette-to-Theme token projection.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-context)

(defun etaf-color--channels (color)
  "Return COLOR's (RED GREEN BLUE) channels as numbers, or nil."
  (save-match-data
    (when (and (stringp color)
               (string-match
                "\\`#\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\'"
                color))
      (list (string-to-number (match-string 1 color) 16)
            (string-to-number (match-string 2 color) 16)
            (string-to-number (match-string 3 color) 16)))))

;;;###autoload
(defun etaf-color-hex (color)
  "Return COLOR as #RRGGBB, or nil when Emacs cannot resolve it.
A `#RRGGBB' string is read as it stands.  A face may name its colour, as the
moccasin a string inherits from a theme does, and a name goes through Emacs'
colour table; that table answers in a terminal's own colours, which is why the
hex form is read directly instead of through it."
  (when (stringp color)
    (cond
     ((string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" color) (upcase color))
     ((or (string-empty-p color) (string-prefix-p "unspecified" color)) nil)
     (t (when-let* ((frame (selected-frame))
                    (channels (if (window-system frame)
                                  (color-name-to-rgb color frame)
                                (tty-color-values color frame))))
          (when (cl-every #'numberp channels)
            (apply #'format "#%02X%02X%02X"
                   (mapcar (lambda (channel)
                             (let ((scaled (if (> channel 1.0)
                                               (/ channel 65535.0)
                                             channel)))
                               (max 0 (min 255 (round (* scaled 255))))))
                           channels))))))))

;;;###autoload
(defun etaf-color-luminance (color)
  "Return the WCAG relative luminance of COLOR, or nil when unresolved.
The sRGB channels are linearized per WCAG 2.x so contrast ratios and dark/light
surface detection stay accurate across gamma-encoded colors."
  (when-let* ((channels (etaf-color--channels (etaf-color-hex color))))
    (cl-destructuring-bind (red green blue) channels
      (let ((linear (lambda (value)
                      (let ((scaled (/ value 255.0)))
                        (if (<= scaled 0.04045)
                            (/ scaled 12.92)
                          (expt (/ (+ scaled 0.055) 1.055) 2.4))))))
        (+ (* 0.2126 (funcall linear red))
           (* 0.7152 (funcall linear green))
           (* 0.0722 (funcall linear blue)))))))

;;;###autoload
(defun etaf-color-contrast (from to)
  "Return the WCAG contrast ratio between FROM and TO, from 1 to 21.
Either colour may be written the way Emacs resolves colours, `#RRGGBB' or a
name such as `moccasin'; one Emacs cannot resolve has no measurable contrast
and answers 0, which reads as a colour nobody checked."
  (let ((first (etaf-color-luminance from))
        (second (etaf-color-luminance to)))
    (if (and first second)
        (/ (+ (max first second) 0.05) (+ (min first second) 0.05))
      0)))

;;;###autoload
(defun etaf-color-mix (from to amount)
  "Return FROM mixed AMOUNT of the way toward TO.
Both colors are #RRGGBB strings; a color in any other spelling is returned
unchanged, which keeps a Theme that uses a named color usable."
  (let ((start (etaf-color--channels from))
        (end (etaf-color--channels to)))
    (if (and start end)
        (apply #'format "#%02X%02X%02X"
               (cl-mapcar (lambda (a b)
                            (max 0 (min 255 (round (+ a (* (- b a) amount))))))
                          start end))
      from)))

(defconst etaf-color--legible-cache-limit 512
  "Maximum entries cached in `etaf-color--legible-cache'.")

(defvar etaf-color--legible-cache (make-hash-table :test #'equal)
  "Readable variants of a colour on a surface, keyed by display and inputs.")

;;;###autoload
(defun etaf-color-legible (color background &optional ratio)
  "Return COLOR made readable on BACKGROUND, keeping its hue.
COLOR is mixed toward black on a light surface and toward white on a dark one,
in steps, until it reaches RATIO (default 4.5, the WCAG AA ratio for body
text); a colour that already passes, and a colour in any spelling Emacs cannot
resolve, comes back unchanged.  The answer is cached per display and inputs."
  (let* ((target (or ratio 4.5))
         (start (etaf-color-hex color))
         (surface (etaf-color-hex background))
         (key (list color background target start surface
                    (and (display-graphic-p) t))))
    (or (gethash key etaf-color--legible-cache)
        (progn
          (when (>= (hash-table-count etaf-color--legible-cache)
                    etaf-color--legible-cache-limit)
            (clrhash etaf-color--legible-cache))
          (puthash key
                   (if (or (not start) (not surface)
                           (>= (etaf-color-contrast start surface) target))
                       color
                     (let* ((toward (if (>= (or (etaf-color-luminance surface) 0) 0.5)
                                        "#000000" "#FFFFFF"))
                            (ink start)
                            (step 0.08))
                       (while (and (< step 1.0)
                                   (< (etaf-color-contrast ink surface) target))
                         (setq ink (etaf-color-mix start toward step))
                         (setq step (+ step 0.08)))
                       (if (>= (etaf-color-contrast ink surface) target)
                           ink
                         toward)))
                   etaf-color--legible-cache)))))

(defun etaf-color--state-hover-step (color amount)
  "Return COLOR stepped AMOUNT away from mid grey for a hover fill.
A dark surface gets a darker fill and a light one a lighter fill, so the
fill moves away from the label painted on it instead of toward it: the label
keeps at least its resting contrast, and one control adapts to both palettes.
A surface already near the light or dark extreme steps the other way so the
hover stays visibly distinct."
  (if-let* ((luminance (etaf-color-luminance color)))
      (let* ((dark-p (< luminance 0.5))
             (extreme-p (or (<= luminance 0.02) (>= luminance 0.98)))
             (target (if (eq dark-p extreme-p) "#FFFFFF" "#000000"))
             (fill (etaf-color-mix color target amount)))
        (if (string-equal-ignore-case fill color)
            (etaf-color-mix color (if (equal target "#FFFFFF") "#000000" "#FFFFFF") amount)
          fill))
    color))

;;;###autoload
(defun etaf-state-hover-shift (color)
  "Return COLOR shifted for a tonal or ghost control's hover fill."
  (etaf-color--state-hover-step color 0.06))

;;;###autoload
(defun etaf-state-hover-deepen (color)
  "Return COLOR shifted for a filled control's hover fill."
  (etaf-color--state-hover-step color 0.12))

;;;###autoload
(defun etaf-style-border (value &optional width)
  "Return canonical border VALUE from a semantic ETAF Theme value.
Optional WIDTH is the border thickness in pixels (default 1)."
  (let ((px (or width 1)))
    (cond
     ((etaf-theme-token-p value)
      (etaf-theme-token (nth 1 value) (nth 2 value)
                        (lambda (color) (etaf-style-border color px))))
     ((and (stringp value)
           (string-match-p "\\`#[[:xdigit:]]+\\'" value))
      (list (list 'px px) 'solid value))
     (t value))))

;;; Application palettes

(defconst etaf-color--theme-roles
  '(:bg :fg :panel :track :border :muted :dim :accent :accent-fg :accent-soft
        :success :success-bg :success-border :warning :warning-bg :warning-border
        :danger :danger-bg :danger-border :info :info-bg :info-border
        :important :important-bg :important-border)
  "Palette roles `etaf-theme-tokens' accepts.")

(defconst etaf-color--theme-status-colors
  '((:success "#1A7F37" "#3FB950")
    (:warning "#9A6700" "#D29922")
    (:danger "#D1242F" "#F85149")
    (:important "#8250DF" "#A371F7"))
  "Status colors for light and dark backgrounds when a palette omits them.")

(defun etaf-color--theme-palette-roles (palette)
  "Return PALETTE's roles with every omitted role derived.
PALETTE must name `:bg' and `:fg' as #RRGGBB strings unless every derived
role is supplied too."
  (unless (and (proper-list-p palette) (cl-evenp (length palette)))
    (signal 'wrong-type-argument (list 'plistp palette)))
  (cl-loop for (role value) on palette by #'cddr
           do (unless (memq role etaf-color--theme-roles)
                (signal 'wrong-type-argument
                        (list (cons 'member etaf-color--theme-roles) role)))
           do (unless (stringp value)
                (signal 'wrong-type-argument (list 'stringp role value))))
  (dolist (role '(:bg :fg))
    (unless (plist-get palette role)
      (signal 'wrong-type-argument (list 'stringp role nil))))
  (let* ((roles (copy-sequence palette))
         (get (lambda (role) (plist-get roles role)))
         (default (lambda (role value)
                    (unless (plist-get roles role)
                      (setq roles (plist-put roles role value)))))
         (bg (funcall get :bg))
         (fg (funcall get :fg))
         (dark (< (or (etaf-color-luminance bg) 1.0) 0.5)))
    (funcall default :panel bg)
    (funcall default :track (funcall get :panel))
    (funcall default :border (etaf-color-mix bg fg 0.18))
    (funcall default :muted (etaf-color-mix fg bg 0.35))
    (funcall default :dim (funcall get :muted))
    (funcall default :accent fg)
    (funcall default :accent-fg "#FFFFFF")
    (funcall default :accent-soft (etaf-color-mix bg (funcall get :accent) 0.16))
    (dolist (status etaf-color--theme-status-colors)
      (funcall default (car status) (if dark (nth 2 status) (nth 1 status))))
    (funcall default :info (funcall get :accent))
    (dolist (status '(:success :warning :danger :info :important))
      (let ((color (funcall get status))
            (name (substring (symbol-name status) 1)))
        (funcall default (intern (format ":%s-bg" name))
                 (etaf-color-mix bg color 0.12))
        (funcall default (intern (format ":%s-border" name))
                 (etaf-color-mix bg color 0.35))))
    roles))

;;;###autoload
(defun etaf-theme-tokens (palette)
  "Return the standard Theme tokens for application PALETTE.
PALETTE is a plist of #RRGGBB color roles.  `:bg' (the application
surface) and `:fg' (its text) are required.  Optional roles, each derived
when omitted: `:panel' (raised surfaces, default `:bg'), `:track'
\(progress and range tracks, default `:panel'), `:border' (lines),
`:muted' (secondary text), `:dim' (disabled text, default `:muted'),
`:accent' (default `:fg'), `:accent-fg' (text on the accent, default
white), `:accent-soft' (selection and tonal fills), and `:success',
`:warning', `:danger', `:info' and `:important' (default status hues),
each with a `-bg' and `-border' variant.  The result maps these roles
onto every standard `:ui-*' color token so an application provides one
coherent palette instead of listing each token.  An application that wants
a different value for one token puts that token before the result when it
provides the Theme; the first value of a key wins."
  (let* ((roles (etaf-color--theme-palette-roles palette))
         (role (lambda (name) (plist-get roles name)))
         (bg (funcall role :bg)) (fg (funcall role :fg))
         (panel (funcall role :panel)) (track (funcall role :track))
         (border (funcall role :border)) (muted (funcall role :muted))
         (dim (funcall role :dim)) (accent (funcall role :accent))
         (accent-fg (funcall role :accent-fg))
         (accent-soft (funcall role :accent-soft)))
    (list :ui-fg fg :ui-bg bg :ui-border border :ui-muted-fg muted
          :ui-disabled-fg dim :ui-disabled-bg panel :ui-disabled-border border
          :ui-accent accent :ui-accent-fg accent-fg :ui-accent-soft-bg accent-soft
          :ui-button-primary-fg accent-fg :ui-button-primary-bg accent
          :ui-button-secondary-fg accent :ui-button-secondary-bg accent-soft
          :ui-button-ghost-fg muted
          :ui-success-fg (funcall role :success)
          :ui-success-bg (funcall role :success-bg)
          :ui-success-border (funcall role :success-border)
          :ui-warning-fg (funcall role :warning)
          :ui-warning-bg (funcall role :warning-bg)
          :ui-warning-border (funcall role :warning-border)
          :ui-danger-fg (funcall role :danger)
          :ui-danger-bg (funcall role :danger-bg)
          :ui-danger-border (funcall role :danger-border)
          :ui-info-fg (funcall role :info)
          :ui-info-bg (funcall role :info-bg)
          :ui-info-border (funcall role :info-border)
          :ui-important-fg (funcall role :important)
          :ui-important-bg (funcall role :important-bg)
          :ui-important-border (funcall role :important-border)
          :ui-panel-fg fg :ui-panel-bg panel
          :ui-panel-hover-bg (if (and track (not (string-equal-ignore-case track panel)))
                                 track
                               (etaf-state-hover-shift panel))
          :ui-panel-border border
          :ui-divider-bg border
          :ui-progress-track track :ui-range-track track :ui-range-fill accent
          :ui-table-border border :ui-table-selected-fg accent
          :ui-table-selected-bg accent-soft
          :ui-shell-bg panel :ui-shell-fg fg :ui-shell-muted-fg muted
          :ui-shell-item-fg muted :ui-shell-item-minimized-fg dim
          :ui-window-bg bg :ui-window-fg fg :ui-window-border border
          :ui-window-title-bg panel :ui-window-title-fg muted
          :ui-window-title-active-fg fg
          :ui-search-bg (if (< (or (etaf-color-luminance panel) 1.0) 0.5)
                            (etaf-color-mix panel "#000000" 0.34)
                          (etaf-color-mix panel fg 0.045))
          :ui-search-fg fg
          :ui-picker-item-bg panel :ui-picker-item-fg fg
          :ui-picker-item-muted-fg muted
          :ui-pagination-muted-fg muted
          :ui-data-grid-error-fg (funcall role :danger)
          :ui-checkbox-enabled-fg fg :ui-checkbox-disabled-fg dim
          :ui-cue-inactive-bg track
          :ui-cue-inactive-fg muted
          :ui-cue-inactive-border border
          :ui-cue-calm-bg (etaf-color-mix track bg 0.25)
          :ui-cue-calm-fg (etaf-color-mix fg muted 0.55)
          :ui-cue-calm-border border
          :ui-cue-active-bg accent-soft
          :ui-cue-active-fg accent
          :ui-cue-active-border (etaf-color-mix border accent 0.45)
          :ui-cue-flash-bg accent
          :ui-cue-flash-fg accent-fg
          :ui-cue-flash-border accent
          :ui-region-active-border (etaf-color-mix border accent 0.42)
          :ui-region-flash-border accent)))

(provide 'etaf-color)
;;; etaf-color.el ends here
