;;; etaf-db-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported package inputs, outputs, errors and lifecycle for both v1
;; single-table Data Sources and v2 pooled multi-table schemas, migrations,
;; transactions, structured queries, and FTS5 search.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'etaf)

(defun etaf-db-test--database (file)
  "Return a small typed test DATABASE at FILE."
  (etaf-db-database
   file
   (etaf-db-table
    'items
    (list
     (etaf-db-column :id "id" :type 'integer :primary t)
     (etaf-db-column :name "name" :type 'text)
     (etaf-db-column :score "score" :type 'integer))
    :id)))

(cl-defmacro etaf-db-test--with-database ((database) &rest body)
  "Create a temporary DATABASE while evaluating BODY."
  (declare (indent 1))
  `(let* ((directory (make-temp-file "etaf-db-" t))
          (file (expand-file-name "data.sqlite" directory))
          (,database (etaf-db-test--database file)))
     (unwind-protect
         (progn
           (etaf-db-initialize ,database)
           (let ((mutate (plist-get (etaf-db-source ,database) :mutate)))
             (funcall mutate 'insert '(:id 1 :name "Ada" :score 10))
             (funcall mutate 'insert '(:id 2 :name "Grace" :score 20)))
           ,@body)
       (etaf-db-close ,database)
       (when (file-exists-p directory)
         (delete-directory directory t)))))

(cl-defmacro etaf-db-test--with-dir ((dir-var) &rest body)
  "Create temp directory DIR-VAR and guarantee 0 leaked pooled handles."
  (declare (indent 1))
  `(let ((,dir-var (make-temp-file "etaf-db-v2-" t)))
     (unwind-protect
         (progn ,@body)
       (etaf-db-close-all)
       (when (file-exists-p ,dir-var)
         (delete-directory ,dir-var t)))))

;;;; ==========================================================================
;;;; v1 Single-table Data Source compatibility tests (all 15 preserved)
;;;; ==========================================================================

(ert-deftest etaf-db-schema-rejects-unsafe-identifiers ()
  "Identifiers are validated before they can reach SQL text."
  (should-error (etaf-db-column :id "id; DROP TABLE items")
                :type 'etaf-db-schema-error)
  (should-error
   (etaf-db-table
    'items (list (etaf-db-column :id "id")) :missing)
   :type 'etaf-db-schema-error))

(ert-deftest etaf-db-source-loads-and-filters-pages ()
  "The source should implement ETAF Data's load capability."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (result (funcall (plist-get source :load) nil 1 1))
           (filtered (funcall (plist-get source :load)
                              '(:name "Grace") 1 10)))
      (should (= (plist-get result :total) 2))
      (should (= (length (plist-get result :items)) 1))
      (should (equal (plist-get (car (plist-get result :items)) :name)
                     "Ada"))
      (should (= (plist-get filtered :total) 1)))))

(ert-deftest etaf-db-source-mutations-are-visible-to-data-controller ()
  "Insert, update, and delete should share the Data source contract."
  (etaf-db-test--with-database (database)
    (let ((controller (etaf-data-controller (etaf-db-source database)
                                            :page-size 20 :auto-load t)))
      (unwind-protect
          (progn
            (let ((result (etaf-data-mutate
                           controller 'insert
                           '(:id 3 :name "Alan" :score 30))))
              (should (equal 'insert (plist-get result :operation)))
              (should (= 3 (plist-get result :id)))
              (should (= 1 (plist-get result :changes))))
            (should (= (etaf-value (etaf-data-total controller)) 3))
            (etaf-data-mutate controller 'update
                              '(:id 3 :name "Alan Turing" :score 31))
            (should (string= (plist-get
                              (car (cl-remove-if-not
                                    (lambda (row)
                                      (= (plist-get row :id) 3))
                                    (etaf-value
                                     (etaf-data-items controller))))
                              :name)
                             "Alan Turing"))
            (etaf-data-mutate controller 'delete 3)
            (should (= (etaf-value (etaf-data-total controller)) 2)))
        (etaf-data-stop controller)))))

(ert-deftest etaf-db-source-declares-provider-identity ()
  "Expose SQLite identity without depending on ETAF observer internals."
  (etaf-db-test--with-database (database)
    (let ((source (etaf-db-source database)))
      (should (eq 'sqlite (plist-get source :provider)))
      (should (functionp (plist-get source :load)))
      (should (functionp (plist-get source :mutate)))
      (should (functionp (plist-get source :mutate-batch)))
      (should-not (plist-member source :dispose)))))

(ert-deftest etaf-db-mutation-outcome-reports-commit ()
  "A committed SQLite mutation reports certainty and a reconciliation token."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (mutate (plist-get source :mutate))
           (outcome (funcall mutate 'insert
                             '(:id 3 :name "Alan" :score 30))))
      (should (eq (plist-get outcome :certainty) 'committed))
      (should (plist-get outcome :reconciliation-token))
      (should (equal (plist-get (plist-get outcome :result) :operation)
                     'insert))
      (should (= (plist-get (plist-get outcome :result) :id) 3))
      (should-not (plist-member outcome :external-commit-certainty))
      (should-not (plist-member outcome :mutation-result))
      (should-error (etaf-db-source 'not-a-database)
                    :type 'wrong-type-argument))))

(ert-deftest etaf-db-mutation-outcome-reports-rollback ()
  "A failed SQLite mutation reports rollback and preserves the original error."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (mutate (plist-get source :mutate))
           (outcome (funcall mutate 'insert
                             '(:id 1 :name "Duplicate" :score 99)))
           (loaded (funcall (plist-get source :load) nil 1 20)))
      (should (eq (plist-get outcome :certainty) 'rolled-back))
      (should (consp (plist-get outcome :error)))
      (should (plist-get outcome :reconciliation-token))
      (should-not (plist-member outcome :external-commit-certainty))
      (should-not (plist-member outcome :mutation-result))
      (should (= (plist-get loaded :total) 2)))))

(ert-deftest etaf-db-post-commit-signal-reports-unknown ()
  "A signal after sqlite-commit must not claim the committed write rolled back."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (mutate (plist-get source :mutate))
           (original-commit (symbol-function 'sqlite-commit))
           (outcome
            (cl-letf (((symbol-function 'sqlite-commit)
                       (lambda (connection)
                         (funcall original-commit connection)
                         (error "post-commit fault"))))
              (funcall mutate 'insert
                       '(:id 3 :name "Committed" :score 30))))
           (loaded (funcall (plist-get source :load) nil 1 20)))
      (should (eq (plist-get outcome :certainty) 'external-unknown))
      (should (= (plist-get loaded :total) 3)))))

(ert-deftest etaf-db-rollback-fault-reports-unknown ()
  "A rollback failure after a body error reports external uncertainty."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (mutate (plist-get source :mutate))
           (original-rollback (symbol-function 'sqlite-rollback))
           (outcome
            (cl-letf (((symbol-function 'sqlite-rollback)
                       (lambda (connection)
                         (funcall original-rollback connection)
                         (error "rollback fault"))))
              (funcall mutate 'insert
                       '(:id 1 :name "Duplicate" :score 99)))))
      (should (eq (plist-get outcome :certainty) 'external-unknown))
      ;; Pool evicts the uncertain handle and cleanly reopens on next read.
      (should-not (etaf-db-open-p database))
      (let ((loaded (funcall (plist-get source :load) nil 1 20)))
        (should (= (plist-get loaded :total) 2))
        (should (etaf-db-open-p database))))))

(ert-deftest etaf-db-v1-source-uses-pooled-wal-connection ()
  "v1 `etaf-db-source' reuses a persistent pooled WAL handle without reopening."
  (etaf-db-close-all)
  (etaf-db-test--with-dir (dir)
    (let* ((file (expand-file-name "v1-pooled.sqlite" dir))
           (database (etaf-db-test--database file))
           (source (etaf-db-source database))
           (load (plist-get source :load))
           (mutate (plist-get source :mutate))
           (batch (plist-get source :mutate-batch))
           (opens 0)
           (closes 0)
           (orig-open (symbol-function 'sqlite-open))
           (orig-close (symbol-function 'sqlite-close)))
      (etaf-db-initialize database)
      (funcall mutate 'insert '(:id 1 :name "Ada" :score 10))
      (funcall mutate 'insert '(:id 2 :name "Grace" :score 20))
      (should (etaf-db-open-p database))
      (should (= 1 (etaf-db-pool-size)))
      ;; Verify WAL journal mode is active on the v1 pooled handle.
      (let ((v2 (etaf-db-open file)))
        (should (= 1 (etaf-db-pool-size)))
        (should (equal "wal"
                       (downcase (caar (etaf-db-query-raw v2 "PRAGMA journal_mode"))))))
      ;; Repeated reads, mutations, and batches must reuse the pooled connection.
      (cl-letf (((symbol-function 'sqlite-open)
                 (lambda (&rest args)
                   (cl-incf opens)
                   (apply orig-open args)))
                ((symbol-function 'sqlite-close)
                 (lambda (&rest args)
                   (cl-incf closes)
                   (apply orig-close args))))
        (should (= 2 (plist-get (funcall load nil 1 20) :total)))
        (should (eq 'committed
                    (plist-get (funcall mutate 'insert
                                        '(:id 3 :name "Linus" :score 30))
                               :certainty)))
        (funcall batch '((upsert (:id 4 :name "Ken" :score 40))
                         (update (:id 3 :name "Linus T." :score 35))))
        (should (= 4 (plist-get (funcall load nil 1 20) :total))))
      (should (= 0 opens))
      (should (= 0 closes))
      ;; Closing releases the handle cleanly; next read auto-reopens.
      (should (etaf-db-close database))
      (should-not (etaf-db-open-p database))
      (should (= 0 (etaf-db-pool-size)))
      (should (= 4 (plist-get (funcall load nil 1 20) :total)))
      (should (etaf-db-open-p database))
      (should (= 1 (etaf-db-close-all)))
      (should (= 0 (etaf-db-pool-size))))))

(ert-deftest etaf-db-source-upsert-inserts-and-updates ()
  "Upsert should make the store match a record whether or not it exists."
  (etaf-db-test--with-database (database)
    (let ((controller (etaf-data-controller (etaf-db-source database)
                                            :page-size 20 :auto-load nil)))
      (unwind-protect
          (progn
            (let ((inserted (etaf-data-mutate
                             controller 'upsert
                             '(:id 3 :name "Alan" :score 30))))
              (should (eq 'upsert (plist-get inserted :operation)))
              (should (= 3 (plist-get inserted :id)))
              (should (= 1 (plist-get inserted :changes))))
            (let ((updated (etaf-data-mutate
                            controller 'upsert
                            '(:id 3 :name "Alan Turing" :score 31))))
              (should (= 3 (plist-get updated :id)))
              (should (= 1 (plist-get updated :changes))))
            (should (= 3 (etaf-value (etaf-data-total controller))))
            (let ((row (car (cl-remove-if-not
                             (lambda (item) (= (plist-get item :id) 3))
                             (etaf-value (etaf-data-items controller))))))
              (should (equal "Alan Turing" (plist-get row :name)))
              (should (= 31 (plist-get row :score)))))
        (etaf-data-stop controller)))))

(ert-deftest etaf-db-mutating-a-missing-row-signals ()
  "Update and replace report a missing identity like the memory source."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (mutate (plist-get source :mutate))
           (controller (etaf-data-controller source :auto-load nil)))
      (unwind-protect
          (progn
            (let ((upd (funcall mutate 'update '(:id 99 :name "Nobody")))
                  (rep (funcall mutate 'replace '(:id 99 :name "Nobody"))))
              (should (eq 'rolled-back (plist-get upd :certainty)))
              (should (eq 'etaf-db-error (car (plist-get upd :error))))
              (should (eq 'rolled-back (plist-get rep :certainty)))
              (should (eq 'etaf-db-error (car (plist-get rep :error)))))
            (should-error (etaf-data-mutate controller 'update '(:id 99 :name "Nobody"))
                          :type 'etaf-db-error)
            (should (eq 'rolled-back
                        (plist-get (etaf-data-mutation-outcome controller) :certainty)))
            (should-error (etaf-data-mutate controller 'replace '(:id 99 :name "Nobody"))
                          :type 'etaf-db-error))
        (etaf-data-stop controller)))))

(ert-deftest etaf-db-source-exposes-primary-key-identity ()
  "The source should supply the Data Controller item identity."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (item-key (plist-get source :item-key))
           (controller (etaf-data-controller source :page-size 20 :auto-load t)))
      (unwind-protect
          (progn
            (should (functionp item-key))
            (should (equal 2 (funcall item-key '(:id 2 :name "Grace" :score 20))))
            (should (equal 2 (etaf-data-item-identity
                              controller '(:id 2 :name "Grace" :score 20)))))
        (etaf-data-stop controller)))))

(ert-deftest etaf-db-mutate-batch-commits-atomically ()
  "A batch commits every statement together and rolls back on a failure."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (batch (plist-get source :mutate-batch))
           (results (funcall batch '((upsert (:id 3 :name "Alan" :score 30))
                                     (upsert (:id 4 :name "Barbara" :score 40))))))
      (should (equal '(3 4) (mapcar (lambda (result)
                                      (plist-get result :id))
                                    results)))
      (should (equal '(1 1) (mapcar (lambda (result)
                                      (plist-get result :changes))
                                    results)))
      (should-error
       (funcall batch '((upsert (:id 5 :name "Edsger" :score 50))
                        (replace (:id 99 :name "Nobody"))))
       :type 'etaf-db-error)
      (let ((loaded (funcall (plist-get source :load) nil 1 10)))
        (should (= 4 (plist-get loaded :total)))
        (should-not (cl-find 5 (plist-get loaded :items)
                             :key (lambda (row) (plist-get row :id))))))))

(ert-deftest etaf-db-source-supports-data-batch-reconciliation ()
  "ETAF Data's batch API writes through SQLite and reloads the page once."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (capabilities (etaf-data-source-capabilities source))
           (load (plist-get capabilities :load))
           (loads 0)
           (counting (apply #'etaf-data-source
                            (plist-put capabilities :load
                                       (lambda (&rest args)
                                         (cl-incf loads)
                                         (apply load args)))))
           (controller (etaf-data-controller counting :page-size 20
                                             :auto-load t)))
      (unwind-protect
          (progn
            (should (= 1 loads))
            (let ((result (etaf-data-mutate-many
                           controller
                           '((upsert (:id 3 :name "Alan" :score 30))
                             (upsert (:id 4 :name "Barbara" :score 40))))))
              (should (= 2 loads))
              (should (= 2 (plist-get result :changes)))
              (should (= (etaf-value (etaf-data-total controller)) 4))))
        (etaf-data-stop controller)))))

(ert-deftest etaf-db-initialize-adds-missing-nullable-columns ()
  "An existing database gains a nullable descriptor column in place."
  (let* ((directory (make-temp-file "etaf-db-migrate-" t))
         (file (expand-file-name "data.sqlite" directory))
         (old (etaf-db-database
               file
               (etaf-db-table
                'items
                (list (etaf-db-column :id "id" :type 'integer :primary t)
                      (etaf-db-column :name "name" :type 'text))
                :id)))
         (new (etaf-db-database
               file
               (etaf-db-table
                'items
                (list (etaf-db-column :id "id" :type 'integer :primary t)
                      (etaf-db-column :name "name" :type 'text)
                      (etaf-db-column :tags "tags" :type 'text :nullable t))
                :id))))
    (unwind-protect
        (progn
          (etaf-db-initialize old)
          (funcall (plist-get (etaf-db-source old) :mutate)
                   'insert '(:id 1 :name "Ada"))
          (etaf-db-initialize new)
          (let ((row (car (plist-get (funcall (plist-get (etaf-db-source new)
                                                        :load)
                                              nil 1 10)
                                     :items))))
            (should (equal "Ada" (plist-get row :name)))
            (should-not (plist-get row :tags)))
          (funcall (plist-get (etaf-db-source new) :mutate)
                   'upsert '(:id 1 :name "Ada" :tags "compiler"))
          (let ((row (car (plist-get (funcall (plist-get (etaf-db-source new)
                                                        :load)
                                              nil 1 10)
                                     :items))))
            (should (equal "compiler" (plist-get row :tags)))))
      (etaf-db-close file)
      (delete-directory directory t))))

(ert-deftest etaf-db-initialize-rejects-non-nullable-addition ()
  "A missing declared non-nullable column refuses to be added silently."
  (let* ((directory (make-temp-file "etaf-db-migrate-" t))
         (file (expand-file-name "data.sqlite" directory)))
    (unwind-protect
        (progn
          (etaf-db-initialize
           (etaf-db-database
            file
            (etaf-db-table
             'items
             (list (etaf-db-column :id "id" :type 'integer :primary t))
             :id)))
          (should-error
           (etaf-db-initialize
            (etaf-db-database
             file
             (etaf-db-table
              'items
              (list (etaf-db-column :id "id" :type 'integer :primary t)
                    (etaf-db-column :extra "extra" :type 'text))
              :id)))
           :type 'etaf-db-schema-error))
      (etaf-db-close file)
      (delete-directory directory t))))

;;;; ==========================================================================
;;;; v2 Persistent Connection Pool, Pragmas, Multi-table Schemas,
;;;; Migrations, Nested Transactions, Structured Query Engine & FTS5
;;;; ==========================================================================

(ert-deftest etaf-db-v2-pool-pragmas-and-lifecycle ()
  "Connection pool configures WAL/pragmas, reuses file handles, isolates :memory:, and leaks 0 handles."
  (etaf-db-close-all)
  (should (= (etaf-db-pool-size) 0))
  (should (etaf-db-available-p))
  (etaf-db-test--with-dir (dir)
    (let* ((file (expand-file-name "pool.sqlite3" dir))
           (schema (etaf-db-define-schema 'etaf-db-test-pool
                     :version 1
                     :tables '((:name kv
                                :columns ((k text :primary t)
                                          (v text :nullable t))
                                :primary-key (k)))))
           (db1 (etaf-db-open file schema))
           (db2 (etaf-db-open file 'etaf-db-test-pool))
           (mem1 (etaf-db-open :memory: schema))
           (mem2 (etaf-db-open :memory: schema)))
      (should (etaf-db-handle-p db1))
      (should (equal (etaf-db-handle-file db1) (expand-file-name file)))
      (should (eq (etaf-db-handle-file mem1) :memory:))
      ;; db1 and db2 share 1 file-backed pool slot; mem1 and mem2 each get 1 slot => 3 total.
      (should (= (etaf-db-pool-size) 3))
      (should (etaf-db-open-p db1))
      (should (etaf-db-open-p file))
      ;; Verify safe PRAGMAs on file-backed connection.
      (should (equal "wal" (downcase (caar (etaf-db-query-raw db1 "PRAGMA journal_mode")))))
      (should (= 5000 (caar (etaf-db-query-raw db1 "PRAGMA busy_timeout"))))
      (should (= 1 (caar (etaf-db-query-raw db1 "PRAGMA synchronous"))))
      (should (= 1 (caar (etaf-db-query-raw db1 "PRAGMA foreign_keys"))))
      ;; Memory handles are isolated from each other.
      (etaf-db-insert mem1 'kv '(:k "a" :v "one"))
      (should (= 1 (etaf-db-count mem1 'kv)))
      (should (= 0 (etaf-db-count mem2 'kv)))
      ;; File handle writes persist across close and auto-reopen.
      (etaf-db-insert db1 'kv '(:k "hello" :v "world"))
      (should (etaf-db-close file))
      (should-not (etaf-db-open-p db1))
      (should (= (etaf-db-pool-size) 2))
      ;; Subsequent read auto-reopens cleanly.
      (should (equal "world"
                     (plist-get (etaf-db-select-one db2 'kv :where '(= :k "hello")) :v)))
      (should (etaf-db-open-p db2))
      (should (= (etaf-db-pool-size) 3))
      ;; Close all releases every handle with 0 leaks.
      (should (= 3 (etaf-db-close-all)))
      (should (= 0 (etaf-db-pool-size)))
      (should-not (etaf-db-open-p db1))
      (should-not (etaf-db-open-p mem1)))))

(ert-deftest etaf-db-v2-multi-table-composite-pk-indexes-and-fk ()
  "Multi-table schemas support composite PKs, secondary indexes, and foreign keys."
  (etaf-db-test--with-dir (dir)
    (let* ((file (expand-file-name "multi.sqlite3" dir))
           (schema (etaf-db-define-schema 'etaf-db-test-multi
                     :version 1
                     :tables
                     '((:name notes
                        :columns ((id text :primary t)
                                  (title text)
                                  (updated text :nullable t))
                        :primary-key (id)
                        :indexes ((idx_notes_updated (updated . desc))))
                       (:name note_tags
                        :columns ((note_id text :references (notes id))
                                  (tag text))
                        :primary-key (note_id tag)
                        :indexes ((idx_note_tags_tag tag))))))
           (db (etaf-db-open file schema)))
      (should (= 1 (etaf-db-schema-version db)))
      ;; Verify indexes exist in sqlite_master.
      (let ((idxs (mapcar #'car
                          (etaf-db-query-raw
                           db "SELECT name FROM sqlite_master WHERE type = 'index'"))))
        (should (member "idx_notes_updated" idxs))
        (should (member "idx_note_tags_tag" idxs)))
      ;; Foreign key prevents orphan tag insert.
      (should-error (etaf-db-insert db 'note_tags '(:note_id "missing" :tag "elisp"))
                    :type 'etaf-db-error)
      ;; Valid insert + composite PK upsert (DO NOTHING for all-PK junction table).
      (etaf-db-insert db 'notes '(:id "n1" :title "Alpha" :updated "2026-12-20"))
      (etaf-db-upsert db 'note_tags '(:note_id "n1" :tag "elisp"))
      (etaf-db-upsert db 'note_tags '(:note_id "n1" :tag "elisp"))
      (etaf-db-upsert db 'note_tags '(:note_id "n1" :tag "sqlite"))
      (should (= 2 (etaf-db-count db 'note_tags :where '(= :note_id "n1"))))
      ;; Verify composite PK upsert with updatable payload column.
      (let* ((schema2 (etaf-db-define-schema 'etaf-db-test-comp-upd
                        :version 1
                        :tables '((:name kv
                                   :columns ((ns text) (k text) (v text))
                                   :primary-key (ns k)))))
             (mdb (etaf-db-open :memory: schema2)))
        (etaf-db-upsert mdb 'kv '(:ns "ext1" :k "theme" :v "light"))
        (etaf-db-upsert mdb 'kv '(:ns "ext1" :k "theme" :v "dark"))
        (etaf-db-upsert mdb 'kv '(:ns "ext2" :k "theme" :v "solar"))
        (should (= 2 (etaf-db-count mdb 'kv)))
        (should (equal "dark"
                       (plist-get (etaf-db-select-one
                                   mdb 'kv :where '(and (= :ns "ext1") (= :k "theme")))
                                  :v)))
        (etaf-db-close mdb))
      (etaf-db-close db)
      (should (= 0 (etaf-db-pool-size))))))

(ert-deftest etaf-db-v2-user-version-migrations-and-rollback ()
  "Ordered user_version migrations run inside a transaction and roll back on error."
  (etaf-db-test--with-dir (dir)
    (let* ((file (expand-file-name "migrate.sqlite3" dir))
           (s1 (etaf-db-define-schema 'etaf-db-test-mig-v1
                 :version 1
                 :tables '((:name items
                            :columns ((id integer :primary t)
                                      (name text))
                            :primary-key (id)))))
           (db1 (etaf-db-open file s1)))
      (etaf-db-insert db1 'items '(:id 1 :name "Ada"))
      (etaf-db-insert db1 'items '(:id 2 :name "Grace"))
      (should (= 1 (etaf-db-schema-version db1)))
      (etaf-db-close db1)
      ;; Failing migration must roll back user_version and DDL cleanly.
      (let ((bad-s2 (etaf-db-define-schema 'etaf-db-test-mig-bad
                      :version 2
                      :tables '((:name items
                                 :columns ((id integer :primary t)
                                           (name text)
                                           (rank integer :default 0))
                                 :primary-key (id)))
                      :migrations
                      (list (cons 2 (lambda (db)
                                      (etaf-db-exec db "ALTER TABLE items ADD COLUMN rank INTEGER DEFAULT 0")
                                      (error "simulated migration crash")))))))
        (should-error (etaf-db-open file bad-s2))
        (should (= 0 (etaf-db-pool-size)))
        ;; Verify rollback left DB untouched at version 1.
        (let ((check (etaf-db-open file s1)))
          (should (= 1 (etaf-db-schema-version check)))
          (should-not (member "rank" (etaf-db-table-columns check 'items)))
          (etaf-db-close check)))
      ;; Successful multi-step v1 -> v2 -> v3 migration runs in ascending order.
      (let* ((steps nil)
             (s3 (etaf-db-define-schema 'etaf-db-test-mig-v3
                   :version 3
                   :tables '((:name items
                              :columns ((id integer :primary t)
                                        (name text)
                                        (rank integer :default 0)
                                        (tag text :nullable t))
                              :primary-key (id)
                              :indexes ((idx_items_rank rank))))
                   :migrations
                   (list (cons 3 (lambda (db)
                                   (push 3 steps)
                                   (etaf-db-exec db "ALTER TABLE items ADD COLUMN tag TEXT")
                                   (etaf-db-update db 'items '(:tag "pioneer")
                                                   :where '(>= :rank 10))))
                         (cons 2 (lambda (db)
                                   (push 2 steps)
                                   (etaf-db-exec db "ALTER TABLE items ADD COLUMN rank INTEGER DEFAULT 0")
                                   (etaf-db-exec db "UPDATE items SET rank = id * 10"))))))
             (db3 (etaf-db-open file s3)))
        (should (equal (nreverse steps) '(2 3)))
        (should (= 3 (etaf-db-schema-version db3)))
        (let ((rows (etaf-db-select db3 'items :order-by '((:id . asc)))))
          (should (equal (mapcar (lambda (r) (plist-get r :rank)) rows) '(10 20)))
          (should (equal (mapcar (lambda (r) (plist-get r :tag)) rows)
                         '("pioneer" "pioneer"))))
        (etaf-db-close db3)
        ;; Reopening with older schema version signals etaf-db-schema-error.
        (should-error (etaf-db-open file s1) :type 'etaf-db-schema-error)
        (should (= 0 (etaf-db-pool-size)))))))

(ert-deftest etaf-db-v2-nested-savepoint-transactions ()
  "Nested transactions commit/release cleanly and roll back inner savepoints without losing outer work."
  (etaf-db-test--with-dir (_dir)
    (let* ((schema (etaf-db-define-schema 'etaf-db-test-tx
                     :version 1
                     :tables '((:name log
                                :columns ((id integer :primary t)
                                          (msg text))
                                :primary-key (id)))))
           (db (etaf-db-open :memory: schema)))
      ;; Outer transaction succeeds while an inner savepoint rolls back.
      (etaf-db-with-transaction db
        (etaf-db-insert db 'log '(:id 1 :msg "outer-before"))
        (should-error
         (etaf-db-with-transaction db
           (etaf-db-insert db 'log '(:id 2 :msg "inner-doomed"))
           (error "inner failure")))
        (etaf-db-with-transaction db
          (etaf-db-insert db 'log '(:id 3 :msg "inner-ok")))
        (etaf-db-insert db 'log '(:id 4 :msg "outer-after")))
      (should (equal '(1 3 4)
                     (mapcar (lambda (r) (plist-get r :id))
                             (etaf-db-select db 'log :order-by '((:id . asc))))))
      ;; Outer transaction error rolls back everything including committed inner savepoint.
      (should-error
       (etaf-db-with-transaction db
         (etaf-db-with-transaction db
           (etaf-db-insert db 'log '(:id 5 :msg "inner-committed")))
         (error "outer abort")))
      (should (= 3 (etaf-db-count db 'log)))
      (etaf-db-close db)
      (should (= 0 (etaf-db-pool-size))))))

(ert-deftest etaf-db-v2-structured-where-clauses-and-projection ()
  "All :where AST operators, ORDER BY, LIMIT, OFFSET, GROUP BY, DISTINCT, and safety checks work."
  (etaf-db-test--with-dir (_dir)
    (let* ((schema (etaf-db-define-schema 'etaf-db-test-query
                     :version 1
                     :tables '((:name tasks
                                :columns ((id integer :primary t)
                                          (title text)
                                          (status text)
                                          (priority integer)
                                          (due text :nullable t))
                                :primary-key (id)))))
           (db (etaf-db-open :memory: schema)))
      (etaf-db-with-transaction db
        (dolist (r '((:id 1 :title "Alpha fix" :status "open" :priority 1 :due "2026-12-01")
                     (:id 2 :title "Beta plan" :status "open" :priority 2 :due "2026-12-05")
                     (:id 3 :title "Gamma doc" :status "done" :priority 3 :due "2026-12-10")
                     (:id 4 :title "Delta 100% test" :status "open" :priority 2 :due nil)
                     (:id 5 :title "Epsilon review" :status "dropped" :priority 1 :due "2026-12-20")))
          (etaf-db-insert db 'tasks r)))
      ;; =, !=, <, <=, >, >=
      (should (= 3 (etaf-db-count db 'tasks :where '(= :status "open"))))
      (should (= 2 (etaf-db-count db 'tasks :where '(!= :status "open"))))
      (should (= 2 (etaf-db-count db 'tasks :where '(< :priority 2))))
      (should (= 4 (etaf-db-count db 'tasks :where '(<= :priority 2))))
      (should (= 1 (etaf-db-count db 'tasks :where '(> :priority 2))))
      (should (= 3 (etaf-db-count db 'tasks :where '(>= :priority 2))))
      ;; in (non-empty and empty list)
      (should (= 2 (etaf-db-count db 'tasks :where '(in :status ("done" "dropped")))))
      (should (= 0 (etaf-db-count db 'tasks :where '(in :status ()))))
      ;; between
      (should (= 2 (etaf-db-count db 'tasks :where '(between :due "2026-12-01" "2026-12-06"))))
      ;; like (plain and escaped)
      (should (= 1 (etaf-db-count db 'tasks :where '(like :title "%Gamma%"))))
      (should (= 1 (etaf-db-count db 'tasks :where '(like :title "%100\\%%" "\\"))))
      ;; is-null, not-null, (= col nil)
      (should (= 1 (etaf-db-count db 'tasks :where '(is-null :due))))
      (should (= 1 (etaf-db-count db 'tasks :where '(= :due nil))))
      (should (= 4 (etaf-db-count db 'tasks :where '(not-null :due))))
      ;; and, or, not
      (should (= 1 (etaf-db-count db 'tasks
                                  :where '(and (= :status "open")
                                               (not (is-null :due))
                                               (or (= :priority 1) (= :priority 3))))))
      ;; :columns, :order-by, :limit, :offset
      (let ((page (etaf-db-select db 'tasks
                                  :columns '(:id :priority)
                                  :where '(= :status "open")
                                  :order-by '((:priority . desc) (:id . asc))
                                  :limit 2 :offset 1)))
        (should (equal page '((:id 4 :priority 2) (:id 1 :priority 1)))))
      ;; :offset without :limit
      (should (= 2 (length (etaf-db-select db 'tasks :order-by '((:id . asc)) :offset 3))))
      ;; :group-by and :distinct
      (should (= 3 (length (etaf-db-select db 'tasks :columns '(:status) :group-by '(:status)))))
      (should (= 3 (length (etaf-db-select db 'tasks :columns '(:status) :distinct t))))
      ;; Update and delete
      (should (= 1 (etaf-db-update db 'tasks '(:id 4 :status "done"))))
      (should (= 2 (etaf-db-count db 'tasks :where '(= :status "done"))))
      (should (= 1 (etaf-db-delete db 'tasks :where '(= :id 5))))
      (should (= 4 (etaf-db-count db 'tasks)))
      ;; Injection and invalid identifier rejection
      (should-error (etaf-db-select db 'tasks :where "1=1; DROP TABLE tasks")
                    :type 'etaf-db-error)
      (should-error (etaf-db-select db 'tasks :where '(= :nonexistent "x"))
                    :type 'etaf-db-schema-error)
      (should-error (etaf-db-select db 'tasks :where '(bogus-op :id 1))
                    :type 'etaf-db-error)
      (etaf-db-close db)
      (should (= 0 (etaf-db-pool-size))))))

(ert-deftest etaf-db-v2-fts5-search-triggers-and-rebuild ()
  "FTS5 auto-syncs on insert/upsert/delete, supports bm25, snippets, :where, :literal, and rebuild."
  (etaf-db-test--with-dir (dir)
    (let* ((file (expand-file-name "fts.sqlite3" dir))
           (schema (etaf-db-define-schema 'etaf-db-test-fts
                     :version 1
                     :tables
                     '((:name articles
                        :columns ((id text :primary t)
                                  (category text)
                                  (title text)
                                  (body text))
                        :primary-key (id)
                        :fts (:name articles_fts
                              :columns (title body)
                              :tokenize "unicode61")))))
           (db (etaf-db-open file schema)))
      (etaf-db-with-transaction db
        (etaf-db-insert db 'articles
                        '(:id "a1" :category "emacs"
                          :title "SQLite WAL Mode"
                          :body "Write-ahead logging lets readers proceed without blocking."))
        (etaf-db-insert db 'articles
                        '(:id "a2" :category "lisp"
                          :title "Macro Hygiene"
                          :body "Avoid variable capture with gensym and widget-threshold checks."))
        (etaf-db-insert db 'articles
                        '(:id "a3" :category "emacs"
                          :title "FTS5 Search"
                          :body "Full-text search with unicode61 tokenizer and bm25 ranking.")))
      ;; Search with snippet and bm25 rank
      (let ((hits (etaf-db-fts-search db 'articles "tokenizer" :snippet-column :body)))
        (should (= 1 (length hits)))
        (should (equal "a3" (plist-get (car hits) :id)))
        (should (numberp (plist-get (car hits) :_rank)))
        (should (string-match-p "\\[tokenizer\\]" (plist-get (car hits) :_snippet))))
      ;; Search scoped with :where filter
      (let ((hits (etaf-db-fts-search db 'articles "readers OR macro"
                                      :where '(= :category "emacs"))))
        (should (= 1 (length hits)))
        (should (equal "a1" (plist-get (car hits) :id))))
      ;; Literal mode safely handles hyphenated identifiers without FTS5 NOT syntax error
      (let ((hits (etaf-db-fts-search db 'articles "widget-threshold" :literal t)))
        (should (= 1 (length hits)))
        (should (equal "a2" (plist-get (car hits) :id))))
      ;; Upsert updates FTS5 automatically via AFTER UPDATE trigger
      (etaf-db-upsert db 'articles
                      '(:id "a1" :category "emacs"
                        :title "Updated Title"
                        :body "Completely fresh content about bytecode compilation."))
      (should-not (etaf-db-fts-search db 'articles "logging"))
      (should (= 1 (length (etaf-db-fts-search db 'articles "bytecode"))))
      ;; Delete removes from FTS5 automatically via AFTER DELETE trigger
      (etaf-db-delete db 'articles :where '(= :id "a1"))
      (should-not (etaf-db-fts-search db 'articles "bytecode"))
      ;; Explicit rebuild succeeds and preserves index
      (should (etaf-db-fts-rebuild db 'articles))
      (should (= 1 (length (etaf-db-fts-search db 'articles "ranking"))))
      (etaf-db-close db)
      (should (= 0 (etaf-db-pool-size))))))

(ert-deftest etaf-db-v2-table-source-data-controller-bridge ()
  "v2 pooled tables bridge cleanly onto `etaf-data-controller' via `etaf-db-table-source'."
  (etaf-db-test--with-dir (_dir)
    (let* ((schema (etaf-db-define-schema 'etaf-db-test-bridge
                     :version 1
                     :tables '((:name widgets
                                :columns ((id text :primary t)
                                          (label text))
                                :primary-key (id)))))
           (db (etaf-db-open :memory: schema))
           (ctrl (etaf-data-controller (etaf-db-table-source db 'widgets)
                                       :page-size 10 :auto-load t)))
      (unwind-protect
          (progn
            (etaf-data-mutate-many ctrl '((upsert (:id "w1" :label "First"))
                                          (upsert (:id "w2" :label "Second"))))
            (should (= 2 (etaf-value (etaf-data-total ctrl))))
            (etaf-data-mutate ctrl 'update '(:id "w1" :label "Renamed"))
            (should (equal "Renamed"
                           (plist-get (etaf-db-select-one db 'widgets :where '(= :id "w1"))
                                      :label)))
            (etaf-data-mutate ctrl 'delete "w2")
            (should (= 1 (etaf-value (etaf-data-total ctrl)))))
        (etaf-data-stop ctrl)
        (etaf-db-close db))
      (should (= 0 (etaf-db-pool-size))))))

(provide 'etaf-db-tests)
;;; etaf-db-tests.el ends here
