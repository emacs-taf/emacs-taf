;;; etaf-platform-regression-tests.el --- Platform regression tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API regression tests covering database, animation, dual-theme,
;; keys/help/jump/pane/events/field/behavior/app, data, CLI service,
;; process, drop-zone, SVG, and performance fixes.

;;; Code:

(require 'cl-lib)
(require 'etaf-test-support)

;;;; Helpers

(defun etaf-preg--wait (pred &optional seconds)
  "Wait up to SECONDS (default 3) until PRED returns non-nil."
  (let ((deadline (+ (float-time) (or seconds 3.0))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (sleep-for 0.02)))
  (funcall pred))

(defun etaf-preg--find-node (nodes pred)
  "Find first inspect tree node in NODES matching PRED."
  (cl-some (lambda (node)
             (if (funcall pred node)
                 node
               (etaf-preg--find-node (plist-get node :children) pred)))
           nodes))

;;;; CRIT-08, CRIT-09, H7, M2: Database & SQLite store

(ert-deftest etaf-preg-db-payload-hash-table-and-nested-cons-plist ()
  "DB store handles hash-table payloads and ignores nested cons in plists."
  (skip-unless (etaf-db-available-p))
  (let* ((schema (etaf-db-define-schema
                  'etaf-preg-payload
                  :version 1
                  :tables
                  '((:name items
                     :columns ((id integer :primary t)
                               (name text :nullable t)
                               (title text :nullable t))))))
         (db (etaf-db-open :memory: schema)))
    (unwind-protect
        (let* ((src (etaf-db-table-source db 'items))
               (ctrl (etaf-data-controller src :auto-load t)))
          (unwind-protect
              (progn
                (etaf-data-mutate ctrl 'insert
                                  '(:id 1 :name "alpha" :title "t1"))
                ;; Plist carrying nested cons `(:name . "trap")' as an extra
                ;; value must NOT falsely match `:name' and wipe it to NULL.
                (etaf-data-mutate ctrl 'update
                                  '(:id 1 :title "t2" :meta (:name . "trap")))
                (let ((row (etaf-db-select-one db 'items :where '(= :id 1))))
                  (should (equal (plist-get row :name) "alpha"))
                  (should (equal (plist-get row :title) "t2")))
                ;; Hash-table update and delete must not crash with plistp error.
                (let ((ht (make-hash-table :test #'equal)))
                  (puthash :id 1 ht)
                  (puthash :name "beta" ht)
                  (etaf-data-mutate ctrl 'update ht))
                (should (equal (plist-get (etaf-db-select-one
                                           db 'items :where '(= :id 1))
                                          :name)
                               "beta"))
                (let ((del (make-hash-table :test #'equal)))
                  (puthash :id 1 del)
                  (etaf-data-mutate ctrl 'delete del))
                (should (= 0 (etaf-db-count db 'items))))
            (etaf-data-stop ctrl)))
      (etaf-db-close db))))

(ert-deftest etaf-preg-db-v2-commit-fault-and-table-source-certainty ()
  "Failed COMMIT signals `etaf-db-commit-unknown' and marks external-unknown."
  (skip-unless (etaf-db-available-p))
  (let* ((schema (etaf-db-define-schema
                  'etaf-preg-tx
                  :version 1
                  :tables
                  '((:name notes
                     :columns ((id integer :primary t)
                               (title text :nullable t))))))
         (db (etaf-db-open :memory: schema)))
    (unwind-protect
        (let* ((orig-exec (symbol-function 'sqlite-execute))
               (fail-commit t))
          (cl-letf (((symbol-function 'sqlite-execute)
                     (lambda (conn sql &optional params)
                       (if (and fail-commit (stringp sql)
                                (string-match-p "\\`COMMIT" sql))
                           (error "Simulated commit fault")
                         (funcall orig-exec conn sql params)))))
            (should-error
             (etaf-db-with-transaction db
               (etaf-db-insert db 'notes '(:id 1 :title "a")))
             :type 'etaf-db-commit-unknown)))
      (etaf-db-close db)))
  ;; Verify `etaf-db-table-source' reports `:certainty 'external-unknown' on
  ;; `etaf-db-commit-unknown' instead of falsely claiming rolled-back.
  (let* ((schema (etaf-db-define-schema
                  'etaf-preg-tx-src
                  :version 1
                  :tables
                  '((:name notes
                     :columns ((id integer :primary t)
                               (title text :nullable t))))))
         (db (etaf-db-open :memory: schema)))
    (unwind-protect
        (let* ((src (etaf-db-table-source db 'notes))
               (mutate (plist-get src :mutate))
               (orig-exec (symbol-function 'sqlite-execute)))
          (cl-letf (((symbol-function 'sqlite-execute)
                     (lambda (conn sql &optional params)
                       (if (and (stringp sql) (string-match-p "\\`COMMIT" sql))
                           (error "Simulated commit fault")
                         (funcall orig-exec conn sql params)))))
            (let ((out (funcall mutate 'insert '(:id 1 :title "x"))))
              (should (eq (plist-get out :certainty) 'external-unknown)))))
      (etaf-db-close db))))

(ert-deftest etaf-preg-db-memory-closed-null-where-insert-id-and-readonly-open ()
  "DB handles :memory: lifecycle, IS NULL, last_insert_rowid, and fast reopen."
  (skip-unless (etaf-db-available-p))
  ;; 1. :memory: keyword lifecycle + closed handle errors instead of empty reopen.
  (let* ((schema (etaf-db-define-schema
                  'etaf-preg-mem
                  :version 1
                  :tables
                  '((:name tasks
                     :columns ((id integer :primary t)
                               (title text :nullable t)
                               (tag text :nullable t))))))
         (db (etaf-db-open :memory: schema)))
    (should (etaf-db-open-p db))
    (let* ((src (etaf-db-table-source db 'tasks))
           (res (funcall (plist-get src :mutate) 'insert '(:title "first"))))
      (should (eq (plist-get res :certainty) 'committed))
      (should (integerp (plist-get (plist-get res :result) :id)))
      (should (> (plist-get (plist-get res :result) :id) 0)))
    (etaf-db-close db)
    (should-not (etaf-db-open-p db))
    (should-error (etaf-db-select db 'tasks) :type 'etaf-db-error))
  ;; 2. v1 `nil' in `:where' emits IS NULL.
  (let* ((file (make-temp-file "etaf-preg-v1-" nil ".sqlite"))
         (table (etaf-db-table
                 'items
                 (list (etaf-db-column :id "id" :type 'integer :primary t)
                       (etaf-db-column :tag "tag" :type 'text :nullable t))
                 :id))
         (db (etaf-db-database file table)))
    (unwind-protect
        (progn
          (etaf-db-initialize db)
          (let* ((src (etaf-db-source db))
                 (ctrl (etaf-data-controller src :auto-load t)))
            (unwind-protect
                (progn
                  (etaf-data-mutate ctrl 'insert '(:id 1 :tag nil))
                  (etaf-data-mutate ctrl 'insert '(:id 2 :tag "work"))
                  (let ((page (etaf-data-source-load-page src '(:tag nil) 1 10)))
                    (should (= 1 (plist-get page :total)))
                    (should (= 1 (plist-get (car (plist-get page :items)) :id)))))
              (etaf-data-stop ctrl))))
      (etaf-db-close file)
      (when (file-exists-p file) (delete-file file))))
  ;; 3. Reopening an up-to-date file DB skips `BEGIN IMMEDIATE' write lock.
  (let* ((file (make-temp-file "etaf-preg-reopen-" nil ".sqlite"))
         (schema (etaf-db-define-schema
                  'etaf-preg-ro
                  :version 1
                  :tables
                  '((:name docs
                     :columns ((id integer :primary t)
                               (body text :nullable t)))))))
    (unwind-protect
        (progn
          (let ((db1 (etaf-db-open file schema)))
            (etaf-db-close db1))
          (let ((orig-exec (symbol-function 'sqlite-execute))
                (saw-immediate nil))
            (cl-letf (((symbol-function 'sqlite-execute)
                       (lambda (conn sql &optional params)
                         (when (and (stringp sql)
                                    (string-match-p "BEGIN IMMEDIATE" sql))
                           (setq saw-immediate t))
                         (funcall orig-exec conn sql params))))
              (let ((db2 (etaf-db-open file schema)))
                (unwind-protect
                    (should-not saw-immediate)
                  (etaf-db-close db2))))))
      (when (file-exists-p file) (delete-file file))))
  ;; 4. Schema reconciliation rejects adding NOT NULL column without default.
  (let* ((file (make-temp-file "etaf-preg-reconcile-" nil ".sqlite"))
         (s1 (etaf-db-define-schema
              'etaf-preg-rec1
              :version 1
              :tables
              '((:name notes
                 :columns ((id integer :primary t))))))
         (s2 (etaf-db-define-schema
              'etaf-preg-rec2
              :version 1
              :tables
              '((:name notes
                 :columns ((id integer :primary t)
                           (req text :nullable nil)))))))
    (unwind-protect
        (progn
          (let ((db1 (etaf-db-open file s1)))
            (etaf-db-close db1))
          (should-error (etaf-db-open file s2) :type 'etaf-db-schema-error))
      (etaf-db-close file)
      (when (file-exists-p file) (delete-file file)))))

;;;; CRIT-10, H5, H6, M4: Animation

(ert-deftest etaf-preg-animation-fault-isolation-and-quit-resilience ()
  "One failing animation stops only itself; quit never stops running animations."
  (let ((etaf-animation-enabled t)
        (etaf-animation-pause-hidden nil)
        (healthy-ticks 0)
        (failing nil)
        (healthy nil)
        (quitter nil)
        (quit-once nil))
    (unwind-protect
        (progn
          (setq failing (etaf-animation-tick
                         (lambda (_dt _el) (error "Simulated animation failure")))
                healthy (etaf-animation-tick
                         (lambda (_dt _el) (cl-incf healthy-ticks))))
          (should (etaf-preg--wait (lambda () (>= healthy-ticks 2)) 2.0))
          (should-not (etaf-animation-active-p failing))
          (should (etaf-animation-active-p healthy))
          (let ((before healthy-ticks))
            (setq quitter (etaf-animation-tick
                           (lambda (_dt _el)
                             (unless quit-once
                               (setq quit-once t)
                               (signal 'quit nil)))))
            (should (etaf-preg--wait (lambda () (and quit-once (> healthy-ticks before)))
                                     2.0))
            (should (etaf-animation-active-p healthy))
            (should (etaf-animation-active-p quitter))))
      (when failing (etaf-animation-stop failing))
      (when healthy (etaf-animation-stop healthy))
      (when quitter (etaf-animation-stop quitter)))))

(ert-deftest etaf-preg-animation-hex-6-digit-rgb-and-oklab ()
  "Color interpolation always returns 6-digit #RRGGBB in both RGB and OKLab."
  (dolist (space '(rgb oklab))
    (let ((etaf-animation-color-space space))
      (let ((mid (etaf-animation-interpolate "#000000" "#ffffff" 0.5)))
        (should (stringp mid))
        (should (= (length mid) 7))
        (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" mid))))))

(ert-deftest etaf-preg-animation-disabled-and-zero-duration-on-complete ()
  "Disabled and zero-duration animations invoke :on-complete immediately."
  (let ((etaf-animation-enabled nil)
        (tr-done 0) (sp-done 0) (fr-done 0))
    (let* ((src1 (etaf-ref 0))
           (tr (etaf-transition src1 :duration 0.3
                                :on-complete (lambda () (cl-incf tr-done))))
           (src2 (etaf-ref 0))
           (sp (etaf-spring src2 :on-complete (lambda () (cl-incf sp-done))))
           (fr (etaf-animation-frames '("a" "b" "c") :loop nil
                                      :on-complete (lambda () (cl-incf fr-done)))))
      (unwind-protect
          (progn
            (setf (etaf-value src1) 10)
            (setf (etaf-value src2) 20)
            (should (= (etaf-value tr) 10))
            (should (= tr-done 1))
            (should (= (etaf-value sp) 20))
            (should (= sp-done 1))
            (should (equal (etaf-value fr) "c"))
            (should (= fr-done 1)))
        (etaf-animation-stop tr)
        (etaf-animation-stop sp)
        (etaf-animation-stop fr))))
  (let ((etaf-animation-enabled t)
        (done 0))
    (let* ((src (etaf-ref 1))
           (tr (etaf-transition src :duration 0 :delay 0
                                :on-complete (lambda () (cl-incf done)))))
      (unwind-protect
          (progn
            (setf (etaf-value src) 5)
            (should (= (etaf-value tr) 5))
            (should (= done 1)))
        (etaf-animation-stop tr)))))

(etaf-define-component etaf-preg-dead-buf-anim-host (&key scope out-cell)
  "Create a tick animation in SCOPE while mounted so owner-buffer is captured."
  :setup
  (progn
    (setcar out-cell
            (etaf-scope-run scope (lambda () (etaf-animation-tick #'ignore))))
    nil)
  :view (text "anim-owner"))

(ert-deftest etaf-preg-animation-spring-stability-oklab-timeline-and-dead-buf ()
  "Springs stay finite, support OKLab, stop parallel steps and dead buffers."
  (let ((etaf-animation-enabled t)
        (etaf-animation-pause-hidden nil)
        (etaf-animation-color-space 'oklab))
    ;; 1. Ultra-stiff spring never diverges to NaN/Inf.
    (let* ((src (etaf-ref 0.0))
           (done nil)
           (sp (etaf-spring src :stiffness 100000 :damping 1 :mass 0.01
                            :on-complete (lambda () (setq done t)))))
      (unwind-protect
          (progn
            (setf (etaf-value src) 100.0)
            (should (etaf-preg--wait (lambda () done) 2.0))
            (let ((v (etaf-value sp)))
              (should (numberp v))
              (should-not (isnan v))
              (should (= v 100.0))))
        (etaf-animation-stop sp)))
    ;; 2. OKLab spring color interpolation produces 6-digit hex.
    (let* ((csrc (etaf-ref "#000000"))
           (cdone nil)
           (csp (etaf-spring csrc :stiffness 300 :damping 28
                             :on-complete (lambda () (setq cdone t)))))
      (unwind-protect
          (progn
            (setf (etaf-value csrc) "#ffffff")
            (should (etaf-preg--wait (lambda () cdone) 2.0))
            (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'"
                                    (etaf-value csp))))
        (etaf-animation-stop csp)))
    ;; 3. Timeline :parallel stops remaining branches after `etaf-animation-stop'.
    (let* ((second-ran nil)
           (tl nil))
      (setq tl (etaf-animation-timeline
                (list (list :parallel
                            (list (list :call (lambda () (etaf-animation-stop tl)))
                                  (list :call (lambda () (setq second-ran t))))))))
      (unwind-protect
          (progn
            (should (etaf-preg--wait (lambda () (not (etaf-animation-active-p tl))) 2.0))
            (should-not second-ran))
        (etaf-animation-stop tl))))
  ;; 4. Animation owned by a mounted buffer stops when that buffer is killed.
  (let ((etaf-animation-enabled t)
        (etaf-animation-pause-hidden t)
        (buf (generate-new-buffer " *etaf-preg-dead-anim*"))
        (detached (etaf-effect-scope :detached t))
        (out-cell (list nil)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (etaf-preg-dead-buf-anim-host :scope detached :out-cell out-cell)))
          (should (etaf-animation-active-p (car out-cell)))
          (kill-buffer buf)
          (should (etaf-preg--wait
                   (lambda () (not (etaf-animation-active-p (car out-cell))))
                   2.0)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (car out-cell) (etaf-animation-stop (car out-cell)))
      (etaf-scope-stop detached))))

;;;; CRIT-11, H11, M7: Dual Theme & Color

(ert-deftest etaf-preg-dual-theme-native-auto-and-sepia ()
  "Native dual theme samples auto host faces and supports sepia without error."
  (let ((auto-pal (etaf-dual-theme-palette :family 'native :appearance 'auto))
        (sepia-pal (etaf-dual-theme-palette :family 'native :appearance 'sepia)))
    (should (eq (plist-get auto-pal :family) 'native))
    (should (eq (plist-get auto-pal :appearance) 'auto))
    (should (stringp (plist-get auto-pal :bg)))
    (should (stringp (plist-get auto-pal :ink)))
    (should (eq (plist-get sepia-pal :family) 'native))
    (should (eq (plist-get sepia-pal :appearance) 'sepia))
    (should (eq (plist-get sepia-pal :effective-mode) 'light))
    (should (equal (upcase (plist-get sepia-pal :bg)) "#F5EFE0"))))

(ert-deftest etaf-preg-define-app-theme-does-not-clobber-custom-family ()
  "Reloading `etaf-define-app-theme' preserves user-customized theme families."
  (let ((orig-custom (copy-tree etaf-custom-themes))
        (fam 'etaf-preg-custom-fam))
    (unwind-protect
        (progn
          (etaf-register-theme
           fam
           :label "User Custom"
           :light '(:bg "#fefefe" :fg "#111111" :accent "#1155cc")
           :dark '(:bg "#121212" :fg "#eeeeee" :accent "#6699ff"))
          (eval `(etaf-define-app-theme etaf-preg-clobber-app
                   :default ',fam
                   :family-spec '(:id ,fam
                                  :label "Default Overwrite"
                                  :light (:bg "#ffffff" :fg "#000000" :accent "#ff0000")
                                  :dark (:bg "#000000" :fg "#ffffff" :accent "#00ff00")))
                t)
          (should (equal (plist-get (cdr (assq fam (etaf-theme-families))) :label)
                         "User Custom")))
      (setq etaf-custom-themes orig-custom))))

(ert-deftest etaf-preg-dual-theme-let-binding-does-not-clobber-default ()
  "Dynamic let-binding of `etaf-theme-family' never mutates global default."
  (let ((orig (default-value 'etaf-theme-family)))
    (let ((etaf-theme-family 'nord))
      (setq etaf-theme-family 'github)
      (should (eq etaf-theme-family 'github)))
    (should (eq (default-value 'etaf-theme-family) orig))))

;;;; H12-H17, M8: Keys, Help, Jump, Pane, Events, Field, Behavior, App

(etaf-define-keymap etaf-preg-help-parent-map
  ("g" (lambda () (interactive) nil) "Go"))

(etaf-define-keymap etaf-preg-help-child-map
  ("g g" (lambda () (interactive) nil) "Go Top")
  ("r" nil "Unbound Refresh"))

(ert-deftest etaf-preg-help-prefix-overlap-and-unbound-keys ()
  "`etaf-help' tolerates prefix-overlapping keymaps and hides unbound keys."
  (etaf-test-with-mount
      (rt (etaf-view
           (column :keymap etaf-preg-help-parent-map
             (box :ref 'child :tab-index 0 :keymap etaf-preg-help-child-map
               (text "Body")))))
    (etaf-focus rt 'child)
    (let ((bindings (etaf-keys-effective-bindings rt)))
      (should-not (cl-find "r" bindings
                           :key (lambda (b) (plist-get b :key))
                           :test #'equal)))
    ;; Opening help must not signal "starts with non-prefix key".
    (etaf-help rt)
    (etaf-help-close rt)))

(ert-deftest etaf-preg-caret-enter-seeds-from-focused-host ()
  "`etaf-caret-enter' preserves point at the previously focused Host."
  (etaf-test-with-mount
      (rt (etaf-view
           (column
             (box :ref 'first :tab-index 0 (text "First Item"))
             (box :ref 'second :tab-index 0 (text "Second Item")))))
    (etaf-focus rt 'second)
    (let ((expected-pos (etaf-host-ref-position rt 'second)))
      (should (integerp expected-pos))
      (etaf-caret-enter rt)
      (should (etaf-caret-active-p rt))
      (should (= (point) expected-pos))
      (etaf-caret-exit rt))))

(ert-deftest etaf-preg-pane-focus-respects-modal-scope ()
  "`etaf-pane-focus' cannot escape an active modal scope to a background pane."
  (etaf-test-with-mount
      (rt (etaf-view
           (column
             (box :pane '(:id bg-pane :label "Bg") :ref 'bg-box
               (box :ref 'bg-btn :tab-index 0 (text "Bg")))
             (box :focus-scope 'modal :ref 'dlg-overlay
               (box :pane '(:id modal-pane :label "Modal") :ref 'modal-box
                 (box :ref 'modal-btn :tab-index 0 (text "Modal")))))))
    (etaf-focus rt 'modal-btn)
    (should-error (etaf-pane-focus 'bg-pane rt) :type 'etaf-event-error)
    (should (eq (etaf-focused-host-ref rt) 'modal-btn))))

(ert-deftest etaf-preg-press-capture-disabled-and-error-boundary ()
  "`:on-press-capture' respects `:disabled' and isolates errors in boundaries."
  (let ((disabled-hit nil)
        (child-hit nil)
        (boundary-err nil))
    (etaf-test-with-mount
        (rt (etaf-view
             (column
               (box :ref 'disabled-anc :disabled t
                    :on-press-capture (lambda () (setq disabled-hit t))
                 (box :ref 'inner-btn :on-press (lambda () (setq child-hit t))
                   (text "Click")))
               (etaf-error-boundary
                :name 'cap-eb
                :on-error (lambda (info) (setq boundary-err info))
                :fallback "captured-error"
                (box :ref 'boom-anc
                     :on-press-capture (lambda () (error "Capture exploded"))
                  (box :ref 'boom-btn :on-press #'ignore
                    (text "Boom")))))))
      (etaf-dispatch-event rt 'inner-btn 'press)
      (should child-hit)
      (should-not disabled-hit)
      (etaf-dispatch-event rt 'boom-btn 'press)
      (should boundary-err)
      (should (eq (plist-get boundary-err :phase) 'event)))))

(ert-deftest etaf-preg-text-input-external-end-cleans-up ()
  "Ending an active input session externally cleans up `etaf-text-input' state."
  (let ((val (etaf-ref "hello")))
    (etaf-test-with-mount
        (rt (etaf-view
             (etaf-text-input :ref 'ti :value val :label "Name")))
      (etaf-text-input-begin rt 'ti)
      (should (etaf-text-input-active-p rt))
      (etaf-text-input-end 'cancel)
      (should-not (etaf-text-input-active-p rt)))))

(ert-deftest etaf-preg-draggable-and-resizable-origin-and-opposite-edges ()
  "Drag/resize always clear origin on end and handle opposite edges cleanly."
  ;; 1. `etaf-draggable' without :on-end clears origin on 'end.
  (let* ((x (etaf-ref 10))
         (y (etaf-ref 20))
         (beh (etaf-draggable :x x :y y)))
    (etaf-test-with-mount
        (rt (etaf-view (box :ref 'drag-box :use (list beh) (text "Drag"))))
      (etaf-dispatch-event rt 'drag-box 'drag '(:phase start :delta (0 . 0)) t)
      (etaf-dispatch-event rt 'drag-box 'drag '(:phase move :delta (5 . 3)) t)
      (should (= (etaf-value x) 15))
      (should (= (etaf-value y) 23))
      (etaf-dispatch-event rt 'drag-box 'drag '(:phase end :delta (5 . 3)) t)
      ;; Stray move after end must not mutate coordinates.
      (etaf-dispatch-event rt 'drag-box 'drag '(:phase move :delta (50 . 50)) t)
      (should (= (etaf-value x) 15))
      (should (= (etaf-value y) 23))))
  ;; 2. `etaf-resizable' with opposite edges '(left right) handles each side.
  (let* ((x (etaf-ref 100))
         (w (etaf-ref 80))
         (beh (etaf-resizable :x x :width w :edges '(left right) :min-width 20)))
    (etaf-test-with-mount
        (rt (etaf-view (box :ref 'res-box :use (list beh) (text "Resize"))))
      ;; Drag right edge by +10: width grows, x stays 100.
      (etaf-dispatch-event rt 'res-box 'drag
                           '(:phase start :edge right :delta (0 . 0)) t)
      (etaf-dispatch-event rt 'res-box 'drag
                           '(:phase end :edge right :delta (10 . 0)) t)
      (should (= (etaf-value x) 100))
      (should (= (etaf-value w) 90))
      ;; Drag left edge by +10: x moves to 110, width shrinks to 80.
      (etaf-dispatch-event rt 'res-box 'drag
                           '(:phase start :edge left :delta (0 . 0)) t)
      (etaf-dispatch-event rt 'res-box 'drag
                           '(:phase end :edge left :delta (10 . 0)) t)
      (should (= (etaf-value x) 110))
      (should (= (etaf-value w) 80))))
  ;; 3. `etaf-resizable-controlled' opposite edges + origin reset without :on-end.
  (let* ((geom (list :x 50 :y 0 :width 60 :height 40))
         (beh (etaf-resizable-controlled
               (lambda () geom)
               (lambda (next) (setq geom next))
               :edges '(left right) :min-width 10)))
    (etaf-test-with-mount
        (rt (etaf-view (box :ref 'cres-box :use (list beh) (text "CResize"))))
      (etaf-dispatch-event rt 'cres-box 'drag
                           '(:phase start :edge left :delta (0 . 0)) t)
      (etaf-dispatch-event rt 'cres-box 'drag
                           '(:phase end :edge left :delta (-10 . 0)) t)
      (should (= (plist-get geom :x) 40))
      (should (= (plist-get geom :width) 70))
      ;; Stray move after end must not mutate geom.
      (etaf-dispatch-event rt 'cres-box 'drag
                           '(:phase move :edge left :delta (30 . 0)) t)
      (should (= (plist-get geom :x) 40))
      (should (= (plist-get geom :width) 70)))))

(ert-deftest etaf-preg-app-stateless-close-and-meta-merge ()
  "Stateless `etaf-app-open' closes via `q' and merges `:meta' cleanly."
  (let* ((name " *etaf-preg-stateless-app*")
         (closed nil)
         (buf (etaf-app-open
               name
               (lambda () (etaf-view (text "Stateless")))
               :app 'etaf-preg-stateless
               :display nil
               :mode-line nil
               :on-close (lambda () (setq closed t))
               :meta '(:from-app yes)
               :mount-options '(:meta (:from-mount 42)))))
    (unwind-protect
        (with-current-buffer buf
          (should-not (etaf-app-state buf))
          (let ((meta (etaf-runtime-meta (etaf-runtime-for-buffer buf))))
            (should (eq (plist-get meta :from-app) 'yes))
            (should (= (plist-get meta :from-mount) 42))
            (should (eq (plist-get meta :app) 'etaf-preg-stateless)))
          ;; Invoking `q' must close the stateless app cleanly.
          (let ((cmd (key-binding (kbd "q"))))
            (should (commandp cmd))
            (call-interactively cmd))
          (should closed)
          (should-not (buffer-live-p buf)))
      (when (buffer-live-p buf)
        (etaf-app-close buf)))))

;;;; H8, H9, M1, M6, M9, L1: Data, CLI, Process, Drop, SVG, Performance

(etaf-define-component etaf-preg-stopped-data-owner (&key ctrl)
  "Hold a Data Controller binding for inspection tests."
  :bindings ((holder ctrl))
  :view (text "owner"))

(ert-deftest etaf-preg-data-memory-delete-and-stopped-inspect ()
  "Memory delete handles records and scalars; stopped controller inspects safely."
  (let* ((src (etaf-data-memory-source
               '((:id 1 :name "Ada") (:id 2 :name "Grace") (:id 3 :name "Alan"))
               :id-key :id))
         (ctrl (etaf-data-controller src :auto-load t)))
    (unwind-protect
        (progn
          ;; Delete by full record plist.
          (etaf-data-mutate ctrl 'delete '(:id 2 :name "Grace"))
          (should (equal '(1 3)
                         (mapcar (lambda (r) (plist-get r :id))
                                 (etaf-value (etaf-data-items ctrl)))))
          ;; Delete by scalar id.
          (etaf-data-mutate ctrl 'delete 1)
          (should (equal '(3)
                         (mapcar (lambda (r) (plist-get r :id))
                                 (etaf-value (etaf-data-items ctrl))))))
      (etaf-data-stop ctrl)))
  ;; Inspecting a stopped controller binding must not signal stopped-error.
  (let* ((src (etaf-data-memory-source '((:id 1)) :id-key :id))
         (ctrl (etaf-data-controller src)))
    (etaf-data-stop ctrl)
    (etaf-test-with-mount
        (rt (etaf-view (etaf-preg-stopped-data-owner :ctrl ctrl)))
      (let* ((tree (etaf-runtime-inspect-tree rt))
             (owner (etaf-preg--find-node
                     tree
                     (lambda (n)
                       (and (eq (plist-get n :kind) 'component)
                            (eq (plist-get n :name) 'etaf-preg-stopped-data-owner)))))
             (snap (etaf-runtime-inspect-component rt (plist-get owner :id)))
             (binding (cl-find 'holder (plist-get snap :bindings)
                               :key (lambda (b) (plist-get b :name)))))
        (should binding)
        (should (eq (plist-get binding :status) 'stopped))
        (should (equal (plist-get binding :value-preview) "stopped")))))
  ;; Changing query while async mutation is pending must not abort mutation.
  (let (resolve-mut
        (mut-aborted nil)
        (loads 0))
    (let* ((src (etaf-data-source
                 :load (lambda (_q _p _ps)
                         (cl-incf loads)
                         '(:items ((:id 1)) :total 1))
                 :mutate (lambda (_op payload)
                           (etaf-async
                            (lambda (ok _fail)
                              (setq resolve-mut (lambda () (funcall ok payload)))
                              (lambda () (setq mut-aborted t)))))))
           (ctrl (etaf-data-controller src :auto-load t)))
      (unwind-protect
          (progn
            (etaf-data-mutate ctrl 'insert '(:id 2))
            (etaf-data-set-query ctrl "changed-during-mutation")
            (should-not mut-aborted)
            (funcall resolve-mut)
            (should (eq 'committed
                        (plist-get (etaf-data-mutation-outcome ctrl) :certainty))))
        (etaf-data-stop ctrl)))))

(ert-deftest etaf-preg-cli-service-disposed-on-error-and-integer-key ()
  "Disposed CLI service delivers :on-error and integer :key avoids call id clash."
  (let* ((svc (etaf-cli-service-create :name "etaf-preg-cli" :program '("sh" "-c")))
         (err nil))
    (etaf-cli-service-dispose svc)
    (etaf-cli-service-call svc :args '("true")
                           :on-error (lambda (e) (setq err e)))
    (should (etaf-preg--wait (lambda () err) 2.0))
    (should (eq (plist-get err :status) 'failed))
    (should (string-match-p "disposed" (plist-get err :message))))
  (let ((svc (etaf-cli-service-create :name "etaf-preg-cli-id" :program "sleep")))
    (unwind-protect
        (let ((id (etaf-cli-service-call svc :args '("5"))))
          ;; Integer key 1 must NOT match opaque call id #1.
          (should (= 0 (etaf-cli-service-cancel svc 1)))
          (should (= 1 (etaf-cli-service-cancel svc id))))
      (etaf-cli-service-dispose svc))))

(ert-deftest etaf-preg-process-stdin-error-cleans-up-process ()
  "Stdin write failure in `etaf-process-run' deletes spawned process cleanly."
  (let ((spawned nil)
        (result nil))
    (let ((orig-make (symbol-function 'make-process)))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args)
                   (let ((p (apply orig-make args)))
                     (when (equal (plist-get args :name) "etaf-preg-stdin")
                       (setq spawned p))
                     p)))
                ((symbol-function 'process-send-string)
                 (lambda (_p _s) (error "Simulated stdin write error"))))
        (let ((job (etaf-process-run
                    '("sleep" "5")
                    :name "etaf-preg-stdin"
                    :input "hello"
                    :callback (lambda (res) (setq result res)))))
          (should (processp spawned))
          (should-not (process-live-p spawned))
          (should (etaf-preg--wait (lambda () result) 2.0))
          (should (eq (plist-get result :status) 'failed))
          (should-not (etaf-process-live-p job)))))))

(ert-deftest etaf-preg-drop-zone-tint-and-right-slice ()
  "Drop zone mixes 18% accent tint and keeps left/right text order on :side right."
  (etaf-test-with-mount
      (rt (etaf-view
           (etaf-drop-zone :side 'right
                           :lines '("0123456789ABCDEFGH"
                                    "0123456789ABCDEFGH"
                                    "0123456789ABCDEFGH")
                           :cols 20 :rows 3
                           :label "Drop"
                           :accent "#B45309"
                           :ref 'dz)))
    (let* ((lines (etaf-test-lines))
           (mid (nth 1 lines)))
      ;; Left half (rest) shows start of line; right frame shows continuation.
      (should (string-prefix-p "01234567" mid))
      (should (string-match-p "┆ABCDEFGH┆" mid))
      ;; Background tint is 18% accent on #FFFDF8 surface (not 82% accent).
      (let* ((face (etaf-test-face-at "┆"))
             (bg (etaf-test-face-attribute face :background))
             (expected (etaf-color-mix "#FFFDF8" "#B45309" 0.18)))
        (should (equal (upcase (or bg "")) (upcase expected)))))))

(ert-deftest etaf-preg-svg-rejects-nan-and-inf ()
  "`etaf-svg' signals `etaf-svg-error' on NaN and infinite floats."
  (dolist (bad (list 0.0e+NaN 1.0e+INF -1.0e+INF))
    (should-error (etaf-svg-rect bad 0 10 10) :type 'etaf-svg-error)
    (should-error (etaf-svg-rect 0 0 bad 10) :type 'etaf-svg-error)
    (should-error (etaf-svg-circle 0 0 bad) :type 'etaf-svg-error)
    (should-error (etaf-svg-line 0 0 bad 1) :type 'etaf-svg-error)
    (should-error (etaf-svg-rect 0 0 10 10 :opacity bad) :type 'etaf-svg-error)
    (should-error (etaf-svg-image "" 10 10 (list bad 0 1 1)) :type 'etaf-svg-error)))

(ert-deftest etaf-preg-performance-panel-header-and-zero-leaks ()
  "Performance report leaks no pmset buffers/procs and panel keeps header-line."
  (etaf-performance-report-data nil)
  (should-not (cl-some (lambda (b) (string-prefix-p " *etaf-pmset*" (buffer-name b)))
                       (buffer-list)))
  (should-not (cl-some (lambda (p) (equal (process-name p) "etaf-pmset"))
                       (process-list)))
  (save-window-excursion
    (unwind-protect
        (progn
          (etaf-performance-show)
          (with-current-buffer "*ETAF Performance*"
            (should (stringp header-line-format))
            (should (string-match-p "ETAF Performance" header-line-format))))
      (when-let* ((buf (get-buffer "*ETAF Performance*")))
        (kill-buffer buf)))))

(provide 'etaf-platform-regression-tests)
;;; etaf-platform-regression-tests.el ends here
