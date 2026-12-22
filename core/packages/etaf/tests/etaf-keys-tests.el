;;; etaf-keys-tests.el --- Static keymaps, modal dismissal, quick-jump and palette -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(defun etaf-keys-test-press (key)
  "Run the command KEY is bound to in the current buffer, or signal."
  (let ((command (key-binding (kbd key) t)))
    (unless (commandp command) (error "Key %s runs %S" key command))
    (call-interactively command)
    command))

(defvar etaf-keys-test--events nil)

(defun etaf-keys-test-cmd-tag ()
  "Filter notes by tag."
  (interactive)
  (push 'tag etaf-keys-test--events))

(defun etaf-keys-test-cmd-refresh ()
  "Refresh notes from disk."
  (interactive)
  (push 'refresh etaf-keys-test--events))

(defun etaf-keys-test-cmd-copy-link ()
  "Copy wiki link."
  (interactive)
  (push 'copy-link etaf-keys-test--events))

(defun etaf-keys-test-cmd-tab-one ()
  "Switch to tab 1."
  (interactive)
  (push 'tab-1 etaf-keys-test--events))

(defun etaf-keys-test-cmd-user-extra ()
  "User custom command via keymap-set."
  (interactive)
  (push 'user-extra etaf-keys-test--events))

(etaf-define-keymap etaf-keys-test-static-map
  "Static test keymap exercising liberated `w', `t', `r' and `1..9'."
  :group "Notes"
  ("t" #'etaf-keys-test-cmd-tag "Tag filter")
  ("r" #'etaf-keys-test-cmd-refresh "Refresh disk")
  ("w" #'etaf-keys-test-cmd-copy-link "Copy [[link]]")
  ("1" #'etaf-keys-test-cmd-tab-one "All notes tab"))

(ert-deftest etaf-keys-static-keymap-liberates-single-letters-and-reflects-keymap-set ()
  "Static `etaf-define-keymap' binds real symbols, frees `w/t/r/1..9' and reflects `keymap-set'."
  (setq etaf-keys-test--events nil)
  (unwind-protect
      (etaf-test-with-mount
          (runtime
           (etaf-view
             (column :ref 'root :keymap 'etaf-keys-test-static-map
               (box :ref 'card :tab-index 0 "Card"))))
        (etaf-focus runtime 'card)
        ;; Real interactive command symbols are exposed directly to `C-h k' / `key-binding':
        (should (eq (key-binding (kbd "t") t) #'etaf-keys-test-cmd-tag))
        (should (eq (key-binding (kbd "r") t) #'etaf-keys-test-cmd-refresh))
        (should (eq (key-binding (kbd "w") t) #'etaf-keys-test-cmd-copy-link))
        (should (eq (key-binding (kbd "1") t) #'etaf-keys-test-cmd-tab-one))
        (etaf-keys-test-press "t")
        (etaf-keys-test-press "r")
        (etaf-keys-test-press "w")
        (etaf-keys-test-press "1")
        (should (equal (nreverse etaf-keys-test--events)
                       '(tag refresh copy-link tab-1)))
        ;; Native Emacs `keymap-set' works immediately and reflects into `etaf-help-data':
        (keymap-set etaf-keys-test-static-map "x" #'etaf-keys-test-cmd-user-extra)
        (should (eq (key-binding (kbd "x") t) #'etaf-keys-test-cmd-user-extra))
        (etaf-keys-test-press "x")
        (should (eq (car etaf-keys-test--events) 'user-extra))
        (let* ((hdata (etaf-help-data runtime))
               (labels (mapcan (lambda (g)
                                 (mapcar (lambda (e) (plist-get e :label))
                                         (plist-get g :entries)))
                               (plist-get hdata :groups))))
          (should (member "Tag filter" labels))
          (should (member "User custom command via keymap-set." labels))))
    (keymap-unset etaf-keys-test-static-map "x" t)))

(ert-deftest etaf-keys-return-uses-live-focus-instead-of-displaced-point ()
  "Return and explicit activation follow live focus across local boundaries."
  (let ((inside 0) (outside 0) (host 0))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column :keys (list (list "RET" (lambda () (cl-incf host)) "Host entry"))
            (box :ref 'outside :on-press (lambda () (cl-incf outside)) "Outside")
            (column :focus-scope 'local
              (box :ref 'inside :tab-index 0
                   :on-press (lambda () (cl-incf inside)) "Inside")))))
      (etaf-focus runtime 'inside)
      (dolist (key '(nil "RET" "<return>"))
        (goto-char (etaf-host-ref-position runtime 'outside))
        (if key (etaf-keys-test-press key) (etaf-activate runtime))
        (should (eq (etaf-focused-host-ref runtime) 'inside)))
      (should (= inside 3))
      (should (= outside 0))
      (should (= host 0)))))

(ert-deftest etaf-keys-help-lists-effective-bindings ()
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

(ert-deftest etaf-keys-resolve-from-focus-outward-and-nearest-wins ()
  "Inner keymaps / `:keys' take precedence over outer ones."
  (let (log)
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :ref 'app
                   :keys (list (list "n" (lambda () (push 'app-n log)) "Next")
                               (list "x" (lambda () (push 'app-x log)) "Delete"))
             (box :ref 'first :tab-index 0 "first")
             (column :ref 'pane
                     :keys (list (list "n" (lambda () (push 'pane-n log))))
               (box :ref 'second :tab-index 0 "second")))))
      (etaf-focus runtime 'first)
      (etaf-keys-test-press "n")
      (etaf-keys-test-press "x")
      (etaf-focus runtime 'second)
      (etaf-keys-test-press "n")
      (etaf-keys-test-press "x")
      (should (equal (nreverse log) '(app-n app-x pane-n app-x))))))

(ert-deftest etaf-keys-modal-scope-hides-outer-keys-and-both-escape-and-c-g-dismiss ()
  "Open modal confines printing keys; both `Escape' and `C-g' dismiss it, and root `C-g' stays `keyboard-quit'."
  (let ((open (etaf-ref t)) (log nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :keys (list (list "q" (lambda () (push 'quit log))))
             (box :ref 'outside :tab-index 0 "outside")
             (column :if (etaf-value open)
                     :ref 'dialog :focus-scope 'modal
                     :on-dismiss (lambda ()
                                   (push 'dismiss log)
                                   (etaf-set-value open nil))
               (box :ref 'ok :tab-index 0 "ok")))))
      (etaf-focus runtime 'outside)
      (should (eq (key-binding "q" t) #'ignore))
      (should (eq (key-binding "w" t) #'ignore))
      ;; 1. `Escape' pops the modal layer:
      (etaf-keys-test-press "<escape>")
      (should (equal log '(dismiss)))
      ;; At root with no dismissable layer, `C-g' falls through to native `keyboard-quit':
      (should (eq (key-binding (kbd "C-g") t) #'keyboard-quit))
      (etaf-focus runtime 'outside)
      (etaf-keys-test-press "q")
      (should (equal log '(quit dismiss)))
      ;; 2. Re-open modal: `(key-binding "C-g")` stays `keyboard-quit`, while
      ;;    interactive `C-g` (`pre-command-hook`) pops the modal layer cleanly!
      (etaf-set-value open t)
      (etaf-focus runtime 'ok)
      (should (eq (key-binding (kbd "C-g") t) #'keyboard-quit))
      (let ((this-command 'keyboard-quit))
        (run-hooks 'pre-command-hook)
        (should (commandp this-command))
        (should-not (eq this-command 'keyboard-quit))
        (call-interactively this-command))
      (should-not (etaf-value open))
      (should (equal log '(dismiss quit dismiss)))
      ;; At root with no dismissable layer, `pre-command-hook` leaves `keyboard-quit` intact:
      (let ((this-command 'keyboard-quit))
        (run-hooks 'pre-command-hook)
        (should (eq this-command 'keyboard-quit))))))

(ert-deftest etaf-keys-focus-leave-and-enter-lifecycle ()
  "Focus observers leave inner-to-outer, support redirection, and exclude shared ancestors."
  (let (log)
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column
           (box :ref 'outside :tab-index 0
                :on-focus-enter (lambda () (push 'enter-outside log)) "outside")
           (column :ref 'group
                   :on-focus-enter (lambda () (push 'enter-group log))
                   :on-focus-leave (lambda () (push 'leave-group log))
                   (box :ref 'a :tab-index 0
                        :on-focus-leave
                        (lambda ()
                          (push (list 'leave-a (etaf-focused-host-ref)) log)) "a")
                   (box :ref 'b :tab-index 0
                        :on-focus-enter (lambda () (push 'enter-b log))
                        :on-focus-leave (lambda () (push 'leave-b log)) "b")))))
      (etaf-focus runtime 'a)
      (etaf-focus-next runtime)
      (etaf-focus runtime 'b)
      (etaf-focus runtime 'outside)
      (should (equal (nreverse log)
                     '(enter-group (leave-a b) enter-b leave-b leave-group enter-outside))))))

(ert-deftest etaf-keys-behaviors-move-resize-and-separator-step ()
  "Draggable/resizable behaviors and focused separators step from the keyboard."
  (let ((moved nil) (resized nil) (split 20)
        (x (etaf-ref 0)) (y (etaf-ref 0))
        (w (etaf-ref 12)) (h (etaf-ref 6)))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 60) :height '(lh 20)
             (box :ref 'win :tab-index 0
                  :use (list (etaf-draggable
                              :x x :y y
                              :on-end (lambda (p) (setq moved (plist-get p :delta))))
                             (etaf-resizable
                              :width w :height h
                              :edges '(right bottom)
                              :on-end (lambda (p) (setq resized (plist-get p :delta)))))
               "Window")
             (box :ref 'sep :role 'separator :aria-orientation "vertical"
                  :tab-index 0
                  :on-drag (lambda (p)
                             (when (eq (plist-get p :phase) 'end)
                               (setq split (+ split (car (plist-get p :delta))))))
               "│"))))
      (etaf-focus runtime 'win)
      (etaf-keys-test-press "M-<right>")
      (should (consp moved))
      (should (> (car moved) 0))
      (etaf-keys-test-press "M-S-<down>")
      (should (consp resized))
      (should (> (cdr resized) 0))
      (etaf-focus runtime 'sep)
      (etaf-keys-test-press "<right>")
      (should (> split 20)))))

(ert-deftest etaf-keys-mnemonic-action-menu-and-palette ()
  "`etaf-action-menu' executes single-key mnemonic actions; `etaf-palette' runs commands by name."
  (let ((ran nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :ref 'root :keymap 'etaf-keys-test-static-map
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
      (setq etaf-keys-test--events nil)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt coll &rest _)
                   (let ((all (all-completions "" coll)))
                     (should (member "Tag filter" all))
                     "Tag filter"))))
        (etaf-palette runtime))
      (should (equal etaf-keys-test--events '(tag))))))

(ert-deftest etaf-keys-quick-jump-caret-passthrough-and-overrides ()
  "`etaf-quick-jump' (`M-f'), `etaf-caret-toggle' (`C-c v'), passthrough and slot overrides work cleanly."
  (let ((clicked nil)
        (raw-hit 0)
        (etaf-key-app-overrides '((demo-app . ((:refresh . "R"))))))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 48) :height '(lh 8)
                   :pane '(:id main :label "Main")
                   :keys (list (list :refresh (lambda () (push 'refreshed clicked))))
             (flex :ref 'row1 :justify-content 'space-between :width 'stretch
                   :on-press (lambda () (push 'row1 clicked))
               (text "Alpha note")
               (text "12-22"))
             (box :ref 'hidden-stop :tab-index -1
                  :on-press (lambda () (push 'neg clicked))
               (text "Skip me"))))
         '(:viewport-width 400 :viewport-height 16 :meta (:app demo-app)))
      ;; 1. App override remapped `:refresh' from `g' to `R':
      (etaf-keys-test-press "R")
      (should (equal clicked '(refreshed)))
      ;; 2. Quick-jump hints (`M-f') skip `:tab-index -1' and place overlays without error:
      (let ((codes (etaf-quick-jump t runtime)))
        (should (= (length codes) 1))
        (should (eq (cdar codes) 'row1))
        (should (eq (etaf-quick-jump-input (caar codes) runtime) :activated))
        (should (equal clicked '(row1 refreshed))))
      ;; 3. Caret selection mode toggles cleanly and copies line text:
      (etaf-caret-toggle runtime)
      (should (etaf-caret-active-p runtime))
      (etaf-caret-toggle runtime)
      (should-not (etaf-caret-active-p runtime))
      ;; 4. Raw passthrough yields keys to session map:
      (let* ((pmap (let ((m (make-sparse-keymap)))
                     (define-key m (kbd "R") (lambda () (interactive) (cl-incf raw-hit)))
                     m))
             (sess (etaf-passthrough-begin runtime 'row1 :keymap pmap)))
        (etaf-keys-test-press "R")
        (should (= raw-hit 1))
        (etaf-passthrough-end sess)
        (etaf-keys-test-press "R")
        (should (equal clicked '(refreshed row1 refreshed)))))))

(provide 'etaf-keys-tests)
;;; etaf-keys-tests.el ends here
