;;; egfx-browser.el --- Minimalist cross-platform native WebView browser for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx "0.1.0"))
;; Keywords: hypermedia, web, tools
;; URL: https://github.com/emacs-taf/egfx-browser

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
;; Load this package with (require 'egfx-browser) after adding this repository
;; and `egfx' to `load-path'.  Only the interfaces listed below are supported
;; for use by other packages.  All unlisted symbols and implementation
;; features are internal, including names without a double hyphen.  Do not
;; require files below lisp/ from consumers.  This Commentary is the
;; authoritative export list; implementations and precise docstrings remain
;; beside their definitions, and docs/manual.md contains workflows.
;;
;; --- Configuration, Diagnostics & Mode ---
;;
;; Error: egfx-browser-error
;; Root error signaled when an `egfx-browser' operation fails.
;;
;; Variable: egfx-browser-home-url
;; Default URL opened when `egfx-browser-open' is invoked with no target.
;;
;; Variable: egfx-browser-search-url-format
;; URL template containing `%s' used when navigating to a plain search query.
;;
;; Variable: egfx-browser-profile-directory
;; Local directory storing persistent cookies and site data for `egfx-browser'.
;;
;; Variable: egfx-browser-zoom-step
;; Zoom increment or decrement applied by zoom commands.
;;
;; Variable: egfx-browser-scroll-step
;; Vertical scroll step in CSS pixels for line scrolling commands.
;;
;; Variable: egfx-browser-external-browser-function
;; Function called with URL by `egfx-browser-open-external', or nil for `browse-url'.
;;
;; Variable: egfx-browser-mode-map
;; Keymap active in `egfx-browser-mode' buffers.
;;
;; Function: egfx-browser-available-p (&optional frame)
;; Return non-nil when native WebView hosting is available on FRAME.
;;;###autoload (autoload 'egfx-browser-available-p "egfx-browser" nil nil)
;;
;; Function: egfx-browser-doctor ()
;; Display an interactive diagnostic report for `egfx-browser'.
;;;###autoload (autoload 'egfx-browser-doctor "egfx-browser" nil t)
;;
;; Function: egfx-browser-mode ()
;; Major mode for native cross-platform WebView browser buffers.
;;;###autoload (autoload 'egfx-browser-mode "egfx-browser" nil t)
;;
;; --- Opening & Navigation ---
;;
;; Function: egfx-browser-open (&optional url-or-query other-window)
;; Open URL-OR-QUERY in a new native `egfx-browser' buffer and return it.
;;;###autoload (autoload 'egfx-browser-open "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-html (html &key (title nil) (base-url nil) (other-window nil))
;; Open raw HTML string in a new native `egfx-browser' buffer and return it.
;;;###autoload (autoload 'egfx-browser-open-html "egfx-browser" nil nil)
;;
;; Function: egfx-browser-goto (url-or-query)
;; Navigate the current `egfx-browser' buffer to URL-OR-QUERY.
;;;###autoload (autoload 'egfx-browser-goto "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-url ()
;; Edit the current page's URL in the minibuffer and navigate to it.
;;;###autoload (autoload 'egfx-browser-edit-url "egfx-browser" nil t)
;;
;; Function: egfx-browser-back ()
;; Navigate backward in the current browser buffer's history.
;;;###autoload (autoload 'egfx-browser-back "egfx-browser" nil t)
;;
;; Function: egfx-browser-forward ()
;; Navigate forward in the current browser buffer's history.
;;;###autoload (autoload 'egfx-browser-forward "egfx-browser" nil t)
;;
;; Function: egfx-browser-reload ()
;; Reload the current web page.
;;;###autoload (autoload 'egfx-browser-reload "egfx-browser" nil t)
;;
;; Function: egfx-browser-stop ()
;; Stop loading the current web page.
;;;###autoload (autoload 'egfx-browser-stop "egfx-browser" nil t)
;;
;; --- Focus, Scrolling, Zoom, Find & JavaScript ---
;;
;; Function: egfx-browser-focus-web ()
;; Hand OS keyboard focus to the native WebView for page typing and IME.
;;;###autoload (autoload 'egfx-browser-focus-web "egfx-browser" nil t)
;;
;; Function: egfx-browser-focus-emacs ()
;; Return OS keyboard focus from the native WebView back to Emacs.
;;;###autoload (autoload 'egfx-browser-focus-emacs "egfx-browser" nil t)
;;
;; Function: egfx-browser-eval-js (script &optional callback)
;; Evaluate JavaScript SCRIPT asynchronously in the current browser buffer.
;;;###autoload (autoload 'egfx-browser-eval-js "egfx-browser" nil nil)
;;
;; Function: egfx-browser-scroll-down (&optional pixels)
;; Scroll the current web page down by PIXELS.
;;;###autoload (autoload 'egfx-browser-scroll-down "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-up (&optional pixels)
;; Scroll the current web page up by PIXELS.
;;;###autoload (autoload 'egfx-browser-scroll-up "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-page-down ()
;; Scroll the current web page down by one viewport page.
;;;###autoload (autoload 'egfx-browser-scroll-page-down "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-page-up ()
;; Scroll the current web page up by one viewport page.
;;;###autoload (autoload 'egfx-browser-scroll-page-up "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-top ()
;; Scroll to the top of the current web page.
;;;###autoload (autoload 'egfx-browser-scroll-top "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-bottom ()
;; Scroll to the bottom of the current web page.
;;;###autoload (autoload 'egfx-browser-scroll-bottom "egfx-browser" nil t)
;;
;; Function: egfx-browser-zoom-in ()
;; Increase the current web page zoom level.
;;;###autoload (autoload 'egfx-browser-zoom-in "egfx-browser" nil t)
;;
;; Function: egfx-browser-zoom-out ()
;; Decrease the current web page zoom level.
;;;###autoload (autoload 'egfx-browser-zoom-out "egfx-browser" nil t)
;;
;; Function: egfx-browser-zoom-reset ()
;; Reset the current web page zoom level to 100%.
;;;###autoload (autoload 'egfx-browser-zoom-reset "egfx-browser" nil t)
;;
;; Function: egfx-browser-find (query &optional backward)
;; Find QUERY inside the current web page.
;;;###autoload (autoload 'egfx-browser-find "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-backward (query)
;; Find QUERY backward inside the current web page.
;;;###autoload (autoload 'egfx-browser-find-backward "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-next ()
;; Jump to the next occurrence of the active in-page search.
;;;###autoload (autoload 'egfx-browser-find-next "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-previous ()
;; Jump to the previous occurrence of the active in-page search.
;;;###autoload (autoload 'egfx-browser-find-previous "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-clear ()
;; Clear active in-page search highlight and return focus to Emacs.
;;;###autoload (autoload 'egfx-browser-find-clear "egfx-browser" nil t)
;;
;; --- Clipboard, State & Lifecycle ---
;;
;; Function: egfx-browser-copy-url ()
;; Copy the current page's URL to the Emacs kill ring.
;;;###autoload (autoload 'egfx-browser-copy-url "egfx-browser" nil t)
;;
;; Function: egfx-browser-copy-selection ()
;; Copy the currently selected text from the web page to the Emacs kill ring.
;;;###autoload (autoload 'egfx-browser-copy-selection "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-external ()
;; Open the current page's URL in the external system browser.
;;;###autoload (autoload 'egfx-browser-open-external "egfx-browser" nil t)
;;
;; Function: egfx-browser-state (&optional buffer)
;; Return a detached status plist describing `egfx-browser' BUFFER.
;;;###autoload (autoload 'egfx-browser-state "egfx-browser" nil nil)
;;
;; Function: egfx-browser-close ()
;; Close the current `egfx-browser' buffer and release its native WebView.
;;;###autoload (autoload 'egfx-browser-close "egfx-browser" nil t)
;;
;; Function: egfx-browser-close-all ()
;; Close all live `egfx-browser' buffers.
;;;###autoload (autoload 'egfx-browser-close-all "egfx-browser" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-browser")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-browser.el" dir))
                                (file-exists-p (expand-file-name "egfx-browser.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-browser-backend)
(require 'egfx-browser-app)


(provide 'egfx-browser)
;;; egfx-browser.el ends here
