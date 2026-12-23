;;; etaf-desktop-windows.el --- Window, workspace and canvas fitting operations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Window lifecycle and geometry operations (`open', `close', `focus', `move',
;; `resize', `maximize', `minimize', `restore'), workspace switching and
;; Emacs window canvas fitting for `etaf-desktop'.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-desktop-state)
(require 'etaf-desktop-layout)

;; ---------------------------------------------------------------------------
;; Window Lifecycle & Geometry Mutations
;; ---------------------------------------------------------------------------

(defun etaf-desktop--tiled-window-p (desktop window)
  "Return whether DESKTOP's layout policy owns WINDOW's rectangle."
  (etaf-desktop--layout-window-tiled-p desktop window))

(defun etaf-desktop--floating-window-p (desktop state window)
  "Return whether WINDOW permits direct scalar geometry writes in STATE."
  (and (etaf-desktop--active-workspace-window-p state window)
       (not (etaf-desktop--tiled-window-p desktop window))
       (not (etaf-desktop--window-maximized window))))

(defun etaf-desktop--write-mode (desktop state window function)
  "Apply FUNCTION's mode and geometry writes to retained WINDOW in one batch."
  (etaf-call-with-batch function)
  (etaf-desktop-layout-refresh
   desktop (etaf-desktop--state-active-workspace state))
  (etaf-desktop--window-plist window))

(defun etaf-desktop--focus-tiled-window (desktop state window)
  "Focus tiled WINDOW and let the layout policy reassert its rectangle."
  (if (etaf-desktop--retained-focus-p state window)
      (etaf-call-with-batch (etaf-desktop--window-focus-writer window))
    (etaf-desktop-focus-window desktop (etaf-desktop--window-id window)))
  (etaf-desktop-layout-refresh
   desktop (etaf-desktop--window-workspace window))
  (etaf-desktop--window-plist window))

(cl-defun etaf-desktop-open-window
    (desktop id &key title view (x 0) (y 0) (width 400) (height 12)
             (min-width 160) (min-height 3) max-width max-height workspace
             (visible t) (movable t) (resizable t))
  "Open window ID in DESKTOP and return its public state plist.
VIEW is an ETAF View created by `etaf-view' or nil for a text placeholder.
Geometry and size limits are logical desktop units; callers retain VIEW.
WORKSPACE defaults to the active workspace."
  (let ((desktop (etaf-desktop--controller desktop)))
    (etaf-desktop--number x "x" 0)
    (etaf-desktop--number y "y" 0)
    (etaf-desktop--number width "width" min-width)
    (etaf-desktop--number height "height" min-height)
    (etaf-desktop--number min-width "min-width" 1)
    (etaf-desktop--number min-height "min-height" 1)
    (when max-width (etaf-desktop--number max-width "max-width" min-width))
    (when max-height (etaf-desktop--number max-height "max-height" min-height))
    (etaf-desktop--update
     desktop
     (lambda (state)
       (when (etaf-desktop--window-for state id)
         (etaf-desktop--fail "Desktop window already exists: %S" id))
       (let ((workspace (or workspace (etaf-desktop--state-active-workspace state))))
         (etaf-desktop--assert-workspace state workspace)
         (let ((window
                (etaf-desktop--window-create
                 :id id :title title :view view :x-source x :y-source y
                 :width-source width :height-source height
                 :min-width min-width :min-height min-height :max-width max-width
                 :max-height max-height :visible-source visible
                 :minimized-source nil :maximized-source nil :workspace-source workspace
                 :normal-geometry (list x y width height)
                 :z-index-source (etaf-desktop--state-next-z state)
                 :movable movable :resizable resizable)))
           (push window (etaf-desktop--state-windows state))
           (setf (etaf-desktop--state-next-z state)
                 (1+ (etaf-desktop--state-next-z state)))
           (etaf-desktop--raise state window)
           (etaf-desktop--window-plist window)))))))

(defun etaf-desktop--highest-visible-window (state workspace)
  "Return the highest visible, non-minimized window in WORKSPACE."
  (car
   (sort
    (cl-remove-if-not
     (lambda (candidate)
       (and (equal workspace (etaf-desktop--window-workspace candidate))
            (etaf-desktop--window-visible candidate)
            (not (etaf-desktop--window-minimized candidate))))
     (copy-sequence (etaf-desktop--state-windows state)))
    (lambda (left right)
      (> (etaf-desktop--window-z-index left)
         (etaf-desktop--window-z-index right))))))

(defun etaf-desktop-close-window (desktop id)
  "Close window ID in DESKTOP and return non-nil when it existed."
  (let* ((desktop (etaf-desktop--controller desktop))
         (was-active (equal id (etaf-desktop-active-window desktop)))
         (result
          (etaf-desktop--update
           desktop
           (lambda (state)
             (let ((window (etaf-desktop--window-for state id)))
               (when window
                 (let ((workspace (etaf-desktop--window-workspace window))
                       (active-p
                        (equal id (etaf-desktop--state-active-window state))))
                   (setf (etaf-desktop--state-windows state)
                         (delq window (etaf-desktop--state-windows state)))
                   (when active-p
                     (let ((replacement
                            (etaf-desktop--highest-visible-window state workspace)))
                       (setf (etaf-desktop--state-active-window state)
                             (and replacement
                                  (etaf-desktop--window-id replacement)))))
                   t)))))))
    (when result
      (etaf-desktop--notify-window-event desktop id 'closed)
      (when was-active
        (if-let* ((replacement-id (etaf-desktop-active-window desktop)))
            (etaf-desktop--notify-window-event desktop replacement-id 'focused)
          (etaf-desktop--notify-window-event desktop nil 'focus-cleared))))
    result))

(defun etaf-desktop-focus-window (desktop id)
  "Focus and raise window ID, switching to its workspace."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id))
         (switching (and window
                         (not (etaf-desktop--active-workspace-window-p
                               state window))))
         (result
          (if (and window (etaf-desktop--retained-focus-p state window))
              (prog1 (etaf-call-with-batch
                      (lambda ()
                        (prog1 (funcall (etaf-desktop--window-focus-writer window))
                          (when switching
                            (etaf-desktop--sync-layout-label desktop)))))
                (when switching
                  (etaf-desktop-layout-refresh desktop)))
            (etaf-desktop--update
             desktop
             (lambda (state)
               (let ((window (etaf-desktop--window-for state id)))
                 (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
                 (setf (etaf-desktop--window-minimized window) nil
                       (etaf-desktop--window-visible window) t)
                 (etaf-desktop--raise state window)
                 id))))))
    (etaf-desktop--notify-window-event desktop id 'focused)
    result))

(defun etaf-desktop-move-window (desktop id x y)
  "Move window ID to X and Y, returning its public state plist."
  (unless (integerp x)
    (etaf-desktop--fail "x must be an integer, got %S" x))
  (unless (integerp y)
    (etaf-desktop--fail "y must be an integer, got %S" y))
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id)))
    (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
    (cond
     ((etaf-desktop--tiled-window-p desktop window)
      (etaf-desktop--focus-tiled-window desktop state window))
     ((etaf-desktop--floating-window-p desktop state window)
      (pcase-let ((`(,x . ,y) (etaf-desktop--reachable-position
                               desktop x y (etaf-desktop--window-width window))))
        (etaf-desktop--write-geometry
         window x y (etaf-desktop--window-width window)
         (etaf-desktop--window-height window))))
     (t
      (etaf-desktop--update
       desktop
       (lambda (state)
         (let ((window (etaf-desktop--window-for state id)))
           (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
           (when (etaf-desktop--window-maximized window)
             (etaf-desktop--restore-normal-geometry window))
           (pcase-let ((`(,fit-x . ,fit-y)
                        (etaf-desktop--reachable-position
                         desktop x y (etaf-desktop--window-width window))))
             (setq x fit-x y fit-y))
           (setf (etaf-desktop--window-x window) x
                 (etaf-desktop--window-y window) y
                 (etaf-desktop--window-normal-geometry window)
                 (list x y (etaf-desktop--window-width window)
                       (etaf-desktop--window-height window)))
           (etaf-desktop--raise state window)
           (etaf-desktop--window-plist window))))))))

(defun etaf-desktop--set-window-geometry (desktop id x y width height)
  "Commit one atomic geometry update for window ID.
X, Y, WIDTH and HEIGHT are logical desktop units."
  (when (< y 0)
    (setq height (+ height y)
          y 0))
  (unless (integerp x)
    (etaf-desktop--fail "x must be an integer, got %S" x))
  (etaf-desktop--number y "y" 0)
  (etaf-desktop--number width "width" 1)
  (etaf-desktop--number height "height" 1)
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id)))
    (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
    (unless (etaf-desktop--window-resizable window)
      (etaf-desktop--fail "Desktop window is not resizable: %S" id))
    (cond
     ((and (= x (etaf-desktop--window-x window))
           (= y (etaf-desktop--window-y window))
           (= width (etaf-desktop--window-width window))
           (= height (etaf-desktop--window-height window)))
      (etaf-desktop--window-plist window))
     ((etaf-desktop--tiled-window-p desktop window)
      (etaf-desktop--focus-tiled-window desktop state window))
     ((etaf-desktop--floating-window-p desktop state window)
      (etaf-desktop--write-geometry
       window x y
       (etaf-desktop--clamp width (etaf-desktop--window-min-width window)
                            (etaf-desktop--window-max-width window))
       (etaf-desktop--clamp height (etaf-desktop--window-min-height window)
                            (etaf-desktop--window-max-height window))))
     (t
      (etaf-desktop--update
       desktop
       (lambda (state)
         (let ((window (etaf-desktop--window-for state id)))
           (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
           (unless (etaf-desktop--window-resizable window)
             (etaf-desktop--fail "Desktop window is not resizable: %S" id))
           (when (etaf-desktop--window-maximized window)
             (setf (etaf-desktop--window-maximized window) nil))
           (setq width (etaf-desktop--clamp width
                                            (etaf-desktop--window-min-width window)
                                            (etaf-desktop--window-max-width window))
                 height (etaf-desktop--clamp height
                                             (etaf-desktop--window-min-height window)
                                             (etaf-desktop--window-max-height window)))
           (setf (etaf-desktop--window-x window) x
                 (etaf-desktop--window-y window) y
                 (etaf-desktop--window-width window) width
                 (etaf-desktop--window-height window) height
                 (etaf-desktop--window-normal-geometry window)
                 (list x y width height))
           (etaf-desktop--raise state window)
           (etaf-desktop--window-plist window))))))))

(defun etaf-desktop-resize-window (desktop id width height)
  "Resize window ID to WIDTH and HEIGHT, respecting its size limits."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id)))
    (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
    (unless (etaf-desktop--window-resizable window)
      (etaf-desktop--fail "Desktop window is not resizable: %S" id))
    (cond
     ((etaf-desktop--tiled-window-p desktop window)
      (etaf-desktop--focus-tiled-window desktop state window))
     ((etaf-desktop--floating-window-p desktop state window)
      (etaf-desktop--write-geometry
       window (etaf-desktop--window-x window)
       (etaf-desktop--window-y window)
       (etaf-desktop--clamp width (etaf-desktop--window-min-width window)
                            (etaf-desktop--window-max-width window))
       (etaf-desktop--clamp height (etaf-desktop--window-min-height window)
                            (etaf-desktop--window-max-height window))))
     (t
      (etaf-desktop--update
       desktop
       (lambda (state)
         (let ((window (etaf-desktop--window-for state id)))
           (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
           (unless (etaf-desktop--window-resizable window)
             (etaf-desktop--fail "Desktop window is not resizable: %S" id))
           (when (etaf-desktop--window-maximized window)
             (etaf-desktop--restore-normal-geometry window))
           (setf width (etaf-desktop--clamp width (etaf-desktop--window-min-width window)
                                            (etaf-desktop--window-max-width window))
                 height (etaf-desktop--clamp height (etaf-desktop--window-min-height window)
                                             (etaf-desktop--window-max-height window))
                 (etaf-desktop--window-width window) width
                 (etaf-desktop--window-height window) height
                 (etaf-desktop--window-normal-geometry window)
                 (list (etaf-desktop--window-x window) (etaf-desktop--window-y window)
                       width height))
           (etaf-desktop--raise state window)
           (etaf-desktop--window-plist window))))))))

(defun etaf-desktop--maximize-window (desktop state window)
  "Maximize retained or detached WINDOW of STATE onto DESKTOP's canvas."
  (unless (etaf-desktop--window-maximized window)
    (apply #'etaf-desktop--store-normal-geometry window
           (etaf-desktop--geometry window)))
  (setf (etaf-desktop--window-x window) 0
        (etaf-desktop--window-y window) 0
        (etaf-desktop--window-width window)
        (etaf-desktop--canvas-width-value desktop)
        (etaf-desktop--window-height window)
        (etaf-desktop--canvas-height-value desktop)
        (etaf-desktop--window-minimized window) nil
        (etaf-desktop--window-visible window) t
        (etaf-desktop--window-maximized window) t)
  (etaf-desktop--raise state window))

(defun etaf-desktop-maximize-window (desktop id)
  "Maximize window ID to DESKTOP's canvas and remember its geometry."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id)))
    (if (and window (etaf-desktop--active-workspace-window-p state window))
        (etaf-desktop--write-mode
         desktop state window
         (lambda () (etaf-desktop--maximize-window desktop state window)))
      (etaf-desktop--update
       desktop
       (lambda (state)
         (let ((window (etaf-desktop--window-for state id)))
           (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
           (etaf-desktop--maximize-window desktop state window)
           (etaf-desktop--window-plist window)))))))

(defun etaf-desktop--minimize-window (state window)
  "Minimize WINDOW of STATE and pass focus to the highest remaining window."
  (setf (etaf-desktop--window-minimized window) t
        (etaf-desktop--window-visible window) nil)
  (when (equal (etaf-desktop--window-id window)
               (etaf-desktop--state-active-window state))
    (let ((replacement
           (etaf-desktop--highest-visible-window
            state (etaf-desktop--window-workspace window))))
      (setf (etaf-desktop--state-active-window state)
            (and replacement (etaf-desktop--window-id replacement))))))

(defun etaf-desktop-minimize-window (desktop id)
  "Minimize window ID into DESKTOP's taskbar."
  (let* ((desktop (etaf-desktop--controller desktop))
         (was-active (equal id (etaf-desktop-active-window desktop)))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id))
         (result
          (if (and window (etaf-desktop--active-workspace-window-p state window))
              (etaf-desktop--write-mode
               desktop state window
               (lambda () (etaf-desktop--minimize-window state window)))
            (etaf-desktop--update
             desktop
             (lambda (state)
               (let ((window (etaf-desktop--window-for state id)))
                 (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
                 (etaf-desktop--minimize-window state window)
                 (etaf-desktop--window-plist window)))))))
    (etaf-desktop--notify-window-event desktop id 'minimized)
    (when was-active
      (if-let* ((replacement-id (etaf-desktop-active-window desktop)))
          (etaf-desktop--notify-window-event desktop replacement-id 'focused)
        (etaf-desktop--notify-window-event desktop nil 'focus-cleared)))
    result))

(defun etaf-desktop--restore-window (state window)
  "Restore WINDOW of STATE from its minimized or maximized presentation."
  (when (etaf-desktop--window-maximized window)
    (etaf-desktop--restore-normal-geometry window))
  (setf (etaf-desktop--window-maximized window) nil
        (etaf-desktop--window-minimized window) nil
        (etaf-desktop--window-visible window) t)
  (etaf-desktop--raise state window))

(defun etaf-desktop-restore-window (desktop id)
  "Restore minimized or maximized window ID and focus it."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--window-for state id))
         (result
          (if (and window (etaf-desktop--active-workspace-window-p state window))
              (etaf-desktop--write-mode
               desktop state window
               (lambda () (etaf-desktop--restore-window state window)))
            (etaf-desktop--update
             desktop
             (lambda (state)
               (let ((window (etaf-desktop--window-for state id)))
                 (unless window (etaf-desktop--fail "Unknown desktop window: %S" id))
                 (etaf-desktop--restore-window state window)
                 (etaf-desktop--window-plist window)))))))
    (etaf-desktop--notify-window-event desktop id 'restored)
    result))

(defun etaf-desktop-window-maximized-p (desktop id)
  "Return non-nil when window ID is maximized."
  (etaf-desktop--window-maximized
   (or (etaf-desktop--window-for (etaf-desktop--state desktop) id)
       (etaf-desktop--fail "Unknown desktop window: %S" id))))

;; ---------------------------------------------------------------------------
;; Workspaces
;; ---------------------------------------------------------------------------

(defun etaf-desktop-switch-workspace (desktop workspace)
  "Make WORKSPACE the active desktop workspace."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop)))
    (etaf-desktop--assert-workspace state workspace)
    (let ((replacement (etaf-desktop--highest-visible-window state workspace)))
      (etaf-call-with-batch
       (lambda ()
         (setf (etaf-desktop--state-active-workspace state) workspace
               (etaf-desktop--state-active-window state)
               (and replacement (etaf-desktop--window-id replacement)))
         (etaf-set-value (etaf-desktop--controller-layout-label-ref desktop)
                         (etaf-desktop--layout-label desktop workspace)))))
    (etaf-desktop-layout-refresh desktop workspace)
    (if-let* ((active (etaf-desktop-active-window desktop)))
        (etaf-desktop--notify-window-event desktop active 'focused)
      (etaf-desktop--notify-window-event desktop nil 'focus-cleared))
    workspace))

(defun etaf-desktop-add-workspace (desktop workspace)
  "Add WORKSPACE to DESKTOP and return its key."
  (etaf-desktop--update
   desktop
   (lambda (state)
     (when (or (null workspace) (etaf-desktop--workspace-present-p state workspace))
       (etaf-desktop--fail "Workspace already exists or is nil: %S" workspace))
     (setf (etaf-desktop--state-workspaces state)
           (append (etaf-desktop--state-workspaces state) (list workspace)))
     workspace)))

(defun etaf-desktop-remove-workspace (desktop workspace)
  "Remove WORKSPACE, moving its windows to another remaining workspace."
  (let* ((desktop (etaf-desktop--controller desktop))
         (was-active (equal workspace (etaf-desktop-active-workspace desktop)))
         (result
          (etaf-desktop--update
           desktop
           (lambda (state)
             (when (= (length (etaf-desktop--state-workspaces state)) 1)
               (etaf-desktop--fail "Cannot remove the last desktop workspace"))
             (etaf-desktop--assert-workspace state workspace)
             (let ((replacement
                    (car (delete workspace
                                 (copy-sequence
                                  (etaf-desktop--state-workspaces state))))))
               (dolist (window (etaf-desktop--state-windows state))
                 (when (equal (etaf-desktop--window-workspace window) workspace)
                   (setf (etaf-desktop--window-workspace window) replacement)))
               (setf (etaf-desktop--state-workspaces state)
                     (delete workspace (etaf-desktop--state-workspaces state)))
               (when (equal workspace (etaf-desktop--state-active-workspace state))
                 (let ((replacement-window
                        (etaf-desktop--highest-visible-window state replacement)))
                   (setf (etaf-desktop--state-active-workspace state) replacement
                         (etaf-desktop--state-active-window state)
                         (and replacement-window
                              (etaf-desktop--window-id replacement-window)))))
               replacement)))))
    (when was-active
      (if-let* ((replacement-id (etaf-desktop-active-window desktop)))
          (etaf-desktop--notify-window-event desktop replacement-id 'focused)
        (etaf-desktop--notify-window-event desktop nil 'focus-cleared)))
    result))

;; ---------------------------------------------------------------------------
;; Emacs Window Canvas Fitting
;; ---------------------------------------------------------------------------

(defvar-local etaf-desktop--buffer-desktops nil
  "Desktops whose shells are mounted in the current buffer.")

(defvar etaf-desktop--fit-pending nil
  "Desktops whose displaying Emacs window changed size, deduplicated by EQ.")

(defvar etaf-desktop--fit-timer nil
  "The single owned task scheduled to refit pending desktops.")

(defun etaf-desktop--attach-window-fit (desktop buffer)
  "Let BUFFER's Emacs window size changes refit DESKTOP's canvas."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq etaf-desktop--buffer-desktops
            (cons desktop (delq desktop etaf-desktop--buffer-desktops))))))

(defun etaf-desktop--detach-window-fit (desktop buffer)
  "Stop refitting DESKTOP from BUFFER's Emacs window size changes."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq etaf-desktop--buffer-desktops
            (delq desktop etaf-desktop--buffer-desktops))))
  (setq etaf-desktop--fit-pending (delq desktop etaf-desktop--fit-pending)))

(defun etaf-desktop--display-window (desktop)
  "Return the live Emacs window displaying DESKTOP's mounted buffer, or nil."
  (when-let* ((buffer (etaf-desktop--controller-buffer desktop))
              ((buffer-live-p buffer)))
    (get-buffer-window buffer t)))

(defun etaf-desktop--fit-floating-window (desktop window width height)
  "Keep floating WINDOW of DESKTOP reachable on a WIDTH by HEIGHT canvas."
  (let* ((new-width (etaf-desktop--clamp
                     (min (etaf-desktop--window-width window) width)
                     (etaf-desktop--window-min-width window)
                     (etaf-desktop--window-max-width window)))
         (new-height (etaf-desktop--clamp
                      (min (etaf-desktop--window-height window) height)
                      (etaf-desktop--window-min-height window)
                      (etaf-desktop--window-max-height window)))
         (position (etaf-desktop--reachable-position
                    desktop (etaf-desktop--window-x window)
                    (etaf-desktop--window-y window) new-width))
         (new-x (car position))
         (new-y (cdr position)))
    (unless (equal (list new-x new-y new-width new-height)
                   (etaf-desktop--geometry window))
      (etaf-desktop--place-window window new-x new-y new-width new-height))))

(defun etaf-desktop--apply-canvas (desktop width height)
  "Resize DESKTOP's canvas to WIDTH pixels by HEIGHT rows and reflow it.
Return the applied `(WIDTH . HEIGHT)', or nil when it already holds that size."
  (let* ((desktop (etaf-desktop--controller desktop))
         (ref (etaf-desktop--controller-canvas-size-ref desktop))
         (size (cons width height)))
    (when (and ref (not (equal size (etaf-value ref))))
      (let ((state (etaf-desktop--state desktop)))
        (etaf-call-with-batch
         (lambda ()
           (etaf-set-value ref size)
           (let ((width (etaf-desktop--canvas-width-value desktop))
                 (height (etaf-desktop--canvas-height-value desktop)))
             (dolist (window (etaf-desktop--state-windows state))
               (cond
                ((etaf-desktop--window-maximized window)
                 (setf (etaf-desktop--window-x window) 0
                       (etaf-desktop--window-y window) 0
                       (etaf-desktop--window-width window) width
                       (etaf-desktop--window-height window) height))
                ((not (etaf-desktop--tiled-window-p desktop window))
                 (etaf-desktop--fit-floating-window
                  desktop window width height)))))
           (dolist (workspace (etaf-desktop--state-workspaces state))
             (etaf-desktop-layout-refresh desktop workspace)))))
      size)))

(defun etaf-desktop-fit-canvas (desktop &optional window)
  "Fit DESKTOP's default canvas to the Emacs WINDOW displaying it."
  (let* ((desktop (etaf-desktop--controller desktop))
         (window (or window (etaf-desktop--display-window desktop))))
    (when (and (window-live-p window)
               (memq (etaf-desktop--controller-fit desktop) '(nil window))
               (not (and (etaf-desktop--controller-canvas-width desktop)
                         (etaf-desktop--controller-canvas-height desktop))))
      (let ((size (etaf-desktop--window-canvas-size window)))
        (etaf-desktop--apply-canvas desktop (car size) (cdr size))))))

(defun etaf-desktop--transient-space-borrowed-p (desktop window)
  "Whether WINDOW is shorter because transient UI borrows its lines."
  (let* ((ref (etaf-desktop--controller-canvas-size-ref desktop))
         (canvas (and ref (etaf-value ref))))
    (and canvas
         (etaf-transient-space-borrowed-p window (+ 2 (cdr canvas))))))

(defun etaf-desktop--fit-pending-desktops ()
  "Refit every desktop whose Emacs window changed size since the last task."
  (let ((desktops (nreverse etaf-desktop--fit-pending))
        first-error)
    (setq etaf-desktop--fit-pending nil
          etaf-desktop--fit-timer nil)
    (dolist (desktop desktops)
      (let ((window (etaf-desktop--display-window desktop)))
        (when (and window
                   (not (etaf-desktop--transient-space-borrowed-p desktop window)))
          (condition-case failure
              (etaf-desktop-fit-canvas desktop)
            (error (unless first-error (setq first-error failure)))))))
    (when first-error (signal (car first-error) (cdr first-error)))))

(defun etaf-desktop--window-size-change (frame)
  "Record desktops displayed in FRAME for a refit after this redisplay hook."
  (when (frame-live-p frame)
    (dolist (window (window-list frame 'no-minibuf))
      (dolist (desktop (buffer-local-value 'etaf-desktop--buffer-desktops
                                           (window-buffer window)))
        (when (and (etaf-desktop--controller-p desktop)
                   (memq (etaf-desktop--controller-fit desktop) '(nil window))
                   (not (memq desktop etaf-desktop--fit-pending)))
          (push desktop etaf-desktop--fit-pending))))
    (when (and etaf-desktop--fit-pending (null etaf-desktop--fit-timer))
      (setq etaf-desktop--fit-timer
            (run-at-time 0 nil #'etaf-desktop--fit-pending-desktops)))))

(add-hook 'window-size-change-functions #'etaf-desktop--window-size-change)

(provide 'etaf-desktop-windows)
;;; etaf-desktop-windows.el ends here
