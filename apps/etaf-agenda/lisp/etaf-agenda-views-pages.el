;;; etaf-agenda-views-pages.el --- Page views of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; View projections for the six agenda pages (Today, Calendar, List, Project,
;; Habits, Review).  Each page reads only its active view projection with
;; transient selection/editing untracked, while keyed rows subscribe locally
;; so `j'/`k' navigation dirties only the two affected rows.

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
(require 'etaf-agenda-query)
(require 'etaf-agenda-model)
(require 'etaf-agenda-views-atoms)

;;; ---------------------------------------------------------------------------
;;; 1. Today Page (top-anchored capture + fine-grained keyed rows)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-migrated-row
    (&key model row index count inner-cols on-select on-open
          on-edit-submit on-edit-cancel)
  "Render one quiet migrated row on Today with selection and inline edit."
  :bindings ((m-prop (etaf-prop :model))
             (r-prop (etaf-prop :row))
             (selected-c
              (etaf-computed
               (lambda ()
                 (let ((m (etaf-value m-prop))
                       (r (etaf-value r-prop)))
                   (and m r (equal (etaf-value (plist-get m :selected))
                                   (plist-get r :id)))))
               :test #'eq :name 'etaf-agenda-mig-sel))
             (editing-c
              (etaf-computed
               (lambda ()
                 (let ((m (etaf-value m-prop))
                       (r (etaf-value r-prop)))
                   (and m r
                        (equal (etaf-value (plist-get m :editing))
                               (plist-get r :id))
                        (not (equal (etaf-value (plist-get m :inspector))
                                    (plist-get r :id))))))
               :test #'eq :name 'etaf-agenda-mig-edit)))
  :render
  (let* ((rid (plist-get row :id))
         (sel (etaf-value selected-c))
         (editing (etaf-value editing-c))
         (meta (or (plist-get row :meta) ""))
         (prefix-str (etaf-agenda-tr "Migrated %d" count))
         (budget (max 10 (- inner-cols
                            (if (= index 0) (+ (string-width prefix-str) 8) 8)
                            (string-width meta)))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 1) (lh 0) (ch 0))
           :background-color (when sel (etaf-agenda-color :select))
           :role 'button :tab-index 0 :pointer (unless editing 'hand)
           :ref (intern (concat "agenda-row-" rid))
           :number-item (list :label (or (plist-get row :title) ""))
           :on-press (lambda ()
                       (if sel
                           (when on-open (funcall on-open rid))
                         (when on-select (funcall on-select rid))))
       (box :width '(ch 1) :flex-shrink 0 :color (etaf-agenda-color :accent)
         (text (expr (if sel "▎" ""))))
       (box :width '(ch 2) :flex-shrink 0 :color (etaf-agenda-color :warning)
         (text "→"))
       (box :width '(ch 1) :flex-shrink 0 "")
       (box :if (= index 0) :flex-shrink 0
            :padding '((lh 0) (ch 2) (lh 0) (ch 0))
            :color (etaf-agenda-color :muted)
         (text (expr prefix-str)))
       (expr
        (if editing
            (etaf-view
             (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 8) :height '(lh 1)
               (etaf-text-input :bind (plist-get model :edit-draft)
                                :label (etaf-agenda-tr "Edit title")
                                :hide-label t
                                :variant 'plain
                                :width 'stretch
                                :ref 'etaf-agenda-edit
                                :on-submit on-edit-submit
                                :on-cancel on-edit-cancel
                                :on-blur on-edit-cancel)))
          (etaf-view
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                :color (if sel (etaf-agenda-color :ink) (etaf-agenda-color :muted))
                :hover-style (unless sel (etaf-agenda-views--hover-text :accent))
             (text (expr (etaf-agenda-clip-text (plist-get row :title) budget)))))))
       (box :if (not editing) :flex-shrink 0 :padding '((lh 0) (ch 0) (lh 0) (ch 2))
            :color (etaf-agenda-color :dim)
         (text (expr meta)))))))

(etaf-define-component etaf-agenda-today-page
    (&key model draft-actions on-expand-group
          on-select on-toggle on-toggle-habit on-open on-prev-day on-next-day on-today
          on-migrate-overdue on-clear-area on-rename-area on-view-list
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the calm borderless Today page with inline habit check-ins."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (expanded (plist-get plan :expanded-groups))
         (counts (plist-get plan :counts))
         (open-n (plist-get counts :open))
         (done-n (plist-get counts :done))
         (total-n (+ open-n done-n))
         (ratio (if (zerop total-n) 0.0 (/ (float done-n) total-n)))
         (day (plist-get plan :day))
         (is-today (equal day (etaf-agenda--today)))
         (layout (plist-get plan :layout))
         (narrow (eq (plist-get layout :tier) 'narrow))
         (short-p (plist-get layout :short))
         (inner-cols (plist-get layout :inner-cols))
         (area (plist-get plan :area))
         (habits (plist-get plan :habits))
         (hstats (plist-get plan :habit-stats))
         (drafting (plist-get plan :drafting))
         (draft-today (and drafting
                           (memq (plist-get drafting :target) '(tasks events notes))))
         (sections (seq-filter
                    (lambda (sec)
                      (or (not (plist-get sec :hide-when-empty))
                          (plist-get sec :rows)))
                    (plist-get plan :day-sections))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       ;; Day banner with inline [t] badge and borderless quiet stepper
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1)
             :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'main :shortcut "t")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (plist-get plan :day-label))))
         (box :flex-shrink 0 :color (etaf-agenda-color :muted)
           (text (expr (etaf-agenda-tr "%s · Week %d"
                                       (plist-get plan :weekday-label)
                                       (plist-get plan :week)))))
         (expr
          (when (and area (not (eq area 'all)))
            (list
             (etaf-view
              (box :flex-shrink 0 :height '(lh 1)
                   :role 'button :tab-index 0
                   :padding '((lh 0) (ch 1))
                   :background-color (etaf-agenda-color :accent-soft)
                   :color (etaf-agenda-color :accent)
                   :pointer 'hand
                   :on-press on-clear-area
                (text (expr (format "%s ×" (plist-get plan :area-label))))))
             (when (stringp area)
               (etaf-view
                (box :flex-shrink 0 :height '(lh 1)
                     :color (etaf-agenda-color :dim)
                     :hover-style (etaf-agenda-views--hover-text :accent)
                     :role 'button :tab-index 0 :pointer 'hand
                     :on-press (lambda () (when on-rename-area (funcall on-rename-area area)))
                  (text (expr (etaf-agenda-tr "Rename")))))))))
         (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
         (expr
          (if (not narrow)
              (etaf-view
               (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                     :gap '((lh 0) (ch 1))
                 (etaf-agenda-hbar :ratio ratio :width 8
                                   :color (etaf-agenda-color :ok))
                 (box :flex-shrink 0 :color (etaf-agenda-color :muted)
                   (text (expr (format "%d/%d" done-n total-n))))))
            (etaf-view
             (box :flex-shrink 0 :color (etaf-agenda-color :muted)
               (text (expr (format "%d/%d" done-n total-n)))))))
         ;; Quiet borderless date stepper
         (flex :flex-direction 'row :align-items 'center :flex-shrink 0
           (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover)
                :on-press on-prev-day
             (text "‹"))
           (box :padding '((lh 0) (ch 1))
                :color (if is-today (etaf-agenda-color :dim) (etaf-agenda-color :ink))
                :role 'button :tab-index (unless is-today 0)
                :pointer (unless is-today 'hand)
                :hover-style (unless is-today (etaf-agenda-views--hover))
                :on-press (unless is-today on-today)
             (text (expr (etaf-agenda-tr "Today"))))
           (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover)
                :on-press on-next-day
             (text "›"))))
       (box :height '(lh 1))
       ;; Cross-date search hits banner when searching on Today
       (expr
        (when-let* ((hits (plist-get plan :cross-date-hits))
                    (total-hits (or (plist-get hits :total) 0))
                    (other-hits (or (plist-get hits :other-days) 0)))
          (when (> other-hits 0)
            (etaf-view
             (column :width 'stretch :item-gap '(lh 0)
               (flex :flex-direction 'row :align-items 'center
                     :width 'stretch :height '(lh 1)
                     :padding '((lh 0) (ch 1))
                     :background-color (etaf-agenda-color :accent-soft)
                     :role 'button :tab-index 0 :pointer 'hand
                     :on-press on-view-list
                 (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                      :color (etaf-agenda-color :accent)
                   (text (expr (etaf-agenda-tr
                                "Cross-date search \"%s\" matched %d (%d on other dates)"
                                (plist-get plan :query) total-hits other-hits))))
                 (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :accent)
                   (text (expr (etaf-agenda-tr "View all ›")))))
               (box :height '(lh 1)))))))
       ;; Top-anchored in-place capture row with live natural-language preview
       (expr
        (when draft-today
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model
              :day day
              :draft-actions draft-actions
              :placeholder (pcase (plist-get drafting :target)
                             ('events (etaf-agenda-tr "Add event: 15:00-16:00 Design review +project"))
                             ('notes (etaf-agenda-tr "Jot a note, or prefix `? ' for a question..."))
                             (_ (etaf-agenda-tr "Add task: type title, @area +project #tag or pick chips below")))
              :on-submit on-draft-submit
              :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       ;; Sections in natural flow rhythm
       (expr
        (apply
         #'append
         (cl-mapcar
          (lambda (sec idx)
            (let* ((sid (plist-get sec :id))
                   (rows (plist-get sec :rows)))
              (if (and (eq sid 'migrated) rows)
                  (append
                   (list (etaf-view (box :height '(lh 1))))
                   (cl-mapcar
                    (lambda (row ridx)
                      (etaf-view
                       (etaf-agenda-migrated-row
                        :key (plist-get row :id)
                        :model model :row row :index ridx :count (length rows)
                        :inner-cols inner-cols
                        :on-select on-select :on-open on-open
                        :on-edit-submit on-edit-submit
                        :on-edit-cancel on-edit-cancel)))
                    rows
                    (number-sequence 0 (1- (length rows)))))
                (delq nil
                      (list
                       (when (> idx 0)
                         (etaf-view (box :height (if short-p '(lh 1) '(lh 2)))))
                       (etaf-view
                        (etaf-agenda-section-head
                         :title (plist-get sec :title)
                         :count (plist-get sec :count)
                         :accent (plist-get sec :accent)
                         :hint (when (and (eq sid 'overdue) rows) (plist-get sec :hint))
                         :on-hint (when (eq sid 'overdue) on-migrate-overdue)))
                       (when (and (not short-p) (or rows (plist-get sec :empty)))
                         (etaf-view (box :height '(lh 1))))
                       (if rows
                           (let* ((cap (etaf-agenda-group-limit
                                        expanded sid (eq sid 'migrated)
                                        (plist-get plan :group-caps)))
                                  (shown (seq-take rows cap))
                                  (hidden (- (length rows) (length shown))))
                             (etaf-view
                              (column :width 'stretch :item-gap '(lh 0)
                                (expr
                                 (mapcar
                                  (lambda (row)
                                    (etaf-view
                                     (etaf-agenda-entry-row
                                      :key (plist-get row :id)
                                      :model model :row row
                                      :layout layout :area area :day day
                                      :show-context t
                                      :on-select on-select
                                      :on-toggle on-toggle
                                      :on-open on-open
                                      :on-edit-submit on-edit-submit
                                      :on-edit-cancel on-edit-cancel)))
                                  shown))
                                (etaf-agenda-expand-row
                                 :if (> hidden 0)
                                 :group-key sid
                                 :hidden hidden
                                 :total (length rows)
                                 :on-expand on-expand-group))))
                         (when (plist-get sec :empty)
                           (etaf-view
                            (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                                 :color (etaf-agenda-color :dim)
                              (text (expr (plist-get sec :empty))))))))))))
          sections
          (number-sequence 0 (1- (length sections))))))
       ;; Inline Today Habits check-in section (replaces cluttered permanent 3rd column)
       (expr
        (when habits
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (box :height (if short-p '(lh 1) '(lh 2)))
             (etaf-agenda-section-head
              :title (etaf-agenda-tr "Today's Habits")
              :badge-text (etaf-agenda-tr "%d/%d checked in"
                                          (or (plist-get hstats :today-done) 0)
                                          (or (plist-get hstats :total) 0))
              :accent :ok)
             (box :if (not short-p) :height '(lh 1))
             (expr
              (mapcar
               (lambda (h)
                 (let ((hid (plist-get h :id))
                       (tdone (plist-get h :today-done)))
                   (etaf-view
                    (flex :flex-direction 'row :align-items 'center
                          :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
                          :padding etaf-agenda-views--row-pad
                          :role 'button :tab-index 0 :pointer 'hand
                          :on-press (lambda ()
                                      (when on-toggle-habit
                                        (funcall on-toggle-habit hid day)))
                      (box :width '(ch 2) :flex-shrink 0 "")
                      (box :width '(ch 2) :flex-shrink 0
                        (etaf-check-mark :state (if tdone 'done 'empty)
                                         :color (if tdone
                                                    (etaf-agenda-color :ok)
                                                  (etaf-agenda-color :accent))))
                      (box :width '(ch 1) :flex-shrink 0 "")
                      (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                           :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                           :color (if tdone (etaf-agenda-color :dim) (etaf-agenda-color :ink))
                           :hover-style (etaf-agenda-views--hover-text :accent)
                        (text (expr (plist-get h :title))))
                      (box :flex-shrink 0 :color (if tdone (etaf-agenda-color :ok)
                                                   (etaf-agenda-color :muted))
                        (text (expr (format "%d/%d"
                                            (plist-get h :measured)
                                            (plist-get h :target)))))))))
               habits))))))))))

;;; ---------------------------------------------------------------------------
;;; 2. Calendar Page (Year, Month and 7-Column Week Grid)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-calendar-cell
    (&key cell plan cell-cols week-lines first-col last-col last-row
          sel-row sel-col row-idx col-idx on-pick)
  "Render one equal-width day cell of the month grid with zero-jitter borders."
  :render
  (let* ((cell-day (plist-get cell :day))
         (selected (equal cell-day (plist-get plan :day)))
         (is-today (plist-get cell :today))
         (in-month (plist-get cell :in-month))
         (chips (plist-get cell :chips))
         (room (max 1 (- week-lines 1)))
         (extra (max 0 (- (length chips) room)))
         (chip-budget (max 4 (- cell-cols 4)))
         (b-left (when first-col
                   (etaf-agenda-views--border
                    (if (and (eql row-idx sel-row) (eql sel-col 0))
                        :accent :line))))
         (b-right (etaf-agenda-views--border
                   (cond
                    (last-col
                     (if (and (eql row-idx sel-row) (eql sel-col col-idx))
                         :accent :line))
                    ((and (eql row-idx sel-row)
                          (or (eql sel-col col-idx)
                              (eql sel-col (1+ col-idx))))
                     :accent)
                    (t :line-soft))))
         (b-bottom (etaf-agenda-views--border
                    (cond
                     (last-row
                      (if (and (eql row-idx sel-row) (eql sel-col col-idx))
                          :accent :line))
                     ((and (eql col-idx sel-col)
                           (or (eql sel-row row-idx)
                               (eql sel-row (1+ row-idx))))
                      :accent)
                     (t :line-soft)))))
    (etaf-view
     (flex :flex-direction 'column
           :flex-grow 1 :flex-basis '(px 0) :min-width (list 'ch (max 6 cell-cols))
           :height (list 'lh week-lines)
           :box-sizing 'border-box :overflow 'hidden
           :background-color (when selected (etaf-agenda-color :accent-soft))
           :border-left b-left
           :border-right b-right
           :border-bottom b-bottom
           :role 'button :tab-index 0 :pointer nil
           :on-press (lambda () (when on-pick (funcall on-pick cell-day)))
       (column :width 'stretch :item-gap '(lh 0) :padding '((lh 0) (ch 1))
         (flex :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1)
           (box :flex-shrink 0
                :font-weight (if (or selected is-today) 'bold 'normal)
                :color (cond ((or selected is-today) (etaf-agenda-color :accent))
                             ((not in-month) (etaf-agenda-color :dim))
                             (t (etaf-agenda-color :ink)))
             (text (expr (number-to-string (% cell-day 100)))))
           (box :if (and is-today (>= cell-cols 11)) :flex-shrink 0
                :padding '((lh 0) (ch 0) (lh 0) (ch 1))
                :font-weight 'bold
                :color (etaf-agenda-color :accent)
             (text (expr (etaf-agenda-tr "Now"))))
           (box :flex-grow 1 :flex-basis '(px 0) "")
           (box :if (> extra 0) :flex-shrink 0
                :color (if selected (etaf-agenda-color :accent) (etaf-agenda-color :muted))
             (text (expr (format "+%d" extra)))))
         (expr
          (mapcar
           (lambda (chip)
             (let* ((ckind (plist-get chip :kind))
                    (cdone (plist-get chip :done))
                    (cprio (plist-get chip :priority))
                    (dot (if (equal ckind "event") "│ " "▪ "))
                    (dcol (cond (cdone (etaf-agenda-color :ok))
                                ((equal ckind "event") (etaf-agenda-color :info))
                                ((eql cprio 1) (etaf-agenda-color :danger))
                                ((eql cprio 2) (etaf-agenda-color :warning))
                                (t (etaf-agenda-color :accent))))
                    (label (if (plist-get chip :time-short)
                               (format "%s %s" (plist-get chip :time-short)
                                       (plist-get chip :title))
                             (plist-get chip :title))))
               (etaf-view
                (flex :flex-direction 'row :align-items 'center
                      :width 'stretch :height '(lh 1) :overflow 'hidden
                  (box :flex-shrink 0 :color dcol (text (expr dot)))
                  (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                       :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                       :color (if cdone (etaf-agenda-color :dim) (etaf-agenda-color :muted))
                    (text (expr (etaf-agenda-clip-text label chip-budget))))))))
           (seq-take chips room))))))))

(etaf-define-component etaf-agenda-week-column
    (&key wd wd-short plan cell-cols body-lines col-idx sel-col on-pick)
  "Render one full-height equal-width day column in the 7-column Week Grid."
  :render
  (let* ((cell-day (plist-get wd :day))
         (selected (equal cell-day (plist-get plan :day)))
         (is-today (plist-get wd :today))
         (events (plist-get wd :events))
         (tasks (plist-get wd :tasks))
         (ev-n (length events))
         (tk-n (length tasks))
         (total (+ ev-n tk-n))
         (col-bg (if selected (etaf-agenda-color :accent-soft) (etaf-agenda-color :bg)))
         (card-bg (if selected (etaf-agenda-color :surface2) (etaf-agenda-color :info-soft)))
         (trim (list '(px 1) 'solid col-bg))
         (has-div (and (> ev-n 0) (> tk-n 0)))
         (card-h (if (and (>= body-lines 10)
                          (or (<= (+ (* 2 ev-n) (if has-div 1 0) tk-n) body-lines)
                              (<= (* 2 ev-n) (max 4 (- body-lines 4)))))
                     2
                   1))
         (max-ev (min ev-n (max 0 (/ (max 0 (- body-lines (if (> tk-n 0) 2 0))) card-h))))
         (used-ev (* max-ev card-h))
         (rem-after-ev (max 0 (- body-lines used-ev (if (and (> max-ev 0) (> tk-n 0)) 1 0))))
         (need-overflow (or (< max-ev ev-n) (> tk-n rem-after-ev)))
         (tk-room (if need-overflow (max 0 (1- rem-after-ev)) rem-after-ev))
         (ev-show (seq-take events max-ev))
         (tk-show (seq-take tasks (min tk-n tk-room)))
         (hidden (max 0 (- total (+ (length ev-show) (length tk-show)))))
         (show-div (and (> (length ev-show) 0) (or (> (length tk-show) 0) (> hidden 0))))
         (text-budget (max 4 (- cell-cols 4)))
         (card-budget (max 4 (- cell-cols 5)))
         (b-left (when (eql col-idx 0)
                   (etaf-agenda-views--border (if (eql sel-col 0) :accent :line))))
         (b-right (etaf-agenda-views--border
                   (cond
                    ((eql col-idx 6) (if (eql sel-col 6) :accent :line))
                    ((or (eql sel-col col-idx) (eql sel-col (1+ col-idx))) :accent)
                    (t :line-soft))))
         (b-top (etaf-agenda-views--border (if selected :accent :line)))
         (b-bottom (etaf-agenda-views--border (if selected :accent :line))))
    (etaf-view
     (flex :flex-direction 'column
           :flex-grow 1 :flex-basis '(px 0) :min-width (list 'ch (max 6 cell-cols))
           :height (list 'lh (1+ body-lines))
           :box-sizing 'border-box :overflow 'hidden
           :background-color (when selected (etaf-agenda-color :accent-soft))
           :border-top b-top
           :border-bottom b-bottom
           :border-left b-left
           :border-right b-right
           :role 'button :tab-index 0 :pointer nil
           :on-press (lambda () (when on-pick (funcall on-pick cell-day)))
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 1))
             :border-bottom (etaf-agenda-views--border (if selected :accent :line))
         (box :flex-shrink 0 :font-weight 'bold
              :color (if (or selected is-today)
                         (etaf-agenda-color :accent)
                       (etaf-agenda-color :muted))
           (text (expr wd-short)))
         (box :width '(ch 1) :flex-shrink 0 "")
         (box :flex-shrink 0 :font-weight 'bold
              :color (if (or selected is-today)
                         (etaf-agenda-color :accent)
                       (etaf-agenda-color :ink))
           (text (expr (number-to-string (% cell-day 100)))))
         (box :if (and is-today (>= cell-cols 13)) :flex-shrink 0
              :padding '((lh 0) (ch 0) (lh 0) (ch 1))
              :font-weight 'bold :color (etaf-agenda-color :accent)
           (text (expr (etaf-agenda-tr "Now"))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :if (and (> total 0) (>= cell-cols 9)) :flex-shrink 0
              :color (if selected (etaf-agenda-color :accent) (etaf-agenda-color :dim))
           (text (expr (number-to-string total)))))
       (column :width 'stretch :height (list 'lh body-lines)
               :item-gap '(lh 0) :padding '((lh 0) (ch 1)) :overflow 'hidden
         (expr
          (mapcar
           (lambda (row)
             (let* ((tlabel (plist-get row :time-label))
                    (tshort (if (and tlabel (>= (length tlabel) 5))
                                (substring tlabel 0 5)
                              (etaf-agenda-tr "All day")))
                    (title (or (plist-get row :title) "")))
               (if (= card-h 2)
                   (etaf-view
                    (flex :flex-direction 'row :width 'stretch :height '(lh 2)
                          :background-color card-bg
                          :border-top trim :border-bottom trim
                          :overflow 'hidden
                      (column :width '(ch 1) :height '(lh 2) :flex-shrink 0
                              :item-gap '(lh 0) :color (etaf-agenda-color :info)
                        (box :height '(lh 1) (text "▎"))
                        (box :height '(lh 1) (text "▎")))
                      (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                              :height '(lh 2) :item-gap '(lh 0) :overflow 'hidden
                        (box :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                             :font-weight 'bold :color (etaf-agenda-color :info)
                          (text (expr (etaf-agenda-clip-text tshort card-budget))))
                        (box :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                             :color (etaf-agenda-color :ink)
                          (text (expr (etaf-agenda-clip-text title card-budget)))))))
                 (etaf-view
                  (flex :flex-direction 'row :align-items 'center
                        :width 'stretch :height '(lh 1)
                        :background-color card-bg
                        :border-top trim :border-bottom trim
                        :overflow 'hidden
                    (box :width '(ch 1) :flex-shrink 0 :color (etaf-agenda-color :info)
                      (text "▎"))
                    (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                         :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                         :color (etaf-agenda-color :ink)
                      (text (expr (etaf-agenda-clip-text
                                   (format "%s %s" tshort title) card-budget)))))))))
           ev-show))
         (expr
          (when show-div
            (list (etaf-view (etaf-agenda-hrule :color :line-soft)))))
         (expr
          (mapcar
           (lambda (row)
             (let* ((done (plist-get row :done))
                    (prio (plist-get row :priority))
                    (dcol (cond (done (etaf-agenda-color :ok))
                                ((eql prio 1) (etaf-agenda-color :danger))
                                ((eql prio 2) (etaf-agenda-color :warning))
                                (t (etaf-agenda-color :accent)))))
               (etaf-view
                (flex :flex-direction 'row :align-items 'center
                      :width 'stretch :height '(lh 1) :overflow 'hidden
                  (box :flex-shrink 0 :color dcol (text "▪ "))
                  (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                       :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                       :color (if done (etaf-agenda-color :dim) (etaf-agenda-color :muted))
                    (text (expr (etaf-agenda-clip-text
                                 (or (plist-get row :title) "") text-budget))))))))
           tk-show))
         (box :if (> hidden 0) :height '(lh 1) :wrap-mode 'none :overflow 'hidden
              :color (etaf-agenda-color :accent)
           (text (expr (etaf-agenda-tr "+%d more" hidden)))))))))

(etaf-define-component etaf-agenda-year-month-card
    (&key month-data plan card-pad-v card-hrule card-inner-cols on-pick on-zoom-month)
  "Render one floating mini-month card in the 12-month Year Grid."
  :render
  (let* ((m (plist-get month-data :month))
         (ym (plist-get month-data :ym))
         (m-count (plist-get month-data :count))
         (weeks (plist-get month-data :weeks))
         (cur-day (plist-get plan :day))
         (today (or (plist-get plan :today) (etaf-agenda--today)))
         (dark-p (plist-get (etaf-agenda-palette) :dark))
         (sel-month (= ym (/ cur-day 100)))
         (curr-month (= ym (/ today 100)))
         (first-day (+ (* ym 100) 1))
         (pad-v (or card-pad-v 0))
         (use-hrule (not (null card-hrule)))
         (card-lines (+ 8 (if use-hrule 1 0) (if (> pad-v 0) 2 0)))
         (card-bg (if sel-month (etaf-agenda-color :surface) (etaf-agenda-color :bg)))
         (pill-trim (list '(px 1) 'solid card-bg))
         (caps (etaf-display-capabilities))
         (gui-p (plist-get caps :graphic))
         (char-px (if gui-p
                      (max 6 (or (plist-get caps :cell-width) 8))
                    1))
         (inner-cols (or card-inner-cols 18))
         (pill-pad-px (cond ((not gui-p) 0)
                            ((>= inner-cols 21) 3)
                            ((>= inner-cols 19) 2)
                            (t 0)))
         (cell-w (if (> pill-pad-px 0)
                     (list 'px (+ (* 2 char-px) (* 2 pill-pad-px)))
                   '(ch 2)))
         (cell-pad (list '(lh 0) (list 'px pill-pad-px)))
         (month-title (etaf-agenda-i18n-month-short m))
         (idle-fg (if dark-p (etaf-agenda-color :dim) (etaf-agenda-color :muted))))
    (etaf-view
     (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 16)
             :height (list 'lh card-lines) :item-gap '(lh 0)
             :padding (list (list 'lh pad-v) '(ch 1))
             :border-radius (when (and gui-p sel-month) '(px 5))
             :box-sizing 'border-box
             :background-color (when sel-month (etaf-agenda-color :surface))
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (box :flex-shrink 0 :font-weight 'bold
              :color (if (or sel-month curr-month)
                         (etaf-agenda-color :accent)
                       (etaf-agenda-color :ink))
              :role 'button :tab-index 0 :pointer 'hand
              :help-echo (etaf-agenda-tr "Open %s month view" month-title)
              :hover-style (unless (or sel-month curr-month)
                             (etaf-agenda-views--hover-text :accent))
              :on-press (lambda () (when on-zoom-month (funcall on-zoom-month first-day)))
           (text (expr month-title)))
         (box :if curr-month :flex-shrink 0 :height '(lh 1)
              :color (etaf-agenda-color :accent)
           (text (expr (if (>= inner-cols 20)
                           (etaf-agenda-tr "· Current")
                         "•"))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :if (> m-count 0) :flex-shrink 0
              :color (if sel-month (etaf-agenda-color :accent) (etaf-agenda-color :muted))
           (text (expr (if (>= inner-cols 20)
                           (etaf-agenda-tr "%d items" m-count)
                         (number-to-string m-count))))))
       (etaf-agenda-hrule :if use-hrule
                          :color (if sel-month :accent :line-soft))
       (flex :flex-direction 'row :justify-content 'space-between :align-items 'center
             :width 'stretch :height '(lh 1)
         (expr
          (mapcar (lambda (wl)
                    (etaf-view
                     (box :width cell-w :padding cell-pad :flex-shrink 0 :height '(lh 1)
                          :text-align 'right :color (etaf-agenda-color :dim)
                       (text (expr wl)))))
                  (etaf-agenda-i18n-grid-weekdays))))
       (expr
        (mapcar
         (lambda (wk)
           (etaf-view
            (flex :flex-direction 'row :justify-content 'space-between :align-items 'center
                  :width 'stretch :height '(lh 1)
              (expr
               (mapcar
                (lambda (cell)
                  (if (null cell)
                      (etaf-view (box :width cell-w :padding cell-pad
                                      :flex-shrink 0 :height '(lh 1) ""))
                    (let* ((d (plist-get cell :day))
                           (dom (plist-get cell :dom))
                           (is-sel (equal d cur-day))
                           (is-today (plist-get cell :today))
                           (cnt (plist-get cell :count))
                           (interactive-day (or sel-month is-today (> cnt 0)))
                           (bg (cond (is-sel (etaf-agenda-color :accent))
                                     (is-today (etaf-agenda-color :accent-soft))
                                     ((>= cnt 6) (etaf-agenda-color :warning-soft))
                                     ((>= cnt 3) (etaf-agenda-color :ok-soft))
                                     (t nil)))
                           (fg (cond (is-sel (etaf-agenda-color :bg))
                                     (is-today (etaf-agenda-color :accent))
                                     ((>= cnt 6) (etaf-agenda-color :warning))
                                     ((>= cnt 3) (etaf-agenda-color :ok))
                                     ((>= cnt 1) (etaf-agenda-color :ink))
                                     (t idle-fg)))
                           (fw (if (or is-sel is-today (>= cnt 1)) 'bold 'normal)))
                      (etaf-view
                       (box :width cell-w :padding cell-pad :flex-shrink 0 :height '(lh 1)
                            :text-align 'right
                            :background-color bg
                            :border-top (when bg pill-trim)
                            :border-bottom (when bg pill-trim)
                            :color fg :font-weight fw
                            :role (when interactive-day 'button)
                            :tab-index (when interactive-day 0)
                            :pointer (when interactive-day 'hand)
                            :help-echo (when interactive-day
                                         (etaf-agenda-tr
                                          "%s · %d items (click to select, click again for month)"
                                          (etaf-agenda--date-label d) cnt))
                            :on-press (when interactive-day
                                        (lambda ()
                                          (if is-sel
                                              (when on-zoom-month (funcall on-zoom-month d))
                                            (when on-pick (funcall on-pick d)))))
                         (text (expr (number-to-string dom))))))))
                wk)))))
         weeks))))))

(etaf-define-component etaf-agenda-calendar-page
    (&key model draft-actions on-pick-day on-zoom-month on-prev-month on-next-month on-today
          on-mode on-select on-toggle on-open on-new
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the Calendar page in Year, Month or 7-Column Week Grid mode."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (layout (plist-get plan :layout))
         (tier (plist-get layout :tier))
         (narrow (eq tier 'narrow))
         (cell-cols (plist-get layout :cal-cell-cols))
         (cal-inner-w (plist-get layout :cal-inner-cols))
         (body-rows (plist-get layout :body-rows))
         (mode (plist-get plan :calendar-mode))
         (year-p (eq mode 'year))
         (week-p (eq mode 'week))
         (narrow-drawer-p (and narrow (not year-p)))
         (day-rows (plist-get plan :day-rows))
         (weeks (plist-get plan :weeks))
         (nweeks (max 1 (length weeks)))
         (year-months (plist-get plan :year-months))
         (year-summary (plist-get plan :year-summary))
         (drafting (plist-get plan :drafting))
         (draft-cal (and drafting (eq (plist-get drafting :target) 'calendar)))
         (avail-lines (- body-rows (+ 5 (if draft-cal 3 0) (if narrow-drawer-p 11 0))))
         (base-week-lines (max 3 (/ (max 0 avail-lines) nweeks)))
         (extra-week-lines (if (>= avail-lines (* 3 nweeks))
                               (% avail-lines nweeks)
                             0))
         (week-body-lines (max 8 avail-lines))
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
         (yr-card-hrule nil)
         (yr-card-lines (+ 8 (if yr-tall-card 2 0)))
         (yr-summary-hrule nil)
         (yr-effective-avail (+ yr-grid-avail (if yr-summary-hrule 0 1)))
         (yr-slack (max 0 (- yr-effective-avail (* year-rows yr-card-lines))))
         (yr-row-gap
          (cond
           ((> year-rows 3) 1)
           (yr-tall-card
            (cond ((>= yr-slack 4) 2)
                  ((>= yr-slack 2) 1)
                  (t 0)))
           (t (if (>= yr-slack 4) 2 1))))
         (yr-pre-summary-gap
          (if (= year-rows 3)
              (max 0 (- yr-slack (* (1- year-rows) yr-row-gap)))
            0))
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
                            (etaf-agenda-i18n-month-short yr-busy-m)))))
         (week-days (plist-get plan :week-days))
         (grid-weekdays (etaf-agenda-i18n-grid-weekdays))
         (day (plist-get plan :day))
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
                          ('year "‹ Prev Year")
                          ('week "‹ Prev Week")
                          (_ "‹ Prev Month")))))
         (mid-label (etaf-agenda-tr
                     (pcase mode
                       ('year "This Year")
                       ('week "This Week")
                       (_ "This Month"))))
         (next-label (if narrow "›"
                       (etaf-agenda-tr
                        (pcase mode
                          ('year "Next Year ›")
                          ('week "Next Week ›")
                          (_ "Next Month ›")))))
         (mode-options (if narrow
                           (list (cons 'year (etaf-agenda-tr "Y"))
                                 (cons 'month (etaf-agenda-tr "M"))
                                 (cons 'week (etaf-agenda-tr "W")))
                         (list (cons 'year (etaf-agenda-tr "Year"))
                               (cons 'month (etaf-agenda-tr "Month"))
                               (cons 'week (etaf-agenda-tr "Week"))))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'main :shortcut "t")
         (box :flex-shrink 0
           (etaf-agenda-segmented :value mode
                                  :options mode-options
                                  :on-change on-mode))
         (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr header-title)))
         (flex :flex-direction 'row :align-items 'center :flex-shrink 0
           (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover)
                :on-press on-prev-month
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
                :hover-style (etaf-agenda-views--hover)
                :on-press on-next-month
             (text (expr next-label)))))
       (box :height '(lh 1))
       (expr
        (when draft-cal
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model
              :day day
              :draft-actions draft-actions
              :placeholder (etaf-agenda-tr "Add on %s: 14:00 Review / task title..."
                                           (plist-get plan :day-label))
              :on-submit on-draft-submit
              :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (cond
         (year-p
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
                              :card-hrule yr-card-hrule
                              :card-inner-cols year-card-inner
                              :on-pick on-pick-day
                              :on-zoom-month on-zoom-month)))
                          slice))))))
                 (number-sequence 0 (1- year-rows)))))
             (box :if (> yr-pre-summary-gap 0)
                  :height (list 'lh yr-pre-summary-gap))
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
                 (etaf-agenda-pill :text "3–5"
                                   :fg (etaf-agenda-color :ok)
                                   :bg (etaf-agenda-color :ok-soft)
                                   :bold t)
                 (etaf-agenda-pill :text "6+"
                                   :fg (etaf-agenda-color :warning)
                                   :bg (etaf-agenda-color :warning-soft)
                                   :bold t)
                 (etaf-agenda-pill :text (if (member (etaf-agenda-current-language)
                                                     '("zh-CN" "ja"))
                                             (etaf-agenda-tr "CalToday")
                                           (etaf-agenda-tr "Today"))
                                   :fg (etaf-agenda-color :accent)
                                   :bg (etaf-agenda-color :accent-soft)
                                   :bold t)
                 (etaf-agenda-pill :text (etaf-agenda-tr "Selected")
                                   :fg (etaf-agenda-color :bg)
                                   :bg (etaf-agenda-color :accent)
                                   :bold t))))))
         (week-p
          (let ((sel-col (cl-position day week-days
                                      :key (lambda (w) (plist-get w :day))
                                      :test #'equal)))
            (etaf-view
             (flex :flex-direction 'row :width 'stretch
                   :height (list 'lh (1+ week-body-lines))
               (expr
                (cl-mapcar
                 (lambda (wd cidx)
                   (etaf-view
                    (etaf-agenda-week-column
                     :wd wd
                     :wd-short (nth cidx grid-weekdays)
                     :plan plan
                     :cell-cols cell-cols
                     :body-lines week-body-lines
                     :col-idx cidx
                     :sel-col sel-col
                     :on-pick on-pick-day)))
                 week-days
                 (number-sequence 0 (1- (length week-days)))))))))
         (t
          (let ((sel-row nil) (sel-col nil))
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
                           :border-left (when (= cidx 0)
                                          (etaf-agenda-views--border :line))
                           :border-right (etaf-agenda-views--border
                                          (if (= cidx 6) :line :bg))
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
                      (flex :flex-direction 'row :width 'stretch
                            :height (list 'lh row-lines)
                        (expr
                         (cl-mapcar
                          (lambda (cell cidx)
                            (etaf-view
                             (etaf-agenda-calendar-cell
                              :cell cell :plan plan
                              :cell-cols cell-cols
                              :week-lines row-lines
                              :first-col (= cidx 0)
                              :last-col (= cidx 6)
                              :last-row is-last
                              :sel-row sel-row
                              :sel-col sel-col
                              :row-idx widx
                              :col-idx cidx
                              :on-pick on-pick-day)))
                          week
                          (number-sequence 0 6)))))))
                 weeks
                 (number-sequence 0 (1- nweeks))))))))))
       ;; Narrow Calendar inline Selected-Day Drawer (replaces hidden right rail)
       (expr
        (when narrow-drawer-p
          (let* ((events (plist-get day-rows :events))
                 (tasks (plist-get day-rows :tasks))
                 (all-day-rows (append events tasks)))
            (etaf-view
             (column :width 'stretch :item-gap '(lh 0)
                     :padding '((lh 1) (ch 0) (lh 0) (ch 0))
               (column :width 'stretch :item-gap '(lh 0)
                       :padding '((lh 0) (ch 1))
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
                        :hover-style (etaf-agenda-views--hover-text :ink)
                        :on-press on-new
                     (text (expr (etaf-agenda-tr "+ Add")))))
                 (expr
                  (if (null all-day-rows)
                      (list (etaf-view (box :height '(lh 1) :color (etaf-agenda-color :dim)
                                         (text (expr (etaf-agenda-tr "Nothing scheduled on this day — press a to add"))))))
                    (mapcar
                     (lambda (row)
                       (etaf-view
                        (etaf-agenda-entry-row
                         :key (plist-get row :id)
                         :model model :row row :layout layout
                         :area (plist-get plan :area) :day day
                         :show-context nil
                         :on-select on-select :on-toggle on-toggle :on-open on-open
                         :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                     all-day-rows)))))))))))))

;;; ---------------------------------------------------------------------------
;;; 3. List Page (keyed rows, clean overdue semantics)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-list-page
    (&key model draft-actions on-expand-group
          on-grouping on-toggle-completed on-select on-toggle on-open
          on-clear-area on-rename-area on-delete-area
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the calm borderless List page."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (expanded (plist-get plan :expanded-groups))
         (groups (plist-get plan :list-groups))
         (total (apply #'+ (mapcar (lambda (g) (plist-get g :count)) groups)))
         (show-done (plist-get plan :show-completed))
         (layout (plist-get plan :layout))
         (short-p (plist-get layout :short))
         (area (plist-get plan :area))
         (day (plist-get plan :day))
         (grouping (plist-get plan :grouping))
         (drafting (plist-get plan :drafting)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'main :shortcut "t")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (etaf-agenda-tr "List"))))
         (box :width '(ch 1) :flex-shrink 0 "")
         (box :flex-shrink 0
           (etaf-agenda-segmented :value grouping
                                  :options (list (cons 'time (etaf-agenda-tr "Time"))
                                                 (cons 'area (etaf-agenda-tr "Area"))
                                                 (cons 'project (etaf-agenda-tr "Project"))
                                                 (cons 'status (etaf-agenda-tr "Status")))
                                  :on-change on-grouping))
         (expr
          (when (and area (not (eq area 'all)))
            (list
             (etaf-view
              (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
                   :background-color (etaf-agenda-color :accent-soft)
                   :color (etaf-agenda-color :accent)
                   :role 'button :tab-index 0 :pointer 'hand
                   :on-press on-clear-area
                (text (expr (format "%s ×" (plist-get plan :area-label))))))
             (when (stringp area)
               (etaf-view
                (box :flex-shrink 0 :height '(lh 1)
                     :color (etaf-agenda-color :dim)
                     :hover-style (etaf-agenda-views--hover-text :accent)
                     :role 'button :tab-index 0 :pointer 'hand
                     :on-press (lambda () (when on-rename-area (funcall on-rename-area area)))
                  (text (expr (etaf-agenda-tr "Rename"))))))
             (when (stringp area)
               (etaf-view
                (box :flex-shrink 0 :height '(lh 1)
                     :color (etaf-agenda-color :dim)
                     :hover-style (etaf-agenda-views--hover-text :danger)
                     :role 'button :tab-index 0 :pointer 'hand
                     :on-press (lambda () (when on-delete-area (funcall on-delete-area area)))
                  (text (expr (etaf-agenda-tr "Delete")))))))))
         (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
         (box :flex-shrink 0 :color (etaf-agenda-color :dim)
           (text (expr (etaf-agenda-tr "%d total" total))))
         (box :flex-shrink 0 :padding '((lh 0) (ch 0) (lh 0) (ch 1))
              :color (etaf-agenda-color :muted)
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover-text :ink)
              :on-press on-toggle-completed
           (text (expr (etaf-agenda-tr (if show-done "✓ Show Done" "○ Hide Done"))))))
       (box :height '(lh 1))
       (expr
        (when (and drafting (eq (plist-get drafting :target) 'list))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row :model model
                                      :draft-actions draft-actions
                                      :on-submit on-draft-submit
                                      :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (if (null groups)
            (list (etaf-view
                   (etaf-empty :title (etaf-agenda-tr "No matching items")
                               :description (etaf-agenda-tr "Press a to add a task, or adjust search and area filters."))))
          (apply
           #'append
           (cl-mapcar
            (lambda (grp idx)
              (let* ((gid (plist-get grp :id))
                     (gtitle (plist-get grp :title))
                     (grows (plist-get grp :rows))
                     (archive-p (or (plist-get grp :archive)
                                    (memq (plist-get grp :key) '(done history))))
                     (cap (etaf-agenda-group-limit
                           expanded gid archive-p (plist-get plan :group-caps)))
                     (shown (seq-take grows cap))
                     (hidden (- (length grows) (length shown))))
                (delq nil
                      (list
                       (when (> idx 0)
                         (etaf-view (box :height (if short-p '(lh 1) '(lh 2)))))
                       (etaf-view
                        (etaf-agenda-section-head
                         :title gtitle
                         :count (plist-get grp :count)
                         :accent (plist-get grp :accent)))
                       (when (not short-p)
                         (etaf-view (box :height '(lh 1))))
                       (etaf-view
                        (column :width 'stretch :item-gap '(lh 0)
                          (expr
                           (mapcar
                            (lambda (row)
                              (etaf-view
                               (etaf-agenda-entry-row
                                :key (plist-get row :id)
                                :model model :row row
                                :layout layout :area area :day day
                                :show-context (not (memq grouping '(area project)))
                                :on-select on-select :on-toggle on-toggle :on-open on-open
                                :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                            shown))
                          (etaf-agenda-expand-row
                           :if (> hidden 0)
                           :group-key gid
                           :hidden hidden
                           :total (length grows)
                           :on-expand on-expand-group)))))))
            groups
            (number-sequence 0 (1- (length groups)))))))))))

;;; ---------------------------------------------------------------------------
;;; 4. Project Page (keyed rows + actionable completion progress)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-project-page
    (&key model draft-actions on-expand-group
          on-select on-toggle on-open on-add-stage on-add-task-in-stage
          on-add-project on-edit-project on-archive-project on-delete-project
          on-rename-stage on-delete-stage
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the calm borderless Project page with natural in-place editing."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (expanded (plist-get plan :expanded-groups))
         (proj (plist-get plan :project-plan))
         (pid (plist-get proj :id))
         (goal (or (plist-get proj :goal) ""))
         (done (plist-get proj :done))
         (total (plist-get proj :total))
         (pct (plist-get proj :progress))
         (stages (plist-get proj :stages))
         (loose (plist-get proj :loose))
         (drafting (plist-get plan :drafting))
         (layout (plist-get plan :layout))
         (area (plist-get plan :area))
         (day (plist-get plan :day))
         (short-p (plist-get layout :short))
         (inner-cols (plist-get layout :inner-cols))
         (pct-str (format "%d/%d · %d%%" done total pct))
         (bar-cols (max 14 (- inner-cols (string-width pct-str) 3))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (expr
        (if (null pid)
            (etaf-view
             (column :width 'stretch :item-gap '(lh 0)
               (flex :flex-direction 'row :align-items 'center
                     :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
                 (etaf-region-badge :region-id 'main :shortcut "t")
                 (box :font-weight 'bold :color (etaf-agenda-color :ink)
                   (text (expr (etaf-agenda-tr "Projects")))))
               (box :height '(lh 1))
               (expr
                (when (and drafting (eq (plist-get drafting :target) 'project))
                  (etaf-view
                   (column :width 'stretch :item-gap '(lh 0)
                     (etaf-agenda-capture-row
                      :model model
                      :draft-actions draft-actions
                      :placeholder (etaf-agenda-tr "Add task (use +Project to create one)...")
                      :on-submit on-draft-submit
                      :on-cancel on-draft-cancel)
                     (box :height '(lh 1))))))
               (etaf-empty :title (etaf-agenda-tr "No projects yet")
                           :description (etaf-agenda-tr "Create your first project via `Projects +' or P, or capture `Task +Project'.")
                           :action-label (etaf-agenda-tr "+ Create Project")
                           :on-action on-add-project)))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (flex :flex-direction 'row :align-items 'center
                   :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
               (etaf-region-badge :region-id 'main :shortcut "t")
               (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
                 (text (expr (plist-get proj :name))))
               (box :flex-grow 1 :flex-basis '(px 0) "")
               (box :flex-shrink 0 :padding '((lh 0) (ch 1))
                    :color (etaf-agenda-color :muted)
                    :role 'button :tab-index 0 :pointer 'hand
                    :hover-style (etaf-agenda-views--hover-text :ink)
                    :help-echo (etaf-agenda-tr "Edit project name & goal")
                    :on-press (lambda () (when on-edit-project (funcall on-edit-project pid)))
                 (text (expr (etaf-agenda-tr "Edit"))))
               (box :flex-shrink 0 :padding '((lh 0) (ch 1))
                    :color (etaf-agenda-color :muted)
                    :role 'button :tab-index 0 :pointer 'hand
                    :hover-style (etaf-agenda-views--hover-text :ink)
                    :help-echo (etaf-agenda-tr "Archive project (u to undo)")
                    :on-press (lambda () (when on-archive-project (funcall on-archive-project pid nil)))
                 (text (expr (etaf-agenda-tr "Archive"))))
               (box :flex-shrink 0 :padding '((lh 0) (ch 1))
                    :color (etaf-agenda-color :muted)
                    :role 'button :tab-index 0 :pointer 'hand
                    :hover-style (etaf-agenda-views--hover-text :danger)
                    :help-echo (etaf-agenda-tr "Delete project (entries kept safely in Inbox)")
                    :on-press (lambda () (when on-delete-project (funcall on-delete-project pid)))
                 (text (expr (etaf-agenda-tr "Delete"))))
               (box :flex-shrink 0 :padding '((lh 0) (ch 0) (lh 0) (ch 1))
                    :color (etaf-agenda-color :accent) :font-weight 'bold
                    :role 'button :tab-index 0 :pointer 'hand
                    :hover-style (etaf-agenda-views--hover-text :ink)
                    :on-press on-add-stage
                 (text (expr (etaf-agenda-tr "+ Stage")))))
             (box :if (not (string-empty-p goal))
                  :height '(lh 1) :padding '((lh 0) (ch 0) (lh 0) (ch 4))
                  :wrap-mode 'none :overflow 'hidden
                  :color (etaf-agenda-color :muted)
               (text (expr goal)))
             (box :height '(lh 1))
             (flex :flex-direction 'row :align-items 'center
                   :width 'stretch :height '(lh 1)
               (etaf-agenda-hbar :ratio (if (zerop total) 0.0 (/ (float done) total))
                                 :width bar-cols
                                 :color (etaf-agenda-color :ok))
               (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
               (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ok)
                 (text (expr pct-str))))
             (box :height '(lh 1))
             (expr
              (when (and drafting (eq (plist-get drafting :target) 'project)
                         (null (plist-get drafting :stage)))
                (etaf-view
                 (column :width 'stretch :item-gap '(lh 0)
                   (etaf-agenda-capture-row
                    :model model
                    :draft-actions draft-actions
                    :placeholder (etaf-agenda-tr "Add to project \"%s\"..." (plist-get proj :name))
                    :on-submit on-draft-submit
                    :on-cancel on-draft-cancel)
                   (box :height '(lh 1))))))
             (expr
              (apply
               #'append
               (cl-mapcar
                (lambda (st idx)
                  (let* ((sid (plist-get st :id))
                         (srows (plist-get st :rows))
                         (show-st-draft (and drafting
                                             (eq (plist-get drafting :target) 'project)
                                             (equal (plist-get drafting :stage) sid))))
                    (delq nil
                          (list
                           (when (> idx 0)
                             (etaf-view (box :height (if short-p '(lh 1) '(lh 2)))))
                           (etaf-view
                            (etaf-agenda-section-head
                             :title (plist-get st :title)
                             :badge-text (format "%d/%d"
                                                 (plist-get st :done)
                                                 (plist-get st :count))
                             :accent :muted
                             :hint (etaf-agenda-tr "Rename")
                             :on-hint (lambda ()
                                        (when on-rename-stage
                                          (funcall on-rename-stage sid)))
                             :action-label (etaf-agenda-tr "+ Task")
                             :on-action (lambda ()
                                          (when on-add-task-in-stage
                                            (funcall on-add-task-in-stage sid)))))
                           (when (not short-p)
                             (etaf-view (box :height '(lh 1))))
                           (when show-st-draft
                             (etaf-view
                              (etaf-agenda-capture-row
                               :model model
                               :draft-actions draft-actions
                               :placeholder (etaf-agenda-tr "Add to stage \"%s\"..."
                                                            (plist-get st :title))
                               :on-submit on-draft-submit
                               :on-cancel on-draft-cancel)))
                           (if srows
                               (let* ((cap (etaf-agenda-group-limit
                                            expanded sid nil
                                            (plist-get plan :group-caps)))
                                      (shown (seq-take srows cap))
                                      (hidden (- (length srows) (length shown))))
                                 (etaf-view
                                  (column :width 'stretch :item-gap '(lh 0)
                                    (expr
                                     (mapcar
                                      (lambda (row)
                                        (etaf-view
                                         (etaf-agenda-entry-row
                                          :key (plist-get row :id)
                                          :model model :row row
                                          :layout layout :area area :day day
                                          :show-context nil
                                          :on-select on-select :on-toggle on-toggle :on-open on-open
                                          :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                                      shown))
                                    (etaf-agenda-expand-row
                                     :if (> hidden 0)
                                     :group-key sid
                                     :hidden hidden
                                     :total (length srows)
                                     :on-expand on-expand-group))))
                             (unless show-st-draft
                               (etaf-view
                                (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                                     :color (etaf-agenda-color :dim)
                                  (text (expr (etaf-agenda-tr "No items in this stage")))))))))))
                stages
                (number-sequence 0 (1- (length stages))))))
             (expr
              (when loose
                (let* ((cap (etaf-agenda-group-limit
                             expanded 'project-loose nil
                             (plist-get plan :group-caps)))
                       (shown (seq-take loose cap))
                       (hidden (- (length loose) (length shown))))
                  (etaf-view
                   (column :width 'stretch :item-gap '(lh 0)
                     (box :height (if short-p '(lh 1) '(lh 2)))
                     (etaf-agenda-section-head :title (etaf-agenda-tr "Unstaged")
                                               :count (length loose) :accent :muted)
                     (box :if (not short-p) :height '(lh 1))
                     (expr
                      (mapcar
                       (lambda (row)
                         (etaf-view
                          (etaf-agenda-entry-row
                           :key (plist-get row :id)
                           :model model :row row
                           :layout layout :area area :day day
                           :show-context nil
                           :on-select on-select :on-toggle on-toggle :on-open on-open
                           :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                       shown))
                     (etaf-agenda-expand-row
                      :if (> hidden 0)
                      :group-key 'project-loose
                      :hidden hidden
                      :total (length loose)
                      :on-expand on-expand-group))))))
             (expr
              (when (and (null stages) (null loose))
                (etaf-view
                 (etaf-empty :title (etaf-agenda-tr "No items in this project yet")
                             :description (etaf-agenda-tr "Press a to add a task, or A to add a stage.")))))))))))))

;;; ---------------------------------------------------------------------------
;;; 5. Habits Page (keyed rows with inline `e' edit + adaptive medium fit)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-habit-row
    (&key model habit day habit-day span name-cols tile-cols tile-size wk-gap
          on-select on-toggle-day on-open on-edit-submit on-edit-cancel)
  "Render one keyed habit row with fine-grained selection and inline title edit."
  :bindings ((m-prop (etaf-prop :model))
             (h-prop (etaf-prop :habit))
             (selected-c
              (etaf-computed
               (lambda ()
                 (let ((m (etaf-value m-prop))
                       (h (etaf-value h-prop)))
                   (and m h (equal (etaf-value (plist-get m :selected))
                                   (plist-get h :id)))))
               :test #'eq :name 'etaf-agenda-hab-sel))
             (editing-c
              (etaf-computed
               (lambda ()
                 (let ((m (etaf-value m-prop))
                       (h (etaf-value h-prop)))
                   (and m h
                        (equal (etaf-value (plist-get m :editing))
                               (plist-get h :id))
                        (not (equal (etaf-value (plist-get m :inspector))
                                    (plist-get h :id))))))
               :test #'eq :name 'etaf-agenda-hab-edit)))
  :render
  (let* ((hid (plist-get habit :id))
         (selected (etaf-value selected-c))
         (editing (etaf-value editing-c))
         (measured (plist-get habit :measured))
         (target (or (plist-get habit :target) 1))
         (left (max 0 (- target measured)))
         (streak (or (plist-get habit :streak) 0))
         (cells (last (plist-get habit :cells) span))
         (row-ref (intern (concat "agenda-row-" hid)))
         (status-str (cond
                      ((zerop left)
                       (if (>= streak 2)
                           (etaf-agenda-tr "Met · %dd streak" streak)
                         (etaf-agenda-tr "Met")))
                      ((>= streak 2)
                       (etaf-agenda-tr "%d left · %dd streak" left streak))
                      (t (etaf-agenda-tr "%d left" left)))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1)
             :padding '((lh 0) (ch 1) (lh 0) (ch 0))
             :background-color (when selected (etaf-agenda-color :select))
             :role 'button :tab-index 0 :pointer (unless editing 'hand)
             :ref row-ref
             :number-item (list :label (or (plist-get habit :title) ""))
             :help-echo (etaf-agenda-tr "Click to select, click again or RET for details, x to check in")
             :on-press (lambda ()
                         (if selected
                             (when on-open (funcall on-open hid))
                           (when on-select (funcall on-select hid))))
         (box :width '(ch 2) :flex-shrink 0 :height '(lh 1)
              :color (etaf-agenda-color :accent)
           (etaf-number-gutter :ref row-ref
                               :fallback (if selected "▎" " ")
                               :width 2))
         (box :width (list 'ch (1+ name-cols)) :flex-shrink 0 :height '(lh 1)
              :overflow 'hidden :wrap-mode 'none
           (expr
            (if editing
                (etaf-view
                 (box :width (list 'ch name-cols) :height '(lh 1)
                   (etaf-text-input :bind (plist-get model :edit-draft)
                                    :label (etaf-agenda-tr "Edit habit")
                                    :hide-label t
                                    :variant 'plain
                                    :width 'stretch
                                    :ref 'etaf-agenda-edit
                                    :on-submit on-edit-submit
                                    :on-cancel on-edit-cancel
                                    :on-blur on-edit-cancel)))
              (etaf-view
               (box :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                    :font-weight (if selected 'bold 'normal)
                    :color (etaf-agenda-color :ink)
                    :hover-style (unless selected (etaf-agenda-views--hover-text :accent))
                 (text (expr (etaf-agenda-clip-text (plist-get habit :title) name-cols))))))))
         (flex :flex-direction 'row :align-items 'center :flex-shrink 0
           (expr
            (apply
             #'append
             (cl-mapcar
              (lambda (cell cidx)
                (let* ((cday (plist-get cell :day))
                       (cdone (plist-get cell :done))
                       (is-cur-day (and selected (equal cday habit-day)))
                       (is-today (equal cday day)))
                  (delq nil
                        (list
                         (when (and (> cidx 0) (zerop (% cidx 7)))
                           (etaf-view (box :width (list 'ch wk-gap) :flex-shrink 0 "")))
                         (etaf-view
                          (etaf-agenda-square-tile
                           :filled (or cdone (not (or is-today is-cur-day)))
                           :color (cond
                                   (cdone (etaf-agenda-color :ok))
                                   ((or is-today is-cur-day) (etaf-agenda-color :accent))
                                   (selected (etaf-agenda-color :heat0-sel))
                                   (t (etaf-agenda-color :heat0)))
                           :size tile-size
                           :cell-cols tile-cols
                           :selected is-cur-day
                           :help (etaf-agenda-tr "%s · %s (click to toggle)"
                                                 (etaf-agenda--date-label cday)
                                                 (etaf-agenda-tr
                                                  (if cdone "Checked in" "Not checked")))
                           :on-press (lambda ()
                                       (when on-toggle-day
                                         (funcall on-toggle-day hid cday)))))))))
              cells
              (number-sequence 0 (1- (length cells)))))))
         (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
         (box :flex-shrink 0 :height '(lh 1)
              :color (cond ((zerop left) (etaf-agenda-color :ok))
                           (selected (etaf-agenda-color :warning))
                           (t (etaf-agenda-color :muted)))
           (text (expr status-str)))
         (box :width '(ch 5) :flex-shrink 0 :height '(lh 1) :text-align 'right
              :font-weight 'bold
              :color (if (zerop left)
                         (etaf-agenda-color :ok)
                       (etaf-agenda-color :ink))
           (text (expr (format "%d/%d" measured target)))))
       (box :height '(lh 1))))))

(etaf-define-component etaf-agenda-habits-page
    (&key model draft-actions on-select on-toggle-day on-open
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the Habits page: adaptive 21-day/14-day 1:1 square matrix."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (habits (plist-get plan :habits))
         (day (or (plist-get plan :habit-anchor) (etaf-agenda--today)))
         (habit-day (plist-get plan :habit-day))
         (drafting (plist-get plan :drafting))
         (layout (plist-get plan :layout))
         (inner-cols (plist-get layout :inner-cols))
         ;; Ensure right-side 0/5 & streak column (12ch) NEVER collides when drawer is open
         (span (if (< inner-cols 96) 14 etaf-agenda-habit-days))
         (start-day (etaf-agenda--shift day (- (1- span))))
         (wk1-lbl (etaf-agenda--short-date-label start-day))
         (wk2-lbl (etaf-agenda--short-date-label (etaf-agenda--shift start-day 7)))
         (wk3-lbl (when (>= span 21)
                    (etaf-agenda--short-date-label (etaf-agenda--shift start-day 14))))
         (name-cols (cond ((>= inner-cols 108) 26)
                          ((>= inner-cols 82) 20)
                          (t 16)))
         (tile-cols (if (and (>= span 21) (>= (- inner-cols name-cols 18) 67)) 3 2))
         (tile-size (if (= tile-cols 3) 0.86 0.80))
         (wk-gap 2)
         (wk-cols (* 7 tile-cols))
         (wk-stride (+ wk-cols wk-gap)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'main :shortcut "t")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (etaf-agenda-tr "Habit Tracker"))))
         (box :width '(ch 1) :flex-shrink 0 "")
         (box :flex-shrink 0 :color (etaf-agenda-color :muted)
           (text (expr (etaf-agenda-tr "Last %d days · Click any square to toggle" span))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :color (etaf-agenda-color :dim)
           (text (expr (etaf-agenda-tr "Cursor %s"
                                       (etaf-agenda--short-date-label habit-day))))))
       (box :height '(lh 1))
       (expr
        (when (and drafting (eq (plist-get drafting :target) 'habits))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model
              :draft-actions draft-actions
              :placeholder (etaf-agenda-tr "daily Read 30m / weekdays Morning run / 3x/week Swim")
              :on-submit on-draft-submit
              :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (if (null habits)
            (etaf-view
             (etaf-empty :title (etaf-agenda-tr "No habits yet")
                         :description (etaf-agenda-tr "Press a to add one, e.g. `daily Read', `weekdays Run' or `3x/week Swim'.")))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (flex :flex-direction 'row :align-items 'center
                   :width 'stretch :height '(lh 1)
                   :padding '((lh 0) (ch 1) (lh 0) (ch 0))
               (box :width '(ch 2) :flex-shrink 0 "")
               (box :width (list 'ch (1+ name-cols)) :flex-shrink 0
                    :color (etaf-agenda-color :dim)
                 (text (expr (etaf-agenda-tr "Habit"))))
               (box :width (list 'ch wk-stride) :flex-shrink 0 :color (etaf-agenda-color :dim)
                 (text (expr wk1-lbl)))
               (expr
                (if wk3-lbl
                    (list
                     (etaf-view (box :width (list 'ch wk-stride) :flex-shrink 0
                                     :color (etaf-agenda-color :dim)
                                  (text (expr wk2-lbl))))
                     (etaf-view
                      (flex :flex-direction 'row :align-items 'center
                            :width (list 'ch wk-cols) :flex-shrink 0
                        (box :flex-shrink 0 :color (etaf-agenda-color :dim)
                          (text (expr wk3-lbl)))
                        (box :flex-grow 1 :flex-basis '(px 0) "")
                        (box :min-width (list 'ch tile-cols) :flex-shrink 0 :font-weight 'bold
                             :color (etaf-agenda-color :accent)
                          (text (expr (etaf-agenda-tr "Now")))))))
                  (list
                   (etaf-view
                    (flex :flex-direction 'row :align-items 'center
                          :width (list 'ch wk-cols) :flex-shrink 0
                      (box :flex-shrink 0 :color (etaf-agenda-color :dim)
                        (text (expr wk2-lbl)))
                      (box :flex-grow 1 :flex-basis '(px 0) "")
                      (box :min-width (list 'ch tile-cols) :flex-shrink 0 :font-weight 'bold
                           :color (etaf-agenda-color :accent)
                        (text (expr (etaf-agenda-tr "Now")))))))))
               (box :flex-grow 1 :flex-basis '(px 0) "")
               (box :flex-shrink 0 :color (etaf-agenda-color :dim)
                 (text (expr (etaf-agenda-tr "Goal / Streak")))))
             (box :height '(lh 1))
             (expr
              (mapcar
               (lambda (h)
                 (etaf-view
                  (etaf-agenda-habit-row
                   :key (plist-get h :id)
                   :model model :habit h :day day :habit-day habit-day
                   :span span :name-cols name-cols
                   :tile-cols tile-cols :tile-size tile-size :wk-gap wk-gap
                   :on-select on-select :on-toggle-day on-toggle-day :on-open on-open
                   :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
               habits))
             (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                   :padding '((lh 0) (ch 1) (lh 0) (ch 2)) :gap '((lh 0) (ch 3))
               (flex :flex-direction 'row :align-items 'center
                 (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :ok) :size 0.72 :cell-cols 2)
                 (box :color (etaf-agenda-color :muted)
                   (text (expr (etaf-agenda-tr "Completed")))))
               (flex :flex-direction 'row :align-items 'center
                 (etaf-agenda-square-tile :filled nil :color (etaf-agenda-color :accent) :size 0.72 :cell-cols 2)
                 (box :color (etaf-agenda-color :muted)
                   (text (expr (etaf-agenda-tr "Open today")))))
               (flex :flex-direction 'row :align-items 'center
                 (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :heat0) :size 0.72 :cell-cols 2)
                 (box :color (etaf-agenda-color :muted)
                   (text (expr (etaf-agenda-tr "Missed"))))))))))))))

;;; ---------------------------------------------------------------------------
;;; 6. Review Page (KPI strip + dual bars + 4-level heatmap + clickable alerts)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-review-page
    (&key model draft-actions on-prev-month on-next-month on-today on-open on-jump-day
          on-view-trash on-draft-submit on-draft-cancel)
  "Render the Monthly Review page with Mon-Sun interactive heatmap and alerts."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (rev (plist-get plan :review))
         (sidebar (plist-get plan :sidebar))
         (trash-count (or (plist-get sidebar :trash-count) 0))
         (drafting (plist-get plan :drafting))
         (areas (seq-take (plist-get rev :areas) 5))
         (projects (seq-take (plist-get rev :projects) 5))
         (moved (seq-take (plist-get rev :moved) 5))
         (daily (plist-get rev :daily))
         (first-wd (or (plist-get rev :first-weekday) 0))
         (today (or (plist-get plan :today) (etaf-agenda--today)))
         (max-area (max 1 (cl-reduce #'max areas :key #'cdr :initial-value 1)))
         (max-proj (max 1 (cl-reduce #'max projects :key #'cdr :initial-value 1)))
         (layout (plist-get plan :layout))
         (narrow (eq (plist-get layout :tier) 'narrow))
         (short-p (plist-get layout :short))
         (inner-cols (plist-get layout :inner-cols))
         (half-cols (if narrow inner-cols (max 24 (/ (- inner-cols 4) 2))))
         (area-lbl-w (if (>= half-cols 28) 10 8))
         (area-bar-w (max 8 (- half-cols (+ area-lbl-w 6))))
         (proj-bar-w (max 8 (- half-cols 20)))
         (kpis (list (list (etaf-agenda-tr "Completed") (plist-get rev :done) :ok)
                     (list (etaf-agenda-tr "Added") (plist-get rev :created) :info)
                     (list (etaf-agenda-tr "Postponed") (plist-get rev :migrated) :warning)
                     (list (etaf-agenda-tr "Dropped") (plist-get rev :dropped) :muted)))
         (is-curr-month (= (/ (plist-get plan :day) 100)
                           (/ today 100)))
         ;; Build 7-column Monday-Sunday aligned heatmap rows
         (hm-weeks
          (when daily
            (let* ((padded (append (make-list first-wd nil) daily))
                   (rem (% (length padded) 7))
                   (full (if (zerop rem) padded (append padded (make-list (- 7 rem) nil))))
                   (rows nil)
                   (cur full))
              (while cur
                (push (seq-take cur 7) rows)
                (setq cur (nthcdr 7 cur)))
              (nreverse rows)))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'main :shortcut "t")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (etaf-agenda-tr "Monthly Review"))))
         (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (plist-get plan :month-label))))
         (flex :flex-direction 'row :align-items 'center :flex-shrink 0
           (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover) :on-press on-prev-month
             (text (expr (etaf-agenda-tr "‹ Prev Month"))))
           (box :padding '((lh 0) (ch 1))
                :color (if is-curr-month (etaf-agenda-color :dim) (etaf-agenda-color :ink))
                :role 'button :tab-index (unless is-curr-month 0)
                :pointer (unless is-curr-month 'hand)
                :hover-style (unless is-curr-month (etaf-agenda-views--hover))
                :on-press (unless is-curr-month on-today)
             (text (expr (etaf-agenda-tr "This Month"))))
           (box :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover) :on-press on-next-month
             (text (expr (etaf-agenda-tr "Next Month ›"))))))
       (box :height '(lh 1))
       (expr
        (when (and drafting (eq (plist-get drafting :target) 'review))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model
              :day (plist-get plan :day)
              :draft-actions draft-actions
              :placeholder (etaf-agenda-tr "Add follow-up action: tomorrow 10:00 ...")
              :on-submit on-draft-submit
              :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (flex :flex-direction 'row :width 'stretch
             :padding '((lh 1) (ch 1))
             :background-color (etaf-agenda-color :surface)
         (expr
          (mapcar
           (lambda (item)
             (etaf-view
              (column :flex-grow 1 :flex-basis '(px 0) :item-gap '(lh 0)
                      :padding '((lh 0) (ch 2))
                (box :height '(lh 1) :font-weight 'bold
                     :color (etaf-agenda-color (nth 2 item))
                  (text (expr (number-to-string (or (nth 1 item) 0)))))
                (box :height '(lh 1) :color (etaf-agenda-color :muted)
                  (text (expr (nth 0 item)))))))
           kpis)))
       (box :height '(lh 1))
       (flex :flex-direction (if narrow 'column 'row) :width 'stretch
             :gap '((lh 1) (ch 4))
         (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
                 :item-gap (if short-p '(lh 0) '(lh 1))
           (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "Completed by Area"))))
           (expr
            (if (null areas)
                (list (etaf-view (box :height '(lh 1) :color (etaf-agenda-color :dim)
                                   (text (expr (etaf-agenda-tr "No completed items this month"))))))
              (cl-mapcar
               (lambda (pair idx)
                 (etaf-view
                  (flex :flex-direction 'row :align-items 'center
                        :width 'stretch :height '(lh 1)
                    (box :width (list 'ch area-lbl-w) :flex-shrink 0 :overflow 'hidden
                         :color (etaf-agenda-color :ink)
                      (text (expr (etaf-agenda-clip-text (car pair) area-lbl-w))))
                    (box :width '(ch 1) :flex-shrink 0 "")
                    (etaf-agenda-hbar :ratio (/ (float (cdr pair)) max-area)
                                      :width area-bar-w
                                      :color (etaf-agenda-area-color idx))
                    (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
                    (box :width '(ch 3) :flex-shrink 0 :text-align 'right
                         :color (etaf-agenda-color :muted)
                      (text (expr (number-to-string (cdr pair))))))))
               areas
               (number-sequence 0 (1- (length areas)))))))
         (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
                 :item-gap (if short-p '(lh 0) '(lh 1))
           (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "Completed by Project"))))
           (expr
            (if (null projects)
                (list (etaf-view (box :height '(lh 1) :color (etaf-agenda-color :dim)
                                   (text (expr (etaf-agenda-tr "No completed project items this month"))))))
              (cl-mapcar
               (lambda (pair idx)
                 (etaf-view
                  (flex :flex-direction 'row :align-items 'center
                        :width 'stretch :height '(lh 1)
                    (box :width '(ch 14) :flex-shrink 0 :overflow 'hidden
                         :color (etaf-agenda-color :ink)
                      (text (expr (etaf-agenda-clip-text (car pair) 14))))
                    (box :width '(ch 1) :flex-shrink 0 "")
                    (etaf-agenda-hbar :ratio (/ (float (cdr pair)) max-proj)
                                      :width proj-bar-w
                                      :color (etaf-agenda-area-color (1+ idx)))
                    (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
                    (box :width '(ch 3) :flex-shrink 0 :text-align 'right
                         :color (etaf-agenda-color :muted)
                      (text (expr (number-to-string (cdr pair))))))))
               projects
               (number-sequence 0 (1- (length projects))))))))
       (box :height '(lh 1))
       ;; Bottom split: Left = 7-col Mon-Sun Interactive Heatmap | Right = High-Migration + Trash
       (flex :flex-direction (if narrow 'column 'row) :width 'stretch
             :gap '((lh 1) (ch 4))
         (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :item-gap '(lh 0)
           (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
             (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :muted)
               (text (expr (etaf-agenda-tr
                            (if daily "Daily Completion Heatmap"
                              "Daily Completion Heatmap (future month)")))))
             (box :flex-grow 1 :flex-basis '(px 0) "")
             (flex :flex-direction 'row :align-items 'center :flex-shrink 0
               (box :color (etaf-agenda-color :dim) :padding '((lh 0) (ch 1) (lh 0) (ch 0))
                 (text (expr (etaf-agenda-tr "Less"))))
               (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :heat0) :size 0.72 :cell-cols 2)
               (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :heat1) :size 0.72 :cell-cols 2)
               (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :heat2) :size 0.72 :cell-cols 2)
               (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :heat3) :size 0.72 :cell-cols 2)
               (box :color (etaf-agenda-color :dim) :padding '((lh 0) (ch 0) (lh 0) (ch 1))
                 (text (expr (etaf-agenda-tr "More"))))))
           (box :height '(lh 1))
           (flex :if hm-weeks :flex-direction 'row :align-items 'center
                 :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
             (expr
              (mapcar (lambda (wl)
                        (etaf-view
                         (box :width '(ch 3) :flex-shrink 0 :text-align 'center
                              :color (etaf-agenda-color :dim)
                           (text (expr wl)))))
                      (etaf-agenda-i18n-grid-weekdays))))
           (expr
            (let* ((gui-p (plist-get (etaf-display-capabilities) :graphic))
                   (cell-trim (when gui-p
                                (list '(px 1) 'solid (etaf-agenda-color :bg)))))
              (mapcar
               (lambda (wk)
                 (etaf-view
                  (flex :flex-direction 'row :align-items 'center
                        :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
                    (expr
                     (mapcar
                      (lambda (pair)
                        (if (null pair)
                            (etaf-view (box :width '(ch 3) :flex-shrink 0 :height '(lh 1) ""))
                          (let* ((d (car pair))
                                 (cnt (cdr pair))
                                 (dom (% d 100))
                                 (is-today (equal d today))
                                 (bg (cond
                                      ((> cnt 0) (etaf-agenda-views--heat-color cnt))
                                      (is-today (etaf-agenda-color :accent-soft))
                                      (t (etaf-agenda-color :heat-empty))))
                                 (fg (cond
                                      ((>= cnt 2) (etaf-agenda-color :bg))
                                      ((= cnt 1) (etaf-agenda-color :ok))
                                      (is-today (etaf-agenda-color :accent))
                                      (t (etaf-agenda-color :dim)))))
                            (etaf-view
                             (box :width '(ch 3) :flex-shrink 0 :height '(lh 1)
                                  :text-align 'center
                                  :background-color bg
                                  :border-top cell-trim
                                  :border-bottom cell-trim
                                  :color fg :font-weight (if (or is-today (> cnt 0)) 'bold 'normal)
                                  :role 'button :tab-index 0 :pointer 'hand
                                  :help-echo (etaf-agenda-tr "%s: %d completed (click to jump)"
                                                             (etaf-agenda--date-label d) cnt)
                                  :on-press (lambda () (when on-jump-day (funcall on-jump-day d)))
                               (text (expr (number-to-string dom))))))))
                      wk)))))
               hm-weeks))))
         (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :item-gap '(lh 0)
           (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :warning)
             (text (expr (etaf-agenda-tr "Frequently Postponed (click to inspect)"))))
           (box :height '(lh 1))
           (expr
            (if (null moved)
                (list (etaf-view (box :height '(lh 1) :color (etaf-agenda-color :dim)
                                   (text (expr (etaf-agenda-tr "No postponed items this month — steady pace."))))))
              (mapcar
               (lambda (item)
                 (let ((eid (plist-get item :id))
                       (title (plist-get item :title))
                       (cnt (plist-get item :count)))
                   (etaf-view
                    (flex :flex-direction 'row :align-items 'center
                          :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2))
                          :role 'button :tab-index 0 :pointer 'hand
                          :help-echo (etaf-agenda-tr "Click to inspect entry")
                          :on-press (lambda () (when (and on-open eid) (funcall on-open eid)))
                      (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                           :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                           :color (etaf-agenda-color :ink)
                           :hover-style (etaf-agenda-views--hover-text :accent)
                        (text (expr title)))
                      (etaf-agenda-pill :text (etaf-agenda-tr "Moved %dx ›" cnt)
                                        :fg (etaf-agenda-color :warning)
                                        :bg (etaf-agenda-color :warning-soft))))))
               moved)))
           (box :height '(lh 1))
           (box :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 1))
                :background-color (etaf-agenda-color :surface)
                :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover)
                :on-press on-view-trash
             (text (expr (etaf-agenda-tr "⌫ Trash (%d) ›"
                                         trash-count))))))))))

;;; ---------------------------------------------------------------------------
;;; 7. Trash / Dropped Recovery Page
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-trash-page
    (&key model on-expand-group on-select on-restore on-purge on-back)
  "Render dropped and soft-deleted entries with 1-click restore and purge."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (expanded (plist-get plan :expanded-groups))
         (rows (plist-get plan :trash-rows))
         (cap (etaf-agenda-group-limit
               expanded 'trash-all nil (plist-get plan :group-caps)))
         (shown (seq-take rows cap))
         (hidden (- (length rows) (length shown)))
         (sel-id (etaf-value (plist-get model :selected))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'main :shortcut "t")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (etaf-agenda-tr "Trash"))))
         (box :width '(ch 1) :flex-shrink 0 "")
         (box :flex-shrink 0 :color (etaf-agenda-color :accent)
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover-text :ink)
              :on-press on-back
           (text (expr (etaf-agenda-tr "‹ Back to Today"))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :color (etaf-agenda-color :dim)
           (text (expr (etaf-agenda-tr "%d total · R restore · d purge" (length rows))))))
       (box :height '(lh 1))
       (expr
        (if (null rows)
            (list (etaf-view
                   (etaf-empty :title (etaf-agenda-tr "Trash is empty")
                               :description (etaf-agenda-tr "Dropped (z) or soft-deleted (d) items appear here for recovery."))))
          (append
           (mapcar
            (lambda (r)
              (let* ((rid (plist-get r :id))
                     (sel (equal sel-id rid))
                     (is-del (eq (plist-get r :trash-kind) 'deleted)))
                (etaf-view
                 (flex :flex-direction 'row :align-items 'center
                       :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
                       :padding '((lh 0) (ch 1) (lh 0) (ch 0))
                       :background-color (when sel (etaf-agenda-color :select))
                       :role 'button :tab-index 0 :pointer 'hand
                       :ref (intern (concat "agenda-row-" rid))
                       :number-item (list :label (or (plist-get r :title) ""))
                       :on-press (lambda () (when on-select (funcall on-select rid)))
                   (box :width '(ch 2) :flex-shrink 0 :color (etaf-agenda-color :accent)
                     (etaf-number-gutter :ref (intern (concat "agenda-row-" rid))
                                         :fallback (if sel "▎" " ")
                                         :width 2))
                   (etaf-agenda-pill :text (etaf-agenda-tr (if is-del "Deleted" "Dropped"))
                                     :fg (etaf-agenda-color (if is-del :danger :warning))
                                     :bg (etaf-agenda-color (if is-del :danger-soft :warning-soft))
                                     :trim (if sel (etaf-agenda-color :select) (etaf-agenda-color :bg)))
                   (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                        :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                        :color (if sel (etaf-agenda-color :ink) (etaf-agenda-color :muted))
                     (text (expr (plist-get r :title))))
                   (box :flex-shrink 0 :color (etaf-agenda-color :dim)
                     (text (expr (or (plist-get r :project-name)
                                     (plist-get r :area-name)
                                     (etaf-agenda-tr "Inbox")))))
                   (box :flex-shrink 0 :padding '((lh 0) (ch 1))
                        :color (etaf-agenda-color :ok) :font-weight 'bold
                        :role 'button :tab-index 0 :pointer 'hand
                        :hover-style (etaf-agenda-views--hover-text :ink)
                        :on-press (lambda () (when on-restore (funcall on-restore rid)))
                     (text (expr (etaf-agenda-tr "Restore"))))
                   (box :flex-shrink 0 :padding '((lh 0) (ch 1))
                        :color (etaf-agenda-color :danger)
                        :role 'button :tab-index 0 :pointer 'hand
                        :hover-style (etaf-agenda-views--hover-text :ink)
                        :on-press (lambda () (when on-purge (funcall on-purge rid)))
                     (text (expr (etaf-agenda-tr "Purge"))))))))
            shown)
           (when (> hidden 0)
             (list (etaf-view
                    (etaf-agenda-expand-row
                     :group-key 'trash-all
                     :hidden hidden
                     :total (length rows)
                     :on-expand on-expand-group)))))))))))

(provide 'etaf-agenda-views-pages)
;;; etaf-agenda-views-pages.el ends here
