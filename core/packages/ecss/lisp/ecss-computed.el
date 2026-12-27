;;; ecss-computed.el --- Computed style storage, ranking, and queries -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module defines cascade candidate ordering, vectorized `ecss-computed-style'
;; storage, immutable property facts, and all public computed-style query and
;; copy operations.

;;; Code:

(require 'cl-lib)
(require 'ecss-selector)
(require 'ecss-schema)

(cl-defstruct (ecss-computed-style
               (:constructor ecss--make-computed-style)
               (:conc-name ecss--computed-style-))
  "Computed declarations, custom properties, metadata, and diagnostics."
  schemas values extra-values custom-properties
  active-mask active-list specified-mask specified-list
  winners provenance diagnostics)

(cl-defstruct (ecss-computed-property-fact
               (:constructor ecss--make-computed-property-fact))
  "One detached typed value with its package-owned schema facts."
  (property nil :read-only t)
  (value nil :read-only t)
  (owner nil :read-only t)
  (impacts nil :read-only t)
  (projections nil :read-only t)
  (provenance nil :read-only t)
  (metadata nil :read-only t))

(cl-defstruct (ecss--candidate (:constructor ecss--make-candidate))
  property value origin important inline layer layer-rank specificity
  scope-distance source-order declaration-order selector)

(defun ecss--cascade-level-rank (candidate)
  "Return standard CSS origin and importance rank for CANDIDATE."
  (let ((origin (ecss--candidate-origin candidate))
        (important (ecss--candidate-important candidate)))
    (cond ((eq origin 'transition) 7)
          ((and important (eq origin 'ua)) 6)
          ((and important (eq origin 'user)) 5)
          ((and important (eq origin 'author)) 4)
          ((eq origin 'animation) 3)
          ((eq origin 'author) 2)
          ((eq origin 'user) 1)
          ((eq origin 'ua) 0))))

(defun ecss--candidate-cascade-layer-rank (candidate)
  "Return cascade layer rank for CANDIDATE."
  (let ((layer (ecss--candidate-layer candidate))
        (rank (ecss--candidate-layer-rank candidate))
        (important (ecss--candidate-important candidate)))
    (cond ((ecss--candidate-inline candidate) 2000000)
          ((and important (null layer)) -1000000)
          ((null layer) 1000000)
          (important (- (or rank 0)))
          (t (or rank 0)))))

(defun ecss--candidate-higher-p (left right)
  "Return non-nil when candidate LEFT outranks RIGHT."
  (let ((l-level (ecss--cascade-level-rank left))
        (r-level (ecss--cascade-level-rank right))
        l-layer r-layer l-spec r-spec la ra lb rb lc rc
        l-dist r-dist l-src r-src)
    (cond
     ((/= l-level r-level) (> l-level r-level))
     ((/= (setq l-layer (ecss--candidate-cascade-layer-rank left))
          (setq r-layer (ecss--candidate-cascade-layer-rank right)))
      (> l-layer r-layer))
     ((/= (setq l-spec (ecss--candidate-specificity left)
                r-spec (ecss--candidate-specificity right)
                la (car l-spec))
          (setq ra (car r-spec)))
      (> la ra))
     ((/= (setq lb (cadr l-spec)) (setq rb (cadr r-spec)))
      (> lb rb))
     ((/= (setq lc (nth 2 l-spec)) (setq rc (nth 2 r-spec)))
      (> lc rc))
     ((/= (setq l-dist (ecss--candidate-scope-distance left))
          (setq r-dist (ecss--candidate-scope-distance right)))
      (< l-dist r-dist))
     ((/= (setq l-src (ecss--candidate-source-order left))
          (setq r-src (ecss--candidate-source-order right)))
      (> l-src r-src))
     (t (> (ecss--candidate-declaration-order left)
           (ecss--candidate-declaration-order right))))))

(defun ecss--computed-style-check (style)
  "Return STYLE or signal when it is not a computed style."
  (unless (ecss-computed-style-p style)
    (signal 'wrong-type-argument (list 'ecss-computed-style-p style)))
  style)

(defun ecss--mask-from-property-list (schemas properties)
  "Build a `bool-vector' mask over SCHEMAS slots from PROPERTIES list."
  (let* ((slot-map (ecss--schema-set-slot-map schemas))
         (mask (make-bool-vector (length (ecss--schema-set-slot-order schemas))
                                 nil)))
    (dolist (property properties mask)
      (when-let* ((slot (gethash property slot-map)))
        (aset mask slot t)))))

(defun ecss--mask-to-property-list (schemas mask)
  "Materialize canonical property IDs set in MASK for SCHEMAS."
  (let* ((slot-order (ecss--schema-set-slot-order schemas))
         (count (length slot-order))
         result)
    (dotimes (slot count)
      (when (aref mask slot)
        (push (aref slot-order slot) result)))
    (nreverse result)))

(defun ecss--values-vector-from-plist (schemas plist)
  "Convert replacement values PLIST for SCHEMAS to `(VALUES-VECTOR . EXTRA)'."
  (let* ((slot-map (ecss--schema-set-slot-map schemas))
         (slot-order (ecss--schema-set-slot-order schemas))
         (vec (make-vector (length slot-order) ecss--absent))
         extra)
    (cl-loop for (property value) on plist by #'cddr
             for slot = (gethash property slot-map)
             do
             (if slot
                 (when (eq (aref vec slot) ecss--absent)
                   (aset vec slot (ecss--copy-boundary-data value)))
               (let ((key (or (ecss-schema-set-canonical-id schemas property)
                              property)))
                 (push key extra)
                 (push (ecss--copy-boundary-data value) extra))))
    (cons vec (nreverse extra))))

;;;###autoload
(cl-defun ecss-computed-style-copy-with-values
    (style values &key (active-properties nil active-supplied-p)
           (specified-properties nil specified-supplied-p))
  "Return STYLE copied with replacement VALUES and optional metadata.

This is a narrow immutable-style transformation for consumers that have
already proved selector/cascade facts unchanged and only need to propagate a
safe computed-value delta.  Omitted ACTIVE-PROPERTIES and
SPECIFIED-PROPERTIES retain STYLE's metadata; explicit nil clears them.
All mutable values are copied at the public boundary."
  (unless (ecss-computed-style-p style)
    (signal 'wrong-type-argument (list 'ecss-computed-style-p style)))
  (let* ((schemas (ecss--computed-style-schemas style))
         (copy (copy-ecss-computed-style style))
         (packed (ecss--values-vector-from-plist schemas values)))
    (setf (ecss--computed-style-values copy) (car packed)
          (ecss--computed-style-extra-values copy) (cdr packed))
    (when active-supplied-p
      (setf (ecss--computed-style-active-mask copy)
            (ecss--mask-from-property-list schemas active-properties)
            (ecss--computed-style-active-list copy)
            (ecss--copy-boundary-data active-properties)))
    (when specified-supplied-p
      (setf (ecss--computed-style-specified-mask copy)
            (ecss--mask-from-property-list schemas specified-properties)
            (ecss--computed-style-specified-list copy)
            (ecss--copy-boundary-data specified-properties)))
    copy))

(defun ecss-computed-style-values (style)
  "Return a defensive values plist from computed STYLE."
  (setq style (ecss--computed-style-check style))
  (let* ((schemas (ecss--computed-style-schemas style))
         (slot-order (ecss--schema-set-slot-order schemas))
         (values (ecss--computed-style-values style))
         (count (length slot-order))
         result)
    (dotimes (slot count)
      (let ((value (aref values slot)))
        (unless (eq value ecss--absent)
          (push (aref slot-order slot) result)
          (push (ecss--copy-boundary-data value) result))))
    (let ((plist (nreverse result))
          (extra (ecss--computed-style-extra-values style)))
      (if extra
          (nconc plist (ecss--copy-boundary-data extra))
        plist))))

(defun ecss-computed-style-custom-properties (style)
  "Return a defensive custom property plist from computed STYLE."
  (ecss--computed-style-check style)
  (ecss--copy-boundary-data
   (ecss--computed-style-custom-properties style)))

(defun ecss-computed-style-active-properties (style)
  "Return actively supplied property identifiers from computed STYLE."
  (setq style (ecss--computed-style-check style))
  (if-let* ((explicit (ecss--computed-style-active-list style)))
      (ecss--copy-boundary-data explicit)
    (ecss--mask-to-property-list
     (ecss--computed-style-schemas style)
     (ecss--computed-style-active-mask style))))

(defun ecss-computed-style-specified-properties (style)
  "Return property identifiers with cascade winners from computed STYLE."
  (setq style (ecss--computed-style-check style))
  (if-let* ((explicit (ecss--computed-style-specified-list style)))
      (ecss--copy-boundary-data explicit)
    (ecss--mask-to-property-list
     (ecss--computed-style-schemas style)
     (ecss--computed-style-specified-mask style))))

(defun ecss-computed-style-precedence-winner (style properties)
  "Return the highest-precedence declared property in PROPERTIES for STYLE.
PROPERTIES may use canonical IDs or aliases from STYLE's schema set.  Nil is
returned when none has a cascade winner.  The comparison reuses ECSS's exact
cascade ordering and does not require public provenance materialization."
  (setq style (ecss--computed-style-check style))
  (let* ((schemas (ecss--computed-style-schemas style))
         (slot-map (ecss--schema-set-slot-map schemas))
         (slot-order (ecss--schema-set-slot-order schemas))
         (winners (ecss--computed-style-winners style))
         winner-property winner)
    (dolist (property properties winner-property)
      (let ((slot (gethash property slot-map)))
        (if slot
            (when-let* ((candidate (aref winners slot)))
              (when (or (null winner)
                        (ecss--candidate-higher-p candidate winner))
                (setq winner-property (aref slot-order slot)
                      winner candidate)))
          (unless (ecss-schema-set-canonical-id schemas property)
            (signal 'ecss-invalid-declaration
                    (list :unknown-property property))))))))

(defun ecss-computed-style-provenance (style)
  "Return defensive winner provenance from computed STYLE."
  (ecss--computed-style-check style)
  (ecss--copy-boundary-data (ecss--computed-style-provenance style)))

(defun ecss-computed-style-diagnostics (style)
  "Return defensive diagnostics from computed STYLE."
  (ecss--computed-style-check style)
  (ecss--copy-boundary-data (ecss--computed-style-diagnostics style)))

(defun ecss-computed-style-value (style property &optional fallback)
  "Return PROPERTY from computed STYLE, or FALLBACK when absent."
  (setq style (ecss--computed-style-check style))
  (let* ((schemas (ecss--computed-style-schemas style))
         (slot (gethash property (ecss--schema-set-slot-map schemas))))
    (if slot
        (let ((value (aref (ecss--computed-style-values style) slot)))
          (if (eq value ecss--absent)
              fallback
            (ecss--copy-boundary-data value)))
      (let* ((extra (ecss--computed-style-extra-values style))
             (canonical (and extra
                             (or (ecss-schema-set-canonical-id schemas property)
                                 property)))
             (cell (and extra (plist-member extra canonical))))
        (if cell
            (ecss--copy-boundary-data (cadr cell))
          fallback)))))

(defun ecss-computed-style-property-fact (style property)
  "Return one immutable computed fact for PROPERTY in STYLE, or nil."
  (setq style (ecss--computed-style-check style))
  (let* ((schemas (ecss--computed-style-schemas style))
         (slot (gethash property (ecss--schema-set-slot-map schemas))))
    (when slot
      (let ((value (aref (ecss--computed-style-values style) slot)))
        (unless (eq value ecss--absent)
          (let ((canonical (aref (ecss--schema-set-slot-order schemas) slot))
                (schema (aref (ecss--schema-set-slot-schemas schemas) slot)))
            (ecss--make-computed-property-fact
             :property canonical
             :value (ecss--copy-boundary-data value)
             :owner (ecss-property-schema-owner schema)
             :impacts (ecss--copy-boundary-data
                       (ecss-property-schema-impacts schema))
             :projections (ecss--copy-boundary-data
                           (ecss-property-schema-projections schema))
             :provenance
             (ecss--copy-boundary-data
              (plist-get (ecss--computed-style-provenance style) canonical))
             :metadata (ecss--copy-boundary-data
                        (ecss-property-schema-metadata schema)))))))))

(defun ecss-computed-style-present-p (style property)
  "Return non-nil when PROPERTY is actively supplied in computed STYLE."
  (setq style (ecss--computed-style-check style))
  (let* ((schemas (ecss--computed-style-schemas style))
         (slot (gethash property (ecss--schema-set-slot-map schemas))))
    (if slot
        (aref (ecss--computed-style-active-mask style) slot)
      (when-let* ((explicit (ecss--computed-style-active-list style)))
        (and (memq (or (ecss-schema-set-canonical-id schemas property) property)
                   explicit)
             t)))))

(defun ecss-computed-style-specified-p (style property)
  "Return non-nil when PROPERTY has a cascade winner in computed STYLE."
  (setq style (ecss--computed-style-check style))
  (let* ((schemas (ecss--computed-style-schemas style))
         (slot (gethash property (ecss--schema-set-slot-map schemas))))
    (if slot
        (aref (ecss--computed-style-specified-mask style) slot)
      (when-let* ((explicit (ecss--computed-style-specified-list style)))
        (and (memq (or (ecss-schema-set-canonical-id schemas property) property)
                   explicit)
             t)))))

(provide 'ecss-computed)
;;; ecss-computed.el ends here
