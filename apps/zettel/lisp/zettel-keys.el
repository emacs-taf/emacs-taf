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

(declare-function zettel-prev-col "zettel-app" ())
(declare-function zettel-next-col "zettel-app" ())
(declare-function zettel-next-row "zettel-app" ())
(declare-function zettel-prev-row "zettel-app" ())
(declare-function zettel-activate "zettel-app" ())
(declare-function zettel-back "zettel-app" ())
(declare-function zettel-new "zettel-app" ())
(declare-function zettel-capture "zettel-app" (text &optional source))
(declare-function zettel-edit "zettel-app" ())
(declare-function zettel-copy-wiki-link "zettel-app" ())
(declare-function zettel-edit-source "zettel-app" ())
(declare-function zettel-filter "zettel-app" ())
(declare-function zettel-sync "zettel-app" (&optional directory))
(declare-function zettel-actions "zettel-app" ())
(declare-function zettel-filter-all "zettel-app" ())
(declare-function zettel-filter-pinned "zettel-app" ())
(declare-function zettel-filter-untagged "zettel-app" ())
(declare-function zettel-filter-trash "zettel-app" ())
(declare-function zettel-toggle-sidebar "zettel-app" ())
(declare-function zettel-cycle-placement "zettel-app" ())
(declare-function zettel-toggle-pin "zettel-app" ())
(declare-function zettel-insert-link "zettel-app" ())
(declare-function zettel-archive "zettel-app" ())
(declare-function zettel-restore "zettel-app" ())
(declare-function zettel-undo "zettel-app" ())
(declare-function zettel-cycle-theme "zettel-app" ())
(declare-function zettel-search "zettel-app" ())
(declare-function zettel-quit "zettel-app" ())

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

(defconst zettel-help-notes
  (list
   "Card Wall & Panes: pure 3-column flat grid (`PINNED' above `OTHERS') alongside a collapsible left `#tag' sidebar (`\\' toggles sidebar, `Tab' / `S-Tab' switches between Sidebar and Card Wall, `1..4' switches scopes, `t' opens tag filter, `/' searches)."
   "5-Way Note Sheet (`zettel-sheet-placement', cycled live with `P'): opens docked to `right' (default), `bottom', `top', `left' or `center' with gentle customizable backdrop dimming (`zettel-backdrop-brightness' / `etaf-ui-modal-backdrop-brightness')."
   "Natural Actions & Native Keymaps: `n' writes on borderless paper (`C-c C-c' saves), `e' edits inline, `w' copies `[[Note Title]]', `.' opens the mnemonic action menu, `M-f' shows spatial jump labels, and `zettel-wall-map' / `zettel-sheet-map' work natively with `C-h k' and `keymap-set'.")
  "Usage notes displayed in ETAF's native `?' help modal.")

(zettel-rebuild-keymaps)

(provide 'zettel-keys)
;;; zettel-keys.el ends here
