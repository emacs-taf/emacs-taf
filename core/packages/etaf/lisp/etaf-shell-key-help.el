;;; etaf-shell-key-help.el --- Headless searchable modal keyboard reference -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Present ETAF's effective key snapshot as a self-contained headless modal
;; built directly on `etaf-portal', `box', `text', `etaf-field--search-box'
;; and `etaf-color-mix' with zero dependency on `etaf-ui'.
;; `etaf-help-view-function' remains freely hookable by `etaf-ui' or any
;; third-party UI library.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading))
  (require 'etaf nil t))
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

(defconst etaf-shell--key-help-key-names
  '(("<home>" . "Home")
    ("<end>" . "End")
    ("<next>" . "PgDn")
    ("<prior>" . "PgUp")
    ("<return>" . "RET")
    ("<backtab>" . "S-Tab")
    ("S-TAB" . "S-Tab")
    ("TAB" . "Tab")
    ("<escape>" . "Esc")
    ("<up>" . "↑")
    ("<down>" . "↓")
    ("<left>" . "←")
    ("<right>" . "→"))
  "Human-readable display names for special Emacs key descriptions.")

(defconst etaf-shell--key-help-opposite-pairs
  '(("第一行" . "最后一行")
    ("最后一行" . "第一行")
    ("上一页" . "下一页")
    ("下一页" . "上一页")
    ("上一首" . "下一首")
    ("下一首" . "上一首")
    ("上一章" . "下一章")
    ("下一章" . "上一章")
    ("上一项" . "下一项")
    ("下一项" . "上一项")
    ("上一条" . "下一条")
    ("下一条" . "上一条"))
  "Adjacent opposite navigation labels combined onto one compact row.")

(defun etaf-shell--key-help-border (color)
  "Return a 1px solid hairline border spec using COLOR."
  (list '(px 1) 'solid color))

(defun etaf-shell--key-help-format-keys (raw)
  "Split and normalize RAW key description string into display keycap strings."
  (let ((parts (if (and (stringp raw) (string-match-p " / " raw))
                   (split-string raw " / " t)
                 (and (stringp raw) (not (string-empty-p raw)) (list raw)))))
    (mapcar (lambda (token)
              (let ((trimmed (string-trim token)))
                (or (cdr (assoc trimmed etaf-shell--key-help-key-names))
                    trimmed)))
            parts)))

(defun etaf-shell--key-help-matches-p (query &rest strings)
  "Return non-nil when QUERY occurs literally in any of STRINGS."
  (let ((case-fold-search t))
    (or (string-empty-p query)
        (cl-some (lambda (text)
                   (and text (string-match-p (regexp-quote query) text)))
                 strings))))

(defun etaf-shell--key-help-entry-matches-p (query title source entry)
  "Return non-nil when ENTRY in GROUP (TITLE, SOURCE) matches QUERY."
  (let* ((raw-key (plist-get entry :key))
         (disp-keys (etaf-shell--key-help-format-keys raw-key)))
    (apply #'etaf-shell--key-help-matches-p
           query title source (plist-get entry :label) raw-key disp-keys)))

(defun etaf-shell--key-help-compact-entries (group query)
  "Filter, deduplicate by label and pair opposite entries of GROUP for QUERY."
  (let* ((title (plist-get group :title))
         (source (plist-get group :source))
         (matched (cl-remove-if-not
                   (lambda (entry)
                     (etaf-shell--key-help-entry-matches-p
                      query title source entry))
                   (plist-get group :entries)))
         (by-label (make-hash-table :test #'equal))
         deduped
         paired)
    (dolist (entry matched)
      (let* ((lbl (or (plist-get entry :label) ""))
             (keys (etaf-shell--key-help-format-keys (plist-get entry :key)))
             (cell (gethash lbl by-label)))
        (if cell
            (let ((existing (plist-get cell :keys)))
              (dolist (k keys)
                (unless (member k existing)
                  (setq existing (append existing (list k)))))
              (plist-put cell :keys existing))
          (let ((fresh (list :label lbl :keys keys)))
            (puthash lbl fresh by-label)
            (push fresh deduped)))))
    (setq deduped (nreverse deduped))
    (while deduped
      (let* ((cur (pop deduped))
             (nxt (car deduped))
             (l1 (plist-get cur :label))
             (l2 (and nxt (plist-get nxt :label)))
             (k1 (plist-get cur :keys))
             (k2 (and nxt (plist-get nxt :keys))))
        (if (and nxt (= (length k1) 1) (= (length k2) 1)
                 (member (cons l1 l2) etaf-shell--key-help-opposite-pairs))
            (progn
              (pop deduped)
              (push (list :label (concat l1 " / " l2)
                          :keys (append k1 k2))
                    paired))
          (push cur paired))))
    (nreverse paired)))

(defun etaf-shell--key-help-match-count (data query)
  "Count matching shortcut rows in DATA for trimmed QUERY."
  (let ((count 0))
    (dolist (group (plist-get data :groups) count)
      (let ((title (plist-get group :title))
            (source (plist-get group :source)))
        (dolist (entry (plist-get group :entries))
          (when (etaf-shell--key-help-entry-matches-p
                 query title source entry)
            (setq count (1+ count))))))))

(defun etaf-shell--key-help-kbd (label palette)
  "Render one compact keycap badge for LABEL using PALETTE."
  (etaf-view
   (box :class "etaf-kbd" :width 'max-content :flex-shrink 0
        :padding '((lh 0) (ch 1)) :border-radius '(px 4)
        :background-color (plist-get palette :kbd-fill)
        :color (plist-get palette :fg)
        :border (plist-get palette :kbd-border)
     (text (expr label)))))

(defun etaf-shell--key-help-row (row idx palette)
  "Render one merged shortcut ROW at index IDX using PALETTE."
  (let ((fg (plist-get palette :fg))
        (lbl (plist-get row :label))
        (keys (plist-get row :keys)))
    (etaf-view
     (flex :key (format "%s#%d" lbl idx)
           :width 'stretch :flex-direction 'row :align-items 'center
           :justify-content 'space-between :column-gap '(ch 2)
       (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
         (text :color fg (expr lbl)))
       (flex :flex-direction 'row :align-items 'center
             :column-gap '(ch 1) :flex-shrink 0
         (expr (mapcar (lambda (k) (etaf-shell--key-help-kbd k palette))
                       keys)))))))

(defun etaf-shell--key-help-group (group query palette)
  "Return GROUP's filtered read-only View for QUERY using resolved PALETTE."
  (let* ((title (plist-get group :title))
         (source (plist-get group :source))
         (rows (etaf-shell--key-help-compact-entries group query)))
    (when rows
      (let ((accent (plist-get palette :accent))
            (heading (if (and source (not (string-empty-p source)))
                         (concat title " · " source)
                       title))
            (idx -1))
        (etaf-view
         (column :key (concat title "\0" source)
                 :width 'stretch :item-gap '(lh 0)
           (text :color accent :font-weight 'bold (expr heading))
           (expr
            (mapcar (lambda (row)
                      (setq idx (1+ idx))
                      (etaf-shell--key-help-row row idx palette))
                    rows))))))))

(defun etaf-shell--key-help-column-rows (block-heights)
  "Return total vertical rows of BLOCK-HEIGHTS separated by 1-lh gaps."
  (if (null block-heights)
      0
    (+ (apply #'+ block-heights) (1- (length block-heights)))))

(defun etaf-shell--key-help-natural-rows (data wide col-width)
  "Compute unfiltered content height in rows for DATA at COL-WIDTH."
  (let ((app-heights nil)
        (fw-heights nil)
        (safe-col (max 16 col-width)))
    (dolist (group (plist-get data :groups))
      (let ((rows (etaf-shell--key-help-compact-entries group "")))
        (when rows
          (if (eq (plist-get group :kind) 'framework)
              (push (1+ (length rows)) fw-heights)
            (push (1+ (length rows)) app-heights)))))
    (when-let* ((notes (plist-get data :notes)))
      (let ((note-rows 1))
        (dolist (note notes)
          (setq note-rows
                (+ note-rows
                   (max 1 (ceiling (max 1 (string-width note)) safe-col)))))
        (push note-rows app-heights)))
    (setq app-heights (nreverse app-heights)
          fw-heights (nreverse fw-heights))
    (if (and wide app-heights fw-heights)
        (max (etaf-shell--key-help-column-rows app-heights)
             (etaf-shell--key-help-column-rows fw-heights))
      (etaf-shell--key-help-column-rows (append app-heights fw-heights)))))

(etaf-define-component etaf-shell--key-help-header
    (&key data query on-close)
  "Render the single-line modal header with scope breadcrumb and live count."
  :render
  (let* ((panel-fg (etaf-theme-token :ui-panel-fg "#1F2328"))
         (muted-fg (etaf-theme-token :ui-muted-fg "#687386"))
         (title (or (plist-get data :title) ""))
         (scope (or (plist-get data :scope) ""))
         (crumb (if (or (string-empty-p scope) (equal title scope))
                    title
                  (concat title " › " scope)))
         (count (etaf-shell--key-help-match-count
                 data (string-trim (etaf-value query)))))
    (etaf-view
     (flex :width 'stretch :height '(lh 1) :flex-direction 'row
           :align-items 'center :justify-content 'space-between
           :column-gap '(ch 2)
       (flex :flex-direction 'row :align-items 'center :column-gap '(ch 1)
             :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
             :overflow 'hidden :wrap-mode 'none
         (text :font-weight 'bold :color panel-fg "快捷键")
         (text :if (not (string-empty-p crumb)) :color muted-fg
               (expr (concat " ·  " crumb))))
       (flex :flex-direction 'row :align-items 'center :column-gap '(ch 2)
             :flex-shrink 0
         (text :color muted-fg (expr (format "%d 项" count)))
         (box :role 'button :tab-index -1 :aria-label "关闭"
              :pointer 'hand :color muted-fg :on-press on-close
           (text "✕")))))))

(etaf-define-component etaf-shell--key-help-results
    (&key data query wide height content-ref)
  "Keep filtering separate from the live search field's editing span."
  :render
  (let* ((panel-fg (etaf-theme-token :ui-panel-fg "#1F2328"))
         (muted-fg (etaf-theme-token :ui-muted-fg "#687386"))
         (accent (etaf-theme-token :ui-accent "#2563EB"))
         (raw-bg (or (etaf-theme-value :ui-panel-bg) "#FFFFFF"))
         (raw-fg (or (etaf-theme-value :ui-panel-fg) "#1F2328"))
         (raw-border (or (etaf-theme-value :ui-panel-border)
                         (etaf-color-mix raw-bg raw-fg 0.16)))
         (palette (list :fg panel-fg
                        :accent accent
                        :kbd-fill (etaf-color-mix raw-bg raw-fg 0.06)
                        :kbd-border (etaf-shell--key-help-border
                                     (etaf-color-mix raw-bg raw-fg 0.18))))
         (text (string-trim (etaf-value query)))
         (groups (plist-get data :groups))
         (application
          (delq nil
                (mapcar (lambda (group)
                          (unless (eq (plist-get group :kind) 'framework)
                            (etaf-shell--key-help-group group text palette)))
                        groups)))
         (framework
          (delq nil
                (mapcar (lambda (group)
                          (when (eq (plist-get group :kind) 'framework)
                            (etaf-shell--key-help-group group text palette)))
                        groups)))
         (notes (cl-remove-if-not
                 (lambda (note) (etaf-shell--key-help-matches-p text note))
                 (plist-get data :notes)))
         (extra
          (when notes
            (list (etaf-view
                   (column :width 'stretch :item-gap '(lh 0)
                     (text :color accent :font-weight 'bold "使用说明")
                     (expr (mapcar (lambda (note)
                                     (etaf-view
                                      (text :color muted-fg (expr note))))
                                   notes))))))))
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
               (flex :width 'stretch :flex-direction 'row
                     :align-items 'flex-start :column-gap '(ch 4)
                 (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                         :item-gap '(lh 1)
                   (expr application) (expr extra))
                 (column :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                         :item-gap '(lh 1) :padding-left '(ch 4)
                         :border-left (etaf-shell--key-help-border raw-border)
                   (expr framework))))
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

(defun etaf-shell--key-help-layout (runtime data)
  "Compute centered modal geometry plist for RUNTIME and snapshot DATA."
  (let* ((viewport (etaf-viewport))
         (window (etaf-runtime-window-viewport runtime))
         (metrics (and runtime (etaf-runtime-mounted-p runtime)
                       (etaf-display-metrics runtime)))
         (cell (max 1 (or (plist-get metrics :char-width)
                          (frame-char-width))))
         (pixels (or (car window) (car viewport) (* 80 cell)))
         (rows (or (cdr window) (cdr viewport) 32))
         (width (min 96 (max 24 (- (/ pixels cell) 4))))
         (pad-ch (if (>= width 56) 3 2))
         (wide (>= width 84))
         (inner (- width (* 2 pad-ch)))
         (col-width (if wide (/ (- inner 8) 2) inner))
         (natural (etaf-shell--key-help-natural-rows data wide col-width))
         ;; Chrome uses 11 rows: 1 top pad + 1 header + 1 spacer + 3 search
         ;; + 1 spacer + 1 spacer + 2 footer (1 rule pad + 1 row) + 1 bot pad.
         (chrome 11)
         (max-height (max 14 (min 31 (- rows 4))))
         (max-body (max 3 (- max-height chrome)))
         (body-height (min max-body (max 3 natural)))
         (height (+ chrome body-height)))
    (list :width width
          :height height
          :pad-ch pad-ch
          :wide wide
          :body-height body-height
          :left-px (max 0 (/ (- pixels (* width cell)) 2))
          :top-lh (max 0 (/ (- rows height) 2)))))

(defun etaf-shell--key-help-footer
    (muted-fg palette divider-border wide open-palette close-action)
  "Return the calm modal footer View with keycap palette and close controls."
  (let ((hint (if wide
                  "/ 搜索   ·   ↑↓ 滚动   ·   PgUp/PgDn 翻页"
                "/ 搜索  ·  ↑↓ 滚动")))
    (etaf-view
     (flex :width 'stretch :flex-direction 'row
           :justify-content 'space-between :align-items 'center
           :column-gap '(ch 2) :padding-top '(lh 1) :border-top divider-border
       (text :color muted-fg (expr hint))
       (flex :flex-direction 'row :align-items 'center :column-gap '(ch 2)
             :flex-shrink 0
         (flex :role 'button :tab-index 0 :aria-label "打开命令面板"
               :flex-direction 'row :align-items 'center :column-gap '(ch 1)
               :pointer 'hand :on-press open-palette
           (expr (etaf-shell--key-help-kbd "P" palette))
           (text :color muted-fg "命令面板"))
         (flex :role 'button :tab-index 0 :aria-label "关闭帮助"
               :flex-direction 'row :align-items 'center :column-gap '(ch 1)
               :pointer 'hand :on-press close-action
           (expr (etaf-shell--key-help-kbd "Esc" palette))
           (text :color muted-fg "关闭帮助")))))))

(defun etaf-shell--key-help-open-palette (runtime close-action)
  "Return zero-argument command closing help and opening `etaf-palette'."
  (lambda ()
    (funcall close-action)
    (when (and runtime (etaf-runtime-mounted-p runtime))
      (if noninteractive
          (etaf-palette runtime)
        (run-at-time 0 nil
                     (lambda ()
                       (when (etaf-runtime-mounted-p runtime)
                         (etaf-palette runtime))))))))

(defun etaf-shell--key-help-modal-keys (search open-palette scroll body-height)
  "Return modal `:keys' binding table for SEARCH, OPEN-PALETTE and SCROLL."
  (let ((page-down (lambda () (funcall scroll body-height)))
        (page-up (lambda () (funcall scroll (- body-height)))))
    (list (list "/" search "搜索快捷键")
          (list "P" open-palette "打开命令面板")
          (list "C-v" page-down "向下翻页")
          (list "M-v" page-up "向上翻页")
          (list "<next>" page-down "向下翻页")
          (list "<prior>" page-up "向上翻页"))))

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
    (etaf-check-prop :data data
                     (and (listp data) (stringp (plist-get data :title)))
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
    (let* ((geom (etaf-shell--key-help-layout runtime data))
           (width (plist-get geom :width))
           (height (plist-get geom :height))
           (pad-ch (plist-get geom :pad-ch))
           (wide (plist-get geom :wide))
           (body-height (plist-get geom :body-height))
           (left-px (plist-get geom :left-px))
           (top-lh (plist-get geom :top-lh))
           (panel-bg (etaf-theme-token :ui-panel-bg "#FFFDF8"))
           (panel-fg (etaf-theme-token :ui-panel-fg "#252A2E"))
           (muted-fg (etaf-theme-token :ui-muted-fg "#526174"))
           (raw-bg (or (etaf-theme-value :ui-panel-bg) "#FFFDF8"))
           (raw-fg (or (etaf-theme-value :ui-panel-fg) "#252A2E"))
           (raw-border (or (etaf-theme-value :ui-panel-border)
                           (etaf-color-mix raw-bg raw-fg 0.16)))
           (modal-border (etaf-shell--key-help-border
                          (etaf-color-mix raw-border raw-fg 0.08)))
           (divider-border (etaf-shell--key-help-border raw-border))
           (kbd-palette (list :fg panel-fg
                              :kbd-fill (etaf-color-mix raw-bg raw-fg 0.06)
                              :kbd-border (etaf-shell--key-help-border
                                           (etaf-color-mix raw-bg raw-fg 0.18))))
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
           (open-palette (etaf-shell--key-help-open-palette
                          runtime close-action)))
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
              :role 'dialog :aria-label "快捷键" :focus-scope 'modal
              :on-dismiss close-action
              :background-color panel-bg :color panel-fg
              :border modal-border :padding (list '(lh 1) (list 'ch pad-ch))
              :keys (etaf-shell--key-help-modal-keys
                     search open-palette scroll body-height)
              :on-direction (lambda (direction)
                              (when (memq direction '(up down))
                                (funcall scroll (if (eq direction 'up) -1 1)))
                              'handled)
           (etaf-shell--key-help-autofocus :target-ref panel-ref)
           (column :width 'stretch :item-gap '(lh 0)
             (etaf-shell--key-help-header :data data :query query
                                          :on-close close-action)
             (box :height '(lh 1))
             (etaf-field--search-box :bind query :ref search-ref
                                     :placeholder "搜索快捷键或操作名称…"
                                     :shortcut "/" :width 'stretch)
             (box :height '(lh 1))
             (etaf-shell--key-help-results :data data :query query :wide wide
                                           :height body-height
                                           :content-ref content-ref)
             (box :height '(lh 1))
             (expr (etaf-shell--key-help-footer
                    muted-fg kbd-palette divider-border wide
                    open-palette close-action)))))))))

(unless etaf-help-view-function
  (setq etaf-help-view-function
        (lambda (data close)
          (etaf-node 'etaf-key-help (list :data data :on-close close) nil))))

(provide 'etaf-shell-key-help)
;;; etaf-shell-key-help.el ends here
