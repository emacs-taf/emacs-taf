;;; etaf-term-app.el --- Application controller, hosts and public API for etaf-term -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects `libghostty-vt' (`etaf-term-backend'), native key encoding
;; (`etaf-term-keys'), SQLite history (`etaf-term-store'), `etaf-island'
;; activity bridging (`etaf-term-bridge') and the minimalist terminal surface
;; (`etaf-term-views') across buffer, popup, `etaf-desktop' and `etaf-posframe'
;; hosts.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-term-theme)
(require 'etaf-term-backend)
(require 'etaf-term-keys)
(require 'etaf-term-store)
(require 'etaf-term-bridge)
(require 'etaf-term-views)

(defconst etaf-term--buffer-name "*ETAF Term*"
  "Default standalone buffer name for `etaf-term'.")

(defconst etaf-term--popup-buffer-name "*ETAF Term Popup*"
  "Buffer name for the quick drop-down terminal popup.")

(defcustom etaf-term-keys
  '((enter-input       . "i")
    (enter-char        . "C-c C-k")
    (toggle-composer   . "C-c C-i")
    (new-tab           . "t")
    (close-pane        . "x")
    (split-horizontal  . "|")
    (split-vertical    . "-")
    (other-pane        . "o")
    (toggle-zoom       . "z")
    (copy-screen       . "y")
    (export-output     . "E")
    (search            . "/")
    (history           . "r")
    (prev-prompt       . "p")
    (next-prompt       . "n")
    (scroll-up         . "M-v")
    (scroll-down       . "C-v")
    (scroll-bottom     . "G")
    (quit              . "q"))
  "Customizable alist mapping `etaf-term' copy/navigation actions to key strings."
  :type '(alist :key-type symbol :value-type string)
  :group 'etaf-term)

(defcustom etaf-term-kill-buffer-on-exit t
  "Control whether a terminal buffer closes automatically when its shell exits.
When t, closing the last shell process closes the standalone terminal buffer.
When `zero-only', close automatically only when exit status is 0 and keep
non-zero failures visible with a restart banner.  When nil, always keep the
buffer open with an exit banner offering Restart and Close actions."
  :type '(choice (const :tag "Always close buffer" t)
                 (const :tag "Close only on exit code 0" zero-only)
                 (const :tag "Keep buffer open" nil))
  :group 'etaf-term)

(defvar etaf-term--wb-seq 0
  "Monotonic sequence counter for terminal session IDs.")

(defvar etaf-term--tab-seq 0
  "Monotonic sequence counter for tab IDs.")

(defvar etaf-term--live-workbenches nil
  "List of currently active `etaf-term--workbench' instances.")

;; ---- Theme & window focus propagation ----

(defun etaf-term--on-emacs-theme-change (&rest _args)
  "Recolor all live terminal panes and restore cursor visibility on theme switch."
  (setq etaf-term--palette-cache nil)
  (dolist (wb etaf-term--live-workbenches)
    (unless (etaf-term--workbench-closed-p wb)
      (dolist (p (etaf-term--all-panes wb))
        (etaf-term--pane-recolor-all p))
      (etaf-term--sync-copy-cursor wb))))

;; Depth 90 ensures `etaf--theme-changed' and user theme hooks finish first.
(add-hook 'enable-theme-functions #'etaf-term--on-emacs-theme-change 90)

(defun etaf-term--wb-window-focused-p (wb)
  "Return non-nil when WB's buffer is displayed in Emacs's selected window."
  (let ((buf (etaf-term--workbench-buffer wb)))
    (if (buffer-live-p buf)
        (eq (window-buffer (selected-window)) buf)
      t)))

(defun etaf-term--on-window-selection-change (&optional _frame)
  "Sync hollow/solid terminal cursor and passthrough when Emacs window changes."
  (dolist (wb etaf-term--live-workbenches)
    (unless (etaf-term--workbench-closed-p wb)
      (etaf-term--update-pane-focus-flags wb)
      (when (and (etaf-term--wb-window-focused-p wb)
                 (null (etaf-term--workbench-passthrough-session wb))
                 (null (etaf-value (etaf-term--workbench-dialog-ref wb)))
                 (null (etaf-value (etaf-term--workbench-composer-open-ref wb))))
        (when-let* ((pane (etaf-term--active-pane wb))
                    ((memq (etaf-value (etaf-term--pane-mode-ref pane)) '(semi-char char)))
                    (buf (etaf-term--workbench-buffer wb))
                    ((buffer-live-p buf))
                    ((not (string-prefix-p "*ETAF Desktop*" (buffer-name buf)))))
          (etaf-term--sync-passthrough wb))))))

(add-hook 'window-selection-change-functions #'etaf-term--on-window-selection-change)

;; ---- Runtime, mode-line, passthrough and geometry synchronization ----

(defun etaf-term--wb-runtime (wb)
  "Return the live mounted ETAF Runtime for WB, or nil."
  (or (let ((rt (etaf-term--workbench-runtime wb)))
        (and rt (etaf-runtime-mounted-p rt) rt))
      (let* ((buf (etaf-term--workbench-buffer wb))
             (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
        (when (and rt (etaf-runtime-mounted-p rt))
          (setf (etaf-term--workbench-runtime wb) rt)
          rt))))

(defun etaf-term--update-mode-line (wb)
  "Show active input mode for WB in Emacs's native `mode-line-process'."
  (when-let* ((buf (etaf-term--workbench-buffer wb))
              ((buffer-live-p buf))
              (pane (etaf-term--active-pane wb)))
    (let ((mode (etaf-value (etaf-term--pane-mode-ref pane))))
      (with-current-buffer buf
        (setq-local mode-line-process
                    (pcase mode
                      ('char " [CHAR]")
                      ('nav " [COPY]")
                      ('composer " [IME]")
                      (_ nil)))
        (force-mode-line-update)))))

(defun etaf-term--end-passthrough (wb)
  "End any active key passthrough session on WB."
  (when-let* ((sess (etaf-term--workbench-passthrough-session wb)))
    (setf (etaf-term--workbench-passthrough-session wb) nil)
    (etaf-passthrough-end sess)))

(defun etaf-term--sync-passthrough (wb)
  "Synchronize WB's Ebox/ETAF raw key passthrough session with active mode."
  (when (and wb (not (etaf-term--workbench-closed-p wb)))
    (etaf-term--end-passthrough wb)
    (etaf-term--update-mode-line wb)
    (let* ((pane (etaf-term--active-pane wb))
           (mode (and pane (etaf-value (etaf-term--pane-mode-ref pane))))
           (dlg (etaf-value (etaf-term--workbench-dialog-ref wb)))
           (comp (etaf-value (etaf-term--workbench-composer-open-ref wb)))
           (rt (etaf-term--wb-runtime wb)))
      (when (and rt pane (null dlg) (null comp)
                 (memq mode '(semi-char char))
                 (etaf-host-ref-live-p rt 'active-term-surface))
        (when-let* ((buf (etaf-term--workbench-buffer wb))
                    ((buffer-live-p buf)))
          (with-current-buffer buf
            (setq-local cursor-type nil)))
        (when (not (etaf-passthrough-active-p rt))
          (let ((km (etaf-term--build-passthrough-keymap
                     (lambda () (etaf-term--active-pane wb))
                     mode
                     (lambda (next-mode) (etaf-term--set-mode wb next-mode))
                     (lambda (key &rest args)
                       (apply #'etaf-term--call-action wb key args)))))
            (condition-case nil
                (setf (etaf-term--workbench-passthrough-session wb)
                      (etaf-passthrough-begin
                       rt 'active-term-surface
                       :keymap km
                       :on-leave (lambda ()
                                   (unless (etaf-term--workbench-closed-p wb)
                                     (etaf-term--set-mode wb 'nav)))))
              (etaf-event-error nil))))))))

(defun etaf-term--resize-visible-panes (wb)
  "Resize every visible pane in WB to match its exact computed layout grid."
  (when (and wb (not (etaf-term--workbench-closed-p wb)))
    (let* ((layout (etaf-term--compute-layout wb))
           (cm (or (etaf-value (etaf-term--workbench-cell-metrics-ref wb)) '(9 . 18)))
           (cw (car cm))
           (ch (cdr cm)))
      (dolist (spec (plist-get layout :pane-specs))
        (let ((pane (plist-get spec :pane))
              (cols (plist-get spec :cols))
              (rows (plist-get spec :term-rows)))
          (etaf-term--pane-resize pane cols rows cw ch))))))

(defun etaf-term--fit-window (wb win)
  "Measure display window WIN and fit WB's viewport and visible PTY panes.
Prefers ETAF's committed `etaf-runtime-viewport' and `etaf-display-metrics' as
the single source of truth so PTY columns never exceed Ebox's canvas width."
  (when (and wb (not (etaf-term--workbench-closed-p wb)))
    (let* ((rt (etaf-term--wb-runtime wb))
           (mounted (and rt (etaf-runtime-mounted-p rt) (buffer-live-p (etaf-runtime-buffer rt))))
           (metrics (and mounted (etaf-display-metrics rt)))
           (rt-vp (and mounted (etaf-runtime-viewport rt)))
           (graphic-p (and (window-live-p win) (plist-get (etaf-display-capabilities (window-frame win)) :graphic)))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (and graphic-p (window-font-width win))
                          9)))
           (ch (max 1 (or (plist-get metrics :line-height)
                          (and graphic-p (with-selected-window win (default-line-height)))
                          18)))
           (cols (cond
                  ((and (consp rt-vp) (numberp (car rt-vp)) (> (car rt-vp) 0))
                   (max 20 (/ (car rt-vp) cw)))
                  (graphic-p
                   (let* ((right-fringe (or (nth 1 (window-fringes win)) 0))
                          (avail (if (zerop right-fringe)
                                     (- (window-body-width win t) cw 1)
                                   (window-body-width win t))))
                     (max 20 (/ (max 1 avail) cw))))
                  ((window-live-p win) (max 20 (max 1 (1- (window-body-width win)))))
                  (t 100)))
           (rows (cond
                  ((and (consp rt-vp) (numberp (cdr rt-vp)) (> (cdr rt-vp) 0))
                   (max 6 (cdr rt-vp)))
                  (graphic-p (max 6 (/ (window-body-height win t) ch)))
                  ((window-live-p win) (max 6 (window-body-height win)))
                  (t 30))))
      (etaf-call-with-batch
       (lambda ()
         (etaf-set-value (etaf-term--workbench-cell-metrics-ref wb) (cons cw ch))
         (etaf-set-value (etaf-term--workbench-viewport-ref wb) (cons cols rows))))
      (etaf-term--resize-visible-panes wb))))

(defun etaf-term--palette-fn (wb)
  "Return a zero-argument palette resolver following WB's appearance override."
  (lambda ()
    (etaf-term--palette (etaf-value (etaf-term--workbench-appearance-ref wb)))))

(defun etaf-term--focus-wb (wb)
  "Bring WB's buffer to the front when live."
  (let ((buf (etaf-term--workbench-buffer wb)))
    (when (buffer-live-p buf)
      (pop-to-buffer buf))))

(defun etaf-term--sync-default-directory (wb)
  "Sync WB's standalone buffer `default-directory' from active pane's OSC 7 CWD."
  (when (and wb (not (etaf-term--workbench-closed-p wb))
             (not (etaf-term--workbench-embedded-p wb)))
    (when-let* ((buf (etaf-term--workbench-buffer wb))
                ((buffer-live-p buf))
                (pane (etaf-term--active-pane wb))
                (dir (etaf-value (etaf-term--pane-pwd-ref pane)))
                ((and (stringp dir) (file-directory-p dir))))
      (with-current-buffer buf
        (setq-local default-directory (file-name-as-directory dir))))))

(defun etaf-term--sync-copy-cursor (wb)
  "Show visible Emacs cursor at VT cursor position in Copy Mode; hide otherwise."
  (when (and wb (not (etaf-term--workbench-closed-p wb)))
    (when-let* ((buf (etaf-term--workbench-buffer wb))
                ((buffer-live-p buf))
                (pane (etaf-term--active-pane wb)))
      (let ((mode (etaf-value (etaf-term--pane-mode-ref pane))))
        (with-current-buffer buf
          (if (eq mode 'nav)
              (let* ((layout (etaf-term--compute-layout wb))
                     (show-tabs (plist-get layout :show-tabs))
                     (split-dir (plist-get layout :split-dir))
                     (specs (plist-get layout :pane-specs))
                     (second-p (and (= (length specs) 2)
                                    (eq pane (plist-get (nth 1 specs) :pane))))
                     (alive (etaf-value (etaf-term--pane-alive-ref pane)))
                     (cur (etaf-value (etaf-term--pane-cursor-ref pane)))
                     (base-line (+ 1
                                   (if show-tabs 1 0)
                                   (if (and second-p (eq split-dir 'vertical))
                                       (or (plist-get (nth 0 specs) :body-rows) 0)
                                     0)
                                   (if alive 0 1)))
                     (base-col (if (and second-p (eq split-dir 'horizontal))
                                   (1+ (or (plist-get (nth 0 specs) :cols) 0))
                                 0))
                     (target-line (+ base-line (or (plist-get cur :y) 0)))
                     (target-col (+ base-col (or (plist-get cur :x) 0))))
                (setq-local cursor-type 'box)
                (goto-char (point-min))
                (forward-line (max 0 (1- target-line)))
                (move-to-column (max 0 target-col))
                (when-let* ((win (get-buffer-window buf t)))
                  (set-window-point win (point))))
            (setq-local cursor-type nil)
            (when mark-active
              (deactivate-mark))))))))

(defun etaf-term--handle-pane-exit (wb pane exit-code)
  "Apply exit policy when PANE's shell process exits with EXIT-CODE."
  (unless (or (etaf-term--workbench-closed-p wb)
              (etaf-term--pane-closed-p pane))
    (let* ((all-panes (etaf-term--all-panes wb))
           (multi-p (> (length all-panes) 1))
           (buf (etaf-term--workbench-buffer wb))
           (owns-buf (and (buffer-live-p buf)
                          (eq (etaf-app-state buf) wb)))
           (should-kill
            (or multi-p
                (and owns-buf
                     (or (eq etaf-term-kill-buffer-on-exit t)
                         (and (eq etaf-term-kill-buffer-on-exit 'zero-only)
                              (eql exit-code 0)))))))
      (if should-kill
          (etaf-term--close-pane wb pane)
        ;; Keeping pane open with exit banner: release passthrough so buttons respond.
        (when (eq pane (etaf-term--active-pane wb))
          (etaf-term--end-passthrough wb)
          (etaf-term--update-mode-line wb))))))

(cl-defun etaf-term--make-pane (wb &key cwd program args name cols rows)
  "Create a live pane attached to WB with bridged activity and history events."
  (let* ((layout (etaf-term--compute-layout wb))
         (spec (car (plist-get layout :pane-specs)))
         (c (or cols (and spec (plist-get spec :cols)) 80))
         (r (or rows (and spec (plist-get spec :term-rows)) 24))
         (pane nil))
    (setq pane
          (etaf-term--pane-create
           :name name
           :cols c :rows r
           :cwd (or cwd default-directory)
           :program program
           :args args
           :headless (etaf-term--workbench-headless-p wb)
           :palette-fn (etaf-term--palette-fn wb)
           :on-open-link #'etaf-term--bridge-open-link
           :on-event
           (lambda (p ev payload)
             (etaf-term--bridge-on-pane-event
              p ev payload
              :runtime (etaf-term--wb-runtime wb)
              :on-focus (lambda () (etaf-term--focus-wb wb)))
             (when (eq ev 'exited)
               (run-at-time 0 nil
                            (lambda ()
                              (etaf-term--handle-pane-exit wb p payload)))))))
    ;; Sync Emacs `default-directory' when shell reports OSC 7 CWD changes.
    (etaf-watch (etaf-term--pane-pwd-ref pane)
                (lambda (_new _old)
                  (when (and (not (etaf-term--workbench-closed-p wb))
                             (eq pane (etaf-term--active-pane wb)))
                    (etaf-term--sync-default-directory wb))))
    ;; Auto-close Composer when a TUI enters Alternate Screen.
    (etaf-watch (etaf-term--pane-alt-screen-ref pane)
                (lambda (alt-p _old)
                  (unless (etaf-term--workbench-closed-p wb)
                    (when (and alt-p (etaf-value (etaf-term--workbench-composer-open-ref wb)))
                      (etaf-set-value (etaf-term--workbench-composer-open-ref wb) nil)
                      (when (eq (etaf-value (etaf-term--pane-mode-ref pane)) 'composer)
                        (etaf-set-value (etaf-term--pane-mode-ref pane) 'semi-char)))
                    (etaf-term--resize-visible-panes wb)
                    (etaf-term--sync-passthrough wb))))
    pane))

;; ---- Internal state transitions ----

(defun etaf-term--set-mode (wb mode)
  "Set active pane's input MODE (`semi-char', `char', `nav', or `composer') on WB."
  (when-let* ((pane (etaf-term--active-pane wb)))
    (unless (memq mode '(semi-char char nav composer))
      (user-error "Unknown etaf-term mode: %S" mode))
    (cond
     ((eq mode 'composer)
      (if (etaf-value (etaf-term--pane-alt-screen-ref pane))
          (message "全屏 TUI 中不支持打开底部多行输入")
        (etaf-term--end-passthrough wb)
        (etaf-call-with-batch
         (lambda ()
           (etaf-set-value (etaf-term--workbench-dialog-ref wb) nil)
           (etaf-set-value (etaf-term--workbench-composer-open-ref wb) t)
           (etaf-set-value (etaf-term--pane-mode-ref pane) 'composer)))
        (etaf-term--update-mode-line wb)
        (etaf-term--sync-copy-cursor wb)
        (etaf-term--resize-visible-panes wb)
        (when-let* ((rt (etaf-term--wb-runtime wb)))
          (etaf-next-tick
           (lambda ()
             (when (and (not (etaf-term--workbench-closed-p wb)) (etaf-host-ref-live-p rt 'composer-input))
               (etaf-text-input-begin rt 'composer-input)))))))
     (t
      (let ((was-comp (etaf-value (etaf-term--workbench-composer-open-ref wb))))
        (when was-comp (etaf-text-input-end 'blur))
        (etaf-call-with-batch
         (lambda ()
           (when was-comp
             (etaf-set-value (etaf-term--workbench-composer-open-ref wb) nil))
           (etaf-set-value (etaf-term--pane-mode-ref pane) mode)))
        (etaf-term--update-mode-line wb)
        (when was-comp
          (etaf-term--resize-visible-panes wb))
        (if (memq mode '(semi-char char))
            (progn
              (etaf-term--sync-copy-cursor wb)
              (etaf-next-tick
               (lambda () (etaf-term--sync-passthrough wb))))
          (etaf-term--end-passthrough wb)
          (etaf-term--sync-copy-cursor wb)
          (when was-comp
            (etaf-next-tick
             (lambda () (etaf-term--sync-copy-cursor wb))))))))))

(defun etaf-term--update-pane-focus-flags (wb)
  "Synchronize `:focused-p' flags on all panes of WB and repaint cursors."
  (let ((active (etaf-term--active-pane wb))
        (win-focused (etaf-term--wb-window-focused-p wb)))
    (dolist (p (etaf-term--all-panes wb))
      (let ((want (and win-focused (eq p active))))
        (unless (eq (etaf-term--pane-focused-p p) want)
          (setf (etaf-term--pane-focused-p p) want)
          (etaf-term--pane-recolor-all p))))))

(defun etaf-term--select-tab (wb tab)
  "Switch WB to TAB and synchronize layout, CWD and passthrough."
  (when (and wb tab (memq tab (etaf-value (etaf-term--workbench-tabs-ref wb))))
    (etaf-set-value (etaf-term--workbench-active-tab-ref wb) tab)
    (etaf-term--update-pane-focus-flags wb)
    (etaf-term--sync-default-directory wb)
    (etaf-term--resize-visible-panes wb)
    (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb)))))

(defun etaf-term--select-pane (wb tab pane)
  "Activate PANE inside TAB of WB."
  (when (and wb tab pane)
    (etaf-call-with-batch
     (lambda ()
       (etaf-set-value (etaf-term--workbench-active-tab-ref wb) tab)
       (etaf-set-value (etaf-term--tab-active-pane-ref tab) pane)))
    (etaf-term--update-pane-focus-flags wb)
    (etaf-term--sync-default-directory wb)
    (etaf-term--resize-visible-panes wb)
    (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb)))))

(defun etaf-term--other-pane (wb)
  "Focus the other split pane in WB's active tab."
  (when-let* ((tab (etaf-term--active-tab wb)))
    (let* ((panes (etaf-value (etaf-term--tab-panes-ref tab)))
           (cur (etaf-value (etaf-term--tab-active-pane-ref tab)))
           (other (cl-find-if (lambda (p) (not (eq p cur))) panes)))
      (when other
        (etaf-term--select-pane wb tab other)))))

(defun etaf-term--close-pane (wb &optional target-pane)
  "Close TARGET-PANE (default active pane) in WB, removing empty tabs cleanly."
  (let* ((pane (or target-pane (etaf-term--active-pane wb)))
         (tabs (and wb (etaf-value (etaf-term--workbench-tabs-ref wb))))
         (tab (and pane
                   (cl-find-if (lambda (tb)
                                 (memq pane (etaf-value (etaf-term--tab-panes-ref tb))))
                               tabs))))
    (when (and tab pane)
      (let* ((panes (etaf-value (etaf-term--tab-panes-ref tab)))
             (rem-panes (delq pane (copy-sequence panes))))
        (etaf-term--bridge-clear-activity pane)
        (etaf-term--pane-close pane)
        (cond
         (rem-panes
          (etaf-call-with-batch
           (lambda ()
             (etaf-set-value (etaf-term--tab-panes-ref tab) rem-panes)
             (when (eq (etaf-value (etaf-term--tab-active-pane-ref tab)) pane)
               (etaf-set-value (etaf-term--tab-active-pane-ref tab) (car rem-panes)))
             (etaf-set-value (etaf-term--tab-split-dir-ref tab) nil)
             (etaf-set-value (etaf-term--tab-zoomed-ref tab) nil)))
          (etaf-term--update-pane-focus-flags wb)
          (etaf-term--sync-default-directory wb)
          (etaf-term--resize-visible-panes wb)
          (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb))))
         ((> (length tabs) 1)
          (let ((rem-tabs (delq tab (copy-sequence tabs))))
            (etaf-call-with-batch
             (lambda ()
               (etaf-set-value (etaf-term--workbench-tabs-ref wb) rem-tabs)
               (when (eq (etaf-value (etaf-term--workbench-active-tab-ref wb)) tab)
                 (etaf-set-value (etaf-term--workbench-active-tab-ref wb) (car rem-tabs)))))
            (etaf-term--update-pane-focus-flags wb)
            (etaf-term--sync-default-directory wb)
            (etaf-term--resize-visible-panes wb)
            (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb)))))
         (t
          (if-let* ((buf (etaf-term--workbench-buffer wb))
                    ((buffer-live-p buf))
                    ((eq (etaf-app-state buf) wb)))
              (etaf-app-close buf)
            (etaf-term-close-session wb))))))))

(defun etaf-term--restart-pane (wb &optional target-pane)
  "Replace exited TARGET-PANE (default active) with a fresh shell in its CWD."
  (let* ((pane (or target-pane (etaf-term--active-pane wb)))
         (tabs (and wb (etaf-value (etaf-term--workbench-tabs-ref wb))))
         (tab (and pane
                   (cl-find-if (lambda (tb)
                                 (memq pane (etaf-value (etaf-term--tab-panes-ref tb))))
                               tabs))))
    (when (and tab pane (not (etaf-term--workbench-closed-p wb)))
      (let* ((cwd (or (etaf-value (etaf-term--pane-pwd-ref pane)) default-directory))
             (nm (etaf-term--pane-name pane))
             (fresh (etaf-term--make-pane wb :cwd cwd :name nm))
             (panes (etaf-value (etaf-term--tab-panes-ref tab)))
             (next-panes (mapcar (lambda (p) (if (eq p pane) fresh p)) panes)))
        (etaf-term--bridge-clear-activity pane)
        (etaf-term--pane-close pane)
        (etaf-call-with-batch
         (lambda ()
           (etaf-set-value (etaf-term--tab-panes-ref tab) next-panes)
           (when (eq (etaf-value (etaf-term--tab-active-pane-ref tab)) pane)
             (etaf-set-value (etaf-term--tab-active-pane-ref tab) fresh))))
        (etaf-term--update-pane-focus-flags wb)
        (etaf-term--sync-default-directory wb)
        (etaf-term--resize-visible-panes wb)
        (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb)))
        fresh))))

(defun etaf-term--export-active (wb)
  "Export active terminal screen and scrollback into a regular Emacs buffer."
  (when-let* ((pane (etaf-term--active-pane wb)))
    (let ((buf (generate-new-buffer
                (format "*etaf-term: %s*" (etaf-term--pane-name pane)))))
      (with-current-buffer buf
        (insert (etaf-term--pane-plain-text pane))
        (goto-char (point-min)))
      (display-buffer buf)
      buf)))

(defun etaf-term--run-snippet (wb cmd)
  "Send command string CMD followed by carriage return to WB's active pane."
  (when (and wb (stringp cmd) (not (string-empty-p (string-trim cmd))))
    (when-let* ((pane (etaf-term--active-pane wb)))
      (etaf-term--send-bracketed-paste pane cmd)
      (etaf-term--pane-write pane "\r")
      (etaf-term--set-mode wb 'semi-char))))

(defun etaf-term--open-dialog (wb kind)
  "Open modal dialog KIND (`search', `history') or nil to close."
  (when wb
    (etaf-term--end-passthrough wb)
    (etaf-text-input-end 'blur)
    (etaf-call-with-batch
     (lambda ()
       (etaf-set-value (etaf-term--workbench-dialog-query-ref wb) "")
       (etaf-set-value (etaf-term--workbench-dialog-ref wb) kind)))
    (if kind
        (when-let* ((rt (etaf-term--wb-runtime wb)))
          (etaf-next-tick
           (lambda ()
             (when (and (not (etaf-term--workbench-closed-p wb)) (etaf-host-ref-live-p rt 'dialog-input))
               (etaf-text-input-begin rt 'dialog-input)))))
      (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb))))))

(defun etaf-term--build-actions (wb)
  "Return the action callback plist wired into WB's views and passthrough map."
  (list
   :on-mounted
   (lambda (rt)
     (when (and rt (not (etaf-term--workbench-closed-p wb)))
       (let ((buf (etaf-runtime-buffer rt)))
         (setf (etaf-term--workbench-runtime wb) rt
               (etaf-term--workbench-buffer wb) buf)
         (when (and (etaf-term--workbench-embedded-p wb)
                    (buffer-live-p buf))
           (when-let* ((win (get-buffer-window buf t))
                       ((window-live-p win))
                       ((plist-get (etaf-display-capabilities (window-frame win)) :graphic)))
             (let ((cw (max 1 (or (window-font-width win) 9)))
                   (ch (max 1 (or (with-selected-window win (default-line-height)) 18))))
               (etaf-set-value (etaf-term--workbench-cell-metrics-ref wb) (cons cw ch)))))
         (etaf-term--sync-default-directory wb)
         (etaf-term--update-pane-focus-flags wb)
         (when (and (buffer-live-p buf)
                    (not (string-prefix-p "*ETAF Desktop*" (buffer-name buf))))
           (etaf-next-tick (lambda () (etaf-term--sync-passthrough wb)))))))
   :on-unmounted
   (lambda (rt)
     (when wb
       (etaf-term--end-passthrough wb)
       (when (eq (etaf-term--workbench-runtime wb) rt)
         (setf (etaf-term--workbench-runtime wb) nil))))
   :select-tab (lambda (tab) (etaf-term--select-tab wb tab))
   :activate-surface (lambda (pane)
                       (when-let* ((tab (etaf-term--active-tab wb)))
                         (etaf-term--select-pane wb tab pane))
                       (when (eq (etaf-value (etaf-term--pane-mode-ref pane)) 'nav)
                         (etaf-term--set-mode wb 'semi-char)))
   :scroll-pane (lambda (pane off)
                  (etaf-term--handle-wheel pane (if (< off 0) 'up 'down)
                                           (etaf-term--wb-runtime wb)))
   :jump-prompt (lambda (delta)
                  (when-let* ((pane (etaf-term--active-pane wb)))
                    (etaf-term--pane-scroll pane 'prompt delta)))
   :new-tab (lambda () (etaf-term-new-tab wb))
   :split (lambda (dir) (etaf-term-split wb dir))
   :other-pane (lambda () (etaf-term--other-pane wb))
   :close-pane (lambda (&optional pane) (etaf-term--close-pane wb pane))
   :restart-pane (lambda (&optional pane) (etaf-term--restart-pane wb pane))
   :toggle-zoom (lambda () (etaf-term-toggle-zoom wb))
   :open-dialog (lambda (kind) (etaf-term--open-dialog wb kind))
   :close-dialog (lambda () (etaf-term--open-dialog wb nil))
   :close-composer (lambda () (etaf-term--set-mode wb 'semi-char))
   :submit-composer (lambda (pane txt)
                      (etaf-set-value (etaf-term--workbench-composer-text-ref wb) "")
                      (when (and pane (stringp txt) (not (string-empty-p (string-trim txt))))
                        (etaf-term--send-bracketed-paste pane txt)
                        (etaf-term--pane-write pane "\r"))
                      (etaf-term--set-mode wb 'semi-char))
   :run-snippet (lambda (cmd) (etaf-term--run-snippet wb cmd))
   :sync-embedded-viewport (lambda (cols rows)
                             (etaf-set-value (etaf-term--workbench-viewport-ref wb)
                                             (cons cols rows))
                             (etaf-term--resize-visible-panes wb))))

(defun etaf-term--key (action fallback)
  "Look up user key string for ACTION in `etaf-term-keys', else FALLBACK."
  (or (cdr (assq action etaf-term-keys)) fallback))

(defun etaf-term--root-keys (wb &optional quit)
  "Return ETAF `:keys' list for WB (active in copy/nav mode)."
  (let ((tab-keys
         (cl-loop for n from 1 to 9
                  collect (let ((idx (1- n)))
                            (list (number-to-string n)
                                  (lambda ()
                                    (let ((tabs (etaf-value (etaf-term--workbench-tabs-ref wb))))
                                      (when (< idx (length tabs))
                                        (etaf-term--select-tab wb (nth idx tabs)))))
                                  (format "切到标签 %d" n)))))
        (motion-keys
         (unless (eq etaf-direction-scheme 'vim)
           (list
            (list "j" (lambda () (forward-line 1)) "向下移动光标")
            (list "k" (lambda () (forward-line -1)) "向上移动光标")
            (list "h" (lambda () (unless (bobp) (backward-char 1))) "向左移动光标")
            (list "l" (lambda () (unless (eobp) (forward-char 1))) "向右移动光标")))))
    (append
     motion-keys
     (list
      (list "0" (lambda () (beginning-of-line)) "行首")
      (list "$" (lambda () (end-of-line)) "行尾")
      (list "v"
            (lambda ()
              (if (use-region-p)
                  (deactivate-mark)
                (set-mark (point))
                (activate-mark)))
            "开始/取消选中区域")
      (list "w"
            (lambda ()
              (if (use-region-p)
                  (let ((txt (buffer-substring-no-properties (region-beginning) (region-end))))
                    (kill-new txt)
                    (deactivate-mark)
                    (message "已复制选中文本（%d 字符）" (length txt)))
                (let ((txt (string-trim
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position)))))
                  (kill-new txt)
                  (message "已复制当前行（%d 字符）" (length txt)))))
            "复制选区或当前行")
      (list (etaf-term--key 'enter-input "i")
            (lambda () (etaf-term--set-mode wb 'semi-char))
            "返回终端输入")
      (list "C-c C-t"
            (lambda () (etaf-term--set-mode wb 'semi-char))
            "返回终端输入")
      (list "RET"
            (lambda () (etaf-term--set-mode wb 'semi-char))
            "返回终端输入")
      (list (etaf-term--key 'enter-char "C-c C-k")
            (lambda () (etaf-term--set-mode wb 'char))
            "全透传模式 (CHAR)")
      (list (etaf-term--key 'toggle-composer "C-c C-i")
            (lambda ()
              (if (etaf-value (etaf-term--workbench-composer-open-ref wb))
                  (etaf-term--set-mode wb 'semi-char)
                (etaf-term--set-mode wb 'composer)))
            "多行输入 (IME)")
      (list (etaf-term--key 'new-tab "t")
            (lambda () (etaf-term-new-tab wb))
            "新建标签页")
      (list (etaf-term--key 'close-pane "x")
            (lambda () (etaf-term--close-pane wb))
            "关闭当前窗格")
      (list (etaf-term--key 'split-horizontal "|")
            (lambda () (etaf-term-split wb 'horizontal))
            "左右分屏")
      (list (etaf-term--key 'split-vertical "-")
            (lambda () (etaf-term-split wb 'vertical))
            "上下分屏")
      (list (etaf-term--key 'other-pane "o")
            (lambda () (etaf-term--other-pane wb))
            "切换窗格")
      (list (etaf-term--key 'toggle-zoom "z")
            (lambda () (etaf-term-toggle-zoom wb))
            "放大/还原当前窗格")
      (list (etaf-term--key 'copy-screen "y")
            (lambda ()
              (when-let* ((p (etaf-term--active-pane wb)))
                (let ((txt (etaf-term--pane-plain-text p)))
                  (kill-new txt)
                  (message "已复制终端文本（%d 字符）" (length txt)))))
            "复制屏幕与历史文本")
      (list (etaf-term--key 'export-output "E")
            (lambda () (etaf-term--export-active wb))
            "导出输出到 Emacs buffer")
      (list (etaf-term--key 'search "/")
            (lambda () (etaf-term--open-dialog wb 'search))
            "搜索屏幕输出")
      (list (etaf-term--key 'history "r")
            (lambda () (etaf-term--open-dialog wb 'history))
            "搜索 SQLite 命令历史")
      (list (etaf-term--key 'prev-prompt "p")
            (lambda ()
              (when-let* ((p (etaf-term--active-pane wb)))
                (etaf-term--pane-scroll p 'prompt -1)))
            "跳到上一条命令提示符")
      (list (etaf-term--key 'next-prompt "n")
            (lambda ()
              (when-let* ((p (etaf-term--active-pane wb)))
                (etaf-term--pane-scroll p 'prompt 1)))
            "跳到下一条命令提示符")
      (list (etaf-term--key 'scroll-up "M-v")
            (lambda ()
              (when-let* ((p (etaf-term--active-pane wb)))
                (etaf-term--pane-scroll p 'delta (- (max 4 (/ (etaf-term--pane-rows p) 2))))))
            "向上翻页")
      (list (etaf-term--key 'scroll-down "C-v")
            (lambda ()
              (when-let* ((p (etaf-term--active-pane wb)))
                (etaf-term--pane-scroll p 'delta (max 4 (/ (etaf-term--pane-rows p) 2)))))
            "向下翻页")
      (list (etaf-term--key 'scroll-bottom "G")
            (lambda ()
              (when-let* ((p (etaf-term--active-pane wb)))
                (etaf-term--pane-scroll p 'bottom)))
            "回到底部"))
     tab-keys
     (when quit
       (list (list (etaf-term--key 'quit "q")
                   (lambda () (etaf-term--set-mode wb 'semi-char))
                   "退出复制模式并返回输入"))))))

;; ---- Public Session & Host APIs ----

;;;###autoload
(cl-defun etaf-term-create (&key cwd program args name (cols 100) (rows 30) headless embedded)
  "Create a new `etaf-term' session backed by `libghostty-vt'.
Callable with zero arguments (used by `etaf-desktop' and `etaf-posframe')."
  (let* ((id (format "wb-%d" (cl-incf etaf-term--wb-seq)))
         (wb (etaf-term--workbench-make
              :id id
              :tabs-ref (etaf-ref nil :name (intern (format "etaf-term-%s-tabs" id)))
              :active-tab-ref (etaf-ref nil :name (intern (format "etaf-term-%s-atab" id)))
              :appearance-ref (etaf-ref 'auto :name (intern (format "etaf-term-%s-app" id)))
              :composer-open-ref (etaf-ref nil :name (intern (format "etaf-term-%s-comp" id)))
              :composer-text-ref (etaf-ref "" :name (intern (format "etaf-term-%s-ctxt" id)))
              :dialog-ref (etaf-ref nil :name (intern (format "etaf-term-%s-dlg" id)))
              :dialog-query-ref (etaf-ref "" :name (intern (format "etaf-term-%s-dq" id)))
              :viewport-ref (etaf-ref (cons cols rows) :name (intern (format "etaf-term-%s-vp" id)))
              :cell-metrics-ref (etaf-ref '(9 . 18) :name (intern (format "etaf-term-%s-cm" id)))
              :embedded-p (and embedded t)
              :headless-p (and headless t))))
    (setf (etaf-term--workbench-actions wb) (etaf-term--build-actions wb))
    (let* ((pane (etaf-term--make-pane wb :cwd cwd :program program :args args :name name
                                       :cols (max 16 cols) :rows (max 6 rows)))
           (tid (format "tab-%d" (cl-incf etaf-term--tab-seq)))
           (tab (etaf-term--tab-make
                 :id tid
                 :panes-ref (etaf-ref (list pane) :name (intern (format "etaf-term-%s-panes" tid)))
                 :active-pane-ref (etaf-ref pane :name (intern (format "etaf-term-%s-ap" tid)))
                 :split-dir-ref (etaf-ref nil :name (intern (format "etaf-term-%s-sd" tid)))
                 :zoomed-ref (etaf-ref nil :name (intern (format "etaf-term-%s-zm" tid))))))
      (etaf-set-value (etaf-term--workbench-tabs-ref wb) (list tab))
      (etaf-set-value (etaf-term--workbench-active-tab-ref wb) tab)
      (etaf-term--resize-visible-panes wb))
    (push wb etaf-term--live-workbenches)
    wb))

;;;###autoload
(defun etaf-term-view (&optional session quit)
  "Return mountable ETAF View for terminal SESSION.
When SESSION is nil, creates a new embedded session automatically.  Leave QUIT
nil when embedding in `etaf-desktop' or `etaf-posframe'."
  (let ((wb (or session (etaf-term-create :embedded t))))
    (unless quit
      (setf (etaf-term--workbench-embedded-p wb) t))
    (etaf-view
     (etaf-term--root :wb wb :keys (etaf-term--root-keys wb quit)))))

;;;###autoload
(defun etaf-term-close-session (session)
  "Close terminal SESSION, terminating all PTYs, timers, sockets and activities."
  (when (and (etaf-term--workbench-p session)
             (not (etaf-term--workbench-closed-p session)))
    (setf (etaf-term--workbench-closed-p session) t)
    (setq etaf-term--live-workbenches (delq session etaf-term--live-workbenches))
    (etaf-term--end-passthrough session)
    (dolist (p (etaf-term--all-panes session))
      (etaf-term--bridge-clear-activity p)
      (etaf-term--pane-close p))
    t))

;;;###autoload
(defun etaf-term-open (&optional dir name)
  "Open a native-feel ETAF terminal in DIR (default `default-directory').
Reuses the active buffer when already open."
  (interactive)
  (let ((buf-name (or name etaf-term--buffer-name)))
    (if-let* ((existing (etaf-app-buffer buf-name)))
        (progn
          (pop-to-buffer existing)
          (when-let* ((wb (etaf-app-state existing)))
            (etaf-term--sync-passthrough wb))
          existing)
      (let* ((wb (etaf-term-create :cwd (or dir default-directory)))
             (view (etaf-term-view wb t))
             (meta (list :app 'etaf-term
                         :kind 'terminal
                         :title (etaf-computed
                                 (lambda ()
                                   (if-let* ((p (etaf-term--active-pane wb)))
                                       (format "Terminal · %s" (etaf-term--pane-name p))
                                     "Terminal")))
                         :uri (etaf-computed
                               (lambda ()
                                 (if-let* ((p (etaf-term--active-pane wb)))
                                     (format "etaf-term://%s%s"
                                             (etaf-term--pane-host-label p)
                                             (or (etaf-value (etaf-term--pane-pwd-ref p)) "/"))
                                   "etaf-term://local/")))))
             (buf (etaf-app-open
                   buf-name view
                   :app 'etaf-term
                   :state wb
                   :cursor nil
                   :mode-line t
                   :meta meta
                   :background (lambda ()
                                 (plist-get (etaf-term--palette
                                             (etaf-value (etaf-term--workbench-appearance-ref wb)))
                                            :term-bg))
                   :foreground (lambda ()
                                 (plist-get (etaf-term--palette
                                             (etaf-value (etaf-term--workbench-appearance-ref wb)))
                                            :term-fg))
                   :on-fit (lambda (win) (etaf-term--fit-window wb win))
                   :on-close (lambda () (etaf-term-close-session wb)))))
        (setf (etaf-term--workbench-buffer wb) buf
              (etaf-term--workbench-runtime wb) (etaf-runtime-for-buffer buf))
        (etaf-next-tick
         (lambda ()
           (when-let* ((win (and (buffer-live-p buf) (get-buffer-window buf t))))
             (etaf-term--fit-window wb win))
           (etaf-term--sync-passthrough wb)))
        buf))))

;;;###autoload
(defun etaf-term-project ()
  "Open `etaf-term' rooted at the current project's root directory."
  (interactive)
  (let* ((proj (project-current nil))
         (root (if proj (project-root proj) default-directory))
         (pname (file-name-nondirectory (directory-file-name root))))
    (etaf-term-open root (format "*ETAF Term: %s*" pname))))

;;;###autoload
(defun etaf-term-popup (&optional dir)
  "Toggle a quick bottom side-window terminal in DIR without disturbing layout."
  (interactive)
  (if-let* ((existing (etaf-app-buffer etaf-term--popup-buffer-name))
            (win (get-buffer-window existing)))
      (progn
        (delete-window win)
        nil)
    (if-let* ((existing (etaf-app-buffer etaf-term--popup-buffer-name)))
        (let ((win (display-buffer-in-side-window
                    existing '((side . bottom) (window-height . 0.34)))))
          (select-window win)
          (when-let* ((wb (etaf-app-state existing)))
            (etaf-term--fit-window wb win)
            (etaf-term--sync-passthrough wb))
          existing)
      (let* ((wb (etaf-term-create :cwd (or dir default-directory)))
             (view (etaf-term-view wb t))
             (buf (etaf-app-open
                   etaf-term--popup-buffer-name view
                   :app 'etaf-term
                   :state wb
                   :cursor nil
                   :mode-line t
                   :display (lambda (b)
                              (let ((w (display-buffer-in-side-window
                                        b '((side . bottom) (window-height . 0.34)))))
                                (select-window w)
                                w))
                   :background (lambda () (plist-get (etaf-term--palette 'auto) :term-bg))
                   :foreground (lambda () (plist-get (etaf-term--palette 'auto) :term-fg))
                   :on-fit (lambda (win) (etaf-term--fit-window wb win))
                   :on-close (lambda () (etaf-term-close-session wb)))))
        (setf (etaf-term--workbench-buffer wb) buf
              (etaf-term--workbench-runtime wb) (etaf-runtime-for-buffer buf))
        (etaf-next-tick
         (lambda ()
           (when-let* ((win (and (buffer-live-p buf) (get-buffer-window buf t))))
             (etaf-term--fit-window wb win))
           (etaf-term--sync-passthrough wb)))
        buf))))

;;;###autoload
(defun etaf-term-close (&optional buffer-or-name)
  "Close the `etaf-term' application in BUFFER-OR-NAME (default current or main)."
  (interactive)
  (let ((buf (or (and buffer-or-name (get-buffer buffer-or-name))
                 (and (etaf-term--workbench-p (etaf-app-state (current-buffer)))
                      (current-buffer))
                 (etaf-app-buffer etaf-term--buffer-name))))
    (when (buffer-live-p buf)
      (etaf-app-close buf))))

;;;###autoload
(defun etaf-term-doctor ()
  "Check native `libghostty-vt', shell hooks and `etaf-db' readiness.
Return a structured diagnostic plist and report a concise summary interactively."
  (interactive)
  (let* ((mod-support (fboundp 'module-load))
         (native-ok (etaf-term--native-available-p))
         (native-ver (when native-ok (etaf-term--native-version)))
         (root (etaf-term--package-root))
         (zsh-hook (and root (file-exists-p (expand-file-name "backends/shell-integration/zsh.zsh" root))))
         (bash-hook (and root (file-exists-p (expand-file-name "backends/shell-integration/bash.sh" root))))
         (fish-hook (and root (file-exists-p (expand-file-name "backends/shell-integration/fish.fish" root))))
         (sqlite-ok (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
         (report (list :module-support mod-support
                       :native-available native-ok
                       :libghostty-vt-version native-ver
                       :shell-integration (list :zsh zsh-hook :bash bash-hook :fish fish-hook)
                       :sqlite-available sqlite-ok
                       :db-file etaf-term-db-file)))
    (when (called-interactively-p 'interactive)
      (message "etaf-term doctor: %s | shell(zsh/bash/fish)=%s/%s/%s | sqlite=%s"
               (or native-ver "MISSING")
               (if zsh-hook "ok" "no")
               (if bash-hook "ok" "no")
               (if fish-hook "ok" "no")
               (if sqlite-ok "ok" "fallback")))
    report))

;; ---- Programmatic Control & Inspection APIs ----

;;;###autoload
(defun etaf-term-state (session)
  "Return public read-only state plist for terminal SESSION."
  (let* ((tab (etaf-term--active-tab session))
         (pane (etaf-term--active-pane session))
         (sz (and pane (etaf-value (etaf-term--pane-size-ref pane)))))
    (list :id (etaf-term--workbench-id session)
          :tabs (length (etaf-value (etaf-term--workbench-tabs-ref session)))
          :panes (if tab (length (etaf-value (etaf-term--tab-panes-ref tab))) 0)
          :split-dir (and tab (etaf-value (etaf-term--tab-split-dir-ref tab)))
          :zoomed (and tab (etaf-value (etaf-term--tab-zoomed-ref tab)))
          :active-pane-id (and pane (etaf-term--pane-id pane))
          :mode (and pane (etaf-value (etaf-term--pane-mode-ref pane)))
          :composer-open (etaf-value (etaf-term--workbench-composer-open-ref session))
          :dialog (etaf-value (etaf-term--workbench-dialog-ref session))
          :appearance (etaf-value (etaf-term--workbench-appearance-ref session))
          :alt-screen (and pane (etaf-value (etaf-term--pane-alt-screen-ref pane)))
          :status (and pane (etaf-value (etaf-term--pane-status-ref pane)))
          :progress (and pane (etaf-value (etaf-term--pane-progress-ref pane)))
          :cwd (and pane (etaf-value (etaf-term--pane-pwd-ref pane)))
          :cols (car sz)
          :rows (cdr sz)
          :alive (and pane (etaf-value (etaf-term--pane-alive-ref pane)))
          :closed (etaf-term--workbench-closed-p session))))

;;;###autoload
(defun etaf-term-send-text (session text)
  "Send UTF-8 string TEXT to SESSION's active terminal pane."
  (when-let* ((pane (etaf-term--active-pane session)))
    (etaf-term--pane-write pane text)))

;;;###autoload
(defun etaf-term-feed (session bytes)
  "Feed raw terminal output BYTES directly into SESSION's active pane."
  (when-let* ((pane (etaf-term--active-pane session)))
    (etaf-term--pane-feed pane bytes)))

;;;###autoload
(defun etaf-term-set-mode (session mode)
  "Switch SESSION's active pane input mode to MODE.
MODE is one of `semi-char', `char', `nav' or `composer'."
  (etaf-term--set-mode session mode)
  (and (etaf-term--active-pane session)
       (etaf-value (etaf-term--pane-mode-ref (etaf-term--active-pane session)))))

;;;###autoload
(defun etaf-term-screen-text (session)
  "Return plain UTF-8 text of SESSION's active pane screen and scrollback."
  (if-let* ((pane (etaf-term--active-pane session)))
      (etaf-term--pane-plain-text pane)
    ""))

;;;###autoload
(defun etaf-term-visible-lines (session)
  "Return list of currently rendered visible row strings for SESSION's active pane."
  (when-let* ((pane (etaf-term--active-pane session))
              (refs (etaf-term--pane-row-refs pane)))
    (cl-loop for r across refs
             for val = (etaf-value r)
             collect (if (listp val) (or (plist-get val :plain) "") (or val "")))))

;;;###autoload
(cl-defun etaf-term-new-tab (session &key cwd name)
  "Open and select a new terminal tab in SESSION."
  (let* ((active (etaf-term--active-pane session))
         (dir (or cwd (and active (etaf-value (etaf-term--pane-pwd-ref active))) default-directory))
         (pane (etaf-term--make-pane session :cwd dir :name name))
         (tid (format "tab-%d" (cl-incf etaf-term--tab-seq)))
         (tab (etaf-term--tab-make
               :id tid
               :panes-ref (etaf-ref (list pane) :name (intern (format "etaf-term-%s-panes" tid)))
               :active-pane-ref (etaf-ref pane :name (intern (format "etaf-term-%s-ap" tid)))
               :split-dir-ref (etaf-ref nil :name (intern (format "etaf-term-%s-sd" tid)))
               :zoomed-ref (etaf-ref nil :name (intern (format "etaf-term-%s-zm" tid))))))
    (etaf-call-with-batch
     (lambda ()
       (etaf-set-value (etaf-term--workbench-tabs-ref session)
                       (append (etaf-value (etaf-term--workbench-tabs-ref session)) (list tab)))
       (etaf-set-value (etaf-term--workbench-active-tab-ref session) tab)))
    (etaf-term--update-pane-focus-flags session)
    (etaf-term--resize-visible-panes session)
    (etaf-next-tick (lambda () (etaf-term--sync-passthrough session)))
    (etaf-term--pane-id pane)))

;;;###autoload
(defun etaf-term-split (session &optional direction)
  "Split SESSION's active tab along DIRECTION (`horizontal' or `vertical')."
  (when-let* ((tab (etaf-term--active-tab session)))
    (let* ((dir (if (eq direction 'vertical) 'vertical 'horizontal))
           (panes (etaf-value (etaf-term--tab-panes-ref tab))))
      (if (>= (length panes) 2)
          (progn
            (etaf-set-value (etaf-term--tab-split-dir-ref tab) dir)
            (etaf-set-value (etaf-term--tab-zoomed-ref tab) nil)
            (etaf-term--resize-visible-panes session)
            dir)
        (let* ((cur (etaf-term--active-pane session))
               (cwd (or (and cur (etaf-value (etaf-term--pane-pwd-ref cur))) default-directory))
               (p2 (etaf-term--make-pane session :cwd cwd)))
          (etaf-call-with-batch
           (lambda ()
             (etaf-set-value (etaf-term--tab-panes-ref tab) (append panes (list p2)))
             (etaf-set-value (etaf-term--tab-active-pane-ref tab) p2)
             (etaf-set-value (etaf-term--tab-split-dir-ref tab) dir)
             (etaf-set-value (etaf-term--tab-zoomed-ref tab) nil)))
          (etaf-term--update-pane-focus-flags session)
          (etaf-term--resize-visible-panes session)
          (etaf-next-tick (lambda () (etaf-term--sync-passthrough session)))
          (etaf-term--pane-id p2))))))

;;;###autoload
(defun etaf-term-toggle-zoom (session)
  "Toggle zoom on SESSION's active tab and return the new zoom state."
  (when-let* ((tab (etaf-term--active-tab session)))
    (let ((next (not (etaf-value (etaf-term--tab-zoomed-ref tab)))))
      (etaf-set-value (etaf-term--tab-zoomed-ref tab) next)
      (etaf-term--resize-visible-panes session)
      next)))

;;;###autoload
(defun etaf-term-open-dialog (session kind)
  "Open modal dialog KIND (`search', `history', or nil) on SESSION."
  (etaf-term--open-dialog session kind)
  (etaf-value (etaf-term--workbench-dialog-ref session)))

;;;###autoload
(defun etaf-term-search-history (&optional query limit)
  "Search persisted `etaf-db' command history by substring QUERY up to LIMIT."
  (etaf-term--store-search-commands query limit))

(provide 'etaf-term-app)
;;; etaf-term-app.el ends here
