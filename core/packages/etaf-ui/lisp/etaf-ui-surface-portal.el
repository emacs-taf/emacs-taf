;;; etaf-ui-surface-portal.el --- Floating surface base and modal portal bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared floating-panel anatomy, focus-return tracking, bounded raster-image
;; detection, and child-frame modal Portal lifecycle consumed by
;; `etaf-ui-surface'.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)

(defvaralias 'etaf-ui--modal-backdrop-brightness 'etaf-ui-modal-backdrop-brightness)

(defcustom etaf-ui-modal-backdrop-brightness 0.86
  "Default brightness factor (0.0 to 1.0) of the modal backdrop scrim.
Values below 1.0 gently dim whatever the application already painted while
keeping underlying text and cards legible; 1.0 preserves full brightness while
still blocking background controls and dismissing on outside click.  Individual
dialogs and drawers may override this via `:backdrop-brightness'."
  :type 'number
  :group 'etaf)

(defcustom etaf-ui-modal-placement 'center
  "Default placement of `etaf-ui-dialog' when `:placement' is omitted.
May be `center', `right', `left', `top' or `bottom'."
  :type '(choice (const :tag "Center" center)
                 (const :tag "Right edge" right)
                 (const :tag "Left edge" left)
                 (const :tag "Top edge" top)
                 (const :tag "Bottom edge" bottom))
  :group 'etaf)

(defcustom etaf-ui-modal-backdrop-animated nil
  "When non-nil, fade modal backdrop brightness in over multiple timer ticks.
Default nil applies `etaf-ui-modal-backdrop-brightness' in a single pass when
the surface opens so interactive dialogs and drawers never trigger repeated
full-buffer backdrop repaints.  Individual components may override this via
`:animated'."
  :type 'boolean
  :group 'etaf)

(defconst etaf-ui--modal-backdrop-duration 0.12
  "Duration in seconds for the animated modal backdrop settle.")

(defconst etaf-ui--raster-scan-char-limit 8000
  "Maximum buffer characters scanned when checking visible raster images.")

(defvar etaf-ui-modal-use-child-frame nil
  "When non-nil, project centered modal dialogs into a child frame.
Default nil keeps centered dialogs rendered in-buffer via Ebox for instant
incremental updates and consistent cross-platform behavior on macOS, Windows
and Linux.  Set non-nil together with a registered `child-frame' Portal host
\(installed via `etaf-portal-register-host', for example by `etaf-posframe')
to opt into native child-frame modals on graphical displays; batch and
terminal displays always render in-buffer.")

(defvar-local etaf-ui--surface-return-stack nil
  "Saved return routes for open surfaces, newest first; not current focus.")

(defvar etaf-ui--open-surfaces nil
  "Mounted floating panels as (RUNTIME PANEL . CLOSE-FN) entries, newest first.")

(defvar etaf-ui--surface-z-counter 1000
  "Monotonic base z-index counter for open floating surfaces.")

(defun etaf-ui--next-surface-z ()
  "Allocate and return `(BACKDROP-Z . PANEL-Z)' above existing surfaces."
  (let ((base etaf-ui--surface-z-counter))
    (setq etaf-ui--surface-z-counter (+ base 2))
    (cons (1+ base) (+ base 2))))

(defun etaf-ui--release-surface-z ()
  "Reset `etaf-ui--surface-z-counter' when no floating surfaces remain open."
  (unless etaf-ui--open-surfaces
    (setq etaf-ui--surface-z-counter 1000)))

(defun etaf-ui--resolve-backdrop-brightness (override)
  "Resolve modal backdrop brightness OVERRIDE or default to `[0.0, 1.0]'."
  (let ((raw (if (numberp override) override etaf-ui-modal-backdrop-brightness)))
    (max 0.0 (min 1.0 (float raw)))))

(defun etaf-ui--modal-backdrop-start-for (target)
  "Return initial brightness before easing down to TARGET."
  (min 1.0 (max target (+ target 0.08))))

(defun etaf-ui--surface-return (buffer return-targets)
  "Record RETURN-TARGETS of a surface opened in BUFFER; return its cleanup."
  (let ((route (cons 'surface return-targets)))
    (with-current-buffer buffer
      (push route etaf-ui--surface-return-stack))
    (lambda ()
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (setq etaf-ui--surface-return-stack
                (delq route etaf-ui--surface-return-stack)))))))

(defun etaf-ui--capture-return-focus (buffer)
  "Capture ordered focus-return candidates for a surface opening in BUFFER."
  (delete-dups
   (delq nil
         (cons (when-let* ((runtime (and (buffer-live-p buffer)
                                         (etaf-runtime-for-buffer buffer)))
                           ((etaf-runtime-mounted-p runtime)))
                 (etaf-focused-host-ref runtime))
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (copy-sequence (cdar etaf-ui--surface-return-stack))))))))

(defun etaf-ui--restore-surface-focus (buffer return-focus)
  "Restore focus in BUFFER to the first live target in RETURN-FOCUS."
  (when-let* (((buffer-live-p buffer))
              (runtime (etaf-runtime-for-buffer buffer))
              ((etaf-runtime-mounted-p runtime)))
    (catch 'restored
      (dolist (target return-focus)
        (when (and (etaf-host-ref-live-p runtime target)
                   (not (plist-get (etaf-runtime-host-props-for runtime target)
                                   :disabled))
                   (etaf-host-ref-position runtime target))
          (etaf-focus runtime target)
          (throw 'restored t))))))

(defun etaf-ui--buffer-has-raster-images-p (buffer)
  "Return non-nil when BUFFER paints non-SVG raster images in its visible range."
  (when (buffer-live-p buffer)
    (let ((win (or (and (eq (window-buffer (selected-window)) buffer)
                        (selected-window))
                   (get-buffer-window buffer t))))
      (with-current-buffer buffer
        (let* ((start (if (window-live-p win)
                          (max (point-min) (min (point-max) (window-start win)))
                        (point-min)))
               (raw-end (if (window-live-p win)
                            (max start (min (point-max) (window-end win t)))
                          (point-max)))
               (end (min raw-end (+ start etaf-ui--raster-scan-char-limit)))
               (pos start)
               (found nil))
          (while (and (not found) (< pos end))
            (let ((disp (get-text-property pos 'display)))
              (when disp
                (let ((img (cond ((eq (car-safe disp) 'image) disp)
                                 ((consp (car-safe disp)) (assq 'image disp)))))
                  (when (and img (not (eq (plist-get (cdr img) :type) 'svg)))
                    (setq found t)))))
            (setq pos (next-single-property-change pos 'display nil end)))
          found)))))

(defun etaf-ui--current-theme-plist ()
  "Return the currently injected Theme plist, or nil when none is provided."
  (let ((raw (etaf-ui--reactive-value (etaf-inject 'theme))))
    (when (and (proper-list-p raw) (zerop (% (length raw) 2)))
      raw)))

(defun etaf-ui--resolve-theme-token (palette value)
  "Resolve deferred Theme token VALUE against PALETTE, or return VALUE."
  (if (etaf-theme-token-p value)
      (let* ((key (nth 1 value))
             (default (nth 2 value))
             (transform (nth 3 value))
             (raw (if (plist-member palette key) (plist-get palette key) default))
             (resolved (etaf-ui--resolve-theme-token palette raw)))
        (if transform (funcall transform resolved) resolved))
    value))

(defun etaf-ui--surface-viewport (runtime)
  "Return (WIDTH . HEIGHT) viewport for RUNTIME, or (NIL . NIL)."
  (let* ((win-vp (and runtime (etaf-runtime-mounted-p runtime)
                      (etaf-runtime-window-viewport runtime)))
         (can-vp (and runtime (etaf-runtime-mounted-p runtime)
                      (etaf-runtime-viewport runtime)))
         (w (if noninteractive
                (or (car can-vp) (car win-vp))
              (or (car win-vp) (car can-vp))))
         (h (if noninteractive
                (or (cdr can-vp) (cdr win-vp))
              (or (cdr win-vp) (cdr can-vp)))))
    (cons (and (numberp w) (> w 0) w)
          (and (numberp h) (> h 0) h))))

(defun etaf-ui--surface-dimensions (width height modal center anchor side runtime)
  "Compute surface dimensions from WIDTH, HEIGHT and RUNTIME.
MODAL, CENTER, ANCHOR and SIDE select placement bounds."
  (let* ((cell (max 1 (car (etaf-ui--canvas-cell))))
         (vp (etaf-ui--surface-viewport runtime))
         (vp-w (car vp))
         (vp-h (cdr vp))
         (req-w-px (pcase width
                     (`(ch ,(and n (pred numberp))) (* cell n))
                     (`(px ,(and n (pred numberp))) n)))
         (bounded-w-px
          (when (and (or center (and modal (not anchor) (not side)))
                     vp-w req-w-px)
            (min req-w-px (max 1 (- vp-w (* 2 cell))))))
         (req-h-rows (pcase height (`(lh ,(and n (pred integerp))) n)))
         (bounded-h-rows
          (when req-h-rows
            (if vp-h
                (min req-h-rows (max 1 (- vp-h (if side 0 4))))
              req-h-rows)))
         (portal-max-rows
          (when (and modal vp-h (not bounded-h-rows)
                     (not (memq side '(left right))))
            (max 6 (floor (* vp-h (if (memq side '(top bottom)) 0.72 0.82)))))))
    (list :cell cell
          :viewport-width vp-w
          :viewport-height vp-h
          :requested-width-px req-w-px
          :bounded-width-px bounded-w-px
          :bounded-height-rows bounded-h-rows
          :portal-max-rows portal-max-rows)))

(defun etaf-ui--surface-card-children (title close compact spacious body footer)
  "Return nodes of a card with TITLE, CLOSE, COMPACT, SPACIOUS, BODY and FOOTER."
  (let ((fg-tok (etaf-ui--style-token :ui-panel-fg))
        (muted-tok (etaf-ui--style-token :ui-muted-fg)))
    (append
     (when title
       (list
        (etaf-node
         'flex '(:class "etaf-surface-header")
         (append
          (list (etaf-node 'etaf-ui-label
                           (list :text title :variant 'strong :color fg-tok)
                           nil))
          (when close
            (list (etaf-node 'etaf-ui-button
                             (list :label "x" :variant 'ghost
                                   :aria-label "Dismiss" :help-echo "Dismiss"
                                   :tab-index -1 :color muted-tok
                                   :on-press close)
                             nil)))))))
     (list
      (etaf-node 'column
                 (list :class "etaf-surface-body"
                       :padding (if compact '((lh 0) (ch 2)) '((lh 1) (ch 2)))
                       :item-gap (if (and spacious (not compact))
                                     '(lh 1) '(lh 0)))
                 body))
     (when footer
       (list
        (etaf-node 'flex '(:class "etaf-surface-footer") footer)
        (etaf-node 'box '(:class "etaf-surface-footer-air") nil))))))

(etaf-define-component etaf-ui--modal-backdrop
    (&key ref level target-brightness use-portal z-index on-close)
  "Leaf backdrop scrim isolated so animation ticks never re-render the dialog."
  :render
  (let* ((target (etaf-ui--resolve-backdrop-brightness target-brightness))
         (brightness
          (if level
              (max target
                   (min 1.0 (etaf-animation-quantize (etaf-value level) 0.02)))
            target)))
    (etaf-node 'box
               (list :ref ref
                     :class "etaf-modal-backdrop"
                     :z-index (or z-index 1001)
                     :backdrop-filter (list 'brightness brightness)
                     :role 'presentation :tab-index -1
                     :focus-scope (when use-portal 'modal)
                     :on-dismiss (when use-portal on-close)
                     :on-press (lambda ()
                                 (when (etaf-event-pointer-p)
                                   (funcall on-close))))
               nil))
  :styles
  (("&" :position absolute :layer root
        :left (px 0) :top (lh 0)
        :width (% 100) :height (% 100)
        :z-index 1001)))

(etaf-define-component etaf-ui--modal-portal-root
    (&key state theme-ref appearance-ref)
  "Root Component mounted inside a modal child frame."
  :setup
  (progn
    (etaf-theme-provide theme-ref)
    (when appearance-ref
      (etaf-appearance-provide appearance-ref))
    (when (plist-get (etaf-value state) :help-p)
      (when-let* ((rt (etaf-current-runtime)))
        (etaf-runtime-ext-put rt 'etaf-help-portal t))))
  :render
  (let* ((spec (etaf-value state))
         (height-rows (plist-get spec :height-rows))
         (max-height-rows (plist-get spec :max-height-rows)))
    (etaf-node
     'column
     (list :ref (plist-get spec :panel)
           :class "etaf-floating-panel etaf-modal-portal-panel"
           :role 'dialog :tab-index -1
           :aria-label (plist-get spec :title)
           :on-dismiss (plist-get spec :on-close)
           :keys (plist-get spec :keys)
           :keymap (plist-get spec :keymap)
           :on-direction (plist-get spec :on-direction)
           :focus-scope 'modal :width 'stretch
           :height (when height-rows (list 'lh height-rows))
           :max-height (cond (height-rows (list 'lh height-rows))
                             (max-height-rows (list 'lh max-height-rows)))
           :item-gap '(lh 0) :padding '((lh 0) (ch 0))
           :overflow (when (or height-rows max-height-rows) 'scroll))
     (etaf-ui--surface-card-children
      (plist-get spec :title) (plist-get spec :on-close)
      (plist-get spec :compact) t
      (plist-get spec :body) (plist-get spec :footer))))
  :styles
  (("&" :color (etaf-theme-token :ui-panel-fg "#252A2E")
        :background-color (etaf-theme-token :ui-panel-bg "#FFFDF8"))
   (".etaf-surface-header"
    :width stretch :flex-direction row
    :justify-content space-between :align-items center
    :padding ((lh 0) (ch 2))
    :border-bottom-width (px 1) :border-bottom-style solid
    :border-bottom-color (etaf-theme-token :ui-panel-border "#687386"))
   (".etaf-surface-footer"
    :width stretch :flex-direction row
    :justify-content flex-end :align-items center
    :gap ((lh 0) (ch 1)) :padding ((lh 0) (ch 2)))
   (".etaf-surface-footer-air" :height (lh 1))))

(defun etaf-ui--modal-portal-view (state theme-ref appearance-ref)
  "Return a View builder for STATE, THEME-REF and APPEARANCE-REF."
  (lambda ()
    (etaf-node 'etaf-ui--modal-portal-root
               (list :state state
                     :theme-ref theme-ref
                     :appearance-ref appearance-ref)
               nil)))

(defun etaf-ui--portal-eligible-p (modal center anchor side)
  "Return non-nil when MODAL, CENTER, ANCHOR and SIDE allow a child-frame portal."
  (and modal center (not anchor) (not side)
       etaf-ui-modal-use-child-frame
       (functionp (etaf-portal-host 'child-frame))
       (not noninteractive)
       (plist-get (etaf-display-capabilities) :child-frame)))

(defun etaf-ui--build-portal-palette (inherited)
  "Build portal theme palette plist inheriting INHERITED with panel fallbacks."
  (append
   inherited
   (cl-loop for key in '(:ui-panel-bg :ui-panel-fg :ui-panel-border
                         :ui-fg :ui-accent)
            unless (plist-member inherited key)
            append (list key (etaf-ui--resolve-theme-token
                              inherited (etaf-ui--style-token key))))))

(cl-defstruct (etaf-ui--portal-ctrl (:constructor etaf-ui--portal-ctrl-make)
                                    (:copier nil))
  "Mutable lifecycle state for one mounted `etaf-ui--modal-portal-bridge'."
  scope buffer panel help-p
  portal-state portal-theme portal-appearance
  spec-fn start-anim-fn
  handle opening dirty last-spec retry-timer (retries 0)
  mounted cleanup registration)

(defun etaf-ui--portal-handle-live-p (handle)
  "Return non-nil when portal HANDLE still owns a live child runtime."
  (and handle
       (let ((rt-fn (plist-get handle :runtime-fn)))
         (or (not (functionp rt-fn)) (funcall rt-fn)))))

(defun etaf-ui--portal-close-handle (ctrl)
  "Close and clear CTRL's active child-frame portal handle, if any."
  (when-let* ((handle (etaf-ui--portal-ctrl-handle ctrl)))
    (setf (etaf-ui--portal-ctrl-handle ctrl) nil
          (etaf-ui--portal-ctrl-last-spec ctrl) nil)
    (let ((close-fn (plist-get handle :close)))
      (when (functionp close-fn)
        (funcall close-fn)))))

(defun etaf-ui--portal-apply-spec (ctrl spec)
  "Publish SPEC into CTRL's reactive portal state, theme and appearance refs."
  (let ((theme-plist (plist-get spec :theme))
        (app-mode (plist-get spec :appearance))
        (portal-theme (etaf-ui--portal-ctrl-portal-theme ctrl))
        (portal-appearance (etaf-ui--portal-ctrl-portal-appearance ctrl)))
    (unless (equal theme-plist (etaf-value portal-theme))
      (setf (etaf-value portal-theme) theme-plist))
    (when (and (memq app-mode '(light dark))
               (not (eq app-mode (etaf-value portal-appearance))))
      (setf (etaf-value portal-appearance) app-mode))
    (setf (etaf-value (etaf-ui--portal-ctrl-portal-state ctrl)) spec
          (etaf-ui--portal-ctrl-last-spec ctrl) spec)))

(defun etaf-ui--portal-open-host (ctrl host-fn win spec)
  "Invoke HOST-FN to mount a child-frame portal for CTRL on WIN with SPEC."
  (let ((buffer (etaf-ui--portal-ctrl-buffer ctrl))
        (panel (etaf-ui--portal-ctrl-panel ctrl))
        (portal-state (etaf-ui--portal-ctrl-portal-state ctrl))
        (portal-theme (etaf-ui--portal-ctrl-portal-theme ctrl))
        (portal-appearance (etaf-ui--portal-ctrl-portal-appearance ctrl)))
    (funcall
     host-fn
     (list :key (cons buffer panel)
           :parent-buffer buffer
           :parent-window win
           :panel panel
           :title (plist-get spec :title)
           :width-px (plist-get spec :width-px)
           :height-rows (plist-get spec :height-rows)
           :max-height-rows (plist-get spec :max-height-rows)
           :help-p (etaf-ui--portal-ctrl-help-p ctrl)
           :theme portal-theme
           :appearance portal-appearance
           :view (etaf-ui--modal-portal-view
                  portal-state portal-theme portal-appearance)
           :on-close (plist-get spec :on-close)))))

(defun etaf-ui--portal-schedule-retry (ctrl)
  "Schedule a scoped retry of `etaf-ui--portal-sync' on CTRL when window lags."
  (let ((scope (etaf-ui--portal-ctrl-scope ctrl))
        (retries (etaf-ui--portal-ctrl-retries ctrl)))
    (when (and (< retries 3)
               (not (timerp (etaf-ui--portal-ctrl-retry-timer ctrl)))
               scope (etaf-ui--portal-ctrl-mounted ctrl))
      (cl-incf (etaf-ui--portal-ctrl-retries ctrl))
      (let ((delay (if (= (etaf-ui--portal-ctrl-retries ctrl) 1) 0 0.05)))
        (setf (etaf-ui--portal-ctrl-retry-timer ctrl)
              (etaf-scope-run
               scope
               (lambda ()
                 (etaf-scoped-timer
                  delay nil
                  (lambda ()
                    (setf (etaf-ui--portal-ctrl-retry-timer ctrl) nil)
                    (etaf-ui--portal-sync ctrl))))))))))

(defun etaf-ui--portal-sync (ctrl)
  "Single-path sync of CTRL's child-frame portal over `etaf-portal-host'."
  (when (etaf-ui--portal-ctrl-mounted ctrl)
    (if (etaf-ui--portal-ctrl-opening ctrl)
        (setf (etaf-ui--portal-ctrl-dirty ctrl) t)
      (when-let* ((spec (funcall (etaf-ui--portal-ctrl-spec-fn ctrl))))
        (let ((handle (etaf-ui--portal-ctrl-handle ctrl)))
          (if (etaf-ui--portal-handle-live-p handle)
              (unless (equal spec (etaf-ui--portal-ctrl-last-spec ctrl))
                (etaf-ui--portal-apply-spec ctrl spec)
                (let ((update-fn (plist-get handle :update)))
                  (when (functionp update-fn)
                    (funcall update-fn spec))))
            (setf (etaf-ui--portal-ctrl-handle ctrl) nil
                  (etaf-ui--portal-ctrl-last-spec ctrl) nil)
            (let* ((buffer (etaf-ui--portal-ctrl-buffer ctrl))
                   (win (and (buffer-live-p buffer)
                             (get-buffer-window buffer t)))
                   (host-fn (and (window-live-p win)
                                 (etaf-portal-host 'child-frame))))
              (if (not (window-live-p win))
                  (etaf-ui--portal-schedule-retry ctrl)
                (when (functionp host-fn)
                  (etaf-ui--portal-apply-spec ctrl spec)
                  (setf (etaf-ui--portal-ctrl-retries ctrl) 0
                        (etaf-ui--portal-ctrl-opening ctrl) t
                        (etaf-ui--portal-ctrl-dirty ctrl) nil)
                  (unwind-protect
                      (when-let* ((opened (etaf-ui--portal-open-host
                                           ctrl host-fn win spec)))
                        (if (etaf-ui--portal-ctrl-mounted ctrl)
                            (progn
                              (setf (etaf-ui--portal-ctrl-handle ctrl) opened)
                              (funcall (etaf-ui--portal-ctrl-start-anim-fn ctrl)))
                          (let ((close-fn (plist-get opened :close)))
                            (when (functionp close-fn)
                              (funcall close-fn)))))
                    (setf (etaf-ui--portal-ctrl-opening ctrl) nil))
                  (when (and (etaf-ui--portal-ctrl-dirty ctrl)
                             (etaf-ui--portal-ctrl-mounted ctrl))
                    (setf (etaf-ui--portal-ctrl-dirty ctrl) nil)
                    (etaf-ui--portal-sync ctrl)))))))))))

(defun etaf-ui--portal-install-lifecycle
    (ctrl buffer panel backdrop-ref return-focus on-close-prop)
  "Attach lifecycle hooks on CTRL for BUFFER and PANEL.
BACKDROP-REF, RETURN-FOCUS and ON-CLOSE-PROP wire focus and dismissal."
  (etaf-on-mounted
   (lambda ()
     (setf (etaf-ui--portal-ctrl-mounted ctrl) t
           (etaf-ui--portal-ctrl-cleanup ctrl)
           (etaf-ui--surface-return buffer return-focus))
     (let ((rt (or (etaf-current-runtime) (etaf-runtime-for-buffer buffer))))
       (when rt
         (let ((reg (cons rt (cons panel
                                   (lambda ()
                                     (let ((fn (etaf-value on-close-prop)))
                                       (when (functionp fn) (funcall fn))))))))
           (setf (etaf-ui--portal-ctrl-registration ctrl) reg)
           (push reg etaf-ui--open-surfaces))
         (when (and (etaf-host-ref-live-p rt backdrop-ref)
                    (etaf-host-ref-position rt backdrop-ref))
           (etaf-focus rt backdrop-ref)))
       (etaf-next-tick (lambda () (etaf-ui--portal-sync ctrl))))))
  (etaf-on-updated
   (lambda ()
     (etaf-next-tick (lambda () (etaf-ui--portal-sync ctrl)))))
  (etaf-on-unmounted
   (lambda ()
     (setf (etaf-ui--portal-ctrl-mounted ctrl) nil)
     (when (timerp (etaf-ui--portal-ctrl-retry-timer ctrl))
       (cancel-timer (etaf-ui--portal-ctrl-retry-timer ctrl))
       (setf (etaf-ui--portal-ctrl-retry-timer ctrl) nil))
     (etaf-ui--portal-close-handle ctrl)
     (when-let* ((cleanup (etaf-ui--portal-ctrl-cleanup ctrl)))
       (funcall cleanup))
     (when-let* ((reg (etaf-ui--portal-ctrl-registration ctrl)))
       (setq etaf-ui--open-surfaces (delq reg etaf-ui--open-surfaces))
       (setf (etaf-ui--portal-ctrl-registration ctrl) nil)
       (etaf-ui--release-surface-z))
     (etaf-ui--restore-surface-focus buffer return-focus))))

(etaf-define-component etaf-ui--modal-portal-bridge
    (&key spec body footer backdrop backdrop-brightness animated on-close)
  "Project a centered modal dialog into a child-frame Portal with dimmed scrim."
  :bindings
  ((panel (etaf-local-ref 'panel))
   (backdrop-ref (etaf-local-ref 'backdrop))
   (z-pair (etaf-ui--next-surface-z))
   (buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (return-focus (etaf-ui--capture-return-focus buffer))
   (init-brightness (etaf-ui--resolve-backdrop-brightness
                     (etaf-ui--reactive-value backdrop-brightness)))
   (use-anim (and animated backdrop etaf-animation-enabled
                  (< init-brightness 1.0)
                  (not (etaf-ui--buffer-has-raster-images-p buffer))))
   (backdrop-target
    (when use-anim
      (etaf-ref (etaf-ui--modal-backdrop-start-for init-brightness))))
   (backdrop-level
    (when backdrop-target
      (etaf-transition backdrop-target
                       :duration etaf-ui--modal-backdrop-duration
                       :easing 'ease-out
                       :name 'etaf-modal-backdrop)))
   (portal-state (etaf-ref nil :name 'etaf-modal-portal-state))
   (portal-theme (etaf-ref nil :name 'etaf-modal-portal-theme))
   (portal-appearance (etaf-ref 'light :name 'etaf-modal-portal-appearance))
   (help-modal-p (etaf-inject 'etaf-help-modal nil))
   (spec-prop (etaf-prop :spec))
   (body-prop (etaf-prop :body))
   (footer-prop (etaf-prop :footer))
   (on-close-prop (etaf-prop :on-close))
   (bb-prop (etaf-prop :backdrop-brightness))
   (full-spec
    (etaf-computed
     (lambda ()
       (append (list :use-portal t :panel panel :help-p help-modal-p)
               (etaf-value spec-prop)
               (list :body (etaf-value body-prop)
                     :footer (etaf-value footer-prop)))))))
  :setup
  (let* ((anim-started nil)
         (ctrl (etaf-ui--portal-ctrl-make
                :scope (etaf-current-effect-scope)
                :buffer buffer :panel panel :help-p help-modal-p
                :portal-state portal-state
                :portal-theme portal-theme
                :portal-appearance portal-appearance
                :spec-fn (lambda () (etaf-value full-spec))
                :start-anim-fn
                (lambda ()
                  (when (and backdrop-target (not anim-started))
                    (setq anim-started t)
                    (setf (etaf-value backdrop-target)
                          (etaf-ui--resolve-backdrop-brightness
                           (etaf-ui--reactive-value (etaf-value bb-prop)))))))))
    (etaf-ui--portal-install-lifecycle
     ctrl buffer panel backdrop-ref return-focus on-close-prop))
  :render
  (let* ((_ (etaf-value full-spec))
         (_ (ignore spec body footer animated))
         (target-brightness
          (etaf-ui--resolve-backdrop-brightness
           (etaf-ui--reactive-value backdrop-brightness))))
    (if backdrop
        (etaf-node 'fragment nil
                   (list (etaf-node 'etaf-ui--modal-backdrop
                                    (list :ref backdrop-ref
                                          :level backdrop-level
                                          :target-brightness target-brightness
                                          :use-portal t
                                          :z-index (car z-pair)
                                          :on-close on-close)
                                    nil)))
      (etaf-node 'fragment nil nil))))

(provide 'etaf-ui-surface-portal)
;;; etaf-ui-surface-portal.el ends here
