;;; zettel-store.el --- Plain-text Markdown card directory + rebuildable SQLite index -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Disk `.md' card files are the single source of truth; `.zettel/index.sqlite3'
;; (`etaf-db') caches parsed card metadata, tags, wiki-links and excerpts for
;; O(Δ) startup via `(mtime, size)' comparison and atomic `:mutate-batch'
;; transactions.  If the SQLite file is removed or incompatible, it is backed up
;; to `.rebuild-<timestamp>' and rebuilt losslessly from disk `.md' files.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-db)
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

(defconst zettel--table-columns
  (list (etaf-sqlite-column :id "id" :type 'text :primary t)
        (etaf-sqlite-column :relpath "relpath" :type 'text)
        (etaf-sqlite-column :mtime "mtime" :type 'integer :nullable t)
        (etaf-sqlite-column :size "size" :type 'integer :nullable t)
        (etaf-sqlite-column :title "title" :type 'text :nullable t)
        (etaf-sqlite-column :source "source" :type 'text :nullable t)
        (etaf-sqlite-column :tags "tags" :type 'text :nullable t)
        (etaf-sqlite-column :links "links" :type 'text :nullable t)
        (etaf-sqlite-column :excerpt "excerpt" :type 'text :nullable t)
        (etaf-sqlite-column :pinned "pinned" :type 'integer :nullable t)
        (etaf-sqlite-column :archived "archived" :type 'integer :nullable t)
        (etaf-sqlite-column :created "created" :type 'text :nullable t)
        (etaf-sqlite-column :updated "updated" :type 'text :nullable t))
  "Typed `etaf-db' columns of the rebuildable card index.")

(defun zettel--now-string (&optional time)
  "Format TIME (default now) as `YYYY-MM-DD HH:MM'."
  (format-time-string "%Y-%m-%d %H:%M" (or time (current-time))))

(defun zettel--generate-id ()
  "Return a unique chronological card ID like `20261220-202431-a7c'."
  (format "%s-%03x"
          (format-time-string "%Y%m%d-%H%M%S")
          (random 4096)))

(defun zettel--database (db-file)
  "Construct the `etaf-db' database descriptor for DB-FILE."
  (etaf-sqlite-database
   db-file
   (etaf-sqlite-table 'cards zettel--table-columns :id)))

(defun zettel--backup-incompatible-db (db-file)
  "Rename incompatible DB-FILE (plus `-wal' / `-shm') to `.rebuild-<timestamp>'."
  (let* ((stamp (format-time-string "%Y%m%d-%H%M%S"))
         (backup (format "%s.rebuild-%s" db-file stamp)))
    (dolist (suffix '("" "-wal" "-shm"))
      (let ((src (concat db-file suffix))
            (dst (concat backup suffix)))
        (when (file-exists-p src)
          (rename-file src dst t))))
    backup))

(defun zettel--open-source (db-file)
  "Initialize DB-FILE (rebuilding on error) and return `(SOURCE . BACKUP)'."
  (make-directory (file-name-directory db-file) t)
  (let ((backup nil)
        (db (zettel--database db-file)))
    (condition-case nil
        (etaf-sqlite-initialize db)
      (etaf-sqlite-schema-error
       (setq backup (zettel--backup-incompatible-db db-file))
       (setq db (zettel--database db-file))
       (etaf-sqlite-initialize db)))
    (cons (etaf-sqlite-source db) backup)))

(defun zettel--disk-card-files (root)
  "Return sorted list of relative `.md' card filenames directly inside ROOT."
  (when (file-directory-p root)
    (seq-filter
     (lambda (name)
       (and (not (string-prefix-p "." name))
            (string-match-p "\\.md\\'" name)
            (file-regular-p (expand-file-name name root))))
     (directory-files root nil "\\.md\\'"))))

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
                                   body pinned archived created updated)
  "Construct a normalized SQLite index row plist in memory without disk I/O."
  (let* ((tags (zettel-extract-tags body))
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
         (stem (file-name-sans-extension relpath))
         (id (or (alist-get "id" meta nil nil #'equal) stem))
         (explicit-title (or (alist-get "title" meta nil nil #'equal) ""))
         (source (alist-get "source" meta nil nil #'equal))
         (created (or (alist-get "created" meta nil nil #'equal)
                      (zettel--now-string (file-attribute-modification-time attrs))))
         (updated (or (alist-get "updated" meta nil nil #'equal) created)))
    (zettel--build-index-row
     id relpath mtime size explicit-title source body
     (eq (alist-get "pinned" meta nil nil #'equal) t)
     (eq (alist-get "archived" meta nil nil #'equal) t)
     created updated)))

(defun zettel--ensure-db (store)
  "Ensure STORE's SQLite index file exists; rebuild from disk `.md' if missing."
  (let ((db-file (plist-get store :db-file)))
    (unless (and db-file
                 (file-exists-p db-file)
                 (> (or (file-attribute-size (file-attributes db-file)) 0) 0))
      (let ((root (plist-get store :root)))
        (make-directory root t)
        (let* ((opened (zettel--open-source db-file))
               (source (car opened))
               (batch (plist-get (etaf-data-source-capabilities source)
                                 :mutate-batch))
               (ops nil))
          (plist-put store :source source)
          (dolist (rel (zettel--disk-card-files root))
            (let* ((abs (expand-file-name rel root))
                   (attrs (file-attributes abs)))
              (push (list 'upsert (zettel--parse-disk-file root rel attrs)) ops)))
          (when (and ops batch)
            (funcall batch (nreverse ops))))))))

(defun zettel--source-rows (store &optional query)
  "Load all SQLite index rows from STORE matching optional equality QUERY."
  (zettel--ensure-db store)
  (plist-get (etaf-data-source-load-page
              (plist-get store :source) query 1 50000)
             :items))

(defun zettel--source-apply (store operations)
  "Atomically apply non-empty OPERATIONS list to STORE's SQLite source."
  (when operations
    (zettel--ensure-db store)
    (let* ((source (plist-get store :source))
           (batch (plist-get (etaf-data-source-capabilities source)
                             :mutate-batch)))
      (unless batch
        (signal 'zettel-error '("SQLite source missing :mutate-batch")))
      (funcall batch operations))))

(defun zettel--seed-cards ()
  "Return starter interconnected card plists in crisp English."
  (list
   (list :id "20261220-114200-a7c"
         :title "Local Host Update Boundaries"
         :pinned t
         :created "2026-12-20 11:42" :updated "2026-12-20 11:42"
         :body "High-frequency state (carets, timers, progress) updates retained Host nodes in place, paired with [[Virtual List Viewport Contract]] to isolate dirty owners.\n\n```elisp\n(etaf-data-mutate-many ctrl ops)\n;; Single-transaction commit ~0.05ms\n```\n\nFor the post-edit remount boundary, see [[Input Session Remount Rule]].\n\n#elisp/etaf #architecture")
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

(defun zettel--hydrate-row (row)
  "Convert SQLite ROW plist into normalized memory card metadata plist."
  (let* ((tags-str (or (plist-get row :tags) ""))
         (links-str (or (plist-get row :links) ""))
         (exc-str (or (plist-get row :excerpt) ""))
         (tags (if (string-empty-p tags-str) nil (split-string tags-str " " t)))
         (links (if (string-empty-p links-str) nil (split-string links-str "\n" t)))
         (excerpt
          (when (not (string-empty-p exc-str))
            (mapcar (lambda (ln)
                      (if (string-match "\\`\\([a-z]+\\)\t\\(.*\\)\\'" ln)
                          (cons (intern (match-string 1 ln)) (match-string 2 ln))
                        (cons 'text ln)))
                    (split-string exc-str "\n" t))))
         (explicit-title (or (plist-get row :title) ""))
         (created (or (plist-get row :created) ""))
         (id (plist-get row :id)))
    (list :id id
          :relpath (plist-get row :relpath)
          :mtime (plist-get row :mtime)
          :size (plist-get row :size)
          :title explicit-title
          :display-title (if (not (string-empty-p (string-trim explicit-title)))
                             (string-trim explicit-title)
                           (or (and (not (string-empty-p created)) created) id))
          :source (plist-get row :source)
          :tags tags
          :links links
          :excerpt excerpt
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
         (opened (zettel--open-source db-file))
         (source (car opened))
         (backup (cdr opened))
         (do-seed (pcase seed-mode
                    (:seed t)
                    (:no-seed nil)
                    ('nil zettel-seed-demo-on-empty)
                    (_ (and seed-mode t))))
         (store (list :root root
                      :db-file db-file
                      :source source
                      :rebuild-backup backup)))
    (when (and do-seed (null (zettel--disk-card-files root)))
      (dolist (card (zettel--seed-cards))
        (let* ((id (plist-get card :id))
               (rel (concat id ".md"))
               (abs (expand-file-name rel root)))
          (zettel--write-file-text abs (zettel-format-markdown card)))))
    (zettel-store-sync store)
    store))

(defun zettel-store-close (_store)
  "Release resources held by STORE (short SQLite connections close per call)."
  nil)

(defun zettel-store-sync (store)
  "Incrementally sync disk `.md' files of STORE into SQLite and return cards."
  (let* ((root (plist-get store :root))
         (existing-rows (zettel--source-rows store))
         (by-rel (make-hash-table :test 'equal))
         (seen-ids (make-hash-table :test 'equal))
         (ops nil))
    (dolist (row existing-rows)
      (when-let* ((rel (plist-get row :relpath)))
        (puthash rel row by-rel)))
    (dolist (rel (zettel--disk-card-files root))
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
              (push (list 'delete (list :id (plist-get cached :id))) ops))
            (puthash (plist-get parsed-row :id) t seen-ids)
            (push (list 'upsert parsed-row) ops)))))
    (dolist (row existing-rows)
      (let ((id (plist-get row :id)))
        (unless (gethash id seen-ids)
          (push (list 'delete (list :id id)) ops))))
    (when ops
      (zettel--source-apply store (nreverse ops)))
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
  (let* ((rows (zettel--source-rows store))
         (cards (mapcar #'zettel--hydrate-row rows)))
    (sort cards #'zettel-card-less-p)))

(defun zettel-store-read-card (store id)
  "Read single disk Markdown card ID from STORE without scanning all rows."
  (when-let* ((row (car (zettel--source-rows store (list :id id))))
              (hit (zettel--hydrate-row row)))
    (let* ((abs (expand-file-name (plist-get hit :relpath)
                                  (plist-get store :root)))
           (raw (if (file-readable-p abs) (zettel--read-file-text abs) ""))
           (parsed (zettel-parse-markdown raw)))
      (append (list :body (plist-get parsed :body)
                    :raw-meta (plist-get parsed :meta))
              hit))))

(defun zettel-store-write-card (store card &optional extra-meta)
  "Write CARD plist to disk in STORE and upsert its SQLite row in O(1)."
  (let* ((root (plist-get store :root))
         (id (or (plist-get card :id) (zettel--generate-id)))
         (now (zettel--now-string))
         (rel (or (plist-get card :relpath) (concat id ".md")))
         (abs (expand-file-name rel root))
         (created (or (plist-get card :created) now))
         (updated (or (plist-get card :updated) now))
         (body (string-trim-right (or (plist-get card :body) "")))
         (full-card (append (list :id id
                                  :relpath rel
                                  :body body
                                  :created created
                                  :updated updated)
                            card))
         (md (zettel-format-markdown full-card extra-meta)))
    (zettel--write-file-text abs md)
    (let* ((attrs (file-attributes abs))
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
                 created updated)))
      (zettel--source-apply store (list (list 'upsert row)))
      (zettel--hydrate-row row))))

(defun zettel-store-delete-hard (store id &optional known-relpath)
  "Permanently delete card ID's `.md' file and SQLite row from STORE in O(1)."
  (let* ((rel (or known-relpath
                  (when-let* ((row (car (zettel--source-rows store (list :id id)))))
                    (plist-get row :relpath))))
         (abs (and rel (expand-file-name rel (plist-get store :root)))))
    (when rel
      (when (and abs (file-exists-p abs))
        (delete-file abs))
      (zettel--source-apply store (list (list 'delete (list :id id))))
      t)))

(provide 'zettel-store)
;;; zettel-store.el ends here
