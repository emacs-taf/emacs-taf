;;; etaf-md-typeset.el --- Draw diagrams and formulas in the background -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Markdown adapter over `etaf-doc-typeset' for asynchronous Mermaid diagrams,
;; MathJax display formulas, and Graphviz/PlantUML SVG diagrams backed by the
;; shared `~/.cache/etaf-doc/typeset/' cache and 120s failed-TTL tracker.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-theme)
(require 'etaf-md-session)
(require 'etaf-md-cache)
(require 'etaf-md-media)

(defgroup etaf-md-typeset nil
  "Diagrams and display formulas drawn asynchronously."
  :group 'etaf-md)

(defcustom etaf-md-typeset t
  "Whether the preview draws diagrams and display formulas as SVG pictures.
When nil, or when the renderer for a block is unavailable, diagram fences and
display formulas keep their source and plain-text rendering."
  :type 'boolean)

(defconst etaf-md-typeset--cache-directory
  (etaf-doc-cache-directory 'typeset)
  "Shared `~/.cache/etaf-doc/typeset/' directory holding rendered SVGs.")

(defconst etaf-md-typeset--scale 2
  "Pixels per point a native picture is drawn at.")

(defconst etaf-md-typeset--formula-scale 1.0
  "A display formula is set at the page's body size.")

(defconst etaf-md-typeset--picture-version 7
  "Version of the drawing a cache key stands for.")

(defconst etaf-md-typeset--max-rows 120
  "Upper row safety ceiling for typeset diagrams and display formulas.")

(defvar etaf-md-typeset--prefer-native t
  "When non-nil, use the embedded QuickJS native module when installed.")

(defvar etaf-md-typeset--running (make-hash-table :test #'equal)
  "Render in flight by block key, so one block never renders twice.")

(defvar etaf-md-typeset--native-hinted nil
  "Non-nil after hinting once per session about prebuilt native rendering.")

(defun etaf-md--typeset-pixels ()
  "Return the pixel size to typeset a formula at."
  (max 12 (round (* (etaf-md--base-pixels) etaf-md-typeset--formula-scale))))

(defun etaf-md-typeset--native-info ()
  "Return engine metadata plist when the native module is loaded, else nil."
  (when (and etaf-md-typeset etaf-md-typeset--prefer-native)
    (etaf-doc-typeset-info)))

(defun etaf-md-typeset-available-p ()
  "Return non-nil when this system can draw Mermaid diagrams and formulas."
  (and etaf-md-typeset
       etaf-md-typeset--prefer-native
       (etaf-doc-typeset-available-p)))

(defun etaf-md--typeset-kind-available-p (kind)
  "Return non-nil when renderer for KIND is available."
  (and etaf-md-typeset
       (if (memq kind '(dot plantuml))
           (etaf-doc-typeset-external-available-p kind)
         (etaf-md-typeset-available-p))))

;;; ---------------------------------------------------------------------------
;;; Colors, keys and cache lookup
;;; ---------------------------------------------------------------------------

(defun etaf-md--page-colors (env)
  "Return ENV's 12 `#rrggbb' page color roles via `etaf-doc-typeset'."
  (etaf-doc-typeset-page-colors env))

(defun etaf-md--typeset-colors (env)
  "Return `(PALETTE . INK)' drawn for ENV's page."
  (let* ((colors (etaf-md--page-colors env))
         (background (plist-get colors :page))
         (dark (> (etaf-color-contrast background "#ffffff")
                  (etaf-color-contrast background "#000000"))))
    (cons (if dark 'dark 'light) (plist-get colors :ink))))

(defun etaf-md--native-mermaid-options-json (env)
  "Return the JSON options string passed to the native QuickJS Pele engine."
  (etaf-doc-typeset-options-json
   'mermaid (etaf-md--page-colors env)
   (list :font-size (max 10 (round (etaf-md--base-pixels)))
         :scale etaf-md-typeset--scale)))

(defun etaf-md--native-math-options-json (env)
  "Return the JSON options string passed to the native QuickJS MathJax engine."
  (etaf-doc-typeset-options-json
   'math (etaf-md--page-colors env)
   (list :pixels (etaf-md--typeset-pixels)
         :cell-height (cdr (etaf-md--cell-metrics))
         :scale etaf-md-typeset--scale)))

(defun etaf-md--typeset-page (env)
  "Return ENV's page constants for a picture key: `(COLORS . CONFIG-HASH)'."
  (let ((signature (list (plist-get env :theme)
                         (plist-get env :background)
                         (plist-get env :ink)
                         (etaf-md--base-pixels)
                         'native)))
    (let ((cached (plist-get env :typeset-page)))
      (if (and cached (equal (car cached) signature))
          (cdr cached)
        (let* ((config-str (etaf-md--native-mermaid-options-json env))
               (page (cons (etaf-md--typeset-colors env)
                           (secure-hash 'sha1 config-str))))
          (plist-put env :typeset-page (cons signature page))
          page)))))

(defun etaf-md--typeset-key (kind source env)
  "Return the cache key of KIND drawn from SOURCE for ENV's surface."
  (let* ((page (etaf-md--typeset-page env))
         (colors (car page)))
    (secure-hash 'sha1
                 (format "native\n%s\n%d\n%s\n%s\n%s\n%s"
                         kind etaf-md-typeset--picture-version source
                         (car colors)
                         (cdr colors)
                         (if (eq kind 'math)
                             (format "%d/%d/%s"
                                     (etaf-md--typeset-pixels)
                                     (cdr (etaf-md--cell-metrics))
                                     (etaf-md--native-math-options-json env))
                           (cdr page))))))

(defun etaf-md--typeset-svg-path (key)
  "Return the SVG cache path of KEY."
  (expand-file-name (concat key ".svg") etaf-md-typeset--cache-directory))

(defun etaf-md--typeset-picture (key)
  "Return the cached SVG path for KEY, or nil when it is not drawn yet."
  (let ((vector (etaf-md--typeset-svg-path key)))
    (when (file-exists-p vector) vector)))

(defun etaf-md-typeset-attach (block env)
  "Return BLOCK carrying the picture already rendered for it in ENV."
  (cond
   ((eq (plist-get block :type) 'container)
    (let* ((children (plist-get block :children))
           (updated (mapcar (lambda (child) (etaf-md-typeset-attach child env))
                            children)))
      (if (cl-every #'eq children updated)
          block
        (plist-put (copy-sequence block) :children updated))))
   (t
    (let ((kind (etaf-md--typeset-block-kind block)))
      (cond
       ((not kind) block)
       ((not etaf-md-typeset)
        (if (plist-member block :picture)
            (let ((copy (copy-sequence block)))
              (cl-remf copy :picture)
              copy)
          block))
       (t
        (if-let* ((source (plist-get block :text))
                  ((not (string-blank-p source)))
                  (path (etaf-md--typeset-picture
                         (etaf-md--typeset-key kind source env))))
            (if (equal path (plist-get block :picture))
                block
              (plist-put (copy-sequence block) :picture path))
          block)))))))

(defun etaf-md--typeset-figure (kind path env)
  "Return the View of the SVG picture at PATH for KIND in ENV."
  (let* ((width (max 24 (or (plist-get env :figure-width)
                            (plist-get env :width)
                            (when-let* ((session (plist-get env :session)))
                              (cdr (etaf-md--page-widths
                                    session (etaf-md--read session :width))))
                            92)))
         (open-file (plist-get env :open-file))
         (open-lightbox (plist-get env :open-lightbox))
         (help (format "%s（按 RET 放大/打开）" (file-name-nondirectory path)))
         (label (format "%s 图表" (capitalize (symbol-name kind))))
         (activate
          (lambda (&optional p)
            (let ((target (or p path)))
              (etaf-md--activate-media
               env 'image target
               (lambda ()
                 (unless (and (functionp open-lightbox)
                              (funcall open-lightbox target label))
                   (when (functionp open-file)
                     (funcall open-file target))))))))
         (cap-node
          (unless (eq kind 'math)
            (etaf-node 'box
                       (list :role 'button :tab-index -1 :pointer 'hand
                             :help-echo help
                             :on-press (lambda () (funcall activate path)))
                       (list (etaf-md--caption-view
                              (format "▲ %s" kind) env))))))
    (etaf-doc-typeset-figure-view
     kind path
     (list :width width
           :viewport-width width
           :max-rows etaf-md-typeset--max-rows
           :cell-metrics (etaf-md--cell-metrics)
           :palette env
           :help-echo help
           :on-activate activate
           :caption cap-node))))

;;; ---------------------------------------------------------------------------
;;; Request collection & repaint batching
;;; ---------------------------------------------------------------------------

(defun etaf-md--typeset-collect-blocks (blocks env acc)
  "Collect missing typeset jobs from BLOCKS in ENV into ACC."
  (dolist (block blocks)
    (if (eq (plist-get block :type) 'container)
        (setq acc (etaf-md--typeset-collect-blocks
                   (plist-get block :children) env acc))
      (when-let* ((kind (etaf-md--typeset-block-kind block))
                  (source (plist-get block :text))
                  ((not (string-blank-p source)))
                  (key (etaf-md--typeset-key kind source env))
                  ((not (etaf-md--typeset-picture key)))
                  ((not (gethash key etaf-md-typeset--running)))
                  ((not (etaf-doc-typeset-failed-p key))))
        (push (list kind source key) acc))))
  acc)

(defun etaf-md--submit-typeset-job (session env on-repaint entry)
  "Submit one `(KIND SOURCE KEY)' typeset ENTRY for SESSION in ENV."
  (let ((kind (nth 0 entry))
        (source (nth 1 entry))
        (key (nth 2 entry)))
    (when (and (etaf-md--typeset-kind-available-p kind)
               (not (etaf-md--typeset-picture key))
               (not (gethash key etaf-md-typeset--running))
               (not (etaf-doc-typeset-failed-p key)))
      (if (memq kind '(dot plantuml))
          (etaf-doc-typeset-request-external
           key kind source (etaf-md--page-colors env)
           etaf-md-typeset--cache-directory
           (lambda (_path) (etaf-md--typeset-changed session on-repaint))
           (lambda (msg)
             (message "Preview kept a %s block's source: %s"
                      kind (truncate-string-to-width (or msg "failed") 160))))
        (puthash key t etaf-md-typeset--running)
        (let ((opts-json (if (eq kind 'math)
                             (etaf-md--native-math-options-json env)
                           (etaf-md--native-mermaid-options-json env))))
          (etaf-doc-typeset-request
           key kind source opts-json etaf-md-typeset--cache-directory
           (lambda (_path)
             (remhash key etaf-md-typeset--running)
             (etaf-md--typeset-changed session on-repaint))
           (lambda (msg fatal)
             (remhash key etaf-md-typeset--running)
             (when fatal
               (etaf-doc-typeset-record-failure
                key (or msg "the renderer gave no reason")))
             (message "Preview kept a %s block's source: %s"
                      (or kind 'drawing)
                      (truncate-string-to-width
                       (or msg "no reason given") 160)))))))))

(defun etaf-md-typeset-request (session env &optional on-repaint)
  "Start the renders SESSION's page needs using ENV, calling ON-REPAINT."
  (when (and etaf-md-typeset env)
    (let* ((blocks (mapcar (lambda (entry) (plist-get entry :block))
                           (plist-get (etaf-md--read session :document)
                                      :children)))
           (wanted (etaf-md--typeset-collect-blocks blocks env nil)))
      (when wanted
        (let ((any-avail (cl-some (lambda (e)
                                    (etaf-md--typeset-kind-available-p (car e)))
                                  wanted))
              (needs-native (cl-some (lambda (e)
                                       (memq (car e) '(mermaid math)))
                                     wanted)))
          (when any-avail
            (run-at-time
             0 nil
             (lambda ()
               (dolist (entry (nreverse wanted))
                 (etaf-md--submit-typeset-job session env on-repaint entry)))))
          (when (and needs-native
                     (not (etaf-md-typeset-available-p))
                     (not noninteractive)
                     (not etaf-md-typeset--native-hinted))
            (setq etaf-md-typeset--native-hinted t)
            (message "etaf-md: Mermaid/math kept as source; run M-x etaf-install-native to enable fast zero-browser SVG rendering.")))))))

(defun etaf-md--typeset-changed (session &optional on-repaint)
  "Repaint SESSION once via ON-REPAINT, however many pictures arrive together."
  (etaf-doc-cache-schedule-refresh
   session on-repaint :typeset-pending 0.05))

(defun etaf-md--render-code-block (block env)
  "Return BLOCK drawn as its typeset picture, or nil to keep its source."
  (when-let* ((kind (etaf-md--typeset-block-kind block))
              ((not (eq kind 'math)))
              (path (plist-get block :picture)))
    (etaf-md--typeset-figure kind path env)))

(defun etaf-md--render-math (block env)
  "Return display formula BLOCK typeset, or nil to keep the text rendering."
  (when-let* ((path (and (plist-get block :display)
                         (plist-get block :picture))))
    (etaf-md--typeset-figure 'math path env)))

(provide 'etaf-md-typeset)
;;; etaf-md-typeset.el ends here
