;;; etaf-desktop-layout-tree.el --- Layout tree representation and solver -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Data structures, tree operations, geometry partitioning solver and retained
;; divider records for `etaf-desktop' tiling and monocle layouts.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-desktop-state)

(defvar etaf-desktop--layout-table
  (make-hash-table :test #'eq :weakness 'key)
  "Weak map from desktop controllers to their layout policy state.")

(defvar etaf-desktop--layout-refreshing nil
  "Non-nil while a layout refresh is publishing its calculated state.")

(cl-defstruct (etaf-desktop--layout-workspace
               (:constructor etaf-desktop--layout-workspace-create))
  mode tree floating pending
  (dividers (make-hash-table :test #'equal)))

(defconst etaf-desktop--layout-divider-px 3
  "Pixel width reserved for a left/right split divider.")

(defconst etaf-desktop--layout-divider-rows 1
  "Text rows reserved for a top/bottom split divider.")

(cl-defstruct (etaf-desktop--layout-divider
               (:constructor etaf-desktop--layout-divider-create))
  "Retained presentation facts for one split divider at a tree path."
  orientation left top width height content visible ratio span extent shown)

(cl-defstruct (etaf-desktop--layout-state
               (:constructor etaf-desktop--layout-state-create))
  workspaces)

;; ---------------------------------------------------------------------------
;; Layout Tree Predicates & Pure Transformations
;; ---------------------------------------------------------------------------

(defun etaf-desktop--layout-valid-mode-p (mode)
  "Return non-nil when MODE is a supported layout mode."
  (memq mode '(floating tiling master-stack monocle)))

(defun etaf-desktop--layout-valid-orientation-p (orientation)
  "Return non-nil when ORIENTATION splits a tree in two dimensions."
  (memq orientation '(horizontal vertical)))

(defun etaf-desktop--layout-ratio (ratio)
  "Validate and normalize split RATIO to a number strictly between zero/one."
  (unless (and (numberp ratio) (> ratio 0) (< ratio 1))
    (etaf-desktop--fail "Layout split ratio must be between 0 and 1: %S" ratio))
  (float ratio))

(defun etaf-desktop--layout-leaf (id)
  "Return a layout leaf for window ID."
  (list :leaf id))

(defun etaf-desktop--layout-split-node (orientation ratio first second)
  "Return a split node for ORIENTATION, RATIO, FIRST and SECOND."
  (list :split orientation (etaf-desktop--layout-ratio ratio) first second))

(defun etaf-desktop--layout-leaf-p (node)
  "Return non-nil when NODE is a layout leaf."
  (and (consp node) (eq (car node) :leaf) (= (length node) 2)))

(defun etaf-desktop--layout-split-p (node)
  "Return non-nil when NODE is a valid split node."
  (and (consp node) (eq (car node) :split) (= (length node) 5)
       (etaf-desktop--layout-valid-orientation-p (nth 1 node))
       (numberp (nth 2 node)) (> (nth 2 node) 0) (< (nth 2 node) 1)))

(defun etaf-desktop--layout-node-p (node)
  "Return non-nil when NODE is a recursively valid layout node."
  (or (and (etaf-desktop--layout-leaf-p node)
           (not (null (nth 1 node))))
      (and (etaf-desktop--layout-split-p node)
           (etaf-desktop--layout-node-p (nth 3 node))
           (etaf-desktop--layout-node-p (nth 4 node)))))

(defun etaf-desktop--layout-copy-tree (tree)
  "Return a detached copy of TREE."
  (copy-tree tree))

(defun etaf-desktop--layout-workspace-ids (state workspace)
  "Return all window IDs belonging to WORKSPACE in STATE."
  (mapcar #'etaf-desktop--window-id
          (cl-remove-if-not
           (lambda (window)
             (equal workspace (etaf-desktop--window-workspace window)))
           (etaf-desktop--state-windows state))))

(defun etaf-desktop--layout-find-workspace (layout workspace)
  "Return the workspace policy for WORKSPACE in LAYOUT."
  (cdr (assq workspace (etaf-desktop--layout-state-workspaces layout))))

(defun etaf-desktop--layout-put-workspace (layout workspace value)
  "Set WORKSPACE policy VALUE in LAYOUT."
  (let ((entry (assq workspace (etaf-desktop--layout-state-workspaces layout))))
    (if entry
        (setcdr entry value)
      (push (cons workspace value)
            (etaf-desktop--layout-state-workspaces layout))))
  value)

(defun etaf-desktop--layout-state-for (desktop)
  "Return or initialize layout policy for DESKTOP."
  (etaf-desktop--controller desktop)
  (or (gethash desktop etaf-desktop--layout-table)
      (let ((layout (etaf-desktop--layout-state-create :workspaces nil)))
        (puthash desktop layout etaf-desktop--layout-table)
        layout)))

(defun etaf-desktop--layout-ensure-workspace (desktop workspace)
  "Return WORKSPACE policy, creating a floating one when needed."
  (let* ((layout (etaf-desktop--layout-state-for desktop))
         (value (etaf-desktop--layout-find-workspace layout workspace)))
    (or value
        (etaf-desktop--layout-put-workspace
         layout workspace
         (etaf-desktop--layout-workspace-create
          :mode 'floating :tree nil :floating nil :pending nil)))))

(defun etaf-desktop--layout-tree-leaves (tree)
  "Return leaf IDs in TREE from left/top to right/bottom."
  (cond
   ((null tree) nil)
   ((etaf-desktop--layout-leaf-p tree) (list (nth 1 tree)))
   ((etaf-desktop--layout-split-p tree)
    (append (etaf-desktop--layout-tree-leaves (nth 3 tree))
            (etaf-desktop--layout-tree-leaves (nth 4 tree))))
   (t (etaf-desktop--fail "Invalid layout tree: %S" tree))))

(defun etaf-desktop--layout-delete-id (tree id)
  "Remove ID from TREE and collapse now-empty split branches."
  (cond
   ((null tree) nil)
   ((etaf-desktop--layout-leaf-p tree)
    (unless (equal id (nth 1 tree)) tree))
   ((etaf-desktop--layout-split-p tree)
    (let ((first (etaf-desktop--layout-delete-id (nth 3 tree) id))
          (second (etaf-desktop--layout-delete-id (nth 4 tree) id)))
      (cond
       ((and first second)
        (etaf-desktop--layout-split-node (nth 1 tree) (nth 2 tree)
                                         first second))
       (first first)
       (second second)
       (t nil))))
   (t (etaf-desktop--fail "Invalid layout tree: %S" tree))))

(defun etaf-desktop--layout-insert-next-to (tree target replacement orientation ratio)
  "Insert REPLACEMENT next to TARGET in TREE.
Return `(FOUND . TREE)' where FOUND indicates that TARGET was found."
  (cond
   ((null tree) (cons nil nil))
   ((etaf-desktop--layout-leaf-p tree)
    (if (equal target (nth 1 tree))
        (cons t (etaf-desktop--layout-split-node
                 orientation ratio tree replacement))
      (cons nil (etaf-desktop--layout-copy-tree tree))))
   ((etaf-desktop--layout-split-p tree)
    (let ((left (etaf-desktop--layout-insert-next-to
                 (nth 3 tree) target replacement orientation ratio)))
      (if (car left)
          (cons t (etaf-desktop--layout-split-node
                   (nth 1 tree) (nth 2 tree) (cdr left) (nth 4 tree)))
        (let ((right (etaf-desktop--layout-insert-next-to
                      (nth 4 tree) target replacement orientation ratio)))
          (cons (car right)
                (etaf-desktop--layout-split-node
                 (nth 1 tree) (nth 2 tree) (nth 3 tree) (cdr right)))))))
   (t (etaf-desktop--fail "Invalid layout tree: %S" tree))))

(defun etaf-desktop--layout-validate-tree (desktop workspace tree)
  "Validate TREE's shape, IDs and workspace ownership for DESKTOP."
  (unless (or (null tree) (etaf-desktop--layout-node-p tree))
    (etaf-desktop--fail "Invalid layout tree: %S" tree))
  (let* ((state (etaf-desktop--state desktop))
         (ids (etaf-desktop--layout-tree-leaves tree))
         (known (etaf-desktop--layout-workspace-ids state workspace)))
    (when (/= (length ids) (length (delete-dups (copy-sequence ids))))
      (etaf-desktop--fail "Layout tree contains duplicate windows"))
    (dolist (id ids)
      (unless (member id known)
        (etaf-desktop--fail "Window %S is not in workspace %S" id workspace)))
    t))

(defun etaf-desktop--layout-clean-tree (node known)
  "Remove leaves absent from KNOWN IDs and collapse empty split branches."
  (cond
   ((null node) nil)
   ((etaf-desktop--layout-leaf-p node)
    (when (member (nth 1 node) known) node))
   ((etaf-desktop--layout-split-p node)
    (let ((first (etaf-desktop--layout-clean-tree (nth 3 node) known))
          (second (etaf-desktop--layout-clean-tree (nth 4 node) known)))
      (cond
       ((and first second)
        (etaf-desktop--layout-split-node
         (nth 1 node) (nth 2 node) first second))
       (first first)
       (second second)
       (t nil))))
   (t (etaf-desktop--fail "Invalid layout tree: %S" node))))

(defun etaf-desktop--layout-all-visible-ids (state workspace)
  "Return visible non-minimized IDs for WORKSPACE in STATE."
  (mapcar #'etaf-desktop--window-id
          (sort
           (cl-remove-if-not
            (lambda (window)
              (and (equal workspace (etaf-desktop--window-workspace window))
                   (etaf-desktop--window-visible window)
                   (not (etaf-desktop--window-minimized window))))
            (copy-sequence (etaf-desktop--state-windows state)))
           (lambda (first second)
             (< (etaf-desktop--window-z-index first)
                (etaf-desktop--window-z-index second))))))

(defun etaf-desktop--layout-master-tree (ids)
  "Build a master/stack tree from visible IDS in z-order."
  (when ids
    (let ((master (etaf-desktop--layout-leaf (car ids)))
          (stack (cdr ids)))
      (if (null stack)
          master
        (cl-labels
            ((stack-tree (values)
               (if (null (cdr values))
                   (etaf-desktop--layout-leaf (car values))
                 (etaf-desktop--layout-split-node
                  'vertical (/ 1.0 (float (length values)))
                  (etaf-desktop--layout-leaf (car values))
                  (stack-tree (cdr values))))))
          (etaf-desktop--layout-split-node
           'horizontal 0.6 master (stack-tree stack)))))))

;; ---------------------------------------------------------------------------
;; Geometry Allocation Solver & Retained Dividers
;; ---------------------------------------------------------------------------

(defun etaf-desktop--layout-spacing (desktop)
  "Return DESKTOP's allocated outer and inner gaps in geometry units."
  (let* ((settings (etaf-desktop--settings desktop))
         (cell-width (max 1 (or (etaf-desktop--display-metric :char-width)
                                (frame-char-width))))
         (outer (or (plist-get settings :tile-outer-gap) 1))
         (inner (or (plist-get settings :tile-inner-gap) 1)))
    (list :outer-x (* outer cell-width)
          :outer-y outer
          :inner-x (max etaf-desktop--layout-divider-px
                        (* inner cell-width))
          :inner-y (max etaf-desktop--layout-divider-rows inner))))

(defun etaf-desktop--layout-window (state id)
  "Return ID's internal window from STATE or signal an error."
  (or (etaf-desktop--window-for state id)
      (etaf-desktop--fail "Unknown desktop window: %S" id)))

(defun etaf-desktop--layout-min-size (state node axis spacing)
  "Return minimum size for NODE along AXIS (`width' or `height')."
  (if (etaf-desktop--layout-leaf-p node)
      (let ((window (etaf-desktop--layout-window state (nth 1 node))))
        (if (eq axis 'width)
            (etaf-desktop--window-min-width window)
          (etaf-desktop--window-min-height window)))
    (let* ((orientation (nth 1 node))
           (first (etaf-desktop--layout-min-size
                   state (nth 3 node) axis spacing))
           (second (etaf-desktop--layout-min-size
                    state (nth 4 node) axis spacing))
           (split-axis (if (eq orientation 'horizontal) 'width 'height)))
      (if (eq axis split-axis)
          (+ first second (plist-get spacing
                                     (if (eq axis 'width) :inner-x :inner-y)))
        (max first second)))))

(defun etaf-desktop--layout-max-size (state node axis spacing)
  "Return maximum size for NODE along AXIS, or nil when unbounded."
  (if (etaf-desktop--layout-leaf-p node)
      (let ((window (etaf-desktop--layout-window state (nth 1 node))))
        (if (eq axis 'width)
            (etaf-desktop--window-max-width window)
          (etaf-desktop--window-max-height window)))
    (let* ((orientation (nth 1 node))
           (first (etaf-desktop--layout-max-size
                   state (nth 3 node) axis spacing))
           (second (etaf-desktop--layout-max-size
                    state (nth 4 node) axis spacing)))
      (if (eq axis (if (eq orientation 'horizontal) 'width 'height))
          (and first second
               (+ first second
                  (plist-get spacing
                             (if (eq axis 'width) :inner-x :inner-y))))
        (cond
         ((and first second) (max first second))
         (first first)
         (second second)
         (t nil))))))

(defun etaf-desktop--layout-split-size
    (total ratio first-min second-min first-max second-max)
  "Return the first pane size within TOTAL according to RATIO and bounds."
  (let* ((ideal (floor (+ (* (float total) ratio) 0.5 1e-6)))
         (low (max 1 first-min))
         (high (min (1- total) (- total (max 1 second-min)))))
    (setq low (max low (if second-max (- total second-max) 1)))
    (setq high (min high (or first-max (1- total))))
    (if (> low high)
        (max 1 (min (1- total) ideal))
      (max low (min high ideal)))))

(defun etaf-desktop--layout-smallest-span (node axis)
  "Return NODE's smallest nonoverlapping span along AXIS, without gaps."
  (if (etaf-desktop--layout-leaf-p node)
      1
    (let ((first (etaf-desktop--layout-smallest-span (nth 3 node) axis))
          (second (etaf-desktop--layout-smallest-span (nth 4 node) axis)))
      (if (eq (nth 1 node) (if (eq axis 'width) 'horizontal 'vertical))
          (+ first second)
        (max first second)))))

(defun etaf-desktop--layout-partition (state node spacing x y width height)
  "Return first, divider and second rectangles for split NODE."
  (let* ((orientation (nth 1 node))
         (ratio (nth 2 node))
         (first (nth 3 node))
         (second (nth 4 node)))
    (if (eq orientation 'horizontal)
        (let* ((first-floor (etaf-desktop--layout-smallest-span first 'width))
               (second-floor (etaf-desktop--layout-smallest-span second 'width))
               (gap (min (plist-get spacing :inner-x)
                         (max 0 (- width first-floor second-floor))))
               (available (- width gap))
               (first-width
                (etaf-desktop--layout-split-size
                 available ratio
                 (etaf-desktop--layout-min-size state first 'width spacing)
                 (etaf-desktop--layout-min-size state second 'width spacing)
                 (etaf-desktop--layout-max-size state first 'width spacing)
                 (etaf-desktop--layout-max-size state second 'width spacing))))
          (when (>= available (+ first-floor second-floor))
            (setq first-width (max first-floor
                                   (min (- available second-floor) first-width))))
          (list (list x y first-width height)
                (list (+ x first-width) y gap height)
                (list (+ x first-width gap) y
                      (max 1 (- available first-width)) height)))
      (let* ((first-floor (etaf-desktop--layout-smallest-span first 'height))
             (second-floor (etaf-desktop--layout-smallest-span second 'height))
             (gap (min (plist-get spacing :inner-y)
                       (max 0 (- height first-floor second-floor))))
             (available (- height gap))
             (first-height
              (etaf-desktop--layout-split-size
               available ratio
               (etaf-desktop--layout-min-size state first 'height spacing)
               (etaf-desktop--layout-min-size state second 'height spacing)
               (etaf-desktop--layout-max-size state first 'height spacing)
               (etaf-desktop--layout-max-size state second 'height spacing))))
        (when (>= available (+ first-floor second-floor))
          (setq first-height (max first-floor
                                  (min (- available second-floor) first-height))))
        (list (list x y width first-height)
              (list x (+ y first-height) width gap)
              (list x (+ y first-height gap) width
                    (max 1 (- available first-height))))))))

(defun etaf-desktop--layout-canvas-rect (desktop state tree spacing mode)
  "Return the usable tiled canvas rectangle for TREE in DESKTOP."
  (let* ((width (etaf-desktop--canvas-width-value desktop))
         (height (etaf-desktop--canvas-height-value desktop))
         (monocle (eq mode 'monocle))
         (minimum-width
          (cond
           ((and tree monocle)
            (apply #'max
                   (mapcar (lambda (id)
                             (etaf-desktop--layout-min-size
                              state (list :leaf id) 'width spacing))
                           (etaf-desktop--layout-tree-leaves tree))))
           (tree (etaf-desktop--layout-min-size state tree 'width spacing))
           (t 1)))
         (minimum-height
          (cond
           ((and tree monocle)
            (apply #'max
                   (mapcar (lambda (id)
                             (etaf-desktop--layout-min-size
                              state (list :leaf id) 'height spacing))
                           (etaf-desktop--layout-tree-leaves tree))))
           (tree (etaf-desktop--layout-min-size state tree 'height spacing))
           (t 1)))
         (outer-x (min (plist-get spacing :outer-x)
                       (max 0 (floor (/ (- width minimum-width) 2)))))
         (outer-y (min (plist-get spacing :outer-y)
                       (max 0 (floor (/ (- height minimum-height) 2))))))
    (list outer-x outer-y
          (max 1 (- width (* 2 outer-x)))
          (max 1 (- height (* 2 outer-y))))))

(defun etaf-desktop--layout-rectangles (state node spacing x y width height)
  "Return `(ID X Y WIDTH HEIGHT)' rectangles for NODE."
  (if (etaf-desktop--layout-leaf-p node)
      (list (list (nth 1 node) x y (max 1 width) (max 1 height)))
    (pcase-let ((`(,first-rect ,_divider-rect ,second-rect)
                 (etaf-desktop--layout-partition
                  state node spacing x y width height)))
      (append
       (apply #'etaf-desktop--layout-rectangles
              state (nth 3 node) spacing first-rect)
       (apply #'etaf-desktop--layout-rectangles
              state (nth 4 node) spacing second-rect)))))

(defun etaf-desktop--layout-divider-for (desktop workspace path)
  "Return WORKSPACE's retained divider record for PATH, creating it when new."
  (let* ((policy (etaf-desktop--layout-ensure-workspace desktop workspace))
         (table (etaf-desktop--layout-workspace-dividers policy)))
    (or (gethash path table)
        (let* ((visible (etaf-ref nil))
               (active (etaf-desktop--state-active-workspace-source
                        (etaf-desktop--state desktop))))
          (puthash path
                   (etaf-desktop--layout-divider-create
                    :left (etaf-ref '(px 0)) :top (etaf-ref '(lh 0))
                    :width (etaf-ref '(px 1)) :height (etaf-ref '(lh 1))
                    :content (etaf-ref " ") :visible visible
                    :ratio (etaf-ref 0.5) :span (etaf-ref 1)
                    :shown
                    (etaf-computed
                     (lambda ()
                       (and (etaf-value visible)
                            (equal (etaf-value active) workspace)))))
                   table)))))

(defun etaf-desktop--layout-divider-facts
    (state tree spacing x y width height &optional path)
  "Return the divider allocation of every split in TREE within X Y WIDTH HEIGHT."
  (when (etaf-desktop--layout-split-p tree)
    (pcase-let* ((orientation (nth 1 tree))
                 (`(,first-rect ,divider-rect ,second-rect)
                  (etaf-desktop--layout-partition
                   state tree spacing x y width height))
                 (`(,divider-x ,divider-y ,divider-width ,divider-height)
                  divider-rect)
                 (handle-width (if (eq orientation 'horizontal)
                                   (min etaf-desktop--layout-divider-px divider-width)
                                 divider-width))
                 (handle-height (if (eq orientation 'vertical)
                                    (min etaf-desktop--layout-divider-rows
                                         divider-height)
                                  divider-height))
                 (span (if (eq orientation 'horizontal)
                           (- width divider-width)
                         (- height divider-height))))
      (append
       (when (and (> divider-width 0) (> divider-height 0))
         (list (list path orientation (nth 2 tree) span
                     (+ divider-x (floor (/ (- divider-width handle-width) 2)))
                     (+ divider-y (floor (/ (- divider-height handle-height) 2)))
                     handle-width handle-height
                     (nth (if (eq orientation 'horizontal) 2 3) first-rect))))
       (etaf-desktop--layout-divider-facts
        state (nth 3 tree) spacing
        (nth 0 first-rect) (nth 1 first-rect) (nth 2 first-rect) (nth 3 first-rect)
        (append path '(0)))
       (etaf-desktop--layout-divider-facts
        state (nth 4 tree) spacing
        (nth 0 second-rect) (nth 1 second-rect)
        (nth 2 second-rect) (nth 3 second-rect)
        (append path '(1)))))))

(defun etaf-desktop--layout-divider-text (orientation handle-width handle-height)
  "Return the text extent that paints a HANDLE-WIDTH by HANDLE-HEIGHT divider."
  (if (eq orientation 'horizontal)
      (mapconcat (lambda (_row) " ") (number-sequence 1 handle-height) "\n")
    (make-string (max 1 (ceiling (/ (float handle-width)
                                    (max 1 (or (etaf-desktop--display-metric :char-width)
                                               (frame-char-width))))))
                 ?\s)))

(defun etaf-desktop--layout-write-divider (divider fact)
  "Write FACT's allocation into the retained DIVIDER record."
  (pcase-let ((`(,_path ,orientation ,ratio ,span ,x ,y ,width ,height ,extent) fact))
    (setf (etaf-desktop--layout-divider-orientation divider) orientation
          (etaf-desktop--layout-divider-extent divider) extent)
    (setf (etaf-value (etaf-desktop--layout-divider-left divider)) (list 'px x)
          (etaf-value (etaf-desktop--layout-divider-top divider)) (list 'lh y)
          (etaf-value (etaf-desktop--layout-divider-width divider)) (list 'px width)
          (etaf-value (etaf-desktop--layout-divider-height divider)) (list 'lh height)
          (etaf-value (etaf-desktop--layout-divider-content divider))
          (etaf-desktop--layout-divider-text orientation width height)
          (etaf-value (etaf-desktop--layout-divider-ratio divider)) ratio
          (etaf-value (etaf-desktop--layout-divider-span divider)) span
          (etaf-value (etaf-desktop--layout-divider-visible divider)) t)))

(defun etaf-desktop--layout-divider-path< (first second)
  "Order divider paths FIRST and SECOND by depth, then lexically."
  (or (< (length first) (length second))
      (and (= (length first) (length second))
           (string< (format "%S" first) (format "%S" second)))))

(defun etaf-desktop--layout-dividers (desktop &optional workspace)
  "Return `(PATH . DIVIDER)' for every divider record retained by WORKSPACE."
  (let* ((desktop (etaf-desktop--controller desktop))
         (state (etaf-desktop--state desktop))
         (workspace (or workspace (etaf-desktop--state-active-workspace state)))
         (policy (etaf-desktop--layout-ensure-workspace desktop workspace))
         (table (etaf-desktop--layout-workspace-dividers policy)))
    (mapcar (lambda (path) (cons path (gethash path table)))
            (sort (hash-table-keys table) #'etaf-desktop--layout-divider-path<))))

(provide 'etaf-desktop-layout-tree)
;;; etaf-desktop-layout-tree.el ends here
