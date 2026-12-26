;;; etaf-agent-context.el --- T=0 context snapshot and package API reader -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Captures the immutable pre-minibuffer (`T=0') workspace context in < 1 ms
;; so the user can switch buffers, scroll, or close windows immediately after
;; submitting a prompt, and extracts authoritative `;;; Commentary:' Public
;; APIs from registered package root files on demand.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agent-theme)

(defun etaf-agent--truncate (text max-len)
  "Return property-free TEXT trimmed and capped at MAX-LEN characters."
  (when (stringp text)
    (let ((clean (substring-no-properties text)))
      (if (> (length clean) max-len)
          (concat (substring clean 0 max-len) "...")
        clean))))

(defun etaf-agent--safe-prin1 (value &optional max-len level length)
  "Format VALUE with bounded `print-level', `print-length', and `print-circle'."
  (let ((print-level (or level 4))
        (print-length (or length 24))
        (print-circle t))
    (etaf-agent--truncate (prin1-to-string value) (or max-len 400))))

(defun etaf-agent--sanitize-list (lst depth)
  "Sanitize list LST up to 20 elements at recursion DEPTH."
  (if (proper-list-p lst)
      (let ((items nil)
            (count 0))
        (dolist (item lst)
          (when (< count 20)
            (push (etaf-agent--sanitize-value item (1+ depth)) items))
          (setq count (1+ count)))
        (let ((res (nreverse items)))
          (if (> count 20) (append res (list '...)) res)))
    (cons (etaf-agent--sanitize-value (car lst) (1+ depth))
          (etaf-agent--sanitize-value (cdr lst) (1+ depth)))))

(defun etaf-agent--sanitize-value (value &optional depth)
  "Convert arbitrary Lisp VALUE into a bounded, readable plain data structure."
  (let ((d (or depth 0)))
    (cond
     ((> d 4) '...)
     ((or (null value) (eq value t) (keywordp value) (numberp value)) value)
     ((symbolp value) value)
     ((stringp value) (etaf-agent--truncate value 3200))
     ((or (etaf-ref-p value) (etaf-computed-p value))
      (etaf-agent--sanitize-value (etaf-untracked (etaf-value value)) (1+ d)))
     ((bufferp value)
      (if (buffer-live-p value)
          (format "#<buffer %s>" (buffer-name value))
        "#<killed-buffer>"))
     ((or (functionp value) (processp value) (hash-table-p value)
          (windowp value) (framep value) (markerp value) (overlayp value))
      (format "#<%s>" (type-of value)))
     ((recordp value)
      (format "#<record %s>" (type-of value)))
     ((vectorp value)
      (cl-loop for idx below (min (length value) 12)
               collect (etaf-agent--sanitize-value (aref value idx) (1+ d))))
     ((consp value)
      (etaf-agent--sanitize-list value d))
     (t (etaf-agent--safe-prin1 value 200 2 8)))))

(defun etaf-agent--host-tree-texts (node budget acc)
  "Collect non-empty `:text' leaves from Host NODE within BUDGET."
  (if (<= (car budget) 0)
      acc
    (let ((txt (plist-get node :text)))
      (when (and (stringp txt) (not (string-empty-p (string-trim txt))))
        (let* ((clean (string-trim (substring-no-properties txt)))
               (take (min (length clean) (car budget))))
          (when (> take 0)
            (push (substring clean 0 take) acc)
            (setcar budget (- (car budget) take))))))
    (dolist (child (plist-get node :children) acc)
      (when (> (car budget) 0)
        (setq acc (etaf-agent--host-tree-texts child budget acc))))))

(defun etaf-agent--visible-excerpt (buffer window)
  "Extract clean 1D reading excerpt from BUFFER (and optional WINDOW)."
  (with-current-buffer buffer
    (let ((rt (etaf-runtime-for-buffer buffer)))
      (if (and rt (etaf-runtime-mounted-p rt))
          (let* ((tree (etaf-runtime-host-tree rt))
                 (budget (list 2800))
                 (chunks (nreverse (etaf-agent--host-tree-texts tree budget nil))))
            (string-join chunks "\n"))
        (let* ((start (if (and window (window-live-p window)
                               (eq (window-buffer window) buffer))
                          (window-start window)
                        (max (point-min) (- (point) 1200))))
               (end (min (point-max) (+ start 2800))))
          (etaf-agent--truncate
           (buffer-substring-no-properties start end) 2800))))))

(defun etaf-agent--strip-el-suffix (path)
  "Strip `.gz', `.elc', and `.el' extensions from PATH."
  (let ((p path))
    (when (string-suffix-p ".gz" p) (setq p (substring p 0 -3)))
    (cond
     ((string-suffix-p ".elc" p) (substring p 0 -4))
     ((string-suffix-p ".el" p) (substring p 0 -3))
     (t p))))

(defun etaf-agent--file-exists-el-p (stem)
  "Return non-nil when STEM exists as `.el', `.el.gz', or `.elc'."
  (or (file-readable-p (concat stem ".el"))
      (file-readable-p (concat stem ".el.gz"))
      (file-readable-p (concat stem ".elc"))))

(defun etaf-agent--mode-package (mode-sym)
  "Resolve owning Emacs package symbol for MODE-SYM via `symbol-file'."
  (when (and (symbolp mode-sym) (not (eq mode-sym 'fundamental-mode)))
    (let ((raw (symbol-file mode-sym 'defun)))
      (if (not (stringp raw))
          (intern (string-remove-suffix "-mode" (symbol-name mode-sym)))
        (let* ((clean (etaf-agent--strip-el-suffix raw))
               (dir (directory-file-name (file-name-directory clean)))
               (parent-name (file-name-nondirectory dir))
               (grand-dir (directory-file-name (file-name-directory dir)))
               (grand-name (file-name-nondirectory grand-dir)))
          (cond
           ((and (equal parent-name "lisp")
                 (etaf-agent--file-exists-el-p
                  (expand-file-name grand-name grand-dir)))
            (intern grand-name))
           (t
            (let* ((stem (string-remove-suffix "-mode" (symbol-name mode-sym)))
                   (parts (split-string stem "-"))
                   (found nil)
                   (len (length parts)))
              (while (and (> len 0) (not found))
                (let ((cand (string-join (seq-take parts len) "-")))
                  (when (etaf-agent--file-exists-el-p (expand-file-name cand dir))
                    (setq found (intern cand))))
                (setq len (1- len)))
              (or found (intern (file-name-nondirectory clean)))))))))))

(defun etaf-agent--capture-origin (buf win)
  "Build `:origin' snapshot plist for live BUF and WIN."
  (with-current-buffer buf
    (let* ((app (etaf-app-id buf))
           (pkg (or app (etaf-agent--mode-package major-mode)))
           (rt (etaf-runtime-for-buffer buf))
           (mounted (and rt (etaf-runtime-mounted-p rt)))
           (meta (when mounted (etaf-runtime-meta rt)))
           (region (when (use-region-p)
                     (etaf-agent--truncate
                      (buffer-substring-no-properties
                       (region-beginning) (region-end))
                      3000)))
           (host-at (when mounted
                      (etaf-runtime-host-text-offset-at rt (point))))
           (focus-ref (when mounted (etaf-focused-host-ref rt)))
           (focus-text (or (and host-at
                                (etaf-agent--truncate (plist-get host-at :text) 600))
                           (etaf-agent--truncate
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))
                            400)))
           (raw-state (etaf-app-state buf)))
      (list :buffer (buffer-name buf)
            :file (buffer-file-name buf)
            :directory default-directory
            :buffer-size (buffer-size)
            :major-mode major-mode
            :package pkg
            :point (point)
            :app app
            :meta (etaf-agent--sanitize-value meta)
            :selection region
            :focused-ref (etaf-agent--sanitize-value focus-ref)
            :focus-text focus-text
            :app-state (etaf-agent--sanitize-value raw-state)
            :visible-excerpt (etaf-agent--visible-excerpt buf win)))))

;;;###autoload
(defun etaf-agent-capture-context (&optional window)
  "Capture an immutable `T=0' workspace snapshot for WINDOW.
WINDOW defaults to `minibuffer-selected-window' when inside a minibuffer,
and otherwise `selected-window'.  Returns a detached plist containing
`:captured-at', `:origin', `:open-apps' and `:registered-apps'."
  (let* ((win (or (and (window-live-p window) window)
                  (minibuffer-selected-window)
                  (selected-window)))
         (buf (let ((b (and (window-live-p win) (window-buffer win))))
                (if (and b (not (minibufferp b)))
                    b
                  (cl-find-if (lambda (x)
                                (and (not (minibufferp x))
                                     (not (string-prefix-p " " (buffer-name x)))))
                              (buffer-list)))))
         (origin (when (buffer-live-p buf)
                   (etaf-agent--capture-origin buf win)))
         (open-apps
          (let (acc (count 0))
            (dolist (b (buffer-list) (nreverse acc))
              (when (and (< count 24)
                         (buffer-live-p b)
                         (not (minibufferp b))
                         (not (string-prefix-p " " (buffer-name b))))
                (with-current-buffer b
                  (let ((aid (etaf-app-id b))
                        (st (etaf-app-state b))
                        (pkg (or (etaf-app-id b)
                                 (etaf-agent--mode-package major-mode)))
                        (vis (not (null (get-buffer-window b t)))))
                    (when (or aid st vis pkg)
                      (setq count (1+ count))
                      (push (list :app aid
                                  :package pkg
                                  :major-mode major-mode
                                  :buffer (buffer-name b)
                                  :has-state (not (null st))
                                  :visible vis)
                            acc))))))))
         (registered
          (mapcar (lambda (m)
                    (list :id (plist-get m :id)
                          :title (plist-get m :title)
                          :feature (or (plist-get m :feature) (plist-get m :id))
                          :category (plist-get m :category)
                          :description (plist-get m :description)))
                  (etaf-app-list))))
    (list :captured-at (format-time-string "%Y-%m-%d %A %H:%M:%S %z")
          :origin origin
          :open-apps open-apps
          :registered-apps registered)))

(defun etaf-agent--resolve-source-file (name)
  "Locate `.el' or `.el.gz' source file for library NAME."
  (let* ((explicit-el (locate-library (concat name ".el")))
         (explicit-gz (locate-library (concat name ".el.gz")))
         (raw (or explicit-el explicit-gz (locate-library name))))
    (cond
     ((and raw (or (string-suffix-p ".el" raw) (string-suffix-p ".el.gz" raw))
           (file-readable-p raw))
      raw)
     ((and raw (string-suffix-p ".elc" raw))
      (let ((src (substring raw 0 -1))
            (src-gz (concat (substring raw 0 -1) ".gz")))
        (cond
         ((file-readable-p src) src)
         ((file-readable-p src-gz) src-gz)
         (t nil))))
     (t nil))))

(defun etaf-agent--reflect-public-functions (prefix)
  "Reflect public `PREFIX-*' function signatures from Emacs `obarray'."
  (let ((pat (concat "\\`" (regexp-quote prefix) "\\(?:-\\|\\'\\)"))
        syms)
    (mapatoms
     (lambda (s)
       (let ((nm (symbol-name s)))
         (when (and (fboundp s)
                    (not (autoloadp (symbol-function s)))
                    (string-match-p pat nm)
                    (not (string-search "--" nm)))
           (push s syms)))))
    (setq syms (seq-take (sort syms (lambda (a b)
                                      (string< (symbol-name a) (symbol-name b))))
                         80))
    (when syms
      (mapconcat
       (lambda (s)
         (let* ((args (help-function-arglist s t))
                (doc (documentation s t))
                (first-line (and (stringp doc) (car (split-string doc "\n")))))
           (format "Function: %s %s%s"
                   s (or args "()")
                   (if first-line (concat " — " first-line) ""))))
       syms "\n"))))

;;;###autoload
(defun etaf-agent-package-api (package)
  "Return the authoritative Public API and reflected signatures for PACKAGE.
Reads `;;; Commentary:' from PACKAGE's root `.el' / `.el.gz' file on
`load-path', and supplements packages that lack explicit `Function:' entries
with live public function signatures reflected from Emacs `obarray'."
  (let* ((sym (if (symbolp package) package (intern (format "%s" package))))
         (manifest (etaf-app-get sym))
         (feat (symbol-name (or (plist-get manifest :feature) sym)))
         (file (etaf-agent--resolve-source-file feat))
         (commentary
          (when (and file (file-readable-p file))
            (with-temp-buffer
              (insert-file-contents file)
              (goto-char (point-min))
              (let ((start (if (re-search-forward "^;;; Commentary:[ \t]*\n" nil t)
                               (point)
                             (point-min)))
                    (end (if (re-search-forward "^;;; Code:[ \t]*$" nil t)
                             (match-beginning 0)
                           (min (point-max) (+ (point-min) 32768)))))
                (string-trim (buffer-substring-no-properties start end))))))
         (has-fn-list (and commentary (string-search "Function:" commentary))))
    (unless has-fn-list
      (require sym nil t))
    (let ((reflected (unless has-fn-list
                       (etaf-agent--reflect-public-functions feat))))
      (cond
       ((and commentary reflected)
        (concat commentary "\n\n;; Reflected Public Functions:\n" reflected))
       (commentary commentary)
       (reflected reflected)
       (t nil)))))

(provide 'etaf-agent-context)
;;; etaf-agent-context.el ends here
