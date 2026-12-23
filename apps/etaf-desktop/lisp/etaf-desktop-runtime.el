;;; etaf-desktop-runtime.el --- Desktop root application, shortcuts and mounting -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Top-level desktop runtime wiring: keyboard shortcut dispatch, root
;; application/shell Components, region fitting, and `etaf-desktop-view',
;; `etaf-desktop-mount', `etaf-desktop-close' and `etaf-desktop-open'.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-desktop-theme)
(require 'etaf-desktop-shell)
(require 'etaf-desktop-state)
(require 'etaf-desktop-windows)
(require 'etaf-desktop-layout-tree)
(require 'etaf-desktop-layout)
(require 'etaf-desktop-apps)
(require 'etaf-desktop-session)
(require 'etaf-desktop-views)

;; ---------------------------------------------------------------------------
;; Keyboard Shortcuts & Window Traversal
;; ---------------------------------------------------------------------------

(defun etaf-desktop--visible-window-ids (desktop)
  "Return visible active-workspace IDs in stable opening order."
  (let ((state (etaf-desktop--state desktop)))
    (mapcar
     #'etaf-desktop--window-id
     (reverse
      (cl-remove-if-not
       (lambda (window)
         (and (equal (etaf-desktop--window-workspace window)
                     (etaf-desktop--state-active-workspace state))
              (etaf-desktop--window-visible window)
              (not (etaf-desktop--window-minimized window))))
       (etaf-desktop--state-windows state))))))

(defun etaf-desktop--relative-window-id (active ids direction)
  "Return the ID DIRECTION steps from ACTIVE in the circular IDS order."
  (let ((index (or (cl-position active ids :test #'equal)
                   (if (> direction 0) -1 (length ids)))))
    (and ids (nth (mod (+ index direction) (length ids)) ids))))

(defun etaf-desktop--active-window-id (desktop)
  "Return the active window ID or nil."
  (etaf-desktop-active-window desktop))

(defun etaf-desktop--focus-relative (desktop direction)
  "Activate the next or previous visible window in the active workspace."
  (when-let* ((next (etaf-desktop--relative-window-id
                     (etaf-desktop--active-window-id desktop)
                     (etaf-desktop--visible-window-ids desktop) direction)))
    (etaf-desktop-focus-window desktop next)
    (when-let* ((runtime (etaf-desktop--controller-runtime desktop)))
      (etaf-next-tick
       (lambda ()
         (when (etaf-runtime-mounted-p runtime)
           (ignore-error user-error
             (etaf-focus-within runtime (etaf-desktop--window-ref next)))))))))

(defun etaf-desktop--split-active-window (desktop)
  "Split the active window beside the next visible workspace window."
  (let* ((active (etaf-desktop--active-window-id desktop))
         (ids (etaf-desktop--visible-window-ids desktop))
         (other (etaf-desktop--relative-window-id active ids 1)))
    (when (and (member active ids) other (not (equal active other)))
      (etaf-desktop-layout-split desktop active other 'horizontal 0.5)
      (etaf-desktop-set-layout-mode desktop 'tiling)))
  desktop)

(defun etaf-desktop--swap-active-window (desktop)
  "Swap the active window with the next visible window in its layout group."
  (let* ((state (etaf-desktop--state desktop))
         (active (etaf-desktop--state-active-window state))
         (tree (etaf-desktop-layout-tree desktop))
         (leaves (unless (eq (etaf-desktop-layout-mode desktop) 'floating)
                   (etaf-desktop--layout-tree-leaves tree)))
         (tiled (member active leaves))
         (ids (cl-remove-if-not
               (lambda (id) (if tiled (member id leaves)
                              (not (member id leaves))))
               (etaf-desktop--visible-window-ids desktop)))
         (other (etaf-desktop--relative-window-id active ids 1)))
    (when (and (member active ids) other (not (equal active other)))
      (if tiled
          (etaf-desktop--layout-swap-windows desktop active other)
        (let ((first-geometry
               (etaf-desktop--geometry (etaf-desktop--window-for state active)))
              (second-geometry
               (etaf-desktop--geometry (etaf-desktop--window-for state other))))
          (etaf-desktop--update
           desktop
           (lambda (next)
             (let ((left (etaf-desktop--window-for next active))
                   (right (etaf-desktop--window-for next other)))
               (dolist (pair (list (cons left second-geometry)
                                   (cons right first-geometry)))
                 (setf (etaf-desktop--window-x (car pair)) (nth 0 (cdr pair))
                       (etaf-desktop--window-y (car pair)) (nth 1 (cdr pair))
                       (etaf-desktop--window-width (car pair)) (nth 2 (cdr pair))
                       (etaf-desktop--window-height (car pair)) (nth 3 (cdr pair))
                       (etaf-desktop--window-normal-geometry (car pair))
                       (copy-sequence (cdr pair))))
               (etaf-desktop--raise next left))))))))
  desktop)

(defun etaf-desktop--shortcut-actions (desktop)
  "Return DESKTOP's shortcut actions as an alist of (KEY . FUNCTION)."
  (let ((active (lambda (action)
                  (lambda ()
                    (when-let* ((id (etaf-desktop--active-window-id desktop)))
                      (funcall action desktop id))))))
    (list
     (cons :focus-next (lambda () (etaf-desktop--focus-relative desktop 1)))
     (cons :focus-previous (lambda () (etaf-desktop--focus-relative desktop -1)))
     (cons :launcher (lambda () (etaf-desktop-toggle-launcher desktop)))
     (cons :switcher (lambda () (etaf-desktop-toggle-switcher desktop)))
     (cons :settings (lambda () (etaf-desktop-toggle-settings desktop)))
     (cons :toggle-layout (lambda () (etaf-desktop-toggle-layout-mode desktop)))
     (cons :split-window (lambda () (etaf-desktop--split-active-window desktop)))
     (cons :swap-window (lambda () (etaf-desktop--swap-active-window desktop)))
     (cons :maximize-window (funcall active #'etaf-desktop-maximize-window))
     (cons :restore-window (funcall active #'etaf-desktop-restore-window))
     (cons :minimize-window (funcall active #'etaf-desktop-minimize-window))
     (cons :close-window (funcall active #'etaf-desktop--request-close-window)))))

(defun etaf-desktop--shortcut-keys (desktop bindings)
  "Return the shell's Host `:keys' for DESKTOP's settings BINDINGS."
  (let ((actions (etaf-desktop--shortcut-actions desktop)))
    (cl-loop for (key binding) on bindings by #'cddr
             for action = (cdr (assq key actions))
             when (and action (stringp binding))
             collect (list binding action
                           (or (cdr (assq key etaf-desktop--settings-shortcuts))
                               (substring (symbol-name key) 1))))))

;; ---------------------------------------------------------------------------
;; Root Application & Shell Components
;; ---------------------------------------------------------------------------

(etaf-define-component etaf-desktop--application (&key desktop)
  "Provide DESKTOP's Theme to the retained shell."
  :bindings
  ((theme
    (etaf-computed
     (lambda ()
       (etaf-desktop--theme-for-settings (etaf-desktop--settings desktop)))
     :test #'equal))
   (mode (etaf-desktop--controller-theme-mode-ref
          (etaf-desktop--controller desktop)))
   (appearance
    (etaf-computed
     (lambda () (plist-get (etaf-value theme) :ui-mode))
     :test #'eq))
   (shortcuts
    (etaf-computed
     (lambda () (plist-get (etaf-desktop--settings desktop) :keybindings))
     :test #'equal)))
  :setup
  (progn
    (etaf-theme-provide theme)
    (etaf-appearance-provide appearance)
    (etaf-watch mode
                (lambda (mode _old)
                  (unless (equal mode
                                 (plist-get (etaf-desktop--settings desktop)
                                            :theme))
                    (etaf-desktop-set-setting desktop :theme mode)))
                :name 'etaf-desktop-theme-mode)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme theme :mode mode
                            :modes etaf-desktop--surface-modes)))
  :render
  (etaf-node 'etaf-desktop--shell
             (list :desktop desktop
                   :keys (etaf-desktop--shortcut-keys
                          desktop (etaf-value shortcuts)))
             nil))

(etaf-define-component etaf-desktop--shell-frame (&key desktop)
  "Size DESKTOP's shell column and canvas box from its retained canvas size."
  :view
  (column
   :width (etaf-desktop--canvas-box-width desktop)
   :height (list 'lh (+ (etaf-desktop--canvas-height-value desktop) 2))
   :background-color (etaf-desktop--theme-token :ui-shell-bg)
   :color (etaf-desktop--theme-token :ui-shell-fg)
   :aria-label "ETAF Desktop"
   :help '("Desktop windows share this Emacs buffer; their focused content owns its local commands."
           "Use the launcher, switcher or taskbar to reach a covered window. Viewing help preserves windows and workspaces.")
   :pointer 'arrow
   :tab-index -1
   :on-press #'etaf-ui-dismiss-outside-press
   :on-press-capture #'etaf-ui-dismiss-outside-press
   (slot :name 'workspace-bar)
   (box :position 'relative
        :width (etaf-desktop--canvas-box-width desktop)
        :height (list 'lh (etaf-desktop--canvas-height-value desktop))
        :background-color (etaf-desktop--theme-token :ui-canvas-bg)
        :color (etaf-desktop--theme-token :ui-canvas-fg)
        :border-top (etaf-desktop--theme-token
                     :ui-canvas-border
                     (lambda (color) (list '(px 1) 'solid color)))
        :border-left (etaf-desktop--theme-token
                      :ui-canvas-border
                      (lambda (color) (list '(px 1) 'solid color)))
        :border-bottom (etaf-desktop--theme-token
                        :ui-canvas-border
                        (lambda (color) (list '(px 1) 'solid color)))
     (slot :name 'canvas))
   (slot :name 'default)))

(defun etaf-desktop--fit-render-region (desktop)
  "Fit DESKTOP's canvas to the surface its View is rendered into."
  (let ((viewport (etaf-viewport)))
    (when (and (consp viewport)
               (integerp (car viewport)) (> (car viewport) 0)
               (integerp (cdr viewport)) (> (cdr viewport) 3))
      (let ((width (car viewport))
            (height (max 8 (- (cdr viewport) 2))))
        (when (or (etaf-desktop--controller-canvas-width desktop)
                  (etaf-desktop--controller-canvas-height desktop))
          (setf (etaf-desktop--controller-canvas-width desktop) nil
                (etaf-desktop--controller-canvas-height desktop) nil))
        (etaf-desktop--apply-canvas desktop width height)))))

(etaf-define-component etaf-desktop--shell (&key desktop)
  "Render DESKTOP as a controlled desktop surface."
  :setup
  (progn
    (when (eq (etaf-desktop--controller-fit desktop) 'region)
      (etaf-watch-effect
       (lambda () (etaf-desktop--fit-render-region desktop))))
    (etaf-on-mounted
     (lambda ()
       (when-let* ((runtime (etaf-current-runtime)))
         (setf (etaf-desktop--controller-runtime desktop) runtime
               (etaf-desktop--controller-buffer desktop)
               (etaf-runtime-buffer runtime)
               (etaf-desktop--controller-owns-runtime-p desktop) nil
               (etaf-desktop--controller-owns-buffer-p desktop) nil))
       (etaf-desktop--attach-window-fit
        desktop (etaf-desktop--lifecycle-buffer desktop))))
    (etaf-on-unmounted
     (lambda ()
       (etaf-desktop--detach-window-fit
        desktop (etaf-desktop--lifecycle-buffer desktop))
       (when (eq (etaf-desktop--controller-runtime desktop)
                 (etaf-current-runtime))
         (setf (etaf-desktop--controller-runtime desktop) nil
               (etaf-desktop--controller-buffer desktop) nil
               (etaf-desktop--controller-owns-runtime-p desktop) nil
               (etaf-desktop--controller-owns-buffer-p desktop) nil))))
    nil)
  :render
  (let* ((state (etaf-desktop--state desktop))
         (windows (etaf-desktop--state-windows state)))
    (etaf-node
     'etaf-desktop--shell-frame
     (list :desktop desktop)
     (list
      (etaf-node 'etaf-desktop--taskbar-surface (list :desktop desktop) nil)
      (etaf-node 'etaf-desktop--launcher-surface (list :desktop desktop) nil)
      (etaf-node 'etaf-desktop--switcher-surface (list :desktop desktop) nil)
      (etaf-desktop--settings-node desktop)
      (etaf-node 'etaf-desktop--close-confirm-surface (list :desktop desktop) nil))
     (list
      (cons 'workspace-bar
            (list (etaf-node 'etaf-desktop--workspace-surface
                             (list :desktop desktop) nil)))
      (cons 'canvas
            (append
             (mapcar (lambda (window) (etaf-desktop--window-node desktop window))
                     windows)
             (mapcan (lambda (workspace)
                       (etaf-desktop--splitter-overlays desktop workspace))
                     (etaf-desktop--state-workspaces state))))))))

;; ---------------------------------------------------------------------------
;; Public View, Mount, Close & Open Entry Points
;; ---------------------------------------------------------------------------

(defun etaf-desktop-view (desktop)
  "Return the root View for DESKTOP without mounting it."
  (etaf-desktop--controller desktop)
  (etaf-view (etaf-desktop--application :desktop desktop)))

(defun etaf-desktop-mount (desktop &optional buffer-or-name)
  "Mount DESKTOP into BUFFER-OR-NAME and return the buffer."
  (let* ((desktop (etaf-desktop--controller desktop))
         (name (or buffer-or-name (etaf-desktop--controller-name desktop)))
         (target (get-buffer name)))
    (when (etaf-desktop--controller-runtime desktop)
      (etaf-desktop--fail "Desktop is already mounted"))
    (let* ((mount-target (or target (get-buffer-create name)))
           (mount-window (get-buffer-window mount-target))
           (old-mode-line (buffer-local-value 'mode-line-format mount-target))
           (old-header-line (buffer-local-value 'header-line-format mount-target))
           (_ (with-current-buffer mount-target
                (setq-local mode-line-format nil header-line-format nil)))
           (buffer (condition-case error-data
                       (let ((etaf-desktop--mount-window mount-window))
                         (etaf-mount mount-target (etaf-desktop-view desktop)))
                     (error
                      (with-current-buffer mount-target
                        (setq-local mode-line-format old-mode-line
                                    header-line-format old-header-line))
                      (unless target (kill-buffer mount-target))
                      (signal (car error-data) (cdr error-data)))))
           (runtime (etaf-runtime-for-buffer buffer)))
      (with-current-buffer buffer
        (setq-local mode-line-format nil
                    header-line-format nil
                    etaf-cursor-follows-input-modality t)
        (add-hook 'kill-buffer-hook
                  (lambda ()
                    (when etaf-desktop--close-instances-fn
                      (funcall etaf-desktop--close-instances-fn
                               desktop 'desktop-close)))
                  nil t))
      (setf (etaf-desktop--controller-buffer desktop) buffer
            (etaf-desktop--controller-runtime desktop) runtime
            (etaf-desktop--controller-owns-runtime-p desktop) t
            (etaf-desktop--controller-owns-buffer-p desktop) (not target))
      (when (and (null (etaf-desktop--controller-canvas-width desktop))
                 (null (etaf-desktop--controller-canvas-height desktop)))
        (setf (etaf-desktop--controller-fit-timer desktop)
              (run-at-time
               0.2 nil
               (lambda ()
                 (setf (etaf-desktop--controller-fit-timer desktop) nil)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (unless (etaf-desktop-fit-canvas desktop)
                       (etaf-desktop-layout-refresh desktop))))))))
      buffer)))

(defun etaf-desktop-close (desktop)
  "Release DESKTOP's mounted surface and return nil."
  (let ((desktop (etaf-desktop--controller desktop))
        (runtime (etaf-desktop--controller-runtime desktop))
        (buffer (etaf-desktop--controller-buffer desktop))
        (owns-runtime (etaf-desktop--controller-owns-runtime-p desktop))
        (owns-buffer (etaf-desktop--controller-owns-buffer-p desktop)))
    (when-let* ((timer (etaf-desktop--controller-fit-timer desktop)))
      (cancel-timer timer)
      (setf (etaf-desktop--controller-fit-timer desktop) nil))
    (when etaf-desktop--close-instances-fn
      (funcall etaf-desktop--close-instances-fn desktop 'desktop-close))
    (when owns-runtime
      (when runtime (etaf-unmount runtime))
      (when (and owns-buffer (buffer-live-p buffer))
        (kill-buffer buffer))
      (setf (etaf-desktop--controller-runtime desktop) nil
            (etaf-desktop--controller-buffer desktop) nil
            (etaf-desktop--controller-owns-runtime-p desktop) nil
            (etaf-desktop--controller-owns-buffer-p desktop) nil))
    nil))

(defun etaf-desktop-open (&optional desktop buffer-or-name)
  "Create and mount DESKTOP, returning the desktop controller."
  (interactive)
  (let* ((desktop (or desktop (etaf-desktop-create)))
         (buffer (etaf-desktop-mount desktop buffer-or-name)))
    (when (called-interactively-p 'interactive)
      (let ((display-buffer-overriding-action '((display-buffer-same-window))))
        (pop-to-buffer buffer)))
    desktop))

(provide 'etaf-desktop-runtime)
;;; etaf-desktop-runtime.el ends here
