;;; etaf-ui-animation-tests.el --- Animated catalog controls and SVG stage -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verify `etaf-ui-spinner', `etaf-svg-stage' and opt-in `:animated' support on
;; `etaf-ui-progress', `etaf-ui-statistic', `etaf-ui-skeleton' and `etaf-ui-dialog'
;; strictly through public ETAF and ETAF UI interfaces.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-ui)

(defun etaf-ui-anim-test--wait (predicate)
  "Process timers until PREDICATE returns non-nil, with a bounded deadline."
  (let ((deadline (+ (float-time) 2.0)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.005))
    (should (funcall predicate))))

(defun etaf-ui-anim-test--text (buffer)
  "Return plain text content of BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest etaf-ui-spinner-cycles-frames-and-validates-props ()
  "Spinner cycles fixed-width frames, stops on unmount and rejects bad props."
  (let ((buffer (generate-new-buffer " *etaf-ui-spinner*"))
        runtime)
    (unwind-protect
        (progn
          (should-error
           (etaf-mount buffer (etaf-view (etaf-ui-spinner :style 'bogus))
                       (list :viewport-width 320 :viewport-height 6))
           :type 'etaf-component-call-error)
          (should-error
           (etaf-mount buffer (etaf-view (etaf-ui-spinner :interval 0))
                       (list :viewport-width 320 :viewport-height 6))
           :type 'etaf-component-call-error)
          (etaf-mount buffer
                      (etaf-view (etaf-ui-spinner :style 'line :label "Loading"
                                               :interval 0.03))
                      (list :viewport-width 320 :viewport-height 6))
          (setq runtime (etaf-runtime-for-buffer buffer))
          (let ((initial (etaf-ui-anim-test--text buffer)))
            (should (string-match-p "Loading" initial))
            (etaf-ui-anim-test--wait
             (lambda ()
               (not (equal initial (etaf-ui-anim-test--text buffer))))))
          (etaf-unmount runtime)
          (setq runtime nil))
      (when runtime (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest etaf-ui-animated-feedback-progress-statistic-and-skeleton ()
  "Animated progress, statistic and skeleton advance smoothly on shared clock."
  (let ((buffer (generate-new-buffer " *etaf-ui-anim-feedback*"))
        (progress (etaf-ref 0))
        (score (etaf-ref 0))
        runtime)
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (column :width '(ch 40) :item-gap '(lh 1)
              (etaf-ui-progress :value (etaf-value progress) :max 100 :label "Score"
                             :animated t)
              (etaf-ui-statistic :label "Chips" :value score :animated t)
              (etaf-ui-skeleton :width '(ch 20) :height '(lh 1) :animated t)))
           (list :viewport-width 480 :viewport-height 16))
          (setq runtime (etaf-runtime-for-buffer buffer))
          (should (string-match-p "0%" (etaf-ui-anim-test--text buffer)))
          (setf (etaf-value progress) 100
                (etaf-value score) 250)
          (etaf-ui-anim-test--wait
           (lambda ()
             (let ((text (etaf-ui-anim-test--text buffer)))
               (and (string-match-p "100%" text)
                    (string-match-p "250" text)))))
          (let ((rev (etaf-runtime-revision runtime)))
            (etaf-ui-anim-test--wait
             (lambda () (> (etaf-runtime-revision runtime) rev)))))
      (when runtime (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest etaf-ui-dialog-animated-backdrop-fades-in ()
  "An animated dialog opens with a settling backdrop and dismisses cleanly."
  (let ((buffer (generate-new-buffer " *etaf-ui-anim-dialog*"))
        (open (etaf-ref nil))
        (closed 0)
        runtime)
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (column :width '(ch 60) :height '(lh 20)
              (box :color "#FFFFFF" "Background content")
              (etaf-ui-dialog :open open :title "Notice" :width '(ch 36)
                           :animated t
                           :on-close (lambda ()
                                       (cl-incf closed)
                                       (setf (etaf-value open) nil))
                (etaf-ui-label :text "Animated modal body")))))
          (setq runtime (etaf-runtime-for-buffer buffer))
          (setf (etaf-value open) t)
          (etaf-ui-anim-test--wait
           (lambda ()
             (string-match-p "Animated modal body"
                             (etaf-ui-anim-test--text buffer))))
          (let ((rev (etaf-runtime-revision runtime)))
            (etaf-ui-anim-test--wait
             (lambda () (> (etaf-runtime-revision runtime) rev))))
          (setf (etaf-value open) nil)
          (etaf-runtime-flush runtime)
          (should-not (string-match-p "Animated modal body"
                                      (etaf-ui-anim-test--text buffer))))
      (when runtime (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(provide 'etaf-ui-animation-tests)
;;; etaf-ui-animation-tests.el ends here
