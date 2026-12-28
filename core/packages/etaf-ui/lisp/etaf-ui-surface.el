;;; etaf-ui-surface.el --- Composable retained floating panels -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Ebox owns placement, occlusion and focus. These Components own the panel
;; presentation and dismissal policy; each panel is an ETAF modal focus scope,
;; so Tab, arrows and Escape stay inside it while it is open.  A modal's
;; backdrop keeps the application underneath painted and dims it through
;; Ebox's backdrop filter instead of covering it with an opaque color.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)
(require 'etaf-ui-input)
(require 'etaf-ui-icon)
(require 'etaf-ui-surface-portal)

;;;###autoload
(defun etaf-ui-dismiss-outside-press ()
  "Dismiss every mounted floating surface the current press did not land in.
Call from the `:on-press' or `:on-press-capture' callback of a Host enclosing
the application, such as a shell root.  Each dialog, launcher, switcher,
popover, menu or drawer mounted in the event's Runtime whose panel does not
contain the pressed Host receives its dismissal, which requests its
`:on-close'.  A surface opened by the press being handled is not mounted yet
and stays open.  Return the number of surfaces dismissed.  Outside an event
callback signal `etaf-event-error'."
  (let ((runtime (etaf-current-runtime))
        (dismissed 0))
    (unless runtime
      (signal 'etaf-event-error
              (list "Dismissing surfaces requires a Host event callback")))
    (dolist (entry (copy-sequence etaf-ui--open-surfaces))
      (let ((owner (car entry))
            (panel (cadr entry))
            (close-fn (cddr entry)))
        (when (and (eq owner runtime)
                   (memq entry etaf-ui--open-surfaces)
                   (not (and panel (etaf-event-target-within-p panel))))
          (cond
           ((functionp close-fn)
            (funcall close-fn)
            (cl-incf dismissed))
           ((and (etaf-host-ref-live-p runtime panel)
                 (let ((props (etaf-runtime-host-props-for runtime panel)))
                   (and (not (plist-get props :disabled))
                        (functionp (plist-get props :on-dismiss)))))
            (etaf-dispatch-event runtime panel 'dismiss)
            (cl-incf dismissed))))))
    dismissed))

(defun etaf-ui--modal-border-color (palette panel-bg accent fallback)
  "Return an elevated accent-tinted hairline border color for a centered modal."
  (let* ((bg (etaf-ui--color-hex (etaf-ui--resolve-theme-token palette panel-bg)))
         (ac (etaf-ui--color-hex (etaf-ui--resolve-theme-token palette accent))))
    (if (and bg ac)
        (let* ((lum (or (etaf-ui--color-luminance bg) 0.0))
               (strength (if (>= lum 0.5) 0.58 0.52)))
          (etaf-color-mix bg ac strength))
      fallback)))

(defun etaf-ui--window-visible-top-line (buffer)
  "Return the 0-based buffer line shown at the top of BUFFER's window."
  (or (when-let* (((buffer-live-p buffer))
                  (rt (etaf-runtime-for-buffer buffer))
                  ((etaf-runtime-mounted-p rt))
                  ((fboundp 'etaf-viewport-state))
                  (vstate (funcall (symbol-function 'etaf-viewport-state) rt))
                  (scroll-top (plist-get vstate :scroll-top))
                  ((integerp scroll-top)))
        (max 0 scroll-top))
      (let ((win (and (buffer-live-p buffer)
                      (or (and (eq (window-buffer (selected-window)) buffer)
                               (selected-window))
                          (get-buffer-window buffer t)))))
        (if (and (window-live-p win) (> (window-start win) (point-min)))
            (with-current-buffer buffer
              (save-restriction
                (widen)
                (count-lines (point-min)
                             (save-excursion
                               (goto-char (window-start win))
                               (line-beginning-position)))))
          0))))

(defun etaf-ui--panel-has-focus-stop-p (runtime panel)
  "Return non-nil when PANEL's subtree in RUNTIME has at least one tab stop."
  (and (etaf-host-ref-live-p runtime panel)
       (etaf-host-ref-position runtime panel)
       (cl-some
        (lambda (entry)
          (let* ((ref (car entry))
                 (props (cdr entry))
                 (ti (plist-get props :tab-index)))
            (and (integerp ti) (>= ti 0)
                 (not (plist-get props :disabled))
                 (etaf-host-ref-live-p runtime ref)
                 (or (etaf-host-ref-position runtime ref)
                     (etaf-host-ref-geometry runtime ref))
                 (member panel (etaf-runtime-host-ancestor-refs runtime ref)))))
        (etaf-runtime-host-props-entries runtime))))

(defun etaf-ui--resolve-surface-placement (anchor placement side center)
  "Resolve Ebox placement symbol from ANCHOR, PLACEMENT, SIDE and CENTER."
  (cond (anchor placement)
        ((memq side '(left right top bottom)) side)
        ((and center (not side)) 'center)
        (t placement)))

(defun etaf-ui--inbuf-surface-panel
    (panel buffer dims anchor placement side width title on-close
           modal center compact z-index keys keymap on-direction body footer)
  "Build the in-buffer floating panel `column' node."
  (let* ((theme (etaf-ui--style-tokens
                 :ui-panel-bg :ui-panel-border :ui-accent))
         (vp-h (plist-get dims :viewport-height))
         (bounded-w-px (plist-get dims :bounded-width-px))
         (bounded-h-rows (plist-get dims :bounded-height-rows))
         (unanchored-modal (and modal (not anchor)))
         (visible-top (if (or center unanchored-modal side)
                          (etaf-ui--window-visible-top-line buffer)
                        0))
         (elevated-p (and modal (or center (not side))))
         (inherited (and elevated-p (etaf-ui--current-theme-plist)))
         (elevated-border
          (when elevated-p
            (etaf-ui--modal-border-color
             inherited
             (plist-get theme :ui-panel-bg)
             (plist-get theme :ui-accent)
             (plist-get theme :ui-panel-border))))
         (max-h (when (and modal (not (memq side '(left right))))
                  (if bounded-h-rows
                      (list 'lh bounded-h-rows)
                    (when vp-h
                      (list 'lh (max 6 (floor (* vp-h
                                                 (if (memq side '(top bottom))
                                                     0.72 0.88)))))))))
         (props
          (list :ref panel :class "etaf-floating-panel"
                :z-index (or z-index 1002)
                :role (if modal 'dialog 'group) :tab-index -1
                :aria-label (or title "Dialog") :on-dismiss on-close
                :keys keys :keymap keymap
                :on-direction on-direction :focus-scope 'modal
                :anchor anchor
                :placement (etaf-ui--resolve-surface-placement
                            anchor placement side center)
                :top (cond (anchor '(lh 0))
                           ((or center unanchored-modal side)
                            (list 'lh visible-top))
                           (t '(lh 2)))
                :height (cond (bounded-h-rows (list 'lh bounded-h-rows))
                              ((memq side '(left right))
                               (if vp-h (list 'lh vp-h) '(% 100))))
                :max-height max-h
                :width (if bounded-w-px (list 'px bounded-w-px) width)
                :item-gap '(lh 0)
                :overflow (when (and (or modal side) vp-h) 'scroll))))
    (when (and elevated-border
               (not (equal elevated-border (plist-get theme :ui-panel-border))))
      (setq props (cons :border-color (cons elevated-border props))))
    (etaf-node
     'column props
     (etaf-ui--surface-card-children
      title (and modal on-close) compact (or modal side) body footer))))

(etaf-define-component etaf-ui--inbuf-surface
    (&key anchor (placement 'bottom-start) side (width '(ch 32)) height
          title on-close modal center compact (backdrop t) backdrop-brightness
          keys keymap on-direction animated body footer)
  "Render an in-buffer floating panel and manage its modal focus lifecycle."
  :bindings
  ((panel (etaf-local-ref 'panel))
   (backdrop-ref (etaf-local-ref 'backdrop))
   (z-pair (etaf-ui--next-surface-z))
   (buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (return-focus (etaf-ui--capture-return-focus buffer))
   (init-brightness (etaf-ui--resolve-backdrop-brightness
                     (etaf-ui--reactive-value backdrop-brightness)))
   (use-anim (and animated modal backdrop etaf-animation-enabled
                  (< init-brightness 1.0)
                  (not (etaf-ui--buffer-has-raster-images-p buffer))))
   (backdrop-target
    (when use-anim
      (etaf-ref (etaf-ui--modal-backdrop-start-for init-brightness))))
   (backdrop-level
    (when backdrop-target
      (etaf-transition backdrop-target
                       :duration etaf-ui--modal-backdrop-duration
                       :easing 'ease-out
                       :name 'etaf-modal-backdrop)))
   (bb-prop (etaf-prop :backdrop-brightness)))
  :setup
  (let ((cleanup nil)
        (registration nil))
    (etaf-on-mounted
     (lambda ()
       (setq cleanup (etaf-ui--surface-return buffer return-focus))
       (let ((rt (or (etaf-current-runtime) (etaf-runtime-for-buffer buffer))))
         (when rt
           (setq registration (cons rt (cons panel nil)))
           (push registration etaf-ui--open-surfaces))
         (when backdrop-target
           (setf (etaf-value backdrop-target)
                 (etaf-ui--resolve-backdrop-brightness
                  (etaf-ui--reactive-value (etaf-value bb-prop)))))
         (when (and rt (etaf-host-ref-live-p rt panel)
                    (etaf-host-ref-position rt panel))
           (if (etaf-ui--panel-has-focus-stop-p rt panel)
               (etaf-focus-within rt panel)
             (etaf-focus rt panel))))))
    (etaf-on-unmounted
     (lambda ()
       (when cleanup (funcall cleanup))
       (when registration
         (setq etaf-ui--open-surfaces (delq registration etaf-ui--open-surfaces)
               registration nil)
         (etaf-ui--release-surface-z))
       (etaf-ui--restore-surface-focus buffer return-focus))))
  :render
  (let* ((_ animated)
         (dims (etaf-ui--surface-dimensions
                width height modal center anchor side (etaf-current-runtime)))
         (target-brightness
          (etaf-ui--resolve-backdrop-brightness
           (etaf-ui--reactive-value backdrop-brightness)))
         (backdrop-node
          (when (and modal backdrop)
            (etaf-node 'etaf-ui--modal-backdrop
                       (list :ref backdrop-ref
                             :level backdrop-level
                             :target-brightness target-brightness
                             :use-portal nil
                             :z-index (car z-pair)
                             :on-close on-close)
                       nil)))
         (content
          (etaf-ui--inbuf-surface-panel
           panel buffer dims anchor placement side width title on-close
           modal center compact (cdr z-pair)
           keys keymap on-direction body footer)))
    (cond
     (backdrop-node (etaf-node 'fragment nil (list backdrop-node content)))
     (modal (etaf-node 'fragment nil (list content)))
     (t content)))
  :styles
  (("&" :position absolute :layer root :z-index 1001 :left (px 0)
        :padding ((lh 0) (ch 0))
        :color (etaf-theme-token :ui-panel-fg "#252A2E")
        :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8")
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-surface-header"
    :width stretch :flex-direction row
    :justify-content space-between :align-items center
    :padding ((lh 0) (ch 2))
    :border-bottom-width (px 1) :border-bottom-style solid
    :border-bottom-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-surface-footer"
    :width stretch :flex-direction row
    :justify-content flex-end :align-items center
    :gap ((lh 0) (ch 1)) :padding ((lh 0) (ch 2)))
   (".etaf-surface-footer-air" :height (lh 1))))

(etaf-define-component etaf-ui--open-surface
    (&key anchor (placement 'bottom-start) side (width '(ch 32)) height
          title on-close modal center compact (backdrop t) backdrop-brightness
          keys keymap on-direction animated)
  "Render one open floating surface via child-frame Portal or in-buffer Ebox."
  :render
  (let ((body-slot (etaf-current-slot 'default))
        (footer-slot (etaf-current-slot 'footer)))
    (if (etaf-ui--portal-eligible-p modal center anchor side)
        (let* ((dims (etaf-ui--surface-dimensions
                      width height modal center anchor side
                      (etaf-current-runtime)))
               (cell (plist-get dims :cell))
               (portal-spec
                (list :title title
                      :compact compact
                      :width-px (or (plist-get dims :bounded-width-px)
                                    (plist-get dims :requested-width-px)
                                    (* 48 cell))
                      :height-rows (plist-get dims :bounded-height-rows)
                      :max-height-rows (plist-get dims :portal-max-rows)
                      :on-close on-close
                      :keys keys
                      :keymap keymap
                      :on-direction on-direction
                      :appearance (etaf-appearance)
                      :theme (etaf-ui--build-portal-palette
                              (etaf-ui--current-theme-plist)))))
          (etaf-node 'etaf-ui--modal-portal-bridge
                     (list :spec portal-spec
                           :body body-slot
                           :footer footer-slot
                           :backdrop (and modal backdrop t)
                           :backdrop-brightness backdrop-brightness
                           :animated animated
                           :on-close on-close)
                     nil))
      (etaf-node 'etaf-ui--inbuf-surface
                 (list :anchor anchor :placement placement :side side
                       :width width :height height :title title
                       :on-close on-close :modal modal :center center
                       :compact compact :backdrop backdrop
                       :backdrop-brightness backdrop-brightness
                       :keys keys :keymap keymap :on-direction on-direction
                       :animated animated
                       :body body-slot :footer footer-slot)
                 nil))))

(defun etaf-ui--valid-anchor-p (anchor)
  "Return non-nil when ANCHOR is a nonempty semantic Host ID."
  (and anchor (or (symbolp anchor)
                  (and (stringp anchor) (not (string-empty-p anchor))))))

(etaf-define-component etaf-ui-popover
    (&key open anchor (placement 'bottom-start) (width '(ch 32)) title on-close)
  "Show controlled OPEN content anchored to a semantic ID."
  :validate
  (progn
    (etaf-check-prop :on-close on-close (functionp on-close)
                     "a function" 'etaf-ui-popover)
    (etaf-check-prop :anchor anchor (etaf-ui--valid-anchor-p anchor)
                     "a nonempty semantic ID" 'etaf-ui-popover)
    (etaf-check-prop :title title (or (null title) (stringp title))
                     "a string or nil" 'etaf-ui-popover))
  :render
  (when (etaf-ui--reactive-value open)
    (etaf-node 'etaf-ui--open-surface
               (list :anchor anchor :placement placement :width width
                     :title title :on-close on-close)
               (etaf-current-slot 'default)
               (list (cons 'footer (etaf-current-slot 'footer))))))

(defun etaf-ui--validate-modal-surface
    (component placement modal backdrop-brightness height compact close-label
               title on-close)
  "Validate shared modal surface props for COMPONENT."
  (let ((bb (etaf-ui--reactive-value backdrop-brightness)))
    (etaf-check-prop :on-close on-close (functionp on-close)
                     "a function" component)
    (etaf-check-prop :title title (or (null title) (stringp title))
                     "a string or nil" component)
    (etaf-check-prop :placement placement
                     (memq placement '(center left right top bottom))
                     "center, left, right, top or bottom" component)
    (etaf-check-prop :modal modal (booleanp modal) "a boolean" component)
    (etaf-check-prop :backdrop-brightness bb
                     (or (null bb) (and (numberp bb) (<= 0.0 bb) (<= bb 1.0)))
                     "nil or a number between 0.0 and 1.0" component)
    (etaf-check-prop :height height
                     (or (null height)
                         (and (proper-list-p height)
                              (= (length height) 2)
                              (eq (car height) 'lh)
                              (integerp (cadr height))
                              (> (cadr height) 0)))
                     "nil or (lh POSITIVE-INTEGER)" component)
    (etaf-check-prop :compact compact (booleanp compact) "a boolean" component)
    (etaf-check-prop :close-label close-label
                     (or (null close-label) (stringp close-label))
                     "a string or nil" component)))

(cl-defun etaf-ui--render-modal-surface
    (&key open placement modal (backdrop t) width side height compact title
          close-label backdrop-brightness keys keymap on-direction animated
          on-close)
  "Render a controlled modal surface shared by dialog and drawer."
  (when (etaf-ui--reactive-value open)
    (etaf-node
     'etaf-ui--open-surface
     (list :modal modal
           :center (eq placement 'center)
           :placement placement
           :side side
           :backdrop backdrop
           :backdrop-brightness backdrop-brightness
           :title title
           :width width :height height :compact compact
           :on-close on-close :keys keys :keymap keymap
           :on-direction on-direction
           :animated (if (eq animated 'inherit)
                         etaf-ui-modal-backdrop-animated
                       animated))
     (etaf-current-slot 'default)
     (list (cons 'footer
                 (append (etaf-current-slot 'footer)
                         (when close-label
                           (list (etaf-node 'etaf-ui-button
                                            (list :label close-label
                                                  :variant 'secondary
                                                  :on-press on-close)
                                            nil)))))))))

(etaf-define-component etaf-ui-dialog
    (&key open (title "Dialog") placement (width '(ch 48)) height compact
          (close-label "Close") on-close (backdrop t) backdrop-brightness
          keys keymap on-direction (animated 'inherit))
  "Show a controlled modal panel with default content and a footer slot.
PLACEMENT defaults to `etaf-ui-modal-placement' (`center', `right', `left',
`top' or `bottom').  BACKDROP-BRIGHTNESS optionally overrides
`etaf-ui-modal-backdrop-brightness' (`0.0' to `1.0')."
  :validate
  (etaf-ui--validate-modal-surface
   'etaf-ui-dialog
   (or (etaf-ui--reactive-value placement) etaf-ui-modal-placement)
   t backdrop-brightness height compact close-label title on-close)
  :render
  (let ((pl (or (etaf-ui--reactive-value placement) etaf-ui-modal-placement)))
    (etaf-ui--render-modal-surface
     :open open :modal t :backdrop backdrop
     :placement pl :side (unless (eq pl 'center) pl)
     :width width :height height :compact compact :title title
     :close-label close-label :backdrop-brightness backdrop-brightness
     :keys keys :keymap keymap :on-direction on-direction
     :animated animated :on-close on-close)))

(etaf-define-component etaf-ui-tooltip
    (&key open anchor text (placement 'top-start) on-close)
  "Show short controlled TEXT near ANCHOR.
Tooltip visibility is controlled by OPEN; applications may toggle it from a
button or another host event. It does not invent a second hover event system."
  :validate
  (progn
    (etaf-check-prop :anchor anchor (etaf-ui--valid-anchor-p anchor)
                     "a nonempty semantic ID" 'etaf-ui-tooltip)
    (etaf-check-prop :text text (stringp (etaf-ui--reactive-value text))
                     "a string or reactive string" 'etaf-ui-tooltip)
    (etaf-check-prop :on-close on-close (functionp on-close)
                     "a function" 'etaf-ui-tooltip))
  :render
  (when (etaf-ui--reactive-value open)
    (etaf-node 'etaf-ui-popover
               (list :open t :anchor anchor :placement placement :width '(ch 32)
                     :on-close on-close)
               (list (etaf-node 'etaf-ui-label
                                (list :text text :variant 'default) nil)))))

(etaf-define-component etaf-ui-toast
    (&key open anchor message (title "Notification") (variant 'info) on-close)
  "Show controlled MESSAGE as a dismissible anchored notification.
The caller owns OPEN and chooses when the toast is removed; VARIANT controls
the message's semantic color. Anchored placement follows Popover."
  :validate
  (progn
    (etaf-check-prop :anchor anchor (etaf-ui--valid-anchor-p anchor)
                     "a nonempty semantic ID" 'etaf-ui-toast)
    (etaf-check-prop :message message (stringp (etaf-ui--reactive-value message))
                     "a string or reactive string" 'etaf-ui-toast)
    (etaf-check-prop :title title (stringp title) "a string" 'etaf-ui-toast)
    (etaf-check-prop :variant variant
                     (memq variant '(neutral success warning danger info))
                     "neutral, success, warning, danger or info" 'etaf-ui-toast)
    (etaf-check-prop :on-close on-close (functionp on-close)
                     "a function" 'etaf-ui-toast))
  :render
  (when (etaf-ui--reactive-value open)
    (etaf-node 'etaf-ui-popover
               (list :open t :anchor anchor :placement 'top-end :width '(ch 42)
                     :title title :on-close on-close)
               (list (etaf-node 'column nil
                                (list (etaf-node 'etaf-ui-badge
                                                 (list :text (capitalize (symbol-name variant))
                                                       :variant variant) nil)
                                      (etaf-node 'etaf-ui-label
                                                 (list :text message) nil)))))))

(defun etaf-ui--menu-entry (item iconic close on-select &optional menu-id item-refs)
  "Return the popover row selecting ITEM after CLOSE runs.
ICONIC rows reserve an icon cell so labels align when ITEM has no :icon.
MENU-ID and ITEM-REFS provide stable uninterned per-item `:ref' symbols."
  (let* ((key (plist-get item :key))
         (disabled (plist-get item :disabled))
         (item-ref
          (if item-refs
              (or (gethash key item-refs)
                  (puthash key (make-symbol (format "%s-item-%s"
                                                    (or menu-id "etaf-menu") key))
                           item-refs))
            (make-symbol (format "%s-item-%s" (or menu-id "etaf-menu") key))))
         (press (lambda () (funcall close) (funcall on-select key))))
    (if (not iconic)
        (etaf-node 'etaf-ui-button
                   (list :key key :ref item-ref
                         :label (plist-get item :label)
                         :variant 'ghost :disabled disabled :on-press press)
                   nil)
      (etaf-node
       'flex
       (list :key key :ref item-ref
             :flex-direction 'row :align-items 'center :width 'stretch
             :column-gap '(ch 1) :padding-inline '(ch 1)
             :role 'menuitem :aria-label (plist-get item :label)
             :disabled disabled :tab-index (unless disabled 0)
             :color (etaf-ui--style-token (if disabled :ui-muted-fg :ui-fg))
             :hover-style (unless disabled
                            (list :background-color
                                  (etaf-theme-token
                                   :ui-accent-soft-bg
                                   (etaf-theme-token :ui-bg "#FFFDF8"
                                                     'etaf-ui--state-hover-shift))))
             :pointer (unless disabled 'hand)
             :on-press (unless disabled press))
       (list (if-let* ((icon (plist-get item :icon)))
                 (etaf-ui-icon icon :min-width 2)
               (etaf-node 'box (list :width '(ch 2)) (list "")))
             (etaf-node 'text nil (list (plist-get item :label))))))))

(etaf-define-component etaf-ui-dropdown-menu
    (&key (label "Actions") items on-select disabled (width '(ch 28)) icon
          (placement 'bottom-start))
  "Open an anchored menu of ITEMS and pass the selected key to ON-SELECT.
ICON makes the trigger that icon, with LABEL as its help and accessible name.
Items may carry an :icon shown before the label.  PLACEMENT follows
`etaf-ui-popover'."
  :bindings ((open (etaf-ref nil))
             (anchor (symbol-name (gensym "etaf-menu-")))
             (item-refs (make-hash-table :test #'equal)))
  :render
  (progn
    (etaf-ui--check-menu-items items 'etaf-ui-dropdown-menu)
    (etaf-check-prop :label label (stringp label) "a string" 'etaf-ui-dropdown-menu)
    (etaf-check-prop :on-select on-select (or (null on-select) (functionp on-select))
                     "a function or nil" 'etaf-ui-dropdown-menu)
    (let* ((enabled (and (not disabled) on-select
                         (cl-some (lambda (item) (not (plist-get item :disabled))) items)))
           (toggle (lambda () (setf (etaf-value open) (not (etaf-value open)))))
           (close (lambda () (setf (etaf-value open) nil)))
           (iconic (cl-some (lambda (item) (plist-get item :icon)) items)))
      (etaf-node
       'fragment nil
       (list
        (if icon
            (etaf-ui-icon icon :id anchor :help-echo label
                          :on-press (and enabled toggle))
          (etaf-node 'etaf-ui-button
                     (list :id anchor
                           :label (etaf-ui--disclosure-label label 'chevron-down)
                           :aria-label label
                           :disabled (not enabled) :variant 'secondary
                           :on-press toggle)
                     nil))
        (etaf-node
         'etaf-ui-popover
         (list :open (and enabled (etaf-value open)) :anchor anchor :width width
               :placement placement :on-close close)
         (mapcar (lambda (item)
                   (etaf-ui--menu-entry item iconic close on-select anchor item-refs))
                 items)))))))

(etaf-define-component etaf-ui-context-menu
    (&key (label "More") items on-select disabled (width '(ch 30)))
  "Render a compact context action surface from ITEMS.
The trigger is an ordinary Ebox Button so keyboard, mouse and focus behavior
remain shared with DropdownMenu; applications may place it beside any target."
  :render
  (etaf-node 'etaf-ui-dropdown-menu
             (list :label label :items items :on-select on-select
                   :disabled disabled :width width)
             nil))

(etaf-define-component etaf-ui-drawer
    (&key open (title "Drawer") (placement 'right) width height compact
          close-label (modal t) backdrop-brightness keys keymap on-direction
          (animated 'inherit) on-close)
  "Show a controlled edge or centered sheet with default content and footer.
PLACEMENT is `right', `left', `top', `bottom' or `center'."
  :validate
  (etaf-ui--validate-modal-surface
   'etaf-ui-drawer (etaf-ui--reactive-value placement) modal
   backdrop-brightness height compact close-label title on-close)
  :render
  (let* ((pl (etaf-ui--reactive-value placement))
         (eff-width (cond
                     (width width)
                     ((memq pl '(top bottom)) '(% 100))
                     ((eq pl 'center) '(ch 48))
                     (t '(ch 42)))))
    (etaf-ui--render-modal-surface
     :open open :placement pl :modal modal :side (unless (eq pl 'center) pl)
     :width (if (eq pl 'center) eff-width (list 'min eff-width '(% 100)))
     :height height :compact compact :title title :close-label close-label
     :backdrop-brightness backdrop-brightness :keys keys :keymap keymap
     :on-direction on-direction :animated animated :on-close on-close)))

(provide 'etaf-ui-surface)
;;; etaf-ui-surface.el ends here
