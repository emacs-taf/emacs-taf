;;; ebox-paint-target-tests.el --- Exclusive paint-target and pixel pointer tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'ebox)

(ert-deftest ebox-paint-target-exclusive-mode-and-pixel-pointer ()
  "Exclusive `:paint-target' skips buffer writes and supports pixel pointer API."
  (let* ((flushes 0)
         (unmounted nil)
         (measured nil)
         (clicked 0)
         (hovered nil)
         (buf (generate-new-buffer " *ebox-pt-test*")))
    (unwind-protect
        (let* ((btn (ebox-node-create
                     'box
                     (list :id "btn" :pointer 'hand :tab-index 0
                           :background-color "#1e293b"
                           :opacity 0.9
                           :box-shadow '(:x 0 :y 4 :blur 10 :color "#00000055")
                           :transform '(:tx 1 :ty -1 :scale 1.0)
                           :background-gradient '(:angle 135 :from "#0ea5e9" :to "#1e3a8a")
                           :hover-style '(:background-color "#ffffff" :transform (:ty -2))
                           :hover (lambda (on) (push on hovered))
                           :keymap (ebox-keymap-create
                                    :activate (lambda () (cl-incf clicked))))
                     (list (ebox-text-create "Click Me"))))
               (rows (cl-loop for i from 1 to 10
                              collect (ebox-node-create
                                       'box nil
                                       (list (ebox-text-create (format "Row %d" i))))))
               (scroller (ebox-node-create
                          'column '(:height (lh 4) :overflow scroll)
                          rows))
               (root (ebox-node-create 'column '(:width (px 200)) (list btn scroller))))
          (ebox-mount
           buf root
           :width 200 :height 20
           :paint-target
           (list :mode 'exclusive
                 :metric-tag 'test-pt
                 :measure-fn (lambda (s _face)
                               (setq measured t)
                               (* (length s) 8))
                 :on-flush (lambda (_b _r _rep) (cl-incf flushes))
                 :on-unmount (lambda (_b) (setq unmounted t))))
          (with-current-buffer buf
            ;; Exclusive mode writes 0 bytes to the Emacs buffer.
            (should (= (buffer-size) 0))
            (should measured)
            (should (= flushes 1))
            ;; Public paint snapshot exposes scene-only properties & laid-out items.
            (let ((binfo (ebox-paint-node-info btn buf)))
              (should binfo)
              (should (integerp (plist-get binfo :id)))
              (should (= (plist-get binfo :opacity) 0.9))
              (should (plist-get binfo :box-shadow))
              (should (plist-get binfo :transform))
              (should (plist-get binfo :background-gradient)))
            ;; Pixel hit-test, hover, cursor, and click activation work without buffer text.
            (let* ((geo (ebox-node-geometry btn))
                   (lh (plist-get (ebox-display-metrics buf) :line-height))
                   (bx (+ (plist-get geo :x) 4))
                   (by (* (plist-get geo :y) lh))
                   (hit (ebox-node-at-pixel buf bx by)))
              (should (eq hit btn))
              (should (eq (ebox-pointer-set-hover buf hit) 'hand))
              (should (equal hovered '(t)))
              (should (plist-get (ebox-paint-node-info btn buf) :hovered))
              (should (equal (plist-get (ebox-paint-node-info btn buf) :bg) "#ffffff"))
              (should (eq (ebox-pointer-activate buf bx by) btn))
              (should (= clicked 1))
              (should (null (ebox-pointer-set-hover buf nil)))
              (should (equal hovered '(nil t))))
            ;; Pixel wheel scrolls inner scrollable container cleanly.
            (let* ((sgeo (ebox-node-geometry scroller))
                   (lh (plist-get (ebox-display-metrics buf) :line-height))
                   (sx (+ (plist-get sgeo :x) 4))
                   (sy (* (+ (plist-get sgeo :y) 1) lh)))
              (should (= (ebox-pointer-wheel buf sx sy 2) 2))
              (should (= (ebox-node-scroll-offset scroller) 2))
              (should (= (buffer-size) 0))))
          (ebox-unmount-buffer buf)
          (should unmounted))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest ebox-paint-target-metric-tag-survives-gc ()
  "B-15: tagged width tables survive GC instead of thrashing `:measure-fn'."
  (let* ((calls 0)
         (buf (generate-new-buffer " *ebox-b15-gc*")))
    (unwind-protect
        (let* ((txt (ebox-text-create "ABCD"))
               (root (ebox-node-create 'box '(:width (px 200)) (list txt))))
          (ebox-mount
           buf root
           :width 200 :height 8
           :paint-target
           (list :mode 'exclusive
                 :metric-tag (list 'gpu-tag 14)
                 :measure-fn (lambda (s _face)
                               (cl-incf calls)
                               (* (length s) 8))
                 :on-flush #'ignore))
          (should (> calls 0))
          (let ((after-first calls))
            (garbage-collect)
            (garbage-collect)
            ;; Reordering already-measured ASCII glyphs must hit the retained
            ;; width table rather than invoking `:measure-fn' again.
            (ebox-node-set-text txt "DCBA")
            (ebox-flush)
            (should (= calls after-first))))
      (when (buffer-live-p buf)
        (ebox-unmount-buffer buf)
        (kill-buffer buf)))))

(ert-deftest ebox-dynamic-rgb-faces-and-defcustom-options ()
  "B-15: dynamic RGB faces render cleanly and public options are `defcustom's."
  (let* ((items (cl-loop for i from 1 to 1200
                         collect
                         (ebox-node-create
                          'box
                          (list :width '(px 24)
                                :color (format "#%06x" i)
                                :background-color (format "#%06x" (+ i 4096)))
                          (list (ebox-text-create "a\u0301")))))
         (root (ebox-node-create 'column '(:width (px 24)) items))
         (out (ebox-render root)))
    (should (stringp out))
    (should (> (length out) 1200)))
  (dolist (opt '(ebox-drag-edge-band
                 ebox-drag-edge-interval
                 ebox-viewport-settle-delay
                 ebox-viewport-width
                 ebox-viewport-height
                 ebox-input-edit-commands
                 ebox-allow-text-selection
                 ebox-image-kitty-protocol
                 ebox-scroll-step
                 ebox-swipe-distance
                 ebox-swipe-quiet
                 ebox-image-converters
                 ebox-optimal-line-break-function))
    (should (custom-variable-p opt))
    (should-not (string-suffix-p "-mode" (symbol-name opt)))))

(provide 'ebox-paint-target-tests)
;;; ebox-paint-target-tests.el ends here
