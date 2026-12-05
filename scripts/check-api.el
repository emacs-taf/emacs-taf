;;; check-api.el --- Verify declared public entry bindings -*- lexical-binding: t; -*-

;;; Commentary:
;; Run in a fresh batch Emacs with the package and provider roots on load-path.
;; The root entry Commentary is the only public API inventory.

;;; Code:
(require 'cl-lib)
(require 'loaddefs-gen nil t)
(let* ((root (file-truename default-directory))
       (root-dir (file-name-as-directory root))
       (entry (car (directory-files root t "\\`[^.][^/]*\\.el\\'")))
       (pkg-name (and entry (file-name-base entry)))
       (pkg-prefix (and pkg-name (concat pkg-name "-")))
       (count 0)
       (signatures (make-hash-table :test #'eq))
       (defined-commands (make-hash-table :test #'eq))
       (declared-functions (make-hash-table :test #'eq))
       (baseline-commands (make-hash-table :test #'eq)))
  (unless entry (error "Missing root entry"))
  (let ((pkg-files
         (cons entry
               (when (file-directory-p (expand-file-name "lisp" root))
                 (sort (directory-files-recursively
                        (expand-file-name "lisp" root) "\\.el\\'")
                       #'string<)))))
    ;; Snapshot every commandp symbol before loading this package so we can
    ;; inspect obarray via `mapatoms' afterward and catch commands created by
    ;; ANY macro (easy-menu-define, custom defmacros, nested forms, fset, etc.).
    (mapatoms (lambda (sym)
                (when (commandp sym)
                  (puthash sym t baseline-commands))))
    (load-file entry)
    ;; Snapshot exactly which package files were loaded by `(load-file entry)'
    ;; BEFORE loading any lazy lisp/**/*.el files for the M-x leak audit.
    (let ((entry-loaded (make-hash-table :test #'equal))
          (pkg-lisp-features (make-hash-table :test #'equal))
          (void-internal-decls nil))
      (dolist (hist load-history)
        (when (stringp (car hist))
          (let ((base (file-name-sans-extension (file-truename (car hist)))))
            (puthash base t entry-loaded))))
      (dolist (file (cdr pkg-files))
        (puthash (file-name-base file) (file-truename file) pkg-lisp-features))
      ;; Verify every declared public API is ALREADY available after loading
      ;; entry (eagerly or via autoload in entry) — never masked by manually
      ;; loading forgotten lisp/**/*.el modules below.
      (with-temp-buffer
        (insert-file-contents entry)
        (goto-char (point-min))
        (let ((end (save-excursion (search-forward ";;; Code:"))))
          (while (re-search-forward
                  "^;; \\(Function\\|Macro\\|Variable\\|Hook\\|Error\\|Component\\): \\([^ ()\n]+\\)\\(.*\\)$" end t)
            (let* ((kind (match-string 1))
                   (symbol (intern (match-string 2)))
                   (valid
                    (pcase kind
                      ("Function" (and (fboundp symbol) (not (macrop symbol))))
                      ("Macro" (macrop symbol))
                      ((or "Variable" "Hook") (boundp symbol))
                      ("Error" (get symbol 'error-conditions))
                      ("Component" (boundp (intern (format "%s--etaf-component-definition" symbol)))))))
              (unless valid
                (error "Declared %s %s is unavailable after loading the entry" kind symbol))))))
      ;; Verify intra-package `declare-function' targets referenced by files
      ;; loaded via entry are actually loaded (or autoloaded) after entry runs,
      ;; catching forgotten `(require 'pkg-submodule)' even for private helpers.
      (dolist (file pkg-files)
        (let ((base (file-name-sans-extension (file-truename file))))
          (when (or (equal file entry) (gethash base entry-loaded))
            (let ((file-requires (make-hash-table :test #'equal))
                  (file-decls nil))
              (cl-labels
                  ((scan (form)
                     (when (consp form)
                       (let ((head (car form)))
                         (cond
                          ((memq head '(quote function \`)) nil)
                          ((and (eq head 'require)
                                (eq (car-safe (nth 1 form)) 'quote)
                                (symbolp (cadr (nth 1 form))))
                           (puthash (symbol-name (cadr (nth 1 form))) t file-requires))
                          ((and (eq head 'declare-function)
                                (symbolp (nth 1 form))
                                (stringp (nth 2 form)))
                           (push (cons (nth 1 form) (nth 2 form)) file-decls))
                          (t
                           (let ((tail (cdr form)))
                             (while (consp tail)
                               (scan (car tail))
                               (setq tail (cdr tail))))))))))
                (with-temp-buffer
                  (insert-file-contents file)
                  (goto-char (point-min))
                  (condition-case nil
                      (while t (scan (read (current-buffer))))
                    (end-of-file nil))))
              (dolist (decl (nreverse file-decls))
                (let* ((sym (car decl))
                       (raw-target (cdr decl))
                       (target (if (string-prefix-p "ext:" raw-target)
                                   (substring raw-target 4)
                                 raw-target))
                       (feat (file-name-base target))
                       (target-file (gethash feat pkg-lisp-features)))
                  (when (and target-file
                             (not (gethash (file-name-sans-extension target-file)
                                           entry-loaded))
                             (not (gethash feat file-requires))
                             (not (fboundp sym)))
                    (push (format "%s (declared in %s from %s)"
                                  sym (file-relative-name file root) feat)
                          void-internal-decls))))))))
      (when void-internal-decls
        (error "Intra-package declared function(s) void after loading %s: %s (add missing require to entry)"
               (file-name-nondirectory entry)
               (mapconcat #'identity (nreverse void-internal-decls) ", ")))
      ;; Now also load any lazy lisp/**/*.el files not eagerly required by
      ;; entry so their definitions and macros are verified against obarray too.
      (dolist (file (cdr pkg-files))
        (let ((base (file-name-sans-extension (file-truename file))))
          (unless (gethash base entry-loaded)
            (load-file file)
            (puthash base t entry-loaded)))))
    ;; Compare written signatures with maintained definitions, including cl-defun
    ;; keyword/default arguments that byte-code introspection can lose.
    (cl-labels
        ((collect-list (tail)
           (while (consp tail)
             (collect-form (car tail) nil)
             (setq tail (cdr tail))))
         (collect-form (form top-level)
           (when (consp form)
             (let ((head (car form))
                   (sym (car-safe (cdr form))))
               (cond
                ((memq head '(quote function \`)) nil)
                ((memq head '(defmacro cl-defmacro))
                 (when (and top-level (symbolp sym) (consp (cdr (cdr form))))
                   (puthash sym (cons t (nth 2 form)) signatures)))
                ((memq head '(defun cl-defun defsubst cl-defsubst))
                 (when (symbolp sym)
                   (when (and top-level (consp (cdr (cdr form))))
                     (puthash sym (cons t (nth 2 form)) signatures))
                   (puthash sym t defined-commands))
                 (collect-list (nthcdr 3 form)))
                ((memq head '(define-derived-mode define-minor-mode
                              define-globalized-minor-mode define-global-minor-mode
                              define-generic-mode define-compilation-mode
                              easy-mmode-define-minor-mode
                              transient-define-prefix transient-define-suffix
                              transient-define-infix transient-define-argument))
                 (when (symbolp sym)
                   (puthash sym t defined-commands))
                 (collect-list (nthcdr 2 form)))
                ((eq head 'easy-menu-define)
                 (when (and (symbolp sym) sym)
                   (puthash sym t defined-commands)))
                ((and (memq head '(defalias fset autoload))
                      (eq (car-safe sym) 'quote)
                      (symbolp (car-safe (cdr sym))))
                 (puthash (cadr sym) t defined-commands))
                (t
                 (collect-list (cdr form))))))))
      (dolist (file pkg-files)
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (condition-case nil
              (while t
                (collect-form (read (current-buffer)) t))
            (end-of-file nil)))))
    (with-temp-buffer
      (insert-file-contents entry)
      (goto-char (point-min))
      (let ((end (save-excursion (search-forward ";;; Code:"))))
        (while (re-search-forward
                "^;; \\(Function\\|Macro\\|Variable\\|Hook\\|Error\\|Component\\): \\([^ ()\n]+\\)\\(.*\\)$" end t)
          (let* ((kind (match-string 1))
                 (symbol (intern (match-string 2)))
                 (signature (match-string 3))
                 (valid
                  (pcase kind
                    ("Function" (and (fboundp symbol) (not (macrop symbol))))
                    ("Macro" (macrop symbol))
                    ((or "Variable" "Hook") (boundp symbol))
                    ("Error" (get symbol 'error-conditions))
                    ("Component" (boundp (intern (format "%s--etaf-component-definition" symbol)))))))
            (unless valid (error "Declared %s %s is unavailable after loading the entry" kind symbol))
            (when (equal kind "Function")
              (puthash symbol t declared-functions))
            (when-let* ((definition (gethash symbol signatures)))
              (when (member kind '("Function" "Macro"))
                (unless (equal (read signature) (cdr definition))
                  (error "Public signature drift for %s: documented %s, defined %S"
                         symbol signature (cdr definition)))))
            (cl-incf count)))))
    (when (zerop count) (error "Empty public API inventory"))
    ;; Reject private (`--') or undeclared interactive commands/modes via
    ;; `mapatoms' truth check AND autoload cookie inspection (`loaddefs-gen').
    (let (private-commands undeclared-commands private-autoloads)
      (mapatoms
       (lambda (symbol)
         (when (and (commandp symbol)
                    (not (gethash symbol baseline-commands)))
           (let* ((name (symbol-name symbol))
                  (file (ignore-errors (symbol-file symbol 'defun)))
                  (true-file (and (stringp file)
                                  (file-name-absolute-p file)
                                  (file-exists-p file)
                                  (file-truename file)))
                  (from-this-pkg
                   (or (and true-file (string-prefix-p root-dir true-file))
                       (gethash symbol defined-commands)
                       (and (null true-file)
                            (or (string= name pkg-name)
                                (string-prefix-p pkg-prefix name))))))
             (when from-this-pkg
               (cond
                ((string-match-p "--" name)
                 (push symbol private-commands))
                ((not (gethash symbol declared-functions))
                 (push symbol undeclared-commands))))))))
      (when (fboundp 'loaddefs-generate--parse-file)
        (let ((virtual-out (expand-file-name (concat pkg-name "-autoloads.el") root)))
          (dolist (file pkg-files)
            (dolist (item (ignore-errors (loaddefs-generate--parse-file file virtual-out)))
              (let* ((body (nth 2 item))
                     (form (if (stringp body)
                               (ignore-errors (car (read-from-string body)))
                             body)))
                (when (eq (car-safe form) 'autoload)
                  (let* ((qsym (nth 1 form))
                         (sym (if (eq (car-safe qsym) 'quote) (cadr qsym) qsym))
                         (inter (nth 4 form)))
                    (when (symbolp sym)
                      (cond
                       ((string-match-p "--" (symbol-name sym))
                        (cl-pushnew sym private-autoloads))
                       ((and inter (not (gethash sym declared-functions)))
                        (cl-pushnew sym undeclared-commands)))))))))))
      (when private-commands
        (error "Private interactive command(s) leak into M-x: %s (remove `(interactive)' / pass `:interactive nil' to internal modes / pass `nil' to `easy-menu-define', and wrap keymap handlers in anonymous lambdas or uninterned `make-symbol' commands)"
               (mapconcat #'symbol-name
                          (sort (delete-dups private-commands)
                                (lambda (a b) (string< (symbol-name a) (symbol-name b))))
                          ", ")))
      (when undeclared-commands
        (error "Undeclared interactive command(s) leak into M-x: %s (either declare in root Commentary as `;; Function:' or make non-interactive; pass `nil' as symbol to `easy-menu-define')"
               (mapconcat #'symbol-name
                          (sort (delete-dups undeclared-commands)
                                (lambda (a b) (string< (symbol-name a) (symbol-name b))))
                          ", ")))
      (when private-autoloads
        (error "Private symbol(s) marked ;;;###autoload: %s (remove ;;;###autoload from internal `--' helpers)"
               (mapconcat #'symbol-name
                          (sort (delete-dups private-autoloads)
                                (lambda (a b) (string< (symbol-name a) (symbol-name b))))
                          ", "))))
    (message "Public entry API: %d declarations verified" count)))
;;; check-api.el ends here
