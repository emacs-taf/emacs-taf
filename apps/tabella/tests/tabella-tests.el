;;; tabella-tests.el --- Public-API ERT acceptance tests for Tabella -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public-behavior acceptance scenarios covering dual-track disk + SQLite
;; indexing, lossless index rebuild, plain Markdown zero-friction opening,
;; atomic Row-to-Page materialization, 3-family Calculate statistics, Board
;; grouping, interactive key dispatch, and responsive mounting.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'tabella)

(defmacro tabella-test--with-workspace (dir-var seed &rest body)
  "Create a temp workspace directory bound to DIR-VAR and clean up after BODY."
  (declare (indent 2))
  `(let ((,dir-var (make-temp-file "tabella-ws-" t)))
     (unwind-protect
         (let ((tabella-seed-demo-on-empty ,seed)
               (tabella-confirm-archive nil))
           ,@body)
       (when (get-buffer tabella-buffer-name)
         (tabella-close))
       (when (file-directory-p ,dir-var)
         (delete-directory ,dir-var t)))))

(ert-deftest tabella-test-bootstrap-and-lossless-rebuild ()
  "Starter workspace seeds plain-text truth and rebuilds SQLite index losslessly."
  (tabella-test--with-workspace dir t
    (let* ((sess (tabella-create :workspace dir :seed t))
           (st1 (tabella-state sess))
           (db (expand-file-name ".tabella/index.sqlite3" dir)))
      (unwind-protect
          (progn
            (should (equal (plist-get st1 :workspace) "Personal Hub"))
            (should (>= (plist-get st1 :pages) 4))
            (should (= (plist-get st1 :bases) 1))
            (should (>= (plist-get st1 :records) 8))
            (should (file-exists-p db))
            ;; Verify UTF-8 Chinese strings in base.json survive roundtrip cleanly
            (let ((proj (tabella-query-base sess "base_projects" "view_table")))
              (should (equal (alist-get 'name (plist-get proj :view)) "全部项目"))
              (should (equal (alist-get 'name (car (car (plist-get proj :fields)))) "名称"))))
        (tabella-destroy sess))
      ;; Delete SQLite index completely and reopen: must rebuild 100% from disk
      (delete-file db)
      (should-not (file-exists-p db))
      (let* ((sess2 (tabella-create :workspace dir :seed nil))
             (st2 (tabella-state sess2)))
        (unwind-protect
            (progn
              (should (file-exists-p db))
              (should (= (plist-get st2 :pages) (plist-get st1 :pages)))
              (should (= (plist-get st2 :bases) (plist-get st1 :bases)))
              (should (= (plist-get st2 :records) (plist-get st1 :records))))
          (tabella-destroy sess2))))))

(ert-deftest tabella-test-plain-markdown-zero-friction ()
  "Pre-existing Markdown directory opens cleanly without modifying untouched files."
  (tabella-test--with-workspace dir nil
    (let ((md (expand-file-name "legacy-note.md" dir))
          (orig "---\nauthor: Alice\ncustom_tag: keep-me\n---\n\n# Legacy Heading\n\nPlain body.\n"))
      (with-temp-file md (insert orig))
      (let ((sess (tabella-create :workspace dir :seed nil)))
        (unwind-protect
            (let ((st (tabella-state sess)))
              (should (= (plist-get st :pages) 1))
              ;; Untouched file stays byte-identical on disk
              (should (equal (with-temp-buffer
                               (insert-file-contents md)
                               (buffer-string))
                             orig)))
          (tabella-destroy sess))))))

(ert-deftest tabella-test-record-crud-materialize-and-calculations ()
  "Record CRUD, atomic Row-to-Page materialization, and 3-family Calculate stats."
  (tabella-test--with-workspace dir t
    (let ((sess (tabella-create :workspace dir :seed t)))
      (unwind-protect
          (let* ((rid (tabella-create-record
                       sess "base_projects" "新增单元测试行"
                       '((status . "Todo") (priority . "P0") (hours . 5) (done . :false))))
                 (proj1 (tabella-query-base sess "base_projects" "view_table"))
                 (rec1 (seq-find (lambda (r) (equal (plist-get r :id) rid))
                                 (plist-get proj1 :records))))
            (should rec1)
            (should-not (plist-get rec1 :page-id))
            ;; Update light record property
            (tabella-update-record sess rid "hours" 7.5)
            (tabella-update-record sess rid "done" t)
            ;; Materialize light row -> standalone Markdown file
            (let ((rel (tabella-materialize-record sess rid "# 正文内容\n\n已物化。")))
              (should (string-prefix-p "bases/projects/items/" rel))
              (should (file-exists-p (expand-file-name rel dir)))
              ;; Record must appear exactly once after sync (no duplicate with rows.jsonl)
              (let* ((proj2 (tabella-query-base sess "base_projects" "view_table"))
                     (matches (seq-filter (lambda (r) (equal (plist-get r :id) rid))
                                          (plist-get proj2 :records))))
                (should (= (length matches) 1))
                (should (equal (plist-get (car matches) :page-id) rid))
                (should (equal (alist-get 'done (plist-get (car matches) :values)) t))))
            ;; Verify 3-family Calculate statistics
            (should (string-prefix-p "COUNT " (tabella-calculate-column sess "base_projects" "title" "count_all")))
            (should (string-prefix-p "SUM " (tabella-calculate-column sess "base_projects" "hours" "sum")))
            (should (string-prefix-p "✓ " (tabella-calculate-column sess "base_projects" "done" "percent_checked"))))
        (tabella-destroy sess)))))

(ert-deftest tabella-test-board-grouping-and-hidden-groups ()
  "Board view groups records by status and isolates configured hidden groups."
  (tabella-test--with-workspace dir t
    (let ((sess (tabella-create :workspace dir :seed t)))
      (unwind-protect
          (let* ((proj (tabella-query-base sess "base_projects" "view_board"))
                 (groups (plist-get proj :groups))
                 (vis (plist-get groups :visible))
                 (hid (plist-get groups :hidden)))
            (should (equal (plist-get proj :view-type) "board"))
            (should (>= (length vis) 3))
            (should (= (length hid) 1))
            (should (equal (plist-get (car hid) :name) "Review")))
        (tabella-destroy sess)))))

(ert-deftest tabella-test-mounted-open-keys-and-responsive ()
  "Mounted buffer renders across wide/narrow viewports and handles real key presses."
  (tabella-test--with-workspace dir t
    (let ((buf (tabella-open dir '(:viewport-width 1120 :viewport-height 40))))
      (should (buffer-live-p buf))
      (with-current-buffer buf
        ;; Confirm Table view is mounted with starter rows & Calculate footer
        (should (string-match-p "Projects" (buffer-string)))
        (should (string-match-p "COUNT" (buffer-string)))
        ;; Press `o' to open Side Peek drawer
        (execute-kbd-macro (kbd "o"))
        (should (string-match-p "侧栏" (buffer-string)))
        ;; Press `O' to cycle to Center Peek
        (execute-kbd-macro (kbd "O"))
        (should (string-match-p "居中详情预览" (buffer-string)))
        ;; Press Escape to dismiss Peek
        (execute-kbd-macro (kbd "<escape>"))
        (should-not (string-match-p "居中详情预览" (buffer-string)))
        ;; Open Filter & Sort in-canvas popovers and dismiss cleanly
        (execute-kbd-macro (kbd "f"))
        (should (string-match-p "快捷筛选" (buffer-string)))
        (execute-kbd-macro (kbd "<escape>"))
        (execute-kbd-macro (kbd "s"))
        (should (string-match-p "排序方式" (buffer-string)))
        (execute-kbd-macro (kbd "<escape>"))
        ;; Cycle Calculate footer on Title column with `C'
        (execute-kbd-macro (kbd "C"))
        ;; Open Command Palette with `C-k' (starts editing input): Esc blurs, Esc closes
        (execute-kbd-macro (kbd "C-k"))
        (should (string-match-p "快速跳转与搜索" (buffer-string)))
        (execute-kbd-macro (kbd "<escape>"))
        (execute-kbd-macro (kbd "<escape>"))
        (should-not (string-match-p "快速跳转与搜索" (buffer-string)))
        ;; Switch to Board view via M-2
        (execute-kbd-macro (kbd "M-2"))
        (should (string-match-p "In Progress" (buffer-string)))
        (should (string-match-p "已隐藏" (buffer-string)))
        ;; Expand hidden group (`Review') with `G'
        (execute-kbd-macro (kbd "G"))
        (should (string-match-p "Review" (buffer-string)))
        ;; Move focused Board card right with L, then undo with u
        (execute-kbd-macro (kbd "L"))
        (execute-kbd-macro (kbd "u"))
        ;; Archive focused record with d, then restore with u
        (execute-kbd-macro (kbd "d"))
        (execute-kbd-macro (kbd "u"))
        ;; Toggle sidebar collapse with backslash
        (execute-kbd-macro (kbd "\\"))
        ;; Close with q
        (execute-kbd-macro (kbd "q")))
      (should-not (buffer-live-p buf)))))

(ert-deftest tabella-test-narrow-viewport-and-capture ()
  "Narrow viewport mounts cleanly and `tabella-capture' creates records and pages."
  (tabella-test--with-workspace dir t
    (let ((buf (tabella-open dir '(:viewport-width 580 :viewport-height 22))))
      (should (buffer-live-p buf))
      (with-current-buffer buf
        (should (string-match-p "Projects" (buffer-string)))
        ;; Capture a new record into base_projects
        (let ((rid (tabella-capture "窄屏快记测试" "base_projects")))
          (should (stringp rid))
          (should (string-match-p "窄屏快记测试" (buffer-string))))
        ;; Capture a standalone page and navigate to it
        (let ((pid (tabella-capture "独立快记页")))
          (should (stringp pid))
          (should (string-match-p "独立快记页" (buffer-string))))
        ;; Switch back via `[' history
        (execute-kbd-macro (kbd "["))
        (should (string-match-p "Projects" (buffer-string)))
        (tabella-close))
      (should-not (buffer-live-p buf)))))

(ert-deftest tabella-test-frontmatter-preserves-comments-order-and-booleans ()
  "Frontmatter patching preserves comments, key order, `:false'/t/nil, and lists."
  (tabella-test--with-workspace dir t
    (let ((sess (tabella-create :workspace dir :seed t))
          (rel nil)
          (rid nil))
      (unwind-protect
          (progn
            (setq rid (tabella-create-record
                       sess "base_projects" "YAML 保真测试"
                       '((status . "Todo") (hours . 5) (done . :false)
                         (tags . ("alpha" "beta")))))
            (setq rel (tabella-materialize-record sess rid "# 正文\n\n内容。"))
            (let* ((abs (expand-file-name rel dir))
                   (raw (with-temp-buffer
                          (insert-file-contents abs)
                          (buffer-string)))
                   (annotated
                    (replace-regexp-in-string
                     "\\`---\n"
                     "---\n# keep-this-comment\ncustom_owner: Bob\nPriority: P1\n"
                     raw t t)))
              (with-temp-file abs (insert annotated))
              (tabella-sync dir)
              ;; Patch boolean t -> :false, case-insensitive priority, and nil deletion.
              (tabella-update-record sess rid "done" t)
              (let ((after-t (with-temp-buffer
                               (insert-file-contents abs)
                               (buffer-string))))
                (should (string-match-p "^# keep-this-comment$" after-t))
                (should (string-match-p "^custom_owner: Bob$" after-t))
                (should (string-match-p "^done: true$" after-t)))
              (tabella-update-record sess rid "done" :false)
              (tabella-update-record sess rid "priority" "P0")
              (tabella-update-record sess rid "hours" nil)
              (let ((case-fold-search nil)
                    (disk (with-temp-buffer
                            (insert-file-contents abs)
                            (buffer-string))))
                (should (string-match-p "^# keep-this-comment$" disk))
                (should (string-match-p "^custom_owner: Bob$" disk))
                (should (string-match-p "^Priority: P0$" disk))
                (should-not (string-match-p "^priority:" disk))
                (should (string-match-p "^done: false$" disk))
                (should-not (string-match-p "^hours:" disk))
                (should (< (string-match "^# keep-this-comment$" disk)
                           (string-match "^custom_owner: Bob$" disk)))
                (should (< (string-match "^custom_owner: Bob$" disk)
                           (string-match "^Priority: P0$" disk)))
                (should (< (string-match "^Priority: P0$" disk)
                           (string-match "^title:" disk))))))
        (tabella-destroy sess))
      ;; Rebuild SQLite index from disk and verify parsed values round-trip.
      (delete-file (expand-file-name ".tabella/index.sqlite3" dir))
      (let ((sess2 (tabella-create :workspace dir :seed nil)))
        (unwind-protect
            (let* ((proj (tabella-query-base sess2 "base_projects" "view_table"))
                   (rec (seq-find (lambda (r) (equal (plist-get r :id) rid))
                                  (plist-get proj :records)))
                   (vals (plist-get rec :values)))
              (should rec)
              (should (eq (alist-get 'done vals) :false))
              (should (equal (alist-get 'priority vals) "P0"))
              (should-not (alist-get 'hours vals))
              (should (equal (alist-get 'custom_owner vals) "Bob"))
              (should (equal (alist-get 'tags vals) '("alpha" "beta"))))
          (tabella-destroy sess2))))))

(ert-deftest tabella-test-doctor-facts ()
  "`tabella-doctor' reports workspace and SQLite capability facts."
  (tabella-test--with-workspace dir t
    (let ((facts (tabella-doctor dir)))
      (should (plist-get facts :exists))
      (should (plist-get facts :sqlite)))))

(ert-deftest tabella-test-indexed-base-records-and-fts5-palette-search ()
  "Base projections hit `idx_records_base_sort' and `C-k' search hits FTS5 indexes."
  (tabella-test--with-workspace dir t
    (let ((scoped-rec-queries 0)
          (fts-pages 0)
          (fts-records 0)
          (orig-select (symbol-function 'etaf-db-select))
          (orig-fts (symbol-function 'etaf-db-fts-search)))
      (cl-letf (((symbol-function 'etaf-db-select)
                 (lambda (db table &rest args)
                   (when (and (eq table 'records) (plist-get args :where))
                     (cl-incf scoped-rec-queries))
                   (apply orig-select db table args)))
                ((symbol-function 'etaf-db-fts-search)
                 (lambda (db table query &rest args)
                   (when (eq table 'pages) (cl-incf fts-pages))
                   (when (eq table 'records) (cl-incf fts-records))
                   (apply orig-fts db table query args))))
        (let ((sess (tabella-create :workspace dir :seed t)))
          (unwind-protect
              (progn
                (let ((proj (tabella-query-base sess "base_projects" "view_table")))
                  (should (>= scoped-rec-queries 1))
                  (should (>= (length (plist-get proj :records)) 8))))
            (tabella-destroy sess)))
        (let ((buf (tabella-open dir '(:viewport-width 1120 :viewport-height 40))))
          (unwind-protect
              (with-current-buffer buf
                (execute-kbd-macro (kbd "C-k"))
                (execute-kbd-macro "Tabella")
                (should (>= fts-pages 1))
                (should (>= fts-records 1))
                (should (string-match-p "Tabella MVP" (buffer-string)))
                (execute-kbd-macro (kbd "<escape>"))
                (execute-kbd-macro (kbd "<escape>")))
            (when (buffer-live-p buf)
              (tabella-close))))))))

(ert-deftest tabella-test-cursor-isolation-zero-queries-and-virtual-table ()
  "Moving `:table-sel' runs 0 store queries, isolates sidebar, and virtualizes rows."
  (tabella-test--with-workspace dir t
    (let ((sess (tabella-create :workspace dir :seed t)))
      (unwind-protect
          (dotimes (i 160)
            (tabella-create-record
             sess "base_projects" (format "VRow-%03d" i)
             '((status . "Todo") (priority . "P1") (hours . 2) (done . :false))))
        (tabella-destroy sess)))
    (let ((buf (tabella-open dir '(:viewport-width 1120 :viewport-height 32))))
      (unwind-protect
          (with-current-buffer buf
            (let* ((rt (etaf-runtime-for-buffer buf))
                   (model (etaf-app-state))
                   (proj-cell (plist-get model :base-projection))
                   (proj-before (etaf-value proj-cell))
                   (db-calls 0)
                   (orig-select (symbol-function 'etaf-db-select))
                   (orig-fts (symbol-function 'etaf-db-fts-search)))
              ;; O(viewport) virtualization: row 155 is not mounted at top scroll
              (should (string-match-p "VRow-000" (buffer-string)))
              (should-not (string-match-p "VRow-155" (buffer-string)))
              (cl-labels
                  ((find-comp (nodes suffix)
                     (cl-loop for n in nodes
                              for hit = (if (and (eq (plist-get n :kind) 'component)
                                                 (symbolp (plist-get n :name))
                                                 (string-suffix-p
                                                  suffix
                                                  (symbol-name (plist-get n :name))))
                                            n
                                          (find-comp (plist-get n :children) suffix))
                              when hit return hit)))
                (let ((sb-rc-before
                       (plist-get (find-comp (etaf-runtime-inspect-tree rt)
                                             "sidebar-pane")
                                  :render-count)))
                  (cl-letf (((symbol-function 'etaf-db-select)
                             (lambda (&rest args)
                               (cl-incf db-calls)
                               (apply orig-select args)))
                            ((symbol-function 'etaf-db-fts-search)
                             (lambda (&rest args)
                               (cl-incf db-calls)
                               (apply orig-fts args))))
                    ;; Move cursor across cells and down 162 rows via keys
                    (execute-kbd-macro (kbd "<down>"))
                    (execute-kbd-macro (kbd "<right>"))
                    (let ((sel (etaf-value (plist-get model :table-sel))))
                      (should (= (plist-get sel :row) 1))
                      (should (= (plist-get sel :col) 1)))
                    (dotimes (_ 163)
                      (execute-kbd-macro (kbd "<down>")))
                    ;; Zero SQLite queries, memoized projection preserved, sidebar untouched
                    (should (= db-calls 0))
                    (should (eq proj-before (etaf-value proj-cell)))
                    (should (= sb-rc-before
                               (plist-get (find-comp (etaf-runtime-inspect-tree rt)
                                                     "sidebar-pane")
                                          :render-count)))
                    ;; Virtual list scrolled deep selected row into mounted viewport!
                    (should (string-match-p "VRow-155" (buffer-string)))
                    (should-not (string-match-p "VRow-000" (buffer-string))))))))
        (when (buffer-live-p buf)
          (tabella-close))))))

(provide 'tabella-tests)
;;; tabella-tests.el ends here
