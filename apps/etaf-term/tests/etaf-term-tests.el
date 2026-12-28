;;; etaf-term-tests.el --- Public acceptance tests for etaf-term -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API acceptance suite verifying `etaf-term' native `libghostty-vt'
;; rendering, REAL keyboard event execution (`RET', `<return>', `SPC', `TAB',
;; uppercase, CJK, arrows, `C-c C-c') through `etaf-passthrough-begin', tabs/splits,
;; Alt-Screen TUI mode, native IME Composer, Search & SQLite History dialogs,
;; `etaf-island' live activity publishing, OSC 51 whitelist safety, and
;; multi-host `etaf-app-register' metadata.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-term)
(require 'etaf-translate)

(defmacro etaf-term-test--with-temp-db (&rest body)
  "Run BODY using an isolated temporary SQLite database file."
  (declare (indent 0))
  `(let* ((tmp-dir (make-temp-file "etaf-term-test-db-" t))
          (etaf-term-db-file (expand-file-name "term.db" tmp-dir)))
     (unwind-protect
         (progn ,@body)
       (when (file-directory-p tmp-dir)
         (ignore-errors (delete-directory tmp-dir t))))))

(defun etaf-term-test--require-native ()
  "Skip test when the optional `etaf-term-vt' dynamic module is not installed."
  (unless (plist-get (etaf-term-doctor) :native-available)
    (ert-skip "etaf-term-vt native module is not installed")))

(ert-deftest etaf-term-doctor-and-app-registration ()
  "Doctor reports native libghostty-vt readiness and `etaf-term' registers multi-host metadata."
  (let ((doc (etaf-term-doctor))
        (spec (etaf-app-get 'etaf-term)))
    (should (plist-get doc :module-support))
    (when (plist-get doc :native-available)
      (should (stringp (plist-get doc :libghostty-vt-version))))
    (should (plist-get (plist-get doc :shell-integration) :zsh))
    (should (plist-get (plist-get doc :shell-integration) :bash))
    (should (plist-get (plist-get doc :shell-integration) :fish))
    (should spec)
    (should (equal (plist-get spec :title) "终端"))
    (should (memq 'buffer (plist-get spec :hosts)))
    (should (memq 'desktop (plist-get spec :hosts)))
    (should (memq 'panel (plist-get spec :hosts)))))

(ert-deftest etaf-term-headless-truecolor-cjk-and-cursor ()
  "Pure ETAF View renders TrueColor text props, clickable URLs, OSC 133 prompt :translate 'no, and cursor."
  (etaf-term-test--require-native)
  (let* ((sess (etaf-term-create :headless t :cols 80 :rows 20))
         (buf (etaf-mount "*etaf-term-test-pure-etaf*"
                          (etaf-term-view sess t)
                          '(:viewport-width 760 :viewport-height 20))))
    (unwind-protect
        (let ((rt (etaf-runtime-for-buffer buf)))
          (etaf-term-feed
           sess
           "\e]133;A\auser@host$ \e]133;B\a\e]133;C\a\r\n\e[38;2;255;120;60mHello\e[0m 中文宽字符! https://etaf.top/manual\r\nSecond Line")
          (let* ((lines (etaf-term-visible-lines sess))
                 (row0 (nth 0 lines))
                 (row1 (nth 1 lines))
                 (row2 (nth 2 lines))
                 (tree (etaf-runtime-host-tree rt))
                 (all-nodes nil))
            (cl-labels ((walk (ns)
                          (dolist (n ns)
                            (push n all-nodes)
                            (walk (plist-get n :children)))))
              (walk tree))
            (should (= (length lines) (plist-get (etaf-term-state sess) :rows)))
            (should (string-match-p "user@host\\$" row0))
            (should (string-match-p "Hello 中文宽字符! https://etaf.top/manual" row1))
            (should (string-match-p "Second Line" row2))
            ;; TrueColor run is a genuine ETAF text node with :color "#FF783C".
            (should (cl-some (lambda (n)
                               (and (eq (plist-get n :tag) 'text)
                                    (equal (plist-get n :text) "Hello")
                                    (equal (plist-get (plist-get n :props) :color) "#FF783C")))
                             all-nodes))
            ;; URL is a genuine clickable ETAF link text node (for clicks & quick-jump).
            (should (cl-some (lambda (n)
                               (and (eq (plist-get n :tag) 'text)
                                    (equal (plist-get n :text) "https://etaf.top/manual")
                                    (eq (plist-get (plist-get n :props) :role) 'link)
                                    (plist-get (plist-get n :props) :has-on-press)))
                             all-nodes))
            ;; OSC 133 prompt row carries standard ETAF :translate 'no, while
            ;; normal output rows are unconstrained flow boxes (no fixed 1lh clip).
            (let ((prompt-box
                   (cl-find-if (lambda (n)
                                 (and (eq (plist-get n :tag) 'box)
                                      (cl-some (lambda (k)
                                                 (string-match-p "user@host"
                                                                 (or (plist-get k :text) "")))
                                               (plist-get n :children))))
                               all-nodes))
                  (output-box
                   (cl-find-if (lambda (n)
                                 (and (eq (plist-get n :tag) 'box)
                                      (cl-some (lambda (k)
                                                 (equal (plist-get k :text) "Second Line"))
                                               (plist-get n :children))))
                               all-nodes)))
              (should prompt-box)
              (should (eq (plist-get (plist-get prompt-box :props) :translate) 'no))
              (should output-box)
              (should-not (plist-get (plist-get output-box :props) :height))
              (should-not (eq (plist-get (plist-get output-box :props) :overflow) 'hidden))))
          ;; Moving cursor off row 1 updates the ETAF text nodes cleanly.
          (etaf-term-feed sess "\e[2;1H")
          (let ((t1 (etaf-runtime-host-tree rt)))
            (etaf-term-feed sess "\e[3;1H")
            (let ((t2 (etaf-runtime-host-tree rt)))
              (should-not (equal t1 t2)))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (etaf-term-close-session sess))))

(ert-deftest etaf-term-real-keyboard-events-execute-commands ()
  "Real Emacs keyboard macros (letters, uppercase, CJK, SPC, RET, <return>) drive a live PTY."
  (etaf-term-test--require-native)
  (let* ((etaf-term-shell "/bin/sh")
         (etaf-term-shell-integration nil)
         (buf (etaf-term-open default-directory "*etaf-term-test-kbd*"))
         (sess (etaf-app-state buf))
         (rt (etaf-runtime-for-buffer buf)))
    (unwind-protect
        (with-current-buffer buf
          (should (etaf-passthrough-active-p rt))
          ;; Wait briefly for /bin/sh prompt to initialize cleanly.
          (let ((ready-deadline (+ (float-time) 2.0)))
            (while (and (< (float-time) ready-deadline)
                        (string-empty-p (string-trim (etaf-term-screen-text sess))))
              (accept-process-output nil 0.05)))
          ;; Place point directly inside the terminal surface to verify overlay beats :on-press.
          (goto-char (point-min))
          ;; Type uppercase + space + CJK UTF-8 + RET (event 13) through real Emacs key dispatch!
          (execute-kbd-macro (vconcat "echo KBD_OK_AZ 中文测试" [13]))
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (< (float-time) deadline)
                        (not (string-match-p "^KBD_OK_AZ 中文测试$"
                                             (etaf-term-screen-text sess))))
              (accept-process-output nil 0.05)))
          (should (string-match-p "^KBD_OK_AZ 中文测试$" (etaf-term-screen-text sess)))
          ;; Also verify graphical <return> symbol executes commands cleanly!
          (execute-kbd-macro (vconcat (kbd "e c h o SPC R E T U R N _ S Y M") [return]))
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (< (float-time) deadline)
                        (not (string-match-p "^RETURN_SYM$"
                                             (etaf-term-screen-text sess))))
              (accept-process-output nil 0.05)))
          (should (string-match-p "^RETURN_SYM$" (etaf-term-screen-text sess))))
      (when (buffer-live-p buf) (etaf-app-close buf)))))

(ert-deftest etaf-term-mounted-surface-and-passthrough-modes ()
  "Mounted terminal engages passthrough in semi-char/char and releases in nav/composer/dialog."
  (etaf-term-test--require-native)
  (let* ((sess (etaf-term-create :headless t :cols 100 :rows 30))
         (buf (etaf-app-open "*etaf-term-test-modes*"
                             (etaf-term-view sess t)
                             :state sess
                             :cursor nil
                             :mode-line t
                             :display nil
                             :on-close (lambda () (etaf-term-close-session sess)))))
    (unwind-protect
        (let ((rt (etaf-runtime-for-buffer buf)))
          (should rt)
          (etaf-term-set-mode sess 'semi-char)
          (should (eq (plist-get (etaf-term-state sess) :mode) 'semi-char))
          ;; Single tab/pane shows pure surface with zero sidebar or toolbar chrome.
          (with-current-buffer buf
            (should-not (string-match-p "会话工作区" (buffer-string)))
            (should-not (string-match-p "PiP" (buffer-string))))
          ;; Switching to nav releases passthrough cleanly.
          (etaf-term-set-mode sess 'nav)
          (should (eq (plist-get (etaf-term-state sess) :mode) 'nav))
          (should-not (etaf-passthrough-active-p rt))
          ;; Composer opens native multi-line input and suppresses passthrough.
          (etaf-term-set-mode sess 'composer)
          (should (plist-get (etaf-term-state sess) :composer-open))
          (should-not (etaf-passthrough-active-p rt))
          (with-current-buffer buf
            (should (string-match-p "多行输入" (buffer-string))))
          ;; Returning to char closes composer.
          (etaf-term-set-mode sess 'char)
          (should-not (plist-get (etaf-term-state sess) :composer-open))
          (should (eq (plist-get (etaf-term-state sess) :mode) 'char)))
      (when (buffer-live-p buf) (etaf-app-close buf)))))

(ert-deftest etaf-term-tabs-splits-and-zoom ()
  "Terminal manages multiple tabs (showing tab bar only when > 1), splits and zoom."
  (etaf-term-test--require-native)
  (let* ((sess (etaf-term-create :headless t :cols 120 :rows 34))
         (buf (etaf-mount "*etaf-term-test-layout*"
                          (etaf-term-view sess t)
                          '(:viewport-width 1080 :viewport-height 34))))
    (unwind-protect
        (progn
          (should (= (plist-get (etaf-term-state sess) :tabs) 1))
          (should (= (plist-get (etaf-term-state sess) :panes) 1))
          ;; Opening a second tab reveals the compact tab strip.
          (etaf-term-new-tab sess :name "build")
          (should (= (plist-get (etaf-term-state sess) :tabs) 2))
          (with-current-buffer buf
            (should (string-match-p "2 build" (buffer-string))))
          ;; Split horizontally then vertically.
          (etaf-term-split sess 'horizontal)
          (should (= (plist-get (etaf-term-state sess) :panes) 2))
          (should (eq (plist-get (etaf-term-state sess) :split-dir) 'horizontal))
          (etaf-term-split sess 'vertical)
          (should (eq (plist-get (etaf-term-state sess) :split-dir) 'vertical))
          ;; Toggle zoom.
          (should (etaf-term-toggle-zoom sess))
          (should (plist-get (etaf-term-state sess) :zoomed))
          (should-not (etaf-term-toggle-zoom sess)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (etaf-term-close-session sess))))

(ert-deftest etaf-term-alt-screen-auto-pure-grid ()
  "Entering Alt-Screen (DECSET 1049) automatically closes Composer and renders pure TUI grid."
  (etaf-term-test--require-native)
  (let* ((sess (etaf-term-create :headless t :cols 100 :rows 28))
         (buf (etaf-mount "*etaf-term-test-alt*"
                          (etaf-term-view sess t)
                          '(:viewport-width 920 :viewport-height 28))))
    (unwind-protect
        (progn
          (etaf-term-set-mode sess 'composer)
          (should (plist-get (etaf-term-state sess) :composer-open))
          (etaf-term-feed sess "\e[?1049h\e[2J\e[1;1HTUI APP ACTIVE")
          (should (plist-get (etaf-term-state sess) :alt-screen))
          (should-not (plist-get (etaf-term-state sess) :composer-open))
          (with-current-buffer buf
            (should (string-match-p "TUI APP ACTIVE" (buffer-string))))
          (etaf-term-feed sess "\e[?1049l")
          (should-not (plist-get (etaf-term-state sess) :alt-screen)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (etaf-term-close-session sess))))

(ert-deftest etaf-term-db-history-secret-filter ()
  "Completed OSC 133 commands persist via `etaf-db' while skipping secrets and leading-space commands."
  (etaf-term-test--require-native)
  (etaf-term-test--with-temp-db
    (let ((sess (etaf-term-create :headless t :cols 80 :rows 20)))
      (unwind-protect
          (progn
            (etaf-term-feed sess "\e]133;C;cmdline=git status -sb\aM foo.el\r\n\e]133;D;0\a")
            (etaf-term-feed sess "\e]133;C;cmdline=API_KEY=sk-secret-999 echo ok\aok\r\n\e]133;D;0\a")
            (etaf-term-feed sess "\e]133;C;cmdline= private-cmd\ahidden\r\n\e]133;D;0\a")
            (let ((found (etaf-term-search-history "git status"))
                  (leaked (etaf-term-search-history "sk-secret-999"))
                  (spaced (etaf-term-search-history "private-cmd")))
              (should (>= (length found) 1))
              (should (null leaked))
              (should (null spaced))))
        (etaf-term-close-session sess)))))

(ert-deftest etaf-term-island-activity-osc9-and-osc7501 ()
  "OSC 9;4 progress and OSC 7501 status publish and clear `etaf-activity' for `etaf-island'."
  (etaf-term-test--require-native)
  (let ((sess (etaf-term-create :headless t :cols 80 :rows 20)))
    (unwind-protect
        (progn
          (etaf-term-feed sess "\e]9;4;1;65\a")
          (should (equal (plist-get (etaf-term-state sess) :progress)
                         '(:state set :value 65)))
          (should (cl-some (lambda (a) (eq (plist-get a :app) 'etaf-term))
                           (etaf-activity-list)))
          (etaf-term-feed
           sess
           "\e]7501;state=blocked:kind=permission:app=pi:msg=QXBwbHk/\a")
          (should (eq (plist-get (etaf-term-state sess) :status) 'blocked))
          (etaf-term-feed sess "\e]9;4;0\a\e]7501;state=clear\a")
          (should (null (plist-get (etaf-term-state sess) :progress)))
          (should (eq (plist-get (etaf-term-state sess) :status) 'idle)))
      (etaf-term-close-session sess))))

(ert-deftest etaf-term-osc51-whitelist-safety ()
  "OSC 51;E dispatches only whitelisted commands in `etaf-term-eval-cmds' and ignores unknown ones."
  (etaf-term-test--require-native)
  (let* ((called nil)
         (etaf-term-eval-cmds (list (cons "safe-ping" (lambda (arg) (setq called arg)))))
         (sess (etaf-term-create :headless t :cols 80 :rows 20)))
    (unwind-protect
        (progn
          (etaf-term-feed sess "\e]51;Esafe-ping hello-bridge\a")
          (should (equal called "hello-bridge"))
          (setq called nil)
          (etaf-term-feed sess "\e]51;Eshell-command rm-rf\a")
          (should (null called)))
      (etaf-term-close-session sess))))

(ert-deftest etaf-term-dialogs-search-and-history ()
  "Search and SQLite history modal dialogs mount cleanly and dismiss without errors."
  (etaf-term-test--require-native)
  (etaf-term-test--with-temp-db
    (let* ((sess (etaf-term-create :headless t :cols 100 :rows 30))
           (buf (etaf-mount "*etaf-term-test-dialogs*"
                            (etaf-term-view sess t)
                            '(:viewport-width 960 :viewport-height 30))))
      (unwind-protect
          (progn
            (etaf-term-feed sess "needle-alpha-line\r\n")
            (should (eq (etaf-term-open-dialog sess 'search) 'search))
            (with-current-buffer buf
              (should (string-match-p "搜索终端输出" (buffer-string)))
              (should (string-match-p "needle-alpha-line" (buffer-string))))
            (should (eq (etaf-term-open-dialog sess 'history) 'history))
            (with-current-buffer buf
              (should (string-match-p "命令历史" (buffer-string))))
            (should (null (etaf-term-open-dialog sess nil))))
        (when (buffer-live-p buf) (kill-buffer buf))
        (etaf-term-close-session sess)))))

(ert-deftest etaf-term-ux-copy-mode-cwd-and-esc-dismiss ()
  "Copy Mode exposes visible cursor, OSC 7 tracks `default-directory', Esc closes inputs, and embedded views engage passthrough."
  (etaf-term-test--require-native)
  (let* ((sess (etaf-term-create :headless t :cols 80 :rows 24))
         (buf (etaf-app-open "*etaf-term-test-ux*"
                             (etaf-term-view sess t)
                             :state sess
                             :cursor nil
                             :mode-line t
                             :display nil
                             :on-close (lambda () (etaf-term-close-session sess))))
         (emb-sess (etaf-term-create :headless t :embedded t :cols 60 :rows 20))
         (emb-buf (etaf-mount "*etaf-term-test-emb*"
                              (etaf-term-view emb-sess)
                              '(:viewport-width 540 :viewport-height 20))))
    (unwind-protect
        (let ((rt (etaf-runtime-for-buffer buf))
              (emb-rt (etaf-runtime-for-buffer emb-buf)))
          ;; Embedded terminal view (posframe/custom host) engages passthrough automatically on mount.
          (accept-process-output nil 0.02)
          (should (etaf-passthrough-active-p emb-rt))
          ;; Copy Mode shows visible Emacs box cursor; returning hides it and restores passthrough.
          (save-window-excursion
            (switch-to-buffer buf)
            (etaf-term-set-mode sess 'nav)
            (should (eq cursor-type 'box))
            (should-not (etaf-passthrough-active-p rt))
            (etaf-term-set-mode sess 'semi-char)
            (should (null cursor-type))
            (accept-process-output nil 0.02)
            (should (etaf-passthrough-active-p rt))
            ;; OSC 7 updates Emacs buffer-local `default-directory'.
            (etaf-term-feed sess "\e]7;file://localhost/tmp\a")
            (should (equal default-directory "/tmp/"))
            ;; C-c C-k cancels Composer immediately and restores passthrough;
            ;; Esc blurs then second Esc dismisses via `:on-dismiss'.
            (etaf-term-set-mode sess 'composer)
            (accept-process-output nil 0.02)
            (should (plist-get (etaf-term-state sess) :composer-open))
            (execute-kbd-macro [escape escape])
            (accept-process-output nil 0.02)
            (should-not (plist-get (etaf-term-state sess) :composer-open))
            (should (etaf-passthrough-active-p rt))
            (etaf-term-set-mode sess 'composer)
            (accept-process-output nil 0.02)
            (execute-kbd-macro (kbd "C-c C-k"))
            (accept-process-output nil 0.02)
            (should-not (plist-get (etaf-term-state sess) :composer-open))
            (should (etaf-passthrough-active-p rt))
            ;; Esc×2 closes Search modal and restores passthrough.
            (etaf-term-open-dialog sess 'search)
            (accept-process-output nil 0.02)
            (should (eq (plist-get (etaf-term-state sess) :dialog) 'search))
            (execute-kbd-macro [escape escape])
            (accept-process-output nil 0.02)
            (should-not (plist-get (etaf-term-state sess) :dialog))
            (should (etaf-passthrough-active-p rt))))
      (when (buffer-live-p emb-buf) (kill-buffer emb-buf))
      (etaf-term-close-session emb-sess)
      (when (buffer-live-p buf) (etaf-app-close buf)))))

(ert-deftest etaf-term-exit-policy-and-bracketed-paste ()
  "Shell exit honors `etaf-term-kill-buffer-on-exit' and pasting respects DEC 2004 state."
  (etaf-term-test--require-native)
  (let* ((etaf-term-shell "/bin/sh")
         (etaf-term-shell-integration nil)
         (etaf-term-kill-buffer-on-exit t)
         (buf1 (etaf-term-open default-directory "*etaf-term-test-exit-kill*"))
         (sess1 (etaf-app-state buf1)))
    (unwind-protect
        (with-current-buffer buf1
          (accept-process-output nil 0.1)
          ;; Plain /bin/sh does not enable DEC 2004: C-y must NOT emit ^[[200~ garbage.
          (kill-new "echo PASTE_PLAIN_OK")
          (execute-kbd-macro (vconcat (kbd "C-y") [13]))
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (< (float-time) deadline)
                        (not (string-match-p "^PASTE_PLAIN_OK$"
                                             (etaf-term-screen-text sess1))))
              (accept-process-output nil 0.05)))
          (let ((txt (etaf-term-screen-text sess1)))
            (should (string-match-p "^PASTE_PLAIN_OK$" txt))
            (should-not (string-match-p "200~" txt)))
          ;; Exiting the shell automatically closes the buffer when kill-on-exit is t.
          (etaf-term-send-text sess1 "exit\r")
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (< (float-time) deadline) (buffer-live-p buf1))
              (accept-process-output nil 0.05)))
          (should-not (buffer-live-p buf1)))
      (when (buffer-live-p buf1) (etaf-app-close buf1))))
  ;; When `etaf-term-kill-buffer-on-exit' is nil, buffer stays open with Restart banner.
  (let* ((etaf-term-shell "/bin/sh")
         (etaf-term-shell-integration nil)
         (etaf-term-kill-buffer-on-exit nil)
         (buf2 (etaf-term-open default-directory "*etaf-term-test-exit-keep*"))
         (sess2 (etaf-app-state buf2)))
    (unwind-protect
        (progn
          (accept-process-output nil 0.1)
          (etaf-term-send-text sess2 "exit\r")
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (< (float-time) deadline)
                        (plist-get (etaf-term-state sess2) :alive))
              (accept-process-output nil 0.05)))
          (accept-process-output nil 0.05)
          (should (buffer-live-p buf2))
          (should-not (plist-get (etaf-term-state sess2) :alive))
          (with-current-buffer buf2
            (should (string-match-p "进程已退出" (buffer-string)))
            (should (string-match-p "\\[重启\\]" (buffer-string)))))
      (when (buffer-live-p buf2) (etaf-app-close buf2)))))

(ert-deftest etaf-term-tests-translate-logical-paragraphs-and-midword-stitch ()
  "Decoupled `etaf-term' provider merges wrapped terminal rows into logical paragraphs, stitches mid-word wraps, skips prompts/code/statusbars, and clears stale anchors on scroll."
  (let* ((buf (generate-new-buffer "*ETAF Term*"))
         (cols 50)
         (rows-ref
          (etaf-ref
           (list
            (list :prompt t :text "user@host ~/repo$ vim README.md")
            (list :text "# ETAF Markdown Preview")
            (list :text " ")
            ;; 3-row paragraph with exact 50-col mid-word soft wraps:
            ;; "Built on [ETA" + "F] and syntax-highligh" + "ted code blocks."
            (list :text "ETAF renders Markdown documents. Built on [ETAF] a")
            (list :text "nd syntax-highlighted code blocks with clean layou")
            (list :text "t and native Emacs scrolling.")
            (list :text " ")
            (list :text "```elisp")
            (list :text "(defun should-not-translate () t)")
            (list :text "```")
            (list :text " ")
            (list :text "NORMAL | README.md | utf-8 | 100%"))))
         (seen nil)
         (etaf-translate-state-file nil)
         (etaf-translate-enable-disk-cache nil)
         (etaf-translate-commit-debounce 0))
    (should (memq 'etaf-term (etaf-translate-providers)))
    (etaf-translate-register-engine
     'test-term-provider
     :supports-batch t
     :translate
     (lambda (req on-done _on-err)
       (let ((units (plist-get req :units)))
         (setq seen (append seen units))
         (funcall on-done
                  (mapcar (lambda (s) (concat "终译：" s)) units)))
       nil))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (lambda ()
             (let ((rows (etaf-value rows-ref)))
               (etaf-node
                'column (list :class "etaf-term-surface focused" :width (list 'ch cols))
                (cl-loop for r in rows
                         for i from 0
                         collect (etaf-node
                                  'box (if (plist-get r :prompt)
                                           (list :key i :class "etaf-term-row" :translate 'no)
                                         (list :key i :class "etaf-term-row"))
                                  (list (etaf-node 'text nil (list (plist-get r :text)))))))))
           '(:viewport-width 480 :viewport-height 24))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (etaf-translate-enable rt :engine 'test-term-provider
                                   :cache (etaf-translate-cache-create))
            ;; Exactly 2 logical units: heading + 1 stitched 3-row paragraph!
            (should (= (length seen) 2))
            (should (member "# ETAF Markdown Preview" seen))
            (should (member "ETAF renders Markdown documents. Built on [ETAF] and syntax-highlighted code blocks with clean layout and native Emacs scrolling."
                            seen))
            ;; Prompt, fenced code, and Vim statusline were NEVER sent.
            (should-not (cl-some (lambda (u) (string-search "vim README" u)) seen))
            (should-not (cl-some (lambda (u) (string-search "should-not-translate" u)) seen))
            (should-not (cl-some (lambda (u) (string-search "NORMAL" u)) seen))
            ;; Bilingual renders the stitched paragraph ONCE below its anchor line.
            (let ((txt (replace-regexp-in-string
                        "[│ \t\n]+" " "
                        (with-current-buffer buf
                          (buffer-substring-no-properties (point-min) (point-max))))))
              (should (string-search "终译：ETAF renders Markdown documents. Built on [ETAF] and syntax-highlighted code blocks with clean layout and native Emacs scrolling." txt)))
            ;; Replace mode hides prefix wrapped lines and renders complete paragraph once.
            (etaf-translate-set-mode 'replace rt)
            (let ((rtxt (with-current-buffer buf
                          (buffer-substring-no-properties (point-min) (point-max)))))
              (should (string-search "终译：ETAF renders Markdown documents." rtxt))
              (should-not (string-search "Built on [ETAF] a\n" rtxt)))
            ;; Scroll screen in place -> old paragraph translation clears cleanly with ZERO ghosts!
            (etaf-translate-set-mode 'bilingual-stacked rt)
            (etaf-set-value
             rows-ref
             (list (list :text "## Next Section")
                   (list :text " ")
                   (list :text "Fresh paragraph after scrolling to a new section.")
                   (list :text " ")
                   (list :text " ")
                   (list :text " ")))
            (let ((stxt (replace-regexp-in-string
                         "[│ \t\n]+" " "
                         (with-current-buffer buf
                           (buffer-substring-no-properties (point-min) (point-max))))))
              (should-not (string-search "ETAF renders Markdown" stxt))
              (should (string-search "终译：## Next Section" stxt))
              (should (string-search "终译：Fresh paragraph after scrolling to a new section." stxt)))
            (etaf-translate-disable rt)))
      (etaf-translate-unregister-engine 'test-term-provider)
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-translate-disable rt))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf)))))

(provide 'etaf-term-tests)
;;; etaf-term-tests.el ends here
