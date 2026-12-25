;;; etaf-ui-date.el --- Date picker and calendar ETAF Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Controlled date entry and month-grid calendar Components built on the
;; catalog's native text field and grid focus-group contracts.

;;; Code:

(require 'calendar)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)
(require 'etaf-ui-input)

(etaf-define-component etaf-ui-date-picker
    (&key (value etaf-ui--unsupplied) (label "Date") (placeholder "YYYY-MM-DD")
          (on-change etaf-ui--unsupplied) disabled bind)
  "Render a semantic DATE-PICKER on the catalog's native text field.
The controlled value is an ISO `YYYY-MM-DD' string or nil.  Editing is native
and in place: typing a partial date keeps the last accepted value, and
submitting rejects an invalid date with a readable error instead of writing
it."
  :render
  (let* ((input (etaf-ui--controlled-input 'etaf-ui-date-picker :value bind value on-change))
         (current (etaf-ui--reactive-value (car input)))
         (callback (cdr input)))
    (etaf-check-prop :value current
                     (or (null current)
                         (and (stringp current) (etaf-ui--input-date-p current)))
                     "nil or an ISO YYYY-MM-DD string" 'etaf-ui-date-picker)
    (etaf-node
     'etaf-text-input
     (list :value (or current "") :label label :placeholder placeholder
           :disabled disabled
           :on-change
           (lambda (text)
             (when (or (equal text "") (etaf-ui--input-date-p text))
               (when callback (funcall callback (if (equal text "") nil text)))))
           :on-submit
           (lambda (text)
             (unless (or (equal text "") (etaf-ui--input-date-p text))
               (user-error "%s must use YYYY-MM-DD" label))))
     nil)))

(defun etaf-ui--calendar-day-node (day year number name value on-change)
  "Return one calendar grid cell node for DAY in YEAR/NUMBER (month NAME)."
  (if day
      (etaf-node
       'etaf-ui-button
       (list :label (format "%2d" day)
             :variant 'ghost :width '(ch 4)
             :box-sizing 'border-box
             :padding '((lh 0) (ch 1))
             :text-align 'center
             :aria-selected (equal day value)
             :aria-label (format "%s %d" name day)
             :on-press
             (and on-change
                  (lambda ()
                    (funcall on-change (list year number day)))))
       nil)
    (etaf-node 'etaf-ui-label (list :text "  " :width '(ch 4)) nil)))

(etaf-define-component etaf-ui-calendar
    (&key (month '(2026 1)) value on-change (label "Calendar"))
  "Render a controlled month CALENDAR as (YEAR MONTH) and date VALUE.
ON-CHANGE receives (YEAR MONTH DAY)."
  :validate
  (progn
    (etaf-check-prop :month month (and (proper-list-p month) (= (length month) 2)
                                       (integerp (car month)) (integerp (cadr month))
                                       (<= 1 (cadr month) 12))
                     "a (YEAR MONTH) list" 'etaf-ui-calendar)
    (etaf-check-prop :value value (or (null value) (integerp value))
                     "an integer day or nil" 'etaf-ui-calendar)
    (etaf-check-prop :on-change on-change (or (null on-change) (functionp on-change))
                     "a function or nil" 'etaf-ui-calendar))
  :render
  (let* ((year (car month)) (number (cadr month))
         (first (mod (1- (calendar-day-of-week (list number 1 year))) 7))
         (last (calendar-last-day-of-month number year))
         (name (calendar-month-name number))
         (cells (append (make-list first nil) (number-sequence 1 last)))
         (rows (cl-loop for start from 0 below (length cells) by 7
                        collect (cl-subseq cells start (min (+ start 7) (length cells)))))
         (week-views
          (mapcar (lambda (day)
                    (etaf-node 'etaf-ui-label
                               (list :text day :variant 'muted
                                     :width '(ch 4) :text-align 'center) nil))
                  '("Mo" "Tu" "We" "Th" "Fr" "Sa" "Su")))
         (row-views
          (mapcar
           (lambda (calendar-row)
             (etaf-node 'row '(:class "etaf-calendar-row")
                        (mapcar (lambda (day)
                                  (etaf-ui--calendar-day-node
                                   day year number name value on-change))
                                calendar-row)))
           rows)))
    (etaf-node
     'column
     (list :class "etaf-calendar" :focus-group 'grid)
     (append
      (list (etaf-node 'row '(:class "etaf-calendar-row")
                       (list (etaf-node 'etaf-ui-label (list :text label :variant 'strong) nil)
                             (etaf-node 'etaf-ui-label
                                        (list :text (format "%s %d" name year)
                                              :variant 'muted) nil)))
            (etaf-node 'row '(:class "etaf-calendar-row") week-views))
      row-views)))
  :styles
  (("&" :width stretch :item-gap (lh 1))
   (".etaf-calendar-row" :item-gap (ch 1))))

(provide 'etaf-ui-date)
;;; etaf-ui-date.el ends here
