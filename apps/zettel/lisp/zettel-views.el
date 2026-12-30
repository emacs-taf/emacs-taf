;;; zettel-views.el --- Flat/Grouped 3-Column Card Wall & Workspace Shell -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Composes the `zettel' Card Wall and reactive workspace shell:
;;   - 3-Column Paper Card Wall (`wall' pane): flat `PINNED' / `OTHERS' grid or
;;     collapsible folder-group / `#tag' sections (`G'), with automatic
;;     `etaf-ui-virtual-list' virtualization when visual rows exceed 20.
;;   - Universal 5-Way Note Sheet (`etaf-ui-drawer' at `zettel-sheet-placement')
;;     reading preloaded `:detail-ctx' with zero SQLite or file I/O in render.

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
(require 'zettel-views-peek)
(require 'zettel-views-chrome)

(defun zettel-views--render-one-card-row
    (row-cards row-key model layout inbound active-scope mode actions
               &optional bottom-gap-p hide-group-p)
  "Render one horizontal flex row of reactive `zettel-card-item' leaves."
  (let* ((card-px (plist-get layout :card-px))
         (card-cols (plist-get layout :card-cols))
         (max-body-lines (plist-get layout :max-body-lines))
         (gap-ch (plist-get layout :gap-ch))
         (row-excerpts
          (mapcar (lambda (c)
                    (zettel-model-card-excerpts model c max-body-lines card-cols))
                  row-cards))
         (row-body-lines
          (max 2 (apply #'max 2 (mapcar #'length row-excerpts))))
         (row-nodes
          (cl-mapcar
           (lambda (c ex)
             (let ((cid (plist-get c :id)))
               (etaf-node 'zettel-card-item
                          (list :key (concat "card-" cid)
                                :model model :card c :excerpts ex
                                :card-px card-px :card-cols card-cols
                                :row-body-lines row-body-lines
                                :inbound-cnt (length (gethash cid inbound))
                                :active-scope active-scope
                                :hide-group-p hide-group-p
                                :mode mode :actions actions)
                          nil)))
           row-cards row-excerpts)))
    (etaf-node
     'flex
     (append
      (list :key row-key
            :flex-direction 'row :align-items 'flex-start
            :width 'stretch :flex-shrink 0
            :gap (list '(lh 0) (list 'ch gap-ch)))
      (when bottom-gap-p (list :padding-bottom '(lh 1))))
     row-nodes)))

(defun zettel-views--render-card-rows
    (rows-of-cards zone-key model layout inbound active-scope mode actions
                   &optional hide-group-p)
  "Render keyed flex rows of reactive `zettel-card-item' leaves."
  (let ((row-idx 0))
    (mapcar
     (lambda (row-cards)
       (setq row-idx (1+ row-idx))
       (zettel-views--render-one-card-row
        row-cards (format "%s-row-%d" zone-key row-idx)
        model layout inbound active-scope mode actions nil hide-group-p))
     rows-of-cards)))

(defun zettel-views--section-label (text mode &optional bottom-gap-p)
  "Render a subtle uppercase section label (`PINNED' / `OTHERS')."
  (etaf-node 'box
             (list :key (concat "sec-" text)
                   :width 'stretch
                   :height (if bottom-gap-p '(lh 2) '(lh 1))
                   :flex-shrink 0
                   :font-weight 'bold :color (zettel-color :ink-3 mode))
             (list (etaf-node 'text nil (list text)))))

(defun zettel-views--build-virtual-wall-items (sections-plist)
  "Build virtualized wall items list and card-id -> row-key lookup table."
  (let ((items nil)
        (id-to-row (make-hash-table :test #'equal)))
    (if (plist-get sections-plist :grouped-p)
        (dolist (sec (plist-get sections-plist :sections))
          (let* ((skey (plist-get sec :key))
                 (hide-grp (and (eq (plist-get sec :kind) 'group)
                                (plist-get sec :group)
                                t))
                 (ridx 0))
            (push (list :key (concat "sec-" skey)
                        :kind 'grouped-section
                        :sec sec)
                  items)
            (dolist (rc (plist-get sec :rows))
              (setq ridx (1+ ridx))
              (let ((rk (format "%s-row-%d" skey ridx)))
                (dolist (c rc) (puthash (plist-get c :id) rk id-to-row))
                (push (list :key rk :kind 'row :cards rc
                            :hide-group-p hide-grp)
                      items)))))
      (let ((pinned-rows (plist-get sections-plist :pinned-rows))
            (other-rows (plist-get sections-plist :other-rows))
            (two-zone-p (plist-get sections-plist :two-zone-p))
            (pidx 0)
            (oidx 0))
        (when pinned-rows
          (when two-zone-p
            (push (list :key "sec-PINNED" :kind 'section :label "PINNED")
                  items))
          (dolist (rc pinned-rows)
            (setq pidx (1+ pidx))
            (let ((rk (format "pinned-row-%d" pidx)))
              (dolist (c rc) (puthash (plist-get c :id) rk id-to-row))
              (push (list :key rk :kind 'row :cards rc) items))))
        (when other-rows
          (when two-zone-p
            (push (list :key "sec-OTHERS" :kind 'section :label "OTHERS")
                  items))
          (dolist (rc other-rows)
            (setq oidx (1+ oidx))
            (let ((rk (format "others-row-%d" oidx)))
              (dolist (c rc) (puthash (plist-get c :id) rk id-to-row))
              (push (list :key rk :kind 'row :cards rc) items))))))
    (cons (nreverse items) id-to-row)))

(etaf-define-component zettel-wall-vlist
    (&key model items id-to-row est-h vlist-h render-item)
  "Virtualized Card Wall wrapper computing `:selected-key' in `:bindings'."
  :bindings
  ((tbl-box (list id-to-row))
   (sel-row-key
    (let ((sref (plist-get model :selected-id)))
      (etaf-computed
       (lambda ()
         (let ((tbl (car tbl-box)))
           (and (hash-table-p tbl)
                (gethash (etaf-value sref) tbl))))))))
  :render
  (progn
    (setcar tbl-box id-to-row)
    (etaf-view
     (etaf-ui-virtual-list
      :ref 'zettel-wall-vlist
      :label "Card Wall"
      :items items
      :item-key (lambda (it) (plist-get it :key))
      :estimate-height est-h
      :overscan 2
      :height (list 'lh (max 6 vlist-h))
      :selected-key sel-row-key
      :render-item render-item))))

(defun zettel-views--wall-virtual-list
    (sections-plist vlist-h model layout inbound scope mode actions)
  "Render large Card Wall (> 20 visual rows) via `zettel-wall-vlist'."
  (let* ((built (zettel-views--build-virtual-wall-items sections-plist))
         (vitems (car built))
         (id-to-row (cdr built))
         (est-h (+ (plist-get layout :max-body-lines) 7))
         (render-fn
          (lambda (it _idx _sel-p)
            (pcase (plist-get it :kind)
              ('section
               (zettel-views--section-label (plist-get it :label) mode t))
              ('grouped-section
               (zettel-views-wall-section-header
                (plist-get it :sec) mode actions t))
              (_
               (zettel-views--render-one-card-row
                (plist-get it :cards) (plist-get it :key)
                model layout inbound scope mode actions
                t (plist-get it :hide-group-p)))))))
    (etaf-node
     'zettel-wall-vlist
     (list :key 'wall-vlist
           :model model
           :items vitems
           :id-to-row id-to-row
           :est-h est-h
           :vlist-h vlist-h
           :render-item render-fn)
     nil)))

(defun zettel-views--text-link (label ref-sym color hover-color on-press)
  "Render a single-line borderless text action link without button background."
  (etaf-node 'box
             (list :ref ref-sym :flex-shrink 0 :height '(lh 1)
                   :color color :role 'button :tab-index 0 :pointer 'hand
                   :hover-style (list :color hover-color)
                   :on-press on-press)
             (list (etaf-node 'text nil (list label)))))

(defun zettel-views--wall-group-banner (group-path count hidden-p mode actions)
  "Render 1-lh group header with `+ New', `Rename', `Hide/Show in All', `Delete'."
  (let ((on-new (plist-get actions :on-open-new))
        (on-ren (plist-get actions :on-rename-group))
        (on-hid (plist-get actions :on-toggle-group-hidden))
        (on-del (plist-get actions :on-delete-group)))
    (etaf-node
     'flex
     (list :key 'group-banner :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 2)))
     (list
      (etaf-node
       'box
       (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
             :height '(lh 1) :wrap-mode 'none :overflow 'hidden
             :color (zettel-color :ink-3 mode))
       (list (etaf-node 'text nil
                        (list (format "GROUP: %s/  ·  %d %s%s"
                                      group-path count
                                      (if (= count 1) "note" "notes")
                                      (if hidden-p
                                          "  ·  hidden in All Notes"
                                        ""))))))
      (zettel-views--text-link
       "+ New" 'zettel-btn-grp-new
       (zettel-color :ink-2 mode) (zettel-color :accent mode) on-new)
      (zettel-views--text-link
       "Rename" 'zettel-btn-grp-rename
       (zettel-color :ink-2 mode) (zettel-color :accent mode)
       (lambda () (when on-ren (funcall on-ren group-path))))
      (zettel-views--text-link
       (if hidden-p "Show in All" "Hide in All") 'zettel-btn-grp-hide
       (zettel-color (if hidden-p :accent :ink-2) mode)
       (zettel-color :accent mode)
       (lambda () (when on-hid (funcall on-hid group-path))))
      (zettel-views--text-link
       "Delete" 'zettel-btn-grp-delete
       (zettel-color :danger mode) (zettel-color :ink-1 mode)
       (lambda () (when on-del (funcall on-del group-path))))))))

(defun zettel-views--wall-tag-banner (tag-str count mode actions)
  "Render 1-lh `#tag' context header with `+ New', `Rename', and `Remove'."
  (let ((on-new (plist-get actions :on-open-new))
        (on-ren (plist-get actions :on-rename-tag))
        (on-del (plist-get actions :on-delete-tag)))
    (etaf-node
     'flex
     (list :key 'tag-banner :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 2)))
     (list
      (etaf-node
       'box
       (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
             :height '(lh 1) :wrap-mode 'none :overflow 'hidden
             :color (zettel-color :ink-3 mode))
       (list (etaf-node 'text nil
                        (list (format "TAG: %s  ·  %d %s"
                                      tag-str count
                                      (if (= count 1) "note" "notes"))))))
      (zettel-views--text-link
       "+ New" 'zettel-btn-tag-new
       (zettel-color :ink-2 mode) (zettel-color :accent mode) on-new)
      (zettel-views--text-link
       "Rename" 'zettel-btn-tag-rename
       (zettel-color :ink-2 mode) (zettel-color :accent mode)
       (lambda () (when on-ren (funcall on-ren tag-str))))
      (zettel-views--text-link
       "Remove" 'zettel-btn-tag-delete
       (zettel-color :danger mode) (zettel-color :ink-1 mode)
       (lambda () (when on-del (funcall on-del tag-str))))))))

(defun zettel-views--wall-trash-banner (count mode actions)
  "Render Trash scope banner with restore/delete hint, Empty Trash, and back."
  (etaf-node
   'flex
   (list :key 'trash-banner :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2)))
   (delq
    nil
    (list
     (etaf-node
      'box
      (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
            :height '(lh 1) :wrap-mode 'none :overflow 'hidden
            :font-weight 'bold :color (zettel-color :warn mode))
      (list (etaf-node
             'text nil
             (list (format "Trash (%d archived  ·  click or R restore, d delete)"
                           count)))))
     (when (> count 0)
       (zettel-views-action-pill
        "Empty Trash  E" (zettel-color :pill mode) (zettel-color :danger mode)
        (plist-get actions :on-empty-trash)
        nil (zettel-color :hover mode) 'zettel-btn-empty-trash))
     (zettel-views-action-pill
      "← All Notes" (zettel-color :pill mode) (zettel-color :ink-1 mode)
      (plist-get actions :on-clear-filter)
      nil (zettel-color :hover mode) 'zettel-btn-trash-all)))))

(etaf-define-component zettel-batch-bar-pane (&key model actions)
  "Isolated 1-lh multi-select batch toolbar (hidden when 0 notes are marked)."
  :render
  (let* ((marked (etaf-value (plist-get model :marked-ids)))
         (cnt (length marked)))
    (if (= cnt 0)
        (etaf-node 'fragment nil nil)
      (let ((mode (etaf-value (plist-get model :theme-mode)))
            (trash-p (eq (etaf-value (plist-get model :filter)) 'trash)))
        (etaf-node
         'flex
         (list :key 'batch-banner :flex-direction 'row :align-items 'center
               :width 'stretch :height '(lh 1) :flex-shrink 0
               :gap '((lh 0) (ch 1)))
         (delq
          nil
          (list
           (etaf-node 'box
                      (list :flex-shrink 0 :font-weight 'bold
                            :color (zettel-color :accent mode))
                      (list (etaf-node 'text nil
                                       (list (format "%d selected" cnt)))))
           (unless trash-p
             (zettel-views-action-pill
              "Move m" (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-move-group)))
                  (funcall fn)))
              nil (zettel-color :hover mode) 'zettel-btn-batch-move))
           (unless trash-p
             (zettel-views-action-pill
              "Tag #" (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-tag-card)))
                  (funcall fn)))
              nil (zettel-color :hover mode) 'zettel-btn-batch-tag))
           (unless trash-p
             (zettel-views-action-pill
              "Pin p" (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-toggle-pin)))
                  (funcall fn nil)))
              nil (zettel-color :hover mode) 'zettel-btn-batch-pin))
           (when (and (not trash-p) (>= cnt 2))
             (zettel-views-action-pill
              "Merge M" (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (plist-get actions :on-merge-cards)
              nil (zettel-color :hover mode) 'zettel-btn-batch-merge))
           (unless trash-p
             (zettel-views-action-pill
              "Compile W" (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (plist-get actions :on-compile-notes)
              nil (zettel-color :hover mode) 'zettel-btn-batch-compile))
           (when trash-p
             (zettel-views-action-pill
              "Restore R" (zettel-color :accent-soft mode)
              (zettel-color :accent mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-restore-card)))
                  (funcall fn nil)))
              t (zettel-color :hover mode) 'zettel-btn-batch-restore))
           (zettel-views-action-pill
            (if trash-p "Delete d" "Trash d")
            (zettel-color :pill mode) (zettel-color :danger mode)
            (lambda ()
              (when-let* ((fn (plist-get actions :on-archive)))
                (funcall fn nil)))
            nil (zettel-color :hover mode) 'zettel-btn-batch-trash)
           (zettel-views-action-pill
            "Clear U" (zettel-color :pill mode) (zettel-color :ink-3 mode)
            (plist-get actions :on-clear-marks)
            nil (zettel-color :hover mode) 'zettel-btn-batch-clear))))))))

(defun zettel-views--wall-empty (trash-p grp-path actions)
  "Render empty-state card wall notice for TRASH-P or GRP-PATH."
  (let ((title (cond
                (trash-p "Trash is empty")
                (grp-path (format "Group %s/ is empty" grp-path))
                (t "No matching notes")))
        (desc (cond
               (trash-p
                "Moved-to-trash notes appear here before permanent removal.")
               (grp-path
                (format "Click `+ New n' (or press `n') to write directly in %s/."
                        grp-path))
               (t
                "Click `+ New n' in the top-right bar (or press `n') to write a note."))))
    (list
     (etaf-node
      'box (list :key 'empty-wall :width 'stretch :padding '((lh 2) (ch 2)))
      (list
       (etaf-view
        (etaf-ui-empty
         :title title
         :description desc
         :action-label (if trash-p "Show All Notes" "+ New Note  n")
         :on-action (if trash-p
                        (plist-get actions :on-clear-filter)
                      (plist-get actions :on-open-new)))))))))

(defun zettel-views--wall (model layout mode actions)
  "Render flat or grouped 2D Card Wall (virtualized when large)."
  (let* ((grid-cols (plist-get layout :grid-cols))
         (sections (zettel-model-wall-sections model grid-cols))
         (vis (plist-get sections :vis))
         (grouped-p (plist-get sections :grouped-p))
         (sec-list (plist-get sections :sections))
         (two-zone-p (plist-get sections :two-zone-p))
         (pinned-rows (plist-get sections :pinned-rows))
         (other-rows (plist-get sections :other-rows))
         (visual-rows (plist-get sections :visual-rows))
         (virtual-p (> (+ (length visual-rows) (length sec-list)) 20))
         (scope (etaf-value (plist-get model :filter)))
         (trash-p (eq scope 'trash))
         (grp-path (zettel-group-scope-path scope))
         (tag-scope (and (stringp scope) (string-prefix-p "#" scope) scope))
         (has-banner-p (or trash-p grp-path tag-scope))
         (inbound (zettel-model--inbound-map model))
         (body-rows (plist-get layout :body-rows))
         (first-card (caar visual-rows))
         (enter-ref
          (cond
           ((null vis) nil)
           (virtual-p 'zettel-wall-vlist)
           (first-card (intern (concat "zettel-wall-" (plist-get first-card :id))))
           (sec-list (intern (concat "zettel-sec-" (plist-get (car sec-list) :key)))))))
    (etaf-node
     'column
     (list :key 'zettel-view-wall
           :width (list 'px (plist-get layout :canvas-px))
           :height (list 'lh body-rows)
           :flex-shrink 0 :box-sizing 'border-box
           :overflow (if virtual-p 'hidden 'scroll)
           :padding (list '(lh 1) (list 'ch (plist-get layout :outer-pad)))
           :item-gap '(lh 1)
           :background-color (zettel-color :desk mode)
           :pane (list :id 'wall :label "Card Wall" :enter enter-ref))
     (append
      (list (etaf-node 'zettel-batch-bar-pane
                       (list :key 'batch-bar :model model :actions actions)
                       nil))
      (when trash-p
        (list (zettel-views--wall-trash-banner (length vis) mode actions)))
      (when grp-path
        (let ((grp-hid (zettel-group-hidden-p
                        grp-path
                        (etaf-value (plist-get model :hidden-groups)))))
          (list (zettel-views--wall-group-banner
                 grp-path (length vis) grp-hid mode actions))))
      (when tag-scope
        (list (zettel-views--wall-tag-banner tag-scope (length vis) mode actions)))
      (cond
       ((null vis)
        (zettel-views--wall-empty trash-p grp-path actions))
       (virtual-p
        (list (zettel-views--wall-virtual-list
               sections (- body-rows (if has-banner-p 4 2))
               model layout inbound scope mode actions)))
       (grouped-p
        (cl-mapcan
         (lambda (sec)
           (let ((hide-grp (and (eq (plist-get sec :kind) 'group)
                                (plist-get sec :group) t)))
             (cons (zettel-views-wall-section-header sec mode actions)
                   (zettel-views--render-card-rows
                    (plist-get sec :rows) (plist-get sec :key)
                    model layout inbound scope mode actions hide-grp))))
         sec-list))
       (t
        (append
         (when pinned-rows
           (append
            (when two-zone-p (list (zettel-views--section-label "PINNED" mode)))
            (zettel-views--render-card-rows
             pinned-rows "pinned" model layout inbound scope mode actions)))
         (when other-rows
           (append
            (when two-zone-p (list (zettel-views--section-label "OTHERS" mode)))
            (zettel-views--render-card-rows
             other-rows "others" model layout inbound scope mode actions))))))))))

(defun zettel-views--sheet (model layout mode actions)
  "Render 5-way `etaf-ui-drawer' Note Sheet reading preloaded `:detail-ctx'."
  (let* ((cur-view (etaf-value (plist-get model :view)))
         (placement (plist-get layout :placement))
         (sheet-cols (plist-get layout :sheet-cols))
         (sheet-rows (plist-get layout :sheet-rows))
         (new-p (eq cur-view 'new))
         (on-close (if new-p
                       (plist-get actions :on-cancel-new)
                     (plist-get actions :on-go-wall)))
         (ctx (and (not new-p)
                   (etaf-value (plist-get model :detail-ctx)))))
    (when (or new-p (plist-get ctx :card))
      (etaf-node
       'etaf-ui-drawer
       (list :open t :title nil :placement placement
             :width (if (memq placement '(top bottom))
                        '(% 100)
                      (list 'ch sheet-cols))
             :height (list 'lh sheet-rows)
             :compact t :close-label nil
             :backdrop-brightness zettel-backdrop-brightness
             :keymap 'zettel-sheet-map
             :on-close on-close)
       (list
        (if new-p
            (zettel-views-new-card-sheet
             model sheet-cols sheet-rows mode actions)
          (zettel-views-peek-content
           model ctx sheet-cols sheet-rows mode actions)))))))

(defun zettel-views--panel (model layout mode actions)
  "Render the compact floating `etaf-posframe' Quick Capture panel (`C-c e c')."
  (let ((cols (plist-get layout :cols))
        (rows (plist-get layout :rows)))
    (etaf-node
     'column
     (list :width 'stretch :height (list 'lh rows)
           :box-sizing 'border-box :overflow 'hidden
           :background-color (zettel-color :card mode))
     (list (zettel-views-new-card-sheet model cols rows mode actions t)))))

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
                  nil (etaf-value (plist-get model :sidebar-open)))))
    (zettel-views-topbar model layout (etaf-value has-query-ref) mode actions)))

(etaf-define-component zettel-sidebar-pane (&key model actions)
  "Isolated left `#tag' sidebar immune to card navigation and modal opens."
  :render
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (layout (zettel-compute-layout
                  (etaf-value (plist-get model :width))
                  (etaf-value (plist-get model :height))
                  (etaf-value (plist-get model :width-px))
                  nil (etaf-value (plist-get model :sidebar-open)))))
    (if (plist-get layout :sidebar-p)
        (zettel-views-sidebar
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
                  nil (etaf-value (plist-get model :sidebar-open)))))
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
    (zettel-views-footer model layout (zettel-model-tag-tree model) mode)))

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
             (zettel-views-tags-modal
              model (zettel-model-tag-tree model)
              (plist-get layout :placement) mode actions)))))))))

(defconst zettel-help-notes
  (list
   "Card Wall, Groups & Tags: 3-column paper grid alongside a collapsible left `GROUPS' & `TAGS' sidebar (`\\' toggles sidebar, `Tab' / `S-Tab' switches panes, `G' cycles Card Wall grouping across Off / Folder / `#tag' with collapsible section headers, `m' moves a card into a folder group, `1..4' switches scopes, `/' searches)."
   "5-Way Note Sheet (`zettel-sheet-placement', cycled live with `P'): opens docked to `right' (default), `bottom', `top', `left' or `center' with gentle customizable backdrop dimming (`zettel-backdrop-brightness' / `etaf-ui-modal-backdrop-brightness')."
   "Natural Actions & Native Keymaps: `n' writes on borderless paper (inheriting the active group or `#tag'; `C-c C-c' saves), `e' edits inline, `w' copies `[[Note Title]]', `.' opens the mnemonic action menu, and `zettel-keys' / `zettel-wall-map' / `zettel-sheet-map' customize bindings.")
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
          (or (etaf-value (plist-get model :marked-ids))
              (not (string-empty-p (or (etaf-value (plist-get model :search)) "")))
              (not (memq (etaf-value (plist-get model :filter)) '(nil all)))))
         (layout (zettel-compute-layout cols rows w-px panel-p t)))
    (etaf-node
     'column
     (list :width (list 'px (plist-get layout :width-px))
           :height (list 'lh (plist-get layout :rows))
           :box-sizing 'border-box :overflow 'hidden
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
                   (list :key 'topbar :model model :actions actions) nil)
        (etaf-node
         'flex
         (list :key 'main-row :flex-direction 'row :align-items 'stretch
               :width 'stretch :height (list 'lh (plist-get layout :body-rows))
               :overflow 'hidden)
         (list
          (etaf-node 'zettel-sidebar-pane
                     (list :key 'sidebar :model model :actions actions) nil)
          (etaf-node 'zettel-wall-pane
                     (list :key 'wall :model model :actions actions) nil)))
        (etaf-node 'zettel-footer-pane
                   (list :key 'footer :model model) nil)
        (etaf-node 'zettel-overlay-pane
                   (list :key 'overlays :model model :actions actions) nil))))))

(defun zettel-views-root (model actions)
  "Build the mountable reactive root View for `zettel' session MODEL."
  (etaf-view (zettel-shell :model model :actions actions)))

(provide 'zettel-views)
;;; zettel-views.el ends here
