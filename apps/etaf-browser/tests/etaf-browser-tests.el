;;; etaf-browser-tests.el --- Public-API acceptance tests for etaf-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests exclusively through `etaf-browser' and `egfx' public interfaces.

;;; Code:

(require 'ert)
(require 'egfx)
(require 'etaf-browser)

(ert-deftest etaf-browser-test-open-url-normalization-and-lifecycle ()
  (let ((egfx-default-backend 'mock)
        (etaf-browser-search-url-format "https://example.org/search?q=%s")
        (buf1 nil)
        (buf2 nil))
    (unwind-protect
        (progn
          ;; Bare hostname defaults to https://
          (setq buf1 (etaf-browser-open "example.com"))
          (should (buffer-live-p buf1))
          (let ((st (etaf-browser-state buf1)))
            (should (equal (plist-get st :url) "https://example.com"))
            (should (eq (plist-get st :backend) 'mock))
            (should (eq (plist-get st :live) t))
            (should-not (plist-get st :web-focused)))
          ;; Preserves Emacs mode-line and installs header-line
          (with-current-buffer buf1
            (should (derived-mode-p 'etaf-browser-mode))
            (should header-line-format)
            (should mode-line-format)
            ;; Plain search query formats through search template
            (should (equal (etaf-browser-goto "emacs webkit")
                           "https://example.org/search?q=emacs%20webkit"))
            ;; Localhost uses http://
            (should (equal (etaf-browser-goto "localhost:8080/test")
                           "http://localhost:8080/test")))
          ;; Opening HTML creates a second independent buffer
          (setq buf2 (etaf-browser-open-html "<h1>Hello</h1>" :title "Demo Page"))
          (should (buffer-live-p buf2))
          (should-not (eq buf1 buf2))
          (let ((st2 (etaf-browser-state buf2)))
            (should (equal (plist-get st2 :title) "Demo Page"))
            (should (equal (plist-get st2 :url) "about:blank"))
            (should (eq (plist-get st2 :live) t)))
          ;; Close-all kills all browser buffers cleanly
          (should (>= (etaf-browser-close-all) 2))
          (should-not (buffer-live-p buf1))
          (should-not (buffer-live-p buf2)))
      (when (buffer-live-p buf1) (kill-buffer buf1))
      (when (buffer-live-p buf2) (kill-buffer buf2)))))

(ert-deftest etaf-browser-test-focus-zoom-find-scroll-and-js ()
  (let ((egfx-default-backend 'mock)
        (buf nil))
    (unwind-protect
        (progn
          (setq buf (etaf-browser-open "https://example.com/docs"))
          (with-current-buffer buf
            ;; Dual-mode focus switching
            (should (etaf-browser-focus-web))
            (should (eq (plist-get (etaf-browser-state) :web-focused) t))
            (should (etaf-browser-focus-emacs))
            (should-not (plist-get (etaf-browser-state) :web-focused))
            ;; Zoom in / out / reset
            (should (> (etaf-browser-zoom-in) 1.05))
            (should (= (etaf-browser-zoom-reset) 1.0))
            (should (< (etaf-browser-zoom-out) 0.95))
            (should (= (etaf-browser-zoom-reset) 1.0))
            ;; Scrolling & navigation commands succeed without error
            (should (integerp (etaf-browser-scroll-down)))
            (should (integerp (etaf-browser-scroll-up)))
            (should (integerp (etaf-browser-scroll-page-down)))
            (should (integerp (etaf-browser-scroll-page-up)))
            (should (integerp (etaf-browser-scroll-top)))
            (should (integerp (etaf-browser-scroll-bottom)))
            (should (etaf-browser-back))
            (should (etaf-browser-forward))
            (should (etaf-browser-reload))
            (should (etaf-browser-stop))
            ;; In-page find lifecycle
            (should (etaf-browser-find "Emacs"))
            (should (equal (plist-get (etaf-browser-state) :find-query) "Emacs"))
            (should (etaf-browser-find-next))
            (should (etaf-browser-find-previous))
            (should (etaf-browser-find-clear))
            (should-not (plist-get (etaf-browser-state) :find-query))
            ;; Async JS evaluation returns monotonic request IDs
            (let ((id1 (etaf-browser-eval-js "1 + 1" #'ignore))
                  (id2 (etaf-browser-eval-js "document.title")))
              (should (integerp id1))
              (should (> id2 id1)))
            ;; Close single buffer
            (should (etaf-browser-close)))
          (should-not (buffer-live-p buf)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-browser-test-copy-external-doctor-and-errors ()
  (let* ((egfx-default-backend 'mock)
         (opened-external nil)
         (etaf-browser-external-browser-function
          (lambda (u) (setq opened-external u)))
         (buf nil))
    (unwind-protect
        (progn
          ;; Doctor returns structured capability plist
          (let ((doc (etaf-browser-doctor)))
            (should (plist-member doc :ready))
            (should (plist-member doc :engine))
            (should (plist-member doc :profile-directory)))
          ;; Copy URL and external browser handoff
          (setq buf (etaf-browser-open "https://emacs-taf.org/"))
          (with-current-buffer buf
            (should (equal (etaf-browser-copy-url) "https://emacs-taf.org/"))
            (should (equal (car kill-ring) "https://emacs-taf.org/"))
            (should (equal (etaf-browser-open-external) "https://emacs-taf.org/"))
            (should (equal opened-external "https://emacs-taf.org/")))
          ;; Commands outside browser buffer signal etaf-browser-error
          (with-temp-buffer
            (should-error (etaf-browser-state) :type 'etaf-browser-error)
            (should-error (etaf-browser-goto "https://example.com") :type 'etaf-browser-error))
          ;; Non-string HTML signals etaf-browser-error
          (should-error (etaf-browser-open-html 123) :type 'etaf-browser-error))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-browser-test-unavailable-fallback-renders-notice ()
  ;; In headless batch mode with default backend (not mock), native GUI is
  ;; unavailable and etaf-browser degrades cleanly with a diagnostic notice.
  (let ((egfx-default-backend 'auto)
        (buf nil))
    (unwind-protect
        (progn
          (should-not (etaf-browser-available-p))
          (setq buf (etaf-browser-open "https://example.com"))
          (should (buffer-live-p buf))
          (let ((st (etaf-browser-state buf)))
            (should (equal (plist-get st :url) "https://example.com"))
            (should-not (plist-get st :live)))
          (with-current-buffer buf
            (should (string-match-p "Native WebView backend is not available"
                                    (buffer-string)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'etaf-browser-tests)
;;; etaf-browser-tests.el ends here
