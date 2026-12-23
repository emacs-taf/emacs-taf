;;; etaf-agenda-views-inspector.el --- Detail drawer components of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; On-demand right-rail Detail Drawer for `etaf-agenda', decomposed into
;; focused sub-components: shared header/title/notes/field atoms, the
;; dedicated Habit inspector (weekly goal stepper, 30-day consistency KPIs,
;; 28-day Mon-Sun check-in grid) and the 4-kind Entry inspector (type/status/
;; priority selectors, clickable metadata fields, activity log and actions).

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
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)
(require 'etaf-agenda-views-atoms)

;;; ---------------------------------------------------------------------------
;;; Shared inspector helpers & atoms
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-views--log-label (event)
  "Return localized label for audit log EVENT."
  (cond
   ((string-prefix-p "status:" (or event ""))
    (let ((st (substring event 7)))
      (etaf-agenda-tr "Status -> %s" (etaf-agenda-status-label st))))
   (t
    (pcase event
      ("created" (etaf-agenda-tr "Created"))
      ("done" (etaf-agenda-tr "Completed item"))
      ("reopened" (etaf-agenda-tr "Reopened"))
      ((or "migrated" "moved") (etaf-agenda-tr "Migrated date"))
      ("pulled-back" (etaf-agenda-tr "Pulled back"))
      ("rescheduled" (etaf-agenda-tr "Rescheduled"))
      ("dropped" (etaf-agenda-tr "Marked dropped"))
      ("deleted" (etaf-agenda-tr "Soft-deleted"))
      ("restored" (etaf-agenda-tr "Restored item"))
      ("status" (etaf-agenda-tr "Changed status"))
      ("priority" (etaf-agenda-tr "Changed priority"))
      ("title" (etaf-agenda-tr "Edited title"))
      ("body" (etaf-agenda-tr "Updated notes"))
      (_ (or event ""))))))

(etaf-define-component etaf-agenda-inspector-field
    (&key ref label value color bg on-press)
  "Render one quiet borderless property row in the Detail Drawer."
  :render
  (let ((lbl-w (if (member (etaf-agenda-current-language) '("zh-CN" "ja")) 6 10)))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           :role (when on-press 'button) :tab-index (when on-press 0)
           :pointer (when on-press 'hand)
           :ref ref
           :on-press on-press
       (box :width (list 'ch lbl-w) :flex-shrink 0 :overflow 'hidden :wrap-mode 'none
            :color (etaf-agenda-color :muted)
         (text (expr label)))
       (expr
        (if bg
            (etaf-view (etaf-agenda-pill :text value :fg color :bg bg :bold t))
          (etaf-view
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                :color (or color (etaf-agenda-color :ink))
                :hover-style (when on-press (etaf-agenda-views--hover-text :accent))
             (text (expr value))))))))))

(defun etaf-agenda-inspector--header (title on-close)
  "Render the inspector drawer header with TITLE and Esc close control."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
         :gap '((lh 0) (ch 1))
     (box :flex-shrink 0 :color (etaf-agenda-color :ink) :font-weight 'bold
       (text (expr title)))
     (box :flex-grow 1 :flex-basis '(px 0) "")
     (box :flex-shrink 0 :color (etaf-agenda-color :muted)
          :role 'button :tab-index 0 :pointer 'hand
          :hover-style (etaf-agenda-views--hover-text :ink)
          :on-press on-close
       (text (expr (etaf-agenda-tr "Esc close")))))))

(defun etaf-agenda-inspector--title-box
    (model id title title-editing edit-label help-msg
           on-edit-title on-edit-submit on-edit-cancel)
  "Render the inspector editable title surface pad."
  (if title-editing
      (etaf-view
       (box :width 'stretch :padding '((lh 0) (ch 1))
            :background-color (etaf-agenda-color :surface)
            :border-bottom (etaf-agenda-views--border :accent)
         (etaf-text-input :bind (plist-get model :edit-draft)
                          :label edit-label :hide-label t
                          :variant 'plain :width 'stretch
                          :ref 'etaf-agenda-edit
                          :on-submit on-edit-submit
                          :on-cancel on-edit-cancel
                          :on-blur on-edit-cancel)))
    (etaf-view
     (box :width 'stretch :padding '((lh 0) (ch 1))
          :background-color (etaf-agenda-color :surface)
          :font-weight 'bold :color (etaf-agenda-color :ink) :wrap-mode 'word
          :role 'button :tab-index 0 :pointer 'hand
          :ref 'agenda-insp-title
          :help-echo help-msg
          :on-press (lambda () (when on-edit-title (funcall on-edit-title id)))
       (text (expr title))))))

(defun etaf-agenda-inspector--tags-field (id tags on-pick-tags)
  "Render the inspector clickable Tags property row."
  (let ((empty-p (string-empty-p (or tags ""))))
    (etaf-view
     (etaf-agenda-inspector-field
      :ref 'agenda-insp-tags
      :label (etaf-agenda-tr "Tags")
      :value (if empty-p
                 (etaf-agenda-tr "Add tags")
               (mapconcat (lambda (tag) (concat "#" tag))
                          (split-string tags " " t) " "))
      :color (if empty-p (etaf-agenda-color :dim) (etaf-agenda-color :accent))
      :on-press (lambda () (when on-pick-tags (funcall on-pick-tags id)))))))

(defun etaf-agenda-inspector--notes-block
    (model body body-editing rows placeholder empty-text
           on-edit-body on-submit-body on-cancel-body)
  "Render the inspector Notes header and editable or read-only body surface."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 0)
     (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
       (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "Notes"))))
       (box :flex-grow 1 :flex-basis '(px 0) "")
       (expr
        (if body-editing
            (list
             (etaf-view
              (box :flex-shrink 0 :color (etaf-agenda-color :ok) :font-weight 'bold
                   :padding '((lh 0) (ch 1) (lh 0) (ch 0))
                   :role 'button :tab-index 0 :pointer 'hand
                   :hover-style (etaf-agenda-views--hover-text :ink)
                   :on-press (lambda ()
                               (when on-submit-body
                                 (funcall on-submit-body
                                          (etaf-value
                                           (plist-get model :inspector-body-draft)))))
                (text (expr (etaf-agenda-tr "Save")))))
             (etaf-view
              (box :flex-shrink 0 :color (etaf-agenda-color :muted)
                   :role 'button :tab-index 0 :pointer 'hand
                   :hover-style (etaf-agenda-views--hover-text :ink)
                   :on-press on-cancel-body
                (text (expr (etaf-agenda-tr "Cancel"))))))
          (list
           (etaf-view
            (box :flex-shrink 0 :color (etaf-agenda-color :accent)
                 :role 'button :tab-index 0 :pointer 'hand
                 :hover-style (etaf-agenda-views--hover-text :ink)
                 :on-press on-edit-body
              (text (expr (etaf-agenda-tr "Edit")))))))))
     (expr
      (if body-editing
          (etaf-view
           (box :width 'stretch :padding '((lh 0) (ch 1))
                :background-color (etaf-agenda-color :surface)
                :border-bottom (etaf-agenda-views--border :accent)
             (etaf-text-input :bind (plist-get model :inspector-body-draft)
                              :label (etaf-agenda-tr "Notes")
                              :hide-label t :rows rows
                              :variant 'plain :width 'stretch
                              :placeholder placeholder
                              :ref 'etaf-agenda-body-edit
                              :on-submit on-submit-body
                              :on-cancel on-cancel-body)))
        (etaf-view
         (box :width 'stretch :min-height '(lh 2) :padding '((lh 0) (ch 1))
              :background-color (etaf-agenda-color :surface)
              :color (if (string-empty-p body) (etaf-agenda-color :dim)
                       (etaf-agenda-color :muted))
              :wrap-mode 'word :role 'button :tab-index 0 :pointer nil
              :help-echo (etaf-agenda-tr "Click to edit notes")
              :on-press on-edit-body
           (text (expr (if (string-empty-p body) empty-text body))))))))))

;;; ---------------------------------------------------------------------------
;;; Dedicated Habit Detail Drawer
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-inspector--habit-goal (id htarget cjk-p on-set-habit-target)
  "Render the Weekly Goal stepper row for habit ID."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
     (box :width (list 'ch (if cjk-p 8 11)) :flex-shrink 0
          :color (etaf-agenda-color :muted)
       (text (expr (etaf-agenda-tr "Weekly Goal"))))
     (box :width '(ch 3) :flex-shrink 0 :text-align 'center
          :background-color (etaf-agenda-color :surface)
          :color (if (> htarget 1) (etaf-agenda-color :ink) (etaf-agenda-color :dim))
          :font-weight 'bold :role 'button :tab-index (when (> htarget 1) 0)
          :pointer (when (> htarget 1) 'hand) :ref 'agenda-hab-dec
          :on-press (lambda ()
                      (when (and on-set-habit-target (> htarget 1))
                        (funcall on-set-habit-target id (1- htarget))))
       (text "−"))
     (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 8) :text-align 'center
          :background-color (etaf-agenda-color :accent-soft)
          :color (etaf-agenda-color :accent) :font-weight 'bold
       (text (expr (etaf-agenda-tr "%d days/wk" htarget))))
     (box :width '(ch 3) :flex-shrink 0 :text-align 'center
          :background-color (etaf-agenda-color :surface)
          :color (if (< htarget 7) (etaf-agenda-color :ink) (etaf-agenda-color :dim))
          :font-weight 'bold :role 'button :tab-index (when (< htarget 7) 0)
          :pointer (when (< htarget 7) 'hand) :ref 'agenda-hab-inc
          :on-press (lambda ()
                      (when (and on-set-habit-target (< htarget 7))
                        (funcall on-set-habit-target id (1+ htarget))))
       (text "+")))))

(defun etaf-agenda-inspector--habit-stats (hdetail)
  "Render 30-day consistency, current streak and best streak KPI pads."
  (let ((pct30 (or (plist-get hdetail :pct-30) 0))
        (cur-st (or (plist-get hdetail :current-streak) 0))
        (best-st (or (plist-get hdetail :best-streak) 0)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "30-Day Consistency"))))
       (flex :flex-direction 'row :width 'stretch :gap '((lh 0) (ch 1))
             :padding '((lh 1) (ch 0) (lh 0) (ch 0))
         (column :flex-grow 1 :flex-basis '(px 0) :cross-align 'center :item-gap '(lh 0)
                 :background-color (etaf-agenda-color :surface)
           (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :ok)
             (text (expr (format "%d%%" pct30))))
           (box :height '(lh 1) :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "30d")))))
         (column :flex-grow 1 :flex-basis '(px 0) :cross-align 'center :item-gap '(lh 0)
                 :background-color (etaf-agenda-color :surface)
           (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :warning)
             (text (expr (etaf-agenda-tr "%dd" cur-st))))
           (box :height '(lh 1) :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "Streak")))))
         (column :flex-grow 1 :flex-basis '(px 0) :cross-align 'center :item-gap '(lh 0)
                 :background-color (etaf-agenda-color :surface)
           (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :accent)
             (text (expr (etaf-agenda-tr "%dd" best-st))))
           (box :height '(lh 1) :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "Best"))))))))))

(defun etaf-agenda-inspector--habit-grid-cell (id cell on-toggle-habit)
  "Render one square tile in the Habit inspector's 28-day grid."
  (let ((cdone (plist-get cell :done))
        (cday (plist-get cell :day))
        (istod (plist-get cell :is-today)))
    (if (plist-get cell :future)
        (etaf-view (box :width '(ch 3) :flex-shrink 0 :height '(lh 1) ""))
      (etaf-view
       (etaf-agenda-square-tile
        :filled (or cdone (not istod))
        :color (cond (cdone (etaf-agenda-color :ok))
                     (istod (etaf-agenda-color :accent))
                     (t (etaf-agenda-color :heat0)))
        :size 0.80 :cell-cols 3
        :help (etaf-agenda-tr "%s · %s (click to toggle)"
                              (etaf-agenda--date-label cday)
                              (etaf-agenda-tr (if cdone "Checked in" "Not checked")))
        :on-press (lambda ()
                    (when on-toggle-habit (funcall on-toggle-habit id cday))))))))

(defun etaf-agenda-inspector--habit-grid28 (id grid28 on-toggle-habit)
  "Render the interactive 28-day Mon-Sun habit check-in grid."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 0)
     (box :height '(lh 1) :color (etaf-agenda-color :muted)
       (text (expr (etaf-agenda-tr "Last 28 Days (Mon–Sun)"))))
     (flex :flex-direction 'row :align-items 'center :justify-content 'center
           :width 'stretch :height '(lh 1)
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
          (flex :flex-direction 'row :align-items 'center :justify-content 'center
                :width 'stretch :height '(lh 1)
            (expr
             (mapcar (lambda (cell)
                       (etaf-agenda-inspector--habit-grid-cell id cell on-toggle-habit))
                     wk)))))
       grid28)))))

(etaf-define-component etaf-agenda-habit-inspector
    (&key model entry today cjk-p title-editing body-editing
          on-close on-edit-title on-edit-submit on-edit-cancel
          on-set-habit-target on-pick-area on-pick-tags on-toggle-habit
          on-edit-body on-submit-body on-cancel-body on-delete)
  "Render the dedicated Habit Detail Drawer."
  :render
  (let* ((id (plist-get entry :id))
         (hdetail (plist-get entry :habit-detail))
         (htarget (or (plist-get entry :habit-target) 7))
         (htoday-done (plist-get hdetail :today-done))
         (body (or (plist-get entry :body) "")))
    (etaf-view
     (column :width 'stretch :min-width '(ch 0) :item-gap '(lh 0)
             :padding '((lh 1) (ch 2) (lh 1) (ch 2))
       (expr (etaf-agenda-inspector--header (etaf-agenda-tr "Habit Details") on-close))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--title-box
              model id (plist-get entry :title) title-editing
              (etaf-agenda-tr "Edit habit")
              (etaf-agenda-tr "Click or press e to rename habit")
              on-edit-title on-edit-submit on-edit-cancel))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--habit-goal id htarget cjk-p on-set-habit-target))
       (box :height '(lh 1))
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-area
        :label (etaf-agenda-tr "Area")
        :value (concat "● " (plist-get entry :area-name))
        :color (etaf-agenda-color :ok)
        :on-press (lambda () (when on-pick-area (funcall on-pick-area id))))
       (expr (etaf-agenda-inspector--tags-field id (plist-get entry :tags) on-pick-tags))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--habit-stats hdetail))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--habit-grid28 id (plist-get hdetail :grid-28) on-toggle-habit))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--notes-block
              model body body-editing 2 nil (etaf-agenda-tr "Add habit cue or notes...")
              on-edit-body on-submit-body on-cancel-body))
       (box :height '(lh 1))
       (flex :flex-direction 'row :align-items 'center :width 'stretch :gap '((lh 0) (ch 2))
         (box :width '(ch 14) :flex-shrink 0 :height '(lh 1) :text-align 'center
              :background-color (etaf-agenda-color :ok-soft)
              :color (etaf-agenda-color :ok) :font-weight 'bold
              :role 'button :tab-index 0 :pointer 'hand
              :on-press (lambda () (when on-toggle-habit (funcall on-toggle-habit id today)))
           (text (expr (etaf-agenda-tr (if htoday-done "Undo Check-in" "✓ Check in")))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :height '(lh 1)
              :color (etaf-agenda-color :danger)
              :hover-style (etaf-agenda-views--hover-text :ink)
              :role 'button :tab-index 0 :pointer 'hand
              :on-press (lambda () (when on-delete (funcall on-delete id)))
           (text (expr (etaf-agenda-tr "Delete Habit")))))))))

;;; ---------------------------------------------------------------------------
;;; Standard 4-Kind Entry Detail Drawer
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-inspector--kind-row (id kind rl-cols sel-lbl-w on-set-kind)
  "Render the 4-option Type selector row for entry ID."
  (let ((opts (list (cons "task" (etaf-agenda-kind-label "task"))
                    (cons "event" (etaf-agenda-kind-label "event"))
                    (cons "note" (etaf-agenda-kind-label "note"))
                    (cons "question" (if (>= rl-cols 37)
                                         (etaf-agenda-kind-label "question")
                                       (etaf-agenda-tr "Ask"))))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
       (box :width (list 'ch sel-lbl-w) :flex-shrink 0 :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "Type"))))
       (expr
        (mapcar
         (lambda (pair)
           (let ((k (car pair)) (lbl (cdr pair)) (act (equal kind (car pair))))
             (etaf-view
              (box :flex-grow 1 :flex-basis 'auto :min-width '(ch 3)
                   :height '(lh 1) :text-align 'center :wrap-mode 'none :overflow 'hidden
                   :background-color (when act (etaf-agenda-color :accent-soft))
                   :color (if act (etaf-agenda-color :accent) (etaf-agenda-color :dim))
                   :font-weight (if act 'bold 'normal)
                   :hover-style (unless act (etaf-agenda-views--hover))
                   :role 'button :tab-index 0 :pointer (unless act 'hand)
                   :on-press (lambda () (when (and on-set-kind (not act))
                                          (funcall on-set-kind id k)))
                (text (expr lbl))))))
         opts))))))

(defun etaf-agenda-inspector--status-row
    (id status done rl-cols sel-lbl-w on-set-status on-cycle-status)
  "Render the Status selector row (or compact cycle field on narrow rails)."
  (if (>= rl-cols 28)
      (let ((opts (list (list "open" (etaf-agenda-status-label "open") :ink :surface2)
                        (list "doing" (etaf-agenda-status-label "doing") :info :info-soft)
                        (list "waiting" (if (>= rl-cols 36)
                                            (etaf-agenda-status-label "waiting")
                                          (etaf-agenda-tr "Wait"))
                              :warning :warning-soft)
                        (list "done" (etaf-agenda-status-label "done") :ok :ok-soft))))
        (etaf-view
         (flex :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           (box :width (list 'ch sel-lbl-w) :flex-shrink 0 :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "Status"))))
           (expr
            (mapcar
             (lambda (st)
               (let ((sv (nth 0 st)) (sl (nth 1 st)) (col (nth 2 st))
                     (act (equal status (nth 0 st))))
                 (etaf-view
                  (box :flex-grow 1 :flex-basis 'auto :min-width '(ch 3)
                       :height '(lh 1) :text-align 'center :wrap-mode 'none :overflow 'hidden
                       :background-color (when act (etaf-agenda-color (nth 3 st)))
                       :color (if act (etaf-agenda-color col) (etaf-agenda-color :dim))
                       :font-weight (if act 'bold 'normal)
                       :role 'button :tab-index 0 :pointer (unless act 'hand)
                       :hover-style (unless act (etaf-agenda-views--hover))
                       :on-press (lambda () (when (and on-set-status (not act))
                                              (funcall on-set-status id sv)))
                    (text (expr sl))))))
             opts)))))
    (etaf-view
     (etaf-agenda-inspector-field
      :ref 'agenda-insp-status
      :label (etaf-agenda-tr "Status") :value (etaf-agenda-status-label status)
      :color (cond (done (etaf-agenda-color :ok))
                   ((equal status "doing") (etaf-agenda-color :info))
                   ((equal status "waiting") (etaf-agenda-color :warning))
                   (t (etaf-agenda-color :ink)))
      :bg (cond (done (etaf-agenda-color :ok-soft))
                ((equal status "doing") (etaf-agenda-color :info-soft))
                ((equal status "waiting") (etaf-agenda-color :warning-soft))
                (t (etaf-agenda-color :surface2)))
      :on-press (lambda () (when on-cycle-status (funcall on-cycle-status id)))))))

(defun etaf-agenda-inspector--priority-row
    (id prio rl-cols sel-lbl-w on-set-priority on-cycle-priority)
  "Render the Priority selector row (or compact cycle field on narrow rails)."
  (if (>= rl-cols 28)
      (let ((opts (list (list 1 "P1" :danger :danger-soft)
                        (list 2 "P2" :warning :warning-soft)
                        (list 3 "P3" :muted :surface2)
                        (list nil (etaf-agenda-tr "None") :dim :surface2))))
        (etaf-view
         (flex :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           (box :width (list 'ch sel-lbl-w) :flex-shrink 0 :color (etaf-agenda-color :muted)
             (text (expr (etaf-agenda-tr "Priority"))))
           (expr
            (mapcar
             (lambda (pr)
               (let ((pv (nth 0 pr)) (pl (nth 1 pr)) (col (nth 2 pr))
                     (act (equal prio (nth 0 pr))))
                 (etaf-view
                  (box :flex-grow 1 :flex-basis 'auto :min-width '(ch 3)
                       :height '(lh 1) :text-align 'center :wrap-mode 'none :overflow 'hidden
                       :background-color (when act (etaf-agenda-color (nth 3 pr)))
                       :color (if act (etaf-agenda-color col) (etaf-agenda-color :dim))
                       :font-weight (if act 'bold 'normal)
                       :role 'button :tab-index 0 :pointer (unless act 'hand)
                       :hover-style (unless act (etaf-agenda-views--hover))
                       :on-press (lambda () (when (and on-set-priority (not act))
                                              (funcall on-set-priority id pv)))
                    (text (expr pl))))))
             opts)))))
    (let ((prio-label (pcase prio
                        (1 (etaf-agenda-tr "P1 Urgent"))
                        (2 (etaf-agenda-tr "P2 High"))
                        (3 (etaf-agenda-tr "P3 Normal"))
                        (_ (etaf-agenda-tr "None")))))
      (etaf-view
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-prio
        :label (etaf-agenda-tr "Priority") :value prio-label
        :color (pcase prio (1 (etaf-agenda-color :danger))
                 (2 (etaf-agenda-color :warning)) (_ (etaf-agenda-color :muted)))
        :bg (pcase prio (1 (etaf-agenda-color :danger-soft))
              (2 (etaf-agenda-color :warning-soft)) (_ (etaf-agenda-color :surface2)))
        :on-press (lambda () (when on-cycle-priority (funcall on-cycle-priority id))))))))

(defun etaf-agenda-inspector--entry-fields
    (e id val-budget on-pick-scheduled on-pick-time on-pick-deadline
       on-pick-estimate on-pick-recurrence on-pick-area on-pick-project on-pick-tags)
  "Render clickable date, time, repeat, area, project and tag fields for E."
  (let* ((kind (plist-get e :kind))
         (sched (plist-get e :scheduled))
         (dl (plist-get e :deadline))
         (time-str (etaf-agenda--time-range-label (plist-get e :at) (plist-get e :end-at)))
         (est (etaf-agenda--duration-label (plist-get e :estimate)))
         (rec (plist-get e :recurrence))
         (proj-raw (cond
                    ((and (plist-get e :project-name) (plist-get e :stage-name))
                     (format "%s / %s" (plist-get e :project-name) (plist-get e :stage-name)))
                    ((plist-get e :project-name))
                    (t (etaf-agenda-tr "No project")))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-sched :label (etaf-agenda-tr "Scheduled")
        :value (if sched (etaf-agenda--date-label sched) (etaf-agenda-tr "Unscheduled"))
        :on-press (lambda () (when on-pick-scheduled (funcall on-pick-scheduled id))))
       (etaf-agenda-inspector-field
        :if (or time-str (member kind '("task" "event")))
        :ref 'agenda-insp-time :label (etaf-agenda-tr "Time Slot")
        :value (or time-str (etaf-agenda-tr "+ Set time slot"))
        :color (if time-str (etaf-agenda-color :info) (etaf-agenda-color :dim))
        :on-press (lambda () (when on-pick-time (funcall on-pick-time id))))
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-deadline :label (etaf-agenda-tr "Deadline")
        :value (if dl (etaf-agenda--date-label dl) "—")
        :color (if dl (etaf-agenda-color :warning) (etaf-agenda-color :dim))
        :on-press (lambda () (when on-pick-deadline (funcall on-pick-deadline id))))
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-est :label (etaf-agenda-tr "Estimate")
        :value (or est "—")
        :color (if est (etaf-agenda-color :ink) (etaf-agenda-color :dim))
        :on-press (lambda () (when on-pick-estimate (funcall on-pick-estimate id))))
       (etaf-agenda-inspector-field
        :if (not (member kind '("note" "question")))
        :ref 'agenda-insp-rec :label (etaf-agenda-tr "Repeat")
        :value (if rec (etaf-agenda-recurrence-label rec) (etaf-agenda-tr "No repeat"))
        :color (if rec (etaf-agenda-color :ink) (etaf-agenda-color :dim))
        :on-press (lambda () (when on-pick-recurrence (funcall on-pick-recurrence id))))
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-area :label (etaf-agenda-tr "Area")
        :value (concat "● " (plist-get e :area-name))
        :color (etaf-agenda-color :accent)
        :on-press (lambda () (when on-pick-area (funcall on-pick-area id))))
       (etaf-agenda-inspector-field
        :ref 'agenda-insp-proj :label (etaf-agenda-tr "Project")
        :value (etaf-agenda-clip-text proj-raw val-budget)
        :color (if (plist-get e :project-name) (etaf-agenda-color :ink) (etaf-agenda-color :dim))
        :on-press (lambda () (when on-pick-project (funcall on-pick-project id))))
       (expr (etaf-agenda-inspector--tags-field id (plist-get e :tags) on-pick-tags))))))

(defun etaf-agenda-inspector--activity-log (e logs)
  "Render the Entry inspector's Activity Log heading and recent entries."
  (let* ((pushes (or (plist-get e :pushes) 0))
         (history-meta (if (> pushes 0)
                           (etaf-agenda-tr "Created %s · Moved %d" (plist-get e :created) pushes)
                         (etaf-agenda-tr "Created %s" (plist-get e :created)))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :muted)
           (text (expr (etaf-agenda-tr "Activity Log"))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :color (etaf-agenda-color :dim)
           (text (expr history-meta))))
       (expr
        (mapcar
         (lambda (log)
           (let ((at (plist-get log :at)))
             (etaf-view
              (box :height '(lh 1) :color (etaf-agenda-color :dim)
                   :wrap-mode 'none :overflow 'hidden
                (text (expr (format "%s  %s"
                                    (if (integerp at)
                                        (format-time-string "%m-%d %H:%M" (seconds-to-time at))
                                      "—")
                                    (etaf-agenda-views--log-label (plist-get log :event)))))))))
         (seq-take logs 3)))))))

(defun etaf-agenda-inspector--entry-actions
    (id done rl-cols on-toggle on-migrate on-drop on-delete)
  "Render the Entry inspector bottom action bar."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center :width 'stretch
         :gap (if (>= rl-cols 34) '((lh 0) (ch 2)) '((lh 0) (ch 1)))
     (box :width (if (>= rl-cols 33) '(ch 12) '(ch 11))
          :flex-shrink 0 :height '(lh 1) :text-align 'center
          :background-color (etaf-agenda-color :ok-soft)
          :color (etaf-agenda-color :ok) :font-weight 'bold
          :role 'button :tab-index 0 :pointer 'hand
          :on-press (lambda () (when on-toggle (funcall on-toggle id)))
       (text (expr (etaf-agenda-tr (if done "Undo Done" "✓ Complete")))))
     (box :flex-shrink 0 :height '(lh 1)
          :color (etaf-agenda-color :muted)
          :hover-style (etaf-agenda-views--hover-text :ink)
          :role 'button :tab-index 0 :pointer 'hand
          :on-press (lambda () (when on-migrate (funcall on-migrate id)))
       (text (expr (etaf-agenda-tr "Move"))))
     (box :flex-shrink 0 :height '(lh 1)
          :color (etaf-agenda-color :muted)
          :hover-style (etaf-agenda-views--hover-text :ink)
          :role 'button :tab-index 0 :pointer 'hand
          :on-press (lambda () (when on-drop (funcall on-drop id)))
       (text (expr (etaf-agenda-tr "Drop"))))
     (box :flex-grow 1 :flex-basis '(px 0) "")
     (box :flex-shrink 0 :height '(lh 1)
          :color (etaf-agenda-color :danger)
          :hover-style (etaf-agenda-views--hover-text :ink)
          :role 'button :tab-index 0 :pointer 'hand
          :on-press (lambda () (when on-delete (funcall on-delete id)))
       (text (expr (etaf-agenda-tr "Delete")))))))

(etaf-define-component etaf-agenda-entry-inspector
    (&key model entry logs rl-cols cjk-p title-editing body-editing
          on-close on-set-kind on-set-status on-set-priority
          on-cycle-status on-cycle-priority
          on-edit-title on-edit-submit on-edit-cancel
          on-pick-scheduled on-pick-deadline on-pick-time
          on-pick-estimate on-pick-area on-pick-project on-pick-tags
          on-pick-recurrence on-edit-body on-submit-body on-cancel-body
          on-toggle on-migrate on-drop on-delete)
  "Render the calm borderless 4-Kind Entry Detail Drawer."
  :render
  (let* ((id (plist-get entry :id))
         (status (plist-get entry :status))
         (done (equal status "done"))
         (sel-lbl-w (if cjk-p 6 8))
         (val-budget (max 10 (- rl-cols (if cjk-p 11 15)))))
    (etaf-view
     (column :width 'stretch :min-width '(ch 0) :item-gap '(lh 0)
             :padding '((lh 1) (ch 1) (lh 1) (ch 1))
       (expr (etaf-agenda-inspector--header (etaf-agenda-tr "Item Details") on-close))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--title-box
              model id (plist-get entry :title) title-editing
              (etaf-agenda-tr "Edit title")
              (etaf-agenda-tr "Click or press e to edit title")
              on-edit-title on-edit-submit on-edit-cancel))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--kind-row
              id (plist-get entry :kind) rl-cols sel-lbl-w on-set-kind))
       (expr (etaf-agenda-inspector--status-row
              id status done rl-cols sel-lbl-w on-set-status on-cycle-status))
       (expr (etaf-agenda-inspector--priority-row
              id (plist-get entry :priority) rl-cols sel-lbl-w
              on-set-priority on-cycle-priority))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--entry-fields
              entry id val-budget
              on-pick-scheduled on-pick-time on-pick-deadline on-pick-estimate
              on-pick-recurrence on-pick-area on-pick-project on-pick-tags))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--notes-block
              model (or (plist-get entry :body) "") body-editing 3
              (etaf-agenda-tr "Write notes, C-c C-c to save, C-c C-k to cancel...")
              (etaf-agenda-tr "Add notes...")
              on-edit-body on-submit-body on-cancel-body))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--activity-log entry logs))
       (box :height '(lh 1))
       (expr (etaf-agenda-inspector--entry-actions
              id done rl-cols on-toggle on-migrate on-drop on-delete))))))

;;; ---------------------------------------------------------------------------
;;; Inspector Dispatcher
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-inspector
    (&key model layout on-close on-set-kind on-set-status on-set-priority
          on-cycle-status on-cycle-priority
          on-edit-title on-edit-submit on-edit-cancel
          on-pick-scheduled on-pick-deadline on-pick-time
          on-pick-estimate on-pick-area on-pick-project on-pick-tags
          on-pick-recurrence on-set-habit-target on-toggle-habit
          on-edit-body on-submit-body on-cancel-body
          on-toggle on-migrate on-drop on-delete)
  "Render the calm borderless Entry or Dedicated Habit Detail Drawer."
  :render
  (let* ((snapshot (etaf-agenda--read model))
         (inspector-id (etaf-value (plist-get model :inspector)))
         (today (etaf-agenda--today))
         (entry (etaf-agenda--inspector-entry snapshot inspector-id today))
         (id (plist-get entry :id))
         (title-editing (equal (etaf-value (plist-get model :editing)) id))
         (body-editing (etaf-value (plist-get model :inspector-body-editing)))
         (cjk-p (member (etaf-agenda-current-language) '("zh-CN" "ja"))))
    (if (plist-get entry :habit-p)
        (etaf-view
         (etaf-agenda-habit-inspector
          :model model :entry entry :today today :cjk-p cjk-p
          :title-editing title-editing :body-editing body-editing
          :on-close on-close :on-edit-title on-edit-title
          :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel
          :on-set-habit-target on-set-habit-target
          :on-pick-area on-pick-area :on-pick-tags on-pick-tags
          :on-toggle-habit on-toggle-habit
          :on-edit-body on-edit-body :on-submit-body on-submit-body
          :on-cancel-body on-cancel-body :on-delete on-delete))
      (etaf-view
       (etaf-agenda-entry-inspector
        :model model :entry entry
        :logs (etaf-value (plist-get model :inspector-logs))
        :rl-cols (plist-get layout :rail-cols) :cjk-p cjk-p
        :title-editing title-editing :body-editing body-editing
        :on-close on-close
        :on-set-kind on-set-kind :on-set-status on-set-status
        :on-set-priority on-set-priority
        :on-cycle-status on-cycle-status :on-cycle-priority on-cycle-priority
        :on-edit-title on-edit-title
        :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel
        :on-pick-scheduled on-pick-scheduled :on-pick-deadline on-pick-deadline
        :on-pick-time on-pick-time :on-pick-estimate on-pick-estimate
        :on-pick-area on-pick-area :on-pick-project on-pick-project
        :on-pick-tags on-pick-tags :on-pick-recurrence on-pick-recurrence
        :on-edit-body on-edit-body :on-submit-body on-submit-body
        :on-cancel-body on-cancel-body
        :on-toggle on-toggle :on-migrate on-migrate
        :on-drop on-drop :on-delete on-delete)))))

(provide 'etaf-agenda-views-inspector)
;;; etaf-agenda-views-inspector.el ends here
