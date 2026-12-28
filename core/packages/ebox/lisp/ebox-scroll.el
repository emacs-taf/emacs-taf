;;; ebox-scroll.el --- Interaction state, scrolling, wheel, and swipe gestures -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Provides derived interaction selector states (`focus', `active', `disabled'),
;; mount/node liveness helpers, container scroll offset and scroll-into-view,
;; keyboard/wheel/pixel-pointer scrolling, and two-finger horizontal swipes.

;;; Code:

(require 'cl-lib)
(require 'mwheel)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)

(define-error 'ebox-input-cancelled "Ebox input target is no longer available" 'quit)

(defvar ebox--focused-node-fn nil
  "Hook `(BUFFER-OR-NAME) -> NODE-OR-NIL' registered by `ebox-focus'.")

(defvar ebox--around-scroll-fn nil
  "Hook `(NODE OLD-OFFSET NEW-OFFSET APPLY-FN)' registered by `ebox-cursor'.")

;;;; Derived selector states and liveness

(defun ebox--interaction-states (node)
  "Return NODE's interaction-derived selector states."
  (let ((mount (ebox--ctx-mount)) states)
    (when (plist-get (ebox-node-inter node) :disabled) (push "disabled" states))
    (when (and (ebox-node-hover node)
               (not (member "hover" (ebox-node-states node))))
      (push "hover" states))
    (when mount
      (when (eq node (ebox-mount-active mount)) (push "active" states))
      (when (eq node (ebox-mount-focus mount)) (push "focus" states)))
    states))

(setq ebox--derived-states-function #'ebox--interaction-states)

(defun ebox--node-live-p (node mount)
  "Return non-nil when NODE is laid out under MOUNT's root.
A text node has no box of its own; it is live when its parent is."
  (and node mount
       (ebox-node-layout (if (ebox-node-text-p node)
                             (ebox-node-parent node)
                           node))
       (eq (ebox-node-root node) (ebox-mount-root mount))
       (buffer-live-p (ebox-mount-buffer mount))))

(defun ebox--node-enabled-p (node)
  "Return non-nil unless NODE or an ancestor is disabled."
  (let ((ok t))
    (while (and ok node)
      (when (plist-get (ebox-node-inter node) :disabled) (setq ok nil))
      (setq node (ebox-node-parent node)))
    ok))

(defun ebox--mount-for (buffer-or-name)
  "Return the mount of BUFFER-OR-NAME or signal `user-error'."
  (or (ebox-buffer-mount buffer-or-name)
      (user-error "No mounted Ebox tree in %s"
                  (if buffer-or-name buffer-or-name (buffer-name)))))

(defun ebox--set-mount-state (mount slot node)
  "Set MOUNT's interaction SLOT (focus or active) to NODE and restyle."
  (let ((old (if (eq slot 'focus) (ebox-mount-focus mount) (ebox-mount-active mount))))
    (unless (eq old node)
      (if (eq slot 'focus)
          (setf (ebox-mount-focus mount) node)
        (setf (ebox-mount-active mount) node))
      (ebox-with-batch
        (when (ebox--node-live-p old mount) (ebox-node-restyle old))
        (when node (ebox-node-restyle node))))))

;;;; Scrolling

(defcustom ebox-scroll-step 3
  "Lines scrolled by one wheel step or `ebox-scroll-down'."
  :type 'integer
  :group 'ebox)

(defun ebox--scrollable-p (node)
  "Return non-nil when NODE clips scrollable content."
  (let ((geo (ebox-node-layout node)))
    (and geo (memq (ebox-cs-overflow (ebox-node-cs node)) '(scroll auto))
         (> (ebox-geo-ch geo) (ebox-geo-vh geo)))))

(defun ebox--scroll-chain-for-node (node)
  "Return scrollable nodes containing NODE, innermost first."
  (let (chain)
    (while node
      (when (ebox--scrollable-p node) (push node chain))
      (setq node (if (and (ebox-node-cs node) (ebox--abs-p node))
                     (ebox-node-host node)
                   (ebox-node-parent node))))
    (nreverse chain)))

(defun ebox--scroll-chain (position)
  "Return scrollable nodes containing buffer POSITION, innermost first."
  (when-let* ((node (and (integer-or-marker-p position) (ebox-node-at position))))
    (ebox--scroll-chain-for-node node)))

(defun ebox-node-scroll-offset (node)
  "Return NODE's scroll offset in lines."
  (let ((geo (ebox-node-layout node))
        (offset (ebox-node-scroll node)))
    (if geo
        (max 0 (min offset (- (ebox-geo-ch geo) (ebox-geo-vh geo))))
      offset)))

(defun ebox-node-set-scroll (node offset)
  "Scroll NODE's content to OFFSET lines, clamped; return the applied offset."
  (let* ((geo (ebox-node-layout node))
         (limit (if geo (max 0 (- (ebox-geo-ch geo) (ebox-geo-vh geo))) 0))
         (offset (max 0 (min offset limit)))
         (shown (ebox-node-scroll-offset node)))
    (unless (= offset shown)
      (let ((apply-scroll
             (lambda ()
               (setf (ebox-node-pinned node) (>= offset limit)
                     (ebox-node-scroll node) offset)
               (let ((mount (ebox--mount-of node)))
                 (if (and geo mount (zerop (logand (ebox-node-dirty node) 15)))
                     (progn
                       (setf (ebox-geo-scroll geo) offset)
                       (push (list node 0 (ebox-node-h node) (ebox-node-h node))
                             (ebox-mount-report mount))
                       (ebox--enqueue node))
                   (ebox--mark node ebox--d-layout))
                 (ebox--settle))
               (when-let* ((fn (plist-get (ebox-node-inter node) :scroll)))
                 (funcall fn offset)))))
        (if (functionp ebox--around-scroll-fn)
            (funcall ebox--around-scroll-fn node shown offset apply-scroll)
          (funcall apply-scroll)))
      (setf (ebox-node-pinned node) (>= offset limit)))
    (when (= offset shown)
      (setf (ebox-node-pinned node) (>= offset limit)
            (ebox-node-scroll node) offset))
    offset))

(defun ebox--scroll-target-bounds (node)
  "Return `(TOP . HEIGHT)' in root lines for NODE, resolving inline paragraphs."
  (if (and (ebox-node-layout node) (> (ebox-node-h node) 0))
      (cons (ebox--item-top-in-root node) (ebox-node-h node))
    (let ((owner node) para)
      (while (and owner (not para))
        (let ((geo (ebox-node-layout owner)))
          (setq para (and geo (ebox--para-of geo node))))
        (unless para (setq owner (ebox-node-parent owner))))
      (if para
          (cons (ebox--item-top-in-root para) (ebox-para-h para))
        (cons (ebox--item-top-in-root node) (ebox-node-h node))))))

(defun ebox-node-scroll-into-view (node &optional align)
  "Scroll NODE's scrolling ancestors so its lines show; return NODE."
  (unless (memq align '(nil start end))
    (signal 'wrong-type-argument (list '(member nil start end) align)))
  (let ((scroller (ebox--clip-parent node)))
    (while scroller
      (when (ebox--scrollable-p scroller)
        (pcase-let* ((geo (ebox-node-layout scroller))
                     (offset (ebox-geo-scroll geo))
                     (`(,node-top . ,node-h) (ebox--scroll-target-bounds node))
                     (top (+ (- node-top
                                (ebox--item-top-in-root scroller)
                                (ebox-geo-mt geo) (ebox-geo-pt geo))
                             offset))
                     (bottom (+ top node-h))
                     (vh (ebox-geo-vh geo)))
          (cond ((eq align 'start) (ebox-node-set-scroll scroller top))
                ((eq align 'end) (ebox-node-set-scroll scroller (- bottom vh)))
                ((< top offset) (ebox-node-set-scroll scroller top))
                ((> bottom (+ offset vh))
                 (ebox-node-set-scroll scroller (min top (- bottom vh)))))))
      (setq scroller (ebox--clip-parent scroller))))
  node)

(defun ebox--scroll-by (delta position fallback &optional focus-fallback)
  "Scroll the node chain at POSITION by DELTA lines; FALLBACK gets the rest."
  (let ((rest delta)
        (chain (or (ebox--scroll-chain position)
                   (and focus-fallback ebox--focused-node-fn
                        (when-let* ((focus (funcall ebox--focused-node-fn (current-buffer))))
                          (ebox--scroll-chain-for-node focus))))))
    (dolist (node chain)
      (unless (zerop rest)
        (let* ((old (ebox-node-scroll-offset node))
               (new (ebox-node-set-scroll node (+ old rest))))
          (setq rest (- rest (- new old))))))
    (unless (zerop rest)
      (condition-case nil
          (funcall fallback rest)
        ((beginning-of-buffer end-of-buffer) nil)))))

(defun ebox--tree-fits-window-p (window)
  "Return non-nil when WINDOW's whole buffer fits its body."
  (when (window-live-p window)
    (let* ((body (window-body-height window t))
           (limit (+ body
                     (window-header-line-height window)
                     (window-tab-line-height window)
                     1)))
      (<= (cdr (window-text-pixel-size window (point-min) (point-max)
                                       nil limit))
          body))))

(defun ebox--scroll-window (lines)
  "Scroll the selected window by LINES that no scroller consumed."
  (let ((win (selected-window)))
    (if (> lines 0)
        (unless (or (ebox--tree-fits-window-p win)
                    (and (window-live-p win)
                         (pos-visible-in-window-p (point-max) win)))
          (scroll-up lines))
      (scroll-down (- lines)))))

(defun ebox-scroll-down (&optional n)
  "Scroll the content at point down by N lines (default `ebox-scroll-step')."
  (interactive "P")
  (ebox--scroll-by (if n (prefix-numeric-value n) ebox-scroll-step)
                   (point) #'ebox--scroll-window t))

(defun ebox-scroll-up (&optional n)
  "Scroll the content at point up by N lines (default `ebox-scroll-step')."
  (interactive "P")
  (ebox-scroll-down (- (if n (prefix-numeric-value n) ebox-scroll-step))))

(defun ebox--page-lines (arg &optional position)
  "Return the page size in lines for prefix ARG at POSITION (default point)."
  (if arg
      (prefix-numeric-value arg)
    (let* ((pos (or position (point)))
           (scroller (or (car (ebox--scroll-chain pos))
                         (and ebox--focused-node-fn
                              (when-let* ((focus (funcall ebox--focused-node-fn
                                                          (current-buffer))))
                                (car (ebox--scroll-chain-for-node focus))))))
           (vh (and scroller
                    (when-let* ((geo (ebox-node-layout scroller)))
                      (ebox-geo-vh geo))))
           (base (if (and (integerp vh) (> vh 0))
                     vh
                   (window-body-height)))
           (overlap (min next-screen-context-lines (max 0 (1- base)))))
      (max 1 (- base overlap)))))

(defun ebox-scroll-page-down (&optional arg)
  "Scroll the content at point down by a page, or ARG lines."
  (interactive "P")
  (ebox-scroll-down (ebox--page-lines arg (point))))

(defun ebox-scroll-page-up (&optional arg)
  "Scroll the content at point up by a page, or ARG lines."
  (interactive "P")
  (ebox-scroll-up (ebox--page-lines arg (point))))

(defun ebox--wheel (event delta)
  "Scroll the content under wheel EVENT by DELTA lines."
  (let* ((start (event-start event))
         (window (posn-window start)))
    (if (and (window-live-p window) (null (posn-area start))
             (ebox-buffer-mount (window-buffer window)))
        (with-selected-window window
          (ebox--scroll-by delta (posn-point start) #'ebox--scroll-window))
      (mwheel-scroll event))))

(defun ebox-wheel-scroll-down (event)
  "Scroll the content under wheel EVENT down."
  (interactive "e")
  (ebox--wheel event ebox-scroll-step))

(defun ebox-wheel-scroll-up (event)
  "Scroll the content under wheel EVENT up."
  (interactive "e")
  (ebox--wheel event (- ebox-scroll-step)))

(defun ebox-pointer-wheel (buffer-or-name x y delta-lines)
  "Scroll scrollable ancestors at pixel (X, Y) in BUFFER-OR-NAME by DELTA-LINES.
Return the signed number of lines consumed by nested scrollable containers."
  (let ((consumed 0))
    (when-let* ((mount (ebox-buffer-mount buffer-or-name))
                (node (ebox-node-at-pixel buffer-or-name x y)))
      (with-current-buffer (ebox-mount-buffer mount)
        (let ((rest delta-lines)
              (cur node))
          (while (and cur (not (zerop rest)))
            (when (ebox--scrollable-p cur)
              (let* ((old (ebox-node-scroll-offset cur))
                     (new (ebox-node-set-scroll cur (+ old rest)))
                     (used (- new old)))
                (setq rest (- rest used)
                      consumed (+ consumed used))))
            (setq cur (if (and (ebox-node-cs cur) (ebox--abs-p cur))
                          (ebox-node-host cur)
                        (ebox-node-parent cur)))))))
    consumed))

;;;; Swipe gestures

(defcustom ebox-swipe-distance 60
  "Horizontal pixels a two-finger gesture travels before it counts as a swipe."
  :type 'number
  :group 'ebox)

(defcustom ebox-swipe-quiet 0.35
  "Seconds without horizontal wheel events that end a swipe gesture."
  :type 'number
  :group 'ebox)

(defvar ebox--swipe-state nil
  "Current gesture as (TIME DIRECTION DISTANCE FIRED).")

(defun ebox--swipe-direction (event)
  "Return the finger direction, `left' or `right', of horizontal wheel EVENT."
  (let ((right (eq (event-basic-type event) 'wheel-left)))
    (if (bound-and-true-p mouse-wheel-flip-direction)
        (if right 'left 'right)
      (if right 'right 'left))))

(defun ebox--swipe-target (position)
  "Return the innermost enabled node with a `:swipe' handler at POSITION."
  (let ((node (and (integer-or-marker-p position) (ebox-node-at position)))
        found)
    (while (and node (not found))
      (let ((inter (ebox-node-inter node)))
        (if (and (plist-get inter :swipe) (not (plist-get inter :disabled)))
            (setq found node)
          (setq node (if (and (ebox-node-cs node) (ebox--abs-p node))
                         (ebox-node-host node)
                       (ebox-node-parent node))))))
    found))

(defun ebox-wheel-swipe (event)
  "Recognize a horizontal two-finger swipe from wheel EVENT."
  (interactive "e")
  (let* ((start (event-start event))
         (window (posn-window start))
         (now (float-time))
         (direction (ebox--swipe-direction event))
         (delta (nth 4 event))
         (travel (if (and (consp delta) (numberp (car delta)))
                     (abs (car delta))
                   ebox-swipe-distance))
         (state ebox--swipe-state))
    (when (or (null state) (> (- now (nth 0 state)) ebox-swipe-quiet)
              (not (eq direction (nth 1 state))))
      (setq state (list now direction 0 nil)))
    (setf (nth 0 state) now
          (nth 2 state) (+ (nth 2 state) travel))
    (setq ebox--swipe-state state)
    (when (and (not (nth 3 state)) (>= (nth 2 state) ebox-swipe-distance)
               (window-live-p window) (null (posn-area start)))
      (setf (nth 3 state) t)
      (with-current-buffer (window-buffer window)
        (when-let* ((node (ebox--swipe-target (posn-point start))))
          (funcall (plist-get (ebox-node-inter node) :swipe) direction))))))

(provide 'ebox-scroll)

;;; ebox-scroll.el ends here
