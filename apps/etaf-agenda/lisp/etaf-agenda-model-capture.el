;;; etaf-agenda-model-capture.el --- Capture, editing and inspector state of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Entry capture (in-place and standalone), draft lifecycle, inline title
;; editing, right-rail inspector state and layered Escape dismissal for
;; `etaf-agenda'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-store)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-model-ops)

;;; ---------------------------------------------------------------------------
;;; Draft property resolution helpers
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--draft-prop-or (dprops key fallback)
  "Return DPROPS override for KEY (nil for `:none'), or FALLBACK."
  (if (plist-member dprops key)
      (let ((v (plist-get dprops key)))
        (unless (eq v :none) v))
    fallback))

(defun etaf-agenda--resolve-container-label (snapshot val &optional allow-inbox)
  "Return display label for container VAL in SNAPSHOT, or nil when unset."
  (cond
   ((or (null val) (eq val :none) (and allow-inbox (eq val 'inbox))) nil)
   ((etaf-agenda--container-of snapshot val)
    (etaf-agenda--container-name snapshot val))
   ((stringp val) val)))

(defun etaf-agenda--capture-resolve-area (model snapshot dprops fields context)
  "Resolve or create the area id for a capture operation in MODEL."
  (cond
   ((plist-member dprops :area)
    (let ((v (plist-get dprops :area)))
      (cond ((or (null v) (eq v 'inbox) (eq v :none)) nil)
            ((etaf-agenda--container-of snapshot v) v)
            ((stringp v) (etaf-agenda-ensure-container model "area" v)))))
   ((plist-get fields :container)
    (etaf-agenda-ensure-container model "area" (plist-get fields :container)))
   ((plist-get context :area))
   (t (let ((cur (etaf-value (plist-get model :area))))
        (and (stringp cur) cur)))))

(defun etaf-agenda--capture-resolve-project (model snapshot dprops fields context area-id)
  "Resolve or create the project id for a capture operation in MODEL."
  (cond
   ((plist-member dprops :project)
    (let ((v (plist-get dprops :project)))
      (cond ((or (null v) (eq v :none)) nil)
            ((etaf-agenda--container-of snapshot v) v)
            ((stringp v) (etaf-agenda-ensure-container model "project" v area-id)))))
   ((plist-get fields :project)
    (etaf-agenda-ensure-container model "project" (plist-get fields :project) area-id))
   ((plist-get context :project))))

;;; ---------------------------------------------------------------------------
;;; Capture & drafting
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-set-draft-prop (model key value)
  "Set structured override KEY to VALUE on MODEL's active capture draft."
  (let ((cur (copy-sequence (etaf-value (plist-get model :draft-props)))))
    (etaf-set-value (plist-get model :draft-props)
                    (plist-put cur key value))))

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
         (habit (etaf-agenda--draft-prop-or
                 dprops :habit (or (plist-get parsed :habit)
                                   (when (eq target 'habits) 7))))
         (kind (cond
                ((plist-member dprops :kind) (plist-get dprops :kind))
                ((plist-get parsed :kind))
                ((eq target 'events) "event")
                ((eq target 'notes) "note")
                (t "task")))
         (date (unless habit
                 (etaf-agenda--draft-prop-or
                  dprops :date (or (plist-get parsed :date) base-day))))
         (at (etaf-agenda--draft-prop-or dprops :at (plist-get parsed :at)))
         (end (if (plist-member dprops :at)
                  (let ((v (plist-get dprops :end))) (unless (eq v :none) v))
                (plist-get parsed :end)))
         (prio (etaf-agenda--draft-prop-or dprops :priority (plist-get parsed :priority)))
         (area-val (cond
                    ((plist-member dprops :area) (plist-get dprops :area))
                    ((plist-get parsed :container))
                    ((plist-get ctx :area))
                    (t (let ((cur (etaf-untracked (etaf-value (plist-get model :area)))))
                         (and (stringp cur) cur)))))
         (proj-val (cond
                    ((plist-member dprops :project) (plist-get dprops :project))
                    ((plist-get parsed :project))
                    ((plist-get ctx :project))))
         (stage-val (etaf-agenda--draft-prop-or dprops :stage (plist-get ctx :stage)))
         (tags (unless (eq (plist-get dprops :tags) :none)
                 (cl-remove-duplicates
                  (append (plist-get parsed :tags) (plist-get dprops :tags))
                  :test #'equal :from-end t)))
         (rec (etaf-agenda--draft-prop-or dprops :recurrence (plist-get parsed :recurrence)))
         (dl (etaf-agenda--draft-prop-or dprops :deadline (plist-get parsed :deadline)))
         (est (etaf-agenda--draft-prop-or dprops :estimate (plist-get parsed :estimate))))
    (list :title (or (plist-get parsed :title) (string-trim raw))
          :habit habit :kind kind :date date :at at :end end :priority prio
          :area area-val
          :area-name (etaf-agenda--resolve-container-label snapshot area-val t)
          :project proj-val
          :project-name (etaf-agenda--resolve-container-label snapshot proj-val)
          :stage stage-val
          :stage-name (and stage-val (etaf-agenda--container-name snapshot stage-val))
          :tags tags :recurrence rec :deadline dl :estimate est)))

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

(defun etaf-agenda--capture (model text &optional default-kind context)
  "Create a new entry from TEXT and optional `:draft-props' in MODEL.
CONTEXT is an optional plist with `:target', `:area', `:project', `:stage',
`:day', `:draft-props'.  Pushes an undo record so `u' removes captures cleanly."
  (let* ((snapshot (etaf-agenda--read model))
         (default-day (or (plist-get context :day) (etaf-value (plist-get model :day))))
         (dprops (plist-get context :draft-props))
         (fields (etaf-agenda-parse text default-day))
         (habit (etaf-agenda--draft-prop-or
                 dprops :habit (or (plist-get fields :habit)
                                   (when (eq (plist-get context :target) 'habits) 7))))
         (day (if habit default-day
                (etaf-agenda--draft-prop-or
                 dprops :date (or (plist-get fields :date) default-day))))
         (id (etaf-agenda--unique-id "ent-"))
         (now (time-convert nil 'integer))
         (area-id (etaf-agenda--capture-resolve-area model snapshot dprops fields context))
         (proj-id (etaf-agenda--capture-resolve-project
                   model snapshot dprops fields context area-id))
         (stage-id (etaf-agenda--draft-prop-or dprops :stage (plist-get context :stage)))
         (kind (or (and (plist-member dprops :kind) (plist-get dprops :kind))
                   (plist-get fields :kind) default-kind "task"))
         (tag-list (if (eq (plist-get dprops :tags) :none)
                       (plist-get fields :tags)
                     (cl-remove-duplicates
                      (append (plist-get fields :tags) (plist-get dprops :tags))
                      :test #'equal :from-end t)))
         (clean-title (let ((pt (string-trim (or (plist-get fields :title) ""))))
                        (if (string-empty-p pt) (string-trim text) pt)))
         (entry (list :id id :kind kind :status "open" :title clean-title :body ""
                      :priority (etaf-agenda--draft-prop-or
                                 dprops :priority (plist-get fields :priority))
                      :scheduled (and (not habit) day)
                      :at (etaf-agenda--draft-prop-or dprops :at (plist-get fields :at))
                      :end_at (if (plist-member dprops :at)
                                  (let ((v (plist-get dprops :end)))
                                    (unless (eq v :none) v))
                                (plist-get fields :end))
                      :deadline (etaf-agenda--draft-prop-or
                                 dprops :deadline (plist-get fields :deadline))
                      :estimate (etaf-agenda--draft-prop-or
                                 dprops :estimate (plist-get fields :estimate))
                      :recurrence (etaf-agenda--draft-prop-or
                                   dprops :recurrence (plist-get fields :recurrence))
                      :area area-id :project proj-id :stage stage-id
                      :deleted 0 :habit_target habit
                      :tags (and tag-list (string-join tag-list " "))
                      :created now :updated now))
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
  "Capture natural-language TEXT directly into SQLite FILE when closed."
  (let* ((model (etaf-agenda--make-model file)))
    (unwind-protect
        (etaf-agenda--capture model text "task")
      (etaf-agenda--release model))))

(defun etaf-agenda-begin-draft (model &optional target stage-id)
  "Open an in-place capture row appropriate for MODEL's current page.
Optional TARGET and STAGE-ID seed the draft context."
  (let* ((view (etaf-value (plist-get model :view)))
         (ctx (pcase view
                ('habits (list :target 'habits))
                ('project (list :target 'project
                                :project (or (etaf-value (plist-get model :project))
                                             (plist-get (car (plist-get
                                                              (etaf-agenda-sidebar-rows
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
  "Submit MODEL's in-place capture draft (or TEXT-OVERRIDE) and close row."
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
;;; Inline title editing, Inspector & layered dismissal
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-begin-edit (model &optional id)
  "Start in-place title editing for ID (or selected entry) in MODEL."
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
  "Open the interactive Inspector in the right rail for ID in MODEL."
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
  "Save TEXT as the open Inspector entry's notes body in MODEL."
  (let ((id (etaf-value (plist-get model :inspector))))
    (etaf-set-value (plist-get model :inspector-body-editing) nil)
    (when id
      (etaf-agenda-set-body model id text))))

(defun etaf-agenda-dismiss (model)
  "Dismiss one transient layer on Escape in MODEL.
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

(provide 'etaf-agenda-model-capture)
;;; etaf-agenda-model-capture.el ends here
