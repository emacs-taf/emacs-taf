;;; etaf-agenda-views-today.el --- Today page view of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Today page view components for `etaf-agenda': day banner with quiet date
;; stepper, cross-date search hit banner, top-anchored in-place capture bar,
;; migrated/overdue/event/task/note sections and inline Today's Habits check-in
;; list.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-date)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-capture)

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

(defun etaf-agenda-today--banner
    (plan area narrow is-today done-n total-n ratio
          on-clear-area on-rename-area on-prev-day on-today on-next-day)
  "Render Today's day banner, area filter pill, progress bar and date stepper."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1)
         :gap '((lh 0) (ch 1))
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
             (etaf-agenda-hbar :ratio ratio :width 8 :color (etaf-agenda-color :ok))
             (box :flex-shrink 0 :color (etaf-agenda-color :muted)
               (text (expr (format "%d/%d" done-n total-n))))))
        (etaf-view
         (box :flex-shrink 0 :color (etaf-agenda-color :muted)
           (text (expr (format "%d/%d" done-n total-n)))))))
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
         (text "›"))))))

(defun etaf-agenda-today--cross-date-banner (plan on-view-list)
  "Render cross-date search hit banner when searching on Today."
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

(defun etaf-agenda-today--section-nodes
    (model plan sec idx layout area day short-p inner-cols
           on-migrate-overdue on-expand-group on-select on-toggle on-open
           on-edit-submit on-edit-cancel)
  "Return rendered view nodes for one Today section SEC at index IDX."
  (let* ((sid (plist-get sec :id))
         (rows (plist-get sec :rows))
         (expanded (plist-get plan :expanded-groups)))
    (if (and (eq sid 'migrated) rows)
        (cons (etaf-view (box :height '(lh 1)))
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
                            :on-select on-select :on-toggle on-toggle :on-open on-open
                            :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                        shown))
                      (etaf-agenda-expand-row
                       :if (> hidden 0)
                       :group-key sid :hidden hidden :total (length rows)
                       :on-expand on-expand-group))))
               (when (plist-get sec :empty)
                 (etaf-view
                  (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                       :color (etaf-agenda-color :dim)
                    (text (expr (plist-get sec :empty))))))))))))

(defun etaf-agenda-today--habit-item (habit day on-toggle-habit)
  "Render one inline Today's Habit check-in row for HABIT on DAY."
  (let ((hid (plist-get habit :id))
        (tdone (plist-get habit :today-done)))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           :padding etaf-agenda-views--row-pad
           :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda ()
                       (when on-toggle-habit (funcall on-toggle-habit hid day)))
       (box :width '(ch 2) :flex-shrink 0 "")
       (box :width '(ch 2) :flex-shrink 0
         (etaf-ui-check-mark :state (if tdone 'done 'empty)
                          :color (if tdone
                                     (etaf-agenda-color :ok)
                                   (etaf-agenda-color :accent))))
       (box :width '(ch 1) :flex-shrink 0 "")
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :wrap-mode 'none :overflow 'hidden
            :color (if tdone (etaf-agenda-color :dim) (etaf-agenda-color :ink))
            :hover-style (etaf-agenda-views--hover-text :accent)
         (text (expr (plist-get habit :title))))
       (box :flex-shrink 0 :color (if tdone (etaf-agenda-color :ok)
                                    (etaf-agenda-color :muted))
         (text (expr (format "%d/%d"
                             (plist-get habit :measured)
                             (plist-get habit :target)))))))))

(defun etaf-agenda-today--habits-section (habits hstats day short-p on-toggle-habit)
  "Render the inline Today's Habits check-in block."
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
        (mapcar (lambda (h) (etaf-agenda-today--habit-item h day on-toggle-habit))
                habits))))))

(etaf-define-component etaf-agenda-today-page
    (&key model draft-actions on-expand-group
          on-select on-toggle on-toggle-habit on-open on-prev-day on-next-day on-today
          on-migrate-overdue on-clear-area on-rename-area on-view-list
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the calm borderless Today page with inline habit check-ins."
  :render
  (let* ((plan (etaf-agenda-plan model t))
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
       (expr (etaf-agenda-today--banner
              plan area narrow is-today done-n total-n ratio
              on-clear-area on-rename-area on-prev-day on-today on-next-day))
       (box :height '(lh 1))
       (expr (etaf-agenda-today--cross-date-banner plan on-view-list))
       (expr
        (when draft-today
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model :day day :draft-actions draft-actions
              :placeholder (pcase (plist-get drafting :target)
                             ('events (etaf-agenda-tr
                                       "Add event: 15:00-16:00 Design review +project"))
                             ('notes (etaf-agenda-tr
                                      "Jot a note, or prefix `? ' for a question..."))
                             (_ (etaf-agenda-tr
                                 "Add task: type title, @area +project #tag or pick chips below")))
              :on-submit on-draft-submit :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (apply
         #'append
         (cl-mapcar
          (lambda (sec idx)
            (etaf-agenda-today--section-nodes
             model plan sec idx layout area day short-p inner-cols
             on-migrate-overdue on-expand-group on-select on-toggle on-open
             on-edit-submit on-edit-cancel))
          sections
          (number-sequence 0 (1- (length sections))))))
       (expr
        (etaf-agenda-today--habits-section
         (plist-get plan :habits) (plist-get plan :habit-stats)
         day short-p on-toggle-habit))))))

(provide 'etaf-agenda-views-today)
;;; etaf-agenda-views-today.el ends here
