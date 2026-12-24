;;; etaf-agenda-views.el --- Root application shell of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes the calm, borderless single-canvas ETAF Agenda shell from focused
;; view modules: topbar, sidebar, calendar right rail and footer
;; (`etaf-agenda-views-chrome'), on-demand Detail Drawer
;; (`etaf-agenda-views-inspector') and the active page view
;; (`etaf-agenda-views-today', `etaf-agenda-views-calendar',
;; `etaf-agenda-views-list', `etaf-agenda-views-habits').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-store)
(require 'etaf-agenda-model)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-today)
(require 'etaf-agenda-views-calendar)
(require 'etaf-agenda-views-list)
(require 'etaf-agenda-views-habits)
(require 'etaf-agenda-views-chrome)
(require 'etaf-agenda-views-inspector)

(defun etaf-agenda-shell--setup-watchers (model)
  "Install reactive post-flush scroll and focus watchers for MODEL."
  (etaf-theme-provide (etaf-agenda-theme))
  (etaf-watch
   (etaf-computed
    (lambda ()
      (list (etaf-value (plist-get model :view))
            (etaf-value (plist-get model :area))
            (etaf-value (plist-get model :project))))
    :test #'equal :name 'etaf-agenda-nav-key)
   (lambda (_value _old)
     (when-let* ((rt (etaf-current-runtime)))
       (condition-case nil
           (etaf-scroll-to rt 'etaf-agenda-main 0)
         ((etaf-event-error etaf-runtime-error) nil))))
   :flush 'post :name 'etaf-agenda-reset-scroll)
  (etaf-watch
   (plist-get model :drafting)
   (lambda (value _old)
     (when value
       (when-let* ((rt (etaf-current-runtime)))
         (condition-case nil
             (etaf-scroll-into-view rt 'etaf-agenda-draft-row)
           ((etaf-event-error etaf-runtime-error) nil))
         (condition-case nil
             (etaf-text-input-begin rt 'etaf-agenda-draft)
           (etaf-event-error nil)))))
   :flush 'post :name 'etaf-agenda-draft-focus)
  (etaf-watch
   (plist-get model :editing)
   (lambda (value _old)
     (when value
       (when-let* ((rt (etaf-current-runtime)))
         (condition-case nil
             (etaf-text-input-begin rt 'etaf-agenda-edit)
           (etaf-event-error nil)))))
   :flush 'post :name 'etaf-agenda-edit-focus)
  (etaf-watch
   (plist-get model :inspector-body-editing)
   (lambda (value _old)
     (when value
       (when-let* ((rt (etaf-current-runtime)))
         (condition-case nil
             (etaf-text-input-begin rt 'etaf-agenda-body-edit)
           (etaf-event-error nil)))))
   :flush 'post :name 'etaf-agenda-body-focus)
  nil)

(defun etaf-agenda-shell--page-today-or-cal (view model actions)
  "Render Today or Calendar page for VIEW."
  (if (eq view 'calendar)
      (etaf-view
       (etaf-agenda-calendar-page
        :model model :draft-actions (plist-get actions :draft-actions)
        :on-pick-day (plist-get actions :on-pick-day)
        :on-zoom-month (plist-get actions :on-zoom-month)
        :on-prev-month (plist-get actions :on-prev-month)
        :on-next-month (plist-get actions :on-next-month)
        :on-today (plist-get actions :on-today)
        :on-mode (plist-get actions :on-calendar-mode)
        :on-select (plist-get actions :on-select)
        :on-toggle (plist-get actions :on-toggle)
        :on-open (plist-get actions :on-open)
        :on-new (plist-get actions :on-new)
        :on-draft-submit (plist-get actions :on-draft-submit)
        :on-draft-cancel (plist-get actions :on-draft-cancel)
        :on-edit-submit (plist-get actions :on-edit-submit)
        :on-edit-cancel (plist-get actions :on-edit-cancel)))
    (etaf-view
     (etaf-agenda-today-page
      :model model :draft-actions (plist-get actions :draft-actions)
      :on-expand-group (plist-get actions :on-expand-group)
      :on-select (plist-get actions :on-select)
      :on-toggle (plist-get actions :on-toggle)
      :on-toggle-habit (plist-get actions :on-toggle-habit)
      :on-open (plist-get actions :on-open)
      :on-prev-day (plist-get actions :on-prev-day)
      :on-next-day (plist-get actions :on-next-day)
      :on-today (plist-get actions :on-today)
      :on-migrate-overdue (plist-get actions :on-migrate-overdue)
      :on-clear-area (plist-get actions :on-clear-area)
      :on-rename-area (plist-get actions :on-rename-container)
      :on-view-list (lambda ()
                      (when-let* ((fn (plist-get actions :on-switch-view)))
                        (funcall fn 'list)))
      :on-draft-submit (plist-get actions :on-draft-submit)
      :on-draft-cancel (plist-get actions :on-draft-cancel)
      :on-edit-submit (plist-get actions :on-edit-submit)
      :on-edit-cancel (plist-get actions :on-edit-cancel)))))

(defun etaf-agenda-shell--active-page (view model actions)
  "Render the active page component for VIEW in MODEL using ACTIONS."
  (pcase view
    ((or 'calendar 'today) (etaf-agenda-shell--page-today-or-cal view model actions))
    ('list
     (etaf-view
      (etaf-agenda-list-page
       :model model :draft-actions (plist-get actions :draft-actions)
       :on-expand-group (plist-get actions :on-expand-group)
       :on-grouping (plist-get actions :on-grouping)
       :on-toggle-completed (plist-get actions :on-toggle-completed)
       :on-select (plist-get actions :on-select)
       :on-toggle (plist-get actions :on-toggle)
       :on-open (plist-get actions :on-open)
       :on-clear-area (plist-get actions :on-clear-area)
       :on-rename-area (plist-get actions :on-rename-container)
       :on-delete-area (plist-get actions :on-delete-container)
       :on-draft-submit (plist-get actions :on-draft-submit)
       :on-draft-cancel (plist-get actions :on-draft-cancel)
       :on-edit-submit (plist-get actions :on-edit-submit)
       :on-edit-cancel (plist-get actions :on-edit-cancel))))
    ('project
     (etaf-view
      (etaf-agenda-project-page
       :model model :draft-actions (plist-get actions :draft-actions)
       :on-expand-group (plist-get actions :on-expand-group)
       :on-select (plist-get actions :on-select)
       :on-toggle (plist-get actions :on-toggle)
       :on-open (plist-get actions :on-open)
       :on-add-stage (plist-get actions :on-add-stage)
       :on-add-task-in-stage (plist-get actions :on-add-task-in-stage)
       :on-add-project (plist-get actions :on-add-project)
       :on-edit-project (plist-get actions :on-edit-project)
       :on-archive-project (plist-get actions :on-archive-container)
       :on-delete-project (plist-get actions :on-delete-container)
       :on-rename-stage (plist-get actions :on-rename-container)
       :on-delete-stage (plist-get actions :on-delete-container)
       :on-draft-submit (plist-get actions :on-draft-submit)
       :on-draft-cancel (plist-get actions :on-draft-cancel)
       :on-edit-submit (plist-get actions :on-edit-submit)
       :on-edit-cancel (plist-get actions :on-edit-cancel))))
    ('habits
     (etaf-view
      (etaf-agenda-habits-page
       :model model :draft-actions (plist-get actions :draft-actions)
       :on-select (plist-get actions :on-select)
       :on-toggle-day (plist-get actions :on-toggle-habit)
       :on-open (plist-get actions :on-open)
       :on-draft-submit (plist-get actions :on-draft-submit)
       :on-draft-cancel (plist-get actions :on-draft-cancel)
       :on-edit-submit (plist-get actions :on-edit-submit)
       :on-edit-cancel (plist-get actions :on-edit-cancel))))
    ('review
     (etaf-view
      (etaf-agenda-review-page
       :model model :draft-actions (plist-get actions :draft-actions)
       :on-prev-month (plist-get actions :on-prev-month)
       :on-next-month (plist-get actions :on-next-month)
       :on-today (plist-get actions :on-today)
       :on-open (plist-get actions :on-open)
       :on-jump-day (plist-get actions :on-jump-day)
       :on-view-trash (plist-get actions :on-view-trash)
       :on-draft-submit (plist-get actions :on-draft-submit)
       :on-draft-cancel (plist-get actions :on-draft-cancel))))
    ('trash
     (etaf-view
      (etaf-agenda-trash-page
       :model model :on-expand-group (plist-get actions :on-expand-group)
       :on-select (plist-get actions :on-select)
       :on-restore (plist-get actions :on-restore)
       :on-purge (plist-get actions :on-purge)
       :on-back (lambda ()
                  (when-let* ((fn (plist-get actions :on-switch-view)))
                    (funcall fn 'today))))))
    (_ (etaf-agenda-shell--page-today-or-cal 'today model actions))))

(defun etaf-agenda-shell--rail-content (inspector-open model layout actions)
  "Render the on-demand Detail Drawer or Calendar Selected-Day right rail."
  (if inspector-open
      (etaf-view
       (etaf-agenda-inspector
        :model model :layout layout
        :on-close (plist-get actions :on-close-inspector)
        :on-set-kind (plist-get actions :on-set-kind)
        :on-set-status (plist-get actions :on-set-status)
        :on-set-priority (plist-get actions :on-set-priority)
        :on-cycle-status (plist-get actions :on-cycle-status)
        :on-cycle-priority (plist-get actions :on-cycle-priority)
        :on-edit-title (plist-get actions :on-edit-title)
        :on-edit-submit (plist-get actions :on-edit-submit)
        :on-edit-cancel (plist-get actions :on-edit-cancel)
        :on-pick-scheduled (plist-get actions :on-pick-scheduled)
        :on-pick-deadline (plist-get actions :on-pick-deadline)
        :on-pick-time (plist-get actions :on-pick-time)
        :on-pick-estimate (plist-get actions :on-pick-estimate)
        :on-pick-area (plist-get actions :on-pick-area)
        :on-pick-project (plist-get actions :on-pick-project)
        :on-pick-tags (plist-get actions :on-pick-tags)
        :on-pick-recurrence (plist-get actions :on-pick-recurrence)
        :on-set-habit-target (plist-get actions :on-set-habit-target)
        :on-toggle-habit (plist-get actions :on-toggle-habit)
        :on-edit-body (plist-get actions :on-edit-body)
        :on-submit-body (plist-get actions :on-submit-body)
        :on-cancel-body (plist-get actions :on-cancel-body)
        :on-toggle (plist-get actions :on-toggle)
        :on-migrate (plist-get actions :on-migrate)
        :on-drop (plist-get actions :on-drop)
        :on-delete (plist-get actions :on-delete)))
    (etaf-view
     (etaf-agenda-rail-calendar
      :model model
      :on-select (plist-get actions :on-select)
      :on-toggle (plist-get actions :on-toggle)
      :on-open (plist-get actions :on-open)
      :on-new (plist-get actions :on-new)
      :on-edit-submit (plist-get actions :on-edit-submit)
      :on-edit-cancel (plist-get actions :on-edit-cancel)))))

(defun etaf-agenda-shell--set-pane-width (model ref-key meta-key px char-px lo hi &optional persist)
  "Update MODEL's REF-KEY width from PX clamped to [LO, HI]; save when PERSIST."
  (let ((cols (max lo (min hi (round (/ (float px) char-px))))))
    (etaf-set-value (plist-get model ref-key) cols)
    (when persist
      (etaf-agenda--store-meta-set (plist-get model :store)
                                   meta-key (number-to-string cols)))))

(defun etaf-agenda-shell--focus-main-row (model)
  "Move focus to MODEL's currently selected row inside the main pane."
  (when-let* ((sid (etaf-value (plist-get model :selected)))
              (rt (etaf-runtime-for-buffer (current-buffer))))
    (let ((ref (intern (concat "agenda-row-" sid))))
      (when (etaf-host-ref-position rt ref)
        (etaf-focus rt ref)))))

(etaf-define-component etaf-agenda-shell (&key model keys help actions)
  "Render the calm single-canvas Agenda application."
  :setup (etaf-agenda-shell--setup-watchers model)
  :render
  (let* ((splan (etaf-agenda-shell-plan model))
         (layout (plist-get splan :layout))
         (char-px (max 1 (etaf-agenda-char-pixel-width (etaf-current-runtime))))
         (width-px (max (* 35 char-px)
                        (or (plist-get splan :width-px)
                            (* (plist-get splan :width) char-px))))
         (rows (max 12 (plist-get splan :height)))
         (show-sb (plist-get layout :show-sidebar))
         (show-main (plist-get layout :show-main))
         (show-rail (plist-get layout :show-rail))
         (sb-px (* (plist-get layout :sidebar-cols) char-px))
         (rl-px (* (plist-get layout :rail-cols) char-px))
         (view (plist-get splan :view))
         (inspector-open (plist-get splan :inspector-open))
         (pad-ch (if (eq view 'calendar)
                     (plist-get layout :cal-pad)
                   (plist-get layout :center-pad))))
    (etaf-view
     (flex :flex-direction 'column
           :width (list 'px width-px) :height (list 'lh rows)
           :box-sizing 'border-box :overflow 'hidden
           :color (etaf-agenda-color :ink)
           :keys (if (functionp keys) (funcall keys) keys)
           :help (if (functionp help) (funcall help) help)
           :on-dismiss (plist-get actions :on-dismiss)
       (etaf-agenda-topbar
        :model model :layout layout
        :on-switch-view (plist-get actions :on-switch-view)
        :on-switch-scope (plist-get actions :on-switch-scope)
        :on-search-change (plist-get actions :on-search-change)
        :on-search-submit (plist-get actions :on-search-submit)
        :on-search-clear (plist-get actions :on-search-clear)
        :on-new (plist-get actions :on-new)
        :on-help (plist-get actions :on-help))
       (flex :flex-direction 'row :align-items 'stretch
             :width 'stretch :flex-grow 1 :flex-basis '(px 0)
             :min-height '(lh 0) :overflow 'hidden
         (column :if show-sb :width (list 'px sb-px) :height 'stretch
                 :flex-shrink 0 :overflow 'hidden
                 :background-color (etaf-agenda-color :sidebar)
           (etaf-agenda-sidebar
            :model model :layout layout
            :on-select-area (plist-get actions :on-select-area)
            :on-select-project (plist-get actions :on-select-project)
            :on-add-area (plist-get actions :on-add-area)
            :on-add-project (plist-get actions :on-add-project)
            :on-view-trash (plist-get actions :on-view-trash)))
         (etaf-ui-pane-resizer
          :if show-sb :ref 'agenda-sidebar-resizer :side 'right :size sb-px
          :min (* 18 char-px) :max (* 34 char-px)
          :on-change (lambda (px)
                       (etaf-agenda-shell--set-pane-width
                        model :sidebar-width "sidebar-width" px char-px 18 34))
          :on-end (lambda (px)
                    (etaf-agenda-shell--set-pane-width
                     model :sidebar-width "sidebar-width" px char-px 18 34 t)))
         (column :if show-main
                 :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
                 :height 'stretch :min-height '(lh 0) :overflow 'scroll
                 :padding (list '(lh 1) (list 'ch pad-ch) '(lh 1) (list 'ch pad-ch))
                 :pane (list :id 'main
                             :label (etaf-agenda-tr "Main Workspace")
                             :on-enter (lambda () (etaf-agenda-shell--focus-main-row model)))
                 :on-direction (plist-get actions :on-direction)
                 :ref 'etaf-agenda-main
           (expr (etaf-agenda-shell--active-page view model actions)))
         (etaf-ui-pane-resizer
          :if (and show-rail show-main)
          :ref 'agenda-rail-resizer :side 'left :size rl-px
          :min (* 24 char-px) :max (* 42 char-px)
          :on-change (lambda (px)
                       (etaf-agenda-shell--set-pane-width
                        model :rail-width "rail-width" px char-px 24 42))
          :on-end (lambda (px)
                    (etaf-agenda-shell--set-pane-width
                     model :rail-width "rail-width" px char-px 24 42 t)))
         (column :if show-rail
                 :width (list 'px (if show-main rl-px width-px))
                 :min-width '(ch 0)
                 :flex-grow (if show-main 0 1)
                 :flex-shrink (if show-main 0 1)
                 :height 'stretch :min-height '(lh 0) :overflow 'scroll
                 :background-color (etaf-agenda-color :sidebar)
                 :tab-index 0
                 :pane (list :id 'rail :label (etaf-agenda-tr "Details & Schedule"))
                 :ref 'etaf-agenda-rail
           (expr (etaf-agenda-shell--rail-content inspector-open model layout actions))))
       (etaf-agenda-footer :model model :layout layout :ui-store (plist-get model :ui-store))))))

(defun etaf-agenda-view (model keys help actions)
  "Return the single-canvas root View of MODEL."
  (etaf-view (etaf-agenda-shell :model model :keys keys :help help :actions actions)))

(provide 'etaf-agenda-views)
;;; etaf-agenda-views.el ends here
