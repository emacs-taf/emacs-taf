;;; etaf-gpu-tests.el --- GPU renderer mount option and fallback tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'etaf)

(ert-deftest etaf-gpu-renderer-options-and-graceful-fallback ()
  "Mount `:renderer' validates options and falls back to text in batch."
  (let ((buf (generate-new-buffer " *etaf-gpu-opt-test*")))
    (unwind-protect
        (progn
          (should-not (etaf-gpu-available-p buf))
          (should-error
           (etaf-mount buf (etaf-view (box (text "hi"))) '(:renderer bogus))
           :type 'etaf-runtime-error)
          ;; `:renderer auto' and `:renderer gpu' degrade cleanly to text in batch.
          (dolist (rend '(text auto gpu))
            (etaf-mount buf
                        (etaf-view
                         (box :border-radius '(px 8)
                              :opacity 0.9
                              :box-shadow '(:x 0 :y 4 :blur 12 :color "#00000044")
                              :background-gradient '(:angle 135 :from "#1e293b" :to "#0f172a")
                              (text "ETAF GPU Fallback OK")))
                        (list :renderer rend))
            (with-current-buffer buf
              (should (string-match-p "ETAF GPU Fallback OK" (buffer-string)))
              (should-not (etaf-gpu-info buf)))
            (etaf-unmount (etaf-runtime-for-buffer buf))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'etaf-gpu-tests)
;;; etaf-gpu-tests.el ends here
