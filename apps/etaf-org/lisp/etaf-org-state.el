;;; etaf-org-state.el --- Shared session state, env struct, walkers and hooks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Low-level shared state primitives, `etaf-org-env' record, palette/UI leaf
;; helpers, document tree walkers, and semantic color/action helpers shared
;; across `etaf-org' modules in a strictly acyclic DAG.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-node)
(require 'etaf-org-theme)
(require 'etaf-org-parse)

;;; ---------------------------------------------------------------------------
;;; Shared customization and constants
;;; ---------------------------------------------------------------------------

(defcustom etaf-org-width-min 40
  "Narrowest reading measure, in character cells."
  :type 'integer
  :group 'etaf-org)

(defcustom etaf-org-width-max 96
  "Widest reading measure, in character cells."
  :type 'integer
  :group 'etaf-org)

(defcustom etaf-org-toc-side 'left
  "Side of the frame where the independent TOC side window opens.
Set to `left' (the default) or `right'."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'etaf-org)

(defcustom etaf-org-toc-width 28
  "Width of the independent TOC side window, in character cells.
Clamped between 18 and 52 columns."
  :type 'integer
  :group 'etaf-org)

(defconst etaf-org--toc-width-min 18
  "Narrowest width of the independent TOC side window, in character cells.")

(defconst etaf-org--toc-width-max 52
  "Widest width of the independent TOC side window, in character cells.")

(defconst etaf-org--audio-extensions
  '("mp3" "wav" "ogg" "flac" "m4a" "aac" "opus")
  "Audio file extensions recognized as playable audio media cards.")

(defcustom etaf-org-image-max-height 24
  "Tallest image, in text lines."
  :type 'integer
  :group 'etaf-org)

;;; ---------------------------------------------------------------------------
;;; Session refs, predicates and file helpers
;;; ---------------------------------------------------------------------------

(defun etaf-org--safe-truename (path)
  "Return canonical `file-truename' for PATH, or nil on file errors."
  (when (and (stringp path) (not (string-empty-p path)))
    (condition-case _err
        (file-truename path)
      (file-error nil))))

(defun etaf-org--section-ref (id)
  "Return the deterministic host ref symbol for Org section ID."
  (when (and (stringp id) (not (string-empty-p id)))
    (intern (concat "etaf-org-section-" id))))

(defun etaf-org--footnote-ref (label)
  "Return the deterministic host ref symbol for Org footnote LABEL."
  (when (and (stringp label) (not (string-empty-p label)))
    (intern (concat "etaf-org-fn-" label))))

(defun etaf-org--clamp-toc-width (width)
  "Clamp TOC WIDTH to valid side-window columns."
  (etaf-doc-outline-clamp-width
   width etaf-org--toc-width-min etaf-org--toc-width-max etaf-org-toc-width))

(defun etaf-org--ref (session key)
  "Return SESSION's reactive source named KEY."
  (plist-get session key))

(defun etaf-org--read (session key)
  "Return SESSION's current value for KEY, tracked while rendering."
  (when-let* ((ref (etaf-org--ref session key)))
    (etaf-value ref)))

(defun etaf-org--write (session key value)
  "Publish VALUE as SESSION's new value for KEY and return it."
  (when-let* ((ref (etaf-org--ref session key)))
    (unless (equal (etaf-value ref) value)
      (etaf-set-value ref value)))
  value)

(defun etaf-org--session-p (state)
  "Return non-nil when STATE is an `etaf-org' preview session plist."
  (and (listp state)
       (eq (plist-get state :session-kind) 'etaf-org)
       (etaf-ref-p (plist-get state :document))
       t))

(defun etaf-org--preview-buffer-p (&optional buffer)
  "Return non-nil when BUFFER (defaulting to current) is an active preview."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (etaf-org--session-p (etaf-app-state))))))

(defun etaf-org--preview-command-p (_symbol buffer)
  "Completion predicate limiting preview commands to active preview buffers."
  (etaf-org--preview-buffer-p buffer))

;;; ---------------------------------------------------------------------------
;;; Tree walking
;;; ---------------------------------------------------------------------------

(defun etaf-org--walk-sections (sections function)
  "Call FUNCTION on every section in SECTIONS."
  (dolist (section sections)
    (funcall function section)
    (etaf-org--walk-sections (etaf-org-section-children section) function)))

(defun etaf-org--walk-blocks (blocks function)
  "Call FUNCTION recursively on every block and `etaf-org-node' in BLOCKS."
  (dolist (block blocks)
    (cond
     ((etaf-org-node-p block)
      (when-let* ((inner (etaf-org-node-block block)))
        (etaf-org--walk-blocks (list inner) function))
      (when-let* ((kids (etaf-org-node-children block)))
        (etaf-org--walk-blocks kids function)))
     ((and (listp block) (keywordp (car block)))
      (funcall function block)
      (when-let* ((children (plist-get block :blocks)))
        (etaf-org--walk-blocks children function))
      (when-let* ((children (plist-get block :children)))
        (etaf-org--walk-blocks children function))
      (dolist (item (plist-get block :items))
        (etaf-org--walk-blocks (plist-get item :blocks) function))))))

(defun etaf-org--walk-document-blocks (document function)
  "Call FUNCTION on every block across DOCUMENT's preamble and sections."
  (when document
    (etaf-org--walk-blocks (plist-get document :preamble) function)
    (etaf-org--walk-sections
     (plist-get document :sections)
     (lambda (section)
       (etaf-org--walk-blocks (etaf-org-section-body section) function)))))

(defun etaf-org--walk-published-section-entries (entries function)
  "Call FUNCTION on every published block across section ENTRIES recursively."
  (dolist (entry entries)
    (dolist (bentry (plist-get entry :body))
      (when-let* ((block (or (when-let* ((slot (plist-get bentry :slot))
                                         (cell (plist-get slot :cell)))
                               (etaf-value cell))
                             (plist-get bentry :block))))
        (etaf-org--walk-blocks (list block) function)))
    (etaf-org--walk-published-section-entries
     (plist-get entry :children) function)))

(defun etaf-org--walk-published-blocks (document function)
  "Call FUNCTION on every published (asset-attached) block in DOCUMENT order."
  (when document
    (if (or (plist-get document :preamble-entries)
            (plist-get document :section-entries))
        (progn
          (dolist (bentry (plist-get document :preamble-entries))
            (when-let* ((block (or (when-let* ((slot (plist-get bentry :slot))
                                               (cell (plist-get slot :cell)))
                                     (etaf-value cell))
                                   (plist-get bentry :block))))
              (etaf-org--walk-blocks (list block) function)))
          (etaf-org--walk-published-section-entries
           (plist-get document :section-entries) function))
      (etaf-org--walk-document-blocks document function))))

;;; ---------------------------------------------------------------------------
;;; `etaf-org-env' record, palette helpers and per-block state
;;; ---------------------------------------------------------------------------

(cl-defstruct (etaf-org-env (:constructor etaf-org-env-create)
                            (:copier nil))
  "The rendering context handed to a node paint function."
  session
  node
  width
  state
  state-scope
  palette
  theme
  block
  slot
  section
  legacy-env)

(defvar etaf-org--render-child-index nil
  "Dynamic 0-based index of the child node currently being painted.")

(defun etaf-org--narrow-legacy-env (legacy width &optional scope narrowed)
  "Return LEGACY with `:width' updated to WIDTH, optional SCOPE, and NARROWED."
  (when legacy
    (let ((is-narrow (and (or narrowed (plist-get legacy :narrowed)) t)))
      (if (and (eql (plist-get legacy :width) width)
               (eq (and (plist-get legacy :narrowed) t) is-narrow)
               (equal (plist-get legacy :state-scope) scope))
          legacy
        (let ((copy (copy-sequence legacy)))
          (setq copy (plist-put copy :width width))
          (setq copy (plist-put copy :narrowed is-narrow))
          (plist-put copy :state-scope scope))))))

(defun etaf-org--env-with-scope (env scope)
  "Return a copy of ENV whose `:state-scope' (and legacy-env) is SCOPE."
  (let* ((w (or (etaf-org-env-width env) 88))
         (legacy (etaf-org-env-legacy-env env)))
    (etaf-org-env-create
     :session (etaf-org-env-session env)
     :node (etaf-org-env-node env)
     :width w
     :state (etaf-org-env-state env)
     :state-scope scope
     :palette (etaf-org-env-palette env)
     :theme (etaf-org-env-theme env)
     :block (etaf-org-env-block env)
     :slot (etaf-org-env-slot env)
     :section (etaf-org-env-section env)
     :legacy-env (etaf-org--narrow-legacy-env legacy w scope t))))

(defun etaf-org--env-with-width (env width)
  "Return a copy of ENV whose available column count is narrowed to WIDTH."
  (let* ((w (max 1 width))
         (scope (etaf-org-env-state-scope env))
         (legacy (etaf-org-env-legacy-env env)))
    (if (eql (etaf-org-env-width env) w)
        env
      (etaf-org-env-create
       :session (etaf-org-env-session env)
       :node (etaf-org-env-node env)
       :width w
       :state (etaf-org-env-state env)
       :state-scope scope
       :palette (etaf-org-env-palette env)
       :theme (etaf-org-env-theme env)
       :block (etaf-org-env-block env)
       :slot (etaf-org-env-slot env)
       :section (etaf-org-env-section env)
       :legacy-env (etaf-org--narrow-legacy-env legacy w scope t)))))

(defun etaf-org--env-for-node (env node &optional width)
  "Return a child environment derived from ENV bound to NODE.
Isolates per-block state under a deterministic nested scope whenever NODE
differs from ENV's current node so nested `details'/`tabs' never collide."
  (let* ((w (max 1 (or width (etaf-org-env-width env) 88)))
         (cur-node (etaf-org-env-node env))
         (same-node (eq node cur-node))
         (cur-scope (etaf-org-env-state-scope env))
         (child-idx (or (and (etaf-org-node-p cur-node)
                             (cl-position node (etaf-org-node-children cur-node)
                                          :test #'eq))
                        etaf-org--render-child-index))
         (next-scope
          (if (or same-node (null cur-node))
              cur-scope
            (cons (list (and (etaf-org-node-p node) (etaf-org-node-type node))
                        (and (etaf-org-node-p node) (etaf-org-node-line node))
                        child-idx)
                  cur-scope)))
         (legacy (etaf-org-env-legacy-env env))
         (narrowed (or width (not same-node))))
    (etaf-org-env-create
     :session (etaf-org-env-session env)
     :node node
     :width w
     :state (etaf-org-env-state env)
     :state-scope next-scope
     :palette (etaf-org-env-palette env)
     :theme (etaf-org-env-theme env)
     :block (if (etaf-org-node-p node) (etaf-org-node-block node) node)
     :slot (etaf-org-env-slot env)
     :section (etaf-org-env-section env)
     :legacy-env (etaf-org--narrow-legacy-env legacy w next-scope narrowed))))

(defun etaf-org--palette-value (palette key)
  "Return KEY's color from PALETTE (alist or plist)."
  (etaf-doc-theme-color palette key))

(defun etaf-org--env-color (env key)
  "Return semantic color KEY from ENV's palette."
  (let ((palette (if (etaf-org-env-p env)
                     (etaf-org-env-palette env)
                   (plist-get env :palette))))
    (or (etaf-org--palette-value palette key)
        (etaf-org--palette-value (cdr (assq 'light etaf-org-themes)) key))))

(defun etaf-org--muted (env)
  "Return the muted foreground color for ENV."
  (or (etaf-org--env-color env :muted) "#9198a1"))

(defun etaf-org--mono-family ()
  "Return the optional `:font-mono' theme token, or nil for unified body font.
Matches `etaf-doc-markdown--mono-family': avoids forcing Emacs `fixed-pitch'
(\"Monospace\") which switches to mismatched fallback fonts on macOS/Windows."
  (let ((family (etaf-theme-token :font-mono nil)))
    (and (stringp family) (not (string-empty-p family)) family)))

(defun etaf-org--hover-p (env)
  "Return non-nil when ENV's session enables pointer hover feedback."
  (let ((session (if (etaf-org-env-p env)
                     (etaf-org-env-session env)
                   (plist-get env :session))))
    (if (and session (plist-member session :link-hover))
        (plist-get session :link-hover)
      t)))

(defun etaf-org--hover-fill (env &optional variant)
  "Return a theme-derived hover fill for unselected leaf controls in ENV."
  (when (etaf-org--hover-p env)
    (let ((palette (if (etaf-org-env-p env)
                       (etaf-org-env-palette env)
                     (plist-get env :palette))))
      (pcase variant
        ('soft (or (etaf-org--palette-value palette :panel2)
                   (etaf-org--palette-value palette :panel)))
        (_ (or (etaf-org--palette-value palette :accent-soft)
               (etaf-org--palette-value palette :panel2)))))))

(defun etaf-org--leaf-button (env label on-press &rest opts)
  "Return a single-face interactive leaf control in ENV."
  (let ((palette (if (etaf-org-env-p env)
                     (etaf-org-env-palette env)
                   (plist-get env :palette))))
    (apply #'etaf-doc-widget-leaf-button
           palette label on-press
           :hover (etaf-org--hover-p env)
           opts)))

(defun etaf-org--hairline (env)
  "Return a 1px solid hairline border spec matching ENV's theme."
  (list '(px 1) 'solid (or (etaf-org--env-color env :border) "#d1d9e0")))

(defun etaf-org--failure-view (env source messages)
  "Return an inline non-blocking diagnostic view for SOURCE with MESSAGES."
  (let ((msgs (if (listp messages) messages (list messages)))
        (muted (etaf-org--muted env))
        (danger (or (etaf-org--env-color env :danger) "#d1242f"))
        (panel (etaf-org--env-color env :panel)))
    (etaf-node 'column
               (list :width 'stretch
                     :item-gap '(lh 0)
                     :background-color panel
                     :border-left (list '(px 2) 'solid danger)
                     :padding '((lh 0) (ch 2)))
               (append
                (mapcar (lambda (msg)
                          (etaf-node 'text
                                     (list :color danger :font-weight 'bold)
                                     (list (format "%s" msg))))
                        msgs)
                (when (and (stringp source) (not (string-empty-p source)))
                  (list (etaf-node 'box
                                   (list :width 'stretch :wrap-mode 'char)
                                   (list (etaf-node 'text
                                                    (list :color muted)
                                                    (list source))))))))))

(defun etaf-org--resolve-color-token (env token)
  "Resolve semantic color TOKEN name to a palette color in ENV."
  (pcase (intern (downcase (format "%s" token)))
    ('background (etaf-org--env-color env :bg))
    ('foreground (etaf-org--env-color env :ink))
    ('muted (etaf-org--env-color env :muted))
    ('faint (etaf-org--env-color env :faint))
    ('border (etaf-org--env-color env :border))
    ('surface-raised (etaf-org--env-color env :panel))
    ('surface-sunken (or (etaf-org--env-color env :sunken)
                         (etaf-org--env-color env :panel2)))
    ('quote (etaf-org--env-color env :quote-bg))
    ('quote-bar (etaf-org--env-color env :quote-bar))
    ('table-header (etaf-org--env-color env :table-header))
    ('table-stripe (etaf-org--env-color env :table-stripe))
    ('heading (etaf-org--env-color env :heading))
    ('primary (etaf-org--env-color env :accent))
    ('primary-soft (etaf-org--env-color env :accent-soft))
    ('success (etaf-org--env-color env :ok))
    ('success-soft (etaf-org--env-color env :ok-soft))
    ('warning (etaf-org--env-color env :warn))
    ('warning-soft (etaf-org--env-color env :warn-soft))
    ('danger (etaf-org--env-color env :danger))
    ('danger-soft (etaf-org--env-color env :danger-soft))
    ('important (etaf-org--env-color env :important))
    ('important-soft (etaf-org--env-color env :important-soft))
    (_ (or (etaf-org--env-color env (etaf-org--attr-key token))
           token))))

(defun etaf-org-attr (env key &optional node)
  "Return KEY's resolved value on NODE, or on ENV's own node.
Style rules beat the document, the document beats the declaration's default,
and derived attributes come exclusively from parse/derive."
  (let* ((target (or node (etaf-org-env-node env)))
         (val (if (etaf-org-node-p target)
                  (etaf-org--resolve-attr target key)
                (plist-get (plist-get target :attrs) (etaf-org--attr-key key)))))
    (if (and (etaf-org-node-p target) (stringp val))
        (let* ((def (etaf-org-node-definition (etaf-org-node-type target)))
               (decl (etaf-org--declaration (plist-get def :attrs) key)))
          (if (and decl (eq (plist-get decl :type) 'color)
                   (not (string-prefix-p "#" val)))
              (etaf-org--resolve-color-token env val)
            val))
      val)))

(defun etaf-org--scoped-state-key (env key)
  "Return the storage key for KEY in ENV's block-state plist."
  (if-let* ((scope (etaf-org-env-state-scope env)))
      (cons scope key)
    key))

(defun etaf-org-block-state (env key &optional default)
  "Return per-block reactive state for KEY in ENV, or DEFAULT."
  (let ((state-ref (etaf-org-env-state env))
        (skey (etaf-org--scoped-state-key env key)))
    (if (etaf-ref-p state-ref)
        (let ((plist (etaf-value state-ref)))
          (if (plist-member plist skey #'equal)
              (plist-get plist skey #'equal)
            default))
      default)))

(defun etaf-org--act (env key &rest args)
  "Call ENV's action KEY with ARGS, when present."
  (when-let* ((actions (plist-get env :actions))
              (fn (plist-get actions key)))
    (apply fn args)))

(defun etaf-org-surface (env word)
  "Convert semantic surface WORD to a palette color in ENV, or nil for `none'."
  (let ((sym (if (symbolp word) word (intern (downcase (format "%s" word))))))
    (pcase sym
      ('none nil)
      ('page (etaf-org--env-color env :bg))
      ('raised (etaf-org--env-color env :panel))
      ('sunken (or (etaf-org--env-color env :sunken)
                   (etaf-org--env-color env :panel2)))
      ('quote (etaf-org--env-color env :quote-bg))
      ('table-header (etaf-org--env-color env :table-header))
      ('table-stripe (etaf-org--env-color env :table-stripe))
      (_ nil))))

(defun etaf-org-accent (env word &optional soft)
  "Convert accent WORD to its foreground (or SOFT fill) color in ENV."
  (let ((sym (if (symbolp word) word (intern (downcase (format "%s" word))))))
    (if soft
        (pcase sym
          ('primary (etaf-org--env-color env :accent-soft))
          ('info (etaf-org--env-color env :info-soft))
          ('success (etaf-org--env-color env :ok-soft))
          ('warning (etaf-org--env-color env :warn-soft))
          ('danger (etaf-org--env-color env :danger-soft))
          ('important (etaf-org--env-color env :important-soft))
          (_ (etaf-org--env-color env :panel)))
      (pcase sym
        ('primary (etaf-org--env-color env :accent))
        ('info (etaf-org--env-color env :info))
        ('success (etaf-org--env-color env :ok))
        ('warning (etaf-org--env-color env :warn))
        ('danger (etaf-org--env-color env :danger))
        ('important (etaf-org--env-color env :important))
        (_ (etaf-org--env-color env :ink))))))

(defun etaf-org--propagate-target (session target-id key value)
  "Propagate reactive state KEY = VALUE to the block slot named TARGET-ID."
  (when-let* ((ht (plist-get session :id-slots))
              (slot (and (hash-table-p ht) (gethash target-id ht)))
              (state-ref (plist-get slot :state)))
    (let ((old (copy-sequence (or (etaf-value state-ref) nil))))
      (etaf-set-value state-ref (plist-put old key value)))))

(defun etaf-org-set-block-state (env key value)
  "Store VALUE under KEY in ENV's per-block reactive state and return VALUE.
When ENV's node declares `:target', propagates `:selected' updates to that
target block."
  (let ((state-ref (etaf-org-env-state env))
        (skey (etaf-org--scoped-state-key env key)))
    (when (etaf-ref-p state-ref)
      (let* ((old (copy-sequence (or (etaf-value state-ref) nil)))
             (next (plist-put old skey value #'equal)))
        (etaf-set-value state-ref next)))
    (when-let* ((node (etaf-org-env-node env))
                ((etaf-org-node-p node))
                (target (etaf-org-attr env :target))
                (session (etaf-org-env-session env)))
      (when (memq key '(:selected :active))
        (etaf-org--propagate-target session target key value)))
    value))

(defun etaf-org-available-width (env)
  "Return the available column count for ENV's block."
  (max 8 (or (etaf-org-env-width env)
             (and (etaf-org-env-legacy-env env)
                  (plist-get (etaf-org-env-legacy-env env) :width))
             88)))

(provide 'etaf-org-state)
;;; etaf-org-state.el ends here
