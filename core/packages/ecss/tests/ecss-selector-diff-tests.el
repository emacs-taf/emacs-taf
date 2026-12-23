;;; ecss-selector-diff-tests.el --- Selector fast-path differential tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API dual-path differential acceptance tests for pre-validated
;; selector matching and O(1) structural/sibling subject adapter callbacks.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'ecss)

(cl-defstruct (ecss-sel-diff--node (:constructor ecss-sel-diff--make-node))
  type id classes attributes states parent children
  child-index prev-sibling)

(defun ecss-sel-diff--link (parent children)
  "Attach CHILDREN under PARENT and populate O(1) index/sibling links."
  (setf (ecss-sel-diff--node-children parent) children)
  (let ((prev nil)
        (index 0))
    (dolist (child children parent)
      (setf (ecss-sel-diff--node-parent child) parent
            (ecss-sel-diff--node-child-index child) index
            (ecss-sel-diff--node-prev-sibling child) prev)
      (setq prev child
            index (1+ index)))))

(defun ecss-sel-diff--build-tree ()
  "Return `(ALL-NODES . INDEXED-MAP)' for a rich custom node tree."
  (let* ((root (ecss-sel-diff--make-node :type "root" :id "doc" :classes '("app")))
         (empty-box (ecss-sel-diff--make-node :type "box" :id "empty"
                                              :classes '("item" "first")))
         (solo-leaf (ecss-sel-diff--make-node :type "span" :id "solo"
                                              :classes '("leaf")))
         (solo-box (ecss-sel-diff--make-node :type "box" :id "solo-wrap"
                                             :classes '("item")))
         (r1 (ecss-sel-diff--make-node :type "row" :id "r1"
                                       :classes '("item" "first")
                                       :attributes '(("data-k" . "a"))))
         (c1 (ecss-sel-diff--make-node :type "cell" :id "c1"
                                       :classes '("special")))
         (r2 (ecss-sel-diff--make-node :type "row" :id "r2"
                                       :classes '("item")
                                       :states '("hover")))
         (c2 (ecss-sel-diff--make-node :type "cell" :id "c2"
                                       :classes '("item")))
         (r3 (ecss-sel-diff--make-node :type "row" :id "r3"
                                       :classes '("item" "special" "last")))
         (r3-leaf (ecss-sel-diff--make-node :type "span" :id "r3-leaf"
                                            :classes '("badge")))
         (c3 (ecss-sel-diff--make-node :type "cell" :id "c3"
                                       :classes '("last")))
         (list-box (ecss-sel-diff--make-node :type "section" :id "list"
                                             :classes '("item" "last")))
         (detached (ecss-sel-diff--make-node :type "orphan" :id "detached"
                                             :classes '("item"))))
    (ecss-sel-diff--link solo-box (list solo-leaf))
    (ecss-sel-diff--link r3 (list r3-leaf))
    (ecss-sel-diff--link list-box (list r1 c1 r2 c2 r3 c3))
    (ecss-sel-diff--link root (list empty-box solo-box list-box))
    (list :all (list root empty-box solo-box solo-leaf
                     list-box r1 c1 r2 c2 r3 r3-leaf c3 detached)
          :root root :empty-box empty-box :solo-box solo-box
          :solo-leaf solo-leaf :list-box list-box
          :r1 r1 :c1 c1 :r2 r2 :c2 c2 :r3 r3 :r3-leaf r3-leaf :c3 c3
          :detached detached)))

(defun ecss-sel-diff--plain-adapter (&optional children-counter)
  "Return an adapter using only the 7 base callbacks."
  (ecss-subject-adapter-create
   :type #'ecss-sel-diff--node-type
   :id #'ecss-sel-diff--node-id
   :classes #'ecss-sel-diff--node-classes
   :attributes #'ecss-sel-diff--node-attributes
   :states #'ecss-sel-diff--node-states
   :parent #'ecss-sel-diff--node-parent
   :children (lambda (node)
               (when children-counter
                 (cl-incf (car children-counter)))
               (ecss-sel-diff--node-children node))))

(defun ecss-sel-diff--fast-adapter (&optional children-counter fallback-nodes)
  "Return an adapter with O(1) `:child-index', `:child-count', `:prev-sibling'.
When CHILDREN-COUNTER is a cons cell, increment its car on `:children' calls.
When FALLBACK-NODES is non-nil, return nil from `:child-index' and
`:child-count' on those nodes to verify seamless fallback."
  (ecss-subject-adapter-create
   :type #'ecss-sel-diff--node-type
   :id #'ecss-sel-diff--node-id
   :classes #'ecss-sel-diff--node-classes
   :attributes #'ecss-sel-diff--node-attributes
   :states #'ecss-sel-diff--node-states
   :parent #'ecss-sel-diff--node-parent
   :children (lambda (node)
               (when children-counter
                 (cl-incf (car children-counter)))
               (ecss-sel-diff--node-children node))
   :child-index (lambda (node)
                  (unless (memq node fallback-nodes)
                    (ecss-sel-diff--node-child-index node)))
   :child-count (lambda (node)
                  (unless (memq node fallback-nodes)
                    (length (ecss-sel-diff--node-children node))))
   :prev-sibling #'ecss-sel-diff--node-prev-sibling))

(ert-deftest ecss-selector-diff-prevalidated-fast-path-and-errors ()
  "Parsed and raw AST selectors match identically and preserve error contracts."
  (let* ((tree (ecss-sel-diff--build-tree))
         (nodes (plist-get tree :all))
         (adapter (ecss-sel-diff--plain-adapter))
         (strings '("section#list > row.item:hover"
                    "row + cell, span.badge"
                    ":is(.first, .last):not(:empty)"
                    "root:has(> section > row:nth-child(odd))")))
    (dolist (sel-str strings)
      (let ((parsed (ecss-selector-parse sel-str))
            (normalized (ecss-selector-normalize sel-str)))
        (dotimes (_ 3)
          (dolist (node nodes)
            (let ((expected (not (null (ecss-selector-match-p
                                        sel-str node adapter)))))
              (should (eq (not (null (ecss-selector-match-p
                                      parsed node adapter)))
                          expected))
              (should (eq (not (null (ecss-selector-match-p
                                      normalized node adapter)))
                          expected)))))
        (should (equal (ecss-selector-specificity parsed)
                       (ecss-selector-specificity sel-str)))))
    ;; Raw caller-built AST is validated on first use without mutation.
    (let* ((raw-class (list :class "item"))
           (raw-ast (list :and (list :type "row") raw-class))
           (snapshot (copy-tree raw-ast))
           (r2 (plist-get tree :r2))
           (c2 (plist-get tree :c2)))
      (should (ecss-selector-match-p raw-ast r2 adapter))
      (should-not (ecss-selector-match-p raw-ast c2 adapter))
      (should (ecss-selector-match-p raw-ast r2 adapter))
      (should (equal raw-ast snapshot))
      (should (eq (nth 2 raw-ast) raw-class)))
    ;; Invalid selectors continue to signal ecss-invalid-selector everywhere.
    (let ((r1 (plist-get tree :r1)))
      (dolist (bad '("" "div >" ":nth-child(what)" ":nth-of-type(2n of .item)"
                     ":lang(   )" (:unknown "x") (:type)
                     (:attr "a" "??" "b" nil) (:state ("nth-child" "bad"))
                     (:descendant (:type "a"))))
        (should-error (ecss-selector-match-p bad r1 adapter)
                      :type 'ecss-invalid-selector)
        (should-error (ecss-selector-specificity bad)
                      :type 'ecss-invalid-selector)
        (should-error (ecss-selector-normalize bad)
                      :type 'ecss-invalid-selector)
        (should-error (ecss-selector-subject-local-p bad)
                      :type 'ecss-invalid-selector))
      ;; Even a parsed AST with invalid nth payload still fails validation.
      (let ((bad-parsed (ecss-selector-parse ":nth-child(what)")))
        (should-error (ecss-selector-match-p bad-parsed r1 adapter)
                      :type 'ecss-invalid-selector)
        (should-error (ecss-selector-specificity bad-parsed)
                      :type 'ecss-invalid-selector)))))

(ert-deftest ecss-selector-diff-optional-adapter-callback-validation ()
  "Non-nil invalid optional adapter callbacks signal `ecss-invalid-subject-adapter'."
  (let ((base (list :type #'ecss-sel-diff--node-type
                    :id #'ecss-sel-diff--node-id
                    :classes #'ecss-sel-diff--node-classes
                    :attributes #'ecss-sel-diff--node-attributes
                    :states #'ecss-sel-diff--node-states
                    :parent #'ecss-sel-diff--node-parent
                    :children #'ecss-sel-diff--node-children)))
    ;; Partial optional subsets are valid.
    (should (apply #'ecss-subject-adapter-create
                   (append base (list :child-index #'ecss-sel-diff--node-child-index))))
    (should (apply #'ecss-subject-adapter-create
                   (append base (list :child-count (lambda (_) 0)))))
    (should (apply #'ecss-subject-adapter-create
                   (append base (list :prev-sibling #'ecss-sel-diff--node-prev-sibling))))
    ;; Non-function non-nil values are rejected.
    (dolist (key '(:child-index :child-count :prev-sibling))
      (dolist (bad '(42 "not-a-fn" t (not-a-fn)))
        (should-error
         (apply #'ecss-subject-adapter-create (append base (list key bad)))
         :type 'ecss-invalid-subject-adapter)))))

(ert-deftest ecss-selector-diff-o1-adapter-matches-plain-adapter ()
  "Fast O(1) adapter matches plain adapter identically across structural/sibling selectors."
  (let* ((tree (ecss-sel-diff--build-tree))
         (nodes (plist-get tree :all))
         (fast-children-calls (list 0))
         (plain-adapter (ecss-sel-diff--plain-adapter))
         (fast-adapter (ecss-sel-diff--fast-adapter fast-children-calls))
         (partial-adapter (ecss-sel-diff--fast-adapter
                           nil (list (plist-get tree :r2)
                                     (plist-get tree :list-box))))
         (o1-selectors
          '(":first-child" ":last-child" ":only-child" ":empty" ":root"
            ":nth-child(1)" ":nth-child(odd)" ":nth-child(even)"
            ":nth-child(3n+2)" ":nth-child(-n+3)" ":nth-child(0n+2)"
            ":nth-child(0n)"
            ":nth-last-child(1)" ":nth-last-child(2)" ":nth-last-child(odd)"
            ":nth-last-child(even)" ":nth-last-child(2n+1)" ":nth-last-child(-n+2)"
            "row + cell" "cell + row" ".item + .item" "row + row"
            "row ~ cell" ".first ~ .last" ".missing ~ row"
            "section > .item ~ .item:last-child"
            "row.item:first-child:not(:empty)"
            "box > span:only-child:empty"
            ":is(:first-child, :last-child)"))
         (other-selectors
          '(":nth-child(2n of .item)" ":nth-last-child(odd of .item, .special)"
            ":first-of-type" ":last-of-type" ":only-of-type"
            ":nth-of-type(2)" ":nth-last-of-type(odd)"
            "root:has(> section > .item:last-child)"
            "section:has(row + cell.special)")))
    ;; Every O(1) selector produces identical results with ZERO `:children' calls.
    (dolist (sel-str o1-selectors)
      (let ((parsed (ecss-selector-parse sel-str)))
        (dolist (node nodes)
          (let ((plain-res (not (null (ecss-selector-match-p
                                       parsed node plain-adapter))))
                (fast-res (not (null (ecss-selector-match-p
                                      parsed node fast-adapter))))
                (partial-res (not (null (ecss-selector-match-p
                                         parsed node partial-adapter)))))
            (should (eq fast-res plain-res))
            (should (eq partial-res plain-res))))))
    (should (= (car fast-children-calls) 0))
    ;; Type-relative, filtered-nth, and :has selectors also agree identically.
    (dolist (sel-str other-selectors)
      (let ((parsed (ecss-selector-parse sel-str)))
        (dolist (node nodes)
          (let ((plain-res (not (null (ecss-selector-match-p
                                       parsed node plain-adapter))))
                (fast-res (not (null (ecss-selector-match-p
                                      parsed node fast-adapter))))
                (partial-res (not (null (ecss-selector-match-p
                                         parsed node partial-adapter)))))
            (should (eq fast-res plain-res))
            (should (eq partial-res plain-res))))))))

(ert-deftest ecss-selector-diff-o1-adapter-respects-scope-boundaries ()
  "O(1) callbacks never leak parent or sibling facts across mounted scope roots."
  (let* ((schemas (ecss-schema-set-compose
                   (ecss-schema-package-create
                    'scope-diff
                    '((:id scope-diff/leak :initial "safe" :validator stringp
                           :impacts (paint))
                      (:id scope-diff/hit :initial "none" :validator stringp
                           :impacts (paint))))))
         (tree (ecss-sel-diff--build-tree))
         (list-box (plist-get tree :list-box))
         (nodes (plist-get tree :all))
         (plain-adapter (ecss-sel-diff--plain-adapter))
         (fast-adapter (ecss-sel-diff--fast-adapter))
         (sheet (ecss-stylesheet-create)))
    ;; None of these may match `list-box' because `list-box' is the scope root
    ;; even though in the host tree it has parent `root' and preceding siblings.
    (dolist (sel '("&:last-child" "&:nth-child(3)" "&:nth-last-child(1)"
                   "box + &" "box ~ &" "&:first-child" "&:only-child"))
      (ecss-stylesheet-add-rule sheet schemas sel '(scope-diff/leak "leaked")))
    ;; Inside the scope, structural and sibling rules match descendants normally.
    (ecss-stylesheet-add-rule sheet schemas "& > row:first-child"
                              '(scope-diff/hit "first-row"))
    (ecss-stylesheet-add-rule sheet schemas "row + cell"
                              '(scope-diff/hit "after-row"))
    (ecss-stylesheet-add-rule sheet schemas ".first ~ .last"
                              '(scope-diff/hit "later-last"))
    (ecss-stylesheet-add-rule sheet schemas "span:empty"
                              '(scope-diff/hit "empty-span"))
    (let ((scopes (list (ecss-scope-create list-box sheet))))
      (dolist (node nodes)
        (let ((plain-style (ecss-compute-style schemas node
                                               :scopes scopes
                                               :adapter plain-adapter
                                               :provenance t))
              (fast-style (ecss-compute-style schemas node
                                              :scopes scopes
                                              :adapter fast-adapter
                                              :provenance t)))
          (should (equal (ecss-computed-style-values fast-style)
                         (ecss-computed-style-values plain-style)))
          (should (equal (ecss-computed-style-provenance fast-style)
                         (ecss-computed-style-provenance plain-style)))))
      (should (equal "safe"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas list-box
                                          :scopes scopes :adapter fast-adapter)
                      'scope-diff/leak)))
      (should (equal "first-row"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas (plist-get tree :r1)
                                          :scopes scopes :adapter fast-adapter)
                      'scope-diff/hit)))
      (should (equal "empty-span"
                     (ecss-computed-style-value
                      (ecss-compute-style schemas (plist-get tree :r3-leaf)
                                          :scopes scopes :adapter fast-adapter)
                      'scope-diff/hit))))))

(provide 'ecss-selector-diff-tests)
;;; ecss-selector-diff-tests.el ends here
