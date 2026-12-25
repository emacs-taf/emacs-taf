;;; etaf-ui-primitives.el --- Primitive ETAF UI helpers and atomic Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared catalog helpers (reactive value reading, controlled input bindings,
;; semantic feedback tokens, canvas cell metrics) alongside atomic display
;; Components: Label, Badge, Tag, Divider, Kbd, Keycap and CheckMark.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-style)

(declare-function etaf-ui-icon-lines "etaf-ui" (name &rest options))

(defvar etaf-ui--unsupplied (make-symbol "unsupplied")
  "Distinguish omitted controlled props from explicitly supplied nil.")

(defun etaf-ui--disclosure-label (label direction &optional leading)
  "Return LABEL with a standard-row DIRECTION icon, optionally LEADING."
  (let* ((icon (car (etaf-ui-icon-lines direction :set 'svg :size 0.75)))
         ;; Keep an arrow in copied text and terminals too.  The icon registry's
         ;; ASCII fallback is for standalone icons, not a control's caption.
         (arrow (copy-sequence (pcase direction
                                 ('chevron-right "›")
                                 ('chevron-up "⌃")
                                 (_ "⌄")))))
    (add-text-properties 0 (length arrow) (text-properties-at 0 icon) arrow)
    (if leading (concat arrow " " label) (concat label " " arrow))))

(defun etaf-ui--canvas-cell ()
  "Return (CHAR-WIDTH . LINE-HEIGHT) pixels of the canvas being drawn.
`ch' and `lh' lengths resolve against the canvas's own face, so anything
that turns pixels into cells, or states a pixel size for a cell count, reads
them here instead of the frame: a text scale or a canvas font is a different
cell from the frame's default face, and a size measured with the frame's one
leaves the drawing short of the region it measured.  Outside a mounted canvas
the selected frame's face stands in."
  (let* ((runtime (or (etaf-current-runtime)
                      (etaf-runtime-for-buffer (current-buffer))))
         (metrics (when (and runtime (etaf-runtime-mounted-p runtime))
                    (etaf-display-metrics runtime))))
    (cons (or (plist-get metrics :char-width) (frame-char-width))
          (or (plist-get metrics :line-height) (frame-char-height)))))

(defun etaf-ui--controlled-input (component value-prop bind value on-change)
  "Resolve COMPONENT's BIND or explicit VALUE-PROP and ON-CHANGE.
Return the value source and callback as a cons.  A binding uses the caller's
ref directly; it owns no state or subscription of its own."
  (cl-labels ((invalid (prop received expected)
               (etaf-check-prop prop received nil expected component)))
    (if bind
        (progn
          (unless (etaf-ref-p bind)
            (invalid :bind bind "a writable ETAF ref"))
          (unless (eq value etaf-ui--unsupplied)
            (invalid value-prop value "omission when :bind is supplied"))
          (unless (eq on-change etaf-ui--unsupplied)
            (invalid :on-change on-change "omission when :bind is supplied"))
          (cons bind (lambda (next) (setf (etaf-value bind) next))))
      (unless (or (eq on-change etaf-ui--unsupplied)
                  (null on-change) (functionp on-change))
        (invalid :on-change on-change "a function or nil"))
      (cons (unless (eq value etaf-ui--unsupplied) value)
            (unless (eq on-change etaf-ui--unsupplied) on-change)))))

(defun etaf-ui--selection-options (options component)
  "Validate alist OPTIONS for COMPONENT and return it unchanged."
  (etaf-check-prop :options options (and (proper-list-p options) options)
                   "a nonempty alist of scalar values and labels" component)
  (let (values labels)
    (dolist (option options)
      (etaf-check-prop :options option
                       (and (consp option)
                            (or (symbolp (car option))
                                (numberp (car option))
                                (stringp (car option)))
                            (stringp (cdr option))
                            (not (string-empty-p (cdr option)))
                            (not (member (car option) values))
                            (not (member (cdr option) labels)))
                       "an alist with unique scalar values and labels" component)
      (push (car option) values)
      (push (cdr option) labels)))
  options)

(defun etaf-ui--class-value (base state custom)
  "Return BASE and STATE classes with optional CUSTOM classes."
  (let ((custom (cond ((null custom) nil)
                      ((listp custom) custom)
                      (t (list custom)))))
    (mapconcat
     (lambda (class) (format "%s" class))
     (cl-remove-if
      (lambda (class) (or (null class) (equal class "")))
      (append (list base state) custom))
     " ")))

(defun etaf-ui--reactive-value (value)
  "Return VALUE, reading it when it is an ETAF reactive source."
  (if (or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-value value)
    value))

(defun etaf-ui--text-value (value)
  "Return VALUE as a Text payload without discarding string properties."
  (setq value (etaf-ui--reactive-value value))
  (cond ((null value) "")
        ((stringp value) value)
        (t (format "%s" value))))

(defun etaf-ui--feedback-keys (variant)
  "Return foreground, background and border palette keys for VARIANT."
  (pcase variant
    ('success '(:ui-success-fg :ui-success-bg :ui-success-border))
    ('warning '(:ui-warning-fg :ui-warning-bg :ui-warning-border))
    ('danger '(:ui-danger-fg :ui-danger-bg :ui-danger-border))
    ('info '(:ui-info-fg :ui-info-bg :ui-info-border))
    (_ '(:ui-fg :ui-bg :ui-border))))

(defun etaf-ui--feedback-theme (variant)
  "Return foreground, background and border tokens for VARIANT."
  (mapcar (lambda (key) (etaf-theme-token key (plist-get etaf-ui--style-palette key)))
          (etaf-ui--feedback-keys variant)))

(etaf-define-component etaf-ui-label (&key text variant)
  "Render TEXT in a semantic Label with ordinary Box layout."
  :view
  (box :class (concat "etaf-label " (symbol-name (or variant 'default)))
       (expr (etaf-ui--text-value text)))
  :styles
  (("&" :color (etaf-theme-token :ui-fg "#252A2E"))
   ("&.muted" :color (etaf-theme-token :ui-muted-fg "#526174"))
   ("&.danger" :color (etaf-theme-token :ui-danger-fg "#FF6B6B"))
   ("&.success" :color (etaf-theme-token :ui-success-fg "#2F6B43"))
   ("&.strong, &.heading" :font-weight bold)))

(etaf-define-component etaf-ui-badge (&key text (variant 'neutral))
  "Render compact TEXT status with semantic VARIANT styling."
  :view
  (box :class (concat "etaf-badge " (symbol-name (or variant 'neutral)))
       :role 'status
       (expr (etaf-ui--text-value text)))
  :styles
  (("&" :width max-content :padding-inline (ch 1) :font-weight bold
        :color (etaf-theme-token :ui-fg "#252A2E")
        :background-color (etaf-theme-token :ui-bg "#FFFDF8"))
   ("&.success"
    :color (etaf-theme-token :ui-success-fg "#2F6B43")
    :background-color (etaf-theme-token :ui-success-bg "#DCEBDD"))
   ("&.warning"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08")
    :background-color (etaf-theme-token :ui-warning-bg "#FFF3D6"))
   ("&.danger"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B")
    :background-color (etaf-theme-token :ui-danger-bg "#FFF0F0"))
   ("&.info"
    :color (etaf-theme-token :ui-info-fg "#155E75")
    :background-color (etaf-theme-token :ui-info-bg "#E0F2FE"))))

(etaf-define-component etaf-ui-tag
    (&key text (variant 'neutral) closable on-close)
  "Render a compact TAG with optional caller-owned close action."
  :validate
  (etaf-check-prop :on-close on-close (or (not closable) (functionp on-close))
                   "a function when closable" 'etaf-ui-tag)
  :render
  (etaf-view
   (row :class (concat "etaf-tag " (symbol-name (or variant 'neutral)))
        :item-gap '(ch 1)
     (box :class "etaf-tag-label" (expr (etaf-ui--text-value text)))
     (expr (when closable
             (let ((theme (etaf-ui--feedback-theme variant)))
               (etaf-view
                (etaf-ui-button
                 :label "×"
                 :aria-label (format "Remove %s" (etaf-ui--text-value text))
                 :variant 'ghost :color (nth 0 theme) :bgcolor (nth 1 theme)
                 :on-press on-close)))))))
  :styles
  (("&" :width max-content :padding-inline (ch 1)
        :color (etaf-theme-token :ui-fg "#252A2E")
        :background-color (etaf-theme-token :ui-bg "#FFFDF8"))
   ("&.success"
    :color (etaf-theme-token :ui-success-fg "#2F6B43")
    :background-color (etaf-theme-token :ui-success-bg "#DCEBDD"))
   ("&.warning"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08")
    :background-color (etaf-theme-token :ui-warning-bg "#FFF3D6"))
   ("&.danger"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B")
    :background-color (etaf-theme-token :ui-danger-bg "#FFF0F0"))
   ("&.info"
    :color (etaf-theme-token :ui-info-fg "#155E75")
    :background-color (etaf-theme-token :ui-info-bg "#E0F2FE"))))

(etaf-define-component etaf-ui-divider (&key (orientation 'horizontal) label)
  "Render a horizontal or vertical separator with optional horizontal LABEL."
  :validate
  (etaf-check-prop :orientation orientation (memq orientation '(horizontal vertical))
                   "horizontal or vertical" 'etaf-ui-divider)
  :render
  (if (eq orientation 'vertical)
      (etaf-view (box :class "etaf-divider vertical"))
    (etaf-view
     (flex :class "etaf-divider horizontal" :align-items 'center
           :column-gap (when label '(ch 1))
       (box :class "etaf-divider-rule")
       (expr (when label (etaf-view (etaf-ui-label :text label :variant 'muted))))
       (box :class "etaf-divider-rule"))))
  :styles
  (("&.vertical"
    :width (px 1) :height stretch
    :background-color (etaf-theme-token :ui-border "#687386"))
   ("&.horizontal" :width stretch)
   (".etaf-divider-rule"
    :flex-grow 1 :flex-basis (px 0) :min-width (px 0) :height (lh 1)
    :border-bottom-width (px 1) :border-bottom-style solid
    :border-bottom-color (etaf-theme-token :ui-border "#687386"))))

(etaf-define-component etaf-ui-kbd (&key keys)
  "Render keyboard KEYS as a compact accessible keycap group."
  :validate
  (etaf-check-prop :keys keys
                   (and (proper-list-p keys) keys
                        (cl-every (lambda (key) (and (stringp key)
                                                     (not (string-empty-p key))))
                                  keys))
                   "a nonempty list of strings" 'etaf-ui-kbd)
  :render
  (let* ((theme (etaf-ui--reactive-value (etaf-inject 'theme)))
         (bg (or (plist-get theme :ui-panel-bg)
                 (plist-get etaf-ui--style-palette :ui-panel-bg)))
         (fg (or (plist-get theme :ui-panel-fg)
                 (plist-get etaf-ui--style-palette :ui-panel-fg)))
         (fill (etaf-color-mix bg fg 0.06))
         (edge (etaf-color-mix bg fg 0.18)))
    (etaf-view
     (row :class "etaf-kbd"
       (expr (mapcar (lambda (key)
                       (etaf-view
                        (box :class "etaf-kbd-cap"
                             :background-color fill :border-color edge
                          (text (expr key)))))
                     keys)))))
  :styles
  (("&" :width max-content :item-gap (ch 1))
   (".etaf-kbd-cap"
    :padding ((lh 0) (ch 1)) :border-radius (px 4)
    :border-width (px 1) :border-style solid
    :color (etaf-theme-token :ui-panel-fg "#252A2E"))))

(defconst etaf-ui-check-mark-states
  '((empty . "待") (done . "完") (dropped . "弃") (skipped . "跳"))
  "States of `etaf-ui-check-mark' and the glyph each draws without SVG.")

(defun etaf-ui--check-mark-icon (state)
  "Return the registered icon name drawing check-mark STATE."
  (pcase state
    ('empty 'checkbox)
    ('done 'checkbox-checked)
    ('dropped 'checkbox-crossed)
    ('skipped 'checkbox-dashed)))

(defun etaf-ui--check-mark-slot (state glyph)
  "Return GLYPH text carrying STATE's drawn mark when SVG is available."
  (let* ((slot (copy-sequence glyph))
         (icon (car (etaf-ui-icon-lines (etaf-ui--check-mark-icon state)
                                        :set 'svg :size 0.86 :lines 1)))
         (image (plist-get (text-properties-at 0 icon) 'display)))
    (when image
      (add-text-properties 0 (length slot) (list 'display image) slot))
    slot))

(etaf-define-component etaf-ui-check-mark (&key state color glyph aria-label)
  "Render the drawn mark of a task STATE in one standard row."
  :validate
  (progn
    (etaf-check-prop :state state (assq state etaf-ui-check-mark-states)
                     "empty, done, dropped or skipped" 'etaf-ui-check-mark)
    (etaf-check-prop :glyph glyph
                     (or (null glyph) (and (stringp glyph)
                                           (not (string-empty-p glyph))))
                     "a nonempty string or nil" 'etaf-ui-check-mark))
  :render
  (let ((slot (etaf-ui--check-mark-slot
               state (or glyph (alist-get state etaf-ui-check-mark-states)))))
    (etaf-node
     'box
     (append
      (list :class (etaf-ui--class-value "etaf-check-mark" state nil)
            :role 'img
            :aria-label (or aria-label
                            (alist-get state etaf-ui-check-mark-states)))
      (when color (list :color color)))
     (list (etaf-node 'text nil (list slot)))))
  :styles
  (("&" :width max-content)))

(defconst etaf-ui-keycap-levels '(action region)
  "Keycap sizes: an action key is one row high, a region key is a square.")

(defun etaf-ui--keycap-paint (level variant active disabled)
  "Compute `(FILL EDGE INK CAPTION-INK)' tokens for a keycap."
  (let* ((theme (etaf-ui--feedback-theme 'neutral))
         (fg (nth 0 theme))
         (bg (nth 1 theme))
         (muted (etaf-theme-token :ui-muted-fg
                                  (plist-get etaf-ui--style-palette :ui-muted-fg)))
         (accent (etaf-theme-token :ui-accent
                                   (plist-get etaf-ui--style-palette :ui-accent)))
         (regionp (eq level 'region))
         (outlinep (eq variant 'outline))
         (dim-fg (and disabled (etaf-color-mix fg bg 0.45)))
         (fill (cond (outlinep nil)
                     (disabled (etaf-color-mix bg fg 0.04))
                     ((and regionp active) accent)
                     (regionp (etaf-color-mix bg fg 0.12))
                     (t (etaf-color-mix bg fg 0.08))))
         (edge (and outlinep
                    (cond (disabled (etaf-color-mix bg fg 0.10))
                          ((and regionp active) accent)
                          (t (etaf-color-mix bg fg 0.22)))))
         (ink (cond (disabled dim-fg)
                    ((and regionp active) (if outlinep accent bg))
                    (regionp fg)
                    (t muted))))
    (list fill edge ink (if disabled dim-fg muted))))

(etaf-define-component etaf-ui-keycap
    (&key text (level 'action) label active disabled on-press aria-label help-echo
          (variant 'outline))
  "Render keycap TEXT at action or region LEVEL with an optional caption LABEL.

Both levels keep the frame's own type size.  VARIANT picks how the cap is
painted: `filled' is a soft chip with one cell of inline padding and no
outline, which keeps a header full of hints reading as text; `outline' draws
the same cap as a hairline box with no fill, so a row of keys reads as keys.
The region level is bold in both variants and fills with the accent while its
region holds the keyboard."
  :validate
  (progn
    (etaf-check-prop :text text (and (stringp text) (not (string-empty-p text)))
                     "a nonempty string" 'etaf-ui-keycap)
    (etaf-check-prop :variant variant (memq variant '(filled outline))
                     "filled or outline" 'etaf-ui-keycap)
    (etaf-check-prop :level level (memq level etaf-ui-keycap-levels)
                     "action or region" 'etaf-ui-keycap)
    (etaf-check-prop :label label (or (null label) (stringp label))
                     "a string or nil" 'etaf-ui-keycap)
    (etaf-check-prop :on-press on-press (or (null on-press) (functionp on-press))
                     "a function or nil" 'etaf-ui-keycap))
  :render
  (pcase-let* ((regionp (eq level 'region))
               (outlinep (eq variant 'outline))
               (`(,fill ,edge ,ink ,caption-ink)
                (etaf-ui--keycap-paint level variant active disabled))
               (cap-props
                (append
                 (list :class (if outlinep
                                  "etaf-keycap-cap outline"
                                "etaf-keycap-cap filled"))
                 (when fill (list :background-color fill))
                 (when edge (list :border-color edge)))))
    (etaf-node
     'flex
     (list :class (etaf-ui--class-value
                   "etaf-keycap"
                   (cond ((and regionp active) "region on")
                         (regionp "region")
                         (disabled "action off")
                         (t "action"))
                   nil)
           :role (and on-press 'button)
           :tab-index (and on-press (if disabled -1 0))
           :on-press (and on-press (not disabled) on-press)
           :aria-label aria-label :help-echo help-echo)
     (append
      (list (etaf-node 'flex cap-props
                       (list (etaf-node 'text
                                        (list :class "etaf-keycap-text"
                                              :color ink)
                                        (list text)))))
      (when label
        (list (etaf-node 'text (list :color caption-ink) (list label)))))))
  :styles
  (("&" :flex-direction row :align-items center
        :gap ((lh 0) (ch 1)) :flex-grow 0 :flex-shrink 0 :width auto)
   (".etaf-keycap-cap"
    :flex-direction row :align-items center :justify-content center
    :min-height (lh 1) :border-radius (px 3))
   ("&.region .etaf-keycap-cap" :width (ch 2))
   ("&.action .etaf-keycap-cap" :width auto :padding-inline (ch 1))
   (".etaf-keycap-cap.outline" :border-width (px 1) :border-style solid)
   (".etaf-keycap-text" :font-weight normal)
   ("&.region .etaf-keycap-text" :font-weight bold)))

(provide 'etaf-ui-primitives)
;;; etaf-ui-primitives.el ends here
