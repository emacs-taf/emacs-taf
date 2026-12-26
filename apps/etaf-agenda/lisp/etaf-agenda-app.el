;;; etaf-agenda-app.el --- Application shell and interactive commands of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the Emacs buffer, mount lifecycle, display-table hygiene, viewport
;; synchronization and public interactive commands of `etaf-agenda'.  All
;; state is buffer-local through `etaf-app-state' (no leaked global singleton).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-theme)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-store)
(require 'etaf-agenda-query)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-model-ops)
(require 'etaf-agenda-model-capture)
(require 'etaf-agenda-keys)
(require 'etaf-agenda-views)
(require 'etaf-agenda-prompts)
(require 'etaf-agenda-commands)

;;; ---------------------------------------------------------------------------
;;; Buffer hygiene & viewport sync
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--prepare-buffer (buffer)
  "Clear BUFFER's truncation glyph, hide cursor, and set 1px right fringe."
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

(defun etaf-agenda--sync-window (model window)
  "Sync MODEL's viewport dimensions from WINDOW using `etaf-display-metrics'."
  (when (window-live-p window)
    (let* ((rt (etaf-agenda--runtime))
           (mounted (and rt (etaf-runtime-mounted-p rt)))
           (metrics (when mounted (etaf-display-metrics rt)))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (/ (window-body-width window t)
                             (max 1 (window-body-width window))))))
           (lh (max 1 (or (plist-get metrics :line-height)
                          (/ (window-body-height window t)
                             (max 1 (window-body-height window))))))
           (vp (when mounted (etaf-runtime-window-viewport rt)))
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

;;; ---------------------------------------------------------------------------
;;; Public entry commands
;;; ---------------------------------------------------------------------------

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
                              (etaf-agenda--maybe-current existing)))
         (existing-file (and existing-state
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
             (handlers (etaf-agenda--build-handlers
                        model
                        (lambda () (call-interactively #'etaf-agenda-capture))
                        #'etaf-agenda-close))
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
  (let* ((live (etaf-agenda--maybe-current))
         (file (or (and live (plist-get (plist-get live :store) :file))
                   etaf-agenda-database-file))
         (dir (file-name-directory file))
         (db-ok (etaf-db-available-p)))
    (list :required
          (list (list "sqlite" db-ok
                      (if db-ok
                          "Built-in Emacs SQLite support active."
                        "Rebuild Emacs 29+ with --with-sqlite3.")))
          :optional nil
          :file file
          :directory (and dir (file-exists-p dir))
          :writable (file-writable-p (or (and (file-exists-p file) file) dir))
          :entries (and db-ok
                        (file-exists-p file)
                        (condition-case nil
                            (let ((store (etaf-agenda--store-open file)))
                              (unwind-protect
                                  (etaf-agenda--store-count-active-entries store)
                                (etaf-agenda--store-close store)))
                          ((etaf-db-error sqlite-error file-error) nil))))))

;;;###autoload
(defun etaf-agenda-state (&optional file)
  "Return a plain read-only snapshot plist of the agenda database.
Reads the open `*Agenda*' buffer when FILE is nil (or matches its database),
and otherwise inspects FILE (default `etaf-agenda-database-file') directly.
Keys are `:file', `:open', `:view', `:query', `:areas', `:projects',
`:entries' and `:habits'."
  (let* ((buf (etaf-app-buffer etaf-agenda-buffer-name))
         (live (or (etaf-agenda--maybe-current)
                   (and (buffer-live-p buf) (etaf-agenda--maybe-current buf))))
         (live-file (and live (plist-get (plist-get live :store) :file)))
         (target (expand-file-name (or file live-file etaf-agenda-database-file)))
         (use-live (and live live-file (equal (expand-file-name live-file) target)))
         (plan (and use-live (etaf-agenda-plan live))))
    (cl-flet ((read-store (store)
                (let* ((db (etaf-agenda--store-db store))
                       (containers (etaf-db-select
                                    db 'containers
                                    :where '(or (is-null :deleted) (= :deleted 0))
                                    :order-by '((:sort . asc) (:id . asc))))
                       (rows (etaf-db-select
                              db 'entries
                              :where '(or (is-null :deleted) (= :deleted 0))
                              :order-by '((:scheduled . asc) (:at . asc) (:id . asc))
                              :limit 200)))
                  (list :areas (seq-filter (lambda (c) (equal (plist-get c :kind) "area")) containers)
                        :projects (seq-filter (lambda (c) (equal (plist-get c :kind) "project")) containers)
                        :entries (seq-filter (lambda (e) (null (plist-get e :habit_target))) rows)
                        :habits (seq-filter (lambda (e) (not (null (plist-get e :habit_target)))) rows)))))
      (let ((data (cond (use-live (read-store (plist-get live :store)))
                        ((file-exists-p target)
                         (let ((st (etaf-agenda--store-open target)))
                           (unwind-protect (read-store st) (etaf-agenda--store-close st))))
                        (t '(:areas nil :projects nil :entries nil :habits nil)))))
        (append (list :file target
                      :open (and use-live t)
                      :view (and plan (plist-get plan :view))
                      :query (and plan (plist-get plan :query)))
                data)))))

;;;###autoload
(defun etaf-agenda-capture (text)
  "Add one entry from natural-language TEXT and return its title.
Works both inside an agenda buffer and globally from any Emacs buffer."
  (interactive (list (read-string (etaf-agenda-tr "Capture: "))))
  (let ((trimmed (string-trim (or text ""))))
    (unless (string-empty-p trimmed)
      (let* ((local-model (etaf-agenda--maybe-current))
             (open-model (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name)))
                           (etaf-agenda--maybe-current buf)))
             (open-file (and open-model (plist-get (plist-get open-model :store) :file)))
             (live-model (or local-model
                             (and open-model open-file
                                  (equal (expand-file-name open-file)
                                         (expand-file-name etaf-agenda-database-file))
                                  open-model)))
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

(defun etaf-agenda--ensure-live-model ()
  "Return open `*Agenda*' model (mounting `*Agenda*' in background if needed)."
  (or (etaf-agenda--maybe-current)
      (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name))
                  (m (etaf-agenda--maybe-current buf))
                  (f (plist-get (plist-get m :store) :file))
                  ((equal (expand-file-name f)
                          (expand-file-name etaf-agenda-database-file))))
        m)
      (let ((buf (save-window-excursion (etaf-agenda-open))))
        (etaf-agenda--maybe-current buf))))

(defun etaf-agenda--find-entry-id (model id-or-title)
  "Resolve active non-habit entry ID matching ID-OR-TITLE in MODEL."
  (let* ((needle (string-trim (format "%s" (or id-or-title ""))))
         (entries (plist-get (etaf-agenda--read model) :entries))
         exact partial)
    (when (string-empty-p needle)
      (user-error "Entry ID or title cannot be empty"))
    (if (gethash needle entries)
        needle
      (maphash
       (lambda (id row)
         (when (and (or (null (plist-get row :deleted))
                        (eql (plist-get row :deleted) 0))
                    (null (plist-get row :habit_target)))
           (let ((title (or (plist-get row :title) "")))
             (cond ((equal title needle) (push id exact))
                   ((string-search needle title) (push id partial))))))
       entries)
      (or (car (nreverse exact))
          (car (nreverse partial))
          (user-error "No active agenda entry matching %S" needle)))))

;;;###autoload
(defun etaf-agenda-complete (id-or-title &optional reopen)
  "Mark active entry matching ID-OR-TITLE `\"done\"' (or `\"open\"' with REOPEN)."
  (interactive (list (read-string (etaf-agenda-tr "Complete entry (ID or title): "))))
  (let* ((model (etaf-agenda--ensure-live-model))
         (id (etaf-agenda--find-entry-id model id-or-title))
         (status (if reopen "open" "done")))
    (etaf-agenda-set-status model id status)
    id))

;;;###autoload
(defun etaf-agenda-delete (id-or-title)
  "Soft-delete active entry matching ID-OR-TITLE and return its entry ID."
  (interactive (list (read-string (etaf-agenda-tr "Delete entry (ID or title): "))))
  (let* ((model (etaf-agenda--ensure-live-model))
         (id (etaf-agenda--find-entry-id model id-or-title)))
    (etaf-agenda-delete-entry model id)
    id))

;;;###autoload
(defun etaf-agenda-add-area (name)
  "Create a new area named NAME in the agenda."
  (interactive (list (read-string (etaf-agenda-tr "New area name: "))))
  (etaf-agenda-create-area (etaf-agenda--ensure-live-model) name))

;;;###autoload
(defun etaf-agenda-add-project (name &optional goal)
  "Create a new project named NAME (with optional GOAL) in the agenda."
  (interactive (list (read-string (etaf-agenda-tr "New project name: "))
                     (read-string (etaf-agenda-tr "Project goal (optional): "))))
  (etaf-agenda-create-project (etaf-agenda--ensure-live-model) name nil
                              (unless (string-empty-p (string-trim (or goal ""))) goal)))

;;;###autoload
(defun etaf-agenda-add-stage (name)
  "Create a new stage named NAME in the current project."
  (interactive (list (read-string (etaf-agenda-tr "New stage name: "))))
  (let* ((model (etaf-agenda--ensure-live-model))
         (pid (plist-get (etaf-agenda-plan model) :project)))
    (etaf-agenda-create-stage model pid name)))

;;;###autoload
(defun etaf-agenda-view-today ()
  "Show the Today page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--ensure-live-model) 'today))

;;;###autoload
(defun etaf-agenda-view-calendar ()
  "Show the Calendar page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--ensure-live-model) 'calendar))

;;;###autoload
(defun etaf-agenda-view-list ()
  "Show the List page."
  (interactive)
  (let ((model (etaf-agenda--ensure-live-model)))
    (etaf-agenda-set-view model 'list)
    (when-let* ((sel (etaf-value (plist-get model :selected))))
      (etaf-agenda--reveal-row sel))))

;;;###autoload
(defun etaf-agenda-view-project ()
  "Show the Projects page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--ensure-live-model) 'project))

;;;###autoload
(defun etaf-agenda-view-habits ()
  "Show the Habits page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--ensure-live-model) 'habits))

;;;###autoload
(defun etaf-agenda-view-review ()
  "Show the Review page."
  (interactive)
  (etaf-agenda-set-view (etaf-agenda--ensure-live-model) 'review))

(add-hook 'etaf-agenda--language-change-hook
          (lambda ()
            (when-let* ((buf (etaf-app-buffer etaf-agenda-buffer-name))
                        (m (etaf-agenda--maybe-current buf))
                        (lref (plist-get m :language)))
              (etaf-set-value lref (etaf-agenda-current-language)))))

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
