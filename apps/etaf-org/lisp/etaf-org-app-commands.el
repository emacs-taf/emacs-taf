;;; etaf-org-app-commands.el --- Preview navigation, outline & display commands -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Customizable preview keybindings, theme appearance synchronization,
;; independent TOC side-window management, preview-scoped reading/navigation
;; commands, and window-width fitting helpers for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)
(require 'etaf-doc)
(require 'etaf-org-state)
(require 'etaf-org-model)
(require 'etaf-org-views)
(require 'etaf-org-live)

(defconst etaf-org--org-file-regexp "\\.org\\'"
  "Filename regexp matching Org-mode documents.")

(defcustom etaf-org-keys
  '(("n" etaf-org-next-heading "下一个标题")
    ("p" etaf-org-previous-heading "上一个标题")
    ("j" etaf-org-goto-heading "选择标题")
    ("c" etaf-org-toggle-toc "开关目录侧窗")
    ("K" etaf-org-preview-link "速览光标处链接/脚注/引用")
    ("e" etaf-org-goto-source "跳回 Org 源码行")
    ("o" etaf-org-goto-source "跳回 Org 源码行")
    ("v" etaf-org-toggle-split "开关双栏对照编辑")
    ("f" etaf-org-follow-scroll "开关滚动跟随")
    (:search etaf-org-filter "按条件筛选章节")
    ("z" etaf-org-cycle-fold "折叠/展开当前节")
    ("Z" etaf-org-cycle-global-fold "全局折叠/展开")
    ("S" etaf-org-toggle-spoilers "显示/隐藏剧透内容")
    ("H" etaf-org-toggle-hidden "显示/隐藏注释与属性")
    (:theme etaf-org-cycle-theme "切换主题")
    ("[" etaf-org-narrower "缩窄阅读栏")
    ("]" etaf-org-wider "加宽阅读栏")
    (:refresh etaf-org-reload "重新加载文档")
    (:close etaf-org-close "关闭预览"))
  "Key bindings active inside a preview opened by `etaf-org-open'.
Each entry is `(KEY COMMAND LABEL)' where KEY is a `kbd' string or standard
action slot keyword (`:refresh', `:theme', `:search', `:close').  Defaults use
single keys only so user prefix maps (`C-c', `C-t', `C-x', etc.) are never
shadowed; `?' opens the built-in ETAF key help.  Customize or set to nil to
rely solely on `M-x' / `M-X' interactive commands or your own bindings."
  :type '(repeat (list (choice (string :tag "Key")
                               (symbol :tag "Action slot"))
                       (function :tag "Command")
                       (string :tag "Label")))
  :group 'etaf-org)

(defun etaf-org--republish-appearance (&rest _)
  "Republish every `etaf-org' preview following Emacs appearance (`auto')."
  (let ((seen nil))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when-let* ((session (etaf-app-state)))
          (when (and (listp session)
                     (etaf-ref-p (plist-get session :document))
                     (not (memq session seen))
                     (eq (etaf-org--read session :theme-mode) 'auto))
            (push session seen)
            (condition-case err
                (etaf-org--republish-theme session)
              (error (message "etaf-org: theme republish failed: %s"
                              (error-message-string err))))))))))

(add-hook 'enable-theme-functions #'etaf-org--republish-appearance)
(when (boundp 'ns-system-appearance-change-functions)
  (add-hook 'ns-system-appearance-change-functions
            #'etaf-org--republish-appearance))

(defun etaf-org--follow-command-p (_symbol buffer)
  "Completion predicate enabling `etaf-org-follow-scroll' in preview or source."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (etaf-org--follow-scroll-session) t))))

(defun etaf-org--current-session ()
  "Return the preview session of the current buffer."
  (let ((state (etaf-app-state)))
    (if (and (listp state) (etaf-ref-p (plist-get state :document)))
        state
      (user-error "Not an ETAF org preview buffer"))))

(defun etaf-org--find-preview-buffer-for-file (file)
  "Return an existing live preview buffer visiting canonical FILE, or nil."
  (when file
    (let ((target (etaf-org--canonical-file file)))
      (or (when-let* ((session (gethash target etaf-org--follow-sessions))
                      (buf (plist-get session :buffer))
                      ((buffer-live-p buf)))
            buf)
          (cl-find-if
           (lambda (buf)
             (when-let* ((st (and (buffer-live-p buf) (etaf-app-state buf)))
                         ((listp st))
                         (bf (plist-get st :file)))
               (equal (etaf-org--canonical-file bf) target)))
           (buffer-list))))))

(defun etaf-org--find-preview-buffer-for-source (source-buf)
  "Return an existing live preview buffer tracking SOURCE-BUF, or nil."
  (when (buffer-live-p source-buf)
    (or (when-let* ((file (buffer-file-name source-buf)))
          (etaf-org--find-preview-buffer-for-file file))
        (when-let* ((state (buffer-local-value 'etaf-org--live-state source-buf))
                    (session (plist-get state :session))
                    (buf (plist-get session :buffer))
                    ((buffer-live-p buf)))
          buf))))

(defun etaf-org--buffer-name (file)
  "Return a disambiguated preview buffer name for FILE."
  (let* ((canonical (etaf-org--canonical-file file))
         (base (file-name-nondirectory file))
         (simple (format "*ETAF Org: %s*" base))
         (existing (get-buffer simple))
         (existing-state (and existing (etaf-app-state existing)))
         (existing-file (and (listp existing-state)
                             (plist-get existing-state :file)
                             (etaf-org--canonical-file
                              (plist-get existing-state :file)))))
    (if (or (null existing)
            (null existing-file)
            (equal existing-file canonical))
        simple
      (let* ((parent (file-name-nondirectory
                      (directory-file-name (file-name-directory canonical))))
             (qualified (if (and parent (not (string-empty-p parent)))
                            (format "*ETAF Org: %s/%s*" parent base)
                          simple)))
        (if (let* ((qbuf (get-buffer qualified))
                   (qstate (and qbuf (etaf-app-state qbuf)))
                   (qfile (and (listp qstate)
                               (plist-get qstate :file)
                               (etaf-org--canonical-file
                                (plist-get qstate :file)))))
              (and qbuf qfile (not (equal qfile canonical))))
            (generate-new-buffer-name qualified)
          qualified)))))

(defun etaf-org--buffer-name-for-session (session)
  "Return the preview buffer name for SESSION."
  (if-let* ((file (plist-get session :file)))
      (etaf-org--buffer-name file)
    (if-let* ((title (etaf-org--read session :title))
              ((and (stringp title) (not (string-blank-p title)))))
        (format "*ETAF Org: %s*" title)
      "*ETAF Org*")))

(defun etaf-org--source-buffer-for (session)
  "Return a live source buffer for SESSION (opening its file if needed), or nil."
  (let ((file (plist-get session :file)))
    (or (let ((sb (plist-get session :source-buffer)))
          (and (buffer-live-p sb) sb))
        (and file (or (find-buffer-visiting file)
                      (and (file-readable-p file)
                           (find-file-noselect file)))))))

;;; ---------------------------------------------------------------------------
;;; Independent TOC side window (`c')
;;; ---------------------------------------------------------------------------

(defun etaf-org--outline-entries (session)
  "Return filtered, numbered TOC entries for SESSION's outline side window."
  (let ((doc (etaf-org--read session :document)))
    (if doc
        (etaf-org--toc-entries doc most-positive-fixnum)
      (etaf-org-outline session))))

(defun etaf-org--outline-buffer-name (session)
  "Return the side-window outline buffer name for SESSION."
  (let ((count (length (etaf-org--outline-entries session))))
    (if (> count 0)
        (format "*ETAF Org Outline* (%d)" count)
      "*ETAF Org Outline*")))

(defun etaf-org--outline-background (session)
  "Return the canvas background color for SESSION's outline side window.
Uses `:panel' for fixed palettes (`dark', `light', `sepia') so the sidebar
keeps a calm distinct tint from top to bottom, and nil for `auto' so the
active Emacs theme background stays intact."
  (when (eq (etaf-org--read session :theme-source) 'palette)
    (etaf-org--palette-value (etaf-org--session-palette session) :panel)))

(defun etaf-org--outline-config (session)
  "Build `etaf-doc-outline' config plist for SESSION."
  (let ((toc-keys
         (list (list :close (lambda () (interactive) (etaf-org--outline-close session))
                     "关闭目录侧窗")
               (list "c" #'etaf-org-toggle-toc "开关目录侧窗")
               (list "n" #'etaf-org-next-heading "下一个标题")
               (list "p" #'etaf-org-previous-heading "上一个标题")
               (list :theme #'etaf-org-cycle-theme "切换主题"))))
    (list :state session
          :open-app-fn #'etaf-app-open
          :side etaf-org-toc-side
          :width (etaf-org--clamp-toc-width etaf-org-toc-width)
          :buffer-name (etaf-org--outline-buffer-name session)
          :keys toc-keys
          :region '(:id org-outline :label "文档目录" :key "w"
                    :direct t :number-mode activate)
          :tokens-fn (lambda ()
                       (etaf-org-theme-tokens (etaf-org--session-palette session)))
          :palette-fn (lambda () (plist-get (etaf-org--env session) :palette))
          :hover-p-fn (lambda ()
                        (let ((env (etaf-org--env session)))
                          (if (plist-member env :link-hover)
                              (plist-get env :link-hover)
                            t)))
          :background-fn (lambda () (etaf-org--outline-background session))
          :entries-fn (lambda () (etaf-org--outline-entries session))
          :active-key-fn (lambda (entries)
                           (or (etaf-org--read session :active-section)
                               (nth 2 (car entries))))
          :ref-fn #'etaf-org--toc-row-ref
          :on-select (lambda (target-id _entry)
                       (let ((etaf-org--locating-from-outline t))
                         (etaf-org--reveal target-id session)
                         (etaf-org--flush session)
                         (etaf-org--locate-id session target-id)))
          :on-before-open (lambda () (etaf-org--sync-active-section session t))
          :get-preview-buffer (lambda () (plist-get session :buffer))
          :get-toc-buffer (lambda () (plist-get session :toc-buffer))
          :set-toc-buffer (lambda (b) (plist-put session :toc-buffer b))
          :get-toc-open (lambda () (etaf-org--read session :toc-open))
          :set-toc-open (lambda (v)
                          (when (etaf-org--ref session :toc-open)
                            (etaf-org--write session :toc-open (and v t)))))))

(defun etaf-org--outline-close (session)
  "Close and clean up SESSION's independent TOC side window."
  (when session
    (etaf-doc-outline-close (etaf-org--outline-config session))))

(defun etaf-org--outline-open (session)
  "Open SESSION's independent TOC side window on `etaf-org-toc-side'."
  (etaf-doc-outline-open (etaf-org--outline-config session)))

(defun etaf-org-toggle-toc (&optional arg)
  "Toggle the independent `*ETAF Org Outline*' side window (`c')."
  (declare (completion etaf-org--preview-command-p))
  (interactive "P")
  (let ((session (etaf-org--current-session)))
    (etaf-doc-outline-toggle (etaf-org--outline-config session) arg)))

;;; ---------------------------------------------------------------------------
;;; Preview navigation and display commands (buffer-scoped interactive)
;;; ---------------------------------------------------------------------------

(defun etaf-org-next-heading (&optional session)
  "Move point to the next headline of SESSION or current preview."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let ((session (or session (etaf-org--current-session))))
    (unless (etaf-org--adjacent-heading session 1)
      (message "No further heading"))))

(defun etaf-org-previous-heading (&optional session)
  "Move point to the previous headline of SESSION or current preview."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let ((session (or session (etaf-org--current-session))))
    (unless (etaf-org--adjacent-heading session -1)
      (message "No earlier heading"))))

(defun etaf-org-goto-heading ()
  "Choose a headline of the current preview and move to it."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (etaf-org--current-session))
         (outline (etaf-org-outline session))
         (candidates
          (cl-loop for entry in outline
                   for index from 0
                   collect (cons (format "%s%s"
                                         (make-string (* 2 (1- (nth 0 entry))) ?\s)
                                         (nth 1 entry))
                                 index))))
    (unless candidates
      (user-error "This document has no headlines"))
    (let ((choice (completing-read "标题：" candidates nil t)))
      (etaf-org-locate session (cdr (assoc choice candidates))))))

(defun etaf-org-open-link ()
  "Activate the link or control at point."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (if runtime
        (etaf-activate runtime)
      (user-error "This buffer has no preview runtime"))))

(defun etaf-org-preview-link (&optional session)
  "Open or dismiss the floating peek dialog (`K') at point in SESSION."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let ((session (or session (etaf-org--current-session))))
    (etaf-org--peek-at-point session)
    (etaf-org--flush session)))

(defun etaf-org--preview-line-anchor ()
  "Extract a clean searchable text anchor from the current preview line."
  (let* ((raw (buffer-substring-no-properties
               (line-beginning-position) (line-end-position)))
         (clean (string-trim
                 (replace-regexp-in-string
                  "[│┃▎▌┌┐└┘├┤┬┴┼─━─▪▫■□◧•▸▾▶▼▲⇅]+" " " raw)))
         (clean (replace-regexp-in-string "[ \t]+" " " clean)))
    (when (>= (length clean) 4)
      (substring clean 0 (min 28 (length clean))))))

(defun etaf-org-goto-source (&optional session)
  "Jump from preview point to the matching line in the Org source (`e'/`o').
Selects the source window when already visible; otherwise switches to the
source buffer in the current window without creating an unexpected split."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (or session (etaf-org--current-session)))
         (line (etaf-org--source-line-at-point session))
         (anchor (etaf-org--preview-line-anchor))
         (src (etaf-org--source-buffer-for session)))
    (unless (buffer-live-p src)
      (user-error "此会话没有关联的 Org 源码文件或 buffer"))
    (let ((win (get-buffer-window src t)))
      (if (window-live-p win)
          (select-window win)
        (switch-to-buffer src))
      (with-current-buffer src
        (goto-char (point-min))
        (forward-line (max 0 (1- line)))
        (when anchor
          (let ((limit (save-excursion
                         (forward-line 40)
                         (point))))
            (save-excursion
              (when (search-forward anchor limit t)
                (setq line (line-number-at-pos (match-beginning 0)))))))
        (goto-char (point-min))
        (forward-line (max 0 (1- line)))
        (recenter)
        (etaf-doc-theme-pulse-line src))
      line)))

(defun etaf-org-follow-scroll (&optional arg)
  "Toggle proportional follow-scroll synchronization (`f').
Works from either the preview buffer or its source Org buffer.  With
ARG, turn follow on when positive and off otherwise (programmatic callers may
also pass a session plist).  Return the new boolean state."
  (declare (completion etaf-org--follow-command-p))
  (interactive "P")
  (let* ((session-arg (and (listp arg) (etaf-ref-p (plist-get arg :document)) arg))
         (effective (unless session-arg (or arg current-prefix-arg)))
         (session (or session-arg
                      (etaf-org--follow-scroll-session)
                      (user-error "当前缓冲区没有关联的 Org 预览")))
         (next (if effective
                   (> (prefix-numeric-value effective) 0)
                 (not (plist-get session :follow-scroll)))))
    (etaf-org--set-follow-scroll session next)
    (message "跟随滚动：%s" (if next "开启" "关闭"))
    next))

(defun etaf-org-filter (&optional query session)
  "Filter visible sections (`/') by TODO, :tag:, #A, or text.
When QUERY is nil, prompt in the minibuffer; pass an empty string to clear."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (or session (etaf-org--current-session)))
         (query (if (null query)
                    (read-string "筛选章节（如 TODO :work: #A 关键词，留空清除）："
                                 (or (etaf-org--read session :filter) ""))
                  query)))
    (etaf-org-set-filter session query)
    (etaf-org--flush session)
    (if (and (stringp query) (not (string-blank-p query)))
        (message "已筛选：%s" (string-trim query))
      (message "已清除筛选"))))

(defun etaf-org-cycle-fold (&optional session)
  "Cycle fold state (`folded' -> `children' -> `open') of current section."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (or session (etaf-org--current-session)))
         (id (or (etaf-org--reading-section session)
                 (nth 2 (car (etaf-org-outline session))))))
    (if id
        (let ((next (etaf-org--toggle-fold session id)))
          (etaf-org--flush session)
          (message "章节折叠：%s" next))
      (message "文档中没有章节"))))

(defun etaf-org-cycle-global-fold (&optional session)
  "Cycle global fold state between `overview' and `content' (`Z')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (or session (etaf-org--current-session)))
         (next (etaf-org--cycle-global session)))
    (etaf-org--flush session)
    (message "全局视图：%s" (if (eq next 'overview) "大纲概览" "全部展开"))))

(defun etaf-org-toggle-spoilers (&optional session)
  "Toggle global visibility of `!!spoiler!!' and `[[spoiler:...]]' masks (`S')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (or session (etaf-org--current-session)))
         (next (not (etaf-org--read session :spoilers-revealed))))
    (etaf-org--write session :spoilers-revealed next)
    (etaf-org--flush session)
    (message "剧透内容：%s" (if next "已全部显示" "已重新隐藏"))
    next))

(defun etaf-org-toggle-hidden ()
  "Show or hide comments, properties, drawers and metadata (`H')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (etaf-org--current-session))
         (hidden (etaf-org--read session :hidden)))
    (etaf-org-show-hidden session (not hidden))
    (message "隐藏内容：%s" (if hidden "隐藏" "显示"))))

(defun etaf-org--adjust-width-keeping-anchor (delta)
  "Adjust current preview reading width by DELTA while keeping reading line."
  (let* ((session (etaf-org--current-session))
         (win (get-buffer-window (current-buffer) t))
         (anchor (when (window-live-p win)
                   (save-excursion
                     (goto-char (window-start win))
                     (etaf-org--source-line-at-point session))))
         (width (etaf-org-adjust-width session delta)))
    (etaf-org--flush session)
    (when (and anchor (window-live-p win))
      (etaf-org--realign-after-resize session win anchor))
    (message "阅读栏：最多 %d 列" width)
    width))

(defun etaf-org-wider ()
  "Widen the reading measure by four columns (`]')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (etaf-org--adjust-width-keeping-anchor 4))

(defun etaf-org-narrower ()
  "Narrow the reading measure by four columns (`[')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (etaf-org--adjust-width-keeping-anchor -4))

(defun etaf-org-reload ()
  "Re-read and repaint the current preview (`g')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let ((session (etaf-org--current-session)))
    (etaf-org-refresh session)
    (etaf-org--flush session)
    (message "已重新加载 %s" (etaf-org--read session :title))))

;;; ---------------------------------------------------------------------------

(defun etaf-org--realign-after-resize (session window anchor-line)
  "Keep Org preview WINDOW aligned with its source or prior ANCHOR-LINE."
  (let* ((buf (plist-get session :buffer))
         (src (plist-get session :source-buffer))
         (swin (and (plist-get session :follow-scroll)
                    (buffer-live-p src)
                    (get-buffer-window src t))))
    (cond
     ((window-live-p swin)
      (etaf-org--sync-preview-scroll session t swin))
     ((and (integerp anchor-line) (buffer-live-p buf) (window-live-p window)
           (eq (window-buffer window) buf))
      (when-let* ((target (etaf-org--position-for-source-line session anchor-line)))
        (with-current-buffer buf
          (let ((bol (save-excursion (goto-char target) (line-beginning-position))))
            (set-window-start window bol nil)
            (set-window-point window bol)
            (when (eq (current-buffer) buf) (goto-char bol))
            (force-window-update window))))))))

(defun etaf-org--fit-width (session &optional window)
  "Fit SESSION's `:viewport-width' and reading measure to WINDOW."
  (let* ((buffer (plist-get session :buffer))
         (window (or (and (window-live-p window) window)
                     (and (buffer-live-p buffer) (get-buffer-window buffer t)))))
    (if (window-live-p window)
        (let* ((body (window-body-width window))
               (prev-body (plist-get session :fit-body))
               (gutter (* 2 etaf-org--measure-gutter))
               (width
                (cond
                 ((>= body (+ etaf-org-width-min gutter))
                  (min etaf-org-width-max (- body gutter)))
                 ((>= body etaf-org-width-min)
                  etaf-org-width-min)
                 (t (max 12 body))))
               (rt (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
               (anchor-line (plist-get session :resize-anchor-line)))
          (etaf-org--write session :viewport-width body)
          (plist-put session :resize-anchor-line nil)
          (prog1
              (if (equal prev-body body)
                  (etaf-org--read session :width)
                (plist-put session :fit-body body)
                (etaf-org--write session :width width)
                width)
            (when (and rt (etaf-runtime-mounted-p rt)
                       (or (and prev-body (not (equal prev-body body)))
                           anchor-line))
              (let ((gen (plist-get session :locate-gen)))
                (etaf-next-tick
                 (lambda ()
                   (when (and (eql gen (plist-get session :locate-gen))
                              (buffer-live-p buffer) (window-live-p window)
                              (eq (window-buffer window) buffer))
                     (etaf-org--realign-after-resize session window anchor-line))))))))
      (etaf-org--read session :width))))

;;; ---------------------------------------------------------------------------
;;; Application Component & Entry Points
;;; ---------------------------------------------------------------------------

(provide 'etaf-org-app-commands)
;;; etaf-org-app-commands.el ends here
