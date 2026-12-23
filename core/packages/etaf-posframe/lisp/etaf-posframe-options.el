;;; etaf-posframe-options.el --- State, options, theme and panel accessors -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Customization options, panel struct, shared global state, Theme derivation,
;; surface wrapper component, option validation/defaults and late-bound hook
;; slots for `etaf-posframe'.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-posframe nil
  "Floating ETAF panels in child frames."
  :group 'etaf
  :prefix "etaf-posframe-")

(defcustom etaf-posframe-default-width 56
  "Content columns of a panel without :width."
  :type 'integer
  :group 'etaf-posframe)

(defcustom etaf-posframe-default-max-height 30
  "Maximum content lines of a panel without :height."
  :type 'integer
  :group 'etaf-posframe)

(defcustom etaf-posframe-move-step 3
  "Cells a panel moves per `etaf-posframe-move' without an explicit count.
One cell is one character: a graphical frame moves by the frame's character
width and height, a terminal by its single cell.  The default moves a panel
far enough to see one press and still lets a held arrow key stop where the
user means."
  :type 'integer
  :group 'etaf-posframe)

(defcustom etaf-posframe-resize-step 1
  "Columns or rows a panel changes per `etaf-posframe-resize'.
The default changes one cell, which keeps a narrow panel from overshooting
its frame; raise it to reach a wanted width in fewer presses."
  :type 'integer
  :group 'etaf-posframe)

(defcustom etaf-posframe-dark-shade 0.5
  "How far a dark theme's panel surface sinks toward `etaf-posframe-dark-surface'.
Dark applications such as the NetEase player paint a flat near-black surface;
sinking the panel by half keeps the panel in that family instead of lifting the
theme colour into a grey card."
  :type 'number
  :group 'etaf-posframe)

(defcustom etaf-posframe-dark-surface "#101214"
  "Neutral near-black a dark panel surface sinks toward.
This is the surface family dark applications use, so a panel and such an
application read as one design."
  :type 'color
  :group 'etaf-posframe)

(defcustom etaf-posframe-surface-lift 0.03
  "How far a light theme's panel surface sinks toward black, 0 to 0.5.
A light panel keeps a faint grey so it still reads as a surface."
  :type 'number
  :group 'etaf-posframe)

(defcustom etaf-posframe-focus-follows-mouse nil
  "Move the input focus to a panel the mouse pointer enters.
The panel under the pointer takes the keyboard as soon as the pointer is on it,
so hovering shows the focused border and a click does not change the panel.
Only panels that accept the keyboard are focused; nil keeps the focus on what
you click, which is the default because a resting pointer should not move the
keyboard away from another window."
  :type 'boolean
  :group 'etaf-posframe)

(defcustom etaf-posframe-hide-inactive (not (eq system-type 'windows-nt))
  "Hide panels while Emacs is not the active application.
A child frame is a window of its own, so a window manager can list it beside the
real windows (for example macOS Mission Control), where clicking one activates
Emacs instead of the intended application.  Hiding the panels while Emacs is
inactive keeps them out of that list; they come back when Emacs is active again.
On Windows, child frames are native `WS_CHILD' windows clipped to their parent
frame and never appear in the taskbar or window switcher, so this defaults to
nil there.  Nil keeps panels visible while another application is focused."
  :type 'boolean
  :group 'etaf-posframe)

(defcustom etaf-posframe-border-width 1
  "Border drawn around a panel, in pixels, unless `:border' sets a width.
A one pixel border in the theme's border colour is what separates the panel
from the buffer behind it and makes it read as a floating surface."
  :type 'integer
  :group 'etaf-posframe)

(defcustom etaf-posframe-border-focus-strength 0.60
  "How much of the Theme accent a focused border shows, 0 to 1.
The border is the panel surface tinted toward the Theme's `link' colour: 0
keeps the surface and 1 paints the accent itself.  A per-panel `:border'
`:focus' colour replaces the tint entirely."
  :type 'number
  :group 'etaf-posframe)

(defcustom etaf-posframe-border-hover-strength 0.30
  "How much of the Theme accent a hovered border shows, 0 to 1.
A hovered panel does not hold the keyboard, so it hints at the accent more
weakly than a focused one.  Keep it below `etaf-posframe-border-focus-strength'
so the two states stay distinct; a per-panel `:border' `:hover' colour
replaces the tint entirely."
  :type 'number
  :group 'etaf-posframe)

(defconst etaf-posframe--stack-gap 6
  "Pixels left between panels stacked at the same place.")

(defconst etaf-posframe--margin 2
  "Free columns kept between a panel and its parent frame edge.")

(defconst etaf-posframe--fit-limit 20
  "Fits a panel allows within one second before it backs off.")

(defconst etaf-posframe--fit-backoff 2
  "Seconds a panel stops fitting after it exceeded `etaf-posframe--fit-limit'.")

(defconst etaf-posframe--hover-interval 0.2
  "Seconds between pointer readings while panels exist.")

(defconst etaf-posframe--inactive-delay 0.08
  "Seconds Emacs must stay unfocused before hiding panels for inactivity.
Moving focus between two Emacs frames (especially parent and child frames on
Windows and X11) briefly reports every frame unfocused between FocusOut and
FocusIn; debouncing avoids hiding a child frame mid-focus or mid-click.")

(define-error 'etaf-posframe-error "ETAF panel error")

;;; Shared mutable state & late-bound hooks

(defvar etaf-posframe--panels nil
  "Live panels, most recent first.")

(defconst etaf-posframe--park-buffer-name " *ETAF Panel Park*"
  "Hidden live buffer displayed in parked graphical child frames.")

(defvar etaf-posframe--frame-pool nil
  "Parked graphical child frames awaiting reuse.
Recycling graphical child frames avoids both repeated native window
creation and macOS NS `NSTextInputContext' crashes when `delete-frame'
runs `ns_free_frame_resources' on a child frame.")

(defvar etaf-posframe--counter 0
  "Panel sequence number used for buffer names.")

(defvar-local etaf-posframe--panel nil
  "Panel shown in this buffer, or nil.")

(defvar etaf-posframe--dismissing nil
  "Non-nil while a dismissal pass runs, to avoid re-entrant hooks.")

(defvar etaf-posframe--dragging nil
  "Non-nil while `etaf-posframe-drag' actively tracks mouse movement.")

(defvar etaf-posframe--positioning nil
  "Non-nil while `etaf-posframe' itself moves a child frame.")

(defvar etaf-posframe--fitting nil
  "Non-nil while a panel fit pass is re-rendering its buffer.")

(defvar etaf-posframe--stack-obstacles :auto
  "Obstacle rects for `etaf-posframe--stacking-poshandler', or `:auto'.
When `:auto', the poshandler reads live non-modal panels on the same parent
frame, excluding the frame being placed.  During a multi-panel stack reflow,
this binds to the already-placed rectangles in oldest-first order.")

(defvar etaf-posframe--hover-panel nil
  "Panel whose surface the mouse pointer is on, or nil.")

(defvar etaf-posframe--hover-timer nil
  "Timer that reads the pointer while panels exist.")

(defvar etaf-posframe--theme-timer nil
  "Pending coalesced theme pass for the live panels.")

(defvar etaf-posframe--inactive-timer nil
  "Pending timer checking whether Emacs remained inactive.")

(defvar etaf-posframe--drag-fn nil
  "Late-bound symbol/function `(PANEL &optional ON-DONE)' for dragging.")

(defvar etaf-posframe--fit-modal-fn nil
  "Late-bound symbol/function `(PANEL WINDOW)' fitting a modal child frame.")

(defvar etaf-posframe--recenter-modal-fn nil
  "Late-bound symbol/function `(PANEL)' re-centering a modal child frame.")

(defvar etaf-posframe--sync-modal-visibility-fn nil
  "Late-bound symbol/function `(&optional FRAME)' syncing modal visibility.")

;; A panel is returned to callers, so it must print: the Runtime and the Theme
;; ref are cyclic (refs, keymaps, closures), and `prin1' on them loops until
;; Emacs runs out of memory.  Both live beside the panel buffer instead and are
;; looked up here; the panel itself only keeps printable slots (buffers,
;; frames, a data plist, timers).

(defvar-local etaf-posframe--theme-ref nil
  "Theme ref of the panel mounted in this buffer.")

(defvar-local etaf-posframe--surface nil
  "Surface declaration the panel provides to its content, or nil.")

(defvar-local etaf-posframe--appearance-ref nil
  "Appearance ref the panel provides to the View mounted in this buffer.")

(defvar-local etaf-posframe--surface-scope nil
  "Effect scope watching the surface the panel's content declared.")

(cl-defstruct (etaf-posframe--panel (:constructor etaf-posframe--make-panel))
  buffer frame parent parent-frame parent-window parent-geometry
  parent-window-edges options timer restore-frame restore-window
  focused fit-timer settled fit-window fit-count fit-muted-until
  close-callback size position pin-applied modal-p modal-window help-p
  closed-p inactive-hidden owner-hidden)

(defun etaf-posframe--safe-call (label fn &rest args)
  "Call external hook or callback FN with ARGS, logging LABEL failures."
  (condition-case err
      (apply fn args)
    (error
     (display-warning 'etaf-posframe
                      (format "ETAF panel %s failed: %s"
                              label (error-message-string err))
                      :debug)
     nil)))

;;; Panel accessors & frame predicates

(defun etaf-posframe--frame-active-p (frame)
  "Return non-nil when FRAME is live and not parked in the reuse pool."
  (and (frame-live-p frame)
       (not (frame-parameter frame 'etaf-posframe-pooled))))

(defun etaf-posframe--panel-surface (panel)
  "Return the surface declaration PANEL provides to its content, or nil."
  (let ((buffer (etaf-posframe--panel-buffer panel)))
    (and (buffer-live-p buffer)
         (buffer-local-value 'etaf-posframe--surface buffer))))

(defun etaf-posframe--panel-appearance (panel)
  "Return the appearance ref PANEL provides to its content, or nil."
  (let ((buffer (etaf-posframe--panel-buffer panel)))
    (and (buffer-live-p buffer)
         (buffer-local-value 'etaf-posframe--appearance-ref buffer))))

(defun etaf-posframe--panel-runtime (panel)
  "Return PANEL's mounted Runtime.
It is looked up from the panel buffer, so the panel struct stays printable."
  (let ((buffer (etaf-posframe--panel-buffer panel)))
    (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer))))

(defun etaf-posframe--panel-theme (panel)
  "Return PANEL's Theme ref, or nil when the panel is not live."
  (let ((buffer (etaf-posframe--panel-buffer panel)))
    (and (buffer-live-p buffer)
         (buffer-local-value 'etaf-posframe--theme-ref buffer))))

(defun etaf-posframe-live-p (panel)
  "Return non-nil while PANEL's frame exists and its Runtime is mounted."
  (and (etaf-posframe--panel-p panel)
       (frame-live-p (etaf-posframe--panel-frame panel))
       (etaf-runtime-mounted-p (etaf-posframe--panel-runtime panel))))

(defun etaf-posframe-panels ()
  "Return the live panels, most recent first."
  (cl-loop for panel in etaf-posframe--panels
           when (etaf-posframe-live-p panel)
           collect panel))

(defun etaf-posframe--panel-for-frame (frame)
  "Return the live panel displayed by FRAME, or nil."
  (cl-find-if (lambda (panel) (eq (etaf-posframe--panel-frame panel) frame))
              etaf-posframe--panels))

(defun etaf-posframe--panel-for-key (key)
  "Return the live panel whose `:key' is KEY, or nil.
Panels without a `:key' share the nil identity, so showing one replaces the
previous one; panels with distinct keys coexist."
  (cl-find-if (lambda (panel)
                (equal key (plist-get (etaf-posframe--panel-options panel) :key)))
              etaf-posframe--panels))

(defun etaf-posframe--panel-for-buffer (buffer)
  "Return the live non-modal panel anchored to BUFFER."
  (cl-find-if (lambda (panel)
                (and (not (etaf-posframe--panel-modal-p panel))
                     (eq (etaf-posframe--panel-parent panel) buffer)))
              etaf-posframe--panels))

(defun etaf-posframe--current-panel ()
  "Return the panel of the current buffer, panel buffer included."
  (or etaf-posframe--panel
      (etaf-posframe--panel-for-buffer (current-buffer))))

(defun etaf-posframe--anchor-frame (frame)
  "Return the frame a panel opened from FRAME belongs to.
A panel frame is itself a child: a new panel belongs to the frame underneath,
so closing the covering panel cannot delete the new one with it."
  (if-let* ((panel (etaf-posframe--panel-for-frame frame))
            (parent (etaf-posframe--panel-parent-frame panel))
            ((frame-live-p parent)))
      (etaf-posframe--anchor-frame parent)
    frame))

(defun etaf-posframe--anchor-buffer (buffer)
  "Return the buffer a panel opened in BUFFER belongs to.
A panel whose buffer is current is another panel's surface, possibly shown on
top of a third; the new panel belongs to the first plain buffer, so closing the
covering panel cannot take the new panel with it."
  (let ((panel (and (buffer-live-p buffer)
                    (buffer-local-value 'etaf-posframe--panel buffer))))
    (if (and (etaf-posframe--panel-p panel)
             (buffer-live-p (etaf-posframe--panel-parent panel)))
        (etaf-posframe--anchor-buffer (etaf-posframe--panel-parent panel))
      buffer)))

(defun etaf-posframe--top-frame (&optional frame)
  "Return the top level frame above FRAME.
A panel is never derived from another panel's frame: a child frame, possibly a
stale one, would give it that frame's face metrics and colours."
  (let ((frame (or frame (selected-frame))))
    (while (and (frame-live-p frame) (frame-parent frame))
      (setq frame (frame-parent frame)))
    (if (etaf-posframe--frame-active-p frame)
        frame
      (or (cl-find-if (lambda (candidate)
                        (and (etaf-posframe--frame-active-p candidate)
                             (null (frame-parent candidate))))
                      (frame-list))
          (selected-frame)))))

(defun etaf-posframe--restore-input-focus (frame)
  "Select FRAME and give it the window system's input focus.
`select-frame' alone leaves the system without a key window after a focused
child frame is hidden or deleted, which then swallows the next command."
  (when (etaf-posframe--frame-active-p frame)
    (select-frame-set-input-focus frame)))

(defun etaf-posframe--pin-position (panel x y)
  "Make (X . Y) PANEL's anchor, so a later refresh keeps that place."
  (let ((options (copy-sequence (etaf-posframe--panel-options panel))))
    (setq options (plist-put options :at (cons 'pixels (cons x y)))
          options (plist-put options :stack nil))
    (setf (etaf-posframe--panel-options panel) options
          (etaf-posframe--panel-position panel) (cons x y))))

(defun etaf-posframe--pin-size (panel width height)
  "Record WIDTH by HEIGHT as PANEL's size, so later refreshes keep it.
The height becomes the panel's row budget, which is why it is kept through
`:fill-height'."
  (setf (etaf-posframe--panel-options panel)
        (plist-put (plist-put (plist-put (copy-sequence (etaf-posframe--panel-options panel))
                                         :width width)
                              :height height)
                   :fill-height t)))

;;; Theme

(defun etaf-posframe--color (color)
  "Return COLOR as an #RRGGBB string, or nil when it is not a color."
  (when-let* (((stringp color))
              (rgb (color-name-to-rgb color)))
    (apply #'color-rgb-to-hex (append rgb '(2)))))

(defun etaf-posframe--mix (from to amount)
  "Mix hex colors FROM and TO by AMOUNT toward TO."
  (let ((start (color-name-to-rgb from))
        (end (color-name-to-rgb to)))
    (apply #'color-rgb-to-hex
           (append (cl-mapcar (lambda (a b) (+ a (* (- b a) amount))) start end)
                   '(2)))))

(defun etaf-posframe--dark-color-p (color)
  "Return non-nil when COLOR is a dark surface."
  (let ((rgb (and (stringp color) (color-name-to-rgb color))))
    (and rgb (< (+ (* 0.2126 (nth 0 rgb))
                   (* 0.7152 (nth 1 rgb))
                   (* 0.0722 (nth 2 rgb)))
                0.5))))

(defun etaf-posframe--ink-on (color)
  "Return readable ink for text on a fill of COLOR.
The ink follows the fill's luminance, not the palette's mode: a dark theme may
carry a pale accent and a light theme a deep one, and the label has to stay
readable on the accent either way."
  (let ((rgb (and (stringp color) (color-name-to-rgb color))))
    (if (and rgb (> (+ (* 0.2126 (nth 0 rgb))
                       (* 0.7152 (nth 1 rgb))
                       (* 0.0722 (nth 2 rgb)))
                    0.55))
        "#101418"
      "#FFFFFF")))

(defconst etaf-posframe--light-base '("#F7F8FA" . "#1F2328")
  "Background and foreground of a panel pinned to the light mode.")

(defconst etaf-posframe--dark-base '("#16191D" . "#D8DEE6")
  "Background and foreground of a panel pinned to the dark mode.")

(defun etaf-posframe-theme (&optional frame mode)
  "Return an ETAF UI Theme plist for FRAME, pinned to MODE when given.
MODE is `light' or `dark' to keep the panel on that mode whoever the Emacs
theme is, which is what a game with a fixed board needs; nil derives the mode
from FRAME.  A pinned panel keeps the frame's accent, so its controls still
follow the user's palette.  Every value is an #RRGGBB color, so the result is a
literal token plist accepted by `etaf-theme-provide'."
  (let* ((frame (or frame (selected-frame)))
         (pinned (memq mode '(light dark)))
         (frame-bg (etaf-posframe--color
                    (face-attribute 'default :background frame)))
         (frame-fg (etaf-posframe--color
                    (face-attribute 'default :foreground frame)))
         (frame-base (and frame-bg frame-fg (cons frame-bg frame-fg)))
         (frame-dark (and frame-base (etaf-posframe--dark-color-p frame-bg)))
         (dark (cond (pinned (eq mode 'dark))
                     (frame-base frame-dark)
                     (t (eq (frame-parameter frame 'background-mode) 'dark))))
         (base (if (or (and pinned (not (eq dark frame-dark)))
                       (null frame-base))
                   (if dark etaf-posframe--dark-base etaf-posframe--light-base)
                 frame-base))
         (bg (car base))
         (fg (cdr base))
         (panel (if dark
                    (etaf-posframe--mix bg etaf-posframe-dark-surface
                                        etaf-posframe-dark-shade)
                  (etaf-posframe--mix bg "#000000"
                                      etaf-posframe-surface-lift)))
         (border (etaf-posframe--mix panel fg 0.16))
         (muted (etaf-posframe--mix fg panel 0.42))
         (accent (or (when (facep 'link)
                       (etaf-posframe--color
                        (face-attribute 'link :foreground frame t)))
                     (if dark "#6CB6FF" "#2F6FE4")))
         (tint (lambda (color amount)
                 (etaf-posframe--mix panel color amount))))
    (list :ui-mode (if dark 'dark 'light)
          :ui-bg bg
          :ui-fg fg
          :ui-muted-fg muted
          :ui-border border
          :ui-panel-bg panel
          :ui-panel-fg fg
          :ui-panel-border border
          :ui-accent accent
          :ui-accent-fg (etaf-posframe--ink-on accent)
          :ui-accent-soft-bg (funcall tint accent 0.12)
          :ui-disabled-fg (etaf-posframe--mix fg panel 0.6)
          :ui-disabled-bg (etaf-posframe--mix panel border 0.12)
          :ui-disabled-border border
          :ui-button-primary-fg (etaf-posframe--ink-on accent)
          :ui-button-primary-bg accent
          :ui-button-secondary-fg (etaf-posframe--mix fg accent 0.35)
          :ui-button-secondary-bg (funcall tint accent 0.18)
          :ui-button-ghost-fg fg
          :ui-info-bg (funcall tint "#6CB6FF" 0.20)
          :ui-info-fg (etaf-posframe--mix fg "#6CB6FF" 0.55)
          :ui-info-border (etaf-posframe--mix panel "#6CB6FF" 0.40)
          :ui-success-bg (funcall tint "#4FB477" 0.20)
          :ui-success-fg (etaf-posframe--mix fg "#4FB477" 0.50)
          :ui-success-border (etaf-posframe--mix panel "#4FB477" 0.40)
          :ui-warning-bg (funcall tint "#E8B45C" 0.20)
          :ui-warning-fg (etaf-posframe--mix fg "#E8B45C" 0.55)
          :ui-warning-border (etaf-posframe--mix panel "#E8B45C" 0.40)
          :ui-danger-bg (funcall tint "#FF7A7A" 0.20)
          :ui-danger-fg (etaf-posframe--mix fg "#FF7A7A" 0.55)
          :ui-danger-border (etaf-posframe--mix panel "#FF7A7A" 0.40))))

;;; Themed surface

(etaf-define-component etaf-posframe--surface (&key theme appearance surface content)
  "Provide THEME, APPEARANCE and the SURFACE slot to CONTENT.
CONTENT is a function returning the View, so the View is built inside this
component's context and inherits all three.  SURFACE lets an application that
owns its palette declare it to the panel instead of taking the panel's; see
`etaf-surface-declare'."
  :setup (progn
           (etaf-theme-provide theme)
           (etaf-appearance-provide appearance)
           (etaf-surface-provide surface)
           nil)
  :render (etaf-view (expr (funcall content))))

;;; Options

(defconst etaf-posframe--anchor-places
  '(top-left top-center top-right
    center-left center center-right
    bottom-left bottom-center bottom-right)
  "Nine places an anchor can name inside its rectangle.")

(defconst etaf-posframe--anchors
  (append '(point point-top)
          (cl-loop for kind in '(frame window)
                   append (cl-loop for place in etaf-posframe--anchor-places
                                   collect (intern (format "%s-%s" kind place)))))
  "Anchors accepted by `etaf-posframe-show' :at.
`frame-*' names the whole parent frame, `window-*' the parent window's text
area, and every place is one of `etaf-posframe--anchor-places'.  `point' and
`point-top' place the panel at point.")

(defconst etaf-posframe--show-keys
  '(:at :stack :width :height :fill-height :focusable :focus-on-open
    :auto-hide :theme :border :draggable :title :key :resizable
    :scrollable :on-escape :on-blur :on-move)
  "Options accepted by `etaf-posframe-show'.")

(defconst etaf-posframe--app-keys
  '(:create :view :require :shortcut :keep-alive :on-stop)
  "Options accepted by `etaf-posframe-register-app'.")

(defconst etaf-posframe--resize-sides '(left right top bottom)
  "Sides a panel may be resized from, as `:resizable' lists them.
`left' and `right' allow a width change from that edge, `top' and `bottom' a
height change from that edge.")

(defconst etaf-posframe--border-keys '(:width :color :focus :hover)
  "Fields of the `:border' option plist.")

(defun etaf-posframe--placement (value)
  "Return the placement VALUE as (KIND . DATA).
KIND is `anchor', `anchor+offset', `cells', `pixels' or `function'."
  (cond
   ((memq value etaf-posframe--anchors) (cons 'anchor value))
   ((functionp value) (cons 'function value))
   ((and (consp value) (eq (car value) 'cells) (= 3 (length value))
         (wholenump (nth 1 value)) (wholenump (nth 2 value)))
    (cons 'cells (cons (nth 1 value) (nth 2 value))))
   ((and (consp value) (eq (car value) 'pixels) (consp (cdr value))
         (numberp (nth 1 value)) (numberp (cddr value)))
    (cons 'pixels (cdr value)))
   ((and (consp value) (memq (car value) etaf-posframe--anchors)
         (= 3 (length value))
         (integerp (nth 1 value)) (integerp (nth 2 value)))
    (list 'anchor+offset (car value) (nth 1 value) (nth 2 value)))
   (t (signal 'etaf-posframe-error
              (list (format "Unsupported panel :at: %S" value))))))

(defun etaf-posframe--validate-border (value)
  "Validate `:border' option plist VALUE."
  (unless (and (proper-list-p value) (zerop (% (length value) 2)))
    (signal 'etaf-posframe-error (list "Panel :border must be a plist" value)))
  (let ((plist value))
    (while plist
      (let ((field (pop plist))
            (field-value (pop plist)))
        (unless (memq field etaf-posframe--border-keys)
          (signal 'etaf-posframe-error
                  (list (format "Unknown :border key: %S" field))))
        (if (eq field :width)
            (unless (and (wholenump field-value) (< field-value 20))
              (signal 'etaf-posframe-error
                      (list (format "Panel :border :width must be 0..19 pixels: %S"
                                    field-value))))
          (unless (or (null field-value) (stringp field-value))
            (signal 'etaf-posframe-error
                    (list (format "Panel :border %s must be a color or nil: %S"
                                  field field-value)))))))))

(defun etaf-posframe--validate-entry (key value)
  "Validate one panel option KEY with VALUE."
  (pcase key
    (:at (etaf-posframe--placement value))
    (:resizable
     (unless (or (memq value '(t nil))
                 (and (proper-list-p value)
                      (cl-every (lambda (side)
                                  (memq side etaf-posframe--resize-sides))
                                value)))
       (signal 'etaf-posframe-error
               (list (format "Panel :resizable must be t, nil or a list of %s: %S"
                             etaf-posframe--resize-sides value)))))
    ((or :stack :fill-height :focusable :focus-on-open :draggable
         :keep-alive :scrollable)
     (unless (memq value '(t nil))
       (signal 'etaf-posframe-error
               (list (format "Panel %s must be t or nil: %S" key value)))))
    ((or :on-escape :on-blur :on-move :on-stop)
     (unless (or (null value) (functionp value))
       (signal 'etaf-posframe-error
               (list (format "Panel %s must be a function or nil: %S" key value)))))
    ((or :width :height)
     (unless (or (and (wholenump value) (> value 0))
                 (and (consp value) (eq (car value) 'fraction)
                      (= 2 (length value))
                      (numberp (nth 1 value)) (> (nth 1 value) 0)
                      (<= (nth 1 value) 1)))
       (signal 'etaf-posframe-error
               (list (format "Panel %s must be a positive cells count or (fraction F): %S"
                             key value)))))
    (:auto-hide
     (unless (or (memq value '(t nil))
                 (and (numberp value) (> value 0)))
       (signal 'etaf-posframe-error
               (list (format "Panel :auto-hide must be t, nil or positive seconds: %S"
                             value)))))
    (:theme
     (unless (or (memq value '(auto light dark))
                 (proper-list-p value)
                 (etaf-ref-p value) (etaf-computed-p value))
       (signal 'etaf-posframe-error
               (list "Panel :theme must be auto, light, dark, a plist, ref or computed"
                     value))))
    (:border (etaf-posframe--validate-border value))
    (:title
     (unless (or (null value) (stringp value))
       (signal 'etaf-posframe-error
               (list "Panel :title must be a string or nil" value))))
    (:key
     (unless (or (null value) (symbolp value))
       (signal 'etaf-posframe-error
               (list "Panel :key must be a symbol identity" value))))
    (:create
     (unless (functionp value)
       (signal 'etaf-posframe-error
               (list "Application :create must be a function" value))))
    (:view
     (unless (functionp value)
       (signal 'etaf-posframe-error
               (list "Application :view must be a function" value))))
    (:require
     (unless (symbolp value)
       (signal 'etaf-posframe-error
               (list "Application :require must be a feature symbol" value))))
    (:shortcut
     (unless (and (stringp value) (> (length value) 0))
       (signal 'etaf-posframe-error
               (list "Application :shortcut must be a key string" value))))))

(defun etaf-posframe--validate (options &optional app)
  "Return OPTIONS after checking every key and value.
With APP non-nil the registration keys are accepted as well."
  (unless (proper-list-p options)
    (signal 'etaf-posframe-error (list "Panel options must be a plist" options)))
  (let (result)
    (while options
      (let ((key (pop options))
            (value (pop options)))
        (unless (or (memq key etaf-posframe--show-keys)
                    (and app (memq key etaf-posframe--app-keys)))
          (signal 'etaf-posframe-error
                  (list (format "Unknown panel option: %S" key))))
        (etaf-posframe--validate-entry key value)
        (setq result (plist-put result key value))))
    (when (and (plist-get result :stack)
               (not (memq (car (etaf-posframe--placement
                                (or (plist-get result :at) 'point)))
                          '(anchor anchor+offset))))
      (signal 'etaf-posframe-error
              (list "Panel :stack needs an anchored :at")))
    result))

(defun etaf-posframe--defaults (options)
  "Return OPTIONS with the panel defaults applied once."
  (let ((options (copy-sequence options)))
    (dolist (pair (list (cons :at 'point)
                        (cons :width etaf-posframe-default-width)
                        (cons :height etaf-posframe-default-max-height)
                        (cons :stack nil)
                        (cons :fill-height nil)
                        (cons :focusable nil)
                        (cons :draggable nil)
                        (cons :scrollable t)
                        (cons :title nil)
                        (cons :resizable t)
                        (cons :theme 'auto)))
      (unless (plist-member options (car pair))
        (setq options (plist-put options (car pair) (cdr pair)))))
    (unless (plist-member options :focus-on-open)
      (setq options (plist-put options :focus-on-open
                               (plist-get options :focusable))))
    (unless (plist-member options :auto-hide)
      (setq options (plist-put options :auto-hide
                               (if (plist-get options :focusable) nil t))))
    options))

(defun etaf-posframe--draggable-p (options)
  "Return non-nil when OPTIONS make the panel draggable."
  (and (plist-get options :title)
       (plist-get options :draggable)))

(defun etaf-posframe--display-supported-p ()
  "Return non-nil when this display can show a child frame.
A graphical frame always can.  A text terminal can when Emacs was built with
the TTY child frame implementation, which Emacs 31 provides as the feature
`tty-child-frames'."
  (or (display-graphic-p) (featurep 'tty-child-frames)))

(defun etaf-posframe--terminal-bevel (frame)
  "Return the cells a terminal child frame border adds around FRAME.
A graphical frame paints its border outside the pixels `frame-pixel-width'
reports, while a terminal draws it in cells that the frame size does not count.
Anchoring a panel with the bare frame size would therefore cut its bottom and
left border off the screen edge."
  (let ((parent (and (frame-live-p frame) (frame-parent frame))))
    (if (and parent
             (not (display-graphic-p parent))
             (> etaf-posframe-border-width 0))
        2
      0)))

(provide 'etaf-posframe-options)
;;; etaf-posframe-options.el ends here
