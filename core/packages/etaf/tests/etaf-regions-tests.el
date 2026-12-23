;;; etaf-regions-tests.el --- Workspace `:pane' cycling, memory and scoped keymaps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-test-support)

(defun etaf-pane-test--press (key)
  "Invoke the command currently bound to KEY in `current-buffer'."
  (let ((cmd (key-binding (kbd key) t)))
    (unless (commandp cmd)
      (ert-fail (format "Expected command on %s, got %S" key cmd)))
    (call-interactively cmd)
    cmd))

(defvar etaf-pane-test--log nil)

(defun etaf-pane-test-sidebar-act ()
  "Run sidebar pane action."
  (interactive)
  (push 'sidebar-act etaf-pane-test--log))

(defun etaf-pane-test-main-act ()
  "Run main pane action."
  (interactive)
  (push 'main-act etaf-pane-test--log))

(etaf-define-keymap etaf-pane-test-sidebar-map
  :group "Sidebar"
  ("w" #'etaf-pane-test-sidebar-act "Sidebar action on w"))

(etaf-define-keymap etaf-pane-test-main-map
  :group "Main Wall"
  ("w" #'etaf-pane-test-main-act "Main action on w"))

(ert-deftest etaf-pane-tab-cycles-panes-remembers-entry-and-switches-keymap ()
  "`Tab' / `S-Tab' cycles `:pane' containers, restores remembered entry and switches `:keymap'."
  (setq etaf-pane-test--log nil)
  (let ((entered nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (row
             (column :ref 'sb
                     :pane (list :id 'sidebar :label "Sidebar"
                                 :enter 'sb-2
                                 :keymap 'etaf-pane-test-sidebar-map
                                 :on-enter (lambda () (push 'enter-sb entered)))
               (box :ref 'sb-1 :tab-index 0 "All")
               (box :ref 'sb-2 :tab-index 0 "Pinned"))
             (column :ref 'wall
                     :pane (list :id 'main :label "Main Wall"
                                 :enter 'card-1
                                 :keymap 'etaf-pane-test-main-map
                                 :on-enter (lambda () (push 'enter-main entered)))
               (box :ref 'card-1 :tab-index 0 "Card 1")
               (box :ref 'card-2 :tab-index 0 "Card 2")))))
      (etaf-pane-focus 'sidebar runtime)
      (should (eq (etaf-active-pane runtime) 'sidebar))
      (should (eq (etaf-focused-host-ref runtime) 'sb-2))
      ;; Direct named command visible to Emacs `key-binding' (`C-h k'):
      (should (eq (key-binding (kbd "w") t) #'etaf-pane-test-sidebar-act))
      (etaf-pane-test--press "w")
      ;; Move inside sidebar to `sb-1' so pane memory records `sb-1':
      (etaf-focus runtime 'sb-1)
      ;; `Tab' cycles to `main' pane (`card-1') and activates `etaf-pane-test-main-map':
      (etaf-pane-test--press "TAB")
      (should (eq (etaf-active-pane runtime) 'main))
      (should (eq (etaf-focused-host-ref runtime) 'card-1))
      (should (eq (key-binding (kbd "w") t) #'etaf-pane-test-main-act))
      (etaf-pane-test--press "w")
      ;; `S-Tab' cycles back to `sidebar' and restores remembered `sb-1':
      (etaf-pane-test--press "<backtab>")
      (should (eq (etaf-active-pane runtime) 'sidebar))
      (should (eq (etaf-focused-host-ref runtime) 'sb-1))
      (should (equal (nreverse etaf-pane-test--log) '(sidebar-act main-act)))
      (should (equal (nreverse entered) '(enter-sb enter-main enter-sb))))))

(ert-deftest etaf-pane-modal-scope-switches-tab-to-form-controls ()
  "Inside a `:focus-scope modal' surface, `Tab' cycles modal form controls instead of background panes."
  (let ((modal-open (etaf-ref t)))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column
             (row
               (box :ref 'p1 :pane '(:id left :label "Left") :tab-index 0 "Left")
               (box :ref 'p2 :pane '(:id right :label "Right") :tab-index 0 "Right"))
             (column :if (etaf-value modal-open)
                     :ref 'dlg :focus-scope 'modal
               (box :ref 'field-a :tab-index 0 "Field A")
               (box :ref 'field-b :tab-index 0 "Field B")))))
      (etaf-focus runtime 'field-a)
      (etaf-pane-test--press "TAB")
      (should (eq (etaf-focused-host-ref runtime) 'field-b))
      (etaf-pane-test--press "TAB")
      (should (eq (etaf-focused-host-ref runtime) 'field-a)))))

(ert-deftest etaf-pane-disabled-entry-falls-back-and-validates-declarations ()
  "Disabled remembered/declared `:enter' falls back to first live stop; invalid specs error."
  (let ((dis (etaf-ref nil)))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :ref 'p :pane '(:id notes :label "Notes" :enter first)
             (box :ref 'first :disabled (etaf-value dis) :tab-index 0 "First")
             (box :ref 'second :tab-index 0 "Second"))))
      (should (eq (etaf-pane-focus 'notes runtime) 'first))
      (etaf-set-value dis t)
      (should (eq (etaf-pane-focus 'notes runtime) 'second))
      (should-error (etaf-pane-focus 'nonexistent runtime) :type 'etaf-event-error)))
  (should-error
   (etaf-test-with-mount (_rt (etaf-view (box :pane '(:label "No ID") "x"))))
   :type 'etaf-renderer-error)
  (should-error
   (etaf-test-with-mount (_rt (etaf-view (box :pane '(:id 123) "x"))))
   :type 'etaf-renderer-error)
  (should-error
   (etaf-test-with-mount (_rt (etaf-view (box :pane '(:id bad :unknown t) "x"))))
   :type 'etaf-renderer-error))

(ert-deftest etaf-pane-nested-pane-updates-all-enclosing-pane-memories ()
  "Focusing inside an inner pane records focus memory for every enclosing pane."
  (etaf-test-with-mount
      (runtime
       (etaf-view
        (column
          (box :ref 'host-shell :tab-index 0 "Shell")
          (column :ref 'outer-pane :focus-scope 'local
                  :pane '(:id outer :label "Outer" :enter track-1)
            (column :ref 'inner-pane
                    :pane '(:id inner :label "Inner" :enter track-1)
              (box :ref 'track-1 :tab-index 0 "Track 1")
              (box :ref 'track-2 :tab-index 0 "Track 2"))))))
    (etaf-focus runtime 'track-2)
    ;; Innermost pane in scope is active while both inner and outer remember `track-2'.
    (should (eq (etaf-active-pane runtime) 'inner))
    (etaf-focus runtime 'host-shell)
    (should (eq (etaf-focused-host-ref runtime) 'host-shell))
    ;; Returning via outer pane restores remembered `track-2' instead of default `track-1'.
    (should (eq (etaf-pane-focus 'outer runtime) 'track-2))
    (should (eq (etaf-focused-host-ref runtime) 'track-2))
    (should (eq (etaf-active-pane runtime) 'inner))))

(provide 'etaf-regions-tests)
;;; etaf-regions-tests.el ends here
