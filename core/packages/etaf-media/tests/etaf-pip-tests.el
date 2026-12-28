;;; etaf-pip-tests.el --- Public behavior tests for etaf-pip -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'etaf)
(require 'etaf-media)

(etaf-define-component etaf-pip-tests--probe (&key pip-id)
  "Minimal View reading `etaf-pip-bounds' reactively."
  :render
  (let* ((b (etaf-pip-bounds pip-id))
         (cols (or (plist-get b :cols) 0))
         (rows (or (plist-get b :rows) 0))
         (size (or (plist-get b :size) 'none)))
    (etaf-view
     (box :width 'stretch :height '(lh 1)
       (text (expr (format "PIP %s %dx%d" size cols rows)))))))

(ert-deftest etaf-pip-lifecycle-presets-corners-and-reactive-bounds ()
  "`etaf-pip-open' mounts reactively, cycles size/corner and cleans up on close."
  (let ((id 'etaf-pip-test-host)
        (closed 0)
        (sizes nil)
        (corners nil)
        (title "Initial Title"))
    (unwind-protect
        (progn
          (let ((buf (etaf-pip-open
                      id (etaf-view (etaf-pip-tests--probe :pip-id id))
                      :title (lambda () title)
                      :size 'small
                      :corner 'bottom-right
                      :on-close (lambda () (setq closed (1+ closed)))
                      :on-size-change (lambda (s) (push s sizes))
                      :on-corner-change (lambda (c) (push c corners)))))
            (should (buffer-live-p buf))
            (should (eq buf (etaf-pip-buffer id)))
            (should (etaf-pip-active-p id))
            (let ((b0 (etaf-pip-bounds id)))
              (should (eq (plist-get b0 :size) 'small))
              (should (eq (plist-get b0 :corner) 'bottom-right))
              (should (> (plist-get b0 :width-px) 0))
              (should (> (plist-get b0 :rows) 0)))
            (should (eq (etaf-pip-cycle-size id) 'medium))
            (should (eq (plist-get (etaf-pip-bounds id) :size) 'medium))
            (should (eq (etaf-pip-cycle-size id) 'large))
            (should (eq (plist-get (etaf-pip-bounds id) :size) 'large))
            (should (eq (etaf-pip-cycle-corner id) 'bottom-left))
            (should (eq (plist-get (etaf-pip-bounds id) :corner) 'bottom-left))
            (setq title "Updated Title")
            (should (etaf-pip-refresh-chrome id))
            (with-current-buffer buf
              (should (string-match-p "Updated Title"
                                      (or (and (stringp header-line-format)
                                               header-line-format)
                                          ""))))
            (should (etaf-pip-close id))
            (should-not (etaf-pip-active-p id))
            (should (null (etaf-pip-buffer id)))
            (should (null (etaf-pip-bounds id)))
            (should (= closed 1))
            (should (equal (nreverse sizes) '(medium large)))
            (should (equal (nreverse corners) '(bottom-left)))))
      (etaf-pip-close id))))

(ert-deftest etaf-pip-delegates-child-frame-to-portal-host ()
  "`etaf-pip-open' acquires, paints and parks frames via the `pip-frame' Portal host."
  (let* ((id 'etaf-pip-test-portal)
         (prev-host (etaf-portal-host 'pip-frame))
         (received-specs nil)
         (borders nil)
         (parked 0)
         (focused 0)
         (orig-buf (window-buffer (frame-root-window (selected-frame)))))
    (unwind-protect
        (save-window-excursion
          (etaf-portal-register-host
           'pip-frame
           (lambda (spec)
             (push spec received-specs)
             (list :frame (selected-frame)
                   :paint-border (lambda (col) (push col borders))
                   :focus (lambda (_parent) (cl-incf focused))
                   :park (lambda (_parent _restore) (cl-incf parked) t))))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                    ((symbol-function 'set-frame-size) #'ignore)
                    ((symbol-function 'set-frame-position) #'ignore)
                    ((symbol-function 'modify-frame-parameters) #'ignore)
                    ((symbol-function 'set-window-fringes) #'ignore)
                    ((symbol-function 'set-window-scroll-bars) #'ignore))
            (let ((noninteractive nil))
              (let ((buf (etaf-pip-open
                          id (etaf-view (etaf-pip-tests--probe :pip-id id))
                          :title "Portal PiP"
                          :size 'medium)))
                (should (buffer-live-p buf))
                (should (= (length received-specs) 1))
                (should (plist-get (car received-specs) :geometry))
                (should (eq (etaf-pip-frame id) (selected-frame)))
                (should (>= (length borders) 1))
                (should (etaf-pip-close id t))
                (should (= parked 1))
                (should (= focused 1))))))
      (ignore-errors (etaf-pip-close id))
      (when (buffer-live-p orig-buf)
        (ignore-errors (set-window-buffer (frame-root-window (selected-frame)) orig-buf)))
      (etaf-portal-register-host 'pip-frame prev-host))))

(ert-deftest etaf-pip-open-cleans-up-on-mount-failure ()
  "`etaf-pip-open' cleans up its entry and buffer when mounting VIEW signals."
  (let ((id 'etaf-pip-test-mount-fail))
    (unwind-protect
        (progn
          (should-error
           (etaf-pip-open
            id (etaf-view (etaf-media-card :src "x" :kind 'bogus))
            :title "Failing PiP")
           :type 'etaf-component-call-error)
          (should-not (etaf-pip-active-p id))
          (should (null (etaf-pip-buffer id)))
          (should-not (get-buffer (format "*PiP: %s*" id))))
      (etaf-pip-close id))))

(provide 'etaf-pip-tests)
;;; etaf-pip-tests.el ends here
