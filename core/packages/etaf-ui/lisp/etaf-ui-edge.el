;;; etaf-ui-edge.el --- Panels and controls whose rule carries their label -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A text frame pays for its rules with cells, so a titled panel that puts the
;; title on its own row spends a row of content on decoration.  These three
;; components put the label on the rule itself: the panel title sits in the
;; first row, where the frame's top rule runs across it, and the tabs share
;; that same rule instead of owning a strip above it.  A field's rule runs
;; directly under its value, so a form reads as text with lines rather than as
;; boxes around text.
;;
;; Everything here is built from a box's own border and padding, which the
;; renderer paints as cell decorations rather than as extra rows, so none of
;; the three costs a row of content.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-style)

(defun etaf-ui--edge-colors ()
  "Return the panel colours these components paint with."
  (etaf-ui--style-tokens :ui-panel-fg :ui-panel-bg :ui-panel-border
                         :ui-accent :ui-accent-soft-bg :ui-muted-fg))

(etaf-define-component etaf-ui-edge-panel
    (&key title status (variant 'default) focus accent background
          (width 'stretch) margin-top ref)
  "Render a panel whose TITLE sits on the panel's top rule.
STATUS, when given, is painted at the right end of the same rule, so a panel
names itself and reports without spending a row.  VARIANT `flat' drops the
surface and keeps the rule; ACCENT paints the rule and the title in one
colour, which is how a workspace tells its panes apart; FOCUS paints the rule
in the accent colour.  The caller's default slot is the body, under the title."
  :validate
  (progn
    (etaf-check-prop :variant variant (memq variant '(default flat))
                     "`default' or `flat'" 'etaf-ui-edge-panel)
    (etaf-check-prop :accent accent (or (null accent) (stringp accent))
                     "a colour string or nil" 'etaf-ui-edge-panel))
  :render
  (let ((root-props
         (append
          (list :class (format "etaf-edge-panel %s%s"
                               (symbol-name variant) (if focus " focus" "")))
          (when ref (list :ref ref))
          (unless (eq width 'stretch) (list :width width))
          (when margin-top (list :margin-top margin-top))
          (when (and accent (not focus)) (list :border-color accent))
          (when (and background (not (eq variant 'flat)))
            (list :background-color background)))))
    (etaf-node
     'box root-props
     (append
      (when (or title status)
        (list
         (etaf-node
          'flex '(:class "etaf-edge-panel-title")
          (list
           (etaf-node 'text
                      (append '(:class "etaf-edge-panel-heading")
                              (when accent (list :color accent)))
                      (list (or title "")))
           (etaf-node 'box '(:class "etaf-edge-panel-spacer") nil)
           (etaf-node 'text '(:class "etaf-edge-panel-status")
                      (list (or status "")))))))
      ;; The body never touches the rule: one blank row above and below is
      ;; what makes a pane read as a page rather than as a boxed paragraph.
      (list (etaf-node 'box '(:class "etaf-edge-panel-body")
                       (etaf-current-slot 'default))))))
  :styles
  (("&" :width stretch :padding ((lh 0) (ch 1))
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#687386"))
   ("&.default"
    :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8"))
   ("&.focus, &:focus"
    :border-color (etaf-theme-token :ui-accent "#2F6FE4"))
   (".etaf-edge-panel-title" :width stretch :align-items center)
   (".etaf-edge-panel-heading"
    :font-weight bold
    :color (etaf-theme-token :ui-panel-fg "#252A2E"))
   (".etaf-edge-panel-spacer" :flex-basis (ch 0) :flex-grow 1)
   (".etaf-edge-panel-status"
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-edge-panel-body" :width stretch :padding ((lh 1) (ch 0)))))

(etaf-define-component etaf-ui-edge-tabs
    (&key items active on-change accent (width 'stretch) margin-top ref)
  "Render ITEMS as tabs set into the panel's top rule.
The frame's rule runs across the tab row, so the labels sit on the edge of
the pane instead of on a strip above it; the chosen tab takes the accent ink,
a bold weight and the raised surface, and the other tabs stay muted.  ACTIVE
is a key from ITEMS, ON-CHANGE receives the key of a pressed tab, and the
caller's default slot is the pane under the rule."
  :validate
  (progn
    (etaf-check-prop :items items (proper-list-p items)
                     "a list of tabs" 'etaf-ui-edge-tabs)
    (etaf-check-prop :on-change on-change (functionp on-change)
                     "a function" 'etaf-ui-edge-tabs)
    (etaf-check-prop :active active
                     (cl-some (lambda (item)
                                (equal active (plist-get item :key)))
                              items)
                     "a key present in :items" 'etaf-ui-edge-tabs))
  :render
  (let* ((colours (etaf-ui--edge-colors))
         (hover-bg (etaf-theme-token :ui-panel-bg "#F6F7F9"
                                     #'etaf-ui--state-hover-shift))
         (root-props
          (append
           '(:class "etaf-edge-tabs")
           (when ref (list :ref ref))
           (unless (eq width 'stretch) (list :width width))
           (when margin-top (list :margin-top margin-top))
           (when accent (list :border-color accent)))))
    (etaf-node
     'box root-props
     (list
      (etaf-node
       'flex
       '(:class "etaf-edge-tabs-bar" :role tablist :focus-group horizontal)
       (seq-map
        (lambda (item)
          (let ((selected (equal active (plist-get item :key))))
            (etaf-node
             'box
             (append
              (list :class (if selected
                               "etaf-edge-tab selected"
                             "etaf-edge-tab")
                    :role 'tab :tab-index 0
                    :aria-selected selected
                    :aria-label (plist-get item :label)
                    :pointer (unless selected 'hand)
                    :hover-style (unless selected
                                   (list :background-color hover-bg))
                    :on-press (lambda ()
                                (funcall on-change (plist-get item :key))))
              ;; The chosen tab is a filled block, the way a printed index tab
              ;; is: the accent paints the cell and the page ink sits on it.
              (when selected
                (append
                 (list :color (etaf-color-legible
                               (plist-get colours :ui-panel-bg)
                               (or accent (plist-get colours :ui-accent))))
                 (when accent (list :background-color accent)))))
             (list (etaf-node 'text nil
                              (list (or (plist-get item :label) "")))))))
        items))
      (etaf-node 'box '(:class "etaf-edge-tabs-body")
                 (etaf-current-slot 'default)))))
  :styles
  (("&" :width stretch
        :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8")
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-edge-tabs-bar" :width stretch)
   (".etaf-edge-tab"
    :padding-inline (ch 1)
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-edge-tab.selected"
    :font-weight bold
    :background-color (etaf-theme-token :ui-accent "#2F6FE4"))
   (".etaf-edge-tabs-body" :width stretch :padding ((lh 1) (ch 0)))))

(etaf-define-component etaf-ui-underline-field
    (&key label value placeholder focus (width 'stretch) ref)
  "Render a read-only field drawn as a line under its value.
LABEL names the field above it in muted ink; VALUE is what the rule carries,
and PLACEHOLDER shows in the muted ink while VALUE is empty.  FOCUS paints
the rule in the accent colour, so a form reads as rows of labelled text
rather than as boxes, and the rule costs no row of its own."
  :render
  (let* ((value (or value ""))
         (empty (string-empty-p value)))
    (etaf-node
     'column
     (append (list :class (if focus
                              "etaf-underline-field focus"
                            "etaf-underline-field"))
             (unless (eq width 'stretch) (list :width width)))
     (list
      (etaf-node 'text '(:class "etaf-underline-field-label")
                 (list (or label "")))
      (etaf-node
       'box
       (append (list :class (if empty
                                "etaf-underline-field-value empty"
                              "etaf-underline-field-value"))
               (when ref (list :ref ref)))
       (list (etaf-node 'text nil
                        (list (if empty (or placeholder "") value))))))))
  :styles
  (("&" :width stretch :cross-align stretch)
   (".etaf-underline-field-label"
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   (".etaf-underline-field-value"
    :width stretch :padding ((lh 0) (ch 1))
    :color (etaf-theme-token :ui-panel-fg "#252A2E")
    :border-bottom-width (px 1) :border-bottom-style solid
    :border-bottom-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-underline-field-value.empty"
    :color (etaf-theme-token :ui-muted-fg "#526174"))
   ("&.focus .etaf-underline-field-value"
    :border-bottom-color (etaf-theme-token :ui-accent "#2F6FE4"))))

(provide 'etaf-ui-edge)
;;; etaf-ui-edge.el ends here
