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
      (should (member "Reload" offered))
      (should (member "按键 z" offered))
      (should (member "快捷跳转标签" offered))
      (should (member "选字复制模式" offered))
      (should (member "Save file" offered))
      (should (member "Settings" offered))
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

(ert-deftest etaf-keys-progressive-direct-regions-and-number-reuse ()
  "Direct region keys, viewport-relative 1-9 reuse and validation work end to end."
  ;; Direct region rejects digit keys (reserved for 1-9 reuse).
  (should-error
   (etaf-test-with-mount (_rt (etaf-node 'box '(:region (:id bad :key "1" :direct t)) (list "x")))
     nil)
   :type 'etaf-renderer-error)
  (let ((hits nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (row
             (column :region '(:id nav :label "导航" :key "g" :direct t :number-mode activate)
               (box :ref 'n1 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'n1 hits)) "推荐")
               (box :ref 'n2 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'n2 hits)) "喜欢"))
             (column :region '(:id list :label "列表" :key "t" :direct t :number-mode activate)
                     :height '(lh 3) :overflow 'scroll :ref 'scroll-box
               (box :ref 'r1 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'r1 hits)) "曲目1")
               (box :ref 'r2 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'r2 hits)) "曲目2")
               (box :ref 'r3 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'r3 hits)) "曲目3")
               (box :ref 'r4 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'r4 hits)) "曲目4")
               (box :ref 'r5 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'r5 hits)) "曲目5")))))
      (etaf-focus runtime 'n1)
      ;; 1 key inside active region: `2' activates n2.
      (etaf-keys-test-press "2")
      (should (eq (car hits) 'n2))
      ;; 2 keys across regions: `t' jumps to list, `1' activates first visible row r1.
      (etaf-keys-test-press "t")
      (should (eq (etaf-focused-host-ref runtime) 'r1))
      (let ((snap (etaf-key-cues-snapshot runtime)))
        (should (eq (plist-get snap :active-region) 'list))
        (should (plist-get snap :flashing-p))
        (should (equal (mapcar (lambda (it) (plist-get it :ref))
                               (plist-get snap :numbers))
                       '(r1 r2 r3))))
      ;; Scroll list down by 2 lines -> viewport-relative 1-9 shifts to r3, r4, r5!
      (etaf-scroll-to runtime 'scroll-box 2)
      (etaf-keys-test-press "1")
      (should (eq (car hits) 'r3))
      (let ((snap2 (etaf-key-cues-snapshot runtime)))
        (should (equal (mapcar (lambda (it) (plist-get it :ref))
                               (plist-get snap2 :numbers))
                       '(r3 r4 r5))))
      ;; Disabling `etaf-key-region-direct' keeps M-g working while unbinding bare `g'.
      (let ((etaf-key-region-direct nil))
        (etaf-key-cues-snapshot runtime)
        (should (eq (key-binding (kbd "g") t) #'undefined))
        (should (eq (key-binding (kbd "M-g") t) #'etaf-region-select))))))

(ert-deftest etaf-keys-progressive-layer3-actions-and-dynamic-cues ()
  "Layer 3 item-actions strip, Escape precedence, cue modes and help stay single-source."
  (let ((events nil)
        (outer-dismissed nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :on-dismiss (lambda () (setq outer-dismissed t))
                   :region '(:id tracks :label "曲目" :key "t" :direct t :number-mode select-actions)
             (box :ref 'song1 :tab-index 0 :number-item t
                  :item-actions (list
                                 (list "播放" (lambda () (push 'play-1 events)))
                                 (list "收藏" (lambda () (push 'fav-1 events))))
                  "夜曲")
             (box :ref 'song2 :tab-index 0 :number-item t
                  :item-actions (list
                                 (list "播放" (lambda () (push 'play-2 events)))
                                 (list "收藏" (lambda () (push 'fav-2 events)) :key "f"))
                  "稻香"))))
      (etaf-focus runtime 'song1)
      ;; Single-source help includes direct region & 1-9 entries.
      (let ((help-txt (prin1-to-string (etaf-help-data runtime))))
        (should (string-match-p "t / M-g t" help-txt))
        (should (string-match-p "当前区 1~9 直达" help-txt)))
      ;; Pressing `2' in `select-actions' mode opens Layer 3 on song2.
      (etaf-keys-test-press "2")
      (should (eq (etaf-item-actions-active-target runtime) 'song2))
      (let ((snap (etaf-key-cues-snapshot runtime)))
        (should (eq (plist-get snap :layer3-target) 'song2))
        (should (null (plist-get snap :numbers)))
        (should (= (length (plist-get snap :layer3-actions)) 2)))
      ;; Escape closes Layer 3 FIRST without triggering outer `:on-dismiss'.
      (etaf-keys-test-press "<escape>")
      (should (null (etaf-item-actions-active-target runtime)))
      (should (null outer-dismissed))
      (should (= (length (plist-get (etaf-key-cues-snapshot runtime) :numbers)) 2))
      ;; Re-open Layer 3 on song2 and press `2' -> runs 2nd action and closes Layer 3.
      (etaf-keys-test-press "2")
      (etaf-keys-test-press "2")
      (should (eq (car events) 'fav-2))
      (should (null (etaf-item-actions-active-target runtime)))
      ;; Cue modes: `off' hides cues, `flash' reveals on `etaf-key-cues-flash'.
      (let ((etaf-key-cue-mode 'off))
        (should-not (plist-get (etaf-key-cues-snapshot runtime) :visible-p)))
      (let ((etaf-key-cue-mode 'flash))
        (etaf-key-cues-flash runtime)
        (let ((snap-f (etaf-key-cues-snapshot runtime)))
          (should (plist-get snap-f :visible-p))
          (should (plist-get snap-f :flashing-p))))
      ;; Reactive `etaf-key-cues-ref' reflects live cue state.
      (should (listp (etaf-value (etaf-key-cues-ref runtime)))))))

(ert-deftest etaf-keys-progressive-polish-shadowing-point-fallback-and-select-flash ()
  "Shadowed direct keys report notes, unfocused point activates region, M-g flashes."
  (let ((refreshed nil)
        (picked nil)
        (seen-select-snap nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (row :width '(ch 40) :height '(lh 6)
             (column :ref 'side-box
                     :region '(:id side :label "侧栏" :key "g" :direct t :number-mode activate)
               (box :ref 's1 :tab-index 0 :number-item t
                    :on-press (lambda () (push 's1 picked)) "导航1")
               (box :ref 's2 :tab-index 0 :number-item t
                    :on-press (lambda () (push 's2 picked)) "导航2"))
             (column :ref 'main-box
                     :region '(:id main :label "正文" :key "m" :direct t :number-mode activate)
                     :keys (list (list "g" (lambda () (setq refreshed t)) "刷新"))
               (box :ref 'm1 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'm1 picked)) "条目1")))))
      ;; Point fallback without explicit focus: placing point inside `side' activates it.
      (goto-char (car (etaf-host-ref-bounds runtime 's1)))
      (let ((snap0 (etaf-key-cues-snapshot runtime)))
        (should (eq (plist-get snap0 :active-region) 'side))
        (should (equal (mapcar (lambda (it) (plist-get it :ref))
                               (plist-get snap0 :numbers))
                       '(s1 s2))))
      (etaf-keys-test-press "2")
      (should (eq (car picked) 's2))
      ;; Jump to `main': local `g' shadows direct region key `g'.
      (etaf-keys-test-press "m")
      (etaf-keys-test-press "g")
      (should refreshed)
      (let* ((bindings (etaf-keys-effective-bindings runtime))
             (shadow (cl-find-if (lambda (b)
                                   (and (eq (plist-get b :kind) 'region-direct)
                                        (eq (plist-get b :id) 'side)))
                                 bindings))
             (help-txt (prin1-to-string (etaf-help-data runtime))))
        (should shadow)
        (should (equal (plist-get shadow :shadowed-by) "刷新"))
        (should (string-match-p "被「刷新」遮蔽" (plist-get shadow :conflict-note)))
        (should (string-match-p "被「刷新」遮蔽" help-txt)))
      ;; M-g (`etaf-region-select') lights up `:selecting-region-p' during selection
      ;; and clears it cleanly upon Escape.
      (etaf-key-cues-ref runtime)
      (cl-letf (((symbol-function 'read-key-sequence)
                 (lambda (&rest _)
                   (setq seen-select-snap (etaf-key-cues-snapshot runtime))
                   [escape])))
        (etaf-region-select runtime))
      (should (plist-get seen-select-snap :selecting-region-p))
      (should (plist-get seen-select-snap :flashing-p))
      (should-not (plist-get (etaf-key-cues-snapshot runtime) :selecting-region-p)))))

(ert-deftest etaf-keys-quick-jump-scoped-hints-and-region-filter ()
  "Built-in `etaf-quick-jump' labels visible targets in scope, supports region filtering, activates and cleans up."
  (let ((open (etaf-ref nil))
        (hits nil))
    (etaf-test-with-mount
        (runtime
         (lambda ()
           (etaf-view
             (column :width '(ch 40) :height '(lh 8)
               (column :region '(:id nav :label "导航" :key "w" :direct t)
                 (box :ref 'a1 :tab-index 0 :on-press (lambda () (push 'a1 hits)) "入口A")
                 (box :ref 'a2 :tab-index 0 :on-press (lambda () (push 'a2 hits)) "入口B"))
               (column :region '(:id main :label "主区" :key "t" :direct t)
                 (box :ref 'b1 :tab-index 0 :on-press (lambda () (push 'b1 hits)) "正文链接")
                 ;; Generated-ref control (no explicit :ref) must also label cleanly!
                 (box :tab-index 0 :on-press (lambda () (push 'anon hits)) "匿名链接"))
               (column :if (etaf-value open) :focus-scope 'modal
                       :on-dismiss (lambda () (etaf-set-value open nil))
                 (box :ref 'm1 :tab-index 0 :on-press (lambda () (push 'm1 hits)) "弹窗确认"))))))
      (etaf-focus runtime 'a1)
      ;; Full scope labels all 4 visible controls (including generated-ref control).
      (let ((badges (etaf-quick-jump nil runtime)))
        (should (= (length badges) 4))
        (let ((code-b1 (car (rassq 'b1 badges))))
          (should (stringp code-b1))
          (should (eq (etaf-quick-jump-input code-b1 runtime) :activated))
          (should (eq (car hits) 'b1))
          (should (eq (etaf-focused-host-ref runtime) 'b1))))
      ;; Prefix arg restricts hints to the active region (`main' -> `b1' + generated-ref).
      (let ((reg-badges (etaf-quick-jump t runtime)))
        (should (= (length reg-badges) 2))
        (should (eq (etaf-quick-jump-cancel runtime) t)))
      ;; Modal scope hides background controls and labels only modal controls.
      (etaf-set-value open t)
      (etaf-focus runtime 'm1)
      (let ((modal-badges (etaf-quick-jump nil runtime)))
        (should (= (length modal-badges) 1))
        (should (eq (cdar modal-badges) 'm1))
        (should (eq (etaf-quick-jump-input (caar modal-badges) runtime) :activated))
        (should (eq (car hits) 'm1))))))

(ert-deftest etaf-keys-caret-mode-selects-copies-and-restores ()
  "Built-in `etaf-caret-toggle' exposes visible cursor and text selection and restores on exit."
  (etaf-test-with-mount
      (runtime
       (etaf-view
         (column :width '(ch 36) :height '(lh 4)
           (box :ref 'btn :tab-index 0 "可选文本行")
           (text "第二行段落内容"))))
    (with-current-buffer (etaf-runtime-buffer runtime)
      (etaf-focus runtime 'btn)
      (let ((orig-cursor cursor-type)
            (orig-sel ebox-allow-text-selection))
        (should-not (etaf-caret-active-p runtime))
        (should (eq (etaf-caret-toggle runtime) t))
        (should (etaf-caret-active-p runtime))
        (should (eq cursor-type 'box))
        (should (eq ebox-allow-text-selection t))
        ;; Toggle off restores original cursor-type, selection flag and focus.
        (should-not (etaf-caret-toggle runtime))
        (should-not (etaf-caret-active-p runtime))
        (should (eq cursor-type orig-cursor))
        (should (eq ebox-allow-text-selection orig-sel))
        (should (eq (etaf-focused-host-ref runtime) 'btn))))))

(ert-deftest etaf-keys-navigation-enter-hook-and-page-fallback ()
  "`etaf-key-navigation-enter-hook' runs on leaving editing and `M-n'/`M-p' yield to Host `:keys'."
  (let ((nav-enters 0)
        (custom-mn 0))
    (let ((etaf-key-navigation-enter-hook
           (list (lambda (_rt) (cl-incf nav-enters))))
          (etaf-key-auto-ascii-on-navigation nil))
      (etaf-test-with-mount
          (runtime
           (etaf-view
             (column :width '(ch 36) :height '(lh 5)
               (box :ref 'plain :tab-index 0 "普通区")
               (box :ref 'custom :tab-index 0
                    :keys (list (list "M-n" (lambda () (cl-incf custom-mn)) "自定义下翻"))
                    "自定义区")
               (text :ref 'inp :tab-index 0 "输入框"))))
        (with-current-buffer (etaf-runtime-buffer runtime)
          (etaf-focus runtime 'plain)
          ;; Default fallback binds M-n / M-p to container page scrolling.
          (should (eq (key-binding (kbd "M-n") t) #'ebox-scroll-page-down))
          (should (eq (key-binding (kbd "M-p") t) #'ebox-scroll-page-up))
          ;; Host `:keys' cleanly overrides M-n without conflict.
          (etaf-focus runtime 'custom)
          (etaf-keys-test-press "M-n")
          (should (= custom-mn 1))
          ;; Entering and leaving text editing triggers `etaf-key-navigation-enter-hook'.
          (let ((before nav-enters)
                (session (etaf-input-begin runtime 'inp)))
            (etaf-input-end session)
            (should (> nav-enters before))))))))

(defun etaf-keys-test--sample-doc-fn ()
  "重新同步当前列表数据."
  nil)

(ert-deftest etaf-keys-standard-action-slots-and-app-overrides ()
  "Standard semantic slots and `etaf-key-app-overrides' unify actions across apps."
  (let ((log nil)
        (etaf-key-standard-actions
         '((:refresh . "g") (:theme . "T") (:search . "/") (:close . "q")))
        (etaf-key-app-overrides nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 6)
                   :keys (list (list :refresh (lambda () (push 'refresh log)))
                               (list :theme (lambda () (push 'theme log)) "切换主题")
                               (list :search (lambda () (push 'search log)) "站内搜索")
                               (list :close (lambda () (push 'close log)) "关闭窗口")
                               (list "x" (lambda () (push 'export log)) "导出"))
             (box :ref 'body :tab-index 0 "内容")))
         '(:meta (:app demo-slot-app)))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-focus runtime 'body)
        ;; Default standard slots resolve cleanly with auto-label for `:refresh'.
        (etaf-keys-test-press "g")
        (etaf-keys-test-press "T")
        (etaf-keys-test-press "/")
        (etaf-keys-test-press "q")
        (should (equal (nreverse log) '(refresh theme search close)))
        (setq log nil)
        (let ((eff (etaf-keys-effective-bindings runtime)))
          (should (cl-some (lambda (e)
                             (and (equal (plist-get e :key) "g")
                                  (equal (plist-get e :label) "刷新")))
                           eff)))
        ;; Global `etaf-key-standard-actions' remap takes effect immediately.
        (let ((etaf-key-standard-actions
               '((:refresh . "R") (:theme . "T") (:search . "/") (:close . "q"))))
          (etaf-keys-effective-bindings runtime)
          (etaf-keys-test-press "R")
          (should (equal log '(refresh)))
          (should-not (equal (key-binding (kbd "g") t)
                             (key-binding (kbd "R") t))))
        ;; `etaf-key-app-overrides': app-specific wins over global `t', `nil'
        ;; unbinds while keeping palette reach, and reserved keys are ignored.
        (setq log nil)
        (let ((etaf-key-app-overrides
               '((demo-slot-app . ((:theme . "M-t")
                                   (:close . nil)
                                   (:search . "?")))
                 (t . (("x" . "X")
                       (:theme . "M-z")))))
              (offered nil))
          (etaf-keys-effective-bindings runtime)
          (etaf-keys-test-press "M-t")
          (etaf-keys-test-press "X")
          (etaf-keys-test-press "/")
          (should (equal (nreverse log) '(theme export search)))
          ;; Framework-reserved `?' stays `etaf-help'.
          (should (eq (key-binding (kbd "?") t) #'etaf-help))
          ;; Unbound `:close' no longer binds `q' to app close, yet remains in palette.
          (setq log nil)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt collection &rest _)
                       (setq offered (all-completions "" collection))
                       "关闭窗口")))
            (etaf-palette runtime))
          (should (member "关闭窗口" offered))
          (should (equal log '(close))))))))

(ert-deftest etaf-keys-multi-window-local-scope-isolation-and-ime-guard ()
  "Embedded `:focus-scope local' windows isolate regions, 1-9, quick-jump, caret and IME."
  (let ((hits nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 76) :height '(lh 10)
             (box :region '(:id desktop-bar :label "桌面栏" :key ?d :direct t)
                  (box :ref 'bar-btn :tab-index 0
                       :on-press (lambda () (push 'bar hits))
                       "桌面按钮"))
             (flex :flex-direction 'row :width 'stretch :gap '((lh 0) (ch 2))
               (column :ref 'win-1 :focus-scope 'local :width '(ch 36)
                 (column :region '(:id sidebar :label "侧栏" :key ?w :direct t :number-mode activate)
                   (box :ref 'w1-s1 :tab-index 0 :number-item t
                        :on-press (lambda () (push 'w1-s1 hits)) "窗1侧栏"))
                 (column :region '(:id main :label "主区" :key ?t :direct t :number-mode activate)
                   (box :ref 'w1-m1 :tab-index 0 :number-item t
                        :on-press (lambda () (push 'w1-m1 hits)) "窗1正文")))
               (column :ref 'win-2 :focus-scope 'local :width '(ch 36)
                 (column :region '(:id sidebar :label "侧栏" :key ?w :direct t :number-mode activate)
                   (box :ref 'w2-s1 :tab-index 0 :number-item t
                        :on-press (lambda () (push 'w2-s1 hits)) "窗2侧栏"))
                 (column :region '(:id main :label "主区" :key ?t :direct t :number-mode activate)
                   (box :ref 'w2-m1 :tab-index 0 :number-item t
                        :on-press (lambda () (push 'w2-m1 hits)) "窗2正文")
                   (text :ref 'w2-inp :tab-index 0 "窗2输入")))))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        ;; 1. Outer desktop shell sees only `desktop-bar'; inner `w'/`t' never leak.
        (etaf-focus runtime 'bar-btn)
        (let ((outer-regs (cl-remove-if-not
                           (lambda (e) (eq (plist-get e :kind) 'region-direct))
                           (etaf-keys-effective-bindings runtime))))
          (should (equal (mapcar (lambda (e) (plist-get e :key)) outer-regs) '("d"))))
        ;; 2. Inside Window 1: `t'/`w', `1', `M-f' and `C-c v' stay locked in Window 1.
        (etaf-focus runtime 'w1-s1)
        (etaf-keys-test-press "1")
        (should (equal hits '(w1-s1)))
        (etaf-keys-test-press "t")
        (should (eq (etaf-focused-host-ref runtime) 'w1-m1))
        (etaf-keys-test-press "w")
        (should (eq (etaf-focused-host-ref runtime) 'w1-s1))
        (let* ((badges (etaf-quick-jump nil runtime))
               (refs (mapcar #'cdr badges)))
          (should (member 'w1-s1 refs))
          (should (member 'w1-m1 refs))
          (should-not (member 'w2-s1 refs))
          (should-not (member 'w2-m1 refs))
          (should-not (member 'bar-btn refs))
          (etaf-quick-jump-cancel runtime))
        (should (eq (etaf-focused-host-ref runtime) 'w1-s1))
        ;; Caret copy inside Window 1 clips strictly to Window 1 row spans.
        (let ((noninteractive nil)
              (kill-ring nil))
          (should (eq (etaf-caret-toggle runtime) t))
          (call-interactively (lookup-key overriding-terminal-local-map (kbd "w")))
          (should (string-match-p "窗1侧栏" (or (car kill-ring) "")))
          (should-not (string-match-p "窗2侧栏" (or (car kill-ring) ""))))
        (should (eq (etaf-focused-host-ref runtime) 'w1-s1))
        ;; 3. Inside Window 2: same `:id'/`w'/`t' stays locked in Window 2.
        (etaf-focus runtime 'w2-s1)
        (etaf-keys-test-press "t")
        (should (eq (etaf-focused-host-ref runtime) 'w2-m1))
        (etaf-keys-test-press "w")
        (should (eq (etaf-focused-host-ref runtime) 'w2-s1))
        ;; 4. IME auto-ASCII guard never fires in passthrough, child frames,
        ;;    or non-selected buffers.
        (let ((ime-calls 0)
              (etaf-key-auto-ascii-on-navigation t)
              (noninteractive nil))
          (cl-letf (((symbol-function 'sis-set-english)
                     (lambda () (cl-incf ime-calls)))
                    ((symbol-function 'mac-select-input-source)
                     (lambda (_src) (cl-incf ime-calls))))
            ;; Passthrough session: entering never switches IME.
            (let ((pt (etaf-passthrough-begin runtime 'w2-s1 :keymap (make-sparse-keymap))))
              (should (= ime-calls 0))
              ;; Returning while in a simulated child frame skips OS IME switch.
              (cl-letf (((symbol-function 'frame-parent)
                         (lambda (&optional _f) 'parent-frame))
                        ((symbol-function 'window-buffer)
                         (lambda (&optional _w) (etaf-runtime-buffer runtime))))
                (etaf-passthrough-end pt))
              (should (= ime-calls 0)))
            ;; Returning while buffer is NOT the selected window's buffer skips OS IME switch.
            (let ((inp (etaf-input-begin runtime 'w2-inp)))
              (cl-letf (((symbol-function 'frame-parent) (lambda (&optional _f) nil))
                        ((symbol-function 'window-buffer)
                         (lambda (&optional _w) (get-buffer-create " *other*"))))
                (etaf-input-end inp))
              (should (= ime-calls 0)))
            ;; Returning in foreground root frame invokes OS IME switch once.
            (let ((inp (etaf-input-begin runtime 'w2-inp)))
              (cl-letf (((symbol-function 'frame-parent) (lambda (&optional _f) nil))
                        ((symbol-function 'window-buffer)
                         (lambda (&optional _w) (etaf-runtime-buffer runtime))))
                (etaf-input-end inp))
              (should (= ime-calls 1)))))))))

(ert-deftest etaf-keys-palette-includes-unlabelled-regions-jump-and-caret ()
  "`etaf-palette' exposes unlabelled `:keys', visible region jumps, quick-jump and caret."
  (let (offered)
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 6)
                   :keys (list (list "s" #'etaf-keys-test--sample-doc-fn)
                               (list "z" (lambda () nil)))
             (column :region '(:id nav :label "侧栏" :key ?w :direct t)
               (box :ref 'nav-1 :tab-index 0 "导航项"))
             (column :region '(:id body :label "正文" :key ?t :direct t)
               (box :ref 'body-1 :tab-index 0 "正文项")))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-focus runtime 'nav-1)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (setq offered (all-completions "" collection))
                     "切换区域：正文")))
          (etaf-palette runtime))
        (should (member "重新同步当前列表数据." offered))
        (should (member "按键 z" offered))
        (should (member "切换区域：侧栏" offered))
        (should (member "切换区域：正文" offered))
        (should (member "快捷跳转标签" offered))
        (should (member "选字复制模式" offered))
        ;; Selecting the region candidate actually focused `body-1'.
        (should (eq (etaf-focused-host-ref runtime) 'body-1))))))

(ert-deftest etaf-keys-hold-mode-peek-repeat-release-and-post-release-dispatch ()
  "Default `hold' mode peeks floating overlays across key-repeat, clears on release, and keeps 1..9 active."
  (let ((etaf-key-cue-mode 'hold)
        (etaf-key-cue-hold-initial 0.12)
        (etaf-key-cue-hold-repeat 0.08)
        (hits nil))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 6)
             (column :region '(:id nav :label "侧栏" :key ?w :direct t :number-mode activate)
               (box :ref 'n1 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'n1 hits)) "频道一"))
             (column :region '(:id body :label "主区" :key ?t :direct t :number-mode activate)
               (box :ref 'b1 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'b1 hits)) "条目一")
               (box :ref 'b2 :tab-index 0 :number-item t
                    :on-press (lambda () (push 'b2 hits)) "条目二")))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-focus runtime 'n1)
        ;; At rest: Layer 1 visible, Layer 2 quiet with zero cue overlays.
        (let ((snap0 (etaf-key-cues-snapshot runtime)))
          (should (eq (plist-get snap0 :mode) 'hold))
          (should (plist-get snap0 :regions-visible-p))
          (should-not (plist-get snap0 :visible-p))
          (should-not (plist-get snap0 :peeking-p))
          (should (null (cl-remove-if-not
                         (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                         (overlays-in (point-min) (point-max))))))
        ;; Press `t' (initial hold) -> focuses b1 and displays floating 1..2 overlays.
        (etaf-keys-test-press "t")
        (should (eq (etaf-focused-host-ref runtime) 'b1))
        (should (plist-get (etaf-key-cues-snapshot runtime) :peeking-p))
        (should (= (length (cl-remove-if-not
                            (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                            (overlays-in (point-min) (point-max))))
                   2))
        ;; Simulated OS key-repeat while holding `t' keeps focus and renews peek.
        (sleep-for 0.05)
        (etaf-keys-test-press "t")
        (should (eq (etaf-focused-host-ref runtime) 'b1))
        (should (plist-get (etaf-key-cues-snapshot runtime) :peeking-p))
        ;; Releasing `t' lets the short release timer clear overlays automatically.
        (sleep-for 0.14)
        (let ((snap-after (etaf-key-cues-snapshot runtime)))
          (should-not (plist-get snap-after :peeking-p))
          (should-not (plist-get snap-after :visible-p))
          (should (eq (plist-get snap-after :active-region) 'body))
          (should (null (cl-remove-if-not
                         (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                         (overlays-in (point-min) (point-max))))))
        ;; After release, pressing `2' still dispatches b2 in the focused region!
        (etaf-keys-test-press "2")
        (should (eq (car hits) 'b2))
        ;; Pressing another command immediately during peek clears overlays upfront.
        (etaf-keys-test-press "t")
        (should (plist-get (etaf-key-cues-snapshot runtime) :peeking-p))
        (let ((this-command (key-binding (kbd "1") t)))
          (run-hooks 'pre-command-hook)
          (call-interactively this-command))
        (should-not (plist-get (etaf-key-cues-snapshot runtime) :peeking-p))
        (should (eq (car hits) 'b1))))))

(ert-deftest etaf-keys-palette-and-actions-defaults-and-quick-jump-skips-neg-tab ()
  "Default `:' opens palette, `.' opens Layer 3 actions, and `etaf-quick-jump' skips `:tab-index -1'."
  (let (ran)
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 6)
                   :keys (list (list :refresh (lambda () (push 'refreshed ran)) "刷新"))
             ;; Pointer-only stage with :tab-index -1 must not get a quick-jump badge.
             (box :ref 'stage :tab-index -1 :on-press (lambda () (push 'stage ran))
                  "纯指针视频画布")
             (box :ref 'row-1 :tab-index 0 :on-press (lambda () (push 'row-1 ran))
                  :item-actions (list (list "置顶" (lambda () (push 'pinned ran))))
                  "消息条目"))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-focus runtime 'row-1)
        ;; `:' opens `etaf-palette' by default.
        (should (eq (key-binding (kbd ":") t) #'etaf-palette))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) "刷新")))
          (etaf-keys-test-press ":"))
        (should (eq (car ran) 'refreshed))
        ;; `.' opens Layer 3 item actions on focused row-1.
        (etaf-keys-test-press ".")
        (should (eq (etaf-item-actions-active-target runtime) 'row-1))
        (etaf-keys-test-press "1")
        (should (eq (car ran) 'pinned))
        ;; `etaf-quick-jump' labels only `row-1', skipping `:tab-index -1' stage.
        (let ((badges (etaf-quick-jump nil runtime)))
          (should (= (length badges) 1))
          (should (eq (cdar badges) 'row-1))
          (etaf-quick-jump-cancel runtime))))))

(ert-deftest etaf-keys-hold-overlay-skips-display-only-top-padding-rows ()
  "Multi-row cards whose top row is display-only padding still receive peek badges."
  (let ((etaf-key-cue-mode 'hold)
        (etaf-key-cue-hold-initial 0.3))
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 10)
                   :region '(:id cards :label "列表" :key ?w :direct t :number-mode activate)
             (box :ref 'card-1 :tab-index 0 :number-item t :padding '((lh 1) (ch 1))
                  :on-press #'ignore
               (text "Alice"))
             (box :ref 'card-2 :tab-index 0 :number-item t :padding '((lh 1) (ch 1))
                  :on-press #'ignore
               (text "工作群")))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        ;; Mark the top padding row above each card title as display-only
        ;; (matching multi-row cards with leading avatar/spacer slices).
        (let ((inhibit-read-only t))
          (dolist (needle '("Alice" "工作群"))
            (goto-char (point-min))
            (when (search-forward needle nil t)
              (forward-line -1)
              (put-text-property (line-beginning-position) (line-end-position)
                                 'display '(space :width 1)))))
        (etaf-keys-test-press "w")
        (let ((ovs (cl-remove-if-not
                    (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                    (overlays-in (point-min) (point-max)))))
          (should (= (length ovs) 2))
          (should (equal (sort (mapcar (lambda (ov)
                                         (string-trim
                                          (substring-no-properties
                                           (overlay-get ov 'display))))
                                       ovs)
                               #'string<)
                         '("1" "2"))))))))

(ert-deftest etaf-keys-hold-overlay-zero-occlusion-three-tiers ()
  "Hold-mode overlays anchor in whitespace across flex gap, left margin and adjacent blank row."
  (let ((etaf-key-cue-mode 'hold)
        (etaf-key-cue-hold-initial 0.3))
    ;; Tier 2B: In-row elastic flex whitespace gap preserves both title and right
    ;; metadata while aligning keycaps vertically across rows of different lengths.
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 6)
                   :region '(:id list :label "列表" :key ?w :direct t :number-mode activate)
             (flex :ref 'r1 :tab-index 0 :number-item t :justify-content 'space-between
                   :width 'stretch :on-press #'ignore
               (text "Alice")
               (text "● 21:30"))
             (flex :ref 'r2 :tab-index 0 :number-item t :justify-content 'space-between
                   :width 'stretch :on-press #'ignore
               (text "工作群")
               (text "20:15")))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-keys-test-press "w")
        (let ((ovs (cl-remove-if-not
                    (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                    (overlays-in (point-min) (point-max)))))
          (should (= (length ovs) 2))
          (dolist (ov ovs)
            (let ((covered (buffer-substring-no-properties
                            (overlay-start ov) (overlay-end ov))))
              (should (string-blank-p covered))))
          ;; Both keycaps land at the exact same horizontal column in the gap.
          (let ((cols (mapcar (lambda (ov)
                                (let* ((disp (substring-no-properties
                                              (overlay-get ov 'display)))
                                       (rel (string-match "[12]" disp)))
                                  (save-excursion
                                    (goto-char (overlay-start ov))
                                    (+ (current-column) rel))))
                              ovs)))
            (should (= (nth 0 cols) (nth 1 cols)))))))
    ;; Tier 2A: Existing >= 2ch left blank margin hosts keycaps before content.
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 40) :height '(lh 6)
                   :region '(:id msgs :label "消息" :key ?t :direct t :number-mode activate)
             (box :ref 'm1 :tab-index 0 :number-item t :padding-inline '(ch 2)
                  :on-press #'ignore
               (text "第一条消息"))
             (box :ref 'm2 :tab-index 0 :number-item t :padding-inline '(ch 2)
                  :on-press #'ignore
               (text "第二条消息")))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-keys-test-press "t")
        (let ((ovs (cl-remove-if-not
                    (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                    (overlays-in (point-min) (point-max)))))
          (should (= (length ovs) 2))
          (dolist (ov ovs)
            (should (string-blank-p
                     (buffer-substring-no-properties
                      (overlay-start ov) (overlay-end ov))))
            (save-excursion
              (goto-char (overlay-start ov))
              (should (= (current-column) 0)))))))
    ;; Tier 1: Horizontal single-row toolbar anchors keycaps on adjacent blank row.
    (etaf-test-with-mount
        (runtime
         (etaf-view
           (column :width '(ch 44) :height '(lh 6)
             (flex :flex-direction 'row :gap '((lh 0) (ch 2))
                   :region '(:id bar :label "工具栏" :key ?t :direct t :number-mode activate)
               (box :ref 'b1 :tab-index 0 :number-item t :on-press #'ignore
                 (text "+ 打开"))
               (box :ref 'b2 :tab-index 0 :number-item t :on-press #'ignore
                 (text "网络流"))
               (box :ref 'b3 :tab-index 0 :number-item t :on-press #'ignore
                 (text "明暗")))
             (box :width 'stretch :height '(lh 4)
               (text "")))))
      (with-current-buffer (etaf-runtime-buffer runtime)
        (etaf-keys-test-press "t")
        (let ((ovs (cl-remove-if-not
                    (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                    (overlays-in (point-min) (point-max)))))
          (should (>= (length ovs) 1))
          (should (equal (apply #'append
                                (mapcar (lambda (ov)
                                          (overlay-get ov 'etaf-cue-labels))
                                        ovs))
                         '("1" "2" "3")))
          ;; All overlays sit on line 2 (the blank row directly beneath the bar),
          ;; leaving button labels on line 1 completely untouched.
          (dolist (ov ovs)
            (should (= (line-number-at-pos (overlay-start ov)) 2))
            (should (string-blank-p
                     (buffer-substring-no-properties
                      (overlay-start ov) (overlay-end ov))))))))))

;;; etaf-keys-tests.el ends here
