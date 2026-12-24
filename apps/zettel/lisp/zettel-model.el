;;; zettel-model.el --- Headless reactive model and link graph for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure headless session model of `zettel':
;;   - `wall': Two-zone (`PINNED' / `OTHERS') 2D Card Wall with collapsible left
;;     `#tag' rail, instant `#tag' chip filtering, and full-text search.
;;   - `new': Borderless paper `New Note' sheet saving directly onto the Wall.
;;   - `detail': Configurable 5-way Note Sheet (`right', `left', `top',
;;     `bottom', `center') over the gently dimmed Wall, with borderless editing,
;;     clickable `[[wiki-links]]', and Heptabase-style backlinks.
;;   - Lossless undo stack across create, edit, pin, link, archive and restore.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'zettel-theme)
(require 'zettel-parse)
(require 'zettel-store)
(require 'zettel-layout)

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

(defun zettel-model--build-graph-index (cards)
  "Build O(N) lookup, inbound backlink map and `#tag' summary for CARDS."
  (let ((by-id (make-hash-table :test 'equal))
        (by-title (make-hash-table :test 'equal))
        (by-display (make-hash-table :test 'equal))
        (inbound (make-hash-table :test 'equal))
        (counts (make-hash-table :test 'equal))
        (all-tags nil)
        (total 0)
        (pinned 0)
        (untagged 0)
        (trash 0))
    (dolist (c cards)
      (let* ((id (plist-get c :id))
             (t1 (plist-get c :title))
             (dt (plist-get c :display-title)))
        (when id
          (puthash (downcase id) c by-id))
        (when (and (stringp t1) (not (string-empty-p (string-trim t1))))
          (let ((k (downcase (string-trim t1))))
            (unless (gethash k by-title)
              (puthash k c by-title))))
        (when (and (stringp dt) (not (string-empty-p dt)))
          (let ((k (downcase dt)))
            (unless (gethash k by-display)
              (puthash k c by-display))))
        (if (plist-get c :archived)
            (setq trash (1+ trash))
          (setq total (1+ total))
          (when (plist-get c :pinned)
            (setq pinned (1+ pinned)))
          (if (null (plist-get c :tags))
              (setq untagged (1+ untagged))
            (let ((seen-anc nil))
              (dolist (tg (plist-get c :tags))
                (dolist (anc (zettel-tag-ancestors tg))
                  (unless (member anc seen-anc)
                    (push anc seen-anc)
                    (unless (gethash anc counts)
                      (push anc all-tags))
                    (puthash anc (1+ (gethash anc counts 0)) counts)))))))))
    (dolist (src cards)
      (unless (plist-get src :archived)
        (let ((src-id (plist-get src :id))
              (seen-dst nil))
          (dolist (raw-target (plist-get src :links))
            (when (and raw-target (not (string-empty-p (string-trim raw-target))))
              (let* ((needle (downcase (string-trim raw-target)))
                     (dst (or (gethash needle by-id)
                              (gethash needle by-title)
                              (gethash needle by-display)))
                     (dst-id (and dst (plist-get dst :id))))
                (when (and dst-id
                           (not (equal src-id dst-id))
                           (not (plist-get dst :archived))
                           (not (member dst-id seen-dst)))
                  (push dst-id seen-dst)
                  (puthash dst-id (cons src (gethash dst-id inbound)) inbound))))))))
    (let ((sorted (sort all-tags #'string<)))
      (list :by-id by-id
            :by-title by-title
            :by-display by-display
            :inbound inbound
            :tag-tree
            (list :total total
                  :pinned pinned
                  :untagged untagged
                  :trash trash
                  :tags (mapcar
                         (lambda (tg)
                           (let ((depth (1- (length (split-string
                                                     (string-remove-prefix "#" tg)
                                                     "/" t)))))
                             (list :tag tg
                                   :count (gethash tg counts 0)
                                   :depth depth)))
                         sorted))))))

(defun zettel-model--graph (model)
  "Return memoized O(1) graph index plist for MODEL."
  (if-let* ((gref (plist-get model :graph-index)))
      (etaf-value gref)
    (zettel-model--build-graph-index
     (etaf-value (plist-get model :cards)))))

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

(defun zettel-model--rewrap-excerpt (excerpt max-lines inner-cols)
  "Re-wrap SQLite EXCERPT `(KIND . LINE)' pairs to MAX-LINES x INNER-COLS."
  (let ((merged nil)
        (out nil)
        (overflow nil))
    (dolist (pair excerpt)
      (let ((k (car pair))
            (txt (cdr pair))
            (prev (car merged)))
        (if (and prev (eq (car prev) k) (memq k '(text quote))
                 (not (string-prefix-p "· " txt)))
            (setcdr prev (concat (cdr prev) " " (string-trim-left txt)))
          (push (cons k txt) merged))))
    (catch 'done
      (dolist (seg (nreverse merged))
        (let* ((k (car seg))
               (txt (cdr seg))
               (lines
                (pcase k
                  ('code (list (truncate-string-to-width
                                txt (max 8 (- inner-cols 2)) 0 nil "…")))
                  ('quote (zettel-wrap-line txt inner-cols "" " "))
                  (_ (if (string-prefix-p "· " txt)
                         (zettel-wrap-line (substring txt 2) inner-cols "· " "  ")
                       (zettel-wrap-line txt inner-cols))))))
          (dolist (ln lines)
            (if (>= (length out) max-lines)
                (progn (setq overflow t) (throw 'done nil))
              (push (cons k ln) out))))))
    (when (and overflow out)
      (setcdr (car out) (zettel--append-ellipsis (cdar out) inner-cols)))
    (nreverse out)))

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

(defun zettel-model--card-in-scope-p (card scope)
  "Return non-nil when CARD belongs to active filter SCOPE."
  (if (eq scope 'trash)
      (plist-get card :archived)
    (and (not (plist-get card :archived))
         (pcase scope
           ((or 'nil 'all) t)
           ('pinned (plist-get card :pinned))
           ('untagged (null (plist-get card :tags)))
           ((pred stringp)
            (let ((prefix (concat scope "/")))
              (seq-some (lambda (tg)
                          (or (equal tg scope)
                              (string-prefix-p prefix tg)))
                        (plist-get card :tags))))
           (_ t)))))

(defun zettel-model-visible-cards (model)
  "Return filtered list of cards currently visible on the Card Wall of MODEL.
Uses SQLite FTS5 (`zettel-store-search') for text queries and the indexed
`card_tags' table (`zettel-store-cards-by-tag') for `#tag' scopes."
  (let* ((cards (etaf-value (plist-get model :cards)))
         (store (plist-get model :store))
         (scope (etaf-value (plist-get model :filter)))
         (query (string-trim (or (etaf-value (plist-get model :search)) "")))
         (candidates
          (cond
           ((not (string-empty-p query))
            (zettel-store-search store query 500))
           ((stringp scope)
            (zettel-store-cards-by-tag store scope))
           (t cards))))
    (seq-filter (lambda (c) (zettel-model--card-in-scope-p c scope))
                candidates)))

(defun zettel-model--partition-rows (items ncols)
  "Group ITEMS into horizontal rows of up to NCOLS items each."
  (let ((cols (max 1 (or ncols 1)))
        (rows nil)
        (cur nil)
        (k 0))
    (dolist (it items)
      (push it cur)
      (setq k (1+ k))
      (when (= k cols)
        (push (nreverse cur) rows)
        (setq cur nil k 0)))
    (when cur
      (push (nreverse cur) rows))
    (nreverse rows)))

(defun zettel-model-wall-sections (model &optional ncols)
  "Partition visible cards of MODEL into Google Keep `PINNED' and `OTHERS' rows.
Returns plist `(:vis LIST :two-zone-p BOOL :pinned LIST :others LIST
:pinned-rows ROWS :other-rows ROWS :visual-rows ROWS)'."
  (let* ((cols (max 1 (or ncols 3)))
         (scope (etaf-value (plist-get model :filter)))
         (vis (zettel-model-visible-cards model))
         (split-zones-p (not (memq scope '(pinned trash))))
         (pinned (when split-zones-p
                   (seq-filter (lambda (c) (plist-get c :pinned)) vis)))
         (others (if split-zones-p
                     (seq-remove (lambda (c) (plist-get c :pinned)) vis)
                   vis))
         (two-zone-p (and split-zones-p (not (null pinned)) (not (null others))))
         (pinned-rows (when pinned
                        (zettel-model--partition-rows pinned cols)))
         (other-rows (when others
                       (zettel-model--partition-rows others cols))))
    (list :vis vis
          :two-zone-p two-zone-p
          :pinned pinned
          :others others
          :pinned-rows pinned-rows
          :other-rows other-rows
          :visual-rows (append pinned-rows other-rows))))

(defun zettel-model-tag-tree (model)
  "Return memoized hierarchical `#tag' summary and scope counts for MODEL."
  (plist-get (zettel-model--graph model) :tag-tree))

(defun zettel-model-card-context (model id)
  "Return linked-card context plist (backlinks, outgoing links, related) for ID."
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
             (title-key (let ((t1 (string-trim (or (plist-get card :title) ""))))
                          (if (string-empty-p t1)
                              (plist-get card :display-title)
                            t1)))
             (backlink-cards
              (seq-remove (lambda (c) (plist-get c :archived))
                          (zettel-store-backlinks
                           (plist-get model :store) id title-key)))
             (backlinks
              (mapcar (lambda (src)
                        (let ((snip (zettel-backlink-snippet
                                     (zettel-model-body model (plist-get src :id))
                                     id (plist-get card :title) 100)))
                          (list :card src :snippet snip)))
                      backlink-cards))
             (my-tags (plist-get card :tags))
             (connected-ids
              (append (list id)
                      (delq nil (mapcar (lambda (c) (plist-get c :id)) outgoing))
                      (mapcar (lambda (c) (plist-get c :id)) backlink-cards)))
             (related
              (when my-tags
                (let ((scored nil))
                  (dolist (other cards)
                    (let ((oid (plist-get other :id)))
                      (unless (member oid connected-ids)
                        (let ((shared (cl-intersection my-tags
                                                       (plist-get other :tags)
                                                       :test #'equal)))
                          (when shared
                            (push (list :card other
                                        :shared shared
                                        :score (length shared))
                                  scored))))))
                  (seq-take
                   (sort scored (lambda (a b)
                                  (> (plist-get a :score) (plist-get b :score))))
                   3)))))
        (list :card card
              :outgoing outgoing
              :backlinks backlinks
              :related related)))))

(defun zettel-create (&rest options)
  "Create a headless `zettel' session from keyword OPTIONS."
  (let* ((dir (plist-get options :directory))
         (seed-p (plist-member options :seed))
         (seed-mode (if seed-p
                        (if (plist-get options :seed) :seed :no-seed)
                      nil))
         (panel-p (and (plist-get options :panel) t))
         (src-ctx (plist-get options :source-context))
         (store (zettel-store-open dir seed-mode))
         (body-cache (make-hash-table :test 'equal))
         (cards (zettel-store-list store))
         (cards-ref (etaf-ref cards))
         (graph-ref (etaf-computed
                     (lambda ()
                       (zettel-model--build-graph-index (etaf-value cards-ref)))))
         (first-active (seq-find (lambda (c) (not (plist-get c :archived))) cards))
         (first-id (and first-active (plist-get first-active :id))))
    (list :store store
          :body-cache body-cache
          :excerpt-cache (make-hash-table :test 'equal)
          :doc-cache (make-hash-table :test 'equal)
          :cards cards-ref
          :graph-index graph-ref
          :theme-mode (etaf-ref 'auto)
          :width (etaf-ref (or (plist-get options :width) (if panel-p 58 144)))
          :width-px (etaf-ref (* (or (plist-get options :width)
                                     (if panel-p 58 144))
                                 8))
          :height (etaf-ref (or (plist-get options :height) (if panel-p 14 34)))
          :panel-p panel-p
          :sidebar-open (etaf-ref (if (plist-member options :sidebar-open)
                                      (and (plist-get options :sidebar-open) t)
                                    t))
          :placement (etaf-ref (or (plist-get options :placement)
                                   zettel-sheet-placement))
          :view (etaf-ref (if panel-p 'new 'wall))
          :return-view (etaf-ref 'wall)
          :filter (etaf-ref 'all)
          :search (etaf-ref "")
          :selected-id (etaf-ref first-id)
          :detail-id (etaf-ref first-id)
          :trail (etaf-ref nil)
          :draft (etaf-ref "")
          :draft-source (etaf-ref src-ctx)
          :editing-id (etaf-ref nil)
          :editing-draft (etaf-ref "")
          :overlay (etaf-ref nil)
          :status-msg (etaf-ref
                       (when-let* ((bk (plist-get store :rebuild-backup)))
                         (format "Rebuilt SQLite index (backup: %s)"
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
          :trash (plist-get summary :trash)
          :visible-ids (mapcar (lambda (c) (plist-get c :id)) vis)
          :tags (plist-get summary :tags)
          :cards cards)))

(defun zettel-model--push-undo (model entry)
  "Record undo ENTRY onto MODEL's `:undo-stack'."
  (let ((cell (plist-get model :undo-stack)))
    (setcar cell (cons entry (seq-take (car cell) 30)))))

(defun zettel-model-ensure-selection (model)
  "Ensure `:selected-id' points to a visible card on MODEL's Card Wall."
  (let* ((vis (zettel-model-visible-cards model))
         (cur (etaf-value (plist-get model :selected-id))))
    (unless (and cur (seq-some (lambda (c) (equal (plist-get c :id) cur)) vis))
      (etaf-set-value (plist-get model :selected-id)
                      (and vis (plist-get (car vis) :id))))))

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
     (zettel-model-ensure-selection model))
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
     (when msg
       (etaf-set-value (plist-get model :status-msg) msg))
     (zettel-model-ensure-selection model))
    saved))

(defun zettel-model-begin-new (model &optional source)
  "Open MODEL's borderless paper `new' composer sheet."
  (let ((cur-view (etaf-value (plist-get model :view))))
    (etaf-batch
     (unless (eq cur-view 'new)
       (etaf-set-value (plist-get model :return-view) cur-view))
     (when source
       (etaf-set-value (plist-get model :draft-source) source))
     (when (eq (etaf-value (plist-get model :filter)) 'trash)
       (etaf-set-value (plist-get model :filter) 'all))
     (etaf-set-value (plist-get model :editing-id) nil)
     (etaf-set-value (plist-get model :overlay) nil)
     (etaf-set-value (plist-get model :view) 'new))))

(defun zettel-model-cancel-new (model)
  "Close the `new' composer sheet and return to previous view."
  (let ((ret (or (etaf-value (plist-get model :return-view)) 'wall)))
    (etaf-batch
     (etaf-set-value (plist-get model :draft) "")
     (etaf-set-value (plist-get model :view)
                     (if (and (eq ret 'detail)
                              (etaf-value (plist-get model :detail-id)))
                         'detail
                       'wall)))))

(defun zettel-model-add (model text &rest props)
  "Create a new Markdown card from TEXT and PROPS in MODEL and return its ID."
  (let* ((raw (string-trim (or text "")))
         (_ (when (string-empty-p raw)
              (user-error "Card content is empty")))
         (explicit-title (plist-get props :title))
         (split (if explicit-title
                    (cons explicit-title raw)
                  (zettel-model--split-heading raw "")))
         (id (or (plist-get props :id) (zettel--generate-id)))
         (now (zettel--now-string))
         (card (list :id id
                     :title (car split)
                     :body (cdr split)
                     :source (plist-get props :source)
                     :pinned (and (plist-get props :pinned) t)
                     :archived nil
                     :created now
                     :updated now)))
    (zettel-model--commit-card
     model card nil
     (list :op 'create :id id)
     "Saved new note")
    (etaf-batch
     (etaf-set-value (plist-get model :selected-id) id)
     (etaf-set-value (plist-get model :detail-id) id)
     (etaf-set-value (plist-get model :draft) "")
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
           (split (if has-h1
                      (zettel-model--split-heading trimmed "")
                    (cons "" trimmed)))
           (updated (append (list :title (car split)
                                  :body (cdr split)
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
           (updated (append (list :pinned next-pin
                                  :updated (zettel--now-string))
                            prev)))
      (zettel-model--commit-card
       model updated (plist-get prev :raw-meta)
       (list :op 'snapshot :id cid :card prev :meta (plist-get prev :raw-meta))
       (if next-pin "Pinned to top" "Unpinned note")))))

(defun zettel-model-open-card (model &optional card-id)
  "Open CARD-ID (default focused card) in MODEL's Note Sheet."
  (when-let* ((cid (or card-id (zettel-model-focused-id model)))
              (card (zettel-model-find model cid))
              (real-id (plist-get card :id)))
    (etaf-batch
     (etaf-set-value (plist-get model :selected-id) real-id)
     (etaf-set-value (plist-get model :detail-id) real-id)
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
          (etaf-batch
           (etaf-set-value (plist-get model :selected-id) next-id)
           (etaf-set-value (plist-get model :detail-id) next-id)
           (etaf-set-value (plist-get model :trail) nil)
           (etaf-set-value (plist-get model :editing-id) nil)))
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
      (let ((trail (etaf-value (plist-get model :trail))))
        (etaf-batch
         (when (and cur-id (not (equal cur-id next-id)))
           (etaf-set-value (plist-get model :trail)
                           (append (remove next-id trail) (list cur-id))))
         (etaf-set-value (plist-get model :selected-id) next-id)
         (etaf-set-value (plist-get model :detail-id) next-id)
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
       (etaf-set-value (plist-get model :view) 'wall))
      nil)
     ((and target-id (member target-id trail))
      (let ((prefix nil)
            (rest trail))
        (while (and rest (not (equal (car rest) target-id)))
          (push (car rest) prefix)
          (setq rest (cdr rest)))
        (etaf-batch
         (etaf-set-value (plist-get model :trail) (nreverse prefix))
         (etaf-set-value (plist-get model :detail-id) target-id)
         (etaf-set-value (plist-get model :selected-id) target-id)
         (etaf-set-value (plist-get model :editing-id) nil))
        target-id))
     (t
      (let ((prev-id (car (last trail)))
            (shorter (butlast trail)))
        (etaf-batch
         (etaf-set-value (plist-get model :trail) shorter)
         (etaf-set-value (plist-get model :detail-id) prev-id)
         (etaf-set-value (plist-get model :selected-id) prev-id)
         (etaf-set-value (plist-get model :editing-id) nil))
        prev-id)))))

(defun zettel-model-link-two (model from-id to-id)
  "Append a `[[wiki-link]]' reference from FROM-ID to TO-ID in MODEL."
  (let* ((src (zettel-model--card-snapshot model from-id))
         (dst (zettel-model-find model to-id)))
    (when (and src dst (not (equal from-id to-id)))
      (let* ((label (let ((t1 (plist-get dst :title)))
                      (if (and t1 (not (string-empty-p t1)))
                          t1
                        (plist-get dst :id))))
             (old-body (string-trim-right (or (plist-get src :body) "")))
             (new-body (concat old-body "\n\nSee also: [[" label "]]"))
             (updated (append (list :body new-body
                                    :updated (zettel--now-string))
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
               (etaf-set-value (plist-get model :view) 'wall))
             (etaf-set-value (plist-get model :status-msg)
                             "Permanently deleted note")
             (zettel-model-ensure-selection model))))
      (let ((updated (append (list :archived t :updated (zettel--now-string))
                             prev)))
        (zettel-model--commit-card
         model updated (plist-get prev :raw-meta)
         (list :op 'snapshot :id cid :card prev :meta (plist-get prev :raw-meta))
         "Moved note to Trash (`u' to undo)")
        (when (equal (etaf-value (plist-get model :detail-id)) cid)
          (etaf-set-value (plist-get model :view) 'wall))))))

(defun zettel-model-restore (model &optional id)
  "Restore archived card ID from Trash in MODEL."
  (when-let* ((cid (or id (zettel-model-focused-id model)))
              (prev (zettel-model--card-snapshot model cid)))
    (when (plist-get prev :archived)
      (let ((updated (append (list :archived nil :updated (zettel--now-string))
                             prev)))
        (zettel-model--commit-card
         model updated (plist-get prev :raw-meta)
         (list :op 'snapshot :id cid :card prev :meta (plist-get prev :raw-meta))
         "Restored note from Trash")))))

(defun zettel-model-undo (model)
  "Undo the most recent card mutation in MODEL."
  (let* ((cell (plist-get model :undo-stack))
         (top (car (car cell))))
    (if (not top)
        (progn
          (etaf-set-value (plist-get model :status-msg) "Nothing to undo")
          nil)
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
         (zettel-model-ensure-selection model))
        t))))

(defun zettel-model-move-grid (model dx dy ncols)
  "Move `:selected-id' across MODEL's visual `(row, col)' grid by `(DX, DY)'."
  (let* ((sections (zettel-model-wall-sections model ncols))
         (visual-rows (plist-get sections :visual-rows))
         (nrows (length visual-rows)))
    (when (> nrows 0)
      (let* ((cur-id (etaf-value (plist-get model :selected-id)))
             (found-r 0)
             (found-c 0))
        (cl-loop for row in visual-rows
                 for r from 0
                 do (cl-loop for card in row
                             for c from 0
                             when (equal (plist-get card :id) cur-id)
                             do (setq found-r r found-c c)))
        (let* ((next-card
                (cond
                 ((/= dy 0)
                  (let* ((nr (min (1- nrows) (max 0 (+ found-r dy))))
                         (target-row (nth nr visual-rows))
                         (nc (min (1- (length target-row)) found-c)))
                    (nth nc target-row)))
                 ((/= dx 0)
                  (let* ((flat (apply #'append visual-rows))
                         (flen (length flat))
                         (fidx (or (cl-position-if
                                    (lambda (c) (equal (plist-get c :id) cur-id))
                                    flat)
                                   0))
                         (nidx (min (1- flen) (max 0 (+ fidx dx)))))
                    (nth nidx flat)))
                 (t (nth found-c (nth found-r visual-rows)))))
               (next-id (and next-card (plist-get next-card :id))))
          (when next-id
            (etaf-set-value (plist-get model :selected-id) next-id))
          next-id)))))

(provide 'zettel-model)
;;; zettel-model.el ends here
