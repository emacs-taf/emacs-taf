;;; etaf-agenda-date.el --- Pure date math and formatting of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure Gregorian date arithmetic, real calendar validation, recurrence step
;; computation and Chinese date/time labels.  Shared by the parser, query
;; engine, model mutations and views so calendar semantics never drift.

;;; Code:

(require 'cl-lib)
(require 'calendar)
(require 'time-date)
(require 'etaf-agenda-i18n)

(defconst etaf-agenda-weekday-labels
  ["Sun" "Mon" "Tue" "Wed" "Thu" "Fri" "Sat"]
  "Default English weekday labels indexed by `calendar-day-of-week'.")

(defun etaf-agenda-ymd (time)
  "Return TIME's local date as an integer YYYYMMDD."
  (let ((parts (decode-time time)))
    (+ (* 10000 (nth 5 parts)) (* 100 (nth 4 parts)) (nth 3 parts))))

(defun etaf-agenda--today ()
  "Return today's date as an integer YYYYMMDD."
  (etaf-agenda-ymd (current-time)))

(defun etaf-agenda--valid-ymd-p (year month day)
  "Return non-nil when YEAR, MONTH, DAY form a real Gregorian calendar date."
  (and (integerp year) (integerp month) (integerp day)
       (<= 1900 year 2999)
       (<= 1 month 12)
       (<= 1 day (calendar-last-day-of-month month year))))

(defun etaf-agenda--ymd-string (ymd)
  "Return YMD as an ISO date string."
  (format "%04d-%02d-%02d" (/ ymd 10000) (% (/ ymd 100) 100) (% ymd 100)))

(defun etaf-agenda--day-number (ymd)
  "Return the absolute day number of YMD, an integer YYYYMMDD."
  (date-to-day (etaf-agenda--ymd-string ymd)))

(defun etaf-agenda--number->ymd (number)
  "Return the YYYYMMDD integer of absolute day NUMBER."
  (pcase-let ((`(,month ,day ,year) (calendar-gregorian-from-absolute number)))
    (+ (* 10000 year) (* 100 month) day)))

(defun etaf-agenda--weekday-of (ymd)
  "Return the `calendar-day-of-week' value of YMD."
  (calendar-day-of-week (list (% (/ ymd 100) 100) (% ymd 100) (/ ymd 10000))))

(defun etaf-agenda--shift (ymd delta)
  "Return YMD shifted by DELTA days."
  (etaf-agenda--number->ymd (+ (etaf-agenda--day-number ymd) delta)))

(defun etaf-agenda--next-weekday (today target next-week)
  "Return TODAY moved forward to weekday TARGET.
TODAY itself answers when it already is TARGET and NEXT-WEEK is nil."
  (let* ((current (etaf-agenda--weekday-of today))
         (delta (- target current)))
    (when (or (< delta 0) (and next-week (= delta 0)))
      (setq delta (+ delta 7)))
    (etaf-agenda--shift today delta)))

(defun etaf-agenda--date-label (ymd)
  "Return a localized human month-day label for YMD."
  (etaf-agenda-i18n-date-label ymd))

(defun etaf-agenda--short-date-label (ymd)
  "Return a compact MM-DD label for YMD."
  (if (not (integerp ymd))
      "—"
    (format "%02d-%02d" (% (/ ymd 100) 100) (% ymd 100))))

(defun etaf-agenda--weekday-label (ymd)
  "Return the localized weekday label of YMD."
  (etaf-agenda-i18n-weekday-label (etaf-agenda--weekday-of ymd)))

(defun etaf-agenda--iso-week (ymd)
  "Return the ISO week number of YMD."
  (let* ((day (etaf-agenda--day-number ymd))
         (dow (let ((value (etaf-agenda--weekday-of ymd)))
                (if (= value 0) 7 value)))
         (thursday (+ day (- 4 dow)))
         (year (nth 2 (calendar-gregorian-from-absolute thursday)))
         (jan1 (etaf-agenda--day-number (+ (* year 10000) 101))))
    (1+ (/ (- thursday jan1) 7))))

(defun etaf-agenda--week-start (ymd)
  "Return the Monday of YMD's week."
  (let ((dow (etaf-agenda--weekday-of ymd)))
    (etaf-agenda--shift ymd (- (if (= dow 0) 6 (1- dow))))))

(defun etaf-agenda--last-day-of-month (ymd)
  "Return the last day of YMD's month."
  (let* ((year (/ ymd 10000))
         (month (% (/ ymd 100) 100)))
    (+ (* year 10000) (* month 100) (calendar-last-day-of-month month year))))

(defun etaf-agenda--shift-month (ymd delta)
  "Return YMD moved DELTA months, clamping to the target month's last day."
  (let* ((total (+ (* (/ ymd 10000) 12) (1- (% (/ ymd 100) 100)) delta))
         (first (+ (* (/ total 12) 10000) (* (1+ (mod total 12)) 100) 1))
         (last (etaf-agenda--last-day-of-month first)))
    (min last (+ first (1- (% ymd 100))))))

(defun etaf-agenda--next-recurrence-day (ymd recurrence)
  "Return the next scheduled YYYYMMDD after YMD for RECURRENCE, or nil."
  (pcase recurrence
    ("daily" (etaf-agenda--shift ymd 1))
    ("weekdays"
     (let ((next (etaf-agenda--shift ymd 1)))
       (while (memq (etaf-agenda--weekday-of next) '(0 6))
         (setq next (etaf-agenda--shift next 1)))
       next))
    ("weekly" (etaf-agenda--shift ymd 7))
    ("monthly" (etaf-agenda--shift-month ymd 1))
    (_ nil)))

(defun etaf-agenda--clock-label (hhmm)
  "Return HHMM integer as `HH:MM', or empty string."
  (if (not (integerp hhmm))
      ""
    (format "%02d:%02d" (/ hhmm 100) (% hhmm 100))))

(defun etaf-agenda--time-range-label (at end)
  "Return `HH:MM–HH:MM' or `HH:MM' for AT and END."
  (cond ((and (integerp at) (integerp end))
         (format "%s–%s" (etaf-agenda--clock-label at)
                 (etaf-agenda--clock-label end)))
        ((integerp at) (etaf-agenda--clock-label at))
        (t nil)))

(defun etaf-agenda--duration-label (minutes)
  "Return MINUTES as a localized duration string for detail views."
  (etaf-agenda-i18n-duration-label minutes nil))

(defun etaf-agenda--short-duration-label (minutes)
  "Return MINUTES as a compact inline duration string (e.g. `30m', `1.5h')."
  (etaf-agenda-i18n-duration-label minutes t))

(provide 'etaf-agenda-date)
;;; etaf-agenda-date.el ends here
