;;; etaf-web-cache.el --- Headless render, disk cache and image asset store -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Handles on-disk caching (`index.md' / `source.html' / `meta.json'),
;; asynchronous headless Chromium DOM rendering for script-driven pages,
;; bounded background image downloading into each cached page's `assets/'
;; directory, and unified asynchronous page materialization jobs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)
(require 'etaf)
(require 'etaf-web-compile)
(require 'etaf-web-fetch)

;;; ---------------------------------------------------------------------------
;;; Image asset storage & async parallel backfill
;;; ---------------------------------------------------------------------------

(defun etaf-web--image-extension (url content-type)
  "Infer an image file extension from CONTENT-TYPE or URL."
  (let ((mime (and (stringp content-type)
                   (downcase (car (split-string content-type ";"))))))
    (or (pcase (and mime (string-trim mime))
          ("image/png" "png")
          ((or "image/jpeg" "image/jpg") "jpg")
          ("image/gif" "gif")
          ("image/webp" "webp")
          ("image/bmp" "bmp")
          ("image/svg+xml" "svg")
          (_ nil))
        (let* ((clean (car (split-string (or url "") "[?#]")))
               (ext (downcase (or (file-name-extension clean) ""))))
          (and (member ext '("png" "jpg" "jpeg" "gif" "webp" "bmp" "svg"))
               ext))
        "img")))

(defun etaf-web--write-bytes (file bytes)
  "Write unibyte BYTES to FILE creating parent directories."
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert bytes))))

(defun etaf-web--write-utf8 (file text)
  "Write UTF-8 TEXT to FILE creating parent directories."
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'utf-8))
    (with-temp-file file
      (insert text))))

(defun etaf-web--copy-local-image (file-url assets-dir)
  "Copy local FILE-URL into ASSETS-DIR if readable and within size limit."
  (condition-case _err
      (let* ((parsed (url-generic-parse-url file-url))
             (path (expand-file-name (url-unhex-string (or (url-filename parsed) ""))))
             (attrs (and (file-readable-p path) (file-attributes path)))
             (size (and attrs (file-attribute-size attrs))))
        (when (and attrs (not (file-directory-p path))
                   (integerp size) (> size 0)
                   (<= size etaf-web--max-image-bytes))
          (let* ((ext (etaf-web--image-extension path nil))
                 (name (format "%s.%s" (secure-hash 'sha1 file-url) ext))
                 (dest (expand-file-name name assets-dir)))
            (make-directory assets-dir t)
            (copy-file path dest t)
            (concat "assets/" name))))
    (file-error nil)))

(defun etaf-web--existing-asset-for-url (url assets-dir)
  "Return existing relative `assets/...' path for URL under ASSETS-DIR, or nil."
  (when (file-directory-p assets-dir)
    (let* ((prefix (secure-hash 'sha1 url))
           (matches (directory-files assets-dir nil
                                     (concat "\\`" (regexp-quote prefix) "\\."))))
      (when matches
        (concat "assets/" (car matches))))))

(defun etaf-web--make-local-image-rewriter (page-dir)
  "Return a fast non-blocking image rewriter for Phase 1 compilation.
Copies `file://' images and reuses already-cached HTTP(S) assets under
PAGE-DIR/assets/, leaving uncached remote URLs for background async backfill."
  (let ((assets-dir (expand-file-name "assets" page-dir))
        (seen (make-hash-table :test #'equal))
        (count 0))
    (lambda (url)
      (or (gethash url seen)
          (let ((result
                 (cond
                  ((not etaf-web-download-images) url)
                  ((>= count etaf-web--max-images-per-page) url)
                  ((etaf-web--file-url-p url)
                   (let ((rel (etaf-web--copy-local-image url assets-dir)))
                     (when rel (setq count (1+ count)))
                     (or rel url)))
                  ((etaf-web--http-url-p url)
                   (let ((rel (etaf-web--existing-asset-for-url url assets-dir)))
                     (when rel (setq count (1+ count)))
                     (or rel url)))
                  (t url))))
            (puthash url result seen)
            result)))))

(defun etaf-web--save-downloaded-image (url resp assets-dir)
  "Validate HTTP RESP for image URL and write to ASSETS-DIR; return relpath/nil."
  (let* ((ct (plist-get resp :content-type))
         (declared-len (plist-get resp :content-length))
         (bytes (plist-get resp :body-bytes)))
    (when (and (stringp bytes)
               (> (length bytes) 0)
               (<= (length bytes) etaf-web--max-image-bytes)
               (or (null declared-len)
                   (<= declared-len etaf-web--max-image-bytes))
               (not (and (stringp ct)
                         (string-prefix-p "text/html" (downcase ct)))))
      (let* ((ext (etaf-web--image-extension url ct))
             (name (format "%s.%s" (secure-hash 'sha1 url) ext))
             (dest (expand-file-name name assets-dir)))
        (etaf-web--write-bytes dest bytes)
        (concat "assets/" name)))))

(defun etaf-web--remote-image-references (text)
  "Return unique remote HTTP(S) image URLs that TEXT still references."
  (let (urls)
    (dolist (regexp '("!\\[[^]]*\\](\\(https?://[^)[:space:]]+\\)"
                      "<img[^>]+src=\"\\(https?://[^\"]+\\)\""))
      (with-temp-buffer
        (insert (or text ""))
        (goto-char (point-min))
        (while (re-search-forward regexp nil t)
          (push (match-string 1) urls))))
    (delete-dups (nreverse urls))))

(defun etaf-web--cached-asset-count (assets-dir)
  "Return number of image files currently cached inside ASSETS-DIR."
  (if (file-directory-p assets-dir)
      (length (cl-remove-if (lambda (f) (member f '("." "..")))
                            (directory-files assets-dir)))
    0))

(defun etaf-web--apply-image-replacements (index-file replacements)
  "Rewrite remote URLs in INDEX-FILE using REPLACEMENTS alist.
Return non-nil when INDEX-FILE changed."
  (let ((changed nil))
    (when (and replacements (file-readable-p index-file))
      (let ((cur (etaf-web--read-utf8 index-file)))
        (dolist (pair replacements)
          (let ((updated (replace-regexp-in-string
                          (regexp-quote (car pair))
                          (cdr pair) cur t t)))
            (unless (equal updated cur)
              (setq cur updated changed t))))
        (when changed
          (etaf-web--write-utf8 index-file cur))))
    changed))

(defun etaf-web--backfill-images-async (page-dir index-file on-done &optional page-url)
  "Asynchronously download remote images referenced by INDEX-FILE into PAGE-DIR.
Honors `etaf-web-download-images', 5 MB per image and 30 images per page.
Optional PAGE-URL is sent as the HTTP Referer header so hotlink-checked assets
load cleanly.  Calls ON-DONE with non-nil when INDEX-FILE was updated.
Returns a canceller."
  (let* ((assets-dir (expand-file-name "assets" page-dir))
         (text (and etaf-web-download-images (file-readable-p index-file)
                    (etaf-web--read-utf8 index-file)))
         (all-urls (and text (etaf-web--remote-image-references text)))
         (budget (max 0 (- etaf-web--max-images-per-page
                           (etaf-web--cached-asset-count assets-dir))))
         (queue (seq-take all-urls budget)))
    (if (null queue)
        (progn
          (when on-done (funcall on-done nil))
          (lambda () nil))
      (let ((replacements nil)
            (in-flight 0)
            (cancels nil)
            (finished nil)
            (cancelled nil))
        (cl-labels
            ((finish ()
               (unless (or cancelled finished)
                 (setq finished t)
                 (when on-done
                   (funcall on-done
                            (etaf-web--apply-image-replacements
                             index-file replacements)))))
             (on-fetched (url cancel resp)
               (setq cancels (delq cancel cancels)
                     in-flight (1- in-flight))
               (unless cancelled
                 (when-let* ((rel (and resp
                                       (etaf-web--save-downloaded-image
                                        url resp assets-dir))))
                   (push (cons url rel) replacements))
                 (pump)))
             (fetch-one (url)
               (setq in-flight (1+ in-flight))
               (let ((cancel nil))
                 (setq cancel
                       (etaf-web--fetch-raw-async
                        url
                        (lambda (resp _err) (on-fetched url cancel resp))
                        (min (etaf-web--effective-timeout) 15)
                        page-url))
                 (push cancel cancels)))
             (pump ()
               (unless cancelled
                 (while (and queue (< in-flight etaf-web--max-concurrent-images))
                   (let* ((url (pop queue))
                          (existing (etaf-web--existing-asset-for-url url assets-dir)))
                     (if existing
                         (push (cons url existing) replacements)
                       (fetch-one url))))
                 (when (and (null queue) (zerop in-flight))
                   (finish)))))
          (pump))
        (lambda ()
          (setq cancelled t)
          (dolist (fn cancels) (etaf-web--safe-cancel fn))
          (setq cancels nil))))))

(defun etaf-web--download-images-async (page-dir urls on-update &optional referer)
  "Asynchronously download remote image URLS into PAGE-DIR/assets/.
Honors `etaf-web-download-images', 5 MB per image and 30 cached images per page.
Calls ON-UPDATE (zero arguments) progressively as images finish saving and once
on completion if any image landed.  Returns a zero-argument canceller."
  (let* ((assets-dir (expand-file-name "assets" page-dir))
         (unique (delete-dups
                  (cl-remove-if-not #'etaf-web--http-url-p (copy-sequence urls))))
         (missing (cl-remove-if
                   (lambda (u) (etaf-web--existing-asset-for-url u assets-dir))
                   unique))
         (budget (max 0 (- etaf-web--max-images-per-page
                           (etaf-web--cached-asset-count assets-dir))))
         (queue (and etaf-web-download-images (seq-take missing budget))))
    (if (null queue)
        (lambda () nil)
      (let ((in-flight 0)
            (cancels nil)
            (cancelled nil)
            (pending-notify nil)
            (notify-timer nil))
        (cl-labels
            ((emit-now ()
               (when (timerp notify-timer)
                 (cancel-timer notify-timer)
                 (setq notify-timer nil))
               (when (and pending-notify (not cancelled) on-update)
                 (setq pending-notify nil)
                 (funcall on-update)))
             (schedule-notify ()
               (setq pending-notify t)
               (unless (or cancelled (timerp notify-timer))
                 (setq notify-timer (run-at-time 0.35 nil #'emit-now))))
             (fetch-one (u)
               (setq in-flight (1+ in-flight))
               (let ((cancel nil))
                 (setq cancel
                       (etaf-web--fetch-raw-async
                        u
                        (lambda (resp _err)
                          (setq cancels (delq cancel cancels)
                                in-flight (1- in-flight))
                          (unless cancelled
                            (when (and resp
                                       (etaf-web--save-downloaded-image
                                        u resp assets-dir))
                              (schedule-notify))
                            (pump)))
                        (min (etaf-web--effective-timeout) 15)
                        referer))
                 (push cancel cancels)))
             (pump ()
               (unless cancelled
                 (while (and queue (< in-flight etaf-web--max-concurrent-images))
                   (let ((u (pop queue)))
                     (unless (etaf-web--existing-asset-for-url u assets-dir)
                       (fetch-one u))))
                 (when (and (null queue) (zerop in-flight))
                   (emit-now)))))
          (pump))
        (lambda ()
          (setq cancelled t)
          (when (timerp notify-timer)
            (cancel-timer notify-timer)
            (setq notify-timer nil))
          (dolist (fn cancels) (etaf-web--safe-cancel fn))
          (setq cancels nil))))))

;;; ---------------------------------------------------------------------------
;;; Cache metadata & script-shell detection
;;; ---------------------------------------------------------------------------

(defun etaf-web--read-meta-title (page-dir)
  "Return cached page title from PAGE-DIR/meta.json, or nil."
  (let ((meta-file (expand-file-name "meta.json" page-dir)))
    (when (file-readable-p meta-file)
      (condition-case _err
          (let* ((data (json-parse-string
                        (with-temp-buffer
                          (insert-file-contents meta-file)
                          (buffer-string))
                        :object-type 'alist))
                 (title (alist-get 'title data)))
            (and (stringp title) (not (string-empty-p title)) title))
        ((file-error json-parse-error) nil)))))

(defun etaf-web--write-meta (page-dir url title etag)
  "Write PAGE-DIR/meta.json recording URL, fetch time, TITLE and ETAG."
  (let ((payload (json-encode
                  `((url . ,url)
                    (fetched_at . ,(format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))
                    (title . ,(or title :null))
                    (etag . ,(or etag :null))
                    (compiler_version . ,etaf-web--compiler-version)))))
    (etaf-web--write-utf8 (expand-file-name "meta.json" page-dir)
                          (concat payload "\n"))))

(defun etaf-web--read-file-bytes (path)
  "Read raw unibyte contents of local file PATH."
  (unless (and (file-exists-p path) (file-readable-p path)
               (not (file-directory-p path)))
    (signal 'etaf-web-error (list (format "Cannot read HTML file: %s" path))))
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path)
    (buffer-substring-no-properties (point-min) (point-max))))

(defun etaf-web--read-utf8 (file)
  "Return the UTF-8 contents of FILE, or nil when it cannot be read."
  (when (file-readable-p file)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8))
        (insert-file-contents file))
      (buffer-substring-no-properties (point-min) (point-max)))))

(defvar etaf-web--browser-probe-cache (make-hash-table :test #'equal)
  "Per-session memo table mapping `etaf-web-render-command' to resolved path.")

(defun etaf-web--browser-program ()
  "Return the browser executable used to render script-built pages, or nil."
  (let* ((configured etaf-web-render-command)
         (cached (gethash configured etaf-web--browser-probe-cache 'miss)))
    (if (not (eq cached 'miss))
        cached
      (let ((resolved
             (cond
              ((eq configured 'off) nil)
              ((and (stringp configured) (not (string-empty-p configured)))
               (executable-find configured))
              ((stringp configured) nil)
              (t (cl-find-if #'executable-find etaf-web--browser-candidates)))))
        (puthash configured resolved etaf-web--browser-probe-cache)
        resolved))))

(defun etaf-web--site-prefs-file ()
  "Return path to persisted per-host rendering mode preferences JSON file."
  (expand-file-name "site-prefs.json"
                    (expand-file-name etaf-web-cache-directory)))

(defun etaf-web--read-site-prefs ()
  "Return alist of `(HOST . MODE-SYMBOL)' from `site-prefs.json', or nil."
  (let ((file (etaf-web--site-prefs-file)))
    (when (file-readable-p file)
      (condition-case _err
          (let* ((raw (string-trim (or (etaf-web--read-utf8 file) "")))
                 (parsed (unless (string-empty-p raw)
                           (json-parse-string raw :object-type 'alist))))
            (cl-loop for (k . v) in parsed
                     for host = (if (symbolp k) (symbol-name k) (format "%s" k))
                     for mode = (and (stringp v) (intern v))
                     when (memq mode '(auto reader adapter live))
                     collect (cons host mode)))
        ((file-error json-parse-error) nil)))))

(defun etaf-web--site-pref-get (host)
  "Return saved rendering mode symbol for HOST, or `auto'."
  (if (and (stringp host) (not (string-empty-p host)))
      (or (cdr (assoc (downcase host) (etaf-web--read-site-prefs))) 'auto)
    'auto))

(defun etaf-web--site-pref-set (host mode)
  "Persist rendering MODE symbol for HOST under `etaf-web-cache-directory'."
  (when (and (stringp host) (not (string-empty-p host))
             (memq mode '(auto reader adapter live)))
    (let* ((key (downcase host))
           (prefs (cl-remove-if (lambda (cell) (equal (car cell) key))
                                (etaf-web--read-site-prefs)))
           (updated (if (eq mode 'auto)
                        prefs
                      (cons (cons key mode) prefs)))
           (json-pairs (mapcar (lambda (cell)
                                 (cons (car cell) (symbol-name (cdr cell))))
                               updated))
           (payload (if json-pairs (json-encode json-pairs) "{}")))
      (etaf-web--write-utf8 (etaf-web--site-prefs-file)
                            (concat payload "\n")))))

(defun etaf-web--render-dom-async (url callback)
  "Render URL headlessly via `etaf-process-run' without blocking Emacs.
Calls CALLBACK with `(RENDERED-HTML REASON)' where RENDERED-HTML is a string
or nil, and REASON is nil on success or a diagnostic symbol (`no-browser',
`timeout', `failed', `empty').  Returns a canceller that terminates Chromium
and cleans up its private profile directory."
  (let ((program (and (stringp url) (etaf-web--browser-program))))
    (if (not program)
        (progn
          (run-at-time 0 nil callback nil 'no-browser)
          (lambda () nil))
      (let* ((timeout (if (and (numberp etaf-web-render-timeout)
                               (> etaf-web-render-timeout 0))
                          etaf-web-render-timeout
                        25))
             (profile (make-temp-file "etaf-web-profile-" t))
             (disk-cache (etaf-web--render-cache-dir))
             (args (append
                    (list program
                          "--headless=new" "--disable-gpu"
                          "--no-sandbox" "--hide-scrollbars"
                          "--no-first-run" "--no-default-browser-check"
                          "--disable-extensions" "--disable-sync"
                          "--disable-background-networking"
                          "--disable-component-update"
                          "--disable-default-apps" "--mute-audio"
                          "--blink-settings=imagesEnabled=false"
                          (concat "--user-data-dir=" profile)
                          (concat "--disk-cache-dir=" disk-cache))
                    (when (null url-proxy-services)
                      (list "--no-proxy-server"))
                    (list "--dump-dom" url)))
             (cancelled nil)
             (job nil))
        (cl-labels ((cleanup ()
                      (when (file-directory-p profile)
                        (condition-case _err
                            (delete-directory profile t)
                          (file-error nil)))))
          (setq job
                (etaf-process-run
                 args
                 :name "etaf-web-render"
                 :timeout timeout
                 :coding 'utf-8-unix
                 :environment (etaf-web--no-proxy-env)
                 :callback
                 (lambda (res)
                   (cleanup)
                   (unless cancelled
                     (let ((status (plist-get res :status))
                           (text (and (eq (plist-get res :status) 'exit)
                                      (plist-get res :output))))
                       (cond
                        ((and (stringp text)
                              (> (length text) 500)
                              (string-match-p "<html" (downcase text)))
                         (funcall callback text nil))
                        ((eq status 'timeout)
                         (funcall callback nil 'timeout))
                        ((not (eq status 'exit))
                         (funcall callback nil 'failed))
                        (t
                         (funcall callback nil 'empty))))))))
          (lambda ()
            (setq cancelled t)
            (when job (etaf-process-cancel job))
            (cleanup)))))))

(defun etaf-web--render-failure-reason (reason)
  "Return user-readable Chinese diagnostic text for headless render REASON."
  (let ((timeout (if (and (numberp etaf-web-render-timeout)
                          (> etaf-web-render-timeout 0))
                     etaf-web-render-timeout
                   25)))
    (pcase reason
      ('no-browser "这页的正文由 JavaScript 生成，本机没有找到可用的无头浏览器。")
      ('timeout (format "这页的正文由 JavaScript 生成，无头浏览器在 %ss 内超时未返回内容。"
                        timeout))
      ('failed "这页的正文由 JavaScript 生成，无头浏览器进程启动或执行失败。")
      (_ "这页的正文由 JavaScript 生成，浏览器渲染后仍没有拿到正文内容。"))))

(defun etaf-web--script-shell-p (html markdown)
  "Return non-nil when HTML runs a script and MARKDOWN has no prose.
A page that ships a sentence of its own is never treated as a shell, even when
it also loads scripts."
  (and (stringp html)
       (string-match-p "<script" (downcase html))
       (etaf-web--markdown-thin-p markdown)))

(defun etaf-web--notice-page-p (text)
  "Return non-nil when TEXT is the notice shown for a page with no prose."
  (and (stringp text) (string-prefix-p etaf-web--notice-marker text)))

(defun etaf-web--notice-markdown (url reason)
  "Return the reading-view notice for URL that yielded no prose, with REASON."
  (format (concat "%s\n%s\n\n"
                  "HTML 里没有正文，所以现在读不到内容。\n\n"
                  "[在浏览器打开](browser:%s)\n:::")
          etaf-web--notice-marker reason url))

;;; ---------------------------------------------------------------------------
;;; Unified asynchronous page materialization & job control
;;; ---------------------------------------------------------------------------

(cl-defstruct (etaf-web--load-job (:constructor etaf-web--load-job-create))
  "Handle for an in-flight asynchronous page load and its background tasks."
  cancelled
  cancels)

(defun etaf-web--job-add-cancel (job fn)
  "Register canceller FN on JOB, invoking immediately if already cancelled."
  (if (etaf-web--load-job-cancelled job)
      (etaf-web--safe-cancel fn)
    (when fn (push fn (etaf-web--load-job-cancels job)))))

(defun etaf-web--cancel-job (job)
  "Cancel JOB and stop every active subprocess/timer without orphan processes."
  (when (and job (not (etaf-web--load-job-cancelled job)))
    (setf (etaf-web--load-job-cancelled job) t)
    (dolist (fn (etaf-web--load-job-cancels job))
      (etaf-web--safe-cancel fn))
    (setf (etaf-web--load-job-cancels job) nil)))

(defun etaf-web--write-and-finish (job canonical page-dir html markdown title etag
                                       on-stage on-ready on-images)
  "Write compiled artifacts for JOB into PAGE-DIR, emit ready, backfill images."
  (unless (etaf-web--load-job-cancelled job)
    (let ((index-file (expand-file-name "index.md" page-dir)))
      (make-directory page-dir t)
      (etaf-web--write-utf8 (expand-file-name "source.html" page-dir) html)
      (etaf-web--write-utf8 index-file markdown)
      (etaf-web--write-meta page-dir canonical title etag)
      (when on-stage (funcall on-stage 'done "完成" 1.0))
      (when on-ready
        (funcall on-ready
                 (list :index-file index-file
                       :page-dir page-dir
                       :url canonical
                       :title title
                       :cached nil)))
      ;; Phase 2: asynchronously backfill remote images after text is readable.
      (when (and (not (etaf-web--load-job-cancelled job))
                 etaf-web-download-images
                 (etaf-web--remote-image-references markdown))
        (etaf-web--job-add-cancel
         job
         (etaf-web--backfill-images-async
          page-dir index-file
          (lambda (changed)
            (when (and changed (not (etaf-web--load-job-cancelled job)) on-images)
              (funcall on-images index-file)))
          canonical))))))

(defun etaf-web--serve-cached-page (job canonical page-dir index-file
                                        on-stage on-ready on-images)
  "Emit cached PAGE-DIR result for JOB and backfill missing images."
  (when on-stage (funcall on-stage 'done "缓存" 1.0))
  (when on-ready
    (funcall on-ready
             (list :index-file index-file
                   :page-dir page-dir
                   :url canonical
                   :title (etaf-web--read-meta-title page-dir)
                   :cached t)))
  (when (and (not (etaf-web--load-job-cancelled job))
             etaf-web-download-images)
    (etaf-web--job-add-cancel
     job
     (etaf-web--backfill-images-async
      page-dir index-file
      (lambda (changed)
        (when (and changed (not (etaf-web--load-job-cancelled job)) on-images)
          (funcall on-images index-file)))
      canonical))))

(defun etaf-web--cache-usable-p (index-file cached-source force)
  "Return non-nil when cached INDEX-FILE can be served without refetching."
  (when (and (not force) (file-readable-p index-file))
    (let ((cached (etaf-web--read-utf8 index-file)))
      (cond
       ((etaf-web--notice-page-p cached)
        (not (etaf-web--browser-program)))
       ((etaf-web--script-shell-p (or cached-source "") cached) nil)
       (t t)))))

(defun etaf-web--render-script-shell (job canonical page-dir html title etag
                                          on-stage on-ready on-images)
  "Render script-shell CANONICAL headlessly or emit a notice markdown page."
  (if (not (etaf-web--browser-program))
      (etaf-web--write-and-finish
       job canonical page-dir html
       (etaf-web--notice-markdown
        canonical (etaf-web--render-failure-reason 'no-browser))
       title etag on-stage on-ready on-images)
    (when on-stage (funcall on-stage 'rendering "渲染中" 0.35))
    (etaf-web--job-add-cancel
     job
     (etaf-web--render-dom-async
      canonical
      (lambda (rendered render-reason)
        (unless (etaf-web--load-job-cancelled job)
          (when on-stage (funcall on-stage 'compiling "编译中" 0.85))
          (let* ((rewriter (and rendered (etaf-web--make-local-image-rewriter page-dir)))
                 (comp (and rendered
                            (etaf-web--compile rendered
                                               :base-url canonical
                                               :image-rewriter rewriter)))
                 (r-md (and comp (plist-get comp :markdown)))
                 (r-title (or (and comp (plist-get comp :title)) title)))
            (if (and r-md (not (etaf-web--markdown-thin-p r-md)))
                (etaf-web--write-and-finish
                 job canonical page-dir rendered r-md r-title etag
                 on-stage on-ready on-images)
              (etaf-web--write-and-finish
               job canonical page-dir html
               (etaf-web--notice-markdown
                canonical (etaf-web--render-failure-reason (or render-reason 'empty)))
               title etag on-stage on-ready on-images)))))))))

(defun etaf-web--handle-fetched-response (job canonical page-dir index-file resp err
                                              callbacks)
  "Handle async fetch response `(RESP ERR)' for JOB using CALLBACKS plist."
  (let ((on-html (plist-get callbacks :on-html))
        (on-script-shell (plist-get callbacks :on-script-shell))
        (on-stage (plist-get callbacks :on-stage))
        (on-ready (plist-get callbacks :on-ready))
        (on-images (plist-get callbacks :on-images))
        (on-error (plist-get callbacks :on-error)))
    (unless (etaf-web--load-job-cancelled job)
      (if err
          (when on-error
            (funcall on-error
                     (list :kind (plist-get err :kind)
                           :message (plist-get err :message)
                           :url canonical
                           :has-cache (and (file-readable-p index-file) t))))
        (let* ((etag (plist-get resp :etag))
               (headers (plist-get resp :headers))
               (html (etaf-web--decode-html
                      (plist-get resp :body-bytes)
                      (plist-get resp :content-type))))
          (unless (and on-html (funcall on-html headers html canonical job))
            (when on-stage (funcall on-stage 'compiling "编译中" 0.55))
            (let* ((rewriter (etaf-web--make-local-image-rewriter page-dir))
                   (compiled (etaf-web--compile html :base-url canonical
                                                :image-rewriter rewriter))
                   (markdown (plist-get compiled :markdown))
                   (title (plist-get compiled :title)))
              (if (not (etaf-web--script-shell-p html markdown))
                  (etaf-web--write-and-finish
                   job canonical page-dir html markdown title etag
                   on-stage on-ready on-images)
                (unless (and on-script-shell
                             (funcall on-script-shell canonical job))
                  (etaf-web--render-script-shell
                   job canonical page-dir html title etag
                   on-stage on-ready on-images))))))))))

(cl-defun etaf-web--load-page-async (source &key force on-html on-script-shell on-stage on-ready on-images on-error)
  "Load SOURCE asynchronously, returning an `etaf-web--load-job' handle.
FORCE bypasses any cached `index.md'.  Optional ON-HTML receives
`(HEADERS HTML CANONICAL JOB)' after decoding HTML (or from cached HTML);
when it returns non-nil, the caller has claimed the page and Tier 1 stops.
Optional ON-SCRIPT-SHELL receives `(CANONICAL JOB)' when HTML is a JS shell;
returning non-nil lets Tier 3 live mode claim the page.
ON-STAGE receives `(STAGE LABEL PROGRESS)'.
ON-READY receives a plist `(:index-file :page-dir :url :title :cached)'.
ON-IMAGES receives INDEX-FILE when background image downloads update it.
ON-ERROR receives `(:kind :message :url :has-cache)'.
Signals `etaf-web-error' synchronously only on invalid SOURCE or unreadable
local HTML files."
  (let* ((validated (etaf-web--validate-source source))
         (kind (plist-get validated :kind))
         (canonical (plist-get validated :canonical))
         (page-dir (etaf-web--page-dir canonical))
         (index-file (expand-file-name "index.md" page-dir))
         (job (etaf-web--load-job-create)))
    (if (eq kind 'file)
        (let* ((raw-bytes (etaf-web--read-file-bytes (plist-get validated :local-path)))
               (html (etaf-web--decode-html raw-bytes nil)))
          (unless (and on-html (funcall on-html nil html canonical job))
            (let* ((rewriter (etaf-web--make-local-image-rewriter page-dir))
                   (compiled (etaf-web--compile html :base-url canonical
                                                :image-rewriter rewriter)))
              (etaf-web--write-and-finish
               job canonical page-dir html
               (plist-get compiled :markdown) (plist-get compiled :title) nil
               on-stage on-ready on-images))))
      (let ((cached-source (and (not force)
                                (etaf-web--read-utf8
                                 (expand-file-name "source.html" page-dir)))))
        (unless (and on-html cached-source
                     (funcall on-html nil cached-source canonical job))
          (if (etaf-web--cache-usable-p index-file cached-source force)
              (etaf-web--serve-cached-page
               job canonical page-dir index-file on-stage on-ready on-images)
            (when on-stage (funcall on-stage 'fetching "抓取中" 0.15))
            (let ((callbacks (list :on-html on-html
                                   :on-script-shell on-script-shell
                                   :on-stage on-stage
                                   :on-ready on-ready
                                   :on-images on-images
                                   :on-error on-error)))
              (etaf-web--job-add-cancel
               job
               (etaf-web--fetch-raw-async
                canonical
                (lambda (resp err)
                  (etaf-web--handle-fetched-response
                   job canonical page-dir index-file resp err callbacks)))))))))
    job))

(provide 'etaf-web-cache)
;;; etaf-web-cache.el ends here
