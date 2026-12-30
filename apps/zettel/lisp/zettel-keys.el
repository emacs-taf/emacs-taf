;;; zettel-keys.el --- Static native Emacs keymaps and help notes for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Defines static native Emacs keymaps `zettel-wall-map' and `zettel-sheet-map'
;; via `etaf-define-keymap', binding named interactive commands directly so
;; `C-h k', `M-x', `keymap-set', Evil/Meow, `?' help, and `:' command palette
;; all inspect and invoke the exact same single source of truth.
;;
;; All 26 letters and digits `1..4' belong to application semantics (`t' filter,
;; `r' sync, `w' copy `[[wiki-link]]', `1..4' quick scopes, `.' action menu).

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'zettel-app)

(defvar zettel-wall-map (make-sparse-keymap)
  "Static native Emacs keymap active on the `zettel' Card Wall workspace.
Customize directly with `keymap-set' or `define-key', or through `zettel-keys'.")

(defvar zettel-sheet-map (make-sparse-keymap)
  "Static native Emacs keymap active inside the open 5-way Note Sheet.
Inherits from `zettel-wall-map' so note actions remain consistent.")

(defvar zettel--last-built-keys 'unset
  "Snapshot of `zettel-keys' last compiled into `zettel-wall-map'.")

(defvar zettel-keys)

(defun zettel--standard-keymap-entries ()
  "Return standard slot entries shared across `zettel-wall-map' rebuilds."
  (list (list :refresh #'zettel-sync "Sync Markdown files from disk")
        (list :theme   #'zettel-cycle-theme "Cycle theme (auto / dark / light)")
        (list :search  #'zettel-search "Focus search bar")
        (list :close   #'zettel-quit "Dismiss active layer or close Zettel")))

(defun zettel-rebuild-keymaps ()
  "Populate `zettel-wall-map' and `zettel-sheet-map' from `zettel-keys'."
  (let ((entries (copy-sequence (zettel--standard-keymap-entries))))
    (when (boundp 'zettel-keys)
      (dolist (entry zettel-keys)
        (let ((key (nth 0 entry))
              (cmd (nth 1 entry))
              (lbl (nth 2 entry)))
          (when (and (stringp key) cmd)
            (push (list key cmd lbl) entries)))))
    (etaf-keymap-define-entries
     zettel-wall-map 'zettel-wall-map "Card Wall" nil
     (append (zettel--standard-keymap-entries)
             (and (boundp 'zettel-keys)
                  (cl-loop for entry in zettel-keys
                           when (and (stringp (nth 0 entry)) (nth 1 entry))
                           collect (list (nth 0 entry) (nth 1 entry) (nth 2 entry))))))
    (etaf-keymap-define-entries
     zettel-sheet-map 'zettel-sheet-map "Note Sheet" zettel-wall-map
     (list (list "[" #'zettel-back "Step back along [[link]] trail or close sheet")
           (list "e" #'zettel-edit "Edit note inline on borderless paper")
           (list "m" #'zettel-move-group "Move note to folder group (or Ungrouped)")
           (list "#" #'zettel-tag-card "Edit #tags on current note")
           (list "x" #'zettel-toggle-checkbox "Toggle `- [ ]' task checkbox")
           (list "D" #'zettel-duplicate "Duplicate current note")
           (list "z" #'zettel-random "Jump to a random note")
           (list "w" #'zettel-copy-wiki-link "Copy [[Note Title]] wiki-link")
           (list "o" #'zettel-edit-source "Open underlying .md file in Emacs")
           (list "P" #'zettel-cycle-placement "Cycle sheet placement")
           (list "." #'zettel-actions "Open quick-action menu for note")
           (list "h" #'zettel-prev-col "Previous visible note")
           (list "l" #'zettel-next-col "Next visible note")))
    (setq zettel--last-built-keys
          (and (boundp 'zettel-keys) (copy-tree zettel-keys)))))

(defun zettel-ensure-keymaps ()
  "Rebuild `zettel-wall-map' only when `zettel-keys' changed via `setq'."
  (unless (equal zettel-keys zettel--last-built-keys)
    (zettel-rebuild-keymaps)))

(defcustom zettel-keys
  '(("h"   zettel-prev-col         "Move left one card")
    ("l"   zettel-next-col         "Move right one card")
    ("j"   zettel-next-row         "Move down one card row")
    ("k"   zettel-prev-row         "Move up one card row")
    ("RET" zettel-activate         "Open selected card in sheet (or restore in Trash)")
    ("["   zettel-back             "Step back along [[link]] trail or close sheet")
    ("n"   zettel-new              "Open clean borderless New Note sheet")
    ("a"   zettel-new              "Open clean borderless New Note sheet")
    ("c"   zettel-capture          "Quick one-line capture via minibuffer")
    ("e"   zettel-edit             "Edit card inline on borderless paper")
    ("m"   zettel-move-group       "Move card(s) to folder group (or Ungrouped)")
    ("#"   zettel-tag-card         "Edit #tags on focused or marked card(s)")
    ("x"   zettel-toggle-checkbox  "Toggle `- [ ]' task checkbox on card")
    ("SPC" zettel-toggle-mark      "Mark or unmark card for batch actions")
    ("*"   zettel-mark-all         "Mark all currently visible cards")
    ("U"   zettel-unmark-all       "Clear all multi-select card marks")
    ("D"   zettel-duplicate        "Duplicate focused card")
    ("M"   zettel-merge-cards      "Merge marked cards (or focused + chosen card)")
    ("W"   zettel-compile-notes    "Compile marked/visible cards into Markdown draft")
    ("G"   zettel-cycle-group-by   "Cycle Card Wall grouping (Off / Folder / #tag)")
    ("s"   zettel-cycle-sort       "Cycle sort order (Updated / Created / Title / Links)")
    ("z"   zettel-random           "Open a random note for serendipitous review")
    ("w"   zettel-copy-wiki-link   "Copy [[Note Title]] wiki-link")
    ("o"   zettel-edit-source      "Open underlying .md file in Emacs Markdown buffer")
    ("t"   zettel-filter           "Open Filter Notes modal")
    ("f"   zettel-filter           "Open Filter Notes modal")
    ("r"   zettel-sync             "Sync Markdown files from disk")
    ("."   zettel-actions          "Open quick-action menu for selected card")
    ("1"   zettel-filter-all       "Show All Notes")
    ("2"   zettel-filter-pinned    "Show Pinned notes")
    ("3"   zettel-filter-untagged  "Show Untagged notes")
    ("4"   zettel-filter-trash     "Show Trash")
    ("5"   zettel-filter-orphans   "Show unlinked Orphan notes")
    ("0"   zettel-filter-ungrouped "Show root Ungrouped notes")
    ("E"   zettel-empty-trash      "Empty Trash (with confirmation)")
    ("\\"  zettel-toggle-sidebar   "Show or hide left tag sidebar")
    ("P"   zettel-cycle-placement  "Cycle sheet placement (right/bottom/top/left/center)")
    ("p"   zettel-toggle-pin       "Pin or unpin card to PINNED section")
    ("L"   zettel-insert-link      "Append a [[wiki-link]] to another card")
    ("d"   zettel-archive          "Move card to Trash (or delete permanently)")
    ("R"   zettel-restore          "Restore card from Trash")
    ("u"   zettel-undo             "Undo last change"))
  "Customizable keybinding table compiled into `zettel-wall-map'.
Each entry is a `(KEY COMMAND LABEL)' triple.  You may also bind or unbind keys
directly on `zettel-wall-map' and `zettel-sheet-map' with `keymap-set'.  Set to
nil to clear default single-key bindings (for Evil or Meow)."
  :type '(repeat (list (string :tag "Key")
                       (symbol :tag "Command")
                       (string :tag "Label")))
  :set (lambda (sym val)
         (set-default sym val)
         (zettel-rebuild-keymaps))
  :group 'zettel)

(zettel-rebuild-keymaps)
(add-hook 'zettel--before-view-hook #'zettel-ensure-keymaps)

(provide 'zettel-keys)
;;; zettel-keys.el ends here
