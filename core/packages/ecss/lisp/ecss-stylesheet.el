;;; ecss-stylesheet.el --- Stylesheets, mounted scopes, and rule index -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module defines ECSS rules, mutable stylesheets with cached compiled
;; rule indexes, and frozen precompiled mounted scopes whose selectors are
;; anchored and indexed once at mount time.

;;; Code:

(require 'cl-lib)
(require 'ecss-selector)
(require 'ecss-schema)

(define-error 'ecss-invalid-rule "Invalid ECSS rule" 'ecss-error)

(defconst ecss--origins '(ua user author animation transition)
  "Supported standard CSS cascade origins.")

(cl-defstruct (ecss--rule-index
               (:constructor ecss--make-rule-index))
  "Compiled bucketed index over validated ECSS rules."
  by-id by-class by-type scope-root universal
  has-multi-p max-source-order)

(cl-defstruct (ecss-stylesheet
               (:constructor ecss--make-stylesheet)
               (:conc-name ecss--stylesheet-))
  "Ordered rules and cascade layers with no global state."
  rules rules-tail layers source-order index)

(cl-defstruct (ecss-scope (:constructor ecss--make-scope))
  "A stylesheet mounted at a subject tree root."
  root stylesheet parent subjects compiled-index adapter-cache)

(cl-defstruct (ecss-rule (:constructor ecss--make-rule))
  "One validated stylesheet rule."
  selector declarations origin layer layer-rank scope source-order)

(defun ecss--scope-direct-reference-p (selector)
  "Return non-nil when SELECTOR directly names the scope root."
  (and (consp selector)
       (or (eq (car selector) :scope-root)
           (and (eq (car selector) :state)
                (equal (nth 1 selector) "scope")))))

(defun ecss--scope-reference-p (selector)
  "Return whether SELECTOR contains a scope root reference."
  (and (consp selector)
       (or (ecss--scope-direct-reference-p selector)
           (cl-some #'ecss--scope-reference-p (cdr selector)))))

(defun ecss--scope-selector (selector)
  "Anchor ordinary SELECTOR branches inside a mounted scope."
  (pcase (car selector)
    (:list
     (cons :list (mapcar #'ecss--scope-selector (cdr selector))))
    ((or :is :where)
     (cons (car selector) (mapcar #'ecss--scope-selector (cdr selector))))
    (:and
     (cond
      ((cl-some #'ecss--scope-direct-reference-p (cdr selector)) selector)
      ((cl-some (lambda (item) (memq (car-safe item) '(:is :where)))
                (cdr selector))
       (cons :and
             (mapcar (lambda (item)
                       (if (memq (car-safe item) '(:is :where))
                           (ecss--scope-selector item)
                         item))
                     (cdr selector))))
      (t (list :descendant '(:scope-root) selector))))
    ((or :descendant :child :adjacent :sibling)
     (let ((right (nth 2 selector)))
       (list (car selector)
             (ecss--scope-selector (nth 1 selector))
             (if (or (ecss--scope-reference-p right)
                     (memq (car-safe right) '(:is :where))
                     (and (eq (car-safe right) :and)
                          (cl-some (lambda (item)
                                     (memq (car-safe item) '(:is :where)))
                                   (cdr right))))
                 (ecss--scope-selector right)
               right))))
    (_
     (if (ecss--scope-reference-p selector)
         selector
       (list :descendant '(:scope-root) selector)))))

(defun ecss--target-key-rank (key)
  "Return selectivity priority rank for bucket KEY (lower is narrower)."
  (pcase (car key)
    (:scope-root 0)
    (:id 1)
    (:class 2)
    (:type 3)
    (_ 99)))

(defun ecss--selector-target-keys (selector)
  "Return target-subject bucket keys for SELECTOR, or `:universal'.
Each key is `(KIND . VALUE)' where KIND is `:scope-root', `:id', `:class',
or `:type'."
  (pcase (car selector)
    (:id (list (cons :id (nth 1 selector))))
    (:class (list (cons :class (nth 1 selector))))
    (:type (list (cons :type (nth 1 selector))))
    (:scope-root '((:scope-root . t)))
    (:state (if (equal (nth 1 selector) "scope")
                '((:scope-root . t))
              :universal))
    ((or :descendant :child :adjacent :sibling)
     (ecss--selector-target-keys (nth 2 selector)))
    (:and
     (let ((best :universal)
           (best-rank 99)
           (best-len most-positive-fixnum))
       (dolist (item (cdr selector) best)
         (let ((keys (ecss--selector-target-keys item)))
           (unless (eq keys :universal)
             (let ((len (length keys))
                   (rank (ecss--target-key-rank (car keys))))
               (when (or (< len best-len)
                         (and (= len best-len) (< rank best-rank)))
                 (setq best keys best-len len best-rank rank))))))))
    ((or :list :is :where)
     (let (combined universal)
       (dolist (branch (cdr selector))
         (unless universal
           (let ((keys (ecss--selector-target-keys branch)))
             (if (eq keys :universal)
                 (setq universal t)
               (dolist (key keys)
                 (unless (member key combined)
                   (push key combined)))))))
       (if (or universal (null combined))
           :universal
         (nreverse combined))))
    (_ :universal)))

(defun ecss--rule-index-put (table key rule)
  "Push RULE into KEY's bucket in TABLE, creating TABLE on demand."
  (let ((tbl (or table (make-hash-table :test #'equal))))
    (puthash key (cons rule (gethash key tbl)) tbl)
    tbl))

(defun ecss--reverse-bucket-table (table)
  "Reverse every bucket list in TABLE in place and return TABLE."
  (when table
    (maphash (lambda (key bucket)
               (puthash key (nreverse bucket) table))
             table))
  table)

(defun ecss--build-rule-index (rules)
  "Compile validated RULES into a bucketed `ecss--rule-index'."
  (let (by-id by-class by-type scope-root universal has-multi-p
        (max-order 0))
    (dolist (rule rules)
      (let ((order (ecss-rule-source-order rule)))
        (when (> order max-order)
          (setq max-order order)))
      (let ((keys (ecss--selector-target-keys (ecss-rule-selector rule))))
        (if (eq keys :universal)
            (push rule universal)
          (when (cdr keys)
            (setq has-multi-p t))
          (dolist (key keys)
            (pcase (car key)
              (:id (setq by-id (ecss--rule-index-put by-id (cdr key) rule)))
              (:class (setq by-class
                            (ecss--rule-index-put by-class (cdr key) rule)))
              (:type (setq by-type
                           (ecss--rule-index-put by-type (cdr key) rule)))
              (:scope-root (push rule scope-root)))))))
    (ecss--make-rule-index
     :by-id (ecss--reverse-bucket-table by-id)
     :by-class (ecss--reverse-bucket-table by-class)
     :by-type (ecss--reverse-bucket-table by-type)
     :scope-root (nreverse scope-root)
     :universal (nreverse universal)
     :has-multi-p has-multi-p
     :max-source-order max-order)))

(defun ecss--rule-index-buckets (index subject adapter scope-root)
  "Return distinct non-nil buckets in INDEX for SUBJECT via ADAPTER.
SCOPE-ROOT enables the scope-root bucket when `eq' to SUBJECT."
  (let (buckets)
    (when-let* ((universal (ecss--rule-index-universal index)))
      (push universal buckets))
    (when (and scope-root (eq subject scope-root))
      (when-let* ((sr (ecss--rule-index-scope-root index)))
        (push sr buckets)))
    (when-let* ((by-id (ecss--rule-index-by-id index))
                (id (ecss--adapter-call adapter 'id subject))
                (bucket (gethash id by-id)))
      (push bucket buckets))
    (when-let* ((by-type (ecss--rule-index-by-type index))
                (type (ecss--adapter-call adapter 'type subject))
                (bucket (gethash type by-type)))
      (push bucket buckets))
    (when-let* ((by-class (ecss--rule-index-by-class index)))
      (dolist (cls (ecss--adapter-call adapter 'classes subject))
        (when-let* ((bucket (gethash cls by-class)))
          (unless (memq bucket buckets)
            (push bucket buckets)))))
    buckets))

(defun ecss-stylesheet-create ()
  "Create an empty independent stylesheet."
  (ecss--make-stylesheet
   :rules nil :rules-tail nil :layers nil :source-order 0 :index nil))

(defun ecss--stylesheet-check (stylesheet)
  "Return STYLESHEET or signal when it is invalid."
  (unless (ecss-stylesheet-p stylesheet)
    (signal 'wrong-type-argument (list 'ecss-stylesheet-p stylesheet)))
  stylesheet)

(defun ecss--copy-rule (rule)
  "Return a defensive copy of RULE."
  (let ((copy (copy-ecss-rule rule)))
    (setf (ecss-rule-selector copy)
          (ecss--copy-boundary-data (ecss-rule-selector rule))
          (ecss-rule-declarations copy)
          (ecss--copy-boundary-data (ecss-rule-declarations rule))
          (ecss-rule-layer copy)
          (ecss--copy-boundary-data (ecss-rule-layer rule))
          (ecss-rule-scope copy)
          (ecss--copy-boundary-data (ecss-rule-scope rule)))
    copy))

(defun ecss-stylesheet-rules (stylesheet)
  "Return defensive rule copies from STYLESHEET."
  (ecss--stylesheet-check stylesheet)
  (mapcar #'ecss--copy-rule (ecss--stylesheet-rules stylesheet)))

(defun ecss--origin-layers (stylesheet origin)
  "Return internal STYLESHEET layer order for ORIGIN."
  (cdr (assq origin (ecss--stylesheet-layers stylesheet))))

(defun ecss--set-origin-layers (stylesheet origin layers)
  "Set STYLESHEET ORIGIN order to LAYERS."
  (if-let* ((cell (assq origin (ecss--stylesheet-layers stylesheet))))
      (setcdr cell layers)
    (setf (ecss--stylesheet-layers stylesheet)
          (append (ecss--stylesheet-layers stylesheet)
                  (list (cons origin layers))))))

(defun ecss--validate-origin (origin)
  "Return ORIGIN when it is a standard cascade origin."
  (unless (memq origin ecss--origins)
    (signal 'ecss-invalid-rule (list :origin origin)))
  origin)

(defun ecss-stylesheet-layers (stylesheet &optional origin)
  "Return STYLESHEET layers for ORIGIN in declared order.
ORIGIN defaults to `author'."
  (ecss--stylesheet-check stylesheet)
  (ecss--copy-boundary-data
   (ecss--origin-layers
    stylesheet (ecss--validate-origin (or origin 'author)))))

(defun ecss-stylesheet-clear (stylesheet)
  "Remove all rules and layers from STYLESHEET."
  (ecss--stylesheet-check stylesheet)
  (setf (ecss--stylesheet-rules stylesheet) nil
        (ecss--stylesheet-rules-tail stylesheet) nil
        (ecss--stylesheet-layers stylesheet) nil
        (ecss--stylesheet-source-order stylesheet) 0
        (ecss--stylesheet-index stylesheet) nil)
  stylesheet)

(defun ecss-stylesheet-declare-layers (stylesheet layers &optional origin)
  "Append unseen LAYERS to STYLESHEET for ORIGIN and return their order.
ORIGIN defaults to `author'."
  (ecss--stylesheet-check stylesheet)
  (setq origin (ecss--validate-origin (or origin 'author)))
  (unless (and (proper-list-p layers) (cl-every (lambda (layer) layer) layers))
    (signal 'ecss-invalid-rule (list :layers layers)))
  (let ((result (ecss--copy-boundary-data
                 (ecss--origin-layers stylesheet origin))))
    (dolist (layer layers)
      (unless (member layer result)
        (setq result
              (append result (list (ecss--copy-boundary-data layer))))))
    (ecss--set-origin-layers stylesheet origin result)
    (ecss--copy-boundary-data result)))

(defun ecss--prospective-layer-rank (stylesheet origin layer)
  "Return ORIGIN LAYER rank in STYLESHEET without mutation."
  (when layer
    (let ((layers (ecss--origin-layers stylesheet origin)))
      (or (cl-position layer layers :test #'equal) (length layers)))))

(defun ecss--commit-rule (stylesheet rule layer)
  "Commit RULE and optional new LAYER to STYLESHEET."
  (let* ((origin (ecss-rule-origin rule))
         (layers (ecss--origin-layers stylesheet origin)))
    (when (and layer (not (member layer layers)))
      (ecss--set-origin-layers
       stylesheet origin
       (append layers (list (ecss--copy-boundary-data layer))))))
  (let ((cell (list rule)))
    (if-let* ((tail (ecss--stylesheet-rules-tail stylesheet)))
        (setcdr tail cell)
      (setf (ecss--stylesheet-rules stylesheet) cell))
    (setf (ecss--stylesheet-rules-tail stylesheet) cell
          (ecss--stylesheet-source-order stylesheet)
          (ecss-rule-source-order rule)
          (ecss--stylesheet-index stylesheet) nil)))

;;;###autoload
(cl-defun ecss-stylesheet-add-rule
    (stylesheet schemas selector declarations
                &key (origin 'author) layer scope)
  "Add SELECTOR and DECLARATIONS to STYLESHEET using SCHEMAS.
ORIGIN defaults to `author'.  LAYER follows declaration order.  SCOPE is an
optional selector limiting the rule to a matching subject or ancestor."
  (ecss--stylesheet-check stylesheet)
  (ecss--schema-set-check schemas)
  (let* ((selector (ecss-selector-normalize selector))
         (scope (and scope (ecss-selector-normalize scope)))
         (origin (ecss--validate-origin origin))
         (expanded (ecss-expand-declarations schemas declarations))
         (source-order (1+ (ecss--stylesheet-source-order stylesheet)))
         (rule (ecss--make-rule
                :selector selector :declarations expanded
                :origin origin :layer (ecss--copy-boundary-data layer)
                :layer-rank (ecss--prospective-layer-rank
                             stylesheet origin layer)
                :scope scope :source-order source-order)))
    (ecss--commit-rule stylesheet rule layer)
    (ecss--copy-rule rule)))

(defun ecss--stylesheet-compiled-index (stylesheet)
  "Return cached compiled rule index for STYLESHEET, building on demand."
  (or (ecss--stylesheet-index stylesheet)
      (let ((index (ecss--build-rule-index
                    (ecss--stylesheet-rules stylesheet))))
        (setf (ecss--stylesheet-index stylesheet) index)
        index)))

(defun ecss--preanchor-rule (rule)
  "Return a copy of RULE with its selector pre-anchored for a mounted scope."
  (let ((copy (copy-ecss-rule rule))
        (anchored (ecss--scope-selector (ecss-rule-selector rule))))
    (ecss--mark-selector-valid anchored)
    (when (ecss-rule-scope copy)
      (ecss--mark-selector-valid (ecss-rule-scope copy)))
    (setf (ecss-rule-selector copy) anchored)
    copy))

(cl-defun ecss-scope-create (root stylesheet &key parent (subjects t))
  "Mount a snapshot of STYLESHEET at ROOT with optional PARENT scope.
SUBJECTS is t for all descendants, or a proper list of eligible subject
identities compared with `eq'.  The list is snapshotted; nil selects none.
Ordinary selector branches address strict descendants; `&' addresses ROOT.
Membership restricts declaration targets, not structural selector traversal
or inherited values.  Listed subjects must still lie within ROOT's tree.
Hosts retain ownership of subject identities and their adapter tree."
  (unless (and root (ecss-stylesheet-p stylesheet))
    (signal 'wrong-type-argument (list 'ecss-scope-create root stylesheet)))
  (when (and parent (not (ecss-scope-p parent)))
    (signal 'wrong-type-argument (list 'ecss-scope-p parent)))
  (unless (or (eq subjects t) (proper-list-p subjects))
    (signal 'wrong-type-argument (list 'listp subjects)))
  ;; Freeze the stylesheet snapshot and compile pre-anchored rule buckets once
  ;; at mount time so later mutations of the caller's builder cannot change a
  ;; mounted scope and cascades never re-clone or linearly scan all rules.
  (let* ((frozen-rules (mapcar #'ecss--copy-rule
                               (ecss--stylesheet-rules stylesheet)))
         (snapshot (ecss--make-stylesheet
                    :rules frozen-rules
                    :rules-tail (last frozen-rules)
                    :layers (ecss--copy-boundary-data
                             (ecss--stylesheet-layers stylesheet))
                    :source-order (ecss--stylesheet-source-order stylesheet)
                    :index nil))
         (anchored-rules (mapcar #'ecss--preanchor-rule frozen-rules))
         (compiled-index (ecss--build-rule-index anchored-rules)))
    (ecss--make-scope
     :root root :stylesheet snapshot :parent parent
     :subjects (unless (eq subjects t)
                 (let ((members (make-hash-table :test #'eq)))
                   (dolist (subject subjects) (puthash subject t members))
                   members))
     :compiled-index compiled-index)))

(defun ecss--validate-rule-declarations (schemas rule)
  "Validate canonical declarations in RULE against SCHEMAS."
  (unless (ecss--declaration-list-p (ecss-rule-declarations rule))
    (signal 'ecss-invalid-rule (list :declarations rule)))
  (cl-loop for (property _value) on (ecss-rule-declarations rule) by #'cddr
           do (ecss--validate-declaration-property schemas property)
           for schema = (ecss--schema-for schemas property)
           when (and schema (ecss-property-schema-shorthand schema))
           do (signal 'ecss-invalid-rule (list :shorthand-snapshot property))))

(defun ecss--validate-rule-snapshot (schemas rule)
  "Return RULE after validating it against SCHEMAS."
  (unless (ecss-rule-p rule)
    (signal 'ecss-invalid-rule (list :rule rule)))
  (ecss--validate-selector (ecss-rule-selector rule))
  (when (ecss-rule-scope rule)
    (ecss--validate-selector (ecss-rule-scope rule)))
  (ecss--validate-origin (ecss-rule-origin rule))
  (unless (natnump (ecss-rule-source-order rule))
    (signal 'ecss-invalid-rule (list :source-order rule)))
  (ecss--validate-rule-declarations schemas rule)
  rule)

(provide 'ecss-stylesheet)
;;; ecss-stylesheet.el ends here
