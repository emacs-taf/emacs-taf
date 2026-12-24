;;; tabella-actions.el --- Runtime helpers, source sync, and UI action builders -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Buffer/runtime lifecycle helpers (zero silent error swallowers), native
;; Markdown source jumping (`e') and live split-preview (`v'), property picker
;; dispatch, and decomposed UI action builders for Tabella.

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

(defcustom tabella-buffer-name "*Tabella*"
  "Buffer name of the mounted Tabella workspace."
  :type 'string
  :group 'tabella)

(defvar-local tabella--linked-app-buffer nil
  "When set in a Markdown source buffer, points back to its Tabella buffer.")

(defun tabella--find-live-model (&optional model)
  "Return MODEL or live Tabella buffer model, or nil when closed."
  (or model
      (let ((state (etaf-app-state)))
        (and (listp state) (plist-get state :store) state))
      (when-let* ((buf (get-buffer tabella-buffer-name))
                  ((buffer-live-p buf)))
        (with-current-buffer buf
          (let ((state (etaf-app-state)))
            (and (listp state) (plist-get state :store) state))))))

(defun tabella--current (&optional model)
  "Return MODEL or buffer-local Tabella model, signaling outside Tabella."
  (or (tabella--find-live-model model)
      (user-error "Tabella 尚未打开，请先运行 M-x tabella")))

(defun tabella--runtime (&optional buffer)
  "Return ETAF runtime for BUFFER (default `*Tabella*'), or nil."
  (let ((buf (or buffer (get-buffer tabella-buffer-name) (current-buffer))))
    (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))

(defun tabella--focus-ref (rt ref)
  "Focus REF in mounted runtime RT when REF names a live Host."
  (when (and rt (etaf-runtime-mounted-p rt))
    (etaf-runtime-flush rt)
    (when (etaf-host-ref-live-p rt ref)
      (etaf-focus rt ref))))

(defun tabella--begin-input (ref)
  "Flush mounted Tabella runtime and begin editing text input REF."
  (when-let* ((rt (tabella--runtime)))
    (when (etaf-runtime-mounted-p rt)
      (etaf-runtime-flush rt)
      (etaf-text-input-begin rt ref))))

(defun tabella--end-text-input ()
  "End any active `etaf-text-input' session in Tabella cleanly."
  (when-let* ((rt (tabella--runtime)))
    (when (and (etaf-runtime-mounted-p rt)
               (etaf-text-input-active-p rt))
      (etaf-text-input-end 'blur))))

(defun tabella--activate-focused (rt)
  "Activate focused live Host in mounted runtime RT when interactive."
  (when (and rt (etaf-runtime-mounted-p rt))
    (let ((fref (etaf-focused-host-ref rt)))
      (when (or (null fref) (etaf-host-ref-live-p rt fref))
        (condition-case nil
            (etaf-activate rt)
          (user-error nil))))))

(defun tabella--prepare-buffer (buffer)
  "Configure display table hygiene and clean 1px right fringe on BUFFER."
  (with-current-buffer buffer
    (setq-local cursor-type nil)
    (let ((table (if buffer-display-table
                     (copy-sequence buffer-display-table)
                   (if standard-display-table
                       (copy-sequence standard-display-table)
                     (make-display-table)))))
      (set-display-table-slot table 'truncation ?\s)
      (setq-local buffer-display-table table))
    (when-let* ((win (get-buffer-window buffer t)))
      (set-window-fringes win 0 1 nil t))))

(defun tabella--sync-window (model window)
  "Sync MODEL viewport cols/rows/px from WINDOW."
  (when (window-live-p window)
    (let* ((rt (tabella--runtime (window-buffer window)))
           (mounted-p (and rt (etaf-runtime-mounted-p rt)))
           (metrics (when mounted-p (etaf-display-metrics rt)))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (/ (window-body-width window t)
                             (max 1 (window-body-width window))))))
           (lh (max 1 (or (plist-get metrics :line-height)
                          (/ (window-body-height window t)
                             (max 1 (window-body-height window))))))
           (vp (when mounted-p (etaf-runtime-window-viewport rt)))
           (w-px (or (car-safe vp) (window-body-width window t)))
           (h-px (window-body-height window t))
           (cols (max 40 (/ w-px cw)))
           (rows (max 12 (1- (floor h-px lh)))))
      (etaf-batch
       (etaf-set-value (plist-get model :width) cols)
       (etaf-set-value (plist-get model :width-px) w-px)
       (etaf-set-value (plist-get model :height) rows)))))

;;; ---------------------------------------------------------------------------
;;; Native Markdown Editing (`e') & Live Split Preview (`v')
;;; ---------------------------------------------------------------------------

(defun tabella--on-source-saved ()
  "Buffer-local `after-save-hook' that incrementally refreshes Tabella."
  (when (buffer-live-p tabella--linked-app-buffer)
    (with-current-buffer tabella--linked-app-buffer
      (when-let* ((model (etaf-app-state))
                  ((listp model))
                  ((plist-get model :store)))
        (tabella-model-refresh model)))))

(defun tabella--resolve-source-file (model &optional entity-id)
  "Resolve absolute `.md' path for ENTITY-ID (materializing light rows)."
  (let* ((store (plist-get model :store))
         (snap (etaf-value (plist-get model :snapshot)))
         (peek (etaf-value (plist-get model :peek)))
         (target (etaf-value (plist-get model :target)))
         (eid (or entity-id
                  (and peek (plist-get peek :record-id))
                  (and (eq (plist-get target :kind) 'page) (plist-get target :id))
                  (when-let* ((rec (tabella-model-focused-record model)))
                    (plist-get rec :id)))))
    (when eid
      (let* ((pg (tabella-model--find-page snap eid))
             (rel (cond
                   (pg (plist-get pg :relpath))
                   ((tabella-model--find-record snap eid)
                    (tabella-model-materialize-record model eid))
                   (t nil))))
        (when rel
          (expand-file-name rel (plist-get store :root)))))))

(defun tabella--open-source-buffer (model &optional entity-id split-p)
  "Open native Emacs Markdown buffer for ENTITY-ID; split window when SPLIT-P."
  (let ((abs (tabella--resolve-source-file model entity-id))
        (app-buf (or (get-buffer tabella-buffer-name) (current-buffer))))
    (unless abs
      (user-error "当前视图没有可编辑的 Markdown 页面"))
    (let ((src-buf (find-file-noselect abs)))
      (with-current-buffer src-buf
        (setq-local tabella--linked-app-buffer app-buf)
        (add-hook 'after-save-hook #'tabella--on-source-saved nil t))
      (if split-p
          (let ((existing (get-buffer-window src-buf)))
            (if existing
                (delete-window existing)
              (let ((win (split-window-horizontally
                          (if (eq tabella-split-preview-side 'left)
                              (/ (window-width) 2)
                            (- (/ (window-width) 2))))))
                (if (eq tabella-split-preview-side 'left)
                    (progn
                      (set-window-buffer (selected-window) src-buf)
                      (set-window-buffer win app-buf))
                  (set-window-buffer win src-buf)
                  (select-window win)))))
        (pop-to-buffer-same-window src-buf)))))

;;; ---------------------------------------------------------------------------
;;; Interactive Property Pickers, Column Actions & Direction Handling
;;; ---------------------------------------------------------------------------

(defun tabella--edit-property (model record-id key)
  "Edit property KEY of RECORD-ID using popover (Status/Select) or minibuffer."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (rec (tabella-model--find-record snap record-id))
         (base (and rec (tabella-model--find-base snap (plist-get rec :base-id))))
         (prop (and base (tabella-schema-find-property base key)))
         (type (or (and prop (alist-get 'type prop)) "text"))
         (label (or (alist-get 'name prop) key))
         (cur (if (equal key "title")
                  (and rec (plist-get rec :title))
                (and rec (alist-get (intern key) (plist-get rec :values))))))
    (pcase type
      ((or "status" "select")
       (etaf-set-value (plist-get model :popover)
                       (list :kind (intern type) :record-id record-id
                             :prop prop :current cur)))
      ("checkbox"
       (tabella-model-toggle-record-checkbox model record-id key))
      ("multi_select"
       (let* ((init (if (listp cur) (mapconcat #'identity cur ", ") ""))
              (raw (read-string (format "%s（逗号分隔）：" label) init)))
         (tabella-model-update-record-field model record-id key raw)))
      ("date"
       (let ((raw (string-trim
                   (read-string (format "%s（YYYY-MM-DD，留空清除）：" label)
                                (or cur "")))))
         (tabella-model-update-record-field
          model record-id key (unless (string-empty-p raw) raw))))
      ("number"
       (let ((raw (string-trim
                   (read-string (format "%s（数字，留空清除）：" label)
                                (if (numberp cur) (number-to-string cur) "")))))
         (tabella-model-update-record-field
          model record-id key (unless (string-empty-p raw) raw))))
      (_
       (let ((raw (read-string (format "%s：" label) (if (stringp cur) cur ""))))
         (tabella-model-update-record-field model record-id key raw))))))

(defun tabella--open-col-menu (model base-id key)
  "Open in-canvas column action popover for KEY in BASE-ID."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id))
         (prop (and base (tabella-schema-find-property base key))))
    (etaf-set-value (plist-get model :popover)
                    (list :kind 'col-menu :base-id base-id :key key
                          :name (or (and prop (alist-get 'name prop)) key)))))

(defun tabella--hide-view-column (model base-id vid key)
  "Mark column KEY as `always_hidden' in VIEW-ID VID of BASE-ID."
  (tabella-model-update-view
   model base-id vid
   (lambda (v)
     (let* ((fs (copy-sequence (alist-get 'field_settings v)))
            (found nil)
            (next (mapcar (lambda (entry)
                            (if (equal (alist-get 'key entry) key)
                                (let ((cp (copy-alist entry)))
                                  (setq found t)
                                  (setf (alist-get 'visibility cp) "always_hidden")
                                  cp)
                              entry))
                          fs)))
       (unless found
         (setq next (append next (list `((key . ,key) (visibility . "always_hidden"))))))
       (setf (alist-get 'field_settings v) next)
       v)))
  (tabella-model-set-status model (format "已在当前视图隐藏「%s」列" key)))

(defun tabella--handle-col-action (model base-id key act)
  "Execute column popover action ACT on KEY in BASE-ID."
  (let* ((proj (tabella-model-base-projection model base-id))
         (vid (and proj (alist-get 'id (plist-get proj :view)))))
    (pcase act
      ((or 'sort-asc 'sort-desc)
       (let ((dir (if (eq act 'sort-asc) "asc" "desc"))
             (lbl (if (eq act 'sort-asc) "升序" "降序")))
         (etaf-set-value (plist-get model :popover) nil)
         (when vid
           (tabella-model-update-view
            model base-id vid
            (lambda (v)
              (setf (alist-get 'sorts v) (list `((key . ,key) (dir . ,dir))))
              v))
           (tabella-model-set-status model (format "已按「%s」%s排列" key lbl)))))
      ('cycle-calc
       (etaf-set-value (plist-get model :popover) nil)
       (when vid
         (tabella-model-cycle-column-calc model base-id vid key)
         (tabella-model-set-status model "已切换列底部统计")))
      ('convert-type
       (unless (equal key "title")
         (etaf-set-value (plist-get model :popover)
                         (list :kind 'prop-type :mode 'convert :base-id base-id :key key))))
      ('hide
       (etaf-set-value (plist-get model :popover) nil)
       (when (and vid (not (equal key "title")))
         (tabella--hide-view-column model base-id vid key))))))

(defun tabella--palette-items (model)
  "Return current Command Palette items list for MODEL."
  (let ((cached (and (plist-get model :palette-items)
                     (etaf-value (plist-get model :palette-items)))))
    (if (not (eq cached :unset))
        cached
      (tabella-model-search-workspace
       model (or (etaf-value (plist-get model :palette-query)) "") 12))))

(defun tabella--handle-direction (model dir)
  "Handle arrow/direction navigation across Command Palette, Table, and Board."
  (let* ((rt (tabella--runtime))
         (reg (when (and rt (etaf-runtime-mounted-p rt))
                (etaf-active-pane rt))))
    (cond
     ((etaf-value (plist-get model :palette-open))
      (if (memq dir '(up down))
          (let* ((n (length (tabella--palette-items model)))
                 (cur (or (etaf-value (plist-get model :palette-idx)) 0))
                 (nxt (if (eq dir 'down)
                          (min (max 0 (1- n)) (1+ cur))
                        (max 0 (1- cur)))))
            (etaf-set-value (plist-get model :palette-idx) nxt)
            'handled)
        'release))
     ((or (etaf-value (plist-get model :popover))
          (etaf-value (plist-get model :block-menu-open))
          (memq reg '(sidebar peek)))
      'release)
     ((eq (plist-get (etaf-value (plist-get model :target)) :kind) 'base)
      (tabella-model-move-cursor model dir)
      (when (and rt (etaf-runtime-mounted-p rt)
                 (etaf-host-ref-live-p rt 'tabella-main))
        (etaf-focus rt 'tabella-main))
      'handled)
     (t 'release))))

(defun tabella--activate-table-cell (model ridx cidx rid key type)
  "Focus Table cell (RIDX, CIDX) and perform its direct intuitive action."
  (tabella-model-select-cell model ridx cidx)
  (pcase type
    ("title" (tabella-model-open-record model rid))
    ("checkbox"
     (tabella-model-toggle-record-checkbox model rid key)
     (tabella-model-set-status model "已切换完成状态"))
    (_ (tabella--edit-property model rid key))))

(defun tabella--close-overlays (model)
  "Layered Escape dismissal: popovers, menus, palette, search, then Peek."
  (tabella--end-text-input)
  (cond
   ((etaf-value (plist-get model :popover))
    (etaf-set-value (plist-get model :popover) nil))
   ((etaf-value (plist-get model :block-menu-open))
    (etaf-set-value (plist-get model :block-menu-open) nil))
   ((etaf-value (plist-get model :palette-open))
    (etaf-batch
     (etaf-set-value (plist-get model :palette-open) nil)
     (etaf-set-value (plist-get model :palette-query) "")
     (etaf-set-value (plist-get model :palette-items) :unset)))
   ((etaf-value (plist-get model :sidebar-drawer))
    (etaf-set-value (plist-get model :sidebar-drawer) nil))
   ((etaf-value (plist-get model :editing-title))
    (etaf-set-value (plist-get model :editing-title) nil))
   ((etaf-value (plist-get model :inline-draft))
    (etaf-set-value (plist-get model :inline-draft) nil))
   ((or (etaf-value (plist-get model :search-active))
        (not (string-empty-p (or (etaf-value (plist-get model :search)) ""))))
    (etaf-batch
     (etaf-set-value (plist-get model :search) "")
     (etaf-set-value (plist-get model :search-active) nil)))
   ((etaf-value (plist-get model :peek))
    (tabella-model-close-peek model))))

(defun tabella--open-link (model url)
  "Handle clicking URL or `[[page]]' wikilink inside a Page body."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (clean (string-trim (or url ""))))
    (if (string-match-p "\\`https?://" clean)
        (browse-url clean)
      (let ((pg (or (tabella-model--find-page snap clean)
                    (seq-find (lambda (p)
                                (or (equal (downcase (plist-get p :title))
                                           (downcase clean))
                                    (equal (plist-get p :relpath) clean)))
                              (plist-get snap :pages)))))
        (if pg
            (tabella-model-navigate model (list :kind 'page :id (plist-get pg :id)))
          (message "未找到目标页面：%s" clean))))))

;;; ---------------------------------------------------------------------------
;;; Decomposed View Action Builders
;;; ---------------------------------------------------------------------------

(defun tabella--build-nav-actions (model)
  "Build navigation, sidebar, peek, and palette callbacks for MODEL."
  (list
   :on-navigate (lambda (dst) (tabella-model-navigate model dst))
   :on-open-page (lambda (id) (tabella-model-navigate model (list :kind 'page :id id)))
   :on-open-base
   (lambda (id)
     (tabella-model-navigate model (list :kind 'base :id id))
     (tabella--focus-ref (tabella--runtime) 'tabella-main))
   :on-open-trash (lambda () (tabella-model-navigate model (list :kind 'trash :id nil)))
   :on-open-record (lambda (rid) (tabella-model-open-record model rid))
   :on-open-full-page (lambda (rid) (tabella-model-open-record model rid 'full-page))
   :on-close-peek (lambda () (tabella-model-close-peek model))
   :on-cycle-peek (lambda () (tabella-model-cycle-peek-style model))
   :on-switch-base-view (lambda (vid) (tabella-model-switch-base-view model vid))
   :on-toggle-pin (lambda () (tabella-model-toggle-pin model))
   :on-toggle-sidebar
   (lambda ()
     (if (>= (etaf-value (plist-get model :width)) 126)
         (etaf-set-value (plist-get model :sidebar-open)
                         (not (etaf-value (plist-get model :sidebar-open))))
       (etaf-set-value (plist-get model :sidebar-drawer)
                       (not (etaf-value (plist-get model :sidebar-drawer))))))
   :on-toggle-page-collapse
   (lambda (pid)
     (let ((cur (etaf-value (plist-get model :collapsed-pages))))
       (etaf-set-value (plist-get model :collapsed-pages)
                       (if (member pid cur)
                           (delete pid (copy-sequence cur))
                         (cons pid cur)))))
   :on-new-page
   (lambda ()
     (let ((title (string-trim (read-string "新页面标题："))))
       (unless (string-empty-p title)
         (tabella-model-create-page model title))))
   :on-new-base
   (lambda ()
     (let ((title (string-trim (read-string "新数据表名称："))))
       (unless (string-empty-p title)
         (tabella-model-create-base model title))))
   :on-direction (lambda (dir) (tabella--handle-direction model dir))
   :on-open-palette
   (lambda ()
     (let ((items (tabella-model-search-workspace model "" 12)))
       (etaf-batch
        (etaf-set-value (plist-get model :palette-query) "")
        (etaf-set-value (plist-get model :palette-idx) 0)
        (etaf-set-value (plist-get model :palette-items) items)
        (etaf-set-value (plist-get model :palette-open) t)))
     (tabella--begin-input 'tabella-palette-input))
   :on-palette-query
   (lambda (q)
     (let* ((query (or q ""))
            (items (tabella-model-search-workspace model query 12)))
       (etaf-batch
        (etaf-set-value (plist-get model :palette-query) query)
        (etaf-set-value (plist-get model :palette-items) items)
        (etaf-set-value (plist-get model :palette-idx) 0))))
   :on-palette-pick
   (lambda (item)
     (tabella--end-text-input)
     (etaf-batch
      (etaf-set-value (plist-get model :palette-open) nil)
      (etaf-set-value (plist-get model :palette-items) :unset))
     (pcase (plist-get item :kind)
       ('base (tabella-model-navigate model (list :kind 'base :id (plist-get item :id))))
       ('page (tabella-model-navigate model (list :kind 'page :id (plist-get item :id))))
       ('record (tabella-model-open-record model (plist-get item :id)))))))

(defun tabella--start-inline-draft (model group-val)
  "Begin inline row or card draft creation in MODEL with optional GROUP-VAL."
  (when-let* ((proj (tabella-model-base-projection model)))
    (let* ((is-board (equal (plist-get proj :view-type) "board"))
           (sel (etaf-value (plist-get model :board-sel)))
           (cols (when is-board (tabella-model--board-columns proj sel)))
           (cidx (max 0 (min (max 0 (1- (length cols))) (or (plist-get sel :col) 0))))
           (gname (or group-val (and cols (plist-get (nth cidx cols) :name)))))
      (etaf-set-value (plist-get model :inline-draft)
                      (list :kind (if is-board 'card 'row) :group gname :text ""))
      (tabella--begin-input 'tabella-draft-input))))

(defun tabella--submit-inline-draft (model text)
  "Commit inline row or card draft TEXT into MODEL."
  (let* ((draft (etaf-value (plist-get model :inline-draft)))
         (group-val (and draft (plist-get draft :group)))
         (target (etaf-value (plist-get model :target)))
         (s (string-trim (or text ""))))
    (etaf-set-value (plist-get model :inline-draft) nil)
    (when (and (eq (plist-get target :kind) 'base) (not (string-empty-p s)))
      (let* ((bid (plist-get target :id))
             (proj (tabella-model-base-projection model bid))
             (gkey (or (alist-get 'group_by (plist-get proj :view)) "status")))
        (tabella-model-create-record
         model bid s (when group-val (list (cons (intern gkey) group-val))))
        (tabella-model-set-status model (format "已新建记录「%s」" s))))))

(defun tabella--build-record-actions (model)
  "Build record draft, cell click, board move, and property edit callbacks."
  (list
   :on-new-record
   (lambda (group-val)
     (let ((target (etaf-value (plist-get model :target))))
       (when (eq (plist-get target :kind) 'base)
         (let* ((bid (plist-get target :id))
                (proj (tabella-model-base-projection model bid))
                (gkey (or (alist-get 'group_by (plist-get proj :view)) "status"))
                (title (string-trim (read-string "新记录标题："))))
           (unless (string-empty-p title)
             (tabella-model-create-record
              model bid title (when group-val (list (cons (intern gkey) group-val))))
             (tabella-model-set-status model (format "已新建记录「%s」" title)))))))
   :on-start-draft (lambda (group-val) (tabella--start-inline-draft model group-val))
   :on-draft-submit (lambda (text) (tabella--submit-inline-draft model text))
   :on-draft-cancel
   (lambda (&optional _t)
     (tabella--end-text-input)
     (etaf-set-value (plist-get model :inline-draft) nil))
   :on-table-cell-click
   (lambda (ridx cidx rid key type)
     (tabella--activate-table-cell model ridx cidx rid key type))
   :on-board-card-click
   (lambda (cidx ridx rid)
     (tabella-model-select-board-card model cidx ridx)
     (tabella-model-open-record model rid))
   :on-board-move-card (lambda (rid delta) (tabella-model-move-board-card model delta rid))
   :on-edit-prop (lambda (rid key) (tabella--edit-property model rid key))
   :on-toggle-check
   (lambda (rid key)
     (tabella-model-toggle-record-checkbox model rid key)
     (tabella-model-set-status model "已切换完成状态"))
   :on-popover-choose
   (lambda (rid key val)
     (etaf-set-value (plist-get model :popover) nil)
     (tabella-model-update-record-field model rid key val)
     (tabella-model-set-status model (format "已更新为「%s」" val)))))

(defun tabella--apply-filter-choice (model bid vid key op val)
  "Apply quick-filter selection KEY, OP, VAL to VIEW-ID VID of BASE-ID BID."
  (etaf-set-value (plist-get model :popover) nil)
  (cond
   ((null key)
    (tabella-model-update-view
     model bid vid
     (lambda (v) (setf (alist-get 'filters v) '((op . "and") (rules . nil))) v))
    (tabella-model-set-status model "已清除全部筛选"))
   ((eq key 'prompt-keyword)
    (let ((kw (string-trim (read-string "标题包含关键词："))))
      (unless (string-empty-p kw)
        (tabella-model-update-view
         model bid vid
         (lambda (v)
           (setf (alist-get 'filters v)
                 `((op . "and") (rules . (((key . "title") (op . "contains") (value . ,kw))))))
           v))
        (tabella-model-set-status model (format "已筛选包含「%s」的记录" kw)))))
   (t
    (tabella-model-update-view
     model bid vid
     (lambda (v)
       (setf (alist-get 'filters v)
             `((op . "and") (rules . (((key . ,key) (op . ,op) (value . ,val))))))
       v))
    (tabella-model-set-status model (format "已按「%s」筛选" key)))))

(defun tabella--build-view-actions (model)
  "Build schema, sort, filter, group, and search toolbar callbacks for MODEL."
  (list
   :on-add-prop
   (lambda (bid)
     (etaf-set-value (plist-get model :popover)
                     (list :kind 'prop-type :mode 'add :base-id bid :key nil)))
   :on-prop-type-pick
   (lambda (mode-act bid key new-type)
     (etaf-set-value (plist-get model :popover) nil)
     (if (eq mode-act 'convert)
         (progn
           (tabella-model-convert-property-type model bid key new-type)
           (tabella-model-set-status model (format "已将「%s」转换为 %s" key new-type)))
       (let ((name (string-trim (read-string "新属性列名称："))))
         (unless (string-empty-p name)
           (tabella-model-add-property model bid name new-type)
           (tabella-model-set-status model (format "已新增属性列「%s」" name))))))
   :on-col-menu (lambda (bid key) (tabella--open-col-menu model bid key))
   :on-col-action (lambda (bid key act) (tabella--handle-col-action model bid key act))
   :on-cycle-calc
   (lambda (bid vid key)
     (tabella-model-cycle-column-calc model bid vid key)
     (tabella-model-set-status model "已切换列底部统计"))
   :on-filter (lambda () (etaf-set-value (plist-get model :popover) (list :kind 'filter)))
   :on-sort (lambda () (etaf-set-value (plist-get model :popover) (list :kind 'sort)))
   :on-group-menu (lambda () (etaf-set-value (plist-get model :popover) (list :kind 'group)))
   :on-sort-set
   (lambda (bid vid key dir)
     (etaf-set-value (plist-get model :popover) nil)
     (tabella-model-update-view
      model bid vid
      (lambda (v)
        (setf (alist-get 'sorts v)
              (when key (list `((key . ,key) (dir . ,(or dir "asc"))))))
        v))
     (tabella-model-set-status
      model (if key (format "已按「%s」排序" key) "已清除排序")))
   :on-filter-set
   (lambda (bid vid key op val)
     (tabella--apply-filter-choice model bid vid key op val))
   :on-group-set
   (lambda (bid vid gkey)
     (etaf-set-value (plist-get model :popover) nil)
     (tabella-model-update-view model bid vid
                                (lambda (v) (setf (alist-get 'group_by v) gkey) v))
     (etaf-set-value (plist-get model :board-sel)
                     (list :mode 'card :col 0 :row 0 :show-hidden nil))
     (tabella-model-set-status model (format "已按「%s」分组" gkey)))
   :on-clear-filters
   (lambda ()
     (when-let* ((proj (tabella-model-base-projection model)))
       (tabella-model-update-view
        model (alist-get 'id (plist-get proj :base))
        (alist-get 'id (plist-get proj :view))
        (lambda (v) (setf (alist-get 'filters v) '((op . "and") (rules . nil))) v))
       (tabella-model-set-status model "已清除筛选")))
   :on-clear-sorts
   (lambda ()
     (when-let* ((proj (tabella-model-base-projection model)))
       (tabella-model-update-view
        model (alist-get 'id (plist-get proj :base))
        (alist-get 'id (plist-get proj :view))
        (lambda (v) (setf (alist-get 'sorts v) nil) v))
       (tabella-model-set-status model "已清除排序")))
   :on-search-toggle
   (lambda ()
     (let ((next (not (etaf-value (plist-get model :search-active)))))
       (unless next (tabella--end-text-input))
       (etaf-set-value (plist-get model :search-active) next)
       (when next (tabella--begin-input 'tabella-view-search))))
   :on-search-change (lambda (val) (etaf-set-value (plist-get model :search) (or val "")))
   :on-board-select-col
   (lambda (idx)
     (let ((sel (copy-sequence (etaf-value (plist-get model :board-sel)))))
       (etaf-set-value (plist-get model :board-sel)
                       (plist-put (plist-put sel :col idx) :row 0))))
   :on-toggle-hidden
   (lambda ()
     (tabella-model-toggle-hidden-groups model)
     (tabella-model-set-status model "已切换隐藏分组显示"))))

(defun tabella--build-page-actions (model)
  "Build page task, block insert, title edit, source, and overlay callbacks."
  (list
   :on-toggle-page-task
   (lambda (page-id checkbox-index)
     (tabella-model-toggle-page-checkbox model page-id checkbox-index)
     (tabella-model-set-status model "已更新任务勾选状态"))
   :on-open-block-menu (lambda () (etaf-set-value (plist-get model :block-menu-open) t))
   :on-insert-block
   (lambda (kind)
     (let* ((peek (etaf-value (plist-get model :peek)))
            (target (etaf-value (plist-get model :target)))
            (eid (or (and peek (plist-get peek :record-id))
                     (and (eq (plist-get target :kind) 'page) (plist-get target :id)))))
       (when eid
         (if (eq kind 'subpage)
             (let* ((title (string-trim (read-string "子页面标题：")))
                    (cid (unless (string-empty-p title)
                           (tabella-model-create-page model title eid))))
               (when cid
                 (tabella-model-insert-page-block
                  model eid 'subpage (format "%s|%s" cid title))))
           (tabella-model-insert-page-block model eid kind)))))
   :on-start-title
   (lambda (eid)
     (etaf-set-value (plist-get model :editing-title) eid)
     (tabella--begin-input 'tabella-title-input))
   :on-title-submit
   (lambda (eid text)
     (etaf-set-value (plist-get model :editing-title) nil)
     (let* ((s (string-trim (or text "")))
            (snap (etaf-value (plist-get model :snapshot))))
       (unless (string-empty-p s)
         (if (tabella-model--find-record snap eid)
             (tabella-model-update-record-field model eid "title" s)
           (when-let* ((pg (tabella-model--find-page snap eid)))
             (tabella-store-update-page-meta
              (plist-get model :store) (plist-get pg :relpath)
              (list (cons "title" s)))
             (tabella-model-refresh model))))))
   :on-title-cancel
   (lambda ()
     (tabella--end-text-input)
     (etaf-set-value (plist-get model :editing-title) nil))
   :on-edit-source (lambda (eid) (tabella--open-source-buffer model eid nil))
   :on-toggle-split (lambda () (tabella--open-source-buffer model nil t))
   :on-open-link (lambda (url) (tabella--open-link model url))
   :on-restore-page (lambda (pid) (tabella-model-archive-page model pid t))
   :on-restore-record (lambda (rid) (tabella-model-archive-record model rid t))
   :on-close-overlays (lambda () (tabella--close-overlays model))
   :on-dismiss (lambda () (tabella--close-overlays model))))

(defun tabella--build-actions (model)
  "Construct complete view callback plist for MODEL."
  (append (tabella--build-nav-actions model)
          (tabella--build-record-actions model)
          (tabella--build-view-actions model)
          (tabella--build-page-actions model)))

(provide 'tabella-actions)
;;; tabella-actions.el ends here
