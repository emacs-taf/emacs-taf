;;; etaf-web-app.el --- Interactive browser shell commands for etaf-web -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public browser commands (`etaf-web-open', `etaf-web-back', `etaf-web-forward',
;; `etaf-web-reload', `etaf-web-stop', `etaf-web-focus-address',
;; `etaf-web-goto-heading', `etaf-web-set-mode', `etaf-web-close',
;; `etaf-web-state') and keybindings for the `etaf-web' shell.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)
(require 'etaf-md)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-views)
(require 'etaf-web-nav)
(require 'etaf-web-session)

(defconst etaf-web--keys
  '(("RET"       etaf-web--activate-at-point "激活当前链接或控件")
    ("<return>"  etaf-web--activate-at-point "激活当前链接或控件")
    ("C-n"       etaf-web--cursor-next-line "光标下移")
    ("C-p"       etaf-web--cursor-previous-line "光标上移")
    ("C-f"       etaf-web--cursor-forward-char "光标右移")
    ("C-b"       etaf-web--cursor-backward-char "光标左移")
    ("C-a"       etaf-web--cursor-beginning-of-line "行首")
    ("C-e"       etaf-web--cursor-end-of-line "行尾")
    ("M-<"       etaf-web--beginning-of-page "页面顶部")
    ("<home>"    etaf-web--beginning-of-page "页面顶部")
    ("M->"       etaf-web--end-of-page "页面底部")
    ("<end>"     etaf-web--end-of-page "页面底部")
    ("W"         etaf-web--copy-url-at-point "复制链接或页面地址")
    ("M-<left>"  etaf-web-back "后退")
    ("B"         etaf-web-back "后退")
    ("M-<right>" etaf-web-forward "前进")
    ("F"         etaf-web-forward "前进")
    ("r"         etaf-web-reload "刷新页面")
    ("x"         etaf-web-stop "停止加载")
    ("g"         etaf-web-focus-address "编辑地址栏")
    ("C-l"       etaf-web-focus-address "编辑地址栏")
    ("m"         etaf-web-set-mode "切换渲染模式")
    ("o"         etaf-web-open-external "外部浏览器打开")
    ("C-v"       etaf-web-scroll-page-down "下一页")
    ("M-v"       etaf-web-scroll-page-up "上一页")
    ("<next>"    etaf-web-scroll-page-down "下一页")
    ("<prior>"   etaf-web-scroll-page-up "上一页")
    ("n"         etaf-web--next-heading "下一个标题")
    ("p"         etaf-web--previous-heading "上一个标题")
    ("C-c j"     etaf-web-goto-heading "选择标题")
    (:theme      etaf-web--cycle-theme "切换主题")
    ("["         etaf-web--narrower "缩窄阅读栏")
    ("]"         etaf-web--wider "加宽阅读栏")
    ("-"         etaf-web--narrower "缩窄阅读栏")
    ("+"         etaf-web--wider "加宽阅读栏")
    ("="         etaf-web--wider "加宽阅读栏")
    (:close      etaf-web-close "关闭页面"))
  "Root Host key bindings for an `etaf-web' browser buffer.")


;;; ---------------------------------------------------------------------------
;;; Public browser commands
;;; ---------------------------------------------------------------------------

(defun etaf-web--make-session (canonical)
  "Create initial browser session plist for CANONICAL URL."
  (let* ((host (car (etaf-web--url-parts canonical)))
         (session
          (list :app 'etaf-web
                :buffer nil
                :buffer-host host
                :url (etaf-ref canonical :name 'web-url)
                :title (etaf-ref host :name 'web-title)
                :phase (etaf-ref 'loading :name 'web-phase)
                :stage-label (etaf-ref "抓取中" :name 'web-stage)
                :progress-target 0.15
                :progress-display 0.08
                :cached (etaf-ref nil :name 'web-cached)
                :error-info (etaf-ref nil :name 'web-error)
                :page (etaf-ref nil :name 'web-page)
                :render-mode (etaf-ref 'auto :name 'web-render-mode)
                :md-session (etaf-ref nil :name 'web-md-session)
                :md-gen (etaf-ref 0 :name 'web-md-gen)
                :chrome-gen (etaf-ref 0 :name 'web-chrome-gen)
                :can-back (etaf-ref nil :name 'web-can-back)
                :can-forward (etaf-ref nil :name 'web-can-forward)
                :address-editing (etaf-ref nil :name 'web-address-editing)
                :address-draft (etaf-ref canonical :name 'web-address-draft)
                :viewport-width (etaf-ref 96 :name 'web-viewport-width)
                :viewport-height (etaf-ref 24 :name 'web-viewport-height)
                :viewport-px (etaf-ref nil :name 'web-viewport-px)
                :char-width (etaf-ref (car (etaf-web--cell-metrics)) :name 'web-char-width)
                :sidebar-width-px (etaf-ref nil :name 'web-sidebar-width-px)
                :docs-measure (etaf-ref 84 :name 'web-docs-measure)
                :theme-mode (etaf-ref 'auto :name 'web-theme-mode)
                :theme-rev (etaf-ref 0 :name 'web-theme-rev)
                :theme-hook nil
                :history nil
                :history-index -1
                :active-job nil
                :anim-timer nil
                :pre-edit-pos nil
                :heading-index nil
                :started-at (float-time)
                :generation 0)))
    (plist-put
     session :callbacks
     (list
      :back (lambda () (etaf-web--do-back session))
      :forward (lambda () (etaf-web--do-forward session))
      :reload (lambda () (etaf-web--do-reload session))
      :stop (lambda () (etaf-web--do-stop session))
      :open-external (lambda () (etaf-web--do-open-external session))
      :set-mode (lambda ()
                  (when-let* ((buf (plist-get session :buffer)))
                    (when (buffer-live-p buf)
                      (with-current-buffer buf
                        (call-interactively #'etaf-web-set-mode)))))
      :load-cached (lambda ()
                     (etaf-web--navigate session (etaf-value (plist-get session :url))
                                         :push nil :force nil))
      :focus-address (lambda () (etaf-web--do-focus-address session))
      :address-capf #'etaf-web--address-capf
      :address-submit (lambda (text)
                        (etaf-web--exit-address-editing session nil)
                        (let ((target (etaf-web--normalize-user-input text)))
                          (unless (string-empty-p target)
                            (condition-case err
                                (etaf-web--navigate session target :push t)
                              (etaf-web-error
                               (message "%s" (error-message-string err)))))))
      :address-cancel (lambda (_text) (etaf-web--exit-address-editing session t))
      :address-focus-return (lambda () (etaf-web--maybe-exit-address-editing session))
      :address-dismiss (lambda () (etaf-web--exit-address-editing session t))
      :direction (lambda (dir) (etaf-web--handle-direction session dir))))
    session))

(defun etaf-web--fit-session-window (session win)
  "Update reactive viewport refs on SESSION from window WIN."
  (let* ((live (window-live-p win))
         (w (if live (window-body-width win) 96))
         (h (if live (window-body-height win) 24))
         (cell-w (car (etaf-web--cell-metrics)))
         (px (if live (window-body-width win t) (* w cell-w)))
         (cw (if (and live (> w 0) (> px 0))
                 (/ (float px) w)
               (float cell-w))))
    (etaf-batch
      (etaf-set-value (plist-get session :viewport-width) w)
      (etaf-set-value (plist-get session :viewport-height) h)
      (etaf-set-value (plist-get session :viewport-px) px)
      (etaf-set-value (plist-get session :char-width) cw))))

(defun etaf-web--teardown-session (session)
  "Stop timers, remove theme hooks, cancel active jobs and dispose page."
  (etaf-web--stop-anim session)
  (when-let* ((thook (plist-get session :theme-hook)))
    (when (boundp 'enable-theme-functions)
      (remove-hook 'enable-theme-functions thook))
    (when (boundp 'disable-theme-functions)
      (remove-hook 'disable-theme-functions thook))
    (plist-put session :theme-hook nil))
  (when-let* ((job (plist-get session :active-job)))
    (etaf-web--cancel-job job)
    (plist-put session :active-job nil))
  (etaf-web--dispose-page-controller (etaf-value (plist-get session :page)))
  (plist-put session :buffer nil))

(defun etaf-web--attach-theme-hook (session)
  "Attach Emacs theme-change hooks to bump `:theme-rev' on SESSION."
  (let ((thook (lambda (_theme)
                 (let ((b (plist-get session :buffer)))
                   (when (buffer-live-p b)
                     (when-let* ((rev (plist-get session :theme-rev)))
                       (etaf-set-value rev (1+ (or (etaf-value rev) 0)))))))))
    (plist-put session :theme-hook thook)
    (when (boundp 'enable-theme-functions)
      (add-hook 'enable-theme-functions thook))
    (when (boundp 'disable-theme-functions)
      (add-hook 'disable-theme-functions thook))))

(defun etaf-web-open (source &optional other-window)
  "Open web page or local HTML file SOURCE in its own ETAF Web browser buffer.
SOURCE is either a local HTML file path (or `file://' URL) or an `http://' /
`https://' URL.  Returns the newly created browser buffer (`*Web: <host>*')
immediately while HTTP fetching, optional headless rendering, and background
image caching run asynchronously without blocking Emacs.
With OTHER-WINDOW non-nil, displays the buffer in another window.
Signals `etaf-web-error' synchronously on invalid SOURCE or unreadable local
HTML files; network and HTTP errors render inside the page's error card."
  (interactive
   (list (read-string "Web URL or HTML file: " nil nil (car etaf-web--url-history))
         current-prefix-arg))
  (let* ((normalized (etaf-web--normalize-user-input source))
         (validated (etaf-web--validate-source normalized))
         (canonical (plist-get validated :canonical))
         (buf-name (etaf-web--buffer-name-for-source canonical))
         (session (etaf-web--make-session canonical)))
    (when other-window
      (etaf-web--select-other-window))
    (let ((buffer
           (etaf-app-open
            buf-name
            (etaf-view (etaf-web--browser-app :session session :keys etaf-web--keys))
            :app 'etaf-web
            :state session
            :mode-line t
            :mount-options '(:text-selection t)
            :background (lambda ()
                          (let ((m (etaf-value (plist-get session :theme-mode))))
                            (unless (eq m 'auto)
                              (plist-get (etaf-web--palette m) :bg))))
            :on-fit (lambda (win) (etaf-web--fit-session-window session win))
            :on-close (lambda () (etaf-web--teardown-session session)))))
      (with-current-buffer buffer
        (setq-local etaf-cursor-follows-input-modality nil)
        (when (null cursor-type)
          (setq-local cursor-type (or (default-value 'cursor-type) t)))
        (setq-local filter-buffer-substring-function
                    #'etaf-web--filter-buffer-substring))
      (etaf-web--attach-theme-hook session)
      (plist-put session :buffer buffer)
      (etaf-web--navigate session normalized :push t)
      buffer)))

(defun etaf-web--do-back (session)
  "Navigate SESSION one step backward in its history stack, restoring scroll."
  (let ((idx (plist-get session :history-index))
        (hist (plist-get session :history)))
    (if (and (integerp idx) (> idx 0))
        (progn
          (etaf-web--save-scroll-position session)
          (let* ((prev-idx (1- idx))
                 (entry (nth prev-idx hist)))
            (plist-put session :history-index prev-idx)
            (etaf-web--navigate
             session (plist-get entry :url)
             :push nil :force nil
             :restore-scroll (cons (plist-get entry :scroll-offset)
                                   (plist-get entry :point)))))
      (message "已在历史起点"))))

(defun etaf-web--do-forward (session)
  "Navigate SESSION one step forward in its history stack, restoring scroll."
  (let ((idx (plist-get session :history-index))
        (hist (plist-get session :history)))
    (if (and (integerp idx) (< idx (1- (length hist))))
        (progn
          (etaf-web--save-scroll-position session)
          (let* ((next-idx (1+ idx))
                 (entry (nth next-idx hist)))
            (plist-put session :history-index next-idx)
            (etaf-web--navigate
             session (plist-get entry :url)
             :push nil :force nil
             :restore-scroll (cons (plist-get entry :scroll-offset)
                                   (plist-get entry :point)))))
      (message "已在历史终点"))))

(defun etaf-web--do-reload (session)
  "Re-fetch the current page of SESSION bypassing cache."
  (when-let* ((rev (plist-get session :theme-rev)))
    (etaf-set-value rev (1+ (or (etaf-value rev) 0))))
  (let* ((page (etaf-value (plist-get session :page)))
         (custom-reload (and (listp page) (plist-get page :on-reload)))
         (url (etaf-value (plist-get session :url))))
    (cond
     ((functionp custom-reload)
      (funcall custom-reload))
     ((and (stringp url) (not (string-empty-p url)))
      (etaf-web--navigate session url :push nil :force t)))))

(defun etaf-web--do-stop (session)
  "Cancel any in-flight page load in SESSION cleanly."
  (when-let* ((job (plist-get session :active-job)))
    (etaf-web--cancel-job job)
    (plist-put session :active-job nil))
  (plist-put session :generation (1+ (or (plist-get session :generation) 0)))
  (etaf-web--stop-anim session)
  (let ((prev-page (or (etaf-value (plist-get session :page))
                       (etaf-value (plist-get session :md-session)))))
    (etaf-batch
      (if prev-page
          (progn
            (etaf-set-value (plist-get session :stage-label) "已取消")
            (etaf-set-value (plist-get session :phase) 'ready))
        (etaf-set-value (plist-get session :error-info)
                  (list :kind 'cancelled
                        :message "加载已被用户取消"
                        :url (etaf-value (plist-get session :url))
                        :has-cache nil))
        (etaf-set-value (plist-get session :stage-label) "已取消")
        (etaf-set-value (plist-get session :phase) 'error)))))

(defun etaf-web--exit-address-editing (session &optional restore-scroll)
  "Exit inline address editing in SESSION cleanly and release temporary hooks.
When RESTORE-SCROLL is non-nil, restores the pre-edit viewport scroll offset
and point; otherwise keeps the top viewport intact so the content start line
never shifts."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
         (saved (plist-get session :pre-edit-pos)))
    (plist-put session :pre-edit-pos nil)
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (remove-hook 'pre-command-hook #'etaf-web--address-pre-command t)
        (remove-hook 'post-command-hook #'etaf-web--sync-address-editing t)))
    (when (and rt (etaf-text-input-active-p rt))
      (etaf-text-input-end 'blur))
    (when (etaf-value (plist-get session :address-editing))
      (etaf-batch
        (etaf-set-value (plist-get session :address-editing) nil)
        (etaf-web--bump-chrome-if-focused session))
      (when (and rt (etaf-runtime-mounted-p rt))
        (etaf-runtime-flush rt)))
    (when (and restore-scroll (buffer-live-p buf) saved)
      (etaf-web--restore-scroll-position session (car saved) (cdr saved)))))

(defun etaf-web--maybe-exit-address-editing (session)
  "Exit inline address editing if SESSION's native text-input session ended."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (when (and (etaf-value (plist-get session :address-editing))
               (not (and rt (etaf-text-input-active-p rt))))
      (etaf-web--exit-address-editing session t))))

(defun etaf-web--address-pre-command ()
  "Clean up inline address editing before Emacs runs native `keyboard-quit'.
Does not bind or alter `C-g': Emacs keeps its native quit binding and
interruption semantics while temporary inline editing state is released."
  (when (memq this-command '(keyboard-quit keyboard-escape-quit))
    (let ((session (ignore-errors (etaf-web--current-session))))
      (if (not session)
          (remove-hook 'pre-command-hook #'etaf-web--address-pre-command t)
        (when (etaf-value (plist-get session :address-editing))
          (etaf-web--exit-address-editing session t))))))

(defun etaf-web--sync-address-editing ()
  "Exit inline address editing if the native text-input session ended."
  (let ((session (ignore-errors (etaf-web--current-session))))
    (if (not session)
        (remove-hook 'post-command-hook #'etaf-web--sync-address-editing t)
      (etaf-web--maybe-exit-address-editing session))))

(defun etaf-web--start-address-input (session)
  "Begin native text-input editing on SESSION's address field once mounted."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (when (and rt (etaf-value (plist-get session :address-editing)))
      (unless (etaf-text-input-active-p rt)
        (etaf-runtime-flush rt)
        (etaf-text-input-begin rt 'web-address-input))
      (when (etaf-text-input-active-p rt)
        (with-current-buffer buf
          (when-let* ((win (get-buffer-window buf t)))
            (when (> (window-start win) (point-min))
              (set-window-start win (point-min) t)))
          (add-hook 'pre-command-hook #'etaf-web--address-pre-command -50 t)
          (add-hook 'post-command-hook #'etaf-web--sync-address-editing t t))))))

(defun etaf-web--do-focus-address (session)
  "Open the inline editable address bar in SESSION and begin editing."
  (let* ((url (etaf-value (plist-get session :url)))
         (buf (plist-get session :buffer)))
    (when (and (buffer-live-p buf)
               (not (etaf-value (plist-get session :address-editing))))
      (with-current-buffer buf
        (let* ((rt (etaf-runtime-for-buffer buf))
               (off (etaf-web--current-scroll-offset rt)))
          (plist-put session :pre-edit-pos (cons off (point))))))
    (etaf-batch
      (etaf-set-value (plist-get session :address-draft) (or url ""))
      (etaf-set-value (plist-get session :address-editing) t))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (add-hook 'pre-command-hook #'etaf-web--address-pre-command -50 t))
      (when-let* ((rt (etaf-runtime-for-buffer buf)))
        (etaf-web--start-address-input session)
        ;; When invoked from an `:on-press' handler on the toolbar URL, ETAF
        ;; flushes the newly mounted input after the press batch settles, so
        ;; start native editing on the next tick once the batch completes.
        (unless (etaf-text-input-active-p rt)
          (etaf-next-tick
           (lambda () (etaf-web--start-address-input session))))))))

(defun etaf-web--do-open-external (session)
  "Open SESSION's current URL in the user's configured external/pixel browser."
  (let ((url (etaf-value (plist-get session :url))))
    (etaf-web--open-in-external-browser url)))

(defun etaf-web-set-mode (mode)
  "Switch the current ETAF Web buffer's rendering MODE and reload the page.
MODE is one of the symbols `auto', `reader', `adapter' or `live' (or its name
string).  The choice is persisted per host under `etaf-web-cache-directory'.
Signals `etaf-web-error' on an unsupported mode."
  (interactive
   (list (intern (completing-read "Rendering mode: "
                                  '("auto" "reader" "adapter" "live")
                                  nil t))))
  (let ((sym (if (stringp mode) (intern mode) mode)))
    (unless (memq sym etaf-web--valid-modes)
      (signal 'etaf-web-error
              (list (format "Unsupported rendering mode: %S" mode))))
    (let* ((session (etaf-web--current-session))
           (url (etaf-value (plist-get session :url)))
           (host (car (etaf-web--url-parts url))))
      (when (and (stringp host) (not (string-empty-p host))
                 (not (equal host "file")))
        (etaf-web--site-pref-set host sym))
      (etaf-set-value (plist-get session :render-mode) sym)
      (when (and (stringp url) (not (string-empty-p url)))
        (etaf-web--navigate session url :push nil :force t :mode sym))
      sym)))

(defun etaf-web-back ()
  "Go back one entry in the current ETAF Web browser buffer's history."
  (interactive)
  (etaf-web--do-back (etaf-web--current-session)))

(defun etaf-web-forward ()
  "Go forward one entry in the current ETAF Web browser buffer's history."
  (interactive)
  (etaf-web--do-forward (etaf-web--current-session)))

(defun etaf-web-reload ()
  "Re-fetch and recompile the current ETAF Web page bypassing cache."
  (interactive)
  (etaf-web--do-reload (etaf-web--current-session)))

(defun etaf-web-stop ()
  "Stop any in-flight fetch or headless render in the current ETAF Web buffer."
  (interactive)
  (etaf-web--do-stop (etaf-web--current-session)))

(defun etaf-web-focus-address ()
  "Focus and edit the address bar of the current ETAF Web buffer."
  (interactive)
  (etaf-web--do-focus-address (etaf-web--current-session)))

(defun etaf-web-open-external ()
  "Open the current ETAF Web page URL in the external system browser."
  (interactive)
  (etaf-web--do-open-external (etaf-web--current-session)))

(defun etaf-web-close ()
  "Close the current ETAF Web browser buffer, cancelling active loads."
  (interactive)
  (etaf-web--current-session)
  (let ((win (selected-window)))
    (etaf-app-close)
    (when (and (window-live-p win) (not (one-window-p t)))
      (condition-case err
          (delete-window win)
        (error
         (message "etaf-web: could not delete window: %s"
                  (error-message-string err)))))))

(defun etaf-web-state (&optional buffer)
  "Return a detached state plist snapshot for ETAF Web BUFFER (default current).
Keys are `:url', `:title', `:phase' (`loading', `ready' or `error'), `:stage',
`:progress', `:cached', `:error', `:can-back', `:can-forward',
`:history-length', `:address-editing', `:narrow', `:width', `:tier', `:mode'
and `:adapter'."
  (let* ((session (etaf-web--current-session buffer))
         (vw (or (etaf-value (plist-get session :viewport-width)) 96))
         (err (etaf-value (plist-get session :error-info)))
         (page (etaf-value (plist-get session :page))))
    (list :url (etaf-value (plist-get session :url))
          :title (etaf-value (plist-get session :title))
          :phase (etaf-value (plist-get session :phase))
          :stage (etaf-value (plist-get session :stage-label))
          :progress (or (plist-get session :progress-display) 0.0)
          :cached (etaf-value (plist-get session :cached))
          :error (and err (copy-sequence err))
          :can-back (etaf-value (plist-get session :can-back))
          :can-forward (etaf-value (plist-get session :can-forward))
          :history-length (length (plist-get session :history))
          :address-editing (etaf-value (plist-get session :address-editing))
          :narrow (< vw etaf-web--narrow-breakpoint)
          :width vw
          :tier (and (listp page) (plist-get page :tier))
          :mode (etaf-value (plist-get session :render-mode))
          :adapter (and (listp page) (plist-get page :adapter)))))

;;; ---------------------------------------------------------------------------
;;; Reading navigation commands (delegating through Page Controller / `etaf-md')
;;; ---------------------------------------------------------------------------

(defun etaf-web--visible-heading-positions (session outline)
  "Return visible `(INDEX TEXT POS)' triples in SESSION's current viewport."
  (let ((buf (plist-get session :buffer)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (save-excursion
          (goto-char (point-min))
          (forward-line 1)
          (let ((start (point)))
            (cl-loop for entry in outline
                     for idx from 0
                     for text = (nth 1 entry)
                     for pos = (when (and (stringp text) (not (string-empty-p text)))
                                 (goto-char start)
                                 (when (search-forward text nil t)
                                   (setq start (match-end 0))
                                   (match-beginning 0)))
                     when pos collect (list idx text pos))))))))

(defun etaf-web--step-heading (session direction)
  "Move to the next (DIRECTION > 0) or previous (DIRECTION < 0) heading."
  (let* ((buf (plist-get session :buffer))
         (page (etaf-value (plist-get session :page)))
         (custom-fn (and (listp page) (plist-get page :on-headings)))
         (outline (etaf-web--session-outline session)))
    (cond
     ((functionp custom-fn)
      (let* ((items (funcall custom-fn buf))
             (here (point))
             (ordered (if (> direction 0) items (nreverse (copy-sequence items))))
             (target (cl-find-if (lambda (it)
                                   (if (> direction 0)
                                       (> (nth 2 it) here)
                                     (< (nth 2 it) here)))
                                 ordered)))
        (if target
            (goto-char (nth 2 target))
          (message (if (> direction 0) "No further heading" "No earlier heading")))))
     ((and (buffer-live-p buf) outline)
      (let* ((total (length outline))
             (vis (etaf-web--visible-heading-positions session outline))
             (here (point))
             (rt (etaf-runtime-for-buffer buf))
             (cur-scroll (etaf-web--current-scroll-offset rt))
             (last-idx (plist-get session :heading-index))
             (target-idx
              (if (> direction 0)
                  (cond
                   ((cl-find-if (lambda (it) (> (nth 2 it) here)) vis)
                    (car (cl-find-if (lambda (it) (> (nth 2 it) here)) vis)))
                   (vis (1+ (car (car (last vis)))))
                   ((integerp last-idx) (1+ last-idx))
                   ((zerop cur-scroll) 0)
                   (t nil))
                (let ((prev-vis (cl-find-if (lambda (it) (< (nth 2 it) here))
                                            (nreverse (copy-sequence vis)))))
                  (cond
                   (prev-vis (car prev-vis))
                   (vis (1- (car (car vis))))
                   ((integerp last-idx) (1- last-idx))
                   ((> cur-scroll 0) 0)
                   (t nil)))))
             (landed nil))
        (while (and (not landed)
                    (integerp target-idx)
                    (>= target-idx 0)
                    (< target-idx total))
          (setq landed (etaf-web--locate-heading session target-idx))
          (unless landed
            (setq target-idx (+ target-idx direction))))
        (unless landed
          (message (if (> direction 0) "No further heading" "No earlier heading")))))
     (t
      (message (if (> direction 0) "No further heading" "No earlier heading"))))))

(defun etaf-web--next-heading ()
  "Move point to the next outline heading in the current ETAF Web page."
  (etaf-web--step-heading (etaf-web--current-session) 1))

(defun etaf-web--previous-heading ()
  "Move point to the previous outline heading in the current ETAF Web page."
  (etaf-web--step-heading (etaf-web--current-session) -1))

(defun etaf-web-goto-heading ()
  "Choose an outline heading in the current ETAF Web page and scroll it into view."
  (interactive)
  (let* ((session (etaf-web--current-session))
         (buf (plist-get session :buffer))
         (page (etaf-value (plist-get session :page)))
         (custom-fn (and (listp page) (plist-get page :on-headings)))
         (outline (etaf-web--session-outline session)))
    (cond
     ((functionp custom-fn)
      (let ((items (funcall custom-fn buf)))
        (unless items
          (user-error "This page has no headings"))
        (let* ((cands (mapcar (lambda (it) (cons (nth 1 it) (nth 2 it))) items))
               (choice (completing-read "Heading: " cands nil t))
               (pos (cdr (assoc choice cands))))
          (when pos
            (goto-char pos)))))
     ((and (buffer-live-p buf) outline)
      (let ((seen (make-hash-table :test #'equal)))
        (let* ((cands
                (cl-loop for entry in outline
                         for idx from 0
                         for text = (or (nth 1 entry) "")
                         for count = (1+ (or (gethash text seen) 0))
                         do (puthash text count seen)
                         collect (cons (if (= count 1)
                                           text
                                         (format "%s (%d)" text count))
                                       idx)))
               (choice (completing-read "Heading: " cands nil t))
               (idx (cdr (assoc choice cands))))
          (when (integerp idx)
            (unless (etaf-web--locate-heading session idx)
              (message "Heading is not currently visible"))))))
     (t
      (user-error "This page has no headings")))))

(defun etaf-web--cycle-theme ()
  "Cycle the browser shell and embedded page between palettes."
  (let* ((session (etaf-web--current-session))
         (order '(auto dark light sepia))
         (cur (etaf-value (plist-get session :theme-mode)))
         (next (or (cadr (memq cur order)) 'auto))
         (page (etaf-value (plist-get session :page)))
         (on-theme (and (listp page) (plist-get page :on-theme))))
    (etaf-set-value (plist-get session :theme-mode) next)
    (cond
     ((functionp on-theme) (funcall on-theme next))
     ((etaf-value (plist-get session :md-session))
      (etaf-md-set-theme (etaf-value (plist-get session :md-session)) next)))
    (message "Theme: %s" next)))

(defun etaf-web--wider ()
  "Widen the embedded reading column by 4 character cells."
  (let* ((session (etaf-web--current-session))
         (page (etaf-value (plist-get session :page)))
         (on-width (and (listp page) (plist-get page :on-width))))
    (cond
     ((functionp on-width)
      (when-let* ((w (funcall on-width 4)))
        (message "Reading width: %d" w)))
     ((etaf-value (plist-get session :md-session))
      (message "Reading width: %d"
               (etaf-md-adjust-width (etaf-value (plist-get session :md-session)) 4))))))

(defun etaf-web--narrower ()
  "Narrow the embedded reading column by 4 character cells."
  (let* ((session (etaf-web--current-session))
         (page (etaf-value (plist-get session :page)))
         (on-width (and (listp page) (plist-get page :on-width))))
    (cond
     ((functionp on-width)
      (when-let* ((w (funcall on-width -4)))
        (message "Reading width: %d" w)))
     ((etaf-value (plist-get session :md-session))
      (message "Reading width: %d"
               (etaf-md-adjust-width (etaf-value (plist-get session :md-session)) -4))))))

(provide 'etaf-web-app)
;;; etaf-web-app.el ends here
