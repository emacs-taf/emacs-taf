;;; etaf-store-tests.el --- Tests for Store and Data inspector hooks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'etaf-test-support)

(ert-deftest etaf-store-path-isolation-and-updates ()
  "Updating one store path notifies only that branch and ancestors, never siblings."
  (let* ((store (etaf-store-create
                 '(:user (:name "Alice" :role "dev")
                   :filter (:query "" :limit 20))
                 :name 'test-store))
         (name-runs 0)
         (query-runs 0)
         (user-runs 0)
         (upper-name (etaf-store-select store '(:user :name) #'upcase))
         (stop-name (etaf-watch-effect
                     (lambda ()
                       (etaf-store-get store :user :name)
                       (cl-incf name-runs))))
         (stop-query (etaf-watch-effect
                      (lambda ()
                        (etaf-store-get store :filter :query)
                        (cl-incf query-runs))))
         (stop-user (etaf-watch-effect
                     (lambda ()
                       (etaf-store-get store :user)
                       (cl-incf user-runs)))))
    (unwind-protect
        (progn
          (should (etaf-store-p store))
          (should (equal (etaf-value upper-name) "ALICE"))
          (should (= name-runs 1))
          (should (= query-runs 1))
          (should (= user-runs 1))
          ;; Writing :filter :query must NOT wake :user or :user :name subscribers.
          (etaf-store-set store '(:filter :query) "etaf")
          (should (= query-runs 2))
          (should (= name-runs 1))
          (should (= user-runs 1))
          ;; Writing identical value is a no-op.
          (etaf-store-set store '(:filter :query) "etaf")
          (should (= query-runs 2))
          ;; Writing :user :name wakes :user :name and ancestor :user, not :filter :query.
          (etaf-store-update store '(:user :name) (lambda (s) (concat s "!")))
          (should (equal (etaf-value upper-name) "ALICE!"))
          (should (= name-runs 2))
          (should (= user-runs 2))
          (should (= query-runs 2))
          ;; Atomic patch updates both branches in one batch.
          (etaf-store-patch store
                            '(:user :role) "lead"
                            '(:filter :limit) 50)
          (should (equal (etaf-store-get store :user :role) "lead"))
          (should (= (etaf-store-get store :filter :limit) 50))
          ;; Snapshot is detached; reset restores initial values cleanly.
          (let ((snap (etaf-store-snapshot store)))
            (should (equal (plist-get (plist-get snap :user) :name) "Alice!")))
          (etaf-store-reset store)
          (should (equal (etaf-store-get store :user :name) "Alice"))
          (should (equal (etaf-store-get store :filter :query) "")))
      (funcall stop-name)
      (funcall stop-query)
      (funcall stop-user))))

(defun etaf-store-test--find (nodes pred)
  "Return the first node in NODES satisfying PRED in document order."
  (cl-loop for node in nodes
           for hit = (if (funcall pred node)
                         node
                       (etaf-store-test--find (plist-get node :children) pred))
           when hit return hit))

(etaf-define-component etaf-store-test-data-child (&key controller)
  :view (text (expr (format "child:%s" (etaf-value (etaf-data-status controller))))))

(etaf-define-component etaf-store-test-data-owner ()
  :bindings ((ctrl (etaf-data-controller
                    (etaf-data-memory-source
                     '((:id 1 :name "Ada") (:id 2 :name "Grace"))
                     :id-key :id)
                    :page-size 10
                    :auto-load t)))
  :view (column
          (text (expr (format "count:%d status:%s"
                              (length (etaf-value (etaf-data-items ctrl)))
                              (etaf-value (etaf-data-status ctrl)))))
          (etaf-store-test-data-child :controller ctrl)))

(ert-deftest etaf-inspect-component-data-controller-binding-returns-clean-status ()
  "Inspecting a Component with a live `etaf-data-controller' never loops or leaks refs."
  (let* ((buf (generate-new-buffer " *etaf-inspect-data*"))
         (view (etaf-view (column :width '(ch 40)
                                  (etaf-store-test-data-owner)))))
    (unwind-protect
        (progn
          (etaf-mount buf view '(:viewport-width 320 :viewport-height 20))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (tree (etaf-runtime-inspect-tree rt))
                 (owner (etaf-store-test--find
                         tree (lambda (n) (and (eq (plist-get n :kind) 'component)
                                               (eq (plist-get n :name) 'etaf-store-test-data-owner)))))
                 (child (etaf-store-test--find
                         tree (lambda (n) (and (eq (plist-get n :kind) 'component)
                                               (eq (plist-get n :name) 'etaf-store-test-data-child)))))
                 (owner-snap (etaf-runtime-inspect-component rt (plist-get owner :id)))
                 (child-snap (etaf-runtime-inspect-component rt (plist-get child :id)))
                 (ctrl-b (cl-find 'ctrl (plist-get owner-snap :bindings)
                                  :key (lambda (b) (plist-get b :name))))
                 (ctrl-p (cl-find 'controller (plist-get child-snap :props)
                                  :key (lambda (p) (plist-get p :name)))))
            (should ctrl-b)
            (should (eq (plist-get ctrl-b :kind) 'data-controller))
            (should (eq (plist-get ctrl-b :status) 'success))
            (should (= (plist-get ctrl-b :total) 2))
            (should (= (plist-get ctrl-b :page) 1))
            (should (= (plist-get ctrl-b :page-size) 10))
            (should (equal (plist-get ctrl-b :value-preview)
                           "page 1 · total 2 · success"))
            (should-not (plist-get ctrl-b :editable-p))
            (should ctrl-p)
            (should (equal (plist-get ctrl-p :value-preview) "#<etaf-data success>"))
            ;; Snapshot must serialize cleanly even without `print-circle'.
            (let ((print-circle nil))
              (should (stringp (prin1-to-string owner-snap)))
              (should (stringp (prin1-to-string child-snap))))))
      (when (buffer-live-p buf)
        (ignore-errors (etaf-unmount (etaf-runtime-for-buffer buf)))
        (kill-buffer buf)))))

(provide 'etaf-store-tests)
;;; etaf-store-tests.el ends here
