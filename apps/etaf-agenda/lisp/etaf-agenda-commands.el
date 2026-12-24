;;; etaf-agenda-commands.el --- Draft keyboard actions and shell handlers of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Interactive keyboard/mouse callback wiring for `etaf-agenda': Smart Capture
;; 2D chip actions, directional navigation dispatch, Host `:keys' handlers and
;; `etaf-agenda-shell' callback plists.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-layout)
(require 'etaf-agenda-date)
(require 'etaf-agenda-parse)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-model-ops)
(require 'etaf-agenda-model-capture)
(require 'etaf-agenda-model-draft)
(require 'etaf-agenda-prompts)

;;; ---------------------------------------------------------------------------
;;; Smart Capture 2D row actions & keyboard dispatch
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--draft-action-custom-date (model chip)
  "Prompt for a custom scheduled date on MODEL's capture CHIP."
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
   chip))

(defun etaf-agenda--draft-action-custom-time (model chip)
  "Prompt for a custom time slot on MODEL's capture CHIP."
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

(defun etaf-agenda--draft-run-action (model chip action)
  "Execute explicit prompt ACTION (`:custom-date', `:new-area', etc.) on CHIP."
  (pcase action
    (:custom-date (etaf-agenda--draft-action-custom-date model chip))
    (:custom-time (etaf-agenda--draft-action-custom-time model chip))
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
  "Activate or toggle the highlighted option on MODEL's focused 2D row."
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
  "Handle 2D arrow navigation inside MODEL's capture bar for DIR."
  (let ((chip (etaf-value (plist-get model :draft-chip))))
    (cond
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
          ('left (etaf-agenda-draft-move-col model chip -1))
          ('right (etaf-agenda-draft-move-col model chip 1)))))))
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

(defun etaf-agenda--draft-row-keys (model chip-keys)
  "Build the keymap list for MODEL's 2D attribute rows extending CHIP-KEYS."
  (let ((digit-keys
         (mapcar (lambda (d)
                   (list (number-to-string d)
                         (lambda () (interactive) (etaf-agenda--draft-pick-digit model d))
                         (format "Pick #%d" d)))
                 '(1 2 3 4 5 6 7 8 9)))
        (reset-fn (lambda () (interactive)
                    (let ((ch (etaf-value (plist-get model :draft-chip))))
                      (when (and ch (not (eq ch 'trigger)))
                        (etaf-agenda-draft-reset-chip model ch)))))
        (edit-fn (lambda () (interactive) (etaf-agenda--draft-enter-title model))))
    (append
     chip-keys digit-keys
     (list
      (list "+" (lambda () (interactive)
                  (pcase (etaf-value (plist-get model :draft-chip))
                    ((or 'date 'more) (etaf-agenda-draft-step-date model 1))
                    ('area (etaf-agenda--draft-run-action model 'area :new-area))
                    ('project (etaf-agenda--draft-run-action model 'project :new-project))
                    ('tags (etaf-agenda--draft-run-action model 'tags :new-tag))))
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
      (list "i" edit-fn (etaf-agenda-tr "Edit title"))
      (list "e" edit-fn (etaf-agenda-tr "Edit title"))
      (list "DEL" reset-fn (etaf-agenda-tr "Reset chip"))
      (list "<backspace>" reset-fn (etaf-agenda-tr "Reset chip"))))))

(defun etaf-agenda--draft-input-keys (model next-fn)
  "Build the keymap list for MODEL's capture text input with NEXT-FN."
  (list (list "C-<return>" next-fn (etaf-agenda-tr "Create & next"))
        (list "M-<return>" next-fn (etaf-agenda-tr "Create & next"))
        (list "C-n" (lambda () (interactive) (etaf-agenda--draft-step-trigger model 1))
              (etaf-agenda-tr "Next candidate"))
        (list "C-p" (lambda () (interactive) (etaf-agenda--draft-step-trigger model -1))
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
              (etaf-agenda-tr "Set repeat"))))

(defun etaf-agenda--draft-on-blur (model)
  "Handle blur on MODEL's inline capture input (Escape cancels, Tab expands)."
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

(defun etaf-agenda--build-draft-actions (model)
  "Return the interactive callback & completion plist for Smart Capture."
  (let* ((ret-fn (lambda () (interactive) (etaf-agenda--draft-return-key model)))
         (next-fn (lambda () (interactive) (etaf-agenda--draft-submit-next model)))
         (space-fn (lambda () (interactive) (etaf-agenda--draft-activate-current model)))
         (chip-keys (list (list "RET" ret-fn (etaf-agenda-tr "Create entry"))
                          (list "<return>" ret-fn (etaf-agenda-tr "Create entry"))
                          (list "C-<return>" next-fn (etaf-agenda-tr "Create & next"))
                          (list "M-<return>" next-fn (etaf-agenda-tr "Create & next"))
                          (list "SPC" space-fn (etaf-agenda-tr "Choose option")))))
    (list
     :capf (list (lambda () (etaf-agenda--draft-capf model)))
     :keys (etaf-agenda--draft-input-keys model next-fn)
     :chip-keys chip-keys
     :row-keys (etaf-agenda--draft-row-keys model chip-keys)
     :on-direction (lambda (dir) (etaf-agenda--draft-on-direction model dir))
     :on-focus-title (lambda () (etaf-set-value (plist-get model :draft-chip) nil))
     :on-edit-title (lambda () (etaf-agenda--draft-enter-title model))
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
     :on-blur (lambda (&optional _text) (etaf-agenda--draft-on-blur model))
     :on-cycle-kind (lambda () (etaf-agenda--draft-cycle-kind model))
     :on-cycle-priority (lambda () (etaf-agenda--draft-cycle-priority model))
     :on-pick-date (lambda () (etaf-agenda--draft-pick-date model))
     :on-pick-time (lambda () (etaf-agenda--draft-pick-time model))
     :on-pick-area (lambda () (etaf-agenda--draft-pick-area model))
     :on-pick-project (lambda () (etaf-agenda--draft-pick-project model))
     :on-pick-tags (lambda () (etaf-agenda--draft-pick-tags model))
     :on-pick-recurrence (lambda () (etaf-agenda--draft-pick-recurrence model)))))

;;; ---------------------------------------------------------------------------
;;; Direction protocol, activation & helper commands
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
         ((or 'up 'down)
          (let ((before (etaf-value (plist-get model :selected)))
                (after (etaf-agenda-move-row model (if (eq direction 'up) -1 1))))
            (if (equal before after) 'release 'handled)))
         (_ 'release)))
      (_
       (pcase direction
         ((or 'up 'down)
          (let ((before (etaf-value (plist-get model :selected)))
                (after (etaf-agenda-move-row model (if (eq direction 'up) -1 1))))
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
          ((etaf-event-error etaf-runtime-error user-error)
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

(defun etaf-agenda--shift-calendar-period (model delta)
  "Shift MODEL by DELTA years/weeks/months according to active Calendar mode."
  (if (eq (etaf-value (plist-get model :view)) 'calendar)
      (pcase (etaf-value (plist-get model :calendar-mode))
        ('year (etaf-agenda-shift-year model delta))
        ('week (etaf-agenda-shift-day model (* 7 delta)))
        (_ (etaf-agenda-shift-month model delta)))
    (etaf-agenda-shift-month model delta)))

(defun etaf-agenda--switch-view (model view)
  "Switch MODEL to VIEW and move focus onto the selected main row."
  (etaf-agenda-set-view model view)
  (when-let* ((sel (etaf-value (plist-get model :selected))))
    (etaf-agenda--reveal-row sel)))

(defun etaf-agenda--page-scroll (model dir)
  "Move selection and scroll main pane by half a viewport in DIR (+1 or -1)."
  (let* ((step (* dir (max 6 (/ (max 12 (etaf-value (plist-get model :height))) 2))))
         (id (etaf-agenda-move-row model step)))
    (when-let* ((rt (etaf-agenda--runtime)))
      (when (etaf-runtime-mounted-p rt)
        (condition-case nil
            (etaf-scroll-by rt 'etaf-agenda-main step)
          ((etaf-event-error etaf-runtime-error) nil))))
    (when id (etaf-agenda--reveal-row id))))

(defun etaf-agenda--open-item-actions (model)
  "Toggle or open the inline item action menu for MODEL's active row."
  (when-let* ((rt (etaf-agenda--runtime)))
    (when (etaf-runtime-mounted-p rt)
      (if (etaf-item-actions-active-target rt)
          (etaf-item-actions-close rt t)
        (or (condition-case nil
                (etaf-item-actions-open-current rt)
              ((etaf-event-error etaf-runtime-error user-error) nil))
            (when-let* ((sel (etaf-value (plist-get model :selected))))
              (condition-case nil
                  (etaf-item-actions-open (intern (concat "agenda-row-" sel)) rt)
                ((etaf-event-error etaf-runtime-error user-error) nil))))))))

(defun etaf-agenda--begin-draft-and-focus (model &optional target stage-id)
  "Open inline capture draft in MODEL and focus its text input."
  (etaf-agenda-begin-draft model target stage-id)
  (when-let* ((rt (etaf-agenda--runtime)))
    (condition-case nil
        (etaf-scroll-into-view rt 'etaf-agenda-draft-row)
      ((etaf-event-error etaf-runtime-error) nil))
    (unless (etaf-text-input-active-p rt)
      (condition-case nil
          (etaf-text-input-begin rt 'etaf-agenda-draft)
        (etaf-event-error nil)))))

(defun etaf-agenda--begin-edit-and-focus (model &optional id)
  "Start inline title editing in MODEL for ID (or selected) and focus input."
  (etaf-agenda-begin-edit model id)
  (when-let* ((rt (etaf-agenda--runtime)))
    (unless (etaf-text-input-active-p rt)
      (condition-case nil
          (etaf-text-input-begin rt 'etaf-agenda-edit)
        (etaf-event-error nil)))))

(defun etaf-agenda--end-body-edit (mode)
  "End active text input in MODE (`blur' or `cancel') if mounted and active."
  (when-let* ((rt (etaf-agenda--runtime)))
    (when (etaf-text-input-active-p rt)
      (condition-case nil
          (etaf-text-input-end mode)
        (etaf-event-error nil)))))

;;; ---------------------------------------------------------------------------
;;; Build shell bindings & callbacks
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--build-nav-handlers (model)
  "Return view/row/day navigation handlers for MODEL's Host `:keys'."
  (list
   :view-today (lambda () (etaf-agenda--switch-view model 'today))
   :view-calendar (lambda () (etaf-agenda--switch-view model 'calendar))
   :view-list (lambda () (etaf-agenda--switch-view model 'list))
   :view-project (lambda () (etaf-agenda--switch-view model 'project))
   :view-habits (lambda () (etaf-agenda--switch-view model 'habits))
   :view-review (lambda () (etaf-agenda--switch-view model 'review))
   :next-row (lambda () (when-let* ((id (etaf-agenda-move-row model 1)))
                          (etaf-agenda--reveal-row id)))
   :prev-row (lambda () (when-let* ((id (etaf-agenda-move-row model -1)))
                          (etaf-agenda--reveal-row id)))
   :next-group (lambda () (when-let* ((id (etaf-agenda-jump-group model 1)))
                            (etaf-agenda--reveal-row id)))
   :prev-group (lambda () (when-let* ((id (etaf-agenda-jump-group model -1)))
                            (etaf-agenda--reveal-row id)))
   :page-down (lambda () (etaf-agenda--page-scroll model 1))
   :page-up (lambda () (etaf-agenda--page-scroll model -1))
   :quick-jump (lambda ()
                 (when-let* ((rt (etaf-agenda--runtime)))
                   (when (etaf-runtime-mounted-p rt)
                     (unless (memq (etaf-active-pane rt) '(main sidebar rail))
                       (condition-case nil
                           (etaf-pane-focus 'main rt)
                         ((etaf-event-error etaf-runtime-error user-error) nil)))
                     (etaf-quick-jump t rt))))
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
   :toggle-cal-mode (lambda () (etaf-agenda-toggle-calendar-mode model))))

(defun etaf-agenda--build-handlers (model on-capture on-close)
  "Return the command handler plist for MODEL's root Host `:keys'."
  (append
   (etaf-agenda--build-nav-handlers model)
   (list
    :add (lambda () (etaf-agenda--begin-draft-and-focus model))
    :capture on-capture
    :edit (lambda ()
            (if-let* ((sb-target (etaf-agenda--focused-sidebar-container)))
                (if (eq (car sb-target) 'project)
                    (etaf-agenda--prompt-edit-project model (cdr sb-target))
                  (etaf-agenda--prompt-rename-container model (cdr sb-target)))
              (etaf-agenda--begin-edit-and-focus model)))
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
    :item-actions (lambda () (etaf-agenda--open-item-actions model))
    :command-palette (lambda ()
                       (when-let* ((rt (etaf-agenda--runtime)))
                         (etaf-palette rt)))
    :switch-theme (lambda () (etaf-agenda--pick-theme model))
    :switch-language (lambda () (etaf-agenda--pick-language model))
    :close on-close)))

(defun etaf-agenda--build-inspector-actions (model)
  "Return the entry/inspector mutation callback plist for MODEL."
  (list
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
   :on-edit-title (lambda (id) (etaf-agenda--begin-edit-and-focus model id))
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
                     (etaf-agenda--end-body-edit 'blur)
                     (etaf-agenda-submit-body-edit model text))
   :on-cancel-body (lambda (&optional _text)
                     (etaf-agenda--end-body-edit 'cancel)
                     (etaf-set-value (plist-get model :inspector-body-editing) nil))
   :on-migrate (lambda (id) (etaf-agenda-migrate-entry model id))
   :on-drop (lambda (id) (etaf-agenda-drop-entry model id))
   :on-delete (lambda (id) (etaf-agenda-delete-entry model id))))

(defun etaf-agenda--build-actions (model)
  "Return the UI callback plist passed into `etaf-agenda-shell'."
  (append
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
    :on-new (lambda () (etaf-agenda--begin-draft-and-focus model))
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
                            (etaf-agenda--begin-draft-and-focus model 'project sid))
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
    :on-clear-area (lambda () (etaf-agenda-select-area model 'all)))
   (etaf-agenda--build-inspector-actions model)))

(provide 'etaf-agenda-commands)
;;; etaf-agenda-commands.el ends here
