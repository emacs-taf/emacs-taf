;;; etaf-youtube-images.el --- Asynchronous thumbnail cache -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Bounded asynchronous thumbnail cache backed by `etaf-list-cache' (256-entry
;; LRU in-memory image descriptor ring) and `etaf-media-image-cache' (on-disk
;; mtime pruning to `etaf-youtube-images-max-files' and 30s route-proxy TTL),
;; preserving an injectable `:fetcher' boundary for offline tests.

;;; Code:

(require 'cl-lib)
(require 'image)
(require 'json)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)

(defcustom etaf-youtube-images-directory
  (locate-user-emacs-file "etaf-youtube/thumbnails/")
  "Directory holding cached thumbnail files."
  :type 'directory
  :group 'etaf-youtube)

(defcustom etaf-youtube-image-timeout 25
  "Seconds curl may spend on one thumbnail."
  :type 'number
  :group 'etaf-youtube)

(defcustom etaf-youtube-image-workers 4
  "How many thumbnail downloads may run at once."
  :type 'integer
  :group 'etaf-youtube)

(defcustom etaf-youtube-images-max-files 512
  "Maximum cached thumbnail files retained on disk before mtime eviction."
  :type 'integer
  :group 'etaf-youtube)

(defconst etaf-youtube--images-max-memory 256
  "Maximum decoded image descriptors retained in memory per cache.")

(defconst etaf-youtube--route-proxy-ttl 30.0
  "Seconds `etaf-youtube--route-proxy' memoizes `route.json' lookups.")

(defvar etaf-youtube--route-proxy-memo nil
  "Memoized `(FILE EXPIRES-AT MTIME . PROXY)' tuple for `route.json'.")

(cl-defstruct (etaf-youtube-images (:constructor etaf-youtube--images--make))
  "Thumbnail cache with bounded memory/disk LRU and async downloads."
  directory fetcher proxy-fn cache list-cache lru-keys put-count
  media-cache pruned queue active cancels version-ref)

(defun etaf-youtube--delete-file-quietly (path)
  "Delete PATH when it exists, ignoring filesystem races."
  (when (and (stringp path) (file-exists-p path))
    (condition-case nil (delete-file path) (file-error nil))))

(defun etaf-youtube--cancel-fn-quietly (fn)
  "Invoke cancel callback FN when callable, ignoring already-closed errors."
  (when (functionp fn)
    (condition-case nil (funcall fn) ((file-error user-error) nil))))

(defun etaf-youtube--fetch-url (url)
  "Return URL as it should be downloaded, stripping signed AVIF query tokens."
  (if-let* (((string-prefix-p "https://i.ytimg.com/" url))
            (query (string-search "?" url)))
      (substring url 0 query)
    url))

(defun etaf-youtube--route-file ()
  "Return expected `route.json' path in the YouTube XDG data directory."
  (let* ((home (or (getenv "ETAF_YOUTUBE_HOME") (getenv "YOUTUBE_HOME")))
         (base (cond (home home)
                     ((eq system-type 'windows-nt)
                      (expand-file-name "etaf-youtube"
                                        (or (getenv "LOCALAPPDATA")
                                            (expand-file-name "AppData/Local" "~"))))
                     (t (expand-file-name "etaf-youtube"
                                          (or (getenv "XDG_DATA_HOME")
                                              (expand-file-name "~/.local/share")))))))
    (expand-file-name "route.json" base)))

(defun etaf-youtube--route-proxy ()
  "Return the proxy URL recorded in `route.json', memoized for 30s."
  (let* ((candidate (etaf-youtube--route-file))
         (now (float-time))
         (memo etaf-youtube--route-proxy-memo))
    (if (and memo (equal candidate (nth 0 memo)) (< now (nth 1 memo)))
        (cdddr memo)
      (let* ((attrs (file-attributes candidate))
             (mtime (and attrs (file-attribute-modification-time attrs)))
             (proxy
              (if (and mtime memo (equal candidate (nth 0 memo)) (equal mtime (nth 2 memo)))
                  (cdddr memo)
                (when (and attrs (file-readable-p candidate))
                  (condition-case nil
                      (with-temp-buffer
                        (insert-file-contents candidate)
                        (let ((v (plist-get (json-parse-buffer :object-type 'plist) :proxy)))
                          (and (stringp v) (not (string-empty-p v)) v)))
                    ((file-error json-parse-error json-error) nil))))))
        (setq etaf-youtube--route-proxy-memo
              (cons candidate (cons (+ now etaf-youtube--route-proxy-ttl) (cons mtime proxy))))
        proxy))))

(defconst etaf-youtube--proxy-variables
  '("http_proxy" "https_proxy" "all_proxy" "no_proxy"
    "HTTP_PROXY" "HTTPS_PROXY" "ALL_PROXY" "NO_PROXY")
  "Environment variables unset for curl, which receives its route explicitly.")

(defun etaf-youtube--curl-attempt (url file proxy callback)
  "Download URL into FILE through PROXY and call CALLBACK with error and status."
  (let ((job (etaf-process-run
              (append
               (list "curl" "-fsSL" "--max-time"
                     (number-to-string etaf-youtube-image-timeout)
                     "--connect-timeout" "10"
                     "--noproxy" (if proxy "" "*"))
               (when proxy (list "--proxy" proxy))
               (list "--write-out" "%{http_code}" "-o" file url))
              :name "etaf-youtube-image"
              :environment etaf-youtube--proxy-variables
              :callback
              (lambda (result)
                (let ((http-status (string-to-number
                                    (or (plist-get result :output) "")))
                      (message (string-trim (or (plist-get result :stderr) ""))))
                  (cond
                   ((and (eq (plist-get result :status) 'exit)
                         (eql (plist-get result :exit) 0)
                         (file-exists-p file)
                         (> (or (file-attribute-size (file-attributes file)) 0) 0))
                    (funcall callback nil http-status))
                   ((eq (plist-get result :status) 'failed)
                    (funcall callback (plist-get result :message) 0))
                   (t
                    (funcall callback
                             (if (string-empty-p message)
                                 (format "curl exited with status %s"
                                         (plist-get result :exit))
                               message)
                             http-status))))))))
    (lambda () (etaf-process-cancel job))))

(defun etaf-youtube--default-fetcher (images url file callback)
  "Download URL into FILE for IMAGES and call CALLBACK with nil or an error."
  (let* ((proxy-fn (etaf-youtube-images-proxy-fn images))
         (proxy (when (functionp proxy-fn)
                  (condition-case nil
                      (funcall proxy-fn)
                    ((file-error json-parse-error json-error) nil))))
         (fallback (when (and (string-match
                               "\\`https://i\\.ytimg\\.com/vi/\\([A-Za-z0-9_-]+\\)/" url)
                              (not (string-suffix-p "/hqdefault.jpg" url)))
                     (format "https://i.ytimg.com/vi/%s/hqdefault.jpg"
                             (match-string 1 url))))
         (cancelled nil)
         (cancel nil))
    (cl-labels
        ((attempt
          (target routes fallback-url)
          (unless cancelled
            (setq cancel
                  (etaf-youtube--curl-attempt
                   target file (car routes)
                   (lambda (err &optional status)
                     (cond
                      (cancelled nil)
                      ((null err) (funcall callback nil))
                      ((and (eq status 404) fallback-url)
                       (attempt fallback-url routes nil))
                      ((and (or (null status) (zerop status)) (cdr routes))
                       (attempt target (cdr routes) fallback-url))
                      (t (funcall callback err)))))))))
      (attempt url (if proxy (list proxy nil) (list nil)) fallback))
    (lambda ()
      (setq cancelled t)
      (etaf-youtube--cancel-fn-quietly cancel))))

(cl-defun etaf-youtube-images-create (&key directory fetcher proxy-fn)
  "Create a bounded thumbnail cache."
  (let* ((dir (file-name-as-directory (or directory etaf-youtube-images-directory)))
         (pfn (or proxy-fn #'etaf-youtube--route-proxy)))
    (etaf-youtube--images--make
     :directory dir :fetcher (or fetcher #'etaf-youtube--default-fetcher) :proxy-fn pfn
     :cache (make-hash-table :test #'equal)
     :list-cache (etaf-list-cache-create :interval 30)
     :lru-keys nil :put-count 0 :pruned nil :queue nil :active 0
     :media-cache (etaf-media-image-cache-create
                   :cache-dir dir :max-memory-entries etaf-youtube--images-max-memory
                   :max-disk-files (max 1 (or etaf-youtube-images-max-files 512))
                   :proxy-fn pfn :config-ttl etaf-youtube--route-proxy-ttl
                   :timeout (max 1 etaf-youtube-image-timeout))
     :cancels (make-hash-table :test #'equal)
     :version-ref (etaf-ref 0 :name 'etaf-youtube-image-version))))

(defun etaf-youtube-images-version (images)
  "Return IMAGES's completion version ref."
  (etaf-youtube-images-version-ref images))

(defun etaf-youtube--images-bump (images)
  "Increment IMAGES's version so bound cells repaint."
  (setf (etaf-value (etaf-youtube-images-version-ref images))
        (1+ (or (etaf-value (etaf-youtube-images-version-ref images)) 0))))

(defun etaf-youtube--images-lru-put (images url descriptor)
  "Store image DESCRIPTOR for URL in IMAGES's bounded `etaf-list-cache' LRU."
  (let* ((lc (etaf-youtube-images-list-cache images))
         (cap etaf-youtube--images-max-memory)
         (keys (cons url (delete url (etaf-youtube-images-lru-keys images)))))
    (etaf-list-cache-put lc url (list descriptor) 1)
    (cl-incf (etaf-youtube-images-put-count images))
    (while (> (length keys) cap)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (etaf-list-cache-put lc victim nil 0)
        (when (eq (plist-get (gethash victim (etaf-youtube-images-cache images))
                             :status)
                  'ready)
          (remhash victim (etaf-youtube-images-cache images)))))
    (setf (etaf-youtube-images-lru-keys images) keys)
    (when (> (etaf-youtube-images-put-count images) (* 2 cap))
      (let ((fresh (etaf-list-cache-create :interval 30)))
        (dolist (k (reverse keys))
          (when-let* ((rows (etaf-list-cache-rows lc k)))
            (etaf-list-cache-put fresh k rows 1)))
        (setf (etaf-youtube-images-list-cache images) fresh
              (etaf-youtube-images-put-count images) (length keys))))
    descriptor))

(defun etaf-youtube--images-prune-disk (images &optional force)
  "Prune oldest on-disk thumbnails in IMAGES past `etaf-youtube-images-max-files'."
  (when (or force (not (etaf-youtube-images-pruned images)))
    (setf (etaf-youtube-images-pruned images) t)
    (when-let* ((mc (etaf-youtube-images-media-cache images)))
      (etaf-media-image-cache-prune mc))))

(defun etaf-youtube--image-file (images url)
  "Return IMAGES's cached image file for URL, or nil."
  (let* ((directory (etaf-youtube-images-directory images))
         (stem (secure-hash 'sha1 url)))
    (when (file-directory-p directory)
      (car (directory-files directory t
                            (concat "\\`" (regexp-quote stem) "\\.[a-z]+\\'")
                            t)))))

(defun etaf-youtube-images-descriptor (images url)
  "Return URL's bounded LRU image descriptor from IMAGES, or nil."
  (when (and url (not (string-empty-p url)))
    (let ((lc (etaf-youtube-images-list-cache images)))
      (when-let* ((img (car-safe (etaf-list-cache-rows lc url))))
        (setf (etaf-youtube-images-lru-keys images)
              (cons url (delete url (etaf-youtube-images-lru-keys images))))
        (etaf-list-cache-touch lc url)
        img))))

(defun etaf-youtube-images-request (images url)
  "Ensure URL is downloaded into IMAGES; return non-nil when new."
  (when (and url (not (string-empty-p url)))
    (unless (gethash url (etaf-youtube-images-cache images))
      (puthash url (list :status 'queued) (etaf-youtube-images-cache images))
      (setf (etaf-youtube-images-queue images)
            (append (etaf-youtube-images-queue images) (list url)))
      (etaf-youtube--images-pump images)
      t)))

(defun etaf-youtube--images-cap-errors (images)
  "Bound failed status entries in IMAGES so error storms cannot grow unbounded."
  (let ((tbl (etaf-youtube-images-cache images))
        (cap (* 2 etaf-youtube--images-max-memory)))
    (when (> (hash-table-count tbl) cap)
      (let (victims)
        (maphash (lambda (k v)
                   (when (eq (plist-get v :status) 'error)
                     (push k victims)))
                 tbl)
        (dolist (k victims)
          (when (> (hash-table-count tbl) etaf-youtube--images-max-memory)
            (remhash k tbl)))))))

(defun etaf-youtube--images-start-download (images url)
  "Start one asynchronous thumbnail download for URL inside IMAGES."
  (puthash url (list :status 'loading) (etaf-youtube-images-cache images))
  (let* ((directory (etaf-youtube-images-directory images))
         (fetcher (etaf-youtube-images-fetcher images))
         (target (expand-file-name
                  (format "%s.part-%d" (secure-hash 'sha1 url) (emacs-pid))
                  directory)))
    (condition-case err
        (progn
          (unless (file-directory-p directory)
            (make-directory directory t))
          (etaf-youtube--images-prune-disk images)
          (cl-incf (etaf-youtube-images-active images))
          (let ((cancel
                 (funcall
                  fetcher images (etaf-youtube--fetch-url url) target
                  (lambda (problem)
                    (cl-decf (etaf-youtube-images-active images))
                    (remhash url (etaf-youtube-images-cancels images))
                    (if problem
                        (progn
                          (etaf-youtube--delete-file-quietly target)
                          (puthash url (list :status 'error :message problem)
                                   (etaf-youtube-images-cache images))
                          (etaf-youtube--images-cap-errors images)
                          (etaf-youtube--images-bump images))
                      (etaf-youtube--images-finish images url target nil))
                    (etaf-youtube--images-pump images)))))
            (when (eq (plist-get (gethash url (etaf-youtube-images-cache images))
                                 :status)
                      'loading)
              (puthash url cancel (etaf-youtube-images-cancels images)))))
      (error
       (cl-decf (etaf-youtube-images-active images))
       (puthash url (list :status 'error :message (error-message-string err))
                (etaf-youtube-images-cache images))
       (etaf-youtube--images-cap-errors images)
       (etaf-youtube--images-bump images)))))

(defun etaf-youtube--images-pump (images)
  "Start queued IMAGES downloads while workers are available."
  (while (and (etaf-youtube-images-queue images)
              (< (etaf-youtube-images-active images)
                 (max 1 etaf-youtube-image-workers)))
    (let* ((url (pop (etaf-youtube-images-queue images)))
           (file (etaf-youtube--image-file images url)))
      (cond
       (file
        (condition-case nil (set-file-times file) (file-error nil))
        (etaf-youtube--images-finish images url file nil t))
       ((eq (plist-get (gethash url (etaf-youtube-images-cache images)) :status)
            'loading)
        nil)
       (t
        (etaf-youtube--images-start-download images url))))))

(defun etaf-youtube--images-finish (images url file error &optional from-disk)
  "Record URL's downloaded FILE in IMAGES (bounded LRU + disk prune), or ERROR."
  (let ((tbl (etaf-youtube-images-cache images)))
    (if (and file (null error))
        (condition-case problem
            (let ((type (image-type-from-file-header file)))
              (if (null type)
                  (progn
                    (etaf-youtube--delete-file-quietly file)
                    (puthash url '(:status error :message "not a recognized image") tbl))
                (let* ((target (concat (file-name-sans-extension file) "." (symbol-name type)))
                       (final (cond ((equal file target) file)
                                    ((file-exists-p target)
                                     (etaf-youtube--delete-file-quietly file) target)
                                    (t (rename-file file target t) target)))
                       (image (create-image final type nil)))
                  (if (null image)
                      (progn
                        (etaf-youtube--delete-file-quietly final)
                        (puthash url '(:status error :message "cannot decode the image") tbl))
                    (puthash url (list :status 'ready :file final) tbl)
                    (etaf-youtube--images-lru-put images url image)
                    (unless from-disk (etaf-youtube--images-prune-disk images t))))))
          (error
           (etaf-youtube--delete-file-quietly file)
           (puthash url (list :status 'error :message (error-message-string problem)) tbl)))
      (puthash url (list :status 'error :message (or error "download failed")) tbl)))
  (etaf-youtube--images-bump images))

(defun etaf-youtube-images-clear-error (images url)
  "Forget IMAGES's failed URL so a later request may retry it."
  (let ((entry (gethash url (etaf-youtube-images-cache images))))
    (when (eq (plist-get entry :status) 'error)
      (remhash url (etaf-youtube-images-cache images))
      (etaf-youtube--images-bump images))))

(defun etaf-youtube-images-cancel (images)
  "Cancel IMAGES's queued and in-flight downloads."
  (dolist (cancel (hash-table-values (etaf-youtube-images-cancels images)))
    (etaf-youtube--cancel-fn-quietly cancel))
  (clrhash (etaf-youtube-images-cancels images))
  (dolist (url (etaf-youtube-images-queue images))
    (remhash url (etaf-youtube-images-cache images)))
  (setf (etaf-youtube-images-queue images) nil
        (etaf-youtube-images-active images) 0)
  (etaf-youtube--images-bump images))

(provide 'etaf-youtube-images)
;;; etaf-youtube-images.el ends here
