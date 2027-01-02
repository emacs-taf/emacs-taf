;;; etaf-shell-keys-tests.el --- Shell key help, palette, quick-jump, caret and pane tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(defun etaf-shell-keys-test-press (key)
  "Run the command KEY is bound to in the current buffer, or signal."
  (let ((command (key-binding (kbd key) t)))
    (unless (commandp command) (error "Key %s runs %S" key command))
    (call-interactively command)
    command))

(defvar etaf-shell-keys-test--events nil)

(defun etaf-shell-keys-test-cmd-tag ()
  "Filter notes by tag."
  (interactive)
  (push 'tag etaf-shell-keys-test--events))

(defun etaf-shell-keys-test-cmd-user-extra ()
  "User custom command via keymap-set."
  (interactive)
  (push 'user-extra etaf-shell-keys-test--events))

(etaf-define-keymap etaf-shell-keys-test-static-map
  "Static test keymap for shell help and palette."
  :group "Notes"
  ("t" #'etaf-shell-keys-test-cmd-tag "Tag filter"))

(ert-deftest etaf-shell-keys-static-keymap-reflects-in-help-data ()
  "Native Emacs `keymap-set' reflects immediately in `etaf-help-data'."
  (setq etaf-shell-keys-test--events nil)
  (unwind-protect
      (etaf-test-with-mount
          (runtime
           (etaf-view
             (column :ref 'root :keymap 'etaf-shell-keys-test-static-map
               (box :ref 'card :tab-index 0 "Card"))))
        (etaf-focus runtime 'card)
        (keymap-set etaf-shell-keys-test-static-map "x" #'etaf-shell-keys-test-cmd-user-extra)
        (let* ((hdata (etaf-help-data runtime))
               (labels (mapcan (lambda (g)
                                 (mapcar (lambda (e) (plist-get e :label))
                                         (plist-get g :entries)))
                               (plist-get hdata :groups))))
          (should (member "Tag filter" labels))
          (should (member "User custom command via keymap-set." labels))))
    (keymap-unset etaf-shell-keys-test-static-map "x" t)))

(ert-deftest etaf-shell-keys-help-lists-effective-bindings ()
  "`?' keeps read-only key help inside the application's window and buffer."
  (etaf-test-with-mount
      (runtime
       (etaf-view
         (column :height '(lh 40)
                 :keys (list (list "r" (lambda () (interactive)) "Reload"))
           (box :ref 'save :tab-index 0 :aria-label "Save file" "S")
           (box :ref 'plain :tab-index 0 "Plain control"))))
    (let ((buffers (buffer-list)) (windows (window-list))
          (before (buffer-substring-no-properties (point-min) (point-max))))
      (should (eq (key-binding (kbd "?") t) 'etaf-help))
      (etaf-focus runtime 'save)
      (let ((shown (etaf-help runtime))
            (data (etaf-help-data runtime))
            (text (buffer-substring-no-properties (point-min) (point-max))))
        (should (eq shown (current-buffer)))
        (should (equal buffers (buffer-list)))
        (should (equal windows (window-list)))
        (should (string-match-p "Reload" text))
        (should (string-match-p "M-f" text))
        (should (equal (plist-get data :controls) '("Save file" "Plain control"))))
      (etaf-help-close runtime)
      (should (eq (etaf-focused-host-ref runtime) 'save))
      (should (equal before (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest etaf-shell-keys-mnemonic-action-menu-and-palette ()
  "`etaf-action-menu' executes single-key mnemonic actions; `etaf-palette' runs commands by name."
  (let ((ran nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :ref 'root :keymap 'etaf-shell-keys-test-static-map
             (box :ref 'c1 :tab-index 0 :aria-label "First Note"
                  :on-press (lambda () (push 'pressed ran))
               "First Note"))))
      (etaf-focus runtime 'c1)
      (let ((items (etaf-action-menu
                    "Note Actions"
                    (list (list "e" "Edit note" (lambda () (push 'edit ran)))
                          (list "d" "Delete note" (lambda () (push 'delete ran)) :danger t))
                    runtime 'c1)))
        (should (= (length items) 2))
        (should (string-match-p "\\[e\\]" (etaf-test-text)))
        (should (etaf-item-actions-trigger "e" runtime))
        (should (equal ran '(edit)))
        (should-not (string-match-p "\\[e\\]" (etaf-test-text))))
      ;; Palette executes named command via `completing-read':
      (setq etaf-shell-keys-test--events nil)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt coll &rest _)
                   (let ((all (all-completions "" coll)))
                     (should (member "Tag filter" all))
                     "Tag filter"))))
        (etaf-palette runtime))
      (should (equal etaf-shell-keys-test--events '(tag))))))

(ert-deftest etaf-shell-keys-quick-jump-and-caret ()
  "`etaf-quick-jump' (`M-f') skips `-1' stops and `etaf-caret-toggle' toggles cleanly."
  (let ((clicked nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 48) :height '(lh 8)
                   :pane '(:id main :label "Main")
             (flex :ref 'row1 :justify-content 'space-between :width 'stretch
                   :on-press (lambda () (push 'row1 clicked))
               (text "Alpha note")
               (text "12-22"))
             (box :ref 'hidden-stop :tab-index -1
                  :on-press (lambda () (push 'neg clicked))
               (text "Skip me"))))
         '(:viewport-width 400 :viewport-height 16))
      (let ((codes (etaf-quick-jump t runtime)))
        (should (= (length codes) 1))
        (should (eq (cdar codes) 'row1))
        (should (eq (etaf-quick-jump-input (caar codes) runtime) :activated))
        (should (equal clicked '(row1))))
      (etaf-caret-toggle runtime)
      (should (etaf-caret-active-p runtime))
      (etaf-caret-toggle runtime)
      (should-not (etaf-caret-active-p runtime)))))

(defconst etaf-shell-keys-test-char-px 7
  "Pixel width of one column in the quick-jump badge layout test.")

(defun etaf-shell-keys-test-px (string-or-beg &optional end)
  "Return the pixel width of a string, or of buffer text from BEG to END."
  (let ((width 0))
    (cl-flet ((add (char disp)
                (setq width
                      (+ width
                         (if (and (consp disp) (eq (car disp) 'space))
                             (car (plist-get (cdr disp) :width))
                           (* etaf-shell-keys-test-char-px (char-width char)))))))
      (if (stringp string-or-beg)
          (dotimes (i (length string-or-beg))
            (add (aref string-or-beg i)
                 (get-text-property i 'display string-or-beg)))
        (dolist (pos (number-sequence string-or-beg (1- end)))
          (add (char-after pos) (get-text-property pos 'display)))))
    width))

(ert-deftest etaf-shell-keys-quick-jump-badges-keep-layout ()
  "Quick-jump badges hug their label, never overlap, and never move a line.
Each badge redraws exactly the pixels it hides, including pixel spacers that
are not whole columns in a real frame."
  (cl-letf (((symbol-function 'ebox-display-metrics)
             (lambda (&rest _)
               (list :char-width etaf-shell-keys-test-char-px
                     :line-height 16 :ascent 82))))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 48) :height '(lh 8)
                   :pane '(:id main :label "Main")
             (flex :ref 'row1 :justify-content 'space-between :width 'stretch
                   :on-press #'ignore
               (text "Alpha note")
               (text "12-22"))
             (flex :ref 'row2 :padding '((lh 0) (ch 20)) :width 'stretch
                   :on-press #'ignore
               (text "Beta"))))
         '(:viewport-width 400 :viewport-height 16))
      (should (= (length (etaf-quick-jump t runtime)) 2))
      (let ((ovs (sort (seq-filter (lambda (ov) (overlay-get ov 'etaf-jump-overlay))
                                   (overlays-in (point-min) (point-max)))
                       (lambda (a b) (< (overlay-start a) (overlay-start b))))))
        (should (= (length ovs) 2))
        (dolist (ov ovs)
          (should (equal (overlay-get ov 'display) '(space :width (0))))
          (should (= (etaf-shell-keys-test-px (overlay-get ov 'before-string))
                     (etaf-shell-keys-test-px (overlay-start ov) (overlay-end ov)))))
        (should (<= (overlay-end (car ovs)) (overlay-start (cadr ovs))))
        ;; A padded label keeps all its glyphs: the badge ends right before it.
        (should (eq (char-after (overlay-end (cadr ovs))) ?B))))))

(ert-deftest etaf-shell-key-scope-help-palette-and-pane-memory ()
  "Local focus-scope confines help, palette, and pane entry restoration."
  (let ((offered nil)
        (selection (etaf-ref t))
        (dialog (etaf-ref nil))
        (log nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column :aria-label "Outer"
                  :help "Outer notes"
                  :keys (list (list "q" #'ignore "Outer quit"))
            (box :ref 'outside :tab-index 0 "Outside control")
            (column :focus-scope 'local :aria-label "Inner"
                    :help "Inner notes"
                    :region '(:id app)
                    :keys (list (list "a" #'ignore "Inner action"))
                    :on-dismiss (lambda ()
                                  (push 'return log)
                                  (etaf-focus runtime 'outside))
              (box :ref 'first :tab-index 0 "First")
              (box :ref 'second :tab-index 0
                   :on-dismiss (and (etaf-value selection)
                                    (lambda ()
                                      (push 'selection log)
                                      (etaf-set-value selection nil)))
                   "Inside control")
              (column :if (etaf-value dialog)
                      :focus-scope 'modal
                      :on-dismiss (lambda ()
                                    (push 'dialog log)
                                    (etaf-set-value dialog nil))
                (box :ref 'dialog :tab-index 0 "Dialog"))))))
      (etaf-focus runtime 'second)
      (let ((data (etaf-help-data runtime)))
        (should (equal (plist-get data :title) "Inner"))
        (should (equal (plist-get data :notes) '("Inner notes")))
        (should (member "Inside control" (plist-get data :controls)))
        (should-not (string-match-p "Outer quit" (prin1-to-string data))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq offered (all-completions "" collection))
                   "Inside control")))
        (etaf-palette runtime))
      (should (member "Inner action" offered))
      (should (member "Inside control" offered))
      (should-not (member "Outer quit" offered))
      (should-not (member "Outside control" offered))
      (etaf-help runtime)
      (etaf-shell-keys-test-press "<escape>")
      (should (eq (etaf-focused-host-ref runtime) 'second))
      (etaf-shell-keys-test-press "<escape>")
      (should (equal log '(selection)))
      (etaf-shell-keys-test-press "<escape>")
      (should (equal log '(return selection)))
      (should (eq (etaf-focused-host-ref runtime) 'outside))
      (should (eq (etaf-pane-focus 'app runtime) 'second)))))

(ert-deftest etaf-shell-extension-key-layers-respect-help-and-reserved-question-mark ()
  "Shell reserves `?' for help and surfaces non-shadowed extension key layers in `etaf-help-data'."
  (etaf-test-with-mount
      (runtime
       (etaf-view
        (column :width 'stretch
                :keys (list (list "C-c z" #'ignore "App Z"))
          (box :ref 'btn1 :tab-index 0 :on-press #'ignore (text "Button One")))))
    (should-error
     (etaf-runtime-set-key-layer runtime 'bad (list (list "?" #'ignore "Bad")))
     :type 'etaf-runtime-error)
    (should (etaf-runtime-set-key-layer
             runtime 'demo-ext
             (list (list "C-c z" #'ignore "Shadowed Ext Z")
                   (list "C-c y" #'ignore "Ext Y"))
             "Demo Ext"))
    (let* ((hdata (etaf-help-data runtime))
           (ext-group (cl-find 'extension (plist-get hdata :groups)
                               :key (lambda (g) (plist-get g :kind)))))
      (should ext-group)
      (should (cl-some (lambda (e) (equal (plist-get e :label) "Ext Y"))
                       (plist-get ext-group :entries)))
      (should-not (cl-some (lambda (e) (equal (plist-get e :label) "Shadowed Ext Z"))
                           (plist-get ext-group :entries))))
    (should (= 1 (etaf-runtime-clear-key-layer runtime 'demo-ext)))))

(ert-deftest etaf-shell-inspect-focus-reports-regions-and-help ()
  "`etaf-runtime-inspect-focus' includes shell regions and help data when `etaf-shell' is loaded."
  (etaf-test-with-mount
      (runtime
       (etaf-view
        (column :width '(ch 40)
                :region '(:id main :label "Main" :key ?m :enter card-box)
                :keys `(("x" ,(lambda () nil) "Custom action"))
          (box :ref 'card-box :tab-index 0 (text "Card")))))
    (etaf-focus runtime 'card-box)
    (let* ((finfo (etaf-runtime-inspect-focus runtime))
           (regions (plist-get finfo :regions))
           (help (plist-get finfo :help)))
      (should (= (length regions) 1))
      (should (eq (plist-get (car regions) :id) 'main))
      (should (plist-get help :groups)))))

(ert-deftest etaf-shell-dynamic-pane-index-sync ()
  "Dynamically adding and removing `:pane' keeps `etaf-pane-focus' and `etaf-active-pane' in sync."
  (let ((extras-ref (etaf-ref nil)))
    (etaf-test-with-mount
        (runtime
         (lambda ()
           (etaf-view
            (column
              (expr
               (when (etaf-value extras-ref)
                 (etaf-view
                  (box :pane '(:id main :label "Main")
                       (box :ref 'num-1 :tab-index 0 (text "One"))))))))))
      (should (null (etaf-active-pane runtime)))
      (etaf-set-value extras-ref t)
      (should (eq (etaf-pane-focus 'main runtime) 'num-1))
      (should (eq (etaf-active-pane runtime) 'main))
      (etaf-set-value extras-ref nil)
      (should-error (etaf-pane-focus 'main runtime) :type 'etaf-event-error))))

(ert-deftest etaf-shell-three-state-caret-modality-and-conflict-free-keys ()
  "Applications cleanly separate cursorless `navigation', column-scoped `caret' and `editing' states."
  (let ((buf nil)
        (app-events nil)
        (field-val (etaf-ref "seed"))
        (config (current-window-configuration))
        (transient-mark-mode t))
    (unwind-protect
        (progn
          (setq buf
                (etaf-app-open
                 " *etaf-three-state-caret-test*"
                 (lambda ()
                   (etaf-view
                    (row :width '(ch 64) :height '(lh 8)
                         :keys (list (list "n" (lambda () (push 'app-next app-events)) "Next")
                                     (list "w" (lambda () (push 'app-w app-events)) "App W"))
                      (column :ref 'left-col :width '(ch 18) :height '(lh 8) :overflow 'scroll
                        (box :ref 'nav-btn :tab-index 0
                             :on-press (lambda () (push 'nav-pressed app-events))
                          (text "Jump Button"))
                        (box (text "Sidebar prose")))
                      (column :ref 'main-col :width '(ch 46) :height '(lh 8)
                              :overflow 'scroll :cross-align 'center
                        (column :width '(ch 36)
                          (box (text "First article line for selection"))
                          (box (text "Second article line with words"))
                          (etaf-text-input :ref 'composer :bind field-val
                                           :hide-label t :width '(ch 24)))))))
                 :display t
                 :mount-options '(:viewport-width 512 :viewport-height 8)))
          (with-current-buffer buf
            (let* ((rt (etaf-runtime-for-buffer buf))
                   (win (selected-window))
                   (main-node (etaf-runtime-host-node rt 'main-col))
                   (left-node (etaf-runtime-host-node rt 'left-col))
                   (prose-pos (ebox-cursor-first-text-position main-node buf))
                   (margin-pos (1- prose-pos)))
              ;; 1. Default `navigation' state: cursor is hidden and `n' runs app shortcut.
              (should-not cursor-type)
              (should-not (etaf-caret-active-p rt))
              (execute-kbd-macro (kbd "n"))
              (should (equal app-events '(app-next)))
              ;; 2. Primary click on selectable prose enters `caret' state with visible cursor.
              (let* ((posn (list win prose-pos '(80 . 0) 0 nil prose-pos))
                     (ev (list 'mouse-1 posn 1))
                     (cmd (key-binding [mouse-1] t nil posn)))
                (funcall cmd ev))
              (should (etaf-caret-active-p rt))
              (should cursor-type)
              (should (eq ebox-cursor-locked-pane main-node))
              ;; In `caret' state, `n' and `w' do NOT fire app shortcuts; arrows/M-f/C-SPC/M-w work!
              (execute-kbd-macro (kbd "n w"))
              (should (equal app-events '(app-next)))
              (execute-kbd-macro (kbd "C-SPC M-f M-f"))
              (should (region-active-p))
              ;; First C-g deactivates mark while keeping `caret' state and cursor alive!
              (let ((this-command 'keyboard-quit))
                (run-hooks 'pre-command-hook)
                (when (eq this-command 'keyboard-quit)
                  (deactivate-mark)))
              (should-not (region-active-p))
              (should (etaf-caret-active-p rt))
              (should cursor-type)
              ;; Select two lines across columns and copy via M-w: zero sidebar bleed!
              (execute-kbd-macro (kbd "C-a C-SPC C-n C-e M-w"))
              (should (equal (current-kill 0 t)
                             "First article line for selection\nSecond article line with words"))
              (should (etaf-caret-active-p rt))
              ;; Tab cycles locked pane to `left-col' and back to `main-col'.
              (execute-kbd-macro (kbd "TAB"))
              (should (eq ebox-cursor-locked-pane left-node))
              (execute-kbd-macro (kbd "TAB"))
              (should (eq ebox-cursor-locked-pane main-node))
              ;; 3. Clicking non-text margin exits `caret' state and hides cursor.
              (let* ((posn (list win margin-pos '(150 . 0) 0 nil margin-pos))
                     (ev (list 'mouse-1 posn 1))
                     (cmd (key-binding [mouse-1] t nil posn)))
                (funcall cmd ev))
              (should-not (etaf-caret-active-p rt))
              (should-not cursor-type)
              (execute-kbd-macro (kbd "n"))
              (should (equal app-events '(app-next app-next)))
              ;; 4. Re-enter `caret' state, then open `etaf-text-input' (`editing'):
              ;;    `C-y' pastes copied text, and ending edit returns to cursorless `navigation'!
              (etaf-caret-enter rt main-node prose-pos)
              (should (etaf-caret-active-p rt))
              (kill-new " pasted")
              (etaf-text-input-begin rt 'composer)
              (should-not (etaf-caret-active-p rt))
              (should (equal cursor-type '(bar . 2)))
              (execute-kbd-macro (kbd "C-y"))
              (etaf-text-input-end)
              (should (equal (etaf-value field-val) "seed pasted"))
              (should-not cursor-type))))
      (set-window-configuration config)
      (when (and buf (buffer-live-p buf))
        (ignore-errors (etaf-app-close buf))))))

(provide 'etaf-shell-keys-tests)
;;; etaf-shell-keys-tests.el ends here
