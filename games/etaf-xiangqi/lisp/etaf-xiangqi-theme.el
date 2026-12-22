;;; -*- lexical-binding: t; -*-
;;; etaf-xiangqi-theme.el --- Unified dual-theme palettes for a xiangqi table
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'etaf)
(require 'etaf-ui)

(defun etaf-xiangqi--derive (p)
  "Derive engraved board and piece colors from dual-theme palette P."
  (if (plist-get p :dark-p)
      (list :xq-paper "#24343E" :xq-line "#6C8288" :xq-edge "#506B73"
            :xq-river "#90A5AA" :xq-piece "#EAE1CE" :xq-shadow "#061117"
            :xq-red "#AC382F" :xq-black "#2D414B"
            :xq-accent (plist-get p :ok))
    (list :xq-paper "#F0E2C6" :xq-line "#A98956" :xq-edge "#C6AC7D"
          :xq-river "#967E54" :xq-piece "#FFF8E7" :xq-shadow "#655139"
          :xq-red "#AD3830" :xq-black "#30424A"
          :xq-accent (plist-get p :accent))))

(etaf-ui-define-app-theme etaf-xiangqi
  :default 'paper
  :group 'etaf-xiangqi
  :title "中国象棋"
  :derive #'etaf-xiangqi--derive)

(defun etaf-xiangqi--theme-tokens (mode)
  "Return reactive `etaf-ui' theme tokens for `etaf-xiangqi' under MODE."
  (let* ((eff (if (eq mode 'dark) 'dark 'light))
         (p (etaf-ui-dual-theme-palette :app 'etaf-xiangqi :appearance eff)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-disabled-bg (plist-get p :surface-2)
                      :ui-button-secondary-fg (plist-get p :ink-1)
                      :ui-button-ghost-fg (plist-get p :ink-2)
                      :xq-paper (plist-get p :xq-paper)
                      :xq-line (plist-get p :xq-line)
                      :xq-edge (plist-get p :xq-edge)
                      :xq-river (plist-get p :xq-river)
                      :xq-piece (plist-get p :xq-piece)
                      :xq-shadow (plist-get p :xq-shadow)
                      :xq-red (plist-get p :xq-red)
                      :xq-black (plist-get p :xq-black)
                      :xq-accent (plist-get p :xq-accent)))))

(defconst etaf-xiangqi--light-theme
  (etaf-xiangqi--theme-tokens 'light)
  "Fallback light paper table and ivory pieces.")

(defconst etaf-xiangqi--dark-theme
  (etaf-xiangqi--theme-tokens 'dark)
  "Fallback slate night board and ivory pieces.")

(defun etaf-xiangqi--color (token)
  "Read reactive TOKEN from this instance's scoped theme."
  (etaf-theme-token token (plist-get etaf-xiangqi--light-theme token)))

(provide 'etaf-xiangqi-theme)
;;; etaf-xiangqi-theme.el ends here
