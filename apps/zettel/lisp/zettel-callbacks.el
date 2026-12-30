;;; zettel-callbacks.el --- Decomposed UI action callback builders for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure UI callback plist builders wiring `zettel-model' / `zettel-model-ops'
;; mutations and `zettel-actions' prompts into reactive ETAF views.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'zettel-parse)
(require 'zettel-model)
(require 'zettel-model-ops)
(require 'zettel-actions)

(defun zettel--append-missing-draft-tag (text draft-tag)
  "Append DRAFT-TAG to TEXT when neither exact nor child `#tag' is present."
  (if (not (and (stringp draft-tag) (string-prefix-p "#" draft-tag)))
      text
    (let* ((existing (zettel-extract-tags text))
           (pfx (concat draft-tag "/"))
           (covered (seq-some (lambda (tg)
                                (or (equal tg draft-tag)
                                    (string-prefix-p pfx tg)))
                              existing)))
      (if covered text (concat text "\n\n" draft-tag)))))

(defun zettel--submit-new-note (model &optional txt)
  "Commit borderless `New Note' draft TXT into MODEL and sync live workspace."
  (zettel--end-input)
  (let* ((raw (or txt (etaf-value (plist-get model :draft))))
         (trimmed (string-trim (or raw ""))))
    (if (string-empty-p trimmed)
        (etaf-set-value (plist-get model :status-msg)
                        "Write note text first (or press Esc to cancel)")
      (let* ((src (etaf-value (plist-get model :draft-source)))
             (dgrp (etaf-value (plist-get model :draft-group)))
             (dtag (etaf-value (plist-get model :draft-tag)))
             (final-text (zettel--append-missing-draft-tag trimmed dtag)))
        (zettel-model-add model final-text :source src :group dgrp)
        (etaf-set-value (plist-get model :draft-source) nil)
        (when-let* (((plist-get model :panel-p))
                    (live-model (zettel--find-live-model)))
          (unless (eq live-model model)
            (zettel-model-refresh live-model)))
        (if (plist-get model :panel-p)
            (when (fboundp 'etaf-posframe-app-quit)
              (funcall 'etaf-posframe-app-quit 'zettel))
          (zettel--sync-wall-focus model))))))

(defun zettel--build-group-tag-callbacks (model)
  "Build folder-group, `#tag', sort, and trash management callbacks for MODEL."
  (list
   :on-cycle-group-by
   (lambda ()
     (zettel--end-input)
     (zettel-model-cycle-group-by model)
     (zettel--sync-wall-focus model))
   :on-cycle-sort
   (lambda ()
     (zettel--end-input)
     (zettel-model-cycle-sort model)
     (zettel--sync-wall-focus model))
   :on-toggle-section
   (lambda (skey)
     (zettel--end-input)
     (zettel-model-toggle-section model skey))
   :on-toggle-group-node
   (lambda (gkey)
     (zettel--end-input)
     (zettel--toggle-ref-member (plist-get model :collapsed-groups) gkey))
   :on-toggle-tag-node
   (lambda (tkey)
     (zettel--end-input)
     (zettel--toggle-ref-member (plist-get model :collapsed-tags) tkey))
   :on-create-group
   (lambda ()
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-create-group model))))
   :on-rename-group
   (lambda (&optional grp)
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-rename-group model grp))))
   :on-toggle-group-hidden
   (lambda (&optional grp)
     (zettel--end-input)
     (if (stringp grp)
         (progn
           (zettel-model-toggle-group-hidden model grp)
           (zettel--sync-wall-focus model))
       (run-at-time
        0 nil (lambda () (zettel--prompt-toggle-group-hidden model)))))
   :on-delete-group
   (lambda (&optional grp)
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-delete-group model grp))))
   :on-rename-tag
   (lambda (&optional tg)
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-rename-tag model tg))))
   :on-delete-tag
   (lambda (&optional tg)
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-delete-tag model tg))))
   :on-empty-trash
   (lambda ()
     (zettel--end-input)
     (run-at-time 0 nil (lambda () (zettel--prompt-empty-trash model))))))

(defun zettel--build-nav-actions (model)
  "Build workspace navigation, filter, search, and chrome callbacks for MODEL."
  (append
   (zettel--build-group-tag-callbacks model)
   (list
    :on-direction (lambda (dir) (zettel--handle-direction model dir))
    :on-dismiss (lambda () (zettel--dismiss-layer model))
    :on-theme (lambda () (zettel--end-input) (zettel--cycle-theme model))
    :on-cycle-placement
    (lambda () (zettel--end-input) (zettel--cycle-placement model))
    :on-help
    (lambda ()
      (zettel--end-input)
      (when-let* ((rt (zettel--runtime))
                  ((etaf-runtime-mounted-p rt)))
        (etaf-help rt)))
    :on-toggle-sidebar
    (lambda ()
      (zettel--end-input)
      (if (< (etaf-value (plist-get model :width)) 96)
          (etaf-set-value (plist-get model :overlay)
                          (if (eq (etaf-value (plist-get model :overlay)) 'tags)
                              nil 'tags))
        (etaf-set-value (plist-get model :sidebar-open)
                        (not (etaf-value (plist-get model :sidebar-open))))
        (zettel--sync-wall-focus model)))
    :on-go-wall
    (lambda ()
      (zettel--end-input)
      (etaf-batch
       (etaf-set-value (plist-get model :editing-id) nil)
       (etaf-set-value (plist-get model :overlay) nil)
       (etaf-set-value (plist-get model :detail-ctx) nil)
       (etaf-set-value (plist-get model :view) 'wall))
      (zettel--sync-wall-focus model))
    :on-open-tags
    (lambda ()
      (zettel--end-input)
      (let ((closing (eq (etaf-value (plist-get model :overlay)) 'tags)))
        (etaf-set-value (plist-get model :overlay) (if closing nil 'tags))
        (when closing (zettel--sync-wall-focus model))))
    :on-close-tags
    (lambda ()
      (zettel--end-input)
      (etaf-set-value (plist-get model :overlay) nil)
      (zettel--sync-wall-focus model))
    :on-pick-filter
    (lambda (next-scope)
      (zettel--end-input)
      (etaf-batch
       (etaf-set-value (plist-get model :filter) next-scope)
       (etaf-set-value (plist-get model :editing-id) nil)
       (etaf-set-value (plist-get model :detail-ctx) nil)
       (etaf-set-value (plist-get model :view) 'wall)
       (etaf-set-value (plist-get model :overlay) nil)
       (zettel-model-ensure-selection model))
      (zettel--sync-wall-focus model))
    :on-clear-filter
    (lambda ()
      (zettel--end-input)
      (etaf-batch
       (etaf-set-value (plist-get model :filter) 'all)
       (zettel-model-ensure-selection model))
      (zettel--sync-wall-focus model))
    :on-clear-search
    (lambda ()
      (zettel--end-input)
      (etaf-batch
       (etaf-set-value (plist-get model :search) "")
       (zettel-model-ensure-selection model))
      (zettel--sync-wall-focus model))
    :on-search-submit
    (lambda (&optional _txt)
      (zettel--end-input)
      (etaf-batch
       (etaf-set-value (plist-get model :detail-ctx) nil)
       (etaf-set-value (plist-get model :view) 'wall)
       (zettel-model-ensure-selection model))
      (zettel--sync-wall-focus model)))))

(defun zettel--build-sheet-edit-actions (model)
  "Build composer, inline editor, native buffer, and link callbacks for MODEL."
  (list
   :on-step-back
   (lambda (&optional target-id)
     (zettel--end-input)
     (if (zettel-model-step-back model target-id)
         (zettel--focus-ref-async 'zettel-btn-edit)
       (zettel--sync-wall-focus model)))
   :on-open-new
   (lambda ()
     (zettel--end-input)
     (zettel-model-begin-new model)
     (zettel--focus-field 'zettel-new-input))
   :on-open-new-in
   (lambda (grp tg)
     (zettel--end-input)
     (zettel-model-begin-new model nil grp tg)
     (zettel--focus-field 'zettel-new-input))
   :on-submit-new (lambda (&optional txt) (zettel--submit-new-note model txt))
   :on-cancel-new
   (lambda (&optional _txt)
     (zettel--end-input)
     (if (plist-get model :panel-p)
         (when (fboundp 'etaf-posframe-app-quit)
           (funcall 'etaf-posframe-app-quit 'zettel))
       (zettel-model-cancel-new model)
       (zettel--sync-wall-focus model)))
   :on-begin-edit
   (lambda (cid)
     (zettel--end-input)
     (unless (eq (etaf-value (plist-get model :view)) 'detail)
       (zettel-model-open-card model cid))
     (etaf-batch
      (etaf-set-value (plist-get model :editing-id) cid)
      (etaf-set-value (plist-get model :editing-draft)
                      (zettel-model-editable-text model cid)))
     (zettel--focus-field 'zettel-edit-input))
   :on-save-edit
   (lambda (cid &optional txt)
     (zettel--end-input)
     (zettel-model-update-body
      model cid (or txt (etaf-value (plist-get model :editing-draft))))
     (zettel--focus-ref-async 'zettel-btn-edit))
   :on-cancel-edit
   (lambda (&optional _txt)
     (zettel--end-input)
     (etaf-batch
      (etaf-set-value (plist-get model :editing-id) nil)
      (etaf-set-value (plist-get model :editing-draft) ""))
     (zettel--focus-ref-async 'zettel-btn-edit))
   :on-edit-file
   (lambda (cid) (zettel--end-input) (zettel--open-native-buffer model cid))
   :on-insert-link
   (lambda () (zettel--end-input) (zettel--insert-link-for model))
   :on-link-two
   (lambda (from-id to-id)
     (zettel--end-input)
     (zettel-model-link-two model from-id to-id))
   :on-follow-link
   (lambda (target)
     (zettel--end-input)
     (zettel-model-follow-link model target)
     (zettel--focus-ref-async 'zettel-btn-edit))
   :on-jump-source
   (lambda (src) (zettel--end-input) (zettel--jump-to-source src))))

(defun zettel--build-card-actions (model)
  "Build card selection, open, pin, archive, move, and batch callbacks for MODEL."
  (append
   (zettel--build-sheet-edit-actions model)
   (list
    :on-select-card
    (lambda (cid)
      (zettel--end-input)
      (etaf-set-value (plist-get model :selected-id) cid))
    :on-open-card
    (lambda (cid)
      (zettel--end-input)
      (zettel-model-open-card model cid)
      (zettel--focus-ref-async 'zettel-btn-edit))
    :on-adjacent-card
    (lambda (delta)
      (zettel--end-input)
      (zettel-model-step-adjacent model delta)
      (zettel--focus-ref-async 'zettel-btn-edit))
    :on-restore-card
    (lambda (cid) (zettel--end-input) (zettel-model-batch-restore model cid))
    :on-toggle-mark
    (lambda (&optional cid)
      (zettel--end-input)
      (zettel-model-toggle-mark model cid))
    :on-clear-marks
    (lambda () (zettel--end-input) (zettel-model-clear-marks model))
    :on-tag-card
    (lambda (&optional cid)
      (zettel--end-input)
      (run-at-time 0 nil (lambda () (zettel--prompt-tag-card model cid))))
    :on-toggle-checkbox
    (lambda (&optional cid)
      (zettel--end-input)
      (run-at-time 0 nil (lambda () (zettel--prompt-toggle-checkbox model cid))))
    :on-merge-cards
    (lambda ()
      (zettel--end-input)
      (run-at-time 0 nil (lambda () (zettel--prompt-merge-cards model))))
    :on-compile-notes
    (lambda () (zettel--end-input) (zettel--open-compiled-buffer model))
    :on-move-group
    (lambda (&optional cid)
      (zettel--end-input)
      (run-at-time 0 nil (lambda () (zettel--prompt-move-group model cid))))
    :on-toggle-pin
    (lambda (cid) (zettel--end-input) (zettel-model-batch-pin model cid))
    :on-archive
    (lambda (cid)
      (zettel--end-input)
      (zettel-model-batch-archive model cid)
      (zettel--sync-wall-focus model)))))

(defun zettel--build-actions (model)
  "Build UI callback plist binding MODEL mutations to views."
  (append (list :capf (zettel--make-capf model))
          (zettel--build-nav-actions model)
          (zettel--build-card-actions model)))

(provide 'zettel-callbacks)
;;; zettel-callbacks.el ends here
