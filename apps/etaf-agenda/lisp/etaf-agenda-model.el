;;; etaf-agenda-model.el --- Reactive state, projections and undo of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the reactive application state, snapshot loading and incremental
;; patching, per-view lazy projections, lossless undo stack, audit log
;; writer and language/theme setters.  Container CRUD and navigation live
;; in `etaf-agenda-model-nav', entry mutations in `etaf-agenda-model-ops',
;; capture/edit/inspector lifecycle in `etaf-agenda-model-capture', and
;; pure-keyboard draft chips/triggers in `etaf-agenda-model-draft'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-store)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)

(declare-function etaf-agenda-open "etaf-agenda" (&optional file mount-options))

(defcustom etaf-agenda-section-limit 16
  "Initial visible rows mounted per section before progressive expansion.
Completed and historical archive sections start at half this limit so large
databases switch views instantaneously while remaining 100% reachable via
`j'/`k', `J'/`K' or the inline expand button."
  :type 'integer
  :group 'etaf-agenda)

;;; ---------------------------------------------------------------------------
;;; Identifiers, timestamps & hash helpers
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--unique-id (&optional prefix)
  "Return a fresh unique identifier string, optionally prefixed with PREFIX."
  (format "%s%s-%06d"
          (or prefix "")
          (format-time-string "%Y%m%dT%H%M%S")
          (random 1000000)))

(defun etaf-agenda--index (rows key)
  "Return a hash table indexing ROWS by (plist-get ROW KEY)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (row rows table)
      (puthash (plist-get row key) row table))))

(defun etaf-agenda--touch (entry)
  "Return a copy of ENTRY with `:updated' set to current epoch seconds."
  (plist-put (copy-sequence entry) :updated (time-convert nil 'integer)))

(defun etaf-agenda--write-log (model entry-id day event note)
  "Append one audit log row for ENTRY-ID on DAY with EVENT and NOTE in MODEL."
  (etaf-agenda--store-apply
   (plist-get model :store) 'logs
   (list (list 'insert (list :id (etaf-agenda--unique-id "log-")
                             :entry entry-id
                             :day day
                             :at (time-convert nil 'integer)
                             :event event
                             :note note)))))

;;; ---------------------------------------------------------------------------
;;; Model lifecycle, snapshot loading & incremental patching
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--read (model)
  "Return MODEL's published snapshot."
  (etaf-value (plist-get model :snapshot)))

(defun etaf-agenda--load (store day &optional full-year include-done)
  "Read STORE's indexed window around DAY without unbounded entry table scans.
When FULL-YEAR is non-nil, load all 12 month buckets of DAY's year.
When INCLUDE-DONE is non-nil, also load historical completed entries."
  (let* ((raw (etaf-agenda--store-load store day full-year (etaf-agenda--today)))
         (from-ymd (plist-get raw :from-ymd))
         (to-ymd (plist-get raw :to-ymd))
         (instances (plist-get raw :instances))
         (live-ht (make-hash-table :test #'equal))
         (del-ht (make-hash-table :test #'equal))
         (add-live (lambda (rows)
                     (dolist (row rows)
                       (puthash (plist-get row :id) row live-ht)))))
    (funcall add-live (etaf-agenda--store-entries-in-range store from-ymd to-ymd))
    (funcall add-live (etaf-agenda--store-entries-by-status
                       store '("open" "doing" "waiting" "deferred")))
    (funcall add-live (etaf-agenda--store-entries-by-status store "dropped"))
    (when include-done
      (funcall add-live (etaf-agenda--store-entries-by-status store "done")))
    (dolist (row (plist-get (etaf-agenda--store-page store 'entries '(:deleted 1))
                            :items))
      (puthash (plist-get row :id) row del-ht))
    (let ((missing-ids nil))
      (dolist (inst instances)
        (let ((eid (plist-get inst :entry)))
          (when (and eid (not (gethash eid live-ht)) (not (gethash eid del-ht)))
            (cl-pushnew eid missing-ids :test #'equal))))
      (when missing-ids
        (dolist (row (etaf-agenda--store-entries-by-ids store missing-ids))
          (if (etaf-agenda--deleted-p row)
              (puthash (plist-get row :id) row del-ht)
            (puthash (plist-get row :id) row live-ht)))))
    (list :day day
          :year-loaded (and full-year (/ day 10000))
          :all-done-loaded (and include-done t)
          :entries live-ht
          :deleted-entries del-ht
          :instances (etaf-agenda--index instances :id)
          :containers (plist-get raw :containers))))

(defun etaf-agenda--ensure-all-done (model)
  "Ensure historical completed entries are merged into MODEL's snapshot."
  (let ((snap (etaf-agenda--read model)))
    (unless (plist-get snap :all-done-loaded)
      (let* ((done-rows (etaf-agenda--store-entries-by-status
                         (plist-get model :store) "done"))
             (entries (copy-hash-table (plist-get snap :entries))))
        (dolist (row done-rows)
          (puthash (plist-get row :id) row entries))
        (etaf-set-value
         (plist-get model :snapshot)
         (list :day (plist-get snap :day)
               :year-loaded (plist-get snap :year-loaded)
               :all-done-loaded t
               :entries entries
               :deleted-entries (plist-get snap :deleted-entries)
               :instances (plist-get snap :instances)
               :containers (plist-get snap :containers)))))))

(defun etaf-agenda--query-hits-container-p (snapshot terms)
  "Return non-nil when any term in TERMS matches a container name in SNAPSHOT."
  (let ((names (cons (downcase (concat "inbox 收件箱 " (etaf-agenda-tr "Inbox")))
                     (mapcar (lambda (c) (downcase (or (plist-get c :name) "")))
                             (plist-get snapshot :containers)))))
    (cl-some (lambda (term)
               (let ((needle (downcase term)))
                 (cl-some (lambda (nm) (string-match-p (regexp-quote needle) nm))
                          names)))
             terms)))

(defun etaf-agenda--search-snapshot (store snapshot query)
  "Return a search-scoped snapshot using SQLite FTS5 when QUERY has text terms."
  (let ((trimmed (string-trim (or query ""))))
    (if (string-empty-p trimmed)
        snapshot
      (let ((hits (etaf-agenda--store-search store trimmed 200)))
        (if (eq hits :skip)
            snapshot
          (let ((ht (if (etaf-agenda--query-hits-container-p
                         snapshot (etaf-agenda--search-text-terms trimmed))
                        (copy-hash-table (plist-get snapshot :entries))
                      (make-hash-table :test #'equal))))
            (dolist (row hits)
              (puthash (plist-get row :id) row ht))
            (list :day (plist-get snapshot :day)
                  :year-loaded (plist-get snapshot :year-loaded)
                  :all-done-loaded (plist-get snapshot :all-done-loaded)
                  :entries ht
                  :deleted-entries (plist-get snapshot :deleted-entries)
                  :instances (plist-get snapshot :instances)
                  :containers (plist-get snapshot :containers))))))))

(defun etaf-agenda--year-mode-p (model)
  "Return non-nil when MODEL is displaying Calendar Year View."
  (and (eq (etaf-value (plist-get model :view)) 'calendar)
       (eq (etaf-value (plist-get model :calendar-mode)) 'year)))

(defun etaf-agenda--refresh-inspector-logs (model)
  "Reload `:inspector-logs' from store if an inspector entry is open in MODEL."
  (let ((id (etaf-value (plist-get model :inspector))))
    (etaf-set-value (plist-get model :inspector-logs)
                    (if id
                        (seq-take (etaf-agenda--store-logs-for-entry
                                   (plist-get model :store) id)
                                  8)
                      nil))))

(defun etaf-agenda--sync-activity (snapshot)
  "Publish today's schedule summary from SNAPSHOT to ETAF Live Activity."
  (when snapshot
    (let* ((today (etaf-agenda--today))
           (day-rows (etaf-agenda--collect-day snapshot today 'all))
           (overdue (length (plist-get day-rows :overdue)))
           (open-tasks (or (plist-get day-rows :open) 0))
           (events (seq-remove (lambda (r) (plist-get r :done))
                               (plist-get day-rows :events)))
           (now-hhmm (let ((d (decode-time)))
                       (+ (* (nth 2 d) 100) (nth 1 d))))
           (next-ev (or (seq-find (lambda (r)
                                    (let ((at (plist-get r :at)))
                                      (and (integerp at) (< at 99999) (>= at now-hhmm))))
                                  events)
                        (car events)))
           (total (+ overdue open-tasks (length events))))
      (if (<= total 0)
          (when (etaf-activity-get 'etaf-agenda)
            (etaf-activity-remove 'etaf-agenda))
        (let* ((ev-at (and next-ev (plist-get next-ev :at)))
               (ev-time (and (integerp ev-at) (< ev-at 99999)
                             (etaf-agenda--clock-label ev-at)))
               (ev-title (and next-ev (plist-get next-ev :title)))
               (compact (cond
                         ((and ev-time ev-title)
                          (format "%s %s" ev-time ev-title))
                         (ev-title ev-title)
                         ((> overdue 0)
                          (etaf-agenda-tr "Today %d · %d overdue"
                                          (+ open-tasks (length events)) overdue))
                         (t (etaf-agenda-tr "Today %d open" total))))
               (sub-parts
                (delq nil
                      (list (etaf-agenda-tr "Today %d open" (+ open-tasks (length events)))
                            (when (> overdue 0) (etaf-agenda-tr "%d overdue" overdue))
                            (when (and ev-time ev-title)
                              (etaf-agenda-tr "Next %s %s" ev-time ev-title))))))
          (etaf-activity-publish
           'etaf-agenda
           (list
            :app 'etaf-agenda
            :kind 'schedule
            :priority (if ev-time 60 50)
            :state (if ev-time 'active 'idle)
            :tone (if (> overdue 0) 'warning 'info)
            :icon "◷"
            :title (or ev-title (etaf-agenda-tr "Today's Agenda"))
            :subtitle (mapconcat #'identity sub-parts " · ")
            :compact compact
            :open (lambda ()
                    (when (fboundp 'etaf-agenda-open)
                      (etaf-agenda-open))))))))))

(defun etaf-agenda--publish (model snapshot &optional day)
  "Replace MODEL's snapshot with SNAPSHOT, updating DAY when given."
  (etaf-batch
   (when day
     (etaf-set-value (plist-get model :day) day))
   (etaf-set-value (plist-get model :snapshot) snapshot)
   (etaf-agenda--refresh-inspector-logs model))
  (etaf-agenda--sync-activity snapshot))

(defun etaf-agenda--reload (model &optional day)
  "Re-read MODEL's window around DAY (defaulting to its current day)."
  (let* ((day (or day (etaf-value (plist-get model :day))))
         (inc-done (or (memq (etaf-value (plist-get model :view)) '(list project))
                       (plist-get (etaf-agenda--read model) :all-done-loaded)))
         (snapshot (etaf-agenda--load (plist-get model :store) day
                                      (etaf-agenda--year-mode-p model)
                                      inc-done)))
    (etaf-agenda--publish model snapshot day)))

(defun etaf-agenda--patch-live-entries (old-ht put-entries del-entries purge-entries)
  "Return a copied live-entries hash table after applying mutations to OLD-HT."
  (if (or put-entries del-entries purge-entries)
      (let ((ht (copy-hash-table old-ht)))
        (dolist (e put-entries)
          (if (etaf-agenda--deleted-p e)
              (remhash (plist-get e :id) ht)
            (puthash (plist-get e :id) e ht)))
        (dolist (id del-entries) (remhash id ht))
        (dolist (id purge-entries) (remhash id ht))
        ht)
    old-ht))

(defun etaf-agenda--patch-deleted-entries
    (old-del old-live put-entries del-entries purge-entries)
  "Return a copied deleted-entries hash table from OLD-DEL and OLD-LIVE."
  (if (or put-entries del-entries purge-entries)
      (let ((ht (copy-hash-table (or old-del (make-hash-table :test #'equal)))))
        (dolist (e put-entries)
          (if (etaf-agenda--deleted-p e)
              (puthash (plist-get e :id) e ht)
            (remhash (plist-get e :id) ht)))
        (dolist (id del-entries)
          (when-let* ((orig (gethash id old-live)))
            (puthash id (plist-put (copy-sequence orig) :deleted 1) ht)))
        (dolist (id purge-entries) (remhash id ht))
        ht)
    old-del))

(cl-defun etaf-agenda--patch-snapshot
    (model &key put-entries del-entries purge-entries put-instances del-instances put-containers)
  "Incrementally patch MODEL's in-memory snapshot after SQLite writes succeed.
Creates fresh shallow copies of modified hash tables so reactive consumers
always observe a clean immutable snapshot without a full SQLite table scan."
  (let* ((old (etaf-agenda--read model))
         (entries (etaf-agenda--patch-live-entries
                   (plist-get old :entries) put-entries del-entries purge-entries))
         (deleted-entries (etaf-agenda--patch-deleted-entries
                           (plist-get old :deleted-entries)
                           (plist-get old :entries)
                           put-entries del-entries purge-entries))
         (instances (if (or put-instances del-instances)
                        (let ((ht (copy-hash-table (plist-get old :instances))))
                          (dolist (id del-instances) (remhash id ht))
                          (dolist (inst put-instances)
                            (puthash (plist-get inst :id) inst ht))
                          ht)
                      (plist-get old :instances)))
         (containers (if put-containers
                         (let ((base (copy-sequence (plist-get old :containers))))
                           (dolist (c put-containers base)
                             (setq base (seq-remove
                                         (lambda (r)
                                           (equal (plist-get r :id) (plist-get c :id)))
                                         base))
                             (unless (etaf-agenda--deleted-p c)
                               (setq base (append base (list c))))))
                       (plist-get old :containers)))
         (next (list :day (plist-get old :day)
                     :year-loaded (plist-get old :year-loaded)
                     :all-done-loaded (plist-get old :all-done-loaded)
                     :entries entries
                     :deleted-entries deleted-entries
                     :instances instances
                     :containers containers)))
    (etaf-agenda--publish model next)))

(defun etaf-agenda--make-model (&optional file)
  "Create a fresh agenda model over SQLite store FILE."
  (let* ((store (etaf-agenda--store-open file))
         (day (etaf-agenda--today))
         (saved-sb (etaf-agenda--store-meta-get store "sidebar-width"))
         (saved-rl (etaf-agenda--store-meta-get store "rail-width"))
         (sb-cols (if (and saved-sb (> (string-to-number saved-sb) 10))
                      (string-to-number saved-sb)
                    etaf-agenda-default-sidebar-cols))
         (rl-cols (if (and saved-rl (> (string-to-number saved-rl) 14))
                      (string-to-number saved-rl)
                    etaf-agenda-default-rail-cols))
         (initial-snapshot (etaf-agenda--load store day)))
    (etaf-agenda--sync-activity initial-snapshot)
    (list :store store
          :day (etaf-ref day :name 'etaf-agenda-day)
          :snapshot (etaf-ref initial-snapshot :name 'etaf-agenda-snapshot)
          :view (etaf-ref 'today :name 'etaf-agenda-view)
          :calendar-mode (etaf-ref 'month :name 'etaf-agenda-calendar-mode)
          :area (etaf-ref 'all :name 'etaf-agenda-area)
          :project (etaf-ref nil :name 'etaf-agenda-project)
          :grouping (etaf-ref 'time :name 'etaf-agenda-grouping)
          :show-completed (etaf-ref t :name 'etaf-agenda-show-completed)
          :query (etaf-ref "" :name 'etaf-agenda-query)
          :search-input (etaf-ref "" :name 'etaf-agenda-search-input)
          :selected (etaf-ref nil :name 'etaf-agenda-selected)
          :selected-habit-day (etaf-ref day :name 'etaf-agenda-habit-day)
          :inspector (etaf-ref nil :name 'etaf-agenda-inspector)
          :inspector-logs (etaf-ref nil :name 'etaf-agenda-inspector-logs)
          :inspector-body-editing (etaf-ref nil :name 'etaf-agenda-body-editing)
          :inspector-body-draft (etaf-ref "" :name 'etaf-agenda-body-draft)
          :editing (etaf-ref nil :name 'etaf-agenda-editing)
          :edit-draft (etaf-ref "" :name 'etaf-agenda-edit-draft)
          :drafting (etaf-ref nil :name 'etaf-agenda-drafting)
          :draft (etaf-ref "" :name 'etaf-agenda-draft)
          :draft-props (etaf-ref nil :name 'etaf-agenda-draft-props)
          :draft-chip (etaf-ref nil :name 'etaf-agenda-draft-chip)
          :draft-match-idx (etaf-ref 0 :name 'etaf-agenda-draft-match-idx)
          :draft-tab-completing (list nil)
          :draft-picking (list nil)
          :expanded-groups (etaf-ref nil :name 'etaf-agenda-expanded-groups)
          :language (etaf-ref (etaf-agenda-current-language) :name 'etaf-agenda-language)
          :theme (etaf-ref (etaf-agenda-resolved-theme-pair) :name 'etaf-agenda-theme)
          :width (etaf-ref 148 :name 'etaf-agenda-width)
          :width-px (etaf-ref 1036 :name 'etaf-agenda-width-px)
          :height (etaf-ref 42 :name 'etaf-agenda-height)
          :sidebar-width (etaf-ref sb-cols :name 'etaf-agenda-sidebar-width)
          :rail-width (etaf-ref rl-cols :name 'etaf-agenda-rail-width)
          :message (etaf-ref nil :name 'etaf-agenda-message)
          :ui-store (etaf-store-create '(:notice (:message nil)) :name 'etaf-agenda-ui)
          :plan-cache (list nil)
          :search-timer (list nil)
          :undo-stack (list nil))))

(defun etaf-agenda--cancel-search-timer (model)
  "Cancel MODEL's pending debounced search timer if active."
  (when-let* ((cell (plist-get model :search-timer))
              (tm (car cell)))
    (when (timerp tm) (cancel-timer tm))
    (setcar cell nil)))

(defun etaf-agenda--release (model)
  "Release MODEL's timers and store."
  (etaf-agenda--cancel-search-timer model)
  (etaf-agenda--store-close (plist-get model :store)))

(defun etaf-agenda--notice (model text)
  "Set MODEL's status notice to TEXT."
  (etaf-batch
    (etaf-set-value (plist-get model :message) text)
    (when-let* ((ui-store (plist-get model :ui-store)))
      (etaf-store-set ui-store '(:notice :message) text))))

;;; ---------------------------------------------------------------------------
;;; Scoped reactive projections
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-shell-plan (model)
  "Compute ONLY structural layout and top-level shell metadata for MODEL.
Does not track `:selected', `:editing', `:draft', `:drafting', `:search-input',
`:query', `:inspector-logs', `:inspector-body-editing' or `:selected-habit-day',
so row navigation and typing never trigger a full 3-pane shell re-render."
  (let* ((width (etaf-value (plist-get model :width)))
         (width-px (etaf-value (plist-get model :width-px)))
         (height (etaf-value (plist-get model :height)))
         (sb-cols (etaf-value (plist-get model :sidebar-width)))
         (rl-cols (etaf-value (plist-get model :rail-width)))
         (view (etaf-value (plist-get model :view)))
         (inspector-open (not (null (etaf-value (plist-get model :inspector)))))
         (layout (etaf-agenda-layout-metrics width height sb-cols rl-cols
                                             inspector-open view)))
    (list :view view
          :layout layout
          :width width
          :width-px width-px
          :height height
          :inspector-open inspector-open)))

(defun etaf-agenda--group-buckets-raw (view day-sections list-groups project-plan trash-rows)
  "Return `((GROUP-KEY ARCHIVE-P . ROWS) ...)' for VIEW's grouped data."
  (pcase view
    ('today
     (mapcar (lambda (sec)
               (let ((sid (plist-get sec :id)))
                 (cons sid (cons (eq sid 'migrated) (plist-get sec :rows)))))
             day-sections))
    ('list
     (mapcar (lambda (grp)
               (cons (plist-get grp :id)
                     (cons (not (null (plist-get grp :archive)))
                           (plist-get grp :rows))))
             list-groups))
    ('project
     (append
      (mapcar (lambda (st)
                (cons (plist-get st :id) (cons nil (plist-get st :rows))))
              (plist-get project-plan :stages))
      (when (plist-get project-plan :loose)
        (list (cons 'project-loose (cons nil (plist-get project-plan :loose)))))))
    ('trash
     (list (cons 'trash-all (cons nil trash-rows))))
    (_ nil)))

(defun etaf-agenda--compute-group-caps (buckets expanded-groups)
  "Compute `((GROUP-KEY . CAP) ...)' for BUCKETS and EXPANDED-GROUPS.
Shares an initial viewport row budget across unexpanded groups while keeping
at least 2-3 preview rows in lower groups so multi-group pages mount fast."
  (let* ((base (max 6 (or etaf-agenda-section-limit 16)))
         (budget (+ base 6))
         (caps nil))
    (dolist (bucket buckets (nreverse caps))
      (let* ((gkey (car bucket))
             (archive-p (cadr bucket))
             (total (length (cddr bucket)))
             (override (cdr (assoc gkey expanded-groups)))
             (cap
              (cond
               (override (max 3 override))
               ((zerop total) base)
               (t
                (let* ((group-max (if archive-p (max 4 (/ base 2)) base))
                       (min-preview (if archive-p 2 3))
                       (c (min group-max (max min-preview budget))))
                  (setq budget (max 0 (- budget (min total c))))
                  c)))))
        (push (cons gkey cap) caps)))))

(defun etaf-agenda--plan-view-data
    (snapshot view cal-mode grouping show-completed day area project-id query habit-anchor)
  "Compute active-view query slices for SNAPSHOT."
  (let* ((day-rows (when (memq view '(today calendar))
                     (etaf-agenda--collect-day snapshot day area query)))
         (day-sections (when (eq view 'today)
                         (etaf-agenda--day-sections day-rows)))
         (cross-date-hits (when (and (eq view 'today) (not (string-empty-p query)))
                            (etaf-agenda--cross-date-matches snapshot day area query)))
         (list-groups (when (eq view 'list)
                        (etaf-agenda--list-groups snapshot grouping area show-completed query)))
         (project-plan (when (eq view 'project)
                         (etaf-agenda--project-plan snapshot project-id query)))
         (habits (when (memq view '(today habits review))
                   (etaf-agenda--habit-plan snapshot habit-anchor
                                            (when (eq view 'habits) query)
                                            area)))
         (habit-stats (when (memq view '(today habits review))
                        (etaf-agenda--habit-stats habits habit-anchor)))
         (review (when (eq view 'review)
                   (etaf-agenda--review snapshot day habits area)))
         (trash-rows (when (eq view 'trash)
                       (etaf-agenda--trash-rows snapshot query)))
         (weeks (when (and (eq view 'calendar) (eq cal-mode 'month))
                  (etaf-agenda--month-weeks snapshot day area query)))
         (week-days (when (and (eq view 'calendar) (eq cal-mode 'week))
                      (etaf-agenda--week-days snapshot day area query)))
         (year-months (when (and (eq view 'calendar) (eq cal-mode 'year))
                        (etaf-agenda--year-months snapshot day area query)))
         (year-summary (when year-months
                         (etaf-agenda--year-summary year-months (/ day 10000)))))
    (list :day-rows day-rows
          :day-sections day-sections
          :cross-date-hits cross-date-hits
          :list-groups list-groups
          :project-plan project-plan
          :habits habits
          :habit-stats habit-stats
          :review review
          :trash-rows trash-rows
          :weeks weeks
          :week-days week-days
          :year-months year-months
          :year-summary year-summary)))

(defun etaf-agenda--plan-compute-core (store snapshot args)
  "Compute memoizable core plan plist for STORE, SNAPSHOT, and scalar ARGS."
  (let* ((lang (plist-get args :lang))
         (view (plist-get args :view))
         (cal-mode (plist-get args :cal-mode))
         (grouping (plist-get args :grouping))
         (show-completed (plist-get args :show-completed))
         (day (plist-get args :day))
         (today (plist-get args :today))
         (area (plist-get args :area))
         (project-ref (plist-get args :project-ref))
         (query (plist-get args :query))
         (width (plist-get args :width))
         (width-px (plist-get args :width-px))
         (height (plist-get args :height))
         (sb-cols (plist-get args :sb-cols))
         (rl-cols (plist-get args :rl-cols))
         (inspector-id (plist-get args :inspector-id))
         (habit-anchor (plist-get args :habit-anchor))
         (habit-day (plist-get args :habit-day))
         (expanded-groups (plist-get args :expanded-groups))
         (view-snap (etaf-agenda--search-snapshot store snapshot query))
         (inspector-entry (or (etaf-agenda--inspector-entry snapshot inspector-id today)
                              (etaf-agenda--inspector-entry view-snap inspector-id today)))
         (layout (etaf-agenda-layout-metrics width height sb-cols rl-cols
                                             (not (null inspector-entry)) view))
         (sidebar (etaf-agenda-sidebar-rows snapshot))
         (project-id (or project-ref
                         (plist-get (car (plist-get sidebar :projects)) :id)))
         (vdata (etaf-agenda--plan-view-data
                 view-snap view cal-mode grouping show-completed
                 day area project-id query habit-anchor))
         (day-rows (plist-get vdata :day-rows))
         (day-sections (plist-get vdata :day-sections))
         (list-groups (plist-get vdata :list-groups))
         (project-plan (plist-get vdata :project-plan))
         (habits (plist-get vdata :habits))
         (trash-rows (plist-get vdata :trash-rows))
         (visible-ids (etaf-agenda--visible-row-ids
                       view day-sections list-groups project-plan habits day-rows trash-rows))
         (buckets (etaf-agenda--group-buckets-raw
                   view day-sections list-groups project-plan trash-rows))
         (group-caps (etaf-agenda--compute-group-caps buckets expanded-groups))
         (area-label (pcase area
                       ('all (etaf-agenda-tr "All Areas"))
                       ('inbox (etaf-agenda-tr "Inbox"))
                       (_ (or (etaf-agenda--container-name snapshot area)
                              (etaf-agenda-tr "All Areas"))))))
    (append
     (list :view view :language lang :calendar-mode cal-mode
           :grouping grouping :show-completed show-completed
           :layout layout :width width :width-px width-px :height height
           :day day :today today
           :year (/ day 10000)
           :year-label (etaf-agenda-i18n-year-label (/ day 10000))
           :month (/ day 100)
           :month-label (etaf-agenda-i18n-month-year-label
                         (/ day 10000) (% (/ day 100) 100))
           :day-label (etaf-agenda--date-label day)
           :weekday-label (etaf-agenda--weekday-label day)
           :week (etaf-agenda--iso-week day)
           :area area :area-label area-label :project project-id :query query
           :sidebar sidebar
           :expanded-groups expanded-groups :group-caps group-caps
           :habit-anchor habit-anchor :habit-day habit-day
           :counts (list :open (or (plist-get day-rows :open) 0)
                         :done (or (plist-get day-rows :done) 0)
                         :overdue (length (plist-get day-rows :overdue))
                         :events (length (plist-get day-rows :events)))
           :visible-ids visible-ids
           :inspector-id inspector-id :inspector-entry inspector-entry)
     vdata)))

(defun etaf-agenda--read-plan-ref (model key &optional untrack)
  "Read reactive ref KEY from MODEL, untracked when UNTRACK is non-nil."
  (if untrack
      (etaf-untracked (etaf-value (plist-get model key)))
    (etaf-value (plist-get model key))))

(defun etaf-agenda-plan (model &optional untrack-transient)
  "Project MODEL's reactive refs into a view-scoped immutable plan plist.
Computes ONLY the active view's data and memoizes heavy query slices across
sibling components within the same reactive flush.  When UNTRACK-TRANSIENT is
non-nil, reads `:selected', `:editing', `:edit-draft' and `:draft' untracked
so list containers do not re-run on row selection moves."
  (let* ((snapshot (etaf-agenda--read model))
         (view (etaf-value (plist-get model :view)))
         (cal-mode (etaf-agenda--read-plan-ref model :calendar-mode (not (eq view 'calendar))))
         (grouping (etaf-agenda--read-plan-ref model :grouping (not (eq view 'list))))
         (show-completed (etaf-agenda--read-plan-ref model :show-completed (not (eq view 'list))))
         (day (etaf-value (plist-get model :day)))
         (area (etaf-value (plist-get model :area)))
         (project-ref (etaf-value (plist-get model :project)))
         (query (etaf-value (plist-get model :query)))
         (today (etaf-agenda--today))
         (habit-anchor (if (eq view 'habits) today day))
         (habit-day (or (etaf-agenda--read-plan-ref
                         model :selected-habit-day (not (eq view 'habits)))
                        habit-anchor))
         (inspector-id (etaf-agenda--read-plan-ref model :inspector untrack-transient))
         (width (etaf-value (plist-get model :width)))
         (width-px (etaf-value (plist-get model :width-px)))
         (height (etaf-value (plist-get model :height)))
         (sb-cols (etaf-value (plist-get model :sidebar-width)))
         (rl-cols (etaf-value (plist-get model :rail-width)))
         (expanded-groups (etaf-value (plist-get model :expanded-groups)))
         (lang (progn
                 (when-let* ((lref (plist-get model :language)))
                   (etaf-value lref))
                 (etaf-agenda-current-language)))
         (cache-cell (plist-get model :plan-cache))
         (cache-entry (car-safe cache-cell))
         (scalar-key (list lang view cal-mode grouping show-completed
                           day today area project-ref query
                           width width-px height sb-cols rl-cols
                           inspector-id habit-day expanded-groups
                           etaf-agenda-section-limit))
         (core
          (if (and cache-entry
                   (eq (nth 0 cache-entry) snapshot)
                   (equal (nth 1 cache-entry) scalar-key))
              (nth 2 cache-entry)
            (let ((computed (etaf-agenda--plan-compute-core
                             (plist-get model :store)
                             snapshot
                             (list :lang lang :view view :cal-mode cal-mode
                                   :grouping grouping :show-completed show-completed
                                   :day day :today today :area area
                                   :project-ref project-ref :query query
                                   :width width :width-px width-px :height height
                                   :sb-cols sb-cols :rl-cols rl-cols
                                   :inspector-id inspector-id
                                   :habit-anchor habit-anchor :habit-day habit-day
                                   :expanded-groups expanded-groups))))
              (when cache-cell
                (setcar cache-cell (list snapshot scalar-key computed)))
              computed))))
    (append (list :search-input (etaf-agenda--read-plan-ref model :search-input untrack-transient)
                  :selected (etaf-agenda--read-plan-ref model :selected untrack-transient)
                  :inspector-logs (etaf-agenda--read-plan-ref model :inspector-logs untrack-transient)
                  :inspector-body-editing
                  (etaf-agenda--read-plan-ref model :inspector-body-editing untrack-transient)
                  :inspector-body-draft (etaf-agenda--read-plan-ref model :inspector-body-draft t)
                  :editing (etaf-agenda--read-plan-ref model :editing untrack-transient)
                  :edit-draft (etaf-agenda--read-plan-ref model :edit-draft t)
                  :drafting (etaf-value (plist-get model :drafting))
                  :draft (etaf-agenda--read-plan-ref model :draft t)
                  :message (etaf-agenda--read-plan-ref model :message t))
            core)))

;;; ---------------------------------------------------------------------------
;;; Undo support (lossless across capture, toggle, migrate, delete, edit)
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--push-undo
    (model description entries instances &optional delete-instances delete-entries containers)
  "Push an undo snapshot onto MODEL's undo stack.
ENTRIES, INSTANCES and CONTAINERS are prior rows to restore via upsert;
DELETE-INSTANCES and DELETE-ENTRIES are new IDs to remove when undoing."
  (let ((cell (plist-get model :undo-stack))
        (item (list :description description
                    :entries entries
                    :instances instances
                    :containers containers
                    :delete-instances delete-instances
                    :delete-entries delete-entries)))
    (setcar cell (cons item (seq-take (car cell) 32)))))

(defun etaf-agenda-undo (model)
  "Undo the last entry, instance or container mutation in MODEL."
  (let* ((cell (plist-get model :undo-stack))
         (top (car (car cell))))
    (if (null top)
        (progn (etaf-agenda--notice model (etaf-agenda-tr "Nothing to undo")) nil)
      (setcar cell (cdr (car cell)))
      (let ((store (plist-get model :store)))
        (when-let* ((del-insts (plist-get top :delete-instances)))
          (etaf-agenda--store-apply
           store 'instances
           (mapcar (lambda (id) (list 'delete id)) del-insts)))
        (when-let* ((del-ents (plist-get top :delete-entries)))
          (etaf-agenda--store-apply
           store 'entries
           (mapcar (lambda (id) (list 'delete id)) del-ents))
          (when (member (etaf-value (plist-get model :inspector)) del-ents)
            (etaf-set-value (plist-get model :inspector) nil))
          (when (member (etaf-value (plist-get model :selected)) del-ents)
            (etaf-set-value (plist-get model :selected) nil)))
        (when-let* ((containers (plist-get top :containers)))
          (etaf-agenda--store-apply
           store 'containers
           (mapcar (lambda (row) (list 'upsert row)) containers)))
        (when-let* ((entries (plist-get top :entries)))
          (etaf-agenda--store-apply
           store 'entries
           (mapcar (lambda (row) (list 'upsert row)) entries)))
        (when-let* ((instances (plist-get top :instances)))
          (etaf-agenda--store-apply
           store 'instances
           (mapcar (lambda (row) (list 'upsert row)) instances))))
      (etaf-agenda--reload model)
      (etaf-agenda--notice model (etaf-agenda-tr "Undid: %s" (plist-get top :description)))
      t)))

;;; ---------------------------------------------------------------------------
;;; Language & theme setters
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-set-language (model lang)
  "Switch `etaf-agenda-language' to LANG and repaint MODEL in place."
  (let ((norm (etaf-agenda--normalize-language lang)))
    (etaf-batch
      (etaf-agenda--set-language-custom 'etaf-agenda-language norm)
      (when-let* ((lref (plist-get model :language)))
        (etaf-set-value lref norm)))))

(defun etaf-agenda-set-theme (model &optional family appearance)
  "Switch dual-theme FAMILY and/or APPEARANCE and repaint MODEL in place."
  (etaf-batch
    (when (or family appearance)
      (etaf-set-app-theme 'etaf-agenda 'inherit))
    (when family
      (etaf-dual-theme-set :family family))
    (when appearance
      (etaf-dual-theme-set :appearance appearance))
    (when-let* ((tref (plist-get model :theme)))
      (etaf-set-value tref (etaf-agenda-resolved-theme-pair)))
    (let* ((pal (etaf-agenda-palette))
           (fid (plist-get pal :family))
           (fmeta (cdr (assq fid (etaf-theme-families))))
           (flbl (etaf-agenda-tr (or (plist-get fmeta :label) (symbol-name fid))))
           (mlbl (etaf-agenda-tr
                  (if (eq (plist-get pal :effective-mode) 'dark) "Dark" "Light"))))
      (etaf-agenda--notice model (etaf-agenda-tr "Theme: %s · %s" flbl mlbl)))))

(provide 'etaf-agenda-model)
;;; etaf-agenda-model.el ends here
