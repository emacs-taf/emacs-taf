;;; etaf-devtools-view-panels.el --- Styles, State and Perf inspector panels -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Renders Panels 2-4 of `etaf-devtools':
;;   - Panel 2: Pure-text 4-layer Box Model & ECSS Cascade Provenance
;;   - Panel 3: State & Reactivity with live in-place `etaf-ref' editing
;;   - Panel 4: Perf & Flush Timeline with Braille trend sparkline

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

(defun etaf-devtools--safe-scroll-host (rt ref)
  "Scroll live host REF into view in mounted RT without swallowing unknown errors."
  (when (and rt (etaf-runtime-mounted-p rt)
             ref (etaf-host-ref-live-p rt ref))
    (condition-case nil
        (etaf-scroll-into-view rt ref)
      (etaf-event-error nil))))

(defun etaf-devtools--safe-focus-host (rt ref)
  "Focus live host REF in mounted RT without swallowing unknown errors."
  (when (and rt (etaf-runtime-mounted-p rt)
             ref (etaf-host-ref-live-p rt ref))
    (condition-case nil
        (etaf-focus rt ref)
      (etaf-event-error nil))))

;;;; Panel 2: Pure-text 4-layer Box Model & ECSS Cascade Provenance

(defun etaf-devtools--box-content-cell (cw ch pal)
  "Render innermost content-box cell (`CW x CH') of the 4-layer Box Model."
  (let ((acc (plist-get pal :accent)))
    (etaf-view
     (box :flex-basis '(ch 0) :flex-grow 1
          :background-color (plist-get pal :box-content)
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color acc
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color acc
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color acc
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color acc
          :text-align 'center
          (text :color (plist-get pal :ink) :font-weight 'bold
                (expr (format "%dpx × %dL" cw ch)))))))

(defun etaf-devtools--box-padding-layer (pt pb pl pr cw ch pal)
  "Render padding layer wrapping content cell in the 4-layer Box Model."
  (let ((ok (plist-get pal :ok)))
    (etaf-view
     (box :width 'stretch
          :background-color (plist-get pal :box-padding)
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color ok
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color ok
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color ok
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color ok
          :padding '((lh 0) (ch 1))
          (flex :flex-direction 'row :width 'stretch
                (text :color ok "padding")
                (box :flex-basis '(ch 0) :flex-grow 1 :text-align 'center
                     (text :color ok (expr (format "%dL" pt))))
                (text :color (plist-get pal :dim) "       "))
          (flex :flex-direction 'row :width 'stretch
                :column-gap '(ch 1) :align-items 'center
                (text :color ok (expr (format "%2d" pl)))
                (expr (etaf-devtools--box-content-cell cw ch pal))
                (text :color ok (expr (format "%2d" pr))))
          (box :width 'stretch :text-align 'center
               (text :color ok (expr (format "%dL" pb))))))))

(defun etaf-devtools--box-border-layer (bl bt padding-node pal)
  "Render border layer wrapping PADDING-NODE in the 4-layer Box Model."
  (let ((acc (plist-get pal :accent)))
    (etaf-view
     (box :flex-basis '(ch 0) :flex-grow 1
          :background-color (plist-get pal :box-border)
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color acc
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color acc
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color acc
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color acc
          :padding '((lh 0) (ch 1))
          (row :width 'stretch
               (text :color acc (expr (format "border %dpx/%dL" bl bt))))
          (expr padding-node)))))

(defun etaf-devtools--box-margin-layer (mt mb ml mr border-node pal)
  "Render outer margin layer wrapping BORDER-NODE in the 4-layer Box Model."
  (let ((ln (plist-get pal :line))
        (warn (plist-get pal :warn))
        (muted (plist-get pal :muted)))
    (etaf-view
     (box :width 'stretch
          :background-color (plist-get pal :box-margin)
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color ln
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color ln
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color ln
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color ln
          :padding '((lh 0) (ch 1))
          (flex :flex-direction 'row :width 'stretch
                (text :color warn :font-weight 'bold "margin")
                (box :flex-basis '(ch 0) :flex-grow 1 :text-align 'center
                     (text :color (if (> mt 0) warn muted)
                           (expr (format "%dL" mt))))
                (text :color (plist-get pal :dim) "      "))
          (flex :flex-direction 'row :width 'stretch
                :column-gap '(ch 1) :align-items 'center
                (text :color muted (expr (format "%3d" ml)))
                (expr border-node)
                (text :color muted (expr (format "%3d" mr))))
          (box :width 'stretch :text-align 'center
               (text :color (if (> mb 0) warn muted)
                     :font-weight (if (> mb 0) 'bold 'normal)
                     (expr (format "%dL" mb))))))))

(defun etaf-devtools--box-model-view (metrics geo visible-p pal)
  "Render pure-text 4-layer Box Model diagram faithful to approved SVG."
  (let* ((m (plist-get metrics :margin))
         (b (plist-get metrics :border))
         (pad (plist-get metrics :padding))
         (bb (plist-get metrics :border-box))
         (cb (plist-get metrics :content-box))
         (bw (or (plist-get bb :width) (plist-get geo :width) 0))
         (bh (or (plist-get bb :height) (plist-get geo :height) 0))
         (cw (or (plist-get cb :width) bw))
         (ch (or (plist-get cb :height) bh))
         (lkind (or (plist-get metrics :layout-kind) 'flow))
         (gap (or (plist-get metrics :gap) 0))
         (scroll (or (plist-get metrics :scroll) 0))
         (vh (or (plist-get metrics :viewport-height) ch))
         (pad-node (etaf-devtools--box-padding-layer
                    (or (plist-get pad :top) 0)
                    (or (plist-get pad :bottom) 0)
                    (or (plist-get pad :left) 0)
                    (or (plist-get pad :right) 0)
                    cw ch pal))
         (bdr-node (etaf-devtools--box-border-layer
                    (or (plist-get b :left) 0)
                    (or (plist-get b :top) 0)
                    pad-node pal))
         (mrg-node (etaf-devtools--box-margin-layer
                    (or (plist-get m :top) 0)
                    (or (plist-get m :bottom) 0)
                    (or (plist-get m :left) 0)
                    (or (plist-get m :right) 0)
                    bdr-node pal)))
    (etaf-view
     (column :width 'stretch :padding '((lh 0) (ch 1)) :item-gap '(lh 0)
             (expr mrg-node)
             (row :width 'stretch :padding '((lh 0) (ch 0)) :item-gap '(ch 1)
                  (text :color (plist-get pal :muted) "边框盒")
                  (text :color (plist-get pal :ink) :font-weight 'bold
                        (expr (format "%dpx × %dL" bw bh)))
                  (text :color (plist-get pal :muted)
                        (expr (format "· %s · gap %s · scroll %d/%d ·"
                                      lkind gap scroll vh)))
                  (text :color (if visible-p
                                   (plist-get pal :ok)
                                 (plist-get pal :warn))
                        :font-weight 'bold
                        (expr (if visible-p "visible" "clipped"))))))))

(defun etaf-devtools--decl-row-view (decl pal bg-ref)
  "Render one ECSS declaration row with swatch, strikethrough and WCAG check."
  (let* ((prop (plist-get decl :property))
         (val (plist-get decl :value))
         (preview (or (plist-get decl :value-preview)
                      (etaf-devtools--safe-print val 44)))
         (winner (plist-get decl :winner))
         (is-hex (etaf-devtools--hex-color-p val))
         (contrast (when (and is-hex (eq prop :color)
                              (etaf-devtools--hex-color-p bg-ref))
                     (etaf-color-contrast val bg-ref))))
    (etaf-view
     (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
          (expr (when is-hex
                  (etaf-view (text :color val :background-color val "  "))))
          (text :color (if winner (plist-get pal :kw) (plist-get pal :dim))
                :text-decoration-line (unless winner 'line-through)
                (expr (symbol-name prop)))
          (text :color (if winner (plist-get pal :ink) (plist-get pal :dim))
                :text-decoration-line (unless winner 'line-through)
                (expr (etaf-devtools--truncate preview 36)))
          (expr (when (not winner)
                  (etaf-view (text :color (plist-get pal :dim) "[已覆盖]"))))
          (expr (when contrast
                  (let ((ok-c (>= contrast 4.5)))
                    (etaf-view
                     (text :color (if ok-c
                                      (plist-get pal :ok)
                                    (plist-get pal :warn))
                           :font-weight 'bold
                           (expr (format "WCAG %.1f %s"
                                         contrast (if ok-c "✓" "!"))))))))))))

(defun etaf-devtools--styles-header-bar
    (session rt host hid comp-name comp-file pal)
  "Render breadcrumb and action buttons at top of Styles inspector."
  (etaf-view
   (flex :flex-direction 'row
         :width 'stretch
         :padding '((lh 0) (ch 1))
         :background-color (plist-get pal :surface)
         :border-top-width '(px 1) :border-top-style 'solid
         :border-top-color (plist-get pal :line)
         :border-bottom-width '(px 1) :border-bottom-style 'solid
         :border-bottom-color (plist-get pal :line-soft)
         :column-gap '(ch 1)
         :align-items 'center
         (box :flex-basis '(ch 0) :flex-grow 1 :overflow 'hidden
              (text :color (plist-get pal :accent) :font-weight 'bold
                    (expr (etaf-devtools--truncate
                           (etaf-devtools--host-label host) 38))))
         (expr (when comp-name
                 (etaf-devtools--action-btn
                  "源码 g" pal
                  (lambda ()
                    (etaf-devtools--jump-to-component comp-name comp-file))
                  "跳转到 Component 定义源码")))
         (expr (etaf-devtools--action-btn
                "定位 v" pal
                (lambda ()
                  (when (and rt (etaf-runtime-mounted-p rt))
                    (etaf-devtools--safe-scroll-host rt (plist-get host :ref))
                    (etaf-devtools--overlay-highlight-host rt hid t session)))
                "滚动并高亮目标 Host"))
         (expr (when (plist-get host :has-press-p)
                 (etaf-devtools--action-btn
                  "点击 a" pal
                  (lambda ()
                    (when (and rt (etaf-runtime-mounted-p rt))
                      (etaf-runtime-trigger-host-press rt hid)))
                  "派发此 Host 的 :on-press 回调"))))))

(defun etaf-devtools--matched-rule-view (rule bg-eff pal)
  "Render one matched ECSS rule block with its declarations."
  (let* ((inline-p (plist-get rule :inline))
         (sel (plist-get rule :selector))
         (spec (plist-get rule :specificity))
         (owner (plist-get rule :owner-component-name))
         (decls (plist-get rule :declarations))
         (spec-txt (if inline-p
                       "(行内优先)"
                     (format "spec %S%s"
                             spec
                             (if owner (format " · scope %s" owner) "")))))
    (etaf-view
     (column :padding '((lh 0) (ch 1))
             (row :item-gap '(ch 1)
                  (text :color (plist-get pal :accent) :font-weight 'bold
                        (expr (if inline-p "Inline 声明" (or sel "rule"))))
                  (text :color (plist-get pal :dim) (expr spec-txt)))
             (expr (mapcar (lambda (d)
                             (etaf-devtools--decl-row-view d pal bg-eff))
                           decls))))))

(defun etaf-devtools--computed-styles-section (vals pal)
  "Render non-nil computed ECSS properties from VALS plist."
  (let ((entries nil))
    (cl-loop for (k v) on vals by #'cddr do
             (when v (push (cons k v) entries)))
    (etaf-view
     (column :padding '((lh 0) (ch 1))
             :border-top-width '(px 1) :border-top-style 'solid
             :border-top-color (plist-get pal :line-soft)
             (text :color (plist-get pal :muted) :font-weight 'bold
                   (expr (format "计算样式 (%d 项非空)" (length entries))))
             (expr
              (mapcar
               (lambda (kv)
                 (etaf-view
                  (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
                       (text :color (plist-get pal :kw)
                             (expr (symbol-name (car kv))))
                       (text :color (plist-get pal :ink)
                             (expr (etaf-devtools--safe-print (cdr kv) 48))))))
               (nreverse entries)))))))

(defun etaf-devtools--styles-inspector-view (session pal height-rows)
  "Render selected Host breadcrumb, Box Model, ECSS rules and computed styles."
  (let* ((rt (etaf-value (etaf-devtools-session-target-ref session)))
         (host (etaf-value (etaf-devtools-session-host-snap-ref session)))
         (comp (etaf-value (etaf-devtools-session-comp-snap-ref session)))
         (only-spec (etaf-value
                     (etaf-devtools-session-style-only-specified-ref session))))
    (if (not host)
        (etaf-view
         (box :padding '((lh 1) (ch 2))
              (text :color (plist-get pal :muted)
                    "选中一个 Host 或 Component 查看盒模型与样式层叠")))
      (let* ((hid (plist-get host :id))
             (style (plist-get host :style))
             (vals (plist-get style :values))
             (bg-eff (or (plist-get host :effective-bg)
                         (plist-get vals :background-color)
                         (plist-get pal :bg)))
             (rules (plist-get style :matched-rules))
             (metrics (plist-get host :box-metrics))
             (comp-name (or (plist-get host :owner-component-name)
                            (and comp (plist-get comp :name))))
             (comp-file (and comp (plist-get comp :source-file))))
        (etaf-view
         (column :width 'stretch :item-gap '(lh 0)
                 (expr (etaf-devtools--styles-header-bar
                        session rt host hid comp-name comp-file pal))
                 (box :width 'stretch
                      :height (list 'lh (max 5 height-rows))
                      :overflow 'scroll
                      (column :width 'stretch :item-gap '(lh 0)
                              (expr (when metrics
                                      (etaf-devtools--box-model-view
                                       metrics (plist-get host :geometry)
                                       (plist-get host :visible-p) pal)))
                              (flex :flex-direction 'row :width 'stretch
                                    :padding '((lh 0) (ch 1))
                                    :border-top-width '(px 1)
                                    :border-top-style 'solid
                                    :border-top-color (plist-get pal :line-soft)
                                    :column-gap '(ch 1) :align-items 'center
                                    (text :color (plist-get pal :ink)
                                          :font-weight 'bold "ECSS 层叠溯源")
                                    (box :flex-basis '(ch 0) :flex-grow 1)
                                    (expr (etaf-devtools--chip
                                           (if only-spec "仅显式" "全部计算")
                                           nil pal
                                           (lambda ()
                                             (etaf-update-value
                                              (etaf-devtools-session-style-only-specified-ref
                                               session)
                                              #'not))
                                           nil "切换显示仅显式声明或全部计算属性")))
                              (expr
                               (if rules
                                   (mapcar (lambda (r)
                                             (etaf-devtools--matched-rule-view
                                              r bg-eff pal))
                                           rules)
                                 (list
                                  (etaf-view
                                   (box :padding '((lh 0) (ch 2))
                                        (text :color (plist-get pal :dim)
                                              "无显式规则命中（全部继承或取默认值）"))))))
                              (expr
                               (when (not only-spec)
                                 (etaf-devtools--computed-styles-section
                                  vals pal)))))))))))

;;;; Panel 3: State & Reactivity (with Live In-Place Ref Edit)

(defun etaf-devtools--binding-editor-bar (session pal)
  "Render active inline `etaf-text-input' editor for a writable ref binding."
  (let ((acc (plist-get pal :accent)))
    (etaf-view
     (flex :flex-direction 'row :flex-basis '(ch 0) :flex-grow 1
           :column-gap '(ch 1) :align-items 'center
           (box :flex-basis '(ch 0) :flex-grow 1
                :padding '((lh 0) (ch 1))
                :background-color (plist-get pal :surface)
                :border-top-width '(px 1) :border-top-style 'solid :border-top-color acc
                :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color acc
                :border-left-width '(px 1) :border-left-style 'solid :border-left-color acc
                :border-right-width '(px 1) :border-right-style 'solid :border-right-color acc
                (etaf-text-input
                 :ref 'dt-ref-editor
                 :variant 'plain
                 :hide-label t
                 :rows 1
                 :bind (etaf-devtools-session-edit-draft-ref session)
                 :submit-on-return t
                 :on-submit (lambda (_v)
                              (etaf-devtools--session-commit-edit-binding session))
                 :on-cancel (lambda ()
                              (etaf-devtools--session-cancel-edit-binding session))))
           (expr (etaf-devtools--action-btn
                  "应用" pal
                  (lambda () (etaf-devtools--session-commit-edit-binding session))
                  "写入新值到 etaf-ref" t))
           (expr (etaf-devtools--action-btn
                  "取消" pal
                  (lambda () (etaf-devtools--session-cancel-edit-binding session))
                  "取消编辑"))))))

(defun etaf-devtools--binding-value-bar (session name val preview editable pal)
  "Render read-only value preview plus Toggle/Edit buttons for binding NAME."
  (etaf-view
   (flex :flex-direction 'row :flex-basis '(ch 0) :flex-grow 1
         :column-gap '(ch 1) :align-items 'center
         (text :color (plist-get pal :muted) "=")
         (box :flex-basis '(ch 0) :flex-grow 1 :overflow 'hidden
              (text :color (plist-get pal :ink)
                    (expr (etaf-devtools--truncate preview 36))))
         (expr (when (and editable (memq val '(nil t)))
                 (etaf-devtools--action-btn
                  "切换" pal
                  (lambda ()
                    (etaf-devtools--session-toggle-bool-binding session name val))
                  "快速翻转布尔值")))
         (expr (when editable
                 (etaf-devtools--action-btn
                  "编辑" pal
                  (lambda ()
                    (etaf-devtools--session-begin-edit-binding
                     session name (etaf-devtools--format-edit-value val)))
                  "原地修改该 etaf-ref 的值"))))))

(defun etaf-devtools--binding-row-view (session b pal editing-name edit-err)
  "Render one Component binding row with in-place ref editing."
  (let* ((name (plist-get b :name))
         (kind (plist-get b :kind))
         (val (plist-get b :value))
         (preview (or (plist-get b :value-preview) "nil"))
         (editable (plist-get b :editable-p))
         (is-editing (eq name editing-name))
         (ver (or (plist-get b :version) 0))
         (deps (plist-get b :deps))
         (subs-list (plist-get b :subs))
         (badge (pcase kind
                  ('ref (format "[ref v%d · %d subs]"
                                ver (or (plist-get b :sub-count) 0)))
                  ('computed (format "[computed v%d · %d deps]"
                                     ver (or (plist-get b :dep-count) 0)))
                  ('resource (format "[resource: %s]" (plist-get b :status)))
                  ('data-controller (format "[data: %s · %s]"
                                            (plist-get b :status)
                                            (plist-get b :total)))
                  (_ "[value]")))
         (badge-col (pcase kind
                      ('ref (plist-get pal :accent))
                      ('computed (plist-get pal :kw))
                      ('resource (if (eq (plist-get b :status) 'error)
                                     (plist-get pal :danger)
                                   (plist-get pal :ok)))
                      ('data-controller (plist-get pal :ok))
                      (_ (plist-get pal :dim)))))
    (etaf-view
     (column :key name
             :width 'stretch
             :padding '((lh 0) (ch 1))
             :background-color (if is-editing
                                   (plist-get pal :select)
                                 (plist-get pal :bg))
             :border-top-width '(px 1)
             :border-top-style 'solid
             :border-top-color (if is-editing
                                   (plist-get pal :accent)
                                 (plist-get pal :bg))
             :border-bottom-width '(px 1)
             :border-bottom-style 'solid
             :border-bottom-color (if is-editing
                                      (plist-get pal :accent)
                                    (plist-get pal :bg))
             (flex :flex-direction 'row :width 'stretch
                   :column-gap '(ch 1) :align-items 'center
                   (text :color (plist-get pal :ink) :font-weight 'bold
                         (expr (symbol-name name)))
                   (text :color badge-col (expr badge))
                   (expr (if is-editing
                             (etaf-devtools--binding-editor-bar session pal)
                           (etaf-devtools--binding-value-bar
                            session name val preview editable pal))))
             (expr (when (and is-editing edit-err)
                     (etaf-view
                      (text :color (plist-get pal :danger)
                            (expr (format "错误: %s" edit-err))))))
             (expr (when (or deps subs-list)
                     (let ((d-str (if deps
                                      (format "依赖: %s  "
                                              (mapconcat #'identity deps ", "))
                                    ""))
                           (s-str (if subs-list
                                      (format "下游: %s"
                                              (mapconcat #'identity subs-list ", "))
                                    "")))
                       (etaf-view
                        (text :color (plist-get pal :dim)
                              (expr (format "  ↳ %s%s" d-str s-str)))))))))))

(defun etaf-devtools--state-header-bar (cname cid cfile rc pal)
  "Render selected Component summary strip at top of State panel."
  (etaf-view
   (flex :flex-direction 'row :width 'stretch
         :padding '((lh 0) (ch 1))
         :background-color (plist-get pal :surface)
         :border-bottom-width '(px 1) :border-bottom-style 'solid
         :border-bottom-color (plist-get pal :line-soft)
         :column-gap '(ch 1) :align-items 'center
         (text :color (plist-get pal :accent) :font-weight 'bold
               (expr (format "<%s>" cname)))
         (text :color (plist-get pal :muted)
               (expr (format "#%d · 渲染 %d 次" cid rc)))
         (box :flex-basis '(ch 0) :flex-grow 1 :overflow 'hidden
              (text :color (plist-get pal :dim)
                    (expr (if cfile (file-name-nondirectory cfile) ""))))
         (expr (etaf-devtools--action-btn
                "源码 g" pal
                (lambda () (etaf-devtools--jump-to-component cname cfile))
                "跳转到 Component 定义")))))

(defun etaf-devtools--state-props-section (props pal)
  "Render Component props list in State panel."
  (if (not props)
      (list (etaf-view (text :color (plist-get pal :dim) "  (无声明 props)")))
    (mapcar
     (lambda (pr)
       (etaf-view
        (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
             (text :color (plist-get pal :kw)
                   (expr (format ":%s" (plist-get pr :name))))
             (text :color (plist-get pal :ink)
                   (expr (etaf-devtools--truncate
                          (plist-get pr :value-preview) 48))))))
     props)))

(defun etaf-devtools--state-context-section (ctx pal)
  "Render inherited Context entries section in State panel."
  (etaf-view
   (column :padding '((lh 1) (ch 0) (lh 0) (ch 0))
           (text :color (plist-get pal :muted) :font-weight 'bold
                 (expr (format "Context (%d)" (length ctx))))
           (expr
            (mapcar
             (lambda (c)
               (etaf-view
                (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
                     (text :color (plist-get pal :kw)
                           (expr (format "%S" (plist-get c :key))))
                     (text :color (plist-get pal :dim)
                           (expr (etaf-devtools--truncate
                                  (plist-get c :value-preview) 44))))))
             ctx)))))

(defun etaf-devtools--state-local-refs-section (lrefs pal)
  "Render local Host ref bindings section in State panel."
  (etaf-view
   (column :padding '((lh 1) (ch 0) (lh 0) (ch 0))
           (text :color (plist-get pal :muted) :font-weight 'bold
                 (expr (format "Local Refs (%d)" (length lrefs))))
           (expr
            (mapcar
             (lambda (lr)
               (let ((hid (plist-get lr :host-id)))
                 (etaf-view
                  (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
                       (text :color (plist-get pal :kw)
                             (expr (format "%S" (plist-get lr :name))))
                       (text :color (if hid
                                        (plist-get pal :ok)
                                      (plist-get pal :dim))
                             (expr (if hid
                                       (format "→ Host #%d" hid)
                                     "(未挂载)")))))))
             lrefs)))))

(defun etaf-devtools--state-pane-view (session pal height-rows)
  "Render State & Reactivity panel for the selected Component instance."
  (let* ((comp (etaf-value (etaf-devtools-session-comp-snap-ref session)))
         (edit-name (etaf-value (etaf-devtools-session-edit-binding-ref session)))
         (edit-err (etaf-value (etaf-devtools-session-edit-error-ref session))))
    (if (not comp)
        (etaf-view
         (box :padding '((lh 1) (ch 2))
              (text :color (plist-get pal :muted)
                    "当前未选中 Component 实例（在 Tree 中选中任意组件或其子 Host 即可查看状态）")))
      (let ((props (plist-get comp :props))
            (bindings (plist-get comp :bindings))
            (ctx (plist-get comp :context))
            (lrefs (plist-get comp :local-refs)))
        (etaf-view
         (column :width 'stretch :item-gap '(lh 0)
                 (expr (etaf-devtools--state-header-bar
                        (plist-get comp :name)
                        (plist-get comp :id)
                        (plist-get comp :source-file)
                        (or (plist-get comp :render-count) 1)
                        pal))
                 (box :width 'stretch :height (list 'lh (max 6 height-rows))
                      :overflow 'scroll
                      (column :width 'stretch :padding '((lh 0) (ch 1))
                              :item-gap '(lh 0)
                              (text :color (plist-get pal :muted) :font-weight 'bold
                                    (expr (format "Props (%d)" (length props))))
                              (expr (etaf-devtools--state-props-section props pal))
                              (box :padding '((lh 1) (ch 0) (lh 0) (ch 0))
                                   (text :color (plist-get pal :muted) :font-weight 'bold
                                         (expr (format "Bindings 响应式状态 (%d · 支持原地修改 ref)"
                                                       (length bindings)))))
                              (expr
                               (if bindings
                                   (mapcar
                                    (lambda (b)
                                      (etaf-devtools--binding-row-view
                                       session b pal edit-name edit-err))
                                    bindings)
                                 (list (etaf-view
                                        (text :color (plist-get pal :dim)
                                              "  (无 :bindings 或 :setup 状态)")))))
                              (expr (when ctx
                                      (etaf-devtools--state-context-section ctx pal)))
                              (expr (when lrefs
                                      (etaf-devtools--state-local-refs-section
                                       lrefs pal)))))))))))

;;;; Panel 4: Perf & Flush Timeline

(defun etaf-devtools--perf-toolbar (session recording total inc-pct pal)
  "Render top recording/clear/copy controls for Perf panel."
  (etaf-view
   (flex :flex-direction 'row :width 'stretch
         :padding '((lh 0) (ch 1))
         :background-color (plist-get pal :surface)
         :border-bottom-width '(px 1) :border-bottom-style 'solid
         :border-bottom-color (plist-get pal :line-soft)
         :column-gap '(ch 1) :align-items 'center
         (expr (etaf-devtools--chip
                (if recording "● 停止录制 r" "○ 深度录制 r") recording pal
                (lambda () (etaf-devtools--session-toggle-recording session))
                (plist-get pal :danger)
                "开启/停止 etaf-performance 阶段耗时录制 (r)"))
         (expr (etaf-devtools--action-btn
                "清空" pal
                (lambda ()
                  (etaf-devtools--session-clear-perf session))
                "清空当前会话的 Flush 与性能记录"))
         (expr (etaf-devtools--action-btn
                "复制报告" pal
                (lambda ()
                  (etaf-performance-copy-report)
                  (etaf-set-value
                   (etaf-devtools-session-status-msg-ref session)
                   "已复制性能报告到剪贴板"))
                "复制 etaf-performance 报告"))
         (box :flex-basis '(ch 0) :flex-grow 1)
         (text :color (plist-get pal :muted)
               (expr (format "Flush %d · 增量 %d%%" total inc-pct))))))

(defun etaf-devtools--perf-op-row (op pal)
  "Render one recorded `etaf-performance' operation row."
  (let* ((ms (or (etaf-performance-operation-elapsed op) 0.0))
         (gc (or (etaf-performance-operation-gc-count op) 0))
         (over (> ms 50.0))
         (stages (etaf-performance-operation-stage-summary op))
         (stage-txt
          (when stages
            (format "  ↳ %s"
                    (mapconcat
                     (lambda (s)
                       (format "%s %.2fms"
                               (plist-get s :category)
                               (or (plist-get s :duration-ms) 0.0)))
                     stages " · ")))))
    (etaf-view
     (column :padding '((lh 0) (ch 1))
             (row :item-gap '(ch 1)
                  (text :color (if over
                                   (plist-get pal :danger)
                                 (plist-get pal :ok))
                        :font-weight 'bold
                        (expr (format "%6.2fms" ms)))
                  (text :color (plist-get pal :ink)
                        (expr (format "%s %s"
                                      (etaf-performance-operation-kind op)
                                      (or (etaf-performance-operation-label op)
                                          ""))))
                  (text :color (if (> gc 0)
                                   (plist-get pal :warn)
                                 (plist-get pal :dim))
                        (expr (format "GC:%d" gc))))
             (expr (when stage-txt
                     (etaf-view
                      (text :color (plist-get pal :dim) (expr stage-txt)))))))))

(defun etaf-devtools--perf-flush-row (f pal)
  "Render one Flush/Commit history row."
  (let* ((strat (plist-get f :strategy))
         (full-p (eq strat 'full)))
    (etaf-view
     (row :padding '((lh 0) (ch 1)) :item-gap '(ch 1)
          (text :color (plist-get pal :dim) (expr (plist-get f :time)))
          (text :color (plist-get pal :accent)
                (expr (format "#%d" (plist-get f :rev))))
          (text :color (if full-p (plist-get pal :warn) (plist-get pal :ok))
                :font-weight (if full-p 'bold 'normal)
                (expr (format "%-5s" strat)))
          (text :color (plist-get pal :ink)
                (expr (format "%d 行 (%d 段)"
                              (plist-get f :lines) (plist-get f :edits))))
          (text :color (plist-get pal :dim)
                (expr (format "+%d ~%d -%d"
                              (plist-get f :new)
                              (plist-get f :updated)
                              (plist-get f :retired))))))))

(defun etaf-devtools--perf-ops-section (ops pal)
  "Render recorded deep `etaf-performance' operations block."
  (etaf-view
   (column :padding '((lh 0) (ch 0) (lh 1) (ch 0))
           (text :color (plist-get pal :ink) :font-weight 'bold
                 (expr (format "深度性能记录 (%d 条 · 50ms 交互门槛)"
                               (length ops))))
           (expr
            (mapcar (lambda (op) (etaf-devtools--perf-op-row op pal))
                    (cl-subseq ops 0 (min 15 (length ops))))))))

(defun etaf-devtools--perf-pane-view (session pal height-rows &optional pane-cols)
  "Render Flush history, Braille trend chart and `etaf-performance' stages."
  (let* ((flushes (etaf-value (etaf-devtools-session-flush-history-ref session)))
         (recording (etaf-value (etaf-devtools-session-recording-ref session)))
         (ops (etaf-value (etaf-devtools-session-perf-ops-ref session)))
         (total (length flushes))
         (inc-count (cl-count-if
                     (lambda (f) (not (eq (plist-get f :strategy) 'full)))
                     flushes))
         (inc-pct (if (> total 0)
                      (round (* 100.0 (/ (float inc-count) total)))
                    100))
         (series (reverse (mapcar (lambda (f) (or (plist-get f :lines) 0))
                                  (cl-subseq flushes 0 (min 40 total)))))
         (chart-w (max 16 (min 72 (- (or pane-cols 50) 6)))))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
             (expr (etaf-devtools--perf-toolbar
                    session recording total inc-pct pal))
             (box :width 'stretch :height (list 'lh (max 6 height-rows))
                  :overflow 'scroll
                  (column :width 'stretch :padding '((lh 0) (ch 1))
                          :item-gap '(lh 0)
                          (expr
                           (when (>= (length series) 2)
                             (etaf-view
                              (box :padding '((lh 0) (ch 0) (lh 1) (ch 0))
                                   (etaf-ui-braille-chart
                                    :label (format "Flush 改写行数 (峰 %d · 现 %d 行)"
                                                   (apply #'max series)
                                                   (car (last series)))
                                    :values series
                                    :width chart-w
                                    :height 4)))))
                          (expr (when ops
                                  (etaf-devtools--perf-ops-section ops pal)))
                          (text :color (plist-get pal :muted) :font-weight 'bold
                                "实时 Flush / Commit 流")
                          (expr
                           (if flushes
                               (mapcar (lambda (f)
                                         (etaf-devtools--perf-flush-row f pal))
                                       (cl-subseq flushes 0 (min 40 total)))
                             (list
                              (etaf-view
                               (text :color (plist-get pal :dim)
                                     "  操作目标应用后将在此实时记录每次增量 Flush")))))))))))

(provide 'etaf-devtools-view-panels)
;;; etaf-devtools-view-panels.el ends here
