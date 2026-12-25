;;; etaf-shell-key-help.el --- Headless searchable modal keyboard reference -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Present ETAF's effective key snapshot as a self-contained headless modal
;; built directly on `etaf-portal', `box', `text', `etaf-text-input' and
;; `etaf-color-mix' with zero dependency on `etaf-ui'.  `etaf-help-view-function'
;; remains freely hookable by `etaf-ui' or any third-party UI library.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))
(require 'cl-lib)
(require 'subr-x)
(require 'etaf-reactive)
(require 'etaf-view)
(require 'etaf-component)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-portal)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-viewport)
(require 'etaf-color)
(require 'etaf-field)
(require 'etaf-help)
(require 'etaf-keys-palette)

(defun etaf-shell--key-help-border (color)
  "Return a 1px solid hairline border spec using COLOR."
  (list '(px 1) 'solid color))

(defun etaf-shell--key-help-matches-p (query &rest strings)
  "Return non-nil when QUERY occurs literally in any of STRINGS."
  (let ((case-fold-search t))
    (or (string-empty-p query)
        (cl-some (lambda (text)
                   (and text (string-match-p (regexp-quote query) text)))
                 strings))))

(defun etaf-shell--key-help-group (group query palette)
  "Return GROUP's filtered read-only View for QUERY using resolved PALETTE."
  (let* ((title (plist-get group :title))
         (source (plist-get group :source))
         (entries (cl-remove-if-not
                   (lambda (entry)
                     (etaf-shell--key-help-matches-p
                      query title source (plist-get entry :key) (plist-get entry :label)))
                   (plist-get group :entries))))
    (when entries
      (let ((accent (plist-get palette :accent))
            (fg (plist-get palette :fg))
            (kbd-fill (plist-get palette :kbd-fill))
            (kbd-border (plist-get palette :kbd-border)))
        (etaf-view
         (column :key (concat title "\0" source) :width 'stretch :item-gap '(lh 0)
           (box :padding-bottom '(lh 0.5)
             (text :color accent :font-weight 'bold
                   (expr (concat title " · " source))))
           (expr
            (let ((idx -1))
              (mapcar
               (lambda (entry)
                 (setq idx (1+ idx))
                 (let ((row-key (format "%s#%d" (or (plist-get entry :key) "") idx))
                       (lbl (plist-get entry :label))
                       (kstr (plist-get entry :key)))
                   (etaf-view
                    (flex :key row-key
                          :width 'stretch :flex-direction 'row :align-items 'center
                          :justify-content 'space-between :column-gap '(ch 2)
                      (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                        (text :color fg (expr lbl)))
                      (box :class "etaf-kbd" :width 'max-content
                           :padding '((lh 0) (ch 1)) :border-radius '(px 4)
                           :background-color kbd-fill :color fg :border kbd-border
                        (text (expr kstr)))))))
               entries)))))))))

(etaf-define-component etaf-shell--key-help-results (&key data query wide height content-ref)
  "Keep filtering separate from the live search field's editing span."
  :render
  (let* ((panel-fg (etaf-theme-token :ui-panel-fg "#1F2328"))
         (muted-fg (etaf-theme-token :ui-muted-fg "#687386"))
         (accent (etaf-theme-token :ui-accent "#2563EB"))
         (panel-border (or (etaf-theme-value :ui-panel-border) "#D9DDE3"))
         (raw-bg (or (etaf-theme-value :ui-panel-bg) "#FFFFFF"))
         (raw-fg (or (etaf-theme-value :ui-panel-fg) "#1F2328"))
         (palette (list :fg panel-fg
                        :accent accent
                        :kbd-fill (etaf-color-mix raw-bg raw-fg 0.06)
                        :kbd-border (etaf-shell--key-help-border
                                     (etaf-color-mix raw-bg raw-fg 0.18))))
         (text (string-trim (etaf-value query)))
         (groups (plist-get data :groups))
         (application (delq nil
                            (mapcar (lambda (group)
                                      (unless (eq (plist-get group :kind) 'framework)
                                        (etaf-shell--key-help-group group text palette)))
                                    groups)))
         (framework (delq nil
                          (mapcar (lambda (group)
                                    (when (eq (plist-get group :kind) 'framework)
                                      (etaf-shell--key-help-group group text palette)))
                                  groups)))
         (notes (cl-remove-if-not
                 (lambda (note) (etaf-shell--key-help-matches-p text note))
                 (plist-get data :notes)))
         (controls (cl-remove-if-not
                    (lambda (label) (etaf-shell--key-help-matches-p text label))
                    (plist-get data :controls)))
         (extra
          (append
           (when notes
             (list (etaf-view
                    (column :width 'stretch :item-gap '(lh 1)
                      (text :color panel-fg :font-weight 'bold "使用说明")
                      (expr (mapcar (lambda (note)
                                      (etaf-view (text :color panel-fg (expr note))))
                                    notes))))))
           (when controls
             (list (etaf-view
                    (column :width 'stretch
                      (text :color panel-fg :font-weight 'bold "界面控件")
                      (expr (mapcar (lambda (label)
                                      (etaf-view (text :color muted-fg (expr label))))
                                    controls)))))))))
    (etaf-view
     (column :ref content-ref :aria-label "快捷键列表" :tab-index 0
             :width 'stretch :height (list 'lh height) :overflow 'scroll
             :scroll-anchor 'start
       (expr
        (if (not (or application framework extra))
            (etaf-view
             (column :padding '((lh 1) (ch 0))
               (text :color panel-fg :font-weight 'bold "没有匹配的快捷键")
               (text :color muted-fg "换个操作名称或按键试试。")))
          (if (and wide application framework)
              (etaf-view
               (flex :width 'stretch :flex-direction 'row :align-items 'flex-start
                     :column-gap '(ch 3)
                 (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                         :item-gap '(lh 1)
                   (expr application) (expr extra))
                 (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                         :item-gap '(lh 1)
                         :padding-left '(ch 3)
                         :border-left (etaf-shell--key-help-border panel-border)
                   (expr framework)
                   (text :color muted-fg "按打开帮助时的区域显示。")
                   (text :color muted-fg "这里的条目不会触发应用操作。"))))
            (etaf-view
             (column :width 'stretch :item-gap '(lh 1)
               (expr application) (expr framework) (expr extra))))))))))

(etaf-define-component etaf-shell--key-help-autofocus (&key target-ref)
  "Focus TARGET-REF once the help modal mounts inside its active Runtime."
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (when-let* ((rt (etaf-current-runtime)))
         (when (and (etaf-runtime-mounted-p rt)
                    (etaf-host-ref-position rt target-ref))
           (condition-case nil
               (etaf-focus-within rt target-ref)
             ((etaf-event-error etaf-runtime-error user-error) nil))))))
    nil)
  :render nil)

(defun etaf-shell--key-help-layout (runtime)
  "Compute centered modal geometry plist for RUNTIME."
  (let* ((viewport (etaf-viewport))
         (window (etaf-runtime-window-viewport runtime))
         (metrics (and runtime (etaf-runtime-mounted-p runtime)
                       (etaf-display-metrics runtime)))
         (cell (max 1 (or (plist-get metrics :char-width)
                          (frame-char-width))))
         (pixels (or (car window) (car viewport) (* 80 cell)))
         (rows (or (cdr window) (cdr viewport) 32))
         (width (min 96 (max 24 (- (/ pixels cell) 4))))
         (height (max 12 (min 29 (- rows 4)))))
    (list :width width
          :height height
          :wide (>= width 88)
          :body-height (max 3 (- height 11))
          :left-px (max 0 (/ (- pixels (* width cell)) 2))
          :top-lh (max 0 (/ (- rows height) 2)))))

(defun etaf-shell--key-help-footer (muted-fg accent secondary-bg secondary-fg
                                             divider-border open-palette close-action)
  "Return the read-only modal footer View with palette and close controls."
  (etaf-view
   (flex :width 'stretch :flex-direction 'row
         :justify-content 'space-between :align-items 'center
         :column-gap '(ch 2) :padding-top '(lh 0) :border-top divider-border
     (text :color muted-fg "/ 搜索 · ↑ ↓ 浏览")
     (flex :flex-direction 'row :align-items 'center :column-gap '(ch 1)
       (box :role 'button :tab-index 0 :aria-label "打开命令面板"
            :padding '((lh 0) (ch 1)) :pointer 'hand :color accent
            :on-press open-palette
         (text "P  命令面板"))
       (box :role 'button :tab-index 0 :aria-label "关闭帮助"
            :padding '((lh 0) (ch 1)) :pointer 'hand
            :background-color secondary-bg :color secondary-fg
            :on-press close-action
         (text "Esc  关闭帮助"))))))

(etaf-define-component etaf-key-help (&key data on-close)
  "Show read-only effective key DATA as a searchable in-buffer modal.
DATA follows `etaf-help-data'; ON-CLOSE is a zero-argument callback.  Search
only filters descriptions; no row dispatches an application command.
Wide windows use two columns, compact ones one scrolling column.  Escape
leaves a search edit first, then closes the dialog, preserving its caller."
  :bindings ((query (etaf-ref ""))
             (runtime (etaf-current-runtime))
             (panel-ref (etaf-local-ref 'key-help-panel))
             (search-ref (etaf-local-ref 'key-help-search))
             (content-ref (etaf-local-ref 'key-help-content))
             (nested-help
              (and runtime (etaf-runtime-ext-get runtime 'etaf-help-portal))))
  :validate
  (progn
    (etaf-check-prop :data data (and (listp data) (stringp (plist-get data :title)))
                     "a keyboard help snapshot" 'etaf-key-help)
    (etaf-check-prop :on-close on-close (functionp on-close)
                     "a function" 'etaf-key-help))
  :setup
  (progn
    (if nested-help
        ;; Repeated `etaf-help' inside an already-open help child frame must
        ;; never stack another help modal; dismiss the inner attempt cleanly.
        (etaf-on-mounted (lambda () (etaf-next-tick on-close)))
      (etaf-provide 'etaf-help-modal t))
    nil)
  :render
  (if nested-help
      (etaf-node 'fragment nil nil)
    (let* ((geom (etaf-shell--key-help-layout runtime))
           (width (plist-get geom :width))
           (height (plist-get geom :height))
           (wide (plist-get geom :wide))
           (body-height (plist-get geom :body-height))
           (left-px (plist-get geom :left-px))
           (top-lh (plist-get geom :top-lh))
           (panel-bg (etaf-theme-token :ui-panel-bg "#FFFDF8"))
           (panel-fg (etaf-theme-token :ui-panel-fg "#252A2E"))
           (muted-fg (etaf-theme-token :ui-muted-fg "#526174"))
           (accent (etaf-theme-token :ui-accent "#2F6FE4"))
           (raw-bg (or (etaf-theme-value :ui-panel-bg) "#FFFDF8"))
           (raw-border (or (etaf-theme-value :ui-panel-border) "#687386"))
           (raw-accent (or (etaf-theme-value :ui-accent) "#2F6FE4"))
           (modal-border (etaf-shell--key-help-border
                          (etaf-color-mix raw-bg raw-accent 0.55)))
           (divider-border (etaf-shell--key-help-border raw-border))
           (secondary-bg (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"))
           (secondary-fg (etaf-theme-token :ui-button-secondary-fg "#1F4FB0"))
           (close-action
            (lambda ()
              (when (etaf-text-input-active-p runtime)
                (etaf-text-input-end 'blur))
              (funcall on-close)))
           (search (lambda ()
                     (etaf-text-input-begin (or (etaf-current-runtime) runtime)
                                            search-ref)))
           (scroll (lambda (delta)
                     (etaf-scroll-by (or (etaf-current-runtime) runtime)
                                     content-ref delta)))
           (open-palette
            (lambda ()
              (let ((target-rt runtime))
                (funcall close-action)
                (when (and target-rt (etaf-runtime-mounted-p target-rt))
                  (if noninteractive
                      (etaf-palette target-rt)
                    (run-at-time 0 nil
                                 (lambda ()
                                   (when (etaf-runtime-mounted-p target-rt)
                                     (etaf-palette target-rt))))))))))
      (etaf-view
       (etaf-portal :target 'in-buffer :name 'etaf-key-help-portal
                    :open t :z-index 1001 :on-close close-action
         (box :position 'absolute :layer 'root :left '(px 0) :top '(lh 0)
              :width '(% 100) :height '(% 100) :z-index 1001
              :class "etaf-modal-backdrop"
              :backdrop-filter '(brightness 0.86)
              :role 'presentation :tab-index -1
              :on-press (lambda ()
                          (when (etaf-event-pointer-p)
                            (funcall close-action))))
         (box :ref panel-ref :position 'absolute :layer 'root :z-index 1002
              :left (list 'px left-px) :top (list 'lh top-lh)
              :width (list 'ch width) :height (list 'lh height)
              :role 'dialog :aria-label "快捷键 · 只读" :focus-scope 'modal
              :on-dismiss close-action
              :background-color panel-bg :color panel-fg
              :border modal-border :padding '((lh 1) (ch 2))
              :keys (list (list "/" search "搜索快捷键")
                          (list "P" open-palette "打开命令面板")
                          (list "C-v" (lambda () (funcall scroll body-height)) "向下翻页")
                          (list "M-v" (lambda () (funcall scroll (- body-height))) "向上翻页")
                          (list "<next>" (lambda () (funcall scroll body-height)) "向下翻页")
                          (list "<prior>" (lambda () (funcall scroll (- body-height))) "向上翻页"))
              :on-direction (lambda (direction)
                              (when (memq direction '(up down))
                                (funcall scroll (if (eq direction 'up) -1 1)))
                              'handled)
           (etaf-shell--key-help-autofocus :target-ref panel-ref)
           (column :width 'stretch :item-gap '(lh 0)
             (flex :width 'stretch :flex-direction 'row :align-items 'center
                   :justify-content 'space-between
                   :padding-bottom '(lh 0) :border-bottom divider-border
               (text :font-weight 'bold :color panel-fg "快捷键 · 只读")
               (box :role 'button :tab-index -1 :aria-label "关闭"
                    :pointer 'hand :color muted-fg :on-press close-action
                 (text "×")))
             (text :color muted-fg
                   (expr (if (equal (plist-get data :title) (plist-get data :scope))
                             (plist-get data :title)
                           (concat (plist-get data :title) " / " (plist-get data :scope)))))
             (etaf-text-input :bind query :ref search-ref :hide-label t
                              :label "搜索快捷键或操作" :placeholder "搜索快捷键或操作…  /"
                              :width 'stretch)
             (etaf-shell--key-help-results :data data :query query :wide wide
                                           :height body-height :content-ref content-ref)
             (expr (etaf-shell--key-help-footer
                    muted-fg accent secondary-bg secondary-fg
                    divider-border open-palette close-action)))))))))

(unless etaf-help-view-function
  (setq etaf-help-view-function
        (lambda (data close)
          (etaf-node 'etaf-key-help (list :data data :on-close close) nil))))

(provide 'etaf-shell-key-help)
;;; etaf-shell-key-help.el ends here
