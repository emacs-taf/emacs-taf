;;; etaf-balatro-actions.el --- Jokers, Tarots, shop and UI session actions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Session mutations for `etaf-balatro' covering Joker management, targeted
;; Tarot sculpting, Planet upgrades, shop purchases and rerolls, appearance,
;; modals, interactive onboarding guide, Coach toggle and run restarts.

;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-balatro-engine)
(require 'etaf-balatro-model)

;; ---------------------------------------------------------------------------
;; Jokers, Planets & Targeted Tarots
;; ---------------------------------------------------------------------------

;;;###autoload
(defun etaf-balatro-select-joker (session index)
  "Select owned Joker at 0-based INDEX in SESSION."
  (etaf-balatro--require-session session)
  (let ((len (length (etaf-balatro--val session :jokers))))
    (when (and (> len 0) (integerp index))
      (etaf-balatro--set session :selected-joker-index
                         (max 0 (min (1- len) index)))))
  (etaf-balatro--val session :selected-joker-index))

;;;###autoload
(defun etaf-balatro-move-joker (session delta)
  "Shift the selected Joker left (DELTA < 0) or right (DELTA > 0) in SESSION."
  (etaf-balatro--require-session session)
  (unless (etaf-balatro--val session :animating)
    (let* ((jokers (copy-sequence (etaf-balatro--val session :jokers)))
           (len (length jokers))
           (idx (or (etaf-balatro--val session :selected-joker-index) 0))
           (target (+ idx (if (< delta 0) -1 1))))
      (cond
       ((<= len 1)
        (etaf-balatro--set session :message "拥有至少 2 张小丑后可用 [, / .] 调整结算顺序"))
       ((and (>= idx 0) (< idx len) (>= target 0) (< target len))
        (let ((a (nth idx jokers))
              (b (nth target jokers)))
          (setf (nth idx jokers) b
                (nth target jokers) a)
          (etaf-batch
            (etaf-balatro--set session :jokers jokers)
            (etaf-balatro--set session :selected-joker-index target)
            (etaf-balatro--set session :message
                               (format "已将「%s」移至槽位 %d"
                                       (plist-get a :name) (1+ target)))))))))
  (etaf-balatro--val session :jokers))

;;;###autoload
(defun etaf-balatro-sell-joker (session &optional index)
  "Sell owned Joker at INDEX (or currently selected Joker) in SESSION."
  (etaf-balatro--require-session session)
  (unless (etaf-balatro--val session :animating)
    (let* ((jokers (etaf-balatro--val session :jokers))
           (len (length jokers))
           (idx (if (integerp index) index
                  (or (etaf-balatro--val session :selected-joker-index) 0))))
      (when (and (> len 0) (>= idx 0) (< idx len))
        (let* ((victim (nth idx jokers))
               (price (etaf-balatro--joker-sell-price victim))
               (rest (cl-loop for j in jokers for i from 0
                              unless (= i idx) collect j)))
          (etaf-batch
            (etaf-balatro--set session :jokers rest)
            (etaf-balatro--set session :selected-joker-index
                               (max 0 (min (1- (length rest)) idx)))
            (etaf-balatro--set session :money (+ (etaf-balatro--val session :money) price))
            (etaf-balatro--set session :message
                               (format "已出售「%s」，获得 $%d"
                                       (plist-get victim :name) price)))))))
  (etaf-balatro--val session :jokers))

(defun etaf-balatro--upgrade-hand-level (session hand-type)
  "Increment HAND-TYPE level by 1 in SESSION and return the updated stats."
  (let* ((levels (copy-alist (etaf-balatro--val session :hand-levels)))
         (cell (assq hand-type levels)))
    (if cell
        (setcdr cell (1+ (cdr cell)))
      (push (cons hand-type 2) levels))
    (etaf-balatro--set session :hand-levels levels)
    (etaf-balatro--hand-stats hand-type levels)))

(defun etaf-balatro--tarot-enhance (session item selected-ids hand deck labels rest-consumables)
  "Apply enhancement Tarot ITEM to SELECTED-IDS in SESSION."
  (let* ((enh (plist-get item :enhancement))
         (enh-name (plist-get (etaf-balatro--enhancement-info enh) :name)))
    (dolist (c hand)
      (when (memq (plist-get c :id) selected-ids)
        (plist-put c :enhancement enh)))
    (dolist (c deck)
      (when (memq (plist-get c :id) selected-ids)
        (plist-put c :enhancement enh)))
    (etaf-batch
      (etaf-balatro--set session :hand hand)
      (etaf-balatro--set session :deck deck)
      (etaf-balatro--set session :selected-ids nil)
      (etaf-balatro--set session :consumables rest-consumables)
      (etaf-balatro--set session :message
                         (format "塔罗「%s」施放完成：%s 已永久锻造为 [%s]"
                                 (plist-get item :name) labels enh-name)))))

(defun etaf-balatro--tarot-suit (session item selected-ids hand deck labels rest-consumables)
  "Apply suit-conversion Tarot ITEM to SELECTED-IDS in SESSION."
  (let* ((suit (plist-get item :suit))
         (sname (etaf-balatro--suit-name suit)))
    (dolist (c hand)
      (when (memq (plist-get c :id) selected-ids)
        (plist-put c :suit suit)))
    (dolist (c deck)
      (when (memq (plist-get c :id) selected-ids)
        (plist-put c :suit suit)))
    (let ((sorted (etaf-balatro--sort-cards hand (etaf-balatro--val session :sort-mode))))
      (etaf-batch
        (etaf-balatro--set session :hand sorted)
        (etaf-balatro--set session :deck deck)
        (etaf-balatro--set session :selected-ids nil)
        (etaf-balatro--set session :consumables rest-consumables)
        (etaf-balatro--set session :message
                           (format "塔罗「%s」施放完成：%s 已永久转化为 %s %s"
                                   (plist-get item :name) labels
                                   (etaf-balatro--suit-glyph suit) sname))))))

(defun etaf-balatro--tarot-destroy (session item selected-ids hand deck labels rest-consumables)
  "Apply card-destruction Tarot ITEM to SELECTED-IDS in SESSION."
  (let* ((kept-hand (cl-remove-if
                     (lambda (c) (memq (plist-get c :id) selected-ids))
                     hand))
         (kept-deck (cl-remove-if
                     (lambda (c) (memq (plist-get c :id) selected-ids))
                     deck))
         (dealt (etaf-balatro--draw-up-to
                 (etaf-balatro--val session :draw-pile)
                 kept-hand etaf-balatro--hand-size))
         (sorted (etaf-balatro--sort-cards
                  (cdr dealt) (etaf-balatro--val session :sort-mode))))
    (etaf-batch
      (etaf-balatro--set session :hand sorted)
      (etaf-balatro--set session :draw-pile (car dealt))
      (etaf-balatro--set session :deck kept-deck)
      (etaf-balatro--set session :selected-ids nil)
      (etaf-balatro--set session :consumables rest-consumables)
      (etaf-balatro--set session :message
                         (format "塔罗「%s」施放完成：已从牌库永久销毁 %s（现余 %d 张）"
                                 (plist-get item :name) labels (length kept-deck))))))

(defun etaf-balatro--apply-tarot (session item rest-consumables)
  "Apply targeted Tarot ITEM to currently selected hand cards in SESSION."
  (let* ((phase (etaf-balatro--val session :phase))
         (selected-ids (etaf-balatro--val session :selected-ids))
         (max-t (or (plist-get item :max-targets) 1))
         (tname (plist-get item :name)))
    (cond
     ((not (eq phase 'playing))
      (etaf-balatro--set session :message
                         (format "塔罗「%s」需在牌局中选中 1-%d 张手牌后再使用" tname max-t)))
     ((null selected-ids)
      (etaf-balatro--set session :message
                         (format "请先按数字 1-8 选中 1-%d 张手牌，再施放塔罗「%s」" max-t tname)))
     ((> (length selected-ids) max-t)
      (etaf-balatro--set session :message
                         (format "塔罗「%s」最多作用于 %d 张牌（当前已选 %d 张）"
                                 tname max-t (length selected-ids))))
     (t
      (let* ((hand (mapcar #'copy-sequence (etaf-balatro--val session :hand)))
             (deck (mapcar #'copy-sequence (etaf-balatro--val session :deck)))
             (targets (cl-remove-if-not
                       (lambda (c) (memq (plist-get c :id) selected-ids))
                       hand))
             (labels (mapconcat #'etaf-balatro--card-label targets "、")))
        (pcase (plist-get item :effect)
          ('enhance (etaf-balatro--tarot-enhance session item selected-ids hand deck labels rest-consumables))
          ('suit (etaf-balatro--tarot-suit session item selected-ids hand deck labels rest-consumables))
          ('destroy (etaf-balatro--tarot-destroy session item selected-ids hand deck labels rest-consumables))))))))

;;;###autoload
(defun etaf-balatro-use-consumable (session &optional index)
  "Use held consumable (Planet or targeted Tarot) at 0-based INDEX in SESSION."
  (etaf-balatro--require-session session)
  (unless (etaf-balatro--val session :animating)
    (let* ((items (etaf-balatro--val session :consumables))
           (idx (or index 0))
           (item (and (>= idx 0) (< idx (length items)) (nth idx items))))
      (cond
       ((null items)
        (etaf-balatro--set session :message "消耗品槽位为空（过关后可在商店购入星球或塔罗牌）"))
       ((null item)
        (etaf-balatro--set session :message
                           (format "消耗品槽 %d 为空，请按 [u] 使用槽 1" (1+ idx))))
       (t
        (let ((rest (cl-loop for x in items for i from 0
                             unless (= i idx) collect x)))
          (pcase (plist-get item :kind)
            ('tarot
             (etaf-balatro--apply-tarot session item rest))
            (_
             (let ((stats (etaf-balatro--upgrade-hand-level
                           session (plist-get item :hand-type))))
               (etaf-batch
                 (etaf-balatro--set session :consumables rest)
                 (etaf-balatro--set session :message
                                    (format "使用行星「%s」：%s 升至 Lv.%d（%d × %d）"
                                            (plist-get item :name)
                                            (plist-get stats :name)
                                            (plist-get stats :level)
                                            (plist-get stats :chips)
                                            (plist-get stats :mult))))))))))))
  (etaf-balatro--val session :consumables))

;; ---------------------------------------------------------------------------
;; Shop Actions
;; ---------------------------------------------------------------------------

(defun etaf-balatro--buy-shop-kind (session shop item money)
  "Complete purchase of ITEM from SHOP with current MONEY in SESSION."
  (let ((kind (plist-get item :kind))
        (cost (plist-get item :cost)))
    (pcase kind
      ('joker
       (let ((jokers (etaf-balatro--val session :jokers)))
         (if (>= (length jokers) etaf-balatro--max-jokers)
             (etaf-balatro--set session :message
                                "小丑槽位已满（5 / 5），请先按 x 出售旧小丑")
           (let ((new-joker (etaf-balatro--make-joker
                             (plist-get item :joker-id)
                             (etaf-balatro--next-uid session))))
             (plist-put item :sold t)
             (etaf-batch
               (etaf-balatro--set session :money (- money cost))
               (etaf-balatro--set session :jokers (append jokers (list new-joker)))
               (etaf-balatro--set session :selected-joker-index (length jokers))
               (etaf-balatro--set session :shop shop)
               (etaf-balatro--set session :message
                                  (format "已购入小丑「%s」"
                                          (plist-get new-joker :name))))))))
      ('planet
       (plist-put item :sold t)
       (let ((stats (etaf-balatro--upgrade-hand-level
                     session (plist-get item :hand-type))))
         (etaf-batch
           (etaf-balatro--set session :money (- money cost))
           (etaf-balatro--set session :shop shop)
           (etaf-balatro--set session :message
                              (format "购买行星「%s」：%s 升至 Lv.%d（%d × %d）"
                                      (plist-get item :name)
                                      (plist-get stats :name)
                                      (plist-get stats :level)
                                      (plist-get stats :chips)
                                      (plist-get stats :mult))))))
      ('tarot
       (let ((cons-list (etaf-balatro--val session :consumables)))
         (if (>= (length cons-list) etaf-balatro--max-consumables)
             (etaf-balatro--set session :message
                                "消耗品槽位已满（2 / 2），请先使用已有消耗品")
           (let ((new-tarot (etaf-balatro--make-tarot
                             (plist-get item :tarot-id)
                             (etaf-balatro--next-uid session))))
             (plist-put item :sold t)
             (etaf-batch
               (etaf-balatro--set session :money (- money cost))
               (etaf-balatro--set session :consumables (append cons-list (list new-tarot)))
               (etaf-balatro--set session :shop shop)
               (etaf-balatro--set session :message
                                  (format "已购入塔罗「%s」存入消耗品槽（战内选牌按 u / U 施放）"
                                          (plist-get new-tarot :name)))))))))))

;;;###autoload
(defun etaf-balatro-buy-shop-item (session index)
  "Purchase shop shelf item at 0-based INDEX in SESSION."
  (etaf-balatro--require-session session)
  (when (eq (etaf-balatro--val session :phase) 'shop)
    (let* ((shop (mapcar #'copy-sequence (etaf-balatro--val session :shop)))
           (item (and (integerp index) (>= index 0) (< index (length shop))
                      (nth index shop)))
           (money (etaf-balatro--val session :money)))
      (cond
       ((null item) nil)
       ((plist-get item :sold)
        (etaf-balatro--set session :message "该商品已售罄"))
       ((< money (plist-get item :cost))
        (etaf-balatro--set session :message
                           (format "金币不足（需要 $%d，当前 $%d）"
                                   (plist-get item :cost) money)))
       (t
        (etaf-balatro--buy-shop-kind session shop item money)))))
  (etaf-balatro--val session :shop))

;;;###autoload
(defun etaf-balatro-reroll-shop (session)
  "Spend $5 to roll 4 fresh shop items in SESSION."
  (etaf-balatro--require-session session)
  (when (eq (etaf-balatro--val session :phase) 'shop)
    (let ((money (etaf-balatro--val session :money)))
      (if (< money 5)
          (etaf-balatro--set session :message "金币不足 $5，无法刷新商店")
        (let ((shop (etaf-balatro--generate-shop
                     (etaf-balatro--val session :jokers)
                     (plist-get session :rng)
                     (lambda () (etaf-balatro--next-uid session)))))
          (etaf-batch
            (etaf-balatro--set session :money (- money 5))
            (etaf-balatro--set session :shop shop)
            (etaf-balatro--set session :message "已花费 $5 刷新商店货架"))))))
  (etaf-balatro--val session :shop))

;;;###autoload
(defun etaf-balatro-next-blind (session)
  "Leave the shop and begin the next Blind in SESSION."
  (etaf-balatro--require-session session)
  (when (eq (etaf-balatro--val session :phase) 'shop)
    (let* ((coords (etaf-balatro--next-blind-coords
                    (etaf-balatro--val session :ante)
                    (etaf-balatro--val session :blind))))
      (etaf-balatro--deal-blind session (car coords) (cdr coords))))
  (etaf-balatro-state session))

;; ---------------------------------------------------------------------------
;; Appearance, Modals, Onboarding Guide, Coach & Restart
;; ---------------------------------------------------------------------------

;;;###autoload
(defun etaf-balatro-toggle-appearance (session)
  "Cycle SESSION appearance through `auto', `dark' and `light' and return it."
  (etaf-balatro--require-session session)
  (let* ((cur (etaf-balatro--val session :appearance))
         (next (pcase cur ('auto 'dark) ('dark 'light) (_ 'auto))))
    (etaf-balatro--set session :appearance next)
    next))

;;;###autoload
(defun etaf-balatro-toggle-modal (session modal)
  "Toggle MODAL (`deck', `hands', `guide' or nil) in SESSION."
  (etaf-balatro--require-session session)
  (unless (memq modal '(nil deck hands guide))
    (signal 'etaf-balatro-error (list "Unknown modal" modal)))
  (let* ((cur (etaf-balatro--val session :modal))
         (next (if (or (null modal) (eq cur modal)) nil modal)))
    (when (and (eq cur 'guide) (null next))
      (etaf-balatro--update-records session (lambda (r) (plist-put r :tutorial-seen t))))
    (etaf-balatro--set session :modal next)
    next))

;;;###autoload
(defun etaf-balatro-open-guide (session &optional step)
  "Open the 4-step interactive beginner guide in SESSION at 0-based STEP."
  (etaf-balatro--require-session session)
  (let ((idx (max 0 (min (1- etaf-balatro--guide-page-count) (or step 0)))))
    (etaf-batch
      (etaf-balatro--set session :guide-step idx)
      (etaf-balatro--set session :modal 'guide))
    idx))

;;;###autoload
(defun etaf-balatro-guide-step (session delta)
  "Step the interactive beginner guide in SESSION by DELTA (-1 or +1).
Stepping past the final page closes the guide and records completion."
  (etaf-balatro--require-session session)
  (let* ((cur (or (etaf-balatro--val session :guide-step) 0))
         (next (+ cur (if (< delta 0) -1 1))))
    (cond
     ((>= next etaf-balatro--guide-page-count)
      (etaf-balatro--update-records session (lambda (r) (plist-put r :tutorial-seen t)))
      (etaf-balatro--set session :modal nil)
      nil)
     (t
      (let ((clamped (max 0 next)))
        (etaf-balatro--set session :guide-step clamped)
        clamped)))))

;;;###autoload
(defun etaf-balatro-toggle-coach (session)
  "Toggle the contextual in-game Coach ribbon in SESSION and persist it."
  (etaf-balatro--require-session session)
  (let ((next (not (etaf-balatro--val session :coach-enabled))))
    (etaf-balatro--set session :coach-enabled next)
    (etaf-balatro--update-records session (lambda (r) (plist-put r :coach-enabled next)))
    next))

;;;###autoload
(defun etaf-balatro-restart (session &optional seed)
  "Restart SESSION with a fresh run, optionally using integer SEED."
  (etaf-balatro--require-session session)
  (let ((next-seed (if (integerp seed)
                       seed
                     (1+ (mod (or (etaf-balatro--val session :seed) 4821) 8999)))))
    (etaf-balatro--init-run-state session next-seed nil)
    (etaf-balatro-state session)))

(provide 'etaf-balatro-actions)
;;; etaf-balatro-actions.el ends here
