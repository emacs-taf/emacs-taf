;;; etaf-view.el --- Unified ETAF View grammar -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This file owns the small structural language shared by Hosts and
;; Components.  It deliberately does not render, mutate buffers, or implement
;; lifecycle.  `etaf-view' compiles one structural form into a short-lived
;; View value; the renderer lowers that value to Ebox later.

;;; Code:

(require 'cl-lib)

(declare-function ebox-style-canonical-name "ebox" (property))
(declare-function ebox-style-property-accepted-p "ebox" (tag property))
(declare-function ebox-style-schema-id "ebox" (property))

(defun etaf--ensure-ebox ()
  "Load `ebox' on demand when resolving Host style schema properties."
  (unless (featurep 'ebox)
    (require 'ebox)))

(define-error 'etaf-view-error "Invalid ETAF View")
(define-error 'etaf-view-syntax-error "Invalid ETAF View syntax"
  'etaf-view-error)
(define-error 'etaf-component-call-error "Invalid ETAF Component call"
  'etaf-view-error)

(cl-defstruct (etaf--view-node
               (:constructor etaf--view-node-create))
  "Internal normalized description of one Host View."
  name
  token
  props
  children)

(cl-defstruct (etaf--expr
               (:constructor etaf--expr-create))
  "Internal executable interpolation or compiler-owned structural program."
  (kind 'interpolation)
  token
  thunk
  range-snapshot
  range-key
  range-item)

(cl-defstruct (etaf--component-spec
               (:constructor etaf--component-spec-create))
  "Internal definition of one ETAF Component."
  name
  props
  binding-names
  definition-symbol
  defaults
  render
  setup
  styles
  validate
  view-p)

(cl-defstruct (etaf--component-call
               (:constructor etaf--component-call-create))
  "Internal Component invocation retained until rendering."
  spec
  props
  attrs
  slots)

(cl-defstruct (etaf--slot-input
               (:constructor etaf--slot-input-create))
  "Call-site contribution to a named Component slot."
  name
  children)

(cl-defstruct (etaf--slot-projection
               (:constructor etaf--slot-projection-create))
  "A Component View request for one slot and its fallback children."
  name
  token
  fallback
  captured-p content style-owners)

(defconst etaf--host-names
  '(text box fragment row column flex grid image)
  "Minimal unstyled Hosts implemented by ETAF core.

Product Components such as Button belong to `etaf-ui'; they are not added to
this list merely to make a demo convenient.  `image' renders one fixed-size
local media block through the Ebox image protocol; see `etaf--image-props'
for its :src, :columns, :rows, :adapter and :inset properties.")

(defconst etaf--host-marker 'etaf--host
  "Value stored in the View registry for a built-in Host.")

(defconst etaf--directive-properties '(:if :else-if :else :for)
  "Compiler-owned DSL properties rejected by ordinary node construction.")

(defconst etaf--semantic-props
  '(:class :id :role :disabled :tab-index :ref :use :translate
    :help-echo :pointer :hover-style :hover-content :drag-lock-modifier
    :drag-edge :hover-group :sticky :keymap :keys :help :focus-group
    :focus-scope :pane :region :on-direction :number-item :item-actions :key-cue)
  "ETAF Host metadata outside the Ebox style schema.")

(defun etaf--aria-property-p (property)
  "Return non-nil when PROPERTY is in the ETAF aria namespace."
  (and (keywordp property)
       (string-prefix-p ":aria-" (symbol-name property))))

(defun etaf--event-property-p (property)
  "Return non-nil when PROPERTY is an ETAF event callback property."
  (and (keywordp property)
       (string-prefix-p ":on-" (symbol-name property))))

(defun etaf--semantic-property-p (property)
  "Return non-nil when PROPERTY belongs to ETAF Runtime metadata."
  (or (memq property etaf--semantic-props)
      (etaf--aria-property-p property)
      (etaf--event-property-p property)))

(defun etaf--host-attribute-p (property)
  "Return non-nil when PROPERTY belongs to the shared Host attribute domain."
  (or (etaf--semantic-property-p property)
      (progn
        (etaf--ensure-ebox)
        (ebox-style-schema-id property))))

(defconst etaf--declarative-control-heads
  '(when unless cond let let*)
  "Declarative structural control-flow and lexical-binding heads in `etaf-view'.")

(defconst etaf--ordinary-elisp-heads
  '(and or not if case pcase if-let if-let* when-let when-let* and-let*
    letrec letrec* prog prog1 prog2 progn ignore
    while dolist dotimes cl-loop mapcar mapc mapcan
    cl-letf cl-labels cl-flet cl-block cl-return cl-return-from
    save-excursion save-restriction save-window-excursion save-current-buffer
    condition-case condition-case-unless-debug unwind-protect
    catch throw signal error user-error quote function lambda
    setq setq-default setf psetf psetq incf decf cl-incf cl-decf push pop
    funcall apply apply-partially eval macroexpand
    + - * / % = /= < > <= >= 1+ 1- max min
    format concat list cons append nconc reverse nreverse
    car cdr caar cadr cdar cddr nth nthcdr elt aref
    plist-get assq assoc memq member gethash puthash remhash
    etaf-value etaf-ref etaf-computed etaf-node etaf-view)
  "Elisp heads that must appear inside `expr', not as View children.")

(defvar etaf--view-registry (make-hash-table :test #'eq)
  "Registry of Hosts and Components used by structural View calls.")

(defvar etaf--component-declarations (make-hash-table :test #'eq :weakness 'key)
  "Library and declaration fingerprint for each loaded Component definition.
Metadata stays outside the spec so existing consumers' compiled constructors
remain valid when only the provider is upgraded.")

(defvar etaf--allow-component-redefinition nil
  "When non-nil, permit an explicit authoring tool to replace Components.

Normal ETAF loading keeps duplicate definitions as errors.  Tools such as a
source playground may bind this variable around an intentional reload after
disposing the old Runtime.")

(defvar etaf--on-registry-change nil
  "Optional zero-argument hook run when `etaf--view-registry' changes.")

(defvar etaf--compiling-component-props nil
  "Component prop names visible to the current DSL macro expansion.")

(defun etaf--syntax-error (format-string &rest arguments)
  "Signal a View syntax error formatted from FORMAT-STRING and ARGUMENTS."
  (signal 'etaf-view-syntax-error
          (list (apply #'format format-string arguments))))

(defun etaf--component-error (format-string &rest arguments)
  "Signal a Component call error formatted from FORMAT-STRING and ARGUMENTS."
  (signal 'etaf-component-call-error
          (list (apply #'format format-string arguments))))

(defun etaf--keyword-for-name (name)
  "Return the property keyword corresponding to symbol NAME."
  (intern (concat ":" (symbol-name name))))

(defun etaf--lazy-component-stub-p (entry)
  "Return non-nil when registry ENTRY is an unloaded lazy Component stub."
  (eq (car-safe entry) 'etaf--lazy-component))

(defun etaf--register-lazy-component (name feature)
  "Register Component NAME as a lazy stub resolved by `(require FEATURE)'."
  (let ((existing (gethash name etaf--view-registry))
        (def-sym (intern (format "%s--etaf-component-definition" name)))
        (stub (cons 'etaf--lazy-component feature)))
    (unless (boundp def-sym)
      (set def-sym stub))
    (unless (etaf--component-spec-p existing)
      (puthash name stub etaf--view-registry))
    stub))

(defun etaf--resolve-view-entry (name)
  "Return the Host marker or Component spec for NAME, loading lazy stubs."
  (let ((entry (gethash name etaf--view-registry)))
    (if (etaf--lazy-component-stub-p entry)
        (progn
          (require (cdr entry))
          (gethash name etaf--view-registry))
      entry)))

(defun etaf--register-component (name spec &optional declaration)
  "Register Component SPEC under exact registry NAME.
DECLARATION is its source fingerprint, or nil for previously compiled callers.
An unchanged declaration loaded from the same library reuses its definition.
Ordinary evaluation has no library identity and cannot replace a definition."
  (unless (and (symbolp name) (etaf--component-spec-p spec))
    (signal 'wrong-type-argument (list 'etaf--component-spec-p spec)))
  (let* ((raw-existing (gethash name etaf--view-registry))
         (existing (unless (etaf--lazy-component-stub-p raw-existing)
                     raw-existing))
         (previous (and existing (gethash existing etaf--component-declarations)))
         (library (and load-in-progress load-file-name
                       (file-name-sans-extension (file-truename load-file-name)))))
    (cond
     ((eq existing etaf--host-marker)
      (etaf--component-error "Component %S conflicts with a core Host" name))
     ((or (eq existing spec)
          (and previous library declaration (not etaf--allow-component-redefinition)
               (equal library (car previous))
               (equal declaration (cdr previous))))
      ;; Keep retained instances, captured values and compiled Views together;
      ;; loading bytecode after source must not replace their shared definition.
      existing)
     ((and existing (not etaf--allow-component-redefinition))
      (etaf--component-error "Component %S is already registered" name))
     (t
      (puthash name spec etaf--view-registry)
      (when (and library declaration)
        (puthash spec (cons library declaration) etaf--component-declarations))
      (when (and etaf--on-registry-change
                 (not (etaf--lazy-component-stub-p raw-existing)))
        (funcall etaf--on-registry-change))
      spec))))

(defun etaf--register-core-hosts ()
  "Register the exact core Host names."
  (dolist (name etaf--host-names)
    (puthash name etaf--host-marker etaf--view-registry)))

(etaf--register-core-hosts)

(defun etaf--validate-property-plist (props)
  "Validate evaluated View PROPS and return a defensive copy."
  (unless (and (proper-list-p props) (zerop (% (length props) 2)))
    (etaf--component-error "View properties must be keyword/value pairs: %S"
                           props))
  (let ((copy nil)
        (seen nil)
        (tail props))
    (while tail
      (let ((key (pop tail))
            (value (pop tail)))
        (unless (keywordp key)
          (etaf--component-error "View property name must be a keyword: %S"
                                 key))
        (when (memq key seen)
          (etaf--component-error "Duplicate View property: %S" key))
        (push key seen)
        (push key copy)
        (push value copy)))
    (nreverse copy)))

(defun etaf--resolve-property-value (value)
  "Resolve one lazily compiled property VALUE."
  (if (etaf--expr-p value)
      (etaf--resolve-property-value (funcall (etaf--expr-thunk value)))
    value))

(defun etaf--resolve-property-plist (props)
  "Resolve all lazy values in PROPS while preserving its keys.
PROPS itself is returned when it holds no lazy value; callers do not modify
the result."
  (if (not (cl-loop for (_key value) on props by #'cddr
                    thereis (etaf--expr-p value)))
      props
    (let ((copy nil)
          (tail props))
      (while tail
        (push (pop tail) copy)
        (push (etaf--resolve-property-value (pop tail)) copy))
      (nreverse copy))))

(defun etaf--property-domain-key (property)
  "Return PROPERTY's canonical Host-domain key."
  (etaf--ensure-ebox)
  (or (ebox-style-canonical-name property) property))

(defun etaf--plist-set (props key value)
  "Return PROPS with KEY set to VALUE while preserving source order."
  (if (plist-member props key)
      (let ((copy (copy-sequence props)))
        (plist-put copy key value)
        copy)
    (append props (list key value))))

(defun etaf--plist-remove-domain (props property)
  "Return PROPS without any alias in PROPERTY's canonical domain."
  (let ((domain (etaf--property-domain-key property)))
    (cl-loop for (key value) on props by #'cddr
             unless (eq (etaf--property-domain-key key) domain)
             append (list key value))))

(defun etaf--class-tokens (value)
  "Return normalized class tokens from resolved VALUE."
  (cond
   ((null value) nil)
   ((stringp value) (split-string value "[[:space:]]+" t))
   ((symbolp value) (list (symbol-name value)))
   ((proper-list-p value)
    (cl-mapcan #'etaf--class-tokens value))
   (t
    (etaf--component-error "Invalid class value: %S" value))))

(defun etaf--merge-class-values (root-value caller-value)
  "Return stable union of ROOT-VALUE and CALLER-VALUE class tokens."
  (let (seen result)
    (dolist (token (append (etaf--class-tokens root-value)
                           (etaf--class-tokens caller-value)))
      (unless (member token seen)
        (push token seen)
        (push token result)))
    (nreverse result)))

(defun etaf--compose-event-callbacks (primary secondary)
  "Compose PRIMARY then SECONDARY, preserving the primary return value.
An error stops the chain.  This shared value operation lives with View
composition so pure render and Runtime Behavior use the same contract."
  (dolist (callback (list primary secondary))
    (unless (or (null callback) (functionp callback))
      (etaf--component-error "Event callback must be a function or nil: %S"
                             callback)))
  (cond
   ((null primary) secondary)
   ((null secondary) primary)
   (t
    (lambda (&rest arguments)
      (prog1 (apply primary arguments)
        (apply secondary arguments))))))

(defun etaf--owned-semantic-property-p (property)
  "Return non-nil when fallthrough PROPERTY must preserve root semantics."
  (or (eq property :role)
      (and (etaf--aria-property-p property)
           (not (memq property '(:aria-label :aria-description))))))

(defun etaf--merge-use-input (root-value caller-value)
  "Concatenate possibly lazy ROOT-VALUE and CALLER-VALUE Behavior sources.
Runtime validates all names before installing any resources."
  (let ((root (etaf--resolve-property-value root-value))
        (caller (etaf--resolve-property-value caller-value)))
    (append (if (proper-list-p root) root (list root))
            (if (proper-list-p caller) caller (list caller)))))

(defun etaf--lazy-merge (function &rest inputs)
  "Combine INPUTS with FUNCTION, deferring when any input is lazy.
Static inputs combine now; otherwise the result is a property thunk that
resolves every input when the consuming Host evaluates it."
  (if (cl-some #'etaf--expr-p inputs)
      (etaf--expr-create
       :thunk (lambda ()
                (apply function (mapcar #'etaf--resolve-property-value inputs))))
    (apply function inputs)))

(defun etaf--merge-host-attrs (props attrs &optional tag component-name)
  "Merge caller ATTRS into root Host PROPS for TAG.
Non-nil visual attributes override defaults; class and Behavior sources merge.
Callbacks append, disabled combines with OR, and owned semantic conflicts
are rejected.  Lazy inputs stay lazy so the consuming Host tracks them.
COMPONENT-NAME labels diagnostics."
  (etaf--ensure-ebox)
  (let ((result (copy-sequence props))
        (tail attrs))
    (while tail
      (let* ((key (pop tail))
             (value (pop tail))
             (style-p (not (null (ebox-style-schema-id key)))))
        (when (and tag style-p
                   (not (ebox-style-property-accepted-p tag key)))
          (etaf--component-error
           "Component %S root Host %S rejects attribute %S"
           component-name tag key))
        (cond
         ((eq key :class)
          (setq result
                (etaf--plist-set
                 result :class
                 (etaf--lazy-merge #'etaf--merge-class-values
                                   (plist-get result :class) value))))
         ((etaf--event-property-p key)
          (setq result
                (etaf--plist-set
                 result key
                 (etaf--lazy-merge #'etaf--compose-event-callbacks
                                   (plist-get result key) value))))
         ((eq key :use)
          (setq result
                (etaf--plist-set
                 result key
                 (etaf--lazy-merge #'etaf--merge-use-input
                                   (plist-get result key) value))))
         ((eq key :keys)
          ;; The caller's bindings come first so they shadow the root's.
          (setq result
                (etaf--plist-set
                 result key
                 (etaf--lazy-merge (lambda (inner outer) (append outer inner))
                                   (plist-get result key) value))))
         ((eq key :disabled)
          (setq result
                (etaf--plist-set
                 result key
                 (etaf--lazy-merge
                  (lambda (inner outer)
                    (unless (and (memq inner '(nil t)) (memq outer '(nil t)))
                      (etaf--component-error
                       "Component %S :disabled must be boolean" component-name))
                    (or inner outer))
                  (plist-get result key) value))))
         (style-p
          (let* ((domain (etaf--property-domain-key key))
                 (old (cl-loop for (k v) on result by #'cddr
                               when (eq (etaf--property-domain-key k) domain)
                               return v)))
            (cond
             ((etaf--expr-p value)
              (setq result
                    (append (etaf--plist-remove-domain result key)
                            (list key (etaf--lazy-merge
                                       (lambda (outer inner) (or outer inner))
                                       value old)))))
             (value
              (setq result
                    (append (etaf--plist-remove-domain result key)
                            (list key value)))))))
         ((and (etaf--owned-semantic-property-p key)
               (plist-member result key))
          (setq result
                (etaf--plist-set
                 result key
                 (etaf--lazy-merge
                  (lambda (inner outer)
                    (unless (equal inner outer)
                      (etaf--component-error
                       "Component %S root Host %S owns %S; conflicting fallthrough value %S"
                       component-name tag key outer))
                    inner)
                  (plist-get result key) value))))
         ((plist-member result key)
          (setq result (etaf--plist-set result key value)))
         (t
          (setq result (append result (list key value)))))))
    result))

(defun etaf--forward-component-attrs (call attrs component-name)
  "Return copied root Component CALL receiving caller ATTRS.
COMPONENT-NAME identifies the forwarding owner for diagnostics."
  (let* ((copy (copy-sequence call))
         (spec (etaf--component-call-spec call))
         (declared (etaf--component-spec-prop-keys spec))
         (props (copy-sequence (etaf--component-call-props call)))
         (forwarded (copy-sequence (etaf--component-call-attrs call)))
         (tail attrs))
    (while tail
      (let ((key (pop tail))
            (value (pop tail)))
        (if (memq key declared)
            ;; Consuming a declared prop must retain the inner declaration
            ;; and the outer subscription, and must not forward either twice.
            (setq props
                  (etaf--merge-host-attrs props (list key value)
                                         nil component-name))
          (setq forwarded
                (etaf--merge-host-attrs
                 forwarded (list key value) nil component-name)))))
    (setf (etaf--component-call-props copy) props
          (etaf--component-call-attrs copy) forwarded)
    copy))

(defun etaf--apply-component-attrs (value attrs component-name)
  "Apply resolved fallthrough ATTRS to COMPONENT-NAME root VALUE."
  (if (null attrs)
      value
    (cond
     ((stringp value)
      (etaf--view-node-create
       :name 'text :props (copy-sequence attrs) :children (list value)))
     ((etaf--view-node-p value)
      (when (eq (etaf--view-node-name value) 'fragment)
        (etaf--component-error
         "Component %S has multiple roots; Host attrs have no target"
         component-name))
      (let ((copy (copy-sequence value)))
        (setf (etaf--view-node-props copy)
              (etaf--merge-host-attrs
               (etaf--view-node-props value) attrs
               (etaf--view-node-name value) component-name))
        copy))
     ((etaf--component-call-p value)
      (etaf--forward-component-attrs value attrs component-name))
     (t
      (etaf--component-error
       "Component %S cannot apply Host attrs to %S" component-name value)))))

(defun etaf--validate-key (key)
  "Validate identity KEY and return its immutable boundary value."
  (unless (and key (or (symbolp key) (stringp key) (integerp key)))
    (etaf--component-error
     "View keys must be non-nil symbols, integers, or strings: %S" key))
  (if (stringp key) (copy-sequence key) key))

(defvar etaf--prop-key-cache (make-hash-table :test #'eq)
  "Memoized mapping from ordinary prop symbols to `:prop' keywords.")

(defvar etaf--component-prop-keys-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak `eq' cache mapping each `etaf--component-spec' to declared keywords.")

(defun etaf--component-prop-key (name)
  "Return the keyword used to pass Component prop NAME."
  (if (keywordp name)
      name
    (or (gethash name etaf--prop-key-cache)
        (puthash name (etaf--keyword-for-name name) etaf--prop-key-cache))))

(defun etaf--component-spec-prop-keys (spec)
  "Return cached list of declared prop keywords for Component SPEC."
  (let ((props (etaf--component-spec-props spec)))
    (and props
         (or (gethash spec etaf--component-prop-keys-cache)
             (puthash spec (mapcar #'etaf--component-prop-key props)
                      etaf--component-prop-keys-cache)))))

(defun etaf--partition-component-input (spec props &optional prevalidated-p)
  "Partition SPEC input PROPS into business props and Host attrs.
Return `(BUSINESS ATTRS)'.  `:key' remains framework-owned input metadata.
When PREVALIDATED-P is non-nil, PROPS is already a duplicate-free keyword plist."
  (let ((tail (if prevalidated-p props (etaf--validate-property-plist props))))
    (if (null tail)
        '(nil nil)
      (let ((declared (etaf--component-spec-prop-keys spec))
            (domain-count 0)
            seen-domains
            domain-table
            business
            attrs)
        (while tail
          (let ((key (pop tail))
                (value (pop tail)))
            (cond
             ((or (eq key :key) (memq key declared))
              (push key business)
              (push value business))
             ((etaf--host-attribute-p key)
              (let ((domain (etaf--property-domain-key key)))
                (when (if domain-table
                          (gethash domain domain-table)
                        (memq domain seen-domains))
                  (etaf--component-error
                   "Duplicate Component Host attribute domain: %S" key))
                (cond
                 (domain-table
                  (puthash domain t domain-table))
                 ((< (setq domain-count (1+ domain-count)) 16)
                  (push domain seen-domains))
                 (t
                  (setq domain-table (make-hash-table :test #'eq :size 32))
                  (dolist (old (cons domain seen-domains))
                    (puthash old t domain-table))))
                (push domain attrs)
                (push value attrs)))
             (t
              (etaf--component-error
               "Unknown prop or Host attribute %S for Component %S"
               key (etaf--component-spec-name spec))))))
        (list (nreverse business) (nreverse attrs))))))

(defun etaf--component-business-props (call)
  "Return CALL's declared business props without framework `:key'."
  (cl-loop for (key value) on (etaf--component-call-props call) by #'cddr
           unless (eq key :key)
           append (list key value)))

(defun etaf--typed-view-child-p (value)
  "Return non-nil when VALUE is one already validated View child."
  (or (null value)
      (stringp value)
      ;; Code-mode setup may retain a structural program (for example, a
      ;; direct Range expression) and pass that opaque value to `etaf-node'.
      ;; It is still validated and interpreted only at the renderer boundary;
      ;; arbitrary lists remain rejected here.
      (etaf--expr-p value)
      (etaf--view-node-p value)
      (etaf--component-call-p value)
      (etaf--slot-projection-p value)))

(defun etaf--validate-component-render-result (value component-name)
  "Return typed VALUE or reject COMPONENT-NAME's ambiguous render result."
  (unless (etaf--typed-view-child-p value)
    (etaf--component-error
     "Component %S must render nil, a string, or one typed View; got %S"
     component-name value))
  value)

(defun etaf--validate-code-children (children context)
  "Return a detached CHILDREN spine after typed validation for CONTEXT.
CONTEXT is a node tag symbol or a string naming the children's owner."
  (unless (proper-list-p children)
    (etaf--component-error "%s children must be a proper list: %S"
                           (etaf--children-context context) children))
  (dolist (child children)
    (unless (etaf--typed-view-child-p child)
      (etaf--component-error
       "%s child must be nil, string, or typed View: %S"
       (etaf--children-context context) child)))
  (copy-sequence children))

(defun etaf--children-context (context)
  "Return CONTEXT, a node tag symbol or owner string, as message text."
  (if (symbolp context) (format "Node %S" context) context))

(defun etaf--validate-code-slots (slots)
  "Return typed named SLOTS as internal slot inputs."
  (unless (proper-list-p slots)
    (etaf--component-error "Named slots must be a proper alist: %S" slots))
  (let (seen result)
    (dolist (entry slots (nreverse result))
      (unless (and (consp entry)
                   (symbolp (car entry))
                   (not (keywordp (car entry)))
                   (not (memq (car entry) '(nil t))))
        (etaf--component-error "Invalid named slot entry: %S" entry))
      (when (memq (car entry) seen)
        (etaf--component-error "Duplicate Component slot %S" (car entry)))
      (push (car entry) seen)
      (push (etaf--slot-input-create
             :name (car entry)
             :children (etaf--validate-code-children
                        (cdr entry) (format "Slot %S" (car entry))))
            result))))

;;;###autoload
(defun etaf-node (tag props children &optional named-slots)
  "Construct one typed View node from evaluated ordinary Elisp values.
TAG is an exact Host or Component registry symbol.  PROPS is a keyword plist,
CHILDREN is a list of typed View children, and NAMED-SLOTS is a Component-only
alist from stable slot symbols to typed child lists."
  (unless (symbolp tag)
    (etaf--component-error "Node tag must be a symbol: %S" tag))
  (setq props (etaf--validate-property-plist props))
  (dolist (directive etaf--directive-properties)
    (when (plist-member props directive)
      (etaf--component-error
       "Code node %S rejects DSL directive %S" tag directive)))
  (when (plist-member props :key)
    (setq props
          (plist-put props :key
                     (etaf--validate-key (plist-get props :key)))))
  (let* ((entry (etaf--resolve-view-entry tag))
         (children (etaf--validate-code-children children tag))
         (slot-inputs (etaf--validate-code-slots named-slots)))
    (when (and slot-inputs (eq entry etaf--host-marker))
      (etaf--component-error "Host %S does not accept named slots" tag))
    (etaf--view-call tag props (append children slot-inputs) nil t)))

(defun etaf--text-view-from-string (value)
  "Return one normalized Text View containing string VALUE."
  (etaf--view-node-create :name 'text :props nil :children (list value)))

(defun etaf--normalize-structural-child (child)
  "Normalize static structural CHILD without evaluating expressions."
  (cond
   ((stringp child) (etaf--text-view-from-string child))
   ((etaf--slot-input-p child)
    (let ((copy (copy-sequence child)))
      (setf (etaf--slot-input-children copy)
            (mapcar #'etaf--normalize-structural-child
                    (etaf--slot-input-children child)))
      copy))
   (t child)))

(defun etaf--explicit-key-p (item)
  "Return non-nil when View ITEM carries an explicit `:key'."
  (cond
   ((etaf--view-node-p item) (plist-get (etaf--view-node-props item) :key))
   ((etaf--component-call-p item)
    (plist-get (etaf--component-call-props item) :key))
   ((etaf--slot-projection-p item)
    (and (etaf--slot-projection-captured-p item)
         (etaf--explicit-key-p
          (car (etaf--slot-content-children
                (etaf--slot-projection-content item))))))))

(defun etaf--row-items-with-key (items key)
  "Attach static `:key' KEY to single-root row ITEMS without dynamic holes."
  (if (and key items (null (cdr items)))
      (list (etaf--item-with-key (car items) key))
    items))

(defun etaf--item-with-key (item key)
  "Return a copy of single View ITEM carrying static `:key' KEY when absent."
  (cond
   ((and (etaf--view-node-p item)
         (not (plist-member (etaf--view-node-props item) :key)))
    (let ((copy (copy-sequence item)))
      (setf (etaf--view-node-props copy)
            (append (etaf--view-node-props item) (list :key key)))
      copy))
   ((and (etaf--component-call-p item)
         (not (plist-member (etaf--component-call-props item) :key)))
    (let ((copy (copy-sequence item)))
      (setf (etaf--component-call-props copy)
            (append (etaf--component-call-props item) (list :key key)))
      copy))
   (t item)))

(defun etaf--view-call (name props children &optional token prevalidated-p)
  "Construct NAME from PROPS and CHILDREN, retaining optional site TOKEN.
When PREVALIDATED-P is non-nil, PROPS is already a fresh duplicate-free plist."
  (unless (symbolp name)
    (etaf--syntax-error "View name must be a symbol: %S" name))
  (unless prevalidated-p
    (setq props (etaf--validate-property-plist props)))
  (let* ((entry (etaf--resolve-view-entry name))
         (host-name (and (eq entry etaf--host-marker)
                         name))
         (children
          (if (eq host-name 'text)
              children
            (mapcar #'etaf--normalize-structural-child children))))
    (cond
     ((eq entry etaf--host-marker)
      (when (and (eq host-name 'text) (/= (length children) 1))
        (etaf--syntax-error
         "Text requires exactly one string or expr payload"))
      (when (plist-member props :key)
        (let* ((raw-key (plist-get props :key))
               (key (etaf--validate-key (etaf--resolve-property-value raw-key))))
          (when (etaf--expr-p raw-key)
            (setq props (etaf--plist-set props :key key)))))
      (etaf--view-node-create
       :name host-name
       :token token
       :props props
       :children children))
     ((etaf--component-spec-p entry)
      (pcase-let* ((`(,business-props ,attrs)
                    (etaf--partition-component-input entry props t)))
        (when (and (plist-member business-props :key)
                   (etaf--expr-p (plist-get business-props :key)))
          (setq business-props
                (etaf--plist-set
                 business-props :key
                 (etaf--validate-key
                  (etaf--resolve-property-value (plist-get business-props :key))))))
        (let (default-children named-slots)
        (dolist (child children)
          (if (etaf--slot-input-p child)
              (progn
                (when (assq (etaf--slot-input-name child) named-slots)
                  (etaf--component-error
                   "Duplicate Component slot %S" (etaf--slot-input-name child)))
                (push (cons (etaf--slot-input-name child)
                            (etaf--slot-input-children child))
                      named-slots))
            (push child default-children)))
        (setq default-children (nreverse default-children)
              named-slots (nreverse named-slots))
        (when (and default-children (assq 'default named-slots))
          (etaf--component-error
           "Component default slot has both children and an explicit input"))
        (etaf--component-call-create
         :spec entry
         :props business-props
         :attrs attrs
         :slots (if default-children
                    (cons (cons 'default default-children) named-slots)
                  named-slots)))))
     (t
      (etaf--component-error "Unknown ETAF Host or Component: %S" name)))))

(provide 'etaf-view)

;;; etaf-view.el ends here
