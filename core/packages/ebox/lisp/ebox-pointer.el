;;; ebox-pointer.el --- Interactive decoration, hover feedback, and activation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Decorates composed lines with interactive text properties (`ebox-node',
;; `keymap', `help-echo', `pointer', `mouse-face'), constructs author keymaps
;; and help callbacks, manages purely visual `:hover-content' and `:hover'
;; pointer feedback, and implements activation and pixel-pointer APIs.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-paint-backdrop)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)
(require 'ebox-scroll)
(require 'ebox-focus)
(require 'ebox-drag)

;;;; Text properties of interactive nodes

(defun ebox--face-plist (face)
  "Return FACE, a plist or a list of plists, as one plist."
  (cond ((null face) nil)
        ((keywordp (car-safe face)) face)
        (t (apply #'append (delq nil face)))))

(defun ebox--hover-face (node value)
  "Return the native mouse face for NODE with :hover-style VALUE."
  (unless (and (proper-list-p value) (zerop (% (length value) 2)))
    (signal 'ebox-error (list "Ebox :hover-style must be an even plist" value)))
  (let* ((cs (ebox-node-cs node))
         (face (copy-sequence (ebox--face-plist (and cs (ebox-cs-face cs)))))
         (deco-color nil)
         (deco-style nil))
    (cl-loop for (key val) on value by #'cddr do
             (unless (memq key ebox--hover-properties)
               (signal 'ebox-error (list "Ebox :hover-style does not support" key)))
             (pcase key
               (:color (setq face (plist-put face :foreground val)))
               (:background-color (setq face (plist-put face :background val)))
               (:font-weight
                (setq face (plist-put face :weight
                                      (ebox--emacs-weight (ebox--css-weight val 400)))))
               (:font-style (setq face (plist-put face :slant val)))
               (:text-decoration-line
                (let ((lines (if (listp val) val (list val))))
                  (if (equal lines '(none))
                      (setq face (plist-put (plist-put (plist-put face :underline nil)
                                                       :overline nil)
                                            :strike-through nil))
                    (when (memq 'underline lines)
                      (setq face (plist-put face :underline t)))
                    (when (memq 'line-through lines)
                      (setq face (plist-put face :strike-through t)))
                    (when (memq 'overline lines)
                      (setq face (plist-put face :overline t))))))
               (:text-decoration-style (setq deco-style val))
               (:text-decoration-color
                (setq deco-color (if (eq val 'currentColor)
                                     'foreground-color
                                   val)))))
    (when (or deco-color (and deco-style (not (eq deco-style 'solid))))
      (let ((ul (plist-get face :underline)))
        (when ul
          (let ((spec (append (and deco-color (list :color deco-color))
                              (and (eq deco-style 'wavy) (list :style 'wave)))))
            (setq face (plist-put face :underline (or spec t))))))
      (when (and deco-color (eq (plist-get face :overline) t))
        (setq face (plist-put face :overline deco-color)))
      (when (and deco-color (eq (plist-get face :strike-through) t))
        (setq face (plist-put face :strike-through deco-color))))
    (ebox--intern-face face)))

(defvar ebox--empty-keymap (make-sparse-keymap)
  "Keymap that blocks an ancestor's keymap on explicit nil.")

(defun ebox--inter-text-properties (node)
  "Return text properties painting NODE's interaction capabilities."
  (or (ebox-node-inter-cache node)
      (let ((inter (ebox-node-inter node))
            (props (list 'ebox-node (ebox--node-handle node))))
        (when (plist-member inter :keymap)
          (setq props (append props
                              (list 'keymap
                                    (if (plist-get inter :disabled) ebox--empty-keymap
                                      (or (plist-get inter :keymap) ebox--empty-keymap))
                                    'rear-nonsticky '(keymap)))))
        (when (and (plist-get inter :disabled) (not (plist-member inter :keymap)))
          (setq props (append props (list 'keymap ebox--empty-keymap
                                          'rear-nonsticky '(keymap)))))
        (when (plist-member inter :help-echo)
          (let ((help (plist-get inter :help-echo)))
            (when (and (functionp help) (not (symbolp help)))
              (setq help (ebox--make-internal-command "ebox-help-echo" help)))
            (setq props (append props (list 'help-echo help)))))
        (when (plist-member inter :pointer)
          (setq props (append props (list 'pointer (plist-get inter :pointer)))))
        (when (plist-member inter :hover-style)
          (setq props (append props (list 'mouse-face
                                          (and (plist-get inter :hover-style)
                                               (ebox--hover-face
                                                node
                                                (plist-get inter :hover-style)))))))
        (setf (ebox-node-inter-cache node) props))))

(defconst ebox--help-absent (make-symbol "ebox-help-absent")
  "`ebox-help-echo' marker for a probe run with no help of its own.")

(defun ebox--fill-property (string property value)
  "Put PROPERTY VALUE on the parts of STRING where it is absent."
  (let ((pos 0) (len (length string)))
    (while (< pos len)
      (let ((next (or (next-property-change pos string len) len)))
        (unless (plist-member (text-properties-at pos string) property)
          (put-text-property pos next property value string))
        (setq pos next)))))

(defun ebox--fill-help (string value)
  "Fill STRING's `help-echo' with VALUE, composing painted hover probes."
  (let ((pos 0) (len (length string)))
    (while (< pos len)
      (let* ((next (min (or (next-single-property-change pos 'help-echo string len) len)
                        (or (next-single-property-change pos 'ebox-help-echo string len) len)))
             (props (text-properties-at pos string)))
        (cond
         ((not (eq (plist-get props 'help-echo) #'ebox--hover-help))
          (unless (plist-member props 'help-echo)
            (put-text-property pos next 'help-echo value string)))
         ((eq (plist-get props 'ebox-help-echo) ebox--help-absent)
          (put-text-property pos next 'ebox-help-echo value string)))
        (setq pos next)))))

(defun ebox--hover-face-for-run (props value base-fam base-ov-set)
  "Derive effective `mouse-face' for a run with PROPS from base VALUE."
  (let ((face (plist-get props 'face)))
    (cond
     ((null value) nil)
     ((plist-get props 'ebox-kitty-image)
      (let ((fg (and face (ebox--face-attribute face :foreground)))
            (hbg (ebox--face-attribute value :background))
            (fbg (and face (ebox--face-attribute face :background))))
        (cond
         ((and fg (or hbg fbg))
          (ebox--intern-face (list :foreground fg :background (or hbg fbg))))
         (fg (ebox--intern-face (list :foreground fg)))
         (t face))))
     ((plist-get props 'ebox-border)
      (or face value))
     (t
      (let* ((fam (and face (ebox--face-attribute face :family)))
             (ov (and face (ebox--face-attribute face :overline)))
             (border-ov (and ov (or (stringp ov) (not base-ov-set)) ov))
             (ul (and face (ebox--face-attribute face :underline)))
             (border-ul (and (consp ul) (plist-get ul :position) ul))
             (res value))
        (when border-ov (setq res (ebox--merge-face-attr res :overline border-ov)))
        (when border-ul (setq res (ebox--merge-face-attr res :underline border-ul)))
        (when (and fam (not (equal fam base-fam)))
          (setq res (ebox--intern-face
                     (if (keywordp (car-safe res))
                         (list (ebox--family-face fam) res)
                       (cons (ebox--family-face fam) res)))))
        res)))))

(defun ebox--fill-mouse-face (string value)
  "Put absent `mouse-face' runs in STRING with VALUE."
  (let ((pos 0) (len (length string))
        (base-fam (and value (ebox--face-attribute value :family)))
        (base-ov-set (and value (plist-member (ebox--face-plist value) :overline))))
    (while (< pos len)
      (let* ((next (min (or (next-single-property-change pos 'mouse-face string len) len)
                        (or (next-single-property-change pos 'face string len) len)
                        (or (next-single-property-change pos 'ebox-border string len) len)
                        (or (next-single-property-change pos 'ebox-kitty-image string len) len)))
             (props (text-properties-at pos string)))
        (unless (plist-member props 'mouse-face)
          (put-text-property pos next 'mouse-face
                             (ebox--hover-face-for-run props value base-fam base-ov-set)
                             string))
        (setq pos next)))))

(defvar-local ebox--pointer-help nil
  "Effective help the pointer last reported in this buffer, or nil.")

(defvar ebox--pointer-hover-buffer nil
  "Mounted buffer currently owning pointer hover paint.")

(defconst ebox-hover-guard-interval 0.1
  "Seconds between pointer checks while feedback is painted.")

(defvar-local ebox--hover-guard-timer nil
  "Timer that keeps pointer feedback valid while it paints in this buffer.")

(defun ebox--hover-help (window object position)
  "Report pointer entry at POSITION and return the painted help text."
  (let ((original (and (integer-or-marker-p position)
                       (or (bufferp object) (stringp object))
                       (get-text-property position 'ebox-help-echo object))))
    (when (eq original ebox--help-absent) (setq original nil))
    (when (and (bufferp object) (integer-or-marker-p position))
      (with-current-buffer object
        (ebox--pointer-enter window position)
        (unless (equal original ebox--pointer-help)
          (when (and (null original) ebox--pointer-help
                     (functionp show-help-function))
            (funcall show-help-function nil))
          (setq-local ebox--pointer-help original))))
    (if (functionp original)
        (funcall original window object position)
      original)))

(defun ebox--fill-hover-help (string mouse-face-only)
  "Give STRING a `help-echo' probe that reports pointer entry."
  (let ((pos 0) (len (length string)))
    (while (< pos len)
      (let* ((next-help (or (next-single-property-change pos 'help-echo string len) len))
             (next (if mouse-face-only
                       (min next-help
                            (or (next-single-property-change pos 'mouse-face string len) len))
                     next-help))
             (props (text-properties-at pos string)))
        (when (or (not mouse-face-only) (plist-get props 'mouse-face))
          (unless (plist-member props 'ebox-help-echo)
            (put-text-property pos next 'ebox-help-echo
                               (if (plist-member props 'help-echo)
                                   (plist-get props 'help-echo)
                                 ebox--help-absent)
                               string))
          (put-text-property pos next 'help-echo #'ebox--hover-help string))
        (setq pos next)))))

(defun ebox--decorate-interactive (node line &optional fresh)
  "Return LINE carrying NODE's interaction properties."
  (let* ((hidden (ebox--hidden-p node))
         (inter (ebox-node-inter node))
         (props (and (not hidden) (ebox--inter-text-properties node)))
         (copy (if fresh line (copy-sequence line)))
         (hover-restyle (and (not hidden) (ebox--hover-needs-restyle-p node)))
         (hover-content (and (not hidden) (plist-get inter :hover-content)))
         (hover-cb (and (not hidden) (functionp (plist-get inter :hover))))
         (mount (ebox--ctx-mount)))
    (while props
      (cond
       ((eq (car props) 'help-echo) (ebox--fill-help copy (cadr props)))
       ((eq (car props) 'mouse-face) (ebox--fill-mouse-face copy (cadr props)))
       (t (ebox--fill-property copy (car props) (cadr props))))
      (setq props (cddr props)))
    (when (and mount (or hover-restyle hover-content hover-cb))
      (setf (ebox-mount-hover-p mount) t)
      (ebox--fill-hover-help
       copy
       (and (not (or hover-content hover-cb))
            (not (ebox--node-scopes-use-hover-p node)))))
    copy))

(setq ebox--decorate-function #'ebox--decorate-interactive)

;;;; Keymaps, help, and activation

(defun ebox--focused-at-point ()
  "Return the focused node when point is at its first painted character."
  (let* ((mount ebox--buffer-mount)
         (focus (and mount (ebox-mount-focus mount))))
    (when (and (ebox--node-live-p focus mount)
               (eql (point) (ebox-node-position focus)))
      focus)))

(defun ebox--focus-around-point ()
  "Return the focused node when point lies inside its painted subtree."
  (let* ((mount ebox--buffer-mount)
         (focus (and mount (ebox-mount-focus mount)))
         (here (and (ebox--node-live-p focus mount) (ebox-node-at))))
    (and here (ebox-node-ancestor-p focus here) focus)))

(defun ebox--focused-key (focus)
  "Run the key just typed for FOCUS instead of the node under point."
  (let* ((keys (this-command-keys-vector))
         (keys (if (> (length keys) 0) keys (kbd "RET")))
         (map (ebox--declared-keymap focus))
         (own (and (keymapp map) (lookup-key map keys)))
         (beneath (lambda ()
                    (let ((covering (list (get-char-property (point) 'keymap)
                                          (get-char-property (point) 'local-map))))
                      (lookup-key (cl-remove-if (lambda (m) (memq m covering))
                                                (current-active-maps t))
                                  keys)))))
    (cond
     ((commandp own)
      (let ((last-input-event (aref keys (1- (length keys))))
            (ebox--dispatching-activation t))
        (command-execute own)))
     ((commandp (setq own (funcall beneath)))
      (command-execute own))
     (t (user-error "%s is undefined for the focused node"
                    (key-description keys))))))

(defun ebox--command (callback &optional activation-p)
  "Wrap CALLBACK as an uninterned command symbol; ACTIVATION-P uses logical focus."
  (ebox--make-internal-command
   (if activation-p "ebox-activate-command" "ebox-key-command")
   (lambda (&optional event)
     (interactive (list (and (mouse-event-p last-input-event) last-input-event)))
     (if (null event)
         (let ((focus (and activation-p (not ebox--dispatching-activation)
                           (ebox--focus-around-point))))
           (if focus (ebox--focused-key focus) (funcall callback)))
       (let* ((position (event-start event))
              (window (posn-window position)))
         (unless (and (window-live-p window) (null (posn-area position)))
           (user-error "Ebox activation requires a live text window"))
         (with-current-buffer (window-buffer window)
           (funcall callback)))))))

(defconst ebox--activation-keys '([13] [return] [32] [mouse-1])
  "Keys an :activate callback receives when the keymap has no :drag.")

(defun ebox--keymap-add-binding (map entry keys)
  "Validate and install alist binding ENTRY on MAP, returning updated KEYS."
  (unless (and (consp entry) (functionp (cdr entry)))
    (error "Ebox keymap bindings require a key and a callback"))
  (let ((key (car entry)) (callback (cdr entry)))
    (unless (or (stringp key) (vectorp key))
      (error "Ebox keymap keys must be strings or vectors"))
    (unless (or (autoloadp (indirect-function callback))
                (zerop (car (func-arity callback))))
      (error "Ebox keymap callbacks must accept zero arguments"))
    (setq key (vconcat (kbd (if (stringp key) key (key-description key)))))
    (when (zerop (length key))
      (error "Ebox keymap keys must not be empty"))
    (when (cl-some (lambda (other)
                     (let ((n (min (length key) (length other))))
                       (equal (cl-subseq key 0 n) (cl-subseq other 0 n))))
                   keys)
      (error "Ebox keymap binding overlaps an existing key: %s"
             (key-description key)))
    (define-key map key (ebox--command callback))
    (cons key keys)))

(defun ebox-keymap-create (&rest options)
  "Create a native keymap from OPTIONS."
  (unless (and (proper-list-p options) (zerop (% (length options) 2)))
    (error "Ebox keymap options must be an even plist"))
  (let ((map (make-sparse-keymap)) seen keys)
    (cl-loop for (key _value) on options by #'cddr do
             (unless (memq key '(:activate :keyboard :bindings :drag
                                 :drag-lock-modifier :drag-edge))
               (error "Unknown Ebox keymap option: %S" key))
             (when (memq key seen)
               (error "Repeated Ebox keymap option: %S" key))
             (push key seen))
    (let ((activate (plist-get options :activate))
          (keyboard (if (plist-member options :keyboard)
                        (plist-get options :keyboard)
                      t))
          (drag (plist-get options :drag))
          (lock (plist-get options :drag-lock-modifier))
          (edge (plist-get options :drag-edge))
          (bindings (plist-get options :bindings)))
      (when (and lock (not (memq lock '(shift control meta super hyper))))
        (error "Ebox :drag-lock-modifier must be a supported modifier: %S" lock))
      (when (and lock (not drag))
        (error "Ebox :drag-lock-modifier requires :drag"))
      (when (and drag (not (functionp drag)))
        (error "Ebox :drag callback must accept one gesture argument"))
      (unless (proper-list-p bindings)
        (error "Ebox keymap :bindings must be an alist"))
      (when activate
        (let* ((command (ebox--command activate t))
               (act-keys (cond
                          ((and keyboard drag) (butlast ebox--activation-keys))
                          (keyboard ebox--activation-keys)
                          (drag nil)
                          (t (list [mouse-1])))))
          (dolist (key act-keys)
            (define-key map key command)
            (push key keys))
          (unless drag
            (define-key map [double-mouse-1] command)
            (define-key map [triple-mouse-1] command)
            (set-keymap-parent map ebox--press-claim-keymap))))
      (dolist (entry bindings)
        (setq keys (ebox--keymap-add-binding map entry keys)))
      (when drag
        (let ((track (ebox--make-internal-command
                      "ebox-drag-command"
                      (lambda (press)
                        (interactive (list last-input-event))
                        (ebox--track-drag
                         press drag nil
                         (and lock (memq lock (event-modifiers press)))
                         edge)))))
          (dolist (event ebox--claimed-mouse-events)
            (unless (lookup-key map (vector event))
              (define-key map (vector event)
                          (if (memq 'down (event-modifiers event)) track #'ignore)))))))
    map))

(defun ebox-help-create (function)
  "Adapt zero-argument FUNCTION to a native `help-echo' callback."
  (unless (and (functionp function)
               (or (autoloadp (indirect-function function))
                   (zerop (car (func-arity function)))))
    (error "Ebox help requires a zero-argument function"))
  (ebox--make-internal-command
   "ebox-help-echo"
   (lambda (window object _position)
     (let ((buffer (cond ((bufferp object) object)
                         ((overlayp object) (overlay-buffer object))
                         ((and (stringp object) (window-live-p window))
                          (window-buffer window)))))
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (let ((value (funcall function)))
             (unless (or (null value) (stringp value))
               (error "Ebox help function must return a string or nil"))
             value)))))))

(defun ebox-activate (&optional position noerror)
  "Invoke the RET binding of the node at POSITION, defaulting to point."
  (interactive)
  (let* ((focused (and (null position) (ebox--focused-at-point)))
         (position (or position (point)))
         (map (cond
               (focused (ebox--declared-keymap focused))
               ((and (integer-or-marker-p position)
                     (<= (point-min) position) (< position (point-max))
                     (not (eq (char-after position) ?\n)))
                (get-text-property position 'keymap))))
         (command (and (keymapp map) (lookup-key map (kbd "RET")))))
    (if (commandp command)
        (let ((last-input-event ?\r)
              (ebox--dispatching-activation t))
          (command-execute command))
      (unless noerror (user-error "No Ebox RET command at position")))))

(defun ebox--interaction-move (count)
  "Move point COUNT keymap owners forward (negative: backward)."
  (unless (ebox-buffer-mount) (user-error "Current buffer has no Ebox tree"))
  (if (zerop count) (point)
    (let* ((origin (point))
           (current (and (< origin (point-max)) (ebox--event-owner origin)))
           (seen (make-hash-table :test 'eq))
           (position (point-min)) stops)
      (while (< position (point-max))
        (let* ((end (next-single-property-change position 'ebox-node nil (point-max)))
               (owner (ebox--event-owner position)))
          (while (and (< position end) (eq (char-after position) ?\n))
            (setq position (1+ position)))
          (when (and owner (< position end) (not (gethash owner seen)))
            (puthash owner t seen)
            (push (cons position owner) stops))
          (setq position end)))
      (when (> count 0) (setq stops (nreverse stops)))
      (let* ((eligible (cl-remove-if-not
                        (lambda (stop)
                          (and (not (eq (cdr stop) current))
                               (if (> count 0) (> (car stop) origin) (< (car stop) origin))))
                        stops))
             (target (nth (1- (abs count)) eligible)))
        (unless target
          (user-error "No %s Ebox interaction" (if (> count 0) "next" "previous")))
        (goto-char (car target))))))

(defun ebox-next-interaction (&optional count)
  "Move point to the next keymap owner COUNT times; return the position."
  (interactive "p")
  (ebox--interaction-move (or count 1)))

(defun ebox-previous-interaction (&optional count)
  "Move point to the previous keymap owner COUNT times; return the position."
  (interactive "p")
  (ebox--interaction-move (- (or count 1))))

;;;; Purely visual `:hover-content' and pointer hover tracking

(defun ebox--hover-target (node)
  "Return the text node whose display text NODE's :hover-content overlays."
  (if (eq (ebox-node-tag node) 'text) node
    (let (found)
      (ebox--do-kids (child node)
        (when (and (not found) (eq (ebox-node-tag child) 'text))
          (setq found child)))
      found)))

(defun ebox--hover-group (node)
  "Return NODE's hover group key, or NODE itself."
  (or (plist-get (ebox-node-inter node) :hover-group) node))

(defun ebox--hover-content-owner (node)
  "Return the innermost ancestor-or-self of NODE with :hover-content."
  (while (and node (not (plist-get (ebox-node-inter node) :hover-content)))
    (setq node (ebox-node-parent node)))
  node)

(defun ebox--hover-content-sync (mount owner)
  "Sync MOUNT's transient `:hover-content' display to OWNER's group."
  (let ((group (and owner (ebox--hover-group owner))))
    (unless (equal group (ebox-mount-hover mount))
      (when (ebox-mount-hover mount) (ebox--hover-restore mount))
      (when group (ebox--hover-activate mount group)))))

(defun ebox--hover-owner (position)
  "Return the innermost node with :hover-content painted at POSITION."
  (ebox--hover-content-owner
   (and (< position (point-max)) (ebox--text-node-at position))))

(defun ebox--hover-members (mount group)
  "Return MOUNT's hover-content nodes in GROUP."
  (if (ebox-node-p group) (list group)
    (let (members)
      (ebox-node-walk
       (ebox-mount-root mount)
       (lambda (node)
         (let ((inter (ebox-node-inter node)))
           (when (and (plist-get inter :hover-content)
                      (equal (plist-get inter :hover-group) group))
             (push node members)))))
      members)))

(defun ebox--hover-restore (mount)
  "Clear transient visual hover text installed for MOUNT's active hover group."
  (ebox-with-batch
    (dolist (target (ebox-mount-hover-saved mount))
      (when (ebox-node-hover-text target)
        (setf (ebox-node-hover-text target) nil)
        (when (ebox-node-parent target)
          (ebox--mark target ebox--d-layout)))))
  (setf (ebox-mount-hover mount) nil
        (ebox-mount-hover-saved mount) nil))

(defun ebox--hover-activate (mount group)
  "Show transient `:hover-content' for GROUP in MOUNT without mutating DOM text."
  (let (targets)
    (ebox-with-batch
      (dolist (node (ebox--hover-members mount group))
        (let* ((target (ebox--hover-target node))
               (value (plist-get (ebox-node-inter node) :hover-content))
               (content (if (functionp value)
                            (with-current-buffer (ebox-mount-buffer mount) (funcall value))
                          value)))
          (when (and target (stringp content))
            (push target targets)
            (unless (equal-including-properties content (ebox-node-hover-text target))
              (setf (ebox-node-hover-text target) content)
              (ebox--mark target ebox--d-layout))))))
    (setf (ebox-mount-hover mount) group
          (ebox-mount-hover-saved mount) targets)))

(defun ebox--focus-hover (mount node)
  "Show the hover content of NODE's hover owner in MOUNT, or restore it."
  (ebox--hover-content-sync mount (ebox--hover-content-owner node)))

(setq ebox--focus-hover-fn #'ebox--focus-hover)

(defvar-local ebox--pointer-hover-entries nil
  "Active `(NODE . MODE)' pairs currently holding restyled pointer hover.")

(defun ebox--cancel-hover-guard ()
  "Cancel the current buffer's hover guard timer if active."
  (when (timerp ebox--hover-guard-timer)
    (cancel-timer ebox--hover-guard-timer))
  (setq ebox--hover-guard-timer nil))

(defun ebox--pointer-hover-active-p ()
  "Return non-nil when the current buffer has any live pointer feedback."
  (or ebox--pointer-hover-entries
      ebox--pointer-hover-node
      (and ebox--buffer-mount
           (or (ebox-mount-hover ebox--buffer-mount)
               (ebox-mount-hover-cb ebox--buffer-mount)))))

(defun ebox--restyle-hover-entries (leaf &optional buffer-point)
  "Return `(NODE . MODE)' restyle-hover entries for LEAF, or nil.
Pure-face `:hover-style' nodes without `:hover' ECSS selectors return nil so
native Emacs `mouse-face' handles hover with zero style or buffer churn."
  (when (and (ebox-node-p leaf) (ebox--node-enabled-p leaf))
    (let ((style-owner nil)
          (style-done nil)
          (cur leaf)
          entries)
      (when (or (null buffer-point)
                (get-text-property buffer-point 'mouse-face))
        (while (and cur (not style-done))
          (let ((inter (ebox-node-inter cur)))
            (when (plist-member inter :hover-style)
              (setq style-done t
                    style-owner (and (plist-get inter :hover-style)
                                     (ebox--hover-needs-restyle-p cur)
                                     cur))))
          (setq cur (ebox-node-parent cur))))
      (setq cur leaf)
      (while cur
        (cond
         ((eq cur style-owner)
          (push (cons cur t) entries))
         ((ebox--node-scopes-use-hover-p cur)
          (push (cons cur 'ecss) entries)))
        (setq cur (ebox-node-parent cur)))
      (nreverse entries))))

(defun ebox--apply-pointer-hover-entries (entries)
  "Transition the current buffer's restyled hover set to ENTRIES."
  (unless (equal entries ebox--pointer-hover-entries)
    (let ((old-entries ebox--pointer-hover-entries))
      (setq ebox--pointer-hover-entries entries
            ebox--pointer-hover-node (caar entries)
            ebox--pointer-hover-buffer (and entries (current-buffer)))
      (ebox--mutation
        (dolist (pair old-entries)
          (let ((old (car pair)))
            (when (and (not (assq old entries))
                       (ebox-node-p old)
                       (ebox--node-live-p old ebox--buffer-mount))
              (setf (ebox-node-hover old) nil)
              (ebox--mark old ebox--d-style))))
        (dolist (pair entries)
          (let ((node (car pair))
                (mode (cdr pair)))
            (when (and (not (eq (cdr (assq node old-entries)) mode))
                       (ebox-node-p node)
                       (ebox--node-live-p node ebox--buffer-mount))
              (setf (ebox-node-hover node) mode)
              (ebox--mark node ebox--d-style))))))))

(defun ebox--clear-pointer-hover (&optional no-restyle)
  "Remove pointer paint from the current buffer without changing its text.
When NO-RESTYLE is non-nil, clear hover flags without scheduling a flush."
  (ebox--cancel-hover-guard)
  (let ((old (or ebox--pointer-hover-entries
                 (and ebox--pointer-hover-node
                      (list (cons ebox--pointer-hover-node t))))))
    (setq ebox--pointer-hover-entries nil
          ebox--pointer-hover-node nil)
    (when (eq ebox--pointer-hover-buffer (current-buffer))
      (setq ebox--pointer-hover-buffer nil))
    (when old
      (if no-restyle
          (dolist (pair old)
            (when (ebox-node-p (car pair))
              (setf (ebox-node-hover (car pair)) nil)))
        (ebox--mutation
          (dolist (pair old)
            (when (ebox-node-p (car pair))
              (setf (ebox-node-hover (car pair)) nil)
              (when (ebox--node-live-p (car pair) ebox--buffer-mount)
                (ebox--mark (car pair) ebox--d-style)))))))))

(defun ebox--release-mount-hover (mount)
  "Clear pointer hover state, transient hover text, and callbacks for MOUNT."
  (ebox--clear-pointer-hover t)
  (when (ebox-mount-hover mount)
    (dolist (target (ebox-mount-hover-saved mount))
      (when (ebox-node-hover-text target)
        (setf (ebox-node-hover-text target) nil)))
    (setf (ebox-mount-hover mount) nil
          (ebox-mount-hover-saved mount) nil))
  (when (ebox-mount-hover-cb mount)
    (ebox--hover-cb-sync mount nil))
  (setq-local ebox--pointer-help nil))

(setq ebox--hover-release-fn #'ebox--release-mount-hover)

(defun ebox--paint-pointer-hover (node)
  "Paint NODE's restyle-requiring hover in the current buffer, or clear for nil."
  (ebox--apply-pointer-hover-entries
   (and (ebox-node-p node)
        (ebox--hover-needs-restyle-p node)
        (list (cons node t)))))

(defun ebox--pointer-hover-entries-at (point)
  "Return restyle-hover `(NODE . MODE)' entries painted at buffer POINT."
  (when (and (integer-or-marker-p point) (< point (point-max)))
    (ebox--restyle-hover-entries
     (ebox--text-node-at point)
     point)))

(defun ebox--pointer-buffer-position (window)
  "Return WINDOW's buffer position under the mouse pointer, or nil."
  (let* ((pmouse (mouse-pixel-position))
         (has-px (and (numberp (car-safe (cdr-safe pmouse)))
                      (numberp (cdr-safe (cdr-safe pmouse)))))
         (mouse (if has-px pmouse (mouse-position)))
         (frame (car-safe mouse))
         (x (car-safe (cdr-safe mouse)))
         (y (cdr-safe (cdr-safe mouse))))
    (when (and (eq frame (window-frame window)) (numberp x) (numberp y))
      (let* ((edges (if has-px (window-pixel-edges window) (window-edges window)))
             (left (- x (nth 0 edges)))
             (top (- y (nth 1 edges))))
        (when (and (>= left 0) (>= top 0))
          (let ((posn (posn-at-x-y left top window t)))
            (when (and (eq (posn-window posn) window)
                       (null (posn-area posn))
                       (integer-or-marker-p (posn-point posn)))
              (posn-point posn))))))))

(defun ebox--hover-cb-chain (position)
  "Return enabled nodes at POSITION carrying a `:hover' callback, innermost first."
  (ebox--node-hover-cb-chain
   (and (integer-or-marker-p position)
        (< position (point-max))
        (ebox--text-node-at position))))

(defun ebox--hover-cb-sync (mount new-nodes)
  "Update MOUNT's hovered `:hover' callback chain to NEW-NODES."
  (let ((old-nodes (ebox-mount-hover-cb mount)))
    (unless (equal old-nodes new-nodes)
      (setf (ebox-mount-hover-cb mount) new-nodes)
      (dolist (node old-nodes)
        (unless (memq node new-nodes)
          (when-let* ((fn (plist-get (ebox-node-inter node) :hover))
                      ((functionp fn)))
            (condition-case err
                (funcall fn nil)
              (error (message "ebox: hover leave callback error: %S" err))))))
      (dolist (node new-nodes)
        (unless (memq node old-nodes)
          (when-let* ((fn (plist-get (ebox-node-inter node) :hover))
                      ((functionp fn)))
            (condition-case err
                (funcall fn t)
              (error (message "ebox: hover enter callback error: %S" err)))))))))

(defun ebox--pointer-enter (window position)
  "Adopt pointer hover at POSITION in WINDOW."
  (when (and (window-live-p window)
             (eq (window-buffer window) (current-buffer))
             (integer-or-marker-p position)
             (bound-and-true-p ebox-buffer-mode)
             (ebox-buffer-mount))
    (ebox--update-pointer-hover position nil)
    (when (and (ebox--pointer-hover-active-p)
               (not (timerp ebox--hover-guard-timer)))
      (setq ebox--hover-guard-timer
            (run-at-time ebox-hover-guard-interval nil
                         #'ebox--hover-guard (current-buffer))))))

(defun ebox--hover-guard (buffer)
  "Follow the pointer while BUFFER paints pointer feedback."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (and (bound-and-true-p ebox-buffer-mode)
                    (ebox-buffer-mount)
                    (ebox--pointer-hover-active-p)))
          (setq ebox--hover-guard-timer nil)
        (let* ((mouse (mouse-position))
               (pmouse (mouse-pixel-position))
               (frame (car mouse))
               (mx (and (consp (cdr mouse)) (cadr mouse)))
               (my (and (consp (cdr mouse)) (cddr mouse))))
          (if (and (null mx) (null my)
                   (null (car-safe (cdr-safe pmouse)))
                   (not (display-graphic-p (or frame (car-safe pmouse) (selected-frame)))))
              (setq ebox--hover-guard-timer nil)
            (let* ((at (and (wholenump mx) (wholenump my) (window-at mx my frame)))
                   (position (and (windowp at)
                                  (eq frame (window-frame at))
                                  (eq (window-buffer at) buffer)
                                  (ebox--pointer-buffer-position at))))
              (if position
                  (progn
                    (ebox--update-pointer-hover position nil)
                    (if (ebox--pointer-hover-active-p)
                        (setq ebox--hover-guard-timer
                              (run-at-time ebox-hover-guard-interval nil
                                           #'ebox--hover-guard buffer))
                      (setq ebox--hover-guard-timer nil)))
                (ebox--pointer-leave)))))))))

(defun ebox--update-pointer-hover (position area)
  "Paint pointer feedback for POSITION in the current buffer."
  (let ((inside (null area)))
    (ebox--apply-pointer-hover-entries
     (and inside (ebox--pointer-hover-entries-at position)))
    (when ebox--buffer-mount
      (ebox--hover-content-sync
       ebox--buffer-mount
       (and inside (integer-or-marker-p position)
            (ebox--hover-owner position)))
      (ebox--hover-cb-sync
       ebox--buffer-mount
       (and inside (integer-or-marker-p position)
            (ebox--hover-cb-chain position))))
    (unless (ebox--pointer-hover-active-p)
      (ebox--cancel-hover-guard))))

(defun ebox--pointer-leave ()
  "Release pointer feedback in the current buffer and stop tracking."
  (ebox--clear-pointer-hover)
  (when-let* ((mount ebox--buffer-mount))
    (when (ebox-mount-hover mount)
      (ebox--hover-restore mount)
      (ebox--focus-hover mount (ebox-mount-focus mount)))
    (when (ebox-mount-hover-cb mount)
      (ebox--hover-cb-sync mount nil)))
  (setq-local ebox--pointer-help nil)
  (kill-local-variable 'track-mouse))

(defun ebox--hover-event (event)
  "Update pointer feedback for mouse-movement EVENT."
  (clear-this-command-keys)
  (let* ((position (event-end event))
         (window (and (consp position) (posn-window position)))
         (point (and (consp position) (posn-point position)))
         (area (and (consp position) (posn-area position)))
         (buffer (and (window-live-p window) (window-buffer window)))
         (mount (and buffer (ebox-buffer-mount buffer))))
    (when (and (buffer-live-p ebox--pointer-hover-buffer)
               (not (eq buffer ebox--pointer-hover-buffer)))
      (with-current-buffer ebox--pointer-hover-buffer
        (ebox--pointer-leave)))
    (if (and mount (eq buffer (current-buffer)))
        (with-current-buffer buffer
          (ebox--update-pointer-hover point area))
      (ebox--pointer-leave))))

;;;; Pixel pointer API (alternative paint targets)

(defun ebox--node-effective-pointer (node)
  "Return effective `:pointer' cursor symbol for NODE, respecting blockers."
  (let ((cur node) (found nil) (done nil))
    (while (and cur (not done))
      (let ((inter (ebox-node-inter cur)))
        (cond
         ((plist-get inter :disabled) (setq done t))
         ((plist-member inter :pointer)
          (setq found (plist-get inter :pointer) done t))))
      (setq cur (ebox-node-parent cur)))
    found))

(defun ebox--node-hover-cb-chain (node)
  "Return enabled ancestors-or-self of NODE carrying `:hover', innermost first."
  (let ((cur node) result)
    (while cur
      (let ((inter (ebox-node-inter cur)))
        (when (and (functionp (plist-get inter :hover))
                   (not (plist-get inter :disabled)))
          (push cur result)))
      (setq cur (ebox-node-parent cur)))
    (nreverse result)))

(defun ebox-pointer-set-hover (buffer-or-name node)
  "Set hovered target of BUFFER-OR-NAME to NODE (or nil on pointer leave)."
  (when-let* ((mount (ebox-buffer-mount buffer-or-name)))
    (with-current-buffer (ebox-mount-buffer mount)
      (let ((live (and (ebox-node-p node) (ebox--node-live-p node mount) node)))
        (ebox--apply-pointer-hover-entries
         (and live (ebox--restyle-hover-entries live)))
        (ebox--hover-content-sync mount (ebox--hover-content-owner live))
        (ebox--hover-cb-sync mount (and live (ebox--node-hover-cb-chain live)))
        (and live (ebox--node-effective-pointer live))))))

(defun ebox-pointer-activate (buffer-or-name x y &optional key)
  "Activate the interactive node at pixel (X, Y) in BUFFER-OR-NAME."
  (when-let* ((mount (ebox-buffer-mount buffer-or-name))
              (hit (ebox-node-at-pixel buffer-or-name x y))
              (owner (ebox--keymap-owner hit)))
    (with-current-buffer (ebox-mount-buffer mount)
      (when (ebox--node-enabled-p owner)
        (when (ebox--focusable-p owner mount)
          (ebox-focus owner (current-buffer)))
        (let* ((map (ebox--declared-keymap owner))
               (command (and (keymapp map)
                             (or (lookup-key map (or key [mouse-1]))
                                 (lookup-key map (kbd "RET"))))))
          (when (commandp command)
            (let ((last-input-event ?\r)
                  (ebox--dispatching-activation t))
              (command-execute command))
            owner))))))

(provide 'ebox-pointer)

;;; ebox-pointer.el ends here
