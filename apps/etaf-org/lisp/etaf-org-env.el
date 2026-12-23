;;; etaf-org-env.el --- Rendering environment and node paint primitives -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Node painting dispatch and the public `etaf-org-*' environment primitives
;; (`etaf-org-type', `etaf-org-children', `etaf-org-render', `etaf-org-content',
;; `etaf-org-surface', `etaf-org-accent', `etaf-org-default-view',
;; `etaf-org-follow-link', and `etaf-org--doc-ctx').  Core `etaf-org-env' struct
;; and lower-layer helpers live in `etaf-org-state'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-node)
(require 'etaf-org-theme)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-model)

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
        (when (functionp etaf-org--block-view-fn)
          (funcall etaf-org--block-view-fn
                   (etaf-org-node-block node)
                   (or (etaf-org-env-legacy-env env)
                       (and (etaf-org-env-session env)
                            (etaf-org--env (etaf-org-env-session env)))))))
       (t
        (etaf-org--failure-view
         env
         (or (etaf-org-node-source node)
             (format "#+begin_%s" (or type "?")))
         (format "line %d: 没有 %s 的定义"
                 (or (etaf-org-node-line node) 1) type))))))
   ;; Plain parsed block plist inside a container body.
   ((and (listp node) (keywordp (car node)))
    (when (functionp etaf-org--block-view-fn)
      (funcall etaf-org--block-view-fn
               node
               (or (etaf-org-env-legacy-env env)
                   (and (etaf-org-env-session env)
                        (etaf-org--env (etaf-org-env-session env)))))))
   (t nil)))

;;; ---------------------------------------------------------------------------
;;; Public env primitives (complementing `etaf-org-attr' / state in state.el)
;;; ---------------------------------------------------------------------------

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

(defun etaf-org--doc-ctx-open-file (env abs-path &optional line)
  "Open ABS-PATH at optional LINE via ENV's legacy code-link hook or Emacs."
  (let ((leg (etaf-org-env-legacy-env env)))
    (if (and leg (plist-get (plist-get leg :actions) :open-code-link)
             (functionp etaf-org--act-fn))
        (funcall etaf-org--act-fn leg :open-code-link abs-path (or line 1))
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
                         (when (functionp etaf-org--code-block-view-fn)
                           (funcall etaf-org--code-block-view-fn
                                    blk (etaf-org-env-legacy-env env) nil
                                    (list :frame nil :header nil :env env)))))
       :code-runs-fn (lambda (_ctx lines lang)
                       (when (and lines (stringp lang) (not (string-empty-p lang))
                                  (not (equal (downcase lang) "text"))
                                  (functionp etaf-org--code-runs-fn)
                                  (functionp etaf-org--code-lines-fn))
                         (let* ((leg (etaf-org-env-legacy-env env))
                                (joined (string-join lines "\n"))
                                (runs (and leg (funcall etaf-org--code-runs-fn lang joined leg))))
                           (when runs (vconcat (funcall etaf-org--code-lines-fn joined runs))))))
       :open-file-fn (lambda (abs-path &optional line)
                       (etaf-org--doc-ctx-open-file env abs-path line))
       :open-symbol-fn (lambda (name)
                         (when-let* ((sym (intern-soft name)))
                           (describe-symbol sym)))
       :run-command-fn (lambda (cmd cwd)
                         (etaf-org-assets-run-command env cmd cwd)))))))

(provide 'etaf-org-env)
;;; etaf-org-env.el ends here
