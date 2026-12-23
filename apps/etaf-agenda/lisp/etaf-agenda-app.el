;;; etaf-agenda-app.el --- Application shell and interactive commands of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the Emacs buffer, mount lifecycle, display-table hygiene, interactive
;; commands, minibuffer property pickers and ETAF directional dispatch.  All
;; state is buffer-local through `etaf-app-state' (no leaked global singleton).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-store)
(require 'etaf-agenda-query)
(require 'etaf-agenda-model)
(require 'etaf-agenda-keys)
(require 'etaf-agenda-views-atoms)
(require 'etaf-agenda-views-pages)
(require 'etaf-agenda-views)

(defcustom etaf-agenda-buffer-name "*Agenda*"
  "Buffer name of the mounted agenda application."
  :type 'string
  :group 'etaf-agenda)

(defun etaf-agenda--current (&optional model)
  "Return MODEL, or the buffer-local agenda model, signaling if not in an agenda."
  (or model
      (let ((state (ignore-errors (etaf-app-state))))
        (and (listp state) (plist-get state :store) state))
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
      (etaf-event-error nil))
    (let ((sname (etaf-agenda--focused-ref-name rt)))
      (unless (and sname (string-prefix-p "agenda-row-" sname))
        (condition-case nil
            (etaf-focus rt ref)
          (etaf-event-error nil))))))

(defun etaf-agenda--prepare-buffer (buffer)
  "Clear BUFFER's truncation glyph, hide cursor, and configure 1px right fringe."
  (with-current-buffer buffer
    (setq-local cursor-type nil)
    (let ((table (if buffer-display-table
                     (copy-sequence buffer-display-table)
                   (if standard-display-table
                       (copy-sequence standard-display-table)
                     (make-display-table)))))
      (set-display-table-slot table 'truncation ?\s)
      (setq-local buffer-display-table table))
    (when-let* ((win (get-buffer-window buffer t)))
      (set-window-fringes win 0 1 nil t))))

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
  "Read a date string with PROMPT relative to MODEL's day; return YYYYMMDD or nil."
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
  "Prompt for a new scheduled date for entry ID."
  (let ((ymd (etaf-agenda--prompt-date
              model (etaf-agenda-tr "Scheduled date (e.g. tomorrow / fri / 2026-11-25): ") t)))
    (etaf-agenda-set-scheduled model id ymd)))

(defun etaf-agenda--pick-deadline (model id)
  "Prompt for a new deadline date for entry ID."
  (let ((ymd (etaf-agenda--prompt-date
              model (etaf-agenda-tr "Deadline (empty or Clear date): ") t)))
    (etaf-agenda-set-deadline model id ymd)))

(defun etaf-agenda--pick-time (model id)
  "Prompt for a clock time or range for entry ID."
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
  "Prompt for estimated duration for entry ID."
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
  "Prompt for a recurrence rule for entry ID."
  (let* ((alist (etaf-agenda--recurrence-choice-alist))
         (pick (completing-read (etaf-agenda-tr "Repeat rule: ")
                                (mapcar #'car alist) nil t))
         (val (or (cdr (assoc pick alist))
                  (cdr (assoc (downcase pick) etaf-agenda--recurrence-words)))))
    (etaf-agenda-set-recurrence model id val)))

(defun etaf-agenda--pick-area (model id)
  "Prompt for an area for entry ID (supports creating a new area)."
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

(defun etaf-agenda--pick-project (model id)
  "Prompt for a project (and optional stage) for entry ID."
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
        (let* ((stages (seq-filter (lambda (c)
                                     (and (equal (plist-get c :kind) "stage")
                                          (equal (plist-get c :parent) pid)))
                                   (plist-get snapshot :containers)))
               (stage-id
                (when stages
                  (let ((sp (completing-read
                             (etaf-agenda-tr "Stage: ")
                             (cons (etaf-agenda-tr "Unstaged")
                                   (mapcar (lambda (s) (plist-get s :name)) stages))
                             nil t)))
                    (plist-get (seq-find (lambda (s) (equal (plist-get s :name) sp)) stages) :id)))))
          (etaf-agenda-set-project-of-entry model id pid stage-id)))))))

(defun etaf-agenda--pick-tags (model id)
  "Prompt for tags for entry ID."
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
;;; Smart Capture draft pickers & `@' / `+' / `#' in-place completion (CAPF)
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
  "Move keyboard focus onto 2D attribute row CHIP (or `'trigger')."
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
        (etaf-event-error nil)))))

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
  "Cycle capture draft kind (or habit target) and keep typing."
  (etaf-agenda-cycle-draft-kind model)
  (etaf-agenda--refocus-draft))

(defun etaf-agenda--draft-cycle-priority (model)
  "Cycle capture draft priority (`P1' -> `P2' -> `P3' -> none) and keep typing."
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
           (let* ((stages (etaf-agenda--active-containers snapshot "stage" pid))
                  (stage-id
                   (when stages
                     (let ((sp (completing-read
                                (etaf-agenda-tr "Stage: ")
                                (cons (etaf-agenda-tr "Unstaged")
                                      (mapcar (lambda (s) (plist-get s :name)) stages))
                                nil t)))
                       (plist-get (seq-find (lambda (s) (equal (plist-get s :name) sp)) stages) :id)))))
             (etaf-agenda-set-draft-prop model :project pid)
             (etaf-agenda-set-draft-prop model :stage (or stage-id :none))))))))))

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

(defun etaf-agenda--draft-run-action (model chip action)
  "Execute explicit prompt ACTION (`:custom-date', `:new-area', etc.) on CHIP."
  (pcase action
    (:custom-date
     (let ((etaf-agenda--keep-chip chip))
       (ignore etaf-agenda--keep-chip)
       (etaf-agenda--with-draft-picker
        model
        (lambda ()
          (let* ((day (etaf-value (plist-get model :day)))
                 (raw (string-trim
                       (read-string
                        (etaf-agenda-tr
                         "Scheduled date (YYYY-MM-DD / tomorrow / fri, empty to clear): ")))))
            (if (string-empty-p raw)
                (etaf-agenda-set-draft-prop model :date :none)
              (if-let* ((ymd (etaf-agenda--parse-date-token raw day)))
                  (etaf-agenda-set-draft-prop model :date ymd)
                (user-error "%s" (etaf-agenda-tr "Cannot parse date \"%s\"" raw))))))
        chip)))
    (:custom-time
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
              (etaf-agenda-set-draft-prop model :end end)))))
      chip))
    (:new-area
     (etaf-agenda--with-draft-picker
      model
      (lambda ()
        (let ((name (string-trim (read-string (etaf-agenda-tr "New area name: ")))))
          (unless (string-empty-p name)
            (etaf-agenda-set-draft-prop model :area (etaf-agenda-create-area model name)))))
      chip))
    (:new-project
     (etaf-agenda--with-draft-picker
      model
      (lambda ()
        (let ((name (string-trim (read-string (etaf-agenda-tr "New project name: ")))))
          (unless (string-empty-p name)
            (let ((pid (etaf-agenda-ensure-container model "project" name)))
              (etaf-agenda-set-draft-prop model :project pid)
              (etaf-agenda-set-draft-prop model :stage :none)))))
      chip))
    (:new-tag
     (etaf-agenda--with-draft-picker
      model
      (lambda ()
        (let* ((raw (string-trim (read-string (etaf-agenda-tr "Add tag: "))))
               (clean (string-trim (replace-regexp-in-string "\\`#" "" raw))))
          (unless (string-empty-p clean)
            (let* ((eff (etaf-agenda-effective-draft model))
                   (cur (plist-get eff :tags))
                   (merged (cl-remove-duplicates (append cur (list clean))
                                                 :test #'equal :from-end t)))
              (etaf-agenda-set-draft-prop model :tags merged)))))
      chip))))

(defun etaf-agenda--draft-activate-current (model)
  "Activate or toggle the highlighted option on MODEL's focused 2D row (`Space')."
  (let ((chip (etaf-value (plist-get model :draft-chip))))
    (cond
     ((eq chip 'trigger)
      (let ((res (etaf-agenda-draft-accept-trigger model)))
        (if (keywordp res)
            (etaf-agenda--draft-run-action model nil res)
          (etaf-agenda--draft-enter-title model))))
     (chip
      (when-let* ((act (etaf-agenda-draft-activate-col model chip)))
        (etaf-agenda--draft-run-action model chip act))))))

(defun etaf-agenda--draft-return-key (model)
  "Handle `RET' on 2D rows: run `:action' if on `+ New'/`Custom…', else submit."
  (let ((chip (etaf-value (plist-get model :draft-chip))))
    (cond
     ((eq chip 'trigger)
      (etaf-agenda--draft-activate-current model))
     (chip
      (let* ((spec (etaf-agenda-draft-chip-spec model chip))
             (opts (plist-get spec :options))
             (idx (and opts
                       (mod (max 0 (or (etaf-value (plist-get model :draft-match-idx)) 0))
                            (length opts))))
             (opt (and idx (nth idx opts)))
             (act (plist-get opt :action)))
        (if act
            (etaf-agenda--draft-run-action model chip act)
          (etaf-agenda-submit-draft model))))
     (t
      (etaf-agenda-submit-draft model)))))

(defun etaf-agenda--draft-pick-digit (model n)
  "Pick 1-based option N on MODEL's currently focused 2D attribute row."
  (let ((chip (etaf-value (plist-get model :draft-chip))))
    (when (and chip (not (eq chip 'trigger)))
      (when-let* ((spec (etaf-agenda-draft-chip-spec model chip))
                  (opts (plist-get spec :options))
                  (opt (and (>= n 1) (<= n (length opts)) (nth (1- n) opts))))
        (etaf-set-value (plist-get model :draft-match-idx) (1- n))
        (when-let* ((act (etaf-agenda-draft-apply-option model chip opt)))
          (etaf-agenda--draft-run-action model chip act))))))

(defun etaf-agenda--draft-submit-next (model)
  "Submit MODEL's draft, clear title, and refocus title for the next item."
  (when (etaf-agenda-submit-draft-and-continue model)
    (etaf-agenda--draft-enter-title model)))

(defun etaf-agenda--draft-on-direction (model dir)
  "Handle true 2D arrow navigation: Up/Down moves row, Left/Right selects option."
  (let ((chip (etaf-value (plist-get model :draft-chip))))
    (cond
     ;; 1. Currently in 1-line Title input
     ((null chip)
      (if (eq dir 'down)
          (if (etaf-agenda-draft-inline-trigger model)
              (etaf-agenda--focus-draft-chip
               model 'trigger
               (or (etaf-value (plist-get model :draft-match-idx)) 0))
            (let* ((eff (etaf-agenda-effective-draft model))
                   (first-row (car (etaf-agenda-draft-visible-chips eff))))
              (etaf-agenda--focus-draft-chip model (or first-row 'kind))))
        (etaf-agenda--refocus-draft)))
     ;; 2. Currently on 1-line inline `@'/`+'/`#' trigger row
     ((eq chip 'trigger)
      (pcase dir
        ('up (etaf-agenda--draft-enter-title model))
        ('down nil)
        ((or 'left 'right)
         (when-let* ((trig (etaf-agenda-draft-inline-trigger model))
                     (cands (plist-get trig :candidates)))
           (let* ((cur (plist-get trig :index))
                  (delta (if (eq dir 'right) 1 -1)))
             (etaf-set-value (plist-get model :draft-match-idx)
                             (mod (+ cur delta) (length cands))))))))
     ;; 3. Currently inside the borderless 2D attribute rows
     (t
      (let* ((eff (etaf-agenda-effective-draft model))
             (rows (etaf-agenda-draft-visible-chips eff))
             (pos (or (cl-position chip rows) 0)))
        (pcase dir
          ('up
           (if (<= pos 0)
               (etaf-agenda--draft-enter-title model)
             (etaf-agenda--focus-draft-chip model (nth (1- pos) rows))))
          ('down
           (when (< (1+ pos) (length rows))
             (etaf-agenda--focus-draft-chip model (nth (1+ pos) rows))))
          ('left
           (etaf-agenda-draft-move-col model chip -1))
          ('right
           (etaf-agenda-draft-move-col model chip 1)))))))
  'handled)

(defun etaf-agenda--draft-step-trigger (model delta)
  "Step inline `@'/`+'/`#' candidate highlight by DELTA (or open 2D rows)."
  (if-let* ((trig (etaf-agenda-draft-inline-trigger model))
            (cands (plist-get trig :candidates)))
      (let* ((cur (plist-get trig :index))
             (next (mod (+ cur delta) (length cands))))
        (etaf-set-value (plist-get model :draft-match-idx) next))
    (when (> delta 0)
      (etaf-agenda--focus-draft-chip model 'kind))))

(defun etaf-agenda--build-draft-actions (model)
  "Return the interactive callback & completion plist for Smart Capture."
  (let* ((ret-fn (lambda () (interactive) (etaf-agenda--draft-return-key model)))
         (next-fn (lambda () (interactive) (etaf-agenda--draft-submit-next model)))
         (space-fn (lambda () (interactive) (etaf-agenda--draft-activate-current model)))
         (chip-keys (list (list "RET" ret-fn (etaf-agenda-tr "Create entry"))
                          (list "<return>" ret-fn (etaf-agenda-tr "Create entry"))
                          (list "C-<return>" next-fn (etaf-agenda-tr "Create & next"))
                          (list "M-<return>" next-fn (etaf-agenda-tr "Create & next"))
                          (list "SPC" space-fn (etaf-agenda-tr "Choose option"))))
         (digit-keys
          (mapcar (lambda (d)
                    (list (number-to-string d)
                          (lambda () (interactive)
                            (etaf-agenda--draft-pick-digit model d))
                          (format "Pick #%d" d)))
                  '(1 2 3 4 5 6 7 8 9)))
         (row-keys
          (append
           chip-keys
           digit-keys
           (list
            (list "+" (lambda () (interactive)
                        (let ((ch (etaf-value (plist-get model :draft-chip))))
                          (pcase ch
                            ((or 'date 'more) (etaf-agenda-draft-step-date model 1))
                            ('area (etaf-agenda--draft-run-action model 'area :new-area))
                            ('project (etaf-agenda--draft-run-action model 'project :new-project))
                            ('tags (etaf-agenda--draft-run-action model 'tags :new-tag)))))
                  (etaf-agenda-tr "Next day / new"))
            (list "=" (lambda () (interactive)
                        (when (memq (etaf-value (plist-get model :draft-chip)) '(date more))
                          (etaf-agenda-draft-step-date model 1)))
                  (etaf-agenda-tr "Next day"))
            (list "-" (lambda () (interactive)
                        (when (memq (etaf-value (plist-get model :draft-chip)) '(date more))
                          (etaf-agenda-draft-step-date model -1)))
                  (etaf-agenda-tr "Previous day"))
            (list "c" (lambda () (interactive)
                        (when (eq (etaf-value (plist-get model :draft-chip)) 'date)
                          (etaf-agenda--draft-run-action model 'date :custom-date)))
                  (etaf-agenda-tr "Custom date"))
            (list "t" (lambda () (interactive)
                        (when (memq (etaf-value (plist-get model :draft-chip)) '(time more))
                          (etaf-agenda--draft-run-action model 'more :custom-time)))
                  (etaf-agenda-tr "Custom time"))
            (list "s" (lambda () (interactive)
                        (when (eq (etaf-value (plist-get model :draft-chip)) 'project)
                          (etaf-agenda-draft-cycle-stage model)))
                  (etaf-agenda-tr "Cycle stage"))
            (list "n" (lambda () (interactive)
                        (pcase (etaf-value (plist-get model :draft-chip))
                          ('area (etaf-agenda--draft-run-action model 'area :new-area))
                          ('project (etaf-agenda--draft-run-action model 'project :new-project))
                          ('tags (etaf-agenda--draft-run-action model 'tags :new-tag))))
                  (etaf-agenda-tr "Create new"))
            (list "i" (lambda () (interactive) (etaf-agenda--draft-enter-title model))
                  (etaf-agenda-tr "Edit title"))
            (list "e" (lambda () (interactive) (etaf-agenda--draft-enter-title model))
                  (etaf-agenda-tr "Edit title"))
            (list "DEL" (lambda () (interactive)
                          (let ((ch (etaf-value (plist-get model :draft-chip))))
                            (when (and ch (not (eq ch 'trigger)))
                              (etaf-agenda-draft-reset-chip model ch))))
                  (etaf-agenda-tr "Reset chip"))
            (list "<backspace>" (lambda () (interactive)
                                  (let ((ch (etaf-value (plist-get model :draft-chip))))
                                    (when (and ch (not (eq ch 'trigger)))
                                      (etaf-agenda-draft-reset-chip model ch))))
                  (etaf-agenda-tr "Reset chip"))))))
    (list
     :capf (list (lambda () (etaf-agenda--draft-capf model)))
     :keys (list (list "C-<return>" next-fn (etaf-agenda-tr "Create & next"))
                 (list "M-<return>" next-fn (etaf-agenda-tr "Create & next"))
                 (list "C-n" (lambda () (interactive)
                               (etaf-agenda--draft-step-trigger model 1))
                       (etaf-agenda-tr "Next candidate"))
                 (list "C-p" (lambda () (interactive)
                               (etaf-agenda--draft-step-trigger model -1))
                       (etaf-agenda-tr "Previous candidate"))
                 (list "C-c k" (lambda () (interactive) (etaf-agenda--draft-cycle-kind model))
                       (etaf-agenda-tr "Cycle type"))
                 (list "C-c p" (lambda () (interactive) (etaf-agenda--draft-cycle-priority model))
                       (etaf-agenda-tr "Cycle priority"))
                 (list "C-c d" (lambda () (interactive) (etaf-agenda--draft-pick-date model))
                       (etaf-agenda-tr "Pick date"))
                 (list "C-c t" (lambda () (interactive) (etaf-agenda--draft-pick-time model))
                       (etaf-agenda-tr "Set time slot"))
                 (list "C-c a" (lambda () (interactive) (etaf-agenda--draft-pick-area model))
                       (etaf-agenda-tr "Pick area"))
                 (list "C-c o" (lambda () (interactive) (etaf-agenda--draft-pick-project model))
                       (etaf-agenda-tr "Pick project"))
                 (list "C-c g" (lambda () (interactive) (etaf-agenda--draft-pick-tags model))
                       (etaf-agenda-tr "Pick tags"))
                 (list "C-c r" (lambda () (interactive) (etaf-agenda--draft-pick-recurrence model))
                       (etaf-agenda-tr "Set repeat")))
     :chip-keys chip-keys
     :row-keys row-keys
     :on-direction (lambda (dir) (etaf-agenda--draft-on-direction model dir))
     :on-focus-title (lambda ()
                       (etaf-set-value (plist-get model :draft-chip) nil))
     :on-edit-title (lambda ()
                      (etaf-agenda--draft-enter-title model))
     :on-chip-focus (lambda (chip)
                      (unless (car-safe (plist-get model :draft-tab-completing))
                        (setq-local cursor-type nil)
                        (unless (eq (etaf-value (plist-get model :draft-chip)) chip)
                          (etaf-batch
                           (etaf-set-value (plist-get model :draft-chip) chip)
                           (etaf-set-value (plist-get model :draft-match-idx)
                                           (etaf-agenda-draft-selected-col model chip))))))
     :on-option-press (lambda (chip opt idx)
                        (etaf-batch
                         (etaf-set-value (plist-get model :draft-chip) chip)
                         (etaf-set-value (plist-get model :draft-match-idx) (or idx 0)))
                        (if-let* ((act (etaf-agenda-draft-apply-option model chip opt)))
                            (etaf-agenda--draft-run-action model chip act)
                          (etaf-agenda--focus-draft-chip model chip idx)))
     :on-trigger-press (lambda (idx)
                         (let ((res (etaf-agenda-draft-accept-trigger model idx)))
                           (if (keywordp res)
                               (etaf-agenda--draft-run-action model nil res)
                             (etaf-agenda--draft-enter-title model))))
     :on-blur (lambda (&optional _text)
                (unless (car-safe (plist-get model :draft-picking))
                  (cond
                   ((memq last-input-event '(escape 27 ?\e))
                    (etaf-agenda-cancel-draft model))
                   ((memq last-input-event '(tab 9 ?\t))
                    (if (etaf-agenda-draft-inline-trigger model)
                        (let ((tflag (plist-get model :draft-tab-completing))
                              (buf (current-buffer))
                              (res (etaf-agenda-draft-accept-trigger model)))
                          (if (keywordp res)
                              (etaf-agenda--draft-run-action model nil res)
                            (when tflag (setcar tflag t))
                            (letrec ((hook-fn
                                      (lambda ()
                                        (when (buffer-live-p buf)
                                          (with-current-buffer buf
                                            (remove-hook 'post-command-hook hook-fn t)
                                            (when tflag (setcar tflag nil))
                                            (when (etaf-value (plist-get model :drafting))
                                              (etaf-agenda--refocus-draft)))))))
                              (add-hook 'post-command-hook hook-fn nil t))))
                      ;; No trigger: open the borderless 2D attribute table on `Type'!
                      (let* ((eff (etaf-agenda-effective-draft model))
                             (first-row (or (car (etaf-agenda-draft-visible-chips eff)) 'kind))
                             (buf (current-buffer)))
                        (etaf-batch
                         (etaf-set-value (plist-get model :draft-chip) first-row)
                         (etaf-set-value (plist-get model :draft-match-idx)
                                         (etaf-agenda-draft-selected-col model first-row)))
                        (letrec ((hook-fn
                                  (lambda ()
                                    (when (buffer-live-p buf)
                                      (with-current-buffer buf
                                        (remove-hook 'post-command-hook hook-fn t)
                                        (when (etaf-value (plist-get model :drafting))
                                          (etaf-agenda--focus-draft-chip model first-row)))))))
                          (add-hook 'post-command-hook hook-fn nil t))))))))
     :on-cycle-kind (lambda () (etaf-agenda--draft-cycle-kind model))
     :on-cycle-priority (lambda () (etaf-agenda--draft-cycle-priority model))
     :on-pick-date (lambda () (etaf-agenda--draft-pick-date model))
     :on-pick-time (lambda () (etaf-agenda--draft-pick-time model))
     :on-pick-area (lambda () (etaf-agenda--draft-pick-area model))
     :on-pick-project (lambda () (etaf-agenda--draft-pick-project model))
     :on-pick-tags (lambda () (etaf-agenda--draft-pick-tags model))
     :on-pick-recurrence (lambda () (etaf-agenda--draft-pick-recurrence model)))))

(defun etaf-agenda--pick-language (model)
  "Prompt to switch `etaf-agenda-language' across built-in major languages."
  (let* ((items (mapcar (lambda (p) (cons (format "%s (%s)" (cdr p) (car p)) (car p)))
                        etaf-agenda-supported-languages))
         (pick (completing-read "Language: " (mapcar #'car items) nil t))
         (code (cdr (assoc pick items))))
    (when code
      (etaf-agenda-set-language model code))))

(defun etaf-agenda--pick-theme (model)
  "Prompt via unified `etaf-ui-select-theme' to switch app or global theme."
  (etaf-ui-select-theme 'etaf-agenda)
  (when-let* ((tref (plist-get model :theme)))
    (etaf-set-value tref (etaf-agenda-resolved-theme-pair)))
  (let* ((pal (etaf-agenda-palette))
         (fid (plist-get pal :family))
         (fmeta (cdr (assq fid (etaf-ui-theme-families))))
         (flbl (etaf-agenda-tr (or (plist-get fmeta :label) (symbol-name fid))))
         (mlbl (etaf-agenda-tr
                (if (eq (plist-get pal :effective-mode) 'dark) "Dark" "Light"))))
    (etaf-agenda--notice model (etaf-agenda-tr "Theme: %s · %s" flbl mlbl))))

(defun etaf-agenda--pick-scope (model)
  "Prompt to switch area/project perspective or open Trash."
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
  "Prompt for a new area name and create it."
  (let ((name (string-trim (read-string (etaf-agenda-tr "New area name: ")))))
    (unless (string-empty-p name)
      (etaf-agenda-create-area model name))))

(defun etaf-agenda--prompt-new-project (model)
  "Prompt for a new project name and optional goal, then create it."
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
  "Confirm and soft-delete area/project/stage ID while preserving entries."
  (when-let* ((orig (etaf-agenda--container-of (etaf-agenda--read model) id))
              (name (plist-get orig :name)))
    (when (yes-or-no-p
           (etaf-agenda-tr "Delete \"%s\"? (Linked items stay safe in Inbox) " name))
      (etaf-agenda-delete-container model id))))

(defun etaf-agenda--focused-sidebar-container ()
  "Return (KIND . CONTAINER-ID) when focus sits on a sidebar area or project."
  (when-let* ((sname (etaf-agenda--focused-ref-name)))
    (cond
     ((string-prefix-p "agenda-nav-area-" sname)
      (cons 'area (substring sname (length "agenda-nav-area-"))))
     ((string-prefix-p "agenda-nav-proj-" sname)
      (cons 'project (substring sname (length "agenda-nav-proj-")))))))

;;; ---------------------------------------------------------------------------
;;; Direction protocol & activation dispatch
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--handle-direction (model direction)
  "Handle directional navigation inside MODEL's main workspace region.
Returns `handled' when consumed locally, or `release' at a region boundary so
ETAF's spatial region navigation can move to adjacent regions."
  (let ((view (etaf-value (plist-get model :view))))
    (pcase view
      ('calendar
       (if (eq (etaf-value (plist-get model :calendar-mode)) 'year)
           (let* ((plan (etaf-agenda-plan model))
                  (cal-w (plist-get (plist-get plan :layout) :cal-inner-cols))
                  (cols (etaf-agenda-layout-year-columns
                         cal-w (etaf-agenda-plan-char-px plan (etaf-agenda--runtime)))))
             (pcase direction
               ('left (etaf-agenda-shift-month model -1) 'handled)
               ('right (etaf-agenda-shift-month model 1) 'handled)
               ('up (etaf-agenda-shift-month model (- cols)) 'handled)
               ('down (etaf-agenda-shift-month model cols) 'handled)
               (_ 'release)))
         (pcase direction
           ('left (etaf-agenda-shift-day model -1) 'handled)
           ('right (etaf-agenda-shift-day model 1) 'handled)
           ('up (etaf-agenda-shift-day model -7) 'handled)
           ('down (etaf-agenda-shift-day model 7) 'handled)
           (_ 'release))))
      ('habits
       (pcase direction
         ('left (etaf-agenda-shift-habit-day model -1) 'handled)
         ('right (etaf-agenda-shift-habit-day model 1) 'handled)
         ('up
          (let ((before (etaf-value (plist-get model :selected)))
                (after (etaf-agenda-move-row model -1)))
            (if (equal before after) 'release 'handled)))
         ('down
          (let ((before (etaf-value (plist-get model :selected)))
                (after (etaf-agenda-move-row model 1)))
            (if (equal before after) 'release 'handled)))
         (_ 'release)))
      (_
       (pcase direction
         ('up
          (let ((before (etaf-value (plist-get model :selected)))
                (after (etaf-agenda-move-row model -1)))
            (when after (etaf-agenda--reveal-row after))
            (if (and before (equal before after)) 'release 'handled)))
         ('down
          (let ((before (etaf-value (plist-get model :selected)))
                (after (etaf-agenda-move-row model 1)))
            (when after (etaf-agenda--reveal-row after))
            (if (and before (equal before after)) 'release 'handled)))
         (_ 'release))))))

(defun etaf-agenda--activate-or-open (model)
  "Activate focused interactive non-row control, else open selected Inspector."
  (let* ((rt (etaf-agenda--runtime))
         (focused (and rt (etaf-focused-host-ref rt)))
         (sname (and (symbolp focused) (symbol-name focused))))
    (if (and focused
             (not (and sname (string-prefix-p "agenda-row-" sname))))
        (condition-case nil
            (etaf-activate rt)
          ((etaf-event-error user-error)
           (etaf-agenda-open-inspector model)))
      (etaf-agenda-open-inspector model))))

(defun etaf-agenda--focus-search ()
  "Activate the topbar search text input."
  (when-let* ((rt (etaf-agenda--runtime)))
    (condition-case nil
        (etaf-text-input-begin rt 'etaf-agenda-search)
      (etaf-event-error nil))))

(defun etaf-agenda--open-help ()
  "Open ETAF's native read-only keyboard help modal."
  (when-let* ((rt (etaf-agenda--runtime)))
    (etaf-help rt)))

;;; ---------------------------------------------------------------------------
;;; Build shell bindings & callbacks
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--shift-calendar-period (model delta)
  "Shift MODEL by DELTA years/weeks/months according to active Calendar mode."
  (if (eq (etaf-value (plist-get model :view)) 'calendar)
      (pcase (etaf-value (plist-get model :calendar-mode))
        ('year (etaf-agenda-shift-year model delta))
        ('week (etaf-agenda-shift-day model (* 7 delta)))
        (_ (etaf-agenda-shift-month model delta)))
    (etaf-agenda-shift-month model delta)))

(defun etaf-agenda--switch-view (model view)
  "Switch MODEL to VIEW and move focus onto the selected main row when present."
  (etaf-agenda-set-view model view)
  (when-let* ((sel (etaf-value (plist-get model :selected))))
    (etaf-agenda--reveal-row sel)))

(defun etaf-agenda--build-handlers (model)
  "Return the command handler plist for MODEL's root Host `:keys'."
  (list
   :view-today (lambda () (etaf-agenda--switch-view model 'today))
   :view-calendar (lambda () (etaf-agenda--switch-view model 'calendar))
   :view-list (lambda () (etaf-agenda--switch-view model 'list))
   :view-project (lambda () (etaf-agenda--switch-view model 'project))
   :view-habits (lambda () (etaf-agenda--switch-view model 'habits))
   :view-review (lambda () (etaf-agenda--switch-view model 'review))
   :next-row (lambda ()
               (when-let* ((id (etaf-agenda-move-row model 1)))
                 (etaf-agenda--reveal-row id)))
   :prev-row (lambda ()
               (when-let* ((id (etaf-agenda-move-row model -1)))
                 (etaf-agenda--reveal-row id)))
   :next-group (lambda ()
                 (when-let* ((id (etaf-agenda-jump-group model 1)))
                   (etaf-agenda--reveal-row id)))
   :prev-group (lambda ()
                 (when-let* ((id (etaf-agenda-jump-group model -1)))
                   (etaf-agenda--reveal-row id)))
   :page-down (lambda ()
                (let* ((step (max 6 (/ (max 12 (etaf-value (plist-get model :height))) 2)))
                       (id (etaf-agenda-move-row model step)))
                  (when-let* ((rt (etaf-agenda--runtime)))
                    (ignore-errors (etaf-scroll-by rt 'etaf-agenda-main step)))
                  (when id (etaf-agenda--reveal-row id))))
   :page-up (lambda ()
              (let* ((step (max 6 (/ (max 12 (etaf-value (plist-get model :height))) 2)))
                     (id (etaf-agenda-move-row model (- step))))
                (when-let* ((rt (etaf-agenda--runtime)))
                  (ignore-errors (etaf-scroll-by rt 'etaf-agenda-main (- step))))
                (when id (etaf-agenda--reveal-row id))))
   :quick-jump (lambda ()
                 (when-let* ((rt (etaf-agenda--runtime)))
                   (unless (memq (ignore-errors (etaf-active-pane rt)) '(main sidebar rail))
                     (ignore-errors (etaf-pane-focus 'main rt)))
                   (etaf-quick-jump t rt)))
   :quick-jump-all (lambda ()
                     (when-let* ((rt (etaf-agenda--runtime)))
                       (etaf-quick-jump nil rt)))
   :prev-day (lambda ()
               (let ((view (etaf-value (plist-get model :view))))
                 (cond
                  ((eq view 'habits) (etaf-agenda-shift-habit-day model -1))
                  ((and (eq view 'calendar)
                        (eq (etaf-value (plist-get model :calendar-mode)) 'year))
                   (etaf-agenda-shift-month model -1))
                  (t (etaf-agenda-shift-day model -1)))))
   :next-day (lambda ()
               (let ((view (etaf-value (plist-get model :view))))
                 (cond
                  ((eq view 'habits) (etaf-agenda-shift-habit-day model 1))
                  ((and (eq view 'calendar)
                        (eq (etaf-value (plist-get model :calendar-mode)) 'year))
                   (etaf-agenda-shift-month model 1))
                  (t (etaf-agenda-shift-day model 1)))))
   :today (lambda () (etaf-agenda-show-today model))
   :prev-month (lambda () (etaf-agenda--shift-calendar-period model -1))
   :next-month (lambda () (etaf-agenda--shift-calendar-period model 1))
   :toggle-cal-mode (lambda () (etaf-agenda-toggle-calendar-mode model))
   :add (lambda ()
          (etaf-agenda-begin-draft model)
          (when-let* ((rt (etaf-agenda--runtime)))
            (condition-case nil
                (etaf-scroll-into-view rt 'etaf-agenda-draft-row)
              (etaf-event-error nil))
            (unless (etaf-text-input-active-p rt)
              (condition-case nil
                  (etaf-text-input-begin rt 'etaf-agenda-draft)
                (etaf-event-error nil)))))
   :capture (lambda () (call-interactively #'etaf-agenda-capture))
   :edit (lambda ()
           (if-let* ((sb-target (etaf-agenda--focused-sidebar-container)))
               (if (eq (car sb-target) 'project)
                   (etaf-agenda--prompt-edit-project model (cdr sb-target))
                 (etaf-agenda--prompt-rename-container model (cdr sb-target)))
             (etaf-agenda-begin-edit model)
             (when-let* ((rt (etaf-agenda--runtime)))
               (unless (etaf-text-input-active-p rt)
                 (condition-case nil
                     (etaf-text-input-begin rt 'etaf-agenda-edit)
                   (etaf-event-error nil))))))
   :activate-or-open (lambda () (etaf-agenda--activate-or-open model))
   :toggle (lambda () (etaf-agenda-toggle-entry model))
   :migrate (lambda () (etaf-agenda-migrate-entry model))
   :migrate-overdue (lambda () (etaf-agenda-migrate-all-overdue model))
   :reschedule (lambda ()
                 (etaf-agenda--pick-scheduled model (etaf-agenda--require-selected model)))
   :cycle-status (lambda () (etaf-agenda-cycle-status model))
   :cycle-priority (lambda () (etaf-agenda-cycle-priority model))
   :drop (lambda () (etaf-agenda-drop-entry model))
   :delete (lambda ()
             (cond
              ((etaf-agenda--focused-sidebar-container)
               (etaf-agenda--prompt-delete-container
                model (cdr (etaf-agenda--focused-sidebar-container))))
              ((eq (etaf-value (plist-get model :view)) 'trash)
               (when-let* ((id (etaf-agenda--require-selected model)))
                 (when (yes-or-no-p
                        (etaf-agenda-tr "Permanently purge this entry from local database? "))
                   (etaf-agenda-purge-entry model id))))
              (t (etaf-agenda-delete-entry model))))
   :restore (lambda () (etaf-agenda-restore-entry model))
   :undo (lambda () (etaf-agenda-undo model))
   :focus-search #'etaf-agenda--focus-search
   :switch-scope (lambda () (etaf-agenda--pick-scope model))
   :cycle-grouping (lambda () (etaf-agenda-cycle-grouping model))
   :toggle-completed (lambda () (etaf-agenda-toggle-show-completed model))
   :add-area-or-stage (lambda ()
                        (if (eq (etaf-value (plist-get model :view)) 'project)
                            (etaf-agenda--prompt-new-stage model)
                          (etaf-agenda--prompt-new-area model)))
   :add-project (lambda () (etaf-agenda--prompt-new-project model))
   :item-actions (lambda ()
                   (when-let* ((rt (etaf-agenda--runtime)))
                     (if (etaf-item-actions-active-target rt)
                         (etaf-item-actions-close rt t)
                       (or (ignore-errors (etaf-item-actions-open-current rt))
                           (when-let* ((sel (etaf-value (plist-get model :selected))))
                             (ignore-errors
                               (etaf-item-actions-open
                                (intern (concat "agenda-row-" sel)) rt)))))))
   :command-palette (lambda ()
                      (when-let* ((rt (etaf-agenda--runtime)))
                        (etaf-palette rt)))
   :switch-theme (lambda () (etaf-agenda--pick-theme model))
   :switch-language (lambda () (etaf-agenda--pick-language model))
   :close #'etaf-agenda-close))

(defun etaf-agenda--build-actions (model)
  "Return the UI callback plist passed into `etaf-agenda-shell'."
  (list
   :draft-actions (etaf-agenda--build-draft-actions model)
   :on-expand-group (lambda (gkey &optional total)
                      (etaf-agenda-expand-group model gkey total))
   :on-dismiss (lambda () (etaf-agenda-dismiss model))
   :on-direction (lambda (dir) (etaf-agenda--handle-direction model dir))
   :on-switch-view (lambda (v) (etaf-agenda-set-view model v))
   :on-switch-scope (lambda () (etaf-agenda--pick-scope model))
   :on-search-change (lambda (text) (etaf-agenda-set-search-input model text))
   :on-search-submit (lambda (text) (etaf-agenda-set-query model text))
   :on-search-clear (lambda () (etaf-agenda-set-query model ""))
   :on-new (lambda ()
             (etaf-agenda-begin-draft model)
             (when-let* ((rt (etaf-agenda--runtime)))
               (condition-case nil
                   (etaf-scroll-into-view rt 'etaf-agenda-draft-row)
                 (etaf-event-error nil))
               (unless (etaf-text-input-active-p rt)
                 (condition-case nil
                     (etaf-text-input-begin rt 'etaf-agenda-draft)
                   (etaf-event-error nil)))))
   :on-help #'etaf-agenda--open-help
   :on-select-area (lambda (a) (etaf-agenda-select-area model a))
   :on-select-project (lambda (p) (etaf-agenda-set-project model p))
   :on-add-area (lambda () (etaf-agenda--prompt-new-area model))
   :on-add-project (lambda () (etaf-agenda--prompt-new-project model))
   :on-add-stage (lambda () (etaf-agenda--prompt-new-stage model))
   :on-edit-project (lambda (pid) (etaf-agenda--prompt-edit-project model pid))
   :on-rename-container (lambda (cid) (etaf-agenda--prompt-rename-container model cid))
   :on-archive-container (lambda (cid &optional restore)
                           (etaf-agenda-archive-container model cid restore))
   :on-delete-container (lambda (cid) (etaf-agenda--prompt-delete-container model cid))
   :on-view-trash (lambda () (etaf-agenda-set-view model 'trash))
   :on-restore (lambda (id) (etaf-agenda-restore-entry model id))
   :on-purge (lambda (id)
               (when (yes-or-no-p
                      (etaf-agenda-tr "Permanently purge this entry from local database? "))
                 (etaf-agenda-purge-entry model id)))
   :on-jump-day (lambda (d) (etaf-agenda-jump-to-day model d))
   :on-add-task-in-stage (lambda (sid)
                           (etaf-agenda-begin-draft model 'project sid)
                           (when-let* ((rt (etaf-agenda--runtime)))
                             (unless (etaf-text-input-active-p rt)
                               (condition-case nil
                                   (etaf-text-input-begin rt 'etaf-agenda-draft)
                                 (etaf-event-error nil)))))
   :on-select (lambda (id)
                (etaf-agenda-select model id)
                (when (etaf-value (plist-get model :inspector))
                  (etaf-agenda-open-inspector model id)))
   :on-toggle (lambda (id) (etaf-agenda-toggle-entry model id))
   :on-toggle-habit (lambda (id d) (etaf-agenda-habit-toggle model id d))
   :on-open (lambda (id) (etaf-agenda-open-inspector model id))
   :on-close-inspector (lambda () (etaf-agenda-close-inspector model))
   :on-prev-day (lambda () (etaf-agenda-shift-day model -1))
   :on-next-day (lambda () (etaf-agenda-shift-day model 1))
   :on-today (lambda () (etaf-agenda-show-today model))
   :on-prev-month (lambda () (etaf-agenda--shift-calendar-period model -1))
   :on-next-month (lambda () (etaf-agenda--shift-calendar-period model 1))
   :on-pick-day (lambda (d) (etaf-agenda-set-day model d))
   :on-zoom-month (lambda (d)
                    (etaf-agenda-set-day model d)
                    (etaf-agenda-set-calendar-mode model 'month))
   :on-calendar-mode (lambda (m) (etaf-agenda-set-calendar-mode model m))
   :on-grouping (lambda (g) (etaf-agenda-set-grouping model g))
   :on-toggle-completed (lambda () (etaf-agenda-toggle-show-completed model))
   :on-migrate-overdue (lambda () (etaf-agenda-migrate-all-overdue model))
   :on-clear-area (lambda () (etaf-agenda-select-area model 'all))
   :on-draft-submit (lambda (&optional text) (etaf-agenda-submit-draft model text))
   :on-draft-cancel (lambda (&optional _text) (etaf-agenda-cancel-draft model))
   :on-edit-submit (lambda (text) (etaf-agenda-submit-edit model text))
   :on-edit-cancel (lambda (&optional _text) (etaf-agenda-cancel-edit model))
   :on-set-kind (lambda (id k) (etaf-agenda-set-kind model id k))
   :on-set-status (lambda (id s) (etaf-agenda-set-status model id s))
   :on-set-priority (lambda (id p) (etaf-agenda-set-priority model id p))
   :on-cycle-status (lambda (id) (etaf-agenda-cycle-status model id))
   :on-cycle-priority (lambda (id) (etaf-agenda-cycle-priority model id))
   :on-set-habit-target (lambda (id n) (etaf-agenda-set-habit-target model id n))
   :on-edit-title (lambda (id)
                    (etaf-agenda-begin-edit model id)
                    (when-let* ((rt (etaf-agenda--runtime)))
                      (unless (etaf-text-input-active-p rt)
                        (condition-case nil
                            (etaf-text-input-begin rt 'etaf-agenda-edit)
                          (etaf-event-error nil)))))
   :on-pick-scheduled (lambda (id) (etaf-agenda--pick-scheduled model id))
   :on-pick-deadline (lambda (id) (etaf-agenda--pick-deadline model id))
   :on-pick-time (lambda (id) (etaf-agenda--pick-time model id))
   :on-pick-estimate (lambda (id) (etaf-agenda--pick-estimate model id))
   :on-pick-area (lambda (id) (etaf-agenda--pick-area model id))
   :on-pick-project (lambda (id) (etaf-agenda--pick-project model id))
   :on-pick-tags (lambda (id) (etaf-agenda--pick-tags model id))
   :on-pick-recurrence (lambda (id) (etaf-agenda--pick-recurrence model id))
   :on-edit-body (lambda ()
                   (etaf-agenda-begin-body-edit model)
                   (when-let* ((rt (etaf-agenda--runtime)))
                     (unless (etaf-text-input-active-p rt)
                       (condition-case nil
                           (etaf-text-input-begin rt 'etaf-agenda-body-edit)
                         (etaf-event-error nil)))))
   :on-submit-body (lambda (text)
                     (when-let* ((rt (etaf-agenda--runtime)))
                       (when (etaf-text-input-active-p rt)
                         (condition-case nil
                             (etaf-text-input-end 'blur)
                           (etaf-event-error nil))))
                     (etaf-agenda-submit-body-edit model text))
   :on-cancel-body (lambda (&optional _text)
                     (when-let* ((rt (etaf-agenda--runtime)))
                       (when (etaf-text-input-active-p rt)
                         (condition-case nil
                             (etaf-text-input-end 'cancel)
                           (etaf-event-error nil))))
                     (etaf-set-value (plist-get model :inspector-body-editing) nil))
   :on-migrate (lambda (id) (etaf-agenda-migrate-entry model id))
   :on-drop (lambda (id) (etaf-agenda-drop-entry model id))
   :on-delete (lambda (id) (etaf-agenda-delete-entry model id))))

;;; ---------------------------------------------------------------------------
;;; Public entry commands
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--sync-window (model window)
  "Sync MODEL's viewport dimensions from WINDOW using `etaf-display-metrics'."
  (when (window-live-p window)
    (let* ((rt (etaf-agenda--runtime))
           (metrics (or (and rt (ignore-errors (etaf-display-metrics rt)))
                        (ignore-errors (etaf-display-metrics))))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (/ (window-body-width window t)
                             (max 1 (window-body-width window))))))
           (lh (max 1 (or (plist-get metrics :line-height)
                          (/ (window-body-height window t)
                             (max 1 (window-body-height window))))))
           (vp (and rt (ignore-errors (etaf-runtime-window-viewport rt))))
           (w-px (or (car-safe vp)
                     (let ((body (window-body-width window t)))
                       (if (zerop (or (nth 1 (window-fringes window)) 0))
                           (max cw (- body cw))
                         body))))
           (h-px (window-body-height window t))
           (cols (max 40 (/ w-px cw)))
           (rows (max 12 (floor h-px lh))))
      (etaf-batch
       (etaf-set-value (plist-get model :width) cols)
       (etaf-set-value (plist-get model :width-px) w-px)
       (etaf-set-value (plist-get model :height) rows)))))

;;;###autoload
(defun etaf-agenda-open (&optional file mount-options)
  "Open or switch to the agenda over SQLite FILE and return its buffer.
When `*Agenda*' is already mounted over the same FILE and MOUNT-OPTIONS is
nil, reuses the live session without resetting active view, filters or undo
history.  MOUNT-OPTIONS overrides automatic window fitting when provided."
  (interactive)
  (let* ((target-file (expand-file-name (or file etaf-agenda-database-file)))
         (existing (and (null mount-options)
                        (etaf-app-buffer etaf-agenda-buffer-name)))
         (existing-state (and (buffer-live-p existing)
                              (with-current-buffer existing
                                (condition-case nil (etaf-app-state) (error nil)))))
         (existing-file (and (listp existing-state)
                             (plist-get (plist-get existing-state :store) :file))))
    (if (and (buffer-live-p existing)
             existing-file
             (equal (expand-file-name existing-file) target-file))
        (progn
          (pop-to-buffer-same-window existing)
          (etaf-agenda--prepare-buffer existing)
          (when-let* ((win (get-buffer-window existing t)))
            (with-current-buffer existing
              (etaf-agenda--sync-window existing-state win)))
          existing)
      (let* ((model (etaf-agenda--make-model file))
             (handlers (etaf-agenda--build-handlers model))
             (actions (etaf-agenda--build-actions model)))
        (when (consp mount-options)
          (when-let* ((vw (plist-get mount-options :viewport-width)))
            (etaf-set-value (plist-get model :width-px) vw)
            (etaf-set-value (plist-get model :width) (max 40 (if (>= vw 320) (/ vw 8) vw))))
          (when-let* ((vh (plist-get mount-options :viewport-height)))
            (etaf-set-value (plist-get model :height) (max 12 (if (> vh 120) (/ vh 16) vh)))))
        (let ((buffer
               (etaf-app-open
                etaf-agenda-buffer-name
                (etaf-agenda-view model
                                  (lambda () (etaf-agenda-keys handlers))
                                  #'etaf-agenda-help-notes
                                  actions)
                :app 'etaf-agenda
                :state model
                :background (lambda () (etaf-agenda-color :bg))
                :foreground (lambda () (etaf-agenda-color :ink))
                :mode-line t
                :cursor nil
                :mount-options mount-options
                :on-fit (lambda (window)
                          (when (and window (not (consp mount-options)))
                            (etaf-agenda--sync-window model window)))
                :on-close (lambda () (etaf-agenda--release model)))))
          (etaf-agenda--prepare-buffer buffer)
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (when (not (consp mount-options))
                (when-let* ((win (or (get-buffer-window buffer t) (selected-window))))
                  (etaf-agenda--sync-window model win)))
              (when-let* ((sel (etaf-value (plist-get model :selected))))
                (etaf-agenda--reveal-row sel))))
          buffer)))))

;;;###autoload
(defun etaf-agenda-close ()
  "Close the agenda buffer."
  (interactive)
  (if (etaf-app-buffer etaf-agenda-buffer-name)
      (etaf-app-close etaf-agenda-buffer-name)
    (if-let* ((buf (get-buffer etaf-agenda-buffer-name)))
        (kill-buffer buf)
      (user-error "%s" (etaf-agenda-tr "Agenda is not open")))))

;;;###autoload
(defun etaf-agenda-doctor ()
  "Return capability facts about the agenda SQLite database as a plist."
  (interactive)
  (let* ((file (or (ignore-errors
                     (plist-get (plist-get (etaf-agenda--current) :store) :file))
                   etaf-agenda-database-file))
         (dir (file-name-directory file))
         (sqlite-ok (and (fboundp 'sqlite-available-p) (sqlite-available-p))))
    (list :required
          (list (list "sqlite" sqlite-ok
                      (if sqlite-ok
                          "Built-in Emacs SQLite support active."
                        "Rebuild Emacs 29+ with --with-sqlite3.")))
          :optional nil
          :file file
          :directory (and dir (file-exists-p dir))
          :writable (file-writable-p (or (and (file-exists-p file) file) dir))
          :entries (and sqlite-ok
                        (file-exists-p file)
                        (condition-case nil
                            (let ((store (etaf-agenda--store-open file)))
                              (unwind-protect
                                  (length (seq-remove
                                           #'etaf-agenda--deleted-p
                                           (plist-get (etaf-agenda--store-page store 'entries)
                                                      :items)))
                                (etaf-agenda--store-close store)))
                          (error nil))))))

;;;###autoload
(defun etaf-agenda-capture (text)
  "Add one entry from natural-language TEXT and return its title.
Works both inside an agenda buffer and globally from any Emacs buffer."
  (interactive (list (read-string (etaf-agenda-tr "Capture: "))))
  (let ((trimmed (string-trim (or text ""))))
    (unless (string-empty-p trimmed)
      (let* ((live-model
              (or (let ((state (condition-case nil (etaf-app-state) (error nil))))
                    (and (listp state) (plist-get state :store) state))
                  (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name)))
                    (with-current-buffer buf
                      (let ((state (condition-case nil (etaf-app-state) (error nil))))
                        (and (listp state) (plist-get state :store) state))))))
             (title (if live-model
                        (etaf-agenda--capture live-model trimmed "task")
                      (etaf-agenda--capture-standalone trimmed))))
        (when (called-interactively-p 'interactive)
          (message "%s" (etaf-agenda-tr "Captured \"%s\"" title)))
        title))))

;;;###autoload
(defun etaf-agenda-search (query)
  "Filter the current agenda buffer by QUERY (empty string clears search)."
  (interactive (list (read-string (etaf-agenda-tr "Search agenda: "))))
  (let ((model (etaf-agenda--current)))
    (etaf-agenda-set-query model (or query ""))))

;;;###autoload
(defun etaf-agenda-undo-last ()
  "Undo the most recent mutation in the current agenda buffer."
  (interactive)
  (etaf-agenda-undo (etaf-agenda--current)))

;;;###autoload
(defun etaf-agenda-add-area (name)
  "Create a new area named NAME in the current agenda buffer."
  (interactive (list (read-string (etaf-agenda-tr "New area name: "))))
  (etaf-agenda-create-area (etaf-agenda--current) name))

;;;###autoload
(defun etaf-agenda-add-project (name &optional goal)
  "Create a new project named NAME (with optional GOAL) in the current agenda."
  (interactive (list (read-string (etaf-agenda-tr "New project name: "))
                     (read-string (etaf-agenda-tr "Project goal (optional): "))))
  (etaf-agenda-create-project (etaf-agenda--current) name nil
                              (unless (string-empty-p (string-trim (or goal ""))) goal)))

;;;###autoload
(defun etaf-agenda-add-stage (name)
  "Create a new stage named NAME in the current project."
  (interactive (list (read-string (etaf-agenda-tr "New stage name: "))))
  (let* ((model (etaf-agenda--current))
         (pid (plist-get (etaf-agenda-plan model) :project)))
    (etaf-agenda-create-stage model pid name)))

;;;###autoload
(defun etaf-agenda-view-today ()
  "Show the Today page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--current) 'today))

;;;###autoload
(defun etaf-agenda-view-calendar ()
  "Show the Calendar page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--current) 'calendar))

;;;###autoload
(defun etaf-agenda-view-list ()
  "Show the List page."
  (interactive)
  (let ((model (etaf-agenda--current)))
    (etaf-agenda-set-view model 'list)
    (when-let* ((sel (etaf-value (plist-get model :selected))))
      (etaf-agenda--reveal-row sel))))

;;;###autoload
(defun etaf-agenda-view-project ()
  "Show the Projects page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--current) 'project))

;;;###autoload
(defun etaf-agenda-view-habits ()
  "Show the Habits page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--current) 'habits))

;;;###autoload
(defun etaf-agenda-view-review ()
  "Show the Review page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--current) 'review))

(add-hook 'etaf-agenda--language-change-hook
          (lambda ()
            (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name)))
              (with-current-buffer buf
                (when-let* ((m (ignore-errors (etaf-agenda--current)))
                            (lref (plist-get m :language)))
                  (etaf-set-value lref (etaf-agenda-current-language)))))))

(defun etaf-agenda--sync-theme-cursor (&rest _)
  "Keep cursor hidden in `*Agenda*' across theme switches unless typing."
  (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name)))
    (with-current-buffer buf
      (let ((rt (etaf-agenda--runtime)))
        (unless (and rt (etaf-text-input-active-p rt))
          (setq-local cursor-type nil))))))

(add-hook 'enable-theme-functions #'etaf-agenda--sync-theme-cursor)
(add-hook 'disable-theme-functions #'etaf-agenda--sync-theme-cursor)

(provide 'etaf-agenda-app)
;;; etaf-agenda-app.el ends here
