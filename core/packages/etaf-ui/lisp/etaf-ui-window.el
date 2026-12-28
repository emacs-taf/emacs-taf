;;; etaf-ui-window.el --- Controlled movable and resizable surfaces -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Window and panel shells are presentational, controlled Components.  They
;; project caller-owned geometry to Ebox and report gestures to caller-owned
;; callbacks.  They deliberately do not keep window state, assign z-order or
;; implement a workspace/window manager.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)

(defun etaf-ui--window-unicode-controls-p ()
  "Return non-nil when single-cell Unicode traffic-light glyphs can display."
  (and (char-displayable-p ?●)
       (char-displayable-p ?×)
       (char-displayable-p ?−)))

(defun etaf-ui--window-control-glyph (kind)
  "Return a single-cell face-rendered traffic-light glyph for KIND.
KIND is `idle', `close', `minimize' or `zoom'.  The Host `:color' paints the
glyph directly through Emacs faces without inline SVG or `create-image', so
active/inactive changes stay retained paint updates and hover never shifts
neighboring controls.  Non-Unicode terminals fall back to one-cell ASCII."
  (if (etaf-ui--window-unicode-controls-p)
      (pcase kind
        ('close "×")
        ('minimize "−")
        ('zoom "+")
        (_ "●"))
    (pcase kind
      ('close "x")
      ('minimize "-")
      ('zoom "+")
      (_ "o"))))

(defun etaf-ui--window-callback (property value component)
  "Validate optional callback VALUE for COMPONENT PROPERTY."
  (etaf-check-prop property value (or (null value) (functionp value))
                   "a function or nil" component)
  value)

(defun etaf-ui--window-mode (mode)
  "Return the live symbolic MODE value for a controlled window."
  (let ((mode (etaf-ui--reactive-value mode)))
    (etaf-check-prop :mode mode (memq mode '(normal minimized maximized))
                     "normal, minimized or maximized" 'etaf-ui-window)
    mode))

(defun etaf-ui--window-control-inactive-color ()
  "Return the Theme token painting every traffic light of an inactive window."
  (etaf-ui--style-token :ui-window-title-fg))

(etaf-define-component etaf-ui--window-control-surface
    (&key active color hover-kind aria-label callback group)
  "Project one traffic light's paint directly onto a retained native target.
This stateless surface also supports pure rendering."
  :view
  (box :class (if callback "etaf-button enabled etaf-window-control"
                "etaf-button disabled etaf-window-control")
       :role 'button :aria-label aria-label
       :pointer 'arrow :disabled (null callback)
       :tab-index (when callback 0) :on-press callback
       :color (if (etaf-ui--reactive-value active)
                  color (etaf-ui--window-control-inactive-color))
       :hover-group group
       :hover-content (etaf-ui--window-control-glyph hover-kind)
       (expr (etaf-ui--window-control-glyph 'idle)))
  :styles
  (("&" :width max-content :height (lh 1)
        :padding ((lh 0) (ch 0.30)) :font-weight bold
        :background-color (etaf-theme-token :ui-window-title-bg "#F7F9FC"))))

(defun etaf-ui--window-action (active aria-label callback color hover-kind group)
  "Construct a controlled traffic light with caller-owned ACTIVE state."
  (etaf-node 'etaf-ui--window-control-surface
             (list :active active :aria-label aria-label :callback callback
                   :color color :hover-kind hover-kind :group group)
             nil))

(defun etaf-ui--window-handle (edge on-resize ref use &optional props)
  "Return a resize handle for EDGE with caller-owned input callbacks.
PROPS are appended to the handle node, so a frame can place the handle in a
grid cell or present it like the content it covers."
  (let* ((width (or (plist-get props :width) 'stretch))
         (height (or (plist-get props :height) 'stretch))
         ;; A Component property list is strict about duplicate keys.  Width
         ;; and height are the two defaults a frame may intentionally override
         ;; (the top-edge hit strip uses a pixel height), so consume those
         ;; overrides before composing the final node properties.
         (extra
          (cl-loop for (key value) on props by #'cddr
                   unless (memq key '(:width :height))
                   append (list key value)))
         (properties
          (append
           (list :key edge :class (format "etaf-window-resize-handle %s" edge)
                 :width width :height height :overflow 'hidden
                 :role 'separator :aria-label (format "Resize %s" edge)
                 :pointer (cond ((memq edge '(top bottom)) 'vdrag)
                                ((memq edge '(left right)) 'hdrag)
                                (t 'nhdrag))
                 ;; Window keys resize from anywhere inside, so the edges
                 ;; stay focusable for arrows without being Tab stops.
                 :tab-index (when (or on-resize use) -1))
           extra
           (when ref (list :ref ref))
           (when use (list :use use))
           (when on-resize
             (list :on-drag
                   (lambda (gesture) (funcall on-resize edge gesture)))))))
    (etaf-node 'box properties
               (list (etaf-node 'text nil (list " "))))))

(defun etaf-ui--panel-frame
    (content edges on-resize refs behaviors &optional header header-style drag-lock-modifier full-bleed)
  "Surround CONTENT with edge-owned resize handles for EDGES.

HEADER, when supplied, owns the frame's first row between the two corner
cells so a caller's title bar reaches both panel borders; HEADER-STYLE
presents those corner cells with the same background and rule, keeping the
covered title row visually closed.  Without HEADER the first row belongs to
the enabled top cells.  CONTENT owns the grid cell beside the handle cells;
with FULL-BLEED it instead spans the panel's full body and the handles paint
after it, so the body reaches the panel edges and a handle covers only the
cells it owns.  Callers that want a seamless body enable FULL-BLEED with the
top edge and the corners, whose cells sit in the title row or in the
content's own margin.
DRAG-LOCK-MODIFIER is forwarded to each handle's native gesture binding."
  (let* ((left (cl-intersection edges '(left top-left bottom-left)))
         (right (cl-intersection edges '(right top-right bottom-right)))
         (bottom (cl-intersection edges '(bottom bottom-left bottom-right)))
         (top-cells (cl-intersection edges '(top top-left top-right)))
         (left-width (if (or left top-cells) 6 0))
         (right-width (if (or right top-cells) 6 0))
         (handle (lambda (edge placement style)
                   (when (memq edge edges)
                     ;; Overlapping grid flow cells do not form a stacking
                     ;; layer.  Full-bleed body handles are absolute strips
                     ;; in the frame, sized by CSS from its current viewport.
                     ;; Each strip owns exactly the outermost row or column of
                     ;; the body, so the frame stays seamless: the strip is a
                     ;; hit surface rather than paint, and the application's own
                     ;; pixels stay visible right up to the frame edge.
                     (when full-bleed
                       (when-let* ((strip
                                    (pcase edge
                                      ('left
                                       (list :left '(px 0) :top '(lh 1)
                                             :width '(ch 1)
                                             :height `(calc (- (% 100) (lh ,(if bottom 2 1))))))
                                      ('right
                                       (list :left '(calc (- (% 100) (ch 1))) :top '(lh 1)
                                             :width '(ch 1)
                                             :height `(calc (- (% 100) (lh ,(if bottom 2 1))))))
                                      ('bottom-left
                                       '(:left (px 0) :top (calc (- (% 100) (lh 1)))
                                         :width (ch 1) :height (lh 1)))
                                      ('bottom
                                       '(:left (ch 1)
                                         :top (calc (- (% 100) (lh 1)))
                                         :width (calc (- (% 100) (ch 2)))
                                         :height (lh 1)))
                                      ('bottom-right
                                       '(:left (calc (- (% 100) (ch 1)))
                                         :top (calc (- (% 100) (lh 1)))
                                         :width (ch 1) :height (lh 1))))))
                         (setq placement
                               (append (list :position 'absolute :z-index 1
                                             ;; An identity backdrop keeps the
                                             ;; cells behind a blank handle, so
                                             ;; resizing never repaints the
                                             ;; application's edge.
                                             :backdrop-filter '(brightness 1))
                                       strip))))
                     (etaf-ui--window-handle
                      edge on-resize (cdr (assq edge refs))
                      (cdr (assq edge behaviors))
                      (append placement style
                              (list :drag-lock-modifier drag-lock-modifier))))))
         (title-cell (lambda (corner placement)
                       (or (funcall handle corner placement header-style)
                           (funcall handle 'top placement header-style)))))
    (etaf-node
     'grid
     (list :width 'stretch :height 'stretch
           :grid-template-columns
           (list (list 'px left-width)
                 '(minmax (px 0) (fr 1))
                 (list 'px right-width))
           :grid-template-rows
           (list '(lh 1) '(minmax (lh 0) (fr 1))
                 (if bottom '(lh 1) '(lh 0)))
           :gap '((lh 0) (px 0)))
     (delq
      nil
      (append
       (when header
         (list
          (etaf-node
           'flex
           (list :key 'header :width 'stretch :height '(lh 1)
                 :min-width '(px 0) :grid-column 2 :grid-row 1
                 :overflow 'hidden)
           (append
            (list
             (etaf-node 'column
                        (list :key 'header-content :width 'stretch
                              :height '(lh 1) :min-width '(px 0)
                              :flex-grow 1 :flex-shrink 1 :flex-basis '(px 0)
                              :overflow 'hidden)
                        header))
            ;; Ebox block geometry is row-based.  Reserve a narrow, explicit
            ;; top-edge cell at the end of the title row so the top resize
            ;; Behavior has a real public Host without adding a second row or
            ;; using an Emacs overlay.  The remaining title row stays the move
            ;; surface and the side corner cells cover the actual corners.
            (when (memq 'top edges)
              (list
               (funcall handle 'top
                        '(:width (px 6) :height (lh 1)
                          :flex-grow 0 :flex-shrink 0)
                        header-style)))))))
       (list
        (funcall title-cell 'top-left '(:grid-column 1 :grid-row 1))
        (unless header
          (funcall handle 'top '(:grid-column 2 :grid-row 1) nil))
        (funcall title-cell 'top-right '(:grid-column 3 :grid-row 1))
        (unless full-bleed
          (etaf-node 'column
                     (list :key 'content :width 'stretch :height 'stretch
                           :min-width '(px 0) :min-height '(lh 0)
                           :grid-column 2 :grid-row 2
                           :overflow 'hidden)
                     content))
        (when full-bleed
          (etaf-node 'column
                     (list :key 'content :width 'stretch :height 'stretch
                           :min-width '(px 0) :min-height '(lh 0)
                           :grid-column '(1 :span 3)
                           :grid-row (if bottom '(2 :span 2) 2)
                           :overflow 'hidden)
                     content))
        ;; Full-bleed handles paint above the body in the frame's own layer.
        (funcall handle 'left '(:grid-column 1 :grid-row 2) nil)
        (funcall handle 'right '(:grid-column 3 :grid-row 2) nil)
        (funcall handle 'bottom-left '(:grid-column 1 :grid-row 3) nil)
        (funcall handle 'bottom '(:grid-column 2 :grid-row 3) nil)
        (funcall handle 'bottom-right '(:grid-column 3 :grid-row 3) nil)))))))

(defconst etaf-ui--window-resize-edges
  '(top right bottom left top-left top-right bottom-right bottom-left)
  "Supported edge and corner names for resize handles.")

(etaf-define-component etaf-ui-window-controls
    (&key (mode 'normal) (show-minimize t) (show-maximize t) (show-close t)
          (active t)
          on-minimize on-maximize on-restore on-close
          (group 'etaf-ui-window-controls) class)
  "Render reusable macOS-style traffic-light controls.
GROUP is shared by the three buttons so Ebox updates all hover glyphs in one
incremental batch.  ACTIVE selects the macOS presentation: an inactive window
renders all three lights in one gray, while the active window keeps the red,
yellow and green lights.  The green Zoom light calls ON-RESTORE while MODE is
`maximized' and ON-MAXIMIZE otherwise, reading a reactive MODE when pressed so
a mode change never rebuilds the controls.  The component owns no window
policy; callbacks request caller-owned transitions."
  :validate
  (progn
    (etaf-check-prop :mode mode
                     (or (etaf-ref-p mode) (etaf-computed-p mode)
                         (memq mode '(normal minimized maximized)))
                     "normal, minimized or maximized" 'etaf-ui-window-controls)
    (etaf-check-prop :active active
                     (or (etaf-ref-p active) (etaf-computed-p active)
                         (booleanp (etaf-ui--reactive-value active)))
                     "a boolean" 'etaf-ui-window-controls)
    (etaf-check-prop :group group
                     (or (symbolp group) (stringp group) (numberp group))
                     "a scalar hover group key" 'etaf-ui-window-controls)
    (dolist (entry `((:on-minimize . ,on-minimize)
                     (:on-maximize . ,on-maximize)
                     (:on-restore . ,on-restore)
                     (:on-close . ,on-close)))
      (etaf-ui--window-callback (car entry) (cdr entry)
                                'etaf-ui-window-controls)))
  :render
  (let* ((zoom (and (or on-maximize on-restore)
                    (lambda ()
                      (let ((callback (if (eq (etaf-ui--window-mode mode) 'maximized)
                                          on-restore on-maximize)))
                        (when callback (funcall callback))))))
         (actions
          (append
           (when show-close
             (list (etaf-ui--window-action
                    active "Close" on-close "#FF5F57" 'close group)))
           (when show-minimize
             (list (etaf-ui--window-action
                    active "Minimize" on-minimize "#FEBC2E" 'minimize group)))
           (when show-maximize
             (list (etaf-ui--window-action
                    active "Zoom" zoom "#28C840" 'zoom group))))))
    (etaf-node 'flex
               (list :class (etaf-ui--class-value
                             "etaf-window-controls" nil class)
                     :role 'toolbar :aria-label "Window controls"
                     :focus-group 'horizontal)
               actions))
  :styles
  (("&" :width max-content :height (lh 1)
        :align-items center :column-gap (ch 0.15))))

(etaf-define-component etaf-ui--window-title-surface
    (&key title active title-font-size font-family)
  "Center TITLE and bind its tone to the window's reactive ACTIVE state.
The tone is read inside a Host property so focus changes stay retained paint
updates rather than title-bar re-renders."
  :view
  ;; Equal fixed side columns keep the title at the geometric center without
  ;; a positioned child, preserving Ebox's host line-height invariant.
  (box :class (if (etaf-ui--reactive-value active)
                  "etaf-window-title active"
                "etaf-window-title")
       (text :font-size title-font-size :font-family font-family
             ;; A reactive title is read like a reactive Label text; passing
             ;; the source through would reach the Text Host as an object.
             (expr (etaf-ui--text-value title))))
  :styles
  (("&" :width stretch :height (lh 1)
        :flex-grow 1 :flex-basis (px 0)
        :min-width (px 0) :text-align center :font-weight bold
        :color (etaf-theme-token :ui-window-title-fg "#7B8794"))
   ("&.active"
    :color (etaf-theme-token :ui-window-title-active-fg "#16202C"))))

(defun etaf-ui--window-title-style ()
  "Return the presentation shared by a title bar and its corner resize cells.
The panel copies these Theme-token properties so the title row keeps one
continuous background and bottom rule across the window's outer columns."
  (list :background-color (etaf-ui--style-token :ui-window-title-bg)
        :color (etaf-ui--style-token :ui-window-title-fg)
        :border-bottom (etaf-ui--style-border
                        (etaf-ui--style-token :ui-window-border))))

(etaf-define-component etaf-ui-window-chrome
    (&key title (mode 'normal) (show-minimize t) (show-maximize t)
          (show-close t) (active t)
          on-minimize on-maximize on-restore on-close
          on-move (drag-lock-modifier 'shift)
          title-font-size font-family group ref class use)
  "Render a controlled window title bar and caller-owned action callbacks.

ON-MOVE receives Ebox's gesture plist from the title bar.  The component does
not change geometry; callers update their X/Y refs (or use an ETAF Behavior).
MODE selects the Zoom action's transition and the chrome's mode class; a
reactive MODE updates both without rebuilding the title bar.  Named `actions'
and default slots are projected after the built-in controls.  TITLE-FONT-SIZE
is nil to inherit typography, or a size ratio (1 is body text)."
  :validate
  (progn
    (etaf-check-prop :mode mode
                     (or (etaf-ref-p mode) (etaf-computed-p mode)
                         (memq mode '(normal minimized maximized)))
                     "normal, minimized or maximized" 'etaf-ui-window-chrome)
    (dolist (entry `((:on-minimize . ,on-minimize)
                     (:on-maximize . ,on-maximize)
                     (:on-restore . ,on-restore)
                     (:on-close . ,on-close)
                     (:on-move . ,on-move)))
      (etaf-ui--window-callback (car entry) (cdr entry) 'etaf-ui-window-chrome))
    (etaf-check-prop :active active
                     (or (etaf-ref-p active) (etaf-computed-p active)
                         (booleanp (etaf-ui--reactive-value active)))
                     "a boolean" 'etaf-ui-window-chrome)
    (etaf-check-prop :drag-lock-modifier drag-lock-modifier
                     (or (null drag-lock-modifier)
                         (memq drag-lock-modifier
                               '(shift control meta super hyper)))
                     "nil or a supported modifier" 'etaf-ui-window-chrome)
    (etaf-check-prop :title-font-size title-font-size
                     (or (null title-font-size)
                         (and (numberp title-font-size) (<= 0.3 title-font-size) (<= title-font-size 4)))
                     "nil or a size ratio (1 is body text)" 'etaf-ui-window-chrome)
    (etaf-check-prop :font-family font-family
                     (or (null font-family) (stringp font-family))
                     "a string or nil" 'etaf-ui-window-chrome)
    (etaf-check-prop :group group
                     (or (symbolp group) (stringp group) (numberp group))
                     "a scalar hover group key" 'etaf-ui-window-chrome))
  :render
  (let* ((group (or group ref 'etaf-ui-window-controls))
         (extra-actions (append (etaf-current-slot 'actions)
                                (etaf-current-slot 'default)))
         (left-actions
          (etaf-node 'etaf-ui-window-controls
                     (list :mode mode :active active
                           :show-minimize show-minimize
                           :show-maximize show-maximize :show-close show-close
                           :on-minimize on-minimize :on-maximize on-maximize
                           :on-restore on-restore :on-close on-close
                           :group group)
                     nil))
         (title-node
          (etaf-node 'etaf-ui--window-title-surface
                     (list :title title :active active
                           :title-font-size title-font-size
                           :font-family font-family)
                     nil))
         (right-actions
          (etaf-node 'flex '(:class "etaf-window-chrome-actions")
                     extra-actions))
         (children (list (etaf-node 'text nil (list " "))
                         left-actions title-node right-actions)))
    ;; The mode class is read inside the Host property so a reactive MODE
    ;; becomes one retained class binding instead of a title-bar re-render.
    (etaf-view
     (flex :class (etaf-ui--class-value "etaf-window-chrome"
                                        (etaf-ui--window-mode mode) class)
           :role 'heading :ref ref
           :font-size title-font-size :font-family font-family
           :pointer 'hand :drag-lock-modifier drag-lock-modifier
           :on-drag on-move
           :use use
           (expr children))))
  :styles
  (("&" :width stretch :height (lh 1) :z-index 30
        :align-items center :justify-content center
        :padding ((lh 0) (ch 0))
        :background-color (etaf-theme-token :ui-window-title-bg "#F7F9FC")
        :color (etaf-theme-token :ui-window-title-fg "#7B8794")
        :border-bottom-width (px 1) :border-bottom-style solid
        :border-bottom-color (etaf-theme-token :ui-window-border "#D6DEE7"))
   (".etaf-window-chrome-actions"
    :width (ch 10) :height (lh 1) :flex-shrink 0
    :align-items center :justify-content end)))

(etaf-define-component etaf-ui-resizable-panel
    (&key (x '(px 0)) (y '(lh 0)) width height (position 'absolute)
          z-index (visible t) (min-width '(px 80)) max-width
          (min-height '(lh 2)) max-height (resizable t)
          (resize-edges etaf-ui--window-resize-edges) resize-refs resize-use
          on-resize on-move header-style drag-lock-modifier full-bleed
          font-size font-family ref id class role use overflow)
  "Render a controlled positioned panel with optional resize handles.

X, Y, WIDTH, HEIGHT, Z-INDEX, visibility and CLASS are passed to Ebox as
Host properties; they may be values, refs or computed values.  ON-MOVE
receives a gesture plist from the panel root, while ON-RESIZE receives EDGE
and that gesture plist.
Callbacks must update caller-owned geometry through ETAF's reactive APIs.
DRAG-LOCK-MODIFIER enables release-independent move and resize gestures;
nil keeps ordinary held-button tracking.  Ebox owns confirmation and cancel.
RESIZE-EDGES is a list of edge/corner symbols.  The `header' slot, when
supplied, owns the panel's first row between the corner cells; HEADER-STYLE
presents those corner cells like the header so its background and rule stay
closed across the row.  No geometry, constraints, z-order or interaction
state is retained by this Component.  FONT-SIZE is nil to inherit typography,
or a size ratio (1 is body text); FONT-FAMILY likewise inherits when nil."
  :validate
  (progn
    (etaf-check-prop :position position (memq position '(absolute relative))
                     "absolute or relative" 'etaf-ui-resizable-panel)
    (etaf-check-prop :resizable resizable (booleanp resizable)
                     "a boolean" 'etaf-ui-resizable-panel)
    (etaf-check-prop :resize-edges resize-edges
                     (and (proper-list-p resize-edges)
                          (cl-every (lambda (edge)
                                     (memq edge etaf-ui--window-resize-edges))
                                   resize-edges))
                     "a list of supported resize edges" 'etaf-ui-resizable-panel)
    (etaf-check-prop :resize-refs resize-refs
                     (or (null resize-refs)
                         (and (proper-list-p resize-refs)
                              (cl-every
                               (lambda (entry)
                                 (and (consp entry)
                                      (memq (car entry) etaf-ui--window-resize-edges)
                                      (or (symbolp (cdr entry))
                                          (functionp (cdr entry)))))
                               resize-refs)))
                     "an edge-to-reference alist" 'etaf-ui-resizable-panel)
    (etaf-check-prop :resize-use resize-use
                     (or (null resize-use)
                         (and (proper-list-p resize-use)
                              (cl-every
                               (lambda (entry)
                                 (and (consp entry)
                                      (memq (car entry) etaf-ui--window-resize-edges)))
                               resize-use)))
                     "an edge-to-Behavior alist" 'etaf-ui-resizable-panel)
    (etaf-check-prop :full-bleed full-bleed (booleanp full-bleed)
                     "a boolean" 'etaf-ui-resizable-panel)
    (etaf-ui--window-callback :on-resize on-resize 'etaf-ui-resizable-panel)
    (etaf-ui--window-callback :on-move on-move 'etaf-ui-resizable-panel)
    (etaf-check-prop :drag-lock-modifier drag-lock-modifier
                     (or (null drag-lock-modifier)
                         (memq drag-lock-modifier '(shift control meta super hyper)))
                     "nil or a supported modifier" 'etaf-ui-resizable-panel)
    (etaf-check-prop :font-size font-size
                     (or (null font-size)
                         (and (numberp font-size) (<= 0.3 font-size) (<= font-size 4)))
                     "nil or a size ratio (1 is body text)" 'etaf-ui-resizable-panel)
    (etaf-check-prop :font-family font-family
                     (or (null font-family) (stringp font-family))
                     "a string or nil" 'etaf-ui-resizable-panel))
  :render
  (let* ((content (etaf-current-slot 'default))
         (header (etaf-current-slot 'header))
         (edges (and resizable (or on-resize resize-use) resize-edges))
         (framed (or header edges)))
    ;; Keep reactive geometry reads on Host properties.  The retained panel
    ;; frame, slots and gesture routes do not depend on each pointer position.
    (etaf-view
     (box :class (etaf-ui--class-value "etaf-resizable-panel" nil
                                       (etaf-ui--reactive-value class))
          :position position :left (etaf-ui--reactive-value x)
          :top (etaf-ui--reactive-value y)
          :width (etaf-ui--reactive-value width)
          :height (etaf-ui--reactive-value height)
          :z-index (etaf-ui--reactive-value z-index)
          :visibility (if (etaf-ui--reactive-value visible) 'visible 'hidden)
          :min-width (etaf-ui--reactive-value min-width)
          :max-width (etaf-ui--reactive-value max-width)
          :min-height (etaf-ui--reactive-value min-height)
          :max-height (etaf-ui--reactive-value max-height)
          :font-size font-size :font-family font-family
          :overflow (or overflow 'hidden) :ref ref :role (or role 'region)
          :on-drag on-move :use use :id id :drag-lock-modifier drag-lock-modifier
          (expr (if framed
                    (etaf-ui--panel-frame content edges on-resize
                                         resize-refs resize-use header header-style
                                         drag-lock-modifier full-bleed)
                  content)))))
  :styles
  (("&" :color (etaf-theme-token :ui-window-fg "#16202C")
        :background-color (etaf-theme-token :ui-window-bg "#FFFFFF")
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-window-border "#D6DEE7"))))

(defun etaf-ui--window-keys (title-ref movable handle-refs edges)
  "Return window-wide `:keys' that move TITLE-REF and resize through handles.
MOVABLE enables M-arrows on the title bar.  HANDLE-REFS maps each active
resize edge in EDGES to its Host reference; M-S-arrows drag the right or
bottom edge, else the bottom-right corner, so focus anywhere in the window
moves or resizes it with the pointer's gesture handlers."
  (let* ((handle (lambda (preferred)
                   (cl-loop for edge in preferred
                            for ref = (cdr (assq edge handle-refs))
                            when (and (memq edge edges) ref (symbolp ref))
                            return ref)))
         (wide (funcall handle '(right bottom-right)))
         (tall (funcall handle '(bottom bottom-right)))
         (step (lambda (ref columns rows)
                 (lambda () (etaf-drag-step nil ref columns rows)))))
    (append
     (when movable
       (list (list "M-<left>" (funcall step title-ref -1 0) "Move window left")
             (list "M-<right>" (funcall step title-ref 1 0) "Move window right")
             (list "M-<up>" (funcall step title-ref 0 -1) "Move window up")
             (list "M-<down>" (funcall step title-ref 0 1) "Move window down")))
     (when wide
       (list (list "M-S-<right>" (funcall step wide 1 0) "Widen window")
             (list "M-S-<left>" (funcall step wide -1 0) "Narrow window")))
     (when tall
       (list (list "M-S-<down>" (funcall step tall 0 1) "Heighten window")
             (list "M-S-<up>" (funcall step tall 0 -1) "Shorten window"))))))

(etaf-define-component etaf-ui-window
    (&key title (mode 'normal) (x '(px 0)) (y '(lh 0))
          (width '(ch 42)) (height '(lh 16)) z-index (visible t)
          (min-width '(px 160)) max-width (min-height '(lh 2)) max-height
          (resizable t) (resize-edges etaf-ui--window-resize-edges)
          resize-refs resize-use move-use full-bleed
          on-move on-resize on-focus on-minimize on-maximize on-restore on-close
          (drag-lock-modifier 'shift)
          title-font-size content-font-size font-family
          controls-group (controls-active t)
          (show-minimize t) (show-maximize t) (show-close t)
          ref id chrome-ref class use overflow)
  "Render a controlled window shell from `etaf-ui-resizable-panel'.

The shell owns only presentation.  The caller owns MODE, X/Y, WIDTH/HEIGHT,
Z-INDEX and visibility and changes them through refs or ordinary props.  A
reactive MODE or VISIBLE updates the shell's mode classes, Zoom action and
content collapse as retained Host bindings without rebuilding the window; a
`minimized' window that stays visible collapses to its title bar.  The
title bar forwards ON-MOVE gestures; resize handles forward EDGE and gesture
to ON-RESIZE.  DRAG-LOCK-MODIFIER applies to both the title and all resize
handles; nil disables locking.  Action callbacks request a state transition.
With focus anywhere in the window, M-arrows move it through the title bar's
handlers and M-S-arrows resize it through the right/bottom handles.
ON-FOCUS runs for a press in the body and whenever focus enters the window.
TITLE-FONT-SIZE and CONTENT-FONT-SIZE independently inherit when nil (the
default), or accept size ratios.  FONT-FAMILY inherits when nil.
Slots are
`header' (extra title-bar content), `actions' (extra title-bar actions),
`default' (window body) and `footer'.  The default slot is wrapped in one
viewport region, so a Component rendered in the body reads the space it was
given as `(PIXELS . ROWS)` with `etaf-viewport'.  The window adds no inset of
its own and content owns its inner spacing; with FULL-BLEED the body rectangle
reaches the frame edges and enabled handles are hit strips over its edge
cells, while without it a handle keeps its own cell.  Pair FULL-BLEED with the
top edge and the corners when the body must stay seamless, since their cells
sit in the title row or in the content's own margin."
  :validate
  (progn
    (etaf-check-prop :mode mode
                     (or (etaf-ref-p mode) (etaf-computed-p mode)
                         (memq mode '(normal minimized maximized)))
                     "normal, minimized or maximized" 'etaf-ui-window)
    (dolist (entry `((:on-move . ,on-move) (:on-resize . ,on-resize)
                     (:on-focus . ,on-focus)
                     (:on-minimize . ,on-minimize) (:on-maximize . ,on-maximize)
                     (:on-restore . ,on-restore) (:on-close . ,on-close)))
      (etaf-ui--window-callback (car entry) (cdr entry) 'etaf-ui-window))
    (etaf-check-prop :drag-lock-modifier drag-lock-modifier
                     (or (null drag-lock-modifier)
                         (memq drag-lock-modifier
                               '(shift control meta super hyper)))
                     "nil or a supported modifier" 'etaf-ui-window)
    (etaf-check-prop :controls-active controls-active
                     (or (etaf-ref-p controls-active)
                         (etaf-computed-p controls-active)
                         (booleanp (etaf-ui--reactive-value controls-active)))
                     "a boolean" 'etaf-ui-window)
    (etaf-check-prop :title-font-size title-font-size
                     (or (null title-font-size)
                         (and (numberp title-font-size) (<= 0.3 title-font-size) (<= title-font-size 4)))
                     "nil or a size ratio (1 is body text)" 'etaf-ui-window)
    (etaf-check-prop :content-font-size content-font-size
                     (or (null content-font-size)
                         (and (numberp content-font-size) (<= 0.3 content-font-size) (<= content-font-size 4)))
                     "nil or a size ratio (1 is body text)" 'etaf-ui-window)
    (etaf-check-prop :full-bleed full-bleed (booleanp full-bleed)
                     "a boolean" 'etaf-ui-window)
    (etaf-check-prop :font-family font-family
                     (or (null font-family) (stringp font-family))
                     "a string or nil" 'etaf-ui-window))
  :bindings
  ;; Mode-dependent output is derived once per instance and read only inside
  ;; Host property expressions, so a reactive MODE publishes through retained
  ;; class, height and visibility bindings instead of re-rendering the shell.
  ((mode-input (etaf-prop 'mode))
   (visible-input (etaf-prop 'visible))
   ;; Window keys target the title bar and a resize handle, so both need a
   ;; Host reference even when the caller supplies none.
   (title-local-ref (etaf-local-ref 'title))
   (handle-local-refs
    (mapcar (lambda (edge) (cons edge (etaf-local-ref edge)))
            '(right bottom bottom-right)))
   (class-input (etaf-prop 'class))
   (live-mode (etaf-computed
               (lambda () (etaf-ui--window-mode (etaf-value mode-input)))))
   (collapsed (etaf-computed
               (lambda ()
                 (and (eq (etaf-value live-mode) 'minimized)
                      (etaf-ui--reactive-value (etaf-value visible-input))
                      t))))
   (panel-class (etaf-computed
                 (lambda ()
                   (etaf-ui--class-value "etaf-window" (etaf-value live-mode)
                                         (etaf-value class-input))))))
  :render
  (let* ((body (etaf-current-slot 'default))
         (header (etaf-current-slot 'header))
         (actions (etaf-current-slot 'actions))
         (title-ref (or chrome-ref title-local-ref))
         (handle-refs
          (append resize-refs
                  (cl-remove-if (lambda (entry) (assq (car entry) resize-refs))
                                handle-local-refs)))
         (active-edges
          (and resizable
               (cl-remove-if-not (lambda (edge)
                                   (or on-resize (assq edge resize-use)))
                                 resize-edges)))
         (keys (etaf-ui--window-keys title-ref (or on-move move-use)
                                     handle-refs active-edges))
         (footer (etaf-current-slot 'footer))
         (children
          (append (when body
                    (list (etaf-node 'etaf-viewport-region nil body)))
                  (when footer
                    (list (etaf-node 'row
                                     (list :class "etaf-window-footer"
                                           :width 'stretch)
                                     footer)))))
         (content
          (etaf-view
           (flex :class "etaf-window-content" :flex-direction 'column
                   :width 'stretch
                   :height (if (etaf-value collapsed) '(lh 0) 'stretch)
                   :visibility (if (etaf-value collapsed) 'hidden 'visible)
                   :font-size content-font-size
                   :font-family font-family
                   :overflow 'hidden
                   :tab-index -1
                   :pointer 'arrow
                   :on-press on-focus
                   :on-press-capture on-focus
                   (expr children))))
         (chrome
          (etaf-node 'etaf-ui-window-chrome
                     (append (list :title title :mode live-mode :active controls-active
                                   :show-minimize show-minimize
                                   :show-maximize show-maximize :show-close show-close
                                   :on-minimize on-minimize :on-maximize on-maximize
                                   :on-restore on-restore :on-close on-close
                                   :title-font-size title-font-size
                                   :font-family font-family
                                   :drag-lock-modifier drag-lock-modifier
                                   :group controls-group
                                   :ref title-ref)
                             (when on-move (list :on-move on-move))
                             (when move-use (list :use move-use)))
                     header
                     (list (cons 'actions actions)))))
    (etaf-node 'etaf-ui-resizable-panel
               (list :keys keys :on-focus-enter on-focus
                     :x x :y y :width width :height height :position 'absolute
                     :font-size (and title-font-size content-font-size
                                     (max title-font-size content-font-size))
                     :font-family font-family
                     :z-index z-index :visible visible :min-width min-width
                     :max-width max-width :min-height min-height :max-height max-height
                     :resizable resizable
                     :resize-edges resize-edges :resize-refs handle-refs
                     :resize-use resize-use :drag-lock-modifier drag-lock-modifier
                     :full-bleed full-bleed
                     :header-style (etaf-ui--window-title-style)
                     :on-resize on-resize
                     :ref ref :id id :class panel-class
                     :role 'dialog :use use :overflow overflow)
               (list content)
               (list (cons 'header (list chrome))))))

(etaf-define-component etaf-ui-pane-resizer
    (&key size (side 'right) min max on-change on-end (line t) background ref)
  "Render a vertical divider that resizes an adjacent fixed-width pane.
SIZE is the pane's current width in pixels, a number, ref or computed.
SIDE `right' places the divider on the pane's right, so dragging right
widens it; `left' serves a pane on the divider's right.  Each drag move
passes the candidate width, clamped to MIN and MAX pixels when given, to
ON-CHANGE; ON-END receives the final width.  The divider shows a hairline
in the divider color beside the pane when LINE is non-nil, over
BACKGROUND, and is wide enough to grab.  The focused divider highlights
in the theme accent color and steps the width one column per Left or
Right press.  The width stays caller-owned; REF reaches the rendered
divider so callers can focus or address it."
  :styles
  (("&" :height stretch :flex-shrink 0)
   ("&.line-right"
    :border-left-width (px 1) :border-left-style solid
    :border-left-color (etaf-theme-token :ui-divider-bg "#DCE3EB"))
   ("&.line-left"
    :border-right-width (px 1) :border-right-style solid
    :border-right-color (etaf-theme-token :ui-divider-bg "#DCE3EB"))
   ("&:focus"
    :background-color (etaf-theme-token :ui-accent-soft-bg "#E8EFFD")
    :border-left-color (etaf-theme-token :ui-accent "#2563EB")
    :border-right-color (etaf-theme-token :ui-accent "#2563EB"))
   ("&.no-line:focus"
    :background-color (etaf-theme-token :ui-accent "#2563EB")))
  :bindings ((origin (list nil)))
  :validate
  (progn
    (etaf-check-prop :side side (memq side '(left right)) "left or right"
                     'etaf-ui-pane-resizer)
    (dolist (callback (list on-change on-end))
      (etaf-check-prop :callback callback (or (null callback) (functionp callback))
                       "a function or nil" 'etaf-ui-pane-resizer))
    (dolist (bound (list min max))
      (etaf-check-prop :bound bound (or (null bound) (numberp bound))
                       "a pixel count or nil" 'etaf-ui-pane-resizer)))
  :render
  (let* ((clamp (lambda (val)
                  (round (min (or max val) (max (or min val) val)))))
         (width (lambda (gesture)
                  (let* ((dx (car (plist-get gesture :delta)))
                         (next (+ (car origin) (if (eq side 'right) dx (- dx)))))
                    (funcall clamp next))))
         (direction
          (when (or on-change on-end)
            (lambda (dir)
              (pcase dir
                ((or 'left 'right)
                 (let ((cur (etaf-ui--reactive-value size)))
                   (when (numberp cur)
                     (let* ((cell (max 1 (car (etaf-ui--canvas-cell))))
                            (dx (if (eq dir 'right) cell (- cell)))
                            (next (funcall clamp
                                           (+ cur (if (eq side 'right) dx (- dx))))))
                       (when on-change (funcall on-change next))
                       (when on-end (funcall on-end next)))))
                 'handled)
                (_ 'release)))))
         (cls (concat "etaf-pane-resizer "
                      (if line
                          (if (eq side 'right) "line-right" "line-left")
                        "no-line"))))
    (etaf-node
     'box
     (append
      (list :class cls :role 'separator
            :ref ref
            :aria-label "Resize pane" :pointer 'hdrag
            :aria-orientation 'vertical
            :tab-index (when (or on-change on-end) 0)
            :width (if (> (car (etaf-ui--canvas-cell)) 1) '(px 5) '(px 1))
            :on-direction direction
            :on-drag
            (lambda (gesture)
              (pcase (plist-get gesture :phase)
                ('start (setcar origin (etaf-ui--reactive-value size)))
                ((or 'move 'end)
                 (when (car origin)
                   (let ((next (funcall width gesture)))
                     (when on-change (funcall on-change next))
                     (when (eq (plist-get gesture :phase) 'end)
                       (setcar origin nil)
                       (when on-end (funcall on-end next))))))
                ('cancel (setcar origin nil)))))
      (when background (list :background-color background)))
     nil)))


(provide 'etaf-ui-window)
;;; etaf-ui-window.el ends here
