;;; ebox-mode.el --- Mounted buffer mode, keymaps, and raw key passthrough -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Defines `ebox-buffer-mode', its pointer-only and standalone keyboard
;; keymaps, wide-graphic cursor suppression, and raw key passthrough sessions.
;; Buffers mounted with `:keyboard-owner host' install only the pointer map
;; without installing `ebox-buffer-mode-map'.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-writer)
(require 'ebox-buffer)
(require 'ebox-query)
(require 'ebox-scroll)
(require 'ebox-focus)
(require 'ebox-drag)
(require 'ebox-pointer)
(require 'ebox-input)
(require 'ebox-cursor)
(require 'ebox-region)

;;;; Raw key passthrough sessions

(cl-defstruct (ebox--passthrough-session (:constructor ebox--passthrough-session-make)
                                         (:copier nil))
  "Raw key passthrough session anchored to one mounted Ebox node."
  mount node on-leave on-end emulation overlay opening done)

(defun ebox--passthrough-check (session)
  "Signal unless SESSION is a passthrough session."
  (unless (ebox--passthrough-session-p session)
    (signal 'ebox-input-error (list "Expected a passthrough session" session))))

(defun ebox--passthrough-current ()
  "Return the current buffer's live passthrough session, or nil."
  (let* ((mount ebox--buffer-mount)
         (session (and mount (ebox-mount-session mount))))
    (and (ebox--passthrough-session-p session) session)))

(defun ebox--passthrough-inside-p (session pos)
  "Return non-nil when buffer POS lies inside SESSION's node subtree or rows."
  (let* ((node (ebox--passthrough-session-node session))
         (hit (and (integerp pos) (< pos (point-max)) (ebox-node-at pos))))
    (or (and hit (ebox-node-ancestor-p node hit))
        (let ((spans (and (integerp pos) (ebox-node-row-spans node))))
          (cl-some (lambda (span)
                     (and (>= pos (cadr span)) (< pos (cddr span))))
                   spans)))))

(defun ebox--passthrough-pointer-outside-p (session event)
  "Return non-nil when pointer EVENT lands outside SESSION's node box."
  (when (and (consp event)
             (memq (event-basic-type event) '(mouse-1 mouse-2 mouse-3)))
    (let* ((posn (or (event-start event) (event-end event)))
           (window (and (consp posn) (posn-window posn)))
           (area (and (consp posn) (posn-area posn)))
           (pos (and (consp posn) (posn-point posn)))
           (buffer (ebox-mount-buffer (ebox--passthrough-session-mount session))))
      (and (windowp window)
           (eq (window-buffer window) buffer)
           (null area)
           (integerp pos)
           (not (ebox--passthrough-inside-p session pos))))))

(defun ebox--passthrough-pre-command ()
  "Leave a passthrough session when a pointer press lands outside its node."
  (when-let* ((session (ebox--passthrough-current)))
    (if (ebox--passthrough-session-opening session)
        (setf (ebox--passthrough-session-opening session) nil)
      (when (ebox--passthrough-pointer-outside-p session last-command-event)
        (when-let* ((cb (ebox--passthrough-session-on-leave session)))
          (funcall cb))))))

(defun ebox--passthrough-post-command ()
  "Leave a passthrough session when a pointer click finishes outside its node."
  (when-let* ((session (ebox--passthrough-current)))
    (unless (ebox--passthrough-session-opening session)
      (let ((event (if (and (consp last-command-event)
                            (memq 'down (event-modifiers last-command-event))
                            (consp last-input-event))
                       last-input-event
                     last-command-event)))
        (when (and (consp event)
                   (cl-intersection '(click drag) (event-modifiers event))
                   (ebox--passthrough-pointer-outside-p session event))
          (when-let* ((cb (ebox--passthrough-session-on-leave session)))
            (funcall cb)))))))

(defun ebox--passthrough-release (session reason)
  "Detach passthrough SESSION from its buffer and invoke `:on-end' with REASON."
  (unless (ebox--passthrough-session-done session)
    (setf (ebox--passthrough-session-done session) t)
    (let* ((mount (ebox--passthrough-session-mount session))
           (buffer (ebox-mount-buffer mount))
           (on-end (ebox--passthrough-session-on-end session)))
      (when (eq (ebox-mount-session mount) session)
        (setf (ebox-mount-session mount) nil))
      (when-let* ((ov (ebox--passthrough-session-overlay session)))
        (setf (ebox--passthrough-session-overlay session) nil)
        (when (overlayp ov) (delete-overlay ov)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (remove-hook 'pre-command-hook #'ebox--passthrough-pre-command t)
          (remove-hook 'post-command-hook #'ebox--passthrough-post-command t)
          (when (ebox--passthrough-session-emulation session)
            (let ((rest (delq (ebox--passthrough-session-emulation session)
                              emulation-mode-map-alists)))
              (if (equal rest (default-value 'emulation-mode-map-alists))
                  (kill-local-variable 'emulation-mode-map-alists)
                (setq-local emulation-mode-map-alists rest))))))
      (when on-end
        (funcall on-end reason)))))

(defun ebox--passthrough-after-flush (buffer)
  "Keep BUFFER's passthrough overlay synced or release on target loss."
  (let* ((mount (ebox-buffer-mount buffer))
         (session (and mount (ebox-mount-session mount))))
    (when (ebox--passthrough-session-p session)
      (let ((node (ebox--passthrough-session-node session)))
        (if (and (ebox--node-live-p node mount)
                 (not (ebox--hidden-p node))
                 (not (plist-get (ebox-node-inter node) :disabled)))
            (when-let* ((ov (ebox--passthrough-session-overlay session)))
              (with-current-buffer buffer
                (move-overlay ov (point-min) (point-max) buffer)))
          (ebox--passthrough-release session 'target-unavailable))))))

(add-hook 'ebox-after-flush-functions #'ebox--passthrough-after-flush)

(defun ebox-passthrough-begin (buffer-or-name node &rest options)
  "Begin a raw key passthrough session on mounted NODE in BUFFER-OR-NAME."
  (let ((mount (ebox-buffer-mount buffer-or-name))
        (keymap (plist-get options :keymap))
        (on-leave (plist-get options :on-leave))
        (on-end (plist-get options :on-end)))
    (unless mount (signal 'ebox-input-error (list "Expected a mounted Ebox buffer")))
    (when (ebox-mount-session mount)
      (signal 'ebox-input-error (list "Buffer already has an active input or passthrough session")))
    (unless (and (ebox-node-p node) (ebox--node-live-p node mount)
                 (not (ebox--hidden-p node))
                 (not (plist-get (ebox-node-inter node) :disabled)))
      (signal 'ebox-input-error (list "Expected a live, visible, enabled node" node)))
    (unless (keymapp keymap)
      (signal 'ebox-input-error (list "Expected a :keymap for passthrough session" keymap)))
    (when (and on-leave (not (functionp on-leave)))
      (signal 'ebox-input-error (list "Expected a function for :on-leave" on-leave)))
    (when (and on-end (not (functionp on-end)))
      (signal 'ebox-input-error (list "Expected a function for :on-end" on-end)))
    (let* ((host-owned (eq (ebox-mount-keyboard-owner mount) 'host))
           (emulation (unless host-owned (list (cons t keymap))))
           (session (ebox--passthrough-session-make
                     :mount mount :node node
                     :on-leave on-leave :on-end on-end
                     :emulation emulation
                     :opening (and (consp last-command-event)
                                   (memq (event-basic-type last-command-event)
                                         '(mouse-1 mouse-2 mouse-3))))))
      (with-current-buffer (ebox-mount-buffer mount)
        (unless host-owned
          (let ((ov (make-overlay (point-min) (point-max) (current-buffer) nil t)))
            (overlay-put ov 'priority 10000)
            (overlay-put ov 'keymap keymap)
            (setf (ebox--passthrough-session-overlay session) ov)))
        (setf (ebox-mount-session mount) session)
        (when emulation
          (setq-local emulation-mode-map-alists
                      (cons emulation emulation-mode-map-alists)))
        (add-hook 'pre-command-hook #'ebox--passthrough-pre-command nil t)
        (add-hook 'post-command-hook #'ebox--passthrough-post-command nil t)
        (when mark-active (deactivate-mark)))
      session)))

(defun ebox-passthrough-end (session)
  "End passthrough SESSION and return t, or nil when already ended."
  (ebox--passthrough-check session)
  (unless (ebox--passthrough-session-done session)
    (ebox--passthrough-release session 'manual)
    t))

(defun ebox-passthrough-active-p (&optional buffer-or-name)
  "Return the active passthrough session of BUFFER-OR-NAME, or nil."
  (let* ((mount (ebox-buffer-mount buffer-or-name))
         (session (and mount (ebox-mount-session mount))))
    (and (ebox--passthrough-session-p session) session)))

(defun ebox-passthrough-session-node (session)
  "Return the node anchored by passthrough SESSION."
  (ebox--passthrough-check session)
  (ebox--passthrough-session-node session))

(defun ebox--release-mount-session (mount)
  "Release any active session and cached shadow buffers owned by MOUNT."
  (when-let* ((session (ebox-mount-session mount)))
    (if (ebox--passthrough-session-p session)
        (ebox--passthrough-release session 'unmount)
      (ebox--input-release session)))
  (ebox--input-cleanup-mount mount))

;;;; Buffer mode and keymaps

(defcustom ebox-allow-text-selection nil
  "Whether a mounted canvas allows native Emacs mark and pointer selection."
  :type 'boolean
  :group 'ebox)

(defconst ebox--canvas-mouse-down-cmd
  (ebox--make-internal-command
   "ebox--canvas-mouse-down"
   (lambda (event) (interactive "e") (ebox--canvas-mouse-down event)))
  "Internal uninterned command for `ebox--canvas-mouse-down'.")

(defconst ebox--canvas-mouse-click-cmd
  (ebox--make-internal-command
   "ebox--canvas-mouse-click"
   (lambda (event) (interactive "e") (ebox--canvas-mouse-click event)))
  "Internal uninterned command for `ebox--canvas-mouse-click'.")

(defvar ebox--buffer-pointer-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (area '(nil right-fringe left-fringe right-margin left-margin))
      (let ((prefix (if area (vector area) [])))
        (dolist (event '(wheel-down double-wheel-down triple-wheel-down mouse-5))
          (define-key map (vconcat prefix (vector event)) #'ebox-wheel-scroll-down))
        (dolist (event '(wheel-up double-wheel-up triple-wheel-up mouse-4))
          (define-key map (vconcat prefix (vector event)) #'ebox-wheel-scroll-up))
        (dolist (event '(wheel-left double-wheel-left triple-wheel-left
                         wheel-right double-wheel-right triple-wheel-right
                         S-wheel-up S-double-wheel-up S-triple-wheel-up
                         S-wheel-down S-double-wheel-down S-triple-wheel-down))
          (define-key map (vconcat prefix (vector event)) #'ebox-wheel-swipe))))
    (define-key map [mouse-movement]
      (ebox--make-internal-command
       "ebox--hover-event"
       (lambda (event) (interactive "e") (ebox--hover-event event))))
    (define-key map [down-mouse-1]
                `(menu-item "" mouse-set-point
                            :filter ,(lambda (cmd)
                                       (cond
                                        ((functionp ebox-pointer-text-action-function)
                                         ebox--canvas-mouse-down-cmd)
                                        ((not ebox-allow-text-selection) cmd)
                                        (t nil)))))
    (define-key map [drag-mouse-1]
                `(menu-item "" mouse-set-point
                            :filter ,(lambda (cmd)
                                       (unless (or ebox-allow-text-selection
                                                   (functionp ebox-pointer-text-action-function))
                                         cmd))))
    (define-key map [mouse-1]
                `(menu-item "" nil
                            :filter ,(lambda (_cmd)
                                       (when (functionp ebox-pointer-text-action-function)
                                         ebox--canvas-mouse-click-cmd))))
    map)
  "Pointer, wheel and hover keymap of mounted Ebox buffers.")

(defvar ebox-buffer-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map ebox--buffer-pointer-mode-map)
    (suppress-keymap map t)
    (define-key map [remap scroll-up-command] #'ebox-scroll-page-down)
    (define-key map [remap scroll-down-command] #'ebox-scroll-page-up)
    (define-key map (kbd "n") #'ebox-scroll-down)
    (define-key map (kbd "p") #'ebox-scroll-up)
    (dolist (key '("C-v" "<next>" "<kp-next>" "SPC"))
      (define-key map (kbd key) #'ebox-scroll-page-down))
    (dolist (key '("M-v" "<prior>" "<kp-prior>" "S-SPC" "<backspace>" "DEL"))
      (define-key map (kbd key) #'ebox-scroll-page-up))
    (define-key map (kbd "q") #'quit-window)
    (dolist (key '("TAB" "<tab>"))
      (define-key map (kbd key) (lambda () (interactive) (ebox-focus-next 1 t))))
    (dolist (key '("S-TAB" "<backtab>"))
      (define-key map (kbd key) (lambda () (interactive) (ebox-focus-previous 1 t))))
    (dolist (key '("RET" "<return>"))
      (define-key map (kbd key) #'ebox-activate))
    (dolist (entry '((down "<down>" "C-n") (up "<up>" "C-p")
                     (left "<left>" "C-b") (right "<right>" "C-f")))
      (dolist (key (cdr entry))
        (define-key map (kbd key) (ebox--direction-command (car entry)))))
    (dolist (key '("<home>" "M-<"))
      (define-key map (kbd key) (lambda () (interactive) (ebox-focus-edge nil))))
    (dolist (key '("<end>" "M->"))
      (define-key map (kbd key) (lambda () (interactive) (ebox-focus-edge t))))
    map)
  "Keymap of mounted Ebox buffers: scrolling, focus navigation and activation.")

(defun ebox--refuse-mark ()
  "Deactivate a mark activated over a mounted canvas unless allowed."
  (unless ebox-allow-text-selection
    (deactivate-mark)))

(defconst ebox--scroll-overridden-modes '(pixel-scroll-precision-mode pixel-scroll-mode)
  "Minor modes whose wheel bindings Ebox buffers override locally.")

(defvar-local ebox--saved-overline-margin nil
  "Original local flag and value of `overline-margin' while the mode is on.")

(defvar-local ebox--saved-show-paren nil
  "Original local flag and value of `show-paren-mode' while the mode is on.")

(dolist (prop '(ebox-node ebox-help-echo ebox-border ebox-kitty-image ebox-offset))
  (cl-pushnew prop yank-excluded-properties))

(defconst ebox--graphic-cursor-min-cells 3
  "Minimum cell width for a display image to suppress the blinking box cursor.")

(defvar-local ebox--graphic-cursor-hidden nil
  "Non-nil (`graphic' or `space') while overriding `cursor-type' on wide cells.")

(defvar-local ebox--graphic-cursor-saved nil
  "Original (LOCAL-P . VALUE) of `cursor-type' saved before wide-cell override.")

(defvar-local ebox--graphic-cursor-override nil
  "Exact `cursor-type' value last installed by `ebox--sync-graphic-cursor'.")

(defun ebox--display-graphic-wide-p (disp)
  "Return non-nil when display spec DISP renders a wide graphical image."
  (when (consp disp)
    (let* ((metrics (ebox-display-metrics (current-buffer)))
           (cw (max 1 (or (plist-get metrics :char-width) 1)))
           (threshold (* ebox--graphic-cursor-min-cells cw))
           (img nil)
           (sl nil))
      (if (eq (car disp) 'image)
          (setq img disp)
        (dolist (item disp)
          (cond
           ((eq (car-safe item) 'image) (setq img item))
           ((eq (car-safe item) 'slice) (setq sl item)))))
      (when img
        (let ((sw (and sl (nth 3 sl))))
          (if (and (numberp sw) (> sw 1.0))
              (> sw threshold)
            (let ((w (or (plist-get (cdr img) :width)
                         (and (window-system (selected-frame))
                              (fboundp 'image-size)
                              (condition-case nil
                                  (car (image-size img t))
                                ((file-error wrong-type-argument) nil))))))
              (and (numberp w)
                   (> (if (and (numberp sw) (> sw 0.0) (<= sw 1.0))
                          (* sw w)
                        w)
                      threshold)))))))))

(defun ebox--wide-space-bar-cursor ()
  "Return a narrow `(bar . 2)' cursor spec for wide blank layout spacers."
  '(bar . 2))

(defun ebox--restore-graphic-cursor ()
  "Restore `cursor-type' saved by `ebox--sync-graphic-cursor'."
  (when ebox--graphic-cursor-hidden
    (when (equal cursor-type ebox--graphic-cursor-override)
      (if (car ebox--graphic-cursor-saved)
          (setq-local cursor-type (cdr ebox--graphic-cursor-saved))
        (kill-local-variable 'cursor-type)))
    (setq ebox--graphic-cursor-hidden nil
          ebox--graphic-cursor-saved nil
          ebox--graphic-cursor-override nil)))

(defun ebox--sync-graphic-cursor (&optional buffer)
  "Hide `cursor-type' on wide graphics and narrow `box' on wide blank spacers."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when ebox-buffer-mode
          (when (and ebox--graphic-cursor-hidden
                     (not (equal cursor-type ebox--graphic-cursor-override)))
            ;; External code changed `cursor-type' explicitly; adopt it as base.
            (setq ebox--graphic-cursor-hidden nil
                  ebox--graphic-cursor-saved nil
                  ebox--graphic-cursor-override nil))
          (let* ((base (if ebox--graphic-cursor-hidden
                           (cdr ebox--graphic-cursor-saved)
                         cursor-type))
                 (disp (and base (< (point) (point-max))
                            (get-text-property (point) 'display)))
                 (cw (max 1 (or (plist-get (ebox-display-metrics buf) :char-width) 1)))
                 (sw (and disp (ebox--fixed-space-width disp)))
                 (on-wide-img (and disp (ebox--display-graphic-wide-p disp)))
                 (on-wide-space (and (or ebox-allow-text-selection
                                         ebox-cursor-locked-pane)
                                     (numberp sw) (>= sw (* 2 cw))
                                     (memq base '(t box hollow)))))
            (cond
             ((or on-wide-img on-wide-space)
              (let ((kind (if on-wide-img 'graphic 'space))
                    (ov (if on-wide-img nil (ebox--wide-space-bar-cursor))))
                (unless ebox--graphic-cursor-hidden
                  (setq ebox--graphic-cursor-saved
                        (cons (local-variable-p 'cursor-type) cursor-type)))
                (setq ebox--graphic-cursor-hidden kind
                      ebox--graphic-cursor-override ov)
                (setq-local cursor-type ov)))
             (t
              (ebox--restore-graphic-cursor)))))))))

(defun ebox--mode-install-keymaps ()
  "Install pointer-only or full Ebox keymaps according to `:keyboard-owner'."
  (let* ((host-owned (and ebox--buffer-mount
                          (eq (ebox-mount-keyboard-owner ebox--buffer-mount) 'host)))
         (effective-map (if host-owned
                            ebox--buffer-pointer-mode-map
                          ebox-buffer-mode-map))
         (overrides (cons (cons 'ebox-buffer-mode effective-map)
                          (mapcar (lambda (mode) (cons mode effective-map))
                                  ebox--scroll-overridden-modes))))
    (setq-local minor-mode-overriding-map-alist
                (append overrides
                        (cl-remove-if
                         (lambda (entry)
                           (or (eq (car entry) 'ebox-buffer-mode)
                               (memq (car entry) ebox--scroll-overridden-modes)))
                         minor-mode-overriding-map-alist)))))

(defun ebox--mode-enable ()
  "Configure buffer-local display guards, hooks, and keymaps for Ebox."
  (unless ebox--saved-overline-margin
    (setq ebox--saved-overline-margin
          (cons (local-variable-p 'overline-margin) overline-margin)))
  (setq-local overline-margin 0)
  (unless ebox--saved-show-paren
    (setq ebox--saved-show-paren
          (cons (local-variable-p 'show-paren-mode)
                (bound-and-true-p show-paren-mode))))
  (setq-local show-paren-mode nil)
  (unless ebox--saved-region-hooks
    (setq ebox--saved-region-hooks
          (list (cons (local-variable-p 'redisplay-highlight-region-function)
                      redisplay-highlight-region-function)
                (cons (local-variable-p 'redisplay-unhighlight-region-function)
                      redisplay-unhighlight-region-function)
                (cons (local-variable-p 'region-extract-function)
                      region-extract-function)
                (cons (local-variable-p 'filter-buffer-substring-function)
                      filter-buffer-substring-function))))
  (setq-local redisplay-highlight-region-function #'ebox--highlight-region)
  (setq-local redisplay-unhighlight-region-function #'ebox--unhighlight-region)
  (setq-local region-extract-function #'ebox--extract-region)
  (setq-local filter-buffer-substring-function #'ebox--filter-buffer-substring)
  (add-hook 'activate-mark-hook #'ebox--refuse-mark nil t)
  (add-hook 'activate-mark-hook #'ebox--record-mark-anchor nil t)
  (add-hook 'deactivate-mark-hook #'ebox--clear-mark-anchor nil t)
  (add-hook 'post-command-hook #'ebox--sync-mark-anchor-post-command nil t)
  (add-hook 'mouse-leave-buffer-hook #'ebox--pointer-leave nil t)
  (add-hook 'kill-buffer-hook #'ebox--clear-pointer-hover nil t)
  (add-hook 'post-command-hook #'ebox--sync-graphic-cursor nil t)
  (add-hook 'ebox-after-flush-functions #'ebox--sync-graphic-cursor nil t)
  (ebox--sync-graphic-cursor)
  (ebox--mode-install-keymaps))

(defun ebox--mode-disable ()
  "Tear down buffer-local hooks, overrides, timers, and saved settings."
  (setq-local minor-mode-overriding-map-alist
              (cl-remove-if
               (lambda (entry)
                 (or (eq (car entry) 'ebox-buffer-mode)
                     (memq (car entry) ebox--scroll-overridden-modes)))
               minor-mode-overriding-map-alist))
  (remove-hook 'activate-mark-hook #'ebox--refuse-mark t)
  (remove-hook 'activate-mark-hook #'ebox--record-mark-anchor t)
  (remove-hook 'deactivate-mark-hook #'ebox--clear-mark-anchor t)
  (remove-hook 'post-command-hook #'ebox--sync-mark-anchor-post-command t)
  (remove-hook 'mouse-leave-buffer-hook #'ebox--pointer-leave t)
  (remove-hook 'kill-buffer-hook #'ebox--clear-pointer-hover t)
  (remove-hook 'post-command-hook #'ebox--sync-graphic-cursor t)
  (remove-hook 'ebox-after-flush-functions #'ebox--sync-graphic-cursor t)
  (ebox--clear-region-overlays)
  (ebox--restore-graphic-cursor)
  (ebox--clear-pointer-hover)
  (kill-local-variable 'ebox--pointer-help)
  (kill-local-variable 'ebox-cursor-locked-pane)
  (kill-local-variable 'ebox--cursor-goal-x)
  (kill-local-variable 'ebox--cursor-scroll-goal-x)
  (kill-local-variable 'ebox--cursor-mark-anchor)
  (kill-local-variable 'ebox--cursor-region-cache)
  (when ebox--saved-region-hooks
    (pcase-let ((`(,hl ,uhl ,ext ,flt) ebox--saved-region-hooks))
      (if (car hl)
          (setq-local redisplay-highlight-region-function (cdr hl))
        (kill-local-variable 'redisplay-highlight-region-function))
      (if (car uhl)
          (setq-local redisplay-unhighlight-region-function (cdr uhl))
        (kill-local-variable 'redisplay-unhighlight-region-function))
      (if (car ext)
          (setq-local region-extract-function (cdr ext))
        (kill-local-variable 'region-extract-function))
      (if (car flt)
          (setq-local filter-buffer-substring-function (cdr flt))
        (kill-local-variable 'filter-buffer-substring-function)))
    (setq ebox--saved-region-hooks nil))
  (when ebox--saved-overline-margin
    (if (car ebox--saved-overline-margin)
        (setq-local overline-margin (cdr ebox--saved-overline-margin))
      (kill-local-variable 'overline-margin))
    (setq ebox--saved-overline-margin nil))
  (when ebox--saved-show-paren
    (if (car ebox--saved-show-paren)
        (setq-local show-paren-mode (cdr ebox--saved-show-paren))
      (kill-local-variable 'show-paren-mode))
    (setq ebox--saved-show-paren nil))
  (kill-local-variable 'track-mouse))

(define-minor-mode ebox-buffer-mode
  "Minor mode for mounted Ebox buffers."
  :lighter " Ebox"
  :keymap nil
  (if ebox-buffer-mode
      (ebox--mode-enable)
    (ebox--mode-disable)))

(setq ebox--buffer-mode-fn #'ebox-buffer-mode
      ebox--session-release-fn #'ebox--release-mount-session
      ebox--sync-graphic-cursor-fn #'ebox--sync-graphic-cursor)

(provide 'ebox-mode)

;;; ebox-mode.el ends here
