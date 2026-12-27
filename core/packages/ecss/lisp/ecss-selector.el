;;; ecss-selector.el --- Generic CSS selector matcher and subject model -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module matches and scores CSS-like selectors over either `ecss-subject'
;; values or caller-owned values exposed through an `ecss-subject-adapter'.
;; It has no dependency on buffers or rendering code.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ecss-selector-parse)

(cl-defstruct (ecss-subject (:constructor ecss--make-subject))
  "Generic selector subject independent of a rendering consumer."
  type id classes attributes states parent children)

(cl-defstruct (ecss-subject-adapter
               (:constructor ecss--make-subject-adapter))
  "Functions exposing caller-owned subjects to the selector engine."
  type id classes attributes states parent children
  child-index child-count prev-sibling)

(defvar ecss--selector-anchor nil
  "Dynamically bound subject anchoring a relative selector.")

(defvar ecss--scope-root nil
  "Dynamically bound root for the current ECSS scope.")

(defvar ecss--document-root nil
  "Dynamically bound document root for structural pseudo-class matching.")

(defun ecss--adapter-callback-p (value)
  "Return non-nil when VALUE is a valid adapter callback."
  (functionp value))

(cl-defun ecss-subject-adapter-create
    (&key type id classes attributes states parent children
          child-index child-count prev-sibling)
  "Create a subject adapter from the supplied callbacks.
TYPE, ID, CLASSES, ATTRIBUTES, STATES, PARENT, and CHILDREN each accept one
caller-owned subject and return the named field.  Optional CHILD-INDEX,
CHILD-COUNT, and PREV-SIBLING supply O(1) structural and sibling lookups."
  (let ((required (list type id classes attributes states parent children))
        (optional (list child-index child-count prev-sibling)))
    (unless (and (cl-every #'ecss--adapter-callback-p required)
                 (cl-every (lambda (fn)
                             (or (null fn) (ecss--adapter-callback-p fn)))
                           optional))
      (signal 'ecss-invalid-subject-adapter (append required optional))))
  (ecss--make-subject-adapter
   :type type :id id :classes classes :attributes attributes
   :states states :parent parent :children children
   :child-index child-index :child-count child-count
   :prev-sibling prev-sibling))

(defconst ecss-default-subject-adapter
  (ecss--make-subject-adapter
   :type #'ecss-subject-type
   :id #'ecss-subject-id
   :classes #'ecss-subject-classes
   :attributes #'ecss-subject-attributes
   :states #'ecss-subject-states
   :parent #'ecss-subject-parent
   :children #'ecss-subject-children)
  "Adapter for built-in `ecss-subject' values.")

(cl-defun ecss-subject-create
    (&key type id classes attributes states parent children)
  "Create a generic subject.
TYPE and ID identify it.  CLASSES and STATES are token lists.  ATTRIBUTES is
an alist.  PARENT and CHILDREN establish its initial tree position."
  (when (and parent (not (ecss-subject-p parent)))
    (signal 'wrong-type-argument (list 'ecss-subject-p parent)))
  (let ((subject (ecss--make-subject
                  :type (ecss--copy-boundary-data type)
                  :id (ecss--copy-boundary-data id)
                  :classes (ecss--copy-boundary-data classes)
                  :attributes (ecss--copy-boundary-data attributes)
                  :states (ecss--copy-boundary-data states))))
    (ecss-subject-set-children subject children)
    (when parent
      (ecss-subject-set-children
       parent (append (ecss-subject-children parent) (list subject))))
    subject))

(defun ecss-subject-set-children (subject children)
  "Replace SUBJECT's CHILDREN and maintain their parent links."
  (unless (ecss-subject-p subject)
    (signal 'wrong-type-argument (list 'ecss-subject-p subject)))
  (unless (cl-every #'ecss-subject-p children)
    (signal 'wrong-type-argument (list 'ecss-subject-p children)))
  (dolist (old-child (ecss-subject-children subject))
    (when (eq (ecss-subject-parent old-child) subject)
      (setf (ecss-subject-parent old-child) nil)))
  (setf (ecss-subject-children subject) (copy-sequence children))
  (dolist (child children)
    (when-let* ((old-parent (ecss-subject-parent child)))
      (unless (eq old-parent subject)
        (setf (ecss-subject-children old-parent)
              (delq child (ecss-subject-children old-parent)))))
    (setf (ecss-subject-parent child) subject))
  subject)

(defun ecss--adapter-call (adapter field subject)
  "Call ADAPTER callback FIELD for SUBJECT."
  (funcall
   (pcase field
     ('type (ecss-subject-adapter-type adapter))
     ('id (ecss-subject-adapter-id adapter))
     ('classes (ecss-subject-adapter-classes adapter))
     ('attributes (ecss-subject-adapter-attributes adapter))
     ('states (ecss-subject-adapter-states adapter))
     ('parent (ecss-subject-adapter-parent adapter))
     ('children (ecss-subject-adapter-children adapter)))
   subject))

(defun ecss--subject-parent (subject adapter)
  "Return SUBJECT's parent through ADAPTER."
  (ecss--adapter-call adapter 'parent subject))

(defun ecss--subject-children (subject adapter)
  "Return SUBJECT's children through ADAPTER."
  (ecss--adapter-call adapter 'children subject))

(defun ecss--subject-child-index (subject adapter)
  "Return SUBJECT's 0-based child index via ADAPTER fast callback, or nil."
  (when-let* ((fn (ecss-subject-adapter-child-index adapter)))
    (let ((index (funcall fn subject)))
      (and (integerp index) (>= index 0) index))))

(defun ecss--subject-child-count (parent adapter)
  "Return PARENT's child count via ADAPTER fast callback, or nil."
  (when-let* ((fn (ecss-subject-adapter-child-count adapter)))
    (let ((count (funcall fn parent)))
      (and (integerp count) (>= count 0) count))))

(defun ecss--subject-prev-sibling (subject adapter)
  "Return SUBJECT's immediately preceding sibling through ADAPTER, or nil."
  (when-let* ((parent (ecss--subject-parent subject adapter)))
    (if-let* ((prev-fn (ecss-subject-adapter-prev-sibling adapter)))
        (funcall prev-fn subject)
      (let ((siblings (ecss--subject-children parent adapter))
            prev)
        (while (and siblings (not (eq (car siblings) subject)))
          (setq prev (pop siblings)))
        (and siblings prev)))))

(defun ecss--subject-attribute-cell (subject adapter name)
  "Return SUBJECT attribute NAME through ADAPTER."
  (assoc name (ecss--adapter-call adapter 'attributes subject)))

(defun ecss--subject-siblings (subject adapter)
  "Return SUBJECT's ordered siblings through ADAPTER, or nil without a parent."
  (when-let* ((parent (ecss--subject-parent subject adapter)))
    (ecss--subject-children parent adapter)))

(defun ecss--subject-empty-p (subject adapter)
  "Return non-nil when SUBJECT has no children through ADAPTER."
  (let ((count (ecss--subject-child-count subject adapter)))
    (if count
        (zerop count)
      (null (ecss--subject-children subject adapter)))))

(defun ecss--subject-first-child-p (subject adapter)
  "Return non-nil when SUBJECT is its parent's first child via ADAPTER."
  (when-let* ((parent (ecss--subject-parent subject adapter)))
    (let ((index (ecss--subject-child-index subject adapter)))
      (if index
          (= index 0)
        (let ((children (ecss--subject-children parent adapter)))
          (and children (eq (car children) subject)))))))

(defun ecss--subject-position-and-count (subject adapter)
  "Return `(INDEX . COUNT)' for SUBJECT within its parent via ADAPTER, or nil."
  (when-let* ((parent (ecss--subject-parent subject adapter)))
    (let ((index (ecss--subject-child-index subject adapter))
          (count (ecss--subject-child-count parent adapter)))
      (if (and index count)
          (and (< index count) (cons index count))
        (let* ((children (ecss--subject-children parent adapter))
               (pos (and children (cl-position subject children :test #'eq))))
          (when pos
            (cons pos (length children))))))))

(defun ecss--subject-nth-index (subject adapter)
  "Return 0-based sibling position of SUBJECT through ADAPTER, or nil."
  (when-let* ((parent (ecss--subject-parent subject adapter)))
    (or (ecss--subject-child-index subject adapter)
        (let ((children (ecss--subject-children parent adapter)))
          (and children (cl-position subject children :test #'eq))))))

(defun ecss--attribute-token-member-p (needle value insensitive)
  "Return whether NEEDLE occurs in whitespace-separated VALUE.
Compare without case when INSENSITIVE is non-nil."
  (let ((tokens (save-match-data
                  (split-string (format "%s" value) "[ \t\n\r\f]+" t))))
    (cl-some (lambda (token)
               (if insensitive
                   (string-equal (downcase needle) (downcase token))
                 (string-equal needle token)))
             tokens)))

(defun ecss--attribute-string-match-p (operator expected actual insensitive)
  "Match EXPECTED against ACTUAL with OPERATOR and case mode INSENSITIVE."
  (let ((expected (format "%s" expected)) (actual (format "%s" actual)))
    (when insensitive
      (setq expected (downcase expected) actual (downcase actual)))
    (cond ((equal operator "=") (string-equal actual expected))
          ((equal operator "~=")
           (ecss--attribute-token-member-p expected actual insensitive))
          ((equal operator "|=")
           (or (string-equal actual expected)
               (string-prefix-p (concat expected "-") actual)))
          ((equal operator "^=")
           (and (not (string-empty-p expected))
                (string-prefix-p expected actual)))
          ((equal operator "$=")
           (and (not (string-empty-p expected))
                (string-suffix-p expected actual)))
          ((equal operator "*=")
           (and (not (string-empty-p expected))
                (let ((case-fold-search nil))
                  (string-match-p (regexp-quote expected) actual)))))))

(defun ecss--selector-match-attribute (selector subject adapter)
  "Return whether attribute SELECTOR matches SUBJECT through ADAPTER."
  (let ((cell (ecss--subject-attribute-cell subject adapter (nth 1 selector))))
    (and cell
         (or (= (length selector) 2)
             (ecss--attribute-string-match-p
              (nth 2 selector) (nth 3 selector) (cdr cell)
              (equal (nth 4 selector) "i"))))))

(defun ecss--selector-match-descendant (selector subject adapter)
  "Return whether descendant SELECTOR matches SUBJECT through ADAPTER."
  (and (ecss--selector-match-valid (nth 2 selector) subject adapter)
       (let ((left (nth 1 selector)))
         (cl-loop for parent = (ecss--subject-parent subject adapter)
                  then (ecss--subject-parent parent adapter)
                  while parent
                  thereis (ecss--selector-match-valid left parent adapter)))))

(defun ecss--selector-match-adjacent (selector subject adapter)
  "Return whether adjacent SELECTOR matches SUBJECT through ADAPTER."
  (when (ecss--selector-match-valid (nth 2 selector) subject adapter)
    (when-let* ((prev (ecss--subject-prev-sibling subject adapter)))
      (ecss--selector-match-valid (nth 1 selector) prev adapter))))

(defun ecss--selector-match-sibling (selector subject adapter)
  "Return whether sibling SELECTOR matches SUBJECT through ADAPTER."
  (when (ecss--selector-match-valid (nth 2 selector) subject adapter)
    (when-let* ((parent (ecss--subject-parent subject adapter)))
      (let ((left (nth 1 selector)))
        (if-let* ((prev-fn (ecss-subject-adapter-prev-sibling adapter)))
            (cl-loop for sibling = (funcall prev-fn subject)
                     then (funcall prev-fn sibling)
                     while sibling
                     thereis (ecss--selector-match-valid left sibling adapter))
          (cl-loop for sibling in (ecss--subject-children parent adapter)
                   until (eq sibling subject)
                   thereis (ecss--selector-match-valid
                            left sibling adapter)))))))

(defun ecss--descendant-some (predicate subject adapter)
  "Return non-nil if any descendant of SUBJECT via ADAPTER satisfies PREDICATE."
  (cl-some (lambda (child)
             (or (funcall predicate child)
                 (ecss--descendant-some predicate child adapter)))
           (ecss--subject-children subject adapter)))

(defun ecss--subject-following-siblings (subject adapter)
  "Return siblings following SUBJECT through ADAPTER."
  (cdr (memq subject (ecss--subject-siblings subject adapter))))

(defun ecss--relative-selector-scope (selector)
  "Return minimal candidate scope keyword for relative SELECTOR."
  (pcase (car-safe selector)
    (:anchor :anchor)
    ((and (or :child :descendant :adjacent :sibling) kind)
     (pcase (ecss--relative-selector-scope (nth 1 selector))
       (:anchor
        (pcase kind
          (:child :children)
          (:descendant :descendants)
          (:adjacent :next-sibling)
          (:sibling :following-siblings)))
       (:children
        (if (memq kind '(:adjacent :sibling)) :children :descendants))
       (:descendants :descendants)
       (:next-sibling
        (if (memq kind '(:adjacent :sibling))
            :following-siblings
          :next-sibling-descendants))
       (:next-sibling-descendants :next-sibling-descendants)
       (:following-siblings
        (if (memq kind '(:adjacent :sibling))
            :following-siblings
          :following-sibling-descendants))
       (:following-sibling-descendants :following-sibling-descendants)
       (_ :all)))
    (_ :all)))

(defun ecss--selector-match-has-one (selector subject adapter)
  "Return non-nil when relative SELECTOR matches a candidate of SUBJECT.
ADAPTER exposes SUBJECT's tree."
  (let ((match (lambda (candidate)
                 (ecss--selector-match-valid selector candidate adapter))))
    (pcase (ecss--relative-selector-scope selector)
      (:children
       (cl-some match (ecss--subject-children subject adapter)))
      (:descendants
       (ecss--descendant-some match subject adapter))
      (:next-sibling
       (when-let* ((next (cadr (memq subject
                                     (ecss--subject-siblings subject adapter)))))
         (funcall match next)))
      (:next-sibling-descendants
       (when-let* ((next (cadr (memq subject
                                     (ecss--subject-siblings subject adapter)))))
         (ecss--descendant-some match next adapter)))
      (:following-siblings
       (cl-some match (ecss--subject-following-siblings subject adapter)))
      (:following-sibling-descendants
       (cl-some (lambda (sibling)
                  (ecss--descendant-some match sibling adapter))
                (ecss--subject-following-siblings subject adapter)))
      (_
       (or (ecss--descendant-some match subject adapter)
           (cl-some (lambda (sibling)
                      (or (funcall match sibling)
                          (ecss--descendant-some match sibling adapter)))
                    (ecss--subject-following-siblings subject adapter)))))))

(defun ecss--selector-match-has (selectors subject adapter)
  "Return whether SUBJECT has a relative target matching SELECTORS via ADAPTER."
  (let ((ecss--selector-anchor subject))
    (cl-some (lambda (selector)
               (ecss--selector-match-has-one selector subject adapter))
             selectors)))

(defun ecss--structural-of-type-p (name subject adapter)
  "Match of-type structural pseudo NAME for SUBJECT through ADAPTER."
  (when-let* ((children (ecss--subject-siblings subject adapter)))
    (let* ((type (ecss--adapter-call adapter 'type subject))
           (same (cl-remove-if-not
                  (lambda (candidate)
                    (equal type (ecss--adapter-call adapter 'type candidate)))
                  children))
           (pos (cl-position subject same :test #'eq)))
      (when pos
        (pcase name
          ("first-of-type" (= pos 0))
          ("last-of-type" (= pos (1- (length same))))
          ("only-of-type" (= (length same) 1)))))))

(defun ecss--structural-state-p (name subject adapter)
  "Return whether structural pseudo NAME matches SUBJECT through ADAPTER."
  (pcase name
    ("first-child" (ecss--subject-first-child-p subject adapter))
    ("last-child"
     (when-let* ((pair (ecss--subject-position-and-count subject adapter)))
       (= (car pair) (1- (cdr pair)))))
    ("only-child"
     (when-let* ((pair (ecss--subject-position-and-count subject adapter)))
       (= (cdr pair) 1)))
    ("empty" (ecss--subject-empty-p subject adapter))
    ("root" (if ecss--document-root
                (eq subject ecss--document-root)
              (null (ecss--subject-parent subject adapter))))
    ((or "first-of-type" "last-of-type" "only-of-type")
     (ecss--structural-of-type-p name subject adapter))
    (_ nil)))

(defun ecss--nth-expression-matches-p (expression position)
  "Return whether one-based POSITION matches CSS AN+B EXPRESSION."
  (save-match-data
    (let* ((expression (ecss--nth-expression-normalize expression))
           (expression (pcase expression
                         ("odd" "2n+1") ("even" "2n") (_ expression)))
           (n-position (string-match
                        "\\`\\([+-]?[0-9]*\\)n\\([+-][0-9]+\\)?\\'"
                        expression)))
      (if n-position
          (let* ((a-text (match-string 1 expression))
                 (a (cond ((or (null a-text) (string-empty-p a-text)) 1)
                          ((equal a-text "+") 1)
                          ((equal a-text "-") -1)
                          (t (string-to-number a-text))))
                 (b (string-to-number (or (match-string 2 expression) "0"))))
            (if (zerop a) (= position b)
              (and (if (> a 0) (>= position b) (<= position b))
                   (= (% (- position b) a) 0))))
        (= position (string-to-number expression))))))

(defun ecss--nth-siblings (subject adapter filter)
  "Return siblings eligible for nth matching of SUBJECT via ADAPTER and FILTER.
When FILTER is nil, every sibling participates."
  (let ((siblings (ecss--subject-siblings subject adapter)))
    (and siblings
         (if filter
             (cl-remove-if-not
              (lambda (candidate)
                (ecss--selector-match-valid filter candidate adapter))
              siblings)
           siblings))))

(defun ecss--functional-structural-state-p
    (name argument subject adapter &optional filter)
  "Match functional structural NAME and ARGUMENT on SUBJECT via ADAPTER.
Optional FILTER narrows eligible siblings before indexing."
  (cond
   ((and (null filter) (equal name "nth-child"))
    (when-let* ((index (ecss--subject-nth-index subject adapter)))
      (ecss--nth-expression-matches-p argument (1+ index))))
   ((and (null filter) (equal name "nth-last-child"))
    (when-let* ((pair (ecss--subject-position-and-count subject adapter)))
      (ecss--nth-expression-matches-p argument (- (cdr pair) (car pair)))))
   (t
    (let* ((children (ecss--nth-siblings subject adapter filter))
           (position (and children (cl-position subject children :test #'eq))))
      (pcase name
        ((or "nth-child" "nth-last-child")
         (and position
              (ecss--nth-expression-matches-p
               argument (if (equal name "nth-child")
                            (1+ position) (- (length children) position)))))
        ((or "nth-of-type" "nth-last-of-type")
         (let* ((type (ecss--adapter-call adapter 'type subject))
                (same (cl-remove-if-not
                       (lambda (candidate)
                         (equal type
                                (ecss--adapter-call adapter 'type candidate)))
                       children))
                (index (cl-position subject same :test #'eq)))
           (and index
                (ecss--nth-expression-matches-p
                 argument (if (equal name "nth-of-type")
                              (1+ index) (- (length same) index))))))
        (_ nil))))))

(defun ecss--metadata-value (name subject adapter)
  "Return nearest inherited metadata attribute NAME for SUBJECT via ADAPTER.
Metadata lookup follows parent links because language and writing direction are
inherited properties of a tree, unlike ordinary attribute selectors."
  (cl-loop for current = subject then (ecss--subject-parent current adapter)
           while current
           for value = (cdr (assoc name
                                   (ecss--adapter-call
                                    adapter 'attributes current)))
           when value return value))

(defun ecss--functional-metadata-state-p (name argument subject adapter)
  "Match metadata pseudo NAME with ARGUMENT on SUBJECT through ADAPTER."
  (let ((value (ecss--metadata-value name subject adapter)))
    (and (stringp value)
         (or (equal (downcase value) (downcase argument))
             (and (equal name "lang")
                  (string-prefix-p (concat (downcase argument) "-")
                                   (downcase value)))))))

(defun ecss--selector-match-state (state subject adapter)
  "Match validated pseudo-class STATE payload against SUBJECT through ADAPTER."
  (cond
   ((member state ecss--structural-pseudos)
    (ecss--structural-state-p state subject adapter))
   ((equal state "scope")
    (and ecss--scope-root (eq subject ecss--scope-root)))
   ((and (consp state) (member (car state) ecss--positional-pseudos))
    (ecss--functional-structural-state-p
     (car state) (cadr state) subject adapter (caddr state)))
   ((and (consp state) (member (car state) ecss--metadata-pseudos))
    (ecss--functional-metadata-state-p
     (car state) (cadr state) subject adapter))
   (t (member state (ecss--adapter-call adapter 'states subject)))))

(defun ecss--selector-match-valid (selector subject adapter)
  "Match validated SELECTOR against SUBJECT through ADAPTER."
  (pcase (car selector)
    (:universal t)
    (:anchor (and ecss--selector-anchor (eq subject ecss--selector-anchor)))
    (:scope-root (and ecss--scope-root (eq subject ecss--scope-root)))
    (:type (equal (nth 1 selector) (ecss--adapter-call adapter 'type subject)))
    (:id (equal (nth 1 selector) (ecss--adapter-call adapter 'id subject)))
    (:class (member (nth 1 selector)
                    (ecss--adapter-call adapter 'classes subject)))
    (:state (ecss--selector-match-state (nth 1 selector) subject adapter))
    (:attr (ecss--selector-match-attribute selector subject adapter))
    (:and (cl-every (lambda (item)
                      (ecss--selector-match-valid item subject adapter))
                    (cdr selector)))
    ((or :list :is :where)
     (cl-some (lambda (item)
                (ecss--selector-match-valid item subject adapter))
              (cdr selector)))
    (:not (not (cl-some (lambda (item)
                          (ecss--selector-match-valid item subject adapter))
                        (cdr selector))))
    (:has (ecss--selector-match-has (cdr selector) subject adapter))
    (:descendant (ecss--selector-match-descendant selector subject adapter))
    (:child (and (ecss--selector-match-valid (nth 2 selector) subject adapter)
                 (when-let* ((parent (ecss--subject-parent subject adapter)))
                   (ecss--selector-match-valid (nth 1 selector) parent adapter))))
    (:adjacent (ecss--selector-match-adjacent selector subject adapter))
    (:sibling (ecss--selector-match-sibling selector subject adapter))))

;;;###autoload
(defun ecss-selector-match-p
    (selector subject &optional adapter)
  "Return non-nil when SELECTOR matches SUBJECT through optional ADAPTER."
  (let ((adapter (or adapter ecss-default-subject-adapter))
        (selector (if (stringp selector)
                      (ecss-selector-parse selector)
                    selector)))
    (unless (ecss-subject-adapter-p adapter)
      (signal 'wrong-type-argument (list 'ecss-subject-adapter-p adapter)))
    (ecss--validate-selector selector)
    (ecss--selector-match-valid selector subject adapter)))

(defun ecss--specificity-add (left right)
  "Add specificity triples LEFT and RIGHT."
  (cl-mapcar #'+ left right))

(defun ecss--specificity-greater-p (left right)
  "Return non-nil when specificity LEFT is greater than RIGHT."
  (let ((la (car left)) (ra (car right)))
    (if (/= la ra)
        (> la ra)
      (let ((lb (cadr left)) (rb (cadr right)))
        (if (/= lb rb)
            (> lb rb)
          (> (nth 2 left) (nth 2 right)))))))

(defun ecss--specificity-max (values)
  "Return the lexicographically greatest specificity in VALUES."
  (cl-reduce (lambda (left right)
               (if (ecss--specificity-greater-p left right) left right))
             values :initial-value '(0 0 0)))

(defun ecss--specificity-list-sum (selectors)
  "Return the combined specificity of validated SELECTORS."
  (cl-reduce #'ecss--specificity-add selectors
             :key #'ecss--selector-specificity-valid
             :initial-value '(0 0 0)))

(defun ecss--state-specificity (state)
  "Return specificity of validated pseudo-class STATE payload."
  (if (and (consp state)
           (member (car state) '("nth-child" "nth-last-child"))
           (caddr state))
      (ecss--specificity-add '(0 1 0)
                             (ecss--selector-specificity-valid (caddr state)))
    '(0 1 0)))

(defun ecss--selector-specificity-valid (selector)
  "Return specificity of validated SELECTOR as an `(ID CLASS TYPE)' list."
  (pcase (car selector)
    (:id '(1 0 0))
    ((or :class :attr) '(0 1 0))
    (:state (ecss--state-specificity (nth 1 selector)))
    (:type '(0 0 1))
    ((or :universal :anchor :scope-root :where) '(0 0 0))
    (:and (ecss--specificity-list-sum (cdr selector)))
    ((or :list :is :not :has)
     (ecss--specificity-max
      (mapcar #'ecss--selector-specificity-valid (cdr selector))))
    ((or :descendant :child :adjacent :sibling)
     (ecss--specificity-list-sum (cdr selector)))))

;;;###autoload
(defun ecss-selector-specificity (selector)
  "Return SELECTOR specificity as an (ID CLASS TYPE) list."
  (setq selector (if (stringp selector)
                     (ecss-selector-parse selector)
                   selector))
  (ecss--validate-selector selector)
  (ecss--selector-specificity-valid selector))

(defun ecss--selector-matched-specificity-valid (selector subject adapter)
  "Return matched specificity for validated SELECTOR, SUBJECT, and ADAPTER."
  (if (eq (car selector) :list)
      (let (best)
        (dolist (item (cdr selector) best)
          (when (ecss--selector-match-valid item subject adapter)
            (let ((spec (ecss--selector-specificity-valid item)))
              (when (or (null best)
                        (ecss--specificity-greater-p spec best))
                (setq best spec))))))
    (when (ecss--selector-match-valid selector subject adapter)
      (ecss--selector-specificity-valid selector))))

(defun ecss--selector-matched-specificity (selector subject adapter)
  "Return matched specificity for SELECTOR, SUBJECT, and ADAPTER, or nil."
  (ecss--validate-selector selector)
  (ecss--selector-matched-specificity-valid selector subject adapter))

(provide 'ecss-selector)
;;; ecss-selector.el ends here
