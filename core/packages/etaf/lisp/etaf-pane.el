;;; etaf-pane.el --- Named workspace panes, active pane memory and Tab cycling -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A workspace Host declares `:pane', a plist identifying a major functional
;; pane (typically 1 to 3 per screen, such as a sidebar, main list/grid, or
;; detail sheet):
;;   - `:id'       : required non-nil symbol identifying the pane
;;   - `:label'    : human-readable pane title for `?' help and `:' palette
;;   - `:keymap'   : optional static native Emacs keymap (or keymap symbol)
;;                   active while this pane owns focus
;;   - `:enter'    : optional default entry Host ref inside the pane
;;   - `:on-enter' : optional zero-argument callback run when cycling into it
;;
;; Legacy `:region' plists are accepted quietly as passive pane declarations
;; during package migration (ignoring obsolete `:direct', `:key',
;; `:number-mode', `:neighbors' and `:auto-edit' fields so zero single-letter
;; or digit keys are hijacked).

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-runtime)
(require 'etaf-events)
(require 'etaf-keys)

(defconst etaf--pane-allowed-keys
  '(:id :label :keymap :enter :on-enter
    ;; Legacy `:region' fields accepted silently during app migration:
    :key :direct :number-mode :neighbors :auto-edit)
  "Allowed properties of a `:pane' (or legacy `:region') declaration.")

(defvar etaf--pane-memory (make-hash-table :test #'eq :weakness 'key)
  "Weak map: Runtime -> hash-table mapping pane `:id' to last focused Host ref.")

(defun etaf--pane-keymap-p (value)
  "Return non-nil when VALUE is nil, a keymap, or a symbol naming one."
  (or (null value)
      (keymapp value)
      (and (symbolp value)
           (or (not (boundp value))
               (null (symbol-value value))
               (keymapp (symbol-value value))))))

(defun etaf--pane-resolve-keymap (value)
  "Resolve `:pane' `:keymap' VALUE to a live keymap or nil."
  (cond
   ((keymapp value) value)
   ((and (symbolp value) value (boundp value) (keymapp (symbol-value value)))
    (symbol-value value))
   (t nil)))

(defun etaf--pane-validate (pane)
  "Validate PANE as a `:pane' (or legacy `:region') plist and return PANE."
  (when pane
    (unless (and (proper-list-p pane) (cl-evenp (length pane)))
      (signal 'etaf-renderer-error
              (list ":pane must be a property plist with an :id")))
    (let ((rest pane))
      (while rest
        (let ((prop (pop rest))
              (val (pop rest)))
          (unless (memq prop etaf--pane-allowed-keys)
            (signal 'etaf-renderer-error
                    (list (format "Unknown :pane property %S" prop))))
          (pcase prop
            (:id
             (unless (and (symbolp val) val)
               (signal 'etaf-renderer-error
                       (list ":pane :id must be a non-nil symbol"))))
            (:label
             (unless (or (null val) (stringp val))
               (signal 'etaf-renderer-error
                       (list ":pane :label must be a string or nil"))))
            (:keymap
             (unless (etaf--pane-keymap-p val)
               (signal 'etaf-renderer-error
                       (list ":pane :keymap must be a keymap, keymap symbol or nil"))))
            (:enter
             (unless (or (null val) (symbolp val) (stringp val))
               (signal 'etaf-renderer-error
                       (list ":pane :enter must be a Host reference or nil"))))
            (:on-enter
             (unless (or (null val) (functionp val))
               (signal 'etaf-renderer-error
                       (list ":pane :on-enter must be a function or nil"))))))))
    (unless (plist-get pane :id)
      (signal 'etaf-renderer-error (list ":pane requires a non-nil :id"))))
  pane)

(defun etaf--pane-props (runtime ref)
  "Return committed semantic props of Host REF in RUNTIME."
  (etaf-runtime-host-props-for runtime ref))

(defun etaf--pane-label (pane)
  "Return display label string for PANE plist."
  (let ((lbl (plist-get pane :label)))
    (if (and (stringp lbl) (not (string-empty-p lbl)))
        lbl
      (symbol-name (plist-get pane :id)))))

(defun etaf--pane-contains-p (runtime ancestor-ref ref)
  "Return non-nil when ANCESTOR-REF equals or encloses REF in RUNTIME."
  (and ancestor-ref ref
       (or (equal ancestor-ref ref)
           (and (member ancestor-ref
                        (etaf-runtime-host-ancestor-refs runtime ref))
                t))))

(defun etaf--pane-ancestor-boundary (runtime ref)
  "Return nearest enclosing `:focus-scope' (`local' or `modal') ref of REF."
  (cl-find-if (lambda (anc) (etaf-keys-boundary-p runtime anc))
              (cons ref (etaf-runtime-host-ancestor-refs runtime ref))))

(defun etaf--panes-collect (runtime)
  "Return committed panes in RUNTIME in document order as plists.
Each plist carries `:ref', `:native-p' (non-nil when declared with `:pane'),
`:parent' (nearest enclosing pane ref or nil), and the declared fields."
  (let ((table (etaf-runtime-ext-get runtime 'pane-hosts)))
    (when (and table (> (hash-table-count table) 0))
      (let ((decls (make-hash-table :test #'equal))
            (native (make-hash-table :test #'equal))
            refs)
        (dolist (ref (etaf-runtime-sorted-host-refs runtime table))
          (let* ((props (etaf-runtime-host-props-for runtime ref))
                 (pdecl (plist-get props :pane))
                 (decl (or pdecl (plist-get props :region))))
            (when decl
              (puthash ref decl decls)
              (when pdecl (puthash ref t native))
              (push ref refs))))
        (setq refs (nreverse refs))
        (mapcar
         (lambda (ref)
           (let ((parent (cl-find-if (lambda (anc) (gethash anc decls))
                                     (etaf-runtime-host-ancestor-refs runtime ref))))
             (append (list :ref ref
                           :native-p (gethash ref native)
                           :parent parent)
                     (gethash ref decls))))
         refs)))))

(defun etaf--pane-visible-p (runtime pane)
  "Return non-nil when PANE is mounted, enabled, and has positive geometry."
  (let* ((ref (plist-get pane :ref))
         (props (etaf--pane-props runtime ref))
         (node (and (not (plist-get props :disabled))
                    (etaf-runtime-host-node runtime ref)))
         (geo (and node (ebox-node-geometry node))))
    (and node
         (or (null geo)
             (and (> (or (plist-get geo :width) 1) 0)
                  (> (or (plist-get geo :height) 1) 0))))))

(defun etaf--panes-in-scope (runtime &optional from)
  "Return visible panes inside RUNTIME's active focus boundary."
  (let* ((all (etaf--panes-collect runtime))
         (chain (and all (etaf-keys-chain runtime from)))
         (top (car (last chain)))
         (boundary (and top (etaf-keys-boundary-p runtime top) top)))
    (when all
      (let ((seen-ids nil)
            (out nil))
        (dolist (pane all)
          (let ((ref (plist-get pane :ref))
                (id (plist-get pane :id)))
            (when (and (not (memq id seen-ids))
                       (etaf--pane-visible-p runtime pane)
                       (if boundary
                           (and (etaf--pane-contains-p runtime boundary ref)
                                (equal (etaf--pane-ancestor-boundary runtime ref)
                                       boundary))
                         (null (etaf--pane-ancestor-boundary runtime ref))))
              (push id seen-ids)
              (push pane out))))
        (nreverse out)))))

(defun etaf--pane-containing (runtime panes ref)
  "Return the innermost pane in PANES enclosing Host REF in RUNTIME, or nil."
  (when (and panes ref)
    (let ((lineage (cons ref (etaf-runtime-host-ancestor-refs runtime ref))))
      (catch 'hit
        (dolist (cand lineage)
          (dolist (pane panes)
            (when (equal (plist-get pane :ref) cand)
              (throw 'hit pane))))
        nil))))

(defun etaf--pane-current (runtime &optional panes from)
  "Return the active pane plist in RUNTIME's current scope, or nil."
  (let* ((scope-panes (or panes (etaf--panes-in-scope runtime from)))
         (focus-ref (or from (car (etaf-keys-chain runtime))))
         (by-focus (and focus-ref
                        (etaf--pane-containing runtime scope-panes focus-ref)))
         (saved-id (etaf-runtime-ext-get runtime 'active-pane)))
    (or by-focus
        (and saved-id
             (cl-find saved-id scope-panes
                      :key (lambda (p) (plist-get p :id))))
        (car scope-panes))))

(defun etaf--pane-memory-table (runtime)
  "Return or create RUNTIME's per-pane remembered focus table."
  (or (gethash runtime etaf--pane-memory)
      (puthash runtime (make-hash-table :test #'eq) etaf--pane-memory)))

(defun etaf--pane-note-focus (runtime ref)
  "Record Host REF inside every enclosing pane in RUNTIME's memory.
Sets RUNTIME's active pane to the innermost enclosing pane in scope."
  (when (and runtime ref (etaf-runtime-mounted-p runtime))
    (let* ((mem (etaf--pane-memory-table runtime))
           (lineage (cons ref (etaf-runtime-host-ancestor-refs runtime ref)))
           (table (etaf-runtime-ext-get runtime 'pane-hosts)))
      (when (and table (> (hash-table-count table) 0))
        (dolist (anc lineage)
          (when (gethash anc table)
            (when-let* ((props (etaf-runtime-host-props-for runtime anc))
                        ((not (plist-get props :disabled)))
                        (decl (or (plist-get props :pane)
                                  (plist-get props :region)))
                        (id (plist-get decl :id)))
              (puthash id ref mem)))))
      (when-let* ((panes (etaf--panes-in-scope runtime ref))
                  (pane (etaf--pane-containing runtime panes ref))
                  (id (plist-get pane :id)))
        (puthash id ref mem)
        (unless (eq (etaf-runtime-ext-get runtime 'active-pane) id)
          (etaf-runtime-ext-put runtime 'active-pane id)
          (cl-incf (etaf-runtime-key-ext-rev runtime)))))))

(defun etaf--pane-usable-ref-p (runtime pane ref)
  "Return non-nil when Host REF is live, enabled, and inside PANE."
  (when (and ref (etaf--pane-contains-p runtime (plist-get pane :ref) ref))
    (let ((props (etaf--pane-props runtime ref))
          (node (etaf-runtime-host-node runtime ref)))
      (and node
           (not (plist-get props :disabled))
           (integerp (ebox-node-position node))))))

(defun etaf--pane-focus-record (runtime pane)
  "Move focus/point into PANE on RUNTIME and return the focused Host ref."
  (let* ((id (plist-get pane :id))
         (pane-ref (plist-get pane :ref))
         (remembered (gethash id (etaf--pane-memory-table runtime)))
         (declared (plist-get pane :enter))
         (on-enter (plist-get pane :on-enter))
         (buf (etaf-runtime-buffer runtime))
         (pane-node (etaf-runtime-host-node runtime pane-ref))
         (target
          (cond
           ((etaf--pane-usable-ref-p runtime pane remembered) remembered)
           ((etaf--pane-usable-ref-p runtime pane declared) declared)
           (pane-node
            (let ((stop (cl-find-if
                         (lambda (n)
                           (or (eq n pane-node)
                               (ebox-node-ancestor-p pane-node n)))
                         (ebox-focus-stops buf))))
              (if stop
                  (etaf-runtime-node-host-ref runtime stop)
                pane-ref))))))
    (unless (and target (etaf-runtime-host-node runtime target))
      (signal 'etaf-event-error
              (list (format "Pane %S has no focusable entry" id))))
    (unless (eq (etaf-runtime-ext-get runtime 'active-pane) id)
      (etaf-runtime-ext-put runtime 'active-pane id)
      (cl-incf (etaf-runtime-key-ext-rev runtime)))
    (puthash id target (etaf--pane-memory-table runtime))
    (etaf-focus runtime target)
    (when (functionp on-enter)
      (funcall on-enter))
    (etaf-keys-sync runtime)
    (or (etaf-focused-host-ref runtime) target)))

;;;###autoload
(defun etaf-active-pane (&optional runtime)
  "Return the active `:pane' `:id' symbol in mounted RUNTIME, or nil."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when-let* ((pane (etaf--pane-current runtime)))
    (plist-get pane :id)))

;;;###autoload
(defun etaf-pane-focus (pane-id &optional runtime)
  "Focus PANE-ID's effective entry in mounted RUNTIME and return its Host ref."
  (interactive
   (let* ((rt (etaf-runtime-require-mounted))
          (panes (etaf--panes-in-scope rt))
          (names (mapcar (lambda (p) (symbol-name (plist-get p :id))) panes)))
     (unless names (user-error "No panes declared in current scope"))
     (list (intern (completing-read "Pane: " names nil t)) rt)))
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let* ((panes (etaf--panes-collect runtime))
         (pane (cl-find pane-id panes :key (lambda (p) (plist-get p :id))))
         (chain (etaf-keys-chain runtime))
         (top (car (last chain)))
         (modal (and top
                     (eq (plist-get (etaf--pane-props runtime top) :focus-scope)
                         'modal)
                     top)))
    (unless (and pane
                 (etaf--pane-visible-p runtime pane)
                 (or (null modal)
                     (etaf--pane-contains-p runtime modal (plist-get pane :ref))))
      (signal 'etaf-event-error (list (format "Unknown or hidden pane %S" pane-id))))
    (etaf--pane-focus-record runtime pane)))

(defun etaf--pane-cycle (runtime delta)
  "Step DELTA (`1' or `-1') across visible panes in RUNTIME's current scope."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (let ((panes (cl-remove-if-not
                (lambda (p) (null (plist-get p :parent)))
                (etaf--panes-in-scope runtime))))
    (when (null panes)
      (user-error "No panes in active scope"))
    (let* ((cur (etaf--pane-current runtime panes))
           (cur-top (if (and cur (plist-get cur :parent))
                        (cl-find (plist-get cur :parent) panes
                                 :key (lambda (p) (plist-get p :ref))
                                 :test #'equal)
                      cur))
           (len (length panes))
           (idx (or (and cur-top (cl-position cur-top panes :test #'eq)) 0))
           (next (nth (mod (+ idx delta) len) panes)))
      (etaf--pane-focus-record runtime next))))

;;;###autoload
(defun etaf-pane-next (&optional runtime)
  "Cycle focus to the next visible workspace `:pane' in mounted RUNTIME."
  (interactive)
  (etaf--pane-cycle runtime 1))

;;;###autoload
(defun etaf-pane-previous (&optional runtime)
  "Cycle focus to the previous visible workspace `:pane' in mounted RUNTIME."
  (interactive)
  (etaf--pane-cycle runtime -1))

(defun etaf--pane-provider (runtime)
  "Return pane scope info plist for `etaf-keys-pane-provider-function'."
  (let* ((all (etaf--panes-collect runtime))
         (panes (and all (etaf--panes-in-scope runtime)))
         (active (and panes (etaf--pane-current runtime panes))))
    (list :all-panes all :panes panes :active-pane active)))

(defun etaf--pane-cycle-if-multi (runtime delta)
  "Cycle workspace `:pane' containers by DELTA when 2+ native panes exist."
  (let ((native-panes
         (cl-remove-if-not
          (lambda (p)
            (and (plist-get p :native-p) (null (plist-get p :parent))))
          (etaf--panes-in-scope runtime))))
    (when (>= (length native-panes) 2)
      (etaf--pane-cycle runtime delta)
      t)))

(defun etaf--pane-unmount (runtime)
  "Clear active pane state when RUNTIME unmounts."
  (etaf-runtime-ext-rem runtime 'active-pane))

(setq etaf-keys-pane-provider-function #'etaf--pane-provider)
(setq etaf-keys-pane-cycle-function #'etaf--pane-cycle-if-multi)
(add-hook 'etaf-keys-pane-focus-hook #'etaf--pane-note-focus)
(add-hook 'etaf-runtime-unmount-functions #'etaf--pane-unmount)

(provide 'etaf-pane)
;;; etaf-pane.el ends here
