;;; ebox-style.el --- CSS-like style model for Ebox -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Registers the Ebox property schema with ECSS, validates concrete values,
;; compiles author declarations and rules once, and creates shared scopes.
;; Computed styles and their layout projection live in `ebox-node-style.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ecss)
(require 'ebox-size)
(require 'ebox-style-schema)

(defvar ebox-style-schemas)
(defvar ebox-style--property-index)

(defconst ebox-style--declaration-cache-max-entries 512
  "Maximum canonical declaration compilations retained by Ebox.")

(defvar ebox-style--declaration-cache
  (make-hash-table :test 'equal)
  "Bounded memo table for canonical Ebox declaration compilation.")

(defun ebox-style--property (name)
  "Return registry-owned style metadata for internal NAME lookup."
  (gethash name ebox-style--property-index))

(defun ebox-style-property (name)
  "Return detached style metadata for canonical property or alias NAME."
  (ecss-schema-set-property-metadata ebox-style-schemas name))

(defun ebox-style-canonical-name (name)
  "Return canonical CSS-like longhand property name for NAME."
  (when-let* ((property (ebox-style--property name)))
    (plist-get property :name)))

(defun ebox-style-property-accepted-p (tag name)
  "Return non-nil when author form TAG accepts property NAME."
  (when-let* ((property (ebox-style--property name)))
    (ebox-style--form-property-allowed-p tag property)))

(defun ebox-style-schema-id (name)
  "Return namespaced ECSS schema id for Ebox property NAME."
  (when-let* ((property (ebox-style--property name)))
    (plist-get property :id)))

;;;; Value validators

(defun ebox-style--nonnegative-size-p (value)
  "Return non-nil when VALUE is a canonical nonnegative length-percentage."
  (ebox-size-value-p value nil t))

(defconst ebox-style--preferred-size-keywords
  '(auto min-content max-content fit-content stretch)
  "CSS preferred and minimum size keywords in the supported subset.")

(defconst ebox-style--maximum-size-keywords
  '(none min-content max-content fit-content stretch)
  "CSS maximum size keywords in the supported subset.")

(defun ebox-style--horizontal-size-p (value)
  "Return non-nil when VALUE is a canonical horizontal size."
  (or (memq value ebox-style--preferred-size-keywords)
      (ebox-size-value-for-axis-p value 'inline)))

(defun ebox-style--preferred-size-p (value)
  "Return non-nil when VALUE is a size whose parent axis is not known yet."
  (or (memq value ebox-style--preferred-size-keywords)
      (ebox-style--nonnegative-size-p value)))

(defun ebox-style--min-horizontal-size-p (value)
  "Return non-nil when VALUE is a canonical minimum horizontal size."
  (ebox-style--horizontal-size-p value))

(defun ebox-style--max-horizontal-size-p (value)
  "Return non-nil when VALUE is a canonical maximum horizontal size."
  (or (memq value ebox-style--maximum-size-keywords)
      (ebox-size-value-for-axis-p value 'inline)))

(defun ebox-style--vertical-size-p (value)
  "Return non-nil when VALUE is a canonical vertical size."
  (or (memq value ebox-style--preferred-size-keywords)
      (ebox-size-value-for-axis-p value 'block)))

(defun ebox-style--min-vertical-size-p (value)
  "Return non-nil when VALUE is a canonical minimum vertical size."
  (ebox-style--vertical-size-p value))

(defun ebox-style--max-vertical-size-p (value)
  "Return non-nil when VALUE is a canonical maximum vertical size."
  (or (memq value ebox-style--maximum-size-keywords)
      (ebox-size-value-for-axis-p value 'block)))

(defun ebox-style--nonnegative-number-p (value)
  "Return non-nil when VALUE is nil or a non-negative number."
  (or (null value) (and (numberp value) (>= value 0))))

(defun ebox-style--positive-integer-p (value)
  "Return non-nil when VALUE is nil or a positive integer."
  (or (null value) (and (integerp value) (> value 0))))

(defun ebox-style--grid-placement-p (value)
  "Return non-nil when VALUE is a valid public Grid placement."
  (or (null value)
      (eq value 'auto)
      (and (integerp value) (> value 0))
      (and (proper-list-p value)
           (pcase value
             (`(,start)
              (and (integerp start) (> start 0)))
             (`(,start :span ,span)
              (and (integerp start) (> start 0)
                   (integerp span) (> span 0)))
             (`(:span ,span)
              (and (integerp span) (> span 0)))
             (`(,start ,end)
              (and (integerp start) (> start 0)
                   (integerp end) (> end start)))))))

(defun ebox-style--outer-p (value)
  "Return non-nil when VALUE is an Ebox outer participation value."
  (memq value '(inline block)))

(defun ebox-style--signed-size-p (value &optional axis)
  "Return non-nil when VALUE is a signed typed length in size AXIS.
Leave fractional and contextual lengths unresolved until used placement."
  (and (ebox-size-value-p value t)
       (let ((units (cdr (assq (or axis 'length) ebox-size-axis-units))))
         (cl-labels ((valid-p (expression)
                       (or (atom expression)
                           (if (memq (car expression) '(px ch vw lh vh %))
                               (memq (car expression) units)
                             (cl-every #'valid-p (cdr expression))))))
           (valid-p value)))))

(defun ebox-style--position-p (value)
  "Return non-nil when VALUE is a supported positioning mode."
  (memq value '(static relative absolute)))

(defun ebox-style--layer-p (value)
  "Return non-nil when VALUE is a supported layer paint target."
  (memq value '(local root)))

(defun ebox-style--anchor-p (value)
  "Return non-nil when VALUE is nil or a semantic symbol or string id."
  (or (symbolp value) (stringp value)))

(defun ebox-style--placement-p (value)
  "Return non-nil when VALUE is a supported overlay placement."
  (memq value '(bottom-start bottom-end top-start top-end
                center top bottom left right)))

(defun ebox-style--font-family-p (value)
  "Return non-nil when VALUE is an Ebox font family."
  (or (null value)
      (and (stringp value) (not (string-empty-p value)))
      (symbolp value)))

(defun ebox-style--color-p (value)
  "Return non-nil when VALUE is a canonical color fact."
  (or (null value) (stringp value) (eq value 'currentColor)))

(defun ebox-style--backdrop-filter-p (value)
  "Return non-nil when VALUE is a supported backdrop filter list.
The supported subset is one `(brightness AMOUNT)' filter, where AMOUNT is a
non-negative number; values below 1 dim the cells behind the overlay."
  (or (null value)
      (and (proper-list-p value)
           (eq (car value) 'brightness)
           (numberp (cadr value))
           (>= (cadr value) 0)
           (null (cddr value)))))

(defun ebox-style--font-size-p (value)
  "Return non-nil when VALUE is a body-relative size ratio.
The ratio is what makes every size follow the reader's default font: 1 is the
body size, 1.42 a heading, 0.85 a caption.  A value outside 0.3 to 4 is a
pixel size left over from the older absolute API, which would multiply the
whole interface."
  (or (null value)
      (and (numberp value) (<= 0.3 value) (<= value 4))))

(defun ebox-style--font-weight-p (value)
  "Return non-nil when VALUE is a canonical CSS font weight."
  (or (null value)
      (memq value '(normal bold bolder lighter
                    100 200 300 400 500 600 700 800 900))))

(defun ebox-style--font-style-p (value)
  "Return non-nil when VALUE is a canonical CSS font style."
  (or (null value) (memq value '(normal italic oblique))))

(defun ebox-style--border-width-p (value)
  "Return non-nil when VALUE is a nonnegative length without percentages."
  (ebox-size-value-p value nil nil))

(defun ebox-style--border-style-p (value)
  "Return non-nil when VALUE is a supported canonical border style."
  (memq value '(none solid)))

(defun ebox-style--text-decoration-line-p (value)
  "Return non-nil when VALUE is a canonical text-decoration line set."
  (let ((values (if (listp value) value (list value))))
    (or (equal values '(none))
        (and values
             (cl-every (lambda (item)
                         (memq item '(underline overline line-through)))
                       values)
             (= (length values)
                (length (delete-dups (copy-sequence values))))))))

(defun ebox-style--text-decoration-style-p (value)
  "Return non-nil when VALUE is a canonical text-decoration style."
  (memq value '(solid double dotted dashed wavy)))

(defun ebox-style--nonnegative-integer-p (value)
  "Return non-nil when VALUE is a nonnegative integer."
  (and (integerp value) (>= value 0)))

(defun ebox-style--cross-align-p (value)
  "Return non-nil when VALUE is a Row/Column cross alignment."
  (memq value '(start center end stretch)))

(defun ebox-style--flex-direction-p (value)
  "Return non-nil when VALUE is a canonical Flex direction."
  (memq value '(row row-reverse column column-reverse)))

(defun ebox-style--flex-wrap-p (value)
  "Return non-nil when VALUE is a canonical Flex wrapping mode."
  (memq value '(nowrap wrap wrap-reverse)))

(defun ebox-style--justify-content-p (value)
  "Return non-nil when VALUE is a canonical content justification."
  (memq value '(normal start end flex-start flex-end center stretch
                space-between space-around space-evenly)))

(defun ebox-style--align-items-p (value)
  "Return non-nil when VALUE is a canonical item alignment."
  (memq value '(normal start end stretch flex-start flex-end center baseline)))

(defun ebox-style--align-content-p (value)
  "Return non-nil when VALUE is a canonical multi-line alignment."
  (memq value '(normal start end stretch flex-start flex-end center
                space-between space-around space-evenly)))

(defun ebox-style--justify-items-p (value)
  "Return non-nil when VALUE is a canonical Grid item justification."
  (memq value '(stretch start end center)))

(defun ebox-style--align-self-p (value)
  "Return non-nil when VALUE is a canonical parent-relative alignment."
  (memq value '(auto normal start end stretch flex-start flex-end
                center baseline)))

(defun ebox-style--grid-auto-flow-p (value)
  "Return non-nil when VALUE is a canonical Grid auto-flow axis."
  (memq value '(row column)))

(defun ebox-style--grid-fixed-track-p (value)
  "Return non-nil when VALUE is a nonnegative Grid track size expression."
  (ebox-style--nonnegative-size-p value))

(defun ebox-style--grid-fr-track-p (value)
  "Return non-nil when VALUE is one positive fractional Grid track."
  (and (proper-list-p value) (= (length value) 2)
       (eq (car value) 'fr)
       (numberp (cadr value)) (> (cadr value) 0)))

(defun ebox-style--grid-track-p (value &optional allow-repeat)
  "Return non-nil when VALUE is one Grid track.
ALLOW-REPEAT permits a top-level repeat expression."
  (cond
   ((memq value '(auto min-content max-content)) t)
   ((ebox-style--grid-fixed-track-p value) t)
   ((ebox-style--grid-fr-track-p value) t)
   ((and (proper-list-p value) (= (length value) 3)
         (eq (car value) 'minmax))
    (let ((minimum (cadr value)) (maximum (caddr value)))
      (and (not (and (consp minimum)
                     (memq (car minimum) '(minmax repeat))))
           (not (and (consp maximum)
                     (memq (car maximum) '(minmax repeat))))
           (ebox-style--grid-track-p minimum nil)
           (not (ebox-style--grid-fr-track-p minimum))
           (ebox-style--grid-track-p maximum nil))))
   ((and allow-repeat (proper-list-p value) (= (length value) 3)
         (eq (car value) 'repeat)
         (integerp (cadr value)) (> (cadr value) 0))
    (let ((body (caddr value)))
      (or (ebox-style--grid-track-p body nil)
          (and (proper-list-p body) body
               (cl-every (lambda (track)
                           (ebox-style--grid-track-p track nil))
                         body)))))
   (t nil)))

(defun ebox-style--grid-track-list-p (value)
  "Return non-nil when VALUE is a valid Grid track list."
  (or (null value)
      (and (proper-list-p value) value
           (cl-every (lambda (track)
                       (ebox-style--grid-track-p track t))
                     value))))

(defun ebox-style--grid-auto-track-p (value)
  "Return non-nil when VALUE denotes at most one implicit Grid track."
  (or (null value)
      (ebox-style--grid-track-p value nil)
      (and (proper-list-p value) (= (length value) 1)
           (ebox-style--grid-track-p (car value) nil))))

(defun ebox-style--order-p (value)
  "Return non-nil when VALUE is an integer parent ordering key."
  (integerp value))

(defun ebox-style--justify-self-p (value)
  "Return non-nil when VALUE is a canonical Grid self alignment."
  (memq value '(auto stretch start end center)))

(defun ebox-style--scroll-anchor-p (value)
  "Return non-nil when VALUE is a public scroll anchor."
  (memq value '(start end)))

(defun ebox-style--wrap-mode-p (value)
  "Return non-nil when VALUE is a public Box wrapping mode."
  (memq value '(word char none)))

(defun ebox-style--opacity-p (value)
  "Return non-nil when VALUE is nil or an opacity number in [0, 1]."
  (or (null value) (and (numberp value) (>= value 0) (<= value 1))))

(defun ebox-style--scene-spec-p (value)
  "Return non-nil when VALUE is nil, `none', or a list/plist scene paint spec."
  (or (null value) (eq value 'none) (proper-list-p value)))

(defconst ebox-style--validators
  '((preferred-size . ebox-style--preferred-size-p)
    (horizontal-size . ebox-style--horizontal-size-p)
    (min-horizontal-size . ebox-style--min-horizontal-size-p)
    (max-horizontal-size . ebox-style--max-horizontal-size-p)
    (vertical-size . ebox-style--vertical-size-p)
    (min-vertical-size . ebox-style--min-vertical-size-p)
    (max-vertical-size . ebox-style--max-vertical-size-p)
    (nonnegative-size . ebox-style--nonnegative-size-p)
    (nonnegative-number . ebox-style--nonnegative-number-p)
    (positive-integer . ebox-style--positive-integer-p)
    (grid-placement . ebox-style--grid-placement-p)
    (outer . ebox-style--outer-p)
    (signed-size . ebox-style--signed-size-p)
    (position . ebox-style--position-p)
    (integer . integerp)
    (layer . ebox-style--layer-p)
    (anchor . ebox-style--anchor-p)
    (placement . ebox-style--placement-p)
    (font-family . ebox-style--font-family-p)
    (color . ebox-style--color-p)
    (backdrop-filter . ebox-style--backdrop-filter-p)
    (opacity . ebox-style--opacity-p)
    (box-shadow . ebox-style--scene-spec-p)
    (transform . ebox-style--scene-spec-p)
    (background-gradient . ebox-style--scene-spec-p)
    (font-size . ebox-style--font-size-p)
    (font-weight . ebox-style--font-weight-p)
    (font-style . ebox-style--font-style-p)
    (border-width . ebox-style--border-width-p)
    (border-style . ebox-style--border-style-p)
    (text-decoration-line . ebox-style--text-decoration-line-p)
    (text-decoration-style . ebox-style--text-decoration-style-p)
    (nonnegative-integer . ebox-style--nonnegative-integer-p)
    (cross-align . ebox-style--cross-align-p)
    (flex-direction . ebox-style--flex-direction-p)
    (flex-wrap . ebox-style--flex-wrap-p)
    (justify-content . ebox-style--justify-content-p)
    (align-items . ebox-style--align-items-p)
    (align-content . ebox-style--align-content-p)
    (justify-items . ebox-style--justify-items-p)
    (align-self . ebox-style--align-self-p)
    (grid-auto-flow . ebox-style--grid-auto-flow-p)
    (grid-track-list . ebox-style--grid-track-list-p)
    (grid-track . ebox-style--grid-auto-track-p)
    (order . ebox-style--order-p)
    (flex-factor . ebox-style--nonnegative-number-p)
    (justify-self . ebox-style--justify-self-p)
    (wrap-mode . ebox-style--wrap-mode-p)
    (scroll-anchor . ebox-style--scroll-anchor-p))
  "Map from validator names to predicate symbols.")

(defun ebox-style--validator (name)
  "Return schema validator named NAME."
  (cond
   ((eq name 'boolean) (lambda (value) (memq value '(nil t))))
   ((alist-get name ebox-style--validators))
   (t (lambda (_value) t))))

(defun ebox-style--size-axis (property &optional tag)
  "Return PROPERTY's size domain for author TAG when known."
  (let ((axis (plist-get property :size-axis)))
    (if (eq axis 'main)
        (pcase tag ('row 'inline) ('column 'block) (_ 'length))
      axis)))

(defun ebox-style--size-value-valid-p (property value &optional tag)
  "Return non-nil when PROPERTY's VALUE respects TAG's size domain.
Grid track wrappers are traversed after their structural validator succeeds."
  (let ((axis (ebox-style--size-axis property tag)))
    (or (null axis)
        (if (eq (plist-get property :size-grammar) 'tracks)
            (cl-labels
                ((valid-p (entry)
                   (cond
                    ((atom entry) t)
                    ((eq (car entry) 'fr) t)
                    ((memq (car entry) '(minmax repeat))
                     (cl-every #'valid-p (cdr entry)))
                    ((ebox-size-value-p entry)
                     (ebox-size-value-for-axis-p entry axis))
                    (t (cl-every #'valid-p entry)))))
              (valid-p value))
          (if (eq (plist-get property :validator) 'signed-size)
              (ebox-style--signed-size-p value axis)
            (or (symbolp value)
                (ebox-size-value-for-axis-p value axis)))))))

(defun ebox-style--schema-validator (property)
  "Return PROPERTY's grammar and unit-domain validator."
  (let ((validator (ebox-style--validator (plist-get property :validator))))
    (if (plist-get property :size-axis)
        (lambda (value)
          (and (funcall validator value)
               (ebox-style--size-value-valid-p property value)))
      validator)))

(defun ebox-style--schema-options (property)
  "Return ECSS registration options for PROPERTY metadata."
  (let ((options (list :initial (plist-get property :initial)
                       :inherits (plist-get property :inherits)
                       :normalizer (ebox-style--normalizer
                                    (plist-get property :normalizer))
                       :validator (ebox-style--schema-validator property)
                       :equality #'equal)))
    (when-let* ((shorthand (ebox-style--shorthand
                            (plist-get property :shorthand))))
      (setq options (plist-put options :shorthand shorthand)))
    options))

(defun ebox-style--schema-metadata (property)
  "Return detached, complete registry metadata for PROPERTY."
  (let ((metadata (copy-tree property)))
    (plist-put metadata :namespace
               (if (memq (plist-get property :name)
                         '(:wrap-mode :item-gap :cross-align
                           :border-top-p :grid-column-span
                           :grid-row-span :layer :anchor :placement
                           :backdrop-filter))
                   'ebox
                 'css))))

(defun ebox-style--schema-definition (property)
  "Return one ECSS package definition for Ebox PROPERTY metadata."
  (append
   (list :id (plist-get property :id)
         :aliases
         (cons (plist-get property :name)
               (copy-sequence (plist-get property :aliases)))
         :impacts (list (or (plist-get property :dirty-kind) 'geometry))
         :metadata (ebox-style--schema-metadata property))
   (ebox-style--schema-options property)))

(defconst ebox-style--schema-package
  (ecss-schema-package-create
   'ebox
   (mapcar #'ebox-style--schema-definition
           ebox-style--property-definitions))
  "Immutable Ebox property package registered with ECSS.")

(defconst ebox-style--property-index
  (let ((table (make-hash-table :test #'eq)))
    (dolist (source ebox-style--property-definitions table)
      (let ((property (ebox-style--schema-metadata source)))
        (puthash (plist-get property :id) property table)
        (puthash (plist-get property :name) property table)
        (dolist (alias (plist-get property :aliases))
          (puthash alias property table)))))
  "Ebox-owned immutable lookup index over property definitions.")

(defconst ebox-style-schemas
  (ecss-schema-set-compose ebox-style--schema-package)
  "Immutable Ebox-only surface schema set.")

;;;; Scopes and compilation

(cl-defstruct (ebox-style-scope (:constructor ebox-style--make-scope)
                                (:copier nil))
  "Shared author scope: a stable membership identity and one rule snapshot."
  identity stylesheet rules origin locality explicit-inherit mounted)

(defconst ebox-style--inherit-values
  (list (ecss-wide-value 'inherit) (ecss-important (ecss-wide-value 'inherit)))
  "Declaration values that copy a parent value explicitly.")

(defconst ebox-style--structural-pseudos
  '("first-child" "last-child" "only-child" "empty" "root"
    "first-of-type" "last-of-type" "only-of-type")
  "Nonfunctional pseudo-classes that depend on tree or sibling structure.")

(defvar ebox-style--stylesheet-inherit-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping compiled `ecss-stylesheet' objects to explicit-inherit flag.")

(defvar ebox-style--stylesheet-locality-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping compiled `ecss-stylesheet' objects to locality symbol.")

(defvar ebox-style--stylesheets (make-hash-table :test 'equal)
  "Compiled stylesheets keyed by (ORIGIN . RULES).")

(defun ebox-style--decls-explicit-inherit-p (declarations)
  "Return non-nil when canonical DECLARATIONS contain an explicit `inherit'."
  (cl-loop for (_property value) on declarations by #'cddr
           thereis (and (ecss-declaration-value-tagged-p value)
                        (member value ebox-style--inherit-values))))

(defun ebox-style--stylesheet-explicit-inherit-p (stylesheet)
  "Return non-nil when STYLESHEET contains any rule with explicit `inherit'."
  (and stylesheet
       (gethash stylesheet ebox-style--stylesheet-inherit-cache)))

(defun ebox-style--selector-uses-key-attr-p (selector)
  "Return non-nil when validated SELECTOR inspects `[key=...]'."
  (and (consp selector)
       (if (eq (car selector) :attr)
           (equal (nth 1 selector) "key")
         (cl-some #'ebox-style--selector-uses-key-attr-p (cdr selector)))))

(defun ebox-style--selector-ancestor-only-p (selector)
  "Return non-nil when validated SELECTOR reads only subject and ancestors.
Rejects sibling combinators (`+', `~'), `:has', `:anchor', structural or
positional pseudo-classes, and `[key=...]' attribute selectors."
  (and (consp selector)
       (pcase (car selector)
         ((or :universal :type :id :class :scope-root) t)
         (:attr (not (equal (nth 1 selector) "key")))
         (:state
          (let ((state (nth 1 selector)))
            (if (consp state)
                (not (null (member (car state) '("lang" "dir"))))
              (not (member state ebox-style--structural-pseudos)))))
         ((or :and :list :is :where :not)
          (cl-every #'ebox-style--selector-ancestor-only-p (cdr selector)))
         ((or :descendant :child)
          (and (ebox-style--selector-ancestor-only-p (nth 1 selector))
               (ebox-style--selector-ancestor-only-p (nth 2 selector))))
         (_ nil))))

(defun ebox-style--stylesheet-locality (stylesheet)
  "Return `'local', `'ancestor', or `'structural' for STYLESHEET."
  (or (gethash stylesheet ebox-style--stylesheet-locality-cache)
      (let ((rules (ecss-stylesheet-rules stylesheet))
            (all-local t)
            (all-ancestor t))
        (dolist (rule rules)
          (let ((sel (ecss-rule-selector rule))
                (sc (ecss-rule-scope rule)))
            (when (or sc
                      (ebox-style--selector-uses-key-attr-p sel)
                      (not (ecss-selector-subject-local-p sel t)))
              (setq all-local nil))
            (unless (and (ebox-style--selector-ancestor-only-p sel)
                         (or (null sc)
                             (ebox-style--selector-ancestor-only-p sc)))
              (setq all-local nil
                    all-ancestor nil))))
        (puthash stylesheet
                 (cond (all-local 'local)
                       (all-ancestor 'ancestor)
                       (t 'structural))
                 ebox-style--stylesheet-locality-cache))))

(defun ebox-style--scope-sync (scope)
  "Ensure cached flags and weak mount table on SCOPE match its stylesheet."
  (let* ((sheet (ebox-style-scope-stylesheet scope))
         (cell (ebox-style-scope-mounted scope)))
    (if (and cell (eq (car cell) sheet))
        (cdr cell)
      (let ((fresh (make-hash-table :test #'eq :weakness 'key)))
        (setf (ebox-style-scope-locality scope)
              (ebox-style--stylesheet-locality sheet)
              (ebox-style-scope-explicit-inherit scope)
              (ebox-style--stylesheet-explicit-inherit-p sheet)
              (ebox-style-scope-mounted scope)
              (cons sheet fresh))
        fresh))))

(defun ebox-style--scope-locality (scope)
  "Return `'local', `'ancestor', or `'structural' for Ebox style SCOPE."
  (ebox-style--scope-sync scope)
  (ebox-style-scope-locality scope))

(defun ebox-style--scope-explicit-inherit-p (scope)
  "Return non-nil when Ebox style SCOPE contains an explicit `inherit' rule."
  (ebox-style--scope-sync scope)
  (ebox-style-scope-explicit-inherit scope))

(defun ebox-style--mounted-ecss-scope (scope root)
  "Return cached compiled `ecss-scope' for Ebox style SCOPE mounted at ROOT."
  (let ((table (ebox-style--scope-sync scope)))
    (or (gethash root table)
        (puthash root
                 (ecss-scope-create root (ebox-style-scope-stylesheet scope)
                                    :subjects t)
                 table))))

(defun ebox-style--shared-stylesheet (rules origin)
  "Return the compiled stylesheet of RULES at ORIGIN, shared across scopes.
Stylesheets are immutable once built, so equal rules reuse one object and
the computed-style cache hits by identity."
  (let ((key (cons origin rules)))
    (or (gethash key ebox-style--stylesheets)
        (let ((sheet (ecss-stylesheet-create))
              (has-inherit nil))
          (ecss-stylesheet-declare-layers sheet nil origin)
          (dolist (rule (ebox-style-compile-rules rules))
            (when (and (not has-inherit)
                       (ebox-style--decls-explicit-inherit-p (cdr rule)))
              (setq has-inherit t))
            (ecss-stylesheet-add-rule sheet ebox-style-schemas (car rule)
                                      (cdr rule) :origin origin))
          (when (> (hash-table-count ebox-style--stylesheets) 512)
            (clrhash ebox-style--stylesheets))
          (puthash sheet has-inherit ebox-style--stylesheet-inherit-cache)
          (puthash (copy-tree key) sheet ebox-style--stylesheets)))))

(cl-defun ebox-style-scope-create (rules &key (origin 'author))
  "Create an immutable shared scope from ordered RULES at ORIGIN.
RULES use the same syntax and Ebox schema as `ebox-style-compile-rules'.
Attach the returned object to source bindings through `:ecss-scopes' for
membership and `:ecss-scope-roots' for roots.  Each root mounts independently;
only members within that root can receive rules.  No roots means no rules."
  (let* ((sheet (ebox-style--shared-stylesheet rules origin))
         (scope (ebox-style--make-scope
                 :identity (make-symbol "ebox-style-scope")
                 :stylesheet sheet
                 :rules rules
                 :origin origin)))
    (ebox-style--scope-sync scope)
    scope))

(cl-defun ebox-style-scope-with-rules (scope rules &key (origin 'author))
  "Return a new RULES snapshot preserving SCOPE's membership identity.
ORIGIN follows `ebox-style-scope-create'.  Install the returned description
on roots; existing members need no rebinding.  Each root uses its own rule
snapshot.  Neither SCOPE nor previously constructed inputs are modified."
  (unless (ebox-style-scope-p scope)
    (error "Expected an Ebox shared style scope"))
  (let ((next (ebox-style-scope-create rules :origin origin)))
    (setf (ebox-style-scope-identity next) (ebox-style-scope-identity scope))
    next))

(defun ebox-style--custom-property-p (property)
  "Return non-nil when PROPERTY names an ECSS custom property."
  (and (symbolp property)
       (string-prefix-p "--" (symbol-name property))))

(defun ebox-style--valid-plist-p (plist)
  "Return non-nil when PLIST is a proper even-length list."
  (and (proper-list-p plist) (zerop (% (length plist) 2))))

(defun ebox-style--validate-no-duplicate-properties (plist)
  "Reject duplicate canonical properties in author PLIST."
  (let ((seen (make-hash-table :test 'eq)))
    (cl-loop for (name _value) on plist by #'cddr
             for property = (ebox-style--property name)
             for id = (and property (plist-get property :id))
             when id
             do (when-let* ((previous (gethash id seen)))
                  (error
                   "Duplicate Ebox property %S via %S and %S"
                   (plist-get property :name) previous name))
             and do (puthash id name seen)))
  plist)

(defun ebox-style--declaration-cache-key (plist strict)
  "Return a stable style-only cache key for PLIST and STRICT.
Non-style node properties such as content, Host references, and callbacks do
not affect declaration compilation and are intentionally excluded."
  (let (canonical)
    (cl-loop for (property value) on plist by #'cddr
             for schema = (ebox-style-schema-id property)
             if schema
             do (setq canonical
                      (append canonical (list schema value)))
             else if (ebox-style--custom-property-p property)
             do (setq canonical
                      (append canonical (list property value)))
             else if strict
             do (setq canonical
                      (append canonical
                              (list 'ebox-style/unknown-property
                                    property value))))
    (list strict canonical)))

(defun ebox-style--static-invalid-declaration-p (validator value)
  "Return non-nil when VALIDATOR rejects static VALUE."
  (pcase validator
    ('nonnegative-number (and (numberp value) (< value 0)))
    ('positive-integer
     (and (numberp value) (not (ebox-style--positive-integer-p value))))
    ('grid-placement
     (and (or (numberp value) (proper-list-p value))
          (not (ebox-style--grid-placement-p value))))
    ('flex-factor
     (and (numberp value) (not (ebox-style--nonnegative-number-p value))))
    ((or 'nil 'boolean 'backdrop-filter 'opacity 'box-shadow 'transform
         'background-gradient)
     nil)
    (_ (when-let* ((pred (alist-get validator ebox-style--validators)))
         (not (funcall pred value))))))

(defconst ebox-style--declaration-predicate-limit 512
  "Maximum schemas retained by the declaration-value predicate cache.")

(defvar ebox-style--declaration-predicate-cache (make-hash-table :test #'eq)
  "Reusable declaration-value predicates keyed by (SCHEMA . TAG).
Schema objects are registry-owned and tags are symbols, so one predicate per
pair reproduces the per-declaration closure without allocating it again.")

(defun ebox-style--declaration-value-predicate (schema tag)
  "Return a reusable value predicate for SCHEMA and author TAG."
  (let ((by-tag (gethash schema ebox-style--declaration-predicate-cache)))
    (unless by-tag
      (when (> (hash-table-count ebox-style--declaration-predicate-cache)
               ebox-style--declaration-predicate-limit)
        (clrhash ebox-style--declaration-predicate-cache))
      (setq by-tag (make-hash-table :test #'eq))
      (puthash schema by-tag ebox-style--declaration-predicate-cache))
    (or (gethash tag by-tag)
        (puthash tag
                 (lambda (concrete)
                   (and (not (ebox-style--static-invalid-declaration-p
                              (plist-get schema :validator) concrete))
                        (ebox-style--size-value-valid-p schema concrete tag)))
                 by-tag))))

(defun ebox-style--validate-declaration-values (declarations &optional tag)
  "Return DECLARATIONS after static value and author TAG axis validation."
  (cl-loop for (property value) on declarations by #'cddr
           for schema = (ebox-style--property property)
           for axis = (ebox-style--size-axis schema tag)
           unless (ecss-declaration-value-valid-p
                   value
                   (ebox-style--declaration-value-predicate schema tag))
           do (if axis
                  (signal 'ebox-size-error
                          (list
                           (format "Invalid value for %S; allowed units: %S"
                                   (plist-get schema :name)
                                   (cdr (assq axis ebox-size-axis-units)))
                           value))
                (error "ebox: invalid value for %S: %S"
                       (plist-get schema :name) value)))
  declarations)

(defconst ebox-style--edge-projection-groups
  '((:padding-top ebox/padding-top ebox/padding-block-start)
    (:padding-right ebox/padding-right ebox/padding-inline-end)
    (:padding-bottom ebox/padding-bottom ebox/padding-block-end)
    (:padding-left ebox/padding-left ebox/padding-inline-start)
    (:margin-top ebox/margin-top ebox/margin-block-start)
    (:margin-right ebox/margin-right ebox/margin-inline-end)
    (:margin-bottom ebox/margin-bottom ebox/margin-block-end)
    (:margin-left ebox/margin-left ebox/margin-inline-start))
  "Canonical facts sharing one fixed horizontal-tb/ltr physical edge.")

(defconst ebox-style--edge-projection-targets
  (cl-loop for (target . properties) in ebox-style--edge-projection-groups
           append (mapcar (lambda (property) (cons property target))
                          properties))
  "Canonical edge property to fixed physical projection target.")

(defun ebox-style--validate-edge-projection-conflicts (declarations)
  "Reject canonical DECLARATIONS that target one physical edge twice."
  (let ((seen (make-hash-table :test #'eq)))
    (cl-loop for (property _value) on declarations by #'cddr
             for target = (alist-get property
                                     ebox-style--edge-projection-targets)
             when target
             do (when-let* ((previous (gethash target seen)))
                  (signal 'ecss-invalid-declaration
                          (list :duplicate-edge-target target
                                :first-property previous
                                :second-property property)))
             and do (puthash target property seen)))
  declarations)

(defun ebox-style-compile-declarations (plist &optional strict)
  "Compile Ebox PLIST aliases to ECSS schema declarations.
When STRICT is non-nil, reject properties outside the Ebox style domain."
  (unless (ebox-style--valid-plist-p plist)
    (user-error "Ebox style declarations must be an even property list"))
  (ebox-style--validate-no-duplicate-properties plist)
  (let* ((cache-key (ebox-style--declaration-cache-key plist strict))
         (missing (make-symbol "ebox-style-declaration-cache-missing"))
         (cached (gethash cache-key ebox-style--declaration-cache missing)))
    (if (not (eq cached missing))
        (copy-sequence cached)
      (let ((canonical (cadr cache-key)))
        (when strict
          (cl-loop for (property _value) on plist by #'cddr
                   unless (or (ebox-style-schema-id property)
                              (ebox-style--custom-property-p property))
                   do (user-error "Unknown Ebox style property: %S"
                                  property)))
        (let ((compiled
               (ebox-style--validate-declaration-values
                (ebox-style--validate-edge-projection-conflicts
                 (ecss-expand-declarations ebox-style-schemas canonical)))))
          (when (>= (hash-table-count ebox-style--declaration-cache)
                    ebox-style--declaration-cache-max-entries)
            (clrhash ebox-style--declaration-cache))
          (puthash cache-key compiled ebox-style--declaration-cache)
          (copy-sequence compiled))))))

(defun ebox-style--form-property-allowed-p (tag property)
  "Return non-nil when author TAG accepts PROPERTY metadata."
  (let ((contexts (plist-get property :contexts))
        (author-contexts (plist-get property :author-contexts)))
    (if author-contexts
        (memq tag author-contexts)
      (or (memq tag contexts)
          (and (not (eq tag 'text))
               (or (memq 'box contexts) (memq 'item contexts)))))))

(defun ebox-style-validate-form-declarations (tag declarations)
  "Validate canonical DECLARATIONS for Text/Box author TAG."
  (unless (memq tag '(text box row column flex grid))
    (error "Unknown Ebox author form: %S" tag))
  (unless (ebox-style--valid-plist-p declarations)
    (error "Ebox canonical declarations must be an even plist: %S"
           declarations))
  (let ((seen (make-hash-table :test #'eq)))
    (cl-loop for (id _value) on declarations by #'cddr
             for property = (ebox-style--property id)
             unless (or (ebox-style--custom-property-p id)
                        (and property (eq id (plist-get property :id))))
             do (error "Ebox declaration is not a canonical property ID: %S"
                       id)
             do (when (gethash id seen)
                  (error "Duplicate canonical Ebox declaration: %S" id))
             do (puthash id t seen)
             unless (or (ebox-style--custom-property-p id)
                        (ebox-style--form-property-allowed-p tag property))
             do (error "Ebox %S does not accept %S"
                       tag (plist-get property :name))))
  (ebox-style--validate-declaration-values declarations tag)
  declarations)

(defun ebox-style--validate-author-values (plist)
  "Reject values in author PLIST outside the public property grammars.
An ECSS schema may use nil as an internal initial value, but nil is not an
author value unless the public grammar is boolean or an optional anchor."
  (unless (ebox-style--valid-plist-p plist)
    (user-error "Ebox style declarations must be an even property list"))
  (cl-loop for (name value) on plist by #'cddr
           for property = (ebox-style--property name)
           when (and property
                     (null value)
                     (not (memq (plist-get property :validator)
                                '(boolean anchor))))
           do (error "ebox: invalid value for %S: nil"
                     (plist-get property :name)))
  plist)

(defun ebox-style-compile-form (tag plist)
  "Compile evaluated author PLIST once and validate it for TAG."
  (ebox-style-validate-form-declarations
   tag
   (ebox-style-compile-declarations
    (ebox-style--validate-author-values plist) t)))

(defun ebox-style-compile-rules (rules)
  "Compile ordered RULES through ECSS syntax and the strict Ebox schema.
Return detached (SELECTOR-AST . DECLARATIONS) pairs for Ebox `:ecss' rules
and style scopes.  RULES uses (SELECTOR PROPERTY VALUE ...) entries, with
string selectors and inert declaration values.  This function mutates no
input or stylesheet and evaluates no declaration values."
  (mapcar (lambda (rule)
            (cons (ecss-selector-parse (car rule))
                  (ebox-style-compile-declarations (cdr rule) t)))
          (ecss-validate-rules rules)))

(defconst ebox-style--id-to-name-table
  (let ((table (make-hash-table :test 'eq)))
    (dolist (property ebox-style--property-definitions table)
      (unless (plist-get property :shorthand)
        (puthash (plist-get property :id) (plist-get property :name) table))))
  "Map from canonical ECSS property schema ids to public Ebox keywords.")

(defun ebox-style--public-property-name (id)
  "Return canonical public Ebox keyword for schema ID, or ID when custom."
  (or (gethash id ebox-style--id-to-name-table) id))

(defun ebox-style--public-computed-values (style)
  "Return STYLE values using canonical public Ebox property names."
  (let ((values (ecss-computed-style-values style)) result)
    (dolist (property ebox-style--property-definitions)
      (unless (plist-get property :shorthand)
        (setq result
              (plist-put result (plist-get property :name)
                         (plist-get values (plist-get property :id))))))
    result))

(provide 'ebox-style)

;;; ebox-style.el ends here
