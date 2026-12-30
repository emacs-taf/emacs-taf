;;; zettel-views-chrome.el --- Topbar, collapsible Groups/Tags sidebar & footer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure workspace chrome view builders for `zettel':
;;   - Responsive 1-row/2-row Topbar with instant search, active filter badge,
;;     `Group G' Card Wall section-mode pill, `+ New n' CTA, `Theme T', and `?'.
;;   - Collapsible Left `GROUPS' & `TAGS' Sidebar (`\' toggle, `Tab' pane).
;;   - Calm 1-row Footer shortcut hint bar above Emacs's native mode-line.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-layout)
(require 'zettel-projection)
(require 'zettel-model)
(require 'zettel-views-cards)

(defun zettel-views--filter-label (scope)
  "Human-readable chip label for active filter SCOPE."
  (pcase scope
    ((or 'nil 'all) "All Notes")
    ('pinned "Pinned")
    ('untagged "Untagged")
    ('ungrouped "Ungrouped")
    ('orphans "Orphans")
    ('trash "Trash")
    ((pred zettel-group-scope-p)
     (concat (zettel-group-scope-path scope) "/"))
    ((pred stringp) scope)
    (_ "All Notes")))

(defun zettel-views--sort-pill (sort-by compact-p mode actions)
  "Render active non-default sort order badge (`s' cycles sort)."
  (when (memq sort-by '(created title links))
    (let ((label (pcase sort-by
                   ('created (if compact-p "s Created" "Sort: Created s"))
                   ('title   (if compact-p "s A-Z" "Sort: A-Z s"))
                   ('links   (if compact-p "s Links" "Sort: Links s")))))
      (zettel-views-action-pill
       label
       (zettel-color :accent-soft mode)
       (zettel-color :accent mode)
       (plist-get actions :on-cycle-sort)
       t nil 'zettel-btn-sort))))

(defun zettel-views--group-by-pill (group-by compact-p mode actions)
  "Render topbar pill cycling Card Wall grouping (`none' / `group' / `tag')."
  (let* ((active-p (memq group-by '(group tag)))
         (label (pcase group-by
                  ('group (if compact-p "Folder G" "Group: Folder G"))
                  ('tag   (if compact-p "#tag G" "Group: #tag G"))
                  (_      "Group G"))))
    (zettel-views-action-pill
     label
     (zettel-color (if active-p :accent-soft :pill) mode)
     (zettel-color (if active-p :accent :ink-2) mode)
     (plist-get actions :on-cycle-group-by)
     active-p
     (unless active-p (zettel-color :hover mode))
     'zettel-btn-group-by)))

(defun zettel-views--search-pill (model has-query width-ch mode actions)
  "Render the topbar search input pill without re-rendering on every keystroke."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center
         :width (list 'ch width-ch) :height '(lh 1) :flex-shrink 0
         :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1))
         :background-color (zettel-color :card mode)
         :role 'search :tab-index -1)
   (list
    (etaf-node 'box (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
               (list (etaf-node 'text nil (list "⌕"))))
    (etaf-node 'box
               (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                     :height '(lh 1))
               (list (etaf-view
                      (etaf-text-input
                       :bind (plist-get model :search)
                       :hide-label t :label "Search"
                       :placeholder "Search notes, #tags, or [[links]]"
                       :variant 'plain :width 'stretch
                       :on-submit (plist-get actions :on-search-submit)
                       :ref 'zettel-search))))
    (if has-query
        (etaf-node 'box
                   (list :ref 'zettel-btn-clear-search
                         :flex-shrink 0 :color (zettel-color :ink-2 mode)
                         :role 'button :tab-index 0 :pointer 'hand
                         :hover-style (list :color (zettel-color :accent mode))
                         :on-press (plist-get actions :on-clear-search))
                   (list (etaf-node 'text nil (list "✕"))))
      (etaf-node 'box (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
                 (list (etaf-node 'text nil (list "/"))))))))

(defun zettel-views--topbar-wide
    (model cols sidebar-p cur-view scope filtered-p has-query on-reset mode actions)
  "Render 1-row wide/medium desktop topbar without clipping right-edge CTAs."
  (let* ((compact-p (< cols 118))
         (sort-by (etaf-value (plist-get model :sort-by)))
         (sort-active-p (memq sort-by '(created title links)))
         (show-filter-p (or (not sidebar-p) filtered-p))
         (filter-clip (if compact-p 10 16))
         (filter-reserve (if show-filter-p
                             (+ filter-clip 6 (if filtered-p 4 0))
                           0))
         (sort-reserve (if sort-active-p (if compact-p 12 18) 0))
         (grp-reserve (if compact-p 11 18))
         (cta-reserve (if compact-p 20 26))
         (search-w (min (if compact-p 32 42)
                        (max 14 (- cols 19 filter-reserve sort-reserve
                                   grp-reserve cta-reserve)))))
    (list
     (etaf-node
      'flex
      (list :flex-direction 'row :align-items 'center
            :width 'stretch :height '(lh 1)
            :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1)))
      (delq
       nil
       (list
        (zettel-views-action-pill
         "☰" (zettel-color (if sidebar-p :pill :topbar) mode)
         (zettel-color :ink-2 mode) (plist-get actions :on-toggle-sidebar)
         nil (zettel-color :hover mode) 'zettel-btn-sidebar)
        (etaf-node 'box
                   (append
                    (list :ref 'zettel-btn-brand :flex-shrink 0 :font-weight 'bold
                          :color (zettel-color :accent mode))
                    (if (and (eq cur-view 'wall) (not filtered-p))
                        (list :tab-index -1)
                      (list :role 'button :tab-index 0 :pointer 'hand
                            :hover-style (list :color (zettel-color :ink-1 mode))
                            :on-press on-reset)))
                   (list (etaf-node 'text nil (list "◈ Zettel"))))
        (unless compact-p
          (etaf-node 'box (list :width '(ch 1) :flex-shrink 0) nil))
        (zettel-views--search-pill model has-query search-w mode actions)
        (when show-filter-p
          (zettel-views-action-pill
           (format "t %s ▾"
                   (zettel-views-clip (zettel-views--filter-label scope)
                                      filter-clip))
           (zettel-color (if filtered-p :accent-soft :pill) mode)
           (zettel-color (if filtered-p :accent :ink-2) mode)
           (plist-get actions :on-open-tags)
           filtered-p (zettel-color :hover mode) 'zettel-btn-filter))
        (when filtered-p
          (zettel-views-action-pill
           "✕" (zettel-color :pill mode) (zettel-color :ink-3 mode)
           (plist-get actions :on-clear-filter)
           nil (zettel-color :hover mode) 'zettel-btn-clear-filter))
        (zettel-views--group-by-pill
         (etaf-value (plist-get model :group-by)) compact-p mode actions)
        (zettel-views--sort-pill sort-by compact-p mode actions)
        (etaf-node 'box
                   (list :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1))
                   nil)
        (zettel-views-action-pill
         "+ New  n" (zettel-color :accent mode) (zettel-color :accent-fg mode)
         (plist-get actions :on-open-new) t nil 'zettel-btn-new)
        (zettel-views-action-pill
         (if compact-p "T" "Theme T")
         (zettel-color :pill mode) (zettel-color :ink-2 mode)
         (plist-get actions :on-theme) nil (zettel-color :hover mode)
         'zettel-btn-theme)
        (zettel-views-action-pill
         "?" (zettel-color :pill mode) (zettel-color :ink-2 mode)
         (plist-get actions :on-help) t (zettel-color :hover mode)
         'zettel-btn-help)))))))

(defun zettel-views--topbar-narrow
    (model cols cur-view scope filtered-p has-query on-reset mode actions)
  "Render 2-row compact topbar for narrow viewports."
  (list
   (etaf-node
    'flex
    (list :flex-direction 'row :align-items 'center
          :width 'stretch :height '(lh 1)
          :padding '((lh 0) (ch 2)) :gap '((lh 0) (ch 1)))
    (delq
     nil
     (list
      (zettel-views-action-pill
       "☰" (zettel-color :pill mode) (zettel-color :ink-2 mode)
       (plist-get actions :on-open-tags)
       nil (zettel-color :hover mode) 'zettel-btn-sidebar)
      (etaf-node 'box
                 (append
                  (list :ref 'zettel-btn-brand :flex-shrink 0 :font-weight 'bold
                        :color (zettel-color :accent mode))
                  (if (and (eq cur-view 'wall) (not filtered-p))
                      (list :tab-index -1)
                    (list :role 'button :tab-index 0 :pointer 'hand
                          :on-press on-reset)))
                 (list (etaf-node 'text nil (list "◈ Zettel"))))
      (zettel-views-action-pill
       (format "t %s ▾" (zettel-views-clip (zettel-views--filter-label scope) 12))
       (zettel-color (if filtered-p :accent-soft :pill) mode)
       (zettel-color (if filtered-p :accent :ink-2) mode)
       (plist-get actions :on-open-tags)
       filtered-p (zettel-color :hover mode) 'zettel-btn-filter)
      (when filtered-p
        (zettel-views-action-pill
         "✕" (zettel-color :pill mode) (zettel-color :ink-3 mode)
         (plist-get actions :on-clear-filter)
         nil (zettel-color :hover mode) 'zettel-btn-clear-filter))
      (zettel-views--group-by-pill
       (etaf-value (plist-get model :group-by)) t mode actions)
      (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0)) nil)
      (zettel-views-action-pill
       "+ New" (zettel-color :accent mode) (zettel-color :accent-fg mode)
       (plist-get actions :on-open-new) t nil 'zettel-btn-new)
      (zettel-views-action-pill
       "T" (zettel-color :pill mode) (zettel-color :ink-2 mode)
       (plist-get actions :on-theme) nil (zettel-color :hover mode) 'zettel-btn-theme)
      (zettel-views-action-pill
       "?" (zettel-color :pill mode) (zettel-color :ink-2 mode)
       (plist-get actions :on-help) t (zettel-color :hover mode) 'zettel-btn-help))))
   (etaf-node
    'flex
    (list :flex-direction 'row :align-items 'center
          :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 2)))
    (list (zettel-views--search-pill
           model has-query (max 24 (- cols 6)) mode actions)))))

(defun zettel-views-topbar (model layout has-query mode actions)
  "Render clean topbar with `+ New n' at top-right."
  (let* ((cols (plist-get layout :cols))
         (sidebar-p (plist-get layout :sidebar-p))
         (two-row-p (= (plist-get layout :topbar-rows) 2))
         (cur-view (etaf-value (plist-get model :view)))
         (scope (etaf-value (plist-get model :filter)))
         (filtered-p (and scope (not (eq scope 'all))))
         (on-reset (lambda ()
                     (when-let* ((fn (plist-get actions :on-clear-filter)))
                       (funcall fn))
                     (when-let* ((fn (plist-get actions :on-go-wall)))
                       (funcall fn)))))
    (etaf-node
     'column
     (list :width 'stretch :flex-shrink 0 :item-gap '(lh 0)
           :background-color (zettel-color :topbar mode)
           :border-bottom (zettel-views-rule :card-border mode))
     (if two-row-p
         (zettel-views--topbar-narrow
          model cols cur-view scope filtered-p has-query on-reset mode actions)
       (zettel-views--topbar-wide
        model cols sidebar-p cur-view scope filtered-p has-query on-reset mode actions)))))

(defun zettel-views--sidebar-row
    (label count scope-val cur-scope ref-sym cols mode on-pick &optional row-key)
  "Render one 1-click navigation row in the left sidebar."
  (let* ((active-p (equal cur-scope scope-val))
         (cnt-str (format "%d" (or count 0)))
         (lbl-budget (max 8 (- cols 6 (length cnt-str)))))
    (etaf-node
     'flex
     (append
      (when row-key (list :key row-key))
      (list :ref ref-sym
            :flex-direction 'row :align-items 'center
            :width 'stretch :height '(lh 1) :flex-shrink 0
            :padding '((lh 0) (ch 2))
            :background-color (zettel-color (if active-p :accent-soft :sidebar) mode)
            :border-left (zettel-views-focus-stripe active-p mode :sidebar)
            :color (zettel-color (if active-p :accent :ink-1) mode)
            :font-weight (if active-p 'bold 'normal)
            :role 'option :aria-selected active-p :tab-index 0)
      (if active-p
          (list :on-press (lambda () (when on-pick (funcall on-pick scope-val))))
        (list :pointer 'hand
              :hover-style (list :background-color (zettel-color :hover mode))
              :on-press (lambda () (when on-pick (funcall on-pick scope-val))))))
     (list
      (etaf-node 'box
                 (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                       :height '(lh 1) :wrap-mode 'none :overflow 'hidden)
                 (list (etaf-node 'text nil
                                  (list (zettel-views-clip label lbl-budget)))))
      (etaf-node 'box
                 (list :flex-shrink 0
                       :color (zettel-color (if active-p :accent :ink-3) mode))
                 (list (etaf-node 'text nil (list cnt-str))))))))

(defun zettel-views--sidebar-groups-block
    (vis-groups col-groups cur-scope sidebar-cols max-rows mode actions)
  "Render `GROUPS' header + collapsible folder-group tree rows in sidebar."
  (let ((on-pick (plist-get actions :on-pick-filter))
        (on-new-grp (plist-get actions :on-create-group))
        (on-tog-grp (plist-get actions :on-toggle-group-node)))
    (list
     (etaf-node
      'flex
      (list :flex-direction 'row :align-items 'center
            :width 'stretch :height '(lh 1) :flex-shrink 0
            :padding '((lh 0) (ch 2)))
      (list
       (etaf-node 'box
                  (list :flex-grow 1 :flex-basis '(ch 0)
                        :font-weight 'bold :color (zettel-color :ink-3 mode))
                  (list (etaf-node 'text nil (list "GROUPS"))))
       (etaf-node 'box
                  (list :ref 'zettel-btn-new-group
                        :flex-shrink 0 :color (zettel-color :ink-3 mode)
                        :role 'button :tab-index 0 :pointer 'hand
                        :hover-style (list :color (zettel-color :accent mode))
                        :on-press (lambda ()
                                    (when on-new-grp (funcall on-new-grp))))
                  (list (etaf-node 'text nil (list "+"))))))
     (etaf-node
      'column
      (list :width 'stretch :max-height (list 'lh max-rows)
            :overflow 'scroll :item-gap '(lh 0))
      (if (null vis-groups)
          (list (etaf-node
                 'box
                 (list :ref 'zettel-btn-empty-group
                       :height '(lh 1) :padding '((lh 0) (ch 2))
                       :color (zettel-color :ink-3 mode)
                       :role 'button :tab-index 0 :pointer 'hand
                       :hover-style (list :color (zettel-color :accent mode))
                       :on-press (lambda ()
                                   (when on-new-grp (funcall on-new-grp))))
                 (list (etaf-node 'text nil (list "+ New group…")))))
        (mapcar
         (lambda (row)
           (let* ((g (plist-get row :group))
                  (gref (intern (concat "zettel-nav-grp-" g))))
             (zettel-views-tree-nav-row
              g (plist-get row :name) (plist-get row :count)
              (plist-get row :depth) (plist-get row :has-children)
              (and (member g col-groups) t)
              (zettel-group-scope g) cur-scope
              gref sidebar-cols mode on-pick on-tog-grp
              (plist-get row :hidden))))
         vis-groups))))))

(defun zettel-views--sidebar-tags-block
    (vis-tags col-tags cur-scope sidebar-cols max-rows mode actions)
  "Render `TAGS' header + collapsible `#tag' tree rows in sidebar."
  (let ((on-pick (plist-get actions :on-pick-filter))
        (on-tog-tag (plist-get actions :on-toggle-tag-node)))
    (list
     (etaf-node 'box
                (list :height '(lh 1) :flex-shrink 0
                      :padding '((lh 0) (ch 2))
                      :font-weight 'bold :color (zettel-color :ink-3 mode))
                (list (etaf-node 'text nil (list "TAGS"))))
     (etaf-node
      'column
      (list :width 'stretch :max-height (list 'lh max-rows)
            :overflow 'scroll :item-gap '(lh 0))
      (if (null vis-tags)
          (list (etaf-node 'box
                           (list :padding '((lh 0) (ch 2))
                                 :color (zettel-color :ink-3 mode))
                           (list (etaf-node 'text nil (list "No #tags yet")))))
        (mapcar
         (lambda (row)
           (let* ((tg (plist-get row :tag))
                  (tref (intern (concat "zettel-nav-tag-" tg))))
             (zettel-views-tree-nav-row
              tg tg (plist-get row :count)
              (plist-get row :depth) (plist-get row :has-children)
              (and (member tg col-tags) t)
              tg cur-scope
              tref sidebar-cols mode on-pick on-tog-tag)))
         vis-tags))))))

(defun zettel-views-sidebar (model layout summary mode actions)
  "Render collapsible left group and `#tag' sidebar (`\\' toggle, `Tab' pane)."
  (let* ((sidebar-px (plist-get layout :sidebar-px))
         (sidebar-cols (plist-get layout :sidebar-cols))
         (body-rows (plist-get layout :body-rows))
         (cur-scope (etaf-value (plist-get model :filter)))
         (col-groups (etaf-value (plist-get model :collapsed-groups)))
         (col-tags (etaf-value (plist-get model :collapsed-tags)))
         (vis-groups (zettel-projection-visible-tree-rows
                      (plist-get summary :groups) :group col-groups))
         (vis-tags (zettel-projection-visible-tree-rows
                    (plist-get summary :tags) :tag col-tags))
         (on-pick (plist-get actions :on-pick-filter))
         (avail-rows (max 4 (- body-rows 15)))
         (grp-max (min (max 1 (length vis-groups)) (max 2 (/ avail-rows 2))))
         (tag-max (max 2 (- avail-rows grp-max))))
    (etaf-node
     'flex
     (list :flex-direction 'column
           :width (list 'px sidebar-px) :height (list 'lh body-rows)
           :flex-shrink 0 :box-sizing 'border-box
           :padding '((lh 1) (ch 0)) :gap '((lh 0) (ch 0))
           :background-color (zettel-color :sidebar mode)
           :border-right (zettel-views-rule :card-border mode)
           :pane '(:id sidebar :label "Groups & Tags" :enter zettel-nav-all))
     (append
      (list
       (zettel-views--sidebar-row
        "All Notes" (or (plist-get summary :all-notes)
                        (plist-get summary :total))
        'all cur-scope
        'zettel-nav-all sidebar-cols mode on-pick)
       (zettel-views--sidebar-row
        "Pinned" (plist-get summary :pinned) 'pinned cur-scope
        'zettel-nav-pinned sidebar-cols mode on-pick)
       (zettel-views--sidebar-row
        "Ungrouped" (or (plist-get summary :ungrouped) 0) 'ungrouped cur-scope
        'zettel-nav-ungrouped sidebar-cols mode on-pick)
       (zettel-views--sidebar-row
        "Untagged" (plist-get summary :untagged) 'untagged cur-scope
        'zettel-nav-untagged sidebar-cols mode on-pick)
       (zettel-views--sidebar-row
        "Orphans" (or (plist-get summary :orphans) 0) 'orphans cur-scope
        'zettel-nav-orphans sidebar-cols mode on-pick)
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (zettel-views--sidebar-groups-block
       vis-groups col-groups cur-scope sidebar-cols grp-max mode actions)
      (list (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (zettel-views--sidebar-tags-block
       vis-tags col-tags cur-scope sidebar-cols tag-max mode actions)
      (list
       (etaf-node 'box
                  (list :height '(lh 1) :flex-shrink 0
                        :margin '((lh 0) (ch 2))
                        :border-bottom (zettel-views-rule :card-border mode))
                  nil)
       (zettel-views--sidebar-row
        "Trash" (plist-get summary :trash) 'trash cur-scope
        'zettel-nav-trash sidebar-cols mode on-pick)
       (etaf-node 'box (list :flex-grow 1 :flex-basis '(lh 0)) nil)
       (etaf-node 'box
                  (list :ref 'zettel-btn-hide-sidebar
                        :height '(lh 1) :flex-shrink 0
                        :padding '((lh 0) (ch 2))
                        :color (zettel-color :ink-3 mode)
                        :role 'button :tab-index 0 :pointer 'hand
                        :hover-style (list :color (zettel-color :ink-1 mode))
                        :on-press (plist-get actions :on-toggle-sidebar))
                  (list (etaf-node 'text nil (list "\\ hide sidebar")))))))))

(defun zettel-views-footer (model layout summary mode)
  "Render the calm 1-row shortcut hint bar above Emacs's native mode-line."
  (let* ((cur-view (etaf-value (plist-get model :view)))
         (editing-p (etaf-value (plist-get model :editing-id)))
         (scope (etaf-value (plist-get model :filter)))
         (cols (plist-get layout :cols))
         (msg (etaf-value (plist-get model :status-msg)))
         (gcnt (length (seq-filter (lambda (g) (= (plist-get g :depth) 0))
                                   (plist-get summary :groups))))
         (tot (plist-get summary :total))
         (stat (if (and msg (not (string-empty-p msg)))
                   (zettel-views-clip msg 34)
                 (if (> gcnt 0)
                     (format "%d notes · %d %s"
                             tot gcnt (if (= gcnt 1) "group" "groups"))
                   (format "%d notes" tot))))
         (marked-cnt (length (etaf-value (plist-get model :marked-ids))))
         (hints
          (cond
           ((or editing-p (eq cur-view 'new))
            "C-c C-c save  ·  M-TAB complete #tag / [[note]]  ·  P placement  ·  C-c C-k / Esc cancel")
           ((> marked-cnt 0)
            "SPC mark  ·  m move  ·  # tag  ·  p pin  ·  M merge  ·  W compile  ·  d trash  ·  U / Esc clear")
           ((eq scope 'trash)
            "Click note or R to restore  ·  d delete permanently  ·  E empty trash  ·  u undo")
           ((eq cur-view 'detail)
            "Click text or e edit  ·  m group  ·  # tag  ·  x todo  ·  w copy [[link]]  ·  o .md  ·  Esc close")
           (t
            "RET open  ·  SPC mark  ·  n new  ·  m group  ·  # tag  ·  G group wall  ·  s sort  ·  z random  ·  . actions"))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :padding '((lh 0) (ch 2))
           :background-color (zettel-color :topbar mode)
           :border-top (zettel-views-rule :card-border mode))
     (list
      (etaf-node 'box
                 (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                       :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                       :color (zettel-color :ink-3 mode))
                 (list (etaf-node 'text nil
                                  (list (zettel-views-clip hints (- cols 30))))))
      (etaf-node 'box
                 (list :flex-shrink 0
                       :color (zettel-color (if msg :accent :ink-3) mode))
                 (list (etaf-node 'text nil (list stat))))))))

(provide 'zettel-views-chrome)
;;; zettel-views-chrome.el ends here
