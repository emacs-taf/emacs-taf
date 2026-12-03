;;; etaf-browser.el --- Minimalist cross-platform native WebView browser for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx "0.1.0"))
;; Keywords: hypermedia, web, tools
;; URL: https://github.com/emacs-taf/emacs-taf

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Minimalist cross-platform native GUI web browser inside GNU Emacs 29.1+.
;;
;; Mounts each operating system's built-in multi-process WebView directly
;; inside an Emacs window through `egfx''s GPU-less native container host:
;; - macOS:   `WKWebView' (`WebKit.framework')
;; - Linux:   `WebKitGTK' (`libwebkit2gtk-4.1.so.0' via runtime `dlopen')
;; - Windows: Edge `WebView2' (pure C COM + runtime discovery)
;;
;; Each web page lives in its own Emacs buffer with a compact `header-line'
;; (leaving the user's `mode-line' intact), Emacs-first keyboard navigation
;; by default, seamless native OS IME / hardware video / smooth scrolling in
;; web focus mode, and instant escape back to Emacs via `ESC' or `C-g'.
;;
;; Public API
;;
;; Load this package with (require 'etaf-browser) after adding this repository
;; and `egfx' to `load-path'.  Only the interfaces listed below are supported
;; for use by other packages.  All unlisted symbols and implementation
;; features are internal, including names without a double hyphen.  Do not
;; require files below lisp/ from consumers.  This Commentary is the
;; authoritative export list; implementations and precise docstrings remain
;; beside their definitions, and docs/manual.md contains workflows.
;;
;; --- Configuration, Diagnostics & Mode ---
;;
;; Error: etaf-browser-error
;; Root error signaled when an `etaf-browser' operation fails.
;;
;; Variable: etaf-browser-home-url
;; Default URL opened when `etaf-browser-open' is invoked with no target.
;;
;; Variable: etaf-browser-search-url-format
;; URL template containing `%s' used when navigating to a plain search query.
;;
;; Variable: etaf-browser-profile-directory
;; Local directory storing persistent cookies and site data for `etaf-browser'.
;;
;; Variable: etaf-browser-zoom-step
;; Zoom increment or decrement applied by zoom commands.
;;
;; Variable: etaf-browser-scroll-step
;; Vertical scroll step in CSS pixels for line scrolling commands.
;;
;; Variable: etaf-browser-external-browser-function
;; Function called with URL by `etaf-browser-open-external', or nil for `browse-url'.
;;
;; Variable: etaf-browser-mode-map
;; Keymap active in `etaf-browser-mode' buffers.
;;
;; Function: etaf-browser-available-p (&optional frame)
;; Return non-nil when native WebView hosting is available on FRAME.
;;;###autoload (autoload 'etaf-browser-available-p "etaf-browser" nil nil)
;;
;; Function: etaf-browser-doctor ()
;; Display an interactive diagnostic report for `etaf-browser'.
;;;###autoload (autoload 'etaf-browser-doctor "etaf-browser" nil t)
;;
;; Function: etaf-browser-mode ()
;; Major mode for native cross-platform WebView browser buffers.
;;;###autoload (autoload 'etaf-browser-mode "etaf-browser" nil t)
;;
;; --- Opening & Navigation ---
;;
;; Function: etaf-browser-open (&optional url-or-query other-window)
;; Open URL-OR-QUERY in a new native `etaf-browser' buffer and return it.
;;;###autoload (autoload 'etaf-browser-open "etaf-browser" nil t)
;;
;; Function: etaf-browser-open-html (html &key (title nil) (base-url nil) (other-window nil))
;; Open raw HTML string in a new native `etaf-browser' buffer and return it.
;;;###autoload (autoload 'etaf-browser-open-html "etaf-browser" nil nil)
;;
;; Function: etaf-browser-goto (url-or-query)
;; Navigate the current `etaf-browser' buffer to URL-OR-QUERY.
;;;###autoload (autoload 'etaf-browser-goto "etaf-browser" nil t)
;;
;; Function: etaf-browser-edit-url ()
;; Edit the current page's URL in the minibuffer and navigate to it.
;;;###autoload (autoload 'etaf-browser-edit-url "etaf-browser" nil t)
;;
;; Function: etaf-browser-back ()
;; Navigate backward in the current browser buffer's history.
;;;###autoload (autoload 'etaf-browser-back "etaf-browser" nil t)
;;
;; Function: etaf-browser-forward ()
;; Navigate forward in the current browser buffer's history.
;;;###autoload (autoload 'etaf-browser-forward "etaf-browser" nil t)
;;
;; Function: etaf-browser-reload ()
;; Reload the current web page.
;;;###autoload (autoload 'etaf-browser-reload "etaf-browser" nil t)
;;
;; Function: etaf-browser-stop ()
;; Stop loading the current web page.
;;;###autoload (autoload 'etaf-browser-stop "etaf-browser" nil t)
;;
;; --- Focus, Scrolling, Zoom, Find & JavaScript ---
;;
;; Function: etaf-browser-focus-web ()
;; Hand OS keyboard focus to the native WebView for page typing and IME.
;;;###autoload (autoload 'etaf-browser-focus-web "etaf-browser" nil t)
;;
;; Function: etaf-browser-focus-emacs ()
;; Return OS keyboard focus from the native WebView back to Emacs.
;;;###autoload (autoload 'etaf-browser-focus-emacs "etaf-browser" nil t)
;;
;; Function: etaf-browser-eval-js (script &optional callback)
;; Evaluate JavaScript SCRIPT asynchronously in the current browser buffer.
;;;###autoload (autoload 'etaf-browser-eval-js "etaf-browser" nil nil)
;;
;; Function: etaf-browser-scroll-down (&optional pixels)
;; Scroll the current web page down by PIXELS.
;;;###autoload (autoload 'etaf-browser-scroll-down "etaf-browser" nil t)
;;
;; Function: etaf-browser-scroll-up (&optional pixels)
;; Scroll the current web page up by PIXELS.
;;;###autoload (autoload 'etaf-browser-scroll-up "etaf-browser" nil t)
;;
;; Function: etaf-browser-scroll-page-down ()
;; Scroll the current web page down by one viewport page.
;;;###autoload (autoload 'etaf-browser-scroll-page-down "etaf-browser" nil t)
;;
;; Function: etaf-browser-scroll-page-up ()
;; Scroll the current web page up by one viewport page.
;;;###autoload (autoload 'etaf-browser-scroll-page-up "etaf-browser" nil t)
;;
;; Function: etaf-browser-scroll-top ()
;; Scroll to the top of the current web page.
;;;###autoload (autoload 'etaf-browser-scroll-top "etaf-browser" nil t)
;;
;; Function: etaf-browser-scroll-bottom ()
;; Scroll to the bottom of the current web page.
;;;###autoload (autoload 'etaf-browser-scroll-bottom "etaf-browser" nil t)
;;
;; Function: etaf-browser-zoom-in ()
;; Increase the current web page zoom level.
;;;###autoload (autoload 'etaf-browser-zoom-in "etaf-browser" nil t)
;;
;; Function: etaf-browser-zoom-out ()
;; Decrease the current web page zoom level.
;;;###autoload (autoload 'etaf-browser-zoom-out "etaf-browser" nil t)
;;
;; Function: etaf-browser-zoom-reset ()
;; Reset the current web page zoom level to 100%.
;;;###autoload (autoload 'etaf-browser-zoom-reset "etaf-browser" nil t)
;;
;; Function: etaf-browser-find (query &optional backward)
;; Find QUERY inside the current web page.
;;;###autoload (autoload 'etaf-browser-find "etaf-browser" nil t)
;;
;; Function: etaf-browser-find-backward (query)
;; Find QUERY backward inside the current web page.
;;;###autoload (autoload 'etaf-browser-find-backward "etaf-browser" nil t)
;;
;; Function: etaf-browser-find-next ()
;; Jump to the next occurrence of the active in-page search.
;;;###autoload (autoload 'etaf-browser-find-next "etaf-browser" nil t)
;;
;; Function: etaf-browser-find-previous ()
;; Jump to the previous occurrence of the active in-page search.
;;;###autoload (autoload 'etaf-browser-find-previous "etaf-browser" nil t)
;;
;; Function: etaf-browser-find-clear ()
;; Clear active in-page search highlight and return focus to Emacs.
;;;###autoload (autoload 'etaf-browser-find-clear "etaf-browser" nil t)
;;
;; --- Clipboard, State & Lifecycle ---
;;
;; Function: etaf-browser-copy-url ()
;; Copy the current page's URL to the Emacs kill ring.
;;;###autoload (autoload 'etaf-browser-copy-url "etaf-browser" nil t)
;;
;; Function: etaf-browser-copy-selection ()
;; Copy the currently selected text from the web page to the Emacs kill ring.
;;;###autoload (autoload 'etaf-browser-copy-selection "etaf-browser" nil t)
;;
;; Function: etaf-browser-open-external ()
;; Open the current page's URL in the external system browser.
;;;###autoload (autoload 'etaf-browser-open-external "etaf-browser" nil t)
;;
;; Function: etaf-browser-state (&optional buffer)
;; Return a detached status plist describing `etaf-browser' BUFFER.
;;;###autoload (autoload 'etaf-browser-state "etaf-browser" nil nil)
;;
;; Function: etaf-browser-close ()
;; Close the current `etaf-browser' buffer and release its native WebView.
;;;###autoload (autoload 'etaf-browser-close "etaf-browser" nil t)
;;
;; Function: etaf-browser-close-all ()
;; Close all live `etaf-browser' buffers.
;;;###autoload (autoload 'etaf-browser-close-all "etaf-browser" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-browser")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-browser.el" dir))
                                (file-exists-p (expand-file-name "etaf-browser.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'etaf-browser-backend)
(require 'etaf-browser-app)

;;;###autoload
(with-eval-after-load 'etaf
  (when (fboundp 'etaf-app-register)
    (etaf-app-register 'etaf-browser
      :title "浏览器"
      :icon "B"
      :category 'utility
      :feature 'etaf-browser
      :open 'etaf-browser-open
      :doctor 'etaf-browser-doctor
      :hosts '(buffer))))

(provide 'etaf-browser)
;;; etaf-browser.el ends here
