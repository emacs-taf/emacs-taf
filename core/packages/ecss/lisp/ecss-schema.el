;;; ecss-schema.el --- Immutable property schemas and declarations -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module defines immutable property schema packages, composed schema sets
;; with dense slot indexing, CSS-wide/important/var value tags, and declaration
;; validation, shorthand expansion, and merging.

;;; Code:

(require 'cl-lib)
(require 'ecss-selector-parse)

(define-error 'ecss-invalid-property-schema
  "Invalid ECSS property schema" 'ecss-error)
(define-error 'ecss-invalid-declaration
  "Invalid ECSS declaration" 'ecss-error)

(cl-defstruct (ecss-property-schema
               (:constructor ecss--make-property-schema))
  "Schema governing one namespaced cascade property."
  id owner initial inherits normalizer validator equality shorthand
  aliases impacts projections metadata)

(cl-defstruct (ecss-schema-package
               (:constructor ecss--make-schema-package)
               (:conc-name ecss--schema-package-))
  "Immutable property schema registry owned by one package."
  id table order)

(cl-defstruct (ecss-schema-set
               (:constructor ecss--make-schema-set)
               (:conc-name ecss--schema-set-))
  "Immutable composition of package-owned property schemas."
  package-ids table aliases order
  slot-map slot-order slot-schemas)

(cl-defstruct (ecss--wide (:constructor ecss--make-wide)) kind)
(cl-defstruct (ecss--important (:constructor ecss--make-important)) value)
(cl-defstruct (ecss--var-ref (:constructor ecss--make-var-ref))
  name fallback-present-p fallback)

(defconst ecss--schema-option-keys
  '(:id :initial :inherits :normalizer :validator :equality :shorthand
    :aliases :impacts :projections :metadata)
  "Accepted keys in one package property definition.")

(defconst ecss--wide-kinds '(initial inherit unset revert revert-layer)
  "Supported CSS-wide value kinds.")

(defconst ecss--invalid (make-symbol "ecss-invalid-value"))
(defconst ecss--absent (make-symbol "ecss-absent-value"))

(defun ecss--schema-set-check (schemas)
  "Return SCHEMAS or signal when it is not a schema set."
  (unless (ecss-schema-set-p schemas)
    (signal 'wrong-type-argument (list 'ecss-schema-set-p schemas)))
  schemas)

(defun ecss--canonical-property-id-p (id)
  "Return non-nil when ID is a namespaced non-custom property symbol."
  (and (symbolp id)
       (not (ecss--custom-property-p id))
       (let ((name (symbol-name id)))
         (and (string-match-p "/" name)
              (not (string-prefix-p "/" name))
              (not (string-suffix-p "/" name))))))

(defun ecss--custom-property-p (property)
  "Return non-nil when PROPERTY names a custom property."
  (and (symbolp property)
       (string-prefix-p "--" (symbol-name property))))

(defun ecss--options-valid-p (options)
  "Return non-nil when OPTIONS is an accepted property option plist."
  (let ((len (proper-list-p options)))
    (and len
         (zerop (% len 2))
         (cl-loop for key in options by #'cddr
                  always (memq key ecss--schema-option-keys)))))

(defun ecss--plist-unique-keys-p (plist)
  "Return non-nil when PLIST contains each key once."
  (let (seen valid)
    (setq valid t)
    (while (and plist valid)
      (let ((key (pop plist)))
        (pop plist)
        (setq valid (not (memq key seen)))
        (push key seen)))
    valid))

(defun ecss--unique-symbol-list-p (value &optional nonempty)
  "Return non-nil when VALUE is a unique symbol list.
When NONEMPTY is non-nil, reject an empty list."
  (and (proper-list-p value)
       (or (not nonempty) value)
       (cl-every (lambda (item)
                   (and (symbolp item) item))
                 value)
       (= (length value) (length (delete-dups (copy-sequence value))))))

(defun ecss--valid-aliases-p (aliases)
  "Return non-nil when ALIASES is a unique list of non-custom symbols."
  (and (ecss--unique-symbol-list-p aliases)
       (not (cl-some #'ecss--custom-property-p aliases))))

(defun ecss--schema-option (options key fallback)
  "Return non-nil KEY from OPTIONS, otherwise FALLBACK."
  (or (plist-get options key) fallback))

(defun ecss--validate-schema-functions (options)
  "Validate callable schema fields in OPTIONS."
  (dolist (key '(:normalizer :validator :equality :shorthand))
    (let ((value (plist-get options key)))
      (unless (or (null value) (functionp value))
        (signal 'ecss-invalid-property-schema (list key value))))))

(defun ecss--normalize-schema-initial (initial normalizer validator)
  "Normalize and validate schema INITIAL with NORMALIZER and VALIDATOR."
  (let ((normalized
         (funcall normalizer (ecss--copy-boundary-data initial))))
    (unless (funcall validator normalized)
      (signal 'ecss-invalid-property-schema
              (list :invalid-initial initial)))
    (ecss--copy-boundary-data normalized)))

(defun ecss--build-property-schema (owner definition)
  "Build a validated property schema owned by OWNER from DEFINITION."
  (let ((id (plist-get definition :id)))
    (unless (and (ecss--canonical-property-id-p id)
                 (ecss--options-valid-p definition)
                 (ecss--plist-unique-keys-p definition)
                 (ecss--valid-aliases-p
                  (or (plist-get definition :aliases) nil))
                 (ecss--unique-symbol-list-p
                  (plist-get definition :impacts) t)
                 (ecss--unique-symbol-list-p
                  (or (plist-get definition :projections) nil)))
      (signal 'ecss-invalid-property-schema
              (list :property id definition)))
    (ecss--validate-schema-functions definition)
    (let* ((normalizer
            (ecss--schema-option definition :normalizer #'identity))
           (validator
            (ecss--schema-option
             definition :validator (lambda (_value) t)))
           (initial (ecss--normalize-schema-initial
                     (plist-get definition :initial) normalizer validator)))
      (ecss--make-property-schema
       :id id :owner owner :initial initial
       :inherits (and (plist-get definition :inherits) t)
       :normalizer normalizer :validator validator
       :equality (ecss--schema-option definition :equality #'equal)
       :shorthand (plist-get definition :shorthand)
       :aliases (ecss--copy-boundary-data (plist-get definition :aliases))
       :impacts (ecss--copy-boundary-data (plist-get definition :impacts))
       :projections (ecss--copy-boundary-data
                     (plist-get definition :projections))
       :metadata (ecss--copy-boundary-data
                  (plist-get definition :metadata))))))

(defun ecss--composition-collision (name kind existing-kind)
  "Signal NAME collision between KIND and EXISTING-KIND."
  (signal 'ecss-invalid-property-schema
          (list :collision name kind existing-kind)))

;;;###autoload
(defun ecss-schema-package-create (package-id definitions)
  "Create immutable PACKAGE-ID schema registry from DEFINITIONS."
  (unless (and (symbolp package-id) package-id (not (keywordp package-id)))
    (signal 'ecss-invalid-property-schema
            (list :package-id package-id)))
  (unless (proper-list-p definitions)
    (signal 'ecss-invalid-property-schema
            (list :definitions definitions)))
  (let ((table (make-hash-table :test #'eq))
        (aliases (make-hash-table :test #'eq))
        order)
    (dolist (definition definitions)
      (unless (proper-list-p definition)
        (signal 'ecss-invalid-property-schema
                (list :definition definition)))
      (let* ((schema (ecss--build-property-schema package-id definition))
             (id (ecss-property-schema-id schema)))
        (when (gethash id table)
          (signal 'ecss-invalid-property-schema
                  (list :duplicate-property id)))
        (when (gethash id aliases)
          (ecss--composition-collision id 'canonical 'alias))
        (puthash id schema table)
        (push id order)
        (dolist (alias (ecss-property-schema-aliases schema))
          (when (gethash alias table)
            (ecss--composition-collision alias 'alias 'canonical))
          (when (gethash alias aliases)
            (ecss--composition-collision alias 'alias 'alias))
          (puthash alias id aliases))))
    (ecss--make-schema-package
     :id package-id :table table :order (nreverse order))))

(defun ecss-schema-package-id (package)
  "Return immutable PACKAGE identity."
  (unless (ecss-schema-package-p package)
    (signal 'wrong-type-argument (list 'ecss-schema-package-p package)))
  (ecss--schema-package-id package))

(defun ecss-schema-package-property-ids (package)
  "Return canonical property identifiers owned by PACKAGE."
  (unless (ecss-schema-package-p package)
    (signal 'wrong-type-argument (list 'ecss-schema-package-p package)))
  (copy-sequence (ecss--schema-package-order package)))

(defun ecss--build-schema-slots (ordered table)
  "Build `(SLOT-MAP SLOT-ORDER SLOT-SCHEMAS)' for non-shorthand properties.
ORDERED lists canonical property IDs; TABLE maps IDs to property schemas."
  (let ((slot-map (make-hash-table :test #'eq))
        slot-ids slot-schema-list
        (next-slot 0))
    (dolist (id ordered)
      (let ((schema (gethash id table)))
        (unless (ecss-property-schema-shorthand schema)
          (puthash id next-slot slot-map)
          (dolist (alias (ecss-property-schema-aliases schema))
            (puthash alias next-slot slot-map))
          (push id slot-ids)
          (push schema slot-schema-list)
          (cl-incf next-slot))))
    (list slot-map
          (vconcat (nreverse slot-ids))
          (vconcat (nreverse slot-schema-list)))))

;;;###autoload
(defun ecss-schema-set-compose (&rest packages)
  "Compose immutable PACKAGES into one atomic schema set."
  (let ((package-ids nil)
        (table (make-hash-table :test #'eq))
        (aliases (make-hash-table :test #'eq))
        order)
    (dolist (package packages)
      (unless (ecss-schema-package-p package)
        (signal 'wrong-type-argument (list 'ecss-schema-package-p package)))
      (let ((package-id (ecss--schema-package-id package)))
        (when (memq package-id package-ids)
          (signal 'ecss-invalid-property-schema
                  (list :duplicate-package package-id)))
        (push package-id package-ids))
      (dolist (id (ecss--schema-package-order package))
        (when (gethash id table)
          (ecss--composition-collision id 'canonical 'canonical))
        (when (gethash id aliases)
          (ecss--composition-collision id 'canonical 'alias))
        (let ((schema (gethash id (ecss--schema-package-table package))))
          (puthash id schema table)
          (push id order)
          (dolist (alias (ecss-property-schema-aliases schema))
            (when (gethash alias table)
              (ecss--composition-collision alias 'alias 'canonical))
            (when (gethash alias aliases)
              (ecss--composition-collision alias 'alias 'alias))
            (puthash alias id aliases)))))
    (let* ((ordered (nreverse order))
           (slots (ecss--build-schema-slots ordered table)))
      (ecss--make-schema-set
       :package-ids (nreverse package-ids) :table table :aliases aliases
       :order ordered
       :slot-map (nth 0 slots)
       :slot-order (nth 1 slots)
       :slot-schemas (nth 2 slots)))))

(defun ecss--copy-property-schema (schema)
  "Return a defensive copy of SCHEMA."
  (let ((copy (copy-ecss-property-schema schema)))
    (setf (ecss-property-schema-initial copy)
          (ecss--copy-boundary-data
           (ecss-property-schema-initial schema))
          (ecss-property-schema-aliases copy)
          (ecss--copy-boundary-data (ecss-property-schema-aliases schema))
          (ecss-property-schema-impacts copy)
          (ecss--copy-boundary-data (ecss-property-schema-impacts schema))
          (ecss-property-schema-projections copy)
          (ecss--copy-boundary-data (ecss-property-schema-projections schema))
          (ecss-property-schema-metadata copy)
          (ecss--copy-boundary-data (ecss-property-schema-metadata schema)))
    copy))

(defun ecss-schema-set-package-ids (schemas)
  "Return package identities composed into SCHEMAS."
  (ecss--schema-set-check schemas)
  (copy-sequence (ecss--schema-set-package-ids schemas)))

(defun ecss-schema-set-canonical-id (schemas name)
  "Return canonical property identifier for NAME in SCHEMAS, or nil."
  (ecss--schema-set-check schemas)
  (cond ((gethash name (ecss--schema-set-table schemas)) name)
        ((gethash name (ecss--schema-set-aliases schemas)))))

(defun ecss-schema-set-property (schemas id)
  "Return a defensive property schema copy for ID or alias in SCHEMAS."
  (ecss--schema-set-check schemas)
  (when-let* ((canonical (ecss-schema-set-canonical-id schemas id))
              (schema (gethash canonical (ecss--schema-set-table schemas))))
    (ecss--copy-property-schema schema)))

(defun ecss-schema-set-property-ids (schemas)
  "Return property identifiers from SCHEMAS in registration order."
  (ecss--schema-set-check schemas)
  (copy-sequence (ecss--schema-set-order schemas)))

(defun ecss-schema-set-property-metadata (schemas id)
  "Return detached property metadata for ID in SCHEMAS."
  (ecss--schema-set-check schemas)
  (when-let* ((canonical (ecss-schema-set-canonical-id schemas id))
              (schema (gethash canonical (ecss--schema-set-table schemas))))
    (ecss--copy-boundary-data (ecss-property-schema-metadata schema))))

;;;###autoload
(defun ecss-wide-value (kind)
  "Return a tagged CSS-wide value of KIND."
  (unless (memq kind ecss--wide-kinds)
    (signal 'ecss-invalid-declaration (list :wide-value kind)))
  (ecss--make-wide :kind kind))

;;;###autoload
(defun ecss-important (value)
  "Return VALUE tagged as an important declaration."
  (ecss--make-important :value value))

;;;###autoload
(defun ecss-declaration-value-tagged-p (value)
  "Return whether VALUE carries ECSS semantics requiring cascade computation.
Importance, CSS-wide values and variable references must be computed before
projection.  This inspects only the declaration value, not nested ordinary
data, and neither resolves nor mutates VALUE."
  (or (ecss--important-p value) (ecss--wide-p value) (ecss--var-ref-p value)))

;;;###autoload
(defun ecss-declaration-value-valid-p (value predicate)
  "Check concrete declaration VALUE with PREDICATE before cascade computation.
An importance tag is transparent to validation.  CSS-wide values and custom
property references are context-dependent and return t without calling
PREDICATE; their resolved values must pass the schema validator during
`ecss-compute-style'.  Other values are passed unchanged to PREDICATE.
Return a boolean.  This does not resolve variables, evaluate value sources
or change VALUE, and errors from PREDICATE propagate."
  (let ((raw (if (ecss--important-p value)
                 (ecss--important-value value) value)))
    (or (ecss--wide-p raw) (ecss--var-ref-p raw)
        (and (funcall predicate raw) t))))

;;;###autoload
(defun ecss-var (name &rest fallback)
  "Return a custom property reference to NAME with optional FALLBACK."
  (unless (ecss--custom-property-p name)
    (signal 'ecss-invalid-declaration (list :custom-property name)))
  (when (> (length fallback) 1)
    (signal 'wrong-number-of-arguments
            (list 'ecss-var (+ 1 (length fallback)))))
  (ecss--make-var-ref
   :name name :fallback-present-p (and fallback t) :fallback (car fallback)))

(defun ecss--declaration-list-p (declarations)
  "Return non-nil when DECLARATIONS is an even proper property/value list."
  (let ((len (proper-list-p declarations)))
    (and len (zerop (% len 2)))))

(defun ecss--schema-for (schemas property)
  "Return PROPERTY schema from SCHEMAS, or nil."
  (when-let* ((canonical (ecss-schema-set-canonical-id schemas property)))
    (gethash canonical (ecss--schema-set-table schemas))))

(defun ecss--validate-declaration-property (schemas property)
  "Return PROPERTY when it is valid for SCHEMAS."
  (unless (or (ecss--custom-property-p property)
              (ecss--schema-for schemas property))
    (signal 'ecss-invalid-declaration (list :unknown-property property)))
  property)

(defun ecss--unwrap-important (value)
  "Return VALUE paired with whether it carries an important tag."
  (if (ecss--important-p value)
      (cons (ecss--important-value value) t)
    (cons value nil)))

(defun ecss--tag-important (declarations important)
  "Tag DECLARATIONS as IMPORTANT when requested."
  (if (not important)
      declarations
    (cl-loop for (property value) on declarations by #'cddr
             append (list property (ecss-important value)))))

(defun ecss--validate-expanded-longhands (schemas shorthand declarations)
  "Validate SHORTHAND expansion DECLARATIONS against SCHEMAS."
  (unless (ecss--declaration-list-p declarations)
    (signal 'ecss-invalid-declaration
            (list :shorthand shorthand declarations)))
  (cl-loop for (property _value) on declarations by #'cddr
           for schema = (progn
                          (ecss--validate-declaration-property schemas property)
                          (ecss--schema-for schemas property))
           when (and schema (ecss-property-schema-shorthand schema))
           do (signal 'ecss-invalid-declaration
                      (list :nested-shorthand shorthand property))))

(defun ecss--expand-declaration (schemas property value)
  "Expand one PROPERTY VALUE declaration using SCHEMAS."
  (ecss--validate-declaration-property schemas property)
  (let* ((canonical (or (ecss-schema-set-canonical-id schemas property)
                        property))
         (schema (ecss--schema-for schemas canonical)))
    (if-let* ((expander (and schema
                             (ecss-property-schema-shorthand schema))))
        (pcase-let* ((`(,raw . ,important) (ecss--unwrap-important value))
                     (expanded
                      (ecss--copy-boundary-data
                       (funcall expander
                                (ecss--copy-boundary-data raw)))))
          (ecss--validate-expanded-longhands schemas canonical expanded)
          (ecss--tag-important
           (cl-loop for (longhand longhand-value) on expanded by #'cddr
                    append
                    (list (or (ecss-schema-set-canonical-id schemas longhand)
                              longhand)
                          longhand-value))
           important))
      (list canonical (ecss--copy-boundary-data value)))))

;;;###autoload
(defun ecss-expand-declarations (schemas declarations)
  "Validate and expand DECLARATIONS through SCHEMAS."
  (ecss--schema-set-check schemas)
  (unless (ecss--declaration-list-p declarations)
    (signal 'ecss-invalid-declaration (list :declarations declarations)))
  (when declarations
    (if (null (nthcdr 16 declarations))
        (let (seen result)
          (cl-loop
           for (source-property source-value) on declarations by #'cddr
           for expanded = (ecss--expand-declaration
                           schemas source-property source-value)
           do
           (cl-loop
            for (property value) on expanded by #'cddr
            for previous = (cdr (assq property seen))
            do
            (when previous
              (signal 'ecss-invalid-declaration
                      (list :duplicate-property property
                            :first-source previous
                            :second-source source-property)))
            (push (cons property source-property) seen)
            (push property result)
            (push value result)))
          (nreverse result))
      (let ((seen (make-hash-table :test #'eq)) result)
        (cl-loop
         for (source-property source-value) on declarations by #'cddr
         for expanded = (ecss--expand-declaration
                         schemas source-property source-value)
         do
         (cl-loop
          for (property value) on expanded by #'cddr
          for previous = (gethash property seen)
          do
          (when previous
            (signal 'ecss-invalid-declaration
                    (list :duplicate-property property
                          :first-source previous
                          :second-source source-property)))
          (puthash property source-property seen)
          (push property result)
          (push value result)))
        (nreverse result)))))

;;;###autoload
(defun ecss-merge-declarations (schemas &rest declaration-groups)
  "Merge DECLARATION-GROUPS into canonical longhands using SCHEMAS.
Groups are applied from left to right.  Later values replace earlier values for
the same expanded longhand, including explicit nil declarations."
  (ecss--schema-set-check schemas)
  (let (result)
    (dolist (declarations declaration-groups result)
      (cl-loop for (property value)
               on (ecss-expand-declarations schemas declarations) by #'cddr
               do (setq result (plist-put result property value))))))

(provide 'ecss-schema)
;;; ecss-schema.el ends here
