;;; etaf-md-app.el --- Application shell of etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Application shell binding one `etaf-md' preview session to Views, root keys,
;; O(1) `:source-span' goto-source jumping, shared `etaf-doc-outline' TOC side
;; window and shared `etaf-doc-live' split-preview controls.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)
(require 'etaf-doc)
(require 'etaf-md-theme)
(require 'etaf-md-model)
(require 'etaf-md-views)
(require 'etaf-md-live)

(defvar isearch-string)
(defvar isearch-case-fold-search)
(declare-function etaf-md-assets--compute-symbol "etaf-md-assets" (attrs &optional session))
(declare-function etaf-md-assets--safe-path "etaf-md-assets" (session relpath))
(declare-function etaf-md-assets-open-symbol "etaf-md-assets" (session name))
(declare-function etaf-md--pulse-line "etaf-md-assets" (pos))

(defcustom etaf-md-keys
  '(("n" etaf-md-next-heading "下一个标题")
    ("p" etaf-md-previous-heading "上一个标题")
    ("j" etaf-md-goto-heading "选择标题")
    ("c" etaf-md-toggle-toc "开关目录侧窗")
    ("S" etaf-md-toggle-spoilers "显示/隐藏所有遮罩")
    ("K" etaf-md-preview-link "预览光标处链接或符号")
    ("e" etaf-md-goto-source "跳回源文档行")
    ("o" etaf-md-goto-source "跳回源文档行")
    ("v" etaf-md-toggle-split "开关双栏对照编辑")
    ("f" etaf-md-follow-scroll "开关滚动跟随")
    (:refresh etaf-md-reload "重新加载文档")
    (:theme etaf-md-cycle-theme "切换主题")
    ("[" etaf-md-narrower "缩窄阅读栏")
    ("]" etaf-md-wider "加宽阅读栏")
    (:close etaf-md-close "关闭预览"))
  "Key bindings active inside a preview opened by `etaf-md-open'."
  :type '(repeat (list (choice (string :tag "Key")
                               (symbol :tag "Action slot"))
                       (function :tag "Command")
                       (string :tag "Label")))
  :group 'etaf-md)

;;; ---------------------------------------------------------------------------
;;; Buffer naming, lookup & predicates
;;; ---------------------------------------------------------------------------

(defun etaf-md--buffer-name (file)
  "Return the preview buffer name for FILE, disambiguating collisions."
  (let* ((canonical (etaf-md--canonical-file file))
         (base (format "*ETAF Markdown: %s*" (file-name-nondirectory file)))
         (existing (get-buffer base))
         (existing-state (and existing (etaf-app-state existing)))
         (existing-file (and existing-state
                             (etaf-md--canonical-file
                              (plist-get existing-state :file)))))
    (if (or (null existing) (null existing-file) (equal existing-file canonical))
        base
      (let* ((dir (directory-file-name (file-name-directory canonical)))
             (parent (file-name-nondirectory dir))
             (qualified (if (and parent (not (string-empty-p parent)))
                            (format "*ETAF Markdown: %s/%s*"
                                    parent (file-name-nondirectory file))
                          base))
             (qbuf (get-buffer qualified))
             (qstate (and qbuf (etaf-app-state qbuf)))
             (qfile (and qstate
                         (etaf-md--canonical-file (plist-get qstate :file)))))
        (if (and qbuf qfile (not (equal qfile canonical)))
            (generate-new-buffer-name qualified)
          qualified)))))

(defun etaf-md--find-preview-buffer (file)
  "Return an existing live preview buffer displaying canonical FILE, or nil."
  (let ((canonical (etaf-md--canonical-file file)))
    (or (when-let* ((session (gethash canonical etaf-md--follow-sessions))
                    (buf (plist-get session :buffer))
                    ((buffer-live-p buf)))
          buf)
        (cl-find-if
         (lambda (buf)
           (when-let* ((state (and (buffer-live-p buf) (etaf-app-state buf)))
                       (sfile (plist-get state :file)))
             (equal (etaf-md--canonical-file sfile) canonical)))
         (buffer-list)))))

(defun etaf-md--republish-appearance (&rest _)
  "Republish every preview that follows the Emacs theme."
  (dolist (buffer (buffer-list))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((session (etaf-app-state)))
          (when (and (listp session)
                     (etaf-ref-p (plist-get session :document))
                     (eq (etaf-md--read session :theme-mode) 'auto))
            (etaf-md--republish session)))))))

(add-hook 'enable-theme-functions #'etaf-md--republish-appearance)
(when (boundp 'ns-system-appearance-change-functions)
  (add-hook 'ns-system-appearance-change-functions
            #'etaf-md--republish-appearance))

(defun etaf-md--preview-buffer-p (&optional buffer)
  "Return non-nil when BUFFER (defaulting to current) is an active preview."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((state (etaf-app-state)))
          (and (listp state)
               (etaf-ref-p (plist-get state :document))
               t))))))

(defun etaf-md--preview-command-p (_symbol buffer)
  "Completion predicate limiting preview commands to active preview buffers."
  (etaf-md--preview-buffer-p buffer))

(defun etaf-md--follow-command-p (_symbol buffer)
  "Enable `etaf-md-follow-scroll' in preview or linked source buffers."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (etaf-md--follow-scroll-session) t))))

(defun etaf-md--current-session ()
  "Return the preview session of the current buffer."
  (let ((state (etaf-app-state)))
    (if (and (listp state)
             (etaf-ref-p (plist-get state :document)))
        state
      (user-error "Not an ETAF markdown preview buffer"))))

;;; ---------------------------------------------------------------------------
;;; Navigation & display commands
;;; ---------------------------------------------------------------------------

(defun etaf-md-next-heading ()
  "Move to the next outline heading of the current preview."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let ((session (etaf-md--current-session)))
    (unless (etaf-md--adjacent-heading session 1)
      (message "No further heading"))))

(defun etaf-md-previous-heading ()
  "Move to the previous outline heading of the current preview."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let ((session (etaf-md--current-session)))
    (unless (etaf-md--adjacent-heading session -1)
      (message "No earlier heading"))))

(defun etaf-md-goto-heading ()
  "Choose an outline heading of the current preview and move to it."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (outline (etaf-md-outline session))
         (candidates
          (cl-loop for entry in outline
                   for index from 0
                   collect (cons (format "%s%s %s"
                                         (make-string (* 2 (1- (nth 0 entry))) ?\s)
                                         (make-string (1+ (nth 0 entry)) ?#)
                                         (nth 1 entry))
                                 index))))
    (unless candidates
      (user-error "This document has no headings"))
    (let ((choice (completing-read "Heading: " candidates nil t)))
      (etaf-md-locate session (cdr (assoc choice candidates))))))

(defun etaf-md-reload ()
  "Re-read and repaint the current preview."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let ((session (etaf-md--current-session)))
    (etaf-md-refresh session)
    (message "Reloaded %s" (etaf-md--read session :title))))

;;; ---------------------------------------------------------------------------
;;; O(1) `:source-span' goto-source lookup with block-bounds fallback
;;; ---------------------------------------------------------------------------

(defun etaf-md--isearch-prefer-before-p (preview-buf pos)
  "Return non-nil when POS sits immediately after active `isearch-string'."
  (when (and (boundp 'isearch-string)
             (stringp isearch-string)
             (not (string-empty-p isearch-string)))
    (with-current-buffer preview-buf
      (save-excursion
        (goto-char (max (point-min) (min (point-max) pos)))
        (let ((case-fold-search (and (boundp 'isearch-case-fold-search)
                                     isearch-case-fold-search)))
          (looking-back (regexp-quote isearch-string)
                        (line-beginning-position)))))))

(defun etaf-md--span-shift-for-entry (found)
  "Return offset shift `(- CUR-BEGIN RENDER-BEGIN)' for matched entry in FOUND."
  (when-let* ((match (and found (plist-get found :match)))
              (rbegin (plist-get match :render-begin))
              (cbegin (plist-get (plist-get match :block) :begin))
              ((integerp rbegin))
              ((integerp cbegin)))
    (- cbegin rbegin)))

(defun etaf-md--source-offset-at-point (session preview-buf pos)
  "Return a source location plist matching POS in PREVIEW-BUF, or nil.
Uses O(1) `etaf-doc-span-at' provenance lookup first (adjusted for shifted
zero-repaint entries via `:render-begin'), falling back to O(log N) block
bounds proportional line estimation when POS sits on unspanned chrome."
  (when (buffer-live-p preview-buf)
    (let* ((runtime (etaf-runtime-for-buffer preview-buf))
           (entries (plist-get session :entries))
           (found (and runtime entries (etaf-md--locate-entry-at entries runtime pos)))
           (prefer-before (etaf-md--isearch-prefer-before-p preview-buf pos))
           (span-off (etaf-doc-span-at preview-buf pos prefer-before)))
      (if (integerp span-off)
          (list :exact-offset (+ span-off (or (etaf-md--span-shift-for-entry found) 0)))
        (when found
          (let* ((first-entry (plist-get found :first-entry))
                 (first-bounds (plist-get found :first-bounds))
                 (best-entry (plist-get found :match))
                 (best-bounds (plist-get found :match-bounds))
                 (prev-entry (plist-get found :prev))
                 (prev-bounds (plist-get found :prev-bounds))
                 (first-block (and first-entry (plist-get first-entry :block)))
                 (first-src-beg (and first-block (plist-get first-block :begin))))
            (cond
             ((and first-bounds (< pos (car first-bounds))
                   (integerp first-src-beg) (> first-src-beg 0))
              (list :begin 0 :end first-src-beg
                    :frac (etaf-md--preview-line-frac
                           preview-buf (with-current-buffer preview-buf (point-min))
                           (car first-bounds) pos)))
             (t
              (let* ((entry (or best-entry prev-entry first-entry))
                     (bounds (or best-bounds prev-bounds first-bounds))
                     (block (and entry (plist-get entry :block)))
                     (src-beg (and block (plist-get block :begin)))
                     (src-end (and block (plist-get block :end))))
                (when (and (integerp src-beg) (integerp src-end))
                  (list :begin src-beg :end src-end
                        :frac (if (and best-bounds (> (cdr bounds) (car bounds))
                                       (> src-end src-beg))
                                  (etaf-md--preview-line-frac
                                   preview-buf (car bounds) (cdr bounds) pos)
                                0.0))))))))))))

(defun etaf-md--target-pos-in-source (source-buf loc)
  "Return the 1-based position in SOURCE-BUF corresponding to LOC."
  (with-current-buffer source-buf
    (let ((pmin (point-min))
          (pmax (point-max)))
      (cond
       ((null loc) pmin)
       ((integerp (plist-get loc :exact-offset))
        (max pmin (min pmax (+ pmin (plist-get loc :exact-offset)))))
       (t
        (let* ((src-beg (or (plist-get loc :begin) 0))
               (src-end (plist-get loc :end))
               (frac (or (plist-get loc :frac) 0.0))
               (b (max pmin (min pmax (+ pmin src-beg))))
               (e (if (integerp src-end) (max b (min pmax (+ pmin src-end))) pmax))
               (e-trim (save-excursion
                         (goto-char e)
                         (skip-chars-backward " \t\r\n" b)
                         (max b (point))))
               (start-bol (save-excursion (goto-char b) (line-beginning-position)))
               (end-bol (save-excursion (goto-char e-trim) (line-beginning-position)))
               (steps (count-lines start-bol end-bol))
               (step (min steps (max 0 (round (* frac steps))))))
          (save-excursion
            (goto-char b)
            (when (> step 0) (forward-line step))
            (line-beginning-position))))))))

(defun etaf-md--source-buffer-for (session)
  "Return a live source buffer for SESSION (opening its file if needed), or nil."
  (let ((file (plist-get session :file)))
    (or (let ((sb (plist-get session :source-buffer)))
          (and (buffer-live-p sb) sb))
        (and file (or (find-buffer-visiting file)
                      (and (file-readable-p file)
                           (find-file-noselect file)))))))

(defun etaf-md-goto-source ()
  "Jump from the current preview point to the matching line in the source file."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (preview-buf (current-buffer))
         (pos (point))
         (source-buf (etaf-md--source-buffer-for session)))
    (unless (buffer-live-p source-buf)
      (user-error "This preview has no source file or buffer"))
    (let* ((loc (etaf-md--source-offset-at-point session preview-buf pos))
           (target-pos (etaf-md--target-pos-in-source source-buf loc))
           (win (get-buffer-window source-buf t)))
      (if (window-live-p win)
          (select-window win)
        (switch-to-buffer source-buf))
      (with-current-buffer source-buf
        (goto-char target-pos)
        (recenter)
        (etaf-md--pulse-line (point)))
      target-pos)))

;;; ---------------------------------------------------------------------------
;;; Width commands & shared `etaf-doc-outline' TOC controller
;;; ---------------------------------------------------------------------------

(defun etaf-md--effective-width (session)
  "Return the reading width the window actually gives SESSION."
  (let* ((buffer (plist-get session :buffer))
         (window (and (buffer-live-p buffer) (get-buffer-window buffer t)))
         (cap (etaf-md--read session :width)))
    (if (window-live-p window)
        (min cap (max 24 (- (window-body-width window)
                            (* 2 etaf-md--measure-gutter))))
      cap)))

(defun etaf-md--adjust-width-preserving-view (session delta)
  "Adjust SESSION's width by DELTA while keeping visible position stable."
  (let* ((buf (plist-get session :buffer))
         (win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
         (anchor (and (window-live-p win)
                      (etaf-md--capture-viewport-anchor session buf win)))
         (cap (etaf-md-adjust-width session delta)))
    (when (and rt (etaf-runtime-mounted-p rt) (window-live-p win))
      (etaf-runtime-flush rt)
      (etaf-md--realign-after-resize session buf win anchor))
    cap))

(defun etaf-md-wider ()
  "Widen the current preview's reading column."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (cap (etaf-md--adjust-width-preserving-view session 4)))
    (message "Reading width: %d (max %d)" (etaf-md--effective-width session) cap)))

(defun etaf-md-narrower ()
  "Narrow the current preview's reading column."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (cap (etaf-md--adjust-width-preserving-view session -4)))
    (message "Reading width: %d (max %d)" (etaf-md--effective-width session) cap)))

(defun etaf-md--reading-heading-index (session)
  "Return the index of SESSION's heading at or before point's line, or 0."
  (let* ((buf (plist-get session :buffer))
         (eol (if (buffer-live-p buf)
                  (with-current-buffer buf (line-end-position))
                1))
         (found 0))
    (dolist (cell (etaf-md--heading-positions session))
      (when (<= (cdr cell) eol)
        (setq found (car cell))))
    found))

(defun etaf-md--sync-active-heading (session)
  "Sync SESSION's `:toc-active' ref to point when the TOC side window is open."
  (when (and session (etaf-md--read session :toc-open))
    (let ((idx (etaf-md--reading-heading-index session)))
      (unless (eql idx (etaf-md--read session :toc-active))
        (etaf-md--write session :toc-active idx)
        (etaf-md--sync-outline-viewport session idx nil)))))

(defun etaf-md--outline-buffer-name (session)
  "Return the side-window outline buffer name for SESSION."
  (let ((count (length (etaf-md-outline session))))
    (if (> count 0) (format "*ETAF Outline* (%d)" count) "*ETAF Outline*")))

(defun etaf-md--outline-background (session)
  "Return the canvas background color for SESSION's outline side window."
  (when (eq (etaf-md--read session :theme-source) 'palette)
    (etaf-md--palette-value (etaf-md--session-palette session) :panel)))

(defun etaf-md--outline-config (session)
  "Build `etaf-doc-outline' config plist for SESSION."
  (let ((toc-keys
         (list (list :close (lambda () (interactive) (etaf-md--outline-close session))
                     "关闭目录侧窗")
               (list "c" #'etaf-md-toggle-toc "开关目录侧窗")
               (list "n" #'etaf-md-next-heading "下一个标题")
               (list "p" #'etaf-md-previous-heading "上一个标题")
               (list :theme #'etaf-md-cycle-theme "切换配色"))))
    (list :state session
          :open-app-fn #'etaf-app-open
          :side etaf-md-toc-side
          :width (etaf-md--clamp-toc-width etaf-md-toc-width)
          :buffer-name (etaf-md--outline-buffer-name session)
          :keys toc-keys
          :region '(:id md-outline :label "文档目录" :key "w"
                    :direct t :number-mode activate)
          :tokens-fn (lambda ()
                       (etaf-md-theme-tokens (etaf-md--read session :theme)
                                             (etaf-md--session-palette session)))
          :palette-fn (lambda () (plist-get (etaf-md--env session) :palette))
          :hover-p-fn (lambda ()
                        (let ((env (etaf-md--env session)))
                          (if (plist-member env :link-hover)
                              (plist-get env :link-hover)
                            t)))
          :background-fn (lambda () (etaf-md--outline-background session))
          :entries-fn (lambda ()
                        (cl-loop for entry in (etaf-md-outline session)
                                 for idx from 0
                                 collect (list (nth 0 entry) (nth 1 entry) idx)))
          :active-key-fn (lambda (_entries) (or (etaf-md--read session :toc-active) 0))
          :ref-fn #'etaf-md--toc-row-ref
          :on-select (lambda (idx _entry)
                       (let ((etaf-md--locating-from-outline t))
                         (etaf-md-locate session idx)))
          :on-before-open (lambda ()
                            (etaf-md--write session :toc-active
                                            (etaf-md--reading-heading-index session)))
          :get-preview-buffer (lambda () (plist-get session :buffer))
          :get-toc-buffer (lambda () (plist-get session :toc-buffer))
          :set-toc-buffer (lambda (b) (plist-put session :toc-buffer b))
          :get-toc-open (lambda () (etaf-md--read session :toc-open))
          :set-toc-open (lambda (v)
                          (when (etaf-md--ref session :toc-open)
                            (etaf-md--write session :toc-open (and v t)))))))

(defun etaf-md--outline-close (session)
  "Close and clean up SESSION's independent TOC side window."
  (when session
    (etaf-doc-outline-close (etaf-md--outline-config session))))

(defun etaf-md--outline-open (session)
  "Open SESSION's independent TOC side window on `etaf-md-toc-side'."
  (etaf-doc-outline-open (etaf-md--outline-config session)))

(defun etaf-md-toggle-toc (&optional arg)
  "Toggle the independent `*ETAF Outline*' side window for the current preview."
  (declare (completion etaf-md--preview-command-p))
  (interactive "P")
  (let ((session (etaf-md--current-session)))
    (etaf-doc-outline-toggle (etaf-md--outline-config session) arg)))

;;; ---------------------------------------------------------------------------
;;; Spoilers & link preview dialog
;;; ---------------------------------------------------------------------------

(defun etaf-md-toggle-spoilers (&optional arg)
  "Reveal or hide all `!!spoiler!!' spans in the current preview."
  (declare (completion etaf-md--preview-command-p))
  (interactive "P")
  (let* ((session (etaf-md--current-session))
         (effective (or arg current-prefix-arg))
         (next (if effective (> (prefix-numeric-value effective) 0)
                 (not (etaf-md--read session :reveal-spoilers)))))
    (etaf-md--write session :reveal-spoilers (and next t))
    (message "所有遮罩内容：%s" (if next "已显示" "已隐藏"))
    (and next t)))

(defun etaf-md--help-at-point ()
  "Return resolved `help-echo' string at point, or nil."
  (let ((help (get-text-property (point) 'help-echo)))
    (cond
     ((stringp help) help)
     ((functionp help)
      (condition-case err
          (funcall help (selected-window) (current-buffer) (point))
        (error (ignore err) nil))))))

(defun etaf-md--resolve-link-preview (session help)
  "Resolve link-preview descriptor plist for HELP string in SESSION, or nil."
  (cond
   ((and (stringp help) (string-match "\\`Emacs 符号：\\([^（\n]+\\)" help))
    (let* ((name (string-trim (match-string 1 help)))
           (info (etaf-md-assets--compute-symbol (list :name name)))
           (sig (plist-get info :signature))
           (doc (or (plist-get info :doc)
                    (and (plist-get info :missing) "当前 Emacs 中未定义该符号")
                    "（无文档字符串）")))
      (list :title (format "ƒ %s" name)
            :kind (or (plist-get info :kind) "符号")
            :body (if sig (format "%s\n%s" sig doc) doc)
            :on-open (lambda () (etaf-md-assets-open-symbol session name)))))
   ((and (stringp help)
         (string-match "\\`\\[\\[\\([^]#|]+\\)\\(?:#\\([^]|]+\\)\\)?\\]\\]\\'" help))
    (let* ((target (string-trim (match-string 1 help)))
           (anchor (match-string 2 help))
           (dir (or (plist-get session :dir) default-directory))
           (file (cl-find-if #'file-readable-p
                             (list (expand-file-name target dir)
                                   (expand-file-name (concat target ".md") dir)
                                   (expand-file-name (concat target ".markdown") dir))))
           (snippet (if file
                        (with-temp-buffer
                          (insert-file-contents file nil 0 800)
                          (string-trim (buffer-string)))
                      (format "未找到本地文档：%s" target))))
      (list :title (if anchor (format "%s #%s" target anchor) target)
            :kind "双链"
            :body (if (> (length snippet) 360)
                      (concat (substring snippet 0 357) "...")
                    snippet)
            :on-open (when file (lambda () (etaf-md--open-url session file))))))
   ((and (stringp help) (string-prefix-p "#" help))
    (let* ((slug (substring help 1))
           (outline (etaf-md-outline session))
           (idx (cl-position slug outline :key (lambda (e) (nth 2 e)) :test #'equal)))
      (when idx
        (let ((entry (nth idx outline)))
          (list :title (nth 1 entry)
                :kind (format "H%d 锚点" (nth 0 entry))
                :body (format "文内标题锚点 #%s（点击「打开」跳转）" slug)
                :on-open (lambda () (etaf-md-locate session idx)))))))
   ((and (stringp help) (not (string-blank-p help)))
    (let* ((clean (car (split-string help "#")))
           (local (and (not (etaf-md--remote-url-p clean))
                       (etaf-md-assets--safe-path session clean))))
      (cond
       ((and local (file-readable-p local) (not (file-directory-p local)))
        (let ((snippet (with-temp-buffer
                         (insert-file-contents local nil 0 800)
                         (string-trim (buffer-string)))))
          (list :title (file-name-nondirectory local)
                :kind "本地文档"
                :body (if (> (length snippet) 360)
                          (concat (substring snippet 0 357) "...")
                        snippet)
                :on-open (lambda () (etaf-md--open-url session help)))))
       ((etaf-md--remote-url-p help)
        (list :title help :kind "外部链接"
              :body (format "点击「打开」将在系统浏览器中访问 %s" help)
              :on-open (lambda () (etaf-md--open-url session help)))))))))

(defun etaf-md-preview-link ()
  "Preview the link, wiki-link, anchor or Emacs symbol at point in-place."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (help (etaf-md--help-at-point))
         (preview (etaf-md--resolve-link-preview session help))
         (current (etaf-md--read session :link-preview))
         (flush (lambda ()
                  (when-let* ((buf (plist-get session :buffer))
                              (rt (and (buffer-live-p buf)
                                       (etaf-runtime-for-buffer buf))))
                    (etaf-runtime-flush rt)))))
    (cond
     ((and preview current (equal (plist-get current :key) help))
      (etaf-md--write session :link-preview nil)
      (funcall flush)
      (message "已关闭链接预览")
      nil)
     (preview
      (let ((tagged (plist-put (copy-sequence preview) :key help)))
        (etaf-md--write session :link-preview tagged)
        (funcall flush)
        tagged))
     (current
      (etaf-md--write session :link-preview nil)
      (funcall flush)
      (message "已关闭链接预览")
      nil)
     (t
      (message "光标处没有可预览的链接、双链或符号")
      nil))))

;;; ---------------------------------------------------------------------------
;;; Window close, split toggle & application entrypoints
;;; ---------------------------------------------------------------------------

(defun etaf-md--cleanup-source-kill-hook (session)
  "Remove the preview teardown hook from SESSION's source buffer, if live."
  (when-let* ((src (plist-get session :source-buffer))
              ((buffer-live-p src)))
    (with-current-buffer src
      (remove-hook 'kill-buffer-hook #'etaf-md--preview-source-killed t))))

(defun etaf-md-close ()
  "Unmount the current preview, kill its buffer and restore the window cleanly."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (preview-buf (current-buffer))
         (window (or (get-buffer-window preview-buf t) (selected-window)))
         (source-buf (plist-get session :source-buffer))
         (source-win (and (buffer-live-p source-buf)
                          (get-buffer-window source-buf t)))
         (origin-buf (or (let ((ob (plist-get session :origin-buffer)))
                           (and (buffer-live-p ob) (not (eq ob preview-buf)) ob))
                         (and (buffer-live-p source-buf)
                              (not (eq source-buf preview-buf))
                              source-buf))))
    (etaf-md--outline-close session)
    (etaf-md--cleanup-source-kill-hook session)
    (etaf-md--cancel-asset-timer session)
    (etaf-app-close)
    (etaf-doc-live-close-window
     window 'etaf-md-preview-split 'etaf-md-source-split source-win origin-buf)))

(defun etaf-md-toggle-split ()
  "Toggle between single-window full reading view and side-by-side editing."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((session (etaf-md--current-session))
         (preview-buf (current-buffer))
         (preview-win (selected-window))
         (source-buf (etaf-md--source-buffer-for session)))
    (unless (buffer-live-p source-buf)
      (user-error "This preview has no source file or buffer"))
    (etaf-doc-live-toggle-split
     (list :preview-win preview-win
           :source-buf source-buf
           :preview-param 'etaf-md-preview-split
           :source-param 'etaf-md-source-split
           :on-collapse (lambda ()
                          (etaf-md--cleanup-source-kill-hook session)
                          (plist-put session :follow-scroll nil))
           :on-expand (lambda (left-win)
                        (let* ((loc (etaf-md--source-offset-at-point
                                     session preview-buf (point)))
                               (target-pos (etaf-md--target-pos-in-source
                                            source-buf loc)))
                          (plist-put session :source-buffer source-buf)
                          (etaf-md--live-start session source-buf)
                          (with-current-buffer source-buf
                            (add-hook 'kill-buffer-hook
                                      #'etaf-md--preview-source-killed nil t))
                          (with-selected-window left-win
                            (goto-char target-pos)
                            (recenter))
                          (plist-put session :follow-scroll t)))))))

(etaf-define-component etaf-md-app (&key session)
  "Render the markdown preview for SESSION and own its lifecycle."
  :bindings ((preview (or session
                          (signal 'etaf-md-error
                                  '("etaf-md-app needs the :session from `etaf-md-create'"))))
             (structure (etaf-md--ref preview :page-structure))
             (theme (etaf-md--ref preview :theme))
             (mode (etaf-md--ref preview :theme-mode))
             (tokens (etaf-computed
                      (lambda ()
                        (etaf-md-theme-tokens
                         (etaf-value theme)
                         (etaf-md--session-palette preview)))
                      :name 'etaf-md-theme-tokens)))
  :setup
  (progn
    (etaf-theme-provide tokens)
    (when-let* ((rt (etaf-current-runtime))
                (buf (etaf-runtime-buffer rt)))
      (unless (buffer-live-p (plist-get preview :buffer))
        (plist-put preview :buffer buf)
        (etaf-md--schedule-async-assets preview nil)
        (etaf-on-unmounted
         (lambda ()
           (etaf-md--cancel-asset-timer preview)
           (when (eq (plist-get preview :buffer) buf)
             (plist-put preview :buffer nil)))))
      (etaf-watch-effect
       (lambda ()
         (when (etaf-runtime-mounted-p rt)
           (let* ((vp (etaf-runtime-viewport rt))
                  (vw (car-safe vp))
                  (prev-vw (plist-get preview :last-canvas-width)))
             (plist-put preview :last-canvas-width vw)
             (when (and prev-vw vw (not (equal vw prev-vw)))
               (let ((gen (plist-get preview :locate-gen)))
                 (etaf-next-tick
                  (lambda ()
                    (when (eql gen (plist-get preview :locate-gen))
                      (when-let* ((pbuf (plist-get preview :buffer))
                                  ((buffer-live-p pbuf))
                                  (win (get-buffer-window pbuf t)))
                        (let ((anchor (plist-get preview :resize-anchor)))
                          (plist-put preview :resize-anchor nil)
                          (etaf-md--realign-after-resize preview pbuf win anchor)))))))))))
       :name 'etaf-md-viewport-realign))
    (etaf-watch mode
                (lambda (mode _old)
                  (etaf-batch
                    (etaf-md--write preview :theme
                                    (if (eq mode 'auto) (etaf-md-auto-theme) mode))
                    (etaf-md--write preview :theme-source
                                    (if (eq mode 'auto) 'frame 'palette)))
                  (etaf-md--republish preview))
                :immediate t :name 'etaf-md-mode)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme tokens :mode mode
                            :modes etaf-md--surface-modes)))
  :render
  (etaf-md--view-document
   preview (etaf-value structure) (etaf-md--base-env preview)))

(defun etaf-md-view (&optional session)
  "Return the preview View for SESSION."
  (etaf-view (etaf-md-app :session (or session (etaf-md-create :text "")))))

(defun etaf-md--buffer-name-for-session (session)
  "Return the preview buffer name for SESSION."
  (if-let* ((file (plist-get session :file)))
      (etaf-md--buffer-name file)
    "*ETAF Markdown*"))

(defun etaf-md-open (&optional source)
  "Open a full-width Markdown reading view in the current window."
  (interactive
   (list
    (cond
     (current-prefix-arg
      (read-file-name
       "Markdown file: " nil nil t
       (when (and buffer-file-name
                  (string-match-p etaf-md--markdown-file-regexp buffer-file-name))
         (file-relative-name buffer-file-name default-directory))))
     ((and (etaf-app-state) (etaf-ref-p (plist-get (etaf-app-state) :document)))
      (etaf-app-state))
     ((and buffer-file-name
           (string-match-p etaf-md--markdown-file-regexp buffer-file-name))
      (expand-file-name buffer-file-name))
     (t (read-file-name "Markdown file: " nil nil t)))))
  (let* ((origin-buf (current-buffer))
         (origin-pos (point))
         (origin-file (and buffer-file-name
                           (etaf-md--canonical-file buffer-file-name))))
    (if (and (listp source) (etaf-ref-p (plist-get source :document)))
        (let ((existing (plist-get source :buffer)))
          (if (buffer-live-p existing)
              (progn (switch-to-buffer existing) existing)
            (let ((buf (etaf-md--display source
                                         (etaf-md--buffer-name-for-session source))))
              (unless (eq origin-buf buf) (plist-put source :origin-buffer origin-buf))
              buf)))
      (let* ((file (etaf-md--canonical-file source))
             (from-source-p (and origin-file (equal origin-file file)))
             (existing (etaf-md--find-preview-buffer file))
             (buf (if existing
                      (progn (switch-to-buffer existing) existing)
                    (etaf-md--display (etaf-md-create :file file)
                                      (etaf-md--buffer-name file)))))
        (when-let* ((session (and (buffer-live-p buf) (etaf-app-state buf))))
          (unless (eq origin-buf buf) (plist-put session :origin-buffer origin-buf))
          (when (and from-source-p (> origin-pos 1))
            (etaf-md--sync-preview-to-source-pos session origin-buf origin-pos)))
        buf))))

(defun etaf-md--open-preview-split (source-buf)
  "Open a right-side live preview split beside SOURCE-BUF and return its buffer."
  (let ((file (etaf-md--canonical-file (buffer-file-name source-buf))))
    (etaf-doc-live-open-split
     source-buf
     (list :preview-param 'etaf-md-preview-split
           :existing-preview (etaf-md--find-preview-buffer file)
           :open-preview-fn (lambda () (etaf-md-open file))
           :after-open-fn
           (lambda (preview-buf source-win)
             (with-current-buffer source-buf
               (add-hook 'kill-buffer-hook #'etaf-md--preview-source-killed nil t))
             (when-let* ((session (and (buffer-live-p preview-buf)
                                       (etaf-app-state preview-buf))))
               (plist-put session :follow-scroll t)
               (etaf-md--follow-scroll-sync session t source-win)))))))

(defun etaf-md--close-preview-split (source-buf)
  "Close the live preview split attached to SOURCE-BUF, keeping SOURCE-BUF."
  (when-let* ((path (and (buffer-live-p source-buf) (buffer-file-name source-buf)))
              (file (etaf-md--canonical-file path))
              (preview-buf (etaf-md--find-preview-buffer file)))
    (etaf-doc-live-close-split
     source-buf preview-buf 'etaf-md-preview-split 'etaf-md-source-split
     #'etaf-md-close)))

(defun etaf-md--preview-source-killed ()
  "Tear down the live preview split when its source buffer is killed."
  (etaf-md--close-preview-split (current-buffer)))

(defun etaf-md-preview (&optional file)
  "Toggle a live side-by-side ETAF Markdown preview beside the source buffer."
  (interactive
   (list (unless (or (etaf-md--preview-buffer-p) buffer-file-name)
           (read-file-name "Markdown file: " nil nil t))))
  (if (and (null file) (etaf-md--preview-buffer-p))
      (etaf-md-toggle-split)
    (let* ((source-buf (if file
                           (or (find-buffer-visiting file)
                               (find-file-noselect file))
                         (current-buffer)))
           (path (or file (buffer-file-name source-buf))))
      (unless path
        (user-error "Save this buffer to a file before opening a live preview"))
      (let* ((canonical (etaf-md--canonical-file path))
             (existing-preview (etaf-md--find-preview-buffer canonical))
             (source-win (or (get-buffer-window source-buf) (selected-window)))
             (existing-win (and existing-preview
                                (get-buffer-window existing-preview))))
        (if (and (window-live-p existing-win) (not (eq existing-win source-win)))
            (progn (etaf-md--close-preview-split source-buf) nil)
          (etaf-md--open-preview-split source-buf))))))

(defun etaf-md--display (session name)
  "Open SESSION as the application buffer NAME and return that buffer."
  (plist-put session :standalone t)
  (let ((buffer
         (etaf-app-open
          name
          (etaf-view (etaf-md-app :session session :keys etaf-md-keys))
          :app 'etaf-md :state session :mode-line t
          :on-fit (lambda (window) (etaf-md--on-fit session window))
          :background (lambda () (etaf-md--page-background session))
          :on-close (lambda ()
                      (etaf-md--outline-close session)
                      (etaf-md--cleanup-source-kill-hook session)
                      (etaf-md--follow-unregister (plist-get session :file))
                      (plist-put session :resize-anchor nil)
                      (plist-put session :standalone nil)
                      (plist-put session :buffer nil)))))
    (plist-put session :buffer buffer)
    (etaf-md--follow-register session)
    (etaf-md--schedule-async-assets session nil)
    (with-current-buffer buffer
      (add-hook 'kill-buffer-hook
                (lambda ()
                  (etaf-md--outline-close session)
                  (etaf-md--cleanup-source-kill-hook session)
                  (etaf-md--follow-unregister (plist-get session :file)))
                t t)
      (add-hook 'post-command-hook
                (lambda () (etaf-md--sync-active-heading session))
                nil t)
      (add-hook 'window-size-change-functions
                (lambda (&optional _frame-or-win)
                  (when-let* ((buf (plist-get session :buffer))
                              ((buffer-live-p buf))
                              (win (get-buffer-window buf t)))
                    (let ((cols (window-body-width win)))
                      (when (and (null (plist-get session :resize-anchor))
                                 (not (etaf-md--follow-source-window session))
                                 (or (and (plist-get session :fit-cols)
                                          (not (equal cols (plist-get session :fit-cols))))
                                     (and (plist-get session :fit-pixel-width)
                                          (not (equal (window-body-width win t)
                                                      (plist-get session :fit-pixel-width))))))
                        (plist-put session :resize-anchor
                                   (etaf-md--capture-viewport-anchor session buf win))))))
                -10 t)
      (setq-local imenu-create-index-function
                  (lambda ()
                    (let ((outline (etaf-md-outline session)))
                      (mapcar (lambda (cell)
                                (cons (nth 1 (nth (car cell) outline)) (cdr cell)))
                              (etaf-md--heading-positions session))))))
    (etaf-runtime-flush (etaf-runtime-for-buffer buffer))
    buffer))

(provide 'etaf-md-app)
;;; etaf-md-app.el ends here
