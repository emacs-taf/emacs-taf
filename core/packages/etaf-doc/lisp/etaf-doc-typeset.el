;;; etaf-doc-typeset.el --- Shared native QuickJS SVG math & diagram worker -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Single process-wide QuickJS native typesetting coordinator
;; (`etaf-doc-typeset-native') shared across ETAF document renderers, plus
;; 12-role page color extraction, Pele/MathJax theme option builders, SVG
;; sanitization/tinting, and 120s failed-TTL retry tracking.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'etaf)
(require 'etaf-doc-theme)
(require 'etaf-doc-svg)
(require 'etaf-doc-cache)

(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function create-image "image" (file-or-data &optional type data-p &rest props))
(declare-function etaf-doc--native-submit "ext:etaf-doc-typeset-native" (id kind source options timeout))
(declare-function etaf-doc--native-poll "ext:etaf-doc-typeset-native" ())
(declare-function etaf-doc--native-cancel "ext:etaf-doc-typeset-native" (id))
(declare-function etaf-doc--native-channel "ext:etaf-doc-typeset-native" (process))
(declare-function etaf-doc--native-shutdown "ext:etaf-doc-typeset-native" ())
(declare-function etaf-doc--native-info "ext:etaf-doc-typeset-native" ())

(defconst etaf-doc-typeset--native-version "1"
  "Native dynamic module ABI/content version expected by this Elisp layer.")

(defconst etaf-doc-typeset--default-scale 2
  "Default pixel density multiplier for rendered SVGs.")

(defconst etaf-doc-typeset--max-in-flight 32
  "Maximum concurrent jobs pushed into the native QuickJS worker at once.")

(defconst etaf-doc-typeset--timeout-ms 10000
  "Default per-job timeout in milliseconds for the embedded QuickJS worker.")

(defconst etaf-doc-typeset--failed-ttl 120
  "Default seconds before a failed typeset cache key expires for retry.")

(defconst etaf-doc-typeset--max-failed 512
  "Maximum entries retained in `etaf-doc-typeset--failed'.")

(defconst etaf-doc-typeset--fonts
  '("LXGW WenKai" "LXGW WenKai Mono" "PingFang SC" "Hiragino Sans GB"
    "Helvetica Neue" "Arial" "sans-serif")
  "Fallback font stack for Mermaid diagrams and formulas including CJK glyphs.")

(defconst etaf-doc-typeset--mono-fonts
  '("LXGW WenKai Mono" "Menlo" "Monaco" "DejaVu Sans Mono" "monospace")
  "Monospace font stack for code labels inside diagrams.")

(defvar etaf-doc-typeset--native-failed nil
  "Cons of (PATH . MTIME) when loading that native binary failed.")

(defvar etaf-doc-typeset--native-loaded nil
  "Path of the loaded native typesetting module, or nil.")

(defvar etaf-doc-typeset--requests (make-hash-table :test #'eql)
  "Active or queued native typeset requests keyed by integer request id.")

(defvar etaf-doc-typeset--submitted (make-hash-table :test #'eql)
  "Request ids currently submitted to the native worker and not yet polled.")

(defvar etaf-doc-typeset--waiting nil
  "FIFO queue of native typeset entries awaiting a worker slot.")

(defvar etaf-doc-typeset--in-flight 0
  "Number of jobs currently submitted to the native QuickJS worker thread.")

(defvar etaf-doc-typeset--serial 0
  "Monotonic request id counter for native typeset jobs.")

(defvar etaf-doc-typeset--channel nil
  "Live wakeup pipe process signaled by the native QuickJS worker.")

(defvar etaf-doc-typeset--timer nil
  "Safety poll timer draining completions while native jobs are in flight.")

(defvar etaf-doc-typeset--failed (make-hash-table :test #'equal)
  "Failed typeset cache keys mapped to `(TIMESTAMP . MESSAGE)'.")

;;; ---------------------------------------------------------------------------
;;; 120s failed-TTL retry tracking
;;; ---------------------------------------------------------------------------

(defun etaf-doc-typeset-failed-p (key &optional ttl)
  "Return failure message when KEY failed within TTL seconds (default 120).
Automatically evicts expired entries and returns nil when KEY may retry."
  (when-let* ((entry (gethash key etaf-doc-typeset--failed)))
    (let ((limit (or ttl etaf-doc-typeset--failed-ttl)))
      (if (and (consp entry) (< (- (float-time) (car entry)) limit))
          (cdr entry)
        (remhash key etaf-doc-typeset--failed)
        nil))))

(defun etaf-doc-typeset--prune-failed (now)
  "Evict expired or excess entries from `etaf-doc-typeset--failed' at NOW."
  (when (>= (hash-table-count etaf-doc-typeset--failed)
            etaf-doc-typeset--max-failed)
    (let ((expired nil))
      (maphash (lambda (k v)
                 (when (or (not (consp v))
                           (>= (- now (car v)) etaf-doc-typeset--failed-ttl))
                   (push k expired)))
               etaf-doc-typeset--failed)
      (dolist (k expired)
        (remhash k etaf-doc-typeset--failed)))
    (when (>= (hash-table-count etaf-doc-typeset--failed)
              etaf-doc-typeset--max-failed)
      (clrhash etaf-doc-typeset--failed))))

(defun etaf-doc-typeset-record-failure (key &optional message)
  "Record failure MESSAGE for typeset cache KEY with current timestamp."
  (when key
    (let ((now (float-time))
          (msg (or message "typeset renderer failed")))
      (etaf-doc-typeset--prune-failed now)
      (puthash key (cons now msg) etaf-doc-typeset--failed)
      msg)))

(defun etaf-doc-typeset-clear-failed (&optional key)
  "Clear failed typeset entry KEY, or clear all failed entries when KEY is nil."
  (if key
      (remhash key etaf-doc-typeset--failed)
    (clrhash etaf-doc-typeset--failed))
  nil)

;;; ---------------------------------------------------------------------------
;;; Native module discovery and worker lifecycle
;;; ---------------------------------------------------------------------------

(defun etaf-doc-typeset--package-root ()
  "Return the root directory of `etaf-doc', or nil when running only from .eln."
  (when-let* ((entry (locate-library "etaf-doc"))
              ((not (string-suffix-p ".eln" entry))))
    (file-name-directory entry)))

(defun etaf-doc-typeset--native-cache-root ()
  "Return the root cache directory holding prebuilt ETAF native modules."
  (or (let ((env (getenv "ETAF_NATIVE_DIR")))
        (and env (not (string-empty-p env)) env))
      (and (boundp 'etaf-install-native-directory)
           etaf-install-native-directory)
      (expand-file-name
       "emacs-taf/native"
       (or (let ((xdg (getenv "XDG_CACHE_HOME")))
             (and xdg (not (string-empty-p xdg)) xdg))
           (expand-file-name "~/.cache")))))

(defun etaf-doc-typeset--native-module-path ()
  "Return the native typesetting module path if present in checkout or cache."
  (when (and module-file-suffix (stringp module-file-suffix))
    (let* ((root (etaf-doc-typeset--package-root))
           (cache-root (etaf-doc-typeset--native-cache-root))
           (name (concat "etaf-doc-typeset-native" module-file-suffix))
           (candidates
            (delq nil
                  (list (and root
                             (expand-file-name
                              name (expand-file-name "native" root)))
                        (and root (expand-file-name name root))
                        (expand-file-name
                         name
                         (expand-file-name
                          (concat "etaf-doc/" etaf-doc-typeset--native-version)
                          cache-root))))))
      (cl-find-if #'file-exists-p candidates))))

(defun etaf-doc-typeset--stop-timer ()
  "Stop the safety poll timer when no requests remain."
  (when (timerp etaf-doc-typeset--timer)
    (cancel-timer etaf-doc-typeset--timer)
    (setq etaf-doc-typeset--timer nil)))

(defun etaf-doc-typeset--sync-timer ()
  "Run the drain timer while submitted or active native jobs exist."
  (if (or (> (hash-table-count etaf-doc-typeset--submitted) 0)
          (> (hash-table-count etaf-doc-typeset--requests) 0))
      (unless (timerp etaf-doc-typeset--timer)
        (setq etaf-doc-typeset--timer
              (run-at-time 0.02 0.04 #'etaf-doc-typeset--drain)))
    (etaf-doc-typeset--stop-timer)))

(defun etaf-doc-typeset--cancel-id (id)
  "Cancel queued or in-flight request ID, forwarding to the native worker."
  (let ((known (or (gethash id etaf-doc-typeset--requests)
                   (gethash id etaf-doc-typeset--submitted))))
    (remhash id etaf-doc-typeset--requests)
    (setq etaf-doc-typeset--waiting
          (cl-delete id etaf-doc-typeset--waiting :key #'car :test #'eql))
    (when (and (gethash id etaf-doc-typeset--submitted)
               (fboundp 'etaf-doc--native-cancel))
      (etaf-doc--native-cancel id))
    (and known t)))

(defun etaf-doc-typeset--sweep-stale ()
  "Cancel any queued or in-flight requests whose `:live-p' now returns nil."
  (let ((stale nil))
    (maphash (lambda (id req)
               (when-let* ((live-p (plist-get req :live-p)))
                 (unless (funcall live-p)
                   (push id stale))))
             etaf-doc-typeset--requests)
    (dolist (id stale)
      (etaf-doc-typeset--cancel-id id))))

(defun etaf-doc-typeset--sanitize-svg (svg)
  "Strip active elements, event handlers, and unsafe URI links from SVG."
  (etaf-doc-svg--sanitize svg))

(defun etaf-doc-typeset-sanitize-svg (svg)
  "Return sanitized UTF-8 SVG text with active elements and unsafe links stripped."
  (etaf-doc-typeset--sanitize-svg (or svg "")))

(defun etaf-doc-typeset-tint-svg (svg ink &optional page-bg)
  "Adapt monochrome black/white fills and strokes in SVG for INK on PAGE-BG."
  (let ((out (or svg ""))
        (case-fold-search t))
    (when (and (stringp ink) (not (string-empty-p ink)))
      (setq out (replace-regexp-in-string
                 "\\(<polygon[^>]*fill=[\"']\\)\\(?:white\\|#ffffff\\|#fff\\)\\([\"']\\)"
                 "\\1none\\2" out t))
      (setq out (replace-regexp-in-string
                 "\\(style=[\"'][^\"']*background:[ \t]*\\)\\(?:white\\|#ffffff\\|#fff\\)"
                 "\\1transparent" out t))
      (when (and (stringp page-bg)
                 (> (or (etaf-color-contrast page-bg "#ffffff") 0)
                    (or (etaf-color-contrast page-bg "#000000") 0)))
        (setq out (replace-regexp-in-string
                   "\\(\\(?:stroke\\|fill\\)=[\"']\\)\\(?:black\\|#000000\\|#000\\)\\([\"']\\)"
                   (concat "\\1" ink "\\2") out t))
        (setq out (replace-regexp-in-string
                   "\\(\\(?:stroke\\|fill\\):[ \t]*\\)\\(?:black\\|#000000\\|#000\\)\\b"
                   (concat "\\1" ink) out t))))
    out))

(defun etaf-doc-typeset--write-svg (cache-dir key svg)
  "Write UTF-8 SVG text atomically into CACHE-DIR/KEY.svg and return that path."
  (etaf-doc-svg--validate-key key)
  (let ((dir (file-name-as-directory
              (expand-file-name
               (or cache-dir (etaf-doc-cache-directory 'typeset))))))
    (make-directory dir t)
    (let* ((target (expand-file-name (concat key ".svg") dir))
           (tmp (make-temp-file (expand-file-name ".typeset-" dir) nil ".svg"))
           (coding-system-for-write 'utf-8-unix)
           (safe-svg (etaf-doc-typeset--sanitize-svg svg)))
      (unless (file-in-directory-p target dir)
        (error "Typeset SVG path escapes cache directory: %S" key))
      (unwind-protect
          (progn
            (with-temp-file tmp (insert safe-svg))
            (rename-file tmp target t)
            (etaf-doc-cache-prune-directory dir)
            target)
        (when (file-exists-p tmp)
          (condition-case _
              (delete-file tmp)
            (file-error nil)))))))

(defun etaf-doc-typeset-write-svg (cache-dir key svg)
  "Sanitize and atomically write SVG to CACHE-DIR/KEY.svg, returning its path."
  (etaf-doc-typeset--write-svg cache-dir key svg))

(defun etaf-doc-typeset--handle-result (id json-text)
  "Process one native worker completion for ID with JSON-TEXT."
  (remhash id etaf-doc-typeset--submitted)
  (setq etaf-doc-typeset--in-flight
        (hash-table-count etaf-doc-typeset--submitted))
  (when-let* ((req (gethash id etaf-doc-typeset--requests)))
    (remhash id etaf-doc-typeset--requests)
    (let* ((live-p (plist-get req :live-p))
           (key (plist-get req :key))
           (cache-dir (plist-get req :cache-dir))
           (on-done (plist-get req :on-done))
           (on-error (plist-get req :on-error)))
      (when (or (null live-p) (funcall live-p))
        (let ((parsed (when (stringp json-text)
                        (condition-case _
                            (json-parse-string json-text
                                               :object-type 'plist
                                               :array-type 'list
                                               :false-object nil
                                               :null-object nil)
                          (json-parse-error nil)))))
          (if (and (plist-get parsed :ok) (stringp (plist-get parsed :svg)))
              (condition-case err
                  (let ((path (etaf-doc-typeset--write-svg
                               cache-dir key (plist-get parsed :svg))))
                    (etaf-doc-typeset-clear-failed key)
                    (when (functionp on-done)
                      (run-at-time 0 nil on-done path)))
                (error
                 (when (functionp on-error)
                   (funcall on-error (error-message-string err) nil))))
            (let* ((err (plist-get parsed :error))
                   (code (or (plist-get err :code) "render"))
                   (msg (or (plist-get err :message) "native renderer failed"))
                   (transient (member code '("timeout" "cancelled" "memory" "engine"))))
              (unless transient
                (etaf-doc-typeset-record-failure key msg))
              (when (functionp on-error)
                (funcall on-error msg (not transient))))))))))

(defun etaf-doc-typeset--drain ()
  "Drain all completed jobs from the embedded QuickJS native worker."
  (etaf-doc-typeset--sweep-stale)
  (when (or (featurep 'etaf-doc-typeset-native)
            (fboundp 'etaf-doc--native-poll))
    (let ((limit 64)
          entry)
      (while (and (> limit 0) (setq entry (etaf-doc--native-poll)))
        (cl-decf limit)
        (etaf-doc-typeset--handle-result (car entry) (cadr entry)))))
  (etaf-doc-typeset--dispatch)
  (etaf-doc-typeset--sync-timer))

(defun etaf-doc-typeset--dispatch ()
  "Submit queued native jobs up to `etaf-doc-typeset--max-in-flight'."
  (while (and etaf-doc-typeset--waiting
              (< etaf-doc-typeset--in-flight etaf-doc-typeset--max-in-flight))
    (let* ((entry (pop etaf-doc-typeset--waiting))
           (id (nth 0 entry))
           (kind-str (nth 1 entry))
           (source (nth 2 entry))
           (options-json (nth 3 entry))
           (req (gethash id etaf-doc-typeset--requests))
           (live-p (and req (plist-get req :live-p))))
      (cond
       ((null req) nil)
       ((and live-p (not (funcall live-p)))
        (remhash id etaf-doc-typeset--requests))
       (t
        (condition-case err
            (progn
              (etaf-doc--native-submit
               id kind-str source options-json etaf-doc-typeset--timeout-ms)
              (puthash id t etaf-doc-typeset--submitted)
              (setq etaf-doc-typeset--in-flight
                    (hash-table-count etaf-doc-typeset--submitted)))
          (error
           (remhash id etaf-doc-typeset--requests)
           (when-let* ((on-error (plist-get req :on-error)))
             (funcall on-error (error-message-string err) nil)))))))))

(defun etaf-doc-typeset--ensure-native ()
  "Ensure the native QuickJS module is loaded and its wakeup pipe is live."
  (when module-file-suffix
    (unless (featurep 'etaf-doc-typeset-native)
      (when-let* ((path (etaf-doc-typeset--native-module-path))
                  (mtime (file-attribute-modification-time
                          (file-attributes path))))
        (unless (and (consp etaf-doc-typeset--native-failed)
                     (equal (car etaf-doc-typeset--native-failed) path)
                     (equal (cdr etaf-doc-typeset--native-failed) mtime))
          (condition-case err
              (progn
                (load path nil t t)
                (when (featurep 'etaf-doc-typeset-native)
                  (setq etaf-doc-typeset--native-loaded path
                        etaf-doc-typeset--native-failed nil)))
            (error
             (setq etaf-doc-typeset--native-failed (cons path mtime))
             (message "etaf-doc native typeset module could not be loaded: %s"
                      (error-message-string err)))))))
    (when (featurep 'etaf-doc-typeset-native)
      (unless etaf-doc-typeset--native-loaded
        (setq etaf-doc-typeset--native-loaded
              (or (etaf-doc-typeset--native-module-path) t)))
      (unless (process-live-p etaf-doc-typeset--channel)
        (let ((proc (make-pipe-process
                     :name "etaf-doc-typeset-native"
                     :buffer nil
                     :noquery t
                     :coding 'no-conversion
                     :filter (lambda (_p _text) (etaf-doc-typeset--drain))))
              (attached nil))
          (unwind-protect
              (progn
                (etaf-doc--native-channel proc)
                (setq etaf-doc-typeset--channel proc
                      attached t))
            (unless attached
              (when (process-live-p proc)
                (delete-process proc))))))
      t)))

(defun etaf-doc-typeset--shutdown ()
  "Cleanly shut down the shared native QuickJS worker before Emacs exits."
  (etaf-doc-typeset--stop-timer)
  (when (fboundp 'etaf-doc--native-cancel)
    (maphash (lambda (id _) (etaf-doc--native-cancel id))
             etaf-doc-typeset--submitted))
  (setq etaf-doc-typeset--waiting nil
        etaf-doc-typeset--in-flight 0)
  (clrhash etaf-doc-typeset--requests)
  (clrhash etaf-doc-typeset--submitted)
  (when (and (featurep 'etaf-doc-typeset-native)
             (fboundp 'etaf-doc--native-shutdown))
    (etaf-doc--native-shutdown))
  (when (process-live-p etaf-doc-typeset--channel)
    (delete-process etaf-doc-typeset--channel))
  (setq etaf-doc-typeset--channel nil))

(add-hook 'kill-emacs-hook #'etaf-doc-typeset--shutdown)

(defun etaf-doc-typeset-available-p ()
  "Return non-nil when the embedded QuickJS native typesetting module is ready."
  (and (etaf-doc-typeset--ensure-native) t))

(defun etaf-doc-typeset-info ()
  "Return native QuickJS engine metadata plist when loaded, else nil."
  (when (and (etaf-doc-typeset--ensure-native)
             (fboundp 'etaf-doc--native-info))
    (etaf-doc--native-info)))

(defun etaf-doc-typeset-cancel (target)
  "Cancel queued or in-flight native typeset jobs matching TARGET.
TARGET may be an integer request id, a string cache key, a predicate function
called with each request plist, or `all'.  Return cancelled count."
  (let ((ids nil))
    (cond
     ((integerp target)
      (when (or (gethash target etaf-doc-typeset--requests)
                (gethash target etaf-doc-typeset--submitted))
        (push target ids)))
     (t
      (maphash
       (lambda (id req)
         (when (cond
                ((eq target 'all) t)
                ((stringp target) (equal (plist-get req :key) target))
                ((functionp target) (funcall target req))
                (t nil))
           (push id ids)))
       etaf-doc-typeset--requests)))
    (let ((cancelled 0))
      (dolist (id ids)
        (when (etaf-doc-typeset--cancel-id id)
          (cl-incf cancelled)))
      (if (> cancelled 0)
          (etaf-doc-typeset--drain)
        (etaf-doc-typeset--dispatch)
        (etaf-doc-typeset--sync-timer))
      cancelled)))

(defun etaf-doc-typeset-request (key kind source options-json cache-dir on-done
                                     &optional on-error live-p)
  "Queue SOURCE of KIND (`mermaid' or `math') for KEY on the QuickJS worker.
Writes CACHE-DIR/KEY.svg (defaulting to `~/.cache/etaf-doc/typeset/') and
invokes `(ON-DONE PATH)' or `(ON-ERROR MESSAGE FATAL-P)'."
  (when (etaf-doc-typeset--ensure-native)
    (etaf-doc-typeset--sweep-stale)
    (if (and live-p (not (funcall live-p)))
        (progn
          (etaf-doc-typeset--sync-timer)
          nil)
      (let ((id (cl-incf etaf-doc-typeset--serial))
            (dir (or cache-dir (etaf-doc-cache-directory 'typeset)))
            (kind-str (if (symbolp kind) (symbol-name kind) (format "%s" kind))))
        (puthash id (list :key key
                          :kind kind
                          :cache-dir dir
                          :on-done on-done
                          :on-error on-error
                          :live-p live-p)
                 etaf-doc-typeset--requests)
        (setq etaf-doc-typeset--waiting
              (nconc etaf-doc-typeset--waiting
                     (list (list id kind-str source options-json))))
        (etaf-doc-typeset--dispatch)
        (etaf-doc-typeset--sync-timer)
        id))))

;;; ---------------------------------------------------------------------------
;;; 12-role page color extractor and Pele/MathJax theme option builder
;;; ---------------------------------------------------------------------------

(defun etaf-doc-typeset-page-colors (palette &optional background)
  "Extract the 12 `#rrggbb' page color roles from PALETTE and BACKGROUND.
PALETTE may be a semantic document alist, an `etaf-dual-theme-palette' plist,
a pre-extracted typeset plist, or a render ENV plist carrying `:palette'."
  (let* ((env-p (and (consp palette) (keywordp (car palette))
                     (plist-member palette :palette)))
         (pal (if env-p (plist-get palette :palette) palette))
         (bg-ov (or background (and env-p (plist-get palette :background))))
         (hex (lambda (key &optional fb)
                (when-let* ((c (or (etaf-doc-theme-color pal key) fb)))
                  (etaf-doc-theme-hex-color c)))))
    (list :ink (funcall hex :ink "#1f2328")
          :panel (funcall hex :panel "#f6f8fa")
          :panel2 (funcall hex :panel2 "#eaeef2")
          :border (funcall hex :border "#d1d9e0")
          :muted (funcall hex :muted "#59636e")
          :quote (or (funcall hex :quote-bg)
                     (let ((q (etaf-doc-theme--raw-get pal :quote)))
                       (and q (etaf-doc-theme-hex-color q)))
                     (funcall hex :panel "#f6f8fa"))
          :accent (funcall hex :accent "#0969da")
          :ok (funcall hex :ok "#1a7f37")
          :warn (funcall hex :warn "#9a6700")
          :important (funcall hex :important "#8250df")
          :danger (funcall hex :danger "#cf222e")
          :page (if bg-ov
                    (etaf-doc-theme-hex-color bg-ov)
                  (or (let ((pg (etaf-doc-theme--raw-get pal :page)))
                        (and pg (etaf-doc-theme-hex-color pg)))
                      (funcall hex :bg "#ffffff"))))))

(defun etaf-doc-typeset--font-family ()
  "Return the proportional font stack for Mermaid and MathJax rendering."
  (let* ((family (and (facep 'default)
                      (face-attribute 'default :family nil t)))
         (names (if (and (stringp family)
                         (not (string-empty-p family))
                         (not (string-prefix-p "unspecified" family))
                         (not (string= family "default")))
                    (cons family etaf-doc-typeset--fonts)
                  etaf-doc-typeset--fonts)))
    (mapconcat #'identity (delete-dups names) ", ")))

(defun etaf-doc-typeset--mono-font-family ()
  "Return the monospace font stack for diagram code labels."
  (mapconcat #'identity etaf-doc-typeset--mono-fonts ", "))

(defun etaf-doc-typeset--pele-theme (colors)
  "Build a Pele CSS custom-property hash table from 12-role hex COLORS plist."
  (let* ((page (plist-get colors :page))
         (ink (plist-get colors :ink))
         (muted (plist-get colors :muted))
         (border (plist-get colors :border))
         (panel (plist-get colors :panel))
         (panel2 (plist-get colors :panel2))
         (accent (plist-get colors :accent))
         (ok (plist-get colors :ok))
         (warn (plist-get colors :warn))
         (important (plist-get colors :important))
         (danger (plist-get colors :danger))
         (line (and muted ink (etaf-color-mix muted ink 0.35)))
         (stroke (and border muted (etaf-color-mix border muted 0.35)))
         (table (make-hash-table :test #'equal)))
    (dolist (pair
             `(("--pele-bg" . ,page)
               ("--pele-fg" . ,ink)
               ("--pele-muted" . ,muted)
               ("--pele-line" . ,line)
               ("--pele-surface" . ,panel)
               ("--pele-surface-alt" . ,panel2)
               ("--pele-border" . ,stroke)
               ("--pele-accent" . ,accent)
               ("--pele-critical" . ,danger)
               ("--pele-error" . ,danger)
               ("--pele-fg-on-dark" . "#f3f5f8")
               ("--pele-fg-on-light" . "#1a1d23")
               ("--pele-radius" . "6px")
               ("--pele-series-1" . ,accent)
               ("--pele-series-2" . ,ok)
               ("--pele-series-3" . ,warn)
               ("--pele-series-4" . ,important)
               ("--pele-series-5" . ,danger)
               ("--pele-series-6" . ,(and accent ok (etaf-color-mix accent ok 0.5)))
               ("--pele-series-7" . ,(and warn danger (etaf-color-mix warn danger 0.5)))
               ("--pele-series-8" . ,(and important danger (etaf-color-mix important danger 0.5)))))
      (when (cdr pair)
        (puthash (car pair) (cdr pair) table)))
    table))

(defun etaf-doc-typeset-options-json (kind palette &optional options)
  "Return the JSON options string for KIND (`mermaid' or `math') from PALETTE.
PALETTE may be a 12-role typeset plist, an `etaf-dual-theme-palette' plist,
a semantic document alist, or a render ENV plist.  OPTIONS accepts
`:font-size', `:pixels', `:cell-height', `:scale', `:font-family' and
`:mono-family'."
  (let* ((colors (if (and (consp palette) (keywordp (car palette))
                          (plist-get palette :page) (plist-get palette :ink))
                     palette
                   (etaf-doc-typeset-page-colors palette)))
         (scale (or (plist-get options :scale) etaf-doc-typeset--default-scale))
         (font (or (plist-get options :font-family)
                   (etaf-doc-typeset--font-family)))
         (mono (or (plist-get options :mono-family)
                   (etaf-doc-typeset--mono-font-family))))
    (if (eq kind 'math)
        (json-serialize
         `((ink . ,(or (plist-get colors :ink) "#1f2328"))
           (pixels . ,(max 12 (round (or (plist-get options :pixels)
                                         (plist-get options :font-size)
                                         16))))
           (cell . ,(max 1 (round (or (plist-get options :cell-height) 20))))
           (scale . ,scale)
           (fontFamily . ,font))
         :false-object :false)
      (json-serialize
       `((fontSize . ,(max 10 (round (or (plist-get options :font-size) 15))))
         (fontFamily . ,font)
         (fontFamilyMono . ,mono)
         (measureText . t)
         (transparentBackground . t)
         (scale . ,scale)
         (theme . ,(etaf-doc-typeset--pele-theme colors)))
       :false-object :false))))

;;; ---------------------------------------------------------------------------
;;; Header-only image dimension reader and grid fitting
;;; ---------------------------------------------------------------------------

(defun etaf-doc-typeset--svg-pixels (path)
  "Read `(WIDTH . HEIGHT)' from SVG `<svg>' header at PATH, or nil."
  (when (and (stringp path) (file-readable-p path))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (when (condition-case _
                (insert-file-contents-literally path nil 0 4096)
              (file-error nil))
        (goto-char (point-min))
        (let ((case-fold-search t))
          (when (re-search-forward "<svg\\b[^>]*>" nil t)
            (let* ((tag (match-string-no-properties 0))
                   (width (and (string-match
                                "\\bwidth=[\"']\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:px\\)?[\"']"
                                tag)
                               (string-to-number (match-string 1 tag))))
                   (height (and (string-match
                                 "\\bheight=[\"']\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:px\\)?[\"']"
                                 tag)
                                (string-to-number (match-string 1 tag))))
                   (vb (when (string-match
                              "\\bviewbox=[\"'][ \t]*[-+0-9.eE]+[ \t,]+[-+0-9.eE]+[ \t,]+\\([0-9.eE]+\\)[ \t,]+\\([0-9.eE]+\\)[ \t]*[\"']"
                              tag)
                         (cons (string-to-number (match-string 1 tag))
                               (string-to-number (match-string 2 tag)))))
                   (vb-w (and vb (> (car vb) 0) (car vb)))
                   (vb-h (and vb (> (cdr vb) 0) (cdr vb))))
              (cond
               ((and width height (> width 0) (> height 0))
                (cons width height))
               ((and width (> width 0) vb-w vb-h)
                (cons width (* vb-h (/ (float width) vb-w))))
               ((and height (> height 0) vb-w vb-h)
                (cons (* vb-w (/ (float height) vb-h)) height))
               ((and vb-w vb-h)
                (cons vb-w vb-h))))))))))

(defun etaf-doc-typeset--webp-pixels (size)
  "Read `(WIDTH . HEIGHT)' from WebP header in current unibyte buffer of SIZE."
  (let ((chunk (buffer-substring-no-properties 13 17)))
    (cond
     ((equal chunk "VP8X")
      (let ((w (1+ (+ (char-after 25) (ash (char-after 26) 8)
                      (ash (char-after 27) 16))))
            (h (1+ (+ (char-after 28) (ash (char-after 29) 8)
                      (ash (char-after 30) 16)))))
        (when (and (> w 0) (> h 0)) (cons w h))))
     ((and (equal chunk "VP8L") (= (char-after 21) #x2f))
      (let* ((bits (+ (char-after 22) (ash (char-after 23) 8)
                      (ash (char-after 24) 16) (ash (char-after 25) 24)))
             (w (1+ (logand bits #x3fff)))
             (h (1+ (logand (ash bits -14) #x3fff))))
        (when (and (> w 0) (> h 0)) (cons w h))))
     ((and (>= size 30)
           (equal chunk "VP8 ")
           (= (char-after 24) #x9d)
           (= (char-after 25) #x01)
           (= (char-after 26) #x2a))
      (let ((w (logand (+ (char-after 27) (ash (char-after 28) 8)) #x3fff))
            (h (logand (+ (char-after 29) (ash (char-after 30) 8)) #x3fff)))
        (when (and (> w 0) (> h 0)) (cons w h)))))))

(defun etaf-doc-typeset--jpeg-pixels (size)
  "Read `(WIDTH . HEIGHT)' from JPEG SOF marker in unibyte buffer of SIZE."
  (let ((pos 3)
        (found nil))
    (while (and (not found) (< (1+ pos) size))
      (while (and (< pos size) (/= (char-after pos) #xff))
        (setq pos (1+ pos)))
      (while (and (< pos size) (= (char-after pos) #xff))
        (setq pos (1+ pos)))
      (when (< pos size)
        (let ((marker (char-after pos)))
          (setq pos (1+ pos))
          (cond
           ((or (= marker #x01) (and (>= marker #xd0) (<= marker #xd9))) nil)
           ((and (memq marker '(#xc0 #xc1 #xc2 #xc3 #xc5 #xc6 #xc7
                                     #xc9 #xca #xcb #xcd #xce #xcf))
                 (<= (+ pos 6) size))
            (let ((h (+ (ash (char-after (+ pos 3)) 8)
                        (char-after (+ pos 4))))
                  (w (+ (ash (char-after (+ pos 5)) 8)
                        (char-after (+ pos 6)))))
              (when (and (> w 0) (> h 0)) (setq found (cons w h)))))
           ((<= (1+ pos) size)
            (let ((len (+ (ash (char-after pos) 8) (char-after (1+ pos)))))
              (setq pos (if (< len 2) size (+ pos len)))))
           (t (setq pos size))))))
    found))

(defun etaf-doc-typeset--raster-pixels (path)
  "Read `(WIDTH . HEIGHT)' from PNG, GIF, WebP or JPEG headers at PATH, or nil."
  (when (and (stringp path) (file-readable-p path))
    (condition-case _
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally path nil 0 65536)
          (let ((size (buffer-size)))
            (cond
             ((and (>= size 24)
                   (equal (buffer-substring-no-properties 1 9)
                          "\x89PNG\r\n\x1a\n"))
              (let ((w (+ (ash (char-after 17) 24) (ash (char-after 18) 16)
                          (ash (char-after 19) 8) (char-after 20)))
                    (h (+ (ash (char-after 21) 24) (ash (char-after 22) 16)
                          (ash (char-after 23) 8) (char-after 24))))
                (when (and (> w 0) (> h 0)) (cons w h))))
             ((and (>= size 10)
                   (member (buffer-substring-no-properties 1 7)
                           '("GIF87a" "GIF89a")))
              (let ((w (+ (char-after 7) (ash (char-after 8) 8)))
                    (h (+ (char-after 9) (ash (char-after 10) 8))))
                (when (and (> w 0) (> h 0)) (cons w h))))
             ((and (>= size 30)
                   (equal (buffer-substring-no-properties 1 5) "RIFF")
                   (equal (buffer-substring-no-properties 9 13) "WEBP"))
              (etaf-doc-typeset--webp-pixels size))
             ((and (>= size 4)
                   (= (char-after 1) #xff)
                   (= (char-after 2) #xd8))
              (etaf-doc-typeset--jpeg-pixels size)))))
      (file-error nil)
      (args-out-of-range nil))))

(defun etaf-doc-typeset-image-pixels (path)
  "Return `(WIDTH . HEIGHT)' in pixels for PATH via fast header inspection."
  (when (and (stringp path) (file-readable-p path))
    (let ((ext (downcase (or (file-name-extension path) ""))))
      (or (pcase ext
            ("svg" (etaf-doc-typeset--svg-pixels path))
            ((or "png" "gif" "webp" "jpg" "jpeg")
             (etaf-doc-typeset--raster-pixels path))
            (_ (or (etaf-doc-typeset--raster-pixels path)
                   (etaf-doc-typeset--svg-pixels path))))
          (when (and (plist-get (etaf-display-capabilities) :graphic)
                     (fboundp 'create-image)
                     (fboundp 'image-size))
            (condition-case _
                (image-size (create-image path) t)
              (error nil)))))))

(defun etaf-doc-typeset-grid-for-pixels (pixels max-columns
                                                &optional max-rows cell-metrics)
  "Return `(COLUMNS . ROWS)' fitting PIXELS inside MAX-COLUMNS and MAX-ROWS."
  (if (or (not (consp pixels))
          (not (numberp (car pixels)))
          (not (numberp (cdr pixels))))
      (cons (min max-columns 48) (min (or max-rows 14) 14))
    (let* ((metrics (or cell-metrics (etaf-doc-theme-cell-metrics)))
           (cw (float (max 1 (car metrics))))
           (ch (float (max 1 (cdr metrics))))
           (nw (max 1.0 (float (car pixels))))
           (nh (max 1.0 (float (cdr pixels))))
           (fitted-w (min nw (* (max 4 max-columns) cw)))
           (fitted-h (* nh (/ fitted-w nw)))
           (cap-h (if max-rows (min fitted-h (* max-rows ch)) fitted-h))
           (scale (/ cap-h nh))
           (rows (max 1 (round (/ (* nh scale) ch))))
           (cols (max 1 (min max-columns (round (/ (* nw scale) cw))))))
      (cons cols rows))))

(provide 'etaf-doc-typeset)
;;; etaf-doc-typeset.el ends here
