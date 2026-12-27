;;; ecss-selector-parse.el --- CSS selector parser and validator -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module defines ECSS base errors, boundary data detachment, and the
;; CSS-like selector parser, AST validator, validation cache, normalizer, and
;; subject-locality classifier.  It has no dependency on subjects or cascade.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(define-error 'ecss-error "ECSS error")
(define-error 'ecss-invalid-selector "Invalid ECSS selector" 'ecss-error)
(define-error 'ecss-invalid-subject-adapter
  "Invalid ECSS subject adapter" 'ecss-error)

(cl-defstruct (ecss--selector-parser
               (:constructor ecss--make-selector-parser))
  input position length)

(defconst ecss--attribute-operators '("=" "~=" "|=" "^=" "$=" "*=")
  "Supported attribute selector operators.")

(defconst ecss--selector-delimiters
  '(?\s ?\t ?\n ?\r ?\f ?. ?# ?\[ ?\] ?: ?, ?> ?+ ?~ ?\( ?\) ?*
    ?= ?| ?^ ?$ ?' ?\" ?/ ?&)
  "Characters that terminate an unescaped selector identifier.")

(defconst ecss--structural-pseudos
  '("first-child" "last-child" "only-child" "empty" "root"
    "first-of-type" "last-of-type" "only-of-type")
  "Nonfunctional pseudo-classes whose matching reads tree structure.")

(defconst ecss--positional-pseudos
  '("nth-child" "nth-last-child" "nth-of-type" "nth-last-of-type")
  "Functional pseudo-classes whose matching reads sibling positions.")

(defconst ecss--metadata-pseudos
  '("lang" "dir")
  "Functional pseudo-classes whose matching inherits ancestor metadata.")

(defconst ecss--validated-selectors
  (make-hash-table :test #'eq :weakness 'key)
  "Weak identity set of selector ASTs already validated.")

(defun ecss--copy-boundary-data (value)
  "Return a detached copy of mutable caller boundary VALUE.
Function values retain identity so executable literals remain callable."
  (cond
   ((or (symbolp value) (numberp value)) value)
   ((functionp value) value)
   ((hash-table-p value)
    (let ((copy (copy-hash-table value)))
      (clrhash copy)
      (maphash
       (lambda (key item)
         (puthash (ecss--copy-boundary-data key)
                  (ecss--copy-boundary-data item)
                  copy))
       value)
      copy))
   ((consp value)
    (cons (ecss--copy-boundary-data (car value))
          (ecss--copy-boundary-data (cdr value))))
   ((stringp value) (copy-sequence value))
   ((bool-vector-p value) (copy-sequence value))
   ((or (vectorp value) (recordp value))
    (let ((copy (copy-sequence value)))
      (dotimes (index (length copy))
        (aset copy index (ecss--copy-boundary-data (aref copy index))))
      copy))
   (t value)))

(defun ecss--mark-selector-valid (selector)
  "Record cons SELECTOR in the validated-selector cache and return it."
  (when (consp selector)
    (puthash selector t ecss--validated-selectors))
  selector)

(defun ecss--parser-end-p (parser)
  "Return non-nil when PARSER reached the input end."
  (>= (ecss--selector-parser-position parser)
      (ecss--selector-parser-length parser)))

(defun ecss--parser-peek (parser &optional offset)
  "Return PARSER character at optional OFFSET without consuming it."
  (let ((position (+ (ecss--selector-parser-position parser) (or offset 0))))
    (when (< position (ecss--selector-parser-length parser))
      (aref (ecss--selector-parser-input parser) position))))

(defun ecss--parser-take (parser)
  "Consume and return PARSER's current character."
  (prog1 (ecss--parser-peek parser)
    (cl-incf (ecss--selector-parser-position parser))))

(defun ecss--selector-space-p (character)
  "Return non-nil when CHARACTER is CSS whitespace."
  (memq character '(?\s ?\t ?\n ?\r ?\f)))

(defun ecss--parser-skip-comment (parser)
  "Skip one comment at PARSER and return non-nil when found."
  (when (and (eq (ecss--parser-peek parser) ?/)
             (eq (ecss--parser-peek parser 1) ?*))
    (cl-incf (ecss--selector-parser-position parser) 2)
    (let ((end (string-match-p "\\*/" (ecss--selector-parser-input parser)
                               (ecss--selector-parser-position parser))))
      (unless end
        (signal 'ecss-invalid-selector (list :unclosed-comment)))
      (setf (ecss--selector-parser-position parser) (+ end 2)))
    t))

(defun ecss--parser-skip-space (parser)
  "Skip whitespace and comments at PARSER and report actual whitespace."
  (let (space progress)
    (while
        (progn
          (setq progress nil)
          (while (ecss--selector-space-p (ecss--parser-peek parser))
            (setq progress t space t)
            (ecss--parser-take parser))
          (when (ecss--parser-skip-comment parser)
            (setq progress t))
          progress))
    space))

(defun ecss--parser-skip-comments (parser)
  "Skip consecutive comments at PARSER without implying a combinator."
  (while (ecss--parser-skip-comment parser)))

(defun ecss--identifier-character-p (character)
  "Return non-nil when CHARACTER may occur unescaped in an identifier."
  (and character (not (memq character ecss--selector-delimiters))))

(defun ecss--parser-read-escape (parser)
  "Read one escaped character from PARSER."
  (ecss--parser-take parser)
  (when (ecss--parser-end-p parser)
    (signal 'ecss-invalid-selector (list :trailing-escape)))
  (ecss--parser-take parser))

(defun ecss--parser-read-identifier (parser)
  "Read and return one identifier from PARSER."
  (let (characters)
    (while (or (ecss--identifier-character-p (ecss--parser-peek parser))
               (eq (ecss--parser-peek parser) ?\\))
      (push (if (eq (ecss--parser-peek parser) ?\\)
                (ecss--parser-read-escape parser)
              (ecss--parser-take parser))
            characters))
    (unless characters
      (signal 'ecss-invalid-selector
              (list :expected-identifier
                    (ecss--selector-parser-position parser))))
    (apply #'string (nreverse characters))))

(defun ecss--parser-expect (parser character)
  "Consume CHARACTER from PARSER or signal an invalid-selector error."
  (unless (eq (ecss--parser-peek parser) character)
    (signal 'ecss-invalid-selector
            (list :expected character
                  :position (ecss--selector-parser-position parser))))
  (ecss--parser-take parser))

(defun ecss--parser-read-string (parser)
  "Read one quoted string from PARSER."
  (let ((quote (ecss--parser-take parser)) characters done)
    (while (and (not done) (not (ecss--parser-end-p parser)))
      (let ((character (ecss--parser-take parser)))
        (cond ((eq character quote) (setq done t))
              ((eq character ?\\)
               (when (ecss--parser-end-p parser)
                 (signal 'ecss-invalid-selector (list :trailing-escape)))
               (push (ecss--parser-take parser) characters))
              (t (push character characters)))))
    (unless done
      (signal 'ecss-invalid-selector (list :unclosed-string)))
    (apply #'string (nreverse characters))))

(defun ecss--parser-read-attribute-value (parser)
  "Read one attribute value from PARSER."
  (if (memq (ecss--parser-peek parser) '(?' ?\"))
      (ecss--parser-read-string parser)
    (ecss--parser-read-identifier parser)))

(defun ecss--parser-attribute-operator (parser)
  "Read an optional attribute operator from PARSER."
  (let ((first (ecss--parser-peek parser))
        (second (ecss--parser-peek parser 1)))
    (cond ((eq first ?=) (ecss--parser-take parser) "=")
          ((and (memq first '(?~ ?| ?^ ?$ ?*)) (eq second ?=))
           (cl-incf (ecss--selector-parser-position parser) 2)
           (string first second)))))

(defun ecss--parser-read-attribute (parser)
  "Read one attribute selector from PARSER."
  (ecss--parser-expect parser ?\[)
  (ecss--parser-skip-space parser)
  (let ((name (ecss--parser-read-identifier parser)) operator value flag)
    (ecss--parser-skip-space parser)
    (setq operator (ecss--parser-attribute-operator parser))
    (when operator
      (ecss--parser-skip-space parser)
      (setq value (ecss--parser-read-attribute-value parser))
      (ecss--parser-skip-space parser)
      (when (and (ecss--identifier-character-p (ecss--parser-peek parser))
                 (not (eq (ecss--parser-peek parser) ?\])))
        (setq flag (downcase (ecss--parser-read-identifier parser)))
        (unless (member flag '("i" "s"))
          (signal 'ecss-invalid-selector (list :attribute-flag flag)))
        (ecss--parser-skip-space parser)))
    (ecss--parser-expect parser ?\])
    (if operator
        (list :attr name operator value flag)
      (list :attr name))))

(defun ecss--parser-read-raw-function (parser)
  "Read an unknown pseudo function argument from PARSER."
  (let ((start (ecss--selector-parser-position parser))
        (depth 1) quote escaped)
    (while (and (> depth 0) (not (ecss--parser-end-p parser)))
      (let ((character (ecss--parser-take parser)))
        (cond (escaped (setq escaped nil))
              ((eq character ?\\) (setq escaped t))
              (quote (when (eq character quote) (setq quote nil)))
              ((memq character '(?' ?\")) (setq quote character))
              ((eq character ?\() (cl-incf depth))
              ((eq character ?\)) (cl-decf depth)))))
    (unless (zerop depth)
      (signal 'ecss-invalid-selector (list :unclosed-pseudo)))
    (save-match-data
      (string-trim
       (substring (ecss--selector-parser-input parser) start
                  (1- (ecss--selector-parser-position parser)))))))

(defun ecss--nth-expression-normalize (expression)
  "Return normalized CSS AN+B EXPRESSION."
  (save-match-data
    (replace-regexp-in-string
     "[[:space:]]+" "" (downcase (string-trim expression)))))

(defun ecss--nth-expression-valid-p (expression)
  "Return non-nil when EXPRESSION is a valid CSS AN+B expression."
  (when (stringp expression)
    (let ((expression (ecss--nth-expression-normalize expression)))
      (or (member expression '("odd" "even"))
          (string-match-p "\\`[+-]?[0-9]+\\'" expression)
          (string-match-p
           "\\`[+-]?[0-9]*n\\(?:[+-][0-9]+\\)?\\'" expression)))))

(defun ecss--nth-argument-split (argument)
  "Return `(FORMULA . FILTER)' split from nth ARGUMENT.
FILTER is a parsed selector after a top-level `of' keyword.  Parenthesized
selectors and quoted strings may contain the word without starting the split."
  (let ((length (length argument)) (index 0) (depth 0) quote escaped split)
    (while (< index length)
      (let ((character (aref argument index)))
        (cond
         (escaped (setq escaped nil))
         ((eq character ?\\) (setq escaped t))
         (quote (when (eq character quote) (setq quote nil)))
         ((memq character '(?' ?\")) (setq quote character))
         ((eq character ?\() (cl-incf depth))
         ((eq character ?\))
          (when (> depth 0) (cl-decf depth)))
         ((and (zerop depth)
               (<= (+ index 2) length)
               (string-equal (downcase (substring argument index (+ index 2)))
                             "of")
               (> index 0) (< (+ index 2) length)
               (ecss--selector-space-p (aref argument (1- index)))
               (ecss--selector-space-p (aref argument (+ index 2))))
          (when split
            (signal 'ecss-invalid-selector (list :multiple-nth-of)))
          (setq split index)
          (setq index (+ index 1)))))
      (cl-incf index))
    (if split
        (let ((formula (save-match-data
                         (string-trim (substring argument 0 split))))
              (selector (save-match-data
                          (string-trim (substring argument (+ split 2))))))
          (unless (and (not (string-empty-p formula))
                       (not (string-empty-p selector)))
            (signal 'ecss-invalid-selector (list :invalid-nth-of argument)))
          (cons formula (ecss-selector-parse selector)))
      (cons (save-match-data (string-trim argument)) nil))))

(defun ecss--anchor-relative-selector (selector kind)
  "Anchor relative SELECTOR with leading combinator KIND."
  (if (memq (car-safe selector) '(:descendant :child :adjacent :sibling))
      (list (car selector)
            (ecss--anchor-relative-selector (nth 1 selector) kind)
            (nth 2 selector))
    (list kind '(:anchor) selector)))

(defun ecss--parser-read-relative-list (parser)
  "Read a relative selector list from PARSER through its closing parenthesis."
  (ecss--parser-skip-space parser)
  (let (selectors done)
    (while (not done)
      (let ((kind (or (ecss--combinator-kind (ecss--parser-peek parser))
                      :descendant)))
        (unless (eq kind :descendant)
          (ecss--parser-take parser)
          (ecss--parser-skip-space parser))
        (push (ecss--anchor-relative-selector
               (ecss--parser-read-complex parser ?\)) kind)
              selectors))
      (ecss--parser-skip-space parser)
      (cond ((eq (ecss--parser-peek parser) ?,)
             (ecss--parser-take parser)
             (ecss--parser-skip-space parser))
            ((eq (ecss--parser-peek parser) ?\))
             (ecss--parser-take parser)
             (setq done t))
            (t (signal 'ecss-invalid-selector (list :unterminated-relative)))))
    (nreverse selectors)))

(defun ecss--parser-read-pseudo (parser)
  "Read one pseudo-class selector from PARSER."
  (ecss--parser-expect parser ?:)
  (when (eq (ecss--parser-peek parser) ?:)
    (signal 'ecss-invalid-selector (list :pseudo-elements-unsupported)))
  (let ((name (downcase (ecss--parser-read-identifier parser))))
    (if (not (eq (ecss--parser-peek parser) ?\())
        (list :state name)
      (ecss--parser-take parser)
      (cond
       ((equal name "has")
        (cons :has (ecss--parser-read-relative-list parser)))
       ((member name '("is" "where" "not"))
        (let ((selectors (ecss--parser-read-selector-list parser ?\))))
          (cons (intern (concat ":" name))
                (if (eq (car-safe selectors) :list)
                    (cdr selectors)
                  (list selectors)))))
       (t
        (let ((argument (ecss--parser-read-raw-function parser)))
          (if (member name ecss--positional-pseudos)
              (pcase-let ((`(,formula . ,filter)
                           (ecss--nth-argument-split argument)))
                (list :state
                      (append (list name formula)
                              (and filter (list filter)))))
            (list :state (list name argument)))))))))

(defun ecss--compound-item-p (character)
  "Return non-nil when CHARACTER can start a compound selector item."
  (memq character '(?# ?. ?\[ ?:)))

(defun ecss--parser-read-compound (parser)
  "Read one compound selector from PARSER."
  (let (items)
    (cond ((eq (ecss--parser-peek parser) ?&)
           (ecss--parser-take parser)
           (push '(:scope-root) items))
          ((eq (ecss--parser-peek parser) ?*)
           (ecss--parser-take parser)
           (push '(:universal) items))
          ((ecss--identifier-character-p (ecss--parser-peek parser))
           (push (list :type (ecss--parser-read-identifier parser)) items)))
    (ecss--parser-skip-comments parser)
    (while (ecss--compound-item-p (ecss--parser-peek parser))
      (pcase (ecss--parser-peek parser)
        (?# (ecss--parser-take parser)
            (push (list :id (ecss--parser-read-identifier parser)) items))
        (?. (ecss--parser-take parser)
            (push (list :class (ecss--parser-read-identifier parser)) items))
        (?\[ (push (ecss--parser-read-attribute parser) items))
        (?: (push (ecss--parser-read-pseudo parser) items)))
      (ecss--parser-skip-comments parser))
    (setq items (nreverse items))
    (cond ((null items)
           (signal 'ecss-invalid-selector
                   (list :expected-compound
                         (ecss--selector-parser-position parser))))
          ((null (cdr items)) (car items))
          (t (cons :and items)))))

(defun ecss--combinator-kind (character)
  "Return AST combinator kind for CHARACTER."
  (pcase character (?> :child) (?+ :adjacent) (?~ :sibling)))

(defun ecss--selector-list-end-p (parser terminator)
  "Return non-nil when PARSER is at a list boundary TERMINATOR."
  (or (ecss--parser-end-p parser)
      (eq (ecss--parser-peek parser) ?,)
      (and terminator (eq (ecss--parser-peek parser) terminator))))

(defun ecss--parser-read-complex (parser terminator)
  "Read one complex selector from PARSER up to TERMINATOR."
  (let ((left (ecss--parser-read-compound parser)) done)
    (while (not done)
      (let ((space (ecss--parser-skip-space parser)) kind)
        (cond ((ecss--selector-list-end-p parser terminator)
               (setq done t))
              ((setq kind (ecss--combinator-kind (ecss--parser-peek parser)))
               (ecss--parser-take parser)
               (ecss--parser-skip-space parser)
               (setq left (list kind left
                                (ecss--parser-read-compound parser))))
              (space
               (setq left (list :descendant left
                                (ecss--parser-read-compound parser))))
              (t
               (signal 'ecss-invalid-selector
                       (list :unexpected-character
                             (ecss--parser-peek parser)))))))
    left))

(defun ecss--parser-read-selector-list (parser &optional terminator)
  "Read a selector list from PARSER up to optional TERMINATOR."
  (ecss--parser-skip-space parser)
  (let (selectors done)
    (while (not done)
      (push (ecss--parser-read-complex parser terminator) selectors)
      (ecss--parser-skip-space parser)
      (cond ((eq (ecss--parser-peek parser) ?,)
             (ecss--parser-take parser)
             (ecss--parser-skip-space parser))
            ((and terminator (eq (ecss--parser-peek parser) terminator))
             (ecss--parser-take parser)
             (setq done t))
            ((and (null terminator) (ecss--parser-end-p parser))
             (setq done t))
            (t (signal 'ecss-invalid-selector (list :unterminated-list)))))
    (setq selectors (nreverse selectors))
    (if (null (cdr selectors)) (car selectors) (cons :list selectors))))

;;;###autoload
(defun ecss-selector-parse (selector)
  "Parse CSS-like SELECTOR text into a structured selector AST."
  (unless (and (stringp selector) (not (string-empty-p selector)))
    (signal 'ecss-invalid-selector (list selector)))
  (let* ((parser (ecss--make-selector-parser
                  :input selector :position 0 :length (length selector)))
         (ast (ecss--parser-read-selector-list parser)))
    (when (and (consp ast) (ecss-selector-valid-p ast))
      (ecss--mark-selector-valid ast))
    ast))

(defun ecss--selector-form-p (selector kind arity)
  "Return non-nil when SELECTOR is KIND with ARITY arguments."
  (and (consp selector) (eq (car selector) kind)
       (= (length (cdr selector)) arity)))

(defun ecss--selector-list-valid-p (selectors)
  "Return non-nil when SELECTORS is a nonempty valid selector list."
  (and selectors (cl-every #'ecss-selector-valid-p selectors)))

(defun ecss--attribute-selector-valid-p (selector)
  "Return non-nil when attribute SELECTOR is valid."
  (or (ecss--selector-form-p selector :attr 1)
      (and (ecss--selector-form-p selector :attr 4)
           (member (nth 2 selector) ecss--attribute-operators)
           (or (null (nth 4 selector))
               (member (nth 4 selector) '("i" "s"))))))

(defun ecss--state-valid-p (state)
  "Return non-nil when STATE is a valid pseudo-class payload."
  (cond
   ((stringp state) (not (string-empty-p state)))
   ((and (proper-list-p state) (stringp (car state))
         (stringp (cadr state)) (null (cdddr state)))
    (let ((name (car state))
          (argument (cadr state))
          (filter (caddr state)))
      (cond
       ((member name ecss--positional-pseudos)
        (and (ecss--nth-expression-valid-p argument)
             (or (null filter)
                 (and (member name '("nth-child" "nth-last-child"))
                      (ecss-selector-valid-p filter)))))
       ((member name ecss--metadata-pseudos)
        (and (not (string-empty-p (save-match-data (string-trim argument))))
             (null filter)))
       (t (null filter)))))
   (t nil)))

(defun ecss-selector-valid-p (selector)
  "Return non-nil when structured SELECTOR is valid."
  (pcase (car-safe selector)
    ((or :type :id :class)
     (and (ecss--selector-form-p selector (car selector) 1)
          (nth 1 selector)))
    (:state
     (and (ecss--selector-form-p selector :state 1)
          (ecss--state-valid-p (nth 1 selector))))
    (:attr (ecss--attribute-selector-valid-p selector))
    ((or :and :list :is :where :not :has)
     (ecss--selector-list-valid-p (cdr selector)))
    ((or :descendant :child :adjacent :sibling)
     (and (ecss--selector-form-p selector (car selector) 2)
          (ecss--selector-list-valid-p (cdr selector))))
    ((or :universal :anchor :scope-root) (null (cdr selector)))
    (_ nil)))

(defun ecss--validate-selector (selector)
  "Return SELECTOR or signal when it is invalid."
  (unless (and (consp selector)
               (gethash selector ecss--validated-selectors))
    (unless (ecss-selector-valid-p selector)
      (signal 'ecss-invalid-selector (list selector)))
    (ecss--mark-selector-valid selector))
  selector)

;;;###autoload
(defun ecss-selector-normalize (selector)
  "Return a validated defensive AST for string or structured SELECTOR."
  (let* ((ast (if (stringp selector) (ecss-selector-parse selector) selector))
         (copy (ecss--copy-boundary-data (ecss--validate-selector ast))))
    (ecss--mark-selector-valid copy)
    copy))

(defun ecss--selector-subject-local-p (selector scope-root-stable-p)
  "Return whether SELECTOR is local with SCOPE-ROOT-STABLE-P context."
  (pcase (car selector)
    ((or :universal :type :id :class :attr) t)
    (:scope-root (and scope-root-stable-p t))
    (:state
     (let ((state (nth 1 selector)))
       (not (if (consp state)
                (or (member (car state) ecss--positional-pseudos)
                    (member (car state) ecss--metadata-pseudos))
              (or (member state ecss--structural-pseudos)
                  (and (equal state "scope") (not scope-root-stable-p)))))))
    ((or :and :list :is :where :not)
     (cl-every (lambda (branch)
                 (ecss--selector-subject-local-p branch scope-root-stable-p))
               (cdr selector)))
    (_ nil)))

;;;###autoload
(defun ecss-selector-subject-local-p (selector &optional scope-root-stable-p)
  "Return non-nil when SELECTOR depends only on the matched subject.
Subject-local selectors inspect type, id, classes, attributes, states and
local logical combinations.  Ancestor, child and sibling relationships
return nil.  Invalid selectors signal `ecss-invalid-selector'.
With SCOPE-ROOT-STABLE-P, also allow `&' and `:scope': the caller must prove
that the matched subject's relationship to the same scope root is unchanged.
This does not establish rule membership, cascade or inheritance stability."
  (ecss--selector-subject-local-p
   (ecss-selector-normalize selector) scope-root-stable-p))

(provide 'ecss-selector-parse)
;;; ecss-selector-parse.el ends here
