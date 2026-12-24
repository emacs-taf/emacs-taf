;;; ebox-node-style.el --- Computed style cascade and length resolution -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Hash-consed `ebox-cs' computed style construction, ECSS cascade invocation,
;; on-demand provenance inspection, face interning, and CSS length/padding
;; resolution reading viewport dimensions from `ebox--ctx'.

;;; Code:

(require 'cl-lib)
(require 'ecss)
(require 'ebox-size)
(require 'ebox-style-schema)
(require 'ebox-style)
(require 'ebox-measure)
(require 'ebox-node)

;;;; Computed style caching and cascade

(defun ebox--viewport-units (value &optional units)
  "Return UNITS plus the viewport units, vw and vh, that VALUE refers to."
  (cond ((and (memq value '(vw vh)) (not (memq value units))) (cons value units))
        ((consp value) (ebox--viewport-units (cdr value)
                                             (ebox--viewport-units (car value) units)))
        ((vectorp value)
         (let ((i 0) (n (length value)))
           (while (< i n)
             (setq units (ebox--viewport-units (aref value i) units)
                   i (1+ i)))
           units))
        (t units)))

(defun ebox--cbh-relative-p (value)
  "Return non-nil when block-size VALUE depends on the containing height."
  (cond ((memq value '(% stretch)) t)
        ((consp value) (or (ebox--cbh-relative-p (car value))
                           (ebox--cbh-relative-p (cdr value))))))

(defsubst ebox--cv (cs id)
  "Return computed value ID from CS."
  (plist-get (ebox-cs-vals cs) id))

(defvar ebox--cs-cache (make-hash-table :test 'eq :weakness 'key)
  "Computed-style tables keyed by what children inherit from their parent.")

(defconst ebox--inherited-ids
  (cl-loop for property in ebox-style--property-definitions
           when (plist-get property :inherits)
           collect (plist-get property :id))
  "Computed value ids that ECSS copies from a parent style.")

(defvar ebox--ikey-table (make-hash-table :test 'equal :weakness 'value)
  "Shared inheritance keys, so equal inherited inputs compare with `eq'.")

(defun ebox--inheritance-key (vals bg deco hidden)
  "Return the shared key of everything a child inherits from VALS.
BG, DECO and HIDDEN are the derived paint state children inherit too."
  (let ((key (cons (list bg deco hidden (plist-get vals 'ebox--css-weight))
                   (mapcar (lambda (id) (plist-get vals id))
                           ebox--inherited-ids))))
    (or (gethash key ebox--ikey-table)
        (puthash key key ebox--ikey-table))))

(defvar ebox--root-cs-table (make-hash-table :test 'equal)
  "Computed styles of nodes without a parent style.")

(defvar ebox--next-sig-id 0
  "Monotonic integer tag assigned to interned selector signatures.")

(defvar ebox--own-sig-table (make-hash-table :test 'equal :weakness 'value)
  "Hash-consed per-node local selector signatures `(ID . FACTS)'.")

(defvar ebox--asig-table (make-hash-table :test 'equal :weakness 'value)
  "Hash-consed ancestor-chain selector signatures `(ID . (P-ASIG . OWN-SIG))'.")

(defun ebox--intern-own-sig (facts)
  "Return shared canonical `(ID . FACTS)' entry for selector FACTS."
  (or (gethash facts ebox--own-sig-table)
      (puthash facts (cons (cl-incf ebox--next-sig-id) facts)
               ebox--own-sig-table)))

(defun ebox--node-effective-own-sig (node)
  "Return hash-consed local selector signature of NODE, including derived states."
  (let ((base (or (ebox-node-own-sig node)
                  (setf (ebox-node-own-sig node)
                        (ebox--intern-own-sig
                         (list (ebox-node-tag node)
                               (ebox-node-id node)
                               (ebox-node-classes node)
                               (ebox-node-attributes node)
                               (ebox-node-states node))))))
        (derived (and ebox--derived-states-function
                      (funcall ebox--derived-states-function node))))
    (if derived
        (ebox--intern-own-sig
         (list (ebox-node-tag node)
               (ebox-node-id node)
               (ebox-node-classes node)
               (ebox-node-attributes node)
               (append (ebox-node-states node) derived)))
      base)))

(defun ebox--node-asig (node)
  "Return hash-consed ancestry selector signature from tree root through NODE."
  (when node
    (let* ((p-asig (ebox--node-asig (ebox-node-parent node)))
           (own (ebox--node-effective-own-sig node))
           (cached (ebox-node-asig node)))
      (if (and cached
               (eq (aref cached 0) own)
               (eq (aref cached 1) p-asig))
          (aref cached 2)
        (let* ((key (cons (and p-asig (car p-asig)) (car own)))
               (full (or (gethash key ebox--asig-table)
                         (puthash key
                                  (cons (cl-incf ebox--next-sig-id)
                                        (cons p-asig own))
                                  ebox--asig-table))))
          (if cached
              (progn
                (aset cached 0 own)
                (aset cached 1 p-asig)
                (aset cached 2 full))
            (setf (ebox-node-asig node) (vector own p-asig full)))
          full)))))

(defun ebox--ancestor-depth (node ancestor)
  "Return number of parent hops from NODE up to ANCESTOR, or nil."
  (let ((cur node) (d 0))
    (while (and cur (not (eq cur ancestor)))
      (setq cur (ebox-node-parent cur)
            d (1+ d)))
    (and cur d)))

(defun ebox--env-has-descendant-rules-p (env)
  "Return non-nil when ENV contains any non-local style scope."
  (let ((found nil))
    (while (and env (not found))
      (unless (eq (ebox-style--scope-locality (caar env)) 'local)
        (setq found t))
      (setq env (cdr env)))
    found))

(defun ebox--node-env (node)
  "Return NODE's active scope environment: a list of (SCOPE ROOT ALL)."
  (let ((env (let ((parent (ebox-node-parent node)))
               (and parent (ebox--node-env parent)))))
    (dolist (scope (ebox-node-roots node))
      (push (list scope node nil) env))
    (when (ebox-node-ecss node)
      (push (list (ebox-node-ecss node) node t) env))
    (when (ebox-node-defaults node)
      (push (list (ebox-node-defaults node) node 'self) env))
    env))

(defun ebox--env-equal (a b)
  "Return non-nil when scope environments A and B hold the same entries."
  (while (and a b (let ((x (car a)) (y (car b)))
                    (and (eq (car x) (car y)) (eq (nth 1 x) (nth 1 y))
                         (eq (nth 2 x) (nth 2 y)))))
    (setq a (cdr a) b (cdr b)))
  (and (null a) (null b)))

(defun ebox--applicable-scopes (node env)
  "Return the (SCOPE ROOT) entries of ENV applying to NODE."
  (let (result (members (ebox-node-scopes node)))
    (dolist (entry env)
      (let ((scope (car entry)) (mode (nth 2 entry)))
        (when (pcase mode
                ('self (eq (nth 1 entry) node))
                ('t t)
                (_ (memq (ebox-style-scope-identity scope) members)))
          (push entry result))))
    (nreverse result)))

(defun ebox--style-key (node scopes)
  "Return the style cache key of NODE with applicable SCOPES, or nil."
  (if (null scopes)
      (list (ebox-node-tag node) (ebox-node-decls node))
    (let ((rest scopes)
          (ok t)
          (need-ancestor nil))
      (while (and rest ok)
        (pcase (ebox-style--scope-locality (caar rest))
          ('local nil)
          ('ancestor (setq need-ancestor t))
          (_ (setq ok nil)))
        (setq rest (cdr rest)))
      (when ok
        (if (not need-ancestor)
            (list (ebox-node-tag node) (ebox-node-decls node)
                  (mapcar (lambda (entry)
                            (cons (ebox-style-scope-stylesheet (car entry))
                                  (eq (nth 1 entry) node)))
                          scopes)
                  (ebox--node-effective-own-sig node))
          (list (ebox-node-tag node) (ebox-node-decls node)
                (ebox--node-asig (ebox-node-parent node))
                (mapcar (lambda (entry)
                          (cons (ebox-style-scope-stylesheet (car entry))
                                (ebox--ancestor-depth node (nth 1 entry))))
                        scopes)
                (ebox--node-effective-own-sig node)))))))

(defconst ebox--edge-pairs
  '((ebox/padding-top    ebox/padding-top    ebox/padding-block-start)
    (ebox/padding-right  ebox/padding-right  ebox/padding-inline-end)
    (ebox/padding-bottom ebox/padding-bottom ebox/padding-block-end)
    (ebox/padding-left   ebox/padding-left   ebox/padding-inline-start)
    (ebox/margin-top     ebox/margin-top     ebox/margin-block-start)
    (ebox/margin-right   ebox/margin-right   ebox/margin-inline-end)
    (ebox/margin-bottom  ebox/margin-bottom  ebox/margin-block-end)
    (ebox/margin-left    ebox/margin-left    ebox/margin-inline-start))
  "Physical/logical edge pairs arbitrated by ECSS cascade precedence.")

(defun ebox--compute-values (node parent-cs scopes)
  "Run the ECSS cascade for NODE with PARENT-CS and SCOPES.
Return `(VALS . RAW)' where RAW is the unmodified `ecss-computed-style' or nil
when post-cascade logical-edge arbitration altered VALS."
  (let* ((computed
          (ecss-compute-style
           ebox-style-schemas node
           :declarations (ebox-node-decls node)
           :parent-style (and parent-cs
                              (or (ebox-cs-raw parent-cs)
                                  (ebox-cs-vals parent-cs)))
           :adapter ebox--ecss-adapter
           :scopes (mapcar (lambda (entry)
                             (ebox-style--mounted-ecss-scope
                              (car entry) (nth 1 entry)))
                           scopes)))
         (vals (ecss-computed-style-values computed))
         (overridden nil))
    (dolist (pair ebox--edge-pairs)
      (let* ((phys (car pair))
             (candidates (cdr pair))
             (log (cadr candidates)))
        (when (and (ecss-computed-style-specified-p computed log)
                   (or (not (ecss-computed-style-specified-p computed phys))
                       (eq (ecss-computed-style-precedence-winner
                            computed candidates)
                           log)))
          (setq vals (plist-put vals phys (plist-get vals log))
                overridden t))))
    (cons vals (and (not overridden) computed))))

(defconst ebox--hover-properties
  '(:color :background-color :font-weight :font-style :text-decoration-line
    :text-decoration-style :text-decoration-color
    :opacity :box-shadow :transform :background-gradient :border-color)
  "Paint properties accepted by :hover-style.")

(defun ebox--hover-declarations (value)
  "Return :hover-style VALUE as canonical Ebox paint declarations.
VALUE is an even plist of `ebox--hover-properties'; an odd plist or an
unsupported property signals `ebox-error'."
  (unless (and (proper-list-p value) (zerop (% (length value) 2)))
    (signal 'ebox-error (list "Ebox :hover-style must be an even plist" value)))
  (cl-loop for (key _value) on value by #'cddr
           unless (memq key ebox--hover-properties)
           do (signal 'ebox-error (list "Ebox :hover-style does not support" key)))
  (ebox-style-compile-declarations value))

(defun ebox--hover-values (node vals)
  "Return VALS with NODE's :hover-style declarations overriding its paint."
  (cl-loop for (id value) on (ebox--hover-declarations
                              (plist-get (ebox-node-inter node) :hover-style))
           by #'cddr
           do (setq vals (plist-put vals id value)))
  vals)

(defun ebox--node-uses-explicit-inherit-p (node scopes)
  "Return non-nil when NODE's declarations or SCOPES use explicit `inherit'."
  (or (ebox-style--decls-explicit-inherit-p (ebox-node-decls node))
      (let ((found nil))
        (while (and scopes (not found))
          (when (ebox-style--scope-explicit-inherit-p (caar scopes))
            (setq found t))
          (setq scopes (cdr scopes)))
        found)))

(defun ebox--node-style (node parent-cs)
  "Return the shared computed style of NODE under PARENT-CS.
A node painting transient pointer hover bypasses the shared style cache and
merges its :hover-style declarations into the computed paint."
  (let* ((env (let ((env (ebox--node-env node)) (old (ebox-node-env node)))
                (if (ebox--env-equal env old) old env)))
         (_ (setf (ebox-node-env node) env))
         (_ (when (ebox--env-has-descendant-rules-p env)
              (ebox--node-asig node)))
         (scopes (and env (ebox--applicable-scopes node env)))
         (hover (ebox-node-hover node))
         (key (ebox--style-key node scopes))
         (uses-inherit (ebox--node-uses-explicit-inherit-p node scopes))
         (pkey (and parent-cs
                    (if uses-inherit parent-cs
                      (ebox-cs-ikey parent-cs))))
         (table (if pkey
                    (or (gethash pkey ebox--cs-cache)
                        (puthash pkey (make-hash-table :test 'equal)
                                 ebox--cs-cache))
                  ebox--root-cs-table))
         (mount (ebox--ctx-mount)))
    (when (and uses-inherit mount ebox--mark-explicit-inherit-fn)
      (funcall ebox--mark-explicit-inherit-fn mount))
    (or (and (not hover) key (gethash key table))
        (pcase-let* ((`(,vals . ,raw) (ebox--compute-values node parent-cs scopes))
                     (vals (if hover (ebox--hover-values node vals) vals))
                     (cs (ebox--make-cs vals parent-cs (and (not hover) raw))))
          (when (and key (not hover))
            (when (> (hash-table-count table) 2048) (clrhash table))
            (puthash key cs table))
          cs))))

;;;; Style inspection

(defun ebox--inspect-rule-matches-p (node root selector decls origin)
  "Return non-nil when SELECTOR with DECLS at ORIGIN matches NODE under ROOT."
  (let ((sheet (ecss-stylesheet-create)))
    (ecss-stylesheet-declare-layers sheet nil origin)
    (ecss-stylesheet-add-rule sheet ebox-style-schemas selector decls :origin origin)
    (let ((probe (ecss-compute-style
                  ebox-style-schemas node
                  :adapter ebox--ecss-adapter
                  :scopes (list (ecss-scope-create root sheet :subjects t)))))
      (or (ecss-computed-style-specified-properties probe)
          (ecss-computed-style-custom-properties probe)))))

(defun ebox--inspect-declarations-list (compiled-decls prov-plist inline-p origin norm-sel)
  "Return declaration inspection plists for COMPILED-DECLS against PROV-PLIST."
  (let (out)
    (cl-loop for (id val) on compiled-decls by #'cddr do
             (let* ((key (ebox-style--public-property-name id))
                    (prov (plist-get prov-plist id))
                    (winner
                     (and prov
                          (eq (plist-get prov :source) 'declaration)
                          (if inline-p
                              (plist-get prov :inline)
                            (and (not (plist-get prov :inline))
                                 (eq (plist-get prov :origin) origin)
                                 (equal (plist-get prov :selector) norm-sel))))))
               (push (list :property key
                           :value (copy-tree val)
                           :winner (and winner t))
                     out)))
    (nreverse out)))

(defun ebox--inspect-matched-rules (node scopes raw-prov)
  "Collect matched rule plists for NODE across inline decls and SCOPES."
  (let (matched)
    (when-let* ((decls (ebox-node-decls node)))
      (push (list :origin 'inline :inline t :selector nil :specificity nil
                  :layer nil :scope-root nil
                  :declarations (ebox--inspect-declarations-list
                                 decls raw-prov t 'author :inline))
            matched))
    (dolist (entry scopes)
      (let* ((scope (car entry))
             (root (nth 1 entry))
             (origin (or (ebox-style-scope-origin scope) 'author)))
        (dolist (rule (ebox-style-scope-rules scope))
          (let* ((sel-str (car rule))
                 (parsed (ecss-selector-parse sel-str))
                 (norm (ecss-selector-normalize parsed))
                 (compiled (ebox-style-compile-declarations (cdr rule) t)))
            (when (and compiled
                       (ebox--inspect-rule-matches-p node root parsed compiled origin))
              (push (list :origin origin :inline nil
                          :selector (copy-sequence sel-str)
                          :specificity (ecss-selector-specificity parsed)
                          :layer nil :scope-root root
                          :declarations (ebox--inspect-declarations-list
                                         compiled raw-prov nil origin norm))
                    matched))))))
    (nreverse matched)))

(defun ebox-node-inspect-style (node)
  "Return on-demand style cascade and provenance details for styled NODE, or nil.
Computes ECSS provenance only for NODE without mutating caches or buffers.
Return nil when NODE has not been styled yet.  Otherwise return a detached
plist containing `:values', `:specified', `:custom-properties', `:provenance',
`:matched-rules', `:states' and `:diagnostics'."
  (unless (ebox-node-p node)
    (signal 'wrong-type-argument (list 'ebox-node-p node)))
  (when (ebox-node-cs node)
    (let* ((mount (ebox-node-mount (ebox-node-root node)))
           (ebox--ctx (or ebox--ctx
                          (and mount (ebox--layout-ctx-make :current-mount mount))))
           (parent (ebox-node-parent node))
           (parent-cs (and parent (ebox-node-cs parent)))
           (env (ebox--node-env node))
           (scopes (and env (ebox--applicable-scopes node env)))
           (ecss-scopes
            (mapcar (lambda (entry)
                      (ebox-style--mounted-ecss-scope
                       (car entry) (nth 1 entry)))
                    scopes))
           (style (ecss-compute-style
                   ebox-style-schemas node
                   :declarations (ebox-node-decls node)
                   :parent-style (and parent-cs
                                      (or (ebox-cs-raw parent-cs)
                                          (ebox-cs-vals parent-cs)))
                   :adapter ebox--ecss-adapter
                   :provenance t
                   :scopes ecss-scopes))
           (raw-prov (ecss-computed-style-provenance style))
           (spec-ids (ecss-computed-style-specified-properties style))
           (pub-prov nil))
      (cl-loop for (id fact) on raw-prov by #'cddr do
               (unless (eq (plist-get fact :source) 'initial)
                 (push (cons (ebox-style--public-property-name id)
                             (copy-tree fact))
                       pub-prov)))
      (list :values (ebox-style--public-computed-values style)
            :specified (mapcar #'ebox-style--public-property-name spec-ids)
            :custom-properties (ecss-computed-style-custom-properties style)
            :provenance (nreverse pub-prov)
            :matched-rules (ebox--inspect-matched-rules node scopes raw-prov)
            :states (copy-sequence (ebox--node-all-states node))
            :diagnostics (ecss-computed-style-diagnostics style)))))

;;;; Faces and lengths

(defcustom ebox-viewport-width nil
  "Viewport width in pixels for rendering outside a mount, or nil."
  :type '(choice (const :tag "Auto" nil) integer)
  :group 'ebox)

(defcustom ebox-viewport-height nil
  "Viewport height in lines for rendering outside a mount, or nil."
  :type '(choice (const :tag "Auto" nil) integer)
  :group 'ebox)

(defun ebox--default-viewport-width ()
  "Return the fallback viewport width in pixels."
  (or ebox-viewport-width
      (if noninteractive 80
        (window-body-width nil t))))

(defun ebox--default-viewport-height ()
  "Return the fallback viewport height in lines, or nil when indefinite.
Batch sessions have no display, so viewport-height units stay indefinite
unless `ebox-viewport-height' supplies one."
  (or ebox-viewport-height
      (unless noninteractive (window-body-height))))

(defun ebox--css-weight (weight parent)
  "Resolve CSS WEIGHT against PARENT numeric weight."
  (pcase weight
    ((or 'nil 'normal) 400)
    ('bold 700)
    ('bolder (cond ((<= parent 300) 400) ((<= parent 500) 700) (t 900)))
    ('lighter (cond ((<= parent 500) 100) ((<= parent 700) 400) (t 700)))
    ((pred numberp) weight)
    (_ 400)))

(defun ebox--emacs-weight (css)
  "Map numeric CSS weight to an Emacs face weight."
  (cond ((<= css 100) 'ultra-light) ((<= css 200) 'extra-light)
        ((<= css 300) 'light) ((<= css 500) 'normal) ((<= css 600) 'semi-bold)
        ((<= css 700) 'bold) ((<= css 800) 'extra-bold) (t 'ultra-bold)))

(defconst ebox--face-intern-limit 4096
  "Maximum interned face specs retained before clearing.")

(defvar ebox--face-intern (make-hash-table :test 'equal)
  "Interned face values shared by computed styles.")

(defun ebox--intern-face (face)
  "Return a shared object `equal' to FACE."
  (if (null face) nil
    (or (gethash face ebox--face-intern)
        (progn
          (when (>= (hash-table-count ebox--face-intern) ebox--face-intern-limit)
            (clrhash ebox--face-intern))
          (puthash face face ebox--face-intern)))))

(defun ebox--font-group (vals parent)
  "Return (FACE-PLIST . CSS-WEIGHT) for font VALS under PARENT style.
`ebox/font-size' is a ratio of the body size, so `ebox--font-height' turns
it into the 1/10 pt height Emacs paints with."
  (let* ((family (plist-get vals 'ebox/font-family))
         (size (plist-get vals 'ebox/font-size))
         (weight (plist-get vals 'ebox/font-weight))
         (slant (plist-get vals 'ebox/font-style))
         (pweight (if parent (or (ebox--cv parent 'ebox--css-weight) 400) 400))
         (css (ebox--css-weight weight pweight))
         face)
    (when family
      (setq face (plist-put face :family (if (symbolp family) (symbol-name family) family))))
    (when size (setq face (plist-put face :height (ebox--font-height size))))
    (unless (memq weight '(nil normal))
      (setq face (plist-put face :weight (ebox--emacs-weight css))))
    (unless (memq slant '(nil normal))
      (setq face (plist-put face :slant slant)))
    (cons face css)))

(defun ebox--deco-group (vals color)
  "Return the decoration face plist of VALS with current COLOR."
  (let ((line (plist-get vals 'ebox/text-decoration-line)))
    (unless (memq line '(nil none))
      (let* ((lines (if (listp line) line (list line)))
             (dcolor (plist-get vals 'ebox/text-decoration-color))
             (dcolor (if (memq dcolor '(nil currentColor)) color dcolor))
             (style (plist-get vals 'ebox/text-decoration-style))
             (spec (if (or dcolor (not (memq style '(nil solid))))
                       (append (and dcolor (list :color dcolor))
                               (and (eq style 'wavy) (list :style 'wave)))
                     t))
             face)
        (when (memq 'underline lines) (setq face (plist-put face :underline spec)))
        (when (memq 'overline lines)
          (setq face (plist-put face :overline (if (eq spec t) t (or dcolor t)))))
        (when (memq 'line-through lines)
          (setq face (plist-put face :strike-through (if (eq spec t) t (or dcolor t)))))
        face))))

(defun ebox--face-from-groups (groups)
  "Combine non-nil face GROUPS into one face value."
  (let ((groups (delq nil groups)))
    (ebox--intern-face (if (cdr groups) groups (car groups)))))

(defconst ebox--layout-ids
  (cons 'ebox--css-weight
        (delq nil (mapcar (lambda (def)
                            (and (not (eq (plist-get def :signature) 'paint))
                                 (not (plist-get def :shorthand))
                                 (plist-get def :id)))
                          ebox-style--property-definitions)))
  "Computed value ids that can change geometry.")

(defconst ebox--layout-key-len (length ebox--layout-ids)
  "Number of slots in a layout key vector.")

(defconst ebox--layout-id-index
  (let ((table (make-hash-table :test 'eq :size ebox--layout-key-len))
        (i 0))
    (dolist (id ebox--layout-ids table)
      (puthash id i table)
      (setq i (1+ i))))
  "Map from layout-relevant computed value id to its layout-key slot index.")

(defconst ebox--weight-key-positions
  (let ((i 0) positions)
    (dolist (id ebox--layout-ids (nreverse positions))
      (when (memq id '(ebox--css-weight ebox/font-weight)) (push i positions))
      (setq i (1+ i))))
  "Positions of the font weight values in a layout key.")

(defvar ebox--weight-change-cache (make-hash-table :test 'eq :weakness 'key)
  "Map of computed style to ((STYLE EPOCH . SAME) ...) weight comparisons.")

(defun ebox--weight-only-change-p (old new)
  "Return non-nil when computed styles OLD and NEW keep their geometry.
Their layout keys may differ only in font weight, and the two fonts must
measure text alike."
  (let* ((known (gethash old ebox--weight-change-cache))
         (entry (assq new known)))
    (if (and entry (eq (cadr entry) ebox--width-epoch))
        (cddr entry)
      (let ((a (cdr (ebox-cs-lkey old)))
            (b (cdr (ebox-cs-lkey new)))
            (i 0) (same t))
        (while (and same (< i ebox--layout-key-len))
          (unless (or (equal (aref a i) (aref b i))
                      (memq i ebox--weight-key-positions))
            (setq same nil))
          (setq i (1+ i)))
        (setq same (and same (ebox--same-widths-p (ebox-cs-fontface old)
                                                  (ebox-cs-fontface new))))
        (puthash old (cons (cons new (cons ebox--width-epoch same))
                           (if entry (delq entry known) known))
                 ebox--weight-change-cache)
        same))))

(defvar ebox--lkey-table (make-hash-table :test 'equal :weakness 'value)
  "Shared layout keys, so equal geometry inputs compare with `eq'.")

(defun ebox--layout-key (vals)
  "Return the shared layout key `(HASH . VECTOR)' of VALS' geometry values.
Prefixing the full-vector hash lets standard C `equal' hashing inspect
every slot without hitting `sxhash-equal''s sequence length cutoff."
  (let ((vec (make-vector ebox--layout-key-len nil))
        (tail vals))
    (while tail
      (when-let* ((idx (gethash (car tail) ebox--layout-id-index)))
        (aset vec idx (cadr tail)))
      (setq tail (cddr tail)))
    (let ((h 0) (i 0))
      (while (< i ebox--layout-key-len)
        (setq h (logand most-positive-fixnum
                        (+ (* h 1000003) (sxhash-equal (aref vec i)))))
        (setq i (1+ i)))
      (let ((key (cons h vec)))
        (or (gethash key ebox--lkey-table)
            (puthash key key ebox--lkey-table))))))

(defconst ebox--hot-ids
  '(ebox/flex-direction ebox/flex-wrap ebox/align-items ebox/align-self
    ebox/flex-basis ebox/flex-grow ebox/flex-shrink ebox/order
    ebox/justify-content ebox/align-content ebox/column-gap ebox/row-gap)
  "Computed value ids that layout reads per node, stored first in `vals'.")

(defun ebox--hot-first (vals)
  "Return VALS with `ebox--hot-ids' first, so layout lookups stay short."
  (let (head)
    (dolist (id ebox--hot-ids)
      (let ((cell (plist-member vals id)))
        (when cell (setq head (cons (cadr cell) (cons id head))))))
    (let ((rest nil) (tail vals))
      (while tail
        (unless (memq (car tail) ebox--hot-ids)
          (setq rest (cons (cadr tail) (cons (car tail) rest))))
        (setq tail (cddr tail)))
      (nconc (nreverse head) (nreverse rest)))))

(defun ebox--text-size-emphasis (vals parent)
  "Return VALS, made bold when a text display raises the font size.
A terminal has one face size, so a larger size cannot render.  The node that
raises the size takes bold weight instead, and children inherit it through
the normal font-weight cascade.  Graphical frames return VALS unchanged."
  (let ((size (plist-get vals 'ebox/font-size))
        (base (and parent (or (ebox--cv parent 'ebox/font-size) 1)))
        (weight (plist-get vals 'ebox/font-weight)))
    (if (and (ebox--text-display-p)
             (numberp size) (numberp base) (> size (* base 1.15))
             (memq weight '(nil normal)))
        (plist-put (copy-sequence vals) 'ebox/font-weight 'bold)
      vals)))

(defun ebox--cs-populate-edges (cs vals color)
  "Fill padding, margin, border, and shaped fields on CS from VALS and COLOR."
  (cl-flet ((border-px (side)
              (let ((style (plist-get vals (intern (format "ebox/border-%s-style" side))))
                    (width (plist-get vals (intern (format "ebox/border-%s-width" side)))))
                (if (or (memq style '(nil none hidden)) (null width))
                    0
                  (max 0 (or (ebox--px width cs nil) 1)))))
            (border (side px)
              (and (> px 0)
                   (or (plist-get vals (intern (format "ebox/border-%s-color" side)))
                       color 'default))))
    (setf (ebox-cs-pt cs) (plist-get vals 'ebox/padding-top)
          (ebox-cs-pr cs) (plist-get vals 'ebox/padding-right)
          (ebox-cs-pb cs) (plist-get vals 'ebox/padding-bottom)
          (ebox-cs-pl cs) (plist-get vals 'ebox/padding-left)
          (ebox-cs-mt cs) (plist-get vals 'ebox/margin-top)
          (ebox-cs-mr cs) (plist-get vals 'ebox/margin-right)
          (ebox-cs-mb cs) (plist-get vals 'ebox/margin-bottom)
          (ebox-cs-ml cs) (plist-get vals 'ebox/margin-left)
          (ebox-cs-bl cs) (border-px "left")
          (ebox-cs-br cs) (border-px "right"))
    (dolist (side '("top" "bottom"))
      (when (> (border-px side) 1)
        (signal 'ebox-error
                (list "Ebox top and bottom borders support only 1px width" side
                      (plist-get vals (intern (format "ebox/border-%s-width" side)))))))
    (setf (ebox-cs-btc cs) (border "top" (border-px "top"))
          (ebox-cs-bbc cs) (border "bottom" (border-px "bottom"))
          (ebox-cs-blc cs) (border "left" (ebox-cs-bl cs))
          (ebox-cs-brc cs) (border "right" (ebox-cs-br cs))
          (ebox-cs-btop cs) (and (ebox-cs-btc cs) t)
          (ebox-cs-bbot cs) (and (ebox-cs-bbc cs) t))
    (when (or (ebox-cs-padface cs)
              (ebox-cs-btop cs) (ebox-cs-bbot cs)
              (ebox-cs-blc cs) (ebox-cs-brc cs))
      (let ((rad (plist-get vals 'ebox/border-radius))
            (pt (ebox-cs-pt cs))
            (pb (ebox-cs-pb cs)))
        (setf (ebox-cs-shaped cs)
              (and (or (and rad (not (equal rad '(px 0))) (not (eql rad 0)))
                       (not (or (null pt) (integerp pt)
                                (and (eq (car-safe pt) 'px) (eql (cadr pt) 0))
                                (and (eq (car-safe pt) 'lh) (integerp (cadr pt)))))
                       (not (or (null pb) (integerp pb)
                                (and (eq (car-safe pb) 'px) (eql (cadr pb) 0))
                                (and (eq (car-safe pb) 'lh) (integerp (cadr pb))))))
                   t))))))

(defun ebox--make-cs (vals parent &optional raw)
  "Build a computed style from ECSS VALS under PARENT and optional RAW style."
  (let* ((pre-vals vals)
         (vals (ebox--text-size-emphasis vals parent))
         (raw (and (eq vals pre-vals) raw))
         (font (ebox--font-group vals parent))
         (vals (ebox--hot-first (plist-put vals 'ebox--css-weight (cdr font))))
         (color (plist-get vals 'ebox/color))
         (color (if (eq color 'currentColor) nil color))
         (own-bg (plist-get vals 'ebox/background-color))
         (bg (or own-bg (and parent (ebox-cs-bg parent))))
         (deco (or (ebox--deco-group vals color) (and parent (ebox-cs-deco parent))))
         (hidden (or (eq (plist-get vals 'ebox/visibility) 'hidden)
                     (and parent (ebox-cs-hidden parent))))
         (fontface (ebox--intern-face (car font)))
         (lkey (ebox--layout-key vals))
         (cs (ebox-cs--make
              :vals vals :raw raw :hidden hidden :bg bg :deco deco
              :ikey (ebox--inheritance-key vals bg deco hidden)
              :fontface fontface
              :face (ebox--face-from-groups
                     (list (car font) deco (and color (list :foreground color))
                           (and bg (list :background bg))))
              :padface (and bg (ebox--intern-face (list :background bg)))
              :width (plist-get vals 'ebox/width)
              :min-width (plist-get vals 'ebox/min-width)
              :max-width (plist-get vals 'ebox/max-width)
              :height (plist-get vals 'ebox/height)
              :min-height (plist-get vals 'ebox/min-height)
              :max-height (plist-get vals 'ebox/max-height)
              :box-sizing (plist-get vals 'ebox/box-sizing)
              :position (plist-get vals 'ebox/position)
              :outer (plist-get vals 'ebox/outer)
              :overflow (plist-get vals 'ebox/overflow)
              :wrap (plist-get vals 'ebox/wrap-mode)
              :align (plist-get vals 'ebox/text-align)
              :gap (plist-get vals 'ebox/item-gap)
              :cross (plist-get vals 'ebox/cross-align)
              :z (or (plist-get vals 'ebox/z-index) 0)
              :abs (eq (plist-get vals 'ebox/position) 'absolute)
              :lkey lkey
              :vunits (ebox--viewport-units lkey)
              :vcbh (cl-some #'ebox--cbh-relative-p
                             (list (plist-get vals 'ebox/height)
                                   (plist-get vals 'ebox/min-height)
                                   (plist-get vals 'ebox/max-height))))))
    (ebox--cs-populate-edges cs vals color)
    cs))

(defun ebox--ch (cs)
  "Return the pixel width of one ch in CS's measuring context.
Computed styles are shared between buffers; only the contextual glyph cache
may retain this value."
  (ebox--char-width ?0 (ebox-cs-fontface cs)))

(defun ebox--line-px ()
  "Return the effective pixel height of one layout line."
  (plist-get (or (ebox--ctx-active-metrics)
                 (ebox--display-metrics (ebox--ctx-measure-buffer)))
             :line-height))

(defun ebox--px (value cs base)
  "Resolve inline-axis VALUE in pixels for CS against percent BASE.
Return nil for keywords and unresolvable percentages."
  (cond
   ((null value) nil)
   ((symbolp value) nil)
   ((numberp value) (floor value))
   ((and (eq (car value) 'px) (numberp (cadr value))) (floor (cadr value)))
   ((and (eq (car value) 'ch) (null (cddr value)) (ebox-size--finite-number-p (cadr value)))
    (floor (+ (* (cadr value) (ebox--ch cs)) 1e-9)))
   ((and (eq (car value) '%) (null (cddr value)) (ebox-size--finite-number-p (cadr value))
         (or (null base) (and (integerp base) (>= base 0))))
    (and base (floor (+ (/ (* (cadr value) base) 100.0) 1e-9))))
   (t
    (let* ((vw (ebox--ctx-vw))
           (vh (ebox--ctx-vh))
           (px (ebox-size-resolve
                value (list :percent-base base :viewport-width vw
                            :viewport-height (and vh (* vh (ebox--line-px)))
                            :ch (ebox--ch cs) :lh (ebox--line-px)))))
      (and px (floor (+ px 1e-9)))))))

(defun ebox--lines (value _cs base)
  "Resolve block-axis VALUE to lines against percent BASE lines."
  (cond
   ((null value) nil)
   ((symbolp value) nil)
   ((numberp value) (floor value))
   ((and (eq (car value) 'lh) (numberp (cadr value))) (floor (+ (cadr value) 1e-9)))
   (t
    (let ((lines (ebox-size-resolve
                  value (list :percent-base base :viewport-height (ebox--ctx-vh)
                              :viewport-width (ebox--ctx-vw) :lh 1 :ch 1))))
      (and lines (floor (+ lines 1e-9)))))))

(defconst ebox--tty-line-px 16
  "Nominal pixel height of one text cell for `(px N)' block padding on TTY.")

(defun ebox--pad-line-px ()
  "Return the effective pixel height of one line for block-padding resolution.
On graphical frames this is `ebox--line-px'; on non-graphical/TTY frames where
cell height is 1, returns `ebox--tty-line-px' so `(px 8)' maps to one line
rather than eight."
  (let ((lh (ebox--line-px)))
    (if (and (integerp lh) (> lh 1)) lh ebox--tty-line-px)))

(defun ebox--pad-px (value)
  "Resolve block padding VALUE to exact pixels against the active line height.
`(px N)' is the underlying pixel primitive; `(lh F)', `(vh N)', `(% N)' and
size expressions all resolve into pixels through the same path."
  (let ((lh (ebox--pad-line-px)))
    (cond
     ((null value) nil)
     ((symbolp value) nil)
     ((numberp value) (* value lh))
     ((and (eq (car value) 'px) (null (cddr value)) (numberp (cadr value)))
      (cadr value))
     ((and (eq (car value) 'lh) (null (cddr value)) (numberp (cadr value)))
      (* (cadr value) lh))
     (t
      (let ((vh (ebox--ctx-vh)))
        (ebox-size-resolve
         value (list :viewport-height (and vh (* vh lh))
                     :viewport-width (ebox--ctx-vw)
                     :lh lh :ch 1)))))))

(defun ebox--pad-lines (value)
  "Return the whole lines block padding VALUE takes, rounding fractions up."
  (let ((px (ebox--pad-px value))
        (lh (ebox--pad-line-px)))
    (when (numberp px)
      (if (<= px 1e-9)
          0
        (max 0 (ceiling (/ (- (float px) 1e-9) lh)))))))

(defun ebox--pad-inset (value lines)
  "Return the pixels of LINES padding lines that VALUE leaves unpainted."
  (let ((px (ebox--pad-px value))
        (lh (ebox--line-px)))
    (if (and (numberp px) (> lines 0) (integerp lh) (> lh 1))
        (let ((want (max 0 (round px)))
              (total (* lines lh)))
          (if (< want total) (- total want) 0))
      0)))

;;;; Author DSL builder

(defun ebox--dsl-unquote (value)
  "Unquote one static DSL property VALUE."
  (if (and (eq (car-safe value) 'quote) (consp (cdr value)) (null (cddr value)))
      (cadr value)
    value))

(defun ebox--dsl-split (items)
  "Split DSL ITEMS into (PROPS . CHILDREN)."
  (let (props children)
    (while items
      (let ((item (pop items)))
        (if (or (keywordp item) (ebox-style--custom-property-p item))
            (progn
              (unless items (signal 'ebox-error (list "Missing value for" item)))
              (push item props)
              (push (ebox--dsl-unquote (pop items)) props))
          (push item children))))
    (cons (nreverse props) (nreverse children))))

(defun ebox-build (form)
  "Build a detached node tree from author FORM.
FORM is a string or (TAG PROPERTY VALUE ... CHILD ...) with TAG among text,
box, row, column, flex and grid."
  (cond
   ((stringp form) (ebox-text-create form))
   ((ebox-node-p form) form)
   ((and (consp form) (symbolp (car form)))
    (let* ((tag (car form))
           (split (ebox--dsl-split (cdr form))))
      (pcase tag
        ('text
         (unless (and (= (length (cdr split)) 1) (stringp (cadr split)))
           (signal 'ebox-error (list "Ebox text requires exactly one string payload")))
         (when (or (plist-member (car split) :ecss) (plist-member (car split) :ecss-file))
           (signal 'ebox-error (list "Ebox :ecss requires a Box form")))
         (ebox-text-create (cadr split) (car split)))
        ((or 'box 'row 'column 'flex 'grid)
         (ebox-node-create tag (car split) (mapcar #'ebox-build (cdr split))))
        (_ (signal 'ebox-error (list "Unknown Ebox author tag" tag))))))
   (t (signal 'ebox-error (list "Invalid Ebox form" form)))))

(provide 'ebox-node-style)

;;; ebox-node-style.el ends here
