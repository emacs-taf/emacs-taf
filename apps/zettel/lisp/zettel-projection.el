;;; zettel-projection.el --- Pure graph indexing and wall projections for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure O(N) in-memory link graph indexing, hierarchical folder-group and
;; `#tag' ancestor aggregation, tree collapse projection, excerpt re-wrapping,
;; scope/search filtering, and flat or grouped (`PINNED' / folder / `#tag')
;; Card Wall row partitioning with zero SQLite or disk I/O dependencies.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'zettel-parse)

(defun zettel-group-scope (group)
  "Construct a filter scope value for normalized folder GROUP (nil -> ungrouped)."
  (let ((norm (zettel-normalize-group group)))
    (if norm (list :group norm) 'ungrouped)))

(defun zettel-group-scope-p (scope)
  "Return non-nil when filter SCOPE targets a specific folder group."
  (and (consp scope)
       (eq (car scope) :group)
       (stringp (cadr scope))))

(defun zettel-group-scope-path (scope)
  "Return folder path string from group filter SCOPE, or nil."
  (and (zettel-group-scope-p scope) (cadr scope)))

(defun zettel-group-hidden-p (group hidden-groups)
  "Return non-nil when folder GROUP sits in or under any HIDDEN-GROUPS entry."
  (and (stringp group)
       hidden-groups
       (seq-some (lambda (hg)
                   (and (stringp hg)
                        (or (equal group hg)
                            (string-prefix-p (concat hg "/") group))))
                 hidden-groups)
       t))

(defun zettel-model--index-card-tags (tags counts all-tags)
  "Accumulate hierarchical ancestor counts for TAGS into COUNTS; return ALL-TAGS."
  (let ((seen-anc nil)
        (tag-list all-tags))
    (dolist (tg tags)
      (dolist (anc (zettel-tag-ancestors tg))
        (unless (member anc seen-anc)
          (push anc seen-anc)
          (unless (gethash anc counts)
            (push anc tag-list))
          (puthash anc (1+ (gethash anc counts 0)) counts))))
    tag-list))

(defun zettel-model--index-card-group (group counts all-groups)
  "Accumulate ancestor counts for folder GROUP into COUNTS; return ALL-GROUPS."
  (let ((group-list all-groups))
    (dolist (anc (zettel-group-ancestors group))
      (unless (gethash anc counts)
        (push anc group-list))
      (puthash anc (1+ (gethash anc counts 0)) counts))
    group-list))

(defun zettel-projection-visible-tree-rows (rows key-prop collapsed-list)
  "Filter sorted hierarchical ROWS by hiding descendants of COLLAPSED-LIST."
  (if (null collapsed-list)
      rows
    (let ((prefixes (mapcar (lambda (k) (concat k "/")) collapsed-list)))
      (seq-remove
       (lambda (row)
         (let ((val (or (plist-get row key-prop) "")))
           (seq-some (lambda (pfx) (string-prefix-p pfx val)) prefixes)))
       rows))))

(defun zettel-model--populate-inbound (cards by-id by-title by-display)
  "Build inbound backlink hash-table for CARDS using title/ID maps."
  (let ((inbound (make-hash-table :test 'equal)))
    (dolist (src cards)
      (unless (plist-get src :archived)
        (let ((src-id (plist-get src :id))
              (seen-dst nil))
          (dolist (raw-target (plist-get src :links))
            (let ((trimmed (string-trim (or raw-target ""))))
              (unless (string-empty-p trimmed)
                (let* ((needle (downcase trimmed))
                       (dst (or (gethash needle by-id)
                                (gethash needle by-title)
                                (gethash needle by-display)))
                       (dst-id (and dst (plist-get dst :id))))
                  (when (and dst-id
                             (not (equal src-id dst-id))
                             (not (plist-get dst :archived))
                             (not (member dst-id seen-dst)))
                    (push dst-id seen-dst)
                    (puthash dst-id (cons src (gethash dst-id inbound)) inbound)))))))))
    inbound))

(defun zettel-model--build-tree-rows
    (sorted-keys counts kind &optional hidden-groups)
  "Format SORTED-KEYS and COUNTS into hierarchical tree plists for KIND."
  (let ((vec (vconcat sorted-keys))
        (len (length sorted-keys))
        (rows nil))
    (dotimes (i len)
      (let* ((k (aref vec i))
             (next-k (and (< (1+ i) len) (aref vec (1+ i))))
             (has-child (and next-k (string-prefix-p (concat k "/") next-k) t))
             (clean (if (eq kind 'tag) (string-remove-prefix "#" k) k))
             (parts (split-string clean "/" t))
             (leaf (or (car (last parts)) k))
             (depth (max 0 (1- (length parts)))))
        (push (if (eq kind 'tag)
                  (list :tag k :name (if (= depth 0) k leaf)
                        :count (gethash k counts 0)
                        :depth depth :has-children has-child)
                (list :group k :name leaf
                      :count (gethash k counts 0)
                      :depth depth :has-children has-child
                      :hidden (zettel-group-hidden-p k hidden-groups)))
              rows)))
    (nreverse rows)))

(defun zettel-model--build-graph-index (cards &optional disk-groups hidden-groups)
  "Build O(N) lookup, inbound backlink map, group tree and `#tag' summary."
  (let ((by-id (make-hash-table :test 'equal))
        (by-title (make-hash-table :test 'equal))
        (by-display (make-hash-table :test 'equal))
        (counts (make-hash-table :test 'equal))
        (group-counts (make-hash-table :test 'equal))
        (all-tags nil)
        (all-groups nil)
        (total 0)
        (all-visible 0)
        (pinned 0)
        (untagged 0)
        (ungrouped 0)
        (trash 0))
    (dolist (dg disk-groups)
      (dolist (anc (zettel-group-ancestors dg))
        (unless (gethash anc group-counts)
          (puthash anc 0 group-counts)
          (push anc all-groups))))
    (dolist (c cards)
      (let* ((id (plist-get c :id))
             (t1 (string-trim (or (plist-get c :title) "")))
             (dt (plist-get c :display-title))
             (grp (plist-get c :group)))
        (when id (puthash (downcase id) c by-id))
        (when (not (string-empty-p t1))
          (let ((k (downcase t1)))
            (unless (gethash k by-title) (puthash k c by-title))))
        (when (and (stringp dt) (not (string-empty-p dt)))
          (let ((k (downcase dt)))
            (unless (gethash k by-display) (puthash k c by-display))))
        (if (plist-get c :archived)
            (setq trash (1+ trash))
          (setq total (1+ total))
          (unless (zettel-group-hidden-p grp hidden-groups)
            (setq all-visible (1+ all-visible)))
          (when (plist-get c :pinned) (setq pinned (1+ pinned)))
          (if grp
              (setq all-groups
                    (zettel-model--index-card-group grp group-counts all-groups))
            (setq ungrouped (1+ ungrouped)))
          (if (null (plist-get c :tags))
              (setq untagged (1+ untagged))
            (setq all-tags (zettel-model--index-card-tags
                            (plist-get c :tags) counts all-tags))))))
    (let ((inbound (zettel-model--populate-inbound cards by-id by-title by-display))
          (orphan-ids (make-hash-table :test 'equal))
          (orphans 0)
          (sorted-tags (sort all-tags #'string<))
          (sorted-groups (sort all-groups #'string<)))
      (dolist (c cards)
        (unless (plist-get c :archived)
          (let ((cid (plist-get c :id)))
            (when (and (null (plist-get c :links))
                       (null (gethash cid inbound)))
              (puthash cid t orphan-ids)
              (setq orphans (1+ orphans))))))
      (list :by-id by-id :by-title by-title :by-display by-display
            :inbound inbound
            :orphan-ids orphan-ids
            :tag-tree
            (list :total total :all-notes all-visible :pinned pinned
                  :untagged untagged :ungrouped ungrouped
                  :orphans orphans :trash trash
                  :groups (zettel-model--build-tree-rows
                           sorted-groups group-counts 'group hidden-groups)
                  :tags (zettel-model--build-tree-rows
                         sorted-tags counts 'tag))))))

(defun zettel-model--rewrap-excerpt (excerpt max-lines inner-cols)
  "Re-wrap SQLite EXCERPT `(KIND . LINE)' pairs to MAX-LINES x INNER-COLS."
  (let ((merged nil)
        (out nil)
        (overflow nil))
    (dolist (pair excerpt)
      (let ((k (car pair))
            (txt (cdr pair))
            (prev (car merged)))
        (if (and prev (eq (car prev) k) (memq k '(text quote todo-open todo-done))
                 (not (string-prefix-p "· " txt))
                 (not (string-prefix-p "☐ " txt))
                 (not (string-prefix-p "☑ " txt)))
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
                  ('todo-open
                   (zettel-wrap-line
                    (if (string-prefix-p "☐ " txt) (substring txt 2) txt)
                    inner-cols "☐ " "  "))
                  ('todo-done
                   (zettel-wrap-line
                    (if (string-prefix-p "☑ " txt) (substring txt 2) txt)
                    inner-cols "☑ " "  "))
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

(defun zettel-model--card-in-scope-p
    (card scope &optional orphan-ids hidden-groups)
  "Return non-nil when CARD belongs to active filter SCOPE."
  (if (eq scope 'trash)
      (plist-get card :archived)
    (and (not (plist-get card :archived))
         (pcase scope
           ((or 'nil 'all)
            (not (zettel-group-hidden-p (plist-get card :group)
                                        hidden-groups)))
           ('pinned (plist-get card :pinned))
           ('untagged (null (plist-get card :tags)))
           ('ungrouped (null (plist-get card :group)))
           ('orphans (and orphan-ids
                          (gethash (plist-get card :id) orphan-ids)))
           ((pred zettel-group-scope-p)
            (let* ((g (zettel-group-scope-path scope))
                   (cg (plist-get card :group))
                   (prefix (concat g "/")))
              (and (stringp cg)
                   (or (equal cg g)
                       (string-prefix-p prefix cg)))))
           ((pred stringp)
            (let ((prefix (concat scope "/")))
              (seq-some (lambda (tg)
                          (or (equal tg scope)
                              (string-prefix-p prefix tg)))
                        (plist-get card :tags))))
           (_ t)))))

(defun zettel-model--card-search-blob (card)
  "Return lowercased searchable text for in-memory CARD."
  (or (plist-get card :search-text)
      (downcase
       (string-join
        (list (or (plist-get card :title) "")
              (or (plist-get card :display-title) "")
              (or (plist-get card :group) "")
              (or (plist-get card :source) "")
              (string-join (plist-get card :tags) " ")
              (string-join (plist-get card :links) " ")
              (or (plist-get card :body)
                  (mapconcat #'cdr (plist-get card :excerpt) " ")))
        "\n"))))

(defun zettel-model--card-matches-query-p (card tokens)
  "Return non-nil when CARD matches all lowercased search TOKENS."
  (if (null tokens)
      t
    (let ((blob (zettel-model--card-search-blob card)))
      (cl-every (lambda (tok) (string-match-p (regexp-quote tok) blob))
                tokens))))

(defun zettel-sort-cards (cards sort-by &optional inbound)
  "Return a new list of CARDS ordered according to SORT-BY (pinned first)."
  (if (or (null sort-by) (eq sort-by 'updated))
      cards
    (sort
     (copy-sequence cards)
     (lambda (a b)
       (let ((pa (plist-get a :pinned))
             (pb (plist-get b :pinned)))
         (if (not (eq pa pb))
             pa
           (pcase sort-by
             ('created
              (let ((ca (or (plist-get a :created) ""))
                    (cb (or (plist-get b :created) "")))
                (if (not (equal ca cb))
                    (string> ca cb)
                  (string> (or (plist-get a :id) "")
                           (or (plist-get b :id) "")))))
             ('title
              (let ((ta (downcase (or (plist-get a :display-title) "")))
                    (tb (downcase (or (plist-get b :display-title) ""))))
                (if (not (equal ta tb))
                    (string< ta tb)
                  (string> (or (plist-get a :updated) "")
                           (or (plist-get b :updated) "")))))
             ('links
              (let ((la (+ (length (plist-get a :links))
                           (if inbound
                               (length (gethash (plist-get a :id) inbound))
                             0)))
                    (lb (+ (length (plist-get b :links))
                           (if inbound
                               (length (gethash (plist-get b :id) inbound))
                             0))))
                (if (/= la lb)
                    (> la lb)
                  (string> (or (plist-get a :updated) "")
                           (or (plist-get b :updated) "")))))
             (_ (string> (or (plist-get a :updated) "")
                         (or (plist-get b :updated) ""))))))))))

(defun zettel-model--compute-visible-cards
    (cards scope query &optional sort-by inbound orphan-ids hidden-groups)
  "Filter and sort in-memory CARDS by SCOPE, QUERY, and SORT-BY."
  (let* ((trimmed (string-trim (or query "")))
         (tokens (unless (string-empty-p trimmed)
                   (split-string (downcase trimmed) "[ \t]+" t)))
         (filtered
          (seq-filter
           (lambda (c)
             (and (zettel-model--card-in-scope-p
                   c scope orphan-ids hidden-groups)
                  (zettel-model--card-matches-query-p c tokens)))
           cards)))
    (zettel-sort-cards filtered sort-by inbound)))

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

(defun zettel-model--card-tag-bucket (card scope)
  "Derive primary `#tag' section bucket string (or nil) for CARD under SCOPE."
  (let ((tags (plist-get card :tags)))
    (cond
     ((null tags) nil)
     ((and (stringp scope) (string-prefix-p "#" scope))
      (let* ((pfx (concat scope "/"))
             (hit (seq-find (lambda (tg)
                              (or (equal tg scope)
                                  (string-prefix-p pfx tg)))
                            tags)))
        (cond
         ((null hit) (car (zettel-tag-ancestors (car tags))))
         ((equal hit scope) scope)
         (t (let* ((rest (substring hit (length pfx)))
                   (sub (car (split-string rest "/" t))))
              (if sub (concat scope "/" sub) scope))))))
     (t (car (zettel-tag-ancestors (car tags)))))))

(defun zettel-model--build-grouped-sections
    (cards group-by scope cols collapsed-sections)
  "Partition CARDS into sorted collapsible sections for GROUP-BY (`group'/`tag')."
  (let ((buckets (make-hash-table :test #'equal))
        (named-keys nil)
        (fallback-cards nil)
        (sections nil))
    (dolist (c cards)
      (let ((bkey (if (eq group-by 'group)
                      (plist-get c :group)
                    (zettel-model--card-tag-bucket c scope))))
        (if (null bkey)
            (push c fallback-cards)
          (unless (gethash bkey buckets)
            (push bkey named-keys))
          (puthash bkey (cons c (gethash bkey buckets)) buckets))))
    (dolist (k (sort named-keys #'string<))
      (let* ((bcards (nreverse (gethash k buckets)))
             (skey (concat (if (eq group-by 'group) "grp:" "tag:") k))
             (col-p (and (member skey collapsed-sections) t)))
        (push (list :key skey
                    :kind group-by
                    :label k
                    :group (when (eq group-by 'group) k)
                    :tag (when (eq group-by 'tag) k)
                    :scope (if (eq group-by 'group) (zettel-group-scope k) k)
                    :count (length bcards)
                    :collapsed col-p
                    :cards bcards
                    :rows (unless col-p
                            (zettel-model--partition-rows bcards cols)))
              sections)))
    (when fallback-cards
      (let* ((fcards (nreverse fallback-cards))
             (skey (if (eq group-by 'group) "grp::ungrouped" "tag::untagged"))
             (lbl (if (eq group-by 'group) "Ungrouped" "Untagged"))
             (col-p (and (member skey collapsed-sections) t)))
        (push (list :key skey
                    :kind group-by
                    :label lbl
                    :group nil
                    :tag nil
                    :scope (if (eq group-by 'group) 'ungrouped 'untagged)
                    :count (length fcards)
                    :collapsed col-p
                    :cards fcards
                    :rows (unless col-p
                            (zettel-model--partition-rows fcards cols)))
              sections)))
    (nreverse sections)))

(defun zettel-model--compute-wall-sections
    (vis scope cols &optional group-by collapsed-sections)
  "Partition VIS cards under SCOPE into NCOLS flat or grouped Wall sections."
  (let* ((eff-group-by (if (or (eq scope 'trash)
                               (not (memq group-by '(group tag))))
                           'none
                         group-by))
         (grouped-p (not (eq eff-group-by 'none)))
         (split-zones-p (not (memq scope '(pinned trash))))
         (pinned (when split-zones-p
                   (seq-filter (lambda (c) (plist-get c :pinned)) vis)))
         (others (if split-zones-p
                     (seq-remove (lambda (c) (plist-get c :pinned)) vis)
                   vis))
         (two-zone-p (and (not grouped-p)
                          split-zones-p (not (null pinned)) (not (null others))))
         (pinned-rows (when pinned (zettel-model--partition-rows pinned cols))))
    (if (not grouped-p)
        (let ((other-rows (when others (zettel-model--partition-rows others cols))))
          (list :vis vis :grouped-p nil :group-by 'none
                :two-zone-p two-zone-p
                :pinned pinned :others others
                :pinned-rows pinned-rows :other-rows other-rows
                :sections nil
                :visual-rows (append pinned-rows other-rows)
                :cols cols))
      (let* ((pin-collapsed (and (member "zone:PINNED" collapsed-sections) t))
             (pin-sec
              (when pinned
                (list (list :key "zone:PINNED"
                            :kind 'pinned
                            :label "PINNED"
                            :count (length pinned)
                            :collapsed pin-collapsed
                            :cards pinned
                            :rows (unless pin-collapsed pinned-rows)))))
             (body-secs (zettel-model--build-grouped-sections
                         others eff-group-by scope cols collapsed-sections))
             (all-secs (append pin-sec body-secs))
             (vrows (cl-mapcan (lambda (s) (copy-sequence (plist-get s :rows)))
                               all-secs)))
        (list :vis vis :grouped-p t :group-by eff-group-by
              :two-zone-p nil
              :pinned pinned :others others
              :pinned-rows (unless pin-collapsed pinned-rows)
              :other-rows nil
              :sections all-secs
              :visual-rows vrows
              :cols cols)))))

(defun zettel-model--related-cards (cards id my-tags connected-ids)
  "Return top 3 cards in CARDS sharing MY-TAGS with ID outside CONNECTED-IDS."
  (when my-tags
    (let ((scored nil))
      (dolist (other cards)
        (let ((oid (plist-get other :id)))
          (unless (or (equal oid id) (member oid connected-ids))
            (let ((shared (cl-intersection my-tags (plist-get other :tags)
                                           :test #'equal)))
              (when shared
                (push (list :card other :shared shared :score (length shared))
                      scored))))))
      (seq-take (sort scored (lambda (a b)
                               (> (plist-get a :score) (plist-get b :score))))
                3))))

(defun zettel-model--find-grid-pos (visual-rows cur-id)
  "Return `(ROW-IDX . COL-IDX)' of CUR-ID inside VISUAL-ROWS, defaulting `(0 . 0)'."
  (let ((found-r 0)
        (found-c 0))
    (cl-loop for row in visual-rows for r from 0 do
             (cl-loop for card in row for c from 0
                      when (equal (plist-get card :id) cur-id)
                      do (setq found-r r found-c c)))
    (cons found-r found-c)))

(provide 'zettel-projection)
;;; zettel-projection.el ends here
