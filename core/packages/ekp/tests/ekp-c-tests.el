;;; ekp-c-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported package inputs, outputs, errors and lifecycle.
;; Internal implementation details are outside this contract.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'ekp)

(declare-function ekp-c-version "ext:ekp")
(declare-function ekp-c-thread-count "ext:ekp")
(declare-function ekp-c-set-penalties "ext:ekp")
(declare-function ekp-c-break-with-arrays "ext:ekp")
(declare-function ekp-c-break-batch "ext:ekp")

(ert-deftest ekp-c-test-module-build-rejects-unknown-profile ()
  "Unknown build profiles fail before starting a process."
  (should-error (ekp-c-module-build 'fast-maybe)
                :type 'user-error))

(defun ekp-c-test--ensure-loaded ()
  "Load the native module once per Emacs session when available."
  (unless (fboundp 'ekp-c-version)
    (ekp-c-module-load)))

(ert-deftest ekp-c-test-load-and-empty-batch ()
  "Loading the native module exposes version, threads, and empty batch []."
  (ekp-c-test--ensure-loaded)
  (skip-unless (fboundp 'ekp-c-version))
  (should (stringp (ekp-c-version)))
  (should-not (version< (ekp-c-version) "1.7"))
  (should (integerp (ekp-c-thread-count)))
  (should (> (ekp-c-thread-count) 0))
  (should (equal (ekp-c-break-batch []) [])))

(ert-deftest ekp-c-test-input-validation-and-demerit-clamping ()
  "Native module rejects invalid arrays/penalties and clamps extreme demerits."
  (ekp-c-test--ensure-loaded)
  (skip-unless (fboundp 'ekp-c-break-with-arrays))
  ;; Negative tail_protrudes, lead_spaces, trail_spaces.
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 4 8] [0 4 10] [0 1] [0 1] [0 1]
    [] 1 20 [0 0 0] [0 0 0] [] [0 -1 0] 0 20)
   :type 'ekp-c-invalid-input)
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 4 8] [0 4 10] [0 1] [0 1] [0 1]
    [] 1 20 [-1 0 0] [0 0 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 4 8] [0 4 10] [0 1] [0 1] [0 1]
    [] 1 20 [0 0 0] [0 -1 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  ;; Negative glue shrink/stretch and shrink > ideal.
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 4 8] [0 4 10] [0 1] [0 -1] [0 1]
    [] 1 20 [0 0 0] [0 0 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 4 8] [0 4 10] [0 1] [0 1] [0 -1]
    [] 1 20 [0 0 0] [0 0 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 4 8] [0 4 10] [0 1] [0 2] [0 1]
    [] 1 20 [0 0 0] [0 0 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  ;; Prefix ordering/monotonicity violations.
  (should-error
   (ekp-c-break-with-arrays
    [0 4 9] [0 5 8] [0 4 10] [0 1] [0 1] [0 1]
    [] 1 20 [0 0 0] [0 0 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  (should-error
   (ekp-c-break-with-arrays
    [0 5 4] [0 4 4] [0 5 6] [0 1] [0 1] [0 1]
    [] 1 20 [0 0 0] [0 0 0] [] [0 0 0] 0 20)
   :type 'ekp-c-invalid-input)
  ;; Negative penalties rejected.
  (should-error (ekp-c-set-penalties -1 50 100 0.5 100 50.0 0 0)
                :type 'ekp-c-invalid-input)
  (should-error (ekp-c-set-penalties 10 -5 100 0.5 100 50.0 0 0)
                :type 'ekp-c-invalid-input)
  (should-error (ekp-c-set-penalties 10 50 -1 0.5 100 50.0 0 0)
                :type 'ekp-c-invalid-input)
  (should-error (ekp-c-set-penalties 10 50 100 0.5 -1 50.0 0 0)
                :type 'ekp-c-invalid-input)
  ;; Extreme finite penalty clamps instead of overflowing to EKP_INFINITY.
  (unwind-protect
      (progn
        (should (ekp-c-set-penalties 10 50 100 0.5 100 1e200 0 0))
        (let ((res (ekp-c-break-with-arrays
                    [0 2 5] [0 2 4] [0 2 6] [0 1] [0 1] [0 1]
                    [] 1 20 [0 0 0] [0 0 0] [] [0 0 0] 0 20)))
          (should (consp res))
          (should (equal (car res) '(2)))
          (should (numberp (cdr res)))
          (should (< (cdr res) 1.0e+INF))))
    (ekp-c-set-penalties 10 50 100 0.5 100 50.0 0 0)))

(ert-deftest ekp-c-test-elisp-parity-across-modes ()
  "C module and pure Elisp engine agree across alignments, protrusion, and batch."
  (ekp-c-test--ensure-loaded)
  (skip-unless (fboundp 'ekp-c-break-with-arrays))
  (let ((multi (concat
                "The quick brown fox jumps over internationalization.\n"
                "中文排版测试内容足够长，并且包含标点符号。再加几个词！\n"
                "aaa bbb ccc ddd eee fff ggg hhh iii jjj")))
    (dolist (align '(justify ragged-right ragged-left center))
      (dolist (pro '(nil t))
        (let ((ekp-alignment align)
              (ekp-protrusion pro)
              (ekp-first-line-indent (if (eq align 'justify) 4 nil)))
          (dolist (w '(12 20 32))
            (let ((c-out (let ((ekp-use-c-module t))
                           (ekp-clear-caches)
                           (ekp-pixel-justify multi w)))
                  (e-out (let ((ekp-use-c-module nil))
                           (ekp-clear-caches)
                           (ekp-pixel-justify multi w))))
              (should (equal-including-properties c-out e-out)))))))))

(ert-deftest ekp-c-test-premature-break-and-single-box-parity ()
  "C and Elisp agree on wide-hyphen non-break and single-box ragged/last lines."
  (ekp-c-test--ensure-loaded)
  (skip-unless (fboundp 'ekp-c-break-with-arrays))
  ;; Wide hyphen: "ta" + "----" (6) > 5, while "table" (5) <= 5 fits unbroken.
  (with-temp-buffer
    (let ((dt (make-display-table))
          (ekp-latin-lang "en_US"))
      (aset dt ?- [?- ?- ?- ?-])
      (setq-local buffer-display-table dt)
      (let ((c-out (let ((ekp-use-c-module t))
                     (ekp-clear-caches)
                     (ekp-pixel-justify "table" 5)))
            (e-out (let ((ekp-use-c-module nil))
                     (ekp-clear-caches)
                     (ekp-pixel-justify "table" 5))))
        (should (equal (substring-no-properties c-out) "table"))
        (should (equal-including-properties c-out e-out)))))
  ;; Single-box non-last lines in ragged-right mode use extra_stretch.
  (let ((ekp-alignment 'ragged-right)
        (ekp-ragged-stretch-pixel 8)
        (ekp-hyphenation 'off)
        (text "aaaaaaaaa bbbbbbbbb ccccccccc"))
    (let ((c-out (let ((ekp-use-c-module t))
                   (ekp-clear-caches)
                   (ekp-pixel-justify text 12)))
          (e-out (let ((ekp-use-c-module nil))
                   (ekp-clear-caches)
                   (ekp-pixel-justify text 12))))
      (should (equal-including-properties c-out e-out))
      (should (= 3 (length (split-string c-out "\n")))))))

(provide 'ekp-c-tests)
;;; ekp-c-tests.el ends here
