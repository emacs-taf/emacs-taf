;;; etaf-desktop-state.el --- Core desktop controller, state and geometry model -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Foundation state layer for `etaf-desktop': window/state/controller structs,
;; retained reactive field cells, canvas measurement, settings validation,
;; publication batching, and extension hooks registered by layout/app layers.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-desktop-theme)

(define-error 'etaf-desktop-error "Invalid ETAF Desktop operation")

;; Extension hooks installed by higher layers (`etaf-desktop-layout' and
;; `etaf-desktop-apps') to keep the module dependency graph strictly acyclic.
(defvar etaf-desktop--layout-refresh-fn nil
  "Optional callback (DESKTOP &optional WORKSPACE) refreshing layout policy.")

(defvar etaf-desktop--layout-tiled-p-fn nil
  "Optional predicate (DESKTOP WINDOW) returning non-nil when WINDOW is tiled.")

(defvar etaf-desktop--layout-mode-fn nil
  "Optional query (DESKTOP &optional WORKSPACE) returning layout mode symbol.")

(defvar etaf-desktop--layout-set-mode-fn nil
  "Optional callback (DESKTOP MODE &optional WORKSPACE) applying layout mode.")

(defvar etaf-desktop--window-event-fn nil
  "Optional callback (DESKTOP ID EVENT) notifying the application registry.")

(defvar etaf-desktop--close-instances-fn nil
  "Optional callback (DESKTOP &optional REASON) closing all app instances.")

(cl-defstruct (etaf-desktop--window
               (:constructor etaf-desktop--window-create))
  id title view x-source y-source width-source height-source
  min-width min-height max-width max-height
  visible-source minimized-source maximized-source mode-source taskbar-state-source
  shown-source workspace-source normal-geometry z-index-source movable resizable
  geometry-input geometry-writer focus-writer)

(cl-defstruct (etaf-desktop--state
               (:constructor etaf-desktop--state-create))
  windows workspaces active-workspace-source active-window-source next-z)

(defmacro etaf-desktop--define-state-field (record field &optional unit)
  "Define FIELD access on RECORD with one authoritative reactive cell.
Detached mutation candidates store scalars; retained records store refs.
UNIT describes the canonical value supplied directly to UI geometry props."
  (let* ((reader (intern (format "etaf-desktop--%s-%s" record field)))
         (writer (intern (format "etaf-desktop--set-%s-%s" record field)))
         (source (intern (format "etaf-desktop--%s-%s-source" record field)))
         (retain (intern (format "etaf-desktop--retain-%s-%s" record field)))
         (read-ref (if unit '(cadr (etaf-value source)) '(etaf-value source)))
         (write-ref
          (if unit
              `(let ((current (etaf-value source)))
                 (etaf-set-value source
                                 (if (equal (cadr current) value)
                                     current
                                   (list ',unit value))))
            '(etaf-set-value source value)))
         (init-val (if unit `(list ',unit value) 'value)))
    `(progn
       (defun ,reader (record)
         ,(format "Read %s from RECORD without exposing its reactive cell." field)
         (let ((source (,source record)))
           (if (etaf-ref-p source) ,read-ref source)))
       (defun ,writer (record value)
         ,(format "Write %s VALUE to RECORD's scalar or retained cell." field)
         (let ((source (,source record)))
           (if (etaf-ref-p source)
               ,write-ref
             (setf (,source record) value)))
         value)
       (gv-define-simple-setter ,reader ,writer)
       (defun ,retain (record previous)
         ,(format "Retain %s's authoritative source in RECORD from PREVIOUS." field)
         (let* ((value (,reader record))
                (source (and previous (,source previous))))
           (if (etaf-ref-p source)
               (progn
                 (setf (,source record) source)
                 (,writer record value))
             (setf (,source record)
                   (etaf-ref ,init-val :test #'equal))))))))

(etaf-desktop--define-state-field window x px)
(etaf-desktop--define-state-field window y lh)
(etaf-desktop--define-state-field window width px)
(etaf-desktop--define-state-field window height lh)
(etaf-desktop--define-state-field window z-index)
(etaf-desktop--define-state-field window visible)
(etaf-desktop--define-state-field window minimized)
(etaf-desktop--define-state-field window maximized)
(etaf-desktop--define-state-field window workspace)
(etaf-desktop--define-state-field state active-window)
(etaf-desktop--define-state-field state active-workspace)

(defun etaf-desktop--retain-window-mode (window previous)
  "Retain WINDOW's derived mode and taskbar sources, reusing PREVIOUS's.
The computeds read the retained minimized and maximized cells, so the UI
shell and taskbar receive stable reactive inputs for the window's lifetime."
  (let ((minimized (etaf-desktop--window-minimized-source window))
        (maximized (etaf-desktop--window-maximized-source window)))
    (setf (etaf-desktop--window-mode-source window)
          (or (and previous (etaf-desktop--window-mode-source previous))
              (etaf-computed
               (lambda ()
                 (cond ((etaf-value minimized) 'minimized)
                       ((etaf-value maximized) 'maximized)
                       (t 'normal)))))
          (etaf-desktop--window-taskbar-state-source window)
          (or (and previous (etaf-desktop--window-taskbar-state-source previous))
              (etaf-computed
               (lambda () (and (etaf-value minimized) 'minimized)))))))

(defun etaf-desktop--retain-window-shown (state window previous)
  "Retain WINDOW's presentation source in STATE, reusing PREVIOUS's.
The computed reads the retained visible, workspace and active-workspace
cells, so a workspace switch hides and reveals windows through bound
visibility instead of remounting them."
  (let ((visible (etaf-desktop--window-visible-source window))
        (workspace (etaf-desktop--window-workspace-source window))
        (active (etaf-desktop--state-active-workspace-source state)))
    (setf (etaf-desktop--window-shown-source window)
          (or (and previous (etaf-desktop--window-shown-source previous))
              (etaf-computed
               (lambda ()
                 (and (etaf-value visible)
                      (equal (etaf-value workspace) (etaf-value active)))))))))

(defun etaf-desktop--taskbar-state-source (members)
  "Return the reactive taskbar state for window MEMBERS of one item.
A single window reuses its retained source; an application group derives a
minimized state only when every member window is minimized."
  (if (cdr members)
      (let ((sources (mapcar #'etaf-desktop--window-minimized-source members)))
        (etaf-computed
         (lambda () (and (cl-every #'etaf-value sources) 'minimized))))
    (etaf-desktop--window-taskbar-state-source (car members))))

(defvar etaf-desktop--next-token 0
  "Last desktop token handed out.
Window IDs carry it so two desktops that embed each other keep distinct ETAF
Host references.")

(cl-defstruct (etaf-desktop--controller
               (:constructor etaf-desktop--controller-create))
  name token fit canvas-width canvas-height canvas-size-ref state-ref fit-timer
  buffer runtime
  launcher-ref switcher-ref settings-ref settings-open-ref layout-label-ref
  theme-mode-ref close-request-ref owns-runtime-p owns-buffer-p divider-drag-origin)

(defun etaf-desktop--fail (format-string &rest arguments)
  "Signal `etaf-desktop-error' with FORMAT-STRING and ARGUMENTS."
  (signal 'etaf-desktop-error (list (apply #'format format-string arguments))))

(defun etaf-desktop--controller (desktop)
  "Validate and return DESKTOP."
  (unless (etaf-desktop--controller-p desktop)
    (etaf-desktop--fail "Expected an ETAF desktop, got %S" desktop))
  desktop)

(defun etaf-desktop--ref (desktop name)
  "Return the runtime Host reference NAME in DESKTOP's namespace.
A desktop embedded in another desktop's window shares that ETAF Runtime, so
component-owned references carry the desktop token; a bare name would let the
inner level shadow the outer one."
  (intern (concat (etaf-desktop--controller-token
                   (etaf-desktop--controller desktop))
                  "-" name)))

(defun etaf-desktop--state (desktop)
  "Return DESKTOP's current state."
  (etaf-value (etaf-desktop--controller-state-ref desktop)))

;; ---------------------------------------------------------------------------
;; Settings State & Validation
;; ---------------------------------------------------------------------------

(defun etaf-desktop--default-settings ()
  "Return the detached default settings for a new Desktop controller."
  (list :theme 'system
        :accent-color nil
        :layout-mode 'floating
        :tile-outer-gap 1
        :tile-inner-gap 1
        :title-font-size nil
        :content-font-size nil
        :font-family nil
        :drag-lock-modifier 'shift
        :resize-enabled t
        :confirm-close nil
        :taskbar-grouping 'window
        :keybindings
        (list :focus-next "n"
              :focus-previous "p"
              :launcher "a"
              :switcher "w"
              :settings "o"
              :toggle-layout "l"
              :split-window "s"
              :swap-window "x"
              :maximize-window "m"
              :restore-window "r"
              :minimize-window "i"
              :close-window "q")))

(defun etaf-desktop--settings (desktop)
  "Return DESKTOP's current settings plist."
  (copy-tree
   (etaf-value (etaf-desktop--controller-settings-ref
                (etaf-desktop--controller desktop)))))

(defun etaf-desktop-settings (desktop)
  "Return a detached settings plist for DESKTOP.

Settings are caller-visible configuration, not a second geometry store.  Use
`etaf-desktop-set-setting' or `etaf-desktop-reset-settings' to change them."
  (etaf-desktop--settings desktop))

(defun etaf-desktop-settings-open-p (desktop)
  "Return non-nil when DESKTOP's settings dialog is open."
  (etaf-value (etaf-desktop--controller-settings-open-ref
               (etaf-desktop--controller desktop))))

(defun etaf-desktop-toggle-settings (desktop &optional open)
  "Set DESKTOP's settings dialog to OPEN, or toggle it when OPEN is nil."
  (let* ((desktop (etaf-desktop--controller desktop))
         (ref (etaf-desktop--controller-settings-open-ref desktop))
         (value (if (null open) (not (etaf-value ref)) open)))
    (etaf-set-value ref value)
    value))

(defun etaf-desktop-close-settings (desktop)
  "Close DESKTOP's settings dialog and return nil."
  (etaf-set-value
   (etaf-desktop--controller-settings-open-ref
    (etaf-desktop--controller desktop))
   nil)
  nil)

(defun etaf-desktop--type-ratio (value)
  "Convert a Desktop font-size setting to the ratio `etaf-ui-window' takes.

A Desktop setting is an Emacs face height in tenths of a point, 8 to 32, which
is what a user reads and what `face-attribute' reports.  `etaf-ui-window' takes
a ratio of the body size, where 1 is body text and 0.3 to 4 is the accepted
range, so the shell never needs to know the frame's metric."
  (and value (/ value 10.0)))

(defun etaf-desktop--valid-key-p (binding)
  "Return non-nil when BINDING is a usable shortcut key or key sequence.
A sequence may not start with a printing key, which is a single-key command."
  (when (and (stringp binding) (not (string-empty-p binding)))
    (let ((events (condition-case _err (kbd binding) (error nil))))
      (and (> (length events) 0)
           (or (= (length events) 1)
               (not (and (characterp (aref events 0))
                         (<= ?\s (aref events 0) ?~))))))))

(defun etaf-desktop--valid-setting-p (key value)
  "Return non-nil when KEY accepts VALUE as a Desktop setting."
  (pcase key
    (:theme (etaf-desktop--theme-name-p value))
    (:accent-color (or (null value) (etaf-desktop--theme-color-p value)))
    (:layout-mode (memq value '(floating tiling master-stack monocle)))
    (:tile-outer-gap (and (integerp value) (<= 0 value 4)))
    (:tile-inner-gap (and (integerp value) (<= 1 value 4)))
    ((or :title-font-size :content-font-size)
     (or (null value) (and (numberp value) (>= value 8) (<= value 32))))
    (:font-family (or (null value) (stringp value)))
    (:drag-lock-modifier (memq value '(nil shift control meta super hyper)))
    (:resize-enabled (booleanp value))
    (:confirm-close (booleanp value))
    (:taskbar-grouping (memq value '(window application)))
    (:keybindings
     (and (listp value)
          (cl-loop for (name binding) on value by #'cddr
                   always (and (keywordp name) (stringp binding)
                               (etaf-desktop--valid-key-p binding)))
          (let ((keys (cl-loop for (_name binding) on value by #'cddr
                               collect (kbd binding))))
            (cl-loop for key in keys
                     never (cl-some (lambda (other)
                                      (and (< (length key) (length other))
                                           (equal key (substring other 0 (length key)))))
                                    keys)))))
    (_ nil)))

(defun etaf-desktop-set-setting (desktop key value)
  "Set DESKTOP setting KEY to VALUE and return its detached settings.

Layout mode and tile spacing changes apply to the active workspace
immediately; other settings project through the next retained shell
publication.  Title and content font sizes are nil to inherit the Emacs font,
or numbers from 8 through 32 in CSS reference pixels (not points)."
  (let ((desktop (etaf-desktop--controller desktop)))
    (unless (and (keywordp key) (etaf-desktop--valid-setting-p key value))
      (etaf-desktop--fail "Invalid Desktop setting %S=%S" key value))
    (let ((settings (etaf-desktop--settings desktop)))
      (setq settings (plist-put settings key (copy-tree value)))
      (etaf-set-value (etaf-desktop--controller-settings-ref desktop) settings)
      (when (eq key :theme)
        (etaf-set-value (etaf-desktop--controller-theme-mode-ref desktop) value))
      (when (and (eq key :layout-mode) etaf-desktop--layout-set-mode-fn)
        (funcall etaf-desktop--layout-set-mode-fn
                 desktop value (etaf-desktop-active-workspace desktop)))
      (when (and (memq key '(:tile-outer-gap :tile-inner-gap))
                 etaf-desktop--layout-refresh-fn)
        (funcall etaf-desktop--layout-refresh-fn desktop))
      (etaf-desktop-settings desktop))))

(defun etaf-desktop-reset-settings (desktop)
  "Restore DESKTOP's default settings and return them."
  (let ((desktop (etaf-desktop--controller desktop)))
    (etaf-set-value (etaf-desktop--controller-settings-ref desktop)
                    (etaf-desktop--default-settings))
    (when etaf-desktop--layout-set-mode-fn
      (funcall etaf-desktop--layout-set-mode-fn
               desktop 'floating (etaf-desktop-active-workspace desktop)))
    (etaf-desktop-settings desktop)))

(defun etaf-desktop--set-keybinding (desktop key value)
  "Set one keybinding KEY in DESKTOP settings to VALUE."
  (unless (and (keywordp key) (stringp value) (not (string-empty-p value)))
    (etaf-desktop--fail "Invalid Desktop keybinding %S=%S" key value))
  (let ((bindings (copy-tree
                   (plist-get (etaf-desktop--settings desktop) :keybindings))))
    (setq bindings (plist-put bindings key value))
    (etaf-desktop-set-setting desktop :keybindings bindings)))

;; ---------------------------------------------------------------------------
;; Display Metrics & Canvas Measurement
;; ---------------------------------------------------------------------------

(defun etaf-desktop--mounted-runtime (&optional runtime)
  "Return RUNTIME (or current/buffer runtime) when mounted, else nil."
  (let ((rt (or runtime
                (etaf-current-runtime)
                (etaf-runtime-for-buffer (current-buffer)))))
    (and rt (etaf-runtime-mounted-p rt) rt)))

(defun etaf-desktop--display-metric (key &optional runtime)
  "Return display metric KEY from mounted RUNTIME, or nil when unmounted."
  (when-let* ((rt (etaf-desktop--mounted-runtime runtime)))
    (plist-get (etaf-display-metrics rt) key)))

(defun etaf-desktop--lifecycle-buffer (desktop)
  "Return the buffer owned by DESKTOP's current lifecycle Runtime."
  (or (when-let* ((runtime (etaf-current-runtime)))
        (etaf-runtime-buffer runtime))
      (etaf-desktop--controller-buffer desktop)
      (current-buffer)))

(defvar etaf-desktop--mount-window nil
  "Window mounting the current desktop while its first View renders.")

(defun etaf-desktop--canvas-window (desktop)
  "Return the live Emacs window displaying DESKTOP, when available."
  (or (and (buffer-live-p (etaf-desktop--controller-buffer desktop))
           (get-buffer-window (etaf-desktop--controller-buffer desktop) t))
      (get-buffer-window (current-buffer) t)
      (and (window-live-p etaf-desktop--mount-window) etaf-desktop--mount-window)
      (selected-window)))

(defun etaf-desktop--runtime-viewport (desktop)
  "Return DESKTOP's mounted Runtime viewport (WIDTH . HEIGHT), or nil."
  (when-let* ((buffer (etaf-desktop--controller-buffer desktop))
              ((buffer-live-p buffer))
              (runtime (etaf-runtime-for-buffer buffer))
              ((etaf-runtime-mounted-p runtime))
              (viewport (etaf-runtime-viewport runtime))
              ((numberp (car viewport)))
              ((numberp (cdr viewport))))
    viewport))

(defun etaf-desktop--fitted-canvas-size (desktop)
  "Return DESKTOP's retained window-fitted `(WIDTH . HEIGHT)', or nil."
  (when-let* ((ref (etaf-desktop--controller-canvas-size-ref desktop)))
    (etaf-value ref)))

(defun etaf-desktop--canvas-box-width (desktop)
  "Return the shell/canvas width value for DESKTOP's mounted surface."
  (cond
   ((etaf-desktop--controller-canvas-width desktop)
    (list 'px (etaf-desktop--controller-canvas-width desktop)))
   ((or (etaf-desktop--fitted-canvas-size desktop)
        (let ((viewport (etaf-desktop--runtime-viewport desktop)))
          (and viewport (> (car viewport) 0))))
    'stretch)
   (t (list 'px (etaf-desktop--canvas-width-value desktop)))))

(defun etaf-desktop--window-canvas-size (window)
  "Return the (WIDTH . HEIGHT) an unconfigured desktop filling WINDOW uses."
  (let* ((runtime (and (window-live-p window)
                       (etaf-runtime-for-buffer (window-buffer window))))
         (mounted (and runtime (etaf-runtime-mounted-p runtime) runtime))
         (char-width
          (max 1 (or (and mounted (etaf-desktop--display-metric :char-width mounted))
                     (frame-char-width (window-frame window)))))
         (render-width (and mounted (car (etaf-runtime-viewport mounted))))
         (width (or (and (integerp render-width) (> render-width 0)
                         render-width)
                    (let ((pixel-width (window-body-width window t)))
                      (if (> pixel-width 10)
                          pixel-width
                        (* (max 1 (window-body-width window)) char-width))))))
    (cons (max char-width width)
          (max 8 (- (window-body-height window) 2)))))

(defun etaf-desktop--canvas-width-value (desktop)
  "Return DESKTOP's effective canvas width in pixels."
  (let ((fitted (etaf-desktop--fitted-canvas-size desktop)))
    (or (etaf-desktop--controller-canvas-width desktop)
        (car fitted)
        (let* ((runtime-viewport (etaf-desktop--runtime-viewport desktop))
               (viewport (and runtime-viewport (> (car runtime-viewport) 0)
                              (car runtime-viewport)))
               (width (or viewport
                          (let ((window (etaf-desktop--canvas-window desktop)))
                            (if (window-live-p window)
                                (car (etaf-desktop--window-canvas-size window))
                              (* 80 (max 1 (frame-char-width))))))) ; frame metric
               (char-width
                (max 1 (or (and-let* ((buffer (etaf-desktop--controller-buffer desktop))
                                      ((buffer-live-p buffer))
                                      (runtime (etaf-runtime-for-buffer buffer)))
                             (etaf-desktop--display-metric :char-width runtime))
                           (frame-char-width)))))
          (max char-width (* char-width (floor (/ width char-width))))))))

(defun etaf-desktop--canvas-height-value (desktop)
  "Return DESKTOP's effective canvas height in text rows."
  (let ((fitted (etaf-desktop--fitted-canvas-size desktop)))
    (or (etaf-desktop--controller-canvas-height desktop)
        (cdr fitted)
        (let ((viewport (etaf-desktop--runtime-viewport desktop)))
          (and viewport (> (cdr viewport) 0)
               (max 8 (- (cdr viewport) 2))))
        (let ((window (etaf-desktop--canvas-window desktop)))
          (if (window-live-p window)
              (cdr (etaf-desktop--window-canvas-size window))
            24)))))

;; ---------------------------------------------------------------------------
;; State Copies, Publication & Window Geometry Primitives
;; ---------------------------------------------------------------------------

(defun etaf-desktop--copy-window (window)
  "Copy WINDOW's application state."
  (etaf-desktop--window-create
   :id (etaf-desktop--window-id window)
   :title (etaf-desktop--window-title window)
   :view (etaf-desktop--window-view window)
   :x-source (etaf-desktop--window-x window)
   :y-source (etaf-desktop--window-y window)
   :width-source (etaf-desktop--window-width window)
   :height-source (etaf-desktop--window-height window)
   :min-width (etaf-desktop--window-min-width window)
   :min-height (etaf-desktop--window-min-height window)
   :max-width (etaf-desktop--window-max-width window)
   :max-height (etaf-desktop--window-max-height window)
   :visible-source (etaf-desktop--window-visible window)
   :minimized-source (etaf-desktop--window-minimized window)
   :maximized-source (etaf-desktop--window-maximized window)
   :workspace-source (etaf-desktop--window-workspace window)
   :normal-geometry (copy-sequence (etaf-desktop--window-normal-geometry window))
   :z-index-source (etaf-desktop--window-z-index window)
   :movable (etaf-desktop--window-movable window)
   :resizable (etaf-desktop--window-resizable window)))

(defun etaf-desktop--copy-state (state)
  "Copy STATE without copying caller-owned View values."
  (etaf-desktop--state-create
   :windows (mapcar #'etaf-desktop--copy-window
                    (etaf-desktop--state-windows state))
   :workspaces (copy-sequence (etaf-desktop--state-workspaces state))
   :active-workspace-source (etaf-desktop--state-active-workspace state)
   :active-window-source (etaf-desktop--state-active-window state)
   :next-z (etaf-desktop--state-next-z state)))

(defun etaf-desktop--state-signature (state)
  "Return the mutable Desktop facts used to detect a no-op update."
  (list
   (etaf-desktop--state-workspaces state)
   (etaf-desktop--state-active-workspace state)
   (etaf-desktop--state-active-window state)
   (etaf-desktop--state-next-z state)
   (mapcar
    (lambda (window)
      (list (etaf-desktop--window-id window)
            (etaf-desktop--window-title window)
            (etaf-desktop--window-x window)
            (etaf-desktop--window-y window)
            (etaf-desktop--window-width window)
            (etaf-desktop--window-height window)
            (etaf-desktop--window-min-width window)
            (etaf-desktop--window-min-height window)
            (etaf-desktop--window-max-width window)
            (etaf-desktop--window-max-height window)
            (etaf-desktop--window-visible window)
            (etaf-desktop--window-minimized window)
            (etaf-desktop--window-maximized window)
            (etaf-desktop--window-workspace window)
            (etaf-desktop--window-normal-geometry window)
            (etaf-desktop--window-z-index window)
            (etaf-desktop--window-movable window)
            (etaf-desktop--window-resizable window)))
    (etaf-desktop--state-windows state))))

(defun etaf-desktop--window-for (state id)
  "Return the window named ID in STATE, or nil."
  (cl-find id (etaf-desktop--state-windows state)
           :key #'etaf-desktop--window-id :test #'equal))

(defun etaf-desktop--workspace-present-p (state workspace)
  "Return non-nil when WORKSPACE is present in STATE."
  (member workspace (etaf-desktop--state-workspaces state)))

(defun etaf-desktop--assert-workspace (state workspace)
  "Signal when WORKSPACE is not in STATE."
  (unless (etaf-desktop--workspace-present-p state workspace)
    (etaf-desktop--fail "Unknown desktop workspace: %S" workspace))
  workspace)

(defun etaf-desktop--number (value name minimum)
  "Validate numeric VALUE named NAME and bounded by MINIMUM."
  (unless (and (integerp value) (>= value minimum))
    (etaf-desktop--fail "%s must be an integer >= %d, got %S"
                        name minimum value))
  value)

(defun etaf-desktop--raise (state window)
  "Raise WINDOW in STATE and make it active."
  (unless (and (equal (etaf-desktop--state-active-window state)
                      (etaf-desktop--window-id window))
               (equal (etaf-desktop--state-active-workspace state)
                      (etaf-desktop--window-workspace window))
               (>= (etaf-desktop--window-z-index window)
                   (1- (etaf-desktop--state-next-z state))))
    (setf (etaf-desktop--window-z-index window)
          (etaf-desktop--state-next-z state)
          (etaf-desktop--state-next-z state)
          (1+ (etaf-desktop--state-next-z state))))
  (setf (etaf-desktop--state-active-window state)
        (etaf-desktop--window-id window)
        (etaf-desktop--state-active-workspace state)
        (etaf-desktop--window-workspace window))
  window)

(defun etaf-desktop--prepare-window-writers (state window)
  "Prepare reusable scalar writers for WINDOW in retained STATE."
  (let ((input (vector 0 0 0 0))
        (normal (etaf-desktop--window-normal-geometry window)))
    (setf (etaf-desktop--window-geometry-input window) input
          (etaf-desktop--window-geometry-writer window)
          (lambda ()
            (let ((x (aref input 0)) (y (aref input 1))
                  (width (aref input 2)) (height (aref input 3)))
              (setf (etaf-desktop--window-x window) x
                    (etaf-desktop--window-y window) y
                    (etaf-desktop--window-width window) width
                    (etaf-desktop--window-height window) height)
              (setcar normal x)
              (setcar (cdr normal) y)
              (setcar (cddr normal) width)
              (setcar (cdddr normal) height)
              (etaf-desktop--raise state window)))
          (etaf-desktop--window-focus-writer window)
          (lambda ()
            (etaf-desktop--raise state window)
            (etaf-desktop--window-id window)))))

(defun etaf-desktop--publish (desktop state)
  "Publish a detached structural STATE while retaining live scalar sources."
  (let ((previous (etaf-desktop--state desktop)))
    (etaf-call-with-batch
     (lambda ()
       (etaf-desktop--retain-state-active-workspace state previous)
       (dolist (window (etaf-desktop--state-windows state))
         (let ((old (etaf-desktop--window-for
                     previous (etaf-desktop--window-id window))))
           (etaf-desktop--retain-window-x window old)
           (etaf-desktop--retain-window-y window old)
           (etaf-desktop--retain-window-width window old)
           (etaf-desktop--retain-window-height window old)
           (etaf-desktop--retain-window-z-index window old)
           (etaf-desktop--retain-window-visible window old)
           (etaf-desktop--retain-window-minimized window old)
           (etaf-desktop--retain-window-maximized window old)
           (etaf-desktop--retain-window-workspace window old)
           (etaf-desktop--retain-window-mode window old)
           (etaf-desktop--retain-window-shown state window old)
           (etaf-desktop--prepare-window-writers state window)))
       (etaf-desktop--retain-state-active-window state previous)
       (etaf-set-value (etaf-desktop--controller-state-ref desktop) state)
       (when etaf-desktop--layout-refresh-fn
         (funcall etaf-desktop--layout-refresh-fn desktop)))))
  state)

(defun etaf-desktop--update (desktop function &optional force-publication)
  "Copy DESKTOP state, call FUNCTION with it, and publish the copy.
FORCE-PUBLICATION also commits a layout policy change when geometry is equal."
  (let* ((desktop (etaf-desktop--controller desktop))
         (current (etaf-desktop--state desktop))
         (state (etaf-desktop--copy-state current))
         (result (funcall function state)))
    (when (or force-publication
              (not (equal (etaf-desktop--state-signature current)
                          (etaf-desktop--state-signature state))))
      (etaf-desktop--publish desktop state))
    result))

(defun etaf-desktop--active-workspace-window-p (state window)
  "Return whether WINDOW belongs to STATE's active workspace."
  (equal (etaf-desktop--state-active-workspace state)
         (etaf-desktop--window-workspace window)))

(defun etaf-desktop--tiled-window-p (desktop window)
  "Return whether DESKTOP's layout policy owns WINDOW's rectangle."
  (and etaf-desktop--layout-tiled-p-fn
       (funcall etaf-desktop--layout-tiled-p-fn desktop window)))

(defun etaf-desktop--floating-window-p (desktop state window)
  "Return whether WINDOW permits direct scalar geometry writes in STATE."
  (and (etaf-desktop--active-workspace-window-p state window)
       (not (etaf-desktop--tiled-window-p desktop window))
       (not (etaf-desktop--window-maximized window))))

(defun etaf-desktop--retained-focus-p (_state window)
  "Return whether focusing WINDOW only raises it through retained cells."
  (and (etaf-desktop--window-visible window)
       (not (etaf-desktop--window-minimized window))))

(defun etaf-desktop--store-normal-geometry (window x y width height)
  "Record WINDOW's normal rectangle in place for the retained geometry writer."
  (let ((normal (etaf-desktop--window-normal-geometry window)))
    (setcar normal x)
    (setcar (cdr normal) y)
    (setcar (cddr normal) width)
    (setcar (cdddr normal) height)
    normal))

(defun etaf-desktop--place-window (window x y width height)
  "Write WINDOW's retained rectangle to X Y WIDTH HEIGHT without raising it."
  (setf (etaf-desktop--window-x window) x
        (etaf-desktop--window-y window) y
        (etaf-desktop--window-width window) width
        (etaf-desktop--window-height window) height)
  (etaf-desktop--store-normal-geometry window x y width height))

(defun etaf-desktop--restore-normal-geometry (window)
  "Leave WINDOW's maximized view and restore its normal rectangle."
  (pcase-let ((`(,x ,y ,width ,height)
               (etaf-desktop--window-normal-geometry window)))
    (setf (etaf-desktop--window-maximized window) nil
          (etaf-desktop--window-x window) x
          (etaf-desktop--window-y window) y
          (etaf-desktop--window-width window) width
          (etaf-desktop--window-height window) height)))

(defun etaf-desktop--window-plist (window)
  "Return a detached public state plist for WINDOW."
  (list :id (etaf-desktop--window-id window)
        :title (etaf-desktop--window-title window)
        :x (etaf-desktop--window-x window)
        :y (etaf-desktop--window-y window)
        :width (etaf-desktop--window-width window)
        :height (etaf-desktop--window-height window)
        :min-width (etaf-desktop--window-min-width window)
        :min-height (etaf-desktop--window-min-height window)
        :max-width (etaf-desktop--window-max-width window)
        :max-height (etaf-desktop--window-max-height window)
        :visible (etaf-desktop--window-visible window)
        :minimized (etaf-desktop--window-minimized window)
        :maximized (etaf-desktop--window-maximized window)
        :workspace (etaf-desktop--window-workspace window)
        :z-index (etaf-desktop--window-z-index window)
        :normal-geometry (copy-sequence (etaf-desktop--window-normal-geometry window))
        :movable (etaf-desktop--window-movable window)
        :resizable (etaf-desktop--window-resizable window)))

(defun etaf-desktop--write-mode (desktop state window function)
  "Apply FUNCTION's mode and geometry writes to retained WINDOW in one batch."
  (etaf-call-with-batch function)
  (when etaf-desktop--layout-refresh-fn
    (funcall etaf-desktop--layout-refresh-fn
             desktop (etaf-desktop--state-active-workspace state)))
  (etaf-desktop--window-plist window))

(defun etaf-desktop--write-geometry (window x y width height)
  "Write WINDOW's known geometry and raise it without rebuilding desktop state."
  (let ((input (etaf-desktop--window-geometry-input window)))
    (aset input 0 x)
    (aset input 1 y)
    (aset input 2 width)
    (aset input 3 height)
    (etaf-call-with-batch (etaf-desktop--window-geometry-writer window)))
  (etaf-desktop--window-plist window))

(defun etaf-desktop--notify-window-event (desktop id event)
  "Notify the application registry that window ID experienced EVENT."
  (when etaf-desktop--window-event-fn
    (funcall etaf-desktop--window-event-fn desktop id event)))

(defun etaf-desktop--geometry (window)
  "Return WINDOW's current geometry as `(X Y WIDTH HEIGHT)'."
  (list (etaf-desktop--window-x window)
        (etaf-desktop--window-y window)
        (etaf-desktop--window-width window)
        (etaf-desktop--window-height window)))

(defun etaf-desktop--clamp (value minimum maximum)
  "Clamp VALUE to MINIMUM and optional MAXIMUM."
  (max minimum (if maximum (min maximum value) value)))

(defconst etaf-desktop--window-reach-width 48
  "Pixels of a floating window that must stay inside the canvas horizontally.")

(defun etaf-desktop--reachable-position (desktop x y width)
  "Return `(X . Y)' keeping a WIDTH-wide floating window reachable in DESKTOP."
  (let* ((canvas-width (etaf-desktop--canvas-width-value desktop))
         (canvas-height (etaf-desktop--canvas-height-value desktop))
         (reach (min etaf-desktop--window-reach-width width)))
    (cons (etaf-desktop--clamp x (- reach width) (max (- reach width)
                                                     (- canvas-width reach)))
          (etaf-desktop--clamp y 0 (max 0 (1- canvas-height))))))

(defun etaf-desktop--window-ref (id)
  "Return a stable host ref for window ID."
  (intern (format "etaf-desktop-window-%s" id)))

(defun etaf-desktop--delta (gesture)
  "Return desktop-unit X and Y displacement from GESTURE."
  (let* ((delta (plist-get gesture :delta))
         (window (plist-get gesture :window))
         (line-height
          (when (window-live-p window)
            (max 1 (or (and-let* ((runtime (etaf-runtime-for-buffer
                                            (window-buffer window))))
                         (etaf-desktop--display-metric :line-height runtime))
                       (frame-char-height (window-frame window)))))))
    (cons (round (or (car delta) 0))
          (round (/ (float (or (cdr delta) 0)) (or line-height 1))))))

(defun etaf-desktop--frame-body (text)
  "Return a desktop-owned window body showing TEXT inside the frame margin."
  (etaf-node 'box
             (list :width 'stretch :height 'stretch
                   :padding '((lh 0) (ch 2) (lh 1) (ch 2)))
             (list (etaf-node 'text nil (list text)))))

(defun etaf-desktop--layout-label (desktop workspace)
  "Return the workspace bar label for DESKTOP's WORKSPACE layout mode."
  (pcase (and etaf-desktop--layout-mode-fn
              (funcall etaf-desktop--layout-mode-fn desktop workspace))
    ('tiling "Tiled")
    ('master-stack "Master")
    ('monocle "Monocle")
    (_ "Floating")))

(defun etaf-desktop--sync-layout-label (desktop &optional workspace)
  "Write the active workspace's layout label into DESKTOP's retained cell."
  (let* ((desktop (etaf-desktop--controller desktop))
         (active (etaf-desktop--state-active-workspace
                  (etaf-desktop--state desktop))))
    (when (or (null workspace) (equal workspace active))
      (etaf-set-value (etaf-desktop--controller-layout-label-ref desktop)
                      (etaf-desktop--layout-label desktop active)))))

;; ---------------------------------------------------------------------------
;; Controller Creation & Public Read/Overlay State APIs
;; ---------------------------------------------------------------------------

(cl-defun etaf-desktop-create
    (&key (name "*ETAF Desktop*") canvas-width canvas-height fit
          (workspaces '(main)))
  "Create an application desktop with CANVAS-WIDTH and CANVAS-HEIGHT.
WORKSPACES is a nonempty list of stable workspace keys.  The returned desktop
owns its reactive state and does not mount a buffer until `etaf-desktop-mount'.

FIT is nil to follow the Emacs window that displays the desktop, or `region'
to follow the surface its View is rendered into."
  (unless (and (stringp name) (not (string-empty-p name)))
    (etaf-desktop--fail "Desktop name must be a nonempty string"))
  (unless (memq fit '(nil region))
    (etaf-desktop--fail "Desktop fit must be nil or `region', got %S" fit))
  (when canvas-width (etaf-desktop--number canvas-width "canvas-width" 1))
  (when canvas-height (etaf-desktop--number canvas-height "canvas-height" 8))
  (unless (and (listp workspaces) workspaces
               (not (cl-some #'null workspaces))
               (= (length workspaces) (length (delete-dups (copy-sequence workspaces)))))
    (etaf-desktop--fail "Workspaces must be a nonempty list of unique keys"))
  (let ((controller
         (etaf-desktop--controller-create
          :name name :token (format "d%d" (cl-incf etaf-desktop--next-token))
          :fit fit :canvas-width canvas-width :canvas-height canvas-height
          :state-ref nil)))
    (setf (etaf-desktop--controller-state-ref controller)
          (etaf-ref
           (etaf-desktop--state-create
            :windows nil :workspaces (copy-sequence workspaces)
            :active-workspace-source
            (etaf-ref (car workspaces) :name 'etaf-desktop-workspace :test #'equal)
            :active-window-source (etaf-ref nil :name 'etaf-desktop-focus) :next-z 1)
           :name 'etaf-desktop-state)
          (etaf-desktop--controller-launcher-ref controller)
          (etaf-ref nil :name 'etaf-desktop-launcher-open)
          (etaf-desktop--controller-canvas-size-ref controller)
          (etaf-ref nil :name 'etaf-desktop-canvas-size)
          (etaf-desktop--controller-switcher-ref controller)
          (etaf-ref nil :name 'etaf-desktop-switcher-open)
          (etaf-desktop--controller-settings-ref controller)
          (etaf-ref (etaf-desktop--default-settings)
                    :name 'etaf-desktop-settings)
          (etaf-desktop--controller-settings-open-ref controller)
          (etaf-ref nil :name 'etaf-desktop-settings-open)
          (etaf-desktop--controller-layout-label-ref controller)
          (etaf-ref "Floating" :name 'etaf-desktop-layout-label)
          (etaf-desktop--controller-theme-mode-ref controller)
          (etaf-ref (plist-get (etaf-desktop--default-settings) :theme)
                    :name 'etaf-desktop-theme-mode)
          (etaf-desktop--controller-close-request-ref controller)
          (etaf-ref nil :name 'etaf-desktop-close-request))
    controller))

(defun etaf-desktop-launcher-open-p (desktop)
  "Return non-nil when DESKTOP's application launcher is open."
  (etaf-value (etaf-desktop--controller-launcher-ref
               (etaf-desktop--controller desktop))))

(defun etaf-desktop-toggle-launcher (desktop &optional open)
  "Set DESKTOP's launcher visibility to OPEN and return its new value."
  (let* ((desktop (etaf-desktop--controller desktop))
         (ref (etaf-desktop--controller-launcher-ref desktop))
         (value (if (null open) (not (etaf-value ref)) open)))
    (etaf-set-value ref value)
    value))

(defun etaf-desktop-close-launcher (desktop)
  "Close DESKTOP's application launcher and return nil."
  (let ((desktop (etaf-desktop--controller desktop)))
    (etaf-set-value (etaf-desktop--controller-launcher-ref desktop) nil)
    nil))

(defun etaf-desktop-switcher-open-p (desktop)
  "Return non-nil when DESKTOP's window switcher is open."
  (etaf-value (etaf-desktop--controller-switcher-ref
               (etaf-desktop--controller desktop))))

(defun etaf-desktop-toggle-switcher (desktop &optional open)
  "Set DESKTOP's switcher visibility to OPEN, or toggle it when omitted."
  (let* ((desktop (etaf-desktop--controller desktop))
         (ref (etaf-desktop--controller-switcher-ref desktop))
         (value (if (null open) (not (etaf-value ref)) open)))
    (etaf-set-value ref value)
    value))

(defun etaf-desktop-close-switcher (desktop)
  "Close DESKTOP's window switcher and return nil."
  (let ((desktop (etaf-desktop--controller desktop)))
    (etaf-set-value (etaf-desktop--controller-switcher-ref desktop) nil)
    nil))

(defun etaf-desktop-state (desktop)
  "Return DESKTOP's detached state plist, including windows and workspaces.
The `:token' entry is the namespace of DESKTOP's ETAF Host references."
  (let ((desktop (etaf-desktop--controller desktop))
        (state (etaf-desktop--state desktop)))
    (list :name (etaf-desktop--controller-name desktop)
          :token (etaf-desktop--controller-token desktop)
          :canvas-width (etaf-desktop--canvas-width-value desktop)
          :canvas-height (etaf-desktop--canvas-height-value desktop)
          :settings (etaf-desktop-settings desktop)
          :active-workspace (etaf-desktop--state-active-workspace state)
          :active-window (etaf-desktop--state-active-window state)
          :workspaces (copy-sequence (etaf-desktop--state-workspaces state))
          :windows (mapcar #'etaf-desktop--window-plist
                           (etaf-desktop--state-windows state)))))

(defun etaf-desktop-windows (desktop)
  "Return DESKTOP's windows as detached plists in z-order insertion order."
  (plist-get (etaf-desktop-state desktop) :windows))

(defun etaf-desktop-window-state (desktop id)
  "Return a detached state plist for window ID in DESKTOP."
  (let ((window (etaf-desktop--window-for
                 (etaf-desktop--state (etaf-desktop--controller desktop)) id)))
    (or (and window (etaf-desktop--window-plist window))
        (etaf-desktop--fail "Unknown desktop window: %S" id))))

(defun etaf-desktop-active-window (desktop)
  "Return the active window ID of DESKTOP, or nil."
  (etaf-desktop--state-active-window
   (etaf-desktop--state (etaf-desktop--controller desktop))))

(defun etaf-desktop-active-workspace (desktop)
  "Return DESKTOP's active workspace key."
  (etaf-desktop--state-active-workspace
   (etaf-desktop--state (etaf-desktop--controller desktop))))

(provide 'etaf-desktop-state)
;;; etaf-desktop-state.el ends here
