;;; etaf-data-source.el --- Data source capabilities and memory source -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Capability-based ETAF Data sources and the built-in in-memory source.
;; Kept separate from `etaf-data-controller' so source construction,
;; capability inspection and synchronous page preparation stay modular.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-async)

(define-error 'etaf-data-error "Invalid ETAF data operation")
(define-error 'etaf-data-stopped-error
  "ETAF data controller has been stopped"
  'etaf-data-error)

(defun etaf-data--signal-condition (condition)
  "Re-signal CONDITION data when non-nil."
  (when condition
    (signal (car condition) (cdr condition))))

(defun etaf-data--condition-object-p (condition)
  "Return non-nil when CONDITION is signalable condition data."
  (and (consp condition) (symbolp (car condition)) (proper-list-p (cdr condition))))

(defun etaf-data--capture-condition (function)
  "Call FUNCTION and return (:value VALUE) or (:condition CONDITION)."
  (condition-case condition
      (list :value (funcall function))
    ((error quit) (list :condition condition))))

;;;###autoload
(defun etaf-data-source (&rest capabilities)
  "Create a Data source from callable CAPABILITIES."
  (let ((load (plist-get capabilities :load))
        (provider (plist-get capabilities :provider)))
    (unless (functionp load)
      (signal 'wrong-type-argument (list 'functionp load)))
    (dolist (entry `((:mutate . ,(plist-get capabilities :mutate))
                     (:mutate-batch . ,(plist-get capabilities :mutate-batch))
                     (:dispose . ,(plist-get capabilities :dispose))
                     (:item-key . ,(plist-get capabilities :item-key))))
      (when (and (cdr entry) (not (functionp (cdr entry))))
        (signal 'wrong-type-argument (list 'functionp (cdr entry)))))
    (when (and (plist-member capabilities :provider)
               (not (and provider (symbolp provider) (not (keywordp provider)))))
      (signal 'wrong-type-argument (list 'symbolp provider)))
    (append (list :etaf-data-source t) capabilities)))

(defun etaf-data-source-p (value)
  "Return non-nil when VALUE is an ETAF Data source."
  (and (listp value)
       (eq (plist-get value :etaf-data-source) t)
       (functionp (plist-get value :load))))

;;;###autoload
(defun etaf-data-source-capabilities (source)
  "Return a fresh plist of SOURCE's supported capabilities for composition."
  (unless (etaf-data-source-p source)
    (signal 'wrong-type-argument (list 'etaf-data-source-p source)))
  (cl-loop for key in '(:load :mutate :mutate-batch :dispose
                              :item-key :provider :name)
           when (plist-member source key)
           append (list key (plist-get source key))))

(defun etaf-data--source-function (source key required-p)
  "Return SOURCE capability KEY, requiring it when REQUIRED-P is non-nil."
  (unless (etaf-data-source-p source)
    (signal 'wrong-type-argument (list 'etaf-data-source-p source)))
  (let ((function (plist-get source key)))
    (when (and required-p (not (functionp function)))
      (signal 'etaf-data-error (list (format "ETAF Data source lacks %S capability" key))))
    function))

(defun etaf-data--source-provider (source)
  "Return SOURCE's observer provider."
  (or (plist-get source :provider) 'data))

(defun etaf-data--source-load (source query page page-size)
  "Invoke SOURCE load for QUERY, PAGE and PAGE-SIZE."
  (etaf-observer-with-stage
      ((etaf-data--source-provider source) 'load :page page :page-size page-size)
    (funcall (etaf-data--source-function source :load t) query page page-size)))

(defun etaf-data--source-mutate (source operation payload)
  "Invoke SOURCE mutation OPERATION with PAYLOAD."
  (etaf-observer-with-stage
      ((etaf-data--source-provider source) 'mutate :operation operation)
    (funcall (etaf-data--source-function source :mutate t) operation payload)))

(defun etaf-data--source-mutate-batch (source operations)
  "Invoke SOURCE batch mutation capability with OPERATIONS."
  (etaf-observer-with-stage
      ((etaf-data--source-provider source) 'mutate :operation 'mutate-many
       :capability 'batch)
    (funcall (etaf-data--source-function source :mutate-batch t) operations)))

(defun etaf-data--record-value (record key)
  "Return RECORD's value for KEY from plist, alist or hash table records."
  (cond
   ((hash-table-p record) (gethash key record))
   ((and (proper-list-p record) (zerop (% (length record) 2))
         (keywordp (car record)))
    (plist-get record key))
   ((listp record) (alist-get key record nil nil #'equal))
   (t nil)))

(defun etaf-data--record-matches-p (record query)
  "Return non-nil when RECORD matches memory source QUERY."
  (cond
   ((null query) t)
   ((functionp query) (funcall query record))
   ((stringp query)
    (string-match-p (regexp-quote (downcase query))
                    (downcase (prin1-to-string record))))
   ((and (listp query) (keywordp (car query)))
    (cl-loop for (key value) on query by #'cddr
             always (equal (etaf-data--record-value record key) value)))
   ((listp query)
    (cl-loop for (key . value) in query
             always (equal (etaf-data--record-value record key) value)))
   (t (equal record query))))

(defun etaf-data--slice (items page page-size)
  "Return ITEMS for PAGE and PAGE-SIZE."
  (let* ((safe-page (max 1 (or page 1)))
         (safe-page-size (max 1 (or page-size 20)))
         (start (* (1- safe-page) safe-page-size))
         (length (length items))
         (end (min length (+ start safe-page-size))))
    (cond ((>= start length) nil)
          ;; Source lists are replaced, never mutated, so a whole page shares them.
          ((and (zerop start) (= end length)) items)
          (t (cl-subseq items start end)))))

(defun etaf-data--record-has-key-p (record key)
  "Return non-nil when RECORD is a hash table, plist or alist containing KEY."
  (cond
   ((hash-table-p record)
    (not (eq (gethash key record 'etaf-data--missing) 'etaf-data--missing)))
   ((and (proper-list-p record) (zerop (% (length record) 2))
         (keywordp (car record)))
    (let ((tail record)
          (found nil))
      (while (and (consp tail) (not found))
        (if (equal (car tail) key)
            (setq found t)
          (setq tail (cddr tail))))
      found))
   ((and (consp record) (cl-every #'consp record))
    (not (null (assoc key record))))
   (t nil)))

(defun etaf-data--memory-record-id (record id-key)
  "Return RECORD identity using ID-KEY."
  (if id-key (etaf-data--record-value record id-key) record))

(defun etaf-data--memory-replace (items id-key payload)
  "Return ITEMS with the record matching PAYLOAD replaced."
  (let* ((target-id (etaf-data--memory-record-id payload id-key))
         (matched-p nil)
         (next (mapcar (lambda (record)
                         (if (equal (etaf-data--memory-record-id record id-key)
                                    target-id)
                             (progn (setq matched-p t) payload)
                           record))
                       items)))
    (unless matched-p
      (error "No memory source record for id %S" target-id))
    next))

;;;###autoload
(cl-defun etaf-data-memory-source (items &key id-key name)
  "Create an in-memory Data source over ITEMS."
  (let ((records (etaf-ref (copy-sequence items)
                           :name (or name 'etaf-data-memory-source))))
    (etaf-data-source
     :name name
     :provider 'memory
     :item-key (and id-key
                    (lambda (record) (etaf-data--memory-record-id record id-key)))
     :load (lambda (query page page-size)
             (let* ((all (etaf-value records))
                    (filtered (if (null query) all
                                (cl-remove-if-not
                                 (lambda (record)
                                   (etaf-data--record-matches-p record query))
                                 all))))
               (list :items (etaf-data--slice filtered page page-size)
                     :total (length filtered)
                     :page (max 1 (or page 1))
                     :page-size (max 1 (or page-size 20)))))
     :mutate (lambda (operation payload)
               (pcase operation
                 ('insert
                  (setf (etaf-value records)
                        (append (etaf-value records) (list payload))))
                 ((or 'replace 'update)
                  (setf (etaf-value records)
                        (etaf-data--memory-replace (etaf-value records)
                                                   id-key payload)))
                 ('delete
                  (let ((target-id
                         (if (and id-key (etaf-data--record-has-key-p payload id-key))
                             (etaf-data--memory-record-id payload id-key)
                           payload)))
                    (setf (etaf-value records)
                          (cl-remove-if
                           (lambda (record)
                             (equal (etaf-data--memory-record-id record id-key)
                                    target-id))
                           (etaf-value records)))))
                 ('reset
                  (setf (etaf-value records) (copy-sequence payload)))
                 (_ (error "Unsupported memory source mutation: %S" operation)))
               (etaf-value records)))))

(defun etaf-data--normalize-result (result)
  "Return normalized source RESULT or signal."
  (unless (and (listp result) (or (null result) (keywordp (car result))))
    (error "ETAF Data source load must return a plist: %S" result))
  (unless (plist-member result :items)
    (error "ETAF Data source load result lacks :items"))
  result)

;;;###autoload
(defun etaf-data-source-load-page (source &optional query page page-size)
  "Load and normalize one SOURCE page without creating a Controller."
  (let* ((page (max 1 (or page 1)))
         (page-size (max 1 (or page-size 20)))
         (result (etaf-data--source-load source query page page-size)))
    (when (etaf--async-p result)
      (signal 'etaf-async-error
              (list "Asynchronous sources require a Data Controller")))
    (etaf-data--normalize-result result)))

(provide 'etaf-data-source)
;;; etaf-data-source.el ends here
