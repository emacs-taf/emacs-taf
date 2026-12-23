;;; etaf-ui-surface-tests.el --- Floating panel public behavior -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise catalog Components through their rendered controls and native keys.

;;; Code:
(require 'ert)
(require 'etaf-ui)
(require 'ebox)

(defun etaf-ui-surface-test--control (runtime label)
  "Find the visible control with LABEL in RUNTIME's public Host properties."
  (car (cl-find-if
        (lambda (entry)
          (and (equal label (plist-get (cdr entry) :aria-label))
               (etaf-host-ref-position runtime (car entry))))
        (etaf-runtime-host-props-entries runtime))))

(defun etaf-ui-surface-test--key (key)
  "Execute the native command bound to KEY in the current test buffer."
  (let ((command (key-binding (kbd key))))
    (should (commandp command))
    (call-interactively command)))

(ert-deftest etaf-ui-drawer-composes-both-sides-and-restores-focus ()
  "Both modal drawer edges retain controlled values and restore their opener."
  (dolist (side '(left right top bottom center))
    (with-temp-buffer
      (let ((open (etaf-ref nil)) (checked (etaf-ref nil)))
        (unwind-protect
            (progn
              (etaf-mount
               (current-buffer)
               (etaf-view
                (column :width '(ch 80) :height '(lh 25)
                  (etaf-ui-button :ref 'open :label "Inspect"
                               :on-press (lambda () (setf (etaf-value open) t)))
                  (etaf-ui-drawer :open open :placement side :title "Inspector"
                               :backdrop-brightness 0.88
                               :on-close (lambda () (setf (etaf-value open) nil))
                    (etaf-ui-checkbox :bind checked :label "Reviewed")
                    (slot :name 'footer
                      (etaf-ui-button :label "Done"
                                   :on-press (lambda () (setf (etaf-value open) nil))))))))
              (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
                (etaf-focus runtime 'open)
                (etaf-activate runtime)
                (should-not (etaf-host-ref-position runtime 'open))
                (should (string-match-p "Inspector" (buffer-string)))
                (etaf-activate runtime)
                (should (etaf-value checked))
                (etaf-ui-surface-test--key "<escape>")
                (should-not (etaf-value open))
                (should (eq 'open (etaf-focused-host-ref runtime)))
                (etaf-activate runtime)
                (should (etaf-value checked))
                (etaf-focus runtime (etaf-ui-surface-test--control runtime "Done"))
                (etaf-activate runtime)
                (should-not (etaf-value open))
                (should (eq 'open (etaf-focused-host-ref runtime)))))
          (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
            (etaf-unmount runtime)))))))

(defun etaf-ui-surface-test--underlay-face ()
  "Return the face of the painted \"Underlay\" run in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward "Underlay" nil t)
      (get-text-property (match-beginning 0) 'face))))

(ert-deftest etaf-ui-modal-backdrop-dims-and-restores-the-painted-application ()
  "A modal keeps the application painted, dims it, and restores it on close."
  (with-temp-buffer
    (let ((open (etaf-ref nil)) (pressed 0))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :ref 'root :width '(ch 60) :height '(lh 20)
                (box :color "#FFFFFF" "Underlay")
                (etaf-ui-button :ref 'entry :label "Open"
                             :on-press (lambda ()
                                         (cl-incf pressed)
                                         (setf (etaf-value open) t)))
                (etaf-ui-dialog :open open :title "Preferences"
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-label :text "Content")))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (before (etaf-ui-surface-test--underlay-face)))
              (should before)
              (etaf-dispatch-event runtime 'entry 'press)
              (should (etaf-value open))
              (should (string-match-p "Underlay" (buffer-string)))
              (should (string-match-p "Preferences" (buffer-string)))
              (let ((dimmed (etaf-ui-surface-test--underlay-face)))
                (should dimmed)
                (should-not (equal before dimmed)))
              (etaf-ui-surface-test--key "<escape>")
              (should-not (etaf-value open))
              (should (equal (etaf-ui-surface-test--underlay-face) before))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-modal-backdrop-click-dismisses-without-click-through ()
  "Dialog and drawer backdrops dismiss by pointer only and restore the opener."
  (dolist (component '(etaf-ui-dialog etaf-ui-drawer))
    (with-temp-buffer
      (let ((open (etaf-ref nil)) (checked (etaf-ref nil)) (closed 0) (pressed 0))
        (unwind-protect
            (progn
              (etaf-mount
               (current-buffer)
               (etaf-view
                (column :width '(ch 80) :height '(lh 30)
                  (etaf-ui-button :ref 'entry :label "Open"
                               :on-press (lambda () (setf (etaf-value open) t)))
                  (etaf-ui-button :ref 'background :label "Background"
                               :on-press (lambda () (cl-incf pressed)))
                  (expr
                   (etaf-node component
                              (list :open open :title "Preferences"
                                    :on-close (lambda ()
                                                (cl-incf closed)
                                                (setf (etaf-value open) nil)))
                              (list (etaf-view (etaf-ui-checkbox :ref 'enabled :bind checked
                                                              :label "Enabled"))))))))
              (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
                (etaf-focus runtime 'entry)
                (etaf-activate runtime)
                (let* ((backdrop
                        (car (cl-find-if
                              (lambda (entry) (plist-get (cdr entry) :backdrop-filter))
                              (etaf-runtime-host-props-entries runtime))))
                       (click (list 'mouse-1 (list (selected-window) 1 '(0 . 0) 0))))
                  (should backdrop)
                  (let ((last-input-event ?\s))
                    (etaf-dispatch-event runtime backdrop 'press))
                  (should (= closed 0))
                  (let ((last-input-event click))
                    (etaf-dispatch-event runtime 'enabled 'press))
                  (should (etaf-value checked))
                  (should (etaf-value open))
                  (let ((last-input-event click))
                    (etaf-dispatch-event runtime backdrop 'press))
                  (should (= closed 1))
                  (should (= pressed 0))
                  (should-not (etaf-value open))
                  (should (eq (etaf-focused-host-ref runtime) 'entry)))))
          (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
            (etaf-unmount runtime)))))))

(ert-deftest etaf-ui-dropdown-opens-navigates-selects-and-restores-focus ()
  "A dropdown renders its items, skips disabled ones and invokes selection once."
  (with-temp-buffer
    (let (selected)
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 25)
                (etaf-ui-dropdown-menu
                 :label "Actions"
                 :items '((:key edit :label "Edit") (:key delete :label "Delete" :disabled t)
                          (:key copy :label "Copy"))
                 :on-select (lambda (key) (push key selected)))
                (etaf-ui-button :label "Outside" :on-press #'ignore))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (trigger (etaf-ui-surface-test--control runtime "Actions"))
                   (before-map (key-binding (kbd "<escape>"))))
              (should trigger)
              (etaf-focus runtime trigger)
              (etaf-activate runtime)
              (should (string-match-p "Edit" (buffer-string)))
              (should (string-match-p "Delete" (buffer-string)))
              (should (equal (etaf-focused-host-ref runtime)
                          (etaf-ui-surface-test--control runtime "Edit")))
              (etaf-ui-surface-test--key "<down>")
              (should (equal (etaf-focused-host-ref runtime)
                          (etaf-ui-surface-test--control runtime "Copy")))
              (etaf-ui-surface-test--key "TAB")
              (should (equal (etaf-focused-host-ref runtime)
                          (etaf-ui-surface-test--control runtime "Edit")))
              (etaf-ui-surface-test--key "RET")
              (should (equal selected '(edit)))
              (should-not (string-match-p "Delete" (buffer-string)))
              (should (equal trigger (etaf-focused-host-ref runtime)))
              (should (eq before-map (key-binding (kbd "<escape>"))))
              (etaf-activate runtime)
              (etaf-ui-surface-test--key "<escape>")
              (should (equal selected '(edit)))
              (should (equal trigger (etaf-focused-host-ref runtime)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(etaf-define-component etaf-ui-surface-test--themed-menu ()
  "A dropdown that reads the application's provided theme tokens."
  :setup (etaf-theme-provide '(:ui-accent-soft-bg "#123456"))
  :render
  (etaf-view
   (column :width '(ch 80) :height '(lh 10)
     (etaf-ui-dropdown-menu
      :label "Actions"
      :items '((:key edit :label "Edit" :icon play))
      :on-select #'ignore))))

(ert-deftest etaf-ui-menu-hover-token-resolves-against-the-provided-theme ()
  "An iconic dropdown row hovers with the application's accent tint.
A deferred token nested in `:hover-style' is not lowered by ETAF host
props, so the catalog resolves it before the mouse face reaches Ebox."
  (with-temp-buffer
    (unwind-protect
        (progn
          (etaf-mount (current-buffer) (etaf-view (etaf-ui-surface-test--themed-menu)))
          (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                 (trigger (etaf-ui-surface-test--control runtime "Actions")))
            (should trigger)
            (etaf-focus runtime trigger)
            (etaf-activate runtime)
            (let* ((ref (etaf-ui-surface-test--control runtime "Edit"))
                   (props (and ref (etaf-runtime-host-props-for runtime ref))))
              (should ref)
              (should (equal (plist-get (plist-get props :hover-style) :background-color)
                             "#123456")))))
      (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
        (etaf-unmount runtime)))))

(ert-deftest etaf-ui-dialog-composes-slots-and-blocks-covered-controls ()
  "The modal canvas covers background targets and returns focus after closing."
  (with-temp-buffer
    (let ((open (etaf-ref nil)) (value (etaf-ref nil)) (background 0))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 25)
                (etaf-ui-button :ref 'entry :label "Open dialog"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-ui-button :ref 'background :label "Background"
                             :on-press (lambda () (cl-incf background)))
                (etaf-ui-dialog :open open :title "Preferences"
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-checkbox :bind value :label "Enabled")
                  (slot :name 'footer
                    (etaf-ui-button :label "Save"
                                 :on-press (lambda () (setf (etaf-value open) nil))))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-focus runtime 'entry)
              (etaf-activate runtime)
              (should (string-match-p "Preferences" (buffer-string)))
              (should-not (etaf-host-ref-position runtime 'background))
              (should-error (etaf-focus runtime 'background) :type 'etaf-event-error)
              (etaf-activate runtime)
              (should (etaf-value value))
              (dotimes (_ 5)
                (etaf-ui-surface-test--key "TAB")
                (should-not (memq (etaf-focused-host-ref runtime) '(entry background))))
              (etaf-ui-surface-test--key "<escape>")
              (should-not (etaf-value open))
              (should (eq 'entry (etaf-focused-host-ref runtime)))
              (should (etaf-host-ref-position runtime 'background))
              (should (= background 0))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-dismisses-surfaces-on-presses-outside-their-panel ()
  "A root press capture closes open surfaces the press missed, keeping the hit one."
  (with-temp-buffer
    (let ((open (etaf-ref nil)) (value (etaf-ref nil)) (background 0)
          (dismissed nil))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :ref 'root :width '(ch 80) :height '(lh 25)
                      :on-press-capture
                      (lambda () (push (etaf-ui-dismiss-outside-press) dismissed))
                (etaf-ui-button :ref 'entry :label "Open dialog"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-ui-button :ref 'background :label "Background"
                             :on-press (lambda () (cl-incf background)))
                (etaf-ui-dialog :open open :title "Preferences" :backdrop nil
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-checkbox :ref 'enabled :bind value :label "Enabled")))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-dispatch-event runtime 'entry 'press)
              (should (etaf-value open))
              (should (string-match-p "Preferences" (buffer-string)))
              (etaf-dispatch-event runtime 'enabled 'press)
              (should (etaf-value value))
              (should (etaf-value open))
              (etaf-dispatch-event runtime 'background 'press)
              (should (= background 1))
              (should-not (etaf-value open))
              (should-not (string-match-p "Preferences" (buffer-string)))
              (etaf-dispatch-event runtime 'background 'press)
              (should (equal dismissed '(0 1 0 0)))
              (should-error (etaf-ui-dismiss-outside-press)
                            :type 'etaf-event-error)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-dialog-compact-height-keeps-one-row-header ()
  "A compact dialog uses the requested height and no extra header gap."
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 30)
                (etaf-ui-label :text "Background")
                (etaf-ui-dialog :open open :title "Settings"
                             :width '(ch 42) :height '(lh 18) :compact t
                             :backdrop nil
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-label :text "One-row content")))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (panel
                    (cl-find-if
                     (lambda (entry)
                       (equal "etaf-floating-panel"
                              (plist-get (cdr entry) :class)))
                     (etaf-runtime-host-props-entries runtime)))
                   (props (cdr panel)))
              (should panel)
              (should (equal '(lh 18) (plist-get props :height)))
              (should (equal '(lh 0) (plist-get props :item-gap)))
              (should (string-match-p "Background" (buffer-string)))
              (setf (etaf-value open) nil)
              (should (string-match-p "Background" (buffer-string)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-floating-surfaces-nest-and-release-buffer-shortcuts ()
  "Escape closes a menu inside a dialog first, then the dialog, then nothing."
  (with-temp-buffer
    (let ((open (etaf-ref t)) (outer 0))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 30)
                      :keys (list (list "o" (lambda () (cl-incf outer))))
                (etaf-ui-button :ref 'start :label "Start" :on-press #'ignore)
                (etaf-ui-dialog :open open :title "Outer"
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-dropdown-menu :label "Nested"
                                      :items '((:key one :label "Nested choice"))
                                      :on-select #'ignore)))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (trigger (etaf-ui-surface-test--control runtime "Nested")))
              (etaf-focus runtime trigger)
              (etaf-activate runtime)
              (should (etaf-ui-surface-test--control runtime "Nested choice"))
              (should (eq (key-binding (kbd "o")) #'ignore))
              (etaf-ui-surface-test--key "<escape>")
              (should-not (etaf-ui-surface-test--control runtime "Nested choice"))
              (should (etaf-value open))
              (should (equal trigger (etaf-focused-host-ref runtime)))
              (etaf-ui-surface-test--key "<escape>")
              (should-not (etaf-value open))
              (etaf-ui-surface-test--key "o")
              (should (= outer 1))
              (etaf-unmount runtime)
              (should-not (commandp (key-binding (kbd "<escape>"))))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-popover-keeps-instance-state-and-independent-open-inputs ()
  "Two controlled popovers have independent state and clean up their slots."
  (with-temp-buffer
    (let ((open (etaf-ref nil)) (count (etaf-ref 0)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 90) :height '(lh 25)
                (etaf-ui-button :ref 'first :id "first" :label "First"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-ui-popover :open open :anchor "first"
                              :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-button :label "Increment" :on-press (lambda () (cl-incf (etaf-value count)))))
                (etaf-ui-popover :open nil :anchor "absent" :on-close #'ignore
                  (text "Not open")))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-focus runtime 'first)
              (etaf-activate runtime)
              (etaf-activate runtime)
              (should (= 1 (etaf-value count)))
              (should-not (string-match-p "Not open" (buffer-string)))
              (setf (etaf-value open) nil)
              (should (eq 'first (etaf-focused-host-ref runtime)))
              (should-not (etaf-ui-surface-test--control runtime "Increment"))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-nested-dialog-covers-parent-and-restores-its-controls ()
  "A nested modal blocks the outer panel and restores it on close."
  (with-temp-buffer
    (let ((inner (etaf-ref nil)) (outer (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 30)
                (etaf-ui-dialog :open outer :title "Outer"
                             :on-close (lambda () (setf (etaf-value outer) nil))
                  (etaf-ui-button :ref 'nested-entry :label "Open inner"
                               :on-press (lambda () (setf (etaf-value inner) t)))
                  (etaf-ui-dialog :open inner :title "Inner" :width '(ch 32)
                               :on-close (lambda () (setf (etaf-value inner) nil))
                    (text "Inner content"))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-focus runtime 'nested-entry)
              (etaf-activate runtime)
              (should (string-match-p "Inner content" (buffer-string)))
              (should-not (etaf-host-ref-position runtime 'nested-entry))
              (etaf-ui-surface-test--key "<escape>")
              (should-not (etaf-value inner))
              (should (eq 'nested-entry (etaf-focused-host-ref runtime)))
              (etaf-activate runtime)
              (let* ((map (get-text-property (point-min) 'keymap))
                     (command (and (keymapp map) (lookup-key map [mouse-1])))
                     (last-input-event (list 'mouse-1 (list (selected-window) 1 '(0 . 0) 0))))
                (should (commandp command))
                (call-interactively command))
              (should-not (etaf-value inner))
              (should (etaf-value outer))
              (should (eq 'nested-entry (etaf-focused-host-ref runtime)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-unpainted-popover-does-not-capture-keys ()
  "An unavailable anchor leaves the mounted buffer's ordinary keys usable."
  (with-temp-buffer
    (let ((before (key-binding (kbd "<escape>"))))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 20)
                (etaf-ui-popover :open t :anchor "absent" :on-close #'ignore
                  (etaf-ui-button :label "Not visible" :on-press #'ignore)))))
            (should-not (string-match-p "Not visible" (buffer-string)))
            (should (eq before (key-binding (kbd "<escape>")))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-surfaces-example-composes-menu-dialog-and-input ()
  "The runnable example hands menu focus to a dialog and back to its trigger."
  (let ((buffer (etaf-ui-surfaces-open)))
    (unwind-protect
        (with-current-buffer buffer
          (let* ((runtime (etaf-runtime-for-buffer buffer))
                 (trigger (etaf-ui-surface-test--control runtime "操作")))
            (etaf-focus runtime trigger)
            (etaf-activate runtime)
            (etaf-activate runtime)
            (should-not (etaf-ui-surface-test--control runtime "编辑偏好"))
            (should (etaf-ui-surface-test--control runtime "名称"))
            ;; The text field edits its own published text in place.
            (etaf-focus (etaf-runtime-for-buffer buffer)
                        (etaf-ui-surface-test--control runtime "名称"))
            (etaf-activate (etaf-runtime-for-buffer buffer))
            (should (etaf-text-input-active-p))
            (switch-to-buffer buffer)
            (execute-kbd-macro "新工作空间")
            (etaf-text-input-end)
            (should (string-match-p "新工作空间" (buffer-string)))
            (etaf-ui-surface-test--key "<escape>")
            (should (equal trigger (etaf-focused-host-ref runtime)))
            (should (string-match-p "新工作空间" (buffer-string)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (kill-buffer buffer))))

(ert-deftest etaf-ui-dialog-projects-into-modal-host-with-dimmed-backdrop ()
  "A centered dialog delegates to the `child-frame' Portal host and keeps a dimmed backdrop."
  (let ((parent-buf (generate-new-buffer " *dialog-portal-parent*"))
        (portal-buf (generate-new-buffer " *dialog-portal-child*"))
        (open (etaf-ref nil))
        (step (etaf-ref 1))
        (opened-specs nil)
        (updated-specs nil)
        (closed-count 0)
        (prev-host (etaf-portal-host 'child-frame))
        (saved-buf (current-buffer)))
    (unwind-protect
        (with-current-buffer parent-buf
          (let ((etaf-ui-modal-use-child-frame t))
            (etaf-portal-register-host
             'child-frame
             (lambda (spec)
               (push spec opened-specs)
               (etaf-mount portal-buf (plist-get spec :view)
                           (list :viewport-width (or (plist-get spec :width-px) 480)
                                 :viewport-height 24))
               (list :update (lambda (next) (push next updated-specs))
                     :close (lambda ()
                              (cl-incf closed-count)
                              (when-let* ((rt (etaf-runtime-for-buffer portal-buf)))
                                (etaf-unmount rt))))))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                      ((symbol-function 'get-buffer-window)
                       (lambda (buf &optional _)
                         (when (eq buf parent-buf) (selected-window)))))
              (let ((noninteractive nil))
                (etaf-mount
                 parent-buf
                 (etaf-view
                  (column :width '(ch 80) :height '(lh 24)
                    (box :color "#FFFFFF" "Underlay")
                    (etaf-ui-button :ref 'opener :label "Open"
                                 :on-press (lambda () (setf (etaf-value open) t)))
                    (etaf-ui-dialog :open open
                                 :title (format "Portal Modal %d" (etaf-value step))
                                 :width '(ch 44)
                                 :on-close (lambda () (setf (etaf-value open) nil))
                      (etaf-ui-label :text (format "Step %d" (etaf-value step)))))))
                (let* ((runtime (etaf-runtime-for-buffer parent-buf))
                       (before (etaf-ui-surface-test--underlay-face)))
                  (etaf-focus runtime 'opener)
                  (etaf-activate runtime)
                  (should (etaf-value open))
                  (should (= 1 (length opened-specs)))
                  ;; Parent canvas keeps dimmed underlay only, never modal card text.
                  (should (string-match-p "Underlay" (buffer-string)))
                  (should-not (string-match-p "Portal Modal" (buffer-string)))
                  (should-not (equal before (etaf-ui-surface-test--underlay-face)))
                  ;; Portal buffer holds the modal card and updates in place.
                  (with-current-buffer portal-buf
                    (should (string-match-p "Portal Modal 1" (buffer-string)))
                    (should (string-match-p "Step 1" (buffer-string))))
                  (setf (etaf-value step) 2)
                  (should (>= (length updated-specs) 1))
                  (with-current-buffer portal-buf
                    (should (string-match-p "Portal Modal 2" (buffer-string)))
                    (should (string-match-p "Step 2" (buffer-string))))
                  ;; Clicking the dimmed parent backdrop dismisses portal and restores focus.
                  (let* ((backdrop
                          (car (cl-find-if
                                (lambda (entry) (plist-get (cdr entry) :backdrop-filter))
                                (etaf-runtime-host-props-entries runtime))))
                         (click (list 'mouse-1 (list (selected-window) 1 '(0 . 0) 0))))
                    (should backdrop)
                    (let ((last-input-event click))
                      (etaf-dispatch-event runtime backdrop 'press)))
                  (should-not (etaf-value open))
                  (should (= 1 closed-count))
                  (should (equal before (etaf-ui-surface-test--underlay-face)))
                  (should (eq 'opener (etaf-focused-host-ref runtime))))))))
      (etaf-portal-register-host 'child-frame prev-host)
      (when-let* ((rt (etaf-runtime-for-buffer portal-buf))) (etaf-unmount rt))
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf))) (etaf-unmount rt))
      (when (buffer-live-p portal-buf) (kill-buffer portal-buf))
      (when (buffer-live-p parent-buf) (kill-buffer parent-buf))
      (when (buffer-live-p saved-buf) (set-buffer saved-buf)))))

(ert-deftest etaf-ui-dialog-defaults-to-centered-in-buffer-with-uniform-backdrop ()
  "Centered dialogs default to in-buffer rendering with exact vertical centering."
  (should-not etaf-ui-modal-use-child-frame)
  (let ((parent-buf (generate-new-buffer " *dialog-inbuf-default*"))
        (open (etaf-ref nil))
        (host-called 0)
        (prev-host (etaf-portal-host 'child-frame))
        (saved-buf (current-buffer)))
    (unwind-protect
        (with-current-buffer parent-buf
          (etaf-portal-register-host
           'child-frame
           (lambda (_spec) (cl-incf host-called) nil))
          (etaf-mount
           parent-buf
           (etaf-view
            (column :width '(ch 80) :height '(lh 24)
                    :background-color "#FFFFFF"
              (box :color "#111111" "Underlay")
              (etaf-ui-button :ref 'opener :label "Open"
                           :on-press (lambda () (setf (etaf-value open) t)))
              (etaf-ui-dialog :open open :title "Centered In-Buffer" :width '(ch 40)
                           :animated nil
                           :on-close (lambda () (setf (etaf-value open) nil))
                (etaf-ui-label :text "Body line 1")
                (etaf-ui-label :text "Body line 2"))))
           (list :viewport-width (* 80 (frame-char-width))
                 :viewport-height 24))
          (let ((runtime (etaf-runtime-for-buffer parent-buf)))
            (etaf-focus runtime 'opener)
            (etaf-activate runtime)
            (should (etaf-value open))
            ;; Default nil never invokes the child-frame modal host.
            (should (= host-called 0))
            (should (string-match-p "Centered In-Buffer" (buffer-string)))
            ;; Dialog panel is vertically centered in the 24-row viewport
            ;; rather than pinned to the upper fifth.
            (let* ((panel-entry
                    (cl-find-if
                     (lambda (entry) (eq (plist-get (cdr entry) :role) 'dialog))
                     (etaf-runtime-host-props-entries runtime)))
                   (bounds (and panel-entry
                                (etaf-host-ref-bounds runtime (car panel-entry))))
                   (size (and panel-entry
                              (etaf-host-ref-size runtime (car panel-entry))))
                   (top-line (and bounds
                                  (1- (line-number-at-pos (car bounds)))))
                   (height (and size (cdr size))))
              (should top-line)
              (should height)
              (should (= top-line (floor (/ (- 24 height) 2)))))
            ;; Canvas background dimmed uniformly with the backdrop.
            (should-not (equal (plist-get (car (cdr (assq 'default face-remapping-alist)))
                                          :background)
                               "#FFFFFF"))
            ;; Dismiss restores canvas and opener focus.
            (setf (etaf-value open) nil)
            (should-not (string-match-p "Centered In-Buffer" (buffer-string)))
            (should (equal (plist-get (car (cdr (assq 'default face-remapping-alist)))
                                      :background)
                           "#FFFFFF"))
            (should (eq 'opener (etaf-focused-host-ref runtime)))))
      (etaf-portal-register-host 'child-frame prev-host)
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf))) (etaf-unmount rt))
      (when (buffer-live-p parent-buf) (kill-buffer parent-buf))
      (when (buffer-live-p saved-buf) (set-buffer saved-buf)))))

(etaf-define-component etaf-ui-surface-test--themed-icon-modal (&key open)
  "A themed icon rendered alongside a modal dialog with backdrop filter."
  :setup (etaf-theme-provide '(:ui-accent "#123456" :ui-panel-bg "#223344"))
  :render
  (etaf-view
   (column :width '(ch 60) :height '(lh 20)
     (etaf-ui-icon
      :name 'play :set 'svg
      :color (etaf-theme-token :ui-accent "#2F6FE4")
      :face (list :background
                  (etaf-theme-token :ui-missing
                                    (etaf-theme-token :ui-panel-bg "#FFFFFF")
                                    #'downcase)))
     (etaf-ui-dialog :open open :title "Icon Backdrop Check" :animated nil
                  :on-close (lambda () (setf (etaf-value open) nil))
       (etaf-ui-label :text "Dimmed cleanly")))))

(defun etaf-ui-surface-test--face-attr (face key)
  "Return the winning attribute KEY from Emacs FACE property value."
  (cond
   ((null face) nil)
   ((and (consp face) (keywordp (car face))) (plist-get face key))
   ((listp face)
    (cl-some (lambda (item) (etaf-ui-surface-test--face-attr item key)) face))
   (t nil)))

(defun etaf-ui-surface-test--face-has-token-p (face)
  "Return non-nil if FACE contains any unresolved `etaf-theme-token'."
  (cond
   ((etaf-theme-token-p face) t)
   ((consp face)
    (or (etaf-ui-surface-test--face-has-token-p (car face))
        (etaf-ui-surface-test--face-has-token-p (cdr face))))
   (t nil)))

(ert-deftest etaf-ui-icon-resolves-theme-token-under-modal-backdrop ()
  "Deferred Theme tokens on `etaf-ui-icon' resolve before painting and survive modal dimming."
  (with-temp-buffer
    (let ((open (etaf-ref nil)))
      (unwind-protect
          (progn
            (etaf-mount (current-buffer)
                        (etaf-view (etaf-ui-surface-test--themed-icon-modal :open open)))
            (let* ((pos (save-excursion
                          (goto-char (point-min))
                          (and (search-forward "▶" nil t) (match-beginning 0))))
                   (before-face (and pos (get-text-property pos 'face)))
                   (before-fg (etaf-ui-surface-test--face-attr before-face :foreground))
                   (before-bg (etaf-ui-surface-test--face-attr before-face :background)))
              (should pos)
              (should-not (etaf-ui-surface-test--face-has-token-p before-face))
              (should (stringp before-fg))
              (should (equal before-fg "#123456"))
              (should (equal before-bg "#223344"))
              ;; Opening a modal with :backdrop-filter dims the icon without signaling.
              (setf (etaf-value open) t)
              (let* ((text (buffer-substring-no-properties (point-min) (point-max)))
                     (dim-pos (save-excursion
                                (goto-char (point-min))
                                (and (search-forward "▶" nil t) (match-beginning 0))))
                     (dim-face (and dim-pos (get-text-property dim-pos 'face)))
                     (dim-fg (etaf-ui-surface-test--face-attr dim-face :foreground)))
                (should (string-match-p "Icon Backdrop Check" text))
                (should dim-pos)
                (should-not (etaf-ui-surface-test--face-has-token-p dim-face))
                (should (stringp dim-fg))
                (should-not (equal dim-fg before-fg)))
              ;; Closing restores the original resolved foreground.
              (setf (etaf-value open) nil)
              (let* ((after-pos (save-excursion
                                  (goto-char (point-min))
                                  (and (search-forward "▶" nil t) (match-beginning 0))))
                     (after-face (and after-pos (get-text-property after-pos 'face)))
                     (after-fg (etaf-ui-surface-test--face-attr after-face :foreground)))
                (should (equal after-fg "#123456")))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(defun etaf-ui-surface-test--settle (seconds)
  "Let child-frame modal panels finish deferred fits for SECONDS."
  (sit-for seconds)
  (sit-for seconds))

(defun etaf-ui-surface-test--top-frame ()
  "Return the top-level graphical host frame."
  (let ((frame (selected-frame)))
    (while (frame-parent frame)
      (setq frame (frame-parent frame)))
    frame))

(ert-deftest etaf-ui-posframe-hosts-dialog-and-key-help-in-child-frames ()
  "Centered dialogs and key help open in real child frames over dimmed backdrops."
  (skip-unless (display-graphic-p))
  (let* ((etaf-ui-modal-use-child-frame t)
         (origin (selected-frame))
         (parent-buf (generate-new-buffer " *etaf-posframe-modal-parent*"))
         (open (etaf-ref nil))
         (step (etaf-ref 1)))
    (unwind-protect
        (progn
          (switch-to-buffer parent-buf)
          (let ((parent-win (selected-window)))
            (etaf-mount
             parent-buf
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (box :color "#FFFFFF" "Underlay")
                (etaf-ui-button :ref 'opener :label "Open"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-ui-dialog :open open :title "Posframe Dialog" :width '(ch 44)
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-label :text (format "Modal step %d" (etaf-value step)))))))
            (let ((rt (etaf-runtime-for-buffer parent-buf)))
              (etaf-focus rt 'opener)
              (etaf-activate rt)
              (etaf-ui-surface-test--settle 0.15)
              ;; Dialog opens in a focused child frame; parent keeps only dimmed underlay.
              (should (etaf-value open))
              (should-not (eq (selected-frame) origin))
              (should (eq (frame-parent (selected-frame)) origin))
              (with-current-buffer parent-buf
                (should (string-match-p "Underlay" (buffer-string)))
                (should-not (string-match-p "Posframe Dialog" (buffer-string))))
              (with-current-buffer (window-buffer (frame-root-window (selected-frame)))
                (should (string-match-p "Posframe Dialog" (buffer-string)))
                (should (string-match-p "Modal step 1" (buffer-string))))
              ;; Reactive update repaints inside the child frame in place.
              (setf (etaf-value step) 2)
              (etaf-ui-surface-test--settle 0.1)
              (let ((modal-frame (selected-frame)))
                (with-current-buffer (window-buffer (frame-root-window modal-frame))
                  (should (string-match-p "Modal step 2" (buffer-string))))
                ;; Switching the owning window to another buffer hides the modal
                ;; child frame; activation hooks keep it hidden until switching back.
                (with-selected-frame origin
                  (set-window-buffer parent-win (get-buffer-create "*scratch*")))
                (etaf-ui-surface-test--settle 0.05)
                (should-not (frame-visible-p modal-frame))
                (let ((etaf-posframe-hide-inactive t)
                      (last-command-event
                       (list 'mouse-1 (list (frame-root-window modal-frame) 1 '(0 . 0) 0))))
                  (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) t)))
                    (run-hooks 'post-command-hook)))
                (should-not (frame-visible-p modal-frame))
                (with-selected-frame origin
                  (set-window-buffer parent-win parent-buf))
                (etaf-ui-surface-test--settle 0.05)
                (should (frame-visible-p modal-frame))
                (select-frame-set-input-focus modal-frame))
              ;; Escape inside the modal child frame dismisses and returns focus.
              (with-current-buffer (window-buffer (frame-root-window (selected-frame)))
                (let ((cmd (key-binding (kbd "<escape>"))))
                  (should (commandp cmd))
                  (call-interactively cmd)))
              (etaf-ui-surface-test--settle 0.1)
              (should-not (etaf-value open))
              (should (eq (selected-frame) origin))
              (should (eq (selected-window) parent-win))
              (should (eq 'opener (etaf-focused-host-ref rt)))
              ;; Closing a modal child frame externally via `etaf-posframe-hide'
              ;; also dismisses the parent dialog state so backdrop never sticks.
              (etaf-focus rt 'opener)
              (etaf-activate rt)
              (etaf-ui-surface-test--settle 0.15)
              (should (etaf-value open))
              (with-current-buffer (window-buffer (frame-root-window (selected-frame)))
                (etaf-posframe-hide))
              (etaf-ui-surface-test--settle 0.1)
              (should-not (etaf-value open))
              ;; `?` key help also opens in a real child frame where `q` does not kill it,
              ;; and repeated `?` presses never stack nested help frames.
              (etaf-help rt)
              (etaf-ui-surface-test--settle 0.15)
              (let ((help-frame (selected-frame))
                    (frames-before (length (frame-list))))
                (should-not (eq help-frame origin))
                (should (eq (frame-parent help-frame) origin))
                (with-current-buffer (window-buffer (frame-root-window help-frame))
                  (should (string-match-p "快捷键" (buffer-string)))
                  ;; Both remapped `?` and direct `(etaf-help)` stay single-frame.
                  (let* ((raw (key-binding (kbd "?")))
                         (cmd (or (command-remapping raw) raw)))
                    (should (commandp cmd))
                    (call-interactively cmd)
                    (call-interactively cmd))
                  (etaf-help)
                  (etaf-ui-surface-test--settle 0.1)
                  (should (eq (selected-frame) help-frame))
                  (should (= (length (frame-list)) frames-before))
                  (let ((cmd (key-binding (kbd "<escape>"))))
                    (should (commandp cmd))
                    (call-interactively cmd)))
                (etaf-ui-surface-test--settle 0.1)
                (should (eq (selected-frame) origin))))))
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf)))
        (ignore-errors (etaf-unmount rt)))
      (when (buffer-live-p parent-buf)
        (kill-buffer parent-buf)))))


(ert-deftest etaf-ui-posframe-rapid-dialog-toggles-recycle-child-frame ()
  "Rapid centered `etaf-ui-dialog' open/close storms recycle graphical child frames cleanly."
  (skip-unless (display-graphic-p))
  (let ((origin (etaf-ui-surface-test--top-frame)))
    (unwind-protect
        (progn
          ;; 25 rapid centered `etaf-ui-dialog' open/close cycles also reuse the
          ;; parked graphical child frame and restore focus cleanly every time.
          (let* ((etaf-ui-modal-use-child-frame t)
                 (parent-buf (generate-new-buffer " *etaf-posframe-rapid-modal*"))
                 (open (etaf-ref nil))
                 (frames-before (length (frame-list))))
            (unwind-protect
                (progn
                  (with-selected-frame origin
                    (switch-to-buffer parent-buf)
                    (etaf-mount
                     parent-buf
                     (etaf-view
                      (column :width '(ch 80) :height '(lh 24)
                        (box "Base")
                        (etaf-ui-dialog :open open :title "Rapid Modal" :width '(ch 44)
                                     :on-close (lambda () (setf (etaf-value open) nil))
                          (etaf-ui-label :text "Press g repeatedly"))))))
                  (dotimes (_ 25)
                    (setf (etaf-value open) t)
                    (should (etaf-value open))
                    (let ((mf (selected-frame)))
                      (should-not (eq mf origin))
                      (should (eq (frame-parent mf) origin))
                      (should (frame-visible-p mf)))
                    (setf (etaf-value open) nil)
                    (should-not (etaf-value open))
                    (should (eq (selected-frame) origin))
                    (should-not (etaf-posframe-panels)))
                  (should (<= (length (frame-list)) frames-before)))
              (when-let* ((rt (etaf-runtime-for-buffer parent-buf)))
                (ignore-errors (etaf-unmount rt)))
              (when (buffer-live-p parent-buf)
                (kill-buffer parent-buf)))))
      (mapc #'etaf-posframe-hide (etaf-posframe-panels))
      (ignore-errors (select-frame-set-input-focus origin)))))

(ert-deftest etaf-ui-posframe-nested-modal-teardown-restores-active-frame ()
  "Closing an outer modal while a nested help modal is open unwinds both to the active parent frame."
  (skip-unless (display-graphic-p))
  (let* ((etaf-ui-modal-use-child-frame t)
         (origin (etaf-ui-surface-test--top-frame))
         (parent-buf (generate-new-buffer " *etaf-posframe-nested-modal*"))
         (open (etaf-ref nil)))
    (unwind-protect
        (progn
          (with-selected-frame origin
            (switch-to-buffer parent-buf)
            (etaf-mount
             parent-buf
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (box "Host")
                (etaf-ui-dialog :open open :title "Outer Dialog" :width '(ch 44)
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-ui-label :text "Outer body"))))))
          (setf (etaf-value open) t)
          (etaf-ui-surface-test--settle 0.1)
          (let ((outer-frame (selected-frame)))
            (should-not (eq outer-frame origin))
            (with-current-buffer (window-buffer (frame-root-window outer-frame))
              (etaf-help))
            (etaf-ui-surface-test--settle 0.1)
            (should (>= (length (etaf-posframe-panels)) 2))
            ;; Dismissing the outer modal tears down the nested help modal too
            ;; and restores focus to ORIGIN rather than a parked child frame.
            (setf (etaf-value open) nil)
            (etaf-ui-surface-test--settle 0.1)
            (should-not (etaf-posframe-panels))
            (should (eq (selected-frame) origin))
            (should (frame-visible-p origin))))
      (mapc #'etaf-posframe-hide (etaf-posframe-panels))
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf)))
        (ignore-errors (etaf-unmount rt)))
      (when (buffer-live-p parent-buf)
        (kill-buffer parent-buf))
      (ignore-errors (select-frame-set-input-focus origin)))))


(provide 'etaf-ui-surface-tests)
;;; etaf-ui-surface-tests.el ends here
