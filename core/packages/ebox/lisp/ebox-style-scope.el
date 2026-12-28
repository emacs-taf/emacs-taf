;;; ebox-style-scope.el --- Shared ECSS style scopes and locality analysis -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Immutable shared Ebox style scopes, compiled stylesheet caching, selector
;; locality classification (`local', `ancestor', `structural'), `#id' and
;; `[attr]' selector feature extraction, and per-root mounted `ecss-scope'
;; memoization.

;;; Code:

(require 'cl-lib)
(require 'ecss)
(require 'ebox-style)

(cl-defstruct (ebox-style-scope (:constructor ebox-style--make-scope)
                                (:copier nil))
  "Shared author scope: a stable membership identity and one rule snapshot."
  identity stylesheet rules origin locality explicit-inherit
  uses-id uses-hover used-attrs mounted)

(defconst ebox-style--inherit-values
  (list (ecss-wide-value 'inherit) (ecss-important (ecss-wide-value 'inherit)))
  "Declaration values that copy a parent value explicitly.")

(defconst ebox-style--structural-pseudos
  '("first-child" "last-child" "only-child" "empty" "root"
    "first-of-type" "last-of-type" "only-of-type")
  "Nonfunctional pseudo-classes that depend on tree or sibling structure.")

(defvar ebox-style--stylesheet-inherit-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping compiled `ecss-stylesheet' objects to explicit-inherit flag.")

(defvar ebox-style--stylesheet-locality-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping compiled `ecss-stylesheet' objects to locality symbol.")

(defvar ebox-style--stylesheet-features-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping `ecss-stylesheet' to `(USES-ID . USED-ATTRS)'.")

(defvar ebox-style--stylesheet-hover-cache
  (make-hash-table :test #'eq :weakness 'key)
  "Weak cache mapping `ecss-stylesheet' to `:hover' selector usage flag.")

(defvar ebox-style--stylesheets (make-hash-table :test 'equal)
  "Compiled stylesheets keyed by (ORIGIN . RULES).")

(defun ebox-style--decls-explicit-inherit-p (declarations)
  "Return non-nil when canonical DECLARATIONS contain an explicit `inherit'."
  (cl-loop for (_property value) on declarations by #'cddr
           thereis (and (ecss-declaration-value-tagged-p value)
                        (member value ebox-style--inherit-values))))

(defun ebox-style--stylesheet-explicit-inherit-p (stylesheet)
  "Return non-nil when STYLESHEET contains any rule with explicit `inherit'."
  (and stylesheet
       (gethash stylesheet ebox-style--stylesheet-inherit-cache)))

(defun ebox-style--selector-uses-key-attr-p (selector)
  "Return non-nil when validated SELECTOR inspects `[key=...]'."
  (and (consp selector)
       (if (eq (car selector) :attr)
           (equal (nth 1 selector) "key")
         (cl-some #'ebox-style--selector-uses-key-attr-p (cdr selector)))))

(defun ebox-style--selector-ancestor-only-p (selector)
  "Return non-nil when validated SELECTOR reads only subject and ancestors.
Rejects sibling combinators (`+', `~'), `:has', `:anchor', structural or
positional pseudo-classes, and `[key=...]' attribute selectors."
  (and (consp selector)
       (pcase (car selector)
         ((or :universal :type :id :class :scope-root) t)
         (:attr (not (equal (nth 1 selector) "key")))
         (:state
          (let ((state (nth 1 selector)))
            (if (consp state)
                (not (null (member (car state) '("lang" "dir"))))
              (not (member state ebox-style--structural-pseudos)))))
         ((or :and :list :is :where :not)
          (cl-every #'ebox-style--selector-ancestor-only-p (cdr selector)))
         ((or :descendant :child)
          (and (ebox-style--selector-ancestor-only-p (nth 1 selector))
               (ebox-style--selector-ancestor-only-p (nth 2 selector))))
         (_ nil))))

(defun ebox-style--selector-uses-metadata-pseudo-p (selector)
  "Return non-nil when validated SELECTOR inspects inherited `:lang' or `:dir'."
  (and (consp selector)
       (if (eq (car selector) :state)
           (and (consp (nth 1 selector))
                (not (null (member (car (nth 1 selector)) '("lang" "dir")))))
         (cl-some #'ebox-style--selector-uses-metadata-pseudo-p
                  (cdr selector)))))

(defun ebox-style--selector-collect-features (selector box)
  "Record `#id' and `[attr]' names read by SELECTOR into `(USES-ID . ATTRS)' BOX."
  (when (consp selector)
    (pcase (car selector)
      (:id (setcar box t))
      (:attr
       (let ((name (nth 1 selector)))
         (when (equal name "id")
           (setcar box t))
         (when (and (stringp name) (not (member name (cdr box))))
           (setcdr box (cons name (cdr box))))))
      (:state
       (when (and (consp (nth 1 selector))
                  (member (car (nth 1 selector)) '("lang" "dir")))
         (let ((name (car (nth 1 selector))))
           (unless (member name (cdr box))
             (setcdr box (cons name (cdr box)))))))
      (_
       (dolist (sub (cdr selector))
         (when (consp sub)
           (ebox-style--selector-collect-features sub box)))))))

(defun ebox-style--selector-uses-hover-p (selector)
  "Return non-nil when validated SELECTOR inspects `:hover'."
  (and (consp selector)
       (if (eq (car selector) :state)
           (equal (nth 1 selector) "hover")
         (cl-some #'ebox-style--selector-uses-hover-p (cdr selector)))))

(defun ebox-style--stylesheet-uses-hover-p (stylesheet)
  "Return non-nil when STYLESHEET contains any rule matching `:hover'."
  (let ((cached (gethash stylesheet ebox-style--stylesheet-hover-cache 'unset)))
    (if (not (eq cached 'unset))
        cached
      (let ((found nil)
            (rules (ecss-stylesheet-rules stylesheet)))
        (while (and rules (not found))
          (let ((rule (car rules)))
            (when (or (ebox-style--selector-uses-hover-p (ecss-rule-selector rule))
                      (when-let* ((sc (ecss-rule-scope rule)))
                        (ebox-style--selector-uses-hover-p sc)))
              (setq found t)))
          (setq rules (cdr rules)))
        (puthash stylesheet found ebox-style--stylesheet-hover-cache)))))

(defun ebox-style--stylesheet-features (stylesheet)
  "Return cached `(USES-ID . USED-ATTRS)' pair for STYLESHEET."
  (or (gethash stylesheet ebox-style--stylesheet-features-cache)
      (let ((box (cons nil nil)))
        (dolist (rule (ecss-stylesheet-rules stylesheet))
          (ebox-style--selector-collect-features (ecss-rule-selector rule) box)
          (when-let* ((sc (ecss-rule-scope rule)))
            (ebox-style--selector-collect-features sc box)))
        (setcdr box (nreverse (cdr box)))
        (puthash stylesheet box ebox-style--stylesheet-features-cache))))

(defun ebox-style--stylesheet-locality (stylesheet)
  "Return `'local', `'ancestor', or `'structural' for STYLESHEET."
  (or (gethash stylesheet ebox-style--stylesheet-locality-cache)
      (let ((rules (ecss-stylesheet-rules stylesheet))
            (all-local t)
            (all-ancestor t))
        (dolist (rule rules)
          (let ((sel (ecss-rule-selector rule))
                (sc (ecss-rule-scope rule)))
            (when (or sc
                      (ebox-style--selector-uses-key-attr-p sel)
                      (ebox-style--selector-uses-metadata-pseudo-p sel)
                      (not (ecss-selector-subject-local-p sel t)))
              (setq all-local nil))
            (unless (and (ebox-style--selector-ancestor-only-p sel)
                         (or (null sc)
                             (ebox-style--selector-ancestor-only-p sc)))
              (setq all-local nil
                    all-ancestor nil))))
        (puthash stylesheet
                 (cond (all-local 'local)
                       (all-ancestor 'ancestor)
                       (t 'structural))
                 ebox-style--stylesheet-locality-cache))))

(defun ebox-style--scope-sync (scope)
  "Ensure cached flags and weak mount table on SCOPE match its stylesheet."
  (let* ((sheet (ebox-style-scope-stylesheet scope))
         (cell (ebox-style-scope-mounted scope)))
    (if (and cell (eq (car cell) sheet))
        (cdr cell)
      (let ((fresh (make-hash-table :test #'eq :weakness 'key))
            (features (ebox-style--stylesheet-features sheet)))
        (setf (ebox-style-scope-locality scope)
              (ebox-style--stylesheet-locality sheet)
              (ebox-style-scope-explicit-inherit scope)
              (ebox-style--stylesheet-explicit-inherit-p sheet)
              (ebox-style-scope-uses-id scope)
              (car features)
              (ebox-style-scope-uses-hover scope)
              (ebox-style--stylesheet-uses-hover-p sheet)
              (ebox-style-scope-used-attrs scope)
              (cdr features)
              (ebox-style-scope-mounted scope)
              (cons sheet fresh))
        fresh))))

(defun ebox-style--scope-locality (scope)
  "Return `'local', `'ancestor', or `'structural' for Ebox style SCOPE."
  (ebox-style--scope-sync scope)
  (ebox-style-scope-locality scope))

(defun ebox-style--scope-explicit-inherit-p (scope)
  "Return non-nil when Ebox style SCOPE contains an explicit `inherit' rule."
  (ebox-style--scope-sync scope)
  (ebox-style-scope-explicit-inherit scope))

(defun ebox-style--scope-uses-hover-p (scope)
  "Return non-nil when Ebox style SCOPE contains a `:hover' selector rule."
  (ebox-style--scope-sync scope)
  (ebox-style-scope-uses-hover scope))

(defun ebox-style--mounted-ecss-scope (scope root)
  "Return cached compiled `ecss-scope' for Ebox style SCOPE mounted at ROOT."
  (let ((table (ebox-style--scope-sync scope)))
    (or (gethash root table)
        (puthash root
                 (ecss-scope-create root (ebox-style-scope-stylesheet scope)
                                    :subjects t)
                 table))))

(defun ebox-style--shared-stylesheet (rules origin)
  "Return the compiled stylesheet of RULES at ORIGIN, shared across scopes.
Stylesheets are immutable once built, so equal rules reuse one object and
the computed-style cache hits by identity."
  (let ((key (cons origin rules)))
    (or (gethash key ebox-style--stylesheets)
        (let ((sheet (ecss-stylesheet-create))
              (has-inherit nil))
          (ecss-stylesheet-declare-layers sheet nil origin)
          (dolist (rule (ebox-style-compile-rules rules))
            (when (and (not has-inherit)
                       (ebox-style--decls-explicit-inherit-p (cdr rule)))
              (setq has-inherit t))
            (ecss-stylesheet-add-rule sheet ebox-style-schemas (car rule)
                                      (cdr rule) :origin origin))
          (when (> (hash-table-count ebox-style--stylesheets) 512)
            (clrhash ebox-style--stylesheets))
          (puthash sheet has-inherit ebox-style--stylesheet-inherit-cache)
          (puthash (copy-tree key) sheet ebox-style--stylesheets)))))

(cl-defun ebox-style-scope-create (rules &key (origin 'author))
  "Create an immutable shared scope from ordered RULES at ORIGIN.
RULES use the same syntax and Ebox schema as `ebox-style-compile-rules'.
Attach the returned object to source bindings through `:ecss-scopes' for
membership and `:ecss-scope-roots' for roots.  Each root mounts independently;
only members within that root can receive rules.  No roots means no rules."
  (let* ((sheet (ebox-style--shared-stylesheet rules origin))
         (scope (ebox-style--make-scope
                 :identity (make-symbol "ebox-style-scope")
                 :stylesheet sheet
                 :rules rules
                 :origin origin)))
    (ebox-style--scope-sync scope)
    scope))

(cl-defun ebox-style-scope-with-rules (scope rules &key (origin 'author))
  "Return a new RULES snapshot preserving SCOPE's membership identity.
ORIGIN follows `ebox-style-scope-create'.  Install the returned description
on roots; existing members need no rebinding.  Each root uses its own rule
snapshot.  Neither SCOPE nor previously constructed inputs are modified."
  (unless (ebox-style-scope-p scope)
    (error "Expected an Ebox shared style scope"))
  (let ((next (ebox-style-scope-create rules :origin origin)))
    (setf (ebox-style-scope-identity next) (ebox-style-scope-identity scope))
    next))

(defvar ebox-style--ecss-file-cache (make-hash-table :test 'eq :weakness 'key)
  "Cached `(FILE . RULES)' per node avoiding re-reads of unchanged `:ecss-file'.")

(defun ebox-style--read-ecss-file (node file)
  "Return parsed ECSS rules for NODE's FILE without re-reading unchanged paths."
  (if (null file)
      (progn (remhash node ebox-style--ecss-file-cache) nil)
    (let ((cached (gethash node ebox-style--ecss-file-cache)))
      (if (and cached (equal (car cached) file))
          (cdr cached)
        (cdr (puthash node (cons file (ecss-file-read file))
                      ebox-style--ecss-file-cache))))))

(provide 'ebox-style-scope)

;;; ebox-style-scope.el ends here
