;;; ebox-drag.el --- Pointer drag tracking, press claims, and TTY decoding -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Tracks primary-button press and drag gestures with `track-mouse', edge
;; band reporting, drag-lock modifier handling, xterm-mouse escape decoding
;; on text terminals, and keymap-owner lookup.

;;; Code:

(require 'cl-lib)
(require 'ebox-node)
(require 'ebox-inline)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)
(require 'ebox-scroll)
(require 'ebox-focus)

;;;; Internal command wrapper and keymap ownership

(defvar ebox--dispatching-activation nil
  "Non-nil while invoking a target already selected by Ebox activation.")

(defun ebox--make-internal-command (name fn)
  "Return an uninterned interactive command symbol named NAME wrapping FN."
  (let ((sym (make-symbol name)))
    (fset sym fn)
    sym))

(defun ebox--declared-keymap (node)
  "Return the keymap NODE uses, inherited from its nearest declaring ancestor."
  (let (found done)
    (while (and node (not done))
      (let ((inter (ebox-node-inter node)))
        (cond
         ((plist-get inter :disabled) (setq done t))
         ((plist-member inter :keymap)
          (setq found (plist-get inter :keymap) done t))))
      (setq node (ebox-node-parent node)))
    found))

(defun ebox--keymap-owner (node)
  "Return NODE's nearest ancestor-or-self declaring a non-nil keymap."
  (let (found done)
    (while (and node (not done))
      (let ((inter (ebox-node-inter node)))
        (when (plist-member inter :keymap)
          (setq done t)
          (when (and (plist-get inter :keymap) (not (plist-get inter :disabled)))
            (setq found node))))
      (setq node (ebox-node-parent node)))
    found))

(defun ebox--event-owner (position)
  "Return the keymap owner node painted at buffer POSITION."
  (when (and (integer-or-marker-p position)
             (<= (point-min) position) (< position (point-max)))
    (let ((node (ebox--text-node-at position)))
      (and node (ebox--keymap-owner node)))))

;;;; Pointer coordinate helpers and TTY mouse decoding

(defvar ebox--drag-active nil
  "Non-nil inside the primary-button tracking loop.")

(defcustom ebox-drag-edge-band 1
  "Lines and columns from a window edge where a drag reports edge intent."
  :type 'number
  :group 'ebox)

(defcustom ebox-drag-edge-interval 0.12
  "Seconds between `edge' gestures while a drag rests in or past the edge band."
  :type 'number
  :group 'ebox)

(defun ebox--drag-edge-band ()
  "Return the configured drag edge band in lines or columns."
  (if (and (numberp ebox-drag-edge-band) (> ebox-drag-edge-band 0))
      ebox-drag-edge-band
    1))

(defun ebox--drag-edge-interval ()
  "Return the configured seconds between `edge' gestures."
  (if (and (numberp ebox-drag-edge-interval) (> ebox-drag-edge-interval 0))
      ebox-drag-edge-interval
    0.12))

(defun ebox--drag-pointer (position window)
  "Return POSITION as (X . Y) pixels from WINDOW's text-area origin, or nil."
  (let ((xy (posn-x-y position)) (where (posn-window position))
        (area (posn-area position)) (frame (window-frame window)))
    (when-let* (((and (consp xy) (numberp (car xy)) (numberp (cdr xy))))
                (origin
                 (cond
                  ((and (window-live-p where) (eq (window-frame where) frame))
                   (let ((outer (window-pixel-edges where))
                         (inner (window-inside-pixel-edges where)))
                     (cons (nth 0 (if area outer inner))
                           (nth 1 (if (memq area '(nil left-margin right-margin
                                                       left-fringe right-fringe))
                                      inner
                                    outer)))))
                  ((eq where frame) (cons 0 0)))))
      (let ((inside (window-inside-pixel-edges window)))
        (cons (- (+ (car origin) (car xy)) (nth 0 inside))
              (- (+ (cdr origin) (cdr xy)) (nth 1 inside)))))))

(defun ebox--drag-clamp (pointer width height)
  "Return POINTER clamped to a WIDTH by HEIGHT text area."
  (cons (min (max (car pointer) 0) (max 0 (1- width)))
        (min (max (cdr pointer) 0) (max 0 (1- height)))))

(defun ebox--escape-event-p (event)
  "Return non-nil when EVENT is the Escape key."
  (or (eq event 'escape)
      (eq (event-basic-type event) 'escape)
      (equal event ?\e)))

(defun ebox--drag-edge-symbols (position width height band-x band-y)
  "Return edge symbols POSITION rests against or is past."
  (let ((x (car position)) (y (cdr position)))
    (delq nil (list (and (<= x band-x) 'left)
                    (and (>= x (- width band-x)) 'right)
                    (and (<= y band-y) 'top)
                    (and (>= y (- height band-y)) 'bottom)))))

(defconst ebox--tty-read-key-map
  (let ((map (make-sparse-keymap)))
    (define-key map [t] #'ignore)
    (define-key map [?\e] nil)
    map)
  "Fallback-disabling map for `read-key' on Emacs 29.")

(defun ebox--tty-xterm-mouse-p (&optional frame)
  "Return non-nil when FRAME decodes pointer events through `xterm-mouse-mode'."
  (let ((frame (or frame (selected-frame))))
    (and (not (display-graphic-p frame))
         (or (bound-and-true-p xterm-mouse-mode)
             (and (frame-live-p frame)
                  (terminal-parameter frame 'xterm-mouse-mode))))))

(defun ebox--read-decoded-key ()
  "Read one decoded event through `read-key' with unbound fallbacks disabled."
  (let ((mouse-autoselect-window nil)
        (max (cdr (func-arity #'read-key))))
    (if (or (eq max 'many) (and (integerp max) (>= max 2)))
        (with-suppressed-warnings ((callargs read-key))
          (read-key nil t))
      (let ((read-key-empty-map ebox--tty-read-key-map))
        (read-key)))))

(defun ebox--tty-area-drag-event (down end-posn)
  "Build a drag release event from xterm-mouse DOWN and END-POSN."
  (let* ((down-type (car-safe down))
         (down-data (nth 1 down))
         (drag-type
          (if (symbolp down-type)
              (intern (string-replace "down-" "drag-" (symbol-name down-type)))
            'drag-mouse-1)))
    (list drag-type down-data end-posn)))

(defun ebox--read-pointer-event (&optional timeout frame)
  "Read one event while tracking the pointer, waiting at most TIMEOUT seconds."
  (let ((event (read-event nil nil timeout)))
    (if (and (eq event ?\e) (ebox--tty-xterm-mouse-p frame))
        (let* ((target (or frame (selected-frame)))
               (down (and (frame-live-p target)
                          (terminal-parameter target 'xterm-mouse-last-down))))
          (push event unread-command-events)
          (let ((decoded (ebox--read-decoded-key)))
            (when (and down
                       (mouse-movement-p decoded)
                       (eq (car unread-command-events) 0)
                       (frame-live-p target)
                       (null (terminal-parameter target 'xterm-mouse-last-down)))
              (setcar unread-command-events
                      (ebox--tty-area-drag-event down (event-end decoded))))
            decoded))
      event)))

;;;; Drag gesture state machine

(cl-defstruct (ebox--drag-st (:constructor ebox--drag-st-make) (:copier nil))
  "Mutable tracking state for one active `ebox--track-drag' gesture."
  window buffer mount owner callback button defer-active lock edge
  frame width height band-x band-y interval
  start position pointer last-event (reason 'input)
  edge-since next-edge elapsed moved done started finished active locked finishing)

(defun ebox--drag-available-p (st)
  "Return non-nil when drag ST's target node and window remain valid."
  (let ((window (ebox--drag-st-window st))
        (buffer (ebox--drag-st-buffer st))
        (mount (ebox--drag-st-mount st))
        (owner (ebox--drag-st-owner st)))
    (and (window-live-p window) (eq (window-buffer window) buffer)
         (eq (ebox-buffer-mount buffer) mount)
         (ebox--node-live-p owner mount)
         (ebox--node-visible-p owner)
         (ebox--node-enabled-p owner))))

(defun ebox--drag-emit (st phase)
  "Invoke drag ST's callback with a gesture plist for PHASE."
  (let* ((buffer (ebox--drag-st-buffer st))
         (start (ebox--drag-st-start st))
         (position (ebox--drag-st-position st))
         (pointer (ebox--drag-st-pointer st)))
    (with-current-buffer (if (buffer-live-p buffer) buffer (current-buffer))
      (funcall (ebox--drag-st-callback st)
               (list :phase phase
                     :event (ebox--drag-st-last-event st)
                     :node (ebox--drag-st-owner st)
                     :window (ebox--drag-st-window st)
                     :buffer buffer
                     :start (cons (car start) (cdr start))
                     :position (cons (car position) (cdr position))
                     :delta (cons (- (car position) (car start))
                                  (- (cdr position) (cdr start)))
                     :overshoot (cons (- (car pointer) (car position))
                                      (- (cdr pointer) (cdr position)))
                     :reason (and (eq phase 'cancel) (ebox--drag-st-reason st))
                     :edges (and (eq phase 'edge)
                                 (ebox--drag-edge-symbols
                                  pointer (ebox--drag-st-width st)
                                  (ebox--drag-st-height st)
                                  (ebox--drag-st-band-x st)
                                  (ebox--drag-st-band-y st)))
                     :elapsed (and (eq phase 'edge) (ebox--drag-st-elapsed st)))))))

(defun ebox--drag-track-xy (st xy)
  "Update drag ST's pointer and clamped text-area position to XY."
  (setf (ebox--drag-st-pointer st) xy
        (ebox--drag-st-position st)
        (ebox--drag-clamp xy (ebox--drag-st-width st) (ebox--drag-st-height st))
        (ebox--drag-st-moved st)
        (or (ebox--drag-st-moved st) (not (equal xy (ebox--drag-st-start st))))))

(defun ebox--drag-edge-tick (st)
  "Emit an `edge' gesture for drag ST when resting in the edge band."
  (when (and (ebox--drag-st-edge st) (ebox--drag-st-moved st)
             (not (ebox--drag-st-locked st))
             (not (ebox--drag-st-finishing st))
             (not (ebox--drag-st-done st)))
    (let ((edges (ebox--drag-edge-symbols
                  (ebox--drag-st-pointer st) (ebox--drag-st-width st)
                  (ebox--drag-st-height st) (ebox--drag-st-band-x st)
                  (ebox--drag-st-band-y st)))
          (now (float-time))
          (interval (ebox--drag-st-interval st)))
      (if (null edges)
          (setf (ebox--drag-st-edge-since st) nil
                (ebox--drag-st-next-edge st) nil)
        (unless (ebox--drag-st-edge-since st)
          (setf (ebox--drag-st-edge-since st) now
                (ebox--drag-st-next-edge st) (+ now interval)))
        (when (and (ebox--drag-st-next-edge st)
                   (>= now (ebox--drag-st-next-edge st)))
          (setf (ebox--drag-st-elapsed st) (- now (ebox--drag-st-edge-since st))
                (ebox--drag-st-edge-since st) now
                (ebox--drag-st-next-edge st) (+ now interval))
          (ebox--drag-emit st 'edge)
          (redisplay t))))))

(defun ebox--drag-coalesce-motion (next frame)
  "Collapse up to 64 queued motion events starting from NEXT on FRAME."
  (let ((count 1) (poll t))
    (while (and poll (< count 64))
      (let ((candidate (ebox--read-pointer-event 0 frame)))
        (cond
         ((null candidate) (setq poll nil))
         ((mouse-movement-p candidate)
          (setq next candidate count (1+ count)))
         (t (push candidate unread-command-events)
            (setq poll nil)))))
    next))

(defun ebox--drag-handle-motion-or-release (st next release)
  "Process pointer motion or primary RELEASE event NEXT for drag ST."
  (when (and (ebox--drag-st-defer-active st) (not release)
             (not (ebox--drag-st-active st)))
    (ebox--set-mount-state (ebox--drag-st-mount st) 'active (ebox--drag-st-owner st))
    (setf (ebox--drag-st-active st) t))
  (let ((xy (ebox--drag-pointer (if release (event-end next) (event-start next))
                                (ebox--drag-st-window st)))
        (before (ebox--drag-st-pointer st)))
    (when xy (ebox--drag-track-xy st xy))
    (cond
     (release
      (if (and (ebox--drag-st-lock st) (not (ebox--drag-st-locked st)))
          (progn (setf (ebox--drag-st-locked st) t)
                 (ebox--drag-emit st 'move))
        (setf (ebox--drag-st-finished st) t
              (ebox--drag-st-done st) t)
        (ebox--drag-emit st 'end)))
     ((not (equal (ebox--drag-st-pointer st) before))
      (ebox--drag-emit st 'move)))
    (redisplay t)))

(defun ebox--drag-handle-event (st next)
  "Dispatch one pointer tracking event NEXT for drag ST."
  (let* ((button (ebox--drag-st-button st))
         (modifiers (event-modifiers next))
         (primary-down (and (eq (event-basic-type next) button)
                            (memq 'down modifiers)))
         (release (and (eq (event-basic-type next) button)
                       (not (memq 'down modifiers))))
         (motion (mouse-movement-p next)))
    (cond
     ((and (eq (car-safe next) 'switch-frame)
           (eq (cadr next) (ebox--drag-st-frame st))
           (frame-live-p (cadr next)))
      (handle-switch-frame next))
     ((memq (car-safe next) '(focus-in focus-out help-echo)) nil)
     (t
      (setf (ebox--drag-st-last-event st) next)
      (cond
       ((and (ebox--drag-st-finishing st) release)
        (setf (ebox--drag-st-done st) t))
       ((and (ebox--drag-st-finishing st) motion) nil)
       ((ebox--escape-event-p next)
        (setf (ebox--drag-st-reason st) 'quit
              (ebox--drag-st-done st) t))
       ((and (ebox--drag-st-locked st) primary-down)
        (when-let* ((xy (ebox--drag-pointer (event-start next) (ebox--drag-st-window st))))
          (ebox--drag-track-xy st xy))
        (setf (ebox--drag-st-finished st) t
              (ebox--drag-st-finishing st) t
              (ebox--drag-st-locked st) nil)
        (ebox--drag-emit st 'end)
        (redisplay t))
       ((or release motion)
        (ebox--drag-handle-motion-or-release st next release))
       ((and primary-down (not (ebox--drag-st-finishing st)))
        (push next unread-command-events)
        (setf (ebox--drag-st-finished st) t
              (ebox--drag-st-done st) t)
        (ebox--drag-emit st 'end))
       (t
        (push next unread-command-events)
        (setf (ebox--drag-st-reason st) 'input
              (ebox--drag-st-done st) t)))))))

(defvar ebox--before-control-gesture-fn nil
  "Hook `(BUFFER NODE)' run before an interactive press or drag executes.")

(defun ebox--track-drag (event callback &optional defer-active lock edge)
  "Track primary-button EVENT on its owner, calling CALLBACK per phase."
  (when ebox--drag-active
    (user-error "An Ebox drag is already active"))
  (let* ((press (event-start event)) (window (posn-window press)))
    (unless (and (window-live-p window) (null (posn-area press)))
      (user-error "Ebox drag requires a live text window"))
    (let* ((buffer (window-buffer window))
           (mount (ebox-buffer-mount buffer))
           (start (ebox--drag-pointer press window))
           (owner (and mount start
                       (with-current-buffer buffer
                         (ebox--event-owner (posn-point press)))))
           (edges (window-inside-pixel-edges window))
           (frame (window-frame window))
           (band (ebox--drag-edge-band))
           (st (ebox--drag-st-make
                :window window :buffer buffer :mount mount :owner owner
                :callback callback :button (event-basic-type event)
                :defer-active defer-active :lock lock :edge edge
                :frame frame
                :width (- (nth 2 edges) (nth 0 edges))
                :height (- (nth 3 edges) (nth 1 edges))
                :band-x (max 1 (* band (frame-char-width frame)))
                :band-y (max 1 (* band (frame-char-height frame)))
                :interval (ebox--drag-edge-interval)
                :start start :position start :pointer start :last-event event))
           (ebox--drag-active t)
           (mouse-fine-grained-tracking t))
      (when (and owner (ebox--drag-available-p st))
        (unwind-protect
            (condition-case problem
                (progn
                  (unless defer-active
                    (when (functionp ebox--before-control-gesture-fn)
                      (funcall ebox--before-control-gesture-fn buffer owner))
                    (ebox--set-mount-state mount 'active owner)
                    (setf (ebox--drag-st-active st) t))
                  (setf (ebox--drag-st-started st) t)
                  (when (and show-help-function (display-graphic-p frame))
                    (funcall show-help-function nil))
                  (ebox--drag-emit st 'start)
                  (track-mouse
                    (let ((track-mouse 'dragging)
                          (show-help-function #'ignore))
                      (while (and (not (ebox--drag-st-done st))
                                  (or (ebox--drag-st-finishing st)
                                      (ebox--drag-available-p st)))
                        (when-let* ((next (ebox--read-pointer-event 0.05 frame)))
                          (unless (or (ebox--drag-st-finishing st)
                                      (ebox--drag-available-p st))
                            (push next unread-command-events)
                            (setf (ebox--drag-st-reason st) 'target-unavailable
                                  (ebox--drag-st-done st) t))
                          (when (and (not (ebox--drag-st-done st))
                                     (not (ebox--drag-st-finishing st))
                                     (mouse-movement-p next))
                            (setq next (ebox--drag-coalesce-motion next frame)))
                          (unless (ebox--drag-st-done st)
                            (ebox--drag-handle-event st next)))
                        (ebox--drag-edge-tick st))
                      (unless (or (ebox--drag-st-finished st)
                                  (ebox--drag-available-p st))
                        (setf (ebox--drag-st-reason st) 'target-unavailable)))))
              ((error quit)
               (setf (ebox--drag-st-reason st) (if (eq (car problem) 'quit) 'quit 'error))
               (signal (car problem) (cdr problem))))
          (unwind-protect
              (when (and (ebox--drag-st-started st) (not (ebox--drag-st-finished st)))
                (ebox--drag-emit st 'cancel))
            (when (and (ebox--drag-st-active st) (eq (ebox-buffer-mount buffer) mount))
              (ebox--set-mount-state mount 'active nil))))))))

(defun ebox--track-press (event)
  "Track primary-button EVENT until release; activate its owner when still hit."
  (let* ((window (posn-window (event-start event)))
         (buffer (and (window-live-p window) (window-buffer window)))
         (release-key (cond ((memq 'triple (event-modifiers event)) [triple-mouse-1])
                            ((memq 'double (event-modifiers event)) [double-mouse-1])
                            (t [mouse-1]))))
    (when (and buffer (ebox-buffer-mount buffer))
      (ebox--track-drag
       event
       (lambda (gesture)
         (when (eq (plist-get gesture :phase) 'end)
           (let* ((owner (plist-get gesture :node))
                  (mount (ebox-buffer-mount buffer))
                  (end (event-end (plist-get gesture :event)))
                  (position (and (eq (posn-window end) window)
                                 (null (posn-area end))
                                 (posn-point end)))
                  (hit (with-current-buffer buffer (ebox--event-owner position))))
             (when (eq owner hit)
               (ebox--set-mount-state mount 'active nil)
               (when (and (eq window (selected-window))
                          (ebox--focusable-p owner mount))
                 (ebox-focus owner buffer))
               (let* ((map (ebox--declared-keymap owner))
                      (command (and (keymapp map) (lookup-key map release-key)))
                      (ebox--dispatching-activation t)
                      (last-input-event (plist-get gesture :event)))
                 (when (commandp command)
                   (when (functionp ebox--before-control-gesture-fn)
                     (funcall ebox--before-control-gesture-fn buffer owner))
                   (with-current-buffer buffer (command-execute command))))))))
       t))))

(defconst ebox--claimed-mouse-events
  (append '(mouse-1 double-mouse-1 triple-mouse-1
            down-mouse-1 double-down-mouse-1 triple-down-mouse-1
            drag-mouse-1 double-drag-mouse-1 triple-drag-mouse-1)
          (cl-loop for modifier in '(shift control meta super hyper)
                   append (mapcar (lambda (base) (event-convert-list (list modifier base)))
                                  '(down-mouse-1 mouse-1 drag-mouse-1))))
  "Primary-button events an activatable or draggable owner claims.")

(defconst ebox--press-command-cmd
  (ebox--make-internal-command
   "ebox--press-command"
   (lambda (press) (interactive (list last-input-event))
     (ebox--track-press press)))
  "Internal uninterned command for `ebox--track-press'.")

(defconst ebox--press-claim-keymap
  (let ((map (make-sparse-keymap)))
    (dolist (event ebox--claimed-mouse-events)
      (define-key map (vector event)
                  (if (memq 'down (event-modifiers event))
                      ebox--press-command-cmd
                    #'ignore)))
    map)
  "Shared parent claiming the primary-button sequence for press-only keymaps.")

(provide 'ebox-drag)

;;; ebox-drag.el ends here
