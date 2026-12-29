;;; zettel-model.el --- Headless reactive model and link graph for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure headless session model of `zettel':
;;   - `wall': Two-zone (`PINNED' / `OTHERS') 2D Card Wall with reactive
;;     `etaf-computed' visible-card and wall-section projections (zero SQLite
;;     or disk I/O during `:render'), collapsible left `#tag' rail, instant
;;     `#tag' chip filtering, and full-text search.
;;   - `new': Borderless paper `New Note' sheet saving directly onto the Wall.
;;   - `detail': Configurable 5-way Note Sheet (`right', `left', `top',
;;     `bottom', `center') over the gently dimmed Wall, with preloaded linked
;;     context and lossless undo stack.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-store)
(require 'zettel-layout)
(require 'zettel-projection)

(defcustom zettel-sheet-placement 'right
  "Where `zettel' opens the note reader, editor and new-note sheet.
Supports all five generic `etaf-ui-drawer' placements (`right', `left', `top',
`bottom' and `center') without shrinking or reflowing the Card Wall."
  :type '(choice (const :tag "Right edge drawer" right)
                 (const :tag "Left edge drawer" left)
                 (const :tag "Bottom edge sheet" bottom)
                 (const :tag "Top edge sheet" top)
                 (const :tag "Centered floating modal" center))
  :group 'zettel)

(defcustom zettel-backdrop-brightness nil
  "Optional backdrop brightness (0.0 to 1.0) behind `zettel' modal sheets.
When nil, inherits `etaf-ui-modal-backdrop-brightness' (0.86 gentle dim).
Set to `1.0' to disable background dimming completely."
  :type '(choice (const :tag "Inherit `etaf-ui-modal-backdrop-brightness'" nil)
                 number)
  :group 'zettel)

(defcustom zettel-wall-group-by 'none
  "Default spatial section grouping on the `zettel' Card Wall.
`none' renders the compact `PINNED' and `OTHERS' grid; `group' partitions the
wall into collapsible folder-group sections; `tag' partitions by `#tag'.
Can be cycled live inside `*Zettel*' with `G' (`zettel-cycle-group-by')."
  :type '(choice (const :tag "Flat PINNED / OTHERS wall" none)
                 (const :tag "Group wall by folder group" group)
                 (const :tag "Group wall by #tag" tag))
  :group 'zettel)

(defun zettel-model--ensure-body-entry (model id)
  "Return cached `(MTIME . PARSED)' for card ID in MODEL, loading on demand."
  (when id
    (let* ((cache (plist-get model :body-cache))
           (card (zettel-model-find model id))
           (mtime (and card (plist-get card :mtime)))
           (hit (and cache (gethash id cache))))
      (if (and hit (or (null mtime) (eql (car hit) mtime)))
          hit
        (when-let* ((store (plist-get model :store))
                    (full (zettel-store-read-card store id)))
          (let ((entry (cons (or (plist-get full :mtime) mtime)
                             (list :body (or (plist-get full :body) "")
                                   :meta (plist-get full :raw-meta)))))
            (when cache
              (when (> (hash-table-count cache) 512)
                (clrhash cache))
              (puthash id entry cache))
            entry))))))

(defun zettel-model-body (model id)
  "Return Markdown body string of card ID in MODEL, loading on demand."
  (or (plist-get (cdr (zettel-model--ensure-body-entry model id)) :body) ""))

(defun zettel-model--raw-meta (model id)
  "Return YAML frontmatter alist of card ID in MODEL, loading on demand."
  (plist-get (cdr (zettel-model--ensure-body-entry model id)) :meta))

(defun zettel-model--graph (model)
  "Return memoized O(1) graph index plist for MODEL."
  (if-let* ((gref (plist-get model :graph-index)))
      (etaf-value gref)
    (zettel-model--build-graph-index
     (etaf-value (plist-get model :cards))
     (zettel-store-disk-groups (plist-get model :store)))))

(defun zettel-model-find (model id-or-title)
  "Find card plist in MODEL matching ID-OR-TITLE in O(1)."
  (when (and id-or-title (not (string-empty-p (string-trim id-or-title))))
    (let* ((needle (downcase (string-trim id-or-title)))
           (g (zettel-model--graph model)))
      (or (gethash needle (plist-get g :by-id))
          (gethash needle (plist-get g :by-title))
          (gethash needle (plist-get g :by-display))))))

(defun zettel-model--inbound-map (model &optional _cards)
  "Return memoized hash-table mapping target `:id' to referencing cards."
  (plist-get (zettel-model--graph model) :inbound))

(defun zettel-model-card-excerpts (model card max-body-lines card-cols)
  "Return cached wrapped excerpt lines for CARD at MAX-BODY-LINES and CARD-COLS."
  (let* ((cid (plist-get card :id))
         (inner-cols (max 18 (- card-cols 5)))
         (cache (plist-get model :excerpt-cache))
         (key (list cid (plist-get card :mtime) (plist-get card :size)
                    max-body-lines inner-cols)))
    (if (and cache (gethash key cache))
        (gethash key cache)
      (let* ((bcache (plist-get model :body-cache))
             (bentry (and bcache (gethash cid bcache)))
             (body-text (and bentry
                             (eql (car bentry) (plist-get card :mtime))
                             (plist-get (cdr bentry) :body)))
             (res (if (and (stringp body-text) (not (string-empty-p body-text)))
                      (zettel-derive-excerpt body-text max-body-lines inner-cols)
                    (zettel-model--rewrap-excerpt
                     (plist-get card :excerpt) max-body-lines inner-cols))))
        (when cache
          (when (> (hash-table-count cache) 2048)
            (clrhash cache))
          (puthash key res cache))
        res))))

(defun zettel-model-visible-cards (model)
  "Return memoized visible cards on MODEL's Card Wall with zero SQLite calls."
  (if-let* ((vref (plist-get model :visible-cards)))
      (etaf-value vref)
    (zettel-model--compute-visible-cards
     (etaf-value (plist-get model :cards))
     (etaf-value (plist-get model :filter))
     (etaf-value (plist-get model :search)))))

(defun zettel-model-wall-sections (model &optional ncols)
  "Return memoized flat or grouped Card Wall sections for MODEL."
  (let* ((computed-cell (plist-get model :wall-sections))
         (base (and computed-cell (etaf-value computed-cell))))
    (if (and base (or (null ncols) (= (max 1 ncols) (plist-get base :cols))))
        base
      (let* ((cols (max 1 (or ncols 3)))
             (vis (zettel-model-visible-cards model))
             (scope (etaf-value (plist-get model :filter)))
             (gby-ref (plist-get model :group-by))
             (gby (if gby-ref (etaf-value gby-ref) 'none))
             (csec-ref (plist-get model :collapsed-sections))
             (csec (and csec-ref (etaf-value csec-ref)))
             (memo (plist-get model :wall-sections-memo))
             (hit (car memo)))
        (if (and hit
                 (eq (nth 0 hit) vis)
                 (equal (nth 1 hit) scope)
                 (= (nth 2 hit) cols)
                 (eq (nth 3 hit) gby)
                 (equal (nth 4 hit) csec))
            (nth 5 hit)
          (let ((res (zettel-model--compute-wall-sections
                      vis scope cols gby csec)))
            (when memo (setcar memo (list vis scope cols gby csec res)))
            res))))))

(defun zettel-model-tag-tree (model)
  "Return memoized hierarchical `#tag' summary and scope counts for MODEL."
  (plist-get (zettel-model--graph model) :tag-tree))

(defun zettel-model-card-context (model id)
  "Return linked-card context plist (body, backlinks, outgoing, related) for ID."
  (let* ((cards (seq-remove (lambda (c) (plist-get c :archived))
                            (etaf-value (plist-get model :cards))))
         (card (seq-find (lambda (c) (equal (plist-get c :id) id)) cards)))
    (when card
      (let* ((outgoing
              (delq nil
                    (mapcar (lambda (target)
                              (or (zettel-model-find model target)
                                  (list :id nil :display-title target :missing t)))
                            (plist-get card :links))))
             (t1 (string-trim (or (plist-get card :title) "")))
             (title-key (if (string-empty-p t1) (plist-get card :display-title) t1))
             (backlink-cards
              (seq-remove (lambda (c) (plist-get c :archived))
                          (zettel-store-backlinks
                           (plist-get model :store) id title-key)))
             (backlinks
              (mapcar (lambda (src)
                        (list :card src
                              :snippet (zettel-backlink-snippet
                                        (zettel-model-body model (plist-get src :id))
                                        id (plist-get card :title) 100)))
                      backlink-cards))
             (connected-ids
              (append (list id)
                      (delq nil (mapcar (lambda (c) (plist-get c :id)) outgoing))
                      (mapcar (lambda (c) (plist-get c :id)) backlink-cards))))
        (list :card card
              :body (zettel-model-body model id)
              :outgoing outgoing
              :backlinks backlinks
              :related (zettel-model--related-cards
                        cards id (plist-get card :tags) connected-ids))))))

(defun zettel-model--sync-detail-ctx (model &optional target-id)
  "Preload `:detail-ctx' outside `:render' when MODEL is in `detail' view."
  (when-let* ((ctx-ref (plist-get model :detail-ctx)))
    (let ((id (or target-id
                  (and (eq (etaf-value (plist-get model :view)) 'detail)
                       (or (etaf-value (plist-get model :detail-id))
                           (etaf-value (plist-get model :selected-id)))))))
      (etaf-set-value ctx-ref (and id (zettel-model-card-context model id))))))

(defun zettel-create (&rest options)
  "Create a headless `zettel' session from keyword OPTIONS."
  (let* ((dir (plist-get options :directory))
         (seed-mode (if (plist-member options :seed)
                        (if (plist-get options :seed) :seed :no-seed)
                      nil))
         (panel-p (and (plist-get options :panel) t))
         (init-w (or (plist-get options :width) (if panel-p 58 144)))
         (init-h (or (plist-get options :height) (if panel-p 14 34)))
         (sb-init (if (plist-member options :sidebar-open)
                      (and (plist-get options :sidebar-open) t)
                    t))
         (store (zettel-store-open dir seed-mode))
         (cards (zettel-store-list store))
         (cards-ref (etaf-ref cards))
         (groups-rev-ref (etaf-ref 0))
         (filter-ref (etaf-ref 'all))
         (search-ref (etaf-ref ""))
         (group-by-init (let ((g (or (plist-get options :group-by)
                                     zettel-wall-group-by)))
                          (if (memq g '(none group tag)) g 'none)))
         (group-by-ref (etaf-ref group-by-init))
         (collapsed-sec-ref (etaf-ref nil))
         (collapsed-grp-ref (etaf-ref nil))
         (collapsed-tag-ref (etaf-ref nil))
         (width-ref (etaf-ref init-w))
         (width-px-ref (etaf-ref (* init-w 8)))
         (height-ref (etaf-ref init-h))
         (sb-ref (etaf-ref sb-init))
         (graph-ref (etaf-computed
                     (lambda ()
                       (etaf-value groups-rev-ref)
                       (zettel-model--build-graph-index
                        (etaf-value cards-ref)
                        (zettel-store-disk-groups store)))))
         (vis-ref (etaf-computed
                   (lambda ()
                     (zettel-model--compute-visible-cards
                      (etaf-value cards-ref)
                      (etaf-value filter-ref)
                      (etaf-value search-ref)))))
         (sections-ref
          (etaf-computed
           (lambda ()
             (let* ((lay (zettel-compute-layout
                          (etaf-value width-ref) (etaf-value height-ref)
                          (etaf-value width-px-ref) panel-p (etaf-value sb-ref)))
                    (gcols (max 1 (or (plist-get lay :grid-cols) 3))))
               (zettel-model--compute-wall-sections
                (etaf-value vis-ref) (etaf-value filter-ref) gcols
                (etaf-value group-by-ref)
                (etaf-value collapsed-sec-ref))))))
         (first-active (seq-find (lambda (c) (not (plist-get c :archived))) cards))
         (first-id (and first-active (plist-get first-active :id)))
         (bk (plist-get store :rebuild-backup)))
    (list :store store
          :body-cache (make-hash-table :test 'equal)
          :excerpt-cache (make-hash-table :test 'equal)
          :doc-cache (make-hash-table :test 'equal)
          :cards cards-ref
          :disk-groups-rev groups-rev-ref
          :graph-index graph-ref
          :visible-cards vis-ref
          :wall-sections sections-ref
          :wall-sections-memo (list nil)
          :theme-mode (etaf-ref 'auto)
          :width width-ref :width-px width-px-ref :height height-ref
          :panel-p panel-p :sidebar-open sb-ref
          :placement (etaf-ref (or (plist-get options :placement)
                                   zettel-sheet-placement))
          :group-by group-by-ref
          :collapsed-sections collapsed-sec-ref
          :collapsed-groups collapsed-grp-ref
          :collapsed-tags collapsed-tag-ref
          :view (etaf-ref (if panel-p 'new 'wall))
          :return-view (etaf-ref 'wall)
          :filter filter-ref :search search-ref
          :selected-id (etaf-ref first-id)
          :detail-id (etaf-ref first-id)
          :detail-ctx (etaf-ref nil)
          :trail (etaf-ref nil)
          :draft (etaf-ref "")
          :draft-source (etaf-ref (plist-get options :source-context))
          :draft-group (etaf-ref (zettel-normalize-group
                                  (plist-get options :group)))
          :draft-tag (etaf-ref nil)
          :editing-id (etaf-ref nil) :editing-draft (etaf-ref "")
          :overlay (etaf-ref nil)
          :status-msg (etaf-ref
                       (when bk (format "Rebuilt SQLite index (backup: %s)"
                                        (file-name-nondirectory bk))))
          :undo-stack (list nil))))

(defun zettel-destroy (model)
  "Release store resources owned by headless session MODEL."
  (when-let* ((store (plist-get model :store)))
    (zettel-store-close store))
  nil)

(defun zettel-state (model)
  "Return a detached public snapshot plist describing MODEL's current state."
  (let* ((cards (etaf-value (plist-get model :cards)))
         (vis (zettel-model-visible-cards model))
         (summary (zettel-model-tag-tree model)))
    (list :directory (plist-get (plist-get model :store) :root)
          :view (etaf-value (plist-get model :view))
          :placement (etaf-value (plist-get model :placement))
          :group-by (etaf-value (plist-get model :group-by))
          :collapsed-sections (etaf-value (plist-get model :collapsed-sections))
          :sidebar-open (etaf-value (plist-get model :sidebar-open))
          :filter (etaf-value (plist-get model :filter))
          :search (etaf-value (plist-get model :search))
          :selected-id (etaf-value (plist-get model :selected-id))
          :detail-id (etaf-value (plist-get model :detail-id))
          :trail (etaf-value (plist-get model :trail))
          :editing-id (etaf-value (plist-get model :editing-id))
          :total (plist-get summary :total)
          :pinned (plist-get summary :pinned)
          :untagged (plist-get summary :untagged)
          :ungrouped (plist-get summary :ungrouped)
          :trash (plist-get summary :trash)
          :visible-ids (mapcar (lambda (c) (plist-get c :id)) vis)
          :groups (plist-get summary :groups)
          :tags (plist-get summary :tags)
          :cards cards)))

(defun zettel-model--push-undo (model entry)
  "Record undo ENTRY onto MODEL's `:undo-stack'."
  (let ((cell (plist-get model :undo-stack)))
    (setcar cell (cons entry (seq-take (car cell) 30)))))

(defun zettel-model--bump-groups-rev (model)
  "Increment `:disk-groups-rev' so `:graph-index' notices new empty groups."
  (when-let* ((rev (plist-get model :disk-groups-rev)))
    (etaf-set-value rev (1+ (etaf-value rev)))))

(defun zettel-model-ensure-selection (model)
  "Ensure `:selected-id' points to an uncollapsed visible card on Card Wall."
  (let* ((sections (zettel-model-wall-sections model))
         (vrows (plist-get sections :visual-rows))
         (open-cards (if vrows
                         (apply #'append vrows)
                       (zettel-model-visible-cards model)))
         (cur (etaf-value (plist-get model :selected-id))))
    (unless (and cur (seq-some (lambda (c) (equal (plist-get c :id) cur))
                               open-cards))
      (etaf-set-value (plist-get model :selected-id)
                      (and open-cards (plist-get (car open-cards) :id))))))

(defun zettel-model-focused-id (model)
  "Return active card ID for current view (`detail' or `wall') of MODEL."
  (if (eq (etaf-value (plist-get model :view)) 'detail)
      (or (etaf-value (plist-get model :detail-id))
          (etaf-value (plist-get model :selected-id)))
    (etaf-value (plist-get model :selected-id))))

(defun zettel-model-refresh (model)
  "Incrementally sync disk `.md' changes into MODEL and refresh reactive refs."
  (let* ((store (plist-get model :store))
         (cards (zettel-store-sync store)))
    (etaf-batch
     (etaf-set-value (plist-get model :cards) cards)
     (zettel-model--bump-groups-rev model)
     (zettel-model-ensure-selection model)
     (when (eq (etaf-value (plist-get model :view)) 'detail)
       (zettel-model--sync-detail-ctx model)))
    cards))

(defun zettel-model--split-heading (text fallback-title)
  "Extract optional leading `# Heading' from TEXT, returning `(TITLE . BODY)'."
  (let ((trimmed (string-trim (or text ""))))
    (if (string-match "\\`#[ \t]+\\([^\n]+\\)\\(?:\n+\\(\\(?:.\\|\n\\)*\\)\\)?\\'"
                      trimmed)
        (let ((raw-title (match-string 1 trimmed))
              (raw-body (or (match-string 2 trimmed) "")))
          (cons (string-trim raw-title) (string-trim raw-body)))
      (cons (or fallback-title "") trimmed))))

(defun zettel-model-editable-text (model id)
  "Format card ID in MODEL for editing (prepending `# Title' when present)."
  (let* ((card (zettel-model-find model id))
         (title (string-trim (or (plist-get card :title) "")))
         (body (zettel-model-body model id)))
    (if (string-empty-p title)
        body
      (if (string-empty-p body)
          (concat "# " title)
        (concat "# " title "\n\n" body)))))

(defun zettel-model--card-snapshot (model id)
  "Return hydrated card plist with `:body' and `:raw-meta' from RAM or disk."
  (let* ((hit (zettel-model-find model id))
         (cache (plist-get model :body-cache))
         (entry (and id cache (gethash id cache))))
    (if (and hit entry)
        (append (list :body (or (plist-get (cdr entry) :body) "")
                      :raw-meta (plist-get (cdr entry) :meta))
                hit)
      (zettel-store-read-card (plist-get model :store) id))))

(defun zettel-model--upsert-memory-card (model saved body extra-meta)
  "Update SAVED card and BODY in MODEL's memory caches without full DB reload."
  (let* ((id (plist-get saved :id))
         (cache (plist-get model :body-cache))
         (old-cards (etaf-value (plist-get model :cards)))
         (filtered (seq-remove (lambda (c) (equal (plist-get c :id) id))
                               old-cards))
         (next-cards (sort (cons saved filtered) #'zettel-card-less-p)))
    (when cache
      (puthash id (cons (plist-get saved :mtime)
                        (list :meta extra-meta :body (or body "")))
               cache))
    next-cards))

(defun zettel-model--commit-card (model card &optional extra-meta undo-entry msg)
  "Persist CARD (with EXTRA-META) in MODEL in O(1), recording UNDO-ENTRY and MSG."
  (let* ((store (plist-get model :store))
         (body (string-trim-right (or (plist-get card :body) "")))
         (saved (zettel-store-write-card store card extra-meta))
         (cards (zettel-model--upsert-memory-card model saved body extra-meta)))
    (when undo-entry
      (zettel-model--push-undo model undo-entry))
    (etaf-batch
     (etaf-set-value (plist-get model :cards) cards)
     (when (plist-get saved :group)
       (zettel-model--bump-groups-rev model))
     (when msg (etaf-set-value (plist-get model :status-msg) msg))
     (zettel-model-ensure-selection model)
     (when (eq (etaf-value (plist-get model :view)) 'detail)
       (zettel-model--sync-detail-ctx model)))
    saved))

(defun zettel-model-begin-new (model &optional source group tag)
  "Open MODEL's borderless paper `new' composer sheet with active context."
  (let* ((cur-view (etaf-value (plist-get model :view)))
         (scope (etaf-value (plist-get model :filter)))
         (eff-group (cond
                     ((stringp group) (zettel-normalize-group group))
                     ((zettel-group-scope-p scope)
                      (zettel-group-scope-path scope))
                     (t nil)))
         (eff-tag (cond
                   ((and (stringp tag) (string-prefix-p "#" tag)) tag)
                   ((and (stringp scope) (string-prefix-p "#" scope)) scope)
                   (t nil))))
    (etaf-batch
     (unless (eq cur-view 'new)
       (etaf-set-value (plist-get model :return-view) cur-view))
     (when source
       (etaf-set-value (plist-get model :draft-source) source))
     (etaf-set-value (plist-get model :draft-group) eff-group)
     (etaf-set-value (plist-get model :draft-tag) eff-tag)
     (when (eq scope 'trash)
       (etaf-set-value (plist-get model :filter) 'all))
     (etaf-set-value (plist-get model :editing-id) nil)
     (etaf-set-value (plist-get model :overlay) nil)
     (etaf-set-value (plist-get model :view) 'new))))

(defun zettel-model-cancel-new (model)
  "Close the `new' composer sheet and return to previous view."
  (let* ((ret (or (etaf-value (plist-get model :return-view)) 'wall))
         (next-view (if (and (eq ret 'detail)
                             (etaf-value (plist-get model :detail-id)))
                        'detail
                      'wall)))
    (etaf-batch
     (etaf-set-value (plist-get model :draft) "")
     (etaf-set-value (plist-get model :draft-group) nil)
     (etaf-set-value (plist-get model :draft-tag) nil)
     (etaf-set-value (plist-get model :view) next-view)
     (when (eq next-view 'detail)
       (zettel-model--sync-detail-ctx model)))))

(defun zettel-model-add (model text &rest props)
  "Create a new Markdown card from TEXT and PROPS in MODEL and return its ID."
  (let* ((raw (string-trim (or text "")))
         (_ (when (string-empty-p raw) (user-error "Card content is empty")))
         (explicit-title (plist-get props :title))
         (group (zettel-normalize-group (plist-get props :group)))
         (split (if explicit-title
                    (cons explicit-title raw)
                  (zettel-model--split-heading raw "")))
         (id (or (plist-get props :id) (zettel--generate-id)))
         (now (zettel--now-string))
         (card (list :id id :group group
                     :title (car split) :body (cdr split)
                     :source (plist-get props :source)
                     :pinned (and (plist-get props :pinned) t)
                     :archived nil :created now :updated now))
         (msg (if group
                  (format "Saved new note in %s/" group)
                "Saved new note")))
    (zettel-model--commit-card model card nil (list :op 'create :id id) msg)
    (etaf-batch
     (etaf-set-value (plist-get model :selected-id) id)
     (etaf-set-value (plist-get model :detail-id) id)
     (etaf-set-value (plist-get model :draft) "")
     (etaf-set-value (plist-get model :draft-group) nil)
     (etaf-set-value (plist-get model :draft-tag) nil)
     (unless (plist-get model :panel-p)
       (etaf-set-value (plist-get model :view) 'wall)))
    id))

(defun zettel-model-update-body (model id new-text)
  "Update card ID's Markdown body (and optional leading `# Title') in MODEL."
  (let ((prev (zettel-model--card-snapshot model id)))
    (unless prev
      (signal 'zettel-error (list (format "Card not found: %s" id))))
    (let* ((trimmed (string-trim (or new-text "")))
           (has-h1 (string-match-p "\\`#[ \t]+[^\n]+" trimmed))
           (split (if has-h1 (zettel-model--split-heading trimmed "") (cons "" trimmed)))
           (updated (append (list :title (car split) :body (cdr split)
                                  :updated (zettel--now-string))
                            prev)))
      (zettel-model--commit-card
       model updated (plist-get prev :raw-meta)
       (list :op 'snapshot :id id :card prev :meta (plist-get prev :raw-meta))
       "Saved note")
      (etaf-batch
       (etaf-set-value (plist-get model :editing-id) nil)
       (etaf-set-value (plist-get model :editing-draft) "")))))

(defun zettel-model-toggle-pin (model &optional id)
  "Toggle `:pinned' status of card ID (default focused card) in MODEL."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (prev (zettel-model--card-snapshot model cid)))
    (let* ((next-pin (not (plist-get prev :pinned)))
           (updated (append (list :pinned next-pin :updated (zettel--now-string))
                            prev)))
      (zettel-model--commit-card
       model updated (plist-get prev :raw-meta)
       (list :op 'snapshot :id cid :card prev :meta (plist-get prev :raw-meta))
       (if next-pin "Pinned to top" "Unpinned note")))))

(defun zettel-model-open-card (model &optional card-id)
  "Open CARD-ID (default focused card) in MODEL's Note Sheet."
  (when-let* ((cid (or card-id (zettel-model-focused-id model)))
              (card (zettel-model-find model cid))
              (real-id (plist-get card :id))
              (ctx (zettel-model-card-context model real-id)))
    (etaf-batch
     (etaf-set-value (plist-get model :selected-id) real-id)
     (etaf-set-value (plist-get model :detail-id) real-id)
     (etaf-set-value (plist-get model :detail-ctx) ctx)
     (etaf-set-value (plist-get model :trail) nil)
     (etaf-set-value (plist-get model :editing-id) nil)
     (etaf-set-value (plist-get model :overlay) nil)
     (etaf-set-value (plist-get model :view) 'detail))
    real-id))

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

(defun zettel-model-archive (model &optional id)
  "Move card ID to Trash, or delete permanently when already archived."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (store (plist-get model :store))
              (prev (zettel-model--card-snapshot model cid)))
    (if (plist-get prev :archived)
        (progn
          (zettel-store-delete-hard store cid (plist-get prev :relpath))
          (let ((cards (seq-remove (lambda (c) (equal (plist-get c :id) cid))
                                   (etaf-value (plist-get model :cards)))))
            (remhash cid (plist-get model :body-cache))
            (zettel-model--push-undo
             model (list :op 'snapshot :id cid :card prev
                         :meta (plist-get prev :raw-meta)))
            (etaf-batch
             (etaf-set-value (plist-get model :cards) cards)
             (when (equal (etaf-value (plist-get model :detail-id)) cid)
               (etaf-set-value (plist-get model :detail-ctx) nil)
               (etaf-set-value (plist-get model :view) 'wall))
             (etaf-set-value (plist-get model :status-msg) "Permanently deleted note")
             (zettel-model-ensure-selection model))))
      (let ((updated (append (list :archived t :updated (zettel--now-string)) prev)))
        (when (equal (etaf-value (plist-get model :detail-id)) cid)
          (etaf-batch
           (etaf-set-value (plist-get model :detail-ctx) nil)
           (etaf-set-value (plist-get model :view) 'wall)))
        (zettel-model--commit-card
         model updated (plist-get prev :raw-meta)
         (list :op 'snapshot :id cid :card prev :meta (plist-get prev :raw-meta))
         "Moved note to Trash (`u' to undo)")))))

(defun zettel-model-restore (model &optional id)
  "Restore archived card ID from Trash in MODEL."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (prev (zettel-model--card-snapshot model cid)))
    (when (plist-get prev :archived)
      (let ((updated (append (list :archived nil :updated (zettel--now-string)) prev)))
        (zettel-model--commit-card
         model updated (plist-get prev :raw-meta)
         (list :op 'snapshot :id cid :card prev :meta (plist-get prev :raw-meta))
         "Restored note from Trash")))))

(defun zettel-model-undo (model)
  "Undo the most recent card mutation in MODEL."
  (let* ((cell (plist-get model :undo-stack))
         (top (car (car cell))))
    (if (not top)
        (progn (etaf-set-value (plist-get model :status-msg) "Nothing to undo") nil)
      (setcar cell (cdr (car cell)))
      (let ((store (plist-get model :store))
            (op (plist-get top :op))
            (cid (plist-get top :id))
            (next-cards nil))
        (pcase op
          ('create
           (let ((cur (zettel-model-find model cid)))
             (zettel-store-delete-hard store cid (and cur (plist-get cur :relpath)))
             (remhash cid (plist-get model :body-cache))
             (setq next-cards
                   (seq-remove (lambda (c) (equal (plist-get c :id) cid))
                               (etaf-value (plist-get model :cards))))))
          ('move
           (let* ((from-rel (plist-get top :from))
                  (from-grp (zettel-relpath-group from-rel))
                  (moved (zettel-store-move-card store cid from-grp from-rel))
                  (old-cards (etaf-value (plist-get model :cards))))
             (setq next-cards
                   (sort (cons moved
                               (seq-remove (lambda (c)
                                             (equal (plist-get c :id) cid))
                                           old-cards))
                         #'zettel-card-less-p))))
          ('snapshot
           (let* ((snap-card (plist-get top :card))
                  (snap-meta (plist-get top :meta))
                  (saved (zettel-store-write-card store snap-card snap-meta)))
             (setq next-cards
                   (zettel-model--upsert-memory-card
                    model saved (plist-get snap-card :body) snap-meta)))))
        (etaf-batch
         (etaf-set-value (plist-get model :cards) next-cards)
         (etaf-set-value (plist-get model :status-msg) "Undid last change")
         (zettel-model-ensure-selection model)
         (when (eq (etaf-value (plist-get model :view)) 'detail)
           (zettel-model--sync-detail-ctx model)))
        t))))

(defun zettel-model-move-grid (model dx dy ncols)
  "Move `:selected-id' across MODEL's visual `(row, col)' grid by `(DX, DY)'."
  (let* ((sections (zettel-model-wall-sections model ncols))
         (visual-rows (plist-get sections :visual-rows))
         (nrows (length visual-rows)))
    (when (> nrows 0)
      (let* ((cur-id (etaf-value (plist-get model :selected-id)))
             (pos (zettel-model--find-grid-pos visual-rows cur-id))
             (found-r (car pos))
             (found-c (cdr pos))
             (next-card
              (cond
               ((/= dy 0)
                (let* ((nr (min (1- nrows) (max 0 (+ found-r dy))))
                       (target-row (nth nr visual-rows)))
                  (nth (min (1- (length target-row)) found-c) target-row)))
               ((/= dx 0)
                (let* ((flat (apply #'append visual-rows))
                       (flen (length flat))
                       (fidx (or (cl-position-if
                                  (lambda (c) (equal (plist-get c :id) cur-id))
                                  flat)
                                 0)))
                  (nth (min (1- flen) (max 0 (+ fidx dx))) flat)))
               (t (nth found-c (nth found-r visual-rows)))))
             (next-id (and next-card (plist-get next-card :id))))
        (when next-id
          (etaf-set-value (plist-get model :selected-id) next-id))
        next-id))))

(defun zettel-model-create-group (model group &optional focus-p)
  "Create folder GROUP directory in MODEL; focus its scope when FOCUS-P."
  (let* ((store (plist-get model :store))
         (norm (zettel-store-ensure-group store group)))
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

(defun zettel-model-move-group (model &optional id target-group)
  "Move card ID (default focused card) into folder TARGET-GROUP (nil = root)."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (cur (zettel-model-find model cid))
              (store (plist-get model :store)))
    (let* ((old-rel (plist-get cur :relpath))
           (norm (zettel-normalize-group target-group))
           (moved (zettel-store-move-card store cid norm))
           (new-rel (plist-get moved :relpath)))
      (unless (equal old-rel new-rel)
        (let* ((old-cards (etaf-value (plist-get model :cards)))
               (next-cards
                (sort (cons moved
                            (seq-remove (lambda (c)
                                          (equal (plist-get c :id) cid))
                                        old-cards))
                      #'zettel-card-less-p)))
          (zettel-model--push-undo
           model (list :op 'move :id cid :from old-rel :to new-rel))
          (etaf-batch
           (etaf-set-value (plist-get model :cards) next-cards)
           (zettel-model--bump-groups-rev model)
           (etaf-set-value (plist-get model :status-msg)
                           (if norm
                               (format "Moved note to %s/" norm)
                             "Moved note to Ungrouped (root)"))
           (zettel-model-ensure-selection model)
           (when (eq (etaf-value (plist-get model :view)) 'detail)
             (zettel-model--sync-detail-ctx model)))))
      moved)))

(defun zettel-model-cycle-group-by (model)
  "Cycle MODEL Card Wall grouping across `none' -> `group' -> `tag' -> `none'."
  (let* ((cur (etaf-value (plist-get model :group-by)))
         (next (pcase cur
                 ('none 'group)
                 ('group 'tag)
                 (_ 'none)))
         (label (pcase next
                  ('group "Folder")
                  ('tag "#tag")
                  (_ "Off"))))
    (etaf-batch
     (etaf-set-value (plist-get model :group-by) next)
     (zettel-model-ensure-selection model)
     (etaf-set-value (plist-get model :status-msg)
                     (format "Group wall by: %s" label)))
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

(provide 'zettel-model)
;;; zettel-model.el ends here
