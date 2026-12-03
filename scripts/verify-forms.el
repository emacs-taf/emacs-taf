;;; verify-forms.el --- Prove Elisp refactors preserve definitions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Compare the top-level definitions of one or more OLD Elisp files against
;; one or more NEW Elisp files by normalized S-expression printing.  Proves
;; that a file split, merge, or definition reorder changed no definition body.
;;
;; Usage:
;;   emacs --batch -Q -l scripts/verify-forms.el OLD.el NEW.el
;;   emacs --batch -Q -l scripts/verify-forms.el -- OLD1.el OLD2.el -- NEW1.el NEW2.el
;;
;; Exit code 0 when every tracked definition matches identically; exit code 1
;; when definitions were added, removed, duplicated, or changed; exit code 2
;; on invalid invocation.

;;; Code:

(require 'cl-lib)

(defconst etaf-verify-forms--tracked-heads
  '(defun cl-defun defsubst cl-defsubst define-inline
    defmacro cl-defmacro defvar defvar-local defconst defcustom
    defgroup cl-defstruct define-error defalias oclosure-define)
  "Top-level definition heads tracked for structural equivalence.")

(defun etaf-verify-forms--def-name (form)
  "Return the defined symbol name of definition FORM, or nil."
  (let ((head (car-safe form))
        (second (nth 1 form)))
    (cond
     ((eq head 'cl-defstruct)
      (if (consp second) (car second) second))
     ((memq head '(define-error defalias))
      (if (and (consp second) (eq (car second) 'quote))
          (cadr second)
        second))
     ((symbolp second) second)
     (t nil))))

(defun etaf-verify-forms--collect-form (form strict-all acc)
  "Collect tracked definitions from FORM into ACC.
When STRICT-ALL is non-nil, record non-definition top-level forms too."
  (let ((head (car-safe form)))
    (cond
     ((memq head '(eval-and-compile eval-when-compile progn))
      (dolist (sub (cdr form))
        (setq acc (etaf-verify-forms--collect-form sub strict-all acc)))
      acc)
     ((memq head etaf-verify-forms--tracked-heads)
      (let ((name (etaf-verify-forms--def-name form)))
        (cons (cons (cons head name) (prin1-to-string form)) acc)))
     (strict-all
      (cons (cons (cons :form (prin1-to-string form)) (prin1-to-string form)) acc))
     (t acc))))

(defun etaf-verify-forms--read-file (file strict-all)
  "Read top-level tracked definitions from FILE.
Respects file-local `read-symbol-shorthands' when declared."
  (unless (file-readable-p file)
    (princ (format "ERROR: unreadable file: %s\n" file))
    (kill-emacs 2))
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents file))
    (goto-char (point-min))
    (let ((read-symbol-shorthands
           (save-excursion
             (let ((enable-local-variables :safe))
               (hack-local-variables-prop-line)
               (hack-local-variables))
             read-symbol-shorthands))
          (acc nil))
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (setq acc (etaf-verify-forms--collect-form form strict-all acc))))
        (end-of-file nil))
      (nreverse acc))))

(defun etaf-verify-forms--index (files strict-all label)
  "Index definitions across FILES into a hash table.
Returns (TABLE . DUPLICATES) where LABEL identifies OLD or NEW."
  (let ((tbl (make-hash-table :test #'equal))
        (dups nil))
    (dolist (file files)
      (dolist (entry (etaf-verify-forms--read-file file strict-all))
        (let ((key (car entry))
              (printed (cdr entry)))
          (if (gethash key tbl)
              (push (list label key file) dups)
            (puthash key (cons printed file) tbl)))))
    (cons tbl (nreverse dups))))

(defun etaf-verify-forms--parse-argv (args)
  "Parse command line ARGS into (STRICT-ALL OLD-FILES NEW-FILES)."
  (let ((strict-all nil)
        (rest nil))
    (dolist (a args)
      (if (string= a "--strict-all")
          (setq strict-all t)
        (push a rest)))
    (setq rest (nreverse rest))
    (when (and rest (string= (car rest) "--"))
      (setq rest (cdr rest)))
    (let ((sep (cl-position "--" rest :test #'string=)))
      (cond
       (sep
        (list strict-all
              (cl-subseq rest 0 sep)
              (cl-subseq rest (1+ sep))))
       ((= (length rest) 2)
        (list strict-all (list (nth 0 rest)) (list (nth 1 rest))))
       (t nil)))))

(defun etaf-verify-forms--format-key (key)
  "Format definition KEY for diagnostics."
  (if (eq (car key) :form)
      (truncate-string-to-width (cdr key) 60 nil nil "...")
    (format "(%s %s)" (car key) (cdr key))))

(defun etaf-verify-forms-main ()
  "CLI entrypoint for `verify-forms.el'."
  (let ((parsed (etaf-verify-forms--parse-argv command-line-args-left)))
    (setq command-line-args-left nil)
    (unless (and parsed (nth 1 parsed) (nth 2 parsed))
      (princ "Usage: emacs --batch -Q -l scripts/verify-forms.el [--strict-all] OLD.el NEW.el\n")
      (princ "   or: emacs --batch -Q -l scripts/verify-forms.el [--strict-all] -- OLD... -- NEW...\n")
      (kill-emacs 2))
    (let* ((strict-all (nth 0 parsed))
           (old-files (nth 1 parsed))
           (new-files (nth 2 parsed))
           (old-res (etaf-verify-forms--index old-files strict-all 'old))
           (new-res (etaf-verify-forms--index new-files strict-all 'new))
           (old-tbl (car old-res))
           (new-tbl (car new-res))
           (dups (append (cdr old-res) (cdr new-res)))
           (missing nil)
           (added nil)
           (changed nil))
      (maphash
       (lambda (k old-val)
         (let ((new-val (gethash k new-tbl)))
           (cond
            ((null new-val) (push (cons k (cdr old-val)) missing))
            ((not (string= (car old-val) (car new-val)))
             (push (list k (cdr old-val) (cdr new-val)) changed)))))
       old-tbl)
      (maphash
       (lambda (k new-val)
         (unless (gethash k old-tbl)
           (push (cons k (cdr new-val)) added)))
       new-tbl)
      (if (and (null dups) (null missing) (null added) (null changed))
          (progn
            (princ (format "RESULT: identical definitions (%d forms, order/file-only change)\n"
                           (hash-table-count old-tbl)))
            (kill-emacs 0))
        (dolist (d dups)
          (princ (format "DUPLICATE [%s]: %s (%s)\n"
                         (nth 0 d) (etaf-verify-forms--format-key (nth 1 d)) (nth 2 d))))
        (dolist (m (nreverse missing))
          (princ (format "MISSING: %s (was in %s)\n"
                         (etaf-verify-forms--format-key (car m)) (cdr m))))
        (dolist (a (nreverse added))
          (princ (format "ADDED: %s (in %s)\n"
                         (etaf-verify-forms--format-key (car a)) (cdr a))))
        (dolist (c (nreverse changed))
          (princ (format "CHANGED: %s (%s -> %s)\n"
                         (etaf-verify-forms--format-key (nth 0 c))
                         (nth 1 c) (nth 2 c))))
        (princ (format "RESULT: drift detected (missing=%d added=%d changed=%d duplicate=%d)\n"
                       (length missing) (length added) (length changed) (length dups)))
        (kill-emacs 1)))))

(when noninteractive
  (etaf-verify-forms-main))

(provide 'verify-forms)
;;; verify-forms.el ends here
