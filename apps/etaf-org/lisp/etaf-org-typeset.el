;;; etaf-org-typeset.el --- Native QuickJS SVG math & diagram rendering -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Org adapter over `etaf-doc-typeset' for Mermaid diagrams and MathJax display
;; formulas via the shared QuickJS native worker, plus external `dot'/`graphviz',
;; `plantuml' and inline `svg' source blocks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-cache)
(require 'etaf-org-theme)
(require 'etaf-org-env)

(declare-function etaf-org--env "etaf-org-model" (session))
(declare-function etaf-org--read "etaf-org-model" (session key))
(declare-function etaf-org--refresh-block-assets "etaf-org-model" (session))
(declare-function etaf-org--walk-document-blocks "etaf-org-model" (document fn))
(declare-function etaf-org--activate-media "etaf-org-model" (session kind path))

(defgroup etaf-org-typeset nil
  "Formulas and diagrams drawn asynchronously."
  :group 'etaf-org)

(defcustom etaf-org-typeset t
  "Whether display formulas and diagram source blocks are drawn as pictures.
When nil, or when the native QuickJS module is unavailable, blocks keep their
readable source text.  Rendering never blocks: newly finished pictures repaint
only their owning block."
  :type 'boolean
  :group 'etaf-org)

(defvar etaf-org-src-renderers nil
  "Alist mapping lowercase source block language strings to custom renderer fns.
Each entry is `(LANG . FN)' where FN receives `(BLOCK ENV)' and returns an ETAF
View, or nil to fall back to the built-in code/diagram renderer.")

(defconst etaf-org-typeset--cache-directory
  (expand-file-name "typeset/" etaf-org-cache--root-directory)
  "Directory holding cached SVG files for formulas and Mermaid diagrams.")

(defconst etaf-org-typeset--diagram-directory
  (expand-file-name "diagrams/" etaf-org-cache--root-directory)
  "Directory holding cached SVG files for Graphviz/PlantUML/inline SVG blocks.")

(defconst etaf-org-typeset--scale 2
  "Pixels per point used when sizing rendered SVGs.")

(defconst etaf-org-typeset--picture-version 9
  "Cache-busting pipeline version.")

(defconst etaf-org-typeset--failed-ttl 120
  "Seconds before a failed typeset entry expires for retry.")

(defconst etaf-org-typeset--math-environments
  '("equation" "equation*" "align" "align*" "aligned" "gather" "gather*"
    "gathered" "multline" "multline*" "flalign" "flalign*" "alignat" "alignat*"
    "eqnarray" "eqnarray*" "displaymath" "math" "split" "cases" "dcases"
    "matrix" "pmatrix" "bmatrix" "Bmatrix" "vmatrix" "Vmatrix" "smallmatrix"
    "array" "subequations")
  "LaTeX environment names routed to MathJax instead of highlighted source.")

(defvar etaf-org-typeset--running (make-hash-table :test #'equal)
  "Render jobs currently in flight, keyed by cache key.")

(defvar etaf-org-typeset--failed (make-hash-table :test #'equal)
  "Recent parse/render errors keyed by cache key as `(TIMESTAMP . MESSAGE)'.")

(defun etaf-org-typeset-clear-failed ()
  "Clear cached typeset failures so blocks retry on explicit reload."
  (clrhash etaf-org-typeset--failed))

(defun etaf-org-typeset--failed-p (key)
  "Return non-nil when KEY failed within `etaf-org-typeset--failed-ttl' seconds."
  (when-let* ((entry (gethash key etaf-org-typeset--failed)))
    (if (and (consp entry)
             (< (- (float-time) (car entry)) etaf-org-typeset--failed-ttl))
        t
      (remhash key etaf-org-typeset--failed)
      nil)))

(defun etaf-org-typeset--record-failure (key message)
  "Record failure MESSAGE for KEY with current timestamp."
  (puthash key (cons (float-time) message) etaf-org-typeset--failed))

(defvar etaf-org-typeset--native-hinted nil
  "Non-nil after hinting once per session about prebuilt native rendering.")

(defun etaf-org-typeset--native-info ()
  "Return engine metadata plist when the native module is loaded, else nil."
  (when etaf-org-typeset
    (etaf-doc-typeset-info)))

(defun etaf-org-typeset-available-p ()
  "Return non-nil when the embedded QuickJS native module can draw Mermaid/math."
  (and etaf-org-typeset
       (etaf-doc-typeset-available-p)))

(defun etaf-org-typeset--image-pixels (path)
  "Return `(WIDTH . HEIGHT)' in pixels for PATH via fast header inspection."
  (etaf-doc-typeset-image-pixels path))

(defun etaf-org-typeset--grid-for-pixels (pixels max-columns &optional max-rows)
  "Return `(COLUMNS . ROWS)' fitting PIXELS inside MAX-COLUMNS and MAX-ROWS."
  (etaf-doc-typeset-grid-for-pixels
   pixels max-columns max-rows (etaf-org--cell-metrics)))

;;; ---------------------------------------------------------------------------
;;; Typography and Pele/MathJax theme mapping
;;; ---------------------------------------------------------------------------

(defun etaf-org-typeset--page-colors (env)
  "Return ENV's hex page colors keyed by role."
  (let ((role (lambda (k) (etaf-org--hex-color (etaf-org--env-color env k)))))
    (list :ink (funcall role :ink)
          :panel (funcall role :panel)
          :panel2 (funcall role :panel2)
          :border (funcall role :border)
          :muted (funcall role :muted)
          :quote (funcall role :quote-bg)
          :accent (funcall role :accent)
          :ok (funcall role :ok)
          :warn (funcall role :warn)
          :important (funcall role :important)
          :danger (funcall role :danger)
          :page (etaf-org--hex-color
                 (or (plist-get env :background)
                     (etaf-org--env-color env :bg))))))

(defun etaf-org-typeset--colors (env)
  "Return `(PALETTE-SYM . INK-HEX)' for ENV's page."
  (let* ((colors (etaf-org-typeset--page-colors env))
         (bg (plist-get colors :page))
         (dark (> (or (etaf-org--contrast-ratio bg "#ffffff") 0)
                  (or (etaf-org--contrast-ratio bg "#000000") 0))))
    (cons (if dark 'dark 'light) (plist-get colors :ink))))

(defun etaf-org-typeset--native-mermaid-options-json (env)
  "Return the JSON options string passed to the native QuickJS Pele engine."
  (etaf-doc-typeset-options-json
   'mermaid (etaf-org-typeset--page-colors env)
   (list :font-size (max 10 (round (etaf-org--base-pixels)))
         :scale etaf-org-typeset--scale)))

(defun etaf-org-typeset--native-math-options-json (env)
  "Return the JSON options string passed to the native QuickJS MathJax engine."
  (etaf-doc-typeset-options-json
   'math (etaf-org-typeset--page-colors env)
   (list :pixels (max 12 (round (etaf-org--base-pixels)))
         :cell-height (cdr (etaf-org--cell-metrics))
         :scale etaf-org-typeset--scale)))

(defun etaf-org-typeset--page-cache (env)
  "Return cached `(COLORS MERMAID-CFG MERMAID-HASH MATH-CFG MATH-HASH)' for ENV."
  (let* ((sig (list (plist-get env :background)
                    (etaf-org--env-color env :bg)
                    (etaf-org--env-color env :ink)
                    (etaf-org--base-pixels)
                    (cdr (etaf-org--cell-metrics))))
         (cached (plist-get env :typeset-page)))
    (if (and cached (equal (car cached) sig))
        (cdr cached)
      (let* ((colors (etaf-org-typeset--colors env))
             (cfg (etaf-org-typeset--native-mermaid-options-json env))
             (mcfg (etaf-org-typeset--native-math-options-json env))
             (entry (list colors cfg (secure-hash 'sha1 cfg)
                          mcfg (secure-hash 'sha1 mcfg))))
        (plist-put env :typeset-page (cons sig entry))
        entry))))

;;; ---------------------------------------------------------------------------
;;; Formula & block extraction
;;; ---------------------------------------------------------------------------

(defun etaf-org-typeset--unwrap-latex (text)
  "Unwrap outer LaTeX equation/align environments for MathJax linearly."
  (let ((trimmed (string-trim (or text ""))))
    (if (string-match "\\`\\\\begin{\\([A-Za-z]+\\*?\\)}" trimmed)
        (let* ((env-name (match-string 1 trimmed))
               (open-end (match-end 0))
               (close-tag (format "\\end{%s}" env-name)))
          (if (string-suffix-p close-tag trimmed)
              (let ((inner (string-trim
                            (substring trimmed open-end
                                       (- (length trimmed) (length close-tag))))))
                (cond
                 ((member env-name '("equation" "equation*" "displaymath" "displaymath*"))
                  inner)
                 ((member env-name '("align" "align*"))
                  (concat "\\begin{aligned}\n" inner "\n\\end{aligned}"))
                 ((member env-name '("gather" "gather*"))
                  (concat "\\begin{gathered}\n" inner "\n\\end{gathered}"))
                 (t trimmed)))
            trimmed))
      trimmed)))

(defun etaf-org-typeset--block-spec (block)
  "Return `(KIND . SOURCE)' for drawable BLOCK, or nil."
  (pcase (plist-get block :type)
    ('src-block
     (let ((lang (downcase (or (plist-get block :lang) "")))
           (text (or (plist-get block :text) "")))
       (unless (string-blank-p text)
         (cond
          ((equal lang "mermaid") (cons 'mermaid text))
          ((member lang '("dot" "graphviz")) (cons 'dot text))
          ((equal lang "plantuml") (cons 'plantuml text))
          ((equal lang "svg") (cons 'svg text))))))
    ('display-math
     (let ((raw (or (plist-get block :raw) (plist-get block :text) "")))
       (unless (string-blank-p raw) (cons 'math raw))))
    ('latex-environment
     (let ((name (or (plist-get block :name) ""))
           (text (or (plist-get block :text) "")))
       (when (and (not (string-blank-p text))
                  (member name etaf-org-typeset--math-environments))
         (cons 'math (etaf-org-typeset--unwrap-latex text)))))
    (_ nil)))

(defun etaf-org-typeset--key (kind source env)
  "Return deterministic cache key for KIND, SOURCE and ENV."
  (let* ((page (etaf-org-typeset--page-cache env))
         (colors (nth 0 page))
         (cfg-hash (nth 2 page))
         (math-hash (nth 4 page)))
    (secure-hash 'sha1
                 (format "native\n%s\n%d\n%s\n%s\n%s\n%s"
                         kind etaf-org-typeset--picture-version source
                         (car colors) (cdr colors)
                         (if (eq kind 'math) math-hash cfg-hash)))))

(defun etaf-org-typeset--path (kind key)
  "Return primary SVG cache path for KIND and KEY."
  (if (memq kind '(mermaid math))
      (expand-file-name (concat key ".svg") etaf-org-typeset--cache-directory)
    (expand-file-name (concat key ".svg") etaf-org-typeset--diagram-directory)))

(defun etaf-org-typeset--picture (kind key)
  "Return cached SVG path for KIND and KEY, or nil."
  (let ((primary (etaf-org-typeset--path kind key)))
    (when (file-exists-p primary) primary)))

(defun etaf-org-typeset-attach (block env)
  "Attach cached `:picture' path and `:picture-pixels' onto BLOCK in ENV."
  (if (not etaf-org-typeset)
      block
    (if-let* ((spec (etaf-org-typeset--block-spec block))
              (kind (car spec))
              (source (cdr spec)))
        (let* ((key (etaf-org-typeset--key kind source env))
               (path (etaf-org-typeset--picture kind key)))
          (when (and (null path) (eq kind 'svg)
                     (string-match-p "<svg\\b" source))
            (setq path (ignore-errors
                         (etaf-doc-typeset-write-svg
                          etaf-org-typeset--diagram-directory key source))))
          (if path
              (let ((copy (copy-sequence block)))
                (setq copy (plist-put copy :picture path))
                (plist-put copy :picture-pixels
                           (etaf-org-typeset--image-pixels path)))
            block))
      block)))

;;; ---------------------------------------------------------------------------
;;; External diagram runners (dot / plantuml) & request dispatch
;;; ---------------------------------------------------------------------------

(defun etaf-org-typeset--track-session-job (session job)
  "Register running subprocess JOB on SESSION for clean cancellation on close."
  (when (and session job)
    (let ((jobs (plist-get session :active-jobs)))
      (plist-put session :active-jobs (cons job jobs)))))

(defun etaf-org-typeset--untrack-session-job (session job)
  "Remove settled subprocess JOB from SESSION's active job list."
  (when (and session job)
    (plist-put session :active-jobs (delq job (plist-get session :active-jobs)))))

(defun etaf-org-typeset--start-external-diagram (session key kind source env done)
  "Run `dot -Tsvg' or `plantuml -tsvg' portably and asynchronously for SOURCE."
  (let ((program (pcase kind
                   ('dot (executable-find "dot"))
                   ('plantuml (executable-find "plantuml"))
                   (_ nil))))
    (when program
      (make-directory etaf-org-typeset--diagram-directory t)
      (puthash key t etaf-org-typeset--running)
      (let* ((colors (etaf-org-typeset--page-colors env))
             (ink (plist-get colors :ink))
             (page-bg (plist-get colors :page))
             (tmpdir (make-temp-file "etaf-org-diag-" t))
             (src-file (expand-file-name
                        (if (eq kind 'plantuml) "diagram.puml" "diagram.dot")
                        tmpdir))
             (args (if (eq kind 'dot)
                       (list program "-Tsvg" src-file)
                     (list program "-tsvg" "-o" tmpdir src-file)))
             (job nil))
        (with-temp-file src-file (insert source))
        (setq job
              (etaf-process-run
               args
               :name (format "etaf-org-%s" kind)
               :timeout 20
               :callback
               (lambda (res)
                 (etaf-org-typeset--untrack-session-job session job)
                 (remhash key etaf-org-typeset--running)
                 (unwind-protect
                     (let* ((ok (and (eq (plist-get res :status) 'exit)
                                     (eql (plist-get res :exit) 0)))
                            (svg (when ok
                                   (if (eq kind 'dot)
                                       (plist-get res :output)
                                     (let ((out-svg (expand-file-name "diagram.svg" tmpdir)))
                                       (when (file-readable-p out-svg)
                                         (with-temp-buffer
                                           (insert-file-contents out-svg)
                                           (buffer-string))))))))
                       (if (and (stringp svg) (string-match-p "<svg\\b" svg))
                           (condition-case err
                               (let ((tinted (etaf-doc-typeset-tint-svg svg ink page-bg)))
                                 (etaf-doc-typeset-write-svg
                                  etaf-org-typeset--diagram-directory key tinted)
                                 (run-at-time 0 nil done))
                             (error
                              (etaf-org-typeset--record-failure
                               key (error-message-string err))))
                         (etaf-org-typeset--record-failure
                          key (or (plist-get res :message) "external diagram failed"))))
                   (ignore-errors (delete-directory tmpdir t))))))
        (etaf-org-typeset--track-session-job session job)))))

(defun etaf-org-typeset--notify (session)
  "Coalesce repaint of SESSION after pictures arrive."
  (when (and (buffer-live-p (plist-get session :buffer))
             (not (plist-get session :typeset-pending)))
    (plist-put session :typeset-pending t)
    (let ((timer
           (run-at-time 0.15 nil
                        (lambda ()
                          (plist-put session :typeset-pending nil)
                          (plist-put session :typeset-timer nil)
                          (when (and (buffer-live-p (plist-get session :buffer))
                                     (fboundp 'etaf-org--refresh-block-assets))
                            (etaf-org--refresh-block-assets session))))))
      (plist-put session :typeset-timer timer))))

(defun etaf-org-typeset-request (session)
  "Queue async rendering for uncached formulas and diagrams in SESSION."
  (when (and etaf-org-typeset
             (buffer-live-p (plist-get session :buffer))
             (fboundp 'etaf-org--walk-document-blocks))
    (let ((env (etaf-org--env session))
          (wanted nil))
      (etaf-org--walk-document-blocks
       (etaf-org--read session :document)
       (lambda (block)
         (when-let* ((spec (etaf-org-typeset--block-spec block))
                     (kind (car spec))
                     (source (cdr spec))
                     ((not (eq kind 'svg)))
                     (key (etaf-org-typeset--key kind source env))
                     ((not (etaf-org-typeset--picture kind key)))
                     ((not (gethash key etaf-org-typeset--running)))
                     ((not (etaf-org-typeset--failed-p key))))
           (push (list kind source key) wanted))))
      (when wanted
        (let ((page (etaf-org-typeset--page-cache env)))
          (run-at-time
           0 nil
           (lambda ()
             (when (buffer-live-p (plist-get session :buffer))
               (dolist (entry (nreverse wanted))
                 (let ((kind (nth 0 entry))
                       (source (nth 1 entry))
                       (key (nth 2 entry)))
                   (unless (or (etaf-org-typeset--picture kind key)
                               (gethash key etaf-org-typeset--running)
                               (etaf-org-typeset--failed-p key))
                     (cond
                      ((memq kind '(mermaid math))
                       (if (etaf-org-typeset-available-p)
                           (progn
                             (puthash key t etaf-org-typeset--running)
                             (let ((opts-json (if (eq kind 'math)
                                                  (nth 3 page)
                                                (nth 1 page))))
                               (etaf-doc-typeset-request
                                key kind source opts-json etaf-org-typeset--cache-directory
                                (lambda (_path)
                                  (remhash key etaf-org-typeset--running)
                                  (etaf-org-typeset--notify session))
                                (lambda (msg fatal)
                                  (remhash key etaf-org-typeset--running)
                                  (when fatal
                                    (etaf-org-typeset--record-failure key msg))))))
                         (when (and (not noninteractive)
                                    (not etaf-org-typeset--native-hinted))
                           (setq etaf-org-typeset--native-hinted t)
                           (message "etaf-org: Mermaid/math kept as source; run M-x etaf-install-native to enable fast zero-browser SVG rendering."))))
                      ((memq kind '(dot plantuml))
                       (etaf-org-typeset--start-external-diagram
                        session key kind source env
                        (lambda () (etaf-org-typeset--notify session))))))))))))))))

;;; ---------------------------------------------------------------------------
;;; Rendering a cached figure
;;; ---------------------------------------------------------------------------

(defun etaf-org--typeset-figure (kind path env &optional eq-number caption cached-pixels)
  "Return the ETAF View for a cached formula or diagram PATH of KIND in ENV.
Uses CACHED-PIXELS (pre-attached outside `:render') to avoid render-time I/O,
and expands wide diagrams into the viewport breakout width when available."
  (let* ((measure (max 24 (or (plist-get env :width) 88)))
         (vp (or (plist-get env :viewport-width) measure))
         (max-w (if (eq kind 'math)
                    measure
                  (max measure (min 148 (- vp 4)))))
         (raw-px (or cached-pixels (etaf-org-typeset--image-pixels path)))
         (pixels (when raw-px
                   (if (memq kind '(mermaid math))
                       (cons (/ (car raw-px) (float etaf-org-typeset--scale))
                             (/ (cdr raw-px) (float etaf-org-typeset--scale)))
                     raw-px)))
         (grid (etaf-org-typeset--grid-for-pixels pixels (- max-w 2)
                                                  (if (eq kind 'math) 16 44)))
         (image (etaf-node 'image
                           (list :src path
                                 :columns (car grid)
                                 :rows (cdr grid)
                                 :adapter 'auto)
                           nil))
         (session (plist-get env :session)))
    (if (eq kind 'math)
        (let ((row (if eq-number
                       (etaf-node 'flex
                                  (list :width 'stretch :align-items 'center
                                        :justify-content 'space-between)
                                  (list (etaf-node 'box (list :width '(ch 4)) nil)
                                        image
                                        (etaf-node 'text
                                                   (list :color (etaf-org--env-color env :muted))
                                                   (list eq-number))))
                     image)))
          (etaf-node 'column
                     (list :width 'stretch :max-width (list 'ch measure)
                           :cross-align 'center :translate 'no)
                     (list row)))
      (etaf-node 'column
                 (list :width 'stretch :max-width (list 'ch max-w)
                       :cross-align 'center :item-gap '(lh 0) :translate 'no)
                 (list
                  (etaf-node 'box
                             (list :on-press
                                   (lambda ()
                                     (when (and session (fboundp 'etaf-org--activate-media))
                                       (etaf-org--activate-media session 'image path)))
                                   :role 'button :tab-index 0 :pointer 'hand
                                   :help-echo (format "%s（RET 预览/打开）"
                                                      (file-name-nondirectory path)))
                             (list image))
                  (etaf-node 'text
                             (list :color (etaf-org--env-color env :muted))
                             (list (or caption (format "▲ %s" kind)))))))))

(provide 'etaf-org-typeset)
;;; etaf-org-typeset.el ends here
