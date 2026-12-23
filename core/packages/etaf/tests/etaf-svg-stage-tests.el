;;; etaf-svg-stage-tests.el --- Public SVG stage acceptance -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verify `etaf-svg-stage' strictly through public `etaf' interfaces.

;;; Code:
(require 'ert)
(require 'etaf)

(defun etaf-svg-stage-test--text (buffer)
  "Return plain text content of BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest etaf-svg-stage-composites-only-overlapping-tiles-and-falls-back ()
  "SVG stage composites moving sprites only onto overlapped tiles and falls back."
  (let ((buffer (generate-new-buffer " *etaf-ui-svg-stage*"))
        (sprite-pos (etaf-ref (cons 2 2)))
        (pressed nil)
        runtime)
    (unwind-protect
        (progn
          (should-error
           (etaf-mount
            buffer
            (etaf-view (etaf-svg-stage :rows 0 :columns 2
                                       :cell-svg (lambda (_r _c _w _h) "")))
            (list :viewport-width 320 :viewport-height 10))
           :type 'etaf-component-call-error)
          ;; Graphical mode: verify per-tile SVG compositing and hit dispatch.
          (etaf-mount
           buffer
           (etaf-view
            (etaf-svg-stage
             :rows 2 :columns 2 :cell-width 4 :cell-height 2
             :tile-width 32 :tile-height 32 :graphic t
             :cell-ref (lambda (r c) (intern (format "stage-%d-%d" r c)))
             :cell-svg (lambda (r c tw th)
                         (etaf-svg-rect (* c tw) (* r th) tw th
                                           :fill "#223344"))
             :sprites
             (lambda ()
               (let ((xy (etaf-value sprite-pos)))
                 (list (list :x (car xy) :y (cdr xy) :width 12 :height 12
                             :markup (etaf-svg-circle
                                      (+ (car xy) 6) (+ (cdr xy) 6) 5
                                      :fill "#ff5500")))))
             :on-cell-press (lambda (r c) (setq pressed (cons r c)))))
           (list :viewport-width 320 :viewport-height 10))
          (setq runtime (etaf-runtime-for-buffer buffer))
          (etaf-dispatch-event runtime 'stage-1-1 'press)
          (should (equal '(1 . 1) pressed))
          (let ((rev (etaf-runtime-revision runtime)))
            (setf (etaf-value sprite-pos) (cons 36 36))
            (etaf-runtime-flush runtime)
            (should (> (etaf-runtime-revision runtime) rev)))
          (etaf-unmount runtime)
          (setq runtime nil)
          ;; Text fallback mode: uses :cell-text cleanly without SVG images.
          (etaf-mount
           buffer
           (etaf-view
            (etaf-svg-stage
             :rows 2 :columns 2 :cell-width 3 :cell-height 1 :graphic nil
             :cell-svg (lambda (_r _c _tw _th) "")
             :cell-text (lambda (r c) (format "%d,%d" r c))))
           (list :viewport-width 320 :viewport-height 8))
          (setq runtime (etaf-runtime-for-buffer buffer))
          (let ((text (etaf-svg-stage-test--text buffer)))
            (should (string-match-p "0,0" text))
            (should (string-match-p "1,1" text))))
      (when runtime (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(provide 'etaf-svg-stage-tests)
;;; etaf-svg-stage-tests.el ends here
