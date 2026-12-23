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
           (muted (etaf-theme-token :ui-muted-fg "#687386"))
           (ink (etaf-theme-token :ui-panel-fg "#1F2328"))
           (surface (etaf-theme-token :ui-accent-soft-bg "#E8EFFD"))
           (hover-bg (etaf-theme-token :ui-panel-bg "#F6F7F9"
                                       #'etaf-ui--state-hover-shift))
           (line (etaf-theme-token :ui-panel-border "#D9DDE3")))
    (etaf-check-prop :active active (cl-some (lambda (item) (equal active (plist-get item :key))) items)
                     "a key present in :items" 'etaf-ui-tabs)
    (etaf-check-prop :on-change on-change (functionp on-change)
                     "a function" 'etaf-ui-tabs)
    (etaf-check-prop :framed framed (booleanp framed)
                     "a boolean" 'etaf-ui-tabs)
    (etaf-node 'row
               (list :class (format "etaf-tabs %s" variant) :role 'tablist
                     :focus-group 'horizontal
                     :width 'stretch :item-gap '(ch 0))
      (seq-map-indexed
       (lambda (item index)
         (let* ((key (plist-get item :key))
                (label (plist-get item :label))
                (count (plist-get item :count))
                (selected (equal key active))
                (tab-ref (plist-get item :ref))
                (content (when count
                           (etaf-view
                            (row :item-gap '(ch 0)
                              (text (expr (concat " " label " ")))
                              (box :color muted
                                (text (expr (concat
                                             (if (numberp count)
                                                 (number-to-string count)
                                               count)
                                             " ")))))))))
           ;; A tab is a box, not a Button: the catalog's button paints a
           ;; selected fill, and a tablist marks its choice with a filled
           ;; segment inside a shared hairline frame.  Only the first tab
           ;; draws a left edge; the others share their neighbour's right
           ;; edge, so the dividers stay one pixel wide.  Only unselected tabs
           ;; carry hover feedback so active states never stack.
           (etaf-node 'column
                      (append
                       (list :role 'tab
                             :tab-index 0
                             :width 'max-content
                             :color (if selected ink muted)
                             :background-color (and selected surface)
                             :pointer (unless selected 'hand)
                             :hover-style (unless selected
                                            (list :background-color hover-bg))
                             :border-top (when framed
                                           (etaf-ui--style-border line))
                             :border-right
                             (when (or framed (< index (1- (length items))))
                               (etaf-ui--style-border line))
                             :border-bottom (when framed
                                              (etaf-ui--style-border line))
                             :border-left (when (and framed (zerop index))
                                            (etaf-ui--style-border line))
                             :aria-selected selected
                             :aria-label (if count
                                             (format "%s %s" label count)
                                           label)
                             :on-press (lambda () (funcall on-change key)))
                       (when tab-ref
                         (list :ref tab-ref)))
                      ;; A tab paints its own label: the box is the control
                      ;; the pointer and the keyboard address, and the text
                      ;; inside it is what the reader sees.
                      (if count
                          (list content)
                        (list (etaf-node 'text nil
                                         (list (concat " " label " "))))))))
       items))))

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
                                             'etaf-ui--state-hover-shift))))
    (etaf-check-prop :open open
                     (and (proper-list-p open)
                          (cl-every (lambda (key)
                                     (cl-some (lambda (item) (equal key (plist-get item :key))) items))
                                    open)
                          (or multiple (<= (length open) 1)))
                     "a list of item keys" 'etaf-ui-accordion)
    (etaf-node 'column
               (list :class "etaf-accordion" :width 'stretch
                     :item-gap '(lh 0)
                     :border (etaf-ui--style-border line)
                     :overflow 'hidden)
      (cl-loop
       for item in items
       for index from 0
       append
       (let* ((key (plist-get item :key))
              (expanded (member key open))
              (content (plist-get item :content))
              (last (= index (1- (length items))))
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
         ;; caller that re-renders around the accordion updates the title in
         ;; place instead of leaving the previous header above the new one.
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
               (list :width 'stretch
                     :padding '((lh 1) (ch 2))
                     :border-bottom (unless last (etaf-ui--style-border line)))
               (when-let* ((ref (plist-get item :ref)))
                 (list :ref (intern (format "%s-body" ref)))))
              (list body-view))))))))))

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
  (etaf-node 'row (list :class "etaf-breadcrumb" :width 'stretch
                        :item-gap '(ch 1) :focus-group 'horizontal)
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
                                         (list :text "/" :variant 'muted) nil)))))))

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
        (marker (etaf-ui--steps-marker list-style index))
        (muted (etaf-theme-token :ui-muted-fg "#687386"))
        (accent (etaf-theme-token :ui-accent "#2563EB"))
        (soft (etaf-theme-token :ui-accent-soft-bg "#E8EFFD")))
    (etaf-view
     (flex :class "etaf-steps-item" :width 'stretch
           :gap '((lh 0) (ch 1)) :align-items 'start
       (box :class "etaf-steps-marker" :width '(ch 3)
            :text-align 'center :font-weight 'bold
            :color accent :background-color soft
         (expr marker))
       (column :class "etaf-steps-body" :width 'stretch :item-gap '(lh 0)
               :border-left (etaf-ui--style-border muted)
               :padding '((lh 0) (ch 2) (lh 1) (ch 2))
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
      (etaf-ui--steps-horizontal items current on-change))))

(defun etaf-ui--hint-bar-item (key label muted)
  "Build one compact `[KEY] LABEL' pair for `etaf-ui-key-hint-bar'."
  (let ((cap (if (and (> (length key) 1)
                      (string-prefix-p "[" key)
                      (string-suffix-p "]" key))
                 key
               (format "[%s]" key))))
    (etaf-node
     'flex (list :align-items 'center :flex-shrink 0 :gap '((lh 0) (ch 1)))
     (list (etaf-node 'text (list :color muted) (list cap))
           (etaf-node 'text (list :color muted) (list label))))))

(etaf-define-component etaf-ui-key-hint-bar
    (&key items (show-core t))
  "Render a compact single-line bottom keyboard hint bar."
  :render
  (let* ((tokens (etaf-ui--style-tokens :ui-muted-fg))
         (muted (or (plist-get tokens :ui-muted-fg) "#687386"))
         (parts nil))
    (dolist (it items)
      (let ((k (and (consp it) (if (keywordp (car it)) (plist-get it :key) (car it))))
            (l (and (consp it) (if (keywordp (car it)) (plist-get it :label) (cdr it)))))
        (when (and (stringp k) (stringp l))
          (push (etaf-ui--hint-bar-item k l muted) parts))))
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
          (push (etaf-ui--hint-bar-item qj "Jump" muted) parts))
        (when (stringp pal)
          (push (etaf-ui--hint-bar-item pal "Commands" muted) parts))
        (when (stringp hlp)
          (push (etaf-ui--hint-bar-item hlp "Help" muted) parts))))
    (etaf-node 'flex
               (list :class "etaf-key-hint-bar"
                     :width 'stretch :align-items 'center
                     :flex-wrap 'nowrap :overflow 'hidden
                     :gap '((lh 0) (ch 2)) :color muted)
               (nreverse parts))))

(provide 'etaf-ui-navigation)
;;; etaf-ui-navigation.el ends here
