;;; etaf-bili-theme.el --- Unified dual-theme adapter for etaf-bili -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:

(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-bili nil
  "Bilibili client built with ETAF and Ebox."
  :group 'applications)

(defconst etaf-bili--theme-modes
  '((dark . "暗") (light . "亮"))
  "Host switch modes.")

(defvar etaf-bili--theme-mode-ref nil
  "Live appearance ref.")

(defun etaf-bili--derive (p)
  "Derive Bilibili domain tokens (`:gold') from palette P."
  (list :gold (plist-get p :warn)))

(defun etaf-bili--token-overrides (p)
  "Derive ETAF UI theme token overrides from Bilibili palette P."
  (let ((p2 (plist-get p :panel2))
        (ink (plist-get p :ink)))
    (list :ink ink
          :paper (plist-get p :bg)
          :panel (plist-get p :surface)
          :line (plist-get p :line)
          :muted (plist-get p :muted)
          :accent (plist-get p :accent)
          :accent-soft (plist-get p :accent-soft)
          :ui-disabled-bg (plist-get p :panel3)
          :ui-search-bg p2
          :ui-search-fg ink
          :ui-shell-bg p2
          :ui-window-title-bg p2)))

(etaf-define-app-theme etaf-bili
  :default 'bili
  :group 'etaf-bili
  :title "哔哩哔哩"
  :derive #'etaf-bili--derive
  :generate-helpers t
  :mode-var 'etaf-bili--theme-mode-ref
  :token-overrides #'etaf-bili--token-overrides)

(unless (assq 'bili etaf-custom-themes)
  (etaf-register-theme
   'bili
   :label "Bilibili Rose (Day / Night)"
   :light-label "Rose Day"
   :dark-label "Rose Night"
   :light '(:bg "#F1F3F7" :fg "#181C24"
            :sidebar "#E6E9F0" :surface-1 "#FFFFFF" :surface-2 "#F7F8FB" :surface-3 "#E9ECF2"
            :sunken "#E6E9F0" :track "#E9ECF2"
            :ink-2 "#4A5262" :ink-3 "#5F687A"
            :border "#D8DEE8" :border-subtle "#E3E8F0" :border-strong "#C0C8D6"
            :select "#FCE8F0" :hover "#E8ECF3"
            :accent "#B52B5C" :accent-fg "#FFFFFF" :accent-soft "#FCE8F0"
            :ok "#1D7548" :ok-soft "#DFF2E7"
            :warn "#945E06" :warn-soft "#FAF0DA"
            :danger "#BA2630" :danger-soft "#FCE6E8"
            :info "#1B649B" :info-soft "#E0EEF8"
            :violet "#6B3EC4" :violet-soft "#EDE5FC")
   :dark  '(:bg "#0B0E14" :fg "#ECF0F6"
            :sidebar "#080A0F" :surface-1 "#131720" :surface-2 "#191E29" :surface-3 "#212836"
            :sunken "#080A0F" :track "#212836"
            :ink-2 "#A4AEBF" :ink-3 "#828D9F"
            :border "#242C3B" :border-subtle "#1B212D" :border-strong "#364156"
            :select "#2B1B27" :hover "#161B26"
            :accent "#FB7299" :accent-fg "#1A080E" :accent-soft "#341C28"
            :ok "#4FB477" :ok-soft "#162E22"
            :warn "#E8B45C" :warn-soft "#332818"
            :danger "#FF7A7A" :danger-soft "#381C20"
            :info "#6FB4E8" :info-soft "#182B3C"
            :violet "#B695F8" :violet-soft "#27203D")))

(unless etaf-bili--theme-mode-ref
  (setq etaf-bili--theme-mode-ref
        (etaf-ref (if (plist-get (etaf-bili-palette) :dark-p) 'dark 'light))))

(provide 'etaf-bili-theme)
;;; etaf-bili-theme.el ends here
