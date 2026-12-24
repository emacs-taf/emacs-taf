;;; zettel-projection.el --- Pure graph indexing and wall projections for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure O(N) in-memory link graph indexing, `#tag' ancestor aggregation,
;; excerpt re-wrapping, scope/search filtering, and two-zone (`PINNED' /
;; `OTHERS') row partitioning with zero SQLite or disk I/O dependencies.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'zettel-parse)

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

(defun zettel-model--build-graph-index (cards)
  "Build O(N) lookup, inbound backlink map and `#tag' summary for CARDS."
  (let ((by-id (make-hash-table :test 'equal))
        (by-title (make-hash-table :test 'equal))
        (by-display (make-hash-table :test 'equal))
        (counts (make-hash-table :test 'equal))
        (all-tags nil)
        (total 0)
        (pinned 0)
        (untagged 0)
        (trash 0))
    (dolist (c cards)
      (let* ((id (plist-get c :id))
             (t1 (string-trim (or (plist-get c :title) "")))
             (dt (plist-get c :display-title)))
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
          (when (plist-get c :pinned) (setq pinned (1+ pinned)))
          (if (null (plist-get c :tags))
              (setq untagged (1+ untagged))
            (setq all-tags (zettel-model--index-card-tags
                            (plist-get c :tags) counts all-tags))))))
    (let ((inbound (zettel-model--populate-inbound cards by-id by-title by-display))
          (sorted (sort all-tags #'string<)))
      (list :by-id by-id :by-title by-title :by-display by-display
            :inbound inbound
            :tag-tree
            (list :total total :pinned pinned :untagged untagged :trash trash
                  :tags (mapcar
                         (lambda (tg)
                           (list :tag tg :count (gethash tg counts 0)
                                 :depth (1- (length (split-string
                                                     (string-remove-prefix "#" tg)
                                                     "/" t)))))
                         sorted))))))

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

(defun zettel-model--card-search-blob (card)
  "Return lowercased searchable text for in-memory CARD."
  (or (plist-get card :search-text)
      (downcase
       (string-join
        (list (or (plist-get card :title) "")
              (or (plist-get card :display-title) "")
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

(defun zettel-model--compute-visible-cards (cards scope query)
  "Filter in-memory CARDS by SCOPE and QUERY with zero SQLite queries."
  (let* ((trimmed (string-trim (or query "")))
         (tokens (unless (string-empty-p trimmed)
                   (split-string (downcase trimmed) "[ \t]+" t))))
    (seq-filter
     (lambda (c)
       (and (zettel-model--card-in-scope-p c scope)
            (zettel-model--card-matches-query-p c tokens)))
     cards)))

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

(defun zettel-model--compute-wall-sections (vis scope cols)
  "Partition VIS cards under SCOPE into NCOLS `PINNED' and `OTHERS' rows."
  (let* ((split-zones-p (not (memq scope '(pinned trash))))
         (pinned (when split-zones-p
                   (seq-filter (lambda (c) (plist-get c :pinned)) vis)))
         (others (if split-zones-p
                     (seq-remove (lambda (c) (plist-get c :pinned)) vis)
                   vis))
         (two-zone-p (and split-zones-p (not (null pinned)) (not (null others))))
         (pinned-rows (when pinned (zettel-model--partition-rows pinned cols)))
         (other-rows (when others (zettel-model--partition-rows others cols))))
    (list :vis vis :two-zone-p two-zone-p
          :pinned pinned :others others
          :pinned-rows pinned-rows :other-rows other-rows
          :visual-rows (append pinned-rows other-rows)
          :cols cols)))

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
