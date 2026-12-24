;;; etaf-desktop-views.el --- Desktop surfaces, window chrome and settings modal -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Retained ETAF UI view surfaces for `etaf-desktop': controlled move/resize
;; Behaviors, window shell with error boundary, close-confirmation dialog,
;; taskbar, workspace bar, tiling divider overlays, launcher, switcher and
;; in-buffer settings modal.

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

(defconst etaf-desktop--settings-shortcuts
  '((:focus-next . "Focus next") (:focus-previous . "Focus previous")
    (:launcher . "Applications") (:switcher . "Window switcher")
    (:settings . "Settings") (:toggle-layout . "Toggle layout")
    (:split-window . "Split window") (:swap-window . "Swap windows")
    (:maximize-window . "Maximize") (:restore-window . "Restore")
    (:minimize-window . "Minimize") (:close-window . "Close window"))
  "Editable desktop shortcuts and their captions.")

;; ---------------------------------------------------------------------------
;; Controlled Window Move & Resize Behaviors
;; ---------------------------------------------------------------------------

(defun etaf-desktop--move-behavior (desktop id)
  "Construct a controlled move Behavior for window ID in DESKTOP."
  (etaf-draggable-controlled
   (lambda ()
     (let ((state (etaf-desktop-window-state desktop id)))
       (list :x (plist-get state :x) :y (plist-get state :y))))
   (lambda (next)
     (let ((window (etaf-desktop--window-for (etaf-desktop--state desktop) id))
           (x (plist-get next :x))
           (y (plist-get next :y)))
       (unless (and window (= x (etaf-desktop--window-x window))
                    (= y (etaf-desktop--window-y window)))
         (etaf-desktop-move-window desktop id x y))))
   :axis 'both :delta #'etaf-desktop--delta
   :on-start (lambda (_gesture)
               (etaf-desktop-focus-window desktop id))))

(defun etaf-desktop--resize-behavior (desktop id edge)
  "Construct a controlled resize Behavior for window ID on EDGE."
  (let ((state (etaf-desktop-window-state desktop id))
        origin identity
        (edges (pcase edge
                 ('top-left '(left top))
                 ('top-right '(right top))
                 ('bottom-left '(left bottom))
                 ('bottom-right '(right bottom))
                 (_ (list edge)))))
    (etaf-resizable-controlled
     (lambda ()
       (let ((current (etaf-desktop-window-state desktop id)))
         (list :x (plist-get current :x)
               :y (plist-get current :y)
               :width (plist-get current :width)
               :height (plist-get current :height))))
     (lambda (next)
       (etaf-desktop--set-window-geometry
        desktop id (plist-get next :x) (plist-get next :y)
        (plist-get next :width) (plist-get next :height)))
     :edges edges :delta #'etaf-desktop--delta
     :min-width (plist-get state :min-width)
     :max-width (plist-get state :max-width)
     :min-height (plist-get state :min-height)
     :max-height (plist-get state :max-height)
     :on-start (lambda (_gesture)
                 (let ((window (etaf-desktop--window-for
                                (etaf-desktop--state desktop) id)))
                   (setq origin (etaf-desktop--geometry window)
                         identity (etaf-desktop--window-x-source window)))
                 (etaf-desktop-focus-window desktop id))
     :on-end (lambda (_gesture) (setq origin nil identity nil))
     :on-cancel
     (lambda (gesture)
       (let ((saved origin) (source identity)
             (window (etaf-desktop--window-for (etaf-desktop--state desktop) id)))
         (setq origin nil identity nil)
         (when (and saved window (eq (plist-get gesture :reason) 'quit)
                    (eq source (etaf-desktop--window-x-source window))
                    (etaf-desktop--window-resizable window))
           (apply #'etaf-desktop--set-window-geometry desktop id saved)))))))

;; ---------------------------------------------------------------------------
;; Window Surface, Shell & Close Confirmation
;; ---------------------------------------------------------------------------

(defun etaf-desktop--window-shell-same-p (old new)
  "Return non-nil when window records OLD and NEW build the same shell."
  (or (eq old new)
      (and old new
           (cl-loop for accessor in '(etaf-desktop--window-view
                                      etaf-desktop--window-mode-source
                                      etaf-desktop--window-shown-source
                                      etaf-desktop--window-x-source
                                      etaf-desktop--window-y-source
                                      etaf-desktop--window-width-source
                                      etaf-desktop--window-height-source
                                      etaf-desktop--window-z-index-source)
                    always (eq (funcall accessor old) (funcall accessor new)))
           (cl-loop for accessor in '(etaf-desktop--window-id
                                      etaf-desktop--window-title
                                      etaf-desktop--window-min-width
                                      etaf-desktop--window-min-height
                                      etaf-desktop--window-max-width
                                      etaf-desktop--window-max-height
                                      etaf-desktop--window-movable
                                      etaf-desktop--window-resizable)
                    always (equal (funcall accessor old) (funcall accessor new))))))

(defun etaf-desktop--request-close-window (desktop id)
  "Close ID, or ask first through the in-buffer dialog when settings say so."
  (if (plist-get (etaf-desktop--settings desktop) :confirm-close)
      (etaf-set-value (etaf-desktop--controller-close-request-ref desktop) id)
    (etaf-desktop-close-window desktop id)))

(defun etaf-desktop--close-request (desktop)
  "Return the window id awaiting close confirmation in DESKTOP, or nil."
  (etaf-value (etaf-desktop--controller-close-request-ref desktop)))

(defun etaf-desktop--window-error-fallback (desktop id title info reset)
  "Return isolated error fallback View for window ID (TITLE) in DESKTOP."
  (let ((phase (or (plist-get info :phase) 'render))
        (message (error-message-string (plist-get info :error))))
    (etaf-node
     'column
     (list :width 'stretch :height 'stretch
           :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
           :role 'alert :aria-label (format "%s 渲染异常" title))
     (list
      (etaf-node 'text (list :font-weight 'bold
                             :color (etaf-theme-token :ui-danger-fg "#d1242f"))
                 (list (format "窗口异常：%s（%s）" title phase)))
      (etaf-node 'text (list :color (etaf-theme-token :ui-muted-fg "#6b7280"))
                 (list message))
      (etaf-node
       'row (list :item-gap '(ch 1))
       (list
        (etaf-node 'etaf-ui-button
                   (list :label "重试" :variant 'primary
                         :ref (intern (format "etaf-desktop-retry-%s" id))
                         :on-press reset)
                   nil)
        (etaf-node 'etaf-ui-button
                   (list :label "关闭窗口" :variant 'ghost
                         :ref (intern (format "etaf-desktop-error-close-%s" id))
                         :on-press (lambda ()
                                     (etaf-desktop-close-window desktop id)))
                   nil)))))))

(defun etaf-desktop--window-shell
    (desktop window active move resize-left resize-right resize-top resize-bottom
             resize-top-left resize-top-right resize-bottom-left resize-bottom-right)
  "Build WINDOW's ETAF UI shell with its retained geometry Behaviors."
  (let* ((id (etaf-desktop--window-id window))
         (settings (etaf-desktop--settings desktop))
         (title (or (etaf-desktop--window-title window) (format "%s" id)))
         (body (or (etaf-desktop--window-view window)
                   (etaf-desktop--frame-body title)))
         (resize-enabled (plist-get settings :resize-enabled))
         (can-resize (and resize-enabled (etaf-desktop--window-resizable window)))
         (mode (etaf-desktop--window-mode-source window))
         (move (and (etaf-desktop--window-movable window) move))
         (resize-pairs
          (when can-resize
            (delq nil
                  (list (and resize-left (cons 'left resize-left))
                        (and resize-right (cons 'right resize-right))
                        (and resize-top (cons 'top resize-top))
                        (and resize-bottom (cons 'bottom resize-bottom))
                        (and resize-top-left (cons 'top-left resize-top-left))
                        (and resize-top-right (cons 'top-right resize-top-right))
                        (and resize-bottom-left (cons 'bottom-left resize-bottom-left))
                        (and resize-bottom-right (cons 'bottom-right resize-bottom-right)))))))
    (etaf-node
     'etaf-ui-window
     (list :key id :id (format "%s" id) :ref (etaf-desktop--window-ref id)
           :chrome-ref (intern (format "etaf-desktop-chrome-%s" id))
           :controls-active active :title title :aria-label title
           :mode mode :visible (etaf-desktop--window-shown-source window)
           :title-font-size (etaf-desktop--type-ratio (plist-get settings :title-font-size))
           :content-font-size (etaf-desktop--type-ratio (plist-get settings :content-font-size))
           :font-family (plist-get settings :font-family)
           :drag-lock-modifier (plist-get settings :drag-lock-modifier)
           :x (etaf-desktop--window-x-source window)
           :y (etaf-desktop--window-y-source window)
           :width (etaf-desktop--window-width-source window)
           :height (etaf-desktop--window-height-source window)
           :z-index (etaf-desktop--window-z-index-source window)
           :min-width (list 'px (etaf-desktop--window-min-width window))
           :min-height (list 'lh (etaf-desktop--window-min-height window))
           :max-width (and (etaf-desktop--window-max-width window)
                           (list 'px (etaf-desktop--window-max-width window)))
           :max-height (and (etaf-desktop--window-max-height window)
                            (list 'lh (etaf-desktop--window-max-height window)))
           :resizable can-resize
           :resize-edges '(left right top bottom top-left top-right
                                bottom-left bottom-right)
           :full-bleed t
           :resize-refs
           (mapcar (lambda (edge)
                     (cons edge (intern (format "etaf-desktop-resize-%s-%s" id edge))))
                   '(top right bottom left top-left top-right bottom-right bottom-left))
           :move-use move :resize-use resize-pairs
           :on-minimize (lambda () (etaf-desktop-minimize-window desktop id))
           :on-maximize (lambda () (etaf-desktop-maximize-window desktop id))
           :on-restore (lambda () (etaf-desktop-restore-window desktop id))
           :on-close (lambda () (etaf-desktop--request-close-window desktop id))
           :on-focus (lambda ()
                       (unless (equal id (etaf-desktop-active-window desktop))
                         (etaf-desktop-focus-window desktop id))))
     (list
      (etaf-node
       'etaf-error-boundary
       (list :name id
             :fallback
             (lambda (info reset)
               (etaf-desktop--window-error-fallback desktop id title info reset)))
       (list body))))))

(etaf-define-component etaf-desktop--window-surface (&key desktop id)
  "Own one window's gesture Behaviors for its retained Component lifetime."
  :bindings ((active (etaf-computed
                      (lambda ()
                        (equal id (etaf-desktop--state-active-window
                                   (etaf-desktop--state desktop))))))
             (window (etaf-computed
                      (lambda ()
                        (etaf-desktop--window-for
                         (etaf-desktop--state desktop) id))
                      :test #'etaf-desktop--window-shell-same-p))
             (move (etaf-desktop--move-behavior desktop id))
             (resize-left (etaf-desktop--resize-behavior desktop id 'left))
             (resize-right (etaf-desktop--resize-behavior desktop id 'right))
             (resize-top (etaf-desktop--resize-behavior desktop id 'top))
             (resize-bottom (etaf-desktop--resize-behavior desktop id 'bottom))
             (resize-top-left (etaf-desktop--resize-behavior desktop id 'top-left))
             (resize-top-right (etaf-desktop--resize-behavior desktop id 'top-right))
             (resize-bottom-left (etaf-desktop--resize-behavior desktop id 'bottom-left))
             (resize-bottom-right (etaf-desktop--resize-behavior desktop id 'bottom-right)))
  :render
  (when-let* ((window (etaf-value window)))
    (etaf-desktop--window-shell desktop window active move
                                resize-left resize-right resize-top resize-bottom
                                resize-top-left resize-top-right
                                resize-bottom-left resize-bottom-right)))

(defun etaf-desktop--window-node (desktop window)
  "Return the keyed retained Component for WINDOW in DESKTOP."
  (etaf-node 'etaf-desktop--window-surface
             (list :key (etaf-desktop--window-id window)
                   :desktop desktop :id (etaf-desktop--window-id window))
             nil))

(etaf-define-component etaf-desktop--close-confirm-surface (&key desktop)
  "Ask whether to close the window awaiting confirmation in DESKTOP."
  :render
  (let ((id (etaf-desktop--close-request desktop)))
    (when id
      (let* ((window (cl-find id (etaf-desktop-windows desktop)
                              :key (lambda (plist) (plist-get plist :id))))
             (title (or (plist-get window :title) (format "%s" id)))
             (cancel (lambda ()
                       (etaf-set-value
                        (etaf-desktop--controller-close-request-ref desktop) nil)))
             (confirm (lambda ()
                        (funcall cancel)
                        (when (etaf-desktop--window-for
                               (etaf-desktop--state desktop) id)
                          (etaf-desktop-close-window desktop id)))))
        (etaf-node
         'etaf-ui-dialog
         (list :open t :title "Close window?" :width '(ch 60) :height '(lh 8)
               :close-label nil :on-close cancel)
         (list (etaf-node 'etaf-ui-label
                          (list :text (format "“%s” will close. Unsaved work in it is lost."
                                              title)
                                :wrap-mode 'word)
                          nil))
         (list (cons 'footer
                     (list
                      (etaf-node 'etaf-ui-button
                                 (list :label "Cancel" :variant 'secondary
                                       :ref (etaf-desktop--ref desktop "etaf-desktop-close-cancel")
                                       :on-press cancel)
                                 nil)
                      (etaf-node 'etaf-ui-button
                                 (list :label "Close window" :variant 'primary
                                       :ref (etaf-desktop--ref desktop "etaf-desktop-close-confirm")
                                       :on-press confirm)
                                 nil)))))))))

;; ---------------------------------------------------------------------------
;; Taskbar, Workspace Bar, Splitter Overlays, Launcher & Switcher
;; ---------------------------------------------------------------------------

(defun etaf-desktop--taskbar-key (id grouping)
  "Return the taskbar key for window ID according to GROUPING."
  (let ((id (cond ((null id) "")
                  ((stringp id) id)
                  ((symbolp id) (symbol-name id))
                  (t (format "%s" id)))))
    (if (and (eq grouping 'application)
             (string-match "\\`\\([^/]+\\)/" id))
        (match-string 1 id)
      id)))

(defun etaf-desktop--taskbar-items (windows grouping)
  "Build taskbar item plists from WINDOWS according to GROUPING."
  (let ((groups nil))
    (dolist (window windows)
      (let* ((key (etaf-desktop--taskbar-key
                   (etaf-desktop--window-id window) grouping))
             (entry (assoc key groups)))
        (if entry
            (setcdr entry (append (cdr entry) (list window)))
          (setq groups (append groups (list (cons key (list window))))))))
    (mapcar
     (lambda (group)
       (let* ((key (car group))
              (members (cdr group))
              (first (car members))
              (label (if (eq grouping 'application)
                         (or (and (etaf-desktop-app-registered-p key)
                                  (plist-get (etaf-desktop-app key) :title))
                             key)
                       (or (etaf-desktop--window-title first) key))))
         (list :key key
               :ref (etaf-desktop--window-ref (format "taskbar-%s" key))
               :label (format "%s" label)
               :state (etaf-desktop--taskbar-state-source members)
               :window-id (etaf-desktop--window-id first))))
     groups)))

(defun etaf-desktop--taskbar-node (desktop state active)
  "Project STATE's taskbar membership with a live ACTIVE selection source."
  (let* ((grouping (plist-get (etaf-desktop--settings desktop) :taskbar-grouping))
         (items (etaf-desktop--taskbar-items (etaf-desktop--state-windows state) grouping)))
    (etaf-node 'etaf-desktop-taskbar
               (list :items items
                     :ref-prefix (concat (etaf-desktop--controller-token desktop) "-")
                     :active active
                     :on-select (lambda (id)
                                  (let ((target (or (plist-get
                                                     (cl-find id items
                                                              :key (lambda (item)
                                                                     (plist-get item :key))
                                                              :test #'equal)
                                                     :window-id)
                                                    id)))
                                    (etaf-desktop-focus-window desktop target)))
                     :on-launch (lambda () (etaf-desktop-toggle-launcher desktop)))
               nil)))

(defun etaf-desktop--workspace-node (desktop state status)
  "Project STATE's workspace controls with a live focused-window STATUS."
  (etaf-node 'etaf-desktop-workspace-bar
             (list :ref-prefix (concat (etaf-desktop--controller-token desktop) "-")
                   :workspaces (etaf-desktop--state-workspaces state)
                   :active (etaf-desktop--state-active-workspace-source state)
                   :status status
                   :layout-label (etaf-desktop--controller-layout-label-ref desktop)
                   :layout-action
                   (lambda ()
                     (etaf-desktop-toggle-layout-mode
                      desktop (etaf-desktop--state-active-workspace state)))
                   :settings-label "Settings"
                   :settings-action
                   (lambda () (etaf-desktop-toggle-settings desktop))
                   :on-select
                   (lambda (workspace)
                     (etaf-desktop-switch-workspace desktop workspace)))
             nil))

(defun etaf-desktop--splitter-ratio-change (desktop workspace path divider gesture)
  "Apply one controlled SPLITTER GESTURE to the layout ratio at PATH."
  (let* ((phase (plist-get gesture :phase))
         (current (lambda ()
                    (list (etaf-value (etaf-desktop--layout-divider-ratio divider))
                          (etaf-value (etaf-desktop--layout-divider-span divider))
                          (etaf-desktop--layout-divider-extent divider))))
         (stored (etaf-desktop--controller-divider-drag-origin desktop)))
    (when (eq phase 'start)
      (setq stored (cons divider (funcall current)))
      (setf (etaf-desktop--controller-divider-drag-origin desktop) stored))
    (when (memq phase '(move end))
      (let* ((orientation (etaf-desktop--layout-divider-orientation divider))
             (origin (if (eq (car-safe stored) divider)
                         (cdr stored)
                       (funcall current)))
             (delta (etaf-desktop--delta gesture))
             (offset (if (eq orientation 'horizontal) (car delta) (cdr delta)))
             (span (max 2 (nth 1 origin)))
             (requested (* (car origin) span))
             (extent (if (> (abs (- (nth 2 origin) requested)) 0.500001)
                         (nth 2 origin) requested))
             (next (if (zerop offset)
                       (car origin)
                     (/ (float (max 1 (min (1- span) (+ extent offset)))) span))))
        (etaf-desktop-layout-resize-split desktop path next workspace)))
    (when (and (eq phase 'cancel) (eq (car-safe stored) divider))
      (etaf-desktop-layout-resize-split desktop path (cadr stored) workspace))
    (when (memq phase '(end cancel))
      (setf (etaf-desktop--controller-divider-drag-origin desktop) nil))))

(defun etaf-desktop--splitter-overlays (desktop workspace)
  "Return the divider overlays for every split WORKSPACE has allocated."
  (mapcar
   (lambda (entry)
     (let ((path (car entry))
           (divider (cdr entry)))
       (etaf-node
        'etaf-desktop-splitter
        (list :key (format "desktop-splitter-%S-%S" workspace path)
              :orientation (etaf-desktop--layout-divider-orientation divider)
              :class "etaf-desktop-layout-splitter"
              :overlay t
              :overlay-rect
              (list :left (etaf-desktop--layout-divider-left divider)
                    :top (etaf-desktop--layout-divider-top divider)
                    :width (etaf-desktop--layout-divider-width divider)
                    :height (etaf-desktop--layout-divider-height divider))
              :z-index 0
              :visible (etaf-desktop--layout-divider-shown divider)
              :divider-content (etaf-desktop--layout-divider-content divider)
              :on-change
              (lambda (gesture)
                (etaf-desktop--splitter-ratio-change
                 desktop workspace path divider gesture)))
        nil)))
   (etaf-desktop--layout-dividers desktop workspace)))

(defun etaf-desktop--launcher-item (desktop app instances)
  "Build one launcher item plist for APP given live INSTANCES in DESKTOP."
  (let* ((id (plist-get app :id))
         (title (or (plist-get app :title) (format "%s" id)))
         (icon (plist-get app :icon))
         (running
          (cl-remove-if-not
           (lambda (instance)
             (and (equal (plist-get instance :app-id) id)
                  (memq (plist-get instance :status) '(active inactive suspended))))
           instances))
         (windows (apply #'+ (mapcar (lambda (instance)
                                       (length (plist-get instance :windows)))
                                     running))))
    (list :key id
          :ref (etaf-desktop--ref desktop (format "etaf-desktop-launcher-%s" id))
          :label (if (and (stringp icon) (not (string-empty-p icon)))
                     (concat icon " " title)
                   title)
          :state (and running 'active)
          :description
          (cond ((null running) "Not running")
                ((= windows 1) "Running · 1 window")
                (t (format "Running · %d windows" windows))))))

(defun etaf-desktop--launcher-node (desktop)
  "Build the controlled application launcher for DESKTOP."
  (when (etaf-desktop-launcher-open-p desktop)
    (let* ((instances (etaf-desktop-instances desktop))
           (items (mapcar (lambda (app)
                            (etaf-desktop--launcher-item desktop app instances))
                          (etaf-desktop-apps))))
      (etaf-node 'etaf-desktop-launcher
                 (list :open (etaf-desktop--controller-launcher-ref desktop)
                       :items items
                       :on-select
                       (lambda (app-id)
                         (etaf-desktop-launch desktop app-id)
                         (etaf-desktop-close-launcher desktop))
                       :on-close (lambda () (etaf-desktop-close-launcher desktop)))
                 nil))))

(defun etaf-desktop--switcher-node (desktop state)
  "Build the controlled window switcher for DESKTOP and STATE."
  (when (etaf-desktop-switcher-open-p desktop)
    (let ((items
           (mapcar (lambda (window)
                     (list :key (etaf-desktop--window-id window)
                           :ref (etaf-desktop--window-ref
                                 (format "switcher-%s"
                                         (etaf-desktop--window-id window)))
                           :label (or (etaf-desktop--window-title window)
                                      (format "%s" (etaf-desktop--window-id window)))
                           :state (when (equal (etaf-desktop--window-id window)
                                               (etaf-desktop--state-active-window state))
                                    'active)))
                   (etaf-desktop--state-windows state))))
      (etaf-node 'etaf-desktop-switcher
                 (list :open (etaf-desktop--controller-switcher-ref desktop)
                       :selected (etaf-desktop--state-active-window state)
                       :items items
                       :on-select (lambda (id)
                                    (etaf-desktop-focus-window desktop id)
                                    (etaf-desktop-close-switcher desktop))
                       :on-close (lambda () (etaf-desktop-close-switcher desktop)))
                 nil))))

;; ---------------------------------------------------------------------------
;; Settings Dialog & Retained Shell Surfaces
;; ---------------------------------------------------------------------------

(defun etaf-desktop--theme-token (key &optional transform)
  "Return the deferred Desktop Theme value for shell token KEY."
  (etaf-theme-token key (plist-get (etaf-desktop-theme-tokens 'light) key)
                    transform))

(defconst etaf-desktop--settings-sections
  '((appearance . "Appearance") (layout . "Layout")
    (behavior . "Behavior") (shortcuts . "Shortcuts"))
  "Settings dialog sections in tab order.")

(defun etaf-desktop--settings-fields (section)
  "Return the (KIND KEY LABEL . PROPS) field specs of settings SECTION."
  (pcase section
    ('appearance
     `((etaf-ui-select :theme "Theme" :options
                    ((system . "System")
                     ,@(mapcar (lambda (theme)
                                 (cons (plist-get theme :name)
                                       (plist-get theme :label)))
                               (etaf-desktop-themes))))
       (etaf-text-input :accent-color "Accent color" :placeholder "Theme accent")
       (etaf-text-input :font-family "Font family" :placeholder "Emacs default")
       (etaf-ui-button :title-font-size "Title font size")
       (etaf-ui-button :content-font-size "Content font size")))
    ('layout
     '((etaf-ui-select :layout-mode "Window layout" :options
                    ((floating . "Floating") (tiling . "Tiling")
                     (master-stack . "Master and stack") (monocle . "Monocle")))
       (etaf-ui-number-input :tile-outer-gap "Outer gap" :min 0 :max 4)
       (etaf-ui-number-input :tile-inner-gap "Inner gap" :min 1 :max 4)))
    ('behavior
     '((etaf-ui-select :drag-lock-modifier "Drag lock modifier" :options
                    ((shift . "Shift") (control . "Control")
                     (meta . "Meta") (super . "Super") (hyper . "Hyper")))
       (etaf-ui-switch :resize-enabled "Allow window resizing")
       (etaf-ui-switch :confirm-close "Confirm before closing")
       (etaf-ui-select :taskbar-grouping "Taskbar grouping" :options
                    ((window . "Every window") (application . "By application")))))
    ('shortcuts
     (mapcar (lambda (entry) (list 'etaf-text-input (car entry) (cdr entry)))
             etaf-desktop--settings-shortcuts))))

(defun etaf-desktop--settings-field-nodes (desktop section field value)
  "Return the label and control nodes of FIELD showing VALUE in SECTION."
  (let* ((kind (nth 0 field)) (key (nth 1 field)) (label (nth 2 field))
         (extra (nthcdr 3 field))
         (on-change
          (lambda (next)
            (if (eq section 'shortcuts)
                (etaf-desktop--set-keybinding desktop key next)
              (etaf-desktop-set-setting
               desktop key (if (and (memq key '(:font-family :accent-color))
                                    (stringp next) (string-empty-p next))
                               nil next))))))
    (list
     (etaf-node 'etaf-ui-label (list :key (format "%s-label" key) :text label
                                  :variant 'muted :wrap-mode 'none)
                nil)
     (if (memq key '(:title-font-size :content-font-size))
         (etaf-node
          'etaf-ui-button
          (list :key key :variant 'ghost :disabled (null value)
                :label (if value
                           (format "%s px · Use Emacs default" value)
                         "Emacs default")
                :aria-label (format "Use Emacs default for %s" (downcase label))
                :on-press (lambda () (etaf-desktop-set-setting desktop key nil)))
          nil)
       (etaf-node
        kind
        (append
         (list :key key)
         (pcase kind
           ('etaf-ui-switch (list :checked (and value t) :label (if value "On" "Off")))
           ('etaf-text-input (list :value (or value "") :label label :hide-label t))
           (_ (list :value value :label label :hide-label t)))
         (list :on-change on-change)
         extra)
        nil)))))

(defun etaf-desktop--settings-height (section fields)
  "Return the `(lh N)' dialog height fitting SECTION's FIELDS."
  (let* ((rows (max 1 (1- (* 2 (if (eq section 'shortcuts)
                                   (ceiling (length fields) 2)
                                 (length fields)))))))
    (list 'lh (+ rows 9))))

(defun etaf-desktop--settings-grid (desktop section)
  "Return DESKTOP's labelled field grid for the active settings SECTION."
  (let* ((settings
          (let ((settings (etaf-desktop--settings desktop)))
            (etaf-value (etaf-desktop--controller-layout-label-ref desktop))
            (plist-put settings :layout-mode (etaf-desktop-layout-mode desktop))))
         (bindings (plist-get settings :keybindings))
         (fields (etaf-desktop--settings-fields section))
         (shortcuts (eq section 'shortcuts)))
    (etaf-node
     'grid (list :class "etaf-desktop-settings-fields" :width 'stretch
                 :grid-template-columns (if shortcuts
                                            '((ch 16) (fr 1) (ch 16) (fr 1))
                                          '((ch 18) (fr 1)))
                 :column-gap '(ch 2) :row-gap '(lh 1)
                 :align-items 'center)
     (mapcan
      (lambda (field)
        (let* ((key (nth 1 field))
               (value (plist-get (if shortcuts bindings settings) key))
               (value (if (and (eq key :theme) (memq value '(light dark)))
                          (plist-get (etaf-desktop--theme-entry value) :name)
                        value)))
          (etaf-desktop--settings-field-nodes desktop section field value)))
      fields))))

(etaf-define-component etaf-desktop--settings-panel (&key desktop)
  "Render DESKTOP's settings with retained tabs and one active field grid."
  :bindings
  ((controller (etaf-prop 'desktop))
   (section (etaf-ref 'appearance))
   (tab-actions
    (mapcar
     (lambda (entry)
       (let ((key (car entry)))
         (cons key (lambda () (etaf-set-value section key)))))
     etaf-desktop--settings-sections))
   (close-settings
    (lambda () (etaf-desktop-close-settings (etaf-value controller))))
   (reset-settings
    (lambda () (etaf-desktop-reset-settings (etaf-value controller)))))
  :render
  (when (etaf-desktop-settings-open-p desktop)
    (etaf-view
     (etaf-ui-dialog
      :open t :title "Desktop Settings" :width '(ch 76)
      :height (let ((active (etaf-value section)))
                (etaf-desktop--settings-height
                 active (etaf-desktop--settings-fields active)))
      :close-label "Done" :on-close close-settings
      (etaf-ui-tabs
       :items (mapcar (lambda (entry)
                        (list :key (car entry)
                              :label (cdr entry)
                              :ref (etaf-desktop--ref
                                    desktop (format "settings-tab-%s" (car entry)))))
                      etaf-desktop--settings-sections)
       :active (etaf-value section)
       :on-change (lambda (key) (funcall (alist-get key tab-actions))))
      (expr (etaf-desktop--settings-grid desktop (etaf-value section)))
      (etaf-ui-label
       :text (pcase (etaf-value section)
               ('layout "Gaps use character widths across and text rows down.")
               ('shortcuts "Keys apply while the desktop is active.")
               (_ "Changes are saved with your desktop session."))
       :variant 'muted)
      (slot :name 'footer
       (etaf-ui-button :label "Reset settings" :variant 'ghost
                    :aria-label "Reset settings" :on-press reset-settings))))))

(defun etaf-desktop--settings-node (desktop)
  "Render DESKTOP's settings through its retained section controller."
  (etaf-node 'etaf-desktop--settings-panel (list :desktop desktop) nil))

(etaf-define-component etaf-desktop--workspace-surface (&key desktop)
  "Keep focus-dependent workspace controls independent of window membership."
  :bindings
  ((controller (etaf-prop 'desktop))
   (status
    (etaf-computed
     (lambda ()
       (let* ((state (etaf-desktop--state (etaf-value controller)))
              (id (etaf-desktop--state-active-window state))
              (window (and id (etaf-desktop--window-for state id))))
         (when window
           (or (etaf-desktop--window-title window) (format "%s" id)))))
     :test #'equal)))
  :render
  (etaf-desktop--workspace-node desktop (etaf-desktop--state desktop) status))

(etaf-define-component etaf-desktop--taskbar-surface (&key desktop)
  "Project taskbar selection independently of the desktop canvas."
  :bindings
  ((controller (etaf-prop 'desktop))
   (active
    (etaf-computed
     (lambda ()
       (let ((desktop (etaf-value controller)))
         (etaf-desktop--taskbar-key
          (etaf-desktop--state-active-window (etaf-desktop--state desktop))
          (plist-get (etaf-value (etaf-desktop--controller-settings-ref desktop))
                     :taskbar-grouping))))
     :test #'equal)))
  :render
  (etaf-desktop--taskbar-node desktop (etaf-desktop--state desktop) active))

(etaf-define-component etaf-desktop--launcher-surface (&key desktop)
  "Project the launcher so opening it re-renders only this surface."
  :render (etaf-desktop--launcher-node desktop))

(etaf-define-component etaf-desktop--switcher-surface (&key desktop)
  "Project switcher focus only while the switcher is visible."
  :render (etaf-desktop--switcher-node desktop (etaf-desktop--state desktop)))

(provide 'etaf-desktop-views)
;;; etaf-desktop-views.el ends here
