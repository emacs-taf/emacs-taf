;;; etaf-md-env.el --- What a node paint may read -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; A paint receives one argument, the environment of the block being painted:
;; the node itself plus the services the renderer owns.  It reads attributes
;; through `etaf-md-attr', paints children through `etaf-md-content' and
;; `etaf-md-render', and turns `surface' and `accent' words into colours.  It
;; cannot read a file, reach the network or see another block.
;;
;; The environment has one node.  A child is passed back in as the last
;; argument of `etaf-md-attr', `etaf-md-children' or `etaf-md-render', never by
;; mutating the environment.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-node)
(require 'etaf-md-theme)
(require 'etaf-md-session)
(require 'etaf-md-nav)

(cl-defstruct (etaf-md-env (:constructor etaf-md-env-create)
                           (:copier nil))
  "The context one block is painted in."
  session
  node
  width
  width-adjust
  state
  palette
  theme
  block
  slot
  root-begin)

(defun etaf-md--env-with-width (env width)
  "Return a copy of ENV whose available column count is narrowed to WIDTH."
  (etaf-md-env-create
   :session (etaf-md-env-session env)
   :node (etaf-md-env-node env)
   :width (max 1 width)
   :width-adjust nil
   :state (etaf-md-env-state env)
   :palette (etaf-md-env-palette env)
   :theme (etaf-md-env-theme env)
   :block (etaf-md-env-block env)
   :slot (etaf-md-env-slot env)
   :root-begin (etaf-md-env-root-begin env)))

(defun etaf-md--env-narrow-lazy (env adjust)
  "Return a copy of ENV deferring width narrowing through function ADJUST.
ADJUST receives the outer available width and returns the narrowed width, and is
invoked only if a descendant actually queries `etaf-md-available-width' or
renders a width-dependent Markdown block (such as a table or figure)."
  (let ((prev (etaf-md-env-width-adjust env)))
    (etaf-md-env-create
     :session (etaf-md-env-session env)
     :node (etaf-md-env-node env)
     :width (etaf-md-env-width env)
     :width-adjust (if prev
                       (lambda (avail) (funcall adjust (funcall prev avail)))
                     adjust)
     :state (etaf-md-env-state env)
     :palette (etaf-md-env-palette env)
     :theme (etaf-md-env-theme env)
     :block (etaf-md-env-block env)
     :slot (etaf-md-env-slot env)
     :root-begin (etaf-md-env-root-begin env))))

(defun etaf-md--markdown-env (env &optional block)
  "Return the `etaf-doc-markdown' rendering env for paint ENV and optional BLOCK.
Preserves page services and interactive state while subscribing to width only
when ENV carries an explicit narrowed width or BLOCK actually requires width."
  (let* ((session (etaf-md-env-session env))
         (explicit-w (etaf-md-env-width env))
         (adjust (etaf-md-env-width-adjust env))
         (need-w (or explicit-w
                     (and block (etaf-md--block-needs-width-p block))))
         (base (cond
                ((and session need-w etaf-md--env-fn)
                 (copy-sequence (funcall etaf-md--env-fn session)))
                ((and session etaf-md--base-env-fn)
                 (copy-sequence (funcall etaf-md--base-env-fn session)))
                (t
                 (list :theme (etaf-md-env-theme env)
                       :palette (etaf-md-env-palette env))))))
    (cond
     ((or explicit-w (and need-w adjust))
      (setq base (plist-put base :width (etaf-md-available-width env)))))
    (when session
      (let* ((slot (etaf-md-env-slot env))
             (root-begin (etaf-md-env-root-begin env))
             (b-begin (and block (plist-get block :begin)))
             (rel (cond
                   ((and (integerp b-begin) (integerp root-begin))
                    (- b-begin root-begin))
                   (b-begin b-begin)
                   (t (etaf-md--block-identity env))))
             (scope (list 'container (or slot (etaf-md--block-identity env)) rel))
             (occurrences (make-hash-table :test #'equal)))
        (setq base (plist-put base :video-card
                              (lambda (url)
                                (when etaf-md--video-card-fn
                                  (funcall etaf-md--video-card-fn
                                           session url
                                           (list scope (cl-incf (gethash url occurrences 0)))))))))
      (setq base (plist-put base :block-state
                            (lambda (key &optional default)
                              (etaf-md-block-state env key default))))
      (setq base (plist-put base :set-block-state
                            (lambda (key value)
                              (etaf-md-set-block-state env key value)))))
    base))

(defun etaf-md--paint (node env)
  "Return the view ENV's definition gives NODE, or a failure line."
  (let* ((type (etaf-md-node-type node))
         (definition (etaf-md-node-definition type))
         (problems (and definition (plist-get definition :view)
                        (etaf-md--all-problems node))))
    (cond
     (problems
      (etaf-md--failure-view
       env (or (etaf-md-node-source node) "") (cadr (car problems))))
     ((and definition (plist-get definition :view))
      (let ((inner (etaf-md-env-create
                    :session (etaf-md-env-session env)
                    :node node
                    :width (etaf-md-env-width env)
                    :width-adjust (etaf-md-env-width-adjust env)
                    :state (etaf-md-env-state env)
                    :palette (etaf-md-env-palette env)
                    :theme (etaf-md-env-theme env)
                    :block (etaf-md-node-block node)
                    :slot (etaf-md-env-slot env)
                    :root-begin (etaf-md-env-root-begin env))))
        (condition-case err
            (funcall (plist-get definition :view) inner)
          (etaf-md-error
           (etaf-md--failure-view
            env (or (etaf-md-node-source node) "")
            (or (and (stringp (cadr err)) (cadr err))
                (error-message-string err)))))))
     ;; A Markdown block the new model does not define yet keeps the painter
     ;; it has today; only a container with no definition is a failure,
     ;; because a container cannot be painted without one.
     ((and (etaf-md-node-block node)
           (not (eq (plist-get (etaf-md-node-block node) :type) 'container)))
      (let ((block (etaf-md-node-block node)))
        (etaf-md--wrap-heading
         block
         (etaf-doc-markdown-view-block
          block
          ;; A block painted below a container keeps the page services: media,
          ;; links and the page directory are part of the environment the block
          ;; was written for, and a minimal plist would show a placeholder.
          (etaf-md--markdown-env env block)))))
     (t
      (etaf-md--failure-view
       env (or (etaf-md-node-source node)
               (format "::: %s" (or (etaf-md-node-type node) "?")))
       (format "没有 %s 的定义" type))))))

(defun etaf-md--failure-view (env source message)
  "Return SOURCE painted as text with MESSAGE under it."
  (etaf-view
   (column :item-gap '(lh 0)
     (text :color (etaf-md--muted env)
       (expr source))
     (text :color (etaf-md--muted env) :font-weight 'bold
       (expr message)))))

(defun etaf-md--muted (env)
  "Return the muted ink of ENV's palette."
  (or (etaf-md--palette-value (etaf-md-env-palette env) :muted) "#9198a1"))

(defun etaf-md--hover-p (env)
  "Return non-nil when ENV's session enables pointer hover feedback."
  (let ((session (etaf-md-env-session env)))
    (if (and session (plist-member session :link-hover))
        (plist-get session :link-hover)
      t)))

(defun etaf-md--hover-fill (env &optional variant)
  "Return a theme-derived hover fill for leaf controls in ENV, or nil."
  (when (etaf-md--hover-p env)
    (let ((palette (etaf-md-env-palette env)))
      (pcase variant
        ('soft (or (etaf-md--palette-value palette :panel2)
                   (etaf-md--palette-value palette :panel)))
        (_ (or (etaf-md--palette-value palette :accent-soft)
               (etaf-md--palette-value palette :panel2)))))))

(defun etaf-md--leaf-button (env label on-press &rest opts)
  "Return a single-face interactive leaf control in ENV."
  (apply #'etaf-doc-widget-leaf-button
         (etaf-md-env-palette env) label on-press
         :hover (etaf-md--hover-p env)
         opts))

(defun etaf-md--hairline (env)
  "Return a one-pixel border as the Theme ENV's page lives in defines it.
The border token is the theme's own line colour.  Drawing the frame in an
accent instead would reuse the body ink, which is four times heavier than the
hairline the markdown tables already use; an accent is a highlight, not an
edge.  The palette supplies the fallback for a page mounted without a Theme."
  (etaf-theme-token
   :ui-panel-border
   (plist-get (etaf-md-theme-tokens (etaf-md-env-theme env)
                                    (etaf-md-env-palette env))
              :ui-panel-border)
   (lambda (color) (list (list 'px 1) 'solid color))))

;;; The twelve functions

(defun etaf-md-attr (env key &optional node)
  "Return KEY's final value on NODE, or on ENV's own node.
A style rule wins over the document, the document over the declaration's
default, and a derived attribute has only the value the parser or the derive
step wrote."
  (etaf-md--value (or node (etaf-md-env-node env)) key (etaf-md-env-node env)))

(defun etaf-md-type (env)
  "Return the type name of ENV's node."
  (etaf-md-node-type (etaf-md-env-node env)))

(defun etaf-md-children (env &optional node)
  "Return NODE's children, or ENV's own node's children."
  (etaf-md-node-children (or node (etaf-md-env-node env))))

(defun etaf-md-content (env)
  "Return ENV's children painted as one view."
  (etaf-md-render env (etaf-md-children env)))

(defun etaf-md-render (env nodes)
  "Return NODES painted as one view, stacked in document order.
Separates adjacent block views inside containers with one blank line, matching
top-level document block rhythm."
  (let ((views
         (delq nil
               (mapcar (lambda (node) (etaf-md--paint node env))
                       (cl-remove-if
                        (lambda (node) (eq (plist-get node :type) 'blank))
                        nodes)))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 1)
       (expr views)))))

(defun etaf-md--palette-value (palette key)
  "Return KEY's colour from PALETTE, in alist or plist form.
A theme palette is an alist; a hand-built one may be a plist.  Both reach
the same component, so the lookup accepts either."
  (or (alist-get key palette) (plist-get palette key)))

(defun etaf-md-surface (env word)
  "Return surface WORD as a colour for ENV, or nil for none."
  (let ((palette (etaf-md-env-palette env)))
    (pcase word
      ('none nil)
      ('page (etaf-md--palette-value palette :bg))
      ('raised (or (etaf-md--palette-value palette :panel)
                   (etaf-md--palette-value palette :panel2)))
      ('sunken (or (etaf-md--palette-value palette :sunken)
                   (etaf-md--palette-value palette :panel2)
                   (etaf-md--palette-value palette :panel)))
      ('quote (etaf-md--palette-value palette :quote-bg))
      ('table-header (etaf-md--palette-value palette :table-header))
      ('table-stripe (etaf-md--palette-value palette :table-stripe)))))

(defun etaf-md-accent (env word)
  "Return accent WORD as a colour for ENV.
Every word reads the page's palette first, so a light page and a dark page
keep their own ink instead of sharing one fixed set of colours."
  (let* ((palette (etaf-md-env-palette env))
         (value (lambda (key fallback)
                  (or (etaf-md--palette-value palette key) fallback))))
    (pcase word
      ('neutral (funcall value :muted "#9198a1"))
      ('primary (funcall value :accent "#4493f8"))
      ('info (funcall value :accent "#4493f8"))
      ('success (funcall value :ok "#2da44e"))
      ('warning (funcall value :warn "#bf8700"))
      ('danger (funcall value :danger "#cf222e"))
      ('important (funcall value :important "#8250df")))))

(defun etaf-md-default-view (env)
  "Return ENV's node painted with the definition's previous view."
  (let ((definition (etaf-md-node-definition (etaf-md-node-type (etaf-md-env-node env)))))
    (if-let* ((view (plist-get definition :default-view)))
        (funcall view env)
      (etaf-md--paint (etaf-md-env-node env) env))))

(defun etaf-md-follow-link (env target)
  "Open TARGET for ENV's session; return non-nil when it was followed."
  (let ((session (etaf-md-env-session env)))
    (when (and session target)
      (if-let* ((open (plist-get session :open-url)))
          (funcall open target)
        (etaf-md--open-url session target))
      t)))

(defun etaf-md--block-identity (env)
  "Return the identity ENV's block keeps across repaints and edits above it.
Top-level containers use their block's stable slot symbol; nested containers
combine that slot with their type and offset relative to the top-level block so
editing lines above the container never resets its interactive state."
  (let* ((slot (etaf-md-env-slot env))
         (node (etaf-md-env-node env))
         (block (and node (etaf-md-node-block node)))
         (begin (and block (plist-get block :begin)))
         (root-begin (etaf-md-env-root-begin env)))
    (cond
     ((and slot (or (null begin) (null root-begin) (eql begin root-begin)))
      slot)
     (slot
      (list slot (etaf-md-node-type node) (- begin root-begin)))
     (t (or begin 0)))))

(defun etaf-md--accepts (env child)
  "Return ENV's declaration of CHILD's type, or nil when it accepts it open."
  (let* ((definition (etaf-md-node-definition (etaf-md-type env)))
         (accepts (plist-get definition :accepts))
         (entry (and accepts (assq (etaf-md-node-type child) accepts))))
    (when accepts (or entry 'rejected))))

(defun etaf-md--child-problems (env child)
  "Return messages for CHILD's attributes that break ENV's declaration."
  (let* ((entry (etaf-md--accepts env child))
         (attrs (etaf-md-node-attrs child))
         (decls (etaf-md--declarations
                 (plist-get (and (consp (cdr-safe entry)) (cdr entry)) :attrs)))
         (problems nil))
    (cond
     ((null entry) nil)
     ((eq entry 'rejected)
      (list (format "%s is not a child of %s"
                    (etaf-md-node-type child) (etaf-md-type env))))
     (t
      (dolist (decl decls (nreverse problems))
        (let* ((key (car decl))
               (value (plist-get attrs key))
               (problem (and value
                             (etaf-md--value-problem
                              key (cdr decl) value 'document))))
          (cond ((and (plist-get (cdr decl) :required) (null value))
                 (push (format "%s is required"
                               (substring (symbol-name key) 1))
                       problems))
                (problem (push problem problems)))))))))

(defun etaf-md--child-view (env child)
  "Return CHILD's own body painted under ENV, or its failure line."
  (let ((problems (etaf-md--child-problems env child)))
    (if problems
        (etaf-md--failure-view
         env (or (etaf-md-attr env :title child)
                 (format "%s" (etaf-md-node-type child)))
         (car problems))
      (etaf-md-render env (etaf-md-children env child)))))

(defun etaf-md--component-view-env (env)
  "Return the plist view helpers read, built from paint ENV."
  (let ((session (etaf-md-env-session env)))
    (list :session session
          :theme (etaf-md-env-theme env)
          :palette (etaf-md-env-palette env)
          :width (etaf-md-env-width env)
          :dir (plist-get session :dir)
          :open-url (lambda (url) (etaf-md-follow-link env url))
          :open-media (when session
                        (lambda (kind path) (etaf-md--open-media session kind path)))
          :open-lightbox (when session
                           (lambda (path &optional caption kind loop-p start-position)
                             (etaf-md--open-lightbox
                              session path caption kind loop-p start-position)))
          :open-file #'etaf-md--open-file)))

(defun etaf-md-block-state (env key &optional default)
  "Return KEY's state for ENV's block, or DEFAULT.
Reads only this block's dedicated reactive ref, so toggling another container
never wakes this one."
  (let* ((session (etaf-md-env-session env))
         (identity (etaf-md--block-identity env))
         (ref (etaf-md--block-state-ref session identity))
         (alist (and (etaf-ref-p ref) (etaf-value ref)))
         (cell (and alist (assoc (cons identity key) alist))))
    (if cell (cdr cell) default)))

(defun etaf-md-set-block-state (env key value)
  "Store VALUE under KEY for ENV's block and repaint only that block."
  (let* ((session (etaf-md-env-session env))
         (identity (etaf-md--block-identity env))
         (ref (etaf-md--block-state-ref session identity)))
    (when (etaf-ref-p ref)
      (let* ((alist (copy-alist (etaf-value ref)))
             (full-key (cons identity key))
             (cell (assoc full-key alist)))
        (if cell
            (setcdr cell value)
          (push (cons full-key value) alist))
        (etaf-set-value ref alist))))
  value)

(defun etaf-md-available-width (env)
  "Return the columns ENV's block may occupy.
Resolves lazily from ENV's session when no narrower inner width was explicitly
set, applying any deferred container inset only when a descendant asks."
  (let ((base (or (etaf-md-env-width env)
                  (when-let* ((session (etaf-md-env-session env)))
                    (car (etaf-md--page-widths
                          session (etaf-md--read session :width))))
                  92))
        (adjust (etaf-md-env-width-adjust env)))
    (if adjust (max 1 (funcall adjust base)) base)))

(defun etaf-md--stamp-node-attr (env key text &optional child)
  "Stamp TEXT with `:source-span' for attribute KEY from ENV's block `:attr-spans'."
  (let* ((target (or child (etaf-md-env-node env)))
         (blk (and (etaf-md-node-p target) (etaf-md-node-block target)))
         (spans (and (listp blk) (plist-get blk :attr-spans)))
         (span (and spans (cdr (assq key spans)))))
    (if span (etaf-doc-span-propertize text span) text)))

(defun etaf-md--env-for-node (env node &optional width)
  "Return a copy of ENV focused on NODE, optionally narrowed to WIDTH."
  (let ((base (if width (etaf-md--env-with-width env width) env)))
    (etaf-md-env-create
     :session (etaf-md-env-session base)
     :node node
     :width (etaf-md-env-width base)
     :width-adjust (etaf-md-env-width-adjust base)
     :state (etaf-md-env-state base)
     :palette (etaf-md-env-palette base)
     :theme (etaf-md-env-theme base)
     :block (if (etaf-md-node-p node) (etaf-md-node-block node)
              (etaf-md-env-block base))
     :slot (etaf-md-env-slot base)
     :root-begin (etaf-md-env-root-begin base))))

(defun etaf-md--doc-ctx (env)
  "Build an `etaf-doc-ctx' adapter wrapping `etaf-md-env' ENV."
  (let ((session (etaf-md-env-session env)))
    (etaf-doc-ctx-make
     :palette (etaf-md-env-palette env)
     :hover-p (etaf-md--hover-p env)
     :node (etaf-md-env-node env)
     :type (etaf-md-type env)
     :identity (etaf-md--block-identity env)
     :attr-fn (lambda (key &optional child) (etaf-md-attr env key child))
     :children-fn (lambda (&optional child) (etaf-md-children env child))
     :content-fn (lambda (_ctx) (etaf-md-content env))
     :render-fn (lambda (_ctx nodes) (etaf-md-render env nodes))
     :child-view-fn (lambda (_ctx child) (etaf-md--child-view env child))
     :paint-node-fn (lambda (_ctx node) (etaf-md--paint node env))
     :narrow-fn (lambda (_ctx adjust-or-width)
                  (etaf-md--doc-ctx
                   (if (functionp adjust-or-width)
                       (etaf-md--env-narrow-lazy env adjust-or-width)
                     (etaf-md--env-with-width env adjust-or-width))))
     :for-node-fn (lambda (_ctx child &optional width)
                    (etaf-md--doc-ctx (etaf-md--env-for-node env child width)))
     :available-width-fn (lambda (_ctx) (etaf-md-available-width env))
     :state-get-fn (lambda (key &optional default)
                     (etaf-md-block-state env key default))
     :state-set-fn (lambda (key value) (etaf-md-set-block-state env key value))
     :follow-link-fn (lambda (target) (etaf-md-follow-link env target))
     :hairline-fn (lambda (_ctx) (etaf-md--hairline env))
     :surface-fn (lambda (_ctx word) (etaf-md-surface env word))
     :accent-fn (lambda (_ctx word &optional soft)
                  (if soft
                      (let ((pal (etaf-md-env-palette env)))
                        (etaf-md--palette-value
                         pal (pcase word
                               ('primary :accent-soft) ('info :accent-soft)
                               ('success :ok-soft) ('warning :warn-soft)
                               ('danger :danger-soft) ('important :important-soft)
                               (_ :quote-bg))))
                    (etaf-md-accent env word)))
     :stamp-attr-fn (lambda (_ctx key text &optional child)
                      (etaf-md--stamp-node-attr env key text child))
     :code-view-fn (lambda (_ctx text lang &optional start-line)
                     (let ((blk (list :type 'code-block
                                      :lang (or lang "text")
                                      :header nil :frame nil
                                      :text (or text ""))))
                       (when (and (integerp start-line) (> start-line 0))
                         (setq blk (plist-put blk :info
                                              (format "%s :line-numbers=%d"
                                                      (or lang "text") start-line))))
                       (etaf-doc-markdown-view-block blk (etaf-md--markdown-env env))))
     :open-file-fn (lambda (abs-path &optional line)
                     (when etaf-md--jump-file-fn
                       (funcall etaf-md--jump-file-fn session abs-path line)))
     :open-symbol-fn (lambda (name)
                       (when etaf-md--open-symbol-fn
                         (funcall etaf-md--open-symbol-fn session name)))
     :run-command-fn (lambda (cmd &optional cwd)
                       (when etaf-md--run-command-fn
                         (funcall etaf-md--run-command-fn session env cmd cwd))))))

(provide 'etaf-md-env)
;;; etaf-md-env.el ends here
