;;; etaf-desktop-apps.el --- ETAF application registry and instance lifecycle -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Application manifest registry, `etaf-app' discovery bridge, and instance
;; lifecycle management (`launch', `focus', `suspend', `restore', `close')
;; for `etaf-desktop'.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-desktop-state)
(require 'etaf-desktop-windows)

(cl-defstruct (etaf-desktop--app
               (:constructor etaf-desktop--app-create))
  id title icon open close serialize restore capabilities default-window)

(cl-defstruct (etaf-desktop--instance
               (:constructor etaf-desktop--instance-create))
  id app-id status options state windows error restore-data)

(cl-defstruct (etaf-desktop--app-store
               (:constructor etaf-desktop--app-store-create))
  instances next-id)

(defvar etaf-desktop--apps (make-hash-table :test #'equal)
  "Registered ETAF application manifests keyed by application ID.")

(defvar etaf-desktop--app-stores
  (make-hash-table :test #'eq :weakness 'key)
  "Per-desktop application instance stores.")

(defvar etaf-desktop--managed-sessions
  (make-hash-table :test #'eq :weakness 'key)
  "Per-desktop map of instance ID to session created from `etaf-app'.")

(defun etaf-desktop--managed-session-table (desktop)
  "Return DESKTOP's instance-id to managed session table."
  (or (gethash desktop etaf-desktop--managed-sessions)
      (puthash desktop (make-hash-table :test #'equal)
               etaf-desktop--managed-sessions)))

(defun etaf-desktop--manifest-from-etaf-app (spec)
  "Build an `etaf-desktop--app' adapter from an `etaf-app' registry SPEC."
  (let* ((id (plist-get spec :id))
         (title (or (plist-get spec :title) (symbol-name id)))
         (icon (plist-get spec :icon))
         (feature (plist-get spec :feature))
         (session-spec (plist-get spec :session))
         (create-fn (plist-get session-spec :create))
         (view-fn (plist-get session-spec :view))
         (close-fn (plist-get session-spec :close))
         (win-hints (plist-get spec :window))
         (caps (append '(resizable)
                       (and (plist-get session-spec :multiple-instances)
                            '(multiple-instances)))))
    (etaf-desktop--app-create
     :id id :title title :icon icon :capabilities caps
     :default-window (copy-tree win-hints)
     :open (lambda (context)
             (when (and feature (not (featurep feature)))
               (require feature))
             (let* ((desktop (plist-get context :desktop))
                    (instance-id (plist-get context :instance-id))
                    (nested-p (eq create-fn 'etaf-desktop-create))
                    (outer-state (and nested-p (etaf-desktop-state desktop)))
                    (win-w (if nested-p
                               (or (plist-get outer-state :canvas-width) 1000)
                             (or (plist-get win-hints :width) 1024)))
                    (win-h (if nested-p
                               (or (plist-get outer-state :canvas-height) 30)
                             (or (plist-get win-hints :height) 28)))
                    (session (if nested-p
                                 (etaf-desktop-create
                                  :name (format " *ETAF Desktop %s*" instance-id)
                                  :fit 'region
                                  :canvas-width (max 320 (- win-w 2))
                                  :canvas-height (max 8 (- win-h 3)))
                               (funcall create-fn)))
                    (view (funcall view-fn session)))
               (puthash instance-id session
                        (etaf-desktop--managed-session-table desktop))
               (list :windows
                     (list (list :id "main" :title title :view view
                                 :x (if nested-p 0 (or (plist-get win-hints :x) 24))
                                 :y (if nested-p 0 (or (plist-get win-hints :y) 1))
                                 :width win-w :height win-h
                                 :min-width (or (plist-get win-hints :min-width) 320)
                                 :min-height (or (plist-get win-hints :min-height) 12))))))
     :close (lambda (context _reason)
              (let* ((desktop (plist-get context :desktop))
                     (instance-id (plist-get context :instance-id))
                     (table (gethash desktop etaf-desktop--managed-sessions))
                     (session (and table (gethash instance-id table))))
                (when table (remhash instance-id table))
                (when (and session close-fn)
                  (when (and feature (not (featurep feature)))
                    (require feature))
                  (funcall close-fn session)))))))

(defun etaf-desktop--resolve-app (id)
  "Return `etaf-desktop--app' for ID from desktop or `etaf-app' registry."
  (or (gethash id etaf-desktop--apps)
      (when-let* (((symbolp id))
                  (spec (etaf-app-get id))
                  ((memq 'desktop (plist-get spec :hosts)))
                  ((plist-get spec :session)))
        (etaf-desktop--manifest-from-etaf-app spec))))

(defun etaf-desktop--close-all-instances (desktop &optional reason)
  "Close every live application instance owned by DESKTOP idempotently."
  (when-let* ((store (gethash desktop etaf-desktop--app-stores)))
    (let ((instances (etaf-desktop--app-store-instances store)))
      (maphash
       (lambda (id instance)
         (unless (memq (etaf-desktop--instance-status instance) '(closing closed))
           (condition-case nil
               (etaf-desktop-close-instance desktop id (or reason 'desktop-close))
             (etaf-desktop-error nil))))
       (copy-hash-table instances))))
  (remhash desktop etaf-desktop--managed-sessions))

(defun etaf-desktop--validate-app-id (id)
  "Validate and return stable application ID."
  (unless (or (and (symbolp id) (not (null id)))
              (and (stringp id) (not (string-empty-p id))))
    (etaf-desktop--fail "Application ID must be a symbol or nonempty string: %S" id))
  id)

(defun etaf-desktop--app-store (desktop)
  "Return the instance store for DESKTOP, creating it when needed."
  (let ((desktop (etaf-desktop--controller desktop)))
    (or (gethash desktop etaf-desktop--app-stores)
        (puthash desktop
                 (etaf-desktop--app-store-create
                  :instances (make-hash-table :test #'equal) :next-id 1)
                 etaf-desktop--app-stores))))

(defun etaf-desktop--instance-has-visible-window-p (desktop instance)
  "Return non-nil when INSTANCE owns a visible, non-minimized window."
  (cl-some
   (lambda (window-id)
     (let ((state (condition-case nil
                      (etaf-desktop-window-state desktop window-id)
                    (etaf-desktop-error nil))))
       (and state
            (plist-get state :visible)
            (not (plist-get state :minimized)))))
   (etaf-desktop--instance-windows instance)))

(defun etaf-desktop--instance-visible-status (desktop instance)
  "Return INSTANCE's status from its visible windows and DESKTOP focus."
  (if (not (etaf-desktop--instance-has-visible-window-p desktop instance))
      'suspended
    (if (member (etaf-desktop-active-window desktop)
                (etaf-desktop--instance-windows instance))
        'active
      'inactive)))

(defun etaf-desktop--deactivate-other-instances (store active-id)
  "Mark active instances other than ACTIVE-ID as inactive in STORE."
  (maphash
   (lambda (id instance)
     (when (and (not (equal id active-id))
                (eq (etaf-desktop--instance-status instance) 'active))
       (setf (etaf-desktop--instance-status instance) 'inactive)))
   (etaf-desktop--app-store-instances store)))

(defun etaf-desktop--handle-instance-window-closed (desktop instance window-id)
  "Update INSTANCE after its WINDOW-ID closed in DESKTOP."
  (setf (etaf-desktop--instance-windows instance)
        (delete window-id (etaf-desktop--instance-windows instance)))
  (unless (memq (etaf-desktop--instance-status instance) '(closing closed error))
    (if (etaf-desktop--instance-windows instance)
        (setf (etaf-desktop--instance-status instance)
              (etaf-desktop--instance-visible-status desktop instance))
      (setf (etaf-desktop--instance-status instance) 'closing)
      (let ((app (etaf-desktop--resolve-app
                  (etaf-desktop--instance-app-id instance)))
            (callback-error nil))
        (when (and app (etaf-desktop--app-close app))
          (condition-case err
              (funcall (etaf-desktop--app-close app)
                       (etaf-desktop--instance-context desktop instance)
                       'window-close)
            (error (setq callback-error (error-message-string err)))))
        (setf (etaf-desktop--instance-status instance)
              (if callback-error 'error 'closed)
              (etaf-desktop--instance-error instance)
              callback-error)))))

(defun etaf-desktop--application-window-event (desktop window-id event)
  "Keep application instances synchronized with WINDOW-ID EVENT."
  (when-let* ((store (gethash desktop etaf-desktop--app-stores)))
    (when (eq event 'focus-cleared)
      (etaf-desktop--deactivate-other-instances store nil))
    (maphash
     (lambda (_instance-id instance)
       (when (member window-id (etaf-desktop--instance-windows instance))
         (pcase event
           ('closed
            (etaf-desktop--handle-instance-window-closed desktop instance window-id))
           ((or 'focused 'restored)
            (unless (memq (etaf-desktop--instance-status instance) '(closed error))
              (etaf-desktop--deactivate-other-instances
               store (etaf-desktop--instance-id instance))
              (setf (etaf-desktop--instance-status instance) 'active)))
           ('minimized
            (unless (memq (etaf-desktop--instance-status instance)
                          '(closed error closing))
              (setf (etaf-desktop--instance-status instance)
                    (etaf-desktop--instance-visible-status desktop instance)))))))
     (etaf-desktop--app-store-instances store))))

(defun etaf-desktop--app (id)
  "Return registered app ID or signal a public desktop error."
  (or (gethash id etaf-desktop--apps)
      (etaf-desktop--fail "Unknown ETAF application: %S" id)))

(defun etaf-desktop--app-plist (app)
  "Return a detached manifest plist for APP."
  (list :id (etaf-desktop--app-id app)
        :title (etaf-desktop--app-title app)
        :icon (etaf-desktop--app-icon app)
        :capabilities (copy-sequence (etaf-desktop--app-capabilities app))
        :default-window (copy-tree (etaf-desktop--app-default-window app))))

(defun etaf-desktop--instance-plist (instance)
  "Return a detached public state plist for INSTANCE."
  (list :id (etaf-desktop--instance-id instance)
        :app-id (etaf-desktop--instance-app-id instance)
        :status (etaf-desktop--instance-status instance)
        :options (copy-tree (etaf-desktop--instance-options instance))
        :state (copy-tree (etaf-desktop--instance-state instance))
        :windows (copy-sequence (etaf-desktop--instance-windows instance))
        :error (etaf-desktop--instance-error instance)))

(defun etaf-desktop--instance-context (desktop instance)
  "Build callback context for INSTANCE in DESKTOP."
  (list :desktop desktop
        :app-id (etaf-desktop--instance-app-id instance)
        :instance-id (etaf-desktop--instance-id instance)
        :options (copy-tree (etaf-desktop--instance-options instance))
        :state (etaf-desktop--instance-state instance)
        :restore-data (etaf-desktop--instance-restore-data instance)
        :windows (copy-sequence (etaf-desktop--instance-windows instance))))

(defun etaf-desktop--instance (desktop id)
  "Return instance ID for DESKTOP or signal an error."
  (or (gethash id (etaf-desktop--app-store-instances
                   (etaf-desktop--app-store desktop)))
      (etaf-desktop--fail "Unknown ETAF application instance: %S" id)))

(defun etaf-desktop--window-specs (result default-window)
  "Normalize callback RESULT into a list of window spec plists."
  (let ((windows (plist-get result :windows)))
    (cond
     ((listp windows) windows)
     ((or (plist-member result :view) (plist-member result :title))
      (list result))
     ((and (listp default-window) default-window)
      (list default-window))
     (t nil))))

(defun etaf-desktop--open-instance-windows (desktop instance result app &optional workspace)
  "Open windows described by RESULT for INSTANCE and return their IDs."
  (let ((specs (etaf-desktop--window-specs
                (or result '()) (etaf-desktop--app-default-window app)))
        (index 0)
        ids)
    (condition-case err
        (progn
          (dolist (spec specs)
            (setq index (1+ index))
            (when (and workspace (not (plist-member spec :workspace)))
              (setq spec (plist-put (copy-sequence spec) :workspace workspace)))
            (let* ((local-id (or (plist-get spec :id) index))
                   (id (format "%s/%s/%s" (etaf-desktop--controller-token desktop)
                               (etaf-desktop--instance-id instance) local-id))
                   (window (etaf-desktop-open-window
                            desktop id
                            :title (or (plist-get spec :title)
                                       (etaf-desktop--app-title app)
                                       (format "%s" (etaf-desktop--instance-app-id instance)))
                            :view (plist-get spec :view)
                            :x (or (plist-get spec :x) 0)
                            :y (or (plist-get spec :y) 0)
                            :width (or (plist-get spec :width) 400)
                            :height (or (plist-get spec :height) 12)
                            :min-width (or (plist-get spec :min-width) 160)
                            :min-height (or (plist-get spec :min-height) 3)
                            :max-width (plist-get spec :max-width)
                            :max-height (plist-get spec :max-height)
                            :workspace (plist-get spec :workspace)
                            :visible (if (plist-member spec :visible)
                                         (plist-get spec :visible) t)
                            :movable (if (plist-member spec :movable)
                                         (plist-get spec :movable) t)
                            :resizable (if (plist-member spec :resizable)
                                           (plist-get spec :resizable) t))))
              (push (plist-get window :id) ids)))
          (nreverse ids))
      (error
       (dolist (id ids)
         (when (etaf-desktop--window-for (etaf-desktop--state desktop) id)
           (etaf-desktop-close-window desktop id)))
       (signal (car err) (cdr err))))))

(defun etaf-desktop--placeholder (desktop instance message)
  "Open a visible error placeholder for INSTANCE with MESSAGE."
  (condition-case nil
      (let ((window (etaf-desktop-open-window
                     desktop (format "%s/%s/error" (etaf-desktop--controller-token desktop)
                                     (etaf-desktop--instance-id instance))
                     :title (format "ETAF app error: %s"
                                    (etaf-desktop--instance-app-id instance))
                     :view (etaf-desktop--frame-body message)
                     :min-width 260 :min-height 4)))
        (setf (etaf-desktop--instance-windows instance)
              (list (plist-get window :id))))
    (etaf-desktop-error nil)))

(defun etaf-desktop--record-instance-error (desktop instance err)
  "Record ERR on INSTANCE and isolate it from DESKTOP."
  (setf (etaf-desktop--instance-status instance) 'error
        (etaf-desktop--instance-error instance)
        (error-message-string err))
  (etaf-desktop--placeholder desktop instance (etaf-desktop--instance-error instance))
  (etaf-desktop--instance-plist instance))

(defun etaf-desktop--next-instance-id (store app-id)
  "Allocate an instance ID from STORE for APP-ID."
  (let ((id nil))
    (while (progn
             (setq id (format "%s-%d" app-id (etaf-desktop--app-store-next-id store)))
             (setf (etaf-desktop--app-store-next-id store)
                   (1+ (etaf-desktop--app-store-next-id store)))
             (gethash id (etaf-desktop--app-store-instances store))))
    id))

(cl-defun etaf-desktop-register-app
    (id &key title icon open close serialize restore capabilities default-window replace)
  "Register application ID with its manifest callbacks."
  (setq id (etaf-desktop--validate-app-id id))
  (when (and (gethash id etaf-desktop--apps) (not replace))
    (etaf-desktop--fail "ETAF application already registered: %S" id))
  (when (and open (not (functionp open)))
    (etaf-desktop--fail "Application OPEN callback is not callable: %S" open))
  (dolist (callback (list close serialize restore))
    (when (and callback (not (functionp callback)))
      (etaf-desktop--fail "Application callback is not callable: %S" callback)))
  (puthash id (etaf-desktop--app-create
               :id id :title title :icon icon :open open :close close
               :serialize serialize :restore restore
               :capabilities (copy-sequence capabilities)
               :default-window (copy-tree default-window))
           etaf-desktop--apps)
  (etaf-desktop--app-plist (gethash id etaf-desktop--apps)))

(defun etaf-desktop-unregister-app (id &optional force)
  "Remove manifest ID and return non-nil.
When FORCE is nil, signal if any desktop still has a live instance of ID."
  (setq id (etaf-desktop--validate-app-id id))
  (unless force
    (maphash
     (lambda (_desktop store)
       (maphash
        (lambda (_instance-id instance)
          (when (and (equal id (etaf-desktop--instance-app-id instance))
                     (not (memq (etaf-desktop--instance-status instance)
                                '(closed error))))
            (etaf-desktop--fail "Application has a live instance: %S" id)))
        (etaf-desktop--app-store-instances store)))
     etaf-desktop--app-stores))
  (remhash id etaf-desktop--apps))

(defun etaf-desktop-app (id)
  "Return a detached manifest plist for registered application ID."
  (let ((app (or (etaf-desktop--resolve-app id)
                 (etaf-desktop--fail "Unknown ETAF application: %S" id))))
    (etaf-desktop--app-plist app)))

(defun etaf-desktop-apps ()
  "Return detached manifests for all registered and discovered applications."
  (let ((seen (make-hash-table :test #'equal))
        explicit discovered)
    (maphash (lambda (id app)
               (puthash id t seen)
               (push (etaf-desktop--app-plist app) explicit))
             etaf-desktop--apps)
    (dolist (spec (etaf-app-list 'desktop))
      (let ((id (plist-get spec :id)))
        (when (and (not (gethash id seen)) (plist-get spec :session))
          (puthash id t seen)
          (push (etaf-desktop--app-plist
                 (etaf-desktop--manifest-from-etaf-app spec))
                discovered))))
    (let ((by-id (lambda (a b) (string< (format "%s" (plist-get a :id))
                                        (format "%s" (plist-get b :id))))))
      (append (sort explicit by-id)
              (sort discovered by-id)))))

(defun etaf-desktop-app-registered-p (id)
  "Return non-nil when application ID is registered or discovered."
  (and (etaf-desktop--resolve-app id) t))

(defun etaf-desktop--single-instance-app-p (app)
  "Return non-nil when APP declares no `multiple-instances' capability."
  (not (memq 'multiple-instances (etaf-desktop--app-capabilities app))))

(defun etaf-desktop--running-instance (store app-id)
  "Return APP-ID's newest instance in STORE that is neither closed nor failed."
  (let (found)
    (maphash
     (lambda (_id instance)
       (when (and (equal app-id (etaf-desktop--instance-app-id instance))
                  (not (memq (etaf-desktop--instance-status instance)
                             '(closed error))))
         (setq found instance)))
     (etaf-desktop--app-store-instances store))
    found))

(cl-defun etaf-desktop--launch-new-instance
    (desktop app store app-id instance-id options restore-data restore workspace)
  "Create one new APP-ID instance in DESKTOP and return its state plist."
  (let* ((id (or instance-id (etaf-desktop--next-instance-id store app-id)))
         (instances (etaf-desktop--app-store-instances store)))
    (when (gethash id instances)
      (etaf-desktop--fail "Application instance already exists: %S" id))
    (let ((instance (etaf-desktop--instance-create
                     :id id :app-id app-id :status 'launching
                     :options (copy-tree options) :state nil :windows nil
                     :error nil :restore-data restore-data)))
      (puthash id instance instances)
      (condition-case err
          (let* ((context (etaf-desktop--instance-context desktop instance))
                 (result (if (and (or restore restore-data)
                                  (etaf-desktop--app-restore app))
                             (funcall (etaf-desktop--app-restore app) context restore-data)
                           (if (etaf-desktop--app-open app)
                               (funcall (etaf-desktop--app-open app) context)
                             (list :title (etaf-desktop--app-title app)
                                   :workspace workspace))))
                 (ids (etaf-desktop--open-instance-windows desktop instance result app workspace)))
            (etaf-desktop--deactivate-other-instances store
                                                      (etaf-desktop--instance-id instance))
            (setf (etaf-desktop--instance-state instance)
                  (if (plist-member result :state)
                      (plist-get result :state)
                    (etaf-desktop--instance-state instance))
                  (etaf-desktop--instance-windows instance) ids
                  (etaf-desktop--instance-status instance) 'active
                  (etaf-desktop--instance-error instance) nil)
            (etaf-desktop--instance-plist instance))
        (error (etaf-desktop--record-instance-error desktop instance err))))))

(cl-defun etaf-desktop-launch
    (desktop app-id &key instance-id options restore-data restore workspace)
  "Launch APP-ID in DESKTOP and return its instance state plist."
  (let* ((desktop (etaf-desktop--controller desktop))
         (app (or (etaf-desktop--resolve-app (etaf-desktop--validate-app-id app-id))
                  (etaf-desktop--fail "Unknown ETAF application: %S" app-id)))
         (store (etaf-desktop--app-store desktop))
         (running (and (null instance-id)
                       (etaf-desktop--single-instance-app-p app)
                       (etaf-desktop--running-instance store app-id))))
    (if running
        (or (etaf-desktop-focus-instance desktop
                                         (etaf-desktop--instance-id running))
            (etaf-desktop--instance-plist running))
      (etaf-desktop--launch-new-instance
       desktop app store app-id instance-id options restore-data restore
       workspace))))

(defun etaf-desktop-instances (desktop)
  "Return detached application instance states for DESKTOP."
  (let (result)
    (maphash (lambda (_id instance) (push (etaf-desktop--instance-plist instance) result))
             (etaf-desktop--app-store-instances (etaf-desktop--app-store desktop)))
    (sort result (lambda (a b) (string< (format "%s" (plist-get a :id))
                                        (format "%s" (plist-get b :id)))))))

(defun etaf-desktop-instance (desktop id)
  "Return detached state for application instance ID in DESKTOP."
  (etaf-desktop--instance-plist (etaf-desktop--instance desktop id)))

(defun etaf-desktop-set-instance-state (desktop id state)
  "Set caller-owned application STATE for instance ID and return its state."
  (let ((instance (etaf-desktop--instance desktop id)))
    (setf (etaf-desktop--instance-state instance) state)
    state))

(defun etaf-desktop-focus-instance (desktop id)
  "Focus the first visible window belonging to application instance ID."
  (let ((instance (etaf-desktop--instance desktop id)))
    (unless (memq (etaf-desktop--instance-status instance) '(closed error))
      (let ((window (cl-find-if
                     (lambda (window-id)
                       (let ((state (condition-case nil
                                        (etaf-desktop-window-state desktop window-id)
                                      (etaf-desktop-error nil))))
                         (and state (plist-get state :visible))))
                     (etaf-desktop--instance-windows instance))))
        (if window
            (progn
              (etaf-desktop-focus-window desktop window)
              (etaf-desktop--deactivate-other-instances
               (etaf-desktop--app-store desktop) id)
              (setf (etaf-desktop--instance-status instance) 'active)
              (etaf-desktop--instance-plist instance))
          (setf (etaf-desktop--instance-status instance) 'suspended)
          (etaf-desktop--instance-plist instance))))))

(defun etaf-desktop-suspend-instance (desktop id)
  "Minimize all windows of instance ID and mark it suspended."
  (let ((instance (etaf-desktop--instance desktop id)))
    (dolist (window-id (copy-sequence (etaf-desktop--instance-windows instance)))
      (when (condition-case nil (etaf-desktop-window-state desktop window-id)
              (etaf-desktop-error nil))
        (etaf-desktop-minimize-window desktop window-id)))
    (setf (etaf-desktop--instance-status instance) 'suspended)
    (etaf-desktop--instance-plist instance)))

(defun etaf-desktop-restore-instance (desktop id)
  "Restore all windows of instance ID and focus it."
  (let ((instance (etaf-desktop--instance desktop id)))
    (dolist (window-id (copy-sequence (etaf-desktop--instance-windows instance)))
      (when (condition-case nil (etaf-desktop-window-state desktop window-id)
              (etaf-desktop-error nil))
        (etaf-desktop-restore-window desktop window-id)))
    (etaf-desktop-focus-instance desktop id)))

(defun etaf-desktop-close-instance (desktop id &optional reason)
  "Close application instance ID and release its windows."
  (let* ((desktop (etaf-desktop--controller desktop))
         (instance (etaf-desktop--instance desktop id))
         (app (etaf-desktop--resolve-app (etaf-desktop--instance-app-id instance)))
         (callback-error nil))
    (unless (eq (etaf-desktop--instance-status instance) 'closed)
      (setf (etaf-desktop--instance-status instance) 'closing)
      (when (and app (etaf-desktop--app-close app))
        (condition-case err
            (funcall (etaf-desktop--app-close app)
                     (etaf-desktop--instance-context desktop instance)
                     (or reason 'close))
          (error (setq callback-error (error-message-string err)))))
      (dolist (window-id (copy-sequence (etaf-desktop--instance-windows instance)))
        (when (etaf-desktop--window-for (etaf-desktop--state desktop) window-id)
          (etaf-desktop-close-window desktop window-id)))
      (setf (etaf-desktop--instance-status instance) (if callback-error 'error 'closed)
            (etaf-desktop--instance-error instance) callback-error))
    (etaf-desktop--instance-plist instance)))

;; Register application registry hooks on `etaf-desktop-state'.
(setq etaf-desktop--window-event-fn #'etaf-desktop--application-window-event
      etaf-desktop--close-instances-fn #'etaf-desktop--close-all-instances)

(provide 'etaf-desktop-apps)
;;; etaf-desktop-apps.el ends here
