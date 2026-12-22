;;; tabella-store.el --- Dual-track plain-text + etaf-db SQLite store for Tabella -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Single source of truth lives on disk as Git-friendly plain text:
;;   .tabella/workspace.json
;;   pages/**/*.md             (or pre-existing plain *.md files)
;;   bases/<slug>/base.json    (schema + named views)
;;   bases/<slug>/rows.jsonl   (unmaterialized light rows, one JSON per line)
;;   bases/<slug>/items/*.md   (materialized record pages)
;;
;; `.tabella/index.sqlite3' is a rebuildable `etaf-db' SQLite index with 6
;; tables (`meta', `files', `pages', `bases', `records', `links').  Deleting
;; the SQLite file and reopening rebuilds it 100% losslessly from disk text.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-db)
(require 'tabella-theme)
(require 'tabella-frontmatter)
(require 'tabella-schema)

(defconst tabella-store-schema-version 1
  "SQLite index schema version.")

;;; ---------------------------------------------------------------------------
;;; JSON helpers (Emacs 29.1 portable, explicit empty arrays via vectors)
;;; ---------------------------------------------------------------------------

(defun tabella--json-decode (text)
  "Parse JSON TEXT into alists, lists, nil (null) and :false."
  (when (and (stringp text) (not (string-empty-p (string-trim text))))
    (json-parse-string text
                       :object-type 'alist
                       :array-type 'list
                       :null-object nil
                       :false-object :false)))

(defun tabella--json-prepare (val &optional list-as-array)
  "Prepare Elisp VAL for `json-serialize' with explicit null and false tokens.
When LIST-AS-ARRAY is non-nil, encode nil as an empty JSON vector."
  (cond
   ((null val) (if list-as-array [] :null))
   ((eq val t) t)
   ((eq val :false) :false)
   ((vectorp val)
    (vconcat (mapcar (lambda (x) (tabella--json-prepare x)) val)))
   ((and (consp val) (consp (car val)) (symbolp (caar val)))
    ;; Alist representing a JSON object
    (let ((array-keys '(favorites properties options views field_settings
                        rules sorts hidden_group_ids tags)))
      (mapcar (lambda (pair)
                (let* ((k (car pair))
                       (v (cdr pair))
                       (as-arr (or (memq k array-keys)
                                   (and (consp v) (not (and (consp (car v))
                                                            (symbolp (caar v))))))))
                  (cons k (tabella--json-prepare v as-arr))))
              val)))
   ((listp val)
    (vconcat (mapcar (lambda (x) (tabella--json-prepare x)) val)))
   ((symbolp val) (symbol-name val))
   (t val)))

(defun tabella--json-encode (val &optional pretty)
  "Encode Elisp VAL into a UTF-8 JSON string (indented when PRETTY is non-nil)."
  (let ((raw (decode-coding-string
              (json-serialize (tabella--json-prepare val)
                              :null-object :null
                              :false-object :false)
              'utf-8-unix)))
    (if (not pretty)
        raw
      (with-temp-buffer
        (insert raw)
        (json-pretty-print-buffer)
        (concat (string-trim-right (buffer-string)) "\n")))))

;;; ---------------------------------------------------------------------------
;;; Atomic file I/O & fingerprints
;;; ---------------------------------------------------------------------------

(defun tabella--read-file-string (path)
  "Read UTF-8 file PATH as string, or nil if absent."
  (when (file-readable-p path)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (insert-file-contents path))
      (buffer-string))))

(defun tabella--write-atomic (path content)
  "Atomically write UTF-8 CONTENT to PATH via same-directory temp file."
  (let* ((dir (file-name-directory path))
         (tmp (expand-file-name
               (format ".tabella-tmp-%d-%x" (emacs-pid) (random 1000000))
               dir)))
    (when dir (make-directory dir t))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix)
                (write-region-inhibit-fsync nil))
            (write-region content nil tmp nil 'silent))
          (rename-file tmp path t))
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun tabella--file-stat (abs-path)
  "Return plist (:mtime INT :size INT) for ABS-PATH, or nil if missing."
  (when-let* ((attrs (file-attributes abs-path 'integer)))
    (list :mtime (floor (float-time (file-attribute-modification-time attrs)))
          :size (file-attribute-size attrs))))

(defun tabella--sha256 (text)
  "Return SHA-256 hex digest of UTF-8 TEXT."
  (secure-hash 'sha256 (encode-coding-string (or text "") 'utf-8-unix)))

;;; ---------------------------------------------------------------------------
;;; SQLite schema (6 etaf-db tables with explicit primary keys)
;;; ---------------------------------------------------------------------------

(defun tabella--meta-table ()
  (etaf-sqlite-table
   'meta
   (list (etaf-sqlite-column :key "key" :type 'text :primary t)
         (etaf-sqlite-column :value "value" :type 'text :nullable t))
   :key))

(defun tabella--files-table ()
  (etaf-sqlite-table
   'files
   (list (etaf-sqlite-column :relpath "relpath" :type 'text :primary t)
         (etaf-sqlite-column :kind "kind" :type 'text)
         (etaf-sqlite-column :entity_id "entity_id" :type 'text :nullable t)
         (etaf-sqlite-column :mtime "mtime" :type 'integer)
         (etaf-sqlite-column :size "size" :type 'integer)
         (etaf-sqlite-column :sha256 "sha256" :type 'text))
   :relpath))

(defun tabella--pages-table ()
  (etaf-sqlite-table
   'pages
   (list (etaf-sqlite-column :id "id" :type 'text :primary t)
         (etaf-sqlite-column :title "title" :type 'text)
         (etaf-sqlite-column :parent_id "parent_id" :type 'text :nullable t)
         (etaf-sqlite-column :base_id "base_id" :type 'text :nullable t)
         (etaf-sqlite-column :relpath "relpath" :type 'text)
         (etaf-sqlite-column :icon "icon" :type 'text :nullable t)
         (etaf-sqlite-column :pinned "pinned" :type 'integer :nullable t)
         (etaf-sqlite-column :archived "archived" :type 'integer :nullable t)
         (etaf-sqlite-column :sort_order "sort_order" :type 'integer :nullable t)
         (etaf-sqlite-column :props_json "props_json" :type 'text :nullable t)
         (etaf-sqlite-column :excerpt "excerpt" :type 'text :nullable t)
         (etaf-sqlite-column :search_text "search_text" :type 'text :nullable t)
         (etaf-sqlite-column :created_at "created_at" :type 'text :nullable t)
         (etaf-sqlite-column :updated_at "updated_at" :type 'text :nullable t))
   :id))

(defun tabella--bases-table ()
  (etaf-sqlite-table
   'bases
   (list (etaf-sqlite-column :id "id" :type 'text :primary t)
         (etaf-sqlite-column :slug "slug" :type 'text)
         (etaf-sqlite-column :title "title" :type 'text)
         (etaf-sqlite-column :description "description" :type 'text :nullable t)
         (etaf-sqlite-column :parent_id "parent_id" :type 'text :nullable t)
         (etaf-sqlite-column :icon "icon" :type 'text :nullable t)
         (etaf-sqlite-column :pinned "pinned" :type 'integer :nullable t)
         (etaf-sqlite-column :archived "archived" :type 'integer :nullable t)
         (etaf-sqlite-column :sort_order "sort_order" :type 'integer :nullable t)
         (etaf-sqlite-column :relpath "relpath" :type 'text)
         (etaf-sqlite-column :schema_json "schema_json" :type 'text)
         (etaf-sqlite-column :views_json "views_json" :type 'text)
         (etaf-sqlite-column :active_view_id "active_view_id" :type 'text :nullable t)
         (etaf-sqlite-column :open_pages_in "open_pages_in" :type 'text :nullable t)
         (etaf-sqlite-column :created_at "created_at" :type 'text :nullable t)
         (etaf-sqlite-column :updated_at "updated_at" :type 'text :nullable t))
   :id))

(defun tabella--records-table ()
  (etaf-sqlite-table
   'records
   (list (etaf-sqlite-column :id "id" :type 'text :primary t)
         (etaf-sqlite-column :base_id "base_id" :type 'text)
         (etaf-sqlite-column :title "title" :type 'text)
         (etaf-sqlite-column :page_id "page_id" :type 'text :nullable t)
         (etaf-sqlite-column :relpath "relpath" :type 'text)
         (etaf-sqlite-column :sort_order "sort_order" :type 'integer :nullable t)
         (etaf-sqlite-column :values_json "values_json" :type 'text)
         (etaf-sqlite-column :search_text "search_text" :type 'text :nullable t)
         (etaf-sqlite-column :archived "archived" :type 'integer :nullable t)
         (etaf-sqlite-column :created_at "created_at" :type 'text :nullable t)
         (etaf-sqlite-column :updated_at "updated_at" :type 'text :nullable t))
   :id))

(defun tabella--links-table ()
  (etaf-sqlite-table
   'links
   (list (etaf-sqlite-column :id "id" :type 'text :primary t)
         (etaf-sqlite-column :source_id "source_id" :type 'text)
         (etaf-sqlite-column :target_ref "target_ref" :type 'text)
         (etaf-sqlite-column :target_id "target_id" :type 'text :nullable t)
         (etaf-sqlite-column :kind "kind" :type 'text))
   :id))

(defconst tabella--tables
  '((meta . tabella--meta-table)
    (files . tabella--files-table)
    (pages . tabella--pages-table)
    (bases . tabella--bases-table)
    (records . tabella--records-table)
    (links . tabella--links-table))
  "SQLite table descriptors for Tabella index.")

(defun tabella--store-source-of (store table)
  (or (cdr (assq table (plist-get store :sources)))
      (signal 'tabella-error (list (format "Unknown table %S" table)))))

(defun tabella--store-rows (store table &optional query)
  "Load all rows from TABLE matching equality QUERY."
  (plist-get (etaf-data-source-load-page
              (tabella--store-source-of store table) query 1 50000)
             :items))

(defun tabella--store-apply (store table operations)
  "Atomically apply non-empty OPERATIONS list to TABLE via `:mutate-batch'."
  (when operations
    (let* ((source (tabella--store-source-of store table))
           (batch (plist-get (etaf-data-source-capabilities source) :mutate-batch)))
      (unless batch
        (signal 'tabella-error (list (format "No atomic batch on %S" table))))
      (funcall batch operations))))

;;; ---------------------------------------------------------------------------
;;; Store Lifecycle & Bootstrap
;;; ---------------------------------------------------------------------------

(defun tabella--store-open-sqlite (root)
  "Initialize `.tabella/index.sqlite3' under ROOT and return sources alist."
  (let* ((meta-dir (expand-file-name ".tabella" root))
         (db-file (expand-file-name "index.sqlite3" meta-dir)))
    (make-directory meta-dir t)
    (cons db-file
          (mapcar (lambda (entry)
                    (let ((db (etaf-sqlite-database db-file (funcall (cdr entry)))))
                      (etaf-sqlite-initialize db)
                      (cons (car entry) (etaf-sqlite-source db))))
                  tabella--tables))))

(defun tabella--directory-empty-workspace-p (root)
  "Return non-nil when ROOT has no workspace.json, pages, bases, or .md files."
  (and (not (file-exists-p (expand-file-name ".tabella/workspace.json" root)))
       (not (file-directory-p (expand-file-name "pages" root)))
       (not (file-directory-p (expand-file-name "bases" root)))
       (null (directory-files root nil "\\.md\\'" t))))

(defun tabella-store-bootstrap-demo (root)
  "Seed ROOT with a starter Tabella workspace matching the approved mockups."
  (let* ((now (tabella-now-iso))
         (ws-json `((schema_version . 1)
                    (id . "ws_personal_hub")
                    (name . "Personal Hub")
                    (home_page_id . "pg_home")
                    (default_page_dir . "pages")
                    (favorites . ("pg_mvp" "base_projects"))))
         (base (tabella-schema-default-projects-base)))
    (make-directory (expand-file-name ".tabella" root) t)
    (make-directory (expand-file-name "pages/guides" root) t)
    (make-directory (expand-file-name "bases/projects/items" root) t)
    (make-directory (expand-file-name "assets" root) t)
    ;; .gitignore suggestion
    (let ((gi (expand-file-name ".gitignore" root)))
      (unless (file-exists-p gi)
        (tabella--write-atomic gi ".tabella/index.sqlite3*\n")))
    (tabella--write-atomic
     (expand-file-name ".tabella/workspace.json" root)
     (tabella--json-encode ws-json t))
    ;; Starter Pages
    (tabella--write-atomic
     (expand-file-name "pages/home.md" root)
     (concat
      "---\n"
      "title: Home\n"
      "tabella.id: pg_home\n"
      "tabella.order: 10\n"
      "tabella.icon: \"⌂\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "---\n\n"
      "> [!NOTE]\n"
      "> 欢迎使用 **Tabella**：所有页面与数据表以纯文本存在本机目录，随时可纳入 Git 版本控制。\n\n"
      "## 快速上手\n\n"
      "- 按 `w` 聚焦左侧导航树，`t` 回到主画布，`\\` 收起侧栏。\n"
      "- 按 `C-k` 打开全局命令面板秒搜页面、数据表与记录。\n"
      "- 点击下方链接跳转到 [[pg_mvp|Tabella MVP 架构设计]] 或打开左侧 `Projects` 数据表。\n"))
    (tabella--write-atomic
     (expand-file-name "pages/engineering.md" root)
     (concat
      "---\n"
      "title: Engineering\n"
      "tabella.id: pg_eng\n"
      "tabella.order: 20\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "---\n\n"
      "工程设计文档目录，收录核心架构决策与同步协议。\n\n"
      "- [[pg_mvp|Tabella MVP 架构设计]]\n"
      "- [[pg_sync|双轨存储同步协议]]\n"
      "- [[pg_keys|键盘导航与无障碍]]\n"))
    (tabella--write-atomic
     (expand-file-name "pages/guides/sync-protocol.md" root)
     (concat
      "---\n"
      "title: 双轨存储同步协议\n"
      "tabella.id: pg_sync\n"
      "tabella.parent: pg_eng\n"
      "tabella.order: 110\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "---\n\n"
      "磁盘纯文本（Markdown + `base.json` + `rows.jsonl`）是唯一权威真源；`.tabella/index.sqlite3` 为本地 `etaf-db` 派生索引，删除后可 100% 无损重建。\n"))
    (tabella--write-atomic
     (expand-file-name "pages/guides/keyboard.md" root)
     (concat
      "---\n"
      "title: 键盘导航与无障碍\n"
      "tabella.id: pg_keys\n"
      "tabella.parent: pg_eng\n"
      "tabella.order: 120\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "---\n\n"
      "遵循 ETAF 统一键盘契约：`w` / `t` / `r` 大区直达、`1~9` 视口编号、`C-k` 全局命令面板、`?` 现场帮助。\n"))
    ;; Starter Base: Projects
    (tabella--write-atomic
     (expand-file-name "bases/projects/base.json" root)
     (tabella--json-encode base t))
    ;; Materialized Base Records (items/*.md)
    (tabella--write-atomic
     (expand-file-name "bases/projects/items/rec_mvp-tabella-mvp.md" root)
     (concat
      "---\n"
      "title: Tabella MVP 架构设计\n"
      "tabella.id: pg_mvp\n"
      "tabella.parent: pg_eng\n"
      "tabella.base: base_projects\n"
      "tabella.order: 100\n"
      "tabella.pinned: true\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "status: In Progress\n"
      "priority: P0\n"
      "tags: [emacs, etaf]\n"
      "due: 2026-12-20\n"
      "done: false\n"
      "hours: 12.5\n"
      "---\n\n"
      "> [!NOTE]\n"
      "> **唯一真源原则**：磁盘 Markdown 与 `base.json` 为权威，SQLite 索引可随时无损重建。按 `e` 切入原生 Emacs buffer 写长文，按 `v` 开启左右分屏实时联动。\n\n"
      "## 里程碑检查单\n\n"
      "- [x] 完成 Notion 官方界面、AppFlowy 与 AFFiNE 源码拆解\n"
      "- [x] 锁死 `tabella.*` Frontmatter 与 6 张 `etaf-db` SQLite 索引表\n"
      "- [ ] 实机验收宽/中/窄/矮四档视口与 `emacs -nw` 终端降级\n\n"
      "```elisp\n"
      "(defun tabella-materialize-record (session record-id)\n"
      "  \"Atomic rows.jsonl -> items/<id>-<slug>.md promotion.\"\n"
      "  (tabella--store-promote-atomic (plist-get session :store) record-id))\n"
      "```\n\n"
      "相关文档：[[pg_sync|双轨存储同步协议]]\n"))
    (tabella--write-atomic
     (expand-file-name "bases/projects/items/rec_sync-dual-track.md" root)
     (concat
      "---\n"
      "title: 双轨存储同步与崩溃自愈\n"
      "tabella.id: rec_sync\n"
      "tabella.base: base_projects\n"
      "tabella.order: 200\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "status: In Progress\n"
      "priority: P0\n"
      "tags: [sqlite, git]\n"
      "due: 2026-12-22\n"
      "done: false\n"
      "hours: 8\n"
      "---\n\n"
      "通过 `(mtime, size, sha256)` 增量检测磁盘变更，物化过程先写临时文件再 `rename-file`。\n"))
    (tabella--write-atomic
     (expand-file-name "bases/projects/items/rec_table-view.md" root)
     (concat
      "---\n"
      "title: 极简 Table 视图与 Calculate 统计行\n"
      "tabella.id: rec_table\n"
      "tabella.base: base_projects\n"
      "tabella.order: 400\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "status: Todo\n"
      "priority: P0\n"
      "tags: [ui]\n"
      "due: 2026-12-26\n"
      "done: false\n"
      "hours: 6.25\n"
      "---\n\n"
      "无行号栏、极细水平分隔线、柔底药丸标签与三族表底汇总计算。\n"))
    (tabella--write-atomic
     (expand-file-name "bases/projects/items/rec_research.md" root)
     (concat
      "---\n"
      "title: 完成 Notion 与 AppFlowy 源码拆解\n"
      "tabella.id: rec_research\n"
      "tabella.base: base_projects\n"
      "tabella.order: 600\n"
      "tabella.icon: \"◫\"\n"
      (format "tabella.created: %s\n" now)
      (format "tabella.updated: %s\n" now)
      "status: Done\n"
      "priority: P0\n"
      "tags: [research]\n"
      "due: 2026-12-08\n"
      "done: true\n"
      "hours: 3.5\n"
      "---\n\n"
      "提炼出三态字段可见性、Calculate 三族统计与 Board 隐藏组折叠条。\n"))
    ;; Light unmaterialized Base rows (rows.jsonl)
    (let ((light-rows
           (list
            `((id . "rec_a11y") (title . "补齐键盘无障碍与 1~9 直达") (order . 300)
              (archived . :false) (created . ,now) (updated . ,now)
              (values . ((status . "Todo") (priority . "P1") (tags . ("a11y"))
                         (due . "2026-12-25") (done . :false) (hours . 4.5))))
            `((id . "rec_long") (title . "长标题截断测试：跨目录纯 Markdown 零侵入兼容验证") (order . 500)
              (archived . :false) (created . ,now) (updated . ,now)
              (values . ((status . "Todo") (priority . "P2") (tags . nil)
                         (due . nil) (done . :false) (hours . 3))))
            `((id . "rec_brand") (title . "确认独立产品命名 Tabella") (order . 700)
              (archived . :false) (created . ,now) (updated . ,now)
              (values . ((status . "Done") (priority . "P1") (tags . nil)
                         (due . "2026-12-08") (done . t) (hours . 1.5))))
            `((id . "rec_fm") (title . "核查 etaf-doc Frontmatter 解析器") (order . 800)
              (archived . :false) (created . ,now) (updated . ,now)
              (values . ((status . "Done") (priority . "P1") (tags . ("etaf"))
                         (due . "2026-12-08") (done . t) (hours . 3.5))))
            `((id . "rec_review_demo") (title . "复审窄屏看板折行与暗色对比度") (order . 900)
              (archived . :false) (created . :null) (updated . ,now)
              (values . ((status . "Review") (priority . "P1") (tags . ("ui"))
                         (due . "2026-12-18") (done . :false) (hours . 2)))))))
      (tabella--write-atomic
       (expand-file-name "bases/projects/rows.jsonl" root)
       (concat (mapconcat (lambda (r) (tabella--json-encode r nil)) light-rows "\n") "\n")))))

(defun tabella-store-open (directory &optional seed-demo)
  "Open Tabella workspace at DIRECTORY, syncing disk truth into SQLite index.
When SEED-DEMO is non-nil and DIRECTORY is empty, populate starter data."
  (let* ((root (file-name-as-directory (expand-file-name directory)))
         (_ (make-directory root t))
         (_ (when (and seed-demo (tabella--directory-empty-workspace-p root))
              (tabella-store-bootstrap-demo root)))
         (opened (tabella--store-open-sqlite root))
         (store (list :root root
                      :db-file (car opened)
                      :sources (cdr opened)
                      :body-cache (make-hash-table :test #'equal))))
    (tabella--store-apply
     store 'meta
     (list (list 'upsert (list :key "schema_version"
                               :value (number-to-string tabella-store-schema-version)))))
    (tabella-store-sync store)
    store))

(defun tabella-store-close (store)
  "Release resources held by STORE."
  (when-let* ((cache (plist-get store :body-cache)))
    (clrhash cache))
  nil)

;;; ---------------------------------------------------------------------------
;;; Disk Discovery & Incremental Sync
;;; ---------------------------------------------------------------------------

(defun tabella--collect-md-files (dir root)
  "Recursively collect relative paths of `.md' files under DIR relative to ROOT."
  (when (file-directory-p dir)
    (let ((res nil))
      (dolist (entry (directory-files dir t "\\`[^.]"))
        (let ((name (file-name-nondirectory entry)))
          (cond
           ((member name '(".git" ".jj" ".tabella" "assets" "node_modules")) nil)
           ((file-directory-p entry)
            (setq res (nconc res (tabella--collect-md-files entry root))))
           ((string-suffix-p ".md" name t)
            (push (file-relative-name entry root) res)))))
      res)))

(defun tabella--discover-files (root)
  "Discover all managed workspace files under ROOT as (RELPATH . KIND) alist."
  (let ((found nil)
        (ws-rel ".tabella/workspace.json")
        (bases-dir (expand-file-name "bases" root))
        (pages-dir (expand-file-name "pages" root)))
    (when (file-exists-p (expand-file-name ws-rel root))
      (push (cons ws-rel "workspace") found))
    ;; Bases
    (when (file-directory-p bases-dir)
      (dolist (bdir (directory-files bases-dir t "\\`[^.]"))
        (when (file-directory-p bdir)
          (let* ((bj (expand-file-name "base.json" bdir))
                 (rj (expand-file-name "rows.jsonl" bdir))
                 (idir (expand-file-name "items" bdir)))
            (when (file-exists-p bj)
              (push (cons (file-relative-name bj root) "base") found))
            (when (file-exists-p rj)
              (push (cons (file-relative-name rj root) "rows") found))
            (dolist (rel (tabella--collect-md-files idir root))
              (push (cons rel "item") found))))))
    ;; Pages (either inside pages/ or plain .md files at root for zero-friction folders)
    (dolist (rel (tabella--collect-md-files pages-dir root))
      (push (cons rel "page") found))
    (dolist (entry (directory-files root t "\\.md\\'" t))
      (when (file-regular-p entry)
        (push (cons (file-relative-name entry root) "page") found)))
    (dolist (entry (directory-files root t "\\`[^.]"))
      (let ((name (file-name-nondirectory entry)))
        (when (and (file-directory-p entry)
                   (not (member name '("pages" "bases" "assets" ".tabella" ".git" ".jj"))))
          (dolist (rel (tabella--collect-md-files entry root))
            (push (cons rel "page") found)))))
    (seq-uniq (nreverse found) (lambda (a b) (equal (car a) (car b))))))

(defun tabella--parse-md-entity (relpath kind content)
  "Parse Markdown CONTENT at RELPATH (KIND `page' or `item') into index plist."
  (let* ((fm (tabella-fm-split content))
         (entries (plist-get fm :entries))
         (body (plist-get fm :body))
         (id (or (let ((v (cdr (assoc "tabella.id" entries))))
                   (and (stringp v) (not (string-empty-p v)) v))
                 (concat "path:" relpath)))
         (title (tabella-fm-extract-title entries body relpath))
         (parent (let ((v (cdr (assoc "tabella.parent" entries))))
                   (and (stringp v) (not (string-empty-p v)) v)))
         (base-id (let ((v (cdr (assoc "tabella.base" entries))))
                    (and (stringp v) (not (string-empty-p v)) v)))
         (icon (let ((v (cdr (assoc "tabella.icon" entries))))
                 (and (stringp v) (not (string-empty-p v)) v)))
         (pinned (if (eq (cdr (assoc "tabella.pinned" entries)) t) 1 0))
         (archived (if (eq (cdr (assoc "tabella.archived" entries)) t) 1 0))
         (order (let ((v (cdr (assoc "tabella.order" entries))))
                  (if (numberp v) (truncate v) 500)))
         (created (let ((v (cdr (assoc "tabella.created" entries))))
                    (and (stringp v) v)))
         (updated (let ((v (cdr (assoc "tabella.updated" entries))))
                    (and (stringp v) v)))
         (user-props nil))
    ;; Infer base-id from bases/<slug>/items/... when omitted
    (when (and (equal kind "item") (null base-id)
               (string-match "\\`bases/\\([^/]+\\)/items/" relpath))
      (setq base-id (concat "base_" (match-string 1 relpath))))
    ;; Collect non-system user properties
    (dolist (pair entries)
      (let ((k (car pair))
            (v (cdr pair)))
        (unless (or (equal k "title") (string-prefix-p "tabella." k))
          (push (cons (intern k) v) user-props))))
    (setq user-props (nreverse user-props))
    (let* ((excerpt (tabella-fm-extract-excerpt body 160))
           (links (tabella-fm-extract-links body))
           (prop-str (mapconcat (lambda (p) (format "%s" (or (cdr p) ""))) user-props " "))
           (search-text (string-trim (concat title " " prop-str " " excerpt))))
      (list :id id
            :title title
            :parent_id parent
            :base_id base-id
            :relpath relpath
            :icon (or icon "◫")
            :pinned pinned
            :archived archived
            :sort_order order
            :props user-props
            :props_json (tabella--json-encode user-props nil)
            :excerpt excerpt
            :search_text search-text
            :created_at created
            :updated_at updated
            :links links))))

(defun tabella--parse-rows-jsonl (content)
  "Parse NDJSON CONTENT of `rows.jsonl' into a list of alists."
  (let ((res nil))
    (dolist (line (split-string (or content "") "\n" t))
      (let ((trimmed (string-trim line)))
        (unless (string-empty-p trimmed)
          (when-let* ((obj (ignore-errors (tabella--json-decode trimmed))))
            (push obj res)))))
    (nreverse res)))

(defun tabella-store-sync (store &optional force)
  "Incrementally sync disk files under STORE into SQLite index.
When FORCE is non-nil, re-parse all files regardless of mtime/size."
  (let* ((root (plist-get store :root))
         (discovered (tabella--discover-files root))
         (existing-files (make-hash-table :test #'equal))
         (seen-paths (make-hash-table :test #'equal))
         (file-ops nil)
         (page-ops nil)
         (base-ops nil)
         (rec-ops nil)
         (link-ops nil)
         (base-by-slug (make-hash-table :test #'equal))
         (item-ids-by-base (make-hash-table :test #'equal))
         (changed-any nil))
    (dolist (row (tabella--store-rows store 'files))
      (puthash (plist-get row :relpath) row existing-files))
    ;; Pass 1: workspace.json and base.json first so base slugs resolve cleanly
    (dolist (pair discovered)
      (let* ((rel (car pair))
             (kind (cdr pair))
             (abs (expand-file-name rel root))
             (stat (tabella--file-stat abs)))
        (puthash rel kind seen-paths)
        (when (and stat (member kind '("workspace" "base")))
          (let* ((prev (gethash rel existing-files))
                 (unchanged (and (not force) prev
                                 (eql (plist-get prev :mtime) (plist-get stat :mtime))
                                 (eql (plist-get prev :size) (plist-get stat :size)))))
            (when (equal kind "base")
              (when (string-match "\\`bases/\\([^/]+\\)/base\\.json\\'" rel)
                (let ((slug (match-string 1 rel)))
                  (if unchanged
                      (puthash slug (or (plist-get prev :entity_id) (concat "base_" slug)) base-by-slug)
                    (when-let* ((txt (tabella--read-file-string abs))
                                (obj (ignore-errors (tabella--json-decode txt))))
                      (setq changed-any t)
                      (let* ((bid (or (alist-get 'id obj) (concat "base_" slug)))
                             (sha (tabella--sha256 txt)))
                        (puthash slug bid base-by-slug)
                        (push (list 'upsert
                                    (list :id bid
                                          :slug (or (alist-get 'slug obj) slug)
                                          :title (or (alist-get 'title obj) slug)
                                          :description (alist-get 'description obj)
                                          :parent_id (alist-get 'parent_id obj)
                                          :icon (or (alist-get 'icon obj) "▤")
                                          :pinned (if (eq (alist-get 'pinned obj) t) 1 0)
                                          :archived (if (eq (alist-get 'archived obj) t) 1 0)
                                          :sort_order (or (alist-get 'order obj) 200)
                                          :relpath rel
                                          :schema_json (tabella--json-encode
                                                        (list (cons 'properties (alist-get 'properties obj))
                                                              (cons 'source (or (alist-get 'source obj) "local"))
                                                              (cons 'item_format (or (alist-get 'item_format obj) "markdown")))
                                                        nil)
                                          :views_json (tabella--json-encode (alist-get 'views obj) nil)
                                          :active_view_id (alist-get 'active_view_id obj)
                                          :open_pages_in (or (alist-get 'open_pages_in obj) "side_peek")
                                          :created_at (alist-get 'created obj)
                                          :updated_at (alist-get 'updated obj)))
                              base-ops)
                        (push (list 'upsert
                                    (list :relpath rel :kind kind :entity_id bid
                                          :mtime (plist-get stat :mtime)
                                          :size (plist-get stat :size)
                                          :sha256 sha))
                              file-ops)))))))
            (when (and (equal kind "workspace") (not unchanged))
              (when-let* ((txt (tabella--read-file-string abs)))
                (setq changed-any t)
                (tabella--store-apply
                 store 'meta
                 (list (list 'upsert (list :key "workspace_json" :value txt))))
                (push (list 'upsert
                            (list :relpath rel :kind kind :entity_id "workspace"
                                  :mtime (plist-get stat :mtime)
                                  :size (plist-get stat :size)
                                  :sha256 (tabella--sha256 txt)))
                      file-ops)))))))
    ;; Pass 2: pages and materialized items (*.md)
    (dolist (pair discovered)
      (let* ((rel (car pair))
             (kind (cdr pair))
             (abs (expand-file-name rel root))
             (stat (tabella--file-stat abs)))
        (when (and stat (member kind '("page" "item")))
          (let* ((prev (gethash rel existing-files))
                 (unchanged (and (not force) prev
                                 (eql (plist-get prev :mtime) (plist-get stat :mtime))
                                 (eql (plist-get prev :size) (plist-get stat :size)))))
            (when (and (equal kind "item")
                       (string-match "\\`bases/\\([^/]+\\)/items/" rel)
                       unchanged (plist-get prev :entity_id))
              (let ((bid (or (gethash (match-string 1 rel) base-by-slug)
                             (concat "base_" (match-string 1 rel)))))
                (puthash bid (cons (plist-get prev :entity_id) (gethash bid item-ids-by-base)) item-ids-by-base)))
            (unless unchanged
              (when-let* ((txt (tabella--read-file-string abs)))
                (setq changed-any t)
                (remhash rel (plist-get store :body-cache))
                (let* ((sha (tabella--sha256 txt))
                       (ent (tabella--parse-md-entity rel kind txt))
                       (eid (plist-get ent :id))
                       (bid (or (plist-get ent :base_id)
                                (when (and (equal kind "item")
                                           (string-match "\\`bases/\\([^/]+\\)/items/" rel))
                                  (gethash (match-string 1 rel) base-by-slug)))))
                  (push (list 'upsert
                              (list :id eid
                                    :title (plist-get ent :title)
                                    :parent_id (plist-get ent :parent_id)
                                    :base_id bid
                                    :relpath rel
                                    :icon (plist-get ent :icon)
                                    :pinned (plist-get ent :pinned)
                                    :archived (plist-get ent :archived)
                                    :sort_order (plist-get ent :sort_order)
                                    :props_json (plist-get ent :props_json)
                                    :excerpt (plist-get ent :excerpt)
                                    :search_text (plist-get ent :search_text)
                                    :created_at (plist-get ent :created_at)
                                    :updated_at (plist-get ent :updated_at)))
                        page-ops)
                  (when bid
                    (puthash bid (cons eid (gethash bid item-ids-by-base)) item-ids-by-base)
                    (push (list 'upsert
                                (list :id eid
                                      :base_id bid
                                      :title (plist-get ent :title)
                                      :page_id eid
                                      :relpath rel
                                      :sort_order (plist-get ent :sort_order)
                                      :values_json (plist-get ent :props_json)
                                      :search_text (plist-get ent :search_text)
                                      :archived (plist-get ent :archived)
                                      :created_at (plist-get ent :created_at)
                                      :updated_at (plist-get ent :updated_at)))
                          rec-ops))
                  (let ((lidx 0))
                    (dolist (lnk (plist-get ent :links))
                      (setq lidx (1+ lidx))
                      (push (list 'upsert
                                  (list :id (format "%s:%d" eid lidx)
                                        :source_id eid
                                        :target_ref (car lnk)
                                        :target_id nil
                                        :kind "wikilink"))
                            link-ops)))
                  (push (list 'upsert
                              (list :relpath rel :kind kind :entity_id eid
                                    :mtime (plist-get stat :mtime)
                                    :size (plist-get stat :size)
                                    :sha256 sha))
                        file-ops))))))))
    ;; Pass 3: rows.jsonl (light records, deduplicating against materialized items/*.md)
    (dolist (pair discovered)
      (let* ((rel (car pair))
             (kind (cdr pair))
             (abs (expand-file-name rel root))
             (stat (tabella--file-stat abs)))
        (when (and stat (equal kind "rows")
                   (string-match "\\`bases/\\([^/]+\\)/rows\\.jsonl\\'" rel))
          (let* ((slug (match-string 1 rel))
                 (bid (or (gethash slug base-by-slug) (concat "base_" slug)))
                 (prev (gethash rel existing-files))
                 (unchanged (and (not force) prev
                                 (eql (plist-get prev :mtime) (plist-get stat :mtime))
                                 (eql (plist-get prev :size) (plist-get stat :size)))))
            (unless unchanged
              (when-let* ((txt (tabella--read-file-string abs)))
                (setq changed-any t)
                (let* ((rows (tabella--parse-rows-jsonl txt))
                       (mat-ids (gethash bid item-ids-by-base))
                       (seen-light (make-hash-table :test #'equal))
                       (dedup-rows nil)
                       (had-dup nil))
                  ;; Delete stale light rows from this rows.jsonl before upserting current ones
                  ;; Never delete an ID that was just materialized in Pass 2 (`mat-ids').
                  (dolist (old-rec (tabella--store-rows store 'records (list :relpath rel)))
                    (let ((old-id (plist-get old-rec :id)))
                      (unless (or (member old-id mat-ids)
                                  (cl-some (lambda (r) (equal (alist-get 'id r) old-id)) rows))
                        (push (list 'delete (list :id old-id)) rec-ops))))
                  (dolist (obj rows)
                    (let* ((rid (or (alist-get 'id obj) (tabella-new-id "rec")))
                           (title (or (alist-get 'title obj) "Untitled"))
                           (vals (alist-get 'values obj))
                           (order (or (alist-get 'order obj) 500))
                           (archived (if (eq (alist-get 'archived obj) t) 1 0))
                           (search-str (string-trim
                                        (concat title " "
                                                (mapconcat (lambda (p) (format "%s" (or (cdr p) "")))
                                                           vals " ")))))
                      (if (member rid mat-ids)
                          ;; Crash self-healing: materialized items/*.md is authoritative
                          (setq had-dup t)
                        (unless (gethash rid seen-light)
                          (puthash rid t seen-light)
                          (push obj dedup-rows)
                          (push (list 'upsert
                                      (list :id rid
                                            :base_id bid
                                            :title title
                                            :page_id nil
                                            :relpath rel
                                            :sort_order order
                                            :values_json (tabella--json-encode vals nil)
                                            :search_text search-str
                                            :archived archived
                                            :created_at (alist-get 'created obj)
                                            :updated_at (alist-get 'updated obj)))
                                rec-ops)))))
                  (when had-dup
                    (let ((cleaned (concat (mapconcat (lambda (r) (tabella--json-encode r nil))
                                                      (nreverse dedup-rows) "\n")
                                           (if dedup-rows "\n" ""))))
                      (tabella--write-atomic abs cleaned)
                      (setq stat (or (tabella--file-stat abs) stat))
                      (setq txt cleaned)))
                  (push (list 'upsert
                              (list :relpath rel :kind kind :entity_id bid
                                    :mtime (plist-get stat :mtime)
                                    :size (plist-get stat :size)
                                    :sha256 (tabella--sha256 txt)))
                        file-ops))))))))
    ;; Pass 4: Prune rows for files removed from disk
    (maphash
     (lambda (rel prev)
       (unless (gethash rel seen-paths)
         (setq changed-any t)
         (push (list 'delete (list :relpath rel)) file-ops)
         (let ((kind (plist-get prev :kind))
               (eid (plist-get prev :entity_id)))
           (cond
            ((member kind '("page" "item"))
             (when eid
               (push (list 'delete (list :id eid)) page-ops)
               (when (equal kind "item")
                 (push (list 'delete (list :id eid)) rec-ops))))
            ((equal kind "base")
             (when eid
               (push (list 'delete (list :id eid)) base-ops)))
            ((equal kind "rows")
             (dolist (old-rec (tabella--store-rows store 'records (list :relpath rel)))
               (push (list 'delete (list :id (plist-get old-rec :id))) rec-ops)))))))
     existing-files)
    ;; Apply batches atomically
    (tabella--store-apply store 'bases (nreverse base-ops))
    (tabella--store-apply store 'pages (nreverse page-ops))
    (tabella--store-apply store 'records (nreverse rec-ops))
    (tabella--store-apply store 'links (nreverse link-ops))
    (tabella--store-apply store 'files (nreverse file-ops))
    (when changed-any
      (tabella--store-apply
       store 'meta
       (list (list 'upsert (list :key "last_sync_at" :value (tabella-now-iso))))))
    changed-any))

;;; ---------------------------------------------------------------------------
;;; Snapshot Reads (Memory Projection)
;;; ---------------------------------------------------------------------------

(defun tabella-store-workspace-meta (store)
  "Return parsed `workspace.json' alist for STORE."
  (let* ((row (car (tabella--store-rows store 'meta (list :key "workspace_json"))))
         (parsed (and row (ignore-errors (tabella--json-decode (plist-get row :value))))))
    (or parsed
        `((schema_version . 1)
          (id . "ws_default")
          (name . ,(file-name-nondirectory
                    (directory-file-name (plist-get store :root))))
          (home_page_id . nil)
          (default_page_dir . "pages")
          (favorites . nil)))))

(defun tabella-store-snapshot (store)
  "Load complete lightweight workspace snapshot from STORE's SQLite index."
  (let* ((ws (tabella-store-workspace-meta store))
         (raw-pages (tabella--store-rows store 'pages))
         (raw-bases (tabella--store-rows store 'bases))
         (raw-recs (tabella--store-rows store 'records))
         (raw-links (tabella--store-rows store 'links))
         (pages
          (sort
           (mapcar (lambda (r)
                     (list :id (plist-get r :id)
                           :title (plist-get r :title)
                           :parent-id (plist-get r :parent_id)
                           :base-id (plist-get r :base_id)
                           :relpath (plist-get r :relpath)
                           :icon (or (plist-get r :icon) "◫")
                           :pinned (eql (plist-get r :pinned) 1)
                           :archived (eql (plist-get r :archived) 1)
                           :sort-order (or (plist-get r :sort_order) 500)
                           :props (ignore-errors (tabella--json-decode (plist-get r :props_json)))
                           :excerpt (or (plist-get r :excerpt) "")
                           :search-text (or (plist-get r :search_text) "")
                           :created-at (plist-get r :created_at)
                           :updated-at (plist-get r :updated_at)))
                   raw-pages)
           (lambda (a b) (< (plist-get a :sort-order) (plist-get b :sort-order)))))
         (bases
          (sort
           (mapcar (lambda (r)
                     (let ((schema (ignore-errors (tabella--json-decode (plist-get r :schema_json))))
                           (views (ignore-errors (tabella--json-decode (plist-get r :views_json)))))
                       `((id . ,(plist-get r :id))
                         (slug . ,(plist-get r :slug))
                         (title . ,(plist-get r :title))
                         (description . ,(plist-get r :description))
                         (parent_id . ,(plist-get r :parent_id))
                         (icon . ,(or (plist-get r :icon) "▤"))
                         (pinned . ,(if (eql (plist-get r :pinned) 1) t :false))
                         (archived . ,(if (eql (plist-get r :archived) 1) t :false))
                         (order . ,(or (plist-get r :sort_order) 200))
                         (relpath . ,(plist-get r :relpath))
                         (source . ,(or (alist-get 'source schema) "local"))
                         (item_format . ,(or (alist-get 'item_format schema) "markdown"))
                         (properties . ,(alist-get 'properties schema))
                         (views . ,views)
                         (active_view_id . ,(plist-get r :active_view_id))
                         (open_pages_in . ,(or (plist-get r :open_pages_in) "side_peek"))
                         (created . ,(plist-get r :created_at))
                         (updated . ,(plist-get r :updated_at)))))
                   raw-bases)
           (lambda (a b) (< (or (alist-get 'order a) 200) (or (alist-get 'order b) 200)))))
         (records
          (sort
           (mapcar (lambda (r)
                     (list :id (plist-get r :id)
                           :base-id (plist-get r :base_id)
                           :title (plist-get r :title)
                           :page-id (plist-get r :page_id)
                           :relpath (plist-get r :relpath)
                           :sort-order (or (plist-get r :sort_order) 500)
                           :values (ignore-errors (tabella--json-decode (plist-get r :values_json)))
                           :search-text (or (plist-get r :search_text) "")
                           :archived (eql (plist-get r :archived) 1)
                           :created-at (plist-get r :created_at)
                           :updated-at (plist-get r :updated_at)))
                   raw-recs)
           (lambda (a b) (< (plist-get a :sort-order) (plist-get b :sort-order)))))
         (links
          (mapcar (lambda (r)
                    (list :src-id (plist-get r :source_id)
                          :dst-target (plist-get r :target_ref)
                          :dst-page-id (plist-get r :target_id)
                          :kind (plist-get r :kind)))
                  raw-links)))
    (list :workspace ws :pages pages :bases bases :records records :links links)))

(defun tabella-store-read-page-body (store relpath)
  "Read Markdown body (without frontmatter) for RELPATH in STORE, with caching."
  (let* ((cache (plist-get store :body-cache))
         (abs (expand-file-name relpath (plist-get store :root)))
         (stat (tabella--file-stat abs))
         (cached (and cache (gethash relpath cache))))
    (if (and cached stat (equal (car cached) stat))
        (cdr cached)
      (let* ((raw (or (tabella--read-file-string abs) ""))
             (body (plist-get (tabella-fm-split raw) :body)))
        (when (and cache stat)
          (puthash relpath (cons stat body) cache))
        body))))

;;; ---------------------------------------------------------------------------
;;; Write Operations (Disk Truth First -> Atomic SQLite Index Sync)
;;; ---------------------------------------------------------------------------

(defun tabella-store-save-workspace (store ws-alist)
  "Persist WS-ALIST to `.tabella/workspace.json' and sync STORE."
  (let ((path (expand-file-name ".tabella/workspace.json" (plist-get store :root))))
    (tabella--write-atomic path (tabella--json-encode ws-alist t))
    (tabella-store-sync store)))

(defun tabella-store-create-page (store title &optional parent-id body props)
  "Create a Markdown page titled TITLE under PARENT-ID in STORE; return its ID.
Optional BODY and PROPS seed the initial body text and user frontmatter."
  (let* ((id (tabella-new-id "pg"))
         (now (tabella-now-iso))
         (slug (tabella-slugify title))
         (rel (format "pages/%s-%s.md" (substring id 0 (min 10 (length id))) slug))
         (abs (expand-file-name rel (plist-get store :root)))
         (updates (append (list (cons "title" title)
                                (cons "tabella.id" id)
                                (cons "tabella.order" 500)
                                (cons "tabella.icon" "◫")
                                (cons "tabella.created" now)
                                (cons "tabella.updated" now))
                          (when parent-id (list (cons "tabella.parent" parent-id)))
                          (mapcar (lambda (p) (cons (symbol-name (car p)) (cdr p))) props)))
         (text (tabella-fm-patch (or body "") updates)))
    (tabella--write-atomic abs text)
    (tabella-store-sync store)
    id))

(defun tabella-store-update-page-meta (store relpath updates &optional remove-keys)
  "Patch frontmatter of page at RELPATH with UPDATES alist and sync STORE.
Reads the latest disk content before patching to prevent clobbering edits."
  (let* ((abs (expand-file-name relpath (plist-get store :root)))
         (raw (or (tabella--read-file-string abs) ""))
         (all-updates (append updates (list (cons "tabella.updated" (tabella-now-iso)))))
         (patched (tabella-fm-patch raw all-updates remove-keys)))
    (tabella--write-atomic abs patched)
    (remhash relpath (plist-get store :body-cache))
    (tabella-store-sync store)))

(defun tabella-store-write-page-body (store relpath new-body)
  "Replace Markdown body of RELPATH preserving its YAML frontmatter."
  (let* ((abs (expand-file-name relpath (plist-get store :root)))
         (raw (or (tabella--read-file-string abs) ""))
         (fm (tabella-fm-split raw))
         (updated (tabella-fm-patch
                   (concat (if (plist-get fm :has-fm)
                               (concat "---\n"
                                       (mapconcat #'identity (plist-get fm :lines) "\n")
                                       "\n---\n\n")
                             "")
                           (or new-body ""))
                   (list (cons "tabella.updated" (tabella-now-iso))))))
    (tabella--write-atomic abs updated)
    (remhash relpath (plist-get store :body-cache))
    (tabella-store-sync store)))

(defun tabella-store-save-base (store base-alist)
  "Write BASE-ALIST to `bases/<slug>/base.json' and sync STORE."
  (let* ((slug (or (alist-get 'slug base-alist)
                   (tabella-slugify (or (alist-get 'title base-alist) "base"))))
         (rel (format "bases/%s/base.json" slug))
         (abs (expand-file-name rel (plist-get store :root)))
         (clean (copy-alist base-alist)))
    (setf (alist-get 'slug clean) slug)
    (setf (alist-get 'updated clean) (tabella-now-iso))
    (setf (alist-get 'schema_version clean) 1)
    (setq clean (assq-delete-all 'relpath clean))
    (tabella--write-atomic abs (tabella--json-encode clean t))
    (tabella-store-sync store)
    (alist-get 'id clean)))

(defun tabella-store-create-base (store title &optional description)
  "Create a new Base named TITLE with default Status/Priority/Date columns."
  (let* ((slug (tabella-slugify title))
         (id (tabella-new-id "base"))
         (now (tabella-now-iso))
         (template (tabella-schema-default-projects-base))
         (base (copy-alist template)))
    ;; Ensure unique slug directory
    (when (file-exists-p (expand-file-name (format "bases/%s/base.json" slug)
                                           (plist-get store :root)))
      (setq slug (format "%s-%s" slug (substring id -4))))
    (setf (alist-get 'id base) id)
    (setf (alist-get 'slug base) slug)
    (setf (alist-get 'title base) title)
    (setf (alist-get 'description base) (or description ""))
    (setf (alist-get 'created base) now)
    (setf (alist-get 'updated base) now)
    (tabella-store-save-base store base)
    (tabella--write-atomic
     (expand-file-name (format "bases/%s/rows.jsonl" slug) (plist-get store :root))
     "")
    (tabella-store-sync store)
    id))

(defun tabella--base-slug (store base-id)
  "Return slug string for BASE-ID in STORE."
  (let ((row (car (tabella--store-rows store 'bases (list :id base-id)))))
    (or (and row (plist-get row :slug))
        (signal 'tabella-error (list (format "Unknown base %s" base-id))))))

(defun tabella--read-base-rows-jsonl (store slug)
  "Read list of row alists from `bases/SLUG/rows.jsonl'."
  (let ((abs (expand-file-name (format "bases/%s/rows.jsonl" slug) (plist-get store :root))))
    (tabella--parse-rows-jsonl (or (tabella--read-file-string abs) ""))))

(defun tabella--write-base-rows-jsonl (store slug rows)
  "Atomically write ROWS sorted by id to `bases/SLUG/rows.jsonl'."
  (let* ((sorted (sort (copy-sequence rows)
                       (lambda (a b)
                         (string< (or (alist-get 'id a) "")
                                  (or (alist-get 'id b) "")))))
         (abs (expand-file-name (format "bases/%s/rows.jsonl" slug) (plist-get store :root)))
         (text (if sorted
                   (concat (mapconcat (lambda (r) (tabella--json-encode r nil)) sorted "\n") "\n")
                 "")))
    (tabella--write-atomic abs text)))

(defun tabella-store-create-record (store base-id title &optional values)
  "Create a new lightweight record in BASE-ID's `rows.jsonl'; return record ID."
  (let* ((slug (tabella--base-slug store base-id))
         (rows (tabella--read-base-rows-jsonl store slug))
         (id (tabella-new-id "rec"))
         (now (tabella-now-iso))
         (max-order (apply #'max 0 (mapcar (lambda (r) (or (alist-get 'order r) 0)) rows)))
         (new-row `((id . ,id)
                    (title . ,(if (and (stringp title) (not (string-empty-p (string-trim title))))
                                  (string-trim title)
                                "Untitled"))
                    (order . ,(+ max-order 100))
                    (archived . :false)
                    (created . ,now)
                    (updated . ,now)
                    (values . ,(or values nil)))))
    (tabella--write-base-rows-jsonl store slug (append rows (list new-row)))
    (tabella-store-sync store)
    id))

(cl-defun tabella-store-update-record (store record-id &key title values sort-order archived)
  "Update RECORD-ID in STORE (`rows.jsonl' or materialized `items/*.md')."
  (let ((rec (car (tabella--store-rows store 'records (list :id record-id)))))
    (unless rec
      (signal 'tabella-error (list (format "Record not found: %s" record-id))))
    (let ((page-id (plist-get rec :page_id))
          (rel (plist-get rec :relpath))
          (bid (plist-get rec :base_id)))
      (if page-id
          ;; Materialized Markdown file
          (let ((updates nil))
            (when title (push (cons "title" title) updates))
            (when sort-order (push (cons "tabella.order" sort-order) updates))
            (unless (null archived)
              (push (cons "tabella.archived" (if (eq archived t) t :false)) updates))
            (dolist (pair values)
              (push (cons (if (symbolp (car pair)) (symbol-name (car pair)) (car pair))
                          (cdr pair))
                    updates))
            (tabella-store-update-page-meta store rel (nreverse updates)))
        ;; Light row in rows.jsonl
        (let* ((slug (tabella--base-slug store bid))
               (rows (tabella--read-base-rows-jsonl store slug))
               (now (tabella-now-iso))
               (updated-rows
                (mapcar
                 (lambda (row)
                   (if (not (equal (alist-get 'id row) record-id))
                       row
                     (let ((cp (copy-alist row)))
                       (when title (setf (alist-get 'title cp) title))
                       (when sort-order (setf (alist-get 'order cp) sort-order))
                       (unless (null archived)
                         (setf (alist-get 'archived cp) (if (eq archived t) t :false)))
                       (when values
                         (let ((cur (copy-alist (alist-get 'values cp))))
                           (dolist (pair values)
                             (let ((k (if (symbolp (car pair)) (car pair) (intern (car pair)))))
                               (setf (alist-get k cur) (cdr pair))))
                           (setf (alist-get 'values cp) cur)))
                       (setf (alist-get 'updated cp) now)
                       cp)))
                 rows)))
          (tabella--write-base-rows-jsonl store slug updated-rows)
          (tabella-store-sync store))))))

(defun tabella-store-materialize-record (store record-id &optional initial-body)
  "Atomically promote light RECORD-ID to `items/<id>-<slug>.md' in STORE.
Optional INITIAL-BODY seeds the Markdown body.  Return the relative path."
  (let ((rec (car (tabella--store-rows store 'records (list :id record-id)))))
    (unless rec
      (signal 'tabella-error (list (format "Record not found: %s" record-id))))
    (if (plist-get rec :page_id)
        (plist-get rec :relpath)
      (let* ((bid (plist-get rec :base_id))
             (slug (tabella--base-slug store bid))
             (title (or (plist-get rec :title) "Untitled"))
             (vals (ignore-errors (tabella--json-decode (plist-get rec :values_json))))
             (now (tabella-now-iso))
             (fname (format "%s-%s.md"
                            (substring record-id 0 (min 12 (length record-id)))
                            (tabella-slugify title)))
             (rel (format "bases/%s/items/%s" slug fname))
             (abs (expand-file-name rel (plist-get store :root)))
             (updates (append (list (cons "title" title)
                                    (cons "tabella.id" record-id)
                                    (cons "tabella.base" bid)
                                    (cons "tabella.order" (or (plist-get rec :sort_order) 500))
                                    (cons "tabella.icon" "◫")
                                    (cons "tabella.created" (or (plist-get rec :created_at) now))
                                    (cons "tabella.updated" now))
                              (mapcar (lambda (p) (cons (symbol-name (car p)) (cdr p))) vals)))
             (md-text (tabella-fm-patch (or initial-body "") updates))
             (rows (seq-remove (lambda (r) (equal (alist-get 'id r) record-id))
                               (tabella--read-base-rows-jsonl store slug))))
        ;; Step 1: Atomically write items/<id>-<slug>.md
        (tabella--write-atomic abs md-text)
        ;; Step 2: Atomically remove from rows.jsonl
        (tabella--write-base-rows-jsonl store slug rows)
        ;; Step 3: Reconcile SQLite index
        (tabella-store-sync store)
        rel))))

(provide 'tabella-store)
;;; tabella-store.el ends here
