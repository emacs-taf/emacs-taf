;;; etaf-agenda-model-draft.el --- Inline triggers and 2D option rows of etaf-agenda -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure-keyboard `@'/`+'/`#' inline trigger completion and 2D attribute row
;; specifications, selection and navigation for `etaf-agenda' capture bars.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-agenda-i18n)
(require 'etaf-agenda-date)
(require 'etaf-agenda-query)
(require 'etaf-agenda-query-views)
(require 'etaf-agenda-model)
(require 'etaf-agenda-model-nav)
(require 'etaf-agenda-model-capture)

;;; ---------------------------------------------------------------------------
;;; Visible 2D rows & `@'/`+'/`#' candidate triggers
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

(defun etaf-agenda--trigger-container-cands
    (snapshot kind cand-kind new-kind query create-fmt prompt-action)
  "Return inline trigger candidates for container KIND matching QUERY."
  (let* ((items (etaf-agenda--active-containers snapshot kind))
         (hits (etaf-agenda--rank-matches query items (lambda (c) (plist-get c :name))))
         (exact (and (not (string-empty-p query))
                     (seq-find (lambda (c)
                                 (string-equal-ignore-case
                                  (or (plist-get c :name) "") query))
                               items)))
         (base (mapcar (lambda (c)
                         (list :kind cand-kind
                               :id (plist-get c :id)
                               :name (plist-get c :name)
                               :label (plist-get c :name)))
                       hits)))
    (cond
     ((and (not (string-empty-p query))
           (not exact)
           (not (string-match-p "[ \t]" query)))
      (append base (list (list :kind new-kind
                               :name query
                               :label (etaf-agenda-tr create-fmt query)))))
     ((string-empty-p query)
      (append base (list (list :kind 'prompt-action
                               :action prompt-action
                               :dim t
                               :label (etaf-agenda-tr "+ New")))))
     (t base))))

(defun etaf-agenda--trigger-tag-cands (snapshot eff query)
  "Return inline `#tag' trigger candidates from SNAPSHOT and EFF for QUERY."
  (let* ((cur-tags (plist-get eff :tags))
         (known (seq-remove (lambda (tg) (member tg cur-tags))
                            (etaf-agenda--known-tags snapshot)))
         (hits (etaf-agenda--rank-matches query known #'identity))
         (exact (and (not (string-empty-p query))
                     (seq-find (lambda (tg) (string-equal-ignore-case tg query))
                               (append known cur-tags))))
         (base (mapcar (lambda (tg)
                         (list :kind 'tag :name tg :label (concat "#" tg)))
                       hits)))
    (cond
     ((and (not (string-empty-p query))
           (not exact)
           (not (string-match-p "[ \t]" query)))
      (append base (list (list :kind 'tag :name query :label (concat "#" query)))))
     ((string-empty-p query)
      (append base (list (list :kind 'prompt-action
                               :action :new-tag
                               :dim t
                               :label (etaf-agenda-tr "+ tag")))))
     (t base))))

(defun etaf-agenda-draft-inline-trigger (model)
  "Return active trailing `@', `+' or `#' candidate state for MODEL's `:draft'.
Works after start-of-line, spaces, punctuation, or non-ASCII CJK characters
so typing `测试@' triggers immediately without needing a space."
  (let ((active-row (etaf-value (plist-get model :draft-chip))))
    (when (or (null active-row) (eq active-row 'trigger))
      (let ((raw (or (etaf-value (plist-get model :draft)) "")))
        (when-let* (((string-match
                      "\\(?:\\`\\|[^[:ascii:]]\\|[ \t,;，；。！？、（）()]\\)\\([@+#]\\)\\([^@+#\n]*\\)\\'"
                      raw))
                    (sigil (match-string 1 raw))
                    (raw-query (match-string 2 raw))
                    (tok-beg (match-beginning 1))
                    ((or (string-empty-p raw-query)
                         (not (string-match-p "\\`[ \t]" raw-query)))))
          (let* ((query (string-trim-right raw-query))
                 (snapshot (etaf-agenda--read model))
                 (eff (etaf-agenda-effective-draft model))
                 (cands
                  (pcase sigil
                    ("@" (etaf-agenda--trigger-container-cands
                          snapshot "area" 'area 'new-area query "+ Create @%s" :new-area))
                    ("+" (etaf-agenda--trigger-container-cands
                          snapshot "project" 'project 'new-project query "+ Create +%s" :new-project))
                    ("#" (etaf-agenda--trigger-tag-cands snapshot eff query)))))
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
           (sep (if (string-empty-p head) "" " "))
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

;;; ---------------------------------------------------------------------------
;;; 2D attribute chip row specifications
;;; ---------------------------------------------------------------------------

(defun etaf-agenda--chip-spec-kind (eff)
  "Build `kind' 2D attribute row spec for draft EFF."
  (let ((habit (plist-get eff :habit))
        (kind (or (plist-get eff :kind) "task")))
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
                      :selected (and (not habit) (equal kind "question")))))))

(defun etaf-agenda--chip-spec-freq (eff)
  "Build `freq' 2D attribute row spec for draft EFF."
  (let ((h (or (plist-get eff :habit) 7)))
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

(defun etaf-agenda--chip-spec-date (eff today)
  "Build `date' 2D attribute row spec for draft EFF relative to TODAY."
  (let* ((date (plist-get eff :date))
         (tom (etaf-agenda--shift today 1))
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

(defun etaf-agenda--chip-spec-time (eff)
  "Build `time' 2D attribute row spec for draft EFF."
  (let* ((at (plist-get eff :at))
         (end (plist-get eff :end))
         (presets '(930 1400 1600 2000))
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

(defun etaf-agenda--chip-spec-priority (eff)
  "Build `priority' 2D attribute row spec for draft EFF."
  (let ((prio (plist-get eff :priority)))
    (list :chip 'priority
          :label (etaf-agenda-tr "Priority")
          :options
          (list (list :key :none :label (etaf-agenda-tr "None")
                      :selected (null prio) :quiet-default t)
                (list :key 1 :label "P1" :fg :danger :bg :danger-soft
                      :selected (eql prio 1))
                (list :key 2 :label "P2" :fg :warning :bg :warning-soft
                      :selected (eql prio 2))
                (list :key 3 :label "P3" :selected (eql prio 3))))))

(defun etaf-agenda--chip-spec-area (snapshot eff)
  "Build `area' 2D attribute row spec from SNAPSHOT and draft EFF."
  (let ((area-name (plist-get eff :area-name))
        (areas (seq-take (etaf-agenda--active-containers snapshot "area") 7)))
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

(defun etaf-agenda--chip-spec-project (snapshot eff)
  "Build `project' 2D attribute row spec from SNAPSHOT and draft EFF."
  (let* ((proj-val (plist-get eff :project))
         (proj-name (plist-get eff :project-name))
         (stage-name (plist-get eff :stage-name))
         (projs (seq-take (etaf-agenda--active-containers snapshot "project") 5))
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

(defun etaf-agenda--chip-spec-tags (snapshot eff)
  "Build `tags' 2D attribute row spec from SNAPSHOT and draft EFF."
  (let* ((tags (plist-get eff :tags))
         (all-tags (seq-take (cl-remove-duplicates
                              (append tags (etaf-agenda--known-tags snapshot))
                              :test #'equal :from-end t)
                             8)))
    (list :chip 'tags
          :label (etaf-agenda-tr "Tags")
          :multi t
          :options
          (append
           (mapcar (lambda (tg)
                     (list :key tg
                           :label (concat "#" tg)
                           :selected (and (member tg tags) t)))
                   all-tags)
           (list (list :key :new :label (etaf-agenda-tr "+ tag")
                       :action :new-tag :dim t))))))

(defun etaf-agenda--chip-spec-more (eff)
  "Build `more' 2D attribute row spec for draft EFF."
  (let ((at (plist-get eff :at))
        (end (plist-get eff :end))
        (est (plist-get eff :estimate))
        (rec (plist-get eff :recurrence))
        (dl (plist-get eff :deadline)))
    (list :chip 'more
          :label (etaf-agenda-tr "Row:More")
          :multi t
          :options
          (list (list :key :slot-est
                      :label (if est
                                 (etaf-agenda-tr "Est: %s"
                                                 (etaf-agenda--short-duration-label est))
                               (etaf-agenda-tr "+ Est"))
                      :fg :info :bg :info-soft :selected (not (null est)))
                (list :key :slot-rec
                      :label (if rec
                                 (etaf-agenda-tr "Repeat: %s"
                                                 (etaf-agenda-recurrence-label rec))
                               (etaf-agenda-tr "No repeat"))
                      :fg :info :bg :info-soft :selected (not (null rec)))
                (list :key :slot-time
                      :label (if at
                                 (etaf-agenda-tr "Time: %s"
                                                 (etaf-agenda--time-range-label at end))
                               (etaf-agenda-tr "+ Time"))
                      :fg :info :bg :info-soft :selected (not (null at)))
                (list :key :slot-due
                      :label (if dl
                                 (etaf-agenda-tr "Due: %s"
                                                 (etaf-agenda--short-date-label dl))
                               (etaf-agenda-tr "+ Due"))
                      :fg :warning :bg :warning-soft :selected (not (null dl)))))))

(defun etaf-agenda-draft-chip-spec (model chip &optional base-day)
  "Return the borderless 2D attribute row specification for CHIP in MODEL."
  (let* ((snapshot (etaf-agenda--read model))
         (eff (etaf-agenda-effective-draft model base-day))
         (today (etaf-agenda--today)))
    (pcase chip
      ('kind (etaf-agenda--chip-spec-kind eff))
      ('freq (etaf-agenda--chip-spec-freq eff))
      ('date (etaf-agenda--chip-spec-date eff today))
      ('time (etaf-agenda--chip-spec-time eff))
      ('priority (etaf-agenda--chip-spec-priority eff))
      ('area (etaf-agenda--chip-spec-area snapshot eff))
      ('project (etaf-agenda--chip-spec-project snapshot eff))
      ('tags (etaf-agenda--chip-spec-tags snapshot eff))
      ('more (etaf-agenda--chip-spec-more eff)))))

;;; ---------------------------------------------------------------------------
;;; 2D row navigation & option application
;;; ---------------------------------------------------------------------------

(defun etaf-agenda-draft-selected-col (model row &optional base-day)
  "Return the 0-based active option column index on 2D ROW in MODEL."
  (let* ((spec (etaf-agenda-draft-chip-spec model row base-day))
         (opts (plist-get spec :options)))
    (or (cl-position-if (lambda (o) (plist-get o :selected)) opts) 0)))

(defun etaf-agenda--draft-cycle-more-slot (model slot &optional base-day)
  "Cycle preset values in place for `'more' sub-slot SLOT (0..3) in MODEL."
  (let* ((eff (etaf-agenda-effective-draft model base-day))
         (today (etaf-agenda--today)))
    (etaf-set-value (plist-get model :draft-match-idx) slot)
    (pcase slot
      (0
       (let* ((cur (plist-get eff :estimate))
              (next (pcase cur
                      ('nil 15) (15 30) (30 45) (45 60) (60 120) (_ :none))))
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
                      ('nil 930) (930 1400) (1400 1600) (1600 2000) (_ :none))))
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
        ('freq (etaf-agenda-set-draft-prop model :habit k))
        ('date (etaf-agenda-set-draft-prop model :date k))
        ('time
         (unless (eq k :keep-time)
           (etaf-batch
            (etaf-agenda-set-draft-prop model :at k)
            (etaf-agenda-set-draft-prop model :end :none))))
        ('priority (etaf-agenda-set-draft-prop model :priority k))
        ('area (etaf-agenda-set-draft-prop model :area k))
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
  "Move horizontal cursor on 2D ROW by DELTA (`-1' or `1') in MODEL.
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
  "Activate or toggle the highlighted option on 2D ROW (`Space') in MODEL."
  (let* ((spec (etaf-agenda-draft-chip-spec model row base-day))
         (opts (plist-get spec :options)))
    (when opts
      (let* ((cur (mod (max 0 (or (etaf-value (plist-get model :draft-match-idx)) 0))
                       (length opts)))
             (opt (nth cur opts)))
        (etaf-agenda-draft-apply-option model row opt base-day)))))

(defun etaf-agenda-draft-step-date (model delta &optional base-day)
  "Shift MODEL's draft scheduled date (or `'more' deadline) by DELTA days."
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
  "Reset focused CHIP row on MODEL's draft back to its cleared/default state."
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

(provide 'etaf-agenda-model-draft)
;;; etaf-agenda-model-draft.el ends here
