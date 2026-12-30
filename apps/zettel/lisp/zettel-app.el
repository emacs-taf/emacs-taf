;;; zettel-app.el --- Application shell, interactive commands, and posframe panel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the Emacs buffer lifecycle (`etaf-app-open' with `:mode-line t'),
;; cross-buffer quick capture (`zettel-capture' and floating panel sessions),
;; and all public interactive commands bound in `zettel-wall-map' and
;; `zettel-sheet-map'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-store)
(require 'zettel-layout)
(require 'zettel-model)
(require 'zettel-model-ops)
(require 'zettel-views-cards)
(require 'zettel-views-peek)
(require 'zettel-views)
(require 'zettel-actions)
(require 'zettel-callbacks)

(defvar zettel--before-view-hook nil)

(defun zettel-view (model)
  "Return mountable ETAF root View for `zettel' session MODEL."
  (run-hooks 'zettel--before-view-hook)
  (zettel-views-root model (zettel--build-actions model)))

;;; ---------------------------------------------------------------------------
;;; Public Interactive Commands
;;; ---------------------------------------------------------------------------

(defun zettel-panel-create ()
  "Create a floating `etaf-posframe' quick-capture session for `zettel'."
  (let ((src (or zettel--pending-source-context
                 (zettel--detect-buffer-source))))
    (setq zettel--pending-source-context nil)
    (zettel-create :panel t :source-context src :width 60 :height 15)))

;;;###autoload
(defun zettel (&optional directory)
  "Open the `zettel' workspace at DIRECTORY (alias of `zettel-open')."
  (interactive)
  (zettel-open directory))

;;;###autoload
(defun zettel-open (&optional directory mount-options)
  "Mount or switch to the `zettel' workspace over DIRECTORY and return buffer."
  (interactive)
  (let* ((target-root (file-name-as-directory
                       (expand-file-name (or directory zettel-default-directory))))
         (existing (etaf-app-buffer zettel-buffer-name))
         (reuse-model
          (and existing (null mount-options)
               (with-current-buffer existing
                 (let ((st (etaf-app-state)))
                   (and (listp st)
                        (equal (plist-get (plist-get st :store) :root) target-root)
                        st))))))
    (if reuse-model
        (progn
          (zettel-model-refresh reuse-model)
          (zettel--prepare-buffer existing)
          (pop-to-buffer-same-window existing)
          existing)
      (let* ((model (zettel-create :directory target-root))
             (view (zettel-view model)))
        (when (consp mount-options)
          (when-let* ((vw (plist-get mount-options :viewport-width)))
            (etaf-set-value (plist-get model :width-px) vw)
            (etaf-set-value (plist-get model :width)
                            (max 40 (if (>= vw 320) (/ vw 8) vw))))
          (when-let* ((vh (plist-get mount-options :viewport-height)))
            (etaf-set-value (plist-get model :height)
                            (max 12 (if (> vh 120) (/ vh 16) vh)))))
        (let ((buffer
               (etaf-app-open
                zettel-buffer-name
                view
                :state model
                :mode-line t
                :cursor nil
                :mount-options mount-options
                :on-fit (lambda (win)
                          (when (and win (not (consp mount-options)))
                            (zettel--sync-window model win)))
                :on-close (lambda () (zettel-destroy model)))))
          (zettel--prepare-buffer buffer)
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (when (not (consp mount-options))
                (when-let* ((win (or (get-buffer-window buffer t)
                                     (selected-window))))
                  (zettel--sync-window model win)))
              (zettel--sync-wall-focus model)))
          buffer)))))

;;;###autoload
(defun zettel-close ()
  "Close the `*Zettel*' workspace buffer."
  (interactive)
  (if (etaf-app-buffer zettel-buffer-name)
      (etaf-app-close zettel-buffer-name)
    (if-let* ((buf (get-buffer zettel-buffer-name)))
        (kill-buffer buf)
      (user-error "Zettel is not open"))))

;;;###autoload
(defun zettel-sync (&optional directory)
  "Incrementally sync disk `.md' cards at DIRECTORY into the SQLite index."
  (interactive)
  (let ((live (zettel--find-live-model)))
    (if (and live (or (null directory)
                      (equal (file-name-as-directory
                              (expand-file-name directory))
                             (plist-get (plist-get live :store) :root))))
        (progn
          (zettel--end-input)
          (let ((cnt (length (zettel-model-refresh live))))
            (etaf-set-value (plist-get live :status-msg)
                            "Synced Markdown files from disk")
            cnt))
      (let ((store (zettel-store-open directory :no-seed)))
        (unwind-protect
            (length (zettel-store-sync store))
          (zettel-store-close store))))))

;;;###autoload
(defun zettel-capture (text &optional source)
  "Quickly capture Markdown card TEXT (with optional SOURCE `file:line').
Works from any Emacs buffer as well as inside `*Zettel*'."
  (interactive
   (list (read-string "Quick note (#tags and [[links]] supported): ")
         (zettel--detect-buffer-source)))
  (let ((trimmed (string-trim (or text ""))))
    (unless (string-empty-p trimmed)
      (let* ((live (zettel--find-live-model))
             (active-grp (and live
                              (equal (buffer-name) zettel-buffer-name)
                              (zettel-group-scope-path
                               (etaf-value (plist-get live :filter)))))
             (id (if live
                     (zettel-model-add live trimmed
                                       :source source :group active-grp)
                   (let ((m (zettel-create :seed nil)))
                     (unwind-protect
                         (zettel-model-add m trimmed :source source)
                       (zettel-destroy m))))))
        (when (called-interactively-p 'interactive)
          (message "Saved note: %s" id))
        id))))

;;;###autoload
(defun zettel-doctor (&optional directory)
  "Return capability facts about `zettel' workspace DIRECTORY as a plist."
  (interactive)
  (let* ((root (file-name-as-directory
                (expand-file-name (or directory zettel-default-directory))))
         (db-file (expand-file-name ".zettel/index.sqlite3" root))
         (db-ok (etaf-db-available-p)))
    (list :required
          (list (list "sqlite" db-ok
                      (if db-ok
                          "Built-in Emacs SQLite support active."
                        "Rebuild Emacs 29+ with --with-sqlite3.")))
          :optional nil
          :directory root
          :exists (file-directory-p root)
          :writable (file-writable-p
                     (if (file-exists-p root)
                         root
                       (file-name-directory (directory-file-name root))))
          :sqlite db-ok
          :db-file db-file
          :cards (length (or (zettel--disk-card-files root) nil)))))

(defun zettel-view-wall ()
  "Close any open Note Sheet or modal and return to the Card Wall."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-batch
     (etaf-set-value (plist-get m :editing-id) nil)
     (etaf-set-value (plist-get m :overlay) nil)
     (etaf-set-value (plist-get m :detail-ctx) nil)
     (etaf-set-value (plist-get m :view) 'wall))
    (zettel--sync-wall-focus m)))

(defun zettel-prev-col ()
  "Move cursor one card left (or previous card inside Center Peek)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (zettel-model-step-adjacent m -1)
      (zettel--move-wall m -1 0))))

(defun zettel-next-col ()
  "Move cursor one card right (or next card inside Center Peek)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (zettel-model-step-adjacent m 1)
      (zettel--move-wall m 1 0))))

(defun zettel-next-row ()
  "Move cursor one card row down on the Card Wall (or step down in Sheet)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (when-let* ((rt (zettel--runtime))
                    ((etaf-runtime-mounted-p rt)))
          (etaf-direction 'down rt))
      (zettel--move-wall m 0 1))))

(defun zettel-prev-row ()
  "Move cursor one card row up on the Card Wall (or step up in Sheet)."
  (interactive)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :view)) 'detail)
        (when-let* ((rt (zettel--runtime))
                    ((etaf-runtime-mounted-p rt)))
          (etaf-direction 'up rt))
      (zettel--move-wall m 0 -1))))

(defun zettel-activate ()
  "Open selected card in Note Sheet (or restore when viewing Trash)."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (eq (etaf-value (plist-get m :filter)) 'trash)
        (zettel-model-restore m)
      (zettel-model-open-card m)
      (zettel--focus-ref-async 'zettel-btn-edit))))

(defun zettel-back ()
  "Step back along the link trail in Note Sheet, or return to the Wall."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (res (zettel-model-step-back m)))
    (if res
        (zettel--focus-ref-async 'zettel-btn-edit)
      (zettel--sync-wall-focus m))))

(defun zettel-new ()
  "Open the borderless paper `New Note' sheet."
  (interactive)
  (let* ((m (zettel--current))
         (actions (zettel--build-actions m)))
    (funcall (plist-get actions :on-open-new))))

(defun zettel-edit ()
  "Open selected card in Note Sheet and begin borderless Markdown editing."
  (interactive)
  (let* ((m (zettel--current))
         (cid (zettel-model-focused-id m))
         (actions (zettel--build-actions m)))
    (when cid
      (funcall (plist-get actions :on-begin-edit) cid))))

(defun zettel-edit-source ()
  "Open the selected card's underlying `.md' file in a native Emacs buffer."
  (interactive)
  (zettel--open-native-buffer (zettel--current)))

(defun zettel-toggle-sidebar ()
  "Show or hide the collapsible left label and `#tag' sidebar."
  (interactive)
  (let* ((m (zettel--current))
         (actions (zettel--build-actions m)))
    (funcall (plist-get actions :on-toggle-sidebar))))

(defun zettel-cycle-placement ()
  "Cycle sheet placement across `right', `bottom', `top', `left' and `center'."
  (interactive)
  (zettel--end-input)
  (zettel--cycle-placement (zettel--current)))

(defun zettel-cycle-group-by ()
  "Cycle Card Wall grouping across `none', `group' (Folder) and `tag' (`#tag')."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (next (zettel-model-cycle-group-by m)))
    (zettel--sync-wall-focus m)
    next))

(defun zettel-create-group (&optional group)
  "Create folder GROUP directory on disk and filter the Card Wall to it."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (and (stringp group) (not (string-empty-p (string-trim group))))
        (let ((norm (zettel-model-create-group m group t)))
          (zettel--sync-wall-focus m)
          norm)
      (zettel--prompt-create-group m))))

(defun zettel-move-group (&optional target-group)
  "Move focused or marked notes into folder TARGET-GROUP."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (called-interactively-p 'interactive)
        (zettel--prompt-move-group m)
      (zettel-model-move-group m nil target-group))))

(defun zettel-rename-group (&optional old-group new-group)
  "Rename or merge folder OLD-GROUP (and subgroups) to NEW-GROUP."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (and (stringp old-group) (stringp new-group))
        (zettel-model-rename-group m old-group new-group)
      (zettel--prompt-rename-group m old-group))))

(defun zettel-delete-group (&optional group mode)
  "Delete folder GROUP (`ungroup' keeps notes at root; `trash' archives them)."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (and (stringp group) (not (called-interactively-p 'interactive)))
        (zettel-model-delete-group m group mode)
      (zettel--prompt-delete-group m group))))

(defun zettel-toggle-group-hidden (&optional group)
  "Toggle whether folder GROUP is hidden from the `All Notes' Card Wall."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (and (stringp group) (not (called-interactively-p 'interactive)))
        (zettel-model-toggle-group-hidden m group)
      (zettel--prompt-toggle-group-hidden m group))))

(defun zettel-tag-card ()
  "Interactively edit `#tags' on the focused note or batch-tag marked notes."
  (interactive)
  (zettel--end-input)
  (zettel--prompt-tag-card (zettel--current)))

(defun zettel-rename-tag (&optional old-tag new-tag)
  "Rename OLD-TAG (and subtags) to NEW-TAG across all notes."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (and (stringp old-tag) (stringp new-tag))
        (zettel-model-rename-tag m old-tag new-tag)
      (zettel--prompt-rename-tag m old-tag))))

(defun zettel-delete-tag (&optional tag)
  "Remove `#tag' TAG globally from all notes without deleting the notes."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (and (stringp tag) (not (called-interactively-p 'interactive)))
        (zettel-model-delete-tag m tag)
      (zettel--prompt-delete-tag m tag))))

(defun zettel-cycle-sort ()
  "Cycle Card Wall sort across `updated', `created', `title', and `links'."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (next (zettel-model-cycle-sort m)))
    (zettel--sync-wall-focus m)
    next))

(defun zettel-toggle-mark ()
  "Toggle multi-select mark on the focused card (`SPC')."
  (interactive)
  (zettel--end-input)
  (zettel-model-toggle-mark (zettel--current)))

(defun zettel-mark-all ()
  "Select all currently visible cards on the Card Wall (`*')."
  (interactive)
  (zettel--end-input)
  (zettel-model-mark-all-visible (zettel--current)))

(defun zettel-unmark-all ()
  "Clear all multi-select card marks (`U')."
  (interactive)
  (zettel--end-input)
  (zettel-model-clear-marks (zettel--current)))

(defun zettel-duplicate ()
  "Duplicate the focused card in its current folder group (`D')."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (id (zettel-model-duplicate m)))
    (zettel--sync-wall-focus m)
    id))

(defun zettel-merge-cards ()
  "Merge marked notes (or focused note + chosen note) into one card (`M')."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (id (zettel--prompt-merge-cards m)))
    (zettel--sync-wall-focus m)
    id))

(defun zettel-toggle-checkbox ()
  "Toggle `- [ ]' / `- [x]' task checkbox on the focused note (`x')."
  (interactive)
  (zettel--end-input)
  (zettel--prompt-toggle-checkbox (zettel--current)))

(defun zettel-random ()
  "Open a random active note in the Note Sheet for serendipitous review (`z')."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (id (zettel-model-random-card m)))
    (when id
      (zettel--focus-ref-async 'zettel-btn-edit))
    id))

(defun zettel-compile-notes ()
  "Compile marked or visible notes into a `*Zettel Manuscript*' buffer (`W')."
  (interactive)
  (zettel--end-input)
  (zettel--open-compiled-buffer (zettel--current)))

(defun zettel-empty-trash ()
  "Empty all archived notes from Trash (`E')."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (called-interactively-p 'interactive)
        (zettel--prompt-empty-trash m)
      (zettel-model-empty-trash m))))

(defun zettel-filter ()
  "Toggle the Filter Notes modal dialog."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-set-value (plist-get m :overlay)
                    (if (eq (etaf-value (plist-get m :overlay)) 'tags)
                        nil 'tags))))

(defun zettel-toggle-pin ()
  "Pin or unpin the focused or marked cards."
  (interactive)
  (zettel-model-batch-pin (zettel--current)))

(defun zettel-insert-link ()
  "Prompt for a target card and append a `[[wiki-link]]' to the selected card."
  (interactive)
  (zettel--insert-link-for (zettel--current)))

(defun zettel-archive ()
  "Delete focused sidebar group/tag, or archive/delete focused/marked notes."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current))
        (sb (zettel--focused-sidebar-entity)))
    (pcase (car-safe sb)
      ('group (zettel--prompt-delete-group m (cdr sb)))
      ('tag   (zettel--prompt-delete-tag m (cdr sb)))
      (_      (zettel-model-batch-archive m)
              (zettel--sync-wall-focus m)))))

(defun zettel-restore ()
  "Restore focused or marked cards from Trash."
  (interactive)
  (zettel-model-batch-restore (zettel--current)))

(defun zettel-undo ()
  "Undo the last card mutation."
  (interactive)
  (zettel-model-undo (zettel--current)))

(defun zettel-copy-wiki-link ()
  "Copy `[[Note Title]]' wiki-link for the focused card to `kill-ring'."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (cid (zettel-model-focused-id m))
         (card (and cid (zettel-model-find m cid))))
    (unless card
      (user-error "No note selected"))
    (let* ((title (string-trim (or (plist-get card :title) "")))
           (target (if (string-empty-p title) cid title))
           (link (format "[[%s]]" target)))
      (kill-new link)
      (etaf-set-value (plist-get m :status-msg) (format "Copied %s" link))
      link)))

(defun zettel--card-action-items (card)
  "Build single-card `etaf-action-menu' entries for CARD."
  (if (plist-get card :archived)
      (list (list "R" "Restore from Trash" #'zettel-restore)
            (list "E" "Empty entire Trash" #'zettel-empty-trash :danger t)
            (list "d" "Delete permanently" #'zettel-archive :danger t))
    (delq
     nil
     (list (list "e" "Edit inline" #'zettel-edit)
           (list "m" "Move to group…" #'zettel-move-group)
           (list "#" "Edit #tags…" #'zettel-tag-card)
           (when (plist-get card :todo)
             (list "x" "Toggle checkbox" #'zettel-toggle-checkbox))
           (list "p" (if (plist-get card :pinned) "Unpin note" "Pin note")
                 #'zettel-toggle-pin)
           (list "D" "Duplicate note" #'zettel-duplicate)
           (list "w" "Copy [[wiki-link]]" #'zettel-copy-wiki-link)
           (list "L" "Link to another note" #'zettel-insert-link)
           (list "o" "Open .md in Emacs" #'zettel-edit-source)
           (list "d" "Move to Trash" #'zettel-archive :danger t)))))

(defun zettel-actions ()
  "Open context-aware single-key action menu for sidebar group/tag, marks, or card."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (rt (zettel--runtime))
         (sb (zettel--focused-sidebar-entity))
         (marked (seq-filter (lambda (id) (zettel-model-find m id))
                             (etaf-value (plist-get m :marked-ids))))
         (cid (zettel-model-focused-id m))
         (card (and cid (zettel-model-find m cid))))
    (unless (and rt (etaf-runtime-mounted-p rt))
      (user-error "Zettel workspace is not mounted"))
    (cond
     ((eq (car-safe sb) 'group)
      (let* ((grp (cdr sb))
             (hid-p (zettel-group-hidden-p
                     grp (etaf-value (plist-get m :hidden-groups)))))
        (etaf-action-menu
         (format "Group: %s/" grp)
         (list (list "n" "New note in group"
                     (lambda ()
                       (interactive)
                       (funcall (plist-get (zettel--build-actions m)
                                           :on-open-new-in)
                                grp nil)))
               (list "h" (if hid-p "Show in All Notes" "Hide from All Notes")
                     (lambda ()
                       (interactive)
                       (zettel-model-toggle-group-hidden m grp)
                       (zettel--sync-wall-focus m)))
               (list "r" "Rename / move group…"
                     (lambda () (interactive) (zettel--prompt-rename-group m grp)))
               (list "d" "Delete / ungroup…"
                     (lambda () (interactive) (zettel--prompt-delete-group m grp))
                     :danger t))
         rt)))
     ((eq (car-safe sb) 'tag)
      (let ((tg (cdr sb)))
        (etaf-action-menu
         (format "Tag: %s" tg)
         (list (list "n" "New note with #tag"
                     (lambda ()
                       (interactive)
                       (funcall (plist-get (zettel--build-actions m)
                                           :on-open-new-in)
                                nil tg)))
               (list "r" "Rename #tag across notes…"
                     (lambda () (interactive) (zettel--prompt-rename-tag m tg)))
               (list "d" "Remove #tag from notes…"
                     (lambda () (interactive) (zettel--prompt-delete-tag m tg))
                     :danger t))
         rt)))
     (marked
      (etaf-action-menu
       (format "Batch (%d selected)" (length marked))
       (delq
        nil
        (list (list "m" "Move to group…" #'zettel-move-group)
              (list "#" "Batch edit #tags…" #'zettel-tag-card)
              (list "p" "Toggle pin" #'zettel-toggle-pin)
              (when (>= (length marked) 2)
                (list "M" "Merge into one note" #'zettel-merge-cards))
              (list "W" "Compile to Markdown" #'zettel-compile-notes)
              (list "U" "Clear selection" #'zettel-unmark-all)
              (list "d" "Move to Trash" #'zettel-archive :danger t)))
       rt))
     (card
      (etaf-action-menu
       (format "Note: %s"
               (zettel-views-clip (plist-get card :display-title) 28))
       (zettel--card-action-items card)
       rt))
     (t (user-error "No note selected")))))

(defun zettel--set-scope (scope label)
  "Switch active `*Zettel*' filter to SCOPE and announce LABEL."
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-batch
     (etaf-set-value (plist-get m :filter) scope)
     (etaf-set-value (plist-get m :editing-id) nil)
     (etaf-set-value (plist-get m :detail-ctx) nil)
     (etaf-set-value (plist-get m :view) 'wall)
     (etaf-set-value (plist-get m :overlay) nil)
     (zettel-model-ensure-selection m)
     (etaf-set-value (plist-get m :status-msg) (format "Filter: %s" label)))
    (zettel--sync-wall-focus m)))

(defun zettel-filter-all ()
  "Show All Notes on the Card Wall (`1')."
  (interactive)
  (zettel--set-scope 'all "All Notes"))

(defun zettel-filter-pinned ()
  "Show Pinned notes on the Card Wall (`2')."
  (interactive)
  (zettel--set-scope 'pinned "Pinned"))

(defun zettel-filter-untagged ()
  "Show Untagged notes on the Card Wall (`3')."
  (interactive)
  (zettel--set-scope 'untagged "Untagged"))

(defun zettel-filter-ungrouped ()
  "Show root Ungrouped notes on the Card Wall."
  (interactive)
  (zettel--set-scope 'ungrouped "Ungrouped"))

(defun zettel-filter-trash ()
  "Show archived notes in Trash (`4')."
  (interactive)
  (zettel--set-scope 'trash "Trash"))

(defun zettel-filter-orphans ()
  "Show unlinked Orphan notes on the Card Wall (`5')."
  (interactive)
  (zettel--set-scope 'orphans "Orphans"))

(defun zettel-cycle-theme ()
  "Cycle workspace theme across `auto', `dark', and `light' (`T')."
  (interactive)
  (zettel--end-input)
  (zettel--cycle-theme (zettel--current)))

(defun zettel-search ()
  "Return to the Card Wall and focus the instant search input (`/' )."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-batch
     (etaf-set-value (plist-get m :overlay) nil)
     (etaf-set-value (plist-get m :detail-ctx) nil)
     (etaf-set-value (plist-get m :view) 'wall))
    (zettel--focus-field 'zettel-search)))

(defun zettel-quit ()
  "Dismiss the active Zettel layer or close the workspace (`q')."
  (interactive)
  (let ((m (zettel--current)))
    (unless (zettel--dismiss-layer m)
      (if (plist-get m :panel-p)
          (when (fboundp 'etaf-posframe-app-quit)
            (funcall 'etaf-posframe-app-quit 'zettel))
        (zettel-close)))))

(provide 'zettel-app)
;;; zettel-app.el ends here
