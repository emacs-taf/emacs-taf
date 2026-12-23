;;; zettel-views-cards.el --- Paper cards and borderless 5-way note sheet builders -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view builders for `zettel' physical card and sheet surfaces:
;;   - Row-fitted borderless paper cards on a sunken desk mat with mandatory
;;     1-lh empty top and bottom padding rows, 1-click card opening, 1-click
;;     `★/☆' pin toggle, and clickable `#tag' chips.
;;   - Invariant 3px `:border-left' focus stripe (`:accent' when focused,
;;     matching card background when resting so geometry never shifts).
;;   - Seamless borderless paper composer & detail reader (`:variant 'plain' —
;;     zero blue `<textarea>' box-inside-a-box) rendered inside `etaf-ui-drawer'
;;     at any of the five user-configurable placements (`right', `left', `top',
;;     `bottom', `center').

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

(defun zettel-views-rule (role &optional mode)
  "Return a 1px solid Ebox line spec using theme color ROLE."
  (list '(px 1) 'solid (zettel-color role mode)))

(defun zettel-views-focus-stripe (focused-p &optional mode bg-role)
  "Return invariant 3px left stripe: `:accent' when FOCUSED-P, else BG-ROLE."
  (list '(px 3) 'solid
        (zettel-color (if focused-p :accent (or bg-role :card)) mode)))

(defun zettel-views-clip (str max-cols)
  "Clip single-line STR cleanly to MAX-COLS display columns."
  (let ((clean (replace-regexp-in-string "[\r\n]+" " " (or str ""))))
    (truncate-string-to-width clean (max 4 max-cols) 0 nil "…")))

(defun zettel-views-placement-badge (placement)
  "Return equal-width 10-column label describing sheet PLACEMENT."
  (pcase placement
    ('right  "◨ Right  P")
    ('left   "◧ Left   P")
    ('bottom "⬓ Bottom P")
    ('top    "⬒ Top    P")
    (_       "▣ Center P")))

(defun zettel-views-action-pill (label bg fg on-press &optional bold-p hover-bg ref tab-idx)
  "Render a single-line pressable action pill obeying earned hover and a11y."
  (let ((ti (or tab-idx 0)))
    (etaf-node
     'box
     (append
      (when ref (list :ref ref))
      (list :flex-shrink 0 :height '(lh 1)
            :padding '((lh 0) (ch 1))
            :background-color bg
            :color fg
            :font-weight (if bold-p 'bold 'normal))
      (if on-press
          (if hover-bg
              (list :role 'button :tab-index ti :pointer 'hand
                    :hover-style (list :background-color hover-bg)
                    :on-press on-press)
            (list :role 'button :tab-index ti :pointer 'hand
                  :on-press on-press))
        (list :tab-index -1)))
     (list (etaf-node 'text nil (list label))))))

(defun zettel-views-card-excerpts (card body-text max-body-lines card-cols)
  "Derive wrapped excerpt pairs for CARD within MAX-BODY-LINES and CARD-COLS."
  (let ((inner-cols (max 18 (- card-cols 5))))
    (if (and (stringp body-text) (not (string-empty-p body-text)))
        (zettel-derive-excerpt body-text max-body-lines inner-cols)
      (seq-take (plist-get card :excerpt) max-body-lines))))

(defun zettel-views--card-tag-chips (cid tags active-scope max-cols mode actions)
  "Build fitting clickable `#tag' chip nodes for card CID within MAX-COLS."
  (let ((used 0)
        (chips nil)
        (on-pick (plist-get actions :on-pick-filter)))
    (dolist (tg tags)
      (let* ((chip-w (+ (string-width tg) 2))
             (gap-w (if chips 1 0)))
        (when (<= (+ used gap-w chip-w) max-cols)
          (setq used (+ used gap-w chip-w))
          (let ((tag-val tg)
                (active-p (equal active-scope tg))
                (tref (intern (format "zettel-card-tag-%s-%s" cid tg))))
            (push
             (etaf-node
              'box
              (append
               (list :ref tref
                     :flex-shrink 0 :height '(lh 1)
                     :padding '((lh 0) (ch 1))
                     :background-color (zettel-color (if active-p :accent-soft :chip-bg) mode)
                     :color (zettel-color (if active-p :accent :ink-2) mode)
                     :role 'button :tab-index -1)
               (if active-p
                   (list :on-press (lambda ()
                                     (when-let* ((fn (plist-get actions :on-clear-filter)))
                                       (funcall fn))))
                 (list :pointer 'hand
                       :hover-style (list :color (zettel-color :accent mode)
                                          :background-color (zettel-color :hover mode))
                       :on-press (lambda ()
                                   (when on-pick (funcall on-pick tag-val))))))
              (list (etaf-node 'text nil (list tag-val))))
             chips)))))
    (nreverse chips)))

(defun zettel-views-a6-card (card excerpts card-px card-cols row-body-lines
                                  focused-p inbound-cnt active-scope mode actions)
  "Render one row-fitted borderless paper card for the 2D Card Wall.
Row 0 and the final row are guaranteed empty 1-lh padding rows.  Single-clicking
anywhere on the card opens the note sheet immediately (or restores in Trash)."
  (let* ((cid (plist-get card :id))
         (ref (intern (concat "zettel-wall-" cid)))
         (pin-ref (intern (concat "zettel-card-pin-" cid)))
         (explicit-title (string-trim (or (plist-get card :title) "")))
         (untitled-p (string-empty-p explicit-title))
         (title (plist-get card :display-title))
         (pinned (plist-get card :pinned))
         (archived (plist-get card :archived))
         (card-bg-role (if focused-p :card-focus :card))
         (link-cnt (+ (length (plist-get card :links)) (or inbound-cnt 0)))
         (inner-cols (max 18 (- card-cols 5)))
         (title-budget (max 12 (- inner-cols 5)))
         (body-rows (max 2 row-body-lines))
         (card-rows (+ body-rows 6))
         (pad-rows (max 0 (- body-rows (length excerpts))))
         (tags (plist-get card :tags))
         (right-meta
          (cond
           (archived "R Restore")
           ((> link-cnt 0) (format "⇄ %d" link-cnt))
           (t (let ((u (or (plist-get card :updated) "")))
                (if (>= (length u) 10) (substring u 5 10) u)))))
         (tag-budget (max 10 (- inner-cols (string-width right-meta) 2)))
         (tag-chips (and tags
                         (zettel-views--card-tag-chips
                          cid tags active-scope tag-budget mode actions))))
    (etaf-node
     'column
     (list :width (list 'px card-px)
           :height (list 'lh card-rows)
           :flex-shrink 0
           :box-sizing 'border-box
           :overflow 'hidden
           :item-gap '(lh 0)
           :padding '((lh 1) (ch 2))
           :background-color (zettel-color card-bg-role mode)
           :border-left (zettel-views-focus-stripe focused-p mode card-bg-role)
           :ref ref
           :role 'button
           :tab-index 0
           :pointer 'hand
           :on-press (lambda ()
                       (if archived
                           (when-let* ((fn (plist-get actions :on-restore-card)))
                             (funcall fn cid))
                         (when-let* ((fn (plist-get actions :on-open-card)))
                           (funcall fn cid)))))
     (append
      (list
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center
              :width 'stretch :height '(lh 1) :flex-shrink 0
              :gap '((lh 0) (ch 1)))
        (delq
         nil
         (list
          (etaf-node 'box
                     (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                           :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                           :font-weight (if untitled-p 'normal 'bold)
                           :color (zettel-color (if untitled-p :ink-2 :ink-1) mode))
                     (list (etaf-node 'text nil
                                      (list (zettel-views-clip title title-budget)))))
          (unless archived
            (etaf-node
             'box
             (append
              (list :ref pin-ref
                    :flex-shrink 0 :height '(lh 1)
                    :background-color (zettel-color
                                       (if pinned :accent-soft card-bg-role)
                                       mode)
                    :color (zettel-color (if pinned :accent :ink-3) mode)
                    :font-weight 'normal
                    :role 'button :tab-index -1 :pointer 'hand)
              (unless pinned
                (list :hover-style (list :color (zettel-color :accent mode)
                                         :background-color (zettel-color :hover mode))))
              (list :on-press
                    (lambda ()
                      (when-let* ((fn (plist-get actions :on-toggle-pin)))
                        (funcall fn cid)))))
             (list (etaf-node 'text nil (list (if pinned " ★ " " ☆ ")))))))))
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (mapcar
       (lambda (pair)
         (let* ((kind (car pair))
                (row-cap (if (eq kind 'code) (max 8 (- inner-cols 2)) inner-cols))
                (line (zettel-views-clip (cdr pair) row-cap)))
           (etaf-node
            'box
            (list :width 'stretch :height '(lh 1) :flex-shrink 0
                  :wrap-mode 'none :overflow 'hidden
                  :padding (if (eq kind 'code) '((lh 0) (ch 1)) '((lh 0) (ch 0)))
                  :background-color (when (eq kind 'code)
                                      (zettel-color :card-sub mode))
                  :color (pcase kind
                           ('code (zettel-color :accent mode))
                           ('quote (zettel-color :ink-2 mode))
                           (_ (zettel-color :ink-1 mode))))
            (list (etaf-node 'text nil (list line))))))
       excerpts)
      (cl-loop repeat pad-rows
               collect (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
      (list
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       (etaf-node
        'flex
        (list :flex-direction 'row :align-items 'center
              :width 'stretch :height '(lh 1) :flex-shrink 0
              :gap '((lh 0) (ch 1)))
        (list
         (if tag-chips
             (etaf-node
              'flex
              (list :flex-direction 'row :align-items 'center
                    :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                    :height '(lh 1) :overflow 'hidden :gap '((lh 0) (ch 1)))
              tag-chips)
           (etaf-node
            'box
            (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                  :height '(lh 1) :wrap-mode 'none :overflow 'hidden
                  :color (zettel-color :ink-3 mode))
            (list (etaf-node
                   'text nil
                   (list (zettel-views-clip
                          (if (plist-get card :source)
                              (concat "↗ " (plist-get card :source))
                            "Untagged")
                          tag-budget))))))
         (etaf-node 'box
                    (list :flex-shrink 0
                          :color (zettel-color
                                  (if archived :accent :ink-3)
                                  mode))
                    (list (etaf-node 'text nil (list right-meta)))))))))))

(etaf-define-component zettel-card-item
    (&key model card excerpts card-px card-cols row-body-lines
          inbound-cnt active-scope mode actions)
  "Isolated reactive card leaf; moving `:selected-id' dirties only 2 cards."
  :bindings
  ((focused-ref
    (let ((cid (plist-get card :id))
          (sel-ref (plist-get model :selected-id)))
      (etaf-computed (lambda () (equal (etaf-value sel-ref) cid))))))
  :render
  (zettel-views-a6-card
   card excerpts card-px card-cols row-body-lines
   (etaf-value focused-ref) inbound-cnt active-scope mode actions))

(defun zettel-views-new-card-sheet (model cols height-rows mode actions
                                          &optional panel-p)
  "Render the seamless borderless paper New Note sheet (`:variant \\='plain')."
  (let* ((draft-ref (plist-get model :draft))
         (draft-val (or (etaf-value draft-ref) ""))
         (source (etaf-value (plist-get model :draft-source)))
         (placement (etaf-value (plist-get model :placement)))
         (capf (plist-get actions :capf))
         (tags (zettel-extract-tags draft-val))
         (links (zettel-extract-links draft-val))
         (vpad (if (>= height-rows 20) 1 0))
         (chrome-rows (+ (* 2 vpad) (if source 5 4)))
         (input-rows (max 5 (- height-rows chrome-rows)))
         (on-cancel (plist-get actions :on-cancel-new))
         (on-submit (plist-get actions :on-submit-new)))
    (etaf-node
     'flex
     (list :ref 'zettel-composer-card
           :flex-direction 'column
           :width 'stretch
           :height (list 'lh height-rows)
           :box-sizing 'border-box
           :padding (list (list 'lh vpad) (list 'ch (if panel-p 2 0)))
           :gap '((lh 0) (ch 0))
           :background-color (zettel-color :card mode))
     (delq
      nil
      (list
       ;; Clean Top Toolbar with crisp 1px bottom hairline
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
             t nil 'zettel-btn-save-new))))))
       (when (and source (not (string-empty-p source)))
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
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       ;; Borderless White Paper Writing Canvas (ZERO blue <textarea> box!)
       (etaf-node
        'column
        (list :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 4)
              :width 'stretch :overflow 'scroll :item-gap '(lh 0))
        (list
         (etaf-view
          (etaf-text-input
           :bind draft-ref
           :hide-label t
           :label "Note Body"
           :placeholder "# Optional Title on line 1 — write freely on paper with #tags and [[links]]…"
           :rows input-rows
           :variant 'plain
           :width 'stretch
           :submit-on-return nil
           :completion-functions (when capf (list capf))
           :on-submit on-submit
           :on-cancel on-cancel
           :ref 'zettel-new-input))))
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       ;; Subtle Pinned Footer Counter
       (etaf-node
        'column
        (list :width 'stretch :flex-shrink 0
              :border-top (zettel-views-rule :card-border mode))
        (list
         (etaf-node
          'flex
          (list :flex-direction 'row :align-items 'center
                :width 'stretch :height '(lh 1))
          (list
           (etaf-node 'box
                      (list :flex-grow 1 :flex-basis '(ch 0) :overflow 'hidden
                            :wrap-mode 'none :color (zettel-color :ink-3 mode))
                      (list (etaf-node 'text nil
                                       (list (format "%d tags · %d links  ·  M-TAB completes #tags & [[notes]]"
                                                     (length tags)
                                                     (length links)))))))))))))))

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
             (rewritten (zettel-rewrite-wikilinks cleaned))
             (parsed (condition-case nil
                         (etaf-doc-markdown-parse rewritten)
                       (error nil)))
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
         (env (list :palette (zettel-doc-palette mode)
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
    (or (and blocks (etaf-doc-markdown-view-blocks blocks env))
        (list (etaf-node 'box
                         (list :color (zettel-color :ink-3 mode))
                         (list (etaf-node 'text nil
                                          (list "(Empty note — click here or press e to write)"))))))))

(defun zettel-views--linked-row (badge badge-color title snippet cols mode
                                       on-open &optional action-label on-action)
  "Render a compact 1-line Heptabase-style `LINKED NOTES' row inside the sheet."
  (let* ((title-budget (max 14 (min 34 (/ (- cols 16) 2))))
         (snip-budget (max 10 (- cols title-budget 18
                                 (if action-label (+ 3 (string-width action-label)) 0)))))
    (etaf-node
     'flex
     (list :flex-direction 'row :align-items 'center
           :width 'stretch :height '(lh 1) :flex-shrink 0
           :padding '((lh 0) (ch 1))
           :gap '((lh 0) (ch 1))
           :background-color (zettel-color :card-sub mode))
     (delq
      nil
      (list
       (etaf-node 'box
                  (list :width '(ch 11) :flex-shrink 0 :color badge-color)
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
                        :text-align 'right
                        :color (zettel-color :ink-3 mode))
                  (list (etaf-node 'text nil
                                   (list (zettel-views-clip (or snippet "") snip-budget)))))
       (when (and action-label on-action)
         (etaf-node 'box
                    (list :flex-shrink 0 :color (zettel-color :ok mode)
                          :role 'button :tab-index 0 :pointer 'hand
                          :hover-style (list :color (zettel-color :accent mode))
                          :on-press on-action)
                    (list (etaf-node 'text nil (list action-label))))))))))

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
         (pinned (plist-get card :pinned))
         (tags (plist-get card :tags))
         (body (zettel-model-body model cid))
         (source (plist-get card :source))
         (trail (etaf-value (plist-get model :trail)))
         (prev-id (car (last trail)))
         (prev-card (and prev-id (zettel-model-find model prev-id)))
         (vis (zettel-model-visible-cards model))
         (vis-len (length vis))
         (vis-idx (cl-position-if (lambda (c) (equal (plist-get c :id) cid)) vis))
         (capf (plist-get actions :capf))
         (inner-cols (max 28 (- cols 6)))
         (backlinks (plist-get ctx :backlinks))
         (outgoing (plist-get ctx :outgoing))
         (related (plist-get ctx :related))
         (linked-rows
          (delq
           nil
           (append
            (mapcar
             (lambda (bl)
               (let* ((bc (plist-get bl :card))
                      (bid (plist-get bc :id)))
                 (zettel-views--linked-row
                  "← Backlink" (zettel-color :accent mode)
                  (plist-get bc :display-title)
                  (plist-get bl :snippet)
                  inner-cols mode
                  (lambda ()
                    (when-let* ((fn (plist-get actions :on-follow-link)))
                      (funcall fn bid))))))
             backlinks)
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
                  (lambda ()
                    (when-let* ((fn (plist-get actions :on-follow-link)))
                      (funcall fn (or oid otitle)))))))
             outgoing)
            (mapcar
             (lambda (rel)
               (let* ((rc (plist-get rel :card))
                      (rid (plist-get rc :id))
                      (sh (string-join (plist-get rel :shared) " ")))
                 (zettel-views--linked-row
                  "✦ Related" (zettel-color :ink-2 mode)
                  (plist-get rc :display-title)
                  (concat "Shares " sh)
                  inner-cols mode
                  (lambda ()
                    (when-let* ((fn (plist-get actions :on-follow-link)))
                      (funcall fn rid)))
                  "+Link"
                  (lambda ()
                    (when-let* ((fn (plist-get actions :on-link-two)))
                      (funcall fn cid rid))))))
             related)))))
    (etaf-node
     'flex
     (list :flex-direction 'column
           :width 'stretch
           :height (list 'lh max-rows)
           :box-sizing 'border-box
           :padding (list (list 'lh vpad) '(ch 0))
           :gap '((lh 0) (ch 0))
           :background-color (zettel-color :card mode))
     (delq
      nil
      (list
       ;; Sheet Top Toolbar: ← Back Trail (or ‹ 1/10 ›) + Placement Pill + ★ Pin + ✕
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
            (if prev-card
                (zettel-views-action-pill
                 (concat "← " (zettel-views-clip (plist-get prev-card :display-title) 20))
                 (zettel-color :pill mode) (zettel-color :ink-2 mode)
                 (lambda ()
                   (when-let* ((fn (plist-get actions :on-step-back)))
                     (funcall fn)))
                 nil (zettel-color :hover mode) 'zettel-btn-step-back)
              (when (> vis-len 1)
                (etaf-node
                 'flex
                 (list :flex-direction 'row :align-items 'center :gap '((lh 0) (ch 1)))
                 (list
                  (zettel-views-action-pill
                   "‹" (zettel-color :pill mode) (zettel-color :ink-2 mode)
                   (lambda ()
                     (when-let* ((fn (plist-get actions :on-adjacent-card)))
                       (funcall fn -1)))
                   nil (zettel-color :hover mode) 'zettel-btn-prev-card)
                  (etaf-node 'box
                             (list :color (zettel-color :ink-3 mode))
                             (list (etaf-node 'text nil
                                              (list (format "%d / %d"
                                                            (1+ (or vis-idx 0))
                                                            vis-len)))))
                  (zettel-views-action-pill
                   "›" (zettel-color :pill mode) (zettel-color :ink-2 mode)
                   (lambda ()
                     (when-let* ((fn (plist-get actions :on-adjacent-card)))
                       (funcall fn 1)))
                   nil (zettel-color :hover mode) 'zettel-btn-next-card)))))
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
             (lambda ()
               (when-let* ((fn (plist-get actions :on-toggle-pin)))
                 (funcall fn cid)))
             nil (unless pinned (zettel-color :hover mode)) 'zettel-btn-pin)
            (zettel-views-action-pill
             "✕" (zettel-color :pill mode) (zettel-color :ink-2 mode)
             (plist-get actions :on-go-wall)
             nil (zettel-color :hover mode) 'zettel-btn-close-peek))))))
       (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
       ;; Flex-growing Scrollable Paper Interior
       (etaf-node
        'column
        (list :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 4)
              :width 'stretch
              :overflow 'scroll
              :item-gap '(lh 0))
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
            (etaf-node 'box
                       (list :flex-shrink 0 :color (zettel-color :ink-3 mode))
                       (list (etaf-node 'text nil
                                        (list (or (plist-get card :updated) "")))))))
          (when (and (not editing-p) tags)
            (etaf-node
             'flex
             (list :flex-direction 'row :align-items 'center :flex-wrap 'wrap
                   :width 'stretch :padding-top '(lh 0) :gap '((lh 0) (ch 1)))
             (mapcar
              (lambda (tg)
                (let ((tag-val tg))
                  (zettel-views-action-pill
                   tag-val
                   (zettel-color :chip-bg mode)
                   (zettel-color :accent mode)
                   (lambda ()
                     (when-let* ((fn (plist-get actions :on-pick-filter)))
                       (funcall fn tag-val)))
                   nil (zettel-color :hover mode)
                   (intern (format "zettel-peek-tag-%s" tag-val)))))
              tags)))
          (when (and source (not (string-empty-p source)))
            (etaf-node
             'flex
             (list :flex-direction 'row :align-items 'center
                   :width 'stretch :height '(lh 1) :flex-shrink 0)
             (list
              (etaf-node 'box
                         (list :color (zettel-color :ok mode)
                               :role 'button :tab-index 0 :pointer 'hand
                               :hover-style (list :color (zettel-color :accent mode))
                               :on-press (lambda ()
                                           (when-let* ((fn (plist-get actions :on-jump-source)))
                                             (funcall fn source))))
                         (list (etaf-node 'text nil
                                          (list (zettel-views-clip
                                                 (concat "↗ Source: " source)
                                                 (- inner-cols 4)))))))))
          (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil)
          ;; Body: Rich Markdown reader OR borderless `:variant 'plain' paper editor
          (if editing-p
              (etaf-node
               'column
               (list :width 'stretch :item-gap '(lh 1))
               (list
                (etaf-view
                 (etaf-text-input
                  :bind (plist-get model :editing-draft)
                  :hide-label t
                  :label "Edit Note"
                  :rows edit-input-rows
                  :variant 'plain
                  :width 'stretch
                  :submit-on-return nil
                  :completion-functions (when capf (list capf))
                  :on-submit (lambda (txt)
                               (when-let* ((fn (plist-get actions :on-save-edit)))
                                 (funcall fn cid txt)))
                  :on-cancel (plist-get actions :on-cancel-edit)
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
                   (lambda ()
                     (when-let* ((fn (plist-get actions :on-cancel-edit)))
                       (funcall fn)))
                   nil (zettel-color :hover mode) 'zettel-btn-cancel-edit)
                  (zettel-views-action-pill
                   "Save C-c C-c" (zettel-color :accent mode) (zettel-color :accent-fg mode)
                   (lambda ()
                     (when-let* ((fn (plist-get actions :on-save-edit)))
                       (funcall fn cid)))
                   t nil 'zettel-btn-save-edit)))))
            (etaf-node
             'column
             (list :ref 'zettel-peek-body
                   :width 'stretch :item-gap '(lh 0)
                   :tab-index -1
                   :on-press (lambda ()
                               (when (etaf-event-pointer-p)
                                 (when-let* ((fn (plist-get actions :on-begin-edit)))
                                   (funcall fn cid)))))
             (zettel-views-doc-body body mode (plist-get actions :on-follow-link)
                                    model card)))
          ;; Compact Heptabase-style LINKED NOTES section
          (unless editing-p
            (etaf-node
             'column
             (list :width 'stretch :item-gap '(lh 0)
                   :margin-top '(lh 1)
                   :padding-top '(lh 1)
                   :border-top (zettel-views-rule :card-border mode)
                   :pane '(:id context :label "Linked Notes"))
             (append
              (list
               (etaf-node 'box
                          (list :height '(lh 1) :font-weight 'bold
                                :color (zettel-color :ink-3 mode))
                          (list (etaf-node 'text nil
                                           (list (format "LINKED NOTES (%d)"
                                                         (length linked-rows)))))))
              (if linked-rows
                  (cl-loop for row in linked-rows
                           append (list row))
                (list
                 (etaf-node
                  'flex
                  (list :flex-direction 'row :align-items 'center
                        :width 'stretch :height '(lh 1) :gap '((lh 0) (ch 2)))
                  (list
                   (etaf-node 'box
                              (list :color (zettel-color :ink-3 mode))
                              (list (etaf-node 'text nil (list "No linked notes yet."))))
                   (zettel-views-action-pill
                    "+ Link Note  L"
                    (zettel-color :pill mode) (zettel-color :accent mode)
                    (plist-get actions :on-insert-link)
                    nil (zettel-color :hover mode)
                    'zettel-btn-empty-link)))))))))))
       ;; Sticky Bottom Action Bar pinned to bottom of sheet
       (unless editing-p
         (etaf-node 'box (list :height '(lh 1) :flex-shrink 0) nil))
       (unless editing-p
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
            (list
             (zettel-views-action-pill
              (if compact-bar-p "Edit e" "Edit  e")
              (zettel-color :accent-soft mode) (zettel-color :accent mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-begin-edit)))
                  (funcall fn cid)))
              t (zettel-color :hover mode) 'zettel-btn-edit)
             (zettel-views-action-pill
              (if compact-bar-p "Emacs o" "Open in Emacs  o")
              (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-edit-file)))
                  (funcall fn cid)))
              nil (zettel-color :hover mode) 'zettel-btn-open-md)
             (zettel-views-action-pill
              (if compact-bar-p "+Link L" "+ Link  L")
              (zettel-color :pill mode) (zettel-color :ink-2 mode)
              (plist-get actions :on-insert-link)
              nil (zettel-color :hover mode) 'zettel-btn-link)
             (zettel-views-action-pill
              (if (< cols 56) "Trash" "Trash  d")
              (zettel-color :pill mode) (zettel-color :danger mode)
              (lambda ()
                (when-let* ((fn (plist-get actions :on-archive)))
                  (funcall fn cid)))
              nil (zettel-color :hover mode) 'zettel-btn-trash)
             (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0)) nil)
             (zettel-views-action-pill
              "Close Esc"
              (zettel-color :pill mode) (zettel-color :ink-1 mode)
              (plist-get actions :on-go-wall)
              t (zettel-color :hover mode) 'zettel-btn-back)))))))))))

(provide 'zettel-views-cards)
;;; zettel-views-cards.el ends here
