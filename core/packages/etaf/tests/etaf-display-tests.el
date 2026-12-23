;;; -*- lexical-binding: t; -*-
;;; etaf-display-tests.el --- Reactive display metrics through public interfaces
(require 'etaf-test-support)

(etaf-define-component etaf-test-display-view ()
  :bindings ((count (etaf-ref 0)))
  :view
  (column
    (text :ref 'metrics (expr (format "%d/%d" (plist-get (etaf-display-metrics) :char-width)
                                      (plist-get (etaf-display-metrics) :line-height))))
    (box :ref 'advance :role 'button :tab-index 0
         :on-press (lambda () (cl-incf (etaf-value count)))
      (text (expr (number-to-string (etaf-value count)))))))

(ert-deftest etaf-display-metrics-update-fixed-viewport-with-retained-state ()
  "Display readers refresh after zoom without replacing Component state."
  (etaf-test-with-mount (runtime (etaf-view (etaf-test-display-view)))
    (etaf-focus runtime 'advance)
    (etaf-activate runtime)
    (dolist (scale '(2 -2 0))
      (text-scale-set scale)
      (sleep-for 0.3)
      (let* ((metrics (etaf-display-metrics runtime))
             (expected (format "%d/%d" (plist-get metrics :char-width)
                               (plist-get metrics :line-height)))
             (text (etaf-test-text))
             (viewport (etaf-runtime-viewport runtime)))
        (should (string-match-p (regexp-quote expected) text))
        (should (string-match-p "\n1\\'" text))
        (should (equal viewport '(800 . 40)))
        (setf (plist-get metrics :char-width) 999999)
        (should (< (plist-get (etaf-display-metrics runtime) :char-width) 999999))))))

(ert-deftest etaf-display-metrics-require-a-mounted-runtime ()
  "A display read outside a mounted Runtime signals the documented error."
  (with-temp-buffer
    (should-error (etaf-display-metrics) :type 'etaf-runtime-error)))

(ert-deftest etaf-display-capabilities-classifies-all-four-tiers ()
  "Display capability query distinguishes tty, kitty, graphic and gpu tiers."
  ;; Batch default is T0 tty.
  (let ((tty (etaf-display-capabilities)))
    (should (eq (plist-get tty :tier) 'tty))
    (should-not (plist-get tty :graphic))
    (should-not (plist-get tty :gpu))
    (should-not (plist-get tty :kitty))
    (should-not (plist-get tty :pixels))
    (should-not (plist-get tty :pixel-stream))
    (should-not (plist-get tty :child-frame))
    (should (> (plist-get tty :cell-width) 0))
    (should (> (plist-get tty :cell-height) 0)))
  ;; T1 Kitty pixel terminal (non-graphic frame with Kitty capability plist).
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) nil))
            ((symbol-function 'ebox-image-kitty-available-p)
             (lambda (&optional _f) '(:cell-width 9 :cell-height 18 :local t))))
    (let ((kitty (etaf-display-capabilities)))
      (should (eq (plist-get kitty :tier) 'kitty))
      (should-not (plist-get kitty :graphic))
      (should-not (plist-get kitty :gpu))
      (should (plist-get kitty :kitty))
      (should (plist-get kitty :pixels))
      (should (plist-get kitty :pixel-stream))
      (should-not (plist-get kitty :svg))
      (should-not (plist-get kitty :child-frame))
      (should (= (plist-get kitty :cell-width) 9))
      (should (= (plist-get kitty :cell-height) 18))
      (should (= (plist-get kitty :density) 2))
      (should (plist-get kitty :local))))
  ;; T2 graphic frame without GPU, and T3 GPU frame via renderer registration port.
  (let ((prev-gpu (etaf-renderer 'gpu)))
    (unwind-protect
        (progn
          (etaf-register-renderer 'gpu (list :available-p (lambda (&optional _b) nil)))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                    ((symbol-function 'egfx-available-p) (lambda (&rest _) nil)))
            (let ((gfx (etaf-display-capabilities)))
              (should (eq (plist-get gfx :tier) 'graphic))
              (should (plist-get gfx :graphic))
              (should-not (plist-get gfx :gpu))
              (should-not (plist-get gfx :kitty))
              (should (plist-get gfx :pixels))
              (should (plist-get gfx :child-frame))))
          (etaf-register-renderer 'gpu (list :available-p (lambda (&optional _b) t)))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                    ((symbol-function 'egfx-available-p) (lambda (&rest _) t)))
            (let ((gpu (etaf-display-capabilities)))
              (should (eq (plist-get gpu :tier) 'gpu))
              (should (plist-get gpu :graphic))
              (should (plist-get gpu :gpu))
              (should (plist-get gpu :pixels))
              (should (plist-get gpu :pixel-stream)))))
      (etaf-register-renderer 'gpu prev-gpu)))
  ;; Kitty stream wrappers degrade cleanly in batch.
  (should-not (etaf-image-kitty-stream-create 4 2))
  (should-error (etaf-image-kitty-stream-grid 'invalid))
  (should-error (etaf-image-kitty-stream-present 'invalid "x" 1 1))
  (should-error (etaf-image-kitty-stream-destroy 'invalid)))

(provide 'etaf-display-tests)
;;; etaf-display-tests.el ends here
