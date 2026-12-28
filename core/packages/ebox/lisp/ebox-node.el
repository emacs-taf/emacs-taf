;;; ebox-node.el --- Retained Ebox nodes, sequences, and DOM mutations -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Retained Ebox node tree, chunked child sequences, author DSL construction,
;; O(1) ECSS subject adapter, dirty-bit invalidation, batching, and public
;; DOM mutation operations.  Computed style cascade and length resolution live
;; in `ebox-node-style.el'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ecss)
(require 'ebox-size)
(require 'ebox-style-schema)
(require 'ebox-style)
(require 'ebox-style-scope)
(require 'ebox-measure)

(defconst ebox--box-tags '(box row column flex grid)
  "Tags that own child nodes.")

(defconst ebox-interaction-properties
  '(:help-echo :pointer :hover-style :hover-content :hover :keymap :tab-index :disabled
    :drag-lock-modifier :hover-group :swipe :scroll :focus-group :focus-scope)
  "Node capabilities accepted outside the Ebox style schema.")

(defconst ebox--meta-properties
  '(:key :class :id :attributes :states :ecss :ecss-file :ecss-scopes
    :ecss-scope-roots :defaults :data :image :source)
  "Node facts that are neither style nor interaction properties.")

;;;; Structs and chunked sequences

(defvar cl--optimize-safety)

(defmacro ebox--defstruct (&rest args)
  "Define an internal `cl-defstruct' record from ARGS.
Compiled accessors skip the record type check: callers only pass records
of the type, and public entry points validate their arguments."
  (let ((cl--optimize-safety 0))
    (macroexpand-1 `(cl-defstruct ,@args))))

(ebox--defstruct (ebox-run (:constructor ebox-run--make) (:copier nil))
  "Chunk of a sequence.
VEC holds the chunk's N elements, START is the sequence index of its first
element and DY is a line offset stacked items in the chunk add to their
stored y."
  vec (n 0) (start 0) (dy 0))

(ebox--defstruct (ebox-seq (:constructor ebox-seq--make) (:copier nil))
  "Sequence of NR runs holding N elements."
  (runs (make-vector 2 nil)) (nr 0) (n 0) (cr 0) (ci 0))

(defconst ebox--run-max 64
  "Maximum number of elements in one run.")

(defconst ebox--run-fill 32
  "Number of elements per run when a sequence is built.")

(defmacro ebox--seq-do (spec &rest body)
  "Bind (VAR SEQ) to each element of SEQ, which may be nil, and run BODY."
  (declare (indent 1))
  (let ((seq (make-symbol "seq")) (runs (make-symbol "runs")) (r (make-symbol "r"))
        (vec (make-symbol "vec")) (i (make-symbol "i")) (run (make-symbol "run")))
    `(let ((,seq ,(cadr spec)))
       (when ,seq
         (let ((,runs (ebox-seq-runs ,seq)))
           (dotimes (,r (ebox-seq-nr ,seq))
             (let* ((,run (aref ,runs ,r)) (,vec (ebox-run-vec ,run)))
               (dotimes (,i (ebox-run-n ,run))
                 (let ((,(car spec) (aref ,vec ,i)))
                   ,@body)))))))))

(defun ebox--seq-build (elements ref)
  "Return a sequence of the list ELEMENTS.
REF is called with each element, its run, its position in the run and nil."
  (let* ((n (length elements))
         (nr (/ (+ n ebox--run-fill -1) ebox--run-fill))
         (runs (make-vector (max 2 nr) nil))
         (start 0))
    (dotimes (r nr)
      (let* ((count (min ebox--run-fill (- n start)))
             (vec (make-vector (if (< r (1- nr)) ebox--run-max (max 2 count)) nil))
             (run (ebox-run--make :vec vec :n count :start start)))
        (dotimes (i count)
          (let ((element (pop elements)))
            (aset vec i element)
            (funcall ref element run i nil)))
        (aset runs r run)
        (setq start (+ start count))))
    (ebox-seq--make :runs runs :nr nr :n n)))

(defun ebox--seq-run-index (seq index)
  "Return the position in SEQ's runs of the run holding INDEX.
INDEX equal to the length selects the last run; an empty SEQ returns nil."
  (let ((runs (ebox-seq-runs seq)) (lo 0) (hi (1- (ebox-seq-nr seq))))
    (when (>= hi 0)
      (while (< lo hi)
        (let ((mid (/ (+ lo hi 1) 2)))
          (if (<= (ebox-run-start (aref runs mid)) index)
              (setq lo mid)
            (setq hi (1- mid)))))
      lo)))

(defun ebox--seq-ref (seq index)
  "Return SEQ's element at INDEX, or nil when out of range."
  (when (and seq (>= index 0) (< index (ebox-seq-n seq)))
    (let ((run (aref (ebox-seq-runs seq) (ebox--seq-run-index seq index))))
      (aref (ebox-run-vec run) (- index (ebox-run-start run))))))

(defun ebox--seq-find-run (seq run)
  "Return RUN's position in SEQ's runs, or nil."
  (when (> (ebox-seq-nr seq) 0)
    (let ((r (ebox--seq-run-index seq (ebox-run-start run)))
          (runs (ebox-seq-runs seq)))
      (while (and (> r 0) (not (eq (aref runs r) run))) (setq r (1- r)))
      (unless (eq (aref runs r) run)
        (setq r (cl-position run runs)))
      r)))

(defun ebox--seq-open-run (seq r run)
  "Insert RUN at position R of SEQ's runs."
  (let* ((runs (ebox-seq-runs seq)) (nr (ebox-seq-nr seq)))
    (when (= nr (length runs))
      (let ((grown (make-vector (* 2 nr) nil)))
        (dotimes (i nr) (aset grown i (aref runs i)))
        (setf (ebox-seq-runs seq) grown runs grown)))
    (let ((i nr))
      (while (> i r) (aset runs i (aref runs (1- i))) (setq i (1- i))))
    (aset runs r run)
    (setf (ebox-seq-nr seq) (1+ nr))))

(defun ebox--seq-close-run (seq r)
  "Remove the run at position R of SEQ's runs."
  (let* ((runs (ebox-seq-runs seq)) (nr (1- (ebox-seq-nr seq))) (i r))
    (while (< i nr) (aset runs i (aref runs (1+ i))) (setq i (1+ i)))
    (aset runs nr nil)
    (setf (ebox-seq-nr seq) nr)))

(defun ebox--seq-shift-starts (seq r delta)
  "Add DELTA to the start of SEQ's runs from position R on."
  (let ((runs (ebox-seq-runs seq)) (nr (ebox-seq-nr seq)))
    (while (< r nr)
      (let ((run (aref runs r)))
        (setf (ebox-run-start run) (+ (ebox-run-start run) delta)))
      (setq r (1+ r)))))

(defun ebox--seq-split-run (seq r run ref)
  "Split full RUN at position R of SEQ into two halves; return the new half."
  (let* ((vec (ebox-run-vec run))
         (n (ebox-run-n run))
         (half (/ n 2))
         (next (ebox-run--make :vec (make-vector ebox--run-max nil) :n (- n half)
                               :start (+ (ebox-run-start run) half)
                               :dy (ebox-run-dy run)))
         (nvec (ebox-run-vec next)))
    (dotimes (i (- n half))
      (let ((moved (aref vec (+ half i))))
        (aset nvec i moved)
        (aset vec (+ half i) nil)
        (funcall ref moved next i run)))
    (setf (ebox-run-n run) half)
    (ebox--seq-open-run seq (1+ r) next)
    next))

(defun ebox--seq-insert (seq index element ref)
  "Insert ELEMENT at INDEX of SEQ and return its run.
REF is called with every element whose run or position changes, its new
run and position and its previous run, which is nil for ELEMENT."
  (let ((r (ebox--seq-run-index seq index)) run pos)
    (if (null r)
        (progn (setq run (ebox-run--make :vec (make-vector 2 nil)) r 0 pos 0)
               (ebox--seq-open-run seq 0 run))
      (setq run (aref (ebox-seq-runs seq) r)
            pos (- index (ebox-run-start run))))
    (let ((n (ebox-run-n run)) (vec (ebox-run-vec run)))
      (when (= n (length vec))
        (if (< n ebox--run-max)
            (let ((grown (make-vector (min ebox--run-max (* 2 n)) nil)))
              (dotimes (i n) (aset grown i (aref vec i)))
              (setf (ebox-run-vec run) grown vec grown))
          (let ((next (ebox--seq-split-run seq r run ref)))
            (when (> pos (ebox-run-n run))
              (setq pos (- pos (ebox-run-n run))
                    run next
                    vec (ebox-run-vec next)
                    r (1+ r)))
            (setq n (ebox-run-n run)))))
      (let ((i n))
        (while (> i pos)
          (let ((moved (aref vec (1- i))))
            (aset vec i moved)
            (funcall ref moved run i run))
          (setq i (1- i))))
      (aset vec pos element)
      (setf (ebox-run-n run) (1+ n))
      (funcall ref element run pos nil)
      (ebox--seq-shift-starts seq (1+ r) 1)
      (setf (ebox-seq-n seq) (1+ (ebox-seq-n seq)))
      run)))

(defun ebox--seq-merge-next (seq r run ref)
  "Merge sparse RUN at R with its successor in SEQ when combined size fits."
  (let* ((n (ebox-run-n run))
         (next (and (< (1+ r) (ebox-seq-nr seq))
                    (aref (ebox-seq-runs seq) (1+ r)))))
    (when (and next (<= (+ n (ebox-run-n next)) (/ ebox--run-max 2)))
      (let* ((vec (ebox-run-vec run))
             (m (ebox-run-n next))
             (merged (make-vector ebox--run-max nil)))
        (dotimes (j n) (aset merged j (aref vec j)))
        (dotimes (j m)
          (let ((moved (aref (ebox-run-vec next) j)))
            (aset merged (+ n j) moved)
            (funcall ref moved run (+ n j) next)))
        (setf (ebox-run-vec run) merged (ebox-run-n run) (+ n m))
        (ebox--seq-close-run seq (1+ r))))))

(defun ebox--seq-delete (seq run pos ref)
  "Delete the element at POS of RUN in SEQ.
REF is called as in `ebox--seq-insert' for every remaining element whose
run or position changes."
  (let* ((r (ebox--seq-find-run seq run))
         (vec (ebox-run-vec run))
         (n (1- (ebox-run-n run)))
         (i pos))
    (while (< i n)
      (let ((moved (aref vec (1+ i))))
        (aset vec i moved)
        (funcall ref moved run i run))
      (setq i (1+ i)))
    (aset vec n nil)
    (setf (ebox-run-n run) n
          (ebox-seq-n seq) (1- (ebox-seq-n seq)))
    (ebox--seq-shift-starts seq (1+ r) -1)
    (cond
     ((zerop n) (ebox--seq-close-run seq r))
     ((< n (/ ebox--run-max 4))
      (ebox--seq-merge-next seq r run ref)))))

;;;; Node and computed style records

(ebox--defstruct (ebox-node (:constructor ebox-node--make) (:copier nil))
  "One retained Ebox node.
KIDS is a sequence of children; KRUN and KPOS locate the node in its
parent's KIDS.  IRUN and IPOS locate it among stacked layout items.
LINES caches composed margin-box lines: a vector, t when lines were
composed without caching, or nil when none are composed.  HOVER-TEXT holds
a transient visual override for `:hover-content' without mutating TEXT."
  tag parent kids krun (kpos 0) irun (ipos 0)
  text hover-text image props decls defaults
  id classes attributes states key
  inter ecss scopes roots env own-sig asig
  cs (dirty 15)
  (w 0) (h 0) (x 0) (y 0)
  meas intr contrib seen avail layout lines
  dkids ops overlays host placed (scroll 0) (pinned t)
  mount inter-cache hover)

(ebox--defstruct (ebox-cs (:constructor ebox-cs--make) (:copier nil))
  "Hash-consed computed style of one node."
  vals raw ikey hidden bg face padface fontface deco
  width min-width max-width height min-height max-height
  pt pr pb pl mt mr mb ml bl br btop bbot btc bbc blc brc
  box-sizing position outer overflow wrap align gap cross
  z abs vcbh vunits lkey shaped)

;; Dirty bits.
(defconst ebox--d-style 1)
(defconst ebox--d-layout 2)
(defconst ebox--d-paint 4)
(defconst ebox--d-desc 8)
(defconst ebox--d-queued 16
  "Set while a node is listed in its parent's dirty children.")

(defvar ebox--viewport-nodes (make-hash-table :test 'eq :weakness 'key)
  "Nodes whose geometry reads viewport units, mapped to the units they use.")

(defvar ebox--modal-nodes (make-hash-table :test 'eq :weakness 'key)
  "Nodes whose interaction plist declares `:focus-scope modal'.")

(defvar ebox--vacated (make-hash-table :test 'eq :weakness 'key)
  "Host border-box line spans, (Y . H), that departed overlays covered.")

(defvar ebox--editing nil
  "Alist of text nodes under input sessions to their preedit span or nil.")

(defvar ebox--input-text-function nil
  "Function handling (NODE STRING) for a text node under an input session.")

(defvar ebox--queue nil
  "Mounts with pending changes.")

(defvar ebox--batch-depth 0
  "Nesting depth of active update batches.")

(defvar ebox--flushing nil
  "Non-nil while a flush is writing a buffer.")

(defvar ebox--enqueue-mount-fn nil
  "Callback `(MOUNT)' registered by `ebox-buffer' to queue MOUNT.")

(defvar ebox--flush-fn nil
  "Zero-argument callback registered by `ebox-buffer' for `ebox-flush'.")

(defvar ebox--mark-explicit-inherit-fn nil
  "Callback `(MOUNT)' marking explicit CSS `inherit' usage on MOUNT.")

(defvar ebox--mount-paint-target-p-fn nil
  "Callback `(MOUNT) -> BOOL' reporting external `:paint-target' mounts.")

(defvar ebox--node-forget-fn nil
  "Hook `(NODE) -> nil' run for each detached node in `ebox--forget-subtree'.")

(defvar ebox--structural-invalidate-fn nil
  "Hook `(PARENT &optional FROM-NODE)' invalidating structural ECSS matches.")

;;;; Tree accessors

(defsubst ebox--hidden-p (node)
  "Return non-nil when NODE does not paint."
  (ebox-cs-hidden (ebox-node-cs node)))

(defsubst ebox--abs-p (node)
  "Return non-nil when NODE is absolutely positioned below a parent."
  (and (ebox-cs-abs (ebox-node-cs node)) (ebox-node-parent node) t))

(defsubst ebox--node-display-text (node)
  "Return the displayed string of text NODE, honoring transient hover text."
  (or (ebox-node-hover-text node) (ebox-node-text node)))

(defsubst ebox--node-item-y (node)
  "Return NODE's top line in its container's content box."
  (let ((run (ebox-node-irun node)))
    (if run (+ (ebox-node-y node) (ebox-run-dy run)) (ebox-node-y node))))

(defun ebox-node-children (node)
  "Return NODE's children as a fresh list."
  (let (result)
    (ebox--seq-do (kid (ebox-node-kids node)) (push kid result))
    (nreverse result)))

(defun ebox-node-child (node index)
  "Return NODE's child at INDEX, or nil when INDEX is out of range."
  (ebox--seq-ref (ebox-node-kids node) index))

(defun ebox-node-child-count (node)
  "Return the number of NODE's children."
  (let ((kids (ebox-node-kids node))) (if kids (ebox-seq-n kids) 0)))

(defun ebox-node-index (node)
  "Return NODE's position among its parent's children, 0 for a root."
  (let ((run (ebox-node-krun node)))
    (if (and run (ebox-node-parent node))
        (+ (ebox-run-start run) (ebox-node-kpos node))
      0)))

(defun ebox--kid-ref (node run pos _old)
  "Record that child NODE sits at POS of RUN."
  (setf (ebox-node-krun node) run (ebox-node-kpos node) pos))

(defun ebox--prev-kid (node)
  "Return NODE's previous sibling, or nil."
  (when-let* ((parent (ebox-node-parent node))
              (run (ebox-node-krun node)))
    (let ((pos (ebox-node-kpos node)))
      (if (> pos 0)
          (aref (ebox-run-vec run) (1- pos))
        (let ((index (ebox-run-start run)))
          (and (> index 0) (ebox-node-child parent (1- index))))))))

(defmacro ebox--do-kids (spec &rest body)
  "Bind (VAR NODE) to each child of NODE in order and run BODY."
  (declare (indent 1))
  `(ebox--seq-do (,(car spec) (ebox-node-kids ,(cadr spec))) ,@body))

(defun ebox-node-text-p (node)
  "Return non-nil when NODE is a text node."
  (eq (ebox-node-tag node) 'text))

(defun ebox-node-root (node)
  "Return the root of NODE's tree."
  (while (ebox-node-parent node) (setq node (ebox-node-parent node)))
  node)

(defun ebox-node-ancestor-p (ancestor node)
  "Return non-nil when ANCESTOR is NODE or one of its ancestors."
  (while (and node (not (eq node ancestor)))
    (setq node (ebox-node-parent node)))
  (and node t))

(defun ebox-node-walk (node function)
  "Call FUNCTION on NODE and its descendants in document order."
  (funcall function node)
  (ebox--do-kids (child node) (ebox-node-walk child function)))

;;;; Property parsing

(defun ebox--class-list (value)
  "Normalize class VALUE to a list of strings."
  (cond ((null value) nil)
        ((stringp value) (split-string value "[ \t\n]+" t))
        ((symbolp value) (list (symbol-name value)))
        ((proper-list-p value) (mapcan #'ebox--class-list value))
        (t (signal 'ebox-error (list "Invalid :class value" value)))))

(defun ebox--token (value)
  "Return selector token VALUE as a string."
  (cond ((null value) nil)
        ((stringp value) value)
        ((symbolp value) (symbol-name value))
        ((numberp value) (number-to-string value))
        (t (format "%s" value))))

(defvar ebox--decl-cache (make-hash-table :test 'equal)
  "Compiled declarations keyed by (TAG . STYLE-PLIST).")

(defun ebox--compile-decls (tag plist)
  "Return compiled canonical declarations for TAG's style PLIST."
  (if (null plist) nil
    (let ((key (cons tag plist)))
      (or (gethash key ebox--decl-cache)
          (let ((decls (condition-case err
                           (ebox-style-compile-form tag plist)
                         (error (signal 'ebox-error
                                        (list (format "Ebox %S rejected properties: %s"
                                                      tag (error-message-string err))))))))
            (when (> (hash-table-count ebox--decl-cache) 4096)
              (clrhash ebox--decl-cache))
            (puthash (copy-tree key) decls ebox--decl-cache)
            decls)))))

(defvar ebox--scope-cache (make-hash-table :test 'equal)
  "Shared scopes created from inline :ecss rules or :defaults plists.")

(defun ebox--rules-scope (rules origin)
  "Return a shared scope for RULES at ORIGIN."
  (let ((key (cons origin rules)))
    (or (gethash key ebox--scope-cache)
        (progn
          (when (> (hash-table-count ebox--scope-cache) 1024)
            (clrhash ebox--scope-cache))
          (puthash (copy-tree key)
                   (ebox-style-scope-create rules :origin origin)
                   ebox--scope-cache)))))

(defun ebox--split-props (props)
  "Split PROPS into (STYLE META INTER) plists."
  (let (style meta inter)
    (while props
      (let ((key (pop props)) (value (pop props)))
        (cond ((memq key ebox--meta-properties)
               (push key meta) (push value meta))
              ((memq key ebox-interaction-properties)
               (push key inter) (push value inter))
              ((memq key '(:content :layout :display :ebox-type))
               (signal 'ebox-error (list "Private Ebox property" key)))
              (t (push key style) (push value style)))))
    (list (nreverse style) (nreverse meta) (nreverse inter))))

(defun ebox--author-states (value)
  "Validate author selector state VALUE and return its tokens."
  (let ((states (mapcar (lambda (state)
                          (unless (or (symbolp state) (stringp state))
                            (signal 'ebox-error (list "Ebox box rejected :states value" value)))
                          (ebox--token state))
                        (if (listp value) value (list value)))))
    (when (cl-intersection states '("disabled" "focus" "active") :test #'equal)
      (signal 'ebox-error
              (list "Ebox disabled, focus and active selector states cannot be authored")))
    states))

(defun ebox--check-inter (inter)
  "Validate interaction plist INTER."
  (let ((tab (plist-get inter :tab-index))
        (disabled (plist-get inter :disabled)))
    (unless (or (null tab) (integerp tab))
      (signal 'ebox-error (list "Ebox :tab-index requires nil or an integer" tab)))
    (unless (memq disabled '(nil t))
      (signal 'ebox-error (list "Ebox :disabled requires nil or t" disabled)))
    (unless (memq (plist-get inter :focus-group) '(nil vertical horizontal grid))
      (signal 'ebox-error (list "Ebox :focus-group requires vertical, horizontal, grid or nil"
                                (plist-get inter :focus-group))))
    (unless (memq (plist-get inter :focus-scope) '(nil local modal))
      (signal 'ebox-error (list "Ebox :focus-scope requires local, modal or nil"
                                (plist-get inter :focus-scope))))
    (dolist (key '(:swipe :scroll :hover))
      (unless (or (null (plist-get inter key)) (functionp (plist-get inter key)))
        (signal 'ebox-error (list (format "Ebox %s requires a one-argument function" key)
                                  (plist-get inter key)))))))

(defun ebox--node-set-props (node props)
  "Install author PROPS on NODE without invalidation."
  (unless (and (proper-list-p props) (zerop (% (length props) 2)))
    (signal 'ebox-error (list "Properties must be an even plist" props)))
  (pcase-let* ((tag (ebox-node-tag node))
               (`(,style ,meta ,inter) (ebox--split-props props)))
    (when inter (ebox--check-inter inter))
    (if (and inter (eq (plist-get inter :focus-scope) 'modal))
        (puthash node t ebox--modal-nodes)
      (when (> (hash-table-count ebox--modal-nodes) 0)
        (remhash node ebox--modal-nodes)))
    (setf (ebox-node-props node) props
          (ebox-node-decls node) (ebox--compile-decls tag style)
          (ebox-node-inter node) inter
          (ebox-node-inter-cache node) nil
          (ebox-node-own-sig node) nil
          (ebox-node-asig node) nil
          (ebox-node-key node) (plist-get meta :key)
          (ebox-node-id node) (ebox--token (plist-get meta :id))
          (ebox-node-classes node) (ebox--class-list (plist-get meta :class))
          (ebox-node-attributes node)
          (mapcar (lambda (entry) (cons (ebox--token (car entry))
                                        (if (stringp (cdr entry)) (cdr entry)
                                          (ebox--token (cdr entry)))))
                  (plist-get meta :attributes))
          (ebox-node-states node) (ebox--author-states (plist-get meta :states)))
    (when (plist-member meta :image)
      (setf (ebox-node-image node) (plist-get meta :image)))
    (let ((defaults (plist-get meta :defaults))
          (rules (append (ebox-style--read-ecss-file node (plist-get meta :ecss-file))
                         (plist-get meta :ecss))))
      (setf (ebox-node-defaults node)
            (and defaults (ebox--rules-scope (list (cons "&" defaults)) 'ua)))
      (setf (ebox-node-ecss node) (and rules (ebox--rules-scope rules 'author)))
      (setf (ebox-node-scopes node)
            (mapcar #'ebox-style-scope-identity (plist-get meta :ecss-scopes)))
      (setf (ebox-node-roots node) (plist-get meta :ecss-scope-roots)))
    node))

;;;; Construction and author DSL

(defun ebox-node-create (tag &optional props children)
  "Create a detached node of TAG with author PROPS and CHILDREN.
TAG is box, row, column, flex, grid, text or image.  CHILDREN are nodes or
strings; strings become text nodes."
  (unless (memq tag '(box row column flex grid text image))
    (signal 'ebox-error (list "Unknown Ebox tag" tag)))
  (let ((node (ebox-node--make :tag tag)))
    (ebox--node-set-props node props)
    (dolist (child children)
      (ebox--attach node (if (stringp child) (ebox-text-create child) child)
                    (ebox-node-child-count node)))
    node))

(defun ebox-text-create (string &optional props)
  "Create a detached text node showing STRING with author PROPS."
  (unless (stringp string)
    (signal 'ebox-error (list "Ebox text payload must be a string" string)))
  (let ((node (ebox-node--make :tag 'text :text string)))
    (ebox--node-set-props node props)
    node))

(defun ebox-node-copy (node)
  "Return a detached deep copy of NODE built from its current inputs.
The copy shares no structure that later mutations of NODE can change, so it
can be rendered with `ebox-render' as a snapshot."
  (let ((props (ebox-node-props node)))
    (if (ebox-node-text-p node)
        (ebox-text-create (ebox-node-text node) props)
      (when (ebox-node-image node)
        (setq props (plist-put (copy-sequence props) :image
                               (ebox-node-image node))))
      (ebox-node-create (ebox-node-tag node) props
                        (mapcar #'ebox-node-copy (ebox-node-children node))))))

(defun ebox--attach (parent child index)
  "Insert detached CHILD among PARENT's children at INDEX."
  (when (ebox-node-parent child)
    (signal 'ebox-error (list "Ebox node already has a parent")))
  (when (eq (ebox-node-tag parent) 'text)
    (signal 'ebox-error (list "Ebox text nodes cannot contain children")))
  (let ((kids (or (ebox-node-kids parent)
                  (setf (ebox-node-kids parent) (ebox-seq--make)))))
    (ebox--seq-insert kids (max 0 (min index (ebox-seq-n kids))) child #'ebox--kid-ref)
    (setf (ebox-node-parent child) parent
          (ebox-node-asig child) nil)
    child))

(defun ebox--detach (child)
  "Remove CHILD from its parent's children."
  (when-let* ((parent (ebox-node-parent child)))
    (ebox--seq-delete (ebox-node-kids parent) (ebox-node-krun child)
                      (ebox-node-kpos child) #'ebox--kid-ref)
    (setf (ebox-node-parent child) nil
          (ebox-node-krun child) nil
          (ebox-node-asig child) nil)))

(defun ebox--set-kids (parent children)
  "Make the list CHILDREN, already parented to PARENT, its children."
  (setf (ebox-node-kids parent) (and children (ebox--seq-build children #'ebox--kid-ref))))

;;;; Selector adapter (O(1) structural and sibling callbacks)

(defvar ebox--derived-states-function nil
  "Function of NODE returning interaction-derived selector states.")

(defun ebox--node-all-states (node)
  "Return NODE's author and derived selector states."
  (let ((derived (and ebox--derived-states-function
                      (funcall ebox--derived-states-function node))))
    (if derived (append (ebox-node-states node) derived) (ebox-node-states node))))

(defun ebox--node-selector-attributes (node)
  "Return NODE's selector attributes, including its id and key.
As in CSS, `[id=...]' and `[key=...]' match the node's :id and :key, which
also serves ids that are not valid `#' selector identifiers."
  (let ((attributes (ebox-node-attributes node))
        (key (ebox--token (ebox-node-key node))))
    (when key (push (cons "key" key) attributes))
    (when (ebox-node-id node) (push (cons "id" (ebox-node-id node)) attributes))
    attributes))

(defun ebox--ecss-child-index (node)
  "Return NODE's 0-based index among its parent's children, or nil if root."
  (when (ebox-node-parent node)
    (ebox-node-index node)))

(defconst ebox--ecss-adapter
  (ecss-subject-adapter-create
   :type (lambda (node) (symbol-name (ebox-node-tag node)))
   :id #'ebox-node-id
   :classes #'ebox-node-classes
   :attributes #'ebox--node-selector-attributes
   :states #'ebox--node-all-states
   :parent #'ebox-node-parent
   :children #'ebox-node-children
   :child-index #'ebox--ecss-child-index
   :child-count #'ebox-node-child-count
   :prev-sibling #'ebox--prev-kid)
  "ECSS adapter exposing retained nodes with O(1) structural lookups.")

(defun ebox-selector-match-node-p (node selector)
  "Return non-nil when NODE matches structured or string SELECTOR."
  (ecss-selector-match-p selector node ebox--ecss-adapter))

;;;; Invalidation, batching, and public DOM mutations

(defun ebox--enqueue (node)
  "Queue the mount owning NODE for the next flush."
  (let ((mount (ebox-node-mount (ebox-node-root node))))
    (when (and mount ebox--enqueue-mount-fn)
      (funcall ebox--enqueue-mount-fn mount))))

(defun ebox--settle ()
  "Flush queued mounts unless a batch or flush is active."
  (when (and ebox--queue (zerop ebox--batch-depth) (not ebox--flushing)
             ebox--flush-fn)
    (funcall ebox--flush-fn)))

(defmacro ebox--mutation (&rest body)
  "Run BODY, then flush queued mounts outside batches; return BODY's value."
  (declare (indent 0) (debug t))
  `(prog1 (progn ,@body) (ebox--settle)))

(defun ebox--mark (node bits)
  "Set dirty BITS on NODE, record the dirty path and queue its mount."
  (setf (ebox-node-dirty node) (logior (ebox-node-dirty node) bits))
  (ebox--mark-path node)
  (ebox--enqueue node))

(defun ebox--mark-path (node)
  "Record the dirty path from NODE's parent up to the root.
Every ancestor forgets its intrinsic size and lists the child below it among
its dirty children."
  (setf (ebox-node-intr node) nil)
  (let ((child node) (parent (ebox-node-parent node)) (stop nil))
    (while (and parent (not stop))
      (unless (/= 0 (logand (ebox-node-dirty child) ebox--d-queued))
        (setf (ebox-node-dirty child) (logior (ebox-node-dirty child) ebox--d-queued))
        (push child (ebox-node-dkids parent)))
      (setf (ebox-node-intr parent) nil)
      (if (/= 0 (logand (ebox-node-dirty parent) ebox--d-desc))
          (setq stop t)
        (setf (ebox-node-dirty parent) (logior (ebox-node-dirty parent) ebox--d-desc))
        (setq child parent parent (ebox-node-parent parent))))))

(defun ebox--mark-structure (parent op)
  "Record structural OP on PARENT and queue its mount."
  (push op (ebox-node-ops parent))
  (setf (ebox-node-intr parent) nil)
  (ebox--mark parent ebox--d-desc))

(defun ebox--note-structural (parent &optional from-node)
  "Notify structural/sibling ECSS invalidation hook for PARENT and FROM-NODE."
  (when (and parent ebox--structural-invalidate-fn)
    (funcall ebox--structural-invalidate-fn parent from-node)))

(defmacro ebox-with-batch (&rest body)
  "Run BODY as one update batch; flush queued mounts when it ends."
  (declare (indent 0) (debug t))
  `(ebox-call-with-batch (lambda () ,@body)))

(defun ebox-call-with-batch (function)
  "Call FUNCTION as one update batch and return its value.
Mutations inside the batch are flushed once after the outermost batch
returns or exits nonlocally."
  (let ((ebox--batch-depth (1+ ebox--batch-depth)) result)
    (unwind-protect
        (setq result (funcall function))
      (when (and (= ebox--batch-depth 1) ebox--flush-fn)
        (let ((ebox--batch-depth 0))
          (funcall ebox--flush-fn))))
    result))

(defun ebox--check-node (node)
  "Signal unless NODE is an Ebox node."
  (unless (ebox-node-p node)
    (signal 'wrong-type-argument (list 'ebox-node-p node))))

(defun ebox--overlay-vacated (node)
  "Repaint the lines overlay NODE covered when its host next lays out."
  (let ((host (ebox-node-host node)))
    (when (and host (ebox-node-layout host) (> (ebox-node-h node) 0))
      (push (cons (ebox-node-y node) (ebox-node-h node))
            (gethash host ebox--vacated))
      (ebox--mark host ebox--d-desc))))

(defun ebox--forget-subtree (node)
  "Clear mounted style and layout facts of detached NODE for reinsertion.
Overlays in NODE's subtree hosted outside it vacate their host's lines."
  (ebox-node-walk
   node
   (lambda (n)
     (let ((host (ebox-node-host n)))
       (when (and host (not (ebox-node-ancestor-p node host)))
         (when (ebox-node-placed n) (ebox--overlay-vacated n))
         (setf (ebox-node-overlays host)
               (delq n (ebox-node-overlays host)))))
     (when ebox--node-forget-fn (funcall ebox--node-forget-fn n))
     (remhash n ebox--viewport-nodes)
     (setf (ebox-node-cs n) nil
           (ebox-node-own-sig n) nil
           (ebox-node-asig n) nil
           (ebox-node-hover-text n) nil
           (ebox-node-hover n) nil
           (ebox-node-layout n) nil (ebox-node-avail n) nil
           (ebox-node-dkids n) nil (ebox-node-ops n) nil
           (ebox-node-placed n) nil (ebox-node-host n) nil
           (ebox-node-overlays n) nil
           (ebox-node-dirty n) 15))))

(defun ebox-node-insert (parent child &optional index)
  "Insert detached CHILD into PARENT at INDEX (default last) and return CHILD.
CHILD may be a string, which becomes a text node."
  (ebox--mutation
    (ebox--check-node parent)
    (when (stringp child) (setq child (ebox-text-create child)))
    (ebox--check-node child)
    (ebox--attach parent child (or index (ebox-node-child-count parent)))
    (setf (ebox-node-dirty child) 15)
    (ebox--mark-structure parent (list 'insert child))
    (ebox--mark child ebox--d-style)
    (ebox--note-structural parent)
    child))

(defun ebox-node-remove (node)
  "Detach NODE from its parent and return it."
  (ebox--mutation
    (ebox--check-node node)
    (let ((parent (ebox-node-parent node)))
      (when parent
        (let ((laid (and (ebox-node-layout node) (ebox-node-layout parent)
                         (ebox-node-cs node)))
              (abs (and (ebox-node-cs node) (ebox--abs-p node))))
          (setf (ebox-node-dkids parent) (delq node (ebox-node-dkids parent)))
          (ebox--detach node)
          (ebox--forget-subtree node)
          (if (and laid (not abs))
              (ebox--mark-structure parent (list 'remove node (ebox--node-item-y node)
                                                 (ebox-node-h node)))
            (setf (ebox-node-intr parent) nil)
            (ebox--mark parent (if abs ebox--d-desc ebox--d-layout)))
          (ebox--note-structural parent)))
      node)))

(defun ebox-node-move (node index)
  "Move NODE to INDEX among its siblings."
  (ebox--mutation
    (ebox--check-node node)
    (let ((parent (ebox-node-parent node)))
      (unless parent (signal 'ebox-error (list "Cannot move a root node")))
      (unless (= index (ebox-node-index node))
        (let ((laid (and (ebox-node-layout node) (ebox-node-layout parent)
                         (ebox-node-cs node) (not (ebox--abs-p node)))))
          (when laid
            (ebox--mark-structure parent (list 'remove node (ebox--node-item-y node)
                                               (ebox-node-h node))))
          (ebox--detach node)
          (ebox--attach parent node index)
          (if laid
              (ebox--mark-structure parent (list 'insert node))
            (setf (ebox-node-intr parent) nil)
            (ebox--mark parent ebox--d-layout))
          (ebox--note-structural parent)))
      node)))

(defun ebox-node-replace-children (parent children)
  "Replace PARENT's children with CHILDREN, reusing nodes already present."
  (ebox--mutation
    (ebox--check-node parent)
    (when (eq (ebox-node-tag parent) 'text)
      (signal 'ebox-error (list "Ebox text nodes cannot contain children")))
    (let* ((children (mapcar (lambda (c) (if (stringp c) (ebox-text-create c) c)) children))
           (keep (make-hash-table :test 'eq)))
      (dolist (child children)
        (ebox--check-node child)
        (when (or (gethash child keep)
                  (and (ebox-node-parent child) (not (eq (ebox-node-parent child) parent))))
          (signal 'ebox-error (list "Ebox node already has a parent")))
        (puthash child t keep))
      (dolist (old (ebox-node-children parent))
        (unless (gethash old keep)
          (setf (ebox-node-parent old) nil)
          (ebox--forget-subtree old)))
      (setf (ebox-node-dkids parent)
            (cl-remove-if-not (lambda (kid) (gethash kid keep)) (ebox-node-dkids parent)))
      (let (fresh)
        (dolist (child children)
          (unless (ebox-node-parent child) (push child fresh))
          (setf (ebox-node-parent child) parent))
        (ebox--set-kids parent children)
        (dolist (child fresh)
          (setf (ebox-node-dirty child) 15)
          (ebox--mark child ebox--d-style)))
      (setf (ebox-node-intr parent) nil)
      (ebox--mark parent (logior ebox--d-layout ebox--d-style))
      (ebox--note-structural parent)
      parent)))

(defun ebox-node-set-text (node string)
  "Set text NODE's content to STRING."
  (ebox--mutation
    (ebox--check-node node)
    (unless (stringp string) (signal 'wrong-type-argument (list 'stringp string)))
    (unless (eq (ebox-node-tag node) 'text)
      (signal 'ebox-error (list "Not a text node" node)))
    (unless (or (and ebox--editing (assq node ebox--editing)
                     ebox--input-text-function
                     (funcall ebox--input-text-function node string))
                (equal-including-properties string (ebox-node-text node)))
      (setf (ebox-node-text node) string)
      (ebox--mark node ebox--d-layout))
    node))

(defsubst ebox--style-property-p (key)
  "Return non-nil when author property KEY is a style declaration."
  (not (or (memq key ebox--meta-properties)
           (memq key ebox-interaction-properties))))

(defun ebox--style-change-p (old new)
  "Return non-nil when plists OLD and NEW differ only in style properties."
  (let ((ok t) (rest new))
    (while (and ok rest)
      (unless (or (ebox--style-property-p (car rest))
                  (let ((cell (plist-member old (car rest))))
                    (and cell (equal (cadr rest) (cadr cell)))))
        (setq ok nil))
      (setq rest (cddr rest)))
    (setq rest old)
    (while (and ok rest)
      (unless (or (ebox--style-property-p (car rest)) (plist-member new (car rest)))
        (setq ok nil))
      (setq rest (cddr rest)))
    ok))

(defun ebox-node-set-props (node props)
  "Replace NODE's author properties with PROPS."
  (ebox--mutation
    (ebox--check-node node)
    (unless (equal props (ebox-node-props node))
      (let ((old-scroll (ebox-node-scroll node))
            (style-only (ebox--style-change-p (ebox-node-props node) props)))
        (ebox--node-set-props node props)
        (setf (ebox-node-scroll node) old-scroll)
        (ebox--mark node (if style-only ebox--d-style
                           (logior ebox--d-style ebox--d-layout)))
        (unless style-only
          (ebox--note-structural (ebox-node-parent node) node))))
    node))

(defun ebox-node-put (node key value)
  "Set NODE's author property KEY to VALUE."
  (ebox--check-node node)
  (let ((props (copy-sequence (ebox-node-props node))))
    (if (plist-member props key)
        (setq props (plist-put props key value))
      (setq props (append props (list key value))))
    (ebox-node-set-props node props)))

(defun ebox-node-set-states (node states)
  "Set NODE's author selector STATES, a list of symbols or strings."
  (ebox--mutation
    (ebox--check-node node)
    (let ((tokens (ebox--author-states states)))
      (unless (equal tokens (ebox-node-states node))
        (setf (ebox-node-states node) tokens
              (ebox-node-own-sig node) nil
              (ebox-node-asig node) nil)
        (ebox--mark node ebox--d-style)
        (ebox--note-structural (ebox-node-parent node) node)))
    node))

(defun ebox-node-restyle (node)
  "Recompute NODE's style after derived selector state changed."
  (ebox--mutation
    (ebox--check-node node)
    (ebox--mark node ebox--d-style)
    (ebox--note-structural (ebox-node-parent node) node)
    node))

(defun ebox-node-set-image (node image)
  "Set image NODE's prepared IMAGE."
  (ebox--mutation
    (ebox--check-node node)
    (setf (ebox-node-image node) image)
    (ebox--mark node ebox--d-layout)
    node))

(provide 'ebox-node)

;;; ebox-node.el ends here
