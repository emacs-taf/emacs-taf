;;; ecss-scope-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported package inputs, outputs, errors and lifecycle.
;; Internal implementation details are outside this contract.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'ecss)

(ert-deftest ecss-scope-nested-cascade-and-boundaries ()
  "Scopes combine by specificity then distance, without external traversal."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "default"
                             :validator stringp :impacts (paint))))))
         (outside (ecss-subject-create :classes '("outside")))
         (outer (ecss-subject-create :parent outside :classes '("item")))
         (inner (ecss-subject-create :parent outer))
         (item (ecss-subject-create :parent inner :id "chosen"
                                    :classes '("item")))
         (sibling (ecss-subject-create :parent outside :classes '("item")))
         (a (ecss-stylesheet-create))
         (b (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule a schemas ".item" '(test/color "outer"))
    (ecss-stylesheet-add-rule b schemas ".item" '(test/color "inner"))
    (let ((scopes (list (ecss-scope-create outer a)
                        (ecss-scope-create inner b))))
      (should (equal "inner" (ecss-computed-style-value
                              (ecss-compute-style schemas item :scopes scopes)
                              'test/color)))
      (dolist (subject (list outer sibling))
        (should (equal "default" (ecss-computed-style-value
                                  (ecss-compute-style schemas subject :scopes scopes)
                                  'test/color)))))
    (ecss-stylesheet-add-rule a schemas "#chosen" '(test/color "specific"))
    (should (equal "specific" (ecss-computed-style-value
                               (ecss-compute-style
                                schemas item :scopes
                                (list (ecss-scope-create outer a)
                                      (ecss-scope-create inner b))) 'test/color)))
    (let ((sheet (ecss-stylesheet-create)))
      (ecss-stylesheet-add-rule sheet schemas ".outside .item"
                                '(test/color "leak"))
      (ecss-stylesheet-add-rule sheet schemas "&:has(+ .item)"
                                '(test/color "leak"))
      (let ((scope (ecss-scope-create outer sheet)))
        (dolist (subject (list item outer sibling))
          (should (equal "default" (ecss-computed-style-value
                                    (ecss-compute-style schemas subject
                                                        :scopes (list scope))
                                    'test/color))))))))

(ert-deftest ecss-scope-root-state-and-has-anchor-are-independent ()
  "Root references survive :has relative anchor rebinding."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "default"
                             :validator stringp :impacts (paint))))))
         (root (ecss-subject-create :states '("hover")))
         (child (ecss-subject-create :parent root :classes '("title")))
         (sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule sheet schemas "&:hover:has(> .title)"
                              '(test/color "root"))
    (ecss-stylesheet-add-rule sheet schemas "& > .title"
                              '(test/color "child"))
    (let ((scopes (list (ecss-scope-create root sheet))))
      (should (equal "root" (ecss-computed-style-value
                             (ecss-compute-style schemas root :scopes scopes)
                             'test/color)))
      (should (equal "child" (ecss-computed-style-value
                              (ecss-compute-style schemas child :scopes scopes)
                              'test/color))))))

(ert-deftest ecss-scope-property-independent-cascade ()
  "Every registered property uses specificity, proximity and source order."
  (let* ((properties '(test/foreground test/background test/size test/spacing))
         (schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test (mapcar (lambda (id)
                                    (list :id id :initial 0 :validator #'numberp
                                          :impacts '(paint geometry)))
                                  properties))))
         (outer (ecss-subject-create))
         (inner (ecss-subject-create :parent outer))
         (item (ecss-subject-create :parent inner :id "target"
                                    :classes '("item")))
         (a (ecss-stylesheet-create))
         (b (ecss-stylesheet-create)))
    (cl-labels ((declarations (value)
                  (cl-loop for property in properties append (list property value)))
                (verify (expected scopes)
                  (let ((style (ecss-compute-style schemas item :scopes scopes)))
                    (dolist (property properties)
                      (should (= expected (ecss-computed-style-value style property)))))))
      (ecss-stylesheet-add-rule a schemas ".item" (declarations 1))
      (ecss-stylesheet-add-rule b schemas ".item" (declarations 2))
      (verify 2 (list (ecss-scope-create inner b) (ecss-scope-create outer a)))
      (ecss-stylesheet-add-rule a schemas "#target" (declarations 3))
      (verify 3 (list (ecss-scope-create outer a) (ecss-scope-create inner b)))
      ;; Equal roots and specificity: later sheet wins even when its local
      ;; rule number is smaller than the earlier sheet's rule number.
      (ecss-stylesheet-add-rule b schemas "#target" (declarations 4))
      (ecss-stylesheet-add-rule a schemas "#target" (declarations 5))
      (verify 4 (list (ecss-scope-create inner a) (ecss-scope-create inner b)))
      (verify 5 (list (ecss-scope-create inner b) (ecss-scope-create inner a))))))

(ert-deftest ecss-scope-distinguishes-document-root-from-scope-root ()
  "`:root' remains document-relative while `:scope' names a mounted root."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/marker :initial "none"
                             :validator stringp :impacts (paint))))))
         (document (ecss-subject-create :type "document"))
         (mounted (ecss-subject-create :parent document))
         (child (ecss-subject-create :parent mounted))
         (global (ecss-stylesheet-create))
         (local (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule global schemas ":root" '(test/marker "document"))
    (ecss-stylesheet-add-rule local schemas ":root" '(test/marker "wrong"))
    (ecss-stylesheet-add-rule local schemas ":scope" '(test/marker "scope"))
    (should (equal "document"
                   (ecss-computed-style-value
                    (ecss-compute-style schemas document
                                        :stylesheet global)
                    'test/marker)))
    (let ((scope (ecss-scope-create mounted local)))
      (should (equal "scope"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas mounted :scopes (list scope))
                      'test/marker)))
      (should (equal "none"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child :scopes (list scope))
                      'test/marker))))))

(ert-deftest ecss-scope-freezes-stylesheet-at-mount-time ()
  "A mounted scope is unaffected by later edits to its source stylesheet."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "none" :validator stringp
                             :impacts (paint))))))
         (root (ecss-subject-create))
         (sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule sheet schemas "&" '(test/color "before"))
    (let ((scope (ecss-scope-create root sheet)))
      (ecss-stylesheet-add-rule sheet schemas "&" '(test/color "after"))
      (should (equal "before"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root :scopes (list scope))
                      'test/color))))))

(ert-deftest ecss-scope-explicit-targets-preserve-slot-ownership ()
  "Noncontiguous author targets exclude child internals without changing structure."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "none" :validator stringp
                             :impacts (paint))))))
         (root (ecss-subject-create))
         (child (ecss-subject-create :parent root :classes '("child")))
         (slot (ecss-subject-create :parent child :classes '("item")))
         (fallback (ecss-subject-create :parent child :classes '("item")))
         (outside (ecss-subject-create :classes '("item")))
         (parent-sheet (ecss-stylesheet-create))
         (child-sheet (ecss-stylesheet-create))
         (members (list root slot outside)))
    (ecss-stylesheet-add-rule parent-sheet schemas "&" '(test/color "root"))
    (ecss-stylesheet-add-rule parent-sheet schemas ".child > .item:first-child"
                              '(test/color "caller"))
    (ecss-stylesheet-add-rule parent-sheet schemas ".item:last-child"
                              '(test/color "leak"))
    (ecss-stylesheet-add-rule child-sheet schemas ".item"
                              '(test/color "child"))
    (let* ((parent-scope (ecss-scope-create root parent-sheet :subjects members))
           (scopes (list parent-scope
                         (ecss-scope-create child child-sheet :parent parent-scope
                                            :subjects (list child fallback)))))
      ;; Caller mutation cannot transfer ownership in a mounted scope.
      (setcar (cdr members) fallback)
      (cl-mapc
       (lambda (subject expected)
         (should (equal expected
                        (ecss-computed-style-value
                         (ecss-compute-style schemas subject :scopes scopes)
                         'test/color))))
       (list root slot fallback outside) '("root" "caller" "child" "none")))))

(ert-deftest ecss-scope-target-membership-does-not-block-inheritance ()
  "Excluded nodes inherit computed values but receive no scoped declarations."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "none" :inherits t
                             :validator stringp :impacts (paint))))))
         (root (ecss-subject-create))
         (child (ecss-subject-create :parent root))
         (sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule sheet schemas "&" '(test/color "inherited"))
    (ecss-stylesheet-add-rule sheet schemas "*" '(test/color "leak"))
    (let* ((scopes (list (ecss-scope-create root sheet :subjects (list root))))
           (parent (ecss-compute-style schemas root :scopes scopes)))
      (should (equal "inherited"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child :scopes scopes
                                          :parent-style parent)
                      'test/color))))
    (should (equal "none"
                   (ecss-computed-style-value
                    (ecss-compute-style
                     schemas root :scopes
                     (list (ecss-scope-create root sheet :subjects nil)))
                    'test/color)))
    (should-error (ecss-scope-create root sheet :subjects [invalid])
                  :type 'wrong-type-argument)
    (should-error (ecss-scope-create root sheet :subjects '(bad . tail))
                  :type 'wrong-type-argument)))

(ert-deftest ecss-scope-resolver-cannot-mutate-mounted-declarations ()
  "Resolving mutable values preserves later computations of the same scope."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "none" :validator stringp
                             :impacts (paint))))))
         (root (ecss-subject-create))
         (sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule sheet schemas "&" '(test/color "before"))
    (let ((scopes (list (ecss-scope-create root sheet))))
      (dotimes (_ 3)
        (let ((changed
               (ecss-compute-style
                schemas root :scopes scopes :provenance t
                :value-resolver
                (lambda (value _property _subject)
                  (aset value 0 ?B)
                  value))))
          (should (equal "Before"
                         (ecss-computed-style-value changed 'test/color)))
          (let ((value (ecss-computed-style-value changed 'test/color)))
            (aset value 1 ?X)))
        (should (equal "before"
                       (ecss-computed-style-value
                        (ecss-compute-style schemas root :scopes scopes)
                        'test/color)))))))

(ert-deftest ecss-scope-distributes-anchoring-inside-is-and-where ()
  "Branches inside `:is()' and `:where()' anchor independently in scopes."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "default"
                             :validator stringp :impacts (paint))
                            (:id test/tag :initial "none"
                             :validator stringp :impacts (paint))))))
         (outside (ecss-subject-create :type "div" :classes '("a" "b" "x" "y")))
         (root-a (ecss-subject-create :parent outside :type "div"
                                      :classes '("a")))
         (root-b (ecss-subject-create :parent outside :type "div"
                                      :classes '("b" "x")))
         (root-y (ecss-subject-create :parent outside :type "div"
                                      :classes '("y")))
         (child-a (ecss-subject-create :parent root-a :type "div"
                                       :classes '("a")))
         (child-b (ecss-subject-create :parent root-a :type "div"
                                       :classes '("b")))
         (child-x (ecss-subject-create :parent root-y :type "div"
                                       :classes '("x")))
         (child-y (ecss-subject-create :parent root-y :type "div"
                                       :classes '("y")))
         (child-c-from-a (ecss-subject-create :parent root-a :classes '("c")))
         (child-c-from-b (ecss-subject-create :parent root-b :classes '("c")))
         (grandchild-c (ecss-subject-create :parent child-b :classes '("c")))
         (is-sheet (ecss-stylesheet-create))
         (where-sheet (ecss-stylesheet-create))
         (compound-sheet (ecss-stylesheet-create))
         (combinator-sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule is-sheet schemas ":is(&.a, .b)"
                              '(test/color "hit"))
    (let ((scope-a (list (ecss-scope-create root-a is-sheet)))
          (scope-b (list (ecss-scope-create root-b is-sheet))))
      ;; Matches scope-root.a and descendant .b.
      (should (equal "hit"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-a :scopes scope-a)
                      'test/color)))
      (should (equal "hit"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-b :scopes scope-a)
                      'test/color)))
      ;; Never matches scope-root.b, descendant .a, or external .b.
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-b :scopes scope-b)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-a :scopes scope-a)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas outside :scopes scope-a)
                      'test/color))))
    ;; `:where(.x, &.y)' distributes the same way and preserves zero specificity.
    (ecss-stylesheet-add-rule where-sheet schemas ":where(.x, &.y)"
                              '(test/color "where-hit"))
    (let ((scope-y (list (ecss-scope-create root-y where-sheet)))
          (scope-b (list (ecss-scope-create root-b where-sheet))))
      (should (equal "where-hit"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-y :scopes scope-y)
                      'test/color)))
      (should (equal "where-hit"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-x :scopes scope-y)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-b :scopes scope-b)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-y :scopes scope-y)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas outside :scopes scope-y)
                      'test/color))))
    ;; Compound `div:is(&.a, .b)' and root-anchored `&:is(.a, .b)' both work.
    (ecss-stylesheet-add-rule compound-sheet schemas "div:is(&.a, .b)"
                              '(test/color "compound"))
    (ecss-stylesheet-add-rule compound-sheet schemas "&:is(.a, .b)"
                              '(test/tag "root-only"))
    (let ((scope-a (list (ecss-scope-create root-a compound-sheet)))
          (scope-b (list (ecss-scope-create root-b compound-sheet))))
      (should (equal "compound"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-a :scopes scope-a)
                      'test/color)))
      (should (equal "compound"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-b :scopes scope-a)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-b :scopes scope-b)
                      'test/color)))
      (should (equal "root-only"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas root-b :scopes scope-b)
                      'test/tag)))
      (should (equal "none"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-b :scopes scope-a)
                      'test/tag))))
    ;; Combinator `:is(&.a, .b) > .c' does not let scope-root.b satisfy `.b'.
    (ecss-stylesheet-add-rule combinator-sheet schemas ":is(&.a, .b) > .c"
                              '(test/color "comb"))
    (let ((scope-a (list (ecss-scope-create root-a combinator-sheet)))
          (scope-b (list (ecss-scope-create root-b combinator-sheet))))
      (should (equal "comb"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-c-from-a :scopes scope-a)
                      'test/color)))
      (should (equal "comb"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas grandchild-c :scopes scope-a)
                      'test/color)))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-c-from-b :scopes scope-b)
                      'test/color))))))

(ert-deftest ecss-scope-mounted-beats-global-unscoped-stylesheet ()
  "Mounted scopes beat global unscoped stylesheets on equal specificity."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "default"
                             :validator stringp :impacts (paint))
                            (:id test/tag :initial "none"
                             :validator stringp :impacts (paint))))))
         (outer (ecss-subject-create :classes '("outer")))
         (inner (ecss-subject-create :parent outer :classes '("inner")))
         (child (ecss-subject-create :parent inner :classes '("item")))
         (global (ecss-stylesheet-create))
         (mounted (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule global schemas "*" '(test/tag "global"))
    (ecss-stylesheet-add-rule global schemas ".item" '(test/color "global"))
    (ecss-stylesheet-add-rule mounted schemas "&" '(test/tag "mounted-root"))
    (ecss-stylesheet-add-rule mounted schemas ".item" '(test/color "mounted"))
    (let* ((scope (ecss-scope-create outer mounted))
           (child-style (ecss-compute-style schemas child
                                            :stylesheet global
                                            :scopes (list scope)))
           (root-style (ecss-compute-style schemas outer
                                           :stylesheet global
                                           :scopes (list scope))))
      (should (equal "mounted"
                     (ecss-computed-style-value child-style 'test/color)))
      (should (equal "mounted-root"
                     (ecss-computed-style-value root-style 'test/tag))))
    ;; A mounted rule with rule-level :scope still beats global unscoped and
    ;; ranks nearer rule-level scopes ahead of farther ones.
    (let ((scoped-mount (ecss-stylesheet-create)))
      (ecss-stylesheet-add-rule scoped-mount schemas ".item"
                                '(test/color "mount-outer-scope")
                                :scope ".outer")
      (ecss-stylesheet-add-rule scoped-mount schemas ".item"
                                '(test/color "mount-inner-scope")
                                :scope ".inner")
      (let* ((scope (ecss-scope-create outer scoped-mount))
             (style (ecss-compute-style schemas child
                                        :stylesheet global
                                        :scopes (list scope))))
        (should (equal "mount-inner-scope"
                       (ecss-computed-style-value style 'test/color)))))))

(ert-deftest ecss-scope-combinator-anchors-left-branch-off-root ()
  "Ordinary combinators inside mounted scopes do not match root on left."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/color :initial "default"
                             :validator stringp :impacts (paint))
                            (:id test/tag :initial "none"
                             :validator stringp :impacts (paint))
                            (:id test/flag :initial "no"
                             :validator stringp :impacts (paint))))))
         (root (ecss-subject-create :type "div" :classes '("a" "b")))
         (child-c (ecss-subject-create :parent root :type "div"
                                       :classes '("c" "y")))
         (mid-b (ecss-subject-create :parent root :type "div"
                                     :classes '("a" "b")))
         (grandchild-c (ecss-subject-create :parent mid-b :type "div"
                                            :classes '("c" "y")))
         (sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-add-rule sheet schemas ".b > .c" '(test/color "child"))
    (ecss-stylesheet-add-rule sheet schemas ":is(.b > .c)" '(test/tag "is"))
    (ecss-stylesheet-add-rule sheet schemas ".a > :is(&.x, .y)"
                              '(test/flag "yes"))
    (let ((scopes (list (ecss-scope-create root sheet))))
      (should (equal "default"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-c :scopes scopes)
                      'test/color)))
      (should (equal "none"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-c :scopes scopes)
                      'test/tag)))
      (should (equal "no"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas child-c :scopes scopes)
                      'test/flag)))
      (should (equal "child"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas grandchild-c :scopes scopes)
                      'test/color)))
      (should (equal "is"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas grandchild-c :scopes scopes)
                      'test/tag)))
      (should (equal "yes"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas grandchild-c :scopes scopes)
                      'test/flag))))))

(ert-deftest ecss-scope-inline-source-order-follows-mounted-scopes ()
  "Inline declarations receive source order strictly after mounted scopes."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'test '((:id test/a :initial "none" :validator stringp
                             :impacts (paint))
                            (:id test/b :initial "none" :validator stringp
                             :impacts (paint))))))
         (root (ecss-subject-create))
         (child (ecss-subject-create :parent root :classes '("item")))
         (s1 (ecss-stylesheet-create))
         (s2 (ecss-stylesheet-create)))
    (dotimes (_ 3)
      (ecss-stylesheet-add-rule s1 schemas ".item" '(test/a "s1")))
    (dotimes (_ 3)
      (ecss-stylesheet-add-rule s2 schemas ".item" '(test/a "s2")))
    (let* ((style (ecss-compute-style
                   schemas child
                   :scopes (list (ecss-scope-create root s1)
                                 (ecss-scope-create root s2))
                   :declarations '(test/b "inline")
                   :provenance t))
           (prov (ecss-computed-style-provenance style))
           (scope-order (plist-get (plist-get prov 'test/a) :source-order))
           (inline-order (plist-get (plist-get prov 'test/b) :source-order)))
      (should (> inline-order scope-order)))))

(provide 'ecss-scope-tests)
;;; ecss-scope-tests.el ends here
