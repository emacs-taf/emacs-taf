;;; etaf-web-fetch.el --- URL normalization, charset decoding & async HTTP fetch -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Customization options, URL normalization, cache path helpers, HTML charset
;; decoding, and non-blocking asynchronous HTTP(S) retrieval (`curl' primary
;; with `url-retrieve' fallback) for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'url-parse)
(require 'url-util)
(require 'etaf-data)
(require 'etaf-web-compile)

(defcustom etaf-web-cache-directory "~/.cache/etaf-web/"
  "Root directory where `etaf-web' stores cached pages and image assets."
  :type 'directory
  :group 'etaf-web)

(defcustom etaf-web-download-images t
  "Whether `etaf-web-open' downloads page images into the local cache.
Hard limits always apply: 5 MB per image and at most 30 images per page.
When nil, remote image URLs remain untouched and render as placeholders."
  :type 'boolean
  :group 'etaf-web)

(defcustom etaf-web-fetch-timeout 30
  "Timeout in seconds for HTTP(S) fetches performed by `etaf-web-open'.
May be an integer or floating-point number of seconds."
  :type 'number
  :group 'etaf-web)

(defcustom etaf-web-render-command nil
  "Program used to render pages whose content a script builds.
nil auto-detects a Chromium-based browser on this machine, the symbol `off'
skips rendering, and a string names the executable to run."
  :type '(choice (const :tag "Auto-detect" nil)
                 (const :tag "Off" off)
                 string)
  :group 'etaf-web)

(defcustom etaf-web-render-timeout 25
  "Seconds to wait for a rendered page before giving up on it."
  :type 'number
  :group 'etaf-web)

(defconst etaf-web--browser-candidates
  '("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    "/Applications/Chromium.app/Contents/MacOS/Chromium"
    "google-chrome" "google-chrome-stable" "chromium" "chromium-browser"
    "microsoft-edge" "brave-browser")
  "Executables tried, in order, when `etaf-web-render-command' is nil.")

(defconst etaf-web--notice-marker ":::note {title=\"这页需要脚本渲染\"}"
  "First line of the reading-view notice for a page with no prose.")

(defconst etaf-web--max-image-bytes (* 5 1024 1024)
  "Hard upper bound in bytes for a single downloaded image (5 MB).")

(defconst etaf-web--max-images-per-page 30
  "Hard upper bound on images cached per page.")

(defconst etaf-web--max-concurrent-images 4
  "Maximum number of image downloads kept in flight concurrently.")

(defconst etaf-web--user-agent
  "etaf-web/0.1 (Emacs; +https://etaf.top)"
  "Honest User-Agent header sent for HTTP(S) fetches.
Identifying honestly avoids TLS-fingerprint impersonation rejections on
standards and documentation sites such as W3C and Cloudflare-fronted hosts.")

;;; ---------------------------------------------------------------------------
;;; URL normalization & cache paths
;;; ---------------------------------------------------------------------------

(defun etaf-web--http-url-p (source)
  "Return non-nil when SOURCE is an `http://' or `https://' URL."
  (and (stringp source)
       (string-match-p "\\`https?://" (downcase (string-trim source)))))

(defun etaf-web--file-url-p (source)
  "Return non-nil when SOURCE is a `file://' URL."
  (and (stringp source)
       (string-match-p "\\`file://" (downcase (string-trim source)))))

(defun etaf-web--normalize-url (url)
  "Return a canonical form of URL suitable for cache keys and base URLs.
Lowercases scheme and host, drops default HTTP/HTTPS ports and `#fragment', and
normalizes an empty path to `/'."
  (let* ((trimmed (string-trim url))
         (parsed (url-generic-parse-url trimmed))
         (scheme (downcase (or (url-type parsed) "")))
         (host (and (url-host parsed) (downcase (url-host parsed))))
         (port (url-port-if-non-default parsed))
         (filename (or (url-filename parsed) "")))
    (cond
     ((member scheme '("http" "https"))
      (let* ((path (if (string-empty-p filename) "/" filename))
             (port-part (if port (format ":%d" port) "")))
        (format "%s://%s%s%s" scheme (or host "") port-part path)))
     ((equal scheme "file")
      (format "file://%s" (expand-file-name (url-unhex-string filename))))
     (t trimmed))))

(defun etaf-web--normalize-user-input (input)
  "Normalize user address bar INPUT into a URL or local file path."
  (let ((trimmed (string-trim (or input ""))))
    (cond
     ((string-empty-p trimmed) "")
     ((or (etaf-web--http-url-p trimmed) (etaf-web--file-url-p trimmed))
      trimmed)
     ((or (string-prefix-p "/" trimmed)
          (string-prefix-p "~/" trimmed)
          (string-prefix-p "./" trimmed)
          (string-prefix-p "../" trimmed)
          (file-exists-p trimmed))
      trimmed)
     (t (concat "https://" trimmed)))))

(defun etaf-web--url-parts (url)
  "Return `(HOST . PATH)' display strings for URL."
  (cond
   ((etaf-web--http-url-p url)
    (let* ((parsed (url-generic-parse-url url))
           (host (or (url-host parsed) ""))
           (port (url-port-if-non-default parsed))
           (host-str (if port (format "%s:%d" host port) host))
           (path (or (url-filename parsed) "/")))
      (cons host-str (if (string-empty-p path) "/" path))))
   ((etaf-web--file-url-p url)
    (let ((path (url-unhex-string
                 (or (url-filename (url-generic-parse-url url)) ""))))
      (cons "file" path)))
   (t (cons "" (or url "")))))

(defun etaf-web--url-display-parts (url)
  "Return `(SCHEME HOST PATH)' strings for URL, preserving scheme (e.g. https://)."
  (cond
   ((etaf-web--http-url-p url)
    (let* ((parsed (url-generic-parse-url url))
           (scheme (concat (downcase (or (url-type parsed) "https")) "://"))
           (host (or (url-host parsed) ""))
           (port (url-port-if-non-default parsed))
           (host-str (if port (format "%s:%d" host port) host))
           (path (or (url-filename parsed) "/")))
      (list scheme host-str (if (string-empty-p path) "/" path))))
   ((etaf-web--file-url-p url)
    (let ((path (url-unhex-string
                 (or (url-filename (url-generic-parse-url url)) ""))))
      (list "file://" "" path)))
   (t (list "" "" (or url "")))))

(defun etaf-web--page-dir (canonical-url)
  "Return cache directory path for CANONICAL-URL and current compiler version."
  (let ((key (secure-hash 'sha1
                          (concat canonical-url "\0" etaf-web--compiler-version))))
    (expand-file-name (concat "pages/" key)
                      (expand-file-name etaf-web-cache-directory))))

(defun etaf-web--render-cache-dir ()
  "Return shared Chromium HTTP disk-cache directory under cache root."
  (let ((dir (expand-file-name "render-cache"
                               (expand-file-name etaf-web-cache-directory))))
    (make-directory dir t)
    dir))

(defun etaf-web--validate-source (source)
  "Validate SOURCE string synchronously; return `(:kind :canonical :local-path)'.
Signals `etaf-web-error' on non-string/empty input or unreadable local files."
  (unless (and (stringp source) (not (string-blank-p source)))
    (signal 'etaf-web-error '("Source must be a non-empty file path or URL")))
  (let ((trimmed (string-trim source)))
    (if (etaf-web--http-url-p trimmed)
        (list :kind 'http
              :canonical (etaf-web--normalize-url trimmed))
      (let ((local-path (if (etaf-web--file-url-p trimmed)
                            (expand-file-name
                             (url-unhex-string
                              (or (url-filename (url-generic-parse-url trimmed)) "")))
                          (expand-file-name trimmed))))
        (unless (and (file-exists-p local-path)
                     (file-readable-p local-path)
                     (not (file-directory-p local-path)))
          (signal 'etaf-web-error
                  (list (format "Cannot read HTML file: %s" local-path))))
        (list :kind 'file
              :canonical (concat "file://" local-path)
              :local-path local-path)))))

;;; ---------------------------------------------------------------------------
;;; Charset detection & decoding
;;; ---------------------------------------------------------------------------

(defun etaf-web--charset-to-coding (charset)
  "Map HTML/HTTP CHARSET string to a valid Emacs coding system, or nil."
  (when (and (stringp charset) (not (string-blank-p charset)))
    (let* ((norm (downcase (string-trim charset)))
           (mapped (pcase norm
                     ((or "utf8" "utf-8") 'utf-8)
                     ((or "gb2312" "gbk" "gb18030" "x-gbk") 'gb18030)
                     ((or "latin1" "iso-8859-1" "iso8859-1") 'iso-8859-1)
                     ((or "windows-1252" "cp1252") 'windows-1252)
                     ((or "big5" "big5-hkscs") 'big5)
                     ((or "shift_jis" "shift-jis" "sjis") 'shift_jis)
                     ((or "euc-jp" "eucjp") 'euc-jp)
                     ((or "euc-kr" "euckr") 'euc-kr)
                     (_ (intern norm)))))
      (and (coding-system-p mapped) mapped))))

(defun etaf-web--extract-charset-from-header (content-type)
  "Extract charset name from HTTP CONTENT-TYPE header, or nil."
  (when (and (stringp content-type)
             (let ((case-fold-search t))
               (string-match "charset=[ \t]*[\"']?\\([a-z0-9._-]+\\)"
                             content-type)))
    (match-string 1 content-type)))

(defun etaf-web--extract-charset-from-head (raw-bytes)
  "Scan first 4 KB of RAW-BYTES for a `<meta charset>' declaration, or nil."
  (let* ((prefix (substring raw-bytes 0 (min 4096 (length raw-bytes))))
         (case-fold-search t))
    (when (string-match
           "<meta\\b[^>]*\\bcharset[ \t]*=[ \t]*[\"']?\\([a-z0-9._-]+\\)"
           prefix)
      (match-string 1 prefix))))

(defun etaf-web--decode-html (raw-bytes &optional content-type)
  "Decode unibyte HTML RAW-BYTES using CONTENT-TYPE, `<meta>' or `utf-8'."
  (let ((coding (or (etaf-web--charset-to-coding
                     (etaf-web--extract-charset-from-header content-type))
                    (etaf-web--charset-to-coding
                     (etaf-web--extract-charset-from-head raw-bytes))
                    'utf-8)))
    (decode-coding-string raw-bytes coding)))

;;; ---------------------------------------------------------------------------
;;; Asynchronous HTTP retrieval (non-blocking curl + url-retrieve fallback)
;;; ---------------------------------------------------------------------------

(defun etaf-web--effective-timeout ()
  "Return positive numeric fetch timeout in seconds."
  (if (and (numberp etaf-web-fetch-timeout) (> etaf-web-fetch-timeout 0))
      etaf-web-fetch-timeout
    30))

(defun etaf-web--no-proxy-env ()
  "Return `:environment' overrides clearing proxy variables when Emacs has none."
  (when (null url-proxy-services)
    '("HTTP_PROXY=" "HTTPS_PROXY=" "ALL_PROXY="
      "http_proxy=" "https_proxy=" "all_proxy="
      "NO_PROXY=*" "no_proxy=*")))

(defun etaf-web--parse-header-lines (header-text)
  "Parse raw HTTP HEADER-TEXT block into a lowercased `(NAME . VALUE)' alist."
  (let ((acc nil))
    (dolist (line (cdr (split-string (or header-text "") "\r?\n" t)))
      (when (string-match "\\`\\([^: \t]+\\)[ \t]*:[ \t]*\\(.*\\)\\'" line)
        (push (cons (downcase (match-string 1 line))
                    (string-trim (match-string 2 line)))
              acc)))
    (nreverse acc)))

(defun etaf-web--parse-http-raw (raw-bytes url)
  "Parse raw unibyte HTTP response RAW-BYTES (including redirects) for URL.
Returns `(:status :content-type :content-length :etag :headers :body-bytes)'
or signals `etaf-web-error' on empty response or status >= 400."
  (when (or (not (stringp raw-bytes)) (zerop (length raw-bytes)))
    (signal 'etaf-web-error
            (list (format "Connection failed while fetching %s: empty response"
                          url))))
  (let ((bytes (if (multibyte-string-p raw-bytes)
                   (encode-coding-string raw-bytes 'raw-text)
                 raw-bytes)))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert bytes)
      (goto-char (point-min))
    (let ((status 200)
          (reason nil)
          (content-type nil)
          (content-length nil)
          (etag nil)
          (headers nil)
          (body-start (point-min))
          (more t))
      ;; Advance past 1xx/3xx redirect header blocks emitted by `curl -L -i'.
      (while more
        (setq more nil)
        (when (and (looking-at "HTTP/[0-9.]+[ \t]+\\([0-9]\\{3\\}\\)")
                   (re-search-forward "\r?\n\r?\n" nil t))
          (let* ((hdr-end (match-beginning 0))
                 (next-start (match-end 0))
                 (header-text (buffer-substring-no-properties body-start hdr-end)))
            (setq body-start next-start
                  content-type nil
                  content-length nil
                  etag nil
                  headers (etaf-web--parse-header-lines header-text))
            (when (string-match
                   "\\`HTTP/[0-9.]+[ \t]+\\([0-9]\\{3\\}\\)\\(?:[ \t]+\\([^\r\n]+\\)\\)?"
                   header-text)
              (setq status (string-to-number (match-string 1 header-text))
                    reason (and (match-string 2 header-text)
                                (string-trim (match-string 2 header-text)))))
            (let ((case-fold-search t))
              (when (string-match "^content-type:[ \t]*\\([^\r\n]+\\)" header-text)
                (setq content-type (string-trim (match-string 1 header-text))))
              (when (string-match "^content-length:[ \t]*\\([0-9]+\\)" header-text)
                (setq content-length (string-to-number (match-string 1 header-text))))
              (when (string-match "^etag:[ \t]*\\([^\r\n]+\\)" header-text)
                (setq etag (string-trim (match-string 1 header-text)))))
            (goto-char body-start)
            (when (and (or (and (>= status 100) (< status 200))
                           (and (>= status 300) (< status 400)))
                       (looking-at "HTTP/[0-9.]+[ \t]+[0-9]\\{3\\}"))
              (setq more t)))))
      (when (>= status 400)
        (let* ((cf-mit (downcase (or (cdr (assoc "cf-mitigated" headers)) "")))
               (body-head (downcase
                           (buffer-substring-no-properties
                            body-start (min (point-max) (+ body-start 2048)))))
               (is-challenge
                (or (string-match-p "challenge" cf-mit)
                    (and (memq status '(403 405 503))
                         (string-match-p
                          "just a moment\\.\\.\\.\\|attention required!\\|enable javascript and cookies to continue"
                          body-head)))))
          (signal 'etaf-web-error
                  (list (cond
                         (is-challenge
                          (format "HTTP %d Challenge: 该站点要求浏览器安全验证 (%s)，请按 o 在外部浏览器打开"
                                  status url))
                         ((and reason (not (string-empty-p reason)))
                          (format "HTTP %d %s while fetching %s" status reason url))
                         (t
                          (format "HTTP %d while fetching %s" status url)))))))
      (list :status status
            :content-type content-type
            :content-length content-length
            :etag etag
            :headers headers
            :body-bytes (buffer-substring-no-properties body-start (point-max)))))))

(defun etaf-web--safe-cancel (fn)
  "Invoke canceller FN if callable, logging any unexpected error."
  (when (functionp fn)
    (condition-case err
        (funcall fn)
      (error
       (message "etaf-web: cancel error: %s" (error-message-string err))))))

(defun etaf-web--parse-http-or-error (raw url callback)
  "Parse HTTP RAW bytes for URL and invoke CALLBACK with `(RESP ERR)'."
  (condition-case err
      (funcall callback (etaf-web--parse-http-raw raw url) nil)
    (etaf-web-error
     (let ((emsg (or (and (stringp (cadr err)) (cadr err))
                     (error-message-string err))))
       (funcall callback nil
                (list :kind (if (string-prefix-p "HTTP " emsg) 'http 'connection)
                      :message emsg))))))

(defun etaf-web--handle-curl-result (res url timeout callback)
  "Translate `etaf-process-run' result RES for URL into CALLBACK `(RESP ERR)'."
  (let ((status (plist-get res :status))
        (code (plist-get res :exit))
        (out (plist-get res :output))
        (stderr (string-trim (or (plist-get res :stderr) "")))
        (msg (or (plist-get res :message) "")))
    (cond
     ((or (eq status 'timeout) (eql code 28))
      (funcall callback nil
               (list :kind 'timeout
                     :message (format "Timed out after %ss while fetching %s"
                                      timeout url))))
     ((and (eq status 'exit) (eql code 0))
      (etaf-web--parse-http-or-error out url callback))
     (t
      (let ((detail (cond
                     ((not (string-empty-p stderr)) stderr)
                     ((not (string-empty-p msg)) msg)
                     (t (format "exit %S" code)))))
        (funcall callback nil
                 (list :kind 'connection
                       :message (format "Connection failed while fetching %s: %s"
                                        url detail))))))))

(defun etaf-web--fetch-via-curl-async (url callback timeout &optional referer)
  "Fetch URL asynchronously via `curl' and invoke CALLBACK with `(RESP ERR)'.
When REFERER is non-nil, sends it as the HTTP Referer header."
  (let* ((args (append
                (list "curl" "-sS" "-L" "-i" "--compressed"
                      "--max-time" (format "%s" timeout)
                      "--connect-timeout" (format "%s" (min timeout 15))
                      "-A" etaf-web--user-agent
                      "-H" "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
                      "-H" "Accept-Language: zh-CN,zh;q=0.9,en;q=0.8")
                (when (and (stringp referer) (not (string-empty-p referer)))
                  (list "-e" referer))
                (when (null url-proxy-services)
                  (list "--noproxy" "*"))
                (list url)))
         (cancelled nil)
         (job nil))
    (setq job
          (etaf-process-run
           args
           :name "etaf-web-fetch"
           :timeout (+ timeout 2)
           :coding 'no-conversion
           :environment (etaf-web--no-proxy-env)
           :callback
           (lambda (res)
             (unless cancelled
               (etaf-web--handle-curl-result res url timeout callback)))))
    (lambda ()
      (setq cancelled t)
      (when job (etaf-process-cancel job)))))

(defun etaf-web--handle-url-retrieve-status (status url finish)
  "Handle `url-retrieve' completion STATUS for URL via FINISH."
  (if-let* ((uerr (plist-get status :error)))
      (funcall finish nil
               (list :kind 'connection
                     :message (format "Connection failed while fetching %s: %s"
                                      url (format "%S" uerr))))
    (let ((raw (when (buffer-live-p (current-buffer))
                 (set-buffer-multibyte nil)
                 (buffer-substring-no-properties (point-min) (point-max)))))
      (etaf-web--parse-http-or-error raw url finish))))

(defun etaf-web--fetch-via-url-async (url callback timeout)
  "Fallback async fetch of URL using `url-retrieve' with TIMEOUT seconds."
  (let ((settled nil)
        (timer nil)
        (buf nil)
        (url-request-method "GET")
        (url-show-status nil)
        (url-automatic-caching nil))
    (cl-labels
        ((cleanup ()
           (when (timerp timer) (cancel-timer timer) (setq timer nil))
           (when (buffer-live-p buf)
             (let ((proc (get-buffer-process buf)))
               (when (process-live-p proc) (delete-process proc)))
             (kill-buffer buf)))
         (finish (resp err)
           (unless settled
             (setq settled t)
             (cleanup)
             (funcall callback resp err))))
      (setq timer
            (run-with-timer
             timeout nil
             (lambda ()
               (finish nil (list :kind 'timeout
                                 :message (format "Timed out after %ss while fetching %s"
                                                  timeout url))))))
      (condition-case err
          (setq buf
                (url-retrieve
                 url
                 (lambda (status)
                   (etaf-web--handle-url-retrieve-status status url #'finish))
                 nil t t))
        (error
         (finish nil (list :kind 'connection
                           :message (format "Connection failed while fetching %s: %s"
                                            url (error-message-string err)))))))
    (lambda ()
      (unless settled
        (setq settled t)
        (when (timerp timer) (cancel-timer timer) (setq timer nil))
        (when (buffer-live-p buf)
          (let ((proc (get-buffer-process buf)))
            (when (process-live-p proc) (delete-process proc)))
          (kill-buffer buf))))))

(defun etaf-web--fetch-raw-async (url callback &optional timeout referer)
  "Fetch URL asynchronously and call CALLBACK with `(RESP ERR-PLIST)'.
When REFERER is non-nil, passes it as HTTP Referer (for page assets).
Returns a zero-argument cancel function."
  (let ((eff-timeout (or timeout (etaf-web--effective-timeout))))
    (if (executable-find "curl")
        (etaf-web--fetch-via-curl-async url callback eff-timeout referer)
      (etaf-web--fetch-via-url-async url callback eff-timeout))))


(provide 'etaf-web-fetch)
;;; etaf-web-fetch.el ends here
