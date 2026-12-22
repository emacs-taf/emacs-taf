;;; etaf-agenda-views.el --- Shell, topbar, sidebar, drawer and footer of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes the calm, borderless single-canvas ETAF shell:
;;   - Compact 1-line tonal topbar with soft tabs, compact search pill, `+ 新建'
;;     capsule and quiet `?' trigger.
;;   - Quiet tinted left navigation sidebar (`w' inline on row 1, whitespace
;;     grouping without horizontal rules, bottom-pinned `回收站').
;;   - Spacious center reading stage (`t' inline on each page's title row).
;;   - On-demand right pane (`r' inline on row 1): opens only for `RET' Detail
;;     Drawer (4-kind Entry or Dedicated Habit) and Calendar's selected-day
;;     schedule.
;;   - Quiet bottom status & key hint bar above Emacs's native mode-line.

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
(require 'etaf-agenda-views-pages)

;;; ---------------------------------------------------------------------------
;;; Topbar (Appbar — borderless tonal controls, open breathing space)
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

(etaf-define-component etaf-agenda-topbar
    (&key model layout on-switch-view on-switch-scope on-search-change on-search-submit
          on-search-clear on-new on-help)
  "Render the sleek borderless topbar with left tabs and right compact actions."
  :render
  (let* ((tier (plist-get layout :tier))
         (short-p (plist-get layout :short))
         (narrow (eq tier 'narrow))
         (view (etaf-value (plist-get model :view)))
         (view-tabs (etaf-agenda-view-tabs))
         (area (etaf-value (plist-get model :area)))
         (area-label (pcase area
                       ('all (etaf-agenda-tr "All Areas"))
                       ('inbox (etaf-agenda-tr "Inbox"))
                       (_ (or (etaf-agenda--container-name (etaf-agenda--read model) area)
                              (etaf-agenda-tr "All Areas")))))
         (search-val (etaf-value (plist-get model :search-input)))
         (search-w (if (eq tier 'wide) '(ch 24) '(ch 18))))
    (etaf-view
     (column :width 'stretch :flex-shrink 0 :item-gap '(lh 0)
             :border-bottom (etaf-agenda-views--border :line-soft)
       (expr
        (if (not narrow)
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
               (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                     :gap '((lh 0) (ch 1))
                 (expr
                  (mapcar (lambda (spec)
                            (etaf-view
                             (etaf-agenda-tab :key (car spec)
                                              :title (cadr spec) :view (car spec)
                                              :current (eq (car spec) view)
                                              :on-switch on-switch-view)))
                          view-tabs)))
               (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
               (box :width search-w :flex-shrink 0
                 (etaf-agenda-search-box
                  :value search-val
                  :placeholder (etaf-agenda-tr
                                (if (eq tier 'wide) "Search tasks, #tags..." "Search..."))
                  :on-change on-search-change
                  :on-submit on-search-submit
                  :on-clear on-search-clear))
               (box :flex-shrink 0 :height '(lh 1)
                    :padding '((lh 0) (ch 1))
                    :background-color (etaf-agenda-color :accent-soft)
                    :color (etaf-agenda-color :accent) :font-weight 'bold
                    :role 'button :tab-index 0 :pointer 'hand
                    :help-echo (etaf-agenda-tr "New item in place (a)")
                    :on-press on-new
                 (text (expr (etaf-agenda-tr "+ New"))))
               (box :flex-shrink 0 :height '(lh 1)
                    :padding '((lh 0) (ch 1))
                    :color (etaf-agenda-color :muted) :font-weight 'bold
                    :hover-style (etaf-agenda-views--hover-text :ink)
                    :role 'button :tab-index 0 :pointer 'hand
                    :help-echo (etaf-agenda-tr "Keyboard shortcuts (?)")
                    :on-press on-help
                 (text "?"))))
          ;; Narrow 2-row compact topbar
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (flex :flex-direction 'row :align-items 'center
                   :width 'stretch :height '(lh 1)
                   :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1))
               (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                     :role 'button :tab-index 0 :pointer 'hand
                     :on-press on-switch-scope
                 (box :color (etaf-agenda-color :ink) :font-weight 'bold
                      :hover-style (etaf-agenda-views--hover-text :accent)
                   (text (expr (format "☰ %s ▾" (etaf-agenda-clip-text area-label 8))))))
               (box :flex-grow 1 :flex-basis '(px 0) "")
               (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                 (expr
                  (mapcar (lambda (spec)
                            (etaf-view
                             (etaf-agenda-tab :key (car spec)
                                              :title (cadr spec) :view (car spec)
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
                                         :on-change on-search-change
                                         :on-submit on-search-submit
                                         :on-clear on-search-clear))
               (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
                    :background-color (etaf-agenda-color :accent-soft)
                    :color (etaf-agenda-color :accent) :font-weight 'bold
                    :role 'button :tab-index 0 :pointer 'hand
                    :on-press on-new
                 (text (expr (etaf-agenda-tr "+ New"))))
               (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
                    :color (etaf-agenda-color :muted)
                    :hover-style (etaf-agenda-views--hover-text :ink)
                    :role 'button :tab-index 0 :pointer 'hand
                    :on-press on-help
                 (text "?")))))))))))

;;; ---------------------------------------------------------------------------
;;; Left Sidebar (quiet tinted surface, whitespace grouping, zero hrules)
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
           :help-echo help
           :ref nav-ref
           :number-item (list :label (or title ""))
           :on-press (unless active on-press)
       (box :width '(ch 1) :flex-shrink 0 :color (etaf-agenda-color :accent)
         (text (expr (if active "▎" ""))))
       (box :width '(ch 2) :flex-shrink 0
            :color (or icon-color (if active (etaf-agenda-color :accent)
                                    (etaf-agenda-color :muted)))
         (etaf-number-gutter :ref nav-ref :fallback icon :width 2))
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

(etaf-define-component etaf-agenda-sidebar
    (&key model layout on-select-area on-select-project on-add-area on-add-project
          on-view-trash)
  "Render the quiet tinted left sidebar without horizontal line clutter."
  :render
  (let* ((snapshot (etaf-agenda--read model))
         (sb (etaf-agenda-sidebar-rows snapshot))
         (sb-cols (plist-get layout :sidebar-cols))
         (view (etaf-value (plist-get model :view)))
         (cur-area (etaf-value (plist-get model :area)))
         (cur-proj (and (eq view 'project)
                        (or (etaf-value (plist-get model :project))
                            (plist-get (car (plist-get sb :projects)) :id))))
         (areas (plist-get sb :areas))
         (projects (plist-get sb :projects))
         (trash-count (or (plist-get sb :trash-count) 0)))
    (etaf-view
     (column :width 'stretch
             :height (list 'lh (max 10 (or (plist-get layout :body-rows) 24)))
             :box-sizing 'border-box
             :overflow 'scroll :item-gap '(lh 0)
             :background-color (etaf-agenda-color :sidebar)
             :padding '((lh 1) (ch 1) (lh 1) (ch 1))
             :pane (list :id 'sidebar :label (etaf-agenda-tr "Sidebar"))
             :focus-group 'vertical
       ;; Row 1: inline [w] badge aligned on exact same baseline as [t] and [r]
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :flex-shrink 0
             :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1))
         (etaf-region-badge :region-id 'sidebar :shortcut "w")
         (box :font-weight 'bold :color (etaf-agenda-color :dim)
           (text (expr (etaf-agenda-tr "Overview")))))
       (box :height '(lh 1))
       (column :width 'stretch :item-gap '(lh 0)
         (etaf-agenda-nav-item
          :ref 'agenda-nav-all
          :icon "▣" :title (etaf-agenda-tr "All")
          :count-text (number-to-string (plist-get sb :total))
          :active (and (not cur-proj) (not (eq view 'trash)) (eq cur-area 'all))
          :max-cols sb-cols
          :on-press (lambda () (when on-select-area (funcall on-select-area 'all))))
         (etaf-agenda-nav-item
          :ref 'agenda-nav-inbox
          :icon "▤" :title (etaf-agenda-tr "Inbox")
          :count-text (number-to-string (plist-get sb :inbox))
          :active (and (not cur-proj) (not (eq view 'trash)) (eq cur-area 'inbox))
          :max-cols sb-cols
          :on-press (lambda () (when on-select-area (funcall on-select-area 'inbox)))))
       (box :height '(lh 1))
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
          (mapcar
           (lambda (pair)
             (let* ((a (car pair))
                    (idx (cdr pair))
                    (aid (plist-get a :id)))
               (etaf-view
                (etaf-agenda-nav-item
                 :key aid
                 :ref (intern (concat "agenda-nav-area-" aid))
                 :icon "●" :icon-color (etaf-agenda-area-color idx)
                 :title (plist-get a :title)
                 :count-text (number-to-string (plist-get a :count))
                 :active (and (not cur-proj) (not (eq view 'trash))
                              (equal cur-area aid))
                 :max-cols sb-cols
                 :help (etaf-agenda-tr "Click to filter area; press e to rename, d to delete")
                 :on-press (lambda ()
                             (when on-select-area
                               (funcall on-select-area aid)))))))
           (cl-mapcar #'cons areas (number-sequence 0 (1- (length areas)))))))
       (box :height '(lh 1))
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
                   (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                        :color (etaf-agenda-color :dim)
                     (text (expr (etaf-agenda-tr "No projects yet"))))))
          (cl-mapcar
           (lambda (pr idx)
             (let ((pid (plist-get pr :id)))
               (etaf-view
                (etaf-agenda-nav-item
                 :key pid
                 :ref (intern (concat "agenda-nav-proj-" pid))
                 :icon "◆" :icon-color (etaf-agenda-area-color (1+ idx))
                 :title (plist-get pr :title)
                 :count-text (format "%d/%d" (plist-get pr :done) (plist-get pr :total))
                 :active (equal cur-proj pid)
                 :max-cols sb-cols
                 :help (etaf-agenda-tr "Click to open project; press e to edit, d to delete")
                 :on-press (lambda ()
                             (when on-select-project
                               (funcall on-select-project pid)))))))
           projects
           (number-sequence 0 (1- (length projects))))))
       (box :flex-grow 1 :flex-basis '(lh 1) "")
       (etaf-agenda-nav-item
        :ref 'agenda-nav-trash
        :icon "⌫"
        :icon-color (if (eq view 'trash) (etaf-agenda-color :accent) (etaf-agenda-color :dim))
        :title (etaf-agenda-tr "Trash")
        :count-text (number-to-string trash-count)
        :active (eq view 'trash)
        :max-cols sb-cols
        :help (etaf-agenda-tr "View dropped or deleted items; press R to restore")
        :on-press on-view-trash)))))

;;; ---------------------------------------------------------------------------
;;; Right Pane Mode 1: Calendar Selected-Day Schedule (borderless)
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
           :number-item (list :label (or (plist-get row :title) ""))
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
                :color (if done (etaf-agenda-color :dim) (etaf-agenda-color :ink))
                :hover-style (unless sel (etaf-agenda-views--hover-text :accent))
             (text (expr (etaf-agenda-clip-text (plist-get row :title)
                                                (if is-event (max 8 (- budget 1)) (+ budget 1)))))))))))))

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
         (etaf-region-badge :region-id 'rail :shortcut "r")
         (box :flex-shrink 0 :font-weight 'bold :color (etaf-agenda-color :ink)
           (text (expr (format "%s %s" (plist-get plan :day-label)
                               (plist-get plan :weekday-label)))))
         (box :flex-grow 1 :flex-basis '(px 0) "")
         (box :flex-shrink 0 :color (etaf-agenda-color :accent) :font-weight 'bold
              :role 'button :tab-index 0 :pointer 'hand
              :hover-style (etaf-agenda-views--hover-text :ink)
              :on-press on-new
           (text (expr (etaf-agenda-tr "+ Add")))))
       (box :height '(lh 1))
       (box :height '(lh 1) :padding '((lh 0) (ch 1) (lh 0) (ch 0))
            :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "Events · %d" (length events)))))
       (box :height '(lh 1))
       (expr
        (if (null events)
            (list (etaf-view (box :padding '((lh 0) (ch 1))
                                  :height '(lh 1) :color (etaf-agenda-color :dim)
                               (text (expr (etaf-agenda-tr "No scheduled events"))))))
          (let* ((cap (max 8 (or etaf-agenda-section-limit 16)))
                 (shown (seq-take events cap))
                 (hidden (- (length events) (length shown))))
            (append
             (mapcar
              (lambda (row)
                (etaf-view
                 (etaf-agenda-cal-rail-row
                  :key (plist-get row :id)
                  :model model :row row :is-event t :budget budget
                  :on-select on-select :on-toggle on-toggle :on-open on-open
                  :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
              shown)
             (when (> hidden 0)
               (list (etaf-view (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                                     :color (etaf-agenda-color :dim)
                                  (text (expr (etaf-agenda-tr "+ %d more events" hidden)))))))))))
       (box :height '(lh 1))
       (box :height '(lh 1) :padding '((lh 0) (ch 1) (lh 0) (ch 0))
            :font-weight 'bold :color (etaf-agenda-color :muted)
         (text (expr (etaf-agenda-tr "Tasks · %d" (length tasks)))))
       (box :height '(lh 1))
       (expr
        (if (null tasks)
            (list (etaf-view (box :padding '((lh 0) (ch 1))
                                  :height '(lh 1) :color (etaf-agenda-color :dim)
                               (text (expr (etaf-agenda-tr "No tasks"))))))
          (let* ((cap (max 8 (or etaf-agenda-section-limit 16)))
                 (shown (seq-take tasks cap))
                 (hidden (- (length tasks) (length shown))))
            (append
             (mapcar
              (lambda (row)
                (etaf-view
                 (etaf-agenda-cal-rail-row
                  :key (plist-get row :id)
                  :model model :row row :is-event nil :budget budget
                  :on-select on-select :on-toggle on-toggle :on-open on-open
                  :on-edit-submit on-edit-submit :on-edit-cancel on-edit-cancel)))
              shown)
             (when (> hidden 0)
               (list (etaf-view (box :padding '((lh 0) (ch 1)) :height '(lh 1)
                                     :color (etaf-agenda-color :dim)
                                  (text (expr (etaf-agenda-tr "+ %d more tasks" hidden)))))))))))))))

;;; ---------------------------------------------------------------------------
;;; Right Pane Mode 2: On-Demand Detail Drawer (borderless Linear-style sheet)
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
           :number-item (when on-press (list :label (or label "")))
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
         (e (etaf-agenda--inspector-entry snapshot inspector-id today))
         (id (plist-get e :id))
         (habit-p (plist-get e :habit-p))
         (hdetail (plist-get e :habit-detail))
         (htarget (or (plist-get e :habit-target) 7))
         (kind (plist-get e :kind))
         (status (plist-get e :status))
         (prio (plist-get e :priority))
         (done (equal status "done"))
         (body (or (plist-get e :body) ""))
         (title-editing (equal (etaf-value (plist-get model :editing)) id))
         (body-editing (etaf-value (plist-get model :inspector-body-editing)))
         (logs (etaf-value (plist-get model :inspector-logs)))
         (sched (plist-get e :scheduled))
         (dl (plist-get e :deadline))
         (time-str (etaf-agenda--time-range-label (plist-get e :at) (plist-get e :end-at)))
         (est (etaf-agenda--duration-label (plist-get e :estimate)))
         (rec (plist-get e :recurrence))
         (rl-cols (plist-get layout :rail-cols))
         (cjk-p (member (etaf-agenda-current-language) '("zh-CN" "ja")))
         (sel-lbl-w (if cjk-p 6 8))
         (val-budget (max 10 (- rl-cols (if cjk-p 11 15))))
         (proj-raw (cond
                    ((and (plist-get e :project-name) (plist-get e :stage-name))
                     (format "%s / %s" (plist-get e :project-name) (plist-get e :stage-name)))
                    ((plist-get e :project-name))
                    (t (etaf-agenda-tr "No project"))))
         (proj-label (etaf-agenda-clip-text proj-raw val-budget))
         (pushes (or (plist-get e :pushes) 0))
         (history-meta (if (> pushes 0)
                           (etaf-agenda-tr "Created %s · Moved %d" (plist-get e :created) pushes)
                         (etaf-agenda-tr "Created %s" (plist-get e :created))))
         (status-label (etaf-agenda-status-label status))
         (prio-label (pcase prio
                       (1 (etaf-agenda-tr "P1 Urgent"))
                       (2 (etaf-agenda-tr "P2 High"))
                       (3 (etaf-agenda-tr "P3 Normal"))
                       (_ (etaf-agenda-tr "None")))))
    (if habit-p
        ;; Dedicated Habit Detail Drawer (borderless tonal pads)
        (let* ((htoday-done (plist-get hdetail :today-done))
               (pct30 (or (plist-get hdetail :pct-30) 0))
               (cur-st (or (plist-get hdetail :current-streak) 0))
               (best-st (or (plist-get hdetail :best-streak) 0))
               (grid28 (plist-get hdetail :grid-28)))
          (etaf-view
           (column :width 'stretch :min-width '(ch 0) :item-gap '(lh 0)
                   :padding '((lh 1) (ch 2) (lh 1) (ch 2))
             (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
                   :gap '((lh 0) (ch 1))
               (etaf-region-badge :region-id 'rail :shortcut "r")
               (box :flex-shrink 0 :color (etaf-agenda-color :ink) :font-weight 'bold
                 (text (expr (etaf-agenda-tr "Habit Details"))))
               (box :flex-grow 1 :flex-basis '(px 0) "")
               (box :flex-shrink 0 :color (etaf-agenda-color :muted)
                    :role 'button :tab-index 0 :pointer 'hand
                    :hover-style (etaf-agenda-views--hover-text :ink)
                    :on-press on-close
                 (text (expr (etaf-agenda-tr "Esc close")))))
             (box :height '(lh 1))
             (expr
              (if title-editing
                  (etaf-view
                   (box :width 'stretch :padding '((lh 0) (ch 1))
                        :background-color (etaf-agenda-color :surface)
                        :border-bottom (etaf-agenda-views--border :accent)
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
                 (box :width 'stretch :padding '((lh 0) (ch 1))
                      :background-color (etaf-agenda-color :surface)
                      :font-weight 'bold :color (etaf-agenda-color :ink) :wrap-mode 'word
                      :role 'button :tab-index 0 :pointer 'hand
                      :ref 'agenda-insp-title
                      :help-echo (etaf-agenda-tr "Click or press e to rename habit")
                      :on-press (lambda () (when on-edit-title (funcall on-edit-title id)))
                   (text (expr (plist-get e :title)))))))
             (box :height '(lh 1))
             (flex :flex-direction 'row :align-items 'center
                   :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
               (box :width (list 'ch (if cjk-p 8 11)) :flex-shrink 0
                    :color (etaf-agenda-color :muted)
                 (text (expr (etaf-agenda-tr "Weekly Goal"))))
               (box :width '(ch 3) :flex-shrink 0 :text-align 'center
                    :background-color (etaf-agenda-color :surface)
                    :color (if (> htarget 1) (etaf-agenda-color :ink) (etaf-agenda-color :dim))
                    :font-weight 'bold :role 'button :tab-index (when (> htarget 1) 0)
                    :pointer (when (> htarget 1) 'hand)
                    :ref 'agenda-hab-dec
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
                    :pointer (when (< htarget 7) 'hand)
                    :ref 'agenda-hab-inc
                    :on-press (lambda ()
                                (when (and on-set-habit-target (< htarget 7))
                                  (funcall on-set-habit-target id (1+ htarget))))
                 (text "+")))
             (box :height '(lh 1))
             (etaf-agenda-inspector-field
              :ref 'agenda-insp-area
              :label (etaf-agenda-tr "Area")
              :value (concat "● " (plist-get e :area-name))
              :color (etaf-agenda-color :ok)
              :on-press (lambda () (when on-pick-area (funcall on-pick-area id))))
             (etaf-agenda-inspector-field
              :ref 'agenda-insp-tags
              :label (etaf-agenda-tr "Tags")
              :value (if (string-empty-p (plist-get e :tags))
                         (etaf-agenda-tr "Add tags")
                       (mapconcat (lambda (tag) (concat "#" tag))
                                  (split-string (plist-get e :tags) " " t) " "))
              :color (if (string-empty-p (plist-get e :tags))
                         (etaf-agenda-color :dim)
                       (etaf-agenda-color :accent))
              :on-press (lambda () (when on-pick-tags (funcall on-pick-tags id))))
             (box :height '(lh 1))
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
                   (text (expr (etaf-agenda-tr "Best"))))))
             (box :height '(lh 1))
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
                     (mapcar
                      (lambda (cell)
                        (let ((cdone (plist-get cell :done))
                              (cday (plist-get cell :day))
                              (istod (plist-get cell :is-today))
                              (fut (plist-get cell :future)))
                          (if fut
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
                                                    (etaf-agenda-tr
                                                     (if cdone "Checked in" "Not checked")))
                              :on-press (lambda ()
                                          (when on-toggle-habit
                                            (funcall on-toggle-habit id cday))))))))
                      wk)))))
               grid28))
             (box :height '(lh 1))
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
                           :on-press (lambda ()
                                       (when on-submit-body
                                         (funcall on-submit-body
                                                  (etaf-value (plist-get model :inspector-body-draft)))))
                        (text (expr (etaf-agenda-tr "Save")))))
                     (etaf-view
                      (box :flex-shrink 0 :color (etaf-agenda-color :muted)
                           :role 'button :tab-index 0 :pointer 'hand
                           :on-press on-cancel-body
                        (text (expr (etaf-agenda-tr "Cancel"))))))
                  (list
                   (etaf-view
                    (box :flex-shrink 0 :color (etaf-agenda-color :accent)
                         :role 'button :tab-index 0 :pointer 'hand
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
                                      :hide-label t :rows 2
                                      :variant 'plain :width 'stretch
                                      :ref 'etaf-agenda-body-edit
                                      :on-submit on-submit-body
                                      :on-cancel on-cancel-body)))
                (etaf-view
                 (box :width 'stretch :min-height '(lh 2) :padding '((lh 0) (ch 1))
                      :background-color (etaf-agenda-color :surface)
                      :color (if (string-empty-p body) (etaf-agenda-color :dim)
                               (etaf-agenda-color :muted))
                      :wrap-mode 'word :role 'button :tab-index 0 :pointer nil
                      :on-press on-edit-body
                   (text (expr (if (string-empty-p body)
                                   (etaf-agenda-tr "Add habit cue or notes...")
                                 body)))))))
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
                 (text (expr (etaf-agenda-tr "Delete Habit"))))))))
      ;; Standard 4-Kind Entry Detail Drawer (calm borderless Linear-style property sheet)
      (etaf-view
       (column :width 'stretch :min-width '(ch 0) :item-gap '(lh 0)
               :padding '((lh 1) (ch 1) (lh 1) (ch 1))
         (flex :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1)
               :gap '((lh 0) (ch 1))
           (etaf-region-badge :region-id 'rail :shortcut "r")
           (box :flex-shrink 0 :color (etaf-agenda-color :ink) :font-weight 'bold
             (text (expr (etaf-agenda-tr "Item Details"))))
           (box :flex-grow 1 :flex-basis '(px 0) "")
           (box :flex-shrink 0 :color (etaf-agenda-color :muted)
                :role 'button :tab-index 0 :pointer 'hand
                :hover-style (etaf-agenda-views--hover-text :ink)
                :on-press on-close
             (text (expr (etaf-agenda-tr "Esc close")))))
         (box :height '(lh 1))
         ;; Soft surface title pad (NO box border!)
         (expr
          (if title-editing
              (etaf-view
               (box :width 'stretch :padding '((lh 0) (ch 1))
                    :background-color (etaf-agenda-color :surface)
                    :border-bottom (etaf-agenda-views--border :accent)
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
             (box :width 'stretch :padding '((lh 0) (ch 1))
                  :background-color (etaf-agenda-color :surface)
                  :font-weight 'bold :color (etaf-agenda-color :ink) :wrap-mode 'word
                  :role 'button :tab-index 0 :pointer 'hand
                  :ref 'agenda-insp-title
                  :help-echo (etaf-agenda-tr "Click or press e to edit title")
                  :on-press (lambda () (when on-edit-title (funcall on-edit-title id)))
               (text (expr (plist-get e :title)))))))
         (box :height '(lh 1))
         ;; Kind selector (only active tab carries soft capsule — zero 12-brick wall)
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
             (list (cons "task" (etaf-agenda-kind-label "task"))
                   (cons "event" (etaf-agenda-kind-label "event"))
                   (cons "note" (etaf-agenda-kind-label "note"))
                   (cons "question" (if (>= rl-cols 37)
                                        (etaf-agenda-kind-label "question")
                                      (etaf-agenda-tr "Ask")))))))
         (expr
          (if (>= rl-cols 28)
              (etaf-view
               (flex :flex-direction 'row :align-items 'center
                     :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
                 (box :width (list 'ch sel-lbl-w) :flex-shrink 0 :color (etaf-agenda-color :muted)
                   (text (expr (etaf-agenda-tr "Status"))))
                 (expr
                  (mapcar
                   (lambda (st)
                     (let* ((sv (nth 0 st)) (sl (nth 1 st)) (col (nth 2 st))
                            (act (equal status sv)))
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
                   (list (list "open" (etaf-agenda-status-label "open") :ink :surface2)
                         (list "doing" (etaf-agenda-status-label "doing") :info :info-soft)
                         (list "waiting" (if (>= rl-cols 36)
                                             (etaf-agenda-status-label "waiting")
                                           (etaf-agenda-tr "Wait"))
                               :warning :warning-soft)
                         (list "done" (etaf-agenda-status-label "done") :ok :ok-soft))))))
            (etaf-view
             (etaf-agenda-inspector-field
              :ref 'agenda-insp-status
              :label (etaf-agenda-tr "Status") :value status-label
              :color (cond (done (etaf-agenda-color :ok))
                           ((equal status "doing") (etaf-agenda-color :info))
                           ((equal status "waiting") (etaf-agenda-color :warning))
                           (t (etaf-agenda-color :ink)))
              :bg (cond (done (etaf-agenda-color :ok-soft))
                        ((equal status "doing") (etaf-agenda-color :info-soft))
                        ((equal status "waiting") (etaf-agenda-color :warning-soft))
                        (t (etaf-agenda-color :surface2)))
              :on-press (lambda () (when on-cycle-status (funcall on-cycle-status id)))))))
         (expr
          (if (>= rl-cols 28)
              (etaf-view
               (flex :flex-direction 'row :align-items 'center
                     :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
                 (box :width (list 'ch sel-lbl-w) :flex-shrink 0 :color (etaf-agenda-color :muted)
                   (text (expr (etaf-agenda-tr "Priority"))))
                 (expr
                  (mapcar
                   (lambda (pr)
                     (let* ((pv (nth 0 pr)) (pl (nth 1 pr)) (col (nth 2 pr))
                            (act (equal prio pv)))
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
                   (list (list 1 "P1" :danger :danger-soft)
                         (list 2 "P2" :warning :warning-soft)
                         (list 3 "P3" :muted :surface2)
                         (list nil (etaf-agenda-tr "None") :dim :surface2))))))
            (etaf-view
             (etaf-agenda-inspector-field
              :ref 'agenda-insp-prio
              :label (etaf-agenda-tr "Priority") :value prio-label
              :color (pcase prio
                       (1 (etaf-agenda-color :danger))
                       (2 (etaf-agenda-color :warning))
                       (_ (etaf-agenda-color :muted)))
              :bg (pcase prio
                    (1 (etaf-agenda-color :danger-soft))
                    (2 (etaf-agenda-color :warning-soft))
                    (_ (etaf-agenda-color :surface2)))
              :on-press (lambda () (when on-cycle-priority (funcall on-cycle-priority id)))))))
         (box :height '(lh 1))
         (etaf-agenda-inspector-field
          :ref 'agenda-insp-sched
          :label (etaf-agenda-tr "Scheduled")
          :value (if sched (etaf-agenda--date-label sched) (etaf-agenda-tr "Unscheduled"))
          :on-press (lambda () (when on-pick-scheduled (funcall on-pick-scheduled id))))
         (etaf-agenda-inspector-field
          :if (or time-str (member kind '("task" "event")))
          :ref 'agenda-insp-time
          :label (etaf-agenda-tr "Time Slot")
          :value (or time-str (etaf-agenda-tr "+ Set time slot"))
          :color (if time-str (etaf-agenda-color :info) (etaf-agenda-color :dim))
          :on-press (lambda () (when on-pick-time (funcall on-pick-time id))))
         (etaf-agenda-inspector-field
          :ref 'agenda-insp-deadline
          :label (etaf-agenda-tr "Deadline")
          :value (if dl (etaf-agenda--date-label dl) "—")
          :color (if dl (etaf-agenda-color :warning) (etaf-agenda-color :dim))
          :on-press (lambda () (when on-pick-deadline (funcall on-pick-deadline id))))
         (etaf-agenda-inspector-field
          :ref 'agenda-insp-est
          :label (etaf-agenda-tr "Estimate")
          :value (or est "—")
          :color (if est (etaf-agenda-color :ink) (etaf-agenda-color :dim))
          :on-press (lambda () (when on-pick-estimate (funcall on-pick-estimate id))))
         (etaf-agenda-inspector-field
          :if (not (member kind '("note" "question")))
          :ref 'agenda-insp-rec
          :label (etaf-agenda-tr "Repeat")
          :value (if rec (etaf-agenda-recurrence-label rec) (etaf-agenda-tr "No repeat"))
          :color (if rec (etaf-agenda-color :ink) (etaf-agenda-color :dim))
          :on-press (lambda () (when on-pick-recurrence (funcall on-pick-recurrence id))))
         (etaf-agenda-inspector-field
          :ref 'agenda-insp-area
          :label (etaf-agenda-tr "Area")
          :value (concat "● " (plist-get e :area-name))
          :color (etaf-agenda-color :accent)
          :on-press (lambda () (when on-pick-area (funcall on-pick-area id))))
         (etaf-agenda-inspector-field
          :ref 'agenda-insp-proj
          :label (etaf-agenda-tr "Project")
          :value proj-label
          :color (if (plist-get e :project-name) (etaf-agenda-color :ink) (etaf-agenda-color :dim))
          :on-press (lambda () (when on-pick-project (funcall on-pick-project id))))
         (etaf-agenda-inspector-field
          :ref 'agenda-insp-tags
          :label (etaf-agenda-tr "Tags")
          :value (if (string-empty-p (plist-get e :tags))
                     (etaf-agenda-tr "Add tags")
                   (mapconcat (lambda (tag) (concat "#" tag))
                              (split-string (plist-get e :tags) " " t) " "))
          :color (if (string-empty-p (plist-get e :tags))
                     (etaf-agenda-color :dim)
                   (etaf-agenda-color :accent))
          :on-press (lambda () (when on-pick-tags (funcall on-pick-tags id))))
         (box :height '(lh 1))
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
                                              (etaf-value (plist-get model :inspector-body-draft)))))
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
                                  :hide-label t
                                  :rows 3
                                  :variant 'plain
                                  :width 'stretch
                                  :placeholder (etaf-agenda-tr "Write notes, C-c C-c to save, C-c C-k to cancel...")
                                  :ref 'etaf-agenda-body-edit
                                  :on-submit on-submit-body
                                  :on-cancel on-cancel-body)))
            (etaf-view
             (box :width 'stretch :min-height '(lh 2) :padding '((lh 0) (ch 1))
                  :background-color (etaf-agenda-color :surface)
                  :color (if (string-empty-p body) (etaf-agenda-color :dim)
                           (etaf-agenda-color :muted))
                  :wrap-mode 'word
                  :role 'button :tab-index 0 :pointer nil
                  :help-echo (etaf-agenda-tr "Click to edit notes")
                  :on-press on-edit-body
               (text (expr (if (string-empty-p body)
                               (etaf-agenda-tr "Add notes...")
                             body)))))))
         (box :height '(lh 1))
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
           (seq-take logs 3)))
         (box :height '(lh 1))
         ;; Bottom action row: ONE soft primary capsule + quiet borderless secondary actions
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
             (text (expr (etaf-agenda-tr "Delete"))))))))))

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

(etaf-define-component etaf-agenda-footer (&key model layout ui-store)
  "Render the single-line quiet bottom status and contextual key hint bar."
  :render
  (let* ((plan (etaf-agenda-plan model t))
         (cols (plist-get layout :columns))
         (view (plist-get plan :view))
         (msg (if ui-store
                  (etaf-store-get ui-store :notice :message)
                (plist-get plan :message)))
         (counts (plist-get plan :counts))
         (insp-id (etaf-value (plist-get model :inspector)))
         (insp-entry (and insp-id (etaf-agenda--inspector-entry (etaf-agenda--read model) insp-id)))
         (status-left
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
                            (plist-get plan :day-label)
                            (plist-get plan :weekday-label)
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
           (t (plist-get plan :area-label))))
         (drafting (plist-get plan :drafting))
         (hints
          (mapcar
           (lambda (pair) (cons (car pair) (etaf-agenda-tr (cdr pair))))
           (cond
            (drafting
             '(("RET" . "create") ("C-RET" . "next") ("↓/Tab" . "pick") ("Esc" . "cancel")))
            ((and insp-entry (plist-get insp-entry :habit-p))
             '(("e" . "Rename") ("x" . "check") ("d" . "Delete") ("Esc" . "close")))
            (insp-entry
             '(("e" . "title") ("s" . "status") ("x" . "done") ("Esc" . "close")))
            ((eq view 'trash)
             '(("R" . "restore") ("d" . "purge") ("M-1" . "today")))
            ((eq view 'calendar)
             (let ((cmode (plist-get plan :calendar-mode)))
               (list (cons "[/]" (pcase cmode ('year "year") ('week "week") (_ "month")))
                     '("W" . "Y/M/W") '("a" . "new"))))
            ((eq view 'habits)
             '(("x" . "check") (";" . "jump") ("RET" . "open") ("a" . "habit")))
            ((eq view 'list)
             '((";" . "jump") ("RET" . "open") ("x" . "done") ("a" . "new") ("g" . "group")))
            ((eq view 'project)
             '((";" . "jump") ("a" . "task") ("A" . "stage") ("RET" . "open")))
            ((eq view 'review)
             '(("[/]" . "month") ("T" . "this mo") (";" . "jump") ("M-1~6" . "views")))
            (t
             (if (>= cols 120)
                 '(("x" . "done") ("a" . "new") (";" . "jump") ("RET" . "open") (":" . "commands") ("?" . "help"))
               '(("x" . "done") ("a" . "new") (";" . "jump") ("?" . "help"))))))))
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

;;; ---------------------------------------------------------------------------
;;; Root Application Shell (2-column default + on-demand right drawer)
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-shell (&key model keys help actions)
  "Render the calm single-canvas Agenda application."
  :setup
  (progn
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
           (etaf-event-error nil))))
     :flush 'post :name 'etaf-agenda-reset-scroll)
    (etaf-watch
     (plist-get model :drafting)
     (lambda (value _old)
       (when-let* ((val value)
                   (rt (etaf-current-runtime)))
         (condition-case nil
             (etaf-scroll-into-view rt 'etaf-agenda-draft-row)
           (etaf-event-error nil))
         (condition-case nil
             (etaf-text-input-begin rt 'etaf-agenda-draft)
           (etaf-event-error nil))))
     :flush 'post :name 'etaf-agenda-draft-focus)
    (etaf-watch
     (plist-get model :editing)
     (lambda (value _old)
       (when-let* ((val value)
                   (rt (etaf-current-runtime)))
         (condition-case nil
             (etaf-text-input-begin rt 'etaf-agenda-edit)
           (etaf-event-error nil))))
     :flush 'post :name 'etaf-agenda-edit-focus)
    (etaf-watch
     (plist-get model :inspector-body-editing)
     (lambda (value _old)
       (when-let* ((val value)
                   (rt (etaf-current-runtime)))
         (condition-case nil
             (etaf-text-input-begin rt 'etaf-agenda-body-edit)
           (etaf-event-error nil))))
     :flush 'post :name 'etaf-agenda-body-focus)
    nil)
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
         (sb-cols (plist-get layout :sidebar-cols))
         (rl-cols (plist-get layout :rail-cols))
         (sb-px (* sb-cols char-px))
         (rl-px (* rl-cols char-px))
         (view (plist-get splan :view))
         (inspector-open (plist-get splan :inspector-open))
         (pad-ch (if (eq view 'calendar)
                     (plist-get layout :cal-pad)
                   (plist-get layout :center-pad)))
         (on-dir (plist-get actions :on-direction)))
    (etaf-view
     (flex :flex-direction 'column
           :width (list 'px width-px)
           :height (list 'lh rows)
           :box-sizing 'border-box :overflow 'hidden
           :color (etaf-agenda-color :ink)
           :keys (if (functionp keys) (funcall keys) keys)
           :help (if (functionp help) (funcall help) help)
           :on-dismiss (plist-get actions :on-dismiss)
       ;; 1. Sleek 1-line borderless topbar
       (etaf-agenda-topbar
        :model model :layout layout
        :on-switch-view (plist-get actions :on-switch-view)
        :on-switch-scope (plist-get actions :on-switch-scope)
        :on-search-change (plist-get actions :on-search-change)
        :on-search-submit (plist-get actions :on-search-submit)
        :on-search-clear (plist-get actions :on-search-clear)
        :on-new (plist-get actions :on-new)
        :on-help (plist-get actions :on-help))
       ;; 2. Main 2-column body (+ on-demand right drawer)
       (flex :flex-direction 'row :align-items 'stretch
             :width 'stretch :flex-grow 1 :flex-basis '(px 0)
             :min-height '(lh 0) :overflow 'hidden
         ;; Left sidebar (wide only)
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
         ;; Left draggable hairline
         (etaf-pane-resizer
          :if show-sb
          :ref 'agenda-sidebar-resizer
          :side 'right
          :size sb-px
          :min (* 18 char-px)
          :max (* 34 char-px)
          :on-change (lambda (px)
                       (etaf-set-value (plist-get model :sidebar-width)
                                       (max 18 (min 34 (round (/ (float px) char-px))))))
          :on-end (lambda (px)
                    (let ((cols (max 18 (min 34 (round (/ (float px) char-px))))))
                      (etaf-set-value (plist-get model :sidebar-width) cols)
                      (etaf-agenda--store-meta-set (plist-get model :store)
                                                   "sidebar-width"
                                                   (number-to-string cols)))))
         ;; Center scrollable stage
         (column :if show-main
                 :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 0)
                 :height 'stretch :min-height '(lh 0) :overflow 'scroll
                 :padding (list '(lh 1) (list 'ch pad-ch) '(lh 1) (list 'ch pad-ch))
                 :pane (list :id 'main
                             :label (etaf-agenda-tr "Main Workspace")
                             :on-enter
                             (lambda ()
                               (when-let* ((sid (etaf-value (plist-get model :selected)))
                                           (rt (etaf-runtime-for-buffer (current-buffer))))
                                 (let ((ref (intern (concat "agenda-row-" sid))))
                                   (when (etaf-host-ref-position rt ref)
                                     (etaf-focus rt ref))))))
                 :on-direction on-dir
                 :ref 'etaf-agenda-main
           (expr
            (pcase view
              ('calendar
               (etaf-view
                (etaf-agenda-calendar-page
                 :model model
                 :draft-actions (plist-get actions :draft-actions)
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
                 :on-edit-cancel (plist-get actions :on-edit-cancel))))
              ('list
               (etaf-view
                (etaf-agenda-list-page
                 :model model
                 :draft-actions (plist-get actions :draft-actions)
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
                 :model model
                 :draft-actions (plist-get actions :draft-actions)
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
                 :model model
                 :draft-actions (plist-get actions :draft-actions)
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
                 :model model
                 :draft-actions (plist-get actions :draft-actions)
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
                 :model model
                 :on-expand-group (plist-get actions :on-expand-group)
                 :on-select (plist-get actions :on-select)
                 :on-restore (plist-get actions :on-restore)
                 :on-purge (plist-get actions :on-purge)
                 :on-back (lambda ()
                            (when-let* ((fn (plist-get actions :on-switch-view)))
                              (funcall fn 'today))))))
              (_
               (etaf-view
                (etaf-agenda-today-page
                 :model model
                 :draft-actions (plist-get actions :draft-actions)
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
                 :on-edit-cancel (plist-get actions :on-edit-cancel)))))))
         ;; Right draggable hairline (shown only when on-demand drawer/calendar rail is open)
         (etaf-pane-resizer
          :if (and show-rail show-main)
          :ref 'agenda-rail-resizer
          :side 'left
          :size rl-px
          :min (* 24 char-px)
          :max (* 42 char-px)
          :on-change (lambda (px)
                       (etaf-set-value (plist-get model :rail-width)
                                       (max 24 (min 42 (round (/ (float px) char-px))))))
          :on-end (lambda (px)
                    (let ((cols (max 24 (min 42 (round (/ (float px) char-px))))))
                      (etaf-set-value (plist-get model :rail-width) cols)
                      (etaf-agenda--store-meta-set (plist-get model :store)
                                                   "rail-width"
                                                   (number-to-string cols)))))
         ;; Right On-Demand Detail Drawer or Calendar Selected-Day Pane
         (column :if show-rail
                 :width (list 'px (if show-main rl-px width-px))
                 :min-width '(ch 0)
                 :flex-grow (if show-main 0 1)
                 :flex-shrink (if show-main 0 1)
                 :height 'stretch :min-height '(lh 0)
                 :overflow 'scroll
                 :background-color (etaf-agenda-color :sidebar)
                 :tab-index 0
                 :pane (list :id 'rail :label (etaf-agenda-tr "Details & Schedule"))
                 :ref 'etaf-agenda-rail
           (expr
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
                :on-edit-cancel (plist-get actions :on-edit-cancel)))))))
       ;; 3. Quiet bottom status + key hint bar
       (etaf-agenda-footer :model model :layout layout :ui-store (plist-get model :ui-store))))))

(defun etaf-agenda-view (model keys help actions)
  "Return the single-canvas root View of MODEL."
  (etaf-view (etaf-agenda-shell :model model :keys keys :help help :actions actions)))

(provide 'etaf-agenda-views)
;;; etaf-agenda-views.el ends here
