;;; etaf-ext-ui-detail.el --- Inspector detail views & shared badges for etaf-ext -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared visual status helpers, interactive conflict-checked command rebinding
;; (without stealing frame focus), and the 5 modular inspector sections
;; (`etaf-ext--ui-detail-header', `etaf-ext--ui-detail-app-policy',
;; `etaf-ext--ui-detail-permissions', `etaf-ext--ui-detail-commands',
;; `etaf-ext--ui-detail-diagnostics') composed by `etaf-ext--ui-detail-card'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ext-core)
(require 'etaf-ext-store)
(require 'etaf-ext-runtime)
(require 'etaf-ext-keys)

(defconst etaf-ext--perm-labels
  '((read-tree . "读取页面树")
    (decorate  . "文本装饰")
    (companion . "伴生面板")
    (override  . "覆写节点")
    (overlay   . "悬浮层")
    (interact  . "语义交互")
    (inspect   . "盒模型检查")
    (storage   . "独立存储")
    (keys      . "快捷键层")
    (popup     . "浮窗面板")
    (notify    . "通知"))
  "Human-readable Chinese labels for `etaf-ext-known-permissions'.")

(defconst etaf-ext--perm-variants
  '((read-tree . neutral)
    (decorate  . info)
    (companion . info)
    (override  . warning)
    (overlay   . info)
    (interact  . warning)
    (inspect   . neutral)
    (storage   . neutral)
    (keys      . neutral)
    (popup     . info)
    (notify    . neutral))
  "Semantic tone variants for permission capsules.")

(defun etaf-ext--ui-perm-label (perm)
  "Return human-readable label for permission symbol PERM."
  (or (cdr (assq perm etaf-ext--perm-labels))
      (symbol-name perm)))

(defun etaf-ext--ui-perm-variant (perm)
  "Return semantic variant for permission symbol PERM."
  (or (cdr (assq perm etaf-ext--perm-variants)) 'neutral))

(defun etaf-ext--ui-infer-target-app (target-rt)
  "Return application symbol declared in TARGET-RT's `:meta :app', or nil."
  (when (and target-rt (etaf-runtime-mounted-p target-rt))
    (plist-get (etaf-runtime-meta target-rt) :app)))

(defun etaf-ext--ui-ext-status (id target-rt)
  "Return status plist `(:code :label :dot :tone :active-count :on-target)'."
  (let* ((enabled (etaf-ext-enabled-p id))
         (susp (etaf-ext-suspended-p id))
         (errs (etaf-ext-errors id))
         (active-rts (etaf-ext-active-runtimes id))
         (active-n (length active-rts))
         (on-target (and target-rt (memq target-rt active-rts) t)))
    (cond
     (susp
      (list :code 'suspended :label "已熔断" :dot "●" :tone 'danger
            :active-count active-n :on-target nil :error-count (length errs)))
     ((not enabled)
      (list :code 'disabled :label "已禁用" :dot "○" :tone 'neutral
            :active-count active-n :on-target nil :error-count (length errs)))
     ((> active-n 0)
      (list :code 'active
            :label (if on-target "运行中" (format "运行 %d 页" active-n))
            :dot "●" :tone 'success
            :active-count active-n :on-target on-target
            :error-count (length errs)))
     (t
      (list :code 'enabled :label "就绪" :dot "○" :tone 'info
            :active-count 0 :on-target nil :error-count (length errs))))))

(defun etaf-ext--ui-format-matches (matches)
  "Format extension `:matches' plist into a concise human-readable line."
  (let ((apps (plist-get matches :apps))
        (kinds (plist-get matches :kinds))
        (uri-re (plist-get matches :uri-regexp))
        (buf-re (plist-get matches :buffer-regexp))
        (pred (plist-get matches :predicate))
        parts)
    (push (cond
           ((or (null apps) (eq apps t)) "全部 ETAF 应用")
           (t (format "应用: %s" (mapconcat #'symbol-name apps ", "))))
          parts)
    (when kinds
      (push (format "类型: %s" (mapconcat #'symbol-name kinds ", ")) parts))
    (when uri-re
      (push (format "URI: %s" uri-re) parts))
    (when buf-re
      (push (format "Buffer: %s" buf-re) parts))
    (when pred
      (push "自定义谓词" parts))
    (mapconcat #'identity (nreverse parts) " · ")))

(defun etaf-ext--ui-tone-colors (tone theme)
  "Return `(BG FG SOFT-BORDER)' for semantic TONE in THEME."
  (pcase tone
    ('success (list (plist-get theme :ext-success-soft)
                    (plist-get theme :ext-success)
                    (plist-get theme :ext-success-border)))
    ('warning (list (plist-get theme :ext-warning-soft)
                    (plist-get theme :ext-warning)
                    (plist-get theme :ext-warning-border)))
    ('danger  (list (plist-get theme :ext-danger-soft)
                    (plist-get theme :ext-danger)
                    (plist-get theme :ext-danger-border)))
    ('info    (list (plist-get theme :ext-accent-soft)
                    (plist-get theme :ext-accent)
                    (plist-get theme :ext-accent-border)))
    (_        (list (plist-get theme :ext-surface2)
                    (plist-get theme :ext-muted)
                    (plist-get theme :ext-border-soft)))))

(defun etaf-ext--ui-monogram (id info theme)
  "Return `(GLYPH BG FG BORDER)' for extension ID and manifest INFO in THEME."
  (let* ((name (or (plist-get info :name) (symbol-name id)))
         (icon (plist-get info :icon))
         (tone (plist-get info :tone))
         (glyph (cond
                 ((and (stringp icon) (not (string-empty-p icon))) icon)
                 ((and (stringp name) (> (length name) 0))
                  (upcase (substring name 0 1)))
                 (t (upcase (substring (symbol-name id) 0 1))))))
    (if tone
        (pcase-let ((`(,bg ,fg ,bdr)
                     (etaf-ext--ui-tone-colors
                      (if (eq tone 'accent) 'info tone) theme)))
          (list glyph bg fg bdr))
      (list glyph (plist-get theme :ext-surface2)
            (plist-get theme :ext-accent) (plist-get theme :ext-border)))))

(defun etaf-ext--ui-pill (label tone theme &optional bold-p bordered-p)
  "Build a calm semantic pill with LABEL in TONE (borderless by default)."
  (pcase-let ((`(,bg ,fg ,bdr) (etaf-ext--ui-tone-colors tone theme)))
    (etaf-node
     'box
     (append (list :flex-shrink 0 :background-color bg :padding '((lh 0) (ch 1)))
             (when (and bordered-p bdr)
               (list :border (list '(px 1) 'solid bdr))))
     (list (etaf-node 'text
                      (list :color fg :font-weight (if bold-p 'bold 'normal))
                      (list label))))))

(defun etaf-ext--ui-action-btn (label on-press variant _theme &optional active-p)
  "Build a standard `etaf-ui-button' for manager actions.
VARIANT maps `primary' to `primary', `ghost' to `ghost', and surface/accent
tiers to `secondary'.  Resting ACTIVE-P controls omit hover and press."
  (let ((btn-variant (pcase variant
                       ('primary 'primary)
                       ('ghost 'ghost)
                       (_ 'secondary)))
        (pad (if (eq variant 'ghost) '((lh 0) (ch 1)) '((lh 0) (ch 2)))))
    (etaf-node
     'etaf-ui-button
     (list :label label
           :variant btn-variant
           :padding pad
           :aria-label label
           :aria-selected (and active-p t)
           :pointer (when (and on-press (not active-p)) 'hand)
           :on-press (unless active-p on-press))
     nil)))

(defun etaf-ext--ui-meta-cell (label value first-p theme)
  "Render one cell of the 4-column metadata strip."
  (let ((border-soft (plist-get theme :ext-border-soft))
        (dim (plist-get theme :ext-dim))
        (fg (plist-get theme :ext-fg)))
    (etaf-node
     'column
     (append (list :flex-grow 1 :flex-shrink 1
                   :padding '((lh 0) (ch 2)) :item-gap '(lh 0))
             (unless first-p
               (list :border-left (list '(px 1) 'solid border-soft))))
     (list (etaf-node 'text (list :color dim) (list label))
           (etaf-node 'text (list :color fg :font-weight 'bold) (list value))))))

(defun etaf-ext--ui-detail-meta-strip (meta-items wide-p theme)
  "Render the 4-cell metadata strip (1x4 on wide viewports, 2x2 otherwise)."
  (let ((surface2 (plist-get theme :ext-surface2))
        (border-soft (plist-get theme :ext-border-soft)))
    (if wide-p
        (etaf-node
         'flex (list :width 'stretch :background-color surface2
                     :padding '((lh 0) (ch 1)))
         (cl-loop for item in meta-items
                  for idx from 0
                  collect (etaf-ext--ui-meta-cell
                           (car item) (cdr item) (= idx 0) theme)))
      (etaf-node
       'column (list :width 'stretch :background-color surface2
                     :padding '((lh 0) (ch 1)) :item-gap '(lh 0))
       (list
        (etaf-node 'flex '(:width stretch)
                   (list (etaf-ext--ui-meta-cell
                          (car (nth 0 meta-items)) (cdr (nth 0 meta-items)) t theme)
                         (etaf-ext--ui-meta-cell
                          (car (nth 1 meta-items)) (cdr (nth 1 meta-items)) nil theme)))
        (etaf-node 'flex (list :width 'stretch
                               :border-top (list '(px 1) 'solid border-soft))
                   (list (etaf-ext--ui-meta-cell
                          (car (nth 2 meta-items)) (cdr (nth 2 meta-items)) t theme)
                         (etaf-ext--ui-meta-cell
                          (car (nth 3 meta-items)) (cdr (nth 3 meta-items)) nil theme))))))))

(defun etaf-ext--ui-perm-chip (perm theme)
  "Render a quiet borderless permission chip for PERM."
  (let* ((variant (etaf-ext--ui-perm-variant perm))
         (label (etaf-ext--ui-perm-label perm))
         (bg (plist-get theme :ext-surface2))
         (muted (plist-get theme :ext-muted))
         (fg (plist-get theme :ext-fg))
         (warn (plist-get theme :ext-warning)))
    (etaf-node
     'box (list :flex-shrink 0 :background-color bg :padding '((lh 0) (ch 1)))
     (list
      (if (eq variant 'warning)
          (etaf-node 'flex '(:align-items center :gap ((lh 0) (ch 1)))
                     (list (etaf-node 'text (list :color warn) '("●"))
                           (etaf-node 'text (list :color fg) (list label))))
        (etaf-node 'text (list :color muted) (list label)))))))

(defun etaf-ext--ui-rebind-command (id cid label target-rt refresh-fn)
  "Interactively record and save a direct key binding for ID's command CID.
Reads the key vector directly via `read-key-sequence-vector' without stealing
Emacs or OS frame input focus."
  (let* ((prompt (format "按下「%s」的新快捷键（C-g 取消）: " label))
         (seq (condition-case nil
                  (read-key-sequence-vector prompt nil t)
                (quit nil))))
    (when (and (vectorp seq) (> (length seq) 0))
      (let ((kdesc (key-description seq)))
        (unless (member kdesc '("C-g" "ESC" "<escape>"))
          (let ((conflict (etaf-ext-check-key-conflict kdesc target-rt id cid)))
            (cond
             ((and conflict (eq (plist-get conflict :kind) 'framework-reserved))
              (message "无法绑定：%s" (plist-get conflict :reason)))
             ((and conflict
                   (not (yes-or-no-p
                         (format "快捷键 %s 存在冲突（%s），仍要绑定吗？"
                                 kdesc (plist-get conflict :reason)))))
              (message "已取消改键"))
             (t
              (etaf-ext-set-key id cid kdesc)
              (message "已将「%s」绑定为 %s" label kdesc)
              (funcall refresh-fn)))))))))

;;;; 5 Modular Detail Card Sub-Sections

(defun etaf-ext--ui-detail-actions
    (id has-popup on-target enabled susp errs target-rt target-live refresh-fn theme)
  "Build primary action button list for the extension detail header."
  (delq
   nil
   (list
    (when (and target-live enabled (not susp))
      (etaf-ext--ui-action-btn
       (if on-target "从目标页卸载" "挂载到目标页")
       (lambda ()
         (if on-target
             (etaf-ext-detach id target-rt)
           (etaf-ext-attach id target-rt))
         (funcall refresh-fn))
       (if on-target 'surface2 'primary) theme))
    (when (and has-popup target-live enabled (not susp))
      (etaf-ext--ui-action-btn
       "打开控制面板"
       (lambda ()
         (etaf-ext-open-popup id target-rt)
         (funcall refresh-fn))
       'surface2 theme))
    (etaf-ext--ui-action-btn
     (if enabled "禁用扩展 (SPC)" "启用扩展 (SPC)")
     (lambda ()
       (if enabled (etaf-ext-disable id) (etaf-ext-enable id))
       (funcall refresh-fn))
     (if enabled 'ghost 'primary) theme)
    (when susp
      (etaf-ext--ui-action-btn
       "解除熔断 (R)"
       (lambda () (etaf-ext-reset id) (funcall refresh-fn))
       'primary theme))
    (when (and (not susp) errs)
      (etaf-ext--ui-action-btn
       "清空错误日志"
       (lambda () (etaf-ext-clear-errors id) (funcall refresh-fn))
       'ghost theme)))))

(defun etaf-ext--ui-detail-title-row (name ver mono st st-fg fg dim)
  "Build hero monogram, extension title, version and status indicator row."
  (etaf-node
   'flex '(:width stretch :justify-content space-between
           :align-items center :gap ((lh 0) (ch 1)))
   (list
    (etaf-node
     'flex '(:align-items center :gap ((lh 0) (ch 1)))
     (list
      (etaf-node 'box (list :flex-shrink 0 :background-color (nth 1 mono)
                            :padding '((lh 0) (ch 1)))
                 (list (etaf-node 'text (list :color (nth 2 mono)
                                              :font-weight 'bold)
                                  (list (nth 0 mono)))))
      (etaf-node 'text (list :font-weight 'bold :color fg) (list name))
      (etaf-node 'text (list :color dim) (list (format "v%s" ver)))))
    (etaf-node 'text (list :color st-fg)
               (list (format "%s %s"
                             (plist-get st :dot) (plist-get st :label)))))))

(defun etaf-ext--ui-detail-header
    (id info st enabled susp errs target-rt target-live wide-p refresh-fn theme)
  "Render hero title, description, primary actions, alert, and metadata strip."
  (let* ((desc (or (plist-get info :description) ""))
         (st-fg (nth 1 (etaf-ext--ui-tone-colors (plist-get st :tone) theme)))
         (mono (etaf-ext--ui-monogram id info theme))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (dim (plist-get theme :ext-dim))
         (act-full (pcase (plist-get info :activation)
                     ('on-match "自动挂载")
                     ('on-condition "按条件自动")
                     (_ "按需命令")))
         (meta-items (list (cons "扩展标识" (symbol-name id))
                           (cons "激活方式" act-full)
                           (cons "执行优先级" (number-to-string (plist-get info :priority)))
                           (cons "活跃页面" (format "%d 页" (plist-get st :active-count)))))
         (actions (etaf-ext--ui-detail-actions
                   id (plist-get info :has-popup) (plist-get st :on-target)
                   enabled susp errs target-rt target-live refresh-fn theme)))
    (etaf-node
     'column '(:width stretch :item-gap (lh 1))
     (delq
      nil
      (list
       (etaf-node
        'column '(:width stretch :item-gap (lh 0))
        (delq
         nil
         (list
          (etaf-ext--ui-detail-title-row
           (plist-get info :name) (plist-get info :version)
           mono st st-fg fg dim)
          (unless (string-empty-p desc)
            (etaf-node 'box '(:width stretch :wrap-mode word
                              :padding ((lh 0) (ch 0) (lh 1) (ch 0)))
                       (list (etaf-node 'text (list :color muted) (list desc)))))
          (etaf-node 'flex '(:width stretch :flex-wrap wrap :gap ((lh 0) (ch 1)))
                     actions))))
       (when susp
         (etaf-view
          (etaf-ui-alert
           :title "熔断保护已触发"
           :message (format "扩展连续报错 %d 次，已自动暂停并清理其页面表现。按 R 或点击「解除熔断」可重新启用。"
                            etaf-ext-circuit-breaker-threshold)
           :variant 'danger)))
       (etaf-ext--ui-detail-meta-strip meta-items wide-p theme))))))

(defun etaf-ext--ui-detail-app-policy-bar
    (id target-app app-pol refresh-fn theme)
  "Render target-app policy row with `etaf-ui-segmented' control."
  (let ((fg (plist-get theme :ext-fg))
        (muted (plist-get theme :ext-muted))
        (dim (plist-get theme :ext-dim))
        (surface2 (plist-get theme :ext-surface2)))
    (etaf-node
     'flex (list :width 'stretch :background-color surface2
                 :padding '((lh 0) (ch 2)) :justify-content 'space-between
                 :align-items 'center :flex-wrap 'wrap :gap '((lh 0) (ch 1)))
     (if target-app
         (list
          (etaf-node
           'flex '(:align-items center :gap ((lh 0) (ch 1)))
           (list (etaf-node 'text (list :color muted) '("当前应用"))
                 (etaf-node 'text (list :color fg :font-weight 'bold)
                            (list (symbol-name target-app)))))
          (etaf-view
           (etaf-ui-segmented
            :value (or app-pol 'default)
            :options '((default . "默认规则")
                       (allow   . "始终允许")
                       (deny    . "禁止运行"))
            :on-change (lambda (val)
                         (etaf-ext-set-app-policy
                          id target-app (unless (eq val 'default) val))
                         (funcall refresh-fn)))))
       (list (etaf-node 'text (list :color dim)
                        '("当前无具名目标应用，将遵循默认匹配规则")))))))

(defun etaf-ext--ui-detail-app-policy
    (id matches target-app app-pol all-policies refresh-fn theme)
  "Render match scope and per-app policy selector (`etaf-ui-segmented')."
  (let ((dim (plist-get theme :ext-dim))
        (saved (and all-policies
                    (mapconcat
                     (lambda (p)
                       (format "%s=%s" (car p)
                               (if (eq (cdr p) 'allow) "允许" "禁止")))
                     all-policies " · "))))
    (etaf-node
     'column '(:width stretch :item-gap (lh 0))
     (delq
      nil
      (list
       (etaf-node
        'flex '(:width stretch :justify-content space-between
                :align-items center :gap ((lh 0) (ch 1)))
        (list (etaf-node 'text (list :color dim) '("适用范围与按应用策略"))
              (etaf-node 'text (list :color dim)
                         (list (format "默认：%s"
                                       (etaf-ext--ui-format-matches matches))))))
       (etaf-ext--ui-detail-app-policy-bar
        id target-app app-pol refresh-fn theme)
       (when saved
         (etaf-node 'text (list :color dim)
                    (list (format "已保存策略: %s" saved)))))))))

(defun etaf-ext--ui-detail-permissions (perms theme)
  "Render declared manifest permissions section."
  (let ((dim (plist-get theme :ext-dim)))
    (etaf-node
     'column '(:width stretch :item-gap (lh 0))
     (list
      (etaf-node 'text (list :color dim)
                 (list (format "声明权限 (%d)" (length perms))))
      (if perms
          (etaf-node
           'flex '(:width stretch :flex-wrap wrap :gap ((lh 0) (ch 1)))
           (mapcar (lambda (p) (etaf-ext--ui-perm-chip p theme)) perms))
        (etaf-node 'text (list :color dim) '("无特殊权限")))))))

(defun etaf-ext--ui-detail-command-btns
    (id cid lbl ovr ekey enabled susp target-rt target-live refresh-fn)
  "Build action buttons (`etaf-ui-button') for one inspector command row."
  (delq
   nil
   (list
    (etaf-node 'etaf-ui-button
               (list :label "改键" :variant 'ghost :pointer 'hand
                     :padding '((lh 0) (ch 1))
                     :on-press (lambda ()
                                 (etaf-ext--ui-rebind-command
                                  id cid lbl target-rt refresh-fn)))
               nil)
    (when (or ovr ekey)
      (etaf-node 'etaf-ui-button
                 (list :label (if ovr "恢复" "解绑")
                       :variant 'ghost :pointer 'hand
                       :padding '((lh 0) (ch 1))
                       :on-press (lambda ()
                                   (if ovr
                                       (etaf-ext-reset-key id cid)
                                     (etaf-ext-set-key id cid :unbound))
                                   (funcall refresh-fn)))
                 nil))
    (when (and target-live enabled (not susp))
      (etaf-node 'etaf-ui-button
                 (list :label "执行 ▸" :variant 'secondary :pointer 'hand
                       :padding '((lh 0) (ch 1))
                       :on-press (lambda ()
                                   (etaf-ext-run-command id cid target-rt)
                                   (funcall refresh-fn)))
                 nil)))))

(defun etaf-ext--ui-detail-command-row
    (id rec idx enabled susp target-rt target-live refresh-fn theme)
  "Render one command row in the inspector keybinding table."
  (let* ((cid (plist-get rec :cmd-id))
         (lbl (plist-get rec :label))
         (ekey (plist-get rec :effective-key))
         (dkey (plist-get rec :dispatch-key))
         (sugg (plist-get rec :suggested-key))
         (ovr (plist-get rec :override))
         (user-p (eq (plist-get rec :source) 'user))
         (kst (plist-get rec :status))
         (conflict (plist-get rec :conflict))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (dim (plist-get theme :ext-dim))
         (accent (plist-get theme :ext-accent))
         (warning (plist-get theme :ext-warning))
         (border-soft (plist-get theme :ext-border-soft))
         (key-bg (cond ((and ekey user-p) (plist-get theme :ext-accent-soft))
                       (ekey (plist-get theme :ext-kbd-bg))
                       (dkey (plist-get theme :ext-canvas))
                       (t nil)))
         (key-fg (cond ((and ekey user-p) accent)
                       (ekey fg)
                       (dkey muted)
                       (t dim)))
         (status-pill
          (cond ((eq kst 'conflict) (etaf-ext--ui-pill "⚠ 冲突已跳过" 'warning theme))
                ((and user-p ekey) (etaf-ext--ui-pill "自定义" 'info theme))
                ((eq ovr :unbound) (etaf-ext--ui-pill "已解绑" 'neutral theme))
                ((eq kst 'policy-skipped) (etaf-ext--ui-pill "仅前缀" 'neutral theme))))
         (key-box
          (etaf-node
           'box (append (list :width '(ch 13) :flex-shrink 0
                              :padding '((lh 0) (ch 1)) :text-align 'center)
                        (when key-bg (list :background-color key-bg)))
           (list (etaf-node 'text (list :color key-fg
                                        :font-weight (if ekey 'bold 'normal))
                            (list (or ekey dkey "未绑定"))))))
         (row-btns (etaf-ext--ui-detail-command-btns
                    id cid lbl ovr ekey enabled susp target-rt target-live
                    refresh-fn)))
    (etaf-node
     'column
     (append (list :width 'stretch :item-gap '(lh 0) :padding '((lh 0) (ch 2)))
             (when (> idx 0)
               (list :border-top (list '(px 1) 'solid border-soft))))
     (delq
      nil
      (list
       (etaf-node
        'flex '(:width stretch :justify-content space-between
                :align-items center :gap ((lh 0) (ch 1)))
        (list
         (etaf-node 'flex '(:align-items center :gap ((lh 0) (ch 1)))
                    (delq nil (list key-box
                                    (etaf-node 'text (list :color fg) (list lbl))
                                    status-pill)))
         (etaf-node 'flex '(:align-items center :gap ((lh 0) (ch 1)) :flex-shrink 0)
                    row-btns)))
       (when (and (eq kst 'conflict) conflict)
         (etaf-node
          'box '(:width stretch :wrap-mode word
                 :padding ((lh 0) (ch 0) (lh 0) (ch 14)))
          (list (etaf-node
                 'text (list :color warning)
                 (list (format "直达键 %s：%s"
                               (or (and (stringp ovr) ovr) sugg "")
                               (or (plist-get conflict :reason) "存在冲突"))))))))))))

(defun etaf-ext--ui-detail-commands
    (id cmds enabled susp target-rt target-live refresh-fn theme)
  "Render commands and conflict-checked keybindings section when CMDS exist."
  (when cmds
    (let* ((bindings (etaf-ext-command-bindings target-rt id))
           (pst (etaf-ext--prefix-status target-rt))
           (epfx (plist-get (car bindings) :prefix-key))
           (dim (plist-get theme :ext-dim))
           (warning (plist-get theme :ext-warning))
           (surface2 (plist-get theme :ext-surface2))
           (pfx-summary
            (pcase (plist-get pst :status)
              ('active
               (if epfx
                   (format "统一入口 %s %s · 策略 %s"
                           (plist-get pst :key) epfx etaf-ext-keybinding-policy)
                 (format "统一入口 %s · 策略 %s"
                         (plist-get pst :key) etaf-ext-keybinding-policy)))
              ('conflict
               (format "⚠ 前缀 %s 冲突 · 策略 %s"
                       (plist-get pst :key) etaf-ext-keybinding-policy))
              (_
               (format "统一前缀关闭 · 策略 %s" etaf-ext-keybinding-policy)))))
      (etaf-node
       'column '(:width stretch :item-gap (lh 0))
       (list
        (etaf-node
         'flex '(:width stretch :justify-content space-between
                 :align-items center :gap ((lh 0) (ch 1)))
         (list
          (etaf-node 'text (list :color dim)
                     (list (format "命令与快捷键 (%d)" (length bindings))))
          (etaf-node 'text (list :color (if (eq (plist-get pst :status) 'conflict)
                                            warning dim))
                     (list pfx-summary))))
        (etaf-node
         'column (list :width 'stretch :background-color surface2 :item-gap '(lh 0))
         (cl-loop for rec in bindings
                  for idx from 0
                  collect (etaf-ext--ui-detail-command-row
                           id rec idx enabled susp target-rt target-live
                           refresh-fn theme))))))))

(defun etaf-ext--ui-detail-diagnostics (errs theme)
  "Render recent error diagnostics section when ERRS is non-empty."
  (when errs
    (let ((fg (plist-get theme :ext-fg))
          (canvas (plist-get theme :ext-canvas))
          (danger (plist-get theme :ext-danger)))
      (etaf-node
       'column '(:width stretch :item-gap (lh 0))
       (cons
        (etaf-node 'text (list :font-weight 'bold :color danger)
                   (list (format "最近错误日志 (%d)" (length errs))))
        (mapcar
         (lambda (e)
           (etaf-node
            'box (list :width 'stretch :background-color canvas
                       :border-left (list '(px 2) 'solid danger)
                       :padding '((lh 0) (ch 2)))
            (list (etaf-node 'text (list :color fg)
                             (list (format "[%s · %s] %s"
                                           (plist-get e :time)
                                           (plist-get e :phase)
                                           (plist-get e :message)))))))
         (cl-subseq errs 0 (min 6 (length errs)))))))))

(defun etaf-ext--ui-detail-card (id target-rt wide-p narrow-p back-fn refresh-fn theme)
  "Render the elevated inspector card for extension ID."
  (let ((surface (plist-get theme :ext-surface))
        (border-soft (plist-get theme :ext-border-soft)))
    (if (null id)
        (etaf-node
         'column (list :width 'stretch :background-color surface
                       :border (list '(px 1) 'solid border-soft)
                       :padding '((lh 2) (ch 3)))
         (list (etaf-view
                (etaf-ui-empty :title "未选择扩展"
                               :description "请在左侧卡片列表中选择一个扩展查看详情。"))))
      (let* ((info (etaf-ext-info id))
             (enabled (etaf-ext-enabled-p id))
             (susp (etaf-ext-suspended-p id))
             (errs (etaf-ext-errors id))
             (st (etaf-ext--ui-ext-status id target-rt))
             (target-live (and target-rt (etaf-runtime-mounted-p target-rt)))
             (target-app (etaf-ext--ui-infer-target-app target-rt))
             (app-pol (and target-app (etaf-ext-app-policy id target-app)))
             (all-policies (etaf-ext-app-policies id)))
        (etaf-node
         'column
         (list :width 'stretch :background-color surface
               :border (list '(px 1) 'solid border-soft)
               :padding (if narrow-p '((lh 1) (ch 2)) '((lh 1) (ch 3)))
               :item-gap '(lh 1))
         (delq
          nil
          (list
           (when narrow-p
             (etaf-node 'flex '(:width stretch :justify-content space-between)
                        (list (etaf-ext--ui-action-btn
                               "← 返回列表 (b)" back-fn 'surface2 theme))))
           (etaf-ext--ui-detail-header
            id info st enabled susp errs target-rt target-live wide-p
            refresh-fn theme)
           (etaf-ext--ui-detail-app-policy
            id (plist-get info :matches) target-app app-pol all-policies
            refresh-fn theme)
           (etaf-ext--ui-detail-permissions
            (plist-get info :permissions) theme)
           (etaf-ext--ui-detail-commands
            id (plist-get info :commands) enabled susp target-rt target-live
            refresh-fn theme)
           (etaf-ext--ui-detail-diagnostics errs theme))))))))

(provide 'etaf-ext-ui-detail)
;;; etaf-ext-ui-detail.el ends here
