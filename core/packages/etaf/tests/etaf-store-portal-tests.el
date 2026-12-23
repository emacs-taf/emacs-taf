;;; etaf-store-portal-tests.el --- Tests for Transition, Portal and Microkernel Ports -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(ert-deftest etaf-microkernel-extension-table-port ()
  "Runtime extension table stores, reads, removes and cleans up per-runtime slots."
  (etaf-test-with-mount (runtime (etaf-view (box (text "Ext Port"))))
    (should-not (etaf-runtime-ext-get runtime 'demo-ext))
    (should (equal (etaf-runtime-ext-put runtime 'demo-ext '(:count 1))
                   '(:count 1)))
    (should (equal (etaf-runtime-ext-get runtime 'demo-ext) '(:count 1)))
    (etaf-runtime-ext-rem runtime 'demo-ext)
    (should-not (etaf-runtime-ext-get runtime 'demo-ext))
    (etaf-runtime-ext-put runtime 'persist-until-unmount 'alive)
    (etaf-unmount runtime)
    (should-not (etaf-runtime-ext-get runtime 'persist-until-unmount))))

(ert-deftest etaf-microkernel-renderer-registration-port ()
  "Registered renderers receive :init, :commit, :flush and :unmount lifecycle callbacks."
  (let ((events nil)
        (prev (etaf-renderer 'test-mock)))
    (unwind-protect
        (progn
          (etaf-register-renderer
           'test-mock
           (list :available-p (lambda (&optional _buf) t)
                 :init (lambda (_rt _buf)
                         (push 'init events)
                         (list :mode 'exclusive
                               :metric-tag 'test-mock
                               :on-flush #'ignore
                               :on-unmount #'ignore))
                 :commit (lambda (_rt) (push 'commit events))
                 :flush (lambda (_rt) (push 'flush events))
                 :unmount (lambda (_rt _buf) (push 'unmount events))))
          (should (plist-get (etaf-renderer 'test-mock) :init))
          (let ((label (etaf-ref "v1")))
            (etaf-test-with-mount
                (runtime (lambda () (etaf-view (text (expr (etaf-value label)))))
                         (list :viewport-width 400 :viewport-height 16
                               :renderer 'test-mock))
              (should (memq 'init events))
              (should (memq 'commit events))
              (etaf-runtime-flush runtime)
              (should (memq 'flush events))
              (let ((before (length events)))
                (etaf-set-value label "v2")
                (should (> (length events) before)))
              (etaf-unmount runtime)
              (should (eq (car events) 'unmount)))))
      (etaf-register-renderer 'test-mock prev))))

(ert-deftest etaf-microkernel-header-line-arbiter-priority-and-restore ()
  "Header-line arbiter picks highest priority owner and restores original format."
  (let ((buf (generate-new-buffer " *etaf-hl-arbiter*")))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local header-line-format "Original Header"))
          (etaf-mount buf (etaf-view (box (text "Body")))
                      '(:viewport-width 400 :viewport-height 12))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (should (equal header-line-format "Original Header"))
              (etaf-runtime-set-header-line rt 'sticky 10 "Sticky 10")
              (should (equal header-line-format "Sticky 10"))
              (etaf-runtime-set-header-line rt 'portal 50 "Portal 50")
              (should (equal header-line-format "Portal 50"))
              (etaf-runtime-set-header-line rt 'pip 90 "PiP 90")
              (should (equal header-line-format "PiP 90"))
              ;; Lower-priority update does not preempt PiP 90.
              (etaf-runtime-set-header-line rt 'sticky 10 "Sticky Updated")
              (should (equal header-line-format "PiP 90"))
              ;; Clearing PiP falls back to Portal 50.
              (etaf-runtime-clear-header-line rt 'pip)
              (should (equal header-line-format "Portal 50"))
              ;; Clearing Portal falls back to Sticky Updated.
              (etaf-runtime-clear-header-line rt 'portal)
              (should (equal header-line-format "Sticky Updated"))
              ;; Clearing Sticky restores original pre-mount header-line-format.
              (etaf-runtime-clear-header-line rt 'sticky)
              (should (equal header-line-format "Original Header"))
              ;; Active entries also restore cleanly on unmount.
              (etaf-runtime-set-header-line rt 'pip 90 "PiP Active")
              (should (equal header-line-format "PiP Active"))
              (etaf-unmount rt)
              (should (equal header-line-format "Original Header")))))
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf)))))

(ert-deftest etaf-start-transition-defers-updates-and-tracks-pending ()
  "Deferred transitions track pending state and settle cleanly on the next turn."
  (let* ((value (etaf-ref 'initial))
         (pending (etaf-ref nil))
         (completed nil)
         (cancel-called nil))
    (etaf-start-transition
     (lambda () (etaf-set-value value 'settled))
     :pending pending
     :on-complete (lambda () (setq completed t)))
    (should (etaf-value pending))
    (should (etaf-transition-pending-p))
    (should (eq (etaf-value value) 'initial))
    (accept-process-output nil 0.02)
    (should (eq (etaf-value value) 'settled))
    (should-not (etaf-value pending))
    (should-not (etaf-transition-pending-p))
    (should completed)
    ;; Cancellation prevents execution and clears pending immediately.
    (let ((cancel (etaf-start-transition
                   (lambda () (setq cancel-called t))
                   :pending pending)))
      (should (etaf-value pending))
      (funcall cancel)
      (should-not (etaf-value pending))
      (accept-process-output nil 0.02)
      (should-not cancel-called))))

(ert-deftest etaf-portal-in-buffer-header-line-and-host-registry ()
  "Portal mounts into root overlay, projects header-line, and supports custom hosts."
  (let ((open-ov (etaf-ref t))
        (open-hl (etaf-ref t))
        (hl-text (etaf-ref "Portal Header 1"))
        (custom-opened nil)
        (custom-closed nil))
    ;; 1. Host registry roundtrip
    (unwind-protect
        (progn
          (etaf-portal-register-host
           'test-target
           (lambda (spec)
             (setq custom-opened (plist-get spec :title))
             (list :close (lambda () (setq custom-closed t)))))
          (should (functionp (etaf-portal-host 'test-target))))
      (etaf-portal-register-host 'test-target nil)
      (should-not (etaf-portal-host 'test-target)))
    (ignore custom-opened custom-closed)
    ;; 2. In-buffer overlay portal escapes parent container, preserves underlying
    ;;    canvas outside its bounds, and cleans up on close.
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column :width '(ch 40) :height '(lh 5)
            (box :height '(lh 1) (text "base-row-0"))
            (box :height '(lh 1) (text "base-row-1"))
            (etaf-portal :target 'in-buffer :open open-ov :name 'test-ov
              (box :position 'absolute :top '(lh 3) :left '(ch 0) :height '(lh 1)
                (text "portal-overlay-body")))
            (etaf-portal :target 'header-line :open open-hl
                         :header-format (lambda () (etaf-value hl-text))))))
      (should (etaf-runtime-overlay-active-p runtime))
      (should (cl-some (lambda (l) (string-match-p "base-row-0" l))
                       (etaf-test-lines)))
      (should (cl-some (lambda (l) (string-match-p "portal-overlay-body" l))
                       (etaf-test-lines)))
      (should (equal header-line-format "Portal Header 1"))
      (etaf-set-value hl-text "Portal Header 2")
      (should (equal header-line-format "Portal Header 2"))
      (etaf-set-value open-ov nil)
      (etaf-set-value open-hl nil)
      (should-not (etaf-runtime-overlay-active-p runtime))
      (should-not header-line-format))
    ;; 3. In-buffer modal backdrop / modal focus-scope overlays also report active.
    (let ((modal-open (etaf-ref nil)))
      (etaf-test-with-mount
          (runtime
           (etaf-view
            (column :width '(ch 40) :height '(lh 6)
              (box :height '(lh 1) (text "video-base"))
              (when (etaf-value modal-open)
                (box :ref 'test-scrim :position 'absolute :layer 'root
                     :left '(px 0) :top '(lh 0) :width '(% 100) :height '(% 100)
                     :backdrop-filter '(brightness 0.55)
                     :focus-scope 'modal)))))
        (should-not (etaf-runtime-overlay-active-p runtime))
        (etaf-set-value modal-open t)
        (should (etaf-runtime-overlay-active-p runtime))
        (etaf-set-value modal-open nil)
        (should-not (etaf-runtime-overlay-active-p runtime))))))

(provide 'etaf-store-portal-tests)
;;; etaf-store-portal-tests.el ends here
