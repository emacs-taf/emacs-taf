;;; ebox-focus.el --- Focus scopes, tab order, and directional navigation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Manages logical focus, focus groups (`vertical', `horizontal', `grid'),
;; native `:focus-scope' confinement (`local' subtree tab-cycling and `modal'
;; trapping), directional geometry navigation, and `ebox-call-with-input'.

;;; Code:

(require 'cl-lib)
(require 'ebox-node)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)
(require 'ebox-scroll)

;;;; Upper-layer hooks

(defvar ebox--focus-hover-fn nil
  "Hook `(MOUNT NODE) -> nil' syncing `:hover-content' on focus.")

(defvar ebox--sync-graphic-cursor-fn nil
  "Hook `() -> nil' updating graphic cursor visibility.")

;;;; Focusability and scopes (`local' and `modal')

(defun ebox--nodes-within-p (node root)
  "Return non-nil when NODE is ROOT or a descendant of ROOT."
  (or (eq node root) (ebox-node-ancestor-p root node)))

(defun ebox--focus-scrolled-out-p (node)
  "Return non-nil when a scrolling ancestor hides NODE."
  (let ((scroller (ebox--clip-parent node))
        (scrolled-out nil))
    (while (and scroller (not scrolled-out))
      (when (ebox--scrollable-p scroller)
        (let* ((geo (ebox-node-layout scroller))
               (top (+ (or (ebox-node-root-line scroller) 0)
                       (ebox-geo-pt geo)))
               (bottom (+ top (ebox-geo-vh geo)))
               (ngeo (ebox-node-layout node))
               (start (or (ebox-node-root-line node) top))
               (end (+ start (if ngeo (ebox-geo-bh ngeo) (ebox-node-h node)))))
          (when (or (<= end top) (>= start bottom))
            (setq scrolled-out t))))
      (setq scroller (ebox--clip-parent scroller)))
    scrolled-out))

(defun ebox--focusable-p (node mount)
  "Return non-nil when NODE can receive focus in MOUNT."
  (and (ebox--node-live-p node mount)
       (ebox--node-visible-p node)
       (ebox--node-enabled-p node)
       (let ((geometry (ebox-node-geometry node)))
         (and geometry (> (plist-get geometry :height) 0)
              (or (ebox-node-text-p node)
                  (ebox--focus-scrolled-out-p node)
                  (ebox--uncovered-x node mount geometry))))))

(defun ebox--modal-scope (mount)
  "Return MOUNT's innermost visible `:focus-scope modal' node, or its root."
  (or (ebox-mount-scope-cache mount)
      (let ((root (ebox-mount-root mount)) found)
        (when (> (hash-table-count ebox--modal-nodes) 0)
          (let (has-modal)
            (maphash (lambda (node _)
                       (when (and (not has-modal)
                                  (eq (ebox-node-root node) root))
                         (setq has-modal t)))
                     ebox--modal-nodes)
            (when has-modal
              (ebox-node-walk
               root
               (lambda (node)
                 (when (and (gethash node ebox--modal-nodes)
                            (ebox--node-visible-p node))
                   (setq found node)))))))
        (setf (ebox-mount-scope-cache mount) (or found root)))))

(defun ebox--local-scope (node limit)
  "Return nearest visible `:focus-scope local' ancestor-or-self below LIMIT."
  (let ((cur node) found)
    (while (and cur (not found) (not (eq cur limit)))
      (when (and (eq (plist-get (ebox-node-inter cur) :focus-scope) 'local)
                 (ebox--node-visible-p cur))
        (setq found cur))
      (setq cur (ebox-node-parent cur)))
    found))

(defun ebox--focus-scope (mount)
  "Return MOUNT's active focus scope.
An open `:focus-scope modal' traps navigation across the mount; when focus
already resides inside a visible `:focus-scope local' subtree within that
modal (or root), navigation cycles inside that local subtree."
  (let* ((modal (ebox--modal-scope mount))
         (current (ebox-mount-focus mount)))
    (or (and current
             (ebox--node-live-p current mount)
             (ebox--nodes-within-p current modal)
             (ebox--local-scope current modal))
        modal)))

;;;; Focus groups and tab stop collection

(defun ebox--focus-group (node limit)
  "Return NODE's nearest strict ancestor declaring :focus-group below LIMIT."
  (let ((parent (ebox-node-parent node)) found)
    (while (and parent (not found) (not (eq parent limit)))
      (when (plist-get (ebox-node-inter parent) :focus-group)
        (setq found parent))
      (setq parent (ebox-node-parent parent)))
    found))

(defun ebox--current-member-p (node)
  "Return non-nil when NODE is marked as its group's selected or current item."
  (cl-some (lambda (name)
             (let ((value (cdr (assoc name (ebox-node-attributes node)))))
               (and value (not (member value '("false" "nil"))))))
           '("aria-selected" "aria-current" "aria-checked")))

(defun ebox--raw-stops (mount root)
  "Return focusable stops under ROOT in MOUNT, sorted in tab order."
  (let (stops)
    (ebox-node-walk
     root
     (lambda (node)
       (let ((index (plist-get (ebox-node-inter node) :tab-index)))
         (when (and (integerp index) (>= index 0)
                    (ebox--focusable-p node mount))
           (push (cons node index) stops)))))
    (mapcar #'car (sort (nreverse stops) (lambda (a b) (< (cdr a) (cdr b)))))))

(defun ebox--group-entry (mount group members)
  "Return the member of GROUP among MEMBERS that represents it in tab order."
  (let ((focus (ebox-mount-focus mount))
        (memory (gethash group (ebox-mount-focus-memory mount))))
    (or (car (memq focus members))
        (car (memq memory members))
        (cl-find-if #'ebox--current-member-p members)
        (car members))))

(defun ebox--tab-stops (mount &optional within)
  "Return MOUNT's focus stops in tab order, optionally only WITHIN a node."
  (let* ((root (or within (ebox--focus-scope mount)))
         (stops (ebox--raw-stops mount root))
         (groups (make-hash-table :test #'eq)))
    (dolist (stop stops)
      (let ((group (ebox--focus-group stop root)))
        (when group (push stop (gethash group groups)))))
    (if (zerop (hash-table-count groups))
        stops
      (let ((entries (make-hash-table :test #'eq)))
        (maphash (lambda (group members)
                   (puthash group (ebox--group-entry mount group (nreverse members))
                            entries))
                 groups)
        (cl-remove-if (lambda (stop)
                        (let ((group (ebox--focus-group stop root)))
                          (and group (not (eq stop (gethash group entries))))))
                      stops)))))

(defun ebox--line-pixels ()
  "Return the approximate pixel height of one root line."
  (let ((window (get-buffer-window (current-buffer) t)))
    (if window (frame-char-height (window-frame window)) (frame-char-height))))

(defun ebox--node-rect (node)
  "Return NODE's border box as (X Y WIDTH HEIGHT), Y in pixels."
  (let ((g (ebox-node-geometry node))
        (line (ebox--line-pixels)))
    (and g (list (plist-get g :x) (* line (plist-get g :y))
                 (plist-get g :width) (* line (plist-get g :height))))))

(defun ebox--focus-reveal (node mount)
  "Scroll NODE's scrollers so NODE shows, flushing MOUNT when unbatched."
  (when (ebox--clip-parent node)
    (ebox-node-scroll-into-view node)
    (when (and (zerop ebox--batch-depth) (ebox-mount-queued mount))
      (ebox-flush))))

;;;; Focus API

(defvar ebox-focus-change-functions nil
  "Abnormal hook run in a mounted buffer after `ebox-focus' moved its focus.")

(defun ebox-focus (node &optional buffer-or-name)
  "Focus NODE in BUFFER-OR-NAME and move point to its first character.
Nil NODE clears focus.  Signal `user-error' when NODE cannot be focused."
  (let* ((mount (ebox--mount-for buffer-or-name))
         (previous (ebox-mount-focus mount)))
    (when (and node (not (ebox--focusable-p node mount)))
      (user-error "Ebox node cannot receive focus"))
    (with-current-buffer (ebox-mount-buffer mount)
      (when node
        (ebox--focus-reveal node mount)
        (let ((group (ebox--focus-group node nil)))
          (when group (puthash group node (ebox-mount-focus-memory mount))))
        (setf (ebox-mount-focus-anchor mount) (ebox--node-rect node)))
      (ebox--set-mount-state mount 'focus node)
      (when (and (ebox-mount-hover-p mount) ebox--focus-hover-fn)
        (funcall ebox--focus-hover-fn mount node))
      (when node
        (let ((position (ebox-node-position node)))
          (when position
            (goto-char position)
            (dolist (window (get-buffer-window-list (current-buffer) nil t))
              (set-window-point window position)))))
      (when ebox--sync-graphic-cursor-fn (funcall ebox--sync-graphic-cursor-fn))
      (unless (eq previous node)
        (run-hook-with-args 'ebox-focus-change-functions previous node)))
    node))

(defun ebox-focused-node (&optional buffer-or-name)
  "Return the focused node of BUFFER-OR-NAME, or nil."
  (let ((mount (ebox-buffer-mount buffer-or-name)))
    (when mount
      (let ((focus (ebox-mount-focus mount)))
        (if (and focus (not (ebox--focusable-p focus mount)))
            (progn (ebox--set-mount-state mount 'focus nil) nil)
          focus)))))

(setq ebox--focused-node-fn #'ebox-focused-node)

(defun ebox--anchor-index (mount stops count)
  "Return the index in STOPS after (COUNT > 0) or before MOUNT's lost focus."
  (let ((anchor (ebox-mount-focus-anchor mount))
        (n (length stops)))
    (when anchor
      (let* ((line (ebox--line-pixels))
             (ay (/ (nth 1 anchor) line)) (ax (nth 0 anchor))
             (after (cl-position-if
                     (lambda (stop)
                       (let ((g (ebox-node-geometry stop)))
                         (or (> (plist-get g :y) ay)
                             (and (= (plist-get g :y) ay) (>= (plist-get g :x) ax)))))
                     stops)))
        (if (> count 0) (+ (or after n) (1- count))
          (+ (or after n) count))))))

(defun ebox--focus-move (count cycle buffer-or-name &optional within restart)
  "Move focus COUNT stops; CYCLE wraps.  WITHIN limits stops to a subtree."
  (let* ((mount (ebox--mount-for buffer-or-name))
         (current (and (not restart) (ebox-focused-node buffer-or-name)))
         (stops (ebox--tab-stops mount within))
         (index (and current (cl-position current stops))))
    (unless stops (user-error "No Ebox focus stop"))
    (if (and (eql count 0) (not restart))
        current
      (let* ((n (length stops))
             (target
              (cond
               (index (+ index count))
               ((and (not restart) (not current))
                (or (ebox--anchor-index mount stops count)
                    (if (< count 0) (+ n count) (max 0 (1- count)))))
               (t (if (< count 0) (+ n count) (max 0 (1- count)))))))
        (if cycle (setq target (mod target n))
          (unless (and (>= target 0) (< target n))
            (user-error "No %s Ebox focus stop" (if (< count 0) "previous" "next"))))
        (ebox-focus (nth target stops) buffer-or-name)))))

(defun ebox-focus-next (&optional count cycle buffer-or-name)
  "Move focus COUNT (default 1) tab stops forward; CYCLE wraps at the end."
  (interactive (list 1 t nil))
  (ebox--focus-move (or count 1) cycle buffer-or-name))

(defun ebox-focus-previous (&optional count cycle buffer-or-name)
  "Move focus COUNT (default 1) tab stops backward; CYCLE wraps at the start."
  (interactive (list 1 t nil))
  (ebox--focus-move (- (or count 1)) cycle buffer-or-name))

(defun ebox-focus-first (&optional buffer-or-name)
  "Focus the first tab stop of BUFFER-OR-NAME's modal scope or root."
  (interactive)
  (let ((mount (ebox--mount-for buffer-or-name)))
    (ebox--focus-move 1 nil buffer-or-name (ebox--modal-scope mount) t)))

(defun ebox-focus-within (node &optional count cycle buffer-or-name)
  "Move focus among the tab stops inside NODE."
  (let* ((mount (ebox--mount-for buffer-or-name))
         (current (ebox-focused-node buffer-or-name))
         (inside (and current (ebox-node-ancestor-p node current))))
    (unless (ebox--node-live-p node mount)
      (user-error "Ebox focus root is not mounted"))
    (if (or (null count) (not inside))
        (ebox--focus-move (if (and count (< count 0)) -1 1) cycle buffer-or-name node t)
      (ebox--focus-move count cycle buffer-or-name node))))

;;;; Directional focus

(defun ebox--direction-score (from to direction)
  "Return the distance from rect FROM to rect TO in DIRECTION, or nil."
  (pcase-let ((`(,fx ,fy ,fw ,fh) from) (`(,tx ,ty ,tw ,th) to))
    (let ((along (pcase direction
                   ('down (and (>= ty (+ fy fh)) (- ty (+ fy fh))))
                   ('up (and (<= (+ ty th) fy) (- fy (+ ty th))))
                   ('right (and (>= tx (+ fx fw)) (- tx (+ fx fw))))
                   ('left (and (<= (+ tx tw) fx) (- fx (+ tx tw))))))
          (gap (if (memq direction '(up down))
                   (max 0 (- tx (+ fx fw)) (- fx (+ tx tw)))
                 (max 0 (- ty (+ fy fh)) (- fy (+ ty th)))))
          (offset (if (memq direction '(up down))
                      (abs (- (+ tx (/ tw 2.0)) (+ fx (/ fw 2.0))))
                    (abs (- (+ ty (/ th 2.0)) (+ fy (/ fh 2.0)))))))
      (and along (+ along (* 2 gap) (/ offset 4.0))))))

(defun ebox--nearest (from candidates direction)
  "Return the node in CANDIDATES nearest to rect FROM in DIRECTION."
  (let (best best-score)
    (dolist (node candidates best)
      (let* ((rect (ebox--node-rect node))
             (score (and rect (ebox--direction-score from rect direction))))
        (when (and score (or (null best-score) (< score best-score)))
          (setq best node best-score score))))))

(defun ebox--group-members (mount group)
  "Return GROUP's focusable member stops in MOUNT in tab order."
  (cl-remove-if-not (lambda (stop) (eq (ebox--focus-group stop nil) group))
                    (ebox--raw-stops mount group)))

(defun ebox--direction-group-target (mount group current from direction forward root)
  "Return next directional target inside GROUP from CURRENT, or nil."
  (let* ((orientation (plist-get (ebox-node-inter group) :focus-group))
         (members (if (null root)
                      (ebox--group-members mount group)
                    (cl-remove-if-not (lambda (stop) (ebox--nodes-within-p stop root))
                                      (ebox--group-members mount group)))))
    (if (eq orientation 'grid)
        (ebox--nearest from (delq current (copy-sequence members)) direction)
      (when (memq direction (if (eq orientation 'vertical) '(up down) '(left right)))
        (let ((index (cl-position current members)))
          (and index (> (if forward (1+ index) index) 0)
               (nth (if forward (1+ index) (1- index)) members)))))))

(defun ebox-focus-direction (direction &optional buffer-or-name root)
  "Move focus toward DIRECTION, one of `up', `down', `left' or `right'.
ROOT, when non-nil, restricts candidate stops and participating groups to
ROOT or its descendants."
  (unless (memq direction '(up down left right))
    (signal 'wrong-type-argument (list '(member up down left right) direction)))
  (let* ((mount (ebox--mount-for buffer-or-name))
         (current (ebox-focused-node buffer-or-name))
         (scope (ebox--focus-scope mount))
         (group (and current (ebox--focus-group current scope)))
         (group (and group (or (null root) (ebox--nodes-within-p group root)) group))
         (forward (memq direction '(down right)))
         (from (if current (ebox--node-rect current) (ebox-mount-focus-anchor mount)))
         target)
    (cond
     ((and (null current) (null from))
      (let ((stops (cl-remove-if-not
                    (lambda (stop) (or (null root) (ebox--nodes-within-p stop root)))
                    (ebox--tab-stops mount))))
        (setq target (if forward (car stops) (car (last stops))))))
     (group
      (setq target (ebox--direction-group-target
                    mount group current from direction forward root))))
    (unless target
      (let* ((stops (ebox--raw-stops mount scope))
             (candidates (cl-remove-if
                          (lambda (stop)
                            (or (eq stop current)
                                (and root (not (ebox--nodes-within-p stop root)))
                                (and group (eq (ebox--focus-group stop scope) group))))
                          stops))
             (near (and from (ebox--nearest from candidates direction)))
             (near-group (and near (ebox--focus-group near scope)))
             (near-group (and near-group
                              (or (null root) (ebox--nodes-within-p near-group root))
                              near-group)))
        (setq target (if near-group
                         (ebox--group-entry mount near-group
                                            (ebox--group-members mount near-group))
                       near))))
    (when target (ebox-focus target buffer-or-name))))

(defun ebox-focus-scope (&optional buffer-or-name)
  "Return the active focus scope of BUFFER-OR-NAME.
Returns the active `:focus-scope local' subtree when focus is inside one,
else the innermost visible `:focus-scope modal' node, else the mount root."
  (let ((mount (ebox--mount-for buffer-or-name)))
    (ebox-focused-node buffer-or-name)
    (ebox--focus-scope mount)))

(defun ebox-focus-stops (&optional buffer-or-name)
  "Return every focus stop of BUFFER-OR-NAME's active scope in tab order."
  (let ((mount (ebox--mount-for buffer-or-name)))
    (ebox-focused-node buffer-or-name)
    (ebox--raw-stops mount (ebox--focus-scope mount))))

(defun ebox-focus-edge (last &optional buffer-or-name root)
  "Focus the first member of the focused node's group, or the LAST one.
Outside a group, focus the first or LAST stop of the active focus scope."
  (let* ((mount (ebox--mount-for buffer-or-name))
         (current (ebox-focused-node buffer-or-name))
         (scope (or root (ebox--focus-scope mount)))
         (_ (unless (ebox--node-live-p scope mount)
              (user-error "Ebox focus root is not mounted")))
         (group (and current (not (eq current scope))
                     (ebox-node-ancestor-p scope current)
                     (ebox--focus-group current scope)))
         (stops (if group (ebox--group-members mount group)
                  (ebox--tab-stops mount scope))))
    (unless stops (user-error "No Ebox focus stop"))
    (ebox-focus (if last (car (last stops)) (car stops)) buffer-or-name)))

(defun ebox--direction-command (direction)
  "Return a command moving focus toward DIRECTION or scrolling past the end."
  (lambda ()
    (interactive)
    (unless (ebox-focus-direction direction)
      (pcase direction
        ('down (ebox-scroll-down))
        ('up (ebox-scroll-up))))))

(defun ebox-call-with-input (node reader &optional buffer-or-name)
  "Call zero-argument READER for visible, enabled NODE in BUFFER-OR-NAME.
Return its result when NODE is still available afterwards; otherwise signal
`ebox-input-cancelled'."
  (let* ((mount (ebox--mount-for buffer-or-name))
         (focus (ebox-mount-focus mount)))
    (unless (ebox--focusable-p node mount)
      (user-error "Ebox input target is not available"))
    (let (result)
      (unwind-protect
          (setq result (funcall reader))
        (when (eq (ebox-buffer-mount (ebox-mount-buffer mount)) mount)
          (cond ((ebox--focusable-p node mount)
                 (ebox--set-mount-state mount 'focus node))
                ((ebox--focusable-p focus mount)
                 (ebox--set-mount-state mount 'focus focus)))))
      (unless (and (eq (ebox-buffer-mount (ebox-mount-buffer mount)) mount)
                   (ebox--focusable-p node mount))
        (signal 'ebox-input-cancelled (list node)))
      result)))

(provide 'ebox-focus)

;;; ebox-focus.el ends here
