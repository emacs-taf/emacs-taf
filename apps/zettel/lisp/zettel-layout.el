;;; zettel-layout.el --- Single-source responsive geometry for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Computes responsive dimensions for `zettel' from viewport columns, rows,
;; pixel width, collapsible sidebar state, and 5-way modal sheet placement
;; (`right', `left', `top', `bottom', `center') without ever compressing the
;; underlying 2D Card Wall columns.

;;; Code:

(require 'cl-lib)

(defconst zettel-layout-sidebar-cols 25
  "Character width of the collapsible left label and `#tag' navigation rail.")

(defun zettel-compute-layout (cols rows &optional width-px panel-p sidebar-open-p
                                   placement)
  "Compute layout plist for COLS, ROWS, WIDTH-PX, PANEL-P, SIDEBAR-OPEN-P."
  (let* ((safe-cols (max 40 (or cols 128)))
         (safe-rows (max 12 (or rows 32)))
         (w-px (max (* safe-cols 6) (or width-px (* safe-cols 8))))
         (char-px (/ (float w-px) safe-cols))
         (short-p (<= safe-rows 22))
         (is-panel (or panel-p (and (<= safe-cols 66) (<= safe-rows 18))))
         (pl (if (memq placement '(right left top bottom center))
                 placement
               'right))
         (tier (cond
                (is-panel 'panel)
                ((>= safe-cols 128) 'wide)
                ((>= safe-cols 92) 'medium)
                (t 'narrow)))
         (sidebar-p (and (not is-panel)
                         sidebar-open-p
                         (>= safe-cols 96)))
         (sidebar-cols (if sidebar-p zettel-layout-sidebar-cols 0))
         (sidebar-px (if sidebar-p (round (* sidebar-cols char-px)) 0))
         (canvas-cols (max 34 (- safe-cols sidebar-cols)))
         (canvas-px (max 220 (- w-px sidebar-px)))
         (topbar-rows (if (< safe-cols 88) 2 1))
         (footer-rows 1)
         (body-rows (max 8 (- safe-rows topbar-rows footer-rows)))
         ;; Uncompressed Card Wall grid inside canvas-cols
         (grid-cols (cond
                     (is-panel 1)
                     ((>= canvas-cols 102) 3)
                     ((>= canvas-cols 66) 2)
                     (t 1)))
         (outer-pad (if (>= canvas-cols 96) 3 2))
         (gap-ch 2)
         (avail-cols (max 28 (- canvas-cols (* 2 outer-pad)
                                (* (1- grid-cols) gap-ch))))
         (card-cols (max 26 (/ avail-cols grid-cols)))
         (card-px (max 180 (floor (* card-cols char-px))))
         (max-body-lines (if short-p 4 5))
         ;; 5-way Sheet geometry (`right', `left', `top', `bottom', `center')
         (sheet-cols (pcase pl
                       ((or 'left 'right)
                        (max 38 (min (- safe-cols 12) 68)))
                       ((or 'top 'bottom)
                        safe-cols)
                       (_
                        (max 38 (min (- safe-cols 6) 86)))))
         (sheet-rows (pcase pl
                       ((or 'left 'right) safe-rows)
                       ((or 'top 'bottom)
                        (max 12 (min (- safe-rows 4) 18)))
                       (_
                        (max 14 (min (- safe-rows 4) 26))))))
    (list :tier tier
          :panel-p is-panel
          :short-p short-p
          :placement pl
          :cols safe-cols
          :rows safe-rows
          :width-px w-px
          :char-px char-px
          :sidebar-p sidebar-p
          :sidebar-cols sidebar-cols
          :sidebar-px sidebar-px
          :canvas-cols canvas-cols
          :canvas-px canvas-px
          :topbar-rows topbar-rows
          :body-rows body-rows
          :outer-pad outer-pad
          :gap-ch gap-ch
          :grid-cols grid-cols
          :card-cols card-cols
          :card-px card-px
          :max-body-lines max-body-lines
          :sheet-cols sheet-cols
          :sheet-rows sheet-rows)))

(provide 'zettel-layout)
;;; zettel-layout.el ends here
