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
                  (etaf-button :ref 'open :label "Inspect"
                               :on-press (lambda () (setf (etaf-value open) t)))
                  (etaf-drawer :open open :placement side :title "Inspector"
                               :backdrop-brightness 0.88
                               :on-close (lambda () (setf (etaf-value open) nil))
                    (etaf-checkbox :bind checked :label "Reviewed")
                    (slot :name 'footer
                      (etaf-button :label "Done"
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
                (etaf-button :ref 'entry :label "Open"
                             :on-press (lambda ()
                                         (cl-incf pressed)
                                         (setf (etaf-value open) t)))
                (etaf-dialog :open open :title "Preferences"
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-label :text "Content")))))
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
  (dolist (component '(etaf-dialog etaf-drawer))
    (with-temp-buffer
      (let ((open (etaf-ref nil)) (checked (etaf-ref nil)) (closed 0) (pressed 0))
        (unwind-protect
            (progn
              (etaf-mount
               (current-buffer)
               (etaf-view
                (column :width '(ch 80) :height '(lh 30)
                  (etaf-button :ref 'entry :label "Open"
                               :on-press (lambda () (setf (etaf-value open) t)))
                  (etaf-button :ref 'background :label "Background"
                               :on-press (lambda () (cl-incf pressed)))
                  (expr
                   (etaf-node component
                              (list :open open :title "Preferences"
                                    :on-close (lambda ()
                                                (cl-incf closed)
                                                (setf (etaf-value open) nil)))
                              (list (etaf-view (etaf-checkbox :ref 'enabled :bind checked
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
                (etaf-dropdown-menu
                 :label "Actions"
                 :items '((:key edit :label "Edit") (:key delete :label "Delete" :disabled t)
                          (:key copy :label "Copy"))
                 :on-select (lambda (key) (push key selected)))
                (etaf-button :label "Outside" :on-press #'ignore))))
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
     (etaf-dropdown-menu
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
                (etaf-button :ref 'entry :label "Open dialog"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-button :ref 'background :label "Background"
                             :on-press (lambda () (cl-incf background)))
                (etaf-dialog :open open :title "Preferences"
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-checkbox :bind value :label "Enabled")
                  (slot :name 'footer
                    (etaf-button :label "Save"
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
                (etaf-button :ref 'entry :label "Open dialog"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-button :ref 'background :label "Background"
                             :on-press (lambda () (cl-incf background)))
                (etaf-dialog :open open :title "Preferences" :backdrop nil
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-checkbox :ref 'enabled :bind value :label "Enabled")))))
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
                (etaf-label :text "Background")
                (etaf-dialog :open open :title "Settings"
                             :width '(ch 42) :height '(lh 18) :compact t
                             :backdrop nil
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-label :text "One-row content")))))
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
                (etaf-button :ref 'start :label "Start" :on-press #'ignore)
                (etaf-dialog :open open :title "Outer"
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-dropdown-menu :label "Nested"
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
                (etaf-button :ref 'first :id "first" :label "First"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-popover :open open :anchor "first"
                              :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-button :label "Increment" :on-press (lambda () (cl-incf (etaf-value count)))))
                (etaf-popover :open nil :anchor "absent" :on-close #'ignore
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
                (etaf-dialog :open outer :title "Outer"
                             :on-close (lambda () (setf (etaf-value outer) nil))
                  (etaf-button :ref 'nested-entry :label "Open inner"
                               :on-press (lambda () (setf (etaf-value inner) t)))
                  (etaf-dialog :open inner :title "Inner" :width '(ch 32)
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
                (etaf-popover :open t :anchor "absent" :on-close #'ignore
                  (etaf-button :label "Not visible" :on-press #'ignore)))))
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

(ert-deftest etaf-ui-media-viewer-owns-keys-browses-and-closes ()
  "An open viewer outranks application keys, browses, closes and returns focus."
  (with-temp-buffer
    (let* ((open (etaf-ref nil)) (index (etaf-ref 0)) (app-keys 0)
           (app-map (make-sparse-keymap)))
      (keymap-set app-map "x" (lambda () (interactive) (cl-incf app-keys)))
      (keymap-set app-map "n" (lambda () (interactive) (cl-incf app-keys)))
      (setq-local emulation-mode-map-alists
                  (cons (list (cons 'etaf-ui-media-test-app app-map))
                        emulation-mode-map-alists))
      (setq-local etaf-ui-media-test-app t)
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-button :ref 'thumb :label "Photo"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-media-viewer
                 :open open :src "missing.png" :source-size '(400 . 300)
                 :title (format "Photo %d" (etaf-value index))
                 :caption "Harbor at dusk"
                 :on-close (lambda () (setf (etaf-value open) nil))
                 :on-previous (lambda () (etaf-update-value index #'1-))
                 :on-next (lambda () (etaf-update-value index #'1+))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-focus runtime 'thumb)
              (etaf-activate runtime)
              (should (string-match-p "Photo 0" (buffer-string)))
              (should (string-match-p "Harbor at dusk" (buffer-string)))
              (should-not (etaf-host-ref-position runtime 'thumb))
              (etaf-ui-surface-test--key "n")
              (etaf-ui-surface-test--key "<right>")
              (should (= (etaf-value index) 2))
              (should (string-match-p "Photo 2" (buffer-string)))
              (etaf-ui-surface-test--key "<left>")
              (etaf-ui-surface-test--key "p")
              (should (= (etaf-value index) 0))
              (etaf-ui-surface-test--key "x")
              (should (= app-keys 0))
              (etaf-ui-surface-test--key "q")
              (should-not (etaf-value open))
              (should (eq 'thumb (etaf-focused-host-ref runtime)))
              (etaf-ui-surface-test--key "x")
              (should (= app-keys 1))
              (setf (etaf-value open) t)
              (etaf-ui-surface-test--key "<escape>")
              (should-not (etaf-value open))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-media-viewer-closes-on-backdrop-and-close-control ()
  "Clicking the preview, canvas, or outside never closes; Close button and Escape do."
  (with-temp-buffer
    (let ((open (etaf-ref t)) (closed 0) (dismissed nil))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :ref 'root :width '(ch 80) :height '(lh 24)
                      :on-press-capture
                      (lambda () (push (etaf-ui-dismiss-outside-press) dismissed))
                (etaf-button :ref 'bg-btn :label "Outer" :on-press #'ignore)
                (etaf-media-viewer
                 :open open :src "missing.png" :source-size '(400 . 300)
                 :title "Album"
                 :on-close (lambda ()
                             (cl-incf closed)
                             (setf (etaf-value open) nil))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer)))
                  (click (list 'mouse-1 (list (selected-window) 1 '(0 . 0) 0))))
              ;; Keyboard press on panel does not close.
              (let ((last-input-event ?\s))
                (etaf-dispatch-event runtime (etaf-ui-surface-test--control runtime "Album")
                                     'press))
              (should (= closed 0))
              ;; Pointer click on preview/panel canvas does NOT close.
              (let ((last-input-event click))
                (etaf-dispatch-event runtime (etaf-ui-surface-test--control runtime "Album")
                                     'press))
              (should (= closed 0))
              (should (etaf-value open))
              ;; Outside press capture calling `etaf-ui-dismiss-outside-press' does NOT close.
              (let ((last-input-event click))
                (etaf-dispatch-event runtime 'bg-btn 'press))
              (should (equal dismissed '(0 0 0)))
              (should (= closed 0))
              (should (etaf-value open))
              ;; Top-right close button DOES close.
              (etaf-dispatch-event runtime (etaf-ui-surface-test--control runtime "Close (Esc)")
                                   'press)
              (should (= closed 1))
              (should-not (string-match-p "Album" (buffer-string)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-media-viewer-hides-the-mounted-buffer-cursor ()
  "Opening from another buffer hides and later restores the app buffer's cursor."
  (let ((app (generate-new-buffer " *viewer-app*"))
        (open (etaf-ref nil)))
    (unwind-protect
        (progn
          (with-current-buffer app
            (setq-local cursor-type 'bar)
            (etaf-mount
             app
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :src "missing.png" :source-size '(400 . 300)
                 :on-close (lambda () (setf (etaf-value open) nil)))))))
          (with-temp-buffer
            (setf (etaf-value open) t)
            (should (eq (buffer-local-value 'cursor-type (current-buffer))
                        (default-value 'cursor-type)))
            (should-not (buffer-local-value 'cursor-type app))
            (setf (etaf-value open) nil)
            (should (eq (buffer-local-value 'cursor-type app) 'bar))))
      (when-let* ((runtime (etaf-runtime-for-buffer app)))
        (etaf-unmount runtime))
      (kill-buffer app))))

(ert-deftest etaf-ui-media-viewer-shows-audio-with-a-transport ()
  "An audio viewer shows the speaker stage, its total time and the caption."
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'audio :src "missing.ogg" :duration 90
                 :title "Voice message" :caption "Hello there"
                 :autoplay nil
                 :on-close (lambda () (setf (etaf-value open) nil))))))
            (should (string-match-p "Voice message" (buffer-string)))
            (should (string-match-p "0:00 / 1:30" (buffer-string)))
            (should (string-match-p "Hello there" (buffer-string))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-media-viewer-supports-audio-volume-and-playback-keys ()
  "MediaViewer accepts `:audio', `:volume', `:on-ended' and handles j/l and [/] keys."
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'audio :src "missing.ogg" :duration 90
                 :title "Audio clip" :autoplay nil
                 :audio t :volume 80 :on-ended #'ignore
                 :on-close (lambda () (setf (etaf-value open) nil))))))
            (should (string-match-p "0:00 / 1:30" (buffer-string)))
            (etaf-ui-surface-test--key "l")
            (should (string-match-p "0:10 / 1:30" (buffer-string)))
            (etaf-ui-surface-test--key "j")
            (should (string-match-p "0:00 / 1:30" (buffer-string)))
            (etaf-ui-surface-test--key "[")
            (etaf-ui-surface-test--key "]")
            (should (etaf-value open)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-dialog-projects-into-modal-host-with-dimmed-backdrop ()
  "A centered dialog delegates to `etaf-ui-modal-host-function' and keeps a dimmed backdrop."
  (let ((parent-buf (generate-new-buffer " *dialog-portal-parent*"))
        (portal-buf (generate-new-buffer " *dialog-portal-child*"))
        (open (etaf-ref nil))
        (step (etaf-ref 1))
        (opened-specs nil)
        (updated-specs nil)
        (closed-count 0)
        (saved-buf (current-buffer)))
    (unwind-protect
        (with-current-buffer parent-buf
          (let ((etaf-ui-modal-use-child-frame t)
                (etaf-ui-modal-host-function
                 (lambda (spec)
                   (push spec opened-specs)
                   (etaf-mount portal-buf (plist-get spec :view)
                               (list :viewport-width (or (plist-get spec :width-px) 480)
                                     :viewport-height 24))
                   (list :update (lambda (next) (push next updated-specs))
                         :close (lambda ()
                                  (cl-incf closed-count)
                                  (when-let* ((rt (etaf-runtime-for-buffer portal-buf)))
                                    (etaf-unmount rt)))))))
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
                    (etaf-button :ref 'opener :label "Open"
                                 :on-press (lambda () (setf (etaf-value open) t)))
                    (etaf-dialog :open open
                                 :title (format "Portal Modal %d" (etaf-value step))
                                 :width '(ch 44)
                                 :on-close (lambda () (setf (etaf-value open) nil))
                      (etaf-label :text (format "Step %d" (etaf-value step)))))))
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
        (saved-buf (current-buffer)))
    (unwind-protect
        (with-current-buffer parent-buf
          (let ((etaf-ui-modal-host-function
                 (lambda (_spec) (cl-incf host-called) nil)))
            (etaf-mount
             parent-buf
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                      :background-color "#FFFFFF"
                (box :color "#111111" "Underlay")
                (etaf-button :ref 'opener :label "Open"
                             :on-press (lambda () (setf (etaf-value open) t)))
                (etaf-dialog :open open :title "Centered In-Buffer" :width '(ch 40)
                             :animated nil
                             :on-close (lambda () (setf (etaf-value open) nil))
                  (etaf-label :text "Body line 1")
                  (etaf-label :text "Body line 2"))))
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
              (should (eq 'opener (etaf-focused-host-ref runtime))))))
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf))) (etaf-unmount rt))
      (when (buffer-live-p parent-buf) (kill-buffer parent-buf))
      (when (buffer-live-p saved-buf) (set-buffer saved-buf)))))

(ert-deftest etaf-ui-media-viewer-supports-animation-kind-and-frame-controls ()
  "`etaf-media-viewer' supports `:kind 'animation' with SPC, ,/., s and gallery keys."
  (with-temp-buffer
    (let* ((open (etaf-ref t))
           (idx (etaf-ref 0))
           (frame-val 0)
           (playing-val t)
           (toggled 0)
           (stepped 0)
           (stepped-back 0)
           (etaf-video-driver
            (list :animation-toggle (lambda (_h)
                                      (cl-incf toggled)
                                      (setq playing-val (not playing-val)))
                  :animation-step (lambda (_h)
                                    (cl-incf stepped)
                                    (setq playing-val nil
                                          frame-val (mod (1+ frame-val) 3)))
                  :animation-step-back (lambda (_h)
                                         (cl-incf stepped-back)
                                         (setq playing-val nil
                                               frame-val (mod (1- frame-val) 3)))
                  :animation-state (lambda (_h)
                                     (list :playing playing-val
                                           :frame frame-val
                                           :frame-count 3
                                           :ended nil)))))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 90) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'animation :src "missing.gif"
                 :source-size '(160 . 120)
                 :title "demo.gif" :caption "Looping demo"
                 :on-close (lambda () (setf (etaf-value open) nil))
                 :on-previous (lambda () (etaf-update-value idx #'1-))
                 :on-next (lambda () (etaf-update-value idx #'1+))))))
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "demo\\.gif" text))
              (should (string-match-p "1 / 3" text))
              (should (string-match-p "Looping demo" text))
              (should-not (string-match-p "灯箱" text)))
            ;; SPC toggles, . steps forward, , steps back, s cycles speed.
            (etaf-ui-surface-test--key "SPC")
            (should (= toggled 1))
            (etaf-ui-surface-test--key ".")
            (should (= stepped 1))
            (should (string-match-p "2 / 3" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-ui-surface-test--key ",")
            (should (= stepped-back 1))
            (should (string-match-p "1 / 3" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-ui-surface-test--key "s")
            (should (string-match-p "1\\.25x" (buffer-substring-no-properties (point-min) (point-max))))
            ;; Arrow keys browse gallery on animations just like images.
            (etaf-ui-surface-test--key "<right>")
            (should (= (etaf-value idx) 1))
            (etaf-ui-surface-test--key "<left>")
            (should (= (etaf-value idx) 0)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(etaf-define-component etaf-ui-surface-test--mock-video
    (&key src columns rows mode autoplay loop audio speed handle)
  "Mock video component for `etaf-media-card' unit tests."
  :render
  (progn
    (ignore columns rows mode autoplay loop audio speed handle)
    (etaf-node 'text nil (list (format "[MOCK-VIDEO %s]" (or src ""))))))

(ert-deftest etaf-ui-media-card-renders-all-kinds-and-symmetric-keys ()
  "`etaf-media-card' renders modern hover player controls and 1A keys without `灯箱'."
  (with-temp-buffer
    (let* ((playing (etaf-ref nil))
           (viewer-opens nil)
           (toggles 0)
           (tmp-img (make-temp-file "etaf-card-" nil ".png"))
           (tmp-gif (make-temp-file "etaf-card-" nil ".gif"))
           (tmp-aud (make-temp-file "etaf-card-" nil ".mp3"))
           (etaf-video-driver
            (list :component 'etaf-ui-surface-test--mock-video
                  :ffmpeg-available-p (lambda () t)
                  :probe (lambda (src &key kind)
                           (list :kind (or kind
                                           (cond ((string-suffix-p ".gif" src) 'animation)
                                                 ((string-suffix-p ".mp3" src) 'audio)
                                                 (t 'image)))
                                 :source src
                                 :remote (string-prefix-p "https://" src)
                                 :exists (file-exists-p src)
                                 :width 320 :height 180
                                 :animated (string-suffix-p ".gif" src)
                                 :duration 24
                                 :playable t)))))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 84) :item-gap '(lh 1)
                (etaf-media-card
                 :src tmp-img :kind 'image :alt "Diagram"
                 :source-size '(320 . 180) :exists t
                 :on-open-viewer (lambda () (push 'image viewer-opens)))
                (etaf-media-card
                 :src tmp-gif :kind 'animation :alt "Demo GIF"
                 :source-size '(320 . 180) :exists t
                 :on-open-viewer (lambda () (push 'animation viewer-opens)))
                (etaf-media-card
                 :src "https://example.invalid/demo.mp4" :kind 'video :alt "Remote Clip"
                 :duration 24 :playable t
                 :playing playing
                 :on-toggle-play (lambda ()
                                   (cl-incf toggles)
                                   (etaf-update-value playing #'not))
                 :on-open-viewer-at (lambda (pos) (push (cons 'video pos) viewer-opens)))
                (etaf-media-card
                 :src tmp-aud :kind 'audio :alt "Voice Clip" :duration 4
                 :exists t :playable t)
                (etaf-media-card
                 :src "/nonexistent/missing.png" :kind 'image :alt "Missing"
                 :exists nil))))
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "Diagram" text))
              (should (string-match-p "GIF" text))
              (should (string-match-p "Demo GIF" text))
              (should (string-match-p "Remote Clip" text))
              (should (string-match-p "0:24" text))
              (should (string-match-p "Voice Clip" text))
              (should (string-match-p "Missing" text))
              ;; Never expose obsolete `灯箱' wording.
              (should-not (string-match-p "灯箱" text)))
            ;; Move point onto the remote video card: SPC toggles inline play, RET opens viewer.
            (goto-char (point-min))
            (should (search-forward "Remote Clip" nil t))
            (backward-char 2)
            (etaf-ui-surface-test--key "SPC")
            (should (= toggles 1))
            (should (etaf-value playing))
            ;; Hovering reveals player transport dock with expand button.
            (let ((help (get-text-property (point) 'help-echo)))
              (when (functionp help)
                (funcall help (selected-window) (current-buffer) (point))))
            ;; RET / f on video opens floating viewer carrying live position.
            (etaf-ui-surface-test--key "RET")
            (should (eq 'video (caar viewer-opens)))
            ;; Audio card starts and truly kills process on pause (never leaves ffplay alive).
            (let ((deleted nil)
                  (started 0)
                  (live t)
                  (fake-proc (make-symbol "fake-ffplay")))
              (cl-letf (((symbol-function 'executable-find)
                         (lambda (cmd &rest _)
                           (if (equal cmd "ffplay") "/usr/bin/ffplay" nil)))
                        ((symbol-function 'make-process)
                         (lambda (&rest plist)
                           (when-let* ((b (plist-get plist :buffer)))
                             (when (buffer-live-p b) (kill-buffer b)))
                           (cl-incf started)
                           (setq live t)
                           fake-proc))
                        ((symbol-function 'process-live-p)
                         (lambda (p) (and (eq p fake-proc) live)))
                        ((symbol-function 'delete-process)
                         (lambda (p)
                           (when (eq p fake-proc)
                             (setq live nil deleted (1+ (or deleted 0)))))))
                (goto-char (point-min))
                (should (search-forward "Voice Clip" nil t))
                (backward-char 2)
                (etaf-ui-surface-test--key "SPC")
                (should (= started 1))
                (should live)
                (etaf-ui-surface-test--key "SPC")
                (should-not live)
                (should (eql deleted 1))))
            ;; Configurable frame/audio padding variables mount cleanly with valid values.
            (should (= etaf-ui-media-card-frame-padding 2))
            (should (equal etaf-ui-media-card-audio-padding '((px 8) (ch 2))))
            (let ((etaf-ui-media-card-frame-padding 4)
                  (etaf-ui-media-card-audio-padding '((px 8) (ch 3))))
              (dolist (pad '(0 2 6))
                (let ((pad-buf (generate-new-buffer " *pad-card*")))
                  (unwind-protect
                      (progn
                        (etaf-mount
                         pad-buf
                         (etaf-view
                          (column :width '(ch 60)
                            (etaf-media-card :src tmp-img :kind 'image :alt "Padded"
                                             :source-size '(320 . 180) :exists t
                                             :frame-padding pad)
                            (etaf-media-card :src tmp-aud :kind 'audio :alt "Audio Pad"
                                             :duration 4 :exists t :playable t))))
                        (with-current-buffer pad-buf
                          (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
                            (should (string-match-p "Padded" txt))
                            (should (string-match-p "Audio Pad" txt)))))
                    (when-let* ((rt (etaf-runtime-for-buffer pad-buf)))
                      (etaf-unmount rt))
                    (when (buffer-live-p pad-buf) (kill-buffer pad-buf))))))
            ;; Invalid kind or negative `:frame-padding' signals component call error.
            (should-error
             (etaf-mount
              (generate-new-buffer " *invalid-card*")
              (etaf-view (etaf-media-card :src "x" :kind 'bogus)))
             :type 'etaf-component-call-error)
            (should-error
             (etaf-mount
              (generate-new-buffer " *invalid-card*")
              (etaf-view (etaf-media-card :src tmp-img :kind 'image :frame-padding -1)))
             :type 'etaf-component-call-error))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))
        (when-let* ((b (get-buffer " *invalid-card*")))
          (kill-buffer b))
        (dolist (f (list tmp-img tmp-gif tmp-aud))
          (when (file-exists-p f) (delete-file f)))))))

(ert-deftest etaf-ui-media-viewer-zoom-and-media-open-folder ()
  "`etaf-media-viewer' supports image zoom keys and `etaf-media-open' browses a folder."
  (let* ((dir (make-temp-file "etaf-media-open-" t))
         (img1 (expand-file-name "01-alpha.png" dir))
         (img2 (expand-file-name "02-beta.png" dir))
         (etaf-ui-media-use-posframe nil)
         (opened-buf nil))
    (unwind-protect
        (progn
          (write-region "fake" nil img1 nil 'silent)
          (write-region "fake" nil img2 nil 'silent)
          (setq opened-buf (etaf-media-open img1))
          (should (buffer-live-p opened-buf))
          (with-current-buffer opened-buf
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "01-alpha\\.png" text))
              (should (string-match-p "1 / 2" text))
              (should (string-match-p "适配" text)))
            ;; Zoom to 100% (`1'), step zoom in (`+'), reset to fit (`0').
            (etaf-ui-surface-test--key "1")
            (should (string-match-p "100%" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-ui-surface-test--key "+")
            (should (string-match-p "125%" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-ui-surface-test--key "0")
            (should (string-match-p "适配" (buffer-substring-no-properties (point-min) (point-max))))
            ;; Navigate to sibling media file via right arrow.
            (etaf-ui-surface-test--key "<right>")
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "02-beta\\.png" text))
              (should (string-match-p "2 / 2" text)))
            ;; Close with `q'.
            (etaf-ui-surface-test--key "q"))
          (should-not (buffer-live-p opened-buf)))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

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
     (etaf-dialog :open open :title "Icon Backdrop Check" :animated nil
                  :on-close (lambda () (setf (etaf-value open) nil))
       (etaf-label :text "Dimmed cleanly")))))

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

(etaf-define-component etaf-ui-surface-test--themed-media-viewer (&key open theme)
  "Mount `etaf-media-viewer' under an explicit THEME."
  :setup (etaf-theme-provide theme)
  :render
  (etaf-view
   (column :width '(ch 80) :height '(lh 24)
     (etaf-media-viewer
      :open open :kind 'image
      :src '(image :type svg :data "<svg/>")
      :title "Light Check"
      :on-close (lambda () (setf (etaf-value open) nil))))))

(defun etaf-ui-surface-test--viewer-title-bg ()
  "Return the rendered `:background' hex string at `Light Check' in current buffer."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward "Light Check" nil t)
      (etaf-ui-surface-test--face-attr
       (get-text-property (match-beginning 0) 'face)
       :background))))

(ert-deftest etaf-ui-media-viewer-follows-active-theme-and-toggles ()
  "`etaf-media-viewer' follows active light/dark themes by default and toggles via `t'."
  (should (eq etaf-ui-media-viewer-theme 'auto))
  (let* ((light-theme (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg "#1C2128" :accent "#2F6FE4")))
         (dark-theme (etaf-ui-theme-tokens '(:bg "#283237" :fg "#E8ECF1" :accent "#5AA7D6")))
         (etaf-ui-media-use-posframe nil))
    (cl-flet ((mount-check (theme mode expected-btn light-surface-p)
                (with-temp-buffer
                  (let ((etaf-ui-media-viewer-theme mode)
                        (open (etaf-ref t)))
                    (unwind-protect
                        (progn
                          (etaf-mount
                           (current-buffer)
                           (etaf-view
                            (etaf-ui-surface-test--themed-media-viewer
                             :open open :theme theme)))
                          (let ((txt (buffer-substring-no-properties (point-min) (point-max)))
                                (bg (etaf-ui-surface-test--viewer-title-bg)))
                            (should (string-match-p "Light Check" txt))
                            (should (string-match-p expected-btn txt))
                            (should (stringp bg))
                            (if light-surface-p
                                (should (> (etaf-ui-color-contrast bg "#000000") 10.0))
                              (should (> (etaf-ui-color-contrast bg "#FFFFFF") 10.0)))))
                      (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                        (etaf-unmount rt)))))))
      (mount-check light-theme 'auto "暗底" t)
      (mount-check dark-theme 'auto "浅底" nil)
      (mount-check light-theme 'dark "浅底" nil)
      (mount-check dark-theme 'light "暗底" t))
    ;; Mounted viewer under a light theme renders light surface and flips live on `t'.
    (with-temp-buffer
      (let ((etaf-ui-media-viewer-theme 'auto)
            (open (etaf-ref t)))
        (unwind-protect
            (progn
              (etaf-mount
               (current-buffer)
               (etaf-view
                (etaf-ui-surface-test--themed-media-viewer
                 :open open :theme light-theme)))
              (let ((bg1 (etaf-ui-surface-test--viewer-title-bg)))
                (should (string-match-p "暗底" (buffer-substring-no-properties (point-min) (point-max))))
                (should (> (etaf-ui-color-contrast bg1 "#000000") 10.0))
                (etaf-ui-surface-test--key "t")
                (let ((bg2 (etaf-ui-surface-test--viewer-title-bg)))
                  (should (string-match-p "浅底" (buffer-substring-no-properties (point-min) (point-max))))
                  (should (> (etaf-ui-color-contrast bg2 "#FFFFFF") 10.0))
                  (should-not (equal bg1 bg2)))
                (etaf-ui-surface-test--key "t")
                (should (string-match-p "暗底" (buffer-substring-no-properties (point-min) (point-max))))
                (should (equal (etaf-ui-surface-test--viewer-title-bg) bg1))))
          (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
            (etaf-unmount rt)))))))

(ert-deftest etaf-ui-media-viewer-audio-card-wraps-full-title-with-padding ()
  "`etaf-media-viewer' audio stage renders a padded card without truncating long titles."
  (let* ((dir (make-temp-file "etaf-audio-stage-" t))
         (mp3 (expand-file-name "White Cherry Blossom (Full Acoustic Edition).mp3" dir))
         (etaf-ui-media-use-posframe nil)
         (long-title "하얀 벚꽃잎이 불어오는 날 (White Cherry Blossom Full Edition)")
         (open (etaf-ref t)))
    (unwind-protect
        (progn
          (write-region "fake-mp3" nil mp3 nil 'silent)
          (with-temp-buffer
            (unwind-protect
                (progn
                  (etaf-mount
                   (current-buffer)
                   (etaf-view
                    (column :width '(ch 96) :height '(lh 26)
                      (etaf-media-viewer
                       :open open :kind 'audio :src mp3
                       :title long-title
                       :caption "5.5 MB  ·  its okay to be sad"
                       :duration 355 :autoplay nil
                       :on-close (lambda () (setf (etaf-value open) nil))))))
                  (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
                    ;; Every word of the long multilingual title appears intact (no mid-word clip).
                    (should (string-match-p "하얀" txt))
                    (should (string-match-p "벚꽃잎이" txt))
                    (should (string-match-p "White" txt))
                    (should (string-match-p "Cherry" txt))
                    (should (string-match-p "Blossom" txt))
                    (should (string-match-p "Edition" txt))
                    (should (string-match-p "已暂停" txt))
                    (should (string-match-p "5\\.5 MB" txt))
                    (should (string-match-p "0:00 / 5:55" txt))
                    ;; Title sits inside the centered padded card (well right of left edge).
                    (let ((stage-title-line
                           (cl-find-if (lambda (l) (string-match-p "하얀" l))
                                       (nthcdr 3 (split-string txt "\n")))))
                      (should stage-title-line)
                      (should (>= (string-match "하얀" stage-title-line) 8)))))
              (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                (etaf-unmount rt)))))
      (delete-directory dir t))))

(ert-deftest etaf-ui-media-viewer-switches-audio-process-on-track-change ()
  "Switching tracks in `etaf-media-open' stops the previous ffplay and starts the new track."
  (let* ((dir (make-temp-file "etaf-audio-switch-" t))
         (a1 (expand-file-name "01-first.mp3" dir))
         (a2 (expand-file-name "02-second.mp3" dir))
         (img (expand-file-name "03-cover.png" dir))
         (etaf-ui-media-use-posframe nil)
         (opened-buf nil)
         (launched nil)
         (live-procs nil)
         (killed nil)
         (counter 0))
    (unwind-protect
        (progn
          (write-region "fake-1" nil a1 nil 'silent)
          (write-region "fake-2" nil a2 nil 'silent)
          (write-region "fake-img" nil img nil 'silent)
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (cmd &rest _)
                       (when (equal cmd "ffplay") "/usr/bin/ffplay")))
                    ((symbol-function 'make-process)
                     (lambda (&rest plist)
                       (when-let* ((b (plist-get plist :buffer)))
                         (when (buffer-live-p b) (kill-buffer b)))
                       (let* ((cmd (plist-get plist :command))
                              (src (car (last cmd)))
                              (ss (cadr (member "-ss" cmd)))
                              (proc (make-symbol (format "fake-ffplay-%d" (cl-incf counter)))))
                         (push (list proc src ss) launched)
                         (push proc live-procs)
                         proc)))
                    ((symbol-function 'process-live-p)
                     (lambda (p) (and (memq p live-procs) t)))
                    ((symbol-function 'delete-process)
                     (lambda (p)
                       (when (memq p live-procs)
                         (setq live-procs (delq p live-procs))
                         (push p killed)))))
            (setq opened-buf (etaf-media-open a1))
            (should (buffer-live-p opened-buf))
            ;; 1. Track 1 starts immediately.
            (should (= (length launched) 1))
            (should (equal (nth 1 (car launched)) a1))
            (should (= (length live-procs) 1))
            (let ((p1 (car (car launched))))
              (with-current-buffer opened-buf
                ;; 2. Switch to Track 2: kills Track 1 and starts Track 2 from 0.000.
                (etaf-ui-surface-test--key "<right>")
                (should (memq p1 killed))
                (should (= (length launched) 2))
                (should (equal (nth 1 (car launched)) a2))
                (should (equal (nth 2 (car launched)) "0.000"))
                (should (= (length live-procs) 1))
                (should (string-match-p "02-second"
                                        (buffer-substring-no-properties (point-min) (point-max))))
                (let ((p2 (car (car launched))))
                  ;; 3. Toggling theme on same track does NOT interrupt playback.
                  (etaf-ui-surface-test--key "t")
                  (should (= (length launched) 2))
                  (should (memq p2 live-procs))
                  ;; 4. Switch from audio to image: kills Track 2 and starts nothing.
                  (etaf-ui-surface-test--key "<right>")
                  (should (memq p2 killed))
                  (should (null live-procs))
                  (should (= (length launched) 2))
                  ;; 5. Switch back from image to Track 2: resumes autoplay of Track 2.
                  (etaf-ui-surface-test--key "<left>")
                  (should (= (length launched) 3))
                  (should (equal (nth 1 (car launched)) a2))
                  (should (= (length live-procs) 1))
                  ;; 6. Closing kills the active audio process cleanly.
                  (etaf-ui-surface-test--key "q")))
              (should (null live-procs)))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(ert-deftest etaf-ui-media-viewer-opens-video-player-with-single-source-arg ()
  "Header `在视频播放器打开' button closes viewer and passes a single source arg."
  (let* ((dir (make-temp-file "etaf-video-handoff-" t))
         (vid (expand-file-name "clip.mp4" dir))
         (etaf-ui-media-use-posframe nil)
         (opened-buf nil)
         (player-calls nil))
    (unwind-protect
        (progn
          (write-region "fake-mp4" nil vid nil 'silent)
          (cl-letf (((symbol-function 'locate-library)
                     (lambda (lib &rest _)
                       (when (equal lib "etaf-video-player") "/fake/etaf-video-player.el")))
                    ((symbol-function 'require)
                     (let ((orig (symbol-function 'require)))
                       (lambda (feature &optional filename noerror)
                         (if (eq feature 'etaf-video-player)
                             'etaf-video-player
                           (funcall orig feature filename noerror)))))
                    ((symbol-function 'etaf-video-player-open)
                     (lambda (&optional source)
                       (push source player-calls))))
            (setq opened-buf (etaf-media-open vid))
            (should (buffer-live-p opened-buf))
            (with-current-buffer opened-buf
              (let* ((rt (etaf-runtime-for-buffer opened-buf))
                     (btn (etaf-ui-surface-test--control rt "在视频播放器打开")))
                (should btn)
                (etaf-dispatch-event rt btn 'press)))
            (should-not (buffer-live-p opened-buf))
            (should (= (length player-calls) 1))
            (should (equal (car player-calls) vid))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(ert-deftest etaf-ui-media-viewer-static-image-skips-poll-timer ()
  "`etaf-media-viewer' runs zero poll timers while viewing a static image or paused audio."
  (let* ((dir (make-temp-file "etaf-viewer-idle-timer-" t))
         (img (expand-file-name "01-photo.png" dir))
         (aud (expand-file-name "02-track.mp3" dir))
         (etaf-ui-media-use-posframe nil)
         (opened-buf nil)
         (live-procs nil)
         (counter 0))
    (unwind-protect
        (progn
          (write-region "fake-png" nil img nil 'silent)
          (write-region "fake-mp3" nil aud nil 'silent)
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (cmd &rest _)
                       (when (equal cmd "ffplay") "/usr/bin/ffplay")))
                    ((symbol-function 'make-process)
                     (lambda (&rest plist)
                       (when-let* ((b (plist-get plist :buffer)))
                         (when (buffer-live-p b) (kill-buffer b)))
                       (let ((proc (make-symbol (format "fake-idle-ffplay-%d" (cl-incf counter)))))
                         (push proc live-procs)
                         proc)))
                    ((symbol-function 'process-live-p)
                     (lambda (p) (and (memq p live-procs) t)))
                    ((symbol-function 'delete-process)
                     (lambda (p) (setq live-procs (delq p live-procs)))))
            (let ((before (copy-sequence timer-list)))
              (setq opened-buf (etaf-media-open img))
              (should (buffer-live-p opened-buf))
              ;; Static image viewer adds zero background poll timers.
              (should (= (length (cl-set-difference timer-list before :test #'eq)) 0))
              (with-current-buffer opened-buf
                ;; Switching to playing audio activates one poll timer.
                (etaf-ui-surface-test--key "<right>")
                (should (= (length (cl-set-difference timer-list before :test #'eq)) 1))
                ;; Pausing audio cancels the poll timer immediately.
                (etaf-ui-surface-test--key "SPC")
                (should (= (length (cl-set-difference timer-list before :test #'eq)) 0))
                ;; Switching back to static image keeps zero timers.
                (etaf-ui-surface-test--key "<left>")
                (should (= (length (cl-set-difference timer-list before :test #'eq)) 0))
                (etaf-ui-surface-test--key "q"))
              (should (= (length (cl-set-difference timer-list before :test #'eq)) 0)))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(ert-deftest etaf-ui-media-card-honors-animation-autoplay-default ()
  "`etaf-media-card' respects the driver's `:animation-autoplay-default' setting."
  (let* ((dir (make-temp-file "etaf-card-autoplay-" t))
         (gif (expand-file-name "demo.gif" dir))
         (buf (generate-new-buffer " *etaf-card-autoplay*"))
         (captured-autoplay 'unset)
         (etaf-video-driver
          (list :probe (lambda (path &rest _)
                         (list :kind 'animation :source path :exists t
                               :width 160 :height 90 :animated t
                               :frame-count 8 :playable t))
                :fit-grid (lambda (_px _mc _mr &rest _) (cons 20 8))
                :animation-component 'etaf-test-fake-anim
                :animation-autoplay-default (lambda () nil))))
    (unwind-protect
        (progn
          (write-region "GIF89a" nil gif nil 'silent)
          (cl-letf (((symbol-function 'etaf-display-capabilities)
                     (lambda (&rest _) (list :tier 'graphic :graphic t :pixels t)))
                    ((symbol-function 'etaf-node)
                     (let ((orig (symbol-function 'etaf-node)))
                       (lambda (tag props children)
                         (when (eq tag 'etaf-test-fake-anim)
                           (setq captured-autoplay (plist-get props :autoplay)))
                         (if (eq tag 'etaf-test-fake-anim)
                             (funcall orig 'box (list :width '(ch 20) :height '(lh 4))
                                      (list (funcall orig 'text nil '("ANIM"))))
                           (funcall orig tag props children))))))
            (etaf-mount
             buf
             (etaf-view
              (etaf-media-card :src gif :caption "Demo GIF"))
             (list :viewport-width 640 :viewport-height 24))
            (should (null captured-autoplay))
            (with-current-buffer buf
              (should (string-match-p "GIF ⏸" (buffer-string))))))
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf))
      (delete-directory dir t))))

(provide 'etaf-ui-surface-tests)
;;; etaf-ui-surface-tests.el ends here
