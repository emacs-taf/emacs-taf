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
(require 'zettel-views-cards)
(require 'zettel-views-peek)
(require 'zettel-views)
(require 'zettel-actions)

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
  "Move focused note into folder TARGET-GROUP (prompts interactively)."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (if (called-interactively-p 'interactive)
        (zettel--prompt-move-group m)
      (zettel-model-move-group m nil target-group))))

(defun zettel-filter ()
  "Toggle the Filter Notes modal dialog."
  (interactive)
  (zettel--end-input)
  (let ((m (zettel--current)))
    (etaf-set-value (plist-get m :overlay)
                    (if (eq (etaf-value (plist-get m :overlay)) 'tags)
                        nil 'tags))))

(defun zettel-toggle-pin ()
  "Pin or unpin the selected card."
  (interactive)
  (zettel-model-toggle-pin (zettel--current)))

(defun zettel-insert-link ()
  "Prompt for a target card and append a `[[wiki-link]]' to the selected card."
  (interactive)
  (zettel--insert-link-for (zettel--current)))

(defun zettel-archive ()
  "Move selected card to Trash, or delete permanently inside Trash."
  (interactive)
  (let ((m (zettel--current)))
    (zettel-model-archive m)
    (zettel--sync-wall-focus m)))

(defun zettel-restore ()
  "Restore selected card from Trash."
  (interactive)
  (zettel-model-restore (zettel--current)))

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

(defun zettel-actions ()
  "Open mnemonic single-key action menu (`etaf-action-menu') for selected note."
  (interactive)
  (zettel--end-input)
  (let* ((m (zettel--current))
         (rt (zettel--runtime))
         (cid (zettel-model-focused-id m))
         (card (and cid (zettel-model-find m cid))))
    (unless (and rt (etaf-runtime-mounted-p rt) card)
      (user-error "No note selected"))
    (let ((archived (plist-get card :archived))
          (pinned (plist-get card :pinned))
          (title (zettel-views-clip (plist-get card :display-title) 28)))
      (etaf-action-menu
       (format "Note: %s" title)
       (if archived
           (list (list "R" "Restore from Trash" #'zettel-restore)
                 (list "d" "Delete permanently" #'zettel-archive :danger t))
         (list (list "e" "Edit inline" #'zettel-edit)
               (list "m" "Move to group…" #'zettel-move-group)
               (list "p" (if pinned "Unpin note" "Pin note") #'zettel-toggle-pin)
               (list "w" "Copy [[wiki-link]]" #'zettel-copy-wiki-link)
               (list "L" "Link to another note" #'zettel-insert-link)
               (list "o" "Open .md in Emacs" #'zettel-edit-source)
               (list "d" "Move to Trash" #'zettel-archive :danger t)))
       rt))))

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
