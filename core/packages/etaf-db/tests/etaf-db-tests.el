;;; etaf-db-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported package inputs, outputs, errors and lifecycle.
;; Internal implementation details are outside this contract.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-db)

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
       (when (file-exists-p directory)
         (delete-directory directory t)))))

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

(ert-deftest etaf-db-close-after-commit-reports-unknown ()
  "A close signal after commit is also external uncertainty."
  (etaf-db-test--with-database (database)
    (let* ((source (etaf-db-source database))
           (mutate (plist-get source :mutate))
           (original-close (symbol-function 'sqlite-close))
           (outcome
            (cl-letf (((symbol-function 'sqlite-close)
                       (lambda (connection)
                         (funcall original-close connection)
                         (error "post-commit close fault"))))
              (funcall mutate 'insert
                       '(:id 3 :name "Committed" :score 30)))))
      (should (eq (plist-get outcome :certainty) 'external-unknown)))))

(ert-deftest etaf-db-source-upsert-inserts-and-updates ()
  "Upsert should make the store match a record whether or not it exists.
It returns the primary identity on both paths and does not duplicate a row."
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
  "Update and replace report a missing identity like the memory source.
A zero-change UPDATE must not read as a successful write."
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
  "The source should supply the Data Controller item identity.
A controller created without an explicit :item-key uses the primary key."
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
      (delete-directory directory t))))

(provide 'etaf-db-tests)
;;; etaf-db-tests.el ends here
