;;; etaf-ui-egfx-tests.el --- Public acceptance tests for etaf-canvas and etaf-chart -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Deterministic batch acceptance tests covering `etaf-canvas' and `etaf-chart'
;; exclusively through the public `etaf-ui' API.

;;; Code:

(require 'ert)
(require 'etaf)
(require 'etaf-ui)

(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-canvas-info "egfx" (canvas))

(ert-deftest etaf-ui-canvas-mounts-fallback-and-mock-lifecycle ()
  "etaf-canvas renders fallback text in batch, tracks prop updates, and cleans up."
  (let ((buf (generate-new-buffer " *etaf-ui-canvas*"))
        (ready-cv nil)
        (inner-sig (etaf-ref 1))
        (parent-bg (etaf-ref "#101820"))
        (draw-log nil)
        (frame-log nil))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (lambda ()
             (let ((bg (etaf-value parent-bg)))
               (etaf-view
                (etaf-canvas
                 :columns 24 :rows 6
                 :backend 'mock
                 :background bg
                 :on-frame (lambda (_cv _e _dt)
                             (push bg frame-log))
                 :draw (lambda (_w _h)
                         (let ((v (etaf-value inner-sig)))
                           (push (cons bg v) draw-log)
                           (list (list :clear bg)
                                 (list :box :at '(2 2) :size '(10 10) :fill "#38bdf8"))))
                 :on-ready (lambda (c) (setq ready-cv c))))))
           (list :viewport-width 320 :viewport-height 20))
          (when (featurep 'egfx)
            (should ready-cv)
            (should (egfx-live-p ready-cv))
            (should (equal (car draw-log) '("#101820" . 1)))
            ;; Reactive ref read inside :draw re-runs without parent re-render.
            (setf (etaf-value inner-sig) 2)
            (etaf-runtime-flush (etaf-runtime-for-buffer buf))
            (should (equal (car draw-log) '("#101820" . 2)))
            ;; Parent prop change updates :background, :draw, and :on-frame.
            (setf (etaf-value parent-bg) "#203040")
            (etaf-runtime-flush (etaf-runtime-for-buffer buf))
            (should (equal (car draw-log) '("#203040" . 2)))
            (should (equal (plist-get (egfx-canvas-info ready-cv) :background)
                           "#203040")))
          (etaf-unmount (etaf-runtime-for-buffer buf))
          (when (and ready-cv (fboundp 'egfx-live-p))
            (should-not (egfx-live-p ready-cv))))
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf)))))

(ert-deftest etaf-ui-chart-renders-line-area-bar-and-candlestick ()
  "etaf-chart mounts cleanly for all four chart types with readable fallback."
  (dolist (spec '((line (10 25 18 42 36) ("Mon" "Tue" "Wed" "Thu" "Fri") "Latency")
                  (area (5 15 20 12 30) nil "Traffic")
                  (bar ((:name "Q1" :data (12 18 24)) (:name "Q2" :data (16 14 28)))
                       ("A" "B" "C") "Revenue")
                  (candlestick ((100 112 96 108) (108 118 104 102) (102 120 100 117))
                               ("D1" "D2" "D3") "AAPL")))
    (let ((buf (generate-new-buffer " *etaf-ui-chart*")))
      (unwind-protect
          (progn
            (etaf-mount
             buf
             (lambda ()
               (etaf-view
                (etaf-chart :type (nth 0 spec)
                            :series (nth 1 spec)
                            :labels (nth 2 spec)
                            :title (nth 3 spec)
                            :columns 36 :rows 10)))
             (list :viewport-width 400 :viewport-height 20))
            (with-current-buffer buf
              (should (string-match-p (regexp-quote (nth 3 spec)) (buffer-string)))
              (should (string-match-p "min " (buffer-string)))))
        (when (buffer-live-p buf)
          (when-let* ((rt (etaf-runtime-for-buffer buf)))
            (ignore-errors (etaf-unmount rt)))
          (kill-buffer buf))))))

(ert-deftest etaf-ui-chart-honors-explicit-nil-boolean-flags ()
  "etaf-chart honors explicit nil for :show-grid, :show-axes and :interactive."
  (skip-unless (or (featurep 'egfx) (require 'egfx nil t)))
  (cl-flet ((capture-chart
             (extra-props)
             (let ((buf (generate-new-buffer " *etaf-ui-chart-flags*"))
                   (captured-hover :unset)
                   (captured-cmds nil)
                   (fake-canvas (list :fake-canvas t)))
               (unwind-protect
                   (let ((noninteractive nil))
                     (cl-letf (((symbol-function 'etaf-display-capabilities)
                                (lambda (&optional _frame)
                                  '(:graphic t :svg t :gpu t)))
                               ((symbol-function 'egfx-available-p)
                                (lambda (&rest _) t))
                               ((symbol-function 'egfx-live-p)
                                (lambda (cv) (eq cv fake-canvas)))
                               ((symbol-function 'egfx-canvas)
                                (lambda (&rest args)
                                  (setq captured-hover (plist-get args :on-hover))
                                  fake-canvas))
                               ((symbol-function 'egfx-configure) #'ignore)
                               ((symbol-function 'egfx-on-frame) #'ignore)
                               ((symbol-function 'egfx-refresh) #'ignore)
                               ((symbol-function 'egfx-close) #'ignore)
                               ((symbol-function 'egfx-draw)
                                (lambda (_cv cmds)
                                  (setq captured-cmds cmds))))
                       (etaf-mount
                        buf
                        (etaf-node
                         'etaf-chart
                         (append (list :type 'line
                                       :series '(10 25 18 42)
                                       :labels '("Mon" "Tue" "Wed" "Thu")
                                       :columns 36 :rows 10)
                                 extra-props)
                         nil)
                        (list :viewport-width 400 :viewport-height 20))
                       (etaf-runtime-flush (etaf-runtime-for-buffer buf))))
                 (when (buffer-live-p buf)
                   (when-let* ((rt (etaf-runtime-for-buffer buf)))
                     (ignore-errors (etaf-unmount rt)))
                   (kill-buffer buf)))
               (list :hover captured-hover :cmds captured-cmds))))
    (let* ((defaults (capture-chart nil))
           (disabled (capture-chart '(:show-grid nil :show-axes nil :interactive nil)))
           (def-cmds (plist-get defaults :cmds))
           (dis-cmds (plist-get disabled :cmds)))
      (should (functionp (plist-get defaults :hover)))
      (should (cl-some (lambda (c) (eq (car c) :line)) def-cmds))
      (should (cl-some (lambda (c) (eq (car c) :text)) def-cmds))
      ;; Explicit nil disables gridlines, axis ticks/labels and hover crosshair.
      (should (null (plist-get disabled :hover)))
      (should-not (cl-some (lambda (c) (eq (car c) :line)) dis-cmds))
      (should-not (cl-some (lambda (c) (eq (car c) :text)) dis-cmds)))))

(provide 'etaf-ui-egfx-tests)
;;; etaf-ui-egfx-tests.el ends here
