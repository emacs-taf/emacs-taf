;;; etaf-balatro-views.el --- Root responsive view composition for ETAF Balatro -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Root ETAF UI composition for `etaf-balatro'.  Assembles header, playing
;; layout, shop view, victory/gameover screen and controlled modals across
;; auto/dark/light themes and wide/medium/narrow/short viewports.

;;; Code:
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-balatro-theme)
(require 'etaf-balatro-engine)
(require 'etaf-balatro-model)
(require 'etaf-balatro-actions)
(require 'etaf-balatro-views-common)
(require 'etaf-balatro-views-play)
(require 'etaf-balatro-views-shop)
(require 'etaf-balatro-views-modals)

(defun etaf-balatro--root-metrics ()
  "Compute responsive layout flags from the current ETAF viewport and metrics."
  (let* ((vp (etaf-viewport))
         (metrics (etaf-display-metrics))
         (cw (max 1 (or (plist-get metrics :char-width) 1)))
         (lh (max 1 (or (plist-get metrics :line-height) 1)))
         (has-vh (and vp (numberp (cdr vp)) (> (cdr vp) 0)))
         (eff-cw (if (> cw 1) (max (float cw) (* lh 0.56)) 1.0))
         (eff-cols (if (and vp (numberp (car vp))) (/ (car vp) eff-cw) 144.0))
         (rows (if has-vh (cdr vp) 44))
         (narrow-p (< eff-cols 96))
         (medium-p (and (not narrow-p) (< eff-cols 132)))
         (short-p (< rows 30))
         (spacious-p (and (>= eff-cols 132) (>= rows 38))))
    (list :has-vh has-vh
          :narrow-p narrow-p
          :medium-p medium-p
          :short-p short-p
          :compact-v-p (< rows 37)
          :show-coach-p (>= rows 35)
          :tall-p (>= rows 40)
          :extra-tall-p (>= rows 45)
          :spacious-p spacious-p
          :card-pad-v (not short-p)
          :card-cols (if spacious-p 9 7)
          :card-lines (cond (spacious-p 5) ((not short-p) 4) (t 3)))))

(defun etaf-balatro--root-playing-body (session tok m)
  "Build playing-phase body view for SESSION using layout metrics M."
  (let ((narrow-p (plist-get m :narrow-p))
        (medium-p (plist-get m :medium-p))
        (short-p (plist-get m :short-p))
        (compact-v-p (plist-get m :compact-v-p))
        (show-coach-p (plist-get m :show-coach-p))
        (tall-p (plist-get m :tall-p))
        (extra-tall-p (plist-get m :extra-tall-p))
        (spacious-p (plist-get m :spacious-p))
        (card-pad-v (plist-get m :card-pad-v))
        (card-cols (plist-get m :card-cols))
        (card-lines (plist-get m :card-lines)))
    (if narrow-p
        (etaf-view
         (flex :flex-direction 'column :width 'stretch :flex-grow 1 :row-gap '(lh 0)
           (etaf-balatro--narrow-hud :session session :tokens tok)
           (etaf-balatro--joker-bar :session session :tokens tok
                                    :narrow-p t :medium-p nil :short-p t)
           (etaf-balatro--play-stage :session session :tokens tok
                                     :card-cols card-cols :card-lines card-lines
                                     :card-pad-v nil :short-p t :show-coach-p nil)
           (etaf-balatro--hand-area :session session :tokens tok
                                    :card-cols card-cols :card-lines card-lines
                                    :card-pad-v nil :short-p t :narrow-p t :wide-gap-p nil)))
      (etaf-view
       (flex :width 'stretch :flex-grow 1
             :column-gap (if medium-p '(ch 2) '(ch 3)) :align-items 'stretch
         (etaf-balatro--sidebar :session session :tokens tok
                                :short-p short-p :compact-v-p compact-v-p
                                :tall-p tall-p :extra-tall-p extra-tall-p)
         (flex :flex-direction 'column :flex-grow 1 :flex-basis '(ch 0)
               :min-width '(ch 0) :height 'stretch
               :row-gap (if compact-v-p '(lh 0) '(lh 1))
           (etaf-balatro--joker-bar :session session :tokens tok
                                    :narrow-p nil :medium-p medium-p
                                    :short-p compact-v-p :extra-tall-p extra-tall-p)
           (etaf-balatro--play-stage :session session :tokens tok
                                     :card-cols card-cols :card-lines card-lines
                                     :card-pad-v card-pad-v :short-p compact-v-p
                                     :show-coach-p show-coach-p)
           (etaf-balatro--hand-area :session session :tokens tok
                                    :card-cols card-cols :card-lines card-lines
                                    :card-pad-v card-pad-v :short-p (not extra-tall-p)
                                    :narrow-p nil :wide-gap-p spacious-p)))))))

(etaf-define-component etaf-balatro--root (&key session keys on-dismiss)
  "Root responsive ETAF Component for `etaf-balatro'."
  :bindings
  ((tokens (etaf-computed
            (lambda ()
              (etaf-value etaf-balatro--theme-epoch)
              (etaf-balatro--tokens
               (etaf-value (plist-get session :appearance)))))))
  :setup
  (let ((root-buf (when-let* ((rt (etaf-current-runtime)))
                    (etaf-runtime-buffer rt))))
    (etaf-theme-provide tokens)
    (etaf-watch (plist-get session :modal)
                (lambda (new _old)
                  (cond
                   ((null new) (etaf-balatro--focus-ref 'balatro-root root-buf))
                   ((eq new 'guide) (etaf-balatro--focus-ref 'balatro-guide-next root-buf))))
                :flush 'post :name 'balatro-modal-focus)
    (etaf-watch (plist-get session :phase)
                (lambda (_new _old)
                  (unless (etaf-balatro--val session :modal)
                    (etaf-balatro--focus-ref 'balatro-root root-buf)))
                :flush 'post :name 'balatro-phase-focus)
    (etaf-on-mounted
     (lambda ()
       (unless (etaf-balatro--val session :modal)
         (etaf-balatro--focus-ref 'balatro-root root-buf)))))
  :render
  (let* ((tok (etaf-value tokens))
         (phase (etaf-value (plist-get session :phase)))
         (m (etaf-balatro--root-metrics))
         (narrow-p (plist-get m :narrow-p))
         (medium-p (plist-get m :medium-p))
         (compact-v-p (plist-get m :compact-v-p))
         (body (pcase phase
                 ('shop
                  (etaf-view
                   (etaf-balatro--shop-view :session session :tokens tok
                                            :narrow-p narrow-p :medium-p medium-p
                                            :short-p compact-v-p
                                            :extra-tall-p (plist-get m :extra-tall-p))))
                 ((or 'victory 'gameover)
                  (etaf-view
                   (etaf-balatro--end-view :session session :tokens tok)))
                 (_ (etaf-balatro--root-playing-body session tok m)))))
    (etaf-view
     (flex :ref 'balatro-root :class (format "balatro-root is-%s" phase)
           :tab-index -1 :flex-direction 'column :position 'relative
           :width 'stretch :height (when (plist-get m :has-vh) '(vh 100))
           :background-color (plist-get tok :balatro-bg)
           :color (plist-get tok :balatro-fg)
           :keys keys :on-dismiss on-dismiss
           :on-press-capture
           (lambda ()
             (when (etaf-event-pointer-p)
               (pcase (etaf-balatro--val session :modal)
                 ('guide (etaf-balatro--focus-ref 'balatro-guide-next))
                 ('nil (etaf-balatro--focus-ref 'balatro-root))
                 (_ nil))))
           :aria-label "ETAF Balatro 文字卡牌构筑肉鸽"
           :help '("牌局：1-8 选牌，RET 出牌，d 弃牌，s 排序，SPC 立即完成动画，u / U 用消耗品（塔罗需先选牌）。"
                   "构筑：, / . 调整小丑左右顺序（+倍率放×倍率左侧），商店 1-4 购买，r 刷新，x 出售，RET 下一关。"
                   "全局：g 60 秒新手指引，G 开关实战提示，v 52 张牌库矩阵，h 牌型表，t 切换主题模式，N 新开局，q 关闭。")
       (etaf-balatro--header :session session :tokens tok
                             :compact narrow-p :medium-p medium-p)
       (flex :flex-direction 'column :width 'stretch :flex-grow 1 :min-height '(lh 0)
             :padding (if (or compact-v-p medium-p) '((lh 0) (ch 2)) '((lh 1) (ch 3)))
         (expr body))
       (etaf-balatro--modals :session session :tokens tok)))))

(provide 'etaf-balatro-views)
;;; etaf-balatro-views.el ends here
