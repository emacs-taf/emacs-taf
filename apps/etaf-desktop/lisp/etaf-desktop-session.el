;;; etaf-desktop-session.el --- Desktop session serialization and restore -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Serializable session persistence (`etaf-desktop-session-state',
;; `etaf-desktop-save-session', `etaf-desktop-restore-session') combining
;; desktop state, settings, per-workspace layout policies and app instances.

;;; Code:
(require 'cl-lib)
(require 'etaf-desktop-state)
(require 'etaf-desktop-windows)
(require 'etaf-desktop-layout)
(require 'etaf-desktop-apps)

(defun etaf-desktop--restore-window-state (desktop id state)
  "Apply saved window STATE to window ID in DESKTOP when it exists."
  (when (and (listp state)
             (condition-case nil (etaf-desktop-window-state desktop id)
               (etaf-desktop-error nil)))
    (let* ((maximized (plist-get state :maximized))
           (minimized (plist-get state :minimized))
           (normal (plist-get state :normal-geometry))
           (x (or (and (listp normal) (nth 0 normal))
                  (plist-get state :x) 0))
           (y (or (and (listp normal) (nth 1 normal))
                  (plist-get state :y) 0))
           (width (or (and (listp normal) (nth 2 normal))
                      (plist-get state :width) 400))
           (height (or (and (listp normal) (nth 3 normal))
                       (plist-get state :height) 12)))
      (etaf-desktop--number x "saved x" 0)
      (etaf-desktop--number y "saved y" 0)
      (etaf-desktop--number width "saved width" 1)
      (etaf-desktop--number height "saved height" 1)
      (etaf-desktop--update
       desktop
       (lambda (next)
         (let ((window (etaf-desktop--window-for next id)))
           (setf (etaf-desktop--window-x window) x
                 (etaf-desktop--window-y window) y
                 (etaf-desktop--window-width window) width
                 (etaf-desktop--window-height window) height
                 (etaf-desktop--window-normal-geometry window)
                 (list x y width height)))))
      (when maximized (etaf-desktop-maximize-window desktop id))
      (when minimized (etaf-desktop-minimize-window desktop id)))))

(defun etaf-desktop--serialize-instance (desktop instance)
  "Return serializable state for INSTANCE."
  (let* ((app (etaf-desktop--resolve-app (etaf-desktop--instance-app-id instance)))
         (data (when (and app (etaf-desktop--app-serialize app))
                 (condition-case err
                     (funcall (etaf-desktop--app-serialize app)
                              (etaf-desktop--instance-context desktop instance))
                   (error (list :error (error-message-string err)))))))
    (list :id (etaf-desktop--instance-id instance)
          :app-id (etaf-desktop--instance-app-id instance)
          :status (etaf-desktop--instance-status instance)
          :options (copy-tree (etaf-desktop--instance-options instance))
          :state (copy-tree (etaf-desktop--instance-state instance))
          :data (copy-tree data)
          :windows (copy-sequence (etaf-desktop--instance-windows instance))
          :window-states
          (mapcar (lambda (id)
                    (cons id (condition-case nil
                                 (etaf-desktop-window-state desktop id)
                               (etaf-desktop-error nil))))
                  (etaf-desktop--instance-windows instance)))))

(defun etaf-desktop--session-layouts (desktop workspaces)
  "Return serializable layout policy for each workspace in WORKSPACES."
  (mapcar
   (lambda (workspace)
     (list :workspace workspace
           :mode (etaf-desktop-layout-mode desktop workspace)
           :tree (etaf-desktop-layout-tree desktop workspace)
           :floating (etaf-desktop-layout-floating-windows desktop workspace)))
   workspaces))

(defun etaf-desktop-session-state (desktop)
  "Return a serializable session plist for DESKTOP."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop-state desktop))
         (instances (mapcar (lambda (instance)
                              (etaf-desktop--serialize-instance desktop instance))
                            (hash-table-values
                             (etaf-desktop--app-store-instances
                              (etaf-desktop--app-store desktop))))))
    (list :version 1 :token (etaf-desktop--controller-token desktop)
          :desktop (copy-tree state)
          :layouts (etaf-desktop--session-layouts
                    desktop (plist-get state :workspaces))
          :instances instances)))

(defun etaf-desktop-save-session (desktop file)
  "Write `etaf-desktop-session-state' for DESKTOP to FILE and return FILE."
  (unless (stringp file) (etaf-desktop--fail "Session file must be a string: %S" file))
  (with-temp-file file
    (let ((print-level nil) (print-length nil))
      (prin1 (etaf-desktop-session-state desktop) (current-buffer))
      (insert "\n")))
  file)

(defun etaf-desktop--read-session (session-or-file)
  "Read SESSION-OR-FILE as a session plist."
  (if (and (stringp session-or-file) (file-readable-p session-or-file))
      (with-temp-buffer
        (insert-file-contents session-or-file)
        (read (current-buffer)))
    session-or-file))

(defun etaf-desktop--clear-apps (desktop)
  "Close all known app instances in DESKTOP."
  (let ((instances (etaf-desktop--app-store-instances
                    (etaf-desktop--app-store desktop))))
    (maphash (lambda (id _instance)
               (condition-case nil
                   (etaf-desktop-close-instance desktop id 'restore)
                 (etaf-desktop-error nil)))
             (copy-hash-table instances))
    (clrhash instances)))

(defun etaf-desktop--clear-windows (desktop)
  "Close all remaining windows in DESKTOP."
  (dolist (window (etaf-desktop-windows desktop))
    (let ((id (plist-get window :id)))
      (when (etaf-desktop--window-for (etaf-desktop--state desktop) id)
        (etaf-desktop-close-window desktop id)))))

(defun etaf-desktop--restore-workspaces (desktop workspaces)
  "Make DESKTOP's workspace keys exactly WORKSPACES when possible."
  (unless (and (listp workspaces) workspaces)
    (etaf-desktop--fail "Session has no valid workspaces"))
  (dolist (workspace workspaces)
    (unless (member workspace (plist-get (etaf-desktop-state desktop) :workspaces))
      (etaf-desktop-add-workspace desktop workspace)))
  (dolist (workspace (copy-sequence (plist-get (etaf-desktop-state desktop) :workspaces)))
    (when (and (not (member workspace workspaces))
               (> (length (plist-get (etaf-desktop-state desktop) :workspaces)) 1))
      (condition-case nil
          (etaf-desktop-remove-workspace desktop workspace)
        (etaf-desktop-error nil))))
  (etaf-desktop-switch-workspace desktop (car workspaces)))

(defun etaf-desktop--restore-layouts (desktop layouts)
  "Restore serializable LAYOUTS after all windows have been recreated."
  (dolist (layout layouts)
    (let ((workspace (plist-get layout :workspace))
          (mode (plist-get layout :mode))
          (tree (plist-get layout :tree)))
      (when (and (member workspace
                         (plist-get (etaf-desktop-state desktop) :workspaces))
                 (memq mode '(floating tiling master-stack monocle)))
        (condition-case nil
            (progn
              (etaf-desktop-set-layout-mode desktop mode workspace)
              (etaf-desktop-layout-set-tree desktop tree workspace))
          (etaf-desktop-error nil))))))

(defun etaf-desktop--restore-saved-instances (desktop saved-instances)
  "Restore SAVED-INSTANCES into DESKTOP, isolating unknown applications."
  (dolist (saved saved-instances)
    (let* ((id (plist-get saved :id))
           (app-id (plist-get saved :app-id))
           (data (plist-get saved :data))
           (app (etaf-desktop--resolve-app app-id))
           (saved-window-states (plist-get saved :window-states))
           (saved-workspace (plist-get (cdr (car saved-window-states))
                                       :workspace)))
      (if app
          (progn
            (etaf-desktop-launch desktop app-id :instance-id id
                                 :options (plist-get saved :options)
                                 :restore-data data
                                 :restore t
                                 :workspace saved-workspace)
            (etaf-desktop-set-instance-state desktop id (plist-get saved :state))
            (dolist (pair (plist-get saved :window-states))
              (etaf-desktop--restore-window-state desktop (car pair) (cdr pair)))
            (pcase (plist-get saved :status)
              ('suspended (etaf-desktop-suspend-instance desktop id))
              ('inactive
               (setf (etaf-desktop--instance-status
                      (etaf-desktop--instance desktop id)) 'inactive))
              ('closed (etaf-desktop-close-instance desktop id 'restore))))
        (let ((instance (etaf-desktop--instance-create
                         :id id :app-id app-id :status 'error
                         :options (plist-get saved :options) :windows nil
                         :error (format "Application is not registered: %S" app-id)
                         :restore-data data)))
          (puthash id instance
                   (etaf-desktop--app-store-instances
                    (etaf-desktop--app-store desktop)))
          (etaf-desktop--placeholder desktop instance
                                     (etaf-desktop--instance-error instance)))))))

(defun etaf-desktop--restore-unowned-windows (desktop saved-desktop saved-instances)
  "Recreate low-level windows in SAVED-DESKTOP not owned by SAVED-INSTANCES."
  (let ((owned (cl-loop for instance in saved-instances
                        append (plist-get instance :windows))))
    (dolist (saved-window (plist-get saved-desktop :windows))
      (let ((id (plist-get saved-window :id)))
        (unless (member id owned)
          (condition-case nil
              (progn
                (etaf-desktop-open-window
                 desktop id
                 :title (plist-get saved-window :title)
                 :view (etaf-desktop--frame-body
                        (or (plist-get saved-window :title) (format "%s" id)))
                 :x (or (plist-get saved-window :x) 0)
                 :y (or (plist-get saved-window :y) 0)
                 :width (max (or (plist-get saved-window :width) 400)
                             (or (plist-get saved-window :min-width) 160))
                 :height (max (or (plist-get saved-window :height) 12)
                              (or (plist-get saved-window :min-height) 3))
                 :min-width (or (plist-get saved-window :min-width) 160)
                 :min-height (or (plist-get saved-window :min-height) 3)
                 :max-width (plist-get saved-window :max-width)
                 :max-height (plist-get saved-window :max-height)
                 :workspace (plist-get saved-window :workspace)
                 :visible (if (plist-member saved-window :visible)
                              (plist-get saved-window :visible) t)
                 :movable (if (plist-member saved-window :movable)
                              (plist-get saved-window :movable) t)
                 :resizable (if (plist-member saved-window :resizable)
                                (plist-get saved-window :resizable) t))
                (etaf-desktop--restore-window-state desktop id saved-window))
            (etaf-desktop-error nil)))))))

(defun etaf-desktop-restore-session (desktop session-or-file)
  "Restore DESKTOP from a session plist or FILE and return its state."
  (let* ((desktop (etaf-desktop--controller desktop))
         (session (etaf-desktop--read-session session-or-file))
         (saved-desktop (plist-get session :desktop))
         (saved-layouts (plist-get session :layouts))
         (saved-instances (plist-get session :instances)))
    (unless (and (listp session) (= (or (plist-get session :version) 0) 1)
                 (listp saved-desktop))
      (etaf-desktop--fail "Unsupported ETAF desktop session"))
    (let ((token (plist-get session :token)))
      (when (and (stringp token) (not (string-empty-p token)))
        (setf (etaf-desktop--controller-token desktop) token)))
    (etaf-desktop--clear-apps desktop)
    (etaf-desktop--clear-windows desktop)
    (etaf-desktop--restore-workspaces desktop (plist-get saved-desktop :workspaces))
    (dolist (key '(:theme :accent-color :layout-mode
                   :tile-outer-gap :tile-inner-gap :title-font-size
                   :content-font-size :font-family :drag-lock-modifier
                   :resize-enabled :confirm-close :taskbar-grouping
                   :keybindings))
      (when (plist-member (plist-get saved-desktop :settings) key)
        (etaf-desktop-set-setting
         desktop key (plist-get (plist-get saved-desktop :settings) key))))
    (etaf-desktop--restore-saved-instances desktop saved-instances)
    (etaf-desktop--restore-unowned-windows desktop saved-desktop saved-instances)
    (etaf-desktop--restore-layouts desktop saved-layouts)
    (dolist (window (plist-get saved-desktop :windows))
      (let ((id (plist-get window :id))
            (workspace (plist-get window :workspace)))
        (when (or (eq (etaf-desktop-layout-mode desktop workspace) 'floating)
                  (plist-get window :maximized)
                  (member id (etaf-desktop-layout-floating-windows desktop workspace)))
          (etaf-desktop--restore-window-state desktop id window))))
    (etaf-desktop-switch-workspace desktop (or (plist-get saved-desktop :active-workspace)
                                               (car (plist-get saved-desktop :workspaces))))
    (let ((saved-active (plist-get saved-desktop :active-window)))
      (when (and saved-active
                 (condition-case nil
                     (etaf-desktop-window-state desktop saved-active)
                   (etaf-desktop-error nil)))
        (etaf-desktop-focus-window desktop saved-active)))
    (etaf-desktop-state desktop)))

(provide 'etaf-desktop-session)
;;; etaf-desktop-session.el ends here
