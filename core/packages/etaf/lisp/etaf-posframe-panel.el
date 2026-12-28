;;; etaf-posframe-panel.el --- Floating panel lifecycle, focus and dismissal -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Panel dismissal hooks, keyboard dismiss layer, focus management,
;; frame creation (`etaf-posframe-show'), live reshaping, toggling and teardown.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-reactive)
(require 'etaf-view)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-keys)
(require 'etaf-posframe-options)
(require 'etaf-posframe-pool)
(require 'etaf-posframe-chrome)
(require 'etaf-posframe-layout)
(require 'posframe nil t)

(defvar posframe-mouse-banish-function)
(declare-function posframe-show "ext:posframe" (buffer-or-name &rest args))

;;; Dismissal & hooks

(defun etaf-posframe--parent-killed ()
  "Hide every panel anchored to the buffer being killed."
  (let ((buffer (current-buffer)))
    (dolist (panel (copy-sequence (etaf-posframe-panels)))
      (when (eq (etaf-posframe--panel-parent panel) buffer)
        (etaf-posframe-hide panel)))))

(defun etaf-posframe--escape-command ()
  "Handle `ESC' inside a focused panel.
Calls the panel's `:on-escape' callback when configured, else hides it.
Native `C-g' stays unbound so Emacs `keyboard-quit' works normally."
  (when-let* ((panel (etaf-posframe--current-panel)))
    (let ((cb (plist-get (etaf-posframe--panel-options panel) :on-escape)))
      (if (functionp cb)
          (condition-case err
              (funcall cb panel)
            (error (message "ETAF panel escape callback failed: %s"
                            (error-message-string err))))
        (etaf-posframe-hide panel)))))

(defvar etaf-posframe-panel-keys
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "q") #'etaf-posframe-hide)
    map)
  "Fallback keys installed into focused panel Runtimes via ETAF's key layer.
`q' hides the panel when the panel's View does not claim it; `ESC' is
handled through `etaf-runtime-set-dismiss-handler' and `C-g' stays native.")

(defun etaf-posframe--install-panel-keys (runtime)
  "Install panel dismiss and fallback keys onto RUNTIME through ETAF."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (etaf-runtime-set-dismiss-handler runtime #'etaf-posframe--escape-command)
    (let ((entries nil)
          (reserved (and (keymapp etaf-posframe-panel-keys)
                         (etaf-keymap-reserved-events etaf-posframe-panel-keys))))
      (when (keymapp etaf-posframe-panel-keys)
        (map-keymap
         (lambda (event binding)
           (let ((seq (vector event)))
             (when (and (commandp binding)
                        (not (member seq reserved)))
               (push (list seq binding
                           (if (eq binding #'etaf-posframe-hide)
                               "关闭面板"
                             (symbol-name binding)))
                     entries))))
         etaf-posframe-panel-keys))
      (etaf-runtime-set-key-layer runtime 'etaf-posframe-panel
                                  (nreverse entries) "面板" 90))))

(defun etaf-posframe--auto-panel-p (panel)
  "Return non-nil when PANEL hides before the next outside command."
  (eq (plist-get (etaf-posframe--panel-options panel) :auto-hide) t))

(defun etaf-posframe--pre-command ()
  "Hide auto panels before a command that runs outside them."
  (unless etaf-posframe--dismissing
    (let ((etaf-posframe--dismissing t))
      (dolist (panel (copy-sequence etaf-posframe--panels))
        (when (and (etaf-posframe--auto-panel-p panel)
                   (not (eq (current-buffer)
                            (etaf-posframe--panel-buffer panel))))
          (etaf-posframe-hide panel))))))

(defun etaf-posframe--check-blur ()
  "Notify any panel whose focus moved away to a different frame."
  (unless (or etaf-posframe--dismissing etaf-posframe--dragging
              (bound-and-true-p track-mouse))
    (let ((selected (selected-frame)))
      (dolist (panel (copy-sequence etaf-posframe--panels))
        (let ((frame (etaf-posframe--panel-frame panel)))
          (cond
           ((eq selected frame)
            (setf (etaf-posframe--panel-focused panel) t))
           ((etaf-posframe--panel-focused panel)
            (setf (etaf-posframe--panel-focused panel) nil)
            (when-let* ((cb (plist-get (etaf-posframe--panel-options panel) :on-blur)))
              (when (functionp cb)
                (let ((p panel) (fn cb))
                  (run-at-time 0 nil
                               (lambda ()
                                 (when (and (etaf-posframe-live-p p)
                                            (not etaf-posframe--dragging)
                                            (not (bound-and-true-p track-mouse))
                                            (not (eq (selected-frame)
                                                     (etaf-posframe--panel-frame p))))
                                   (etaf-posframe--safe-call "on-blur" fn p))))))))))))))

(defun etaf-posframe--focus-change ()
  "Track which panel holds the focus and repaint after a focus change."
  (unless etaf-posframe--dismissing
    (etaf-posframe--check-blur)
    (etaf-posframe--refresh-hover)
    (etaf-posframe--paint-borders)
    (etaf-posframe--sync-activation)))

(defun etaf-posframe--modal-visibility-hook (&optional frame)
  "Forward FRAME visibility sync to the modal host when loaded."
  (when etaf-posframe--sync-modal-visibility-fn
    (funcall etaf-posframe--sync-modal-visibility-fn frame)))

(defun etaf-posframe--refresh-hooks ()
  "Install panel, resize and theme hooks only while panels are live."
  (if (cl-some #'etaf-posframe--auto-panel-p etaf-posframe--panels)
      (add-hook 'pre-command-hook #'etaf-posframe--pre-command)
    (remove-hook 'pre-command-hook #'etaf-posframe--pre-command))
  (if etaf-posframe--panels
      (progn
        (add-hook 'post-command-hook #'etaf-posframe--follow-focus)
        (add-hook 'window-size-change-functions #'etaf-posframe--window-size-changed)
        (add-hook 'enable-theme-functions #'etaf-posframe--theme-changed)
        (add-hook 'disable-theme-functions #'etaf-posframe--theme-changed)
        (add-function :after after-focus-change-function
                      #'etaf-posframe--focus-change))
    (remove-hook 'post-command-hook #'etaf-posframe--follow-focus)
    (remove-hook 'window-size-change-functions #'etaf-posframe--window-size-changed)
    (remove-hook 'enable-theme-functions #'etaf-posframe--theme-changed)
    (remove-hook 'disable-theme-functions #'etaf-posframe--theme-changed)
    (remove-function after-focus-change-function
                     #'etaf-posframe--focus-change)
    (when (timerp etaf-posframe--theme-timer)
      (cancel-timer etaf-posframe--theme-timer)
      (setq etaf-posframe--theme-timer nil))
    (etaf-posframe--cancel-inactive-timer))
  (if (cl-some #'etaf-posframe--panel-modal-p etaf-posframe--panels)
      (progn
        (add-hook 'window-buffer-change-functions #'etaf-posframe--modal-visibility-hook)
        (add-hook 'window-configuration-change-hook #'etaf-posframe--modal-visibility-hook))
    (remove-hook 'window-buffer-change-functions #'etaf-posframe--modal-visibility-hook)
    (remove-hook 'window-configuration-change-hook #'etaf-posframe--modal-visibility-hook))
  (etaf-posframe--watch-hover))

(defun etaf-posframe--raise-clicked-panel ()
  "Bring the panel a mouse button was pressed in to the front."
  (let* ((event last-command-event)
         (position (and (consp event)
                        (consp (cdr event))
                        (posnp (cadr event))
                        (memq (event-basic-type event)
                              '(mouse-1 mouse-2 mouse-3))
                        (event-start event)))
         (window (and position (posn-window position)))
         (frame (cond ((window-live-p window) (window-frame window))
                      ((frame-live-p window) window)))
         (panel (and frame (etaf-posframe--panel-for-frame frame))))
    (when (and panel
               (etaf-posframe--panel-should-be-visible-p panel)
               (frame-visible-p frame))
      (raise-frame frame)
      (if (eq panel etaf-posframe--just-dragged)
          (setq etaf-posframe--just-dragged nil)
        (when (and (window-live-p window)
                   (plist-get (etaf-posframe--panel-options panel) :focusable)
                   (not (eq (selected-frame) frame)))
          (let ((cur (selected-frame)))
            (when (and (frame-live-p cur) (null (frame-parent cur)))
              (setf (etaf-posframe--panel-restore-frame panel) cur
                    (etaf-posframe--panel-restore-window panel) (selected-window))))
          (select-window window)
          (setf (etaf-posframe--panel-focused panel) t))))))

(defun etaf-posframe--follow-focus ()
  "Follow the pointer and the selection for the panel borders."
  (dolist (panel (copy-sequence etaf-posframe--panels))
    (etaf-posframe--sync-external-move panel))
  (etaf-posframe--refresh-hover)
  (etaf-posframe--raise-clicked-panel)
  (setq etaf-posframe--just-dragged nil)
  (etaf-posframe--check-blur)
  (when etaf-posframe-focus-follows-mouse
    (etaf-posframe--focus-pointer-panel))
  (etaf-posframe--sync-activation)
  (etaf-posframe--paint-borders))

;;; Frame creation & lifecycle

(defun etaf-posframe--show-frame (panel lines)
  "Show PANEL's frame for LINES of content and return its frame.
On graphical displays, reuses a parked child frame when available and
configures it while hidden so neither `delete-frame' nor intermediate
flashes occur.  On text terminals, keeps the cell-based posframe path."
  (let* ((posframe-mouse-banish-function #'ignore)
         (budget (etaf-posframe--row-budget panel))
         (lines (max 1 (if (plist-get (etaf-posframe--panel-options panel)
                                      :fill-height)
                           budget
                         (min lines budget))))
         (buffer (etaf-posframe--panel-buffer panel))
         (parent-frame (etaf-posframe--panel-parent-frame panel)))
    (if (display-graphic-p)
        (let* ((etaf-posframe--positioning t)
               (pooled (etaf-posframe--acquire-pooled-frame parent-frame))
               (frame
                (if pooled
                    (etaf-posframe--configure-pooled-frame pooled panel lines)
                  (let* ((args (etaf-posframe--frame-args panel lines))
                         (ov (copy-sequence (plist-get args :override-parameters)))
                         (ov (cons '(visibility . nil)
                                   (assq-delete-all 'visibility ov)))
                         (hidden-args (plist-put (copy-sequence args)
                                                 :override-parameters ov)))
                    (if (fboundp 'posframe--make-frame-visible)
                        (cl-letf (((symbol-function 'posframe--make-frame-visible)
                                   #'ignore))
                          (apply #'posframe-show buffer hidden-args))
                      (cl-letf (((symbol-function 'make-frame-visible)
                                 (lambda (&optional f) f)))
                        (apply #'posframe-show buffer hidden-args))))))
               (window (if (frame-live-p frame)
                           (frame-root-window frame)
                         (get-buffer-window buffer t))))
          (unless (window-live-p window)
            (signal 'etaf-posframe-error (list "Panel frame did not appear" buffer)))
          (setf (etaf-posframe--panel-frame panel) frame)
          (set-window-scroll-bars window 0 nil nil)
          (etaf-posframe--fit-height panel window)
          (etaf-posframe--reposition-one panel t)
          (unless (frame-visible-p frame)
            (make-frame-visible frame))
          (when (etaf-posframe--resize-to-content panel window)
            (etaf-posframe--reposition-one panel t))
          (etaf-posframe--remember-size panel window)
          frame)
      (let ((args (etaf-posframe--frame-args panel lines))
            (etaf-posframe--positioning t))
        (apply #'posframe-show buffer args)
        (dotimes (_ 2)
          (let ((window (get-buffer-window buffer t)))
            (when (window-live-p window)
              (set-window-scroll-bars window 0 nil nil)
              (etaf-posframe--fit panel)
              (let ((settled (min budget (etaf-posframe--lines buffer))))
                (unless (= settled lines)
                  (setq lines settled)
                  (apply #'posframe-show buffer
                         (plist-put (copy-sequence args) :height
                                    (+ settled (if (plist-get
                                                    (etaf-posframe--panel-options panel)
                                                    :title)
                                                   1 0)))))))))
        (let ((window (get-buffer-window buffer t)))
          (unless (window-live-p window)
            (signal 'etaf-posframe-error (list "Panel frame did not appear" buffer)))
          (set-window-scroll-bars window 0 nil nil)
          (etaf-posframe--fit-height panel window)
          (let ((settled (+ (window-body-height window)
                            (if (plist-get (etaf-posframe--panel-options panel) :title)
                                1
                              0))))
            (unless (= settled lines)
              (apply #'posframe-show buffer
                     (plist-put (copy-sequence args) :height settled))
              (etaf-posframe--fit-height panel window)))
          (setf (etaf-posframe--panel-frame panel) (window-frame window))
          (etaf-posframe--reposition-one panel)
          (etaf-posframe--remember-size panel window)
          (window-frame window))))))

(defun etaf-posframe--teardown (panel)
  "Release PANEL's frame, Runtime and timer without callbacks."
  (let* ((etaf-posframe--dismissing t)
         (etaf-posframe--fitting t)
         (buffer (etaf-posframe--panel-buffer panel))
         (frame (etaf-posframe--panel-frame panel))
         (parent (etaf-posframe--panel-parent panel))
         (parent-frame (etaf-posframe--panel-parent-frame panel))
         (restore (etaf-posframe--panel-restore-frame panel))
         (restore-win (etaf-posframe--panel-restore-window panel)))
    (when (buffer-live-p buffer)
      (dolist (child (copy-sequence etaf-posframe--panels))
        (when (and (not (eq child panel))
                   (eq (etaf-posframe--panel-parent child) buffer))
          (etaf-posframe-hide child))))
    (when (buffer-live-p parent)
      (with-current-buffer parent
        (unless (cl-some (lambda (other)
                           (eq (etaf-posframe--panel-parent other) parent))
                         etaf-posframe--panels)
          (remove-hook 'kill-buffer-hook #'etaf-posframe--parent-killed t))))
    (let* ((target-restore
            (cond
             ((and (etaf-posframe--frame-active-p restore)
                   (not (eq restore frame)))
              restore)
             ((and (etaf-posframe--frame-active-p parent-frame)
                   (not (eq parent-frame frame)))
              parent-frame)
             (t (let ((top (etaf-posframe--top-frame parent-frame)))
                  (and (etaf-posframe--frame-active-p top)
                       (not (eq top frame))
                       top)))))
           (need-restore
            (and target-restore
                 (or (eq (selected-frame) frame)
                     (etaf-posframe--panel-focused panel)
                     (and restore
                          (frame-live-p frame)
                          (frame-parent frame)
                          (not (frame-focus-state frame)))))))
      (when need-restore
        (etaf-posframe--restore-input-focus target-restore)
        (when (frame-parent target-restore)
          (raise-frame target-restore))
        (when (and (window-live-p restore-win)
                   (eq (window-frame restore-win) target-restore))
          (select-window restore-win))))
    (setf (etaf-posframe--panel-focused panel) nil)
    (when-let* ((timer (etaf-posframe--panel-timer panel)))
      (when (timerp timer) (cancel-timer timer))
      (setf (etaf-posframe--panel-timer panel) nil))
    (when-let* ((timer (etaf-posframe--panel-fit-timer panel)))
      (when (timerp timer) (cancel-timer timer))
      (setf (etaf-posframe--panel-fit-timer panel) nil))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (functionp etaf-posframe--theme-watch-stop)
          (funcall etaf-posframe--theme-watch-stop)
          (setq etaf-posframe--theme-watch-stop nil))
        (when etaf-posframe--surface-scope
          (etaf-scope-stop etaf-posframe--surface-scope)
          (setq etaf-posframe--surface-scope nil))))
    (etaf-posframe--release-buffer-frame buffer frame parent-frame)
    (setf (etaf-posframe--panel-frame panel) nil)
    (when (buffer-live-p buffer)
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))
                  ((etaf-runtime-mounted-p runtime)))
        (etaf-unmount runtime))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun etaf-posframe--focus (panel)
  "Select PANEL's frame and window, remembering the host frame to restore."
  (let ((frame (etaf-posframe--panel-frame panel)))
    (when (etaf-posframe--frame-active-p frame)
      (unless (eq (selected-frame) frame)
        (setf (etaf-posframe--panel-restore-frame panel)
              (etaf-posframe--top-frame (selected-frame))))
      (select-frame frame)
      (when (and (frame-parameter frame 'window-id) (fboundp 'x-focus-frame))
        (x-focus-frame frame))
      (when-let* ((window (get-buffer-window (etaf-posframe--panel-buffer panel) t)))
        (select-window window)
        (when (not (plist-get (etaf-posframe--panel-options panel) :scrollable))
          (etaf-posframe--lock-scroll panel window))
        (setf (etaf-posframe--panel-focused panel) t)))
    (etaf-posframe--paint-borders)))

;;;###autoload
(defun etaf-posframe-focus (panel)
  "Give input focus to live focusable PANEL and return PANEL when focused."
  (when (and (etaf-posframe-live-p panel)
             (plist-get (etaf-posframe--panel-options panel) :focusable))
    (etaf-posframe--focus panel)
    panel))

;;;###autoload
(defun etaf-posframe-unfocus (panel)
  "Return input focus from PANEL back to its host frame without hiding PANEL."
  (when (etaf-posframe-live-p panel)
    (let* ((frame (etaf-posframe--panel-frame panel))
           (restore (or (let ((r (etaf-posframe--panel-restore-frame panel)))
                          (and (etaf-posframe--frame-active-p r)
                               (not (eq r frame))
                               r))
                        (let ((p (etaf-posframe--panel-parent-frame panel)))
                          (and (etaf-posframe--frame-active-p p)
                               (not (eq p frame))
                               p)))))
      (setf (etaf-posframe--panel-focused panel) nil)
      (when (and (etaf-posframe--frame-active-p restore)
                 (eq (selected-frame) frame))
        (etaf-posframe--restore-input-focus restore)
        (etaf-posframe--paint-borders)
        t))))

(defun etaf-posframe-hide (&optional panel)
  "Hide PANEL and release its Runtime, timer and frame.
PANEL defaults to the panel of the current buffer.  Return non-nil when a live
panel was hidden."
  (interactive)
  (when-let* ((panel (or panel (etaf-posframe--current-panel))))
    (unless (etaf-posframe--panel-closed-p panel)
      (setf (etaf-posframe--panel-closed-p panel) t)
      (setq etaf-posframe--panels (delq panel etaf-posframe--panels))
      (when (eq panel etaf-posframe--hover-panel)
        (setq etaf-posframe--hover-panel nil))
      (when (eq panel etaf-posframe--just-dragged)
        (setq etaf-posframe--just-dragged nil))
      (etaf-posframe--teardown panel)
      (etaf-posframe--refresh-hooks)
      (etaf-posframe--paint-borders)
      (etaf-posframe--sync-egfx)
      (when-let* ((callback (etaf-posframe--panel-close-callback panel)))
        (condition-case error
            (funcall callback panel)
          (error (message "ETAF panel close callback failed: %s"
                          (error-message-string error)))))
      t)))

(defun etaf-posframe--reshape-theme (panel parent frame tspec)
  "Apply reshaped `:theme' TSPEC onto live PANEL, PARENT, and FRAME."
  (let* ((buffer (etaf-posframe--panel-buffer panel))
         (theme (if (memq tspec '(auto light dark))
                    (etaf-posframe-theme parent (and (not (eq tspec 'auto)) tspec))
                  tspec))
         (reactive-p (or (etaf-ref-p theme) (etaf-computed-p theme)))
         (pal (if reactive-p (etaf-value theme) theme))
         (tref (etaf-posframe--panel-theme panel)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (functionp etaf-posframe--theme-watch-stop)
          (funcall etaf-posframe--theme-watch-stop)
          (setq etaf-posframe--theme-watch-stop nil))
        (when (and reactive-p (etaf-ref-p tref) (not (eq theme tref)))
          (setq etaf-posframe--theme-watch-stop
                (etaf-watch
                 theme
                 (lambda (new-pal _old)
                   (when (etaf-posframe-live-p panel)
                     (setf (etaf-value tref) new-pal)
                     (etaf-posframe--set-frame-palette
                      (etaf-posframe--panel-frame panel) new-pal)
                     (etaf-posframe--paint-border panel)
                     (etaf-posframe--refresh-header panel new-pal)))
                 :name 'etaf-posframe-reshape-theme)))))
    (when (etaf-ref-p tref)
      (setf (etaf-value tref) pal))
    (etaf-posframe--set-frame-palette frame pal)
    (etaf-posframe--refresh-header panel pal)))

;;;###autoload
(defun etaf-posframe-reshape (panel &rest options)
  "Update live PANEL in place without recreating its frame or unmounting its View.
OPTIONS accepts `:width', `:height', `:at', `:theme', `:border',
`:fill-height' and `:focus-on-open'."
  (when (etaf-posframe-live-p panel)
    (let* ((cur-opts (copy-sequence (etaf-posframe--panel-options panel)))
           (parent (etaf-posframe--panel-parent-frame panel))
           (frame (etaf-posframe--panel-frame panel))
           (buffer (etaf-posframe--panel-buffer panel))
           (window (get-buffer-window buffer t))
           (char-w (max 1 (frame-char-width parent)))
           (char-h (max 1 (frame-char-height parent)))
           (pw (frame-pixel-width parent))
           (ph (frame-pixel-height parent))
           (avail (max 20 (- (/ pw char-w) (* 2 etaf-posframe--margin))))
           (cap (max 4 (floor (- ph (* 2 char-h)) (float char-h)))))
      (etaf-posframe--validate (copy-sequence options))
      (when (plist-member options :at)
        (let ((new-at (plist-get options :at)))
          (setq cur-opts (plist-put cur-opts :at new-at))
          (unless (memq (car (etaf-posframe--placement new-at))
                        '(anchor anchor+offset))
            (setq cur-opts (plist-put cur-opts :stack nil)))))
      (when (plist-member options :fill-height)
        (setq cur-opts (plist-put cur-opts :fill-height (plist-get options :fill-height))))
      (when (plist-member options :border)
        (setq cur-opts (plist-put cur-opts :border (plist-get options :border))))
      (when (plist-member options :width)
        (let* ((wspec (plist-get options :width))
               (cols (max 1 (min (if (numberp wspec)
                                     wspec
                                   (round (/ (* pw (nth 1 wspec)) char-w)))
                                 avail))))
          (setq cur-opts (plist-put cur-opts :width cols)
                cur-opts (plist-put cur-opts :pixel-width (* cols char-w)))))
      (when (plist-member options :height)
        (let* ((hspec (plist-get options :height))
               (budget (if (numberp hspec)
                           hspec
                         (round (/ (* ph (nth 1 hspec)) char-h)))))
          (setq cur-opts (plist-put cur-opts :height (min budget cap)))))
      (when (plist-member options :theme)
        (let ((tspec (plist-get options :theme)))
          (setq cur-opts (plist-put cur-opts :theme tspec))
          (etaf-posframe--reshape-theme panel parent frame tspec)))
      (setf (etaf-posframe--panel-options panel) cur-opts)
      (when (window-live-p window)
        (let ((etaf-posframe--dismissing t))
          (setf (etaf-posframe--panel-settled panel) nil)
          (unwind-protect
              (progn
                (etaf-posframe--fit-height panel window)
                (etaf-posframe--reposition panel t)
                (etaf-posframe--lock-scroll panel window)
                (etaf-posframe--remember-size panel window))
            (setf (etaf-posframe--panel-settled panel) t))))
      (etaf-posframe--paint-border panel)
      (when (plist-member options :focus-on-open)
        (if (plist-get options :focus-on-open)
            (etaf-posframe-focus panel)
          (etaf-posframe-unfocus panel)))
      panel)))

(defun etaf-posframe--cleanup-failed-mount (buffer parent-frame)
  "Release BUFFER and any partial frame after a failed panel mount."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (functionp etaf-posframe--theme-watch-stop)
        (funcall etaf-posframe--theme-watch-stop)
        (setq etaf-posframe--theme-watch-stop nil))
      (when etaf-posframe--surface-scope
        (etaf-scope-stop etaf-posframe--surface-scope)
        (setq etaf-posframe--surface-scope nil))))
  (etaf-posframe--release-buffer-frame buffer nil parent-frame)
  (when (buffer-live-p buffer)
    (when-let* ((runtime (etaf-runtime-for-buffer buffer))
                ((etaf-runtime-mounted-p runtime)))
      (etaf-unmount runtime))
    (when (buffer-live-p buffer)
      (kill-buffer buffer))))

(defun etaf-posframe--abort-partial-panel (created buffer parent-buffer parent-frame)
  "Clean up CREATED panel, hooks, timers, frame, and BUFFER after a show error."
  (when created
    (setq etaf-posframe--panels (delq created etaf-posframe--panels))
    (when-let* ((tm (etaf-posframe--panel-timer created)))
      (when (timerp tm) (cancel-timer tm))
      (setf (etaf-posframe--panel-timer created) nil))
    (when-let* ((ft (etaf-posframe--panel-fit-timer created)))
      (when (timerp ft) (cancel-timer ft))
      (setf (etaf-posframe--panel-fit-timer created) nil))
    (when (buffer-live-p parent-buffer)
      (with-current-buffer parent-buffer
        (unless (cl-some (lambda (other)
                           (eq (etaf-posframe--panel-parent other) parent-buffer))
                         etaf-posframe--panels)
          (remove-hook 'kill-buffer-hook #'etaf-posframe--parent-killed t)))))
  (etaf-posframe--cleanup-failed-mount buffer parent-frame)
  (etaf-posframe--refresh-hooks))

;;;###autoload
(defun etaf-posframe-show (view &rest options)
  "Show VIEW in a floating panel and return the panel.
VIEW is a View or a zero-argument function returning one.  OPTIONS is the plist
described in the package Commentary."
  (unless (or (functionp view) view)
    (signal 'etaf-posframe-error (list "Panel View is nil")))
  (let* ((called-buffer (current-buffer))
         (anchor-frame (etaf-posframe--anchor-frame (selected-frame))))
    (when (and (frame-live-p anchor-frame)
               (not (eq anchor-frame (selected-frame))))
      (select-frame anchor-frame)
      (set-buffer called-buffer)))
  (let* ((options (etaf-posframe--defaults
                   (etaf-posframe--validate (copy-sequence options))))
         (parent-frame (etaf-posframe--top-frame))
         (parent-window (etaf-posframe--anchor-window
                         parent-frame (selected-window)))
         (parent-buffer (etaf-posframe--anchor-buffer (current-buffer)))
         (char-width (max 1 (frame-char-width parent-frame)))
         (char-height (max 1 (frame-char-height parent-frame)))
         (parent-width (frame-pixel-width parent-frame))
         (parent-height (frame-pixel-height parent-frame))
         (available (max 20 (- (/ parent-width char-width)
                               (* 2 etaf-posframe--margin))))
         (width-spec (plist-get options :width))
         (columns (max 1 (min (if (numberp width-spec)
                                  width-spec
                                (round (/ (* parent-width (nth 1 width-spec))
                                          char-width)))
                              available)))
         (height-spec (plist-get options :height))
         (budget (if (numberp height-spec)
                     height-spec
                   (round (/ (* parent-height (nth 1 height-spec)) char-height))))
         (capacity (max 4 (floor (- parent-height (* 2 char-height))
                                 (float char-height))))
         (max-height (min budget capacity))
         (theme-spec (plist-get options :theme))
         (theme (if (memq theme-spec '(auto light dark))
                    (etaf-posframe-theme parent-frame
                                         (and (not (eq theme-spec 'auto))
                                              theme-spec))
                  theme-spec))
         (theme-ref (if (or (etaf-ref-p theme) (etaf-computed-p theme))
                        theme
                      (etaf-ref theme)))
         (surface (etaf-surface-create))
         (appearance (etaf-ref (plist-get (etaf-value theme-ref) :ui-mode)))
         (resolved (if (functionp view) (funcall view) view))
         (options (plist-put (plist-put options :width columns) :height max-height))
         (options (plist-put options :pixel-width (* columns char-width)))
         (created nil)
         (completed nil)
         buffer)
    (unless (etaf-posframe--display-supported-p)
      (signal 'etaf-posframe-error
              (list "ETAF panels need a graphical frame or a terminal with child frames")))
    (unless (or (featurep 'posframe) (require 'posframe nil t))
      (signal 'etaf-posframe-error
              (list "Floating panels require the optional `posframe' package")))
    (when-let* ((previous (etaf-posframe--panel-for-key
                           (plist-get options :key))))
      (etaf-posframe-hide previous))
    (unless resolved
      (signal 'etaf-posframe-error (list "Panel View returned nil" view)))
    (setq buffer (generate-new-buffer
                  (format " *ETAF Panel %d*" (cl-incf etaf-posframe--counter))))
    (etaf-posframe--prepare-buffer buffer (plist-get options :title)
                                   (etaf-value theme-ref)
                                   (plist-get options :width)
                                   (and (memq (plist-get options :theme)
                                              '(light auto dark))
                                        (plist-get options :theme))
                                   (plist-get options :scrollable))
    (unwind-protect
        (progn
          (etaf-mount buffer
                      (lambda ()
                        (etaf-view
                         (etaf-posframe--surface :theme theme-ref
                                                 :appearance appearance
                                                 :surface surface
                                                 :content (lambda () resolved))))
                      (list :viewport-width (* columns char-width)
                            :viewport-height max-height))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (unless runtime
              (signal 'etaf-posframe-error
                      (list "Panel View did not mount" view)))
            (with-current-buffer buffer
              (setq etaf-posframe--theme-ref theme-ref
                    etaf-posframe--surface surface
                    etaf-posframe--appearance-ref appearance))
            (setq created (etaf-posframe--make-panel
                           :buffer buffer
                           :options options
                           :parent parent-buffer
                           :parent-frame parent-frame
                           :parent-window parent-window
                           :parent-geometry (etaf-posframe--frame-geometry parent-frame)
                           :parent-window-edges
                           (and (window-live-p parent-window)
                                (window-inside-pixel-edges parent-window))))
            (etaf-posframe--sync-surface created)
            (let ((etaf-posframe--dismissing t))
              (setf (etaf-posframe--panel-frame created)
                    (etaf-posframe--show-frame
                     created (max 1 (etaf-posframe--lines buffer)))
                    (etaf-posframe--panel-settled created) t)
              (etaf-posframe--set-frame-palette
               (etaf-posframe--panel-frame created) (etaf-value theme-ref))
              (etaf-posframe--paint-border created)
              (etaf-posframe--sync-activation)
              (etaf-posframe--watch-surface created)
              (with-current-buffer buffer
                (setq etaf-posframe--panel created
                      etaf-posframe--headerless-drag
                      (and (not (plist-get options :title))
                           (plist-get options :draggable) t)))
              (etaf-posframe--install-panel-keys runtime)
              (with-current-buffer parent-buffer
                (add-hook 'kill-buffer-hook #'etaf-posframe--parent-killed nil t))
              (push created etaf-posframe--panels)
              (when-let* ((seconds (plist-get options :auto-hide)) ((numberp seconds)))
                (setf (etaf-posframe--panel-timer created)
                      (run-at-time seconds nil
                                   (lambda ()
                                     (when (memq created etaf-posframe--panels)
                                       (etaf-posframe-hide created))))))
              (when (plist-get options :focus-on-open) (etaf-posframe--focus created))
              (etaf-posframe--refresh-hooks)
              (etaf-posframe--sync-egfx)
              (unless noninteractive (run-at-time 0.02 nil #'etaf-posframe--sync-egfx))
              (setq completed t)
              created)))
      (unless completed
        (etaf-posframe--abort-partial-panel
         created buffer parent-buffer parent-frame)))))

;;;###autoload
(defun etaf-posframe-toggle (view &rest options)
  "Hide the panel of the same `:key', or show VIEW with OPTIONS.
Without `:key' this is the panel of the current buffer.  Return the new panel,
or nil when it hid one."
  (let* ((options (etaf-posframe--validate (copy-sequence options)))
         (panel (if (plist-member options :key)
                    (etaf-posframe--panel-for-key (plist-get options :key))
                  (etaf-posframe--current-panel))))
    (if panel
        (progn (etaf-posframe-hide panel) nil)
      (apply #'etaf-posframe-show view options))))

(provide 'etaf-posframe-panel)
;;; etaf-posframe-panel.el ends here
