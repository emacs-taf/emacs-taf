;;; etaf-agenda-views-capture.el --- Inline capture bar and 2D option rows of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Zero-wireframe 1-line inline capture bar, summary badges, trailing `@'/`+'/`#'
;; candidate strip and progressive 2D borderless attribute rows for
;; `etaf-agenda'.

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
(require 'etaf-agenda-model-capture)
(require 'etaf-agenda-model-draft)
(require 'etaf-agenda-views-atoms)

(defun etaf-agenda-views--capture-badges (eff today expanded trigger-p)
  "Return `(TEXT FG-ROLE BG-ROLE)' summary badge list for draft EFF."
  (let* ((habit (plist-get eff :habit))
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
                    (t (etaf-agenda--short-date-label date)))))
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
                       (if stage-name (format "%s/%s" proj-name stage-name) proj-name)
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

(etaf-define-component etaf-agenda-capture-summary (&key model day expanded trigger-p)
  "Render quiet borderless right-hand summary badges of chosen attributes."
  :render
  (let* ((eff (etaf-agenda-effective-draft model day))
         (today (etaf-agenda--today))
         (date (plist-get eff :date))
         (badges (etaf-agenda-views--capture-badges eff today expanded trigger-p))
         (hint-text
          (cond
           (trigger-p
            (if badges
                (concat " ·  " (etaf-agenda-tr "Tab choose · Enter create"))
              (etaf-agenda-tr "Tab choose · Enter create")))
           ((and (null badges) date (= date today))
            (format "%s  ·  %s"
                    (etaf-agenda-tr "Today")
                    (etaf-agenda-tr "Tab options")))
           (badges (concat " ·  " (etaf-agenda-tr "Tab options")))
           (t (etaf-agenda-tr "Tab options")))))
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
         (text (expr hint-text)))))))

(defun etaf-agenda-views--capture-opt-pill (row-id item idx active-p col-idx on-opt)
  "Render one option pill ITEM at IDX on 2D capture ROW-ID."
  (let* ((sel (plist-get item :selected))
         (quiet-def (plist-get item :quiet-default))
         (cur (and active-p (= idx col-idx)))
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
         (hover (unless (or cur sel) (etaf-agenda-views--hover-text :ink))))
    (etaf-view
     (box :flex-shrink 0 :height '(lh 1)
          :padding '((lh 0) (ch 1))
          :background-color bg-col
          :font-weight weight
          :color fg-col
          :role 'button :tab-index -1
          :pointer ptr
          :hover-style hover
          :on-press (lambda () (when on-opt (funcall on-opt row-id item idx)))
       (text (expr lbl))))))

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
        (cl-mapcar
         (lambda (opt idx)
           (etaf-agenda-views--capture-opt-pill
            row-id opt idx active-p col-idx on-opt))
         opts
         (number-sequence 0 (1- (length opts)))))))))

(defun etaf-agenda-views--trigger-cand-pill (item idx hi-idx on-trig)
  "Render one inline trigger candidate pill ITEM at IDX."
  (let* ((hi (= idx hi-idx))
         (dim-p (plist-get item :dim))
         (bg-col (when hi (etaf-agenda-color :accent)))
         (fg-col (etaf-agenda-color
                  (cond (hi :accent-fg) (dim-p :dim) (t :muted))))
         (hover (unless hi (etaf-agenda-views--hover-text :ink))))
    (etaf-view
     (box :flex-shrink 0 :height '(lh 1)
          :padding '((lh 0) (ch 1))
          :background-color bg-col
          :font-weight (if hi 'bold 'normal)
          :color fg-col
          :role 'button :tab-index -1
          :pointer (unless hi 'hand)
          :hover-style hover
          :on-press (lambda () (when on-trig (funcall on-trig idx)))
       (text (expr (plist-get item :label)))))))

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
            (cl-mapcar
             (lambda (cand idx)
               (etaf-agenda-views--trigger-cand-pill cand idx hi-idx on-trig))
             cands
             (number-sequence 0 (1- (length cands)))))))))))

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
                   :key rid :model model :row-id rid :day day
                   :draft-actions draft-actions)))
               rows)))))
         (trig
          (etaf-view
           (etaf-agenda-capture-trigger-strip
            :model model :draft-actions draft-actions)))))))))

(provide 'etaf-agenda-views-capture)
;;; etaf-agenda-views-capture.el ends here
