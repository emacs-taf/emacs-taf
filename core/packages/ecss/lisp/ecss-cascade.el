;;; ecss-cascade.el --- Pure CSS cascade computation -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module computes cascade candidates, inheritance, CSS-wide values,
;; custom properties, and vectorized `ecss-computed-style' results.  All
;; computation is independent of buffers, text properties, and Ebox.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ecss-selector)
(require 'ecss-schema)
(require 'ecss-stylesheet)
(require 'ecss-computed)

(defconst ecss--empty-custom-tables
  (cons (make-hash-table :test #'eq :size 1)
        (make-hash-table :test #'eq :size 1))
  "Read-only empty `(RAW . RESOLVED)' custom-property table pair.")

(defun ecss--subject-document-root (subject adapter)
  "Return the outermost parent of SUBJECT through ADAPTER."
  (let ((root subject) parent)
    (while (setq parent (ecss--subject-parent root adapter))
      (setq root parent))
    root))

(defun ecss--mount-distance (subject scope-root adapter)
  "Return ancestor distance from SUBJECT to SCOPE-ROOT through ADAPTER, or nil."
  (cl-loop for current = subject then (ecss--subject-parent current adapter)
           for distance from 0
           while current
           when (eq current scope-root) return distance))

(defun ecss--scoped-adapter (adapter scope-root)
  "Return ADAPTER with parent traversal bounded at SCOPE-ROOT."
  (let ((copy (copy-ecss-subject-adapter adapter))
        (parent (ecss-subject-adapter-parent adapter)))
    (setf (ecss-subject-adapter-parent copy)
          (lambda (node)
            (unless (eq node scope-root)
              (funcall parent node))))
    copy))

(defun ecss--scope-bounded-adapter (scope adapter)
  "Return cached scoped adapter for mounted SCOPE and ADAPTER."
  (let ((cached (ecss-scope-adapter-cache scope)))
    (if (and cached (eq (car cached) adapter))
        (cdr cached)
      (let ((bounded (ecss--scoped-adapter adapter (ecss-scope-root scope))))
        (setf (ecss-scope-adapter-cache scope) (cons adapter bounded))
        bounded))))

(defun ecss--scope-distance (scope subject adapter)
  "Return SUBJECT distance to matching SCOPE through ADAPTER, or nil."
  (cl-loop for current = subject then (ecss--subject-parent current adapter)
           for distance from 0 while current
           when (ecss--selector-match-valid scope current adapter)
           return distance))

(defun ecss--rule-match-facts (rule subject adapter)
  "Return RULE match facts for SUBJECT through ADAPTER, or nil."
  (when-let* ((specificity
               (ecss--selector-matched-specificity-valid
                (ecss-rule-selector rule) subject adapter)))
    (let ((scope (ecss-rule-scope rule)))
      (if (null scope)
          (cons specificity nil)
        (when-let* ((distance (ecss--scope-distance scope subject adapter)))
          (cons specificity distance))))))

(defun ecss--candidate-from-rule
    (rule property value specificity distance declaration-order offset)
  "Create a candidate from RULE, PROPERTY, and VALUE.
SPECIFICITY, DISTANCE, DECLARATION-ORDER, and source-order OFFSET provide
the match precedence facts."
  (pcase-let ((`(,raw . ,important) (ecss--unwrap-important value)))
    (ecss--make-candidate
     :property property :value raw
     :origin (ecss-rule-origin rule)
     :important important :inline nil :layer (ecss-rule-layer rule)
     :layer-rank (ecss-rule-layer-rank rule) :specificity specificity
     :scope-distance distance
     :source-order (+ (ecss-rule-source-order rule) offset)
     :declaration-order declaration-order
     :selector (ecss-rule-selector rule))))

(defun ecss--match-rule-candidates
    (rule subject adapter &optional mount-distance offset)
  "Return candidates from validated RULE for SUBJECT through ADAPTER.
MOUNT-DISTANCE adds mounted-scope proximity; OFFSET shifts source order."
  (when-let* ((facts (ecss--rule-match-facts rule subject adapter)))
    (let* ((specificity (car facts))
           (rule-distance (cdr facts))
           (distance (cond ((and mount-distance rule-distance)
                            (+ mount-distance rule-distance))
                           (mount-distance mount-distance)
                           (rule-distance rule-distance)
                           (t most-positive-fixnum)))
           (order-offset (or offset 0)))
      (cl-loop for (property value) on (ecss-rule-declarations rule) by #'cddr
               for declaration-order from 0
               collect (ecss--candidate-from-rule
                        rule property value specificity distance
                        declaration-order order-offset)))))

(defun ecss--collect-indexed-candidates
    (index subject adapter scope-root mount-distance offset)
  "Collect candidates from rule INDEX for SUBJECT through ADAPTER.
SCOPE-ROOT and MOUNT-DISTANCE apply mounted-scope semantics; OFFSET shifts
rule source order."
  (let ((buckets (ecss--rule-index-buckets index subject adapter scope-root)))
    (when buckets
      (let ((seen (and (cdr buckets)
                       (ecss--rule-index-has-multi-p index)
                       (make-hash-table :test #'eq)))
            result)
        (dolist (bucket buckets)
          (dolist (rule bucket)
            (when (or (null seen)
                      (unless (gethash rule seen)
                        (puthash rule t seen)
                        t))
              (when-let* ((cands (ecss--match-rule-candidates
                                  rule subject adapter
                                  mount-distance offset)))
                (setq result (nconc result cands))))))
        result))))

(defun ecss--max-source-order (rules)
  "Return greatest source order in RULES."
  (cl-loop for rule in rules maximize (ecss-rule-source-order rule) into value
           finally return (or value 0)))

(defun ecss--inline-candidates (schemas declarations source-order)
  "Return inline candidates from DECLARATIONS using SCHEMAS and SOURCE-ORDER."
  (when declarations
    (cl-loop for (property value)
             on (ecss-expand-declarations schemas declarations) by #'cddr
             for declaration-order from 0
             collect
             (pcase-let ((`(,raw . ,important) (ecss--unwrap-important value)))
               (ecss--make-candidate
                :property property :value raw
                :origin 'author
                :important important :inline t :layer nil :layer-rank nil
                :specificity '(0 0 0)
                :scope-distance most-positive-fixnum
                :source-order source-order :declaration-order declaration-order
                :selector :inline)))))

(defun ecss--collect-scope-candidates (scopes subject adapter offset)
  "Collect candidates from SCOPES for SUBJECT through ADAPTER at OFFSET.
Return `(CANDIDATES . NEXT-OFFSET)'."
  (let (result)
    (dolist (scope scopes (cons result offset))
      (let* ((index (ecss-scope-compiled-index scope))
             (subjects (ecss-scope-subjects scope))
             (scope-root (ecss-scope-root scope)))
        (when (or (null subjects) (gethash subject subjects))
          (when-let* ((mount-distance
                       (ecss--mount-distance subject scope-root adapter)))
            (let ((ecss--scope-root scope-root)
                  (scoped-adapter (ecss--scope-bounded-adapter scope adapter)))
              (when-let* ((cands (ecss--collect-indexed-candidates
                                  index subject scoped-adapter
                                  scope-root mount-distance offset)))
                (setq result (nconc result cands))))))
        (cl-incf offset (1+ (ecss--rule-index-max-source-order index)))))))

(defun ecss--collect-candidates
    (schemas subject adapter declarations stylesheet rules &optional scopes)
  "Collect candidates for SUBJECT from STYLESHEET, RULES, SCOPES, DECLARATIONS.
SCHEMAS validates inline declarations and ADAPTER exposes SUBJECT."
  (let* ((sheet-index (and stylesheet
                           (ecss--stylesheet-compiled-index stylesheet)))
         (base-max-order (cond (sheet-index
                                (ecss--rule-index-max-source-order sheet-index))
                               (rules (ecss--max-source-order rules))
                               (t 0)))
         (offset (1+ base-max-order))
         (ecss--document-root
          (when (or sheet-index rules scopes)
            (ecss--subject-document-root subject adapter)))
         (ecss--scope-root nil)
         (base-cands
          (cond
           (sheet-index
            (ecss--collect-indexed-candidates
             sheet-index subject adapter nil nil 0))
           (rules
            (cl-loop for rule in rules
                     append (ecss--match-rule-candidates
                             rule subject adapter nil 0)))))
         (scope-result
          (when scopes
            (ecss--collect-scope-candidates scopes subject adapter offset)))
         (scope-cands (car scope-result))
         (inline-offset (if scope-result (cdr scope-result) offset))
         (inline-cands
          (ecss--inline-candidates schemas declarations inline-offset)))
    (nconc base-cands scope-cands inline-cands)))

(defun ecss--group-candidates (candidates)
  "Group and sort CANDIDATES by property, or return nil when empty."
  (when candidates
    (let ((table (make-hash-table :test #'eq)))
      (dolist (candidate candidates)
        (let ((property (ecss--candidate-property candidate)))
          (puthash property (cons candidate (gethash property table)) table)))
      (maphash (lambda (property values)
                 (when (cdr values)
                   (puthash property
                            (sort values #'ecss--candidate-higher-p) table)))
               table)
      table)))

(defun ecss--skip-reverted-origin (candidates winner)
  "Remove WINNER origin from CANDIDATES."
  (seq-remove
   (lambda (candidate)
     (eq (ecss--candidate-origin candidate)
         (ecss--candidate-origin winner)))
   candidates))

(defun ecss--skip-reverted-layer (candidates winner)
  "Remove WINNER origin and layer from CANDIDATES.
Inline declarations occupy a layer distinct from unlayered author rules."
  (let ((origin (ecss--candidate-origin winner))
        (inline (and (ecss--candidate-inline winner) t))
        (layer (ecss--candidate-layer winner)))
    (seq-remove
     (lambda (candidate)
       (and (eq (ecss--candidate-origin candidate) origin)
            (eq (and (ecss--candidate-inline candidate) t) inline)
            (equal (ecss--candidate-layer candidate) layer)))
     candidates)))

(defun ecss--resolve-source (value property subject resolver)
  "Resolve VALUE for PROPERTY and SUBJECT only through explicit RESOLVER."
  (if resolver
      (ecss--copy-boundary-data
       (funcall resolver (ecss--copy-boundary-data value) property subject))
    value))

(defun ecss--parent-custom-properties (parent-style)
  "Return custom properties from PARENT-STYLE."
  (when (ecss-computed-style-p parent-style)
    (ecss--computed-style-custom-properties parent-style)))

(defun ecss--parent-lookup (parent-style schemas property slot)
  "Look up PROPERTY (at SLOT in SCHEMAS) inside PARENT-STYLE.
Return `(VALUE . inherit)' when present, or nil when absent."
  (cond
   ((null parent-style) nil)
   ((ecss-computed-style-p parent-style)
    (if (eq (ecss--computed-style-schemas parent-style) schemas)
        (let ((val (aref (ecss--computed-style-values parent-style) slot)))
          (unless (eq val ecss--absent)
            (cons val 'inherit)))
      (let* ((p-schemas (ecss--computed-style-schemas parent-style))
             (p-slot (gethash property
                              (ecss--schema-set-slot-map p-schemas))))
        (if p-slot
            (let ((val (aref (ecss--computed-style-values parent-style) p-slot)))
              (unless (eq val ecss--absent)
                (cons val 'inherit)))
          (when-let* ((extra (ecss--computed-style-extra-values parent-style))
                      (cell (plist-member extra property)))
            (cons (cadr cell) 'inherit))))))
   ((listp parent-style)
    (when-let* ((cell (plist-member parent-style property)))
      (cons (ecss--copy-boundary-data (cadr cell)) 'inherit)))))

(defun ecss--parent-property-active-p (parent-style schemas property slot)
  "Return non-nil when PARENT-STYLE supplies PROPERTY at SLOT in SCHEMAS."
  (cond
   ((null parent-style) nil)
   ((ecss-computed-style-p parent-style)
    (if (eq (ecss--computed-style-schemas parent-style) schemas)
        (aref (ecss--computed-style-active-mask parent-style) slot)
      (let* ((p-schemas (ecss--computed-style-schemas parent-style))
             (p-slot (gethash property
                              (ecss--schema-set-slot-map p-schemas))))
        (if p-slot
            (aref (ecss--computed-style-active-mask parent-style) p-slot)
          (and (memq property (ecss--computed-style-active-list parent-style))
               t)))))
   ((listp parent-style) (and (plist-member parent-style property) t))))

(defun ecss--property-default (schema slot schemas parent-style)
  "Return default value and source for SCHEMA at SLOT in SCHEMAS.
PARENT-STYLE supplies inherited values when SCHEMA inherits."
  (or (and (ecss-property-schema-inherits schema)
           (ecss--parent-lookup
            parent-style schemas (ecss-property-schema-id schema) slot))
      (cons (ecss-property-schema-initial schema) 'initial)))

(defun ecss--wide-default (wide schema slot schemas parent-style)
  "Resolve non-revert WIDE value for SCHEMA at SLOT in SCHEMAS.
PARENT-STYLE supplies inherited values when needed."
  (pcase (ecss--wide-kind wide)
    ('initial (cons (ecss-property-schema-initial schema) 'initial))
    ('inherit
     (or (ecss--parent-lookup
          parent-style schemas (ecss-property-schema-id schema) slot)
         (cons (ecss-property-schema-initial schema) 'initial)))
    ('unset (if (ecss-property-schema-inherits schema)
                (or (ecss--parent-lookup
                     parent-style schemas
                     (ecss-property-schema-id schema) slot)
                    (cons (ecss-property-schema-initial schema) 'initial))
              (cons (ecss-property-schema-initial schema) 'initial)))))

(defun ecss--candidate-provenance (candidate &rest extra)
  "Return public provenance for CANDIDATE followed by EXTRA facts."
  (append
   (if candidate
       (list :source 'declaration
             :selector (ecss--copy-boundary-data
                        (ecss--candidate-selector candidate))
             :origin (ecss--candidate-origin candidate)
             :important (and (ecss--candidate-important candidate) t)
             :inline (and (ecss--candidate-inline candidate) t)
             :layer (ecss--copy-boundary-data
                     (ecss--candidate-layer candidate))
             :specificity (copy-sequence
                           (ecss--candidate-specificity candidate))
             :scope-distance (ecss--candidate-scope-distance candidate)
             :source-order (ecss--candidate-source-order candidate)
             :declaration-order (ecss--candidate-declaration-order candidate))
     '(:source initial :origin ua))
   extra))

(defun ecss--select-custom-candidate
    (candidates inherited property subject resolver)
  "Select custom PROPERTY from CANDIDATES and INHERITED values."
  (let ((remaining candidates) selected winner done)
    (while (and remaining (not done))
      (setq winner (pop remaining))
      (let ((value (ecss--resolve-source
                    (ecss--candidate-value winner) property subject resolver)))
        (if (not (ecss--wide-p value))
            (setq selected value done t)
          (pcase (ecss--wide-kind value)
            ('revert (setq remaining
                           (ecss--skip-reverted-origin remaining winner)))
            ('revert-layer (setq remaining
                                 (ecss--skip-reverted-layer remaining winner)))
            ((or 'inherit 'unset)
             (setq selected (gethash property inherited ecss--absent)
                   done t))
            ('initial (setq selected ecss--absent done t))))))
    (unless done
      (setq selected (gethash property inherited ecss--absent)
            winner nil))
    (cons selected winner)))

(defun ecss--custom-candidate-properties (candidate-table)
  "Return custom property keys from CANDIDATE-TABLE in stable order."
  (when candidate-table
    (let (properties)
      (maphash (lambda (property _candidates)
                 (when (ecss--custom-property-p property)
                   (push property properties)))
               candidate-table)
      (sort properties
            (lambda (left right)
              (string< (symbol-name left) (symbol-name right)))))))

(defun ecss--custom-raw-table
    (candidate-table parent-style subject resolver provenance-p)
  "Build raw custom properties from CANDIDATE-TABLE.
PARENT-STYLE supplies inheritance.  SUBJECT and RESOLVER handle explicit value
sources.  Retain winner facts when PROVENANCE-P is non-nil."
  (let ((parent-custom (ecss--parent-custom-properties parent-style))
        (custom-props (ecss--custom-candidate-properties candidate-table)))
    (if (and (null parent-custom) (null custom-props))
        (list nil nil)
      (let ((table (make-hash-table :test #'eq)) provenance)
        (cl-loop for (property value) on parent-custom by #'cddr
                 do (puthash property (ecss--copy-boundary-data value) table)
                 when provenance-p
                 do (setq provenance
                          (plist-put provenance property '(:source inherit))))
        (dolist (property custom-props)
          (pcase-let ((`(,value . ,winner)
                       (ecss--select-custom-candidate
                        (gethash property candidate-table) table property
                        subject resolver)))
            (if (eq value ecss--absent)
                (remhash property table)
              (puthash property value table))
            (when provenance-p
              (setq provenance
                    (plist-put provenance property
                               (cond (winner (ecss--candidate-provenance winner))
                                     ((eq value ecss--absent)
                                      '(:source initial :origin ua))
                                     (t '(:source inherit))))))))
        (list table provenance)))))

(defun ecss--record-cycle-path (path diagnostics)
  "Record custom property cycle PATH in DIAGNOSTICS."
  (let ((entry (list :type 'variable-cycle :path path)))
    (unless (member entry (car diagnostics))
      (push entry (car diagnostics)))))

(defun ecss--collect-var-deps (value raw acc)
  "Push custom property names referenced in VALUE present in RAW onto ACC."
  (cond
   ((ecss--var-ref-p value)
    (let ((target (ecss--var-ref-name value)))
      (when (and (not (eq (gethash target raw ecss--absent) ecss--absent))
                 (not (memq target acc)))
        (push target acc)))
    (if (ecss--var-ref-fallback-present-p value)
        (ecss--collect-var-deps (ecss--var-ref-fallback value) raw acc)
      acc))
   ((consp value)
    (ecss--collect-var-deps
     (cdr value) raw (ecss--collect-var-deps (car value) raw acc)))
   ((vectorp value)
    (dotimes (i (length value))
      (setq acc (ecss--collect-var-deps (aref value i) raw acc)))
    acc)
   (t acc)))

(defun ecss--cycle-path-in-scc (start scc deps)
  "Return a deterministic cycle path starting and ending at START in SCC.
DEPS maps custom properties to their outgoing dependency lists."
  (if (memq start (gethash start deps))
      (list start start)
    (let ((queue (list (list start)))
          (visited (make-hash-table :test #'eq))
          found)
      (puthash start t visited)
      (while (and queue (null found))
        (let* ((path (pop queue))
               (node (car path)))
          (dolist (next (gethash node deps))
            (when (and (null found) (memq next scc))
              (cond
               ((eq next start)
                (setq found (nreverse (cons start path))))
               ((not (gethash next visited))
                (puthash next t visited)
                (setq queue (nconc queue (list (cons next path))))))))))
      found)))

(defun ecss--find-cyclic-sccs (names deps)
  "Return sorted cyclic strongly connected components over NAMES and DEPS."
  (let ((next-index 0)
        (indices (make-hash-table :test #'eq))
        (lowlinks (make-hash-table :test #'eq))
        (on-stack (make-hash-table :test #'eq))
        stack cyclic)
    (cl-labels
        ((visit (v)
           (puthash v next-index indices)
           (puthash v next-index lowlinks)
           (cl-incf next-index)
           (push v stack)
           (puthash v t on-stack)
           (dolist (w (gethash v deps))
             (cond
              ((null (gethash w indices))
               (visit w)
               (puthash v (min (gethash v lowlinks) (gethash w lowlinks))
                        lowlinks))
              ((gethash w on-stack)
               (puthash v (min (gethash v lowlinks) (gethash w indices))
                        lowlinks))))
           (when (= (gethash v lowlinks) (gethash v indices))
             (let (scc done)
               (while (not done)
                 (let ((w (pop stack)))
                   (remhash w on-stack)
                   (push w scc)
                   (when (eq w v) (setq done t))))
               (when (or (cdr scc) (memq v (gethash v deps)))
                 (push (sort scc (lambda (a b)
                                   (string< (symbol-name a) (symbol-name b))))
                       cyclic))))))
      (dolist (name names)
        (unless (gethash name indices)
          (visit name))))
    (sort cyclic (lambda (a b)
                   (string< (symbol-name (car a)) (symbol-name (car b)))))))

(defun ecss--mark-custom-property-cycles (names raw resolved diagnostics)
  "Mark cyclic custom properties in NAMES invalid in RESOLVED.
RAW holds raw custom property values; DIAGNOSTICS records detected cycles."
  (let (deps)
    (dolist (name names)
      (when-let* ((refs (nreverse
                         (ecss--collect-var-deps (gethash name raw) raw nil))))
        (unless deps (setq deps (make-hash-table :test #'eq)))
        (puthash name refs deps)))
    (when deps
      (dolist (scc (ecss--find-cyclic-sccs names deps))
        (dolist (member scc)
          (puthash member ecss--invalid resolved))
        (ecss--record-cycle-path
         (ecss--cycle-path-in-scc (car scc) scc deps) diagnostics)))))

(defun ecss--resolve-var-fallback
    (reference raw resolved stack diagnostics)
  "Resolve REFERENCE fallback using RAW, RESOLVED, STACK, and DIAGNOSTICS."
  (if (ecss--var-ref-fallback-present-p reference)
      (ecss--resolve-variable-value
       (ecss--var-ref-fallback reference) raw resolved stack diagnostics)
    ecss--invalid))

(defun ecss--resolve-custom-property
    (name raw resolved stack diagnostics)
  "Resolve custom property NAME using RAW, RESOLVED, STACK, and DIAGNOSTICS."
  (let ((memo (gethash name resolved ecss--absent)))
    (cond ((not (eq memo ecss--absent)) memo)
          ((memq name stack)
           (ecss--record-cycle-path (reverse (cons name stack)) diagnostics)
           ecss--invalid)
          (t
           (let ((value (gethash name raw ecss--absent)))
             (if (eq value ecss--absent)
                 ecss--invalid
               (let ((answer (ecss--resolve-variable-value
                              value raw resolved (cons name stack)
                              diagnostics)))
                 (puthash name answer resolved)
                 answer)))))))

(defun ecss--resolve-compound-value
    (value raw resolved stack diagnostics)
  "Resolve custom references recursively inside VALUE.
RAW and RESOLVED are custom-property tables.  STACK detects cycles and
DIAGNOSTICS records them."
  (cond ((or (symbolp value) (numberp value) (stringp value) (functionp value))
         value)
        ((vectorp value)
         (let ((items (mapcar
                       (lambda (item)
                         (ecss--resolve-variable-value
                          item raw resolved stack diagnostics))
                       (append value nil))))
           (if (memq ecss--invalid items) ecss--invalid (vconcat items))))
        ((consp value)
         (let ((car-value (ecss--resolve-variable-value
                           (car value) raw resolved stack diagnostics))
               (cdr-value (ecss--resolve-variable-value
                           (cdr value) raw resolved stack diagnostics)))
           (if (or (eq car-value ecss--invalid)
                   (eq cdr-value ecss--invalid))
               ecss--invalid
             (cons car-value cdr-value))))
        (t value)))

(defun ecss--resolve-variable-value
    (value raw resolved stack diagnostics)
  "Resolve custom references in VALUE using RAW and RESOLVED tables.
STACK detects cycles and DIAGNOSTICS records them."
  (if (not (ecss--var-ref-p value))
      (ecss--resolve-compound-value value raw resolved stack diagnostics)
    (let ((answer (ecss--resolve-custom-property
                   (ecss--var-ref-name value) raw resolved stack diagnostics)))
      (if (eq answer ecss--invalid)
          (ecss--resolve-var-fallback
           value raw resolved stack diagnostics)
        answer))))

(defun ecss--resolved-custom-properties (raw diagnostics)
  "Return resolved custom properties from RAW with DIAGNOSTICS."
  (when raw
    (let ((resolved (make-hash-table :test #'eq)) names result)
      (maphash (lambda (name _value) (push name names)) raw)
      (setq names (sort names
                        (lambda (left right)
                          (string< (symbol-name left) (symbol-name right)))))
      (ecss--mark-custom-property-cycles names raw resolved diagnostics)
      (dolist (name names)
        (let ((value (ecss--resolve-custom-property
                      name raw resolved nil diagnostics)))
          (unless (eq value ecss--invalid)
            (push name result)
            (push value result))))
      (nreverse result))))

(defun ecss--custom-value-tables (custom)
  "Build RAW and RESOLVED tables from computed CUSTOM properties."
  (if (null custom)
      ecss--empty-custom-tables
    (let ((raw (make-hash-table :test #'eq))
          (resolved (make-hash-table :test #'eq)))
      (cl-loop for (name value) on custom by #'cddr
               do (puthash name value raw)
               do (puthash name value resolved))
      (cons raw resolved))))

(defun ecss--resolve-property-value
    (value schema slot schemas parent-style custom-tables diagnostics)
  "Resolve VALUE for SCHEMA at SLOT using PARENT-STYLE and CUSTOM-TABLES.
SCHEMAS supplies slot metadata and DIAGNOSTICS records variable cycles."
  (if (and (ecss--wide-p value)
           (memq (ecss--wide-kind value) '(initial inherit unset)))
      (ecss--wide-default value schema slot schemas parent-style)
    (pcase-let ((`(,raw . ,resolved) custom-tables))
      (cons (ecss--resolve-variable-value
             value raw resolved nil diagnostics)
            'declaration))))

(defun ecss--normalize-property-value (schema value)
  "Normalize and validate VALUE for SCHEMA, or return invalid sentinel."
  (if (eq value ecss--invalid)
      value
    (let ((normalized
           (funcall (ecss-property-schema-normalizer schema)
                    (ecss--copy-boundary-data value))))
      (if (funcall (ecss-property-schema-validator schema) normalized)
          (ecss--copy-boundary-data normalized)
        ecss--invalid))))

(defun ecss--compute-candidate-value
    (schema slot schemas source parent-style custom-tables diagnostics)
  "Resolve SOURCE for SCHEMA at SLOT in SCHEMAS.
PARENT-STYLE and CUSTOM-TABLES supply inherited values, and DIAGNOSTICS
records variable failures."
  (let* ((resolved (ecss--resolve-property-value
                    source schema slot schemas parent-style
                    custom-tables diagnostics)))
    (cons (if (eq (cdr resolved) 'declaration)
              (ecss--normalize-property-value schema (car resolved))
            (ecss--copy-boundary-data (car resolved)))
          (cdr resolved))))

(defun ecss--resolve-property-candidates
    (schema slot schemas candidates parent-style custom-tables
            subject resolver diagnostics)
  "Resolve SCHEMA at SLOT in SCHEMAS from ordered CANDIDATES.
PARENT-STYLE and CUSTOM-TABLES supply inherited values.  SUBJECT and RESOLVER
handle explicit sources, and DIAGNOSTICS records variable failures."
  (let ((remaining candidates) winner resolved)
    (while (and remaining (null winner))
      (let* ((candidate (pop remaining))
             (raw (ecss--resolve-source
                   (ecss--candidate-value candidate)
                   (ecss-property-schema-id schema) subject resolver)))
        (cond ((and (ecss--wide-p raw) (eq (ecss--wide-kind raw) 'revert))
               (setq remaining (ecss--skip-reverted-origin
                                remaining candidate)))
              ((and (ecss--wide-p raw)
                    (eq (ecss--wide-kind raw) 'revert-layer))
               (setq remaining (ecss--skip-reverted-layer
                                remaining candidate)))
              (t
               (setq winner candidate
                     resolved
                     (ecss--compute-candidate-value
                      schema slot schemas raw parent-style custom-tables
                      diagnostics))))))
    (let* ((invalid (and winner (eq (car resolved) ecss--invalid)))
           (final (if (or (null winner) invalid)
                      (ecss--property-default schema slot schemas parent-style)
                    resolved)))
      (list (car final) winner invalid (cdr final)))))

(defun ecss--property-provenance (winner invalid source)
  "Return provenance from WINNER, INVALID state, and fallback SOURCE."
  (if winner
      (ecss--candidate-provenance
       winner :valid (not invalid)
       :value-source source
       :fallback (and invalid source))
    (list :source source :origin (if (eq source 'initial) 'ua 'inherit))))

(defun ecss--compute-property-values
    (schemas table parent-style custom-tables subject resolver diagnostics
             provenance-p)
  "Compute SCHEMAS property values from candidate TABLE into slot vectors.
PARENT-STYLE and CUSTOM-TABLES supply inherited values.  SUBJECT and RESOLVER
handle explicit sources.  DIAGNOSTICS records failures; PROVENANCE-P retains
facts."
  (let* ((slot-order (ecss--schema-set-slot-order schemas))
         (slot-schemas (ecss--schema-set-slot-schemas schemas))
         (count (length slot-order))
         (values (make-vector count nil))
         (active-mask (make-bool-vector count nil))
         (specified-mask (make-bool-vector count nil))
         (winners (make-vector count nil))
         (same-parent-p (and (ecss-computed-style-p parent-style)
                             (eq (ecss--computed-style-schemas parent-style)
                                 schemas)))
         (parent-values (and same-parent-p
                             (ecss--computed-style-values parent-style)))
         (parent-active (and same-parent-p
                             (ecss--computed-style-active-mask parent-style)))
         provenance)
    (dotimes (slot count)
      (let* ((property (aref slot-order slot))
             (schema (aref slot-schemas slot))
             (cands (and table (gethash property table))))
        (if (null cands)
            (cond
             ((null parent-style)
              (aset values slot (ecss-property-schema-initial schema))
              (when provenance-p
                (push property provenance)
                (push '(:source initial :origin ua) provenance)))
             (same-parent-p
              (if (ecss-property-schema-inherits schema)
                  (let ((pval (aref parent-values slot)))
                    (if (not (eq pval ecss--absent))
                        (progn
                          (aset values slot pval)
                          (when (aref parent-active slot)
                            (aset active-mask slot t))
                          (when provenance-p
                            (push property provenance)
                            (push '(:source inherit :origin inherit)
                                  provenance)))
                      (aset values slot (ecss-property-schema-initial schema))
                      (when provenance-p
                        (push property provenance)
                        (push '(:source initial :origin ua) provenance))))
                (aset values slot (ecss-property-schema-initial schema))
                (when provenance-p
                  (push property provenance)
                  (push '(:source initial :origin ua) provenance))))
             (t
              (pcase-let ((`(,value . ,source)
                           (ecss--property-default
                            schema slot schemas parent-style)))
                (aset values slot value)
                (when (and (ecss-property-schema-inherits schema)
                           (ecss--parent-property-active-p
                            parent-style schemas property slot))
                  (aset active-mask slot t))
                (when provenance-p
                  (push property provenance)
                  (push (list :source source
                              :origin (if (eq source 'initial) 'ua 'inherit))
                        provenance)))))
          (pcase-let ((`(,value ,winner ,invalid ,source)
                       (ecss--resolve-property-candidates
                        schema slot schemas cands parent-style custom-tables
                        subject resolver diagnostics)))
            (aset values slot value)
            (when (or (and winner (not invalid))
                      (and (ecss-property-schema-inherits schema)
                           (ecss--parent-property-active-p
                            parent-style schemas property slot)))
              (aset active-mask slot t))
            (when winner
              (aset specified-mask slot t)
              (unless invalid
                (aset winners slot winner)))
            (when provenance-p
              (push property provenance)
              (push (ecss--property-provenance winner invalid source)
                    provenance))))))
    (list values active-mask specified-mask winners (nreverse provenance))))

(defun ecss--validate-style-inputs (schemas stylesheet rules)
  "Validate STYLESHEET and RULES arguments against SCHEMAS."
  (when (and stylesheet rules)
    (signal 'ecss-invalid-rule (list :stylesheet-and-rules)))
  (when stylesheet
    (ecss--stylesheet-check stylesheet))
  (when rules
    (mapc (lambda (rule) (ecss--validate-rule-snapshot schemas rule)) rules)))

;;;###autoload
(cl-defun ecss-compute-style
    (schemas subject &key stylesheet rules declarations parent-style
             adapter provenance value-resolver scopes)
  "Compute a deterministic style for SUBJECT using SCHEMAS.
STYLESHEET or RULES supplies validated rules.  DECLARATIONS are inline.
PARENT-STYLE may be another computed style or a values plist.  ADAPTER exposes
caller-owned subjects.  PROVENANCE retains winner facts.  VALUE-RESOLVER, when
non-nil, is the only function allowed to evaluate caller-owned value sources;
it receives VALUE, PROPERTY, and SUBJECT.  Mutable VALUE data is detached
from the declaration; functions retain their identity."
  (ecss--schema-set-check schemas)
  (let ((adapter (or adapter ecss-default-subject-adapter)))
    (unless (ecss-subject-adapter-p adapter)
      (signal 'wrong-type-argument (list 'ecss-subject-adapter-p adapter)))
    (ecss--validate-style-inputs schemas stylesheet rules)
    (let* ((table (ecss--group-candidates
                   (ecss--collect-candidates
                    schemas subject adapter declarations
                    stylesheet rules scopes)))
           (diagnostics (list nil))
           (raw-facts (ecss--custom-raw-table
                       table parent-style subject value-resolver provenance))
           (custom (ecss--resolved-custom-properties
                    (car raw-facts) diagnostics))
           (custom-tables (ecss--custom-value-tables custom)))
      (pcase-let ((`(,values ,active-mask ,specified-mask
                             ,winners ,property-facts)
                   (ecss--compute-property-values
                    schemas table parent-style custom-tables
                    subject value-resolver diagnostics provenance)))
        (ecss--make-computed-style
         :schemas schemas :values values :extra-values nil
         :custom-properties custom
         :active-mask active-mask :active-list nil
         :specified-mask specified-mask :specified-list nil
         :winners winners
         :provenance (and provenance
                          (append (cadr raw-facts) property-facts))
         :diagnostics (nreverse (car diagnostics)))))))

(provide 'ecss-cascade)
;;; ecss-cascade.el ends here
