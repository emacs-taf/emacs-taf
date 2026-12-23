;;; etaf-agenda-views-chrome.el --- Topbar, sidebar, calendar rail and footer of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Persistent shell chrome components for `etaf-agenda': borderless tonal
;; topbar with search pill and view tabs, tinted left navigation sidebar,
;; Calendar selected-day right rail and single-line bottom status/hint bar.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-date)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)
(require 'etaf-agenda-views-atoms)

;;; ---------------------------------------------------------------------------
;;; Topbar
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-search-box
    (&key value placeholder on-change on-submit on-clear)
  "Render a soft borderless surface search pill."
  :bindings ((runtime (etaf-current-runtime)))
  :render
  (let ((text (or value "")))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :role 'search :tab-index -1 :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1))
           :background-color (etaf-agenda-color :surface)
           :pointer 'text
           :on-press (lambda ()
                       (when runtime
                         (condition-case nil
                             (etaf-text-input-begin runtime 'etaf-agenda-search)
                           (etaf-event-error nil))))
       (box :flex-shrink 0 :color (etaf-agenda-color :dim)
         (etaf-ui-icon :name 'search :set 'svg :size 0.76 :min-width 1
                       :color (etaf-agenda-color :dim)))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :height '(lh 1)
         (etaf-text-input :value text
                          :on-change on-change
                          :label (or placeholder (etaf-agenda-tr "Search"))
                          :hide-label t
                          :placeholder (or placeholder (etaf-agenda-tr "Search..."))
                          :variant 'plain
                          :width 'stretch
                          :on-submit on-submit
                          :ref 'etaf-agenda-search))
       (box :if (not (string-empty-p text))
            :flex-shrink 0 :color (etaf-agenda-color :muted) :pointer 'hand
         (etaf-ui-icon :name 'close :min-width 1 :color (etaf-agenda-color :muted)
                       :help-echo (etaf-agenda-tr "Clear search")
                       :on-press (lambda ()
                                   (when (and runtime (etaf-text-input-active-p runtime))
                                     (etaf-text-input-end 'blur))
                                   (when on-clear (funcall on-clear)))))
       (box :if (string-empty-p text)
            :flex-shrink 0 :color (etaf-agenda-color :dim)
         (text "/"))))))

(etaf-define-component etaf-agenda-tab (&key title view current on-switch)
  "Render a borderless tonal topbar view tab with invariant geometry."
  :view
  (box :flex-shrink 0 :height '(lh 1)
       :padding '((lh 0) (ch 1))
       :background-color (when current (etaf-agenda-color :accent-soft))
       :font-weight (if current 'bold 'normal)
       :color (if current (etaf-agenda-color :accent) (etaf-agenda-color :muted))
       :hover-style (unless current
                      (list :background-color (etaf-agenda-color :hover)
                            :color (etaf-agenda-color :ink)))
       :role 'tab :aria-selected (and current t) :tab-index 0
       :pointer (unless current 'hand)
       :on-press (lambda () (when (and on-switch (not current))
                              (funcall on-switch view)))
    (text title)))

(defun etaf-agenda-topbar--wide
    (tier view view-tabs area-label search-val
          on-switch-view on-switch-scope on-search-change
          on-search-submit on-search-clear on-new on-help)
  "Render the single-row wide/medium topbar."
  (let ((search-w (if (eq tier 'wide) '(ch 24) '(ch 18))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 2))
       (expr
        (if (eq tier 'wide)
            (etaf-view
             (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                   :gap '((lh 0) (ch 1))
               (box :color (etaf-agenda-color :accent) :font-weight 'bold (text "◈"))
               (box :color (etaf-agenda-color :ink) :font-weight 'bold (text "Agenda"))))
          (etaf-view
           (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                 :gap '((lh 0) (ch 1)) :role 'button :tab-index 0 :pointer 'hand
                 :help-echo (etaf-agenda-tr "Switch area or project scope (f)")
                 :on-press on-switch-scope
             (box :color (etaf-agenda-color :accent) (text "☰"))
             (box :color (etaf-agenda-color :ink) :font-weight 'bold
                  :hover-style (etaf-agenda-views--hover-text :accent)
               (text (expr area-label)))
             (box :color (etaf-agenda-color :muted) (text "▾"))))))
       (flex :flex-direction 'row :align-items 'center :flex-shrink 0 :gap '((lh 0) (ch 1))
         (expr
          (mapcar (lambda (spec)
                    (etaf-view
                     (etaf-agenda-tab :key (car spec) :title (cadr spec) :view (car spec)
                                      :current (eq (car spec) view)
                                      :on-switch on-switch-view)))
                  view-tabs)))
       (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
       (box :width search-w :flex-shrink 0
         (etaf-agenda-search-box
          :value search-val
          :placeholder (etaf-agenda-tr
                        (if (eq tier 'wide) "Search tasks, #tags..." "Search..."))
          :on-change on-search-change :on-submit on-search-submit
          :on-clear on-search-clear))
       (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
            :background-color (etaf-agenda-color :accent-soft)
            :color (etaf-agenda-color :accent) :font-weight 'bold
            :role 'button :tab-index 0 :pointer 'hand
            :help-echo (etaf-agenda-tr "New item in place (a)")
            :on-press on-new
         (text (expr (etaf-agenda-tr "+ New"))))
       (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
            :color (etaf-agenda-color :muted) :font-weight 'bold
            :hover-style (etaf-agenda-views--hover-text :ink)
            :role 'button :tab-index 0 :pointer 'hand
            :help-echo (etaf-agenda-tr "Keyboard shortcuts (?)")
            :on-press on-help
         (text "?"))))))

(defun etaf-agenda-topbar--narrow
    (short-p view view-tabs area-label search-val
             on-switch-view on-switch-scope on-search-change
             on-search-submit on-search-clear on-new on-help)
  "Render the compact 2-row narrow topbar."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 0)
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
       (flex :flex-direction 'row :align-items 'center :flex-shrink 0
             :role 'button :tab-index 0 :pointer 'hand :on-press on-switch-scope
         (box :color (etaf-agenda-color :ink) :font-weight 'bold
              :hover-style (etaf-agenda-views--hover-text :accent)
           (text (expr (format "☰ %s ▾" (etaf-agenda-clip-text area-label 8))))))
       (box :flex-grow 1 :flex-basis '(px 0) "")
       (flex :flex-direction 'row :align-items 'center :flex-shrink 0
         (expr
          (mapcar (lambda (spec)
                    (etaf-view
                     (etaf-agenda-tab :key (car spec) :title (cadr spec) :view (car spec)
                                      :current (eq (car spec) view)
                                      :on-switch on-switch-view)))
                  view-tabs))))
     (box :if (not short-p) :height '(lh 1))
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 10)
         (etaf-agenda-search-box :value search-val
                                 :placeholder (etaf-agenda-tr "Search tasks or #tags...")
                                 :on-change on-search-change :on-submit on-search-submit
                                 :on-clear on-search-clear))
       (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
            :background-color (etaf-agenda-color :accent-soft)
            :color (etaf-agenda-color :accent) :font-weight 'bold
            :role 'button :tab-index 0 :pointer 'hand :on-press on-new
         (text (expr (etaf-agenda-tr "+ New"))))
       (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
            :color (etaf-agenda-color :muted)
            :hover-style (etaf-agenda-views--hover-text :ink)
            :role 'button :tab-index 0 :pointer 'hand :on-press on-help
         (text "?"))))))

(etaf-define-component etaf-agenda-topbar
    (&key model layout on-switch-view on-switch-scope on-search-change on-search-submit
          on-search-clear on-new on-help)
  "Render the sleek borderless topbar with left tabs and right compact actions."
  :render
  (let* ((tier (plist-get layout :tier))
         (short-p (plist-get layout :short))
         (view (etaf-value (plist-get model :view)))
         (view-tabs (etaf-agenda-view-tabs))
         (area (etaf-value (plist-get model :area)))
         (area-label (pcase area
                       ('all (etaf-agenda-tr "All Areas"))
                       ('inbox (etaf-agenda-tr "Inbox"))
                       (_ (or (etaf-agenda--container-name (etaf-agenda--read model) area)
                              (etaf-agenda-tr "All Areas")))))
         (search-val (etaf-value (plist-get model :search-input))))
    (etaf-view
     (column :width 'stretch :flex-shrink 0 :item-gap '(lh 0)
             :border-bottom (etaf-agenda-views--border :line-soft)
       (expr
        (if (eq tier 'narrow)
            (etaf-agenda-topbar--narrow
             short-p view view-tabs area-label search-val
             on-switch-view on-switch-scope on-search-change
             on-search-submit on-search-clear on-new on-help)
          (etaf-agenda-topbar--wide
           tier view view-tabs area-label search-val
           on-switch-view on-switch-scope on-search-change
           on-search-submit on-search-clear on-new on-help)))))))

;;; ---------------------------------------------------------------------------
;;; Left Sidebar
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-nav-item
    (&key ref icon icon-color title count-text active max-cols help on-press)
  "Render one left-sidebar navigation item with `▎' flush at Col 0."
  :render
  (let ((nav-ref (or ref (intern (format "agenda-nav-%s" title)))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 1) (lh 0) (ch 0))
           :background-color (when active (etaf-agenda-color :select))
           :role 'button :tab-index 0 :pointer (unless active 'hand)
           :help-echo help :ref nav-ref
           :on-press (unless active on-press)
       (box :width '(ch 1) :flex-shrink 0 :color (etaf-agenda-color :accent)
         (text (expr (if active "▎" ""))))
       (box :width '(ch 2) :flex-shrink 0
            :color (or icon-color (if active (etaf-agenda-color :accent)
                                    (etaf-agenda-color :muted)))
         (text (expr (or icon ""))))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :wrap-mode 'none :overflow 'hidden
            :font-weight (if active 'bold 'normal)
            :color (if active (etaf-agenda-color :ink) (etaf-agenda-color :muted))
            :hover-style (unless active (etaf-agenda-views--hover-text :accent))
         (text (expr (etaf-agenda-clip-text
                      title
                      (max 6 (- (or max-cols 24) 11
                                (string-width (or count-text ""))))))))
       (box :flex-shrink 0 :padding '((lh 0) (ch 0) (lh 0) (ch 1))
            :color (if active (etaf-agenda-color :ink) (etaf-agenda-color :dim))
         (text (expr count-text)))))))

(defun etaf-agenda-sidebar--areas (areas cur-area cur-proj view sb-cols on-add-area on-select-area)
  "Render the Areas section of the left sidebar."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 0)
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           :padding '((lh 0) (ch 1))
       (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :dim)
         (text (expr (etaf-agenda-tr "Areas"))))
       (box :flex-grow 1 :flex-basis '(px 0) "")
       (box :flex-shrink 0 :padding '((lh 0) (ch 0) (lh 0) (ch 3))
            :color (etaf-agenda-color :muted) :font-weight 'bold
            :role 'button :tab-index 0 :pointer 'hand
            :help-echo (etaf-agenda-tr "New area (A); press e to rename, d to delete")
            :hover-style (etaf-agenda-views--hover-text :accent)
            :on-press on-add-area
         (text "+")))
     (expr
      (cl-mapcar
       (lambda (a idx)
         (let ((aid (plist-get a :id)))
           (etaf-view
            (etaf-agenda-nav-item
             :key aid :ref (intern (concat "agenda-nav-area-" aid))
             :icon "●" :icon-color (etaf-agenda-area-color idx)
             :title (plist-get a :title)
             :count-text (number-to-string (plist-get a :count))
             :active (and (not cur-proj) (not (eq view 'trash)) (equal cur-area aid))
             :max-cols sb-cols
             :help (etaf-agenda-tr "Click to filter area; press e to rename, d to delete")
             :on-press (lambda () (when on-select-area (funcall on-select-area aid)))))))
       areas
       (number-sequence 0 (1- (length areas))))))))

(defun etaf-agenda-sidebar--projects (projects cur-proj sb-cols on-add-project on-select-project)
  "Render the Projects section of the left sidebar."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 0)
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
           :padding '((lh 0) (ch 1))
       (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :dim)
         (text (expr (etaf-agenda-tr "Projects"))))
       (box :flex-grow 1 :flex-basis '(px 0) "")
       (box :flex-shrink 0 :padding '((lh 0) (ch 0) (lh 0) (ch 3))
            :color (etaf-agenda-color :muted) :font-weight 'bold
            :role 'button :tab-index 0 :pointer 'hand
            :help-echo (etaf-agenda-tr "New project (P); press e to edit, d to delete")
            :hover-style (etaf-agenda-views--hover-text :accent)
            :on-press on-add-project
         (text "+")))
     (expr
      (if (null projects)
          (list (etaf-view
                 (box :padding '((lh 0) (ch 1)) :height '(lh 1) :color (etaf-agenda-color :dim)
                   (text (expr (etaf-agenda-tr "No projects yet"))))))
        (cl-mapcar
         (lambda (pr idx)
           (let ((pid (plist-get pr :id)))
             (etaf-view
              (etaf-agenda-nav-item
               :key pid :ref (intern (concat "agenda-nav-proj-" pid))
               :icon "◆" :icon-color (etaf-agenda-area-color (1+ idx))
               :title (plist-get pr :title)
               :count-text (format "%d/%d" (plist-get pr :done) (plist-get pr :total))
               :active (equal cur-proj pid)
               :max-cols sb-cols
               :help (etaf-agenda-tr "Click to open project; press e to edit, d to delete")
               :on-press (lambda () (when on-select-project (funcall on-select-project pid)))))))
         projects
         (number-sequence 0 (1- (length projects)))))))))

(etaf-define-component etaf-agenda-sidebar
    (&key model layout on-select-area on-select-project on-add-area on-add-project
          on-view-trash)
  "Render the quiet tinted left sidebar without horizontal line clutter."
  :render
  (let* ((sb (etaf-agenda-sidebar-rows (etaf-agenda--read model)))
         (sb-cols (plist-get layout :sidebar-cols))
         (view (etaf-value (plist-get model :view)))
         (cur-area (etaf-value (plist-get model :area)))
         (cur-proj (and (eq view 'project)
                        (or (etaf-value (plist-get model :project))
                            (plist-get (car (plist-get sb :projects)) :id))))
         (trash-count (or (plist-get sb :trash-count) 0)))
    (etaf-view
     (column :width 'stretch
             :height (list 'lh (max 10 (or (plist-get layout :body-rows) 24)))
             :box-sizing 'border-box :overflow 'scroll :item-gap '(lh 0)
             :background-color (etaf-agenda-color :sidebar)
             :padding '((lh 1) (ch 1) (lh 1) (ch 1))
             :pane (list :id 'sidebar :label (etaf-agenda-tr "Sidebar"))
             :focus-group 'vertical
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :flex-shrink 0
             :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1))
         (box :font-weight 'bold :color (etaf-agenda-color :dim)
           (text (expr (etaf-agenda-tr "Overview")))))
       (box :height '(lh 1))
       (column :width 'stretch :item-gap '(lh 0)
         (etaf-agenda-nav-item
          :ref 'agenda-nav-all :icon "▣" :title (etaf-agenda-tr "All")
          :count-text (number-to-string (plist-get sb :total))
          :active (and (not cur-proj) (not (eq view 'trash)) (eq cur-area 'all))
          :max-cols sb-cols
          :on-press (lambda () (when on-select-area (funcall on-select-area 'all))))
         (etaf-agenda-nav-item
          :ref 'agenda-nav-inbox :icon "▤" :title (etaf-agenda-tr "Inbox")
          :count-text (number-to-string (plist-get sb :inbox))
          :active (and (not cur-proj) (not (eq view 'trash)) (eq cur-area 'inbox))
          :max-cols sb-cols
          :on-press (lambda () (when on-select-area (funcall on-select-area 'inbox)))))
       (box :height '(lh 1))
       (expr (etaf-agenda-sidebar--areas
              (plist-get sb :areas) cur-area cur-proj view sb-cols
              on-add-area on-select-area))
       (box :height '(lh 1))
       (expr (etaf-agenda-sidebar--projects
              (plist-get sb :projects) cur-proj sb-cols
              on-add-project on-select-project))
       (box :flex-grow 1 :flex-basis '(lh 1) "")
       (etaf-agenda-nav-item
        :ref 'agenda-nav-trash :icon "⌫"
        :icon-color (if (eq view 'trash) (etaf-agenda-color :accent) (etaf-agenda-color :dim))
        :title (etaf-agenda-tr "Trash")
        :count-text (number-to-string trash-count)
        :active (eq view 'trash) :max-cols sb-cols
        :help (etaf-agenda-tr "View dropped or deleted items; press R to restore")
        :on-press on-view-trash)))))

;;; ---------------------------------------------------------------------------
;;; Right Pane Mode 1: Calendar Selected-Day Schedule
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-cal-rail-row
    (&key model row is-event budget on-select on-toggle on-open
          on-edit-submit on-edit-cancel)
  "Render one keyed Calendar right-rail row with selection and inline edit."
  :bindings ((m-prop (etaf-prop :model))
             (r-prop (etaf-prop :row))
             (selected-c
              (etaf-computed
               (lambda ()
                 (let ((m (etaf-value m-prop))
                       (r (etaf-value r-prop)))
                   (and m r (equal (etaf-value (plist-get m :selected))
                                   (plist-get r :id)))))
               :test #'eq :name 'etaf-agenda-cal-row-sel))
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
               :test #'eq :name 'etaf-agenda-cal-row-edit)))
  :render
  (let* ((rid (plist-get row :id))
         (sel (etaf-value selected-c))
         (editing (etaf-value editing-c))
         (done (plist-get row :done))
         (prio (plist-get row :priority)))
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
       (expr
        (if is-event
            (etaf-view
             (box :width '(ch 7) :flex-shrink 0 :color (etaf-agenda-color :info)
               (text (expr (or (and (plist-get row :time-label)
                                    (substring (plist-get row :time-label) 0 5))
                               (etaf-agenda-tr "All day"))))))
          (etaf-view
           (flex :flex-direction 'row :align-items 'center :flex-shrink 0
             (box :width '(ch 2) :flex-shrink 0 :tab-index -1 :pointer 'hand
                  :help-echo (etaf-agenda-tr (if done "Undo done (x)" "Mark done (x)"))
                  :on-press (lambda () (when on-toggle (funcall on-toggle rid)))
               (etaf-check-mark :state (if done 'done 'empty)
                                :color (cond (done (etaf-agenda-color :ok))
                                             ((eql prio 1) (etaf-agenda-color :danger))
                                             (t (etaf-agenda-color :muted)))))
             (box :width '(ch 1) :flex-shrink 0 "")))))
       (expr
        (if editing
            (etaf-view
             (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 6) :height '(lh 1)
               (etaf-text-input :bind (plist-get model :edit-draft)
                                :label (etaf-agenda-tr "Edit title")
                                :hide-label t :variant 'plain :width 'stretch
                                :ref 'etaf-agenda-edit
                                :on-submit on-edit-submit
                                :on-cancel on-edit-cancel
                                :on-blur on-edit-cancel)))
          (etaf-view
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                :color (if done (etaf-agenda-color :dim) (etaf-agenda-color :ink))
                :hover-style (unless sel (etaf-agenda-views--hover-text :accent))
             (text (expr (etaf-agenda-clip-text (plist-get row :title)
                                                (if is-event (max 8 (- budget 1)) (+ budget 1)))))))))))))

(defun etaf-agenda-rail--section
    (model rows is-event budget empty-msg more-fmt
           on-select on-toggle on-open on-edit-submit on-edit-cancel)
  "Render the capped row list or empty placeholder for one Calendar rail block."
  (if (null rows)
      (list (etaf-view (box :padding '((lh 0) (ch 1))
                            :height '(lh 1) :color (etaf-agenda-color :dim)
                         (text (expr empty-msg)))))
    (let* ((cap (max 8 (or etaf-agenda-section-limit 16)))
           (shown (seq-take rows cap))
           (hidden (- (length rows) (length shown))))
      (append
       (mapcar
        (lambda (row)
          (etaf-view
           (etaf-agenda-cal-rail-row
            :key (plist-get row :id)
            :model model :row row :is-event is-event :budget budget
            :on-select on-select :on-toggle on-toggle :on-open on-open
            :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
        shown)
       (when (> hidden 0)
         (list (etaf-view (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                               :color (etaf-agenda-color :dim)
                            (text (expr (etaf-agenda-tr more-fmt hidden)))))))))))

(etaf-define-component etaf-agenda-rail-calendar
    (&key model on-select on-toggle on-open on-new on-edit-submit on-edit-cancel)
  "Render Calendar's clean borderless selected-day schedule pane."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (drows (plist-get plan :day-rows))
         (events (plist-get drows :events))
         (tasks (plist-get drows :tasks))
         (rl-cols (plist-get (plist-get plan :layout) :rail-cols))
         (budget (max 10 (- rl-cols 11))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0) :padding '((lh 1) (ch 2) (lh 1) (ch 2))
       (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
             :gap '((lh 0) (ch 1))
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (format "%s %s" (plist-get plan :day-label)
                               (plist-get plan :weekday-label)))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :color (etaf-agenda-color :accent) :font-weight 'bold
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover-text :ink) :on-press on-new
           (text (expr (etaf-agenda-tr "+ Add")))))
       (box :height '(lh 1))
       (box :height '(lh 1) :padding '((lh 0) (ch 1) (lh 0) (ch 0))
            :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "Events · %d" (length events)))))
       (box :height '(lh 1))
       (expr (etaf-agenda-rail--section
              model events t budget
              (etaf-agenda-tr "No scheduled events") "+ %d more events"
              on-select on-toggle on-open on-edit-submit on-edit-cancel))
       (box :height '(lh 1))
       (box :height '(lh 1) :padding '((lh 0) (ch 1) (lh 0) (ch 0))
            :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "Tasks · %d" (length tasks)))))
       (box :height '(lh 1))
       (expr (etaf-agenda-rail--section
              model tasks nil budget
              (etaf-agenda-tr "No tasks") "+ %d more tasks"
              on-select on-toggle on-open on-edit-submit on-edit-cancel))))))

;;; ---------------------------------------------------------------------------
;;; Bottom Status & Quiet Key Hint Bar
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-hint (&key caps label)
  "Render one quiet KEY + LABEL pair in the bottom bar."
  :view
  (flex :flex-direction 'row :flex-shrink 0 :height '(lh 1) :align-items 'center
        :gap '((lh 0) (ch 1))
    (box :height '(lh 1) :font-weight 'bold :color (etaf-agenda-color :muted)
      (text caps))
    (box :height '(lh 1) :color (etaf-agenda-color :dim)
      (text label))))

(defun etaf-agenda-footer--status-left (plan msg insp-entry)
  "Format the left-hand status string for the bottom bar."
  (let ((view (plist-get plan :view))
        (counts (plist-get plan :counts)))
    (cond
     (msg msg)
     ((not (string-empty-p (or (plist-get plan :query) "")))
      (etaf-agenda-tr "Search \"%s\"" (plist-get plan :query)))
     (insp-entry
      (etaf-agenda-tr "Details: %s"
                      (etaf-agenda-clip-text (plist-get insp-entry :title) 28)))
     ((eq view 'today)
      (etaf-agenda-tr "%s · Today %d/%d done%s"
                      (plist-get plan :area-label)
                      (plist-get counts :done)
                      (+ (plist-get counts :open) (plist-get counts :done))
                      (if (> (plist-get counts :overdue) 0)
                          (etaf-agenda-tr " · %d overdue" (plist-get counts :overdue))
                        "")))
     ((eq view 'calendar)
      (etaf-agenda-tr "%s %s · %d events · %d tasks"
                      (plist-get plan :day-label) (plist-get plan :weekday-label)
                      (plist-get counts :events)
                      (+ (plist-get counts :open) (plist-get counts :done))))
     ((eq view 'list)
      (let* ((groups (plist-get plan :list-groups))
             (total (apply #'+ (mapcar (lambda (g) (plist-get g :count)) groups)))
             (glbl (etaf-agenda-tr
                    (pcase (plist-get plan :grouping)
                      ('area "by area") ('project "by project")
                      ('status "by status") (_ "by time")))))
        (etaf-agenda-tr "%s · List (%s) · %d items"
                        (plist-get plan :area-label) glbl total)))
     ((eq view 'project)
      (let ((pr (plist-get plan :project-plan)))
        (if (plist-get pr :id)
            (etaf-agenda-tr "Project: %s · %d/%d (%d%%)"
                            (etaf-agenda-clip-text (plist-get pr :name) 16)
                            (plist-get pr :done) (plist-get pr :total)
                            (plist-get pr :progress))
          (etaf-agenda-tr "No projects yet"))))
     ((eq view 'habits)
      (let ((hs (plist-get plan :habit-stats)))
        (etaf-agenda-tr "%d habits · Week %d/%d (%d%%)"
                        (plist-get hs :total) (plist-get hs :done)
                        (plist-get hs :due) (plist-get hs :rate))))
     ((eq view 'review)
      (etaf-agenda-tr "%s Review · %d%% rate"
                      (plist-get plan :month-label)
                      (plist-get (plist-get plan :review) :completion-rate)))
     ((eq view 'trash)
      (etaf-agenda-tr "Trash · %d items" (length (plist-get plan :trash-rows))))
     (t (plist-get plan :area-label)))))

(defun etaf-agenda-footer--hints (plan insp-entry cols)
  "Return localized `(CAPS . LABEL)' key hints for the current context."
  (let ((view (plist-get plan :view)))
    (mapcar
     (lambda (pair) (cons (car pair) (etaf-agenda-tr (cdr pair))))
     (cond
      ((plist-get plan :drafting)
       '(("RET" . "create") ("C-RET" . "next") ("↓/Tab" . "pick") ("Esc" . "cancel")))
      ((and insp-entry (plist-get insp-entry :habit-p))
       '(("e" . "Rename") ("x" . "check") ("d" . "Delete") ("Esc" . "close")))
      (insp-entry
       '(("e" . "title") ("s" . "status") ("x" . "done") ("Esc" . "close")))
      ((eq view 'trash) '(("R" . "restore") ("d" . "purge") ("M-1" . "today")))
      ((eq view 'calendar)
       (let ((cmode (plist-get plan :calendar-mode)))
         (list (cons "[/]" (pcase cmode ('year "year") ('week "week") (_ "month")))
               '("W" . "Y/M/W") '("a" . "new"))))
      ((eq view 'habits) '(("x" . "check") (";" . "jump") ("RET" . "open") ("a" . "habit")))
      ((eq view 'list) '((";" . "jump") ("RET" . "open") ("x" . "done") ("a" . "new") ("g" . "group")))
      ((eq view 'project) '((";" . "jump") ("a" . "task") ("A" . "stage") ("RET" . "open")))
      ((eq view 'review) '(("[/]" . "month") ("T" . "this mo") (";" . "jump") ("M-1~6" . "views")))
      ((>= cols 120)
       '(("x" . "done") ("a" . "new") (";" . "jump") ("RET" . "open") (":" . "commands") ("?" . "help")))
      (t '(("x" . "done") ("a" . "new") (";" . "jump") ("?" . "help")))))))

(etaf-define-component etaf-agenda-footer (&key model layout ui-store)
  "Render the single-line quiet bottom status and contextual key hint bar."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (cols (plist-get layout :columns))
         (msg (if ui-store
                  (etaf-store-get ui-store :notice :message)
                (plist-get plan :message)))
         (insp-id (etaf-value (plist-get model :inspector)))
         (insp-entry (and insp-id (etaf-agenda--inspector-entry (etaf-agenda--read model) insp-id)))
         (status-left (etaf-agenda-footer--status-left plan msg insp-entry))
         (hints (etaf-agenda-footer--hints plan insp-entry cols)))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 2))
           :background-color (etaf-agenda-color :sidebar)
           :border-top (etaf-agenda-views--border :line-soft)
       (box :flex-shrink 1 :min-width '(ch 14)
            :height '(lh 1) :wrap-mode 'none :overflow 'hidden
            :color (if msg (etaf-agenda-color :accent) (etaf-agenda-color :muted))
         (text (expr status-left)))
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :overflow 'hidden
         (flex :flex-direction 'row :align-items 'center :justify-content 'flex-end
               :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2)) :overflow 'hidden
           (expr
            (mapcar (lambda (pair)
                      (etaf-view (etaf-agenda-hint :caps (car pair) :label (cdr pair))))
                    hints))))))))

(provide 'etaf-agenda-views-chrome)
;;; etaf-agenda-views-chrome.el ends here
