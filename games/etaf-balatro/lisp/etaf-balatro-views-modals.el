;;; etaf-balatro-views-modals.el --- Onboarding guide, hand table and deck matrix modals -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Controlled modal dialogs for `etaf-balatro': the 4-step interactive
;; beginner guide, poker hand levels reference table and 4x13 52-card Deck
;; Matrix.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-balatro-theme)
(require 'etaf-balatro-engine)
(require 'etaf-balatro-model)
(require 'etaf-balatro-actions)
(require 'etaf-balatro-views-common)

;; ---------------------------------------------------------------------------
;; 4-Step Interactive Beginner Onboarding Guide Pages
;; ---------------------------------------------------------------------------

(defun etaf-balatro--guide-page-0 (tokens)
  "Return page 0 (core scoring formula) of the onboarding guide."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 1)
     (column :width 'stretch :item-gap '(lh 0)
       (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
             "一局怎么赢？只要记住一个核心公式!")
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-muted)
               "每关你有 4 次出牌机会，凑出扑克牌型得分；本关累计分达到「目标分数」就过关进商店，连闯 8 个阶段通关！")))
     (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
             :background-color (plist-get tokens :balatro-card)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (text :color (plist-get tokens :balatro-muted)
             "单手得分公式（游戏自动实时帮你算，选牌时左侧立即预判）")
       (flex :width 'stretch :align-items 'center :column-gap '(ch 1)
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :cross-align 'center :padding '((lh 0) (ch 1))
                 :background-color (plist-get tokens :balatro-chips-bg)
                 :border (list '(px 1) 'solid (plist-get tokens :balatro-chips-border))
           (text :color (plist-get tokens :balatro-chips-fg) :font-weight 'bold "筹码 (Chips)")
           (text :color (plist-get tokens :balatro-muted) "牌型底分 + 牌面点数"))
         (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold "×")
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :cross-align 'center :padding '((lh 0) (ch 1))
                 :background-color (plist-get tokens :balatro-mult-bg)
                 :border (list '(px 1) 'solid (plist-get tokens :balatro-mult-border))
           (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold "倍率 (Mult)")
           (text :color (plist-get tokens :balatro-muted) "牌型倍率 + 小丑放大"))
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold "=")
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :cross-align 'center :padding '((lh 0) (ch 1))
                 :background-color (plist-get tokens :balatro-gold-bg)
                 :border (list '(px 1) 'solid (plist-get tokens :balatro-gold-border))
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold "本手总分")
           (text :color (plist-get tokens :balatro-muted) "前期数百 → 成型破万!"))))
     (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-card)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (text :color (plist-get tokens :balatro-green) :font-weight 'bold
             "举个真实算例：打出「对子 6 ♥ + 6 ♣」且拥有开局小丑「贪婪红心」")
       (text :color (plist-get tokens :balatro-fg)
             "1. 基础牌型「对子 Lv.1」自带：10 筹码 × 2 倍率")
       (text :color (plist-get tokens :balatro-fg)
             "2. 两张牌依次触发：6 ♥ (+6 筹) → 触发贪婪红心 (+4 倍!) → 6 ♣ (+6 筹)")
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               "3. 最终：(10 + 6 + 6) × (2 + 4) = 22 × 6 = 132 分！（首关 300 分仅需 2-3 手）")))
     (box :width 'stretch :wrap-mode 'word
       (text :color (plist-get tokens :balatro-dim)
             "提示：完全不用死记扑克牌型！随时按 h 查牌型表，局内「实战智能提示」也会带你打完第一关。")))))

(defun etaf-balatro--guide-page-1 (tokens)
  "Return page 1 (select, discard, play) of the onboarding guide."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 1)
     (column :width 'stretch :item-gap '(lh 0)
       (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
             "三步掌握每回合操作：选牌 → 弃牌换牌 → 连锁出牌")
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-muted)
               "每回合你会拿到 8 张手牌，从中挑选 1 到 5 张组成最强牌型（对子、两对、三条、顺子、同花、葫芦等）。")))
     (flex :width 'stretch :column-gap '(ch 2) :align-items 'stretch
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-card)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-chips-border))
         (text :color (plist-get tokens :balatro-chips-fg) :font-weight 'bold "① 按 1-8 选牌")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "点击或按数字 1-8 选中手牌，选中的牌会向上浮起 1 行，左侧立刻显示牌型和预计总分。")))
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-card)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-mult-border))
         (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold "② s 排序 · d 弃牌")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "按 s 在「按点数 / 按花色」间切换找顺子或同花；牌太散时选中废牌按 d 弃牌换新牌！")))
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-card)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-green-border))
         (text :color (plist-get tokens :balatro-green) :font-weight 'bold "③ RET 出牌 · SPC 跳")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "按 RET 出牌欣赏逐张爆发连锁；想提速可随时按 SPC 立即完成，或右上切 2× / 4× 倍速。"))))
     (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-coach-bg)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-coach-border))
       (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
             "小技巧：把牌湊成「同花」或「两对」为什么比单出高牌强很多？")
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-fg)
               "高牌只结算最大的 1 张牌，而同花/顺子/葫芦 5 张牌全部参与计分，还能连吃 5 次花色或点数小丑加成！"))))))

(defun etaf-balatro--guide-page-2 (tokens)
  "Return page 2 (Joker ordering & Tarot sculpting) of the onboarding guide."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 1)
     (column :width 'stretch :item-gap '(lh 0)
       (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
             "从几百分飙到几万分的秘诀：小丑摆位 + 定向塔罗锻造")
       (text :color (plist-get tokens :balatro-muted)
             "上方小丑槽按严格从左到右的顺序结算！永远把「+倍率」放在「×倍率」左侧："))
     (flex :width 'stretch :column-gap '(ch 2) :align-items 'stretch
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-mult-bg)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-mult-border))
         (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold
               "✗ 顺序摆反：[×2 倍] → [+8 倍]")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "基础 2 倍先乘 2 再加 8 = 12 倍")))
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-green-bg)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-green-border))
         (text :color (plist-get tokens :balatro-green) :font-weight 'bold
               "✓ 正确摆位：[+8 倍] → [×2 倍]")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "基础 2 倍先加 8 再乘 2 = 20 倍（白赚 +67%！）"))))
     (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-card)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (text :color (plist-get tokens :balatro-purple) :font-weight 'bold
             "右上角消耗品槽：行星牌 [u] vs 定向塔罗牌 [u / U]")
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-fg)
               "• 行星牌（青色）：随时按 u 立即使用，永久升级对应牌型的基础筹码与倍率。"))
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-fg)
               "• 塔罗牌（紫色）：牌局中先按 1-8 选中目标手牌，再按 u / U 定向施放！"))
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-muted)
               "  玻璃 (×2倍) · 钢铁 (留手×1.5倍) · 倍率 (+4倍) · 奖励 (+30筹) · 太阳 (转♥红桃) · 倒吊人 (销毁废牌)")))
     (box :width 'stretch :wrap-mode 'word
       (text :color (plist-get tokens :balatro-dim)
             "小贴士：选中上方任意小丑后按 [ , / . ] 即可左右调换顺序；若摆反了，实战提示会主动提醒你。")))))

(defun etaf-balatro--guide-page-3 (tokens)
  "Return page 3 (shop economy, Boss Blinds and keybindings) of the guide."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 1)
     (column :width 'stretch :item-gap '(lh 0)
       (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
             "商店运营、复利利息与高频快捷键速查")
       (text :color (plist-get tokens :balatro-muted)
             "打赢每一关进入商店强化构筑；每阶段第 3 关是带特殊词条的 Boss 盲注！"))
     (flex :width 'stretch :column-gap '(ch 2) :align-items 'stretch
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-gold-bg)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-gold-border))
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold "金币与复利利息")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "过关获赏金 ($3/$4/$5) + 剩余出牌数 ($1/次) + 利息（每攒 $5 下关多给 $1，最高 +$5）。留 $25 最稳！")))
       (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
               :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
               :background-color (plist-get tokens :balatro-boss-bg)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-boss-border))
         (text :color (plist-get tokens :balatro-boss-fg) :font-weight 'bold "Boss 盲注应对")
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "商店左侧会提前预告下一关 Boss 词条（如红桃封锁 / 满编五张 / 零弃牌令），方便你提前换小丑或改花色。"))))
     (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-card)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (text :color (plist-get tokens :balatro-cyan) :font-weight 'bold "常用快捷键一览（全部按钮也可直接鼠标点击）")
       (flex :width 'stretch :column-gap '(ch 3)
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :item-gap '(lh 0)
           (text :color (plist-get tokens :balatro-fg) "1-8  选中手牌 / 商店购买")
           (text :color (plist-get tokens :balatro-fg) "RET  出牌 / 进入下一关")
           (text :color (plist-get tokens :balatro-fg) "d / s  弃牌换牌 / 切换排序")
           (text :color (plist-get tokens :balatro-fg) "u / U  使用消耗品 1 / 2"))
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0) :item-gap '(lh 0)
           (text :color (plist-get tokens :balatro-fg) ", / .  小丑左右调序 · x 出售")
           (text :color (plist-get tokens :balatro-fg) "v / h  52 张牌库矩阵 / 牌型表")
           (text :color (plist-get tokens :balatro-fg) "g / G  重看新手指引 / 开关提示")
           (text :color (plist-get tokens :balatro-fg) "t / N  跟随或切换主题 / 新开局")))))))

(defun etaf-balatro--guide-page-body (step tokens)
  "Return the ETAF View body for 0-based onboarding guide STEP."
  (pcase step
    (0 (etaf-balatro--guide-page-0 tokens))
    (1 (etaf-balatro--guide-page-1 tokens))
    (2 (etaf-balatro--guide-page-2 tokens))
    (_ (etaf-balatro--guide-page-3 tokens))))

;; ---------------------------------------------------------------------------
;; Modal Content Builders
;; ---------------------------------------------------------------------------

(defun etaf-balatro--modal-guide-tabs (session guide-step tokens)
  "Build step indicator pill nodes for the onboarding guide."
  (mapcar
   (lambda (pair)
     (let* ((sidx (car pair))
            (slbl (cdr pair))
            (cur (= sidx guide-step)))
       (etaf-view
        (box :key sidx :ref (intern (format "balatro-guide-tab-%d" sidx))
             :role 'button :tab-index -1 :aria-label slbl
             :padding-inline '(ch 1)
             :background-color (if cur (plist-get tokens :balatro-chips-bg)
                                 (plist-get tokens :balatro-card))
             :color (if cur (plist-get tokens :balatro-chips-fg)
                      (plist-get tokens :balatro-muted))
             :font-weight (if cur 'bold 'normal)
             :border (list '(px 1) 'solid
                           (if cur (plist-get tokens :balatro-chips-border)
                             (plist-get tokens :balatro-border)))
             :pointer (unless cur 'hand)
             :hover-style (unless cur
                            (list :background-color (plist-get tokens :balatro-hover)))
             :on-press (lambda () (etaf-balatro-open-guide session sidx))
          (text (expr slbl))))))
   '((0 . "1 核心规则") (1 . "2 选牌弃牌") (2 . "3 构筑秘诀") (3 . "4 商店与 Boss"))))

(defun etaf-balatro--modal-guide-content (session guide-step tokens)
  "Build body view for the interactive onboarding guide modal."
  (etaf-view
   (column :width 'stretch :item-gap '(lh 1)
     (row :item-gap '(ch 1)
       (expr (etaf-balatro--modal-guide-tabs session guide-step tokens)))
     (expr (etaf-balatro--guide-page-body guide-step tokens))
     (flex :width 'stretch :justify-content 'space-between :align-items 'center
           :flex-wrap 'wrap :row-gap '(lh 0) :column-gap '(ch 2)
           :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (text :color (plist-get tokens :balatro-dim)
             (expr (format "第 %d / %d 页 · 按 g 重看"
                           (1+ guide-step) etaf-balatro--guide-page-count)))
       (row :item-gap '(ch 1) :flex-shrink 0
         (etaf-ui-button :ref 'balatro-guide-skip :label "跳过" :variant 'ghost
                      :tab-index -1
                      :on-press (lambda () (etaf-balatro-toggle-modal session nil)))
         (etaf-ui-button :if (> guide-step 0)
                      :ref 'balatro-guide-prev :label "← 上一步" :variant 'secondary
                      :tab-index -1
                      :on-press (lambda () (etaf-balatro-guide-step session -1)))
         (etaf-ui-button :ref 'balatro-guide-next
                      :label (if (= guide-step (1- etaf-balatro--guide-page-count))
                                 "开始开玩 ✓" "下一步 →")
                      :variant 'primary :tab-index 0
                      :on-press (lambda () (etaf-balatro-guide-step session 1))))))))

(defun etaf-balatro--modal-hands-content (hand-levels tokens)
  "Build body view for the poker hand levels modal."
  (let ((rows
         (mapcar
          (lambda (spec)
            (let* ((st (etaf-balatro--hand-stats (car spec) hand-levels))
                   (up (> (plist-get st :level) 1)))
              (etaf-view
               (flex :key (car spec) :width 'stretch :justify-content 'space-between
                     :padding '((lh 0) (ch 1))
                     :background-color (if up (plist-get tokens :balatro-cyan-bg)
                                         (plist-get tokens :balatro-surface))
                 (text :color (if up (plist-get tokens :balatro-cyan)
                                (plist-get tokens :balatro-fg))
                       :font-weight (if up 'bold 'normal)
                       (expr (format "%s  Lv.%d（%s）"
                                     (plist-get st :name)
                                     (plist-get st :level)
                                     (plist-get st :planet))))
                 (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                       (expr (format "%d 筹 × %d 倍%s"
                                     (plist-get st :chips)
                                     (plist-get st :mult)
                                     (if up " ▲" ""))))))))
          etaf-balatro--hand-specs)))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 1)
       (column :width 'stretch :item-gap '(lh 0) (expr rows))
       (box :width 'stretch :wrap-mode 'word
         (text :color (plist-get tokens :balatro-dim)
               "提示：过关后在商店购买对应星球牌，或在右上消耗品槽按 u 使用星球牌即可永久升级。"))))))

(defun etaf-balatro--modal-deck-suit-row (suit deck draw draw-ids hand-ids tokens)
  "Build one suit row for the 4x13 Deck Matrix modal."
  (let* ((rem (cl-count suit draw :key (lambda (c) (plist-get c :suit))))
         (tot (cl-count suit deck :key (lambda (c) (plist-get c :suit))))
         (cells (etaf-balatro--deck-matrix-row suit deck draw-ids hand-ids))
         (cell-nodes
          (mapcar
           (lambda (cell)
             (let* ((st (plist-get cell :status))
                    (enh (plist-get cell :enh))
                    (col (cond
                          ((eq st 'missing) (plist-get tokens :balatro-border-strong))
                          ((eq st 'used) (plist-get tokens :balatro-dim))
                          ((not (eq enh 'none)) (etaf-balatro--enh-color tokens enh))
                          ((eq st 'hand) (plist-get tokens :balatro-gold))
                          (t (plist-get tokens :balatro-fg)))))
               (etaf-view
                (text :key (plist-get cell :key) :color col
                      :font-weight (if (or (eq st 'hand) (not (eq enh 'none))) 'bold 'normal)
                      (expr (plist-get cell :label))))))
           cells)))
    (etaf-view
     (flex :key suit :width 'stretch :justify-content 'space-between :align-items 'center
       (row :item-gap '(ch 1)
         (text :color (etaf-balatro--suit-color tokens suit) :font-weight 'bold
               (expr (format "%s %s" (etaf-balatro--suit-glyph suit)
                             (etaf-balatro--suit-name suit))))
         (row :item-gap '(ch 1) (expr cell-nodes)))
       (text :color (plist-get tokens :balatro-cyan)
             (expr (format "%2d / %2d" rem tot)))))))

(defun etaf-balatro--modal-deck-content (deck draw hand tokens)
  "Build body view for the 52-card Deck Matrix modal."
  (let* ((enhanced (cl-remove-if (lambda (c) (eq (plist-get c :enhancement) 'none)) deck))
         (draw-ids (mapcar (lambda (c) (plist-get c :id)) draw))
         (hand-ids (mapcar (lambda (c) (plist-get c :id)) hand))
         (suit-rows (mapcar (lambda (suit)
                              (etaf-balatro--modal-deck-suit-row
                               suit deck draw draw-ids hand-ids tokens))
                            '(spades hearts diamonds clubs)))
         (enh-text (if enhanced
                       (mapconcat
                        (lambda (c)
                          (format "%s [%s]"
                                  (etaf-balatro--card-label c)
                                  (plist-get (etaf-balatro--enhancement-info
                                              (plist-get c :enhancement))
                                             :short)))
                        enhanced " · ")
                     "当前暂无特殊强化牌：在牌局中选中手牌按 U 施放塔罗，或在商店购买更多塔罗卡。")))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 1)
       (column :width 'stretch :item-gap '(lh 0)
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-fg)
                 "状态图例：亮色 = 仍在牌库  ·  金色 = 当前手牌  ·  暗淡 = 本关已打出/弃置"))
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-muted)
                 "材质标记：★ 玻璃 (×2)  ·  + 倍率 (+4)  ·  S 钢铁 (×1.5)  ·  B 奖励 (+30)  ·  F 金箔 (+50)")))
       (column :width 'stretch :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
               :background-color (plist-get tokens :balatro-card)
               :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
         (expr suit-rows))
       (column :width 'stretch :item-gap '(lh 0)
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               (expr (format "已锻造特殊强化牌 (%d 张)" (length enhanced))))
         (box :width 'stretch :wrap-mode 'word
           (text :color (plist-get tokens :balatro-muted) (expr enh-text))))))))

(defun etaf-balatro--modal-keys (session modal)
  "Return scoped key bindings for MODAL in SESSION."
  (pcase modal
    ('guide
     (list
      (list "RET" (lambda () (etaf-balatro-guide-step session 1)) "指引下一页")
      (list "<return>" (lambda () (etaf-balatro-guide-step session 1)))
      (list "n" (lambda () (etaf-balatro-guide-step session 1)) "指引下一页")
      (list "p" (lambda () (etaf-balatro-guide-step session -1)) "指引上一页")
      (list "SPC" (lambda () (etaf-balatro-guide-step session 1)) "指引下一页")
      (list "g" (lambda () (etaf-balatro-toggle-modal session nil)) "关闭指引")
      (list "1" (lambda () (etaf-balatro-open-guide session 0)) "第 1 页")
      (list "2" (lambda () (etaf-balatro-open-guide session 1)) "第 2 页")
      (list "3" (lambda () (etaf-balatro-open-guide session 2)) "第 3 页")
      (list "4" (lambda () (etaf-balatro-open-guide session 3)) "第 4 页")))
    ('deck
     (list
      (list "v" (lambda () (etaf-balatro-toggle-modal session nil)) "关闭牌库矩阵")
      (list "RET" (lambda () (etaf-balatro-toggle-modal session nil)) "关闭牌库矩阵")
      (list "<return>" (lambda () (etaf-balatro-toggle-modal session nil)))))
    ('hands
     (list
      (list "h" (lambda () (etaf-balatro-toggle-modal session nil)) "关闭牌型表")
      (list "RET" (lambda () (etaf-balatro-toggle-modal session nil)) "关闭牌型表")
      (list "<return>" (lambda () (etaf-balatro-toggle-modal session nil)))))))

(defun etaf-balatro--modal-width (modal)
  "Compute responsive dialog width specification for MODAL."
  (let* ((vp (etaf-viewport))
         (vw-px (and vp (numberp (car vp)) (> (car vp) 0) (car vp)))
         (cw (max 1 (or (plist-get (etaf-display-metrics) :char-width) 1))))
    (if (and (> cw 1) vw-px)
        (pcase modal
          ('guide (list 'px (min 840 (max 520 (round (* vw-px 0.72))))))
          ('deck (list 'px (min 760 (max 480 (round (* vw-px 0.66))))))
          (_ (list 'px (min 600 (max 420 (round (* vw-px 0.52)))))))
      (pcase modal
        ('guide '(ch 96))
        ('deck '(ch 88))
        (_ '(ch 68))))))

(etaf-define-component etaf-balatro--modals (&key session tokens)
  "Render controlled Guide, 52-Card Deck Matrix and Hand Levels modals."
  :render
  (let* ((modal (etaf-value (plist-get session :modal)))
         (guide-step (or (etaf-value (plist-get session :guide-step)) 0))
         (deck (etaf-value (plist-get session :deck)))
         (draw (etaf-value (plist-get session :draw-pile)))
         (hand (etaf-value (plist-get session :hand)))
         (hand-levels (etaf-value (plist-get session :hand-levels)))
         (title (pcase modal
                  ('guide "♠ 欢迎来到 ETAF Balatro · 60 秒小丑牌入门")
                  ('hands "扑克牌型与当前升级倍率表")
                  (_ (format "完整 52 张牌库矩阵（牌库剩余 %d / 总计 %d 张）"
                             (length draw) (length deck)))))
         (modal-dir (when (eq modal 'guide)
                      (lambda (dir)
                        (pcase dir
                          ('right (etaf-balatro-guide-step session 1) 'handled)
                          ('left (etaf-balatro-guide-step session -1) 'handled)
                          (_ 'hold)))))
         (body (pcase modal
                 ('guide (etaf-balatro--modal-guide-content session guide-step tokens))
                 ('hands (etaf-balatro--modal-hands-content hand-levels tokens))
                 (_ (etaf-balatro--modal-deck-content deck draw hand tokens)))))
    (etaf-view
     (etaf-ui-dialog
      :open (not (null modal))
      :title title
      :width (etaf-balatro--modal-width modal)
      :animated t
      :close-label (unless (eq modal 'guide) "关闭 · ESC")
      :keys (etaf-balatro--modal-keys session modal)
      :on-direction modal-dir
      :on-close (lambda () (etaf-balatro-toggle-modal session nil))
      (expr body)))))

(provide 'etaf-balatro-views-modals)
;;; etaf-balatro-views-modals.el ends here
