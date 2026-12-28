;;; etaf-wave2-tests.el --- Public API tests for lazy loading, scoped lifecycle & surface geometry -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-contract ERT tests for 3-tier lazy loading, `etaf-scoped-timer',
;; `etaf-scoped-hook', `etaf-process-run' scope binding, `:memory:' SQLite
;; scope disposal, `etaf-host-ref-live-p', `etaf-host-surface-rect', read-only
;; `etaf-prop' cells, and `etaf-define-app-theme' generated helpers.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf)

(defconst etaf-wave2-test--root
  (file-name-directory
   (directory-file-name (file-name-directory (or load-file-name
                                                 buffer-file-name))))
  "Package root directory for isolated subprocess cold-load verification.")

(defvar etaf-wave2-test--hook nil
  "Scratch global hook variable for `etaf-scoped-hook' tests.")

(defvar-local etaf-wave2-test--local-hook nil
  "Scratch buffer-local hook variable for `etaf-scoped-hook' tests.")

(define-error 'etaf-wave2-test-theme-error "Wave 2 test theme error")

(defvar etaf-wave2-test-mode 'dark
  "Scratch mode variable for `etaf-define-app-theme' `:mode-var' test.")

(etaf-define-component etaf-wave2-test-prop-reader (&key (count 0))
  :bindings ((count-prop (etaf-prop :count))
             (doubled (etaf-computed (lambda () (* 2 (etaf-value count-prop))))))
  :setup
  (progn
    (when (< count 0)
      (etaf-set-value count-prop 0))
    nil)
  :view
  (box :ref 'prop-box
    (text (expr (format "val=%d" (etaf-value doubled))))))

(etaf-define-app-theme etaf-wave2-sample 'etaf-wave2-family
  "Custom theme option for `etaf-wave2-sample' tests."
  :group 'etaf
  :title "Wave2 Sample"
  :generate-helpers t
  :prefix 'etaf-wave2-sample
  :error-symbol 'etaf-wave2-test-theme-error
  :mode-var 'etaf-wave2-test-mode
  :family-spec '(:label "Wave2 Sample Family"
                 :light (:bg "#FAF8F5" :fg "#1E2229" :accent "#2563EB")
                 :dark  (:bg "#12151C" :fg "#E5E9F0" :accent "#60A5FA"))
  :derive (lambda (base)
            (list :sample-badge (plist-get base :accent-soft)))
  :token-overrides (lambda (palette)
                     (list :bgcolor (plist-get palette :bg)
                           :color (plist-get palette :fg)
                           :sample-accent (plist-get palette :accent))))

(ert-deftest etaf-wave2-cold-require-is-three-tier-lazy ()
  "Cold `(require \\='etaf)' stays below 40 added features and 100k cons cells."
  (let ((emacs-bin (expand-file-name invocation-name invocation-directory)))
    (with-temp-buffer
      (let* ((expr
              '(progn
                 (require 'cl-lib)
                 (let* ((f0 (length features))
                        (c0 cons-cells-consed)
                        (_ (require 'etaf))
                        (added (- (length features) f0))
                        (consed (- cons-cells-consed c0)))
                   (dolist (lazy '(etaf-db-conn etaf-db-query etaf-gpu-backend
                                   etaf-canvas etaf-svg etaf-tile-grid
                                   etaf-text-grid etaf-drop etaf-animation
                                   etaf-data-controller etaf-store etaf-process
                                   etaf-cli-service etaf-posframe-panel
                                   etaf-inspect etaf-performance
                                   etaf-keys-palette etaf-jump etaf-help
                                   etaf-shell-key-help etaf-dual-theme))
                     (when (featurep lazy)
                       (error "Lazy module %S loaded eagerly" lazy)))
                   (unless (< added 40)
                     (error "Expected < 40 features added, got %d" added))
                   (let ((budget (if (and (locate-library "etaf.elc")
                                          (locate-library "ebox.elc"))
                                     100000
                                   250000)))
                     (unless (< consed budget)
                       (error "Expected < %d cons cells, got %d" budget consed)))
                   ;; Lazy Component auto-loads transparently on first render:
                   (let ((buf (generate-new-buffer " *etaf-lazy-comp*")))
                     (unwind-protect
                         (progn
                           (etaf-mount
                            buf
                            (etaf-view
                              (etaf-text-grid :rows 2 :columns 6
                                              :row-text (lambda (r)
                                                          (format "row-%d" r))))
                            '(:viewport-width 400 :viewport-height 10))
                           (unless (featurep 'etaf-text-grid)
                             (error "Expected etaf-text-grid to auto-load"))
                           (etaf-unmount (etaf-runtime-for-buffer buf)))
                       (when (buffer-live-p buf) (kill-buffer buf))))
                   (princ (format "OK added=%d cons=%d\n" added consed)))))
             (status
              (call-process
               emacs-bin nil (current-buffer) nil "-Q" "--batch"
               "-L" etaf-wave2-test--root
               "-L" (expand-file-name "../ebox" etaf-wave2-test--root)
               "-L" (expand-file-name "../ecss" etaf-wave2-test--root)
               "-L" (expand-file-name "../ekp" etaf-wave2-test--root)
               "--eval" "(setq load-prefer-newer t)"
               "--eval" (prin1-to-string expr))))
        (unless (eql status 0)
          (ert-fail (format "Cold-require subprocess failed (%S):\n%s"
                            status (buffer-string))))
        (should (string-match-p "^OK added=[0-9]+ cons=[0-9]+"
                                (buffer-string)))))))

(ert-deftest etaf-wave2-scoped-timer-and-scoped-hook-lifecycle ()
  "Scoped timers and global/local hooks tear down cleanly on `etaf-scope-stop'."
  (let ((scope (etaf-effect-scope :detached t))
        (buf (generate-new-buffer " *etaf-scoped-hook*"))
        (buf-killed (generate-new-buffer " *etaf-scoped-killed*"))
        (ticks 0)
        (global-Log nil)
        (local-log nil)
        timer)
    (unwind-protect
        (progn
          (setq etaf-wave2-test--hook nil)
          (etaf-scope-run
           scope
           (lambda ()
             (setq timer
                   (etaf-scoped-timer 60 nil (lambda () (cl-incf ticks))))
             (etaf-scoped-hook 'etaf-wave2-test--hook
                               (lambda () (push 'global global-Log)))
             (with-current-buffer buf
               (etaf-scoped-hook 'etaf-wave2-test--local-hook
                                 (lambda () (push 'local local-log))
                                 nil t))
             (etaf-scoped-hook 'etaf-wave2-test--local-hook
                               #'ignore nil buf-killed)))
          (should (memq timer timer-list))
          (run-hooks 'etaf-wave2-test--hook)
          (should (equal global-Log '(global)))
          (with-current-buffer buf
            (run-hooks 'etaf-wave2-test--local-hook))
          (should (equal local-log '(local)))
          ;; Killing a local-hook buffer before scope stop must not error.
          (kill-buffer buf-killed)
          (should (null (etaf-scope-stop scope)))
          (should-not (memq timer timer-list))
          (should (= ticks 0))
          (run-hooks 'etaf-wave2-test--hook)
          (should (equal global-Log '(global)))
          (with-current-buffer buf
            (run-hooks 'etaf-wave2-test--local-hook))
          (should (equal local-log '(local))))
      (when (timerp timer) (cancel-timer timer))
      (setq etaf-wave2-test--hook nil)
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p buf-killed) (kill-buffer buf-killed)))))

(ert-deftest etaf-wave2-process-run-scope-binding-detached-and-input ()
  "Subprocesses cancel on scope stop unless `:detached', and stream `:input'."
  (let ((scope (etaf-effect-scope :detached t))
        (scoped-settled nil)
        (detached-result nil)
        (stdin-result nil)
        scoped-job detached-job stdin-job)
    (unwind-protect
        (progn
          (etaf-scope-run
           scope
           (lambda ()
             (setq scoped-job
                   (etaf-process-run '("sh" "-c" "sleep 10")
                                     :callback (lambda (r)
                                                 (setq scoped-settled r))))
             (setq detached-job
                   (etaf-process-run '("sh" "-c" "printf detached-ok")
                                     :detached t
                                     :callback (lambda (r)
                                                 (setq detached-result r))))))
          (should (etaf-process-live-p scoped-job))
          (etaf-scope-stop scope)
          (should-not (etaf-process-live-p scoped-job))
          (should-not scoped-settled)
          ;; Detached job survives scope disposal and completes normally.
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (null detached-result) (< (float-time) deadline))
              (accept-process-output nil 0.02)))
          (should detached-result)
          (should (eq (plist-get detached-result :status) 'exit))
          (should (equal (plist-get detached-result :output) "detached-ok"))
          ;; `:input' pipes UTF-8 payload to stdin and closes stdin cleanly.
          (setq stdin-job
                (etaf-process-run '("cat")
                                  :input "wave2-stdin-payload"
                                  :callback (lambda (r)
                                              (setq stdin-result r))))
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (null stdin-result) (< (float-time) deadline))
              (accept-process-output nil 0.02)))
          (should stdin-result)
          (should (equal (plist-get stdin-result :output)
                         "wave2-stdin-payload")))
      (when scoped-job (etaf-process-cancel scoped-job))
      (when detached-job (etaf-process-cancel detached-job))
      (when stdin-job (etaf-process-cancel stdin-job)))))

(ert-deftest etaf-wave2-db-memory-scope-disposal-and-kill-hook ()
  "In-memory SQLite handles auto-close on scope disposal and arm exit hook."
  (skip-unless (etaf-db-available-p))
  (let ((scope (etaf-effect-scope :detached t))
        db)
    (unwind-protect
        (progn
          (etaf-scope-run
           scope
           (lambda ()
             (setq db (etaf-db-open :memory:))))
          (should (etaf-db-handle-p db))
          (should (etaf-db-open-p db))
          (should (memq #'etaf-db-close-all kill-emacs-hook))
          (etaf-scope-stop scope)
          (should-not (etaf-db-open-p db)))
      (when (and db (etaf-db-open-p db))
        (etaf-db-close db)))))

(ert-deftest etaf-wave2-host-ref-live-p-and-surface-rect ()
  "Surface predicates and rects handle text mounts, overlays and unmounted refs."
  (should-not (etaf-host-ref-live-p nil 'card))
  (should-not (etaf-host-ref-live-p 'not-a-runtime 'card))
  (should-not (etaf-host-surface-rect nil 'card))
  (let ((buf (generate-new-buffer " *etaf-surface-rect*"))
        (show-ref (etaf-ref t)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (column :ref 'root :width '(ch 40) :height '(lh 10)
               (box :if (etaf-value show-ref)
                    :ref 'card :width '(ch 20) :height '(lh 4)
                 (text "Surface card"))))
           '(:viewport-width 400 :viewport-height 12))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (should (etaf-host-ref-live-p rt 'card))
            (should-not (etaf-host-ref-live-p rt 'missing-ref))
            ;; Undisplayed buffer has no window, so surface rect returns nil.
            (should-not (etaf-host-surface-rect rt 'card))
            (save-window-excursion
              (set-window-buffer (selected-window) buf)
              (let ((rect (etaf-host-surface-rect rt 'card)))
                (should rect)
                (should (eq (plist-get rect :buffer) buf))
                (should (eq (plist-get rect :window) (selected-window)))
                (should (> (plist-get rect :width) 0))
                (should (> (plist-get rect :height) 0))
                (should (= (length (plist-get rect :clip)) 4))
                (should-not (plist-get rect :occluded)))
              ;; Active root overlay marks underlying surface `:occluded t'.
              (etaf-runtime-set-overlay
               rt 'test-modal
               (lambda () (etaf-view (box :ref 'ov (text "Modal")))))
              (should (plist-get (etaf-host-surface-rect rt 'card) :occluded))
              (etaf-runtime-clear-overlay rt 'test-modal)
              (should-not (plist-get (etaf-host-surface-rect rt 'card)
                                     :occluded))
              ;; Conditional removal flips `etaf-host-ref-live-p' to nil.
              (etaf-set-value show-ref nil)
              (etaf-runtime-flush rt)
              (should-not (etaf-host-ref-live-p rt 'card))
              (should-not (etaf-host-surface-rect rt 'card)))
            (etaf-unmount rt)
            (should-not (etaf-host-ref-live-p rt 'root))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-wave2-prop-readonly-ref-and-reactive-updates ()
  "`etaf-prop' tracks updates directly and rejects writes as read-only."
  (let ((buf (generate-new-buffer " *etaf-prop-ro*"))
        (n (etaf-ref 3)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-wave2-test-prop-reader :count (etaf-value n)))
           '(:viewport-width 320 :viewport-height 8))
          (with-current-buffer buf
            (should (string-match-p "val=6" (buffer-string))))
          (etaf-set-value n 9)
          (etaf-runtime-flush (etaf-runtime-for-buffer buf))
          (with-current-buffer buf
            (should (string-match-p "val=18" (buffer-string))))
          ;; Negative `:count' triggers `(etaf-set-value count-prop 0)' in setup:
          (let ((buf2 (generate-new-buffer " *etaf-prop-ro-err*")))
            (unwind-protect
                (should-error
                 (etaf-mount buf2
                             (etaf-view (etaf-wave2-test-prop-reader :count -1))
                             '(:viewport-width 320 :viewport-height 8))
                 :type 'etaf-reactive-error)
              (when (buffer-live-p buf2) (kill-buffer buf2))))
          (etaf-unmount (etaf-runtime-for-buffer buf)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-wave2-define-app-theme-generated-helpers ()
  "`etaf-define-app-theme' registers `:family-spec' and generates 4 helpers."
  (should (assq 'etaf-wave2-family (etaf-theme-families)))
  (let ((light-pal (etaf-wave2-sample-palette 'light))
        (dark-pal (etaf-wave2-sample-palette 'dark)))
    (should (equal (plist-get light-pal :bg) "#FAF8F5"))
    (should (equal (plist-get dark-pal :bg) "#12151C"))
    (should (stringp (plist-get dark-pal :sample-badge))))
  (should (equal (etaf-wave2-sample-color :bg 'light) "#FAF8F5"))
  (let ((etaf-wave2-test-mode 'dark))
    (should (equal (etaf-wave2-sample-color :bg) "#12151C")))
  (should-error (etaf-wave2-sample-color :nonexistent-role 'dark)
                :type 'etaf-wave2-test-theme-error)
  (let ((defaults (etaf-wave2-sample-theme-defaults 'light)))
    (should (equal (plist-get defaults :bgcolor) "#FAF8F5"))
    (should (stringp (plist-get defaults :ui-accent))))
  (let* ((mode-ref (etaf-ref 'light))
         (theme-comp (etaf-wave2-sample-theme mode-ref)))
    (should (etaf-computed-p theme-comp))
    (should (equal (plist-get (etaf-value theme-comp) :bgcolor) "#FAF8F5"))
    (etaf-set-value mode-ref 'dark)
    (should (equal (plist-get (etaf-value theme-comp) :bgcolor) "#12151C"))))

(provide 'etaf-wave2-tests)
;;; etaf-wave2-tests.el ends here
