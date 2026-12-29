;;; etaf-install-compile.el --- Isolated clean-subprocess package compilation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Byte-compile and native-compile installed or upgraded ETAF packages inside
;; an isolated `emacs -Q --batch' subprocess so in-memory `cl-defstruct' slot
;; offsets, macros and stale `load-path' directories never poison `.elc' or
;; `.eln' outputs across live upgrades.

;;; Code:

(require 'cl-lib)
(require 'package)
(require 'subr-x)
(require 'etaf-install-catalog)

(defvar warning-minimum-level)

(defun etaf-install--built-in-file-p (file)
  "Return non-nil when FILE belongs to this Emacs's own Lisp tree."
  (and file
       (let ((directory (or (and (boundp 'lisp-directory) lisp-directory)
                            (expand-file-name "../lisp" data-directory))))
         (file-in-directory-p file (file-name-as-directory directory)))))

(defun etaf-install--package-dir-match-p (file dir)
  "Return non-nil when FILE lies inside directory DIR."
  (and (stringp file) (stringp dir)
       (let ((norm-dir (file-name-as-directory dir)))
         (or (file-in-directory-p file norm-dir)
             (and (file-exists-p file)
                  (file-exists-p norm-dir)
                  (file-in-directory-p (file-truename file)
                                       (file-name-as-directory
                                        (file-truename norm-dir))))))))

(defun etaf-install--descriptor-deletable-p (desc)
  "Return non-nil when DESC lives inside `package-user-dir' and is removable."
  (let ((dir (and (package-desc-p desc) (package-desc-dir desc))))
    (and (stringp dir)
         (not (and (fboundp 'package-vc-p) (funcall 'package-vc-p desc)))
         (file-in-directory-p
          dir
          (file-name-as-directory (expand-file-name package-user-dir))))))

(defun etaf-install--package-reqs (package)
  "Return direct dependency symbols of PACKAGE from archive or installed data."
  (let ((desc (or (etaf-install--archive-desc package)
                  (cadr (assq package package-archive-contents))
                  (etaf-install--newest-installed-desc package))))
    (when desc
      (delq 'emacs (mapcar #'car (package-desc-reqs desc))))))

(defun etaf-install--sort-by-dependencies (packages)
  "Return PACKAGES ordered bottom-up so dependencies precede dependents.
Preserves input order for unrelated packages and guards against cycles."
  (let ((allowed (copy-sequence packages))
        (visited (make-hash-table :test #'eq))
        (visiting (make-hash-table :test #'eq))
        result)
    (cl-labels
        ((visit (pkg)
           (unless (or (gethash pkg visited) (gethash pkg visiting))
             (puthash pkg t visiting)
             (dolist (dep (etaf-install--package-reqs pkg))
               (visit dep))
             (remhash pkg visiting)
             (puthash pkg t visited)
             (when (memq pkg allowed)
               (push pkg result)))))
      (dolist (pkg packages)
        (visit pkg)))
    (nreverse result)))

(defun etaf-install--drop-load-path-dir (dir)
  "Remove directory DIR and its `lisp' subdirectory from `load-path'."
  (when (stringp dir)
    (let ((norms (list (directory-file-name (expand-file-name dir))
                       (directory-file-name (expand-file-name "lisp" dir)))))
      (setq load-path
            (cl-remove-if
             (lambda (entry)
               (and (stringp entry)
                    (member (directory-file-name (expand-file-name entry))
                            norms)))
             load-path)))))

(defun etaf-install--call-without-in-process-compile (thunk)
  "Call THUNK with `package.el' in-process byte and native compile suppressed."
  (cl-letf (((symbol-function 'package--compile) #'ignore)
            ((symbol-function 'package--native-compile-async) #'ignore))
    (funcall thunk)))

(defun etaf-install--installed-dependents-closure (seeds)
  "Return SEEDS plus installed ETAF packages transitively requiring SEEDS."
  (let* ((etaf-names (cons 'etaf-install
                           (mapcar #'car (etaf-install--available-targets))))
         (scope (copy-sequence (delete-dups seeds)))
         (changed t))
    (while changed
      (setq changed nil)
      (dolist (entry package-alist)
        (let* ((name (car entry))
               (newest (etaf-install--newest-installed-desc name)))
          (when (and newest
                     (not (memq name scope))
                     (etaf-install--etaf-package-p name etaf-names)
                     (cl-some (lambda (req) (memq (car req) scope))
                              (package-desc-reqs newest)))
            (push name scope)
            (setq changed t)))))
    (etaf-install--sort-by-dependencies scope)))

(defun etaf-install--external-load-path (user-dir)
  "Return existing `load-path' directories outside USER-DIR and core Lisp."
  (let ((norm-user (file-name-as-directory (expand-file-name user-dir)))
        out)
    (dolist (p load-path (nreverse out))
      (when (and (stringp p)
                 (file-directory-p p)
                 (not (etaf-install--package-dir-match-p p norm-user))
                 (not (etaf-install--built-in-file-p
                       (expand-file-name "x.el" p))))
        (push p out)))))

(defun etaf-install--compile-batch-form (user-dir dir-list extra-lp targets)
  "Return Lisp form compiling TARGETS `(SYM . DIR)' in a clean batch process."
  `(progn
     (require 'cl-lib)
     (require 'package)
     (require 'bytecomp)
     (require 'warnings)
     (setq package-user-dir ,user-dir
           package-directory-list ',dir-list
           load-prefer-newer t)
     (dolist (p ',extra-lp)
       (unless (member p load-path)
         (setq load-path (append load-path (list p)))))
     (package-initialize)
     (dolist (item ',targets)
       (let* ((sym (car item))
              (dir (cdr item))
              (lisp-dir (expand-file-name "lisp" dir)))
         (dolist (d (list dir lisp-dir))
           (when (file-directory-p d)
             (dolist (elc (directory-files d t "\\.elc\\'"))
               (unless (string-match-p "-\\(?:pkg\\|autoloads\\)\\.elc\\'" elc)
                 (delete-file elc)))))
         (when (file-directory-p lisp-dir)
           (add-to-list 'load-path lisp-dir))
         (let* ((desc (cadr (assq sym package-alist)))
                (byte-compile-ignore-files
                 (and desc (fboundp 'package--parse-elpaignore)
                      (package--parse-elpaignore desc)))
                (warning-minimum-level :error))
           (byte-recompile-directory dir 0 t))))))

(defun etaf-install--schedule-native-compile (targets)
  "Queue async native compilation for TARGETS `(SYM . DIR)' with clean `load-path'."
  (when (and (bound-and-true-p package-native-compile)
             (not noninteractive)
             (fboundp 'native-comp-available-p)
             (funcall 'native-comp-available-p)
             (fboundp 'native-compile-async))
    (let ((clean-lp (copy-sequence
                     (cl-remove-if
                      (lambda (p) (and (stringp p) (not (file-directory-p p))))
                      load-path))))
      (dolist (item (reverse targets))
        (let* ((dir (cdr item))
               (sub (expand-file-name "lisp" dir)))
          (when (file-directory-p sub)
            (push sub clean-lp))
          (push dir clean-lp)))
      (let ((load-path (delete-dups (copy-sequence clean-lp)))
            (warning-minimum-level :error))
        (dolist (item targets)
          (funcall 'native-compile-async (cdr item) t))))))

(defun etaf-install--compile-packages-isolated (packages)
  "Byte-compile PACKAGES and installed ETAF dependents in a clean subprocess."
  (let* ((ordered (etaf-install--installed-dependents-closure packages))
         (targets
          (cl-loop for sym in ordered
                   for desc = (etaf-install--newest-installed-desc sym)
                   for dir = (and desc (package-desc-dir desc))
                   when (and (stringp dir) (file-directory-p dir)
                             (etaf-install--descriptor-deletable-p desc))
                   collect (cons sym dir))))
    (when targets
      (let* ((emacs (expand-file-name invocation-name invocation-directory))
             (user-dir (expand-file-name package-user-dir))
             (extra-lp (etaf-install--external-load-path user-dir))
             (form (let ((print-length nil) (print-level nil))
                     (prin1-to-string
                      (etaf-install--compile-batch-form
                       user-dir package-directory-list extra-lp targets)))))
        (with-temp-buffer
          (let ((status (call-process emacs nil t nil
                                      "-Q" "--batch" "--eval" form)))
            (unless (eql status 0)
              (error "Clean package compilation failed (%s): %s"
                     status (string-trim (buffer-string)))))))
      (etaf-install--schedule-native-compile targets))))

(provide 'etaf-install-compile)
;;; etaf-install-compile.el ends here
