;;; etaf-ui-containers.el --- Titled surface container Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Panel and Card share one titled-surface builder backed by the catalog's
;; panel surface tokens (`:ui-panel-fg', `:ui-panel-bg', `:ui-panel-border').

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)

(declare-function etaf-ui-icon-lines "etaf-ui" (name &rest options))

(defun etaf-ui--card-accent-color (variant)
  "Return the resolved semantic accent color for card VARIANT, or nil."
  (let ((key (pcase variant
               ((or 'primary 'info) :ui-accent)
               ('success :ui-success-fg)
               ('warning :ui-warning-fg)
               ('danger :ui-danger-fg)
               ('important :ui-important-fg)
               (_ nil))))
    (when key
      (plist-get (etaf-ui--style-tokens key) key))))

(defun etaf-ui--titled-surface-title (title &optional icon accent class)
  "Return the heading node for TITLE with optional ICON, ACCENT and CLASS."
  (when title
    (let* ((glyph (and icon (car (etaf-ui-icon-lines icon :lines 1))))
           (title-text (if glyph
                           (concat glyph " " (etaf-ui--text-value title))
                         title)))
      (if accent
          (etaf-node 'text (list :color accent :font-weight 'bold)
                     (list (etaf-ui--text-value title-text)))
        (etaf-node 'etaf-ui-label
                   (append (when class (list :class class))
                           (list :text title-text :variant 'strong))
                   nil)))))

(cl-defun etaf-ui--titled-surface
    (&key base-class variant title title-class icon description accent flat
          width cross-align padding on-press header body)
  "Build a titled surface column shared by `etaf-ui-panel' and `etaf-ui-card'.
BASE-CLASS and VARIANT form the class list.  TITLE, optional ICON, DESCRIPTION,
HEADER and BODY slots compose the column children.  FLAT omits surface fill and
border; ACCENT tints the title and draws a 3px left accent border."
  (let* ((theme (etaf-ui--style-tokens :ui-panel-fg :ui-panel-bg :ui-panel-border))
         (border (unless flat
                   (etaf-ui--style-border (plist-get theme :ui-panel-border))))
         (title-node (etaf-ui--titled-surface-title title icon accent title-class))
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
                                            items)))))))
    (etaf-node
     'column
     (append
      (list :class (etaf-ui--class-value base-class
                                         (symbol-name (or variant 'default)) nil)
            :color (plist-get theme :ui-panel-fg)
            :background-color (unless flat (plist-get theme :ui-panel-bg))
            :item-gap '(lh 1))
      (when width (list :width width))
      (when cross-align (list :cross-align cross-align))
      (when padding (list :padding padding))
      (when on-press (list :tab-index 0 :pointer 'hand :on-press on-press))
      (cond
       (flat nil)
       (accent (list :border-top border
                     :border-right border
                     :border-bottom border
                     :border-left (etaf-ui--style-border accent 3)))
       (t (list :border border))))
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
  (("&" :padding ((lh 1) (ch 2)))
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
   :icon icon
   :description description
   :accent (etaf-ui--card-accent-color variant)
   :width width
   :cross-align text-align
   :padding '((lh 1) (ch 2))
   :on-press on-press
   :body (etaf-current-slot 'default)))

(provide 'etaf-ui-containers)
;;; etaf-ui-containers.el ends here
