;;; etaf-org-node.el --- Unified node types, declarations and style rules -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Thin Org node schema and style-rule adapter delegating to a package-level
;; `etaf-doc-registry' instance while keeping `etaf-org-node' structs,
;; `etaf-org-node-definitions', `etaf-org-styles', and
;; `etaf-org--styles-revision' synchronized.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc)
(require 'etaf-org-theme)

(defconst etaf-org-contract 1
  "Version of the document-side attribute table this build accepts.")

(defvar etaf-org-node-definitions (make-hash-table :test #'eq)
  "Registry mapping a type symbol to its definition plist.")

(defvar etaf-org-styles nil
  "Ordered style rules, oldest first.")

(defvar etaf-org--styles-revision 0
  "Monotonic revision bumped when `etaf-org-styles' or definitions change.")

(defcustom etaf-org-node-directory
  (locate-user-emacs-file "etaf-org/nodes")
  "Directory holding one user node definition per `.el' file."
  :type 'directory
  :group 'etaf-org)

(defconst etaf-org--max-nesting-depth 8
  "Maximum allowed nesting depth for container blocks.")

;;; Node record & registry

(cl-defstruct (etaf-org-node (:constructor etaf-org-node-create)
                             (:copier etaf-org-node-copy))
  "One node of a document tree: TYPE, ATTRS plist, DERIVED plist, CHILDREN."
  type
  attrs
  derived
  children
  source
  block
  line
  errors)

(defun etaf-org-node (type &optional attrs children)
  "Return a node of TYPE with ATTRS and CHILDREN."
  (etaf-org-node-create :type type :attrs attrs :children children))

(defvar etaf-org--registry
  (etaf-doc-registry-create
   :name "etaf-org"
   :contract etaf-org-contract
   :error-symbol 'etaf-org-error
   :diagnostic-style 'zh
   :allow-nil-default t
   :strict-rules t
   :syntax-prefix "#+begin_"
   :describe-style 'org
   :node-type-fn #'etaf-org-node-type
   :node-attrs-fn #'etaf-org-node-attrs
   :node-derived-fn #'etaf-org-node-derived
   :node-children-fn #'etaf-org-node-children
   :node-line-fn (lambda (n) (or (etaf-org-node-line n) 1))
   :node-errors-fn #'etaf-org-node-errors)
  "Unified `etaf-doc-registry' backing `etaf-org' schemas and style rules.")

(defvar etaf-org--in-style-sync nil
  "Non-nil while synchronizing `etaf-org-styles' with `etaf-org--registry'.")

(defvar etaf-org--synced-styles nil
  "Last `etaf-org-styles' value mirrored into `etaf-org--registry'.")

(defun etaf-org--sync-definitions ()
  "Mirror `etaf-org--registry' definitions into `etaf-org-node-definitions'."
  (clrhash etaf-org-node-definitions)
  (dolist (type (etaf-doc-registry-list etaf-org--registry))
    (puthash type (etaf-doc-registry-get etaf-org--registry type)
             etaf-org-node-definitions))
  (setq etaf-org--styles-revision
        (etaf-doc-registry-revision etaf-org--registry))
  etaf-org-node-definitions)

(defun etaf-org--publish-styles ()
  "Mirror `etaf-org--registry' style rules into `etaf-org-styles'."
  (let ((etaf-org--in-style-sync t)
        (styles (etaf-doc-registry-styles etaf-org--registry)))
    (setq etaf-org-styles styles
          etaf-org--synced-styles styles
          etaf-org--styles-revision
          (etaf-doc-registry-revision etaf-org--registry))
    styles))

(defun etaf-org--replay-styles (styles)
  "Replay external list STYLES into `etaf-org--registry'."
  (let ((etaf-org--in-style-sync t))
    (etaf-doc-registry-clear-attrs etaf-org--registry)
    (dolist (entry styles)
      (when (consp entry)
        (etaf-doc-registry-set-attr
         etaf-org--registry (car entry) (cdr entry))))
    (setq etaf-org--synced-styles styles
          etaf-org--styles-revision
          (etaf-doc-registry-revision etaf-org--registry))))

(defun etaf-org--ensure-styles-synced ()
  "Replay `etaf-org-styles' if mutated directly via `setq' or `let'."
  (unless (eq etaf-org-styles etaf-org--synced-styles)
    (etaf-org--replay-styles etaf-org-styles)))

(defun etaf-org--watch-styles (_symbol newval operation where)
  "Keep `etaf-org--registry' synchronized on direct `etaf-org-styles' writes."
  (when (and (not etaf-org--in-style-sync)
             (memq operation '(set let unlet))
             (null where))
    (etaf-org--replay-styles newval)))

(when (fboundp 'add-variable-watcher)
  (add-variable-watcher 'etaf-org-styles #'etaf-org--watch-styles))

;;; Lookup & Attribute Helpers

(defun etaf-org-node-definition (type)
  "Return TYPE's definition plist, or nil."
  (etaf-doc-registry-get etaf-org--registry type))

(defun etaf-org--definition-by-name (name)
  "Return `(TYPE . DEFINITION)' for container document NAME, or nil."
  (etaf-doc-registry-find-by-name etaf-org--registry name))

(defun etaf-org--attr-key (name)
  "Return NAME as a keyword attribute symbol."
  (if (keywordp name) name (intern (format ":%s" name))))

(defun etaf-org--declaration (decls key)
  "Return KEY's declaration plist among DECLS."
  (cdr (assq (etaf-org--attr-key key) decls)))

(defun etaf-org-derived-attributes (type)
  "Return TYPE's derived attribute names in declaration order."
  (etaf-doc-registry-derived-attributes etaf-org--registry type))

;;; Registration & Style Rules API

(defun etaf-org-define-node (type &rest args)
  "Register a node TYPE, or extend or replace one."
  (prog1 (apply #'etaf-doc-registry-define etaf-org--registry type args)
    (etaf-org--sync-definitions)))

(defun etaf-org--define-shipped (type &rest args)
  "Register TYPE as a shipped node definition, safe on reload."
  (prog1 (apply #'etaf-doc-registry-define
                etaf-org--registry type :shipped t args)
    (etaf-org--sync-definitions)))

(defun etaf-org-undefine-node (type)
  "Remove TYPE's user definition."
  (etaf-org--ensure-styles-synced)
  (etaf-doc-registry-undefine etaf-org--registry type)
  (etaf-org--sync-definitions)
  (etaf-org--publish-styles)
  nil)

(defun etaf-org-set-view (type function &rest args)
  "Give node TYPE the paint FUNCTION."
  (prog1 (apply #'etaf-doc-registry-set-view
                etaf-org--registry type function args)
    (etaf-org--sync-definitions)))

(defun etaf-org-set-attr (selector rules)
  "Install style RULES for SELECTOR, or remove them when RULES is nil."
  (etaf-org--ensure-styles-synced)
  (etaf-doc-registry-set-attr etaf-org--registry selector rules)
  (etaf-org--publish-styles))

(defun etaf-org-clear-attrs (&optional selector)
  "Clear all style rules, or only rules matching SELECTOR."
  (etaf-org--ensure-styles-synced)
  (etaf-doc-registry-clear-attrs etaf-org--registry selector)
  (etaf-org--publish-styles))

(defun etaf-org--selector-matches-p (selector node)
  "Return non-nil when list style SELECTOR matches `etaf-org-node' NODE."
  (when (and (consp selector) (eq (car selector) (etaf-org-node-type node)))
    (let ((rest (cdr selector))
          (matched t))
      (while (and matched rest)
        (let* ((pair-p (consp (car rest)))
               (key (etaf-org--attr-key (if pair-p (caar rest) (pop rest))))
               (want (if pair-p (cdar (prog1 rest (setq rest (cdr rest))))
                       (pop rest)))
               (actual (if (plist-member (etaf-org-node-derived node) key)
                           (plist-get (etaf-org-node-derived node) key)
                         (plist-get (etaf-org-node-attrs node) key))))
          (unless (if (and (listp actual) (not (listp want)))
                      (member want actual)
                    (equal actual want))
            (setq matched nil))))
      matched)))

(defun etaf-org--resolve-attr (node key)
  "Return final resolved value of KEY on NODE."
  (etaf-org--ensure-styles-synced)
  (etaf-doc-registry-resolve-attr etaf-org--registry node key))

(defun etaf-org--validate-node (node)
  "Return a list of diagnostic strings for NODE, or nil when valid."
  (etaf-org--ensure-styles-synced)
  (etaf-doc-registry-validate etaf-org--registry node nil 'strings))

(defun etaf-org-describe-nodes (&optional type)
  "Return the node registry as readable text, one type per stanza."
  (etaf-org--ensure-styles-synced)
  (etaf-doc-registry-describe etaf-org--registry type))

(defvar etaf-org--user-nodes-loaded nil
  "Non-nil once `etaf-org-node-directory' files have been loaded.")

(defun etaf-org--load-user-nodes ()
  "Load user `.el' node definitions from `etaf-org-node-directory' once."
  (when (and (not etaf-org--user-nodes-loaded)
             (stringp etaf-org-node-directory)
             (file-directory-p etaf-org-node-directory))
    (setq etaf-org--user-nodes-loaded t)
    (etaf-doc-protocol-load-directory etaf-org-node-directory "etaf-org")
    (etaf-org--sync-definitions)))

(provide 'etaf-org-node)
;;; etaf-org-node.el ends here
