;;; etaf-web-views.el --- Emacs-native browser shell views for etaf-web -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Presentational browser chrome views for `etaf-web': constant-height 1lh top
;; header bar, loading skeleton, error card, and scrollable body viewport.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-views-content)

(defconst etaf-web--narrow-breakpoint 72
  "Viewport width in columns below which header actions fold compactly.")

(defconst etaf-web--min-measure 36
  "Minimum reading column width in character cells.")

(defconst etaf-web--max-measure 78
  "Default desktop reading column width in character cells.")


;;; ---------------------------------------------------------------------------
;;; String formatting helpers (middle truncation & pure-text status string)
;;; ---------------------------------------------------------------------------

(defun etaf-web--middle-truncate (text max-cols)
  "Middle-truncate TEXT to fit within MAX-COLS display columns."
  (let ((s (or text "")))
    (cond
     ((<= max-cols 1) "")
     ((<= (string-width s) max-cols) s)
     ((<= max-cols 4) (truncate-string-to-width s max-cols 0 nil "…"))
     (t
      (let* ((budget (- max-cols 1))
             (head-w (/ budget 2))
             (tail-w (- budget head-w))
             (head (truncate-string-to-width s head-w 0 nil))
             (rev (reverse s))
             (tail (reverse (truncate-string-to-width rev tail-w 0 nil))))
        (concat head "…" tail))))))

(defun etaf-web--status-text (phase stage-label elapsed progress cached narrow
                                    &optional mode-label)
  "Format right-hand status string (pure text, zero graphic progress bar)."
  (pcase phase
    ('loading
     (let ((pct (round (* 100.0 (max 0.0 (min 1.0 (or progress 0.0)))))))
       (if narrow
           (format "%d%%" pct)
         (format "%s %d%% · %.1fs"
                 (or stage-label "加载中")
                 pct
                 (max 0.0 (or elapsed 0.0))))))
    ('error
     (if narrow "✕" "失败"))
    (_
     (if narrow
         ""
       (cond
        ((and (stringp mode-label) (not (string-empty-p mode-label)))
         mode-label)
        (cached "缓存")
        (t ""))))))

;;; ---------------------------------------------------------------------------
;;; Constant-height 1lh top bar, loading skeleton & error block
;;; ---------------------------------------------------------------------------

(defun etaf-web--header-actions-view (chrome-gen narrow can-back can-forward
                                                 loading-p callbacks fg-tok dim-tok
                                                 danger-tok)
  "Render fixed-width left navigation actions for the top header bar."
  (etaf-node
   'flex
   (list :key (format "web-actions-%d" chrome-gen)
         :align-items 'center :column-gap '(ch 1) :flex-shrink 0)
   (list
    (etaf-view
     (etaf-ui-button
      :label (if narrow "‹" "后退")
      :variant 'ghost :ref 'web-back
      :disabled (not can-back)
      :pointer (when can-back 'hand)
      :color (if can-back fg-tok dim-tok)
      :aria-label "后退" :help-echo "后退 (M-← / B)"
      :padding '((lh 0) (ch 0))
      :on-press (plist-get callbacks :back)))
    (etaf-view
     (etaf-ui-button
      :label (if narrow "›" "前进")
      :variant 'ghost :ref 'web-forward
      :disabled (not can-forward)
      :pointer (when can-forward 'hand)
      :color (if can-forward fg-tok dim-tok)
      :aria-label "前进" :help-echo "前进 (M-→ / F)"
      :padding '((lh 0) (ch 0))
      :on-press (plist-get callbacks :forward)))
    (if loading-p
        (etaf-view
         (etaf-ui-button
          :label (if narrow "×" "停止")
          :variant 'ghost :ref 'web-stop
          :pointer 'hand
          :color danger-tok
          :aria-label "停止加载" :help-echo "停止加载 (x)"
          :padding '((lh 0) (ch 0))
          :on-press (plist-get callbacks :stop)))
      (etaf-view
       (etaf-ui-button
        :label (if narrow "⟳" "刷新")
        :variant 'ghost :ref 'web-reload
        :pointer 'hand
        :color fg-tok
        :aria-label "刷新" :help-echo "重新抓取当前页 (r)"
        :padding '((lh 0) (ch 0))
        :on-press (plist-get callbacks :reload)))))))

(defun etaf-web--header-address-view (editing chrome-gen draft url scheme host
                                              path-shown callbacks fg-tok muted-tok)
  "Render inline address bar or clickable URL display in the header bar."
  (if editing
      (etaf-node
       'box
       (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 10)
             :on-focus-enter (plist-get callbacks :address-focus-return))
       (list
        (etaf-view
         (etaf-text-input
          :bind draft
          :label "地址栏"
          :hide-label t
          :rows 1
          :width 'stretch
          :variant 'plain
          :placeholder "输入完整网址或本地 HTML 路径…"
          :submit-on-return t
          :ref 'web-address-input
          :completion-functions (list (plist-get callbacks :address-capf))
          :on-submit (plist-get callbacks :address-submit)
          :on-cancel (plist-get callbacks :address-cancel)))))
    (etaf-node
     'flex
     (list :key (format "web-address-%d" chrome-gen)
           :ref 'web-address :id "web-address"
           :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 10)
           :align-items 'center
           :role 'button :tab-index 0 :pointer 'hand
           :aria-label (format "地址 %s" url)
           :help-echo "按 g / C-l 或点击编辑地址"
           :on-press (plist-get callbacks :focus-address))
     (delq nil
           (list
            (unless (string-empty-p scheme)
              (etaf-node 'box (list :flex-shrink 0)
                         (list (etaf-node 'text (list :color muted-tok)
                                          (list scheme)))))
            (unless (string-empty-p host)
              (etaf-node 'box (list :flex-shrink 0)
                         (list (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                                          (list host)))))
            (etaf-node 'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0))
                       (list (etaf-node 'text (list :color muted-tok)
                                        (list path-shown)))))))))

(defun etaf-web--header-status-view (editing phase narrow mode-label status-str
                                             status-color muted-tok callbacks)
  "Render right-hand status slot or mode selector for the header bar."
  (etaf-node
   'box (list :flex-shrink 0)
   (list
    (cond
     (editing
      (etaf-node 'text (list :color muted-tok)
                 (list (if narrow
                           "RET · ESC"
                         "RET 打开 · TAB 补全 · ESC 取消"))))
     ((and (eq phase 'ready)
           (not narrow)
           (stringp mode-label)
           (not (string-empty-p mode-label))
           (functionp (plist-get callbacks :set-mode)))
      (etaf-view
       (etaf-ui-button
        :label (format "%s ▾" mode-label)
        :variant 'ghost
        :ref 'web-mode-button
        :color muted-tok
        :pointer 'hand
        :padding '((lh 0) (ch 0))
        :aria-label (format "渲染模式 %s" mode-label)
        :help-echo "切换渲染模式 (m)"
        :on-press (plist-get callbacks :set-mode))))
     (t
      (etaf-node 'text
                 (list :ref 'web-status :id "web-status"
                       :color status-color)
                 (list status-str)))))))

(defun etaf-web--header-view (session width narrow)
  "Render constant-height 1lh top bar for SESSION at viewport WIDTH.
Layout: [后退 前进 刷新/停止] │ [full URL incl. https://] [text status].
Narrow (<72ch): [‹ › ⟳/×] │ [https://host/…tail] [38%]."
  (let* ((url (etaf-value (plist-get session :url)))
         (phase (etaf-value (plist-get session :phase)))
         (loading-p (eq phase 'loading))
         (stage-label (etaf-value (plist-get session :stage-label)))
         (progress (or (plist-get session :progress-display) 0.0))
         (cached (etaf-value (plist-get session :cached)))
         (can-back (etaf-value (plist-get session :can-back)))
         (can-forward (etaf-value (plist-get session :can-forward)))
         (editing (etaf-value (plist-get session :address-editing)))
         (chrome-gen (etaf-value (plist-get session :chrome-gen)))
         (draft (plist-get session :address-draft))
         (callbacks (plist-get session :callbacks))
         (parts (etaf-web--url-display-parts url))
         (scheme (nth 0 parts))
         (host (nth 1 parts))
         (path (nth 2 parts))
         (left-reserve (if narrow 10 21))
         (right-reserve (cond
                         (editing (if narrow 10 31))
                         (loading-p (if narrow 6 22))
                         (narrow 4)
                         (t 10)))
         (addr-budget (max 12 (- width left-reserve right-reserve)))
         (prefix-w (+ (string-width scheme) (string-width host)))
         (path-shown (if (> (+ prefix-w (string-width path)) addr-budget)
                         (etaf-web--middle-truncate path (max 4 (- addr-budget prefix-w)))
                       path))
         (elapsed (if (and loading-p (plist-get session :started-at))
                      (- (float-time) (plist-get session :started-at))
                    0.0))
         (page (etaf-value (plist-get session :page)))
         (mode-label (and (listp page) (plist-get page :mode-label)))
         (status-str (etaf-web--status-text
                      phase stage-label elapsed progress cached narrow mode-label))
         (status-color (pcase phase
                         ('loading (etaf-theme-token :ui-accent "#61afef"))
                         ('error (etaf-theme-token :ui-danger-fg "#e06c75"))
                         (_ (etaf-theme-token :ui-muted-fg "#8b99a4"))))
         (border-line (etaf-web--border-token :ui-border "#3b474f" 1))
         (fg-tok (etaf-theme-token :ui-fg "#dcdfe4"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#55626c"))
         (sep-tok (etaf-theme-token :ui-border "#3b474f"))
         (danger-tok (etaf-theme-token :ui-danger-fg "#e06c75")))
    (etaf-node
     'flex
     (list :ref 'web-header :id "web-header"
           :width 'stretch :flex-shrink 0 :align-items 'center
           :column-gap '(ch 1) :padding '((lh 0) (ch 1))
           :border-bottom border-line)
     (list
      (etaf-web--header-actions-view
       chrome-gen narrow can-back can-forward loading-p callbacks
       fg-tok dim-tok danger-tok)
      (etaf-node 'box (list :flex-shrink 0)
                 (list (etaf-node 'text (list :color sep-tok) (list "│"))))
      (etaf-web--header-address-view
       editing chrome-gen draft url scheme host path-shown callbacks fg-tok muted-tok)
      (etaf-web--header-status-view
       editing phase narrow mode-label status-str status-color muted-tok callbacks)))))

(defun etaf-web--loading-skeleton-view (session measure)
  "Render fresh-page loading skeleton centered inside MEASURE on frame bg."
  (let* ((url (etaf-value (plist-get session :url)))
         (stage (etaf-value (plist-get session :stage-label)))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#55626c"))
         (title-w (min measure (max 16 (/ (* measure 45) 100))))
         (line1-w (min measure (max 20 (/ (* measure 92) 100))))
         (line2-w (min measure (max 20 (/ (* measure 84) 100))))
         (line3-w (min measure (max 16 (/ (* measure 68) 100)))))
    (etaf-node
     'column
     (list :width 'stretch :cross-align 'center
           :padding '((lh 2) (ch 2)))
     (list
      (etaf-node
       'column
       (list :width (list 'ch measure) :item-gap '(lh 1))
       (list
        (etaf-node 'text (list :color muted-tok)
                   (list (format "正在加载 %s" (etaf-web--middle-truncate url measure))))
        (etaf-node 'text (list :color dim-tok)
                   (list (format "当前阶段：%s（Emacs 保持响应，按 x 停止）"
                                 (or stage "准备中"))))
        (etaf-view (etaf-ui-skeleton :width (list 'ch title-w) :height '(lh 1)))
        (etaf-view (etaf-ui-skeleton :width (list 'ch line1-w) :height '(lh 1)))
        (etaf-view (etaf-ui-skeleton :width (list 'ch line2-w) :height '(lh 1)))
        (etaf-view (etaf-ui-skeleton :width (list 'ch line3-w) :height '(lh 1)))))))))

(defun etaf-web--error-card-view (session measure)
  "Render Emacs-plain error block on frame background with left danger accent."
  (let* ((err (etaf-value (plist-get session :error-info)))
         (msg (or (plist-get err :message) "未知加载错误"))
         (url (or (plist-get err :url) (etaf-value (plist-get session :url)) ""))
         (has-cache (plist-get err :has-cache))
         (can-back (etaf-value (plist-get session :can-back)))
         (callbacks (plist-get session :callbacks))
         (danger-fg (etaf-theme-token :ui-danger-fg "#e06c75"))
         (danger-bar (etaf-web--border-token :ui-danger-border "#e06c75" 2))
         (accent-tok (etaf-theme-token :ui-accent "#61afef"))
         (fg-tok (etaf-theme-token :ui-fg "#dcdfe4"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#8b99a4"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#55626c"))
         (card-w (min measure (max 34 measure))))
    (etaf-node
     'column
     (list :width 'stretch :cross-align 'center
           :padding '((lh 2) (ch 2)))
     (list
      (etaf-node
       'column
       (list :width (list 'ch card-w)
             :padding '((lh 0) (ch 2))
             :item-gap '(lh 1)
             :border-left danger-bar)
       (list
        (etaf-node 'text (list :font-weight 'bold :color danger-fg)
                   (list "无法加载页面"))
        (etaf-node 'text (list :color fg-tok)
                   (list (format "原因：%s" msg)))
        (etaf-node 'text (list :color muted-tok)
                   (list (format "地址：%s" url)))
        (etaf-node 'text (list :color dim-tok)
                   (list "按 r 重试，按 o 在系统浏览器打开，或按 B / M-← 返回上页。"))
        (etaf-node
         'flex
         (list :width 'stretch :column-gap '(ch 2) :row-gap '(lh 1) :flex-wrap 'wrap)
         (delq nil
               (list
                (etaf-view
                 (etaf-ui-button :label "[重试 (r)]" :variant 'ghost
                              :pointer 'hand
                              :color accent-tok
                              :padding '((lh 0) (ch 0))
                              :ref 'web-error-retry
                              :on-press (plist-get callbacks :reload)))
                (etaf-view
                 (etaf-ui-button :label "[外部浏览器 (o)]" :variant 'ghost
                              :pointer 'hand
                              :color fg-tok
                              :padding '((lh 0) (ch 0))
                              :ref 'web-error-browser
                              :on-press (plist-get callbacks :open-external)))
                (when can-back
                  (etaf-view
                   (etaf-ui-button :label "[返回上页 (B)]" :variant 'ghost
                                :pointer 'hand
                                :color fg-tok
                                :padding '((lh 0) (ch 0))
                                :ref 'web-error-back
                                :on-press (plist-get callbacks :back))))
                (when has-cache
                  (etaf-view
                   (etaf-ui-button :label "[查看旧缓存]" :variant 'ghost
                                :pointer 'hand
                                :color muted-tok
                                :padding '((lh 0) (ch 0))
                                :ref 'web-error-cached
                                :on-press (plist-get callbacks :load-cached)))))))))))))

(defun etaf-web--body-viewport (child)
  "Return CHILD as the scrollable page viewport.
The toolbar is a fixed sibling above it, so scrolling the page cannot move the
toolbar, and no scroll hook or per-frame repaint is involved."
  (etaf-node 'box
             (list :ref 'web-scroll :id "web-scroll"
                   :width 'stretch
                   :flex-grow 1
                   :flex-basis '(lh 0)
                   :min-height '(lh 0)
                   :overflow 'scroll
                   :role 'region
                   :tab-index 0
                   :aria-label "网页正文")
             (list (etaf-node 'column (list :width 'stretch :height 'auto)
                              (list child)))))

(defun etaf-web--render-page-content (session page md-session md-gen ctx)
  "Render active PAGE controller or fallback MD-SESSION under key MD-GEN."
  (cond
   ((and (listp page) (functionp (plist-get page :render)))
    (etaf-node 'box (list :key md-gen :width 'stretch)
               (list (funcall (plist-get page :render) ctx))))
   (md-session
    (etaf-node 'box (list :key md-gen :width 'stretch)
               (list (etaf-md-view md-session))))
   (t
    (etaf-web--loading-skeleton-view session (plist-get ctx :measure)))))

(defun etaf-web--body-view (session width height width-px char-width measure narrow theme-mode)
  "Render main content area for SESSION at current viewport metrics.
Delegates to the active Page Controller's `:render' function (or `etaf-md-view')
under a `:key' tied to `:md-gen'.  Page Controllers declaring `:own-scroll t'
receive the full fixed body viewport so multi-pane views can scroll each pane
independently and paint full-height dividers."
  (let* ((phase (etaf-value (plist-get session :phase)))
         (page (etaf-value (plist-get session :page)))
         (md-session (etaf-value (plist-get session :md-session)))
         (md-gen (etaf-value (plist-get session :md-gen)))
         (own-scroll (and (not (eq phase 'error))
                          (listp page)
                          (plist-get page :own-scroll)
                          (functionp (plist-get page :render))))
         (ctx (list :width width
                    :height height
                    :width-px width-px
                    :char-width char-width
                    :measure measure
                    :narrow narrow
                    :theme theme-mode
                    :session session)))
    (if own-scroll
        (etaf-node
         'flex
         (list :flex-direction 'column
               :width 'stretch
               :flex-grow 1
               :flex-basis '(lh 0)
               :min-height '(lh 0)
               :overflow 'hidden)
         (list
          (etaf-node 'flex
                     (list :key md-gen
                           :flex-direction 'column
                           :width 'stretch
                           :height 'stretch
                           :flex-grow 1
                           :flex-basis '(lh 0)
                           :min-height '(lh 0)
                           :overflow 'hidden)
                     (list (funcall (plist-get page :render) ctx)))))
      (etaf-web--body-viewport
       (pcase phase
         ('error
          (etaf-web--error-card-view session measure))
         ('loading
          (if (or page md-session)
              (etaf-web--render-page-content session page md-session md-gen ctx)
            (etaf-web--loading-skeleton-view session measure)))
         (_
          (etaf-web--render-page-content session page md-session md-gen ctx)))))))

(etaf-define-component etaf-web--browser-app (&key session keys)
  "Root Component of an `etaf-web' browser buffer."
  :bindings ((mode (plist-get session :theme-mode))
             (rev (plist-get session :theme-rev))
             (tokens (etaf-computed
                      (lambda ()
                        (when rev (etaf-value rev))
                        (etaf-web--theme-tokens (etaf-value mode)))
                      :name 'etaf-web-theme-tokens)))
  :setup
  (progn
    (etaf-theme-provide tokens)
    (when-let* ((surface (etaf-surface-host)))
      (etaf-surface-declare surface :theme tokens :mode mode
                            :modes '((light . "亮") (auto . "随")
                                     (dark . "暗") (sepia . "纸")))))
  :render
  (let* ((vw (max 44 (or (etaf-value (plist-get session :viewport-width)) 96)))
         (vh (max 8 (or (etaf-value (plist-get session :viewport-height)) 24)))
         (cw (max 1.0 (float (or (etaf-value (plist-get session :char-width))
                                 (car (etaf-web--cell-metrics))))))
         (vw-px (or (etaf-value (plist-get session :viewport-px))
                    (round (* vw cw))))
         (narrow (< vw etaf-web--narrow-breakpoint))
         (measure (min etaf-web--max-measure (max etaf-web--min-measure (- vw 4))))
         (editing (etaf-value (plist-get session :address-editing)))
         (callbacks (plist-get session :callbacks))
         (page (etaf-value (plist-get session :page)))
         (page-keys (and (listp page) (plist-get page :keys)))
         (all-keys (if (null page-keys)
                       keys
                     (let ((seen (make-hash-table :test #'equal))
                           merged)
                       (dolist (entry (append page-keys keys))
                         (let* ((raw (car entry))
                                (resolved (if (keywordp raw)
                                              (cdr (assq raw etaf-key-standard-actions))
                                            raw))
                                (ev (cond
                                     ((stringp resolved) (vconcat (kbd resolved)))
                                     ((and resolved (sequencep resolved))
                                      (vconcat resolved))
                                     (t raw))))
                           (unless (gethash ev seen)
                             (puthash ev t seen)
                             (push entry merged))))
                       (nreverse merged))))
         (cur-mode (etaf-value mode))
         (bg-tok (unless (eq cur-mode 'auto)
                   (etaf-theme-token :ui-bg "#191a1c")))
         (fg-tok (etaf-theme-token :ui-fg "#dcdfe4")))
    (etaf-node
     'flex
     (append (list :flex-direction 'column
                   :width '(vw 100)
                   :height (list 'lh vh)
                   :min-height '(lh 0)
                   :overflow 'hidden
                   :keys all-keys
                   :on-direction (plist-get callbacks :direction)
                   :color fg-tok
                   :aria-label "ETAF Web 浏览器")
             (when bg-tok
               (list :background-color bg-tok))
             (when editing
               (list :on-dismiss (plist-get callbacks :address-dismiss))))
     (list
      (etaf-web--header-view session vw narrow)
      (etaf-web--body-view session vw (max 4 (1- vh)) vw-px cw measure narrow cur-mode)))))

(provide 'etaf-web-views)
;;; etaf-web-views.el ends here
