;;; ecss-cascade-diff-tests.el --- Indexed & vectorized cascade differential tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API dual-path differential acceptance tests proving that rule-indexed
;; stylesheets, frozen precompiled scopes, and fixed-slot vectorized computed
;; styles match an unindexed reference across all CSS cascade features.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'ecss)

(defun ecss-cascade-diff--schemas ()
  "Return a multi-property schema set with shorthands, aliases, and validators."
  (ecss-schema-set-compose
   (ecss-schema-package-create
    'diff
    (append
     (list
      (list :id 'diff/color :initial "black" :inherits t
            :aliases '(:fg) :validator #'stringp :impacts '(paint))
      (list :id 'diff/bg :initial "white" :inherits nil
            :aliases '(:bg) :validator #'stringp :impacts '(paint))
      (list :id 'diff/width :initial 0 :inherits nil
            :normalizer (lambda (v) (if (integerp v) (* v 2) v))
            :validator #'integerp :impacts '(geometry))
      (list :id 'diff/font :initial "mono" :inherits t
            :validator #'stringp :impacts '(paint geometry))
      (list :id 'diff/tag :initial nil :inherits t
            :impacts '(data)))
     (mapcar (lambda (prop)
               (list :id prop :initial 0 :validator #'integerp
                     :impacts '(geometry)))
             '(diff/pad-top diff/pad-right diff/pad-bottom diff/pad-left))
     (list
      (list :id 'diff/pad :initial nil :impacts '(geometry)
            :shorthand
            (lambda (v)
              (list 'diff/pad-top v 'diff/pad-right v
                    'diff/pad-bottom v 'diff/pad-left v))))))))

(defun ecss-cascade-diff--tree ()
  "Return a plist of subjects covering tags, ids, duplicate classes, and depth."
  (let* ((badge (ecss-subject-create
                 :type "span" :id "badge" :classes '("badge" "accent")
                 :attributes '(("data-role" . "status"))))
         (primary (ecss-subject-create
                   :type "button" :id "save"
                   :classes '("btn" "primary" "btn")
                   :attributes '(("data-role" . "primary")
                                 ("lang" . "en-US"))
                   :states '("hover")
                   :children (list badge)))
         (secondary (ecss-subject-create
                     :type "button" :id "cancel"
                     :classes '("btn" "secondary")
                     :attributes '(("data-role" . "secondary"))))
         (inner (ecss-subject-create
                 :type "section" :id "inner" :classes '("panel" "inner")
                 :children (list primary secondary)))
         (note (ecss-subject-create
                :type "p" :classes '("note" "accent")))
         (outer (ecss-subject-create
                 :type "main" :id "outer" :classes '("panel" "outer")
                 :children (list inner note)))
         (root (ecss-subject-create
                :type "div" :id "app" :classes '("root")
                :children (list outer))))
    (list :root root :outer outer :inner inner
          :primary primary :secondary secondary :badge badge :note note
          :all (list root outer inner primary secondary badge note))))

(defun ecss-cascade-diff--populate-sheet (schemas)
  "Populate a rich stylesheet exercising all bucket kinds and cascade rules."
  (let ((sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-declare-layers sheet '(reset base theme components) 'author)
    (ecss-stylesheet-declare-layers sheet '(user-base user-override) 'user)
    ;; Universal, tag, class, id, multi-bucket lists, :is, :where, :not, :has.
    (ecss-stylesheet-add-rule
     sheet schemas "*" '(diff/color "ua-gray" diff/pad 1) :origin 'ua)
    (ecss-stylesheet-add-rule
     sheet schemas "button" '(diff/bg "user-bg") :origin 'user :layer 'user-base)
    (ecss-stylesheet-add-rule
     sheet schemas ".btn" '(:bg "reset-bg" diff/pad 2) :layer 'reset)
    (ecss-stylesheet-add-rule
     sheet schemas "button.btn"
     '(:fg "base-fg" diff/width 5 --accent "teal" --pad 4)
     :layer 'base)
    (ecss-stylesheet-add-rule
     sheet schemas "#other, .primary, span.badge"
     (list 'diff/color (ecss-var '--accent) 'diff/pad-left (ecss-var '--pad))
     :layer 'theme)
    (ecss-stylesheet-add-rule
     sheet schemas ":is(.primary, .secondary)"
     '(diff/font "sans") :layer 'components)
    (ecss-stylesheet-add-rule
     sheet schemas ":where(#save, .note)"
     '(diff/tag (from-where)))
    (ecss-stylesheet-add-rule
     sheet schemas "button:not(.disabled)"
     '(diff/pad-right 9) :layer 'components)
    (ecss-stylesheet-add-rule
     sheet schemas "section.inner > button#save"
     (list 'diff/bg (ecss-important "important-base"))
     :layer 'base)
    (ecss-stylesheet-add-rule
     sheet schemas "#save"
     (list 'diff/bg (ecss-important "important-components"))
     :layer 'components)
    (ecss-stylesheet-add-rule
     sheet schemas "button + button.secondary"
     (list 'diff/color (ecss-wide-value 'inherit)
           'diff/pad-top (ecss-wide-value 'initial)
           'diff/bg (ecss-wide-value 'unset)))
    (ecss-stylesheet-add-rule
     sheet schemas ".accent"
     '(diff/color "scoped-outer") :scope ".outer")
    (ecss-stylesheet-add-rule
     sheet schemas ".accent"
     '(diff/color "scoped-inner") :scope ".inner")
    (ecss-stylesheet-add-rule
     sheet schemas "button:has(> span#badge)"
     '(diff/width 11))
    (ecss-stylesheet-add-rule
     sheet schemas "#cancel"
     (list 'diff/font (ecss-wide-value 'revert-layer)) :layer 'components)
    sheet))

(defun ecss-cascade-diff--assert-styles-equal (schemas left right)
  "Assert that computed styles LEFT and RIGHT are identical across all APIs."
  (should (equal (ecss-computed-style-values left)
                 (ecss-computed-style-values right)))
  (should (equal (ecss-computed-style-custom-properties left)
                 (ecss-computed-style-custom-properties right)))
  (should (equal (ecss-computed-style-active-properties left)
                 (ecss-computed-style-active-properties right)))
  (should (equal (ecss-computed-style-specified-properties left)
                 (ecss-computed-style-specified-properties right)))
  (should (equal (ecss-computed-style-provenance left)
                 (ecss-computed-style-provenance right)))
  (should (equal (ecss-computed-style-diagnostics left)
                 (ecss-computed-style-diagnostics right)))
  (dolist (prop (append (ecss-schema-set-property-ids schemas)
                        '(:fg :bg unknown/prop)))
    (should (equal (ecss-computed-style-value left prop :absent)
                   (ecss-computed-style-value right prop :absent)))
    (should (eq (not (null (ecss-computed-style-present-p left prop)))
                (not (null (ecss-computed-style-present-p right prop)))))
    (should (eq (not (null (ecss-computed-style-specified-p left prop)))
                (not (null (ecss-computed-style-specified-p right prop)))))
    (should (equal (ecss-computed-style-property-fact left prop)
                   (ecss-computed-style-property-fact right prop))))
  (dolist (pair '((diff/color diff/bg) (:fg diff/width)
                  (diff/pad-left diff/pad-right) (diff/pad diff/color)
                  (diff/font diff/tag)))
    (should (eq (ecss-computed-style-precedence-winner left pair)
                (ecss-computed-style-precedence-winner right pair)))))

(ert-deftest ecss-cascade-diff-indexed-sheet-matches-unindexed-rules ()
  "Indexed `:stylesheet' matches linear unindexed `:rules' bit-for-bit."
  (let* ((schemas (ecss-cascade-diff--schemas))
         (tree (ecss-cascade-diff--tree))
         (sheet (ecss-cascade-diff--populate-sheet schemas))
         (raw-rules (ecss-stylesheet-rules sheet))
         (root (plist-get tree :root))
         (outer (plist-get tree :outer))
         (inner (plist-get tree :inner))
         (primary (plist-get tree :primary))
         (secondary (plist-get tree :secondary))
         (badge (plist-get tree :badge))
         (note (plist-get tree :note))
         (inline-map (list (cons primary (list 'diff/pad-bottom 7
                                               '--inline-var "gold"
                                               'diff/tag (list 'v (ecss-var '--inline-var))))
                           (cons badge (list 'diff/width (ecss-var '--missing 3)))))
         (indexed-styles (make-hash-table :test #'eq))
         (linear-styles (make-hash-table :test #'eq)))
    (dolist (node (list root outer inner primary secondary badge note))
      (let* ((parent (ecss-subject-parent node))
             (decls (cdr (assq node inline-map)))
             (indexed (ecss-compute-style
                       schemas node
                       :stylesheet sheet
                       :declarations decls
                       :parent-style (and parent (gethash parent indexed-styles))
                       :provenance t))
             (linear (ecss-compute-style
                      schemas node
                      :rules raw-rules
                      :declarations decls
                      :parent-style (and parent (gethash parent linear-styles))
                      :provenance t)))
        (puthash node indexed indexed-styles)
        (puthash node linear linear-styles)
        (ecss-cascade-diff--assert-styles-equal schemas indexed linear)))
    ;; Spot-check concrete cascade invariants on key nodes.
    (let ((p-style (gethash primary indexed-styles))
          (b-style (gethash badge indexed-styles))
          (s-style (gethash secondary indexed-styles)))
      ;; Important base beats important components (layer reversal).
      (should (equal (ecss-computed-style-value p-style 'diff/bg)
                     "important-base"))
      ;; Normalizer doubled 11 -> 22.
      (should (= (ecss-computed-style-value p-style 'diff/width) 22))
      ;; Shorthand expanded + longhand overridden + inline bottom.
      (should (= (ecss-computed-style-value p-style 'diff/pad-top) 2))
      (should (= (ecss-computed-style-value p-style 'diff/pad-right) 9))
      (should (= (ecss-computed-style-value p-style 'diff/pad-bottom) 7))
      (should (= (ecss-computed-style-value p-style 'diff/pad-left) 4))
      ;; Inherited custom property --accent + fallback var.
      (should (equal (ecss-computed-style-value b-style 'diff/color)
                     "scoped-inner"))
      (should (= (ecss-computed-style-value b-style 'diff/width) 6))
      ;; Adjacent sibling rule with CSS-wide inherit/initial/unset.
      (should (= (ecss-computed-style-value s-style 'diff/pad-top) 0))
      (should (equal (ecss-computed-style-value s-style 'diff/bg) "white"))
      ;; Precedence winner with alias vs canonical.
      (should (eq (ecss-computed-style-precedence-winner
                   p-style '(:fg diff/bg))
                  'diff/bg)))))

(defun ecss-cascade-diff--reference-best-rule
    (entries subject property)
  "Brute-force unindexed reference selecting winning value for PROPERTY.
ENTRIES is a list of `(SELECTOR-STR ORIGIN LAYER-RANK SCOPE-ROOT DISTANCE
SOURCE-ORDER DECLARATIONS)' tuples."
  (let (best-key best-val)
    (dolist (entry entries best-val)
      (pcase-let ((`(,sel ,origin ,layer-rank ,_sroot ,dist ,order ,decls) entry))
        (when (and (plist-member decls property)
                   (ecss-selector-match-p sel subject))
          (let* ((raw (plist-get decls property))
                 (imp (and (consp raw) (eq (car raw) :imp)))
                 (val (if imp (cadr raw) raw))
                 (level (cond ((and imp (eq origin 'ua)) 6)
                              ((and imp (eq origin 'user)) 5)
                              ((and imp (eq origin 'author)) 4)
                              ((eq origin 'author) 2)
                              ((eq origin 'user) 1)
                              (t 0)))
                 (lrank (cond ((and imp (null layer-rank)) -1000000)
                              ((null layer-rank) 1000000)
                              (imp (- layer-rank))
                              (t layer-rank)))
                 (spec (ecss-selector-specificity sel))
                 (key (list level lrank (nth 0 spec) (nth 1 spec) (nth 2 spec)
                            (- dist) order)))
            (when (or (null best-key)
                      (cl-loop for a in key for b in best-key
                               when (/= a b) return (> a b)
                               finally return nil))
              (setq best-key key best-val val))))))))

(ert-deftest ecss-cascade-diff-precompiled-scopes-match-reference-and-freeze ()
  "Precompiled mounted scopes match an unindexed reference and freeze snapshots."
  (let* ((schemas (ecss-cascade-diff--schemas))
         (tree (ecss-cascade-diff--tree))
         (outer (plist-get tree :outer))
         (inner (plist-get tree :inner))
         (primary (plist-get tree :primary))
         (secondary (plist-get tree :secondary))
         (badge (plist-get tree :badge))
         (note (plist-get tree :note))
         (outer-sheet (ecss-stylesheet-create))
         (inner-sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-declare-layers outer-sheet '(base theme))
    (ecss-stylesheet-add-rule outer-sheet schemas "&" '(diff/color "outer-root"))
    (ecss-stylesheet-add-rule outer-sheet schemas ".btn"
                              '(diff/color "outer-btn" diff/pad 3) :layer 'base)
    (ecss-stylesheet-add-rule outer-sheet schemas "#save, .note"
                              '(diff/bg "outer-list") :layer 'theme)
    (ecss-stylesheet-add-rule inner-sheet schemas "&" '(diff/bg "inner-root"))
    (ecss-stylesheet-add-rule inner-sheet schemas ".btn"
                              '(diff/color "inner-btn"))
    (ecss-stylesheet-add-rule inner-sheet schemas "& > button.primary"
                              '(diff/bg "inner-primary"))
    (ecss-stylesheet-add-rule inner-sheet schemas ".badge"
                              (list 'diff/color (ecss-important "badge-imp")))
    (let* ((outer-scope (ecss-scope-create outer outer-sheet))
           (inner-scope (ecss-scope-create inner inner-sheet :parent outer-scope))
           (scopes (list outer-scope inner-scope))
           ;; Snapshot expected styles BEFORE mutating source stylesheets.
           (before-results
            (mapcar (lambda (node)
                      (cons node (ecss-compute-style
                                  schemas node :scopes scopes :provenance t)))
                    (plist-get tree :all))))
      ;; Mutate BOTH source stylesheets aggressively after scope creation.
      (ecss-stylesheet-add-rule outer-sheet schemas "*" '(diff/color "mutated"))
      (ecss-stylesheet-add-rule inner-sheet schemas "*" '(diff/bg "mutated"))
      (ecss-stylesheet-clear outer-sheet)
      ;; Verify mounted scopes remain 100% immutable and match before-results.
      (dolist (pair before-results)
        (let* ((node (car pair))
               (before (cdr pair))
               (after (ecss-compute-style
                       schemas node :scopes scopes :provenance t)))
          (ecss-cascade-diff--assert-styles-equal schemas before after)))
      ;; Verify against independent unindexed reference oracle on descendants.
      (let ((ref-entries-primary
             '((".btn" author 0 outer 2 2 (diff/color "outer-btn" diff/pad-top 3))
               ("#save" author 1 outer 2 3 (diff/bg "outer-list"))
               (".btn" author nil inner 1 102 (diff/color "inner-btn"))
               ("section.inner > button.primary" author nil inner 1 103
                (diff/bg "inner-primary"))))
            (p-style (cdr (assq primary before-results)))
            (s-style (cdr (assq secondary before-results)))
            (b-style (cdr (assq badge before-results)))
            (n-style (cdr (assq note before-results))))
        (should (equal (ecss-computed-style-value p-style 'diff/color)
                       (ecss-cascade-diff--reference-best-rule
                        ref-entries-primary primary 'diff/color)))
        (should (equal (ecss-computed-style-value p-style 'diff/bg)
                       (ecss-cascade-diff--reference-best-rule
                        ref-entries-primary primary 'diff/bg)))
        (should (equal (ecss-computed-style-value s-style 'diff/color) "inner-btn"))
        (should (equal (ecss-computed-style-value b-style 'diff/color) "badge-imp"))
        (should (equal (ecss-computed-style-value n-style 'diff/bg) "outer-list"))
        (should (equal (ecss-computed-style-value
                        (cdr (assq outer before-results)) 'diff/color)
                       "outer-root"))
        (should (equal (ecss-computed-style-value
                        (cdr (assq inner before-results)) 'diff/bg)
                       "inner-root"))))))

(ert-deftest ecss-cascade-diff-vector-copy-with-values-and-parent-fallback ()
  "Vectorized computed style handles partial copy-with-values and plist parents."
  (let* ((schemas (ecss-cascade-diff--schemas))
         (subject (ecss-subject-create :type "button"))
         (base (ecss-compute-style schemas subject
                                   :declarations '(diff/color "navy" diff/width 4)))
         (partial (ecss-computed-style-copy-with-values
                   base '(diff/color "crimson" extra/custom "kept")
                   :active-properties '(diff/color)
                   :specified-properties '(diff/color)))
         (child-from-partial (ecss-compute-style schemas subject
                                                 :parent-style partial))
         (child-from-plist (ecss-compute-style
                            schemas subject
                            :parent-style '(diff/color "olive" diff/font "serif"))))
    (should (equal (ecss-computed-style-value partial 'diff/color) "crimson"))
    (should (equal (ecss-computed-style-value partial :fg) "crimson"))
    (should (eq (ecss-computed-style-value partial 'diff/width :absent) :absent))
    (should (equal (ecss-computed-style-value partial 'extra/custom) "kept"))
    (should (null (ecss-computed-style-property-fact partial 'diff/width)))
    (should (ecss-computed-style-property-fact partial 'diff/color))
    (should (equal (ecss-computed-style-values partial)
                   '(diff/color "crimson" extra/custom "kept")))
    (should (ecss-computed-style-present-p partial 'diff/color))
    (should-not (ecss-computed-style-present-p partial 'diff/width))
    ;; Inheriting from partial style inherits present slot and uses initial for absent.
    (should (equal (ecss-computed-style-value child-from-partial 'diff/color)
                   "crimson"))
    (should (equal (ecss-computed-style-value child-from-partial 'diff/font)
                   "mono"))
    (should (ecss-computed-style-present-p child-from-partial 'diff/color))
    (should-not (ecss-computed-style-present-p child-from-partial 'diff/font))
    ;; Inheriting from plain plist parent matches schema defaults.
    (should (equal (ecss-computed-style-value child-from-plist 'diff/color)
                   "olive"))
    (should (equal (ecss-computed-style-value child-from-plist 'diff/font)
                   "serif"))
    (should (ecss-computed-style-present-p child-from-plist 'diff/color))))

(provide 'ecss-cascade-diff-tests)
;;; ecss-cascade-diff-tests.el ends here
