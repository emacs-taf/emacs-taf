;;; etaf-balatro-views-play.el --- Play HUD, formula card, stage and hand views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Playing-phase ETAF UI components for `etaf-balatro': rolling Chips x Mult
;; formula card, responsive left HUD sidebar, narrow 2-row HUD, scoring
;; cascade stage and interactive 8-card hand area.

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
;; Animated Rolling Chips x Mult Scoreboard Card
;; ---------------------------------------------------------------------------

(etaf-define-component etaf-balatro--formula-card (&key session tokens card-pad box-pad-v)
  "Render the blue Chips x red Mult scoring card with rolling transitions."
  :bindings
  ((chips-target
    (etaf-computed
     (lambda ()
       (let ((animating (etaf-value (plist-get session :animating)))
             (sel (etaf-value (plist-get session :selected-ids))))
         (etaf-value (plist-get session :hand))
         (etaf-value (plist-get session :hand-levels))
         (etaf-value (plist-get session :jokers))
         (if (and (not animating) sel)
             (float (or (plist-get (etaf-balatro--compute-preview session) :base-chips) 0))
           (float (or (etaf-value (plist-get session :display-chips)) 0)))))))
   (mult-target
    (etaf-computed
     (lambda ()
       (let ((animating (etaf-value (plist-get session :animating)))
             (sel (etaf-value (plist-get session :selected-ids))))
         (etaf-value (plist-get session :hand))
         (etaf-value (plist-get session :hand-levels))
         (etaf-value (plist-get session :jokers))
         (if (and (not animating) sel)
             (float (or (plist-get (etaf-balatro--compute-preview session) :base-mult) 0))
           (float (or (etaf-value (plist-get session :display-mult)) 0)))))))
   (chips-shown (etaf-transition chips-target :duration 0.16 :easing 'ease-out
                                 :name 'balatro-chips-roll))
   (mult-shown (etaf-transition mult-target :duration 0.16 :easing 'ease-out
                                :name 'balatro-mult-roll)))
  :render
  (let* ((animating (etaf-value (plist-get session :animating)))
         (sel (etaf-value (plist-get session :selected-ids)))
         (preview (when (and (not animating) sel)
                    (etaf-balatro--compute-preview session)))
         (hand-name (if preview (plist-get preview :hand-name)
                      (etaf-value (plist-get session :display-hand-name))))
         (hand-level (if preview (plist-get preview :level)
                       (etaf-value (plist-get session :display-hand-level))))
         (hand-score (if preview (plist-get preview :estimated-score)
                       (etaf-value (plist-get session :last-hand-score))))
         (preview-p (and preview (not animating)))
         (c-val (round (etaf-value chips-shown)))
         (m-val (etaf-balatro--round-mult (etaf-value mult-shown)))
         (title (if hand-name (format "牌型：%s" hand-name) "牌型：等待选牌"))
         (lvl-text (when hand-level (format "Lv.%d" hand-level))))
    (etaf-view
     (column :class "balatro-formula" :width 'stretch
             :padding card-pad :item-gap (if box-pad-v '(lh 1) '(lh 0))
             :background-color (plist-get tokens :balatro-surface)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-chips-border))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
         (text :color (plist-get tokens :balatro-fg) :font-weight 'bold (expr title))
         (expr
          (when lvl-text
            (etaf-view
             (box :padding-inline '(ch 1)
                  :background-color (plist-get tokens :balatro-chips-bg)
                  :color (plist-get tokens :balatro-chips-fg) :font-weight 'bold
               (text (expr lvl-text)))))))
       (flex :width 'stretch :align-items 'center :column-gap '(ch 1)
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :cross-align 'center
                 :padding (if box-pad-v '((lh 1) (ch 1)) '((lh 0) (ch 1)))
                 :background-color (plist-get tokens :balatro-chips-bg)
                 :border (list '(px 1) 'solid (plist-get tokens :balatro-chips-border))
           (text :color (plist-get tokens :balatro-chips-fg) "筹码")
           (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
                 (expr (etaf-balatro--format-int c-val))))
         (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold "×")
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :cross-align 'center
                 :padding (if box-pad-v '((lh 1) (ch 1)) '((lh 0) (ch 1)))
                 :background-color (plist-get tokens :balatro-mult-bg)
                 :border (list '(px 1) 'solid (plist-get tokens :balatro-mult-border))
           (text :color (plist-get tokens :balatro-mult-fg) "倍率")
           (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
                 (expr (etaf-balatro--format-mult m-val)))))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
             :padding-top (if box-pad-v '(lh 1) '(lh 0))
             :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (text :color (plist-get tokens :balatro-muted)
               (expr (if preview-p "含强化与小丑预计" "本手最终得分")))
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               (expr (if (> (or hand-score 0) 0)
                         (format "+%s" (etaf-balatro--format-int hand-score))
                       "—"))))))))

;; ---------------------------------------------------------------------------
;; Left HUD Sidebar
;; ---------------------------------------------------------------------------

(defun etaf-balatro--sidebar-blind-card
    (ante blind blind-name target reward boss-trait next-spec card-pad tokens)
  "Build the blind header card for the left sidebar."
  (let ((next-label
         (if next-spec
             (if (plist-get next-spec :boss-trait)
                 (format "Boss·%s" (plist-get (plist-get next-spec :boss-trait) :name))
               (format "%s %s" (plist-get next-spec :name)
                       (etaf-balatro--format-int (plist-get next-spec :target))))
           "终局")))
    (etaf-view
     (column :width 'stretch :padding card-pad :item-gap '(lh 0)
             :background-color (if (eq blind 'boss)
                                   (plist-get tokens :balatro-boss-bg)
                                 (plist-get tokens :balatro-gold-bg))
             :border (list '(px 1) 'solid
                           (if (eq blind 'boss)
                               (plist-get tokens :balatro-boss-border)
                             (plist-get tokens :balatro-gold-border)))
       (text :color (if (eq blind 'boss)
                        (plist-get tokens :balatro-boss-fg)
                      (plist-get tokens :balatro-gold))
             :font-weight 'bold
             (expr (format "阶段 %d / 8 · %s" ante blind-name)))
       (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
             (expr (format "目标分数  %s" (etaf-balatro--format-int target))))
       (text :color (if boss-trait
                        (plist-get tokens :balatro-boss-fg)
                      (plist-get tokens :balatro-muted))
             (expr (if boss-trait
                       (format "词条：%s" (plist-get boss-trait :name))
                     (format "赏金 $%d · 下关 %s" reward next-label))))))))

(defun etaf-balatro--sidebar-progress-card (score target preview card-pad tokens)
  "Build the round score progress card for the left sidebar."
  (let* ((est-pass (and preview (>= (+ score (plist-get preview :estimated-score)) target)))
         (status-text
          (cond
           (est-pass
            (format "本手预计 +%s → 可直接通关!"
                    (etaf-balatro--format-int (plist-get preview :estimated-score))))
           (preview
            (format "本手预计 +%s 分"
                    (etaf-balatro--format-int (plist-get preview :estimated-score))))
           (t (format "距目标还差 %s 分"
                      (etaf-balatro--format-int (max 0 (- target score))))))))
    (etaf-view
     (column :width 'stretch :padding card-pad :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-surface)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (flex :width 'stretch :justify-content 'space-between
         (text :color (plist-get tokens :balatro-muted) "本关累计得分")
         (text :color (plist-get tokens :balatro-green) :font-weight 'bold
               (expr (format "%s / %s"
                             (etaf-balatro--format-int score)
                             (etaf-balatro--format-int target)))))
       (etaf-ui-progress :value (min score target) :max target
                      :label "达成进度" :variant 'success :animated t)
       (text :color (if est-pass (plist-get tokens :balatro-green)
                      (plist-get tokens :balatro-muted))
             :font-weight (if est-pass 'bold 'normal)
             (expr status-text))))))

(defun etaf-balatro--sidebar-counters
    (hands-left discards-left money draw-len deck-len short-p counter-pad tokens)
  "Build the 2x2 sidebar counters grid."
  (let ((cell-bg (plist-get tokens :balatro-surface))
        (cell-bdr (list '(px 1) 'solid (plist-get tokens :balatro-border)))
        (muted (plist-get tokens :balatro-muted)))
    (etaf-view
     (column :width 'stretch :item-gap (if short-p '(lh 0) '(lh 1))
       (flex :width 'stretch :column-gap '(ch 2)
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :padding counter-pad :background-color cell-bg :border cell-bdr
           (text :color muted "剩余出牌")
           (text :color (plist-get tokens :balatro-chips-fg) :font-weight 'bold
                 (expr (format "%d 次" hands-left))))
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :padding counter-pad :background-color cell-bg :border cell-bdr
           (text :color muted "剩余弃牌")
           (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold
                 (expr (format "%d 次" discards-left)))))
       (flex :width 'stretch :column-gap '(ch 2)
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :padding counter-pad :background-color cell-bg :border cell-bdr
           (text :color muted "当前金币")
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                 (expr (format "$%d" money))))
         (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                 :padding counter-pad :background-color cell-bg :border cell-bdr
           (text :color muted "剩余牌库")
           (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
                 (expr (format "%d / %d" draw-len deck-len)))))))))

(defun etaf-balatro--sidebar-trace-card (trace short-p compact-v-p tall-p card-pad tokens)
  "Build the live scoring trace card for the left sidebar."
  (let* ((n (length trace))
         (cap (cond (short-p 3) (compact-v-p 4) (tall-p 8) (t 5)))
         (tail (if (> n cap) (nthcdr (- n cap) trace) trace))
         (rows
          (cl-loop for ev in tail for idx from 0
                   collect
                   (let ((ev ev)
                         (idx idx)
                         (col (pcase (plist-get ev :kind)
                                ('joker (plist-get tokens :balatro-gold))
                                ('held (plist-get tokens :balatro-steel))
                                ('boss (plist-get tokens :balatro-boss-fg))
                                (_ (if (> (or (plist-get ev :mult-factor) 1.0) 1.0)
                                       (plist-get tokens :balatro-glass)
                                     (plist-get tokens :balatro-chips-fg))))))
                     (etaf-view
                      (text :key idx :color col
                            (expr (format "▸ %s" (plist-get ev :detail)))))))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch
           :flex-grow 1 :min-height '(lh 3)
           :padding card-pad :row-gap (if short-p '(lh 0) '(lh 1)) :overflow 'hidden
           :background-color (plist-get tokens :balatro-surface)
           :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (box :width 'stretch
            :border-bottom (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
               "连锁结算追踪"))
       (expr
        (if (null rows)
            (etaf-view
             (box :width 'stretch :wrap-mode 'word
               (text :color (plist-get tokens :balatro-dim)
                     "出牌后将逐张展示筹码与倍率触发明细")))
          (etaf-view
           (column :width 'stretch :item-gap '(lh 0) (expr rows)))))))))

(etaf-define-component etaf-balatro--sidebar
    (&key session tokens short-p compact-v-p tall-p extra-tall-p)
  "Render the responsive left HUD sidebar."
  :render
  (let* ((ante (etaf-value (plist-get session :ante)))
         (blind (etaf-value (plist-get session :blind)))
         (blind-name (etaf-value (plist-get session :blind-name)))
         (reward (etaf-value (plist-get session :blind-reward)))
         (boss-trait (etaf-value (plist-get session :boss-trait)))
         (next-spec (etaf-value (plist-get session :next-blind-spec)))
         (target (max 1 (etaf-value (plist-get session :target))))
         (score (etaf-value (plist-get session :score)))
         (hands-left (etaf-value (plist-get session :hands-left)))
         (discards-left (etaf-value (plist-get session :discards-left)))
         (money (etaf-value (plist-get session :money)))
         (draw-len (length (etaf-value (plist-get session :draw-pile))))
         (deck-len (length (etaf-value (plist-get session :deck))))
         (animating (etaf-value (plist-get session :animating)))
         (selected-ids (etaf-value (plist-get session :selected-ids)))
         (preview (when (and (not animating) selected-ids)
                    (etaf-balatro--compute-preview session)))
         (trace (etaf-value (plist-get session :trace)))
         (card-pad (if (or compact-v-p (not extra-tall-p)) '((lh 0) (ch 2)) '((lh 1) (ch 2))))
         (counter-pad (if extra-tall-p '((lh 1) (ch 2)) '((lh 0) (ch 2)))))
    (etaf-value (plist-get session :hand))
    (etaf-view
     (flex :class "balatro-sidebar" :flex-direction 'column
           :width '(% 24) :min-width '(ch 34) :max-width '(ch 50)
           :height 'stretch :flex-shrink 0
           :row-gap (if compact-v-p '(lh 0) '(lh 1))
       (expr (etaf-balatro--sidebar-blind-card
              ante blind blind-name target reward boss-trait next-spec card-pad tokens))
       (expr (etaf-balatro--sidebar-progress-card score target preview card-pad tokens))
       (etaf-balatro--formula-card :session session :tokens tokens
                                   :card-pad card-pad :box-pad-v tall-p)
       (expr (etaf-balatro--sidebar-counters
              hands-left discards-left money draw-len deck-len short-p counter-pad tokens))
       (expr (etaf-balatro--sidebar-trace-card
              trace short-p compact-v-p tall-p card-pad tokens))))))

(etaf-define-component etaf-balatro--narrow-hud (&key session tokens)
  "Compact 2-row top HUD used when effective viewport width < 96 columns."
  :render
  (let* ((ante (etaf-value (plist-get session :ante)))
         (blind-name (etaf-value (plist-get session :blind-name)))
         (target (max 1 (etaf-value (plist-get session :target))))
         (score (etaf-value (plist-get session :score)))
         (hands-left (etaf-value (plist-get session :hands-left)))
         (discards-left (etaf-value (plist-get session :discards-left)))
         (money (etaf-value (plist-get session :money)))
         (animating (etaf-value (plist-get session :animating)))
         (selected-ids (etaf-value (plist-get session :selected-ids)))
         (preview (when (and (not animating) selected-ids)
                    (etaf-balatro--compute-preview session)))
         (c-val (if preview (plist-get preview :base-chips)
                  (etaf-value (plist-get session :display-chips))))
         (m-val (if preview (plist-get preview :base-mult)
                  (etaf-value (plist-get session :display-mult))))
         (h-name (or (and preview (plist-get preview :hand-name))
                     (etaf-value (plist-get session :display-hand-name))
                     "等待选牌"))
         (last (etaf-value (plist-get session :last-hand-score)))
         (est-text (cond
                    (preview
                     (format "预计 +%s" (etaf-balatro--format-int
                                         (plist-get preview :estimated-score))))
                    ((> last 0) (format "上手 +%s" (etaf-balatro--format-int last)))
                    (t "1-8 选牌"))))
    (etaf-view
     (column :class "balatro-narrow-hud" :width 'stretch
             :padding '((lh 0) (ch 2)) :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-surface)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
         (row :item-gap '(ch 2)
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                 (expr (format "阶段 %d · %s" ante blind-name)))
           (text :color (plist-get tokens :balatro-green) :font-weight 'bold
                 (expr (format "%s / %s"
                               (etaf-balatro--format-int score)
                               (etaf-balatro--format-int target)))))
         (row :item-gap '(ch 2)
           (text :color (plist-get tokens :balatro-chips-fg) :font-weight 'bold
                 (expr (format "出 %d" hands-left)))
           (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold
                 (expr (format "弃 %d" discards-left)))
           (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
                 (expr (format "$%d" money)))))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
         (row :item-gap '(ch 1)
           (text :color (plist-get tokens :balatro-fg) :font-weight 'bold (expr h-name))
           (text :color (plist-get tokens :balatro-chips-fg) :font-weight 'bold
                 (expr (format "%d 筹" c-val)))
           (text :color (plist-get tokens :balatro-mult-fg) :font-weight 'bold
                 (expr (format "× %s 倍" (etaf-balatro--format-mult m-val)))))
         (text :color (plist-get tokens :balatro-gold) :font-weight 'bold
               (expr est-text)))))))

;; ---------------------------------------------------------------------------
;; Scoring Cascade Stage & Hand Area
;; ---------------------------------------------------------------------------

(defun etaf-balatro--stage-card-nodes
    (played active-cid active-ev tokens card-cols card-lines card-pad-v)
  "Build played-card slot nodes for the scoring stage."
  (mapcar
   (lambda (card)
     (let* ((cid (plist-get card :id))
            (is-active (and active-cid (equal cid active-cid)))
            (enh (or (plist-get card :enhancement) 'none))
            (enh-short (plist-get (etaf-balatro--enhancement-info enh) :short))
            (badge (when is-active
                     (or (and active-ev (plist-get active-ev :tag)) "触发!")))
            (cap (cond
                  (is-active (or (and active-ev (plist-get active-ev :tag)) "结算中"))
                  ((not (eq enh 'none)) (format "[%s]" enh-short))
                  (t (format "+%d 筹"
                             (etaf-balatro--rank-chips (plist-get card :rank)))))))
       (etaf-view
        (etaf-balatro--card-slot
         :key cid :card card :active is-active :badge-text badge
         :caption cap
         :caption-color (if is-active (plist-get tokens :balatro-gold)
                          (etaf-balatro--enh-color tokens enh))
         :tokens tokens :card-cols card-cols :card-lines card-lines
         :card-pad-v card-pad-v :disabled t))))
   played))

(etaf-define-component etaf-balatro--play-stage
    (&key session tokens card-cols card-lines card-pad-v short-p show-coach-p)
  "Render the center scoring stage showing played cards and Coach ribbon."
  :render
  (let* ((played (etaf-value (plist-get session :played-cards)))
         (animating (etaf-value (plist-get session :animating)))
         (active-cid (etaf-value (plist-get session :active-card-id)))
         (active-ev (etaf-value (plist-get session :active-event)))
         (step-idx (etaf-value (plist-get session :step-index)))
         (step-total (etaf-value (plist-get session :step-total)))
         (msg (etaf-value (plist-get session :message)))
         (boss-trait (etaf-value (plist-get session :boss-trait)))
         (stage-title (cond
                       (animating "出牌结算舞台 · 正在播放连锁计分 (按 SPC 立即完成)")
                       (played "出牌结算舞台 · 上手结算复盘")
                       (t "出牌结算舞台 · 准备出牌")))
         (step-label (cond
                      ((> step-total 0) (format "步骤 %d / %d" step-idx step-total))
                      (boss-trait (format "Boss：%s" (plist-get boss-trait :name)))
                      (t "待命"))))
    (etaf-view
     (flex :class "balatro-stage" :flex-direction 'column :width 'stretch
           :flex-grow 1 :min-height (if short-p '(lh 6) '(lh 10))
           :padding (if short-p '((lh 0) (ch 2)) '((lh 1) (ch 2)))
           :row-gap '(lh 0)
           :background-color (plist-get tokens :balatro-surface)
           :border (list '(px 1) 'solid
                         (if animating (plist-get tokens :balatro-green-border)
                           (plist-get tokens :balatro-border)))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
             :flex-shrink 0 :column-gap '(ch 2)
         (row :item-gap '(ch 2) :cross-align 'center
           (text :color (if animating (plist-get tokens :balatro-green)
                          (plist-get tokens :balatro-fg))
                 :font-weight 'bold (expr stage-title))
           (text :if (and played (not animating) (stringp msg) (not (string-empty-p msg)))
                 :color (plist-get tokens :balatro-gold) (expr msg)))
         (text :color (if animating (plist-get tokens :balatro-gold)
                        (plist-get tokens :balatro-dim))
               :font-weight (if animating 'bold 'normal)
               (expr step-label)))
       (expr
        (if played
            (etaf-view
             (flex :width 'stretch :flex-grow 1
                   :align-items 'center :justify-content 'center :column-gap '(ch 3)
               (expr (etaf-balatro--stage-card-nodes
                      played active-cid active-ev tokens card-cols card-lines card-pad-v))))
          (etaf-view
           (flex :flex-direction 'column :width 'stretch :flex-grow 1
                 :align-items 'center :justify-content 'center :row-gap '(lh 1)
             (text :color (plist-get tokens :balatro-fg) :font-weight 'bold (expr msg))
             (box :width 'stretch :wrap-mode 'word :text-align 'center
               (text :color (plist-get tokens :balatro-muted)
                     "点击整张手牌或按 1-8 选牌（选中牌会上浮），按 RET 出牌 · 按 g 查看 60 秒新手指引"))))))
       (expr
        (when show-coach-p
          (etaf-view
           (etaf-balatro--coach-bar :session session :tokens tokens))))))))

(defun etaf-balatro--hand-card-nodes
    (session hand selected-ids animating tokens card-cols card-lines card-pad-v)
  "Build interactive lifted hand card slot nodes for HAND."
  (cl-loop for card in hand for idx from 0
           collect
           (let* ((card card)
                  (idx idx)
                  (cid (plist-get card :id))
                  (sel (and (memq cid selected-ids) t))
                  (enh (or (plist-get card :enhancement) 'none))
                  (enh-short (plist-get (etaf-balatro--enhancement-info enh) :short))
                  (cap (if (and enh-short (not (string-empty-p enh-short)))
                           (format "%d · %s" (1+ idx) enh-short)
                         (number-to-string (1+ idx)))))
             (etaf-view
              (etaf-balatro--card-slot
               :key cid :ref (intern (format "balatro-hand-card-%d" idx))
               :card card :selected sel :lift-p t :caption cap :tokens tokens
               :card-cols card-cols :card-lines card-lines :card-pad-v card-pad-v
               :disabled animating
               :on-press (lambda () (etaf-balatro-toggle-card session idx)))))))

(etaf-define-component etaf-balatro--hand-area
    (&key session tokens card-cols card-lines card-pad-v short-p narrow-p wide-gap-p)
  "Render the 8-card lifted interactive hand and action buttons."
  :render
  (let* ((hand (etaf-value (plist-get session :hand)))
         (selected-ids (etaf-value (plist-get session :selected-ids)))
         (sort-mode (etaf-value (plist-get session :sort-mode)))
         (animating (etaf-value (plist-get session :animating)))
         (discards (etaf-value (plist-get session :discards-left)))
         (coach-on (etaf-value (plist-get session :coach-enabled)))
         (records (etaf-value (plist-get session :records)))
         (best-ever (or (plist-get records :best-hand-score) 0))
         (wins (or (plist-get records :wins) 0))
         (can-play (and (not animating) (> (length selected-ids) 0)))
         (can-discard (and (not animating) (> (length selected-ids) 0) (> discards 0)))
         (btn-border (list '(px 1) 'solid (plist-get tokens :balatro-border-strong))))
    (etaf-view
     (column :class "balatro-hand-area" :width 'stretch :flex-shrink 0
             :padding (if short-p '((lh 0) (ch 2)) '((lh 1) (ch 2)))
             :item-gap '(lh 0)
             :background-color (plist-get tokens :balatro-surface)
             :border (list '(px 1) 'solid (plist-get tokens :balatro-border))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
         (text :color (plist-get tokens :balatro-fg) :font-weight 'bold
               (expr (format "手牌区 (已选 %d / 5 张 · 按数字 1-%d 选中或取消)"
                             (length selected-ids) (max 1 (length hand)))))
         (text :color (plist-get tokens :balatro-muted)
               (expr (format "排序：%s" (if (eq sort-mode 'rank) "按点数" "按花色")))))
       (flex :width 'stretch :justify-content 'center
             :column-gap (if wide-gap-p '(ch 2) '(ch 1))
         (expr (etaf-balatro--hand-card-nodes
                session hand selected-ids animating tokens card-cols card-lines card-pad-v)))
       (flex :width 'stretch :justify-content 'space-between :align-items 'center
             :flex-wrap 'wrap :row-gap '(lh 0) :column-gap '(ch 2)
             :padding-top (if short-p '(lh 0) '(lh 1))
             :border-top (list '(px 1) 'solid (plist-get tokens :balatro-border-soft))
         (row :item-gap '(ch 1) :flex-shrink 0
           (etaf-ui-button :ref 'balatro-play-btn
                        :label (if narrow-p "出牌" "出牌 · RET") :variant 'primary
                        :disabled (not can-play)
                        :on-press (lambda () (etaf-balatro-play-hand session)))
           (etaf-ui-button :ref 'balatro-discard-btn
                        :label (if narrow-p "弃牌" "弃牌 · d") :variant 'secondary
                        :bgcolor (when can-discard (plist-get tokens :balatro-mult-bg))
                        :color (when can-discard (plist-get tokens :balatro-mult-fg))
                        :border (if can-discard
                                    (list '(px 1) 'solid (plist-get tokens :balatro-mult-border))
                                  (list '(px 1) 'solid (plist-get tokens :balatro-border-soft)))
                        :disabled (not can-discard)
                        :on-press (lambda () (etaf-balatro-discard session)))
           (etaf-ui-button :ref 'balatro-sort-btn
                        :label (if narrow-p "排序" "切换排序 · s") :variant 'secondary
                        :border btn-border
                        :on-press (lambda () (etaf-balatro-cycle-sort session)))
           (etaf-ui-button :ref 'balatro-deck-btn
                        :label (if narrow-p "牌库" "牌库矩阵 · v") :variant 'secondary
                        :border btn-border
                        :on-press (lambda () (etaf-balatro-toggle-modal session 'deck)))
           (etaf-ui-button :ref 'balatro-hands-btn
                        :label (if narrow-p "牌型" "牌型表 · h") :variant 'secondary
                        :border btn-border
                        :on-press (lambda () (etaf-balatro-toggle-modal session 'hands))))
         (row :item-gap '(ch 2) :cross-align 'center
           (text :if (and (not narrow-p) (not short-p) (not animating))
                 :color (plist-get tokens :balatro-dim)
                 (expr (format "历史最高单手 %s · 胜场 %d"
                               (etaf-balatro--format-int best-ever) wins)))
           (etaf-ui-button :if (and (not coach-on) (not short-p))
                        :ref 'balatro-coach-show-btn :label "提示 · G" :variant 'ghost
                        :on-press (lambda () (etaf-balatro-toggle-coach session)))
           (etaf-ui-button :if animating
                        :ref 'balatro-skip-btn :label "跳过动画 · SPC" :variant 'primary
                        :on-press (lambda () (etaf-balatro-skip-animation session)))))))))

(provide 'etaf-balatro-views-play)
;;; etaf-balatro-views-play.el ends here
