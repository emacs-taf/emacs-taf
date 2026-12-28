;;; etaf-reconcile.el --- Retained segment tree building, patching and disposal -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; View item normalization, segment geometry, keyed list and branch
;; reconciliation, Host segments, Behaviors, Regions, Slots, Component
;; instances, disposal and Component accessors.

;;; Code:

(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))
(require 'cl-lib) (require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-context)
(require 'etaf-observer)
(require 'etaf-behavior)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-txn)
(require 'etaf-host-bridge)

;;;; View items

(defun etaf--flatten-into (value acc)
  "Push VALUE's View items onto ACC, last first, and return ACC."
  (cond
   ((null value) acc)
   ((stringp value) (cons (etaf--text-view-from-string value) acc))
   ((or (etaf--view-node-p value) (etaf--component-call-p value)
        (etaf--slot-projection-p value) (etaf--expr-p value))
    (cons value acc))
   ((and (consp value) (proper-list-p value))
    (dolist (item value acc)
      (setq acc (etaf--flatten-into item acc))))
   (t (signal 'etaf-renderer-error
              (list (format "Unresolved View item: %S" value))))))

(defun etaf--flatten (value)
  "Return VALUE's View items as a fresh list."
  (nreverse (etaf--flatten-into value nil)))

(defun etaf--item-key (item)
  "Return ITEM's identity key: a cons matched by `eq' car and `equal' cdr."
  (cond
   ((etaf--view-node-p item)
    (let ((name (etaf--view-node-name item))
          (key (plist-get (etaf--view-node-props item) :key)))
      (when key (setq key (etaf--resolve-property-value key)))
      (cons name (if (eq name 'fragment)
                     (or key (etaf--view-node-token item))
                   key))))
   ((etaf--component-call-p item)
    (let ((key (plist-get (etaf--component-call-props item) :key)))
      (cons (etaf--component-call-spec item)
            (and key (etaf--resolve-property-value key)))))
   ((etaf--expr-p item)
    (cons (etaf--expr-token item) (etaf--expr-kind item)))
   ((etaf--slot-projection-p item)
    (cons 'slot
          (if (etaf--slot-projection-captured-p item)
              (list (etaf--slot-projection-name item) 'captured
                    (etaf--item-key
                     (car (etaf--slot-content-children
                           (etaf--slot-projection-content item)))))
            (list (etaf--slot-projection-name item)
                  (etaf--slot-projection-token item)))))
   ((stringp item) (list 'text))))

(defsubst etaf--key-match-p (left right)
  "Return non-nil when identity keys LEFT and RIGHT denote one segment."
  (and (eq (car left) (car right)) (equal (cdr left) (cdr right))))

(defun etaf--next-id (runtime)
  "Allocate a RUNTIME-unique positive integer, or 0 without a Runtime."
  (if runtime (cl-incf (etaf-runtime-next-id runtime)) 0))

;;;; Segment geometry

(defsubst etaf--seg-outer-node (seg)
  "Return the Ebox node that represents Host SEG in its parent."
  (let* ((host (etaf--seg-data seg))
         (bucket (and host (etaf--host-presentation host))))
    (if bucket
        (or (etaf--pb-outer bucket) (etaf--seg-node seg))
      (etaf--seg-node seg))))

(defsubst etaf--host-kids-parent (seg)
  "Return the Ebox node that holds SEG's own application children."
  (let* ((host (and (eq (etaf--seg-kind seg) 'host) (etaf--seg-data seg)))
         (bucket (and host (etaf--host-presentation host))))
    (if (and bucket (etaf--pb-holder bucket))
        (etaf--pb-holder bucket)
      (etaf--seg-node seg))))

(defsubst etaf--phys-host-data (phys)
  "Return the `etaf--host' record for Host or presentation PHYS, or nil."
  (pcase (etaf--seg-kind phys)
    ('host (etaf--seg-data phys))
    ('pres (let ((o (etaf--seg-data phys)))
             (and (etaf--seg-p o) (eq (etaf--seg-kind o) 'host) (etaf--seg-data o))))))

(defun etaf--pres-pin-companion-inside (phys parent)
  "Keep PHYS's `companion-inside' slots ordered at the tail of PARENT.
Return non-nil when any slot moved."
  (let* ((host (etaf--phys-host-data phys))
         (bucket (and host (etaf--host-presentation host)))
         (slots (and bucket
                     (cl-loop for entry in (etaf--pb-companions bucket)
                              when (and (eq (etaf--pres-mode entry) 'companion-inside)
                                        (etaf--pres-slot entry)
                                        (eq (ebox-node-parent (etaf--pres-slot entry)) parent))
                              collect (etaf--pres-slot entry)))))
    (when slots
      (let* ((total (ebox-node-child-count parent))
             (start (- total (length slots)))
             (moved nil)
             (idx start))
        (when (>= start 0)
          (dolist (slot slots)
            (unless (= (ebox-node-index slot) idx)
              (etaf--node-move slot idx)
              (setq moved t))
            (setq idx (1+ idx))))
        moved))))

(defun etaf--seg-collect (seg acc)
  "Push SEG's physical nodes onto ACC, last first, and return ACC."
  (if (eq (etaf--seg-kind seg) 'host)
      (let ((node (etaf--seg-outer-node seg)))
        (if node (cons node acc) acc))
    (dolist (kid (etaf--seg-kids seg) acc)
      (setq acc (etaf--seg-collect kid acc)))))

(defun etaf--seg-nodes (seg)
  "Return SEG's physical nodes in order."
  (nreverse (etaf--seg-collect seg nil)))

(defun etaf--kids-nodes (seg)
  "Return the physical nodes of SEG's kids in order."
  (let (acc)
    (dolist (kid (etaf--seg-kids seg))
      (setq acc (etaf--seg-collect kid acc)))
    (nreverse acc)))

(defun etaf--seg-first-node (seg)
  "Return SEG's first physical node, or nil."
  (if (eq (etaf--seg-kind seg) 'host)
      (etaf--seg-outer-node seg)
    (cl-some #'etaf--seg-first-node (etaf--seg-kids seg))))

(defun etaf--seg-last-node (seg)
  "Return SEG's last physical node, or nil."
  (if (eq (etaf--seg-kind seg) 'host)
      (etaf--seg-outer-node seg)
    (let ((kids (etaf--seg-kids seg)))
      (and kids
           (or (etaf--seg-last-node (car (last kids)))
               (cl-some #'etaf--seg-last-node (cdr (reverse kids))))))))

(defun etaf--seg-phys (seg)
  "Return the Host, presentation or root segment whose node list holds SEG's nodes."
  (let ((parent (etaf--seg-parent seg)))
    (while (not (memq (etaf--seg-kind parent) '(host root overlay pres)))
      (setq parent (etaf--seg-parent parent)))
    parent))

(defun etaf--seg-prev-node (seg)
  "Return the physical node just before SEG's region, or nil."
  (let ((child seg) (parent (etaf--seg-parent seg)) found)
    (while parent
      (let ((tail (etaf--seg-kids parent)) before)
        (while (and tail (not (eq (car tail) child)))
          (push (car tail) before)
          (setq tail (cdr tail)))
        (setq found (cl-some #'etaf--seg-last-node before)))
      (if (or found (memq (etaf--seg-kind parent) '(host root overlay pres)))
          (setq parent nil)
        (setq child parent parent (etaf--seg-parent parent))))
    found))

(defun etaf--seg-next-node (seg)
  "Return the physical node just after SEG's region in its parent, or nil."
  (let ((child seg) (parent (etaf--seg-parent seg)) found)
    (while parent
      (let ((after (cdr (memq child (etaf--seg-kids parent)))))
        (setq found (cl-some #'etaf--seg-first-node after)))
      (if (or found (memq (etaf--seg-kind parent) '(host root overlay pres)))
          (setq parent nil)
        (setq child parent parent (etaf--seg-parent parent))))
    found))

(defun etaf--seg-anchor-prev (seg)
  "Return the node before live region SEG, read before SEG changes.
SEG must not be a Host: a Host's own kids start its node list."
  (let ((first (etaf--seg-first-node seg)))
    (if (and first (ebox-node-parent first))
        (ebox-node-child (ebox-node-parent first) (1- (ebox-node-index first)))
      (etaf--seg-prev-node seg))))

(defun etaf--seg-runtime (seg)
  "Return SEG's Runtime, or nil in a pure render."
  (etaf--ictx-runtime (etaf--seg-ctx seg)))

(defun etaf--root-dirty (runtime)
  "Mark RUNTIME's top-level node list as changed."
  (when runtime
    (setf (etaf-runtime-root-dirty runtime) t)
    (etaf--runtime-changed runtime)))

(defun etaf--place (seg prev)
  "Place live SEG's region nodes contiguously after PREV.
For a Host SEG, place its kids' nodes from the start of its node."
  (let* ((runtime (etaf--seg-runtime seg))
         (phys (if (memq (etaf--seg-kind seg) '(host root overlay pres))
                   seg (etaf--seg-phys seg))))
    (if (memq (etaf--seg-kind phys) '(root overlay))
        (etaf--root-dirty runtime)
      (let* ((parent (etaf--host-kids-parent phys))
             (index (if prev (1+ (ebox-node-index prev)) 0))
            (nodes (if (eq phys seg) (etaf--kids-nodes seg) (etaf--seg-nodes seg)))
            changed)
        (dolist (node nodes)
          (let ((at (ebox-node-parent node)))
            (cond
             ((and (eq at parent) (= (ebox-node-index node) index)))
             ((eq at parent)
              (etaf--node-move node (if (< (ebox-node-index node) index)
                                        (1- index) index))
              (setq changed t))
             (t
              (when at (etaf--node-remove node))
              (etaf--node-insert parent node index)
              (setq changed t))))
          (setq index (1+ (ebox-node-index node))))
        (when (etaf--pres-pin-companion-inside phys parent)
          (setq changed t))
        (when changed
          (etaf--runtime-changed runtime))))))

(defun etaf--detach (seg node)
  "Remove disposed SEG's NODE from its live parent."
  (let ((runtime (etaf--seg-runtime seg))
        (parent (ebox-node-parent node)))
    (when runtime
      (if (or (null parent) (eq parent (etaf-runtime-wrapper runtime)))
          (etaf--root-dirty runtime)
        (etaf--node-remove node)
        (etaf--runtime-changed runtime)))))


;;;; Building and patching segments

(defun etaf--item-kind (item)
  "Return the segment kind of View ITEM."
  (cond
   ((etaf--view-node-p item)
    (if (eq (etaf--view-node-name item) 'fragment) 'frag 'host))
   ((etaf--component-call-p item) 'comp)
   ((etaf--expr-p item)
    (pcase (etaf--expr-kind item)
      ('branch 'branch)
      ('keyed-list 'list)
      (_ 'expr)))
   ((etaf--slot-projection-p item) 'slot)
   (t (signal 'etaf-renderer-error
              (list (format "Unresolved View item: %S" item))))))

(define-hash-table-test 'etaf--identity-key
  #'etaf--key-match-p
  (lambda (key) (logxor (sxhash-eq (car key)) (sxhash-equal (cdr key)))))

(defun etaf--check-keys (items keys)
  "Signal when explicitly keyed ITEMS repeat one of their KEYS.
A short list is scanned directly; a long one is indexed, so checking a
list stays linear in its length."
  (let (seen table (count 0))
    (cl-loop for item in items for key in keys
             when (etaf--explicit-key-p item)
             do (when (if table (gethash key table)
                        (cl-member key seen :test #'etaf--key-match-p))
                  (signal 'etaf-renderer-error
                          (list (format "View has duplicate sibling key: %S"
                                        (cdr key)))))
             (cond
              (table (puthash key t table))
              ((< (setq count (1+ count)) 16) (push key seen))
              (t (setq table (make-hash-table :test 'etaf--identity-key
                                              :size (length keys)))
                 (dolist (old (cons key seen)) (puthash old t table)))))))

(defun etaf--build-items (items keys parent ctx)
  "Build segments for ITEMS with KEYS under PARENT in CTX; return them.
A failure disposes the segments already built."
  (let (built)
    (condition-case err
        (progn
          (while items
            (push (etaf--build (pop items) (pop keys) parent ctx) built))
          (nreverse built))
      ((error quit)
       (dolist (seg built) (etaf--dispose seg nil))
       (signal (car err) (cdr err))))))

(defun etaf--build-list (items parent ctx)
  "Build segments for View ITEMS under PARENT in CTX."
  (let ((keys (mapcar #'etaf--item-key items)))
    (etaf--check-keys items keys)
    (etaf--build-items items keys parent ctx)))

(defun etaf--build (item key parent ctx)
  "Build and return the segment of View ITEM with KEY under PARENT in CTX.
A failure disposes everything the segment acquired and re-signals."
  (let ((seg (etaf--seg-make :kind (etaf--item-kind item) :parent parent
                             :ctx ctx :src item :key key :txn etaf--txn)))
    (condition-case err
        (progn
          (pcase (etaf--seg-kind seg)
            ('host (etaf--host-init seg))
            ('frag (setf (etaf--seg-kids seg)
                         (etaf--build-list
                          (etaf--flatten (etaf--view-node-children item)) seg ctx)))
            ('comp (etaf--comp-init seg))
            ('slot (etaf--slot-init seg))
            (_ (etaf--region-init seg)))
          (setf (etaf--seg-live seg) t)
          seg)
      ((error quit)
       (etaf--dispose seg nil)
       (signal (car err) (cdr err))))))

(defun etaf--patch (seg item)
  "Update live SEG to render ITEM, which has SEG's identity key."
  (pcase (etaf--seg-kind seg)
    ('host (etaf--host-patch seg item))
    ('frag
     (setf (etaf--seg-src seg) item)
     (etaf--patch-kids seg (etaf--flatten (etaf--view-node-children item))
                       (etaf--seg-ctx seg)))
    ('comp (etaf--comp-patch seg item))
    ('slot
     (etaf--stop (etaf--seg-effect seg))
     (setf (etaf--seg-src seg) item (etaf--seg-effect seg) nil)
     (etaf--slot-init seg))
    (_
     (etaf--stop (etaf--seg-effect seg))
     (setf (etaf--seg-src seg) item (etaf--seg-effect seg) nil)
     (when (eq (etaf--seg-kind seg) 'branch)
       (setf (etaf--seg-data seg) 'unset))
     (etaf--region-init seg))))

(defun etaf--patch-kids (seg items ctx)
  "Make SEG's kids render View ITEMS, building new kids in CTX.
Kids whose identity key matches are kept and patched; others are built or
disposed.  When SEG is live its nodes are moved into place."
  (let* ((old (etaf--seg-kids seg))
         (keys (mapcar #'etaf--item-key items)))
    (etaf--check-keys items keys)
    (if (and (= (length old) (length keys))
             (cl-loop for kid in old for key in keys
                      always (etaf--key-match-p (etaf--seg-key kid) key)))
        (cl-loop for kid in old for item in items
                 unless (eq (etaf--seg-src kid) item)
                 do (etaf--patch kid item))
      (let* ((live (etaf--seg-live seg))
             (prev (and live (not (memq (etaf--seg-kind seg) '(host root overlay pres)))
                        (etaf--seg-anchor-prev seg)))
             (old-len (length old))
             (indexed (>= old-len 16))
             (index (when indexed
                      (let ((table (make-hash-table :test 'etaf--identity-key
                                                    :size old-len)))
                        (dolist (kid (reverse old) table)
                          (let ((k (etaf--seg-key kid)))
                            (puthash k (cons kid (gethash k table)) table))))))
             (used (when indexed (make-hash-table :test 'eq :size old-len)))
             (pool (unless indexed (copy-sequence old)))
             new matched fresh)
        (condition-case err
            (cl-loop for item in items for key in keys
                     do (let ((hit
                               (if indexed
                                   (let ((bucket (gethash key index)))
                                     (when bucket
                                       (if (cdr bucket)
                                           (puthash key (cdr bucket) index)
                                         (remhash key index))
                                       (puthash (car bucket) t used)
                                       (car bucket)))
                                 (if (and pool (etaf--key-match-p
                                                (etaf--seg-key (car pool)) key))
                                     (car pool)
                                   (cl-find-if (lambda (kid)
                                                 (etaf--key-match-p
                                                  (etaf--seg-key kid) key))
                                               pool)))))
                          (if hit
                              (progn (unless indexed (setq pool (delq hit pool)))
                                     (push (cons hit item) matched)
                                     (push hit new))
                            (let ((built (etaf--build item key seg ctx)))
                              (push built fresh)
                              (push built new)))))
          ((error quit)
           (dolist (kid fresh) (etaf--dispose kid nil))
           (signal (car err) (cdr err))))
        (setf (etaf--seg-kids seg) (nreverse new))
        (if indexed
            (dolist (kid old)
              (unless (gethash kid used)
                (etaf--dispose kid live)))
          (dolist (kid pool) (etaf--dispose kid live)))
        (when live (etaf--place seg prev))
        (dolist (entry (nreverse matched))
          (unless (eq (etaf--seg-src (car entry)) (cdr entry))
            (etaf--patch (car entry) (cdr entry))))))))

;;;; Host segments

(defun etaf--host-generated-ref (seg)
  "Return SEG's generated Host reference."
  (let ((host (etaf--seg-data seg)))
    (or (etaf--host-gref host)
        (setf (etaf--host-gref host)
              (let ((runtime (etaf--seg-runtime seg)))
                (list 'etaf-host (and runtime (etaf-runtime-mount-id runtime))
                      (etaf--host-id host)))))))

(defun etaf--sync-themed-host (seg)
  "Re-synchronize live plain-props Host SEG after its Theme changed."
  (when (and (etaf--seg-live seg) (null (etaf--seg-effect seg)))
    (let ((ctx (etaf--seg-ctx seg)))
      (condition-case err
          (progn
            (etaf--note-update ctx)
            (etaf-untracked (etaf--ctx-call-1 ctx #'etaf--host-sync seg)))
        (error
         (unless (and etaf--effect-error-function
                      (funcall etaf--effect-error-function
                               (etaf--effect-create :owner seg) err))
           (signal (car err) (cdr err))))))))

(defun etaf--walk-plain-hosts-for-theme (runtime source fn)
  "Call FN on every live plain-props Host in RUNTIME inheriting Theme SOURCE."
  (let ((stack (append (delq nil (list (etaf-runtime-root runtime)))
                       (mapcar #'cdr (etaf-runtime-overlay-entries runtime)))))
    (while stack
      (let ((seg (pop stack)))
        (when (and seg (etaf--seg-live seg))
          (when (and (eq (etaf--seg-kind seg) 'host)
                     (null (etaf--seg-effect seg))
                     (eq (etaf--ctx-theme (etaf--seg-ctx seg)) source))
            (funcall fn seg))
          (when-let* ((host (and (eq (etaf--seg-kind seg) 'host)
                                 (etaf--seg-data seg)))
                      (bucket (etaf--host-presentation host)))
            (when-let* ((ov (etaf--pb-active-override bucket))
                        (pseg (etaf--pres-seg ov)))
              (push pseg stack))
            (dolist (entry (etaf--pb-companions bucket))
              (when-let* ((pseg (etaf--pres-seg entry)))
                (push pseg stack))))
          (when-let* ((kids (etaf--seg-kids seg)))
            (setq stack (append kids stack))))))))

(defun etaf--theme-watcher-step (runtime source watcher first-cell)
  "Track Theme SOURCE and re-sync plain-props Hosts in RUNTIME on change."
  (let ((new-theme (etaf--theme-source-value source nil t)))
    (if (car first-cell)
        (progn
          (setcar first-cell nil)
          (setf (etaf--theme-watcher-theme watcher) new-theme))
      (let ((old-theme (etaf--theme-watcher-theme watcher)))
        (unless (eq old-theme new-theme)
          (setf (etaf--theme-watcher-theme watcher) new-theme)
          (if (or (etaf--theme-has-raw-defaults-p old-theme)
                  (etaf--theme-has-raw-defaults-p new-theme))
              (etaf--walk-plain-hosts-for-theme
               runtime source #'etaf--sync-themed-host)
            (let ((direct (etaf--theme-watcher-direct watcher)))
              (when (> (hash-table-count direct) 0)
                (let (segs)
                  (maphash (lambda (s _) (push s segs)) direct)
                  (dolist (s segs) (etaf--sync-themed-host s)))))))))))

(defun etaf--ensure-theme-watcher (runtime source)
  "Return RUNTIME's shared reactive Theme watcher for SOURCE."
  (let* ((table (etaf--runtime-ext-table runtime 'theme-watchers #'eq))
         (existing (gethash source table)))
    (if (and existing (etaf-effect-active (etaf--theme-watcher-effect existing)))
        existing
      (let* ((first-cell (list t))
             (watcher (etaf--theme-watcher-make :source source :txn etaf--txn))
             (effect
              (etaf-reactive-effect-create
               (lambda ()
                 (etaf--theme-watcher-step runtime source watcher first-cell))
               :phase 1 :owner runtime :scope nil :data etaf--txn)))
        (setf (etaf--theme-watcher-effect watcher) effect)
        (when etaf--txn (push effect (etaf--txn-created etaf--txn)))
        (condition-case err
            (etaf-reactive-effect-run effect)
          ((error quit)
           (etaf-reactive-effect-stop effect t)
           (signal (car err) (cdr err))))
        (etaf--jputhash source watcher table)
        watcher))))

(defun etaf--host-watch-theme (seg props ctx)
  "Subscribe plain-props Host SEG to CTX's shared Runtime Theme watcher."
  (let ((runtime (etaf--ictx-runtime ctx))
        (source (etaf--ctx-theme ctx)))
    (if (not (and runtime (or (etaf-ref-p source) (etaf-computed-p source))))
        (etaf--host-unwatch-theme seg)
      (let ((watcher (etaf--ensure-theme-watcher runtime source)))
        (if (not (etaf--host-theme-direct-p props ctx))
            (etaf--host-unwatch-theme seg)
          (let ((host (etaf--seg-data seg))
                (tbl (etaf--theme-watcher-direct watcher)))
            (unless (eq (etaf--host-theme-direct host) tbl)
              (when-let* ((old-tbl (etaf--host-theme-direct host)))
                (etaf--jremhash seg old-tbl))
              (etaf--jputhash seg t tbl)
              (setf (etaf--host-theme-direct host) tbl))))))))

(defun etaf--host-sync (seg)
  "Resolve Host SEG's properties and apply them to its node."
  (let* ((host (etaf--seg-data seg))
         (item (etaf--seg-src seg))
         (name (etaf--view-node-name item))
         (ctx (etaf--seg-ctx seg))
         (runtime (etaf--ictx-runtime ctx))
         (resolved (etaf--resolve-property-plist (etaf--view-node-props item)))
         (theme (etaf--ctx-theme-value ctx))
         (node (etaf--seg-node seg)))
    (unless (and node (etaf--host-restyle host name resolved theme node runtime))
      (let* ((props (if (plist-get resolved :use)
                        (etaf--merge-behavior-props resolved name)
                      (etaf--validate-semantic-properties resolved)))
             (ref (or (plist-get props :ref) (etaf--host-generated-ref seg)))
             (eprops (etaf--compute-eprops name props ctx theme runtime host ref)))
        (setf (etaf--host-props host) (etaf--resolve-theme-plist props theme)
              (etaf--host-ref host) ref
              (etaf--host-rprops host) resolved
              (etaf--host-theme host) theme)
        (unless (equal eprops (etaf--host-eprops host))
          (let ((old (etaf--host-eprops host)))
            (setf (etaf--host-eprops host) eprops)
            (when node
              (etaf--node-set-props node eprops old)
              (etaf--runtime-changed runtime))))
        (when node
          (etaf--host-commit seg)
          (when runtime
            (etaf--runtime-touch runtime)))))))

(defsubst etaf--plain-style-key-p (key)
  "Return non-nil when Host property KEY passes to Ebox as a plain style."
  (not (or (memq key '(:key :styles :content :use))
           (etaf--semantic-property-p key)
           (memq key etaf--rejected-host-props))))

(defun etaf--host-restyle (host name props theme node runtime)
  "Apply resolved PROPS to mounted HOST when only plain style values changed.
NAME is the Host name, THEME the current Theme and NODE HOST's Ebox node.
Return non-nil when PROPS were applied, or nil when they need the full
property computation: keys, metadata, Behaviors or the Theme changed."
  (let ((old (etaf--host-rprops host))
        (eprops (etaf--host-eprops host)))
    (when (and old eprops (not (eq name 'image))
               (eq theme (etaf--host-theme host)))
      (let ((a old) (b props) (ok t) changed)
        (while (and ok a b)
          (let ((key (car b)) (value (cadr b)))
            (cond
             ((not (eq key (car a))) (setq ok nil))
             ((eq value (cadr a)))
             ;; Callbacks and metadata compare by identity: a new closure
             ;; over equal contents must still replace the committed one.
             ((not (etaf--plain-style-key-p key)) (setq ok nil))
             ((equal value (cadr a)))
             (t
              (when (etaf-theme-token-p value)
                (setq value (etaf--theme-token-resolve-from-theme value theme)))
              (when (and (eq key :hover-style)
                         (etaf--theme-hover-token-p value))
                (setq value (etaf--resolve-theme-plist value theme)))
              ;; A nil value drops its key from the Ebox properties.
              (if (and value (plist-get eprops key))
                  (push (cons key value) changed)
                (setq ok nil)))))
          (setq a (cddr a) b (cddr b)))
        (when (and ok (null a) (null b))
          (setf (etaf--host-rprops host) props)
          (when changed
            (let ((new (copy-sequence eprops)) (hprops (copy-sequence (etaf--host-props host))))
              (dolist (entry changed)
                (setq new (plist-put new (car entry) (cdr entry))
                      hprops (plist-put hprops (car entry) (cdr entry))))
              (setf (etaf--host-props host) hprops (etaf--host-eprops host) new)
              (etaf--node-set-props node new eprops)
              (etaf--runtime-changed runtime)))
          t)))))

(defun etaf--host-bind-props (seg)
  "Bind Host SEG's properties, retaining a per-Host effect only when dynamic."
  (let* ((ctx (etaf--seg-ctx seg)) (props (etaf--view-node-props (etaf--seg-src seg))))
    (if (etaf--host-props-dynamic-p props)
        (progn (etaf--host-unwatch-theme seg)
               (setf (etaf--seg-effect seg)
                     (etaf--effect ctx seg (lambda () (etaf--host-sync seg)))))
      (etaf--host-watch-theme seg props ctx)
      (let ((etaf--active-seg seg))
        (etaf-untracked (etaf--ctx-call-1 ctx #'etaf--host-sync seg))))))

(defun etaf--text-value (value)
  "Return Text payload VALUE as one string."
  (cond
   ((stringp value) value)
   ((null value) "")
   ((and (proper-list-p value) (cl-every #'stringp value))
    (apply #'concat value))
   (t (signal 'etaf-renderer-error
              (list "Text payload must resolve to one string")))))

(defun etaf--text-set (seg text)
  "Show TEXT in Text Host SEG."
  (let ((host (etaf--seg-data seg)))
    (unless (equal-including-properties text (etaf--host-text host))
      (let* ((bucket (etaf--host-presentation host))
             (old (if bucket
                      (etaf--pb-effective-text host bucket)
                    (etaf--host-text host)))
             (runtime (etaf--seg-runtime seg)))
        (setf (etaf--host-text host) text)
        (when bucket
          (let* ((old-ov (etaf--pb-overrides bucket))
                 (old-act (etaf--pb-active-override bucket))
                 (rem (cl-remove-if #'etaf--pres-text-override old-ov)))
            (unless (= (length rem) (length old-ov))
              (let ((b bucket))
                (etaf--journal (lambda () (setf (etaf--pb-overrides b) old-ov
                                                (etaf--pb-active-override b) old-act))))
              (setf (etaf--pb-overrides bucket) rem)
              (when (and old-act (etaf--pres-text-override old-act))
                (setf (etaf--pb-active-override bucket) (car rem)))))
          (when (etaf--pb-empty-p bucket)
            (setf (etaf--host-presentation host) nil bucket nil)
            (when-let* ((pres (and runtime (etaf-runtime-ext-get runtime 'presentations))))
              (etaf--jremhash seg pres))))
        (let ((desired (if bucket
                           (etaf--pb-effective-text host bucket)
                         text)))
          (when-let* ((node (etaf--seg-node seg)))
            (etaf--node-set-text node desired old)
            (etaf--runtime-changed runtime)))))))

(defun etaf--text-bind (seg)
  "Bind Text Host SEG's payload."
  (let* ((host (etaf--seg-data seg))
         (children (etaf--view-node-children (etaf--seg-src seg)))
         (payload (car children)))
    (when (cdr children)
      (signal 'etaf-renderer-error '("Text requires exactly one string or expr payload")))
    (if (etaf--expr-p payload)
        (setf (etaf--host-payload host)
              (etaf--effect (etaf--seg-ctx seg) seg
                            (lambda ()
                              (etaf--text-set seg (etaf--text-value
                                                   (funcall (etaf--expr-thunk payload)))))))
      (etaf--text-set seg (etaf--text-value payload)))))

(defun etaf--host-init (seg)
  "Build Host SEG's binding, children and node."
  (let* ((item (etaf--seg-src seg)) (name (etaf--view-node-name item))
         (ctx (etaf--seg-ctx seg))
         (host (etaf--host-make :id (etaf--next-id (etaf--ictx-runtime ctx)) :txn etaf--txn)))
    (setf (etaf--seg-data seg) host)
    (unless (memq name '(text box row column flex grid image))
      (signal 'etaf-renderer-error
              (list (format "Expected text, image, box, row, column, flex, or grid Host; received %S"
                            name))))
    (etaf--host-bind-props seg)
    (if (eq name 'text)
        (progn
          (etaf--text-bind seg)
          (setf (etaf--seg-node seg)
                (ebox-text-create (etaf--host-text host) (etaf--host-eprops host))))
      (when (and (eq name 'image) (etaf--view-node-children item))
        (signal 'etaf-renderer-error '("Image Host takes no children")))
      (setf (etaf--seg-kids seg)
            (etaf--build-list (etaf--flatten (etaf--view-node-children item))
                              seg (etaf--ctx-inner ctx))
            (etaf--seg-node seg)
            (ebox-node-create name (etaf--host-eprops host) (etaf--kids-nodes seg))))
    (etaf--host-commit seg)))

(defun etaf--host-patch (seg item)
  "Make live Host SEG render ITEM."
  (let* ((old (etaf--seg-src seg)) (host (etaf--seg-data seg))
         (old-props (etaf--view-node-props old)) (new-props (etaf--view-node-props item))
         (eff (etaf--seg-effect seg)) (ctx (etaf--seg-ctx seg)))
    (setf (etaf--seg-src seg) item)
    (unless (and (null eff) (eq old-props new-props))
      (etaf--stop eff) (setf (etaf--seg-effect seg) nil)
      (etaf--host-bind-props seg))
    (if (eq (etaf--view-node-name item) 'text)
        (unless (equal-including-properties (etaf--view-node-children old)
                                            (etaf--view-node-children item))
          (etaf--stop (etaf--host-payload host))
          (setf (etaf--host-payload host) nil)
          (etaf--text-bind seg))
      (etaf--patch-kids seg (etaf--flatten (etaf--view-node-children item))
                        (etaf--ctx-inner ctx)))))

(defun etaf--host-commit (seg)
  "Register Host SEG's reference and synchronize its Behaviors."
  (when-let* ((runtime (etaf--seg-runtime seg)))
    (let* ((host (etaf--seg-data seg))
           (props (etaf--host-props host))
           (ref (etaf--host-ref host))
           (had-key-rel (etaf--host-key-rel host))
           (has-key-rel (and (etaf--key-relevant-props-p props) t)))
      (if (etaf--semantic-props-p props)
          (progn
            (unless (equal ref (etaf--host-reg host))
              (etaf--host-unregister runtime host)
              (etaf--jputhash ref seg (etaf-runtime-hosts runtime))
              (setf (etaf--host-reg host) ref))
            (let ((node (etaf--seg-node seg))
                  (nodes (etaf-runtime-nodes runtime)))
              (unless (eq (gethash node nodes) seg)
                (etaf--jputhash node seg nodes)))
            (let ((has-pane (or (plist-get props :pane) (plist-get props :region)))
                  (has-keys (or (plist-get props :keymap) (plist-get props :keys))))
              (when (or has-pane (etaf-runtime-ext-get runtime 'pane-hosts))
                (etaf--host-sync-index (etaf--runtime-ext-table runtime 'pane-hosts)
                                       ref seg has-pane))
              (when (or has-keys (etaf-runtime-ext-get runtime 'key-hosts))
                (etaf--host-sync-index (etaf--runtime-ext-table runtime 'key-hosts)
                                       ref seg has-keys))
              (when has-keys
                (etaf-runtime-ext-rem runtime 'key-cache-sig))))
        (when (etaf--host-reg host)
          (etaf--host-unregister runtime host)
          (etaf--jremhash (etaf--seg-node seg) (etaf-runtime-nodes runtime))))
      (setf (etaf--host-key-rel host) has-key-rel)
      (when (or had-key-rel has-key-rel)
        (etaf-runtime-ext-put runtime 'key-ext-rev
                              (1+ (or (etaf-runtime-ext-get runtime 'key-ext-rev) 0))))
      (when (if (plist-get props :sticky)
                (not (equal ref (etaf-runtime-ext-get runtime 'sticky)))
              (equal ref (etaf-runtime-ext-get runtime 'sticky)))
        (let ((old-s (etaf-runtime-ext-get runtime 'sticky)))
          (etaf--journal (lambda () (if old-s (etaf-runtime-ext-put runtime 'sticky old-s)
                                      (etaf-runtime-ext-rem runtime 'sticky)))))
        (etaf-runtime-ext-put runtime 'sticky (and (plist-get props :sticky) ref))
        (etaf--runtime-changed runtime))
      (etaf--host-sync-behaviors seg))))

;;;; Behaviors

(defun etaf--host-sync-behaviors (seg)
  "Install, keep or clean up Host SEG's Behaviors."
  (let* ((runtime (etaf--seg-runtime seg))
         (host (etaf--seg-data seg))
         (props (etaf--host-props host))
         (specs (and (not (plist-get props :disabled)) (plist-get props :use)))
         (ref (etaf--host-ref host))
         (old (etaf--host-behaviors host)))
    (when (or specs old)
      (let (kept wanted)
        (dolist (spec specs)
          (let ((state (cl-find-if (lambda (state)
                                     (and (etaf--behavior-same-p (car state) spec)
                                          (equal (cadr state) ref)))
                                   old)))
            (when state
              (setq old (remq state old))
              (push state kept))
            (push (cons spec state) wanted)))
        (etaf--behavior-cleanup runtime old)
        (let (states)
          (condition-case err
              (dolist (entry (nreverse wanted))
                (push (or (cdr entry)
                          (let ((state (cons (car entry)
                                             (cons ref (etaf--behavior-install
                                                        runtime (car entry) props ref)))))
                            (when etaf--txn
                              (push (cons runtime state) (etaf--txn-installs etaf--txn)))
                            state))
                      states))
            ((error quit)
             (setf (etaf--host-behaviors host)
                   (append states (cl-set-difference kept states :test #'eq)))
             (signal (car err) (cdr err))))
          (setf (etaf--host-behaviors host) (nreverse states)))))))

;;;; Regions

(defun etaf--region-init (seg)
  "Bind expression, branch or keyed-list region SEG."
  (let* ((ctx (etaf--seg-ctx seg))
         (expr (etaf--seg-src seg)))
    (setf (etaf--seg-effect seg)
          (etaf--effect
           ctx seg
           (pcase (etaf--seg-kind seg)
             ('expr
              (lambda ()
                (let ((value (funcall (etaf--expr-thunk expr))))
                  (etaf-untracked
                    (etaf--patch-kids seg (etaf--flatten value) ctx)))))
             ('branch
              (when (null (etaf--seg-data seg))
                (setf (etaf--seg-data seg) 'unset))
              (lambda ()
                (let ((arm (funcall (etaf--expr-range-snapshot expr))))
                  (unless (eql arm (etaf--seg-data seg))
                    (etaf-untracked
                      (etaf--patch-kids
                       seg (etaf--flatten (funcall (etaf--expr-range-item expr) arm))
                       ctx))
                    (setf (etaf--seg-data seg) arm)))))
             ('list
              (lambda ()
                (let ((items (funcall (etaf--expr-range-snapshot expr))))
                  (etaf-untracked (etaf--patch-list seg items))))))))))

(defun etaf--row-build (seg key item itemfn)
  "Build one keyed row of list SEG for ITEM with KEY using ITEMFN."
  (let* ((ctx (etaf--seg-ctx seg)) (cell (etaf--ref-create :value item))
         (row (etaf--seg-make :kind 'row :parent seg :ctx ctx :src item
                              :key key :data cell :txn etaf--txn)))
    (condition-case err
        (progn
          (setf (etaf--seg-kids row)
                (etaf--build-list (etaf--row-items-with-key
                                   (etaf--flatten (funcall itemfn cell)) key)
                                  row ctx)
                (etaf--seg-live row) t)
          row)
      ((error quit) (etaf--dispose row nil) (signal (car err) (cdr err))))))

(defun etaf--row-repatch (row itemfn)
  "Patch ROW's kids against ITEMFN's View of its cell."
  (etaf--patch-kids row (etaf--row-items-with-key
                         (etaf--flatten (funcall itemfn (etaf--seg-data row)))
                         (etaf--seg-key row))
                    (etaf--seg-ctx row)))

(defmacro etaf--row-src (row)
  "Read the item shown by list ROW without a type check."
  `(aref ,row ,(cl-struct-slot-offset 'etaf--seg 'src)))

(defun etaf--row-matches-p (row item keyfn)
  "Return non-nil when retained ROW can show ITEM: same item or same key."
  (or (eq (etaf--seg-src row) item)
      (equal (etaf--seg-key row) (funcall keyfn item))))

(defun etaf--patch-list (seg items)
  "Make keyed-list SEG show ITEMS, retaining rows by key.
Leading and trailing rows that still match cost one comparison each and
allocate nothing, so appending or editing near either end of a long list
stays proportional to the change."
  (let* ((expr (etaf--seg-src seg))
         (keyfn (etaf--expr-range-key expr))
         (itemfn (etaf--expr-range-item expr))
         (data (etaf--seg-data seg))
         (table (or (car data) (make-hash-table :test #'equal)))
         (itemfn-changed (and data (not (eq (cdr data) itemfn))))
         (live (etaf--seg-live seg))
         (old (etaf--seg-kids seg))
         (otail old) (itail items) (plen 0) (slen 0) (last-cell nil)
         changed-rows)
    ;; Matching leading rows.  Rows still showing the same item are
    ;; skipped with one unchecked slot read each.
    (while (and otail itail (eq (etaf--row-src (car otail)) (car itail)))
      (setq last-cell otail otail (cdr otail) itail (cdr itail)))
    (when last-cell (setq plen (- (length old) (length otail))))
    (while (and otail itail
                (etaf--row-matches-p (car otail) (car itail) keyfn))
      (unless (eq (etaf--seg-src (car otail)) (car itail))
        (push (cons (car otail) (car itail)) changed-rows))
      (setq last-cell otail otail (cdr otail) itail (cdr itail) plen (1+ plen)))
    ;; Matching trailing rows, compared from the end of what remains.
    (let ((ovec (and otail itail (vconcat otail)))
          (ivec (and otail itail (vconcat itail))))
      (when ovec
        (let ((oi (1- (length ovec))) (ii (1- (length ivec))))
          (while (and (>= oi 0) (>= ii 0)
                      (etaf--row-matches-p (aref ovec oi) (aref ivec ii) keyfn))
            (unless (eq (etaf--seg-src (aref ovec oi)) (aref ivec ii))
              (push (cons (aref ovec oi) (aref ivec ii)) changed-rows))
            (setq oi (1- oi) ii (1- ii) slen (1+ slen))))))
    (let* ((mid-old (if (zerop slen) otail (butlast otail slen)))
           (suffix (and (> slen 0) (last otail slen)))
           (mid-items (if (zerop slen) itail (butlast itail slen)))
           (mid-keys (mapcar keyfn mid-items))
           (mid-old-set (and mid-old (make-hash-table :test #'eq)))
           (seen (and (cdr mid-keys) (make-hash-table :test #'equal)))
           prev mid-rows fresh)
      (dolist (row mid-old) (puthash row t mid-old-set))
      (dolist (key mid-keys)
        (when (or (and seen (gethash key seen))
                  (let ((row (gethash key table)))
                    (and row (not (and mid-old-set (gethash row mid-old-set))))))
          (signal 'etaf-runtime-error
                  (list "Keyed Range keys must be unique" key)))
        (when seen (puthash key t seen)))
      (when (and live (or mid-old mid-items))
        (setq prev (or (and last-cell (etaf--seg-last-node (car last-cell)))
                       (and (> plen 1)
                            (cl-some #'etaf--seg-last-node
                                     (reverse (take plen old))))
                       (etaf--seg-anchor-prev seg))))
      (condition-case err
          (cl-loop for item in mid-items for key in mid-keys
                   do (let ((row (gethash key table)))
                        (if row
                            (progn (remhash row mid-old-set)
                                   (unless (eq (etaf--seg-src row) item)
                                     (push (cons row item) changed-rows))
                                   (push row mid-rows))
                          (let ((built (etaf--row-build seg key item itemfn)))
                            (push built fresh)
                            (push built mid-rows)))))
        ((error quit)
         (dolist (row fresh) (etaf--dispose row nil))
         (signal (car err) (cdr err))))
      (setq mid-rows (nreverse mid-rows))
      ;; Changed items flow through each reused row's cell.
      (dolist (entry changed-rows)
        (let* ((row (car entry)) (item (cdr entry)) (cell (etaf--seg-data row)))
          (setf (etaf--seg-src row) item)
          (unless (eq (etaf-ref-value cell) item)
            (etaf--cell-install cell item))))
      (dolist (row mid-old)
        (when (gethash row mid-old-set)
          (etaf--jremhash (etaf--seg-key row) table)
          (etaf--dispose row live)))
      (dolist (row fresh) (etaf--jputhash (etaf--seg-key row) row table))
      (unless (and (null mid-old) (null mid-rows))
        (setf (etaf--seg-kids seg)
              (cond
               ((and (null mid-old) (null suffix) (null otail) last-cell)
                ;; Pure append: the retained prefix is the whole old list.
                (let ((cell last-cell))
                  (etaf--journal (lambda () (setcdr cell nil))))
                (setcdr last-cell mid-rows)
                old)
               (t (append (take plen old) mid-rows suffix)))))
      (setf (etaf--seg-data seg) (cons table itemfn))
      (when itemfn-changed
        (dolist (row (etaf--seg-kids seg))
          (unless (memq row fresh)
            (etaf--row-repatch row itemfn))))
      (when (and live mid-rows)
        (when itemfn-changed
          (setq prev (or (and (> plen 0)
                              (cl-some #'etaf--seg-last-node
                                       (nreverse (take plen (etaf--seg-kids seg)))))
                         (etaf--seg-prev-node seg))))
        (etaf--place-rows seg mid-rows prev suffix)))))

(defun etaf--place-rows-tail-anchor (seg suffix phys parent)
  "Return the first physical node in PARENT after SEG's mid-rows, or nil."
  (let ((node (or (and suffix (cl-some #'etaf--seg-first-node suffix))
                  (etaf--seg-next-node seg))))
    (if (and node (eq (ebox-node-parent node) parent))
        node
      (when-let* ((host (etaf--phys-host-data phys))
                  (bucket (etaf--host-presentation host)))
        (let (first-slot first-idx)
          (dolist (entry (etaf--pb-companions bucket) first-slot)
            (when-let* (((eq (etaf--pres-mode entry) 'companion-inside))
                        (slot (etaf--pres-slot entry))
                        ((eq (ebox-node-parent slot) parent)))
              (let ((idx (ebox-node-index slot)))
                (when (or (null first-idx) (< idx first-idx))
                  (setq first-slot slot first-idx idx))))))))))

(defun etaf--place-rows-range (parent targets prev anchor-after)
  "Place TARGETS in PARENT between PREV and ANCHOR-AFTER with minimal LIS moves.
Iterates forward so Ebox incremental stack ops always see each inserted or
moved node's final predecessor already placed.  Return non-nil if changed."
  (let* ((m (length targets))
         (start-idx (if prev (1+ (ebox-node-index prev)) 0))
         (end-idx (if anchor-after
                      (ebox-node-index anchor-after)
                    (ebox-node-child-count parent)))
         (lis (etaf--lis-mark targets parent start-idx end-idx))
         (in-lis (car lis))
         (lis-len (cdr lis))
         (changed nil))
    (unless (= lis-len m)
      (let ((prev-node prev))
        (dotimes (i m)
          (let ((node (aref targets i)))
            (unless (aref in-lis i)
              (let ((target-idx (if prev-node
                                    (1+ (ebox-node-index prev-node))
                                  0)))
                (when (etaf--place-node-before parent node target-idx)
                  (setq changed t))))
            (setq prev-node node)))))
    changed))

(defun etaf--place-rows (seg rows prev &optional suffix)
  "Place live list SEG's ROWS contiguously after PREV with minimal LIS moves.
SUFFIX is the retained trailing row list of SEG, used to anchor the tail."
  (let ((phys (etaf--seg-phys seg))
        (runtime (etaf--seg-runtime seg)))
    (if (memq (etaf--seg-kind phys) '(root overlay))
        (etaf--root-dirty runtime)
      (let* ((parent (etaf--host-kids-parent phys))
             (acc nil)
             (targets (progn
                        (dolist (row rows)
                          (setq acc (etaf--seg-collect row acc)))
                        (vconcat (nreverse acc))))
             (changed nil))
        (when (> (length targets) 0)
          (let ((anchor-after (etaf--place-rows-tail-anchor seg suffix phys parent)))
            (setq changed (etaf--place-rows-range parent targets prev anchor-after))))
        (when (etaf--pres-pin-companion-inside phys parent)
          (setq changed t))
        (when changed
          (etaf--runtime-changed runtime))))))

;;;; Slots

(defun etaf--slot-init (seg)
  "Bind slot projection SEG."
  (let* ((projection (etaf--seg-src seg))
         (ctx (etaf--seg-ctx seg)))
    (if (etaf--slot-projection-captured-p projection)
        (let* ((content (etaf--slot-projection-content projection))
               (owners (etaf--slot-projection-style-owners projection))
               (owner-ctx
                (cond
                 ((null owners) ctx)
                 ((eq (etaf--ictx-runtime owners) (etaf--ictx-runtime ctx))
                  (etaf--ctx-inner owners))
                 (t
                  ;; Cross-Runtime portal projection: keep the caller's Context
                  ;; and Theme while rebinding Runtime and instance ownership to
                  ;; the target Runtime that mounts the projected Hosts.
                  (etaf--ictx-make
                   :runtime (etaf--ictx-runtime ctx)
                   :owner (etaf--ictx-owner ctx)
                   :root-p nil
                   :context (or (etaf--ictx-context owners)
                                (etaf--ictx-context ctx))
                   :theme (or (etaf--ctx-theme owners)
                              (etaf--ictx-theme ctx)))))))
          (etaf--patch-kids seg (etaf--flatten (etaf--slot-content-children content))
                            owner-ctx))
      (let ((name (etaf--slot-projection-name projection))
            (owner (etaf--ictx-owner ctx)))
        (setf (etaf--seg-effect seg)
              (etaf--effect
               ctx seg
               (lambda ()
                 (let* ((entry (assq name (etaf--current-slot-entries)))
                        (mode (if entry 'entry 'fallback)))
                   (etaf-untracked
                     (unless (eq mode (etaf--seg-data seg))
                       (dolist (kid (etaf--seg-kids seg))
                         (etaf--dispose kid (etaf--seg-live seg)))
                       (setf (etaf--seg-kids seg) nil)
                       (setf (etaf--seg-data seg) mode))
                     (if entry
                         (let ((content (cdr entry)))
                           (etaf--patch-kids
                            seg
                            (etaf--flatten (if (etaf--slot-content-p content)
                                               (etaf--slot-content-children content)
                                             content))
                            (etaf--ctx-inner
                             (if owner (etaf--instance-pctx owner) ctx))))
                       (etaf--patch-kids
                        seg (etaf--flatten (etaf--slot-projection-fallback projection))
                        ctx)))))))))))

;;;; Components

(defun etaf--comp-write-inputs (inst)
  "Resolve INST's business props and write the changed prop cells."
  (let* ((call (etaf--instance-call inst))
         (spec (etaf--instance-spec inst))
         (raw (etaf--resolve-property-plist (etaf--component-business-props call)))
         (resolved (etaf--component-resolve-input
                    spec raw (etaf--instance-defaults inst)))
         (props (car resolved))
         (cells (etaf--instance-cells inst)))
    (setf (etaf--instance-defaults inst) (cdr resolved))
    (cl-loop for key in (etaf--component-spec-prop-keys spec) for index from 1
             do (let ((value (plist-get props key))
                      (cell (aref cells index)))
                  (unless (etaf--reactive-same-p (etaf-ref-value cell) value)
                    (etaf--cell-install cell value))))))

(defun etaf--comp-bind-inputs (inst)
  "Bind INST's business props, retaining an effect when they are dynamic."
  (let ((pctx (etaf--instance-pctx inst)))
    (if (cl-loop for (_key value) on (etaf--component-call-props
                                      (etaf--instance-call inst))
                 by #'cddr
                 thereis (etaf--expr-p value))
        (setf (etaf--instance-input-effect inst)
              (etaf--effect pctx (etaf--instance-seg inst)
                            (lambda () (etaf--comp-write-inputs inst))
                            t))
      (etaf--ctx-call-1 pctx #'etaf--comp-write-inputs inst))))

(defun etaf--comp-setup (inst)
  "Run INST's setup in its own detached Scope."
  (let* ((spec (etaf--instance-spec inst))
         (ctx (etaf--instance-ctx inst)))
    (etaf--with-ctx ctx 'lifecycle
      (let ((scope (etaf-effect-scope :detached t
                                      :name (etaf--component-spec-name spec))))
        (setf (etaf--instance-scope inst) scope
              (etaf--ictx-scope ctx) scope)
        (when-let* ((seg (etaf--instance-seg inst)))
          (puthash scope seg etaf--scope-segments))
        (let ((state (etaf-untracked
                       (etaf-scope-run
                        scope
                        (lambda ()
                          (funcall (etaf--component-spec-setup spec)
                                   (etaf--instance-cells inst) nil))))))
          (when (functionp state)
            (signal 'etaf-runtime-error
                    (list (format "Component %S :setup returned a function"
                                  (etaf--component-spec-name spec)))))
          (setf (etaf--instance-state inst) state
                (etaf--instance-setup-p inst) t))))))

(defun etaf--comp-attrs (inst)
  "Return INST's fallthrough Host attrs, evaluated in the caller's context."
  (let ((attrs (etaf--component-call-attrs (etaf--instance-call inst)))
        (pctx (etaf--instance-pctx inst))
        (pseg (etaf--seg-parent (etaf--instance-seg inst))))
    (if (not (cl-loop for (_k v) on attrs by #'cddr thereis (etaf--expr-p v)))
        attrs
      (cl-loop for (k v) on attrs by #'cddr
               append (list k (if (etaf--expr-p v)
                                  (let ((thunk (etaf--expr-thunk v)))
                                    (etaf--expr-create
                                     :thunk (lambda ()
                                              (let ((etaf--active-seg pseg))
                                                (etaf--ctx-call pctx thunk)))))
                                v))))))

(defun etaf--comp-show (seg view)
  "Show Component SEG's rendered VIEW."
  (let* ((inst (etaf--seg-data seg))
         (name (etaf--component-spec-name (etaf--instance-spec inst)))
         (items nil))
    (etaf--validate-component-render-result view name)
    (setf (etaf--instance-view inst) view
          items (etaf--flatten
                 (etaf--apply-component-attrs view (etaf--comp-attrs inst) name)))
    (if (and etaf--boundary-sync-error-function
             (gethash seg etaf--seg-boundaries))
        (condition-case err
            (etaf--patch-kids seg items (etaf--instance-ctx inst))
          (error
           (funcall etaf--boundary-sync-error-function seg err)))
      (etaf--patch-kids seg items (etaf--instance-ctx inst)))))

(defun etaf--comp-bind-render (seg)
  "Render Component SEG once, or bind its `:render' in an effect."
  (let* ((inst (etaf--seg-data seg))
         (spec (etaf--instance-spec inst))
         (ctx (etaf--instance-ctx inst))
         (render (etaf--component-spec-render spec))
         (cells (etaf--instance-cells inst)))
    (if (etaf--component-spec-view-p spec)
        (let ((etaf--active-seg seg))
          (etaf--comp-show
           seg (etaf-untracked
                 (etaf--ctx-call
                  ctx (lambda ()
                        (funcall render cells (etaf--component-call-slots
                                               (etaf--instance-call inst))))))))
      (setf (etaf--seg-effect seg)
            (etaf--effect
             ctx seg
             (lambda ()
               (let ((view (funcall render cells
                                    (etaf--component-call-slots
                                     (etaf--instance-call inst)))))
                 (etaf-untracked (etaf--comp-show seg view)))))))))

(defun etaf--comp-init (seg)
  "Create Component SEG's instance, run its setup and render it."
  (let* ((call (etaf--seg-src seg))
         (spec (etaf--component-call-spec call))
         (pctx (etaf--seg-ctx seg))
         (runtime (etaf--ictx-runtime pctx))
         (id (etaf--next-id runtime))
         (setup (etaf--component-spec-setup spec))
         (names (etaf--component-spec-props spec))
         (cells (let* ((vec (make-vector (1+ (length names)) nil))
                       (i 0))
                  (aset vec 0 names)
                  (dolist (p names vec)
                    (setq i (1+ i))
                    (aset vec i (etaf--ref-create :readonly t :name p)))))
         (inst (etaf--instance-make
                :id id :runtime runtime :spec spec :seg seg :pctx pctx :call call
                :txn etaf--txn :cells cells
                :slots-ref (and runtime (etaf--ref-create
                                         :value (etaf--component-call-slots call))))))
    (setf (etaf--seg-data seg) inst
          (etaf--instance-ctx inst)
          (etaf--ictx-make
           :runtime runtime :owner inst :root-p t
           :context (if setup
                        (etaf--context-create :parent (etaf--ictx-context pctx)
                                              :owner-id id)
                      (etaf--ictx-context pctx))
           :scope (unless setup (etaf--ictx-scope pctx))
           :theme (if setup 'unset (etaf--ictx-theme pctx))))
    (when runtime
      (etaf--jputhash id inst (etaf-runtime-instances runtime))
      (when etaf--txn (push inst (etaf--txn-instances etaf--txn))))
    ;; Inputs are validated first, so invalid props report the same error
    ;; with or without a Runtime.
    (etaf--comp-bind-inputs inst)
    (when (and setup (null runtime))
      (signal 'etaf-renderer-error
              (list "Stateful Component requires `etaf-mount'")))
    (when setup (etaf--comp-setup inst))
    (etaf--comp-bind-render seg)
    (when runtime
      (push inst (etaf-runtime-new-instances runtime))
      (etaf--runtime-touch runtime))))

(defun etaf--comp-patch (seg call)
  "Give live Component SEG the new CALL from its re-rendered parent."
  (let* ((inst (etaf--seg-data seg))
         (old (etaf--instance-call inst))
         (slots (etaf--component-call-slots call))
         (ref (etaf--instance-slots-ref inst)))
    (setf (etaf--seg-src seg) call
          (etaf--instance-call inst) call)
    (unless (and (eq (etaf--component-call-props old) (etaf--component-call-props call))
                 (null (etaf--instance-input-effect inst)))
      (etaf--stop (etaf--instance-input-effect inst))
      (setf (etaf--instance-input-effect inst) nil)
      (etaf--comp-bind-inputs inst))
    (when (and ref (not (eq slots (etaf-ref-value ref))))
      (etaf--cell-install ref slots))
    (unless (etaf--value-same-p (etaf--component-call-attrs old)
                                (etaf--component-call-attrs call))
      (let ((eff (etaf--seg-effect seg)))
        (if (and eff (etaf-effect-active eff) (> (etaf-effect-state eff) 0))
            (when (= (etaf-effect-state eff) 1) (setf (etaf-effect-state eff) 2))
          (etaf--comp-show seg (etaf--instance-view inst)))))))

(defun etaf--comp-dispose (seg detach)
  "Dispose Component SEG, detaching its nodes when DETACH."
  (let ((inst (etaf--seg-data seg)))
    (etaf--stop (etaf--seg-effect seg))
    (when inst (etaf--stop (etaf--instance-input-effect inst)))
    (dolist (kid (etaf--seg-kids seg)) (etaf--dispose kid detach))
    (when inst
      (setf (etaf--instance-dead inst) t)
      (let ((runtime (etaf--instance-runtime inst)))
        (when-let* ((scope (etaf--instance-scope inst)))
          (let ((stop (lambda ()
                        (let ((errors (etaf--with-render-phase nil
                                        (etaf-scope-stop scope))))
                          (dolist (err errors) (etaf--warn-error 'scope-dispose err))
                          (when runtime
                            (setf (etaf-runtime-errors runtime)
                                  (append errors (etaf-runtime-errors runtime))))))))
            (if (and etaf--txn (not (eq (etaf--instance-txn inst) etaf--txn)))
                (etaf--txn-defer stop)
              (funcall stop))))
        (when runtime
          (etaf--jremhash (etaf--instance-id inst) (etaf-runtime-instances runtime))
          (when (etaf--instance-mounted-p inst)
            (push inst (etaf-runtime-retired-instances runtime))
            (etaf--runtime-touch runtime)))))))

;;;; Disposal

(defun etaf--dispose (seg detach)
  "Dispose SEG and its descendants; remove its nodes from Ebox when DETACH."
  (pcase (etaf--seg-kind seg)
    ('host
     (let ((host (etaf--seg-data seg))
           (runtime (etaf--seg-runtime seg))
           (outer (and (etaf--seg-data seg) (etaf--seg-outer-node seg))))
       (etaf--stop (etaf--seg-effect seg))
       (etaf--host-unwatch-theme seg)
       (when host
         (etaf--stop (etaf--host-payload host))
         (when-let* ((bucket (etaf--host-presentation host)))
           (setf (etaf--host-presentation host) nil)
           (when-let* ((pres (and runtime (etaf-runtime-ext-get runtime 'presentations))))
             (etaf--jremhash seg pres))
           (dolist (entry (etaf--pb-companions bucket))
             (when-let* ((pseg (etaf--pres-seg entry)))
               (etaf--dispose pseg nil)))
           (when-let* ((ov (etaf--pb-active-override bucket))
                       (pseg (etaf--pres-seg ov)))
             (etaf--dispose pseg nil)))
         (when runtime
           (etaf--host-unregister runtime host)
           (when-let* ((host-ids (etaf-runtime-ext-get runtime 'host-ids)))
             (etaf--jremhash (etaf--host-id host) host-ids))
           (when (etaf--seg-node seg)
             (etaf--jremhash (etaf--seg-node seg) (etaf-runtime-nodes runtime)))
           (let ((states (etaf--host-behaviors host)))
             (setf (etaf--host-behaviors host) nil)
             (etaf--behavior-cleanup runtime states))))
       (dolist (kid (etaf--seg-kids seg)) (etaf--dispose kid nil))
       (when (and detach (or outer (etaf--seg-node seg)) (etaf--seg-live seg))
         (etaf--detach seg (or outer (etaf--seg-node seg))))))
    ('pres
     (etaf--stop (etaf--seg-effect seg))
     (dolist (kid (etaf--seg-kids seg)) (etaf--dispose kid nil)))
    ('comp (etaf--comp-dispose seg detach))
    (_
     (etaf--stop (etaf--seg-effect seg))
     (dolist (kid (etaf--seg-kids seg)) (etaf--dispose kid detach))))
  (setf (etaf--seg-effect seg) nil
        (etaf--seg-live seg) nil))

(provide 'etaf-reconcile)
;;; etaf-reconcile.el ends here
