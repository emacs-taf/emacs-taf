;;; egfx-browser-tests.el --- Public-API acceptance tests for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests exclusively through `egfx-browser' and `egfx' public interfaces.

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-browser)

(ert-deftest egfx-browser-test-open-url-normalization-and-lifecycle ()
  (let ((egfx-default-backend 'mock)
        (egfx-browser-search-url-format "https://example.org/search?q=%s")
        (buf1 nil)
        (buf2 nil))
    (unwind-protect
        (progn
          ;; Bare hostname defaults to https://
          (setq buf1 (egfx-browser-open "example.com"))
          (should (buffer-live-p buf1))
          (let ((st (egfx-browser-state buf1)))
            (should (equal (plist-get st :url) "https://example.com"))
            (should (eq (plist-get st :backend) 'mock))
            (should (eq (plist-get st :live) t))
            (should-not (plist-get st :web-focused)))
          ;; Preserves Emacs mode-line and installs header-line
          (with-current-buffer buf1
            (should (derived-mode-p 'egfx-browser-mode))
            (should header-line-format)
            (should mode-line-format)
            ;; Plain search query formats through search template
            (should (equal (egfx-browser-goto "emacs webkit")
                           "https://example.org/search?q=emacs%20webkit"))
            ;; Localhost uses http://
            (should (equal (egfx-browser-goto "localhost:8080/test")
                           "http://localhost:8080/test")))
          ;; Opening HTML creates a second independent buffer
          (setq buf2 (egfx-browser-open-html "<h1>Hello</h1>" :title "Demo Page"))
          (should (buffer-live-p buf2))
          (should-not (eq buf1 buf2))
          (let ((st2 (egfx-browser-state buf2)))
            (should (equal (plist-get st2 :title) "Demo Page"))
            (should (equal (plist-get st2 :url) "about:blank"))
            (should (eq (plist-get st2 :live) t)))
          ;; Close-all kills all browser buffers cleanly
          (should (>= (egfx-browser-close-all) 2))
          (should-not (buffer-live-p buf1))
          (should-not (buffer-live-p buf2)))
      (when (buffer-live-p buf1) (kill-buffer buf1))
      (when (buffer-live-p buf2) (kill-buffer buf2)))))

(ert-deftest egfx-browser-test-focus-zoom-find-scroll-and-js ()
  (let ((egfx-default-backend 'mock)
        (buf nil))
    (unwind-protect
        (progn
          (setq buf (egfx-browser-open "https://example.com/docs"))
          (with-current-buffer buf
            ;; Dual-mode focus switching
            (should (egfx-browser-focus-web))
            (should (eq (plist-get (egfx-browser-state) :web-focused) t))
            (should (egfx-browser-focus-emacs))
            (should-not (plist-get (egfx-browser-state) :web-focused))
            ;; Entering minibuffer restores Emacs focus automatically
            (should (egfx-browser-focus-web))
            (should (eq (plist-get (egfx-browser-state) :web-focused) t))
            (run-hooks 'minibuffer-setup-hook)
            (should-not (plist-get (egfx-browser-state) :web-focused))
            ;; Zoom in / out / reset
            (should (> (egfx-browser-zoom-in) 1.05))
            (should (= (egfx-browser-zoom-reset) 1.0))
            (should (< (egfx-browser-zoom-out) 0.95))
            (should (= (egfx-browser-zoom-reset) 1.0))
            ;; Scrolling & navigation commands succeed without error
            (should (integerp (egfx-browser-scroll-down)))
            (should (integerp (egfx-browser-scroll-up)))
            (should (integerp (egfx-browser-scroll-page-down)))
            (should (integerp (egfx-browser-scroll-page-up)))
            (should (integerp (egfx-browser-scroll-top)))
            (should (integerp (egfx-browser-scroll-bottom)))
            (should (egfx-browser-back))
            (should (egfx-browser-forward))
            (should (egfx-browser-reload))
            (should (egfx-browser-stop))
            ;; In-page find lifecycle
            (should (egfx-browser-find "Emacs"))
            (should (equal (plist-get (egfx-browser-state) :find-query) "Emacs"))
            (should (egfx-browser-find-next))
            (should (egfx-browser-find-previous))
            (should (egfx-browser-find-clear))
            (should-not (plist-get (egfx-browser-state) :find-query))
            ;; Async JS evaluation returns monotonic request IDs
            (let ((id1 (egfx-browser-eval-js "1 + 1" #'ignore))
                  (id2 (egfx-browser-eval-js "document.title")))
              (should (integerp id1))
              (should (> id2 id1)))
            ;; Close single buffer
            (should (egfx-browser-close)))
          (should-not (buffer-live-p buf)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egfx-browser-test-copy-external-doctor-and-errors ()
  (let* ((egfx-default-backend 'mock)
         (opened-external nil)
         (egfx-browser-external-browser-function
          (lambda (u) (setq opened-external u)))
         (buf nil))
    (unwind-protect
        (progn
          ;; Doctor returns structured capability plist
          (let ((doc (egfx-browser-doctor)))
            (should (plist-member doc :ready))
            (should (plist-member doc :engine))
            (should (plist-member doc :profile-directory)))
          ;; Copy URL and external browser handoff
          (setq buf (egfx-browser-open "https://emacs-taf.org/"))
          (with-current-buffer buf
            (should (equal (egfx-browser-copy-url) "https://emacs-taf.org/"))
            (should (equal (car kill-ring) "https://emacs-taf.org/"))
            (should (equal (egfx-browser-open-external) "https://emacs-taf.org/"))
            (should (equal opened-external "https://emacs-taf.org/")))
          ;; Commands outside browser buffer signal egfx-browser-error
          (with-temp-buffer
            (should-error (egfx-browser-state) :type 'egfx-browser-error)
            (should-error (egfx-browser-goto "https://example.com") :type 'egfx-browser-error))
          ;; Non-string HTML signals egfx-browser-error
          (should-error (egfx-browser-open-html 123) :type 'egfx-browser-error))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egfx-browser-test-unavailable-fallback-renders-notice ()
  ;; In headless batch mode with default backend (not mock), native GUI is
  ;; unavailable and egfx-browser degrades cleanly with a diagnostic notice.
  (let ((egfx-default-backend 'auto)
        (buf nil))
    (unwind-protect
        (progn
          (should-not (egfx-browser-available-p))
          (setq buf (egfx-browser-open "https://example.com"))
          (should (buffer-live-p buf))
          (let ((st (egfx-browser-state buf)))
            (should (equal (plist-get st :url) "https://example.com"))
            (should-not (plist-get st :live)))
          (with-current-buffer buf
            (should (string-match-p "Native WebView backend is not available"
                                    (buffer-string)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'egfx-browser-tests)
;;; egfx-browser-tests.el ends here
