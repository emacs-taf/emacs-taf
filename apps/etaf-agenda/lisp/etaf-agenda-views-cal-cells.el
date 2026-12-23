;;; etaf-agenda-views-cal-cells.el --- Calendar grid cells and mini-months of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Cell-level visual components for `etaf-agenda' Calendar views: equal-width
;; Month day cells, full-height 7-column Week day columns and floating 12-month
;; Year mini-month cards.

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
(require 'etaf-agenda-views-atoms)

;;; ---------------------------------------------------------------------------
;;; Month day cell
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-cal--cell-borders (first-col last-col last-row sel-row sel-col row-idx col-idx)
  "Compute zero-jitter border declarations for one month grid cell."
  (list :left (when first-col
                (etaf-agenda-views--border
                 (if (and (eql row-idx sel-row) (eql sel-col 0)) :accent :line)))
        :right (etaf-agenda-views--border
                (cond
                 (last-col
                  (if (and (eql row-idx sel-row) (eql sel-col col-idx)) :accent :line))
                 ((and (eql row-idx sel-row)
                       (or (eql sel-col col-idx) (eql sel-col (1+ col-idx))))
                  :accent)
                 (t :line-soft)))
        :bottom (etaf-agenda-views--border
                 (cond
                  (last-row
                   (if (and (eql row-idx sel-row) (eql sel-col col-idx)) :accent :line))
                  ((and (eql col-idx sel-col)
                        (or (eql sel-row row-idx) (eql sel-row (1+ row-idx))))
                   :accent)
                  (t :line-soft)))))

(defun etaf-agenda-cal--month-chip (chip chip-budget)
  "Render one compact event or task CHIP inside a month day cell."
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
         (borders (etaf-agenda-cal--cell-borders
                   first-col last-col last-row sel-row sel-col row-idx col-idx)))
    (etaf-view
     (flex :flex-direction 'column
           :flex-grow 1 :flex-basis '(px 0) :min-width (list 'ch (max 6 cell-cols))
           :height (list 'lh week-lines)
           :box-sizing 'border-box :overflow 'hidden
           :background-color (when selected (etaf-agenda-color :accent-soft))
           :border-left (plist-get borders :left)
           :border-right (plist-get borders :right)
           :border-bottom (plist-get borders :bottom)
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
          (mapcar (lambda (chip) (etaf-agenda-cal--month-chip chip chip-budget))
                  (seq-take chips room))))))))

;;; ---------------------------------------------------------------------------
;;; 7-column Week Grid column
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-cal--week-event-card (row card-h card-bg trim card-budget)
  "Render one 1-line or 2-line event card for ROW in a week column."
  (let* ((tlabel (plist-get row :time-label))
         (tshort (if (and tlabel (>= (length tlabel) 5))
                     (substring tlabel 0 5)
                   (etaf-agenda-tr "All day")))
         (title (or (plist-get row :title) "")))
    (if (= card-h 2)
        (etaf-view
         (flex :flex-direction 'row :width 'stretch :height '(lh 2)
               :background-color card-bg
               :border-top trim :border-bottom trim :overflow 'hidden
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
             :border-top trim :border-bottom trim :overflow 'hidden
         (box :width '(ch 1) :flex-shrink 0 :color (etaf-agenda-color :info)
           (text "▎"))
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
              :height '(lh 1) :wrap-mode 'none :overflow 'hidden
              :color (etaf-agenda-color :ink)
           (text (expr (etaf-agenda-clip-text (format "%s %s" tshort title) card-budget)))))))))

(defun etaf-agenda-cal--week-task-row (row text-budget)
  "Render one compact task line for ROW inside a week column."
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
         (text (expr (etaf-agenda-clip-text (or (plist-get row :title) "") text-budget))))))))

(defun etaf-agenda-cal--week-col-budget (events tasks body-lines)
  "Compute event/task visible slices, divider flag and overflow count."
  (let* ((ev-n (length events))
         (tk-n (length tasks))
         (total (+ ev-n tk-n))
         (has-div (and (> ev-n 0) (> tk-n 0)))
         (card-h (if (and (>= body-lines 10)
                          (or (<= (+ (* 2 ev-n) (if has-div 1 0) tk-n) body-lines)
                              (<= (* 2 ev-n) (max 4 (- body-lines 4)))))
                     2 1))
         (max-ev (min ev-n (max 0 (/ (max 0 (- body-lines (if (> tk-n 0) 2 0))) card-h))))
         (used-ev (* max-ev card-h))
         (rem-after-ev (max 0 (- body-lines used-ev (if (and (> max-ev 0) (> tk-n 0)) 1 0))))
         (need-overflow (or (< max-ev ev-n) (> tk-n rem-after-ev)))
         (tk-room (if need-overflow (max 0 (1- rem-after-ev)) rem-after-ev))
         (ev-show (seq-take events max-ev))
         (tk-show (seq-take tasks (min tk-n tk-room)))
         (hidden (max 0 (- total (+ (length ev-show) (length tk-show))))))
    (list :total total :card-h card-h :ev-show ev-show :tk-show tk-show
          :hidden hidden
          :show-div (and (> (length ev-show) 0) (or (> (length tk-show) 0) (> hidden 0))))))

(etaf-define-component etaf-agenda-week-column
    (&key wd wd-short plan cell-cols body-lines col-idx sel-col on-pick)
  "Render one full-height equal-width day column in the 7-column Week Grid."
  :render
  (let* ((cell-day (plist-get wd :day))
         (selected (equal cell-day (plist-get plan :day)))
         (is-today (plist-get wd :today))
         (budget (etaf-agenda-cal--week-col-budget
                  (plist-get wd :events) (plist-get wd :tasks) body-lines))
         (total (plist-get budget :total))
         (col-bg (if selected (etaf-agenda-color :accent-soft) (etaf-agenda-color :bg)))
         (card-bg (if selected (etaf-agenda-color :surface2) (etaf-agenda-color :info-soft)))
         (trim (list '(px 1) 'solid col-bg))
         (text-budget (max 4 (- cell-cols 4)))
         (card-budget (max 4 (- cell-cols 5)))
         (b-left (when (eql col-idx 0)
                   (etaf-agenda-views--border (if (eql sel-col 0) :accent :line))))
         (b-right (etaf-agenda-views--border
                   (cond
                    ((eql col-idx 6) (if (eql sel-col 6) :accent :line))
                    ((or (eql sel-col col-idx) (eql sel-col (1+ col-idx))) :accent)
                    (t :line-soft))))
         (b-edge (etaf-agenda-views--border (if selected :accent :line))))
    (etaf-view
     (flex :flex-direction 'column
           :flex-grow 1 :flex-basis '(px 0) :min-width (list 'ch (max 6 cell-cols))
           :height (list 'lh (1+ body-lines))
           :box-sizing 'border-box :overflow 'hidden
           :background-color (when selected (etaf-agenda-color :accent-soft))
           :border-top b-edge :border-bottom b-edge
           :border-left b-left :border-right b-right
           :role 'button :tab-index 0 :pointer nil
           :on-press (lambda () (when on-pick (funcall on-pick cell-day)))
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 1))
             :border-bottom b-edge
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
          (mapcar (lambda (row)
                    (etaf-agenda-cal--week-event-card
                     row (plist-get budget :card-h) card-bg trim card-budget))
                  (plist-get budget :ev-show)))
         (expr
          (when (plist-get budget :show-div)
            (list (etaf-view (etaf-agenda-hrule :color :line-soft)))))
         (expr
          (mapcar (lambda (row) (etaf-agenda-cal--week-task-row row text-budget))
                  (plist-get budget :tk-show)))
         (box :if (> (plist-get budget :hidden) 0) :height '(lh 1)
              :wrap-mode 'none :overflow 'hidden :color (etaf-agenda-color :accent)
           (text (expr (etaf-agenda-tr "+%d more" (plist-get budget :hidden))))))))))

;;; ---------------------------------------------------------------------------
;;; 12-month Year Grid mini-month card
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-cal--year-day-cell
    (cell cur-day sel-month cell-w cell-pad pill-trim idle-fg on-pick on-zoom-month)
  "Render one day number cell inside a Year View mini-month card."
  (if (null cell)
      (etaf-view (box :width cell-w :padding cell-pad :flex-shrink 0 :height '(lh 1) ""))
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
         (char-px (if gui-p (max 6 (or (plist-get caps :cell-width) 8)) 1))
         (inner-cols (or card-inner-cols 18))
         (pill-pad-px (cond ((not gui-p) 0) ((>= inner-cols 21) 3) ((>= inner-cols 19) 2) (t 0)))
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
         (box :if curr-month :flex-shrink 0 :height '(lh 1) :color (etaf-agenda-color :accent)
           (text (expr (if (>= inner-cols 20) (etaf-agenda-tr "· Current") "•"))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :if (> m-count 0) :flex-shrink 0
              :color (if sel-month (etaf-agenda-color :accent) (etaf-agenda-color :muted))
           (text (expr (if (>= inner-cols 20)
                           (etaf-agenda-tr "%d items" m-count)
                         (number-to-string m-count))))))
       (etaf-agenda-hrule :if use-hrule :color (if sel-month :accent :line-soft))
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
                  (etaf-agenda-cal--year-day-cell
                   cell cur-day sel-month cell-w cell-pad pill-trim
                   idle-fg on-pick on-zoom-month))
                wk)))))
         weeks))))))

(provide 'etaf-agenda-views-cal-cells)
;;; etaf-agenda-views-cal-cells.el ends here
