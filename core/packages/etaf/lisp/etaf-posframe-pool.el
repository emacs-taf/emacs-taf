;;; etaf-posframe-pool.el --- Shared child-frame pool and placement poshandlers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; macOS-safe graphical child-frame reuse pool (shared with `etaf-pip'),
;; frame geometry predicates, placement poshandlers and the unified `pip-frame'
;; Portal host.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-reactive)
(require 'etaf-portal)
(require 'etaf-posframe-options)
(require 'posframe nil t)

(defvar posframe--frame)
(defvar posframe--accept-focus)
(declare-function posframe--find-existing-posframe "ext:posframe" (buffer))
(declare-function posframe-hide "ext:posframe" (buffer-or-name))
(declare-function posframe-delete-frame "ext:posframe" (buffer-or-name))
(declare-function posframe-poshandler-point-bottom-left-corner-upward "ext:posframe" (info))
(declare-function posframe-poshandler-point-top-left-corner "ext:posframe" (info))

;;; Child-frame reuse pool

(defun etaf-posframe--park-buffer ()
  "Return the hidden live buffer kept in parked graphical child frames.
Keeping a live buffer in a parked child frame guarantees its window's
buffer pointer never becomes nil if AppKit queries the view."
  (let ((buf (get-buffer-create etaf-posframe--park-buffer-name)))
    (with-current-buffer buf
      (setq-local mode-line-format nil
                  header-line-format nil
                  tab-line-format nil
                  cursor-type nil
                  cursor-in-non-selected-windows nil
                  truncate-lines t))
    buf))

(defun etaf-posframe--park-frame (frame &optional parent-frame)
  "Hide and park graphical child FRAME for reuse instead of deleting it.
Return non-nil when FRAME was parked."
  (when (and (frame-live-p frame)
             (display-graphic-p frame)
             (frame-parent frame))
    (when (frame-visible-p frame)
      (make-frame-invisible frame t))
    (let ((win (frame-root-window frame))
          (park (etaf-posframe--park-buffer)))
      (when (and (window-live-p win) (buffer-live-p park))
        (set-window-dedicated-p win nil)
        (set-window-buffer win park)
        (set-window-hscroll win 0)
        (with-current-buffer park
          (set-window-start win (point-min) t)
          (set-window-point win (point-min)))))
    (modify-frame-parameters
     frame
     `((posframe-buffer . nil)
       (posframe-hidehandler . nil)
       (posframe-parent-buffer . nil)
       (no-accept-focus . t)
       (z-group . nil)
       (etaf-posframe-pooled . t)
       ,@(when (and (frame-live-p parent-frame)
                    (not (eq (frame-parent frame) parent-frame)))
           (list (cons 'parent-frame parent-frame)))))
    (setq etaf-posframe--frame-pool
          (cons frame
                (cl-remove-if (lambda (f)
                                (or (eq f frame)
                                    (not (frame-live-p f))
                                    (not (frame-parent f))))
                              etaf-posframe--frame-pool)))
    t))

(defun etaf-posframe--acquire-pooled-frame (parent-frame)
  "Pop and return a live parked graphical child frame for PARENT-FRAME."
  (when (and (frame-live-p parent-frame) (display-graphic-p parent-frame))
    (setq etaf-posframe--frame-pool
          (cl-remove-if-not
           (lambda (f)
             (and (frame-live-p f)
                  (display-graphic-p f)
                  (frame-parent f)
                  (frame-parameter f 'etaf-posframe-pooled)))
           etaf-posframe--frame-pool))
    (let ((match (cl-find-if
                  (lambda (f)
                    (and (eq (frame-parent f) parent-frame)
                         (not (cl-some (lambda (p)
                                         (eq (etaf-posframe--panel-frame p) f))
                                       etaf-posframe--panels))))
                  etaf-posframe--frame-pool)))
      (when match
        (setq etaf-posframe--frame-pool (delq match etaf-posframe--frame-pool))
        (set-frame-parameter match 'etaf-posframe-pooled nil)
        match))))

(defun etaf-posframe--configure-pooled-frame (frame panel lines)
  "Reconfigure parked graphical child FRAME in place for PANEL and LINES.
Leaves FRAME invisible so callers can fit and place it without flashing."
  (let* ((options (etaf-posframe--panel-options panel))
         (buffer (etaf-posframe--panel-buffer panel))
         (parent-frame (etaf-posframe--panel-parent-frame panel))
         (parent-buffer (etaf-posframe--panel-parent panel))
         (title (plist-get options :title))
         (border (plist-get options :border))
         (focusable (and (plist-get options :focusable) t))
         (theme-ref (etaf-posframe--panel-theme panel))
         (theme (and theme-ref (etaf-value theme-ref)))
         (bg (or (plist-get theme :ui-panel-bg) "#FFFFFF"))
         (fg (or (plist-get theme :ui-fg) "#000000"))
         (border-width (or (plist-get border :width)
                           etaf-posframe-border-width))
         (border-color (or (plist-get border :color)
                           (plist-get theme :ui-panel-border)))
         (char-w (max 1 (frame-char-width parent-frame)))
         (char-h (max 1 (frame-char-height parent-frame)))
         (pixel-w (or (plist-get options :pixel-width)
                      (* (or (plist-get options :width) 1) char-w)))
         (pixel-h (* (max 1 (+ lines (if title 1 0))) char-h))
         (win (frame-root-window frame)))
    (when (and (frame-live-p frame) (frame-visible-p frame))
      (make-frame-invisible frame t))
    (with-current-buffer buffer
      (setq-local posframe--frame frame
                  posframe--accept-focus focusable))
    (modify-frame-parameters
     frame
     `((parent-frame . ,parent-frame)
       (posframe-buffer . ,(cons (buffer-name buffer) buffer))
       (posframe-hidehandler . nil)
       (posframe-parent-buffer . ,(when (buffer-live-p parent-buffer)
                                    (cons (buffer-name parent-buffer)
                                          parent-buffer)))
       (foreground-color . ,fg)
       (background-color . ,bg)
       (font . ,(face-attribute 'default :font parent-frame))
       (no-accept-focus . ,(not focusable))
       (left-fringe . 0)
       (right-fringe . 0)
       (border-width . 0)
       (internal-border-width . ,border-width)
       (child-frame-border-width . ,border-width)
       (vertical-scroll-bars . nil)
       (horizontal-scroll-bars . nil)
       (menu-bar-lines . 0)
       (tool-bar-lines . 0)
       (tab-bar-lines . 0)
       (line-spacing . 0)
       (cursor-type . nil)
       (unsplittable . t)
       (no-other-frame . t)
       (undecorated . t)
       (no-special-glyphs . t)
       (skip-taskbar . t)
       (desktop-dont-save . t)
       (minibuffer . ,(minibuffer-window parent-frame))
       (top-visible . 24)
       (snap-width . 12)
       (drag-with-header-line . ,(and (etaf-posframe--draggable-p options) t))
       (drag-internal-border . ,(not (null (plist-get options :resizable))))
       (z-group . nil)
       (etaf-posframe-pooled . nil)))
    (set-face-attribute 'default frame
                        :background (or (plist-get theme :ui-panel-bg) bg)
                        :foreground (or (plist-get theme :ui-panel-fg) fg))
    (when border-color
      (set-face-background
       (if (facep 'child-frame-border) 'child-frame-border 'internal-border)
       border-color frame))
    (when (window-live-p win)
      (set-window-dedicated-p win nil)
      (set-window-parameter win 'mode-line-format 'none)
      (set-window-parameter win 'header-line-format (if title nil 'none))
      (set-window-buffer win buffer)
      (set-window-dedicated-p win t)
      (set-window-scroll-bars win 0 nil nil)
      (set-window-hscroll win 0)
      (with-current-buffer buffer
        (set-window-start win (point-min) t)
        (set-window-point win (point-min))))
    (let ((frame-resize-pixelwise t))
      (set-frame-size frame pixel-w pixel-h t))
    frame))

(defun etaf-posframe--release-buffer-frame (buffer &optional frame parent-frame)
  "Release the child frame associated with BUFFER safely.
On graphical displays, parks the child frame for reuse instead of calling
`delete-frame', avoiding macOS NS `NSTextInputContext' crashes inside
`ns_free_frame_resources'.  On text terminals, deletes the frame."
  (let ((target (or (and (frame-live-p frame) frame)
                    (and (buffer-live-p buffer)
                         (fboundp 'posframe--find-existing-posframe)
                         (posframe--find-existing-posframe buffer)))))
    (cond
     ((and (frame-live-p target) (display-graphic-p target) (frame-parent target))
      (etaf-posframe--park-frame target parent-frame))
     ((buffer-live-p buffer)
      (when (fboundp 'posframe-hide)
        (etaf-posframe--safe-call "posframe-hide" #'posframe-hide buffer))
      (when (fboundp 'posframe-delete-frame)
        (etaf-posframe--safe-call "posframe-delete-frame"
                                  #'posframe-delete-frame buffer)))
     ((frame-live-p target)
      (when (frame-visible-p target)
        (make-frame-invisible target t))
      (when (and (not (display-graphic-p target)) (> (length (frame-list)) 1))
        (let ((delete-frame-functions nil))
          (delete-frame target)))))))

;;; Geometry & placement poshandlers

(defun etaf-posframe--frame-geometry (frame)
  "Return (PIXEL-WIDTH PIXEL-HEIGHT CHAR-WIDTH CHAR-HEIGHT) of FRAME, or nil."
  (when (frame-live-p frame)
    (list (frame-pixel-width frame)
          (frame-pixel-height frame)
          (max 1 (frame-char-width frame))
          (max 1 (frame-char-height frame)))))

(defun etaf-posframe--anchor-window (parent &optional preferred)
  "Return the non-minibuffer window on PARENT to anchor against.
Uses PREFERRED when it is live on PARENT and not a minibuffer, otherwise
PARENT's selected window (stepping back from the minibuffer when active)."
  (cond
   ((and (window-live-p preferred)
         (eq (window-frame preferred) parent)
         (not (window-minibuffer-p preferred)))
    preferred)
   ((frame-live-p parent)
    (let ((selected (frame-selected-window parent)))
      (if (and (window-live-p selected) (not (window-minibuffer-p selected)))
          selected
        (let ((mini-owner (minibuffer-selected-window)))
          (if (and (window-live-p mini-owner)
                   (eq (window-frame mini-owner) parent)
                   (not (window-minibuffer-p mini-owner)))
              mini-owner
            (frame-first-window parent))))))))

(defun etaf-posframe--placement-stacked-p (placement options)
  "Return non-nil when PLACEMENT with OPTIONS participates in anchor stacking."
  (and (plist-get options :stack)
       (memq (car placement) '(anchor anchor+offset))))

(defun etaf-posframe--placement-window-relative-p (placement)
  "Return non-nil when PLACEMENT depends on a parent window's pixel edges."
  (pcase (car placement)
    ('cells t)
    ('anchor (string-prefix-p "window-" (symbol-name (cdr placement))))
    ('anchor+offset (string-prefix-p "window-" (symbol-name (nth 1 placement))))
    (_ nil)))

(defun etaf-posframe--placement-point-p (placement)
  "Return non-nil when PLACEMENT anchors to buffer point."
  (and (memq (car placement) '(anchor anchor+offset))
       (memq (if (eq (car placement) 'anchor)
                 (cdr placement)
               (nth 1 placement))
             '(point point-top))))

(defun etaf-posframe--rect (info kind)
  "Return (LEFT TOP RIGHT BOTTOM) pixels for anchor KIND.
KIND is `frame' for the whole parent frame or `window' for the parent window's
text area."
  (if (eq kind 'window)
      (let* ((window (plist-get info :parent-window))
             (edges (and (window-live-p window)
                         (window-inside-pixel-edges window))))
        (or edges (list 0 0 0 0)))
    (let* ((frame (plist-get info :parent-frame))
           (bevel (etaf-posframe--terminal-bevel (plist-get info :posframe)))
           (width (or (plist-get info :parent-frame-width)
                      (and (frame-live-p frame) (frame-pixel-width frame))
                      0))
           (height (or (plist-get info :parent-frame-height)
                       (and (frame-live-p frame) (frame-pixel-height frame))
                       0)))
      (list bevel bevel (max 0 (- width bevel)) (max 0 (- height bevel))))))

(defun etaf-posframe--anchor-position (info kind place)
  "Return the pixel position of PLACE inside KIND for INFO.
The panel keeps a margin to the edge it is anchored to, so it never sits on the
parent's scroll bar or window border."
  (let* ((rect (etaf-posframe--rect info kind))
         (left (nth 0 rect))
         (top (nth 1 rect))
         (right (nth 2 rect))
         (bottom (nth 3 rect))
         (bevel (etaf-posframe--terminal-bevel (plist-get info :posframe)))
         (width (+ (or (plist-get info :posframe-width) 0) bevel))
         (height (+ (or (plist-get info :posframe-height) 0) bevel))
         (cell (or (plist-get info :font-width) 8))
         (margin (if (eq kind 'window) (max 1 (/ cell 2)) cell))
         (right-edge (max left (- right width margin)))
         (bottom-edge (max top (- bottom height margin)))
         (x (pcase place
              ((or 'top-left 'center-left 'bottom-left) left)
              ((or 'top-right 'center-right 'bottom-right) right-edge)
              (_ (max left (/ (- right left width) 2)))))
         (y (pcase place
              ((or 'top-left 'top-center 'top-right) (+ top margin))
              ((or 'bottom-left 'bottom-center 'bottom-right) bottom-edge)
              (_ (max top (/ (- bottom top height) 2))))))
    (cons x y)))

(defvar etaf-posframe--anchor-handlers
  (let (table)
    (dolist (kind '(frame window))
      (dolist (place etaf-posframe--anchor-places)
        (let ((kind kind) (place place))
          (push (cons (intern (format "%s-%s" kind place))
                      (lambda (info) (etaf-posframe--anchor-position info kind place)))
                table))))
    table)
  "Poshandler of every symbol in `etaf-posframe--anchors'.")

(defun etaf-posframe--frame-rect (frame)
  "Return (X Y WIDTH HEIGHT) of FRAME in its parent's pixels.
`frame-position' is the read side of the `set-frame-position' that placed the
frame: a TTY child frame keeps its origin there and reports nil `left' and
`top' parameters, which would stack every panel at the frame's top left."
  (when (frame-live-p frame)
    (let* ((position (frame-position frame))
           (bevel (etaf-posframe--terminal-bevel frame)))
      (list (or (car position) 0)
            (or (cdr position) 0)
            (+ (frame-pixel-width frame) bevel)
            (+ (frame-pixel-height frame) bevel)))))

(defun etaf-posframe--rect-overlap-p (a b)
  "Return non-nil when rectangles A and B, both (X Y WIDTH HEIGHT), overlap."
  (and (< (nth 0 a) (+ (nth 0 b) (nth 2 b)))
       (> (+ (nth 0 a) (nth 2 a)) (nth 0 b))
       (< (nth 1 a) (+ (nth 1 b) (nth 3 b)))
       (> (+ (nth 1 a) (nth 3 a)) (nth 1 b))))

(defun etaf-posframe--stack-gap (info)
  "Return the cell gap between panels stacked through INFO.
The package gap is in pixels; a terminal reports one pixel per cell, where six
cells would read as a hole rather than a gap."
  (if (> (etaf-posframe--terminal-bevel (plist-get info :posframe)) 0)
      1
    etaf-posframe--stack-gap))

(defun etaf-posframe--stack-clear-y (x y width height top bottom down others info)
  "Return the Y nearest Y where a WIDTH by HEIGHT panel at X is clear.
DOWN stacks the panel below every panel it meets and otherwise stacks it above
them, keeping `etaf-posframe--stack-gap' between the frames.  OTHERS are the
live panels as (X Y WIDTH HEIGHT).  Return nil when no such Y lies between TOP
and BOTTOM."
  (let ((y y)
        (gap (etaf-posframe--stack-gap info))
        (guard 0))
    (while (and (< guard 100)
                (cl-some (lambda (other)
                           (etaf-posframe--rect-overlap-p
                            (list x y width height) other))
                         others))
      (let* ((rect (list x y width height))
             (blocking (cl-remove-if-not
                        (lambda (other)
                          (etaf-posframe--rect-overlap-p rect other))
                        others))
             (edge (if down
                       (apply #'max
                              (mapcar (lambda (other)
                                        (+ (nth 1 other) (nth 3 other)))
                                      blocking))
                     (apply #'min
                            (mapcar (lambda (other) (nth 1 other))
                                    blocking)))))
        (setq y (if down
                    (+ edge gap)
                  (- edge gap height)))
        (cl-incf guard)))
    (and (>= y top)
         (<= (+ y height) bottom)
         y)))

(defun etaf-posframe--stacking-poshandler (at &optional base-handler)
  "Return a poshandler placing the panel at AT, clear of live panels.
BASE-HANDLER, when non-nil, computes the starting anchor position (such as an
offset anchor); otherwise `etaf-posframe--poshandler' for AT is used.
A panel stacks against live non-modal panels on the same parent frame,
excluding itself: from a top or centre anchor it sits directly below the lowest
panel it meets, from a bottom one directly above the highest, and a column to
the left takes it when the frame has no room left, never outside the frame."
  (let* ((base (or base-handler (etaf-posframe--poshandler at)))
         (place (cadr (split-string (symbol-name at) "-")))
         (down (not (and place (string-prefix-p "bottom" place)))))
    (lambda (info)
      (let* ((position (funcall base info))
             (x0 (car position))
             (y0 (cdr position))
             (self (plist-get info :posframe))
             (parent (or (plist-get info :parent-frame)
                         (and (frame-live-p self) (frame-parent self))))
             (bevel (etaf-posframe--terminal-bevel self))
             (width (+ (or (plist-get info :posframe-width) 0) bevel))
             (height (+ (or (plist-get info :posframe-height) 0) bevel))
             (frame-rect (etaf-posframe--rect info 'frame))
             (left (nth 0 frame-rect))
             (top (nth 1 frame-rect))
             (bottom (nth 3 frame-rect))
             (others
              (if (eq etaf-posframe--stack-obstacles :auto)
                  (delq nil
                        (mapcar (lambda (panel)
                                  (let ((frame (etaf-posframe--panel-frame panel)))
                                    (when (and (not (etaf-posframe--panel-modal-p panel))
                                               (not (eq frame self))
                                               (or (null parent)
                                                   (eq (etaf-posframe--panel-parent-frame panel)
                                                       parent)))
                                      (etaf-posframe--frame-rect frame))))
                                (etaf-posframe-panels)))
                etaf-posframe--stack-obstacles)))
        (or (cl-loop for column from 0 below 60
                     for x = (- x0 (* column (+ width (etaf-posframe--stack-gap info))))
                     while (>= x left)
                     for y = (etaf-posframe--stack-clear-y
                              x y0 width height top bottom down others info)
                     when y return (cons x y))
            (cons x0 y0))))))

(defun etaf-posframe--cell-poshandler (cell)
  "Return a poshandler that puts the panel at CELL, a (ROW . COLUMN) pair.
Rows and columns count from the top left of the parent window's text area and
start at zero, so (0 . 0) is its first cell."
  (lambda (info)
    (let* ((rect (etaf-posframe--rect info 'window))
           (row (car cell))
           (column (cdr cell))
           (char-width (or (plist-get info :font-width)
                           (frame-char-width (or (plist-get info :parent-frame)
                                                 (selected-frame)))))
           (line-prefix (if (plist-get info :respect-header-line)
                            (plist-get info :header-line-height)
                          0))
           (char-height (or (plist-get info :font-height) 0)))
      (cons (+ (nth 0 rect) (* column char-width))
            (+ (nth 1 rect) (* row char-height) (or line-prefix 0))))))

(defun etaf-posframe--offset-poshandler (base offset)
  "Return a poshandler shifting BASE by OFFSET, a (ROWS . COLUMNS) cell pair."
  (lambda (info)
    (let* ((position (funcall base info))
           (cells (if (functionp offset) (funcall offset) offset))
           (char-width (or (plist-get info :font-width)
                           (frame-char-width (or (plist-get info :parent-frame)
                                                 (selected-frame)))))
           (char-height (or (plist-get info :font-height) 0)))
      (cons (+ (car position) (* (or (cdr cells) 0) char-width))
            (+ (cdr position) (* (or (car cells) 0) char-height))))))

(defun etaf-posframe--poshandler (at)
  "Return the posframe poshandler for anchor AT."
  (pcase at
    ('point #'posframe-poshandler-point-bottom-left-corner-upward)
    ('point-top #'posframe-poshandler-point-top-left-corner)
    ((pred functionp) at)
    (_ (or (cdr (assq at etaf-posframe--anchor-handlers))
           (signal 'etaf-posframe-error (list "Unsupported panel :at" at))))))

(defun etaf-posframe--clamp-terminal-poshandler (handler)
  "Return HANDLER with its result kept inside a terminal frame.
A terminal border takes a cell outside the frame size, so a poshandler that
puts the frame origin at a screen edge (`point' at the first column, for
example) would lose its left or top border."
  (lambda (info)
    (let ((position (funcall handler info))
          (bevel (etaf-posframe--terminal-bevel (plist-get info :posframe))))
      (if (zerop bevel)
          position
        (let ((width (+ (or (plist-get info :posframe-width) 0) bevel))
              (height (+ (or (plist-get info :posframe-height) 0) bevel))
              (parent-width (or (plist-get info :parent-frame-width) 0))
              (parent-height (or (plist-get info :parent-frame-height) 0)))
          (cons (max 1 (min (car position)
                            (max 1 (- parent-width width 1))))
                (max 1 (min (cdr position)
                            (max 1 (- parent-height height 1))))))))))

(defun etaf-posframe--placement-poshandler (placement options)
  "Return the poshandler for PLACEMENT with OPTIONS."
  (etaf-posframe--clamp-terminal-poshandler
   (let ((stack (plist-get options :stack)))
     (pcase (car placement)
       ('cells (etaf-posframe--cell-poshandler (cdr placement)))
       ('pixels (lambda (_info) (cdr placement)))
       ('function (cdr placement))
       ('anchor
        (if stack
            (etaf-posframe--stacking-poshandler (cdr placement))
          (etaf-posframe--poshandler (cdr placement))))
       ('anchor+offset
        (let* ((anchor (nth 1 placement))
               (offset (cons (nth 2 placement) (nth 3 placement)))
               (base (etaf-posframe--offset-poshandler
                      (etaf-posframe--poshandler anchor) offset)))
          (if stack
              (etaf-posframe--stacking-poshandler anchor base)
            base)))))))

;;; Unified child-frame backend for `etaf-pip'

(defun etaf-posframe--pip-paint-border (frame color)
  "Paint 1px child-frame hairline border on FRAME with COLOR."
  (when (and (frame-live-p frame) color)
    (let ((face (if (facep 'child-frame-border)
                    'child-frame-border
                  'internal-border)))
      (unless (equal color (face-attribute face :background frame))
        (set-face-background face color frame)))))

(defun etaf-posframe--pip-acquire-frame (parent geo bg fg)
  "Acquire a recycled graphical child frame for `etaf-pip' on PARENT.
Reuses `etaf-posframe--frame-pool' so floating panels, modals and PiP windows
share one macOS-safe graphical child-frame pool."
  (let* ((params `((parent-frame . ,parent)
                   (minibuffer . nil)
                   (undecorated . t)
                   (tab-bar-lines . 0)
                   (tool-bar-lines . 0)
                   (menu-bar-lines . 0)
                   (left-fringe . 0)
                   (right-fringe . 0)
                   (vertical-scroll-bars . nil)
                   (horizontal-scroll-bars . nil)
                   (border-width . 0)
                   (internal-border-width . 1)
                   (child-frame-border-width . 1)
                   (line-spacing . 0)
                   (drag-with-header-line . t)
                   (drag-internal-border . t)
                   (top-visible . 24)
                   (snap-width . 12)
                   (z-group . above)
                   (no-other-frame . t)
                   (no-accept-focus . nil)
                   (background-color . ,bg)
                   (foreground-color . ,fg)))
         (pooled (etaf-posframe--acquire-pooled-frame parent)))
    (if pooled
        (progn
          (modify-frame-parameters pooled params)
          (let ((frame-resize-pixelwise t))
            (set-frame-size pooled
                            (plist-get geo :frame-px-w)
                            (plist-get geo :frame-px-h) t))
          (set-frame-position pooled (plist-get geo :left) (plist-get geo :top))
          (unless (frame-visible-p pooled)
            (make-frame-visible pooled))
          pooled)
      (make-frame
       (append params
               `((width . (text-pixels . ,(plist-get geo :frame-px-w)))
                 (height . (text-pixels . ,(plist-get geo :frame-px-h)))
                 (left . ,(plist-get geo :left))
                 (top . ,(plist-get geo :top))))))))

(defun etaf-posframe--pip-park-frame (frame parent-frame _restore-focus)
  "Park graphical PiP child FRAME into the shared `etaf-posframe' pool."
  (etaf-posframe--park-frame frame parent-frame))

(defun etaf-posframe--open-pip-frame (spec)
  "Acquire a pooled floating PiP child frame for SPEC via the Portal host API.
SPEC carries `:parent', `:geometry', `:bg' and `:fg'.  Returns a handle plist
with `:frame', `:paint-border', `:focus' and `:park' callbacks."
  (let* ((parent (plist-get spec :parent))
         (geo (plist-get spec :geometry))
         (bg (plist-get spec :bg))
         (fg (plist-get spec :fg))
         (frame (etaf-posframe--pip-acquire-frame parent geo bg fg)))
    (when (frame-live-p frame)
      (list :frame frame
            :paint-border (lambda (color)
                            (etaf-posframe--pip-paint-border frame color))
            :focus #'etaf-posframe--restore-input-focus
            :park (lambda (parent-frame restore-focus)
                    (etaf-posframe--pip-park-frame
                     frame parent-frame restore-focus))))))

(unless (etaf-portal-host 'pip-frame)
  (etaf-portal-register-host 'pip-frame #'etaf-posframe--open-pip-frame))

(provide 'etaf-posframe-pool)
;;; etaf-posframe-pool.el ends here
