;;; etaf-ui-containers.el --- Titled surface container Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Panel and Card share one titled-surface builder backed by the catalog's
;; panel surface tokens (`:ui-panel-fg', `:ui-panel-bg', `:ui-panel-border').

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)

(declare-function etaf-ui-icon-lines "etaf-ui" (name &rest options))

(defun etaf-ui--titled-surface-title (title &optional icon title-class)
  "Return the heading node for TITLE with optional ICON and TITLE-CLASS."
  (when title
    (let* ((glyph (and icon (car (etaf-ui-icon-lines icon :lines 1))))
           (title-text (if glyph
                           (concat glyph " " (etaf-ui--text-value title))
                         (etaf-ui--text-value title))))
      (etaf-node 'box
                 (list :class (or title-class "etaf-surface-title"))
                 (list title-text)))))

(cl-defun etaf-ui--titled-surface
    (&key base-class variant title title-class icon description flat
          width cross-align on-press header body)
  "Build a BASE-CLASS VARIANT surface with TITLE, TITLE-CLASS and ICON.
DESCRIPTION, FLAT, WIDTH, CROSS-ALIGN, ON-PRESS, HEADER and BODY
compose the container layout and children."
  (let* ((variant-name (symbol-name (or variant 'default)))
         (cls (concat base-class " " variant-name
                      (if flat "" " framed")))
         (title-node (etaf-ui--titled-surface-title title icon title-class))
         (desc-node (when description
                      (etaf-node 'etaf-ui-label
                                 (list :text description :variant 'muted)
                                 nil)))
         (body-nodes (when body
                       (let ((items (if (listp body) body (list body))))
                         (if (or (null cross-align) (eq cross-align 'start))
                             items
                           (list (etaf-node 'box
                                            (list :width 'stretch
                                                  :text-align cross-align)
                                            items))))))
         (props (list :class cls)))
    (when width
      (setq props (cons :width (cons width props))))
    (when cross-align
      (setq props (cons :cross-align (cons cross-align props))))
    (when on-press
      (setq props (append (list :tab-index 0 :pointer 'hand :on-press on-press)
                          props)))
    (etaf-node 'column props
               (append (when title-node (list title-node))
                       (when desc-node (list desc-node))
                       header
                       body-nodes))))

(etaf-define-component etaf-ui-panel (&key title variant)
  "Render a titled Panel with named header and default slots."
  :render
  (etaf-ui--titled-surface
   :base-class "etaf-panel"
   :variant variant
   :title title
   :title-class "etaf-panel-title"
   :flat (eq variant 'flat)
   :header (etaf-current-slot 'header)
   :body (etaf-current-slot 'default))
  :styles
  (("&" :padding ((lh 1) (ch 2)) :item-gap (lh 1)
        :color (etaf-theme-token :ui-panel-fg "#252A2E"))
   ("&.framed"
    :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8")
    :border-width (px 1) :border-style solid
    :border-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-panel-title" :font-weight bold)))

(etaf-define-component etaf-ui-card
    (&key title description icon (variant 'default) (width 'stretch)
          (text-align 'start) on-press)
  "Render a reusable surface with optional TITLE and DESCRIPTION slots.
ICON draws a glyph from the icon sets before the title on the title's own
row.  VARIANT may be `default'/`neutral' or a semantic accent (`primary',
`info', `success', `warning', `danger', `important') that paints the title
and a crisp left accent rule from the Theme.  WIDTH sizes the card,
TEXT-ALIGN aligns both header and body content, and ON-PRESS makes the
whole surface activate with a hand pointer."
  :validate
  (etaf-check-prop :on-press on-press (or (null on-press) (functionp on-press))
                   "a function or nil" 'etaf-ui-card)
  :render
  (etaf-ui--titled-surface
   :base-class "etaf-card"
   :variant variant
   :title title
   :title-class "etaf-card-title"
   :icon icon
   :description description
   :width (unless (eq width 'stretch) width)
   :cross-align text-align
   :on-press on-press
   :body (etaf-current-slot 'default))
  :styles
  (("&" :width stretch :padding ((lh 1) (ch 2)) :item-gap (lh 1)
        :color (etaf-theme-token :ui-panel-fg "#252A2E")
        :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8")
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#687386"))
   ("&.primary, &.info"
    :border-left-width (px 3)
    :border-left-color (etaf-theme-token :ui-accent "#2F6FE4"))
   ("&.success"
    :border-left-width (px 3)
    :border-left-color (etaf-theme-token :ui-success-fg "#2F6B43"))
   ("&.warning"
    :border-left-width (px 3)
    :border-left-color (etaf-theme-token :ui-warning-fg "#8A4B08"))
   ("&.danger"
    :border-left-width (px 3)
    :border-left-color (etaf-theme-token :ui-danger-fg "#FF6B6B"))
   ("&.important"
    :border-left-width (px 3)
    :border-left-color (etaf-theme-token :ui-important-fg "#7C3AED"))
   (".etaf-card-title" :font-weight bold)
   ("&.primary .etaf-card-title, &.info .etaf-card-title"
    :color (etaf-theme-token :ui-accent "#2F6FE4"))
   ("&.success .etaf-card-title"
    :color (etaf-theme-token :ui-success-fg "#2F6B43"))
   ("&.warning .etaf-card-title"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08"))
   ("&.danger .etaf-card-title"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B"))
   ("&.important .etaf-card-title"
    :color (etaf-theme-token :ui-important-fg "#7C3AED"))))

(provide 'etaf-ui-containers)
;;; etaf-ui-containers.el ends here
