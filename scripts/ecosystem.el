;;; ecosystem.el --- Load the workspace checkout for development tools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Every development tool in this workspace has to resolve the same workspace
;; packages, so tools must not hand-roll load paths or feature order.  Use this
;; file as the single entry:
;;
;;   (load (expand-file-name "scripts/ecosystem" workspace-root) nil t t)
;;   (etaf-ecosystem-require 'etaf 'ebox 'etaf-ui)
;;
;; `etaf-ecosystem-root' defaults to the checkout that owns this file and can
;; be let-bound for another layout.  `etaf-ecosystem-load-path' lists every
;; workspace package root and its `lisp' directory that actually exists, in the
;; dependency order recorded by `workspace.json'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defvar etaf-ecosystem-root
  (file-name-directory
   (directory-file-name
    (file-name-directory (or load-file-name buffer-file-name))))
  "Workspace checkout that owns this file.")

(defconst etaf-ecosystem--order
  '(ecss etaf-text-metrics ekp ebox etaf etaf-anim etaf-data etaf-db
    etaf-ui etaf-shell etaf-posframe etaf-media etaf-doc etaf-gpu
    etaf-gamekit etaf-ext etaf-install etaf-manual etaf-desktop)
  "Workspace packages in dependency order; unlisted packages load last.")

(defconst etaf-ecosystem--containers
  '("core/packages" "incubating" "manual" "apps" "games" "packages")
  "Monorepo package container directories searched as a fallback.")

(defun etaf-ecosystem--package-paths ()
  "Return an alist of (SYMBOL . RELPATH) from `workspace.json'.
Reads schema-3 `packages' entries (using each entry's `path'), falling
back to legacy schema-1 `repositories' entries when `packages' is absent."
  (let ((file (expand-file-name "workspace.json" etaf-ecosystem-root)))
    (when (file-readable-p file)
      (let* ((json-object-type 'alist)
             (json-array-type 'list)
             (data (json-read-file file))
             (entries (or (alist-get 'packages data)
                          (alist-get 'repositories data)))
             paths)
        (dolist (entry entries)
          (let* ((name (intern (symbol-name (car entry))))
                 (meta (cdr entry))
                 (rel (or (and (listp meta) (alist-get 'path meta))
                          (symbol-name name))))
            (push (cons name rel) paths)))
        (nreverse paths)))))

(defun etaf-ecosystem--repositories ()
  "Return the package names recorded in `workspace.json'."
  (mapcar #'car (etaf-ecosystem--package-paths)))

(defun etaf-ecosystem--package-dir (name root &optional paths)
  "Return the absolute directory for package NAME under ROOT.
PATHS is an optional alist from `etaf-ecosystem--package-paths'."
  (let* ((rel (cdr (assq name (or paths (etaf-ecosystem--package-paths)))))
         (mapped (and rel (expand-file-name rel root))))
    (cond
     ((and mapped (file-directory-p mapped)) mapped)
     ((cl-some (lambda (container)
                 (let ((dir (expand-file-name (symbol-name name)
                                              (expand-file-name container root))))
                   (and (file-directory-p dir) dir)))
               etaf-ecosystem--containers))
     (mapped mapped)
     (t (expand-file-name (symbol-name name) root)))))

(defun etaf-ecosystem-order (&optional repositories)
  "Return REPOSITORIES ordered by the recorded dependency order."
  (let ((names (or repositories (etaf-ecosystem--repositories))))
    (append (cl-remove-if-not (lambda (name) (memq name etaf-ecosystem--order))
                              etaf-ecosystem--order)
            (cl-remove-if (lambda (name) (memq name etaf-ecosystem--order)) names))))

(defun etaf-ecosystem-load-path (&optional repositories)
  "Return existing package directories for REPOSITORIES in load order."
  (let ((root (file-name-as-directory (expand-file-name etaf-ecosystem-root)))
        (paths (etaf-ecosystem--package-paths)))
    (cl-loop for name in (etaf-ecosystem-order repositories)
             for directory = (etaf-ecosystem--package-dir name root paths)
             append (cl-loop for candidate in (list directory
                                                    (expand-file-name "lisp" directory))
                             when (file-directory-p candidate)
                             collect (file-name-as-directory candidate)))))

(defun etaf-ecosystem-setup (&optional repositories)
  "Add the workspace packages to `load-path' and return it.
Early packages win, so the caller's own checkout is never shadowed by a
stale copy elsewhere in `load-path'."
  (dolist (directory (reverse (etaf-ecosystem-load-path repositories)))
    (add-to-list 'load-path directory))
  load-path)

(defun etaf-ecosystem-require (&rest features)
  "Put the workspace packages on `load-path' and require FEATURES.
Signal a loading error naming FEATURES when a module cannot be found."
  (etaf-ecosystem-setup)
  (dolist (feature features)
    ;; Runnable examples that are not on `load-path' yet are published under a
    ;; package's examples directory; add those lazily before reporting failure.
    (unless (or (require feature nil t)
                (progn
                  (dolist (directory (reverse (etaf-ecosystem--example-paths)))
                    (add-to-list 'load-path directory))
                  (require feature nil t)))
      (error "Cannot load %s from %s: check the checkout and its dependencies"
             feature etaf-ecosystem-root)))
  features)

(defun etaf-ecosystem--example-paths ()
  "Return existing runnable example directories of the workspace packages."
  (let ((root (file-name-as-directory (expand-file-name etaf-ecosystem-root)))
        (paths (etaf-ecosystem--package-paths)))
    (cl-loop for name in (etaf-ecosystem-order)
             for path = (expand-file-name
                         "examples"
                         (etaf-ecosystem--package-dir name root paths))
             when (file-directory-p path)
             collect (file-name-as-directory path))))

(provide 'ecosystem)
;;; ecosystem.el ends here
