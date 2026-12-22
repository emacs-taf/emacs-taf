;;; etaf-agenda-query.el --- Pure view queries and entity semantics of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure read-only queries, entity predicates, structured search matching and
;; per-view projections for `etaf-agenda'.  Enforces explicit entity semantics:
;;   - `task': participates in overdue counts and project completion progress.
;;   - `event': time-anchored schedule item; past events are historical, never
;;     marked overdue in List or Today.
;;   - `note' / `question': reference entries; never marked overdue and never
;;     block project completion from reaching 100%.
;;   - `habit': independent daily check-in model (`habit_target' non-nil).
;;
;; No mutations, buffer calls or reactive ref reads live here.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-date)

(defun etaf-agenda-status-label (status)
  "Return localized display label for entry STATUS."
  (pcase status
    ("doing" (etaf-agenda-tr "Doing"))
    ("waiting" (etaf-agenda-tr "Waiting"))
    ("deferred" (etaf-agenda-tr "Later"))
    ("done" (etaf-agenda-tr "Done"))
    ("dropped" (etaf-agenda-tr "Dropped"))
    (_ (etaf-agenda-tr "Todo"))))

(defconst etaf-agenda-status-cycle
  '("open" "doing" "waiting" "deferred" "done")
  "Ordered statuses cycled by `etaf-agenda-cycle-status'.")

(defun etaf-agenda-kind-label (kind)
  "Return localized display label for entry KIND."
  (pcase kind
    ("event" (etaf-agenda-tr "Event"))
    ("note" (etaf-agenda-tr "Note"))
    ("question" (etaf-agenda-tr "Question"))
    (_ (etaf-agenda-tr "Task"))))

(defun etaf-agenda-recurrence-label (recurrence)
  "Return localized display label for RECURRENCE rule."
  (pcase recurrence
    ("daily" (etaf-agenda-tr "Daily"))
    ("weekdays" (etaf-agenda-tr "Weekdays"))
    ("weekly" (etaf-agenda-tr "Weekly"))
    ("monthly" (etaf-agenda-tr "Monthly"))
    (_ nil)))

(defconst etaf-agenda-view-ids
  '(today calendar list project habits review)
  "Ordered view symbols of the application.")

(defun etaf-agenda-view-tabs ()
  "Return localized `((VIEW-SYM LABEL) ...)' tabs in display order."
  (mapcar (lambda (v) (list v (etaf-agenda-i18n-view-label v)))
          etaf-agenda-view-ids))

(defconst etaf-agenda-habit-days 21
  "Days shown in the habit matrix strip, ending at the displayed day.")

;;; ---------------------------------------------------------------------------
;;; Entity predicates & container lookup
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--deleted-p (row)
  "Return non-nil when ROW carries the soft-delete flag."
  (let ((deleted (plist-get row :deleted)))
    (and deleted (not (equal deleted 0)))))

(defun etaf-agenda--instance-of (snapshot entry-id day)
  "Return SNAPSHOT's instance of ENTRY-ID on DAY, or nil."
  (gethash (format "%s@%d" entry-id day) (plist-get snapshot :instances)))

(defun etaf-agenda--habit-p (entry)
  "Return non-nil when ENTRY is a habit."
  (and entry (plist-get entry :habit_target) t))

(defun etaf-agenda--note-like-p (entry)
  "Return non-nil when ENTRY is a note or question."
  (and entry (member (plist-get entry :kind) '("note" "question")) t))

(defun etaf-agenda--task-p (entry)
  "Return non-nil when ENTRY is an actionable task (not event/note/question/habit)."
  (and entry
       (not (etaf-agenda--habit-p entry))
       (equal (or (plist-get entry :kind) "task") "task")))

(defun etaf-agenda--actionable-p (entry)
  "Return non-nil when ENTRY counts toward project completion progress."
  (and entry
       (not (etaf-agenda--habit-p entry))
       (not (etaf-agenda--note-like-p entry))))

(defun etaf-agenda--entry-done-p (entry &optional instance)
  "Return non-nil when ENTRY (or INSTANCE) is completed."
  (or (equal (and instance (plist-get instance :state)) "done")
      (and (null (plist-get entry :recurrence))
           (equal (and entry (plist-get entry :status)) "done"))))

(defun etaf-agenda--entry-open-p (entry)
  "Return non-nil when ENTRY still needs work."
  (and entry
       (member (plist-get entry :status) '("open" "doing" "waiting" "deferred"))
       t))

(defun etaf-agenda--container-of (snapshot id)
  "Return SNAPSHOT's container row matching ID, or nil."
  (when id
    (seq-find (lambda (row) (equal (plist-get row :id) id))
              (plist-get snapshot :containers))))

(defun etaf-agenda--container-name (snapshot id)
  "Return the display name of container ID in SNAPSHOT, or nil."
  (when id
    (or (plist-get (etaf-agenda--container-of snapshot id) :name)
        (and (stringp id) id))))

(defun etaf-agenda--find-container-by-name (snapshot kind name &optional parent)
  "Find a live container of KIND with NAME (case-insensitive) in SNAPSHOT."
  (let ((needle (downcase (string-trim name)))
        (rows (plist-get snapshot :containers)))
    (or (seq-find (lambda (row)
                    (and (zerop (or (plist-get row :deleted) 0))
                         (equal (plist-get row :kind) kind)
                         (or (null parent) (equal (plist-get row :parent) parent))
                         (equal (downcase (string-trim (or (plist-get row :name) "")))
                                needle)))
                  rows)
        (when (and parent (equal kind "project"))
          (seq-find (lambda (row)
                      (and (zerop (or (plist-get row :deleted) 0))
                           (equal (plist-get row :kind) "project")
                           (equal (downcase (string-trim (or (plist-get row :name) "")))
                                  needle)))
                    rows)))))

(defun etaf-agenda--entry-in-area-p (entry area)
  "Return non-nil when ENTRY belongs to AREA (`all', `inbox' or area id)."
  (pcase area
    ('all t)
    ('nil t)
    ('inbox (null (plist-get entry :area)))
    (_ (equal (plist-get entry :area) area))))

(defun etaf-agenda--entry-matches-query-p (snapshot entry query)
  "Return non-nil when ENTRY matches space-separated search terms in QUERY.
Supports `#tag', `@area', `+project', `!1'..`!3' / `P1'..`P3' as well as
plain substring matching across title, body, tags, area, project and stage."
  (let ((q (string-trim (or query ""))))
    (if (string-empty-p q)
        t
      (let* ((terms (split-string (downcase q) "[ \t]+" t))
             (tags-str (downcase (or (plist-get entry :tags) "")))
             (area-str (downcase
                        (or (etaf-agenda--container-name snapshot (plist-get entry :area))
                            (concat "inbox 收件箱 " (etaf-agenda-tr "Inbox")))))
             (proj-str (downcase (or (etaf-agenda--container-name snapshot (plist-get entry :project))
                                     "")))
             (prio (plist-get entry :priority))
             (haystack
              (downcase
               (string-join
                (delq nil
                      (list (plist-get entry :title)
                            (plist-get entry :body)
                            (plist-get entry :tags)
                            area-str
                            proj-str
                            (etaf-agenda--container-name snapshot (plist-get entry :stage))))
                " "))))
        (cl-every
         (lambda (term)
           (cond
            ((and (> (length term) 1) (string-prefix-p "#" term))
             (string-match-p (regexp-quote (substring term 1)) tags-str))
            ((and (> (length term) 1) (string-prefix-p "@" term))
             (string-match-p (regexp-quote (substring term 1)) area-str))
            ((and (> (length term) 1) (string-prefix-p "+" term))
             (string-match-p (regexp-quote (substring term 1)) proj-str))
            ((string-match "\\`[!p]\\([123]\\)\\'" term)
             (eql prio (string-to-number (match-string 1 term))))
            (t (string-match-p (regexp-quote term) haystack))))
         terms)))))

(defun etaf-agenda--push-count (snapshot entry-id)
  "Return how many times ENTRY-ID was migrated in SNAPSHOT's window."
  (let ((count 0))
    (maphash (lambda (_id instance)
               (when (and (equal (plist-get instance :entry) entry-id)
                          (equal (plist-get instance :state) "moved"))
                 (cl-incf count)))
             (plist-get snapshot :instances))
    count))

;;; ---------------------------------------------------------------------------
;;; Row projection
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--row-mark (entry instance)
  "Return (KIND . VALUE) for ENTRY's mark column."
  (let ((kind (plist-get entry :kind))
        (state (and instance (plist-get instance :state)))
        (status (plist-get entry :status)))
    (cond ((equal state "moved") (cons 'glyph "→"))
          ((or (equal state "done")
               (and (null (plist-get entry :recurrence)) (equal status "done")))
           (cons 'box "done"))
          ((equal state "skipped") (cons 'box "skipped"))
          ((equal status "dropped") (cons 'box "dropped"))
          ((equal kind "event") (cons 'glyph "│"))
          ((equal kind "note") (cons 'glyph "–"))
          ((equal kind "question") (cons 'glyph "?"))
          (t (cons 'box "empty")))))

(defun etaf-agenda--entry-meta (entry instance day &optional overdue-days)
  "Return concise single-slot display metadata (<= 12ch) for ENTRY on DAY."
  (let* ((deadline (plist-get entry :deadline))
         (estimate (plist-get entry :estimate))
         (done (etaf-agenda--entry-done-p entry instance))
         (overdue-p (and overdue-days (> overdue-days 0))))
    (cond
     (overdue-p (etaf-agenda-tr "Overdue %dd" overdue-days))
     (done (etaf-agenda-tr "Completed"))
     (deadline
      (cond ((equal deadline day) (etaf-agenda-tr "Due today"))
            ((< deadline day)
             (etaf-agenda-tr "Past %s" (etaf-agenda--short-date-label deadline)))
            (t (etaf-agenda-tr "Due %s" (etaf-agenda--short-date-label deadline)))))
     (estimate (etaf-agenda--short-duration-label estimate))
     (t ""))))

(defun etaf-agenda--row (snapshot entry instance day &optional section meta-override)
  "Build display row plist for ENTRY and INSTANCE on DAY."
  (let* ((id (plist-get entry :id))
         (scheduled (plist-get entry :scheduled))
         (deadline (plist-get entry :deadline))
         (overdue-days (and (eq section 'overdue) scheduled
                            (max 1 (- (etaf-agenda--day-number day)
                                      (etaf-agenda--day-number scheduled)))))
         (done (etaf-agenda--entry-done-p entry instance))
         (meta-warn (and (not done) (not overdue-days)
                         deadline (<= deadline day)))
         (area-name (etaf-agenda--container-name snapshot (plist-get entry :area)))
         (proj-name (etaf-agenda--container-name snapshot (plist-get entry :project)))
         (status (plist-get entry :status))
         (status-badge (and (not done)
                            (member status '("doing" "waiting" "deferred"))
                            (etaf-agenda-status-label status))))
    (list :id id
          :section section
          :title (or (plist-get entry :title) "")
          :kind (or (plist-get entry :kind) "task")
          :status (or status "open")
          :status-badge status-badge
          :done done
          :priority (plist-get entry :priority)
          :time-label (etaf-agenda--time-range-label (plist-get entry :at)
                                                     (plist-get entry :end_at))
          :scheduled scheduled
          :deadline deadline
          :meta-warn meta-warn
          :area-name area-name
          :project-name proj-name
          :context-label (or proj-name area-name (etaf-agenda-tr "Inbox"))
          :tags (plist-get entry :tags)
          :recurrence (plist-get entry :recurrence)
          :mark (etaf-agenda--row-mark entry instance)
          :overdue-days overdue-days
          :meta (or meta-override
                    (etaf-agenda--entry-meta entry instance day overdue-days))
          :at (or (plist-get entry :at) 99999))))

(defun etaf-agenda--sort-rows (rows)
  "Sort ROWS: open before done, then time, priority, and title."
  (sort (copy-sequence rows)
        (lambda (a b)
          (let ((da (if (plist-get a :done) 1 0))
                (db (if (plist-get b :done) 1 0))
                (ta (plist-get a :at))
                (tb (plist-get b :at))
                (pa (or (plist-get a :priority) 9))
                (pb (or (plist-get b :priority) 9)))
            (cond ((/= da db) (< da db))
                  ((/= ta tb) (< ta tb))
                  ((/= pa pb) (< pa pb))
                  (t (string< (plist-get a :title) (plist-get b :title))))))))

;;; ---------------------------------------------------------------------------
;;; Per-view collectors
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--entry-has-done-elsewhere-p (snapshot entry day)
  "Return non-nil when non-recurring ENTRY has a `done' instance on another day.
Prevents legacy databases with stale old-day `open' instances from rendering
a completed overdue entry on both its original scheduled day and completion day."
  (and (null (plist-get entry :recurrence))
       (equal (plist-get entry :status) "done")
       (let ((eid (plist-get entry :id))
             (found nil))
         (maphash (lambda (_iid inst)
                    (when (and (not found)
                               (equal (plist-get inst :entry) eid)
                               (equal (plist-get inst :state) "done")
                               (not (equal (plist-get inst :day) day)))
                      (setq found t)))
                  (plist-get snapshot :instances))
         found)))

(defun etaf-agenda--collect-day (snapshot day area &optional query)
  "Collect DAY's rows from SNAPSHOT filtered by AREA and QUERY."
  (let ((done-count 0) (open-count 0) overdue events tasks notes migrated)
    (maphash
     (lambda (id entry)
       (when (and (etaf-agenda--entry-in-area-p entry area)
                  (etaf-agenda--entry-matches-query-p snapshot entry query)
                  (not (equal (plist-get entry :status) "dropped"))
                  (not (etaf-agenda--habit-p entry)))
         (let* ((instance (etaf-agenda--instance-of snapshot id day))
                (kind (plist-get entry :kind))
                (scheduled (plist-get entry :scheduled))
                (state (and instance (plist-get instance :state)))
                (stale-open-p (and (not (equal state "done"))
                                   (etaf-agenda--entry-has-done-elsewhere-p snapshot entry day))))
           (cond
            (stale-open-p nil)
            ((equal state "moved")
             (push (etaf-agenda--row
                    snapshot entry instance day 'migrated
                    (etaf-agenda-tr "To %s"
                                    (etaf-agenda--date-label
                                     (or (plist-get entry :scheduled) day))))
                   migrated))
            ((member kind '("note" "question"))
             (when (or instance (equal scheduled day))
               (push (etaf-agenda--row snapshot entry instance day 'notes) notes)))
            ((equal kind "event")
             (when (or instance (equal scheduled day))
               (push (etaf-agenda--row snapshot entry instance day 'events) events)))
            ((or instance (equal scheduled day))
             (if (etaf-agenda--entry-done-p entry instance)
                 (cl-incf done-count)
               (cl-incf open-count))
             (push (etaf-agenda--row snapshot entry instance day 'tasks) tasks))
            ((and (etaf-agenda--task-p entry)
                  (etaf-agenda--entry-open-p entry)
                  scheduled (< scheduled day))
             (push (etaf-agenda--row snapshot entry nil day 'overdue) overdue))))))
     (plist-get snapshot :entries))
    (list :overdue (etaf-agenda--sort-rows overdue)
          :events (etaf-agenda--sort-rows events)
          :tasks (etaf-agenda--sort-rows tasks)
          :notes (etaf-agenda--sort-rows notes)
          :migrated (etaf-agenda--sort-rows migrated)
          :open open-count
          :done done-count)))

(defun etaf-agenda--day-sections (day-rows)
  "Build display section plists for the Today page from DAY-ROWS."
  (list (list :id 'overdue :title (etaf-agenda-tr "Overdue") :accent :danger
              :rows (plist-get day-rows :overdue)
              :count (length (plist-get day-rows :overdue))
              :hide-when-empty t
              :hint (etaf-agenda-tr "Press M to move all to today"))
        (list :id 'events :title (etaf-agenda-tr "Events") :accent :muted
              :rows (plist-get day-rows :events)
              :count (length (plist-get day-rows :events))
              :hide-when-empty nil
              :empty (etaf-agenda-tr "No events scheduled today"))
        (list :id 'tasks :title (etaf-agenda-tr "Tasks") :accent :muted
              :rows (plist-get day-rows :tasks)
              :count (length (plist-get day-rows :tasks))
              :hide-when-empty nil
              :empty (etaf-agenda-tr "No tasks for today — press a to add one"))
        (list :id 'notes :title (etaf-agenda-tr "Notes & Questions") :accent :muted
              :rows (plist-get day-rows :notes)
              :count (length (plist-get day-rows :notes))
              :hide-when-empty t)
        (list :id 'migrated :title (etaf-agenda-tr "Migrated") :accent :warning
              :rows (plist-get day-rows :migrated)
              :count (length (plist-get day-rows :migrated))
              :hide-when-empty t)))

(defun etaf-agenda--day-cell-summary (snapshot day area &optional query)
  "Return (:count N :chips ((KIND . TITLE)...)) for calendar cell DAY."
  (let ((count 0) (chips nil))
    (maphash
     (lambda (id entry)
       (when (and (etaf-agenda--entry-in-area-p entry area)
                  (etaf-agenda--entry-matches-query-p snapshot entry query)
                  (not (equal (plist-get entry :status) "dropped"))
                  (not (etaf-agenda--habit-p entry)))
         (let* ((instance (etaf-agenda--instance-of snapshot id day))
                (scheduled (plist-get entry :scheduled))
                (state (and instance (plist-get instance :state)))
                (stale-open-p (and (not (equal state "done"))
                                   (etaf-agenda--entry-has-done-elsewhere-p snapshot entry day))))
           (when (and (not stale-open-p)
                      (not (equal state "moved"))
                      (or instance (equal scheduled day)))
             (cl-incf count)
             (push (list :id id
                         :kind (or (plist-get entry :kind) "task")
                         :done (etaf-agenda--entry-done-p entry instance)
                         :priority (plist-get entry :priority)
                         :at (or (plist-get entry :at) 99999)
                         :time-short (when (plist-get entry :at)
                                       (etaf-agenda--clock-label (plist-get entry :at)))
                         :title (or (plist-get entry :title) ""))
                   chips)))))
     (plist-get snapshot :entries))
    (list :count count
          :chips (sort chips (lambda (a b)
                               (let ((ta (plist-get a :at))
                                     (tb (plist-get b :at)))
                                 (if (= ta tb)
                                     (string< (plist-get a :title) (plist-get b :title))
                                   (< ta tb))))))))

(defun etaf-agenda--month-weeks (snapshot day area &optional query)
  "Return DAY's month as weeks of 7 day plists in a single linear pass."
  (let* ((month (/ day 100))
         (first (+ (* month 100) 1))
         (last (etaf-agenda--last-day-of-month first))
         (range-start (etaf-agenda--week-start first))
         (range-end (etaf-agenda--shift (etaf-agenda--week-start last) 6))
         (today (etaf-agenda--today))
         (entries (plist-get snapshot :entries))
         (instances (plist-get snapshot :instances))
         (done-day-by-entry (make-hash-table :test #'equal))
         (moved-days (make-hash-table :test #'equal))
         (seen (make-hash-table :test #'equal))
         (by-day (make-hash-table :test #'eql)))
    ;; Pass 0: index completed non-recurring entries so old open instances never ghost
    (maphash
     (lambda (_iid inst)
       (when (equal (plist-get inst :state) "done")
         (let* ((eid (plist-get inst :entry))
                (entry (and eid (gethash eid entries))))
           (when (and entry (null (plist-get entry :recurrence)))
             (puthash eid (plist-get inst :day) done-day-by-entry)))))
     instances)
    ;; Pass 1: bucket active instances falling in [range-start, range-end]
    (maphash
     (lambda (_iid inst)
       (let* ((d (plist-get inst :day))
              (eid (plist-get inst :entry))
              (entry (and eid (gethash eid entries)))
              (state (plist-get inst :state))
              (done-d (and eid (gethash eid done-day-by-entry))))
         (when (and d (<= range-start d range-end)
                    entry
                    (etaf-agenda--entry-in-area-p entry area)
                    (etaf-agenda--entry-matches-query-p snapshot entry query)
                    (not (equal (plist-get entry :status) "dropped"))
                    (not (etaf-agenda--habit-p entry))
                    (not (and done-d (not (equal done-d d)) (not (equal state "done")))))
           (let ((key (cons eid d)))
             (if (equal state "moved")
                 (puthash key t moved-days)
               (unless (gethash key seen)
                 (puthash key t seen)
                 (puthash d
                          (cons (list :id eid
                                      :kind (or (plist-get entry :kind) "task")
                                      :done (etaf-agenda--entry-done-p entry inst)
                                      :priority (plist-get entry :priority)
                                      :at (or (plist-get entry :at) 99999)
                                      :time-short (when (plist-get entry :at)
                                                    (etaf-agenda--clock-label (plist-get entry :at)))
                                      :title (or (plist-get entry :title) ""))
                                (gethash d by-day))
                          by-day)))))))
     instances)
    ;; Pass 2: bucket scheduled entries without an overriding instance
    (maphash
     (lambda (eid entry)
       (let ((sched (plist-get entry :scheduled))
             (done-d (gethash eid done-day-by-entry)))
         (when (and sched (<= range-start sched range-end)
                    (etaf-agenda--entry-in-area-p entry area)
                    (etaf-agenda--entry-matches-query-p snapshot entry query)
                    (not (equal (plist-get entry :status) "dropped"))
                    (not (etaf-agenda--habit-p entry))
                    (not (and done-d (not (equal done-d sched)))))
           (let ((key (cons eid sched)))
             (unless (or (gethash key seen) (gethash key moved-days))
               (puthash key t seen)
               (puthash sched
                        (cons (list :id eid
                                    :kind (or (plist-get entry :kind) "task")
                                    :done (etaf-agenda--entry-done-p entry nil)
                                    :priority (plist-get entry :priority)
                                    :at (or (plist-get entry :at) 99999)
                                    :time-short (when (plist-get entry :at)
                                                  (etaf-agenda--clock-label (plist-get entry :at)))
                                    :title (or (plist-get entry :title) ""))
                              (gethash sched by-day))
                        by-day))))))
     entries)
    ;; Pass 3: assemble 5-6 week rows
    (let ((start range-start)
          (weeks nil))
      (while (<= start last)
        (let ((week nil))
          (dotimes (i 7)
            (let* ((cell-day (etaf-agenda--shift start i))
                   (raw-chips (gethash cell-day by-day))
                   (chips (and raw-chips
                               (sort (copy-sequence raw-chips)
                                     (lambda (a b)
                                       (let ((ta (plist-get a :at))
                                             (tb (plist-get b :at)))
                                         (if (= ta tb)
                                             (string< (plist-get a :title) (plist-get b :title))
                                           (< ta tb))))))))
              (push (list :day cell-day
                          :in-month (= (/ cell-day 100) month)
                          :today (= cell-day today)
                          :count (length chips)
                          :chips chips)
                    week)))
          (push (nreverse week) weeks)
          (setq start (etaf-agenda--shift start 7))))
      (nreverse weeks))))

(defun etaf-agenda--week-days (snapshot day area &optional query)
  "Return the 7 day plists of DAY's week (Monday..Sunday) for Week View."
  (let* ((start (etaf-agenda--week-start day))
         (today (etaf-agenda--today))
         (days nil))
    (dotimes (i 7)
      (let* ((d (etaf-agenda--shift start i))
             (collected (etaf-agenda--collect-day snapshot d area query)))
        (push (list :day d
                    :today (= d today)
                    :label (etaf-agenda--date-label d)
                    :weekday (etaf-agenda--weekday-label d)
                    :events (plist-get collected :events)
                    :tasks (plist-get collected :tasks))
              days)))
    (nreverse days)))

(defun etaf-agenda--year-months (snapshot day area &optional query)
  "Return 12 compact month plists for DAY's year in a single linear pass."
  (let* ((year (/ day 10000))
         (today (etaf-agenda--today))
         (entries (plist-get snapshot :entries))
         (instances (plist-get snapshot :instances))
         (day-counts (make-hash-table :test #'eql))
         (seen (make-hash-table :test #'equal))
         (moved-days (make-hash-table :test #'equal))
         (done-day-by-entry (make-hash-table :test #'equal)))
    ;; Pass 0: record completion day for non-recurring done entries so stale
    ;; old-day open instances never double-count in annual totals.
    (maphash
     (lambda (_iid inst)
       (when (equal (plist-get inst :state) "done")
         (let* ((eid (plist-get inst :entry))
                (entry (and eid (gethash eid entries))))
           (when (and entry (null (plist-get entry :recurrence)))
             (puthash eid (plist-get inst :day) done-day-by-entry)))))
     instances)
    ;; Pass 1: count non-moved instances inside YEAR
    (maphash
     (lambda (_iid inst)
       (let* ((d (plist-get inst :day))
              (eid (plist-get inst :entry))
              (entry (and eid (gethash eid entries)))
              (state (plist-get inst :state))
              (done-d (and eid (gethash eid done-day-by-entry))))
         (when (and d (= (/ d 10000) year)
                    entry
                    (etaf-agenda--entry-in-area-p entry area)
                    (etaf-agenda--entry-matches-query-p snapshot entry query)
                    (not (equal (plist-get entry :status) "dropped"))
                    (not (etaf-agenda--habit-p entry))
                    (not (and done-d (not (equal done-d d)) (not (equal state "done")))))
           (let ((key (cons eid d)))
             (if (equal state "moved")
                 (puthash key t moved-days)
               (unless (gethash key seen)
                 (puthash key t seen)
                 (puthash d (1+ (gethash d day-counts 0)) day-counts)))))))
     instances)
    ;; Pass 2: count scheduled entries inside YEAR not already covered by an instance
    (maphash
     (lambda (eid entry)
       (let ((sched (plist-get entry :scheduled))
             (done-d (gethash eid done-day-by-entry)))
         (when (and sched (= (/ sched 10000) year)
                    (etaf-agenda--entry-in-area-p entry area)
                    (etaf-agenda--entry-matches-query-p snapshot entry query)
                    (not (equal (plist-get entry :status) "dropped"))
                    (not (etaf-agenda--habit-p entry))
                    (not (and done-d (not (equal done-d sched)))))
           (let ((key (cons eid sched)))
             (unless (or (gethash key seen) (gethash key moved-days))
               (puthash key t seen)
               (puthash sched (1+ (gethash sched day-counts 0)) day-counts))))))
     entries)
    ;; Pass 3: build 12 month grids
    (let* ((months nil)
           (max-m 1))
      (dotimes (mi 12)
        (let* ((m (1+ mi))
               (ym (+ (* year 100) m))
               (first (+ (* ym 100) 1))
               (last (etaf-agenda--last-day-of-month first))
               (last-dom (% last 100))
               (w0 (etaf-agenda--weekday-of first))
               (lead (if (= w0 0) 6 (1- w0)))
               (m-count 0)
               (weeks nil))
          (dotimes (wk 6)
            (let ((row nil))
              (dotimes (di 7)
                (let ((dom (- (+ (* wk 7) di) lead -1)))
                  (if (or (< dom 1) (> dom last-dom))
                      (push nil row)
                    (let* ((d (+ (* ym 100) dom))
                           (cnt (gethash d day-counts 0)))
                      (cl-incf m-count cnt)
                      (push (list :day d :dom dom :today (= d today) :count cnt) row)))))
              (push (nreverse row) weeks)))
          (when (> m-count max-m) (setq max-m m-count))
          (push (list :month m :ym ym :count m-count :weeks (nreverse weeks)) months)))
      (mapcar (lambda (mp) (plist-put mp :max-count max-m))
              (nreverse months)))))

(defun etaf-agenda--year-summary (year-months year)
  "Compute annual totals, active days and busiest month from YEAR-MONTHS."
  (let ((total 0)
        (active-days 0)
        (busiest-month nil)
        (busiest-count 0))
    (dolist (mp year-months)
      (let ((m (plist-get mp :month))
            (cnt (or (plist-get mp :count) 0)))
        (cl-incf total cnt)
        (when (> cnt busiest-count)
          (setq busiest-count cnt
                busiest-month m))
        (dolist (wk (plist-get mp :weeks))
          (dolist (cell wk)
            (when (and cell (> (or (plist-get cell :count) 0) 0))
              (cl-incf active-days))))))
    (list :year year
          :total total
          :active-days active-days
          :busiest-month busiest-month
          :busiest-count busiest-count)))

(defconst etaf-agenda--time-group-order
  '(overdue today this-week later undated history completed)
  "Display order of time group keys on the List page.")

(defun etaf-agenda--list-group-key (snapshot grouping entry today week-end)
  "Return `(KEY-ID . TITLE)' for ENTRY under GROUPING."
  (let ((scheduled (plist-get entry :scheduled))
        (status (plist-get entry :status))
        (task-p (etaf-agenda--task-p entry)))
    (pcase grouping
      ('area
       (let ((nm (or (etaf-agenda--container-name snapshot (plist-get entry :area))
                     (etaf-agenda-tr "Inbox"))))
         (cons nm nm)))
      ('project
       (let ((nm (or (etaf-agenda--container-name snapshot (plist-get entry :project))
                     (etaf-agenda-tr "One-off Tasks"))))
         (cons nm nm)))
      ('status
       (let ((st (or status "open")))
         (cons (intern st) (etaf-agenda-status-label st))))
      (_ (cond ((equal status "done")
                (cons 'completed (etaf-agenda-tr "Completed")))
               ((null scheduled)
                (cons 'undated (etaf-agenda-tr "Undated")))
               ((< scheduled today)
                (if task-p
                    (cons 'overdue (etaf-agenda-tr "Overdue"))
                  (cons 'history (etaf-agenda-tr "History"))))
               ((= scheduled today)
                (cons 'today (etaf-agenda-tr "Today")))
               ((<= scheduled week-end)
                (cons 'this-week (etaf-agenda-tr "This Week")))
               (t (cons 'later (etaf-agenda-tr "Later"))))))))

(defun etaf-agenda--list-groups (snapshot grouping area show-completed &optional query)
  "Return grouped sections for the List page."
  (let* ((today (etaf-agenda--today))
         (week-end (etaf-agenda--shift (etaf-agenda--week-start today) 6))
         (table (make-hash-table :test #'equal))
         (titles (make-hash-table :test #'equal)))
    (maphash
     (lambda (id entry)
       (let ((status (plist-get entry :status)))
         (when (and (etaf-agenda--entry-in-area-p entry area)
                    (etaf-agenda--entry-matches-query-p snapshot entry query)
                    (not (etaf-agenda--habit-p entry))
                    (not (equal status "dropped"))
                    (or show-completed (not (equal status "done"))))
           (let* ((day-ref (or (plist-get entry :scheduled) today))
                  (instance (etaf-agenda--instance-of snapshot id day-ref))
                  (is-over (and (etaf-agenda--task-p entry)
                                (not (equal status "done"))
                                (plist-get entry :scheduled)
                                (< (plist-get entry :scheduled) today)))
                  (row (etaf-agenda--row snapshot entry instance today
                                         (if is-over 'overdue 'list)))
                  (kpair (etaf-agenda--list-group-key
                          snapshot grouping entry today week-end))
                  (kid (car kpair)))
             (puthash kid (cdr kpair) titles)
             (puthash kid (cons row (gethash kid table)) table)))))
     (plist-get snapshot :entries))
    (let (groups)
      (maphash
       (lambda (kid rows)
         (let ((sorted (etaf-agenda--sort-rows rows))
               (title (gethash kid titles)))
           (push (list :id (intern (format "grp-%s" kid))
                       :key kid
                       :title title
                       :archive (not (null (memq kid '(completed history done))))
                       :accent (pcase kid
                                 ('overdue :danger)
                                 ((or 'completed 'done) :ok)
                                 (_ :muted))
                       :rows sorted
                       :count (length sorted))
                 groups)))
       table)
      (sort groups
            (if (eq grouping 'time)
                (lambda (a b)
                  (let ((la (or (cl-position (plist-get a :key)
                                             etaf-agenda--time-group-order) 99))
                        (lb (or (cl-position (plist-get b :key)
                                             etaf-agenda--time-group-order) 99)))
                    (if (= la lb)
                        (string< (plist-get a :title) (plist-get b :title))
                      (< la lb))))
              (lambda (a b)
                (let ((ca (plist-get a :count))
                      (cb (plist-get b :count)))
                  (if (= ca cb)
                      (string< (plist-get a :title) (plist-get b :title))
                    (> ca cb)))))))))

(defun etaf-agenda--project-plan (snapshot project-id &optional query)
  "Return structured stage breakdown and real progress for PROJECT-ID.
Progress numerator and denominator count actionable items (`task'/`event'),
so reference notes and questions never block a project from reaching 100%."
  (let* ((today (etaf-agenda--today))
         (project (etaf-agenda--container-of snapshot project-id))
         (stages (sort (seq-filter (lambda (row)
                                     (and (equal (plist-get row :kind) "stage")
                                          (equal (plist-get row :parent) project-id)))
                                   (plist-get snapshot :containers))
                       (lambda (a b)
                         (< (or (plist-get a :sort) 0)
                            (or (plist-get b :sort) 0)))))
         (by-stage (make-hash-table :test #'equal))
         (loose nil)
         (actionable-total 0)
         (actionable-done 0)
         (overdue-count 0))
    (when project-id
      (maphash
       (lambda (id entry)
         (when (and (equal (plist-get entry :project) project-id)
                    (not (equal (plist-get entry :status) "dropped"))
                    (etaf-agenda--entry-matches-query-p snapshot entry query))
           (let* ((day-ref (or (plist-get entry :scheduled) today))
                  (instance (etaf-agenda--instance-of snapshot id day-ref))
                  (row (etaf-agenda--row snapshot entry instance today 'project))
                  (stage (plist-get entry :stage)))
             (when (etaf-agenda--actionable-p entry)
               (cl-incf actionable-total)
               (when (plist-get row :done)
                 (cl-incf actionable-done)))
             (when (and (etaf-agenda--task-p entry)
                        (not (plist-get row :done))
                        (plist-get entry :scheduled)
                        (< (plist-get entry :scheduled) today))
               (cl-incf overdue-count))
             (if (and stage (etaf-agenda--container-of snapshot stage))
                 (puthash stage (cons row (gethash stage by-stage)) by-stage)
               (push row loose)))))
       (plist-get snapshot :entries)))
    (let* ((stage-plans
            (mapcar (lambda (stage)
                      (let* ((sid (plist-get stage :id))
                             (srows (etaf-agenda--sort-rows (gethash sid by-stage)))
                             (act-rows (seq-filter (lambda (r)
                                                     (not (member (plist-get r :kind) '("note" "question"))))
                                                   srows))
                             (sdone (seq-count (lambda (r) (plist-get r :done)) act-rows))
                             (stotal (length act-rows)))
                        (list :id sid
                              :title (plist-get stage :name)
                              :rows srows
                              :done sdone
                              :count stotal
                              :progress (if (zerop stotal) 0
                                          (round (* 100 (/ (float sdone) stotal)))))))
                    stages)))
      (list :project project
            :id project-id
            :name (or (plist-get project :name) (etaf-agenda-tr "Project"))
            :goal (or (plist-get project :goal) "")
            :done actionable-done
            :total actionable-total
            :open (- actionable-total actionable-done)
            :overdue overdue-count
            :progress (if (zerop actionable-total) 0
                        (round (* 100 (/ (float actionable-done) actionable-total))))
            :stages stage-plans
            :loose (etaf-agenda--sort-rows loose)))))

(defun etaf-agenda--habit-plan (snapshot day &optional query area)
  "Return the 21-day habit matrix ending at DAY filtered by QUERY and AREA."
  (let* ((span etaf-agenda-habit-days)
         (start (etaf-agenda--shift day (- (1- span))))
         (week-start (etaf-agenda--shift day -6))
         (habits nil))
    (maphash
     (lambda (id entry)
       (when (and (etaf-agenda--habit-p entry)
                  (not (equal (plist-get entry :status) "dropped"))
                  (or (null area) (etaf-agenda--entry-in-area-p entry area))
                  (etaf-agenda--entry-matches-query-p snapshot entry query))
         (let ((cells nil) (cursor start) (measured 0) (streak 0))
           (while (<= cursor day)
             (let* ((instance (etaf-agenda--instance-of snapshot id cursor))
                    (state (and instance (plist-get instance :state)))
                    (done (equal state "done")))
               (when (and done (>= cursor week-start)) (cl-incf measured))
               (setq streak (if done (1+ streak) 0))
               (push (list :day cursor :state state :done done) cells))
             (setq cursor (etaf-agenda--shift cursor 1)))
           (let* ((ordered (nreverse cells))
                  (today-done (plist-get (car (last ordered)) :done)))
             (push (list :id id
                         :title (or (plist-get entry :title) "")
                         :target (or (plist-get entry :habit_target) 7)
                         :measured measured
                         :streak streak
                         :today-done today-done
                         :cells ordered)
                   habits)))))
     (plist-get snapshot :entries))
    (sort habits (lambda (a b) (string< (plist-get a :title) (plist-get b :title))))))

(defun etaf-agenda--habit-stats (habits day)
  "Compute weekly habit totals and top streaks for DAY."
  (let ((done 0) (due 0) (met 0) (today-done 0))
    (dolist (h habits)
      (cl-incf due (or (plist-get h :target) 0))
      (cl-incf done (or (plist-get h :measured) 0))
      (when (plist-get h :today-done) (cl-incf today-done))
      (when (>= (or (plist-get h :measured) 0) (or (plist-get h :target) 1))
        (cl-incf met)))
    (list :done done :due due :met met :today-done today-done
          :total (length habits)
          :rate (if (zerop due) 0 (min 100 (round (* 100 (/ (float done) due)))))
          :best (sort (mapcar (lambda (h)
                                (cons (plist-get h :title) (or (plist-get h :streak) 0)))
                              habits)
                      (lambda (a b)
                        (if (= (cdr a) (cdr b))
                            (string< (car a) (car b))
                          (> (cdr a) (cdr b)))))
          :week (etaf-agenda--iso-week day))))

(defun etaf-agenda--week-counts (snapshot day &optional area)
  "Return (DONE MOVED DROPPED) counts for DAY's week filtered by AREA."
  (let* ((start (etaf-agenda--week-start day))
         (end (etaf-agenda--shift start 6))
         (done 0) (moved 0) (dropped 0))
    (maphash
     (lambda (_id instance)
       (let ((d (plist-get instance :day))
             (entry (gethash (plist-get instance :entry) (plist-get snapshot :entries))))
         (when (and d (<= start d end) entry
                    (not (etaf-agenda--habit-p entry))
                    (or (null area) (etaf-agenda--entry-in-area-p entry area)))
           (pcase (plist-get instance :state)
             ("done" (cl-incf done))
             ("moved" (cl-incf moved))
             ("skipped" (cl-incf dropped))))))
     (plist-get snapshot :instances))
    (list done moved dropped)))

(defun etaf-agenda--review (snapshot day habits &optional area)
  "Compute monthly review metrics for DAY's month scoped to AREA."
  (let* ((month (/ day 100))
         (first (+ (* month 100) 1))
         (last (etaf-agenda--last-day-of-month first))
         (today (etaf-agenda--today))
         (stop (min last today))
         (done 0) (created 0) (migrated 0) (dropped 0)
         (per-area (make-hash-table :test #'equal))
         (per-project (make-hash-table :test #'equal))
         (moved (make-hash-table :test #'equal))
         (per-day (make-hash-table :test #'equal))
         (active-days-tbl (make-hash-table :test #'equal)))
    (maphash
     (lambda (_id instance)
       (let ((d (plist-get instance :day))
             (entry (gethash (plist-get instance :entry) (plist-get snapshot :entries))))
         (when (and d (= (/ d 100) month) entry
                    (not (etaf-agenda--habit-p entry))
                    (or (null area) (etaf-agenda--entry-in-area-p entry area)))
           (puthash d t active-days-tbl)
           (pcase (plist-get instance :state)
             ("done"
              (cl-incf done)
              (puthash d (1+ (gethash d per-day 0)) per-day)
              (let ((aname (or (etaf-agenda--container-name snapshot (plist-get entry :area))
                               (etaf-agenda-tr "Inbox")))
                    (proj (or (etaf-agenda--container-name snapshot (plist-get entry :project))
                              (etaf-agenda-tr "One-off Tasks"))))
                (puthash aname (1+ (gethash aname per-area 0)) per-area)
                (puthash proj (1+ (gethash proj per-project 0)) per-project)))
             ("moved"
              (cl-incf migrated)
              (let ((eid (plist-get entry :id))
                    (title (or (plist-get entry :title) "")))
                (let ((cur (gethash eid moved)))
                  (puthash eid (cons title (1+ (or (cdr cur) 0))) moved))))
             ("skipped" (cl-incf dropped))))))
     (plist-get snapshot :instances))
    (maphash
     (lambda (_id entry)
       (when (and (not (etaf-agenda--habit-p entry))
                  (or (null area) (etaf-agenda--entry-in-area-p entry area)))
         (let* ((cr (plist-get entry :created))
                (cr-ymd (and (integerp cr) (etaf-agenda-ymd (seconds-to-time cr))))
                (ref-ymd (or cr-ymd (plist-get entry :scheduled))))
           (when (and ref-ymd (= (/ ref-ymd 100) month))
             (cl-incf created)))))
     (plist-get snapshot :entries))
    (let ((daily nil)
          (blank nil)
          (longest-streak 0)
          (cur-streak 0)
          (active-done-days 0))
      (when (<= first stop)
        (let ((cursor first))
          (while (<= cursor stop)
            (let ((cnt (gethash cursor per-day 0)))
              (push (cons cursor cnt) daily)
              (if (> cnt 0)
                  (progn
                    (cl-incf active-done-days)
                    (setq cur-streak (1+ cur-streak)
                          longest-streak (max longest-streak cur-streak)))
                (setq cur-streak 0))
              (unless (gethash cursor active-days-tbl)
                (push (etaf-agenda--short-date-label cursor) blank)))
            (setq cursor (etaf-agenda--shift cursor 1)))))
      (let* ((hstats (etaf-agenda--habit-stats habits day))
             (denom (max 1 (+ done created)))
             (comp-rate (if (zerop created) (if (> done 0) 100 0)
                          (min 100 (round (* 100 (/ (float done) (max created done)))))))
             (mig-rate (if (zerop denom) 0
                         (min 100 (round (* 100 (/ (float migrated) (max 1 created))))))))
        (list :month month
              :done done :created created :migrated migrated :dropped dropped
              :completion-rate comp-rate
              :migrate-rate mig-rate
              :habit-rate (plist-get hstats :rate)
              :longest-streak longest-streak
              :active-days active-done-days
              :areas (let (pairs)
                       (maphash (lambda (k v) (push (cons k v) pairs)) per-area)
                       (sort pairs (lambda (a b) (> (cdr a) (cdr b)))))
              :projects (let (pairs)
                          (maphash (lambda (k v) (push (cons k v) pairs)) per-project)
                          (sort pairs (lambda (a b) (> (cdr a) (cdr b)))))
              :moved (let (pairs)
                       (maphash (lambda (eid tv)
                                  (push (list :id eid :title (car tv) :count (cdr tv)) pairs))
                                moved)
                       (sort pairs (lambda (a b) (> (plist-get a :count) (plist-get b :count)))))
              :daily (nreverse daily)
              :first-weekday (let ((dow (etaf-agenda--weekday-of first)))
                               (if (= dow 0) 6 (1- dow)))
              :blank (nreverse blank))))))

(defconst etaf-agenda-area-color-roles
  '(:accent :ok :violet :warning :info)
  "Cyclic semantic theme color roles for area and project indicators.")

(defun etaf-agenda--container-archived-p (container)
  "Return non-nil when CONTAINER has status `archived'."
  (equal (plist-get container :status) "archived"))

(defun etaf-agenda--container-entry-count (snapshot kind id)
  "Return count of active non-deleted entries referencing container ID of KIND."
  (let ((cnt 0))
    (maphash
     (lambda (_eid e)
       (when (and (not (equal (plist-get e :status) "dropped"))
                  (pcase kind
                    ("area" (equal (plist-get e :area) id))
                    ("project" (equal (plist-get e :project) id))
                    ("stage" (equal (plist-get e :stage) id))
                    (_ nil)))
         (cl-incf cnt)))
     (plist-get snapshot :entries))
    cnt))

(defun etaf-agenda-sidebar-rows (snapshot)
  "Return sidebar rows, archived containers and trash count for SNAPSHOT."
  (let ((areas nil) (projects nil)
        (archived-areas nil) (archived-projects nil)
        (total 0) (inbox 0) (trash-count 0))
    (maphash (lambda (_id entry)
               (if (equal (plist-get entry :status) "dropped")
                   (cl-incf trash-count)
                 (unless (etaf-agenda--habit-p entry)
                   (cl-incf total)
                   (unless (plist-get entry :area) (cl-incf inbox)))))
             (plist-get snapshot :entries))
    (when-let* ((del-tbl (plist-get snapshot :deleted-entries)))
      (cl-incf trash-count (hash-table-count del-tbl)))
    (dolist (c (plist-get snapshot :containers))
      (let* ((cid (plist-get c :id))
             (kind (plist-get c :kind))
             (cname (plist-get c :name))
             (archived (etaf-agenda--container-archived-p c))
             (sort-key (or (plist-get c :sort) 0)))
        (cond
         ((equal kind "area")
          (let ((cnt 0))
            (maphash (lambda (_id e)
                       (when (and (not (equal (plist-get e :status) "dropped"))
                                  (not (etaf-agenda--habit-p e))
                                  (equal (plist-get e :area) cid))
                         (cl-incf cnt)))
                     (plist-get snapshot :entries))
            (let ((item (list :id cid :title cname :count cnt :sort sort-key :archived archived)))
              (if archived (push item archived-areas) (push item areas)))))
         ((equal kind "project")
          (let ((ptot 0) (pdone 0))
            (maphash (lambda (_id e)
                       (when (and (not (equal (plist-get e :status) "dropped"))
                                  (etaf-agenda--actionable-p e)
                                  (equal (plist-get e :project) cid))
                         (cl-incf ptot)
                         (when (equal (plist-get e :status) "done")
                           (cl-incf pdone))))
                     (plist-get snapshot :entries))
            (let ((item (list :id cid :title cname :goal (or (plist-get c :goal) "")
                              :parent (plist-get c :parent)
                              :done pdone :total ptot :sort sort-key :archived archived)))
              (if archived (push item archived-projects) (push item projects))))))))
    (let* ((sorted-areas
            (cl-loop for item in (sort areas (lambda (a b) (< (plist-get a :sort) (plist-get b :sort))))
                     for i from 0
                     collect (plist-put (copy-sequence item) :color-role
                                        (nth (mod i (length etaf-agenda-area-color-roles))
                                             etaf-agenda-area-color-roles))))
           (sorted-projs
            (cl-loop for item in (sort projects (lambda (a b) (< (plist-get a :sort) (plist-get b :sort))))
                     for i from 0
                     collect (plist-put (copy-sequence item) :color-role
                                        (nth (mod i (length etaf-agenda-area-color-roles))
                                             etaf-agenda-area-color-roles)))))
      (list :total total
            :inbox inbox
            :trash-count trash-count
            :areas sorted-areas
            :projects sorted-projs
            :archived-areas (sort archived-areas (lambda (a b) (< (plist-get a :sort) (plist-get b :sort))))
            :archived-projects (sort archived-projects (lambda (a b) (< (plist-get a :sort) (plist-get b :sort))))))))

(defun etaf-agenda--trash-rows (snapshot &optional query)
  "Return dropped and soft-deleted entries from SNAPSHOT matching QUERY."
  (let ((rows nil))
    (maphash
     (lambda (id entry)
       (when (and (equal (plist-get entry :status) "dropped")
                  (etaf-agenda--entry-matches-query-p snapshot entry query))
         (push (list :id id
                     :title (or (plist-get entry :title) "")
                     :kind (or (plist-get entry :kind) "task")
                     :trash-kind 'dropped
                     :area-name (or (etaf-agenda--container-name snapshot (plist-get entry :area))
                                    (etaf-agenda-tr "Inbox"))
                     :project-name (etaf-agenda--container-name snapshot (plist-get entry :project))
                     :scheduled (plist-get entry :scheduled)
                     :updated (or (plist-get entry :updated) 0))
               rows)))
     (plist-get snapshot :entries))
    (when-let* ((del-tbl (plist-get snapshot :deleted-entries)))
      (maphash
       (lambda (id entry)
         (when (etaf-agenda--entry-matches-query-p snapshot entry query)
           (push (list :id id
                       :title (or (plist-get entry :title) "")
                       :kind (or (plist-get entry :kind) "task")
                       :trash-kind 'deleted
                       :area-name (or (etaf-agenda--container-name snapshot (plist-get entry :area))
                                      (etaf-agenda-tr "Inbox"))
                       :project-name (etaf-agenda--container-name snapshot (plist-get entry :project))
                       :scheduled (plist-get entry :scheduled)
                       :updated (or (plist-get entry :updated) 0))
                 rows)))
       del-tbl))
    (sort rows (lambda (a b) (> (plist-get a :updated) (plist-get b :updated))))))

(defun etaf-agenda--cross-date-matches (snapshot day area query)
  "Return (:total N :other-days M) matching QUERY across all dates in AREA."
  (let ((q (string-trim (or query ""))))
    (if (string-empty-p q)
        nil
      (let ((total 0) (other 0))
        (maphash
         (lambda (id entry)
           (when (and (not (equal (plist-get entry :status) "dropped"))
                      (not (etaf-agenda--habit-p entry))
                      (etaf-agenda--entry-in-area-p entry area)
                      (etaf-agenda--entry-matches-query-p snapshot entry q))
             (cl-incf total)
             (let ((sched (plist-get entry :scheduled))
                   (inst (etaf-agenda--instance-of snapshot id day)))
               (unless (or inst (equal sched day)
                           (and (etaf-agenda--task-p entry)
                                (etaf-agenda--entry-open-p entry)
                                sched (< sched day)))
                 (cl-incf other)))))
         (plist-get snapshot :entries))
        (list :total total :other-days other)))))

(defun etaf-agenda--habit-inspector-detail (snapshot entry day)
  "Compute 30-day attainment, streaks and 28-day Mon-Sun grid for habit ENTRY."
  (let* ((id (plist-get entry :id))
         (today (or day (etaf-agenda--today)))
         (start30 (etaf-agenda--shift today -29))
         (done30 0)
         (cur-streak 0)
         (best-streak 0)
         (run 0)
         (cursor start30))
    (while (<= cursor today)
      (let* ((inst (etaf-agenda--instance-of snapshot id cursor))
             (done (equal (and inst (plist-get inst :state)) "done")))
        (if done
            (progn
              (cl-incf done30)
              (cl-incf run)
              (setq best-streak (max best-streak run)))
          (setq run 0)))
      (setq cursor (etaf-agenda--shift cursor 1)))
    (setq cur-streak run)
    ;; 28-day Monday-Sunday aligned 4-week grid ending on this week's Sunday
    (let* ((ws (etaf-agenda--week-start today))
           (grid-start (etaf-agenda--shift ws -21))
           (weeks nil))
      (dotimes (w 4)
        (let ((row nil))
          (dotimes (d 7)
            (let* ((cday (etaf-agenda--shift grid-start (+ (* w 7) d)))
                   (inst (etaf-agenda--instance-of snapshot id cday))
                   (done (equal (and inst (plist-get inst :state)) "done")))
              (push (list :day cday
                          :done done
                          :is-today (equal cday today)
                          :future (> cday today))
                    row)))
          (push (nreverse row) weeks)))
      (let* ((today-inst (etaf-agenda--instance-of snapshot id today))
             (today-done (equal (and today-inst (plist-get today-inst :state)) "done")))
        (list :done-30 done30
              :pct-30 (round (* 100 (/ (float done30) 30.0)))
              :current-streak cur-streak
              :best-streak best-streak
              :today-done today-done
              :today today
              :grid-28 (nreverse weeks))))))

(defun etaf-agenda--inspector-entry (snapshot id &optional day)
  "Return rich display & edit fields for entry ID in SNAPSHOT, or nil."
  (when-let* ((entry (and id (gethash id (plist-get snapshot :entries)))))
    (let ((habit-p (etaf-agenda--habit-p entry)))
      (list :id id
            :title (or (plist-get entry :title) "")
            :body (or (plist-get entry :body) "")
            :kind (or (plist-get entry :kind) "task")
            :status (or (plist-get entry :status) "open")
            :priority (plist-get entry :priority)
            :scheduled (plist-get entry :scheduled)
            :at (plist-get entry :at)
            :end-at (plist-get entry :end_at)
            :deadline (plist-get entry :deadline)
            :estimate (plist-get entry :estimate)
            :recurrence (plist-get entry :recurrence)
            :habit-p habit-p
            :habit-target (plist-get entry :habit_target)
            :habit-detail (when habit-p
                            (etaf-agenda--habit-inspector-detail
                             snapshot entry (or day (etaf-agenda--today))))
            :area (plist-get entry :area)
            :area-name (or (etaf-agenda--container-name snapshot (plist-get entry :area))
                           (etaf-agenda-tr "Inbox"))
            :project (plist-get entry :project)
            :project-name (etaf-agenda--container-name snapshot (plist-get entry :project))
            :stage (plist-get entry :stage)
            :stage-name (etaf-agenda--container-name snapshot (plist-get entry :stage))
            :tags (or (plist-get entry :tags) "")
            :pushes (etaf-agenda--push-count snapshot id)
            :created (let ((cr (plist-get entry :created)))
                       (if (integerp cr)
                           (format-time-string "%m-%d" (seconds-to-time cr))
                         "—"))))))

(defun etaf-agenda--visible-row-ids
    (view day-sections list-groups project-plan habits day-rows &optional trash-rows)
  "Return ordered list of selectable entry IDs for VIEW."
  (pcase view
    ('today (apply #'append
                   (mapcar (lambda (s)
                             (mapcar (lambda (r) (plist-get r :id))
                                     (plist-get s :rows)))
                           day-sections)))
    ('calendar (append (mapcar (lambda (r) (plist-get r :id)) (plist-get day-rows :events))
                       (mapcar (lambda (r) (plist-get r :id)) (plist-get day-rows :tasks))))
    ('list (apply #'append
                  (mapcar (lambda (g)
                            (mapcar (lambda (r) (plist-get r :id))
                                    (plist-get g :rows)))
                          list-groups)))
    ('project (append (apply #'append
                             (mapcar (lambda (s)
                                       (mapcar (lambda (r) (plist-get r :id))
                                               (plist-get s :rows)))
                                     (plist-get project-plan :stages)))
                      (mapcar (lambda (r) (plist-get r :id))
                              (plist-get project-plan :loose))))
    ('habits (mapcar (lambda (h) (plist-get h :id)) habits))
    ('trash (mapcar (lambda (r) (plist-get r :id)) trash-rows))
    (_ nil)))

(defun etaf-agenda--list-stats (snapshot &optional area query)
  "Return scoped stats for the List page right rail filtered by AREA and QUERY."
  (let* ((today (etaf-agenda--today))
         (ws (etaf-agenda--week-start today))
         (we (etaf-agenda--shift ws 6))
         (all 0) (open 0) (done 0) (overdue 0) (week 0) (undated 0)
         (by-area (make-hash-table :test #'equal)))
    (maphash
     (lambda (_id e)
       (when (and (not (equal (plist-get e :status) "dropped"))
                  (not (etaf-agenda--habit-p e))
                  (or (null area) (etaf-agenda--entry-in-area-p e area))
                  (etaf-agenda--entry-matches-query-p snapshot e query))
         (cl-incf all)
         (let ((st (plist-get e :status))
               (sc (plist-get e :scheduled)))
           (if (equal st "done")
               (cl-incf done)
             (cl-incf open)
             (cond ((null sc) (cl-incf undated))
                   ((and (etaf-agenda--task-p e) (< sc today)) (cl-incf overdue))
                   ((<= ws sc we) (cl-incf week)))))
         (let ((aname (or (etaf-agenda--container-name snapshot (plist-get e :area))
                          (etaf-agenda-tr "Inbox"))))
           (puthash aname (1+ (gethash aname by-area 0)) by-area))))
     (plist-get snapshot :entries))
    (list :all all :open open :done done :overdue overdue :week week :undated undated
          :areas (let (pairs)
                   (maphash (lambda (k v) (push (cons k v) pairs)) by-area)
                   (sort pairs (lambda (a b) (> (cdr a) (cdr b))))))))

(defun etaf-agenda--known-tags (snapshot)
  "Return sorted unique tag names present across SNAPSHOT's active entries."
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (maphash
     (lambda (_id e)
       (when-let* ((raw (plist-get e :tags)))
         (dolist (tg (split-string raw "[ \t]+" t))
           (unless (gethash tg seen)
             (puthash tg t seen)
             (push tg out)))))
     (plist-get snapshot :entries))
    (sort out #'string<)))

(defun etaf-agenda--active-containers (snapshot kind &optional parent-id)
  "Return active non-deleted containers of KIND (optionally under PARENT-ID)."
  (sort (seq-filter (lambda (c)
                      (and (equal (plist-get c :kind) kind)
                           (not (etaf-agenda--deleted-p c))
                           (not (equal (plist-get c :status) "archived"))
                           (or (null parent-id) (equal (plist-get c :parent) parent-id))))
                    (plist-get snapshot :containers))
        (lambda (a b) (< (or (plist-get a :sort) 0) (or (plist-get b :sort) 0)))))

(provide 'etaf-agenda-query)
;;; etaf-agenda-query.el ends here
