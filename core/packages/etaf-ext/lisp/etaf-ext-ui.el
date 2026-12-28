;;; etaf-ext-ui.el --- Extension Manager UI workspace for etaf-ext -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Interactive Extension Manager (`etaf-ext-manage' full-buffer workspace and
;; `etaf-ext-manage-popup' centered floating posframe) built on `etaf' and
;; `etaf-ui'.  Inspector card sections live in `etaf-ext-ui-detail'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ext-core)
(require 'etaf-ext-store)
(require 'etaf-ext-runtime)
(require 'etaf-ext-keys)
(require 'etaf-ext-ui-detail)

(declare-function etaf-posframe-show "etaf" (view &rest options))
(declare-function etaf-posframe-hide "etaf" (&optional panel))
(declare-function etaf-posframe-live-p "etaf" (panel))

(defconst etaf-ext--manage-buffer-name "*ETAF 扩展管理*"
  "Buffer name for the full-buffer extension manager.")

(defconst etaf-ext--manage-max-cols 124
  "Maximum character column width of the centered manager workspace shell.")

(defvar etaf-ext--manage-popup-state nil
  "Descriptor plist for the currently open floating manager posframe, or nil.")

(defun etaf-ext--ui-resolve-target (preferred)
  "Return a live non-manager target Runtime, preferring PREFERRED."
  (if (and preferred
           (etaf-runtime-mounted-p preferred)
           (not (eq (plist-get (etaf-runtime-meta preferred) :app)
                    'etaf-ext-manager)))
      preferred
    (cl-find-if
     (lambda (rt)
       (and (etaf-runtime-mounted-p rt)
            (not (eq (plist-get (etaf-runtime-meta rt) :app)
                     'etaf-ext-manager))))
     (etaf-runtime-list))))

(defun etaf-ext--ui-matches-query-p (id query &optional target-rt)
  "Return non-nil when extension ID's manifest or bindings match search QUERY."
  (if (or (null query) (string-empty-p (string-trim query)))
      t
    (let* ((q (downcase (string-trim query)))
           (info (etaf-ext-info id))
           (bindings (condition-case nil
                         (etaf-ext-command-bindings target-rt id)
                       (etaf-ext-error nil))))
      (or (string-search q (downcase (symbol-name id)))
          (string-search q (downcase (or (plist-get info :name) "")))
          (string-search q (downcase (or (plist-get info :description) "")))
          (cl-some
           (lambda (b)
             (or (string-search q (downcase (or (plist-get b :effective-key) "")))
                 (string-search q (downcase (or (plist-get b :dispatch-key) "")))
                 (string-search q (downcase (or (plist-get b :suggested-key) "")))
                 (string-search q (downcase (or (plist-get b :label) "")))))
           bindings)))))

(defun etaf-ext--ui-filtered-ids (filter query target-rt)
  "Return registered extension IDs matching FILTER and QUERY for TARGET-RT."
  (cl-remove-if-not
   (lambda (id)
     (and (etaf-ext--ui-matches-query-p id query target-rt)
          (let ((st (etaf-ext--ui-ext-status id target-rt)))
            (pcase filter
              ('all t)
              ('enabled (etaf-ext-enabled-p id))
              ('active (> (plist-get st :active-count) 0))
              ('errors (or (eq (plist-get st :code) 'suspended)
                           (> (plist-get st :error-count) 0)))
              (_ t)))))
   (etaf-ext-list)))

(defun etaf-ext--ui-target-label (target-rt)
  "Return concise display label for TARGET-RT."
  (if (and target-rt (etaf-runtime-mounted-p target-rt))
      (let* ((meta (etaf-runtime-meta target-rt))
             (app (plist-get meta :app))
             (title (plist-get meta :title))
             (buf (etaf-runtime-buffer target-rt))
             (bname (and (buffer-live-p buf) (buffer-name buf)))
             (raw (cond
                   ((and (stringp title) (not (string-empty-p title))) title)
                   (bname bname)
                   (app (symbol-name app))
                   (t "当前页面"))))
        (truncate-string-to-width raw 28 nil nil "…"))
    "无活跃目标页"))

(defun etaf-ext--ui-switch (enabled on-press theme)
  "Build a quiet borderless ON/OFF switch pill (`● 开' / `○ 关')."
  (let ((bg (if enabled (plist-get theme :ext-success-soft)
              (plist-get theme :ext-surface2)))
        (fg (if enabled (plist-get theme :ext-success)
              (plist-get theme :ext-dim))))
    (etaf-node
     'box (list :flex-shrink 0 :background-color bg :padding '((lh 0) (ch 1))
                :role 'switch :tab-index 0
                :aria-label (if enabled "禁用扩展" "启用扩展")
                :pointer 'hand :on-press on-press)
     (list (etaf-node 'text (list :color fg)
                      (list (if enabled "● 开" "○ 关")))))))

;;;; Workspace Chrome & Extension List Cards

(defun etaf-ext--ui-header
    (engine-on pure-p target-rt ids-all active-on-target
               short-p narrow-p popup-p bump theme)
  "Render calm, restrained top header inside the centered workspace shell."
  (let ((fg (plist-get theme :ext-fg))
        (muted (plist-get theme :ext-muted))
        (dim (plist-get theme :ext-dim))
        (ok (plist-get theme :ext-success))
        (target-lbl (etaf-ext--ui-target-label target-rt)))
    (etaf-node
     'column '(:width stretch :item-gap (lh 0))
     (delq
      nil
      (list
       (etaf-node
        'flex '(:width stretch :justify-content space-between
                :align-items center :flex-wrap wrap :gap ((lh 0) (ch 1)))
        (list
         (etaf-node
          'flex '(:align-items center :gap ((lh 0) (ch 2)))
          (delq
           nil
           (list
            (unless popup-p
              (etaf-node 'text (list :font-weight 'bold :color fg)
                         '("ETAF 扩展中心")))
            (etaf-node
             'flex '(:align-items center :gap ((lh 0) (ch 1)))
             (list (etaf-node 'text (list :color (if engine-on ok dim))
                              (list (if engine-on "●" "○")))
                   (etaf-node 'text (list :color muted)
                              (list (if engine-on "引擎运行中" "引擎已停用")))))
            (when pure-p
              (etaf-ext--ui-pill "● 纯净模式" 'warning theme nil))
            (when popup-p
              (etaf-node 'text (list :color dim)
                         (list (format "目标 %s · %d 已装 · %d 活跃"
                                       target-lbl (length ids-all)
                                       active-on-target)))))))
         (etaf-node
          'flex '(:align-items center :gap ((lh 0) (ch 1)))
          (delq
           nil
           (list
            (when target-rt
              (etaf-ext--ui-action-btn
               (if pure-p "退出纯净 P" "纯净模式 P")
               (lambda ()
                 (etaf-ext-pure-mode-toggle target-rt)
                 (funcall bump))
               (if pure-p 'accent 'surface) theme))
            (etaf-ext--ui-action-btn
             (if engine-on "引擎 ON E" "启用引擎 E")
             (lambda ()
               (etaf-ext-mode (if engine-on -1 1))
               (funcall bump))
             (if engine-on 'surface 'primary) theme)
            (unless narrow-p
              (etaf-ext--ui-action-btn "刷新 g" bump 'ghost theme)))))))
       (unless (or short-p popup-p)
         (etaf-node
          'flex '(:width stretch :justify-content space-between
                  :align-items center :gap ((lh 0) (ch 1)))
          (delq
           nil
           (list
            (etaf-node
             'flex '(:align-items center :gap ((lh 0) (ch 1)))
             (list
              (etaf-node 'text (list :color dim) '("目标页面"))
              (etaf-node 'text (list :color muted) (list target-lbl))
              (etaf-node 'text (list :color dim)
                         (list (format "· %d 已装 · %d 当前页活跃"
                                       (length ids-all) active-on-target)))))
            (unless narrow-p
              (etaf-node 'text (list :color dim) '("按 ? 查看快捷键"))))))))))))

(defun etaf-ext--ui-toolbar
    (filter-ref query-ref ids-all shell-cols prompt-search-fn theme)
  "Render segmented filter strip (`etaf-ui-segmented') and search input."
  (let* ((cur (etaf-value filter-ref))
         (query (or (etaf-value query-ref) ""))
         (has-q (not (string-empty-p (string-trim query))))
         (total (length ids-all))
         (enabled-n (cl-count-if #'etaf-ext-enabled-p ids-all))
         (active-n (cl-count-if
                    (lambda (id) (> (length (etaf-ext-active-runtimes id)) 0))
                    ids-all))
         (err-n (cl-count-if
                 (lambda (id)
                   (or (etaf-ext-suspended-p id)
                       (> (length (etaf-ext-errors id)) 0)))
                 ids-all))
         (tabs (list (cons 'all (format "全部 %d" total))
                     (cons 'enabled (format "已启用 %d" enabled-n))
                     (cons 'active (format "运行中 %d" active-n))
                     (cons 'errors (format "异常 %d" err-n))))
         (surface (plist-get theme :ext-surface))
         (border-soft (plist-get theme :ext-border-soft))
         (sel-bdr (or (plist-get theme :ext-selected-border)
                      (plist-get theme :ext-accent)))
         (fg (plist-get theme :ext-fg))
         (dim (plist-get theme :ext-dim)))
    (etaf-node
     'flex
     (list :width 'stretch
           :border-bottom (list '(px 1) 'solid border-soft)
           :padding '((lh 0) (ch 0))
           :justify-content 'space-between
           :align-items 'center :flex-wrap 'wrap :gap '((lh 0) (ch 1)))
     (delq
      nil
      (list
       (etaf-view
        (etaf-ui-segmented
         :value cur
         :options tabs
         :on-change (lambda (val) (etaf-set-value filter-ref val))))
       (when (>= shell-cols 82)
         (etaf-node
          'flex '(:align-items center :gap ((lh 0) (ch 1)))
          (delq
           nil
           (list
            (etaf-node
             'box (list :width '(ch 32) :tab-index 0
                        :background-color surface
                        :border (list '(px 1) 'solid (if has-q sel-bdr border-soft))
                        :padding '((lh 0) (ch 2))
                        :pointer 'hand :on-press prompt-search-fn)
             (list
              (etaf-node 'text (list :color (if has-q fg dim))
                         (list (if has-q
                                   (format "/ %s"
                                           (truncate-string-to-width query 24 nil nil "…"))
                                 "/ 搜索名称、标识或快捷键…")))))
            (when has-q
              (etaf-ext--ui-action-btn
               "清除" (lambda () (etaf-set-value query-ref ""))
               'ghost theme)))))))))))

(defun etaf-ext--ui-ext-card
    (id selected-p target-rt left-cols select-fn toggle-fn theme)
  "Render one zero-jitter extension summary card for ID inside LEFT-COLS."
  (let* ((info (etaf-ext-info id))
         (name (plist-get info :name))
         (ver (plist-get info :version))
         (desc (or (plist-get info :description) "无描述"))
         (summary (truncate-string-to-width desc (max 18 (- left-cols 6)) nil nil "…"))
         (enabled (etaf-ext-enabled-p id))
         (st (etaf-ext--ui-ext-status id target-rt))
         (st-fg (nth 1 (etaf-ext--ui-tone-colors (plist-get st :tone) theme)))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (dim (plist-get theme :ext-dim))
         (hover (plist-get theme :ext-hover))
         (card-bg (if selected-p
                      (plist-get theme :ext-selected)
                    (plist-get theme :ext-surface)))
         (card-bdr (if selected-p
                       (or (plist-get theme :ext-selected-border)
                           (plist-get theme :ext-border))
                     (plist-get theme :ext-border-soft)))
         (mono (etaf-ext--ui-monogram id info theme))
         (act-lbl (pcase (plist-get info :activation)
                    ('on-match "自动")
                    ('on-condition "条件")
                    (_ "命令"))))
    (etaf-node
     'column
     (list :key id :width 'stretch :background-color card-bg
           :border (list '(px 1) 'solid card-bdr)
           :padding '((lh 1) (ch 2)) :item-gap '(lh 0))
     (list
      (etaf-node
       'flex '(:width stretch :justify-content space-between
               :align-items center :gap ((lh 0) (ch 1)))
       (list
        (etaf-node
         'flex '(:flex-grow 1 :flex-shrink 1 :align-items center
                 :gap ((lh 0) (ch 1)))
         (list
          (etaf-node 'box (list :flex-shrink 0 :background-color (nth 1 mono)
                                :padding '((lh 0) (ch 1)))
                     (list (etaf-node 'text (list :color (nth 2 mono)
                                                  :font-weight 'bold)
                                      (list (nth 0 mono)))))
          (etaf-node
           'box (append (list :flex-grow 1 :flex-shrink 1 :overflow 'hidden
                              :tab-index 0
                              :on-press (lambda () (funcall select-fn id)))
                        (unless selected-p
                          (list :pointer 'hand
                                :hover-style (list :background-color hover))))
           (list (etaf-node 'text (list :font-weight 'bold :color fg)
                            (list name))))))
        (etaf-ext--ui-switch enabled (lambda () (funcall toggle-fn id)) theme)))
      (etaf-node
       'box (list :width 'stretch :tab-index -1 :padding '((lh 0) (ch 0))
                  :on-press (lambda () (funcall select-fn id)))
       (list (etaf-node 'text (list :color muted) (list summary))))
      (etaf-node
       'flex '(:width stretch :justify-content space-between
               :align-items center :padding ((lh 0) (ch 0)))
       (list (etaf-node 'text (list :color st-fg)
                        (list (format "%s %s"
                                      (plist-get st :dot) (plist-get st :label))))
             (etaf-node 'text (list :color dim)
                        (list (format "v%s · %s" ver act-lbl)))))))))

;;;; Manager Root Component & Helpers

(defun etaf-ext--ui-viewport-metrics (win)
  "Return `(COLS ROWS EFF-ROWS)' for WIN accounting for CJK line height."
  (let* ((cols (max 44 (window-body-width win)))
         (rows (max 14 (window-body-height win)))
         (eff-rows
          (if (display-graphic-p (window-frame win))
              (let* ((body-px (max 1 (window-body-height win t)))
                     (buf (window-buffer win))
                     (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
                     (dm (and rt (etaf-runtime-mounted-p rt)
                              (etaf-display-metrics rt)))
                     (base-px (max 10 (or (plist-get dm :line-height) 14)))
                     (line-px (max base-px (ceiling (* 1.16 base-px)))))
                (max 14 (floor body-px line-px)))
            rows)))
    (list cols rows eff-rows)))

(defun etaf-ext--ui-manager-keys
    (sel narrow-p pane-ref target-rt step-sel toggle-fn attach-toggle-fn
         prompt-search-fn bump on-close)
  "Build keyboard shortcut table for `etaf-ext--manager-app'."
  (list
   (list "j" (lambda () (funcall step-sel 1)) "下一个扩展")
   (list "n" (lambda () (funcall step-sel 1)) "下一个扩展")
   (list "k" (lambda () (funcall step-sel -1)) "上一个扩展")
   (list "p" (lambda () (funcall step-sel -1)) "上一个扩展")
   (list "SPC" (lambda () (when sel (funcall toggle-fn sel))) "启用/禁用当前扩展")
   (list "RET" attach-toggle-fn "挂载/卸载到目标页")
   (list "/" prompt-search-fn "按关键词筛选扩展")
   (list "d" (lambda ()
               (when sel
                 (if narrow-p
                     (etaf-set-value pane-ref 'detail)
                   (funcall toggle-fn sel))))
         (if narrow-p "查看扩展详情" "启用/禁用当前扩展"))
   (list "b" (lambda () (etaf-set-value pane-ref 'list)) "返回列表")
   (list "P" (lambda ()
               (when target-rt
                 (etaf-ext-pure-mode-toggle target-rt)
                 (funcall bump)))
         "切换目标页纯净模式")
   (list "E" (lambda ()
               (etaf-ext-mode (if (bound-and-true-p etaf-ext-mode) -1 1))
               (funcall bump))
         "开关全局扩展引擎")
   (list "R" (lambda () (when sel (etaf-ext-reset sel) (funcall bump)))
         "重置选中扩展错误")
   (list "x" (lambda () (when target-rt (etaf-palette target-rt) (funcall bump)))
         "打开命令面板")
   (list "g" bump "刷新列表")
   (list "q" (lambda ()
               (if (and narrow-p (eq (etaf-value pane-ref) 'detail))
                   (etaf-set-value pane-ref 'list)
                 (funcall on-close)))
         "关闭或返回")))

(defun etaf-ext--ui-manager-workspace
    (ids sel pane narrow-p wide-p short-p body-height left-cols
         target-rt pane-ref select-fn toggle-fn bump theme)
  "Render main two-column or narrow single-pane extension workspace."
  (let ((dim (plist-get theme :ext-dim)))
    (if narrow-p
        (if (eq pane 'detail)
            (etaf-node
             'column (list :width 'stretch :height (list 'lh body-height)
                           :overflow 'auto)
             (list (etaf-ext--ui-detail-card
                    sel target-rt nil t
                    (lambda () (etaf-set-value pane-ref 'list))
                    bump theme)))
          (etaf-node
           'column (list :width 'stretch :height (list 'lh body-height)
                         :overflow 'auto :item-gap '(lh 1))
           (if ids
               (mapcar (lambda (id)
                         (etaf-ext--ui-ext-card
                          id (eq id sel) target-rt left-cols select-fn
                          toggle-fn theme))
                       ids)
             (list (etaf-view
                    (etaf-ui-empty
                     :title "暂无匹配扩展"
                     :description "调整筛选标签或搜索词，或通过 etaf-ext-define 注册新扩展。"))))))
      (etaf-node
       'flex (list :width 'stretch :height (list 'lh body-height)
                   :align-items 'stretch
                   :gap (if wide-p '((lh 0) (ch 3)) '((lh 0) (ch 2))))
       (list
        (etaf-node
         'column (list :width (list 'ch left-cols) :flex-shrink 0
                       :height (list 'lh body-height)
                       :overflow 'auto :item-gap '(lh 1))
         (append
          (if ids
              (mapcar (lambda (id)
                        (etaf-ext--ui-ext-card
                         id (eq id sel) target-rt left-cols select-fn
                         toggle-fn theme))
                      ids)
            (list (etaf-view
                   (etaf-ui-empty :title "暂无匹配扩展"
                                  :description "调整筛选条件或按 / 清除搜索词。"))))
          (when (and (not short-p) (<= (length ids) 3))
            (list (etaf-node 'box '(:width stretch :padding ((lh 0) (ch 1)))
                             (list (etaf-node 'text (list :color dim)
                                              '("提示：使用 etaf-ext-define 注册个人扩展"))))))))
        (etaf-node
         'column (list :flex-grow 1 :flex-shrink 1
                       :height (list 'lh body-height) :overflow 'auto)
         (list (etaf-ext--ui-detail-card
                sel target-rt wide-p nil #'ignore bump theme))))))))

(defun etaf-ext--ui-footer-bar (narrow-p vp-badge theme)
  "Render bottom keybinding hint strip and viewport badge for manager shell."
  (let ((dim (plist-get theme :ext-dim)))
    (etaf-node
     'flex
     (list :width 'stretch
           :border-top (list '(px 1) 'solid (plist-get theme :ext-border-soft))
           :padding '((lh 0) (ch 0))
           :justify-content 'space-between :align-items 'center)
     (list
      (etaf-node
       'text (list :color dim)
       (list (if narrow-p
                 "j/k 移动 · d 详情 · SPC 启停 · x 命令 · q 返回"
               "j/k 切换 · SPC 启停 · RET 挂载/卸载 · x 命令面板 · / 搜索 · P 纯净 · E 引擎 · ? 帮助 · q 关闭")))
      (etaf-node 'text (list :color dim) (list vp-badge))))))

(etaf-define-component etaf-ext--manager-app
    (&key theme-ref tick-ref filter-ref query-ref selected-ref pane-ref
          viewport-ref target-ref popup-p on-close on-unmount)
  "Reactive centered-card Extension Manager root component."
  :setup (progn
           (etaf-theme-provide theme-ref)
           (when (functionp on-unmount)
             (etaf-on-unmounted on-unmount))
           nil)
  :render
  (let* ((_tick (etaf-value tick-ref))
         (theme (etaf-value theme-ref))
         (vp (etaf-value viewport-ref))
         (cols (nth 0 vp)) (rows (nth 1 vp))
         (eff-rows (or (nth 2 vp) rows))
         (shell-cols (if popup-p (max 44 (- cols 2))
                       (min etaf-ext--manage-max-cols (max 44 (- cols 4)))))
         (narrow-p (< shell-cols 76)) (wide-p (>= shell-cols 106))
         (short-p (<= eff-rows 18))
         (target-rt (etaf-ext--ui-resolve-target (etaf-value target-ref)))
         (ids-all (etaf-ext-list))
         (ids (etaf-ext--ui-filtered-ids
               (etaf-value filter-ref) (etaf-value query-ref) target-rt))
         (sel-raw (etaf-value selected-ref))
         (sel (if (memq sel-raw ids) sel-raw (car ids)))
         (pane (if narrow-p (etaf-value pane-ref) 'split))
         (bump (lambda () (etaf-set-value tick-ref (1+ (etaf-value tick-ref)))))
         (select-fn (lambda (id)
                      (etaf-set-value selected-ref id)
                      (when narrow-p (etaf-set-value pane-ref 'detail))))
         (toggle-fn (lambda (id)
                      (if (etaf-ext-enabled-p id) (etaf-ext-disable id)
                        (etaf-ext-enable id))
                      (funcall bump)))
         (attach-toggle-fn
          (lambda ()
            (when (and sel target-rt (etaf-runtime-mounted-p target-rt)
                       (etaf-ext-enabled-p sel) (not (etaf-ext-suspended-p sel)))
              (if (memq target-rt (etaf-ext-active-runtimes sel))
                  (etaf-ext-detach sel target-rt)
                (etaf-ext-attach sel target-rt))
              (funcall bump))))
         (prompt-search-fn
          (lambda ()
            (let ((q (read-string "筛选扩展（名称/标识/快捷键，留空清除）: "
                                  (or (etaf-value query-ref) ""))))
              (etaf-set-value query-ref (string-trim q)))))
         (step-sel (lambda (delta)
                     (when ids
                       (let* ((pos (or (cl-position sel ids) 0))
                              (next (max 0 (min (1- (length ids)) (+ pos delta)))))
                         (etaf-set-value selected-ref (nth next ids))))))
         (body-height (max 8 (- eff-rows (if (and short-p (not popup-p)) 5 8))))
         (left-cols (cond (narrow-p shell-cols) (wide-p 42) (t 34)))
         (vp-badge (if (and (not popup-p) (> (- cols shell-cols) 8))
                       (format "%d×%d · 居中 %dch" cols rows shell-cols)
                     (format "%d×%d" cols rows))))
    (etaf-node
     'column
     (list :width 'stretch :cross-align 'center
           :background-color (plist-get theme :ext-canvas)
           :color (plist-get theme :ext-fg)
           :padding (if (or short-p popup-p) '((lh 0) (ch 1))
                      '((lh 1) (ch 2) (lh 0) (ch 2)))
           :on-direction
           (lambda (dir)
             (pcase dir
               ('down (funcall step-sel 1)) ('up (funcall step-sel -1))
               ('left (when narrow-p (etaf-set-value pane-ref 'list)))
               ('right (when (and narrow-p sel)
                         (etaf-set-value pane-ref 'detail)))))
           :keys (etaf-ext--ui-manager-keys
                  sel narrow-p pane-ref target-rt step-sel toggle-fn
                  attach-toggle-fn prompt-search-fn bump on-close))
     (list
      (etaf-node
       'column (list :width (list 'ch shell-cols) :item-gap '(lh 1))
       (list
        (etaf-ext--ui-header
         (bound-and-true-p etaf-ext-mode)
         (and target-rt (etaf-ext-pure-mode-p target-rt))
         target-rt ids-all
         (if target-rt (length (etaf-ext-active-for-runtime target-rt)) 0)
         short-p narrow-p popup-p bump theme)
        (etaf-ext--ui-toolbar
         filter-ref query-ref ids-all shell-cols prompt-search-fn theme)
        (etaf-ext--ui-manager-workspace
         ids sel pane narrow-p wide-p short-p body-height left-cols
         target-rt pane-ref select-fn toggle-fn bump theme)
        (etaf-ext--ui-footer-bar narrow-p vp-badge theme)))))))

;;;; Shared Session Builder & Public Entry Commands

(defun etaf-ext--ui-cancel-timers (timers)
  "Cancel each still-scheduled timer in TIMERS."
  (dolist (tm timers)
    (when (and (timerp tm) (memq tm timer-list))
      (cancel-timer tm))))

(defun etaf-ext--ui-make-session
    (target-runtime init-vp popup-p on-close &optional on-unmount)
  "Create reactive refs, listeners and root View for the extension manager."
  (let* ((origin-rt (or target-runtime
                        (etaf-current-runtime)
                        (etaf-runtime-for-buffer (current-buffer))))
         (target-rt (etaf-ext--ui-resolve-target origin-rt))
         (theme-ref (etaf-ref (etaf-ext-theme)))
         (tick-ref (etaf-ref 0))
         (filter-ref (etaf-ref 'all))
         (query-ref (etaf-ref ""))
         (selected-ref (etaf-ref (car (etaf-ext-list))))
         (pane-ref (etaf-ref 'list))
         (viewport-ref (etaf-ref init-vp))
         (target-ref (etaf-ref target-rt))
         (live-p t)
         (change-listener
          (lambda (&rest _args)
            (when live-p
              (etaf-set-value tick-ref (1+ (etaf-value tick-ref))))))
         (theme-listener
          (lambda (&rest _args)
            (when live-p
              (etaf-set-value theme-ref (etaf-ext-theme)))))
         (cleanup
          (lambda ()
            (when live-p
              (setq live-p nil)
              (remove-hook 'etaf-ext-change-functions change-listener)
              (when (boundp 'enable-theme-functions)
                (remove-hook 'enable-theme-functions theme-listener))
              (when (boundp 'disable-theme-functions)
                (remove-hook 'disable-theme-functions theme-listener)))))
         (unmount-cb (when (functionp on-unmount)
                       (lambda () (funcall on-unmount cleanup))))
         (view (etaf-view
                (etaf-ext--manager-app
                 :theme-ref theme-ref :tick-ref tick-ref
                 :filter-ref filter-ref :query-ref query-ref
                 :selected-ref selected-ref :pane-ref pane-ref
                 :viewport-ref viewport-ref :target-ref target-ref
                 :popup-p popup-p :on-close on-close
                 :on-unmount unmount-cb))))
    (add-hook 'etaf-ext-change-functions change-listener)
    (when (boundp 'enable-theme-functions)
      (add-hook 'enable-theme-functions theme-listener))
    (when (boundp 'disable-theme-functions)
      (add-hook 'disable-theme-functions theme-listener))
    (list :view view :theme-ref theme-ref :viewport-ref viewport-ref
          :cleanup cleanup)))

(defun etaf-ext-manage (&optional target-runtime)
  "Open the interactive ETAF Extension Manager as a full buffer.
When TARGET-RUNTIME is nil, targets the current buffer's mounted Runtime so
per-page Pure Mode, attach/detach and per-app policies apply to that page."
  (interactive)
  (let* ((init-vp (if (frame-live-p (selected-frame))
                      (etaf-ext--ui-viewport-metrics (selected-window))
                    (list 124 34 28)))
         (buf-ref nil)
         (sess (etaf-ext--ui-make-session
                target-runtime init-vp nil
                (lambda ()
                  (when (and buf-ref (buffer-live-p buf-ref))
                    (etaf-app-close buf-ref)))))
         (theme-ref (plist-get sess :theme-ref))
         (viewport-ref (plist-get sess :viewport-ref))
         (cleanup (plist-get sess :cleanup))
         (refit-timers nil)
         (timers-before (copy-sequence timer-list))
         (opened nil))
    (unwind-protect
        (progn
          (setq buf-ref
                (etaf-app-open
                 etaf-ext--manage-buffer-name
                 (plist-get sess :view)
                 :mode-line t
                 :meta '(:app etaf-ext-manager :kind tool :title "ETAF 扩展中心")
                 :background (lambda ()
                               (plist-get (etaf-value theme-ref) :ext-canvas))
                 :foreground (lambda ()
                               (plist-get (etaf-value theme-ref) :ext-fg))
                 :on-fit (lambda (win)
                           (when (window-live-p win)
                             (let ((vp (etaf-ext--ui-viewport-metrics win)))
                               (unless (equal vp (etaf-value viewport-ref))
                                 (etaf-set-value viewport-ref vp)))))
                 :on-close (lambda ()
                             (etaf-ext--ui-cancel-timers refit-timers)
                             (setq refit-timers nil)
                             (funcall cleanup))))
          (setq refit-timers
                (cl-set-difference timer-list timers-before :test #'eq)
                opened t)
          buf-ref)
      (unless opened
        (etaf-ext--ui-cancel-timers
         (cl-set-difference timer-list timers-before :test #'eq))
        (funcall cleanup)))))

(defun etaf-ext--manage-popup-close ()
  "Close the floating Extension Manager posframe if open."
  (when-let* ((st etaf-ext--manage-popup-state))
    (setq etaf-ext--manage-popup-state nil)
    (when-let* ((cleanup (plist-get st :cleanup))
                ((functionp cleanup)))
      (funcall cleanup))
    (when-let* ((panel (plist-get st :panel)))
      (when (and (fboundp 'etaf-posframe-live-p)
                 (etaf-posframe-live-p panel)
                 (fboundp 'etaf-posframe-hide))
        (condition-case nil
            (etaf-posframe-hide panel)
          (etaf-runtime-error nil))))))

(defun etaf-ext--manage-popup-on-unmount (cleanup)
  "Handle external posframe dismissal by clearing popup state and hooks."
  (when (eq (plist-get etaf-ext--manage-popup-state :cleanup) cleanup)
    (setq etaf-ext--manage-popup-state nil))
  (funcall cleanup))

(defun etaf-ext-manage-popup (&optional target-runtime)
  "Toggle the interactive ETAF Extension Manager in a centered floating posframe.
Falls back to `etaf-ext-manage' on non-graphic displays or when `etaf-posframe'
is unavailable."
  (interactive)
  (if (not (etaf-ext--posframe-ready-p))
      (etaf-ext-manage target-runtime)
    (let ((existing (plist-get etaf-ext--manage-popup-state :panel)))
      (if (and existing
               (fboundp 'etaf-posframe-live-p)
               (etaf-posframe-live-p existing))
          (progn
            (etaf-ext--manage-popup-close)
            nil)
        (etaf-ext--manage-popup-close)
        (let* ((fw (max 80 (frame-width)))
               (fh (max 24 (frame-height)))
               (pw (min 126 (max 84 (- fw 10))))
               (ph (min 40 (max 28 (- fh 4))))
               (eff-h (max 20 (floor (* ph 0.84))))
               (sess (etaf-ext--ui-make-session
                      target-runtime (list pw ph eff-h) t
                      #'etaf-ext--manage-popup-close
                      #'etaf-ext--manage-popup-on-unmount))
               (cleanup (plist-get sess :cleanup))
               (opened nil)
               (panel nil))
          (unwind-protect
              (progn
                (setq panel (etaf-posframe-show
                             (plist-get sess :view)
                             :key 'etaf-ext-manage-popup
                             :title "ETAF 扩展中心"
                             :at 'frame-center
                             :width pw :height ph
                             :draggable t :resizable t
                             :focusable t :focus-on-open t
                             :on-escape (lambda (_p)
                                          (etaf-ext--manage-popup-close))
                             :theme 'auto)
                      etaf-ext--manage-popup-state
                      (list :panel panel :cleanup cleanup)
                      opened t)
                panel)
            (unless opened
              (funcall cleanup))))))))

(setq etaf-ext--open-manager-fn #'etaf-ext-manage
      etaf-ext--open-manager-popup-fn #'etaf-ext-manage-popup)

(provide 'etaf-ext-ui)
;;; etaf-ext-ui.el ends here
