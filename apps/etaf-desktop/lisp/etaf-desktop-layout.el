;;; etaf-desktop-layout.el --- Floating and tiling desktop layout policy -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public layout policy operations (`floating', `tiling', `master-stack',
;; `monocle') for `etaf-desktop'.  Synchronizes membership with open windows,
;; applies tree allocations through retained window and divider cells, and
;; coordinates settings and publication with layout refresh.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-desktop-state)
(require 'etaf-desktop-layout-tree)

(defun etaf-desktop-layout-sync (desktop &optional workspace)
  "Synchronize layout membership with DESKTOP's current windows."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (layout (etaf-desktop--layout-state-for desktop))
         (targets (or (and workspace (list workspace))
                      (etaf-desktop--state-workspaces state))))
    (when workspace (etaf-desktop--assert-workspace state workspace))
    (setf (etaf-desktop--layout-state-workspaces layout)
          (cl-remove-if-not
           (lambda (entry)
             (member (car entry) (etaf-desktop--state-workspaces state)))
           (etaf-desktop--layout-state-workspaces layout)))
    (dolist (name targets)
      (let* ((policy (etaf-desktop--layout-ensure-workspace desktop name))
             (known
              (cl-remove-if-not
               (lambda (id)
                 (let ((window (etaf-desktop--window-for state id)))
                   (and window
                        (etaf-desktop--window-visible window)
                        (not (etaf-desktop--window-minimized window)))))
               (etaf-desktop--layout-workspace-ids state name)))
             (tree-ids nil)
             (floating (etaf-desktop--layout-workspace-floating policy))
             (pending (etaf-desktop--layout-workspace-pending policy)))
        (setf (etaf-desktop--layout-workspace-tree policy)
              (etaf-desktop--layout-clean-tree
               (etaf-desktop--layout-workspace-tree policy) known))
        (setq tree-ids
              (etaf-desktop--layout-tree-leaves
               (etaf-desktop--layout-workspace-tree policy)))
        (setq floating (cl-remove-if-not (lambda (id) (member id known)) floating))
        (setq pending (cl-remove-if-not (lambda (id) (member id known)) pending))
        (dolist (id known)
          (unless (or (member id tree-ids) (member id floating))
            (push id floating)
            (push id pending)))
        (setf (etaf-desktop--layout-workspace-floating policy)
              (delete-dups floating)
              (etaf-desktop--layout-workspace-pending policy)
              (delete-dups pending))))
    desktop))

(defun etaf-desktop--layout-tile-pending (desktop workspace)
  "Move newly opened pending windows into WORKSPACE's active tree."
  (let* ((state (etaf-desktop--state desktop))
         (workspace (or workspace
                        (etaf-desktop--state-active-workspace state)))
         (policy (etaf-desktop--layout-ensure-workspace desktop workspace))
         (tree (etaf-desktop--layout-workspace-tree policy))
         (pending (etaf-desktop--layout-workspace-pending policy))
         (mode (etaf-desktop--layout-workspace-mode policy)))
    (if (eq mode 'master-stack)
        (let* ((ids (append (etaf-desktop--layout-tree-leaves tree) pending))
               (visible (etaf-desktop--layout-all-visible-ids state workspace)))
          (setq ids (cl-remove-if-not (lambda (id) (member id visible)) ids))
          (when (or pending
                    (and (etaf-desktop--layout-split-p tree)
                         (not (eq (nth 1 tree) 'horizontal))))
            (let ((next (etaf-desktop--layout-master-tree (delete-dups ids))))
              (when (and (etaf-desktop--layout-split-p tree)
                         (eq (nth 1 tree) 'horizontal)
                         (etaf-desktop--layout-split-p next))
                (setf (nth 2 next) (nth 2 tree)))
              (setq tree next)))
          (setf (etaf-desktop--layout-workspace-tree policy) tree
                (etaf-desktop--layout-workspace-floating policy) nil
                (etaf-desktop--layout-workspace-pending policy) nil)
          tree)
      (dolist (id pending)
        (when (and (etaf-desktop--window-for state id)
                   (not (member id (etaf-desktop--layout-tree-leaves tree))))
          (setq tree (if tree
                         (etaf-desktop--layout-split-node
                          'vertical 0.5 tree (etaf-desktop--layout-leaf id))
                       (etaf-desktop--layout-leaf id))))
        (setf (etaf-desktop--layout-workspace-floating policy)
              (delete id (etaf-desktop--layout-workspace-floating policy))))
      (setf (etaf-desktop--layout-workspace-tree policy) tree
            (etaf-desktop--layout-workspace-pending policy) nil)
      tree)))

(defun etaf-desktop-layout-refresh (desktop &optional workspace)
  "Synchronize and, when needed, apply DESKTOP's WORKSPACE layout."
  (let* ((desktop (etaf-desktop--controller desktop))
         (workspace (or workspace
                        (etaf-desktop--state-active-workspace
                         (etaf-desktop--state desktop)))))
    (unless etaf-desktop--layout-refreshing
      (let ((etaf-desktop--layout-refreshing t))
        (etaf-desktop-layout-sync desktop workspace)
        (let ((mode (etaf-desktop-layout-mode desktop workspace)))
          (when (memq mode '(tiling master-stack monocle))
            (etaf-desktop--layout-tile-pending desktop workspace)
            (etaf-desktop-layout-apply desktop workspace)))))
    desktop))

(defun etaf-desktop-layout-mode (desktop &optional workspace)
  "Return DESKTOP's layout mode for WORKSPACE."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop--layout-workspace-mode
     (etaf-desktop--layout-ensure-workspace desktop workspace))))

(defun etaf-desktop--layout-label (desktop workspace)
  "Return the workspace bar label for DESKTOP's WORKSPACE layout mode."
  (pcase (etaf-desktop-layout-mode desktop workspace)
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

(defun etaf-desktop--publish (desktop state)
  "Publish a detached structural STATE and refresh DESKTOP's layout policy."
  (etaf-call-with-batch
   (lambda ()
     (etaf-desktop--publish-core desktop state)
     (etaf-desktop-layout-refresh desktop)))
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

(defun etaf-desktop-layout-tree (desktop &optional workspace)
  "Return a detached layout tree for DESKTOP's WORKSPACE."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop--layout-copy-tree
     (etaf-desktop--layout-workspace-tree
      (etaf-desktop--layout-ensure-workspace desktop workspace)))))

(defun etaf-desktop--layout-swap-windows (desktop first second)
  "Exchange FIRST and SECOND leaves without changing membership policy."
  (let* ((workspace (etaf-desktop-active-workspace desktop))
         (policy (etaf-desktop--layout-ensure-workspace desktop workspace)))
    (cl-labels
        ((swap (node)
           (if (etaf-desktop--layout-leaf-p node)
               (etaf-desktop--layout-leaf
                (cond ((equal (nth 1 node) first) second)
                      ((equal (nth 1 node) second) first)
                      (t (nth 1 node))))
             (etaf-desktop--layout-split-node
              (nth 1 node) (nth 2 node)
              (swap (nth 3 node)) (swap (nth 4 node))))))
      (setf (etaf-desktop--layout-workspace-tree policy)
            (swap (etaf-desktop--layout-workspace-tree policy))))
    (etaf-desktop-layout-apply desktop workspace)))

(defun etaf-desktop-layout-set-tree (desktop tree &optional workspace)
  "Set WORKSPACE's detached layout TREE and apply it."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop-layout-sync desktop workspace)
    (etaf-desktop--layout-validate-tree desktop workspace tree)
    (let* ((policy (etaf-desktop--layout-ensure-workspace desktop workspace))
           (leaves (etaf-desktop--layout-tree-leaves tree))
           (known (etaf-desktop--layout-workspace-ids state workspace)))
      (setf (etaf-desktop--layout-workspace-tree policy)
            (etaf-desktop--layout-copy-tree tree)
            (etaf-desktop--layout-workspace-floating policy)
            (cl-remove-if (lambda (id) (member id leaves))
                          (copy-sequence known))
            (etaf-desktop--layout-workspace-pending policy) nil)
      (etaf-desktop-layout-apply desktop workspace)
      (etaf-desktop-layout-tree desktop workspace))))

(defun etaf-desktop-layout-floating-windows (desktop &optional workspace)
  "Return floating window IDs for DESKTOP's WORKSPACE."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop-layout-sync desktop workspace)
    (copy-sequence
     (etaf-desktop--layout-workspace-floating
      (etaf-desktop--layout-ensure-workspace desktop workspace)))))

(defun etaf-desktop--layout-commit-batch
    (desktop state workspace policy mode tree active
             rectangles dividers paths table reset-maximized structural)
  "Write RECTANGLES and DIVIDERS into retained cells for WORKSPACE."
  (ignore policy)
  (etaf-call-with-batch
   (lambda ()
     (when reset-maximized
       (dolist (window (etaf-desktop--state-windows state))
         (when (and (equal workspace (etaf-desktop--window-workspace window))
                    (etaf-desktop--window-maximized window))
           (etaf-desktop--restore-normal-geometry window))))
     (dolist (rectangle rectangles)
       (pcase-let ((`(,id ,x ,y ,width ,height) rectangle))
         (let ((window (etaf-desktop--window-for state id)))
           (when (and window (not (etaf-desktop--window-maximized window)))
             (etaf-desktop--place-window window x y width height)))))
     (when (and (eq mode 'monocle) active
                (member active (etaf-desktop--layout-tree-leaves tree)))
       (let ((window (etaf-desktop--window-for state active)))
         (when window (etaf-desktop--raise state window))))
     (dolist (fact dividers)
       (etaf-desktop--layout-write-divider
        (etaf-desktop--layout-divider-for desktop workspace (car fact)) fact))
     (maphash (lambda (path divider)
                (unless (member path paths)
                  (setf (etaf-value (etaf-desktop--layout-divider-visible
                                     divider))
                        nil)))
              table)
     (when structural
       (let (stale)
         (maphash (lambda (path _divider)
                    (unless (member path paths) (push path stale)))
                  table)
         (dolist (path stale) (remhash path table)))
       (etaf-desktop--update desktop #'ignore t)))))

(defun etaf-desktop--layout-apply
    (desktop workspace reset-maximized force-publication)
  "Apply DESKTOP's WORKSPACE layout and return its rectangles."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop-layout-sync desktop workspace)
    (let* ((policy (etaf-desktop--layout-ensure-workspace desktop workspace))
           (mode (etaf-desktop--layout-workspace-mode policy))
           (tree (etaf-desktop--layout-workspace-tree policy))
           (canvas-width (etaf-desktop--canvas-width-value desktop))
           (canvas-height (etaf-desktop--canvas-height-value desktop))
           (spacing (etaf-desktop--layout-spacing desktop))
           (canvas-rect
            (etaf-desktop--layout-canvas-rect desktop state tree spacing mode))
           (active (etaf-desktop--state-active-window state))
           (rectangles
            (cond
             ((eq mode 'floating) nil)
             ((eq mode 'monocle)
              (mapcar (lambda (id) (cons id canvas-rect))
                      (etaf-desktop--layout-tree-leaves tree)))
             (t (and tree (apply #'etaf-desktop--layout-rectangles
                                 state tree spacing canvas-rect)))))
           (dividers
            (when (memq mode '(tiling master-stack))
              (apply #'etaf-desktop--layout-divider-facts
                     state tree spacing canvas-rect)))
           (paths (mapcar #'car dividers))
           (table (etaf-desktop--layout-workspace-dividers policy))
           (structural (or force-publication
                           (cl-some
                            (lambda (fact)
                              (let ((divider (gethash (car fact) table)))
                                (or (null divider)
                                    (not (eq (nth 1 fact)
                                             (etaf-desktop--layout-divider-orientation
                                              divider))))))
                            dividers)))
           (result
            (mapcar
             (lambda (rectangle)
               (let ((window (etaf-desktop--window-for state (car rectangle))))
                 (if (and (not reset-maximized) window
                          (etaf-desktop--window-maximized window))
                     (list (car rectangle) 0 0 canvas-width canvas-height)
                   rectangle)))
             rectangles)))
      (etaf-desktop--layout-commit-batch
       desktop state workspace policy mode tree active
       rectangles dividers paths table reset-maximized structural)
      result)))

(defun etaf-desktop-layout-apply (desktop &optional workspace)
  "Apply DESKTOP's current layout to WORKSPACE and return its rectangles."
  (etaf-desktop--layout-apply desktop workspace nil nil))

(defun etaf-desktop-toggle-layout-mode (desktop &optional workspace)
  "Switch DESKTOP's WORKSPACE between `floating' and `tiling'."
  (let* ((desktop (etaf-desktop--controller desktop))
         (current (etaf-desktop-layout-mode desktop workspace)))
    (etaf-desktop-set-layout-mode
     desktop (cond ((eq current 'floating) 'tiling)
                   ((eq current 'tiling) 'floating)
                   (t 'tiling))
     workspace)
    desktop))

(defun etaf-desktop-set-layout-mode (desktop mode &optional workspace)
  "Set DESKTOP's WORKSPACE layout MODE and apply it."
  (unless (etaf-desktop--layout-valid-mode-p mode)
    (etaf-desktop--fail "Unknown desktop layout mode: %S" mode))
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop-layout-sync desktop workspace)
    (let* ((policy (etaf-desktop--layout-ensure-workspace desktop workspace))
           (tree (etaf-desktop--layout-workspace-tree policy))
           (ids (etaf-desktop--layout-all-visible-ids state workspace))
           (leaves (etaf-desktop--layout-tree-leaves tree))
           (previous-mode (etaf-desktop--layout-workspace-mode policy)))
      (when (memq mode '(tiling master-stack monocle))
        (dolist (id ids)
          (unless (member id leaves)
            (setq tree (if tree
                           (etaf-desktop--layout-split-node
                            'vertical 0.5 tree (etaf-desktop--layout-leaf id))
                         (etaf-desktop--layout-leaf id)))))
        (setf (etaf-desktop--layout-workspace-tree policy)
              (if (eq mode 'master-stack)
                  (etaf-desktop--layout-master-tree ids)
                tree)
              (etaf-desktop--layout-workspace-floating policy) nil
              (etaf-desktop--layout-workspace-pending policy) nil))
      (setf (etaf-desktop--layout-workspace-mode policy) mode)
      (etaf-call-with-batch
       (lambda ()
         (etaf-desktop--sync-layout-label desktop workspace)
         (etaf-desktop--layout-apply desktop workspace
                                     (not (eq previous-mode mode))
                                     nil)))
      mode)))

(defun etaf-desktop-layout-tile-window (desktop id &optional workspace)
  "Add window ID to WORKSPACE's tiling tree and apply the layout."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--layout-window state id))
         (workspace (or workspace (etaf-desktop--window-workspace window))))
    (etaf-desktop--assert-workspace state workspace)
    (unless (equal workspace (etaf-desktop--window-workspace window))
      (etaf-desktop--fail "Window %S is not in workspace %S" id workspace))
    (etaf-desktop-layout-sync desktop workspace)
    (let* ((policy (etaf-desktop--layout-ensure-workspace desktop workspace))
           (tree (etaf-desktop--layout-workspace-tree policy)))
      (unless (member id (etaf-desktop--layout-tree-leaves tree))
        (setf (etaf-desktop--layout-workspace-tree policy)
              (if tree
                  (etaf-desktop--layout-split-node
                   'vertical 0.5 tree (etaf-desktop--layout-leaf id))
                (etaf-desktop--layout-leaf id))
              (etaf-desktop--layout-workspace-floating policy)
              (delete id (etaf-desktop--layout-workspace-floating policy))
              (etaf-desktop--layout-workspace-pending policy)
              (delete id (etaf-desktop--layout-workspace-pending policy))))
      (setf (etaf-desktop--layout-workspace-mode policy) 'tiling)
      (etaf-desktop-layout-apply desktop workspace)
      (etaf-desktop-layout-tree desktop workspace))))

(defun etaf-desktop-layout-untile-window (desktop id &optional workspace)
  "Remove ID from WORKSPACE's tree and leave it floating with its rectangle."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (window (etaf-desktop--layout-window state id))
         (workspace (or workspace (etaf-desktop--window-workspace window))))
    (etaf-desktop--assert-workspace state workspace)
    (unless (equal workspace (etaf-desktop--window-workspace window))
      (etaf-desktop--fail "Window %S is not in workspace %S" id workspace))
    (etaf-desktop-layout-sync desktop workspace)
    (let ((policy (etaf-desktop--layout-ensure-workspace desktop workspace)))
      (setf (etaf-desktop--layout-workspace-tree policy)
            (etaf-desktop--layout-delete-id
             (etaf-desktop--layout-workspace-tree policy) id)
            (etaf-desktop--layout-workspace-floating policy)
            (cons id (delete id (etaf-desktop--layout-workspace-floating policy)))
            (etaf-desktop--layout-workspace-pending policy)
            (delete id (etaf-desktop--layout-workspace-pending policy)))
      (etaf-desktop-layout-apply desktop workspace)
      (etaf-desktop-layout-tree desktop workspace))))

(defun etaf-desktop-layout-split
    (desktop target new-id orientation ratio &optional workspace)
  "Split TARGET and add NEW-ID beside it in WORKSPACE."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (target-window (etaf-desktop--layout-window state target))
         (new-window (etaf-desktop--layout-window state new-id))
         (workspace (or workspace (etaf-desktop--window-workspace target-window))))
    (unless (etaf-desktop--layout-valid-orientation-p orientation)
      (etaf-desktop--fail "Unknown split orientation: %S" orientation))
    (etaf-desktop--layout-ratio ratio)
    (etaf-desktop--assert-workspace state workspace)
    (unless (equal workspace (etaf-desktop--window-workspace target-window))
      (etaf-desktop--fail "Target window is not in workspace %S" workspace))
    (unless (equal workspace (etaf-desktop--window-workspace new-window))
      (etaf-desktop--fail "New window is not in workspace %S" workspace))
    (when (equal target new-id)
      (etaf-desktop--fail "Cannot split a window with itself"))
    (etaf-desktop-layout-sync desktop workspace)
    (let* ((policy (etaf-desktop--layout-ensure-workspace desktop workspace))
           (tree (etaf-desktop--layout-workspace-tree policy))
           (tree (if (member new-id (etaf-desktop--layout-tree-leaves tree))
                     (etaf-desktop--layout-delete-id tree new-id)
                   tree))
           (tree (if (member target (etaf-desktop--layout-tree-leaves tree))
                     tree
                   (if tree
                       (etaf-desktop--layout-split-node
                        orientation ratio tree (etaf-desktop--layout-leaf target))
                     (etaf-desktop--layout-leaf target))))
           (result (etaf-desktop--layout-insert-next-to
                    tree target (etaf-desktop--layout-leaf new-id)
                    orientation ratio)))
      (unless (car result)
        (etaf-desktop--fail "Target window is not in the layout tree: %S" target))
      (setf (etaf-desktop--layout-workspace-tree policy) (cdr result)
            (etaf-desktop--layout-workspace-mode policy) 'tiling
            (etaf-desktop--layout-workspace-floating policy)
            (delete target (delete new-id
                                   (etaf-desktop--layout-workspace-floating policy)))
            (etaf-desktop--layout-workspace-pending policy)
            (delete target (delete new-id
                                   (etaf-desktop--layout-workspace-pending policy))))
      (etaf-desktop-layout-apply desktop workspace)
      (etaf-desktop-layout-tree desktop workspace))))

(defun etaf-desktop-layout-resize-split
    (desktop path ratio &optional workspace)
  "Set a split RATIO at PATH in WORKSPACE and reapply the layout."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state)))
         (policy nil))
    (etaf-desktop--assert-workspace state workspace)
    (unless (and (listp path) (cl-every (lambda (value) (memq value '(0 1))) path))
      (etaf-desktop--fail "Split path must contain only 0 or 1: %S" path))
    (etaf-desktop--layout-ratio ratio)
    (etaf-desktop-layout-sync desktop workspace)
    (setq policy (etaf-desktop--layout-ensure-workspace desktop workspace))
    (let ((tree (etaf-desktop--layout-workspace-tree policy)))
      (unless tree (etaf-desktop--fail "Workspace has no tiling tree"))
      (cl-labels
          ((resize (node remaining)
             (if (null remaining)
                 (if (etaf-desktop--layout-split-p node)
                     (etaf-desktop--layout-split-node
                      (nth 1 node) ratio (nth 3 node) (nth 4 node))
                   (etaf-desktop--fail "Split path addresses a leaf"))
               (if (etaf-desktop--layout-split-p node)
                   (etaf-desktop--layout-split-node
                    (nth 1 node) (nth 2 node)
                    (if (= (car remaining) 0)
                        (resize (nth 3 node) (cdr remaining))
                      (nth 3 node))
                    (if (= (car remaining) 1)
                        (resize (nth 4 node) (cdr remaining))
                      (nth 4 node)))
                 (etaf-desktop--fail "Split path descends through a leaf")))))
        (setf (etaf-desktop--layout-workspace-tree policy)
              (resize tree path)))
      (etaf-desktop-layout-apply desktop workspace)
      (etaf-desktop-layout-tree desktop workspace))))

(defun etaf-desktop-layout-remove-window (desktop id &optional workspace)
  "Remove ID from WORKSPACE's tree and floating set after window close."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--window-workspace
                                   (etaf-desktop--layout-window state id)))))
    (etaf-desktop--assert-workspace state workspace)
    (etaf-desktop-layout-sync desktop workspace)
    (let ((policy (etaf-desktop--layout-ensure-workspace desktop workspace)))
      (setf (etaf-desktop--layout-workspace-tree policy)
            (etaf-desktop--layout-delete-id
             (etaf-desktop--layout-workspace-tree policy) id)
            (etaf-desktop--layout-workspace-floating policy)
            (delete id (etaf-desktop--layout-workspace-floating policy))
            (etaf-desktop--layout-workspace-pending policy)
            (delete id (etaf-desktop--layout-workspace-pending policy)))
      (etaf-desktop-layout-apply desktop workspace)
      desktop)))

(defun etaf-desktop--layout-window-tiled-p (desktop window)
  "Return non-nil when WINDOW is a leaf of a non-floating workspace layout."
  (let* ((workspace (etaf-desktop--window-workspace window))
         (policy (etaf-desktop--layout-ensure-workspace desktop workspace)))
    (and (memq (etaf-desktop--layout-workspace-mode policy)
               '(tiling master-stack monocle))
         (member (etaf-desktop--window-id window)
                 (etaf-desktop--layout-tree-leaves
                  (etaf-desktop--layout-workspace-tree policy)))
         t)))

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
      (when (eq key :layout-mode)
        (etaf-desktop-set-layout-mode
         desktop value (etaf-desktop-active-workspace desktop)))
      (when (memq key '(:tile-outer-gap :tile-inner-gap))
        (etaf-desktop-layout-refresh desktop))
      (etaf-desktop-settings desktop))))

(defun etaf-desktop-reset-settings (desktop)
  "Restore DESKTOP's default settings and return them."
  (let ((desktop (etaf-desktop--controller desktop)))
    (etaf-set-value (etaf-desktop--controller-settings-ref desktop)
                    (etaf-desktop--default-settings))
    (etaf-desktop-set-layout-mode
     desktop 'floating (etaf-desktop-active-workspace desktop))
    (etaf-desktop-settings desktop)))

(defun etaf-desktop--set-keybinding (desktop key value)
  "Set one keybinding KEY in DESKTOP settings to VALUE."
  (unless (and (keywordp key) (stringp value) (not (string-empty-p value)))
    (etaf-desktop--fail "Invalid Desktop keybinding %S=%S" key value))
  (let ((bindings (copy-tree
                   (plist-get (etaf-desktop--settings desktop) :keybindings))))
    (setq bindings (plist-put bindings key value))
    (etaf-desktop-set-setting desktop :keybindings bindings)))

(provide 'etaf-desktop-layout)
;;; etaf-desktop-layout.el ends here
