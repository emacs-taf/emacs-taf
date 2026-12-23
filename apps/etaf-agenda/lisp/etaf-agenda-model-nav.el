;;; etaf-agenda-model-nav.el --- Containers, navigation and selection of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Container CRUD (areas, projects, stages), view/calendar/grouping switching,
;; search debouncing, group expansion, date navigation and row selection for
;; `etaf-agenda'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-date)
(require 'etaf-agenda-store)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)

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
  (when (memq view '(list project))
    (etaf-agenda--ensure-all-done model))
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
  "Toggle visibility of completed tasks on MODEL's List page."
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

(defun etaf-agenda-set-day (model ymd)
  "Display YMD in MODEL and reload its working window."
  (let ((full-year (etaf-agenda--year-mode-p model))
        (inc-done (or (memq (etaf-value (plist-get model :view)) '(list project))
                      (plist-get (etaf-agenda--read model) :all-done-loaded))))
    (etaf-batch
     (etaf-agenda--publish model
                           (etaf-agenda--load (plist-get model :store) ymd
                                              full-year inc-done)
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
  (etaf-agenda-set-day
   model (etaf-agenda--shift-month (etaf-value (plist-get model :day)) (* 12 delta))))

(defun etaf-agenda-show-today (model)
  "Jump MODEL to today's date (and reset Habits cursor to today)."
  (let ((today (etaf-agenda--today)))
    (etaf-agenda-set-day model today)
    (etaf-set-value (plist-get model :selected-habit-day) today)))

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
  "Rename container ID (area, project or stage) to NEW-NAME with undo in MODEL."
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
  "Update project container ID's goal text to GOAL with undo in MODEL."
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

(provide 'etaf-agenda-model-nav)
;;; etaf-agenda-model-nav.el ends here
