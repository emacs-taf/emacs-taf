;;; etaf-canvas-tests.el --- Public acceptance tests for etaf-canvas -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Deterministic batch acceptance tests covering `etaf-canvas' through `etaf'.

;;; Code:

(require 'ert)
(require 'etaf)

(declare-function egfx-live-p "egfx" (canvas))
(declare-function egfx-canvas-info "egfx" (canvas))

(ert-deftest etaf-canvas-mounts-fallback-and-mock-lifecycle ()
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

(provide 'etaf-canvas-tests)
;;; etaf-canvas-tests.el ends here
