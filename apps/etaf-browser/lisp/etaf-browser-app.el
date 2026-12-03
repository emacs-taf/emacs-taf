;;; etaf-browser-app.el --- Minimalist cross-platform native WebView browser in Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Buffer lifecycle, URL/search normalization, compact `header-line-format',
;; Emacs/Web dual-mode focus switching, keyboard navigation, zoom, in-page
;; find, async JavaScript evaluation, and `target="_blank"' new-buffer
;; handling for `etaf-browser'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'egfx)
(require 'etaf-browser-backend)

(define-error 'etaf-browser-error "ETAF Browser error")

(defgroup etaf-browser nil
  "Minimalist cross-platform native WebView browser inside Emacs."
  :group 'applications
  :prefix "etaf-browser-")

(defcustom etaf-browser-home-url "https://duckduckgo.com/"
  "Default URL opened when `etaf-browser-open' is invoked with no target."
  :type 'string
  :group 'etaf-browser)

(defcustom etaf-browser-search-url-format "https://duckduckgo.com/?q=%s"
  "URL template containing `%s' used when navigating to a plain search query."
  :type 'string
  :group 'etaf-browser)

(defcustom etaf-browser-profile-directory
  (expand-file-name "etaf-browser/profile" user-emacs-directory)
  "Local directory storing persistent cookies and site data for `etaf-browser'."
  :type 'directory
  :group 'etaf-browser)

(defcustom etaf-browser-zoom-step 0.1
  "Zoom step applied by `etaf-browser-zoom-in' and `etaf-browser-zoom-out'."
  :type 'number
  :group 'etaf-browser)

(defcustom etaf-browser-scroll-step 80
  "Vertical scroll step in CSS pixels for line scrolling commands."
  :type 'integer
  :group 'etaf-browser)

(defcustom etaf-browser-external-browser-function nil
  "URL opener for `etaf-browser-open-external', or nil for `browse-url'."
  :type '(choice (const :tag "Default (`browse-url')" nil) function)
  :group 'etaf-browser)

;; ---------------------------------------------------------------------------
;; Buffer-local state & history
;; ---------------------------------------------------------------------------

(defvar etaf-browser--url-history nil
  "Minibuffer history of URLs and search queries entered in `etaf-browser'.")

(defvar etaf-browser--find-history nil
  "Minibuffer history of in-page search strings in `etaf-browser'.")

(defvar-local etaf-browser--canvas nil
  "Live `egfx-canvas' hosting the native WebView for this buffer.")

(defvar-local etaf-browser--url ""
  "Current URL displayed in this browser buffer.")

(defvar-local etaf-browser--title ""
  "Current document title for this browser buffer.")

(defvar-local etaf-browser--loading nil
  "Non-nil while the WebView is currently loading.")

(defvar-local etaf-browser--progress 0.0
  "Current page load progress in 0.0..1.0.")

(defvar-local etaf-browser--can-back nil
  "Non-nil when backward navigation history is available.")

(defvar-local etaf-browser--can-forward nil
  "Non-nil when forward navigation history is available.")

(defvar-local etaf-browser--zoom 1.0
  "Current page zoom factor.")

(defvar-local etaf-browser--web-focused nil
  "Non-nil when native OS keyboard focus currently resides in the WebView.")

(defvar-local etaf-browser--find-query nil
  "Current active in-page find query string, or nil.")

(defvar-local etaf-browser--find-found nil
  "Match status of the latest in-page find (`t', `nil', or `pending').")

(defvar-local etaf-browser--js-seq 0
  "Monotonic request counter for asynchronous JavaScript evaluation.")

(defvar-local etaf-browser--js-callbacks nil
  "Hash table mapping pending JS request IDs to completion callbacks.")

;; ---------------------------------------------------------------------------
;; URL / Search Normalization & Buffer Naming
;; ---------------------------------------------------------------------------

(defun etaf-browser--normalize-target (input)
  "Normalize user INPUT into a navigable URL string.
Accepts explicit schemes (`http://', `https://', `file://', `about:',
`data:'), existing local file paths, bare hostnames (`example.com',
`localhost:8080'), or plain search queries."
  (let ((s (string-trim (or input ""))))
    (cond
     ((string-empty-p s)
      etaf-browser-home-url)
     ((string-match-p "\\`\\(?:https?\\|file\\|about\\|data\\|blob\\):" s)
      s)
     ((or (file-name-absolute-p s)
          (string-prefix-p "~/" s)
          (and (not (string-match-p "[ \t\n]" s)) (file-exists-p s)))
      (concat "file://" (expand-file-name s)))
     ((and (not (string-match-p "[ \t\n]" s))
           (or (string-match-p "\\`localhost\\(?:[:/].*\\)?\\'" s)
               (string-match-p "\\`[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\(?:[:/].*\\)?\\'" s)
               (string-match-p "\\`[[:alnum:]_-]+\\.[[:alpha:]][[:alnum:].-]*\\(?:[:/?#].*\\)?\\'" s)))
      (concat (if (or (string-prefix-p "localhost" s)
                      (string-match-p "\\`[0-9]+\\." s))
                  "http://"
                "https://")
              s))
     (t
      (format etaf-browser-search-url-format (url-hexify-string s))))))

(defun etaf-browser--truncate (str max-len)
  "Truncate STR to MAX-LEN characters with an ellipsis if longer."
  (let ((s (or str "")))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

(defun etaf-browser--short-host (url)
  "Extract a readable short host or label from URL."
  (cond
   ((or (null url) (string-empty-p url)) "New Tab")
   ((string-match "\\`https?://\\(?:www\\.\\)?\\([^/:?#]+\\)" url)
    (match-string 1 url))
   ((string-prefix-p "file://" url)
    (file-name-nondirectory (substring url 7)))
   (t (etaf-browser--truncate url 24))))

(defun etaf-browser--update-buffer-name ()
  "Update the current browser buffer name from page title or host."
  (when (derived-mode-p 'etaf-browser-mode)
    (let* ((label (if (and (stringp etaf-browser--title)
                           (not (string-empty-p (string-trim etaf-browser--title))))
                      (etaf-browser--truncate (string-trim etaf-browser--title) 32)
                    (etaf-browser--short-host etaf-browser--url)))
           (want (format "*Browser: %s*" label)))
      (unless (string= (buffer-name) want)
        (rename-buffer (generate-new-buffer-name want))))))

(defun etaf-browser--header-line ()
  "Render the compact theme-native `header-line-format' string."
  (let* ((badge (if etaf-browser--web-focused
                    (propertize " WEB " 'face '(:inherit success :weight bold :inverse-video t))
                  (propertize " EMACS " 'face '(:inherit shadow :weight bold))))
         (back (propertize "←" 'face (if etaf-browser--can-back 'default 'shadow)))
         (fwd  (propertize "→" 'face (if etaf-browser--can-forward 'default 'shadow)))
         (spin (if etaf-browser--loading
                   (propertize
                    (format " %d%%" (min 99 (max 1 (round (* 100.0 (or etaf-browser--progress 0.0))))))
                    'face 'warning)
                 ""))
         (title (if (and (stringp etaf-browser--title)
                         (not (string-empty-p etaf-browser--title)))
                    (propertize (etaf-browser--truncate etaf-browser--title 40) 'face 'bold)
                  (propertize (etaf-browser--short-host etaf-browser--url) 'face 'bold)))
         (url-part (if (and (stringp etaf-browser--url)
                            (not (string-empty-p etaf-browser--url)))
                       (concat (propertize " · " 'face 'shadow)
                               (propertize (etaf-browser--truncate etaf-browser--url 64) 'face 'shadow))
                     ""))
         (zoom-part (if (and (numberp etaf-browser--zoom)
                             (> (abs (- etaf-browser--zoom 1.0)) 0.01))
                        (propertize (format " [%d%%]" (round (* 100.0 etaf-browser--zoom)))
                                    'face 'shadow)
                      ""))
         (find-part (if (and (stringp etaf-browser--find-query)
                             (not (string-empty-p etaf-browser--find-query)))
                        (propertize
                         (format " [/%s%s]"
                                 (etaf-browser--truncate etaf-browser--find-query 20)
                                 (if (eq etaf-browser--find-found nil) " 0" ""))
                         'face (if (eq etaf-browser--find-found nil) 'error 'match))
                      "")))
    (concat " " badge " " back " " fwd spin "  " title url-part zoom-part find-part)))

(defun etaf-browser--refresh-chrome ()
  "Force `header-line' redraw for the current browser buffer."
  (when (derived-mode-p 'etaf-browser-mode)
    (force-mode-line-update)))

(defun etaf-browser--ensure-buffer ()
  "Signal `etaf-browser-error' unless current buffer uses `etaf-browser-mode'."
  (unless (derived-mode-p 'etaf-browser-mode)
    (signal 'etaf-browser-error '("Not in an etaf-browser buffer"))))

;; ---------------------------------------------------------------------------
;; Native event handling (<1ms OS pipe from WebView)
;; ---------------------------------------------------------------------------

(defun etaf-browser--handle-native-event (buffer ev)
  "Handle custom native WebView event EV targeting BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('nav-changed
         (let ((u (plist-get ev :url)))
           (when (and (stringp u) (not (string-empty-p u)))
             (setq etaf-browser--url u)))
         (setq etaf-browser--loading (and (plist-get ev :loading) t)
               etaf-browser--progress (float (or (plist-get ev :progress) 0.0))
               etaf-browser--can-back (and (plist-get ev :can-back) t)
               etaf-browser--can-forward (and (plist-get ev :can-forward) t))
         (etaf-browser--update-buffer-name)
         (etaf-browser--refresh-chrome))
        ('title-changed
         (let ((ttl (or (plist-get ev :title) "")))
           (setq etaf-browser--title ttl)
           (etaf-browser--update-buffer-name)
           (etaf-browser--refresh-chrome)))
        ('focus-changed
         (setq etaf-browser--web-focused (and (plist-get ev :focused) t))
         (etaf-browser--refresh-chrome))
        ('new-window
         (let ((u (plist-get ev :url)))
           (when (and (stringp u) (not (string-empty-p u)))
             (etaf-browser-open u))))
        ('js-result
         (let* ((id (plist-get ev :id))
                (ok (and (plist-get ev :ok) t))
                (val (or (plist-get ev :value) ""))
                (cb (and (hash-table-p etaf-browser--js-callbacks)
                         (gethash id etaf-browser--js-callbacks))))
           (when (hash-table-p etaf-browser--js-callbacks)
             (remhash id etaf-browser--js-callbacks))
           (when (functionp cb)
             (funcall cb ok val))))
        ('find-result
         (setq etaf-browser--find-found (and (plist-get ev :found) t))
         (etaf-browser--refresh-chrome))))))

;; ---------------------------------------------------------------------------
;; Keymap & Major Mode
;; ---------------------------------------------------------------------------

(defvar etaf-browser-mode-map
  (let ((map (make-sparse-keymap)))
    ;; Focus switching (Emacs mode <-> Native WebView mode)
    (define-key map (kbd "i") #'etaf-browser-focus-web)
    (define-key map (kbd "RET") #'etaf-browser-focus-web)
    (define-key map (kbd "<escape>") #'etaf-browser-focus-emacs)
    ;; Navigation
    (define-key map (kbd "o") #'etaf-browser-goto)
    (define-key map (kbd "O") #'etaf-browser-edit-url)
    (define-key map (kbd "t") #'etaf-browser-open)
    (define-key map (kbd "l") #'etaf-browser-back)
    (define-key map (kbd "r") #'etaf-browser-forward)
    (define-key map (kbd "M-<left>") #'etaf-browser-back)
    (define-key map (kbd "M-<right>") #'etaf-browser-forward)
    (define-key map (kbd "g") #'etaf-browser-reload)
    (define-key map (kbd "S") #'etaf-browser-stop)
    ;; Scrolling (works seamlessly while focus stays in Emacs)
    (define-key map (kbd "n") #'etaf-browser-scroll-down)
    (define-key map (kbd "p") #'etaf-browser-scroll-up)
    (define-key map (kbd "j") #'etaf-browser-scroll-down)
    (define-key map (kbd "k") #'etaf-browser-scroll-up)
    (define-key map (kbd "SPC") #'etaf-browser-scroll-page-down)
    (define-key map (kbd "DEL") #'etaf-browser-scroll-page-up)
    (define-key map (kbd "S-SPC") #'etaf-browser-scroll-page-up)
    (define-key map (kbd "<") #'etaf-browser-scroll-top)
    (define-key map (kbd ">") #'etaf-browser-scroll-bottom)
    ;; Zoom
    (define-key map (kbd "+") #'etaf-browser-zoom-in)
    (define-key map (kbd "=") #'etaf-browser-zoom-in)
    (define-key map (kbd "-") #'etaf-browser-zoom-out)
    (define-key map (kbd "0") #'etaf-browser-zoom-reset)
    ;; In-page find
    (define-key map (kbd "/") #'etaf-browser-find)
    (define-key map (kbd "C-s") #'etaf-browser-find)
    (define-key map (kbd "?") #'etaf-browser-find-backward)
    (define-key map (kbd "C-r") #'etaf-browser-find-backward)
    (define-key map (kbd "N") #'etaf-browser-find-next)
    (define-key map (kbd "P") #'etaf-browser-find-previous)
    (define-key map (kbd "C-g") #'etaf-browser-find-clear)
    ;; Copy / External / Close
    (define-key map (kbd "w") #'etaf-browser-copy-url)
    (define-key map (kbd "W") #'etaf-browser-copy-selection)
    (define-key map (kbd "&") #'etaf-browser-open-external)
    (define-key map (kbd "q") #'etaf-browser-close)
    (define-key map (kbd "Q") #'etaf-browser-close-all)
    map)
  "Keymap active in `etaf-browser-mode' buffers.")

(defun etaf-browser--on-kill-buffer ()
  "Release native WebView and pending JS callbacks when buffer is killed."
  (when (hash-table-p etaf-browser--js-callbacks)
    (clrhash etaf-browser--js-callbacks))
  (when (and etaf-browser--canvas (egfx-live-p etaf-browser--canvas))
    (ignore-errors (egfx-close etaf-browser--canvas)))
  (setq etaf-browser--canvas nil
        etaf-browser--web-focused nil))

(define-derived-mode etaf-browser-mode special-mode "Browser"
  "Major mode for native cross-platform WebView browser buffers.
Preserves Emacs `mode-line' and Emacs keyboard focus by default.  Click
inside the web page or press `i' / `RET' to type directly into the page;
press `ESC' or `C-g' to return keyboard focus to Emacs."
  (setq-local buffer-read-only t)
  (setq-local cursor-type nil)
  (setq-local truncate-lines t)
  (setq-local header-line-format '(:eval (etaf-browser--header-line)))
  (setq-local etaf-browser--js-callbacks (make-hash-table :test #'eql))
  (add-hook 'kill-buffer-hook #'etaf-browser--on-kill-buffer nil t))

;; ---------------------------------------------------------------------------
;; Diagnostic & Availability API
;; ---------------------------------------------------------------------------

(defun etaf-browser-available-p (&optional frame)
  "Return non-nil when native WebView hosting is available on FRAME."
  (etaf-browser--native-ready-p frame))

(defun etaf-browser-doctor ()
  "Display an interactive diagnostic report for `etaf-browser'."
  (interactive)
  (let* ((mod-path (etaf-browser--discover-module-path))
         (mod-loaded (and (etaf-browser--load-module) t))
         (engine (etaf-browser--engine-symbol))
         (container-ok (egfx-available-p 'native-container))
         (ready (etaf-browser-available-p))
         (info (list :ready ready
                     :engine engine
                     :egfx-native-container container-ok
                     :module-loaded mod-loaded
                     :module-path mod-path
                     :profile-directory etaf-browser-profile-directory))
         (lines
          (list
           "etaf-browser Diagnostic Report"
           "=============================="
           (format "Status:                 %s" (if ready "ready" "unavailable"))
           (format "WebView engine:         %s" engine)
           (format "egfx native-container:  %s" (if container-ok "ready" "unavailable"))
           (format "Module loaded:          %s" (if mod-loaded "yes" "no"))
           (format "Module path:            %s" (or mod-path "(not built)"))
           (format "Profile directory:      %s" etaf-browser-profile-directory))))
    (if noninteractive
        (princ (concat (mapconcat #'identity lines "\n") "\n"))
      (with-current-buffer (get-buffer-create "*etaf-browser-doctor*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (mapconcat #'identity lines "\n") "\n"))
        (special-mode)
        (goto-char (point-min))
        (display-buffer (current-buffer))))
    info))

;; ---------------------------------------------------------------------------
;; Buffer Creation & Navigation API
;; ---------------------------------------------------------------------------

(defun etaf-browser--render-unavailable-notice (url)
  "Insert a clear diagnostic notice when native WebView hosting is unavailable."
  (let ((inhibit-read-only t)
        (pkg-root (or (etaf-browser--package-root) "apps/etaf-browser")))
    (erase-buffer)
    (insert "\n  Native WebView backend is not available in this Emacs session.\n\n")
    (insert (format "  Target URL:  %s\n" (or url "")))
    (insert (format "  Display:     %s\n" (if (display-graphic-p) (window-system) "tty")))
    (insert (format "  Engine:      %s\n\n" (etaf-browser--engine-symbol)))
    (insert "  To enable native browsing:\n")
    (insert (format "    1. Build the native module: make -C %s/native\n" pkg-root))
    (insert "    2. Run inside GUI Emacs (macOS WKWebView, Linux WebKitGTK, or Windows WebView2).\n")
    (insert "    3. Press `&' to open this URL in your external browser, or `q' to close.\n")
    (goto-char (point-min))))

(defun etaf-browser--create-buffer (initial-url other-window)
  "Create, display, and mount a new `etaf-browser-mode' buffer for INITIAL-URL."
  (let* ((buf (generate-new-buffer
               (format "*Browser: %s*" (etaf-browser--short-host initial-url))))
         (win (if other-window
                  (display-buffer buf '(display-buffer-pop-up-window))
                (progn
                  (switch-to-buffer buf)
                  (selected-window)))))
    (with-current-buffer buf
      (etaf-browser-mode)
      (setq etaf-browser--url (or initial-url "")
            etaf-browser--title ""
            etaf-browser--zoom 1.0)
      (let ((cv (etaf-browser--mount-canvas
                 win
                 etaf-browser-profile-directory
                 (lambda (ev) (etaf-browser--handle-native-event buf ev)))))
        (setq etaf-browser--canvas cv)
        (unless cv
          (etaf-browser--render-unavailable-notice initial-url)))
      (etaf-browser--refresh-chrome))
    buf))

(defun etaf-browser-open (&optional url-or-query other-window)
  "Open URL-OR-QUERY in a new native `etaf-browser' buffer and return it.
When URL-OR-QUERY is nil or empty, opens `etaf-browser-home-url'.
With OTHER-WINDOW non-nil, displays the buffer in another window."
  (interactive
   (list (read-string "URL or search: " nil 'etaf-browser--url-history
                      etaf-browser-home-url)
         current-prefix-arg))
  (let* ((url (etaf-browser--normalize-target url-or-query))
         (buf (etaf-browser--create-buffer url other-window)))
    (with-current-buffer buf
      (when etaf-browser--canvas
        (etaf-browser--call etaf-browser--canvas 'load-url url)))
    buf))

(cl-defun etaf-browser-open-html (html &key (title nil) (base-url nil) (other-window nil))
  "Open raw HTML string in a new native `etaf-browser' buffer and return it.
Optional TITLE initializes the buffer title, BASE-URL resolves relative
assets, and OTHER-WINDOW displays in another window."
  (unless (stringp html)
    (signal 'etaf-browser-error (list (format "Expected HTML string: %S" html))))
  (let* ((url (or base-url "about:blank"))
         (buf (etaf-browser--create-buffer url other-window)))
    (with-current-buffer buf
      (when (and (stringp title) (not (string-empty-p title)))
        (setq etaf-browser--title title)
        (etaf-browser--update-buffer-name))
      (when etaf-browser--canvas
        (etaf-browser--call etaf-browser--canvas 'load-html html base-url))
      (etaf-browser--refresh-chrome))
    buf))

(defun etaf-browser-goto (url-or-query)
  "Navigate the current `etaf-browser' buffer to URL-OR-QUERY."
  (interactive
   (list (read-string "Go to URL or search: " nil 'etaf-browser--url-history)))
  (etaf-browser--ensure-buffer)
  (let ((url (etaf-browser--normalize-target url-or-query)))
    (setq etaf-browser--url url
          etaf-browser--find-query nil
          etaf-browser--find-found nil)
    (etaf-browser--update-buffer-name)
    (if etaf-browser--canvas
        (etaf-browser--call etaf-browser--canvas 'load-url url)
      (etaf-browser--render-unavailable-notice url))
    (etaf-browser--refresh-chrome)
    url))

(defun etaf-browser-edit-url ()
  "Edit the current page's URL in the minibuffer and navigate to it."
  (interactive)
  (etaf-browser--ensure-buffer)
  (let ((next (read-string "URL: " etaf-browser--url 'etaf-browser--url-history)))
    (unless (string-empty-p (string-trim next))
      (etaf-browser-goto next))))

(defun etaf-browser-back ()
  "Navigate backward in the current browser buffer's history."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--call etaf-browser--canvas 'back))

(defun etaf-browser-forward ()
  "Navigate forward in the current browser buffer's history."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--call etaf-browser--canvas 'forward))

(defun etaf-browser-reload ()
  "Reload the current web page."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--call etaf-browser--canvas 'reload))

(defun etaf-browser-stop ()
  "Stop loading the current web page."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--call etaf-browser--canvas 'stop))

;; ---------------------------------------------------------------------------
;; Focus Switching, Scrolling, Zoom, Find & JS Evaluation
;; ---------------------------------------------------------------------------

(defun etaf-browser-focus-web ()
  "Hand OS keyboard focus to the native WebView for page typing and IME."
  (interactive)
  (etaf-browser--ensure-buffer)
  (when (etaf-browser--call etaf-browser--canvas 'focus t)
    (setq etaf-browser--web-focused t)
    (etaf-browser--refresh-chrome)
    t))

(defun etaf-browser-focus-emacs ()
  "Return OS keyboard focus from the native WebView back to Emacs."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--call etaf-browser--canvas 'focus nil)
  (setq etaf-browser--web-focused nil)
  (etaf-browser--refresh-chrome)
  t)

(defun etaf-browser-eval-js (script &optional callback)
  "Evaluate JavaScript SCRIPT asynchronously in the current browser buffer.
When CALLBACK is non-nil, call `(funcall CALLBACK OK VALUE)' once done."
  (etaf-browser--ensure-buffer)
  (unless (stringp script)
    (signal 'etaf-browser-error (list (format "Expected JS string: %S" script))))
  (when etaf-browser--canvas
    (let ((id (cl-incf etaf-browser--js-seq)))
      (when (functionp callback)
        (unless (hash-table-p etaf-browser--js-callbacks)
          (setq etaf-browser--js-callbacks (make-hash-table :test #'eql)))
        (puthash id callback etaf-browser--js-callbacks))
      (etaf-browser--call etaf-browser--canvas 'eval-js id script)
      id)))

(defun etaf-browser-scroll-down (&optional pixels)
  "Scroll the current web page down by PIXELS.
Defaults to `etaf-browser-scroll-step'."
  (interactive "P")
  (etaf-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) etaf-browser-scroll-step)))
    (etaf-browser-eval-js (format "window.scrollBy(0, %d);" dy))))

(defun etaf-browser-scroll-up (&optional pixels)
  "Scroll the current web page up by PIXELS.
Defaults to `etaf-browser-scroll-step'."
  (interactive "P")
  (etaf-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) etaf-browser-scroll-step)))
    (etaf-browser-eval-js (format "window.scrollBy(0, %d);" (- dy)))))

(defun etaf-browser-scroll-page-down ()
  "Scroll the current web page down by one viewport page."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser-eval-js "window.scrollBy(0, Math.round(window.innerHeight * 0.85));"))

(defun etaf-browser-scroll-page-up ()
  "Scroll the current web page up by one viewport page."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser-eval-js "window.scrollBy(0, -Math.round(window.innerHeight * 0.85));"))

(defun etaf-browser-scroll-top ()
  "Scroll to the top of the current web page."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser-eval-js "window.scrollTo(0, 0);"))

(defun etaf-browser-scroll-bottom ()
  "Scroll to the bottom of the current web page."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser-eval-js
   "window.scrollTo(0, Math.max(document.body.scrollHeight, document.documentElement.scrollHeight));"))

(defun etaf-browser--apply-zoom (factor)
  "Clamp and apply zoom FACTOR to the current browser buffer."
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (setq etaf-browser--zoom z)
    (etaf-browser--call etaf-browser--canvas 'set-zoom z)
    (etaf-browser--refresh-chrome)
    z))

(defun etaf-browser-zoom-in ()
  "Increase the current web page zoom level."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--apply-zoom (+ etaf-browser--zoom etaf-browser-zoom-step)))

(defun etaf-browser-zoom-out ()
  "Decrease the current web page zoom level."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--apply-zoom (- etaf-browser--zoom etaf-browser-zoom-step)))

(defun etaf-browser-zoom-reset ()
  "Reset the current web page zoom level to 100%."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser--apply-zoom 1.0))

(defun etaf-browser-find (query &optional backward)
  "Find QUERY inside the current web page (reverse when BACKWARD is non-nil)."
  (interactive
   (list (read-string "Find in page: " etaf-browser--find-query 'etaf-browser--find-history)
         nil))
  (etaf-browser--ensure-buffer)
  (if (or (null query) (string-empty-p query))
      (etaf-browser-find-clear)
    (setq etaf-browser--find-query query
          etaf-browser--find-found 'pending)
    (etaf-browser--call etaf-browser--canvas 'find query (and backward t) nil)
    (etaf-browser--refresh-chrome)
    t))

(defun etaf-browser-find-backward (query)
  "Find QUERY backward inside the current web page."
  (interactive
   (list (read-string "Find backward in page: "
                      etaf-browser--find-query 'etaf-browser--find-history)))
  (etaf-browser-find query t))

(defun etaf-browser-find-next ()
  "Jump to the next occurrence of the active in-page search."
  (interactive)
  (etaf-browser--ensure-buffer)
  (if (and (stringp etaf-browser--find-query)
           (not (string-empty-p etaf-browser--find-query)))
      (etaf-browser-find etaf-browser--find-query nil)
    (call-interactively #'etaf-browser-find)))

(defun etaf-browser-find-previous ()
  "Jump to the previous occurrence of the active in-page search."
  (interactive)
  (etaf-browser--ensure-buffer)
  (if (and (stringp etaf-browser--find-query)
           (not (string-empty-p etaf-browser--find-query)))
      (etaf-browser-find etaf-browser--find-query t)
    (call-interactively #'etaf-browser-find-backward)))

(defun etaf-browser-find-clear ()
  "Clear active in-page search highlight and return focus to Emacs."
  (interactive)
  (etaf-browser--ensure-buffer)
  (setq etaf-browser--find-query nil
        etaf-browser--find-found nil)
  (etaf-browser--call etaf-browser--canvas 'find-clear)
  (etaf-browser-focus-emacs)
  t)

;; ---------------------------------------------------------------------------
;; Clipboard, External Handoff, State & Close
;; ---------------------------------------------------------------------------

(defun etaf-browser-copy-url ()
  "Copy the current page's URL to the Emacs kill ring."
  (interactive)
  (etaf-browser--ensure-buffer)
  (let ((u (or etaf-browser--url "")))
    (when (string-empty-p u)
      (user-error "No URL in current browser buffer"))
    (kill-new u)
    (message "Copied URL: %s" u)
    u))

(defun etaf-browser-copy-selection ()
  "Copy the currently selected text from the web page to the Emacs kill ring."
  (interactive)
  (etaf-browser--ensure-buffer)
  (etaf-browser-eval-js
   "(window.getSelection ? window.getSelection().toString() : '')"
   (lambda (ok val)
     (if (and ok (stringp val) (not (string-empty-p val)))
         (progn
           (kill-new val)
           (message "Copied %d chars from web page" (length val)))
       (message "No selection in web page")))))

(defun etaf-browser-open-external ()
  "Open the current page's URL in the external system browser."
  (interactive)
  (etaf-browser--ensure-buffer)
  (let ((u (or etaf-browser--url "")))
    (when (string-empty-p u)
      (user-error "No URL in current browser buffer"))
    (if (functionp etaf-browser-external-browser-function)
        (funcall etaf-browser-external-browser-function u)
      (browse-url u))
    u))

(defun etaf-browser-state (&optional buffer)
  "Return a detached status plist for `etaf-browser' BUFFER.
BUFFER defaults to the current buffer."
  (let ((buf (or buffer (current-buffer))))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (signal 'etaf-browser-error (list (format "Buffer is not live: %S" buf))))
    (with-current-buffer buf
      (unless (derived-mode-p 'etaf-browser-mode)
        (signal 'etaf-browser-error '("Not an etaf-browser buffer")))
      (let* ((cv etaf-browser--canvas)
             (live (and cv (egfx-live-p cv)))
             (info (and live (egfx-canvas-info cv))))
        (list :url (or etaf-browser--url "")
              :title (or etaf-browser--title "")
              :loading (and etaf-browser--loading t)
              :progress (float (or etaf-browser--progress 0.0))
              :can-back (and etaf-browser--can-back t)
              :can-forward (and etaf-browser--can-forward t)
              :zoom (float (or etaf-browser--zoom 1.0))
              :web-focused (and etaf-browser--web-focused t)
              :find-query etaf-browser--find-query
              :find-found etaf-browser--find-found
              :engine (etaf-browser--engine-symbol)
              :backend (and info (plist-get info :backend))
              :live (and live t))))))

(defun etaf-browser-close ()
  "Close the current `etaf-browser' buffer and release its native WebView."
  (interactive)
  (etaf-browser--ensure-buffer)
  (kill-buffer (current-buffer))
  t)

(defun etaf-browser-close-all ()
  "Close all live `etaf-browser' buffers."
  (interactive)
  (let ((count 0))
    (dolist (buf (copy-sequence (buffer-list)))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf (derived-mode-p 'etaf-browser-mode)))
        (kill-buffer buf)
        (cl-incf count)))
    count))

(provide 'etaf-browser-app)
;;; etaf-browser-app.el ends here
