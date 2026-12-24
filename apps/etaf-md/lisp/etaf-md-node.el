;;; etaf-md-node.el --- Node types, declarations and style rules -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Thin Markdown node schema and style-rule adapter delegating to a
;; package-level `etaf-doc-registry' instance while keeping `etaf-md-node'
;; structs, `etaf-md-node-definitions' and `etaf-md-styles' synchronized.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc)

(defconst etaf-md-contract 1
  "Version of the document-side attribute table this build accepts.")

(defvar etaf-md-node-definitions (make-hash-table :test #'eq)
  "Registry mapping a type symbol to its definition plist.")

(defvar etaf-md-styles nil
  "Ordered style rules, oldest first.
Each entry is (SELECTOR RULE...), where SELECTOR is a tag, CSS selector, or
list starting with the type symbol and RULE is a (KEY VALUE) pair.")

(defcustom etaf-md-node-directory
  (locate-user-emacs-file "etaf-md/nodes")
  "Directory holding one user definition per file.
Its files load after the shipped definitions, in file-name order."
  :type 'directory
  :group 'etaf-md)

;;; Nodes & Registry

(cl-defstruct (etaf-md-node (:constructor etaf-md-node-create)
                            (:copier etaf-md-node-copy))
  "One node of a document tree: a type, a plist of attributes, children."
  type
  attrs
  children
  source
  block)

(defun etaf-md-node (type &optional attrs children)
  "Return a node of TYPE with ATTRS and CHILDREN."
  (etaf-md-node-create :type type :attrs attrs :children children))

(defvar etaf-md--registry
  (etaf-doc-registry-create
   :name "etaf-md"
   :contract etaf-md-contract
   :error-symbol 'etaf-md-error
   :diagnostic-style 'en
   :allow-nil-default nil
   :strict-rules nil
   :syntax-prefix ":::"
   :describe-style 'md
   :node-type-fn #'etaf-md-node-type
   :node-attrs-fn #'etaf-md-node-attrs
   :node-children-fn #'etaf-md-node-children)
  "Unified `etaf-doc-registry' backing `etaf-md' schemas and style rules.")

(defvar etaf-md--in-style-sync nil
  "Non-nil while synchronizing `etaf-md-styles' with `etaf-md--registry'.")

(defvar etaf-md--synced-styles nil
  "Last `etaf-md-styles' value mirrored into `etaf-md--registry'.")

(defun etaf-md--sync-definitions ()
  "Mirror `etaf-md--registry' definitions into `etaf-md-node-definitions'."
  (clrhash etaf-md-node-definitions)
  (dolist (type (etaf-doc-registry-list etaf-md--registry))
    (puthash type (etaf-doc-registry-get etaf-md--registry type)
             etaf-md-node-definitions))
  etaf-md-node-definitions)

(defun etaf-md--publish-styles ()
  "Mirror `etaf-md--registry' style rules into `etaf-md-styles'."
  (let ((etaf-md--in-style-sync t)
        (styles (etaf-doc-registry-styles etaf-md--registry)))
    (setq etaf-md-styles styles
          etaf-md--synced-styles styles)))

(defun etaf-md--replay-styles (styles)
  "Replay external list STYLES into `etaf-md--registry'."
  (let ((etaf-md--in-style-sync t))
    (etaf-doc-registry-clear-attrs etaf-md--registry)
    (dolist (entry styles)
      (when (consp entry)
        (etaf-doc-registry-set-attr
         etaf-md--registry (car entry) (cdr entry))))
    (setq etaf-md--synced-styles styles)))

(defun etaf-md--ensure-styles-synced ()
  "Replay `etaf-md-styles' if mutated directly via `setq' or `let'."
  (unless (eq etaf-md-styles etaf-md--synced-styles)
    (etaf-md--replay-styles etaf-md-styles)))

(defun etaf-md--watch-styles (_symbol newval operation where)
  "Keep `etaf-md--registry' synchronized on direct `etaf-md-styles' writes."
  (when (and (not etaf-md--in-style-sync)
             (memq operation '(set let unlet))
             (null where))
    (etaf-md--replay-styles newval)))

(when (fboundp 'add-variable-watcher)
  (add-variable-watcher 'etaf-md-styles #'etaf-md--watch-styles))

;;; Public & Internal Registry Wrappers

(defun etaf-md-node-definition (type)
  "Return TYPE's definition plist, or nil."
  (etaf-doc-registry-get etaf-md--registry type))

(defun etaf-md--child-syntax (type)
  "Return how container TYPE writes its children (`blocks' or `markers')."
  (or (plist-get (etaf-md-node-definition type) :child-syntax) 'blocks))

(defun etaf-md-derived-attributes (type)
  "Return TYPE's derived attribute names, in declaration order."
  (etaf-doc-registry-derived-attributes etaf-md--registry type))

(defun etaf-md-define-node (type &rest args)
  "Register or update the definition of TYPE."
  (prog1 (apply #'etaf-doc-registry-define etaf-md--registry type args)
    (etaf-md--sync-definitions)))

(defun etaf-md--define-shipped (type &rest args)
  "Register TYPE as a shipped definition and keep it as the `:default' target."
  (prog1 (apply #'etaf-doc-registry-define
                etaf-md--registry type :shipped t args)
    (etaf-md--sync-definitions)))

(defun etaf-md-undefine-node (type)
  "Remove TYPE's user definition."
  (etaf-md--ensure-styles-synced)
  (etaf-doc-registry-undefine etaf-md--registry type)
  (etaf-md--sync-definitions)
  (etaf-md--publish-styles)
  t)

(defun etaf-md-set-attr (selector rules)
  "Install RULES for SELECTOR, or remove them when RULES is nil."
  (etaf-md--ensure-styles-synced)
  (etaf-doc-registry-set-attr etaf-md--registry selector rules)
  (etaf-md--publish-styles))

(defun etaf-md-clear-attrs (&optional selector)
  "Clear all style rules, or only rules matching SELECTOR."
  (etaf-md--ensure-styles-synced)
  (etaf-doc-registry-clear-attrs etaf-md--registry selector)
  (etaf-md--publish-styles))

(defun etaf-md-set-view (type function &rest args)
  "Give TYPE the paint FUNCTION."
  (prog1 (apply #'etaf-doc-registry-set-view
                etaf-md--registry type function args)
    (etaf-md--sync-definitions)))

(defun etaf-md--value (node key &optional parent-node)
  "Return KEY's final value on NODE."
  (etaf-md--ensure-styles-synced)
  (etaf-doc-registry-resolve-attr etaf-md--registry node key parent-node))

(defun etaf-md--all-problems (node)
  "Return `(KEY MESSAGE)' pairs for declaration and rule problems on NODE."
  (etaf-md--ensure-styles-synced)
  (etaf-doc-registry-validate etaf-md--registry node nil 'pairs))

(defun etaf-md-describe-nodes (&optional type)
  "Return the registry as text, one type after another."
  (etaf-md--ensure-styles-synced)
  (etaf-doc-registry-describe etaf-md--registry type))

(defun etaf-md-load-node-directory ()
  "Load every `.el' file in `etaf-md-node-directory', in file-name order."
  (etaf-doc-protocol-load-directory etaf-md-node-directory)
  (etaf-md--sync-definitions))

(provide 'etaf-md-node)
;;; etaf-md-node.el ends here
