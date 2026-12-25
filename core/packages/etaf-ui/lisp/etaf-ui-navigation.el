;;; etaf-ui-navigation.el --- Navigation and disclosure Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tabs, Accordion and Breadcrumb compose ordinary Buttons and flow layout.
;; They keep navigation state in caller-owned refs and do not create a second
;; focus or event system.

;;; Code:

(require 'subr-x)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)

(defun etaf-ui--navigation-items (items component)
  "Validate navigation ITEMS for COMPONENT and return them unchanged.
An item may carry an optional scalar `:count' shown after its label, and an
optional symbol `:ref' a caller can address the tab control by."
  (etaf-check-prop :items items (proper-list-p items)
                   "a list of item plists" component)
  (let (keys labels)
    (dolist (item items)
      (etaf-check-prop :items item
                       (and (proper-list-p item)
                            (plist-get item :key)
                            (stringp (plist-get item :label))
                            (not (string-empty-p (plist-get item :label)))
                            (let ((count (plist-get item :count)))
                              (or (null count) (numberp count) (stringp count)))
                            (let ((ref (plist-get item :ref)))
                              (or (null ref) (symbolp ref)))
                            (not (member (plist-get item :key) keys))
                            (not (member (plist-get item :label) labels)))
                       "unique non-nil :key, nonempty string :label, scalar :count and a symbol :ref"
                       component)
      (push (plist-get item :key) keys)
      (push (plist-get item :label) labels))
    items))

(defconst etaf-ui--tabs-hover-style
  (list :background-color
        (etaf-theme-token :ui-panel-hover-bg
                          (etaf-theme-token :ui-panel-bg "#F6F7F9"
                                            #'etaf-state-hover-shift)))
  "Cached `:hover-style' plist for unselected tabs.")

(etaf-define-component etaf-ui-tabs
    (&key items active on-change (variant 'underline) (framed t))
  "Render controlled navigation TABS.
ITEMS are plists with unique scalar :key and nonempty string :label; an
optional scalar :count renders after the label in the muted token color, and
an optional symbol :ref lets a caller address the tab control by name.
ACTIVE may be a value or ref; ON-CHANGE receives the selected key.

The default strip is one segmented bar: every tab carries the same hairline
frame, the chosen tab is filled with the panel surface, and its label uses
full-strength ink while the others stay muted.  The tabs have no gap and no
outer padding, so their frames read as one control.  A caller puts its content
under the strip; the strip never draws a second panel.  FRAMED nil leaves the
outer edges to a surrounding panel: the strip then draws only its dividers.

The strip is one Tab stop, entered at the selected tab: Left and Right move
focus inside it and RET selects the focused tab.  At either end the key is
consumed instead of wrapping or ringing."
  :render
  (let* ((items (etaf-ui--navigation-items items 'etaf-ui-tabs))
         (active (etaf-ui--reactive-value active))
         (last-idx (1- (length items))))
    (etaf-check-prop :active active
                     (cl-some (lambda (item) (equal active (plist-get item :key))) items)
                     "a key present in :items" 'etaf-ui-tabs)
    (etaf-check-prop :on-change on-change (functionp on-change)
                     "a function" 'etaf-ui-tabs)
    (etaf-check-prop :framed framed (booleanp framed)
                     "a boolean" 'etaf-ui-tabs)
    (etaf-node
     'row
     (list :class (format "etaf-tabs %s" variant) :role 'tablist
           :focus-group 'horizontal :width 'stretch :item-gap '(ch 0))
     (seq-map-indexed
      (lambda (item index)
        (let* ((key (plist-get item :key))
               (label (plist-get item :label))
               (count (plist-get item :count))
               (selected (equal key active))
               (tab-ref (plist-get item :ref))
               (tab-cls (concat "etaf-tab"
                                (if selected " selected" "")
                                (if framed " framed" "")
                                (if (or framed (< index last-idx)) " rule-right" "")
                                (if (and framed (zerop index)) " rule-left" "")))
               (content (when count
                          (etaf-view
                           (row :item-gap '(ch 0)
                             (expr (concat " " label " "))
                             (box :class "etaf-tab-count"
                               (expr (concat (if (numberp count)
                                                 (number-to-string count)
                                               count)
                                             " "))))))))
          (etaf-node
           'column
           (append
            (list :class tab-cls
                  :role 'tab
                  :tab-index 0
                  :pointer (unless selected 'hand)
                  :hover-style (unless selected etaf-ui--tabs-hover-style)
                  :aria-selected selected
                  :aria-label (if count (format "%s %s" label count) label)
                  :on-press (lambda () (funcall on-change key)))
            (when tab-ref (list :ref tab-ref)))
           (if count
               (list content)
             (list (concat " " label " "))))))
      items)))
  :styles
  ((".etaf-tab"
    :width max-content
    :color (etaf-theme-token :ui-muted-fg "#687386"))
   (".etaf-tab.selected"
    :color (etaf-theme-token :ui-panel-fg "#1F2328")
    :background-color (etaf-theme-token :ui-accent-soft-bg "#E8EFFD"))
   (".etaf-tab-count"
    :color (etaf-theme-token :ui-muted-fg "#687386"))
   (".etaf-tab.framed"
    :border-top-width (px 1) :border-top-style solid
    :border-top-color (etaf-theme-token :ui-panel-border "#D9DDE3")
    :border-bottom-width (px 1) :border-bottom-style solid
    :border-bottom-color (etaf-theme-token :ui-panel-border "#D9DDE3"))
   (".etaf-tab.rule-right"
    :border-right-width (px 1) :border-right-style solid
    :border-right-color (etaf-theme-token :ui-panel-border "#D9DDE3"))
   (".etaf-tab.rule-left"
    :border-left-width (px 1) :border-left-style solid
    :border-left-color (etaf-theme-token :ui-panel-border "#D9DDE3"))))

(defun etaf-ui--accordion-item-nodes
    (item last open multiple on-toggle line fg header-bg header-hover-bg)
  "Return header and optional body nodes for one `etaf-ui-accordion' ITEM."
  (let* ((key (plist-get item :key))
         (expanded (member key open))
         (content (plist-get item :content))
         (_ (etaf-check-prop :content content
                             (or (stringp content) (functionp content))
                             "a string or zero-argument function"
                             'etaf-ui-accordion))
         (body-view (when expanded
                      (cond
                       ((functionp content) (funcall content))
                       ((not (string-blank-p content))
                        (etaf-node 'etaf-ui-label (list :text content) nil)))))
         (has-body (and expanded body-view
                        (not (and (stringp body-view)
                                  (string-blank-p body-view))))))
    ;; A row that carries :ref keeps the same Host across a repaint, so a
    ;; caller that re-renders around the accordion updates the title in place
    ;; instead of leaving the previous header above the new one.
    (delq
     nil
     (list
      (etaf-node 'etaf-ui-button
                 (append
                  (list :label (etaf-ui--disclosure-label
                                (plist-get item :label)
                                (if expanded 'chevron-down 'chevron-right) t)
                        :aria-label (plist-get item :label)
                        :aria-expanded (if expanded t 'false)
                        :variant 'ghost
                        :color fg
                        :bgcolor header-bg
                        :hover-style (list :background-color header-hover-bg)
                        :width 'stretch
                        :pointer 'hand
                        :font-weight 'bold
                        :padding '((lh 0) (ch 2))
                        :border-bottom (when (or has-body (not last))
                                         (etaf-ui--style-border line))
                        :on-press
                        (lambda ()
                          (funcall on-toggle
                                   (if expanded
                                       (delete key (copy-sequence open))
                                     (if multiple
                                         (cons key (copy-sequence open))
                                       (list key))))))
                  (when-let* ((acc-ref (plist-get item :ref)))
                    (list :ref acc-ref)))
                 nil)
      (when has-body
        (etaf-node
         'box
         (append
          (list :class (if last
                           "etaf-accordion-body"
                         "etaf-accordion-body ruled"))
          (when-let* ((ref (plist-get item :ref)))
            (list :ref (intern (format "%s-body" ref)))))
         (list body-view)))))))

(etaf-define-component etaf-ui-accordion
    (&key items open on-toggle (multiple t))
  "Render disclosure ITEMS controlled by OPEN keys.
Each item has :key, :label and :content. Content may be a string or a
zero-argument function returning a View. MULTIPLE permits more than one open
section; ON-TOGGLE receives the next list of keys.

The headers share one bordered panel: each title is a compact full-width row
tinted with the panel surface and crisp primary ink, separated from its open
body and neighbouring rows by consistent hairlines."
  :validate
  (progn
    (etaf-ui--navigation-items items 'etaf-ui-accordion)
    (etaf-check-prop :multiple multiple (booleanp multiple) "a boolean" 'etaf-ui-accordion)
    (etaf-check-prop :on-toggle on-toggle (functionp on-toggle)
                     "a function" 'etaf-ui-accordion))
  :render
  (let* ((items (etaf-ui--navigation-items items 'etaf-ui-accordion))
         (open (etaf-ui--reactive-value open))
         (line (etaf-theme-token :ui-panel-border "#D9DDE3"))
         (fg (etaf-theme-token :ui-panel-fg "#252A2E"))
         (header-bg (etaf-theme-token :ui-panel-bg "#FFFDF8"))
         (header-hover-bg (etaf-theme-token
                           :ui-panel-hover-bg
                           (etaf-theme-token :ui-panel-bg "#FFFDF8"
                                             'etaf-ui--state-hover-shift)))
         (last-idx (1- (length items))))
    (etaf-check-prop :open open
                     (and (proper-list-p open)
                          (cl-every (lambda (key)
                                     (cl-some (lambda (item) (equal key (plist-get item :key))) items))
                                    open)
                          (or multiple (<= (length open) 1)))
                     "a list of item keys" 'etaf-ui-accordion)
    (etaf-node 'column '(:class "etaf-accordion")
      (cl-loop for item in items
               for index from 0
               append (etaf-ui--accordion-item-nodes
                       item (= index last-idx) open multiple on-toggle
                       line fg header-bg header-hover-bg))))
  :styles
  (("&" :width stretch :item-gap (lh 0) :overflow hidden
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#D9DDE3"))
   (".etaf-accordion-body"
    :width stretch :padding ((lh 1) (ch 2)))
   (".etaf-accordion-body.ruled"
    :border-bottom-width (px 1) :border-bottom-style solid
    :border-bottom-color (etaf-theme-token :ui-panel-border "#D9DDE3"))))

(etaf-define-component etaf-ui-breadcrumb (&key items on-select)
  "Render a breadcrumb trail from string ITEMS.
ON-SELECT, when supplied, receives the zero-based item index."
  :validate
  (progn
    (etaf-check-prop :items items (and (proper-list-p items) items)
                     "a nonempty list of strings" 'etaf-ui-breadcrumb)
    (dolist (item items)
      (etaf-check-prop :items item (stringp item) "strings" 'etaf-ui-breadcrumb))
    (etaf-check-prop :on-select on-select (or (null on-select) (functionp on-select))
                     "a function or nil" 'etaf-ui-breadcrumb))
  :render
  (etaf-node 'row '(:class "etaf-breadcrumb" :focus-group horizontal)
             (cl-loop for item in items for index from 0 append
                      (let ((selected-index index))
                       (list (if on-select
                                (etaf-node 'etaf-ui-button
                                           (list :label item :variant 'ghost
                                                 :aria-current
                                                 (= index (1- (length items)))
                                                 :on-press
                                                 (lambda ()
                                                   (funcall on-select selected-index)))
                                           nil)
                              (etaf-node 'etaf-ui-label (list :text item) nil))
                            (unless (= index (1- (length items)))
                              (etaf-node 'etaf-ui-label
                                         (list :text "/" :variant 'muted) nil))))))
  :styles
  (("&" :width stretch :item-gap (ch 1))))

(defun etaf-ui--steps-marker (list-style index)
  "Return the step marker LIST-STYLE draws at INDEX."
  (pcase list-style
    ('decimal (format "%d" index))
    ('bullet "*")
    (_ "")))

(defun etaf-ui--steps-vertical-item (item index list-style)
  "Return vertical step ITEM numbered INDEX under LIST-STYLE.
The number sits in a soft badge, and the body hangs from a rail so a reader
follows the order instead of re-reading the numbers."
  (let ((label (plist-get item :label))
        (content (plist-get item :content))
        (marker (etaf-ui--steps-marker list-style index)))
    (etaf-view
     (flex :class "etaf-steps-item" :width 'stretch
           :gap '((lh 0) (ch 1)) :align-items 'start
       (box :class "etaf-steps-marker" (expr marker))
       (column :class "etaf-steps-body" :width 'stretch :item-gap '(lh 0)
         (etaf-ui-label :text label :variant 'strong)
         (expr
          (cond ((functionp content) (funcall content))
                ((stringp content)
                 (etaf-view (etaf-ui-label :text content :variant 'default))))))))))

(defun etaf-ui--steps-vertical (items start list-style)
  "Return ITEMS laid out one row each, numbered from START."
  (etaf-view
   (column :class "etaf-steps vertical" :width 'stretch :item-gap '(lh 1)
     (expr
      (cl-loop
       for item in items
       for index from start
       collect (etaf-ui--steps-vertical-item item index list-style))))))

(defun etaf-ui--steps-horizontal (items current on-change)
  "Return the stepper strip of ITEMS with CURRENT selected."
  (etaf-check-prop :current current
                   (cl-some (lambda (item) (equal current (plist-get item :key)))
                            items)
                   "a key present in :items" 'etaf-ui-steps)
  (etaf-view
   (flex :class "etaf-steps" :width 'stretch :column-gap '(ch 1)
         :focus-group 'horizontal
         :row-gap '(lh 1) :flex-wrap 'wrap :align-items 'center
     (expr
      (cl-loop for item in items for index from 1 append
               (let* ((key (plist-get item :key))
                      (caption (plist-get item :label))
                      (label (format "%d  %s" index caption))
                      (active (equal key current)))
                 (list (etaf-view
                        (etaf-ui-button :label label :aria-label caption
                                     :aria-current active :aria-selected active
                                     :variant 'ghost
                                     :on-press (and on-change
                                                    (lambda () (funcall on-change key)))))
                       (when (< index (length items))
                         (etaf-view (etaf-ui-label :text "→" :variant 'muted))))))))))

(etaf-define-component etaf-ui-steps
    (&key items current on-change (orientation 'horizontal)
          (start 1) (list-style 'decimal))
  "Render ordered STEPS horizontally or as a static vertical list.
HORIZONTAL (the default) is a stepper strip of buttons and requires CURRENT
(and optionally calls ON-CHANGE).  VERTICAL lays one step per row as a static
numbered or bulleted list: a marker picked by LIST-STYLE (starting at START),
the label, and the step's optional :content, which may be a string or a
zero-argument function returning a View; vertical orientation ignores CURRENT
and ON-CHANGE."
  :validate
  (progn
    (etaf-ui--navigation-items items 'etaf-ui-steps)
    (etaf-check-prop :on-change on-change (or (null on-change) (functionp on-change))
                     "a function or nil" 'etaf-ui-steps)
    (etaf-check-prop :orientation orientation
                     (memq orientation '(horizontal vertical))
                     "horizontal or vertical" 'etaf-ui-steps)
    (etaf-check-prop :start start (and (integerp start) (>= start 0))
                     "a non-negative integer" 'etaf-ui-steps)
    (etaf-check-prop :list-style list-style (memq list-style '(decimal bullet none))
                     "decimal, bullet or none" 'etaf-ui-steps))
  :render
  (let ((current (etaf-ui--reactive-value current)))
    (if (eq orientation 'vertical)
        (etaf-ui--steps-vertical items start list-style)
      (etaf-ui--steps-horizontal items current on-change)))
  :styles
  ((".etaf-steps-marker"
    :width (ch 3) :text-align center :font-weight bold
    :color (etaf-theme-token :ui-accent "#2563EB")
    :background-color (etaf-theme-token :ui-accent-soft-bg "#E8EFFD"))
   (".etaf-steps-body"
    :border-left-width (px 1) :border-left-style solid
    :border-left-color (etaf-theme-token :ui-muted-fg "#687386")
    :padding ((lh 0) (ch 2) (lh 1) (ch 2)))))

(defun etaf-ui--hint-bar-item (key label)
  "Build one compact `[KEY] LABEL' pair for `etaf-ui-key-hint-bar'."
  (let ((cap (if (and (> (length key) 1)
                      (string-prefix-p "[" key)
                      (string-suffix-p "]" key))
                 key
               (format "[%s]" key))))
    (etaf-node
     'flex (list :align-items 'center :flex-shrink 0 :gap '((lh 0) (ch 1)))
     (list cap label))))

(etaf-define-component etaf-ui-key-hint-bar
    (&key items (show-core t))
  "Render a compact single-line bottom keyboard hint bar."
  :render
  (let ((parts nil))
    (dolist (it items)
      (let ((k (and (consp it) (if (keywordp (car it)) (plist-get it :key) (car it))))
            (l (and (consp it) (if (keywordp (car it)) (plist-get it :label) (cdr it)))))
        (when (and (stringp k) (stringp l))
          (push (etaf-ui--hint-bar-item k l) parts))))
    (when show-core
      (let ((qj (if (boundp 'etaf-key-quick-jump)
                    (symbol-value 'etaf-key-quick-jump)
                  "M-f"))
            (pal (if (boundp 'etaf-key-palette-open)
                     (symbol-value 'etaf-key-palette-open)
                   ":"))
            (hlp (if (boundp 'etaf-key-help-open)
                     (symbol-value 'etaf-key-help-open)
                   "?")))
        (when (stringp qj)
          (push (etaf-ui--hint-bar-item qj "Jump") parts))
        (when (stringp pal)
          (push (etaf-ui--hint-bar-item pal "Commands") parts))
        (when (stringp hlp)
          (push (etaf-ui--hint-bar-item hlp "Help") parts))))
    (etaf-node 'flex
               (list :class "etaf-key-hint-bar"
                     :align-items 'center
                     :flex-wrap 'nowrap :overflow 'hidden
                     :gap '((lh 0) (ch 2)))
               (nreverse parts)))
  :styles
  (("&" :width stretch :color (etaf-theme-token :ui-muted-fg "#687386"))))

(provide 'etaf-ui-navigation)
;;; etaf-ui-navigation.el ends here
