;;; etaf-term-views.el --- Minimalist native-feel terminal view for etaf-term -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure, minimalist terminal presentation for `etaf-term':
;; - Single tab / single pane fills 100% of the window with zero extra chrome.
;; - Multi-tab strip appears only when 2+ tabs exist.
;; - Split panes use a crisp 1px hairline divider without bulky headers.
;; - Bottom native IME multi-line Composer (`C-c C-i') and Search/History
;;   modals (`C-c C-f' / `C-c C-r') appear strictly on demand.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-term-theme)
(require 'etaf-term-backend)
(require 'etaf-term-surface)
(require 'etaf-term-store)

;; ---- Workbench and tab state structs ----

(cl-defstruct (etaf-term--tab (:constructor etaf-term--tab-make)
                              (:copier nil))
  "One terminal tab containing one or two split panes."
  id
  (panes-ref nil)        ; list of 1 or 2 `etaf-term--pane'
  (active-pane-ref nil)  ; active `etaf-term--pane' in this tab
  (split-dir-ref nil)    ; nil | horizontal | vertical
  (zoomed-ref nil))      ; non-nil when active pane fills tab

(cl-defstruct (etaf-term--workbench (:constructor etaf-term--workbench-make)
                                    (:copier nil))
  "Complete reactive state of an `etaf-term' session."
  id
  (tabs-ref nil)
  (active-tab-ref nil)
  (appearance-ref nil)     ; auto | dark | light
  (composer-open-ref nil)
  (composer-text-ref nil)
  (dialog-ref nil)         ; nil | search | history
  (dialog-query-ref nil)
  (viewport-ref nil)       ; (cols . rows)
  (cell-metrics-ref nil)   ; (cell-w . cell-h)
  (passthrough-session nil)
  (runtime nil)
  (buffer nil)
  (embedded-p nil)
  (headless-p nil)
  (closed-p nil)
  (actions nil))

;; ---- Pure layout geometry helpers ----

(defun etaf-term--active-tab (wb)
  "Return the currently active `etaf-term--tab' in workbench WB."
  (when wb
    (let ((tabs (etaf-value (etaf-term--workbench-tabs-ref wb)))
          (cur (etaf-value (etaf-term--workbench-active-tab-ref wb))))
      (if (memq cur tabs) cur (car tabs)))))

(defun etaf-term--active-pane (wb)
  "Return the currently focused `etaf-term--pane' in workbench WB."
  (when-let* ((tab (etaf-term--active-tab wb)))
    (let ((panes (etaf-value (etaf-term--tab-panes-ref tab)))
          (cur (etaf-value (etaf-term--tab-active-pane-ref tab))))
      (if (memq cur panes) cur (car panes)))))

(defun etaf-term--all-panes (wb)
  "Return flat list of every live `etaf-term--pane' across all tabs in WB."
  (when wb
    (cl-loop for tab in (etaf-value (etaf-term--workbench-tabs-ref wb))
             append (etaf-value (etaf-term--tab-panes-ref tab)))))

(defun etaf-term--format-duration (ms)
  "Format integer duration MS concisely for history entries."
  (cond
   ((null ms) "")
   ((< ms 1000) (format "%dms" ms))
   ((< ms 60000) (format "%.2fs" (/ ms 1000.0)))
   (t (format "%dm%02ds" (/ ms 60000) (% (/ ms 1000) 60)))))

(defun etaf-term--call-action (wb key &rest args)
  "Invoke callback KEY registered in WB's `:actions' plist with ARGS."
  (when-let* ((fn (plist-get (etaf-term--workbench-actions wb) key)))
    (apply fn args)))

(defun etaf-term--compute-layout (wb &optional vp-override)
  "Compute exact column and row allocations for WB from its current viewport.
When VP-OVERRIDE is non-nil (a (COLS . ROWS) cons), use it directly."
  (let* ((vp (or vp-override
                 (etaf-value (etaf-term--workbench-viewport-ref wb))
                 '(100 . 30)))
         (vw-cols (max 20 (car vp)))
         (vh-rows (max 6 (cdr vp)))
         (tabs (etaf-value (etaf-term--workbench-tabs-ref wb)))
         ;; Show 1-row tab strip ONLY when multiple tabs are open.
         (show-tabs (> (length tabs) 1))
         ;; `vw-cols' is already pixel-floored via `(/ win-px cw)' so exact width never overflows.
         (main-cols (max 16 vw-cols))
         (body-rows (max 4 (- vh-rows (if show-tabs 1 0))))
         (tab (etaf-term--active-tab wb))
         (panes (and tab (etaf-value (etaf-term--tab-panes-ref tab))))
         (active-pane (etaf-term--active-pane wb))
         (split-dir (and tab (etaf-value (etaf-term--tab-split-dir-ref tab))))
         (zoomed (and tab (etaf-value (etaf-term--tab-zoomed-ref tab))))
         (composer-open (and (etaf-value (etaf-term--workbench-composer-open-ref wb))
                             (>= vh-rows 12)))
         (visible-panes (cond
                         ((null panes) nil)
                         ((or zoomed (= (length panes) 1))
                          (list (or active-pane (car panes))))
                         (t (cl-subseq panes 0 (min 2 (length panes))))))
         (pane-specs nil))
    (cond
     ((null visible-panes) nil)
     ((= (length visible-panes) 1)
      (let* ((p (car visible-panes))
             (alt-p (etaf-value (etaf-term--pane-alt-screen-ref p)))
             (comp-h (if (and composer-open (not alt-p)) 4 0))
             (term-h (max 3 (- body-rows comp-h))))
        (setq pane-specs
              (list (list :pane p :cols main-cols :body-rows body-rows
                          :term-rows term-h :composer-rows comp-h)))))
     ((eq split-dir 'vertical)
      (let* ((p1 (nth 0 visible-panes))
             (p2 (nth 1 visible-panes))
             (h1 (max 3 (/ body-rows 2)))
             (h2 (max 3 (- body-rows h1)))
             (c1 (if (and composer-open (eq p1 active-pane)
                          (not (etaf-value (etaf-term--pane-alt-screen-ref p1))))
                     4 0))
             (c2 (if (and composer-open (eq p2 active-pane)
                          (not (etaf-value (etaf-term--pane-alt-screen-ref p2))))
                     4 0)))
        (setq pane-specs
              (list (list :pane p1 :cols main-cols :body-rows h1
                          :term-rows (max 3 (- h1 c1)) :composer-rows c1)
                    (list :pane p2 :cols main-cols :body-rows h2
                          :term-rows (max 3 (- h2 c2)) :composer-rows c2)))))
     (t
      ;; Horizontal side-by-side split with 1 column hairline divider.
      (let* ((p1 (nth 0 visible-panes))
             (p2 (nth 1 visible-panes))
             (w1 (max 10 (/ (max 20 (- main-cols 1)) 2)))
             (w2 (max 10 (- main-cols 1 w1)))
             (c1 (if (and composer-open (eq p1 active-pane)
                          (not (etaf-value (etaf-term--pane-alt-screen-ref p1))))
                     4 0))
             (c2 (if (and composer-open (eq p2 active-pane)
                          (not (etaf-value (etaf-term--pane-alt-screen-ref p2))))
                     4 0)))
        (setq pane-specs
              (list (list :pane p1 :cols w1 :body-rows body-rows
                          :term-rows (max 3 (- body-rows c1)) :composer-rows c1)
                    (list :pane p2 :cols w2 :body-rows body-rows
                          :term-rows (max 3 (- body-rows c2)) :composer-rows c2))))))
    (list :vw-cols vw-cols
          :vh-rows vh-rows
          :show-tabs show-tabs
          :main-cols main-cols
          :body-rows body-rows
          :split-dir (if (= (length visible-panes) 2) (or split-dir 'horizontal) nil)
          :pane-specs pane-specs)))

;; ---- Minimal Multi-Tab Strip (only rendered when > 1 tab exists) ----

(defun etaf-term--render-tab-strip (wb palette)
  "Render a quiet 1-row tab bar when WB has 2 or more open tabs."
  (let* ((tabs (etaf-value (etaf-term--workbench-tabs-ref wb)))
         (active-tab (etaf-term--active-tab wb))
         (surf1 (plist-get palette :surface-1))
         (surf2 (plist-get palette :surface-2))
         (border (plist-get palette :border-subtle))
         (accent (plist-get palette :accent))
         (ink1 (plist-get palette :ink-1))
         (ink2 (plist-get palette :ink-2))
         (hover-bg (plist-get palette :hover))
         (indexed (cl-loop for tab in tabs for idx from 1 collect (cons idx tab))))
    (etaf-view
     (flex :class "etaf-term-tabbar"
           :translate 'no
           :align-items 'center
           :column-gap '(ch 1)
           :background-color surf1
           :border-bottom (list '(px 1) 'solid border)
           :height '(lh 1)
           :padding '((lh 0) (ch 1))
           :overflow 'hidden
       (box :for (pair indexed)
            :key (etaf-term--tab-id (cdr pair))
            :role 'tab
            :tab-index 0
            :background-color (if (eq (cdr pair) active-tab) surf2 surf1)
            :border-bottom (list '(px 1) 'solid
                                 (if (eq (cdr pair) active-tab) accent surf1))
            :padding '((lh 0) (ch 1))
            :height '(lh 1)
            :wrap-mode 'none
            :pointer (unless (eq (cdr pair) active-tab) 'hand)
            :on-press (unless (eq (cdr pair) active-tab)
                        (lambda () (etaf-term--call-action wb :select-tab (cdr pair))))
         (expr
          (let* ((idx (car pair))
                 (tab (cdr pair))
                 (sel-p (eq tab active-tab))
                 (p (etaf-value (etaf-term--tab-active-pane-ref tab)))
                 (nm (truncate-string-to-width
                      (or (and p (etaf-term--pane-name p)) "shell") 16 nil nil "…")))
            (etaf-view
             (box :color (if sel-p ink1 ink2)
                  :font-weight (if sel-p 'bold 'normal)
                  :hover-style (unless sel-p (list :color ink1))
               (text (expr (format "%d %s" idx nm))))))))
       (box :padding '((lh 0) (ch 1))
            :color ink2
            :role 'button
            :tab-index 0
            :pointer 'hand
            :hover-style (list :background-color hover-bg :color ink1)
            :help-echo "新建标签页 (C-c t)"
            :on-press (lambda () (etaf-term--call-action wb :new-tab))
         (text "+"))))))

;; ---- Optional Bottom Native IME Multi-line Composer (hidden by default) ----

(defun etaf-term--render-composer (wb pane palette)
  "Render 4-row native IME multi-line composer docked beneath PANE."
  (let* ((surf1 (plist-get palette :surface-1))
         (surf2 (plist-get palette :surface-2))
         (accent (plist-get palette :accent))
         (accent-fg (plist-get palette :accent-fg))
         (accent-border (plist-get palette :accent-border))
         (ink3 (plist-get palette :ink-3))
         (text-ref (etaf-term--workbench-composer-text-ref wb)))
    (etaf-view
     (column :class "etaf-term-composer"
             :translate 'no
             :background-color surf1
             :border-top (list '(px 1) 'solid accent-border)
             :height '(lh 4)
             :overflow 'hidden
             :on-dismiss (lambda () (etaf-term--call-action wb :close-composer))
       (flex :justify-content 'space-between
             :background-color surf2
             :padding '((lh 0) (ch 1))
             :height '(lh 1)
         (box :color accent :font-weight 'bold
           (text "多行输入 (IME)"))
         (box :color ink3 :role 'button :tab-index 0 :pointer 'hand :hover-style (list :color accent)
              :on-press (lambda () (etaf-term--call-action wb :close-composer))
           (text "[关闭]")))
       (box :padding '((lh 0) (ch 1)) :height '(lh 2)
         (etaf-text-input
          :ref 'composer-input
          :bind text-ref
          :rows 2
          :variant 'plain
          :hide-label t
          :submit-on-return t
          :placeholder "输入命令或中文内容，RET 发送，S-RET 换行，C-c C-k 关闭"
          :on-submit (lambda (txt) (etaf-term--call-action wb :submit-composer pane txt))
          :on-cancel (lambda (_txt) (etaf-term--call-action wb :close-composer))))
       (flex :justify-content 'space-between
             :padding '((lh 0) (ch 1))
             :height '(lh 1)
         (box :color ink3 (text "RET 发送 · S-RET 换行 · C-c C-k / Esc×2 关闭"))
         (box :background-color accent
              :color accent-fg
              :font-weight 'bold
              :padding '((lh 0) (ch 1))
              :role 'button
              :tab-index 0
              :pointer 'hand
              :on-press (lambda ()
                          (etaf-term--call-action wb :submit-composer pane (etaf-value text-ref)))
           (text "发送 ↵")))))))

;; ---- Single Terminal Pane (pure surface, zero decorative header) ----

(defun etaf-term--render-pane (wb spec palette)
  "Render one pure terminal pane described by geometry SPEC."
  (let* ((pane (plist-get spec :pane))
         (cols (plist-get spec :cols))
         (body-rows (plist-get spec :body-rows))
         (term-rows (plist-get spec :term-rows))
         (composer-rows (plist-get spec :composer-rows))
         (active-pane (etaf-term--active-pane wb))
         (focused (eq pane active-pane))
         (alive (etaf-value (etaf-term--pane-alive-ref pane)))
         (alt-p (etaf-value (etaf-term--pane-alt-screen-ref pane)))
         (exit-code (etaf-value (etaf-term--pane-exit-code-ref pane)))
         (exit-rows (if alive 0 1))
         (surf-rows (max 2 (- term-rows exit-rows)))
         (surface-ref (if focused 'active-term-surface
                        (intern (format "surface-%s" (etaf-term--pane-id pane)))))
         (scroll-ref (if focused 'active-term-scroll
                       (intern (format "scroll-%s" (etaf-term--pane-id pane)))))
         (surf2 (plist-get palette :surface-2))
         (accent (plist-get palette :accent))
         (danger (plist-get palette :danger))
         (ok (plist-get palette :ok))
         (ink2 (plist-get palette :ink-2)))
    (etaf-view
     (column :key (etaf-term--pane-id pane)
             :class (if focused "etaf-term-pane focused" "etaf-term-pane")
             :width (list 'ch cols)
             :height (list 'lh body-rows)
             :background-color (plist-get palette :term-bg)
             :overflow 'hidden
       ;; Shown ONLY when shell process exited and user opted to keep pane open.
       (expr
        (unless alive
          (etaf-view
           (flex :justify-content 'space-between
                 :background-color surf2
                 :padding '((lh 0) (ch 1))
                 :height '(lh 1)
                 :wrap-mode 'none
                 :overflow 'hidden
                 :translate 'no
             (box :color (if (eql exit-code 0) ok danger) :font-weight 'bold
               (text (expr (format "进程已退出（退出码 %s）"
                                   (if (integerp exit-code) exit-code 0)))))
             (flex :column-gap '(ch 1)
               (box :color accent :role 'button :tab-index 0 :pointer 'hand :font-weight 'bold
                    :on-press (lambda () (etaf-term--call-action wb :restart-pane pane))
                 (text "[重启]"))
               (box :color ink2 :role 'button :tab-index 0 :pointer 'hand
                    :on-press (lambda () (etaf-term--call-action wb :close-pane pane))
                 (text "[关闭]")))))))
       ;; Auto-scrolling surface viewport: fits exact `surf-rows' natively with
       ;; zero scrollbar during normal terminal use, and scrolls smoothly when
       ;; universal extensions (e.g. `etaf-translate' bilingual companions)
       ;; expand rows vertically.
       (box :ref scroll-ref
            :width (list 'ch cols)
            :height (list 'lh surf-rows)
            :overflow 'auto
            :scroll-anchor (if alt-p 'start 'end)
         (etaf-term-surface
          :ref surface-ref
          :pane pane
          :palette palette
          :focused focused
          :on-activate (lambda (p) (etaf-term--call-action wb :activate-surface p))
          :on-scroll (lambda (p off) (etaf-term--call-action wb :scroll-pane p off))))
       (expr
        (when (> composer-rows 0)
          (etaf-term--render-composer wb pane palette)))))))

;; ---- On-Demand Modal Dialogs (Search / SQLite History) ----

(defun etaf-term--render-dialogs (wb palette)
  "Render controlled modal dialog for screen search or SQLite history."
  (let* ((dlg (etaf-value (etaf-term--workbench-dialog-ref wb)))
         (q-ref (etaf-term--workbench-dialog-query-ref wb))
         (query (or (etaf-value q-ref) ""))
         (pane (etaf-term--active-pane wb))
         (ink1 (plist-get palette :ink-1))
         (ink3 (plist-get palette :ink-3))
         (ok (plist-get palette :ok))
         (danger (plist-get palette :danger))
         (hover-bg (plist-get palette :hover))
         (border (plist-get palette :border-subtle))
         (on-close (lambda () (etaf-term--call-action wb :close-dialog))))
    (pcase dlg
      ('search
       (let* ((plain (if pane (etaf-term--pane-plain-text pane) ""))
              (all-lines (split-string plain "\n"))
              (q-low (downcase (string-trim query)))
              (matches
               (cl-loop for ln in all-lines
                        for num from 1
                        when (and (not (string-empty-p (string-trim ln)))
                                  (or (string-empty-p q-low)
                                      (string-match-p (regexp-quote q-low) (downcase ln))))
                        collect (cons num ln)))
              (shown (cl-subseq (nreverse matches) 0 (min 14 (length matches)))))
         (etaf-view
          (etaf-ui-dialog
           :open t
           :title "搜索终端输出"
           :width '(ch 68)
           :compact t
           :close-label "关闭"
           :on-close on-close
           (column :item-gap '(lh 0)
             (etaf-text-input
              :ref 'dialog-input
              :bind q-ref
              :hide-label t
              :submit-on-return t
              :placeholder "输入关键词过滤（RET 复制首条，C-c C-k / Esc×2 关闭）"
              :on-submit (lambda (txt)
                           (let* ((q (downcase (string-trim (or txt ""))))
                                  (hit (cl-loop for ln in all-lines
                                                for num from 1
                                                with best = nil
                                                when (and (not (string-empty-p (string-trim ln)))
                                                          (or (string-empty-p q)
                                                              (string-match-p (regexp-quote q)
                                                                              (downcase ln))))
                                                do (setq best (cons num ln))
                                                finally return best)))
                             (when hit
                               (kill-new (cdr hit))
                               (message "已复制第 %d 行到剪贴板" (car hit))))
                           (funcall on-close))
              :on-cancel (lambda (_) (funcall on-close)))
             (box :color ink3
               (text (expr (format "命中 %d 行（展示最新 %d 条）"
                                   (length matches) (length shown)))))
             (column :height '(lh 12) :overflow 'auto
               (flex :for (m shown) :key (car m)
                     :column-gap '(ch 1) :height '(lh 1)
                     :role 'listitem :tab-index 0
                     :pointer 'hand
                     :hover-style (list :background-color hover-bg)
                     :on-press (lambda ()
                                 (kill-new (cdr m))
                                 (message "已复制第 %d 行到剪贴板" (car m))
                                 (funcall on-close))
                 (box :color ink3 :width '(ch 6) :flex-shrink 0
                   (text (expr (format "L%d" (car m)))))
                 (box :color ink1 :flex-basis '(ch 0) :flex-grow 1
                      :wrap-mode 'none :overflow 'hidden
                   (text (expr (string-trim (cdr m))))))))))))
      ('history
       (let ((rows (etaf-term--store-search-commands query 16)))
         (etaf-view
          (etaf-ui-dialog
           :open t
           :title "命令历史（SQLite）"
           :width '(ch 72)
           :compact t
           :close-label "关闭"
           :on-close on-close
           (column :item-gap '(lh 0)
             (etaf-text-input
              :ref 'dialog-input
              :bind q-ref
              :hide-label t
              :submit-on-return t
              :placeholder "按命令或目录过滤（RET 执行首条，C-c C-k / Esc×2 关闭）"
              :on-submit (lambda (txt)
                           (let* ((top (car (etaf-term--store-search-commands (or txt "") 1)))
                                  (cmd (and top (plist-get top :command))))
                             (funcall on-close)
                             (when cmd
                               (etaf-term--call-action wb :run-snippet cmd))))
              :on-cancel (lambda (_) (funcall on-close)))
             (box :color ink3
               (text (expr (format "共 %d 条记录" (length rows)))))
             (column :height '(lh 12) :overflow 'auto
               (expr
                (if (null rows)
                    (etaf-view
                     (box :color ink3 :padding '((lh 1) (ch 1))
                       (text "暂无匹配的命令历史。")))
                  (etaf-view
                   (column
                     (flex :for (row rows) :key (plist-get row :id)
                           :justify-content 'space-between
                           :column-gap '(ch 1)
                           :height '(lh 1)
                           :border-bottom (list '(px 1) 'solid border)
                           :role 'listitem :tab-index 0
                           :pointer 'hand
                           :hover-style (list :background-color hover-bg)
                           :on-press (lambda ()
                                       (etaf-term--call-action wb :run-snippet
                                                               (plist-get row :command))
                                       (funcall on-close))
                       (flex :column-gap '(ch 1) :flex-basis '(ch 0) :flex-grow 1 :overflow 'hidden
                         (box :color (if (eql (plist-get row :exit_code) 0) ok danger)
                              :flex-shrink 0
                           (text (expr (if (eql (plist-get row :exit_code) 0) "✓" "×"))))
                         (box :color ink1 :font-weight 'bold :wrap-mode 'none :overflow 'hidden
                           (text (expr (or (plist-get row :command) "")))))
                       (box :color ink3 :flex-shrink 0
                         (text (expr (format "%s · %s"
                                             (etaf-term--format-duration (plist-get row :duration_ms))
                                             (file-name-nondirectory
                                              (directory-file-name
                                               (or (plist-get row :cwd) "~"))))))))))))))))))
      (_ nil))))

;; ---- Root Component ----

(etaf-define-component etaf-term--root (&key wb keys)
  "Root minimalist terminal component for `etaf-term'."
  :bindings
  ((theme-tokens
    (etaf-computed
     (lambda ()
       (let ((ov (etaf-value (etaf-term--workbench-appearance-ref wb))))
         (etaf-term--theme-tokens (if (memq ov '(dark light)) ov (etaf-appearance)))))))
   (embedded-vp
    (etaf-computed
     (lambda ()
       (when (etaf-term--workbench-embedded-p wb)
         (let ((host-vp (etaf-viewport)))
           (when (and (consp host-vp) (numberp (car host-vp)) (numberp (cdr host-vp)))
             (let* ((cm (or (etaf-value (etaf-term--workbench-cell-metrics-ref wb)) '(9 . 18)))
                    (cw (max 1 (car cm)))
                    (cols (max 20 (/ (car host-vp) cw)))
                    (rows (max 6 (cdr host-vp))))
               (cons cols rows)))))))))
  :setup
  (progn
    (etaf-theme-provide theme-tokens)
    (etaf-watch embedded-vp
                (lambda (vp _old)
                  (when (and vp (not (etaf-term--workbench-closed-p wb)))
                    (unless (equal (etaf-value (etaf-term--workbench-viewport-ref wb)) vp)
                      (etaf-term--call-action wb :sync-embedded-viewport (car vp) (cdr vp)))))
                :immediate t :flush 'post)
    (etaf-on-mounted
     (lambda ()
       (etaf-term--call-action wb :on-mounted (etaf-current-runtime))))
    (etaf-on-unmounted
     (lambda ()
       (etaf-term--call-action wb :on-unmounted (etaf-current-runtime)))))
  :render
  (let* ((app-override (etaf-value (etaf-term--workbench-appearance-ref wb)))
         (host-mode (if (memq app-override '(dark light))
                        app-override
                      (etaf-appearance)))
         (palette (etaf-term--palette host-mode))
         (effective-vp (etaf-value embedded-vp))
         (layout (etaf-term--compute-layout wb effective-vp))
         (show-tabs (plist-get layout :show-tabs))
         (split-dir (plist-get layout :split-dir))
         (pane-specs (plist-get layout :pane-specs))
         (body-rows (plist-get layout :body-rows))
         (vh-rows (plist-get layout :vh-rows))
         (border (plist-get palette :border-subtle))
         (bg (plist-get palette :term-bg)))
    (etaf-view
     (column :class "etaf-term-root"
             :keys keys
             :background-color bg
             :color (plist-get palette :term-fg)
             :height (list 'lh vh-rows)
             :overflow 'hidden
       ;; Multi-tab bar appears ONLY when > 1 tab is open.
       (expr
        (when show-tabs
          (etaf-term--render-tab-strip wb palette)))
       ;; Pure terminal workspace filling 100% of remaining height.
       (box :class "etaf-term-workspace"
            :height (list 'lh body-rows)
            :overflow 'hidden
         (expr
          (cond
           ((null pane-specs)
            (etaf-view (box :color (plist-get palette :ink-3) (text ""))))
           ((= (length pane-specs) 1)
            (etaf-term--render-pane wb (car pane-specs) palette))
           ((eq split-dir 'vertical)
            (etaf-view
             (column :height (list 'lh body-rows) :overflow 'hidden
               (expr (etaf-term--render-pane wb (nth 0 pane-specs) palette))
               (box :border-top (list '(px 1) 'solid border)
                 (expr (etaf-term--render-pane wb (nth 1 pane-specs) palette))))))
           (t
            (etaf-view
             (flex :height (list 'lh body-rows) :overflow 'hidden
               (expr (etaf-term--render-pane wb (nth 0 pane-specs) palette))
               (box :width '(ch 1) :height (list 'lh body-rows)
                    :background-color bg
                    :border-left (list '(px 1) 'solid border)
                    :flex-shrink 0)
               (expr (etaf-term--render-pane wb (nth 1 pane-specs) palette))))))))
       ;; On-demand Search / History dialogs (mounted last).
       (expr (etaf-term--render-dialogs wb palette))))))

(provide 'etaf-term-views)
;;; etaf-term-views.el ends here
