;;; etaf-kernel-regression-tests.el --- Wave 8 kernel regression tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public-API regression tests covering Wave 8 kernel fixes:
;; - B-01: monotonic render-phase guard in setup computeds, component scope
;;   binding in post-setup/lifecycle callbacks, and cross-runtime frame isolation
;; - B-02: declarative slot forwarding through child Components
;; - B-08: nested `etaf-mount' inside `etaf-batch' and event handlers
;; - B-09: `etaf-canvas-columns' inside `etaf-viewport-region' and
;;   scope-bound `etaf-start-transition' cancellation
;; - B-13: non-blocking cached `pmset' power-state reporting

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf-test-support)

;;;; B-01: Monotonic render phase, component scope binding & runtime isolation

(etaf-define-component etaf-kreg-mutating-computed (&key source sink)
  "Evaluate a setup computed that illegally mutates SINK during :view."
  :bindings ((bad (etaf-computed
                   (lambda ()
                     (let ((v (etaf-value source)))
                       (when (> v 0)
                         (etaf-set-value sink v))
                       (format "v=%d" v))))))
  :view (text (expr (etaf-value bad))))

(etaf-define-component etaf-kreg-post-setup-scope (&key trigger ext log)
  "Create inner watchers/computeds in mounted and watch callbacks."
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (etaf-watch ext
                   (lambda (v _old) (push (list 'mounted-watch v) (car log)))
                   :immediate t)))
    (etaf-watch trigger
                (lambda (v _old)
                  (when (> v 0)
                    (let ((inner (etaf-computed (lambda () (* 10 (etaf-value ext))))))
                      (etaf-watch inner
                                  (lambda (iv _old)
                                    (push (list 'post-watch iv) (car log)))
                                  :immediate t)))))
    nil)
  :view (text "scoped"))

(etaf-define-component etaf-kreg-late-scope-probe (&key ext capture)
  "Expose a component-bound callback to invoke after unmount."
  :setup
  (progn
    (let ((cb nil))
      (etaf-on-mounted
       (lambda ()
         (let ((scope (etaf-current-effect-scope)))
           (setq cb (lambda ()
                      (etaf-scope-run scope
                                      (lambda ()
                                        (etaf-computed (lambda () (etaf-value ext)))))))
           (setcar capture cb)))))
    nil)
  :view (text "late-scope"))

(etaf-define-component etaf-kreg-cross-runtime-outer (&key on-open)
  "Provide outer context and expose a pressable button."
  :setup (etaf-provide 'kreg-outer 'from-a)
  :view (box :ref 'open-btn :on-press on-open (text "open")))

(ert-deftest etaf-kernel-b01-computed-mutation-rejected-during-render ()
  "Setup computed mutating state during :view or phase-1 refresh signals error."
  ;; Initial mount render rejects mutation inside setup computed.
  (let ((source (etaf-ref 1))
        (sink (etaf-ref 0)))
    (should-error
     (etaf-test-with-mount
         (_rt (etaf-view (etaf-kreg-mutating-computed :source source :sink sink)))
       nil)
     :type 'etaf-render-side-effect-error)
    (should (= (etaf-value sink) 0)))
  ;; Reactive re-render (phase-1 effect pulling dirty computed) rejects too.
  (let ((source (etaf-ref 0))
        (sink (etaf-ref 0)))
    (etaf-test-with-mount
        (_rt (etaf-view (etaf-kreg-mutating-computed :source source :sink sink)))
      (should (equal (etaf-test-lines) '("v=0")))
      (should-error (etaf-set-value source 2)
                    :type 'etaf-render-side-effect-error)
      (should (= (etaf-value sink) 0)))))

(ert-deftest etaf-kernel-b01-post-setup-callbacks-bind-component-scope ()
  "Watchers/computeds created in mounted/watch callbacks dispose on unmount."
  (let ((trigger (etaf-ref 0))
        (ext (etaf-ref 1))
        (log (list nil))
        (late-cb (list nil)))
    (let ((buf (generate-new-buffer " *kreg-scope*")))
      (unwind-protect
          (progn
            (etaf-mount buf (etaf-view
                             (column
                              (etaf-kreg-post-setup-scope
                               :trigger trigger :ext ext :log log)
                              (etaf-kreg-late-scope-probe
                               :ext ext :capture late-cb)))
                        '(:viewport-width 200 :viewport-height 10))
            (should (equal (car log) '((mounted-watch 1))))
            (etaf-set-value trigger 1)
            (should (member '(post-watch 10) (car log)))
            (etaf-set-value ext 2)
            (should (member '(mounted-watch 2) (car log)))
            (should (member '(post-watch 20) (car log)))
            ;; Unmounting disposes both on-mounted and post-setup watchers.
            (let ((before-count (length (car log))))
              (etaf-unmount (etaf-runtime-for-buffer buf))
              (etaf-set-value ext 3)
              (should (= (length (car log)) before-count)))
            ;; Entering the disposed component scope signals `etaf-reactive-error'.
            (should (functionp (car late-cb)))
            (should-error (funcall (car late-cb)) :type 'etaf-reactive-error))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest etaf-kernel-b01-runtime-frame-isolation-across-runtimes ()
  "Cross-runtime mount hooks and event frames do not leak another component's Context."
  (let ((buf-a (generate-new-buffer " *kreg-rt-a*"))
        (buf-b (generate-new-buffer " *kreg-rt-b*"))
        (observed nil))
    (let ((hook (lambda (rt)
                  (when (eq (etaf-runtime-buffer rt) buf-b)
                    (push (list :rt-match (eq (etaf-current-runtime) rt)
                                :ctx (etaf-inject 'kreg-outer 'missing))
                          observed)))))
      (unwind-protect
          (progn
            (add-hook 'etaf-runtime-mount-functions hook)
            (etaf-mount buf-a
                        (etaf-view
                         (etaf-kreg-cross-runtime-outer
                          :on-open (lambda ()
                                     (etaf-mount buf-b (etaf-view (text "child"))
                                                 '(:viewport-width 200
                                                   :viewport-height 6)))))
                        '(:viewport-width 200 :viewport-height 6))
            (etaf-dispatch-event (etaf-runtime-for-buffer buf-a) 'open-btn 'press)
            (should (= (length observed) 1))
            (should (eq (plist-get (car observed) :rt-match) t))
            (should (eq (plist-get (car observed) :ctx) 'missing)))
        (remove-hook 'etaf-runtime-mount-functions hook)
        (when (buffer-live-p buf-b) (kill-buffer buf-b))
        (when (buffer-live-p buf-a) (kill-buffer buf-a))))))

;;;; B-02: Declarative slot forwarding through child Components

(etaf-define-component etaf-kreg-child-card ()
  "Child card projecting default and named footer slots."
  :view
  (column
    (text "card-hdr")
    (slot (text "card-default-fb"))
    (slot :name 'footer (text "card-footer-fb"))))

(etaf-define-component etaf-kreg-forward-default ()
  "Forward outer default slot directly through a child Component."
  :view (etaf-kreg-child-card (slot)))

(etaf-define-component etaf-kreg-forward-named-to-default ()
  "Forward outer named footer slot as default child of a child Component."
  :view (etaf-kreg-child-card (slot :name 'footer)))

(etaf-define-component etaf-kreg-forward-both ()
  "Forward outer default inside a Host and outer-foot into child's footer."
  :view
  (etaf-kreg-child-card
    (box (slot (text "outer-def-fb")))
    (slot :name 'footer
          (slot :name 'outer-foot (text "outer-foot-fb")))))

(ert-deftest etaf-kernel-b02-slot-forwarding-through-child-components ()
  "Invoking a child Component with `(slot)' or `(slot :name ...)' forwards outer slots."
  (etaf-test-with-mount
      (_rt (etaf-view (etaf-kreg-forward-default (text "from-caller"))))
    (should (equal (etaf-test-lines) '("card-hdr" "from-caller" "card-footer-fb"))))
  (etaf-test-with-mount
      (_rt (etaf-view (etaf-kreg-forward-named-to-default
                       (slot :name 'footer (text "named-from-caller")))))
    (should (equal (etaf-test-lines)
                   '("card-hdr" "named-from-caller" "card-footer-fb"))))
  (etaf-test-with-mount
      (_rt (etaf-view (etaf-kreg-forward-both
                       (text "main-body")
                       (slot :name 'outer-foot (text "custom-foot")))))
    (should (equal (etaf-test-lines) '("card-hdr" "main-body" "custom-foot"))))
  (etaf-test-with-mount
      (_rt (etaf-view (etaf-kreg-forward-both)))
    (should (equal (etaf-test-lines)
                   '("card-hdr" "outer-def-fb" "outer-foot-fb")))))

;;;; B-08: Nested `etaf-mount' inside `etaf-batch' and event handlers

(etaf-define-component etaf-kreg-mounted-recorder (&key flag)
  "Mark FLAG when mounted."
  :setup (progn (etaf-on-mounted (lambda () (setcar flag t))) nil)
  :view (text "nested-ok"))

(ert-deftest etaf-kernel-b08-nested-mount-inside-batch-and-event-handler ()
  "Nested `etaf-mount' commits synchronously before observer and mount hooks."
  (let ((buf-batch (generate-new-buffer " *kreg-nested-batch*"))
        (buf-parent (generate-new-buffer " *kreg-nested-parent*"))
        (buf-event (generate-new-buffer " *kreg-nested-event*"))
        (batch-hook-seen nil)
        (event-hook-seen nil)
        (obs-reports nil)
        (mounted-flag (list nil)))
    (let ((hook (lambda (rt)
                  (let ((buf (etaf-runtime-buffer rt)))
                    (cond
                     ((eq buf buf-batch)
                      (setq batch-hook-seen
                            (list (etaf-runtime-revision rt)
                                  (etaf-test-lines buf))))
                     ((eq buf buf-event)
                      (setq event-hook-seen
                            (list (etaf-runtime-revision rt)
                                  (etaf-test-lines buf)))))))))
      (unwind-protect
          (progn
            (add-hook 'etaf-runtime-mount-functions hook)
            ;; 1. Mount inside `etaf-batch' with `:observer'.
            (etaf-batch
              (etaf-mount buf-batch
                          (etaf-view (etaf-kreg-mounted-recorder :flag mounted-flag))
                          (list :viewport-width 200 :viewport-height 6
                                :observer (lambda (rep) (push rep obs-reports))))
              ;; Already committed BEFORE the outer batch finishes!
              (should (= (etaf-runtime-revision (etaf-runtime-for-buffer buf-batch)) 1))
              (should (equal (etaf-test-lines buf-batch) '("nested-ok")))
              (should (car mounted-flag))
              (should (equal batch-hook-seen '(1 ("nested-ok")))))
            (should obs-reports)
            ;; 2. Mount inside `:on-press' event handler with `:observer'.
            (etaf-mount buf-parent
                        (etaf-view
                         (box :ref 'spawn
                              :on-press
                              (lambda ()
                                (etaf-mount
                                 buf-event
                                 (etaf-view (text "from-event"))
                                 (list :viewport-width 200 :viewport-height 6
                                       :observer (lambda (_r) nil))))
                              (text "go")))
                        '(:viewport-width 200 :viewport-height 6))
            (etaf-dispatch-event (etaf-runtime-for-buffer buf-parent) 'spawn 'press)
            (should (= (etaf-runtime-revision (etaf-runtime-for-buffer buf-event)) 1))
            (should (equal event-hook-seen '(1 ("from-event")))))
        (remove-hook 'etaf-runtime-mount-functions hook)
        (dolist (b (list buf-event buf-parent buf-batch))
          (when (buffer-live-p b) (kill-buffer b)))))))

;;;; B-09: `etaf-canvas-columns' region awareness & scoped transitions

(etaf-define-component etaf-kreg-cols-reader (&key seen)
  "Record `etaf-canvas-columns' reactively into SEEN."
  :setup (progn (etaf-watch-effect (lambda () (setcar seen (etaf-canvas-columns)))) nil)
  :view (text "cols"))

(etaf-define-component etaf-kreg-transition-owner (&key pending fired done)
  "Schedule a deferred transition during setup."
  :setup
  (progn
    (etaf-start-transition (lambda () (setcar fired t))
                           :pending pending
                           :on-complete (lambda () (setcar done t)))
    nil)
  :view (text "trans"))

(ert-deftest etaf-kernel-b09-canvas-columns-region-and-transition-scope ()
  "`etaf-canvas-columns' respects regions and transitions cancel on unmount."
  ;; 1. `etaf-canvas-columns' reads enclosing `etaf-viewport-region'.
  (let ((seen (list nil))
        (region-w (etaf-ref 160)))
    (etaf-test-with-mount
        (rt (etaf-view
             (column
               (etaf-viewport-region :width (list 'px (etaf-value region-w))
                 (etaf-kreg-cols-reader :seen seen))))
            '(:viewport-width 400 :viewport-height 10))
      (let* ((cell-w (car (etaf-canvas-cell rt)))
             (expected-160 (max 1 (floor 160 cell-w)))
             (expected-80 (max 1 (floor 80 cell-w))))
        (should (= (car seen) expected-160))
        (etaf-set-value region-w 80)
        (should (= (car seen) expected-80)))))
  ;; 2. `etaf-start-transition' cancels pending timer when component unmounts.
  (let ((pending (etaf-ref nil))
        (fired (list nil))
        (done (list nil))
        (buf (generate-new-buffer " *kreg-trans*")))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-view
                           (etaf-kreg-transition-owner
                            :pending pending :fired fired :done done))
                      '(:viewport-width 200 :viewport-height 6))
          (should (etaf-value pending))
          (should (etaf-transition-pending-p))
          (etaf-unmount (etaf-runtime-for-buffer buf))
          (should-not (etaf-value pending))
          (should-not (etaf-transition-pending-p))
          (sleep-for 0.05)
          (should-not (car fired))
          (should-not (car done)))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 3. Calling `etaf-start-transition' inside a stopped scope is rejected.
  (let ((scope (etaf-effect-scope :detached t)))
    (etaf-scope-stop scope)
    (should-error
     (etaf-scope-run scope (lambda () (etaf-start-transition #'ignore)))
     :type 'etaf-reactive-error)
    (should-not (etaf-transition-pending-p))))

;;;; B-13: Non-blocking cached power state in `etaf-performance-report-data'

(ert-deftest etaf-kernel-b13-performance-report-never-calls-sync-pmset ()
  "`etaf-performance-report-data' never blocks on synchronous `call-process'."
  (let ((sync-calls 0))
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest _) (cl-incf sync-calls) 0)))
      (let* ((r1 (etaf-performance-report-data nil))
             (r2 (etaf-performance-report-data nil))
             (ps1 (plist-get (plist-get r1 :environment) :power-state))
             (ps2 (plist-get (plist-get r2 :environment) :power-state)))
        (should (= sync-calls 0))
        (should (plist-member ps1 :source))
        (should (plist-member ps1 :low-power-mode))
        (should (plist-member ps2 :source))))))

;;;; Round-3 Kernel: Shared Theme watcher, Compiler determinism & Event-driven keys

(etaf-define-component etaf-kreg-styled-badge ()
  "Component with `:styles' consuming a Theme token."
  :view (column (box :ref 'kreg-badge :class "badge" (text "badge")))
  :styles ((".badge" :color (etaf-theme-token :accent "#000000"))))

(etaf-define-component etaf-kreg-theme-surface (&key theme fail)
  "Provide reactive THEME over static Hosts, tokens, styles, and boundary."
  :setup (etaf-theme-provide theme)
  :render
  (etaf-node
   'column nil
   (append
    (cl-loop for i from 1 to 80
             collect (etaf-view
                      (box :height '(lh 1) :width 'stretch
                        (text "plain-static"))))
    (list
     (etaf-view
      (box :ref 'kreg-tok
           :color (etaf-theme-token :accent "#111111")
           :hover-style (list :background-color
                              (etaf-theme-token :tint "#222222"))
        (text "tok")))
     (etaf-view (etaf-kreg-styled-badge))
     (etaf-view
      (etaf-error-boundary
       :name 'theme-eb
       :fallback "theme-eb-fallback"
       (box :ref 'kreg-eb-tok
            :color (etaf-theme-token
                    :guard "#333333"
                    (lambda (v)
                      (when (eq v 'explode)
                        (error "Token transform boom"))
                      v))
         (text "eb-ok"))))
     (etaf-view
      (text (expr (if (and fail (etaf-value fail))
                      (error "Batch sibling failure")
                    "tail-ok"))))))))

(ert-deftest etaf-kernel-reactive-theme-raw-defaults-token-and-rollback ()
  "Shared reactive Theme watcher matches fresh mounts, rolls back, and isolates boundaries."
  (let* ((p1 '(:accent "#FF1122" :tint "#102030" :guard "#334455"))
         ;; p2 introduces a raw Ebox schema default (`:color') affecting plain static Hosts.
         (p2 '(:accent "#00AA44" :tint "#405060" :guard "#334455" :color "#ABCDEF"))
         ;; p3 drops the raw Ebox default back to semantic-only tokens.
         (p3 '(:accent "#2266FF" :tint "#708090" :guard "#334455"))
         ;; p4 triggers the error-boundary token transform without crashing siblings.
         (p4 '(:accent "#9933CC" :tint "#708090" :guard explode))
         (theme-ref (etaf-ref p1))
         (fail-ref (etaf-ref nil))
         (inc-buf (generate-new-buffer " *kreg-theme-inc*"))
         (ref-buf (generate-new-buffer " *kreg-theme-ref*")))
    (unwind-protect
        (progn
          (etaf-mount inc-buf
                      (etaf-view (etaf-kreg-theme-surface :theme theme-ref
                                                          :fail fail-ref))
                      '(:viewport-width 400 :viewport-height 24))
          (dolist (pal (list p2 p3))
            (etaf-set-value theme-ref pal)
            (let ((fresh-theme (etaf-ref pal)))
              (etaf-mount ref-buf
                          (etaf-view (etaf-kreg-theme-surface :theme fresh-theme))
                          '(:viewport-width 400 :viewport-height 24))
              (should (equal (with-current-buffer inc-buf (buffer-string))
                             (with-current-buffer ref-buf (buffer-string))))
              (etaf-unmount (etaf-runtime-for-buffer ref-buf))))
          ;; Failed batch rolls back theme update cleanly; clearing failure retries it.
          (let ((rt (etaf-runtime-for-buffer inc-buf))
                (snap (with-current-buffer inc-buf (buffer-string))))
            (should-error
             (etaf-batch
               (etaf-set-value theme-ref p1)
               (etaf-set-value fail-ref t)))
            (should (equal (with-current-buffer inc-buf (buffer-string)) snap))
            (should (equal (plist-get (etaf-runtime-host-props-for rt 'kreg-tok)
                                      :color)
                           "#2266FF"))
            (etaf-set-value fail-ref nil)
            (should (equal (plist-get (etaf-runtime-host-props-for rt 'kreg-tok)
                                      :color)
                           "#FF1122"))
            ;; Error-boundary isolates per-Host token transform error while siblings update.
            (etaf-set-value theme-ref p4)
            (should (equal (plist-get (etaf-runtime-host-props-for rt 'kreg-tok)
                                      :color)
                           "#9933CC"))
            (with-current-buffer inc-buf
              (should (string-match-p "theme-eb-fallback"
                                      (buffer-substring-no-properties
                                       (point-min) (point-max)))))))
      (when-let* ((rt (etaf-runtime-for-buffer ref-buf))) (etaf-unmount rt))
      (when-let* ((rt (etaf-runtime-for-buffer inc-buf))) (etaf-unmount rt))
      (when (buffer-live-p ref-buf) (kill-buffer ref-buf))
      (when (buffer-live-p inc-buf) (kill-buffer inc-buf)))))

(ert-deftest etaf-kernel-compiler-fboundp-independence-and-expr-head-determinism ()
  "Compiler rejects bare Elisp operators deterministically and ignores `fboundp' load order."
  ;; Bare reserved Elisp expression heads outside `(expr ...)' reject at compile time.
  (dolist (bad '((etaf-view (column (format "hi")))
                 (etaf-view (column (+ 1 2)))
                 (etaf-view (column (if t (text "a") (text "b"))))
                 (etaf-view (column (progn (text "a"))))))
    (should-error (macroexpand-all bad) :type 'etaf-view-syntax-error))
  ;; A symbol that happens to be `fboundp' BEFORE its Component is defined still
  ;; compiles as a Component node (zero load-order fragility) and renders once registered.
  (let ((comp-sym 'etaf-kreg-late-fbound-widget))
    (fset comp-sym (lambda () 'ordinary-fn))
    (unwind-protect
        (let ((compiled-fn
               (eval `(lambda ()
                        (etaf-view
                         (column
                           (,comp-sym :title "hello-late"))))
                     t)))
          ;; Instantiating before registration signals `etaf-component-call-error'.
          (should-error (funcall compiled-fn) :type 'etaf-component-call-error)
          ;; Registering the Component later resolves cleanly, and redefinition invalidates cache.
          (eval `(etaf-define-component ,comp-sym (&key title)
                   :view (text (expr (format "v1:%s" title))))
                t)
          (etaf-test-with-mount (_rt (funcall compiled-fn))
            (should (equal (etaf-test-lines) '("v1:hello-late"))))
          (etaf-component-redefine-run
           (lambda ()
             (eval `(etaf-define-component ,comp-sym (&key title)
                      :view (text (expr (format "v2:%s" title))))
                   t)))
          (etaf-test-with-mount (_rt (funcall compiled-fn))
            (should (equal (etaf-test-lines) '("v2:hello-late")))))
      (fmakunbound comp-sym))))

(defvar etaf-kreg--key-hits nil)

(etaf-define-keymap etaf-kreg-submap-a
  ("x" (lambda () (interactive) (push 'a etaf-kreg--key-hits)) "Sub A"))

(etaf-define-keymap etaf-kreg-submap-b
  ("x" (lambda () (interactive) (push 'b etaf-kreg--key-hits)) "Sub B"))

(ert-deftest etaf-kernel-keys-point-drift-and-subhost-post-command-sync ()
  "Sub-host keymaps sync on mount/focus/point drift with stationary `post-command-hook' fast path."
  (setq etaf-kreg--key-hits nil)
  (let ((orig-scheme etaf-direction-scheme))
    (unwind-protect
        (etaf-test-with-mount
            (rt (etaf-view
                 (column
                   (box :ref 'sub-a :tab-index 0 :keymap etaf-kreg-submap-a
                     (text "ZoneA"))
                   (box :ref 'sub-b :tab-index 0 :keymap etaf-kreg-submap-b
                     (text "ZoneB")))))
          (etaf-focus rt 'sub-a)
          (let ((map-before (etaf-runtime-active-keymap rt)))
            (should (keymapp map-before))
            ;; Stationary `post-command-hook' keeps the exact cached keymap object.
            (run-hooks 'post-command-hook)
            (should (eq map-before (etaf-runtime-active-keymap rt)))
            (call-interactively (key-binding (kbd "x")))
            (should (equal etaf-kreg--key-hits '(a))))
          ;; Moving `(point)' directly into `sub-b' without `etaf-focus' syncs on `post-command-hook'.
          (goto-char (etaf-host-ref-position rt 'sub-b))
          (run-hooks 'post-command-hook)
          ;; Direct `etaf-focus' syncs immediately without waiting for `post-command-hook'.
          (etaf-focus rt 'sub-b)
          (call-interactively (key-binding (kbd "x")))
          (should (equal etaf-kreg--key-hits '(b a)))
          ;; Option mutation detected by `post-command-hook' scalar guard refreshes base bindings.
          (let ((etaf-direction-scheme 'vim))
            (etaf-keys-rebuild-base-maps)
            (run-hooks 'post-command-hook)
            (should (commandp (key-binding (kbd "j"))))))
      (setq etaf-direction-scheme orig-scheme)
      (etaf-keys-rebuild-base-maps))))

(provide 'etaf-kernel-regression-tests)
;;; etaf-kernel-regression-tests.el ends here
