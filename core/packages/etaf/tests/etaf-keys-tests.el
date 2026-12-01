;;; etaf-keys-tests.el --- Scoped keys, dismissal, keyboard drag and palette -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(defun etaf-keys-test-press (key)
  "Run the command KEY is bound to in the current buffer, or signal."
  (let ((command (key-binding (kbd key) t)))
    (unless (commandp command) (error "Key %s runs %S" key command))
    (call-interactively command)
    command))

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
  (etaf-test-with-mount (runtime (etaf-view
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
        (should (string-match-p "M-g" text))
        (should (equal (plist-get data :controls) '("Save file" "Plain control"))))
      (etaf-help-close runtime)
      (should (eq (etaf-focused-host-ref runtime) 'save))
      (should (equal before (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest etaf-keys-resolve-from-focus-outward-and-nearest-wins ()
  "A Host's :keys work inside it; the nearest Host binding a key wins."
  (let (log)
    (etaf-test-with-mount (runtime (etaf-view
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

(ert-deftest etaf-keys-follow-point-moved-out-of-the-focus ()
  "Point moved into another Host by a command selects that Host's keys."
  (let (log)
    (etaf-test-with-mount (runtime (etaf-view
                                    (row
                                     (column :ref 'list
                                             :keys (list (list "n" (lambda () (push 'list-n log))))
                                             (box :ref 'row :tab-index 0 "row"))
                                     (column :ref 'chat
                                             :keys (list (list "n" (lambda () (push 'chat-n log))))
                                             (box :ref 'message "message")))))
      (etaf-focus runtime 'row)
      (etaf-keys-test-press "n")
      (goto-char (etaf-host-ref-position runtime 'message))
      (etaf-keys-test-press "n")
      (should (equal (nreverse log) '(list-n chat-n))))))

(ert-deftest etaf-keys-sequences-are-scoped-and-share-prefixes ()
  "A prefix sequence works inside its Host and falls back to the buffer's map."
  (let (log)
    (etaf-test-with-mount (runtime (etaf-view
                                    (column (box :ref 'inside :tab-index 0
                                                 :keys (list (list "C-c C-u" (lambda () (push 'host log))))
                                                 "inside")
                                            (box :ref 'outside :tab-index 0 "outside"))))
      (let ((map (make-sparse-keymap)))
        (define-key map (kbd "C-c C-u") (lambda () (interactive) (push 'buffer-u log)))
        (define-key map (kbd "C-c C-k") (lambda () (interactive) (push 'buffer-k log)))
        (use-local-map map))
      (etaf-focus runtime 'inside)
      (etaf-keys-test-press "C-c C-u")
      (etaf-keys-test-press "C-c C-k")
      (etaf-focus runtime 'outside)
      (etaf-keys-test-press "C-c C-u")
      (should (equal (nreverse log) '(host buffer-k buffer-u))))))

(ert-deftest etaf-keys-commands-act-on-hosts-they-reveal ()
  "A key command sees its own writes published, like a keymap command."
  (let ((open (etaf-ref nil)) found)
    (etaf-test-with-mount (runtime (etaf-view
                                    (column :keys (list (list "o" (lambda ()
                                                                    (etaf-set-value open t)
                                                                    (setq found (etaf-host-ref-position
                                                                                 runtime 'field))
                                                                    (etaf-focus runtime 'field))))
                                            (box :ref 'start :tab-index 0 "start")
                                            (box :if (etaf-value open)
                                                 :ref 'field :tab-index 0 "field"))))
      (etaf-focus runtime 'start)
      (etaf-keys-test-press "o")
      (should found)
      (should (eq (etaf-focused-host-ref runtime) 'field)))))

(ert-deftest etaf-keys-focus-leave-precedes-entry-and-excludes-shared-ancestors ()
  "Focus observers leave inner-to-outer, then enter; a shared parent stays put."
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

(ert-deftest etaf-keys-focus-leave-redirection-stops-stale-entry ()
  "A leave handler may redirect focus without entering the superseded target."
  (let (log)
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column
           (box :ref 'a :tab-index 0
                :on-focus-leave (lambda () (etaf-focus nil 'outside)) "a")
           (box :ref 'b :tab-index 0
                :on-focus-enter (lambda () (push 'b log)) "b")
           (box :ref 'outside :tab-index 0
                :on-focus-enter (lambda () (push 'outside log)) "outside"))))
      (etaf-focus runtime 'a)
      (etaf-focus runtime 'b)
      (let ((focus (etaf-focused-host-ref runtime)))
        (should (eq focus 'outside)))
      (should (equal log '(outside))))))

(ert-deftest etaf-keys-focus-enter-runs-when-focus-moves-into-a-host ()
  "`:on-focus-enter' runs on each Host focus enters, not on moves inside it."
  (let (log)
    (etaf-test-with-mount (runtime (etaf-view
                                    (column
                                     (box :ref 'outside :tab-index 0 "outside")
                                     (column :ref 'window
                                             :on-focus-enter (lambda () (push 'window log))
                                             (box :ref 'a :tab-index 0 "a")
                                             (box :ref 'b :tab-index 0
                                                  :on-focus-enter (lambda () (push 'b log))
                                                  "b")))))
      (etaf-focus runtime 'outside)
      (etaf-focus-next runtime)
      (etaf-focus-next runtime)
      (etaf-focus runtime 'outside)
      (etaf-focus runtime 'b)
      (should (equal (nreverse log) '(window b b window))))))

(ert-deftest etaf-keys-modal-scope-hides-outer-keys-and-escape-dismisses ()
  "An open modal Host confines keys, ignores stray letters; Escape dismisses, C-g stays native."
  (let ((open (etaf-ref t)) (log nil))
    (etaf-test-with-mount (runtime (etaf-view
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
      (etaf-keys-test-press "<escape>")
      (should (equal log '(dismiss)))
      (etaf-focus runtime 'outside)
      (etaf-keys-test-press "q")
      (should (equal log '(quit dismiss)))
      (should-not (eq (key-binding "w" t) #'ignore))
      (etaf-set-value open t)
      (etaf-focus runtime 'ok)
      (should (eq (key-binding (kbd "C-g") t) 'keyboard-quit))
      (should (equal log '(quit dismiss)))
      (should (etaf-value open)))))

(ert-deftest etaf-keys-behaviors-move-and-resize-from-the-keyboard ()
  "Draggable and resizable Behaviors accept M-arrows and M-S-arrows."
  (let* ((x (etaf-ref 10)) (y (etaf-ref 5))
         (width (etaf-ref 20)) (height (etaf-ref 4))
         (move (etaf-draggable :x x :y y))
         (resize (etaf-resizable :width width :height height
                                 :min-width 19)))
    (etaf-test-with-mount (runtime (etaf-view
                                    (column
                                     (box :ref 'title :tab-index 0 :use (list move) "title")
                                     (box :ref 'grip :tab-index 0 :use (list resize) "grip"))))
      (etaf-focus runtime 'title)
      (etaf-keys-test-press "M-<right>")
      (etaf-keys-test-press "M-<down>")
      (should (equal (list (etaf-value x) (etaf-value y))
                     (list (+ 10 (frame-char-width)) (+ 5 (frame-char-height)))))
      (should-not (key-binding (kbd "M-S-<right>") t))
      (etaf-focus runtime 'grip)
      (etaf-keys-test-press "M-S-<right>")
      (should (= (etaf-value width) (+ 20 (frame-char-width))))
      (etaf-keys-test-press "M-S-<left>")
      (etaf-keys-test-press "M-S-<left>")
      (should (= (etaf-value width) 19))
      (etaf-keys-test-press "M-S-<up>")
      (should (= (etaf-value height) (- 4 (frame-char-height)))))))

(ert-deftest etaf-keys-drag-step-and-arrows-step-a-focused-separator ()
  "`etaf-drag-step' drives :on-drag; arrows step a focused separator."
  (let (gestures)
    (etaf-test-with-mount (runtime (etaf-view
                                    (column
                                     (box :ref 'above :tab-index 0 "above")
                                     (box :ref 'split :tab-index 0 :role 'separator
                                          :aria-orientation 'vertical
                                          :on-drag (lambda (gesture) (push gesture gestures))
                                          "|"))))
      (should (eq (etaf-drag-step runtime 'split 2 0) 'split))
      (should (equal (mapcar (lambda (g) (plist-get g :phase)) gestures) '(end start)))
      (should (equal (plist-get (car gestures) :delta) (cons (* 2 (frame-char-width)) 0)))
      (should (plist-get (car gestures) :keyboard))
      (setq gestures nil)
      (etaf-focus runtime 'split)
      (etaf-keys-test-press "<left>")
      (should (equal (plist-get (car gestures) :delta) (cons (- (frame-char-width)) 0)))
      (setq gestures nil)
      (etaf-keys-test-press "<up>")
      (should-not gestures)
      (should (equal (etaf-focused-host-ref runtime) 'above)))))

(ert-deftest etaf-keys-palette-lists-labelled-keys-and-controls ()
  "The palette runs labelled keys and presses controls; `?' opens help instead."
  (let (log offered)
    (etaf-test-with-mount (runtime (etaf-view
                                    (column :keys (list (list "r" (lambda () (push 'reload log)) "Reload")
                                                        (list "z" (lambda () (push 'hidden log))))
                                            (box :ref 'save :tab-index 0
                                                 :on-press (lambda () (push 'save log))
                                                 "Save file")
                                            (box :ref 'gear :tab-index 0 :aria-label "Settings"
                                                 :on-press (lambda () (push 'settings log))
                                                 "*"))))
      (etaf-focus runtime 'save)
      (should (eq (key-binding (kbd "?") t) 'etaf-help))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq offered (all-completions "" collection))
                   (car (member "Settings" offered)))))
        (etaf-palette runtime))
      (should (equal offered '("Reload" "Save file" "Settings")))
      (should (equal log '(settings)))
      (should (equal (etaf-focused-host-ref runtime) 'gear))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) "Reload")))
        (etaf-palette runtime))
      (should (equal log '(reload settings)))
      (let ((map (make-sparse-keymap)))
        (define-key map "?" #'describe-mode)
        (use-local-map map))
      ;; `?' is framework-reserved: a buffer keymap cannot shadow the help.
      (should (eq (key-binding (kbd "?") t) 'etaf-help)))))

(ert-deftest etaf-keys-direction-handler-handles-hold-and-release ()
  "`:on-direction' results control whether the key falls through."
  (let (log)
    (etaf-test-with-mount (runtime (etaf-view
                                    (column :ref 'app
                                            :on-direction
                                            (lambda (direction)
                                              (push direction log)
                                              (if (eq direction 'up) 'handled 'release))
                                            (box :ref 'first :tab-index 0 "1")
                                            (box :ref 'second :tab-index 0 "2"))))
      (etaf-focus runtime 'first)
      (etaf-keys-test-press "<up>")
      (should (equal log '(up)))
      (should (eq (etaf-focused-host-ref runtime) 'first))
      ;; C-n/C-p route through `:on-direction' outside modal boundaries too.
      (etaf-keys-test-press "C-p")
      (should (equal log '(up up)))
      (should (eq (etaf-focused-host-ref runtime) 'first))
      (etaf-keys-test-press "C-n")
      (should (equal log '(down up up)))
      (should (eq (etaf-focused-host-ref runtime) 'second)))))

(ert-deftest etaf-keys-drag-step-measures-the-canvas-face ()
  "A keyboard drag step travels canvas cells, not the frame's own face.
A canvas font or a text scale is a different cell from the frame's default,
and a step measured with the frame's one moves the separator the wrong
distance."
  (let (gestures)
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column
           (box :ref 'split :tab-index 0
                :on-drag (lambda (gesture) (push gesture gestures))
                "|"))))
      (cl-letf (((symbol-function 'ebox-display-metrics)
                 (lambda (&optional _buffer)
                   (list :char-width 10 :line-height 18 :ascent 100)))
                ((symbol-function 'frame-char-width) (lambda (&optional _frame) 20))
                ((symbol-function 'frame-char-height) (lambda (&optional _frame) 40)))
        (etaf-drag-step runtime 'split 3 2)
        (should (equal (plist-get (car gestures) :delta) (cons 30 36)))))))

(ert-deftest etaf-keys-arrows-cross-regions-at-their-boundary ()
  "Arrow movement stays inside a region and enters the adjacent one at its edge."
  (etaf-test-with-mount (runtime (etaf-view
                                  (column
                                   (column :region '(:id list :key "l")
                                           (box :ref 'a :tab-index 0 "A")
                                           (box :ref 'b :tab-index 0 "B"))
                                   (column :region '(:id detail :key "d")
                                           (box :ref 'detail :tab-index 0 "D")))))
    (etaf-focus runtime 'a)
    (etaf-keys-test-press "<down>")
    (should (eq (etaf-focused-host-ref runtime) 'b))
    (etaf-keys-test-press "<down>")
    (should (eq (etaf-focused-host-ref runtime) 'detail))
    (etaf-keys-test-press "<up>")
    (should (eq (etaf-focused-host-ref runtime) 'b))))

(ert-deftest etaf-keys-tab-traverses-and-cycles-focus-stops ()
  "Tab and S-Tab walk the modal scope's stops in opposite order and wrap."
  (etaf-test-with-mount (runtime (etaf-view
                                  (column
                                   (box :ref 'one :tab-index 0 "1")
                                   (box :ref 'two :tab-index 0 "2"))))
    (etaf-focus runtime 'one)
    (etaf-keys-test-press "TAB")
    (should (eq (etaf-focused-host-ref runtime) 'two))
    (etaf-keys-test-press "TAB")
    (should (eq (etaf-focused-host-ref runtime) 'one))
    (etaf-keys-test-press "<backtab>")
    (should (eq (etaf-focused-host-ref runtime) 'two))))

(ert-deftest etaf-keys-vim-scheme-dispatches-and-rejects-conflicts ()
  "Vim scheme dispatches HJKL and honors `etaf-key-vim-conflict-policy'."
  (etaf-test-with-mount (runtime (etaf-view
                                  (row (box :ref 'left :tab-index 0 "L")
                                       (box :ref 'right :tab-index 0 "R"))))
    (unwind-protect
        (progn
          (etaf-set-direction-scheme 'vim runtime)
          (etaf-focus runtime 'left)
          (etaf-keys-test-press "l")
          (should (eq (etaf-focused-host-ref runtime) 'right))
          (etaf-keys-test-press "h")
          (should (eq (etaf-focused-host-ref runtime) 'left)))
      (etaf-set-direction-scheme 'arrows runtime)))
  ;; Strict policy still rejects switching when a Runtime conflicts.
  (let ((etaf-key-vim-conflict-policy 'strict))
    (etaf-test-with-mount (runtime (etaf-view
                                    (column :keys (list (list "l" (lambda () (interactive)) "Local"))
                                            (box :ref 'one :tab-index 0 "1"))))
      (setq etaf-direction-scheme 'arrows)
      (should-error (etaf-set-direction-scheme 'vim runtime) :type 'user-error)
      (should (eq etaf-direction-scheme 'arrows)))
    (etaf-test-with-mount (runtime (etaf-view
                                    (column :region '(:id hint :key "j")
                                            (box :ref 'one :tab-index 0 "1"))))
      (should-error (etaf-set-direction-scheme 'vim runtime) :type 'user-error)
      (should (eq etaf-direction-scheme 'arrows)))))

(ert-deftest etaf-keys-vim-scheme-rejects-vim-letter-declarations ()
  "Mounting an app using h/j/k/l under Vim never crashes and applies conflict policy."
  (let ((etaf-direction-scheme 'vim)
        (etaf-key-vim-conflict-policy 'app-wins)
        (hits 0))
    ;; Default `app-wins': conflicting `l' stays with app while `j' moves down.
    (etaf-test-with-mount
        (runtime (etaf-view
                  (column :keys (list (list "l" (lambda () (cl-incf hits)) "Link"))
                    (box :ref 'top :tab-index 0 "Top")
                    (box :ref 'bottom :tab-index 0 "Bottom"))))
      (etaf-focus runtime 'top)
      (etaf-keys-test-press "l")
      (should (= hits 1))
      (etaf-keys-test-press "j")
      (should (eq (etaf-focused-host-ref runtime) 'bottom))
      (let* ((bindings (etaf-keys-effective-bindings runtime))
             (l-entry (cl-find "l" bindings :key (lambda (b) (plist-get b :key)) :test #'equal)))
        (should (plist-get l-entry :conflict-note))))
    ;; `fallback-arrows': conflicting app degrades cleanly to arrows.
    (let ((etaf-key-vim-conflict-policy 'fallback-arrows))
      (etaf-test-with-mount
          (runtime (etaf-view
                    (column :region '(:id r :key "j")
                      (box :ref 'top :tab-index 0 "Top")
                      (box :ref 'bottom :tab-index 0 "Bottom"))))
        (etaf-focus runtime 'top)
        (should (eq (key-binding (kbd "j") t) #'undefined))
        (etaf-keys-test-press "<down>")
        (should (eq (etaf-focused-host-ref runtime) 'bottom))))
    ;; `vim-wins': Vim direction wins over app `l'.
    (let ((etaf-key-vim-conflict-policy 'vim-wins)
          (l-hits 0))
      (etaf-test-with-mount
          (runtime (etaf-view
                    (row :keys (list (list "l" (lambda () (cl-incf l-hits)) "Link"))
                      (box :ref 'left :tab-index 0 "L")
                      (box :ref 'right :tab-index 0 "R"))))
        (etaf-focus runtime 'left)
        (etaf-keys-test-press "l")
        (should (= l-hits 0))
        (should (eq (etaf-focused-host-ref runtime) 'right))))))

(ert-deftest etaf-keys-reject-invalid-bindings ()
  "Malformed :keys, duplicate keys, reserved keys and invalid scopes signal errors."
  (dolist (props (list (list :keys '(("n")))
                       (list :keys (list (list "M-g" #'ignore)))
                       (list :keys (list (list "?" #'ignore)))
                       (list :keys (list (list "TAB" #'ignore)))
                       (list :keys (list (list "<left>" #'ignore)))
                       (list :keys (list (list "C-c" #'ignore) (list "C-c n" #'ignore)))
                       (list :keys (list (list "g" #'ignore) (list "g g" #'ignore)))
                       (list :keys (list (list "x" #'ignore) (list "x" #'ignore)))
                       (list :keys (list (list "n" #'ignore 'label)))
                       (list :focus-group 'diagonal)
                       (list :focus-scope 'global)))
    (should-error (etaf-test-with-mount (runtime (etaf-node 'box props (list "x")))
                    runtime)
                  :type 'etaf-renderer-error)))

(ert-deftest etaf-keys-keymap-reserved-events-scan ()
  "The public scanner reports reserved events and accepts clean keymaps."
  (let ((clean (let ((map (make-sparse-keymap)))
                 (define-key map (kbd "C-c C-j") #'ignore)
                 (define-key map (kbd "RET") #'ignore)
                 (define-key map (kbd "M-p") #'ignore)
                 map))
        (dirty (let ((map (make-sparse-keymap)))
                 (define-key map (kbd "TAB") #'ignore)
                 (define-key map (kbd "<left>") #'ignore)
                 (define-key map (kbd "C-g") #'ignore)
                 map)))
    (should-not (etaf-keymap-reserved-events nil))
    (should-not (etaf-keymap-reserved-events clean))
    (let ((found (etaf-keymap-reserved-events dirty)))
      (should (= (length found) 3))
      (should (member (vconcat (kbd "TAB")) found))
      (should (member (vconcat (kbd "<left>")) found))
      (should (member (vconcat (kbd "C-g")) found)))))


(ert-deftest etaf-keys-return-keeps-a-focused-control-before-an-enclosing-binding ()
  "RET activates the focused control rather than an enclosing Host's RET key."
  (let ((pressed 0) (opened 0))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column
            (box :ref 'outside "Outside")
            (column :focus-scope 'local
                    :keys (list (list "RET" (lambda () (cl-incf opened)) "Open"))
              (box :ref 'button :tab-index 0 :on-press (lambda () (cl-incf pressed))
                   "Button")
              (box :ref 'plain :tab-index 0 "Plain")))))
      ;; Focus answers inside a local scope even when point is elsewhere,
      ;; so the control's own keymap is not the one under point.
      (dolist (ref '(button plain))
        (etaf-focus runtime ref)
        (goto-char (etaf-host-ref-position runtime 'outside))
        (etaf-keys-test-press "RET"))
      (should (equal (list pressed opened) '(1 1))))))

(ert-deftest etaf-keys-pointer-events-resolve-from-the-host-under-the-pointer ()
  "A wheel event runs the binding of the Host under the pointer."
  (let (log)
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column :keys (list (list "<wheel-up>" (lambda () (push 'root log))))
            (box :ref 'pane
                 :keys (list (list "<wheel-up>" (lambda () (push 'pane log))))
                 "Pane")
            (box :ref 'other :tab-index 0 "Other"))))
      (set-window-buffer (selected-window) (current-buffer))
      (etaf-focus runtime 'other)
      (dolist (ref '(pane other))
        (let* ((position (etaf-host-ref-position runtime ref))
               (last-input-event
                (list 'wheel-up (list (selected-window) position '(0 . 0) 0))))
          (call-interactively (key-binding [wheel-up] t))))
      (should (equal (nreverse log) '(pane root))))))

(ert-deftest etaf-keys-resolve-to-named-symbols-and-leave-this-command-a-symbol ()
  "Key commands are named symbols, so printing one never prints a Runtime."
  (etaf-test-with-mount
      (runtime
       (etaf-view
        (column :ref 'root
                :keys (list (list "x" (lambda () (interactive)) "Run"))
                :on-dismiss (lambda () nil)
                (box :ref 'first :tab-index 0 "First")
                (box :ref 'second :tab-index 0 "Second"))))
    (etaf-focus runtime 'first)
    (dolist (key '("x" "TAB" "<down>" "<escape>"))
      (let ((command (key-binding (kbd key) t)))
        (should (symbolp command))
        (should (commandp command))
        (should (string-prefix-p "etaf-key-" (symbol-name command)))
        (should (< (length (format "%s" command)) 64))))
    (set-window-buffer (selected-window) (current-buffer))
    (let (seen)
      (let ((hook (lambda () (push this-command seen))))
        (add-hook 'post-command-hook hook nil t)
        (unwind-protect
            (execute-kbd-macro (kbd "TAB"))
          (remove-hook 'post-command-hook hook t)))
      (should (equal (and (car seen) (symbolp (car seen))
                          (symbol-name (car seen)))
                     "etaf-key-tab")))))

(ert-deftest etaf-keys-host-keys-shadow-own-activation-key ()
  "Parent/own `:keys' for SPC outrank child buttons; only toggle roles activate on unbound SPC."
  (let ((pressed 0) (toggled 0) (checked 0) (parent-spc 0))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column
            (box :ref 'card :tab-index 0
                 :on-press (lambda () (cl-incf pressed))
                 :keys (list (list "SPC" (lambda () (cl-incf toggled)) "Toggle"))
                 "Card")
            (column :ref 'player
                    :keys (list (list "SPC" (lambda () (cl-incf parent-spc)) "Play/Pause"))
              (box :ref 'btn :tab-index 0 :role 'button
                   :on-press (lambda () (cl-incf pressed))
                   "Button"))
            (box :ref 'plain-btn :tab-index 0 :role 'button
                 :on-press (lambda () (cl-incf pressed))
                 "Plain")
            (box :ref 'chk :tab-index 0 :role 'checkbox
                 :on-press (lambda () (cl-incf checked))
                 "Check"))))
      (goto-char (etaf-host-ref-position runtime 'card))
      (etaf-focus runtime 'card)
      (etaf-keys-test-press "SPC")
      (should (= toggled 1))
      (should (= pressed 0))
      (etaf-keys-test-press "RET")
      (should (= pressed 1))
      ;; Focusing a button inside a container binding SPC routes SPC to the parent.
      (goto-char (etaf-host-ref-position runtime 'btn))
      (etaf-focus runtime 'btn)
      (etaf-keys-test-press "SPC")
      (should (= parent-spc 1))
      (should (= pressed 1))
      (etaf-keys-test-press "RET")
      (should (= pressed 2))
      ;; An ordinary button without SPC in `:keys' does not hijack SPC (RET activates).
      (goto-char (etaf-host-ref-position runtime 'plain-btn))
      (etaf-focus runtime 'plain-btn)
      (should (eq (key-binding (kbd "SPC") t) #'ebox-scroll-page-down))
      (etaf-keys-test-press "RET")
      (should (= pressed 3))
      ;; Toggle roles (checkbox/switch/radio) still toggle on unbound SPC.
      (goto-char (etaf-host-ref-position runtime 'chk))
      (etaf-focus runtime 'chk)
      (etaf-keys-test-press "SPC")
      (should (= checked 1)))))

(ert-deftest etaf-keys-host-on-hover-updates-reactive-state ()
  "Host `:on-hover' relays pointer entry and leave into reactive ETAF state."
  (let ((hovered (etaf-ref nil)))
    (etaf-test-with-mount
        (runtime
         (lambda ()
           (etaf-view
            (box :ref 'card
                 :on-hover (lambda (h) (etaf-set-value hovered (and h t)))
              (text (expr (if (etaf-value hovered) "CONTROLS" "REST")))))))
      (save-window-excursion
        (switch-to-buffer (etaf-runtime-buffer runtime))
        (should (string-match-p "REST" (buffer-substring-no-properties (point-min) (point-max))))
        (let* ((pos (etaf-host-ref-position runtime 'card))
               (help (get-text-property pos 'help-echo)))
          (should (functionp help))
          (funcall help (selected-window) (current-buffer) pos)
          (should (etaf-value hovered))
          (should (string-match-p "CONTROLS" (buffer-substring-no-properties (point-min) (point-max))))
          (funcall (key-binding [mouse-movement])
                   (list 'mouse-movement
                         (list (selected-window) (point-max) '(0 . 0) 0)))
          (should-not (etaf-value hovered))
          (should (string-match-p "REST" (buffer-substring-no-properties (point-min) (point-max)))))))))

(ert-deftest etaf-passthrough-yields-reserved-and-scoped-keys ()
  "ETAF passthrough yields reserved and Host `:keys' bindings, preserves unbound extension layers, and restores on end."
  (let ((host-hits 0)
        (layer-hits 0)
        (raw-hits nil)
        (raw-map (make-sparse-keymap)))
    (define-key raw-map [escape] (lambda () (interactive) (push 'escape raw-hits)))
    (define-key raw-map [left] (lambda () (interactive) (push 'left raw-hits)))
    (define-key raw-map [??] (lambda () (interactive) (push 'help raw-hits)))
    (define-key raw-map "g" (lambda () (interactive) (push 'g raw-hits)))
    (etaf-test-with-mount
        (runtime
         (lambda ()
           (etaf-view
            (box :ref 'root
                 :keys (list (list "g" (lambda () (cl-incf host-hits)) "Refresh"))
              (box :ref 'surface (text "Terminal Surface"))))))
      (etaf-runtime-set-key-layer
       runtime 'test-ext
       (list (list "C-c C-e" (lambda () (interactive) (cl-incf layer-hits)) "Ext Dispatch"))
       "Ext" 5)
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-keys-test-press "g")
        (should (= host-hits 1))
        (let ((session (etaf-passthrough-begin runtime 'surface :keymap raw-map)))
          (should (eq (etaf-passthrough-active-p runtime) session))
          (etaf-keys-test-press "<escape>")
          (etaf-keys-test-press "<left>")
          (etaf-keys-test-press "?")
          (etaf-keys-test-press "g")
          (etaf-keys-test-press "C-c C-e")
          (should (= host-hits 1))
          (should (= layer-hits 1))
          (should (equal raw-hits '(g help left escape)))
          (should (eq (etaf-passthrough-end session) t))
          (should-not (etaf-passthrough-active-p runtime))
          (etaf-keys-test-press "g")
          (should (= host-hits 2)))))))

(ert-deftest etaf-keys-multi-key-printing-sequences-and-modal-isolation ()
  "Printing-key multi-key sequences (`g g') work and never leak into modals."
  (let ((open (etaf-ref nil)) (log nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (column :keys (list (list "g g" (lambda () (push 'top log)) "Top"))
            (box :ref 'main :tab-index 0 "Main")
            (column :if (etaf-value open)
                    :ref 'dlg :focus-scope 'modal
                    :keys (list (list "g" (lambda () (push 'modal-g log)) "Modal G"))
                    :on-dismiss (lambda () (etaf-set-value open nil))
              (box :ref 'ok :tab-index 0 "OK")))))
      (etaf-focus runtime 'main)
      (should (keymapp (key-binding (kbd "g") t)))
      (etaf-keys-test-press "g g")
      (should (equal log '(top)))
      ;; Open modal binding single `g': zero prefix collision with background `g g'.
      (etaf-set-value open t)
      (etaf-focus runtime 'ok)
      (should-not (keymapp (key-binding (kbd "g") t)))
      (etaf-keys-test-press "g")
      (should (equal log '(modal-g top)))
      (should (eq (key-binding (kbd "z") t) #'ignore))
      ;; Close modal: background `g g' is immediately restored.
      (etaf-keys-test-press "<escape>")
      (etaf-focus runtime 'main)
      (should (keymapp (key-binding (kbd "g") t)))
      (etaf-keys-test-press "g g")
      (should (equal log '(top modal-g top))))))

(ert-deftest etaf-keys-custom-entries-boundary-policy-and-transient-invariants ()
  "Custom framework entries, `hold' boundary policy and `etaf-transient-begin' work cleanly."
  ;; 1. Custom framework entries update live map and help snapshot together.
  (let ((etaf-key-region-select "M-r")
        (etaf-key-help-open "H"))
    (etaf-test-with-mount
        (runtime (etaf-view
                  (column :region '(:id main :label "Main" :key "m")
                    (box :ref 'a :tab-index 0 "A"))))
      (etaf-focus runtime 'a)
      (should (eq (key-binding (kbd "M-r") t) #'etaf-region-select))
      (should (eq (key-binding (kbd "H") t) #'etaf-help))
      (should-not (eq (key-binding (kbd "?") t) #'etaf-help))
      (let* ((data (etaf-help-data runtime))
             (txt (prin1-to-string data)))
        (should (string-match-p "M-r" txt))
        (should (string-match-p "\"H\"" txt)))))
  ;; 2. `etaf-key-boundary-policy' = `hold' stops auto-crossing at region edge.
  (etaf-test-with-mount
      (runtime (etaf-view
                (column
                  (column :region '(:id top :key "t")
                    (box :ref 'a :tab-index 0 "A"))
                  (column :region '(:id bot :key "b")
                    (box :ref 'b :tab-index 0 "B")))))
    (etaf-focus runtime 'a)
    (let ((etaf-key-boundary-policy 'hold))
      (etaf-keys-test-press "<down>")
      (should (eq (etaf-focused-host-ref runtime) 'a)))
    (let ((etaf-key-boundary-policy 'release))
      (etaf-keys-test-press "<down>")
      (should (eq (etaf-focused-host-ref runtime) 'b))))
  ;; 3. `etaf-transient-begin' rejects `C-g' and cleans up cleanly on Escape.
  (should-error
   (etaf-transient-begin (list (list "C-g" #'ignore)))
   :type 'etaf-runtime-error)
  (let ((cancelled nil) (exited 0))
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (etaf-transient-begin
       (list (list "a" (lambda () (interactive))))
       :on-cancel (lambda () (setq cancelled t))
       :on-exit (lambda () (cl-incf exited)))
      (execute-kbd-macro (kbd "<escape>"))
      (should cancelled)
      (should (= exited 1)))))

;;; etaf-keys-tests.el ends here
