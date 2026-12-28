;;; etaf-compiler.el --- Unified ETAF View blueprint compiler -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Single unified blueprint compiler for `etaf-view' and Component `:view'
;; definitions.  Every structural construct -- including `:if'/`:else-if'/`:else',
;; `:for', `when', `unless', `cond', `let', `let*', and `slot' -- lowers through
;; the same blueprint compiler so static subtrees inside branches, loops,
;; bindings, and slots share cached View values while dynamic holes and child
;; lists assemble in linear time.

;;; Code:

(require 'cl-lib)
(require 'etaf-view)

(defconst etaf-compiler-blueprint-abi "etaf-view-blueprint/3")

(defconst etaf-compiler--missing (make-symbol "etaf-compiled-missing")
  "Unique sentinel distinguishing an absent compiled cache entry.")

(defvar etaf-compiler--block-memo
  (make-hash-table :test #'eq :weakness 'key)
  "Weak `eq' memo table mapping each compiled BLOCK to `[EPOCH VALUE TOKEN]'.")

(defvar etaf-compiler--static-cache (make-hash-table :test #'equal))
(defvar etaf-compiler--site-token-cache (make-hash-table :test #'equal))
(defvar etaf-compiler--registry-epoch 0)

(defvar etaf-compiler--programs nil
  "Reversed list of hole program forms accumulated during one compilation.")

(defvar etaf-compiler--hole-count 0
  "Number of holes accumulated during one compilation.")

(defun etaf-compiler-note-registry-change ()
  "Invalidate the static Component-call cache after a registry change."
  (cl-incf etaf-compiler--registry-epoch)
  (clrhash etaf-compiler--static-cache))

(setq etaf--on-registry-change #'etaf-compiler-note-registry-change)

(defun etaf-compiler--site-token (blueprint block &optional memo)
  "Return the stable opaque token for compiled BLOCK in BLUEPRINT."
  (let* ((memo (or memo (gethash block etaf-compiler--block-memo)
                   (puthash block (vector -1 nil nil)
                            etaf-compiler--block-memo)))
         (fast (aref memo 2)))
    (or fast
        (let* ((id (plist-get blueprint :id))
               (path (plist-get block :path))
               (key (list id path))
               (token (gethash key etaf-compiler--site-token-cache
                               etaf-compiler--missing)))
          (when (eq token etaf-compiler--missing)
            (setq token (list 'etaf-compiled-site id path))
            (puthash key token etaf-compiler--site-token-cache))
          (aset memo 2 token)
          token))))

(defun etaf-compiler--add-hole (program-form)
  "Register PROGRAM-FORM as the next dynamic hole and return its index."
  (let ((index etaf-compiler--hole-count))
    (setq etaf-compiler--hole-count (1+ index))
    (push program-form etaf-compiler--programs)
    index))

;;;; Grammar parsing and validation

(defun etaf-compiler--parse-expr-form (items)
  "Return the sole ordinary Elisp form from interpolation ITEMS."
  (unless (= (length items) 1)
    (etaf--syntax-error "Expr accepts exactly one form: (expr FORM)"))
  (car items))

(defun etaf-compiler--unwrap-property-expr (form)
  "Unwrap optional `(expr FORM)' syntax in attribute value position."
  (if (and (consp form) (eq (car form) 'expr))
      (etaf-compiler--parse-expr-form (cdr form))
    form))

(defun etaf-compiler--parse-attributes-and-children (items)
  "Split structural ITEMS into `(PROPS . CHILDREN)'.
All keyword attributes must precede the first non-keyword child."
  (let (props children seen children-started)
    (while items
      (let ((item (pop items)))
        (if (keywordp item)
            (progn
              (when children-started
                (etaf--syntax-error
                 "Attributes must precede children; found %S after a child"
                 item))
              (unless items
                (etaf--syntax-error "Missing value for View property %S" item))
              (when (memq item seen)
                (etaf--syntax-error "Duplicate View property %S" item))
              (push item seen)
              (push item props)
              (push (pop items) props))
          (setq children-started t)
          (push item children))))
    (cons (nreverse props) (nreverse children))))

(defun etaf-compiler--constant-slot-name (form)
  "Return the static slot symbol represented by FORM, or signal an error."
  (unless (and (consp form)
               (eq (car form) 'quote)
               (null (cddr form)))
    (etaf--syntax-error "Slot names must be quoted stable symbols: %S" form))
  (let ((name (cadr form)))
    (unless (and (symbolp name) (not (keywordp name))
                 (not (memq name '(nil t))))
      (etaf--syntax-error
       "Slot names must be stable non-keyword symbols: %S" form))
    name))

(defun etaf-compiler--ordinary-expression-head-p (head)
  "Return non-nil when symbol HEAD is a reserved Elisp expression operator."
  (and (symbolp head)
       (or (memq head etaf--ordinary-elisp-heads)
           (special-form-p head))))

(defun etaf-compiler--validate-let-bindings (head bindings)
  "Validate lexical BINDINGS for declarative `let' or `let*' HEAD."
  (unless (proper-list-p bindings)
    (etaf--syntax-error "%S bindings must be a proper list: %S" head bindings))
  (dolist (binding bindings)
    (unless (or (and (symbolp binding) (not (keywordp binding))
                     (not (memq binding '(nil t))))
                (and (proper-list-p binding)
                     (<= 1 (length binding) 2)
                     (symbolp (car binding))
                     (not (keywordp (car binding)))
                     (not (memq (car binding) '(nil t)))))
      (etaf--syntax-error "Invalid %S binding: %S" head binding))))

(defun etaf-compiler--view-form-parts (form)
  "Return parsed `(TAG PROPS CHILDREN)' for directive-capable FORM."
  (unless (and (consp form) (symbolp (car form))
               (not (memq (car form) '(expr slot)))
               (not (memq (car form) etaf--declarative-control-heads)))
    (etaf--syntax-error "Directive requires a View node: %S" form))
  (let ((parts (etaf-compiler--parse-attributes-and-children (cdr form))))
    (list (car form) (car parts) (cdr parts))))

(defun etaf-compiler--view-directive-properties (props)
  "Return directive entries present in raw PROPS."
  (let (out)
    (while props
      (let ((key (pop props))
            (value (pop props)))
        (when (memq key etaf--directive-properties)
          (push key out)
          (push value out))))
    (nreverse out)))

(defun etaf-compiler--validate-directive-set (directives)
  "Validate one node's raw DIRECTIVES and return them."
  (let ((branch-count
         (cl-count-if (lambda (key) (plist-member directives key))
                      '(:if :else-if :else))))
    (when (> branch-count 1)
      (etaf--syntax-error "A View node accepts one branch directive"))
    (when (and (> branch-count 0) (plist-member directives :for))
      (etaf--syntax-error "Branch directives cannot share a node with :for"))
    (when (and (plist-member directives :else)
               (not (eq (plist-get directives :else) t)))
      (etaf--syntax-error ":else requires literal t")))
  directives)

(defun etaf-compiler--view-without-directives (form &optional strip-key)
  "Return raw View FORM without compiler directive properties.
When STRIP-KEY is non-nil, also omit `:key' (owned by the enclosing `:for')."
  (pcase-let ((`(,tag ,props ,children) (etaf-compiler--view-form-parts form)))
    (let (kept)
      (while props
        (let ((key (pop props))
              (value (pop props)))
          (unless (or (memq key etaf--directive-properties)
                      (and strip-key (eq key :key)))
            (push key kept)
            (push value kept))))
      (cons tag (nconc (nreverse kept) children)))))

(defun etaf-compiler--form-directives (form)
  "Return validated compiler directives from raw View FORM, or nil."
  (when (and (consp form) (symbolp (car form))
             (not (memq (car form) '(expr slot)))
             (not (memq (car form) etaf--declarative-control-heads)))
    (let ((props (car (etaf-compiler--parse-attributes-and-children (cdr form)))))
      (etaf-compiler--validate-directive-set
       (etaf-compiler--view-directive-properties props)))))

;;;; Blueprint lowering

(defun etaf-compiler--literal (form)
  "Return `(t . VALUE)' when FORM is a portable literal, otherwise nil."
  (cond
   ((or (null form) (eq form t) (numberp form) (stringp form)
        (characterp form) (keywordp form))
    (cons t form))
   ((and (consp form) (eq (car form) 'quote) (null (cddr form)))
    (cons t (cadr form)))
   (t nil)))

(defun etaf-compiler--compile-property (form)
  "Compile property FORM into a static or hole descriptor."
  (let ((unwrapped (etaf-compiler--unwrap-property-expr form)))
    (if-let* ((literal (etaf-compiler--literal unwrapped)))
        (list :kind 'static :value (cdr literal))
      (list :kind 'hole
            :index (etaf-compiler--add-hole `(lambda () ,unwrapped))))))

(defun etaf-compiler--program-block (kind lambda-form path)
  "Emit a structural block of KIND at PATH backed by LAMBDA-FORM."
  (list :kind kind :path path
        :hole (etaf-compiler--add-hole lambda-form)
        :static-p nil))

(defun etaf-compiler--compile-branch-chain (first rest path _slot-mode)
  "Compile `:if' FIRST and adjacent `:else-if'/`:else' arms from REST.
Return `(BLOCK . REMAINING)'."
  (let ((arms nil)
        (remaining rest)
        (saw-else nil)
        done)
    (cl-labels
        ((add-arm (form kind condition)
           (let ((parts (etaf-compiler--view-form-parts form)))
             (etaf-compiler--validate-directive-set
              (etaf-compiler--view-directive-properties (nth 1 parts)))
             (push (list kind condition
                         (etaf-compiler-expand-view
                          (etaf-compiler--view-without-directives form)
                          :projection))
                   arms))))
      (let ((directives (etaf-compiler--view-directive-properties
                         (nth 1 (etaf-compiler--view-form-parts first)))))
        (add-arm first :if (etaf-compiler--unwrap-property-expr
                            (plist-get directives :if))))
      (while (and remaining (not done))
        (let* ((candidate (car remaining))
               (directives (etaf-compiler--form-directives candidate)))
          (cond
           ((and directives (plist-member directives :else-if))
            (when saw-else
              (etaf--syntax-error ":else-if cannot follow :else"))
            (add-arm candidate :else-if
                     (etaf-compiler--unwrap-property-expr
                      (plist-get directives :else-if)))
            (setq remaining (cdr remaining)))
           ((and directives (plist-member directives :else))
            (when saw-else
              (etaf--syntax-error "A branch chain accepts one :else"))
            (setq saw-else t)
            (add-arm candidate :else (plist-get directives :else))
            (setq remaining (cdr remaining)))
           (t (setq done t))))))
    (let* ((ordered (nreverse arms))
           (tok (make-symbol "token"))
           (arm-var (make-symbol "arm"))
           (index -1)
           (snapshot-clauses
            (mapcar (lambda (arm)
                      (cl-incf index)
                      (if (eq (car arm) :else)
                          `(t ,index)
                        `(,(nth 1 arm) ,index)))
                    ordered))
           (item-clauses
            (let ((i -1))
              (mapcar (lambda (arm) `(,(cl-incf i) ,(nth 2 arm))) ordered))))
      (cons
       (etaf-compiler--program-block
        'branch
        `(lambda (,tok)
           (etaf--expr-create
            :kind 'branch
            :token ,tok
            :range-snapshot (lambda () (cond ,@snapshot-clauses))
            :range-item (lambda (,arm-var) (pcase ,arm-var ,@item-clauses))
            :thunk nil))
        path)
       remaining))))

(defun etaf-compiler--compile-for (form path _slot-mode)
  "Compile one keyed `:for' View FORM at PATH."
  (pcase-let* ((`(,_tag ,props ,_children) (etaf-compiler--view-form-parts form))
               (directives (etaf-compiler--validate-directive-set
                            (etaf-compiler--view-directive-properties props)))
               (for-form (plist-get directives :for)))
    (when (cl-some (lambda (key) (plist-member directives key))
                   '(:if :else-if :else))
      (etaf--syntax-error "Branch directives cannot share a node with :for"))
    (unless (and (proper-list-p for-form) (= (length for-form) 2)
                 (symbolp (car for-form))
                 (not (keywordp (car for-form)))
                 (not (memq (car for-form) '(nil t))))
      (etaf--syntax-error ":for must be (ITEM ITEMS): %S" for-form))
    (when (memq (car for-form) etaf--compiling-component-props)
      (etaf--syntax-error ":for item %S conflicts with a Component prop"
                          (car for-form)))
    (unless (plist-member props :key)
      (etaf--syntax-error ":for requires an explicit :key"))
    (let* ((item (car for-form))
           (items-form (cadr for-form))
           (key-form (etaf-compiler--unwrap-property-expr (plist-get props :key)))
           (cell (make-symbol "item-cell"))
           (tok (make-symbol "token"))
           (items-sym (make-symbol "items"))
           (body-code (etaf-compiler-expand-view
                       (etaf-compiler--view-without-directives form t)
                       :projection)))
      (etaf-compiler--program-block
       'keyed-list
       `(lambda (,tok)
          (etaf--expr-create
           :kind 'keyed-list
           :token ,tok
           :range-snapshot
           (lambda ()
             (let ((,items-sym ,items-form))
               (unless (proper-list-p ,items-sym)
                 (etaf--component-error
                  ":for collection must be a proper list: %S" ,items-sym))
               ,items-sym))
           :range-key (lambda (,item) (etaf--validate-key ,key-form))
           :range-item
           (lambda (,cell)
             (cl-symbol-macrolet ((,item (etaf-value ,cell)))
               ,body-code))))
       path))))

(defun etaf-compiler--compile-when (head items path _slot-mode)
  "Compile declarative `(when COND BODY...)' or `(unless ...)' at PATH."
  (unless (>= (length items) 2)
    (etaf--syntax-error "%S requires a condition and at least one View body" head))
  (let* ((condition (car items))
         (test (if (eq head 'unless) `(not ,condition) condition))
         (body-code (etaf-compiler--expand-body (cdr items) :projection))
         (tok (make-symbol "token"))
         (arm-var (make-symbol "arm")))
    (etaf-compiler--program-block
     'branch
     `(lambda (,tok)
        (etaf--expr-create
         :kind 'branch
         :token ,tok
         :range-snapshot (lambda () (when ,test 0))
         :range-item (lambda (,arm-var) (when (eql ,arm-var 0) ,body-code))
         :thunk nil))
     path)))

(defun etaf-compiler--compile-cond (clauses path _slot-mode)
  "Compile declarative `(cond (TEST BODY...) ...)' at PATH."
  (unless (proper-list-p clauses)
    (etaf--syntax-error "cond requires a list of (TEST BODY...) clauses"))
  (let ((compiled-arms nil)
        (snapshot-clauses nil)
        (index 0))
    (dolist (clause clauses)
      (unless (and (proper-list-p clause) (>= (length clause) 2))
        (etaf--syntax-error "cond clause must be (TEST BODY...): %S" clause))
      (push `(,(car clause) ,index) snapshot-clauses)
      (push `(,index ,(etaf-compiler--expand-body (cdr clause) :projection))
            compiled-arms)
      (cl-incf index))
    (let ((tok (make-symbol "token"))
          (arm-var (make-symbol "arm")))
      (etaf-compiler--program-block
       'branch
       `(lambda (,tok)
          (etaf--expr-create
           :kind 'branch
           :token ,tok
           :range-snapshot (lambda () (cond ,@(nreverse snapshot-clauses)))
           :range-item (lambda (,arm-var) (pcase ,arm-var ,@(nreverse compiled-arms)))
           :thunk nil))
       path))))

(defun etaf-compiler--compile-let (head items path _slot-mode)
  "Compile declarative `(let (BINDINGS...) BODY...)' or `let*' at PATH."
  (unless (>= (length items) 2)
    (etaf--syntax-error "%S requires bindings and at least one View body" head))
  (let ((bindings (car items))
        (body (cdr items)))
    (etaf-compiler--validate-let-bindings head bindings)
    (let ((body-code (etaf-compiler--expand-body body :projection)))
      (etaf-compiler--program-block
       'expr `(lambda () (,head ,bindings ,body-code)) path))))

(defun etaf-compiler--compile-slot (items path slot-mode)
  "Compile a `slot' form with ITEMS at PATH under SLOT-MODE."
  (let* ((parts (etaf-compiler--parse-attributes-and-children items))
         (props (car parts))
         (children (cdr parts))
         (name-supplied-p (plist-member props :name))
         (name (if name-supplied-p
                   (etaf-compiler--constant-slot-name (plist-get props :name))
                 'default)))
    (unless (or (null props)
                (and (= (length props) 2) (eq (car props) :name)))
      (etaf--syntax-error "Slot accepts only the optional :name attribute"))
    (let* ((effective-mode (if (and (eq slot-mode :input)
                                    name-supplied-p
                                    children)
                               :input
                             :projection))
           (compiled (etaf-compiler--compile-children children path :projection))
           (all-static (cl-every (lambda (b) (plist-get b :static-p)) compiled)))
      (list :kind 'slot :name name :slot-mode effective-mode :path path
            :children compiled :static-p all-static))))

(defun etaf-compiler--compile-node (form path _slot-mode)
  "Compile Host or Component node FORM at PATH."
  (let* ((parts (etaf-compiler--parse-attributes-and-children (cdr form)))
         (props (car parts))
         (raw-children (cdr parts))
         (children
          (if (and (eq (car form) 'text)
                   (= (length raw-children) 1)
                   (let ((only (car raw-children)))
                     (and (not (null only))
                          (not (stringp only))
                          (not (and (consp only)
                                    (memq (car only) '(expr slot)))))))
              (list `(expr ,(car raw-children)))
            raw-children))
         (host-view-p (eq (gethash (car form) etaf--view-registry)
                          etaf--host-marker))
         (child-slot-mode (if host-view-p :projection :input))
         (compiled-props nil)
         (all-static t))
    (while props
      (let* ((key (pop props))
             (value (pop props))
             (descriptor (etaf-compiler--compile-property value)))
        (unless (eq (plist-get descriptor :kind) 'static)
          (setq all-static nil))
        (push key compiled-props)
        (push descriptor compiled-props)))
    (let ((compiled-children
           (etaf-compiler--compile-children children path child-slot-mode)))
      (dolist (block compiled-children)
        (unless (plist-get block :static-p) (setq all-static nil)))
      (list :kind 'node :name (car form) :path path
            :props (nreverse compiled-props)
            :children compiled-children
            :static-p all-static))))

(defun etaf-compiler--compile-children (children path slot-mode)
  "Compile sibling CHILDREN below PATH under SLOT-MODE, returning blocks."
  (let ((child-index 0)
        blocks)
    (while children
      (let* ((form (car children))
             (directives (etaf-compiler--form-directives form))
             (child-path (append path (list child-index))))
        (cond
         ((and directives (plist-member directives :if))
          (pcase-let ((`(,block . ,remaining)
                       (etaf-compiler--compile-branch-chain
                        form (cdr children) child-path slot-mode)))
            (push block blocks)
            (cl-incf child-index (- (length children) (length remaining)))
            (setq children remaining)))
         ((and directives (plist-member directives :for))
          (push (etaf-compiler--compile-for form child-path slot-mode) blocks)
          (cl-incf child-index)
          (setq children (cdr children)))
         ((and directives
               (or (plist-member directives :else-if)
                   (plist-member directives :else)))
          (etaf--syntax-error "Orphan branch arm: %S" form))
         (t
          (push (etaf-compiler--compile-block form child-path slot-mode) blocks)
          (cl-incf child-index)
          (setq children (cdr children))))))
    (nreverse blocks)))

(defun etaf-compiler--compile-block (form path slot-mode)
  "Compile View FORM at PATH under SLOT-MODE into one blueprint block."
  (cond
   ((or (null form) (stringp form))
    (list :kind 'literal :value form :path path :static-p t))
   ((not (and (consp form) (symbolp (car form))))
    (etaf--syntax-error "View form must start with a tag symbol: %S" form))
   ((eq (car form) 'expr)
    (etaf-compiler--program-block
     'expr `(lambda () ,(etaf-compiler--parse-expr-form (cdr form))) path))
   ((eq (car form) 'slot)
    (etaf-compiler--compile-slot (cdr form) path slot-mode))
   ((memq (car form) '(when unless))
    (etaf-compiler--compile-when (car form) (cdr form) path slot-mode))
   ((eq (car form) 'cond)
    (etaf-compiler--compile-cond (cdr form) path slot-mode))
   ((memq (car form) '(let let*))
    (etaf-compiler--compile-let (car form) (cdr form) path slot-mode))
   ((and (null (gethash (car form) etaf--view-registry))
         (etaf-compiler--ordinary-expression-head-p (car form)))
    (etaf--syntax-error
     "Elisp expression %S must be inside (expr FORM)" (car form)))
   (t
    (etaf-compiler--compile-node form path slot-mode))))

(defun etaf-compiler--block-counts (block)
  "Return `(STATIC . DYNAMIC)' node counts below BLOCK."
  (if (eq (plist-get block :kind) 'literal)
      (cons 0 0)
    (let ((static (if (plist-get block :static-p) 1 0))
          (dynamic (if (plist-get block :static-p) 0 1)))
      (dolist (child (plist-get block :children))
        (pcase-let ((`(,child-static . ,child-dynamic)
                     (etaf-compiler--block-counts child)))
          (cl-incf static child-static)
          (cl-incf dynamic child-dynamic)))
      (cons static dynamic))))

(defun etaf-compiler--fingerprint (datum)
  "Return a stable SHA-256 fingerprint string for macro input DATUM."
  (let ((print-circle t)
        (print-length nil)
        (print-level nil))
    (secure-hash 'sha256 (prin1-to-string datum))))

(defun etaf-compiler--make-blueprint (id root programs)
  "Construct `(BLUEPRINT . PROGRAMS)' for ID, ROOT block, and PROGRAMS list."
  (let ((counts (etaf-compiler--block-counts root)))
    (cons (list :kind 'etaf/view-blueprint
                :abi etaf-compiler-blueprint-abi
                :id id
                :validated t
                :root root
                :static-nodes (car counts)
                :dynamic-nodes (cdr counts)
                :hole-count (length programs))
          programs)))

(defun etaf-compiler--compile (form &optional slot-mode)
  "Compile FORM under optional SLOT-MODE into `(BLUEPRINT PROGRAM-CODE...)'."
  (let ((etaf-compiler--programs nil)
        (etaf-compiler--hole-count 0)
        (mode (or slot-mode :projection)))
    (let* ((roots (etaf-compiler--compile-children (list form) nil mode))
           (root (car roots)))
      (unless (and root (null (cdr roots)))
        (etaf--syntax-error "A View blueprint requires exactly one root"))
      (etaf-compiler--make-blueprint
       (etaf-compiler--fingerprint (list :view mode form))
       root
       (nreverse etaf-compiler--programs)))))

(defun etaf-compiler--expand-body (forms slot-mode)
  "Expand non-empty View body FORMS under SLOT-MODE via blueprint lowering."
  (let ((etaf-compiler--programs nil)
        (etaf-compiler--hole-count 0)
        (mode (or slot-mode :projection)))
    (let* ((blocks (etaf-compiler--compile-children forms '(0) mode))
           (root
            (if (= (length blocks) 1)
                (car blocks)
              (list :kind 'node :name 'fragment :path '(0) :props nil
                    :children blocks
                    :static-p (cl-every (lambda (b) (plist-get b :static-p))
                                        blocks))))
           (compiled (etaf-compiler--make-blueprint
                      (etaf-compiler--fingerprint (list :body mode forms))
                      root
                      (nreverse etaf-compiler--programs))))
      `(etaf-compiler-instantiate
        ',(car compiled) (vector ,@(cdr compiled))))))

;;;; Blueprint validation

(defun etaf-compiler--closed-plist-p (value allowed)
  "Return non-nil when VALUE is a duplicate-free plist using ALLOWED keys."
  (and (proper-list-p value)
       (zerop (% (length value) 2))
       (let ((tail value)
             seen
             (valid t))
         (while (and valid tail)
           (let ((key (pop tail)))
             (pop tail)
             (if (or (not (memq key allowed)) (memq key seen))
                 (setq valid nil)
               (push key seen))))
         valid)))

(defun etaf-compiler--valid-property-descriptor-p (descriptor hole-count)
  "Return non-nil for one bounded property DESCRIPTOR using HOLE-COUNT."
  (and (proper-list-p descriptor)
       (pcase (plist-get descriptor :kind)
         ('static
          (and (etaf-compiler--closed-plist-p descriptor '(:kind :value))
               (plist-member descriptor :value)))
         ('hole
          (and (etaf-compiler--closed-plist-p descriptor '(:kind :index))
               (natnump (plist-get descriptor :index))
               (< (plist-get descriptor :index) hole-count)))
         (_ nil))))

(defun etaf-compiler--valid-property-block-p (props hole-count)
  "Return non-nil for a canonical property block PROPS using HOLE-COUNT."
  (and (proper-list-p props)
       (zerop (% (length props) 2))
       (let ((tail props)
             seen
             (valid t))
         (while (and valid tail)
           (let ((key (pop tail))
                 (descriptor (pop tail)))
             (if (or (not (keywordp key))
                     (memq key seen)
                     (not (etaf-compiler--valid-property-descriptor-p
                           descriptor hole-count)))
                 (setq valid nil)
               (push key seen))))
         valid)))

(defun etaf-compiler--valid-block-p (block hole-count)
  "Return non-nil when BLOCK is valid for current View IR HOLE-COUNT."
  (and (proper-list-p block)
       (proper-list-p (plist-get block :path))
       (booleanp (plist-get block :static-p))
       (pcase (plist-get block :kind)
         ('literal
          (and (etaf-compiler--closed-plist-p
                block '(:kind :value :path :static-p))
               (plist-member block :value)
               (or (null (plist-get block :value))
                   (stringp (plist-get block :value)))
               (plist-get block :static-p)))
         ((or 'expr 'branch 'keyed-list)
          (and (etaf-compiler--closed-plist-p
                block '(:kind :path :hole :static-p))
               (natnump (plist-get block :hole))
               (< (plist-get block :hole) hole-count)
               (not (plist-get block :static-p))))
         ('slot
          (and (etaf-compiler--closed-plist-p
                block '(:kind :name :slot-mode :path :children :static-p))
               (symbolp (plist-get block :name))
               (memq (plist-get block :slot-mode) '(:projection :input))
               (proper-list-p (plist-get block :children))
               (cl-every (lambda (child)
                           (etaf-compiler--valid-block-p child hole-count))
                         (plist-get block :children))))
         ('node
          (and (etaf-compiler--closed-plist-p
                block '(:kind :name :path :props :children :static-p))
               (symbolp (plist-get block :name))
               (etaf-compiler--valid-property-block-p
                (plist-get block :props) hole-count)
               (proper-list-p (plist-get block :children))
               (cl-every (lambda (child)
                           (etaf-compiler--valid-block-p child hole-count))
                         (plist-get block :children))))
         (_ nil))))

(defun etaf-compiler--valid-blueprint-p (blueprint program-count)
  "Return non-nil when BLUEPRINT is closed and matches PROGRAM-COUNT."
  (and (etaf-compiler--closed-plist-p
        blueprint
        '(:kind :abi :id :validated :root :static-nodes :dynamic-nodes :hole-count))
       (eq (plist-get blueprint :kind) 'etaf/view-blueprint)
       (equal (plist-get blueprint :abi) etaf-compiler-blueprint-abi)
       (stringp (plist-get blueprint :id))
       (booleanp (plist-get blueprint :validated))
       (natnump (plist-get blueprint :static-nodes))
       (natnump (plist-get blueprint :dynamic-nodes))
       (natnump (plist-get blueprint :hole-count))
       (= program-count (plist-get blueprint :hole-count))
       (etaf-compiler--valid-block-p
        (plist-get blueprint :root) program-count)))

;;;; Blueprint materialization

(defun etaf-compiler--materialize-props (raw-props programs)
  "Materialize RAW-PROPS descriptors using PROGRAMS in linear time."
  (let (props)
    (while raw-props
      (let ((key (pop raw-props))
            (descriptor (pop raw-props)))
        (push key props)
        (push (if (eq (plist-get descriptor :kind) 'static)
                  (plist-get descriptor :value)
                (etaf--expr-create
                 :thunk (aref programs (plist-get descriptor :index))))
              props)))
    (nreverse props)))

(defun etaf-compiler--materialize-block (blueprint block programs &optional memo)
  "Construct the runtime View value for BLOCK in BLUEPRINT using PROGRAMS."
  (pcase (plist-get block :kind)
    ('literal
     (let ((literal (plist-get block :value)))
       (if (and (stringp literal) (= (length (plist-get block :path)) 1))
           (etaf--text-view-from-string literal)
         literal)))
    ('expr
     (etaf--expr-create
      :token (etaf-compiler--site-token blueprint block memo)
      :thunk (aref programs (plist-get block :hole))))
    ((or 'branch 'keyed-list)
     (let ((program (funcall (aref programs (plist-get block :hole))
                             (etaf-compiler--site-token blueprint block memo))))
       (unless (and (etaf--expr-p program)
                    (eq (etaf--expr-kind program) (plist-get block :kind)))
         (error "Invalid ETAF structural program for %S"
                (plist-get block :kind)))
       program))
    ('slot
     (let ((children (mapcar (lambda (child)
                               (etaf-compiler--materialize
                                blueprint child programs))
                             (plist-get block :children))))
       (if (eq (plist-get block :slot-mode) :projection)
           (etaf--slot-projection-create
            :name (plist-get block :name)
            :token (etaf-compiler--site-token blueprint block memo)
            :fallback children)
         (etaf--slot-input-create
          :name (plist-get block :name)
          :children children))))
    ('node
     (etaf--view-call
      (plist-get block :name)
      (etaf-compiler--materialize-props (plist-get block :props) programs)
      (mapcar (lambda (child)
                (etaf-compiler--materialize blueprint child programs))
              (plist-get block :children))
      (etaf-compiler--site-token blueprint block memo)
      t))
    (_ (error "Unknown ETAF compiled block: %S" block))))

(defun etaf-compiler--materialize (blueprint block programs)
  "Materialize BLOCK from BLUEPRINT using PROGRAMS, caching static blocks."
  (let ((memo (gethash block etaf-compiler--block-memo)))
    (if (and memo (eql (aref memo 0) etaf-compiler--registry-epoch))
        (aref memo 1)
      (unless memo
        (setq memo (puthash block (vector -1 nil nil)
                            etaf-compiler--block-memo)))
      (if (not (plist-get block :static-p))
          (etaf-compiler--materialize-block blueprint block programs memo)
        (let* ((cache-key (list (plist-get blueprint :id)
                                (plist-get block :path)
                                etaf-compiler--registry-epoch))
               (cached (gethash cache-key etaf-compiler--static-cache
                                etaf-compiler--missing))
               (value (if (not (eq cached etaf-compiler--missing))
                          cached
                        (puthash cache-key
                                 (etaf-compiler--materialize-block
                                  blueprint block programs memo)
                                 etaf-compiler--static-cache))))
          (aset memo 0 etaf-compiler--registry-epoch)
          (aset memo 1 value)
          value)))))

;;;###autoload
(defun etaf-compiler-instantiate (blueprint programs)
  "Instantiate automatically lowered View BLUEPRINT with dynamic PROGRAMS."
  (unless (and (vectorp programs)
               (if (and (consp blueprint)
                        (eq (plist-get blueprint :validated) t)
                        (equal (plist-get blueprint :abi)
                               etaf-compiler-blueprint-abi)
                        (eql (length programs)
                             (plist-get blueprint :hole-count)))
                   t
                 (etaf-compiler--valid-blueprint-p
                  blueprint (length programs))))
    (error "Invalid or incompatible ETAF View blueprint"))
  (etaf-compiler--materialize
   blueprint (plist-get blueprint :root) programs))

(defun etaf-compiler-expand-view (form &optional slot-mode)
  "Return compiler expansion for View FORM.
SLOT-MODE distinguishes Component projections from call-site slot inputs."
  ;; Clear `macroexpand-all-environment' while running the blueprint compiler
  ;; itself so Emacs 29 does not expand interpreted compiler macros (such as
  ;; `cl-incf' on `index') using a caller Component's prop symbol-macros.
  (let* ((macroexpand-all-environment nil)
         (compiled (etaf-compiler--compile
                    form (or slot-mode :projection)))
         (blueprint (car compiled)))
    `(etaf-compiler-instantiate
      ',blueprint (vector ,@(cdr compiled)))))

;;;###autoload
(defmacro etaf-view (form &optional _environment)
  "Construct a normalized ETAF View from structural FORM.

FORM uses one grammar for Hosts and Component calls:

  (NAME :PROPERTY VALUE ... CHILD ...)

Properties must come first and children must come last.  Property values are
ordinary Elisp expressions.  In structural child positions, `(expr FORM)'
returns nil, strings, typed Views, or proper sequences of those values.
Inside a `text' Host, an expression must return one string.

The optional ENVIRONMENT is ignored; Emacs 31 passes the macro environment
when it eagerly expands top-level forms, and the macro must accept it."
  (declare (indent 1) (debug (form)))
  (etaf-compiler-expand-view form :projection))

(provide 'etaf-compiler)
;;; etaf-compiler.el ends here
