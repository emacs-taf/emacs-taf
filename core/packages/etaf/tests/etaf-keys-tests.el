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
        ;; Native Emacs `keymap-set' works immediately:
        (keymap-set etaf-keys-test-static-map "x" #'etaf-keys-test-cmd-user-extra)
        (should (eq (key-binding (kbd "x") t) #'etaf-keys-test-cmd-user-extra))
        (etaf-keys-test-press "x")
        (should (eq (car etaf-keys-test--events) 'user-extra)))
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

(ert-deftest etaf-keys-passthrough-and-overrides ()
  "Passthrough sessions and per-app slot overrides work cleanly."
  (let ((clicked nil)
        (raw-hit 0)
        (etaf-key-app-overrides '((demo-app . ((:refresh . "R"))))))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 48) :height '(lh 8)
                   :keys (list (list :refresh (lambda () (push 'refreshed clicked))))
             (flex :ref 'row1 :justify-content 'space-between :width 'stretch
                   :on-press (lambda () (push 'row1 clicked))
               (text "Alpha note")
               (text "12-22"))))
         '(:viewport-width 400 :viewport-height 16 :meta (:app demo-app)))
      ;; 1. App override remapped `:refresh' from `g' to `R':
      (etaf-keys-test-press "R")
      (should (equal clicked '(refreshed)))
      ;; 2. Raw passthrough yields keys to session map:
      (let* ((pmap (let ((m (make-sparse-keymap)))
                     (define-key m (kbd "R") (lambda () (interactive) (cl-incf raw-hit)))
                     m))
             (sess (etaf-passthrough-begin runtime 'row1 :keymap pmap)))
        (etaf-keys-test-press "R")
        (should (= raw-hit 1))
        (etaf-passthrough-end sess)
        (etaf-keys-test-press "R")
        (should (equal clicked '(refreshed refreshed)))))))

(defvar etaf-keys-test--lower-emulation-alist nil
  "Simulated lower emulation alist (such as `evil-mode-map-alist').")

(defun etaf-keys-test-cmd-app-play ()
  "Toggle app playback."
  (interactive)
  (push 'app-play etaf-keys-test--events))

(defun etaf-keys-test-cmd-evil-leader-file ()
  "Simulated Evil leader `SPC f' command."
  (interactive)
  (push 'evil-leader-file etaf-keys-test--events))

(etaf-define-keymap etaf-keys-test-player-map
  "Static test keymap binding `SPC' and `k' for Evil fallthrough checks."
  :group "Player"
  ("SPC" #'etaf-keys-test-cmd-app-play "Play or pause")
  ("k" #'etaf-keys-test-cmd-app-play "Play or pause"))

(ert-deftest etaf-keys-static-keymap-unset-and-override-fall-through-to-lower-emulation-map ()
  "Unsetting or overriding `SPC' on a static keymap falls through to lower leader maps."
  (setq etaf-keys-test--events nil)
  (let* ((leader-map (let ((m (make-sparse-keymap)))
                       (define-key m (kbd "f") #'etaf-keys-test-cmd-evil-leader-file)
                       m))
         (evil-map (let ((m (make-sparse-keymap)))
                     (define-key m (kbd "SPC") leader-map)
                     m))
         (etaf-keys-test--lower-emulation-alist (list (cons t evil-map)))
         (emulation-mode-map-alists
          (append (remq 'etaf-keys-test--lower-emulation-alist
                        emulation-mode-map-alists)
                  (list 'etaf-keys-test--lower-emulation-alist))))
    ;; 1. Default static map claims `SPC'; remapping via `etaf-key-app-overrides'
    ;;    to `"b"' or `nil' exposes the lower prefix leader map on `SPC'.
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :ref 'root :keymap 'etaf-keys-test-player-map
             (box :ref 'stage :tab-index 0 "Stage")))
         '(:viewport-width 400 :viewport-height 12 :meta (:app demo-player)))
      (etaf-focus runtime 'stage)
      (should (eq (key-binding (kbd "SPC") t) #'etaf-keys-test-cmd-app-play))
      (should (eq (key-binding (kbd "k") t) #'etaf-keys-test-cmd-app-play))
      (let ((etaf-key-app-overrides '((demo-player . (("SPC" . "b"))))))
        (run-hooks 'post-command-hook)
        (should (eq (key-binding (kbd "b") t) #'etaf-keys-test-cmd-app-play))
        (should (keymapp (key-binding (kbd "SPC") t)))
        (should (eq (key-binding (kbd "SPC f") t)
                    #'etaf-keys-test-cmd-evil-leader-file))
        (etaf-keys-test-press "b")
        (etaf-keys-test-press "SPC f")
        (should (equal (nreverse etaf-keys-test--events)
                       '(app-play evil-leader-file))))
      (setq etaf-keys-test--events nil)
      (let ((etaf-key-app-overrides '((demo-player . (("SPC" . nil))))))
        (run-hooks 'post-command-hook)
        (should (keymapp (key-binding (kbd "SPC") t)))
        (should (eq (key-binding (kbd "SPC f") t)
                    #'etaf-keys-test-cmd-evil-leader-file))))
    ;; 2. Direct `keymap-unset' on the static keymap also falls through cleanly.
    (unwind-protect
        (progn
          (keymap-unset etaf-keys-test-player-map "SPC" t)
          (etaf-test-with-mount
              (runtime
               (etaf-view
                 (column :ref 'root :keymap 'etaf-keys-test-player-map
                   (box :ref 'stage :tab-index 0 "Stage"))))
            (etaf-focus runtime 'stage)
            (should (keymapp (key-binding (kbd "SPC") t)))
            (should (eq (key-binding (kbd "SPC f") t)
                        #'etaf-keys-test-cmd-evil-leader-file))
            (should (eq (key-binding (kbd "k") t)
                        #'etaf-keys-test-cmd-app-play))))
      (keymap-set etaf-keys-test-player-map "SPC" #'etaf-keys-test-cmd-app-play))))

(provide 'etaf-keys-tests)
;;; etaf-keys-tests.el ends here
