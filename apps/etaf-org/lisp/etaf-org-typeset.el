;;; etaf-org-typeset.el --- Native QuickJS SVG math & diagram rendering -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Thin Org adapter over `etaf-doc-typeset' for Mermaid diagrams and MathJax
;; display formulas via the shared QuickJS native worker, plus external
;; `dot'/`graphviz', `plantuml' and inline `svg' source blocks backed by
;; `~/.cache/etaf-doc/'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-cache)
(require 'etaf-org-theme)
(require 'etaf-org-state)

(defgroup etaf-org-typeset nil
  "Formulas and diagrams drawn asynchronously."
  :group 'etaf-org)

(defcustom etaf-org-typeset t
  "Whether display formulas and diagram source blocks are drawn as pictures.
When nil, or when the renderer is unavailable, blocks keep their readable
source text.  Rendering never blocks: newly finished pictures repaint only
their owning block."
  :type 'boolean
  :group 'etaf-org)

(defvar etaf-org-src-renderers nil
  "Alist mapping lowercase source block language strings to custom renderer fns.
Each entry is `(LANG . FN)' where FN receives `(BLOCK ENV)' and returns an ETAF
View, or nil to fall back to the built-in code/diagram renderer.")

(defconst etaf-org-typeset--cache-directory
  (etaf-doc-cache-directory 'typeset)
  "Shared `~/.cache/etaf-doc/typeset/' directory for formulas and Mermaid SVGs.")

(defconst etaf-org-typeset--diagram-directory
  (etaf-doc-cache-directory 'diagrams)
  "Shared `~/.cache/etaf-doc/diagrams/' directory for Graphviz/PlantUML/SVG.")

(defconst etaf-org-typeset--scale 2
  "Pixels per point used when sizing rendered SVGs.")

(defconst etaf-org-typeset--picture-version 9
  "Cache-busting pipeline version.")

(defconst etaf-org-typeset--math-environments
  '("equation" "equation*" "align" "align*" "aligned" "gather" "gather*"
    "gathered" "multline" "multline*" "flalign" "flalign*" "alignat" "alignat*"
    "eqnarray" "eqnarray*" "displaymath" "math" "split" "cases" "dcases"
    "matrix" "pmatrix" "bmatrix" "Bmatrix" "vmatrix" "Vmatrix" "smallmatrix"
    "array" "subequations")
  "LaTeX environment names routed to MathJax instead of highlighted source.")

(defvar etaf-org-typeset--running (make-hash-table :test #'equal)
  "Native render jobs currently in flight, keyed by cache key.")

(defvar etaf-org-typeset--native-hinted nil
  "Non-nil after hinting once per session about prebuilt native rendering.")

(defun etaf-org-typeset-clear-failed ()
  "Clear cached typeset failures so blocks retry on explicit reload."
  (etaf-doc-typeset-clear-failed))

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
  "Return ENV's 12 `#rrggbb' page color roles via `etaf-doc-typeset'."
  (etaf-doc-typeset-page-colors env))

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
  (expand-file-name (concat key ".svg")
                    (if (memq kind '(mermaid math))
                        etaf-org-typeset--cache-directory
                      etaf-org-typeset--diagram-directory)))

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
            (setq path (condition-case err
                           (etaf-doc-typeset-write-svg
                            etaf-org-typeset--diagram-directory key source)
                         (file-error
                          (message "etaf-org-typeset: write svg failed: %s"
                                   (error-message-string err))
                          nil))))
          (if path
              (let ((copy (copy-sequence block)))
                (setq copy (plist-put copy :picture path))
                (plist-put copy :picture-pixels
                           (etaf-org-typeset--image-pixels path)))
            block))
      block)))

;;; ---------------------------------------------------------------------------
;;; Request dispatch & figure view (delegated to `etaf-doc-typeset')
;;; ---------------------------------------------------------------------------

(defun etaf-org-typeset--notify (session &optional on-refresh)
  "Coalesce repaint of SESSION via ON-REFRESH after pictures arrive."
  (etaf-doc-cache-schedule-refresh
   session on-refresh :typeset-pending 0.15 :typeset-timer))

(defun etaf-org-typeset--dispatch-entry (session env page entry &optional on-refresh)
  "Dispatch async rendering for `(KIND SOURCE KEY)' ENTRY in SESSION."
  (let ((kind (nth 0 entry))
        (source (nth 1 entry))
        (key (nth 2 entry)))
    (unless (or (etaf-org-typeset--picture kind key)
                (gethash key etaf-org-typeset--running)
                (etaf-doc-typeset-failed-p key))
      (cond
       ((memq kind '(mermaid math))
        (if (etaf-org-typeset-available-p)
            (let ((opts-json (if (eq kind 'math) (nth 3 page) (nth 1 page))))
              (puthash key t etaf-org-typeset--running)
              (etaf-doc-typeset-request
               key kind source opts-json etaf-org-typeset--cache-directory
               (lambda (_path)
                 (remhash key etaf-org-typeset--running)
                 (etaf-org-typeset--notify session on-refresh))
               (lambda (msg fatal)
                 (remhash key etaf-org-typeset--running)
                 (when fatal
                   (etaf-doc-typeset-record-failure key msg)))
               (lambda () (buffer-live-p (plist-get session :buffer)))))
          (when (and (not noninteractive)
                     (not etaf-org-typeset--native-hinted))
            (setq etaf-org-typeset--native-hinted t)
            (message "etaf-org: Mermaid/math kept as source; run M-x etaf-install-native to enable fast zero-browser SVG rendering."))))
       ((memq kind '(dot plantuml))
        (let ((job nil))
          (setq job
                (etaf-doc-typeset-request-external
                 key kind source (etaf-org-typeset--page-colors env)
                 etaf-org-typeset--diagram-directory
                 (lambda (_path)
                   (plist-put session :active-jobs
                              (delq job (plist-get session :active-jobs)))
                   (etaf-org-typeset--notify session on-refresh))
                 (lambda (_msg)
                   (plist-put session :active-jobs
                              (delq job (plist-get session :active-jobs))))
                 (list :live-p
                       (lambda () (buffer-live-p (plist-get session :buffer))))))
          (when job
            (plist-put session :active-jobs
                       (cons job (plist-get session :active-jobs))))))))))

(defun etaf-org-typeset-request (session env &optional on-refresh)
  "Queue async rendering for uncached formulas and diagrams in SESSION."
  (when (and etaf-org-typeset
             (buffer-live-p (plist-get session :buffer))
             env)
    (let ((wanted nil))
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
                     ((not (etaf-doc-typeset-failed-p key))))
           (push (list kind source key) wanted))))
      (when wanted
        (let ((page (etaf-org-typeset--page-cache env))
              (entries (nreverse wanted)))
          (run-at-time
           0 nil
           (lambda ()
             (when (buffer-live-p (plist-get session :buffer))
               (dolist (entry entries)
                 (etaf-org-typeset--dispatch-entry
                  session env page entry on-refresh))))))))))

(defun etaf-org--typeset-figure (kind path env &optional eq-number caption cached-pixels)
  "Return the ETAF View for a cached formula or diagram PATH of KIND in ENV."
  (let ((measure (max 24 (or (plist-get env :width) 88))))
    (etaf-doc-typeset-figure-view
     kind path
     (append
      (list :width measure
            :viewport-width (or (plist-get env :viewport-width) measure)
            :pixels cached-pixels
            :max-rows (if (eq kind 'math) 16 44)
            :cell-metrics (etaf-org--cell-metrics)
            :palette env
            :eq-number eq-number
            :on-activate (lambda (p) (etaf-org--act env :activate-media 'image p)))
      (when caption (list :caption caption))))))

(provide 'etaf-org-typeset)
;;; etaf-org-typeset.el ends here
