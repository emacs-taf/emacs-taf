;;; declare-audit.el --- Audit declare/ftype coverage and (pure t) call graphs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Static audit for ETAF core pure-computation packages:
;;   1. Counts functions declaring `(important-return-value t)' and `(ftype ...)'.
;;   2. Builds an intra-set call graph and flags any function declaring
;;      `(pure t)' that directly or transitively calls an impure primitive
;;      (I/O, processes, buffer mutation, hash/plist mutation, timers, etc.).
;;
;; Usage:
;;   emacs --batch -Q -l scripts/declare-audit.el [--fail-on-missing-declare] PATH...
;;
;; PATH may be an `.el' file or a directory (recursively scans `.el' files,
;; skipping `tests/', `benchmarks/', `scripts/', `native/vendor/').
;; Exit code 0 when zero `(pure t)' violations (and no required declare failure);
;; exit code 1 on violations; exit code 2 on invalid arguments.

;;; Code:

(require 'cl-lib)

(defconst etaf-declare-audit--skip-dirs
  '(".git" ".jj" "tests" "benchmarks" "scripts" "vendor" "node_modules" "site")
  "Directory names skipped when recursively scanning a package.")

(defconst etaf-declare-audit--impure-primitives
  '(insert insert-before-markers delete-region erase-buffer
    set-buffer with-current-buffer generate-new-buffer kill-buffer
    find-file find-file-noselect insert-file-contents write-region
    delete-file rename-file copy-file make-directory delete-directory
    call-process call-process-region start-process make-process
    shell-command shell-command-to-string
    url-retrieve url-retrieve-synchronously
    puthash remhash clrhash plist-put
    set set-default fset defalias put
    run-at-time run-with-timer run-with-idle-timer cancel-timer
    message error user-error signal throw
    sit-for sleep-for accept-process-output
    current-time float-time random)
  "Primitives forbidden inside a function declared `(pure t)'.")

(defun etaf-declare-audit--collect-files (paths)
  "Expand PATHS (files or directories) into sorted `.el' file paths."
  (let ((files nil))
    (cl-labels ((walk (p)
                  (cond
                   ((file-directory-p p)
                    (dolist (entry (directory-files p t "\\`[^.]"))
                      (let ((base (file-name-nondirectory entry)))
                        (unless (member base etaf-declare-audit--skip-dirs)
                          (walk entry)))))
                   ((and (file-regular-p p)
                         (string-suffix-p ".el" p)
                         (not (string-suffix-p "-autoloads.el" p))
                         (not (string-suffix-p "-pkg.el" p)))
                    (push (expand-file-name p) files)))))
      (dolist (p paths)
        (unless (file-exists-p p)
          (princ (format "ERROR: path not found: %s\n" p))
          (kill-emacs 2))
        (walk p)))
    (sort (delete-dups files) #'string<)))

(defun etaf-declare-audit--extract-declares (body)
  "Extract declare specs from function BODY (after docstring if present)."
  (let ((rest body))
    (when (and (stringp (car rest)) (cdr rest))
      (setq rest (cdr rest)))
    (let ((specs nil))
      (while (and (consp (car rest))
                  (memq (caar rest) '(declare interactive)))
        (when (eq (caar rest) 'declare)
          (setq specs (append specs (cdar rest))))
        (setq rest (cdr rest)))
      (cons specs rest))))

(defun etaf-declare-audit--collect-calls (expr)
  "Return a list of function symbols referenced in call or #' positions in EXPR."
  (let ((calls nil))
    (cl-labels ((visit (node)
                  (when (consp node)
                    (let ((head (car node)))
                      (cond
                       ((eq head 'quote) nil)
                       ((eq head 'function)
                        (when (symbolp (cadr node))
                          (push (cadr node) calls)))
                       (t
                        (cond
                         ((symbolp head) (push head calls))
                         ((consp head) (visit head)))
                        (let ((tail (cdr node)))
                          (while (consp tail)
                            (visit (car tail))
                            (setq tail (cdr tail)))
                          (when tail (visit tail)))))))))
      (visit expr))
    (delete-dups calls)))

(defun etaf-declare-audit--scan-file (file)
  "Return a list of function metadata plists parsed from FILE."
  (let ((records nil))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8))
        (insert-file-contents file))
      (goto-char (point-min))
      (let ((read-symbol-shorthands
             (save-excursion
               (let ((enable-local-variables :safe))
                 (hack-local-variables-prop-line)
                 (hack-local-variables))
               read-symbol-shorthands)))
        (cl-labels ((handle (form)
                      (let ((head (car-safe form)))
                        (cond
                         ((memq head '(eval-and-compile eval-when-compile progn))
                          (dolist (sub (cdr form)) (handle sub)))
                         ((memq head '(defun cl-defun defsubst cl-defsubst define-inline))
                          (let* ((name (nth 1 form))
                                 (body (nthcdr 3 form))
                                 (parsed (etaf-declare-audit--extract-declares body))
                                 (specs (car parsed))
                                 (code (cdr parsed))
                                 (pure-p (and (assq 'pure specs)
                                              (cadr (assq 'pure specs)) t))
                                 (irv-p (and (assq 'important-return-value specs)
                                             (cadr (assq 'important-return-value specs)) t))
                                 (ftype-p (and (assq 'ftype specs) t))
                                 (calls (etaf-declare-audit--collect-calls code)))
                            (when (symbolp name)
                              (push (list :name name
                                          :file file
                                          :pure pure-p
                                          :irv irv-p
                                          :ftype ftype-p
                                          :calls calls)
                                    records))))))))
          (condition-case nil
              (while t (handle (read (current-buffer))))
            (end-of-file nil)))))
    (nreverse records)))

(defun etaf-declare-audit--find-pure-violations (records)
  "Find direct or transitive impure calls from `(pure t)' functions in RECORDS."
  (let ((by-name (make-hash-table :test #'eq))
        (impure-set (make-hash-table :test #'eq))
        (violations nil))
    (dolist (sym etaf-declare-audit--impure-primitives)
      (puthash sym t impure-set))
    (dolist (rec records)
      (puthash (plist-get rec :name) rec by-name))
    (dolist (rec records)
      (when (plist-get rec :pure)
        (let* ((start (plist-get rec :name))
               (queue (list (list start)))
               (visited (make-hash-table :test #'eq))
               (found nil))
          (puthash start t visited)
          (while (and queue (not found))
            (let* ((path (pop queue))
                   (cur (car path))
                   (cur-rec (gethash cur by-name)))
              (when cur-rec
                (dolist (callee (plist-get cur-rec :calls))
                  (cond
                   ((gethash callee impure-set)
                    (setq found (nreverse (cons callee path))))
                   ((and (gethash callee by-name)
                         (not (gethash callee visited)))
                    (puthash callee t visited)
                    (push (cons callee path) queue)))))))
          (when found
            (push (list :name start :file (plist-get rec :file) :chain found)
                  violations)))))
    (nreverse violations)))

(defun etaf-declare-audit-main ()
  "CLI entrypoint for `declare-audit.el'."
  (let ((fail-missing nil)
        (paths nil))
    (dolist (a command-line-args-left)
      (if (string= a "--fail-on-missing-declare")
          (setq fail-missing t)
        (push a paths)))
    (setq command-line-args-left nil
          paths (nreverse paths))
    (unless paths
      (princ "Usage: emacs --batch -Q -l scripts/declare-audit.el [--fail-on-missing-declare] PATH...\n")
      (kill-emacs 2))
    (let* ((files (etaf-declare-audit--collect-files paths))
           (records (cl-mapcan #'etaf-declare-audit--scan-file files))
           (total (length records))
           (pure-n (cl-count-if (lambda (r) (plist-get r :pure)) records))
           (irv-n (cl-count-if (lambda (r) (plist-get r :irv)) records))
           (ftype-n (cl-count-if (lambda (r) (plist-get r :ftype)) records))
           (violations (etaf-declare-audit--find-pure-violations records)))
      (princ (format "SUMMARY: files=%d functions=%d pure=%d irv=%d ftype=%d violations=%d\n"
                     (length files) total pure-n irv-n ftype-n (length violations)))
      (dolist (v violations)
        (princ (format "PURE-VIOLATION: %s (%s) -> %s\n"
                       (plist-get v :name)
                       (plist-get v :file)
                       (mapconcat #'symbol-name (plist-get v :chain) " -> "))))
      (cond
       (violations (kill-emacs 1))
       ((and fail-missing (< ftype-n total))
        (princ (format "DECLARE-GAP: %d/%d functions lack (declare (ftype ...))\n"
                       (- total ftype-n) total))
        (kill-emacs 1))
       (t (kill-emacs 0))))))

(when noninteractive
  (etaf-declare-audit-main))

(provide 'declare-audit)
;;; declare-audit.el ends here
