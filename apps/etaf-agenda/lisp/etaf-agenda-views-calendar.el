;;; etaf-agenda-views-calendar.el --- Calendar page view of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Calendar page composition for `etaf-agenda' across Year (12-month grid +
;; summary footer), Month (equal-width cell grid) and 7-column Week views, plus
;; the narrow-viewport selected-day inline drawer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-date)
(require 'etaf-agenda-model)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-capture)
(require 'etaf-agenda-views-cal-cells)

(defun etaf-agenda-cal--header
    (plan mode narrow on-mode on-prev-month on-today on-next-month)
  "Render Calendar's mode switcher, period title and navigation stepper."
  (let* ((day (plist-get plan :day))
         (today (or (plist-get plan :today) (etaf-agenda--today)))
         (in-curr-period
          (pcase mode
            ('year (= (/ day 10000) (/ today 10000)))
            ('week (= (etaf-agenda--week-start day) (etaf-agenda--week-start today)))
            (_ (= (/ day 100) (/ today 100)))))
         (header-title
          (pcase mode
            ('year (or (plist-get plan :year-label)
                       (etaf-agenda-i18n-year-label (/ day 10000))))
            ('week (etaf-agenda-tr "%s · Week %d"
                                   (plist-get plan :month-label)
                                   (plist-get plan :week)))
            (_ (plist-get plan :month-label))))
         (prev-label (if narrow "‹"
                       (etaf-agenda-tr
                        (pcase mode
                          ('year "‹ Prev Year") ('week "‹ Prev Week") (_ "‹ Prev Month")))))
         (mid-label (etaf-agenda-tr
                     (pcase mode
                       ('year "This Year") ('week "This Week") (_ "This Month"))))
         (next-label (if narrow "›"
                       (etaf-agenda-tr
                        (pcase mode
                          ('year "Next Year ›") ('week "Next Week ›") (_ "Next Month ›")))))
         (mode-options (if narrow
                           (list (cons 'year (etaf-agenda-tr "Y"))
                                 (cons 'month (etaf-agenda-tr "M"))
                                 (cons 'week (etaf-agenda-tr "W")))
                         (list (cons 'year (etaf-agenda-tr "Year"))
                               (cons 'month (etaf-agenda-tr "Month"))
                               (cons 'week (etaf-agenda-tr "Week"))))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
       (box :flex-shrink 0
         (etaf-agenda-segmented :value mode :options mode-options :on-change on-mode))
       (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
       (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
         (text (expr header-title)))
       (flex :flex-direction 'row :align-items 'center :flex-shrink 0
         (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover) :on-press on-prev-month
           (text (expr prev-label)))
         (box :padding '((lh 0) (ch 1))
              :color (if in-curr-period (etaf-agenda-color :dim) (etaf-agenda-color :ink))
              :role 'button :tab-index (unless in-curr-period 0)
              :pointer (unless in-curr-period 'hand)
              :hover-style (unless in-curr-period (etaf-agenda-views--hover))
              :on-press (unless in-curr-period on-today)
           (text (expr mid-label)))
         (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover) :on-press on-next-month
           (text (expr next-label))))))))

(defun etaf-agenda-cal--year-summary-bar (plan narrow)
  "Render Year View's bottom summary and legend bar."
  (let* ((year-summary (plist-get plan :year-summary))
         (yr-num (or (plist-get year-summary :year) (/ (plist-get plan :day) 10000)))
         (yr-total (or (plist-get year-summary :total) 0))
         (yr-active (or (plist-get year-summary :active-days) 0))
         (yr-busy-m (plist-get year-summary :busiest-month))
         (yr-summary-text
          (cond
           ((<= yr-total 0)
            (etaf-agenda-tr "%d Full Year  No events or tasks" yr-num))
           ((or narrow (null yr-busy-m))
            (etaf-agenda-tr "%d Full Year · %d items · %d active days"
                            yr-num yr-total yr-active))
           (t
            (etaf-agenda-tr "%d Full Year · %d items · %d active days · Peak %s"
                            yr-num yr-total yr-active
                            (etaf-agenda-i18n-month-short yr-busy-m))))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2))
           :padding '((lh 0) (ch 1))
           :background-color (etaf-agenda-color :surface)
       (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
            :overflow 'hidden :wrap-mode 'none
            :color (etaf-agenda-color :muted)
         (text (expr yr-summary-text)))
       (flex :if (not narrow) :flex-direction 'row :align-items 'center
             :flex-shrink 0 :gap '((lh 0) (ch 1))
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text "1–2"))
         (etaf-agenda-pill :text "3–5" :fg (etaf-agenda-color :ok)
                           :bg (etaf-agenda-color :ok-soft) :bold t)
         (etaf-agenda-pill :text "6+" :fg (etaf-agenda-color :warning)
                           :bg (etaf-agenda-color :warning-soft) :bold t)
         (etaf-agenda-pill :text (if (member (etaf-agenda-current-language) '("zh-CN" "ja"))
                                     (etaf-agenda-tr "CalToday")
                                   (etaf-agenda-tr "Today"))
                           :fg (etaf-agenda-color :accent)
                           :bg (etaf-agenda-color :accent-soft) :bold t)
         (etaf-agenda-pill :text (etaf-agenda-tr "Selected")
                           :fg (etaf-agenda-color :bg)
                           :bg (etaf-agenda-color :accent) :bold t))))))

(defun etaf-agenda-cal--year-view
    (plan cal-inner-w body-rows draft-cal narrow on-pick-day on-zoom-month)
  "Render the 12-month adaptive Year Grid and summary footer."
  (let* ((year-months (plist-get plan :year-months))
         (year-cols (etaf-agenda-layout-year-columns
                     cal-inner-w
                     (etaf-agenda-plan-char-px plan (etaf-current-runtime))))
         (year-rows (/ 12 year-cols))
         (year-col-gap (if (>= cal-inner-w 94) 3 2))
         (year-card-inner (max 14 (- (/ (max 32 (- cal-inner-w (* (1- year-cols) year-col-gap)))
                                        year-cols)
                                     2)))
         (yr-grid-avail (- body-rows (+ 7 (if draft-cal 2 0))))
         (yr-tall-card (and (= year-rows 3) (>= yr-grid-avail 33)))
         (yr-card-pad-v (if yr-tall-card 1 0))
         (yr-card-lines (+ 8 (if yr-tall-card 2 0)))
         (yr-slack (max 0 (- (1+ yr-grid-avail) (* year-rows yr-card-lines))))
         (yr-row-gap (cond
                      ((> year-rows 3) 1)
                      (yr-tall-card (cond ((>= yr-slack 4) 2) ((>= yr-slack 2) 1) (t 0)))
                      (t (if (>= yr-slack 4) 2 1))))
         (yr-pre-summary-gap (if (= year-rows 3)
                                 (max 0 (- yr-slack (* (1- year-rows) yr-row-gap)))
                               0)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (column :width 'stretch :item-gap (list 'lh yr-row-gap)
         (expr
          (mapcar
           (lambda (ridx)
             (let ((slice (seq-subseq year-months
                                      (* ridx year-cols)
                                      (min 12 (* (1+ ridx) year-cols)))))
               (etaf-view
                (flex :flex-direction 'row :width 'stretch
                      :height (list 'lh yr-card-lines)
                      :gap (list '(lh 0) (list 'ch year-col-gap))
                  (expr
                   (mapcar
                    (lambda (md)
                      (etaf-view
                       (etaf-agenda-year-month-card
                        :month-data md :plan plan
                        :card-pad-v yr-card-pad-v
                        :card-hrule nil
                        :card-inner-cols year-card-inner
                        :on-pick on-pick-day
                        :on-zoom-month on-zoom-month)))
                    slice))))))
           (number-sequence 0 (1- year-rows)))))
       (box :if (> yr-pre-summary-gap 0) :height (list 'lh yr-pre-summary-gap))
       (expr (etaf-agenda-cal--year-summary-bar plan narrow))))))

(defun etaf-agenda-cal--week-view (plan cell-cols week-body-lines grid-weekdays on-pick-day)
  "Render the 7-column Week Grid."
  (let* ((day (plist-get plan :day))
         (week-days (plist-get plan :week-days))
         (sel-col (cl-position day week-days
                               :key (lambda (w) (plist-get w :day))
                               :test #'equal)))
    (etaf-view
     (flex :flex-direction 'row :width 'stretch :height (list 'lh (1+ week-body-lines))
       (expr
        (cl-mapcar
         (lambda (wd cidx)
           (etaf-view
            (etaf-agenda-week-column
             :wd wd :wd-short (nth cidx grid-weekdays) :plan plan
             :cell-cols cell-cols :body-lines week-body-lines
             :col-idx cidx :sel-col sel-col :on-pick on-pick-day)))
         week-days
         (number-sequence 0 (1- (length week-days)))))))))

(defun etaf-agenda-cal--month-view (plan cell-cols avail-lines grid-weekdays on-pick-day)
  "Render the Month Grid header and equal-width week rows."
  (let* ((day (plist-get plan :day))
         (weeks (plist-get plan :weeks))
         (nweeks (max 1 (length weeks)))
         (base-week-lines (max 3 (/ (max 0 avail-lines) nweeks)))
         (extra-week-lines (if (>= avail-lines (* 3 nweeks)) (% avail-lines nweeks) 0))
         (sel-row nil)
         (sel-col nil))
    (cl-loop for wk in weeks for r from 0 do
             (cl-loop for cell in wk for c from 0 do
                      (when (equal (plist-get cell :day) day)
                        (setq sel-row r sel-col c))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :width 'stretch :height '(lh 1)
         (expr
          (cl-mapcar
           (lambda (wl cidx)
             (etaf-view
              (box :flex-grow 1 :flex-basis '(px 0)
                   :min-width (list 'ch (max 6 cell-cols))
                   :height '(lh 1) :padding '((lh 0) (ch 1))
                   :box-sizing 'border-box
                   :border-top (etaf-agenda-views--border :line)
                   :border-left (when (= cidx 0) (etaf-agenda-views--border :line))
                   :border-right (etaf-agenda-views--border (if (= cidx 6) :line :bg))
                   :border-bottom (etaf-agenda-views--border
                                   (if (and (eql sel-row 0) (eql sel-col cidx))
                                       :accent :line))
                   :font-weight 'bold :color (etaf-agenda-color :muted)
                (text (expr wl)))))
           grid-weekdays
           (number-sequence 0 6))))
       (expr
        (cl-mapcar
         (lambda (week widx)
           (let ((is-last (= widx (1- nweeks)))
                 (row-lines (+ base-week-lines (if (< widx extra-week-lines) 1 0))))
             (etaf-view
              (flex :flex-direction 'row :width 'stretch :height (list 'lh row-lines)
                (expr
                 (cl-mapcar
                  (lambda (cell cidx)
                    (etaf-view
                     (etaf-agenda-calendar-cell
                      :cell cell :plan plan :cell-cols cell-cols
                      :week-lines row-lines
                      :first-col (= cidx 0) :last-col (= cidx 6) :last-row is-last
                      :sel-row sel-row :sel-col sel-col
                      :row-idx widx :col-idx cidx :on-pick on-pick-day)))
                  week
                  (number-sequence 0 6)))))))
         weeks
         (number-sequence 0 (1- nweeks))))))))

(defun etaf-agenda-cal--narrow-drawer
    (model plan layout on-new on-select on-toggle on-open on-edit-submit on-edit-cancel)
  "Render the inline Selected-Day Drawer on narrow Calendar viewports."
  (let* ((day-rows (plist-get plan :day-rows))
         (events (plist-get day-rows :events))
         (tasks (plist-get day-rows :tasks))
         (all-day-rows (append events tasks))
         (day (plist-get plan :day)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0) :padding '((lh 1) (ch 0) (lh 0) (ch 0))
       (column :width 'stretch :item-gap '(lh 0) :padding '((lh 0) (ch 1))
               :background-color (etaf-agenda-color :surface)
         (flex :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
             (text (expr (format "%s %s"
                                 (plist-get plan :day-label)
                                 (plist-get plan :weekday-label)))))
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                :overflow 'hidden :wrap-mode 'none :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "· %d events · %d tasks"
                                         (length events) (length tasks)))))
           (box :flex-shrink 0 :color (etaf-agenda-color :accent)
                :font-weight 'bold :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover-text :ink) :on-press on-new
             (text (expr (etaf-agenda-tr "+ Add")))))
         (expr
          (if (null all-day-rows)
              (list (etaf-view
                     (box :height '(lh 1) :color (etaf-agenda-color :dim)
                       (text (expr (etaf-agenda-tr
                                    "Nothing scheduled on this day — press a to add"))))))
            (mapcar
             (lambda (row)
               (etaf-view
                (etaf-agenda-entry-row
                 :key (plist-get row :id)
                 :model model :row row :layout layout
                 :area (plist-get plan :area) :day day :show-context nil
                 :on-select on-select :on-toggle on-toggle :on-open on-open
                 :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
             all-day-rows))))))))

(etaf-define-component etaf-agenda-calendar-page
    (&key model draft-actions on-pick-day on-zoom-month on-prev-month on-next-month on-today
          on-mode on-select on-toggle on-open on-new
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the Calendar page in Year, Month or 7-Column Week Grid mode."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (layout (plist-get plan :layout))
         (narrow (eq (plist-get layout :tier) 'narrow))
         (cell-cols (plist-get layout :cal-cell-cols))
         (cal-inner-w (plist-get layout :cal-inner-cols))
         (body-rows (plist-get layout :body-rows))
         (mode (plist-get plan :calendar-mode))
         (year-p (eq mode 'year))
         (week-p (eq mode 'week))
         (narrow-drawer-p (and narrow (not year-p)))
         (drafting (plist-get plan :drafting))
         (draft-cal (and drafting (eq (plist-get drafting :target) 'calendar)))
         (avail-lines (- body-rows (+ 5 (if draft-cal 3 0) (if narrow-drawer-p 11 0))))
         (grid-weekdays (etaf-agenda-i18n-grid-weekdays))
         (day (plist-get plan :day)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (expr (etaf-agenda-cal--header
              plan mode narrow on-mode on-prev-month on-today on-next-month))
       (box :height '(lh 1))
       (expr
        (when draft-cal
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model :day day :draft-actions draft-actions
              :placeholder (etaf-agenda-tr "Add on %s: 14:00 Review / task title..."
                                           (plist-get plan :day-label))
              :on-submit on-draft-submit :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (cond
         (year-p
          (etaf-agenda-cal--year-view
           plan cal-inner-w body-rows draft-cal narrow on-pick-day on-zoom-month))
         (week-p
          (etaf-agenda-cal--week-view
           plan cell-cols (max 8 avail-lines) grid-weekdays on-pick-day))
         (t
          (etaf-agenda-cal--month-view
           plan cell-cols avail-lines grid-weekdays on-pick-day))))
       (expr
        (when narrow-drawer-p
          (etaf-agenda-cal--narrow-drawer
           model plan layout on-new on-select on-toggle on-open
           on-edit-submit on-edit-cancel)))))))

(provide 'etaf-agenda-views-calendar)
;;; etaf-agenda-views-calendar.el ends here
