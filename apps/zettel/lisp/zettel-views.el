;;; zettel-views.el --- Uncompressed 3-Column Card Wall, Sidebar & 5-Way Sheet -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes the `zettel' workspace:
;;   - Clean Topbar: `☰' sidebar toggle, `◈ Zettel', instant search bar, active
;;     filter indicator, `+ New n' primary CTA, `Theme T', and `?' help.
;;   - Collapsible Left Label & `#tag' Sidebar (`sidebar' pane, `\' toggle):
;;     1-click scopes (`All Notes', `Pinned', `Untagged', `Trash') and `#tags'.
;;   - Pure 3-Column Flat Card Wall (`wall' pane): `PINNED' and `OTHERS' card
;;     grids starting immediately at Row 1 with zero top input box and zero
;;     width or column compression when opening or creating notes.
;;   - Universal 5-Way Note Sheet (`etaf-ui-drawer' at `zettel-sheet-placement':
;;     `right', `left', `top', `bottom' or `center') with gentle customizable
;;     backdrop dimming (`zettel-backdrop-brightness' / `etaf-ui-modal-backdrop-brightness')
;;     powering both card reading/editing and borderless paper New Note writing.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-layout)
(require 'zettel-model)
(require 'zettel-views-cards)

(defun zettel-views--filter-label (scope)
  "Human-readable chip label for active filter SCOPE."
  (pcase scope
    ((or 'nil 'all) "All Notes")
    ('pinned "Pinned")
    ('untagged "Untagged")
    ('trash "Trash")
    ((pred stringp) scope)
    (_ "All Notes")))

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
    (etaf-node 'box
               (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
               (list (etaf-node 'text nil (list "⌕"))))
    (etaf-node 'box
               (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                     :height '(lh 1))
               (list (etaf-view
                      (etaf-text-input
                       :bind (plist-get model :search)
                       :hide-label t
                       :label "Search"
                       :placeholder "Search notes, #tags, or [[links]]"
                       :variant 'plain
                       :width 'stretch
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
      (etaf-node 'box
                 (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
                 (list (etaf-node 'text nil (list "/"))))))))

(defun zettel-views--topbar (model layout has-query mode actions)
  "Render the clean topbar with `+ New n' at top-right (zero ugly box below)."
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
     (if (not two-row-p)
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
              "☰"
              (zettel-color (if sidebar-p :pill :topbar) mode)
              (zettel-color :ink-2 mode)
              (plist-get actions :on-toggle-sidebar)
              nil (zettel-color :hover mode) 'zettel-btn-sidebar)
             (etaf-node 'box
                        (append
                         (list :ref 'zettel-btn-brand
                               :flex-shrink 0 :font-weight 'bold
                               :color (zettel-color :accent mode))
                         (if (and (eq cur-view 'wall) (not filtered-p))
                             (list :tab-index -1)
                           (list :role 'button :tab-index 0 :pointer 'hand
                                 :hover-style (list :color (zettel-color :ink-1 mode))
                                 :on-press on-reset)))
                        (list (etaf-node 'text nil (list "◈ Zettel"))))
             (etaf-node 'box (list :width '(ch 2) :flex-shrink 0) nil)
             (zettel-views--search-pill
              model has-query (min 44 (max 24 (- cols 56))) mode actions)
             (when (or (not sidebar-p) filtered-p)
               (zettel-views-action-pill
                (format "t %s ▾"
                        (zettel-views-clip (zettel-views--filter-label scope) 16))
                (zettel-color (if filtered-p :accent-soft :pill) mode)
                (zettel-color (if filtered-p :accent :ink-2) mode)
                (plist-get actions :on-open-tags)
                filtered-p (zettel-color :hover mode) 'zettel-btn-filter))
             (when filtered-p
               (zettel-views-action-pill
                "✕" (zettel-color :pill mode) (zettel-color :ink-3 mode)
                (plist-get actions :on-clear-filter)
                nil (zettel-color :hover mode) 'zettel-btn-clear-filter))
             (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1)) nil)
             (zettel-views-action-pill
              "+ New  n"
              (zettel-color :accent mode) (zettel-color :accent-fg mode)
              (plist-get actions :on-open-new)
              t nil 'zettel-btn-new)
             (zettel-views-action-pill
              "Theme T"
              (zettel-color :pill mode) (zettel-color :ink-2 mode)
              (plist-get actions :on-theme)
              nil (zettel-color :hover mode) 'zettel-btn-theme)
             (zettel-views-action-pill
              "?" (zettel-color :pill mode) (zettel-color :ink-2 mode)
              (plist-get actions :on-help)
              t (zettel-color :hover mode) 'zettel-btn-help)))))
       ;; Narrow 2-row compact topbar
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
                       (list :ref 'zettel-btn-brand
                             :flex-shrink 0 :font-weight 'bold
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
           (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0)) nil)
           (zettel-views-action-pill
            "+ New"
            (zettel-color :accent mode) (zettel-color :accent-fg mode)
            (plist-get actions :on-open-new)
            t nil 'zettel-btn-new)
           (zettel-views-action-pill
            "T" (zettel-color :pill mode) (zettel-color :ink-2 mode)
            (plist-get actions :on-theme)
            nil (zettel-color :hover mode) 'zettel-btn-theme)
           (zettel-views-action-pill
            "?" (zettel-color :pill mode) (zettel-color :ink-2 mode)
            (plist-get actions :on-help)
            t (zettel-color :hover mode) 'zettel-btn-help))))
        (etaf-node
         'flex
         (list :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1)
               :padding '((lh 0) (ch 2)))
         (list
          (zettel-views--search-pill model has-query (max 24 (- cols 6)) mode actions))))))))

(defun zettel-views--sidebar-row (label count scope-val cur-scope ref-sym cols
                                        mode on-pick &optional row-key)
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
            :role 'option
            :aria-selected active-p
            :tab-index 0)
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

(defun zettel-views--sidebar (model layout summary mode actions)
  "Render collapsible left label and `#tag' sidebar (`\\' toggle, `Tab' pane)."
  (let* ((sidebar-px (plist-get layout :sidebar-px))
         (sidebar-cols (plist-get layout :sidebar-cols))
         (body-rows (plist-get layout :body-rows))
         (cur-scope (etaf-value (plist-get model :filter)))
         (tags (plist-get summary :tags))
         (on-pick (plist-get actions :on-pick-filter))
         (tag-max-rows (max 3 (- body-rows 11))))
    (etaf-node
     'flex
     (list :flex-direction 'column
           :width (list 'px sidebar-px)
           :height (list 'lh body-rows)
           :flex-shrink 0 :box-sizing 'border-box
           :padding '((lh 1) (ch 0))
           :gap '((lh 0) (ch 0))
           :background-color (zettel-color :sidebar mode)
           :border-right (zettel-views-rule :card-border mode)
           :pane '(:id sidebar :label "Labels & Tags" :enter zettel-nav-all))
     (append
      (list
       (zettel-views--sidebar-row
        "All Notes" (plist-get summary :total) 'all cur-scope
        'zettel-nav-all sidebar-cols mode on-pick)
       (zettel-views--sidebar-row
        "Pinned" (plist-get summary :pinned) 'pinned cur-scope
        'zettel-nav-pinned sidebar-cols mode on-pick)
       (zettel-views--sidebar-row
        "Untagged" (plist-get summary :untagged) 'untagged cur-scope
        'zettel-nav-untagged sidebar-cols mode on-pick)
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       (etaf-node 'box
                  (list :height '(lh 1) :flex-shrink 0
                        :padding '((lh 0) (ch 2))
                        :font-weight 'bold
                        :color (zettel-color :ink-3 mode))
                  (list (etaf-node 'text nil (list "TAGS")))))
      (list
       (etaf-node
        'column
        (list :width 'stretch
              :max-height (list 'lh tag-max-rows)
              :overflow 'scroll :item-gap '(lh 0))
        (if (null tags)
            (list
             (etaf-node 'box
                        (list :padding '((lh 0) (ch 2))
                              :color (zettel-color :ink-3 mode))
                        (list (etaf-node 'text nil (list "No #tags yet")))))
          (mapcar
           (lambda (row)
             (let* ((tg (plist-get row :tag))
                    (cnt (plist-get row :count))
                    (depth (plist-get row :depth))
                    (indent (make-string (* (min 2 depth) 2) ?\s))
                    (tref (intern (concat "zettel-nav-tag-" tg))))
               (zettel-views--sidebar-row
                (concat indent tg) cnt tg cur-scope
                tref sidebar-cols mode on-pick (concat "nav-" tg))))
           tags))))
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

(defun zettel-views--render-card-rows (rows-of-cards zone-key model layout inbound
                                                     active-scope mode actions)
  "Render keyed flex rows of reactive `zettel-card-item' leaves."
  (let ((card-px (plist-get layout :card-px))
        (card-cols (plist-get layout :card-cols))
        (max-body-lines (plist-get layout :max-body-lines))
        (gap-ch (plist-get layout :gap-ch))
        (row-idx 0))
    (mapcar
     (lambda (row-cards)
       (setq row-idx (1+ row-idx))
       (let* ((row-excerpts
               (mapcar (lambda (c)
                         (zettel-model-card-excerpts
                          model c max-body-lines card-cols))
                       row-cards))
              (row-body-lines
               (max 2 (apply #'max 2 (mapcar #'length row-excerpts))))
              (row-nodes
               (cl-mapcar
                (lambda (c ex)
                  (let ((cid (plist-get c :id)))
                    (etaf-node 'zettel-card-item
                               (list :key (concat "card-" cid)
                                     :model model
                                     :card c
                                     :excerpts ex
                                     :card-px card-px
                                     :card-cols card-cols
                                     :row-body-lines row-body-lines
                                     :inbound-cnt (length (gethash cid inbound))
                                     :active-scope active-scope
                                     :mode mode
                                     :actions actions)
                               nil)))
                row-cards row-excerpts)))
         (etaf-node
          'flex
          (list :key (format "%s-row-%d" zone-key row-idx)
                :flex-direction 'row :align-items 'flex-start
                :width 'stretch :flex-shrink 0
                :gap (list '(lh 0) (list 'ch gap-ch)))
          row-nodes)))
     rows-of-cards)))

(defun zettel-views--section-label (text mode)
  "Render a subtle uppercase section label (`PINNED' / `OTHERS')."
  (etaf-node 'box
             (list :key (concat "sec-" text)
                   :width 'stretch :height '(lh 1) :flex-shrink 0
                   :font-weight 'bold :color (zettel-color :ink-3 mode))
             (list (etaf-node 'text nil (list text)))))

(defun zettel-views--wall (model layout mode actions)
  "Render the pure uncompressed `PINNED' / `OTHERS' 2D Card Wall."
  (let* ((grid-cols (plist-get layout :grid-cols))
         (sections (zettel-model-wall-sections model grid-cols))
         (vis (plist-get sections :vis))
         (two-zone-p (plist-get sections :two-zone-p))
         (pinned-rows (plist-get sections :pinned-rows))
         (other-rows (plist-get sections :other-rows))
         (scope (etaf-value (plist-get model :filter)))
         (trash-p (eq scope 'trash))
         (inbound (zettel-model--inbound-map model))
         (canvas-px (plist-get layout :canvas-px))
         (outer-pad (plist-get layout :outer-pad))
         (body-rows (plist-get layout :body-rows))
         (first-card-ref (and vis
                              (intern (concat "zettel-wall-"
                                              (plist-get (car vis) :id))))))
    (etaf-node
     'column
     (list :key 'zettel-view-wall
           :width (list 'px canvas-px)
           :height (list 'lh body-rows)
           :flex-shrink 0
           :box-sizing 'border-box
           :overflow 'scroll
           :padding (list '(lh 1) (list 'ch outer-pad))
           :item-gap '(lh 1)
           :background-color (zettel-color :desk mode)
           :pane (list :id 'wall :label "Card Wall" :enter first-card-ref))
     (append
      (when trash-p
        (list
         (etaf-node
          'flex
          (list :key 'trash-banner
                :flex-direction 'row :align-items 'center
                :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2)))
          (list
           (etaf-node 'box
                      (list :font-weight 'bold :color (zettel-color :warn mode))
                      (list (etaf-node
                             'text nil
                             (list (format "Trash (%d archived  ·  click card or R to restore, d to delete permanently)"
                                           (length vis))))))
           (zettel-views-action-pill
            "← All Notes" (zettel-color :pill mode) (zettel-color :ink-1 mode)
            (plist-get actions :on-clear-filter)
            nil (zettel-color :hover mode) 'zettel-btn-trash-all)))))
      (if (null vis)
          (list
           (etaf-node
            'box
            (list :key 'empty-wall :width 'stretch :padding '((lh 2) (ch 2)))
            (list
             (etaf-view
              (etaf-ui-empty
               :title (if trash-p "Trash is empty" "No matching notes")
               :description (if trash-p
                                "Moved-to-trash notes appear here before permanent removal."
                              "Click `+ New n' in the top-right bar (or press `n') to write a note.")
               :action-label (if trash-p "Show All Notes" "+ New Note  n")
               :on-action (if trash-p
                              (plist-get actions :on-clear-filter)
                            (plist-get actions :on-open-new)))))))
        (append
         (when pinned-rows
           (append
            (when two-zone-p
              (list (zettel-views--section-label "PINNED" mode)))
            (zettel-views--render-card-rows
             pinned-rows "pinned" model layout inbound scope mode actions)))
         (when other-rows
           (append
            (when two-zone-p
              (list (zettel-views--section-label "OTHERS" mode)))
            (zettel-views--render-card-rows
             other-rows "others" model layout inbound scope mode actions)))))))))

(defun zettel-views--sheet (model layout mode actions)
  "Render 5-way `etaf-ui-drawer' Note Sheet for MODEL using LAYOUT and ACTIONS."
  (let* ((cur-view (etaf-value (plist-get model :view)))
         (placement (plist-get layout :placement))
         (sheet-cols (plist-get layout :sheet-cols))
         (sheet-rows (plist-get layout :sheet-rows))
         (new-p (eq cur-view 'new))
         (on-close (if new-p
                       (plist-get actions :on-cancel-new)
                     (plist-get actions :on-go-wall)))
         (detail-id (or (etaf-value (plist-get model :detail-id))
                        (etaf-value (plist-get model :selected-id))))
         (ctx (and (not new-p) detail-id
                   (zettel-model-card-context model detail-id))))
    (when (or new-p (plist-get ctx :card))
      (etaf-node
       'etaf-ui-drawer
       (list :open t
             :title nil
             :placement placement
             :width (if (memq placement '(top bottom))
                        '(% 100)
                      (list 'ch sheet-cols))
             :height (list 'lh sheet-rows)
             :compact t
             :close-label nil
             :backdrop-brightness zettel-backdrop-brightness
             :keymap 'zettel-sheet-map
             :on-close on-close)
       (list
        (if new-p
            (zettel-views-new-card-sheet
             model sheet-cols sheet-rows mode actions)
          (zettel-views-peek-content
           model ctx sheet-cols sheet-rows mode actions)))))))

(defun zettel-views--tags-modal (model summary mode actions)
  "Render the Filter Notes dialog (`f', and `☰' fallback on narrow viewports)."
  (let* ((cur-scope (etaf-value (plist-get model :filter)))
         (tags (plist-get summary :tags))
         (on-pick (plist-get actions :on-pick-filter))
         (on-close (plist-get actions :on-close-tags))
         (scope-row
          (lambda (label scope-val count row-ref)
            (let ((cur (equal cur-scope scope-val)))
              (etaf-node
               'flex
               (append
                (list :ref row-ref
                      :flex-direction 'row :align-items 'center
                      :width 'stretch :height '(lh 1)
                      :padding '((lh 0) (ch 2))
                      :background-color (when cur (zettel-color :accent-soft mode))
                      :color (zettel-color (if cur :accent :ink-1) mode)
                      :font-weight (if cur 'bold 'normal))
                (if cur
                    (list :role 'option :aria-selected t :tab-index 0
                          :on-press on-close)
                  (list :role 'option :tab-index 0 :pointer 'hand
                        :hover-style (list :background-color (zettel-color :hover mode))
                        :on-press (lambda ()
                                    (when on-pick (funcall on-pick scope-val))))))
               (list
                (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0))
                           (list (etaf-node 'text nil (list label))))
                (etaf-node 'box (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
                           (list (etaf-node 'text nil (list (format "%d" count)))))))))))
    (etaf-node
     'etaf-ui-dialog
     (list :open t
           :title "Filter Notes"
           :placement (plist-get (zettel-compute-layout
                                  (etaf-value (plist-get model :width))
                                  (etaf-value (plist-get model :height))
                                  (etaf-value (plist-get model :width-px))
                                  nil t
                                  (etaf-value (plist-get model :placement)))
                                 :placement)
           :backdrop-brightness zettel-backdrop-brightness
           :width '(ch 50)
           :compact t
           :close-label "Close"
           :on-close on-close)
     (list
      (etaf-node
       'column
       (list :width 'stretch :max-height '(lh 18) :overflow 'scroll :item-gap '(lh 0))
       (append
        (list
         (funcall scope-row "All Notes" 'all (plist-get summary :total)
                  'zettel-filter-all)
         (funcall scope-row "Pinned" 'pinned (plist-get summary :pinned)
                  'zettel-filter-pinned)
         (funcall scope-row "Untagged" 'untagged (plist-get summary :untagged)
                  'zettel-filter-untagged)
         (funcall scope-row "Trash" 'trash (plist-get summary :trash)
                  'zettel-filter-trash)
         (etaf-node 'box (list :height '(lh 1)) nil))
        (if (null tags)
            (list (etaf-node 'box
                             (list :padding '((lh 0) (ch 2))
                                   :color (zettel-color :ink-3 mode))
                             (list (etaf-node 'text nil
                                              (list "No #tags yet — write #topic inside any note.")))))
          (mapcar
           (lambda (row)
             (let* ((tg (plist-get row :tag))
                    (cnt (plist-get row :count))
                    (depth (plist-get row :depth))
                    (indent (make-string (* depth 2) ?\s))
                    (tref (intern (concat "zettel-filter-tag-" tg))))
               (funcall scope-row (concat indent tg) tg cnt tref)))
           tags))))))))

(defun zettel-views--footer (model layout summary mode)
  "Render the calm 1-row shortcut hint bar above Emacs's native mode-line."
  (let* ((cur-view (etaf-value (plist-get model :view)))
         (editing-p (etaf-value (plist-get model :editing-id)))
         (scope (etaf-value (plist-get model :filter)))
         (cols (plist-get layout :cols))
         (msg (etaf-value (plist-get model :status-msg)))
         (hints
          (cond
           ((or editing-p (eq cur-view 'new))
            "C-c C-c save  ·  M-TAB complete #tag / [[note]]  ·  P placement  ·  C-c C-k / Esc cancel")
           ((eq scope 'trash)
            "Click note or R to restore  ·  d delete permanently  ·  u undo")
           ((eq cur-view 'detail)
            "Click text or e to edit  ·  w copy [[link]]  ·  o Emacs .md  ·  P placement  ·  [ step back  ·  Esc / C-g close")
           (t
            "Click card or RET to open  ·  hjkl / arrows move  ·  n new  ·  t filter  ·  w copy [[link]]  ·  . actions  ·  P placement"))))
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
                                  (list (zettel-views-clip hints (- cols 26))))))
      (etaf-node 'box
                 (list :flex-shrink 0
                       :color (zettel-color (if msg :accent :ink-3) mode))
                 (list (etaf-node 'text nil
                                  (list (if (and msg (not (string-empty-p msg)))
                                            (zettel-views-clip msg 30)
                                          (format "%d notes"
                                                  (plist-get summary :total)))))))))))

(defun zettel-views--panel (model layout mode actions)
  "Render the compact floating `etaf-posframe' Quick Capture panel (`C-c e c')."
  (let* ((cols (plist-get layout :cols))
         (rows (plist-get layout :rows)))
    (etaf-node
     'column
     (list :width 'stretch :height (list 'lh rows)
           :box-sizing 'border-box :overflow 'hidden
           :background-color (zettel-color :card mode))
     (list
      (zettel-views-new-card-sheet
       model cols rows mode actions t)))))

(etaf-define-component zettel-topbar-pane (&key model actions)
  "Isolated topbar component immune to `:selected-id' and `:placement' updates."
  :bindings
  ((has-query-ref
    (let ((sref (plist-get model :search)))
      (etaf-computed
       (lambda () (not (string-empty-p (or (etaf-value sref) ""))))))))
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (layout (zettel-compute-layout
                  (etaf-value (plist-get model :width))
                  (etaf-value (plist-get model :height))
                  (etaf-value (plist-get model :width-px))
                  nil
                  (etaf-value (plist-get model :sidebar-open)))))
    (zettel-views--topbar
     model layout (etaf-value has-query-ref) mode actions)))

(etaf-define-component zettel-sidebar-pane (&key model actions)
  "Isolated left `#tag' sidebar immune to card navigation and modal opens."
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (layout (zettel-compute-layout
                  (etaf-value (plist-get model :width))
                  (etaf-value (plist-get model :height))
                  (etaf-value (plist-get model :width-px))
                  nil
                  (etaf-value (plist-get model :sidebar-open)))))
    (if (plist-get layout :sidebar-p)
        (zettel-views--sidebar
         model layout (zettel-model-tag-tree model) mode actions)
      (etaf-node 'fragment nil nil))))

(etaf-define-component zettel-wall-pane (&key model actions)
  "Isolated Card Wall container immune to `:selected-id' and modal opens."
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (layout (zettel-compute-layout
                  (etaf-value (plist-get model :width))
                  (etaf-value (plist-get model :height))
                  (etaf-value (plist-get model :width-px))
                  nil
                  (etaf-value (plist-get model :sidebar-open)))))
    (zettel-views--wall model layout mode actions)))

(etaf-define-component zettel-footer-pane (&key model)
  "Isolated 1-row footer hint bar."
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (layout (zettel-compute-layout
                  (etaf-value (plist-get model :width))
                  (etaf-value (plist-get model :height))
                  (etaf-value (plist-get model :width-px))
                  nil t)))
    (zettel-views--footer
     model layout (zettel-model-tag-tree model) mode)))

(etaf-define-component zettel-overlay-pane (&key model actions)
  "Isolated overlay host mounting 5-way Note Sheet and Filter dialog."
  :render
  (let* ((cur-view (etaf-value (plist-get model :view)))
         (overlay (etaf-value (plist-get model :overlay)))
         (need-sheet (memq cur-view '(detail new)))
         (need-tags (eq overlay 'tags)))
    (if (not (or need-sheet need-tags))
        (etaf-node 'fragment nil nil)
      (let* ((mode (etaf-value (plist-get model :theme-mode)))
             (layout (zettel-compute-layout
                      (etaf-value (plist-get model :width))
                      (etaf-value (plist-get model :height))
                      (etaf-value (plist-get model :width-px))
                      nil
                      (etaf-value (plist-get model :sidebar-open))
                      (etaf-value (plist-get model :placement)))))
        (etaf-node
         'fragment nil
         (delq
          nil
          (list
           (when need-sheet
             (zettel-views--sheet model layout mode actions))
           (when need-tags
             (zettel-views--tags-modal
              model (zettel-model-tag-tree model) mode actions)))))))))

(defconst zettel-help-notes
  (list
   "Card Wall & Panes: pure 3-column flat grid (`PINNED' above `OTHERS') alongside a collapsible left `#tag' sidebar (`\\' toggles sidebar, `Tab' / `S-Tab' switches between Sidebar and Card Wall, `1..4' switches scopes, `t' opens tag filter, `/' searches)."
   "5-Way Note Sheet (`zettel-sheet-placement', cycled live with `P'): opens docked to `right' (default), `bottom', `top', `left' or `center' with gentle customizable backdrop dimming (`zettel-backdrop-brightness' / `etaf-ui-modal-backdrop-brightness')."
   "Natural Actions & Native Keymaps: `n' writes on borderless paper (`C-c C-c' saves), `e' edits inline, `w' copies `[[Note Title]]', `.' opens the mnemonic action menu, `M-f' shows spatial jump labels, and `zettel-wall-map' / `zettel-sheet-map' work natively with `C-h k' and `keymap-set'.")
  "Usage notes displayed in ETAF's native `?' help modal.")

(defvar zettel--buffer-model)

(etaf-define-component zettel-shell (&key model actions)
  "Render the reactive `zettel' workspace shell with isolated sub-panes."
  :setup
  (progn
    (when-let* ((rt (etaf-current-runtime))
                (buf (etaf-runtime-buffer rt)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq-local zettel--buffer-model model))))
    (etaf-theme-provide (zettel-theme (plist-get model :theme-mode))))
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (cols (etaf-value (plist-get model :width)))
         (w-px (etaf-value (plist-get model :width-px)))
         (rows (etaf-value (plist-get model :height)))
         (panel-p (plist-get model :panel-p))
         (has-wall-filter-p
          (or (not (string-empty-p (or (etaf-value (plist-get model :search)) "")))
              (not (memq (etaf-value (plist-get model :filter)) '(nil all)))))
         (layout (zettel-compute-layout cols rows w-px panel-p t)))
    (etaf-node
     'column
     (list :width (list 'px (plist-get layout :width-px))
           :height (list 'lh (plist-get layout :rows))
           :box-sizing 'border-box
           :overflow 'hidden
           :background-color (zettel-color :desk mode)
           :color (zettel-color :ink-1 mode)
           :keymap 'zettel-wall-map
           :help zettel-help-notes
           :on-direction (plist-get actions :on-direction)
           :on-dismiss (when has-wall-filter-p
                         (plist-get actions :on-dismiss)))
     (if (plist-get layout :panel-p)
         (list (zettel-views--panel model layout mode actions))
       (list
        (etaf-node 'zettel-topbar-pane
                   (list :key 'topbar :model model :actions actions)
                   nil)
        (etaf-node
         'flex
         (list :key 'main-row
               :flex-direction 'row :align-items 'stretch
               :width 'stretch :height (list 'lh (plist-get layout :body-rows))
               :overflow 'hidden)
         (list
          (etaf-node 'zettel-sidebar-pane
                     (list :key 'sidebar :model model :actions actions)
                     nil)
          (etaf-node 'zettel-wall-pane
                     (list :key 'wall :model model :actions actions)
                     nil)))
        (etaf-node 'zettel-footer-pane
                   (list :key 'footer :model model)
                   nil)
        (etaf-node 'zettel-overlay-pane
                   (list :key 'overlays :model model :actions actions)
                   nil))))))

(defun zettel-views-root (model actions)
  "Build the mountable reactive root View for `zettel' session MODEL."
  (etaf-view (zettel-shell :model model :actions actions)))

(provide 'zettel-views)
;;; zettel-views.el ends here
