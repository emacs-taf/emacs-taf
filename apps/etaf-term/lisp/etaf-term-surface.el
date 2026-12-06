;;; etaf-term-surface.el --- Pure ETAF embeddable terminal surface component -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Provides the public `<etaf-term-surface>' component backed by
;; `libghostty-vt'.  Every visible row is its own retained pure-ETAF component
;; (`etaf-term--row') emitting genuine ETAF `box' and `text' nodes (with native
;; colors, weights, decorations, clickable links, and `:translate' semantics) so
;; dirty terminal rows patch in O(dirty) while universal `etaf-ext' extensions
;; (`etaf-translate', `etaf-hints', `etaf-highlight', `etaf-export') work
;; naturally without any application-specific hacks.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-term-theme)
(require 'etaf-term-backend)

(etaf-define-component etaf-term--row (&key row-ref)
  "Render one retained pure-ETAF terminal row subscribed to ROW-REF."
  :render
  (let* ((row (etaf-value row-ref))
         (nodes (and (listp row) (plist-get row :nodes)))
         (prompt-p (and (listp row) (plist-get row :prompt-p)))
         (wrap-cont-p (and (listp row) (plist-get row :wrap-cont-p)))
         (props (cond
                 (prompt-p
                  '(:class "etaf-term-row" :width stretch :wrap-mode none :translate no))
                 (wrap-cont-p
                  '(:class "etaf-term-row etaf-term-wrap-cont" :width stretch :wrap-mode none))
                 (t
                  '(:class "etaf-term-row" :width stretch :wrap-mode none)))))
    (etaf-node 'box props (or nodes (list (etaf-node 'text nil (list " ")))))))

(etaf-define-component etaf-term-surface
    (&key pane palette (focused t) (ref 'term-surface) on-activate on-scroll)
  "Render live libghostty-vt terminal PANE as an embeddable pure-ETAF surface.
Each visible row mounts its own retained `etaf-term--row' bound to its row ref
so PTY output updates only dirty rows in O(dirty) while preserving full ETAF
View semantics."
  :render
  (let* ((pal (or (and (or (etaf-ref-p palette) (etaf-computed-p palette))
                       (etaf-value palette))
                  palette
                  (etaf-term--palette 'auto)))
         ;; Reading size-ref reactively re-renders only when grid dimensions change;
         ;; normal PTY output mutates only individual row-refs in O(dirty).
         (sz (etaf-value (etaf-term--pane-size-ref pane)))
         (cols (car sz))
         (rows (cdr sz))
         (row-refs (etaf-term--pane-row-refs pane))
         (sb (etaf-value (etaf-term--pane-scrollbar-ref pane)))
         (sb-total (or (plist-get sb :total) rows))
         (sb-offset (or (plist-get sb :offset) 0))
         (sb-len (or (plist-get sb :len) rows))
         (scrolled-up-p (< (+ sb-offset sb-len) sb-total))
         (visible-rows (if scrolled-up-p (max 1 (1- rows)) rows))
         (bg (plist-get pal :term-bg))
         (fg (plist-get pal :term-fg))
         (accent (plist-get pal :accent))
         (accent-soft (plist-get pal :accent-soft))
         (ink2 (plist-get pal :ink-2)))
    (etaf-view
     (column :ref ref
             :class (if focused "etaf-term-surface focused" "etaf-term-surface")
             :background-color bg
             :color fg
             :width (list 'ch cols)
             :tab-index -1
             :on-press (when (and on-activate (not focused))
                         (lambda () (funcall on-activate pane)))
             :on-scroll (when on-scroll (lambda (off) (funcall on-scroll pane off)))
       ;; Optional 1-row banner shown ONLY while scrolling through history
       (expr
        (when scrolled-up-p
          (etaf-view
           (flex :justify-content 'space-between
                 :background-color accent-soft
                 :color accent
                 :padding '((lh 0) (ch 1))
                 :height '(lh 1)
                 :wrap-mode 'none
                 :overflow 'hidden
                 :translate 'no
             (text :font-weight 'bold
                   (expr (format "历史回看 · 第 %d / %d 行"
                                 (1+ sb-offset) sb-total)))
             (box :color ink2
                  :role 'button
                  :tab-index 0
                  :pointer 'hand
                  :on-press (lambda () (etaf-term--pane-scroll pane 'bottom))
               (text "[回到底部]"))))))
       ;; Retained pure-ETAF row components — O(dirty) updates, zero fixed-1lh clipping
       (etaf-term--row :for (r (number-sequence 0 (1- visible-rows)))
                       :key r
                       :row-ref (aref row-refs r))))))

(provide 'etaf-term-surface)
;;; etaf-term-surface.el ends here
