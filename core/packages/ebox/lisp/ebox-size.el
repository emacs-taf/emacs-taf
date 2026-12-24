;;; ebox-size.el --- Explicit CSS length values for Ebox -*- lexical-binding: t; -*-

;;; Commentary:
;; Pure validation and pixel resolution for (UNIT NUMBER) lengths and
;; calc/min/max/clamp expressions.  Callers supply measured context and own
;; property keywords, range constraints, and final display quantization.

;;; Code:

(require 'cl-lib)

(define-error 'ebox-size-error "Invalid Ebox size")

(defconst ebox-size-axis-units
  '((inline px ch vw %)
    (block lh vh %)
    (block-padding px lh vh %)
    (stroke px ch lh vw vh)
    (length px ch vw lh vh %))
  "Allowed units for each Ebox size domain.
Inline lengths follow horizontal pixels; block lengths follow layout lines;
block-padding lengths resolve to pixels with sub-line inset painting on
graphical frames.  Stroke thickness is a paint measurement independent of
edge orientation.  Length is only for declarations whose parent-dependent
axis is not known yet.")

(defun ebox-size--finite-number-p (value)
  "Return non-nil if VALUE is a finite real number."
  (and (numberp value)
       (or (integerp value) (= (- value value) 0.0))))

(defun ebox-size--fail (value reason)
  "Reject VALUE with a size error explaining REASON."
  (signal 'ebox-size-error (list reason value)))

(defun ebox-size--checked-number (value source)
  "Return finite VALUE, or reject SOURCE for arithmetic overflow."
  (unless (ebox-size--finite-number-p value)
    (ebox-size--fail source "Expected a finite number"))
  value)

(defun ebox-size--unit (value context)
  "Read a unit VALUE using pixel measurements in CONTEXT.
Return (DIMENSION PIXELS DEPENDENCIES), with nil PIXELS when unresolved."
  (unless (and (= (length value) 2)
               (ebox-size--finite-number-p (cadr value)))
    (ebox-size--fail value "Use (unit finite-number)"))
  (let* ((unit (car value))
         (amount (cadr value))
         (dependency (pcase unit
                       ('% 'percent)
                       ('vw 'viewport-width)
                       ('vh 'viewport-height)
                       ('ch 'ch)
                       ('lh 'lh)))
         (base (pcase unit
                 ('px 1)
                 ('% (plist-get context :percent-base))
                 ('vw (plist-get context :viewport-width))
                 ('vh (plist-get context :viewport-height))
                 ('ch (plist-get context :ch))
                 ('lh (plist-get context :lh)))))
    (when (and base
               (not (and (ebox-size--finite-number-p base) (>= base 0))))
      (ebox-size--fail value "Context measurements must be finite and nonnegative"))
    (list 'length
          (when base
            (ebox-size--checked-number
             (if (memq unit '(% vw vh))
                 (/ (* amount base) 100.0)
               (* amount base))
             value))
          (when dependency (list dependency)))))

(defun ebox-size--same-dimension (arguments source)
  "Return the shared dimension of ARGUMENTS, or reject SOURCE."
  (let ((dimension (caar arguments)))
    (unless (cl-every (lambda (argument) (eq (car argument) dimension))
                      arguments)
      (ebox-size--fail source "Cannot add or compare numbers and lengths"))
    dimension))

(defun ebox-size--math (value context)
  "Read mathematical VALUE in CONTEXT without evaluating Lisp."
  (let* ((operator (car value))
         (count (length (cdr value))))
    (unless (pcase operator
              ((or '* '/) (= count 2))
              ('clamp (= count 3))
              ('calc (= count 1))
              (_ (> count 0)))
      (ebox-size--fail value "Wrong number of size function arguments"))
    (let* ((arguments (mapcar (lambda (argument)
                               (ebox-size--read argument context t))
                             (cdr value)))
           (numbers (mapcar #'cadr arguments))
           (dimensions (mapcar #'car arguments))
           (dimension
            (pcase operator
              ('*
               (when (> (cl-count 'length dimensions) 1)
                 (ebox-size--fail value "Multiplication needs a scalar operand"))
               (if (memq 'length dimensions) 'length 'number))
              ('/
               (unless (eq (cadr dimensions) 'number)
                 (ebox-size--fail value "Division needs a scalar divisor"))
               (when (zerop (cadr numbers))
                 (ebox-size--fail value "Division by zero"))
               (car dimensions))
              (_ (ebox-size--same-dimension arguments value))))
           (dependencies (delete-dups
                          (apply #'append (mapcar #'caddr arguments)))))
      (list dimension
            (when (cl-every #'numberp numbers)
              (ebox-size--checked-number
               (pcase operator
                 ('calc (car numbers))
                 ('+ (apply #'+ numbers))
                 ('- (apply #'- numbers))
                 ('* (apply #'* numbers))
                 ('/ (/ (float (car numbers)) (cadr numbers)))
                 ('min (apply #'min numbers))
                 ('max (apply #'max numbers))
                 ('clamp (max (nth 0 numbers)
                              (min (nth 1 numbers) (nth 2 numbers)))))
               value))
            dependencies))))

(defun ebox-size--read (value context in-math)
  "Read VALUE with CONTEXT and scalar permission IN-MATH.
The result is (DIMENSION PIXELS DEPENDENCIES); nil PIXELS is unresolved."
  (cond
   ((and in-math (ebox-size--finite-number-p value))
    (list 'number value nil))
   ((not (and (consp value) (proper-list-p value)))
    (ebox-size--fail value "Use an explicit (unit number) length or size function"))
   ((memq (car value) '(px % vw vh ch lh))
    (ebox-size--unit value context))
   ((or (memq (car value) '(calc min max clamp))
        (and in-math (memq (car value) '(+ - * /))))
    (ebox-size--math value context))
   (t (ebox-size--fail value "Unknown size unit or function"))))

(defun ebox-size--parse (value context)
  "Read a length VALUE with CONTEXT, rejecting dimensionless results."
  (let ((result (ebox-size--read value context nil)))
    (unless (eq (car result) 'length)
      (ebox-size--fail value "A size expression must produce a length"))
    result))

(defun ebox-size--try-unit (value allowed)
  "Validate unit VALUE against optional ALLOWED unit list without signaling.
Return `(length PIXELS-OR-NIL HAS-PERCENT-P)', or nil when invalid."
  (when (and (consp (cdr value))
             (null (cddr value))
             (ebox-size--finite-number-p (cadr value))
             (or (null allowed) (memq (car value) allowed)))
    (let ((unit (car value))
          (amount (cadr value)))
      (list 'length
            (and (eq unit 'px) amount)
            (eq unit '%)))))

(defun ebox-size--try-math (value allowed)
  "Validate mathematical VALUE against optional ALLOWED units without signaling.
Return `(DIMENSION NUMBER-OR-NIL HAS-PERCENT-P)', or nil when invalid."
  (let* ((operator (car value))
         (tail (cdr value))
         (count (and (proper-list-p tail) (length tail))))
    (when (and count
               (pcase operator
                 ((or '* '/) (= count 2))
                 ('clamp (= count 3))
                 ('calc (= count 1))
                 (_ (> count 0))))
      (let ((rest tail)
            (ok t)
            (has-percent nil)
            (all-numbers t)
            (length-count 0)
            arguments numbers dimensions)
        (while (and rest ok)
          (let ((parsed (ebox-size--try-read (car rest) t allowed)))
            (if (null parsed)
                (setq ok nil)
              (push parsed arguments)
              (push (car parsed) dimensions)
              (if (numberp (cadr parsed))
                  (push (cadr parsed) numbers)
                (setq all-numbers nil)
                (push nil numbers))
              (when (eq (car parsed) 'length)
                (setq length-count (1+ length-count)))
              (when (nth 2 parsed)
                (setq has-percent t))))
          (setq rest (cdr rest)))
        (when ok
          (setq arguments (nreverse arguments)
                numbers (nreverse numbers)
                dimensions (nreverse dimensions))
          (let ((dimension
                 (pcase operator
                   ('*
                    (and (<= length-count 1)
                         (if (> length-count 0) 'length 'number)))
                   ('/
                    (and (eq (cadr dimensions) 'number)
                         (numberp (cadr numbers))
                         (not (zerop (cadr numbers)))
                         (car dimensions)))
                   (_
                    (let ((first-dim (car dimensions)))
                      (and (cl-every (lambda (d) (eq d first-dim))
                                     (cdr dimensions))
                           first-dim))))))
            (when dimension
              (if (not all-numbers)
                  (list dimension nil has-percent)
                (let ((computed
                       (pcase operator
                         ('calc (car numbers))
                         ('+ (apply #'+ numbers))
                         ('- (apply #'- numbers))
                         ('* (apply #'* numbers))
                         ('/ (/ (float (car numbers)) (cadr numbers)))
                         ('min (apply #'min numbers))
                         ('max (apply #'max numbers))
                         ('clamp (max (nth 0 numbers)
                                      (min (nth 1 numbers) (nth 2 numbers)))))))
                  (when (ebox-size--finite-number-p computed)
                    (list dimension computed has-percent)))))))))))

(defun ebox-size--try-read (value in-math allowed)
  "Validate VALUE against ALLOWED units without signaling.
Permit bare finite scalars when IN-MATH is non-nil."
  (cond
   ((and in-math (ebox-size--finite-number-p value))
    (list 'number value nil))
   ((not (consp value)) nil)
   ((memq (car value) '(px % vw vh ch lh))
    (ebox-size--try-unit value allowed))
   ((or (memq (car value) '(calc min max clamp))
        (and in-math (memq (car value) '(+ - * /))))
    (ebox-size--try-math value allowed))
   (t nil)))

(defun ebox-size--try-parse (value &optional allowed)
  "Validate length VALUE against optional ALLOWED units without signaling."
  (let ((result (ebox-size--try-read value nil allowed)))
    (and (eq (car-safe result) 'length) result)))

(cl-defun ebox-size-value-p (value &optional allow-negative (allow-percent t))
  "Return non-nil when VALUE is a supported length or size expression.
Supported units are px, %, vw, vh, ch, and lh, each written (UNIT NUMBER).
Supported functions are calc, min, max, and clamp.  Inside functions,
+ and - combine like dimensions; * and / accept scalar operands.
Bare numbers, old singleton pixel lists, and keywords are not lengths.

ALLOW-NEGATIVE permits negative literal lengths; arithmetic intermediates
may always be negative.  Callers enforce the resolved property range.
ALLOW-PERCENT defaults to t; explicit nil forbids percentages anywhere
in the expression, for properties such as border widths."
  (cond
   ((not (consp value)) nil)
   ((memq (car value) '(px % vw vh ch lh))
    (and (consp (cdr value))
         (null (cddr value))
         (let ((n (cadr value)))
           (and (ebox-size--finite-number-p n)
                (or allow-negative (>= n 0))))
         (or allow-percent (not (eq (car value) '%)))
         t))
   (t
    (let ((result (ebox-size--try-parse value nil)))
      (and result
           (or allow-percent (not (nth 2 result)))
           t)))))

(defun ebox-size-value-for-axis-p (value axis)
  "Return non-nil when length VALUE is valid for size AXIS."
  (let ((allowed (or (cdr (assq axis ebox-size-axis-units))
                     (error "Unknown Ebox size axis: %S" axis))))
    (cond
     ((not (consp value)) nil)
     ((memq (car value) '(px % vw vh ch lh))
      (and (memq (car value) allowed)
           (consp (cdr value))
           (null (cddr value))
           (let ((n (cadr value)))
             (and (ebox-size--finite-number-p n) (>= n 0)))
           t))
     (t
      (and (ebox-size--try-parse value allowed) t)))))

(defun ebox-size-validate-for-axis (value property axis)
  "Return length VALUE after validating PROPERTY's size AXIS.
AXIS is inline, block, block-padding, stroke, or length as in
`ebox-size-axis-units'.
Every unit inside calc, min, max, and clamp must be allowed on that axis,
including operands whose value would later cancel out.  Invalid syntax,
negative literals, and forbidden units signal `ebox-size-error' with the
property name and allowed units.  Keywords are validated by the property."
  (let ((allowed (or (cdr (assq axis ebox-size-axis-units))
                     (error "Unknown Ebox size axis: %S" axis))))
    (unless (ebox-size-value-for-axis-p value axis)
      (signal 'ebox-size-error
              (list (format "Invalid value for %S; allowed units: %S"
                            property allowed)
                    value))))
  value)

(defun ebox-size-resolve (value context)
  "Resolve length VALUE to pixels using CONTEXT, or nil if unresolved.
CONTEXT is a plist of pixel measurements: :percent-base is the containing
block reference, :viewport-width and :viewport-height are viewport sizes,
and :ch and :lh are the effective font's zero advance and line height.
Missing or nil measurements defer resolution; zero is a valid measurement.
Fractional and negative results are preserved.  The caller owns range
clamping and display rounding.  Invalid VALUE signals `ebox-size-error'."
  (cadr (ebox-size--parse value context)))

(defun ebox-size-quantize (values)
  "Quantize nonnegative VALUES at cumulative display boundaries.
The returned whole extents preserve the floor of the combined extent instead
of losing each separate fraction.  A small tolerance absorbs floating-point
error at integer boundaries.  This is a display operation, not CSS arithmetic."
  (let ((position 0.0) (previous 0))
    (mapcar
     (lambda (value)
       (unless (and (ebox-size--finite-number-p value) (>= value 0))
         (ebox-size--fail value "Display extents must be finite and nonnegative"))
       (setq position (ebox-size--checked-number (+ position value) values))
       (let* ((boundary (floor (+ position 1e-9)))
              (extent (- boundary previous)))
         (setq previous boundary)
         extent))
     values)))

(defun ebox--viewport-units (value &optional units)
  "Return UNITS plus the viewport units, vw and vh, that VALUE refers to."
  (cond ((and (memq value '(vw vh)) (not (memq value units))) (cons value units))
        ((consp value) (ebox--viewport-units (cdr value)
                                             (ebox--viewport-units (car value) units)))
        ((vectorp value)
         (let ((i 0) (n (length value)))
           (while (< i n)
             (setq units (ebox--viewport-units (aref value i) units)
                   i (1+ i)))
           units))
        (t units)))

(defun ebox--cbh-relative-p (value)
  "Return non-nil when block-size VALUE depends on the containing height."
  (cond ((memq value '(% stretch)) t)
        ((consp value) (or (ebox--cbh-relative-p (car value))
                           (ebox--cbh-relative-p (cdr value))))))

(provide 'ebox-size)
;;; ebox-size.el ends here
