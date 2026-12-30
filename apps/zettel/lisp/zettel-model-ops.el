;;; zettel-model-ops.el --- Group/tag CRUD, batch selection, merge & synthesis -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Full entity lifecycle and multi-card operations on `zettel' headless models:
;;   - Folder group CRUD (`create', `move', `rename', `delete' with `ungroup'
;;     or `trash' mode) backed by atomic batch undo.
;;   - `#tag' lifecycle (`modify-tags' on 1..N cards, global `rename-tag' and
;;     `delete-tag' across inline Markdown and YAML frontmatter).
;;   - Multi-select marks (`SPC' toggle, `*' mark visible, `U' clear) driving
;;     batch move, batch tag, batch pin, batch archive/restore, and merge.
;;   - Checklist toggling, card duplication, empty trash, 4-way sort cycling,
;;     random note serendipity, and Markdown manuscript compilation.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-store)
(require 'zettel-projection)
(require 'zettel-model)

;;; ---------------------------------------------------------------------------
;;; Multi-Select Marks & Target Resolution
;;; ---------------------------------------------------------------------------

(defun zettel-model-toggle-mark (model &optional id)
  "Toggle multi-select mark on card ID (default focused card) in MODEL."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              ((zettel-model-find model cid)))
    (let* ((ref (plist-get model :marked-ids))
           (cur (etaf-value ref))
           (next (if (member cid cur)
                     (remove cid cur)
                   (append cur (list cid)))))
      (etaf-set-value ref next)
      next)))

(defun zettel-model-mark-all-visible (model)
  "Mark all currently visible cards on MODEL's Card Wall."
  (let* ((ids (mapcar (lambda (c) (plist-get c :id))
                      (zettel-model-visible-cards model))))
    (etaf-batch
     (etaf-set-value (plist-get model :marked-ids) ids)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Selected %d notes" (length ids))))
    ids))

(defun zettel-model-clear-marks (model)
  "Clear all multi-select card marks in MODEL."
  (let ((ref (plist-get model :marked-ids)))
    (when (etaf-value ref)
      (etaf-set-value ref nil)
      t)))

(defun zettel-model-target-ids (model &optional id-or-ids)
  "Resolve ID-OR-IDS, active `:marked-ids', or focused card ID into an ID list."
  (cond
   ((and (consp id-or-ids) (stringp (car id-or-ids)))
    (seq-filter (lambda (id) (zettel-model-find model id))
                (delete-dups (copy-sequence id-or-ids))))
   ((stringp id-or-ids)
    (when (zettel-model-find model id-or-ids) (list id-or-ids)))
   (t
    (let ((live-marks (seq-filter (lambda (id) (zettel-model-find model id))
                                  (etaf-value (plist-get model :marked-ids)))))
      (if live-marks
          live-marks
        (when-let* ((fid (zettel-model-focused-id model))
                    ((zettel-model-find model fid)))
          (list fid)))))))

(defun zettel-model--publish-batch
    (model cards undo-steps msg &optional clear-marks-p bump-groups-p next-filter)
  "Publish batch CARDS update, recording atomic UNDO-STEPS and status MSG."
  (when undo-steps
    (zettel-model--push-undo
     model (if (= (length undo-steps) 1)
               (car undo-steps)
             (list :op 'batch :steps undo-steps))))
  (etaf-batch
   (etaf-set-value (plist-get model :cards) cards)
   (when clear-marks-p
     (etaf-set-value (plist-get model :marked-ids) nil))
   (when bump-groups-p
     (zettel-model--bump-groups-rev model))
   (when next-filter
     (etaf-set-value (plist-get model :filter) (car next-filter)))
   (when msg
     (etaf-set-value (plist-get model :status-msg) msg))
   (zettel-model-ensure-selection model)
   (when (eq (etaf-value (plist-get model :view)) 'detail)
     (zettel-model--sync-detail-ctx model))))

;;; ---------------------------------------------------------------------------
;;; Folder Group Full Lifecycle (Create / Move / Rename / Delete)
;;; ---------------------------------------------------------------------------

(defun zettel-model-create-group (model group &optional focus-p)
  "Create folder GROUP directory in MODEL; focus its scope when FOCUS-P."
  (let* ((store (plist-get model :store))
         (known (zettel-store-disk-groups store))
         (prev-filter (etaf-value (plist-get model :filter)))
         (norm (zettel-store-ensure-group store group)))
    (unless (member norm known)
      (zettel-model--push-undo
       model
       (if focus-p
           (list :op 'batch
                 :steps (list (list :op 'prune-group :group norm)
                              (list :op 'set-filter :filter prev-filter)))
         (list :op 'prune-group :group norm))))
    (etaf-batch
     (zettel-model--bump-groups-rev model)
     (when focus-p
       (etaf-set-value (plist-get model :filter) (zettel-group-scope norm))
       (etaf-set-value (plist-get model :view) 'wall)
       (etaf-set-value (plist-get model :overlay) nil)
       (zettel-model-ensure-selection model))
     (etaf-set-value (plist-get model :status-msg)
                     (format "Created group %s/" norm)))
    norm))

(defun zettel-model-move-group (model &optional id-or-ids target-group)
  "Move ID-OR-IDS (or marked/focused cards) into TARGET-GROUP (`nil' = root)."
  (let* ((ids (zettel-model-target-ids model id-or-ids))
         (store (plist-get model :store))
         (norm (zettel-normalize-group target-group))
         (cards (etaf-value (plist-get model :cards)))
         (steps nil)
         (moved-list nil))
    (dolist (cid ids)
      (when-let* ((cur (seq-find (lambda (c) (equal (plist-get c :id) cid))
                                 cards)))
        (let* ((old-rel (plist-get cur :relpath))
               (moved (zettel-store-move-card store cid norm))
               (new-rel (plist-get moved :relpath)))
          (push moved moved-list)
          (unless (equal old-rel new-rel)
            (push (list :op 'move :id cid :from old-rel :to new-rel) steps)
            (setq cards
                  (sort (cons moved
                              (seq-remove (lambda (c)
                                            (equal (plist-get c :id) cid))
                                          cards))
                        #'zettel-card-less-p))))))
    (when steps
      (let* ((cnt (length steps))
             (dest (if norm (concat norm "/") "Ungrouped (root)"))
             (msg (if (= cnt 1)
                      (format "Moved note to %s" dest)
                    (format "Moved %d notes to %s" cnt dest))))
        (zettel-model--publish-batch
         model cards (nreverse steps) msg t t)))
    (if (= (length moved-list) 1) (car moved-list) (nreverse moved-list))))

(defun zettel-model--group-matches-p (card-group prefix-group)
  "Return non-nil when CARD-GROUP equals PREFIX-GROUP or sits underneath it."
  (and (stringp card-group)
       (or (equal card-group prefix-group)
           (string-prefix-p (concat prefix-group "/") card-group))))

(defun zettel-model-rename-group (model old-group new-group)
  "Rename or merge folder OLD-GROUP (and nested subgroups) to NEW-GROUP."
  (let* ((old-norm (zettel-normalize-group old-group))
         (new-norm (zettel-normalize-group new-group))
         (store (plist-get model :store)))
    (unless (and old-norm new-norm)
      (signal 'zettel-error (list "Both old and new group names are required")))
    (when (or (equal old-norm new-norm)
              (string-prefix-p (concat old-norm "/") new-norm))
      (signal 'zettel-error
              (list (format "Cannot move group %s/ inside itself" old-norm))))
    (let* ((cards (etaf-value (plist-get model :cards)))
           (prev-groups (zettel-store-disk-groups store))
           (old-subs (or (seq-filter
                          (lambda (g)
                            (zettel-model--group-matches-p g old-norm))
                          prev-groups)
                         (list old-norm)))
           (cur-filter (etaf-value (plist-get model :filter)))
           (cur-fgrp (zettel-group-scope-path cur-filter))
           (next-fgrp (when (zettel-model--group-matches-p cur-fgrp old-norm)
                        (concat new-norm (substring cur-fgrp (length old-norm)))))
           (prev-hg (etaf-value (plist-get model :hidden-groups)))
           (next-hg (delete-dups
                     (mapcar (lambda (hg)
                               (if (zettel-model--group-matches-p hg old-norm)
                                   (concat new-norm (substring hg (length old-norm)))
                                 hg))
                             prev-hg)))
           (new-subs nil)
           (steps nil))
      (dolist (sg old-subs)
        (let ((dst-sg (concat new-norm (substring sg (length old-norm)))))
          (zettel-store-ensure-group store dst-sg)
          (push (list :op 'ensure-group :group sg) steps)
          (unless (member dst-sg prev-groups)
            (push dst-sg new-subs))))
      (dolist (c cards)
        (let ((cgrp (plist-get c :group))
              (cid (plist-get c :id)))
          (when (zettel-model--group-matches-p cgrp old-norm)
            (let* ((old-rel (plist-get c :relpath))
                   (dst-grp (concat new-norm (substring cgrp (length old-norm))))
                   (moved (zettel-store-move-card store cid dst-grp)))
              (push (list :op 'move :id cid :from old-rel
                          :to (plist-get moved :relpath))
                    steps)
              (setq cards
                    (sort (cons moved
                                (seq-remove (lambda (x)
                                              (equal (plist-get x :id) cid))
                                            cards))
                          #'zettel-card-less-p))))))
      (zettel-store-prune-group-dir store old-norm)
      (dolist (dst-sg (or new-subs
                          (unless (member new-norm prev-groups)
                            (list new-norm))))
        (push (list :op 'prune-group :group dst-sg) steps))
      (when next-fgrp
        (push (list :op 'set-filter :filter cur-filter) steps))
      (unless (equal prev-hg next-hg)
        (zettel-store-set-hidden-groups store next-hg)
        (etaf-set-value (plist-get model :hidden-groups) next-hg)
        (push (list :op 'set-hidden-groups :groups prev-hg) steps))
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (format "Renamed group %s/ -> %s/" old-norm new-norm)
       nil t (when next-fgrp (list (zettel-group-scope next-fgrp))))
      new-norm)))

(defun zettel-model-delete-group (model group &optional mode)
  "Delete folder GROUP (`ungroup' moves notes to root; `trash' archives notes)."
  (let* ((norm (zettel-normalize-group group))
         (act (or mode 'ungroup))
         (store (plist-get model :store)))
    (unless norm
      (signal 'zettel-error (list "Group name is required")))
    (let* ((cards (etaf-value (plist-get model :cards)))
           (old-subs (or (seq-filter
                          (lambda (g)
                            (zettel-model--group-matches-p g norm))
                          (zettel-store-disk-groups store))
                         (list norm)))
           (affected (seq-filter
                      (lambda (c)
                        (zettel-model--group-matches-p
                         (plist-get c :group) norm))
                      cards))
           (cur-filter (etaf-value (plist-get model :filter)))
           (cur-fgrp (zettel-group-scope-path cur-filter))
           (reset-filter-p (zettel-model--group-matches-p cur-fgrp norm))
           (prev-hg (etaf-value (plist-get model :hidden-groups)))
           (next-hg (seq-remove (lambda (hg)
                                  (zettel-model--group-matches-p hg norm))
                                prev-hg))
           (now (zettel--now-string))
           (steps nil))
      (dolist (sg old-subs)
        (push (list :op 'ensure-group :group sg) steps))
      (dolist (c affected)
        (let ((cid (plist-get c :id))
              (old-rel (plist-get c :relpath)))
          (if (eq act 'trash)
              (let* ((snap (zettel-model--card-snapshot model cid))
                     (meta (plist-get snap :raw-meta))
                     (moved (zettel-store-move-card store cid nil))
                     (saved (zettel-store-write-card
                             store
                             (append (list :relpath (plist-get moved :relpath)
                                           :group nil :archived t :updated now)
                                     snap)
                             meta)))
                (push (list :op 'snapshot :id cid :card snap :meta meta) steps)
                (setq cards (zettel-model--upsert-memory-card
                             model saved (plist-get snap :body) meta cards)))
            (let ((moved (zettel-store-move-card store cid nil)))
              (push (list :op 'move :id cid :from old-rel
                          :to (plist-get moved :relpath))
                    steps)
              (setq cards
                    (sort (cons moved
                                (seq-remove (lambda (x)
                                              (equal (plist-get x :id) cid))
                                            cards))
                          #'zettel-card-less-p))))))
      (zettel-store-prune-group-dir store norm)
      (when reset-filter-p
        (push (list :op 'set-filter :filter cur-filter) steps))
      (unless (equal prev-hg next-hg)
        (zettel-store-set-hidden-groups store next-hg)
        (etaf-set-value (plist-get model :hidden-groups) next-hg)
        (push (list :op 'set-hidden-groups :groups prev-hg) steps))
      (let ((cnt (length affected)))
        (zettel-model--publish-batch
         model cards (nreverse steps)
         (cond
          ((= cnt 0) (format "Deleted empty group %s/" norm))
          ((eq act 'trash)
           (format "Deleted group %s/ (%d notes moved to Trash)" norm cnt))
          (t (format "Ungrouped %s/ (%d notes kept at root)" norm cnt)))
         t t (when reset-filter-p (list 'all))))
      t)))

(defun zettel-model-toggle-group-hidden (model group)
  "Toggle whether folder GROUP is excluded from `All Notes' in MODEL.
Returns non-nil when GROUP is now hidden from `All Notes', or nil when shown."
  (let* ((norm (zettel-normalize-group group))
         (store (plist-get model :store)))
    (unless norm
      (signal 'zettel-error (list "Group name is required")))
    (let* ((prev-hg (etaf-value (plist-get model :hidden-groups)))
           (was-hidden (zettel-group-hidden-p norm prev-hg))
           (next-hg
            (if was-hidden
                (seq-remove (lambda (hg)
                              (or (zettel-model--group-matches-p norm hg)
                                  (zettel-model--group-matches-p hg norm)))
                            prev-hg)
              (sort (cons norm
                          (seq-remove
                           (lambda (hg)
                             (zettel-model--group-matches-p hg norm))
                           prev-hg))
                    #'string<)))
           (saved-hg (zettel-store-set-hidden-groups store next-hg)))
      (zettel-model--push-undo
       model (list :op 'set-hidden-groups :groups prev-hg))
      (etaf-batch
       (etaf-set-value (plist-get model :hidden-groups) saved-hg)
       (zettel-model-ensure-selection model)
       (etaf-set-value
        (plist-get model :status-msg)
        (if was-hidden
            (format "Showing %s/ in All Notes" norm)
          (format "Hidden %s/ from All Notes (`u' to undo)" norm))))
      (not was-hidden))))

;;; ---------------------------------------------------------------------------
;;; `#tag' Full Lifecycle (Card Batch Tagging / Global Rename / Global Remove)
;;; ---------------------------------------------------------------------------

(defun zettel-model-modify-tags (model id-or-ids add-tags &optional remove-tags)
  "Add ADD-TAGS and strip REMOVE-TAGS across ID-OR-IDS in MODEL."
  (let* ((ids (zettel-model-target-ids model id-or-ids))
         (store (plist-get model :store))
         (now (zettel--now-string))
         (cards (etaf-value (plist-get model :cards)))
         (steps nil))
    (dolist (cid ids)
      (when-let* ((snap (zettel-model--card-snapshot model cid)))
        (let* ((old-body (or (plist-get snap :body) ""))
               (old-meta (plist-get snap :raw-meta))
               (next-meta (let ((m old-meta))
                            (dolist (rm remove-tags m)
                              (setq m (zettel-rewrite-meta-tags m rm nil)))))
               (next-body (zettel-sync-body-tags old-body add-tags remove-tags)))
          (unless (and (equal old-body next-body) (equal old-meta next-meta))
            (let ((saved (zettel-store-write-card
                          store (append (list :body next-body :updated now) snap)
                          next-meta)))
              (push (list :op 'snapshot :id cid :card snap :meta old-meta) steps)
              (setq cards (zettel-model--upsert-memory-card
                           model saved next-body next-meta cards)))))))
    (when steps
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (format "Updated #tags on %d %s"
               (length steps) (if (= (length steps) 1) "note" "notes"))
       t))
    (length steps)))

(defun zettel-model--rewrite-tag-globally (model old-tag new-tag)
  "Rewrite or strip OLD-TAG -> NEW-TAG across all matching cards in MODEL."
  (let* ((old-norm (zettel-normalize-tag old-tag))
         (new-norm (and new-tag (zettel-normalize-tag new-tag)))
         (store (plist-get model :store))
         (now (zettel--now-string))
         (cards (etaf-value (plist-get model :cards)))
         (cur-filter (etaf-value (plist-get model :filter)))
         (filter-hit (and (stringp cur-filter)
                          (zettel--tag-matches-prefix-p cur-filter old-norm)))
         (next-filter
          (when filter-hit
            (list (if new-norm
                      (concat new-norm (substring cur-filter (length old-norm)))
                    'all))))
         (steps nil))
    (when (and new-norm (equal old-norm new-norm))
      (user-error "Tag is already named %s" old-norm))
    (dolist (c cards)
      (when (seq-some (lambda (tg) (zettel--tag-matches-prefix-p tg old-norm))
                      (plist-get c :tags))
        (let* ((cid (plist-get c :id))
               (snap (zettel-model--card-snapshot model cid))
               (old-body (or (plist-get snap :body) ""))
               (old-meta (plist-get snap :raw-meta))
               (next-body (zettel-rewrite-body-tag old-body old-norm new-norm))
               (next-meta (zettel-rewrite-meta-tags old-meta old-norm new-norm))
               (saved (zettel-store-write-card
                       store (append (list :body next-body :updated now) snap)
                       next-meta)))
          (push (list :op 'snapshot :id cid :card snap :meta old-meta) steps)
          (setq cards (zettel-model--upsert-memory-card
                       model saved next-body next-meta cards)))))
    (when filter-hit
      (push (list :op 'set-filter :filter cur-filter) steps))
    (let ((cnt (cl-count-if (lambda (s) (eq (plist-get s :op) 'snapshot)) steps)))
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (if new-norm
           (format "Renamed %s -> %s (%d notes)" old-norm new-norm cnt)
         (format "Removed %s from %d notes" old-norm cnt))
       nil nil next-filter)
      cnt)))

(defun zettel-model-rename-tag (model old-tag new-tag)
  "Rename OLD-TAG (and subtags) to NEW-TAG across all notes in MODEL."
  (zettel-model--rewrite-tag-globally model old-tag new-tag))

(defun zettel-model-delete-tag (model tag)
  "Remove TAG (and subtags) from all notes in MODEL without deleting notes."
  (zettel-model--rewrite-tag-globally model tag nil))

;;; ---------------------------------------------------------------------------
;;; Batch Pin / Archive / Restore / Empty Trash / Duplicate / Merge / Synthesis
;;; ---------------------------------------------------------------------------

(defun zettel-model-batch-pin (model &optional id-or-ids)
  "Toggle `:pinned' on ID-OR-IDS (pins all if any is unpinned, else unpins)."
  (let* ((ids (zettel-model-target-ids model id-or-ids))
         (cards (etaf-value (plist-get model :cards)))
         (targets (delq nil (mapcar (lambda (id) (zettel-model-find model id))
                                    ids)))
         (next-pin (seq-some (lambda (c) (not (plist-get c :pinned))) targets))
         (store (plist-get model :store))
         (now (zettel--now-string))
         (steps nil))
    (dolist (c targets)
      (unless (eq (plist-get c :pinned) next-pin)
        (let* ((cid (plist-get c :id))
               (snap (zettel-model--card-snapshot model cid))
               (meta (plist-get snap :raw-meta))
               (saved (zettel-store-write-card
                       store (append (list :pinned next-pin :updated now) snap)
                       meta)))
          (push (list :op 'snapshot :id cid :card snap :meta meta) steps)
          (setq cards (zettel-model--upsert-memory-card
                       model saved (plist-get snap :body) meta cards)))))
    (when steps
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (if (= (length steps) 1)
           (if next-pin "Pinned to top" "Unpinned note")
         (format "%s %d notes"
                 (if next-pin "Pinned" "Unpinned") (length steps)))
       t))))

(defun zettel-model-batch-archive (model &optional id-or-ids)
  "Move ID-OR-IDS to Trash, or delete permanently when already archived."
  (let* ((ids (zettel-model-target-ids model id-or-ids))
         (store (plist-get model :store))
         (now (zettel--now-string))
         (cards (etaf-value (plist-get model :cards)))
         (detail-id (etaf-value (plist-get model :detail-id)))
         (hard-cnt 0)
         (soft-cnt 0)
         (steps nil))
    (dolist (cid ids)
      (when-let* ((snap (zettel-model--card-snapshot model cid)))
        (let ((meta (plist-get snap :raw-meta)))
          (push (list :op 'snapshot :id cid :card snap :meta meta) steps)
          (if (plist-get snap :archived)
              (progn
                (zettel-store-delete-hard store cid (plist-get snap :relpath))
                (remhash cid (plist-get model :body-cache))
                (setq hard-cnt (1+ hard-cnt)
                      cards (seq-remove (lambda (c)
                                          (equal (plist-get c :id) cid))
                                        cards)))
            (let ((saved (zettel-store-write-card
                          store (append (list :archived t :updated now) snap)
                          meta)))
              (setq soft-cnt (1+ soft-cnt)
                    cards (zettel-model--upsert-memory-card
                           model saved (plist-get snap :body) meta cards)))))))
    (when (and detail-id (member detail-id ids))
      (etaf-batch
       (etaf-set-value (plist-get model :detail-ctx) nil)
       (etaf-set-value (plist-get model :view) 'wall)))
    (when steps
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (cond
        ((and (> hard-cnt 0) (= soft-cnt 0))
         (if (= hard-cnt 1)
             "Permanently deleted note"
           (format "Permanently deleted %d notes" hard-cnt)))
        ((= soft-cnt 1) "Moved note to Trash (`u' to undo)")
        (t (format "Moved %d notes to Trash (`u' to undo)" soft-cnt)))
       t))))

(defun zettel-model-batch-restore (model &optional id-or-ids)
  "Restore archived ID-OR-IDS from Trash in MODEL."
  (let* ((ids (zettel-model-target-ids model id-or-ids))
         (store (plist-get model :store))
         (now (zettel--now-string))
         (cards (etaf-value (plist-get model :cards)))
         (steps nil))
    (dolist (cid ids)
      (when-let* ((snap (zettel-model--card-snapshot model cid))
                  ((plist-get snap :archived)))
        (let* ((meta (plist-get snap :raw-meta))
               (saved (zettel-store-write-card
                       store (append (list :archived nil :updated now) snap)
                       meta)))
          (push (list :op 'snapshot :id cid :card snap :meta meta) steps)
          (setq cards (zettel-model--upsert-memory-card
                       model saved (plist-get snap :body) meta cards)))))
    (when steps
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (if (= (length steps) 1)
           "Restored note from Trash"
         (format "Restored %d notes from Trash" (length steps)))
       t))))

(defun zettel-model-empty-trash (model)
  "Permanently remove all archived notes in MODEL's Trash (with batch undo)."
  (let ((trashed (seq-filter (lambda (c) (plist-get c :archived))
                             (etaf-value (plist-get model :cards)))))
    (when trashed
      (zettel-model-batch-archive
       model (mapcar (lambda (c) (plist-get c :id)) trashed))
      (etaf-set-value (plist-get model :status-msg)
                      (format "Emptied Trash (%d notes)" (length trashed)))
      (length trashed))))

(defun zettel-model-duplicate (model &optional id)
  "Duplicate card ID (default focused card) in its same group and select copy."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (snap (zettel-model--card-snapshot model cid)))
    (let* ((orig-title (string-trim (or (plist-get snap :title) "")))
           (copy-title (if (string-empty-p orig-title)
                           ""
                         (concat orig-title " (Copy)")))
           (new-id (zettel-model-add
                    model (or (plist-get snap :body) "")
                    :title copy-title
                    :group (plist-get snap :group)
                    :source (plist-get snap :source)
                    :pinned (plist-get snap :pinned))))
      (etaf-set-value (plist-get model :status-msg) "Duplicated note")
      new-id)))

(defun zettel-model-merge (model ids)
  "Merge 2+ card IDS into `(car IDS)', redirecting backlinks and trashing rest."
  (let ((clean-ids (seq-filter (lambda (id) (zettel-model-find model id))
                               (delete-dups (copy-sequence ids)))))
    (when (< (length clean-ids) 2)
      (user-error "Select at least 2 notes to merge"))
    (let* ((primary-id (car clean-ids))
           (rest-ids (cdr clean-ids))
           (store (plist-get model :store))
           (now (zettel--now-string))
           (p-snap (zettel-model--card-snapshot model primary-id))
           (p-title (plist-get p-snap :display-title))
           (r-snaps (mapcar (lambda (id) (zettel-model--card-snapshot model id))
                            rest-ids))
           (merged-chunks (list (string-trim-right (or (plist-get p-snap :body) ""))))
           (extra-tags nil)
           (cards (etaf-value (plist-get model :cards)))
           (steps (list (list :op 'snapshot :id primary-id
                              :card p-snap :meta (plist-get p-snap :raw-meta)))))
      (dolist (rs r-snaps)
        (let ((rt (string-trim (or (plist-get rs :title) "")))
              (rb (string-trim (or (plist-get rs :body) ""))))
          (push (if (string-empty-p rt)
                    rb
                  (concat "## " rt (if (string-empty-p rb) "" (concat "\n\n" rb))))
                merged-chunks)
          (setq extra-tags (zettel-merge-tags extra-tags (plist-get rs :tags)))))
      (let* ((combined (zettel-sync-body-tags
                        (string-join (delq nil (nreverse merged-chunks)) "\n\n")
                        extra-tags nil))
             (p-saved (zettel-store-write-card
                       store (append (list :body combined :updated now) p-snap)
                       (plist-get p-snap :raw-meta))))
        (setq cards (zettel-model--upsert-memory-card
                     model p-saved combined (plist-get p-snap :raw-meta)
                     cards))
        (dolist (rs r-snaps)
          (let* ((rid (plist-get rs :id))
                 (r-old-title (string-trim (or (plist-get rs :title) "")))
                 (rmeta (plist-get rs :raw-meta))
                 (r-saved (zettel-store-write-card
                           store (append (list :archived t :updated now) rs)
                           rmeta)))
            (push (list :op 'snapshot :id rid :card rs :meta rmeta) steps)
            (setq cards (zettel-model--upsert-memory-card
                         model r-saved (plist-get rs :body) rmeta cards))
            (etaf-set-value (plist-get model :cards) cards)
            (when (not (string-empty-p r-old-title))
              (let ((ref (zettel-model--refactor-backlinks
                          model rid r-old-title p-title now)))
                (setq cards (car ref)
                      steps (append (reverse (cdr ref)) steps)))))))
      (etaf-set-value (plist-get model :selected-id) primary-id)
      (zettel-model--publish-batch
       model cards (nreverse steps)
       (format "Merged %d notes into \"%s\""
               (length clean-ids) p-title)
       t)
      primary-id)))

(defun zettel-model-toggle-checkbox (model &optional id index)
  "Toggle task checkbox INDEX on card ID (default focused card) in MODEL."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (prev (zettel-model--card-snapshot model cid)))
    (let* ((old-body (or (plist-get prev :body) ""))
           (new-body (zettel-toggle-nth-checkbox old-body index)))
      (if (equal old-body new-body)
          nil
        (let* ((counts (zettel-count-checkboxes new-body))
               (updated (append (list :body new-body
                                      :updated (zettel--now-string))
                                prev)))
          (zettel-model--commit-card
           model updated (plist-get prev :raw-meta)
           (list :op 'snapshot :id cid :card prev
                 :meta (plist-get prev :raw-meta))
           (if counts
               (format "Checklist: %d/%d done" (car counts) (cdr counts))
             "Updated checklist"))
          counts)))))

(defun zettel-model-cycle-group-by (model)
  "Cycle MODEL Card Wall grouping across `none' -> `group' -> `tag' -> `none'."
  (let* ((cur (etaf-value (plist-get model :group-by)))
         (next (pcase cur ('none 'group) ('group 'tag) (_ 'none)))
         (label (pcase next ('group "Folder") ('tag "#tag") (_ "Off"))))
    (etaf-batch
     (etaf-set-value (plist-get model :group-by) next)
     (zettel-model-ensure-selection model)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Group wall by: %s" label)))
    next))

(defun zettel-model-cycle-sort (model)
  "Cycle MODEL Card Wall sort across `updated', `created', `title', `links'."
  (let* ((cur (etaf-value (plist-get model :sort-by)))
         (next (pcase cur
                 ('updated 'created)
                 ('created 'title)
                 ('title 'links)
                 (_ 'updated)))
         (label (pcase next
                  ('created "Created (fixed positions)")
                  ('title "Title A-Z")
                  ('links "Most linked")
                  (_ "Recently updated"))))
    (etaf-batch
     (etaf-set-value (plist-get model :sort-by) next)
     (zettel-model-ensure-selection model)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Sort: %s" label)))
    next))

(defun zettel-model-toggle-section (model section-key)
  "Collapse or expand Card Wall SECTION-KEY in MODEL."
  (when (stringp section-key)
    (let* ((ref (plist-get model :collapsed-sections))
           (cur (etaf-value ref))
           (next (if (member section-key cur)
                     (remove section-key cur)
                   (cons section-key cur))))
      (etaf-batch
       (etaf-set-value ref next)
       (zettel-model-ensure-selection model))
      next)))

(defun zettel-model-random-card (model)
  "Pick a random active card (preferring visible pool) and open it in Sheet."
  (let* ((cur (zettel-model-focused-id model))
         (vis (seq-remove (lambda (c) (plist-get c :archived))
                          (zettel-model-visible-cards model)))
         (all (seq-remove (lambda (c) (plist-get c :archived))
                          (etaf-value (plist-get model :cards))))
         (base (if (> (length vis) 1) vis all))
         (pool (or (seq-remove (lambda (c) (equal (plist-get c :id) cur)) base)
                   base)))
    (when pool
      (let* ((picked (nth (random (length pool)) pool))
             (pid (plist-get picked :id)))
        (zettel-model-open-card model pid)
        (etaf-set-value (plist-get model :status-msg)
                        (format "Random note: %s"
                                (plist-get picked :display-title)))
        pid))))

(defun zettel-model-compile-markdown (model &optional ids)
  "Synthesize IDS (or marked / visible notes) into a single Markdown draft."
  (let* ((live-marks (seq-filter (lambda (id) (zettel-model-find model id))
                                 (etaf-value (plist-get model :marked-ids))))
         (cards
          (cond
           (ids (delq nil (mapcar (lambda (id) (zettel-model-find model id))
                                  ids)))
           (live-marks (mapcar (lambda (id) (zettel-model-find model id))
                               live-marks))
           (t (seq-remove (lambda (c) (plist-get c :archived))
                          (zettel-model-visible-cards model))))))
    (unless cards
      (user-error "No notes to compile"))
    (concat
     (format "# Compiled Notes (%d)\n\n" (length cards))
     (mapconcat
      (lambda (c)
        (let* ((cid (plist-get c :id))
               (title (plist-get c :display-title))
               (body (string-trim (zettel-model-body model cid))))
          (concat "## " title "\n\n"
                  (if (string-empty-p body) "(Empty)" body))))
      cards
      "\n\n---\n\n")
     "\n")))

;;; ---------------------------------------------------------------------------
;;; Note Sheet Adjacent & Wiki-Link Trail Navigation
;;; ---------------------------------------------------------------------------

(defun zettel-model-step-adjacent (model delta)
  "Move Center Peek `:detail-id' by DELTA (`-1' prev, `1' next) across Wall."
  (let* ((vis (zettel-model-visible-cards model))
         (len (length vis))
         (cur (or (etaf-value (plist-get model :detail-id))
                  (etaf-value (plist-get model :selected-id)))))
    (when (> len 1)
      (let* ((idx (or (cl-position-if
                       (lambda (c) (equal (plist-get c :id) cur))
                       vis)
                      0))
             (next-idx (min (1- len) (max 0 (+ idx delta))))
             (next-id (plist-get (nth next-idx vis) :id)))
        (unless (equal next-id cur)
          (let ((ctx (zettel-model-card-context model next-id)))
            (etaf-batch
             (etaf-set-value (plist-get model :selected-id) next-id)
             (etaf-set-value (plist-get model :detail-id) next-id)
             (etaf-set-value (plist-get model :detail-ctx) ctx)
             (etaf-set-value (plist-get model :trail) nil)
             (etaf-set-value (plist-get model :editing-id) nil))))
        next-id))))

(defun zettel-model-follow-link (model target-str)
  "Navigate to `[[TARGET-STR]]' in Center Peek, creating the card if missing."
  (let* ((cur-id (etaf-value (plist-get model :detail-id)))
         (found (zettel-model-find model target-str))
         (next-id
          (if found
              (plist-get found :id)
            (let ((clean (string-trim (or target-str ""))))
              (zettel-model-add
               model
               (format "# %s\n\nLinked from [[%s]]."
                       clean
                       (or (plist-get (zettel-model-find model cur-id)
                                      :display-title)
                           cur-id "note")))))))
    (when next-id
      (let ((trail (etaf-value (plist-get model :trail)))
            (ctx (zettel-model-card-context model next-id)))
        (etaf-batch
         (when (and cur-id (not (equal cur-id next-id)))
           (etaf-set-value (plist-get model :trail)
                           (append (remove next-id trail) (list cur-id))))
         (etaf-set-value (plist-get model :selected-id) next-id)
         (etaf-set-value (plist-get model :detail-id) next-id)
         (etaf-set-value (plist-get model :detail-ctx) ctx)
         (etaf-set-value (plist-get model :editing-id) nil)
         (etaf-set-value (plist-get model :view) 'detail)))
      next-id)))

(defun zettel-model-step-back (model &optional target-id)
  "Step back along MODEL's link `:trail', or close Center Peek when at root."
  (let ((trail (etaf-value (plist-get model :trail))))
    (cond
     ((null trail)
      (etaf-batch
       (etaf-set-value (plist-get model :editing-id) nil)
       (etaf-set-value (plist-get model :detail-ctx) nil)
       (etaf-set-value (plist-get model :view) 'wall))
      nil)
     ((and target-id (member target-id trail))
      (let ((prefix nil)
            (rest trail)
            (ctx (zettel-model-card-context model target-id)))
        (while (and rest (not (equal (car rest) target-id)))
          (push (car rest) prefix)
          (setq rest (cdr rest)))
        (etaf-batch
         (etaf-set-value (plist-get model :trail) (nreverse prefix))
         (etaf-set-value (plist-get model :detail-id) target-id)
         (etaf-set-value (plist-get model :detail-ctx) ctx)
         (etaf-set-value (plist-get model :selected-id) target-id)
         (etaf-set-value (plist-get model :editing-id) nil))
        target-id))
     (t
      (let* ((prev-id (car (last trail)))
             (shorter (butlast trail))
             (ctx (zettel-model-card-context model prev-id)))
        (etaf-batch
         (etaf-set-value (plist-get model :trail) shorter)
         (etaf-set-value (plist-get model :detail-id) prev-id)
         (etaf-set-value (plist-get model :detail-ctx) ctx)
         (etaf-set-value (plist-get model :selected-id) prev-id)
         (etaf-set-value (plist-get model :editing-id) nil))
        prev-id)))))

(defun zettel-model-link-two (model from-id to-id)
  "Append a `[[wiki-link]]' reference from FROM-ID to TO-ID in MODEL."
  (let* ((src (zettel-model--card-snapshot model from-id))
         (dst (zettel-model-find model to-id)))
    (when (and src dst (not (equal from-id to-id)))
      (let* ((t1 (plist-get dst :title))
             (label (if (and t1 (not (string-empty-p t1))) t1 (plist-get dst :id)))
             (old-body (string-trim-right (or (plist-get src :body) "")))
             (new-body (concat old-body "\n\nSee also: [[" label "]]"))
             (updated (append (list :body new-body :updated (zettel--now-string))
                              src)))
        (zettel-model--commit-card
         model updated (plist-get src :raw-meta)
         (list :op 'snapshot :id from-id :card src :meta (plist-get src :raw-meta))
         (format "Linked to [[%s]]" label))))))

(provide 'zettel-model-ops)
;;; zettel-model-ops.el ends here
