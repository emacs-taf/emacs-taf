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
    (cid title untitled-p pinned archived title-budget card-bg-role mode actions)
  "Render top 1-lh title + pin button row for card CID."
  (let ((pin-ref (intern (concat "zettel-card-pin-" cid)))
        (on-pin (plist-get actions :on-toggle-pin)))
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
                    (_ (zettel-color :ink-1 mode))))
     (list (etaf-node 'text nil (list line))))))

(defun zettel-views--a6-card-footer (card tag-chips tag-budget right-meta mode)
  "Render bottom 1-lh tag chips + metadata row for CARD."
  (let ((archived (plist-get card :archived))
        (source (plist-get card :source)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :gap '((lh 0) (ch 1)))
     (list
      (if tag-chips
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'center
                 :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :height '(lh 1) :overflow 'hidden :gap '((lh 0) (ch 1)))
           tag-chips)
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
          focused-p inbound-cnt active-scope mode actions)
  "Render one row-fitted borderless paper card for the 2D Card Wall."
  (let* ((cid (plist-get card :id))
         (ref (intern (concat "zettel-wall-" cid)))
         (explicit-title (string-trim (or (plist-get card :title) "")))
         (untitled-p (string-empty-p explicit-title))
         (title (plist-get card :display-title))
         (pinned (plist-get card :pinned))
         (archived (plist-get card :archived))
         (card-bg-role (if focused-p :card-focus :card))
         (link-cnt (+ (length (plist-get card :links)) (or inbound-cnt 0)))
         (inner-cols (max 18 (- card-cols 5)))
         (title-budget (max 12 (- inner-cols 5)))
         (body-rows (max 2 row-body-lines))
         (card-rows (+ body-rows 6))
         (pad-rows (max 0 (- body-rows (length excerpts))))
         (tags (plist-get card :tags))
         (right-meta
          (cond
           (archived "R Restore")
           ((> link-cnt 0) (format "⇄ %d" link-cnt))
           (t (let ((u (or (plist-get card :updated) "")))
                (if (>= (length u) 10) (substring u 5 10) u)))))
         (tag-budget (max 10 (- inner-cols (string-width right-meta) 2)))
         (tag-chips (and tags
                         (zettel-views--card-tag-chips
                          cid tags active-scope tag-budget mode actions)))
         (on-restore (plist-get actions :on-restore-card))
         (on-open (plist-get actions :on-open-card)))
    (etaf-node
     'column
     (list :width (list 'px card-px)
           :height (list 'lh card-rows)
           :flex-shrink 0 :box-sizing 'border-box :overflow 'hidden
           :item-gap '(lh 0) :padding '((lh 1) (ch 2))
           :background-color (zettel-color card-bg-role mode)
           :border-left (zettel-views-focus-stripe focused-p mode card-bg-role)
           :ref ref :role 'button :tab-index 0 :pointer 'hand
           :on-press (lambda ()
                       (if archived
                           (when on-restore (funcall on-restore cid))
                         (when on-open (funcall on-open cid)))))
     (append
      (list (zettel-views--a6-card-header
             cid title untitled-p pinned archived
             title-budget card-bg-role mode actions)
            (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (mapcar (lambda (pair) (zettel-views--a6-excerpt-row pair inner-cols mode))
              excerpts)
      (cl-loop repeat pad-rows
               collect (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (list (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
            (zettel-views--a6-card-footer
             card tag-chips tag-budget right-meta mode))))))

(etaf-define-component zettel-card-item
    (&key model card excerpts card-px card-cols row-body-lines
          inbound-cnt active-scope mode actions)
  "Isolated reactive card leaf; moving `:selected-id' dirties only 2 cards."
  :bindings
  ((focused-ref
    (let ((cid (plist-get card :id))
          (sel-ref (plist-get model :selected-id)))
      (etaf-computed (lambda () (equal (etaf-value sel-ref) cid))))))
  :render
  (zettel-views-a6-card
   card excerpts card-px card-cols row-body-lines
   (etaf-value focused-ref) inbound-cnt active-scope mode actions))

(provide 'zettel-views-cards)
;;; zettel-views-cards.el ends here
