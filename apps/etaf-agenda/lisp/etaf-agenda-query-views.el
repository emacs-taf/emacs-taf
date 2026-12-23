;;; etaf-agenda-query-views.el --- Project, habit, review and sidebar queries -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Read-only view projections for Projects, Habits, Monthly Review, Sidebar,
;; Trash, Inspector and List statistics in `etaf-agenda'.

;;; Code:
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-date)
(require 'etaf-agenda-query)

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
    (let ((stage-plans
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

(defun etaf-agenda--review-collect-daily (first stop per-day active-days-tbl)
  "Collect daily completion counts, streaks and blank days from FIRST to STOP."
  (let ((daily nil) (blank nil)
        (longest-streak 0) (cur-streak 0) (active-done-days 0))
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
    (list :daily (nreverse daily)
          :blank (nreverse blank)
          :longest-streak longest-streak
          :active-days active-done-days)))

(defun etaf-agenda--review (snapshot day habits &optional area)
  "Compute monthly review metrics for DAY's month scoped to AREA."
  (let* ((month (/ day 100))
         (first (+ (* month 100) 1))
         (last (etaf-agenda--last-day-of-month first))
         (stop (min last (etaf-agenda--today)))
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
              (let* ((eid (plist-get entry :id))
                     (cur (gethash eid moved)))
                (puthash eid (cons (or (plist-get entry :title) "")
                                   (1+ (or (cdr cur) 0)))
                         moved)))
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
    (let* ((streak-info (etaf-agenda--review-collect-daily
                         first stop per-day active-days-tbl))
           (hstats (etaf-agenda--habit-stats habits day))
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
            :longest-streak (plist-get streak-info :longest-streak)
            :active-days (plist-get streak-info :active-days)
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
            :daily (plist-get streak-info :daily)
            :first-weekday (let ((dow (etaf-agenda--weekday-of first)))
                             (if (= dow 0) 6 (1- dow)))
            :blank (plist-get streak-info :blank)))))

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

(defun etaf-agenda--colorize-sidebar-items (items)
  "Sort sidebar ITEMS by `:sort' and attach cyclic `:color-role'."
  (cl-loop for item in (sort items (lambda (a b) (< (plist-get a :sort) (plist-get b :sort))))
           for i from 0
           collect (plist-put (copy-sequence item) :color-role
                              (nth (mod i (length etaf-agenda-area-color-roles))
                                   etaf-agenda-area-color-roles))))

(defun etaf-agenda-sidebar-rows (snapshot)
  "Return sidebar rows, archived containers and trash count for SNAPSHOT."
  (let ((areas nil) (projects nil)
        (archived-areas nil) (archived-projects nil)
        (total 0) (inbox 0) (trash-count 0)
        (entries (plist-get snapshot :entries)))
    (maphash (lambda (_id entry)
               (if (equal (plist-get entry :status) "dropped")
                   (cl-incf trash-count)
                 (unless (etaf-agenda--habit-p entry)
                   (cl-incf total)
                   (unless (plist-get entry :area) (cl-incf inbox)))))
             entries)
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
                     entries)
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
                     entries)
            (let ((item (list :id cid :title cname :goal (or (plist-get c :goal) "")
                              :parent (plist-get c :parent)
                              :done pdone :total ptot :sort sort-key :archived archived)))
              (if archived (push item archived-projects) (push item projects))))))))
    (list :total total
          :inbox inbox
          :trash-count trash-count
          :areas (etaf-agenda--colorize-sidebar-items areas)
          :projects (etaf-agenda--colorize-sidebar-items projects)
          :archived-areas (sort archived-areas (lambda (a b) (< (plist-get a :sort) (plist-get b :sort))))
          :archived-projects (sort archived-projects (lambda (a b) (< (plist-get a :sort) (plist-get b :sort)))))))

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

(provide 'etaf-agenda-query-views)
;;; etaf-agenda-query-views.el ends here
