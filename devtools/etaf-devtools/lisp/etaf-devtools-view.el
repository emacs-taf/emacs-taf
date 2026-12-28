;;; etaf-devtools-view.el --- Keys, Runtime and responsive shell for etaf-devtools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Renders Panels 5-6 (Keys/Focus/Regions diagnostics and Runtime/Viewport QA
;; controls) plus the `etaf-devtools' responsive shell (`etaf-devtools-root'),
;; top target/picker/highlight/dock header bar, 6-tab navigation strip, and
;; 3-tier responsive workspace layout (`wide' / `medium' / `narrow').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-devtools-core)
(require 'etaf-devtools-overlay)
(require 'etaf-devtools-target)
(require 'etaf-devtools-model)
(require 'etaf-devtools-view-tree)
(require 'etaf-devtools-view-panels)

;;;; Panel 5: Keys, Focus & Regions

(defun etaf-devtools--keys-header-bar (session fid fref in-act scheme pal)
  "Render active focus status strip at top of Keys panel."
  (let ((focus-txt
         (if fid
             (format "Host #%d%s" fid
                     (if (and fref
                              (not (and (consp fref)
                                        (eq (car fref) 'etaf-host))))
                         (format " (%s)" fref)
                       ""))
           "无焦点")))
    (etaf-view
     (flex :flex-direction 'row :width 'stretch
           :padding '((lh 0) (ch 1))
           :background-color (plist-get pal :surface)
           :border-bottom-width '(px 1) :border-bottom-style 'solid
           :border-bottom-color (plist-get pal :line-soft)
           :column-gap '(ch 1) :align-items 'center
           (text :color (plist-get pal :muted) "焦点:")
           (text :color (plist-get pal :accent) :font-weight 'bold
                 (expr focus-txt))
           (text :color (plist-get pal :dim)
                 (expr (format "· 输入会话:%s · 方向:%s"
                               (if in-act "活跃" "否") scheme)))
           (box :flex-basis '(ch 0) :flex-grow 1)
           (expr (etaf-devtools--action-btn
                  "刷新" pal
                  (lambda () (etaf-devtools--refresh-focus session))
                  "刷新焦点快照"))))))

(defun etaf-devtools--focus-stop-row (session rt st row-idx pal)
  "Render one focusable Tab stop row in Keys panel."
  (let* ((hid (plist-get st :host-id))
         (ref (plist-get st :ref))
         (cur (plist-get st :focused-p))
         (fg (plist-get st :focus-group))
         (lbl (or (plist-get st :label)
                  (and ref
                       (not (and (consp ref) (eq (car ref) 'etaf-host)))
                       (format ":ref %s" ref))
                  "")))
    (etaf-view
     (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
          :tab-index 0
          :background-color (if cur (plist-get pal :select) (plist-get pal :bg))
          :pointer (unless cur 'hand)
          :hover-style (unless cur
                         (list :background-color (plist-get pal :hover)))
          :on-press (lambda ()
                      (when (and rt (etaf-runtime-mounted-p rt) ref)
                        (etaf-devtools--safe-focus-host rt ref)
                        (etaf-devtools--refresh-focus session))
                      (etaf-devtools--session-select-node session 'host hid t))
          (text :color (plist-get pal :dim) (expr (format "%2d." row-idx)))
          (text :color (if cur (plist-get pal :accent) (plist-get pal :ink))
                :font-weight (if cur 'bold 'normal)
                (expr (format "%s #%d" (plist-get st :tag) hid)))
          (text :color (plist-get pal :muted) (expr lbl))
          (expr (when fg
                  (etaf-view
                   (text :color (plist-get pal :kw)
                         (expr (format "[group:%s]" fg))))))))))

(defun etaf-devtools--region-row (reg pal)
  "Render one declared workspace `:region' row."
  (let* ((k (plist-get reg :key))
         (k-txt (cond ((null k) "")
                      ((characterp k) (format "[M-g %c]" k))
                      (t (format "[M-g %s]" k)))))
    (etaf-view
     (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
          (text :color (plist-get pal :accent) :font-weight 'bold
                (expr (format "%s" (plist-get reg :id))))
          (text :color (plist-get pal :ink)
                (expr (or (plist-get reg :label) "")))
          (text :color (plist-get pal :kw) (expr k-txt))
          (text :color (plist-get pal :dim)
                (expr (format "enter:%S" (plist-get reg :enter))))))))

(defun etaf-devtools--key-group-view (grp pal)
  "Render one keybinding scope group in Keys panel."
  (let ((entries (or (plist-get grp :entries) nil)))
    (etaf-view
     (column :padding '((lh 0) (ch 1))
             (text :color (plist-get pal :muted) :font-weight 'bold
                   (expr (or (plist-get grp :title) "Keys")))
             (expr
              (mapcar
               (lambda (ent)
                 (etaf-view
                  (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
                       (text :color (plist-get pal :kw) :font-weight 'bold
                             (expr (format "%-8s" (or (plist-get ent :key) ""))))
                       (text :color (plist-get pal :ink)
                             (expr (or (plist-get ent :label) ""))))))
               (cl-subseq entries 0 (min 14 (length entries)))))))))

(defun etaf-devtools--keys-pane-view (session pal height-rows)
  "Render Focus stops, Regions topology and active Key scope diagnostics."
  (let* ((rt (etaf-value (etaf-devtools-session-target-ref session)))
         (finfo (etaf-value (etaf-devtools-session-focus-snap-ref session))))
    (if (not finfo)
        (etaf-view
         (box :padding '((lh 1) (ch 2))
              (text :color (plist-get pal :muted)
                    "点击刷新或切换到目标应用查看焦点与键位作用域")))
      (let ((stops (plist-get finfo :stops))
            (regions (plist-get finfo :regions))
            (groups (plist-get (plist-get finfo :help) :groups)))
        (etaf-view
         (column :width 'stretch :item-gap '(lh 0)
                 (expr (etaf-devtools--keys-header-bar
                        session
                        (plist-get finfo :focused-host-id)
                        (plist-get finfo :focused-host-ref)
                        (plist-get finfo :input-active-p)
                        (plist-get finfo :direction-scheme)
                        pal))
                 (box :width 'stretch :height (list 'lh (max 6 height-rows))
                      :overflow 'scroll
                      (column :width 'stretch :padding '((lh 0) (ch 1))
                              :item-gap '(lh 0)
                              (text :color (plist-get pal :ink) :font-weight 'bold
                                    (expr (format "Tab Focus Stops (%d · 点击测试聚焦)"
                                                  (length stops))))
                              (expr
                               (if stops
                                   (cl-loop
                                    for st in stops for idx from 1 collect
                                    (etaf-devtools--focus-stop-row
                                     session rt st idx pal))
                                 (list (etaf-view
                                        (text :color (plist-get pal :dim)
                                              "  (当前作用域无可聚焦控件)")))))
                              (box :padding '((lh 1) (ch 0) (lh 0) (ch 0))
                                   (text :color (plist-get pal :ink)
                                         :font-weight 'bold
                                         (expr (format "Declared Regions (%d)"
                                                       (length regions)))))
                              (expr
                               (if regions
                                   (mapcar (lambda (reg)
                                             (etaf-devtools--region-row reg pal))
                                           regions)
                                 (list (etaf-view
                                        (text :color (plist-get pal :dim)
                                              "  (未声明 :region)")))))
                              (box :padding '((lh 1) (ch 0) (lh 0) (ch 0))
                                   (text :color (plist-get pal :ink)
                                         :font-weight 'bold
                                         "生效键位作用域 (:keys)"))
                              (expr
                               (mapcar (lambda (grp)
                                         (etaf-devtools--key-group-view grp pal))
                                       groups))))))))))

;;;; Panel 6: Runtime Targets, QA Acceptance Tools & Logs

(defun etaf-devtools--runtime-target-row (session rt target pal)
  "Render one mounted ETAF Runtime target switcher row."
  (let* ((sel (eq rt target))
         (live-p (and (recordp rt) (eq (type-of rt) 'etaf-runtime)
                      (etaf-runtime-mounted-p rt)))
         (vp (when live-p (etaf-runtime-viewport rt)))
         (rev (if live-p (etaf-runtime-revision rt) 0)))
    (etaf-view
     (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
          :tab-index 0
          :background-color (if sel (plist-get pal :select) (plist-get pal :bg))
          :border-left-width '(px 3)
          :border-left-style 'solid
          :border-left-color (if sel (plist-get pal :accent) (plist-get pal :bg))
          :pointer (unless sel 'hand)
          :hover-style (unless sel
                         (list :background-color (plist-get pal :hover)))
          :on-press (lambda ()
                      (etaf-devtools--session-set-target session rt t))
          (text :color (if sel (plist-get pal :accent) (plist-get pal :ink))
                :font-weight (if sel 'bold 'normal)
                (expr (etaf-devtools--runtime-label rt)))
          (text :color (plist-get pal :muted)
                (expr (if vp (format "%dpx × %dL" (car vp) (cdr vp)) "")))
          (text :color (plist-get pal :dim) (expr (format "rev:%d" rev)))))))

(defun etaf-devtools--runtime-pane-view (session pal height-rows)
  "Render multi-target Runtime list, QA viewport presets and diagnostics log."
  (let* ((target (etaf-value (etaf-devtools-session-target-ref session)))
         (targets (etaf-value (etaf-devtools-session-targets-ref session)))
         (preset (etaf-value (etaf-devtools-session-viewport-preset-ref session)))
         (logs (etaf-value (etaf-devtools-session-logs-ref session)))
         (presets '((wide . "宽屏") (ordinary . "常规") (compact . "窄屏")
                    (short . "矮屏") (auto . "恢复窗口"))))
    (etaf-view
     (column :item-gap '(lh 0)
             (box :height (list 'lh (max 8 height-rows))
                  :overflow 'scroll
                  (column :padding '((lh 0) (ch 1)) :item-gap '(lh 0)
                          (text :color (plist-get pal :ink) :font-weight 'bold
                                (expr (format "已挂载 ETAF Runtimes (%d)"
                                              (length targets))))
                          (expr
                           (if targets
                               (mapcar
                                (lambda (rt)
                                  (etaf-devtools--runtime-target-row
                                   session rt target pal))
                                targets)
                             (list (etaf-view
                                    (text :color (plist-get pal :dim)
                                          "  (当前无其他挂载中的 ETAF Runtime)")))))
                          (box :padding '((lh 1) (ch 0) (lh 0) (ch 0))
                               (text :color (plist-get pal :ink) :font-weight 'bold
                                     "一键视口验收模拟 (etaf-runtime-refit)"))
                          (row :padding '((lh 0) (ch 0)) :item-gap '(ch 1)
                               (expr
                                (mapcar
                                 (lambda (pr)
                                   (etaf-devtools--chip
                                    (cdr pr) (eq preset (car pr)) pal
                                    (lambda ()
                                      (etaf-devtools--session-apply-viewport
                                       session (car pr)))
                                    (plist-get pal :accent)))
                                 presets))
                               (expr (etaf-devtools--action-btn
                                      "强制 Flush" pal
                                      (lambda ()
                                        (when (and target
                                                   (etaf-runtime-mounted-p target))
                                          (etaf-runtime-flush target)
                                          (etaf-devtools--refresh-target session t)))
                                      "结算目标待提交更新")))
                          (box :padding '((lh 1) (ch 0) (lh 0) (ch 0))
                               (text :color (plist-get pal :ink)
                                     :font-weight 'bold "事件与诊断日志"))
                          (expr
                           (if logs
                               (etaf-view
                                (etaf-ui-log
                                 :rows (cl-subseq logs 0 (min 30 (length logs)))))
                             (etaf-view
                              (text :color (plist-get pal :dim)
                                    "  (暂无事件)"))))))))))

;;;; Top bar & Tab bar

(defun etaf-devtools--target-switcher-btn (session target targets tname pal)
  "Render target Runtime switcher button in top header bar."
  (let ((multi (> (length targets) 1))
        (ln (plist-get pal :line)))
    (etaf-view
     (box :padding '((lh 0) (ch 1))
          :background-color (plist-get pal :surface2)
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color ln
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color ln
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color ln
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color ln
          :flex-shrink 0
          :tab-index 0
          :aria-label "切换调试目标"
          :pointer (when multi 'hand)
          :hover-style (when multi
                         (list :background-color (plist-get pal :hover)))
          :help-echo "点击循环切换已挂载的 ETAF 目标 buffer"
          :on-press (lambda ()
                      (when (> (length targets) 1)
                        (let* ((idx (or (cl-position target targets :test #'eq) 0))
                               (next (nth (mod (1+ idx) (length targets))
                                          targets)))
                          (etaf-devtools--session-set-target session next t))))
          (text :color (plist-get pal :ink) :font-weight 'bold
                (expr (if multi (format "%s ▾" tname) tname)))))))

(defun etaf-devtools--inspect-btn (session target picking compact pal)
  "Render Element Picker button in top header bar."
  (let ((acc (plist-get pal :accent)))
    (etaf-view
     (box :padding '((lh 0) (ch 1))
          :background-color (if picking acc (plist-get pal :accent-soft))
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color acc
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color acc
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color acc
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color acc
          :flex-shrink 0
          :tab-index 0
          :aria-label "进入元素拾取器"
          :aria-selected picking
          :pointer (unless picking 'hand)
          :help-echo "进入元素拾取器 (i)"
          :on-press (lambda () (etaf-devtools--session-inspect session target))
          (text :color (if picking (plist-get pal :accent-fg) acc)
                :font-weight 'bold
                (expr (if compact "拾取" "拾取 i")))))))

(defun etaf-devtools--header-view (session pal layout)
  "Render top target bar matching the approved visual design."
  (let* ((target (etaf-value (etaf-devtools-session-target-ref session)))
         (targets (etaf-value (etaf-devtools-session-targets-ref session)))
         (pinned (etaf-value (etaf-devtools-session-pinned-ref session)))
         (hl (etaf-value (etaf-devtools-session-highlight-ref session)))
         (picking (etaf-value (etaf-devtools-session-picker-active-ref session)))
         (dock (etaf-value (etaf-devtools-session-dock-ref session)))
         (compact (eq layout 'narrow))
         (tname (if target
                    (etaf-devtools--truncate
                     (etaf-devtools--runtime-label target)
                     (if compact 15 22))
                  "无 ETAF 目标"))
         (dock-label (cond
                      (compact "切窗")
                      ((eq dock 'right) "右侧 d")
                      ((eq dock 'bottom) "底部 d")
                      (t "浮窗 d"))))
    (etaf-view
     (flex :flex-direction 'row
           :width 'stretch
           :padding '((lh 0) (ch 1))
           :background-color (plist-get pal :surface)
           :border-bottom-width '(px 1) :border-bottom-style 'solid
           :border-bottom-color (plist-get pal :line)
           :column-gap '(ch 1)
           :align-items 'center
           (expr (etaf-devtools--target-switcher-btn
                  session target targets tname pal))
           (expr (unless compact
                   (etaf-devtools--chip
                    (if pinned "Pin ●" "Pin") pinned pal
                    (lambda ()
                      (etaf-update-value
                       (etaf-devtools-session-pinned-ref session) #'not))
                    (plist-get pal :accent)
                    "锁定当前目标或自动跟随活跃 ETAF buffer (p)")))
           (box :flex-basis '(ch 0) :flex-grow 1)
           (expr (etaf-devtools--inspect-btn
                  session target picking compact pal))
           (expr (unless compact
                   (etaf-devtools--chip
                    "闪框 h" hl pal
                    (lambda ()
                      (when target
                        (let ((next (not hl)))
                          (etaf-devtools--set-highlight-updates target next)
                          (etaf-set-value
                           (etaf-devtools-session-highlight-ref session) next))))
                    (plist-get pal :ok)
                    "开关重绘热区闪框 (h)")))
           (expr (etaf-devtools--chip
                  dock-label nil pal
                  (lambda () (etaf-devtools--session-toggle-dock session))
                  nil
                  "切换右侧停靠 / 底部停靠 / 浮动 Posframe (d)"))))))

(defun etaf-devtools--tab-btn (session tid label sel pal)
  "Render one tab button in the 6-tab navigation strip."
  (etaf-view
   (box :key tid
        :padding '((lh 0) (ch 1))
        :background-color (if sel
                              (plist-get pal :accent-soft)
                            (plist-get pal :bg))
        :border-bottom-width '(px 1)
        :border-bottom-style 'solid
        :border-bottom-color (if sel
                                 (plist-get pal :accent)
                               (plist-get pal :bg))
        :flex-shrink 0
        :tab-index 0
        :aria-label label
        :aria-selected sel
        :pointer (unless sel 'hand)
        :hover-style (unless sel
                       (list :background-color (plist-get pal :hover)))
        :on-press (lambda ()
                    (etaf-set-value (etaf-devtools-session-tab-ref session) tid)
                    (etaf-set-value
                     (etaf-devtools-session-narrow-detail-ref session) nil)
                    (when (eq tid 'keys) (etaf-devtools--refresh-focus session))
                    (when (eq tid 'perf) (etaf-devtools--refresh-perf session)))
        (text :color (if sel (plist-get pal :accent) (plist-get pal :muted))
              :font-weight (if sel 'bold 'normal)
              (expr label)))))

(defun etaf-devtools--tabs-view (session pal layout)
  "Render 6-tab navigation strip with zero hover on active tab."
  (let* ((active (etaf-value (etaf-devtools-session-tab-ref session)))
         (compact (eq layout 'narrow))
         (items (if compact
                    '((tree . "1 树") (styles . "2 样") (state . "3 态")
                      (perf . "4 能") (keys . "5 键") (runtime . "6 运"))
                  '((tree . "1 Tree") (styles . "2 Styles") (state . "3 State")
                    (perf . "4 Perf") (keys . "5 Keys")
                    (runtime . "6 Runtime")))))
    (etaf-view
     (row :width 'stretch
          :padding '((lh 0) (ch 1))
          :background-color (plist-get pal :bg)
          :border-bottom-width '(px 1) :border-bottom-style 'solid
          :border-bottom-color (plist-get pal :line)
          :item-gap (if compact '(ch 0) '(ch 1))
          :focus-group 'horizontal
          (expr
           (mapcar (lambda (item)
                     (etaf-devtools--tab-btn
                      session (car item) (cdr item)
                      (eq (car item) active) pal))
                   items))))))

;;;; Main responsive shell component

(defun etaf-devtools--cycle-viewport-preset (session)
  "Advance SESSION's simulated target viewport to the next preset."
  (let* ((order '(wide ordinary compact short auto))
         (cur (etaf-value (etaf-devtools-session-viewport-preset-ref session)))
         (idx (or (cl-position cur order) 0))
         (next (nth (mod (1+ idx) (length order)) order)))
    (etaf-devtools--session-apply-viewport session next)))

(defun etaf-devtools--root-keys
    (session layout tab narrow-detail target host comp)
  "Build root `:keys' bindings table for `etaf-devtools-root'."
  `(("1" ,(lambda ()
            (etaf-set-value (etaf-devtools-session-tab-ref session) 'tree)
            (etaf-set-value
             (etaf-devtools-session-narrow-detail-ref session) nil))
     "Tree 面板")
    ("2" ,(lambda ()
            (etaf-set-value (etaf-devtools-session-tab-ref session) 'styles))
     "Styles 面板")
    ("3" ,(lambda ()
            (etaf-set-value (etaf-devtools-session-tab-ref session) 'state))
     "State 面板")
    ("4" ,(lambda ()
            (etaf-set-value (etaf-devtools-session-tab-ref session) 'perf)
            (etaf-devtools--refresh-perf session))
     "Perf 面板")
    ("5" ,(lambda ()
            (etaf-set-value (etaf-devtools-session-tab-ref session) 'keys)
            (etaf-devtools--refresh-focus session))
     "Keys 与焦点面板")
    ("6" ,(lambda ()
            (etaf-set-value (etaf-devtools-session-tab-ref session) 'runtime))
     "Runtime 面板")
    ("i" ,(lambda () (etaf-devtools--session-inspect session target))
     "元素拾取器")
    ("h" ,(lambda ()
            (when target
              (let ((next (not (etaf-devtools--highlight-enabled-p target))))
                (etaf-devtools--set-highlight-updates target next)
                (etaf-set-value
                 (etaf-devtools-session-highlight-ref session) next))))
     "重绘热区闪框")
    ("r" ,(lambda () (etaf-devtools--session-toggle-recording session))
     "深度性能录制")
    ("m" ,(lambda ()
            (etaf-update-value
             (etaf-devtools-session-tree-mode-ref session)
             (lambda (cur) (if (eq cur 'full) 'components 'full))))
     "切换组件/完整树")
    ("p" ,(lambda ()
            (etaf-update-value
             (etaf-devtools-session-pinned-ref session) #'not))
     "钉住/跟随目标")
    ("d" ,(lambda () (etaf-devtools--session-toggle-dock session))
     "切换停靠与浮窗")
    ("j" ,(lambda () (etaf-devtools--step-selection session 1)) "下一个节点")
    ("k" ,(lambda () (etaf-devtools--step-selection session -1)) "上一个节点")
    ("g" ,(lambda ()
            (when-let* ((cname (or (and comp (plist-get comp :name))
                                   (and host
                                        (plist-get host :owner-component-name)))))
              (etaf-devtools--jump-to-component
               cname (and comp (plist-get comp :source-file)))))
     "跳转组件源码")
    ("v" ,(lambda ()
            (when (and target (etaf-runtime-mounted-p target) host)
              (etaf-devtools--safe-scroll-host target (plist-get host :ref))
              (etaf-devtools--overlay-highlight-host
               target (plist-get host :id) t session)))
     "滚入视口并高亮")
    ("a" ,(lambda ()
            (when (and target (etaf-runtime-mounted-p target) host
                       (plist-get host :has-press-p))
              (etaf-runtime-trigger-host-press target (plist-get host :id))))
     "触发节点点击")
    ("R" ,(lambda () (etaf-devtools--refresh-target session t)) "手动刷新快照")
    ("W" ,(lambda () (etaf-devtools--cycle-viewport-preset session))
     "循环模拟目标视口")
    ("RET" ,(lambda ()
              (when (and (eq layout 'narrow) (eq tab 'tree) (not narrow-detail))
                (etaf-set-value
                 (etaf-devtools-session-narrow-detail-ref session) t)))
     "查看详情")))

(defun etaf-devtools--tree-tab-body
    (session pal layout body-rows cols narrow-detail)
  "Render responsive `tree' tab body across `wide', `medium' and `narrow'."
  (pcase layout
    ('wide
     (let ((tree-cols (max 36 (/ (* cols 45) 100))))
       (etaf-view
        (flex :flex-direction 'row :width 'stretch :column-gap '(ch 0)
              (box :flex-basis '(ch 0) :flex-grow 45
                   :border-right-width '(px 1) :border-right-style 'solid
                   :border-right-color (plist-get pal :line)
                   (expr (etaf-devtools--tree-pane-view
                          session pal layout (- body-rows 2) tree-cols)))
              (box :flex-basis '(ch 0) :flex-grow 55
                   (expr (etaf-devtools--styles-inspector-view
                          session pal (- body-rows 2))))))))
    ('medium
     (let* ((top-h (max 5 (/ (* body-rows 41) 100)))
            (bot-h (max 6 (- body-rows top-h 3))))
       (etaf-view
        (column :width 'stretch :item-gap '(lh 0)
                (expr (etaf-devtools--tree-pane-view
                       session pal layout top-h cols))
                (expr (etaf-devtools--styles-inspector-view
                       session pal bot-h))))))
    (_
     (if narrow-detail
         (etaf-view
          (column :width 'stretch
                  (row :width 'stretch :padding '((lh 0) (ch 1))
                       :background-color (plist-get pal :surface2)
                       (expr (etaf-devtools--action-btn
                              "← 返回树 ESC" pal
                              (lambda ()
                                (etaf-set-value
                                 (etaf-devtools-session-narrow-detail-ref
                                  session)
                                 nil))
                              "返回节点树")))
                  (expr (etaf-devtools--styles-inspector-view
                         session pal (- body-rows 3)))))
       (etaf-devtools--tree-pane-view
        session pal layout (- body-rows 2) cols)))))

(defun etaf-devtools--workspace-body
    (session tab layout pal body-rows cols narrow-detail)
  "Render main workspace content area for active TAB and responsive LAYOUT."
  (pcase tab
    ('tree
     (etaf-devtools--tree-tab-body
      session pal layout body-rows cols narrow-detail))
    ('styles
     (etaf-devtools--styles-inspector-view session pal (- body-rows 2)))
    ('state
     (if (eq layout 'wide)
         (let ((tree-cols (max 36 (/ (* cols 44) 100))))
           (etaf-view
            (flex :flex-direction 'row :width 'stretch :column-gap '(ch 0)
                  (box :flex-basis '(ch 0) :flex-grow 44
                       :border-right-width '(px 1) :border-right-style 'solid
                       :border-right-color (plist-get pal :line)
                       (expr (etaf-devtools--tree-pane-view
                              session pal layout (- body-rows 2) tree-cols)))
                  (box :flex-basis '(ch 0) :flex-grow 56
                       (expr (etaf-devtools--state-pane-view
                              session pal (- body-rows 2)))))))
       (etaf-devtools--state-pane-view session pal (- body-rows 2))))
    ('perf
     (etaf-devtools--perf-pane-view session pal (- body-rows 2) cols))
    ('keys
     (etaf-devtools--keys-pane-view session pal (- body-rows 2)))
    ('runtime
     (etaf-devtools--runtime-pane-view session pal (- body-rows 2)))
    (_
     (etaf-devtools--tree-pane-view session pal layout (- body-rows 2) cols))))

(defun etaf-devtools--handle-dismiss (session layout narrow-detail)
  "Handle ESC / dismiss action in `etaf-devtools-root'."
  (cond
   ((etaf-value (etaf-devtools-session-edit-binding-ref session))
    (etaf-devtools--session-cancel-edit-binding session))
   ((not (string-empty-p
          (etaf-value (etaf-devtools-session-search-ref session))))
    (etaf-set-value (etaf-devtools-session-search-ref session) ""))
   ((and (eq layout 'narrow) narrow-detail)
    (etaf-set-value (etaf-devtools-session-narrow-detail-ref session) nil))
   (t nil)))

(etaf-define-component etaf-devtools-root (&key session on-unmount)
  :bindings ((theme-tokens (etaf-computed
                            (lambda ()
                              (ignore
                               (etaf-value etaf-devtools--theme-generation))
                              (etaf-devtools--theme-tokens)))))
  :setup (progn
           (etaf-theme-provide theme-tokens)
           (setf (etaf-devtools-session-host-buffer session) (current-buffer))
           (when (functionp on-unmount)
             (etaf-on-unmounted on-unmount))
           nil)
  :view
  (expr
   (let* ((_gen (etaf-value etaf-devtools--theme-generation))
          (pal (etaf-devtools--palette))
          (vp (etaf-viewport))
          (vp-px (or (car vp) 640))
          (vp-rows (max 14 (or (cdr vp) 28)))
          (metrics (etaf-display-metrics))
          (ch-px (max 6 (or (plist-get metrics :char-width) 8)))
          (cols (/ vp-px ch-px))
          (layout (cond ((>= cols 106) 'wide)
                        ((>= cols 64) 'medium)
                        (t 'narrow)))
          (tab (etaf-value (etaf-devtools-session-tab-ref session)))
          (narrow-detail
           (etaf-value (etaf-devtools-session-narrow-detail-ref session)))
          (status (etaf-value (etaf-devtools-session-status-msg-ref session)))
          (body-rows (max 8 (- vp-rows (if (string-empty-p status) 4 5))))
          (target (etaf-value (etaf-devtools-session-target-ref session)))
          (host (etaf-value (etaf-devtools-session-host-snap-ref session)))
          (comp (etaf-value (etaf-devtools-session-comp-snap-ref session))))
     (etaf-view
      (column :background-color (plist-get pal :bg)
              :color (plist-get pal :ink)
              :width 'stretch
              :help '("1-6 切换面板 · i 元素拾取 · h 重绘闪框 · r 深度录制 · d 切换停靠/浮窗"
                      "j/k 上下选节点 · m 切换组件/完整树 · g 跳转源码 · v 定位高亮 · p 钉住目标")
              :on-dismiss (lambda ()
                            (etaf-devtools--handle-dismiss
                             session layout narrow-detail))
              :keys (etaf-devtools--root-keys
                     session layout tab narrow-detail target host comp)
              (expr (etaf-devtools--header-view session pal layout))
              (expr (etaf-devtools--tabs-view session pal layout))
              (expr (etaf-devtools--workspace-body
                     session tab layout pal body-rows cols narrow-detail))
              (expr
               (when (and status (not (string-empty-p status)))
                 (etaf-view
                  (row :width 'stretch
                       :padding '((lh 0) (ch 1))
                       :background-color (plist-get pal :surface)
                       :border-top-width '(px 1) :border-top-style 'solid
                       :border-top-color (plist-get pal :line-soft)
                       (text :color (plist-get pal :muted)
                             (expr (etaf-devtools--truncate
                                    status (max 24 (- cols 4))))))))))))))

(defun etaf-devtools--root-view (session &optional on-unmount)
  "Construct root ETAF View for SESSION with optional ON-UNMOUNT callback."
  (etaf-view (etaf-devtools-root :session session :on-unmount on-unmount)))

(provide 'etaf-devtools-view)
;;; etaf-devtools-view.el ends here
