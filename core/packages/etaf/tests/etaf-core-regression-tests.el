;;; etaf-core-regression-tests.el --- Core runtime regression tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public-API-only ERT regression tests covering CRIT-01..CRIT-07, H1..H16,
;; and Medium fixes in the ETAF reactive kernel, transactions, compiler,
;; reconciler, runtime, presentation, viewport, context, store, portal,
;; observer, list-cache, and facade layers.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf-test-support)

;;;; CRIT-01: Dependency pruning without zombie subscriptions

(ert-deftest etaf-creg-crit01-large-fanout-dep-switch-no-zombies ()
  "Dropping a dependency when nsubs > 16 prunes observers without zombies."
  (let* ((source (etaf-ref 0))
         (flag (etaf-ref t))
         (runs 0)
         (stops nil))
    (unwind-protect
        (progn
          (dotimes (_ 30)
            (push (etaf-watch-effect
                   (lambda ()
                     (when (etaf-value flag)
                       (etaf-value source))
                     (cl-incf runs)))
                  stops))
          (should (= runs 30))
          ;; Switching flag off unsubscribes all 30 observers from source (>16).
          (etaf-set-value flag nil)
          (should (= runs 60))
          ;; Subsequent writes to source must not trigger any zombie observer.
          (etaf-set-value source 1)
          (etaf-set-value source 2)
          (should (= runs 60)))
      (dolist (stop stops) (funcall stop)))))

;;;; CRIT-02: Self-stopping effect and computed never re-subscribe

(ert-deftest etaf-creg-crit02-self-stopping-effect-and-computed ()
  "Effects and computeds that stop themselves during execution stay unsubscribed."
  (let* ((src (etaf-ref 1))
         (runs 0)
         (stop nil))
    (setq stop
          (etaf-watch-effect
           (lambda ()
             (let ((v (etaf-value src)))
               (cl-incf runs)
               (when (= v 2)
                 (funcall stop))))))
    (should (= runs 1))
    (etaf-set-value src 2)
    (should (= runs 2))
    (etaf-set-value src 3)
    (etaf-set-value src 4)
    (should (= runs 2)))
  ;; Computed stopping its own scope during evaluation must not stay subscribed.
  (let* ((src (etaf-ref 1))
         (scope (etaf-effect-scope :detached t))
         (comp-runs 0)
         (comp (etaf-scope-run
                scope
                (lambda ()
                  (etaf-computed
                   (lambda ()
                     (cl-incf comp-runs)
                     (let ((v (etaf-value src)))
                       (when (= v 2)
                         (etaf-scope-stop scope))
                       v)))))))
    (should (= (etaf-value comp) 1))
    (should (= comp-runs 1))
    (etaf-set-value src 2)
    (should (= (etaf-value comp) 2))
    (should (= comp-runs 2))
    ;; Inactive computed does not stay subscribed as a zombie observer.
    (etaf-set-value src 3)
    (should (= comp-runs 2))))

;;;; CRIT-03: Host restyle fast path preserves Behavior-merged props

(ert-deftest etaf-creg-crit03-host-restyle-preserves-behavior-props ()
  "Restyling a plain style prop on a Host with `:use' preserves Behavior props."
  (let* ((bg (etaf-ref "#111111"))
         (pressed 0)
         (beh (etaf-behavior-create
               'etaf-creg-pressable
               :role 'button
               :tab-index 0
               :on-press (lambda () (cl-incf pressed)))))
    (etaf-test-with-mount
        (rt (etaf-view
             (box :ref 'target :use beh :bgcolor (expr (etaf-value bg))
               (text "click"))))
      (etaf-dispatch-event rt 'target 'press)
      (should (= pressed 1))
      ;; Trigger fast-path restyle on :bgcolor.
      (etaf-set-value bg "#222222")
      (let ((props (etaf-runtime-host-props-for rt 'target)))
        (should (equal (plist-get props :bgcolor) "#222222"))
        (should (eq (plist-get props :role) 'button))
        (should (functionp (plist-get props :on-press))))
      (etaf-dispatch-event rt 'target 'press)
      (should (= pressed 2)))))

;;;; CRIT-04: Rollback restores subscriptions of temporarily stopped effects

(ert-deftest etaf-creg-crit04-rollback-restores-stopped-effect-subscriptions ()
  "A committed effect stopped before a rollback still tracks writes afterwards."
  (let ((mode (etaf-ref t))
        (msg (etaf-ref "hello")))
    (etaf-test-with-mount
        (rt (etaf-view
              (column
                (box :if (etaf-value mode)
                  (text (expr (etaf-value msg))))
                (box :else t
                  (text (expr (error "else-boom")))))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("hello")))
      ;; Switch to failing branch -> stops msg effect -> rolls back.
      (should-error (etaf-set-value mode nil))
      (should (equal (etaf-test-lines) '("hello")))
      ;; Restore mode so branch keeps existing segment, then update msg.
      (etaf-set-value mode t)
      (etaf-set-value msg "world")
      (should (equal (etaf-test-lines) '("world"))))))

;;;; CRIT-05: Drain iteration limit & multi-runtime commit isolation

(ert-deftest etaf-creg-crit05-drain-cycle-limit-and-runtime-isolation ()
  "Infinite reactive cycles fail cleanly and one failing Runtime spares others."
  ;; Part A: mutually triggering watchers hit max-iteration limit cleanly.
  (let* ((a (etaf-ref 0))
         (b (etaf-ref 0))
         (s1 (etaf-watch a (lambda (v _old) (etaf-set-value b (1+ v)))))
         (s2 (etaf-watch b (lambda (v _old) (etaf-set-value a (1+ v))))))
    (unwind-protect
        (should-error (etaf-set-value a 1) :type 'etaf-reactive-error)
      (funcall s1)
      (funcall s2)))
  ;; Part B: two Runtimes sharing a ref; commit failure in #1 spares #2.
  (let* ((shared (etaf-ref 1))
         (fail-commit t)
         (drv-name 'etaf-creg-failing-drv)
         (buf1 (generate-new-buffer " *etaf-creg-rt1*"))
         (buf2 (generate-new-buffer " *etaf-creg-rt2*")))
    (unwind-protect
        (progn
          (etaf-register-renderer
           drv-name
           (list :available-p (lambda (_buf) t)
                 :init (lambda (_rt _buf) (list :mock-pt t))
                 :commit (lambda (rt)
                           (when (and fail-commit (> (etaf-runtime-revision rt) 0))
                             (error "commit-boom")))))
          (etaf-mount buf1 (etaf-view (text (expr (format "A=%d" (etaf-value shared)))))
                      (list :viewport-width 400 :viewport-height 20 :renderer drv-name))
          (etaf-mount buf2 (etaf-view (text (expr (format "B=%d" (etaf-value shared)))))
                      (list :viewport-width 400 :viewport-height 20))
          (should (equal (etaf-test-lines buf1) '("A=1")))
          (should (equal (etaf-test-lines buf2) '("B=1")))
          ;; Trigger update: rt1 commit throws, rt2 must still commit!
          (should-error (etaf-set-value shared 2))
          (should (equal (etaf-test-lines buf2) '("B=2")))
          ;; After clearing fault, subsequent writes update both Runtimes.
          (setq fail-commit nil)
          (etaf-set-value shared 3)
          (should (equal (etaf-test-lines buf1) '("A=3")))
          (should (equal (etaf-test-lines buf2) '("B=3"))))
      (etaf-register-renderer drv-name nil)
      (when (buffer-live-p buf1) (kill-buffer buf1))
      (when (buffer-live-p buf2) (kill-buffer buf2)))))

;;;; CRIT-06: Throwing :on-error callback triggers clean transactional rollback

(ert-deftest etaf-creg-crit06-throwing-on-error-rolls-back-cleanly ()
  "An error thrown from error-boundary `:on-error' rolls back partial updates."
  (let ((label (etaf-ref "before"))
        (boom (etaf-ref nil)))
    (etaf-test-with-mount
        (rt (etaf-view
              (column
                (text (expr (etaf-value label)))
                (etaf-error-boundary
                 :on-error (lambda (_info) (error "on-error-boom"))
                 (text (expr (if (etaf-value boom) (error "child-boom") "ok")))))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("before" "ok")))
      (should-error
       (etaf-batch
         (etaf-set-value label "corrupted")
         (etaf-set-value boom t)))
      ;; Buffer must retain the rolled-back committed state.
      (should (equal (etaf-test-lines) '("before" "ok"))))))

;;;; CRIT-07: Phase-2 :flush 'post watchers never fire for rolled-back render

(ert-deftest etaf-creg-crit07-post-watcher-suppressed-on-rollback ()
  "Post-flush watchers are discarded when the render transaction rolls back."
  (let ((x (etaf-ref 1))
        (boom (etaf-ref nil))
        (seen nil)
        (stop nil))
    (unwind-protect
        (etaf-test-with-mount
            (rt (etaf-view
                  (column
                    (text (expr (format "x=%d" (etaf-value x))))
                    (text (expr (if (etaf-value boom) (error "boom") "ok"))))))
          (ignore rt)
          (setq stop (etaf-watch x (lambda (new _old) (push new seen)) :flush 'post))
          (should-error
           (etaf-batch
             (etaf-set-value x 2)
             (etaf-set-value boom t)))
          ;; Rolled back -> post watcher must NOT have observed 2.
          (should (null seen))
          (should (equal (etaf-test-lines) '("x=1" "ok")))
          ;; Clean update commits -> post watcher fires normally.
          (etaf-batch
            (etaf-set-value boom nil)
            (etaf-set-value x 3))
          (should (equal seen '(3)))
          (should (equal (etaf-test-lines) '("x=3" "ok"))))
      (when stop (funcall stop)))))

;;;; H1: Rollback journals sticky, presentation bucket, sync boundary & runtime

(ert-deftest etaf-creg-h1-rollback-journals-pres-and-behavior-runtime ()
  "Rollback preserves text-override presentation and supplies runtime to cleanup."
  ;; Part A: Behavior cleanup on rollback receives active `etaf-current-runtime'.
  (let* ((show (etaf-ref nil))
         (cleanup-rt nil)
         (beh (etaf-behavior-create
               'etaf-creg-rt-beh
               :install (lambda ()
                          (lambda ()
                            (setq cleanup-rt (etaf-current-runtime)))))))
    (etaf-test-with-mount
        (rt (etaf-view
             (column
               (box :if (etaf-value show) :use beh (text "beh"))
               (text (expr (if (etaf-value show) (error "rollback-beh") "idle"))))))
      (should-error (etaf-set-value show t))
      (should (eq cleanup-rt rt))))
  ;; Part B: Text override presentation survives a rolled-back text update.
  (let ((txt (etaf-ref "base"))
        (boom (etaf-ref nil)))
    (etaf-test-with-mount
        (rt (etaf-view
             (column
               (text :ref 't1 (expr (etaf-value txt)))
               (text (expr (if (etaf-value boom) (error "boom") "ok"))))))
      (let* ((tree (etaf-runtime-host-tree rt))
             (t1-id (plist-get (car (plist-get (car tree) :children)) :id)))
        (should (etaf-runtime-set-host-presentation
                 rt t1-id 'ov (list :mode 'override :text "OVERRIDDEN")))
        (should (equal (etaf-test-lines) '("OVERRIDDEN" "ok")))
        (should-error
         (etaf-batch
           (etaf-set-value txt "changed")
           (etaf-set-value boom t)))
        ;; Rollback must restore OVERRIDDEN and keep the override entry alive.
        (should (equal (etaf-test-lines) '("OVERRIDDEN" "ok")))))))

;;;; H2: Text Host accepts declarative control heads (when/unless/cond/let/let*)

(ert-deftest etaf-creg-h2-text-host-accepts-declarative-control-heads ()
  "Text Host compiles single when/unless/cond/let/let* child as text expr."
  (let ((flag (etaf-ref t))
        (num (etaf-ref 3)))
    (etaf-test-with-mount
        (rt (etaf-view
              (column
                (text (when (etaf-value flag) "YES"))
                (text (unless (etaf-value flag) "NO"))
                (text (cond ((etaf-value flag) "C1") (t "C2")))
                (text (let ((n (etaf-value num))) (format "N=%d" n)))
                (text (let* ((a (etaf-value num)) (b (* a 2)))
                        (format "D=%d" b))))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("YES" "C1" "N=3" "D=6")))
      (etaf-batch
        (etaf-set-value flag nil)
        (etaf-set-value num 5))
      (should (equal (etaf-test-lines) '("NO" "C2" "N=5" "D=10"))))))

;;;; H3: Compiler unwraps (expr ...) in :if, :else-if, and :for :key

(ert-deftest etaf-creg-h3-compiler-unwraps-expr-in-directives ()
  "Directives `:if', `:else-if', and `:for' `:key' accept `(expr FORM)'."
  (let ((mode (etaf-ref 1))
        (items (etaf-ref '((1 . "one") (2 . "two")))))
    (etaf-test-with-mount
        (rt (etaf-view
              (column
                (text :if (expr (= (etaf-value mode) 1)) "M1")
                (text :else-if (expr (= (etaf-value mode) 2)) "M2")
                (text :else t "M3")
                (text :for (it (etaf-value items)) :key (expr (car it))
                  (expr (cdr it))))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("M1" "one" "two")))
      (etaf-set-value mode 2)
      (should (equal (etaf-test-lines) '("M2" "one" "two")))
      (etaf-batch
        (etaf-set-value mode 9)
        (etaf-set-value items '((2 . "TWO") (1 . "ONE"))))
      (should (equal (etaf-test-lines) '("M3" "TWO" "ONE"))))))

;;;; H4: :for strips :key from row body so key evaluates once (no prop effect)

(etaf-define-component etaf-creg-for-row-comp (&key label)
  :view (text (expr label)))

(ert-deftest etaf-creg-h4-for-row-key-evaluated-once-and-preserved ()
  "`:for' evaluates `:key' once per row without dynamic Host `:key' holes."
  (let ((items (etaf-ref '((a . "alpha") (b . "beta"))))
        (key-evals 0))
    (etaf-test-with-mount
        (rt (etaf-view
             (column
               (row :for (it (etaf-value items))
                    :key (progn (cl-incf key-evals) (car it))
                 (text (expr (cdr it))))
               (etaf-creg-for-row-comp :for (it (etaf-value items))
                                       :key (car it)
                                       :label (cdr it)))))
      ;; Key evaluated once per item (2 items -> 2 evals, not 4).
      (should (= key-evals 2))
      ;; Component rows still expose :key in inspect tree.
      (let* ((tree (etaf-runtime-inspect-tree rt))
             (kids (plist-get (car tree) :children))
             (comp-keys (cl-loop for n in kids
                                 when (eq (plist-get n :kind) 'component)
                                 collect (plist-get n :key))))
        (should (equal comp-keys '(a b)))))))

;;;; H5 & H6: etaf-on-unmounted context/boundary & child-scope boundary catching

(etaf-define-component etaf-creg-unmount-child (&key fail-p log)
  :setup
  (progn
    (etaf-on-unmounted
     (lambda ()
       (push (etaf-inject 'creg-ctx nil) (car log))
       (when fail-p (error "unmount-boom"))))
    nil)
  :view (text "child"))

(etaf-define-component etaf-creg-provider (&key val show log on-err)
  :setup (progn (etaf-provide 'creg-ctx val) nil)
  :view
  (etaf-error-boundary
   :fallback "UNMOUNT-CAUGHT"
   :on-error on-err
   (etaf-creg-unmount-child :if (etaf-value show)
                            :fail-p t :log log)))

(etaf-define-component etaf-creg-child-scope-watch (&key trigger)
  :setup
  (let ((child-scope (etaf-effect-scope :name 'inner-scope)))
    (etaf-scope-run
     child-scope
     (lambda ()
       (etaf-watch trigger
                   (lambda (v _old)
                     (when v (error "child-scope-boom"))))))
    nil)
  :view (text "watching"))

(ert-deftest etaf-creg-h5-on-unmounted-has-context-and-error-boundary ()
  "`etaf-on-unmounted' runs with Context and inside enclosing error boundary."
  (let ((show (etaf-ref t))
        (log (list nil))
        (caught nil))
    (etaf-test-with-mount
        (rt (etaf-view
              (etaf-creg-provider
               :val 'from-provider
               :show show
               :log log
               :on-err (lambda (info) (setq caught info)))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("child")))
      (etaf-set-value show nil)
      (should (equal (car log) '(from-provider)))
      (should caught)
      (should (equal (etaf-test-lines) '("UNMOUNT-CAUGHT"))))))

(ert-deftest etaf-creg-h6-error-boundary-catches-child-scope-errors ()
  "Effects owned by a child Scope are caught by enclosing `etaf-error-boundary'."
  (let ((trigger (etaf-ref nil))
        (caught nil))
    (etaf-test-with-mount
        (rt (etaf-view
              (etaf-error-boundary
               :fallback "SCOPE-CAUGHT"
               :on-error (lambda (info) (setq caught info))
               (etaf-creg-child-scope-watch :trigger trigger))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("watching")))
      (etaf-set-value trigger t)
      (should caught)
      (should (equal (etaf-test-lines) '("SCOPE-CAUGHT"))))))

;;;; H7 & H8: Viewport region direct slot resolution & scope-dispose cleanup

(etaf-define-component etaf-creg-outer-vp-wrapper ()
  :view
  (row :width '(px 400)
    (box :width '(px 120) (text "side"))
    (etaf-viewport-region
      (text (expr (format "inner=%S" (etaf-viewport)))))))

(ert-deftest etaf-creg-h7-h8-viewport-region-direct-slot-and-rollback ()
  "Direct slotted exprs inside `etaf-viewport-region' read region viewport."
  ;; Direct root slotted expr without intermediate Component.
  (etaf-test-with-mount
      (rt (etaf-view
            (row :width '(px 400)
              (box :width '(px 120) (text "side"))
              (etaf-viewport-region
                (text (expr (format "vp=%S" (car-safe (etaf-viewport)))))))))
    (ignore rt)
    (should (string-match-p "vp=280" (etaf-test-text))))
  ;; Outer Component passing direct slotted expr into `etaf-viewport-region'.
  (etaf-test-with-mount
      (rt (etaf-view (etaf-creg-outer-vp-wrapper)))
    (ignore rt)
    (should (string-match-p "inner=(280" (etaf-test-text))))
  ;; H8: Failed mount/rollback inside branch cleans up viewport region cleanly.
  (let ((show (etaf-ref nil)))
    (etaf-test-with-mount
        (rt (etaf-view
             (column
               (etaf-viewport-region :if (etaf-value show)
                 (text (expr (error "vp-child-boom"))))
               (text "stable"))))
      (should-error (etaf-set-value show t))
      (should (equal (etaf-test-lines) '("stable")))
      ;; Refit/flush afterwards must work without leaking dead region hosts.
      (etaf-runtime-refit rt 600 30)
      (should (equal (etaf-test-lines) '("stable"))))))

;;;; H9: etaf-runtime-host-text-offset-at works on plain text Hosts

(ert-deftest etaf-creg-h9-text-offset-at-plain-text-host ()
  "`etaf-runtime-host-text-offset-at' resolves plain `(text ...)' without `:ref'."
  (etaf-test-with-mount
      (rt (etaf-view (column (text "hello plain world"))))
    (goto-char (point-min))
    (should (search-forward "plain" nil t))
    (let ((info (etaf-runtime-host-text-offset-at rt (match-beginning 0))))
      (should info)
      (should (integerp (plist-get info :id)))
      (should (= (plist-get info :offset) 6))
      (should (equal (plist-get info :text) "hello plain world")))))

;;;; H10: Component patch skips applying new attrs to stale multi-root view

(etaf-define-component etaf-creg-shape-shifter (&key multi)
  :render
  (if multi
      (etaf-view (fragment (text "A") (text "B")))
    (etaf-view (box (text "SINGLE")))))

(ert-deftest etaf-creg-h10-comp-patch-skips-stale-view-when-render-dirty ()
  "Simultaneous prop + attr change does not apply new attrs to stale multi-root."
  (let ((multi (etaf-ref t)))
    (etaf-test-with-mount
        (rt (etaf-view
              (column
                (expr (if (etaf-value multi)
                          (etaf-node 'etaf-creg-shape-shifter (list :multi t) nil)
                        (etaf-node 'etaf-creg-shape-shifter
                                   (list :multi nil :bgcolor "#223344") nil))))))
      (ignore rt)
      (should (equal (etaf-test-lines) '("A" "B")))
      ;; Changing multi->nil adds :bgcolor while :render is queued.
      (etaf-set-value multi nil)
      (should (equal (etaf-test-lines) '("SINGLE"))))))

;;;; H11: next-tick FIFO ordering & drain error priority over tick error

(ert-deftest etaf-creg-h11-next-tick-fifo-and-drain-error-priority ()
  "`etaf-next-tick' inside a tick runs FIFO, and drain errors beat tick errors."
  (let (order)
    (etaf-batch
      (etaf-next-tick (lambda ()
                        (push 't1 order)
                        (etaf-next-tick (lambda () (push 't3 order)))))
      (etaf-next-tick (lambda () (push 't2 order))))
    (should (equal (nreverse order) '(t1 t2 t3))))
  ;; Drain error is preserved over a secondary tick error.
  (let* ((r (etaf-ref 0))
         (stop (etaf-watch r (lambda (v _old)
                               (when (= v 1) (error "drain-primary")))))
         (caught nil))
    (unwind-protect
        (progn
          (condition-case err
              (etaf-batch
                (etaf-next-tick (lambda () (error "tick-secondary")))
                (etaf-set-value r 1))
            (error (setq caught (error-message-string err))))
          (should (equal caught "drain-primary")))
      (funcall stop))))

;;;; H12: etaf-start-transition never sticks pending on error

(ert-deftest etaf-creg-h12-start-transition-error-resets-pending ()
  "A failure while starting a transition never leaves pending stuck at t."
  (let* ((tripped nil)
         (stop (etaf-watch-effect
                (lambda ()
                  (when (and (etaf-transition-pending-p) (not tripped))
                    (setq tripped t)
                    (error "pending-watcher-boom"))))))
    (unwind-protect
        (progn
          (should-not (etaf-transition-pending-p))
          (should-error (etaf-start-transition (lambda () nil)))
          (should-not (etaf-transition-pending-p)))
      (funcall stop))))

;;;; H13: Failed higher-priority override re-activates previous override

(ert-deftest etaf-creg-h13-override-failure-reactivates-previous-override ()
  "If a higher-priority override fails to build, the prior override stays active."
  (etaf-test-with-mount
      (rt (etaf-view (box :ref 'card (text "ORIGINAL"))))
    (let* ((tree (etaf-runtime-host-tree rt))
           (card-id (plist-get (car tree) :id)))
      (should (etaf-runtime-set-host-presentation
               rt card-id 'low
               (list :mode 'override :priority 50
                     :view (etaf-view (text "LOW-OVERRIDE")))))
      (should (equal (etaf-test-lines) '("LOW-OVERRIDE")))
      (should-error
       (etaf-runtime-set-host-presentation
        rt card-id 'high
        (list :mode 'override :priority 10
              :view (etaf-view (text (expr (error "high-override-boom")))))))
      ;; Previous lower-priority override must be re-activated, not orphaned.
      (should (equal (etaf-test-lines) '("LOW-OVERRIDE"))))))

;;;; H14: Reactive Theme validation & Theme token cycle detection

(etaf-define-component etaf-creg-theme-host (&key theme-src)
  :setup (progn (etaf-theme-provide theme-src) nil)
  :view (box :color (etaf-theme-token :fg "#111111")
          (text (expr (format "fg=%s" (etaf-theme-value :fg "none"))))))

(ert-deftest etaf-creg-h14-theme-validation-and-cycle-detection ()
  "Invalid reactive Theme values and cyclic tokens signal `etaf-context-error'."
  (let ((theme-ref (etaf-ref '(:fg "#abcdef"))))
    (etaf-test-with-mount
        (rt (etaf-view (etaf-creg-theme-host :theme-src theme-ref)))
      (ignore rt)
      (should (equal (etaf-test-lines) '("fg=#abcdef")))
      (should-error (etaf-set-value theme-ref "not-a-plist")
                    :type 'etaf-context-error)
      (should (equal (etaf-test-lines) '("fg=#abcdef")))
      (should-error (etaf-set-value theme-ref '(bad-key "#000000"))
                    :type 'etaf-context-error)
      (should (equal (etaf-test-lines) '("fg=#abcdef")))))
  ;; Cyclic Theme tokens signal `etaf-context-error' instead of stack overflow.
  (let ((cyclic (list :fg (etaf-theme-token :a)
                      :a (etaf-theme-token :b)
                      :b (etaf-theme-token :a)))
        (buf (generate-new-buffer " *etaf-creg-cyclic-theme*")))
    (unwind-protect
        (should-error
         (etaf-mount buf (etaf-view (etaf-creg-theme-host :theme-src cyclic))
                     '(:viewport-width 400 :viewport-height 20))
         :type 'etaf-context-error)
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;;; H15: Store nil writes to missing nested keys, reset nil, & path validation

(ert-deftest etaf-creg-h15-store-nil-missing-reset-and-path-validation ()
  "Store handles nil writes to missing keys, reset to nil, and invalid paths."
  (let* ((store (etaf-store-create '(:user (:name "Ada"))))
         (user-runs 0)
         (root-sel (etaf-store-select store nil))
         (stop (etaf-watch-effect
                (lambda ()
                  (etaf-store-get store :user)
                  (cl-incf user-runs)))))
    (unwind-protect
        (progn
          (should (= user-runs 1))
          (should (equal (etaf-value root-sel) '(:user (:name "Ada"))))
          ;; Writing nil to missing nested key must write it and notify :user.
          (etaf-store-set store '(:user :note) nil)
          (should (= user-runs 2))
          (should (plist-member (etaf-store-get store :user) :note))
          ;; Repeating nil write on existing nil key is a no-op.
          (etaf-store-set store '(:user :note) nil)
          (should (= user-runs 2))
          ;; Resetting explicitly to nil clears root instead of restoring initial.
          (etaf-store-reset store nil)
          (should (null (etaf-store-snapshot store)))
          (should (null (etaf-value root-sel)))
          ;; Invalid path `(nil)' signals `etaf-store-error'.
          (should-error (etaf-store-set store '(nil) 1) :type 'etaf-store-error)
          (should-error (etaf-store-get store '(nil)) :type 'etaf-store-error))
      (funcall stop))))

;;;; H16: Facade autoloads & variable/function hygiene

(ert-deftest etaf-creg-h16-facade-autoload-hygiene ()
  "Variable has no bogus function autoload and posframe APIs are autoloaded."
  (should (boundp 'etaf-cursor-follows-input-modality))
  (should-not (fboundp 'etaf-cursor-follows-input-modality))
  (should (fboundp 'etaf-posframe-panel-frame))
  (should (fboundp 'etaf-posframe-live-p))
  (should (fboundp 'etaf-posframe-panels))
  (should (fboundp 'etaf-posframe-theme)))

;;;; Medium fixes: scope error order, read-only restore, list-cache, portal, observer

(etaf-define-component etaf-creg-portal-badge (&key label)
  :view (text (expr (format "[%s]" label))))

(ert-deftest etaf-creg-medium-scope-readonly-backoff-portal-observer ()
  "Medium fixes: scope order, read-only restore, backoff, portal, observer."
  ;; 1. Scope stop returns child errors before parent errors in order.
  (let* ((parent (etaf-effect-scope :detached t))
         (child (etaf-scope-run parent (lambda () (etaf-effect-scope)))))
    (etaf-scope-run child
                    (lambda ()
                      (etaf-on-scope-dispose (lambda () (error "child-2")))
                      (etaf-on-scope-dispose (lambda () (error "child-1")))))
    (etaf-scope-run parent
                    (lambda ()
                      (etaf-on-scope-dispose (lambda () (error "parent-1")))))
    (let ((msgs (mapcar #'error-message-string (etaf-scope-stop parent))))
      (should (equal msgs '("child-1" "child-2" "parent-1")))))
  ;; 2. Mount/unmount restores original `buffer-read-only'.
  (let ((buf (generate-new-buffer " *etaf-creg-ro*")))
    (unwind-protect
        (progn
          (with-current-buffer buf (should-not buffer-read-only))
          (etaf-mount buf (etaf-view (text "ro-test"))
                      '(:viewport-width 400 :viewport-height 20))
          (with-current-buffer buf (should buffer-read-only))
          (etaf-unmount (etaf-runtime-for-buffer buf))
          (with-current-buffer buf (should-not buffer-read-only)))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 3. List cache backoff clamps exponent cleanly for huge failure counts.
  (let ((cache (etaf-list-cache-create :interval 10 :max-backoff 100)))
    (dotimes (_ 2000)
      (etaf-list-cache-note-failure cache))
    (should (numberp (etaf-list-cache-retry-at cache)))
    (should (<= (- (etaf-list-cache-retry-at cache) (float-time)) 101)))
  ;; 4. Header-line portal extracts text from `when' and stateless Components.
  (let ((show (etaf-ref t)))
    (etaf-test-with-mount
        (rt (etaf-view
              (column
                (text "body")
                (etaf-portal
                 :target 'header-line :open t
                 (row
                   (when (etaf-value show) (text "ON "))
                   (etaf-creg-portal-badge :label "HDR"))))))
      (ignore rt)
      (should (equal header-line-format "ON [HDR]"))))
  ;; 5. Observer safely copies cyclic stage metadata without stack overflow.
  (let* ((seen nil)
         (cyclic (list 'a 'b)))
    (setcdr (cdr cyclic) cyclic)
    (etaf-test-with-mount
        (rt (etaf-view (text "obs"))
            (list :viewport-width 400 :viewport-height 20
                  :observer (lambda (report) (push report seen))))
      (etaf-performance-call-operation
       rt 'custom "cyclic-test"
       (lambda ()
         (etaf-observer-with-stage ('custom 'step :cycle cyclic)
           'done)))
      (let ((stage (cl-find 'step seen :key (lambda (r) (plist-get r :stage)))))
        (should stage)
        (let ((copied (plist-get stage :cycle)))
          (should (consp copied))
          (should-not (eq copied cyclic))
          (should (eq (cddr copied) copied))))))
  ;; 6. One-shot `etaf-scoped-timer' runs and cleans up cleanly without errors.
  (let* ((scope (etaf-effect-scope :detached t))
         (fired nil))
    (etaf-scope-run scope
                    (lambda ()
                      (etaf-scoped-timer 0 nil (lambda () (setq fired t)))))
    (let ((deadline (+ (float-time) 1.0)))
      (while (and (not fired) (< (float-time) deadline))
        (accept-process-output nil 0.01)))
    (should fired)
    (should (null (etaf-scope-stop scope))))
  ;; 7. Renderer `:unmount' is still called when buffer is already killed.
  (let* ((unmounted nil)
         (drv-name 'etaf-creg-unmount-drv)
         (buf (generate-new-buffer " *etaf-creg-kill-drv*")))
    (unwind-protect
        (progn
          (etaf-register-renderer
           drv-name
           (list :available-p (lambda (_b) t)
                 :init (lambda (_rt _b) (list :pt t))
                 :unmount (lambda (_rt _b) (setq unmounted t))))
          (etaf-mount buf (etaf-view (text "gpu-kill"))
                      (list :viewport-width 400 :viewport-height 20 :renderer drv-name))
          (kill-buffer buf)
          (should unmounted))
      (etaf-register-renderer drv-name nil)
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 8. `etaf-selector' sweeps dead tracked cells across many reads without writes.
  (let* ((active (etaf-ref 0))
         (sel (etaf-selector active)))
    (dotimes (i 400)
      (let ((stop (etaf-watch-effect (lambda () (funcall sel i)))))
        (funcall stop)))
    (should (funcall sel 0))
    (should-not (funcall sel 399))))

;;;; Medium M6: Captured slot duplicate key check & override + companion-inside

(etaf-define-component etaf-creg-slot-forwarder ()
  :render (etaf-node 'column nil (etaf-current-slot 'default)))

(ert-deftest etaf-creg-medium-slot-duplicate-key-and-pres-companion-inside ()
  "Captured slot duplicates reject repeated `:key' and override pins companions."
  (should-error
   (etaf-render
    (etaf-view
     (etaf-creg-slot-forwarder
       (text :key 'dup "first")
       (text :key 'dup "second"))))
   :type 'etaf-renderer-error)
  ;; Dynamic update inside an override keeps `companion-inside' pinned at tail.
  (let ((items (etaf-ref '("r1" "r2"))))
    (etaf-test-with-mount
        (rt (etaf-view (box :ref 'host-box (text "orig"))))
      (let* ((tree (etaf-runtime-host-tree rt))
             (bid (plist-get (car tree) :id)))
        (should (etaf-runtime-set-host-presentation
                 rt bid 'comp
                 (list :mode 'companion-inside
                       :view (etaf-view (text "TAIL-COMPANION")))))
        (should (etaf-runtime-set-host-presentation
                 rt bid 'ov
                 (list :mode 'override
                       :view (etaf-view
                              (fragment
                                (box :for (x (etaf-value items)) :key x
                                  (text (expr x))))))))
        (should (equal (etaf-test-lines) '("r1" "r2" "TAIL-COMPANION")))
        (etaf-set-value items '("r2" "r3" "r1"))
        (should (equal (etaf-test-lines) '("r2" "r3" "r1" "TAIL-COMPANION")))))))

(provide 'etaf-core-regression-tests)
;;; etaf-core-regression-tests.el ends here
