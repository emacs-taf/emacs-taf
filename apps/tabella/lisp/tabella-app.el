;;; tabella-app.el --- Application shell, interactive commands, and split-edit -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Owns the Emacs buffer lifecycle (`etaf-app-open' with `:mode-line t'),
;; window viewport syncing, `e' native Markdown source jumping, `v' live split
;; editing with `after-save-hook' incremental sync, minibuffer property
;; pickers, and global `tabella-capture'.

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

(defcustom tabella-buffer-name "*Tabella*"
  "Buffer name of the mounted Tabella workspace."
  :type 'string
  :group 'tabella)

(defvar-local tabella--linked-app-buffer nil
  "When set in a Markdown source buffer, points back to its Tabella buffer.")

(defun tabella--current (&optional model)
  "Return MODEL or buffer-local Tabella model, signaling outside Tabella."
  (or model
      (let ((state (ignore-errors (etaf-app-state))))
        (and (listp state) (plist-get state :store) state))
      (when-let* ((buf (get-buffer tabella-buffer-name))
                  ((buffer-live-p buf)))
        (with-current-buffer buf
          (let ((state (ignore-errors (etaf-app-state))))
            (and (listp state) (plist-get state :store) state))))
      (user-error "Tabella 尚未打开，请先运行 M-x tabella")))

(defun tabella--runtime (&optional buffer)
  "Return ETAF runtime for BUFFER (default `*Tabella*'), or nil."
  (let ((buf (or buffer (get-buffer tabella-buffer-name) (current-buffer))))
    (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))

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
           (metrics (or (and rt (ignore-errors (etaf-display-metrics rt)))
                        (ignore-errors (etaf-display-metrics))))
           (cw (max 1 (or (plist-get metrics :char-width)
                          (/ (window-body-width window t)
                             (max 1 (window-body-width window))))))
           (lh (max 1 (or (plist-get metrics :line-height)
                          (/ (window-body-height window t)
                             (max 1 (window-body-height window))))))
           (vp (and rt (ignore-errors (etaf-runtime-window-viewport rt))))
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
  (when (and (buffer-live-p tabella--linked-app-buffer))
    (with-current-buffer tabella--linked-app-buffer
      (when-let* ((model (ignore-errors (etaf-app-state)))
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
;;; Interactive Property Pickers & Overlays
;;; ---------------------------------------------------------------------------

(defun tabella--edit-property (model record-id key)
  "Edit property KEY of RECORD-ID using popover (Status/Select) or minibuffer."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (rec (tabella-model--find-record snap record-id))
         (base (and rec (tabella-model--find-base snap (plist-get rec :base-id))))
         (prop (and base (tabella-schema-find-property base key)))
         (type (or (and prop (alist-get 'type prop)) "text"))
         (cur (if (equal key "title")
                  (and rec (plist-get rec :title))
                (and rec (alist-get (intern key) (plist-get rec :values))))))
    (pcase type
      ((or "status" "select")
       (etaf-set-value (plist-get model :popover)
                       (list :kind (intern type)
                             :record-id record-id
                             :prop prop
                             :current cur)))
      ("checkbox"
       (tabella-model-toggle-record-checkbox model record-id key))
      ("multi_select"
       (let* ((init (if (listp cur) (mapconcat #'identity cur ", ") ""))
              (raw (read-string (format "%s（逗号分隔）：" (or (alist-get 'name prop) key)) init)))
         (tabella-model-update-record-field model record-id key raw)))
      ("date"
       (let* ((raw (string-trim
                    (read-string (format "%s（YYYY-MM-DD，留空清除）："
                                         (or (alist-get 'name prop) key))
                                 (or cur "")))))
         (tabella-model-update-record-field
          model record-id key (if (string-empty-p raw) nil raw))))
      ("number"
       (let* ((raw (string-trim
                    (read-string (format "%s（数字，留空清除）："
                                         (or (alist-get 'name prop) key))
                                 (if (numberp cur) (number-to-string cur) "")))))
         (tabella-model-update-record-field
          model record-id key (if (string-empty-p raw) nil raw))))
      (_
       (let* ((raw (read-string (format "%s：" (or (alist-get 'name prop) key))
                                (if (stringp cur) cur ""))))
         (tabella-model-update-record-field model record-id key raw))))))

(defun tabella--open-col-menu (model base-id key)
  "Open in-canvas column action popover for KEY in BASE-ID."
  (let* ((snap (etaf-value (plist-get model :snapshot)))
         (base (tabella-model--find-base snap base-id))
         (prop (and base (tabella-schema-find-property base key))))
    (etaf-set-value (plist-get model :popover)
                    (list :kind 'col-menu
                          :base-id base-id
                          :key key
                          :name (or (and prop (alist-get 'name prop)) key)))))

(defun tabella--handle-col-action (model base-id key act)
  "Execute column popover action ACT on KEY in BASE-ID."
  (let* ((proj (tabella-model-base-projection model base-id))
         (vid (and proj (alist-get 'id (plist-get proj :view)))))
    (pcase act
      ('sort-asc
       (etaf-set-value (plist-get model :popover) nil)
       (when vid
         (tabella-model-update-view
          model base-id vid
          (lambda (v) (setf (alist-get 'sorts v) (list `((key . ,key) (dir . "asc")))) v))
         (tabella-model-set-status model (format "已按「%s」升序排列" key))))
      ('sort-desc
       (etaf-set-value (plist-get model :popover) nil)
       (when vid
         (tabella-model-update-view
          model base-id vid
          (lambda (v) (setf (alist-get 'sorts v) (list `((key . ,key) (dir . "desc")))) v))
         (tabella-model-set-status model (format "已按「%s」降序排列" key))))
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
         (tabella-model-update-view
          model base-id vid
          (lambda (v)
            (let* ((fs (copy-sequence (alist-get 'field_settings v)))
                   (found nil)
                   (next (mapcar (lambda (entry)
                                   (if (equal (alist-get 'key entry) key)
                                       (progn
                                         (setq found t)
                                         (let ((cp (copy-alist entry)))
                                           (setf (alist-get 'visibility cp) "always_hidden")
                                           cp))
                                     entry))
                                 fs)))
              (unless found
                (setq next (append next (list `((key . ,key) (visibility . "always_hidden"))))))
              (setf (alist-get 'field_settings v) next)
              v)))
         (tabella-model-set-status model (format "已在当前视图隐藏「%s」列" key)))))))

(defun tabella--handle-direction (model dir)
  "Handle arrow/direction navigation across Command Palette, Table, and Board.
Returns nil when Sidebar, Peek, or a Popover owns region focus so ETAF handles
native widget navigation there."
  (let* ((rt (tabella--runtime))
         (cue (and rt (ignore-errors (etaf-ui-cue-state rt))))
         (reg (and cue (plist-get cue :active-region))))
    (cond
     ((etaf-value (plist-get model :palette-open))
      (when (memq dir '(up down))
        (let* ((snap (etaf-value (plist-get model :snapshot)))
               (q (or (etaf-value (plist-get model :palette-query)) ""))
               (n (min 12 (length (tabella-query-search-workspace
                                   (plist-get snap :pages)
                                   (plist-get snap :bases)
                                   (plist-get snap :records)
                                   q))))
               (cur (or (etaf-value (plist-get model :palette-idx)) 0))
               (nxt (if (eq dir 'down) (min (max 0 (1- n)) (1+ cur)) (max 0 (1- cur)))))
          (etaf-set-value (plist-get model :palette-idx) nxt)
          t)))
     ((or (etaf-value (plist-get model :popover))
          (etaf-value (plist-get model :block-menu-open))
          (memq reg '(sidebar peek)))
      nil)
     ((eq (plist-get (etaf-value (plist-get model :target)) :kind) 'base)
      (tabella-model-move-cursor model dir)
      (when rt (ignore-errors (etaf-focus rt 'tabella-main)))
      t)
     (t nil))))

(defun tabella--activate-table-cell (model ridx cidx rid key type)
  "Focus Table cell (RIDX, CIDX) and perform its direct intuitive action."
  (tabella-model-select-cell model ridx cidx)
  (pcase type
    ("title" (tabella-model-open-record model rid))
    ("checkbox"
     (tabella-model-toggle-record-checkbox model rid key)
     (tabella-model-set-status model "已切换完成状态"))
    (_ (tabella--edit-property model rid key))))

(defun tabella--end-text-input ()
  "End any active `etaf-text-input' session in Tabella cleanly."
  (when-let* ((rt (tabella--runtime)))
    (when (ignore-errors (etaf-text-input-active-p rt))
      (ignore-errors (etaf-text-input-end 'blur)))))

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
     (etaf-set-value (plist-get model :palette-query) "")))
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
    (cond
     ((string-match-p "\\`https?://" clean)
      (browse-url clean))
     (t
      (let ((pg (or (tabella-model--find-page snap clean)
                    (seq-find (lambda (p)
                                (or (equal (downcase (plist-get p :title)) (downcase clean))
                                    (equal (plist-get p :relpath) clean)))
                              (plist-get snap :pages)))))
        (if pg
            (tabella-model-navigate model (list :kind 'page :id (plist-get pg :id)))
          (message "未找到目标页面：%s" clean)))))))

;;; ---------------------------------------------------------------------------
;;; Actions & Key Handlers Wiring
;;; ---------------------------------------------------------------------------

(defun tabella--build-actions (model)
  "Construct view callback plist for MODEL."
  (list
   :on-navigate (lambda (dst) (tabella-model-navigate model dst))
   :on-open-page (lambda (id) (tabella-model-navigate model (list :kind 'page :id id)))
   :on-open-base
   (lambda (id)
     (tabella-model-navigate model (list :kind 'base :id id))
     (when-let* ((rt (tabella--runtime)))
       (ignore-errors (etaf-focus rt 'tabella-main))))
   :on-open-trash (lambda () (tabella-model-navigate model (list :kind 'trash :id nil)))
   :on-open-record (lambda (rid) (tabella-model-open-record model rid))
   :on-open-full-page (lambda (rid) (tabella-model-open-record model rid 'full-page))
   :on-close-peek (lambda () (tabella-model-close-peek model))
   :on-cycle-peek (lambda () (tabella-model-cycle-peek-style model))
   :on-switch-base-view (lambda (vid) (tabella-model-switch-base-view model vid))
   :on-toggle-pin (lambda () (tabella-model-toggle-pin model))
   :on-toggle-sidebar
   (lambda ()
     (let ((cols (etaf-value (plist-get model :width))))
       (if (>= cols 126)
           (etaf-set-value (plist-get model :sidebar-open)
                           (not (etaf-value (plist-get model :sidebar-open))))
         (etaf-set-value (plist-get model :sidebar-drawer)
                         (not (etaf-value (plist-get model :sidebar-drawer)))))))
   :on-toggle-page-collapse
   (lambda (pid)
     (let ((cur (etaf-value (plist-get model :collapsed-pages))))
       (etaf-set-value (plist-get model :collapsed-pages)
                       (if (member pid cur) (delete pid (copy-sequence cur)) (cons pid cur)))))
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
              model bid title
              (when group-val (list (cons (intern gkey) group-val))))
             (tabella-model-set-status model (format "已新建记录「%s」" title)))))))
   :on-start-draft
   (lambda (group-val)
     (let ((proj (tabella-model-base-projection model)))
       (when proj
         (let* ((is-board (equal (plist-get proj :view-type) "board"))
                (gname (or group-val
                           (when is-board
                             (let* ((sel (etaf-value (plist-get model :board-sel)))
                                    (cols (tabella-model--board-columns proj sel))
                                    (cidx (max 0 (min (max 0 (1- (length cols)))
                                                      (or (plist-get sel :col) 0)))))
                               (and (nth cidx cols) (plist-get (nth cidx cols) :name)))))))
           (etaf-set-value (plist-get model :inline-draft)
                           (list :kind (if is-board 'card 'row) :group gname :text ""))
           (when-let* ((rt (tabella--runtime)))
             (ignore-errors (etaf-text-input-begin rt 'tabella-draft-input)))))))
   :on-draft-submit
   (lambda (text)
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
            model bid s
            (when group-val (list (cons (intern gkey) group-val))))
           (tabella-model-set-status model (format "已新建记录「%s」" s))))))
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
   :on-board-move-card
   (lambda (rid delta)
     (tabella-model-move-board-card model delta rid))
   :on-toggle-page-task
   (lambda (page-id checkbox-index)
     (tabella-model-toggle-page-checkbox model page-id checkbox-index)
     (tabella-model-set-status model "已更新任务勾选状态"))
   :on-edit-prop (lambda (rid key) (tabella--edit-property model rid key))
   :on-toggle-check
   (lambda (rid key)
     (tabella-model-toggle-record-checkbox model rid key)
     (tabella-model-set-status model "已切换完成状态"))
   :on-popover-choose
   (lambda (rid key val)
     (etaf-set-value (plist-get model :popover) nil)
     (tabella-model-update-record-field model rid key val)
     (tabella-model-set-status model (format "已更新为「%s」" val)))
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
        (setf (alist-get 'sorts v) (when key (list `((key . ,key) (dir . ,(or dir "asc"))))))
        v))
     (tabella-model-set-status model (if key (format "已按「%s」排序" key) "已清除排序")))
   :on-filter-set
   (lambda (bid vid key op val)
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
   :on-group-set
   (lambda (bid vid gkey)
     (etaf-set-value (plist-get model :popover) nil)
     (tabella-model-update-view
      model bid vid
      (lambda (v) (setf (alist-get 'group_by v) gkey) v))
     (etaf-set-value (plist-get model :board-sel) (list :mode 'card :col 0 :row 0 :show-hidden nil))
     (tabella-model-set-status model (format "已按「%s」分组" gkey)))
   :on-clear-filters
   (lambda ()
     (when-let* ((proj (tabella-model-base-projection model)))
       (tabella-model-update-view
        model (alist-get 'id (plist-get proj :base)) (alist-get 'id (plist-get proj :view))
        (lambda (v) (setf (alist-get 'filters v) '((op . "and") (rules . nil))) v))
       (tabella-model-set-status model "已清除筛选")))
   :on-clear-sorts
   (lambda ()
     (when-let* ((proj (tabella-model-base-projection model)))
       (tabella-model-update-view
        model (alist-get 'id (plist-get proj :base)) (alist-get 'id (plist-get proj :view))
        (lambda (v) (setf (alist-get 'sorts v) nil) v))
       (tabella-model-set-status model "已清除排序")))
   :on-search-toggle
   (lambda ()
     (let ((next (not (etaf-value (plist-get model :search-active)))))
       (unless next (tabella--end-text-input))
       (etaf-set-value (plist-get model :search-active) next)
       (when next
         (when-let* ((rt (tabella--runtime)))
           (ignore-errors (etaf-text-input-begin rt 'tabella-view-search))))))
   :on-search-change (lambda (val) (etaf-set-value (plist-get model :search) (or val "")))
   :on-board-select-col
   (lambda (idx)
     (let ((sel (copy-sequence (etaf-value (plist-get model :board-sel)))))
       (etaf-set-value (plist-get model :board-sel)
                       (plist-put (plist-put sel :col idx) :row 0))))
   :on-toggle-hidden
   (lambda ()
     (tabella-model-toggle-hidden-groups model)
     (tabella-model-set-status model "已切换隐藏分组显示"))
   :on-open-palette
   (lambda ()
     (etaf-batch
      (etaf-set-value (plist-get model :palette-query) "")
      (etaf-set-value (plist-get model :palette-idx) 0)
      (etaf-set-value (plist-get model :palette-open) t))
     (when-let* ((rt (tabella--runtime)))
       (ignore-errors (etaf-text-input-begin rt 'tabella-palette-input))))
   :on-palette-query
   (lambda (q)
     (etaf-batch
      (etaf-set-value (plist-get model :palette-query) (or q ""))
      (etaf-set-value (plist-get model :palette-idx) 0)))
   :on-palette-pick
   (lambda (item)
     (tabella--end-text-input)
     (etaf-set-value (plist-get model :palette-open) nil)
     (pcase (plist-get item :kind)
       ('base (tabella-model-navigate model (list :kind 'base :id (plist-get item :id))))
       ('page (tabella-model-navigate model (list :kind 'page :id (plist-get item :id))))
       ('record (tabella-model-open-record model (plist-get item :id)))))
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
                 (tabella-model-insert-page-block model eid 'subpage (format "%s|%s" cid title))))
           (tabella-model-insert-page-block model eid kind)))))
   :on-start-title
   (lambda (eid)
     (etaf-set-value (plist-get model :editing-title) eid)
     (when-let* ((rt (tabella--runtime)))
       (ignore-errors (etaf-text-input-begin rt 'tabella-title-input))))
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
   'tabella-activate
   (lambda ()
     (cond
      ((etaf-value (plist-get model :palette-open))
       (let* ((snap (etaf-value (plist-get model :snapshot)))
              (q (or (etaf-value (plist-get model :palette-query)) ""))
              (items (seq-take
                      (tabella-query-search-workspace
                       (plist-get snap :pages)
                       (plist-get snap :bases)
                       (plist-get snap :records)
                       q)
                      12))
              (idx (max 0 (min (max 0 (1- (length items)))
                               (or (etaf-value (plist-get model :palette-idx)) 0)))))
         (when-let* ((item (nth idx items)))
           (funcall (plist-get actions :on-palette-pick) item))))
      ((or (etaf-value (plist-get model :popover))
           (etaf-value (plist-get model :block-menu-open)))
       (when-let* ((rt (tabella--runtime)))
         (ignore-errors (etaf-activate rt))))
      (t
       (let* ((rt (tabella--runtime))
              (focused (and rt (ignore-errors (etaf-focused-host-ref rt))))
              (cue (and rt (ignore-errors (etaf-ui-cue-state rt))))
              (reg (and cue (plist-get cue :active-region)))
              (proj (tabella-model-base-projection model)))
         (cond
          ;; Respect explicit widget focus in Sidebar, Peek, or toolbar buttons
          ((and rt focused
                (or (memq reg '(sidebar peek))
                    (not (eq focused 'tabella-main))))
           (ignore-errors (etaf-activate rt)))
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
               (when rt (ignore-errors (etaf-activate rt))))))
          ((and proj (equal (plist-get proj :view-type) "board"))
           (when-let* ((rec (tabella-model-focused-record model)))
             (tabella-model-open-record model (plist-get rec :id))))
          (t
           (when rt (ignore-errors (etaf-activate rt)))))))))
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
   'tabella-toggle-or-step
   (lambda ()
     (when-let* ((rec (tabella-model-focused-record model)))
       (let* ((proj (tabella-model-base-projection model))
              (cols (plist-get proj :fields))
              (cidx (or (plist-get (etaf-value (plist-get model :table-sel)) :col) 0))
              (prop (car (nth cidx cols))))
         (if (and (equal (plist-get proj :view-type) "table")
                  prop (equal (alist-get 'type prop) "checkbox"))
             (tabella-model-toggle-record-checkbox model (plist-get rec :id) (alist-get 'key prop))
           (tabella-model-advance-record-status model (plist-get rec :id))))))
   'tabella-materialize
   (lambda ()
     (when-let* ((rec (tabella-model-focused-record model)))
       (let ((rel (tabella-model-materialize-record model (plist-get rec :id))))
         (message "已物化为页面：%s" rel))))
   'tabella-filter (plist-get actions :on-filter)
   'tabella-sort (plist-get actions :on-sort)
   'tabella-toggle-hidden (plist-get actions :on-toggle-hidden)
   'tabella-cycle-calc
   (lambda ()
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
   'tabella-toggle-pin (plist-get actions :on-toggle-pin)
   'tabella-archive
   (lambda ()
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
   'tabella-undo
   (lambda ()
     (if (tabella-model-undo model)
         (message "已撤销上次变更")
       (message "没有可撤销的操作")))))

(defun tabella--switch-view-index (model index)
  "Switch active Base to its INDEX-th named view."
  (when-let* ((proj (tabella-model-base-projection model))
              (views (alist-get 'views (plist-get proj :base)))
              (view (nth index views)))
    (tabella-model-switch-base-view model (alist-get 'id view))))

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
        (etaf-set-value (plist-get model :width) (max 40 (if (>= vw 320) (/ vw 8) vw))))
      (when-let* ((vh (plist-get mount-options :viewport-height)))
        (etaf-set-value (plist-get model :height) (max 12 (if (> vh 120) (/ vh 16) vh)))))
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
      (when-let* ((rt (tabella--runtime buffer)))
        (ignore-errors (etaf-focus rt 'tabella-main)))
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
  (let* ((model (if directory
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
          (choices (cons "(新建独立页面)" (mapcar (lambda (b) (alist-get 'title b)) bases)))
          (pick (completing-read "投递位置：" choices nil t))
          (bid (unless (equal pick "(新建独立页面)")
                 (alist-get 'id (seq-find (lambda (b) (equal (alist-get 'title b) pick)) bases)))))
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
         (sqlite-ok (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
         (typeset-ok (and (fboundp 'etaf-doc-typeset-available-p)
                          (etaf-doc-typeset-available-p))))
    (list :workspace dir
          :exists (file-directory-p dir)
          :index-exists (file-exists-p db)
          :sqlite sqlite-ok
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

(defun tabella-state (session)
  "Return public read-only state snapshot plist of SESSION."
  (let ((snap (etaf-value (plist-get session :snapshot))))
    (list :workspace (alist-get 'name (plist-get snap :workspace))
          :target (etaf-value (plist-get session :target))
          :peek (when-let* ((pk (etaf-value (plist-get session :peek))))
                  (list :record-id (plist-get pk :record-id)
                        :base-id (plist-get pk :base-id)
                        :style (plist-get pk :style)))
          :pages (length (seq-remove (lambda (p) (plist-get p :archived))
                                     (plist-get snap :pages)))
          :bases (length (seq-remove (lambda (b) (eq (alist-get 'archived b) t))
                                     (plist-get snap :bases)))
          :records (length (seq-remove (lambda (r) (plist-get r :archived))
                                       (plist-get snap :records)))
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
         (recs (seq-remove (lambda (r) (plist-get r :archived))
                           (tabella-model--base-records snap base-id))))
    (and prop (tabella-query-calculate recs prop calc-type))))

(provide 'tabella-app)
;;; tabella-app.el ends here
