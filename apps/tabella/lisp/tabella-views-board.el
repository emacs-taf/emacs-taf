;;; tabella-views-board.el --- Modern enclosed-lane Kanban Board view -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Implements Tabella's modern Kanban Board view: calm tinted column lanes with
;; color-dot headers and counters, elevated cards honoring `hide_when_empty',
;; direct clickable `◀/▶' column-move triggers on the focused card (zero
;; instructional clutter), inline `+ 新建卡片' creation, rightmost collapsed
;; `▸ 已隐藏 (N)' rail, and a segmented single-column switcher on narrow frames.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'tabella-theme)
(require 'tabella-schema)
(require 'tabella-query)
(require 'tabella-views-page)
(require 'tabella-views-table)

(defun tabella-views--board-card (rec _base card-fields col-w cidx ridx total-cols focused-p mode actions)
  "Render one elevated Kanban card at (CIDX, RIDX) inside a lane of COL-W."
  (let* ((rid (plist-get rec :id))
         (mat (not (null (plist-get rec :page-id))))
         (title (or (plist-get rec :title) "Untitled"))
         (on-card-click (plist-get actions :on-board-card-click))
         (on-move-card (plist-get actions :on-board-move-card))
         (card-bg (tabella-color :card-bg mode))
         (inner-w (max 14 (- col-w 6)))
         (can-left (> cidx 0))
         (can-right (< cidx (1- total-cols)))
         (prop-chips nil)
         (tag-chips nil))
    (dolist (pair card-fields)
      (let* ((prop (car pair))
             (key (alist-get 'key prop))
             (type (alist-get 'type prop))
             (val (tabella-query--record-value rec key)))
        (unless (or (equal key "title")
                    (tabella-schema-empty-value-p prop val))
          (pcase type
            ("select"
             (push (tabella-views-pill
                    val (tabella-schema-option-tone prop val) mode nil nil nil card-bg nil)
                   prop-chips))
            ("status"
             (push (tabella-views-pill
                    val (tabella-schema-option-tone prop val) mode t nil nil card-bg nil)
                   prop-chips))
            ("multi_select"
             (dolist (tag (seq-take val 3))
               (push (tabella-views-pill
                      tag (tabella-schema-option-tone prop tag) mode nil nil nil card-bg nil)
                     tag-chips)))
            ("date"
             (push (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
                              (list (etaf-node 'text nil (list (format "◷ %s" val)))))
                   prop-chips))
            ("checkbox"
             (push (etaf-node 'box (list :flex-shrink 0
                                         :color (if (eq val t) (tabella-color :ok mode)
                                                  (tabella-color :ink-3 mode)))
                              (list (etaf-node 'text nil (list (if (eq val t) "[✓]" "[ ]")))))
                   prop-chips))
            (_
             (push (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-2 mode))
                              (list (etaf-node 'text nil
                                               (list (tabella-views-clip (format "%s" val) inner-w)))))
                   prop-chips))))))
    (setq prop-chips (nreverse prop-chips)
          tag-chips (nreverse tag-chips))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0)
           :padding '((lh 0) (ch 1))
           :background-color card-bg
           :border (list '(px 1) 'solid
                         (if focused-p (tabella-color :accent mode)
                           (tabella-color :line mode)))
           :key rid
           :ref (intern (concat "tabella-card-" rid))
           :role 'button :tab-index 0 :pointer 'hand
           :help-echo "点击查看或编辑卡片详情（快捷键 H/L 跨列移动）"
           :on-press (lambda ()
                       (when on-card-click
                         (funcall on-card-click cidx ridx rid))))
     (delq
      nil
      (list
       ;; Row 1: Card Title + subtle clickable left/right move buttons on focused card
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center :width 'stretch :height '(lh 1))
        (delq
         nil
         (list
          (etaf-node 'box (list :flex-shrink 0
                                :color (if mat (tabella-color :accent mode)
                                         (tabella-color :ink-3 mode)))
                     (list (etaf-node 'text nil (list (if mat "◫ " "· ")))))
          (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                                :font-weight 'bold :color (tabella-color :ink-1 mode)
                                :wrap-mode 'none :overflow 'hidden)
                     (list (etaf-node 'text nil
                                      (list (tabella-views-clip
                                             title (max 8 (- inner-w (if focused-p 6 2))))))))
          (when (and focused-p can-left)
            (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                                  :hover-style (list :color (tabella-color :accent mode))
                                  :padding '((lh 0) (ch 0))
                                  :help-echo "左移一列（快捷键 H）"
                                  :role 'button :tab-index -1 :pointer 'hand
                                  :on-press (lambda ()
                                              (when on-move-card
                                                (funcall on-move-card rid -1))))
                       (list (etaf-node 'text nil (list " ◀")))))
          (when (and focused-p can-right)
            (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                                  :hover-style (list :color (tabella-color :accent mode))
                                  :padding '((lh 0) (ch 0))
                                  :help-echo "右移一列（快捷键 L）"
                                  :role 'button :tab-index -1 :pointer 'hand
                                  :on-press (lambda ()
                                              (when on-move-card
                                                (funcall on-move-card rid 1))))
                       (list (etaf-node 'text nil (list " ▶"))))))))
       ;; Row 2: Priority / Date / Scalar chips
       (when prop-chips
         (etaf-node 'flex
                    (list :flex-direction 'row :align-items 'center
                          :gap '((lh 0) (ch 1)) :width 'stretch :overflow 'hidden)
                    (append (seq-take prop-chips 3)
                            (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)))))
       ;; Row 3: Multi-select tags
       (when tag-chips
         (etaf-node 'flex
                    (list :flex-direction 'row :align-items 'center
                          :gap '((lh 0) (ch 1)) :width 'stretch :overflow 'hidden)
                    (append tag-chips
                            (list (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil))))))))))

(defun tabella-views--board-column (col cidx total-cols col-w base card-fields sel draft mode actions)
  "Render one enclosed-lane Kanban column with header, cards, and inline `+ 新建'."
  (let* ((gname (plist-get col :name))
         (gtone (plist-get col :tone))
         (cards (plist-get col :records))
         (fc (or (plist-get sel :col) 0))
         (fr (or (plist-get sel :row) 0))
         (on-start-draft (plist-get actions :on-start-draft))
         (lane-bg (tabella-color :lane-bg mode))
         (draft-here (and draft
                          (eq (plist-get draft :kind) 'card)
                          (equal (plist-get draft :group) gname))))
    (etaf-node
     'column
     (list :width (if col-w (list 'ch col-w) 'stretch)
           :flex-shrink (if col-w 0 1)
           :item-gap '(lh 1)
           :padding '((lh 1) (ch 1))
           :background-color lane-bg
           :border (tabella-views-border :line-soft mode))
     (append
      ;; Lane Header (trimmed capsule + count + `+` quick add)
      (list
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center :width 'stretch :gap '((lh 0) (ch 1)))
        (list
         (tabella-views-pill gname gtone mode t nil t lane-bg nil)
         (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode))
                    (list (etaf-node 'text nil (list (number-to-string (length cards))))))
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0)) nil)
         (etaf-node 'box (list :flex-shrink 0 :color (tabella-color :ink-3 mode)
                               :hover-style (list :color (tabella-color :accent mode))
                               :help-echo (format "在「%s」列新建卡片" gname)
                               :role 'button :tab-index 0 :pointer 'hand
                               :on-press (lambda () (when on-start-draft (funcall on-start-draft gname))))
                    (list (etaf-node 'text nil (list "+")))))))
      ;; Cards
      (cl-mapcar
       (lambda (rec ridx)
         (tabella-views--board-card
          rec base card-fields (or col-w 56) cidx ridx total-cols
          (and (= cidx fc) (= ridx fr)) mode actions))
       cards
       (number-sequence 0 (1- (length cards))))
      ;; Inline draft card OR quiet `+ 新建' trigger
      (if draft-here
          (list
           (etaf-node
            'box
            (list :width 'stretch :padding '((lh 0) (ch 1))
                  :background-color (tabella-color :card-bg mode)
                  :border (tabella-views-border :accent mode))
            (list
             (etaf-view
              (etaf-text-input
               :value (or (plist-get draft :text) "")
               :label "新卡片标题"
               :hide-label t
               :placeholder "输入标题，回车创建…"
               :variant 'plain
               :width 'stretch
               :ref 'tabella-draft-input
               :on-submit (plist-get actions :on-draft-submit)
               :on-cancel (plist-get actions :on-draft-cancel))))))
        (list
         (etaf-node 'box
                    (list :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 1))
                          :color (tabella-color :ink-3 mode)
                          :hover-style (list :color (tabella-color :accent mode))
                          :help-echo (format "在「%s」列新建卡片" gname)
                          :role 'button :tab-index 0 :pointer 'hand
                          :on-press (lambda () (when on-start-draft (funcall on-start-draft gname))))
                    (list (etaf-node 'text nil (list "+ 新建"))))))))))

(defun tabella-views-board (model proj avail-cols narrow-p actions)
  "Render modern Kanban Board view (enclosed lanes wide, segmented narrow)."
  (let* ((mode (etaf-value (plist-get model :theme-mode)))
         (base (plist-get proj :base))
         (groups (plist-get proj :groups))
         (sel (etaf-value (plist-get model :board-sel)))
         (draft (etaf-value (plist-get model :inline-draft)))
         (show-hidden (plist-get sel :show-hidden))
         (vis-cols (if show-hidden
                       (append (plist-get groups :visible) (plist-get groups :hidden))
                     (plist-get groups :visible)))
         (hidden-cols (unless show-hidden (plist-get groups :hidden)))
         (card-fields (seq-remove
                       (lambda (pair)
                         (equal (alist-get 'key (car pair))
                                (or (alist-get 'group_by (plist-get proj :view)) "status")))
                       (plist-get proj :fields)))
         (n-vis (length vis-cols))
         (fc (max 0 (min (max 0 (1- n-vis)) (or (plist-get sel :col) 0))))
         (on-sel-col (plist-get actions :on-board-select-col))
         (on-toggle-hidden (plist-get actions :on-toggle-hidden)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0))
     (list
      (tabella-views-db-header model proj avail-cols actions)
      (etaf-node 'box (list :height '(lh 1)) nil)
      (if narrow-p
          ;; Narrow (< 88ch): segmented group switcher + full-width active lane
          (let ((active-col (nth fc vis-cols)))
            (etaf-node
             'column
             (list :width 'stretch :item-gap '(lh 1))
             (delq
              nil
              (list
               (etaf-node
                'flex
                (list :flex-direction 'row :align-items 'center :flex-shrink 0
                      :border (tabella-views-border :line mode))
                (cl-mapcar
                 (lambda (col idx)
                   (let ((act (= idx fc)))
                     (etaf-node
                      'box
                      (list :flex-shrink 0 :height '(lh 1)
                            :padding '((lh 0) (ch 1))
                            :border-left (when (> idx 0) (tabella-views-border :line-soft mode))
                            :background-color (when act (tabella-color :accent-soft mode))
                            :color (if act (tabella-color :accent mode) (tabella-color :ink-2 mode))
                            :font-weight (if act 'bold 'normal)
                            :role 'tab :tab-index 0 :aria-selected (and act t)
                            :pointer (unless act 'hand)
                            :on-press (lambda () (when on-sel-col (funcall on-sel-col idx))))
                      (list (etaf-node 'text nil
                                       (list (format "%s %d"
                                                     (plist-get col :name)
                                                     (length (plist-get col :records)))))))))
                 vis-cols
                 (number-sequence 0 (1- n-vis))))
               (when active-col
                 (tabella-views--board-column
                  active-col fc n-vis nil base card-fields sel draft mode actions))))))
        ;; Wide / Medium: enclosed lanes side by side + neat Hidden rail
        (let* ((hidden-w (if hidden-cols 18 0))
               (n (max 1 n-vis))
               (gaps (* 2 (max 0 (1- n))))
               (col-w (max 26 (min 36 (/ (max 26 (- avail-cols hidden-w gaps 2)) n)))))
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'flex-start
                 :width 'stretch :gap '((lh 0) (ch 2)))
           (append
            (cl-mapcar
             (lambda (col idx)
               (tabella-views--board-column
                col idx n-vis col-w base card-fields sel draft mode actions))
             vis-cols
             (number-sequence 0 (1- n-vis)))
            (when hidden-cols
              (list
               (etaf-node
                'column
                (list :width '(ch 17) :flex-shrink 0 :item-gap '(lh 0)
                      :padding '((lh 1) (ch 1))
                      :background-color (tabella-color :lane-bg mode)
                      :border (tabella-views-border :line-soft mode)
                      :hover-style (list :background-color (tabella-color :hover mode))
                      :help-echo "展开被隐藏的看板列（快捷键 G）"
                      :role 'button :tab-index 0 :pointer 'hand
                      :on-press (lambda () (when on-toggle-hidden (funcall on-toggle-hidden))))
                (list
                 (etaf-node 'box (list :font-weight 'bold :color (tabella-color :ink-2 mode)
                                       :wrap-mode 'none)
                            (list (etaf-node 'text nil
                                             (list (format "▸ 已隐藏 (%d)" (length hidden-cols))))))
                 (etaf-node 'box (list :color (tabella-color :ink-3 mode)
                                       :padding '((lh 1) (ch 0) (lh 0) (ch 0)))
                            (list (etaf-node 'text nil
                                             (list (tabella-views-clip
                                                    (plist-get (car hidden-cols) :name) 14)))))
                 (etaf-node 'box (list :color (tabella-color :accent mode) :padding-top '(lh 1))
                            (list (etaf-node 'text nil (list "展开查看"))))))))))))))))

(provide 'tabella-views-board)
;;; tabella-views-board.el ends here
