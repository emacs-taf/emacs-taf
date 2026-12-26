;;; etaf-agenda-prompts.el --- Interactive pickers and draft CAPF of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Buffer/runtime lookup helpers, interactive minibuffer property pickers
;; (dates, times, estimates, recurrence, areas, projects, tags, scope,
;; language, theme, container management) and Smart Capture draft pickers
;; and completion-at-point for `etaf-agenda'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-model-ops)
(require 'etaf-agenda-model-capture)
(require 'etaf-agenda-model-draft)

(defcustom etaf-agenda-buffer-name "*Agenda*"
  "Buffer name of the mounted agenda application."
  :type 'string
  :group 'etaf-agenda)

;;; ---------------------------------------------------------------------------
;;; Buffer, runtime & focus helpers
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--maybe-current (&optional buffer)
  "Return the agenda model for BUFFER (default current buffer), or nil."
  (let ((state (etaf-app-state buffer)))
    (and (listp state) (plist-get state :store) state)))

(defun etaf-agenda--current (&optional model)
  "Return MODEL, buffer-local agenda model, or open `*Agenda*' model."
  (or model
      (etaf-agenda--maybe-current)
      (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name)))
        (etaf-agenda--maybe-current buf))
      (user-error "%s" (etaf-agenda-tr "Current buffer is not an agenda"))))

(defun etaf-agenda--runtime ()
  "Return the ETAF runtime of the current buffer (or `*Agenda*'), or nil."
  (or (etaf-runtime-for-buffer (current-buffer))
      (when-let* ((buf (get-buffer etaf-agenda-buffer-name)))
        (etaf-runtime-for-buffer buf))))

(defun etaf-agenda--focused-ref-name (&optional rt)
  "Return the symbol name of the focused host ref in RT, or nil when unnamed."
  (let ((ref (and (or rt (setq rt (etaf-agenda--runtime)))
                  (etaf-focused-host-ref rt))))
    (and (symbolp ref) (symbol-name ref))))

(defun etaf-agenda--reveal-row (id)
  "Scroll the main pane so row ID stays visible and sync focus into main."
  (when-let* ((id id)
              (rt (etaf-agenda--runtime))
              (ref (intern (concat "agenda-row-" id))))
    (condition-case nil
        (etaf-scroll-into-view rt ref)
      ((etaf-event-error etaf-runtime-error) nil))
    (let ((sname (etaf-agenda--focused-ref-name rt)))
      (unless (and sname (string-prefix-p "agenda-row-" sname))
        (condition-case nil
            (etaf-focus rt ref)
          ((etaf-event-error etaf-runtime-error) nil))))))

(defun etaf-agenda--focused-sidebar-container ()
  "Return (KIND . CONTAINER-ID) when focus sits on a sidebar area or project."
  (when-let* ((sname (etaf-agenda--focused-ref-name)))
    (cond
     ((string-prefix-p "agenda-nav-area-" sname)
      (cons 'area (substring sname (length "agenda-nav-area-"))))
     ((string-prefix-p "agenda-nav-proj-" sname)
      (cons 'project (substring sname (length "agenda-nav-proj-")))))))

;;; ---------------------------------------------------------------------------
;;; Interactive property pickers (used by Inspector clicks & commands)
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--recurrence-choice-alist ()
  "Return localized `(DISPLAY . TOKEN)' pairs for recurrence pickers."
  (list (cons (etaf-agenda-tr "No repeat") nil)
        (cons (etaf-agenda-tr "Daily") "daily")
        (cons (etaf-agenda-tr "Weekdays") "weekdays")
        (cons (etaf-agenda-tr "Weekly") "weekly")
        (cons (etaf-agenda-tr "Monthly") "monthly")))

(defun etaf-agenda--prompt-date (model prompt &optional allow-clear)
  "Read a date string with PROMPT relative to MODEL's day; return YYYYMMDD."
  (let* ((day (etaf-value (plist-get model :day)))
         (clear-lbl (etaf-agenda-tr "Clear date"))
         (choices (append (list (etaf-agenda-tr "Today")
                                (etaf-agenda-tr "Tomorrow")
                                (etaf-agenda-tr "Day after tomorrow")
                                (etaf-agenda-tr "Next Monday"))
                          (when allow-clear (list clear-lbl))))
         (input (string-trim (completing-read prompt choices nil nil))))
    (cond
     ((or (string-empty-p input) (equal input clear-lbl) (equal input "清除日期")) nil)
     ((equal input (etaf-agenda-tr "Today")) day)
     ((equal input (etaf-agenda-tr "Tomorrow")) (etaf-agenda--shift day 1))
     ((equal input (etaf-agenda-tr "Day after tomorrow")) (etaf-agenda--shift day 2))
     ((equal input (etaf-agenda-tr "Next Monday")) (etaf-agenda--next-weekday day 1 t))
     ((etaf-agenda--parse-date-token input day))
     (t (user-error "%s" (etaf-agenda-tr
                          "Cannot parse date \"%s\" (try tomorrow / fri / YYYY-MM-DD)"
                          input))))))

(defun etaf-agenda--pick-scheduled (model id)
  "Prompt for a new scheduled date for entry ID in MODEL."
  (let ((ymd (etaf-agenda--prompt-date
              model (etaf-agenda-tr "Scheduled date (e.g. tomorrow / fri / 2026-11-25): ") t)))
    (etaf-agenda-set-scheduled model id ymd)))

(defun etaf-agenda--pick-deadline (model id)
  "Prompt for a new deadline date for entry ID in MODEL."
  (let ((ymd (etaf-agenda--prompt-date
              model (etaf-agenda-tr "Deadline (empty or Clear date): ") t)))
    (etaf-agenda-set-deadline model id ymd)))

(defun etaf-agenda--pick-time (model id)
  "Prompt for a clock time or range for entry ID in MODEL."
  (let* ((raw (string-trim
               (read-string
                (etaf-agenda-tr "Time slot (e.g. 14:30 or 14:30-15:30, empty to clear): ")))))
    (if (string-empty-p raw)
        (etaf-agenda-set-time model id nil nil)
      (let* ((parsed (etaf-agenda--parse-time raw))
             (at (nth 0 parsed))
             (end (nth 1 parsed)))
        (unless at
          (user-error "%s" (etaf-agenda-tr "Invalid time; use HH:MM or HH:MM-HH:MM")))
        (etaf-agenda-set-time model id at end)))))

(defun etaf-agenda--pick-estimate (model id)
  "Prompt for estimated duration for entry ID in MODEL."
  (let* ((clr (etaf-agenda-tr "Clear"))
         (choice (string-trim
                  (completing-read
                   (etaf-agenda-tr "Estimate (minutes or 30m / 1.5h, empty to clear): ")
                   (list "15m" "30m" "45m" "1h" "1.5h" "2h" clr) nil nil))))
    (cond
     ((or (string-empty-p choice) (equal choice clr) (equal choice "清除"))
      (etaf-agenda-set-estimate model id nil))
     ((string-match-p "\\`[0-9]+\\'" choice)
      (etaf-agenda-set-estimate model id (string-to-number choice)))
     ((etaf-agenda--parse-estimate (concat "~" choice))
      (etaf-agenda-set-estimate model id (etaf-agenda--parse-estimate (concat "~" choice))))
     (t (user-error "%s" (etaf-agenda-tr "Cannot parse duration \"%s\"" choice))))))

(defun etaf-agenda--pick-recurrence (model id)
  "Prompt for a recurrence rule for entry ID in MODEL."
  (let* ((alist (etaf-agenda--recurrence-choice-alist))
         (pick (completing-read (etaf-agenda-tr "Repeat rule: ")
                                (mapcar #'car alist) nil t))
         (val (or (cdr (assoc pick alist))
                  (cdr (assoc (downcase pick) etaf-agenda--recurrence-words)))))
    (etaf-agenda-set-recurrence model id val)))

(defun etaf-agenda--pick-area (model id)
  "Prompt for an area for entry ID in MODEL (supports creating a new area)."
  (let* ((sb (etaf-agenda-sidebar-rows (etaf-agenda--read model)))
         (areas (plist-get sb :areas))
         (inbox-opt (etaf-agenda-tr "Inbox"))
         (add-opt (etaf-agenda-tr "+ New area..."))
         (choices (append (list inbox-opt)
                          (mapcar (lambda (a) (plist-get a :title)) areas)
                          (list add-opt)))
         (pick (completing-read (etaf-agenda-tr "Area: ") choices nil t)))
    (cond
     ((or (equal pick inbox-opt) (equal pick "收件箱"))
      (etaf-agenda-set-area model id nil))
     ((equal pick add-opt)
      (let* ((name (read-string (etaf-agenda-tr "New area name: ")))
             (aid (etaf-agenda-create-area model name)))
        (etaf-agenda-set-area model id aid)))
     (t
      (when-let* ((row (seq-find (lambda (a) (equal (plist-get a :title) pick)) areas)))
        (etaf-agenda-set-area model id (plist-get row :id)))))))

(defun etaf-agenda--pick-stage-for-project (snapshot pid)
  "Prompt for a stage id inside project PID from SNAPSHOT, or nil."
  (when-let* ((stages (etaf-agenda--active-containers snapshot "stage" pid)))
    (let ((sp (completing-read
               (etaf-agenda-tr "Stage: ")
               (cons (etaf-agenda-tr "Unstaged")
                     (mapcar (lambda (s) (plist-get s :name)) stages))
               nil t)))
      (plist-get (seq-find (lambda (s) (equal (plist-get s :name) sp)) stages) :id))))

(defun etaf-agenda--pick-project (model id)
  "Prompt for a project (and optional stage) for entry ID in MODEL."
  (let* ((snapshot (etaf-agenda--read model))
         (sb (etaf-agenda-sidebar-rows snapshot))
         (projects (plist-get sb :projects))
         (none-opt (etaf-agenda-tr "None (no project)"))
         (add-opt (etaf-agenda-tr "+ New project..."))
         (choices (append (list none-opt)
                          (mapcar (lambda (p) (plist-get p :title)) projects)
                          (list add-opt)))
         (pick (completing-read (etaf-agenda-tr "Project: ") choices nil t)))
    (cond
     ((or (equal pick none-opt) (equal pick "无项目"))
      (etaf-agenda-set-project-of-entry model id nil nil))
     ((equal pick add-opt)
      (let* ((name (read-string (etaf-agenda-tr "New project name: ")))
             (pid (etaf-agenda-create-project model name)))
        (etaf-agenda-set-project-of-entry model id pid nil)))
     (t
      (when-let* ((pr (seq-find (lambda (p) (equal (plist-get p :title) pick)) projects))
                  (pid (plist-get pr :id)))
        (etaf-agenda-set-project-of-entry
         model id pid (etaf-agenda--pick-stage-for-project snapshot pid)))))))

(defun etaf-agenda--pick-tags (model id)
  "Prompt for tags for entry ID in MODEL."
  (let* ((snapshot (etaf-agenda--read model))
         (entry (gethash id (plist-get snapshot :entries)))
         (known (etaf-agenda--known-tags snapshot))
         (initial (or (plist-get entry :tags) ""))
         (input (if known
                    (string-join
                     (completing-read-multiple
                      (etaf-agenda-tr "Tags (comma-separated, TAB completes): ")
                      known nil nil
                      (replace-regexp-in-string "[ \t]+" "," initial))
                     " ")
                  (read-string
                   (etaf-agenda-tr "Tags (space-separated, empty to clear): ")
                   initial))))
    (etaf-agenda-set-tags model id input)))

;;; ---------------------------------------------------------------------------
;;; Scope, container, language & theme prompts
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--pick-language (model)
  "Prompt to switch `etaf-agenda-language' across built-in major languages."
  (let* ((items (mapcar (lambda (p) (cons (format "%s (%s)" (cdr p) (car p)) (car p)))
                        etaf-agenda-supported-languages))
         (pick (completing-read "Language: " (mapcar #'car items) nil t))
         (code (cdr (assoc pick items))))
    (when code
      (etaf-agenda-set-language model code))))

(defun etaf-agenda--pick-theme (model)
  "Prompt via unified `etaf-select-theme' to switch app or global theme."
  (etaf-select-theme 'etaf-agenda)
  (when-let* ((tref (plist-get model :theme)))
    (etaf-set-value tref (etaf-agenda-resolved-theme-pair)))
  (let* ((pal (etaf-agenda-palette))
         (fid (plist-get pal :family))
         (fmeta (cdr (assq fid (etaf-theme-families))))
         (flbl (etaf-agenda-tr (or (plist-get fmeta :label) (symbol-name fid))))
         (mlbl (etaf-agenda-tr
                (if (eq (plist-get pal :effective-mode) 'dark) "Dark" "Light"))))
    (etaf-agenda--notice model (etaf-agenda-tr "Theme: %s · %s" flbl mlbl))))

(defun etaf-agenda--pick-scope (model)
  "Prompt to switch area/project perspective or open Trash in MODEL."
  (let* ((sb (etaf-agenda-sidebar-rows (etaf-agenda--read model)))
         (areas (plist-get sb :areas))
         (projects (plist-get sb :projects))
         (all-lbl (etaf-agenda-tr "All"))
         (inbox-lbl (etaf-agenda-tr "Inbox"))
         (trash-lbl (etaf-agenda-tr "Trash"))
         (area-map (mapcar (lambda (a)
                             (cons (etaf-agenda-tr "Area: %s" (plist-get a :title))
                                   (plist-get a :id)))
                           areas))
         (proj-map (mapcar (lambda (p)
                             (cons (etaf-agenda-tr "Project: %s" (plist-get p :title))
                                   (plist-get p :id)))
                           projects))
         (choices (append (list all-lbl inbox-lbl)
                          (mapcar #'car area-map)
                          (mapcar #'car proj-map)
                          (list trash-lbl)))
         (pick (completing-read (etaf-agenda-tr "Switch scope: ") choices nil t)))
    (cond
     ((equal pick all-lbl) (etaf-agenda-select-area model 'all))
     ((equal pick inbox-lbl) (etaf-agenda-select-area model 'inbox))
     ((equal pick trash-lbl) (etaf-agenda-set-view model 'trash))
     ((assoc pick area-map) (etaf-agenda-select-area model (cdr (assoc pick area-map))))
     ((assoc pick proj-map) (etaf-agenda-set-project model (cdr (assoc pick proj-map)))))))

(defun etaf-agenda--prompt-new-area (model)
  "Prompt for a new area name and create it in MODEL."
  (let ((name (string-trim (read-string (etaf-agenda-tr "New area name: ")))))
    (unless (string-empty-p name)
      (etaf-agenda-create-area model name))))

(defun etaf-agenda--prompt-new-project (model)
  "Prompt for a new project name and optional goal, then create it in MODEL."
  (let ((name (string-trim (read-string (etaf-agenda-tr "New project name: ")))))
    (unless (string-empty-p name)
      (let* ((goal (string-trim (read-string (etaf-agenda-tr "Project goal (optional): "))))
             (cur-area (etaf-value (plist-get model :area)))
             (area-id (and (stringp cur-area) cur-area)))
        (etaf-agenda-create-project model name area-id
                                    (unless (string-empty-p goal) goal))))))

(defun etaf-agenda--prompt-new-stage (model &optional project-id)
  "Prompt for a new stage name in PROJECT-ID (or MODEL's active project)."
  (let* ((plan (etaf-agenda-plan model t))
         (pid (or project-id (plist-get plan :project))))
    (unless pid (user-error "%s" (etaf-agenda-tr "Select or create a project first")))
    (let ((name (string-trim (read-string (etaf-agenda-tr "New stage name: ")))))
      (unless (string-empty-p name)
        (etaf-agenda-create-stage model pid name)))))

(defun etaf-agenda--prompt-rename-container (model id)
  "Prompt for a new name for area/project/stage ID in MODEL."
  (let* ((orig (etaf-agenda--container-of (etaf-agenda--read model) id))
         (cur (or (and orig (plist-get orig :name)) ""))
         (name (string-trim (read-string (etaf-agenda-tr "Rename to: ") cur))))
    (unless (or (string-empty-p name) (equal name cur))
      (etaf-agenda-rename-container model id name))))

(defun etaf-agenda--prompt-edit-project (model id)
  "Prompt to edit project ID's name and goal in MODEL."
  (let* ((orig (etaf-agenda--container-of (etaf-agenda--read model) id))
         (cur-name (or (and orig (plist-get orig :name)) ""))
         (cur-goal (or (and orig (plist-get orig :goal)) ""))
         (name (string-trim (read-string (etaf-agenda-tr "Project name: ") cur-name))))
    (when (and (not (string-empty-p name)) (not (equal name cur-name)))
      (etaf-agenda-rename-container model id name))
    (let ((goal (string-trim
                 (read-string (etaf-agenda-tr "Project goal (empty to clear): ") cur-goal))))
      (unless (equal goal cur-goal)
        (etaf-agenda-set-container-goal model id goal)))))

(defun etaf-agenda--prompt-delete-container (model id)
  "Confirm and soft-delete area/project/stage ID in MODEL."
  (when-let* ((orig (etaf-agenda--container-of (etaf-agenda--read model) id))
              (name (plist-get orig :name)))
    (when (yes-or-no-p
           (etaf-agenda-tr "Delete \"%s\"? (Linked items stay safe in Inbox) " name))
      (etaf-agenda-delete-container model id))))

;;; ---------------------------------------------------------------------------
;;; Smart Capture draft focus, pickers & CAPF
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--chip-ref (chip)
  "Return the Host reference symbol for capture attribute CHIP."
  (intern (format "etaf-agenda-chip-%s" chip)))

(defun etaf-agenda--refocus-draft ()
  "Return keyboard focus into the active inline capture text input."
  (when-let* ((rt (etaf-agenda--runtime)))
    (unless (etaf-text-input-active-p rt)
      (condition-case nil
          (etaf-text-input-begin rt 'etaf-agenda-draft)
        (etaf-event-error nil)))))

(defun etaf-agenda--draft-enter-title (model)
  "Clear chip focus and re-enter MODEL's inline title input."
  (etaf-set-value (plist-get model :draft-chip) nil)
  (etaf-agenda--refocus-draft))

(defun etaf-agenda--focus-draft-chip (model chip &optional col-override)
  "Move keyboard focus onto 2D attribute row CHIP (or `'trigger') in MODEL."
  (when-let* ((rt (etaf-agenda--runtime)))
    (let ((flag (plist-get model :draft-picking)))
      (when flag (setcar flag t))
      (unwind-protect
          (when (etaf-text-input-active-p rt)
            (etaf-text-input-end 'blur))
        (when flag (setcar flag nil))))
    (let ((col (if (eq chip 'trigger)
                   (or col-override 0)
                 (or col-override (etaf-agenda-draft-selected-col model chip)))))
      (setq-local cursor-type nil)
      (etaf-batch
       (etaf-set-value (plist-get model :draft-chip) chip)
       (etaf-set-value (plist-get model :draft-match-idx) col)))
    (unless (eq chip 'trigger)
      (condition-case nil
          (etaf-focus rt (etaf-agenda--chip-ref chip))
        ((etaf-event-error etaf-runtime-error) nil)))))

(defun etaf-agenda--with-draft-picker (model fn &optional keep-chip)
  "Run picker FN while protecting MODEL's inline draft from blur cancellation.
When KEEP-CHIP is non-nil, keep keyboard focus on that chip afterwards."
  (let ((flag (plist-get model :draft-picking)))
    (when flag (setcar flag t))
    (unwind-protect
        (condition-case nil
            (etaf-call-with-input fn)
          (quit nil))
      (when flag (setcar flag nil))
      (when (etaf-value (plist-get model :drafting))
        (if keep-chip
            (etaf-agenda--focus-draft-chip model keep-chip)
          (etaf-agenda--draft-enter-title model))))))

(defun etaf-agenda--draft-cycle-kind (model)
  "Cycle capture draft kind (or habit target) in MODEL and keep typing."
  (etaf-agenda-cycle-draft-kind model)
  (etaf-agenda--refocus-draft))

(defun etaf-agenda--draft-cycle-priority (model)
  "Cycle capture draft priority in MODEL and keep typing."
  (etaf-agenda-cycle-draft-priority model)
  (etaf-agenda--refocus-draft))

(defun etaf-agenda--draft-pick-date (model)
  "Pick scheduled date (or clear date) for MODEL's capture draft."
  (etaf-agenda--with-draft-picker
   model
   (lambda ()
     (let* ((day (etaf-value (plist-get model :day)))
            (no-date (etaf-agenda-tr "No date"))
            (choices (list (etaf-agenda-tr "Today")
                           (etaf-agenda-tr "Tomorrow")
                           (etaf-agenda-tr "Day after tomorrow")
                           (etaf-agenda-tr "Friday")
                           (etaf-agenda-tr "Next Monday")
                           no-date))
            (input (string-trim
                    (completing-read
                     (etaf-agenda-tr "Scheduled date (tomorrow / fri / YYYY-MM-DD / No date): ")
                     choices nil nil))))
       (cond
        ((or (string-empty-p input) (equal input no-date) (equal input "无日期"))
         (etaf-agenda-set-draft-prop model :date :none))
        ((equal input (etaf-agenda-tr "Today"))
         (etaf-agenda-set-draft-prop model :date day))
        ((equal input (etaf-agenda-tr "Tomorrow"))
         (etaf-agenda-set-draft-prop model :date (etaf-agenda--shift day 1)))
        ((equal input (etaf-agenda-tr "Day after tomorrow"))
         (etaf-agenda-set-draft-prop model :date (etaf-agenda--shift day 2)))
        ((equal input (etaf-agenda-tr "Friday"))
         (etaf-agenda-set-draft-prop model :date (etaf-agenda--next-weekday day 5 nil)))
        ((equal input (etaf-agenda-tr "Next Monday"))
         (etaf-agenda-set-draft-prop model :date (etaf-agenda--next-weekday day 1 t)))
        ((etaf-agenda--parse-date-token input day)
         (etaf-agenda-set-draft-prop model :date (etaf-agenda--parse-date-token input day)))
        (t (user-error "%s" (etaf-agenda-tr "Cannot parse date \"%s\"" input))))))))

(defun etaf-agenda--draft-pick-time (model)
  "Pick clock time or range for MODEL's capture draft."
  (etaf-agenda--with-draft-picker
   model
   (lambda ()
     (let ((raw (string-trim
                 (read-string
                  (etaf-agenda-tr "Time slot (e.g. 14:30 or 14:30-15:30, empty to clear): ")))))
       (if (string-empty-p raw)
           (progn
             (etaf-agenda-set-draft-prop model :at :none)
             (etaf-agenda-set-draft-prop model :end :none))
         (let* ((parsed (etaf-agenda--parse-time raw))
                (at (nth 0 parsed))
                (end (nth 1 parsed)))
           (unless at
             (user-error "%s" (etaf-agenda-tr "Invalid time; use HH:MM or HH:MM-HH:MM")))
           (etaf-agenda-set-draft-prop model :at at)
           (etaf-agenda-set-draft-prop model :end end)))))))

(defun etaf-agenda--draft-pick-area (model)
  "Pick or create an area for MODEL's capture draft."
  (etaf-agenda--with-draft-picker
   model
   (lambda ()
     (let* ((sb (etaf-agenda-sidebar-rows (etaf-agenda--read model)))
            (areas (plist-get sb :areas))
            (inbox-opt (etaf-agenda-tr "Inbox"))
            (add-opt (etaf-agenda-tr "+ New area..."))
            (choices (append (list inbox-opt)
                             (mapcar (lambda (a) (plist-get a :title)) areas)
                             (list add-opt)))
            (pick (completing-read (etaf-agenda-tr "Area: ") choices nil t)))
       (cond
        ((or (equal pick inbox-opt) (equal pick "收件箱"))
         (etaf-agenda-set-draft-prop model :area 'inbox))
        ((equal pick add-opt)
         (let ((name (string-trim (read-string (etaf-agenda-tr "New area name: ")))))
           (unless (string-empty-p name)
             (etaf-agenda-set-draft-prop model :area (etaf-agenda-create-area model name)))))
        (t
         (when-let* ((row (seq-find (lambda (a) (equal (plist-get a :title) pick)) areas)))
           (etaf-agenda-set-draft-prop model :area (plist-get row :id)))))))))

(defun etaf-agenda--draft-pick-project (model)
  "Pick or create a project (and optional stage) for MODEL's capture draft."
  (etaf-agenda--with-draft-picker
   model
   (lambda ()
     (let* ((snapshot (etaf-agenda--read model))
            (sb (etaf-agenda-sidebar-rows snapshot))
            (projects (plist-get sb :projects))
            (none-opt (etaf-agenda-tr "None (no project)"))
            (add-opt (etaf-agenda-tr "+ New project..."))
            (choices (append (list none-opt)
                             (mapcar (lambda (p) (plist-get p :title)) projects)
                             (list add-opt)))
            (pick (completing-read (etaf-agenda-tr "Project: ") choices nil t)))
       (cond
        ((or (equal pick none-opt) (equal pick "无项目"))
         (etaf-agenda-set-draft-prop model :project :none)
         (etaf-agenda-set-draft-prop model :stage :none))
        ((equal pick add-opt)
         (let ((name (string-trim (read-string (etaf-agenda-tr "New project name: ")))))
           (unless (string-empty-p name)
             (let ((pid (etaf-agenda-ensure-container model "project" name)))
               (etaf-agenda-set-draft-prop model :project pid)
               (etaf-agenda-set-draft-prop model :stage :none)))))
        (t
         (when-let* ((pr (seq-find (lambda (p) (equal (plist-get p :title) pick)) projects))
                     (pid (plist-get pr :id)))
           (etaf-agenda-set-draft-prop model :project pid)
           (etaf-agenda-set-draft-prop
            model :stage
            (or (etaf-agenda--pick-stage-for-project snapshot pid) :none)))))))))

(defun etaf-agenda--draft-pick-tags (model)
  "Pick or type tags for MODEL's capture draft."
  (etaf-agenda--with-draft-picker
   model
   (lambda ()
     (let* ((known (etaf-agenda--known-tags (etaf-agenda--read model)))
            (eff (etaf-agenda-effective-draft model))
            (cur (plist-get eff :tags))
            (tags (if known
                      (completing-read-multiple
                       (etaf-agenda-tr "Tags (comma-separated, TAB completes): ")
                       known nil nil (and cur (string-join cur ",")))
                    (split-string
                     (read-string
                      (etaf-agenda-tr "Tags (space-separated, empty to clear): ")
                      (and cur (string-join cur " ")))
                     "[ \t,]+" t)))
            (clean (delq nil (mapcar (lambda (s)
                                       (let ((t1 (string-trim (replace-regexp-in-string "\\`#" "" s))))
                                         (unless (string-empty-p t1) t1)))
                                     tags))))
       (etaf-agenda-set-draft-prop model :tags (or clean :none))))))

(defun etaf-agenda--draft-pick-recurrence (model)
  "Pick recurrence rule for MODEL's capture draft."
  (etaf-agenda--with-draft-picker
   model
   (lambda ()
     (let* ((alist (etaf-agenda--recurrence-choice-alist))
            (pick (completing-read (etaf-agenda-tr "Repeat rule: ")
                                   (mapcar #'car alist) nil t))
            (val (or (cdr (assoc pick alist))
                     (cdr (assoc (downcase pick) etaf-agenda--recurrence-words)))))
       (etaf-agenda-set-draft-prop model :recurrence (or val :none))))))

(defun etaf-agenda--draft-capf (model)
  "Completion-at-point for `@area', `+project' and `#tag' in MODEL's draft."
  (let* ((pt (point))
         (bol (line-beginning-position))
         (before (buffer-substring-no-properties bol pt))
         (snapshot (etaf-agenda--read model))
         (case-fold-search t))
    (cond
     ((string-match "\\(?:\\`\\|[ \t]\\)@\\([^ \t\n@+#]*\\)\\'" before)
      (let ((beg (+ bol (match-beginning 1)))
            (cands (mapcar (lambda (c) (plist-get c :name))
                           (etaf-agenda--active-containers snapshot "area"))))
        (when cands (list beg pt cands :exclusive 'no))))
     ((string-match "\\(?:\\`\\|[ \t]\\)\\+\\([^ \t\n@+#]*\\)\\'" before)
      (let ((beg (+ bol (match-beginning 1)))
            (cands (mapcar (lambda (c) (plist-get c :name))
                           (etaf-agenda--active-containers snapshot "project"))))
        (when cands (list beg pt cands :exclusive 'no))))
     ((string-match "\\(?:\\`\\|[ \t]\\)#\\([^ \t\n@+#]*\\)\\'" before)
      (let ((beg (+ bol (match-beginning 1)))
            (cands (etaf-agenda--known-tags snapshot)))
        (when cands (list beg pt cands :exclusive 'no))))
     ((string-match "\\(?:repeat\\|every\\|重复\\)[:：]\\([^ \t\n]*\\)\\'" before)
      (list (+ bol (match-beginning 1)) pt
            (if (equal (etaf-agenda-current-language) "zh-CN")
                '("每天" "工作日" "每周" "每月")
              '("daily" "weekdays" "weekly" "monthly"))
            :exclusive 'no))
     ((string-match "\\(?:due\\|deadline\\|截止\\)[:：]\\([^ \t\n]*\\)\\'" before)
      (list (+ bol (match-beginning 1)) pt
            (if (equal (etaf-agenda-current-language) "zh-CN")
                '("今天" "明天" "后天" "周五" "下周一")
              '("today" "tomorrow" "fri" "next-mon"))
            :exclusive 'no)))))

(provide 'etaf-agenda-prompts)
;;; etaf-agenda-prompts.el ends here
