;;; etaf-media-image-cache.el --- Bounded async HTTP & LRU memory/disk image cache -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reusable bounded async HTTP thumbnail/image cache (`etaf-media-image-cache-*')
;; combining:
;; - Deterministic SHA1 local file naming under `:cache-dir' with zero I/O
;; - Memory-cached `:headers-fn' / `:proxy-fn' callbacks (`:config-ttl' 30s)
;; - Coalesced detached `curl' downloads via `etaf-process-run' (`:detached t')
;; - 60-second negative TTL preventing retry storms on failed fetches
;; - Mtime-ordered `:max-disk-files' eviction on disk
;; - Bounded `:max-memory-entries' LRU Emacs image descriptor cache backed by
;;   `etaf-list-cache'

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'image)
(require 'etaf)
(require 'etaf-media-probe)

(defconst etaf-media-image-cache--negative-ttl 60.0
  "Seconds to suppress duplicate retries after a failed image download.")

(defvar etaf-media-image-cache--seq 0
  "Monotonic counter generating collision-free temporary `.part' filenames.")

(cl-defstruct (etaf-media-image-cache
               (:constructor etaf-media-image-cache--make))
  "Bounded async HTTP + LRU memory/disk image cache handle."
  cache-dir max-memory-entries max-disk-files
  headers-fn proxy-fn config-ttl
  curl-program timeout default-ext
  list-cache lru-keys put-count
  inflight inflight-jobs negative
  cached-headers headers-expires
  cached-proxy proxy-expires)

(defun etaf-media-image-cache--normalize-ext (ext fallback)
  "Normalize extension EXT without leading dot, falling back to FALLBACK."
  (let ((clean (and (stringp ext)
                    (downcase (replace-regexp-in-string "\\`\\." "" (string-trim ext))))))
    (if (and clean (not (string-empty-p clean))
             (string-match-p "\\`[a-z0-9]+\\'" clean))
        clean
      fallback)))

(defun etaf-media-image-cache-create (&rest options)
  "Create a bounded async HTTP + LRU memory/disk image cache from OPTIONS.
OPTIONS is a keyword plist supporting:
  `:cache-dir'          required directory path storing downloaded images
  `:max-memory-entries' max cached image descriptors in RAM (default 256)
  `:max-disk-files'     max cached files retained on disk (default 512)
  `:headers-fn'         callback returning HTTP headers alist/list/string
  `:proxy-fn'           callback returning proxy URL string or nil
  `:config-ttl'         seconds caching headers/proxy callbacks (default 30.0)
  `:curl-program'       curl executable name or path (default \"curl\")
  `:timeout'            per-download timeout in seconds (default 15)
  `:default-ext'        fallback file extension (default \"jpg\")."
  (let ((dir (plist-get options :cache-dir))
        (max-mem (or (plist-get options :max-memory-entries) 256))
        (max-disk (or (plist-get options :max-disk-files) 512))
        (headers-fn (plist-get options :headers-fn))
        (proxy-fn (plist-get options :proxy-fn))
        (cfg-ttl (or (plist-get options :config-ttl) 30.0))
        (curl (or (plist-get options :curl-program) "curl"))
        (timeout (or (plist-get options :timeout) 15))
        (def-ext (etaf-media-image-cache--normalize-ext
                  (plist-get options :default-ext) "jpg")))
    (unless (and (stringp dir) (not (string-empty-p (string-trim dir))))
      (user-error "Image cache requires a non-empty :cache-dir string: %S" dir))
    (unless (and (integerp max-mem) (> max-mem 0))
      (user-error ":max-memory-entries must be a positive integer: %S" max-mem))
    (unless (and (integerp max-disk) (> max-disk 0))
      (user-error ":max-disk-files must be a positive integer: %S" max-disk))
    (unless (and (numberp cfg-ttl) (>= cfg-ttl 0))
      (user-error ":config-ttl must be a non-negative number: %S" cfg-ttl))
    (unless (and (numberp timeout) (> timeout 0))
      (user-error ":timeout must be a positive number: %S" timeout))
    (etaf-media-image-cache--make
     :cache-dir (expand-file-name dir)
     :max-memory-entries max-mem
     :max-disk-files max-disk
     :headers-fn headers-fn
     :proxy-fn proxy-fn
     :config-ttl (float cfg-ttl)
     :curl-program curl
     :timeout timeout
     :default-ext def-ext
     :list-cache (etaf-list-cache-create :interval (max 1 (round cfg-ttl)))
     :lru-keys nil
     :put-count 0
     :inflight (make-hash-table :test #'equal)
     :inflight-jobs (make-hash-table :test #'equal)
     :negative (make-hash-table :test #'equal)
     :headers-expires 0.0
     :proxy-expires 0.0)))

(defun etaf-media-image-cache-file (cache url)
  "Return deterministic SHA1-named local path under CACHE for URL without I/O."
  (unless (etaf-media-image-cache-p cache)
    (signal 'wrong-type-argument (list 'etaf-media-image-cache-p cache)))
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((raw-ext (etaf-media--source-extension url))
           (ext (if (member raw-ext etaf-media-image-extensions)
                    raw-ext
                  (etaf-media-image-cache-default-ext cache))))
      (expand-file-name (format "%s.%s" (sha1 url) ext)
                        (etaf-media-image-cache-cache-dir cache)))))

;;;; Config TTL & curl Argument Builder

(defun etaf-media-image-cache--call-config-fn (fn url)
  "Call optional 0-arg or 1-arg config callback FN (passing URL if accepted)."
  (when (functionp fn)
    (let ((arity (func-arity fn)))
      (if (and (integerp (car arity)) (>= (car arity) 1))
          (funcall fn url)
        (funcall fn)))))

(defun etaf-media-image-cache--resolve-headers (cache url)
  "Return HTTP headers for CACHE and URL, honoring `:config-ttl' memoization."
  (let ((fn (etaf-media-image-cache-headers-fn cache)))
    (when (functionp fn)
      (let ((now (float-time))
            (ttl (etaf-media-image-cache-config-ttl cache))
            (arity (func-arity fn)))
        (if (and (integerp (car arity)) (>= (car arity) 1))
            (funcall fn url)
          (if (< now (etaf-media-image-cache-headers-expires cache))
              (etaf-media-image-cache-cached-headers cache)
            (let ((val (etaf-media-image-cache--call-config-fn fn url)))
              (setf (etaf-media-image-cache-cached-headers cache) val
                    (etaf-media-image-cache-headers-expires cache) (+ now ttl))
              val)))))))

(defun etaf-media-image-cache--resolve-proxy (cache url)
  "Return HTTP proxy string for CACHE and URL, honoring `:config-ttl'."
  (let ((fn (etaf-media-image-cache-proxy-fn cache)))
    (when (functionp fn)
      (let ((now (float-time))
            (ttl (etaf-media-image-cache-config-ttl cache))
            (arity (func-arity fn)))
        (if (and (integerp (car arity)) (>= (car arity) 1))
            (funcall fn url)
          (if (< now (etaf-media-image-cache-proxy-expires cache))
              (etaf-media-image-cache-cached-proxy cache)
            (let ((val (etaf-media-image-cache--call-config-fn fn url)))
              (setf (etaf-media-image-cache-cached-proxy cache) val
                    (etaf-media-image-cache-proxy-expires cache) (+ now ttl))
              val)))))))

(defconst etaf-media-image-cache--sensitive-header-regexp
  (concat "\\`\\(?:authorization\\|proxy-authorization\\|cookie\\|set-cookie"
          "\\|.*\\(?:token\\|secret\\|api-key\\|apikey\\|password\\|passwd"
          "\\|session\\|credential\\|auth\\).*\\)\\'")
  "Case-insensitive regexp matching sensitive HTTP header names.")

(defun etaf-media-image-cache--parse-headers (headers)
  "Normalize and validate HEADERS into `(NAME . VALUE)' pairs.
Rejects CR, LF, NUL, and malformed header names to prevent header injection."
  (let ((pairs nil))
    (cond
     ((null headers) nil)
     ((stringp headers)
      (dolist (line (split-string headers "\r?\n" t))
        (unless (string-match "\\`\\([^:\r\n]+\\):[ \t]*\\([^\r\n]*\\)\\'" line)
          (user-error "Malformed image cache HTTP header: %S" line))
        (let ((k (match-string 1 line))
              (v (match-string 2 line)))
          (push (cons (string-trim k) (string-trim v)) pairs))))
     ((hash-table-p headers)
      (maphash (lambda (k v)
                 (push (cons (format "%s" k) (format "%s" v)) pairs))
               headers))
     ((listp headers)
      (dolist (entry headers)
        (cond
         ((and (consp entry) (not (listp (cdr entry))))
          (push (cons (format "%s" (car entry)) (format "%s" (cdr entry))) pairs))
         ((stringp entry)
          (when (string-match-p "[\r\n]" entry)
            (user-error "HTTP header must not contain CR/LF: %S" entry))
          (unless (string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" entry)
            (user-error "Malformed image cache HTTP header: %S" entry))
          (let ((k (match-string 1 entry))
                (v (match-string 2 entry)))
            (push (cons (string-trim k) (string-trim v)) pairs)))
         (t (user-error "Invalid image cache HTTP header entry: %S" entry)))))
     (t (user-error "Invalid image cache HTTP headers: %S" headers)))
    (setq pairs (nreverse pairs))
    (dolist (pair pairs)
      (let ((name (car pair))
            (val (cdr pair)))
        (unless (string-match-p "\\`[!#$%&'*+.^_`|~0-9A-Za-z-]+\\'" name)
          (user-error "Invalid HTTP header name: %S" name))
        (when (string-match-p "[\r\n\0]" val)
          (user-error "HTTP header value contains forbidden control char: %S" name))))
    pairs))

(defun etaf-media-image-cache--curl-quote (str)
  "Quote STR for curl `-K -' stdin config syntax."
  (concat "\""
          (replace-regexp-in-string
           "[\\\\\"]" (lambda (m) (concat "\\" m)) str t t)
          "\""))

(defun etaf-media-image-cache--build-curl-request (headers proxy)
  "Split validated HEADERS and PROXY into `(CLI-ARGS . STDIN-CONFIG)'.
Sensitive headers and proxies containing credentials travel via `-K -' stdin
config instead of CLI arguments visible in `ps'."
  (let ((cli nil)
        (cfg nil))
    (when (and (stringp proxy) (not (string-empty-p proxy)))
      (when (string-match-p "[\r\n\0]" proxy)
        (user-error "Image cache proxy contains forbidden control characters"))
      (if (string-match-p "@" proxy)
          (push (format "proxy = %s\n"
                        (etaf-media-image-cache--curl-quote proxy))
                cfg)
        (setq cli (append cli (list "-x" proxy)))))
    (dolist (pair (etaf-media-image-cache--parse-headers headers))
      (let ((line (format "%s: %s" (car pair) (cdr pair))))
        (if (string-match-p etaf-media-image-cache--sensitive-header-regexp
                            (downcase (car pair)))
            (push (format "header = %s\n"
                          (etaf-media-image-cache--curl-quote line))
                  cfg)
          (setq cli (append cli (list "-H" line))))))
    (if cfg
        (cons (append cli (list "-K" "-"))
              (apply #'concat (nreverse cfg)))
      (cons cli nil))))

;;;; LRU Memory Cache Backed by `etaf-list-cache'

(defun etaf-media-image-cache--lru-touch (cache key)
  "Promote KEY to most-recently-used position in CACHE's memory LRU ring."
  (let ((lc (etaf-media-image-cache-list-cache cache))
        (keys (etaf-media-image-cache-lru-keys cache)))
    (when (member key keys)
      (setf (etaf-media-image-cache-lru-keys cache)
            (cons key (delete key keys)))
      (etaf-list-cache-touch lc key))))

(defun etaf-media-image-cache--lru-compact (cache)
  "Rebuild CACHE's `etaf-list-cache' keeping only active `lru-keys'."
  (let ((old-lc (etaf-media-image-cache-list-cache cache))
        (new-lc (etaf-list-cache-create
                 :interval (max 1 (round (etaf-media-image-cache-config-ttl cache))))))
    (dolist (k (reverse (etaf-media-image-cache-lru-keys cache)))
      (when-let* ((rows (etaf-list-cache-rows old-lc k)))
        (etaf-list-cache-put new-lc k rows 1)))
    (setf (etaf-media-image-cache-list-cache cache) new-lc
          (etaf-media-image-cache-put-count cache)
          (length (etaf-media-image-cache-lru-keys cache)))))

(defun etaf-media-image-cache--lru-put (cache key value)
  "Store VALUE under KEY in CACHE's bounded `etaf-list-cache' LRU."
  (let* ((lc (etaf-media-image-cache-list-cache cache))
         (max-mem (etaf-media-image-cache-max-memory-entries cache))
         (keys (cons key (delete key (etaf-media-image-cache-lru-keys cache)))))
    (etaf-list-cache-put lc key (list value) 1)
    (cl-incf (etaf-media-image-cache-put-count cache))
    (while (> (length keys) max-mem)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (etaf-list-cache-put lc victim nil 0)))
    (setf (etaf-media-image-cache-lru-keys cache) keys)
    (when (> (etaf-media-image-cache-put-count cache) (* 2 max-mem))
      (etaf-media-image-cache--lru-compact cache))
    value))

(defun etaf-media-image-cache--evict-file-from-mem (cache file)
  "Remove any memory-cached image descriptors pointing at FILE."
  (let ((lc (etaf-media-image-cache-list-cache cache))
        (kept nil))
    (dolist (k (etaf-media-image-cache-lru-keys cache))
      (let ((val (car-safe (etaf-list-cache-rows lc k))))
        (if (or (equal val file)
                (and (consp val) (eq (car val) 'image)
                     (equal (plist-get (cdr val) :file) file)))
            (etaf-list-cache-put lc k nil 0)
          (push k kept))))
    (setf (etaf-media-image-cache-lru-keys cache) (nreverse kept))))

;;;; Disk Pruning, Async Download & Image Descriptor Access

(defun etaf-media-image-cache--disk-entries (cache)
  "Return list of `(PATH . MTIME-FLOAT)' for completed files in CACHE."
  (let ((dir (etaf-media-image-cache-cache-dir cache))
        (entries nil))
    (when (file-directory-p dir)
      (dolist (file (directory-files dir t "\\`[^.]"))
        (when (and (not (string-match-p "\\.part-[0-9]+" file))
                   (file-regular-p file))
          (when-let* ((attrs (file-attributes file)))
            (push (cons file (float-time (file-attribute-modification-time attrs)))
                  entries)))))
    entries))

(defun etaf-media-image-cache-prune (cache)
  "Prune oldest cached files in CACHE beyond `:max-disk-files'.
Return the deleted file count."
  (unless (etaf-media-image-cache-p cache)
    (signal 'wrong-type-argument (list 'etaf-media-image-cache-p cache)))
  (let* ((entries (etaf-media-image-cache--disk-entries cache))
         (limit (etaf-media-image-cache-max-disk-files cache))
         (excess (- (length entries) limit))
         (deleted 0))
    (when (> excess 0)
      (let ((sorted (sort entries (lambda (a b) (< (cdr a) (cdr b))))))
        (dotimes (i excess)
          (let ((victim (car (nth i sorted))))
            (etaf-media-image-cache--evict-file-from-mem cache victim)
            (condition-case nil
                (progn
                  (delete-file victim)
                  (cl-incf deleted))
              (file-error nil))))))
    deleted))

(defun etaf-media-image-cache--settle-download (cache url path part-file res)
  "Handle `curl' job settlement RES for URL into PATH from PART-FILE."
  (let* ((inflight (etaf-media-image-cache-inflight cache))
         (jobs (etaf-media-image-cache-inflight-jobs cache))
         (active (not (eq (gethash url inflight :cleared) :cleared)))
         (cbs (and active (nreverse (gethash url inflight))))
         (attrs (and active (file-exists-p part-file) (file-attributes part-file)))
         (ok (and active
                  (eq (plist-get res :status) 'exit)
                  (eql (plist-get res :exit) 0)
                  attrs
                  (> (or (file-attribute-size attrs) 0) 0))))
    (remhash url inflight)
    (remhash url jobs)
    (cond
     ((not active)
      (when (file-exists-p part-file)
        (condition-case nil (delete-file part-file) (file-error nil))))
     ((not ok)
      (when (file-exists-p part-file)
        (condition-case nil (delete-file part-file) (file-error nil)))
      (puthash url (+ (float-time) etaf-media-image-cache--negative-ttl)
               (etaf-media-image-cache-negative cache)))
     (t
      (condition-case nil
          (progn
            (make-directory (file-name-directory path) t)
            (rename-file part-file path t))
        (file-error
         (when (file-exists-p part-file)
           (condition-case nil (delete-file part-file) (file-error nil)))))
      (if (not (file-exists-p path))
          (puthash url (+ (float-time) etaf-media-image-cache--negative-ttl)
                   (etaf-media-image-cache-negative cache))
        (remhash url (etaf-media-image-cache-negative cache))
        (etaf-media-image-cache--lru-put cache (cons :path url) path)
        (etaf-media-image-cache-prune cache)
        (dolist (cb cbs)
          (when (functionp cb)
            (funcall cb path))))))))

(defun etaf-media-image-cache--start-download (cache url path on-ready)
  "Start or coalesce an async download for URL into PATH in CACHE."
  (let* ((inflight (etaf-media-image-cache-inflight cache))
         (jobs (etaf-media-image-cache-inflight-jobs cache))
         (existing (gethash url inflight :miss)))
    (if (not (eq existing :miss))
        (when (functionp on-ready)
          (puthash url (cons on-ready existing) inflight))
      (let* ((timeout (etaf-media-image-cache-timeout cache))
             (hdrs (etaf-media-image-cache--resolve-headers cache url))
             (proxy (etaf-media-image-cache--resolve-proxy cache url))
             (req (etaf-media-image-cache--build-curl-request hdrs proxy))
             (part (format "%s.part-%d-%d"
                           path (emacs-pid)
                           (cl-incf etaf-media-image-cache--seq)))
             (cmd (append
                   (list (etaf-media-image-cache-curl-program cache)
                         "-fsSL"
                         "--max-time" (number-to-string (ceiling timeout))
                         "-o" part)
                   (car req)
                   (list "--" url))))
        (puthash url (if (functionp on-ready) (list on-ready) nil) inflight)
        (condition-case err
            (progn
              (make-directory (etaf-media-image-cache-cache-dir cache) t)
              (let ((job (etaf-process-run
                          cmd
                          :detached t
                          :timeout (+ timeout 5)
                          :input (cdr req)
                          :name "etaf-media-image-curl"
                          :callback
                          (lambda (res)
                            (etaf-media-image-cache--settle-download
                             cache url path part res)))))
                (puthash url (cons job part) jobs)))
          (error
           (remhash url inflight)
           (remhash url jobs)
           (when (file-exists-p part)
             (condition-case nil (delete-file part) (file-error nil)))
           (signal (car err) (cdr err))))))))

(defun etaf-media-image-cache-get (cache url &optional on-ready)
  "Return cached local file path for URL in CACHE, or schedule async download.
When URL is already present on disk, touches LRU order and returns the path
immediately.  Otherwise returns nil and starts a detached `curl' download
\(coalescing duplicate in-flight requests for URL, enforcing a 60s negative
TTL on failure, pruning beyond `:max-disk-files', and invoking all queued
ON-READY callbacks with `(PATH)' on completion)."
  (unless (etaf-media-image-cache-p cache)
    (signal 'wrong-type-argument (list 'etaf-media-image-cache-p cache)))
  (when-let* ((path (etaf-media-image-cache-file cache url)))
    (let ((attrs (file-attributes path)))
      (cond
       ((and attrs (> (or (file-attribute-size attrs) 0) 0))
        (condition-case nil (set-file-times path) (file-error nil))
        (if (member (cons :path url) (etaf-media-image-cache-lru-keys cache))
            (etaf-media-image-cache--lru-touch cache (cons :path url))
          (etaf-media-image-cache--lru-put cache (cons :path url) path))
        path)
       ((let ((until (gethash url (etaf-media-image-cache-negative cache))))
          (and until (< (float-time) until)))
        nil)
       (t
        (etaf-media-image-cache--start-download cache url path on-ready)
        nil)))))

(defun etaf-media-image-cache--fallback-type (path)
  "Infer Emacs image type symbol from file extension of PATH."
  (pcase (etaf-media--source-extension path)
    ((or "jpg" "jpeg") 'jpeg)
    ("png" 'png)
    ("gif" 'gif)
    ("webp" 'webp)
    ("svg" 'svg)
    (_ 'jpeg)))

(defun etaf-media-image-cache-image (cache url &rest image-props)
  "Return bounded LRU-cached Emacs image descriptor for downloaded URL, or nil.
IMAGE-PROPS are forwarded to `create-image' (e.g. `:max-width', `:max-height')."
  (unless (etaf-media-image-cache-p cache)
    (signal 'wrong-type-argument (list 'etaf-media-image-cache-p cache)))
  (when-let* ((path (etaf-media-image-cache-file cache url))
              (attrs (file-attributes path))
              ((> (or (file-attribute-size attrs) 0) 0)))
    (let* ((key (list :image url image-props))
           (lc (etaf-media-image-cache-list-cache cache))
           (hit (and (member key (etaf-media-image-cache-lru-keys cache))
                     (car-safe (etaf-list-cache-rows lc key)))))
      (if hit
          (progn
            (etaf-media-image-cache--lru-touch cache key)
            hit)
        (let ((img (or (when (fboundp 'create-image)
                         (condition-case nil
                             (apply #'create-image path nil nil image-props)
                           ((file-error wrong-type-argument) nil)))
                       (append (list 'image
                                     :type (etaf-media-image-cache--fallback-type path)
                                     :file path)
                               image-props))))
          (etaf-media-image-cache--lru-put cache key img))))))

(defun etaf-media-image-cache-clear (cache &optional delete-disk)
  "Clear CACHE's memory entries, in-flight jobs, negative TTLs, and optional disk."
  (unless (etaf-media-image-cache-p cache)
    (signal 'wrong-type-argument (list 'etaf-media-image-cache-p cache)))
  (let ((jobs (etaf-media-image-cache-inflight-jobs cache)))
    (clrhash (etaf-media-image-cache-inflight cache))
    (maphash (lambda (_url entry)
               (when (car entry)
                 (etaf-process-cancel (car entry)))
               (when (and (stringp (cdr entry)) (file-exists-p (cdr entry)))
                 (condition-case nil (delete-file (cdr entry)) (file-error nil))))
             jobs)
    (clrhash jobs))
  (setf (etaf-media-image-cache-list-cache cache)
        (etaf-list-cache-create
         :interval (max 1 (round (etaf-media-image-cache-config-ttl cache))))
        (etaf-media-image-cache-lru-keys cache) nil
        (etaf-media-image-cache-put-count cache) 0
        (etaf-media-image-cache-cached-headers cache) nil
        (etaf-media-image-cache-headers-expires cache) 0.0
        (etaf-media-image-cache-cached-proxy cache) nil
        (etaf-media-image-cache-proxy-expires cache) 0.0)
  (clrhash (etaf-media-image-cache-negative cache))
  (when delete-disk
    (dolist (entry (etaf-media-image-cache--disk-entries cache))
      (condition-case nil (delete-file (car entry)) (file-error nil))))
  t)

(provide 'etaf-media-image-cache)
;;; etaf-media-image-cache.el ends here
