;;; etaf-telega-theme.el --- Unified dual-theme adapter for etaf-telega -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(unless (assq 'telegram etaf-ui-custom-themes)
  (etaf-ui-register-theme
   'telegram
   :label "Telegram Sky (Day / Night)"
   :light-label "Sky Day"
   :dark-label "Sky Night"
   :light '(:bg "#ffffff" :fg "#111827"
            :sidebar "#eff2f6" :surface-1 "#f3f5f8" :surface-2 "#e9eef4" :surface-3 "#dde4ed"
            :sunken "#e9eef4" :track "#dde4ed"
            :ink-2 "#4b5563" :ink-3 "#646e7d"
            :border "#e3e8ee" :border-subtle "#eef2f6" :border-strong "#c7d0dc"
            :select "#d9ecfb" :hover "#edf1f6"
            :accent "#196fb3" :accent-fg "#ffffff" :accent-soft "#dbeafe"
            :ok "#167c42" :ok-soft "#dcfce7"
            :warn "#9c6008" :warn-soft "#fef3c7"
            :danger "#c8232c" :danger-soft "#fee2e2"
            :info "#196fb3" :info-soft "#dbeafe"
            :violet "#6d41c7" :violet-soft "#ede9fe")
   :dark  '(:bg "#191a1c" :fg "#e9eef4"
            :sidebar "#141517" :surface-1 "#202225" :surface-2 "#26292e" :surface-3 "#2f3339"
            :sunken "#17181a" :track "#2f3339"
            :ink-2 "#9aa8b8" :ink-3 "#8492a2"
            :border "#303338" :border-subtle "#26282b" :border-strong "#444950"
            :select "#2b5278" :hover "#23262a"
            :accent "#5eacef" :accent-fg "#0b1622" :accent-soft "#2b5278"
            :ok "#4fbf67" :ok-soft "#193322"
            :warn "#f0ae46" :warn-soft "#382c19"
            :danger "#ff7373" :danger-soft "#3b1e20"
            :info "#5eacef" :info-soft "#1c3146"
            :violet "#b896f7" :violet-soft "#2b233d")))

(etaf-ui-define-app-theme etaf-telega
  :default 'telegram
  :group 'etaf-telega
  :title "Telegram")

(defvar etaf-telega--theme-mode (etaf-ref 'auto)
  "Live appearance ref.")

(defconst etaf-telega--surface-modes
  '((light . "亮") (auto . "随") (dark . "暗"))
  "Host switch modes.")

(defvar etaf-telega--canvas-version (etaf-ref 0)
  "Palette generation cell.")

(defconst etaf-telega--senders
  '((dark  "#f48fb1" "#64b5f6" "#ce93d8" "#81c784"
           "#ffb74d" "#ef9a9a" "#4dd0e1" "#fff176")
    (light "#d6336c" "#1d4ed8" "#7c3aed" "#15803d"
           "#b45309" "#b91c1c" "#0e7490" "#a16207")))

(defun etaf-telega--theme-name ()
  "Return active effective mode (`dark', `light' or `native')."
  (let* ((cell (etaf-value etaf-telega--theme-mode))
         (var-val etaf-telega-theme)
         (c (if (memq cell '(dark light native))
                cell
              (if (memq var-val '(dark light native)) var-val cell))))
    (cond
     ((eq c 'native) 'native)
     ((memq c '(dark light)) c)
     ((and (listp var-val) (memq (plist-get var-val :appearance) '(dark light)))
      (plist-get var-val :appearance))
     ((eq (etaf-appearance) 'dark) 'dark)
     (t 'light))))

(defun etaf-telega--host-palette ()
  "Return base semantic palette from `etaf-ui-dual-theme-palette'."
  (etaf-value etaf-telega--canvas-version)
  (let ((name (etaf-telega--theme-name)))
    (if (eq name 'native)
        (etaf-ui-dual-theme-palette :family 'native)
      (etaf-ui-dual-theme-palette
       :app 'etaf-telega
       :appearance (if (eq name 'light) 'light 'dark)))))

(defun etaf-telega--palette ()
  "Return active Telegram domain alist palette."
  (let* ((name (etaf-telega--theme-name))
         (p (etaf-telega--host-palette))
         (native (eq name 'native))
         (dark-p (plist-get p :dark-p))
         (bg (plist-get p :surface-0))
         (canvas (if native bg (plist-get p :sunken))))
    (append
     `((:bg . ,(unless native bg))
       (:surface . ,(unless native bg))
       (:surface-2 . ,(plist-get p :surface-1))
       (:canvas . ,canvas)
       (:chat-bg . ,(unless native canvas))
       (:bubble-in . ,(if (not dark-p) "#ffffff" (plist-get p :surface-2)))
       (:bubble-out . ,(plist-get p :select))
       (:senders . ,(cdr (assq (if dark-p 'dark 'light) etaf-telega--senders))))
     (cl-loop for (k v) on p by #'cddr collect (cons k v)))))

(defun etaf-telega-color (key)
  "Return the active palette's color for KEY."
  (let ((e (assq key (etaf-telega--palette))))
    (if e
        (cdr e)
      (if (eq (etaf-telega--theme-name) 'dark) "#e9eef4" "#111827"))))

(defun etaf-telega-sender-color (name)
  "Return the active palette's stable sender color for NAME."
  (let ((colors (or (alist-get :senders (etaf-telega--palette))
                    (cdr (assq 'dark etaf-telega--senders))))
        (hash 0))
    (dolist (ch (string-to-list (or name "")))
      (setq hash (mod (+ (* hash 31) ch) 1000003)))
    (nth (mod hash (length colors)) colors)))

(defun etaf-telega-theme-defaults ()
  "Return the ETAF UI token plist for the active palette."
  (let* ((p (etaf-telega--host-palette))
         (bg (plist-get p :surface-0))
         (panel (plist-get p :surface-1))
         (ink (plist-get p :ink-1))
         (muted (plist-get p :ink-2))
         (bdr (plist-get p :border)))
    (etaf-ui-host-theme-tokens
     :palette p
     :overrides (list :ui-panel-bg panel
                      :ui-panel-fg ink
                      :ui-panel-border bdr
                      :ui-divider-bg bdr
                      :ui-picker-item-bg panel
                      :ui-picker-item-fg ink
                      :ui-picker-item-muted-fg muted
                      :ui-search-bg panel
                      :ui-search-fg ink
                      :ui-disabled-bg bg
                      :ui-disabled-border bdr
                      :ui-button-secondary-bg (plist-get p :accent-soft)
                      :ui-button-ghost-bg bg
                      :ui-range-track bdr
                      :ui-success-bg panel
                      :ui-danger-fg muted
                      :ui-danger-bg panel
                      :ui-warning-fg muted
                      :ui-warning-bg panel
                      :ui-info-fg "#FFFFFF"
                      :ui-info-bg (plist-get p :accent)))))

(provide 'etaf-telega-theme)
;;; etaf-telega-theme.el ends here
