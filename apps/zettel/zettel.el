;;; zettel.el --- Spatial card-note wall and linked-note workspace -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.1.2
;; Package-Requires: ((emacs "29.1") (etaf "0.3.31") (etaf-ui "0.3.27") (etaf-doc "0.1.9"))
;; Keywords: outlines, convenience, hypermedia, tools
;; URL: https://github.com/emacs-taf/emacs-taf

;;; Commentary:

;; `zettel' is a local-first spatial card-note workspace for Emacs built on
;; ETAF, modeled on Google Keep and Heptabase.  Plain-text Markdown files
;; (`<id>.md' or `<group>/<id>.md' with flat YAML frontmatter, `#multi/level'
;; tags, and `[[wiki-links]]') remain the single source of truth on disk, while
;; `.zettel/index.sqlite3' (`etaf-db') provides a rebuildable O(Δ) metadata and
;; backlink index.
;;
;; The interface centers on three frictionless gestures:
;;   1. Card Wall + Left `GROUPS' & `TAGS' Rail: a collapsible left folder-group
;;      and `#tag' sidebar (`All Notes', `Pinned', `Ungrouped', `Untagged',
;;      `Trash') alongside a 3-column paper card grid that can stay flat
;;      (`PINNED' / `OTHERS') or group live into collapsible folder / `#tag'
;;      sections (`G'), with `m' to move cards across folder groups.
;;   2. Borderless Paper `+ New n' Sheet (`n' / `a' or floating `etaf-posframe'
;;      panel): opens a seamless borderless paper sheet inheriting any active
;;      folder group or `#tag' filter, with `#tag' and `[[note]]' completion.
;;   3. Configurable 5-Way Note Sheet (single click or `RET', placement cycled
;;      with `P'): docks to `right' (default), `left', `top', `bottom' or
;;      `center' over a gently dimmed Wall, featuring clickable `[[wiki-links]]',
;;      borderless inline editing (`e' or click prose), `o' to open the `.md'
;;      file in a native Emacs buffer, and Heptabase `LINKED NOTES' backlinks.
;;
;; Public API
;;
;; Load this package with (require 'zettel) after adding this repository root
;; and ETAF provider roots to `load-path'.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from
;; consumers.  This Commentary is the authoritative export list;
;; implementations and precise docstrings remain beside their definitions.
;;
;; Variable: zettel-default-directory
;; Default directory path holding plain-text Markdown card files.
;;
;; Variable: zettel-seed-demo-on-empty
;; When non-nil, seed starter cards when opening an empty directory.
;;
;; Variable: zettel-buffer-name
;; Buffer name of the mounted `*Zettel*' workspace.
;;
;; Variable: zettel-sheet-placement
;; Placement of the note reader/editor/composer sheet (`right', `left', `top',
;; `bottom' or `center'; default `right').
;;
;; Variable: zettel-backdrop-brightness
;; Optional backdrop brightness (0.0 to 1.0) behind `zettel' sheets; nil
;; inherits `etaf-ui-modal-backdrop-brightness' (0.86 gentle dim).
;;
;; Variable: zettel-wall-group-by
;; Default spatial section grouping on the Card Wall (`none', `group', `tag').
;;
;; Variable: zettel-keys
;; Customizable `(KEY COMMAND LABEL)' keybinding table compiled into `zettel-wall-map'.
;;
;; Variable: zettel-wall-map
;; Static native Emacs keymap active on the `zettel' Card Wall workspace.
;;
;; Variable: zettel-sheet-map
;; Static native Emacs keymap active inside the open 5-way Note Sheet.
;;
;; Error: zettel-error
;; Domain and storage error condition signaled by `zettel'.
;;
;; Function: zettel (&optional directory)
;;;###autoload (autoload 'zettel "zettel" nil t)
;; Open the `zettel' workspace at DIRECTORY (alias of `zettel-open').
;;
;; Function: zettel-open (&optional directory mount-options)
;;;###autoload (autoload 'zettel-open "zettel" nil t)
;; Mount or switch to the `zettel' workspace over DIRECTORY and return buffer.
;;
;; Function: zettel-close ()
;;;###autoload (autoload 'zettel-close "zettel" nil t)
;; Close the `*Zettel*' workspace buffer.
;;
;; Function: zettel-capture (text &optional source)
;;;###autoload (autoload 'zettel-capture "zettel" nil t)
;; Capture Markdown card TEXT globally from any buffer with optional SOURCE.
;;
;; Function: zettel-sync (&optional directory)
;;;###autoload (autoload 'zettel-sync "zettel" nil t)
;; Incrementally sync disk `.md' cards at DIRECTORY into the SQLite index.
;;
;; Function: zettel-doctor (&optional directory)
;;;###autoload (autoload 'zettel-doctor "zettel" nil t)
;; Return capability facts about `zettel' workspace DIRECTORY as a plist.
;;
;; Function: zettel-create (&rest options)
;; Create a headless `zettel' session from OPTIONS (`:directory', `:seed',
;; `:panel', `:source-context', `:group', `:group-by', `:width', `:height',
;; `:sidebar-open', `:placement').
;;
;; Function: zettel-group-scope (group)
;; Return a filter scope value targeting normalized folder GROUP (or `ungrouped').
;;
;; Function: zettel-panel-create ()
;; Create a floating quick-capture panel session carrying detected buffer source.
;;
;; Function: zettel-view (model)
;; Return mountable ETAF root View for session MODEL.
;;
;; Function: zettel-state (model)
;; Return a detached read-only snapshot plist of session MODEL.
;;
;; Function: zettel-destroy (model)
;; Release SQLite store resources held by headless session MODEL.
;;
;; Function: zettel-model-begin-new (model &optional source group tag)
;; Open MODEL's borderless paper `New Note' sheet with optional GROUP/TAG context.
;;
;; Function: zettel-model-cancel-new (model)
;; Close MODEL's `New Note' sheet and return to previous view.
;;
;; Function: zettel-model-add (model text &rest props)
;; Create a new Markdown card from TEXT and PROPS in MODEL and return its ID.
;;
;; Function: zettel-model-update-body (model id new-text)
;; Update card ID's Markdown body (and optional leading `# Title') in MODEL.
;;
;; Function: zettel-model-toggle-pin (model &optional id)
;; Pin or unpin card ID (default selected card) in MODEL.
;;
;; Function: zettel-model-open-card (model &optional card-id)
;; Open CARD-ID in MODEL's configurable 5-way Note Sheet.
;;
;; Function: zettel-model-follow-link (model target-str)
;; Follow `[[TARGET-STR]]' in Note Sheet (creating the card if missing).
;;
;; Function: zettel-model-step-back (model &optional target-id)
;; Step back along MODEL's link breadcrumb trail, or close Note Sheet.
;;
;; Function: zettel-model-link-two (model from-id to-id)
;; Append a `[[wiki-link]]' reference from FROM-ID to TO-ID in MODEL.
;;
;; Function: zettel-model-archive (model &optional id)
;; Move card ID to Trash (or delete permanently when already archived).
;;
;; Function: zettel-model-restore (model &optional id)
;; Restore archived card ID from Trash in MODEL.
;;
;; Function: zettel-model-undo (model)
;; Undo the most recent card mutation in MODEL.
;;
;; Function: zettel-model-create-group (model group &optional focus-p)
;; Create folder GROUP directory in MODEL and optionally focus its filter scope.
;;
;; Function: zettel-model-move-group (model &optional id target-group)
;; Move card ID (default focused card) into folder TARGET-GROUP (`nil' = root).
;;
;; Function: zettel-model-cycle-group-by (model)
;; Cycle MODEL Card Wall grouping across `none', `group' and `tag'.
;;
;; Function: zettel-model-toggle-section (model section-key)
;; Collapse or expand Card Wall SECTION-KEY in MODEL.
;;
;; Function: zettel-view-wall ()
;; Interactive command closing any open modal/composer and returning to the Wall.
;;
;; Function: zettel-prev-col ()
;; Interactive command moving one card left (or previous card in Center Peek).
;;
;; Function: zettel-next-col ()
;; Interactive command moving one card right (or next card in Center Peek).
;;
;; Function: zettel-next-row ()
;; Interactive command moving one card row down.
;;
;; Function: zettel-prev-row ()
;; Interactive command moving one card row up.
;;
;; Function: zettel-activate ()
;; Interactive command opening selected card in Note Sheet.
;;
;; Function: zettel-back ()
;; Interactive command stepping back along the link trail or closing Note Sheet.
;;
;; Function: zettel-new ()
;; Interactive command opening the borderless paper `New Note' sheet.
;;
;; Function: zettel-edit ()
;; Interactive command editing the selected card inline on borderless paper.
;;
;; Function: zettel-edit-source ()
;; Interactive command opening the selected card's native `.md' buffer.
;;
;; Function: zettel-toggle-sidebar ()
;; Interactive command showing or hiding the left label and `#tag' sidebar.
;;
;; Function: zettel-cycle-placement ()
;; Interactive command cycling sheet placement across all 5 edges and center.
;;
;; Function: zettel-cycle-group-by ()
;; Interactive command cycling Card Wall grouping (`none', `group', `tag').
;;
;; Function: zettel-create-group (&optional group)
;; Interactive command creating a folder group directory and focusing it.
;;
;; Function: zettel-move-group (&optional target-group)
;; Interactive command moving focused note into a folder group (or Ungrouped).
;;
;; Function: zettel-filter ()
;; Interactive command toggling the Filter Notes modal dialog.
;;
;; Function: zettel-toggle-pin ()
;; Interactive command pinning or unpinning the selected card.
;;
;; Function: zettel-insert-link ()
;; Interactive command appending a `[[wiki-link]]' to the selected card.
;;
;; Function: zettel-archive ()
;; Interactive command moving selected card to Trash (or deleting in Trash).
;;
;; Function: zettel-restore ()
;; Interactive command restoring selected card from Trash.
;;
;; Function: zettel-undo ()
;; Interactive command undoing the most recent card mutation.
;;
;; Function: zettel-copy-wiki-link ()
;; Interactive command copying `[[Note Title]]' of the focused card to `kill-ring'.
;;
;; Function: zettel-actions ()
;; Interactive command opening the single-key mnemonic action menu for a card.
;;
;; Function: zettel-filter-all ()
;; Interactive command showing All Notes on the Card Wall.
;;
;; Function: zettel-filter-pinned ()
;; Interactive command showing Pinned notes on the Card Wall.
;;
;; Function: zettel-filter-untagged ()
;; Interactive command showing Untagged notes on the Card Wall.
;;
;; Function: zettel-filter-ungrouped ()
;; Interactive command showing root Ungrouped notes on the Card Wall.
;;
;; Function: zettel-filter-trash ()
;; Interactive command showing archived notes in Trash.
;;
;; Function: zettel-cycle-theme ()
;; Interactive command cycling workspace theme (`auto', `dark', `light').
;;
;; Function: zettel-search ()
;; Interactive command focusing the Card Wall search bar.
;;
;; Function: zettel-quit ()
;; Interactive command dismissing the active layer or closing `*Zettel*'.
;;
;; Variable: zettel-theme
;; Unified per-application theme configuration (`everforest' Meadow / Forest
;; by default; accepts `inherit', any `etaf-ui' family, `light'/`dark'/`auto',
;; or `(:family ... :appearance ...)').

;;; Code:

(defgroup zettel nil
  "Spatial card-note wall and linked-note workspace built on ETAF."
  :group 'applications
  :prefix "zettel-")

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "zettel")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "zettel.el" dir))
                                (file-exists-p (expand-file-name "zettel.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-store)
(require 'zettel-layout)
(require 'zettel-projection)
(require 'zettel-model)
(require 'zettel-views-cards)
(require 'zettel-views-peek)
(require 'zettel-views-chrome)
(require 'zettel-views)
(require 'zettel-actions)
(require 'zettel-app)
(require 'zettel-keys)

;;;###autoload
(with-eval-after-load 'etaf
  (etaf-app-register 'zettel
    :title "Zettel"
    :icon "Z"
    :category 'productivity
    :theme 'everforest
    :feature 'zettel
    :open 'zettel-open
    :doctor 'zettel-doctor
    :hosts '(buffer desktop panel)
    :session '(:create zettel-panel-create
               :view zettel-view
               :close zettel-destroy)
    :window '(:width 1152 :height 34 :min-width 480 :min-height 16)
    :panel '(:width 60 :height 15 :fill-height t
             :focusable t :focus-on-open t
             :at frame-top-right :stack nil)))

(provide 'zettel)
;;; zettel.el ends here
