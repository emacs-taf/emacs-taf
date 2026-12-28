;;; etaf-behavior.el --- Non-visual :use Behaviors -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A Behavior is a reusable bundle of semantic attributes and optional setup
;; cleanup.  It is data attached through `:use', never a View node.  Local
;; `:on-*' callbacks remain the simpler choice for one-off interaction.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-reactive)

(defvar etaf-behavior--move-bindings-function nil
  "Function `(AXIS)' registered by `etaf-keys' returning drag move bindings.")

(defvar etaf-behavior--resize-bindings-function nil
  "Function `(EDGES)' registered by `etaf-keys' returning resize bindings.")

(defvar etaf-behavior--ensure-keys-function nil
  "Optional zero-argument loader ensuring key binding helpers are loaded.")

(defun etaf-behavior--ensure-keys ()
  "Load drag/resize key binding helpers on demand when needed."
  (when (and (null etaf-behavior--move-bindings-function)
             (functionp etaf-behavior--ensure-keys-function))
    (funcall etaf-behavior--ensure-keys-function)))

(define-error 'etaf-behavior-error "Invalid ETAF Behavior")

(cl-defstruct (etaf-behavior-spec
               (:constructor etaf--behavior-spec-create))
  "A name-plus-attributes non-visual Behavior specification."
  name
  attributes
  install)

(cl-defstruct (etaf-behavior-context
               (:constructor etaf--behavior-context-create))
  "Runtime context supplied to an optional Behavior installer."
  runtime
  host-props)

(defvar etaf--current-behavior-context nil
  "Behavior context active while one Behavior installs.")

;;;###autoload
(defun etaf-current-behavior-context ()
  "Return the Behavior context active during an installer, or nil."
  etaf--current-behavior-context)

;;;###autoload
(defun etaf-behavior-context-info (context)
  "Return CONTEXT's installation facts as a fresh plist.
CONTEXT comes from `etaf-current-behavior-context' during an installer.
Keys are :runtime (the owning Runtime), :host-ref (the effective Host reference)
and :properties (installation-time semantic Host properties).
The plist and property container are fresh; contained values retain identity
and must be treated as read-only.  These facts remain readable after cleanup,
but do not certify that the candidate published or the Host is still mounted.
Use Runtime public queries for committed state, and return installer cleanup
to release resources on replacement, rollback or unmount.
Invalid CONTEXT signals `etaf-behavior-error'."
  (unless (etaf-behavior-context-p context)
    (signal 'etaf-behavior-error (list "Expected a Behavior installation context")))
  (let ((props (etaf-behavior-context-host-props context)))
    (list :runtime (etaf-behavior-context-runtime context)
          :host-ref (plist-get props :ref)
          :properties (copy-sequence props))))

(defun etaf-behavior-create (name &rest attributes)
  "Create a Behavior spec named NAME from keyword ATTRIBUTES.

The reserved `:install' attribute is an optional zero-argument installer that
returns nil or a cleanup function; it is not merged into Host properties."
  (unless (and (symbolp name) (not (keywordp name)))
    (signal 'etaf-behavior-error
            (list (format "Behavior name must be a symbol: %S" name))))
  (unless (and (proper-list-p attributes)
               (zerop (% (length attributes) 2)))
    (signal 'etaf-behavior-error
            (list "Behavior attributes must be keyword/value pairs")))
  (let ((tail attributes)
        (semantic nil)
        install
        seen)
    (while tail
      (let ((key (pop tail)))
        (unless (keywordp key)
          (signal 'etaf-behavior-error
                  (list (format "Behavior attribute must be a keyword: %S"
                                key))))
        (when (memq key seen)
          (signal 'etaf-behavior-error
                  (list (format "Duplicate Behavior attribute: %S" key))))
        (push key seen)
        (let ((value (pop tail)))
          (if (eq key :install)
              (setq install value)
            (setq semantic (append semantic (list key value)))))))
    (when (and install (not (functionp install)))
      (signal 'etaf-behavior-error
              (list ":install must be a function or nil")))
    (etaf--behavior-spec-create :name name
                                :attributes semantic
                                :install install)))

(defmacro etaf-define-behavior (name arguments &rest body)
  "Define ordinary Behavior constructor NAME with ARGUMENTS and BODY.

The constructor must return `etaf-behavior-create' data.  This is a function
definition convenience, not a second runtime or visual node model."
  (declare (indent 2) (debug defun))
  (unless (symbolp name)
    (signal 'etaf-behavior-error (list "Behavior name must be a symbol")))
  `(defun ,name ,arguments
     ,(if (stringp (car body)) (pop body)
        (format "Construct the `%s' ETAF Behavior." name))
     ,@body))

;;;###autoload
(defun etaf-focusable (&rest attributes)
  "Return a focusable Behavior from ATTRIBUTES.

When ATTRIBUTES does not specify `:tab-index', the Behavior supplies the
standard first tab stop, zero.  An explicit nil excludes it from tab navigation."
  (unless (plist-member attributes :tab-index)
    (setq attributes (append attributes (list :tab-index 0))))
  (apply #'etaf-behavior-create 'focusable attributes))

;;;###autoload
(defun etaf-toggleable (&rest attributes)
  "Return a Behavior converting ATTRIBUTES into a toggleable press action.

`:value' and `:on-change' configure the action; all other attributes remain
part of the returned Behavior."
  (let ((value (plist-get attributes :value))
        (on-change (plist-get attributes :on-change)))
    (unless (functionp on-change)
      (signal 'etaf-behavior-error
              (list "toggleable requires a function-valued :on-change")))
    (let (remaining)
      (while attributes
        (let ((key (pop attributes))
              (item (pop attributes)))
          (unless (memq key '(:value :on-change))
            (setq remaining (append remaining (list key item))))))
      (apply #'etaf-behavior-create
             'toggleable
             (append remaining
                     (list :on-press
                           (lambda ()
                             (funcall
                              on-change
                              (not
                               (if (or (etaf-ref-p value)
                                       (etaf-computed-p value))
                                   (etaf-value value)
                                 value))))))))))

(defun etaf--geometry-ref (name value required-p)
  "Validate geometry reactive VALUE for NAME.
When REQUIRED-P is nil, VALUE may be nil.  Return VALUE unchanged."
  (when (or required-p value)
    (unless (etaf-ref-p value)
      (signal 'etaf-behavior-error
              (list (format "%s must be a writable `etaf-ref': %S"
                            name value)))))
  value)

(defun etaf--geometry-callback (name value)
  "Validate optional geometry callback VALUE for NAME and return it."
  (when (and value (not (functionp value)))
    (signal 'etaf-behavior-error
            (list (format "%s must be a function or nil: %S" name value))))
  value)

(defun etaf--geometry-number (name value)
  "Return numeric VALUE for NAME, or signal an ETAF Behavior error."
  (unless (numberp value)
    (signal 'etaf-behavior-error
            (list (format "%s must contain a number, got %S" name value))))
  value)

(defun etaf--geometry-delta (gesture transform)
  "Return numeric `(DX . DY)' from Ebox GESTURE and TRANSFORM."
  (let ((delta (if transform (funcall transform gesture)
                (plist-get gesture :delta))))
    (unless (and (consp delta) (numberp (car delta)) (numberp (cdr delta)))
      (signal 'etaf-behavior-error
              (list (format "Invalid Ebox gesture delta: %S" delta))))
    delta))

(defun etaf--geometry-clamp (value minimum maximum)
  "Clamp numeric VALUE to optional MINIMUM and MAXIMUM bounds."
  (max (or minimum value) (min (or maximum value) value)))

(defun etaf--geometry-resolve-edges (edges gesture)
  "Resolve active `(H-EDGE . V-EDGE)' for resize EDGES from GESTURE."
  (let* ((left-p (memq 'left edges))
         (right-p (memq 'right edges))
         (top-p (memq 'top edges))
         (bottom-p (memq 'bottom edges))
         (g-edge (plist-get gesture :edge))
         (g-list (if (listp g-edge) g-edge (list g-edge)))
         (node (plist-get gesture :node))
         (start (plist-get gesture :start))
         (geo (and node (consp start) (fboundp 'ebox-node-geometry)
                   (funcall 'ebox-node-geometry node)))
         (h-edge
          (cond
           ((and left-p (not right-p)) 'left)
           ((and right-p (not left-p)) 'right)
           ((and left-p right-p)
            (cond
             ((and (memq 'left g-list) (not (memq 'right g-list))) 'left)
             ((and (memq 'right g-list) (not (memq 'left g-list))) 'right)
             ((plist-get gesture :keyboard) 'right)
             ((and geo (numberp (plist-get geo :x))
                   (numberp (plist-get geo :width))
                   (> (plist-get geo :width) 0))
              (if (< (car start) (+ (plist-get geo :x)
                                    (/ (plist-get geo :width) 2.0)))
                  'left 'right))
             (t 'right)))))
         (v-edge
          (cond
           ((and top-p (not bottom-p)) 'top)
           ((and bottom-p (not top-p)) 'bottom)
           ((and top-p bottom-p)
            (cond
             ((and (memq 'top g-list) (not (memq 'bottom g-list))) 'top)
             ((and (memq 'bottom g-list) (not (memq 'top g-list))) 'bottom)
             ((plist-get gesture :keyboard) 'bottom)
             ((and geo (numberp (plist-get geo :y))
                   (numberp (plist-get geo :height))
                   (> (plist-get geo :height) 0))
              (if (< (cdr start) (+ (plist-get geo :y)
                                    (/ (plist-get geo :height) 2.0)))
                  'top 'bottom))
             (t 'bottom))))))
    (cons h-edge v-edge)))

;;;###autoload
(cl-defun etaf-draggable
    (&key x y axis delta on-start on-move on-end on-cancel)
  "Return a reusable Behavior that moves caller-owned coordinate refs.

X and Y are writable `etaf-ref' objects containing numeric logical
coordinates.  The caller maps these values to Ebox geometry, for example by
wrapping each value in an Ebox px size form.  AXIS is nil (infer from supplied
refs), with symbols x, y, or both.  The Behavior consumes Ebox's `:on-drag'
gesture but owns no window, pointer, or layout state; each accepted motion
writes the supplied
refs and ETAF's normal reactive publication updates the Host incrementally.

DELTA is an optional function receiving the gesture and returning a numeric
DX/DY cons; use it when caller coordinates use units other than Ebox pixels.
ON-START, ON-MOVE, ON-END and ON-CANCEL are optional callbacks receiving the
original gesture plist.  Move and end callbacks run after the coordinate refs
are updated.  Cancellation does not change coordinates.  A missing coordinate
ref for the selected axis is an error."
  (let* ((axis (or axis
                   (cond ((and x y) 'both)
                         (x 'x)
                         (y 'y)
                         (t (signal 'etaf-behavior-error
                                   (list "etaf-draggable requires :x or :y"))))))
         (axis (if (eq axis 'both) 'both axis)))
    (unless (memq axis '(x y both))
      (signal 'etaf-behavior-error
              (list (format "Invalid draggable axis: %S" axis))))
    (etaf--geometry-ref ":x" x (memq axis '(x both)))
    (etaf--geometry-ref ":y" y (memq axis '(y both)))
    (when (and x y (eq x y))
      (signal 'etaf-behavior-error
              (list "etaf-draggable :x and :y must be distinct refs")))
    (mapc (lambda (entry)
            (etaf--geometry-callback (car entry) (cdr entry)))
          (list (cons ":on-start" on-start)
                (cons ":on-move" on-move)
                (cons ":on-end" on-end)
                (cons ":on-cancel" on-cancel)))
    (etaf--geometry-callback ":delta" delta)
    (etaf-behavior--ensure-keys)
    (let (origin)
      (apply #'etaf-behavior-create
             'draggable
             (list :keys (and etaf-behavior--move-bindings-function
                              (funcall etaf-behavior--move-bindings-function axis))
                   :on-drag
                   (lambda (gesture)
                     (pcase (plist-get gesture :phase)
                       ('start
                        (setq origin
                              (list :x (and x (etaf--geometry-number
                                              ":x" (etaf-value x)))
                                    :y (and y (etaf--geometry-number
                                              ":y" (etaf-value y)))))
                        (when on-start (funcall on-start gesture)))
                       ((or 'move 'end)
                        (let ((phase (plist-get gesture :phase)))
                          (unwind-protect
                              (when origin
                                (let ((delta (etaf--geometry-delta gesture delta)))
                                  (when (memq axis '(x both))
                                    (setf (etaf-value x)
                                          (+ (plist-get origin :x) (car delta))))
                                  (when (memq axis '(y both))
                                    (setf (etaf-value y)
                                          (+ (plist-get origin :y) (cdr delta)))))
                                (when (and (eq phase 'move) on-move)
                                  (funcall on-move gesture))
                                (when (and (eq phase 'end) on-end)
                                  (funcall on-end gesture)))
                            (when (eq phase 'end)
                              (setq origin nil)))))
                       ('cancel
                        (setq origin nil)
                        (when on-cancel (funcall on-cancel gesture)))))))))
      )

(defun etaf--resizable-apply (origin gesture delta x y width height
                                     min-width max-width min-height max-height
                                     on-resize on-end)
  "Apply one move/end resize step from ORIGIN and GESTURE."
  (let* ((phase (plist-get gesture :phase))
         (d (etaf--geometry-delta gesture delta))
         (dx (car d)) (dy (cdr d))
         (he (plist-get origin :h-edge)) (ve (plist-get origin :v-edge))
         (nw (and width
                  (etaf--geometry-clamp
                   (+ (plist-get origin :width)
                      (pcase he ('left (- dx)) ('right dx) (_ 0)))
                   min-width max-width)))
         (nh (and height
                  (etaf--geometry-clamp
                   (+ (plist-get origin :height)
                      (pcase ve ('top (- dy)) ('bottom dy) (_ 0)))
                   min-height max-height)))
         (nx (and x (if (eq he 'left)
                        (+ (plist-get origin :x) (- (plist-get origin :width) nw))
                      (plist-get origin :x))))
         (ny (and y (if (eq ve 'top)
                        (+ (plist-get origin :y) (- (plist-get origin :height) nh))
                      (plist-get origin :y)))))
    (when x (setf (etaf-value x) nx))
    (when y (setf (etaf-value y) ny))
    (when width (setf (etaf-value width) nw))
    (when height (setf (etaf-value height) nh))
    (when (and (eq phase 'move) on-resize) (funcall on-resize gesture))
    (when (and (eq phase 'end) on-end) (funcall on-end gesture))))

;;;###autoload
(cl-defun etaf-resizable
    (&key x y width height edges min-width max-width min-height max-height
          delta on-start on-resize on-end on-cancel)
  "Return a reusable Behavior that resizes caller-owned geometry refs.
WIDTH/HEIGHT (and X/Y for left/top EDGES, default `(right bottom)') are
writable `etaf-ref' values clamped to optional MIN/MAX bounds; DELTA converts
Ebox gesture deltas and ON-START/ON-RESIZE/ON-END/ON-CANCEL observe phases."
  (let* ((edges (cond ((null edges) (list 'right 'bottom))
                           ((symbolp edges) (list edges))
                           (t edges)))
         (edges (copy-sequence edges)))
    (unless (and (proper-list-p edges) edges
                 (cl-every (lambda (edge) (memq edge '(left right top bottom)))
                           edges)
                 (= (length edges) (length (delete-dups (copy-sequence edges)))))
      (signal 'etaf-behavior-error
              (list (format "Invalid resizable edges: %S" edges))))
    (etaf--geometry-ref ":x" x (memq 'left edges))
    (etaf--geometry-ref ":y" y (memq 'top edges))
    (etaf--geometry-ref ":width" width (cl-some (lambda (edge)
                                                   (memq edge '(left right)))
                                                 edges))
    (etaf--geometry-ref ":height" height (cl-some (lambda (edge)
                                                    (memq edge '(top bottom)))
                                                  edges))
    (dolist (entry `((:min-width . ,min-width) (:max-width . ,max-width)
                     (:min-height . ,min-height) (:max-height . ,max-height)))
      (when (and (cdr entry) (not (numberp (cdr entry))))
        (signal 'etaf-behavior-error
                (list (format "%s must be numeric or nil: %S"
                              (car entry) (cdr entry))))))
    (when (and min-width max-width (> min-width max-width))
      (signal 'etaf-behavior-error
              (list "etaf-resizable :min-width exceeds :max-width")))
    (when (and min-height max-height (> min-height max-height))
      (signal 'etaf-behavior-error
              (list "etaf-resizable :min-height exceeds :max-height")))
    (mapc (lambda (entry)
            (etaf--geometry-callback (car entry) (cdr entry)))
          (list (cons ":on-start" on-start)
                (cons ":on-resize" on-resize)
                (cons ":on-end" on-end)
                (cons ":on-cancel" on-cancel)))
    (etaf--geometry-callback ":delta" delta)
    (etaf-behavior--ensure-keys)
    (let (origin)
      (apply #'etaf-behavior-create
             'resizable
             (list :keys (and etaf-behavior--resize-bindings-function (funcall etaf-behavior--resize-bindings-function edges))
                   :on-drag
                   (lambda (gesture)
                     (pcase (plist-get gesture :phase)
                       ('start
                        (let ((resolved (etaf--geometry-resolve-edges edges gesture)))
                          (setq origin
                                (list :x (and x (etaf--geometry-number
                                                 ":x" (etaf-value x)))
                                      :y (and y (etaf--geometry-number
                                                 ":y" (etaf-value y)))
                                      :width (and width
                                                  (etaf--geometry-number
                                                   ":width" (etaf-value width)))
                                      :height (and height
                                                   (etaf--geometry-number
                                                    ":height" (etaf-value height)))
                                      :h-edge (car resolved)
                                      :v-edge (cdr resolved))))
                        (when on-start (funcall on-start gesture)))
                       ((or 'move 'end)
                        (let ((phase (plist-get gesture :phase)))
                          (unwind-protect
                              (when origin
                                (etaf--resizable-apply
                                 origin gesture delta x y width height
                                 min-width max-width min-height max-height
                                 on-resize on-end))
                            (when (eq phase 'end)
                              (setq origin nil)))))
                       ('cancel
                        (setq origin nil)
                        (when on-cancel (funcall on-cancel gesture)))))))))
      )

(provide 'etaf-behavior)

;;; etaf-behavior.el ends here
