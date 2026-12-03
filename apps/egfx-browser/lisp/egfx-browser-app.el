;;; egfx-browser-app.el --- Minimalist cross-platform native WebView browser in Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Buffer lifecycle, URL/search normalization, compact `header-line-format',
;; Emacs/Web dual-mode focus switching, keyboard navigation, zoom, in-page
;; find, async JavaScript evaluation, and `target="_blank"' new-buffer
;; handling for `egfx-browser'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'egfx)
(require 'egfx-browser-backend)

(define-error 'egfx-browser-error "egfx-browser error")

(defgroup egfx-browser nil
  "Minimalist cross-platform native WebView browser inside Emacs."
  :group 'applications
  :prefix "egfx-browser-")

(defcustom egfx-browser-home-url "https://duckduckgo.com/"
  "Default URL opened when `egfx-browser-open' is invoked with no target."
  :type 'string
  :group 'egfx-browser)

(defcustom egfx-browser-search-url-format "https://duckduckgo.com/?q=%s"
  "URL template containing `%s' used when navigating to a plain search query."
  :type 'string
  :group 'egfx-browser)

(defcustom egfx-browser-profile-directory
  (expand-file-name "egfx-browser/profile" user-emacs-directory)
  "Local directory storing persistent cookies and site data for `egfx-browser'."
  :type 'directory
  :group 'egfx-browser)

(defcustom egfx-browser-zoom-step 0.1
  "Zoom step applied by `egfx-browser-zoom-in' and `egfx-browser-zoom-out'."
  :type 'number
  :group 'egfx-browser)

(defcustom egfx-browser-scroll-step 80
  "Vertical scroll step in CSS pixels for line scrolling commands."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-external-browser-function nil
  "URL opener for `egfx-browser-open-external', or nil for `browse-url'."
  :type '(choice (const :tag "Default (`browse-url')" nil) function)
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-local state & history
;; ---------------------------------------------------------------------------

(defvar egfx-browser--url-history nil
  "Minibuffer history of URLs and search queries entered in `egfx-browser'.")

(defvar egfx-browser--find-history nil
  "Minibuffer history of in-page search strings in `egfx-browser'.")

(defvar-local egfx-browser--canvas nil
  "Live `egfx-canvas' hosting the native WebView for this buffer.")

(defvar-local egfx-browser--url ""
  "Current URL displayed in this browser buffer.")

(defvar-local egfx-browser--title ""
  "Current document title for this browser buffer.")

(defvar-local egfx-browser--loading nil
  "Non-nil while the WebView is currently loading.")

(defvar-local egfx-browser--progress 0.0
  "Current page load progress in 0.0..1.0.")

(defvar-local egfx-browser--can-back nil
  "Non-nil when backward navigation history is available.")

(defvar-local egfx-browser--can-forward nil
  "Non-nil when forward navigation history is available.")

(defvar-local egfx-browser--zoom 1.0
  "Current page zoom factor.")

(defvar-local egfx-browser--web-focused nil
  "Non-nil when native OS keyboard focus currently resides in the WebView.")

(defvar-local egfx-browser--find-query nil
  "Current active in-page find query string, or nil.")

(defvar-local egfx-browser--find-found nil
  "Match status of the latest in-page find (`t', `nil', or `pending').")

(defvar-local egfx-browser--js-seq 0
  "Monotonic request counter for asynchronous JavaScript evaluation.")

(defvar-local egfx-browser--js-callbacks nil
  "Hash table mapping pending JS request IDs to completion callbacks.")

;; ---------------------------------------------------------------------------
;; URL / Search Normalization & Buffer Naming
;; ---------------------------------------------------------------------------

(defun egfx-browser--normalize-target (input)
  "Normalize user INPUT into a navigable URL string.
Accepts explicit schemes (`http://', `https://', `file://', `about:',
`data:'), existing local file paths, bare hostnames (`example.com',
`localhost:8080'), or plain search queries."
  (let ((s (string-trim (or input ""))))
    (cond
     ((string-empty-p s)
      egfx-browser-home-url)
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
      (format egfx-browser-search-url-format (url-hexify-string s))))))

(defun egfx-browser--truncate (str max-len)
  "Truncate STR to MAX-LEN characters with an ellipsis if longer."
  (let ((s (or str "")))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

(defun egfx-browser--short-host (url)
  "Extract a readable short host or label from URL."
  (cond
   ((or (null url) (string-empty-p url)) "New Tab")
   ((string-match "\\`https?://\\(?:www\\.\\)?\\([^/:?#]+\\)" url)
    (match-string 1 url))
   ((string-prefix-p "file://" url)
    (file-name-nondirectory (substring url 7)))
   (t (egfx-browser--truncate url 24))))

(defun egfx-browser--update-buffer-name ()
  "Update the current browser buffer name from page title or host."
  (when (derived-mode-p 'egfx-browser-mode)
    (let* ((label (if (and (stringp egfx-browser--title)
                           (not (string-empty-p (string-trim egfx-browser--title))))
                      (egfx-browser--truncate (string-trim egfx-browser--title) 32)
                    (egfx-browser--short-host egfx-browser--url)))
           (want (format "*Browser: %s*" label)))
      (unless (string= (buffer-name) want)
        (rename-buffer (generate-new-buffer-name want))))))

(defun egfx-browser--header-line ()
  "Render the compact theme-native `header-line-format' string."
  (let* ((badge (if egfx-browser--web-focused
                    (propertize " WEB " 'face '(:inherit success :weight bold :inverse-video t))
                  (propertize " EMACS " 'face '(:inherit shadow :weight bold))))
         (back (propertize "←" 'face (if egfx-browser--can-back 'default 'shadow)))
         (fwd  (propertize "→" 'face (if egfx-browser--can-forward 'default 'shadow)))
         (spin (if egfx-browser--loading
                   (propertize
                    (format " %d%%" (min 99 (max 1 (round (* 100.0 (or egfx-browser--progress 0.0))))))
                    'face 'warning)
                 ""))
         (title (if (and (stringp egfx-browser--title)
                         (not (string-empty-p egfx-browser--title)))
                    (propertize (egfx-browser--truncate egfx-browser--title 40) 'face 'bold)
                  (propertize (egfx-browser--short-host egfx-browser--url) 'face 'bold)))
         (url-part (if (and (stringp egfx-browser--url)
                            (not (string-empty-p egfx-browser--url)))
                       (concat (propertize " · " 'face 'shadow)
                               (propertize (egfx-browser--truncate egfx-browser--url 64) 'face 'shadow))
                     ""))
         (zoom-part (if (and (numberp egfx-browser--zoom)
                             (> (abs (- egfx-browser--zoom 1.0)) 0.01))
                        (propertize (format " [%d%%]" (round (* 100.0 egfx-browser--zoom)))
                                    'face 'shadow)
                      ""))
         (find-part (if (and (stringp egfx-browser--find-query)
                             (not (string-empty-p egfx-browser--find-query)))
                        (propertize
                         (format " [/%s%s]"
                                 (egfx-browser--truncate egfx-browser--find-query 20)
                                 (if (eq egfx-browser--find-found nil) " 0" ""))
                         'face (if (eq egfx-browser--find-found nil) 'error 'match))
                      "")))
    (concat " " badge " " back " " fwd spin "  " title url-part zoom-part find-part)))

(defun egfx-browser--refresh-chrome ()
  "Force `header-line' redraw for the current browser buffer."
  (when (derived-mode-p 'egfx-browser-mode)
    (force-mode-line-update)))

(defun egfx-browser--ensure-buffer ()
  "Signal `egfx-browser-error' unless current buffer uses `egfx-browser-mode'."
  (unless (derived-mode-p 'egfx-browser-mode)
    (signal 'egfx-browser-error '("Not in an egfx-browser buffer"))))

;; ---------------------------------------------------------------------------
;; Native event handling (<1ms OS pipe from WebView)
;; ---------------------------------------------------------------------------

(defun egfx-browser--handle-native-event (buffer ev)
  "Handle custom native WebView event EV targeting BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('nav-changed
         (let ((u (plist-get ev :url)))
           (when (and (stringp u) (not (string-empty-p u)))
             (setq egfx-browser--url u)))
         (setq egfx-browser--loading (and (plist-get ev :loading) t)
               egfx-browser--progress (float (or (plist-get ev :progress) 0.0))
               egfx-browser--can-back (and (plist-get ev :can-back) t)
               egfx-browser--can-forward (and (plist-get ev :can-forward) t))
         (egfx-browser--update-buffer-name)
         (egfx-browser--refresh-chrome))
        ('title-changed
         (let ((ttl (or (plist-get ev :title) "")))
           (setq egfx-browser--title ttl)
           (egfx-browser--update-buffer-name)
           (egfx-browser--refresh-chrome)))
        ('focus-changed
         (setq egfx-browser--web-focused (and (plist-get ev :focused) t))
         (egfx-browser--refresh-chrome))
        ('new-window
         (let ((u (plist-get ev :url)))
           (when (and (stringp u) (not (string-empty-p u)))
             (egfx-browser-open u))))
        ('js-result
         (let* ((id (plist-get ev :id))
                (ok (and (plist-get ev :ok) t))
                (val (or (plist-get ev :value) ""))
                (cb (and (hash-table-p egfx-browser--js-callbacks)
                         (gethash id egfx-browser--js-callbacks))))
           (when (hash-table-p egfx-browser--js-callbacks)
             (remhash id egfx-browser--js-callbacks))
           (when (functionp cb)
             (funcall cb ok val))))
        ('find-result
         (setq egfx-browser--find-found (and (plist-get ev :found) t))
         (egfx-browser--refresh-chrome))))))

;; ---------------------------------------------------------------------------
;; Keymap & Major Mode
;; ---------------------------------------------------------------------------

(defvar egfx-browser-mode-map
  (let ((map (make-sparse-keymap)))
    ;; Focus switching (Emacs mode <-> Native WebView mode)
    (define-key map (kbd "i") #'egfx-browser-focus-web)
    (define-key map (kbd "RET") #'egfx-browser-focus-web)
    (define-key map (kbd "<escape>") #'egfx-browser-focus-emacs)
    ;; Navigation
    (define-key map (kbd "o") #'egfx-browser-goto)
    (define-key map (kbd "O") #'egfx-browser-edit-url)
    (define-key map (kbd "t") #'egfx-browser-open)
    (define-key map (kbd "l") #'egfx-browser-back)
    (define-key map (kbd "r") #'egfx-browser-forward)
    (define-key map (kbd "M-<left>") #'egfx-browser-back)
    (define-key map (kbd "M-<right>") #'egfx-browser-forward)
    (define-key map (kbd "g") #'egfx-browser-reload)
    (define-key map (kbd "S") #'egfx-browser-stop)
    ;; Scrolling (works seamlessly while focus stays in Emacs)
    (define-key map (kbd "n") #'egfx-browser-scroll-down)
    (define-key map (kbd "p") #'egfx-browser-scroll-up)
    (define-key map (kbd "j") #'egfx-browser-scroll-down)
    (define-key map (kbd "k") #'egfx-browser-scroll-up)
    (define-key map (kbd "SPC") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "DEL") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "S-SPC") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "<") #'egfx-browser-scroll-top)
    (define-key map (kbd ">") #'egfx-browser-scroll-bottom)
    ;; Zoom
    (define-key map (kbd "+") #'egfx-browser-zoom-in)
    (define-key map (kbd "=") #'egfx-browser-zoom-in)
    (define-key map (kbd "-") #'egfx-browser-zoom-out)
    (define-key map (kbd "0") #'egfx-browser-zoom-reset)
    ;; In-page find
    (define-key map (kbd "/") #'egfx-browser-find)
    (define-key map (kbd "C-s") #'egfx-browser-find)
    (define-key map (kbd "?") #'egfx-browser-find-backward)
    (define-key map (kbd "C-r") #'egfx-browser-find-backward)
    (define-key map (kbd "N") #'egfx-browser-find-next)
    (define-key map (kbd "P") #'egfx-browser-find-previous)
    (define-key map (kbd "C-g") #'egfx-browser-find-clear)
    ;; Copy / External / Close
    (define-key map (kbd "w") #'egfx-browser-copy-url)
    (define-key map (kbd "W") #'egfx-browser-copy-selection)
    (define-key map (kbd "&") #'egfx-browser-open-external)
    (define-key map (kbd "q") #'egfx-browser-close)
    (define-key map (kbd "Q") #'egfx-browser-close-all)
    map)
  "Keymap active in `egfx-browser-mode' buffers.")

(defun egfx-browser--on-minibuffer-setup ()
  "Ensure Emacs owns OS keyboard focus whenever a minibuffer activates."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'egfx-browser-mode)
                   egfx-browser--canvas
                   (egfx-live-p egfx-browser--canvas)
                   (or egfx-browser--web-focused
                       (egfx-browser--call egfx-browser--canvas 'focused-p)))
          (egfx-browser--call egfx-browser--canvas 'focus nil)
          (setq egfx-browser--web-focused nil)
          (egfx-browser--refresh-chrome))))))

(defun egfx-browser--on-kill-buffer ()
  "Release native WebView and pending JS callbacks when buffer is killed."
  (when (hash-table-p egfx-browser--js-callbacks)
    (clrhash egfx-browser--js-callbacks))
  (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
    (ignore-errors (egfx-close egfx-browser--canvas)))
  (setq egfx-browser--canvas nil
        egfx-browser--web-focused nil)
  (let ((me (current-buffer))
        (any-other nil))
    (dolist (buf (buffer-list))
      (when (and (not (eq buf me))
                 (buffer-live-p buf)
                 (with-current-buffer buf (derived-mode-p 'egfx-browser-mode)))
        (setq any-other t)))
    (unless any-other
      (remove-hook 'minibuffer-setup-hook #'egfx-browser--on-minibuffer-setup))))

(define-derived-mode egfx-browser-mode special-mode "Browser"
  "Major mode for native cross-platform WebView browser buffers.
Preserves Emacs `mode-line' and Emacs keyboard focus by default.  Click
inside the web page or press `i' / `RET' to type directly into the page;
press `ESC' or `C-g' to return keyboard focus to Emacs."
  (setq-local buffer-read-only t)
  (setq-local cursor-type nil)
  (setq-local truncate-lines t)
  (setq-local header-line-format '(:eval (egfx-browser--header-line)))
  (setq-local egfx-browser--js-callbacks (make-hash-table :test #'eql))
  (add-hook 'minibuffer-setup-hook #'egfx-browser--on-minibuffer-setup)
  (add-hook 'kill-buffer-hook #'egfx-browser--on-kill-buffer nil t))

;; ---------------------------------------------------------------------------
;; Diagnostic & Availability API
;; ---------------------------------------------------------------------------

(defun egfx-browser-available-p (&optional frame)
  "Return non-nil when native WebView hosting is available on FRAME."
  (egfx-browser--native-ready-p frame))

(defun egfx-browser-doctor ()
  "Display an interactive diagnostic report for `egfx-browser'."
  (interactive)
  (let* ((mod-path (egfx-browser--discover-module-path))
         (mod-loaded (and (egfx-browser--load-module) t))
         (engine (egfx-browser--engine-symbol))
         (container-ok (egfx-available-p 'native-container))
         (ready (egfx-browser-available-p))
         (info (list :ready ready
                     :engine engine
                     :egfx-native-container container-ok
                     :module-loaded mod-loaded
                     :module-path mod-path
                     :profile-directory egfx-browser-profile-directory))
         (lines
          (list
           "egfx-browser Diagnostic Report"
           "=============================="
           (format "Status:                 %s" (if ready "ready" "unavailable"))
           (format "WebView engine:         %s" engine)
           (format "egfx native-container:  %s" (if container-ok "ready" "unavailable"))
           (format "Module loaded:          %s" (if mod-loaded "yes" "no"))
           (format "Module path:            %s" (or mod-path "(not built)"))
           (format "Profile directory:      %s" egfx-browser-profile-directory))))
    (when (called-interactively-p 'any)
      (if noninteractive
          (princ (concat (mapconcat #'identity lines "\n") "\n"))
        (with-current-buffer (get-buffer-create "*egfx-browser-doctor*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n"))
          (special-mode)
          (goto-char (point-min))
          (display-buffer (current-buffer)))))
    info))

;; ---------------------------------------------------------------------------
;; Buffer Creation & Navigation API
;; ---------------------------------------------------------------------------

(defun egfx-browser--render-unavailable-notice (url)
  "Insert a clear diagnostic notice when native WebView hosting is unavailable."
  (let ((inhibit-read-only t)
        (pkg-root (directory-file-name
                   (or (egfx-browser--package-root) "apps/egfx-browser"))))
    (erase-buffer)
    (insert "\n  Native WebView backend is not available in this Emacs session.\n\n")
    (insert (format "  Target URL:  %s\n" (or url "")))
    (insert (format "  Display:     %s\n" (if (display-graphic-p) (window-system) "tty")))
    (insert (format "  Engine:      %s\n" (egfx-browser--engine-symbol)))
    (insert (format "  egfx host:   %s\n\n" (if (egfx-available-p 'native-container) "ready" "unavailable")))
    (insert "  To enable native browsing:\n")
    (insert (format "    1. Install prebuilt binaries (`M-x etaf-install') or build locally: make -C %s/native\n" pkg-root))
    (insert "    2. Run inside GUI Emacs (macOS WKWebView, Linux WebKitGTK, or Windows WebView2).\n")
    (insert "    3. Press `&' to open this URL in your external browser, or `q' to close.\n")
    (goto-char (point-min))))

(defun egfx-browser--create-buffer (initial-url other-window)
  "Create, display, and mount a new `egfx-browser-mode' buffer for INITIAL-URL."
  (let* ((buf (generate-new-buffer
               (format "*Browser: %s*" (egfx-browser--short-host initial-url))))
         (win (if other-window
                  (display-buffer buf '(display-buffer-pop-up-window))
                (progn
                  (switch-to-buffer buf)
                  (selected-window)))))
    (with-current-buffer buf
      (egfx-browser-mode)
      (setq egfx-browser--url (or initial-url "")
            egfx-browser--title ""
            egfx-browser--zoom 1.0)
      (let ((cv (egfx-browser--mount-canvas
                 win
                 egfx-browser-profile-directory
                 (lambda (ev) (egfx-browser--handle-native-event buf ev)))))
        (setq egfx-browser--canvas cv)
        (unless cv
          (egfx-browser--render-unavailable-notice initial-url)))
      (egfx-browser--refresh-chrome))
    buf))

(defun egfx-browser-open (&optional url-or-query other-window)
  "Open URL-OR-QUERY in a new native `egfx-browser' buffer and return it.
When URL-OR-QUERY is nil or empty, opens `egfx-browser-home-url'.
With OTHER-WINDOW non-nil, displays the buffer in another window."
  (interactive
   (list (read-string "URL or search: " nil 'egfx-browser--url-history
                      egfx-browser-home-url)
         current-prefix-arg))
  (let* ((url (egfx-browser--normalize-target url-or-query))
         (buf (egfx-browser--create-buffer url other-window)))
    (with-current-buffer buf
      (when egfx-browser--canvas
        (egfx-browser--call egfx-browser--canvas 'load-url url)))
    buf))

(cl-defun egfx-browser-open-html (html &key (title nil) (base-url nil) (other-window nil))
  "Open raw HTML string in a new native `egfx-browser' buffer and return it.
Optional TITLE initializes the buffer title, BASE-URL resolves relative
assets, and OTHER-WINDOW displays in another window."
  (unless (stringp html)
    (signal 'egfx-browser-error (list (format "Expected HTML string: %S" html))))
  (let* ((url (or base-url "about:blank"))
         (buf (egfx-browser--create-buffer url other-window)))
    (with-current-buffer buf
      (when (and (stringp title) (not (string-empty-p title)))
        (setq egfx-browser--title title)
        (egfx-browser--update-buffer-name))
      (when egfx-browser--canvas
        (egfx-browser--call egfx-browser--canvas 'load-html html base-url))
      (egfx-browser--refresh-chrome))
    buf))

(defun egfx-browser-goto (url-or-query)
  "Navigate the current `egfx-browser' buffer to URL-OR-QUERY."
  (interactive
   (list (read-string "Go to URL or search: " nil 'egfx-browser--url-history)))
  (egfx-browser--ensure-buffer)
  (let ((url (egfx-browser--normalize-target url-or-query)))
    (setq egfx-browser--url url
          egfx-browser--find-query nil
          egfx-browser--find-found nil)
    (egfx-browser--update-buffer-name)
    (if egfx-browser--canvas
        (egfx-browser--call egfx-browser--canvas 'load-url url)
      (egfx-browser--render-unavailable-notice url))
    (egfx-browser--refresh-chrome)
    url))

(defun egfx-browser-edit-url ()
  "Edit the current page's URL in the minibuffer and navigate to it."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((next (read-string "URL: " egfx-browser--url 'egfx-browser--url-history)))
    (unless (string-empty-p (string-trim next))
      (egfx-browser-goto next))))

(defun egfx-browser-back ()
  "Navigate backward in the current browser buffer's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--call egfx-browser--canvas 'back))

(defun egfx-browser-forward ()
  "Navigate forward in the current browser buffer's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--call egfx-browser--canvas 'forward))

(defun egfx-browser-reload ()
  "Reload the current web page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--call egfx-browser--canvas 'reload))

(defun egfx-browser-stop ()
  "Stop loading the current web page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--call egfx-browser--canvas 'stop))

;; ---------------------------------------------------------------------------
;; Focus Switching, Scrolling, Zoom, Find & JS Evaluation
;; ---------------------------------------------------------------------------

(defun egfx-browser-focus-web ()
  "Hand OS keyboard focus to the native WebView for page typing and IME."
  (interactive)
  (egfx-browser--ensure-buffer)
  (when (egfx-browser--call egfx-browser--canvas 'focus t)
    (setq egfx-browser--web-focused t)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser-focus-emacs ()
  "Return OS keyboard focus from the native WebView back to Emacs."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--call egfx-browser--canvas 'focus nil)
  (setq egfx-browser--web-focused nil)
  (egfx-browser--refresh-chrome)
  t)

(defun egfx-browser-eval-js (script &optional callback)
  "Evaluate JavaScript SCRIPT asynchronously in the current browser buffer.
When CALLBACK is non-nil, call `(funcall CALLBACK OK VALUE)' once done."
  (egfx-browser--ensure-buffer)
  (unless (stringp script)
    (signal 'egfx-browser-error (list (format "Expected JS string: %S" script))))
  (when egfx-browser--canvas
    (let ((id (cl-incf egfx-browser--js-seq)))
      (when (functionp callback)
        (unless (hash-table-p egfx-browser--js-callbacks)
          (setq egfx-browser--js-callbacks (make-hash-table :test #'eql)))
        (puthash id callback egfx-browser--js-callbacks))
      (egfx-browser--call egfx-browser--canvas 'eval-js id script)
      id)))

(defun egfx-browser-scroll-down (&optional pixels)
  "Scroll the current web page down by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (egfx-browser-eval-js (format "window.scrollBy(0, %d);" dy))))

(defun egfx-browser-scroll-up (&optional pixels)
  "Scroll the current web page up by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (egfx-browser-eval-js (format "window.scrollBy(0, %d);" (- dy)))))

(defun egfx-browser-scroll-page-down ()
  "Scroll the current web page down by one viewport page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js "window.scrollBy(0, Math.round(window.innerHeight * 0.85));"))

(defun egfx-browser-scroll-page-up ()
  "Scroll the current web page up by one viewport page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js "window.scrollBy(0, -Math.round(window.innerHeight * 0.85));"))

(defun egfx-browser-scroll-top ()
  "Scroll to the top of the current web page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js "window.scrollTo(0, 0);"))

(defun egfx-browser-scroll-bottom ()
  "Scroll to the bottom of the current web page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "window.scrollTo(0, Math.max(document.body.scrollHeight, document.documentElement.scrollHeight));"))

(defun egfx-browser--apply-zoom (factor)
  "Clamp and apply zoom FACTOR to the current browser buffer."
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (setq egfx-browser--zoom z)
    (egfx-browser--call egfx-browser--canvas 'set-zoom z)
    (egfx-browser--refresh-chrome)
    z))

(defun egfx-browser-zoom-in ()
  "Increase the current web page zoom level."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--apply-zoom (+ egfx-browser--zoom egfx-browser-zoom-step)))

(defun egfx-browser-zoom-out ()
  "Decrease the current web page zoom level."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--apply-zoom (- egfx-browser--zoom egfx-browser-zoom-step)))

(defun egfx-browser-zoom-reset ()
  "Reset the current web page zoom level to 100%."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--apply-zoom 1.0))

(defun egfx-browser-find (query &optional backward)
  "Find QUERY inside the current web page (reverse when BACKWARD is non-nil)."
  (interactive
   (list (read-string "Find in page: " egfx-browser--find-query 'egfx-browser--find-history)
         nil))
  (egfx-browser--ensure-buffer)
  (if (or (null query) (string-empty-p query))
      (egfx-browser-find-clear)
    (setq egfx-browser--find-query query
          egfx-browser--find-found 'pending)
    (egfx-browser--call egfx-browser--canvas 'find query (and backward t) nil)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser-find-backward (query)
  "Find QUERY backward inside the current web page."
  (interactive
   (list (read-string "Find backward in page: "
                      egfx-browser--find-query 'egfx-browser--find-history)))
  (egfx-browser-find query t))

(defun egfx-browser-find-next ()
  "Jump to the next occurrence of the active in-page search."
  (interactive)
  (egfx-browser--ensure-buffer)
  (if (and (stringp egfx-browser--find-query)
           (not (string-empty-p egfx-browser--find-query)))
      (egfx-browser-find egfx-browser--find-query nil)
    (call-interactively #'egfx-browser-find)))

(defun egfx-browser-find-previous ()
  "Jump to the previous occurrence of the active in-page search."
  (interactive)
  (egfx-browser--ensure-buffer)
  (if (and (stringp egfx-browser--find-query)
           (not (string-empty-p egfx-browser--find-query)))
      (egfx-browser-find egfx-browser--find-query t)
    (call-interactively #'egfx-browser-find-backward)))

(defun egfx-browser-find-clear ()
  "Clear active in-page search highlight and return focus to Emacs."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--find-query nil
        egfx-browser--find-found nil)
  (egfx-browser--call egfx-browser--canvas 'find-clear)
  (egfx-browser-focus-emacs)
  t)

;; ---------------------------------------------------------------------------
;; Clipboard, External Handoff, State & Close
;; ---------------------------------------------------------------------------

(defun egfx-browser-copy-url ()
  "Copy the current page's URL to the Emacs kill ring."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((u (or egfx-browser--url "")))
    (when (string-empty-p u)
      (user-error "No URL in current browser buffer"))
    (kill-new u)
    (message "Copied URL: %s" u)
    u))

(defun egfx-browser-copy-selection ()
  "Copy the currently selected text from the web page to the Emacs kill ring."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "(window.getSelection ? window.getSelection().toString() : '')"
   (lambda (ok val)
     (if (and ok (stringp val) (not (string-empty-p val)))
         (progn
           (kill-new val)
           (message "Copied %d chars from web page" (length val)))
       (message "No selection in web page")))))

(defun egfx-browser-open-external ()
  "Open the current page's URL in the external system browser."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((u (or egfx-browser--url "")))
    (when (string-empty-p u)
      (user-error "No URL in current browser buffer"))
    (if (functionp egfx-browser-external-browser-function)
        (funcall egfx-browser-external-browser-function u)
      (browse-url u))
    u))

(defun egfx-browser-state (&optional buffer)
  "Return a detached status plist for `egfx-browser' BUFFER.
BUFFER defaults to the current buffer."
  (let ((buf (or buffer (current-buffer))))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (signal 'egfx-browser-error (list (format "Buffer is not live: %S" buf))))
    (with-current-buffer buf
      (unless (derived-mode-p 'egfx-browser-mode)
        (signal 'egfx-browser-error '("Not an egfx-browser buffer")))
      (let* ((cv egfx-browser--canvas)
             (live (and cv (egfx-live-p cv)))
             (info (and live (egfx-canvas-info cv))))
        (list :url (or egfx-browser--url "")
              :title (or egfx-browser--title "")
              :loading (and egfx-browser--loading t)
              :progress (float (or egfx-browser--progress 0.0))
              :can-back (and egfx-browser--can-back t)
              :can-forward (and egfx-browser--can-forward t)
              :zoom (float (or egfx-browser--zoom 1.0))
              :web-focused (and egfx-browser--web-focused t)
              :find-query egfx-browser--find-query
              :find-found egfx-browser--find-found
              :engine (egfx-browser--engine-symbol)
              :backend (and info (plist-get info :backend))
              :live (and live t))))))

(defun egfx-browser-close ()
  "Close the current `egfx-browser' buffer and release its native WebView."
  (interactive)
  (egfx-browser--ensure-buffer)
  (kill-buffer (current-buffer))
  t)

(defun egfx-browser-close-all ()
  "Close all live `egfx-browser' buffers."
  (interactive)
  (let ((count 0))
    (dolist (buf (copy-sequence (buffer-list)))
      (when (and (buffer-live-p buf)
                 (with-current-buffer buf (derived-mode-p 'egfx-browser-mode)))
        (kill-buffer buf)
        (cl-incf count)))
    count))

(provide 'egfx-browser-app)
;;; egfx-browser-app.el ends here
