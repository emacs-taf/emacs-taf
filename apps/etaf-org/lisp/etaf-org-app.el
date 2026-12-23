;;; etaf-org-app.el --- Application shell and entry points of etaf-org -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Split management (`etaf-org-close', `etaf-org-toggle-split'), the
;; `etaf-org-app' root component, `etaf-org-view', `etaf-org-open', and
;; `etaf-org-preview' entry points.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-model)
(require 'etaf-org-views)
(require 'etaf-org-nodes)
(require 'etaf-org-widgets)
(require 'etaf-org-widgets-org)
(require 'etaf-org-live)
(require 'etaf-org-app-commands)

;;; Split management, `etaf-org-close', `etaf-org-toggle-split', `etaf-org-preview'
;;; ---------------------------------------------------------------------------

(defun etaf-org--cleanup-source-kill-hook (session)
  "Remove our source kill-buffer hook registered for SESSION."
  (when-let* ((src (plist-get session :source-buffer))
              ((buffer-live-p src)))
    (with-current-buffer src
      (remove-hook 'kill-buffer-hook #'etaf-org--preview-source-killed t))))

(defun etaf-org-close ()
  "Unmount preview and restore windows cleanly."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (etaf-org--current-session))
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
    (etaf-org--outline-close session)
    (etaf-org--cleanup-source-kill-hook session)
    (etaf-org--set-follow-scroll session nil)
    (etaf-app-close)
    (etaf-doc-live-close-window
     window 'etaf-org-preview-split 'etaf-org-source-split source-win origin-buf)))

(defun etaf-org-toggle-split ()
  "Toggle single-window full reading view and side-by-side editing (`v')."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((session (etaf-org--current-session))
         (preview-win (selected-window))
         (source-buf (etaf-org--source-buffer-for session)))
    (unless (buffer-live-p source-buf)
      (user-error "此会话没有关联的 Org 源码文件或 buffer"))
    (prog1
        (etaf-doc-live-toggle-split
         (list :preview-win preview-win
               :source-buf source-buf
               :preview-param 'etaf-org-preview-split
               :source-param 'etaf-org-source-split
               :on-collapse (lambda ()
                              (etaf-org--cleanup-source-kill-hook session)
                              (etaf-org--set-follow-scroll session nil))
               :on-expand (lambda (left-win)
                            (let ((line (etaf-org--source-line-at-point session)))
                              (etaf-org--live-register session source-buf)
                              (with-current-buffer source-buf
                                (add-hook 'kill-buffer-hook
                                          #'etaf-org--preview-source-killed nil t))
                              (with-selected-window left-win
                                (goto-char (point-min))
                                (forward-line (max 0 (1- line)))
                                (recenter))
                              (etaf-org--set-follow-scroll session t)))))
      (when (window-live-p preview-win)
        (etaf-org--fit-width session preview-win)
        (etaf-org--flush session)))))

;;; ---------------------------------------------------------------------------
;;; Window fitting
;;; ---------------------------------------------------------------------------

(defun etaf-org--watch-viewport-realign (session rt)
  "Install reactive viewport-width resize realignment watcher on RT for SESSION."
  (etaf-watch-effect
   (lambda ()
     (when (etaf-runtime-mounted-p rt)
       (let* ((vp (etaf-runtime-viewport rt))
              (vw (car-safe vp))
              (prev-vw (plist-get session :last-canvas-width)))
         (plist-put session :last-canvas-width vw)
         (when (and prev-vw vw (not (equal vw prev-vw)))
           (let ((gen (plist-get session :locate-gen)))
             (etaf-next-tick
              (lambda ()
                (when (eql gen (plist-get session :locate-gen))
                  (when-let* ((pbuf (plist-get session :buffer))
                              ((buffer-live-p pbuf))
                              (win (get-buffer-window pbuf t)))
                    (let ((anchor (plist-get session :resize-anchor-line)))
                      (plist-put session :resize-anchor-line nil)
                      (etaf-org--realign-after-resize session win anchor)))))))))))
   :name 'etaf-org-viewport-realign))

(defun etaf-org--app-render-env (session)
  "Return ENV for SESSION fitted to embedded runtime canvas width if needed."
  (let* ((env (etaf-org--env session))
         (rt (and (not (plist-get session :standalone))
                  (etaf-current-runtime)))
         (cols (when (and rt (etaf-runtime-mounted-p rt))
                 (condition-case _err
                     (etaf-canvas-columns rt)
                   ((arith-error wrong-type-argument) nil)))))
    (if (and (integerp cols) (> cols 0))
        (let* ((gutter (* 2 etaf-org--measure-gutter))
               (fitted (min (or (plist-get env :width) 92)
                            (max 16 (- cols gutter)))))
          (if (eql fitted (plist-get env :width))
              env
            (plist-put (copy-sequence env) :width fitted)))
      env)))

(etaf-define-component etaf-org-app (&key session)
  "Render the Org preview for SESSION and own its theme surface."
  :bindings ((document (etaf-org--ref session :document))
             (mode (etaf-org--ref session :theme-mode))
             (tokens (etaf-computed
                      (lambda ()
                        (etaf-org-theme-tokens
                         (etaf-org--session-palette session)))
                      :name 'etaf-org-theme-tokens)))
  :setup
  (progn
    (etaf-theme-provide tokens)
    (when-let* ((rt (etaf-current-runtime))
                (buf (etaf-runtime-buffer rt)))
      (unless (buffer-live-p (plist-get session :buffer))
        (plist-put session :buffer buf)
        (etaf-org--request-async-assets session)
        (etaf-on-unmounted
         (lambda ()
           (etaf-org-assets-cancel-session session)
           (when (eq (plist-get session :buffer) buf)
             (plist-put session :buffer nil)))))
      (etaf-org--watch-viewport-realign session rt))
    (etaf-watch mode
                (lambda (new-mode _old)
                  (let ((auto (eq new-mode 'auto)))
                    (etaf-batch
                      (etaf-org--write session :theme
                                       (if auto (etaf-appearance) new-mode))
                      (etaf-org--write session :theme-source
                                       (if auto 'frame 'palette)))
                    (etaf-org--republish-theme session)))
                :immediate nil :name 'etaf-org-mode)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme tokens :mode mode
                            :modes etaf-org--surface-modes)))
  :render
  (etaf-org--view-document
   (etaf-value document)
   (etaf-org--app-render-env session)))

(defun etaf-org-view (&optional session)
  "Return the preview View for SESSION (defaulting to a fresh empty session).
Not an interactive command; pass a session from `etaf-org-create' to embed an
Org document in any ETAF layout via `etaf-mount'."
  (let ((s (or session (etaf-org-create :text ""))))
    (unless (plist-get s :open-file)
      (plist-put s :open-file #'etaf-org-open))
    (etaf-view (etaf-org-app :session s))))

(defun etaf-org--sync-preview-to-source-line (session line)
  "Position SESSION's preview buffer near 1-based source LINE."
  (when (and session (integerp line) (> line 1))
    (let* ((preview-buf (plist-get session :buffer))
           (win (and (buffer-live-p preview-buf)
                     (get-buffer-window preview-buf t)))
           (target (etaf-org--position-for-source-line session line)))
      (when (and (buffer-live-p preview-buf) (integerp target))
        (with-current-buffer preview-buf
          (let ((bol (save-excursion (goto-char target) (line-beginning-position))))
            (goto-char bol)
            (when (window-live-p win)
              (set-window-point win bol)
              (with-selected-window win (recenter)))))))))

(defun etaf-org--display (session name &optional source-buffer)
  "Mount SESSION into application buffer NAME (linked to SOURCE-BUFFER)."
  (plist-put session :standalone t)
  (unless (plist-get session :open-file)
    (plist-put session :open-file #'etaf-org-open))
  (let* ((cleanup (lambda ()
                    (etaf-org--outline-close session)
                    (etaf-org--cleanup-source-kill-hook session)
                    (etaf-org--set-follow-scroll session nil)
                    (etaf-org--live-unregister session)
                    (etaf-org--follow-unregister (plist-get session :file) session)
                    (etaf-org-assets-cancel-session session)
                    (plist-put session :standalone nil)
                    (plist-put session :buffer nil)))
         (buffer
          (etaf-app-open
           name
           (etaf-view (etaf-org-app :session session
                                    :keys etaf-org-keys))
           :state session
           :meta (list :app 'etaf-org
                       :kind 'document
                       :uri (plist-get session :file)
                       :title (etaf-org--ref session :title))
           :mode-line t
           :background (lambda () (etaf-org--page-background session))
           :on-fit (lambda (window)
                     (plist-put session :buffer (current-buffer))
                     (etaf-org--fit-width session window))
           :on-close cleanup)))
    (plist-put session :buffer buffer)
    (let ((source (or (and (buffer-live-p source-buffer) source-buffer)
                      (and (plist-get session :file)
                           (find-buffer-visiting (plist-get session :file))))))
      (when (and (null source)
                 (derived-mode-p 'org-mode)
                 buffer-file-name
                 (plist-get session :file)
                 (equal (etaf-org--canonical-file buffer-file-name)
                        (etaf-org--canonical-file (plist-get session :file))))
        (setq source (current-buffer)))
      (etaf-org--live-register session source))
    (etaf-org--follow-register session)
    (etaf-org--request-async-assets session)
    (with-current-buffer buffer
      (add-hook 'kill-buffer-hook cleanup t t)
      (add-hook 'window-size-change-functions
                (lambda (&optional _frame-or-win)
                  (when-let* ((buf (plist-get session :buffer))
                              ((buffer-live-p buf))
                              (win (get-buffer-window buf t)))
                    (let ((cols (window-body-width win)))
                      (when (and (null (plist-get session :resize-anchor-line))
                                 (not (equal cols (plist-get session :fit-body))))
                        (plist-put session :resize-anchor-line
                                   (with-current-buffer buf
                                     (save-excursion
                                       (goto-char (window-start win))
                                       (etaf-org--source-line-at-point session))))))))
                -10 t)
      (add-hook 'window-configuration-change-hook
                (lambda ()
                  (when (etaf-org--read session :toc-open)
                    (let ((tbuf (plist-get session :toc-buffer)))
                      (unless (and (buffer-live-p tbuf)
                                   (get-buffer-window tbuf t))
                        (etaf-org--write session :toc-open nil)))))
                nil t)
      (add-hook 'post-command-hook
                (lambda () (etaf-org--sync-active-section session))
                nil t)
      (setq-local imenu-create-index-function
                  (lambda ()
                    (let ((outline (etaf-org-outline session)))
                      (cl-loop for entry in outline
                               for position = (etaf-org--position session (nth 2 entry))
                               when position
                               collect (cons (nth 1 entry) position))))))
    (etaf-runtime-flush (etaf-runtime-for-buffer buffer))
    buffer))

(defun etaf-org--open-file-path (source origin-buf origin-line origin-file)
  "Open Org file path SOURCE from ORIGIN-BUF/ORIGIN-LINE/ORIGIN-FILE."
  (let* ((file (etaf-org--canonical-file (expand-file-name source)))
         (from-source-p (and origin-file (equal origin-file file)))
         (visiting (or (when from-source-p origin-buf)
                       (find-buffer-visiting file)))
         (existing (etaf-org--find-preview-buffer-for-file file))
         (buf (if (and existing (buffer-live-p existing))
                  (progn (switch-to-buffer existing) existing)
                (let ((session
                       (if (and (buffer-live-p visiting)
                                (buffer-modified-p visiting))
                           (etaf-org-create
                            :file file
                            :text (with-current-buffer visiting
                                    (save-restriction
                                      (widen)
                                      (buffer-substring-no-properties
                                       (point-min) (point-max)))))
                         (etaf-org-create :file file))))
                  (etaf-org--display session (etaf-org--buffer-name file) visiting)))))
    (when-let* ((session (and (buffer-live-p buf) (etaf-app-state buf))))
      (unless (eq origin-buf buf)
        (plist-put session :origin-buffer origin-buf))
      (when (and from-source-p (> origin-line 1))
        (etaf-org--sync-preview-to-source-line session origin-line)))
    buf))

;;; Autoloaded from `etaf-org.el' so the full package loads before first call.
(defun etaf-org-open (&optional source)
  "Open a full-width Org reading view in the current window.
SOURCE is a file path, a session from `etaf-org-create', or nil to prompt.
Interactively, when the current buffer visits an `.org' file (or is an
`org-mode' buffer) and no prefix argument is given, opens it directly in the
current window without prompting or splitting, synced to the current source
line; with `C-u' or from any non-Org buffer, prompts for a file.  Reuses an
existing preview buffer visiting the same canonical file and returns it."
  (interactive
   (list
    (cond
     (current-prefix-arg
      (read-file-name
       "Org file: " nil nil t
       (when (and buffer-file-name
                  (string-match-p etaf-org--org-file-regexp buffer-file-name))
         (file-relative-name buffer-file-name default-directory))))
     ((etaf-org--preview-buffer-p)
      (etaf-app-state))
     ((and buffer-file-name
           (string-match-p etaf-org--org-file-regexp buffer-file-name))
      (expand-file-name buffer-file-name))
     ((derived-mode-p 'org-mode)
      (current-buffer))
     (t
      (read-file-name "Org file: " nil nil t)))))
  (let* ((origin-buf (current-buffer))
         (origin-line (line-number-at-pos (point)))
         (origin-file (and buffer-file-name
                           (etaf-org--canonical-file buffer-file-name))))
    (cond
     ;; Existing session passed directly.
     ((and (listp source) (etaf-ref-p (plist-get source :document)))
      (let ((existing (plist-get source :buffer)))
        (if (buffer-live-p existing)
            (progn (switch-to-buffer existing) existing)
          (let ((buf (etaf-org--display source
                                        (etaf-org--buffer-name-for-session source))))
            (unless (eq origin-buf buf)
              (plist-put source :origin-buffer origin-buf))
            buf))))
     ;; Unsaved Org buffer passed directly.
     ((bufferp source)
      (let* ((existing (etaf-org--find-preview-buffer-for-source source))
             (buf (if (and existing (buffer-live-p existing))
                      (progn (switch-to-buffer existing) existing)
                    (let* ((text (with-current-buffer source
                                   (buffer-substring-no-properties (point-min) (point-max))))
                           (session (etaf-org-create :text text :title (buffer-name source)))
                           (name (format "*ETAF Org: %s*" (buffer-name source))))
                      (etaf-org--display session name source)))))
        (when-let* ((session (and (buffer-live-p buf) (etaf-app-state buf))))
          (unless (eq origin-buf buf)
            (plist-put session :origin-buffer origin-buf))
          (when (and (eq origin-buf source) (> origin-line 1))
            (etaf-org--sync-preview-to-source-line session origin-line)))
        buf))
     ;; File path.
     (t
      (etaf-org--open-file-path source origin-buf origin-line origin-file)))))

(defun etaf-org--open-preview-split (source-buf)
  "Open a right-side live preview split beside SOURCE-BUF and return its buffer."
  (let ((file (and (buffer-file-name source-buf)
                   (etaf-org--canonical-file (buffer-file-name source-buf)))))
    (etaf-doc-live-open-split
     source-buf
     (list :preview-param 'etaf-org-preview-split
           :existing-preview (etaf-org--find-preview-buffer-for-source source-buf)
           :open-preview-fn (lambda () (etaf-org-open (or file source-buf)))
           :after-open-fn
           (lambda (preview-buf source-win)
             (with-current-buffer source-buf
               (add-hook 'kill-buffer-hook #'etaf-org--preview-source-killed nil t))
             (when-let* ((session (and (buffer-live-p preview-buf)
                                       (etaf-app-state preview-buf))))
               (unless (eq (plist-get session :source-buffer) source-buf)
                 (etaf-org--live-register session source-buf))
               (when-let* ((pwin (get-buffer-window preview-buf t)))
                 (etaf-org--fit-width session pwin)
                 (etaf-org--flush session))
               (etaf-org--set-follow-scroll session t)
               (etaf-org--sync-preview-scroll session t source-win)))))))

(defun etaf-org--close-preview-split (source-buf)
  "Close the live preview split attached to SOURCE-BUF, keeping SOURCE-BUF."
  (when-let* ((preview-buf (etaf-org--find-preview-buffer-for-source source-buf))
              ((buffer-live-p preview-buf)))
    (etaf-doc-live-close-split
     source-buf preview-buf 'etaf-org-preview-split 'etaf-org-source-split
     #'etaf-org-close)))

(defun etaf-org--preview-source-killed ()
  "Tear down the live preview split when its source buffer is killed."
  (etaf-org--close-preview-split (current-buffer)))

;;; Autoloaded from `etaf-org.el' alongside `etaf-org-open'.
(defun etaf-org-preview (&optional file)
  "Toggle a live side-by-side ETAF Org preview beside the source buffer.
When called from a preview buffer with no FILE, delegates to
`etaf-org-toggle-split'.  Otherwise previews FILE (defaulting to the current
buffer's visited file or Org buffer, or prompting interactively when the buffer
visits none): if a live preview window is already visible beside the source
window, closes it and removes only the split it created; otherwise opens a
non-destructive right split without closing unrelated panes, enables
proportional follow-scroll synced to the current source line, and leaves point
in the source buffer.  Returns the preview buffer when opened, or nil when
closed."
  (interactive
   (list
    (unless (or (etaf-org--preview-buffer-p)
                buffer-file-name
                (derived-mode-p 'org-mode))
      (read-file-name "Org file: " nil nil t))))
  (if (and (null file) (etaf-org--preview-buffer-p))
      (etaf-org-toggle-split)
    (let* ((source-buf (if file
                           (or (find-buffer-visiting file)
                               (find-file-noselect file))
                         (current-buffer)))
           (path (or file (buffer-file-name source-buf))))
      (unless (or path (with-current-buffer source-buf (derived-mode-p 'org-mode)))
        (user-error "Save this buffer to an .org file before opening a live preview"))
      (let* ((existing-preview (etaf-org--find-preview-buffer-for-source source-buf))
             (source-win (or (get-buffer-window source-buf) (selected-window)))
             (existing-win (and existing-preview
                                (get-buffer-window existing-preview))))
        (if (and (window-live-p existing-win)
                 (not (eq existing-win source-win)))
            (progn
              (etaf-org--close-preview-split source-buf)
              nil)
          (etaf-org--open-preview-split source-buf))))))

(provide 'etaf-org-app)
;;; etaf-org-app.el ends here
