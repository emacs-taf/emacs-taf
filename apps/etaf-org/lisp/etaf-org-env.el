;;; etaf-org-env.el --- Rendering environment and 12 node primitives -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Every node paint function receives one argument, ENV — the context of the
;; block being painted.  Through the twelve public `env' primitives it reads
;; resolved attributes (`etaf-org-attr'), inspects node type and children,
;; converts semantic `surface' and `accent' words to theme colors, paints
;; children (`etaf-org-content' / `etaf-org-render'), delegates to the previous
;; paint (`etaf-org-default-view'), follows links, reads/writes per-block
;; reactive state, and queries available column width.
;;
;; All interactive leaf controls go through `etaf-org--leaf-button', enforcing
;; strict leaf-only pointer hover discipline (selected or disabled leaves
;; suppress `:hover-style', and multi-styled containers never attach hover).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-node)
(require 'etaf-org-theme)

(declare-function etaf-org--open-target "etaf-org-model" (session target))
(declare-function etaf-org--env "etaf-org-model" (session))
(declare-function etaf-org--block-view "etaf-org-views" (block env))
(declare-function etaf-org--propagate-target "etaf-org-model" (session target-id key value))
(declare-function etaf-org--code-block-view "etaf-org-views" (block env &optional label opts))
(declare-function etaf-org--code-runs "etaf-org-views" (language text env))
(declare-function etaf-org--code-lines "etaf-org-views" (text runs))
(declare-function etaf-org--act "etaf-org-views" (env key &rest args))
(declare-function etaf-org-assets-run-command "etaf-org-assets" (env cmd &optional cwd))
(defvar etaf-org-allow-actions)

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
  (or (cdr (assq key palette)) (plist-get palette key)))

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

(defun etaf-org--paint (node env)
  "Paint NODE in ENV using its registered definition, or degrade cleanly."
  (cond
   ((null node) nil)
   ((etaf-org-node-p node)
    (let* ((type (etaf-org-node-type node))
           (def (etaf-org-node-definition type))
           (problems (when (and def (plist-get def :view))
                       (etaf-org--validate-node node))))
      (cond
       (problems
        (etaf-org--failure-view env (or (etaf-org-node-source node) "") problems))
       ((and def (plist-get def :view))
        (let ((inner (etaf-org--env-for-node env node)))
          (condition-case err
              (funcall (plist-get def :view) inner)
            (error
             (etaf-org--failure-view
              env
              (or (etaf-org-node-source node) "")
              (format "%s 渲染失败：%s" type (error-message-string err)))))))
       ((etaf-org-node-block node)
        (etaf-org--block-view (etaf-org-node-block node)
                              (or (etaf-org-env-legacy-env env)
                                  (and (etaf-org-env-session env)
                                       (etaf-org--env (etaf-org-env-session env))))))
       (t
        (etaf-org--failure-view
         env
         (or (etaf-org-node-source node)
             (format "#+begin_%s" (or type "?")))
         (format "line %d: 没有 %s 的定义"
                 (or (etaf-org-node-line node) 1) type))))))
   ;; Plain parsed block plist inside a container body.
   ((and (listp node) (keywordp (car node)))
    (etaf-org--block-view node
                          (or (etaf-org-env-legacy-env env)
                              (and (etaf-org-env-session env)
                                   (etaf-org--env (etaf-org-env-session env))))))
   (t nil)))

;;; ---------------------------------------------------------------------------
;;; The twelve public env functions
;;; ---------------------------------------------------------------------------

(defun etaf-org-attr (env key &optional node)
  "Return KEY's resolved value on NODE, or on ENV's own node.
Style rules beat the document, the document beats the declaration's default,
and derived attributes come exclusively from parse/derive."
  (let* ((target (or node (etaf-org-env-node env)))
         (val (if (etaf-org-node-p target)
                  (etaf-org--resolve-attr target key)
                (plist-get (plist-get target :attrs) (etaf-org--attr-key key)))))
    ;; Resolve color tokens to actual palette colors when attribute type is `color'.
    (if (and (etaf-org-node-p target) (stringp val))
        (let* ((def (etaf-org-node-definition (etaf-org-node-type target)))
               (decl (etaf-org--declaration (plist-get def :attrs) key)))
          (if (and decl (eq (plist-get decl :type) 'color)
                   (not (string-prefix-p "#" val)))
              (etaf-org--resolve-color-token env val)
            val))
      val)))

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

(defun etaf-org-type (env)
  "Return the node type symbol of ENV's node."
  (when-let* ((node (etaf-org-env-node env)))
    (if (etaf-org-node-p node)
        (etaf-org-node-type node)
      (plist-get node :type))))

(defun etaf-org-children (env &optional node)
  "Return NODE's children, or ENV's node's children, in document order."
  (let ((target (or node (etaf-org-env-node env))))
    (cond
     ((etaf-org-node-p target) (etaf-org-node-children target))
     ((listp target) (or (plist-get target :children) (plist-get target :blocks)))
     (t nil))))

(defun etaf-org-render (env nodes)
  "Paint NODES as a vertical column View in ENV."
  (let* ((items (if (and (listp nodes)
                         (not (etaf-org-node-p nodes))
                         (not (keywordp (car nodes))))
                    nodes
                  (list nodes)))
         (idx 0)
         (views
          (delq nil
                (mapcar (lambda (n)
                          (let* ((etaf-org--render-child-index idx)
                                 (child-env (etaf-org--env-with-scope
                                             env (cons idx (etaf-org-env-state-scope env)))))
                            (cl-incf idx)
                            (etaf-org--paint n child-env)))
                        items))))
    (when views
      (if (= (length views) 1)
          (car views)
        (etaf-node 'column
                   (list :width 'stretch :item-gap '(lh 1))
                   views)))))

(defun etaf-org-content (env)
  "Paint all children of ENV's node as one View."
  (etaf-org-render env (etaf-org-children env)))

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

(defun etaf-org-default-view (env)
  "Paint ENV's node with its previous (shipped) view function."
  (let* ((node (etaf-org-env-node env))
         (type (and (etaf-org-node-p node) (etaf-org-node-type node)))
         (def (and type (etaf-org-node-definition type)))
         (prev (or (plist-get def :default-view)
                   (plist-get (plist-get def :shipped) :view))))
    (when (functionp prev)
      (funcall prev env))))

(defun etaf-org-follow-link (env target)
  "Open link TARGET through ENV's session; return non-nil when handled."
  (when (and (stringp target) (not (string-blank-p target)))
    (if-let* ((session (etaf-org-env-session env)))
        (progn (etaf-org--open-target session target) t)
      nil)))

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
                (session (etaf-org-env-session env))
                ((fboundp 'etaf-org--propagate-target)))
      (when (eq key :selected)
        (etaf-org--propagate-target session target :selected value)))
    value))

(defun etaf-org-available-width (env)
  "Return the available column count for ENV's block."
  (max 8 (or (etaf-org-env-width env)
             (and (etaf-org-env-legacy-env env)
                  (plist-get (etaf-org-env-legacy-env env) :width))
             88)))

(defun etaf-org--doc-ctx-open-file (env abs-path &optional line)
  "Open ABS-PATH at optional LINE via ENV's legacy code-link hook or Emacs."
  (let ((leg (etaf-org-env-legacy-env env)))
    (if (and leg (plist-get (plist-get leg :actions) :open-code-link))
        (etaf-org--act leg :open-code-link abs-path (or line 1))
      (find-file-other-window abs-path)
      (when (and (integerp line) (> line 0))
        (goto-char (point-min))
        (forward-line (1- line))))))

(defun etaf-org--doc-ctx (env &optional extra)
  "Build an `etaf-doc-ctx' adapter wrapping `etaf-org-env' ENV.
Optional plist EXTRA overrides or extends keyword arguments."
  (let* ((slot (etaf-org-env-slot env))
         (scope (etaf-org-env-state-scope env))
         (base-id (or (and (listp slot) (plist-get slot :key))
                      (sxhash (etaf-org-env-node env))))
         (ident (if scope (format "%s-%x" base-id (sxhash scope)) base-id)))
    (apply
     #'etaf-doc-ctx-make
     (append
      extra
      (list
       :palette (etaf-org-env-palette env)
       :hover-p (etaf-org--hover-p env)
       :node (etaf-org-env-node env)
       :type (etaf-org-type env)
       :identity ident
       :attr-fn (lambda (key &optional child) (etaf-org-attr env key child))
       :children-fn (lambda (&optional child) (etaf-org-children env child))
       :content-fn (lambda (_ctx) (etaf-org-content env))
       :render-fn (lambda (_ctx nodes) (etaf-org-render env nodes))
       :child-view-fn (lambda (_ctx child) (etaf-org--paint child env))
       :paint-node-fn (lambda (_ctx node) (etaf-org--paint node env))
       :narrow-fn (lambda (_ctx adjust-or-width)
                    (let ((w (if (functionp adjust-or-width)
                                 (funcall adjust-or-width (etaf-org-available-width env))
                               adjust-or-width)))
                      (etaf-org--doc-ctx (etaf-org--env-with-width env w) extra)))
       :for-node-fn (lambda (_ctx child &optional width)
                      (etaf-org--doc-ctx (etaf-org--env-for-node env child width) extra))
       :available-width-fn (lambda (_ctx) (etaf-org-available-width env))
       :state-get-fn (lambda (key &optional default)
                       (etaf-org-block-state env key default))
       :state-set-fn (lambda (key value) (etaf-org-set-block-state env key value))
       :follow-link-fn (lambda (target) (etaf-org-follow-link env target))
       :hairline-fn (lambda (_ctx) (etaf-org--hairline env))
       :surface-fn (lambda (_ctx word) (etaf-org-surface env word))
       :accent-fn (lambda (_ctx word &optional soft) (etaf-org-accent env word soft))
       :code-view-fn (lambda (_ctx text lang &optional start-line)
                       (let ((blk (list :type 'src-block
                                        :lang (or lang "text")
                                        :text (or text ""))))
                         (when (and (integerp start-line) (> start-line 0))
                           (setq blk (plist-put blk :switches (format "-n %d" start-line))))
                         (etaf-org--code-block-view
                          blk (etaf-org-env-legacy-env env) nil
                          (list :frame nil :header nil :env env))))
       :code-runs-fn (lambda (_ctx lines lang)
                       (when (and lines (stringp lang) (not (string-empty-p lang))
                                  (not (equal (downcase lang) "text")))
                         (let* ((leg (etaf-org-env-legacy-env env))
                                (joined (string-join lines "\n"))
                                (runs (and leg (etaf-org--code-runs lang joined leg))))
                           (when runs (vconcat (etaf-org--code-lines joined runs))))))
       :open-file-fn (lambda (abs-path &optional line)
                       (etaf-org--doc-ctx-open-file env abs-path line))
       :open-symbol-fn (lambda (name)
                         (when-let* ((sym (intern-soft name)))
                           (describe-symbol sym)))
       :run-command-fn (lambda (cmd cwd)
                         (etaf-org-assets-run-command env cmd cwd)))))))

(provide 'etaf-org-env)
;;; etaf-org-env.el ends here
