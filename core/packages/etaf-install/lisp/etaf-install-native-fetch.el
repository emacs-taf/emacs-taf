;;; etaf-install-native-fetch.el --- Sync and async binary fetch for native modules -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Low-level HTTPS/loopback binary download (synchronous for batch mode and
;; non-blocking `make-process' / `url-retrieve' for interactive GUI Emacs),
;; SHA-256 verification and atomic replacement helpers for `etaf-install-native'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar url-http-response-status)
(defvar url-current-object)
(declare-function url-type "url-parse" (cl-x))

(defun etaf-install--file-sha256 (file)
  "Return the lowercase hex SHA-256 digest of FILE's raw bytes."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (downcase (secure-hash 'sha256 (current-buffer)))))

(defun etaf-install--native-validate-url (url)
  "Signal an error unless URL uses HTTPS or loopback HTTP."
  (unless (or (string-prefix-p "https://" url)
              (string-prefix-p "http://127.0.0.1:" url)
              (string-prefix-p "http://localhost:" url))
    (error "Refusing non-HTTPS native binary URL: %s" url)))

(defun etaf-install--native-curl-args (url destination)
  "Return curl command-line arguments to fetch URL into DESTINATION."
  (append
   (list "-fsSL" "--compressed")
   (if (string-prefix-p "https://" url)
       (list "--proto" "=https" "--proto-redir" "=https")
     (list "--proto" "=http,https" "--proto-redir" "=http,https"))
   (list "--noproxy" "127.0.0.1,localhost"
         "--retry" "2"
         "--connect-timeout" "20"
         "--max-time" "300"
         "-o" destination url)))

(defun etaf-install--native-delete-file (file)
  "Best-effort delete of FILE when it exists."
  (when (file-exists-p file)
    (condition-case nil (delete-file file) (file-error nil))))

(defun etaf-install--native-write-http-buffer (buffer url destination)
  "Validate HTTP 200 response in BUFFER from URL and write body to DESTINATION."
  (with-current-buffer buffer
    (let ((status (and (boundp 'url-http-response-status)
                       url-http-response-status)))
      (unless (and (integerp status) (= status 200))
        (error "HTTP %s from %s" (or status "error") url)))
    (when (and (string-prefix-p "https://" url)
               (boundp 'url-current-object)
               url-current-object
               (fboundp 'url-type)
               (not (equal (url-type url-current-object) "https")))
      (error "Refusing non-HTTPS redirect from %s" url))
    (set-buffer-multibyte nil)
    (goto-char (point-min))
    (unless (re-search-forward "\r?\n\r?\n" nil t)
      (error "Malformed HTTP response from %s" url))
    (let ((coding-system-for-write 'no-conversion))
      (write-region (point) (point-max) destination nil 'silent))))

(defun etaf-install--native-download-url (url destination)
  "Download binary URL synchronously to DESTINATION via HTTPS or loopback HTTP."
  (etaf-install--native-validate-url url)
  (let* ((curl (executable-find "curl"))
         (curl-ok
          (and curl
               (zerop (apply #'call-process curl nil nil nil
                             (etaf-install--native-curl-args url destination)))
               (file-exists-p destination))))
    (unless curl-ok
      (etaf-install--native-delete-file destination)
      (let ((buffer (url-retrieve-synchronously url t t 120)))
        (unless buffer
          (error "No response from %s" url))
        (unwind-protect
            (etaf-install--native-write-http-buffer buffer url destination)
          (when (buffer-live-p buffer)
            (kill-buffer buffer)))))))

(defun etaf-install--native-url-retrieve-async (url destination on-done)
  "Fallback non-blocking download of URL to DESTINATION via `url-retrieve'."
  (url-retrieve
   url
   (lambda (status)
     (let ((resp-buf (current-buffer))
           (err-msg nil))
       (unwind-protect
           (condition-case err
               (progn
                 (when-let* ((url-err (plist-get status :error)))
                   (error "%S" url-err))
                 (when-let* ((redir (plist-get status :redirect)))
                   (when (and (string-prefix-p "https://" url)
                              (stringp redir)
                              (not (string-prefix-p "https://" redir)))
                     (error "Refusing non-HTTPS redirect from %s to %s" url redir)))
                 (etaf-install--native-write-http-buffer resp-buf url destination))
             (error
              (etaf-install--native-delete-file destination)
              (setq err-msg (error-message-string err))))
         (when (buffer-live-p resp-buf) (kill-buffer resp-buf)))
       (funcall on-done err-msg)))
   nil t t))

(defun etaf-install--native-curl-sentinel (err-buf destination on-done)
  "Return a process sentinel finishing an async curl download to DESTINATION."
  (lambda (proc _event)
    (when (memq (process-status proc) '(exit signal))
      (let ((ok (and (eq (process-status proc) 'exit)
                     (zerop (process-exit-status proc))
                     (file-exists-p destination)))
            (stderr (if (buffer-live-p err-buf)
                        (with-current-buffer err-buf
                          (string-trim (buffer-string)))
                      "")))
        (when (buffer-live-p err-buf) (kill-buffer err-buf))
        (if ok
            (funcall on-done nil)
          (etaf-install--native-delete-file destination)
          (funcall on-done
                   (if (string-empty-p stderr)
                       (format "curl failed (exit %s)" (process-exit-status proc))
                     stderr)))))))

(defun etaf-install--native-download-url-async (url destination on-done)
  "Download binary URL asynchronously to DESTINATION and call ON-DONE with err/nil."
  (etaf-install--native-validate-url url)
  (let ((curl (executable-find "curl")))
    (if (not curl)
        (etaf-install--native-url-retrieve-async url destination on-done)
      (let ((err-buf (generate-new-buffer " *etaf-install-curl*")))
        (condition-case err
            (make-process
             :name "etaf-install-curl"
             :buffer err-buf
             :connection-type 'pipe
             :noquery t
             :command (cons curl (etaf-install--native-curl-args url destination))
             :sentinel (etaf-install--native-curl-sentinel err-buf destination on-done))
          (file-error
           (when (buffer-live-p err-buf) (kill-buffer err-buf))
           (funcall on-done (error-message-string err))))))))

(defun etaf-install--native-cleanup-retired (dest)
  "Best-effort removal of stale retired `<DEST>.old.*' files."
  (when (and (stringp dest) (not (string-empty-p dest)))
    (let* ((dir (file-name-directory dest))
           (base (file-name-nondirectory dest)))
      (when (and dir (file-directory-p dir) (not (string-empty-p base)))
        (let ((prefix (concat base ".old.")))
          (dolist (name (condition-case nil (directory-files dir nil nil t)
                          (file-error nil)))
            (when (string-prefix-p prefix name)
              (etaf-install--native-delete-file (expand-file-name name dir)))))))))

(defun etaf-install--native-replace-file (src dest)
  "Atomically move staged binary SRC into DEST, handling locked Windows DLLs.
On Windows, an actively loaded `.dll' cannot be overwritten in place, but NTFS
permits renaming it aside before moving the replacement into place."
  (etaf-install--native-cleanup-retired dest)
  (condition-case err
      (rename-file src dest t)
    (file-error
     (if (not (file-exists-p dest))
         (signal (car err) (cdr err))
       (condition-case nil (set-file-modes dest #o755) (file-error nil))
       (let ((retired (format "%s.old.%d-%d"
                              dest (emacs-pid)
                              (round (* 1000.0 (float-time))))))
         (condition-case nil
             (progn
               (rename-file dest retired t)
               (condition-case swap-err
                   (progn
                     (rename-file src dest t)
                     (etaf-install--native-delete-file retired))
                 (error
                  (condition-case nil (rename-file retired dest t) (file-error nil))
                  (signal (car swap-err) (cdr swap-err)))))
           (file-error
            (signal (car err) (cdr err))))))))
  dest)

(defun etaf-install--native-verify-partial (partial destination spec)
  "Verify PARTIAL against SPEC and atomically install it to DESTINATION."
  (let* ((file (plist-get spec :file))
         (expected-size (plist-get spec :size))
         (expected-sha (plist-get spec :sha))
         (actual-size (file-attribute-size (file-attributes partial))))
    (unless (eql actual-size expected-size)
      (error "Size mismatch for %s: expected %d bytes, got %s"
             file expected-size actual-size))
    (let ((actual-sha (etaf-install--file-sha256 partial)))
      (unless (equal actual-sha expected-sha)
        (error "SHA-256 mismatch for %s: expected %s, got %s"
               file expected-sha actual-sha)))
    (set-file-modes partial #o755)
    (etaf-install--native-replace-file partial destination)
    (with-temp-file (concat destination ".sha256")
      (insert expected-sha "\n"))))

(defun etaf-install--native-try-sources-async (sources partial destination spec errors on-done)
  "Walk SOURCES asynchronously to fetch, verify and install into DESTINATION."
  (if (null sources)
      (funcall on-done
               (format "Failed to download verified native module %s: %s"
                       (plist-get spec :file)
                       (mapconcat #'identity (nreverse errors) "; ")))
    (let ((source (car sources))
          (rest (cdr sources)))
      (etaf-install--native-delete-file partial)
      (if (eq (car source) 'local)
          (condition-case lerr
              (progn
                (unless (file-readable-p (cdr source))
                  (error "Missing local artifact %s" (cdr source)))
                (copy-file (cdr source) partial t)
                (etaf-install--native-verify-partial partial destination spec)
                (etaf-install--native-delete-file partial)
                (funcall on-done nil))
            (error
             (etaf-install--native-delete-file partial)
             (etaf-install--native-try-sources-async
              rest partial destination spec
              (cons (format "%s: %s" (cdr source) (error-message-string lerr)) errors)
              on-done)))
        (etaf-install--native-download-url-async
         (cdr source) partial
         (lambda (dl-err)
           (let ((step-err
                  (or dl-err
                      (condition-case verr
                          (progn
                            (etaf-install--native-verify-partial partial destination spec)
                            nil)
                        (error (error-message-string verr))))))
             (etaf-install--native-delete-file partial)
             (if (null step-err)
                 (funcall on-done nil)
               (etaf-install--native-try-sources-async
                rest partial destination spec
                (cons (format "%s: %s" (cdr source) step-err) errors)
                on-done)))))))))

(provide 'etaf-install-native-fetch)
;;; etaf-install-native-fetch.el ends here
