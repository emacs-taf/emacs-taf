;;; etaf-md-session.el --- Session primitives, pure AST helpers and hooks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Low-level foundation shared across `etaf-md' modules: reactive session
;; ref accessors, per-block state lookup, pure block/width predicates,
;; preview buffer identification, and late-bound hook slots that break
;; reverse dependencies between lower and upper layers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-md-theme)
(require 'etaf-md-node)

(defconst etaf-md--measure-gutter 2
  "Horizontal padding columns on each side of the reading measure.")

;;; ---------------------------------------------------------------------------
;;; Late-bound hook slots wired by upper modules
;;; ---------------------------------------------------------------------------

(defvar etaf-md--refresh-assets-fn nil
  "Symbol/function `(SESSION)' refreshing attached block assets in place.")

(defvar etaf-md--typeset-changed-fn nil
  "Symbol/function `(SESSION)' coalescing repaint after typeset/QR arrives.")

(defvar etaf-md--publish-fn nil
  "Symbol/function `(SESSION CONTENTS &optional DIRTY-SPAN LIVE-P)' to publish.")

(defvar etaf-md--session-text-fn nil
  "Symbol/function `(SESSION)' returning current markdown source text.")

(defvar etaf-md--base-env-fn nil
  "Symbol/function `(SESSION)' returning cached width-free rendering env.")

(defvar etaf-md--env-fn nil
  "Symbol/function `(SESSION)' returning width-aware rendering env.")

(defvar etaf-md--card-env-fn nil
  "Symbol/function `(SESSION ENV SCOPE)' building per-slot card env.")

(defvar etaf-md--video-card-fn nil
  "Symbol/function `(SESSION URL OCCURRENCE)' resolving a video card.")

(defvar etaf-md--open-doc-fn nil
  "Symbol/function `(SOURCE)' opening another markdown preview document.")

(defvar etaf-md--jump-file-fn nil
  "Symbol/function `(SESSION ABS-PATH &optional LINE)' jumping to a file.")

(defvar etaf-md--open-symbol-fn nil
  "Symbol/function `(SESSION NAME)' inspecting an Emacs symbol.")

(defvar etaf-md--run-command-fn nil
  "Symbol/function `(SESSION ENV CMD &optional CWD)' running a live command.")

(defvar etaf-md--typeset-available-fn nil
  "Zero-arg symbol/function reporting whether typeset engine is available.")

(defvar etaf-md--render-code-block-fn nil
  "Symbol/function `(BLOCK ENV)' rendering a typeset diagram code block.")

(defvar etaf-md--render-math-fn nil
  "Symbol/function `(BLOCK ENV)' rendering a typeset display formula.")

(defvar etaf-md--asset-attach-fns nil
  "Ordered alist `((KEY . FN) ...)' of `(BLOCK ENV SESSION)' block attachers.")

(defvar etaf-md--asset-request-fns nil
  "Ordered alist `((KEY . FN) ...)' of `(SESSION)' async asset requesters.")

(defun etaf-md--register-asset-attacher (key fn)
  "Register block asset attacher FN under KEY."
  (let ((cell (assq key etaf-md--asset-attach-fns)))
    (if cell
        (setcdr cell fn)
      (setq etaf-md--asset-attach-fns
            (append etaf-md--asset-attach-fns (list (cons key fn)))))))

(defun etaf-md--register-asset-requester (key fn)
  "Register async asset requester FN under KEY."
  (let ((cell (assq key etaf-md--asset-request-fns)))
    (if cell
        (setcdr cell fn)
      (setq etaf-md--asset-request-fns
            (append etaf-md--asset-request-fns (list (cons key fn)))))))

;;; ---------------------------------------------------------------------------
;;; Session ref accessors & preview buffer helpers
;;; ---------------------------------------------------------------------------

(defun etaf-md--ref (session key)
  "Return SESSION's reactive source named KEY."
  (plist-get session key))

(defun etaf-md--read (session key)
  "Return SESSION's current value for KEY, tracked while rendering."
  (etaf-value (etaf-md--ref session key)))

(defun etaf-md--write (session key value)
  "Publish VALUE as SESSION's new value for KEY; return VALUE."
  (let ((ref (etaf-md--ref session key)))
    (unless (equal (etaf-value ref) value)
      (etaf-set-value ref value))
    value))

(defun etaf-md--preview-buffer-p (&optional buffer)
  "Return non-nil when BUFFER (default current) hosts an `etaf-md' preview."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((state (etaf-app-state)))
          (and (listp state)
               (etaf-ref-p (plist-get state :document))
               t))))))

(defun etaf-md--preview-command-p (_symbol buffer)
  "Completion predicate limiting preview commands to active preview buffers."
  (etaf-md--preview-buffer-p buffer))

(defun etaf-md--current-session ()
  "Return the preview session of the current buffer."
  (let ((state (etaf-app-state)))
    (if (and (listp state)
             (etaf-ref-p (plist-get state :document)))
        state
      (user-error "Not an ETAF markdown preview buffer"))))

;;; ---------------------------------------------------------------------------
;;; Per-block reactive state storage
;;; ---------------------------------------------------------------------------

(defun etaf-md--block-state-ref (session identity)
  "Return the pre-allocated reactive ref storing state for IDENTITY.
Each top-level block owns its own `etaf-ref' in SESSION's `:block-states'
table (allocated when its entry is created, never during `:render'), so
toggling one control repaints only that block.  Falls back to SESSION's
`:block-state' ref when IDENTITY is not associated with a block slot."
  (when session
    (let ((table (plist-get session :block-states))
          (slot (if (consp identity) (car identity) identity)))
      (or (and (hash-table-p table) (gethash slot table))
          (plist-get session :block-state)))))

(defun etaf-md--block-state-prune (session slot)
  "Remove interactive container state belonging to retired SLOT in SESSION."
  (when-let* ((table (and session (plist-get session :block-states)))
              ((hash-table-p table)))
    (remhash slot table)))

;;; ---------------------------------------------------------------------------
;;; Pure AST, heading & page-width helpers
;;; ---------------------------------------------------------------------------

(defun etaf-md--figure-block-p (block)
  "Return non-nil when BLOCK is drawn as its own picture."
  (pcase (plist-get block :type)
    ('code-block (equal (plist-get block :lang) "mermaid"))
    ('math (and (plist-get block :display) t))))

(defun etaf-md--typeset-block-kind (block)
  "Return `mermaid', `math' or nil for AST BLOCK."
  (pcase (plist-get block :type)
    ('code-block (and (equal (plist-get block :lang) "mermaid") 'mermaid))
    ('math (and (plist-get block :display) 'math))))

(defun etaf-md--block-needs-width-p (block)
  "Return non-nil when BLOCK's own VDOM depends on available column width."
  (when (listp block)
    (let ((type (plist-get block :type)))
      (cond
       ((memq type '(table html-block)) t)
       ((eq type 'paragraph)
        (cl-some (lambda (child)
                   (let ((ctype (plist-get child :type)))
                     (or (memq ctype '(image html))
                         (and (eq ctype 'link)
                              (cl-some (lambda (sub)
                                         (memq (plist-get sub :type) '(image html)))
                                       (plist-get child :children))))))
                 (plist-get block :children)))
       ((etaf-md--figure-block-p block) t)
       ((eq type 'blockquote)
        (cl-some #'etaf-md--block-needs-width-p (plist-get block :children)))
       ((eq type 'list)
        (cl-some (lambda (item)
                   (cl-some #'etaf-md--block-needs-width-p
                            (plist-get item :children)))
                 (plist-get block :items)))
       (t nil)))))

(defun etaf-md--heading-ref (id)
  "Return the host ref symbol naming the heading box with anchor ID."
  (when (and (stringp id) (not (string-empty-p id)))
    (intern (format "etaf-md-heading-%s" id))))

(defun etaf-md--wrap-heading (block view)
  "Attach a host ref to VIEW when BLOCK is a heading with an anchor id."
  (let ((ref (and view
                  (eq (plist-get block :type) 'heading)
                  (etaf-md--heading-ref (plist-get block :id)))))
    (if ref
        (etaf-node 'box (list :ref ref :width 'stretch) (list view))
      view)))

(defun etaf-md--raw-viewport-columns (session)
  "Return SESSION's current canvas/window width in columns, or nil."
  (let* ((buffer (plist-get session :buffer))
         (window (and (buffer-live-p buffer) (get-buffer-window buffer t)))
         (rt (or (etaf-current-runtime)
                 (and (buffer-live-p buffer)
                      (etaf-runtime-for-buffer buffer))))
         (canvas-cols (when (and rt (etaf-runtime-mounted-p rt))
                        (let ((cols (etaf-canvas-columns rt)))
                          (and (integerp cols) (> cols 0) cols)))))
    (or canvas-cols
        (and (window-live-p window) (window-body-width window))
        (etaf-md--read session :viewport-width))))

(defun etaf-md--page-widths (session width)
  "Return `(MEASURE . FIGURE)' columns for SESSION's page, capped at WIDTH."
  (let* ((raw-cols (etaf-md--raw-viewport-columns session))
         (gutter etaf-md--measure-gutter)
         (available (if (and (integerp raw-cols) (> raw-cols 0))
                        (max 24 (- raw-cols (* 2 gutter)))
                      width)))
    (cons (min width available) available)))

(defun etaf-md--table-skeleton (block)
  "Return BLOCK's table as the pipe-and-dashes source that defines it."
  (let* ((columns (max 1 (length (or (plist-get block :aligns)
                                     (plist-get block :header)))))
         (cells (number-sequence 1 columns))
         (bar (concat "|" (mapconcat (lambda (_) "     |") cells "")))
         (rule (concat "|" (mapconcat (lambda (_) "-----|") cells ""))))
    (concat bar "\n" rule "\n" bar)))

(defun etaf-md--block-marker (block)
  "Return the source skeleton BLOCK paints when its render has no content."
  (pcase (plist-get block :type)
    ('heading (concat (make-string (max 1 (or (plist-get block :level) 1)) ?#) " "))
    ('list-item (if-let* ((start (plist-get block :start)))
                    (format "%s. " start)
                  "- "))
    ('blockquote "> ")
    ('code-block (let ((info (or (plist-get block :info)
                                 (plist-get block :lang) "")))
                   (if (string-empty-p info) "```" (concat "```" info))))
    ('table (etaf-md--table-skeleton block))
    (_ nil)))

(defun etaf-md--blank-p (value)
  "Return non-nil when VALUE holds no text."
  (string-empty-p (string-trim (or value ""))))

(defun etaf-md--block-content (block text)
  "Return BLOCK's own text in TEXT without its marker and line break."
  (when-let* ((begin (plist-get block :begin))
              (end (plist-get block :end))
              ((integerp begin))
              ((integerp end))
              ((<= 0 begin end (length text))))
    (let* ((slice (substring text begin end))
           (marker (etaf-md--block-marker block)))
      (when (and marker (string-prefix-p marker slice))
        (setq slice (substring slice (length marker))))
      (string-trim slice))))

(defun etaf-md--inline-text (node)
  "Return the text NODE paints across any block/inline shape."
  (cond ((stringp node) node)
        ((null node) "")
        ((and (consp node) (keywordp (car node)))
         (or (plist-get node :text)
             (and (eq (plist-get node :type) 'image)
                  (or (plist-get node :alt) (plist-get node :url) ""))
             (mapconcat #'etaf-md--inline-text (plist-get node :children) "")))
        ((listp node)
         (mapconcat #'etaf-md--inline-text node ""))
        (t "")))

(defun etaf-md--table-blank-p (block)
  "Return non-nil when BLOCK's table holds no cell text."
  (cl-every (lambda (row)
              (cl-every (lambda (cell)
                          (etaf-md--blank-p (etaf-md--inline-text cell)))
                        (if (listp row) row nil)))
            (remq nil (cons (plist-get block :header) (plist-get block :rows)))))

(defun etaf-md--block-empty-p (block &optional text)
  "Return non-nil when BLOCK paints no content, so the page shows its marker."
  (and (etaf-md--block-marker block)
       (pcase (plist-get block :type)
         ('table (etaf-md--table-blank-p block))
         ((or 'heading 'list-item 'blockquote 'code-block)
          (etaf-md--blank-p (etaf-md--inline-text block)))
         (_ (when text
              (etaf-md--blank-p (etaf-md--block-content block text)))))))

(provide 'etaf-md-session)
;;; etaf-md-session.el ends here
