;;; tabella-app.el --- Application shell, interactive commands, and headless API -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the Emacs buffer lifecycle (`etaf-app-open' with `:mode-line t'),
;; root keybinding dispatch, public interactive commands (`tabella',
;; `tabella-open', `tabella-close', `tabella-sync', `tabella-capture',
;; `tabella-doctor'), and headless session API.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'tabella-theme)
(require 'tabella-frontmatter)
(require 'tabella-schema)
(require 'tabella-query)
(require 'tabella-store)
(require 'tabella-model)
(require 'tabella-keys)
(require 'tabella-views-shell)
(require 'tabella-actions)

;;; ---------------------------------------------------------------------------
;;; Key Handlers Wiring
;;; ---------------------------------------------------------------------------

(defun tabella--switch-view-index (model index)
  "Switch active Base to its INDEX-th named view."
  (when-let* ((proj (tabella-model-base-projection model))
              (views (alist-get 'views (plist-get proj :base)))
              (view (nth index views)))
    (tabella-model-switch-base-view model (alist-get 'id view))))

(defun tabella--handle-activate-key (model actions)
  "Dispatch `RET' (`tabella-activate') across Palette, Overlays, Table, Board."
  (cond
   ((etaf-value (plist-get model :palette-open))
    (let* ((items (tabella--palette-items model))
           (idx (max 0 (min (max 0 (1- (length items)))
                            (or (etaf-value (plist-get model :palette-idx)) 0)))))
      (when-let* ((item (nth idx items)))
        (funcall (plist-get actions :on-palette-pick) item))))
   ((or (etaf-value (plist-get model :popover))
        (etaf-value (plist-get model :block-menu-open)))
    (tabella--activate-focused (tabella--runtime)))
   (t
    (let* ((rt (tabella--runtime))
           (mounted-p (and rt (etaf-runtime-mounted-p rt)))
           (focused (when mounted-p (etaf-focused-host-ref rt)))
           (reg (when mounted-p (etaf-active-pane rt)))
           (proj (tabella-model-base-projection model)))
      (cond
       ((and mounted-p focused
             (or (memq reg '(sidebar peek))
                 (not (memq focused '(tabella-main tabella-table-vlist)))))
        (tabella--activate-focused rt))
       ((and proj (equal (plist-get proj :view-type) "table"))
        (let* ((sel (etaf-value (plist-get model :table-sel)))
               (ridx (or (plist-get sel :row) 0))
               (cidx (or (plist-get sel :col) 0))
               (rec (nth ridx (plist-get proj :records)))
               (prop (car (nth cidx (plist-get proj :fields)))))
          (if (and rec prop)
              (tabella--activate-table-cell
               model ridx cidx (plist-get rec :id)
               (alist-get 'key prop) (alist-get 'type prop))
            (tabella--activate-focused rt))))
       ((and proj (equal (plist-get proj :view-type) "board"))
        (when-let* ((rec (tabella-model-focused-record model)))
          (tabella-model-open-record model (plist-get rec :id))))
       (t
        (tabella--activate-focused rt)))))))

(defun tabella--handle-archive-key (model)
  "Archive focused record or active page in MODEL with optional confirmation."
  (let ((target (etaf-value (plist-get model :target))))
    (pcase (plist-get target :kind)
      ('base
       (when-let* ((rec (tabella-model-focused-record model)))
         (when (or (not tabella-confirm-archive)
                   (y-or-n-p (format "归档记录「%s」？" (plist-get rec :title))))
           (tabella-model-archive-record model (plist-get rec :id)))))
      ('page
       (when-let* ((pid (plist-get target :id)))
         (when (or (not tabella-confirm-archive)
                   (y-or-n-p "归档当前页面？"))
           (tabella-model-archive-page model pid)))))))

(defun tabella--handle-cycle-calc-key (model)
  "Cycle Calculate statistic on focused Table column in MODEL."
  (when-let* ((proj (tabella-model-base-projection model))
              ((equal (plist-get proj :view-type) "table")))
    (let* ((cols (plist-get proj :fields))
           (cidx (or (plist-get (etaf-value (plist-get model :table-sel)) :col) 0))
           (prop (car (nth (min cidx (max 0 (1- (length cols)))) cols))))
      (when prop
        (tabella-model-cycle-column-calc
         model (alist-get 'id (plist-get proj :base))
         (alist-get 'id (plist-get proj :view))
         (alist-get 'key prop))))))

(defun tabella--handle-toggle-or-step-key (model)
  "Toggle checkbox cell or advance status on focused record in MODEL."
  (when-let* ((rec (tabella-model-focused-record model)))
    (let* ((proj (tabella-model-base-projection model))
           (cols (plist-get proj :fields))
           (cidx (or (plist-get (etaf-value (plist-get model :table-sel)) :col) 0))
           (prop (car (nth cidx cols))))
      (if (and (equal (plist-get proj :view-type) "table")
               prop (equal (alist-get 'type prop) "checkbox"))
          (tabella-model-toggle-record-checkbox
           model (plist-get rec :id) (alist-get 'key prop))
        (tabella-model-advance-record-status model (plist-get rec :id))))))

(defun tabella--build-handlers (model actions)
  "Construct root Host `:keys' handlers plist for MODEL."
  (list
   :refresh (lambda () (tabella-model-refresh model t) (message "Tabella 已增量同步"))
   :theme (lambda ()
            (let* ((cur (etaf-value (plist-get model :theme-mode)))
                   (nxt (pcase cur ('auto 'dark) ('dark 'light) (_ 'auto))))
              (etaf-set-value (plist-get model :theme-mode) nxt)
              (message "Tabella 主题：%s" nxt)))
   :search (plist-get actions :on-search-toggle)
   :close (lambda () (tabella-close))
   'tabella-command-palette (plist-get actions :on-open-palette)
   'tabella-toggle-sidebar (plist-get actions :on-toggle-sidebar)
   'tabella-go-back (lambda () (tabella-model-go-back model))
   'tabella-go-forward (lambda () (tabella-model-go-forward model))
   'tabella-narrower-page
   (lambda ()
     (etaf-set-value (plist-get model :reading-width)
                     (max 56 (- (etaf-value (plist-get model :reading-width)) 6))))
   'tabella-wider-page
   (lambda ()
     (etaf-set-value (plist-get model :reading-width)
                     (min 116 (+ (etaf-value (plist-get model :reading-width)) 6))))
   'tabella-view-1 (lambda () (tabella--switch-view-index model 0))
   'tabella-view-2 (lambda () (tabella--switch-view-index model 1))
   'tabella-view-3 (lambda () (tabella--switch-view-index model 2))
   'tabella-next-item (lambda () (tabella--handle-direction model 'down))
   'tabella-prev-item (lambda () (tabella--handle-direction model 'up))
   'tabella-prev-col (lambda () (tabella--handle-direction model 'left))
   'tabella-next-col (lambda () (tabella--handle-direction model 'right))
   'tabella-board-move-left (lambda () (tabella-model-move-board-card model -1))
   'tabella-board-move-right (lambda () (tabella-model-move-board-card model 1))
   'tabella-activate (lambda () (tabella--handle-activate-key model actions))
   'tabella-open-peek
   (lambda ()
     (when-let* ((rec (tabella-model-focused-record model)))
       (tabella-model-open-record model (plist-get rec :id))))
   'tabella-cycle-peek (lambda () (tabella-model-cycle-peek-style model))
   'tabella-edit-source (lambda () (tabella--open-source-buffer model nil nil))
   'tabella-toggle-split (lambda () (tabella--open-source-buffer model nil t))
   'tabella-add
   (lambda ()
     (pcase (plist-get (etaf-value (plist-get model :target)) :kind)
       ('page (etaf-set-value (plist-get model :block-menu-open) t))
       ('base (funcall (plist-get actions :on-start-draft) nil))
       (_ (funcall (plist-get actions :on-new-page)))))
   'tabella-add-base-or-col
   (lambda ()
     (let ((target (etaf-value (plist-get model :target))))
       (if (eq (plist-get target :kind) 'base)
           (funcall (plist-get actions :on-add-prop) (plist-get target :id))
         (funcall (plist-get actions :on-new-base)))))
   'tabella-capture (lambda () (call-interactively #'tabella-capture))
   'tabella-toggle-or-step (lambda () (tabella--handle-toggle-or-step-key model))
   'tabella-materialize
   (lambda ()
     (when-let* ((rec (tabella-model-focused-record model)))
       (let ((rel (tabella-model-materialize-record model (plist-get rec :id))))
         (message "已物化为页面：%s" rel))))
   'tabella-filter (plist-get actions :on-filter)
   'tabella-sort (plist-get actions :on-sort)
   'tabella-toggle-hidden (plist-get actions :on-toggle-hidden)
   'tabella-cycle-calc (lambda () (tabella--handle-cycle-calc-key model))
   'tabella-toggle-pin (plist-get actions :on-toggle-pin)
   'tabella-archive (lambda () (tabella--handle-archive-key model))
   'tabella-undo
   (lambda ()
     (if (tabella-model-undo model)
         (message "已撤销上次变更")
       (message "没有可撤销的操作")))))

;;; ---------------------------------------------------------------------------
;;; Public Interactive Commands & Headless API
;;; ---------------------------------------------------------------------------

;;;###autoload
(defun tabella-open (&optional directory mount-options)
  "Open Tabella workspace at DIRECTORY and return its mounted buffer.
DIRECTORY defaults to `tabella-default-workspace'.  MOUNT-OPTIONS is forwarded
to `etaf-app-open' for tests and scripts pinning viewport dimensions."
  (interactive)
  (let* ((dir (or directory tabella-default-workspace))
         (model (tabella-model-create dir))
         (actions (tabella--build-actions model))
         (keys (tabella-build-keys (tabella--build-handlers model actions))))
    (when (consp mount-options)
      (when-let* ((vw (plist-get mount-options :viewport-width)))
        (etaf-set-value (plist-get model :width-px) vw)
        (etaf-set-value (plist-get model :width)
                        (max 40 (if (>= vw 320) (/ vw 8) vw))))
      (when-let* ((vh (plist-get mount-options :viewport-height)))
        (etaf-set-value (plist-get model :height)
                        (max 12 (if (> vh 120) (/ vh 16) vh)))))
    (let ((buffer
           (etaf-app-open
            tabella-buffer-name
            (tabella-view-root model keys tabella-help-notes actions)
            :app 'tabella
            :state model
            :mode-line t
            :cursor nil
            :mount-options mount-options
            :on-fit (lambda (window)
                      (when (and window (not (consp mount-options)))
                        (tabella--sync-window model window)))
            :on-close (lambda () (tabella-model-release model)))))
      (tabella--prepare-buffer buffer)
      (when (and (not (consp mount-options)) (buffer-live-p buffer))
        (when-let* ((win (or (get-buffer-window buffer t) (selected-window))))
          (with-current-buffer buffer
            (tabella--sync-window model win))))
      (tabella--focus-ref (tabella--runtime buffer) 'tabella-main)
      buffer)))

;;;###autoload
(defun tabella (&optional directory)
  "Open the Tabella workspace at DIRECTORY (alias of `tabella-open')."
  (interactive)
  (tabella-open directory))

;;;###autoload
(defun tabella-close ()
  "Close the Tabella workspace buffer."
  (interactive)
  (if (etaf-app-buffer tabella-buffer-name)
      (etaf-app-close tabella-buffer-name)
    (if-let* ((buf (get-buffer tabella-buffer-name)))
        (kill-buffer buf)
      (user-error "Tabella 未打开"))))

;;;###autoload
(defun tabella-sync (&optional directory)
  "Incrementally sync Tabella workspace disk files into SQLite index."
  (interactive)
  (let ((model (if directory
                   (tabella-model-create directory nil)
                 (tabella--current))))
    (unwind-protect
        (tabella-model-refresh model t)
      (when directory (tabella-model-release model)))))

;;;###autoload
(defun tabella-capture (title &optional base-id)
  "Quickly capture TITLE into BASE-ID (or as a new Page when BASE-ID is nil)."
  (interactive
   (let* ((model (tabella--current))
          (snap (etaf-value (plist-get model :snapshot)))
          (bases (plist-get snap :bases))
          (title (string-trim (read-string "Tabella 快记标题：")))
          (choices (cons "(新建独立页面)"
                         (mapcar (lambda (b) (alist-get 'title b)) bases)))
          (pick (completing-read "投递位置：" choices nil t))
          (bid (unless (equal pick "(新建独立页面)")
                 (alist-get 'id (seq-find (lambda (b)
                                            (equal (alist-get 'title b) pick))
                                          bases)))))
     (list title bid)))
  (let ((model (tabella--current)))
    (when (string-empty-p (string-trim (or title "")))
      (user-error "标题不能为空"))
    (if base-id
        (tabella-model-create-record model base-id title)
      (tabella-model-create-page model title))))

;;;###autoload
(defun tabella-doctor (&optional directory)
  "Return capability facts about Tabella workspace DIRECTORY as a plist."
  (interactive)
  (let* ((dir (expand-file-name (or directory tabella-default-workspace)))
         (db (expand-file-name ".tabella/index.sqlite3" dir))
         (db-ok (etaf-db-available-p))
         (typeset-ok (and (fboundp 'etaf-doc-typeset-available-p)
                          (etaf-doc-typeset-available-p))))
    (list :workspace dir
          :exists (file-directory-p dir)
          :index-exists (file-exists-p db)
          :sqlite db-ok
          :typeset-native typeset-ok)))

;;; ---------------------------------------------------------------------------
;;; Headless Public Data & Session API (for ERT tests and local AI Agents)
;;; ---------------------------------------------------------------------------

(defun tabella-create (&rest options)
  "Create a headless Tabella session from OPTIONS plist (`:workspace', `:seed')."
  (tabella-model-create (plist-get options :workspace)
                        (plist-get options :seed)))

(defun tabella-view (session)
  "Return mountable ETAF root View for headless SESSION."
  (let* ((actions (tabella--build-actions session))
         (keys (tabella-build-keys (tabella--build-handlers session actions))))
    (tabella-view-root session keys tabella-help-notes actions)))

(defun tabella-bases (session)
  "Return detached list of active Base summary plists in SESSION."
  (let ((snap (etaf-value (plist-get session :snapshot))))
    (mapcar (lambda (b)
              (list :id (alist-get 'id b)
                    :title (alist-get 'title b)
                    :slug (alist-get 'slug b)
                    :description (alist-get 'description b)))
            (seq-remove (lambda (b) (eq (alist-get 'archived b) t))
                        (plist-get snap :bases)))))

(defun tabella-pages (session)
  "Return detached list of active Page summary plists in SESSION."
  (let ((snap (etaf-value (plist-get session :snapshot))))
    (mapcar (lambda (p)
              (list :id (plist-get p :id)
                    :title (plist-get p :title)
                    :parent-id (plist-get p :parent-id)
                    :relpath (plist-get p :relpath)))
            (seq-remove (lambda (p) (plist-get p :archived))
                        (plist-get snap :pages)))))

(defun tabella-state (session)
  "Return public read-only state snapshot plist of SESSION."
  (let ((snap (etaf-value (plist-get session :snapshot)))
        (bases (tabella-bases session))
        (pages (tabella-pages session)))
    (list :workspace (alist-get 'name (plist-get snap :workspace))
          :target (etaf-value (plist-get session :target))
          :peek (when-let* ((pk (etaf-value (plist-get session :peek))))
                  (list :record-id (plist-get pk :record-id)
                        :base-id (plist-get pk :base-id)
                        :style (plist-get pk :style)))
          :pages (length pages)
          :bases (length bases)
          :records (length (seq-remove (lambda (r) (plist-get r :archived))
                                       (plist-get snap :records)))
          :base-list bases
          :page-list pages
          :theme-mode (etaf-value (plist-get session :theme-mode)))))

(defun tabella-destroy (session)
  "Release store resources held by headless SESSION."
  (tabella-model-release session))

(defun tabella-create-page (session title &optional parent-id body props)
  "Create a Markdown page titled TITLE in SESSION and return its ID."
  (tabella-model-create-page session title parent-id body props))

(defun tabella-create-base (session title &optional description)
  "Create a Base titled TITLE in SESSION and return its ID."
  (tabella-model-create-base session title description))

(defun tabella-add-property (session base-id name &optional type)
  "Add property column NAME of TYPE (default `\"text\"') to BASE-ID and return key."
  (tabella-model-add-property session base-id name (or type "text")))

(defun tabella-create-record (session base-id title &optional values)
  "Create a lightweight record in BASE-ID of SESSION and return its ID."
  (tabella-model-create-record session base-id title values))

(defun tabella-update-record (session record-id key value)
  "Update property KEY of RECORD-ID in SESSION to VALUE."
  (tabella-model-update-record-field session record-id key value))

(defun tabella-materialize-record (session record-id &optional initial-body)
  "Atomically materialize light RECORD-ID to Markdown file in SESSION."
  (tabella-model-materialize-record session record-id initial-body))

(defun tabella-query-base (session base-id &optional view-id)
  "Return filtered, sorted, grouped, and calculated projection for BASE-ID."
  (tabella-model-base-projection session base-id view-id))

(defun tabella-calculate-column (session base-id key calc-type)
  "Compute CALC-TYPE over active records of BASE-ID for property KEY."
  (let* ((snap (etaf-value (plist-get session :snapshot)))
         (base (tabella-model--find-base snap base-id))
         (prop (and base (tabella-schema-find-property base key)))
         (recs (seq-filter
                (lambda (r)
                  (and (equal (plist-get r :base-id) base-id)
                       (not (plist-get r :archived))))
                (plist-get snap :records))))
    (and prop (tabella-query-calculate recs prop calc-type))))

(provide 'tabella-app)
;;; tabella-app.el ends here
