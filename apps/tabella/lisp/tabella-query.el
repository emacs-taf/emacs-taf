;;; tabella-query.el --- Pure Elisp filter, sort, group, stats, and search pipeline -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Decoupled pure query engine (inspired by AFFiNE `data-view' and AppFlowy
;; `flowy-database2') operating on in-memory record snapshots so view layers
;; stay storage-agnostic and sub-millisecond.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tabella-schema)

(defun tabella-query--record-value (record key)
  "Read property KEY from RECORD plist."
  (if (equal key "title")
      (or (plist-get record :title) "")
    (alist-get (intern key) (plist-get record :values))))

(defun tabella-query--match-rule (record base rule)
  "Return non-nil if RECORD satisfies filter RULE under BASE schema."
  (let* ((key (alist-get 'key rule))
         (op (alist-get 'op rule))
         (target (alist-get 'value rule))
         (prop (tabella-schema-find-property base key))
         (type (or (alist-get 'type prop) "text"))
         (val (tabella-query--record-value record key))
         (empty-p (tabella-schema-empty-value-p prop val)))
    (pcase op
      ("empty" empty-p)
      ("not_empty" (not empty-p))
      ("eq"
       (pcase type
         ("checkbox" (eq (eq val t) (eq target t)))
         ("number" (and (numberp val) (numberp target) (= val target)))
         (_ (equal (downcase (format "%s" (or val "")))
                   (downcase (format "%s" (or target "")))))))
      ("neq"
       (not (tabella-query--match-rule
             record base (list (cons 'key key) (cons 'op "eq") (cons 'value target)))))
      ("contains"
       (let ((hay (downcase (if (listp val)
                                (mapconcat (lambda (x) (format "%s" x)) val " ")
                              (format "%s" (or val "")))))
             (needle (downcase (format "%s" (or target "")))))
         (string-match-p (regexp-quote needle) hay)))
      ("not_contains"
       (not (tabella-query--match-rule
             record base (list (cons 'key key) (cons 'op "contains") (cons 'value target)))))
      ("has"
       (and (listp val) (member target val)))
      ("not_has"
       (not (and (listp val) (member target val))))
      ("group_eq"
       (equal (tabella-schema-status-group prop val) target))
      ("gt" (and (numberp val) (numberp target) (> val target)))
      ("gte" (and (numberp val) (numberp target) (>= val target)))
      ("lt" (and (numberp val) (numberp target) (< val target)))
      ("lte" (and (numberp val) (numberp target) (<= val target)))
      ("before" (and (stringp val) (stringp target) (string< val target)))
      ("after" (and (stringp val) (stringp target) (string< target val)))
      ("within_days"
       (and (stringp val) (numberp target)
            (let* ((now (format-time-string "%Y-%m-%d"))
                   (limit (format-time-string
                           "%Y-%m-%d"
                           (time-add (current-time) (days-to-time target)))))
              (and (not (string< val now)) (not (string< limit val))))))
      (_ t))))

(defun tabella-query-filter-records (records base filters &optional search-text)
  "Filter RECORDS of BASE using FILTERS alist and optional SEARCH-TEXT."
  (let* ((op (or (alist-get 'op filters) "and"))
         (rules (alist-get 'rules filters))
         (needle (downcase (string-trim (or search-text "")))))
    (seq-filter
     (lambda (rec)
       (and
        (not (plist-get rec :archived))
        (or (null rules)
            (if (equal op "or")
                (cl-some (lambda (r) (tabella-query--match-rule rec base r)) rules)
              (cl-every (lambda (r) (tabella-query--match-rule rec base r)) rules)))
        (or (string-empty-p needle)
            (string-match-p
             (regexp-quote needle)
             (downcase (or (plist-get rec :search-text)
                           (plist-get rec :title)
                           ""))))))
     records)))

(defun tabella-query--sort-key (record base key)
  "Return sortable (EMPTY-RANK . VALUE) pair for RECORD on property KEY."
  (let* ((prop (tabella-schema-find-property base key))
         (type (or (alist-get 'type prop) "text"))
         (val (tabella-query--record-value record key))
         (empty-p (tabella-schema-empty-value-p prop val)))
    (if empty-p
        (cons 1 nil)
      (cons
       0
       (pcase type
         ("number" (if (numberp val) val 0))
         ("checkbox" (if (eq val t) 1 0))
         ("status"
          (let* ((opts (alist-get 'options prop))
                 (g (tabella-schema-status-group prop val))
                 (gidx (or (cl-position g tabella-status-groups :test #'equal) 9))
                 (oidx (or (cl-position val opts
                                        :test (lambda (a o) (equal a (alist-get 'name o))))
                           99)))
            (+ (* gidx 100) oidx)))
         ("select"
          (let ((opts (alist-get 'options prop)))
            (or (cl-position val opts
                             :test (lambda (a o) (equal a (alist-get 'name o))))
                999)))
         ("multi_select"
          (if (listp val) (downcase (or (car val) "")) ""))
         (_ (downcase (format "%s" val))))))))

(defun tabella-query--compare-values (a b)
  "Compare two non-nil sort values A and B: return -1, 0, or 1."
  (cond
   ((and (numberp a) (numberp b))
    (cond ((< a b) -1) ((> a b) 1) (t 0)))
   (t
    (let ((sa (format "%s" a))
          (sb (format "%s" b)))
      (cond ((string< sa sb) -1) ((string< sb sa) 1) (t 0))))))

(defun tabella-query-sort-records (records base sorts)
  "Return a new list of RECORDS sorted by SORTS specs under BASE."
  (if (null sorts)
      (cl-sort (copy-sequence records)
               (lambda (a b)
                 (< (or (plist-get a :sort-order) 0)
                    (or (plist-get b :sort-order) 0))))
    (cl-sort
     (copy-sequence records)
     (lambda (ra rb)
       (catch 'cmp
         (dolist (spec sorts)
           (let* ((key (alist-get 'key spec))
                  (desc-p (equal (alist-get 'dir spec) "desc"))
                  (ka (tabella-query--sort-key ra base key))
                  (kb (tabella-query--sort-key rb base key)))
             ;; Empty values always sort last regardless of direction
             (cond
              ((< (car ka) (car kb)) (throw 'cmp t))
              ((> (car ka) (car kb)) (throw 'cmp nil))
              ((= (car ka) 0)
               (let ((c (tabella-query--compare-values (cdr ka) (cdr kb))))
                 (unless (zerop c)
                   (throw 'cmp (if desc-p (> c 0) (< c 0)))))))))
         (< (or (plist-get ra :sort-order) 0)
            (or (plist-get rb :sort-order) 0)))))))

;;; ---------------------------------------------------------------------------
;;; Board Grouping (with ungrouped + hidden_group_ids support)
;;; ---------------------------------------------------------------------------

(defun tabella-query-group-records (records base group-key &optional board-settings)
  "Group RECORDS by GROUP-KEY in BASE according to BOARD-SETTINGS.
Return plist (:visible LIST :hidden LIST) of column plists:
  (:id :name :tone :group :ungrouped :records)."
  (let* ((prop (tabella-schema-find-property base group-key))
         (opts (alist-get 'options prop))
         (hide-ungrouped (eq (alist-get 'hide_ungrouped_column board-settings) t))
         (hidden-ids (alist-get 'hidden_group_ids board-settings))
         (buckets (make-hash-table :test #'equal))
         (ungrouped nil)
         (visible nil)
         (hidden nil))
    (dolist (opt opts)
      (puthash (alist-get 'name opt) nil buckets))
    (dolist (rec records)
      (let* ((val (tabella-query--record-value rec group-key))
             (key-str (and (stringp val) (not (string-empty-p val)) val)))
        (if (and key-str (not (eq (gethash key-str buckets :missing) :missing)))
            (puthash key-str (append (gethash key-str buckets) (list rec)) buckets)
          (if key-str
              ;; Unknown option value still gets a bucket so no data is silently dropped
              (puthash key-str (append (gethash key-str buckets nil) (list rec)) buckets)
            (setq ungrouped (append ungrouped (list rec)))))))
    (dolist (opt opts)
      (let* ((oid (alist-get 'id opt))
             (name (alist-get 'name opt))
             (col (list :id oid
                        :name name
                        :tone (or (alist-get 'tone opt) "muted")
                        :group (alist-get 'group opt)
                        :ungrouped nil
                        :records (gethash name buckets))))
        (if (member oid hidden-ids)
            (push col hidden)
          (push col visible))))
    (when (and ungrouped (not hide-ungrouped))
      (push (list :id "__ungrouped__"
                  :name "未分组"
                  :tone "muted"
                  :group nil
                  :ungrouped t
                  :records ungrouped)
            visible))
    (list :visible (nreverse visible)
          :hidden (nreverse hidden))))

;;; ---------------------------------------------------------------------------
;;; 3-Family Table Calculate Statistics (Any / Checkbox / Number)
;;; ---------------------------------------------------------------------------

(defconst tabella-calc-any
  '("none" "count_all" "count_empty" "count_non_empty"
    "percent_empty" "percent_non_empty" "count_unique")
  "Calculation types available for every property type.")

(defconst tabella-calc-checkbox
  '("checked" "unchecked" "percent_checked" "percent_unchecked")
  "Additional calculation types for checkbox columns.")

(defconst tabella-calc-number
  '("sum" "average" "median" "min" "max" "range")
  "Additional calculation types for number columns.")

(defun tabella-query-allowed-calcs (prop-type)
  "Return ordered list of legal calculation identifiers for PROP-TYPE."
  (pcase prop-type
    ("checkbox" (append tabella-calc-any tabella-calc-checkbox))
    ("number" (append tabella-calc-any tabella-calc-number))
    (_ tabella-calc-any)))

(defun tabella-query--fmt-num (n)
  "Format number N cleanly without trailing `.00'."
  (if (and (numberp n) (= n (truncate n)))
      (number-to-string (truncate n))
    (replace-regexp-in-string
     "\\.?0+\\'" ""
     (format "%.2f" (float n)))))

(defun tabella-query-calculate (records prop calc-type)
  "Compute CALC-TYPE over RECORDS for PROP; return formatted label string or nil."
  (let* ((key (alist-get 'key prop))
         (total (length records))
         (vals (mapcar (lambda (r) (tabella-query--record-value r key)) records))
         (non-empty (seq-remove (lambda (v) (tabella-schema-empty-value-p prop v)) vals))
         (nums (seq-filter #'numberp vals)))
    (pcase calc-type
      ((or "none" 'nil "") nil)
      ("count_all" (format "COUNT %d" total))
      ("count_empty" (format "EMPTY %d" (- total (length non-empty))))
      ("count_non_empty" (format "FILLED %d" (length non-empty)))
      ("percent_empty"
       (format "EMPTY %s%%"
               (tabella-query--fmt-num
                (if (zerop total) 0 (* 100.0 (/ (float (- total (length non-empty))) total))))))
      ("percent_non_empty"
       (format "FILLED %s%%"
               (tabella-query--fmt-num
                (if (zerop total) 0 (* 100.0 (/ (float (length non-empty)) total))))))
      ("count_unique"
       (format "UNIQUE %d" (length (seq-uniq non-empty #'equal))))
      ("checked"
       (format "✓ %d" (seq-count (lambda (v) (eq v t)) vals)))
      ("unchecked"
       (format "☐ %d" (seq-count (lambda (v) (not (eq v t))) vals)))
      ("percent_checked"
       (let ((c (seq-count (lambda (v) (eq v t)) vals)))
         (format "✓ %s%%"
                 (tabella-query--fmt-num
                  (if (zerop total) 0 (* 100.0 (/ (float c) total)))))))
      ("percent_unchecked"
       (let ((c (seq-count (lambda (v) (not (eq v t))) vals)))
         (format "☐ %s%%"
                 (tabella-query--fmt-num
                  (if (zerop total) 0 (* 100.0 (/ (float c) total)))))))
      ("sum"
       (format "SUM %s" (tabella-query--fmt-num (apply #'+ 0 nums))))
      ("average"
       (format "AVG %s"
               (if nums (tabella-query--fmt-num (/ (float (apply #'+ 0 nums)) (length nums))) "0")))
      ("min"
       (format "MIN %s" (if nums (tabella-query--fmt-num (apply #'min nums)) "0")))
      ("max"
       (format "MAX %s" (if nums (tabella-query--fmt-num (apply #'max nums)) "0")))
      ("range"
       (format "RNG %s"
               (if nums (tabella-query--fmt-num (- (apply #'max nums) (apply #'min nums))) "0")))
      ("median"
       (if (null nums)
           "MED 0"
         (let* ((sorted (sort (copy-sequence nums) #'<))
                (n (length sorted))
                (mid (/ n 2))
                (med (if (cl-oddp n)
                         (nth mid sorted)
                       (/ (+ (float (nth (1- mid) sorted)) (nth mid sorted)) 2.0))))
           (format "MED %s" (tabella-query--fmt-num med)))))
      (_ nil))))

;;; ---------------------------------------------------------------------------
;;; Global Command Palette Search
;;; ---------------------------------------------------------------------------

(defun tabella-query-search-workspace (pages bases records query)
  "Search PAGES, BASES, and RECORDS by QUERY for the `C-k' command palette."
  (let ((q (downcase (string-trim (or query ""))))
        (items nil))
    (dolist (b bases)
      (unless (eq (alist-get 'archived b) t)
        (let ((title (or (alist-get 'title b) ""))
              (desc (or (alist-get 'description b) "")))
          (when (or (string-empty-p q)
                    (string-match-p (regexp-quote q) (downcase (concat title " " desc))))
            (push (list :kind 'base
                        :id (alist-get 'id b)
                        :label (format "▤ %s" title)
                        :detail "Base · 数据表")
                  items)))))
    (dolist (pg pages)
      (unless (plist-get pg :archived)
        (let ((title (or (plist-get pg :title) ""))
              (search (or (plist-get pg :search-text) "")))
          (when (or (string-empty-p q)
                    (string-match-p (regexp-quote q) (downcase (concat title " " search))))
            (push (list :kind 'page
                        :id (plist-get pg :id)
                        :base-id (plist-get pg :base-id)
                        :label (format "◫ %s" title)
                        :detail (or (plist-get pg :relpath) "Page"))
                  items)))))
    (dolist (rec records)
      (unless (or (plist-get rec :archived) (plist-get rec :page-id))
        (let ((title (or (plist-get rec :title) ""))
              (search (or (plist-get rec :search-text) "")))
          (when (or (string-empty-p q)
                    (string-match-p (regexp-quote q) (downcase (concat title " " search))))
            (push (list :kind 'record
                        :id (plist-get rec :id)
                        :base-id (plist-get rec :base-id)
                        :label (format "· %s" title)
                        :detail (format "Row · %s" (plist-get rec :base-id)))
                  items)))))
    (nreverse items)))

(provide 'tabella-query)
;;; tabella-query.el ends here
