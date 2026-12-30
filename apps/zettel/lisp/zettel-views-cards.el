;;; zettel-views-cards.el --- Shared view primitives and paper Card Wall items -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view builders for `zettel' physical Card Wall cards and shared pill /
;; hairline primitives:
;;   - Row-fitted borderless paper cards on a sunken desk mat with 1-lh empty
;;     top and bottom padding rows, 1-click card opening, 1-click `★/☆' pin
;;     toggle, and clickable `#tag' chips.
;;   - Invariant 3px `:border-left' focus stripe (`:accent' when focused,
;;     matching card background when resting so geometry never shifts).
;;   - Isolated `zettel-card-item' reactive leaf component so cursor movement
;;     dirties only the outgoing and incoming cards.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-model)

(defun zettel-views-rule (role &optional mode)
  "Return a 1px solid Ebox line spec using theme color ROLE."
  (list '(px 1) 'solid (zettel-color role mode)))

(defun zettel-views-focus-stripe (focused-p &optional mode bg-role)
  "Return invariant 3px left stripe: `:accent' when FOCUSED-P, else BG-ROLE."
  (list '(px 3) 'solid
        (zettel-color (if focused-p :accent (or bg-role :card)) mode)))

(defun zettel-views-clip (str max-cols)
  "Clip single-line STR cleanly to MAX-COLS display columns."
  (let ((clean (replace-regexp-in-string "[\r\n]+" " " (or str ""))))
    (truncate-string-to-width clean (max 4 max-cols) 0 nil "…")))

(defun zettel-views-placement-badge (placement)
  "Return equal-width 10-column label describing sheet PLACEMENT."
  (pcase placement
    ('right  "◨ Right  P")
    ('left   "◧ Left   P")
    ('bottom "⬓ Bottom P")
    ('top    "⬒ Top    P")
    (_       "▣ Center P")))

(defun zettel-views-action-pill
    (label bg fg on-press &optional bold-p hover-bg ref tab-idx)
  "Render a single-line pressable action pill obeying earned hover and a11y."
  (let ((ti (or tab-idx 0)))
    (etaf-node
     'box
     (append
      (when ref (list :ref ref))
      (list :flex-shrink 0 :height '(lh 1)
            :padding '((lh 0) (ch 1))
            :background-color bg :color fg
            :font-weight (if bold-p 'bold 'normal))
      (if on-press
          (if hover-bg
              (list :role 'button :tab-index ti :pointer 'hand
                    :hover-style (list :background-color hover-bg)
                    :on-press on-press)
            (list :role 'button :tab-index ti :pointer 'hand
                  :on-press on-press))
        (list :tab-index -1)))
     (list (etaf-node 'text nil (list label))))))

(defun zettel-views-card-excerpts (card body-text max-body-lines card-cols)
  "Derive wrapped excerpt pairs for CARD within MAX-BODY-LINES and CARD-COLS."
  (let ((inner-cols (max 18 (- card-cols 5))))
    (if (and (stringp body-text) (not (string-empty-p body-text)))
        (zettel-derive-excerpt body-text max-body-lines inner-cols)
      (seq-take (plist-get card :excerpt) max-body-lines))))

(defun zettel-views--card-tag-chips (cid tags active-scope max-cols mode actions)
  "Build fitting clickable `#tag' chip nodes for card CID within MAX-COLS."
  (let ((used 0)
        (chips nil)
        (on-pick (plist-get actions :on-pick-filter))
        (on-clear (plist-get actions :on-clear-filter)))
    (dolist (tg tags)
      (let* ((chip-w (+ (string-width tg) 2))
             (gap-w (if chips 1 0)))
        (when (<= (+ used gap-w chip-w) max-cols)
          (setq used (+ used gap-w chip-w))
          (let ((tag-val tg)
                (active-p (equal active-scope tg))
                (tref (intern (format "zettel-card-tag-%s-%s" cid tg))))
            (push
             (etaf-node
              'box
              (append
               (list :ref tref :flex-shrink 0 :height '(lh 1)
                     :padding '((lh 0) (ch 1))
                     :background-color (zettel-color (if active-p :accent-soft :chip-bg) mode)
                     :color (zettel-color (if active-p :accent :ink-2) mode)
                     :role 'button :tab-index -1)
               (if active-p
                   (list :on-press (lambda () (when on-clear (funcall on-clear))))
                 (list :pointer 'hand
                       :hover-style (list :color (zettel-color :accent mode)
                                          :background-color (zettel-color :hover mode))
                       :on-press (lambda () (when on-pick (funcall on-pick tag-val))))))
              (list (etaf-node 'text nil (list tag-val))))
             chips)))))
    (nreverse chips)))

(defun zettel-views--a6-card-header
    (cid title untitled-p pinned marked-p archived title-budget card-bg-role mode actions)
  "Render top 1-lh title + mark badge + pin button row for card CID."
  (let ((pin-ref (intern (concat "zettel-card-pin-" cid)))
        (mark-ref (intern (concat "zettel-card-mark-" cid)))
        (on-pin (plist-get actions :on-toggle-pin))
        (on-mark (plist-get actions :on-toggle-mark)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :gap '((lh 0) (ch 1)))
     (delq
      nil
      (list
       (etaf-node 'box
                  (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                        :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                        :font-weight (if untitled-p 'normal 'bold)
                        :color (zettel-color (if untitled-p :ink-2 :ink-1) mode))
                  (list (etaf-node 'text nil
                                   (list (zettel-views-clip title title-budget)))))
       (when marked-p
         (etaf-node 'box
                    (list :ref mark-ref :flex-shrink 0 :height '(lh 1)
                          :background-color (zettel-color :accent-soft mode)
                          :color (zettel-color :accent mode)
                          :font-weight 'bold
                          :role 'button :tab-index -1 :pointer 'hand
                          :on-press (lambda () (when on-mark (funcall on-mark cid))))
                    (list (etaf-node 'text nil (list " ✓ ")))))
       (unless archived
         (etaf-node
          'box
          (append
           (list :ref pin-ref :flex-shrink 0 :height '(lh 1)
                 :background-color (zettel-color
                                    (if pinned :accent-soft card-bg-role) mode)
                 :color (zettel-color (if pinned :accent :ink-3) mode)
                 :font-weight 'normal
                 :role 'button :tab-index -1 :pointer 'hand)
           (unless pinned
             (list :hover-style (list :color (zettel-color :accent mode)
                                      :background-color (zettel-color :hover mode))))
           (list :on-press (lambda () (when on-pin (funcall on-pin cid)))))
          (list (etaf-node 'text nil (list (if pinned " ★ " " ☆ ")))))))))))

(defun zettel-views--a6-excerpt-row (pair inner-cols mode)
  "Render one 1-lh excerpt line PAIR inside a Card Wall card."
  (let* ((kind (car pair))
         (row-cap (if (eq kind 'code) (max 8 (- inner-cols 2)) inner-cols))
         (line (zettel-views-clip (cdr pair) row-cap)))
    (etaf-node
     'box
     (list :width 'stretch :height '(lh 1) :flex-shrink 0
           :wrap-mode 'none :overflow 'hidden
           :padding (if (eq kind 'code) '((lh 0) (ch 1)) '((lh 0) (ch 0)))
           :background-color (when (eq kind 'code) (zettel-color :card-sub mode))
           :color (pcase kind
                    ('code (zettel-color :accent mode))
                    ('quote (zettel-color :ink-2 mode))
                    ('todo-done (zettel-color :ink-3 mode))
                    (_ (zettel-color :ink-1 mode))))
     (list (etaf-node 'text nil (list line))))))

(defun zettel-views--a6-card-footer
    (card tag-chips tag-budget right-meta mode &optional show-group-p actions)
  "Render bottom 1-lh group link + tag chips + metadata row for CARD."
  (let* ((cid (plist-get card :id))
         (archived (plist-get card :archived))
         (source (plist-get card :source))
         (grp (and show-group-p (plist-get card :group)))
         (on-pick (plist-get actions :on-pick-filter))
         (grp-label (and grp (zettel-views-clip
                              (concat grp "/")
                              (max 8 (min 18 (- tag-budget 6))))))
         (grp-node
          (when grp-label
            (etaf-node
             'box
             (list :ref (intern (format "zettel-card-grp-%s" cid))
                   :flex-shrink 0 :height '(lh 1)
                   :color (zettel-color :ink-3 mode)
                   :role 'button :tab-index -1 :pointer 'hand
                   :hover-style (list :color (zettel-color :accent mode))
                   :on-press (lambda ()
                               (when on-pick
                                 (funcall on-pick (zettel-group-scope grp)))))
             (list (etaf-node 'text nil (list grp-label)))))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :gap '((lh 0) (ch 1)))
     (list
      (if (or grp-node tag-chips)
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'center
                 :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :height '(lh 1) :overflow 'hidden :gap '((lh 0) (ch 1)))
           (delq nil (cons grp-node tag-chips)))
        (etaf-node
         'box
         (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :height '(lh 1) :wrap-mode 'none :overflow 'hidden
               :color (zettel-color :ink-3 mode))
         (list (etaf-node
                'text nil
                (list (zettel-views-clip
                       (if source (concat "↗ " source) "Untagged")
                       tag-budget))))))
      (etaf-node 'box
                 (list :flex-shrink 0
                       :color (zettel-color (if archived :accent :ink-3) mode))
                 (list (etaf-node 'text nil (list right-meta))))))))

(defun zettel-views-a6-card
    (card excerpts card-px card-cols row-body-lines
          focused-p inbound-cnt active-scope mode actions
          &optional hide-group-p marked-p)
  "Render one row-fitted borderless paper card for the 2D Card Wall."
  (let* ((cid (plist-get card :id))
         (ref (intern (concat "zettel-wall-" cid)))
         (explicit-title (string-trim (or (plist-get card :title) "")))
         (untitled-p (string-empty-p explicit-title))
         (title (plist-get card :display-title))
         (pinned (plist-get card :pinned))
         (archived (plist-get card :archived))
         (todo (plist-get card :todo))
         (grp (plist-get card :group))
         (show-grp-p (and grp
                          (not archived)
                          (not hide-group-p)
                          (not (equal active-scope (zettel-group-scope grp)))))
         (grp-reserve (if show-grp-p
                          (min 19 (+ (string-width grp) 2))
                        0))
         (card-bg-role (if focused-p :card-focus :card))
         (link-cnt (+ (length (plist-get card :links)) (or inbound-cnt 0)))
         (inner-cols (max 18 (- card-cols 5)))
         (title-budget (max 10 (- inner-cols (if marked-p 9 5))))
         (body-rows (max 2 row-body-lines))
         (card-rows (+ body-rows 6))
         (pad-rows (max 0 (- body-rows (length excerpts))))
         (tags (plist-get card :tags))
         (right-meta
          (cond
           (archived "R Restore")
           ((and todo (> link-cnt 0))
            (format "☑ %d/%d · ⇄ %d" (car todo) (cdr todo) link-cnt))
           (todo
            (format "☑ %d/%d" (car todo) (cdr todo)))
           ((> link-cnt 0) (format "⇄ %d" link-cnt))
           (t (let ((u (or (plist-get card :updated) "")))
                (if (>= (length u) 10) (substring u 5 10) u)))))
         (tag-budget (max 8 (- inner-cols (string-width right-meta) 2)))
         (chip-budget (max 0 (- tag-budget grp-reserve)))
         (tag-chips (and tags (> chip-budget 4)
                         (zettel-views--card-tag-chips
                          cid tags active-scope chip-budget mode actions)))
         (on-restore (plist-get actions :on-restore-card))
         (on-open (plist-get actions :on-open-card)))
    (etaf-node
     'column
     (list :width (list 'px card-px)
           :height (list 'lh card-rows)
           :flex-shrink 0 :box-sizing 'border-box :overflow 'hidden
           :item-gap '(lh 0) :padding '((lh 1) (ch 2))
           :background-color (zettel-color card-bg-role mode)
           :border-left (zettel-views-focus-stripe
                         (or focused-p marked-p) mode card-bg-role)
           :ref ref :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda ()
                       (if archived
                           (when on-restore (funcall on-restore cid))
                         (when on-open (funcall on-open cid)))))
     (append
      (list (zettel-views--a6-card-header
             cid title untitled-p pinned marked-p archived
             title-budget card-bg-role mode actions)
            (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (mapcar (lambda (pair) (zettel-views--a6-excerpt-row pair inner-cols mode))
              excerpts)
      (cl-loop repeat pad-rows
               collect (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (list (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
            (zettel-views--a6-card-footer
             card tag-chips tag-budget right-meta mode show-grp-p actions))))))

(etaf-define-component zettel-card-item
    (&key model card excerpts card-px card-cols row-body-lines
          inbound-cnt active-scope mode actions hide-group-p)
  "Isolated reactive card leaf; moving or marking dirties only target cards."
  :bindings
  ((focused-ref
    (let ((cid (plist-get card :id))
          (sel-ref (plist-get model :selected-id)))
      (etaf-computed (lambda () (equal (etaf-value sel-ref) cid)))))
   (marked-ref
    (let ((cid (plist-get card :id))
          (mref (plist-get model :marked-ids)))
      (etaf-computed
       (lambda () (and mref (member cid (etaf-value mref)) t))))))
  :render
  (zettel-views-a6-card
   card excerpts card-px card-cols row-body-lines
   (etaf-value focused-ref) inbound-cnt active-scope mode actions
   hide-group-p (etaf-value marked-ref)))

(defun zettel-views-wall-section-header (sec mode actions &optional bottom-gap-p)
  "Render a 1-lh collapsible section header row on a grouped Card Wall."
  (let* ((skey (plist-get sec :key))
         (kind (plist-get sec :kind))
         (label (plist-get sec :label))
         (cnt (or (plist-get sec :count) 0))
         (col-p (plist-get sec :collapsed))
         (grp (plist-get sec :group))
         (tg (plist-get sec :tag))
         (on-toggle (plist-get actions :on-toggle-section))
         (on-new-ctx (plist-get actions :on-open-new-in))
         (can-new-p (and on-new-ctx (memq kind '(group tag))))
         (title-str (format "%s %s" (if col-p "▸" "▾") label))
         (meta-str (if col-p
                       (format "· %d  (click or RET to expand)" cnt)
                     (format "· %d" cnt))))
    (etaf-node
     'flex
     (list :key (concat "sec-" skey)
           :flex-direction 'row :align-items 'center
           :width 'stretch
           :height (if bottom-gap-p '(lh 2) '(lh 1))
           :flex-shrink 0 :gap '((lh 0) (ch 1)))
     (delq
      nil
      (list
       (etaf-node 'box
                  (list :ref (intern (concat "zettel-sec-" skey))
                        :flex-shrink 0 :height '(lh 1)
                        :font-weight 'bold
                        :color (zettel-color
                                (if (eq kind 'pinned) :ink-3 :ink-2) mode)
                        :role 'button :tab-index 0 :pointer 'hand
                        :hover-style (list :color (zettel-color :accent mode))
                        :on-press (lambda ()
                                    (when on-toggle (funcall on-toggle skey))))
                  (list (etaf-node 'text nil (list title-str))))
       (etaf-node 'box
                  (list :flex-shrink 0 :height '(lh 1)
                        :color (zettel-color :ink-3 mode))
                  (list (etaf-node 'text nil (list meta-str))))
       (etaf-node 'box
                  (list :flex-grow 1 :flex-basis '(ch 2) :min-width '(ch 1)
                        :height '(lh 1)
                        :border-bottom (zettel-views-rule :card-border mode))
                  nil)
       (when can-new-p
         (etaf-node 'box
                    (list :ref (intern (concat "zettel-sec-new-" skey))
                          :flex-shrink 0 :height '(lh 1)
                          :color (zettel-color :ink-3 mode)
                          :role 'button :tab-index 0 :pointer 'hand
                          :hover-style (list :color (zettel-color :accent mode))
                          :on-press (lambda ()
                                      (funcall on-new-ctx grp tg)))
                    (list (etaf-node 'text nil (list "+ New"))))))))))

(defun zettel-views-tree-nav-row
    (item-key display-name count depth has-children collapsed-p
              scope-val cur-scope ref-sym cols mode on-pick on-toggle
              &optional muted-p)
  "Render one collapsible hierarchical group or `#tag' row in the sidebar."
  (let* ((active-p (equal cur-scope scope-val))
         (fg-role (cond (active-p :accent) (muted-p :ink-3) (t :ink-1)))
         (cnt-str (format "%d" (or count 0)))
         (indent (make-string (* (min 3 depth) 2) ?\s))
         (prefix (if has-children (if collapsed-p "▸ " "▾ ") "  "))
         (lbl-budget (max 6 (- cols 8 (length cnt-str) (length indent)))))
    (etaf-node
     'flex
     (list :key (concat "tree-" item-key)
           :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :padding '((lh 0) (ch 2))
           :background-color (zettel-color
                              (if active-p :accent-soft :sidebar) mode)
           :border-left (zettel-views-focus-stripe active-p mode :sidebar))
     (list
      (if has-children
          (etaf-node 'box
                     (list :ref (intern (concat "zettel-twisty-" item-key))
                           :flex-shrink 0 :height '(lh 1)
                           :color (zettel-color
                                   (if active-p :accent :ink-3) mode)
                           :role 'button :tab-index -1 :pointer 'hand
                           :hover-style (list :color (zettel-color :accent mode))
                           :on-press (lambda ()
                                       (when on-toggle
                                         (funcall on-toggle item-key))))
                     (list (etaf-node 'text nil (list (concat indent prefix)))))
        (etaf-node 'box
                   (list :flex-shrink 0 :height '(lh 1)
                         :color (zettel-color :ink-3 mode))
                   (list (etaf-node 'text nil (list (concat indent prefix))))))
      (etaf-node 'box
                 (append
                  (list :ref ref-sym
                        :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                        :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                        :color (zettel-color fg-role mode)
                        :font-weight (if active-p 'bold 'normal)
                        :role 'option :aria-selected active-p :tab-index 0)
                  (if active-p
                      (list :on-press
                            (lambda () (when on-pick (funcall on-pick scope-val))))
                    (list :pointer 'hand
                          :hover-style (list :color (zettel-color :accent mode))
                          :on-press
                          (lambda () (when on-pick (funcall on-pick scope-val))))))
                 (list (etaf-node 'text nil
                                  (list (zettel-views-clip
                                         display-name lbl-budget)))))
      (etaf-node 'box
                 (list :flex-shrink 0
                       :color (zettel-color (if active-p :accent :ink-3) mode)
                       :font-weight (if active-p 'bold 'normal))
                 (list (etaf-node 'text nil (list cnt-str))))))))

(provide 'zettel-views-cards)
;;; zettel-views-cards.el ends here
