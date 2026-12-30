;;; zettel-views-peek.el --- Borderless 5-way Note Sheet reader, editor, and composer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Decomposed pure view builders for `zettel' 5-way Note Sheet (`etaf-ui-drawer'
;; at `right', `left', `top', `bottom', or `center'):
;;   - Borderless paper `New Note' composer (`zettel-views-new-card-sheet').
;;   - Memoized `etaf-doc' Markdown rendering with clickable `[[wiki-links]]'.
;;   - Borderless inline paper editor, Heptabase `LINKED NOTES' backlink rows,
;;     and sticky top/bottom sheet toolbars (`zettel-views-peek-content').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-model)
(require 'zettel-views-cards)

;;; ---------------------------------------------------------------------------
;;; Borderless Paper `New Note' Sheet
;;; ---------------------------------------------------------------------------

(defun zettel-views--new-sheet-topbar (placement panel-p mode actions)
  "Render top toolbar for the borderless `New Note' composer sheet."
  (let ((on-cancel (plist-get actions :on-cancel-new))
        (on-submit (plist-get actions :on-submit-new)))
    (etaf-node
     'column
     (list :width 'stretch :flex-shrink 0
           :border-bottom (zettel-views-rule :card-border mode))
     (list
      (etaf-node
       'flex
       (list :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1)))
       (delq
        nil
        (list
         (etaf-node 'box
                    (list :flex-shrink 0 :font-weight 'bold
                          :color (zettel-color :accent mode))
                    (list (etaf-node 'text nil (list "New Note"))))
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0)) nil)
         (unless panel-p
           (zettel-views-action-pill
            (zettel-views-placement-badge placement)
            (zettel-color :pill mode) (zettel-color :ink-2 mode)
            (plist-get actions :on-cycle-placement)
            nil (zettel-color :hover mode) 'zettel-btn-placement))
         (zettel-views-action-pill
          (if panel-p "Cancel" "Cancel Esc")
          (zettel-color :pill mode) (zettel-color :ink-2 mode)
          (lambda () (when on-cancel (funcall on-cancel)))
          nil (zettel-color :hover mode) 'zettel-btn-cancel-new)
         (zettel-views-action-pill
          "Save C-c C-c"
          (zettel-color :accent mode) (zettel-color :accent-fg mode)
          (lambda () (when on-submit (funcall on-submit)))
          t nil 'zettel-btn-save-new))))))))

(defun zettel-views--new-sheet-source-bar (model source cols mode)
  "Render optional detected `file:line' source banner in `New Note' sheet."
  (etaf-node
   'flex
   (list :flex-direction 'row :align-items 'center
         :width 'stretch :height '(lh 1) :flex-shrink 0
         :gap '((lh 0) (ch 1)))
   (list
    (etaf-node 'box
               (list :flex-grow 1 :flex-basis '(ch 0) :overflow 'hidden
                     :wrap-mode 'none :color (zettel-color :ok mode))
               (list (etaf-node 'text nil
                                (list (zettel-views-clip
                                       (concat "↗ Source: " source)
                                       (- cols 14))))))
    (zettel-views-action-pill
     "Clear" (zettel-color :pill mode) (zettel-color :ink-3 mode)
     (lambda () (etaf-set-value (plist-get model :draft-source) nil))
     nil (zettel-color :hover mode) 'zettel-btn-clear-source))))

(defun zettel-views--new-sheet-context-bar (model cols mode)
  "Render active target folder group and/or `#tag' context bar in `New Note'."
  (let ((dgrp (etaf-value (plist-get model :draft-group)))
        (dtag (etaf-value (plist-get model :draft-tag))))
    (when (or dgrp dtag)
      (etaf-node
       'flex
       (list :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :flex-shrink 0
             :gap '((lh 0) (ch 1)))
       (delq
        nil
        (list
         (etaf-node
          'box
          (list :flex-grow 1 :flex-basis '(ch 0) :overflow 'hidden
                :wrap-mode 'none :color (zettel-color :accent mode))
          (list (etaf-node
                 'text nil
                 (list (zettel-views-clip
                        (string-join
                         (delq nil
                               (list (when dgrp (concat "Group: " dgrp "/"))
                                     (when dtag (concat "Tag: " dtag))))
                         "  ·  ")
                        (- cols 14))))))
         (zettel-views-action-pill
          "Clear" (zettel-color :pill mode) (zettel-color :ink-3 mode)
          (lambda ()
            (etaf-batch
             (etaf-set-value (plist-get model :draft-group) nil)
             (etaf-set-value (plist-get model :draft-tag) nil)))
          nil (zettel-color :hover mode) 'zettel-btn-clear-draft-ctx)))))))

(defun zettel-views-new-card-sheet (model cols height-rows mode actions &optional panel-p)
  "Render the seamless borderless paper New Note sheet (`:variant \\='plain')."
  (let* ((draft-ref (plist-get model :draft))
         (draft-val (or (etaf-value draft-ref) ""))
         (source (etaf-value (plist-get model :draft-source)))
         (has-src (and source (not (string-empty-p source))))
         (has-ctx (or (etaf-value (plist-get model :draft-group))
                      (etaf-value (plist-get model :draft-tag))))
         (placement (etaf-value (plist-get model :placement)))
         (capf (plist-get actions :capf))
         (tags (zettel-extract-tags draft-val))
         (links (zettel-extract-links draft-val))
         (vpad (if (>= height-rows 20) 1 0))
         (chrome-rows (+ (* 2 vpad) 4 (if has-src 1 0) (if has-ctx 1 0)))
         (input-rows (max 5 (- height-rows chrome-rows)))
         (footer-txt (format "%d tags · %d links  ·  M-TAB completes #tags & [[notes]]"
                             (length tags) (length links))))
    (etaf-node
     'flex
     (list :ref 'zettel-composer-card
           :flex-direction 'column :width 'stretch
           :height (list 'lh height-rows)
           :box-sizing 'border-box
           :padding (list (list 'lh vpad) (list 'ch (if panel-p 2 0)))
           :gap '((lh 0) (ch 0))
           :background-color (zettel-color :card mode))
     (delq
      nil
      (list
       (zettel-views--new-sheet-topbar placement panel-p mode actions)
       (when has-ctx
         (zettel-views--new-sheet-context-bar model cols mode))
       (when has-src
         (zettel-views--new-sheet-source-bar model source cols mode))
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       (etaf-node
        'column
        (list :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 4)
              :width 'stretch :overflow 'scroll :item-gap '(lh 0))
        (list
         (etaf-view
          (etaf-text-input
           :bind draft-ref :hide-label t :label "Note Body"
           :placeholder "# Optional Title on line 1 — write freely on paper with #tags and [[links]]…"
           :rows input-rows :variant 'plain :width 'stretch
           :submit-on-return nil
           :completion-functions (when capf (list capf))
           :on-submit (plist-get actions :on-submit-new)
           :on-cancel (plist-get actions :on-cancel-new)
           :ref 'zettel-new-input))))
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       (etaf-node
        'column
        (list :width 'stretch :flex-shrink 0
              :border-top (zettel-views-rule :card-border mode))
        (list
         (etaf-node
          'flex (list :flex-direction 'row :align-items 'center
                      :width 'stretch :height '(lh 1))
          (list
           (etaf-node 'box
                      (list :flex-grow 1 :flex-basis '(ch 0) :overflow 'hidden
                            :wrap-mode 'none :color (zettel-color :ink-3 mode))
                      (list (etaf-node 'text nil (list footer-txt)))))))))))))

;;; ---------------------------------------------------------------------------
;;; Memoized `etaf-doc' Markdown Body & Heptabase `LINKED NOTES' Rows
;;; ---------------------------------------------------------------------------

(defun zettel-views--strip-standalone-tag-lines (markdown-text)
  "Remove standalone `#tag'-only lines (rendered separately as clickable chips)."
  (let ((in-fence nil)
        (kept nil))
    (dolist (ln (split-string (or markdown-text "") "\n"))
      (let ((trimmed (string-trim ln)))
        (cond
         ((string-match-p "\\`\\(?:```+\\|~~~+\\)" trimmed)
          (setq in-fence (not in-fence))
          (push ln kept))
         ((and (not in-fence) (zettel--tag-only-line-p trimmed))
          nil)
         (t (push ln kept)))))
    (string-trim-right (string-join (nreverse kept) "\n"))))

(defun zettel-views--doc-blocks (markdown-text &optional model card)
  "Parse MARKDOWN-TEXT into `etaf-doc' blocks, memoized in MODEL's `:doc-cache'."
  (let* ((cache (and model (plist-get model :doc-cache)))
         (key (and cache card
                   (list (plist-get card :id)
                         (plist-get card :mtime)
                         (plist-get card :size)))))
    (if (and key (gethash key cache))
        (let ((hit (gethash key cache)))
          (if (eq hit 'empty) nil hit))
      (let* ((cleaned (zettel-views--strip-standalone-tag-lines markdown-text))
             (rewritten (zettel-rewrite-wikilinks (or cleaned "")))
             (parsed (etaf-doc-markdown-parse (if (stringp rewritten) rewritten "")))
             (blocks (mapcar (lambda (blk)
                               (if (eq (plist-get blk :type) 'code-block)
                                   (append '(:header nil) blk)
                                 blk))
                             (plist-get parsed :children))))
        (when key
          (when (> (hash-table-count cache) 512)
            (clrhash cache))
          (puthash key (or blocks 'empty) cache))
        blocks))))

(defun zettel-views-doc-body (markdown-text mode on-follow-link &optional model card)
  "Render full Markdown card body into ETAF Views via `etaf-doc'."
  (let* ((blocks (zettel-views--doc-blocks markdown-text model card))
         (env (list :palette (zettel-palette mode)
                    :line-grid t
                    :heading-underline nil
                    :link-hover t
                    :open-link
                    (lambda (url)
                      (if (and (stringp url) (string-prefix-p "card:" url))
                          (when on-follow-link
                            (funcall on-follow-link
                                     (url-unhex-string (substring url 5))))
                        (when (and (stringp url) (not (string-empty-p url)))
                          (browse-url url)))))))
    (or (and (consp blocks) (etaf-doc-markdown-view-blocks blocks env))
        (list (etaf-node 'box
                         (list :color (zettel-color :ink-3 mode))
                         (list (etaf-node 'text nil
                                          (list "(Empty note — click here or press e to write)"))))))))

(defun zettel-views--linked-row
    (badge badge-color title snippet cols mode on-open &optional action-label on-action)
  "Render a compact 1-line Heptabase-style `LINKED NOTES' row inside the sheet."
  (let* ((title-budget (max 14 (min 34 (/ (- cols 16) 2))))
         (snip-budget (max 10 (- cols title-budget 18
                                 (if action-label (+ 3 (string-width action-label)) 0)))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :padding '((lh 0) (ch 1)) :gap '((lh 0) (ch 1))
           :background-color (zettel-color :card-sub mode))
     (delq
      nil
      (list
       (etaf-node 'box (list :width '(ch 11) :flex-shrink 0 :color badge-color)
                  (list (etaf-node 'text nil (list badge))))
       (etaf-node 'box
                  (list :flex-shrink 0 :font-weight 'bold
                        :color (zettel-color :ink-1 mode)
                        :role 'button :tab-index 0 :pointer 'hand
                        :hover-style (list :color (zettel-color :accent mode))
                        :on-press on-open)
                  (list (etaf-node 'text nil
                                   (list (zettel-views-clip title title-budget)))))
       (etaf-node 'box
                  (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                        :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                        :text-align 'right :color (zettel-color :ink-3 mode))
                  (list (etaf-node 'text nil
                                   (list (zettel-views-clip (or snippet "") snip-budget)))))
       (when (and action-label on-action)
         (etaf-node 'box
                    (list :flex-shrink 0 :color (zettel-color :ok mode)
                          :role 'button :tab-index 0 :pointer 'hand
                          :hover-style (list :color (zettel-color :accent mode))
                          :on-press on-action)
                    (list (etaf-node 'text nil (list action-label))))))))))

(defun zettel-views--build-linked-rows (cid ctx inner-cols mode actions)
  "Assemble Backlink, Mentions, and Related rows for CID from preloaded CTX."
  (let ((on-follow (plist-get actions :on-follow-link))
        (on-link-two (plist-get actions :on-link-two)))
    (delq
     nil
     (append
      (mapcar
       (lambda (bl)
         (let* ((bc (plist-get bl :card))
                (bid (plist-get bc :id)))
           (zettel-views--linked-row
            "← Backlink" (zettel-color :accent mode)
            (plist-get bc :display-title) (plist-get bl :snippet)
            inner-cols mode
            (lambda () (when on-follow (funcall on-follow bid))))))
       (plist-get ctx :backlinks))
      (mapcar
       (lambda (out)
         (let ((oid (plist-get out :id))
               (otitle (plist-get out :display-title))
               (missing-p (plist-get out :missing)))
           (zettel-views--linked-row
            (if missing-p "+ Create" "→ Mentions")
            (zettel-color (if missing-p :warn :ok) mode)
            otitle
            (if missing-p
                "Click to create missing note"
              (or (cdar (plist-get out :excerpt)) "Referenced in this note"))
            inner-cols mode
            (lambda () (when on-follow (funcall on-follow (or oid otitle)))))))
       (plist-get ctx :outgoing))
      (mapcar
       (lambda (rel)
         (let* ((rc (plist-get rel :card))
                (rid (plist-get rc :id))
                (sh (string-join (plist-get rel :shared) " ")))
           (zettel-views--linked-row
            "✦ Related" (zettel-color :ink-2 mode)
            (plist-get rc :display-title) (concat "Shares " sh)
            inner-cols mode
            (lambda () (when on-follow (funcall on-follow rid)))
            "+Link"
            (lambda () (when on-link-two (funcall on-link-two cid rid))))))
       (plist-get ctx :related))))))

;;; ---------------------------------------------------------------------------
;;; Decomposed 5-Way Note Sheet Reader & Inline Editor
;;; ---------------------------------------------------------------------------

(defun zettel-views--peek-nav-cluster (prev-card vis-idx vis-len mode actions)
  "Render left breadcrumb back button or `‹ idx / len ›' stepper in Note Sheet."
  (let ((on-back (plist-get actions :on-step-back))
        (on-adj (plist-get actions :on-adjacent-card)))
    (if prev-card
        (zettel-views-action-pill
         (concat "← " (zettel-views-clip (plist-get prev-card :display-title) 20))
         (zettel-color :pill mode) (zettel-color :ink-2 mode)
         (lambda () (when on-back (funcall on-back)))
         nil (zettel-color :hover mode) 'zettel-btn-step-back)
      (when (> vis-len 1)
        (etaf-node
         'flex (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1)))
         (list
          (zettel-views-action-pill
           "‹" (zettel-color :pill mode) (zettel-color :ink-2 mode)
           (lambda () (when on-adj (funcall on-adj -1)))
           nil (zettel-color :hover mode) 'zettel-btn-prev-card)
          (etaf-node 'box (list :color (zettel-color :ink-3 mode))
                     (list (etaf-node 'text nil
                                      (list (format "%d / %d"
                                                    (1+ (or vis-idx 0))
                                                    vis-len)))))
          (zettel-views-action-pill
           "›" (zettel-color :pill mode) (zettel-color :ink-2 mode)
           (lambda () (when on-adj (funcall on-adj 1)))
           nil (zettel-color :hover mode) 'zettel-btn-next-card)))))))

(defun zettel-views--peek-topbar
    (cid pinned prev-card vis-idx vis-len cols placement mode actions)
  "Render fixed top toolbar of the 5-way Note Sheet."
  (let ((on-pin (plist-get actions :on-toggle-pin)))
    (etaf-node
     'column
     (list :width 'stretch :flex-shrink 0
           :border-bottom (zettel-views-rule :card-border mode))
     (list
      (etaf-node
       'flex
       (list :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :flex-shrink 0
             :gap '((lh 0) (ch 1)))
       (delq
        nil
        (list
         (zettel-views--peek-nav-cluster prev-card vis-idx vis-len mode actions)
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0)) nil)
         (unless (< cols 56)
           (zettel-views-action-pill
            (zettel-views-placement-badge placement)
            (zettel-color :pill mode) (zettel-color :ink-2 mode)
            (plist-get actions :on-cycle-placement)
            nil (zettel-color :hover mode) 'zettel-btn-placement))
         (zettel-views-action-pill
          (if pinned "★ Pinned" "☆ Pin  p")
          (zettel-color (if pinned :accent-soft :pill) mode)
          (zettel-color (if pinned :accent :ink-2) mode)
          (lambda () (when on-pin (funcall on-pin cid)))
          nil (unless pinned (zettel-color :hover mode)) 'zettel-btn-pin)
         (zettel-views-action-pill
          "✕" (zettel-color :pill mode) (zettel-color :ink-2 mode)
          (plist-get actions :on-go-wall)
          nil (zettel-color :hover mode) 'zettel-btn-close-peek))))))))

(defun zettel-views--peek-editor (model cid edit-input-rows mode actions)
  "Render borderless `:variant \\='plain' paper editor inside Note Sheet."
  (let ((capf (plist-get actions :capf))
        (on-save (plist-get actions :on-save-edit))
        (on-cancel (plist-get actions :on-cancel-edit)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 1))
     (list
      (etaf-view
       (etaf-text-input
        :bind (plist-get model :editing-draft)
        :hide-label t :label "Edit Note"
        :rows edit-input-rows :variant 'plain :width 'stretch
        :submit-on-return nil
        :completion-functions (when capf (list capf))
        :on-submit (lambda (txt) (when on-save (funcall on-save cid txt)))
        :on-cancel on-cancel
        :ref 'zettel-edit-input))
      (etaf-node
       'flex
       (list :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 1))
             :border-top (zettel-views-rule :card-border mode))
       (list
        (etaf-node 'box
                   (list :flex-grow 1 :flex-basis '(ch 0)
                         :wrap-mode 'none :overflow 'hidden
                         :color (zettel-color :ink-3 mode))
                   (list (etaf-node 'text nil
                                    (list "Line 1 \"# Title\" sets heading  ·  M-TAB #tags & [[notes]]"))))
        (zettel-views-action-pill
         "Cancel C-c C-k" (zettel-color :pill mode) (zettel-color :ink-2 mode)
         (lambda () (when on-cancel (funcall on-cancel)))
         nil (zettel-color :hover mode) 'zettel-btn-cancel-edit)
        (zettel-views-action-pill
         "Save C-c C-c" (zettel-color :accent mode) (zettel-color :accent-fg mode)
         (lambda () (when on-save (funcall on-save cid)))
         t nil 'zettel-btn-save-edit)))))))

(defun zettel-views--peek-linked-section (linked-rows mode actions)
  "Render Heptabase-style `LINKED NOTES' section at bottom of Note Sheet."
  (etaf-node
   'column
   (list :width 'stretch :item-gap '(lh 0)
         :margin-top '(lh 1) :padding-top '(lh 1)
         :border-top (zettel-views-rule :card-border mode)
         :pane '(:id context :label "Linked Notes"))
   (cons
    (etaf-node 'box
               (list :height '(lh 1) :font-weight 'bold
                     :color (zettel-color :ink-3 mode))
               (list (etaf-node 'text nil
                                (list (format "LINKED NOTES (%d)"
                                              (length linked-rows))))))
    (or linked-rows
        (list
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center
                :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2)))
          (list
           (etaf-node 'box (list :color (zettel-color :ink-3 mode))
                      (list (etaf-node 'text nil (list "No linked notes yet."))))
           (zettel-views-action-pill
            "+ Link Note  L"
            (zettel-color :pill mode) (zettel-color :accent mode)
            (plist-get actions :on-insert-link)
            nil (zettel-color :hover mode) 'zettel-btn-empty-link))))))))

(defun zettel-views--peek-bottom-bar (cid cols compact-bar-p mode actions)
  "Render sticky bottom action bar of the Note Sheet."
  (let ((on-edit (plist-get actions :on-begin-edit))
        (on-move (plist-get actions :on-move-group))
        (on-file (plist-get actions :on-edit-file))
        (on-arch (plist-get actions :on-archive)))
    (etaf-node
     'column
     (list :width 'stretch :flex-shrink 0
           :border-top (zettel-views-rule :card-border mode))
     (list
      (etaf-node
       'flex
       (list :flex-direction 'row :align-items 'center
             :width 'stretch :height '(lh 1) :flex-shrink 0
             :gap '((lh 0) (ch 1)))
       (delq
        nil
        (list
         (zettel-views-action-pill
          (if compact-bar-p "Edit e" "Edit  e")
          (zettel-color :accent-soft mode) (zettel-color :accent mode)
          (lambda () (when on-edit (funcall on-edit cid)))
          t (zettel-color :hover mode) 'zettel-btn-edit)
         (when (>= cols 66)
           (zettel-views-action-pill
            (if compact-bar-p "Move m" "Group  m")
            (zettel-color :pill mode) (zettel-color :ink-2 mode)
            (lambda () (when on-move (funcall on-move cid)))
            nil (zettel-color :hover mode) 'zettel-btn-move-group))
         (zettel-views-action-pill
          (if compact-bar-p "Emacs o" "Open in Emacs  o")
          (zettel-color :pill mode) (zettel-color :ink-1 mode)
          (lambda () (when on-file (funcall on-file cid)))
          nil (zettel-color :hover mode) 'zettel-btn-open-md)
         (zettel-views-action-pill
          (if compact-bar-p "+Link L" "+ Link  L")
          (zettel-color :pill mode) (zettel-color :ink-2 mode)
          (plist-get actions :on-insert-link)
          nil (zettel-color :hover mode) 'zettel-btn-link)
         (zettel-views-action-pill
          (if (< cols 56) "Trash" "Trash  d")
          (zettel-color :pill mode) (zettel-color :danger mode)
          (lambda () (when on-arch (funcall on-arch cid)))
          nil (zettel-color :hover mode) 'zettel-btn-trash)
         (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0)) nil)
         (zettel-views-action-pill
          "Close Esc"
          (zettel-color :pill mode) (zettel-color :ink-1 mode)
          (plist-get actions :on-go-wall)
          t (zettel-color :hover mode) 'zettel-btn-back))))))))

(defun zettel-views--peek-tags-row (cid group tags todo mode actions)
  "Render clickable group, `#tag' pills, `#tag' editor, and checklist badge."
  (let ((on-pick (plist-get actions :on-pick-filter))
        (on-tag (plist-get actions :on-tag-card))
        (on-todo (plist-get actions :on-toggle-checkbox)))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center :flex-wrap 'wrap
           :width 'stretch :padding-top '(lh 0) :gap '((lh 0) (ch 1)))
     (delq
      nil
      (append
       (when todo
         (list (zettel-views-action-pill
                (format "☑ %d/%d  x" (car todo) (cdr todo))
                (zettel-color :accent-soft mode) (zettel-color :accent mode)
                (lambda () (when on-todo (funcall on-todo cid)))
                t (zettel-color :hover mode) 'zettel-peek-todo)))
       (when group
         (list (zettel-views-action-pill
                (concat group "/")
                (zettel-color :pill mode) (zettel-color :ink-2 mode)
                (lambda () (when on-pick
                             (funcall on-pick (zettel-group-scope group))))
                nil (zettel-color :hover mode) 'zettel-peek-group)))
       (mapcar
        (lambda (tg)
          (let ((tag-val tg))
            (zettel-views-action-pill
             tag-val (zettel-color :chip-bg mode) (zettel-color :accent mode)
             (lambda () (when on-pick (funcall on-pick tag-val)))
             nil (zettel-color :hover mode)
             (intern (format "zettel-peek-tag-%s" tag-val)))))
        tags)
       (list (zettel-views-action-pill
              "+ #tag" (zettel-color :pill mode) (zettel-color :ink-3 mode)
              (lambda () (when on-tag (funcall on-tag cid)))
              nil (zettel-color :hover mode) 'zettel-peek-edit-tags)))))))

(defun zettel-views-peek-content (model ctx cols max-rows mode actions)
  "Render fixed top/bottom bars + scrollable paper interior of the note sheet."
  (let* ((card (plist-get ctx :card))
         (cid (plist-get card :id))
         (editing-p (equal (etaf-value (plist-get model :editing-id)) cid))
         (placement (etaf-value (plist-get model :placement)))
         (compact-bar-p (<= cols 72))
         (vpad (if (>= max-rows 20) 1 0))
         (edit-input-rows (max 5 (- max-rows (+ (* 2 vpad) 6))))
         (title (plist-get card :display-title))
         (group (plist-get card :group))
         (tags (plist-get card :tags))
         (todo (plist-get card :todo))
         (body (or (plist-get ctx :body) ""))
         (source (plist-get card :source))
         (prev-id (car (last (etaf-value (plist-get model :trail)))))
         (prev-card (and prev-id (zettel-model-find model prev-id)))
         (vis (zettel-model-visible-cards model))
         (vis-len (length vis))
         (vis-idx (cl-position-if (lambda (c) (equal (plist-get c :id) cid)) vis))
         (inner-cols (max 28 (- cols 6)))
         (linked-rows (zettel-views--build-linked-rows cid ctx inner-cols mode actions))
         (on-jump (plist-get actions :on-jump-source))
         (on-edit (plist-get actions :on-begin-edit)))
    (etaf-node
     'flex
     (list :flex-direction 'column :width 'stretch
           :height (list 'lh max-rows) :box-sizing 'border-box
           :padding (list (list 'lh vpad) '(ch 0))
           :gap '((lh 0) (ch 0))
           :background-color (zettel-color :card mode))
     (delq
      nil
      (list
       (zettel-views--peek-topbar
        cid (plist-get card :pinned) prev-card vis-idx vis-len
        cols placement mode actions)
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       (etaf-node
        'column
        (list :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 4)
              :width 'stretch :overflow 'scroll :item-gap '(lh 0))
        (delq
         nil
         (list
          (etaf-node
           'flex
           (list :flex-direction 'row :align-items 'center
                 :width 'stretch :height '(lh 1) :flex-shrink 0
                 :gap '((lh 0) (ch 2)))
           (list
            (etaf-node 'box
                       (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                             :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                             :font-weight 'bold :color (zettel-color :ink-1 mode))
                       (list (etaf-node 'text nil
                                        (list (zettel-views-clip title (- inner-cols 20))))))
            (etaf-node 'box (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
                       (list (etaf-node 'text nil (list (or (plist-get card :updated) "")))))))
          (unless editing-p
            (zettel-views--peek-tags-row cid group tags todo mode actions))
          (when (and source (not (string-empty-p source)))
            (etaf-node
             'box
             (list :height '(lh 1) :flex-shrink 0 :color (zettel-color :ok mode)
                   :role 'button :tab-index 0 :pointer 'hand
                   :hover-style (list :color (zettel-color :accent mode))
                   :on-press (lambda () (when on-jump (funcall on-jump source))))
             (list (etaf-node 'text nil
                              (list (zettel-views-clip (concat "↗ Source: " source)
                                                       (- inner-cols 4)))))))
          (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
          (if editing-p
              (zettel-views--peek-editor model cid edit-input-rows mode actions)
            (etaf-node
             'column
             (list :ref 'zettel-peek-body :width 'stretch :item-gap '(lh 0)
                   :tab-index -1
                   :on-press (lambda ()
                               (when (and (etaf-event-pointer-p) on-edit)
                                 (funcall on-edit cid))))
             (zettel-views-doc-body
              body mode (plist-get actions :on-follow-link) model card)))
          (unless editing-p
            (zettel-views--peek-linked-section linked-rows mode actions)))))
       (unless editing-p
         (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
       (unless editing-p
         (zettel-views--peek-bottom-bar cid cols compact-bar-p mode actions)))))))

(defun zettel-views--filter-scope-row
    (label scope-val count row-ref cur-scope mode on-pick on-close)
  "Render one selectable scope/tag row inside the Filter Notes dialog."
  (let ((cur (equal cur-scope scope-val)))
    (etaf-node
     'flex
     (append
      (list :ref row-ref
            :flex-direction 'row :align-items 'center
            :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 2))
            :background-color (when cur (zettel-color :accent-soft mode))
            :color (zettel-color (if cur :accent :ink-1) mode)
            :font-weight (if cur 'bold 'normal))
      (if cur
          (list :role 'option :aria-selected t :tab-index 0 :on-press on-close)
        (list :role 'option :tab-index 0 :pointer 'hand
              :hover-style (list :background-color (zettel-color :hover mode))
              :on-press (lambda () (when on-pick (funcall on-pick scope-val))))))
     (list
      (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0))
                 (list (etaf-node 'text nil (list label))))
      (etaf-node 'box (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
                 (list (etaf-node 'text nil (list (format "%d" count)))))))))

(defun zettel-views-tags-modal (model summary placement mode actions)
  "Render the Filter Notes dialog (`t' / `f', and `☰' fallback on narrow frames)."
  (let* ((cur-scope (etaf-value (plist-get model :filter)))
         (groups (plist-get summary :groups))
         (tags (plist-get summary :tags))
         (on-pick (plist-get actions :on-pick-filter))
         (on-new-grp (plist-get actions :on-create-group))
         (on-close (plist-get actions :on-close-tags)))
    (etaf-node
     'etaf-ui-dialog
     (list :open t :title "Filter Notes" :placement placement
           :backdrop-brightness zettel-backdrop-brightness
           :width '(ch 50) :compact t :close-label "Close"
           :on-close on-close)
     (list
      (etaf-node
       'column
       (list :width 'stretch :max-height '(lh 20) :overflow 'scroll :item-gap '(lh 0))
       (append
        (list
         (zettel-views--filter-scope-row
          "All Notes" 'all
          (or (plist-get summary :all-notes) (plist-get summary :total))
          'zettel-filter-all cur-scope mode on-pick on-close)
         (zettel-views--filter-scope-row
          "Pinned" 'pinned (plist-get summary :pinned)
          'zettel-filter-pinned cur-scope mode on-pick on-close)
         (zettel-views--filter-scope-row
          "Ungrouped" 'ungrouped (or (plist-get summary :ungrouped) 0)
          'zettel-filter-ungrouped cur-scope mode on-pick on-close)
         (zettel-views--filter-scope-row
          "Untagged" 'untagged (plist-get summary :untagged)
          'zettel-filter-untagged cur-scope mode on-pick on-close)
         (zettel-views--filter-scope-row
          "Orphans" 'orphans (or (plist-get summary :orphans) 0)
          'zettel-filter-orphans cur-scope mode on-pick on-close)
         (zettel-views--filter-scope-row
          "Trash" 'trash (plist-get summary :trash)
          'zettel-filter-trash cur-scope mode on-pick on-close)
         (etaf-node 'box (list :height '(lh 1)) nil)
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center
                :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 2)))
          (list
           (etaf-node 'box
                      (list :flex-grow 1 :flex-basis '(ch 0)
                            :font-weight 'bold :color (zettel-color :ink-3 mode))
                      (list (etaf-node 'text nil (list "GROUPS"))))
           (etaf-node 'box
                      (list :ref 'zettel-modal-new-group
                            :flex-shrink 0 :color (zettel-color :ink-3 mode)
                            :role 'button :tab-index 0 :pointer 'hand
                            :hover-style (list :color (zettel-color :accent mode))
                            :on-press (lambda ()
                                        (when on-new-grp (funcall on-new-grp))))
                      (list (etaf-node 'text nil (list "+ New group")))))))
        (if (null groups)
            (list (etaf-node 'box
                             (list :padding '((lh 0) (ch 2))
                                   :color (zettel-color :ink-3 mode))
                             (list (etaf-node 'text nil
                                              (list "No groups yet — press m on any note.")))))
          (mapcar
           (lambda (row)
             (let* ((g (plist-get row :group))
                    (cnt (plist-get row :count))
                    (indent (make-string (* (plist-get row :depth) 2) ?\s))
                    (gref (intern (concat "zettel-filter-grp-" g))))
               (zettel-views--filter-scope-row
                (concat indent (plist-get row :name) "/"
                        (if (plist-get row :hidden) "  (hidden in All)" ""))
                (zettel-group-scope g) cnt gref
                cur-scope mode on-pick on-close)))
           groups))
        (list
         (etaf-node 'box (list :height '(lh 1)) nil)
         (etaf-node 'box
                    (list :height '(lh 1) :padding '((lh 0) (ch 2))
                          :font-weight 'bold :color (zettel-color :ink-3 mode))
                    (list (etaf-node 'text nil (list "TAGS")))))
        (if (null tags)
            (list (etaf-node 'box
                             (list :padding '((lh 0) (ch 2))
                                   :color (zettel-color :ink-3 mode))
                             (list (etaf-node 'text nil
                                              (list "No #tags yet — write #topic inside any note.")))))
          (mapcar
           (lambda (row)
             (let* ((tg (plist-get row :tag))
                    (cnt (plist-get row :count))
                    (indent (make-string (* (plist-get row :depth) 2) ?\s))
                    (tref (intern (concat "zettel-filter-tag-" tg))))
               (zettel-views--filter-scope-row
                (concat indent tg) tg cnt tref cur-scope mode on-pick on-close)))
           tags))))))))

(provide 'zettel-views-peek)
;;; zettel-views-peek.el ends here
