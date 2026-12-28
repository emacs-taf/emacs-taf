;;; etaf-txn.el --- Retained segment records, dynamic state and transactions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Core runtime records (`etaf-runtime', segments, component instances,
;; overlays and presentation buckets), dynamic evaluation state, and
;; transactional rollback journaling for retained segment edits.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-context)
(require 'etaf-observer)
(require 'etaf-behavior)
(require 'etaf-view)
(require 'etaf-component)

(define-error 'etaf-runtime-error "ETAF runtime error")
(define-error 'etaf-renderer-error "ETAF rendering error")

(defvar cl--optimize-safety)

(defvar etaf--drag-cancel-p nil
  "Non-nil while Ebox delivers the terminal cancellation of an active drag.")

;;;; Upward layer callbacks

(defvar etaf--dispatch-activation-function nil
  "Function `(RUNTIME HOST-REF)' registered by `etaf-events' for activation.")

(defvar etaf--dispatch-event-function nil
  "Function `(RUNTIME HOST-REF KIND &optional PAYLOAD PAYLOAD-P)' for events.")

(defvar etaf--boundary-sync-error-function nil
  "Hook `(SEG ERR)' called when a boundary Component fails synchronously.")

(defvar etaf--keys-install-function nil
  "Function `(RUNTIME)' registered by `etaf-keys' to install keymap hooks.")

(defvar etaf--keys-uninstall-function nil
  "Function `(RUNTIME)' registered by `etaf-keys' to uninstall keymap hooks.")

(defvar etaf--keys-sync-function nil
  "Function `(RUNTIME &optional FORCE)' registered by `etaf-keys' to sync keys.")

(defmacro etaf--defstruct (&rest args)
  "Define an internal record from ARGS whose compiled accessors skip type checks."
  (let ((cl--optimize-safety 0))
    (macroexpand-1 `(cl-defstruct ,@args))))

;;;; Records

(cl-defstruct (etaf-runtime (:constructor etaf--runtime-make) (:copier nil))
  "One mounted ETAF application over one Ebox buffer mount."
  buffer mounted-p input-finisher
  (instances (make-hash-table :test #'eql))
  (extensions (make-hash-table :test #'eq))
  host-ids key-hosts key-state key-cache-sig (key-ext-rev 0) key-sync-guard
  keymap active-renderer viewport-ref display-ref
  root wrapper mounted-root root-dirty overlay-entries
  (hosts (make-hash-table :test #'equal))
  (nodes (make-hash-table :test #'eq))
  (rev 0) dirty changed app-changed
  new-instances updated-instances retired-instances
  errors observer mount-id (next-id 0))

;;;###autoload
(defun etaf-runtime-ext-get (runtime key)
  "Return the extension value stored under symbol KEY on RUNTIME, or nil."
  (unless (etaf-runtime-p runtime)
    (signal 'wrong-type-argument (list 'etaf-runtime-p runtime)))
  (unless (and (symbolp key) key)
    (signal 'wrong-type-argument (list 'symbolp key)))
  (pcase key
    ('host-ids (etaf-runtime-host-ids runtime))
    ('key-hosts (etaf-runtime-key-hosts runtime))
    ('key-state (etaf-runtime-key-state runtime))
    ('key-cache-sig (etaf-runtime-key-cache-sig runtime))
    ('key-ext-rev (etaf-runtime-key-ext-rev runtime))
    ('keymap (etaf-runtime-keymap runtime))
    ('active-renderer (etaf-runtime-active-renderer runtime))
    ('viewport-ref (etaf-runtime-viewport-ref runtime))
    ('display-ref (etaf-runtime-display-ref runtime))
    (_ (gethash key (etaf-runtime-extensions runtime)))))

;;;###autoload
(defun etaf-runtime-ext-put (runtime key value)
  "Store extension VALUE under symbol KEY on RUNTIME and return VALUE."
  (unless (etaf-runtime-p runtime)
    (signal 'wrong-type-argument (list 'etaf-runtime-p runtime)))
  (unless (and (symbolp key) key)
    (signal 'wrong-type-argument (list 'symbolp key)))
  (pcase key
    ('host-ids (setf (etaf-runtime-host-ids runtime) value))
    ('key-hosts (setf (etaf-runtime-key-hosts runtime) value))
    ('key-state (setf (etaf-runtime-key-state runtime) value))
    ('key-cache-sig (setf (etaf-runtime-key-cache-sig runtime) value))
    ('key-ext-rev (setf (etaf-runtime-key-ext-rev runtime) value))
    ('keymap (setf (etaf-runtime-keymap runtime) value))
    ('active-renderer (setf (etaf-runtime-active-renderer runtime) value))
    ('viewport-ref (setf (etaf-runtime-viewport-ref runtime) value))
    ('display-ref (setf (etaf-runtime-display-ref runtime) value))
    (_ (puthash key value (etaf-runtime-extensions runtime)))))

;;;###autoload
(defun etaf-runtime-ext-rem (runtime key)
  "Remove extension entry KEY from RUNTIME and return nil."
  (unless (etaf-runtime-p runtime)
    (signal 'wrong-type-argument (list 'etaf-runtime-p runtime)))
  (unless (and (symbolp key) key)
    (signal 'wrong-type-argument (list 'symbolp key)))
  (pcase key
    ('host-ids (setf (etaf-runtime-host-ids runtime) nil))
    ('key-hosts (setf (etaf-runtime-key-hosts runtime) nil))
    ('key-state (setf (etaf-runtime-key-state runtime) nil))
    ('key-cache-sig (setf (etaf-runtime-key-cache-sig runtime) nil))
    ('key-ext-rev (setf (etaf-runtime-key-ext-rev runtime) 0) nil)
    ('keymap (setf (etaf-runtime-keymap runtime) nil))
    ('active-renderer (setf (etaf-runtime-active-renderer runtime) nil))
    ('viewport-ref (setf (etaf-runtime-viewport-ref runtime) nil))
    ('display-ref (setf (etaf-runtime-display-ref runtime) nil))
    (_ (remhash key (etaf-runtime-extensions runtime)))))

(defun etaf--runtime-ext-table (runtime key &optional test)
  "Return or lazily allocate hash table KEY on RUNTIME."
  (or (etaf-runtime-ext-get runtime key)
      (etaf-runtime-ext-put runtime key
                            (make-hash-table :test (or test #'equal)))))

(etaf--defstruct (etaf--ictx (:constructor etaf--ictx-make) (:copier nil))
  "Evaluation context of one Component instance: owner, Context and theme."
  runtime owner root-p inner context scope (theme 'unset)
  render-frame lifecycle-frame)

(etaf--defstruct (etaf--seg (:constructor etaf--seg-make) (:copier nil))
  "One retained View segment.
KIND is host, frag, expr, branch, list, row, comp, slot, root, surface,
overlay or pres.  Only Host segments own an Ebox NODE; the others group
their KIDS."
  kind parent kids node ctx effect src key data live txn)

(etaf--defstruct (etaf--host (:constructor etaf--host-make) (:copier nil))
  "Mounted state of one Host segment."
  id ref gref reg props eprops rprops theme theme-direct behaviors keymap
  legacy-keymap relays payload text presentation key-rel txn)

(etaf--defstruct (etaf--theme-watcher (:constructor etaf--theme-watcher-make)
                                      (:copier nil))
  "Shared per-Runtime reactive Theme observer for plain-props Hosts."
  source effect theme (direct (make-hash-table :test #'eq)) txn)

(etaf--defstruct (etaf--pres (:constructor etaf--pres-make) (:copier nil))
  "One keyed presentation entry owned by KEY on a Host segment.
MODE is `decorate', `override', `companion-inside', `companion-after' or
`companion-beside'.  PRIORITY orders multiple coexisting entries (lower first;
default 50).  SEQ breaks ties deterministically."
  key mode (priority 50) (seq 0) slot seg view text-override face spans)

(etaf--defstruct (etaf--pres-bucket (:conc-name etaf--pb-)
                                    (:constructor etaf--pb-make)
                                    (:copier nil))
  "Multi-owner presentation bucket attached to one Host segment.
DECORATIONS holds additive text face/span overlays, COMPANIONS holds
coexisting companion sub-segments, and OVERRIDES holds a priority stack of
replacement presentations.  OUTER, BESIDE-GRID and HOLDER are shared Ebox
structural wrappers managed idempotently across all active owners."
  decorations companions overrides outer beside-grid holder active-override)

(etaf--defstruct (etaf--instance (:constructor etaf--instance-make) (:copier nil))
  "One retained Component instance."
  id runtime spec seg ctx pctx scope cells slots-ref call state setup-p
  context style-scope style-key style-revision local-refs prop-sources
  mounted-hooks updated-hooks unmounted-hooks input-effect defaults
  dead mounted-p updated-p (render-count 1) view txn)

(defun etaf--pb-empty-p (bucket)
  "Return non-nil when presentation BUCKET has no active entries."
  (and (null (etaf--pb-decorations bucket))
       (null (etaf--pb-companions bucket))
       (null (etaf--pb-overrides bucket))))

(defun etaf--pb-effective-text (host bucket)
  "Return rendered display string for text HOST under presentation BUCKET."
  (let* ((active-ov (and bucket (etaf--pb-active-override bucket)))
         (base (or (and active-ov (etaf--pres-text-override active-ov))
                   (etaf--host-text host)
                   ""))
         (decs (and bucket (etaf--pb-decorations bucket))))
    (if (null decs)
        base
      (let ((copy (copy-sequence base))
            (len (length base)))
        (dolist (dec decs copy)
          (when-let* ((wface (etaf--pres-face dec)))
            (when (> len 0)
              (add-face-text-property 0 len wface nil copy)))
          (dolist (span (etaf--pres-spans dec))
            (let* ((range (car span))
                   (raw (cdr span))
                   (face (if (and (consp raw) (keywordp (car raw))
                                  (plist-member raw :face))
                             (plist-get raw :face)
                           raw))
                   (beg (max 0 (min len (car range))))
                   (end (max beg (min len (cdr range)))))
              (when (and face (< beg end))
                (add-face-text-property beg end face nil copy)))))))))

;;;; Dynamic state

(defun etaf--ctx-frame (ctx phase)
  "Return the cached `etaf--frame' for CTX and PHASE (`render' or `lifecycle')."
  (let* ((lifecycle-p (eq phase 'lifecycle))
         (cached (if lifecycle-p
                     (etaf--ictx-lifecycle-frame ctx)
                   (etaf--ictx-render-frame ctx)))
         (inst (etaf--ictx-owner ctx)))
    (if (and cached
             (or (null inst)
                 (eq (etaf--frame-setup-complete-p cached)
                     (etaf--instance-setup-p inst))))
        cached
      (let* ((spec (and inst (etaf--instance-spec inst)))
             (setup-done (and inst (etaf--instance-setup-p inst)))
             (frame
              (etaf--frame-create
               :ictx ctx
               :runtime (etaf--ictx-runtime ctx)
               :context (etaf--ictx-context ctx)
               :instance inst
               :props (and inst (etaf--instance-cells inst))
               :slots (and inst (etaf--component-call-slots
                                 (etaf--instance-call inst)))
               :slots-ref (and inst (etaf--instance-slots-ref inst))
               :state (and inst (etaf--instance-state inst))
               :setup-defined-p (and spec (etaf--component-spec-setup spec) t)
               :setup-complete-p setup-done
               :parent-style-owners (and inst (etaf--instance-pctx inst))
               :component-phase (and inst (cond ((not lifecycle-p) 'render)
                                                (setup-done 'lifecycle)
                                                (t 'setup))))))
        (if lifecycle-p
            (setf (etaf--ictx-lifecycle-frame ctx) frame)
          (setf (etaf--ictx-render-frame ctx) frame))
        frame))))

(defun etaf--frame-set-runtime (runtime)
  "Return a clean root `etaf--frame' for RUNTIME outside render phase."
  (let ((cur etaf--current-frame))
    (if (and cur
             (eq (etaf--frame-runtime cur) runtime)
             (null (etaf--frame-ictx cur))
             (null (etaf--frame-context cur))
             (null (etaf--frame-instance cur))
             (null (etaf--frame-props cur))
             (null (etaf--frame-component-phase cur)))
        cur
      (etaf--frame-create :runtime runtime))))

(defmacro etaf--with-runtime-frame (runtime &rest body)
  "Evaluate BODY with RUNTIME active in `etaf--current-frame' outside render."
  (declare (indent 1))
  `(let ((etaf--current-frame (etaf--frame-set-runtime ,runtime))
         (etaf--render-phase-p nil))
     ,@body))

(defvar etaf--active-seg nil
  "Retained segment currently evaluating, or nil.")

(defvar etaf--dirty-runtimes nil
  "Runtimes with work for the next drain commit.")

(defvar etaf--seg-boundaries (make-hash-table :test #'eq :weakness 'key)
  "Weak map from `etaf-error-boundary' Component segments to boundary records.")

(defvar etaf--scope-segments (make-hash-table :test #'eq :weakness 'key)
  "Weak map from Component setup Effect Scopes to their owning segments.")

(defvar-local etaf--mount-cursor nil
  "Cursor state a mounted View replaced, as (HAD-LOCAL . CURSOR-TYPE).")

(defvar-local etaf--mount-text-selection nil
  "Text-selection state a mounted View replaced, as (HAD-LOCAL . VALUE).")

(defvar-local etaf--mount-read-only nil
  "Read-only state a mounted View replaced, as (HAD-LOCAL . VALUE).")

(defvar-local etaf--cursor-hidden nil
  "Whether the input modality, not the application, hid this buffer's cursor.")

(defun etaf--cursor-passive-pointer-p ()
  "Whether `last-command-event' is passive pointer motion or wheel scroll."
  (let* ((event last-command-event)
         (head (and (consp event) (car event))))
    (and (symbolp head)
         (or (eq head 'mouse-movement)
             (memq (event-basic-type head)
                   '(wheel-up wheel-down wheel-left wheel-right
                     mouse-4 mouse-5 mouse-6 mouse-7))))))

(defun etaf--cursor-pointer-command-p ()
  "Whether the running command came from a pointer button press or click."
  (let* ((event last-command-event)
         (head (and (consp event) (car event))))
    (and (symbolp head)
         (not (etaf--cursor-passive-pointer-p))
         (string-match-p "mouse-[123]\\'" (symbol-name head)))))

(defvar etaf-cursor-follows-input-modality nil
  "Whether a mounted canvas hides its cursor after a pointer click.
Nil by default so a mounted buffer behaves like an ordinary Emacs buffer:
clicking places point and keeps the user's native blinking cursor visible.
Set to non-nil (globally or buffer-locally) to hide the cursor after a pointer
click until the next keyboard command; applications that want no cursor at all
should pass `:cursor nil' to `etaf-app-open' or set `cursor-type' nil.")

(defun etaf--cursor-restore ()
  "Restore the native cursor hidden by `etaf--cursor-input-modality'."
  (when etaf--cursor-hidden
    (let ((saved etaf--cursor-hidden))
      (setq etaf--cursor-hidden nil)
      (if (consp saved)
          (if (car saved)
              (setq-local cursor-type (cdr saved))
            (kill-local-variable 'cursor-type))
        (if (and etaf--mount-cursor (car etaf--mount-cursor))
            (setq-local cursor-type (cdr etaf--mount-cursor))
          (kill-local-variable 'cursor-type))))))

(defun etaf--cursor-input-modality ()
  "Follow the input modality with the native cursor of a mounted View.
When `etaf-cursor-follows-input-modality' is non-nil, a pointer click hides
the native cursor until the next keyboard command, while passive pointer
motion and wheel events leave cursor visibility unchanged.  When nil (the
default), the native cursor stays visible across pointer events, restoring any
cursor previously hidden by modality tracking."
  (when (or etaf-cursor-follows-input-modality etaf--cursor-hidden)
    (cond
     ((not etaf-cursor-follows-input-modality)
      (etaf--cursor-restore))
     ((etaf--cursor-passive-pointer-p) nil)
     ((etaf--cursor-pointer-command-p)
      (when (and (not etaf--cursor-hidden) cursor-type)
        (setq etaf--cursor-hidden
              (cons (local-variable-p 'cursor-type) cursor-type))
        (setq-local cursor-type nil)))
     (t
      (etaf--cursor-restore)))))

(defvar etaf--runtimes (make-hash-table :test #'eq :weakness 'key)
  "Mounted Runtime of each buffer.")

;;;###autoload
(defun etaf-runtime-for-buffer (buffer-or-name)
  "Return the live Runtime mounted in BUFFER-OR-NAME, or nil."
  (let* ((buffer (and buffer-or-name (get-buffer buffer-or-name)))
         (runtime (and buffer (gethash buffer etaf--runtimes))))
    (and runtime (etaf-runtime-mounted-p runtime) runtime)))

;;;###autoload
(defun etaf-runtime-require-mounted (&optional runtime)
  "Return mounted RUNTIME, the active Runtime or the current buffer's Runtime.
Signal `etaf-runtime-error' when none is mounted."
  (let ((runtime (or runtime (etaf-current-runtime)
                     (etaf-runtime-for-buffer (current-buffer)))))
    (unless (and (etaf-runtime-p runtime) (etaf-runtime-mounted-p runtime))
      (signal 'etaf-runtime-error (list "ETAF runtime is not mounted")))
    runtime))

(defvar etaf--mount-counter 0
  "Last allocated Runtime mount id.")

(defvar etaf-runtime-mount-functions nil
  "Hook run with one argument, RUNTIME, after `etaf-mount' publishes its View.")

(defvar etaf-runtime-after-commit-functions nil
  "Hook run with one argument, RUNTIME, after a mounted Runtime commits.
Presentation-only flushes do not run this hook.")

(defvar etaf-runtime-unmount-functions nil
  "Hook run with one argument, RUNTIME, when a mounted Runtime begins unmounting.")

(defvar etaf-runtime-after-flush-functions nil
  "Hook run with one argument, RUNTIME, after a non-presentation Ebox flush.
Covers scroll-offset updates inside `:overflow scroll' containers, viewport
refits and application commits.")

(defvar etaf-runtime-meta-change-functions nil
  "Hook run with `(RUNTIME META)' when a mounted Runtime's `:meta' changes.")

(defvar etaf-runtime-focus-change-functions nil
  "Hook run with `(RUNTIME PREV-HOST-ID NEXT-HOST-ID)' when Host focus changes.")

(defvar etaf--in-presentation-mutation nil
  "Non-nil while applying or clearing Host presentation or overlay attachments.")

(defun etaf--forward-ebox-after-flush (buffer)
  "Forward BUFFER's Ebox flush to `etaf-runtime-after-flush-functions'."
  (when (and etaf-runtime-after-flush-functions
             (not etaf--in-presentation-mutation))
    (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
      (etaf--run-runtime-hooks 'etaf-runtime-after-flush-functions runtime))))

(add-hook 'ebox-after-flush-functions #'etaf--forward-ebox-after-flush)

(defun etaf--run-runtime-hooks (hook runtime &rest args)
  "Run HOOK functions with RUNTIME and ARGS, logging observer errors."
  (when (and hook (symbol-value hook))
    (dolist (fn (copy-sequence (symbol-value hook)))
      (when (functionp fn)
        (condition-case err
            (etaf--with-runtime-frame runtime
              (apply fn runtime args))
          (error (etaf--warn-error 'runtime-hook err)))))))

(defun etaf-current-runtime ()
  "Return the dynamically active Runtime, or nil outside a Runtime."
  (and etaf--current-frame (etaf--frame-runtime etaf--current-frame)))

(defun etaf-runtime-revision (runtime)
  "Return RUNTIME's committed revision number."
  (etaf-runtime-rev runtime))

(defun etaf--runtime-touch (runtime)
  "Queue RUNTIME for the next drain commit."
  (unless (etaf-runtime-dirty runtime)
    (setf (etaf-runtime-dirty runtime) t)
    (push runtime etaf--dirty-runtimes)))

(defun etaf--runtime-changed (runtime)
  "Record that RUNTIME's Ebox tree changed."
  (when runtime
    (setf (etaf-runtime-changed runtime) t)
    (unless etaf--in-presentation-mutation
      (setf (etaf-runtime-app-changed runtime) t))
    (etaf--runtime-touch runtime)))

;;;; Transactions
;;
;; A drain applies effects directly to retained segments and Ebox nodes.  The
;; transaction of the current drain journals every change to state that
;; existed before it, so a failed pre or render effect can restore exactly
;; what was committed.  The cost is proportional to the touched state.
;; Objects created by the transaction carry it in their `txn' slot and are
;; not journaled; on rollback they are released instead.  Cleanup of
;; committed resources waits until the transaction commits.

(etaf--defstruct (etaf--txn (:constructor etaf--txn-make) (:copier nil))
  "Undo journal of one drain's uncommitted work."
  undo cells created ran stopped installs instances deferred dirty)

(defvar etaf--txn nil
  "Transaction of the current drain, or nil outside a drain.")

(defvar etaf--parked-effects nil
  "Effects whose output a rollback discarded; they re-run with later work.")

(defvar etaf--retry-parked nil
  "Non-nil when the next drain must re-run parked effects.")

(defsubst etaf--jaset (obj offset value stamp)
  "Set slot OFFSET of record OBJ to VALUE, journaling the old value.
STAMP is the offset of OBJ's creating transaction, or nil."
  (let ((txn etaf--txn))
    (when (and txn (not (and stamp (eq (aref obj stamp) txn))))
      (push (cons obj (cons offset (aref obj offset))) (etaf--txn-undo txn))))
  (aset obj offset value))

(defmacro etaf--journal-setters (struct stamp &rest slots)
  "Journal `setf' of STRUCT's SLOTS (all slots when nil) in a transaction.
STAMP names the slot holding an object's creating transaction, or nil."
  (let ((stamp-offset (and stamp (cl-struct-slot-offset struct stamp))))
    `(progn
       ,@(mapcar
          (lambda (slot)
            (let ((offset (cl-struct-slot-offset struct slot)))
              `(gv-define-setter ,(intern (format "%s-%s" struct slot)) (value obj)
                 (list 'etaf--jaset obj ,offset value ,stamp-offset))))
          (or slots
              (delq stamp (mapcar #'car (cdr (cl-struct-slot-info struct)))))))))

(etaf--journal-setters etaf--seg txn)
(etaf--journal-setters etaf--host txn)
(etaf--journal-setters etaf--theme-watcher txn theme)
(etaf--journal-setters etaf--instance txn)
(etaf--journal-setters etaf-runtime nil
                       new-instances updated-instances retired-instances
                       root-dirty changed app-changed)

(defun etaf--journal (function)
  "Record FUNCTION to undo a change when the transaction rolls back."
  (when etaf--txn (push function (etaf--txn-undo etaf--txn))))

(defun etaf--jputhash (key value table)
  "Put KEY to VALUE in TABLE, journaling the old entry."
  (when etaf--txn
    (let ((old (gethash key table 'etaf--absent)))
      (push (if (eq old 'etaf--absent)
                (list 'remhash key table)
              (list 'puthash key old table))
            (etaf--txn-undo etaf--txn))))
  (puthash key value table))

(defun etaf--jremhash (key table)
  "Remove KEY from TABLE, journaling the old entry."
  (when etaf--txn
    (let ((old (gethash key table 'etaf--absent)))
      (unless (eq old 'etaf--absent)
        (push (list 'puthash key old table) (etaf--txn-undo etaf--txn)))))
  (remhash key table))

(defun etaf--cell-install (cell value)
  "Install VALUE in internal CELL and notify its observers, journaling it."
  (when etaf--txn
    (push (cons cell (etaf-ref-value cell)) (etaf--txn-cells etaf--txn)))
  (etaf--ref-install cell value)
  (etaf--notify cell 2))

(defun etaf--node-set-props (node props old)
  "Give NODE PROPS; OLD restores it on rollback."
  (when etaf--txn
    (push (list 'node-props node old) (etaf--txn-undo etaf--txn)))
  (ebox-node-set-props node props))

(defun etaf--node-set-text (node text old)
  "Give text NODE TEXT; OLD restores it on rollback."
  (when etaf--txn
    (push (list 'node-text node old) (etaf--txn-undo etaf--txn)))
  (ebox-node-set-text node text))

(defun etaf--node-insert (parent node index)
  "Insert NODE into PARENT at INDEX."
  (when etaf--txn
    (push (list 'node-remove node) (etaf--txn-undo etaf--txn)))
  (ebox-node-insert parent node index))

(defun etaf--node-remove (node)
  "Remove NODE from its parent."
  (when etaf--txn
    (let ((parent (ebox-node-parent node)) (index (ebox-node-index node)))
      (when parent
        (push (list 'node-insert parent node index) (etaf--txn-undo etaf--txn)))))
  (ebox-node-remove node))

(defun etaf--node-move (node index)
  "Move NODE to INDEX among its siblings."
  (when etaf--txn
    (push (list 'node-move node (ebox-node-index node))
          (etaf--txn-undo etaf--txn)))
  (ebox-node-move node index))

(defun etaf--lis-mark (targets parent start-idx end-idx)
  "Compute O(M log M) strict LIS over TARGETS in PARENT's [START-IDX, END-IDX).
Return `(IN-LIS . LIS-LEN)' where IN-LIS is a boolean vector of length M."
  (let* ((m (length targets))
         (tails (make-vector m 0))
         (tail-ti (make-vector m 0))
         (pred (make-vector m -1))
         (in-lis (make-vector m nil))
         (lis-len 0))
    (dotimes (i m)
      (let ((node (aref targets i)))
        (when (eq (ebox-node-parent node) parent)
          (let ((pos (ebox-node-index node)))
            (when (and (>= pos start-idx) (< pos end-idx))
              (let ((lo 0) (hi lis-len))
                (while (< lo hi)
                  (let ((mid (ash (+ lo hi) -1)))
                    (if (< (aref tails mid) pos)
                        (setq lo (1+ mid))
                      (setq hi mid))))
                (aset tails lo pos)
                (aset tail-ti lo i)
                (when (> lo 0)
                  (aset pred i (aref tail-ti (1- lo))))
                (when (= lo lis-len)
                  (setq lis-len (1+ lis-len)))))))))
    (when (> lis-len 0)
      (let ((cur (aref tail-ti (1- lis-len))))
        (while (>= cur 0)
          (aset in-lis cur t)
          (setq cur (aref pred cur)))))
    (cons in-lis lis-len)))

(defun etaf--place-node-before (parent node target-idx)
  "Place NODE into PARENT immediately before TARGET-IDX; return non-nil if moved."
  (let ((at (ebox-node-parent node)))
    (if (eq at parent)
        (let* ((cur (ebox-node-index node))
               (dest (if (< cur target-idx) (1- target-idx) target-idx)))
          (unless (= cur dest)
            (etaf--node-move node dest)
            t))
      (when at (etaf--node-remove node))
      (etaf--node-insert parent node target-idx)
      t)))

(defun etaf--txn-fresh-p (effect)
  "Return non-nil when EFFECT was created by the current transaction."
  (and etaf--txn (eq (etaf-effect-data effect) etaf--txn)))

(defun etaf--txn-defer (function)
  "Run FUNCTION when the transaction commits, or now outside one."
  (if etaf--txn
      (push function (etaf--txn-deferred etaf--txn))
    (funcall function)))

(defun etaf--txn-begin ()
  "Return a new transaction for the work after the last commit."
  (etaf--txn-make :ran (list nil)
                  :dirty (cons etaf--dirty-runtimes
                               (mapcar #'etaf-runtime-dirty etaf--dirty-runtimes))))

(defun etaf--txn-commit (txn)
  "Run TXN's deferred cleanup of replaced committed resources."
  (let ((etaf--txn nil))
    (dolist (function (reverse (etaf--txn-deferred txn)))
      (funcall function))))

(defun etaf--park (effect)
  "Keep EFFECT for a later retry."
  (when (etaf-effect-active effect)
    (setf (etaf-effect-state effect) 0)
    (unless (memq effect etaf--parked-effects)
      (push effect etaf--parked-effects))))

(defun etaf--txn-rollback (txn)
  "Restore everything TXN changed and release what it created."
  (let ((etaf--txn nil))
    (etaf--with-render-phase nil
      (dolist (entry (etaf--txn-undo txn))
        (cond
         ((functionp entry) (funcall entry))
         ((symbolp (car entry))
          (pcase (car entry)
            ('node-text (ebox-node-set-text (nth 1 entry) (nth 2 entry)))
            ('node-props (ebox-node-set-props (nth 1 entry) (nth 2 entry)))
            ('node-remove (ebox-node-remove (nth 1 entry)))
            ('node-insert (ebox-node-insert (nth 1 entry) (nth 2 entry) (nth 3 entry)))
            ('node-move (ebox-node-move (nth 1 entry) (nth 2 entry)))
            ('remhash (remhash (nth 1 entry) (nth 2 entry)))
            ('puthash (puthash (nth 1 entry) (nth 2 entry) (nth 3 entry)))))
         (t (aset (car entry) (cadr entry) (cddr entry)))))
      (dolist (effect (etaf--txn-created txn))
        (etaf-reactive-effect-stop effect t))
      (dolist (entry (etaf--txn-installs txn))
        (when-let* ((cleanup (cddr (cdr entry))))
          (condition-case err
              (if (car entry)
                  (etaf--with-runtime-frame (car entry) (etaf-untracked (funcall cleanup)))
                (etaf-untracked (funcall cleanup)))
            (error (etaf--warn-error 'txn-rollback err)))))
      (dolist (inst (etaf--txn-instances txn))
        (when-let* ((scope (etaf--instance-scope inst))) (etaf-scope-stop scope)))
      (dolist (entry (etaf--txn-stopped txn))
        (let ((effect (car entry)) (deps (cdr entry)))
          (unless (etaf-effect-active effect)
            (setf (etaf-effect-active effect) t)
            (when deps (etaf--set-deps effect deps nil))
            (etaf--park effect))))
      ;; Post effects observed committed output; only earlier phases re-run.
      (dolist (effect (car (etaf--txn-ran txn)))
        (when (< (etaf-effect-phase effect) 2) (etaf--park effect)))
      (let (cells)
        (dolist (entry (etaf--txn-cells txn))
          (etaf--ref-install (car entry) (cdr entry))
          (push (car entry) cells))
        (dolist (cell cells) (etaf--notify cell 2)))
      ;; Work queued by restored cells waits with parked effects;
      ;; discard phase-2 post watchers for the rolled-back render.
      (dotimes (phase 2)
        (dolist (effect (aref etaf--queues phase)) (etaf--park effect))
        (aset etaf--queues phase nil))
      (dolist (effect (aref etaf--queues 2)) (setf (etaf-effect-state effect) 0))
      (aset etaf--queues 2 nil)
      (dolist (runtime etaf--dirty-runtimes)
        (setf (etaf-runtime-dirty runtime) nil))
      (let ((dirty (etaf--txn-dirty txn)))
        (setq etaf--dirty-runtimes (car dirty))
        (cl-loop for runtime in (car dirty) for flag in (cdr dirty)
                 do (setf (etaf-runtime-dirty runtime) flag))))))

(defun etaf--requeue-parked ()
  "Queue the parked effects to run again."
  (let ((parked (nreverse etaf--parked-effects)))
    (setq etaf--parked-effects nil)
    (dolist (effect parked)
      (when (etaf-effect-active effect)
        (let ((old (etaf-effect-state effect)))
          (setf (etaf-effect-state effect) 2)
          (when (= old 0) (etaf--enqueue effect)))))))

;;;; Component setup accessors

(defun etaf--require-setup (operation)
  "Signal unless a mounted Component's setup is running for OPERATION."
  (let ((frame etaf--current-frame))
    (unless (and frame
                 (eq (etaf--frame-component-phase frame) 'setup)
                 (etaf--instance-p (etaf--frame-instance frame))
                 (etaf--frame-runtime frame))
      (etaf--component-definition-error "%s requires Component setup" operation))
    (etaf--frame-instance frame)))

;;;###autoload
(defun etaf-prop (name)
  "Return the current Component's read-only reactive input NAME.
Call during setup, then read the result with `etaf-value' inside computed
getters, watchers or View expressions.  NAME is a declared prop symbol or
keyword; defaults are included.  A plain prop variable is a snapshot taken
when setup ran, while this source follows later inputs."
  (let* ((inst (etaf--require-setup "etaf-prop"))
         (key (and (symbolp name) (etaf--component-prop-key name)))
         (index (cl-position key (etaf--component-spec-prop-keys
                                  (etaf--instance-spec inst)))))
    (unless index
      (etaf--component-definition-error
       "Component %S has no declared prop %S"
       (etaf--component-spec-name (etaf--instance-spec inst)) name))
    (aref (etaf--instance-cells inst) (1+ index))))

;;;###autoload
(defun etaf-local-ref (name)
  "Return an instance-local Host reference named NAME during Component setup.
NAME is a non-nil symbol or string.  Equal names in one instance return the
same opaque reference; different instances never share it.  Pass it to a
Host's `:ref' and to Host query, focus or event APIs."
  (let ((inst (etaf--require-setup "etaf-local-ref")))
    (unless (and name (or (symbolp name) (stringp name)))
      (etaf--component-definition-error
       "Local reference name must be a non-nil symbol or string: %S" name))
    (or (cdr (assoc name (etaf--instance-local-refs inst)))
        (let ((ref (make-symbol (format "etaf-local-%s" name))))
          (push (cons (if (stringp name) (copy-sequence name) name) ref)
                (etaf--instance-local-refs inst))
          ref))))

(defun etaf--push-hook (callback slot operation)
  "Add CALLBACK to the setup instance's lifecycle SLOT for OPERATION."
  (unless (functionp callback)
    (signal 'wrong-type-argument (list 'functionp callback)))
  (let ((frame etaf--current-frame))
    (unless (and frame
                 (eq (etaf--frame-component-phase frame) 'setup)
                 (etaf--instance-p (etaf--frame-instance frame)))
      (error "%s requires Component setup" operation))
    (let ((inst (etaf--frame-instance frame)))
      (pcase slot
        ('mounted (push callback (etaf--instance-mounted-hooks inst)))
        ('updated (push callback (etaf--instance-updated-hooks inst)))
        ('unmounted (push callback (etaf--instance-unmounted-hooks inst))))))
  callback)

;;;###autoload
(defun etaf-on-mounted (callback)
  "Run CALLBACK after the current Component first appears on screen."
  (etaf--push-hook callback 'mounted "etaf-on-mounted"))

;;;###autoload
(defun etaf-on-updated (callback)
  "Run CALLBACK after a commit in which the current Component re-rendered."
  (etaf--push-hook callback 'updated "etaf-on-updated"))

;;;###autoload
(defun etaf-on-unmounted (callback)
  "Run CALLBACK after the current Component leaves the screen."
  (etaf--push-hook callback 'unmounted "etaf-on-unmounted"))

;;;; Key property validation and Behavior lifecycle

(defvar etaf-key-standard-actions
  '((:refresh . "g")
    (:theme   . "T")
    (:search  . "/")
    (:close   . "q")
    (:palette . ":")
    (:actions . "."))
  "Default key sequences for semantic action slots in `etaf-define-keymap'.")

(defun etaf--keys-event (key)
  "Return the event vector of KEY, a `kbd' string or a key vector."
  (vconcat (if (stringp key) (kbd key) key)))

(defun etaf--keys-prefix-p (prefix sequence)
  "Return non-nil when PREFIX is a proper prefix of SEQUENCE."
  (and (< (length prefix) (length sequence))
       (equal prefix (substring sequence 0 (length prefix)))))

(defun etaf--keys-reserved-events ()
  "Return non-printable interrupt events reserved against extension/input maps."
  (list [escape] [?\C-g]))

(defun etaf--keys-validate-entry-shape (entry)
  "Validate shape of one `:keys' ENTRY."
  (unless (and (proper-list-p entry) (<= 2 (length entry) 4)
               (or (stringp (car entry))
                   (vectorp (car entry))
                   (keywordp (car entry)))
               (functionp (nth 1 entry))
               (or (null (nth 2 entry)) (stringp (nth 2 entry)))
               (or (< (length entry) 4)
                   (null (nth 3 entry))
                   (symbolp (nth 3 entry))
                   (stringp (nth 3 entry))))
    (signal 'etaf-renderer-error
            (list (format ":keys entry must be (KEY COMMAND [LABEL [REF]]): %S"
                          entry)))))

(defun etaf--keys-validate (keys)
  "Validate legacy Host `:keys' list KEYS."
  (unless (proper-list-p keys)
    (signal 'etaf-renderer-error
            (list ":keys must be a list of (KEY COMMAND [LABEL])")))
  (let ((reserved (etaf--keys-reserved-events))
        seen seen-slots)
    (dolist (entry keys)
      (etaf--keys-validate-entry-shape entry)
      (let* ((raw-key (car entry))
             (eff-key (if (keywordp raw-key)
                          (progn
                            (when (memq raw-key seen-slots)
                              (signal 'etaf-renderer-error
                                      (list (format ":keys duplicate slot %S"
                                                    raw-key))))
                            (push raw-key seen-slots)
                            (cdr (assq raw-key etaf-key-standard-actions)))
                        raw-key)))
        (when (or (not (keywordp raw-key)) eff-key)
          (let ((events (etaf--keys-event eff-key)))
            (when (= (length events) 0)
              (signal 'etaf-renderer-error
                      (list (format ":keys entry binds no key: %S" entry))))
            (when (member (vector (aref events 0)) reserved)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s binds a reserved key"
                                    (key-description events)))))
            (when (member events seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys binds duplicate key %s in same scope"
                                    (key-description events)))))
            (when (cl-some (lambda (other)
                             (or (etaf--keys-prefix-p other events)
                                 (etaf--keys-prefix-p events other)))
                           seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s conflicts with a prefix"
                                    (key-description events)))))
            (push events seen))))))
  keys)

(defun etaf--value-same-p (left right)
  "Return non-nil when LEFT and RIGHT are the same View input.
Reactive sources and functions compare by identity, conses recursively and
other values with `equal'."
  (cond
   ((or (etaf-ref-p left) (etaf-computed-p left) (functionp left)
        (etaf--expr-p left))
    (eq left right))
   ((consp left)
    (and (consp right)
         (etaf--value-same-p (car left) (car right))
         (etaf--value-same-p (cdr left) (cdr right))))
   (t (equal left right))))

(defun etaf--behavior-same-p (left right)
  "Return non-nil when Behavior specs LEFT and RIGHT install the same thing."
  (and (eq (etaf-behavior-spec-name left) (etaf-behavior-spec-name right))
       (eq (etaf-behavior-spec-install left) (etaf-behavior-spec-install right))
       (etaf--value-same-p (etaf-behavior-spec-attributes left)
                           (etaf-behavior-spec-attributes right))))

(defun etaf--behavior-cleanup (runtime states)
  "Run the cleanups of Behavior STATES, recording failures on RUNTIME.
States installed by the current transaction are cleaned now; committed
states are cleaned when the transaction commits."
  (when etaf--txn
    (let ((fresh (etaf--txn-installs etaf--txn)) now later)
      (dolist (state states)
        (if-let* ((hit (rassq state fresh)))
            (progn (setq fresh (delq hit fresh)) (push state now))
          (push state later)))
      (setf (etaf--txn-installs etaf--txn) fresh)
      (when later
        (setq later (nreverse later))
        (etaf--txn-defer (lambda () (etaf--behavior-cleanup runtime later))))
      (setq states (nreverse now))))
  (dolist (state states)
    (when-let* ((cleanup (cddr state)))
      (condition-case err
          (etaf--with-runtime-frame runtime
            (etaf-untracked (funcall cleanup)))
        ((error quit)
         (etaf--warn-error 'behavior-cleanup err)
         (push err (etaf-runtime-errors runtime)))))))

(defun etaf--behavior-install (runtime spec props ref)
  "Install Behavior SPEC for Host PROPS with REF; return its cleanup."
  (when-let* ((install (etaf-behavior-spec-install spec)))
    (etaf--with-runtime-frame runtime
      (let* ((etaf--current-behavior-context
              (etaf--behavior-context-create
               :runtime runtime :host-props (etaf--plist-set props :ref ref)))
             (cleanup (etaf-untracked (funcall install))))
        (unless (or (null cleanup) (functionp cleanup))
          (signal 'etaf-behavior-error
                  (list (format "Behavior %S installer must return cleanup"
                                (etaf-behavior-spec-name spec)))))
        cleanup))))

(defconst etaf--key-relevant-props
  '(:keymap :keys :pane :region :focus-scope :focus-group :disabled
    :on-dismiss :on-direction :role :aria-label :help)
  "Host properties that can change composed navigation keymap scopes.")

(defun etaf--key-relevant-props-p (props)
  "Return non-nil when PROPS carry any property affecting keymaps or cues."
  (cl-loop for (key value) on props by #'cddr
           thereis (and value (memq key etaf--key-relevant-props))))

(defun etaf--host-sync-index (table ref seg present-p)
  "Keep REF mapped to SEG in TABLE iff PRESENT-P is non-nil."
  (if present-p
      (unless (eq (gethash ref table) seg) (etaf--jputhash ref seg table))
    (when (and (> (hash-table-count table) 0) (eq (gethash ref table) seg))
      (etaf--jremhash ref table))))

(defun etaf--host-unregister (runtime host)
  "Remove HOST's registered reference from RUNTIME."
  (when-let* ((ref (etaf--host-reg host)))
    (let* ((hosts (etaf-runtime-hosts runtime))
           (seg (gethash ref hosts)))
      (when (and seg (eq (etaf--seg-data seg) host))
        (etaf--jremhash ref hosts)
        (dolist (key '(pane-hosts key-hosts))
          (when-let* ((table (etaf-runtime-ext-get runtime key)))
            (when (and (> (hash-table-count table) 0) (gethash ref table))
              (etaf--jremhash ref table))))))
    (when (etaf--host-key-rel host)
      (setf (etaf--host-key-rel host) nil)
      (cl-incf (etaf-runtime-key-ext-rev runtime)))
    (setf (etaf--host-reg host) nil)))

(provide 'etaf-txn)
;;; etaf-txn.el ends here
