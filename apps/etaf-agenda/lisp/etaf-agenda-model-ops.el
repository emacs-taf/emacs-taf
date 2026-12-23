;;; etaf-agenda-model-ops.el --- Entry mutations and state machine of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Entry field mutations, habit check-ins, completion toggles (with recurring
;; spawn/rollback and stale-instance cleanup), context-aware migrations, batch
;; overdue migration and drop/delete/restore/purge actions for `etaf-agenda'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-date)
(require 'etaf-agenda-store)
(require 'etaf-agenda-query)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)

;;; ---------------------------------------------------------------------------
;;; Selection guard & generic field writer
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--require-selected (model)
  "Return MODEL's selected entry id (or auto-select first visible row)."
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

;;; ---------------------------------------------------------------------------
;;; Entry field setters
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-set-title (model id title)
  "Set entry ID's title to trimmed TITLE in MODEL."
  (let ((trimmed (string-trim (or title ""))))
    (if (string-empty-p trimmed)
        (etaf-agenda--notice model (etaf-agenda-tr "Title cannot be empty"))
      (etaf-agenda--update-entry-field model id :title trimmed
                                       (etaf-agenda-tr "Saved title")))))

(defun etaf-agenda-set-body (model id body)
  "Set entry ID's notes body to BODY in MODEL."
  (etaf-agenda--update-entry-field
   model id :body (string-trim-right (or body ""))
   (etaf-agenda-tr "Saved notes")))

(defun etaf-agenda-set-kind (model id kind)
  "Set entry ID's KIND (`task', `event', `note', `question') in MODEL."
  (etaf-agenda--update-entry-field
   model id :kind kind
   (etaf-agenda-tr "Changed type to %s" (etaf-agenda-kind-label kind))))

(defun etaf-agenda-set-status (model id status)
  "Set entry ID's STATUS in MODEL, keeping its scheduled instance in sync."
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
  "Set entry ID's PRIORITY (1, 2, 3 or nil) in MODEL."
  (etaf-agenda--update-entry-field
   model id :priority priority
   (if priority
       (etaf-agenda-tr "Priority set to P%d" priority)
     (etaf-agenda-tr "Cleared priority"))))

(defun etaf-agenda-cycle-priority (model &optional id)
  "Cycle priority of ID (or selected entry) in MODEL through 1 -> 2 -> 3 -> nil."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (entry (gethash id (plist-get (etaf-agenda--read model) :entries)))
         (cur (plist-get entry :priority))
         (next (pcase cur (1 2) (2 3) (3 nil) (_ 1))))
    (etaf-agenda-set-priority model id next)))

(defun etaf-agenda-set-scheduled (model id ymd)
  "Reschedule entry ID in MODEL to YMD (or nil), keeping instances aligned."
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
                            (list (format "%s@%d" id ymd))))
             (updated (etaf-agenda--touch (plist-put (copy-sequence entry) :scheduled ymd)))
             (inst-ops nil)
             (put-insts nil)
             (del-insts nil))
        (etaf-agenda--push-undo model (etaf-agenda-tr "Rescheduled")
                                (list entry)
                                (delq nil (list old-inst new-inst))
                                del-on-undo)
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
                                     (etaf-agenda-tr "Cleared schedule")))))))

(defun etaf-agenda-set-deadline (model id ymd)
  "Set entry ID's deadline to YMD (or nil) in MODEL."
  (etaf-agenda--update-entry-field
   model id :deadline ymd
   (if ymd
       (etaf-agenda-tr "Deadline set to %s" (etaf-agenda--date-label ymd))
     (etaf-agenda-tr "Cleared deadline"))))

(defun etaf-agenda-set-time (model id at end-at)
  "Set entry ID's clock time AT and optional END-AT in MODEL."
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
  "Set entry ID's estimate in MINUTES (or nil) in MODEL."
  (etaf-agenda--update-entry-field
   model id :estimate minutes
   (if minutes
       (etaf-agenda-tr "Estimate set to %s" (etaf-agenda--duration-label minutes))
     (etaf-agenda-tr "Cleared estimate"))))

(defun etaf-agenda-set-area (model id area-id)
  "Assign entry ID in MODEL to AREA-ID (or nil for inbox)."
  (etaf-agenda--update-entry-field
   model id :area area-id
   (etaf-agenda-tr
    "Area set to %s"
    (or (and area-id (etaf-agenda--container-name (etaf-agenda--read model) area-id))
        (etaf-agenda-tr "Inbox")))))

(defun etaf-agenda-set-project-of-entry (model id project-id &optional stage-id)
  "Assign entry ID in MODEL to PROJECT-ID and optional STAGE-ID."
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
  "Set entry ID's tags string to TAGS-STR in MODEL."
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
  "Set habit ID's weekly TARGET (clamped to 1..7) with undo in MODEL."
  (let* ((clamped (max 1 (min 7 (or target 7))))
         (snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries))))
    (unless entry (user-error "%s" (etaf-agenda-tr "Habit does not exist")))
    (etaf-agenda--update-entry-field
     model id :habit_target clamped
     (etaf-agenda-tr "Weekly goal set to %d days/wk" clamped))))

;;; ---------------------------------------------------------------------------
;;; Toggle & habit check-in
;;; ---------------------------------------------------------------------------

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

(defun etaf-agenda--toggle-plan-instances (store snapshot id entry day)
  "Plan instance transitions for toggling non-habit ENTRY with ID on DAY."
  (let* ((sched (plist-get entry :scheduled))
         (inst-day (cond
                    ((etaf-agenda--instance-of snapshot id day) day)
                    ((and sched (>= sched day)) sched)
                    (t day)))
         (instance (etaf-agenda--instance-of snapshot id inst-day))
         (done (etaf-agenda--entry-done-p entry instance))
         (rec (plist-get entry :recurrence))
         (next-rec-day (and (not done) rec
                            (etaf-agenda--next-recurrence-day inst-day rec)))
         (next-inst (and next-rec-day
                         (etaf-agenda--instance-of snapshot id next-rec-day)))
         (rollback-rec-day (and done rec
                                (let ((cand (etaf-agenda--next-recurrence-day inst-day rec)))
                                  (and (equal sched cand) cand))))
         (rollback-inst (and rollback-rec-day
                             (let ((ri (etaf-agenda--instance-of snapshot id rollback-rec-day)))
                               (and ri (equal (plist-get ri :state) "open") ri))))
         (stale-open-insts
          (when (and (not done) (null rec) sched (< sched inst-day))
            (seq-filter (lambda (r)
                          (and (not (equal (plist-get r :day) inst-day))
                               (equal (plist-get r :state) "open")))
                        (etaf-agenda--store-instances-for-entry store id)))))
    (list :inst-day inst-day :instance instance :done done :rec rec
          :sched sched :next-rec-day next-rec-day :next-inst next-inst
          :rollback-rec-day rollback-rec-day :rollback-inst rollback-inst
          :stale-open-insts stale-open-insts)))

(defun etaf-agenda--toggle-regular-entry (model store snapshot id entry day)
  "Toggle non-habit ENTRY with ID on DAY in MODEL using STORE and SNAPSHOT."
  (let* ((plan (etaf-agenda--toggle-plan-instances store snapshot id entry day))
         (inst-day (plist-get plan :inst-day))
         (instance (plist-get plan :instance))
         (done (plist-get plan :done))
         (rec (plist-get plan :rec))
         (sched (plist-get plan :sched))
         (next-rec-day (plist-get plan :next-rec-day))
         (next-inst (plist-get plan :next-inst))
         (rollback-rec-day (plist-get plan :rollback-rec-day))
         (rollback-inst (plist-get plan :rollback-inst))
         (stale-open-insts (plist-get plan :stale-open-insts))
         (next-status (if done "open" "done"))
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
           (updated (plist-put updated :status (if next-rec-day "open" next-status)))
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
              (t (etaf-agenda-tr "Completed")))))))

(defun etaf-agenda-toggle-entry (model &optional id)
  "Toggle completion of ID (or selected row) on any page in MODEL.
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
      (etaf-agenda--toggle-regular-entry model store snapshot id entry day))))

;;; ---------------------------------------------------------------------------
;;; Context-aware migration & batch overdue migration
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--migrate-pull-back (model store snapshot id entry instance day scheduled)
  "Pull previously migrated ENTRY with ID back to DAY in MODEL."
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

(defun etaf-agenda--migrate-overdue (model store snapshot id entry day scheduled)
  "Pull overdue ENTRY with ID forward from SCHEDULED to DAY in MODEL."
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

(defun etaf-agenda--migrate-future (model store snapshot id entry scheduled)
  "Postpone future ENTRY with ID from SCHEDULED to SCHEDULED + 1 in MODEL."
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

(defun etaf-agenda--migrate-to-tomorrow (model store snapshot id entry instance day)
  "Mark ENTRY with ID moved on DAY and schedule it on DAY + 1 in MODEL."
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
                                               (etaf-agenda--date-label target)))))

(defun etaf-agenda-migrate-entry (model &optional id)
  "Context-aware migration of ID (or selected entry) in MODEL.
Handles habits, already-migrated pull-backs, overdue items, future items
and current-day postponements to tomorrow."
  (let* ((id (or id (etaf-agenda--require-selected model)))
         (snapshot (etaf-agenda--read model))
         (store (plist-get model :store))
         (day (etaf-value (plist-get model :day)))
         (entry (gethash id (plist-get snapshot :entries)))
         (instance (etaf-agenda--instance-of snapshot id day))
         (scheduled (plist-get entry :scheduled)))
    (unless entry (user-error "%s" (etaf-agenda-tr "Entry no longer exists")))
    (cond
     ((etaf-agenda--habit-p entry)
      (etaf-agenda--notice
       model (etaf-agenda-tr "Habits cannot be migrated — use h/l and x to check in"))
      nil)
     ((equal (and instance (plist-get instance :state)) "moved")
      (etaf-agenda--migrate-pull-back model store snapshot id entry instance day scheduled))
     ((and scheduled (< scheduled day) (not instance))
      (etaf-agenda--migrate-overdue model store snapshot id entry day scheduled))
     ((and scheduled (> scheduled day) (null instance))
      (etaf-agenda--migrate-future model store snapshot id entry scheduled))
     (t
      (etaf-agenda--migrate-to-tomorrow model store snapshot id entry instance day)))))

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

;;; ---------------------------------------------------------------------------
;;; Drop, delete, restore & purge
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-drop-entry (model &optional id)
  "Drop ID (or selected entry) with undo support in MODEL."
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
  "Soft-delete ID (or selected entry) using `:deleted 1' with undo in MODEL."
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
  "Restore a dropped or soft-deleted entry ID back to active open in MODEL."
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
  "Permanently delete entry ID and its instances from SQLite in MODEL."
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

(provide 'etaf-agenda-model-ops)
;;; etaf-agenda-model-ops.el ends here
