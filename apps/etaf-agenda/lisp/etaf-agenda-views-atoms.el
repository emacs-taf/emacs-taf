;;; etaf-agenda-views-atoms.el --- Shared visual atoms and keyed rows of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared low-level visual building blocks for `etaf-agenda' pages and rails:
;; semantic pills, strict 1:1 square tiles, horizontal hairlines, segmented
;; selectors, progress bars, section headers, aligned inline capture rows and
;; fine-grained keyed entry rows.
;;
;; `etaf-agenda-entry-row' subscribes locally to `(equal selected id)' and
;; `(equal editing id)' via `etaf-computed' with `:test #'eq', so stepping
;; through long lists with `j'/`k' only re-renders the two affected rows.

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
(require 'etaf-agenda-parse)
(require 'etaf-agenda-query)
(require 'etaf-agenda-model)

;;; ---------------------------------------------------------------------------
;;; Shared visual helpers
;;; ---------------------------------------------------------------------------

(defconst etaf-agenda-views--row-pad '((lh 0) (ch 1) (lh 0) (ch 0))
  "Single source of truth for horizontal padding of banners, headers and rows.
Left edge is always Col 0; right edge reserves 1ch inside the hairline.")

(defun etaf-agenda-views--border (role)
  "Return a 1px solid border declaration using theme ROLE."
  (list '(px 1) 'solid (etaf-agenda-color role)))

(defun etaf-agenda-views--hover ()
  "Return hover declarations for unselected interactive surfaces."
  (list :background-color (etaf-agenda-color :hover)))

(defun etaf-agenda-views--hover-text (&optional role)
  "Return foreground-only hover declarations for lightweight inline text links."
  (list :color (etaf-agenda-color (or role :accent))))

(defun etaf-agenda-views--heat-color (count)
  "Return 4-level heatmap colour for daily completion COUNT."
  (cond ((or (null count) (<= count 0)) (etaf-agenda-color :heat0))
        ((= count 1) (etaf-agenda-color :heat1))
        ((= count 2) (etaf-agenda-color :heat2))
        (t (etaf-agenda-color :heat3))))

;;; ---------------------------------------------------------------------------
;;; Visual atoms
;;; ---------------------------------------------------------------------------

(etaf-define-component etaf-agenda-pill (&key text fg bg border bold trim)
  "Render a compact 1-line semantic badge pill.
When BG is filled without an outer BORDER, a 1px top/bottom TRIM matching the
containing row background prevents pills on consecutive rows from welding."
  :render
  (let ((trim-edge (when (and bg (not border))
                     (list '(px 1) 'solid (or trim (etaf-agenda-color :bg))))))
    (etaf-view
     (box :flex-shrink 0 :height '(lh 1)
          :padding '((lh 0) (ch 1))
          :background-color bg
          :border (when border (list '(px 1) 'solid border))
          :border-top trim-edge
          :border-bottom trim-edge
          :font-weight (if bold 'bold 'normal)
          :color fg
       (text (expr (or text "")))))))

(etaf-define-component etaf-agenda-square-tile
    (&key filled color size cell-cols help on-press selected)
  "Render a strict 1:1 square tile using `etaf-ui-icon'.
FILLED non-nil paints `tile-filled'; nil paints `tile-outline'.  Never paints an
asymmetric outer cell background so selected habit rows stay crisp."
  :render
  (etaf-view
   (box :width (list 'ch (or cell-cols 2)) :flex-shrink 0 :height '(lh 1)
        :pointer (when on-press 'hand)
     (etaf-ui-icon :name (if filled 'tile-filled 'tile-outline)
                   :size (if selected (min 0.96 (+ (or size 0.82) 0.10)) (or size 0.82))
                   :color color
                   :min-width 1
                   :help-echo help
                   :on-press on-press))))

(etaf-define-component etaf-agenda-expand-row (&key group-key hidden total on-expand)
  "Render a quiet keyboard-reachable progressive expansion row (`▸ Show N more')."
  :render
  (let ((btn-ref (intern (format "agenda-expand-%s" group-key))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 1) (lh 0) (ch 0))
           :role 'button :tab-index 0 :pointer 'hand
           :ref btn-ref
           :number-item (list :label (etaf-agenda-tr "Expand %d more" hidden))
           :help-echo (etaf-agenda-tr "Click or press RET / ; to show more items")
           :on-press (lambda ()
                       (when on-expand
                         (funcall on-expand group-key total)))
       (box :width '(ch 2) :flex-shrink 0 :color (etaf-agenda-color :dim)
         (etaf-number-gutter :ref btn-ref :fallback " " :width 2))
       (box :flex-shrink 0 :color (etaf-agenda-color :accent)
            :hover-style (etaf-agenda-views--hover-text :ink)
         (text (expr (etaf-agenda-tr "▸ Show %d more" hidden))))
       (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 4) "")))))

(etaf-define-component etaf-agenda-hrule (&key pad color)
  "Render a single-line vertically centered horizontal hairline.
Constrains flex basis so it never inflates a parent container's intrinsic
width on narrow viewports."
  :render
  (etaf-view
   (flex :flex-direction 'row :width 'stretch :min-width '(ch 0) :height '(lh 1)
         :padding (list '(lh 0) (list 'ch (or pad 0)))
         :overflow 'hidden
     (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :height '(lh 1)
          :overflow 'hidden :wrap-mode 'none
          :color (etaf-agenda-color (or color :line-soft))
       (text (expr (make-string 240 ?─)))))))

(etaf-define-component etaf-agenda-segmented (&key value options on-change)
  "Render a clean borderless horizontal pill switcher."
  :render
  (etaf-view
   (flex :flex-direction 'row :align-items 'center :flex-shrink 0
         :gap '((lh 0) (ch 1))
         :role 'tablist :focus-group 'horizontal
     (expr
      (mapcar
       (lambda (option)
         (let* ((key (car option))
                (caption (cdr option))
                (selected (equal key value)))
           (etaf-view
            (box :flex-shrink 0 :height '(lh 1)
                 :padding '((lh 0) (ch 1))
                 :background-color (when selected (etaf-agenda-color :accent-soft))
                 :color (if selected (etaf-agenda-color :accent) (etaf-agenda-color :muted))
                 :font-weight (if selected 'bold 'normal)
                 :hover-style (unless selected (etaf-agenda-views--hover))
                 :role 'tab :aria-selected (and selected t) :tab-index 0
                 :pointer (unless selected 'hand)
                 :on-press (lambda ()
                             (when (and on-change (not selected))
                               (funcall on-change key)))
              (text (expr caption))))))
       options)))))

(etaf-define-component etaf-agenda-hbar (&key ratio width color track)
  "Render a crisp bold 1-line horizontal progress bar of WIDTH columns."
  :render
  (let* ((w (max 6 (or width 16)))
         (r (max 0.0 (min 1.0 (or ratio 0.0))))
         (filled (if (and (> r 0.0) (zerop (round (* w r))))
                     1
                   (round (* w r))))
         (empty (max 0 (- w filled))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width (list 'ch w) :height '(lh 1) :flex-shrink 0
       (box :if (> filled 0) :width (list 'ch filled) :height '(lh 1)
            :flex-shrink 0 :font-weight 'bold :color color
         (text (expr (make-string filled ?━))))
       (box :if (> empty 0) :width (list 'ch empty) :height '(lh 1)
            :flex-shrink 0 :font-weight 'bold
            :color (or track (etaf-agenda-color :bar-track))
         (text (expr (make-string empty ?━))))))))

(etaf-define-component etaf-agenda-section-head
    (&key title count badge-text accent hint on-hint action-label on-action)
  "Render a clean section header flush at Col 0."
  :render
  (let* ((accent-col (etaf-agenda-color (or accent :accent)))
         (soft-key (pcase accent
                     (:danger :danger-soft)
                     (:warning :warning-soft)
                     (:ok :ok-soft)
                     (:info :info-soft)
                     (:accent :accent-soft)
                     (_ :surface2)))
         (badge-fg (if (memq accent '(:danger :warning :ok :info :accent))
                       accent-col
                     (etaf-agenda-color :muted))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1)
           :padding '((lh 0) (ch 1) (lh 0) (ch 0))
       (box :flex-shrink 0 :font-weight 'bold
            :color (if (eq accent :danger) accent-col (etaf-agenda-color :ink))
         (text (expr title)))
       (box :width '(ch 1) :flex-shrink 0 "")
       (etaf-agenda-pill :text (or badge-text (number-to-string (or count 0)))
                         :fg badge-fg
                         :bg (etaf-agenda-color soft-key))
       (box :flex-grow 1 :flex-basis '(px 0) :min-width '(ch 1) "")
       (box :if hint :flex-shrink 0
            :tab-index (when on-hint 0)
            :color (etaf-agenda-color :dim)
            :pointer (when on-hint 'hand)
            :hover-style (when on-hint (etaf-agenda-views--hover-text :accent))
            :on-press on-hint
         (text (expr hint)))
       (box :if action-label :flex-shrink 0
            :padding (when hint '((lh 0) (ch 0) (lh 0) (ch 1)))
            :color (etaf-agenda-color :muted)
            :role 'button :tab-index 0 :pointer (when on-action 'hand)
            :hover-style (when on-action (etaf-agenda-views--hover-text :accent))
            :on-press on-action
         (text (expr action-label)))))))

;;; ---------------------------------------------------------------------------
;;; Inline capture & fine-grained entry row
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-views--inner-cols (model)
  "Return resolved inner column budget for MODEL's main workspace."
  (or (plist-get (etaf-agenda-layout-metrics
                  (etaf-value (plist-get model :width))
                  (etaf-value (plist-get model :height))
                  (etaf-value (plist-get model :sidebar-width))
                  (etaf-value (plist-get model :rail-width))
                  (and (etaf-value (plist-get model :inspector)) t)
                  (etaf-value (plist-get model :view)))
                 :inner-cols)
      80))

(etaf-define-component etaf-agenda-capture-summary (&key model day expanded trigger-p)
  "Render quiet borderless right-hand summary badges of chosen attributes."
  :render
  (let* ((eff (etaf-agenda-effective-draft model day))
         (today (etaf-agenda--today))
         (habit (plist-get eff :habit))
         (kind (or (plist-get eff :kind) "task"))
         (date (plist-get eff :date))
         (at (plist-get eff :at))
         (end (plist-get eff :end))
         (prio (plist-get eff :priority))
         (area-name (plist-get eff :area-name))
         (proj-name (plist-get eff :project-name))
         (stage-name (plist-get eff :stage-name))
         (tags (plist-get eff :tags))
         (rec (plist-get eff :recurrence))
         (dl (plist-get eff :deadline))
         (est (plist-get eff :estimate))
         (date-lbl (cond
                    (habit (etaf-agenda-tr "Habit %dd/wk ▾" habit))
                    ((null date) nil)
                    ((= date today) (when (and (not expanded) (not trigger-p))
                                      (etaf-agenda-tr "Today")))
                    ((= date (etaf-agenda--shift today 1)) (etaf-agenda-tr "Tomorrow"))
                    (t (etaf-agenda--short-date-label date))))
         (badges
          (delq nil
                (list
                 (and (not habit) (not (equal kind "task"))
                      (list (etaf-agenda-kind-label kind)
                            (if (equal kind "question") :warning :info)
                            (if (equal kind "question") :warning-soft :info-soft)))
                 (and habit (list (format "%dd/wk" habit) :ok :ok-soft))
                 (and (not habit) date (not (= date today))
                      (list date-lbl :accent :accent-soft))
                 (and at (list (etaf-agenda--time-range-label at end) :info :info-soft))
                 (and prio (list (format "P%d" prio)
                                 (pcase prio (1 :danger) (2 :warning) (_ :accent))
                                 (pcase prio (1 :danger-soft) (2 :warning-soft) (_ :surface2))))
                 (and area-name (list (etaf-agenda-clip-text area-name 10) :ok :ok-soft))
                 (and proj-name
                      (list (etaf-agenda-clip-text
                             (if stage-name
                                 (format "%s/%s" proj-name stage-name)
                               proj-name)
                             14)
                            :accent :accent-soft))
                 (and tags (list (mapconcat (lambda (tg) (concat "#" tg))
                                            (seq-take tags 2) " ")
                                 :accent :accent-soft))
                 (and est (list (format "~%s" (etaf-agenda--short-duration-label est))
                                :info :info-soft))
                 (and rec (list (etaf-agenda-recurrence-label rec) :info :info-soft))
                 (and dl (list (etaf-agenda-tr "Due %s" (etaf-agenda--short-date-label dl))
                               :warning :warning-soft))))))
    (etaf-view
     (flex :flex-direction 'row :align-items 'center :flex-shrink 0
           :gap '((lh 0) (ch 1))
       (expr
        (mapcar
         (lambda (b)
           (etaf-view
            (box :flex-shrink 0 :height '(lh 1) :padding '((lh 0) (ch 1))
                 :background-color (etaf-agenda-color (nth 2 b))
                 :color (etaf-agenda-color (nth 1 b))
                 :font-weight 'bold
              (text (expr (nth 0 b))))))
         badges))
       (box :if (not expanded) :flex-shrink 0 :color (etaf-agenda-color :dim)
         (text (expr (cond
                      (trigger-p
                       (if badges
                           (concat " ·  " (etaf-agenda-tr "Tab choose · Enter create"))
                         (etaf-agenda-tr "Tab choose · Enter create")))
                      ((and (null badges) date (= date today))
                       (format "%s  ·  %s"
                               (etaf-agenda-tr "Today")
                               (etaf-agenda-tr "Tab options")))
                      (badges
                       (concat " ·  " (etaf-agenda-tr "Tab options")))
                      (t
                       (etaf-agenda-tr "Tab options"))))))))))

(etaf-define-component etaf-agenda-capture-2d-row
    (&key model row-id day draft-actions)
  "Render one borderless 2D attribute row (`↑↓' switches row, `←→' chooses)."
  :render
  (let* ((active-row (etaf-value (plist-get model :draft-chip)))
         (active-p (eq active-row row-id))
         (spec (etaf-agenda-draft-chip-spec model row-id day))
         (opts (plist-get spec :options))
         (col-idx (if active-p
                      (mod (max 0 (or (etaf-value (plist-get model :draft-match-idx)) 0))
                           (max 1 (length opts)))
                    -1))
         (cjk-p (member (etaf-agenda-current-language) '("zh-CN" "ja")))
         (lbl-cols (if cjk-p 8 11))
         (chip-keys (plist-get draft-actions :chip-keys))
         (on-focus-fn (plist-get draft-actions :on-chip-focus))
         (on-opt (plist-get draft-actions :on-option-press)))
    (etaf-view
     (flex :ref (intern (format "etaf-agenda-chip-%s" row-id))
           :flex-direction 'row :flex-wrap 'wrap :align-items 'center
           :width 'stretch
           :padding '((lh 0) (ch 2) (lh 0) (ch 1))
           :gap '((lh 0) (ch 1))
           :background-color (when active-p (etaf-agenda-color :select))
           :tab-index 0
           :keys chip-keys
           :on-focus-enter (when on-focus-fn
                             (lambda () (funcall on-focus-fn row-id)))
       (box :width '(ch 3) :flex-shrink 0 :font-weight 'bold
            :color (etaf-agenda-color :accent)
         (text (expr (if active-p "▎" ""))))
       (box :width (list 'ch lbl-cols) :flex-shrink 0
            :font-weight (if active-p 'bold 'normal)
            :color (etaf-agenda-color (if active-p :ink :dim))
         (text (expr (plist-get spec :label))))
       (expr
        (cl-loop
         for opt in opts
         for idx from 0
         collect
         (let* ((i idx)
                (item opt)
                (r row-id)
                (sel (plist-get item :selected))
                (quiet-def (plist-get item :quiet-default))
                (cur (and active-p (= i col-idx)))
                (dim-p (plist-get item :dim))
                (lbl (plist-get item :label))
                (bg-col (cond
                         (cur (etaf-agenda-color :accent))
                         ((and sel (not quiet-def))
                          (etaf-agenda-color (or (plist-get item :bg) :accent-soft)))
                         ((and sel quiet-def)
                          (etaf-agenda-color :surface2))
                         (t nil)))
                (fg-col (cond
                         (cur (etaf-agenda-color :accent-fg))
                         ((and sel (not quiet-def))
                          (etaf-agenda-color (or (plist-get item :fg) :accent)))
                         (sel (etaf-agenda-color :ink))
                         (dim-p (etaf-agenda-color :dim))
                         (t (etaf-agenda-color :muted))))
                (weight (if (or cur sel) 'bold 'normal))
                (ptr (unless cur 'hand))
                (hover (unless (or cur sel)
                         (etaf-agenda-views--hover-text :ink))))
           (etaf-view
            (box :flex-shrink 0 :height '(lh 1)
                 :padding '((lh 0) (ch 1))
                 :background-color bg-col
                 :font-weight weight
                 :color fg-col
                 :role 'button :tab-index -1
                 :pointer ptr
                 :hover-style hover
                 :on-press (lambda ()
                             (when on-opt (funcall on-opt r item i)))
              (text (expr lbl)))))))))))

(etaf-define-component etaf-agenda-capture-trigger-strip
    (&key model draft-actions)
  "Render 1 clean borderless candidate row when typing `@', `+' or `#'."
  :render
  (let* ((active-row (etaf-value (plist-get model :draft-chip)))
         (trig (etaf-agenda-draft-inline-trigger model))
         (cjk-p (member (etaf-agenda-current-language) '("zh-CN" "ja")))
         (lbl-cols (if cjk-p 8 11))
         (on-trig (plist-get draft-actions :on-trigger-press)))
    (when trig
      (let ((cands (plist-get trig :candidates))
            (hi-idx (or (plist-get trig :index) 0))
            (on-row-p (eq active-row 'trigger)))
        (etaf-view
         (flex :flex-direction 'row :flex-wrap 'wrap :align-items 'center
               :width 'stretch
               :padding '((lh 0) (ch 2) (lh 0) (ch 1))
               :gap '((lh 0) (ch 1))
               :background-color (etaf-agenda-color :select)
           (box :width '(ch 3) :flex-shrink 0 :font-weight 'bold
                :color (etaf-agenda-color :accent)
             (text (expr (if on-row-p "▎" ""))))
           (box :width (list 'ch lbl-cols) :flex-shrink 0
                :color (etaf-agenda-color (if on-row-p :ink :dim))
                :font-weight (if on-row-p 'bold 'normal)
             (text (expr (plist-get trig :field-label))))
           (expr
            (cl-loop
             for cand in cands
             for idx from 0
             collect
             (let* ((i idx)
                    (item cand)
                    (hi (= i hi-idx))
                    (dim-p (plist-get item :dim))
                    (lbl (plist-get item :label))
                    (bg-col (when hi (etaf-agenda-color :accent)))
                    (fg-col (etaf-agenda-color
                             (cond (hi :accent-fg)
                                   (dim-p :dim)
                                   (t :muted))))
                    (weight (if hi 'bold 'normal))
                    (ptr (unless hi 'hand))
                    (hover (unless hi (etaf-agenda-views--hover-text :ink))))
               (etaf-view
                (box :flex-shrink 0 :height '(lh 1)
                     :padding '((lh 0) (ch 1))
                     :background-color bg-col
                     :font-weight weight
                     :color fg-col
                     :role 'button :tab-index -1
                     :pointer ptr
                     :hover-style hover
                     :on-press (lambda ()
                                 (when on-trig (funcall on-trig i)))
                  (text (expr lbl)))))))))))))

(etaf-define-component etaf-agenda-capture-row
    (&key model day placeholder draft-actions on-submit on-cancel)
  "Render a zero-wireframe 1-line capture bar with progressive 2D rows."
  :render
  (let* ((active-row (etaf-value (plist-get model :draft-chip)))
         (trig (etaf-agenda-draft-inline-trigger model))
         (table-open-p (and active-row (not (eq active-row 'trigger))))
         (eff (etaf-agenda-effective-draft model day))
         (habit (plist-get eff :habit))
         (rows (and table-open-p (etaf-agenda-draft-visible-chips eff)))
         (inner-cols (etaf-agenda-views--inner-cols model))
         (on-edit-title (plist-get draft-actions :on-edit-title)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
             :background-color (etaf-agenda-color :surface)
             :padding (if table-open-p
                          '((lh 1) (ch 0) (lh 1) (ch 0))
                        '((lh 0) (ch 0) (lh 0) (ch 0)))
             :focus-scope 'modal
             :on-dismiss on-cancel
             :on-direction (plist-get draft-actions :on-direction)
             :keys (plist-get draft-actions :row-keys)
             :ref 'etaf-agenda-draft-row
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1)
             :padding '((lh 0) (ch 2) (lh 0) (ch 1))
             :tab-index (when active-row -1)
             :on-press (when active-row on-edit-title)
         (box :width '(ch 3) :flex-shrink 0 :font-weight 'bold
              :color (etaf-agenda-color :accent)
           (text (expr (if active-row "" "▎"))))
         (box :width '(ch 3) :flex-shrink 0
              :color (etaf-agenda-color (if habit :ok :accent))
              :font-weight 'bold
           (text "+"))
         (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
           (etaf-text-input :bind (plist-get model :draft)
                            :label (etaf-agenda-tr "New entry")
                            :hide-label t
                            :variant 'plain
                            :width 'stretch
                            :disabled (not (null active-row))
                            :placeholder (or placeholder
                                             (etaf-agenda-tr "What needs to be done?"))
                            :completion-functions (plist-get draft-actions :capf)
                            :keys (plist-get draft-actions :keys)
                            :ref 'etaf-agenda-draft
                            :on-focus (plist-get draft-actions :on-focus-title)
                            :on-submit on-submit
                            :on-cancel on-cancel
                            :on-blur (or (plist-get draft-actions :on-blur) on-cancel)))
         (box :if (>= inner-cols 56) :flex-shrink 0
              :padding '((lh 0) (ch 0) (lh 0) (ch 2))
           (etaf-agenda-capture-summary :model model :day day
                                        :expanded table-open-p
                                        :trigger-p (and trig (not table-open-p) t))))
       (expr
        (cond
         (table-open-p
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0)
             (box :height '(lh 1))
             (expr
              (mapcar
               (lambda (rid)
                 (etaf-view
                  (etaf-agenda-capture-2d-row
                   :key rid
                   :model model
                   :row-id rid
                   :day day
                   :draft-actions draft-actions)))
               rows)))))
         (trig
          (etaf-view
           (etaf-agenda-capture-trigger-strip
            :model model
            :draft-actions draft-actions)))))))))

(etaf-define-component etaf-agenda-entry-row
    (&key model row layout area day show-context on-select on-toggle on-open
          on-edit-submit on-edit-cancel)
  "Render one keyed entry row on a strict 2-axis grid.
Subscribes locally to selection and inline-edit state so moving `j'/`k' only
re-renders the two affected rows instead of the whole page."
  :bindings ((m-prop (etaf-prop :model))
             (r-prop (etaf-prop :row))
             (selected-c
              (etaf-computed
               (lambda ()
                 (let ((m (etaf-value m-prop))
                       (r (etaf-value r-prop)))
                   (and m r (equal (etaf-value (plist-get m :selected))
                                   (plist-get r :id)))))
               :test #'eq :name 'etaf-agenda-row-sel))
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
               :test #'eq :name 'etaf-agenda-row-edit)))
  :render
  (let* ((id (plist-get row :id))
         (selected (etaf-value selected-c))
         (editing (etaf-value editing-c))
         (done (plist-get row :done))
         (kind (plist-get row :kind))
         (section (plist-get row :section))
         (prio (plist-get row :priority))
         (st-badge (plist-get row :status-badge))
         (status (plist-get row :status))
         (raw-time (plist-get row :time-label))
         (trailing-time (when raw-time
                          (let ((sched (plist-get row :scheduled)))
                            (if (and sched day (not (equal sched day)))
                                (format "%s %s" (etaf-agenda--short-date-label sched)
                                        (substring raw-time 0 (min 5 (length raw-time))))
                              raw-time))))
         (meta (or (plist-get row :meta) ""))
         (is-event (equal kind "event"))
         (is-note (member kind '("note" "question")))
         (tier (plist-get layout :tier))
         (narrow (eq tier 'narrow))
         (inner-cols (plist-get layout :inner-cols))
         (show-ctx-col (and show-context
                            (eq area 'all)
                            (>= inner-cols 76)))
         (ctx-cols (if (>= inner-cols 100) 16 13))
         (show-status-col (not narrow))
         (st-cols (if (member (etaf-agenda-current-language) '("zh-CN" "ja")) 6 9))
         (time-cols 12)
         (raw-ctx (or (plist-get row :project-name)
                      (plist-get row :area-name)
                      (etaf-agenda-tr "Inbox")))
         (time-cell (cond
                     ((and trailing-time (not done)) trailing-time)
                     ((not (string-empty-p meta)) meta)
                     (t "")))
         (time-color (cond
                      ((and trailing-time (not done)) (etaf-agenda-color :info))
                      (done (etaf-agenda-color :ok))
                      ((eq section 'overdue) (etaf-agenda-color :danger))
                      ((or (plist-get row :meta-warn)
                           (string-match-p "今天截止\\|过期\\|Due today\\|Past " meta))
                       (etaf-agenda-color :warning))
                      (t (etaf-agenda-color :muted))))
         (show-trail (not (and is-note (null prio) (null st-badge)
                               (string-empty-p time-cell))))
         (mark (plist-get row :mark))
         (mark-color (cond
                      (done (etaf-agenda-color :ok))
                      ((eq section 'overdue) (etaf-agenda-color :danger))
                      ((eq section 'migrated) (etaf-agenda-color :warning))
                      (is-event (etaf-agenda-color :info))
                      ((equal kind "question") (etaf-agenda-color :warning))
                      ((equal kind "note") (etaf-agenda-color :muted))
                      (selected (etaf-agenda-color :accent))
                      (t (etaf-agenda-color :muted))))
         (trail-cols (if (not show-trail)
                         0
                       (+ 1
                          (if show-status-col (1+ st-cols) 0)
                          5
                          time-cols
                          (if show-ctx-col (+ 2 ctx-cols) 0))))
         ;; Guarantee >= 6ch of blank flex whitespace after titles so `;'
         ;; quick-jump keycaps align in an unoccluded straight vertical rail.
         (title-budget (max 12 (- inner-cols 12 trail-cols)))
         (row-ref (intern (concat "agenda-row-" id)))
         (item-actions
          (list
           (list (etaf-agenda-tr (if done "Undo" "Done"))
                 (lambda () (when on-toggle (funcall on-toggle id)))
                 :key "x")
           (list (etaf-agenda-tr "Details")
                 (lambda () (when on-open (funcall on-open id)))
                 :key "o")
           (list (etaf-agenda-tr "Edit")
                 (lambda ()
                   (when on-select (funcall on-select id))
                   (etaf-agenda-begin-edit model id))
                 :key "e")
           (list (etaf-agenda-tr "Move")
                 (lambda ()
                   (etaf-agenda-migrate-entry model id))
                 :key "m")
           (list (etaf-agenda-tr "Delete")
                 (lambda ()
                   (etaf-agenda-delete-entry model id))
                 :key "d"
                 :danger t))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
       (flex :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1)
             :padding '((lh 0) (ch 1) (lh 0) (ch 0))
             :background-color (when selected (etaf-agenda-color :select))
             :role 'button :tab-index 0 :pointer (unless editing 'hand)
             :ref row-ref
             :number-item (list :label (or (plist-get row :title) ""))
             :item-actions item-actions
             :on-press (lambda ()
                         (if selected
                             (when on-open (funcall on-open id))
                           (when on-select (funcall on-select id))))
         (box :width '(ch 2) :flex-shrink 0 :height '(lh 1)
              :color (etaf-agenda-color :accent)
           (etaf-number-gutter :ref row-ref
                               :fallback (if selected "▎" " ")
                               :width 2))
         (box :width '(ch 2) :flex-shrink 0 :height '(lh 1)
              :tab-index -1
              :color mark-color
              :pointer (when (eq (car mark) 'box) 'hand)
              :help-echo (when (eq (car mark) 'box)
                           (etaf-agenda-tr (if done "Undo done (x)" "Mark done (x)")))
              :on-press (when (eq (car mark) 'box)
                          (lambda () (when on-toggle (funcall on-toggle id))))
           (expr
            (cond
             ((eq (car mark) 'box)
              (etaf-view (etaf-check-mark :state (intern (cdr mark))
                                          :color mark-color)))
             (is-event
              (etaf-view (etaf-ui-icon :name 'clock :set 'svg :size 0.94
                                       :min-width 1 :color mark-color)))
             ((equal kind "note")
              (etaf-view (etaf-ui-icon :name 'minus :set 'svg :size 0.86
                                       :min-width 1 :color mark-color)))
             (t
              (etaf-view (box :width '(ch 2) :text-align 'center
                           (text (expr (cdr mark)))))))))
         (box :width '(ch 1) :flex-shrink 0 "")
         (expr
          (if editing
              (etaf-view
               (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 8) :height '(lh 1)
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
                  :font-weight (if selected 'bold 'normal)
                  :color (cond (done (etaf-agenda-color :dim))
                               (is-note (etaf-agenda-color :muted))
                               (t (etaf-agenda-color :ink)))
                  :hover-style (unless selected (etaf-agenda-views--hover-text :accent))
               (text (expr (etaf-agenda-clip-text (plist-get row :title) title-budget)))))))
         (expr
          (when (and (not editing) show-trail)
            (let ((trim-col (if selected (etaf-agenda-color :select) (etaf-agenda-color :bg)))
                  (has-prio (and prio (not done))))
              (list
               (etaf-view
                (flex :flex-direction 'row :align-items 'center :flex-shrink 0
                      :padding '((lh 0) (ch 0) (lh 0) (ch 1))
                  (expr
                   (if (and (not st-badge) (not has-prio))
                       (list (etaf-view
                              (box :width (list 'ch (+ (if show-status-col (1+ st-cols) 0) 5))
                                   :flex-shrink 0 "")))
                     (append
                      (when show-status-col
                        (list
                         (if st-badge
                             (etaf-view
                              (box :width (list 'ch st-cols) :flex-shrink 0 :height '(lh 1)
                                (etaf-agenda-pill
                                 :text st-badge
                                 :trim trim-col
                                 :fg (etaf-agenda-color (if (equal status "doing") :info :warning))
                                 :bg (etaf-agenda-color (if (equal status "doing") :info-soft :warning-soft)))))
                           (etaf-view (box :width (list 'ch st-cols) :flex-shrink 0 "")))
                         (etaf-view (box :width '(ch 1) :flex-shrink 0 ""))))
                      (list
                       (if has-prio
                           (etaf-view
                            (box :width '(ch 4) :flex-shrink 0 :height '(lh 1)
                              (etaf-agenda-pill
                               :text (format "P%d" prio)
                               :bold t
                               :trim trim-col
                               :fg (etaf-agenda-color (pcase prio (1 :danger) (2 :warning) (_ :muted)))
                               :bg (etaf-agenda-color (pcase prio (1 :danger-soft) (2 :warning-soft) (_ :surface2))))))
                         (etaf-view (box :width '(ch 4) :flex-shrink 0 ""))))
                      (list (etaf-view (box :width '(ch 1) :flex-shrink 0 ""))))))
                  (box :width (list 'ch time-cols) :flex-shrink 0 :height '(lh 1)
                       :text-align 'right :overflow 'hidden :wrap-mode 'none
                       :color time-color
                    (text (expr (etaf-agenda-clip-text time-cell time-cols))))
                  (expr
                   (when show-ctx-col
                     (list
                      (etaf-view (box :width '(ch 2) :flex-shrink 0 ""))
                      (etaf-view
                       (box :width (list 'ch ctx-cols) :flex-shrink 0 :height '(lh 1)
                            :text-align 'right :overflow 'hidden :wrap-mode 'none
                            :color (etaf-agenda-color :dim)
                         (text (expr (etaf-agenda-clip-text raw-ctx ctx-cols)))))))))))))))
       (etaf-action-strip :ref row-ref)))))

(provide 'etaf-agenda-views-atoms)
;;; etaf-agenda-views-atoms.el ends here
