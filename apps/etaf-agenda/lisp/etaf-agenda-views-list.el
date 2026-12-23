;;; etaf-agenda-views-list.el --- List, Project and Trash page views of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Grouped List page, staged Project page with completion progress and Trash
;; recovery page views for `etaf-agenda'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-capture)

;;; ---------------------------------------------------------------------------
;;; List Page
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-list--header
    (plan grouping area total show-done on-grouping on-clear-area
          on-rename-area on-delete-area on-toggle-completed)
  "Render List page's grouping switcher, active area badge and completion toggle."
  (etaf-view
   (flex :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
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
       (text (expr (etaf-agenda-tr (if show-done "✓ Show Done" "○ Hide Done"))))))))

(defun etaf-agenda-list--group-nodes
    (model plan grp idx layout area day grouping short-p
           on-expand-group on-select on-toggle on-open on-edit-submit on-edit-cancel)
  "Return rendered view nodes for one List page group GRP at index IDX."
  (let* ((gid (plist-get grp :id))
         (grows (plist-get grp :rows))
         (archive-p (or (plist-get grp :archive)
                        (memq (plist-get grp :key) '(done history))))
         (cap (etaf-agenda-group-limit
               (plist-get plan :expanded-groups) gid archive-p
               (plist-get plan :group-caps)))
         (shown (seq-take grows cap))
         (hidden (- (length grows) (length shown))))
    (delq nil
          (list
           (when (> idx 0)
             (etaf-view (box :height (if short-p '(lh 1) '(lh 2)))))
           (etaf-view
            (etaf-agenda-section-head
             :title (plist-get grp :title)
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
                    :model model :row row :layout layout :area area :day day
                    :show-context (not (memq grouping '(area project)))
                    :on-select on-select :on-toggle on-toggle :on-open on-open
                    :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                shown))
              (etaf-agenda-expand-row
               :if (> hidden 0) :group-key gid :hidden hidden
               :total (length grows) :on-expand on-expand-group)))))))

(etaf-define-component etaf-agenda-list-page
    (&key model draft-actions on-expand-group
          on-grouping on-toggle-completed on-select on-toggle on-open
          on-clear-area on-rename-area on-delete-area
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the calm borderless List page."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (groups (plist-get plan :list-groups))
         (total (apply #'+ (mapcar (lambda (g) (plist-get g :count)) groups)))
         (layout (plist-get plan :layout))
         (short-p (plist-get layout :short))
         (area (plist-get plan :area))
         (day (plist-get plan :day))
         (grouping (plist-get plan :grouping))
         (drafting (plist-get plan :drafting)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (expr (etaf-agenda-list--header
              plan grouping area total (plist-get plan :show-completed)
              on-grouping on-clear-area on-rename-area on-delete-area on-toggle-completed))
       (box :height '(lh 1))
       (expr
        (when (and drafting (eq (plist-get drafting :target) 'list))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-agenda-capture-row :model model :draft-actions draft-actions
                                      :on-submit on-draft-submit :on-cancel on-draft-cancel)
             (box :height '(lh 1))))))
       (expr
        (if (null groups)
            (list (etaf-view
                   (etaf-ui-empty
                    :title (etaf-agenda-tr "No matching items")
                    :description (etaf-agenda-tr
                                  "Press a to add a task, or adjust search and area filters."))))
          (apply
           #'append
           (cl-mapcar
            (lambda (grp idx)
              (etaf-agenda-list--group-nodes
               model plan grp idx layout area day grouping short-p
               on-expand-group on-select on-toggle on-open on-edit-submit on-edit-cancel))
            groups
            (number-sequence 0 (1- (length groups)))))))))))

;;; ---------------------------------------------------------------------------
;;; Project Page
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-project--empty-state
    (model drafting draft-actions on-add-project on-draft-submit on-draft-cancel)
  "Render Project page empty state when no projects exist yet."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 0)
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
       (box :font-weight 'bold :color (etaf-agenda-color :ink)
         (text (expr (etaf-agenda-tr "Projects")))))
     (box :height '(lh 1))
     (expr
      (when (and drafting (eq (plist-get drafting :target) 'project))
        (etaf-view
         (column :width 'stretch :item-gap '(lh 0)
           (etaf-agenda-capture-row
            :model model :draft-actions draft-actions
            :placeholder (etaf-agenda-tr "Add task (use +Project to create one)...")
            :on-submit on-draft-submit :on-cancel on-draft-cancel)
           (box :height '(lh 1))))))
     (etaf-ui-empty :title (etaf-agenda-tr "No projects yet")
                 :description (etaf-agenda-tr
                               "Create your first project via `Projects +' or P, or capture `Task +Project'.")
                 :action-label (etaf-agenda-tr "+ Create Project")
                 :on-action on-add-project))))

(defun etaf-agenda-project--header
    (proj pid inner-cols on-edit-project on-archive-project on-delete-project on-add-stage)
  "Render Project title row, optional goal and progress bar."
  (let* ((goal (or (plist-get proj :goal) ""))
         (done (plist-get proj :done))
         (total (plist-get proj :total))
         (pct-str (format "%d/%d · %d%%" done total (plist-get proj :progress)))
         (bar-cols (max 14 (- inner-cols (string-width pct-str) 3))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (plist-get proj :name))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover-text :ink)
              :help-echo (etaf-agenda-tr "Edit project name & goal")
              :on-press (lambda () (when on-edit-project (funcall on-edit-project pid)))
           (text (expr (etaf-agenda-tr "Edit"))))
         (box :flex-shrink 0 :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover-text :ink)
              :help-echo (etaf-agenda-tr "Archive project (u to undo)")
              :on-press (lambda () (when on-archive-project (funcall on-archive-project pid nil)))
           (text (expr (etaf-agenda-tr "Archive"))))
         (box :flex-shrink 0 :padding '((lh 0) (ch 1)) :color (etaf-agenda-color :muted)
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
            :wrap-mode 'none :overflow 'hidden :color (etaf-agenda-color :muted)
         (text (expr goal)))
       (box :height '(lh 1))
       (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
         (etaf-agenda-hbar :ratio (if (zerop total) 0.0 (/ (float done) total))
                           :width bar-cols :color (etaf-agenda-color :ok))
         (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ok)
           (text (expr pct-str))))))))

(defun etaf-agenda-project--stage-nodes
    (model plan st idx layout area day short-p drafting draft-actions
           on-rename-stage on-add-task-in-stage on-expand-group
           on-select on-toggle on-open on-draft-submit on-draft-cancel
           on-edit-submit on-edit-cancel)
  "Return rendered view nodes for one project stage ST at index IDX."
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
             :badge-text (format "%d/%d" (plist-get st :done) (plist-get st :count))
             :accent :muted
             :hint (etaf-agenda-tr "Rename")
             :on-hint (lambda () (when on-rename-stage (funcall on-rename-stage sid)))
             :action-label (etaf-agenda-tr "+ Task")
             :on-action (lambda ()
                          (when on-add-task-in-stage (funcall on-add-task-in-stage sid)))))
           (when (not short-p)
             (etaf-view (box :height '(lh 1))))
           (when show-st-draft
             (etaf-view
              (etaf-agenda-capture-row
               :model model :draft-actions draft-actions
               :placeholder (etaf-agenda-tr "Add to stage \"%s\"..." (plist-get st :title))
               :on-submit on-draft-submit :on-cancel on-draft-cancel)))
           (if srows
               (let* ((cap (etaf-agenda-group-limit
                            (plist-get plan :expanded-groups) sid nil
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
                          :model model :row row :layout layout :area area :day day
                          :show-context nil
                          :on-select on-select :on-toggle on-toggle :on-open on-open
                          :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
                      shown))
                    (etaf-agenda-expand-row
                     :if (> hidden 0) :group-key sid :hidden hidden
                     :total (length srows) :on-expand on-expand-group))))
             (unless show-st-draft
               (etaf-view
                (box :padding '((lh 0) (ch 1)) :height '(lh 1) :color (etaf-agenda-color :dim)
                  (text (expr (etaf-agenda-tr "No items in this stage")))))))))))

(defun etaf-agenda-project--loose-block
    (model plan loose layout area day short-p on-expand-group
           on-select on-toggle on-open on-edit-submit on-edit-cancel)
  "Render the Unstaged section of a project when LOOSE items exist."
  (when loose
    (let* ((cap (etaf-agenda-group-limit
                 (plist-get plan :expanded-groups) 'project-loose nil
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
               :model model :row row :layout layout :area area :day day :show-context nil
               :on-select on-select :on-toggle on-toggle :on-open on-open
               :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
           shown))
         (etaf-agenda-expand-row
          :if (> hidden 0) :group-key 'project-loose :hidden hidden
          :total (length loose) :on-expand on-expand-group))))))

(etaf-define-component etaf-agenda-project-page
    (&key model draft-actions on-expand-group
          on-select on-toggle on-open on-add-stage on-add-task-in-stage
          on-add-project on-edit-project on-archive-project on-delete-project
          on-rename-stage on-delete-stage
          on-draft-submit on-draft-cancel on-edit-submit on-edit-cancel)
  "Render the calm borderless Project page with natural in-place editing."
  :render
  (let* ((_ on-delete-stage)
         (plan (etaf-agenda-plan model t))
         (proj (plist-get plan :project-plan))
         (pid (plist-get proj :id))
         (stages (plist-get proj :stages))
         (loose (plist-get proj :loose))
         (drafting (plist-get plan :drafting))
         (layout (plist-get plan :layout))
         (area (plist-get plan :area))
         (day (plist-get plan :day))
         (short-p (plist-get layout :short)))
    (if (null pid)
        (etaf-agenda-project--empty-state
         model drafting draft-actions on-add-project on-draft-submit on-draft-cancel)
      (etaf-view
       (column :width 'stretch :item-gap '(lh 0)
         (expr (etaf-agenda-project--header
                proj pid (plist-get layout :inner-cols)
                on-edit-project on-archive-project on-delete-project on-add-stage))
         (box :height '(lh 1))
         (expr
          (when (and drafting (eq (plist-get drafting :target) 'project)
                     (null (plist-get drafting :stage)))
            (etaf-view
             (column :width 'stretch :item-gap '(lh 0)
               (etaf-agenda-capture-row
                :model model :draft-actions draft-actions
                :placeholder (etaf-agenda-tr "Add to project \"%s\"..." (plist-get proj :name))
                :on-submit on-draft-submit :on-cancel on-draft-cancel)
               (box :height '(lh 1))))))
         (expr
          (apply
           #'append
           (cl-mapcar
            (lambda (st idx)
              (etaf-agenda-project--stage-nodes
               model plan st idx layout area day short-p drafting draft-actions
               on-rename-stage on-add-task-in-stage on-expand-group
               on-select on-toggle on-open on-draft-submit on-draft-cancel
               on-edit-submit on-edit-cancel))
            stages
            (number-sequence 0 (1- (length stages))))))
         (expr (etaf-agenda-project--loose-block
                model plan loose layout area day short-p on-expand-group
                on-select on-toggle on-open on-edit-submit on-edit-cancel))
         (expr
          (when (and (null stages) (null loose))
            (etaf-view
             (etaf-ui-empty :title (etaf-agenda-tr "No items in this project yet")
                         :description (etaf-agenda-tr
                                       "Press a to add a task, or A to add a stage."))))))))))

;;; ---------------------------------------------------------------------------
;;; Trash / Dropped Recovery Page
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-trash--row (row sel-id on-select on-restore on-purge)
  "Render one dropped or deleted recovery ROW."
  (let* ((rid (plist-get row :id))
         (sel (equal sel-id rid))
         (is-del (eq (plist-get row :trash-kind) 'deleted)))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           :padding '((lh 0) (ch 1) (lh 0) (ch 0))
           :background-color (when sel (etaf-agenda-color :select))
           :role 'button :tab-index 0 :pointer 'hand
           :ref (intern (concat "agenda-row-" rid))
           :on-press (lambda () (when on-select (funcall on-select rid)))
       (box :width '(ch 2) :flex-shrink 0 :color (etaf-agenda-color :accent)
         (text (expr (if sel "▎" " "))))
       (etaf-agenda-pill :text (etaf-agenda-tr (if is-del "Deleted" "Dropped"))
                         :fg (etaf-agenda-color (if is-del :danger :warning))
                         :bg (etaf-agenda-color (if is-del :danger-soft :warning-soft))
                         :trim (if sel (etaf-agenda-color :select) (etaf-agenda-color :bg)))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :wrap-mode 'none :overflow 'hidden
            :color (if sel (etaf-agenda-color :ink) (etaf-agenda-color :muted))
         (text (expr (plist-get row :title))))
       (box :flex-shrink 0 :color (etaf-agenda-color :dim)
         (text (expr (or (plist-get row :project-name)
                         (plist-get row :area-name)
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

(etaf-define-component etaf-agenda-trash-page
    (&key model on-expand-group on-select on-restore on-purge on-back)
  "Render dropped and soft-deleted entries with 1-click restore and purge."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (rows (plist-get plan :trash-rows))
         (cap (etaf-agenda-group-limit
               (plist-get plan :expanded-groups) 'trash-all nil
               (plist-get plan :group-caps)))
         (shown (seq-take rows cap))
         (hidden (- (length rows) (length shown)))
         (sel-id (etaf-value (plist-get model :selected))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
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
                   (etaf-ui-empty
                    :title (etaf-agenda-tr "Trash is empty")
                    :description (etaf-agenda-tr
                                  "Dropped (z) or soft-deleted (d) items appear here for recovery."))))
          (append
           (mapcar (lambda (r)
                     (etaf-agenda-trash--row r sel-id on-select on-restore on-purge))
                   shown)
           (when (> hidden 0)
             (list (etaf-view
                    (etaf-agenda-expand-row
                     :group-key 'trash-all :hidden hidden
                     :total (length rows) :on-expand on-expand-group)))))))))))

(provide 'etaf-agenda-views-list)
;;; etaf-agenda-views-list.el ends here
