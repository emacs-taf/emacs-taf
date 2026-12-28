;;; etaf-doc-registry.el --- Unified document node registry & attribute cascade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Parameterized document node schema registry, CSS/Lisp selector matching
;; (`tag', `.class', `#id', `[attr=val]', plist and alist selectors),
;; style-rule attribute cascade, view override management, node validation, and
;; human-readable registry introspection shared by `etaf-md' and `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc-protocol)

(cl-defstruct (etaf-doc-registry
               (:constructor etaf-doc-registry--make)
               (:copier nil))
  "Parameterized node schema and style-rule registry for document apps."
  definitions
  style-entries
  (rev 0)
  (label "etaf-doc")
  (contract 1)
  (error-symbol 'error)
  (diagnostic-style 'en)
  (allow-nil-default t)
  (strict-rules nil)
  (syntax-prefix ":::")
  (describe-style 'doc)
  node-type-fn
  node-attrs-fn
  node-derived-fn
  node-children-fn
  node-line-fn
  node-errors-fn)

(defun etaf-doc-registry-create (&rest options)
  "Create a fresh `etaf-doc-registry' configured by keyword OPTIONS.
OPTIONS supports `:name', `:contract', `:error-symbol', `:diagnostic-style'
\(`en' or `zh'), `:allow-nil-default', `:strict-rules', `:syntax-prefix',
`:describe-style' (`doc', `md' or `org'), and custom node accessors
`:node-type-fn', `:node-attrs-fn', `:node-derived-fn', `:node-children-fn',
`:node-line-fn' and `:node-errors-fn'."
  (etaf-doc-registry--make
   :definitions (make-hash-table :test #'eq)
   :style-entries nil
   :rev 0
   :label (or (plist-get options :name) "etaf-doc")
   :contract (or (plist-get options :contract) 1)
   :error-symbol (or (plist-get options :error-symbol) 'error)
   :diagnostic-style (or (plist-get options :diagnostic-style) 'en)
   :allow-nil-default (if (plist-member options :allow-nil-default)
                          (plist-get options :allow-nil-default)
                        t)
   :strict-rules (plist-get options :strict-rules)
   :syntax-prefix (or (plist-get options :syntax-prefix) ":::")
   :describe-style (or (plist-get options :describe-style) 'doc)
   :node-type-fn (plist-get options :node-type-fn)
   :node-attrs-fn (plist-get options :node-attrs-fn)
   :node-derived-fn (plist-get options :node-derived-fn)
   :node-children-fn (plist-get options :node-children-fn)
   :node-line-fn (plist-get options :node-line-fn)
   :node-errors-fn (plist-get options :node-errors-fn)))

(defun etaf-doc-registry--signal (registry fmt &rest args)
  "Signal REGISTRY's configured error symbol with formatted message FMT."
  (signal (etaf-doc-registry-error-symbol registry)
          (list (apply #'format fmt args))))

(defun etaf-doc-registry-revision (registry)
  "Return the monotonic integer revision counter of REGISTRY."
  (etaf-doc-registry-rev registry))

(defun etaf-doc-registry-styles (registry)
  "Return ordered `(SELECTOR (KEY VAL) ...)' style rules of REGISTRY."
  (mapcar (lambda (entry) (cons (nth 0 entry) (nth 2 entry)))
          (etaf-doc-registry-style-entries registry)))

;;; ---------------------------------------------------------------------------
;;; Node field readers (supports plist nodes and custom app structs)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-registry--node-type (registry node)
  "Return node type symbol of NODE in REGISTRY."
  (cond
   ((etaf-doc-registry-node-type-fn registry)
    (funcall (etaf-doc-registry-node-type-fn registry) node))
   ((and (consp node) (keywordp (car node))) (plist-get node :type))
   (t nil)))

(defun etaf-doc-registry--node-attrs (registry node)
  "Return document attributes plist of NODE in REGISTRY."
  (cond
   ((etaf-doc-registry-node-attrs-fn registry)
    (funcall (etaf-doc-registry-node-attrs-fn registry) node))
   ((and (consp node) (keywordp (car node))) (plist-get node :attrs))
   (t nil)))

(defun etaf-doc-registry--node-derived (registry node)
  "Return derived attributes plist of NODE in REGISTRY."
  (cond
   ((etaf-doc-registry-node-derived-fn registry)
    (funcall (etaf-doc-registry-node-derived-fn registry) node))
   ((and (consp node) (keywordp (car node))) (plist-get node :derived))
   (t nil)))

(defun etaf-doc-registry--node-has-separate-derived-p (registry node)
  "Return non-nil when NODE stores `:derived' separately from `:attrs'."
  (or (and (etaf-doc-registry-node-derived-fn registry) t)
      (and (consp node) (keywordp (car node)) (plist-member node :derived) t)))

(defun etaf-doc-registry--node-line (registry node)
  "Return 1-based line number of NODE in REGISTRY, or nil."
  (cond
   ((etaf-doc-registry-node-line-fn registry)
    (funcall (etaf-doc-registry-node-line-fn registry) node))
   ((and (consp node) (keywordp (car node))) (plist-get node :line))
   (t nil)))

(defun etaf-doc-registry--node-errors (registry node)
  "Return pre-attached parser error list on NODE in REGISTRY."
  (cond
   ((etaf-doc-registry-node-errors-fn registry)
    (funcall (etaf-doc-registry-node-errors-fn registry) node))
   ((and (consp node) (keywordp (car node))) (plist-get node :errors))
   (t nil)))

;;; ---------------------------------------------------------------------------
;;; Registration, lookup & view overrides
;;; ---------------------------------------------------------------------------

(defun etaf-doc-registry-define (registry type &rest args)
  "Register or update node TYPE in REGISTRY using keyword ARGS.
Supports `:shipped', `:extends', `:replace', `:name', `:summary', `:attrs',
`:derived', `:accepts', `:child-syntax', `:contract' and `:view'."
  (let* ((shipped-p (plist-get args :shipped))
         (clean-args (if (plist-member args :shipped)
                         (let ((out nil) (tail args))
                           (while tail
                             (let ((k (pop tail)) (v (pop tail)))
                               (unless (eq k :shipped)
                                 (push k out) (push v out))))
                           (nreverse out))
                       args))
         (def (etaf-doc-protocol-define-node
               (etaf-doc-registry-definitions registry)
               type clean-args
               (etaf-doc-registry-contract registry)
               (etaf-doc-registry-error-symbol registry)
               shipped-p
               (etaf-doc-registry-allow-nil-default registry))))
    (cl-incf (etaf-doc-registry-rev registry))
    def))

(defun etaf-doc-registry-undefine (registry type)
  "Restore shipped TYPE or remove user TYPE and its style rules from REGISTRY."
  (let* ((defs (etaf-doc-registry-definitions registry))
         (old (gethash type defs)))
    (when old
      (if-let* ((shipped (plist-get old :shipped)))
          (let ((restored (copy-tree shipped)))
            (setq restored (plist-put restored :shipped (copy-tree shipped)))
            (puthash type restored defs))
        (remhash type defs))
      (setf (etaf-doc-registry-style-entries registry)
            (cl-remove-if
             (lambda (entry)
               (eq (plist-get (nth 1 entry) :tag) type))
             (etaf-doc-registry-style-entries registry)))
      (cl-incf (etaf-doc-registry-rev registry))))
  t)

(defun etaf-doc-registry-find-by-name (registry name)
  "Return `(TYPE . DEFINITION)' in REGISTRY matching document NAME, or nil."
  (when (and (stringp name) (not (string-empty-p name)))
    (let ((target (downcase name))
          (found nil))
      (maphash (lambda (type def)
                 (when (and (not found)
                            (stringp (plist-get def :name))
                            (equal (downcase (plist-get def :name)) target))
                   (setq found (cons type def))))
               (etaf-doc-registry-definitions registry))
      found)))

(defun etaf-doc-registry-get (registry type-or-name)
  "Return definition plist for symbol or string TYPE-OR-NAME in REGISTRY."
  (let ((defs (etaf-doc-registry-definitions registry)))
    (cond
     ((symbolp type-or-name) (gethash type-or-name defs))
     ((stringp type-or-name)
      (or (when-let* ((sym (intern-soft (downcase type-or-name))))
            (gethash sym defs))
          (cdr (etaf-doc-registry-find-by-name registry type-or-name))))
     (t nil))))

(defun etaf-doc-registry-list (registry)
  "Return sorted list of registered node type symbols in REGISTRY."
  (let ((keys nil))
    (maphash (lambda (k _v) (push k keys))
             (etaf-doc-registry-definitions registry))
    (sort keys (lambda (a b) (string< (symbol-name a) (symbol-name b))))))

(defun etaf-doc-registry-derived-attributes (registry type)
  "Return TYPE's derived attribute names (non-keyword symbols) in REGISTRY."
  (mapcar (lambda (entry)
            (let ((k (car entry)))
              (if (keywordp k) (intern (substring (symbol-name k) 1)) k)))
          (plist-get (etaf-doc-registry-get registry type) :derived)))

(defun etaf-doc-registry-set-view (registry type function &rest args)
  "Set or restore paint FUNCTION on node TYPE in REGISTRY.
ARGS accepts `:style-keys' and `:replace'.  Passing nil FUNCTION restores
`:default-view' or the shipped view."
  (let* ((defs (etaf-doc-registry-definitions registry))
         (def (gethash type defs)))
    (unless def
      (etaf-doc-registry--signal registry "No definition for %s" type))
    (if (null function)
        (cond
         ((plist-get def :default-view)
          (setq def (plist-put (copy-sequence def)
                               :view (plist-get def :default-view)))
          (setq def (plist-put def :default-view nil))
          (puthash type def defs))
         ((plist-get def :shipped)
          (let ((restored (copy-tree (plist-get def :shipped))))
            (setq def (plist-put restored :shipped
                                 (copy-tree (plist-get def :shipped))))
            (puthash type def defs)))
         (t
          (setq def (plist-put (copy-sequence def) :view nil))
          (puthash type def defs)))
      (let ((copy (copy-sequence def))
            (keys (plist-get args :style-keys)))
        (when keys
          (let ((norm (etaf-doc-protocol--declarations keys)))
            (etaf-doc-protocol-check-declarations
             type norm nil
             (etaf-doc-registry-error-symbol registry)
             (etaf-doc-registry-allow-nil-default registry))
            (dolist (entry norm)
              (when (etaf-doc-protocol--declaration (plist-get copy :attrs)
                                                    (car entry))
                (etaf-doc-registry--signal
                 registry "%s.%s is already declared" type (car entry)))
              (setq copy (plist-put copy :attrs
                                    (append (plist-get copy :attrs)
                                            (list entry)))))))
        (unless (or (plist-get args :replace)
                    (plist-get copy :default-view))
          (setq copy (plist-put copy :default-view (plist-get copy :view))))
        (setq copy (plist-put copy :view function))
        (puthash type copy defs)
        (setq def copy)))
    (cl-incf (etaf-doc-registry-rev registry))
    def))

;;; ---------------------------------------------------------------------------
;;; Selector parsing (`tag', `.class', `#id', `[attr=val]', plist & alist)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-registry--parse-css-selector (registry text)
  "Parse CSS-style selector string TEXT into canonical selector plist."
  (let ((s (string-trim text))
        (pos 0)
        (tag '*)
        (classes nil)
        (id nil)
        (attrs nil))
    (when (string-empty-p s)
      (etaf-doc-registry--signal registry "Empty style selector"))
    (when (string-match "\\`\\([A-Za-z*][A-Za-z0-9_-]*\\)" s)
      (let ((m (match-string 1 s)))
        (setq pos (match-end 0)
              tag (intern m))))
    (while (< pos (length s))
      (cond
       ((eq (aref s pos) ?.)
        (if (and (string-match "\\.\\([A-Za-z0-9_-]+\\)" s pos)
                 (= (match-beginning 0) pos))
            (let ((cls (match-string 1 s)))
              (setq pos (match-end 0))
              (push cls classes))
          (etaf-doc-registry--signal registry "Bad class selector in %S" text)))
       ((eq (aref s pos) ?#)
        (if (and (string-match "#\\([A-Za-z0-9_-]+\\)" s pos)
                 (= (match-beginning 0) pos))
            (let ((found-id (match-string 1 s)))
              (setq pos (match-end 0) id found-id))
          (etaf-doc-registry--signal registry "Bad id selector in %S" text)))
       ((eq (aref s pos) ?\[)
        (if (and (string-match
                  "\\[\\([A-Za-z0-9_:-]+\\)=\\(?:\"\\([^\"]*\\)\"\\|'\\([^']*\\)'\\|\\([^]]*\\)\\)\\]"
                  s pos)
                 (= (match-beginning 0) pos))
            (let ((k (match-string 1 s))
                  (v (or (match-string 2 s)
                         (match-string 3 s)
                         (match-string 4 s))))
              (setq pos (match-end 0))
              (push (cons (etaf-doc-protocol--attr-key k) v) attrs))
          (etaf-doc-registry--signal
           registry "Bad attribute selector in %S" text)))
       (t
        (etaf-doc-registry--signal registry "Invalid selector syntax: %S" text))))
    (list :tag tag
          :classes (nreverse classes)
          :id id
          :attrs (nreverse attrs))))

(defun etaf-doc-registry--parse-selector (registry selector)
  "Normalize SELECTOR (symbol, string, plist-list, or alist-list) for REGISTRY."
  (cond
   ((and (symbolp selector) selector (not (keywordp selector)))
    (list :tag selector :classes nil :id nil :attrs nil))
   ((stringp selector)
    (etaf-doc-registry--parse-css-selector registry selector))
   ((and (consp selector) (symbolp (car selector)) (car selector))
    (let ((tag (car selector))
          (rest (cdr selector))
          (attrs nil))
      (cond
       ((null rest) nil)
       ((consp (car rest))
        (dolist (pair rest)
          (unless (and (consp pair) (symbolp (car pair)))
            (etaf-doc-registry--signal
             registry "Invalid selector predicate %S in %S" pair selector))
          (push (cons (etaf-doc-protocol--attr-key (car pair)) (cdr pair))
                attrs)))
       (t
        (unless (cl-evenp (length rest))
          (etaf-doc-registry--signal
           registry "Selector %S must have key/value pairs" selector))
        (while rest
          (let ((k (pop rest))
                (v (pop rest)))
            (unless (symbolp k)
              (etaf-doc-registry--signal
               registry "Invalid selector key %S in %S" k selector))
            (push (cons (etaf-doc-protocol--attr-key k) v) attrs)))))
      (list :tag tag :classes nil :id nil :attrs (nreverse attrs))))
   (t
    (etaf-doc-registry--signal
     registry "Selector must be a tag, CSS string, or (TYPE ...) list: %S"
     selector))))

(defun etaf-doc-registry--normalize-rules (registry rules)
  "Normalize style RULES into `((:key VAL) ...)' pairs for REGISTRY."
  (cond
   ((null rules) nil)
   ((and (consp rules) (keywordp (car rules)))
    (unless (cl-evenp (length rules))
      (etaf-doc-registry--signal
       registry "Plist style rules must have even length: %S" rules))
    (cl-loop for (k v) on rules by #'cddr
             collect (list (etaf-doc-protocol--attr-key k) v)))
   ((consp rules)
    (mapcar
     (lambda (pair)
       (cond
        ((and (consp pair) (symbolp (car pair))
              (consp (cdr pair)) (null (cddr pair)))
         (list (etaf-doc-protocol--attr-key (car pair)) (cadr pair)))
        ((and (consp pair) (symbolp (car pair)) (not (consp (cdr pair))))
         (list (etaf-doc-protocol--attr-key (car pair)) (cdr pair)))
        (t
         (etaf-doc-registry--signal
          registry "Rules must be (KEY VALUE) pairs: %S" rules))))
     rules))
   (t
    (etaf-doc-registry--signal
     registry "Rules must be a list of (KEY VALUE) pairs: %S" rules))))

(defun etaf-doc-registry--strict-check-rule-set (registry spec norm-rules)
  "Eagerly validate SPEC and NORM-RULES when REGISTRY has `:strict-rules'."
  (let* ((tag (plist-get spec :tag))
         (def (and (not (eq tag '*)) (etaf-doc-registry-get registry tag)))
         (style (etaf-doc-registry-diagnostic-style registry)))
    (when (and (not (eq tag '*)) (null def))
      (etaf-doc-registry--signal registry "Unknown node type in selector: %S" tag))
    (when def
      (let ((attrs (plist-get def :attrs))
            (derived (plist-get def :derived)))
        (dolist (pair (plist-get spec :attrs))
          (let ((k (car pair)))
            (unless (or (memq k '(:id :class))
                        (etaf-doc-protocol--declaration attrs k)
                        (etaf-doc-protocol--declaration derived k))
              (etaf-doc-registry--signal
               registry "Selector references undeclared attribute %s on %s"
               k tag))))
        (dolist (rule norm-rules)
          (let ((k (car rule))
                (v (cadr rule)))
            (when (etaf-doc-protocol--declaration derived k)
              (etaf-doc-registry--signal
               registry "%s.%s is derived and cannot be set by style rules"
               tag k))
            (let ((decl (etaf-doc-protocol--declaration attrs k)))
              (unless decl
                (etaf-doc-registry--signal
                 registry "%s does not declare attribute %s" tag k))
              (unless (memq v '(nil :default))
                (when-let* ((prob (etaf-doc-protocol-validate-value
                                   k decl v 'rule style)))
                  (etaf-doc-registry--signal registry "%s" prob))))))))))

(defun etaf-doc-registry-set-attr (registry selector rules)
  "Install style RULES for SELECTOR in REGISTRY, or remove them when RULES is nil."
  (let* ((spec (etaf-doc-registry--parse-selector registry selector))
         (norm-rules (etaf-doc-registry--normalize-rules registry rules)))
    (when (etaf-doc-registry-strict-rules registry)
      (etaf-doc-registry--strict-check-rule-set registry spec norm-rules))
    (setf (etaf-doc-registry-style-entries registry)
          (cl-remove-if (lambda (entry) (equal (nth 1 entry) spec))
                        (etaf-doc-registry-style-entries registry)))
    (when norm-rules
      (setf (etaf-doc-registry-style-entries registry)
            (append (etaf-doc-registry-style-entries registry)
                    (list (list selector spec norm-rules)))))
    (cl-incf (etaf-doc-registry-rev registry))
    (etaf-doc-registry-styles registry)))

(defun etaf-doc-registry-clear-attrs (registry &optional selector)
  "Clear all style rules in REGISTRY, or only rules matching SELECTOR."
  (if (null selector)
      (setf (etaf-doc-registry-style-entries registry) nil)
    (let ((spec (etaf-doc-registry--parse-selector registry selector)))
      (setf (etaf-doc-registry-style-entries registry)
            (cl-remove-if (lambda (entry) (equal (nth 1 entry) spec))
                          (etaf-doc-registry-style-entries registry)))))
  (cl-incf (etaf-doc-registry-rev registry))
  (etaf-doc-registry-styles registry))

;;; ---------------------------------------------------------------------------
;;; Selector matching & attribute resolution cascade
;;; ---------------------------------------------------------------------------

(defun etaf-doc-registry--convert (dtype value)
  "Convert VALUE to DTYPE during attribute resolution."
  (or (etaf-doc-protocol-convert dtype value)
      (when (and (eq dtype 'string) (or (symbolp value) (numberp value)))
        (if (symbolp value) (symbol-name value) (number-to-string value)))))

(defun etaf-doc-registry--node-meta (registry node key)
  "Read `:id' or `:class' metadata KEY from NODE (top-level, derived, or attrs)."
  (let ((derived (etaf-doc-registry--node-derived registry node))
        (attrs (etaf-doc-registry--node-attrs registry node)))
    (cond
     ((and (consp node) (keywordp (car node)) (plist-member node key))
      (plist-get node key))
     ((plist-member derived key) (plist-get derived key))
     ((plist-member attrs key) (plist-get attrs key))
     (t nil))))

(defun etaf-doc-registry--node-classes (registry node)
  "Return list of class name strings on NODE."
  (let ((raw (etaf-doc-registry--node-meta registry node :class)))
    (cond
     ((stringp raw) (split-string raw "[ \t]+" t))
     ((listp raw) (mapcar (lambda (x) (format "%s" x)) raw))
     ((symbolp raw) (list (symbol-name raw)))
     (t nil))))

(defun etaf-doc-registry--selector-raw-attr (registry node def key)
  "Read pre-rule value of KEY on NODE using DEF for selector comparison."
  (let* ((derived-plist (etaf-doc-registry--node-derived registry node))
         (attrs-plist (etaf-doc-registry--node-attrs registry node))
         (derived-decl (etaf-doc-protocol--declaration
                        (plist-get def :derived) key))
         (ord-decl (etaf-doc-protocol--declaration (plist-get def :attrs) key)))
    (cond
     ((plist-member derived-plist key) (plist-get derived-plist key))
     ((and derived-decl (plist-member attrs-plist key))
      (plist-get attrs-plist key))
     ((plist-member attrs-plist key) (plist-get attrs-plist key))
     ((memq key '(:id :class)) (etaf-doc-registry--node-meta registry node key))
     (ord-decl (plist-get ord-decl :default))
     (t nil))))

(defun etaf-doc-registry--attr-pred-match-p (registry node def pair)
  "Return non-nil when `(KEY . WANT)' PAIR matches NODE under DEF."
  (let* ((key (car pair))
         (want (cdr pair))
         (decl (or (etaf-doc-protocol--declaration (plist-get def :derived) key)
                   (etaf-doc-protocol--declaration (plist-get def :attrs) key)))
         (dtype (plist-get decl :type))
         (actual (etaf-doc-registry--selector-raw-attr registry node def key)))
    (cond
     ((and actual (listp actual) (not (listp want)))
      (or (member want actual)
          (and (stringp want)
               (when-let* ((sym (intern-soft want))) (memq sym actual)))
          (member (format "%s" want) (mapcar (lambda (x) (format "%s" x)) actual))))
     ((eq dtype 'boolean)
      (and (etaf-doc-protocol--converts-p 'boolean actual)
           (etaf-doc-protocol--converts-p 'boolean want)
           (eq (etaf-doc-protocol-convert 'boolean actual)
               (etaf-doc-protocol-convert 'boolean want))))
     ((memq dtype '(surface accent align enum))
      (and (not (null actual))
           (or (symbolp actual) (stringp actual))
           (or (symbolp want) (stringp want))
           (equal (downcase (format "%s" actual))
                  (downcase (format "%s" want)))))
     (dtype
      (and (not (null actual))
           (let ((ca (etaf-doc-registry--convert dtype actual))
                 (cw (etaf-doc-registry--convert dtype want)))
             (and (not (null ca)) (not (null cw)) (equal ca cw)))))
     (t
      (or (equal actual want)
          (and actual want
               (equal (format "%s" actual) (format "%s" want))))))))

(defun etaf-doc-registry--selector-match-p (registry spec node)
  "Return non-nil when canonical selector SPEC matches NODE in REGISTRY."
  (let ((tag (plist-get spec :tag))
        (ntype (etaf-doc-registry--node-type registry node)))
    (and (or (eq tag '*) (eq tag ntype))
         (let ((want-id (plist-get spec :id)))
           (or (null want-id)
               (let ((aid (etaf-doc-registry--node-meta registry node :id)))
                 (and aid (equal (format "%s" aid) want-id)))))
         (let ((want-classes (plist-get spec :classes)))
           (or (null want-classes)
               (let ((actual-classes (etaf-doc-registry--node-classes
                                      registry node)))
                 (cl-every (lambda (c) (member c actual-classes))
                           want-classes))))
         (let ((preds (plist-get spec :attrs))
               (def (etaf-doc-registry-get registry ntype)))
           (cl-every (lambda (pair)
                       (etaf-doc-registry--attr-pred-match-p
                        registry node def pair))
                     preds)))))

(defun etaf-doc-registry--parent-child-decl (registry parent-node node key)
  "Return KEY's child declaration for NODE inside PARENT-NODE's `:accepts'."
  (when (and parent-node (not (eq parent-node node)))
    (let* ((ptype (etaf-doc-registry--node-type registry parent-node))
           (pdef (etaf-doc-registry-get registry ptype))
           (accepts (plist-get pdef :accepts))
           (entry (and accepts
                       (assq (etaf-doc-registry--node-type registry node)
                             accepts)))
           (decls (and (consp (cdr-safe entry))
                       (etaf-doc-protocol--declarations
                        (plist-get (cdr entry) :attrs)))))
      (and decls (etaf-doc-protocol--declaration decls key)))))

(defun etaf-doc-registry--shipped-default (def key)
  "Return shipped `:default' value for KEY in DEF."
  (let* ((shipped (plist-get def :shipped))
         (decl (or (etaf-doc-protocol--declaration (plist-get shipped :attrs) key)
                   (etaf-doc-protocol--declaration (plist-get def :attrs) key))))
    (plist-get decl :default)))

(defun etaf-doc-registry-resolve-attr (registry node key &optional parent-node)
  "Resolve final value of attribute KEY on NODE in REGISTRY.
Cascade order: derived -> matching style rules (last wins; `:default' restores
shipped default) -> explicit document attribute -> declaration `:default'."
  (let* ((k (etaf-doc-protocol--attr-key key))
         (type (etaf-doc-registry--node-type registry node))
         (def (etaf-doc-registry-get registry type))
         (derived-decl (etaf-doc-protocol--declaration
                        (plist-get def :derived) k))
         (derived-plist (etaf-doc-registry--node-derived registry node))
         (attrs-plist (etaf-doc-registry--node-attrs registry node)))
    (if derived-decl
        (let ((raw (if (plist-member derived-plist k)
                       (plist-get derived-plist k)
                     (plist-get attrs-plist k))))
          (when raw
            (let ((conv (etaf-doc-registry--convert
                         (plist-get derived-decl :type) raw)))
              (if (not (null conv)) conv raw))))
      (let* ((child-decl (etaf-doc-registry--parent-child-decl
                          registry parent-node node k))
             (decl (or child-decl
                       (etaf-doc-protocol--declaration (plist-get def :attrs) k)))
             (dtype (plist-get decl :type))
             (rule-hit nil)
             (rule-val nil))
        (dolist (entry (etaf-doc-registry-style-entries registry))
          (when (etaf-doc-registry--selector-match-p
                 registry (nth 1 entry) node)
            (dolist (pair (nth 2 entry))
              (when (eq (car pair) k)
                (setq rule-hit t rule-val (cadr pair))))))
        (let ((raw (cond
                    (rule-hit
                     (if (eq rule-val :default)
                         (etaf-doc-registry--shipped-default def k)
                       rule-val))
                    ((plist-member attrs-plist k)
                     (plist-get attrs-plist k))
                    (decl (plist-get decl :default))
                    (t nil))))
          (when (not (null raw))
            (if (null dtype)
                raw
              (let ((conv (etaf-doc-registry--convert dtype raw)))
                (cond ((not (null conv)) conv)
                      ((eq dtype 'boolean) nil)
                      (t raw))))))))))

(defun etaf-doc-registry-resolve-attrs (registry node &optional parent-node)
  "Resolve all declared, derived, and rule attributes on NODE as a fresh plist."
  (let* ((type (etaf-doc-registry--node-type registry node))
         (def (etaf-doc-registry-get registry type))
         (ptype (and parent-node
                     (etaf-doc-registry--node-type registry parent-node)))
         (pdef (and ptype (etaf-doc-registry-get registry ptype)))
         (accept-entry (and pdef (assq type (plist-get pdef :accepts))))
         (child-decls (and (consp (cdr-safe accept-entry))
                           (etaf-doc-protocol--declarations
                            (plist-get (cdr accept-entry) :attrs))))
         (keys nil)
         (out nil))
    (dolist (d (plist-get def :derived)) (cl-pushnew (car d) keys))
    (dolist (d child-decls) (cl-pushnew (car d) keys))
    (dolist (d (plist-get def :attrs)) (cl-pushnew (car d) keys))
    (let ((tail (etaf-doc-registry--node-attrs registry node)))
      (while tail
        (cl-pushnew (etaf-doc-protocol--attr-key (car tail)) keys)
        (setq tail (cddr tail))))
    (dolist (entry (etaf-doc-registry-style-entries registry))
      (when (etaf-doc-registry--selector-match-p registry (nth 1 entry) node)
        (dolist (pair (nth 2 entry))
          (cl-pushnew (car pair) keys))))
    (dolist (k (nreverse keys))
      (let ((val (etaf-doc-registry-resolve-attr
                  registry node k parent-node)))
        (when (or (not (null val))
                  (plist-member (etaf-doc-registry--node-attrs registry node) k))
          (setq out (plist-put out k val)))))
    out))

;;; ---------------------------------------------------------------------------
;;; Node & rule validation
;;; ---------------------------------------------------------------------------

(defun etaf-doc-registry--doc-attr-problems (registry node parent-node type def
                                                      style line)
  "Validate document attributes and required fields on NODE."
  (let* ((zh (eq style 'zh))
         (attrs-decls (plist-get def :attrs))
         (derived-decls (plist-get def :derived))
         (doc-attrs (etaf-doc-registry--node-attrs registry node))
         (sep-derived (etaf-doc-registry--node-has-separate-derived-p
                       registry node))
         (check-derived (or sep-derived (and (plist-get def :view) t)))
         (tail doc-attrs)
         (problems nil))
    (while tail
      (let* ((k (etaf-doc-protocol--attr-key (pop tail)))
             (v (pop tail))
             (kname (substring (symbol-name k) 1))
             (cdecl (etaf-doc-registry--parent-child-decl
                     registry parent-node node k))
             (decl (or cdecl (etaf-doc-protocol--declaration attrs-decls k))))
        (cond
         ((and check-derived (etaf-doc-protocol--declaration derived-decls k))
          (push (list :key k
                      :message (if zh (format "%s 是派生属性，由解析阶段填入" kname)
                                 (format "%s is derived; the parser writes it" kname))
                      :source 'document :line line)
                problems))
         ((and (null decl)
               (not (and (not check-derived)
                         (etaf-doc-protocol--declaration derived-decls k))))
          (push (list :key k
                      :message (if zh (format "%s 不收属性 %s" type kname)
                                 (format "%s is not an attribute of %s" kname type))
                      :source 'document :line line)
                problems))
         (decl
          (when-let* ((msg (etaf-doc-protocol-validate-value
                            k decl v 'document style)))
            (push (list :key k :message msg :source 'document :line line)
                  problems))))))
    (dolist (entry attrs-decls)
      (let ((k (car entry))
            (decl (cdr entry)))
        (when (and (plist-get decl :required)
                   (null (plist-get doc-attrs k))
                   (null (etaf-doc-registry-resolve-attr
                          registry node k parent-node)))
          (let ((kname (substring (symbol-name k) 1)))
            (push (list :key k
                        :message (if zh (format "%s 缺少必填属性 %s" type kname)
                                   (format "%s is required" kname))
                        :source 'document :line line)
                  problems)))))
    (nreverse problems)))

(defun etaf-doc-registry--rule-problems (registry node type def style line)
  "Validate matching style rules targeting NODE."
  (let ((zh (eq style 'zh))
        (attrs-decls (plist-get def :attrs))
        (derived-decls (plist-get def :derived))
        (problems nil))
    (dolist (entry (etaf-doc-registry-style-entries registry))
      (when (etaf-doc-registry--selector-match-p registry (nth 1 entry) node)
        (dolist (rule (nth 2 entry))
          (let* ((k (car rule))
                 (v (cadr rule))
                 (kname (substring (symbol-name k) 1))
                 (decl (etaf-doc-protocol--declaration attrs-decls k)))
            (cond
             ((etaf-doc-protocol--declaration derived-decls k)
              (push (list :key k
                          :message (if zh (format "%s 是派生属性，不能由规则改写" kname)
                                     (format "%s is derived; it can only be a selector" kname))
                          :source 'rule :line line)
                    problems))
             ((null decl)
              (push (list :key k
                          :message (if zh (format "%s 不收属性 %s" type kname)
                                     (format "%s is not an attribute of %s" kname type))
                          :source 'rule :line line)
                    problems))
             ((not (memq v '(nil :default)))
              (when-let* ((msg (etaf-doc-protocol-validate-value
                                k decl v 'rule style)))
                (push (list :key k :message msg :source 'rule :line line)
                      problems))))))))
    (nreverse problems)))

(defun etaf-doc-registry--collect-problems (registry node &optional parent-node)
  "Return list of `(:key KEY :message MSG :source SRC :line LINE)' for NODE."
  (let* ((type (etaf-doc-registry--node-type registry node))
         (def (etaf-doc-registry-get registry type))
         (style (etaf-doc-registry-diagnostic-style registry))
         (zh (eq style 'zh))
         (line (etaf-doc-registry--node-line registry node))
         (problems nil))
    (dolist (pre (etaf-doc-registry--node-errors registry node))
      (push (list :key nil :message pre :source 'parser :line line) problems))
    (if (null def)
        (push (list :key nil
                    :message (if zh (format "没有 %s 的定义" type)
                               (format "%s has no definition" type))
                    :source 'document :line line)
              problems)
      (when (and (plist-get def :contract)
                 (/= (plist-get def :contract)
                     (etaf-doc-registry-contract registry)))
        (push (list :key nil
                    :message (format "%s requires contract %d (have %d)"
                                     type (plist-get def :contract)
                                     (etaf-doc-registry-contract registry))
                    :source 'document :line line)
              problems))
      (setq problems (nconc (nreverse problems)
                            (etaf-doc-registry--doc-attr-problems
                             registry node parent-node type def style line)
                            (etaf-doc-registry--rule-problems
                             registry node type def style line))))
    (when (null def)
      (setq problems (nreverse problems)))
    (when (and parent-node (not (eq parent-node node)))
      (let* ((ptype (etaf-doc-registry--node-type registry parent-node))
             (pdef (etaf-doc-registry-get registry ptype))
             (accepts (plist-get pdef :accepts)))
        (when (and accepts (not (assq type accepts)))
          (setq problems
                (nconc problems
                       (list (list :key nil
                                   :message (format "%s is not a child of %s"
                                                    type ptype)
                                   :source 'document :line line)))))))
    problems))

(defun etaf-doc-registry-validate (registry node &optional parent-node format)
  "Validate NODE against REGISTRY and optional PARENT-NODE.
Return nil when valid, or a list of diagnostics formatted according to FORMAT:
`strings' (default), `pairs' (`((KEY MSG) ...)'), or `plists'."
  (let ((items (etaf-doc-registry--collect-problems registry node parent-node)))
    (pcase (or format 'strings)
      ('plists items)
      ('pairs (mapcar (lambda (p)
                        (list (plist-get p :key) (plist-get p :message)))
                      items))
      (_ (mapcar (lambda (p)
                   (let ((ln (plist-get p :line))
                         (msg (plist-get p :message)))
                     (if ln (format "line %d: %s" ln msg) msg)))
                 items)))))

;;; ---------------------------------------------------------------------------
;;; Human-readable registry introspection
;;; ---------------------------------------------------------------------------

(defun etaf-doc-registry-describe (registry &optional type)
  "Return REGISTRY (or single node TYPE) formatted as readable inspection text."
  (let* ((types (if type (list type) (etaf-doc-registry-list registry)))
         (prefix (etaf-doc-registry-syntax-prefix registry))
         (dstyle (etaf-doc-registry-describe-style registry))
         (stanzas nil))
    (dolist (ty types)
      (when-let* ((def (etaf-doc-registry-get registry ty)))
        (let* ((doc-name (plist-get def :name))
               (summary (or (plist-get def :summary) ""))
               (derived (mapcar (lambda (d) (substring (symbol-name (car d)) 1))
                                (plist-get def :derived)))
               (ordinary (mapcar (lambda (d) (substring (symbol-name (car d)) 1))
                                 (plist-get def :attrs)))
               (accepts (plist-get def :accepts))
               (syntax (or (plist-get def :child-syntax) 'blocks))
               (rules (cl-loop for entry in (etaf-doc-registry-style-entries registry)
                               when (eq (plist-get (nth 1 entry) :tag) ty)
                               collect (format "%S" (nth 0 entry))))
               (header
                (if (eq dstyle 'md)
                    (format "%-19s%s"
                            ty
                            (if doc-name
                                (format "文档写法 %s%s" prefix doc-name)
                              "内置语法，文档写不出名字"))
                  (format "%-18s %s%s"
                          ty
                          (if doc-name (concat prefix doc-name) "内置语法")
                          (if (string-empty-p summary) ""
                            (concat " — " summary)))))
               (lines (list header)))
          (if (eq dstyle 'md)
              (progn
                (push (format "  derived   %s" (string-join derived "  ")) lines)
                (push (format "  ordinary  %s" (string-join ordinary "  ")) lines)
                (push (format "  rules     %s" (string-join rules "  ")) lines))
            (when derived
              (push (format "  derived   %s" (string-join derived "  ")) lines))
            (when ordinary
              (push (format "  ordinary  %s" (string-join ordinary "  ")) lines))
            (when accepts
              (push (format "  accepts   %s (%s)"
                            (mapconcat (lambda (a) (format "%s" (car a)))
                                       accepts ", ")
                            syntax)
                    lines))
            (when rules
              (push (format "  rules     %s" (string-join rules "  ")) lines)))
          (push (string-join (nreverse lines) "\n") stanzas))))
    (string-join (nreverse stanzas) (if (eq dstyle 'md) "\n" "\n\n"))))

(provide 'etaf-doc-registry)
;;; etaf-doc-registry.el ends here
