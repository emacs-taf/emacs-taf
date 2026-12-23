;;; etaf-balatro-views-shop.el --- Shop and run summary views for ETAF Balatro -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Post-blind shop interface (payout summary, next-blind preview, economy
;; counters, mini 52-card deck overview, 4-item shelf) and Victory/Game Over
;; summary screen for `etaf-balatro'.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-balatro-theme)
(require 'etaf-balatro-engine)
(require 'etaf-balatro-model)
(require 'etaf-balatro-actions)
(require 'etaf-balatro-views-common)

;; ---------------------------------------------------------------------------
;; Shop Left Column Cards
;; ---------------------------------------------------------------------------

(defun etaf-balatro--shop-payout-card (payout money card-pad tokens)
  "Build the blind clearance payout summary card."
  (etaf-view
   (column :width 'stretch :padding card-pad :item-gap '(lh 0)
           :background-color (plist-get tokens :balatro-green-bg)
           :border (list '(px 1) 'solid (plist-get tokens :balatro-green-border))
     (text :color (plist-get tokens :balatro-green) :font-weight 'bold
           (expr (format "✓ 阶段 %d · %s 已通关"
                         (or (plist-get payout :ante) 1)
                         (or (plist-get payout :blind-name) "盲注"))))
     (text :color (plist-get tokens :balatro-fg)
           (expr (format "赏金 $%d + 余手 $%d + 利息 $%d"
                         (or (plist-get payout :reward) 0)
                         (or (plist-get payout :hand-bonus) 0)
                         (or (plist-get payout :interest) 0))))
     (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
           (expr (format "本关入账 +$%d · 现持有 $%d"
                         (or (plist-get payout :total) 0) money))))))

(defun etaf-balatro--shop-next-blind-card (next-spec tight card-pad tokens)
  "Build the next-blind preview card when NEXT-SPEC is non-nil."
  (when next-spec
    (let* ((bt (plist-get next-spec :boss-trait))
           (desc (if bt
                     (format "Boss 词条「%s」：%s"
                             (plist-get bt :name) (plist-get bt :desc))
                   (format (if tight "通关赏金 $%d · 强化构筑"
                             "通关赏金 $%d · 提前构筑小丑与塔罗")
                           (plist-get next-spec :reward)))))
      (etaf-view
       (column :width 'stretch :padding card-pad :item-gap '(lh 0)
               :background-color (if bt (plist-get tokens :balatro-boss-bg)
                                   (plist-get tokens :balatro-gold-bg))
               :border (list '(px 1) 'solid
                             (if bt (plist-get tokens :balatro-boss-border)
                               (plist-get tokens :balatro-gold-border)))
         (text :color (if bt (plist-get tokens :balatro-boss-fg)
                        (plist-get tokens :balatro-gold))
               :font-weight 'bold
               (expr (format "下一关：阶段 %d · %s"
                             (plist-get next-spec :ante)
                             (plist-get next-spec :name))))
         (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
               (expr (format "目标分数  %s"
                             (etaf-balatro--format-int (plist-get next-spec :target)))))
         (box :width 'stretch :wrap-mode 'word
           (text :color (if bt (plist-get tokens :balatro-boss-fg)
                          (plist-get tokens :balatro-muted))
                 (expr desc))))))))

(defun etaf-balatro--shop-deck-suit-rows (deck tokens)
  "Build compact 4-suit deck overview rows for DECK."
  (mapcar
   (lambda (suit)
     (let* ((cnt (cl-count suit deck :key (lambda (c) (plist-get c :suit))))
            (cells (etaf-balatro--deck-matrix-row suit deck nil nil))
            (row-str (mapconcat (lambda (c) (plist-get c :label)) cells " ")))
       (etaf-view
        (flex :key suit :width 'stretch :column-gap '(ch 1)
          (box :flex-shrink 0
            (text :color (etaf-balatro--suit-color tokens suit) :font-weight 'bold
                  (expr (format "%s %2d" (etaf-balatro--suit-glyph suit) cnt))))
          (text :color (plist-get tokens :balatro-muted) (expr row-str))))))
   '(spades hearts diamonds clubs)))

(defun etaf-balatro--shop-deck-card (session deck records narrow-p short-p card-pad tokens)
  "Build the shop mini 52-card deck overview and lifetime stats card."
  (let* ((enhanced (cl-remove-if
                    (lambda (c) (eq (plist-get c :enhancement) 'none))
                    deck))
         (enh-text
          (if enhanced
              (mapconcat
               (lambda (c)
                 (format "%s [%s]"
                         (etaf-balatro--card-label c)
                         (plist-get (etaf-balatro--enhancement-info
                                     (plist-get c :enhancement))
                                    :short)))
               (cl-subseq enhanced 0 (min 4 (length enhanced)))
               " · ")
            "暂无（买右方塔罗卡带进战斗定向锻造）")))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch
           :flex-grow (if narrow-p 0 1) :min-height '(lh 9)
           :padding card-pad :row-gap '(lh 1) :overflow 'hidden
           :background-color (plist-get tokens :balatro-surface)
           :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
         (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
               (expr (format "完整牌库速览 (%d 张)" (length deck))))
         (etaf-ui-button :ref 'balatro-shop-deck-mini :label "[v] 矩阵" :variant 'ghost
                      :on-press (lambda () (etaf-balatro-toggle-modal session 'deck))))
       (column :width 'stretch :item-gap '(lh 0)
         (expr (etaf-balatro--shop-deck-suit-rows deck tokens)))
       (column :width 'stretch :item-gap '(lh 0) :padding-top '(lh 1)
               :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               (expr (format "已锻造强化牌 (%d 张)" (length enhanced))))
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-muted) (expr enh-text))))
       (column :if (not short-p) :width 'stretch :item-gap '(lh 0) :padding-top '(lh 1)
               :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (text :color (plist-get tokens :balatro-dim)
               (expr (format "最高 %s · %d 胜 · 最佳 %d/8"
                             (etaf-balatro--format-int (or (plist-get records :best-hand-score) 0))
                             (or (plist-get records :wins) 0)
                             (or (plist-get records :best-ante) 1)))))))))

(defun etaf-balatro--shop-left-column
    (session payout next-spec money deck records narrow-p short-p tight card-pad tokens)
  "Build the left summary column for the shop screen."
  (let ((next-interest (min 5 (/ (max 0 money) 5)))
        (box-bg (plist-get tokens :balatro-surface))
        (box-bdr (list '(px 1) 'solid (plist-get tokens :balatro-border))))
    (etaf-view
     (flex :flex-direction 'column
           :width (if narrow-p 'stretch '(% 24))
           :min-width (unless narrow-p '(ch 34))
           :max-width (unless narrow-p '(ch 50))
           :height (if narrow-p 'auto 'stretch) :flex-shrink 0
           :row-gap (if short-p '(lh 0) '(lh 1))
       (expr (etaf-balatro--shop-payout-card payout money card-pad tokens))
       (expr (etaf-balatro--shop-next-blind-card next-spec tight card-pad tokens))
       (flex :width 'stretch :column-gap '(ch 2)
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :padding card-pad :background-color box-bg :border box-bdr
           (text :color (plist-get tokens :balatro-muted) "当前金币")
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                 (expr (format "$%d" money))))
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :padding card-pad :background-color box-bg :border box-bdr
           (text :color (plist-get tokens :balatro-muted) "下关利息")
           (text :color (plist-get tokens :balatro-green) :font-weight 'bold
                 (expr (format "+$%d (每 $5)" next-interest)))))
       (expr (etaf-balatro--shop-deck-card
              session deck records narrow-p short-p card-pad tokens))))))

;; ---------------------------------------------------------------------------
;; Shop Shelf Item & Main Shop View
;; ---------------------------------------------------------------------------

(defun etaf-balatro--shop-item-style (item tokens tight)
  "Return style plist for shop ITEM using TOKENS and TIGHT layout flag."
  (let* ((kind (plist-get item :kind))
         (rare-p (eq (plist-get item :rarity) 'rare)))
    (list :card-bg (pcase kind
                     ('planet (plist-get tokens :balatro-cyan-bg))
                     ('tarot (plist-get tokens :balatro-purple-bg))
                     (_ (plist-get tokens :balatro-card)))
          :accent (pcase kind
                    ('planet (plist-get tokens :balatro-cyan-border))
                    ('tarot (plist-get tokens :balatro-purple-border))
                    (_ (if rare-p (plist-get tokens :balatro-purple-border)
                         (plist-get tokens :balatro-border-strong))))
          :badge-bg (if (memq kind '(planet tarot))
                        (plist-get tokens :balatro-surface)
                      (plist-get tokens :balatro-chips-bg))
          :badge-fg (pcase kind
                      ('planet (plist-get tokens :balatro-cyan))
                      ('tarot (plist-get tokens :balatro-purple))
                      (_ (if rare-p (plist-get tokens :balatro-purple)
                           (plist-get tokens :balatro-chips-fg))))
          :type-label (if tight
                          (pcase kind ('planet "行星") ('tarot "塔罗") (_ "小丑"))
                        (pcase kind
                          ('planet "行星 · 升级")
                          ('tarot "塔罗 · 锻造")
                          (_ (format "小丑 · %s"
                                     (etaf-balatro--rarity-label
                                      (plist-get item :rarity)))))))))

(defun etaf-balatro--shop-item-card (session idx item money tight tokens)
  "Build one clickable shop shelf item card at IDX."
  (let* ((sold (plist-get item :sold))
         (cost (plist-get item :cost))
         (kind (plist-get item :kind))
         (can-buy (and (not sold) (>= money cost)))
         (st (etaf-balatro--shop-item-style item tokens tight))
         (btn-label (cond
                     (sold "已售罄")
                     (tight (format "[%d] $%d" (1+ idx) cost))
                     ((eq kind 'planet) (format "[%d] 立即升级 · $%d" (1+ idx) cost))
                     ((eq kind 'tarot) (format "[%d] 收入槽位 · $%d" (1+ idx) cost))
                     (t (format "[%d] 购买 · $%d" (1+ idx) cost))))
         (primary-p (and can-buy (= idx 0)))
         (cta-bg (cond (primary-p (plist-get tokens :ui-button-primary-bg))
                       (can-buy (plist-get tokens :balatro-card-alt))
                       (t (plist-get tokens :balatro-surface))))
         (cta-fg (cond (primary-p (plist-get tokens :ui-button-primary-fg))
                       (can-buy (plist-get tokens :balatro-fg))
                       (t (plist-get tokens :balatro-dim))))
         (cta-bdr (cond (primary-p (plist-get tokens :ui-button-primary-bg))
                        (can-buy (plist-get tokens :balatro-border-strong))
                        (t (plist-get tokens :balatro-border-soft)))))
    (etaf-view
     (flex :key (plist-get item :uid)
           :ref (intern (format "balatro-shop-buy-%d" idx))
           :role (when can-buy 'button) :tab-index (when can-buy -1)
           :aria-label (format "%s（%s）" (plist-get item :name) btn-label)
           :help-echo (when can-buy (format "点击购买 %s（$%d）" (plist-get item :name) cost))
           :pointer (when can-buy 'hand)
           :on-press (when can-buy (lambda () (etaf-balatro-buy-shop-item session idx)))
           :flex-direction 'column :justify-content 'space-between
           :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
           :padding (if tight '((lh 0) (ch 1)) '((lh 1) (ch 2)))
           :row-gap (if tight '(lh 0) '(lh 1))
           :background-color (if sold (plist-get tokens :balatro-empty-bg)
                               (plist-get st :card-bg))
           :border (list '(px 1) 'solid
                         (if sold (plist-get tokens :balatro-border-soft)
                           (plist-get st :accent)))
       (column :width 'stretch :item-gap '(lh 1)
         (flex :width 'stretch :justify-content 'space-between :align-items 'center
           (box :padding-inline '(ch 1)
                :background-color (plist-get st :badge-bg)
                :color (plist-get st :badge-fg) :font-weight 'bold
             (text (expr (plist-get st :type-label))))
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                 (expr (format "$%d" cost))))
         (column :width 'stretch :item-gap '(lh 0)
           (text :color (if sold (plist-get tokens :balatro-dim)
                          (plist-get tokens :balatro-fg))
                 :font-weight 'bold
                 (expr (plist-get item :name)))
           (box :width 'stretch :wrap-mode 'word
             (text :color (plist-get st :badge-fg) :font-weight 'bold
                   (expr (plist-get item :short)))))
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-muted)
                 (expr (plist-get item :desc)))))
       (box :width 'stretch :padding '((lh 0) (ch 1)) :text-align 'center
            :background-color cta-bg :color cta-fg
            :font-weight (if can-buy 'bold 'normal)
            :border (list '(px 1) 'solid cta-bdr)
         (text (expr btn-label)))))))

(defun etaf-balatro--shop-shelf-panel (session shop money msg narrow-p short-p tight tokens)
  "Build the main shop shelf panel with action footer."
  (let ((btn-bdr (list '(px 1) 'solid (plist-get tokens :balatro-border-strong)))
        (cards (cl-loop for it in shop for idx from 0
                        collect (etaf-balatro--shop-item-card
                                 session idx it money tight tokens))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch
           :flex-grow (if narrow-p 0 1) :min-height '(lh 10)
           :padding (if short-p '((lh 0) (ch 2)) '((lh 1) (ch 2)))
           :row-gap (if short-p '(lh 0) '(lh 1))
           :background-color (plist-get tokens :balatro-surface)
           :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center :flex-shrink 0
         (row :item-gap '(ch 2)
           (text :color (plist-get tokens :balatro-fg) :font-weight 'bold "本关商店货架")
           (text :color (plist-get tokens :balatro-muted) (expr msg)))
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               (expr (format "持有金币 $%d" money))))
       (flex :width 'stretch :flex-grow 1 :min-height '(lh 7)
             :align-items 'stretch :column-gap '(ch 2)
         (expr cards))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
             :flex-wrap 'wrap :row-gap '(lh 0) :column-gap '(ch 2) :flex-shrink 0
             :padding-top (if short-p '(lh 0) '(lh 1))
             :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (row :item-gap '(ch 1) :flex-shrink 0
           (etaf-ui-button :ref 'balatro-reroll-btn :label "刷新货架 · r ($5)"
                        :variant 'secondary :border btn-bdr :disabled (< money 5)
                        :on-press (lambda () (etaf-balatro-reroll-shop session)))
           (etaf-ui-button :ref 'balatro-shop-hands-btn :label "牌型表 · h"
                        :variant 'secondary :border btn-bdr
                        :on-press (lambda () (etaf-balatro-toggle-modal session 'hands)))
           (etaf-ui-button :ref 'balatro-shop-deck-btn :label "牌库矩阵 · v"
                        :variant 'secondary :border btn-bdr
                        :on-press (lambda () (etaf-balatro-toggle-modal session 'deck))))
         (etaf-ui-button :ref 'balatro-next-blind-btn :label "进入下一关 · RET →"
                      :variant 'primary
                      :bgcolor (plist-get tokens :balatro-green-bg)
                      :color (plist-get tokens :balatro-green)
                      :border (list '(px 1) 'solid (plist-get tokens :balatro-green-border))
                      :on-press (lambda () (etaf-balatro-next-blind session))))))))

(etaf-define-component etaf-balatro--shop-view
    (&key session tokens narrow-p medium-p short-p extra-tall-p)
  "Render the post-blind shop view."
  :render
  (let* ((payout (etaf-value (plist-get session :last-payout)))
         (next-spec (etaf-value (plist-get session :next-blind-spec)))
         (shop (etaf-value (plist-get session :shop)))
         (money (etaf-value (plist-get session :money)))
         (deck (etaf-value (plist-get session :deck)))
         (records (etaf-value (plist-get session :records)))
         (msg (etaf-value (plist-get session :message)))
         (tight (or short-p medium-p))
         (card-pad (if tight '((lh 0) (ch 1)) '((lh 1) (ch 2))))
         (left-col (etaf-balatro--shop-left-column
                    session payout next-spec money deck records
                    narrow-p short-p tight card-pad tokens))
         (right-col
          (etaf-view
           (flex :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :height (if narrow-p 'auto 'stretch) :row-gap (if short-p '(lh 0) '(lh 1))
             (etaf-balatro--joker-bar :session session :tokens tokens
                                      :shop-mode t :narrow-p narrow-p
                                      :medium-p medium-p :short-p short-p
                                      :extra-tall-p extra-tall-p)
             (expr (unless short-p
                     (etaf-view (etaf-balatro--coach-bar :session session :tokens tokens))))
             (expr (etaf-balatro--shop-shelf-panel
                    session shop money msg narrow-p short-p tight tokens))))))
    (if narrow-p
        (etaf-view
         (column :width 'stretch :item-gap '(lh 1)
           (expr left-col)
           (expr right-col)))
      (etaf-view
       (flex :width 'stretch :flex-grow 1
             :column-gap (if medium-p '(ch 2) '(ch 3)) :align-items 'stretch
         (expr left-col)
         (expr right-col))))))

;; ---------------------------------------------------------------------------
;; Victory / Game Over Screen
;; ---------------------------------------------------------------------------

(etaf-define-component etaf-balatro--end-view (&key session tokens)
  "Render the Victory or Game Over summary screen with persistent records."
  :render
  (let* ((phase (etaf-value (plist-get session :phase)))
         (win-p (eq phase 'victory))
         (ante (etaf-value (plist-get session :ante)))
         (best (etaf-value (plist-get session :best-hand-score)))
         (best-name (etaf-value (plist-get session :best-hand-name)))
         (played (etaf-value (plist-get session :hands-played)))
         (seed (etaf-value (plist-get session :seed)))
         (records (etaf-value (plist-get session :records)))
         (msg (etaf-value (plist-get session :message))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-grow 1
           :padding '((lh 2) (ch 3))
           :align-items 'center :justify-content 'center
       (column :width '(% 64) :min-width '(ch 56) :max-width '(% 92)
               :padding '((lh 2) (ch 3)) :item-gap '(lh 1)
               :background-color (if win-p (plist-get tokens :balatro-green-bg)
                                   (plist-get tokens :balatro-boss-bg))
               :border (list '(px 1) 'solid
                             (if win-p (plist-get tokens :balatro-green-border)
                               (plist-get tokens :balatro-boss-border)))
         (text :color (if win-p (plist-get tokens :balatro-green)
                        (plist-get tokens :balatro-boss-fg))
               :font-weight 'bold
               (expr (if win-p "✓ 通关胜利 · 8 阶段全制霸!" "本局结束 · 出牌机会耗尽")))
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg) (expr msg)))
         (flex :width 'stretch :justify-content 'space-between
           (text :color (plist-get tokens :balatro-muted)
                 (expr (format "到达阶段：%d / 8" ante)))
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                 (expr (format "本局最高单手：%s%s"
                               (etaf-balatro--format-int best)
                               (if (string-empty-p best-name) "" (format " (%s)" best-name)))))
           (text :color (plist-get tokens :balatro-muted)
                 (expr (format "出牌 %d 次 · #%d" played seed))))
         (flex :width 'stretch :justify-content 'space-between
               :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border))
           (text :color (plist-get tokens :balatro-muted)
                 (expr (format "历史开局 %d 次 · 通关 %d 胜"
                               (or (plist-get records :runs-played) 0)
                               (or (plist-get records :wins) 0))))
           (text :color (plist-get tokens :balatro-cyan)
                 (expr (format "历史最高：%s 分 · 最佳阶段 %d / 8"
                               (etaf-balatro--format-int (or (plist-get records :best-hand-score) 0))
                               (or (plist-get records :best-ante) 1)))))
         (row :item-gap '(ch 2)
           (etaf-ui-button :ref 'balatro-end-restart :label "再来一局 · N" :variant 'primary
                        :on-press (lambda () (etaf-balatro-restart session)))
           (etaf-ui-button :ref 'balatro-end-replay :label "同种子重开" :variant 'secondary
                        :on-press (lambda () (etaf-balatro-restart session seed)))
           (etaf-ui-button :ref 'balatro-end-guide :label "重看新手指引 · g" :variant 'ghost
                        :on-press (lambda () (etaf-balatro-open-guide session 0)))))))))

(provide 'etaf-balatro-views-shop)
;;; etaf-balatro-views-shop.el ends here
