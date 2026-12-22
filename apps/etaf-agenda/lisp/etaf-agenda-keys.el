;;; etaf-agenda-keys.el --- Key binding table and help notes of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Declares the concise, conflict-free root Host `:keys' and `:help' notes for
;; `etaf-agenda'.  Framework-reserved keys (`Escape', `Tab', `S-Tab', `?',
;; `M-g', `C-g' and physical arrow keys) are never overridden here; spatial and
;; directional navigation integrate through ETAF's native `:region' and
;; `:on-direction' protocol.

;;; Code:

(require 'cl-lib)
(require 'etaf-agenda-i18n)

(defcustom etaf-agenda-key-bindings nil
  "Optional alist overriding default key bindings in `etaf-agenda'.
Each element is (ACTION-KEY . KEY-STRING), for example
`((:add . \"n\") (:toggle . \"SPC\"))'.  Keys reserved by the ETAF
framework (`Escape', `Tab', `?', `M-g', `C-g' and arrow keys) remain
managed by the framework."
  :type '(alist :key-type symbol :value-type string)
  :group 'etaf-agenda)

(defun etaf-agenda-help-notes ()
  "Return localized non-binding usage notes for ETAF's `?' help modal."
  (etaf-agenda-i18n-help-notes))

(defun etaf-agenda--key-for (action default-key)
  "Return the effective key binding for ACTION from `etaf-agenda-key-bindings'."
  (or (cdr (assq action etaf-agenda-key-bindings)) default-key))

(defun etaf-agenda-keys (handlers)
  "Build the root Host `:keys' list from HANDLERS plist.
Every binding is a (KEY FN LABEL) triple consumed by both ETAF key dispatch
and the native `?' help modal."
  (mapcar
   (lambda (spec)
     (let ((action (nth 0 spec))
           (default-key (nth 1 spec))
           (label (etaf-agenda-tr (nth 2 spec))))
       (list (if (keywordp default-key)
                 default-key
               (etaf-agenda--key-for action default-key))
             (plist-get handlers action)
             label)))
   '((:view-today "M-1" "Today view")
     (:view-calendar "M-2" "Calendar view")
     (:view-list "M-3" "List view")
     (:view-project "M-4" "Projects view")
     (:view-habits "M-5" "Habits view")
     (:view-review "M-6" "Review view")
     (:next-row "j" "Next item")
     (:prev-row "k" "Previous item")
     (:next-group "J" "Next group / +10 rows")
     (:prev-group "K" "Previous group / -10 rows")
     (:page-down "C-d" "Half-page down")
     (:page-up "C-u" "Half-page up")
     (:quick-jump ";" "Quick-jump in active region")
     (:quick-jump-all "F" "Quick-jump across full screen")
     (:prev-day "h" "Previous day")
     (:next-day "l" "Next day")
     (:today "T" "Jump to today")
     (:prev-month "[" "Previous year / month / week")
     (:next-month "]" "Next year / month / week")
     (:toggle-cal-mode "W" "Cycle Year / Month / Week calendar")
     (:add "a" "New item in place")
     (:capture "c" "Quick capture prompt")
     (:edit "e" "Edit title / rename container")
     (:activate-or-open "RET" "Open details / activate control")
     (:toggle "x" "Complete / check in habit")
     (:migrate "m" "Smart migrate / pull back")
     (:migrate-overdue "M" "Move all overdue to today")
     (:reschedule "S" "Reschedule date")
     (:cycle-status "s" "Cycle status")
     (:cycle-priority "!" "Cycle priority")
     (:drop "z" "Drop entry")
     (:delete "d" "Soft-delete entry")
     (:restore "R" "Restore dropped / deleted entry")
     (:undo "u" "Undo last action")
     (:focus-search :search "Search tasks, tags or projects")
     (:switch-scope "f" "Filter area or switch project")
     (:cycle-grouping "g" "Cycle list grouping")
     (:toggle-completed "H" "Show or hide completed")
     (:add-area-or-stage "A" "New area / project stage")
     (:add-project "P" "New project")
     (:item-actions :actions "Open inline item actions")
     (:command-palette :palette "Open command palette")
     (:switch-theme "V" "Switch visual theme")
     (:switch-language "L" "Switch UI language")
     (:close :close "Close agenda"))))

(provide 'etaf-agenda-keys)
;;; etaf-agenda-keys.el ends here
