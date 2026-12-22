;;; etaf-ui-cues-tests.el --- Tests for quiet zero-noise cue compatibility stubs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'etaf)
(require 'etaf-ui)

(ert-deftest etaf-ui-cues-render-clean-titles-without-region-or-digit-noise ()
  "Compatibility stubs render plain titles and omit `[w]' badges and `1..9' gutters."
  (let ((buf (generate-new-buffer " *etaf-ui-cues-clean*"))
        (theme (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg "#0F172A" :accent "#2563EB"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (column
               (etaf-panel :title "Library" :region-id 'nav :region-key "w"
                 (etaf-region-badge :region-id 'nav :shortcut "w" :label "Folders")
                 (row
                   (etaf-number-gutter :ref 'item-1)
                   (text "Inbox"))
                 (etaf-action-strip :ref 'item-1)
                 (etaf-key-hint-bar :items '(("n" . "New")))))))
          (with-current-buffer buf
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "Library" txt))
              (should (string-match-p "Folders" txt))
              (should (string-match-p "Inbox" txt))
              (should (string-match-p "\\[n\\]" txt))
              (should-not (string-match-p "\\[w\\]" txt))
              (should-not (string-match-p "1 " txt))))
          (should (null (etaf-ui-cue-state)))
          (ignore theme))
      (when-let* ((rt (etaf-runtime-for-buffer buf)))
        (etaf-unmount rt))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(provide 'etaf-ui-cues-tests)
;;; etaf-ui-cues-tests.el ends here
