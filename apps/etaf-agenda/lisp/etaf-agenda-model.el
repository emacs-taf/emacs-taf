;;; etaf-agenda-model.el --- Reactive state, mutations and undo of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the reactive application state, per-view lazy projections, state-machine
;; mutations, incremental snapshot patching, lossless undo stack and container
;; management.  All writes go to SQLite first and then patch or reload the
;; working window so the screen never diverges from the store.  No buffer or
;; view dependency lives here; every command operates on an explicit MODEL.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-shell)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-store)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-query)

(declare-function etaf-agenda-open "etaf-agenda" (&optional file mount-options))

(defcustom etaf-agenda-section-limit 16
  "Initial visible rows mounted per section before on-demand progressive expansion.
Completed and historical archive sections start at half this limit so large
databases switch views instantaneously while remaining 100% reachable via
`j'/`k', `J'/`K' or the inline expand button."
  :type 'integer
  :group 'etaf-agenda)

;;; ---------------------------------------------------------------------------
;;; Identifiers & hash helpers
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

;;; ---------------------------------------------------------------------------
;;; Model lifecycle, snapshot loading & incremental patching
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--read (model)
  "Return MODEL's published snapshot."
  (etaf-value (plist-get model :snapshot)))

(defun etaf-agenda--load (store day &optional full-year)
  "Read STORE's window around DAY and index live and deleted records.
When FULL-YEAR is non-nil, load all 12 month buckets of DAY's year."
  (let* ((raw (etaf-agenda--store-load store day full-year (etaf-agenda--today)))
         (all-entries (plist-get raw :entries)))
    (list :day day
          :year-loaded (and full-year (/ day 10000))
          :entries (etaf-agenda--index
                    (seq-remove #'etaf-agenda--deleted-p all-entries) :id)
          :deleted-entries (etaf-agenda--index
                            (seq-filter #'etaf-agenda--deleted-p all-entries) :id)
          :instances (etaf-agenda--index (plist-get raw :instances) :id)
          :containers (seq-remove #'etaf-agenda--deleted-p
                                  (plist-get raw :containers)))))

(defun etaf-agenda--year-mode-p (model)
  "Return non-nil when MODEL is displaying Calendar Year View."
  (and (eq (etaf-value (plist-get model :view)) 'calendar)
       (eq (etaf-value (plist-get model :calendar-mode)) 'year)))

(defun etaf-agenda--refresh-inspector-logs (model)
  "Reload `:inspector-logs' from store if an inspector entry is open."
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
         (snapshot (etaf-agenda--load (plist-get model :store) day
                                      (etaf-agenda--year-mode-p model))))
    (etaf-agenda--publish model snapshot day)))

(cl-defun etaf-agenda--patch-snapshot
    (model &key put-entries del-entries purge-entries put-instances del-instances put-containers)
  "Incrementally patch MODEL's in-memory snapshot after SQLite writes succeed.
Creates fresh shallow copies of modified hash tables so reactive consumers
always observe a clean immutable snapshot without a full SQLite table scan."
  (let* ((old (etaf-agenda--read model))
         (entries (if (or put-entries del-entries purge-entries)
                      (let ((ht (copy-hash-table (plist-get old :entries))))
                        (dolist (e put-entries)
                          (if (etaf-agenda--deleted-p e)
                              (remhash (plist-get e :id) ht)
                            (puthash (plist-get e :id) e ht)))
                        (dolist (id del-entries)
                          (remhash id ht))
                        (dolist (id purge-entries)
                          (remhash id ht))
                        ht)
                    (plist-get old :entries)))
         (deleted-entries
          (if (or put-entries del-entries purge-entries)
              (let ((ht (copy-hash-table (or (plist-get old :deleted-entries)
                                             (make-hash-table :test #'equal)))))
                (dolist (e put-entries)
                  (if (etaf-agenda--deleted-p e)
                      (puthash (plist-get e :id) e ht)
                    (remhash (plist-get e :id) ht)))
                (dolist (id del-entries)
                  (when-let* ((orig (gethash id (plist-get old :entries))))
                    (puthash id (plist-put (copy-sequence orig) :deleted 1) ht)))
                (dolist (id purge-entries)
                  (remhash id ht))
                ht)
            (plist-get old :deleted-entries)))
         (instances (if (or put-instances del-instances)
                        (let ((ht (copy-hash-table (plist-get old :instances))))
                          (dolist (id del-instances)
                            (remhash id ht))
                          (dolist (inst put-instances)
                            (puthash (plist-get inst :id) inst ht))
                          ht)
                      (plist-get old :instances)))
         (containers (if put-containers
                         (let ((base (copy-sequence (plist-get old :containers))))
                           (dolist (c put-containers base)
                             (setq base (seq-remove (lambda (r) (equal (plist-get r :id) (plist-get c :id))) base))
                             (unless (etaf-agenda--deleted-p c)
                               (setq base (append base (list c))))))
                       (plist-get old :containers)))
         (next (list :day (plist-get old :day)
                     :year-loaded (plist-get old :year-loaded)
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
;;; Scoped reactive projections (split so selection/typing never re-render shell)
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-shell-plan (model)
  "Compute ONLY structural layout and top-level shell metadata for MODEL.
Does NOT track `:selected', `:editing', `:draft', `:drafting', `:search-input',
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

(defun etaf-agenda-plan (model &optional untrack-transient)
  "Project MODEL's reactive refs into a view-scoped immutable plan plist.
Computes ONLY the active view's data and memoizes heavy query slices across
sibling components within the same reactive flush.  When UNTRACK-TRANSIENT is
non-nil, reads `:selected', `:editing', `:edit-draft' and `:draft' untracked
so list containers do not re-run on row selection moves."
  (let* ((snapshot (etaf-agenda--read model))
         (view (etaf-value (plist-get model :view)))
         (cal-mode (if (eq view 'calendar)
                       (etaf-value (plist-get model :calendar-mode))
                     (etaf-untracked (etaf-value (plist-get model :calendar-mode)))))
         (grouping (if (eq view 'list)
                       (etaf-value (plist-get model :grouping))
                     (etaf-untracked (etaf-value (plist-get model :grouping)))))
         (show-completed (if (eq view 'list)
                             (etaf-value (plist-get model :show-completed))
                           (etaf-untracked (etaf-value (plist-get model :show-completed)))))
         (day (etaf-value (plist-get model :day)))
         (area (etaf-value (plist-get model :area)))
         (project-ref (etaf-value (plist-get model :project)))
         (query (etaf-value (plist-get model :query)))
         (search-input (if untrack-transient
                           (etaf-untracked (etaf-value (plist-get model :search-input)))
                         (etaf-value (plist-get model :search-input))))
         (selected (if untrack-transient
                       (etaf-untracked (etaf-value (plist-get model :selected)))
                     (etaf-value (plist-get model :selected))))
         (today (etaf-agenda--today))
         (habit-anchor (if (eq view 'habits) today day))
         (habit-day (if (eq view 'habits)
                        (or (etaf-value (plist-get model :selected-habit-day)) habit-anchor)
                      (etaf-untracked (or (etaf-value (plist-get model :selected-habit-day)) habit-anchor))))
         (inspector-id (if untrack-transient
                           (etaf-untracked (etaf-value (plist-get model :inspector)))
                         (etaf-value (plist-get model :inspector))))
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
            (let* ((inspector-entry (etaf-agenda--inspector-entry snapshot inspector-id today))
                   (layout (etaf-agenda-layout-metrics width height sb-cols rl-cols
                                                       (not (null inspector-entry)) view))
                   (sidebar (etaf-agenda-sidebar-rows snapshot))
                   (project-id (or project-ref
                                   (plist-get (car (plist-get sidebar :projects)) :id)))
                   (day-rows (when (memq view '(today calendar))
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
                                   (etaf-agenda--year-summary year-months (/ day 10000))))
                   (visible-ids (etaf-agenda--visible-row-ids
                                 view day-sections list-groups project-plan habits day-rows trash-rows))
                   (buckets (etaf-agenda--group-buckets-raw
                             view day-sections list-groups project-plan trash-rows))
                   (group-caps (etaf-agenda--compute-group-caps buckets expanded-groups))
                   (area-label (pcase area
                                 ('all (etaf-agenda-tr "All Areas"))
                                 ('inbox (etaf-agenda-tr "Inbox"))
                                 (_ (or (etaf-agenda--container-name snapshot area)
                                        (etaf-agenda-tr "All Areas")))))
                   (computed
                    (list :view view
                          :language lang
                          :calendar-mode cal-mode
                          :grouping grouping
                          :show-completed show-completed
                          :layout layout
                          :width width
                          :width-px width-px
                          :height height
                          :day day
                          :today today
                          :year (/ day 10000)
                          :year-label (etaf-agenda-i18n-year-label (/ day 10000))
                          :month (/ day 100)
                          :month-label (etaf-agenda-i18n-month-year-label
                                        (/ day 10000) (% (/ day 100) 100))
                          :day-label (etaf-agenda--date-label day)
                          :weekday-label (etaf-agenda--weekday-label day)
                          :week (etaf-agenda--iso-week day)
                          :area area
                          :area-label area-label
                          :project project-id
                          :query query
                          :sidebar sidebar
                          :day-rows day-rows
                          :day-sections day-sections
                          :cross-date-hits cross-date-hits
                          :trash-rows trash-rows
                          :weeks weeks
                          :week-days week-days
                          :year-months year-months
                          :year-summary year-summary
                          :list-groups list-groups
                          :expanded-groups expanded-groups
                          :group-caps group-caps
                          :project-plan project-plan
                          :habits habits
                          :habit-stats habit-stats
                          :habit-anchor habit-anchor
                          :habit-day habit-day
                          :review review
                          :counts (list :open (or (plist-get day-rows :open) 0)
                                        :done (or (plist-get day-rows :done) 0)
                                        :overdue (length (plist-get day-rows :overdue))
                                        :events (length (plist-get day-rows :events)))
                          :visible-ids visible-ids
                          :inspector-id inspector-id
                          :inspector-entry inspector-entry)))
              (when cache-cell
                (setcar cache-cell (list snapshot scalar-key computed)))
              computed))))
    (append (list :search-input search-input
                  :selected selected
                  :inspector-logs (if untrack-transient
                                      (etaf-untracked (etaf-value (plist-get model :inspector-logs)))
                                    (etaf-value (plist-get model :inspector-logs)))
                  :inspector-body-editing (if untrack-transient
                                              (etaf-untracked (etaf-value (plist-get model :inspector-body-editing)))
                                            (etaf-value (plist-get model :inspector-body-editing)))
                  :inspector-body-draft (etaf-untracked (etaf-value (plist-get model :inspector-body-draft)))
                  :editing (if untrack-transient
                               (etaf-untracked (etaf-value (plist-get model :editing)))
                             (etaf-value (plist-get model :editing)))
                  :edit-draft (etaf-untracked (etaf-value (plist-get model :edit-draft)))
                  :drafting (etaf-value (plist-get model :drafting))
                  :draft (etaf-untracked (etaf-value (plist-get model :draft)))
                  :message (etaf-untracked (etaf-value (plist-get model :message))))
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
;;; Container CRUD
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-ensure-container (model kind name &optional parent goal)
  "Return container id for KIND and NAME in MODEL, creating it if missing."
  (let* ((trimmed (string-trim (or name "")))
         (snapshot (etaf-agenda--read model)))
    (unless (string-empty-p trimmed)
      (if-let* ((existing (etaf-agenda--find-container-by-name snapshot kind trimmed parent)))
          (plist-get existing :id)
        (let* ((same-kind (seq-filter (lambda (r) (equal (plist-get r :kind) kind))
                                      (plist-get snapshot :containers)))
               (max-sort (cl-reduce #'max same-kind
                                    :key (lambda (r) (or (plist-get r :sort) 0))
                                    :initial-value 0))
               (id (etaf-agenda--unique-id (concat kind "-")))
               (row (list :id id
                          :name trimmed
                          :kind kind
                          :parent parent
                          :goal goal
                          :status "active"
                          :deleted 0
                          :sort (1+ max-sort))))
          (etaf-agenda--store-apply (plist-get model :store) 'containers
                                    (list (list 'upsert row)))
          (etaf-agenda--patch-snapshot model :put-containers (list row))
          id)))))

(defun etaf-agenda-create-area (model name)
  "Create a new area named NAME in MODEL and return its id."
  (let ((trimmed (string-trim (or name ""))))
    (when (string-empty-p trimmed)
      (user-error "%s" (etaf-agenda-tr "Area name cannot be empty")))
    (let ((id (etaf-agenda-ensure-container model "area" trimmed)))
      (etaf-agenda--notice model (etaf-agenda-tr "Added area \"%s\"" trimmed))
      id)))

(defun etaf-agenda-create-project (model name &optional area-id goal)
  "Create a new project NAME in MODEL under optional AREA-ID and GOAL."
  (let ((trimmed (string-trim (or name ""))))
    (when (string-empty-p trimmed)
      (user-error "%s" (etaf-agenda-tr "Project name cannot be empty")))
    (let ((id (etaf-agenda-ensure-container model "project" trimmed area-id goal)))
      (etaf-agenda-set-project model id)
      (etaf-agenda--notice model (etaf-agenda-tr "Created project \"%s\"" trimmed))
      id)))

(defun etaf-agenda-create-stage (model project-id name)
  "Create a new stage NAME inside PROJECT-ID in MODEL."
  (let ((trimmed (string-trim (or name ""))))
    (unless project-id (user-error "%s" (etaf-agenda-tr "Select a project first")))
    (when (string-empty-p trimmed)
      (user-error "%s" (etaf-agenda-tr "Stage name cannot be empty")))
    (let ((id (etaf-agenda-ensure-container model "stage" trimmed project-id)))
      (etaf-agenda--notice model (etaf-agenda-tr "Added stage \"%s\"" trimmed))
      id)))

(defun etaf-agenda-rename-container (model id new-name)
  "Rename container ID (area, project or stage) to NEW-NAME with undo."
  (let* ((trimmed (string-trim (or new-name "")))
         (snapshot (etaf-agenda--read model))
         (orig (etaf-agenda--container-of snapshot id)))
    (unless orig (user-error "%s" (etaf-agenda-tr "Container does not exist")))
    (when (string-empty-p trimmed)
      (user-error "%s" (etaf-agenda-tr "Name cannot be empty")))
    (let ((updated (plist-put (copy-sequence orig) :name trimmed)))
      (etaf-agenda--push-undo model (etaf-agenda-tr "Rename \"%s\"" (plist-get orig :name))
                              nil nil nil nil (list orig))
      (etaf-agenda--store-apply (plist-get model :store) 'containers
                                (list (list 'upsert updated)))
      (etaf-agenda--patch-snapshot model :put-containers (list updated))
      (etaf-agenda--notice model (etaf-agenda-tr "Renamed to \"%s\"" trimmed))
      updated)))

(defun etaf-agenda-set-container-goal (model id goal)
  "Update project container ID's goal text to GOAL with undo."
  (let* ((snapshot (etaf-agenda--read model))
         (orig (etaf-agenda--container-of snapshot id))
         (clean (string-trim (or goal ""))))
    (unless orig (user-error "%s" (etaf-agenda-tr "Project does not exist")))
    (let ((updated (plist-put (copy-sequence orig) :goal
                              (unless (string-empty-p clean) clean))))
      (etaf-agenda--push-undo model (etaf-agenda-tr "Edit project goal")
                              nil nil nil nil (list orig))
      (etaf-agenda--store-apply (plist-get model :store) 'containers
                                (list (list 'upsert updated)))
      (etaf-agenda--patch-snapshot model :put-containers (list updated))
      (etaf-agenda--notice model (if (string-empty-p clean)
                                     (etaf-agenda-tr "Cleared project goal")
                                   (etaf-agenda-tr "Updated project goal")))
      updated)))

(defun etaf-agenda-archive-container (model id &optional restore)
  "Archive container ID (or restore it to active when RESTORE is non-nil)."
  (let* ((snapshot (etaf-agenda--read model))
         (orig (etaf-agenda--container-of snapshot id)))
    (unless orig (user-error "%s" (etaf-agenda-tr "Container does not exist")))
    (let* ((next-status (if restore "active" "archived"))
           (updated (plist-put (copy-sequence orig) :status next-status)))
      (etaf-agenda--push-undo model (if restore
                                        (etaf-agenda-tr "Restore container")
                                      (etaf-agenda-tr "Archive container"))
                              nil nil nil nil (list orig))
      (etaf-agenda--store-apply (plist-get model :store) 'containers
                                (list (list 'upsert updated)))
      (etaf-agenda--patch-snapshot model :put-containers (list updated))
      (when (and (not restore) (equal (etaf-value (plist-get model :area)) id))
        (etaf-set-value (plist-get model :area) 'all))
      (when (and (not restore) (equal (etaf-value (plist-get model :project)) id))
        (etaf-set-value (plist-get model :project) nil))
      (etaf-agenda--notice model (if restore
                                     (etaf-agenda-tr "Restored \"%s\"" (plist-get orig :name))
                                   (etaf-agenda-tr "Archived \"%s\" (u to undo)"
                                                   (plist-get orig :name))))
      updated)))

(defun etaf-agenda-delete-container (model id)
  "Soft-delete container ID while keeping entries safe in inbox/unprojected."
  (let* ((snapshot (etaf-agenda--read model))
         (orig (etaf-agenda--container-of snapshot id)))
    (unless orig (user-error "%s" (etaf-agenda-tr "Container does not exist")))
    (let* ((kind (plist-get orig :kind))
           (child-stages
            (when (equal kind "project")
              (seq-filter (lambda (c)
                            (and (equal (plist-get c :kind) "stage")
                                 (equal (plist-get c :parent) id)))
                          (plist-get snapshot :containers))))
           (del-containers (cons orig child-stages))
           (updated-containers
            (mapcar (lambda (c) (plist-put (copy-sequence c) :deleted 1))
                    del-containers))
           (old-entries nil)
           (put-entries nil))
      (maphash
       (lambda (_eid e)
         (let ((hit (pcase kind
                      ("area" (equal (plist-get e :area) id))
                      ("project" (equal (plist-get e :project) id))
                      ("stage" (equal (plist-get e :stage) id))
                      (_ nil))))
           (when hit
             (push e old-entries)
             (let ((copy (copy-sequence e)))
               (pcase kind
                 ("area" (setq copy (plist-put copy :area nil)))
                 ("project" (setq copy (plist-put (plist-put copy :project nil) :stage nil)))
                 ("stage" (setq copy (plist-put copy :stage nil))))
               (push (etaf-agenda--touch copy) put-entries)))))
       (plist-get snapshot :entries))
      (etaf-agenda--push-undo model (etaf-agenda-tr "Delete \"%s\"" (plist-get orig :name))
                              old-entries nil nil nil del-containers)
      (etaf-agenda--store-apply (plist-get model :store) 'containers
                                (mapcar (lambda (c) (list 'upsert c)) updated-containers))
      (when put-entries
        (etaf-agenda--store-apply (plist-get model :store) 'entries
                                  (mapcar (lambda (e) (list 'replace e)) put-entries)))
      (when (equal (etaf-value (plist-get model :area)) id)
        (etaf-set-value (plist-get model :area) 'all))
      (when (equal (etaf-value (plist-get model :project)) id)
        (etaf-set-value (plist-get model :project) nil))
      (etaf-agenda--patch-snapshot model
                                   :put-containers updated-containers
                                   :put-entries put-entries)
      (etaf-agenda--notice
       model (etaf-agenda-tr
              "Deleted \"%s\"; %d linked items kept in Inbox (u to undo)"
              (plist-get orig :name) (length put-entries))))))

;;; ---------------------------------------------------------------------------
;;; Navigation & selection
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-group-limit (expanded-groups group-key &optional archive-p group-caps)
  "Return the mounted row cap for GROUP-KEY from GROUP-CAPS or EXPANDED-GROUPS."
  (or (cdr (assoc group-key group-caps))
      (let* ((base (max 6 (or etaf-agenda-section-limit 16)))
             (default-cap (if archive-p (max 4 (/ base 2)) base))
             (override (cdr (assoc group-key expanded-groups))))
        (max default-cap (or override 0)))))

(defun etaf-agenda-expand-group (model group-key &optional total)
  "Expand GROUP-KEY in MODEL by another section window (or to TOTAL)."
  (let* ((plan (etaf-agenda-plan model t))
         (cur-alist (etaf-value (plist-get model :expanded-groups)))
         (step (max 16 (* 2 (max 8 (or etaf-agenda-section-limit 16)))))
         (cur (etaf-agenda-group-limit cur-alist group-key nil
                                       (plist-get plan :group-caps)))
         (next (if (and total (<= (- total cur) step))
                   total
                 (+ cur step)))
         (cleaned (assoc-delete-all group-key (copy-sequence cur-alist))))
    (etaf-set-value (plist-get model :expanded-groups)
                    (cons (cons group-key next) cleaned))))

(defun etaf-agenda--group-buckets-of-plan (plan)
  "Return `((GROUP-KEY ARCHIVE-P . ROWS) ...)' for PLAN's active view."
  (etaf-agenda--group-buckets-raw
   (plist-get plan :view)
   (plist-get plan :day-sections)
   (plist-get plan :list-groups)
   (plist-get plan :project-plan)
   (plist-get plan :trash-rows)))

(defun etaf-agenda--ensure-row-expanded (model plan row-id)
  "Ensure the group containing ROW-ID in PLAN is expanded past ROW-ID's index."
  (when row-id
    (let ((expanded (etaf-value (plist-get model :expanded-groups)))
          (group-caps (plist-get plan :group-caps)))
      (dolist (bucket (etaf-agenda--group-buckets-of-plan plan))
        (let* ((gkey (car bucket))
               (archive-p (cadr bucket))
               (rows (cddr bucket))
               (idx (cl-position row-id rows
                                 :key (lambda (r) (plist-get r :id))
                                 :test #'equal)))
          (when idx
            (let ((cap (etaf-agenda-group-limit expanded gkey archive-p group-caps)))
              (when (>= idx cap)
                (let* ((step (max 16 (or etaf-agenda-section-limit 16)))
                       (next (+ idx step))
                       (cleaned (assoc-delete-all gkey (copy-sequence expanded))))
                  (etaf-set-value (plist-get model :expanded-groups)
                                  (cons (cons gkey next) cleaned)))))))))))

(defun etaf-agenda-set-view (model view)
  "Switch MODEL to VIEW in a single batched reactive flush."
  (when (and (eq view 'calendar)
             (eq (etaf-value (plist-get model :calendar-mode)) 'year)
             (not (eql (plist-get (etaf-agenda--read model) :year-loaded)
                       (/ (etaf-value (plist-get model :day)) 10000))))
    (etaf-agenda--reload model))
  (etaf-batch
   (etaf-set-value (plist-get model :view) view)
   (etaf-set-value (plist-get model :editing) nil)
   (etaf-set-value (plist-get model :drafting) nil)
   (etaf-set-value (plist-get model :draft-props) nil)
   (etaf-set-value (plist-get model :expanded-groups) nil)
   (etaf-set-value (plist-get model :inspector-body-editing) nil)
   (etaf-agenda--notice model nil)
   (when (eq view 'habits)
     (let* ((today (etaf-agenda--today))
            (start (etaf-agenda--shift today (- (1- etaf-agenda-habit-days))))
            (cur (or (etaf-value (plist-get model :selected-habit-day)) today)))
       (when (or (< cur start) (> cur today))
         (etaf-set-value (plist-get model :selected-habit-day) today))))
   (let* ((plan (etaf-agenda-plan model t))
          (ids (plist-get plan :visible-ids))
          (cur (etaf-value (plist-get model :selected))))
     (unless (and cur (member cur ids))
       (etaf-set-value (plist-get model :selected) (car ids))))))

(defun etaf-agenda-set-calendar-mode (model mode)
  "Set MODEL's calendar sub-view MODE (`year', `month' or `week')."
  (etaf-set-value (plist-get model :calendar-mode) mode)
  (when (and (eq mode 'year)
             (not (eql (plist-get (etaf-agenda--read model) :year-loaded)
                       (/ (etaf-value (plist-get model :day)) 10000))))
    (etaf-agenda--reload model)))

(defun etaf-agenda-toggle-calendar-mode (model)
  "Cycle MODEL across Year -> Month -> Week calendar views."
  (let ((next (pcase (etaf-value (plist-get model :calendar-mode))
                ('year 'month)
                ('month 'week)
                (_ 'year))))
    (etaf-agenda-set-calendar-mode model next)
    (etaf-agenda--notice model
                         (pcase next
                           ('year (etaf-agenda-tr "Switched to Year view"))
                           ('month (etaf-agenda-tr "Switched to Month view"))
                           (_ (etaf-agenda-tr "Switched to Week view"))))))

(defun etaf-agenda-set-grouping (model grouping)
  "Set MODEL's List page GROUPING (`time', `area', `project', `status')."
  (etaf-batch
   (etaf-set-value (plist-get model :grouping) grouping)
   (etaf-agenda--notice model nil)))

(defun etaf-agenda-cycle-grouping (model)
  "Cycle MODEL's List page grouping."
  (let ((next (pcase (etaf-value (plist-get model :grouping))
                ('time 'area)
                ('area 'project)
                ('project 'status)
                (_ 'time))))
    (etaf-agenda-set-grouping model next)
    (etaf-agenda--notice model
                         (pcase next
                           ('time (etaf-agenda-tr "List: grouped by time"))
                           ('area (etaf-agenda-tr "List: grouped by area"))
                           ('project (etaf-agenda-tr "List: grouped by project"))
                           (_ (etaf-agenda-tr "List: grouped by status"))))))

(defun etaf-agenda-toggle-show-completed (model)
  "Toggle visibility of completed tasks on the List page."
  (let ((next (not (etaf-value (plist-get model :show-completed)))))
    (etaf-set-value (plist-get model :show-completed) next)
    (etaf-agenda--notice model (if next
                                   (etaf-agenda-tr "Showing completed items")
                                 (etaf-agenda-tr "Hid completed items")))))

(defun etaf-agenda-select-area (model area)
  "Filter MODEL by AREA (`all', `inbox' or an area id)."
  (etaf-batch
   (etaf-set-value (plist-get model :area) area)
   (when (eq (etaf-value (plist-get model :view)) 'project)
     (etaf-set-value (plist-get model :view) 'today))
   (etaf-set-value (plist-get model :selected) nil)
   (etaf-agenda--notice model nil)))

(defun etaf-agenda-set-project (model project-id)
  "Switch MODEL to Project view showing PROJECT-ID."
  (etaf-batch
   (etaf-set-value (plist-get model :project) project-id)
   (etaf-set-value (plist-get model :view) 'project)
   (etaf-set-value (plist-get model :editing) nil)
   (etaf-set-value (plist-get model :drafting) nil)
   (etaf-set-value (plist-get model :selected) nil)
   (etaf-agenda--notice model nil)))

(defun etaf-agenda-set-query (model text)
  "Update MODEL's live search query to TEXT synchronously."
  (etaf-agenda--cancel-search-timer model)
  (let ((clean (or text "")))
    (etaf-batch
     (etaf-set-value (plist-get model :search-input) clean)
     (etaf-set-value (plist-get model :query) (string-trim clean))
     (etaf-agenda--notice model nil))))

(defun etaf-agenda-set-search-input (model text)
  "Update MODEL's search input immediately and debounce `:query' in GUI mode."
  (let ((clean (or text "")))
    (etaf-agenda--cancel-search-timer model)
    (if (or noninteractive (string-empty-p (string-trim clean)))
        (etaf-agenda-set-query model clean)
      (etaf-set-value (plist-get model :search-input) clean)
      (let ((cell (plist-get model :search-timer)))
        (setcar cell
                (run-with-timer
                 0.06 nil
                 (lambda (m val)
                   (when-let* ((c (plist-get m :search-timer)))
                     (setcar c nil))
                   (when (equal (etaf-value (plist-get m :search-input)) val)
                     (etaf-set-value (plist-get m :query) (string-trim val))))
                 model clean))))))

(defun etaf-agenda-jump-to-day (model ymd)
  "Jump MODEL to Today page displaying YMD."
  (etaf-agenda-set-day model ymd)
  (etaf-agenda-set-view model 'today))

(defun etaf-agenda-select (model id)
  "Select row ID in MODEL."
  (etaf-set-value (plist-get model :selected) id))

(defun etaf-agenda-move-row (model delta)
  "Move MODEL's selection by DELTA across visible rows on the current page."
  (let* ((plan (etaf-agenda-plan model t))
         (ids (plist-get plan :visible-ids))
         (cur (etaf-value (plist-get model :selected))))
    (cond
     ((null ids)
      (if (eq (plist-get plan :view) 'calendar)
          (progn
            (etaf-agenda-shift-day model (* delta 7))
            nil)
        (etaf-agenda--notice model (etaf-agenda-tr "No selectable items on this page"))
        nil))
     (t
      (let* ((pos (cl-position cur ids :test #'equal))
             (next-idx (cond
                        ((null pos) (if (< delta 0) (1- (length ids)) 0))
                        (t (max 0 (min (1- (length ids)) (+ pos delta))))))
             (next-id (nth next-idx ids)))
        (etaf-batch
         (etaf-agenda--ensure-row-expanded model plan next-id)
         (etaf-agenda-select model next-id)
         (when (etaf-value (plist-get model :inspector))
           (etaf-set-value (plist-get model :inspector) next-id)
           (etaf-agenda--refresh-inspector-logs model)))
        next-id)))))

(defun etaf-agenda-jump-group (model delta)
  "Jump selection to the next (DELTA > 0) or previous (DELTA < 0) section/chunk.
When multiple non-empty groups exist, jumps to the adjacent group's first row;
otherwise steps by 10 rows so long lists stay effortless on keyboard."
  (let* ((plan (etaf-agenda-plan model t))
         (buckets (seq-filter (lambda (b) (cddr b))
                              (etaf-agenda--group-buckets-of-plan plan)))
         (heads (mapcar (lambda (b) (plist-get (car (cddr b)) :id)) buckets))
         (ids (plist-get plan :visible-ids))
         (cur (etaf-value (plist-get model :selected))))
    (if (or (<= (length heads) 1) (null ids))
        (etaf-agenda-move-row model (* (if (< delta 0) -1 1) 10))
      (let* ((cur-pos (or (cl-position cur ids :test #'equal) 0))
             (head-positions
              (delq nil (mapcar (lambda (hid)
                                  (when-let* ((p (cl-position hid ids :test #'equal)))
                                    (cons p hid)))
                                heads)))
             (target-id
              (if (> delta 0)
                  (or (cdr (cl-find-if (lambda (pair) (> (car pair) cur-pos))
                                       head-positions))
                      (nth (min (1- (length ids)) (+ cur-pos 10)) ids))
                (or (cdr (car (last (cl-remove-if-not
                                     (lambda (pair) (< (car pair) cur-pos))
                                     head-positions))))
                    (nth (max 0 (- cur-pos 10)) ids)))))
        (when target-id
          (etaf-batch
           (etaf-agenda--ensure-row-expanded model plan target-id)
           (etaf-agenda-select model target-id)
           (when (etaf-value (plist-get model :inspector))
             (etaf-set-value (plist-get model :inspector) target-id)
             (etaf-agenda--refresh-inspector-logs model)))
          target-id)))))

(defun etaf-agenda-shift-habit-day (model delta)
  "Move MODEL's habit day cursor by DELTA within the real 21-day window."
  (let* ((end-day (etaf-agenda--today))
         (start-day (etaf-agenda--shift end-day (- (1- etaf-agenda-habit-days))))
         (cur (or (etaf-value (plist-get model :selected-habit-day)) end-day))
         (next (etaf-agenda--shift cur delta))
         (clamped (max start-day (min end-day next))))
    (etaf-set-value (plist-get model :selected-habit-day) clamped)
    (etaf-agenda--notice model (etaf-agenda-tr "Habit cursor: %s"
                                               (etaf-agenda--date-label clamped)))
    clamped))

(defun etaf-agenda-set-day (model ymd)
  "Display YMD in MODEL and reload its working window."
  (let ((full-year (etaf-agenda--year-mode-p model)))
    (etaf-batch
     (etaf-agenda--publish model
                           (etaf-agenda--load (plist-get model :store) ymd full-year)
                           ymd)
     (etaf-set-value (plist-get model :selected) nil)
     (etaf-set-value (plist-get model :editing) nil)
     (etaf-set-value (plist-get model :drafting) nil)
     (etaf-set-value (plist-get model :inspector-body-editing) nil)
     (etaf-agenda--notice model nil))))

(defun etaf-agenda-shift-day (model delta)
  "Move MODEL's displayed day by DELTA days."
  (etaf-agenda-set-day model (etaf-agenda--shift (etaf-value (plist-get model :day)) delta)))

(defun etaf-agenda-shift-month (model delta)
  "Move MODEL's displayed day by DELTA months."
  (etaf-agenda-set-day model (etaf-agenda--shift-month (etaf-value (plist-get model :day)) delta)))

(defun etaf-agenda-shift-year (model delta)
  "Move MODEL's displayed day by DELTA years."
  (etaf-agenda-set-day model (etaf-agenda--shift-month (etaf-value (plist-get model :day)) (* 12 delta))))

(defun etaf-agenda-show-today (model)
  "Jump MODEL to today's date (and reset Habits cursor to today)."
  (let ((today (etaf-agenda--today)))
    (etaf-agenda-set-day model today)
    (etaf-set-value (plist-get model :selected-habit-day) today)))

;;; ---------------------------------------------------------------------------
;;; Mutations & Entry Actions (State Machine)
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--touch (entry)
  "Return a copy of ENTRY with `:updated' set to current epoch seconds."
  (plist-put (copy-sequence entry) :updated (time-convert nil 'integer)))

(defun etaf-agenda--write-log (model entry-id day event note)
  "Append one audit log row for ENTRY-ID."
  (etaf-agenda--store-apply
   (plist-get model :store) 'logs
   (list (list 'insert (list :id (etaf-agenda--unique-id "log-")
                             :entry entry-id
                             :day day
                             :at (time-convert nil 'integer)
                             :event event
                             :note note)))))

(defun etaf-agenda--require-selected (model)
  "Return MODEL's selected entry id (or auto-select first visible row), else error."
  (or (etaf-value (plist-get model :selected))
      (let ((first (car (plist-get (etaf-agenda-plan model t) :visible-ids))))
        (when first
          (etaf-set-value (plist-get model :selected) first)
          first))
      (user-error "%s" (etaf-agenda-tr "Select an item first (j/k or click)"))))

(defun etaf-agenda--update-entry-field (model id field value notice)
  "Update FIELD of entry ID in MODEL to VALUE, patch snapshot and show NOTICE."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry does not exist")))
    (etaf-agenda--push-undo model notice (list entry) nil)
    (let ((updated (etaf-agenda--touch (plist-put (copy-sequence entry) field value))))
      (etaf-agenda--store-apply (plist-get model :store) 'entries
                                (list (list 'replace updated)))
      (etaf-agenda--write-log model id (etaf-value (plist-get model :day))
                              (substring (symbol-name field) 1)
                              (format "%s" (or value "")))
      (etaf-agenda--patch-snapshot model :put-entries (list updated))
      (etaf-agenda-select model id)
      (when notice (etaf-agenda--notice model notice))
      updated)))

(defun etaf-agenda-set-title (model id title)
  "Set entry ID's title to trimmed TITLE."
  (let ((trimmed (string-trim (or title ""))))
    (if (string-empty-p trimmed)
        (etaf-agenda--notice model (etaf-agenda-tr "Title cannot be empty"))
      (etaf-agenda--update-entry-field model id :title trimmed
                                       (etaf-agenda-tr "Saved title")))))

(defun etaf-agenda-set-body (model id body)
  "Set entry ID's notes body to BODY."
  (etaf-agenda--update-entry-field
   model id :body (string-trim-right (or body ""))
   (etaf-agenda-tr "Saved notes")))

(defun etaf-agenda-set-kind (model id kind)
  "Set entry ID's kind (`task', `event', `note', `question')."
  (etaf-agenda--update-entry-field
   model id :kind kind
   (etaf-agenda-tr "Changed type to %s" (etaf-agenda-kind-label kind))))

(defun etaf-agenda-set-status (model id status)
  "Set entry ID's status, keeping its scheduled instance in sync."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry does not exist")))
    (if (etaf-agenda--habit-p entry)
        (progn
          (etaf-agenda--notice
           model (etaf-agenda-tr "Habits have no workflow status — press x to check in"))
          nil)
      (let* ((day (or (plist-get entry :scheduled) (etaf-value (plist-get model :day))))
             (inst (etaf-agenda--instance-of snapshot id day))
             (inst-state (cond ((equal status "done") "done")
                               ((equal status "dropped") "skipped")
                               (t "open")))
             (updated (etaf-agenda--touch (plist-put (copy-sequence entry) :status status)))
             (new-inst (list :id (format "%s@%d" id day)
                             :entry id :day day
                             :bucket (etaf-agenda--ymd-bucket day)
                             :state inst-state
                             :at (when (equal status "done")
                                   (time-convert nil 'integer)))))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Change status")
                                (list entry) (and inst (list inst))
                                (unless inst (list (format "%s@%d" id day))))
        (etaf-agenda--store-apply (plist-get model :store) 'entries
                                  (list (list 'replace updated)))
        (etaf-agenda--store-apply (plist-get model :store) 'instances
                                  (list (list 'upsert new-inst)))
        (etaf-agenda--write-log model id day "status" status)
        (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                     :put-instances (list new-inst))
        (etaf-agenda-select model id)
        (etaf-agenda--notice
         model (etaf-agenda-tr "Status set to %s" (etaf-agenda-status-label status)))))))

(defun etaf-agenda-cycle-status (model &optional id)
  "Cycle status of ID (or selected entry) in MODEL."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (entry (gethash id (plist-get (etaf-agenda--read model) :entries))))
    (if (etaf-agenda--habit-p entry)
        (progn
          (etaf-agenda--notice
           model (etaf-agenda-tr "Habits have no workflow status — press x to check in"))
          nil)
      (let* ((cur (or (plist-get entry :status) "open"))
             (pos (or (cl-position cur etaf-agenda-status-cycle :test #'equal) 0))
             (next (nth (mod (1+ pos) (length etaf-agenda-status-cycle))
                        etaf-agenda-status-cycle)))
        (etaf-agenda-set-status model id next)))))

(defun etaf-agenda-set-priority (model id priority)
  "Set entry ID's priority (1, 2, 3 or nil)."
  (etaf-agenda--update-entry-field
   model id :priority priority
   (if priority
       (etaf-agenda-tr "Priority set to P%d" priority)
     (etaf-agenda-tr "Cleared priority"))))

(defun etaf-agenda-cycle-priority (model &optional id)
  "Cycle priority of ID (or selected entry) through 1 -> 2 -> 3 -> nil."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (entry (gethash id (plist-get (etaf-agenda--read model) :entries)))
         (cur (plist-get entry :priority))
         (next (pcase cur (1 2) (2 3) (3 nil) (_ 1))))
    (etaf-agenda-set-priority model id next)))

(defun etaf-agenda-set-scheduled (model id ymd)
  "Reschedule entry ID to YMD (or nil for undated), keeping instances aligned."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry does not exist")))
    (if (etaf-agenda--habit-p entry)
        (progn
          (etaf-agenda--notice
           model (etaf-agenda-tr "Habits are not scheduled — use h/l and x on Habits page"))
          nil)
      (let* ((old-day (plist-get entry :scheduled))
             (old-inst (and old-day (etaf-agenda--instance-of snapshot id old-day)))
             (new-inst (and ymd (etaf-agenda--instance-of snapshot id ymd)))
             (remove-old (and old-inst (not (equal old-day ymd))
                              (equal (plist-get old-inst :state) "open")))
             (del-on-undo (when (and ymd (not (equal old-day ymd)) (null new-inst))
                            (list (format "%s@%d" id ymd)))))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Rescheduled")
                                (list entry)
                                (delq nil (list old-inst new-inst))
                                del-on-undo)
        (let* ((updated (etaf-agenda--touch (plist-put (copy-sequence entry) :scheduled ymd)))
               (inst-ops nil)
               (put-insts nil)
               (del-insts nil))
          (etaf-agenda--store-apply (plist-get model :store) 'entries
                                    (list (list 'replace updated)))
          (when remove-old
            (push (list 'delete (plist-get old-inst :id)) inst-ops)
            (push (plist-get old-inst :id) del-insts))
          (when ymd
            (let ((row (list :id (format "%s@%d" id ymd)
                             :entry id :day ymd
                             :bucket (etaf-agenda--ymd-bucket ymd)
                             :state (if (equal (plist-get entry :status) "done")
                                        "done" "open"))))
              (push (list 'upsert row) inst-ops)
              (push row put-insts)))
          (when inst-ops
            (etaf-agenda--store-apply (plist-get model :store) 'instances (nreverse inst-ops)))
          (etaf-agenda--write-log model id (or ymd (etaf-value (plist-get model :day)))
                                  "rescheduled" (if ymd (number-to-string ymd) "none"))
          (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                       :put-instances put-insts
                                       :del-instances del-insts)
          (etaf-agenda--notice model (if ymd
                                         (etaf-agenda-tr "Schedule set to %s"
                                                         (etaf-agenda--date-label ymd))
                                       (etaf-agenda-tr "Cleared schedule"))))))))

(defun etaf-agenda-set-deadline (model id ymd)
  "Set entry ID's deadline to YMD (or nil)."
  (etaf-agenda--update-entry-field
   model id :deadline ymd
   (if ymd
       (etaf-agenda-tr "Deadline set to %s" (etaf-agenda--date-label ymd))
     (etaf-agenda-tr "Cleared deadline"))))

(defun etaf-agenda-set-time (model id at end-at)
  "Set entry ID's clock time AT and optional END-AT."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry does not exist")))
    (etaf-agenda--push-undo model (etaf-agenda-tr "Edit time") (list entry) nil)
    (let* ((copy (copy-sequence entry))
           (copy (plist-put copy :at at))
           (copy (etaf-agenda--touch (plist-put copy :end_at end-at))))
      (etaf-agenda--store-apply (plist-get model :store) 'entries
                                (list (list 'replace copy)))
      (etaf-agenda--patch-snapshot model :put-entries (list copy))
      (etaf-agenda--notice model (if at
                                     (etaf-agenda-tr "Time set to %s"
                                                     (etaf-agenda--time-range-label at end-at))
                                   (etaf-agenda-tr "Cleared time"))))))

(defun etaf-agenda-set-estimate (model id minutes)
  "Set entry ID's estimate in MINUTES (or nil)."
  (etaf-agenda--update-entry-field
   model id :estimate minutes
   (if minutes
       (etaf-agenda-tr "Estimate set to %s" (etaf-agenda--duration-label minutes))
     (etaf-agenda-tr "Cleared estimate"))))

(defun etaf-agenda-set-area (model id area-id)
  "Assign entry ID to AREA-ID (or nil for inbox)."
  (etaf-agenda--update-entry-field
   model id :area area-id
   (etaf-agenda-tr
    "Area set to %s"
    (or (and area-id (etaf-agenda--container-name (etaf-agenda--read model) area-id))
        (etaf-agenda-tr "Inbox")))))

(defun etaf-agenda-set-project-of-entry (model id project-id &optional stage-id)
  "Assign entry ID to PROJECT-ID and optional STAGE-ID."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries)))
         (proj (etaf-agenda--container-of snapshot project-id)))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry does not exist")))
    (etaf-agenda--push-undo model (etaf-agenda-tr "Change project") (list entry) nil)
    (let* ((copy (copy-sequence entry))
           (copy (plist-put copy :project project-id))
           (copy (plist-put copy :stage stage-id))
           (copy (if (and proj (plist-get proj :parent))
                     (plist-put copy :area (plist-get proj :parent))
                   copy))
           (copy (etaf-agenda--touch copy)))
      (etaf-agenda--store-apply (plist-get model :store) 'entries
                                (list (list 'replace copy)))
      (etaf-agenda--patch-snapshot model :put-entries (list copy))
      (etaf-agenda--notice model (if project-id
                                     (etaf-agenda-tr "Moved to project \"%s\""
                                                     (plist-get proj :name))
                                   (etaf-agenda-tr "Removed from project"))))))

(defun etaf-agenda-set-tags (model id tags-str)
  "Set entry ID's tags string."
  (let ((clean (string-trim (replace-regexp-in-string "[#，, \t]+" " " (or tags-str "")))))
    (etaf-agenda--update-entry-field
     model id :tags (unless (string-empty-p clean) clean)
     (if (string-empty-p clean)
         (etaf-agenda-tr "Cleared tags")
       (etaf-agenda-tr "Tags updated: %s" clean)))))

(defun etaf-agenda-set-recurrence (model id recurrence)
  "Set entry ID's RECURRENCE (`daily', `weekdays', `weekly', `monthly' or nil)."
  (etaf-agenda--update-entry-field
   model id :recurrence recurrence
   (if recurrence
       (etaf-agenda-tr "Repeat set to %s"
                       (or (etaf-agenda-recurrence-label recurrence) recurrence))
     (etaf-agenda-tr "Cleared repeat"))))

(defun etaf-agenda-set-habit-target (model id target)
  "Set habit ID's weekly TARGET (clamped to 1..7) with undo."
  (let* ((clamped (max 1 (min 7 (or target 7))))
         (snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Habit does not exist")))
    (etaf-agenda--update-entry-field
     model id :habit_target clamped
     (etaf-agenda-tr "Weekly goal set to %d days/wk" clamped))))

(defun etaf-agenda-habit-toggle (model entry-id day)
  "Toggle habit ENTRY-ID completion on DAY in MODEL."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash entry-id (plist-get snapshot :entries)))
         (instance (etaf-agenda--instance-of snapshot entry-id day))
         (done (equal (and instance (plist-get instance :state)) "done"))
         (inst-id (format "%s@%d" entry-id day))
         (row (list :id inst-id
                    :entry entry-id :day day
                    :bucket (etaf-agenda--ymd-bucket day)
                    :state (if done "open" "done")
                    :at (unless done (time-convert nil 'integer)))))
    (etaf-agenda--push-undo model (etaf-agenda-tr "Habit check-in") nil
                            (and instance (list instance))
                            (unless instance (list inst-id)))
    (etaf-agenda--store-apply (plist-get model :store) 'instances
                              (list (list 'upsert row)))
    (etaf-agenda--write-log model entry-id day (if done "reopened" "done") nil)
    (etaf-agenda--patch-snapshot model :put-instances (list row))
    (etaf-agenda--notice
     model (etaf-agenda-tr "%s · %s %s"
                           (or (plist-get entry :title) (etaf-agenda-tr "Habit"))
                           (etaf-agenda--short-date-label day)
                           (if done
                               (etaf-agenda-tr "unchecked")
                             (etaf-agenda-tr "checked in"))))))

(defun etaf-agenda-toggle-entry (model &optional id)
  "Toggle completion of ID (or selected row) on any page.
Cleans up stale old-day open instances on overdue completion (no calendar
duplication) and cleans up untouched spawned next-cycle instances when
reopening a recurring task."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (store (plist-get model :store))
         (view (etaf-value (plist-get model :view)))
         (day (etaf-value (plist-get model :day)))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (if (etaf-agenda--habit-p entry)
        (let ((target-day (if (eq view 'habits)
                              (or (etaf-value (plist-get model :selected-habit-day)) day)
                            day)))
          (etaf-agenda-habit-toggle model id target-day))
      (let* ((sched (plist-get entry :scheduled))
             (inst-day (cond
                        ((etaf-agenda--instance-of snapshot id day) day)
                        ((and sched (>= sched day)) sched)
                        (t day)))
             (instance (etaf-agenda--instance-of snapshot id inst-day))
             (done (etaf-agenda--entry-done-p entry instance))
             (next-status (if done "open" "done"))
             (rec (plist-get entry :recurrence))
             ;; Completing recurring task spawns next occurrence
             (next-rec-day (and (not done) rec
                                (etaf-agenda--next-recurrence-day inst-day rec)))
             (next-inst (and next-rec-day
                             (etaf-agenda--instance-of snapshot id next-rec-day)))
             ;; Reopening recurring task rolls back untouched spawned occurrence
             (rollback-rec-day (and done rec
                                    (let ((cand (etaf-agenda--next-recurrence-day inst-day rec)))
                                      (and (equal sched cand) cand))))
             (rollback-inst (and rollback-rec-day
                                 (let ((ri (etaf-agenda--instance-of snapshot id rollback-rec-day)))
                                   (and ri (equal (plist-get ri :state) "open") ri))))
             ;; Completing overdue non-recurring task cleans stale prior-day open instances
             (stale-open-insts
              (when (and (not done) (null rec) sched (< sched inst-day))
                (seq-filter (lambda (r)
                              (and (not (equal (plist-get r :day) inst-day))
                                   (equal (plist-get r :state) "open")))
                            (etaf-agenda--store-instances-for-entry store id))))
             (undo-insts (delq nil (append (list instance next-inst rollback-inst)
                                           stale-open-insts)))
             (del-on-undo (delq nil
                                (list (unless instance (format "%s@%d" id inst-day))
                                      (when (and next-rec-day (null next-inst))
                                        (format "%s@%d" id next-rec-day)))))
             (cur-inst-row (list :id (format "%s@%d" id inst-day)
                                 :entry id :day inst-day
                                 :bucket (etaf-agenda--ymd-bucket inst-day)
                                 :state next-status
                                 :at (unless done (time-convert nil 'integer))))
             (inst-ops (list (list 'upsert cur-inst-row)))
             (put-insts (list cur-inst-row))
             (del-insts nil))
        (etaf-agenda--push-undo model (if done
                                          (etaf-agenda-tr "Undo complete")
                                        (etaf-agenda-tr "Mark complete"))
                                (list entry) undo-insts del-on-undo)
        (dolist (st stale-open-insts)
          (push (list 'delete (plist-get st :id)) inst-ops)
          (push (plist-get st :id) del-insts))
        (when rollback-inst
          (push (list 'delete (plist-get rollback-inst :id)) inst-ops)
          (push (plist-get rollback-inst :id) del-insts))
        (when next-rec-day
          (let ((nrow (list :id (format "%s@%d" id next-rec-day)
                            :entry id :day next-rec-day
                            :bucket (etaf-agenda--ymd-bucket next-rec-day)
                            :state "open")))
            (push (list 'upsert nrow) inst-ops)
            (push nrow put-insts)))
        (let* ((updated (copy-sequence entry))
               (updated (plist-put updated :status
                                   (if next-rec-day "open" next-status)))
               (updated (cond
                         (next-rec-day (plist-put updated :scheduled next-rec-day))
                         (rollback-rec-day (plist-put updated :scheduled inst-day))
                         ((and (not done) (null rec) sched (< sched inst-day))
                          (plist-put updated :scheduled inst-day))
                         (t updated)))
               (updated (etaf-agenda--touch updated)))
          (etaf-agenda--store-apply store 'instances (nreverse inst-ops))
          (etaf-agenda--store-apply store 'entries (list (list 'replace updated)))
          (etaf-agenda--write-log model id inst-day (if done "reopened" "done") nil)
          (etaf-agenda--patch-snapshot model
                                       :put-entries (list updated)
                                       :put-instances put-insts
                                       :del-instances del-insts)
          (etaf-agenda-select model id)
          (etaf-agenda--notice
           model (cond
                  (next-rec-day
                   (etaf-agenda-tr "Completed; next occurrence: %s"
                                   (etaf-agenda--date-label next-rec-day)))
                  (done (etaf-agenda-tr "Reopened item"))
                  (t (etaf-agenda-tr "Completed")))))))))

(defun etaf-agenda-migrate-entry (model &optional id)
  "Context-aware migration of ID (or selected entry):
- Habit -> refuses cleanly with notice
- Migrated item on DAY -> pull BACK to DAY
- Overdue item (`scheduled < DAY') -> pull forward to DAY
- Future item (`scheduled > DAY') -> postpone to `scheduled + 1' cleanly
- Current item on DAY -> mark moved on DAY and move to `DAY + 1'."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (store (plist-get model :store))
         (day (etaf-value (plist-get model :day)))
         (entry (gethash id (plist-get snapshot :entries)))
         (instance (etaf-agenda--instance-of snapshot id day))
         (scheduled (plist-get entry :scheduled)))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (cond
     ;; Case 0: Habit -> refuse cleanly without corrupting habit data
     ((etaf-agenda--habit-p entry)
      (etaf-agenda--notice
       model (etaf-agenda-tr "Habits cannot be migrated — use h/l and x to check in"))
      nil)
     ;; Case 1: Already migrated away on DAY -> pull back to DAY
     ((equal (and instance (plist-get instance :state)) "moved")
      (let* ((other-inst (and scheduled (not (equal scheduled day))
                              (etaf-agenda--instance-of snapshot id scheduled)))
             (updated (etaf-agenda--touch (plist-put (copy-sequence entry) :scheduled day)))
             (day-row (list :id (format "%s@%d" id day)
                            :entry id :day day
                            :bucket (etaf-agenda--ymd-bucket day)
                            :state "open"))
             (ops (list (list 'upsert day-row)))
             (del-insts nil))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Pulled back") (list entry)
                                (delq nil (list instance other-inst)))
        (when (and other-inst (equal (plist-get other-inst :state) "open"))
          (push (list 'delete (plist-get other-inst :id)) ops)
          (push (plist-get other-inst :id) del-insts))
        (etaf-agenda--store-apply store 'entries (list (list 'replace updated)))
        (etaf-agenda--store-apply store 'instances ops)
        (etaf-agenda--write-log model id day "pulled-back" (number-to-string day))
        (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                     :put-instances (list day-row)
                                     :del-instances del-insts)
        (etaf-agenda-select model id)
        (etaf-agenda--notice model (etaf-agenda-tr "Moved back to %s"
                                                   (etaf-agenda--date-label day)))))
     ;; Case 2: Overdue item -> pull forward to DAY
     ((and scheduled (< scheduled day) (not instance))
      (let* ((old-inst (etaf-agenda--instance-of snapshot id scheduled))
             (updated (etaf-agenda--touch (plist-put (copy-sequence entry) :scheduled day)))
             (day-row (list :id (format "%s@%d" id day)
                            :entry id :day day
                            :bucket (etaf-agenda--ymd-bucket day)
                            :state "open"))
             (ops (list (list 'upsert day-row)))
             (del-insts nil))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Move overdue to today") (list entry)
                                (and old-inst (list old-inst))
                                (list (format "%s@%d" id day)))
        (when (and old-inst (equal (plist-get old-inst :state) "open"))
          (push (list 'delete (plist-get old-inst :id)) ops)
          (push (plist-get old-inst :id) del-insts))
        (etaf-agenda--store-apply store 'entries (list (list 'replace updated)))
        (etaf-agenda--store-apply store 'instances ops)
        (etaf-agenda--write-log model id day "migrated" (number-to-string day))
        (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                     :put-instances (list day-row)
                                     :del-instances del-insts)
        (etaf-agenda-select model id)
        (etaf-agenda--notice model (etaf-agenda-tr "Postponed to %s"
                                                   (etaf-agenda--date-label day)))))
     ;; Case 3: Future item (e.g. from List/Project) -> postpone from scheduled to scheduled + 1
     ((and scheduled (> scheduled day) (null instance))
      (let* ((target (etaf-agenda--shift scheduled 1))
             (old-inst (etaf-agenda--instance-of snapshot id scheduled))
             (target-inst (etaf-agenda--instance-of snapshot id target))
             (updated (etaf-agenda--touch (plist-put (copy-sequence entry) :scheduled target)))
             (target-row (list :id (format "%s@%d" id target)
                               :entry id :day target
                               :bucket (etaf-agenda--ymd-bucket target)
                               :state "open"))
             (ops (list (list 'upsert target-row)))
             (del-insts nil))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Postpone to %s"
                                                      (etaf-agenda--short-date-label target))
                                (list entry)
                                (delq nil (list old-inst target-inst))
                                (unless target-inst (list (format "%s@%d" id target))))
        (when (and old-inst (equal (plist-get old-inst :state) "open"))
          (push (list 'delete (plist-get old-inst :id)) ops)
          (push (plist-get old-inst :id) del-insts))
        (etaf-agenda--store-apply store 'entries (list (list 'replace updated)))
        (etaf-agenda--store-apply store 'instances ops)
        (etaf-agenda--write-log model id scheduled "migrated" (number-to-string target))
        (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                     :put-instances (list target-row)
                                     :del-instances del-insts)
        (etaf-agenda-select model id)
        (etaf-agenda--notice model (etaf-agenda-tr "Postponed to %s"
                                                   (etaf-agenda--date-label target)))))
     ;; Case 4: Current-day (or undated) item -> mark moved on DAY and move to DAY + 1
     (t
      (let* ((target (etaf-agenda--shift day 1))
             (target-inst (etaf-agenda--instance-of snapshot id target))
             (del-on-undo (delq nil
                                (list (unless instance (format "%s@%d" id day))
                                      (unless target-inst (format "%s@%d" id target)))))
             (moved-row (list :id (format "%s@%d" id day)
                              :entry id :day day
                              :bucket (etaf-agenda--ymd-bucket day)
                              :state "moved"))
             (target-row (list :id (format "%s@%d" id target)
                               :entry id :day target
                               :bucket (etaf-agenda--ymd-bucket target)
                               :state "open"))
             (updated (etaf-agenda--touch (plist-put (copy-sequence entry) :scheduled target))))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Migrate to tomorrow")
                                (list entry)
                                (delq nil (list instance target-inst))
                                del-on-undo)
        (etaf-agenda--store-apply store 'instances
                                  (list (list 'upsert moved-row)
                                        (list 'upsert target-row)))
        (etaf-agenda--store-apply store 'entries (list (list 'replace updated)))
        (etaf-agenda--write-log model id day "migrated" (number-to-string target))
        (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                     :put-instances (list moved-row target-row))
        (etaf-agenda--notice model (etaf-agenda-tr "Migrated to %s"
                                                   (etaf-agenda--date-label target))))))))

(defun etaf-agenda-migrate-all-overdue (model)
  "Batch migrate all visible overdue tasks to MODEL's displayed day."
  (let* ((snapshot (etaf-agenda--read model))
         (day (etaf-value (plist-get model :day)))
         (area (etaf-value (plist-get model :area)))
         (query (etaf-value (plist-get model :query)))
         (overdue (plist-get (etaf-agenda--collect-day snapshot day area query) :overdue)))
    (if (null overdue)
        (etaf-agenda--notice model (etaf-agenda-tr "No overdue items to move"))
      (let ((old-entries nil) (old-insts nil) (del-inst-ids nil)
            (entry-ops nil) (inst-ops nil)
            (put-entries nil) (put-insts nil) (del-insts nil))
        (dolist (row overdue)
          (when-let* ((id (plist-get row :id))
                      (entry (gethash id (plist-get snapshot :entries))))
            (let* ((old-day (plist-get entry :scheduled))
                   (old-inst (and old-day (etaf-agenda--instance-of snapshot id old-day)))
                   (day-inst (etaf-agenda--instance-of snapshot id day))
                   (day-inst-id (format "%s@%d" id day))
                   (updated (etaf-agenda--touch
                             (plist-put (copy-sequence entry) :scheduled day)))
                   (day-row (list :id day-inst-id
                                  :entry id :day day
                                  :bucket (etaf-agenda--ymd-bucket day)
                                  :state "open")))
              (push entry old-entries)
              (when old-inst (push old-inst old-insts))
              (if day-inst
                  (push day-inst old-insts)
                (push day-inst-id del-inst-ids))
              (push (list 'replace updated) entry-ops)
              (push updated put-entries)
              (when (and old-inst (not (equal old-day day))
                         (equal (plist-get old-inst :state) "open"))
                (push (list 'delete (plist-get old-inst :id)) inst-ops)
                (push (plist-get old-inst :id) del-insts))
              (push (list 'upsert day-row) inst-ops)
              (push day-row put-insts))))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Batch move overdue")
                                old-entries old-insts del-inst-ids)
        (etaf-agenda--store-apply (plist-get model :store) 'entries (nreverse entry-ops))
        (etaf-agenda--store-apply (plist-get model :store) 'instances (nreverse inst-ops))
        (etaf-agenda--patch-snapshot model
                                     :put-entries put-entries
                                     :put-instances put-insts
                                     :del-instances del-insts)
        (etaf-agenda--notice
         model (etaf-agenda-tr "Moved %d overdue items to %s (u to undo)"
                               (length old-entries)
                               (etaf-agenda--date-label day)))))))

(defun etaf-agenda-drop-entry (model &optional id)
  "Drop ID (or selected entry) with undo support."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (day (etaf-value (plist-get model :day)))
         (entry (gethash id (plist-get snapshot :entries)))
         (inst (etaf-agenda--instance-of snapshot id day)))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (etaf-agenda--push-undo model (etaf-agenda-tr "Drop item")
                            (list entry) (and inst (list inst)))
    (let ((updated (etaf-agenda--touch (plist-put (copy-sequence entry) :status "dropped")))
          (new-inst (when inst (plist-put (copy-sequence inst) :state "skipped"))))
      (when new-inst
        (etaf-agenda--store-apply (plist-get model :store) 'instances
                                  (list (list 'upsert new-inst))))
      (etaf-agenda--store-apply (plist-get model :store) 'entries
                                (list (list 'replace updated)))
      (etaf-agenda--write-log model id day "dropped" nil)
      (when (equal (etaf-value (plist-get model :inspector)) id)
        (etaf-set-value (plist-get model :inspector) nil))
      (when (equal (etaf-value (plist-get model :selected)) id)
        (etaf-set-value (plist-get model :selected) nil))
      (etaf-agenda--patch-snapshot model :put-entries (list updated)
                                   :put-instances (and new-inst (list new-inst)))
      (etaf-agenda--notice model (etaf-agenda-tr "Dropped (u to undo)")))))

(defun etaf-agenda-delete-entry (model &optional id)
  "Soft-delete ID (or selected entry) using `:deleted 1' with undo support."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (day (etaf-value (plist-get model :day)))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (etaf-agenda--push-undo model (etaf-agenda-tr "Delete item") (list entry) nil)
    (let ((updated (etaf-agenda--touch (plist-put (copy-sequence entry) :deleted 1))))
      (etaf-agenda--store-apply (plist-get model :store) 'entries
                                (list (list 'replace updated)))
      (etaf-agenda--write-log model id day "deleted" nil)
      (when (equal (etaf-value (plist-get model :inspector)) id)
        (etaf-set-value (plist-get model :inspector) nil))
      (when (equal (etaf-value (plist-get model :selected)) id)
        (etaf-set-value (plist-get model :selected) nil))
      (etaf-agenda--patch-snapshot model :del-entries (list id))
      (etaf-agenda--notice model (etaf-agenda-tr "Deleted (u to undo)")))))

(defun etaf-agenda-restore-entry (model &optional id)
  "Restore a dropped or soft-deleted entry ID back to active open status."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (entry (or (gethash id (plist-get snapshot :entries))
                    (and (plist-get snapshot :deleted-entries)
                         (gethash id (plist-get snapshot :deleted-entries))))))
    (unless entry (user-error "%s" (etaf-agenda-tr "No restorable item found")))
    (let* ((sched (plist-get entry :scheduled))
           (inst (and sched (etaf-agenda--instance-of snapshot id sched)))
           (reopen-inst (and inst (equal (plist-get inst :state) "skipped")
                             (plist-put (copy-sequence inst) :state "open")))
           (copy (copy-sequence entry))
           (copy (plist-put copy :deleted 0))
           (copy (if (equal (plist-get copy :status) "dropped")
                     (plist-put copy :status "open")
                   copy))
           (copy (etaf-agenda--touch copy)))
      (etaf-agenda--push-undo model (etaf-agenda-tr "Restored item") (list entry)
                              (and reopen-inst (list inst)))
      (when reopen-inst
        (etaf-agenda--store-apply (plist-get model :store) 'instances
                                  (list (list 'upsert reopen-inst))))
      (etaf-agenda--store-apply (plist-get model :store) 'entries
                                (list (list 'replace copy)))
      (etaf-agenda--write-log model id (etaf-value (plist-get model :day)) "restored" nil)
      (when (equal (etaf-value (plist-get model :selected)) id)
        (etaf-set-value (plist-get model :selected) nil))
      (when (equal (etaf-value (plist-get model :inspector)) id)
        (etaf-set-value (plist-get model :inspector) nil))
      (etaf-agenda--patch-snapshot model :put-entries (list copy)
                                   :put-instances (and reopen-inst (list reopen-inst)))
      (etaf-agenda--notice model (etaf-agenda-tr "Restored \"%s\""
                                                 (plist-get copy :title))))))

(defun etaf-agenda-purge-entry (model &optional id)
  "Permanently delete entry ID and its instances from SQLite."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (store (plist-get model :store))
         (entry (or (and (plist-get snapshot :deleted-entries)
                         (gethash id (plist-get snapshot :deleted-entries)))
                    (gethash id (plist-get snapshot :entries))))
         (insts (etaf-agenda--store-instances-for-entry store id)))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (when insts
      (etaf-agenda--store-apply store 'instances
                                (mapcar (lambda (r) (list 'delete (plist-get r :id))) insts)))
    (etaf-agenda--store-apply store 'entries (list (list 'delete id)))
    (when (equal (etaf-value (plist-get model :selected)) id)
      (etaf-set-value (plist-get model :selected) nil))
    (when (equal (etaf-value (plist-get model :inspector)) id)
      (etaf-set-value (plist-get model :inspector) nil))
    (etaf-agenda--patch-snapshot model
                                 :purge-entries (list id)
                                 :del-instances (mapcar (lambda (r) (plist-get r :id)) insts))
    (etaf-agenda--notice model (etaf-agenda-tr "Permanently purged \"%s\""
                                               (plist-get entry :title)))))

;;; ---------------------------------------------------------------------------
;;; Capture, In-place Drafting, Editing & Inspector
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-set-draft-prop (model key value)
  "Set structured override KEY to VALUE on MODEL's active capture draft."
  (let ((cur (copy-sequence (etaf-value (plist-get model :draft-props)))))
    (etaf-set-value (plist-get model :draft-props)
                    (plist-put cur key value))))

(defun etaf-agenda-cycle-draft-kind (model)
  "Cycle MODEL's active capture draft kind across task, event, note, question.
On Habits view, cycles weekly habit target (`7' -> `5' -> `3' -> `1')."
  (let* ((eff (etaf-agenda-effective-draft model))
         (habit (plist-get eff :habit)))
    (if habit
        (let ((next-h (pcase habit (7 5) (5 3) (3 1) (_ 7))))
          (etaf-agenda-set-draft-prop model :habit next-h))
      (let* ((cur (or (plist-get eff :kind) "task"))
             (next (pcase cur
                     ("task" "event")
                     ("event" "note")
                     ("note" "question")
                     (_ "task"))))
        (etaf-agenda-set-draft-prop model :kind next)))))

(defun etaf-agenda-cycle-draft-priority (model)
  "Cycle MODEL's active capture draft priority (`1' -> `2' -> `3' -> `:none')."
  (let* ((eff (etaf-agenda-effective-draft model))
         (cur (plist-get eff :priority))
         (next (pcase cur (1 2) (2 3) (3 :none) (_ 1))))
    (etaf-agenda-set-draft-prop model :priority next)))

(defun etaf-agenda-effective-draft (model &optional base-day-override)
  "Return the live merged attribute plist for MODEL's capture bar.
Combines natural-language tokens parsed from `:draft', page context in
`:drafting', and explicit user selections in `:draft-props'."
  (let* ((snapshot (etaf-agenda--read model))
         (ctx (etaf-value (plist-get model :drafting)))
         (dprops (etaf-value (plist-get model :draft-props)))
         (raw (or (etaf-value (plist-get model :draft)) ""))
         (base-day (or base-day-override
                       (plist-get ctx :day)
                       (etaf-untracked (etaf-value (plist-get model :day)))))
         (parsed (unless (string-empty-p (string-trim raw))
                   (etaf-agenda-parse (string-trim raw) base-day)))
         (target (plist-get ctx :target))
         (habit (cond
                 ((plist-member dprops :habit)
                  (let ((v (plist-get dprops :habit))) (unless (eq v :none) v)))
                 ((plist-get parsed :habit))
                 ((eq target 'habits) 7)))
         (kind (cond
                ((plist-member dprops :kind) (plist-get dprops :kind))
                ((plist-get parsed :kind))
                ((eq target 'events) "event")
                ((eq target 'notes) "note")
                (t "task")))
         (date (cond
                (habit nil)
                ((plist-member dprops :date)
                 (let ((v (plist-get dprops :date))) (unless (eq v :none) v)))
                ((plist-get parsed :date))
                (t base-day)))
         (at (cond
              ((plist-member dprops :at)
               (let ((v (plist-get dprops :at))) (unless (eq v :none) v)))
              ((plist-get parsed :at))))
         (end (cond
               ((plist-member dprops :at)
                (let ((v (plist-get dprops :end))) (unless (eq v :none) v)))
               ((plist-get parsed :end))))
         (prio (cond
                ((plist-member dprops :priority)
                 (let ((v (plist-get dprops :priority))) (unless (eq v :none) v)))
                ((plist-get parsed :priority))))
         (area-val
          (cond
           ((plist-member dprops :area) (plist-get dprops :area))
           ((plist-get parsed :container))
           ((plist-get ctx :area))
           ((let ((cur (etaf-untracked (etaf-value (plist-get model :area)))))
              (and (stringp cur) cur)))))
         (area-name (cond
                     ((or (null area-val) (eq area-val 'inbox) (eq area-val :none)) nil)
                     ((etaf-agenda--container-of snapshot area-val)
                      (etaf-agenda--container-name snapshot area-val))
                     ((stringp area-val) area-val)))
         (proj-val
          (cond
           ((plist-member dprops :project) (plist-get dprops :project))
           ((plist-get parsed :project))
           ((plist-get ctx :project))))
         (proj-name (cond
                     ((or (null proj-val) (eq proj-val :none)) nil)
                     ((etaf-agenda--container-of snapshot proj-val)
                      (etaf-agenda--container-name snapshot proj-val))
                     ((stringp proj-val) proj-val)))
         (stage-val (if (plist-member dprops :stage)
                        (let ((v (plist-get dprops :stage))) (unless (eq v :none) v))
                      (plist-get ctx :stage)))
         (stage-name (and stage-val (etaf-agenda--container-name snapshot stage-val)))
         (tags (let ((merged (append (plist-get parsed :tags)
                                     (let (( extra (plist-get dprops :tags)))
                                       (unless (eq extra :none) extra)))))
                 (if (eq (plist-get dprops :tags) :none)
                     nil
                   (cl-remove-duplicates merged :test #'equal :from-end t))))
         (rec (cond
               ((plist-member dprops :recurrence)
                (let ((v (plist-get dprops :recurrence))) (unless (eq v :none) v)))
               ((plist-get parsed :recurrence))))
         (dl (cond
              ((plist-member dprops :deadline)
               (let ((v (plist-get dprops :deadline))) (unless (eq v :none) v)))
              ((plist-get parsed :deadline))))
         (est (cond
               ((plist-member dprops :estimate)
                (let ((v (plist-get dprops :estimate))) (unless (eq v :none) v)))
               ((plist-get parsed :estimate)))))
    (list :title (or (plist-get parsed :title) (string-trim raw))
          :habit habit
          :kind kind
          :date date
          :at at
          :end end
          :priority prio
          :area area-val
          :area-name area-name
          :project proj-val
          :project-name proj-name
          :stage stage-val
          :stage-name stage-name
          :tags tags
          :recurrence rec
          :deadline dl
          :estimate est)))

(defun etaf-agenda--capture (model text &optional default-kind context)
  "Create a new entry from TEXT and optional `:draft-props' in MODEL.
CONTEXT is an optional plist with `:target', `:area', `:project', `:stage',
`:day', `:draft-props'.  Pushes an undo record so `u' removes captures cleanly."
  (let* ((snapshot (etaf-agenda--read model))
         (default-day (or (plist-get context :day) (etaf-value (plist-get model :day))))
         (dprops (plist-get context :draft-props))
         (fields (etaf-agenda-parse text default-day))
         (habit (cond
                 ((plist-member dprops :habit)
                  (let ((v (plist-get dprops :habit))) (unless (eq v :none) v)))
                 ((plist-get fields :habit))
                 ((eq (plist-get context :target) 'habits) 7)))
         (day (cond
               (habit default-day)
               ((plist-member dprops :date)
                (let ((v (plist-get dprops :date))) (unless (eq v :none) v)))
               ((plist-get fields :date))
               (t default-day)))
         (id (etaf-agenda--unique-id "ent-"))
         (now (time-convert nil 'integer))
         (area-id
          (cond
           ((plist-member dprops :area)
            (let ((v (plist-get dprops :area)))
              (cond ((or (null v) (eq v 'inbox) (eq v :none)) nil)
                    ((etaf-agenda--container-of snapshot v) v)
                    ((stringp v) (etaf-agenda-ensure-container model "area" v)))))
           ((plist-get fields :container)
            (etaf-agenda-ensure-container model "area" (plist-get fields :container)))
           ((plist-get context :area))
           ((let ((cur (etaf-value (plist-get model :area))))
              (and (stringp cur) cur)))))
         (proj-id
          (cond
           ((plist-member dprops :project)
            (let ((v (plist-get dprops :project)))
              (cond ((or (null v) (eq v :none)) nil)
                    ((etaf-agenda--container-of snapshot v) v)
                    ((stringp v) (etaf-agenda-ensure-container model "project" v area-id)))))
           ((plist-get fields :project)
            (etaf-agenda-ensure-container model "project" (plist-get fields :project) area-id))
           ((plist-get context :project))))
         (stage-id (if (plist-member dprops :stage)
                       (let ((v (plist-get dprops :stage))) (unless (eq v :none) v))
                     (plist-get context :stage)))
         (kind (or (and (plist-member dprops :kind) (plist-get dprops :kind))
                   (plist-get fields :kind) default-kind "task"))
         (prio (if (plist-member dprops :priority)
                   (let ((v (plist-get dprops :priority))) (unless (eq v :none) v))
                 (plist-get fields :priority)))
         (at (if (plist-member dprops :at)
                 (let ((v (plist-get dprops :at))) (unless (eq v :none) v))
               (plist-get fields :at)))
         (end-at (if (plist-member dprops :at)
                     (let ((v (plist-get dprops :end))) (unless (eq v :none) v))
                   (plist-get fields :end)))
         (deadline (if (plist-member dprops :deadline)
                       (let ((v (plist-get dprops :deadline))) (unless (eq v :none) v))
                     (plist-get fields :deadline)))
         (estimate (if (plist-member dprops :estimate)
                       (let ((v (plist-get dprops :estimate))) (unless (eq v :none) v))
                     (plist-get fields :estimate)))
         (recurrence (if (plist-member dprops :recurrence)
                         (let ((v (plist-get dprops :recurrence))) (unless (eq v :none) v))
                       (plist-get fields :recurrence)))
         (tag-list (if (eq (plist-get dprops :tags) :none)
                       (plist-get fields :tags)
                     (cl-remove-duplicates
                      (append (plist-get fields :tags) (plist-get dprops :tags))
                      :test #'equal :from-end t)))
         (clean-title (let ((pt (string-trim (or (plist-get fields :title) ""))))
                        (if (string-empty-p pt) (string-trim text) pt)))
         (entry (list :id id
                      :kind kind
                      :status "open"
                      :title clean-title
                      :body ""
                      :priority prio
                      :scheduled (and (not habit) day)
                      :at at
                      :end_at end-at
                      :deadline deadline
                      :estimate estimate
                      :recurrence recurrence
                      :area area-id
                      :project proj-id
                      :stage stage-id
                      :deleted 0
                      :habit_target habit
                      :tags (and tag-list (string-join tag-list " "))
                      :created now
                      :updated now))
         (inst-row (when (and (not habit) day)
                     (list :id (format "%s@%d" id day)
                           :entry id :day day
                           :bucket (etaf-agenda--ymd-bucket day)
                           :state "open"))))
    (etaf-agenda--push-undo model (etaf-agenda-tr "Create \"%s\"" clean-title)
                            nil nil
                            (when inst-row (list (plist-get inst-row :id)))
                            (list id))
    (etaf-agenda--store-apply (plist-get model :store) 'entries
                              (list (list 'insert entry)))
    (when inst-row
      (etaf-agenda--store-apply (plist-get model :store) 'instances
                                (list (list 'upsert inst-row))))
    (etaf-agenda--write-log model id (or day default-day) "created" nil)
    (etaf-agenda--patch-snapshot model
                                 :put-entries (list entry)
                                 :put-instances (and inst-row (list inst-row)))
    (when (or habit (and day (= day default-day))
              (memq (etaf-value (plist-get model :view)) '(list project habits)))
      (etaf-agenda-select model id))
    (etaf-agenda--notice
     model (if habit
               (etaf-agenda-tr "Added habit — press x to check in")
             (etaf-agenda-tr "Captured \"%s\"" clean-title)))
    clean-title))

(defun etaf-agenda--capture-standalone (text &optional file)
  "Capture natural-language TEXT directly into SQLite FILE when no buffer is open."
  (let* ((model (etaf-agenda--make-model file)))
    (unwind-protect
        (etaf-agenda--capture model text "task")
      (etaf-agenda--release model))))

(defun etaf-agenda-begin-draft (model &optional target stage-id)
  "Open an in-place capture row appropriate for MODEL's current page."
  (let* ((view (etaf-value (plist-get model :view)))
         (ctx (pcase view
                ('habits (list :target 'habits))
                ('project (list :target 'project
                                :project (or (etaf-value (plist-get model :project))
                                             (plist-get (car (plist-get (etaf-agenda-sidebar-rows
                                                                         (etaf-agenda--read model))
                                                                        :projects))
                                                        :id))
                                :stage stage-id))
                ('calendar (list :target 'calendar :day (etaf-value (plist-get model :day))))
                ('list (list :target 'list))
                ('review (list :target 'review))
                (_ (list :target (or target 'tasks))))))
    (etaf-batch
     (etaf-set-value (plist-get model :editing) nil)
     (etaf-set-value (plist-get model :draft-props) nil)
     (etaf-set-value (plist-get model :draft-chip) nil)
     (etaf-set-value (plist-get model :draft-match-idx) 0)
     (etaf-set-value (plist-get model :draft) "")
     (etaf-set-value (plist-get model :drafting) ctx)
     (etaf-agenda--notice model nil))))

(defun etaf-agenda-submit-draft (model &optional text-override)
  "Submit MODEL's in-place capture draft and close the capture row."
  (let* ((text (or text-override (etaf-value (plist-get model :draft)) ""))
         (ctx (etaf-value (plist-get model :drafting)))
         (dprops (etaf-value (plist-get model :draft-props)))
         (target (plist-get ctx :target))
         (kind (pcase target ('events "event") ('notes "note") (_ "task")))
         (full-ctx (plist-put (copy-sequence ctx) :draft-props dprops)))
    (etaf-batch
     (etaf-set-value (plist-get model :drafting) nil)
     (etaf-set-value (plist-get model :draft-props) nil)
     (etaf-set-value (plist-get model :draft-chip) nil)
     (etaf-set-value (plist-get model :draft-match-idx) 0)
     (etaf-set-value (plist-get model :draft) ""))
    (unless (string-empty-p (string-trim text))
      (etaf-agenda--capture model text kind full-ctx))))

(defun etaf-agenda-submit-draft-and-continue (model &optional text-override)
  "Submit MODEL's draft, clear title, and stay open for the next item.
Preserves contextual attributes (`:area', `:project', `:stage', `:date',
`:kind', `:habit') so batch creation requires zero repeat setup."
  (let* ((text (or text-override (etaf-value (plist-get model :draft)) ""))
         (trimmed (string-trim text)))
    (if (string-empty-p trimmed)
        (progn
          (etaf-agenda--notice model (etaf-agenda-tr "Type a title first"))
          nil)
      (let* ((ctx (etaf-value (plist-get model :drafting)))
             (dprops (etaf-value (plist-get model :draft-props)))
             (target (plist-get ctx :target))
             (kind (pcase target ('events "event") ('notes "note") (_ "task")))
             (full-ctx (plist-put (copy-sequence ctx) :draft-props dprops))
             (kept nil))
        (dolist (k '(:kind :habit :date :area :project :stage))
          (when (plist-member dprops k)
            (setq kept (plist-put kept k (plist-get dprops k)))))
        (let ((created (etaf-agenda--capture model text kind full-ctx)))
          (etaf-batch
           (etaf-set-value (plist-get model :draft-props) kept)
           (etaf-set-value (plist-get model :draft-chip) nil)
           (etaf-set-value (plist-get model :draft-match-idx) 0)
           (etaf-set-value (plist-get model :draft) ""))
          created)))))

(defun etaf-agenda-cancel-draft (model)
  "Close MODEL's in-place capture row cleanly."
  (etaf-batch
   (etaf-set-value (plist-get model :drafting) nil)
   (etaf-set-value (plist-get model :draft-props) nil)
   (etaf-set-value (plist-get model :draft-chip) nil)
   (etaf-set-value (plist-get model :draft-match-idx) 0)
   (etaf-set-value (plist-get model :draft) "")))

;;; ---------------------------------------------------------------------------
;;; Pure-keyboard inline option strip & `@'/`+'/`#' candidate helpers
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-draft-visible-chips (eff)
  "Return ordered list of visible 2D attribute rows for draft EFF."
  (let ((habit (plist-get eff :habit))
        (kind (plist-get eff :kind)))
    (cond
     (habit '(kind freq area tags))
     ((equal kind "event") '(kind date time priority area project tags more))
     ((member kind '("note" "question")) '(kind date area project tags))
     (t '(kind date priority area project tags more)))))

(defun etaf-agenda--rank-matches (query items label-fn)
  "Filter and rank ITEMS whose LABEL-FN matches QUERY (prefix matches first)."
  (let ((q (downcase (string-trim (or query ""))))
        (pref nil)
        (sub nil))
    (dolist (it items)
      (let* ((lbl (or (funcall label-fn it) ""))
             (dl (downcase lbl)))
        (cond
         ((string-empty-p q) (push it pref))
         ((string-prefix-p q dl) (push it pref))
         ((string-match-p (regexp-quote q) dl) (push it sub)))))
    (append (nreverse pref) (nreverse sub))))

(defun etaf-agenda-draft-inline-trigger (model)
  "Return active trailing `@', `+' or `#' candidate state for MODEL's `:draft'.
Works after start-of-line, spaces, punctuation, or non-ASCII CJK characters
so typing `测试@' triggers immediately without needing a space."
  (let ((active-row (etaf-value (plist-get model :draft-chip))))
    (when (or (null active-row) (eq active-row 'trigger))
      (let ((raw (or (etaf-value (plist-get model :draft)) "")))
        (when (and (string-match
                    "\\(?:\\`\\|[^[:ascii:]]\\|[ \t,;，；。！？、（）()]\\)\\([@+#]\\)\\([^@+#\n]*\\)\\'"
                    raw)
                   (let ((q (match-string 2 raw)))
                     (or (string-empty-p q) (not (string-match-p "\\`[ \t]" q)))))
          (let* ((sigil (match-string 1 raw))
                 (query (string-trim-right (match-string 2 raw)))
                 (tok-beg (match-beginning 1))
                 (snapshot (etaf-agenda--read model))
                 (eff (etaf-agenda-effective-draft model))
                 (cands
                  (pcase sigil
                    ("@"
                     (let* ((areas (etaf-agenda--active-containers snapshot "area"))
                            (hits (etaf-agenda--rank-matches
                                   query areas (lambda (c) (plist-get c :name))))
                            (exact (and (not (string-empty-p query))
                                        (seq-find (lambda (c)
                                                    (string-equal-ignore-case
                                                     (or (plist-get c :name) "") query))
                                                  areas)))
                            (base (mapcar (lambda (c)
                                            (list :kind 'area
                                                  :id (plist-get c :id)
                                                  :name (plist-get c :name)
                                                  :label (plist-get c :name)))
                                          hits)))
                       (cond
                        ((and (not (string-empty-p query))
                              (not exact)
                              (not (string-match-p "[ \t]" query)))
                         (append base
                                 (list (list :kind 'new-area
                                             :name query
                                             :label (etaf-agenda-tr "+ Create @%s" query)))))
                        ((string-empty-p query)
                         (append base
                                 (list (list :kind 'prompt-action
                                             :action :new-area
                                             :dim t
                                             :label (etaf-agenda-tr "+ New")))))
                        (t base))))
                    ("+"
                     (let* ((projs (etaf-agenda--active-containers snapshot "project"))
                            (hits (etaf-agenda--rank-matches
                                   query projs (lambda (c) (plist-get c :name))))
                            (exact (and (not (string-empty-p query))
                                        (seq-find (lambda (c)
                                                    (string-equal-ignore-case
                                                     (or (plist-get c :name) "") query))
                                                  projs)))
                            (base (mapcar (lambda (c)
                                            (list :kind 'project
                                                  :id (plist-get c :id)
                                                  :name (plist-get c :name)
                                                  :label (plist-get c :name)))
                                          hits)))
                       (cond
                        ((and (not (string-empty-p query))
                              (not exact)
                              (not (string-match-p "[ \t]" query)))
                         (append base
                                 (list (list :kind 'new-project
                                             :name query
                                             :label (etaf-agenda-tr "+ Create +%s" query)))))
                        ((string-empty-p query)
                         (append base
                                 (list (list :kind 'prompt-action
                                             :action :new-project
                                             :dim t
                                             :label (etaf-agenda-tr "+ New")))))
                        (t base))))
                    ("#"
                     (let* ((cur-tags (plist-get eff :tags))
                            (known (seq-remove (lambda (tg) (member tg cur-tags))
                                               (etaf-agenda--known-tags snapshot)))
                            (hits (etaf-agenda--rank-matches query known #'identity))
                            (exact (and (not (string-empty-p query))
                                        (seq-find (lambda (tg)
                                                    (string-equal-ignore-case tg query))
                                                  (append known cur-tags))))
                            (base (mapcar (lambda (tg)
                                            (list :kind 'tag
                                                  :name tg
                                                  :label (concat "#" tg)))
                                          hits)))
                       (cond
                        ((and (not (string-empty-p query))
                              (not exact)
                              (not (string-match-p "[ \t]" query)))
                         (append base
                                 (list (list :kind 'tag
                                             :name query
                                             :label (concat "#" query)))))
                        ((string-empty-p query)
                         (append base
                                 (list (list :kind 'prompt-action
                                             :action :new-tag
                                             :dim t
                                             :label (etaf-agenda-tr "+ tag")))))
                        (t base)))))))
            (when cands
              (let* ((shown (seq-take cands 7))
                     (raw-idx (or (etaf-value (plist-get model :draft-match-idx)) 0))
                     (idx (mod (max 0 raw-idx) (length shown))))
                (list :sigil sigil
                      :field-label (pcase sigil
                                     ("@" (etaf-agenda-tr "Area"))
                                     ("+" (etaf-agenda-tr "Project"))
                                     (_ (etaf-agenda-tr "Tags")))
                      :prefix query
                      :token-start tok-beg
                      :candidates shown
                      :index idx)))))))))

(defun etaf-agenda-draft-accept-trigger (model &optional idx-override)
  "Accept candidate IDX-OVERRIDE from MODEL's active `@'/`+'/`#' trigger.
Strips the trigger token from `:draft' and writes `:draft-props'.
Returns `:new-area', `:new-project', `:new-tag', or `t' when applied."
  (when-let* ((trig (etaf-agenda-draft-inline-trigger model))
              (cands (plist-get trig :candidates)))
    (let* ((idx (mod (or idx-override (plist-get trig :index) 0) (length cands)))
           (cand (nth idx cands))
           (raw (or (etaf-value (plist-get model :draft)) ""))
           (beg (plist-get trig :token-start))
           (head (string-trim-right (substring raw 0 beg)))
           (sep (if (or (string-empty-p head)
                        (string-match-p "[^[:ascii:]]\\'" head))
                    (if (string-empty-p head) "" " ")
                  " "))
           (next-draft (concat head sep))
           (eff (etaf-agenda-effective-draft model))
           (act (plist-get cand :action)))
      (etaf-batch
       (pcase (plist-get cand :kind)
         ('area (etaf-agenda-set-draft-prop model :area (plist-get cand :id)))
         ('new-area (etaf-agenda-set-draft-prop
                     model :area
                     (etaf-agenda-ensure-container model "area" (plist-get cand :name))))
         ('project
          (etaf-agenda-set-draft-prop model :project (plist-get cand :id))
          (etaf-agenda-set-draft-prop model :stage :none))
         ('new-project
          (etaf-agenda-set-draft-prop
           model :project
           (etaf-agenda-ensure-container model "project" (plist-get cand :name)))
          (etaf-agenda-set-draft-prop model :stage :none))
         ('tag
          (let* ((cur (plist-get eff :tags))
                 (nm (plist-get cand :name))
                 (merged (cl-remove-duplicates (append cur (list nm))
                                               :test #'equal :from-end t)))
            (etaf-agenda-set-draft-prop model :tags merged)))
         ('prompt-action nil))
       (etaf-set-value (plist-get model :draft) next-draft)
       (etaf-set-value (plist-get model :draft-chip) nil)
       (etaf-set-value (plist-get model :draft-match-idx) 0))
      (or act t))))

(defun etaf-agenda-draft-chip-spec (model chip &optional base-day)
  "Return the borderless 2D attribute row specification for CHIP."
  (let* ((snapshot (etaf-agenda--read model))
         (eff (etaf-agenda-effective-draft model base-day))
         (today (etaf-agenda--today))
         (habit (plist-get eff :habit))
         (kind (or (plist-get eff :kind) "task"))
         (date (plist-get eff :date))
         (prio (plist-get eff :priority))
         (area-name (plist-get eff :area-name))
         (proj-val (plist-get eff :project))
         (proj-name (plist-get eff :project-name))
         (stage-name (plist-get eff :stage-name))
         (tags (plist-get eff :tags))
         (at (plist-get eff :at))
         (end (plist-get eff :end))
         (est (plist-get eff :estimate))
         (rec (plist-get eff :recurrence))
         (dl (plist-get eff :deadline)))
    (pcase chip
      ('kind
       (list :chip 'kind
             :label (etaf-agenda-tr "Type")
             :options
             (list (list :key "task" :label (etaf-agenda-tr "Task")
                         :selected (and (not habit) (equal kind "task")))
                   (list :key "event" :label (etaf-agenda-tr "Event")
                         :fg :info :bg :info-soft
                         :selected (and (not habit) (equal kind "event")))
                   (list :key 'habit :label (etaf-agenda-tr "Habit")
                         :fg :ok :bg :ok-soft
                         :selected (not (null habit)))
                   (list :key "note" :label (etaf-agenda-tr "Note")
                         :selected (and (not habit) (equal kind "note")))
                   (list :key "question" :label (etaf-agenda-tr "Question")
                         :fg :warning :bg :warning-soft
                         :selected (and (not habit) (equal kind "question"))))))
      ('freq
       (let ((h (or habit 7)))
         (list :chip 'freq
               :label (etaf-agenda-tr "Frequency")
               :options
               (list (list :key 7 :label (etaf-agenda-tr "Daily")
                           :fg :ok :bg :ok-soft :selected (eql h 7))
                     (list :key 5 :label (etaf-agenda-tr "Weekdays")
                           :fg :ok :bg :ok-soft :selected (eql h 5))
                     (list :key 3 :label (etaf-agenda-tr "3x/wk")
                           :fg :ok :bg :ok-soft :selected (eql h 3))
                     (list :key 4 :label "4x/wk"
                           :fg :ok :bg :ok-soft :selected (eql h 4))
                     (list :key 1 :label (etaf-agenda-tr "Weekly")
                           :fg :ok :bg :ok-soft :selected (eql h 1))))))
      ('date
       (let* ((tom (etaf-agenda--shift today 1))
              (fri (etaf-agenda--next-weekday today 5 nil))
              (nmon (etaf-agenda--next-weekday today 1 t))
              (presets (list today tom fri nmon))
              (custom-p (and date (not (memq date presets)))))
         (list :chip 'date
               :label (etaf-agenda-tr "Date")
               :options
               (append
                (list (list :key today :label (etaf-agenda-tr "Today")
                            :selected (eql date today))
                      (list :key tom :label (etaf-agenda-tr "Tomorrow")
                            :selected (eql date tom)))
                (unless (eql fri tom)
                  (list (list :key fri
                              :label (format "%s %s" (etaf-agenda-tr "Friday")
                                             (etaf-agenda--short-date-label fri))
                              :selected (eql date fri))))
                (list (list :key nmon :label (etaf-agenda-tr "Next Monday")
                            :selected (eql date nmon))
                      (list :key :none :label (etaf-agenda-tr "No date")
                            :selected (null date) :quiet-default t))
                (when custom-p
                  (list (list :key date
                              :label (etaf-agenda--short-date-label date)
                              :selected t)))
                (list (list :key :custom :label (etaf-agenda-tr "Custom…")
                            :action :custom-date :dim t))))))
      ('time
       (let* ((presets '(930 1400 1600 2000))
              (custom-p (and at (or end (not (memq at presets))))))
         (list :chip 'time
               :label (etaf-agenda-tr "Time")
               :options
               (append
                (list (list :key :none :label (etaf-agenda-tr "None")
                            :selected (null at) :quiet-default t)
                      (list :key 930 :label "09:30" :fg :info :bg :info-soft
                            :selected (and (eql at 930) (null end)))
                      (list :key 1400 :label "14:00" :fg :info :bg :info-soft
                            :selected (and (eql at 1400) (null end)))
                      (list :key 1600 :label "16:00" :fg :info :bg :info-soft
                            :selected (and (eql at 1600) (null end)))
                      (list :key 2000 :label "20:00" :fg :info :bg :info-soft
                            :selected (and (eql at 2000) (null end))))
                (when custom-p
                  (list (list :key :keep-time
                              :label (etaf-agenda--time-range-label at end)
                              :fg :info :bg :info-soft :selected t)))
                (list (list :key :custom :label (etaf-agenda-tr "Custom…")
                            :action :custom-time :dim t))))))
      ('priority
       (list :chip 'priority
             :label (etaf-agenda-tr "Priority")
             :options
             (list (list :key :none :label (etaf-agenda-tr "None")
                         :selected (null prio) :quiet-default t)
                   (list :key 1 :label "P1" :fg :danger :bg :danger-soft
                         :selected (eql prio 1))
                   (list :key 2 :label "P2" :fg :warning :bg :warning-soft
                         :selected (eql prio 2))
                   (list :key 3 :label "P3"
                         :selected (eql prio 3)))))
      ('area
       (let ((areas (seq-take (etaf-agenda--active-containers snapshot "area") 7)))
         (list :chip 'area
               :label (etaf-agenda-tr "Area")
               :options
               (append
                (list (list :key 'inbox :label (etaf-agenda-tr "Inbox")
                            :selected (null area-name) :quiet-default t))
                (mapcar (lambda (a)
                          (let ((nm (plist-get a :name)))
                            (list :key (plist-get a :id)
                                  :label (etaf-agenda-clip-text nm 14)
                                  :fg :ok :bg :ok-soft
                                  :selected (equal nm area-name))))
                        areas)
                (list (list :key :new :label (etaf-agenda-tr "+ New")
                            :action :new-area :dim t))))))
      ('project
       (let* ((projs (seq-take (etaf-agenda--active-containers snapshot "project") 5))
              (pid (and proj-val (not (eq proj-val :none))
                        (if (etaf-agenda--container-of snapshot proj-val)
                            proj-val
                          (plist-get (etaf-agenda--find-container-by-name
                                      snapshot "project" (format "%s" proj-val))
                                     :id))))
              (stages (and pid (etaf-agenda--active-containers snapshot "stage" pid))))
         (list :chip 'project
               :label (etaf-agenda-tr "Project")
               :options
               (append
                (list (list :key :none :label (etaf-agenda-tr "None")
                            :selected (null proj-name) :quiet-default t))
                (mapcar (lambda (p)
                          (let ((nm (plist-get p :name)))
                            (list :key (plist-get p :id)
                                  :label (etaf-agenda-clip-text nm 16)
                                  :selected (equal nm proj-name))))
                        projs)
                (when stages
                  (list (list :key :cycle-stage
                              :label (format "%s: %s"
                                             (etaf-agenda-tr "Stage")
                                             (or stage-name (etaf-agenda-tr "Unstaged")))
                              :fg :info :bg :info-soft
                              :selected (not (null stage-name)))))
                (list (list :key :new :label (etaf-agenda-tr "+ New")
                            :action :new-project :dim t))))))
      ('tags
       (let ((all-tags (seq-take (cl-remove-duplicates
                                  (append tags (etaf-agenda--known-tags snapshot))
                                  :test #'equal :from-end t)
                                 8)))
         (list :chip 'tags
               :label (etaf-agenda-tr "Tags")
               :multi t
               :options
               (append
                (mapcar (lambda (tg)
                          (let ((on (and (member tg tags) t)))
                            (list :key tg
                                  :label (concat "#" tg)
                                  :selected on)))
                        all-tags)
                (list (list :key :new :label (etaf-agenda-tr "+ tag")
                            :action :new-tag :dim t))))))
      ('more
       (list :chip 'more
             :label (etaf-agenda-tr "Row:More")
             :multi t
             :options
             (list (list :key :slot-est
                         :label (if est
                                    (etaf-agenda-tr "Est: %s"
                                                    (etaf-agenda--short-duration-label est))
                                  (etaf-agenda-tr "+ Est"))
                         :fg :info :bg :info-soft
                         :selected (not (null est)))
                   (list :key :slot-rec
                         :label (if rec
                                    (etaf-agenda-tr "Repeat: %s"
                                                    (etaf-agenda-recurrence-label rec))
                                  (etaf-agenda-tr "No repeat"))
                         :fg :info :bg :info-soft
                         :selected (not (null rec)))
                   (list :key :slot-time
                         :label (if at
                                    (etaf-agenda-tr "Time: %s"
                                                    (etaf-agenda--time-range-label at end))
                                  (etaf-agenda-tr "+ Time"))
                         :fg :info :bg :info-soft
                         :selected (not (null at)))
                   (list :key :slot-due
                         :label (if dl
                                    (etaf-agenda-tr "Due: %s"
                                                    (etaf-agenda--short-date-label dl))
                                  (etaf-agenda-tr "+ Due"))
                         :fg :warning :bg :warning-soft
                         :selected (not (null dl)))))))))

(defun etaf-agenda-draft-selected-col (model row &optional base-day)
  "Return the 0-based active option column index on 2D ROW."
  (let* ((spec (etaf-agenda-draft-chip-spec model row base-day))
         (opts (plist-get spec :options)))
    (or (cl-position-if (lambda (o) (plist-get o :selected)) opts) 0)))

(defun etaf-agenda--draft-cycle-more-slot (model slot &optional base-day)
  "Cycle preset values in place for `'more' sub-slot SLOT (0..3)."
  (let* ((eff (etaf-agenda-effective-draft model base-day))
         (today (etaf-agenda--today)))
    (etaf-set-value (plist-get model :draft-match-idx) slot)
    (pcase slot
      (0
       (let* ((cur (plist-get eff :estimate))
              (next (pcase cur
                      ('nil 15)
                      (15 30)
                      (30 45)
                      (45 60)
                      (60 120)
                      (_ :none))))
         (etaf-agenda-set-draft-prop model :estimate next)))
      (1
       (let* ((cur (plist-get eff :recurrence))
              (next (pcase cur
                      ('nil "daily")
                      ("daily" "weekdays")
                      ("weekdays" "weekly")
                      ("weekly" "monthly")
                      (_ :none))))
         (etaf-agenda-set-draft-prop model :recurrence next)))
      (2
       (let* ((cur (plist-get eff :at))
              (next (pcase cur
                      ('nil 930)
                      (930 1400)
                      (1400 1600)
                      (1600 2000)
                      (_ :none))))
         (etaf-batch
          (etaf-agenda-set-draft-prop model :at next)
          (etaf-agenda-set-draft-prop model :end :none))))
      (3
       (let* ((tom (etaf-agenda--shift today 1))
              (fri (etaf-agenda--next-weekday today 5 nil))
              (nmon (etaf-agenda--next-weekday today 1 t))
              (cur (plist-get eff :deadline))
              (next (cond
                     ((null cur) tom)
                     ((eql cur tom) (if (eql fri tom) nmon fri))
                     ((eql cur fri) nmon)
                     ((eql cur nmon) today)
                     (t :none))))
         (etaf-agenda-set-draft-prop model :deadline next))))))

(defun etaf-agenda-draft-cycle-stage (model)
  "Cycle `:stage' across active stages of MODEL's selected draft project."
  (let* ((snapshot (etaf-agenda--read model))
         (eff (etaf-agenda-effective-draft model))
         (proj-val (plist-get eff :project))
         (pid (and proj-val (not (eq proj-val :none))
                   (if (etaf-agenda--container-of snapshot proj-val)
                       proj-val
                     (plist-get (etaf-agenda--find-container-by-name
                                 snapshot "project" (format "%s" proj-val))
                                :id))))
         (stages (and pid (etaf-agenda--active-containers snapshot "stage" pid))))
    (when stages
      (let* ((ids (cons :none (mapcar (lambda (s) (plist-get s :id)) stages)))
             (cur (or (plist-get eff :stage) :none))
             (pos (or (cl-position cur ids :test #'equal) 0))
             (next (nth (mod (1+ pos) (length ids)) ids)))
        (etaf-agenda-set-draft-prop model :stage next)))))

(defun etaf-agenda-draft-apply-option (model chip opt &optional base-day)
  "Apply inline option plist OPT for CHIP on MODEL's draft.
Returns an `:action' keyword (`:custom-date', `:new-area', etc.) when OPT
requests an explicit minibuffer prompt, or nil when applied directly."
  (if-let* ((act (plist-get opt :action)))
      act
    (let ((k (plist-get opt :key))
          (eff (etaf-agenda-effective-draft model base-day)))
      (pcase chip
        ('kind
         (if (eq k 'habit)
             (etaf-batch
              (etaf-agenda-set-draft-prop model :habit (or (plist-get eff :habit) 7))
              (etaf-agenda-set-draft-prop model :kind "task"))
           (etaf-batch
            (etaf-agenda-set-draft-prop model :habit :none)
            (etaf-agenda-set-draft-prop model :kind k))))
        ('freq
         (etaf-agenda-set-draft-prop model :habit k))
        ('date
         (etaf-agenda-set-draft-prop model :date k))
        ('time
         (unless (eq k :keep-time)
           (etaf-batch
            (etaf-agenda-set-draft-prop model :at k)
            (etaf-agenda-set-draft-prop model :end :none))))
        ('priority
         (etaf-agenda-set-draft-prop model :priority k))
        ('area
         (etaf-agenda-set-draft-prop model :area k))
        ('project
         (if (eq k :cycle-stage)
             (etaf-agenda-draft-cycle-stage model)
           (etaf-batch
            (etaf-agenda-set-draft-prop model :project k)
            (etaf-agenda-set-draft-prop model :stage :none))))
        ('tags
         (let* ((cur (plist-get eff :tags))
                (next (if (member k cur)
                          (remove k cur)
                        (append cur (list k)))))
           (etaf-agenda-set-draft-prop model :tags (or next :none))))
        ('more
         (pcase k
           (:slot-est (etaf-agenda--draft-cycle-more-slot model 0 base-day))
           (:slot-rec (etaf-agenda--draft-cycle-more-slot model 1 base-day))
           (:slot-time (etaf-agenda--draft-cycle-more-slot model 2 base-day))
           (:slot-due (etaf-agenda--draft-cycle-more-slot model 3 base-day)))))
      nil)))

(defun etaf-agenda-draft-move-col (model row delta &optional base-day)
  "Move horizontal cursor on 2D ROW by DELTA (`-1' or `1').
On single-choice rows, directly selects regular value options as you move."
  (let* ((spec (etaf-agenda-draft-chip-spec model row base-day))
         (opts (plist-get spec :options))
         (multi-p (plist-get spec :multi)))
    (when opts
      (let* ((cur (mod (max 0 (or (etaf-value (plist-get model :draft-match-idx)) 0))
                       (length opts)))
             (next (mod (+ cur delta) (length opts)))
             (opt (nth next opts)))
        (etaf-set-value (plist-get model :draft-match-idx) next)
        (when (and (not multi-p)
                   (null (plist-get opt :action))
                   (not (eq (plist-get opt :key) :cycle-stage)))
          (etaf-agenda-draft-apply-option model row opt base-day))))))

(defun etaf-agenda-draft-activate-col (model row &optional base-day)
  "Activate or toggle the currently highlighted option on 2D ROW (`Space')."
  (let* ((spec (etaf-agenda-draft-chip-spec model row base-day))
         (opts (plist-get spec :options)))
    (when opts
      (let* ((cur (mod (max 0 (or (etaf-value (plist-get model :draft-match-idx)) 0))
                       (length opts)))
             (opt (nth cur opts)))
        (etaf-agenda-draft-apply-option model row opt base-day)))))

(defun etaf-agenda-draft-step-date (model delta &optional base-day)
  "Shift MODEL's draft scheduled date (or `'more' deadline slot) by DELTA days."
  (let* ((chip (etaf-value (plist-get model :draft-chip)))
         (eff (etaf-agenda-effective-draft model base-day))
         (today (etaf-agenda--today)))
    (if (and (eq chip 'more)
             (= (mod (max 0 (or (etaf-value (plist-get model :draft-match-idx)) 0)) 4) 3))
        (let ((base (or (plist-get eff :deadline) today)))
          (etaf-agenda-set-draft-prop model :deadline (etaf-agenda--shift base delta)))
      (let ((base (or (plist-get eff :date) base-day today)))
        (etaf-agenda-set-draft-prop model :date (etaf-agenda--shift base delta))))))

(defun etaf-agenda-draft-reset-chip (model chip)
  "Reset focused ROW on MODEL's draft back to its cleared/default state."
  (pcase chip
    ('kind
     (etaf-batch
      (etaf-agenda-set-draft-prop model :habit :none)
      (etaf-agenda-set-draft-prop model :kind "task")))
    ('freq (etaf-agenda-set-draft-prop model :habit 7))
    ('date (etaf-agenda-set-draft-prop model :date :none))
    ('time
     (etaf-batch
      (etaf-agenda-set-draft-prop model :at :none)
      (etaf-agenda-set-draft-prop model :end :none)))
    ('priority (etaf-agenda-set-draft-prop model :priority :none))
    ('area (etaf-agenda-set-draft-prop model :area 'inbox))
    ('project
     (etaf-batch
      (etaf-agenda-set-draft-prop model :project :none)
      (etaf-agenda-set-draft-prop model :stage :none)))
    ('tags (etaf-agenda-set-draft-prop model :tags :none))
    ('more
     (etaf-batch
      (etaf-agenda-set-draft-prop model :at :none)
      (etaf-agenda-set-draft-prop model :end :none)
      (etaf-agenda-set-draft-prop model :estimate :none)
      (etaf-agenda-set-draft-prop model :recurrence :none)
      (etaf-agenda-set-draft-prop model :deadline :none))))
  (etaf-set-value (plist-get model :draft-match-idx)
                  (etaf-agenda-draft-selected-col model chip)))

(defun etaf-agenda-begin-edit (model &optional id)
  "Start in-place title editing for ID (or selected entry)."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (entry (gethash id (plist-get (etaf-agenda--read model) :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (etaf-batch
     (etaf-set-value (plist-get model :drafting) nil)
     (etaf-set-value (plist-get model :edit-draft) (or (plist-get entry :title) ""))
     (etaf-set-value (plist-get model :editing) id)
     (etaf-agenda--notice model nil))))

(defun etaf-agenda-submit-edit (model text)
  "Save TEXT as the title of MODEL's edited entry and close the inline editor."
  (let ((id (etaf-value (plist-get model :editing))))
    (etaf-set-value (plist-get model :editing) nil)
    (when id
      (etaf-agenda-set-title model id text))))

(defun etaf-agenda-cancel-edit (model)
  "Cancel MODEL's in-place title edit."
  (etaf-set-value (plist-get model :editing) nil))

(defun etaf-agenda-open-inspector (model &optional id)
  "Open the interactive Inspector in the right rail for ID (or selected entry)."
  (let ((id (or id (etaf-agenda--require-selected model))))
    (etaf-batch
     (etaf-set-value (plist-get model :selected) id)
     (etaf-set-value (plist-get model :inspector) id)
     (etaf-set-value (plist-get model :inspector-body-editing) nil)
     (etaf-agenda--notice model nil))
    (etaf-agenda--refresh-inspector-logs model)))

(defun etaf-agenda-close-inspector (model)
  "Close MODEL's right-rail Inspector while keeping the row selected."
  (etaf-batch
   (etaf-set-value (plist-get model :inspector) nil)
   (etaf-set-value (plist-get model :inspector-logs) nil)
   (etaf-set-value (plist-get model :inspector-body-editing) nil)))

(defun etaf-agenda-begin-body-edit (model)
  "Start editing the notes body of the entry open in MODEL's Inspector."
  (when-let* ((id (etaf-value (plist-get model :inspector)))
              (entry (gethash id (plist-get (etaf-agenda--read model) :entries))))
    (etaf-batch
     (etaf-set-value (plist-get model :inspector-body-draft)
                     (or (plist-get entry :body) ""))
     (etaf-set-value (plist-get model :inspector-body-editing) t))))

(defun etaf-agenda-submit-body-edit (model text)
  "Save TEXT as the open Inspector entry's notes body."
  (let ((id (etaf-value (plist-get model :inspector))))
    (etaf-set-value (plist-get model :inspector-body-editing) nil)
    (when id
      (etaf-agenda-set-body model id text))))

(defun etaf-agenda-dismiss (model)
  "Dismiss one transient layer on Escape.
Order: body -> edit -> draft -> search -> inspector -> sel."
  (cond
   ((etaf-value (plist-get model :inspector-body-editing))
    (etaf-set-value (plist-get model :inspector-body-editing) nil))
   ((etaf-value (plist-get model :editing))
    (etaf-agenda-cancel-edit model))
   ((etaf-value (plist-get model :drafting))
    (etaf-agenda-cancel-draft model))
   ((not (string-empty-p (or (etaf-value (plist-get model :query)) "")))
    (etaf-agenda-set-query model "")
    (etaf-agenda--notice model (etaf-agenda-tr "Cleared search")))
   ((etaf-value (plist-get model :inspector))
    (etaf-agenda-close-inspector model))
   ((etaf-value (plist-get model :selected))
    (etaf-set-value (plist-get model :selected) nil))
   (t nil)))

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
      (etaf-ui-set-app-theme 'etaf-agenda 'inherit))
    (when family
      (etaf-ui-dual-theme-set :family family))
    (when appearance
      (etaf-ui-dual-theme-set :appearance appearance))
    (when-let* ((tref (plist-get model :theme)))
      (etaf-set-value tref (etaf-agenda-resolved-theme-pair)))
    (let* ((pal (etaf-agenda-palette))
           (fid (plist-get pal :family))
           (fmeta (cdr (assq fid (etaf-ui-theme-families))))
           (flbl (etaf-agenda-tr (or (plist-get fmeta :label) (symbol-name fid))))
           (mlbl (etaf-agenda-tr
                  (if (eq (plist-get pal :effective-mode) 'dark) "Dark" "Light"))))
      (etaf-agenda--notice model (etaf-agenda-tr "Theme: %s · %s" flbl mlbl)))))

(provide 'etaf-agenda-model)
;;; etaf-agenda-model.el ends here
