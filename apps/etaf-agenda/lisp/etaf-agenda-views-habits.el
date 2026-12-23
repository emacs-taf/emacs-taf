;;; etaf-agenda-views-habits.el --- Habits and Review page views of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Habits page (adaptive 21-day/14-day 1:1 square-tile check-in matrix) and
;; Monthly Review page (KPI strip, area/project breakdowns, Mon-Sun completion
;; heatmap, postponed alerts and trash link) for `etaf-agenda'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-date)
(require 'etaf-agenda-query)
(require 'etaf-agenda-model)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-capture)

;;; ---------------------------------------------------------------------------
;;; Habits Page
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-habit--tile-nodes
    (hid cell cidx day habit-day selected tile-size tile-cols wk-gap on-toggle-day)
  "Return rendered tile (and optional week-gap) nodes for habit cell CELL."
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
                                   (etaf-agenda-tr (if cdone "Checked in" "Not checked")))
             :on-press (lambda ()
                         (when on-toggle-day (funcall on-toggle-day hid cday)))))))))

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
         (status-str (cond
                      ((zerop left)
                       (if (>= streak 2)
                           (etaf-agenda-tr "Met · %dd streak" streak)
                         (etaf-agenda-tr "Met")))
                      ((>= streak 2) (etaf-agenda-tr "%d left · %dd streak" left streak))
                      (t (etaf-agenda-tr "%d left" left)))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1)
             :padding '((lh 0) (ch 1) (lh 0) (ch 0))
             :background-color (when selected (etaf-agenda-color :select))
             :role 'button :tab-index 0 :pointer (unless editing 'hand)
             :ref (intern (concat "agenda-row-" hid))
             :help-echo (etaf-agenda-tr
                         "Click to select, click again or RET for details, x to check in")
             :on-press (lambda ()
                         (if selected
                             (when on-open (funcall on-open hid))
                           (when on-select (funcall on-select hid))))
         (box :width '(ch 2) :flex-shrink 0 :height '(lh 1)
              :color (etaf-agenda-color :accent)
           (text (expr (if selected "▎" " "))))
         (box :width (list 'ch (1+ name-cols)) :flex-shrink 0 :height '(lh 1)
              :overflow 'hidden :wrap-mode 'none
           (expr
            (if editing
                (etaf-view
                 (box :width (list 'ch name-cols) :height '(lh 1)
                   (etaf-text-input :bind (plist-get model :edit-draft)
                                    :label (etaf-agenda-tr "Edit habit")
                                    :hide-label t :variant 'plain :width 'stretch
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
            (apply #'append
                   (cl-mapcar
                    (lambda (cell cidx)
                      (etaf-agenda-habit--tile-nodes
                       hid cell cidx day habit-day selected
                       tile-size tile-cols wk-gap on-toggle-day))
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
              :color (if (zerop left) (etaf-agenda-color :ok) (etaf-agenda-color :ink))
           (text (expr (format "%d/%d" measured target)))))
       (box :height '(lh 1))))))

(defun etaf-agenda-habits--table-head (name-cols wk1-lbl wk2-lbl wk3-lbl wk-cols wk-stride tile-cols)
  "Render the Habits matrix column header row."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1)
         :padding '((lh 0) (ch 1) (lh 0) (ch 0))
     (box :width '(ch 2) :flex-shrink 0 "")
     (box :width (list 'ch (1+ name-cols)) :flex-shrink 0 :color (etaf-agenda-color :dim)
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
       (text (expr (etaf-agenda-tr "Goal / Streak")))))))

(defun etaf-agenda-habits--legend ()
  "Render the 3-state tile legend below the Habits matrix."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
         :padding '((lh 0) (ch 1) (lh 0) (ch 2)) :gap '((lh 0) (ch 3))
     (flex :flex-direction 'row :align-items 'center
       (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :ok) :size 0.72 :cell-cols 2)
       (box :color (etaf-agenda-color :muted) (text (expr (etaf-agenda-tr "Completed")))))
     (flex :flex-direction 'row :align-items 'center
       (etaf-agenda-square-tile :filled nil :color (etaf-agenda-color :accent) :size 0.72 :cell-cols 2)
       (box :color (etaf-agenda-color :muted) (text (expr (etaf-agenda-tr "Open today")))))
     (flex :flex-direction 'row :align-items 'center
       (etaf-agenda-square-tile :filled t :color (etaf-agenda-color :heat0) :size 0.72 :cell-cols 2)
       (box :color (etaf-agenda-color :muted) (text (expr (etaf-agenda-tr "Missed"))))))))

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
         (inner-cols (plist-get (plist-get plan :layout) :inner-cols))
         (span (if (< inner-cols 96) 14 etaf-agenda-habit-days))
         (start-day (etaf-agenda--shift day (- (1- span))))
         (wk1-lbl (etaf-agenda--short-date-label start-day))
         (wk2-lbl (etaf-agenda--short-date-label (etaf-agenda--shift start-day 7)))
         (wk3-lbl (when (>= span 21)
                    (etaf-agenda--short-date-label (etaf-agenda--shift start-day 14))))
         (name-cols (cond ((>= inner-cols 108) 26) ((>= inner-cols 82) 20) (t 16)))
         (tile-cols (if (and (>= span 21) (>= (- inner-cols name-cols 18) 67)) 3 2))
         (tile-size (if (= tile-cols 3) 0.86 0.80))
         (wk-gap 2)
         (wk-cols (* 7 tile-cols))
         (wk-stride (+ wk-cols wk-gap)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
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
              :model model :draft-actions draft-actions
              :placeholder (etaf-agenda-tr "daily Read 30m / weekdays Morning run / 3x/week Swim")
              :on-submit on-draft-submit :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (if (null habits)
            (etaf-view
             (etaf-ui-empty
              :title (etaf-agenda-tr "No habits yet")
              :description (etaf-agenda-tr
                            "Press a to add one, e.g. `daily Read', `weekdays Run' or `3x/week Swim'.")))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (expr (etaf-agenda-habits--table-head
                    name-cols wk1-lbl wk2-lbl wk3-lbl wk-cols wk-stride tile-cols))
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
             (expr (etaf-agenda-habits--legend))))))))))

;;; ---------------------------------------------------------------------------
;;; Monthly Review Page
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-review--header (plan is-curr-month on-prev-month on-today on-next-month)
  "Render Monthly Review's header and month stepper."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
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
         (text (expr (etaf-agenda-tr "Next Month ›"))))))))

(defun etaf-agenda-review--kpis (rev)
  "Render the 4-column monthly KPI summary strip from REV."
  (let ((kpis (list (list (etaf-agenda-tr "Completed") (plist-get rev :done) :ok)
                    (list (etaf-agenda-tr "Added") (plist-get rev :created) :info)
                    (list (etaf-agenda-tr "Postponed") (plist-get rev :migrated) :warning)
                    (list (etaf-agenda-tr "Dropped") (plist-get rev :dropped) :muted))))
    (etaf-view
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
         kpis))))))

(defun etaf-agenda-review--bar-col
    (heading empty-msg pairs lbl-w bar-w color-offset short-p)
  "Render one horizontal bar breakdown column (Area or Project)."
  (let ((max-val (max 1 (cl-reduce #'max pairs :key #'cdr :initial-value 1))))
    (etaf-view
     (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
             :item-gap (if short-p '(lh 0) '(lh 1))
       (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr heading)))
       (expr
        (if (null pairs)
            (list (etaf-view (box :height '(lh 1) :color (etaf-agenda-color :dim)
                               (text (expr empty-msg)))))
          (cl-mapcar
           (lambda (pair idx)
             (etaf-view
              (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                (box :width (list 'ch lbl-w) :flex-shrink 0 :overflow 'hidden
                     :color (etaf-agenda-color :ink)
                  (text (expr (etaf-agenda-clip-text (car pair) lbl-w))))
                (box :width '(ch 1) :flex-shrink 0 "")
                (etaf-agenda-hbar :ratio (/ (float (cdr pair)) max-val)
                                  :width bar-w
                                  :color (etaf-agenda-area-color (+ idx color-offset)))
                (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
                (box :width '(ch 3) :flex-shrink 0 :text-align 'right
                     :color (etaf-agenda-color :muted)
                  (text (expr (number-to-string (cdr pair))))))))
           pairs
           (number-sequence 0 (1- (length pairs))))))))))

(defun etaf-agenda-review--heatmap-weeks (daily first-wd)
  "Pad DAILY pairs into 7-column Mon-Sun rows using FIRST-WD offset."
  (when daily
    (let* ((padded (append (make-list first-wd nil) daily))
           (rem (% (length padded) 7))
           (full (if (zerop rem) padded (append padded (make-list (- 7 rem) nil))))
           (rows nil)
           (cur full))
      (while cur
        (push (seq-take cur 7) rows)
        (setq cur (nthcdr 7 cur)))
      (nreverse rows))))

(defun etaf-agenda-review--heatmap-cell (pair today cell-trim on-jump-day)
  "Render one interactive completion heatmap cell for PAIR."
  (if (null pair)
      (etaf-view (box :width '(ch 3) :flex-shrink 0 :height '(lh 1) ""))
    (let* ((d (car pair))
           (cnt (cdr pair))
           (dom (% d 100))
           (is-today (equal d today))
           (bg (cond ((> cnt 0) (etaf-agenda-views--heat-color cnt))
                     (is-today (etaf-agenda-color :accent-soft))
                     (t (etaf-agenda-color :heat-empty))))
           (fg (cond ((>= cnt 2) (etaf-agenda-color :bg))
                     ((= cnt 1) (etaf-agenda-color :ok))
                     (is-today (etaf-agenda-color :accent))
                     (t (etaf-agenda-color :dim)))))
      (etaf-view
       (box :width '(ch 3) :flex-shrink 0 :height '(lh 1)
            :text-align 'center :background-color bg
            :border-top cell-trim :border-bottom cell-trim
            :color fg :font-weight (if (or is-today (> cnt 0)) 'bold 'normal)
            :role 'button :tab-index 0 :pointer 'hand
            :help-echo (etaf-agenda-tr "%s: %d completed (click to jump)"
                                       (etaf-agenda--date-label d) cnt)
            :on-press (lambda () (when on-jump-day (funcall on-jump-day d)))
         (text (expr (number-to-string dom))))))))

(defun etaf-agenda-review--heatmap (daily first-wd today on-jump-day)
  "Render the 7-column Mon-Sun Daily Completion Heatmap section."
  (let* ((hm-weeks (etaf-agenda-review--heatmap-weeks daily first-wd))
         (gui-p (plist-get (etaf-display-capabilities) :graphic))
         (cell-trim (when gui-p (list '(px 1) 'solid (etaf-agenda-color :bg)))))
    (etaf-view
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
                    (etaf-view (box :width '(ch 3) :flex-shrink 0 :text-align 'center
                                    :color (etaf-agenda-color :dim)
                                 (text (expr wl)))))
                  (etaf-agenda-i18n-grid-weekdays))))
       (expr
        (mapcar
         (lambda (wk)
           (etaf-view
            (flex :flex-direction 'row :align-items 'center
                  :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
              (expr
               (mapcar (lambda (pair)
                         (etaf-agenda-review--heatmap-cell pair today cell-trim on-jump-day))
                       wk)))))
         hm-weeks))))))

(defun etaf-agenda-review--postponed (moved trash-count on-open on-view-trash)
  "Render Frequently Postponed alerts and Trash navigation button."
  (etaf-view
   (column :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0) :item-gap '(lh 0)
     (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :warning)
       (text (expr (etaf-agenda-tr "Frequently Postponed (click to inspect)"))))
     (box :height '(lh 1))
     (expr
      (if (null moved)
          (list (etaf-view
                 (box :height '(lh 1) :color (etaf-agenda-color :dim)
                   (text (expr (etaf-agenda-tr
                                "No postponed items this month — steady pace."))))))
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
       (text (expr (etaf-agenda-tr "⌫ Trash (%d) ›" trash-count)))))))

(etaf-define-component etaf-agenda-review-page
    (&key model draft-actions on-prev-month on-next-month on-today on-open on-jump-day
          on-view-trash on-draft-submit on-draft-cancel)
  "Render the Monthly Review page with Mon-Sun interactive heatmap and alerts."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (rev (plist-get plan :review))
         (trash-count (or (plist-get (plist-get plan :sidebar) :trash-count) 0))
         (drafting (plist-get plan :drafting))
         (today (or (plist-get plan :today) (etaf-agenda--today)))
         (layout (plist-get plan :layout))
         (narrow (eq (plist-get layout :tier) 'narrow))
         (short-p (plist-get layout :short))
         (inner-cols (plist-get layout :inner-cols))
         (half-cols (if narrow inner-cols (max 24 (/ (- inner-cols 4) 2))))
         (area-lbl-w (if (>= half-cols 28) 10 8))
         (is-curr-month (= (/ (plist-get plan :day) 100) (/ today 100))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (expr (etaf-agenda-review--header
              plan is-curr-month on-prev-month on-today on-next-month))
       (box :height '(lh 1))
       (expr
        (when (and drafting (eq (plist-get drafting :target) 'review))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row
              :model model :day (plist-get plan :day) :draft-actions draft-actions
              :placeholder (etaf-agenda-tr "Add follow-up action: tomorrow 10:00 ...")
              :on-submit on-draft-submit :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr (etaf-agenda-review--kpis rev))
       (box :height '(lh 1))
       (flex :flex-direction (if narrow 'column 'row) :width 'stretch :gap '((lh 1) (ch 4))
         (expr (etaf-agenda-review--bar-col
                (etaf-agenda-tr "Completed by Area")
                (etaf-agenda-tr "No completed items this month")
                (seq-take (plist-get rev :areas) 5)
                area-lbl-w (max 8 (- half-cols (+ area-lbl-w 6))) 0 short-p))
         (expr (etaf-agenda-review--bar-col
                (etaf-agenda-tr "Completed by Project")
                (etaf-agenda-tr "No completed project items this month")
                (seq-take (plist-get rev :projects) 5)
                14 (max 8 (- half-cols 20)) 1 short-p)))
       (box :height '(lh 1))
       (flex :flex-direction (if narrow 'column 'row) :width 'stretch :gap '((lh 1) (ch 4))
         (expr (etaf-agenda-review--heatmap
                (plist-get rev :daily) (or (plist-get rev :first-weekday) 0)
                today on-jump-day))
         (expr (etaf-agenda-review--postponed
                (seq-take (plist-get rev :moved) 5) trash-count
                on-open on-view-trash)))))))

(provide 'etaf-agenda-views-habits)
;;; etaf-agenda-views-habits.el ends here
