;;; etaf-web-live.el --- Tier 3 Live CDP view and session opener -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Top-level Tier 3 live page view layout (docked sidebar, drawer, escalation
;; banner, sync footer, modal dialog) and CDP tab opener for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-cdp)
(require 'etaf-web-views)
(require 'etaf-web-live-project)

;;; ---------------------------------------------------------------------------
;;; Top-level live view helpers
;;; ---------------------------------------------------------------------------

(defun etaf-web-live--escalation-banner (canvas-ratio challenge url
                                                      sidebar-bg muted-tok accent-tok
                                                      warn-fg border warn-bar
                                                      open-external on-reader)
  "Render escalation banner when CANVAS-RATIO >= 0.45 or CHALLENGE is present."
  (when (or (>= canvas-ratio 0.45) challenge)
    (etaf-node
     'column (list :width 'stretch :padding '((lh 1) (ch 2))
                   :background-color sidebar-bg
                   :border-top border :border-right border
                   :border-bottom border :border-left warn-bar
                   :item-gap '(lh 0))
     (list
      (etaf-node 'text (list :font-weight 'bold :color warn-fg)
                 (list (if challenge
                           "该页包含人机验证或访问检查"
                         "该页以画布或富媒体为主")))
      (etaf-node 'text (list :color muted-tok)
                 (list (if challenge
                           "请移交真实像素浏览器完成验证，不要在脚本中绕过。"
                         (format "Canvas/媒体占比约 %d%%，文本投影体验有限，建议移交像素浏览器。"
                                 (round (* 100 canvas-ratio))))))
      (etaf-node
       'flex (list :column-gap '(ch 2) :flex-wrap 'wrap)
       (list
        (etaf-view
         (etaf-ui-button :label "外部/像素浏览器打开 (o)" :variant 'secondary
                      :color accent-tok :padding '((lh 0) (ch 1))
                      :on-press (lambda () (funcall open-external url))))
        (etaf-view
         (etaf-ui-button :label "切回阅读模式 (m)" :variant 'ghost
                      :color muted-tok :padding '((lh 0) (ch 0))
                      :on-press on-reader))))))))

(defun etaf-web-live--sync-footer (rev controls busy scroll-h vp-h url
                                       dim-tok muted-tok accent-tok border
                                       on-act on-reader open-external)
  "Render subtle live CDP sync status and action footer."
  (etaf-node
   'flex (list :width 'stretch :align-items 'center
               :justify-content 'space-between
               :column-gap '(ch 2) :row-gap '(lh 0) :flex-wrap 'wrap
               :padding-top '(lh 1) :border-top border)
   (list
    (etaf-node 'text (list :color dim-tok)
               (list (format "CDP 实时同步 · rev %d · %d 控件%s"
                             rev controls (if busy " · 同步中…" ""))))
    (etaf-node
     'flex (list :column-gap '(ch 2) :flex-wrap 'wrap)
     (delq
      nil
      (list
       (when (> scroll-h (+ vp-h 80))
         (etaf-view
          (etaf-ui-button :label "向下加载" :variant 'ghost
                       :color accent-tok :padding '((lh 0) (ch 0))
                       :on-press (lambda ()
                                   (funcall on-act "scroll" :delta-y 700)))))
       (etaf-view
        (etaf-ui-button :label "同步" :variant 'ghost
                     :color accent-tok :padding '((lh 0) (ch 0))
                     :on-press (lambda () (funcall on-act "snapshot"))))
       (etaf-view
        (etaf-ui-button :label "阅读模式" :variant 'ghost
                     :color muted-tok :padding '((lh 0) (ch 0))
                     :on-press on-reader))
       (etaf-view
        (etaf-ui-button :label "外部打开" :variant 'ghost
                     :color accent-tok :padding '((lh 0) (ch 0))
                     :on-press (lambda () (funcall open-external url))))))))))

(defun etaf-web-live--docked-body (sidebar-view main-pane clamped-px min-px max-px
                                                sidebar-width-ref fg-tok dim-tok
                                                on-toggle-sidebar)
  "Render docked resizable sidebar beside MAIN-PANE."
  (etaf-node
   'flex (list :flex-direction 'row :width 'stretch :height 'stretch
               :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0)
               :overflow 'hidden)
   (list
    (etaf-node
     'flex (list :flex-direction 'column :width (list 'px clamped-px)
                 :flex-shrink 0 :height 'stretch :min-height '(lh 0)
                 :overflow 'hidden)
     (list
      (etaf-node
       'flex (list :width 'stretch :flex-shrink 0
                   :align-items 'center :justify-content 'space-between
                   :padding '((lh 1) (ch 2)))
       (list
        (etaf-node 'text (list :font-weight 'bold :color fg-tok) (list "侧栏"))
        (etaf-node 'box (list :flex-shrink 0)
                   (list (etaf-ui-icon 'sidebar :set 'svg :min-width 2
                                       :color dim-tok
                                       :aria-label "折叠侧栏"
                                       :help-echo "折叠页面侧栏 (s)"
                                       :on-press on-toggle-sidebar)))))
      (etaf-node
       'box (list :ref 'live-sidebar-scroll :width 'stretch
                  :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0)
                  :overflow 'scroll)
       (list (etaf-node 'column (list :width 'stretch :height 'auto
                                      :padding '((lh 0) (ch 2)))
                        (list sidebar-view))))))
    (etaf-view
     (etaf-ui-pane-resizer
      :ref 'live-pane-resizer :size clamped-px :min min-px :max max-px
      :on-change (lambda (next-px) (etaf-set-value sidebar-width-ref next-px))))
    main-pane)))

(defun etaf-web-live--main-pane (st ir narrow dock-sidebar sidebar-view main-view
                                    sidebar-bg muted-tok dim-tok accent-tok
                                    warn-fg border warn-bar)
  "Build scrollable main content pane for live state ST and snapshot IR."
  (let* ((rev (or (etaf-value (plist-get st :rev)) 0))
         (busy (etaf-value (plist-get st :busy)))
         (canvas-ratio (or (and (listp ir) (plist-get ir :canvasRatio)) 0))
         (challenge (and (listp ir) (plist-get ir :challenge)))
         (controls (or (and (listp ir) (plist-get ir :controlCount)) 0))
         (scroll-h (or (and (listp ir) (plist-get ir :scrollHeight)) 0))
         (vp-h (or (and (listp ir) (plist-get ir :viewportHeight)) 800))
         (url (or (and (listp ir) (plist-get ir :url)) (plist-get st :url)))
         (on-act (plist-get st :on-act))
         (on-toggle-sidebar (plist-get st :on-toggle-sidebar))
         (open-external (plist-get st :open-external))
         (on-reader (plist-get st :on-reader)))
    (etaf-node
     'box (list :ref 'web-scroll :id "web-scroll"
                :width (if dock-sidebar '(ch 0) 'stretch)
                :flex-grow 1 :flex-basis (if dock-sidebar '(ch 0) '(lh 0))
                :min-width '(ch 0) :height 'stretch :min-height '(lh 0)
                :overflow 'scroll :role 'region :tab-index 0
                :aria-label "动态页面正文")
     (list
      (etaf-node
       'column (list :width 'stretch :height 'auto
                     :padding (if narrow '((lh 1) (ch 1)) '((lh 1) (ch 3)))
                     :item-gap '(lh 1))
       (delq
        nil
        (list
         (when (and sidebar-view (not dock-sidebar))
           (etaf-node
            'flex (list :width 'stretch :align-items 'center :column-gap '(ch 1))
            (list
             (etaf-view
              (etaf-ui-button :label "≡ 侧栏" :variant 'ghost
                           :color accent-tok :padding '((lh 0) (ch 1))
                           :help-echo "打开页面侧栏 (s)"
                           :on-press on-toggle-sidebar))
             (etaf-node 'text (list :color muted-tok) (list "动态模式")))))
         (etaf-web-live--escalation-banner
          canvas-ratio challenge url sidebar-bg muted-tok accent-tok
          warn-fg border warn-bar open-external on-reader)
         (or main-view
             (etaf-view (etaf-ui-empty :title "页面尚未生成可见内容"
                                    :description "可按 r 重新同步，或按 o 移交外部浏览器。")))
         (etaf-web-live--sync-footer
          rev controls busy scroll-h vp-h url dim-tok muted-tok accent-tok
          border on-act on-reader open-external))))))))

(defun etaf-web-live--render-view (st rctx)
  "Render Tier 3 Live CDP Page Controller ST for render context RCTX."
  (let* ((vw (max 44 (or (plist-get rctx :width) 96)))
         (cw (max 1.0 (float (or (plist-get rctx :char-width)
                                 (car (etaf-web--cell-metrics))))))
         (vw-px (or (plist-get rctx :width-px) (round (* vw cw))))
         (narrow (< vw etaf-web-live--wide-breakpoint))
         (ir (etaf-value (plist-get st :ir)))
         (collapsed (etaf-value (plist-get st :collapsed-ref)))
         (drawer-open (plist-get st :drawer-open-ref))
         (sidebar-width-ref (plist-get st :sidebar-width-ref))
         (regions (and (listp ir) (plist-get ir :regions)))
         (topbar (and regions (plist-get regions :topbar)))
         (sidebar (and regions (plist-get regions :sidebar)))
         (main (and regions (plist-get regions :main)))
         (modal (and regions (plist-get regions :modal)))
         (on-act (plist-get st :on-act))
         (on-toggle-sidebar (plist-get st :on-toggle-sidebar))
         (sidebar-bg (etaf-theme-token :web-sidebar-bg "#1e272c"))
         (fg-tok (etaf-theme-token :ui-fg "#d8e1e6"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8496a0"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#5c6e78"))
         (accent-tok (etaf-theme-token :ui-accent "#63c5da"))
         (warn-fg (etaf-theme-token :ui-warning-fg "#e5c07b"))
         (border (etaf-web-live--border :web-border-soft "#eaeef2" 1))
         (warn-bar (etaf-web-live--border :ui-warning-border "#e5c07b" 3))
         (dock-sidebar (and sidebar (not narrow) (not collapsed)))
         (min-px (round (* etaf-web-live--min-sidebar-cols cw)))
         (max-px (max (+ min-px (round (* 6 cw))) (round (* 0.42 vw-px))))
         (default-px (round (* etaf-web-live--default-sidebar-cols cw)))
         (clamped-px (max min-px (min (or (etaf-value sidebar-width-ref) default-px) max-px)))
         (topbar-view (and topbar (etaf-web-live--project-node topbar st narrow 0 t)))
         (sidebar-view (and sidebar (etaf-web-live--project-node sidebar st narrow 0)))
         (main-view (and main (etaf-web-live--project-node main st narrow 0)))
         (modal-view (and modal (etaf-web-live--project-node modal st narrow 0)))
         (main-pane (etaf-web-live--main-pane
                     st ir narrow dock-sidebar sidebar-view main-view
                     sidebar-bg muted-tok dim-tok accent-tok
                     warn-fg border warn-bar)))
    (etaf-node
     'flex (list :flex-direction 'column :width 'stretch :height 'stretch
                 :flex-grow 1 :flex-basis '(lh 0) :min-height '(lh 0)
                 :overflow 'hidden)
     (delq
      nil
      (list
       (when topbar-view
         (etaf-node 'box (list :width 'stretch :flex-shrink 0
                               :border-bottom border :padding '((lh 0) (ch 2)))
                    (list topbar-view)))
       (if dock-sidebar
           (etaf-web-live--docked-body
            sidebar-view main-pane clamped-px min-px max-px
            sidebar-width-ref fg-tok dim-tok on-toggle-sidebar)
         main-pane)
       (when sidebar-view
         (etaf-view
          (etaf-ui-drawer :open (and (not dock-sidebar) (etaf-value drawer-open))
                       :title "页面侧栏" :placement 'left :width '(ch 32) :modal t
                       :on-close (lambda () (etaf-set-value drawer-open nil))
                       (expr sidebar-view))))
       (when modal-view
         (etaf-view
          (etaf-ui-dialog :open t :title "页面弹窗" :width '(ch 56) :backdrop t
                       :on-close (lambda () (funcall on-act "snapshot"))
                       (expr modal-view)))))))))

;;; ---------------------------------------------------------------------------
;;; Opener (used by `live' mode and auto-escalation from JS-only shells)
;;; ---------------------------------------------------------------------------

(defun etaf-web-live--window-metrics (buf)
  "Return `(WIDTH-COLS WIDTH-PX CHAR-WIDTH)' for buffer BUF's window."
  (let* ((win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (live (window-live-p win))
         (w (if live (window-body-width win) 96))
         (cell-w (car (etaf-web--cell-metrics)))
         (px (if live (window-body-width win t) (* w cell-w)))
         (cw (if (and live (> w 0) (> px 0))
                 (/ (float px) w)
               (float cell-w))))
    (list w px cw)))

(defun etaf-web-live--make-sidebar-controls (buf sidebar-width-ref collapsed-ref drawer-open-ref)
  "Return `(TOGGLE-FN . STEP-FN)' for live sidebar resizing/toggling in BUF."
  (let ((toggle-sidebar
         (lambda ()
           (interactive)
           (let ((vw (nth 0 (etaf-web-live--window-metrics buf))))
             (if (< vw etaf-web-live--wide-breakpoint)
                 (etaf-set-value drawer-open-ref (not (etaf-value drawer-open-ref)))
               (etaf-set-value collapsed-ref (not (etaf-value collapsed-ref)))))))
        (step-sidebar
         (lambda (delta-cols)
           (let* ((m (etaf-web-live--window-metrics buf))
                  (vw (nth 0 m))
                  (vw-px (nth 1 m))
                  (cw (nth 2 m))
                  (min-px (round (* etaf-web-live--min-sidebar-cols cw)))
                  (max-px (max (+ min-px (round (* 6 cw))) (round (* 0.42 vw-px))))
                  (cur (or (etaf-value sidebar-width-ref)
                           (round (* etaf-web-live--default-sidebar-cols cw))))
                  (next (max min-px (min max-px (+ cur (round (* delta-cols cw)))))))
             (when (>= vw etaf-web-live--wide-breakpoint)
               (etaf-set-value collapsed-ref nil)
               (etaf-set-value sidebar-width-ref next))))))
    (cons toggle-sidebar step-sidebar)))

(defun etaf-web-live--make-state (ctx tab-id)
  "Create initial live page state plist and `(TOGGLE . STEP)' for CTX and TAB-ID."
  (let* ((buf (plist-get ctx :buffer))
         (sidebar-width-ref (or (plist-get ctx :sidebar-width-px)
                                (etaf-ref nil :name 'live-sidebar-width)))
         (collapsed-ref (etaf-ref nil :name 'live-collapsed))
         (drawer-open-ref (etaf-ref nil :name 'live-drawer-open))
         (controls (etaf-web-live--make-sidebar-controls
                    buf sidebar-width-ref collapsed-ref drawer-open-ref))
         (st (list :url (plist-get ctx :url)
                   :tab-id tab-id
                   :ir (etaf-ref nil :name 'live-ir)
                   :rev (etaf-ref 0 :name 'live-rev)
                   :busy (etaf-ref nil :name 'live-busy)
                   :collapsed-ref collapsed-ref
                   :drawer-open-ref drawer-open-ref
                   :sidebar-width-ref sidebar-width-ref
                   :on-toggle-sidebar (car controls)
                   :input-refs (make-hash-table :test #'eql)
                   :open-external (plist-get ctx :open-external)
                   :on-reader (plist-get ctx :on-reader))))
    (cons st controls)))

(defun etaf-web-live--open (ctx)
  "Open URL in Tier 3 Live CDP mode using CTX; return canceller function."
  (let* ((url (plist-get ctx :url))
         (on-stage (plist-get ctx :on-stage))
         (on-ready (plist-get ctx :on-ready))
         (on-error (plist-get ctx :on-error))
         (on-hydrated (plist-get ctx :on-hydrated))
         (on-url-change (plist-get ctx :on-url-change))
         (tab-id (etaf-web-cdp--new-tab-id))
         (init (etaf-web-live--make-state ctx tab-id))
         (st (car init))
         (toggle-sidebar (cadr init))
         (step-sidebar (cddr init))
         (disposed nil)
         (ready-sent nil))
    (cl-labels
        ((dispose ()
           (unless disposed
             (setq disposed t)
             (etaf-web-cdp--close-tab tab-id)))
         (apply-snapshot (rev ir)
           (when (and (not disposed) (listp ir))
             (etaf-web-live--ensure-input-refs st ir t)
             (let ((next-url (plist-get ir :url))
                   (title (or (plist-get ir :title)
                              (car (etaf-web--url-parts url)))))
               (when (and (stringp next-url) (not (string-empty-p next-url)))
                 (plist-put st :url next-url)
                 (when (and ready-sent (functionp on-url-change))
                   (funcall on-url-change next-url title)))
               (etaf-batch
                 (etaf-set-value (plist-get st :ir) ir)
                 (etaf-set-value (plist-get st :rev) (or rev 1))
                 (etaf-set-value (plist-get st :busy) nil))
               (unless ready-sent
                 (setq ready-sent t)
                 (funcall
                  on-ready
                  (etaf-web--make-page-controller
                   :tier 't3 :adapter nil :mode-label "动态" :own-scroll t
                   :url (or next-url url) :title title
                   :render (lambda (rctx) (etaf-web-live--render-view st rctx))
                   :keys (list (list "s" toggle-sidebar "切换侧栏")
                               (list "[" (lambda () (interactive) (funcall step-sidebar -4))
                                     "缩窄侧栏")
                               (list "]" (lambda () (interactive) (funcall step-sidebar 4))
                                     "加宽侧栏"))
                   :on-reload (lambda () (do-act "snapshot"))
                   :dispose #'dispose))))))
         (do-act (kind &rest args)
           (unless disposed
             (etaf-set-value (plist-get st :busy) t)
             (if (equal kind "snapshot")
                 (etaf-web-cdp--snapshot
                  tab-id
                  (lambda (res err)
                    (unless disposed
                      (etaf-set-value (plist-get st :busy) nil)
                      (if err
                          (message "实时同步失败：%s" err)
                        (apply-snapshot (plist-get res :rev) (plist-get res :ir))))))
               (etaf-web-cdp--act
                tab-id kind
                :wid (plist-get args :wid) :value (plist-get args :value)
                :submit (plist-get args :submit) :delta-y (plist-get args :delta-y)
                :callback
                (lambda (res err)
                  (unless disposed
                    (etaf-set-value (plist-get st :busy) nil)
                    (if err
                        (message "页面操作失败：%s" err)
                      (when-let* ((snap (plist-get res :snapshot)))
                        (apply-snapshot (plist-get snap :rev) (plist-get snap :ir)))))))))))
      (plist-put st :on-act #'do-act)
      (when on-stage (funcall on-stage 'live "动态连接" 0.35))
      (etaf-web-cdp--open-tab
       tab-id url
       (lambda (msg)
         (when ready-sent
           (apply-snapshot (plist-get msg :rev) (plist-get msg :ir))))
       (lambda (res err)
         (unless disposed
           (if err
               (funcall on-error
                        (list :kind 'live
                              :message (format "动态模式连接失败: %s" err)
                              :url url :has-cache nil))
             (let ((html (plist-get res :html))
                   (ir (plist-get res :ir)))
               (if (and (functionp on-hydrated)
                        (stringp html) (not (string-empty-p html))
                        (funcall on-hydrated html ir))
                   (dispose)
                 (apply-snapshot (plist-get res :rev) ir))))))
       1280 900 (and (functionp on-hydrated) t))
      #'dispose)))

(provide 'etaf-web-live)
;;; etaf-web-live.el ends here
