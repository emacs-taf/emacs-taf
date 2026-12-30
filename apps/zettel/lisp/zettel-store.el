;;; zettel-store.el --- Plain-text Markdown card directory + rebuildable SQLite index -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Disk `.md' card files are the single source of truth; `.zettel/index.sqlite3'
;; (`etaf-db' v2) maintains a multi-table rebuildable index (`cards' +
;; `cards_fts' FTS5 + `card_tags' + `card_links') behind a persistent WAL
;; connection pool for O(Δ) startup, indexed `#tag' and backlink lookups, and
;; full-text search.  If the SQLite file is removed or incompatible, it is
;; backed up to `.rebuild-<timestamp>' and rebuilt losslessly from disk `.md'
;; files.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'zettel-theme)
(require 'zettel-parse)

(defcustom zettel-default-directory "~/Zettel"
  "Default directory holding plain-text Markdown card files."
  :type 'directory
  :group 'zettel)

(defcustom zettel-seed-demo-on-empty t
  "When non-nil, seed starter cards when opening an empty directory."
  :type 'boolean
  :group 'zettel)

(defconst zettel--store-schema
  (etaf-db-define-schema 'zettel
    :version 1
    :tables
    '((:name cards
       :columns ((:id text :primary t)
                 (:relpath text)
                 (:mtime integer :nullable t)
                 (:size integer :nullable t)
                 (:title text :nullable t)
                 (:source text :nullable t)
                 (:tags text :nullable t)
                 (:links text :nullable t)
                 (:excerpt text :nullable t)
                 (:body text :nullable t)
                 (:pinned integer :nullable t)
                 (:archived integer :nullable t)
                 (:created text :nullable t)
                 (:updated text :nullable t))
       :primary-key (:id)
       :indexes ((idx_cards_pinned_updated (:pinned . desc) (:updated . desc))
                 (idx_cards_archived :archived)
                 (idx_cards_relpath :relpath)
                 (idx_cards_title :title))
       :fts (:name cards_fts
             :columns (:title :tags :excerpt :body)
             :tokenize "unicode61"))
      (:name card_tags
       :columns ((:card_id text)
                 (:tag text))
       :primary-key (:card_id :tag)
       :indexes ((idx_card_tags_tag :tag)))
      (:name card_links
       :columns ((:source_id text)
                 (:target text)
                 (:target_lower text))
       :primary-key (:source_id :target)
       :indexes ((idx_card_links_target :target_lower)
                 (idx_card_links_source :source_id)))))
  "Declarative multi-table `etaf-db' v2 schema for `zettel'.")

(defun zettel--now-string (&optional time)
  "Format TIME (default now) as `YYYY-MM-DD HH:MM'."
  (format-time-string "%Y-%m-%d %H:%M" (or time (current-time))))

(defun zettel--generate-id ()
  "Return a unique chronological card ID like `20261220-202431-a7c'."
  (format "%s-%03x"
          (format-time-string "%Y%m%d-%H%M%S")
          (random 4096)))

(defun zettel--backup-incompatible-db (db-file)
  "Rename incompatible DB-FILE (plus `-wal' / `-shm') to `.rebuild-<timestamp>'."
  (etaf-db-close db-file)
  (let* ((stamp (format-time-string "%Y%m%d-%H%M%S"))
         (backup (format "%s.rebuild-%s" db-file stamp)))
    (dolist (suffix '("" "-wal" "-shm"))
      (let ((src (concat db-file suffix))
            (dst (concat backup suffix)))
        (when (file-exists-p src)
          (rename-file src dst t))))
    backup))

(defun zettel--open-db (db-file)
  "Open `etaf-db' v2 handle for DB-FILE (rebuilding on error) -> `(DB . BACKUP)'."
  (make-directory (file-name-directory db-file) t)
  (let ((backup nil)
        (db nil))
    (condition-case nil
        (setq db (etaf-db-open db-file zettel--store-schema))
      (etaf-db-schema-error
       (setq backup (zettel--backup-incompatible-db db-file)
             db (etaf-db-open db-file zettel--store-schema))))
    (cons db backup)))

(defun zettel--walk-workspace (root)
  "Scan ROOT recursively for non-hidden `.md' files and group subdirectories.
Returns `(:files RELPATHS :groups GROUP-PATHS)' sorted lexicographically."
  (let ((files nil)
        (groups nil))
    (when (file-directory-p root)
      (cl-labels
          ((walk (abs-dir rel-prefix)
             (dolist (entry (directory-files abs-dir nil "\\`[^.]"))
               (let* ((abs (expand-file-name entry abs-dir))
                      (rel (if rel-prefix
                               (concat rel-prefix "/" entry)
                             entry)))
                 (unless (file-symlink-p abs)
                   (cond
                    ((file-directory-p abs)
                     (push rel groups)
                     (walk abs rel))
                    ((and (string-match-p "\\.md\\'" entry)
                          (file-regular-p abs))
                     (push rel files))))))))
        (walk root nil)))
    (list :files (sort files #'string<)
          :groups (sort groups #'string<))))

(defun zettel--disk-card-files (root)
  "Return sorted list of relative `.md' card paths under ROOT (including groups)."
  (plist-get (zettel--walk-workspace root) :files))

(defun zettel--record-store-groups (store group-list)
  "Merge normalized GROUP-LIST (and their ancestors) into STORE `:disk-groups'."
  (when store
    (let ((seen (make-hash-table :test #'equal))
          (merged nil))
      (dolist (g (plist-get store :disk-groups))
        (unless (gethash g seen)
          (puthash g t seen)
          (push g merged)))
      (dolist (raw group-list)
        (dolist (anc (zettel-group-ancestors raw))
          (unless (gethash anc seen)
            (puthash anc t seen)
            (push anc merged))))
      (plist-put store :disk-groups (sort merged #'string<)))))

(defun zettel-store-disk-groups (store)
  "Return sorted list of known folder group paths on disk for STORE."
  (and store (plist-get store :disk-groups)))

(defun zettel-store--prefs-file (store)
  "Return `.zettel/prefs.eld' path for STORE."
  (expand-file-name ".zettel/prefs.eld" (plist-get store :root)))

(defun zettel-store--load-hidden-groups (store)
  "Read normalized `:hidden-groups' list from STORE's `.zettel/prefs.eld'."
  (let ((file (zettel-store--prefs-file store)))
    (when (file-readable-p file)
      (let ((txt (string-trim (zettel--read-file-text file))))
        (unless (string-empty-p txt)
          (let* ((data (car (read-from-string txt)))
                 (raw (and (listp data) (plist-get data :hidden-groups))))
            (when (listp raw)
              (delete-dups
               (delq nil (mapcar #'zettel-normalize-group raw))))))))))

(defun zettel-store-hidden-groups (store)
  "Return persisted hidden folder group paths for STORE."
  (and store (plist-get store :hidden-groups)))

(defun zettel-store-set-hidden-groups (store groups)
  "Persist normalized hidden folder GROUPS into STORE's `.zettel/prefs.eld'."
  (let* ((clean (sort (delete-dups
                       (delq nil (mapcar #'zettel-normalize-group groups)))
                      #'string<))
         (file (zettel-store--prefs-file store)))
    (plist-put store :hidden-groups clean)
    (if clean
        (zettel--write-file-text
         file (concat (prin1-to-string (list :hidden-groups clean)) "\n"))
      (when (file-exists-p file)
        (delete-file file)))
    clean))

(defun zettel--read-file-text (abs-file)
  "Read UTF-8 text of ABS-FILE."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents abs-file)
      (buffer-string))))

(defun zettel--write-file-text (abs-file content)
  "Write UTF-8 CONTENT to ABS-FILE atomically."
  (make-directory (file-name-directory abs-file) t)
  (let ((coding-system-for-write 'utf-8-unix)
        (write-region-inhibit-fsync t))
    (write-region content nil abs-file nil 'silent)))

(defun zettel--build-index-row (id relpath mtime size explicit-title source
                                   body pinned archived created updated
                                   &optional extra-tags)
  "Construct a normalized SQLite index row plist in memory without disk I/O."
  (let* ((tags (zettel-merge-tags (zettel-extract-tags body) extra-tags))
         (links (zettel-extract-links body))
         (excerpt-lines (zettel-derive-excerpt body 6 72))
         (excerpt-str (mapconcat
                       (lambda (pair)
                         (format "%s\t%s" (car pair) (cdr pair)))
                       excerpt-lines "\n")))
    (list :id (format "%s" id)
          :relpath relpath
          :mtime mtime
          :size size
          :title (if (stringp explicit-title)
                     explicit-title
                   (format "%s" (or explicit-title "")))
          :source (and source (not (equal source "")) (format "%s" source))
          :tags (string-join tags " ")
          :links (string-join links "\n")
          :excerpt excerpt-str
          :body (or body "")
          :pinned (if pinned 1 0)
          :archived (if archived 1 0)
          :created (format "%s" created)
          :updated (format "%s" updated))))

(defun zettel--parse-disk-file (root relpath attrs)
  "Parse RELPATH under ROOT with file-attributes ATTRS into an index row plist."
  (let* ((abs (expand-file-name relpath root))
         (mtime (truncate (float-time (file-attribute-modification-time attrs))))
         (size (file-attribute-size attrs))
         (raw (zettel--read-file-text abs))
         (parsed (zettel-parse-markdown raw))
         (meta (plist-get parsed :meta))
         (body (plist-get parsed :body))
         (stem (file-name-sans-extension (file-name-nondirectory relpath)))
         (id (or (alist-get "id" meta nil nil #'equal) stem))
         (explicit-title (or (alist-get "title" meta nil nil #'equal) ""))
         (source (alist-get "source" meta nil nil #'equal))
         (fm-tags (zettel-extract-frontmatter-tags meta))
         (created (or (alist-get "created" meta nil nil #'equal)
                      (zettel--now-string (file-attribute-modification-time attrs))))
         (updated (or (alist-get "updated" meta nil nil #'equal) created)))
    (zettel--build-index-row
     id relpath mtime size explicit-title source body
     (eq (alist-get "pinned" meta nil nil #'equal) t)
     (eq (alist-get "archived" meta nil nil #'equal) t)
     created updated fm-tags)))

(defun zettel--upsert-card-and-relations (db row)
  "Upsert card ROW and synchronize its `card_tags' and `card_links' on DB."
  (let* ((id (plist-get row :id))
         (tags-str (or (plist-get row :tags) ""))
         (links-str (or (plist-get row :links) ""))
         (tags (if (string-empty-p tags-str) nil (split-string tags-str " " t)))
         (links (if (string-empty-p links-str) nil (split-string links-str "\n" t))))
    (etaf-db-upsert db 'cards row)
    (etaf-db-delete db 'card_tags :where (list '= :card_id id))
    (dolist (tag tags)
      (etaf-db-upsert db 'card_tags (list :card_id id :tag tag)))
    (etaf-db-delete db 'card_links :where (list '= :source_id id))
    (dolist (target links)
      (etaf-db-upsert db 'card_links
                      (list :source_id id
                            :target target
                            :target_lower (downcase (string-trim target)))))))

(defun zettel--delete-card-and-relations (db id)
  "Delete card ID and its tag/link rows from DB."
  (etaf-db-delete db 'card_tags :where (list '= :card_id id))
  (etaf-db-delete db 'card_links :where (list '= :source_id id))
  (etaf-db-delete db 'cards :where (list '= :id id)))

(defun zettel--ensure-db (store)
  "Ensure STORE's SQLite index file exists; rebuild from disk `.md' if missing."
  (let ((db-file (plist-get store :db-file)))
    (unless (and db-file
                 (file-exists-p db-file)
                 (> (or (file-attribute-size (file-attributes db-file)) 0) 0))
      (when-let* ((old (plist-get store :db)))
        (etaf-db-close old))
      (let ((root (plist-get store :root)))
        (make-directory root t)
        (let* ((opened (zettel--open-db db-file))
               (db (car opened))
               (walked (zettel--walk-workspace root)))
          (plist-put store :db db)
          (plist-put store :disk-groups (plist-get walked :groups))
          (etaf-db-with-transaction db
            (dolist (rel (plist-get walked :files))
              (let* ((abs (expand-file-name rel root))
                     (attrs (file-attributes abs)))
                (zettel--upsert-card-and-relations
                 db (zettel--parse-disk-file root rel attrs)))))))))
  (plist-get store :db))

(defun zettel--seed-cards ()
  "Return starter interconnected card plists in crisp English."
  (list
   (list :id "20261220-114200-a7c"
         :title "Local Host Update Boundaries"
         :pinned t
         :created "2026-12-20 11:42" :updated "2026-12-20 11:42"
         :body "High-frequency state (carets, timers, progress) updates retained Host nodes in place, paired with [[Virtual List Viewport Contract]] to isolate dirty owners.\n\n```elisp\n(etaf-db-with-transaction db (etaf-db-upsert db 'cards row))\n;; Single-transaction commit ~0.05ms\n```\n\nFor the post-edit remount boundary, see [[Input Session Remount Rule]].\n\n#elisp/etaf #architecture")
   (list :id "20261218-091000-m01"
         :title "ETAF Layout & Performance Notes"
         :pinned t
         :created "2026-12-18 09:10" :updated "2026-12-20 11:30"
         :body "- [[Local Host Update Boundaries]]\n- [[Virtual List Viewport Contract]]\n- [[Half-Block Terminal Line-Height Invariant]]\n- [[Explicit Frame Handle for Child-Frame Faces]]\n\n#elisp/etaf #overview")
   (list :id "20261220-141000-u01"
         :title ""
         :created "2026-12-20 14:10" :updated "2026-12-20 14:10"
         :body "Quick thoughts need zero ceremony: click + New in the top bar or press `n`, jot down an idea, and save right onto the card wall.")
   (list :id "20261220-115500-a7d"
         :title "Input Session Remount Rule"
         :created "2026-12-20 11:55" :updated "2026-12-20 11:55"
         :body "Follows up on [[Local Host Update Boundaries]]:\n\n- Suspend local keymaps and electric-indent during editing;\n- Inserted newlines invalidate previous retained text spans;\n- Perform a clean tree mount on session exit, then resume retained updates.\n\n#elisp/etaf #architecture")
   (list :id "20261220-111800-s01"
         :title "Plain Markdown + Rebuildable SQLite"
         :created "2026-12-20 11:18" :updated "2026-12-20 11:18"
         :body "Plain Markdown files stay the single source of truth on disk while SQLite caches tags and backlinks: comparing mtime and byte size skips unchanged files on startup.\n\n#storage/sqlite")
   (list :id "20261219-221500-l01"
         :title "Connections Outrank Folder Hierarchies"
         :source "How to Take Smart Notes, §4.2"
         :created "2026-12-19 22:15" :updated "2026-12-19 22:15"
         :body "> The archivist asks: which folder does this belong to? The writer asks: in which context will I want to meet this note again?\n\nTags narrow search radius, while [[Spatial Card Walls Anchor Recall]] lets related ideas sit side by side.\n\n#notes #reading")
   (list :id "20261218-091500-f3b"
         :title "Virtual List Viewport Contract"
         :created "2026-12-18 09:15" :updated "2026-12-18 09:15"
         :body "Mount only rows intersecting the visible viewport plus overscan spacers; paired with [[Local Host Update Boundaries]], scroll latency stays independent of total card count.\n\n#elisp/etaf #performance")
   (list :id "20261217-211900-t01"
         :title "Half-Block Terminal Line-Height Invariant"
         :created "2026-12-17 21:19" :updated "2026-12-17 21:19"
         :body "Terminal half-block glyphs inherit row height from frame `lh`; shrinking local font size leaves horizontal gaps between lines rather than increasing pixel density.\n\n#design/tui #rendering")
   (list :id "20261216-142000-e01"
         :title "Explicit Frame Handle for Child-Frame Faces"
         :source "core/packages/etaf-ui/etaf-ui.el:71"
         :created "2026-12-16 14:20" :updated "2026-12-16 14:20"
         :body "Passing nil to `face-attribute` queries the selected frame rather than the displaying child frame, causing floating panels to misread dark parent backgrounds.\n\n#elisp/etaf #pitfalls")
   (list :id "20261215-103000-c01"
         :title "Spatial Card Walls Anchor Recall"
         :created "2026-12-15 10:30" :updated "2026-12-15 10:30"
         :body "Human memory anchors naturally to 2D spatial landmarks (top-left, center-right). A 3-column A6 card wall surfaces nine distinct notes simultaneously.\n\n#design/layout #notes")))

(defun zettel--excerpt-todo-counts (excerpt)
  "Fallback `(DONE . TOTAL)' checkbox tally derived from EXCERPT pairs."
  (let ((done 0)
        (open 0))
    (dolist (pair excerpt)
      (cond
       ((and (eq (car pair) 'todo-done)
             (string-prefix-p "☑ " (cdr pair)))
        (setq done (1+ done)))
       ((and (eq (car pair) 'todo-open)
             (string-prefix-p "☐ " (cdr pair)))
        (setq open (1+ open)))))
    (when (> (+ done open) 0)
      (cons done (+ done open)))))

(defun zettel--hydrate-row (row)
  "Convert SQLite ROW plist into normalized memory card metadata plist."
  (let* ((relpath (plist-get row :relpath))
         (group (zettel-relpath-group relpath))
         (tags-str (or (plist-get row :tags) ""))
         (links-str (or (plist-get row :links) ""))
         (exc-str (or (plist-get row :excerpt) ""))
         (body-str (plist-get row :body))
         (tags (if (string-empty-p tags-str) nil (split-string tags-str " " t)))
         (links (if (string-empty-p links-str) nil (split-string links-str "\n" t)))
         (excerpt
          (when (not (string-empty-p exc-str))
            (mapcar (lambda (ln)
                      (if (string-match "\\`\\([a-z-]+\\)\t\\(.*\\)\\'" ln)
                          (cons (intern (match-string 1 ln)) (match-string 2 ln))
                        (cons 'text ln)))
                    (split-string exc-str "\n" t))))
         (todo (if (stringp body-str)
                   (zettel-count-checkboxes body-str)
                 (zettel--excerpt-todo-counts excerpt)))
         (explicit-title (or (plist-get row :title) ""))
         (created (or (plist-get row :created) ""))
         (id (plist-get row :id))
         (search-text
          (downcase
           (string-join
            (list explicit-title
                  (or group "")
                  (or (plist-get row :source) "")
                  tags-str
                  links-str
                  (or body-str exc-str))
            "\n"))))
    (list :id id
          :relpath relpath
          :group group
          :mtime (plist-get row :mtime)
          :size (plist-get row :size)
          :title explicit-title
          :display-title (if (not (string-empty-p (string-trim explicit-title)))
                             (string-trim explicit-title)
                           (or (and (not (string-empty-p created)) created) id))
          :source (plist-get row :source)
          :tags tags
          :links links
          :todo todo
          :excerpt excerpt
          :search-text search-text
          :pinned (eql (plist-get row :pinned) 1)
          :archived (eql (plist-get row :archived) 1)
          :created created
          :updated (or (plist-get row :updated) created))))

(defun zettel-store-open (&optional directory seed-mode)
  "Open or create card store at DIRECTORY.
SEED-MODE `:seed' seeds starter cards on empty folder, `:no-seed' skips seeding,
and nil consults `zettel-seed-demo-on-empty'."
  (let* ((root (file-name-as-directory
                (expand-file-name (or directory zettel-default-directory))))
         (_ (make-directory root t))
         (db-file (expand-file-name ".zettel/index.sqlite3" root))
         (opened (zettel--open-db db-file))
         (db (car opened))
         (backup (cdr opened))
         (do-seed (pcase seed-mode
                    (:seed t)
                    (:no-seed nil)
                    ('nil zettel-seed-demo-on-empty)
                    (_ (and seed-mode t))))
         (store (list :root root
                      :db-file db-file
                      :db db
                      :disk-groups nil
                      :hidden-groups nil
                      :rebuild-backup backup)))
    (plist-put store :hidden-groups (zettel-store--load-hidden-groups store))
    (when (and do-seed (null (zettel--disk-card-files root)))
      (dolist (card (zettel--seed-cards))
        (let* ((id (plist-get card :id))
               (rel (concat id ".md"))
               (abs (expand-file-name rel root)))
          (zettel--write-file-text abs (zettel-format-markdown card)))))
    (zettel-store-sync store)
    store))

(defun zettel-store-close (store)
  "Close the pooled `etaf-db' connection held by STORE."
  (when-let* ((db (and store (plist-get store :db))))
    (etaf-db-close db))
  nil)

(defun zettel-store-sync (store)
  "Incrementally sync disk `.md' files of STORE into SQLite and return cards."
  (let* ((db (zettel--ensure-db store))
         (root (plist-get store :root))
         (walked (zettel--walk-workspace root))
         (disk-files (plist-get walked :files))
         (existing-rows (etaf-db-select db 'cards
                                        :columns '(:id :relpath :mtime :size)))
         (by-rel (make-hash-table :test 'equal))
         (seen-ids (make-hash-table :test 'equal))
         (to-upsert nil)
         (to-delete nil))
    (plist-put store :disk-groups (plist-get walked :groups))
    (dolist (row existing-rows)
      (when-let* ((rel (plist-get row :relpath)))
        (puthash rel row by-rel)))
    (dolist (rel disk-files)
      (let* ((abs (expand-file-name rel root))
             (attrs (file-attributes abs))
             (mtime (truncate (float-time (file-attribute-modification-time attrs))))
             (size (file-attribute-size attrs))
             (cached (gethash rel by-rel)))
        (if (and cached
                 (eql (plist-get cached :mtime) mtime)
                 (eql (plist-get cached :size) size))
            (puthash (plist-get cached :id) t seen-ids)
          (let ((parsed-row (zettel--parse-disk-file root rel attrs)))
            (when (and cached (not (equal (plist-get cached :id)
                                          (plist-get parsed-row :id))))
              (push (plist-get cached :id) to-delete))
            (puthash (plist-get parsed-row :id) t seen-ids)
            (push parsed-row to-upsert)))))
    (dolist (row existing-rows)
      (let ((id (plist-get row :id)))
        (unless (gethash id seen-ids)
          (push id to-delete))))
    (when (or to-upsert to-delete)
      (etaf-db-with-transaction db
        (dolist (id (nreverse to-delete))
          (zettel--delete-card-and-relations db id))
        (dolist (row (nreverse to-upsert))
          (zettel--upsert-card-and-relations db row))))
    (zettel-store-list store)))

(defun zettel-card-less-p (a b)
  "Sort predicate ordering pinned cards first, then `:updated' descending."
  (let ((pa (plist-get a :pinned))
        (pb (plist-get b :pinned)))
    (if (not (eq pa pb))
        pa
      (string> (or (plist-get a :updated) "")
               (or (plist-get b :updated) "")))))

(defun zettel-store-list (store)
  "Return all hydrated cards from STORE sorted pinned first, then `:updated'."
  (let* ((db (zettel--ensure-db store))
         (rows (etaf-db-select
                db 'cards
                :columns '(:id :relpath :mtime :size :title :source :tags
                           :links :excerpt :body :pinned :archived
                           :created :updated)
                :order-by '((:pinned . desc) (:updated . desc)))))
    (mapcar #'zettel--hydrate-row rows)))

(defun zettel--store-like-search (db query cap)
  "Fallback parameterized SQLite LIKE search on `cards' for QUERY on DB."
  (let* ((tokens (split-string (string-trim (or query "")) "[ \t]+" t))
         (clauses
          (mapcar (lambda (tok)
                    (let ((pat (concat "%" tok "%")))
                      (list 'or
                            (list 'like :title pat)
                            (list 'like :source pat)
                            (list 'like :tags pat)
                            (list 'like :body pat))))
                  tokens)))
    (when clauses
      (etaf-db-select
       db 'cards
       :columns '(:id :relpath :mtime :size :title :source :tags
                  :links :excerpt :pinned :archived :created :updated)
       :where (cons 'and clauses)
       :order-by '((:pinned . desc) (:updated . desc))
       :limit cap))))

(defun zettel-store-search (store query &optional limit)
  "Run indexed FTS5 full-text search over cards in STORE for QUERY."
  (let ((trimmed (string-trim (or query ""))))
    (when (not (string-empty-p trimmed))
      (let* ((db (zettel--ensure-db store))
             (cap (or limit 50))
             (fts-hits (condition-case _err
                           (etaf-db-fts-search
                            db 'cards trimmed
                            :literal t
                            :columns '(:id :relpath :mtime :size :title :source
                                       :tags :links :excerpt :pinned :archived
                                       :created :updated)
                            :limit cap)
                         (etaf-db-error nil)))
             (needs-like (or (null fts-hits)
                             (string-match-p "[^[:ascii:]]" trimmed)))
             (rows
              (if (not needs-like)
                  fts-hits
                (let ((seen (make-hash-table :test #'equal))
                      (merged nil))
                  (dolist (row fts-hits)
                    (puthash (plist-get row :id) t seen)
                    (push row merged))
                  (dolist (row (zettel--store-like-search db trimmed cap))
                    (unless (gethash (plist-get row :id) seen)
                      (puthash (plist-get row :id) t seen)
                      (push row merged)))
                  (nreverse merged)))))
        (mapcar #'zettel--hydrate-row rows)))))

(defun zettel-store-backlinks (store card-id &optional card-title)
  "Return hydrated cards linking to CARD-ID or CARD-TITLE via `card_links'."
  (let* ((db (zettel--ensure-db store))
         (targets (delq nil
                        (delete-dups
                         (list (and (stringp card-id) (not (string-empty-p card-id))
                                    (downcase card-id))
                               (and (stringp card-title)
                                    (not (string-empty-p (string-trim card-title)))
                                    (downcase (string-trim card-title)))))))
         (src-ids
          (when targets
            (delq nil
                  (delete-dups
                   (mapcar
                    (lambda (r) (plist-get r :source_id))
                    (etaf-db-select
                     db 'card_links
                     :columns '(:source_id)
                     :where (list 'and
                                  (list 'in :target_lower targets)
                                  (list '!= :source_id card-id)))))))))
    (when src-ids
      (mapcar #'zettel--hydrate-row
              (etaf-db-select
               db 'cards
               :columns '(:id :relpath :mtime :size :title :source :tags
                          :links :excerpt :pinned :archived :created :updated)
               :where (list 'in :id src-ids)
               :order-by '((:pinned . desc) (:updated . desc)))))))

(defun zettel-store-cards-by-tag (store tag)
  "Return hydrated cards carrying TAG (or hierarchical prefix TAG/...) in STORE."
  (let* ((db (zettel--ensure-db store))
         (prefix (concat tag "/%"))
         (ids (delete-dups
               (mapcar (lambda (r) (plist-get r :card_id))
                       (etaf-db-select
                        db 'card_tags
                        :columns '(:card_id)
                        :where (list 'or
                                     (list '= :tag tag)
                                     (list 'like :tag prefix)))))))
    (when ids
      (mapcar #'zettel--hydrate-row
              (etaf-db-select
               db 'cards
               :columns '(:id :relpath :mtime :size :title :source :tags
                          :links :excerpt :pinned :archived :created :updated)
               :where (list 'in :id ids)
               :order-by '((:pinned . desc) (:updated . desc)))))))

(defun zettel-store-read-card (store id)
  "Read single disk Markdown card ID from STORE without scanning all rows."
  (let ((db (zettel--ensure-db store)))
    (when-let* ((row (etaf-db-select-one
                      db 'cards
                      :columns '(:id :relpath :mtime :size :title :source
                                 :tags :links :excerpt :pinned :archived
                                 :created :updated)
                      :where (list '= :id id)))
                (hit (zettel--hydrate-row row)))
      (let* ((abs (expand-file-name (plist-get hit :relpath)
                                    (plist-get store :root)))
             (raw (if (file-readable-p abs) (zettel--read-file-text abs) ""))
             (parsed (zettel-parse-markdown raw)))
        (append (list :body (plist-get parsed :body)
                      :raw-meta (plist-get parsed :meta))
                hit)))))

(defun zettel-store-write-card (store card &optional extra-meta)
  "Write CARD plist to disk in STORE and upsert its SQLite rows in O(1)."
  (let* ((root (plist-get store :root))
         (id (or (plist-get card :id) (zettel--generate-id)))
         (now (zettel--now-string))
         (group (zettel-normalize-group (plist-get card :group)))
         (rel (or (plist-get card :relpath)
                  (if group (format "%s/%s.md" group id) (concat id ".md"))))
         (eff-group (zettel-relpath-group rel))
         (abs (expand-file-name rel root))
         (created (or (plist-get card :created) now))
         (updated (or (plist-get card :updated) now))
         (body (string-trim-right (or (plist-get card :body) "")))
         (fm-tags (zettel-extract-frontmatter-tags extra-meta))
         (full-card (append (list :id id
                                  :relpath rel
                                  :group eff-group
                                  :body body
                                  :created created
                                  :updated updated)
                            card))
         (md (zettel-format-markdown full-card extra-meta)))
    (zettel--write-file-text abs md)
    (when eff-group
      (zettel--record-store-groups store (list eff-group)))
    (let* ((db (zettel--ensure-db store))
           (attrs (file-attributes abs))
           (mtime (if attrs
                      (truncate (float-time (file-attribute-modification-time attrs)))
                    (truncate (float-time))))
           (size (if attrs (file-attribute-size attrs) (string-bytes md)))
           (row (zettel--build-index-row
                 id rel mtime size
                 (or (plist-get full-card :title) "")
                 (plist-get full-card :source)
                 body
                 (plist-get full-card :pinned)
                 (plist-get full-card :archived)
                 created updated fm-tags)))
      (etaf-db-with-transaction db
        (zettel--upsert-card-and-relations db row))
      (zettel--hydrate-row row))))

(defun zettel-store-ensure-group (store group)
  "Create folder GROUP directory on disk under STORE and return normalized path."
  (let ((norm (zettel-normalize-group group)))
    (unless norm
      (signal 'zettel-error (list "Group name cannot be empty")))
    (make-directory (expand-file-name norm (plist-get store :root)) t)
    (zettel--record-store-groups store (list norm))
    norm))

(defun zettel-store-move-card (store id target-group &optional exact-relpath)
  "Move card ID's `.md' file into TARGET-GROUP (nil = root) in O(1).
Optional EXACT-RELPATH restores an exact relative path during undo."
  (let* ((db (zettel--ensure-db store))
         (root (plist-get store :root))
         (norm-group (zettel-normalize-group target-group))
         (row (etaf-db-select-one
               db 'cards
               :columns '(:id :relpath :mtime :size :title :source :tags
                          :links :excerpt :body :pinned :archived
                          :created :updated)
               :where (list '= :id id))))
    (unless row
      (signal 'zettel-error (list (format "Card not found: %s" id))))
    (let* ((old-rel (plist-get row :relpath))
           (base-name (file-name-nondirectory old-rel))
           (pref-rel (or exact-relpath
                         (if norm-group
                             (concat norm-group "/" base-name)
                           base-name)))
           (new-rel
            (if (or (equal pref-rel old-rel)
                    (not (file-exists-p (expand-file-name pref-rel root))))
                pref-rel
              (let ((id-file (concat id ".md")))
                (if norm-group (concat norm-group "/" id-file) id-file)))))
      (if (equal new-rel old-rel)
          (zettel--hydrate-row row)
        (let ((old-abs (expand-file-name old-rel root))
              (new-abs (expand-file-name new-rel root)))
          (make-directory (file-name-directory new-abs) t)
          (when (file-exists-p old-abs)
            (rename-file old-abs new-abs t))
          (when-let* ((eff-g (zettel-relpath-group new-rel)))
            (zettel--record-store-groups store (list eff-g)))
          (let* ((attrs (file-attributes new-abs))
                 (mtime (if attrs
                            (truncate
                             (float-time (file-attribute-modification-time attrs)))
                          (plist-get row :mtime)))
                 (next-row (append (list :relpath new-rel :mtime mtime) row)))
            (etaf-db-with-transaction db
              (etaf-db-upsert db 'cards next-row))
            (zettel--hydrate-row next-row)))))))

(defun zettel-store-prune-group-dir (store group)
  "Remove empty directories under folder GROUP (and empty parents) in STORE."
  (let* ((root (file-name-as-directory
                (expand-file-name (plist-get store :root))))
         (norm (zettel-normalize-group group))
         (target (and norm (expand-file-name norm root))))
    (when (and target (file-directory-p target))
      (cl-labels
          ((prune-down (dir)
             (when (and (file-directory-p dir) (not (file-symlink-p dir)))
               (dolist (entry (directory-files dir nil "\\`[^.]"))
                 (let ((sub (expand-file-name entry dir)))
                   (when (file-directory-p sub)
                     (prune-down sub))))
               ;; Remove innocuous OS metadata if it is the sole obstacle, else only delete truly empty dir:
               (let ((ds (expand-file-name ".DS_Store" dir)))
                 (when (file-exists-p ds) (delete-file ds)))
               (when (null (directory-files dir nil "\\`[^.]\\|\\`\\.[^.]"))
                 (delete-directory dir)))))
        (prune-down target))
      ;; Also prune now-empty ancestor group directories up toward ROOT:
      (let ((anc (file-name-directory (directory-file-name target))))
        (while (and anc
                    (not (equal (file-name-as-directory anc) root))
                    (string-prefix-p root (file-name-as-directory anc))
                    (file-directory-p anc))
          (let ((ds (expand-file-name ".DS_Store" anc)))
            (when (file-exists-p ds) (delete-file ds)))
          (if (null (directory-files anc nil "\\`[^.]\\|\\`\\.[^.]"))
              (progn
                (delete-directory anc)
                (setq anc (file-name-directory (directory-file-name anc))))
            (setq anc nil)))))
    (plist-put store :disk-groups
               (plist-get (zettel--walk-workspace root) :groups))))

(defun zettel-store-delete-hard (store id &optional known-relpath)
  "Permanently delete card ID's `.md' file and SQLite rows from STORE in O(1)."
  (let* ((db (zettel--ensure-db store))
         (rel (or known-relpath
                  (plist-get (etaf-db-select-one db 'cards
                                                 :columns '(:relpath)
                                                 :where (list '= :id id))
                             :relpath)))
         (abs (and rel (expand-file-name rel (plist-get store :root)))))
    (when rel
      (when (and abs (file-exists-p abs))
        (delete-file abs))
      (etaf-db-with-transaction db
        (zettel--delete-card-and-relations db id))
      t)))

(provide 'zettel-store)
;;; zettel-store.el ends here
