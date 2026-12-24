;;; etaf-keys-workspace.el --- Base navigation maps, direction, drag and transient maps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Workspace fallback keymaps (`etaf-base-map' and modal guard base map),
;; pane/search/toggle/dismiss base commands, keyboard drag/resize steps,
;; directional movement (`etaf-direction'), IME ASCII restoration, and
;; transient keymap management (`etaf-transient-begin').

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys-core)

(defvar-local etaf--keys-alist nil
  "Single emulation keymap slot owning the Runtime buffer's keyboard state.")
(put 'etaf--keys-alist 'permanent-local t)

(add-to-list 'emulation-mode-map-alists 'etaf--keys-alist)

;;;; Base commands (`etaf-base-map' & modal core)

(defconst etaf--keys-printing-events
  (mapcar #'vector (number-sequence ?\s ?~))
  "Single ASCII printing events.")

(defconst etaf--keys-direction-events
  '(([left] . left) ([right] . right) ([up] . up) ([down] . down))
  "Physical arrow events mapped to direction symbols.")

(defconst etaf--keys-step-events
  '(([left] . (-1 . 0)) ([right] . (1 . 0)) ([up] . (0 . -1)) ([down] . (0 . 1))
    ([?\C-b] . (-1 . 0)) ([?\C-f] . (1 . 0)) ([?\C-p] . (0 . -1)) ([?\C-n] . (0 . 1)))
  "Events stepping a focused separator or slider with `(DX . DY)' cells.")

(defconst etaf--keys-page-down-events
  (list (vconcat (kbd "C-v")) (vconcat (kbd "<next>"))
        (vconcat (kbd "<kp-next>")) (vconcat (kbd "M-n")))
  "Default page-down events.")

(defconst etaf--keys-page-up-events
  (list (vconcat (kbd "M-v")) (vconcat (kbd "<prior>"))
        (vconcat (kbd "<kp-prior>")) (vconcat (kbd "M-p"))
        (vconcat (kbd "S-SPC")) (vconcat (kbd "<backspace>"))
        (vconcat (kbd "DEL")))
  "Default page-up events.")

(defun etaf--keys-base-cmd (name fn)
  "Create an uninterned interactive command symbol NAME calling FN."
  (let ((sym (make-symbol (symbol-name name))))
    (fset sym (lambda () (interactive) (funcall fn)))
    sym))

(defun etaf--keys-app-quit-or-close ()
  "Close the current ETAF application buffer, or quit the window."
  (if (functionp etaf-keys-close-function)
      (funcall etaf-keys-close-function)
    (quit-window)))

(defun etaf--keys-interactive-runtime (&optional runtime)
  "Return mounted RUNTIME or signal `user-error' when invoked interactively."
  (let ((rt (or runtime (etaf-current-runtime)
                (etaf-runtime-for-buffer (current-buffer)))))
    (if (and (etaf-runtime-p rt) (etaf-runtime-mounted-p rt))
        rt
      (if runtime
          (etaf-runtime-require-mounted runtime)
        (user-error "The ETAF Runtime is no longer mounted")))))

(defun etaf--keys-dismiss-dwim (&optional from-quit-p)
  "Pop one active modal, transient or dismissable layer on current Runtime.
When FROM-QUIT-P is non-nil (`C-g') and no layer is open, run `keyboard-quit'."
  (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (if (not (and runtime (etaf-runtime-mounted-p runtime)))
        (if from-quit-p
            (keyboard-quit)
          (user-error "The ETAF Runtime is no longer mounted"))
      (let* ((chain (etaf--keys-chain runtime))
             (boundary-p (and chain
                              (etaf--keys-boundary-p runtime (car (last chain)))))
             (dismiss-ref (etaf--keys-dismiss-ref runtime chain))
             (rt-dismiss (and (not boundary-p)
                              (etaf-runtime-ext-get runtime 'dismiss-handler))))
        (cond
         ((cl-some (lambda (fn)
                     (and (functionp fn) (funcall fn runtime nil)))
                   etaf-keys-dismiss-functions)
          t)
         (dismiss-ref
          (etaf-dispatch-event runtime dismiss-ref 'dismiss))
         ((functionp rt-dismiss)
          (etaf--keys-run runtime nil rt-dismiss))
         (from-quit-p
          (keyboard-quit))
         (t nil))))))

(defun etaf--keys-has-dismissable-layer-p (runtime)
  "Return non-nil when RUNTIME currently has an active dismissable layer."
  (let* ((chain (etaf--keys-chain runtime))
         (boundary-p (and chain
                          (etaf--keys-boundary-p runtime (car (last chain))))))
    (and (or (cl-some (lambda (fn)
                        (and (functionp fn) (funcall fn runtime t)))
                      etaf-keys-dismiss-functions)
             (and (functionp etaf-keys-help-active-function)
                  (funcall etaf-keys-help-active-function runtime))
             (etaf--keys-dismiss-ref runtime chain)
             (and (not boundary-p)
                  (functionp (etaf-runtime-ext-get runtime 'dismiss-handler))))
         t)))

(defun etaf--keys-tab-forward (&optional runtime)
  "Cycle workspace `:pane' containers on `Tab', or step form/focus stops."
  (setq runtime (etaf--keys-interactive-runtime runtime))
  (let* ((chain (etaf--keys-chain runtime))
         (boundary-p (and chain
                          (etaf--keys-boundary-p runtime (car (last chain))))))
    (unless (and (not boundary-p)
                 (functionp etaf-keys-pane-cycle-function)
                 (funcall etaf-keys-pane-cycle-function runtime 1))
      (etaf-focus-next runtime))))

(defun etaf--keys-tab-backward (&optional runtime)
  "Cycle workspace `:pane' containers backward on `S-Tab', or step focus stops."
  (setq runtime (etaf--keys-interactive-runtime runtime))
  (let* ((chain (etaf--keys-chain runtime))
         (boundary-p (and chain
                          (etaf--keys-boundary-p runtime (car (last chain))))))
    (unless (and (not boundary-p)
                 (functionp etaf-keys-pane-cycle-function)
                 (funcall etaf-keys-pane-cycle-function runtime -1))
      (etaf-focus-previous runtime))))

(defun etaf--keys-focus-first-stop ()
  "Focus the first stop in the current keyboard scope."
  (let ((rt (etaf--keys-interactive-runtime)))
    (ebox-focus-edge nil (etaf-runtime-buffer rt) (etaf--keys-scope-root rt))))

(defun etaf--keys-focus-last-stop ()
  "Focus the last stop in the current keyboard scope."
  (let ((rt (etaf--keys-interactive-runtime)))
    (ebox-focus-edge t (etaf-runtime-buffer rt) (etaf--keys-scope-root rt))))

(defun etaf--keys-space-dwim ()
  "Toggle a focused checkbox/switch/radio on `SPC', else scroll one page down."
  (let* ((rt (etaf--keys-interactive-runtime))
         (chain (etaf--keys-chain rt)))
    (if (etaf--keys-toggle-activation-ref rt chain)
        (etaf-activate rt)
      (ebox-scroll-page-down))))

(defun etaf--keys-search-focus ()
  "Focus and activate the search input in the current ETAF Runtime, if any."
  (let* ((rt (etaf--keys-interactive-runtime))
         (pane-info (and (functionp etaf-keys-pane-provider-function)
                         (funcall etaf-keys-pane-provider-function rt)))
         (panes (plist-get pane-info :panes))
         (spane (cl-find 'search panes :key (lambda (p) (plist-get p :id))))
         (target
          (or (and spane (plist-get spane :enter))
              (catch 'hit
                (dolist (entry (etaf-runtime-host-props-entries rt))
                  (let* ((ref (car entry))
                         (props (cdr entry))
                         (role (plist-get props :role)))
                    (when (and (not (plist-get props :disabled))
                               (or (eq role 'searchbox)
                                   (equal role "searchbox")))
                      (throw 'hit ref))))
                nil))))
    (unless (and target (etaf-runtime-host-node rt target))
      (user-error "No search input in this view"))
    (etaf-focus rt target)
    (when (etaf--event-handler rt target 'press)
      (etaf-dispatch-event rt target 'press))))

(defun etaf--keys-lower-buffer-binding (event)
  "Return non-nil when a non-global buffer map below ETAF binds EVENT."
  (let* ((emulation-mode-map-alists
          (cdr (memq 'etaf--keys-alist emulation-mode-map-alists)))
         (global (current-global-map)))
    (cl-some (lambda (m)
               (unless (eq m global)
                 (let ((hit (lookup-key m event t)))
                   (and hit (not (numberp hit))))))
             (current-active-maps nil nil))))

(defconst etaf--keys-boundary-guard-map
  (let ((map (make-sparse-keymap)))
    (dolist (event etaf--keys-printing-events)
      (define-key map event #'ignore))
    map)
  "Immutable parent map isolating unbound printing keys inside modal scopes.")

(defun etaf--keys-make-fallback-item (event default-cmd)
  "Return a `menu-item' running DEFAULT-CMD unless a lower map binds EVENT."
  (list 'menu-item "" nil
        :filter (lambda (_binding)
                  (unless (etaf--keys-lower-buffer-binding event)
                    default-cmd))))

(defconst etaf--keys-canvas-fallback-map
  (let ((map (make-sparse-keymap)))
    (dolist (event etaf--keys-printing-events)
      (let ((cmd (cond ((equal event [?n]) #'ebox-scroll-down)
                       ((equal event [?p]) #'ebox-scroll-up)
                       (t #'undefined))))
        (define-key map event (etaf--keys-make-fallback-item event cmd))))
    map)
  "Canvas fallback map with lowest-priority `n'/`p' scroll defaults.")

(defvar etaf-base-map (make-sparse-keymap)
  "Lowest-priority base keymap inherited by ETAF workspace buffers.
Reserves zero letters or digits against application keymaps: any key bound in
an application or pane keymap naturally overrides `etaf-base-map'.")

(defvar etaf--modal-base-map (make-sparse-keymap)
  "Base fallback keymap inside `:focus-scope' (`modal' or `local') boundaries.")

(defconst etaf--cmd-dismiss
  (etaf--keys-base-cmd 'etaf-dismiss #'etaf--keys-dismiss-dwim))
(defconst etaf--cmd-app-close
  (etaf--keys-base-cmd 'etaf-close #'etaf--keys-app-quit-or-close))

(defun etaf--keys-pre-command ()
  "Intercept `keyboard-quit' (`C-g') to pop one dismissable ETAF layer first."
  (when (eq this-command 'keyboard-quit)
    (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
      (when (and (etaf-runtime-mounted-p runtime)
                 (etaf--keys-has-dismissable-layer-p runtime))
        (setq this-command etaf--cmd-dismiss)))))

;;;; Keyboard drag, slider step & directional movement

;;;###autoload
(defun etaf-drag-step (runtime host-ref columns rows)
  "Drag HOST-REF in mounted RUNTIME by COLUMNS and ROWS from the keyboard."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (numberp columns) (numberp rows))
    (signal 'etaf-event-error
            (list "Drag step COLUMNS and ROWS must be numbers")))
  (let* ((buffer (etaf-runtime-buffer runtime))
         (node (or (etaf-runtime-host-node runtime host-ref)
                   (signal 'etaf-event-error
                           (list "No committed Host reference" host-ref))))
         (window (or (get-buffer-window buffer) (selected-window)))
         (metrics (etaf-display-metrics runtime))
         (delta (cons (* columns (plist-get metrics :char-width))
                      (* rows (plist-get metrics :line-height))))
         (base (list :event last-input-event :node node :window window
                     :buffer buffer :start (cons 0 0) :reason nil :keyboard t)))
    (etaf-dispatch-event runtime host-ref 'drag
                         (append (list :phase 'start :position (cons 0 0)
                                       :delta (cons 0 0))
                                 base)
                         t)
    (etaf-dispatch-event runtime host-ref 'drag
                         (append (list :phase 'end :position delta :delta delta)
                                 base)
                         t)
    host-ref))

(defun etaf--keys-current-step (columns rows)
  "Drag the Host whose key callback is running by COLUMNS and ROWS."
  (let ((runtime (plist-get etaf--current-event :runtime))
        (ref (plist-get etaf--current-event :host-ref)))
    (unless (and runtime ref)
      (signal 'etaf-event-error (list "Keyboard drag requires a Host key event")))
    (etaf-drag-step runtime ref columns rows)))

(defun etaf--keys-move-bindings (axis)
  "Return bindings moving a draggable Host along AXIS with `M-arrows'."
  (let (keys)
    (when (memq axis '(nil x both))
      (push (list "M-<left>" (lambda () (etaf--keys-current-step -1 0))
                  "Move left")
            keys)
      (push (list "M-<right>" (lambda () (etaf--keys-current-step 1 0))
                  "Move right")
            keys))
    (when (memq axis '(nil y both))
      (push (list "M-<up>" (lambda () (etaf--keys-current-step 0 -1))
                  "Move up")
            keys)
      (push (list "M-<down>" (lambda () (etaf--keys-current-step 0 1))
                  "Move down")
            keys))
    (nreverse keys)))

(defun etaf--keys-resize-bindings (edges)
  "Return bindings resizing a Host with EDGES via `M-S-arrows'."
  (let ((dx (cond ((memq 'right edges) 1) ((memq 'left edges) -1)))
        (dy (cond ((memq 'bottom edges) 1) ((memq 'top edges) -1)))
        keys)
    (when dx
      (push (list "M-S-<right>" (lambda () (etaf--keys-current-step dx 0))
                  "Wider")
            keys)
      (push (list "M-S-<left>" (lambda () (etaf--keys-current-step (- dx) 0))
                  "Narrower")
            keys))
    (when dy
      (push (list "M-S-<down>" (lambda () (etaf--keys-current-step 0 dy))
                  "Taller")
            keys)
      (push (list "M-S-<up>" (lambda () (etaf--keys-current-step 0 (- dy)))
                  "Shorter")
            keys))
    (nreverse keys)))

(defun etaf--keys-step-ref (runtime event)
  "Return focused separator or slider Host ref that EVENT steps, or nil."
  (when-let* ((step (cdr (assoc event etaf--keys-step-events)))
              (node (ebox-focused-node (etaf-runtime-buffer runtime)))
              (ref (etaf-runtime-node-host-ref runtime node))
              (props (etaf--keys-props runtime ref)))
    (let ((role (format "%s" (plist-get props :role)))
          (orientation (format "%s" (plist-get props :aria-orientation))))
      (and (member role '("separator" "slider"))
           (functionp (plist-get props :on-drag))
           (not (plist-get props :disabled))
           (cond ((equal orientation "vertical") (/= (car step) 0))
                 ((equal orientation "horizontal") (/= (cdr step) 0))
                 (t t))
           ref))))

(defun etaf--direction-handler (runtime ref direction)
  "Run the nearest enabled `:on-direction' handler from REF in RUNTIME."
  (cl-loop for candidate in (etaf--keys-chain runtime ref)
           for props = (etaf--keys-props runtime candidate)
           for handler = (plist-get props :on-direction)
           when (and (functionp handler) (not (plist-get props :disabled)))
           return (let ((result (funcall handler direction)))
                    (unless (memq result '(handled hold release))
                      (signal 'etaf-event-error
                              (list (format ":on-direction returned %S" result))))
                    result)))

;;;###autoload
(defun etaf-direction (direction &optional runtime)
  "Move DIRECTION (`up', `down', `left' or `right') in mounted RUNTIME."
  (interactive
   (list (intern (completing-read "Direction: " '("up" "down" "left" "right")
                                  nil t nil nil "down"))))
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (memq direction '(up down left right))
    (signal 'etaf-event-error (list (format "Unknown direction %S" direction))))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (let* ((ref (car (etaf--keys-chain runtime (etaf-focused-host-ref runtime))))
           (event (car (rassoc direction etaf--keys-direction-events)))
           (step (and event (cdr (assoc event etaf--keys-step-events)))))
      (cond
       ((memq (etaf--direction-handler runtime ref direction) '(handled hold))
        (etaf-focused-host-ref runtime))
       ((and ref step (eq (etaf--keys-step-ref runtime event) ref))
        (etaf-drag-step runtime ref (car step) (cdr step))
        ref)
       (t
        (let ((buffer (etaf-runtime-buffer runtime))
              (root (etaf--keys-scope-root runtime ref)))
          (if-let* ((node (ebox-focus-direction direction buffer root)))
              (etaf-runtime-node-host-ref runtime node)
            (pcase direction
              ('down (ebox-scroll-down 1))
              ('up (ebox-scroll-up 1)))
            nil)))))))

(defconst etaf--cmd-search
  (etaf--keys-base-cmd 'etaf-search #'etaf--keys-search-focus))
(defconst etaf--cmd-tab-fwd
  (etaf--keys-base-cmd 'etaf-tab-forward #'etaf--keys-tab-forward))
(defconst etaf--cmd-tab-bwd
  (etaf--keys-base-cmd 'etaf-tab-backward #'etaf--keys-tab-backward))
(defconst etaf--cmd-dir-up
  (etaf--keys-base-cmd 'etaf-direction-up
                       (lambda ()
                         (etaf-direction 'up (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-dir-down
  (etaf--keys-base-cmd 'etaf-direction-down
                       (lambda ()
                         (etaf-direction 'down (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-dir-left
  (etaf--keys-base-cmd 'etaf-direction-left
                       (lambda ()
                         (etaf-direction 'left (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-dir-right
  (etaf--keys-base-cmd 'etaf-direction-right
                       (lambda ()
                         (etaf-direction 'right
                                         (etaf--keys-interactive-runtime)))))
(defconst etaf--cmd-edge-first
  (etaf--keys-base-cmd 'etaf-focus-first #'etaf--keys-focus-first-stop))
(defconst etaf--cmd-edge-last
  (etaf--keys-base-cmd 'etaf-focus-last #'etaf--keys-focus-last-stop))
(defconst etaf--cmd-space
  (etaf--keys-base-cmd 'etaf-space #'etaf--keys-space-dwim))

;;;###autoload
(defun etaf-keys-bind-fallback (map key command)
  "Bind KEY in MAP to COMMAND only when no lower buffer map claims KEY."
  (let ((ev (etaf--keys-event key)))
    (when (> (length ev) 0)
      (define-key map ev (etaf--keys-make-fallback-item ev command)))))

(defun etaf--keys-bind-builtin-shell-keys (map modal-p)
  "Bind built-in help, quick-jump, caret and palette keys on base MAP."
  (when (and (stringp etaf-key-help-open)
             (not (string-empty-p etaf-key-help-open)))
    (define-key map (vconcat (kbd etaf-key-help-open)) 'etaf-help))
  (when (and (stringp etaf-key-quick-jump)
             (not (string-empty-p etaf-key-quick-jump)))
    (define-key map (vconcat (kbd etaf-key-quick-jump)) 'etaf-quick-jump))
  (when (and (stringp etaf-key-caret-toggle)
             (not (string-empty-p etaf-key-caret-toggle)))
    (define-key map (vconcat (kbd etaf-key-caret-toggle)) 'etaf-caret-toggle))
  (unless modal-p
    (when (and (stringp etaf-key-palette-open)
               (not (string-empty-p etaf-key-palette-open)))
      (define-key map (etaf--keys-event etaf-key-palette-open) 'etaf-palette))
    (etaf-keys-bind-fallback map "." 'etaf-item-actions-open-current)))

(defun etaf--keys-bind-navigation-primitives (map modal-p)
  "Populate shared navigation primitives on MAP (MODAL-P restricts workspace)."
  (when modal-p
    (define-key map [escape] etaf--cmd-dismiss))
  (unless modal-p
    (define-key map (kbd "q")
                (etaf--keys-make-fallback-item [?q] etaf--cmd-app-close))
    (define-key map (kbd "/")
                (etaf--keys-make-fallback-item [?/] etaf--cmd-search)))
  (etaf--keys-bind-builtin-shell-keys map modal-p)
  (dolist (fn etaf-keys-base-binding-functions)
    (when (functionp fn)
      (funcall fn map modal-p)))
  (dolist (ev (list (vconcat (kbd "TAB")) (vconcat (kbd "<tab>"))))
    (define-key map ev (if modal-p #'etaf-focus-next etaf--cmd-tab-fwd)))
  (dolist (ev (list (vconcat (kbd "S-TAB")) (vconcat (kbd "<backtab>"))))
    (define-key map ev (if modal-p #'etaf-focus-previous etaf--cmd-tab-bwd)))
  (define-key map [up] etaf--cmd-dir-up)
  (define-key map [down] etaf--cmd-dir-down)
  (define-key map [left] etaf--cmd-dir-left)
  (define-key map [right] etaf--cmd-dir-right)
  (when etaf-key-control-directions
    (define-key map [?\C-p] etaf--cmd-dir-up)
    (define-key map [?\C-n] etaf--cmd-dir-down)
    (define-key map [?\C-b] etaf--cmd-dir-left)
    (define-key map [?\C-f] etaf--cmd-dir-right))
  (when (eq etaf-direction-scheme 'vim)
    (define-key map [?k] etaf--cmd-dir-up)
    (define-key map [?j] etaf--cmd-dir-down)
    (define-key map [?h] etaf--cmd-dir-left)
    (define-key map [?l] etaf--cmd-dir-right))
  (define-key map [home] etaf--cmd-edge-first)
  (define-key map [?\M-<] etaf--cmd-edge-first)
  (define-key map [end] etaf--cmd-edge-last)
  (define-key map [?\M->] etaf--cmd-edge-last)
  (define-key map [13] #'etaf-activate)
  (define-key map [return] #'etaf-activate)
  (define-key map [32] (if modal-p
                           (lambda ()
                             (interactive)
                             (let* ((rt (etaf--keys-interactive-runtime))
                                    (ch (etaf--keys-chain rt)))
                               (when (etaf--keys-toggle-activation-ref rt ch)
                                 (etaf-activate rt))))
                         (etaf--keys-make-fallback-item [32] etaf--cmd-space)))
  (unless modal-p
    (dolist (ev etaf--keys-page-down-events)
      (define-key map ev
                  (etaf--keys-make-fallback-item ev #'ebox-scroll-page-down)))
    (dolist (ev etaf--keys-page-up-events)
      (define-key map ev
                  (etaf--keys-make-fallback-item ev #'ebox-scroll-page-up)))))

(defun etaf--keys-rebuild-base-maps ()
  "Rebuild `etaf-base-map' and `etaf--modal-base-map' from options and hooks."
  (setcdr etaf-base-map nil)
  (etaf--keys-bind-navigation-primitives etaf-base-map nil)
  (set-keymap-parent etaf-base-map etaf--keys-canvas-fallback-map)
  (setcdr etaf--modal-base-map nil)
  (etaf--keys-bind-navigation-primitives etaf--modal-base-map t)
  (set-keymap-parent etaf--modal-base-map etaf--keys-boundary-guard-map))

;;;###autoload
(defun etaf-keys-rebuild-base-maps ()
  "Rebuild `etaf-base-map' and refresh keymap stacks across mounted Runtimes."
  (etaf--keys-rebuild-base-maps)
  (when (functionp etaf--keys-sync-all-function)
    (funcall etaf--keys-sync-all-function)))

(setq etaf--keys-rebuild-base-maps-function #'etaf-keys-rebuild-base-maps)
(let ((prebound nil))
  (when (keymapp etaf-base-map)
    (map-keymap (lambda (ev b) (push (cons (vector ev) b) prebound))
                etaf-base-map))
  (etaf--keys-rebuild-base-maps)
  (dolist (pair (nreverse prebound))
    (define-key etaf-base-map (car pair) (cdr pair))))

;;;; IME return-to-ASCII helper

(defun etaf--keys-ensure-ascii-input (runtime)
  "Switch back to ASCII input when RUNTIME returns to `navigation' state."
  (when (and runtime
             (etaf-runtime-mounted-p runtime)
             (eq (or (etaf-runtime-ext-get runtime 'key-state) 'navigation)
                 'navigation))
    (when etaf-key-auto-ascii-on-navigation
      (let ((buf (etaf-runtime-buffer runtime)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when current-input-method
              (condition-case err
                  (deactivate-input-method)
                (error (etaf--warn-error 'keys-ime err)))))
          (when (and (not noninteractive)
                     (eq (window-buffer (selected-window)) buf)
                     (not (minibufferp (current-buffer)))
                     (not (frame-parent (selected-frame))))
            (cond
             ((fboundp 'sis-set-english)
              (condition-case err
                  (funcall 'sis-set-english)
                (error (etaf--warn-error 'keys-ime err))))
             ((fboundp 'mac-select-input-source)
              (condition-case err
                  (funcall 'mac-select-input-source "com.apple.keylayout.ABC")
                (error (etaf--warn-error 'keys-ime err)))))))))
    (run-hook-with-args 'etaf-key-navigation-enter-hook runtime)))

;;;; Transient keymaps (`Escape' & `C-g' clean cancel)

(defun etaf--transient-populate-map (map bindings)
  "Populate transient MAP from BINDINGS (keymap or list); return HAS-ESCAPE."
  (let ((has-escape nil))
    (cond
     ((keymapp bindings)
      (map-keymap
       (lambda (ev binding)
         (when (or (equal ev ?\C-g) (equal (vector ev) [?\C-g]))
           (signal 'etaf-runtime-error
                   (list "Transient keymap cannot override C-g")))
         (when (or (eq ev 'escape) (equal (vector ev) [escape]))
           (setq has-escape t))
         (define-key map (vector ev) binding))
       bindings))
     ((proper-list-p bindings)
      (dolist (entry bindings)
        (let* ((raw-key (car entry))
               (cmd (if (consp (cdr entry)) (cadr entry) (cdr entry)))
               (ev (etaf--keys-event raw-key)))
          (when (and (> (length ev) 0)
                     (equal (vector (aref ev 0)) [?\C-g]))
            (signal 'etaf-runtime-error
                    (list "Transient keymap cannot override C-g")))
          (when (equal ev [escape])
            (setq has-escape t))
          (define-key map ev cmd))))
     (t
      (signal 'etaf-runtime-error
              (list "Transient bindings must be a keymap or list" bindings))))
    has-escape))

(defun etaf--transient-begin (bindings keep-pred on-exit on-cancel prompt)
  "Internal implementation of `etaf-transient-begin'."
  (let* ((map (make-sparse-keymap))
         (has-escape (etaf--transient-populate-map map bindings))
         (exited nil)
         (raw-exit nil)
         (finish (lambda ()
                   (unless exited
                     (setq exited t)
                     (when (functionp raw-exit)
                       (let ((fn raw-exit))
                         (setq raw-exit nil)
                         (funcall fn)))
                     (when (functionp on-exit)
                       (funcall on-exit)))))
         (cancel (lambda ()
                   (interactive)
                   (funcall finish)
                   (when (functionp on-cancel)
                     (funcall on-cancel)))))
    (unless has-escape
      (define-key map [escape] cancel))
    (define-key map [?\C-g] cancel)
    (when (stringp prompt)
      (message "%s" prompt))
    (setq raw-exit
          (set-transient-map
           map
           (when keep-pred
             (lambda () (and (not exited) (funcall keep-pred))))
           finish))
    finish))

;;;###autoload
(cl-defun etaf-transient-begin (bindings &key keep-pred on-exit on-cancel prompt)
  "Install a transient keymap with unified `Escape' and `C-g' cancellation.
BINDINGS is a sparse keymap or list of `(KEY COMMAND)' pairs.  Signals
`etaf-runtime-error' if BINDINGS attempts to override `C-g'.  Both `Escape'
and `C-g' cancel cleanly via ON-CANCEL; ON-EXIT runs once when finished."
  (etaf--transient-begin bindings keep-pred on-exit on-cancel prompt))

(provide 'etaf-keys-workspace)
;;; etaf-keys-workspace.el ends here
