;;; etaf-balatro-views-common.el --- Shared view helpers, header, cards and joker bar -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Shared presentation helpers and reusable sub-components for `etaf-balatro':
;; number/color formatting, 4x13 deck matrix projection, top header bar,
;; contextual Coach ribbon, playing card slot with 1-row selection lift, and
;; the 5-slot Joker bar with 2-slot consumables tray.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-balatro-theme)
(require 'etaf-balatro-engine)
(require 'etaf-balatro-model)
(require 'etaf-balatro-actions)

(defconst etaf-balatro--matrix-ranks '(14 13 12 11 10 9 8 7 6 5 4 3 2)
  "Descending rank order for the 4x13 Deck Matrix.")

(defun etaf-balatro--focus-ref (ref &optional buffer)
  "Move ETAF focus to REF in BUFFER's or the current mounted runtime."
  (let* ((buf-rt (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
         (cur-rt (etaf-current-runtime))
         (rt (cond
              ((and buf-rt (etaf-runtime-mounted-p buf-rt)) buf-rt)
              ((and cur-rt (etaf-runtime-mounted-p cur-rt)) cur-rt)
              (t (let ((local (etaf-runtime-for-buffer (current-buffer))))
                   (and local (etaf-runtime-mounted-p local) local))))))
    (when (and rt (etaf-runtime-host-node rt ref))
      (condition-case nil
          (etaf-focus rt ref)
        ((etaf-event-error etaf-runtime-error) nil)))))

(defun etaf-balatro--format-int (n)
  "Format integer N with thousands separators."
  (let* ((neg (< n 0))
         (digits (number-to-string (abs (round n))))
         (len (length digits))
         (parts nil)
         (i len))
    (while (> i 3)
      (push (substring digits (- i 3) i) parts)
      (setq i (- i 3)))
    (push (substring digits 0 i) parts)
    (concat (if neg "-" "") (mapconcat #'identity parts ","))))

(defun etaf-balatro--format-mult (m)
  "Format multiplier M cleanly (integer when exact, else 1 decimal)."
  (let ((n (or m 0)))
    (if (= n (round n))
        (number-to-string (round n))
      (format "%.1f" (float n)))))

(defun etaf-balatro--rarity-label (rarity)
  "Return Chinese rarity label for RARITY symbol."
  (pcase rarity
    ('rare "稀有")
    ('uncommon "罕见")
    (_ "普通")))

(defun etaf-balatro--rarity-colors (tokens rarity)
  "Return (BG BORDER TEXT) colors for Joker RARITY."
  (pcase rarity
    ('rare (list (plist-get tokens :balatro-purple-bg)
                 (plist-get tokens :balatro-purple-border)
                 (plist-get tokens :balatro-purple)))
    ('uncommon (list (plist-get tokens :balatro-cyan-bg)
                     (plist-get tokens :balatro-cyan-border)
                     (plist-get tokens :balatro-cyan)))
    (_ (list (plist-get tokens :balatro-card)
             (plist-get tokens :balatro-border)
             (plist-get tokens :balatro-muted)))))

(defun etaf-balatro--enh-color (tokens enh)
  "Return semantic accent color for enhancement ENH."
  (pcase enh
    ('glass (plist-get tokens :balatro-glass))
    ('steel (plist-get tokens :balatro-steel))
    ('foil (plist-get tokens :balatro-foil))
    ('bonus (plist-get tokens :balatro-bonus))
    ('mult (plist-get tokens :balatro-mult-fg))
    (_ (plist-get tokens :balatro-dim))))

(defun etaf-balatro--suit-color (tokens suit)
  "Return calibrated foreground color for SUIT."
  (pcase suit
    ('hearts (plist-get tokens :balatro-heart))
    ('diamonds (plist-get tokens :balatro-diamond))
    ('spades (plist-get tokens :balatro-spade))
    (_ (plist-get tokens :balatro-club))))

(defun etaf-balatro--joker-live-short (joker)
  "Return dynamic short description string for JOKER."
  (if (eq (plist-get joker :id) 'gc-collector)
      (format "成长 +%d 筹" (or (plist-get joker :bonus-chips) 0))
    (or (plist-get joker :short) "")))

(defun etaf-balatro--blind-dots (blind)
  "Return 3-element list of status symbols for Small / Big / Boss dots."
  (pcase blind
    ('small '(active pending pending))
    ('big '(done active pending))
    (_ '(done done active))))

(defun etaf-balatro--deck-matrix-row (suit deck draw-ids hand-ids)
  "Build display cells for SUIT across ranks A..2 from DECK.
Returns a list of plists (:key :label :status :enh) where status is `draw',
`hand', `used' or `missing'."
  (mapcar
   (lambda (rank)
     (let* ((matches (cl-remove-if-not
                      (lambda (c)
                        (and (eq (plist-get c :suit) suit)
                             (= (plist-get c :rank) rank)))
                      deck))
            (rlab (etaf-balatro--rank-label rank)))
       (if (null matches)
           (list :key (format "%s-%d" suit rank) :label "·" :status 'missing :enh 'none)
         (let* ((in-hand (cl-find-if (lambda (c) (memq (plist-get c :id) hand-ids)) matches))
                (in-draw (cl-find-if (lambda (c) (memq (plist-get c :id) draw-ids)) matches))
                (rep (or in-hand in-draw (car matches)))
                (enh (or (plist-get rep :enhancement) 'none))
                (badge (plist-get (etaf-balatro--enhancement-info enh) :badge))
                (extra (if (> (length matches) 1) (format "×%d" (length matches)) ""))
                (status (cond (in-hand 'hand) (in-draw 'draw) (t 'used))))
           (list :key (format "%s-%d" suit rank)
                 :label (concat rlab badge extra)
                 :status status
                 :enh enh)))))
   etaf-balatro--matrix-ranks))

;; ---------------------------------------------------------------------------
;; Top Header Bar
;; ---------------------------------------------------------------------------

(defun etaf-balatro--header-dot-nodes (dots tokens)
  "Build blind progress dot view nodes for DOTS using TOKENS."
  (cl-loop for st in dots for idx from 0
           collect
           (let ((st st) (idx idx))
             (etaf-view
              (text :key idx
                    :color (pcase st
                             ('done (plist-get tokens :balatro-green))
                             ('active (plist-get tokens :balatro-gold))
                             (_ (plist-get tokens :balatro-border-strong)))
                    (expr (if (eq st 'pending) "○" "●")))))))

(defun etaf-balatro--header-speed-nodes (session speed tokens)
  "Build speed capsule segment nodes for SESSION at SPEED using TOKENS."
  (mapcar
   (lambda (sp)
     (let* ((val (car sp))
            (lbl (cdr sp))
            (active (= speed val)))
       (etaf-view
        (box :key lbl :role 'button :tab-index 0
             :aria-label (format "播放速度 %s" lbl)
             :padding-inline '(ch 1)
             :background-color (if active
                                   (plist-get tokens :balatro-chips-bg)
                                 (plist-get tokens :balatro-card))
             :color (if active
                        (plist-get tokens :balatro-chips-fg)
                      (plist-get tokens :balatro-muted))
             :font-weight (if active 'bold 'normal)
             :pointer (unless active 'hand)
             :hover-style (unless active
                            (list :background-color (plist-get tokens :balatro-hover)))
             :on-press (lambda () (etaf-balatro-set-speed session val))
          (text (expr lbl))))))
   '((1.0 . "1×") (2.0 . "2×") (4.0 . "4×"))))

(etaf-define-component etaf-balatro--header (&key session tokens compact medium-p)
  "Render top navigation bar with blind dots, speed capsule, guide and theme."
  :render
  (let* ((seed (etaf-value (plist-get session :seed)))
         (speed (etaf-value (plist-get session :speed)))
         (appearance (etaf-value (plist-get session :appearance)))
         (phase (etaf-value (plist-get session :phase)))
         (ante (etaf-value (plist-get session :ante)))
         (blind (etaf-value (plist-get session :blind)))
         (blind-name (etaf-value (plist-get session :blind-name)))
         (dots (etaf-balatro--blind-dots blind))
         (tight (or compact medium-p))
         (btn-bdr (list '(px 1) 'solid (plist-get tokens :balatro-border-strong))))
    (etaf-view
     (flex :class "balatro-header" :width 'stretch :height '(lh 1) :flex-shrink 0
           :align-items 'center :justify-content 'space-between
           :padding-inline (if tight '(ch 1) '(ch 3)) :column-gap '(ch 2)
           :background-color (plist-get tokens :balatro-header)
           :border-bottom (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (row :item-gap (if tight '(ch 1) '(ch 2)) :cross-align 'center
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               "♠ ETAF BALATRO")
         (text :if (not compact)
               :color (if (eq phase 'shop)
                          (plist-get tokens :balatro-green)
                        (plist-get tokens :balatro-muted))
               :font-weight (if (eq phase 'shop) 'bold 'normal)
               (expr (if (eq phase 'shop)
                         (format "过关商店 · 阶段 %d / 8" ante)
                       (format "阶段 %d / 8 · %s" ante blind-name))))
         (row :if (not compact) :item-gap '(ch 1) :cross-align 'center
           (expr (etaf-balatro--header-dot-nodes dots tokens)))
         (text :if (not tight)
               :color (plist-get tokens :balatro-dim)
               (expr (format "种子 #%d" seed))))
       (row :item-gap '(ch 1) :cross-align 'center
         (row :if (not (eq phase 'shop)) :item-gap '(ch 0) :cross-align 'center
              :background-color (plist-get tokens :balatro-card)
              :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
           (expr (etaf-balatro--header-speed-nodes session speed tokens)))
         (etaf-ui-button :ref 'balatro-guide-btn
                      :label (cond (compact "指引") (medium-p "指引 · g") (t "新手指引 · g"))
                      :variant 'secondary :border btn-bdr
                      :on-press (lambda () (etaf-balatro-open-guide session 0)))
         (etaf-ui-button :ref 'balatro-theme-btn
                      :label (cond (compact "主题") (medium-p "主题 · t")
                                   (t (etaf-balatro--appearance-label appearance)))
                      :variant 'secondary :border btn-bdr
                      :on-press (lambda () (etaf-balatro-toggle-appearance session)))
         (etaf-ui-button :if (not tight) :ref 'balatro-help-btn
                      :label "? 帮助" :variant 'ghost
                      :on-press #'etaf-help)
         (etaf-ui-button :ref 'balatro-restart-btn
                      :label (if tight "新局" "新开局")
                      :variant 'secondary
                      :bgcolor (plist-get tokens :balatro-card-alt)
                      :color (plist-get tokens :balatro-fg)
                      :border btn-bdr
                      :on-press (lambda () (etaf-balatro-restart session))))))))

;; ---------------------------------------------------------------------------
;; Joker Passive Bar & 2-Slot Planet/Tarot Consumables Tray
;; ---------------------------------------------------------------------------

(defun etaf-balatro--joker-slot-node
    (session idx joker sel-idx active-uid active-ev shop-mode animating slot-h slot-pad tokens)
  "Render one owned or empty Joker slot node at IDX."
  (if (null joker)
      (etaf-view
       (flex :flex-direction 'column :key (format "empty-%d" idx)
             :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
             :height slot-h :align-items 'center :justify-content 'center
             :background-color (plist-get tokens :balatro-empty-bg)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (text :color (plist-get tokens :balatro-dim)
               (expr (format "空槽 %d" (1+ idx))))))
    (let* ((uid (plist-get joker :uid))
           (pulsing (and active-uid (equal uid active-uid)))
           (selected (and (not pulsing) (= idx sel-idx)))
           (r-colors (etaf-balatro--rarity-colors tokens (plist-get joker :rarity)))
           (bg (if pulsing (plist-get tokens :balatro-gold-bg) (nth 0 r-colors)))
           (border (cond
                    (pulsing (plist-get tokens :balatro-gold-border))
                    (selected (plist-get tokens :balatro-chips-border))
                    (t (nth 1 r-colors))))
           (rarity-lbl (etaf-balatro--rarity-label (plist-get joker :rarity)))
           (tag-text (cond
                      (pulsing (or (and active-ev (plist-get active-ev :tag)) "触发!"))
                      (shop-mode (format "%s · 卖 $%d" rarity-lbl
                                         (etaf-balatro--joker-sell-price joker)))
                      (t (format "槽 %d · %s" (1+ idx) rarity-lbl)))))
      (etaf-view
       (column :key uid :ref (intern (format "balatro-joker-%d" idx))
               :role 'button :tab-index -1
               :aria-label (format "小丑 %s：%s"
                                   (plist-get joker :name)
                                   (plist-get joker :desc))
               :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :height slot-h :padding slot-pad :item-gap '(lh 0)
               :background-color bg
               :border (list '(px 1) 'solid border)
               :pointer (unless (or selected pulsing animating) 'hand)
               :on-press (let ((i idx))
                           (lambda () (etaf-balatro-select-joker session i)))
         (text :color (if pulsing (plist-get tokens :balatro-gold)
                        (plist-get tokens :balatro-fg))
               :font-weight 'bold
               (expr (plist-get joker :name)))
         (text :color (nth 2 r-colors)
               (expr (etaf-balatro--joker-live-short joker)))
         (text :color (if pulsing (plist-get tokens :balatro-gold)
                        (plist-get tokens :balatro-dim))
               :font-weight (if pulsing 'bold 'normal)
               (expr tag-text)))))))

(defun etaf-balatro--consumable-slot-node (session idx item animating slot-h slot-pad tokens)
  "Render one wide-layout consumable slot node at IDX."
  (let ((key-lbl (if (= idx 0) "[u]" "[U]")))
    (if (null item)
        (etaf-view
         (flex :flex-direction 'column :key (format "c-empty-%d" idx)
               :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :height slot-h :align-items 'center :justify-content 'center
               :background-color (plist-get tokens :balatro-empty-bg)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
           (text :color (plist-get tokens :balatro-dim)
                 (expr (format "空槽 %d" (1+ idx))))))
      (let* ((tarot-p (eq (plist-get item :kind) 'tarot))
             (bg (if tarot-p (plist-get tokens :balatro-purple-bg)
                   (plist-get tokens :balatro-cyan-bg)))
             (bdr (if tarot-p (plist-get tokens :balatro-purple-border)
                    (plist-get tokens :balatro-cyan-border)))
             (title-col (if tarot-p (plist-get tokens :balatro-purple)
                          (plist-get tokens :balatro-cyan)))
             (sub (if tarot-p
                      (pcase (plist-get item :effect)
                        ('destroy "销毁废牌")
                        ('suit "转 ♥ 红桃")
                        (_ (format "锻造%s"
                                   (plist-get (etaf-balatro--enhancement-info
                                               (plist-get item :enhancement))
                                              :name))))
                    (format "%s升1级" (plist-get item :hand-name))))
             (hint (if tarot-p (format "%s 选牌用" key-lbl) (format "%s 立即用" key-lbl))))
        (etaf-view
         (column :key (plist-get item :uid)
                 :ref (intern (format "balatro-consumable-%d" idx))
                 :role 'button :tab-index -1
                 :aria-label (format "使用消耗品 %s：%s"
                                     (plist-get item :name)
                                     (or (plist-get item :desc) ""))
                 :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :height slot-h :padding slot-pad :item-gap '(lh 0)
                 :background-color bg
                 :border (list '(px 1) 'solid bdr)
                 :pointer (unless animating 'hand)
                 :on-press (lambda () (etaf-balatro-use-consumable session idx))
           (text :color title-col :font-weight 'bold (expr (plist-get item :name)))
           (text :color (plist-get tokens :balatro-fg) (expr sub))
           (text :color (plist-get tokens :balatro-muted) (expr hint))))))))

(defun etaf-balatro--consumable-mini-node (session idx item animating tokens)
  "Render one compact-layout consumable pill at IDX."
  (let ((key-lbl (if (= idx 0) "[u]" "[U]")))
    (if (null item)
        (etaf-view
         (text :key (format "c-mini-empty-%d" idx)
               :color (plist-get tokens :balatro-dim)
               (expr (format "%s 空槽" key-lbl))))
      (let* ((tarot-p (eq (plist-get item :kind) 'tarot))
             (bg (if tarot-p (plist-get tokens :balatro-purple-bg)
                   (plist-get tokens :balatro-cyan-bg)))
             (bdr (if tarot-p (plist-get tokens :balatro-purple-border)
                    (plist-get tokens :balatro-cyan-border)))
             (fg (if tarot-p (plist-get tokens :balatro-purple)
                   (plist-get tokens :balatro-cyan))))
        (etaf-view
         (box :key (plist-get item :uid)
              :ref (intern (format "balatro-consumable-%d" idx))
              :role 'button :tab-index -1
              :padding-inline '(ch 1)
              :background-color bg :color fg :font-weight 'bold
              :border (list '(px 1) 'solid bdr)
              :pointer (unless animating 'hand)
              :on-press (lambda () (etaf-balatro-use-consumable session idx))
           (text (expr (format "%s %s" key-lbl (plist-get item :name))))))))))

(etaf-define-component etaf-balatro--joker-bar
    (&key session tokens shop-mode narrow-p medium-p short-p extra-tall-p)
  "Render the 5-slot Joker bar and 2-slot Planet/Tarot consumables tray."
  :render
  (let* ((jokers (etaf-value (plist-get session :jokers)))
         (sel-idx (or (etaf-value (plist-get session :selected-joker-index)) 0))
         (active-uid (etaf-value (plist-get session :active-joker-uid)))
         (active-ev (etaf-value (plist-get session :active-event)))
         (consumables (etaf-value (plist-get session :consumables)))
         (animating (etaf-value (plist-get session :animating)))
         (compact-cons-p (or narrow-p medium-p))
         (panel-pad (if (and (or extra-tall-p shop-mode)
                             (not short-p) (not compact-cons-p))
                        '((lh 1) (ch 2))
                      '((lh 0) (ch 2))))
         (slot-h (if short-p '(lh 3) '(lh 5)))
         (slot-pad (if (or short-p compact-cons-p) '((lh 0) (ch 1)) '((lh 1) (ch 1))))
         (joker-nodes
          (cl-loop for i below etaf-balatro--max-jokers
                   collect (etaf-balatro--joker-slot-node
                            session i (nth i jokers) sel-idx active-uid active-ev
                            shop-mode animating slot-h slot-pad tokens)))
         (cons-nodes
          (cl-loop for i below etaf-balatro--max-consumables
                   collect (if compact-cons-p
                               (etaf-balatro--consumable-mini-node
                                session i (nth i consumables) animating tokens)
                             (etaf-balatro--consumable-slot-node
                              session i (nth i consumables) animating slot-h slot-pad tokens))))
         (hint-text (cond
                     (medium-p (if shop-mode "[ , / . ] 调序 · [x] 卖" "[ , / . ] 调序"))
                     (shop-mode "[ , / . ] 调序 · [x] 卖出回血")
                     (t "从左到右结算 · [ , / . ] 调序（+倍率放 ×倍率左侧）"))))
    (etaf-view
     (flex :class "balatro-joker-row" :width 'stretch :flex-shrink 0
           :flex-direction (if compact-cons-p 'column 'row)
           :column-gap '(ch 2) :row-gap '(lh 0) :align-items 'stretch
       (column :flex-grow (if compact-cons-p 0 5)
               :flex-basis (if compact-cons-p 'auto '(ch 0))
               :min-width '(ch 0) :width (if compact-cons-p 'stretch 'auto)
               :padding panel-pad :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-surface)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
         (flex :width 'stretch :justify-content 'space-between :align-items 'center
           (row :item-gap '(ch 2)
             (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
                   (expr (format "小丑被动槽 (%d / %d)"
                                 (length jokers) etaf-balatro--max-jokers)))
             (text :if (not narrow-p) :color (plist-get tokens :balatro-dim)
                   (expr hint-text)))
           (row :if (and (> (length jokers) 0) (not animating)) :item-gap '(ch 1)
             (etaf-ui-button :if (> (length jokers) 1)
                          :ref 'balatro-joker-left :label "← 移" :variant 'ghost
                          :on-press (lambda () (etaf-balatro-move-joker session -1)))
             (etaf-ui-button :if (> (length jokers) 1)
                          :ref 'balatro-joker-right :label "移 →" :variant 'ghost
                          :on-press (lambda () (etaf-balatro-move-joker session 1)))
             (etaf-ui-button :if shop-mode
                          :ref 'balatro-joker-sell :label "出售 · x" :variant 'ghost
                          :color (plist-get tokens :balatro-mult-fg)
                          :on-press (lambda () (etaf-balatro-sell-joker session)))))
         (flex :width 'stretch :column-gap (if compact-cons-p '(ch 1) '(ch 2))
           (expr joker-nodes)))
       (column :if (not compact-cons-p)
               :flex-grow 2 :flex-basis '(ch 0) :min-width '(ch 30)
               :padding panel-pad :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-surface)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
         (text :color (plist-get tokens :balatro-cyan) :font-weight 'bold
               (expr (format "消耗品槽 (%d / %d)" (length consumables)
                             etaf-balatro--max-consumables)))
         (flex :width 'stretch :column-gap '(ch 2) (expr cons-nodes)))
       (flex :if compact-cons-p :width 'stretch :align-items 'center
             :justify-content 'space-between :padding '((lh 0) (ch 2)) :column-gap '(ch 2)
             :background-color (plist-get tokens :balatro-surface)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
         (text :color (plist-get tokens :balatro-cyan) :font-weight 'bold
               (expr (format "消耗品 (%d/%d)" (length consumables)
                             etaf-balatro--max-consumables)))
         (row :item-gap '(ch 2) :cross-align 'center (expr cons-nodes)))))))

;; ---------------------------------------------------------------------------
;; Contextual Smart Coach Ribbon
;; ---------------------------------------------------------------------------

(etaf-define-component etaf-balatro--coach-bar (&key session tokens)
  "Render the unobtrusive live Coach hint ribbon with a 1-click hide toggle."
  :render
  (let ((enabled (etaf-value (plist-get session :coach-enabled))))
    (etaf-value (plist-get session :phase))
    (etaf-value (plist-get session :animating))
    (etaf-value (plist-get session :jokers))
    (etaf-value (plist-get session :hand))
    (etaf-value (plist-get session :selected-ids))
    (etaf-value (plist-get session :consumables))
    (etaf-value (plist-get session :discards-left))
    (etaf-value (plist-get session :score))
    (etaf-value (plist-get session :target))
    (etaf-value (plist-get session :money))
    (etaf-value (plist-get session :boss-trait))
    (etaf-value (plist-get session :hand-levels))
    (let ((hint (when enabled (etaf-balatro--session-coach-hint session))))
      (etaf-view
       (flex :if (and enabled hint) :class "balatro-coach-bar"
             :width 'stretch :align-items 'center :justify-content 'space-between
             :padding '((lh 0) (ch 2)) :column-gap '(ch 2) :flex-shrink 0
             :background-color (plist-get tokens :balatro-coach-bg)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-coach-border))
         (flex :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :column-gap '(ch 1) :align-items 'center
           (box :flex-shrink 0
             (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                   "★ 实战提示:"))
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :wrap-mode 'word
             (text :color (plist-get tokens :balatro-fg) (expr hint))))
         (etaf-ui-button :ref 'balatro-coach-hide-btn
                      :label "[G] 收起" :variant 'ghost
                      :on-press (lambda () (etaf-balatro-toggle-coach session))))))))

;; ---------------------------------------------------------------------------
;; Card Slot with Physical 1-Row Lift on Selection
;; ---------------------------------------------------------------------------

(defun etaf-balatro--card-face-lines (rank suit columns lines)
  "Return LINES fixed-width strings depicting RANK and SUIT across COLUMNS."
  (let* ((glyph (etaf-balatro--suit-glyph suit))
         (corner (concat (or rank "") " " glyph))
         (cw (string-width corner))
         (gw (string-width glyph))
         (blank (make-string columns ?\s))
         (rows (make-list lines blank)))
    (setcar rows (concat " " corner (make-string (max 0 (- columns 1 cw)) ?\s)))
    (when (> lines 2)
      (let* ((lpad (max 1 (/ (- columns gw) 2)))
             (rpad (max 0 (- columns lpad gw))))
        (setf (nth (/ lines 2) rows)
              (concat (make-string lpad ?\s) glyph (make-string rpad ?\s)))))
    (when (> lines 3)
      (let ((lpad (max 1 (- columns cw 1))))
        (setf (nth (1- lines) rows)
              (concat (make-string lpad ?\s) corner " "))))
    rows))

(defun etaf-balatro--card-frame-node
    (card selected lit tokens card-cols card-lines card-pad-v interactive-p on-press ref)
  "Build the clickable card face box node for CARD."
  (let* ((rank (etaf-balatro--rank-label (plist-get card :rank)))
         (suit (plist-get card :suit))
         (ink (if (memq suit '(hearts diamonds))
                  (plist-get tokens :ui-playing-card-red)
                (plist-get tokens :ui-playing-card-black)))
         (card-face-bg (if lit
                           (plist-get tokens :ui-playing-card-selected-bg)
                         (plist-get tokens :ui-playing-card-bg)))
         (card-border (if lit
                          (plist-get tokens :ui-playing-card-selected-border)
                        (plist-get tokens :ui-playing-card-border)))
         (card-pad (if card-pad-v '((lh 1) (ch 1)) '((lh 0) (ch 0))))
         (face-rows (etaf-balatro--card-face-lines rank suit card-cols card-lines)))
    (etaf-view
     (box :ref ref
          :role (when interactive-p 'button)
          :tab-index (when interactive-p -1)
          :aria-label (format "%s%s" (etaf-balatro--card-label card)
                              (if selected "（已选）" ""))
          :help-echo (when interactive-p
                       (format "%s（点击%s）"
                               (etaf-balatro--card-label card)
                               (if selected "取消选中" "选中")))
          :background-color card-face-bg :color ink :padding card-pad
          :border (list '(px 1) 'solid card-border)
          :pointer (when interactive-p 'hand)
          :hover-style (when (and interactive-p (not selected))
                         (list :background-color
                               (plist-get tokens :ui-playing-card-hover-bg)
                               :color ink))
          :on-press (when interactive-p on-press)
       (column :width (list 'ch card-cols) :item-gap '(lh 0)
         (text :for (row-idx (number-sequence 0 (1- card-lines)))
               :key row-idx :color ink
               (expr (nth row-idx face-rows))))))))

(etaf-define-component etaf-balatro--card-slot
    (&key card selected active lift-p badge-text caption caption-color
          tokens card-cols card-lines card-pad-v disabled on-press ref)
  "Render one whole-surface clickable playing card with 1-row padding and lift."
  :render
  (let* ((enh (or (plist-get card :enhancement) 'none))
         (sub-text (or caption ""))
         (sub-color (or caption-color
                        (cond
                         ((or active selected) (plist-get tokens :balatro-gold))
                         ((not (eq enh 'none)) (etaf-balatro--enh-color tokens enh))
                         (t (plist-get tokens :balatro-muted)))))
         (lit (or selected active))
         (interactive-p (and on-press (not disabled)))
         (card-frame (etaf-balatro--card-frame-node
                      card selected lit tokens card-cols card-lines
                      card-pad-v interactive-p on-press ref)))
    (if lift-p
        (etaf-view
         (column :cross-align 'center :item-gap '(lh 0)
           (box :height '(lh 1)
             (expr
              (when selected
                (etaf-view
                 (text :color (plist-get tokens :balatro-gold) :font-weight 'bold "▲")))))
           (box :if (not selected) :height '(lh 1))
           (expr card-frame)
           (box :if selected :height '(lh 1))
           (text :color sub-color :font-weight (if selected 'bold 'normal)
                 (expr sub-text))))
      (etaf-view
       (column :cross-align 'center :item-gap '(lh 0)
         (box :height '(lh 1)
           (expr
            (when badge-text
              (etaf-view
               (box :padding-inline '(ch 1)
                    :background-color (if active (plist-get tokens :balatro-mult-bg)
                                        (plist-get tokens :balatro-card))
                    :color (if active (plist-get tokens :balatro-gold)
                             (plist-get tokens :balatro-muted))
                    :font-weight 'bold
                 (text (expr badge-text)))))))
         (expr card-frame)
         (text :color sub-color :font-weight (if lit 'bold 'normal)
               (expr sub-text)))))))

(provide 'etaf-balatro-views-common)
;;; etaf-balatro-views-common.el ends here
