;;; etaf-agent-backend.el --- Non-blocking async LLM transport -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Runs non-blocking OpenAI-compatible Chat Completions requests over
;; `etaf-process-run' and `curl' using mode-0600 temporary config files so
;; API credentials never appear in process argument lists.  Also supports
;; `etaf-agent-backend-function' for offline tests and custom transports.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agent-theme)

(defun etaf-agent--resolve-api-key ()
  "Resolve configured API key from `etaf-agent-api-key' or environment."
  (let ((raw (cond
              ((functionp etaf-agent-api-key) (funcall etaf-agent-api-key))
              ((stringp etaf-agent-api-key) etaf-agent-api-key)
              (t (or (getenv "DEEPSEEK_API_KEY")
                     (getenv "OPENAI_API_KEY"))))))
    (and (stringp raw) (not (string-empty-p (string-trim raw)))
         (string-trim raw))))

(defun etaf-agent--delete-file-quietly (file)
  "Delete temporary FILE if it exists."
  (when (and (stringp file) (file-exists-p file))
    (condition-case nil (delete-file file) (file-error nil))))

(defun etaf-agent--write-private-temp (prefix suffix content)
  "Write UTF-8 CONTENT to a mode-0600 temp file with PREFIX and SUFFIX."
  (let ((umask (default-file-modes))
        file)
    (unwind-protect
        (progn
          (set-default-file-modes #o600)
          (setq file (make-temp-file prefix nil suffix))
          (set-file-modes file #o600)
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region content nil file nil 'silent))
          file)
      (set-default-file-modes umask))))

(defun etaf-agent--try-parse-json (str)
  "Parse JSON string STR as plist, returning nil on `json-parse-error'."
  (condition-case nil
      (json-parse-string str
                         :object-type 'plist
                         :array-type 'list
                         :null-object nil
                         :false-object :false)
    (json-parse-error nil)))

(defun etaf-agent--extract-json-object (text)
  "Parse the JSON object from LLM response TEXT (stripping code fences)."
  (when (stringp text)
    (let* ((trimmed (string-trim text))
           (unwrapped
            (if (string-match
                 "\\`[ \t\n]*```\\(?:json\\)?[ \t]*\n\\(\\(?:.\\|\n\\)*?\\)\n```[ \t\n]*\\'"
                 trimmed)
                (match-string 1 trimmed)
              trimmed)))
      (or (etaf-agent--try-parse-json unwrapped)
          (let ((first-brace (string-search "{" unwrapped))
                (last-brace (let ((idx nil) (pos 0))
                              (while (setq pos (string-search "}" unwrapped pos))
                                (setq idx pos pos (1+ pos)))
                              idx)))
            (when (and first-brace last-brace (> last-brace first-brace))
              (etaf-agent--try-parse-json
               (substring unwrapped first-brace (1+ last-brace)))))))))

(defun etaf-agent--extract-http-reply (raw)
  "Extract assistant message string or error reason from raw HTTP JSON RAW."
  (let ((parsed (etaf-agent--try-parse-json (string-trim (or raw "")))))
    (cond
     ((not (listp parsed))
      (cons :error "Malformed JSON response from model endpoint"))
     ((plist-get parsed :error)
      (let ((err (plist-get parsed :error)))
        (cons :error (or (and (listp err) (plist-get err :message))
                         (format "%s" err)))))
     (t
      (let* ((choices (plist-get parsed :choices))
             (first (car-safe choices))
             (msg (and (listp first) (plist-get first :message)))
             (content (and (listp msg) (plist-get msg :content))))
        (if (and (stringp content) (not (string-empty-p (string-trim content))))
            (cons :ok content)
          (cons :error "Empty assistant content from model endpoint")))))))

(defun etaf-agent--deliver-process-result (res on-done on-error)
  "Dispatch settled process result RES to ON-DONE or ON-ERROR."
  (let ((st (plist-get res :status))
        (code (plist-get res :exit))
        (out (plist-get res :output))
        (err (plist-get res :stderr)))
    (if (and (eq st 'exit) (eql code 0))
        (let ((decoded (etaf-agent--extract-http-reply out)))
          (if (eq (car decoded) :ok)
              (funcall on-done (cdr decoded))
            (funcall on-error (cdr decoded))))
      (funcall on-error
               (or (and (stringp err)
                        (not (string-empty-p (string-trim err)))
                        (string-trim err))
                   (plist-get res :message)
                   (format "HTTP process failed (%s, exit %s)" st code))))))

(defun etaf-agent--build-payload (messages)
  "Serialize chat MESSAGES into an OpenAI-compatible JSON request string."
  (let ((vec-msgs
         (vconcat
          (mapcar (lambda (m)
                    (list :role (plist-get m :role)
                          :content (plist-get m :content)))
                  messages))))
    (json-serialize
     (list :model etaf-agent-model
           :temperature 0.1
           :response_format '(:type "json_object")
           :messages vec-msgs))))

(defun etaf-agent--request (messages on-done on-error)
  "Send chat MESSAGES asynchronously; invoke ON-DONE or ON-ERROR once.
Returns a zero-argument cancel function."
  (if (functionp etaf-agent-backend-function)
      (funcall etaf-agent-backend-function messages on-done on-error)
    (let ((curl (executable-find etaf-agent-curl-program))
          (api-key (etaf-agent--resolve-api-key)))
      (if (not curl)
          (progn
            (funcall on-error (format "Executable not found: %s" etaf-agent-curl-program))
            nil)
        (let* ((payload (etaf-agent--build-payload messages))
               (payload-file
                (etaf-agent--write-private-temp "etaf-agent-body-" ".json" payload))
               (cfg-lines
                (concat "header = \"Content-Type: application/json\"\n"
                        (if api-key
                            (format "header = \"Authorization: Bearer %s\"\n"
                                    (replace-regexp-in-string "[\"\\\\]" "" api-key))
                          "")))
               (cfg-file
                (etaf-agent--write-private-temp "etaf-agent-cfg-" ".conf" cfg-lines))
               (settled nil)
               (cleanup
                (lambda ()
                  (etaf-agent--delete-file-quietly payload-file)
                  (etaf-agent--delete-file-quietly cfg-file)))
               (job
                (etaf-process-run
                 (list curl "-sS" "-X" "POST" etaf-agent-endpoint
                       "-K" cfg-file
                       "--data-binary" (concat "@" payload-file))
                 :name "etaf-agent-http"
                 :timeout etaf-agent-request-timeout
                 :output 'string
                 :callback
                 (lambda (res)
                   (unless settled
                     (setq settled t)
                     (funcall cleanup)
                     (etaf-agent--deliver-process-result res on-done on-error))))))
          (lambda ()
            (unless settled
              (setq settled t)
              (when (and job (etaf-process-live-p job))
                (etaf-process-cancel job))
              (funcall cleanup))))))))

(provide 'etaf-agent-backend)
;;; etaf-agent-backend.el ends here
